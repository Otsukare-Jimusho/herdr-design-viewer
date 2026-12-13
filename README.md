# design-viewer

Orca-style **Design Mode for [herdr](https://herdr.dev)**: click an element in your running
web app, write what should change, and a dedicated coding agent edits the source. Each
comment carries the element's **source location (`file:line:col`)**, so the agent
doesn't have to guess where the code is.

```
browser (localhost:7000)           bridge.mjs                         herdr
 your app + overlay.js   ──POST──▶  writes .design-notes/NNN.md  ──▶  herdr agent prompt design "..."
 🎯 click → comment      ◀──SSE───  status: queued / working / done        │
        ▲                                                            agent edits the source
        └──────────── hot reload (Vite / Next.js) ◀────────────────────────┘
```

Supports React/JSX projects on **Vite** and **Next.js** (Turbopack or webpack).
The launcher scripts are PowerShell, so the plugin is **Windows only** for now; the bridge,
overlay and source-tag plugins are plain Node.

## Install (herdr plugin)

From GitHub:

```powershell
herdr plugin install <owner>/herdr-design-viewer
```

Or from a local clone:

```powershell
herdr plugin link C:\path\to\herdr-design-viewer
```

Bind a key in `%APPDATA%\herdr\config.toml`:

```toml
[[keys.command]]
key = "prefix+d"
type = "plugin_action"
command = "design-viewer.pick"
```

Actions: `design-viewer.pick` (popup), `design-viewer.stop` (stop, keep the design branch),
`design-viewer.status`. You can also run them with `herdr plugin action invoke design-viewer.status`.

Requirements: herdr 0.9.5+, Node 18+, Claude Code (`claude`) on PATH, Chrome (optional, for the app window).

## Wire up your project (once)

Both need `@babel/core` in the project (`npm i -D @babel/core`). Tags are added in dev only;
production builds are untouched.

**Next.js** (`next.config.ts` / `.mjs`):

```ts
import { createRequire } from "node:module";
const withDesignViewer = createRequire(process.cwd() + "/")("C:/path/to/herdr-design-viewer/next-plugin.cjs");

export default withDesignViewer({ /* your config */ });
```

Next keeps compiling with SWC; only a small tagging loader runs in front of it.

**Vite** (`vite.config.js`):

```js
import sourceTags from 'file:///C:/path/to/herdr-design-viewer/vite-plugin-source-tags.mjs'
export default defineConfig({ plugins: [sourceTags(), react()] })
```

The dev server's port is read from its output (`http://localhost:3000`, `:5173`, ...), so any
`npm run dev` works.

## Use

Press **`prefix+d`** (Ctrl+B, then D). A popup opens:

```
  🎯 Design viewer

  Recent projects
   1) D:\work\my-app
   2) D:\work\other-app

  number/path · Enter = D:\work\my-app · q = cancel >
  Mode · Enter = edit in place (current branch) · b = new design branch · q = cancel >
```

- **Project**: a recent number, a path (pasted paths and subfolders are fine; the nearest
  folder with a `package.json` is used), or Enter for the project of the pane you're looking at.
- **Mode**:

| Mode | What happens |
|---|---|
| Enter = edit in place | The agent edits the project folder on its current branch |
| b = new design branch | Like Orca: a git worktree on branch `design/<MMdd-HHmm>` is created next to the repo in `<repo>.design\`, and all work happens there |

The popup closes right away; herdr opens a `design` workspace (dev server, design agent, bridge)
and a Chrome app window on `http://localhost:7000`. Progress shows as herdr notifications.

In the browser:

- `🎯 Design` button or `Alt+D`: toggle pick mode
- Click an element → write a comment → `Add comment` (`Ctrl+Enter`)
- `▲ Parent` / `▼ Child` (`Alt+↑` / `Alt+↓`): walk through every tagged element under the
  click point, including ones covered by an overlay
- Each comment leaves a numbered pin on its element. Hover a pin to read the comment; click it
  to edit (`Save`) or `Delete` it. Pins work with pick mode on or off.
- Collect several, then `Send to agent (n)`
- `Esc`: close the panel / leave pick mode

Press `prefix+d` again while it runs:

- Edit-in-place session: Enter = stop, number/path = switch project.
- Design-branch session: Enter = stop and keep the branch, `c` = commit, `m` = commit and merge
  into the original branch (then the worktree and branch are removed), `x` = discard.
  Commit messages come from the request titles (`design: Make the title purple (+2 more)`).
  If a merge conflicts it is rolled back and the worktree is kept.

From a terminal: `design pick`, `design start -Mode branch`, `design stop -Finish merge`, `design status`
(`design.cmd` is in the plugin folder; add it to PATH or call it by full path).

## Design branches

- `node_modules` is shared with the original checkout through a **directory junction** (no
  install); `.env*` files are **copied**.
- design-viewer wiring that exists only as an uncommitted change (`next.config` / `vite.config`)
  is copied too, but hidden from git (`skip-worktree`) so it never lands in a design commit.
- The Next.js and Vite plugins widen Turbopack's root / Vite's `fs.allow` so the dev server can
  read through the junction.
- When a worktree is removed, the junction is unlinked first, so the original `node_modules` is
  never touched.
- `.design-notes/` is added to the repo's `.git/info/exclude`.

## How source locations work

- Host elements (`<div>`, `<button>`, ...) get `data-dv-src="file:line:col"` where they are written.
- Component call sites (`<Link>`, `<Image>`, `<Card>`, ...) get `data-dv-call="file:line:col"`.
  Components that forward props to their DOM (next/link, next/image, most UI libraries, your own
  `{...props}`) carry it onto the real element, so an `<a>` rendered inside `node_modules` still
  points at the line that used `<Link>`. When both exist, the overlay shows the definition and
  the usage, and the agent gets both.
- Elements created at runtime by JavaScript have no source; the nearest tagged ancestor is picked.
- Elements rendered from one line in a `.map()` share a location and are marked `repeated 2/3`.

## Files

| File | Role |
|---|---|
| `herdr-plugin.toml` | herdr plugin manifest (popup + actions) |
| `design.ps1`, `worktree.ps1` | popup, start / stop logic, design-branch (worktree) handling |
| `start-design.ps1` | builds the herdr workspace (dev server / agent / bridge panes) and opens Chrome |
| `bridge.mjs` | proxies the dev server, injects the overlay, queues comments, hands them to the agent (no dependencies) |
| `overlay.js` | the pick / comment UI injected into the page (Shadow DOM) |
| `source-tags-babel.cjs` | shared tagging logic (`data-dv-src`, `data-dv-call`) |
| `vite-plugin-source-tags.mjs` | Vite plugin |
| `next-plugin.cjs`, `next-source-tags-loader.cjs` | Next.js wrapper and loader (Turbopack and webpack) |

State lives in `%LOCALAPPDATA%\design-viewer\` (`recent.txt`, `session.json`); the log is
`%TEMP%\design-viewer.log`.

Test the bridge alone (writes notes, sends nothing to an agent):

```powershell
cd my-app; npm run dev
node C:\path\to\herdr-design-viewer\bridge.mjs --project . --target http://localhost:5173 --dry-run   # http://localhost:7000
```

## Known limitations

- React/JSX only (Vite, Next.js). Plain HTML, Vue, Svelte and others have no source tags yet.
- Windows only (PowerShell launchers). One design session at a time (viewer on port 7000).
- The design agent starts with `--permission-mode acceptEdits`: file edits are auto-approved;
  other approvals happen in the agent's pane (the viewer shows "waiting for approval").
- Tested with Next.js 16 (Turbopack, App Router) and Vite 8. Next's webpack mode and the
  Pages Router are wired but untested.
