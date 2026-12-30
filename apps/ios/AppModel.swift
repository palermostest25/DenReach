import DenReachNet
import DenReachProtocol
import Network
import SwiftUI

@MainActor final class AppModel: ObservableObject {
    enum Status: Equatable {
        case locked, connecting, ready
        case macLocked, loggedOut, unreachable(String), refused(String), busy(String)
        var text: String {
            switch self {
            case .locked: "Locked"
            case .connecting: "Connecting…"
            case .ready: "Ready"
            case .macLocked: "The Mac is locked"
            case .loggedOut: "Nobody is signed in"
            case .unreachable: "Can’t reach the Mac"
            case .refused: "Not allowed"
            case .busy(let who): who
            }
        }
    }
    enum PairingStart: Identifiable { case scan, code, link(PairingLink); var id: String { switch self { case .scan: "s"; case .code: "c"; case .link(let l): l.token.hex } } }

    @Published var hosts = Vault.hosts { didSet { Vault.hosts = hosts } }
    @Published var status = Status.locked
    @Published var catalog: Catalog?
    @Published var hostState: HostState?
    @Published var icons: [String: UIImage] = [:]
    @Published var session: SessionModel?
    @Published var pairing: PairingStart?
    @Published var notice: String?
    @Published var roundTrip: TimeInterval?
    @AppStorage("host") private var currentID = ""
    @AppStorage("pins") private var pinData = Data()
    @AppStorage("lastApp") var lastApp = ""
    @AppStorage("lastAppName") var lastAppName = ""

    private(set) var link: HostLink?
    private(set) var identity: Identity?
    private var connectTask: Task<Void, Never>?
    /// What was open when the app went to the background.
    private var resumeTarget: (app: String, window: WindowInfo?)?
    private var wasSuspended = true
    /// Text being composed, so losing the connection doesn't lose it. Only ever in memory, and never sent by itself.
    struct Draft { var app: String, text: String, open: Bool }
    var draft: Draft?
    private var linkNumber = 0, issued = 0

    var host: PairedHost? { hosts.first { $0.id.base64URL == currentID } ?? hosts.first }
    var capabilities: [String] { link?.welcome.capabilities ?? [] }
    static var deviceName: String { UIDevice.current.name }

    // MARK: Connection

    func select(_ h: PairedHost) { currentID = h.id.base64URL; disconnect(); connect() }

    func resume() { if wasSuspended, !hosts.isEmpty { wasSuspended = false; connect() } }

    /// In the background nothing stays connected, and the key needs unlocking again.
    func suspend() {
        wasSuspended = true
        if let s = session { resumeTarget = (s.app, s.window) }
        disconnect()
        identity = nil; catalog = nil; status = .locked
    }
    func disconnect() {
        connectTask?.cancel(); connectTask = nil
        session?.end(); session = nil
        link?.close(); link = nil; roundTrip = nil
    }

    func unlocked() async throws -> Identity {
        if let identity { return identity }
        let i = try await Vault.unlock(); identity = i; return i
    }

