import Crypto
import DenReachProtocol
import Foundation

/// A Mac this device has paired with.
public struct PairedHost: Codable, Hashable, Identifiable, Sendable {
    public var name: String
    public var fingerprint: Data
    public var addresses: [String]
    public var port: Int
    /// Addresses typed by the person, kept when the host reports new ones.
    public var ownAddresses: [String]
    public var id: Data { fingerprint }
    public init(name: String, fingerprint: Data, addresses: [String], port: Int, ownAddresses: [String] = []) {
        self.name = name; self.fingerprint = fingerprint; self.addresses = addresses; self.port = port; self.ownAddresses = ownAddresses
    }
    public var allAddresses: [String] { ownAddresses + addresses }
}

/// One authenticated connection to a host, with request/reply on top.
/// Nothing is ever resent: a request that loses its connection fails.
public final class HostLink: @unchecked Sendable {
    public let connection: FrameConnection
    public let welcome: Welcome
    private let lock = NSLock()
    private var nextID = 1
    private var waiting: [Int: @Sendable (Result<Message, Error>) -> Void] = [:]
    private var closed = false
    private var pinger: Task<Void, Never>?
    private var pingSent: Date?
    private var _roundTrip: TimeInterval?
    private var handler: (@Sendable (Message) -> Void)?
    /// Replaces the `onMessage` given to `open`.
    public func setMessageHandler(_ f: @escaping @Sendable (Message) -> Void) { lock.withLock { handler = f } }
    public var roundTrip: TimeInterval? { lock.withLock { _roundTrip } }

    private init(connection: FrameConnection, welcome: Welcome) { self.connection = connection; self.welcome = welcome }

