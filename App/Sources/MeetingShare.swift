import Combine
import CryptoKit
import Foundation
import Network
import os.lock

/// Meeting sharing. One Cherri runs the meeting and **hosts**; other
/// Cherris **view**, mirroring its transcript and Call Insight output live.
/// Two ways to reach a host, both gated by its join code:
///
/// - **Nearby, peer to peer** — the host listens on the local network,
///   advertised over Bonjour, and viewers connect straight to it. The link
///   is TLS keyed by the join code (pre-shared key). No server involved.
/// - **Anywhere, through a relay** — host and viewers each dial out to a
///   small relay (see `relay/`), which forwards frames between them. Frames
///   are encrypted end to end with a key derived from the join code, and
///   the relay room is a one-way hash of it: the relay never sees the code
///   or a word of the meeting.
///
/// Either way a frame is the same JSON (`ShareFrame`) — or, for the
/// meeting's sound, a binary audio frame (see ShareAudio.swift) that rides
/// the same links.

// MARK: - Wire model

/// What a viewer needs to label the content the way the host sees it.
struct SharedMeta: Codable, Equatable {
    var hostName = ""
    var projectName = ""
    var meetingTitle = ""
    var isRunning = false
    var liveMode = false
    var dubsMeeting = false
    var dubsMine = false
    var transcribeOnly = false
    var insightEnabled = false
    var meetingLanguageCode = "en"
    var userLanguageCode = "en"
    /// The host is sending the meeting's sound too. Optional: hosts from
    /// before audio sharing don't say.
    var audio: Bool?
}

struct SharedCaption: Codable, Equatable, Identifiable {
    let id: UUID
    /// The host's own voice (false: the other side of the meeting).
    var you: Bool
    var text: String
    var isFinal: Bool
    var isTranslation: Bool
}

struct SharedItem: Codable, Equatable {
    let id: Int
    var date: Date
    var text: String
    var stale: Bool
}

struct SharedAsked: Codable, Equatable {
    let id: Int
    var date: Date
    var question: String
    var suggestions: [String]
    var pending: Bool
    var stale: Bool
}

/// The whole Call Insight output. Small and slow-moving, so it is always
/// sent whole.
struct SharedInsight: Codable, Equatable {
    var insights: [SharedItem] = []
    var recommendations: [SharedItem] = []
    var questions: [SharedItem] = []
    var asked: [SharedAsked] = []
    var summary = ""
    var thinking = false
}

/// Everything a host shares, as of now.
struct SharedState: Equatable {
    var meta = SharedMeta()
    var captions: [SharedCaption] = []
    var insight = SharedInsight()
}

/// One message on the link. Every field is optional: a frame carries only
/// what changed, and unknown fields from a newer version are ignored.
struct ShareFrame: Codable {
    /// Viewer → host: who is watching.
    var hello: String?
    /// Viewer → host, relay only: the viewer's id (the relay doesn't say
    /// who a frame came from).
    var from: String?
    /// Viewer → host, relay only: send me the whole picture again.
    var sync: Bool?
    var meta: SharedMeta?
    /// Lines to add or update (matched by id) — or the complete list when
    /// `replaceCaptions` is set.
    var captions: [SharedCaption]?
    var replaceCaptions: Bool?
    var insight: SharedInsight?
    /// Sharing was turned off (host), or the viewer left.
    var bye: Bool?
}

// MARK: - End-to-end encryption for the relay

/// Everything the relay path derives from the join code: the room to meet
/// in, and the key that seals each frame.
struct ShareCipher {
    /// 32 hex characters — all the relay ever learns.
    let room: String
    private let key: SymmetricKey

    init(code: String) {
        let material = SymmetricKey(data: Data(MeetingShare.normalize(code).utf8))
        let salt = Data("cherri-share-v1".utf8)
        key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: material, salt: salt, info: Data("frames".utf8), outputByteCount: 32)
        let roomKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: material, salt: salt, info: Data("room".utf8), outputByteCount: 16)
        room = roomKey.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
    }

    func seal(_ plain: Data) -> Data? {
        try? ChaChaPoly.seal(plain, using: key).combined
    }

    /// nil for anything not sealed with this code.
    func open(_ sealed: Data) -> Data? {
        guard let box = try? ChaChaPoly.SealedBox(combined: sealed) else { return nil }
        return try? ChaChaPoly.open(box, using: key)
    }
}

// MARK: - Relay connection

