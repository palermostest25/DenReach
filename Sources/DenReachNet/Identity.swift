import Crypto
import DenReachProtocol
import Foundation
import NIOCore
import NIOSSL
import SwiftASN1
import X509

/// A long-lived key and its self-signed certificate. Both sides pin the other's certificate
/// by SHA-256, so no certificate authority or name check is involved.
public struct Identity: @unchecked Sendable {
    public let certificate: Data   // DER
    public let key: NIOSSLPrivateKey
    public var fingerprint: Data { Self.fingerprint(of: certificate) }

    public static func fingerprint(of der: Data) -> Data { Data(SHA256.hash(data: der)) }

    public init(certificate: Data, key: NIOSSLPrivateKey) { self.certificate = certificate; self.key = key }

    /// A key held in memory. `stored` goes to the Keychain on the Mac.
    public static func generate(name: String) throws -> (identity: Identity, stored: Data) {
        let key = P256.Signing.PrivateKey()
        let cert = try selfSigned(name: name, key: .init(key))
        let stored = try JSONEncoder().encode(Stored(key: key.derRepresentation, certificate: cert))
        return (try Identity(stored: stored), stored)
    }

    public init(stored: Data) throws {
        let s = try JSONDecoder().decode(Stored.self, from: stored)
        self.init(certificate: s.certificate, key: try NIOSSLPrivateKey(bytes: Array(s.key), format: .der))
    }

    private struct Stored: Codable { var key: Data; var certificate: Data }

    public static func selfSigned(name: String, key: Certificate.PrivateKey) throws -> Data {
        let subject = try DistinguishedName { CommonName(name) }
        let cert = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: key.publicKey,
            notValidBefore: Date(timeIntervalSinceNow: -86_400), notValidAfter: Date(timeIntervalSinceNow: 30 * 365 * 86_400),
            issuer: subject, subject: subject, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions { Critical(BasicConstraints.notCertificateAuthority) }, issuerPrivateKey: key)
        var s = DER.Serializer()
        try s.serialize(cert)
        return Data(s.serializedBytes)
    }

    func configure(_ c: inout TLSConfiguration) throws {
        c.minimumTLSVersion = .tlsv13
        c.certificateChain = [.certificate(try NIOSSLCertificate(bytes: Array(certificate), format: .der))]
        c.privateKey = .privateKey(key)
        // The verification callbacks pin instead.
        c.certificateVerification = .noHostnameVerification
    }
}

#if canImport(CryptoKit) && !os(macOS)
import CryptoKit

/// Signs TLS handshakes with a key that never leaves the Secure Enclave.
/// The key's access control asks for Face ID, Touch ID or the passcode.
public struct EnclaveKey: NIOSSLCustomPrivateKey, Hashable {
    let key: CryptoKit.SecureEnclave.P256.Signing.PrivateKey
    public init(_ key: CryptoKit.SecureEnclave.P256.Signing.PrivateKey) { self.key = key }
    public var signatureAlgorithms: [SignatureAlgorithm] { [.ecdsaSecp256R1Sha256] }
    public var derBytes: [UInt8] { [] }
    public static func == (a: Self, b: Self) -> Bool { a.key.dataRepresentation == b.key.dataRepresentation }
    public func hash(into h: inout Hasher) { h.combine(key.dataRepresentation) }

    public func sign(channel: Channel, algorithm: SignatureAlgorithm, data: ByteBuffer) -> EventLoopFuture<ByteBuffer> {
        let p = channel.eventLoop.makePromise(of: ByteBuffer.self)
        let key = self.key, bytes = Data(data.readableBytesView)
        DispatchQueue.global(qos: .userInitiated).async {
            p.completeWith(Result { ByteBuffer(bytes: try key.signature(for: bytes).derRepresentation) })
        }
        return p.futureResult
    }
    public func decrypt(channel: Channel, data: ByteBuffer) -> EventLoopFuture<ByteBuffer> {
        channel.eventLoop.makeFailedFuture(WireError(.unsupported, "Signing key only"))
    }
}

public extension Identity {
    init(certificate: Data, enclave key: CryptoKit.SecureEnclave.P256.Signing.PrivateKey) {
        self.init(certificate: certificate, key: NIOSSLPrivateKey(customPrivateKey: EnclaveKey(key)))
    }
}
#endif