    func hello(_ role: Role, takeover: Bool = false) -> Hello {
        Hello(role: role, device: Self.deviceName, platform: UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios", session: role == .media ? link?.welcome.session : nil, takeover: takeover ? true : nil)
    }

    /// `tries` is more than one after a connection is lost, when the way back may take a moment to appear.
    func connect(takeover: Bool = false, tries: Int = 1) {
        guard let host else { return }
        connectTask?.cancel()
        link?.close(); link = nil
        status = .connecting
        issued += 1; let n = issued
        connectTask = Task {
            do {
                let id = try await unlocked()
                let l = try await HostLink.open(identity: id, addresses: host.allAddresses, port: host.port, hello: hello(.control, takeover: takeover), pin: { $0 == host.fingerprint },
                                                onMessage: { [weak self] m in Task { @MainActor in self?.received(m) } },
                                                onClose: { [weak self] e in Task { @MainActor in self?.closed(e, n) } })
                if Task.isCancelled { l.close(); return }
                adopt(l, n)
                if let i = hosts.firstIndex(where: { $0.id == host.id }) { hosts[i].name = l.welcome.host; hosts[i].addresses = l.welcome.addresses }
                await refresh()
                if let t = resumeTarget, status == .ready {
                    resumeTarget = nil
                    if let w = catalog?.windows.first(where: { $0.id == t.window?.id && $0.app == t.app }) { open(w) } else if !t.app.isEmpty { open(app: t.app) }
                }
            } catch is CancellationError {} catch {
                if Task.isCancelled { return }
                switch (error as? WireError)?.code {
                case .busy: status = .busy((error as! WireError).message)
                case .unpaired, .revoked, .notAllowed, .permission, .version, .rateLimited: status = .refused((error as! WireError).message)
                default:
                    if (error as NSError).domain == "com.apple.LocalAuthentication" { status = .locked }
                    else if tries > 1 {
                        try? await Task.sleep(for: .seconds(2))
                        if !Task.isCancelled { connect(tries: tries - 1) }
                    } else { status = .unreachable("The Mac may be asleep, off, or on a network this phone can’t reach.") }
                }
            }
        }
    }

    private func adopt(_ l: HostLink, _ n: Int) {
        link = l; linkNumber = n; hostState = l.welcome.state; applyDesktop()
    }
    private func applyDesktop() {
        switch hostState?.desktop {
        case .locked: status = .macLocked
        case .loggedOut: status = .loggedOut
        default: status = .ready
        }
        if status != .ready { catalog = nil; if session != nil { session?.end(); session = nil } }
    }

    /// An old connection can report its end late. That mustn’t take down the one that replaced it.
    private func closed(_ e: WireError?, _ n: Int) {
        guard link != nil, n == linkNumber else { return }
        link = nil; catalog = nil
        if let s = session { resumeTarget = (s.app, s.window); s.end(); session = nil }
        if let e { resumeTarget = nil; status = e.code == .busy ? .busy(e.message) : .refused(e.message); return }
        // For a change of network, or a Mac too busy to answer for a moment. Nothing typed is ever sent again.
        connect(tries: 4)
    }

    private func received(_ m: Message) {
        switch m.type {
        case T.state:
            guard let s = try? m.decode(HostState.self) else { return }
            let was = hostState?.desktop
            hostState = s; applyDesktop()
            if s.desktop == .ready, was == .locked || was == .loggedOut { Task { await refresh() } }
        default: session?.received(m)
        }
    }

    func refresh() async {
        guard let link, status == .ready else { return }
        do {
            let c: Catalog = try await link.request(T.catalog, Empty())
            catalog = c; roundTrip = link.roundTrip
            for a in c.apps where icons[a.id] == nil {
                if let i = try? await link.request(T.icon, AppRef(app: a.id), as: Icon.self), let u = UIImage(data: i.png) { icons[a.id] = u }
            }
        } catch { if self.link != nil { report(error) } }
    }

    func report(_ e: Error) { if !(e is CancellationError) { notice = (e as? WireError)?.message ?? e.localizedDescription } }

    // MARK: Opening things

    func open(app: String) {
        guard let link else { return }
        Task {
            do {
                let r: WindowRef = try await link.request(T.openApp, AppRef(app: app))
                let c: Catalog = try await link.request(T.catalog, Empty())
                catalog = c
                if let w = c.windows.first(where: { $0.id == r.window }) ?? c.windows.first(where: { $0.app == app && !$0.minimised }) { open(w) }
                else if let d = c.displays.first { notice = "\(name(app)) has no window open, so here is the desktop."; open(display: d) }
            } catch { report(error) }
        }
    }
    func open(_ w: WindowInfo) { lastApp = w.app; lastAppName = name(w.app); start(Target(.window, w.id), app: w.app, window: w) }
    func open(display d: DisplayInfo) { start(Target(.display, d.id), app: "", window: nil) }
    private func start(_ t: Target, app: String, window: WindowInfo?) {
        guard let link else { return }
        if let s = session { s.show(t, app: app, window: window) } else { session = SessionModel(app: self, link: link); session?.show(t, app: app, window: window) }
    }
    func leaveSession() { session?.end(); session = nil; Task { await refresh() } }
    func name(_ app: String) -> String { catalog?.apps.first { $0.id == app }?.name ?? app }

    // MARK: Pins

    /// Nil until the person changes something, so suggestions can appear on their own.
    private var savedPins: [String]? { try? JSONDecoder().decode([String].self, from: pinData) }
    private static let suggested = ["t3", "com.apple.Terminal", "com.apple.finder", "com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser", "org.mozilla.firefox"]
    var pins: [String] {
        get {
            if let savedPins { return savedPins }
            guard let apps = catalog?.apps else { return [] }
            return Self.suggested.compactMap { s in s == "t3" ? apps.first { $0.name.hasPrefix("T3 Code") }?.id : apps.first { $0.id == s }?.id }
        }
        set { pinData = (try? JSONEncoder().encode(newValue)) ?? Data(); objectWillChange.send() }
    }
    func togglePin(_ id: String) { var p = pins; if let i = p.firstIndex(of: id) { p.remove(at: i) } else { p.append(id) }; pins = p }

    // MARK: Pairing

    func openedLink(_ u: URL) {
        guard let l = PairingLink(url: u) else { notice = "That isn’t a DenReach pairing code."; return }
        pairing = .link(l)
    }
    func pair(addresses: [String], port: Int, token: Data, pin: @escaping @Sendable (Data) -> Bool, own: Bool, waiting: @escaping @Sendable () -> Void) async throws {
        let id = try await unlocked()
        issued += 1; let n = issued
        var h = hello(.control); h.pairing = token.base64URL
        let l = try await HostLink.open(identity: id, addresses: addresses, port: port, hello: h, pin: pin, onWaiting: waiting,
                                        onMessage: { [weak self] m in Task { @MainActor in self?.received(m) } },
                                        onClose: { [weak self] e in Task { @MainActor in self?.closed(e, n) } })
        let p = PairedHost(name: l.welcome.host, fingerprint: l.connection.peerFingerprint, addresses: l.welcome.addresses, port: port, ownAddresses: own ? addresses : [])
        disconnect()
        hosts.removeAll { $0.id == p.id }; hosts.append(p)
        currentID = p.id.base64URL; wasSuspended = false
        adopt(l, n)
        pairing = nil
        await refresh()
    }
    func forget(_ h: PairedHost) { if h.id == host?.id { disconnect() }; hosts.removeAll { $0.id == h.id }; if !hosts.isEmpty { connect() } }
}
