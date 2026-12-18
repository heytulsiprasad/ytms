import AVFoundation
import Foundation
import Testing
@testable import YTMKit
@testable import ytms

/// A Jam on one Mac: the person's commands go to the room, and what the room says plays here. Silent songs on real
/// decks, with a pretend room that keeps what it's sent.
@MainActor
struct JamTests {
    @Test func commandsGoToTheRoomNotTheDecks() async throws {
        let player = try await makePlayer()
        let items = ["a", "b", "c"].map(song)
        player.play(items)
        try await hears("a", player)
        let room = Room()
        room.names = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.videoID) })
        player.jam = room

        player.next()
        player.seek(to: 4)
        player.togglePlay()
        player.addToQueue([song("d")])
        player.playNext([song("e")])
        player.jump(to: 2)
        player.remove(atOffsets: [1])
        player.move(fromOffsets: [2], toOffset: 1)
        player.clearUpcoming()
        #expect(room.sent == ["jump b", "seek 4", "playing false", "insert d", "insert next e", "jump c play",
                              "remove b", "move c before b", "clear"])
        #expect(player.queue.map(\.videoID) == ["a", "b", "c"], "nothing changed here before the room says so")
        #expect(player.current?.videoID == "a" && player.isPlaying)
    }

    @Test func theRoomsQueueAroundThePlayingSongLeavesItPlaying() async throws {
        let player = try await makePlayer()
        let items = ["a", "b"].map(song)
        player.play(items)
        try await hears("a", player)
        let room = Room()
        player.jam = room
        let added = song("c")
        player.applyJam([items[0], added, items[1]], current: items[0].id, playing: true, at: player.position)
        #expect(player.queue.map(\.id) == [items[0].id, added.id, items[1].id])
        #expect(player.upNext?.id == added.id)
        #expect(player.source == "Jam")
        try await hears("a", player)
        #expect(room.sent.isEmpty, "what the room said isn't sent back")
    }

    @Test func anotherSongFromTheRoomStartsWhereTheRoomIs() async throws {
        let player = try await makePlayer()
        let items = ["a", "b"].map(song)
        player.play(items)
        try await hears("a", player)
        let room = Room()
        player.jam = room
        player.applyJam(items, current: items[1].id, playing: true, at: 5)
        try await hears("b", player)
        #expect(player.position >= 5)
        player.applyJam(items, current: items[1].id, playing: false, at: player.position)
        #expect(!player.isPlaying)
        try await wait { player.decks.allSatisfy { $0.rate == 0 } }
        #expect(room.sent.isEmpty)
    }

    @Test func aSongPlayedToItsEndTellsTheRoom() async throws {
        let player = try await makePlayer(["a": 1.5, "b": 9])
        let items = ["a", "b"].map(song)
        player.play(items)
        let room = Room()
        room.names = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.videoID) })
        player.jam = room
        try await wait { player.current?.videoID == "b" }
        #expect(room.sent.contains("advance a"))
    }

    @Test func aJamPlaysAtOneSpeedWithNoCrossfade() async throws {
        let player = try await makePlayer()
        // Set here only: `sound` saves itself, and tests running alongside would read 1.5× from there.
        let saved = UserDefaults.standard.object(forKey: "sound")
        player.sound.speed = 1.5
        UserDefaults.standard.set(saved, forKey: "sound")
        player.play(["a", "b"].map(song))
        try await hears("a", player)
        #expect(player.fadeSettings.enabled == player.settings.enabled)
        let room = Room()
        player.jam = room
        #expect(player.speed == 1 && player.decks.allSatisfy { $0.defaultRate == 1 })
        #expect(!player.fadeSettings.enabled)
        player.jam = nil
        #expect(player.speed == 1.5)
    }

    @Test func linksGiveTheirRoomCode() {
        #expect(JamSession.code("ytms://jam/ab12cd34ef") == "AB12CD34EF")
        #expect(JamSession.code(in: URL(string: "ytms://jam/AB12CD34EF")!) == "AB12CD34EF")
        #expect(JamSession.code("AB12CD34EF") == "AB12CD34EF")
        #expect(JamSession.code("short") == nil)
        #expect(JamSession.code("AB12CD34E!") == nil)
        #expect(JamSession.code(in: URL(string: "https://example.com/watch?v=x")!) == nil)
    }

    @Test func aSongFromTheRoomKeepsItsIdAndOnlyYouTubesCovers() throws {
        var item = song("a")
        item.artworkURL = URL(string: "https://lh3.googleusercontent.com/cover=w120")
        let entry = JamWire.Entry(item)
        #expect(entry.queueItem.id == item.id && entry.queueItem.artworkURL == item.artworkURL)
        item.artworkURL = URL(string: "https://tracker.example.com/pixel.png")
        #expect(JamWire.Entry(item).queueItem.artworkURL == nil)
        item.artworkURL = URL(string: "http://i.ytimg.com/vi/a/hq.jpg")
        #expect(JamWire.Entry(item).queueItem.artworkURL == nil, "not over plain http")
    }

    /// Found while building Jam, which swaps queues often: a shorter queue played while a live stream was on index 5
    /// let the stream go, whose `isLive` change published Now Playing with the old index into the new queue.
    @Test func aShorterQueueWhileALiveStreamPlaysIsNoCrash() async throws {
        let file = try await silence(seconds: 30)
        var live = ResolvedStream.local(file, duration: nil, loudnessDb: nil)
        live.isLive = true
        let streams = ["a": ResolvedStream.local(file, duration: 30, loudnessDb: nil), "live": live]
        let player = Player(resolve: { streams[$0]! })
        keepingDefaults { player.autoplay = false }
        player.play((["a", "a", "a", "a", "a", "live"]).map(song), startingAt: 5)
        try await wait { player.isLive }
        #expect(player.isLive)
        player.play([song("a")])
        #expect(player.index == 0 && player.current?.videoID == "a")
    }

    // MARK: - Helpers

    private func makePlayer(_ lengths: [String: Double] = ["a": 30, "b": 30, "c": 30]) async throws -> Player {
        var streams: [String: ResolvedStream] = [:]
        for (id, seconds) in lengths {
            streams[id] = .local(try await silence(seconds: seconds), duration: seconds, loudnessDb: nil)
        }
        let songs = streams
        let player = Player(resolve: { songs[$0]! })
        keepingDefaults { player.autoplay = false }
        return player
    }

    private func hears(_ id: String, _ player: Player) async throws {
        try await wait {
            player.current?.videoID == id && player.isPlaying && player.decks.contains { $0.rate > 0 }
        }
        #expect(player.current?.videoID == id && player.decks.contains { $0.rate > 0 })
    }

    private func wait(for done: () -> Bool) async throws {
        for _ in 0..<200 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}

/// Keeps what the player sends, by song name.
@MainActor
private final class Room: JamLink {
    var isHost = true
    var sent: [String] = []
    var names: [UUID: String] = [:]

    func send(_ op: JamOp) {
        func name(_ id: UUID) -> String { names[id] ?? id.uuidString }
        let line = switch op {
        case let .play(items, _, _): "play " + items.map(\.videoID).joined()
        case .playing(let value): "playing \(value)"
        case .seek(let seconds): "seek \(Int(seconds))"
        case let .jump(id, play): "jump \(name(id))" + (play ? " play" : "")
        case .advance(let from): "advance \(name(from))"
        case let .insert(items, next, _): "insert " + (next ? "next " : "") + items.map(\.videoID).joined()
        case .remove(let ids): "remove " + ids.map(name).joined()
        case let .move(ids, before): "move \(ids.map(name).joined()) before \(before.map(name) ?? "end")"
        case .upcoming(let items): "upcoming " + items.map(\.videoID).joined()
        case .clear: "clear"
        }
        sent.append(line)
    }
}

private func song(_ id: String) -> QueueItem { QueueItem(videoID: id, title: id, artist: "") }
