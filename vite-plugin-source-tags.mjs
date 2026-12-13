// Vite plugin: in dev mode, stamps every host JSX element with
// data-dv-src="path/to/File.jsx:line:col" so the design overlay can tell
// which source line produced the element the user clicked.
//
// Usage (vite.config.js):
//   import sourceTags from '../design-viewer/vite-plugin-source-tags.mjs'
//   plugins: [sourceTags(), react()]
import fs from 'node:fs'
import path from 'node:path'
import core from './source-tags-babel.cjs'

export default function sourceTags(options = {}) {
  // Only inside a design-viewer session (it starts the dev server with DESIGN_VIEWER=1):
  // a plain `npm run dev` stays exactly as it was. Vite ignores a null plugin.
  if (process.env.DESIGN_VIEWER !== '1') return null
  const include = options.include ?? /\.[jt]sx$/
  let root = process.cwd()

  return {
    name: 'design-viewer-source-tags',
    enforce: 'pre',
    apply: 'serve', // dev only: production builds stay untouched
    // Design-branch worktrees link node_modules to the original checkout:
    // let the dev server read through that link.
    config(config) {
      const base = path.resolve(config.root || process.cwd())
      try {
        const nm = path.join(base, 'node_modules')
        if (!fs.lstatSync(nm).isSymbolicLink()) return
        const allow = [...((config.server && config.server.fs && config.server.fs.allow) || [base]), fs.realpathSync(nm)]
        return { server: { fs: { allow } } }
      } catch {}
    },
    configResolved(config) {
      root = config.root
    },
    transform(code, id) {
      const file = id.split('?')[0]
      if (!include.test(file) || file.includes('/node_modules/')) return null
      return core.tagSource(code, file, root)
    },
  }
}
