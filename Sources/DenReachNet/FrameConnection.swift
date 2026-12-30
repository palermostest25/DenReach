import DenReachProtocol
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS

public struct Frame: Sendable {
    public var kind: FrameKind
    public var data: Data
    public init(kind: FrameKind, data: Data) { self.kind = kind; self.data = data }
}

/// Length-prefixed frames over one TLS connection. Callbacks arrive in order on the event loop.
public final class FrameConnection: @unchecked Sendable {
    public let channel: Channel
    /// SHA-256 of the certificate the other side proved it holds.
    public internal(set) var peerFingerprint = Data()
    private let lock = NSLock()
    private var _onFrame: (@Sendable (Frame) -> Void)?
    private var _onClose: (@Sendable () -> Void)?
    private var backlog: [Frame] = []
    private var closed = false
    private var limit = Wire.maxUnauthenticated
    private var pending = 0
    private var _lastReceived = Date()

    init(channel: Channel) { self.channel = channel }

    public var lastReceived: Date { lock.withLock { _lastReceived } }
    /// Bytes handed to the connection that the network hasn't taken yet.
    public var pendingBytes: Int { lock.withLock { pending } }
    public var maxFrame: Int { get { lock.withLock { limit } } set { lock.withLock { limit = newValue } } }
    public var remoteAddress: String { channel.remoteAddress?.ipAddress ?? "" }
    public var localAddress: String { channel.localAddress?.ipAddress ?? "" }

    /// Frames that arrived before this was set are delivered first.
    public func start(onFrame: @escaping @Sendable (Frame) -> Void, onClose: @escaping @Sendable () -> Void) {
        channel.eventLoop.execute { [self] in
            lock.lock()
            _onFrame = onFrame; _onClose = onClose
            let early = backlog; backlog = []
            let isClosed = closed
            lock.unlock()
            early.forEach(onFrame)
            if isClosed { onClose() }
        }
    }

    func received(_ f: Frame) {
        lock.lock()
        _lastReceived = Date()
        guard let h = _onFrame else { backlog.append(f); lock.unlock(); return }
        lock.unlock()
        h(f)
    }
    func didClose() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        let h = _onClose
        _onFrame = { _ in }; _onClose = nil
        lock.unlock()
        h?()
    }

    @discardableResult
    public func send(_ kind: FrameKind, _ parts: Data...) -> EventLoopFuture<Void> {
        let n = parts.reduce(0) { $0 + $1.count }
        var b = channel.allocator.buffer(capacity: n + 5)
        b.writeInteger(UInt32(n)); b.writeInteger(kind.rawValue)
        for p in parts { b.writeBytes(p) }
        lock.withLock { pending += n }
        let f = channel.writeAndFlush(b)
        f.whenComplete { [weak self] _ in self?.lock.withLock { self!.pending -= n } }
        return f
    }
    @discardableResult
    public func send(_ m: Message) -> EventLoopFuture<Void> {
        do { return send(.json, try m.encoded()) } catch { return channel.eventLoop.makeFailedFuture(error) }
    }
    public func send<B: Encodable>(_ type: String, id: Int? = nil, re: Int? = nil, _ body: B) {
        if let m = try? Message(type, id: id, re: re, body) { send(m) }
    }
    public func close() { channel.close(promise: nil) }
}

final class FrameHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private var buffer = ByteBuffer()
    let connection: FrameConnection
    let onReady: (FrameConnection) -> Void
    init(_ c: FrameConnection, onReady: @escaping (FrameConnection) -> Void) { connection = c; self.onReady = onReady }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted = event as? TLSUserEvent { onReady(connection) }
        context.fireUserInboundEventTriggered(event)
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var b = unwrapInboundIn(data)
        buffer.writeBuffer(&b)
        while let n = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self) {
            guard n <= connection.maxFrame else { context.close(promise: nil); return }
            guard buffer.readableBytes >= Int(n) + 5 else { break }
            buffer.moveReaderIndex(forwardBy: 4)
            let kind = FrameKind(rawValue: buffer.readInteger()!)
            let data = Data(buffer.readSlice(length: Int(n))!.readableBytesView)
            if let kind { connection.received(Frame(kind: kind, data: data)) }
        }
        buffer.discardReadBytes()
    }
    func channelInactive(context: ChannelHandlerContext) { connection.didClose(); context.fireChannelInactive() }
    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
}

public enum Net { public static let group = MultiThreadedEventLoopGroup.singleton }

private func leaf(_ chain: [NIOSSLCertificate]) -> Data? { chain.first.flatMap { try? Data($0.toDERBytes()) } }

public final class FrameListener: @unchecked Sendable {
    private let channel: Channel
    public var port: Int { channel.localAddress?.port ?? 0 }

