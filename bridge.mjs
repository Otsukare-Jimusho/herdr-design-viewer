#!/usr/bin/env node
// Design Viewer bridge.
//  - Reverse-proxies the dev server (default http://localhost:5173) on :7000
//    and injects overlay.js into every HTML page.
//  - Receives comments from the overlay, writes them to .design-notes/<id>.md
//    in the project, and hands them to a herdr agent one request at a time:
//        herdr agent prompt <agent> "<short prompt>" --wait
//  - Streams request status back to the page (Server-Sent Events).
//
// Usage: node bridge.mjs [--target http://localhost:5173] [--port 7000]
//                        [--agent design] [--project .] [--dry-run]
import http from 'node:http'
import net from 'node:net'
import dns from 'node:dns/promises'
import fs from 'node:fs'
import path from 'node:path'
import { execFile } from 'node:child_process'
import { fileURLToPath } from 'node:url'

const here = path.dirname(fileURLToPath(import.meta.url))
const args = parseArgs(process.argv.slice(2))
const TARGET = new URL(args.target ?? 'http://localhost:5173')
const PORT = Number(args.port ?? 7000)
const AGENT = args.agent ?? 'design'
const PROJECT = path.resolve(args.project ?? '.')
const NOTES_DIR = path.join(PROJECT, '.design-notes')
const DRY_RUN = Boolean(args['dry-run'])
const OVERLAY = path.join(here, 'overlay.js')
const INJECT = '<script src="/__dv/overlay.js" defer></script>'

// ---------------- upstream address ----------------
// "localhost" resolves to both ::1 and 127.0.0.1, and Node falls back from one to the other
// on every connection. Another program can hold the other address on the same port (VS Code's
// port forwarding listens on 127.0.0.1:3000, 3001, ...), so while the dev server restarts or
// after it binds only one family, requests silently reach that other program and the viewer
// shows a different app. Pin the address the dev server answered on first, in the system's
// own lookup order; until then (or if nothing answers) connect by name as before.
let upstreamHost = TARGET.hostname
async function pinUpstream() {
  if (TARGET.hostname !== 'localhost') return
  let addrs
  try { addrs = await dns.lookup('localhost', { all: true, verbatim: true }) } catch { return }
  for (let tries = 0; tries < 30; tries++) {
    for (const { address } of addrs) {
      if (await canConnect(address, Number(TARGET.port))) {
        upstreamHost = address
        log(`dev server address: ${address.includes(':') ? `[${address}]` : address}:${TARGET.port}`)
        return
      }
    }
    await sleep(1000)
  }
}
function canConnect(host, port) {
  return new Promise((resolve) => {
    const s = net.connect({ host, port })
    const done = (ok) => { s.destroy(); resolve(ok) }
    s.setTimeout(1000, () => done(false))
    s.once('connect', () => done(true))
    s.once('error', () => done(false))
  })
}

// ---------------- request queue ----------------
const queue = []
let busy = false
let nextId = 1
const clients = new Set() // SSE responses

function broadcast(status) {
  log(`#${status.id} ${status.state}${status.detail ? ' - ' + status.detail : ''}`)
  const line = `data: ${JSON.stringify(status)}\n\n`
  for (const res of clients) res.write(line)
}

function enqueue(items) {
  const id = nextId++
  const file = writeNotes(id, items)
  queue.push({ id, file, count: items.length })
  broadcast({ id, state: 'queued', detail: `${items.length} item(s)` })
  pump()
  return id
}

async function pump() {
  if (busy || !queue.length) return
  busy = true
  const job = queue.shift()
  try {
    await deliver(job)
  } catch (err) {
    broadcast({ id: job.id, state: 'error', detail: err.message })
  } finally {
    busy = false
    pump()
  }
}

async function deliver(job) {
  const rel = path.relative(PROJECT, job.file).split(path.sep).join('/')
  // Absolute path so the agent opens the file directly instead of globbing for it
  // (a search can wander outside the project and trigger a permission prompt).
  const abs = job.file.split(path.sep).join('/')
  const prompt =
    `[design-viewer #${job.id}] ${job.count} design request(s): ${abs} ` +
    `Open that exact file with Read (do not search for it) and apply the requests to the source. ` +
    `Each item's source (file:line:col, relative to ${PROJECT.split(path.sep).join('/')}) is where to edit. ` +
    `Edit files with the Edit / Write tools, not shell commands. ` +
    `When done, summarize what you changed in one or two lines.`

  if (DRY_RUN) {
    broadcast({ id: job.id, state: 'done', detail: `dry-run: ${rel}` })
    return
  }

  broadcast({ id: job.id, state: 'sending' })
  await herdr(['agent', 'get', AGENT]).catch(() => {
    throw new Error(`herdr agent '${AGENT}' not found`)
  })
  // Wait until the agent is free so we never type into a running turn.
  await herdr(['agent', 'wait', AGENT, '--until', 'idle', '--until', 'done', '--timeout', '1800000'])

  broadcast({ id: job.id, state: 'working' })
  let state = await submitPrompt(job.id, prompt)
  while (state === 'blocked') {
    // Permission prompt or question in the agent pane: the user answers it there.
    broadcast({ id: job.id, state: 'blocked' })
    state = await promptState(['agent', 'wait', AGENT, '--until', 'idle', '--until', 'done', '--until', 'working', '--timeout', '1800000'])
    if (state === 'working') {
      broadcast({ id: job.id, state: 'working' })
      state = await promptState(['agent', 'wait', AGENT, '--timeout', '1800000'])
    }
  }
  broadcast({ id: job.id, state: 'done' })
}

