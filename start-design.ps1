# Opens a dedicated herdr workspace for design work:
#   pane 1: dev server          (npm run dev: Vite, Next.js, ...; its port is read from its output)
#   pane 2: design agent        (Claude Code, receives viewer requests only)
#   pane 3: design-viewer bridge (proxy :7000 -> dev server, comments -> agent)
# and a Chrome app window on the viewer.
#
# Run from inside a herdr pane:
#   powershell -File design-viewer\start-design.ps1 -Project sample-app
param(
    [string]$Project = (Get-Location).Path,
    # npm.cmd, not npm: panes running Windows PowerShell may block npm.ps1 by execution policy.
    [string]$DevCommand = 'npm.cmd run dev',
    # 0 = detect from the dev server's output (Vite 5173, Next.js 3000, ...).
    [int]$DevPort = 0,
    [int]$ViewerPort = 7000,
    [string]$Agent = 'design',
    [string]$AgentKind = 'claude',
    [switch]$NoBrowser
)
# Continue: in Windows PowerShell 5.1 a native command's stderr would otherwise
# become a terminating error. Exit codes are checked explicitly instead.
$ErrorActionPreference = 'Continue'
$herdr = if ($env:HERDR_BIN_PATH) { $env:HERDR_BIN_PATH } else { 'herdr' }

& $herdr workspace list *> $null
if ($LASTEXITCODE -ne 0) { throw 'Cannot reach the herdr server. Start herdr first.' }
$Project = (Resolve-Path $Project).Path
$Bridge = Join-Path $PSScriptRoot 'bridge.mjs'

function Invoke-Herdr {
    $out = & $herdr @args
    if ($LASTEXITCODE -ne 0) { throw "herdr $($args -join ' ') failed" }
    return ($out | Out-String | ConvertFrom-Json)
}

# The agent name must be free.
& $herdr agent get $Agent *> $null
if ($LASTEXITCODE -eq 0) { throw "An agent named '$Agent' already exists. Pass another name with -Agent." }

# 1. Workspace; its first pane runs the dev server.
# DESIGN_VIEWER=1 switches on the source-tag integration for this dev server only.
$ws = Invoke-Herdr workspace create --cwd $Project --label $Agent --env DESIGN_VIEWER=1 --no-focus
$devPane = $ws.result.root_pane.pane_id
Invoke-Herdr pane run $devPane "`$env:DESIGN_VIEWER='1'; $DevCommand" | Out-Null

# 2. Agent pane on the right.
$agentPane = (Invoke-Herdr pane split $devPane --direction right --ratio 0.55 --cwd $Project --no-focus).result.pane.pane_id


# Start the agent with its role.
$role = 'You are the design agent. You only receive requests from the design viewer as .design-notes markdown files. ' +
        'Each request gives the absolute path of its notes file: open that path directly with Read and never search for it. ' +
        'Each item names a source file:line:col, the element, its computed styles and the requested change. ' +
        'Change only presentation code (markup, classes, styles) unless a request clearly needs more. ' +
        'Make every file change with the Edit or Write tool, never with shell commands (cat, sed, echo, heredocs): edits are auto-approved, shell commands stop and wait for the user. ' +
        'The dev server is already running with hot reload, so never start or restart it. Reply with a one or two line summary.'
$agentArgs = @('agent', 'start', $Agent, '--kind', $AgentKind, '--pane', $agentPane, '--timeout', '60000')
if ($AgentKind -eq 'claude') { $agentArgs += @('--', '--permission-mode', 'acceptEdits', '--append-system-prompt', $role) }
& $herdr @agentArgs | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Warning "Could not confirm the agent started. Check pane $agentPane." }

# 3. Wait for the dev server and learn its port from the URL it prints.
$urlPattern = 'https?://(?:localhost|127\.0\.0\.1):(\d+)'
& $herdr pane wait-output $devPane --regex $urlPattern --timeout 90000 | Out-Null
if ($DevPort -eq 0) {
    $devOut = & $herdr pane read $devPane --source recent-unwrapped --lines 200 | Out-String
    $m = [regex]::Match($devOut, $urlPattern)
    if (-not $m.Success) { throw "Could not find the dev server URL. Check pane $devPane or pass -DevPort." }
    $DevPort = [int]$m.Groups[1].Value
}

# 4. Bridge pane under the dev server.
$bridgePane = (Invoke-Herdr pane split $devPane --direction down --cwd $Project --no-focus).result.pane.pane_id
Invoke-Herdr pane run $bridgePane "node `"$Bridge`" --project `"$Project`" --target http://localhost:$DevPort --port $ViewerPort --agent $Agent" | Out-Null
& $herdr pane wait-output $bridgePane --match "agent: $Agent" --timeout 15000 | Out-Null

# 5. Open the viewer.
$url = "http://localhost:$ViewerPort/"
if (-not $NoBrowser) {
    $chrome = @(
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($chrome) {
        Start-Process $chrome @("--app=$url", "--user-data-dir=$env:LOCALAPPDATA\design-viewer-chrome", '--window-size=1280,900')
    } else {
        Start-Process $url
    }
}

Write-Host ''
Write-Host "workspace : $($ws.result.workspace.workspace_id) ($Agent)"
Write-Host "dev       : $devPane (port $DevPort)   agent: $agentPane   bridge: $bridgePane"
Write-Host "viewer    : $url   (Alt+D or the 🎯 button for pick mode)"