/// A WebSocket to the relay that keeps itself connected: it retries with a
/// short backoff until stopped. All state is owned by `queue`; callbacks
/// fire there.
final class RelayLink: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    /// Connected (again).
    var onOpen: (() -> Void)?
    var onMessage: ((Data) -> Void)?
    /// The connection is down and being retried — with the reason.
    var onDown: ((String) -> Void)?

    private let url: URL
    private let queue: DispatchQueue
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var isOpen = false
    private var stopped = false
    private var retryDelay: TimeInterval = 1
    private var pinger: DispatchSourceTimer?
    /// Messages handed to the socket and not yet written out.
    private var unsent = 0
    /// With this many waiting, the connection is behind: sound is dropped
    /// rather than sent late.
    private static let droppableBacklog = 12

    init(url: URL, queue: DispatchQueue) {
        self.url = url
        self.queue = queue
    }

    func start() {
        queue.async { [self] in connect() }
    }

    /// `droppable`: skip this message if the connection is behind (audio —
    /// late is worse than missing).
    func send(_ data: Data, droppable: Bool = false) {
        queue.async { [self] in
            guard isOpen, let task else { return }
            if droppable, unsent >= Self.droppableBacklog { return }
            unsent += 1
            task.send(.data(data)) { [weak self] error in
                guard let self else { return }
                self.queue.async {
                    if task === self.task { self.unsent -= 1 }
                    if let error { self.dropped(task, error.localizedDescription) }
                }
            }
        }
    }

    /// Closes for good, optionally delivering one last message first.
    func stop(sending last: Data? = nil) {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            pinger?.cancel()
            pinger = nil
            let task = self.task
            let session = self.session
            self.task = nil
            self.session = nil
            if let last, isOpen, let task {
                task.send(.data(last)) { _ in
                    task.cancel(with: .normalClosure, reason: nil)
                    session?.finishTasksAndInvalidate()
                }
            } else {
                task?.cancel(with: .goingAway, reason: nil)
                session?.invalidateAndCancel()
            }
            isOpen = false
        }
    }

    private func connect() {
        guard !stopped, task == nil else { return }
        if session == nil {
            let callbacks = OperationQueue()
            callbacks.underlyingQueue = queue
            callbacks.maxConcurrentOperationCount = 1
            session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: callbacks)
        }
        guard let task = session?.webSocketTask(with: url) else { return }
        task.maximumMessageSize = 4 << 20
        self.task = task
        unsent = 0
        task.resume()
        receive(on: task)
    }

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard task === self.task, !self.stopped else { return }
                switch result {
                case .success(.data(let data)):
                    self.onMessage?(data)
                    self.receive(on: task)
                case .success:
                    self.receive(on: task)
                case .failure(let error):
                    self.dropped(task, error.localizedDescription)
                }
            }
        }
    }

    private func dropped(_ task: URLSessionWebSocketTask, _ reason: String) {
        guard task === self.task, !stopped else { return }
        self.task = nil
        isOpen = false
        pinger?.cancel()
        pinger = nil
        task.cancel()
        onDown?(reason)
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 10)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
    }

    /// Pings notice a dead connection that would otherwise sit silent.
    private func startPinger(for task: URLSessionWebSocketTask) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self] in
            task.sendPing { error in
                guard let self, let error else { return }
                self.queue.async { self.dropped(task, error.localizedDescription) }
            }
        }
        pinger?.cancel()
        pinger = timer
        timer.resume()
    }

    // The delegate queue runs on `queue`.

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        guard webSocketTask === task, !stopped else { return }
        isOpen = true
        retryDelay = 1
        startPinger(for: webSocketTask)
        onOpen?()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let text = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        dropped(webSocketTask, text.isEmpty ? "The relay closed the connection." : text)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let socket = task as? URLSessionWebSocketTask else { return }
        dropped(socket, error?.localizedDescription ?? "The relay closed the connection.")
    }
}

// MARK: - One connection

/// A framed, encrypted connection to the other side. All of its state is
/// owned by `queue`; callbacks fire there.
final class ShareLink: @unchecked Sendable {
    let id = UUID()
    var onReady: (() -> Void)?
    var onFrame: ((ShareFrame) -> Void)?
    /// A binary audio frame (see ShareAudio.swift).
    var onAudio: ((Data) -> Void)?
    /// Fires exactly once, however the link ended.
    var onClosed: ((NWError?) -> Void)?

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var ready = false
    private var closed = false
    /// Frames handed to the connection and not yet written out.
    private var backlog = 0
    private var lastWaitingError: NWError?

    private static let maxFrameBytes = 8 << 20
    /// A peer this far behind is dropped rather than buffered forever.
    private static let maxBacklog = 400
    /// Sound is dropped, not queued, once this many frames are waiting.
    private static let audioBacklog = 12

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    /// Opens the link; gives up if it isn't ready within `timeout`.
    func start(timeout: TimeInterval) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard !self.ready, !self.closed else { return }
                self.ready = true
                self.onReady?()
                self.receiveHeader()
            case .waiting(let error):
                // Nothing listening, or the handshake was refused (wrong
                // code): no point sitting out the timeout.
                if case .posix(let code) = error, code == .ECONNREFUSED {
                    self.finish(error)
                } else if case .tls = error {
                    self.finish(error)
                } else {
                    self.lastWaitingError = error
                }
            case .failed(let error):
                self.finish(error)
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, !self.ready else { return }
            self.finish(self.lastWaitingError ?? .posix(.ETIMEDOUT))
        }
    }

    /// Sends one encoded frame. Safe from any thread. `droppable`: skip it
    /// if the peer is behind (audio — late is worse than missing).
    func send(_ payload: Data, thenClose: Bool = false, droppable: Bool = false) {
        queue.async { [self] in
            guard !closed, ready else { return }
            if droppable, backlog >= Self.audioBacklog { return }
            guard backlog < Self.maxBacklog else {
                finish(.posix(.ENOBUFS))
                return
            }
            backlog += 1
            var packet = Data(capacity: payload.count + 4)
            withUnsafeBytes(of: UInt32(payload.count).bigEndian) { packet.append(contentsOf: $0) }
            packet.append(payload)
            connection.send(content: packet, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.backlog -= 1
                if let error {
                    self.finish(error)
                } else if thenClose {
                    self.finish(nil)
                }
            })
        }
    }

    func close() {
        queue.async { [self] in finish(nil) }
    }

    private func finish(_ error: NWError?) {
        guard !closed else { return }
        closed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClosed?(error)
    }

    private func receiveHeader() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
            guard let self, !self.closed else { return }
            guard let data, data.count == 4 else {
                self.finish(error)
                return
            }
            let length = data.reduce(0) { ($0 << 8) | Int($1) }
            guard length > 0, length <= Self.maxFrameBytes else {
                self.finish(.posix(.EMSGSIZE))
                return
            }
            self.receiveBody(length)
        }
    }

    private func receiveBody(_ length: Int) {
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, _, error in
            guard let self, !self.closed else { return }
            guard let data, data.count == length else {
                self.finish(error)
                return
            }
            // An undecodable frame is skipped, not fatal.
            if ShareAudioWire.isAudio(data) {
                self.onAudio?(data)
            } else if let frame = try? JSONDecoder().decode(ShareFrame.self, from: data) {
                self.onFrame?(frame)
            }
            self.receiveHeader()
        }
    }
}

