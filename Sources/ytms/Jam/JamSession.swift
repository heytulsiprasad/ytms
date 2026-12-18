import AppKit
import Observation

/// What the player sends a Jam: the person's commands, as they meant them, for the room to apply for everyone.
enum JamOp {
    case play([QueueItem], current: UUID, position: Double)
    case playing(Bool)
    case seek(Double)
    case jump(UUID, play: Bool)
    /// This Mac played `from` to its end.
    case advance(from: UUID)
    /// `next`: right after the playing song; else before `before`, or at the end of what people queued.
    case insert([QueueItem], next: Bool, before: UUID?)
    case remove([UUID])
    case move([UUID], before: UUID?)
    /// Everything after the playing song, replaced (a radio started mid-song).
    case upcoming([QueueItem])
    case clear
}

/// Where the player sends its commands while in a Jam.
@MainActor protocol JamLink: AnyObject {
    /// Started this Jam: its Autoplay is the one that tops the queue up.
    var isHost: Bool { get }
    func send(_ op: JamOp)
}

/// A Jam: friends' Macs playing one queue together, anyone in control. Each Mac streams the music itself; a small
/// relay (`relay/`, one room per Jam) passes the commands and keeps the queue and the clock.
@MainActor @Observable
final class JamSession: JamLink {
    enum Status: Equatable {
        case off, connecting, live
        case failed(String)
    }

    private(set) var status = Status.off
    private(set) var code: String?
    /// Macs in the room, this one too.
    private(set) var peers = 0
    private(set) var isHost = false
    /// The relay, from Info.plist's `YTMSJamRelay` or the `jamRelay` default; nil and Jam is off.
    let relay: URL?

    /// The link friends open: a page with a button into ytms, and how to get it.
    var link: URL? { code.flatMap { code in relay?.appending(path: "j/\(code)") } }
    var isOn: Bool { status != .off }

    /// The one the app made, for links that open ytms (`AppDelegate`).
    static var shared: JamSession?
    /// A link that came before the app was ready.
    static var pendingCode: String?

    @ObservationIgnored private let player: Player
    @ObservationIgnored private var connection: Task<Void, Never>?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    /// The room's clock minus this Mac's, in seconds.
    @ObservationIgnored private var offset: Double = 0
    @ObservationIgnored private var room: JamWire.State?
    /// This connection has had the room's state.
    @ObservationIgnored private var joined = false

    init(player: Player, relay: URL? = JamSession.configuredRelay) {
        self.player = player
        self.relay = relay
    }

    static var configuredRelay: URL? {
        let text = UserDefaults.standard.string(forKey: "jamRelay")
            ?? Bundle.main.object(forInfoDictionaryKey: "YTMSJamRelay") as? String
        return text.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" || $0.scheme == "http" ? $0 : nil }
    }

    /// Starts a Jam from what's playing; its link is copied once the room is there.
    func start() {
        guard relay != nil, player.current != nil else { return }
        leave()
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let code = String((0..<10).map { _ in alphabet.randomElement()! })
        isHost = true
        connect(code, creating: true)
    }

    /// What starts the room: what's playing here as the hello goes, not as Start was clicked a moment before.
    private func seed() -> String? {
        guard let index = player.index, player.queue.indices.contains(index) else { return nil }
        let items = Array(player.queue[index...])
        return JamWire.fitting(items) { kept in
            JamWire.Hello(create: JamWire.Create(entries: kept.map(JamWire.Entry.init), current: kept[0].id.uuidString,
                                                 playing: self.player.isPlaying, position: self.player.position))
        }
    }

    /// Joins a friend's Jam: the queue here becomes the room's. A link that failed can be tried again.
    func join(_ code: String) {
        guard relay != nil, let code = Self.code(code) else { return }
        if code == self.code, status == .live || status == .connecting { return }
        leave()
        isHost = false
        connect(code, creating: false)
    }

    func leave() {
        connection?.cancel()
        connection = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        if player.jam === self { player.jam = nil }
        room = nil
        code = nil
        peers = 0
        isHost = false
        status = .off
    }

