import DenReachNet
import DenReachProtocol
import Foundation
import NIOCore
import NIOPosix

/// The Mac side of a session, without any knowledge of networking.
public protocol HostBackend: AnyObject, Sendable {
    var capabilities: [String] { get }
    func state() -> HostState
    func catalog() async throws -> Catalog
    func icon(app: String) async throws -> Data
    func openApp(_ id: String) async throws -> UInt32?
    func windowAction(_ a: WindowAction) async throws
    func startStream(_ r: StreamRequest, id: Int, output: StreamOutput) async throws -> HostStream
    func clipboard() async throws -> ClipboardContent
    func setClipboard(_ c: ClipboardContent) async throws
    func stayAwake(minutes: Int) async throws
    /// The display is asleep and someone is here to look at it.
    func wakeDisplay() async
    /// Where macOS Screen Sharing listens, if the owner lets paired devices reach it. Only for getting past the lock screen.
    var screenSharingPort: Int? { get }
    /// Read on every file request, so unsharing a folder takes effect at once.
    var files: FileService { get }
}

public protocol HostStream: AnyObject, Sendable {
    var geometry: StreamGeometry { get }
    func input(_ i: Input) async throws
    func insert(_ t: InsertText) async throws
    func read(_ r: ReadRequest) async throws -> ReadResult
    func press(_ p: DialogPress) async throws
    func fit(_ size: Size?) async throws
    func refresh()
    func signal(_ s: RTCSignal) async
    /// Must release capture, encoders, held buttons and fitted windows before returning.
    func stop() async
}

/// Where a stream sends its results.
public final class StreamOutput: @unchecked Sendable {
    let control: FrameConnection
    let media: FrameConnection?
    init(control: FrameConnection, media: FrameConnection?) { self.control = control; self.media = media }
    public func event<B: Encodable>(_ type: String, _ b: B) { control.send(type, b) }
    /// Whether the network has kept up. Ask before encoding: a frame that is never encoded breaks nothing that follows it.
    public func ready(limit: Int) -> Bool { media.map { $0.pendingBytes < limit } ?? false }
    public func video(_ h: VideoHeader, _ annexB: Data) { media?.send(.video, h.encoded(), annexB) }
    public func audio(_ d: Data) { if let media, media.pendingBytes < 256 << 10 { media.send(.audio, d) } }
}

public struct PairingRequest: Sendable {
    public var device: String
    public var platform: String
    public var fingerprint: Data
    public var address: String
}

public final class HostServer: @unchecked Sendable {
    public struct ActiveSession: Hashable, Sendable {
        public var device: String
        public var fingerprint: Data
        public var since: Date
        public var streaming: Bool
        public var address: String
    }

    public let identity: Identity
    public let devices: DeviceStore
    public let desk: PairingDesk
    let backend: HostBackend
    let name: @Sendable () -> String
    let addresses: @Sendable () -> [String]
    /// Asks the person at the Mac.
    let approve: @Sendable (PairingRequest) async -> Bool
    let changed: @Sendable (ActiveSession?) -> Void
    private var listener: FrameListener!
    private let lock = NSLock()
    private var control: ControlSession?
    private var others: [ObjectIdentifier: (FrameConnection, Data)] = [:]
    private var strangers = 0
    public var port: Int { listener.port }

    public init(identity: Identity, devices: DeviceStore, desk: PairingDesk = PairingDesk(), backend: HostBackend,
                bind: String = "::", port: Int = Wire.defaultPort,
                name: @escaping @Sendable () -> String, addresses: @escaping @Sendable () -> [String],
                approve: @escaping @Sendable (PairingRequest) async -> Bool,
                changed: @escaping @Sendable (ActiveSession?) -> Void = { _ in }) throws {
        self.identity = identity; self.devices = devices; self.desk = desk; self.backend = backend
        self.name = name; self.addresses = addresses; self.approve = approve; self.changed = changed
        listener = try FrameListener(identity: identity, host: bind, port: port) { [weak self] c in self?.accept(c) }
    }

    public func pairingLink() -> (link: PairingLink, code: PairingCode) {
        let o = desk.begin()
        let link = PairingLink(name: name(), fingerprint: identity.fingerprint, token: o.token, port: port, addresses: addresses(), expires: o.expires)
        return (link, PairingCode(fingerprint: identity.fingerprint, token: o.short))
    }

