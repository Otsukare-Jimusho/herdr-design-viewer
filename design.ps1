# One switch for the design viewer.
#   design.cmd pick     interactive popup: pick a project (recent list / path) and a mode
#                       (edit in place / new design branch), or finish the running session.
#                       Work then continues in the background; results show as herdr notifications.
#   design.cmd          toggle: running -> stop, stopped -> start (project from current folder)
#   design.cmd start | stop | status | switch     [-Mode direct|branch] [-Finish keep|commit|merge|discard]
param(
    [ValidateSet('pick', 'toggle', 'start', 'stop', 'status', 'switch', 'sync')]
    [string]$Action = 'toggle',
    [string]$Label = 'design',
    # Default: the folder of the focused herdr pane (or this terminal's folder),
    # walked up to the nearest package.json.
    [string]$Project = '',
    # direct: edit the project folder on its current branch.
    # branch: new git worktree + design/<MMdd-HHmm> branch beside the repo, with its own
    #         dependency install (like Orca; command: git config design-viewer.setup).
    [ValidateSet('direct', 'branch')]
    [string]$Mode = 'direct',
    # How to end a branch session: keep the worktree, commit, commit + merge, or discard.
    [ValidateSet('keep', 'commit', 'merge', 'discard')]
    [string]$Finish = 'keep'
)
$ErrorActionPreference = 'Continue'
# herdr prints UTF-8 JSON. Read through the console's ANSI code page (949 on Korean Windows), a
# non-ASCII glyph (sidebar icons from plugins, Korean paths) can swallow the next quote, the JSON
# no longer parses, and the running design workspace looks absent: stop and switch then leave it
# (and its ports) running. Child PowerShell jobs share this console and inherit the setting.
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch {}
$OutputEncoding = New-Object Text.UTF8Encoding $false
. (Join-Path $PSScriptRoot 'worktree.ps1')

$herdr = if ($env:HERDR_BIN_PATH) { $env:HERDR_BIN_PATH } else { 'herdr' }
$log = Join-Path $env:TEMP 'design-viewer.log'
$stateDir = Join-Path $env:LOCALAPPDATA 'design-viewer'
$recentFile = Join-Path $stateDir 'recent.txt'
$sessionFile = Join-Path $stateDir 'session.json'

# Project configs load the Vite/Next integration from a stable path that survives
# plugin updates (GitHub installs live in a versioned folder): %LOCALAPPDATA%\design-viewer\lib
function Sync-Lib {
    $lib = Join-Path $stateDir 'lib'
    New-Item -ItemType Directory -Force $lib | Out-Null
    foreach ($f in 'source-tags-babel.cjs', 'next-plugin.cjs', 'next-source-tags-loader.cjs', 'vite-plugin-source-tags.mjs') {
        $src = Join-Path $PSScriptRoot $f
        $dst = Join-Path $lib $f
        if (-not (Test-Path $dst) -or (Get-FileHash $src).Hash -ne (Get-FileHash $dst).Hash) { Copy-Item $src $dst -Force }
    }
}

function Write-Log([string]$msg) { "[$(Get-Date -Format s)] $msg" | Out-File $log -Append -Encoding utf8 }

# ---------------- state ----------------
function Get-Recent {
    if (-not (Test-Path $recentFile)) { return @() }
    return @(Get-Content $recentFile -Encoding UTF8 | Where-Object { $_ -and (Test-Path (Join-Path $_ 'package.json')) })
}

function Add-Recent([string]$root) {
    $list = @($root) + @(Get-Recent | Where-Object { $_ -ne $root }) | Select-Object -First 9
    New-Item -ItemType Directory -Force $stateDir | Out-Null
    [IO.File]::WriteAllLines($recentFile, [string[]]$list, (New-Object Text.UTF8Encoding $false))
}