    /// Every client must present a certificate. Whether it is allowed is decided at `hello`,
    /// so an unpaired phone can be told so.
    public init(identity: Identity, host: String, port: Int, onConnection: @escaping @Sendable (FrameConnection) -> Void) throws {
        let own = try NIOSSLCertificate(bytes: Array(identity.certificate), format: .der)
        var c = TLSConfiguration.makeServerConfiguration(certificateChain: [.certificate(own)], privateKey: .privateKey(identity.key))
        try identity.configure(&c)
        let ctx = try NIOSSLContext(configuration: c)
        let boot = ServerBootstrap(group: Net.group)
            .serverChannelOption(.backlog, value: 16)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.tcpOption(.tcp_nodelay), value: 1)
            .childChannelOption(.writeBufferWaterMark, value: .init(low: 64 << 10, high: 512 << 10))
            .childChannelInitializer { ch in
                ch.eventLoop.makeCompletedFuture {
                    let conn = FrameConnection(channel: ch)
                    let tls = NIOSSLServerHandler(context: ctx, customVerificationCallback: { chain, p in
                        guard let der = leaf(chain) else { return p.succeed(.failed) }
                        conn.peerFingerprint = Identity.fingerprint(of: der)
                        p.succeed(.certificateVerified)
                    })
                    try ch.pipeline.syncOperations.addHandlers([tls, FrameHandler(conn, onReady: onConnection)])
                    ch.eventLoop.scheduleTask(in: .seconds(10)) { if conn.peerFingerprint.isEmpty { ch.close(promise: nil) } }
                }
            }
        channel = try boot.bind(host: host, port: port).wait()
    }
    public func close() { channel.close(promise: nil) }
}

public enum Dialer {
    /// Tries every address, a little apart, and keeps the first that proves it is the pinned host.
    public static func connect(identity: Identity, addresses: [String], port: Int, timeout: TimeInterval = 8,
                               pin: @escaping @Sendable (Data) -> Bool) async throws -> FrameConnection {
        var seen = Set<String>()
        let list = addresses.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !list.isEmpty else { throw WireError(.notFound, "No address to try") }
        return try await withThrowingTaskGroup(of: Result<FrameConnection, Error>.self) { g in
            for (i, a) in list.enumerated() {
                g.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(i) * 150_000_000)
                    if Task.isCancelled { return .failure(CancellationError()) }
                    do { return .success(try await dial(identity: identity, address: a, port: port, timeout: timeout, pin: pin)) }
                    catch { return .failure(error) }
                }
            }
            var winner: FrameConnection?, wrongHost: Error?, last: Error = WireError(.failed, "Unreachable")
            for try await r in g {
                switch r {
                case .success(let c):
                    if winner == nil { winner = c; g.cancelAll() } else { c.close() }
                case .failure(let e):
                    if (e as? WireError)?.code == .unpaired { wrongHost = e }
                    if !(e is CancellationError) { last = e }
                }
            }
            if let winner { return winner }
            throw wrongHost ?? last
        }
    }

    static func dial(identity: Identity, address: String, port: Int, timeout: TimeInterval, pin: @escaping @Sendable (Data) -> Bool) async throws -> FrameConnection {
        var c = TLSConfiguration.makeClientConfiguration()
        try identity.configure(&c)
        let ctx = try NIOSSLContext(configuration: c)
        let ready = Net.group.next().makePromise(of: FrameConnection.self)
        let boot = ClientBootstrap(group: Net.group)
            .channelOption(.tcpOption(.tcp_nodelay), value: 1)
            .connectTimeout(.milliseconds(Int64(timeout * 1000)))
            .channelInitializer { ch in
                ch.eventLoop.makeCompletedFuture {
                    let conn = FrameConnection(channel: ch)
                    let tls = try NIOSSLClientHandler(context: ctx, serverHostname: nil, customVerificationCallback: { chain, p in
                        guard let der = leaf(chain), pin(Identity.fingerprint(of: der)) else {
                            ready.fail(WireError(.unpaired, "A different computer answered at this address"))
                            return p.succeed(.failed)
                        }
                        conn.peerFingerprint = Identity.fingerprint(of: der)
                        p.succeed(.certificateVerified)
                    })
                    try ch.pipeline.syncOperations.addHandlers([tls, FrameHandler(conn, onReady: { ready.succeed($0) })])
                    ch.closeFuture.whenComplete { _ in ready.fail(WireError(.failed, "Connection closed")) }
                    ch.eventLoop.scheduleTask(in: .milliseconds(Int64(timeout * 1000))) {
                        ready.fail(WireError(.failed, "Timed out"))
                    }
                }
            }
        let f = boot.connect(host: address, port: port)
        f.whenFailure { ready.fail($0) }
        do {
            let conn = try await ready.futureResult.get()
            conn.maxFrame = Wire.maxJSON
            return conn
        } catch {
            f.whenSuccess { $0.close(promise: nil) }
            throw error
        }
    }
}
