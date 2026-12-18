// A Jam's state and the commands that change it. No Cloudflare APIs here, so `pnpm test` runs it in plain Node.

/** One song in the shared queue. `eid` is the same on every Mac, so a duplicate song is still its own row. */
export interface Entry {
  eid: string
  item: Record<string, unknown>
}

/** What everyone in the room should be hearing. `position` was true at `at` (server ms). */
export interface State {
  v: number
  entries: Entry[]
  current: string | null
  playing: boolean
  position: number
  at: number
}

export type Op =
  | { k: 'play'; entries: Entry[]; current: string; position: number }
  | { k: 'playing'; value: boolean }
  | { k: 'seek'; position: number }
  | { k: 'jump'; eid: string; play?: boolean }
  | { k: 'advance'; from: string }
  | { k: 'insert'; entries: Entry[]; next?: boolean; before?: string | null }
  | { k: 'remove'; eids: string[] }
  | { k: 'move'; eids: string[]; before: string | null }
  | { k: 'upcoming'; entries: Entry[] }
  | { k: 'clear' }

export const MAX_ENTRIES = 1000
const VIDEO_ID = /^[A-Za-z0-9_-]{11}$/
const TEXT_KEYS = ['title', 'artist', 'artistID', 'albumID', 'album', 'artworkURL']
const FLAG_KEYS = ['isVideo', 'isAutoplay', 'isLive', 'isEpisode']

/** A song as a ytms QueueItem encodes it, its fields checked and bounded, or null. */
function cleanEntry(raw: unknown): Entry | null {
  if (typeof raw !== 'object' || raw === null) return null
  const { eid, item } = raw as { eid?: unknown; item?: unknown }
  if (typeof eid !== 'string' || eid.length === 0 || eid.length > 40) return null
  if (typeof item !== 'object' || item === null) return null
  const source = item as Record<string, unknown>
  if (typeof source.videoID !== 'string' || !VIDEO_ID.test(source.videoID)) return null
  const clean: Record<string, unknown> = { videoID: source.videoID, title: '', artist: '' }
  for (const key of TEXT_KEYS) {
    const value = source[key]
    if (typeof value === 'string') clean[key] = value.slice(0, 300)
  }
  for (const key of FLAG_KEYS) {
    if (typeof source[key] === 'boolean') clean[key] = source[key]
  }
  if (typeof source.duration === 'number' && Number.isFinite(source.duration) && source.duration >= 0) {
    clean.duration = source.duration
  }
  return { eid, item: clean }
}

/** Every entry clean, no eid twice; null if any is bad or there are too many. */
export function cleanEntries(raw: unknown, room = MAX_ENTRIES): Entry[] | null {
  if (!Array.isArray(raw) || raw.length > room) return null
  const seen = new Set<string>()
  const entries: Entry[] = []
  for (const r of raw) {
    const entry = cleanEntry(r)
    if (!entry || seen.has(entry.eid)) return null
    seen.add(entry.eid)
    entries.push(entry)
  }
  return entries
}

const finite = (n: unknown): n is number => typeof n === 'number' && Number.isFinite(n) && n >= 0

/** Where the playhead is at `now`. */
export function positionAt(s: State, now: number): number {
  return s.playing ? s.position + (now - s.at) / 1000 : s.position
}

/** A room started from someone's queue: their song, where it is, playing or not. */
export function create(raw: unknown, now: number): State | null {
  const r = raw as { entries?: unknown; current?: unknown; playing?: unknown; position?: unknown }
  const entries = cleanEntries(r?.entries)
  if (!entries || entries.length === 0) return null
  const current = typeof r.current === 'string' && entries.some((e) => e.eid === r.current) ? r.current : entries[0].eid
  return { v: 1, entries, current, playing: r.playing === true, position: finite(r.position) ? r.position : 0, at: now }
}

/**
 * The state after `raw`, or null if it's malformed or changes nothing. Each command says what the person meant
 * (Next, a seek, a song added after another), so two people's changes at once both land.
 */