function Get-Session {
    if (-not (Test-Path $sessionFile)) { return $null }
    return (Get-Content $sessionFile -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Set-Session($s) {
    New-Item -ItemType Directory -Force $stateDir | Out-Null
    if ($null -eq $s) { Remove-Item $sessionFile -ErrorAction SilentlyContinue; return }
    [IO.File]::WriteAllText($sessionFile, ($s | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))
}

# ---------------- herdr ----------------
function Get-RunningProject {
    $out = & $herdr agent get $Label 2>$null | Out-String
    if ($out.Trim()) { return ($out | ConvertFrom-Json).result.agent.cwd }
    return $null
}

function Get-DesignWorkspaces {
    $out = & $herdr workspace list 2>$null | Out-String
    if (-not $out.Trim()) { return @() }
    return @(($out | ConvertFrom-Json).result.workspaces | Where-Object { $_.label -eq $Label })
}

# Every process started under the given workspaces' panes (shells and their descendants: npm,
# next / vite, the bridge), with start times so a reused PID is never mistaken for one of them.
function Get-WorkspaceProcesses($workspaces) {
    $shells = @()
    foreach ($w in $workspaces) {
        $out = & $herdr pane list --workspace $w.workspace_id 2>$null | Out-String
        if (-not $out.Trim()) { continue }
        foreach ($p in ($out | ConvertFrom-Json).result.panes) {
            $info = & $herdr pane process-info --pane $p.pane_id 2>$null | Out-String
            if ($info.Trim()) { $shells += [int]($info | ConvertFrom-Json).result.process_info.shell_pid }
        }
    }
    if (-not $shells) { return @() }
    $all = @(Get-CimInstance Win32_Process)
    $kids = @{}
    foreach ($p in $all) { $kids[[int]$p.ParentProcessId] += @($p) }
    $found = @(); $todo = New-Object Collections.Queue
    foreach ($p in $all) { if ($shells -contains [int]$p.ProcessId) { $todo.Enqueue($p) } }
    while ($todo.Count) {
        $p = $todo.Dequeue()
        if ($found | Where-Object { $_.ProcessId -eq $p.ProcessId }) { continue }
        $found += $p
        foreach ($c in @($kids[[int]$p.ProcessId])) {
            # A child is created after its parent; an older "child" is a reused parent PID.
            if ($c -and $c.CreationDate -ge $p.CreationDate) { $todo.Enqueue($c) }
        }
    }
    # Never this script or the process that started it (design.cmd run from a design pane).
    $me = @([int]$PID, [int](Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId)
    return @($found | Where-Object { $me -notcontains [int]$_.ProcessId })
}

# Closing a pane ends its shell, but on Windows the dev server and bridge it started can outlive
# it and keep their ports. Stop whichever of the recorded processes are still the same process.
function Stop-Leftovers($procs) {
    if (-not $procs) { return }
    for ($i = 0; $i -lt 10; $i++) {
        $left = @($procs | Where-Object {
            $now = Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue
            $now -and [Math]::Abs(($now.StartTime - $_.CreationDate).TotalSeconds) -lt 2
        })
        if (-not $left) { return }
        if ($i -ge 3) {  # give them a moment to exit on their own first
            Write-Log "stopping $($left.Count) leftover process(es): $(($left | ForEach-Object { "$($_.ProcessId) $($_.Name)" }) -join ', ')"
            $left | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        }
        Start-Sleep -Milliseconds 500
    }
}

function Wait-PortFree([int]$port, [int]$seconds = 10) {
    for ($i = 0; $i -lt $seconds * 2; $i++) {
        if (-not (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 500
    }
    Write-Log "port $port is still in use"
    return $false
}

function Get-ViewerChrome {
    Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" |
        Where-Object { $_.CommandLine -match 'design-viewer-chrome' }
}

function Send-Note([string]$title, [string]$body) {
    & $herdr notification show $title --body $body --position bottom-right --sound none *> $null
    Write-Host "$title - $body"
    Write-Log "$title - $body"
}

function Get-StartFolder {
    # Inside a herdr pane, or outside herdr altogether: this shell's folder.
    if ($env:HERDR_PANE_ID) { return (Get-Location).Path }
    # Popup / detached: the pane the user is looking at.
    $out = & $herdr pane current 2>$null | Out-String
    if ($out.Trim()) {
        $cwd = ($out | ConvertFrom-Json).result.pane.cwd
        if ($cwd -and (Test-Path $cwd)) { return $cwd }
    }
    return (Get-Location).Path
}

function Find-ProjectRoot([string]$dir) {
    while ($dir) {
        if (Test-Path (Join-Path $dir 'package.json')) { return $dir }
        $parent = Split-Path $dir -Parent
        if ($parent -eq $dir) { break }
        $dir = $parent
    }
    return $null
}

# ---------------- start / stop ----------------
function Stop-Design([string]$how = 'keep') {
    $ws = @(Get-DesignWorkspaces)
    $procs = Get-WorkspaceProcesses $ws
    foreach ($w in $ws) { & $herdr workspace close $w.workspace_id *> $null }
    Get-ViewerChrome | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Stop-Leftovers $procs
    Wait-PortFree 7000 | Out-Null
    $s = Get-Session
    Set-Session $null
    if (-not $s -or $s.mode -ne 'branch') {
        Send-Note 'Design viewer stopped' "closed $($ws.Count) workspace(s) and the viewer window"
        return
    }
    Start-Sleep 2  # let the dev server release files before touching the worktree
    try {
        switch ($how) {
            'keep' {
                Send-Note 'Design viewer stopped' "kept branch $($s.branch) · $($s.worktree)"
            }
            'commit' {
                $made = Save-DesignCommit $s
                Send-Note 'Design viewer stopped' ($(if ($made) { "committed to $($s.branch) · worktree kept" } else { "no changes · kept $($s.branch)" }))
            }
            'merge' {
                Save-DesignCommit $s | Out-Null
                $r = Merge-DesignBranch $s
                if ($r -eq 'merged') {
                    Remove-DesignWorktree $s -DeleteBranch
                    $into = (Invoke-Git -C $s.top branch --show-current) | Select-Object -First 1
                    Send-Note 'Design viewer: merged' "$($s.branch) → $into · worktree and branch removed"
                } else {
                    Remove-DesignWorktree $s -DeleteBranch
                    Send-Note 'Design viewer stopped' 'nothing to merge; branch removed'
                }
            }
            'discard' {
                Remove-DesignWorktree $s -DeleteBranch
                Send-Note 'Design viewer: discarded' "deleted $($s.branch) and its worktree"
            }
        }
    } catch {
        # Keep the worktree, and remember the session so prefix+d can offer to finish it again.
        $s | Add-Member -NotePropertyName stopped -NotePropertyValue $true -Force
        Set-Session $s
        Send-Note 'Design viewer: finish failed' $_.Exception.Message
        return
    }
    # A kept branch stays on offer: the next prefix+d can still merge or discard it.
    if ($how -in 'keep', 'commit') {
        $s | Add-Member -NotePropertyName stopped -NotePropertyValue $true -Force
        Set-Session $s
    }
}

function Start-Design {
    Sync-Lib
    $from = if ($Project) { $Project } else { Get-StartFolder }
    $root = Find-ProjectRoot (Resolve-Path $from).Path
    if (-not $root) {
        Send-Note 'Design viewer not started' "no project with a package.json found from: $from"
        return
    }
    $name = Split-Path $root -Leaf
    # No project setup needed: the overlay reads source locations from React's dev-mode
    # info and the dev server's source maps (build-time tags are an optional extra).


    $session = [ordered]@{ mode = 'direct'; original = $root; project = $root }
    if ($Mode -eq 'branch') {
        Send-Note "Design viewer: $name" 'creating a design branch (worktree)'
        try { $session = New-DesignWorktree $root } catch { Send-Note 'Design viewer failed to start' $_.Exception.Message; return }
        Send-Note "Design viewer: $name" "installing dependencies in $($session.branch)"
        try { Install-DesignDeps $session } catch {
            $err = $_.Exception.Message
            # Nothing was done in it yet: take the half-made worktree and branch away again.
            try { Remove-DesignWorktree $session -DeleteBranch } catch { Write-Log "cleanup: $($_.Exception.Message)" }
            Send-Note 'Design viewer failed to start' $err
            return
        }
    } else {
        Add-DesignExclude $root
    }
    Set-Session $session

    $where = if ($session.mode -eq 'branch') { "branch $($session.branch)" } else { 'editing in place' }
    Send-Note "Design viewer starting: $name" "$where · dev server · agent · bridge"
    Write-Log "project: $($session.project) ($where)"
    # Out-File keeps the log UTF-8 (a bare *>> writes UTF-16 in Windows PowerShell).
    & (Join-Path $PSScriptRoot 'start-design.ps1') -Project $session.project -Agent $Label *>&1 | Out-File $log -Append -Encoding utf8
    if (Get-DesignWorkspaces) {
        Add-Recent $root
        Send-Note "Design viewer ready: $name" "$where · http://localhost:7000 · Alt+D for pick mode"
    } else {
        Send-Note 'Design viewer failed to start' "log: $log"
    }
}

# ---------------- popup ----------------
# Run the chosen action right here in the popup, which closes when it is done. herdr's plugin
# rules say a plugin must stop its detached processes before its command or pane exits, so the
# job is not handed to a background process. Closing the popup early cancels the job.
function Invoke-Job([string]$act, [string]$proj, [string]$mode = 'direct', [string]$finish = 'keep') {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Action', $act, '-Label', $Label, '-Mode', $mode, '-Finish', $finish)
    if ($proj) { $a += @('-Project', $proj) }
    Write-Host '  (this popup closes when it is done; closing it early cancels)'
    Write-Host ''
    & powershell @a
    $ok = ($LASTEXITCODE -eq 0)
    Write-Host ''
    if ($ok) { Start-Sleep -Milliseconds 1500 } else { Write-Host -NoNewline '  Press Enter to close. '; [void][Console]::ReadLine() }
}

# Returns a project root, '' for Enter, '!x' for an allowed letter, or $null to cancel.
function Read-Project([string]$prompt, [string]$letters = '') {
    while ($true) {
        Write-Host -NoNewline $prompt
        $in = [Console]::ReadLine()
        if ($null -eq $in) { return $null }          # stdin closed
        $in = $in.Trim().Trim('"').Trim("'")
        if (-not $in) { return '' }                 # Enter
        if ($in -match '^[qQ]$') { return $null }
        if ($letters -and $in.Length -eq 1 -and $letters.Contains($in.ToLower())) { return '!' + $in.ToLower() }
        if ($in -match '^\d+$') {
            $i = [int]$in - 1
            if ($i -ge 0 -and $i -lt $recent.Count) { return $recent[$i] }
            Write-Host "  That number is not in the list."; continue
        }
        if ($in.StartsWith('~')) { $in = $env:USERPROFILE + $in.Substring(1) }
        if (-not (Test-Path $in)) { Write-Host "  No such path: $in"; continue }
        $root = Find-ProjectRoot (Resolve-Path $in).Path
        if ($root) { return $root }
        Write-Host "  No project with a package.json found from: $in"
    }
}

function Read-Mode([string]$root) {
    $isGit = [bool](Get-GitTop $root)
    if (-not $isGit) { Write-Host '  (not a git repository: starting in edit-in-place mode)'; return 'direct' }
    while ($true) {
        Write-Host -NoNewline '  Mode · Enter = edit in place (current branch) · b = new design branch · q = cancel > '
        $in = [Console]::ReadLine()
        if ($null -eq $in) { return $null }
        switch ($in.Trim().ToLower()) {
            '' { return 'direct' }
            'b' { return 'branch' }
            'q' { return $null }
        }
    }
}

function Invoke-Pick {
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    [Console]::InputEncoding = [Text.Encoding]::UTF8
    $script:recent = @(Get-Recent)
    $running = @(Get-DesignWorkspaces).Count -gt 0
    $s = Get-Session
    $current = if ($running) { if ($s) { $s.project } else { Get-RunningProject } } else { $null }
    if ($current) {
        # The numbers switch projects, so leave out the one that is already running.
        $same = @($current, $(if ($s) { $s.original })) | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
        $script:recent = @($recent | Where-Object { $same -notcontains $_.TrimEnd('\') })
    }

    Write-Host ''
    Write-Host '  🎯 Design viewer'
    Write-Host ''
    if ($current) {
        Write-Host "  Running: $current" -ForegroundColor Green
        if ($s -and $s.mode -eq 'branch') {
            $n = (Get-DesignChanges $s).Count
            Write-Host "  Branch $($s.branch) (from $($s.base)) · $n uncommitted change(s)" -ForegroundColor Green
        }
        Write-Host ''
    }
    if ($recent.Count) {
        Write-Host '  Recent projects'
        for ($i = 0; $i -lt $recent.Count; $i++) { Write-Host ("   {0}) {1}" -f ($i + 1), $recent[$i]) }
        Write-Host ''
    }

    if ($current) {
        if ($s -and $s.mode -eq 'branch') {
            Write-Host "  Stop · Enter = keep branch · c = commit · m = commit + merge into $($s.base) · x = discard"
            $choice = Read-Project '  or number/path = switch project · q = cancel > ' 'cmx'
        } else {
            $choice = Read-Project '  number/path = switch project · Enter = stop · q = cancel > '
        }
        if ($null -eq $choice) { return }
        $finish = switch ($choice) { '' { 'keep' } '!c' { 'commit' } '!m' { 'merge' } '!x' { 'discard' } default { $null } }
        if ($finish) {
            Write-Host '  Stopping…'
            Invoke-Job 'stop' '' 'direct' $finish
            return
        }
        $mode = Read-Mode $choice
        if (-not $mode) { return }
        Write-Host "  Switching to: $choice"
        Invoke-Job 'switch' $choice $mode 'keep'
        return
    }

    # A design branch from an earlier session that was kept, or whose merge failed.
    if ($s -and $s.mode -eq 'branch' -and $s.stopped) {
        if (-not (Test-Path $s.worktree)) { Set-Session $null }
        else {
            $n = (Get-DesignChanges $s).Count
            Write-Host "  Unfinished design branch: $($s.branch) (from $($s.base))" -ForegroundColor Yellow
            Write-Host "  $($s.worktree)$(if ($n) { " · $n uncommitted change(s)" })" -ForegroundColor Yellow
            Write-Host ''
            $a = (Read-Host "  m = commit + merge into $($s.base) · x = discard · Enter = leave it · q = cancel").Trim().ToLower()
            if ($a -eq 'q') { return }
            if ($a -in 'm', 'x') {
                Write-Host '  Finishing…'
                Invoke-Job 'stop' '' 'direct' ($(if ($a -eq 'm') { 'merge' } else { 'discard' }))
                return
            }
            Write-Host ''
        }
    }

    $default = $null
    $env:HERDR_PANE_ID = $null  # ask herdr for the pane the user is looking at, not this popup
    $from = Get-StartFolder
    if ($from) { $default = Find-ProjectRoot $from }
    if (-not $default -and $recent.Count) { $default = $recent[0] }
    $hint = if ($default) { "Enter = $default" } else { 'type a path' }
    $choice = Read-Project "  number/path · $hint · q = cancel > "
    if ($null -eq $choice) { return }
    if ($choice -eq '') { if (-not $default) { return }; $choice = $default }
    $mode = Read-Mode $choice
    if (-not $mode) { return }
    Write-Host "  Starting: $choice"
    Invoke-Job 'start' $choice $mode
}

# ---------------- main ----------------
Write-Log "$Action $(if ($Action -in 'start', 'switch') { $Mode }) $(if ($Action -eq 'stop') { $Finish })"
Sync-Lib  # cheap (hash compare); keeps %LOCALAPPDATA%\design-viewer\lib current
$running = @(Get-DesignWorkspaces).Count -gt 0
switch ($Action) {
    'start'  { if ($running) { Send-Note 'Design viewer' 'already running' } else { Start-Design } }
    'stop'   { Stop-Design $Finish }
    'status' { Send-Note 'Design viewer' ($(if ($running) { 'running · http://localhost:7000' } else { 'stopped' })) }
    'toggle' { if ($running) { Stop-Design 'keep' } else { Start-Design } }
    'switch' { if ($running) { Stop-Design 'keep'; Start-Sleep 2 }; Start-Design }
    'pick'   { Invoke-Pick }
    'sync'   { Sync-Lib }
}
