#if canImport(CommonCrypto)
import CommonCrypto
import Compression
import DenReachProtocol
import Foundation

/// A small viewer for macOS's own Screen Sharing, used only to get past the lock screen.
/// It runs inside the paired TLS connection, which is what protects it: the sign-in below is Apple's
/// older VNC scheme and wouldn't be safe on its own. macOS checks the account, not DenReach.
/// The name and password are used once and never stored.
public final class ScreenSharingClient: @unchecked Sendable {
    public private(set) var width = 0, height = 0
    /// BGRX, `width * height * 4`. Read it inside `onUpdate`.
    public private(set) var pixels = [UInt8]()
    public var onUpdate: (@Sendable () -> Void)?
    public var onEnd: (@Sendable (WireError?) -> Void)?
    private var link: HostLink!
    private let input = ByteQueue()
    private var inflater = Inflater()
    private var task: Task<Void, Never>?

    public init() {}

    public func connect(identity: Identity, addresses: [String], port: Int, hello: Hello, pin: @escaping @Sendable (Data) -> Bool, user: String, password: String) async throws {
        let q = input
        link = try await HostLink.open(identity: identity, addresses: addresses, port: port, hello: hello, pin: pin,
                                       onFrame: { if $0.kind == .screenSharing { q.push($0.data) } }, onClose: { q.finish($0 ?? WireError(.failed, "Screen Sharing closed the connection.")) })
        do { try await handshake(user, password) } catch { link.close(); throw error }
        task = Task { [weak self] in
            do { while let self { try await self.message() } } catch { self?.link.close(); self?.onEnd?(error as? WireError) }
        }
    }
    public func close() { onEnd = nil; task?.cancel(); link?.close(); input.finish(WireError(.failed, "Closed")) }