export function apply(s: State, raw: unknown, now: number): State | null {
  const op = raw as Op
  if (typeof op !== 'object' || op === null) return null
  const ids = new Set(s.entries.map((e) => e.eid))
  const at = (eid: string | null) => (eid === null ? -1 : s.entries.findIndex((e) => e.eid === eid))
  const here = { position: positionAt(s, now), at: now }
  const next = (patch: Partial<State>): State => ({ ...s, ...here, ...patch, v: s.v + 1 })
  switch (op.k) {
    case 'play': {
      const entries = cleanEntries(op.entries)
      if (!entries || !entries.some((e) => e.eid === op.current)) return null
      return next({ entries, current: op.current, playing: true, position: finite(op.position) ? op.position : 0 })
    }
    case 'playing':
      if (typeof op.value !== 'boolean' || op.value === s.playing || s.current === null) return null
      return next({ playing: op.value })
    case 'seek':
      return finite(op.position) && s.current !== null ? next({ position: op.position }) : null
    case 'jump':
      // A song picked from Up Next plays; Next and Previous leave paused music paused, as on one Mac.
      return ids.has(op.eid) ? next({ current: op.eid, position: 0, playing: op.play === true || s.playing }) : null
    case 'advance': {
      // Each Mac reports the song it finished: only the first report for the song still playing counts.
      if (op.from !== s.current) return null
      // Nor one sent before a seek back or a restart that the room took first: the song isn't near its end any more.
      const length = s.entries[at(s.current)]?.item.duration
      if (typeof length === 'number' && length > 0 && positionAt(s, now) < length - 10) return null
      const i = at(s.current)
      const following = s.entries[i + 1]
      return following ? next({ current: following.eid, position: 0 }) : next({ playing: false, position: 0 })
    }
    case 'insert': {
      const added = cleanEntries(op.entries)?.filter((e) => !ids.has(e.eid))
      if (!added || added.length === 0) return null
      // A full room makes space from the songs already played, oldest first.
      const over = s.entries.length + added.length - MAX_ENTRIES
      if (over > 0) {
        if (over > at(s.current)) return null
        s = { ...s, entries: s.entries.slice(over) }
      }
      const playing = at(s.current)
      let index: number
      if (op.next) {
        index = playing + 1
      } else if (typeof op.before === 'string' && ids.has(op.before)) {
        index = Math.max(at(op.before), playing + 1)
      } else {
        // At the end of what people queued, ahead of what Autoplay added.
        const autoplay = s.entries.findIndex((e, n) => n > playing && e.item.isAutoplay === true)
        index = autoplay === -1 || added.every((e) => e.item.isAutoplay === true) ? s.entries.length : autoplay
      }
      const entries = [...s.entries.slice(0, index), ...added, ...s.entries.slice(index)]
      return { ...s, entries, current: s.current ?? added[0].eid, v: s.v + 1 }
    }
    case 'remove': {
      if (!Array.isArray(op.eids)) return null
      const gone = new Set(op.eids.filter((e) => e !== s.current))
      const entries = s.entries.filter((e) => !gone.has(e.eid))
      return entries.length === s.entries.length ? null : { ...s, entries, v: s.v + 1 }
    }
    case 'move': {
      if (!Array.isArray(op.eids)) return null
      const before = op.before ?? null   // left out: to the end
      const moving = new Set(op.eids.filter((e) => ids.has(e)))
      if (moving.size === 0 || (before !== null && (typeof before !== 'string' || moving.has(before)))) return null
      const moved = s.entries.filter((e) => moving.has(e.eid))
      const rest = s.entries.filter((e) => !moving.has(e.eid))
      const index = before === null ? rest.length : rest.findIndex((e) => e.eid === before)
      if (index === -1) return null
      return { ...s, entries: [...rest.slice(0, index), ...moved, ...rest.slice(index)], v: s.v + 1 }
    }
    case 'upcoming': {
      const playing = at(s.current)
      const keep = s.entries.slice(0, playing + 1)
      const kept = new Set(keep.map((e) => e.eid))
      const added = cleanEntries(op.entries, MAX_ENTRIES - keep.length)?.filter((e) => !kept.has(e.eid))
      return added ? { ...s, entries: [...keep, ...added], v: s.v + 1 } : null
    }
    case 'clear': {
      const playing = at(s.current)
      if (playing + 1 >= s.entries.length) return null
      return { ...s, entries: s.entries.slice(0, playing + 1), v: s.v + 1 }
    }
    default:
      return null
  }
}

/** The last person left: the music stops where it is, so whoever comes back isn't minutes past the song's end. */
export function pause(s: State, now: number): State {
  return s.playing ? { ...s, playing: false, position: positionAt(s, now), at: now, v: s.v + 1 } : s
}
