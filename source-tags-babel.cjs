// Shared by the Vite plugin and the Next.js loader.
//  - Host elements (<div>, <button>, ...) get data-dv-src="file:line:col"
//    (where the element is written).
//  - Component call sites (<Link>, <Image>, <Card>, ...) get data-dv-call="file:line:col".
//    Components that forward props to their DOM (next/link, next/image, most UI
//    libraries, your own {...props}) carry it onto the real element, so an <a>
//    rendered inside node_modules still points at the line that used <Link>.
//    Components that don't forward props just ignore it.
const path = require('node:path')
const { createRequire } = require('node:module')
const { pathToFileURL } = require('node:url')

const ATTR = 'data-dv-src'
const CALL_ATTR = 'data-dv-call'
// React built-ins that reject or warn on unknown props.
const SKIP = new Set([
  'Fragment', 'StrictMode', 'Suspense', 'SuspenseList', 'Profiler', 'Activity',
  'ViewTransition', 'Provider', 'Consumer',
])
const babelCache = new Map()

// Load @babel/core from the app's own node_modules.
async function loadBabel(root) {
  if (!babelCache.has(root)) {
    const req = createRequire(path.join(root, 'package.json'))
    babelCache.set(root, import(pathToFileURL(req.resolve('@babel/core')).href))
  }
  return babelCache.get(root)
}

function attrFor(t, name) {
  if (t.isJSXIdentifier(name)) {
    if (/^[a-z]/.test(name.name)) return ATTR
    return SKIP.has(name.name) ? null : CALL_ATTR
  }
  if (t.isJSXMemberExpression(name)) {
    // motion.div, Dialog.Content, ... but not React.Fragment or Ctx.Provider
    return SKIP.has(name.property.name) ? null : CALL_ATTR
  }
  return null // namespaced names (svg:foo) etc.
}

function tagPlugin(rel) {
  return ({ types: t }) => ({
    visitor: {
      JSXOpeningElement(p) {
        const attr = attrFor(t, p.node.name)
        if (!attr || !p.node.loc) return
        const already = p.node.attributes.some((a) => t.isJSXAttribute(a) && a.name.name === attr)
        if (already) return
        const { line, column } = p.node.loc.start
        // Pushed last, so inside a component that spreads {...props} onto its root,
        // the component's own location wins for data-dv-src.
        p.node.attributes.push(
          t.jsxAttribute(t.jsxIdentifier(attr), t.stringLiteral(`${rel}:${line}:${column + 1}`)),
        )
      },
    },
  })
}

// Returns { code, map } or null when the file has nothing to tag.
async function tagSource(code, file, root) {
  if (!/<[A-Za-z]/.test(code)) return null
  const babel = await loadBabel(root)
  const rel = path.relative(root, file).split(path.sep).join('/')
  const result = await babel.transformAsync(code, {
    filename: file,
    babelrc: false,
    configFile: false,
    sourceMaps: true,
    retainLines: true,
    parserOpts: { plugins: ['jsx', 'typescript'] },
    plugins: [tagPlugin(rel)],
  })
  return result && { code: result.code, map: result.map }
}

module.exports = { ATTR, CALL_ATTR, tagSource }
