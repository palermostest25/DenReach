import Foundation

/// What the Mac's QR code carries. The fingerprint pins the host before anything is sent to it.
public struct PairingLink: Hashable, Sendable {
    public var name: String
    public var fingerprint: Data   // SHA-256 of the host certificate
    public var token: Data
    public var port: Int
    public var addresses: [String]
    public var expires: Date

    public init(name: String, fingerprint: Data, token: Data, port: Int, addresses: [String], expires: Date) {
        self.name = name; self.fingerprint = fingerprint; self.token = token
        self.port = port; self.addresses = addresses; self.expires = expires
    }

    public var url: URL {
        var c = URLComponents()
        c.scheme = "denreach"; c.host = "pair"
        c.queryItems = [
            .init(name: "v", value: "1"), .init(name: "n", value: name), .init(name: "f", value: fingerprint.base64URL),
            .init(name: "t", value: token.base64URL), .init(name: "p", value: String(port)),
            .init(name: "a", value: addresses.joined(separator: ",")), .init(name: "e", value: String(Int(expires.timeIntervalSince1970))),
        ]
        return c.url!
    }

    public init?(url: URL) {
        guard url.scheme == "denreach", url.host == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func q(_ n: String) -> String? { items.first { $0.name == n }?.value }
        guard q("v") == "1", let f = q("f").flatMap(Data.init(base64URL:)), f.count == 32,
              let t = q("t").flatMap(Data.init(base64URL:)), t.count >= 5,
              let p = q("p").flatMap(Int.init), (1...65535).contains(p), let e = q("e").flatMap(Double.init) else { return nil }
        self.init(name: q("n") ?? "Mac", fingerprint: f, token: t, port: p,
                  addresses: (q("a") ?? "").split(separator: ",").map(String.init), expires: Date(timeIntervalSince1970: e))
    }
}

/// The same thing typed by hand: 80 bits of the host fingerprint, then a 40-bit single-use token.
public struct PairingCode: Hashable, Sendable {
    public var hostPrefix: Data
    public var token: Data
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")   // Crockford

    public init(fingerprint: Data, token: Data) { hostPrefix = Data(fingerprint.prefix(10)); self.token = Data(token.prefix(5)) }

    public init?(_ typed: String) {
        var bits = 0, value = 0, out = Data()
        for ch in typed.uppercased() where ch != "-" && !ch.isWhitespace {
            let c: Character = ch == "O" ? "0" : (ch == "I" || ch == "L") ? "1" : ch
            guard let i = Self.alphabet.firstIndex(of: c) else { return nil }
            value = value << 5 | i; bits += 5
            if bits >= 8 { bits -= 8; out.append(UInt8(value >> bits & 0xff)); value &= (1 << bits) - 1 }
        }
        guard out.count == 15, bits == 0 else { return nil }
        hostPrefix = Data(out.prefix(10)); token = Data(out.suffix(5))
    }

    public var text: String {
        var bits = 0, value = 0, out: [Character] = []
        for b in hostPrefix + token {
            value = value << 8 | Int(b); bits += 8
            while bits >= 5 { bits -= 5; out.append(Self.alphabet[value >> bits & 31]); value &= (1 << bits) - 1 }
        }
        return stride(from: 0, to: out.count, by: 4).map { String(out[$0..<min($0 + 4, out.count)]) }.joined(separator: "-")
    }

    public func matches(fingerprint: Data) -> Bool { fingerprint.prefix(10) == hostPrefix }
}

public extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    init?(base64URL s: String) {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        self.init(base64Encoded: t)
    }
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
