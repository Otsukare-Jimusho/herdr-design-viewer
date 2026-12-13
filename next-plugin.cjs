// Next.js config wrapper: adds the source-tag loader in development only,
// for both Turbopack (default `next dev`) and webpack (`next dev --webpack`).
//
// Usage (next.config.mjs):
//   import withDesignViewer from '../design-viewer/next-plugin.cjs'
//   export default withDesignViewer({ /* your config */ })
const fs = require('node:fs')
const path = require('node:path')

const loader = require.resolve('./next-source-tags-loader.cjs')

// Turbopack resolves loaders relative to the project, so an absolute path on
// another drive (project on D:, design-viewer on C:) can't be expressed.
// A one-line shim inside the project's node_modules forwards to the real loader.
function turbopackLoaderSpec(root) {
  const dir = path.join(root, 'node_modules', '.design-viewer')
  const shim = path.join(dir, 'loader.cjs')
  const body = `module.exports = require(${JSON.stringify(loader)});\n`
  try {
    if (!fs.existsSync(shim) || fs.readFileSync(shim, 'utf8') !== body) {
      fs.mkdirSync(dir, { recursive: true })
      fs.writeFileSync(shim, body)
    }
    return './node_modules/.design-viewer/loader.cjs'
  } catch {
    return loader
  }
}

// Design-branch worktrees link node_modules to the original checkout. Turbopack
// refuses files outside its root, so widen the root to cover both.
function linkedModulesRoot(root) {
  try {
    const nm = path.join(root, 'node_modules')
    if (!fs.lstatSync(nm).isSymbolicLink()) return null
    const a = path.resolve(root).split(path.sep)
    const b = path.dirname(fs.realpathSync(nm)).split(path.sep)
    const same = (x, y) => (process.platform === 'win32' ? x.toLowerCase() === y.toLowerCase() : x === y)
    let i = 0
    while (i < a.length && i < b.length && same(a[i], b[i])) i++
    return i ? a.slice(0, i).join(path.sep) + (i === 1 ? path.sep : '') : null
  } catch {
    return null
  }
}

function codeVersion() {
  return ['./source-tags-babel.cjs', './next-source-tags-loader.cjs']
    .map((f) => String(fs.statSync(path.join(__dirname, f)).mtimeMs))
    .join('-')
}

module.exports = function withDesignViewer(nextConfig = {}) {
  // Only inside a design-viewer session (it starts the dev server with DESIGN_VIEWER=1):
  // a plain `npm run dev` and every production build stay exactly as they were.
  if (process.env.DESIGN_VIEWER !== '1' || process.env.NODE_ENV === 'production') return nextConfig

  const turboLoader = turbopackLoaderSpec(process.cwd())
  // Turbopack caches transformed files on disk keyed by loader options: passing the
  // tagging code's version busts that cache whenever design-viewer changes.
  const options = { version: codeVersion() }
  const rules = { ...(nextConfig.turbopack && nextConfig.turbopack.rules) }
  for (const ext of ['jsx', 'tsx']) {
    rules[`*.${ext}`] = { loaders: [{ loader: turboLoader, options }], as: `*.${ext}` }
  }

  return {
    ...nextConfig,
    turbopack: {
      ...nextConfig.turbopack,
      rules,
      ...(!(nextConfig.turbopack && nextConfig.turbopack.root) && linkedModulesRoot(process.cwd())
        ? { root: linkedModulesRoot(process.cwd()) }
        : {}),
    },
    webpack(config, ctx) {
      if (ctx.dev) {
        config.module.rules.unshift({
          test: /\.[jt]sx$/,
          exclude: /node_modules/,
          enforce: 'pre',
          use: [loader],
        })
      }
      return typeof nextConfig.webpack === 'function' ? nextConfig.webpack(config, ctx) : config
    },
  }
}