    public func shutdown() async {
        listener.close()
        await stopSession(WireError(.failed, "DenReach was quit on the Mac."))
        lock.withLock { others.values.map(\.0) }.forEach { $0.close() }
    }

    /// The Mac's Stop button.
    /// For tests: cuts the video connection and nothing else, as a flaky network can.
    public func dropMedia() { lock.withLock { control }?.dropMedia() }

    public func stopSession(_ why: WireError = WireError(.notAllowed, "Stopped on the Mac.")) async {
        await lock.withLock { control }?.end(why)
    }

    /// Removes the device and cuts everything it has open, now.
    public func revoke(_ fingerprint: Data) async {
        try? devices.remove(fingerprint)
        let why = WireError(.revoked, "This device was removed on the Mac.")
        if let c = lock.withLock({ control }), c.fingerprint == fingerprint { await c.end(why) }
        for (c, f) in lock.withLock({ Array(others.values) }) where f == fingerprint { c.send(T.bye, why); c.close() }
    }

    public func setFiles(_ allowed: Bool, for fingerprint: Data) {
        try? devices.update(fingerprint) { $0.files = allowed }
        if !allowed { for (c, f) in lock.withLock({ Array(others.values) }) where f == fingerprint { c.close() } }
    }

    /// Call when the screen locks, unlocks, sleeps or wakes, or a permission changes.
    public func stateChanged() async {
        guard let c = lock.withLock({ control }) else { return }
        let s = backend.state()
        if s.desktop != .ready || !s.screenRecording { await c.stopStream() }
        c.conn.send(T.state, s)
    }

    // MARK: Connections

    private func accept(_ c: FrameConnection) {
        let tooMany: Bool = lock.withLock { strangers += 1; return strangers > 16 }
        let once = Once { [self] in lock.withLock { strangers -= 1 } }
        if tooMany { once.run(); c.close(); return }
        c.start(onFrame: { [weak self] f in
            guard let self, f.kind == .json, let m = try? Message(data: f.data) else { return }
            guard m.type == T.hello, !once.done, let h = try? m.decode(Hello.self) else { return }
            once.run()
            Task { await self.hello(h, c) }
        }, onClose: { once.run() })
        c.channel.eventLoop.scheduleTask(in: .seconds(10)) { if !once.done { c.close() } }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock(); private var f: (() -> Void)?
        init(_ f: @escaping () -> Void) { self.f = f }
        var done: Bool { lock.withLock { f == nil } }
        func run() { lock.lock(); let g = f; f = nil; lock.unlock(); g?() }
    }

    private func refuse(_ c: FrameConnection, _ e: WireError) {
        c.send(try! Message(T.error, e)).whenComplete { _ in c.close() }
    }

    private func hello(_ h: Hello, _ c: FrameConnection) async {
        guard h.version == Wire.version else { return refuse(c, WireError(.version, "Update DenReach on both devices.")) }
        let fp = c.peerFingerprint
        let label = String(PasteRisk.cleaned(h.device).replacingOccurrences(of: "\n", with: " ").prefix(60))
        if let t = h.pairing.flatMap(Data.init(base64URL:)), h.role == .control {
            if let e = desk.redeem(t, from: c.remoteAddress) { return refuse(c, e) }
            c.send(T.waiting, Empty())
            let r = PairingRequest(device: label, platform: String(h.platform.prefix(20)), fingerprint: fp, address: c.remoteAddress)
            guard await approve(r) else { return refuse(c, WireError(.pairingDenied, "The Mac didn’t allow it.")) }
            do { try devices.save(PairedDevice(fingerprint: fp, name: r.device, platform: r.platform, paired: Date(), lastSeen: Date(), files: true)) }
            catch { return refuse(c, WireError(.failed, "The Mac couldn’t save the pairing.")) }
        }
        guard let device = devices.device(fp) else {
            let slow = desk.noteStranger(c.remoteAddress)
            return refuse(c, slow ? WireError(.rateLimited, "Too many attempts. Wait a minute.") : WireError(.unpaired, "This device isn’t paired with the Mac."))
        }
        guard c.channel.isActive else { return }
        c.maxFrame = Wire.maxJSON
        try? devices.update(fp) { $0.lastSeen = Date() }
        switch h.role {
        case .control: await startControl(h, device, c)
        case .media:
            guard let s = lock.withLock({ control }), s.id == h.session, s.fingerprint == fp else { return refuse(c, WireError(.stale, "That session has ended.")) }
            track(c, fp)
            s.attach(media: c)
            welcome(c, session: s.id)
        case .files:
            guard device.files else { return refuse(c, WireError(.notAllowed, "Files are turned off for this device on the Mac.")) }
            track(c, fp)
            serveFiles(c, fp)
        case .screenSharing:
            guard let port = backend.screenSharingPort else { return refuse(c, WireError(.notAllowed, "Unlocking through Screen Sharing is off in DenReach on the Mac.")) }
            track(c, fp)
            do { try await Bridge.start(c, port: port) { self.welcome(c, session: "") } }
            catch { refuse(c, WireError(.notFound, "Screen Sharing is off in System Settings on the Mac.")) }
        }
    }

