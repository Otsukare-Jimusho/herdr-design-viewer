# herdr-design-viewer

**Point, comment, done: click any element in your running app and a [herdr](https://herdr.dev)
agent edits the exact source line. Vite & Next.js.**

![design-viewer demo: pick elements, comment, send to the agent, hot reload applies the change](docs/demo.gif)

<sub>Demo: one real take, sped up (clicking 1.5–1.6×, the agent's turn 4×; the agent took about 16 s for the three comments).</sub>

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
- **Exact source locations, zero setup**: read from React's dev-mode info and your dev server's
  source maps. Works for server components too, and clicking an `<a>` rendered by `next/link`
  points at the line where you wrote `<Link>`.
- **Parent / child navigation** (`Alt+↑` / `Alt+↓`) through everything under the cursor,
  including elements hidden behind overlays.
- **Editable pins**: each pending comment leaves a numbered pin; click it to edit or delete.
- **One-key launcher**: `prefix+d` opens a popup with your recent projects. herdr starts the dev
  server, the design agent and the bridge in their own workspace, plus a Chrome app window.
- **Design branches** (like Orca): optionally work in a fresh git worktree on `design/<date>`
  with its own dependency install, then commit, merge back or discard from the same popup.
- **Live status** in the page: queued → agent working → applied, or "waiting for approval".

## Requirements

- Windows, macOS or Linux (PowerShell launcher on Windows, bash launcher elsewhere)
- [herdr](https://herdr.dev) 0.9.5+
- Node 18+ and a **React** app on **Vite** or **Next.js**, run in dev mode (no project changes needed)
- [Claude Code](https://claude.com/claude-code) (`claude`) on PATH for the design agent
- Chrome (optional; used for the app window, otherwise your default browser opens)

## macOS / Linux

`launch.cjs` runs `design.ps1` on Windows and `design.sh` (a bash port) on macOS and Linux, so the
same manifest works everywhere. Needs `bash`, `git`, `jq`, `node` and Chrome (optional).

- **Viewer port**: macOS AirPlay Receiver already listens on port 7000, so the viewer takes the first
  free port from 7000 up (usually **http://localhost:7001**; not 127.0.0.1, which Next.js 16 blocks as a dev origin). Set `DESIGN_VIEWER_PORT` to change the start.
- **State / build-tag lib**: `~/.local/share/design-viewer` (instead of `%LOCALAPPDATA%\design-viewer`).
  For the optional build-time tags, point the config snippets at `~/.local/share/design-viewer/lib/...`.
- **Claude trust prompt**: a new design worktree may make Claude Code ask whether to trust the folder.
  You get a herdr notification; answer it in the agent pane.
- From a terminal: `~/herdr-design-viewer/design.sh pick | start | stop | status [--mode branch] [--finish merge]`.

## Install

```sh
herdr plugin install Otsukare-Jimusho/herdr-design-viewer
```

Bind a key in herdr's `config.toml` (`%APPDATA%\herdr\config.toml` on Windows,
`~/.config/herdr/config.toml` on macOS / Linux):

```toml
[[keys.command]]
key = "prefix+d"
type = "plugin_action"
command = "design-viewer.pick"
description = "design viewer"
```

Then `herdr server reload-config` (or restart herdr).

For development, clone the repo and `herdr plugin link <path-to-clone>` instead
(e.g. `C:\path\to\herdr-design-viewer` or `~/herdr-design-viewer`).

## No project setup

Nothing to install or configure in your project. In dev mode React records where every element
was created; the overlay maps that back to `file:line:col` through your dev server's source maps
(see [How source locations work](#how-source-locations-work)). Run your app with its usual
`npm run dev` and that's it.

<details>
<summary><b>Optional: build-time tags</b> (fallback if the default ever misses)</summary>

The plugin also ships a small Babel pass that writes the location into every element
(`data-dv-src` / `data-dv-call`). When present, these tags win. You only need it if
locations are missing, e.g. on a Next.js version whose internal stack-frame endpoint has changed.

It lives at a stable path that survives plugin updates (`%LOCALAPPDATA%\design-viewer\lib` on Windows,
`~/.local/share/design-viewer/lib` on macOS / Linux), and
only switches on inside a design-viewer session (the plugin starts the dev server with
`DESIGN_VIEWER=1`). A plain `npm run dev`, production builds, CI and teammates without the plugin
are unaffected, so the snippet is safe to commit.

Install Babel in the project (used only to add the tags):

```sh
npm i -D @babel/core
```

**Next.js** (`next.config.ts`):

```ts
import type { NextConfig } from "next";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";

// design-viewer: source tags, only in design-viewer sessions (DESIGN_VIEWER=1); no-op otherwise.
const dvLib = process.env.LOCALAPPDATA
  ? path.join(process.env.LOCALAPPDATA, "design-viewer/lib")
  : path.join(process.env.XDG_DATA_HOME ?? path.join(os.homedir(), ".local/share"), "design-viewer/lib");
let withDesignViewer = <T,>(config: T): T => config;
try {
  withDesignViewer = createRequire(process.cwd() + "/")(path.join(dvLib, "next-plugin.cjs"));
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
import os from 'node:os'
import path from 'node:path'
import { pathToFileURL } from 'node:url'

// design-viewer: source tags, only in design-viewer sessions (DESIGN_VIEWER=1); no-op otherwise.
const dvLib = process.env.LOCALAPPDATA
  ? path.join(process.env.LOCALAPPDATA, 'design-viewer/lib')
  : path.join(process.env.XDG_DATA_HOME ?? path.join(os.homedir(), '.local/share'), 'design-viewer/lib')
const sourceTags = await import(pathToFileURL(path.join(dvLib, 'vite-plugin-source-tags.mjs')).href)
  .then((m) => m.default, () => () => null)

export default defineConfig({ plugins: [sourceTags(), react()] })
```

The lib folder is refreshed when herdr starts and by every design-viewer action. To fill it
right after installing, run `herdr plugin action invoke design-viewer.status`.

</details>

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

herdr opens a `design` workspace with three panes (dev server, design agent, bridge) and a
browser window on **http://localhost:7000** (on macOS / Linux the first free port from 7000 up,
usually 7001). The popup shows the progress and closes once the session is ready (closing it early
cancels); results also show as herdr notifications. The dev server's port is read from its output,
so any `npm run dev` works.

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
  If the original checkout has uncommitted edits to the same files, nothing is merged and you're
  told which files; a merge that conflicts is rolled back. Either way the worktree is kept.
- A branch you kept, or whose merge failed, is offered again the next time you press `prefix+d`:
  `m` = commit and merge, `x` = discard, Enter = leave it.
- When a worktree is removed, its `.design-notes` move to `.design-notes/<MMdd-HHmm>/` in the original.

From a terminal: `design.cmd pick | start -Mode branch | stop -Finish merge | status` on Windows,
`design.sh pick | start --mode branch | stop --finish merge | status` on macOS / Linux.
Plugin actions: `design-viewer.pick`, `design-viewer.stop`, `design-viewer.status`
(`herdr plugin action invoke design-viewer.status`).

## Design branches

- A git worktree on `design/<MMdd-HHmm>` is created next to the repo, in `<repo>.design/`.
- Like Orca, each worktree runs a **setup command** and gets a real `node_modules` of its own; the
  output shows in the popup. Nothing is linked to the original checkout, so tools that refuse
  packages outside the project (Next.js 16's Turbopack: "Could not find the Next.js package") just work.
  - By default the command follows the lockfile nearest to the project: `pnpm install --frozen-lockfile`,
    `bun install --frozen-lockfile`, `yarn install` or `npm ci` (no lockfile: `npm install --no-package-lock`),
    run in that lockfile's folder.
  - Per repository, set your own (run at the worktree root):
    `git config design-viewer.setup "pnpm install && pnpm build:icons"`.
  - If it fails, the new worktree and branch are removed again and the notification says why.
- `.env*` files are **copied**.
- If you use the optional build-time tags and their wiring only exists as an uncommitted change,
  it is copied too but hidden from git (`skip-worktree`), so it never lands in a design commit.
- Removing a worktree deletes its `node_modules` with it. A worktree made before 0.5.0 linked
  `node_modules` (junction / symlink); that link is removed first, so the original is never touched.
- `.design-notes/` is added to the repo's `.git/info/exclude`.

## How source locations work

- **React 19** keeps, for every element in dev mode, the call stack where its JSX was created
  (also for **server components**, whose stacks are sent along with the RSC payload). React 18
  keeps the JSX location directly. Nothing has to be added to your build.
- The stack points into bundled code, so it is mapped back to your source:
  - **Next.js**: through `/__nextjs_original-stack-frames`, the dev-server endpoint its own error
    overlay uses. It handles client chunks and server frames.
  - **Vite** (and other dev servers that serve source maps): the module's source map is read in
    the browser.
- Each element gets:
  - **source**: where the element is written, e.g. the `<div>` in `HeroDesk.tsx:165:7`.
  - **used at**: where the component containing it was used (`page.tsx:12:7`), so the agent
    can tell "change the component" from "change this one usage".
  - For DOM made inside a library (the `<a>` of `next/link`, `next/image`, UI kits): the line
    where *you* used that component (`<Link>` in `MenuBar.tsx:10:7`), marked "component usage".
- The whole page is located when you turn pick mode on (one batched request, tens of
  milliseconds), and again after the agent applies a change, since line numbers may have moved.
- Elements created at runtime outside React have no source; the nearest located ancestor is used.
- Elements rendered from one line in a `.map()` share a location and are marked `repeated 2/3`.
- Measured on a Next.js 16 App Router page (server and client components) and a Vite app, the
  result matched the build-time tags on every element, columns included.

## Files

| File | Role |
|---|---|
| `herdr-plugin.toml` | plugin manifest: popup, actions, startup hook |
| `launch.cjs` | cross-platform entry point: runs `design.ps1` on Windows, `design.sh` elsewhere |
| `design.ps1`, `worktree.ps1` | Windows: popup, start / stop, design branches (worktrees) |
| `start-design.ps1` | Windows: builds the herdr workspace and opens the browser |
| `design.sh` | macOS / Linux: all of the above in one bash script |
| `bridge.mjs` | proxies the dev server, injects the overlay, queues comments, prompts the agent (no dependencies) |
| `overlay.js` | the pick / comment UI injected into the page (Shadow DOM), and the source locator |
| `source-tags-babel.cjs` | optional build-time tags (`data-dv-src`, `data-dv-call`) |
| `vite-plugin-source-tags.mjs` | optional: Vite plugin for the tags |
| `next-plugin.cjs`, `next-source-tags-loader.cjs` | optional: Next.js wrapper and loader for the tags |
| `design.cmd` | Windows terminal entry point |

State: `%LOCALAPPDATA%\design-viewer\` on Windows, `~/.local/share/design-viewer/` on macOS / Linux
(`recent.txt`, `session.json`, `lib`; override with `DESIGN_VIEWER_HOME`).
Log: `%TEMP%\design-viewer.log` on Windows, `$TMPDIR/design-viewer.log` on macOS / Linux.

Try the bridge alone (writes notes, prompts nobody):

```sh
cd my-app; npm run dev
node /path/to/herdr-design-viewer/bridge.mjs --project . --target http://localhost:5173 --dry-run
# open http://localhost:7000
```

## Limitations

- React only (Vite, Next.js). Plain HTML, Vue, Svelte and others get no source locations yet.
- Next.js locations use an internal dev endpoint; if a future Next.js changes it, use the
  optional build-time tags.
- One design session at a time. On Windows the viewer always uses port 7000; on macOS / Linux it
  takes the first free port from 7000 up.
- The design agent runs Claude Code with `--permission-mode auto` on Windows and
  `--permission-mode acceptEdits` on macOS / Linux: file edits go through without asking; anything
  that still needs approval is approved in the agent's pane (the page shows "waiting for approval").
  The bridge only accepts comments from the viewer page itself (same origin, JSON), so other sites
  open in your browser can't send instructions to the agent.
- Tested with Next.js 16 (Turbopack, App Router) and Vite 8. Next's webpack mode and the Pages
  Router are wired but untested.

## License

[MIT](LICENSE)
