#!/usr/bin/env node
// Cross-platform entry for herdr-plugin.toml: Windows runs design.ps1 (PowerShell),
// macOS / Linux run design.sh (bash). Usage: node launch.cjs <action> [--finish keep|...]
const { spawnSync } = require('node:child_process')
const path = require('node:path')

let root = process.env.HERDR_PLUGIN_ROOT || __dirname
if (root.startsWith('\\\\?\\')) root = root.slice(4) // herdr's verbatim prefix on Windows
const [action = 'toggle', ...rest] = process.argv.slice(2)

let cmd, args
if (process.platform === 'win32') {
  const ps = []
  for (let i = 0; i < rest.length; i++) {
    const m = /^--(\w)(\w*)$/.exec(rest[i])
    ps.push(m ? `-${m[1].toUpperCase()}${m[2]}` : rest[i])
  }
  cmd = 'powershell'
  args = ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(root, 'design.ps1'), '-Action', action, ...ps]
} else {
  cmd = 'bash'
  args = [path.join(root, 'design.sh'), action, ...rest]
}
const r = spawnSync(cmd, args, { stdio: 'inherit', windowsHide: action !== 'pick' })
if (r.error) { console.error(r.error.message); process.exit(1) }
process.exit(r.status ?? 1)