// herdr can accept a prompt that never reaches the agent's input (seen right
// after an agent starts). On agent_prompt_stalled, look at the agent's screen:
// text still in the input box -> press Enter; nothing there -> send it again.
async function submitPrompt(id, prompt) {
  const marker = `[design-viewer #${id}]`
  for (let attempt = 1; ; attempt++) {
    try {
      return await promptState(['agent', 'prompt', AGENT, prompt, '--wait', '--timeout', '1800000'])
    } catch (err) {
      if (err.code !== 'agent_prompt_stalled' || attempt >= 3) throw err
      log(`#${id} prompt stalled (attempt ${attempt}), retrying`)
      await sleep(1500)
      const screen = await herdr(['agent', 'read', AGENT, '--source', 'visible']).catch(() => '')
      if (screen.includes(marker)) {
        await herdr(['agent', 'send-keys', AGENT, 'enter'])
        // Wait for the turn to start (not the idle state it is still in), then for it to end.
        const started = await promptState(['agent', 'wait', AGENT, '--until', 'working', '--until', 'blocked', '--timeout', '15000'])
        if (started === 'blocked') return 'blocked'
        return await promptState(['agent', 'wait', AGENT, '--timeout', '1800000'])
      }
    }
  }
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms))

async function promptState(cmd) {
  const out = await herdr(cmd)
  return findStatus(out) ?? 'done'
}

// Pull the agent status out of herdr's JSON response, wherever it sits.
function findStatus(text) {
  try {
    const seen = []
    JSON.stringify(JSON.parse(text), (k, v) => {
      if ((k === 'agent_status' || k === 'status' || k === 'state') && typeof v === 'string') seen.push(v)
      return v
    })
    return seen.find((s) => ['idle', 'done', 'blocked', 'working', 'unknown'].includes(s))
  } catch {
    return undefined
  }
}

function herdr(argv) {
  return new Promise((resolve, reject) => {
    execFile(process.env.HERDR_BIN_PATH || 'herdr', argv, { windowsHide: true, maxBuffer: 10 * 1024 * 1024 }, (err, stdout, stderr) => {
      if (err) {
        let msg = stderr.trim() || err.message
        let code
        try { const e = JSON.parse(msg).error; code = e?.code; msg = e?.message ?? msg } catch {}
        reject(Object.assign(new Error(msg), { code }))
      } else resolve(stdout)
    })
  })
}

// ---------------- notes file ----------------
function writeNotes(id, items) {
  fs.mkdirSync(NOTES_DIR, { recursive: true })
  const stamp = new Date().toISOString().replace(/[:.]/g, '-')
  const file = path.join(NOTES_DIR, `${String(id).padStart(3, '0')}-${stamp}.md`)
  const parts = [`# Design request #${id}`, '', `${items.length} item(s) from the design viewer.`, '']
  items.forEach((it, i) => {
    parts.push(
      `## ${i + 1}. ${it.comment.split('\n')[0].slice(0, 60)}`,
      '',
      it.viaComponent
        ? `- **source**: \`${it.source}\` (the element is rendered by a component used on this line, e.g. <Link>; change the props/className there)`
        : `- **source**: \`${it.source}\``,
      it.usedAt ? `- **used at**: \`${it.usedAt}\` (this component instance; change here if only this usage should differ)` : '',
      `- **element**: \`${it.element}\`${it.repeated ? ` (repeated element ${it.repeated}, same source line)` : ''}`,
      `- **page**: ${it.page}`,
      `- **size**: ${it.rect.width}×${it.rect.height} at (${it.rect.x}, ${it.rect.y})`,
      it.text ? `- **text**: ${it.text.replace(/\s+/g, ' ')}` : '',
      '',
      '**Request:**',
      '',
      it.comment.split('\n').map((l) => `> ${l}`).join('\n'),
      '',
      '<details><summary>computed styles</summary>',
      '',
      '```css',
      Object.entries(it.styles).map(([k, v]) => `${k}: ${v};`).join('\n'),
      '```',
      '</details>',
      '',
      '<details><summary>rendered HTML</summary>',
      '',
      '```html',
      it.html,
      '```',
      '</details>',
      '',
    )
  })
  fs.writeFileSync(file, parts.filter((l) => l !== null).join('\n'))
  return file
}

