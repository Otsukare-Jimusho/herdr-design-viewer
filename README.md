# herdr-design-viewer

**Point, comment, done: click any element in your running app and a [herdr](https://herdr.dev)
agent edits the exact source line. Vite & Next.js.**

An Orca-style Design Mode for herdr. Open your app through the viewer, click the button that
looks wrong, type "make this a pill with a soft shadow", and a dedicated design agent edits the
code. Every comment carries the element's **source location (`file:line:col`)**, its computed
styles and rendered HTML, so the agent goes straight to the right line instead of guessing.

```
browser (localhost:7000)           bridge                              herdr
 your app + overlay      ──POST──▶  writes .design-notes/NNN.md  ──▶  design agent (Claude Code)
 🎯 click → comment      ◀──SSE───  queued / working / applied ✅          │
        ▲                                                            edits file:line
        └──────────── hot reload (Vite / Next.js) ◀────────────────────────┘
```

## Features

- **Click-to-comment overlay** injected into your app: hover to see the source location, click
  to comment, batch several comments, send them in one go.
- **Exact source locations** for DOM elements *and* component call sites: clicking an `<a>`
  rendered by `next/link` points at the line where you wrote `<Link>`.
- **Parent / child navigation** (`Alt+↑` / `Alt+↓`) through everything under the cursor,
  including elements hidden behind overlays.
- **Editable pins**: each pending comment leaves a numbered pin; click it to edit or delete.
- **One-key launcher**: `prefix+d` opens a popup with your recent projects. herdr starts the dev
  server, the design agent and the bridge in their own workspace, plus a Chrome app window.
- **Design branches** (like Orca): optionally work in a fresh git worktree on `design/<date>`,
  then commit, merge back or discard from the same popup.
- **Live status** in the page: queued → agent working → applied, or "waiting for approval".

## Requirements

- Windows (the launcher scripts are PowerShell; the bridge and build plugins are plain Node)
- [herdr](https://herdr.dev) 0.9.5+
- Node 18+ and a React/JSX project on **Vite** or **Next.js** (Turbopack or webpack)
- [Claude Code](https://claude.com/claude-code) (`claude`) on PATH for the design agent
- Chrome (optional; used for the app window, otherwise your default browser opens)

## Install

```powershell
herdr plugin install Otsukare-Jimusho/herdr-design-viewer
```

Bind a key in `%APPDATA%\herdr\config.toml`:

```toml
[[keys.command]]
key = "prefix+d"
type = "plugin_action"
command = "design-viewer.pick"
description = "design viewer"
```

Then `herdr server reload-config` (or restart herdr).

For development, clone the repo and `herdr plugin link C:\path\to\herdr-design-viewer` instead.

## Set up your project (once)

The plugin keeps its build integration at a stable path,
`%LOCALAPPDATA%\design-viewer\lib`, that survives plugin updates. Point your config there.
The integration only switches on inside a design-viewer session: the plugin starts your dev
server with `DESIGN_VIEWER=1`. A plain `npm run dev`, production builds, CI and teammates without
the plugin run exactly as before, with no extra compile step and no extra attributes, so the
snippet is safe to commit.

Install Babel in the project (used only to add the tags):

```powershell
npm i -D @babel/core
```

**Next.js** (`next.config.ts`):

```ts
import type { NextConfig } from "next";
import { createRequire } from "node:module";
import path from "node:path";

// design-viewer: source tags, only in design-viewer sessions (DESIGN_VIEWER=1); no-op otherwise.
let withDesignViewer = <T,>(config: T): T => config;
try {
  withDesignViewer = createRequire(process.cwd() + "/")(
    path.join(process.env.LOCALAPPDATA ?? "", "design-viewer/lib/next-plugin.cjs"),
  );
} catch {}

const nextConfig: NextConfig = {
  /* your config */
};

export default withDesignViewer(nextConfig);
```

Next keeps compiling with SWC; a small tagging loader runs in front of it, and your existing
`turbopack.rules` are kept.

**Vite** (`vite.config.js`):

```js
import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'
import path from 'node:path'
import { pathToFileURL } from 'node:url'

// design-viewer: source tags, only in design-viewer sessions (DESIGN_VIEWER=1); no-op otherwise.
const sourceTags = await import(
  pathToFileURL(path.join(process.env.LOCALAPPDATA ?? '', 'design-viewer/lib/vite-plugin-source-tags.mjs')).href
).then((m) => m.default, () => () => null)

export default defineConfig({ plugins: [sourceTags(), react()] })
```

The lib folder is refreshed when herdr starts and by every design-viewer action. To fill it
right after installing, run `herdr plugin action invoke design-viewer.status`.

## Use

Press **`prefix+d`** (Ctrl+B, then D):

```
  🎯 Design viewer

  Recent projects
   1) D:\work\my-app
   2) D:\work\other-app

  number/path · Enter = D:\work\my-app · q = cancel >
  Mode · Enter = edit in place (current branch) · b = new design branch · q = cancel >
```

- **Project**: a recent number, a path (pasted paths and subfolders are fine; the nearest folder
  with a `package.json` is used), or Enter for the project of the pane you're looking at.
- **Mode**: Enter edits the project in place on its current branch; `b` creates a design branch
  (see below).

The popup closes right away. herdr opens a `design` workspace with three panes (dev server,
design agent, bridge) and a browser window on **http://localhost:7000**. Progress shows as herdr
notifications. The dev server's port is read from its output, so any `npm run dev` works.

### In the browser

| | |
|---|---|
| `🎯 Design` or `Alt+D` | toggle pick mode |
| click an element | open the comment panel (source location, element, repeat count) |
| `▲ Parent` / `▼ Child` (`Alt+↑` / `Alt+↓`) | walk through every tagged element under the click |
| `Add comment` (`Ctrl+Enter`) | add it to the batch; a numbered pin appears |
| hover / click a pin | read / edit (`Save`) or `Delete` that comment |
| `Send to agent (n)` | hand the batch to the design agent |
| `Esc` | close the panel, then leave pick mode |

### Finishing

Press `prefix+d` again while a session runs:

- **Edit in place**: Enter = stop, number/path = switch to another project.
- **Design branch**: Enter = stop and keep the branch, `c` = commit, `m` = commit and merge into
  the branch you started from (the worktree and branch are then removed), `x` = discard.
  Commit messages come from your comments (`design: Make the title purple (+2 more)`).
  A conflicting merge is rolled back and the worktree is kept.

From a terminal: `design.cmd pick | start -Mode branch | stop -Finish merge | status`.
Plugin actions: `design-viewer.pick`, `design-viewer.stop`, `design-viewer.status`
(`herdr plugin action invoke design-viewer.status`).

## Design branches

- A git worktree on `design/<MMdd-HHmm>` is created next to the repo, in `<repo>.design\`.
- `node_modules` is shared with the original checkout through a **directory junction** (no
  install, no extra disk); `.env*` files are **copied**.
- design-viewer wiring that only exists as an uncommitted change in your config is copied too,
  but hidden from git (`skip-worktree`) so it never lands in a design commit.
- The Next.js and Vite integrations widen Turbopack's root / Vite's `fs.allow` so the dev server
  can read through the junction.
- Removing a worktree unlinks the junction first, so the original `node_modules` is never touched.
- `.design-notes/` is added to the repo's `.git/info/exclude`.

## How source locations work

- Host elements (`<div>`, `<button>`, ...) get `data-dv-src="file:line:col"` where they are written.
- Component call sites (`<Link>`, `<Image>`, `<Card>`, ...) get `data-dv-call="file:line:col"`.
  Components that forward props to the DOM (next/link, next/image, most UI libraries, your own
  `{...props}`) carry it onto the real element. When both exist, the overlay shows the
  definition and the usage, and the agent gets both.
- Elements created at runtime by JavaScript have no source; the nearest tagged ancestor is used.
- Elements rendered from one line in a `.map()` share a location and are marked `repeated 2/3`.
- Tags are added only when the dev server runs with `DESIGN_VIEWER=1` (design-viewer sets it).
  Your everyday `npm run dev` and production builds are untouched. To get tags in a dev server
  you started yourself: `$env:DESIGN_VIEWER='1'; npm run dev`.

## Files

| File | Role |
|---|---|
| `herdr-plugin.toml` | plugin manifest: popup, actions, startup hook |
| `design.ps1`, `worktree.ps1` | popup, start / stop, design branches (worktrees) |
| `start-design.ps1` | builds the herdr workspace and opens the browser |
| `bridge.mjs` | proxies the dev server, injects the overlay, queues comments, prompts the agent (no dependencies) |
| `overlay.js` | the pick / comment UI injected into the page (Shadow DOM) |
| `source-tags-babel.cjs` | tagging logic (`data-dv-src`, `data-dv-call`) |
| `vite-plugin-source-tags.mjs` | Vite plugin |
| `next-plugin.cjs`, `next-source-tags-loader.cjs` | Next.js wrapper and loader |
| `design.cmd` | terminal entry point |

State: `%LOCALAPPDATA%\design-viewer\` (`recent.txt`, `session.json`, `lib\`).
Log: `%TEMP%\design-viewer.log`.

Try the bridge alone (writes notes, prompts nobody):

```powershell
cd my-app; npm run dev
node C:\path\to\herdr-design-viewer\bridge.mjs --project . --target http://localhost:5173 --dry-run
# open http://localhost:7000
```

## Limitations

- React/JSX only (Vite, Next.js). Plain HTML, Vue, Svelte and others get no source tags yet.
- Windows only for now. One design session at a time (the viewer uses port 7000).
- The design agent runs Claude Code with `--permission-mode acceptEdits`: file edits are
  auto-approved; anything else is approved in the agent's pane (the page shows "waiting for approval").
- Tested with Next.js 16 (Turbopack, App Router) and Vite 8. Next's webpack mode and the Pages
  Router are wired but untested.

## License

[MIT](LICENSE)
