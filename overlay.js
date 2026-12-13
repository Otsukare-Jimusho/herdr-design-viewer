// Design Viewer overlay. Injected into the page by bridge.mjs.
// Toggle with the 🎯 button or Alt+D. Click an element, write a comment,
// collect as many as you like, then "Send to agent".
(() => {
  if (window.__designViewer) return
  window.__designViewer = true

  const ATTR = 'data-dv-src' // where a DOM element is written
  const CALL = 'data-dv-call' // where a component (<Link>, <Card>...) was used, forwarded onto its DOM
  const SEL = `[${ATTR}],[${CALL}]`
  const STYLE_KEYS = [
    'display', 'position', 'width', 'height', 'margin', 'padding',
    'flex-direction', 'justify-content', 'align-items', 'gap', 'grid-template-columns',
    'color', 'background-color', 'border', 'border-radius', 'box-shadow',
    'font-family', 'font-size', 'font-weight', 'line-height', 'text-align',
  ]

  // ---------- UI (shadow DOM so page CSS can't touch it) ----------
  const host = document.createElement('div')
  host.id = '__dv-host'
  host.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:2147483647'
  const root = host.attachShadow({ mode: 'open' })
  root.innerHTML = `
  <style>
    :host { all: initial; }
    * { box-sizing: border-box; font-family: system-ui, sans-serif; }
    .hl { position: fixed; border: 2px solid #ff4d8d; background: rgba(255,77,141,.08); pointer-events: none; display: none; border-radius: 2px; }
    .tag { position: fixed; background: #ff4d8d; color: #fff; font-size: 11px; padding: 2px 6px; border-radius: 3px; pointer-events: none; display: none; white-space: nowrap; }
    .pin { position: fixed; width: 20px; height: 20px; border-radius: 50%; background: #2f6fed; color: #fff; font-size: 11px; font-weight: 700; display: flex; align-items: center; justify-content: center; pointer-events: auto; cursor: pointer; box-shadow: 0 1px 4px rgba(0,0,0,.3); transition: transform .1s; }
    .pin:hover { transform: scale(1.2); }
    .pin.editing { background: #ff4d8d; transform: scale(1.2); }
    .dock { position: fixed; right: 16px; bottom: 16px; display: flex; gap: 8px; align-items: center; pointer-events: auto; }
    button { cursor: pointer; border: 0; border-radius: 8px; padding: 8px 12px; font-size: 13px; }
    .toggle { background: #1d2330; color: #fff; }
    .toggle.on { background: #ff4d8d; }
    .send { background: #2f6fed; color: #fff; display: none; }
    .panel { position: fixed; width: 320px; background: #fff; color: #1d2330; border-radius: 10px; box-shadow: 0 8px 30px rgba(0,0,0,.25); padding: 12px; pointer-events: auto; display: none; }
    .src { font: 12px ui-monospace, monospace; color: #2f6fed; word-break: break-all; margin-bottom: 4px; }
    .used { font: 11px ui-monospace, monospace; color: #8a5cf6; word-break: break-all; margin-bottom: 4px; }
    .used:empty { display: none; }
    .meta { font-size: 12px; color: #5b6475; margin-bottom: 6px; word-break: break-all; }
    .nav { display: flex; gap: 6px; align-items: center; margin-bottom: 8px; }
    .nav button { background: #eef0f4; color: #1d2330; padding: 4px 8px; font-size: 12px; }
    .nav button:disabled { opacity: .4; cursor: default; }
    .depth { font-size: 11px; color: #5b6475; }
    textarea { width: 100%; height: 80px; resize: vertical; border: 1px solid #d5d9e0; border-radius: 6px; padding: 8px; font-size: 13px; }
    .row { display: flex; justify-content: flex-end; gap: 6px; margin-top: 8px; }
    .ghost { background: #eef0f4; color: #1d2330; }
    .add { background: #ff4d8d; color: #fff; }
    .del { background: #fff; color: #d0313d; border: 1px solid #f1c4c8; margin-right: auto; display: none; }
    .panel.edit .del { display: block; }
    .panel.edit .nav { display: none; }
    .badge-no { font: 700 11px system-ui; color: #ff4d8d; margin-bottom: 4px; display: none; }
    .panel.edit .badge-no { display: block; }
    .toast { position: fixed; left: 50%; bottom: 20px; transform: translateX(-50%); background: #1d2330; color: #fff; padding: 10px 16px; border-radius: 8px; font-size: 13px; display: none; max-width: 70vw; }
  </style>
  <div class="hl"></div><div class="tag"></div>
  <div class="pins"></div>
  <div class="panel">
    <div class="badge-no"></div><div class="src"></div><div class="used"></div><div class="meta"></div>
    <div class="nav"><button class="up" title="Alt+↑">▲ Parent</button><button class="down" title="Alt+↓">▼ Child</button><span class="depth"></span></div>
    <textarea placeholder="What should change? (Ctrl+Enter to add)"></textarea>
    <div class="row"><button class="del">Delete</button><button class="ghost">Cancel</button><button class="add">Add comment</button></div>
  </div>
  <div class="dock"><button class="send"></button><button class="toggle">🎯 Design</button></div>
  <div class="toast"></div>`
  document.documentElement.appendChild(host)

  const $ = (s) => root.querySelector(s)
  const hl = $('.hl'), tag = $('.tag'), panel = $('.panel'), pins = $('.pins')
  const toggleBtn = $('.toggle'), sendBtn = $('.send'), toast = $('.toast')
  const ta = $('textarea')

  let active = false
  let selected = null // element currently being commented on
  let stack = [] // tagged elements under the click point, innermost first
  let depth = 0 // index of `selected` in stack
  let editing = -1 // index in `pending` of the comment being edited, or -1 for a new one
  const pending = [] // { el, item }

  // ---------- source locations ----------
  // No project setup needed. In dev mode React records where every element was
  // created, as a call stack (React 19: _debugStack, also for server components)
  // or directly (React 18: _debugSource). Stack frames point into bundled code,
  // so they are mapped back to file:line:col through the dev server: Next.js has a
  // stack-frame endpoint (the one its error overlay uses), Vite and others serve
  // source maps next to each module. Elements tagged at build time by the optional
  // integration (data-dv-src / data-dv-call) use their tags instead.
  //
  // A location is { src, call, usedAt }:
  //   src    - where this element is written (a <div> in your component)
  //   call   - no src: the element comes from a library component (<Link>, <Image>),
  //            and this is where you used that component
  //   usedAt - with src: where the component containing it was used
  const IGNORE = /node_modules|next[\\/]dist|\/@vite\/|\/@react-refresh|\/\.vite\/|^webpack-internal|^node:|^\[/
  let locs = new WeakMap() // element -> location | null
  let frameCache = new Map() // raw frame key -> Promise<'file:line:col' | null>
  const resolvedFrames = new Map() // raw frame key -> 'file:line:col' | null
  let nextDist = null // Next's dist dir as its endpoint expects it ('.next/dev' in Next 16, '.next' before)

  function resetLocations() { locs = new WeakMap(); frameCache = new Map(); resolvedFrames.clear() }

  const fiberOf = (el) => { for (const k of Object.keys(el)) if (k.startsWith('__reactFiber$')) return el[k] }
  const stackOf = (o) => ((o && (o._debugStack || o.debugStack)) || {}).stack
  const ownerOf = (o) => o && (o._debugOwner || o.owner)
  const nameOf = (o) => o && (o.name || (o.type && (o.type.displayName || o.type.name))) || null
  const frameKey = (f) => `${f.file}:${f.line1}:${f.column1}`

  function framesOf(stack) {
    const out = []
    for (const line of String(stack || '').split('\n').slice(1)) {
      const m = /at (?:(.+?) \()?(.+?):(\d+):(\d+)\)?$/.exec(line.trim())
      if (!m) continue
      if (/react_stack_bottom_frame/.test(m[1] || '')) break // below this is React itself
      out.push({ methodName: m[1] || '<anonymous>', file: m[2], line1: +m[3], column1: +m[4] })
    }
    return out
  }

  // React 18 keeps the JSX location itself.
  function directOf(o) {
    const s = o && o._debugSource
    if (!s || !s.fileName || IGNORE.test(s.fileName)) return null
    return `${s.fileName.replace(/\\/g, '/')}:${s.lineNumber}:${s.columnNumber || 1}`
  }

  // ----- Next.js: its stack-frame endpoint maps client chunks and server (RSC) frames -----
  const isNextFrame = (f) => /\/_next\//.test(f.file) || /^about:\/\/React\//.test(f.file)
  function serverFile(file) {
    let p = decodeURIComponent(file.replace(/^about:\/\/React\/[^/]+\//, '').replace(/\?\d+$/, ''))
    if (/^file:/.test(p)) return p
    p = p.replace(/\\/g, '/')
    return p.startsWith('/') ? 'file://' + p : 'file:///' + p
  }
  async function postFrames(frames, isServer) {
    try {
      const r = await fetch('/__nextjs_original-stack-frames', {
        method: 'POST',
        body: JSON.stringify({ frames, isServer, isEdgeServer: false, isAppDirectory: true }),
      })
      if (!r.ok) return frames.map(() => null)
      const j = await r.json()
      return frames.map((_, i) => {
        const v = j[i] && j[i].status === 'fulfilled' && j[i].value && j[i].value.originalStackFrame
        if (!v || v.ignored || !v.file || IGNORE.test(v.file) || /_next[\\/]|static[\\/]chunks/.test(v.file)) return null
        return `${v.file.replace(/\\/g, '/').replace(/^file:\/\/\/?/, '')}:${v.line1}:${v.column1}`
      })
    } catch { return frames.map(() => null) }
  }
  async function resolveNext(list) {
    const out = list.map(() => null)
    const server = [], client = []
    list.forEach((f, i) => (/^https?:/.test(f.file) ? client : server).push(i))
    if (server.length) {
      const r = await postFrames(server.map((i) => ({ ...list[i], file: serverFile(list[i].file) })), true)
      server.forEach((i, n) => (out[i] = r[n]))
    }
    if (client.length) {
      for (const dist of nextDist ? [nextDist] : ['.next/dev', '.next']) {
        const r = await postFrames(client.map((i) => ({ ...list[i], file: dist + new URL(list[i].file).pathname.replace(/^.*?\/_next/, '') })), false)
        client.forEach((i, n) => (out[i] = r[n]))
        if (r.some(Boolean)) { nextDist = dist; break }
      }
    }
    return out
  }

  // ----- Vite and others: read the module's source map -----
  const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
  function decodeMappings(mappings) {
    const lines = []
    let src = 0, ol = 0, oc = 0
    for (const line of mappings.split(';')) {
      const segs = []
      let gc = 0
      for (const seg of line.split(',')) {
        if (!seg) continue
        const v = []
        let val = 0, shift = 0
        for (const ch of seg) {
          const d = B64.indexOf(ch)
          val += (d & 31) << shift
          if (d & 32) shift += 5
          else { v.push(val & 1 ? -(val >> 1) : val >> 1); val = 0; shift = 0 }
        }
        gc += v[0]
        if (v.length > 3) { src += v[1]; ol += v[2]; oc += v[3]; segs.push([gc, src, ol, oc]) }
      }
      lines.push(segs)
    }
    return lines
  }
  function sourcePath(s, root, moduleUrl) {
    s = (root ? root.replace(/\/?$/, '/') : '') + s
    if (/^webpack:\/\//.test(s)) return s.replace(/^webpack:\/\/[^/]*\//, '').replace(/^\.\//, '')
    if (/^[a-zA-Z]:[\\/]/.test(s)) return s.replace(/\\/g, '/')
    try { return decodeURIComponent(new URL(s, moduleUrl).pathname).replace(/^\//, '') } catch { return s }
  }
  const maps = new Map()
  function mapFor(url) {
    if (!maps.has(url)) {
      maps.set(url, (async () => {
        const code = await (await fetch(url)).text()
        const m = /\/\/[#@] sourceMappingURL=(\S+)\s*$/.exec(code)
        if (!m) return null
        let json
        if (m[1].startsWith('data:')) {
          const [, meta, data] = /^data:([^,]*),(.*)$/.exec(m[1])
          const text = /base64/.test(meta) ? new TextDecoder().decode(Uint8Array.from(atob(data), (c) => c.charCodeAt(0))) : decodeURIComponent(data)
          json = JSON.parse(text)
        } else json = await (await fetch(new URL(m[1], url))).json()
        return { sources: (json.sources || []).map((s) => sourcePath(s, json.sourceRoot, url)), lines: decodeMappings(json.mappings || '') }
      })().catch(() => null))
    }
    return maps.get(url)
  }
  async function resolveMapped(f) {
    if (!/^https?:/.test(f.file) || IGNORE.test(f.file)) return null
    const map = await mapFor(f.file)
    if (!map) return null
    let best = null
    for (const s of map.lines[f.line1 - 1] || []) { if (s[0] <= f.column1 - 1) best = s; else break }
    const file = best && map.sources[best[1]]
    if (!file || IGNORE.test(file)) return null
    return `${file}:${best[2] + 1}:${best[3] + 1}`
  }

  async function resolveFrames(frames) {
    const fresh = [...new Map(frames.filter((f) => !frameCache.has(frameKey(f))).map((f) => [frameKey(f), f])).values()]
    const next = fresh.filter(isNextFrame)
    if (next.length) {
      const batch = resolveNext(next)
      next.forEach((f, i) => frameCache.set(frameKey(f), batch.then((r) => r[i])))
    }
    for (const f of fresh) if (!isNextFrame(f)) frameCache.set(frameKey(f), resolveMapped(f))
    await Promise.all(frames.map(async (f) => resolvedFrames.set(frameKey(f), await frameCache.get(frameKey(f)))))
  }

  // Locate elements (results are cached per element until the next pick session).
  async function locate(els) {
    const plans = []
    for (const el of new Set(els)) {
      if (!el || el.nodeType !== 1 || locs.has(el) || host.contains(el)) continue
      if (el.hasAttribute(ATTR) || el.hasAttribute(CALL)) {
        const own = el.getAttribute(ATTR), call = el.getAttribute(CALL)
        locs.set(el, { src: own, call: own ? null : call, usedAt: own && call ? call : null })
        continue
      }
      const f = fiberOf(el)
      if (!f) { locs.set(el, null); continue }
      const chain = []
      for (let o = f, i = 0; o && i < 10; o = ownerOf(o), i++) chain.push({ name: i ? nameOf(o) : null, direct: directOf(o), frames: framesOf(stackOf(o)) })
      plans.push({ el, chain })
    }
    if (!plans.length) return
    await resolveFrames(plans.flatMap((p) => p.chain.flatMap((c) => c.frames)))
    const firstUser = (c) => c.direct || c.frames.map((f) => resolvedFrames.get(frameKey(f))).find(Boolean) || null
    for (const { el, chain } of plans) {
      const src = firstUser(chain[0])
      let outer = null
      for (const c of chain.slice(1)) if ((outer = firstUser(c))) break
      locs.set(el, src ? { src, call: null, usedAt: outer } : outer ? { src: null, call: outer, usedAt: null } : null)
    }
  }

  const locOf = (el) => (el && locs.get(el)) || null
  const ancestors = (el) => { const a = []; for (let e = el; e && e.nodeType === 1 && e !== document.documentElement; e = e.parentElement) a.push(e); return a }
  // Nearest element (itself or an ancestor) with a known location.
  const target = (el) => ancestors(el).find((e) => locOf(e)) || null
  // Primary location: where the element is written, else where its component was used.
  const primary = (el) => { const l = locOf(el); return l ? l.src || l.call : null }

  // Every located element under a point, innermost first; this also reaches
  // elements covered by an absolutely positioned layer.
  async function stackAt(x, y) {
    const under = document.elementsFromPoint(x, y).filter((el) => !host.contains(el))
    const all = under.flatMap(ancestors)
    await locate(all)
    const seen = new Set()
    for (const el of all) if (locOf(el)) seen.add(el)
    return [...seen]
  }

  // Locate the whole page up front so hovering is instant (one batched request).
  let scanning = null
  function scanPage() {
    if (!scanning) scanning = locate([...document.body.querySelectorAll('*')]).finally(() => (scanning = null))
    return scanning
  }

  function describe(el) {
    const cls = typeof el.className === 'string' && el.className.trim()
      ? '.' + el.className.trim().split(/\s+/).join('.') : ''
    return el.tagName.toLowerCase() + cls
  }

  function siblingInfo(el) {
    // Elements rendered from the same JSX line (e.g. in a .map()).
    const p = primary(el)
    const same = [...document.body.querySelectorAll(el.tagName)].filter((e) => primary(e) === p)
    return same.length > 1 ? `${same.indexOf(el) + 1}/${same.length}` : null
  }

  function collect(el, comment) {
    const cs = getComputedStyle(el)
    const styles = {}
    for (const k of STYLE_KEYS) styles[k] = cs.getPropertyValue(k)
    const r = el.getBoundingClientRect()
    let html = el.outerHTML.replace(/ data-dv-(src|call)="[^"]*"/g, '')
    if (html.length > 1500) html = html.slice(0, 1500) + '…'
    const loc = locOf(el) || {}
    return {
      source: loc.src || loc.call,
      usedAt: loc.usedAt || null, // where the component containing this element was used
      viaComponent: !loc.src && !!loc.call, // DOM rendered by a library component; source is its call site
      element: describe(el),
      repeated: siblingInfo(el),
      text: (el.innerText || '').trim().slice(0, 200),
      rect: { x: Math.round(r.x), y: Math.round(r.y), width: Math.round(r.width), height: Math.round(r.height) },
      styles,
      html,
      comment,
      page: location.pathname,
    }
  }

  function showBox(el) {
    const r = el.getBoundingClientRect()
    Object.assign(hl.style, { display: 'block', left: r.left + 'px', top: r.top + 'px', width: r.width + 'px', height: r.height + 'px' })
    tag.textContent = `${describe(el)}  ·  ${primary(el)}`
    Object.assign(tag.style, { display: 'block', left: Math.max(0, r.left) + 'px', top: Math.max(0, r.top - 20) + 'px' })
  }
  function hideBox() { hl.style.display = 'none'; tag.style.display = 'none' }

  function renderPins() {
    pins.innerHTML = ''
    pending.forEach(({ el }, i) => {
      if (!el.isConnected) return
      const r = el.getBoundingClientRect()
      const p = document.createElement('div')
      p.className = 'pin' + (i === editing ? ' editing' : '')
      p.textContent = i + 1
      p.title = `#${i + 1}: ${pending[i].item.comment}`
      p.addEventListener('click', (e) => { e.stopPropagation(); openEdit(i) })
      Object.assign(p.style, { left: r.right - 10 + 'px', top: r.top - 10 + 'px' })
      pins.appendChild(p)
    })
    sendBtn.style.display = pending.length ? 'block' : 'none'
    sendBtn.textContent = `Send to agent (${pending.length})`
  }

  function showToast(msg, ms = 3500) {
    toast.textContent = msg
    toast.style.display = 'block'
    clearTimeout(showToast.t)
    if (ms) showToast.t = setTimeout(() => (toast.style.display = 'none'), ms)
  }

  function setActive(on) {
    active = on
    toggleBtn.classList.toggle('on', on)
    if (on) { resetLocations(); scanPage() } // fresh locations: the code may have changed since last time
    else { hideBox(); closePanel() }
  }

  function showSelection(el) {
    selected = el
    showBox(el)
    const loc = locOf(el) || {}
    $('.src').textContent = primary(el) + (!loc.src ? '  (component usage)' : '')
    $('.used').textContent = loc.usedAt ? `used at: ${loc.usedAt}` : ''
    const rep = siblingInfo(el)
    $('.meta').textContent = describe(el) + (rep ? `  (repeated ${rep})` : '')
    $('.up').disabled = depth >= stack.length - 1
    $('.down').disabled = depth <= 0
    $('.depth').textContent = stack.length > 1 ? `${depth + 1} / ${stack.length}` : ''
  }

  function moveDepth(delta) {
    const next = depth + delta
    if (!selected || next < 0 || next >= stack.length) return
    depth = next
    showSelection(stack[depth])
  }

  function placePanel(el) {
    const r = el.getBoundingClientRect()
    const left = Math.min(window.innerWidth - 336, Math.max(16, r.left))
    const top = r.bottom + 240 < window.innerHeight ? r.bottom + 8 : Math.max(16, r.top - 248)
    Object.assign(panel.style, { display: 'block', left: left + 'px', top: top + 'px' })
  }

  // New comment on a clicked element; `under` is every located element at the click point.
  function openPanel(el, under) {
    editing = -1
    panel.classList.remove('edit')
    $('.add').textContent = 'Add comment'
    stack = under
    depth = stack.indexOf(el)
    if (depth < 0) { stack.unshift(el); depth = 0 }
    showSelection(el)
    placePanel(el)
    ta.value = ''
    ta.focus()
    renderPins()
  }

  // Existing comment, opened from its pin: read, edit or delete it.
  function openEdit(i) {
    const { el, item } = pending[i]
    editing = i
    panel.classList.add('edit')
    $('.add').textContent = 'Save'
    $('.badge-no').textContent = `Comment #${i + 1}`
    stack = [el]; depth = 0
    if (el.isConnected) { el.scrollIntoView({ block: 'nearest' }); showSelection(el); placePanel(el) }
    else { selected = el; Object.assign(panel.style, { display: 'block', left: '16px', top: '16px' }) }
    ta.value = item.comment
    ta.focus()
    ta.setSelectionRange(ta.value.length, ta.value.length)
    renderPins()
  }

  function closePanel() {
    selected = null; stack = []; depth = 0
    panel.style.display = 'none'
    if (editing !== -1) { editing = -1; renderPins() }
  }

  function addComment() {
    const text = ta.value.trim()
    if (!selected || !text) return
    if (editing !== -1) pending[editing].item.comment = text
    else pending.push({ el: selected, item: collect(selected, text) })
    closePanel(); hideBox(); renderPins()
  }

  function deleteComment() {
    if (editing === -1) return
    pending.splice(editing, 1)
    editing = -1
    closePanel(); hideBox(); renderPins()
  }

  // ---------- events ----------
  const fromOverlay = (e) => e.composedPath().includes(host)

  let hovered = null
  document.addEventListener('mousemove', (e) => {
    if (!active || selected || fromOverlay(e)) return
    hovered = e.target
    const show = () => { if (hovered !== e.target || selected || !active) return; const el = target(e.target); el ? showBox(el) : hideBox() }
    if (locs.has(e.target)) show()
    else locate(ancestors(e.target)).then(show)
  }, true)

  // Block the page's own click handlers while picking.
  for (const type of ['click', 'mousedown', 'mouseup', 'pointerdown', 'pointerup']) {
    document.addEventListener(type, (e) => {
      if (!active || fromOverlay(e)) return
      e.preventDefault(); e.stopPropagation()
      if (type === 'click') {
        const { clientX: x, clientY: y } = e, clicked = e.target
        stackAt(x, y).then((under) => {
          const el = target(clicked) || under[0]
          if (el) openPanel(el, under)
          else showToast('No source location here (needs a React app running in dev mode)')
        })
      }
    }, true)
  }

  window.addEventListener('scroll', renderPins, true)
  window.addEventListener('resize', renderPins)

  document.addEventListener('keydown', (e) => {
    if (e.altKey && e.code === 'KeyD') { e.preventDefault(); setActive(!active) }
    else if (e.altKey && selected && (e.key === 'ArrowUp' || e.key === 'ArrowDown')) {
      e.preventDefault(); e.stopPropagation(); moveDepth(e.key === 'ArrowUp' ? 1 : -1)
    }
    else if (e.key === 'Escape' && (active || selected)) { selected ? (closePanel(), hideBox()) : setActive(false) }
  }, true)

  ta.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) addComment()
  })
  toggleBtn.addEventListener('click', () => setActive(!active))
  $('.ghost').addEventListener('click', () => { closePanel(); hideBox() })
  $('.up').addEventListener('click', () => { moveDepth(1); ta.focus() })
  $('.down').addEventListener('click', () => { moveDepth(-1); ta.focus() })
  $('.add').addEventListener('click', addComment)
  $('.del').addEventListener('click', deleteComment)

  sendBtn.addEventListener('click', async () => {
    const items = pending.map((p) => p.item)
    sendBtn.disabled = true
    try {
      const res = await fetch('/__dv/comments', {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ items }),
      })
      const data = await res.json()
      if (!res.ok) throw new Error(data.error || res.statusText)
      pending.length = 0
      renderPins()
      setActive(false)
      showToast(`Request #${data.id} queued (${items.length} item(s))`)
    } catch (err) {
      showToast('Send failed: ' + err.message, 6000)
    } finally {
      sendBtn.disabled = false
    }
  })

  // ---------- status from the bridge ----------
  const LABEL = {
    queued: 'queued', sending: 'handing to agent', working: 'agent working…',
    done: 'applied ✅', blocked: 'agent is waiting for approval (check its herdr pane)', error: 'error',
  }
  const es = new EventSource('/__dv/events')
  es.onmessage = (e) => {
    const s = JSON.parse(e.data)
    if (s.state === 'done') resetLocations() // the agent edited files: line numbers may have moved
    const sticky = s.state === 'working' || s.state === 'sending'
    showToast(`Request #${s.id}: ${LABEL[s.state] || s.state}${s.detail ? ' — ' + s.detail : ''}`, sticky ? 0 : 5000)
  }
})()