// MARK: - Where the host's audio goes

/// The links audio frames are sent down. Set on the main thread as viewers
/// come and go; read on the audio sender's queue, so sound never waits for
/// the main thread.
final class ShareAudioRoutes: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var direct: [ShareLink] = []
    private var relay: RelayLink?
    private var cipher: ShareCipher?

    func set(direct: [ShareLink], relay: RelayLink?, cipher: ShareCipher?) {
        os_unfair_lock_lock(&lock)
        self.direct = direct
        self.relay = relay
        self.cipher = cipher
        os_unfair_lock_unlock(&lock)
    }

    func send(_ frame: Data) {
        os_unfair_lock_lock(&lock)
        let direct = direct
        let relay = relay
        let cipher = cipher
        os_unfair_lock_unlock(&lock)
        for link in direct { link.send(frame, droppable: true) }
        if let relay, let sealed = cipher?.seal(frame) { relay.send(sealed, droppable: true) }
    }
}

// MARK: - Host and viewer

@MainActor
final class MeetingShare: ObservableObject {

    enum Role { case off, hosting, viewing }

    /// The viewer's connection to a host.
    enum Link: Equatable {
        case idle
        case connecting(String)
        case connected(String)
        /// The link dropped mid-meeting and is being re-established.
        case reconnecting(String)
        /// Couldn't connect, or the meeting ended — with the reason.
        case ended(String)
    }

    /// The host's connection to the relay.
    enum RelayStatus: Equatable {
        /// No relay address set: nearby sharing only.
        case notSetUp
        case connecting
        case online
        case offline(String)
    }

    struct Viewer: Identifiable, Equatable {
        let id: UUID
        var name: String
        /// Watching through the relay rather than a direct connection.
        var viaRelay: Bool
    }

    struct DiscoveredHost: Identifiable, Equatable {
        var id: String { name }
        let name: String
        let endpoint: NWEndpoint
    }

    static let serviceType = "_cherri-share._tcp"
    /// Relay used until another is entered in the share panel — the
    /// deployed `relay/` Worker — so sharing across the internet needs no
    /// setup. Clearing the field in the panel turns the relay off.
    static let defaultRelay = "wss://cherri-relay.missingcorner.workers.dev"
    /// Relays that no longer exist. A saved setting or an old invite that
    /// names one is moved to `defaultRelay` instead of failing to connect.
    nonisolated static let retiredRelayHosts: Set<String> = ["cherri-relay.nhan3344.workers.dev"]

    @Published private(set) var role: Role = .off {
        didSet { refreshAudio() }
    }
    /// Relay address as entered; empty for nearby sharing only.
    @Published private(set) var relayAddress: String

    // Hosting
    @Published private(set) var code: String
    @Published private(set) var viewers: [Viewer] = [] {
        didSet { refreshAudio() }
    }
    /// Viewers also get the meeting's sound: what this Mac's speaker plays
    /// and its microphone.
    @Published private(set) var sharesAudio: Bool {
        didSet { refreshAudio() }
    }
    @Published private(set) var hostError: String?
    @Published private(set) var relayStatus: RelayStatus = .notSetUp

    // Viewing
    @Published private(set) var discovered: [DiscoveredHost] = []
    @Published private(set) var link: Link = .idle
    /// The host's meeting, while viewing.
    @Published private(set) var remoteMeta: SharedMeta?
    /// Play the host's audio while viewing.
    @Published private(set) var listens: Bool {
        didSet { refreshAudio() }
    }

    /// Host side: the state to share, read whenever a sync is due.
    var stateProvider: (() -> SharedState)?
    /// Viewer side: a link to a host was (re)established — the next frame
    /// replaces whatever is on screen.
    var onJoined: (() -> Void)?
    /// Viewer side: content from the host.
    var onRemoteFrame: ((ShareFrame) -> Void)?

    let localName: String

    /// Host side: fed by the session's audio threads (see ShareAudio.swift).
    let audioSender = ShareAudioSender()
    /// Viewer side: plays what the host sends.
    let audioPlayer = ShareAudioPlayer()
    private let audioRoutes = ShareAudioRoutes()

    private let queue = DispatchQueue(label: "cherri.share")
    private let defaults: UserDefaults
    private static let codeKey = "shareCode"
    private static let relayKey = "shareRelay"
    private static let audioKey = "shareAudio"
    private static let listenKey = "shareListen"