// ---------------- HTTP server ----------------
const server = http.createServer(async (req, res) => {
  if (req.url === '/__dv/overlay.js') {
    res.writeHead(200, { 'content-type': 'text/javascript; charset=utf-8', 'cache-control': 'no-store' })
    return fs.createReadStream(OVERLAY).pipe(res)
  }
  if (req.url === '/__dv/events') {
    res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-store', connection: 'keep-alive' })
    res.write(': connected\n\n')
    clients.add(res)
    req.on('close', () => clients.delete(res))
    return
  }
  if (req.url === '/__dv/comments' && req.method === 'POST') {
    const refused = refuseForeign(req)
    if (refused) {
      log(`refused a comment request: ${refused}`)
      return json(res, 403, { error: refused })
    }
    try {
      const body = JSON.parse(await readBody(req))
      const items = Array.isArray(body.items) ? body.items.filter((i) => i && i.source && i.comment) : []
      if (!items.length) return json(res, 400, { error: 'no comments' })
      return json(res, 200, { id: enqueue(items) })
    } catch (err) {
      return json(res, 400, { error: err.message })
    }
  }
  proxy(req, res)
})

function proxy(req, res) {
  const headers = { ...req.headers, host: TARGET.host }
  delete headers['accept-encoding'] // keep HTML uncompressed so we can inject
  const upstream = http.request(
    { hostname: upstreamHost, port: TARGET.port, path: req.url, method: req.method, headers },
    (up) => {
      const type = up.headers['content-type'] || ''
      if (!type.includes('text/html')) {
        res.writeHead(up.statusCode, up.headers)
        return up.pipe(res)
      }
      const chunks = []
      up.on('data', (c) => chunks.push(c))
      up.on('end', () => {
        let html = Buffer.concat(chunks).toString('utf8')
        html = html.includes('</head>') ? html.replace('</head>', `${INJECT}</head>`) : html + INJECT
        const out = { ...up.headers }
        delete out['content-length']
        delete out['content-encoding']
        res.writeHead(up.statusCode, out)
        res.end(html)
      })
    },
  )
  upstream.on('error', (err) => {
    res.writeHead(502, { 'content-type': 'text/plain; charset=utf-8' })
    res.end(`cannot reach the dev server (${TARGET.href}): ${err.message}`)
  })
  req.pipe(upstream)
}

// WebSocket passthrough (Vite HMR).
server.on('upgrade', (req, socket, head) => {
  const up = net.connect(Number(TARGET.port), upstreamHost, () => {
    const lines = [`${req.method} ${req.url} HTTP/${req.httpVersion}`]
    for (let i = 0; i < req.rawHeaders.length; i += 2) {
      const [k, v] = [req.rawHeaders[i], req.rawHeaders[i + 1]]
      lines.push(`${k}: ${k.toLowerCase() === 'host' ? TARGET.host : v}`)
    }
    up.write(lines.join('\r\n') + '\r\n\r\n')
    if (head?.length) up.write(head)
    up.pipe(socket).pipe(up)
  })
  up.on('error', () => socket.destroy())
  socket.on('error', () => up.destroy())
})

server.listen(PORT, '127.0.0.1', () => {
  log(`http://localhost:${PORT}  →  ${TARGET.href}`)
  log(`agent: ${AGENT}${DRY_RUN ? ' (dry-run)' : ''}   notes: ${NOTES_DIR}`)
  pinUpstream()
})

// ---------------- utils ----------------
function readBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0
    const chunks = []
    req.on('data', (c) => {
      size += c.length
      if (size > 5 * 1024 * 1024) { reject(new Error('too large')); req.destroy() }
      chunks.push(c)
    })
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')))
    req.on('error', reject)
  })
}

// Comments become instructions for an agent that edits files without asking, so only the
// viewer page itself may send them. Any other site open in the browser could otherwise
// POST here (a text/plain form post needs no CORS preflight), and a DNS-rebinding page
// would reach us under its own host name.
const LOCAL_HOSTS = new Set([`localhost:${PORT}`, `127.0.0.1:${PORT}`, `[::1]:${PORT}`])
function refuseForeign(req) {
  if (!LOCAL_HOSTS.has(String(req.headers.host).toLowerCase())) return `unexpected host: ${req.headers.host}`
  const origin = req.headers.origin
  if (origin !== undefined) {
    let host
    try { host = new URL(origin).host.toLowerCase() } catch { return `bad origin: ${origin}` }
    if (!LOCAL_HOSTS.has(host)) return `cross-origin request from ${origin}`
  }
  if (req.headers['sec-fetch-site'] && !['same-origin', 'none'].includes(req.headers['sec-fetch-site'])) {
    return `cross-site request (${req.headers['sec-fetch-site']})`
  }
  if (!/^application\/json\b/i.test(req.headers['content-type'] || '')) return 'content-type must be application/json'
  return null
}

function json(res, code, obj) {
  res.writeHead(code, { 'content-type': 'application/json; charset=utf-8' })
  res.end(JSON.stringify(obj))
}

function parseArgs(argv) {
  const out = {}
  for (let i = 0; i < argv.length; i++) {
    if (!argv[i].startsWith('--')) continue
    const key = argv[i].slice(2)
    const next = argv[i + 1]
    if (next === undefined || next.startsWith('--')) out[key] = true
    else { out[key] = next; i++ }
  }
  return out
}

function log(msg) {
  console.log(`[design-viewer] ${msg}`)
}
