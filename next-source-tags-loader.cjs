// webpack / Turbopack loader for Next.js: same tagging as the Vite plugin.
const { tagSource } = require('./source-tags-babel.cjs')

module.exports = function designViewerSourceTags(source, map) {
  const done = this.async()
  const file = this.resourcePath
  if (/[\\/]node_modules[\\/]/.test(file)) return done(null, source, map)
  const root = this.rootContext || process.cwd()
  tagSource(source, file, root).then(
    (out) => (out ? done(null, out.code, out.map) : done(null, source, map)),
    (err) => done(err),
  )
}