    /// Follows a non-control connection so revocation can close it.
    private func track(_ c: FrameConnection, _ fp: Data) {
        lock.withLock { others[ObjectIdentifier(c)] = (c, fp) }
        c.channel.closeFuture.whenComplete { [weak self] _ in self?.lock.withLock { _ = self?.others.removeValue(forKey: ObjectIdentifier(c)) } }
    }

    func welcome(_ c: FrameConnection, session: String) {
        c.send(T.welcome, Welcome(host: name(), session: session, capabilities: backend.capabilities, state: backend.state(), addresses: addresses()))
    }

    private func startControl(_ h: Hello, _ d: PairedDevice, _ c: FrameConnection) async {
        if let old = lock.withLock({ control }) {
            guard old.fingerprint == d.fingerprint || h.takeover == true else {
                return refuse(c, WireError(.busy, "\(old.device) is in control."))
            }
            await old.end(old.fingerprint == d.fingerprint ? nil : WireError(.busy, "\(d.name) took over."))
        }
        let s = ControlSession(server: self, conn: c, device: d.name, fingerprint: d.fingerprint)
        let won: Bool = lock.withLock { if control == nil { control = s; return true }; return false }
        guard won else { return refuse(c, WireError(.busy, "Another device is in control.")) }
        // Revoked between the check and here.
        guard devices.device(d.fingerprint) != nil else { await s.end(WireError(.revoked, "This device was removed on the Mac.")); return }
        s.run()
        notify()
    }

    func ended(_ s: ControlSession) {
        let was: Bool = lock.withLock { if control === s { control = nil; return true }; return false }
        if was { notify() }
    }
    func notify() { changed(lock.withLock { control }?.summary) }

    private func serveFiles(_ c: FrameConnection, _ fp: Data) {
        let (jobs, feed) = AsyncStream<Message>.makeStream(bufferingPolicy: .bufferingNewest(32))
        c.start(onFrame: { f in
            guard f.kind == .json, let m = try? Message(data: f.data) else { return }
            if m.type == T.ping { c.send(T.pong, Empty()) } else if m.type == T.bye { c.close() } else { feed.yield(m) }
        }, onClose: { feed.finish() })
        welcome(c, session: "")
        let work = Task { [backend, devices] in
            for await m in jobs {
                guard let d = devices.device(fp), d.files else { c.close(); return }
                do {
                    let fs = backend.files
                    switch m.type {
                    case T.fileRoots: c.send(T.ok, re: m.id, FileRoots(roots: fs.roots))
                    case T.fileList: c.send(T.ok, re: m.id, FileList(entries: try fs.list(m.decode())))
                    case T.fileRead:
                        var started = false
                        do {
                            let r: FileRead = try m.decode()
                            let sum = try await fs.read(r, started: { started = true; c.send(T.ok, re: m.id, $0) }) { d in
                                // Waiting for the network here is what keeps memory flat. The checks stop a transfer mid-file.
                                guard devices.device(fp)?.files == true, backend.files.folders.contains(where: { $0.id == r.file.root }) else {
                                    throw WireError(.notAllowed, "That folder isn’t shared any more.")
                                }
                                try await c.send(.file, d).get()
                            }
                            c.send(T.fileEnd, FileEnd(sha256: sum))
                        } catch where started { c.send(T.fileEnd, FileEnd(sha256: nil, error: error as? WireError ?? WireError(.failed, "The transfer stopped."))) }
                    default: throw WireError(.unsupported, "Unknown request.")
                    }
                } catch { c.send(T.error, re: m.id, error as? WireError ?? WireError(.failed, "The Mac couldn’t do that.")) }
            }
        }
        c.channel.closeFuture.whenComplete { _ in work.cancel() }
    }
}