    func copyLink() {
        guard let link else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link.absoluteString, forType: .string)
    }

    /// The room code in `ytms://jam/CODE`, a `…/j/CODE` link, or just `CODE`.
    static func code(_ text: String) -> String? {
        let last = text.split(separator: "/").last.map(String.init) ?? text
        let code = last.uppercased()
        return (8...16).contains(code.count) && code.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? code
            : nil
    }

    /// The room code a link that opened ytms carries, if it's a Jam's.
    static func code(in url: URL) -> String? {
        if url.scheme == "ytms", url.host() == "jam" { return code(url.path()) }
        if let relay = configuredRelay, url.host() == relay.host(), url.path().hasPrefix("/j/") {
            return code(url.path())
        }
        return nil
    }

    // MARK: - Sending

    func send(_ op: JamOp) {
        guard status == .live, let socket, let text = text(op) else { return }
        socket.send(.string(text)) { _ in }   // a failure ends the receive loop, which reconnects
    }

    /// Songs added get ids of their own where the queue already has theirs (the same row added twice).
    private func entries(_ items: [QueueItem]) -> [JamWire.Entry] {
        var taken = Set(player.queue.map(\.id))
        return items.map { item in
            var item = item
            if !taken.insert(item.id).inserted { item.id = UUID() }
            return JamWire.Entry(item)
        }
    }

    private func text(_ op: JamOp) -> String? {
        if case let .play(items, current, position) = op {
            // As much as the room takes, from the picked song on.
            let i = items.firstIndex { $0.id == current } ?? 0
            return JamWire.fitting(Array(items[i...])) { kept in
                JamWire.Command(op: JamWire.Op(k: "play", entries: kept.map(JamWire.Entry.init),
                                               current: current.uuidString, position: position))
            }
        }
        return JamWire.text(JamWire.Command(op: wire(op)))
    }

    private func wire(_ op: JamOp) -> JamWire.Op {
        switch op {
        case .play: return JamWire.Op(k: "play")   // `text(_:)` sends it, cut to fit
        case .playing(let value): return JamWire.Op(k: "playing", value: value)
        case .seek(let position): return JamWire.Op(k: "seek", position: position)
        case let .jump(id, play): return JamWire.Op(k: "jump", eid: id.uuidString, play: play)
        case .advance(let from): return JamWire.Op(k: "advance", from: from.uuidString)
        case let .insert(items, next, before):
            return JamWire.Op(k: "insert", entries: entries(items), next: next, before: before?.uuidString)
        case .remove(let ids): return JamWire.Op(k: "remove", eids: ids.map(\.uuidString))
        case let .move(ids, before):
            return JamWire.Op(k: "move", eids: ids.map(\.uuidString), before: before?.uuidString)
        case .upcoming(let items): return JamWire.Op(k: "upcoming", entries: entries(items))
        case .clear: return JamWire.Op(k: "clear")
        }
    }

    // MARK: - The connection

    private func connect(_ code: String, creating: Bool) {
        guard let relay else { return }
        self.code = code
        status = .connecting
        connection = Task { [weak self] in
            var creating = creating
            var attempt = 0
            while !Task.isCancelled, let self {
                let outcome = await self.session(relay: relay, code: code, creating: creating)
                guard !Task.isCancelled else { return }
                // Until the room's back, this Mac's controls work here: the room's state takes over again on return.
                if self.player.jam === self { self.player.jam = nil }
                switch outcome {
                case .seeded:
                    creating = false   // from now on it's there to join
                    attempt = 0
                case .refused(let why):
                    self.status = .failed(why)
                    return
                case .dropped(let wasLive):
                    if wasLive { attempt = 0 }
                }
                self.status = .connecting
                attempt += 1
                try? await Task.sleep(for: .seconds(min(30, 1 << min(attempt, 5))))
            }
        }
    }

    private enum Outcome {
        /// Joined after creating the room; a reconnect joins it.
        case seeded
        case refused(String)
        case dropped(wasLive: Bool)
    }

    /// One connection to the room, until it drops or is refused.
    private func session(relay: URL, code: String, creating: Bool) async -> Outcome {
        await syncClock(relay)
        guard !Task.isCancelled else { return .dropped(wasLive: false) }   // left, or another Jam, meanwhile
        var components = URLComponents(url: relay.appending(path: "room/\(code)/ws"), resolvingAgainstBaseURL: false)
        components?.scheme = relay.scheme == "http" ? "ws" : "wss"
        guard let url = components?.url else { return .refused("The Jam server's address isn't right.") }
        let socket = URLSession.shared.webSocketTask(with: url)
        socket.maximumMessageSize = 1 << 20
        self.socket = socket
        socket.resume()
        guard let text = creating ? seed() : JamWire.text(JamWire.Hello(create: nil)) else {
            socket.cancel()
            return .refused(String(localized: "Couldn't start the Jam."))
        }
        do { try await socket.send(.string(text)) } catch { return .dropped(wasLive: false) }
        // Protocol pings keep the connection open through routers without waking the room.
        let pinging = Task { [socket] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                socket.sendPing { error in if error != nil { socket.cancel() } }
            }
        }
        defer { pinging.cancel() }
        joined = false
        let drift = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                self?.realign()
            }
        }
        defer { drift.cancel() }
        while !Task.isCancelled {
            guard let message = try? await socket.receive() else { break }
            guard case .string(let text) = message, let received = await JamWire.decode(text) else { continue }
            if let refusal = handle(received, created: creating) {
                socket.cancel(with: .normalClosure, reason: nil)
                return .refused(refusal)
            }
        }
        if self.socket === socket { self.socket = nil }
        return joined && creating ? .seeded : .dropped(wasLive: joined)
    }

    /// What the room said; why it won't have this Mac, if that's what it said.
    private func handle(_ received: JamWire.Received, created: Bool) -> String? {
        let event = received.event
        switch event.t {
        case "state":
            guard let state = event.s else { return nil }
            if !joined {
                joined = true
                status = .live
                player.jam = self
                devLog("jam: \(created ? "started" : "joined"), \(state.entries.count) songs")
                if created { copyLink() }   // now there's a room for it to open
            }
            apply(state, items: received.items)
        case "peers":
            peers = event.n ?? peers
        case "error":
            switch event.code {
            case "notFound": return String(localized: "No Jam at this link.")
            case "exists": return String(localized: "Couldn't start the Jam. Try again.")
            default:
                // Before the room's state, it's the hello it refused: no use trying it again.
                if !joined { return String(localized: "Couldn't start the Jam.") }
                devLog("jam: the room refused a message")
            }
        default: break
        }
        return nil
    }

    // MARK: - The room's state

    private func apply(_ state: JamWire.State, items: [QueueItem]) {
        if let room, state.v < room.v { return }   // an older one, overtaken
        room = state
        guard let current = state.current.flatMap(UUID.init(uuidString:)) else { return }
        player.applyJam(items, current: current, playing: state.playing, at: expected(state))
    }

    /// Where the room's playhead is now.
    private func expected(_ state: JamWire.State) -> Double {
        guard state.playing else { return state.position }
        let now = Date.now.timeIntervalSince1970 + offset
        return max(0, state.position + now - state.at / 1000)
    }

    private func realign() {
        // Not while this Mac is on the next song and the room hasn't yet said so: its clock is the last song's.
        guard status == .live, let room, room.playing, room.current == player.current?.id.uuidString else { return }
        player.alignJam(to: expected(room))
    }

    /// The room's clock: the sample of five with the shortest round trip.
    private func syncClock(_ relay: URL) async {
        var best: (rtt: Double, offset: Double)?
        for _ in 0..<5 {
            let sent = Date.now.timeIntervalSince1970
            var request = URLRequest(url: relay.appending(path: "time"))
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 5
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let time = try? JSONDecoder().decode(JamWire.Time.self, from: data) else { continue }
            let back = Date.now.timeIntervalSince1970, rtt = back - sent
            if rtt < best?.rtt ?? .infinity { best = (rtt, time.now / 1000 - (sent + back) / 2) }
        }
        if let best { offset = best.offset }
    }
}

