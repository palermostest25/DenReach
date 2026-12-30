import Crypto
import DenReachProtocol
import Foundation

public struct PairedDevice: Codable, Hashable, Identifiable, Sendable {
    public var fingerprint: Data
    public var name: String
    public var platform: String
    public var paired: Date
    public var lastSeen: Date
    /// Files are a separate permission from control.
    public var files: Bool
    public var id: Data { fingerprint }
}

public final class DeviceStore: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var items: [PairedDevice]
    public init(url: URL) {
        self.url = url
        items = (try? JSONDecoder().decode([PairedDevice].self, from: Data(contentsOf: url))) ?? []
    }
    public var devices: [PairedDevice] { lock.withLock { items } }
    public func device(_ fingerprint: Data) -> PairedDevice? { lock.withLock { items.first { $0.fingerprint == fingerprint } } }
    public func save(_ d: PairedDevice) throws { try change { $0.removeAll { $0.fingerprint == d.fingerprint }; $0.append(d) } }
    public func remove(_ fingerprint: Data) throws { try change { $0.removeAll { $0.fingerprint == fingerprint } } }
    public func update(_ fingerprint: Data, _ f: (inout PairedDevice) -> Void) throws {
        try change { for i in $0.indices where $0[i].fingerprint == fingerprint { f(&$0[i]) } }
    }
    private func change(_ f: (inout [PairedDevice]) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        f(&items)   // takes effect in memory even if the disk is full, so a revocation always holds
        try JSONEncoder().encode(items).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// One pairing offer at a time: random, short-lived, single-use, and withdrawn after a few wrong guesses.
public final class PairingDesk: @unchecked Sendable {
    public struct Offer: Sendable { public var token: Data; public var short: Data; public var expires: Date }
    public static let lifetime: TimeInterval = 300
    static let maxWrong = 5
    private let lock = NSLock()
    private var offer: Offer?
    private var wrong = 0
    private var failures: [String: [Date]] = [:]
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

    public func begin() -> Offer {
        func random(_ n: Int) -> Data { SymmetricKey(size: .init(bitCount: n * 8)).withUnsafeBytes { Data($0) } }
        let o = Offer(token: random(16), short: random(5), expires: now().addingTimeInterval(Self.lifetime))
        lock.withLock { offer = o; wrong = 0 }
        return o
    }
    public func cancel() { lock.withLock { offer = nil } }
    public var isOpen: Bool { lock.withLock { offer.map { $0.expires > now() } ?? false } }

    /// Uses up the offer if `token` is right.
    public func redeem(_ token: Data, from address: String) -> WireError? {
        lock.lock(); defer { lock.unlock() }
        if limited(address) { return WireError(.rateLimited, "Too many attempts. Wait a minute and try again.") }
        guard let o = offer, o.expires > now() else {
            offer = nil
            fail(address)
            return WireError(.pairingExpired, "That code has expired. Show a new one on the Mac.")
        }
        guard Self.same(token, o.token) || Self.same(token, o.short) else {
            wrong += 1; fail(address)
            if wrong >= Self.maxWrong { offer = nil }
            return WireError(.unpaired, "That code isn’t right.")
        }
        offer = nil
        return nil
    }
    /// Unknown devices that keep knocking are slowed down too.
    public func noteStranger(_ address: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let l = limited(address); if !l { fail(address) }
        return l
    }
    private func limited(_ a: String) -> Bool { (failures[a] ?? []).filter { now().timeIntervalSince($0) < 60 }.count >= 10 }
    private func fail(_ a: String) {
        if failures.count > 1000 { failures = [:] }
        failures[a] = (failures[a] ?? []).filter { now().timeIntervalSince($0) < 60 } + [now()]
    }
    private static func same(_ a: Data, _ b: Data) -> Bool {
        a.count == b.count && zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