/// The one device in control. Ordered requests run one at a time; lookups run beside them.
final class ControlSession: @unchecked Sendable {
    let id = UUID().uuidString
    unowned let server: HostServer
    let conn: FrameConnection
    let device: String
    let fingerprint: Data
    private let since = Date()
    private let lock = NSLock()
    private var media: FrameConnection?
    private var stream: HostStream?
    private var streamID = 0
    private var over = false
    private let jobs: AsyncStream<Message>
    private let feed: AsyncStream<Message>.Continuation
    private let idle = AsyncGate()

    init(server: HostServer, conn: FrameConnection, device: String, fingerprint: Data) {
        self.server = server; self.conn = conn; self.device = device; self.fingerprint = fingerprint
        (jobs, feed) = AsyncStream<Message>.makeStream()
    }
    var summary: HostServer.ActiveSession {
        .init(device: device, fingerprint: fingerprint, since: since, streaming: lock.withLock { stream != nil }, address: conn.remoteAddress)
    }

    func attach(media c: FrameConnection) {
        let old = lock.withLock { let o = media; media = c; return o }
        old?.close()
        c.start(onFrame: { f in
            if f.kind == .json, let m = try? Message(data: f.data), m.type == T.ping { c.send(T.pong, Empty()) }
        }, onClose: { [weak self] in self?.lock.withLock { if self?.media === c { self?.media = nil } } })
    }