    // Hosting
    private var listener: NWListener?
    /// Direct connections still doing their handshake.
    private var joining: [UUID: ShareLink] = [:]
    private var links: [UUID: ShareLink] = [:]
    private var hostRelay: RelayLink?
    private var hostCipher: ShareCipher?
    /// Relay viewers and when each was last heard from.
    private var relaySeen: [UUID: Date] = [:]
    private var lastRelaySend = Date.distantPast
    /// What the viewers have been sent so far.
    private var baseline: SharedState?
    private var syncScheduled = false

    // Viewing
    private enum Target {
        case direct(endpoint: NWEndpoint, name: String, code: String)
        case relay(url: URL, cipher: ShareCipher)
    }
    private var browser: NWBrowser?
    private var target: Target?
    private var hostLink: ShareLink?
    private var viewRelay: RelayLink?
    private let viewerID = UUID()
    /// Bumped on every join/leave so a stale link's callbacks are ignored.
    private var attempt = 0
    private var retriesLeft = 0
    private var joinStarted = Date.distantPast
    private var lastHeard = Date.distantPast
    private var lastHello = Date.distantPast
    /// Viewer side: whether the relay connection has opened, and why it
    /// last went down — so a join that times out can say which it was.
    private var viewRelayOpened = false
    private var viewRelayError: String?

    /// One slow tick drives heartbeats and timeouts for both roles.
    private var ticker: DispatchSourceTimer?

    private static let maxDirectRetries = 20
    /// Relay viewers say hello this often; the host forgets one after
    /// `viewerExpiry` of silence.
    private static let helloInterval: TimeInterval = 8
    private static let viewerExpiry: TimeInterval = 30
    /// The host says something at least this often, so a viewer can tell
    /// a quiet meeting from a vanished host.
    private static let hostHeartbeat: TimeInterval = 5
    private static let hostSilenceWarning: TimeInterval = 16
    private static let hostSilenceLimit: TimeInterval = 120
    private static let joinTimeout: TimeInterval = 12

    init(localName: String? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.localName = localName ?? Host.current().localizedName ?? "Mac"
        var relay = defaults.string(forKey: Self.relayKey) ?? Self.defaultRelay
        if Self.isRetired(relay) {
            relay = Self.defaultRelay
            defaults.set(relay, forKey: Self.relayKey)
        }
        relayAddress = relay
        sharesAudio = defaults.object(forKey: Self.audioKey) as? Bool ?? true
        listens = defaults.object(forKey: Self.listenKey) as? Bool ?? true
        if let stored = defaults.string(forKey: Self.codeKey), Self.normalize(stored).count == 8 {
            code = Self.normalize(stored)
        } else {
            let fresh = Self.makeCode()
            code = fresh
            defaults.set(fresh, forKey: Self.codeKey)
        }
        audioSender.onFrame = { [audioRoutes] frame in audioRoutes.send(frame) }
    }

    // MARK: Audio

    /// Host: whether viewers get the meeting's sound as well.
    func setSharesAudio(_ on: Bool) {
        guard on != sharesAudio else { return }
        sharesAudio = on
        defaults.set(on, forKey: Self.audioKey)
        setNeedsSync()
    }

    /// Viewer: whether to play the host's audio.
    func setListens(_ on: Bool) {
        guard on != listens else { return }
        listens = on
        defaults.set(on, forKey: Self.listenKey)
    }

    /// Points the audio sender at whoever is watching now (and stops it
    /// with nobody to send to), and the player at whether to play.
    private func refreshAudio() {
        let sending = role == .hosting && sharesAudio && hasAudience
        audioRoutes.set(
            direct: sending ? Array(links.values) : [],
            relay: sending && !relaySeen.isEmpty ? hostRelay : nil,
            cipher: hostCipher)
        audioSender.setActive(sending)
        audioPlayer.setListening(role == .viewing && listens)
    }

    // MARK: Join code, relay address, invites

