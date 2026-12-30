import CryptoKit
import DenReachNet
import DenReachProtocol
import Foundation
import LocalAuthentication
import Security
import X509

/// This device's key. On a real device it lives in the Secure Enclave and every use needs Face ID, Touch ID or the passcode.
enum Vault {
    private struct Stored: Codable { var key: Data; var certificate: Data }

    static func unlock() async throws -> Identity {
        #if targetEnvironment(simulator)
        if let d = read("sim") { return try Identity(stored: d) }
        let g = try Identity.generate(name: "DenReach simulator"); try write("sim", g.stored); return g.identity
        #else
        let c = LAContext()
        guard c.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { throw WireError(.permission, "Set a passcode on this device first. DenReach uses it to protect access to your Mac.") }
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, [.privateKeyUsage, .userPresence], nil) else { throw WireError(.failed, "The Secure Enclave isn’t available.") }
        try await c.evaluateAccessControl(access, operation: .useKeySign, localizedReason: "Connect to your Mac")
        if let d = read("enclave"), let s = try? JSONDecoder().decode(Stored.self, from: d) {
            return Identity(certificate: s.certificate, enclave: try .init(dataRepresentation: s.key, authenticationContext: c))
        }
        let k = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access, authenticationContext: c)
        let cert = try Identity.selfSigned(name: "DenReach device", key: Certificate.PrivateKey(k))
        try write("enclave", JSONEncoder().encode(Stored(key: k.dataRepresentation, certificate: cert)))
        return Identity(certificate: cert, enclave: k)
        #endif
    }

    static var hosts: [PairedHost] {
        get { read("hosts").flatMap { try? JSONDecoder().decode([PairedHost].self, from: $0) } ?? [] }
        set { try? write("hosts", JSONEncoder().encode(newValue)) }
    }

    private static func query(_ a: String) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: "DenReach", kSecAttrAccount: a] }
    private static func read(_ a: String) -> Data? {
        var out: CFTypeRef?
        return SecItemCopyMatching(query(a).merging([kSecReturnData: true]) { $1 } as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }
    private static func write(_ a: String, _ d: Data) throws {
        SecItemDelete(query(a) as CFDictionary)
        let s = SecItemAdd(query(a).merging([kSecValueData: d, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]) { $1 } as CFDictionary, nil)
        guard s == errSecSuccess else { throw WireError(.failed, "The keychain couldn’t save that (\(s)).") }
    }
}