    func run() {
        conn.start(onFrame: { [weak self] f in
            guard let self, f.kind == .json, let m = try? Message(data: f.data) else { return }
            switch m.type {
            case T.ping: self.conn.send(T.pong, Empty())
            case T.bye: Task { await self.end(nil) }
            case T.catalog, T.icon: Task { await self.lookup(m) }
            default: self.feed.yield(m)
            }
        }, onClose: { [weak self] in Task { await self?.end(nil) } })
        server.welcome(conn, session: id)
        Task { for await m in jobs { await handle(m) } }
        // A phone that vanished without closing must not keep the Mac captured or a button held.
        Task { [weak self] in
            while let self, !self.lock.withLock({ self.over }) {
                if Date().timeIntervalSince(self.conn.lastReceived) > 8 { await self.end(nil); return }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func end(_ why: WireError?) async {
        let first: Bool = lock.withLock { defer { over = true }; return !over }
        if first {
            if let why { conn.send(T.bye, why) }
            feed.finish()
            await stopStream()
            lock.withLock { media }?.close()
            conn.close()
            server.ended(self)
            idle.open()
        } else { await idle.wait() }
    }

    func dropMedia() { lock.withLock { media }?.close() }

    func stopStream() async {
        let s = lock.withLock { let s = stream; stream = nil; return s }
        await s?.stop()
        if s != nil { server.notify() }
    }

    private func lookup(_ m: Message) async {
        await answer(m) {
            if m.type == T.icon { return try Message(T.ok, re: m.id, Icon(png: try await self.server.backend.icon(app: m.decode(AppRef.self).app))) }
            try self.requireDesktop()
            return try Message(T.ok, re: m.id, try await self.server.backend.catalog())
        }
    }

    private func answer(_ m: Message, _ f: () async throws -> Message?) async {
        do { if let r = try await f() { conn.send(r) } }
        catch { conn.send(T.error, re: m.id, error as? WireError ?? WireError(.failed, "The Mac couldn’t do that.")) }
    }

    /// Window titles and pictures stay private while the Mac is locked, whatever macOS would allow.
    private func requireDesktop() throws {
        switch server.backend.state().desktop {
        case .ready, .displayAsleep: return
        case .locked: throw WireError(.locked, "The Mac is locked.")
        case .loggedOut: throw WireError(.locked, "Nobody is signed in to the Mac.")
        }
    }

    private func current(_ id: Int) throws -> HostStream {
        guard let s = lock.withLock({ stream }), s.geometry.stream == id else { throw WireError(.stale, "That view has closed.") }
        return s
    }

    private func handle(_ m: Message) async {
        let b = server.backend
        if m.type == T.input {
            guard let i = try? m.decode(Input.self) else { return }
            do { try requireDesktop(); try await current(i.stream).input(i) }
            catch { conn.send(T.inputRejected, InputRejected(seq: i.seq, reason: error as? WireError ?? WireError(.failed, "The Mac couldn’t do that."))) }
            return
        }
        await answer(m) {
            func done() throws -> Message { try Message(T.ok, re: m.id, Empty()) }
            if m.type != T.streamStop { try requireDesktop() }
            switch m.type {
            case T.openApp: return try Message(T.ok, re: m.id, WindowRef(window: try await b.openApp(m.decode(AppRef.self).app)))
            case T.windowAction: try await b.windowAction(m.decode()); return try done()
            case T.streamStart:
                let r: StreamRequest = try m.decode()
                await stopStream()
                if b.state().desktop == .displayAsleep { await b.wakeDisplay() }
                let s = b.state()
                guard s.screenRecording else { throw WireError(.permission, "Turn on Screen Recording for DenReach on the Mac.") }
                guard s.desktop == .ready else { throw WireError(s.desktop == .locked ? .locked : .displayAsleep, "The Mac’s display won’t wake.") }
                let media = lock.withLock { self.media }
                if r.transport == .direct, media == nil { throw WireError(.failed, "Open a media connection first.") }
                let id: Int = lock.withLock { streamID += 1; return streamID }
                let made = try await b.startStream(r, id: id, output: StreamOutput(control: conn, media: media))
                let late: Bool = lock.withLock { if over { return true }; stream = made; return false }
                if late { await made.stop(); return nil }
                // Locked while the capture was starting.
                guard b.state().desktop == .ready else { await stopStream(); throw WireError(.locked, "The Mac is locked.") }
                server.notify()
                return try Message(T.ok, re: m.id, made.geometry)
            case T.streamStop: await stopStream(); return try done()
            case T.streamRefresh: lock.withLock { stream }?.refresh(); return m.id == nil ? nil : try done()
            case T.rtc: let s: RTCSignal = try m.decode(); try await current(s.stream).signal(s); return nil
            case T.insert:
                let t: InsertText = try m.decode()
                guard t.text.utf8.count <= 200_000 else { throw WireError(.tooLarge, "That’s too much text to insert at once.") }
                try await current(t.stream).insert(t); return try done()
            case T.read: let r: ReadRequest = try m.decode(); return try Message(T.ok, re: m.id, try await current(r.stream).read(r))
            case T.dialogPress:
                guard let s = lock.withLock({ stream }) else { throw WireError(.stale, "That view has closed.") }
                try await s.press(m.decode()); return try done()
            case T.fit: let r: FitRequest = try m.decode(); try await current(r.stream).fit(r.size); return try done()
            case T.clipboardGet: return try Message(T.ok, re: m.id, try await b.clipboard())
            case T.clipboardSet: try await b.setClipboard(m.decode()); return try done()
            case T.awake: try await b.stayAwake(minutes: m.decode(AwakeRequest.self).minutes); conn.send(T.state, b.state()); return try done()
            default: throw WireError(.unsupported, "The Mac doesn’t know that request. Update DenReach on it.")
            }
        }
    }
}

/// Lets several callers wait for one thing to finish.
final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func open() { lock.lock(); opened = true; let w = waiters; waiters = []; lock.unlock(); w.forEach { $0.resume() } }
    func wait() async {
        await withCheckedContinuation { k in
            lock.lock()
            if opened { lock.unlock(); k.resume() } else { waiters.append(k); lock.unlock() }
        }
    }
}

/// Carries bytes between a paired device and Screen Sharing on this Mac, without looking at them.
private final class Bridge: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    let phone: FrameConnection
    init(_ c: FrameConnection) { phone = c }

    static func start(_ c: FrameConnection, port: Int, ready: () -> Void) async throws {
        let vnc = try await ClientBootstrap(group: Net.group).connectTimeout(.seconds(3)).channelOption(.autoRead, value: false)
            .channelInitializer { ch in ch.eventLoop.makeCompletedFuture { try ch.pipeline.syncOperations.addHandler(Bridge(c)) } }
            .connect(host: "127.0.0.1", port: port).get()
        c.start(onFrame: { f in
            if f.kind == .screenSharing { vnc.writeAndFlush(ByteBuffer(bytes: f.data), promise: nil) }
            else if let m = try? Message(data: f.data) { if m.type == T.ping { c.send(T.pong, Empty()) } else if m.type == T.bye { c.close() } }
        }, onClose: { vnc.close(promise: nil) })
        ready()
        vnc.read()
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let ch = context.channel
        // Reads the next piece only once this one has left, so a slow phone can't fill memory.
        phone.send(.screenSharing, Data(unwrapInboundIn(data).readableBytesView)).whenComplete { _ in ch.read() }
    }
    func channelInactive(context: ChannelHandlerContext) { phone.close() }
    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
}
