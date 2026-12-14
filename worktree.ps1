# Design branch (worktree) helpers, dot-sourced by design.ps1.
# Like Orca: each design session can get its own git worktree + branch
# (design/<MMdd-HHmm>) next to the repo, its own dependency install (a setup command,
# as Orca does) and .env files copied. Finishing commits, merges or discards it.

function Invoke-Git {
    # Returns stdout lines; sets $script:gitOk / $script:gitErr.
    $out = & git @args 2>&1
    $script:gitOk = ($LASTEXITCODE -eq 0)
    # git's stderr lines arrive as ErrorRecords; keep just their text, minus line-ending warnings.
    $script:gitErr = (@($out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } |
        ForEach-Object { "$_" } | Where-Object { $_ -notmatch 'LF will be replaced|CRLF will be replaced' })) -join ' '

    return @($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
}

function Get-GitTop([string]$dir) {
    $t = @(Invoke-Git -C $dir rev-parse --show-toplevel)
    if (-not $gitOk -or -not $t) { return $null }
    return ($t[0] -replace '/', '\')
}

# Keep .design-notes/ out of git for every worktree of the repo.
function Add-DesignExclude([string]$dir) {
    $common = @(Invoke-Git -C $dir rev-parse --path-format=absolute --git-common-dir)
    if (-not $gitOk -or -not $common) { return }
    $exclude = Join-Path ($common[0] -replace '/', '\') 'info\exclude'
    New-Item -ItemType Directory -Force (Split-Path $exclude) | Out-Null
    $lines = if (Test-Path $exclude) { Get-Content $exclude } else { @() }
    if ($lines -notcontains '.design-notes/') { Add-Content -Path $exclude -Value '.design-notes/' -Encoding ascii }
}

function Get-RelativeTo([string]$base, [string]$path) {
    if (-not $path.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    return $path.Substring($base.Length).TrimStart('\')
}

function New-DesignWorktree([string]$project) {
    $top = Get-GitTop $project
    if (-not $top) { throw "Not a git repository, so branch mode is unavailable: $project" }
    $sub = Get-RelativeTo $top $project
    if ($null -eq $sub) { throw "The project is outside its repository: $project" }

    $base = (Invoke-Git -C $top branch --show-current) | Select-Object -First 1
    $stamp = Get-Date -Format 'MMdd-HHmm'
    $branch = "design/$stamp"
    $wt = Join-Path (Join-Path (Split-Path $top -Parent) ((Split-Path $top -Leaf) + '.design')) $stamp
    Invoke-Git -C $top worktree add -b $branch $wt HEAD | Out-Null
    if (-not $gitOk) { throw "Could not create the worktree: $gitErr" }
    $wtProject = if ($sub) { Join-Path $wt $sub } else { $wt }

    # node_modules is not linked from the original: Install-DesignDeps installs it.

    # .env files (gitignored, so not in the worktree): private copies.
    Get-ChildItem $project -File -Force -Filter '.env*' -ErrorAction SilentlyContinue |
        Where-Object { -not (Test-Path (Join-Path $wtProject $_.Name)) } |
        ForEach-Object { Copy-Item $_.FullName (Join-Path $wtProject $_.Name) }

    # design-viewer wiring that only exists as an uncommitted change: copy it over and
    # hide it from git in the worktree so it never lands in a design commit.
    $hidden = @()
    Get-ChildItem $project -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^(vite|next)\.config\.' } |
        Where-Object { Select-String -Path $_.FullName -Pattern 'design-viewer' -Quiet } |
        ForEach-Object {
            $dst = Join-Path $wtProject $_.Name
            if (-not ((Test-Path $dst) -and (Select-String -Path $dst -Pattern 'design-viewer' -Quiet))) {
                Copy-Item $_.FullName $dst -Force
                $relPath = ((@($sub, $_.Name) | Where-Object { $_ }) -join '/') -replace '\\', '/'
                Invoke-Git -C $wt update-index --skip-worktree -- $relPath | Out-Null
                $hidden += $relPath
            }
        }

    Add-DesignExclude $top
    return [ordered]@{
        mode = 'branch'; original = $project; top = $top; base = $base
        worktree = $wt; project = $wtProject; branch = $branch; hidden = $hidden
    }
}

# Dependencies, like Orca: every worktree runs a setup command and gets a real node_modules
# of its own. A link to the original's breaks tools that refuse files outside the project
# (Turbopack: "Could not find the Next.js package"), so none is made.
# The command is per repository: git config design-viewer.setup "<command>" (run at the
# worktree root). Otherwise it follows the lockfile nearest to the project.
function Get-DesignSetup($s) {
    $custom = @(Invoke-Git -C $s.top config --get design-viewer.setup) | Select-Object -First 1
    if ($custom) { return @{ cmd = $custom; dir = $s.worktree } }
    $locks = @(
        @('pnpm-lock.yaml', 'pnpm install --frozen-lockfile'),
        @('bun.lock', 'bun install --frozen-lockfile'),
        @('bun.lockb', 'bun install --frozen-lockfile'),
        @('yarn.lock', 'yarn install'),
        @('package-lock.json', 'npm ci'))
    $root = $s.worktree.TrimEnd('\')
    $dir = $s.project
    while ($dir -and $dir.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
        foreach ($l in $locks) { if (Test-Path (Join-Path $dir $l[0])) { return @{ cmd = $l[1]; dir = $dir } } }
        if ($dir.TrimEnd('\') -ieq $root) { break }
        $dir = Split-Path $dir -Parent
    }
    # No lockfile: install without writing one, so it never shows up as a design change.
    return @{ cmd = 'npm install --no-package-lock'; dir = $s.project }
}

# Runs the setup command in the new worktree, its output shown in the popup.
function Install-DesignDeps($s) {
    $setup = Get-DesignSetup $s
    Write-Host "  Installing dependencies: $($setup.cmd)  ($($setup.dir))"
    Write-Log "setup: $($setup.cmd) in $($setup.dir)"
    Push-Location $setup.dir
    try {
        & cmd.exe /d /s /c $setup.cmd | Out-Host
        $code = $LASTEXITCODE
    } finally { Pop-Location }
    if ($code -ne 0) {
        throw "Setup failed ($($setup.cmd), exit $code) in $($setup.dir). Set your own command with: git config design-viewer.setup ""<command>"""
    }
}

function Get-DesignChanges($s) {
    return @(Invoke-Git -C $s.worktree status --porcelain | Where-Object { $_ })
}

function Get-DesignCommitMessage($s) {
    $titles = @()
    $notes = Join-Path $s.project '.design-notes'
    if (Test-Path $notes) {
        Get-ChildItem $notes -Filter '*.md' | Sort-Object Name | ForEach-Object {
            Select-String -Path $_.FullName -Pattern '^## \d+\. (.+)$' -Encoding UTF8 |
                ForEach-Object { $titles += $_.Matches[0].Groups[1].Value.Trim() }
        }
    }
    $subject = if ($titles.Count) { "design: $($titles[0])" + $(if ($titles.Count -gt 1) { " (+$($titles.Count - 1) more)" } else { '' }) } else { "design: $($s.branch)" }
    $body = ($titles | ForEach-Object { "- $_" }) -join "`n"
    return @($subject, $body)
}

# Commits everything in the worktree. Returns $true if a commit was made.
function Save-DesignCommit($s) {
    if (-not (Get-DesignChanges $s).Count) { return $false }
    Invoke-Git -C $s.worktree add -A | Out-Null
    # Never commit the local design-viewer wiring.
    foreach ($h in @($s.hidden)) { if ($h) { Invoke-Git -C $s.worktree reset -q -- $h | Out-Null } }
    Invoke-Git -C $s.worktree diff --cached --quiet | Out-Null
    if ($gitOk) { return $false }
    $msg = Get-DesignCommitMessage $s
    $args2 = @('-C', $s.worktree, 'commit', '-m', $msg[0])
    if ($msg[1]) { $args2 += @('-m', $msg[1]) }
    Invoke-Git @args2 | Out-Null
    if (-not $gitOk) { throw "Commit failed: $gitErr" }
    return $true
}

# Merges the design branch into whatever is checked out in the original repo.
function Merge-DesignBranch($s) {
    $ahead = (Invoke-Git -C $s.top rev-list --count "HEAD..$($s.branch)") | Select-Object -First 1
    if ([int]$ahead -eq 0) { return 'nothing' }
    # git refuses to merge over uncommitted edits to the same files; say so plainly instead.
    $changed = @(Invoke-Git -C $s.top diff --name-only "HEAD...$($s.branch)")
    $dirty = @(Invoke-Git -C $s.top status --porcelain | ForEach-Object { ($_.Substring(3) -replace '^.* -> ', '').Trim('"') })
    $clash = @($changed | Where-Object { $dirty -contains $_ })
    if ($clash.Count) {
        throw "Not merged: $($clash -join ', ') also has uncommitted changes in $($s.top). Commit or discard them there, then press prefix+d and choose m again. Your design work is committed on $($s.branch)."
    }
    Invoke-Git -C $s.top merge --no-ff --no-edit $s.branch | Out-Null
    if ($gitOk) { return 'merged' }
    $err = $gitErr
    Invoke-Git -C $s.top merge --abort | Out-Null
    throw "Merge failed (rolled back): $err"
}

# Removes the worktree (its node_modules with it) and optionally the branch. Worktrees made by
# versions before 0.5 linked node_modules with a junction: that is unlinked first, so deleting
# the worktree can never reach the original node_modules.
function Remove-DesignWorktree($s, [switch]$DeleteBranch) {
    # Keep the request notes: move them into the original project's .design-notes/<branch stamp>.
    $notes = Join-Path $s.project '.design-notes'
    if ((Test-Path $notes) -and (Get-ChildItem $notes -Force)) {
        $keep = Join-Path (Join-Path $s.original '.design-notes') (($s.branch -split '/')[-1])
        New-Item -ItemType Directory -Force $keep | Out-Null
        Copy-Item (Join-Path $notes '*') $keep -Recurse -Force
    }
    foreach ($j in @($s.junctions)) {
        if ($j -and (Test-Path $j)) {
            $item = Get-Item $j -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { [IO.Directory]::Delete($j, $false) }
        }
    }
    $known = $true
    for ($i = 0; $i -lt 5; $i++) {
        Invoke-Git -C $s.top worktree remove --force $s.worktree | Out-Null
        if ($gitOk -or -not (Test-Path $s.worktree)) { break }
        $err = $gitErr
        # git may delete the files yet not the folder (a shell still sits in it); it then no longer
        # knows the worktree, so a retry would fail. Finish the folder here instead.
        $known = @(Invoke-Git -C $s.top worktree list --porcelain) -contains ('worktree ' + ($s.worktree -replace '\\', '/'))
        if (-not $known) {
            Remove-Item $s.worktree -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path $s.worktree) { Write-Log "left an empty folder that is still in use: $($s.worktree)" }
            break
        }
        Start-Sleep 2  # dev server / editor may still hold files
    }
    if ($known -and -not $gitOk -and (Test-Path $s.worktree)) { throw "Could not remove the worktree: $err" }
    Invoke-Git -C $s.top worktree prune | Out-Null
    if ($DeleteBranch) { Invoke-Git -C $s.top branch -D $s.branch | Out-Null }
    $parent = Split-Path $s.worktree -Parent
    if ((Test-Path $parent) -and -not (Get-ChildItem $parent -Force)) { Remove-Item $parent }
}