/// What goes over the wire to the relay (`relay/src/room.ts`).
enum JamWire {
    /// What the relay takes: 1,000 songs (`MAX_ENTRIES`) in a message of 512 KB. A queue played into a Jam is cut
    /// to fit, from its start.
    static let maxEntries = 1000
    static let maxMessage = 400_000

    /// The message for as many of `items` as fit, halving till it does; nil for none.
    static func fitting(_ items: [QueueItem], _ message: ([QueueItem]) -> some Encodable) -> String? {
        var count = min(items.count, maxEntries)
        while count > 0 {
            if let text = text(message(Array(items.prefix(count)))), text.utf8.count <= maxMessage { return text }
            count /= 2
        }
        return nil
    }

    /// A message from the room, read off the main actor: a state carries the whole queue.
    @concurrent static func decode(_ text: String) async -> Received? {
        guard let data = text.data(using: .utf8), let event = try? JSONDecoder().decode(Event.self, from: data)
        else { return nil }
        return Received(event: event, items: event.s?.entries.map(\.queueItem) ?? [])
    }

    /// A message from the room, and its state's songs as the player takes them.
    struct Received: Sendable {
        let event: Event
        let items: [QueueItem]
    }

    struct Entry: Codable, Sendable {
        let eid: String
        let item: QueueItem

        init(_ item: QueueItem) {
            eid = item.id.uuidString
            self.item = item
        }

        /// The song, with the room's id, and a cover only from YouTube's own image hosts: whoever sent it, it's
        /// fetched here.
        var queueItem: QueueItem {
            var song = item
            song.id = UUID(uuidString: eid) ?? UUID()
            let hosts = ["ytimg.com", "googleusercontent.com", "ggpht.com"]
            if let url = song.artworkURL, url.scheme != "https"
                || !hosts.contains(where: { url.host() == $0 || url.host()?.hasSuffix(".\($0)") == true }) {
                song.artworkURL = nil
            }
            return song
        }
    }

    struct Create: Encodable {
        let entries: [Entry]
        let current: String
        let playing: Bool
        let position: Double
    }

    struct Hello: Encodable {
        var t = "hello"
        let create: Create?
    }

    static func text(_ message: some Encodable) -> String? {
        (try? JSONEncoder().encode(message)).flatMap { String(data: $0, encoding: .utf8) }
    }

    // swiftlint:disable:next type_name
    struct Op: Encodable {
        var k: String
        var entries: [Entry]?
        var current: String?
        var position: Double?
        var value: Bool?
        var eid: String?
        var play: Bool?
        var from: String?
        var next: Bool?
        var eids: [String]?
        var before: String?
    }

    struct Command: Encodable {
        var t = "cmd"
        let op: Op
    }

    struct State: Decodable, Sendable {
        let v: Int
        let entries: [Entry]
        let current: String?
        let playing: Bool
        let position: Double
        /// Server milliseconds.
        let at: Double
    }

    struct Event: Decodable, Sendable {
        let t: String
        let s: State?
        let n: Int?
        let code: String?
    }

    struct Time: Decodable {
        let now: Double
    }
}
