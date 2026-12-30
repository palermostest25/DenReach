import AppKit
import Combine
import DenReachHostCore
import DenReachNet
import DenReachProtocol
import Network
import ServiceManagement
import SystemConfiguration

@MainActor final class HostModel: ObservableObject {
    static let shared = HostModel()

    @Published var session: HostServer.ActiveSession?
    @Published var devices: [PairedDevice] = []
    @Published var state = HostState(desktop: .ready, screenRecording: false, accessibility: false, onPower: true)
    @Published var problem: String?
    @Published var offer: (link: PairingLink, code: PairingCode)?
    @Published var request: Ask?
    @Published var launchAtLogin = SMAppService.agent(plistName: HostModel.agent).status == .enabled

    struct Ask: Identifiable { let id = UUID(); let info: PairingRequest; let answer: (Bool) -> Void }
    nonisolated static let agent = "app.denreach.host.plist"

    let settings = HostSettings()
    private(set) var server: HostServer?
    private var backend: MacBackend!
    private var bonjour: NetService?
    private var poll: Timer?
    private var bag = Set<AnyCancellable>()

    var needsSetup: Bool { !state.screenRecording || !state.accessibility }

    func start() {
        settings.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        do {
            var support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("DenReach")
            var port = Wire.defaultPort
            #if DEBUG
            if let d = ProcessInfo.processInfo.environment["DENREACH_STATE"] { support = URL(fileURLWithPath: d) }
            if let p = ProcessInfo.processInfo.environment["DENREACH_PORT"].flatMap(Int.init) { port = p }
            #endif
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            backend = MacBackend(settings: settings, support: support)
            let s = try HostServer(identity: try HostKey.load(support), devices: DeviceStore(url: support.appendingPathComponent("devices.json")), backend: backend, port: port,
                                   name: { Host.current().localizedName ?? "Mac" }, addresses: { Self.addresses() },
                                   approve: { r in await HostModel.shared.ask(r) },
                                   changed: { s in Task { @MainActor in HostModel.shared.session = s; HostModel.shared.reload() } })
            server = s; backend.server = s
            bonjour = NetService(domain: "", type: Wire.service + ".", name: "", port: Int32(s.port))
            bonjour?.setTXTRecord(NetService.data(fromTXTRecord: ["f": Data(s.identity.fingerprint.prefix(10).base64URL.utf8)]))
            bonjour?.publish()
        } catch {
            problem = "DenReach couldn’t start listening. Another copy may be running. (\(error.localizedDescription))"
        }
        if AXIsProcessTrusted() { backend?.fitter.recover() }
        LocalUser.shared.start()
        observe()
        reload()
        #if DEBUG
        if let f = ProcessInfo.processInfo.environment["DENREACH_LINK_FILE"], let server {
            try? "\(server.pairingLink().link.url.absoluteString)".write(toFile: f, atomically: true, encoding: .utf8)
            // The interface test cuts the video connection by creating this file.
            Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                if (try? FileManager.default.removeItem(atPath: f + ".drop")) != nil { server.dropMedia() }
            }
        }
        #endif
    }

    private func observe() {
        let changed: @Sendable (Notification) -> Void = { _ in Task { @MainActor in HostModel.shared.stateChanged() } }
        for n in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            DistributedNotificationCenter.default().addObserver(forName: .init(n), object: nil, queue: .main, using: changed)
        }
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidResignActiveNotification,
                  NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.didWakeNotification] {
            ws.addObserver(forName: n, object: nil, queue: .main, using: changed)
        }
        // Permission changes have no notification.
        poll = .scheduledTimer(withTimeInterval: 2, repeats: true) { _ in MainActor.assumeIsolated { HostModel.shared.refresh() } }
        refresh()
    }
    private func stateChanged() { refresh(); let s = server; Task { await s?.stateChanged() } }
    func refresh() {
        guard let b = backend else { return }
        let n = b.state()
        if n != state { let grew = n.accessibility && !state.accessibility; state = n; if grew { b.fitter.recover() }; let s = server; Task { await s?.stateChanged() } }
        if let o = offer, o.link.expires < Date() { offer = nil }
    }
    func reload() { devices = (server?.devices.devices ?? []).sorted { $0.lastSeen > $1.lastSeen } }

    // MARK: Actions

    func newOffer() { offer = server?.pairingLink() }
    func cancelOffer() { offer = nil; server?.desk.cancel() }

    private func ask(_ r: PairingRequest) async -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DENREACH_AUTOPAIR"] == "1" { return true }
        #endif
        guard request == nil else { return false }
        return await withCheckedContinuation { k in
            var done = false
            let finish: (Bool) -> Void = { [weak self] ok in
                guard !done else { return }
                done = true; self?.request = nil; self?.offer = nil
                k.resume(returning: ok)
            }
            request = Ask(info: r, answer: finish)
            PairWindow.show()
            Task { try? await Task.sleep(for: .seconds(60)); finish(false) }
        }
    }
    func stopSession() { let s = server; Task { await s?.stopSession() } }
    func revoke(_ d: PairedDevice) { let s = server; Task { await s?.revoke(d.fingerprint); reload() } }
    func setFiles(_ on: Bool, _ d: PairedDevice) { server?.setFiles(on, for: d.fingerprint); reload() }
    func stayAwake(_ minutes: Int) { backend.setAwake(minutes: minutes); refresh() }

    func setLaunchAtLogin(_ on: Bool) {
        let a = SMAppService.agent(plistName: Self.agent)
        do { if on { try a.register() } else { try a.unregister() } }
        catch { problem = "macOS wouldn’t change that. Move DenReach to Applications, then try again." }
        launchAtLogin = a.status == .enabled
        if a.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }
    func shareFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = false; p.prompt = "Share"
        p.message = "Paired devices with file access can read everything in this folder."
        p.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK, let u = p.url, !settings.folders.contains(where: { $0.url == u }) { settings.folders.append(SharedFolder(url: u)) }
    }
    func quit() { let s = server; Task { await s?.shutdown(); NSApp.terminate(nil) } }

    enum Pane: String { case screen = "Privacy_ScreenCapture", accessibility = "Privacy_Accessibility" }
    func grant(_ p: Pane) {
        switch p {
        case .screen: CGRequestScreenCaptureAccess()
        case .accessibility: _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(p.rawValue)")!)
    }

    /// Every address another device could reach, VPN ones included, and the .local name.
    nonisolated static func addresses() -> [String] {
        var out: [String] = [], p: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&p) == 0 else { return out }
        defer { freeifaddrs(p) }
        var i = p
        while let a = i {
            defer { i = a.pointee.ifa_next }
            let f = Int32(a.pointee.ifa_flags), n = String(cString: a.pointee.ifa_name)
            guard f & IFF_UP != 0, f & IFF_LOOPBACK == 0, let sa = a.pointee.ifa_addr, [AF_INET, AF_INET6].contains(Int32(sa.pointee.sa_family)),
                  !["awdl", "llw", "bridge", "ap", "anpi"].contains(where: { n.hasPrefix($0) }) else { continue }
            var h = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &h, socklen_t(h.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let s = String(cString: h)
            if !s.hasPrefix("fe80"), !s.hasPrefix("169.254"), !out.contains(s) { out.append(s) }
        }
        let v4 = out.filter { !$0.contains(":") }, v6 = out.filter { $0.contains(":") }.prefix(3)
        let local = (SCDynamicStoreCopyLocalHostName(nil) as String?).map { ["\($0).local"] } ?? []
        return v4 + local + v6
    }
}

/// The Mac's identity lives in the login keychain.
enum HostKey {
    static func load(_ support: URL) throws -> Identity {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DENREACH_STATE"] != nil {
            let f = support.appendingPathComponent("identity")
            if let d = try? Data(contentsOf: f) { return try Identity(stored: d) }
            let g = try Identity.generate(name: "DenReach Mac"); try g.stored.write(to: f); return g.identity
        }
        #endif
        let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "DenReach", kSecAttrAccount: "identity"]
        var out: CFTypeRef?
        let s = SecItemCopyMatching(q.merging([kSecReturnData: true]) { $1 } as CFDictionary, &out)
        if s == errSecSuccess, let d = out as? Data { return try Identity(stored: d) }
        // Only a missing item means a new identity. Anything else, such as a refused prompt, must not discard the pairings.
        guard s == errSecItemNotFound else { throw WireError(.failed, "The keychain refused access (\(s)).") }
        let g = try Identity.generate(name: "DenReach Mac")
        let add = SecItemAdd(q.merging([kSecValueData: g.stored, kSecAttrLabel: "DenReach identity", kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
        guard add == errSecSuccess else { throw WireError(.failed, "The keychain couldn’t save the identity (\(add)).") }
        return g.identity
    }
}