    private static func makeCode() -> String {
        // No 0/O or 1/I: the code gets read out and typed.
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<8).map { _ in alphabet.randomElement(using: &generator)! })
    }

    nonisolated static func normalize(_ code: String) -> String {
        code.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    /// "ABCD-EFGH", for showing and copying.
    nonisolated static func display(_ code: String) -> String {
        let clean = normalize(code)
        guard clean.count > 4 else { return clean }
        return "\(clean.prefix(4))-\(clean.dropFirst(4))"
    }

    /// Replaces the join code. Anyone connected is dropped and needs the
    /// new one.
    func regenerateCode() {
        code = Self.makeCode()
        defaults.set(code, forKey: Self.codeKey)
        guard role == .hosting else { return }
        closeHosting(sayBye: true)
        openHosting()
    }

    /// Sets the relay used for sharing across the internet ("" for none).
    func setRelay(_ address: String) {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address != relayAddress else { return }
        relayAddress = address
        defaults.set(address, forKey: Self.relayKey)
        guard role == .hosting else { return }
        closeHostRelay(sayBye: true)
        openHostRelay()
    }

    /// The relay's base URL from whatever was typed: "relay.example.com",
    /// "https://…" and "wss://…" all work.
    nonisolated static func relayBase(from address: String) -> URL? {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("https://") { text = "wss://" + text.dropFirst(8) }
        else if text.hasPrefix("http://") { text = "ws://" + text.dropFirst(7) }
        else if !text.contains("://") { text = "wss://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), let scheme = url.scheme, ["ws", "wss"].contains(scheme),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Whether an address names a relay that has been taken down.
    nonisolated static func isRetired(_ address: String) -> Bool {
        guard let host = relayBase(from: address)?.host?.lowercased() else { return false }
        return retiredRelayHosts.contains(host)
    }

    private static func roomURL(base: URL, room: String, role: String) -> URL? {
        URL(string: "\(base.absoluteString)/room/\(room)?role=\(role)")
    }

    /// What the host hands out: the relay and the code in one line when
    /// sharing across the internet, otherwise just the code.
    var invite: String {
        guard let base = Self.relayBase(from: relayAddress) else { return Self.display(code) }
        return "\(base.absoluteString)#\(Self.display(code))"
    }

    /// Splits what a viewer typed or pasted — a bare code, a full invite
    /// ("wss://relay…#ABCD-EFGH"), or a relay address with no code yet
    /// (code "").
    nonisolated static func parseInvite(_ text: String) -> (relay: String?, code: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hash = text.lastIndex(of: "#") else {
            // Codes are letters and digits only: anything with a scheme, a
            // dot or a slash is an address, not a code.
            if text.contains("://") || text.contains(".") || text.contains("/") { return (text, "") }
            return (nil, normalize(text))
        }
        let relay = String(text[..<hash]).trimmingCharacters(in: .whitespaces)
        return (relay.isEmpty ? nil : relay, normalize(String(text[text.index(after: hash)...])))
    }

    /// TLS keyed by the join code: the same code on both ends, or the
    /// handshake fails.
    static func parameters(code: String) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let key = SymmetricKey(data: Data(normalize(code).utf8))
        let secret = HMAC<SHA256>.authenticationCode(for: Data("cherri-share-v1".utf8), using: key)
        let psk = secret.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("cherri-share".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(
            tls.securityProtocolOptions, psk as __DispatchData, identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(
            tls.securityProtocolOptions,
            tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        // Notice a peer that vanished (lid closed, Wi-Fi gone) within ~30 s.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3

        let parameters = NWParameters(tls: tls, tcp: tcp)
        // Also reach Macs nearby that aren't on the same Wi-Fi.
        parameters.includePeerToPeer = true
        return parameters
    }

    private static func encode(_ frame: ShareFrame) -> Data? {
        try? JSONEncoder().encode(frame)
    }

    private func startTicker() {
        guard ticker == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
        ticker = timer
        timer.resume()
    }

    private func stopTickerIfIdle() {
        guard role == .off, target == nil else { return }
        ticker?.cancel()
        ticker = nil
    }

    private func tick() {
        switch role {
        case .hosting: hostTick()
        default: viewerTick()
        }
    }

    // MARK: Hosting

    func startHosting() {
        guard role == .off else { return }
        leave()
        stopBrowsing()
        role = .hosting
        hostError = nil
        openHosting()
    }

    func stopHosting() {
        guard role == .hosting else { return }
        closeHosting(sayBye: true)
        role = .off
        stopTickerIfIdle()
    }

    private func openHosting() {
        openListener()
        openHostRelay()
        startTicker()
    }

    private func closeHosting(sayBye: Bool) {
        closeListener(sayBye: sayBye)
        closeHostRelay(sayBye: sayBye)
        baseline = nil
    }

    private var hasAudience: Bool { !links.isEmpty || !relaySeen.isEmpty }

    // Nearby: the listener

    private func openListener() {
        do {
            let listener = try NWListener(using: Self.parameters(code: code))
            listener.service = NWListener.Service(name: localName, type: Self.serviceType)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener,
                          case .failed(let error) = state else { return }
                    // Nearby sharing is down; the relay (if any) carries on.
                    self.closeListener(sayBye: false)
                    self.hostError = "Nearby sharing stopped: \(error.localizedDescription)"
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else {
                        connection.cancel()
                        return
                    }
                    self.accept(connection)
                }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            hostError = "Couldn't start nearby sharing: \(error.localizedDescription)"
        }
    }

    private func closeListener(sayBye: Bool) {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        let bye = sayBye ? Self.encode(ShareFrame(bye: true)) : nil
        for link in links.values {
            if let bye { link.send(bye, thenClose: true) } else { link.close() }
        }
        for link in joining.values { link.close() }
        let direct = Set(links.keys)
        links.removeAll()
        joining.removeAll()
        viewers.removeAll { direct.contains($0.id) }
    }

    private func accept(_ connection: NWConnection) {
        let link = ShareLink(connection, queue: queue)
        let id = link.id
        link.onReady = { [weak self] in
            Task { @MainActor in self?.viewerReady(id) }
        }
        link.onFrame = { [weak self] frame in
            Task { @MainActor in self?.viewerSaid(id, frame) }
        }
        link.onClosed = { [weak self] _ in
            Task { @MainActor in self?.viewerGone(id) }
        }
        joining[id] = link
        // A wrong code fails the handshake and never gets past here.
        link.start(timeout: 15)
    }

    private func viewerReady(_ id: UUID) {
        guard let link = joining.removeValue(forKey: id) else { return }
        // Bring everyone already watching up to date, then hand the
        // newcomer the whole picture.
        flush()
        links[id] = link
        viewers.append(Viewer(id: id, name: "Viewer", viaRelay: false))
        guard let state = stateProvider?(), let data = Self.encode(Self.wholePicture(state)) else { return }
        link.send(data)
        baseline = state
    }

    private func viewerSaid(_ id: UUID, _ frame: ShareFrame) {
        guard let name = frame.hello, let index = viewers.firstIndex(where: { $0.id == id }) else { return }
        rename(viewerAt: index, to: name)
    }

    private func viewerGone(_ id: UUID) {
        joining[id] = nil
        guard links.removeValue(forKey: id) != nil else { return }
        viewers.removeAll { $0.id == id }
        if !hasAudience { baseline = nil }
    }

    private func rename(viewerAt index: Int, to name: String) {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        if !name.isEmpty, viewers[index].name != name { viewers[index].name = name }
    }

    // Anywhere: the relay

    private func openHostRelay() {
        guard let base = Self.relayBase(from: relayAddress) else {
            relayStatus = .notSetUp
            return
        }
        let cipher = ShareCipher(code: code)
        guard let url = Self.roomURL(base: base, room: cipher.room, role: "host") else {
            relayStatus = .offline("That relay address isn't valid.")
            return
        }
        let relay = RelayLink(url: url, queue: queue)
        relay.onOpen = { [weak self, weak relay] in
            Task { @MainActor in
                guard let self, let relay, self.hostRelay === relay else { return }
                self.relayStatus = .online
                // Viewers that stayed in the room missed whatever was sent
                // while we were away.
                if !self.relaySeen.isEmpty { self.sendWholePictureViaRelay() }
            }
        }
        relay.onMessage = { [weak self, weak relay] data in
            Task { @MainActor in
                guard let self, let relay, self.hostRelay === relay else { return }
                self.relayViewerSaid(data)
            }
        }
        relay.onDown = { [weak self, weak relay] reason in
            Task { @MainActor in
                guard let self, let relay, self.hostRelay === relay else { return }
                self.relayStatus = .offline(reason)
            }
        }
        hostRelay = relay
        hostCipher = cipher
        relayStatus = .connecting
        relay.start()
    }

    private func closeHostRelay(sayBye: Bool) {
        let bye = sayBye && !relaySeen.isEmpty
            ? Self.encode(ShareFrame(bye: true)).flatMap { hostCipher?.seal($0) } : nil
        hostRelay?.stop(sending: bye)
        hostRelay = nil
        hostCipher = nil
        relayStatus = .notSetUp
        let remote = Set(relaySeen.keys)
        relaySeen.removeAll()
        viewers.removeAll { remote.contains($0.id) }
    }

    private func sendViaRelay(_ data: Data) {
        guard let sealed = hostCipher?.seal(data) else { return }
        hostRelay?.send(sealed)
        lastRelaySend = Date()
    }

    private func sendWholePictureViaRelay() {
        guard let state = stateProvider?(), let data = Self.encode(Self.wholePicture(state)) else { return }
        sendViaRelay(data)
        baseline = state
    }

    private func relayViewerSaid(_ sealed: Data) {
        // Anything not sealed with our code — or not from a viewer — is noise.
        guard let plain = hostCipher?.open(sealed),
              let frame = try? JSONDecoder().decode(ShareFrame.self, from: plain),
              let id = frame.from.flatMap(UUID.init(uuidString:)) else { return }
        if frame.bye == true {
            guard relaySeen.removeValue(forKey: id) != nil else { return }
            viewers.removeAll { $0.id == id }
            if !hasAudience { baseline = nil }
            return
        }
        let isNew = relaySeen[id] == nil
        if isNew || frame.sync == true {
            // Catch the others up first; the whole picture then goes to the
            // room (harmless for those who already have it).
            flush()
        }
        relaySeen[id] = Date()
        if isNew { viewers.append(Viewer(id: id, name: "Viewer", viaRelay: true)) }
        if let name = frame.hello, let index = viewers.firstIndex(where: { $0.id == id }) {
            rename(viewerAt: index, to: name)
        }
        if isNew || frame.sync == true { sendWholePictureViaRelay() }
    }

    private func hostTick() {
        let now = Date()
        let gone = relaySeen.filter { now.timeIntervalSince($0.value) > Self.viewerExpiry }.map(\.key)
        if !gone.isEmpty {
            for id in gone { relaySeen[id] = nil }
            viewers.removeAll { gone.contains($0.id) }
            if !hasAudience { baseline = nil }
        }
        if !relaySeen.isEmpty, now.timeIntervalSince(lastRelaySend) >= Self.hostHeartbeat,
           let beat = Self.encode(ShareFrame()) {
            sendViaRelay(beat)
        }
    }

    // Keeping viewers in step

    /// Call whenever shared state may have changed. Changes are coalesced
    /// and sent at most ~10 times a second.
    func setNeedsSync() {
        guard role == .hosting, hasAudience, !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            MainActor.assumeIsolated {
                self?.syncScheduled = false
                self?.flush()
            }
        }
    }

    /// Sends the viewers whatever changed since the last sync.
    private func flush() {
        guard role == .hosting, hasAudience, let state = stateProvider?() else { return }
        guard let frame = Self.delta(from: baseline, to: state) else { return }
        baseline = state
        guard let data = Self.encode(frame) else { return }
        for link in links.values { link.send(data) }
        if !relaySeen.isEmpty { sendViaRelay(data) }
    }

    private nonisolated static func wholePicture(_ state: SharedState) -> ShareFrame {
        ShareFrame(meta: state.meta, captions: state.captions, replaceCaptions: true, insight: state.insight)
    }

    /// The frame that takes a viewer from `old` to `new`; nil when nothing
    /// changed.
    nonisolated static func delta(from old: SharedState?, to new: SharedState) -> ShareFrame? {
        guard let old else { return wholePicture(new) }
        var frame = ShareFrame()
        var changed = false
        if new.meta != old.meta {
            frame.meta = new.meta
            changed = true
        }
        if new.insight != old.insight {
            frame.insight = new.insight
            changed = true
        }
        if new.captions != old.captions {
            // Lines are only ever appended, edited in place, or trimmed
            // from the front — so if the newest line we sent is gone, the
            // transcript was cleared (a new session) and is sent whole.
            if let newestSent = old.captions.last,
               !new.captions.contains(where: { $0.id == newestSent.id }) {
                frame.captions = new.captions
                frame.replaceCaptions = true
                changed = true
            } else {
                let known = Dictionary(old.captions.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
                let updates = new.captions.filter { known[$0.id] != $0 }
                if !updates.isEmpty {
                    frame.captions = updates
                    changed = true
                }
            }
        }
        return changed ? frame : nil
    }

    // MARK: Viewing — discovery

    /// Looks for Cherris sharing a meeting nearby.
    func startBrowsing() {
        guard browser == nil, role != .hosting else { return }
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            let hosts: [DiscoveredHost] = results.compactMap { result in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                return DiscoveredHost(name: name, endpoint: result.endpoint)
            }
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                var seen = Set<String>()
                self.discovered = hosts
                    .filter { seen.insert($0.name).inserted }
                    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    func stopBrowsing() {
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        discovered = []
    }

    // MARK: Viewing — joining

    /// Joins a host found nearby, directly.
    func join(_ host: DiscoveredHost, code: String) {
        guard prepareToJoin(code: Self.parseInvite(code).code) else { return }
        target = .direct(endpoint: host.endpoint, name: host.name, code: Self.parseInvite(code).code)
        retriesLeft = 0
        link = .connecting(host.name)
        connectDirect()
    }

    /// The relay a join would go through for what was typed: the invite's
    /// own relay, else the one set here, else `defaultRelay` — so a bare
    /// join code is enough.
    func joinRelay(for text: String) -> URL? {
        var relay = Self.parseInvite(text).relay
        // An invite handed out before the relay moved.
        if let address = relay, Self.isRetired(address) { relay = Self.defaultRelay }
        if relay == nil { relay = relayAddress.isEmpty ? Self.defaultRelay : relayAddress }
        return relay.flatMap { Self.relayBase(from: $0) }
    }

    /// Joins through the relay from what the host handed out: a full
    /// invite, or just the join code (through `joinRelay(for:)`).
    func join(invite: String) {
        let parsed = Self.parseInvite(invite)
        if parsed.relay != nil, parsed.code.isEmpty {
            guard role != .hosting else { return }
            link = .ended("That's only the relay address — add the host's join code (…#ABCD-EFGH), or just type the code.")
            return
        }
        guard prepareToJoin(code: parsed.code) else { return }
        guard let base = joinRelay(for: invite) else {
            link = .ended("The relay address in that invite isn't valid.")
            return
        }
        let cipher = ShareCipher(code: parsed.code)
        guard let url = Self.roomURL(base: base, room: cipher.room, role: "viewer") else {
            link = .ended("The relay address in that invite isn't valid.")
            return
        }
        // Remember the relay an invite brought, so sharing back just works.
        if parsed.relay != nil, relayAddress.isEmpty { setRelay(base.absoluteString) }

        target = .relay(url: url, cipher: cipher)
        link = .connecting("the meeting")
        joinStarted = Date()
        lastHeard = .distantPast
        viewRelayOpened = false
        viewRelayError = nil
        attempt += 1
        let attempt = attempt
        let relay = RelayLink(url: url, queue: queue)
        relay.onOpen = { [weak self] in
            Task { @MainActor in
                guard let self, self.attempt == attempt else { return }
                self.viewRelayOpened = true
                self.viewRelayError = nil
                // (Re)connected: ask for everything, we may have missed some.
                self.sayHello(sync: true)
            }
        }
        relay.onMessage = { [weak self, audioPlayer] sealed in
            guard let plain = cipher.open(sealed) else { return }
            if ShareAudioWire.isAudio(plain) {
                // Straight to the player: sound doesn't wait for the main thread.
                audioPlayer.receive(plain)
                return
            }
            guard let frame = try? JSONDecoder().decode(ShareFrame.self, from: plain) else { return }
            Task { @MainActor in
                guard let self, self.attempt == attempt else { return }
                self.lastHeard = Date()
                self.received(frame)
            }
        }
        relay.onDown = { [weak self] reason in
            Task { @MainActor in
                guard let self, self.attempt == attempt else { return }
                self.viewRelayError = reason
            }
        }
        viewRelay = relay
        relay.start()
        startTicker()
    }

    private func prepareToJoin(code: String) -> Bool {
        guard role != .hosting else { return false }
        dropHostLinks(sayBye: true)
        role = .off
        remoteMeta = nil
        target = nil
        guard code.count >= 4 else {
            link = .ended(code.isEmpty
                ? "Enter the join code shown on the host's Cherri."
                : "That join code is too short — it looks like ABCD-EFGH.")
            return false
        }
        return true
    }

    private var hostDisplayName: String {
        if case .direct(_, let name, _) = target { return name }
        let name = remoteMeta?.hostName ?? ""
        return name.isEmpty ? "the host" : name
    }

    private func received(_ frame: ShareFrame) {
        guard target != nil else { return }
        if frame.bye == true {
            endViewing("\(hostDisplayName.prefix(1).uppercased() + hostDisplayName.dropFirst()) stopped sharing.")
            return
        }
        if let meta = frame.meta, meta != remoteMeta { remoteMeta = meta }
        if role != .viewing {
            // Only a full picture gets us in; a stray update isn't enough
            // to draw from.
            guard frame.meta != nil, frame.replaceCaptions == true else { return }
            role = .viewing
            retriesLeft = Self.maxDirectRetries
            onJoined?()
        }
        if link != .connected(hostDisplayName) { link = .connected(hostDisplayName) }
        onRemoteFrame?(frame)
    }

    // Direct link

    private func connectDirect() {
        guard case .direct(let endpoint, _, let code) = target else { return }
        attempt += 1
        let attempt = attempt
        let connection = NWConnection(to: endpoint, using: Self.parameters(code: code))
        let link = ShareLink(connection, queue: queue)
        let hello = Self.encode(ShareFrame(hello: localName))
        link.onReady = { [weak link] in
            if let hello { link?.send(hello) }
        }
        link.onFrame = { [weak self] frame in
            Task { @MainActor in
                guard let self, self.attempt == attempt else { return }
                self.received(frame)
            }
        }
        link.onAudio = { [audioPlayer] frame in audioPlayer.receive(frame) }
        link.onClosed = { [weak self] error in
            Task { @MainActor in
                guard let self, self.attempt == attempt else { return }
                self.directLinkClosed(error)
            }
        }
        hostLink = link
        link.start(timeout: 10)
    }

    private func directLinkClosed(_ error: NWError?) {
        hostLink = nil
        guard case .direct(_, let name, _) = target else { return }
        // Never got in: say why and stop. A dropped link mid-meeting is
        // retried for about a minute first.
        guard role == .viewing, retriesLeft > 0 else {
            endViewing(role == .viewing ? "Lost the connection to \(name)." : Self.describe(error))
            return
        }
        retriesLeft -= 1
        link = .reconnecting(name)
        let attempt = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.attempt == attempt, self.role == .viewing else { return }
                self.connectDirect()
            }
        }
    }

    // Relay link

    private func sayHello(sync: Bool = false, bye: Bool = false) {
        guard case .relay(_, let cipher) = target else { return }
        var frame = ShareFrame(hello: localName, from: viewerID.uuidString)
        if sync { frame.sync = true }
        if bye { frame.bye = true }
        guard let data = Self.encode(frame), let sealed = cipher.seal(data) else { return }
        viewRelay?.send(sealed)
        lastHello = Date()
    }

    private func viewerTick() {
        guard case .relay = target else { return }
        let now = Date()
        if role != .viewing {
            // In the room but nobody answered: wrong code, or no host.
            if now.timeIntervalSince(joinStarted) > Self.joinTimeout {
                // Never got into the room: the relay itself was unreachable.
                if !viewRelayOpened {
                    var host = "the relay"
                    if case .relay(let url, _) = target, let name = url.host { host = name }
                    endViewing("Couldn't reach the relay (\(host))"
                        + (viewRelayError.map { ": \($0)" } ?? ".")
                        + " Check your internet connection and the relay address.")
                    return
                }
                endViewing("No meeting is being shared with that code right now — check the code, and that the host has sharing on.")
            } else if now.timeIntervalSince(lastHello) >= 3 {
                sayHello(sync: true)
            }
            return
        }
        let silence = now.timeIntervalSince(lastHeard)
        if silence > Self.hostSilenceLimit {
            endViewing("Lost the connection to \(hostDisplayName).")
        } else if silence > Self.hostSilenceWarning {
            if link != .reconnecting(hostDisplayName) { link = .reconnecting(hostDisplayName) }
            // The host may have restarted and forgotten us.
            if now.timeIntervalSince(lastHello) >= 3 { sayHello(sync: true) }
        } else if now.timeIntervalSince(lastHello) >= Self.helloInterval {
            sayHello()
        }
    }

    // Leaving

    /// Leaves the shared meeting (or cancels joining one).
    func leave() {
        guard role == .viewing || link != .idle else { return }
        dropHostLinks(sayBye: true)
        target = nil
        remoteMeta = nil
        link = .idle
        if role == .viewing { role = .off }
        stopTickerIfIdle()
    }

    private func endViewing(_ reason: String) {
        dropHostLinks(sayBye: false)
        target = nil
        remoteMeta = nil
        link = .ended(reason)
        if role == .viewing { role = .off }
        stopTickerIfIdle()
    }

    private func dropHostLinks(sayBye: Bool) {
        attempt += 1
        hostLink?.close()
        hostLink = nil
        if let relay = viewRelay {
            var last: Data?
            if sayBye, case .relay(_, let cipher) = target,
               let data = Self.encode(ShareFrame(from: viewerID.uuidString, bye: true)) {
                last = cipher.seal(data)
            }
            relay.stop(sending: last)
            viewRelay = nil
        }
    }

    private static func describe(_ error: NWError?) -> String {
        switch error {
        case .tls:
            return "The host didn't accept that join code."
        case .posix(let code) where code == .ECONNREFUSED:
            return "That host isn't sharing a meeting any more."
        case .posix(let code) where code == .ETIMEDOUT:
            return "Couldn't reach the host — check the join code, that you're on the same network, and that it is still sharing."
        case .dns:
            return "Couldn't find that host on the network."
        case .some(let error):
            return "Couldn't connect: \(error.localizedDescription)"
        case nil:
            return "The host closed the connection — check the join code."
        }
    }
}
