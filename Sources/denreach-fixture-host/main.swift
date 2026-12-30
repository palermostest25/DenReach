// denreach-fixture-host [--port N] [--video file.h264] [--share folder] [--dir state] [--screen-sharing port]
// Pairs automatically with whoever has the code it prints. For testing clients only.
import DenReachHostCore
import DenReachNet
import DenReachProtocol
import DenReachTesting
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
func opt(_ n: String) -> String? { args.firstIndex(of: n).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
let dir = URL(fileURLWithPath: opt("--dir") ?? NSTemporaryDirectory() + "denreach-fixture")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let backend = FixtureBackend(folders: opt("--share").map { [SharedFolder(id: "share", url: URL(fileURLWithPath: $0))] } ?? [])
if let v = opt("--video") { backend.video = accessUnits(try Data(contentsOf: URL(fileURLWithPath: v))) }
backend.screenSharingPort = opt("--screen-sharing").flatMap(Int.init)
backend.onLog = { print("event:", $0) }
let keyFile = dir.appendingPathComponent("identity")
let identity: Identity
if let d = try? Data(contentsOf: keyFile) { identity = try Identity(stored: d) }
else { let g = try Identity.generate(name: "Fixture Mac"); try g.stored.write(to: keyFile); identity = g.identity }
let server = try HostServer(identity: identity, devices: DeviceStore(url: dir.appendingPathComponent("devices.json")), backend: backend,
                            port: opt("--port").flatMap(Int.init) ?? Wire.defaultPort, name: { "Fixture Mac" }, addresses: { ["10.0.2.2", "127.0.0.1"] },
                            approve: { print("pairing:", $0.device); return true }, changed: { print("session:", $0?.device ?? "none") })
func offer() { let p = server.pairingLink(); print("link:", p.link.url.absoluteString); print("code:", p.code.text) }
offer()
while let line = readLine() {
    switch line {
    case "pair": offer()
    case "lock": backend.set(desktop: .locked); await server.stateChanged()
    case "unlock": backend.set(desktop: .ready); await server.stateChanged()
    case "revoke": for d in server.devices.devices { await server.revoke(d.fingerprint) }
    case "drop": server.dropMedia()
    default: print("pair, lock, unlock, revoke or drop")
    }
}
while true { try await Task.sleep(nanoseconds: 1 << 40) }