    public static func open(identity: Identity, addresses: [String], port: Int, hello: Hello,
                            pin: @escaping @Sendable (Data) -> Bool,
                            onWaiting: @escaping @Sendable () -> Void = {},
                            onMessage: @escaping @Sendable (Message) -> Void = { _ in },
                            onFrame: @escaping @Sendable (Frame) -> Void = { _ in },
                            onClose: @escaping @Sendable (WireError?) -> Void = { _ in }) async throws -> HostLink {
        let conn = try await Dialer.connect(identity: identity, addresses: addresses, port: port, pin: pin)
        let box = Box()
        let welcome: Welcome = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                box.k = k
                conn.start(onFrame: { f in
                    if let link = box.link { link.handle(f, onMessage, onFrame, box); return }
                    guard f.kind == .json, let m = try? Message(data: f.data) else { return }
                    switch m.type {
                    case T.waiting: onWaiting()
                    case T.welcome:
                        guard let w = try? m.decode(Welcome.self) else { return conn.close() }
                        // Set here, on the event loop, so frames right behind this one aren't lost.
                        box.link = HostLink(connection: conn, welcome: w)
                        box.finish(.success(w))
                    case T.error: box.finish(.failure((try? m.decode(WireError.self)) ?? WireError(.failed, "Refused"))); conn.close()
                    default: break
                    }
                }, onClose: {
                    box.finish(.failure(WireError(.failed, "The Mac closed the connection")))
                    if let l = box.link { l.end(); onClose(box.reason) }
                })
                conn.send(T.hello, hello)
            }
        } onCancel: { conn.close() }
        _ = welcome
        let link = box.link!
        link.startPinging()
        return link
    }

    private final class Box: @unchecked Sendable {
        var k: CheckedContinuation<Welcome, Error>?
        var link: HostLink?
        var reason: WireError?
        let lock = NSLock()
        func finish(_ r: Result<Welcome, Error>) {
            lock.lock(); let c = k; k = nil; lock.unlock()
            c?.resume(with: r)
        }
    }

    private func handle(_ f: Frame, _ onMessage: (Message) -> Void, _ onFrame: (Frame) -> Void, _ box: Box) {
        guard f.kind == .json else { return onFrame(f) }
        guard let m = try? Message(data: f.data) else { return }
        if m.type == T.pong {
            lock.withLock { if let s = pingSent { _roundTrip = Date().timeIntervalSince(s); pingSent = nil } }
            return
        }
        if m.type == T.bye { box.reason = try? m.decode(WireError.self) }
        if let re = m.re {
            let k = lock.withLock { waiting.removeValue(forKey: re) }
            if m.type == T.error { k?(.failure((try? m.decode(WireError.self)) ?? WireError(.failed, "Failed"))) }
            else { k?(.success(m)) }
            return
        }
        if let h = lock.withLock({ handler }) { h(m) } else { onMessage(m) }
    }

    private func startPinging() {
        pinger = Task { [weak self] in
            while !Task.isCancelled, let self {
                self.lock.withLock { if self.pingSent == nil { self.pingSent = Date() } }
                self.connection.send(T.ping, Empty())
                if Date().timeIntervalSince(self.connection.lastReceived) > 8 { self.connection.close(); return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func end() {
        lock.lock()
        closed = true
        let all = waiting.values; waiting = [:]
        lock.unlock()
        pinger?.cancel()
        all.forEach { $0(.failure(WireError(.failed, "The connection was lost"))) }
    }

    /// Sends before it returns, so calls made one after another reach the Mac in that order. Typing depends on this.
    /// `done` is called once, on any thread.
    public func post<B: Encodable>(_ type: String, _ body: B, timeout: TimeInterval = 15, done: @escaping @Sendable (Result<Message, Error>) -> Void) {
        let id: Int = lock.withLock { nextID += 1; return nextID }
        let msg: Message
        do { msg = try Message(type, id: id, body) } catch { return done(.failure(error)) }
        let timer = Task { [weak self] in
            try await Task.sleep(nanoseconds: UInt64(timeout * 1e9))
            self?.lock.withLock { self?.waiting.removeValue(forKey: id) }?(.failure(WireError(.failed, "The Mac didn’t answer")))
        }
        let open: Bool = lock.withLock {
            if !closed { waiting[id] = { timer.cancel(); done($0) } }
            return !closed
        }
        guard open else { timer.cancel(); return done(.failure(WireError(.failed, "The connection was lost"))) }
        connection.send(msg)
    }
    public func request<B: Encodable, R: Decodable>(_ type: String, _ body: B, timeout: TimeInterval = 15, as: R.Type = R.self) async throws -> R {
        let m: Message = try await withCheckedThrowingContinuation { k in post(type, body, timeout: timeout) { k.resume(with: $0) } }
        return try m.decode(R.self)
    }
    public func send<B: Encodable>(_ type: String, _ body: B) { connection.send(type, body) }
    public func close() { connection.send(T.bye, Empty()); connection.close() }
}

/// Downloads one file at a time over its own connection, so transfers never delay input.
public final class FileLink: @unchecked Sendable {
    private var link: HostLink!
    private let lock = NSLock()
    private var sink: FileHandle?
    private var hash = SHA256()
    private var got: Int64 = 0
    private var end: CheckedContinuation<FileEnd, Error>?
    private var ended: Result<FileEnd, Error>?
    private var progress: (@Sendable (Int64) -> Void)?

    public static func open(identity: Identity, host: PairedHost, hello: Hello) async throws -> FileLink {
        let f = FileLink()
        f.link = try await HostLink.open(identity: identity, addresses: host.allAddresses, port: host.port, hello: hello,
                                         pin: { $0 == host.fingerprint },
                                         onMessage: { [weak f] in f?.message($0) }, onFrame: { [weak f] in f?.frame($0) },
                                         onClose: { [weak f] in f?.finish(.failure($0 ?? WireError(.failed, "The connection was lost"))) })
        return f
    }

    public var isOpen: Bool { link.connection.channel.isActive }
    public func roots() async throws -> [FileRoot] { try await link.request(T.fileRoots, Empty(), as: FileRoots.self).roots }
    public func list(_ f: FileRef) async throws -> [FileEntry] { try await link.request(T.fileList, f, as: FileList.self).entries }
    public func close() { link.close() }

    /// Saves to `partial`, continuing it when `version` still matches, and returns the file's version.
    /// Throws unless the finished file's SHA-256 matches the Mac's.
    public func download(_ file: FileRef, to partial: URL, version: String?, onVersion: (String, Int64) -> Void, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let fm = FileManager.default
        var offset: Int64 = 0
        var h = SHA256()
        if version != nil, let r = try? FileHandle(forReadingFrom: partial) {
            while let d = try r.read(upToCount: 1 << 20), !d.isEmpty { h.update(data: d); offset += Int64(d.count) }
        } else { _ = fm.createFile(atPath: partial.path, contents: nil) }
        let out = try FileHandle(forWritingTo: partial)
        try out.seekToEnd()
        lock.withLock { sink = out; hash = h; got = offset; ended = nil; self.progress = progress }
        defer { lock.withLock { sink = nil; self.progress = nil }; try? out.close() }
        let s: FileStart = try await link.request(T.fileRead, FileRead(file: file, offset: offset, version: version))
        onVersion(s.version, s.size)
        let e: FileEnd = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { k in
                lock.lock()
                if let r = ended { lock.unlock(); return k.resume(with: r) }
                end = k
                lock.unlock()
            }
        } onCancel: { [self] in
            // Closing means late bytes can never reach the next download.
            finish(.failure(CancellationError())); link.close()
        }
        if let err = e.error { throw err }
        let (size, digest) = lock.withLock { (got, Data(hash.finalize()).hex) }
        guard size == s.size, digest == e.sha256 else { throw WireError(.changed, "The file didn’t arrive intact. Try again.") }
    }

    private func frame(_ f: Frame) {
        guard f.kind == .file else { return }
        lock.lock()
        if let sink {
            do { try sink.write(contentsOf: f.data); hash.update(data: f.data); got += Int64(f.data.count) }
            catch { lock.unlock(); return finish(.failure(error)) }
        }
        let (n, p) = (got, progress)
        lock.unlock()
        p?(n)
    }
    private func message(_ m: Message) {
        if m.type == T.fileEnd, let e = try? m.decode(FileEnd.self) { finish(.success(e)) }
    }
    private func finish(_ r: Result<FileEnd, Error>) {
        lock.lock()
        let k = end; end = nil
        if k == nil { ended = r }
        lock.unlock()
        k?.resume(with: r)
    }
}