    private func send(_ b: [UInt8]) { link.connection.send(.screenSharing, Data(b)) }
    private func u8() async throws -> Int { Int(try await input.read(1)[0]) }
    private func u16() async throws -> Int { let b = try await input.read(2); return Int(b[0]) << 8 | Int(b[1]) }
    private func u32() async throws -> Int { let b = try await input.read(4); return b.reduce(0) { $0 << 8 | Int($1) } }
    private static func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 255), UInt8(v & 255)] }
    private static func be32(_ v: Int) -> [UInt8] { be16(v >> 16 & 0xffff) + be16(v & 0xffff) }

    private func handshake(_ user: String, _ password: String) async throws {
        guard String(decoding: try await input.read(12), as: UTF8.self).hasPrefix("RFB ") else { throw WireError(.unsupported, "That isn’t Screen Sharing.") }
        send(Array("RFB 003.008\n".utf8))
        let n = try await u8()
        guard n > 0 else { let l = try await u32(); throw WireError(.failed, String(decoding: try await input.read(l), as: UTF8.self)) }
        guard try await input.read(n).contains(30) else { throw WireError(.unsupported, "This macOS doesn’t offer a sign-in DenReach knows.") }
        send([30])
        // Diffie-Hellman, then the name and password under AES-128 keyed with MD5 of the shared secret.
        let g = try await u16(), len = try await u16()
        guard (64...1024).contains(len) else { throw WireError(.failed, "Unexpected sign-in parameters.") }
        let prime = BigUInt(try await input.read(len)), theirs = BigUInt(try await input.read(len))
        var secret = [UInt8](repeating: 0, count: len)
        guard SecRandomCopyBytes(nil, len, &secret) == errSecSuccess else { throw WireError(.failed, "No random numbers.") }
        let x = BigUInt(secret), mine = BigUInt([UInt8(g >> 8), UInt8(g & 255)]).power(x, mod: prime), shared = theirs.power(x, mod: prime).bytes(len)
        var key = [UInt8](repeating: 0, count: 16)
        CC_MD5(shared, CC_LONG(len), &key)
        var plain = [UInt8](repeating: 0, count: 128)
        guard SecRandomCopyBytes(nil, 128, &plain) == errSecSuccess else { throw WireError(.failed, "No random numbers.") }
        for (at, s) in [(0, user), (64, password)] {
            let b = Array(s.utf8)
            guard b.count < 64 else { throw WireError(.tooLarge, "Screen Sharing allows at most 63 characters.") }
            plain.replaceSubrange(at..<(at + b.count + 1), with: b + [0])
        }
        var cipher = [UInt8](repeating: 0, count: 128), moved = 0
        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), key, 16, nil, plain, 128, &cipher, 128, &moved)
        plain.withUnsafeMutableBytes { _ = memset_s($0.baseAddress!, 128, 0, 128) }
        send(cipher + mine.bytes(len))
        guard try await u32() == 0 else { throw WireError(.notAllowed, "macOS didn’t accept that name and password, or this account isn’t allowed to use Screen Sharing.") }
        send([1])   // share with anyone already connected
        width = try await u16(); height = try await u16()
        _ = try await input.read(16); _ = try await input.read(try await u32())
        pixels = [UInt8](repeating: 0, count: width * height * 4)
        send([0, 0, 0, 0, 32, 24, 0, 1] + Self.be16(255) + Self.be16(255) + Self.be16(255) + [16, 8, 0, 0, 0, 0])   // BGRX
        send([2, 0] + Self.be16(3) + Self.be32(6) + Self.be32(0) + Self.be32(-223 & 0xffff_ffff))               // zlib, raw, desktop size
        ask(incremental: false)
        pointer(x: width / 2, y: height / 2, down: false)   // wakes the display
    }
    private func ask(incremental: Bool) { send([3, incremental ? 1 : 0, 0, 0, 0, 0] + Self.be16(width) + Self.be16(height)) }

    private func message() async throws {
        switch try await u8() {
        case 0:
            _ = try await input.read(1)
            for _ in 0..<(try await u16()) {
                let x = try await u16(), y = try await u16(), w = try await u16(), h = try await u16(), e = try await u32()
                if e == 0xffff_ff21 { width = w; height = h; pixels = [UInt8](repeating: 0, count: w * h * 4); ask(incremental: false); continue }
                guard x + w <= width, y + h <= height else { throw WireError(.failed, "Screen Sharing sent a bad picture.") }
                let raw: [UInt8]
                switch e {
                case 0: raw = Array(try await input.read(w * h * 4))
                case 6: raw = try inflater.inflate(try await input.read(try await u32()), size: w * h * 4)
                default: throw WireError(.unsupported, "Screen Sharing sent an unknown picture format.")
                }
                for r in 0..<h { let d = ((y + r) * width + x) * 4; pixels.replaceSubrange(d..<(d + w * 4), with: raw[(r * w * 4)..<((r + 1) * w * 4)]) }
            }
            onUpdate?(); ask(incremental: true)
        case 1: _ = try await input.read(3); _ = try await input.read(6 * (try await u16()))
        case 2: break
        case 3: _ = try await input.read(3); _ = try await input.read(try await u32())
        case let t: throw WireError(.unsupported, "Screen Sharing sent an unknown message (\(t)).")
        }
    }

    public func pointer(x: Int, y: Int, down: Bool) { send([5, down ? 1 : 0] + Self.be16(min(max(x, 0), width - 1)) + Self.be16(min(max(y, 0), height - 1))) }
    /// X11 key numbers: Latin-1 is itself, everything else in Unicode is offset.
    public func key(_ sym: UInt32) { for d: UInt8 in [1, 0] { send([4, d, 0, 0] + Self.be32(Int(sym))) } }
    public func type(_ s: String) { for u in s.unicodeScalars { key(u.value < 0x100 ? u.value : 0x0100_0000 | u.value) } }
    public static let returnKey: UInt32 = 0xff0d, deleteKey: UInt32 = 0xff08, escapeKey: UInt32 = 0xff1b
}

final class ByteQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data(), waiting: (Int, CheckedContinuation<Data, Error>)?, ended: Error?
    func push(_ d: Data) { lock.lock(); buffer.append(d); serve() }
    func finish(_ e: Error) { lock.lock(); if ended == nil { ended = e }; serve() }
    private func serve() {   // called locked
        guard let (n, k) = waiting else { return lock.unlock() }
        if buffer.count >= n { waiting = nil; let d = take(n); lock.unlock(); k.resume(returning: d) }
        else if let ended { waiting = nil; lock.unlock(); k.resume(throwing: ended) } else { lock.unlock() }
    }
    private func take(_ n: Int) -> Data { let d = Data(buffer.prefix(n)); buffer.removeFirst(n); if buffer.isEmpty { buffer = Data() }; return d }
    func read(_ n: Int) async throws -> Data {
        guard n > 0 else { return Data() }
        guard n < 200 << 20 else { throw WireError(.tooLarge, "Too much data.") }
        return try await withCheckedThrowingContinuation { k in lock.lock(); waiting = (n, k); serve() }
    }
}

