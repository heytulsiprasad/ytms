// ytms Jam relay: a Worker in front of one Durable Object per room. The Macs stream music themselves; the room
// only passes commands and keeps the shared queue and clock.
import { DurableObject } from 'cloudflare:workers'
import { apply, create, pause, type State } from './room.ts'

interface Env {
  ROOMS: DurableObjectNamespace<Room>
  /** The Terminal line an invite page gives to install ytms (wrangler.jsonc's vars). */
  INSTALL_COMMAND?: string
}

const CODE = /^[A-Z0-9]{8,16}$/
const DAY = 24 * 60 * 60 * 1000
const MAX_MESSAGE = 512 * 1024

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url)
    // The Macs read the room's clock here to line their playheads up; a plain Worker, so it never wakes a room.
    if (url.pathname === '/time') {
      return Response.json({ now: Date.now() }, { headers: { 'cache-control': 'no-store' } })
    }
    const ws = url.pathname.match(/^\/room\/([A-Z0-9]+)\/ws$/)
    if (ws && CODE.test(ws[1])) {
      if (request.headers.get('upgrade') !== 'websocket') return new Response('Expected a WebSocket', { status: 426 })
      return env.ROOMS.get(env.ROOMS.idFromName(ws[1])).fetch(request)
    }
    const invite = url.pathname.match(/^\/j\/([A-Z0-9]+)$/)
    if (invite && CODE.test(invite[1])) return invitePage(invite[1], env.INSTALL_COMMAND)
    return new Response('Not found', { status: 404 })
  },
}

/** What a Jam link opens in a browser: a button into ytms, and how to get ytms if it isn't there. */
function invitePage(code: string, install = 'curl -fsSL https://ytms.kasvith.me/install.sh | sh'): Response {
  const deep = `ytms://jam/${code}`
  const html = `<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Join a Jam on ytms</title>
<style>:root{color-scheme:light dark;font-family:-apple-system,system-ui,sans-serif}
body{margin:0;min-height:100vh;display:grid;place-items:center;background:Canvas;color:CanvasText}
main{max-width:420px;padding:24px;text-align:center}a.b{display:inline-block;margin:20px 0;padding:12px 22px;
border-radius:999px;background:#e5484d;color:#fff;text-decoration:none;font-weight:600}
code{display:block;padding:10px;border-radius:8px;background:color-mix(in srgb,CanvasText 8%,transparent);
font-size:13px;word-break:break-all}p{opacity:.75}</style></head><body><main>
<h1>You're invited to a Jam</h1><p>Listen together in ytms, the YouTube Music app for Mac.</p>
<a class="b" href="${deep}">Open in ytms</a>
<p>No ytms yet? Paste this in Terminal, then open this link again:</p>
<code>${escape(install)}</code>
</main><script>location.href=${JSON.stringify(deep)}</script></body></html>`
  return new Response(html, { headers: { 'content-type': 'text/html; charset=utf-8' } })
}

const escape = (text: string) =>
  text.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]!)

export class Room extends DurableObject<Env> {
  private state: State | null = null
  private loaded = false
  /** When the room's expiry was last pushed back; in memory, so at worst it's pushed again after a wake. */
  private expirySetAt = 0

  async fetch(): Promise<Response> {
    const pair = new WebSocketPair()
    this.ctx.acceptWebSocket(pair[1])
    return new Response(null, { status: 101, webSocket: pair[0] })
  }

  private async load(): Promise<State | null> {
    if (!this.loaded) {
      this.state = (await this.ctx.storage.get<State>('state')) ?? null
      this.loaded = true
    }
    return this.state
  }

  private async save(state: State) {
    this.state = state
    await this.ctx.storage.put('state', state)
    const now = Date.now()
    // At most hourly: each write counts against the free plan's daily writes.
    if (now - this.expirySetAt > 60 * 60 * 1000) {
      this.expirySetAt = now
      await this.ctx.storage.setAlarm(now + DAY)
    }
  }

  private broadcast(message: unknown, except?: WebSocket) {
    const text = JSON.stringify(message)
    for (const ws of this.ctx.getWebSockets()) {
      if (ws !== except) ws.send(text)
    }
  }

  private send(ws: WebSocket, message: unknown) {
    ws.send(JSON.stringify(message))
  }

  private sendState(state: State, to?: WebSocket) {
    const message = { t: 'state', s: state, now: Date.now() }
    if (to) this.send(to, message)
    else this.broadcast(message)
  }

  private peers(leaving?: WebSocket) {
    const n = this.ctx.getWebSockets().filter((ws) => ws !== leaving).length
    this.broadcast({ t: 'peers', n }, leaving)
  }

  async webSocketMessage(ws: WebSocket, data: string | ArrayBuffer) {
    if (typeof data !== 'string' || data.length > MAX_MESSAGE) return this.send(ws, { t: 'error', code: 'bad' })
    let message: { t?: string; create?: unknown; op?: unknown }
    try {
      message = JSON.parse(data)
    } catch {
      return this.send(ws, { t: 'error', code: 'bad' })
    }
    const state = await this.load()
    const now = Date.now()
    if (message.t === 'hello') {
      if (message.create !== undefined) {
        // Only an explicit Start a Jam seeds a room; a join never shares the joiner's own queue.
        if (state) return this.send(ws, { t: 'error', code: 'exists' })
        const fresh = create(message.create, now)
        if (!fresh) return this.send(ws, { t: 'error', code: 'bad' })
        await this.save(fresh)
        this.sendState(fresh, ws)
      } else {
        if (!state) return this.send(ws, { t: 'error', code: 'notFound' })
        this.sendState(state, ws)
      }
      return this.peers()
    }
    if (message.t === 'cmd' && state) {
      const changed = apply(state, message.op, now)
      if (!changed) return this.sendState(state, ws)   // nothing changed: the sender goes back to what's true
      await this.save(changed)
      return this.sendState(changed)
    }
    this.send(ws, { t: 'error', code: 'bad' })
  }

  async webSocketClose(ws: WebSocket) {
    this.peers(ws)
    const left = this.ctx.getWebSockets().filter((other) => other !== ws).length
    const state = await this.load()
    if (left === 0 && state?.playing) await this.save(pause(state, Date.now()))
  }

  async webSocketError(ws: WebSocket) {
    await this.webSocketClose(ws)
  }

  /** A day with nobody in the room: it's forgotten. */
  async alarm() {
    if (this.ctx.getWebSockets().length > 0) {
      await this.ctx.storage.setAlarm(Date.now() + DAY)
      return
    }
    await this.ctx.storage.deleteAll()
    this.state = null
  }
}
