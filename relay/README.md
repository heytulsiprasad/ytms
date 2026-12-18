# Jam relay

The server behind ytms's Jam: a Cloudflare Worker with one Durable Object per room. The Macs stream the music
themselves; a room only passes commands (`src/room.ts`) and keeps the shared queue and its clock.

| Route | What it is |
|---|---|
| `GET /room/<CODE>/ws` | The room's WebSocket. First message `{"t":"hello"}` joins, `{"t":"hello","create":{…}}` starts it. |
| `GET /time` | The relay's clock, for the Macs to line their playheads up. |
| `GET /j/<CODE>` | What a Jam link opens in a browser: a button into ytms (`ytms://jam/<CODE>`). |

```bash
pnpm install
pnpm test      # the room's rules, in plain Node
pnpm check     # TypeScript
pnpm dev       # http://127.0.0.1:8787; point a debug ytms at it: defaults write com.kasvith.ytms.dev jamRelay http://127.0.0.1:8787
pnpm run deploy
```

The app finds the relay in Info.plist's `YTMSJamRelay` (or the `jamRelay` default); without one, Start a Jam is off.
A room is forgotten a day after its last command; the last one to leave pauses it. Runs on the Workers free plan
(SQLite-backed Durable Objects, WebSocket hibernation, protocol pings that don't wake the room).