/// One zlib stream across all rectangles, as VNC's zlib encoding wants.
struct Inflater {
    private var stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1), started = false
    init() { compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) }
    mutating func inflate(_ d: Data, size: Int) throws -> [UInt8] {
        // Apple's decoder takes the deflate data without zlib's two-byte header.
        let src = started ? Array(d) : Array(d.dropFirst(2)); started = true
        var out = [UInt8](repeating: 0, count: size)
        let left = src.withUnsafeBufferPointer { s in out.withUnsafeMutableBufferPointer { o -> Int in
            guard let sb = s.baseAddress, let ob = o.baseAddress else { return 0 }
            stream.pointee.src_ptr = sb; stream.pointee.src_size = s.count; stream.pointee.dst_ptr = ob; stream.pointee.dst_size = size
            while stream.pointee.dst_size > 0 {
                let before = (stream.pointee.src_size, stream.pointee.dst_size)
                if compression_stream_process(stream, 0) != COMPRESSION_STATUS_OK || before == (stream.pointee.src_size, stream.pointee.dst_size) { break }
            }
            return stream.pointee.dst_size
        } }
        guard left == 0 else { throw WireError(.failed, "Screen Sharing sent a damaged picture.") }
        return out
    }
}

/// Just enough arithmetic for the sign-in above. Not for protecting anything by itself.
struct BigUInt {
    private var w: [UInt32]   // least significant first
    init(_ b: some Collection<UInt8>) {
        w = []; var v: UInt32 = 0, n: UInt32 = 0
        for x in b.reversed() { v |= UInt32(x) << (8 * n); n += 1; if n == 4 { w.append(v); v = 0; n = 0 } }
        if n > 0 { w.append(v) }
        trim()
    }
    private init(words: [UInt32]) { w = words; trim() }
    private mutating func trim() { while w.last == 0 { w.removeLast() } }
    func bytes(_ n: Int) -> [UInt8] { (0..<n).reversed().map { i in i / 4 < w.count ? UInt8(truncatingIfNeeded: w[i / 4] >> (8 * UInt32(i % 4))) : 0 } }

    func power(_ e: BigUInt, mod m: BigUInt) -> BigUInt {
        guard !m.w.isEmpty else { return self }
        var r = BigUInt([1]), b = remainder(m)
        for word in e.w { var x = word; for _ in 0..<32 { if x & 1 == 1 { r = r.times(b).remainder(m) }; b = b.times(b).remainder(m); x >>= 1 } }
        return r
    }
    private func times(_ o: BigUInt) -> BigUInt {
        var r = [UInt32](repeating: 0, count: w.count + o.w.count)
        for i in w.indices { var c: UInt64 = 0; for j in o.w.indices { let t = UInt64(w[i]) * UInt64(o.w[j]) + UInt64(r[i + j]) + c; r[i + j] = UInt32(truncatingIfNeeded: t); c = t >> 32 }; r[i + o.w.count] = UInt32(c) }
        return BigUInt(words: r)
    }
    /// Knuth's algorithm D.
    private func remainder(_ m: BigUInt) -> BigUInt {
        if w.count < m.w.count { return self }
        if m.w.count == 1 { var r: UInt64 = 0; for x in w.reversed() { r = (r << 32 | UInt64(x)) % UInt64(m.w[0]) }; return BigUInt(words: [UInt32(r)]) }
        let s = UInt32(m.w.last!.leadingZeroBitCount), n = m.w.count
        func shift(_ a: [UInt32]) -> [UInt32] { var c: UInt32 = 0; var o = a.map { x -> UInt32 in defer { c = s == 0 ? 0 : x >> (32 - s) }; return x << s | c }; o.append(c); return o }
        let v = Array(shift(m.w).prefix(n)); var u = shift(w)
        for j in stride(from: u.count - n - 1, through: 0, by: -1) {
            let top = UInt64(u[j + n]) << 32 | UInt64(u[j + n - 1])
            var q = top / UInt64(v[n - 1]), r = top % UInt64(v[n - 1])
            while q > 0xffff_ffff || q * UInt64(v[n - 2]) > (r << 32 | UInt64(u[j + n - 2])) { q -= 1; r += UInt64(v[n - 1]); if r > 0xffff_ffff { break } }
            var borrow: Int64 = 0, carry: UInt64 = 0
            for i in 0..<n { let p = q * UInt64(v[i]) + carry; carry = p >> 32; let t = Int64(u[i + j]) - borrow - Int64(p & 0xffff_ffff); u[i + j] = UInt32(truncatingIfNeeded: t); borrow = t < 0 ? 1 : 0 }
            let t = Int64(u[j + n]) - borrow - Int64(carry); u[j + n] = UInt32(truncatingIfNeeded: t)
            if t < 0 { var c: UInt64 = 0; for i in 0..<n { let x = UInt64(u[i + j]) + UInt64(v[i]) + c; u[i + j] = UInt32(truncatingIfNeeded: x); c = x >> 32 }; u[j + n] = u[j + n] &+ UInt32(c) }
        }
        var c: UInt32 = 0
        let o = u.prefix(n).reversed().map { x -> UInt32 in defer { c = s == 0 ? 0 : x << (32 - s) }; return x >> s | c }
        return BigUInt(words: o.reversed())
    }
}
#endif
