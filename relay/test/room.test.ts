// Plain Node, no framework: `pnpm test`. Each check fails loudly with what it expected.
import assert from 'node:assert/strict'
import { apply, create, pause, positionAt, type State } from '../src/room.ts'

const song = (eid: string, extra: Record<string, unknown> = {}) => ({
  eid, item: { videoID: `vid${eid}`.padEnd(11, '_'), title: eid, artist: 'x', ...extra },
})
const start = (eids: string[], now = 0): State => create({ entries: eids.map((e) => song(e)), current: eids[0], playing: true }, now)!

// Two people's changes at once both land: one adds a song while the other pauses.
{
  let s = start(['a', 'b'])
  s = apply(s, { k: 'insert', entries: [song('c')] }, 1000)!
  s = apply(s, { k: 'playing', value: false }, 2000)!
  assert.deepEqual(s.entries.map((e) => e.eid), ['a', 'b', 'c'])
  assert.equal(s.playing, false)
  assert.equal(s.position, 2)
}
// Every Mac reports the end of the same song: it advances once, and a late report can't undo a skip.
{
  let s = start(['a', 'b', 'c'])
  s = apply(s, { k: 'advance', from: 'a' }, 1000)!
  assert.equal(s.current, 'b')
  assert.equal(apply(s, { k: 'advance', from: 'a' }, 1100), null)
  s = apply(s, { k: 'jump', eid: 'c' }, 1200)!
  assert.equal(apply(s, { k: 'advance', from: 'b' }, 1300), null)
  assert.equal(s.current, 'c')
}
// The last song ends: the room stops, on it.
{
  const s = apply(start(['a']), { k: 'advance', from: 'a' }, 5000)!
  assert.equal(s.playing, false)
  assert.equal(s.current, 'a')
}
// Add to Queue goes ahead of Autoplay's songs; Autoplay's own go at the end.
{
  let s = create({ entries: [song('a'), song('auto', { isAutoplay: true })], current: 'a' }, 0)!
  s = apply(s, { k: 'insert', entries: [song('b')] }, 0)!
  assert.deepEqual(s.entries.map((e) => e.eid), ['a', 'b', 'auto'])
  s = apply(s, { k: 'insert', entries: [song('auto2', { isAutoplay: true })] }, 0)!
  assert.deepEqual(s.entries.map((e) => e.eid), ['a', 'b', 'auto', 'auto2'])
  s = apply(s, { k: 'insert', entries: [song('n')], next: true }, 0)!
  assert.deepEqual(s.entries.map((e) => e.eid), ['a', 'n', 'b', 'auto', 'auto2'])
}
// Move, remove (never the playing song), clear and a new Up Next.
{
  let s = start(['a', 'b', 'c', 'd'])
  s = apply(s, { k: 'move', eids: ['d'], before: 'b' }, 0)!
  assert.deepEqual(s.entries.map((e) => e.eid), ['a', 'd', 'b', 'c'])
  s = apply(s, { k: 'remove', eids: ['a', 'b'] }, 0)!
  assert.deepEqual(s.entries.map((e) => e.eid), ['a', 'd', 'c'])
  s = apply(s, { k: 'upcoming', entries: [song('r1'), song('r2')] }, 0)!
  assert.deepEqual(s.entries.map((e) => e.eid), ['a', 'r1', 'r2'])
  s = apply(s, { k: 'clear' }, 0)!
  assert.deepEqual(s.entries.map((e) => e.eid), ['a'])
}
// Bad input changes nothing: unknown command, bad video id, duplicate entries, a jump to a song not queued.
{
  const s = start(['a'])
  assert.equal(apply(s, { k: 'nope' }, 0), null)
  assert.equal(apply(s, { k: 'insert', entries: [{ eid: 'z', item: { videoID: '../etc' } }] }, 0), null)
  assert.equal(apply(s, { k: 'play', entries: [song('a'), song('a')], current: 'a', position: 0 }, 0), null)
  assert.equal(apply(s, { k: 'jump', eid: 'zz' }, 0), null)
  assert.equal(create({ entries: [] }, 0), null)
}
// The clock: playing moves the playhead on, pausing holds it; the last one out pauses the room.
{
  const s = start(['a'], 1000)
  assert.equal(positionAt(s, 4000), 3)
  const paused = pause(s, 4000)
  assert.equal(paused.playing, false)
  assert.equal(positionAt(paused, 99_000), 3)
}
// A report of a song's end that a seek back overtook is dropped: the song isn't near its end any more.
{
  let s = create({ entries: [song('a', { duration: 200 }), song('b')], current: 'a', playing: true, position: 195 }, 0)!
  s = apply(s, { k: 'seek', position: 20 }, 1000)!
  assert.equal(apply(s, { k: 'advance', from: 'a' }, 1500), null)
  s = apply(s, { k: 'seek', position: 198 }, 2000)!
  assert.equal(apply(s, { k: 'advance', from: 'a' }, 4500)!.current, 'b')
}
// A full room makes space from what's been played; with nothing played, it says no.
{
  const many = Array.from({ length: 1000 }, (_, n) => `s${n}`)
  let s = create({ entries: many.map((e) => song(e)), current: 's2' }, 0)!
  s = apply(s, { k: 'insert', entries: [song('x'), song('y')] }, 0)!
  assert.equal(s.entries.length, 1000)
  assert.equal(s.entries[0].eid, 's2', 'the two played songs made room')
  assert.equal(s.entries.at(-1)!.eid, 'y')
  assert.equal(apply(s, { k: 'insert', entries: [song('z')] }, 0), null)
}
console.log('room: all checks passed')
