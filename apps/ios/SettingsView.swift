import DenReachNet
import DenReachProtocol
import Network
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("transport") private var transport = "auto"
    @AppStorage("kbps") private var kbps = 0
    @AppStorage("holdDelay") private var hold = 0.45
    @State private var address = ""
    var body: some View {
        NavigationStack {
            Form {
                if let h = model.host {
                    Section(h.name) {
                        NavigationLink("Test away access") { AwayTestView(embedded: true) }
                        ForEach(h.ownAddresses, id: \.self) { a in Text(a) }.onDelete { i in edit(h) { $0.ownAddresses.remove(atOffsets: i) } }
                        HStack { TextField("Add a VPN name or address", text: $address).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL); Button("Add") { let a = address.trimmingCharacters(in: .whitespaces); edit(h) { $0.ownAddresses.append(a) }; address = "" }.disabled(address.trimmingCharacters(in: .whitespaces).isEmpty) }
                        if let s = model.hostState {
                            if let u = s.awakeUntil { LabeledContent("Awake until") { Text(Date(timeIntervalSince1970: u), style: .time) }; Button("Let it sleep") { awake(0) } }
                            else { Menu("Keep the Mac awake") { ForEach([1, 4, 8, 12], id: \.self) { h in Button(h == 1 ? "1 hour" : "\(h) hours") { awake(h * 60) } } }.disabled(!s.onPower); if !s.onPower { Text("The Mac is on battery, so it can sleep.").font(.footnote).foregroundStyle(.secondary) } }
                        }
                    }
                }
                Section("Macs") {
                    ForEach(model.hosts) { h in Text(h.name) }.onDelete { i in i.map { model.hosts[$0] }.forEach(model.forget) }
                    Button("Pair another Mac") { dismiss(); model.pairing = .scan }
                }
                Section { VStack(alignment: .leading) { Text("Hold to drag after \(hold, format: .number.precision(.fractionLength(2))) seconds"); Slider(value: $hold, in: 0.2...1, step: 0.05) } } header: { Text("Touch") }
                Section {
                    Picker("Video", selection: $transport) { Text("Automatic").tag("auto"); Text("Direct").tag("direct") }
                    Picker("Most data to use", selection: $kbps) { Text("Automatic").tag(0); Text("5 Mbps").tag(5000); Text("2 Mbps").tag(2000) }
                } header: { Text("Connection") } footer: { Text("Direct sends video through the same encrypted connection as everything else. Try it if a VPN shows no picture.") }
                Section("Files") { Button("Delete copies on this device") { FilesModel.clear() } }
                Section("Diagnostics") {
                    LabeledContent("Address in use", value: model.link?.connection.remoteAddress ?? "None")
                    LabeledContent("Round trip", value: (model.link?.roundTrip).map { "\(Int($0 * 1000)) ms" } ?? "None")
                    if let s = model.hostState { LabeledContent("Screen Recording", value: s.screenRecording ? "On" : "Off on the Mac"); LabeledContent("Accessibility", value: s.accessibility ? "On" : "Off on the Mac") }
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                }
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
    private func edit(_ h: PairedHost, _ f: (inout PairedHost) -> Void) { if let i = model.hosts.firstIndex(where: { $0.id == h.id }) { f(&model.hosts[i]) } }
    private func awake(_ m: Int) { Task { do { let _: Empty? = try await model.link?.request(T.awake, AwakeRequest(minutes: m)) } catch { model.report(error) } } }
}

/// Checks the real thing: cellular only, a fresh connection, and video over the same route.
struct AwayTestView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var embedded = false
    @State private var path: NWPath?
    @State private var steps: [(name: String, ok: Bool, detail: String)] = []
    @State private var running = false
    private let monitor = NWPathMonitor()
    private var cellular: Bool { path.map { $0.status == .satisfied && !$0.usesInterfaceType(.wifi) && $0.availableInterfaces.contains { $0.type == .cellular } } ?? false }
    private var vpn: Bool { path?.availableInterfaces.contains { $0.type == .other && $0.name.hasPrefix("utun") || $0.name.hasPrefix("ipsec") } ?? false }

    var body: some View {
        let form = Form {
            Section("Before you leave") {
                Label("Turn off Wi-Fi in Settings, not Control Centre", systemImage: cellular ? "checkmark.circle.fill" : "1.circle")
                Label("Turn on your VPN: WireGuard, UniFi Teleport or Tailscale", systemImage: vpn ? "checkmark.circle.fill" : "2.circle")
                Text("Leave the Mac plugged in, lid open and signed in. DenReach can’t wake a sleeping Mac. If it’s locked you need “Unlock through Screen Sharing” turned on there first.").font(.callout).foregroundStyle(.secondary)
            }
            Section {
                Button(running ? "Testing…" : cellular ? "Test now" : "Test anyway") { Task { await run() } }.disabled(running)
                ForEach(steps.indices, id: \.self) { i in
                    Label { VStack(alignment: .leading) { Text(steps[i].name); Text(steps[i].detail).font(.callout).foregroundStyle(.secondary) } } icon: { Image(systemName: steps[i].ok ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(steps[i].ok ? .green : .red) }
                }
            }
        }
        .navigationTitle("Away access").navigationBarTitleDisplayMode(.inline)
        .onAppear { monitor.pathUpdateHandler = { p in Task { @MainActor in path = p } }; monitor.start(queue: .main) }
        .onDisappear { monitor.cancel() }
        if embedded { form } else { NavigationStack { form.toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } } } }
    }

    private func run() async {
        guard let h = model.host else { return }
        running = true; steps = []; defer { running = false }
        model.disconnect()
        let began = Date()
        do {
            let l = try await HostLink.open(identity: model.unlocked(), addresses: h.allAddresses, port: h.port, hello: model.hello(.control), pin: { $0 == h.fingerprint })
            defer { l.close() }
            steps.append(("Reached \(h.name)", true, "\(l.connection.remoteAddress) in \(ms(began))"))
            guard l.welcome.state.desktop == .ready || l.welcome.state.desktop == .displayAsleep else { steps.append(("See the screen", false, "The Mac is locked, so there was no picture to test. Unlock it and test again.")); return finish() }
            let c: Catalog = try await l.request(T.catalog, Empty())
            guard let d = c.displays.first else { steps.append(("See the screen", false, "The Mac has no display awake.")); return finish() }
            for t in [StreamRequest.Transport.webrtc, .direct] {
                let ok = try await video(t, l, h, d)
                steps.append((t == .webrtc ? "Low-delay video" : "Direct video", ok != nil, ok ?? (t == .webrtc ? "Blocked on this route. DenReach will use direct video." : "No picture arrived.")))
            }
        } catch {
            let e = error as? WireError
            steps.append(("Reached \(h.name)", false, e.flatMap { [.failed, .notFound].contains($0.code) ? nil : $0.message } ?? (vpn ? "The VPN is on, but the Mac didn’t answer. Check that the VPN routes to the Mac’s network, or add its VPN address in Settings." : "No VPN is on. Your home network can’t be reached from outside without one.")))
        }
        finish()
    }
    private func finish() { steps.append((cellular ? "Tested on mobile data" : "Tested on Wi-Fi", cellular, cellular ? "This is what you’ll have when you’re away." : "This doesn’t prove it works away. Turn off Wi-Fi and test again.")); model.connect() }
    private func ms(_ d: Date) -> String { "\(Int(Date().timeIntervalSince(d) * 1000)) ms" }

    /// Waits for a decoded picture. A working connection alone proves little.
    private func video(_ t: StreamRequest.Transport, _ l: HostLink, _ h: PairedHost, _ d: DisplayInfo) async throws -> String? {
        let p = VideoPlayer(), began = Date()
        var first: TimeInterval?
        p.onFrame = { _ in if first == nil { first = Date().timeIntervalSince(began) } }
        p.onSignal = { l.send(T.rtc, $0) }
        var media: HostLink?
        if t == .direct {
            var hello = model.hello(.media); hello.session = l.welcome.session
            media = try await HostLink.open(identity: model.unlocked(), addresses: [l.connection.remoteAddress], port: h.port, hello: hello, pin: { $0 == h.fingerprint }, onFrame: { if $0.kind == .video { p.direct($0.data) } })
        }
        let relay = Relay.shared
        relay.player = p
        l.setMessageHandler { m in if m.type == T.rtc, let s = try? m.decode(RTCSignal.self) { Task { @MainActor in relay.take(s) } } }
        let g: StreamGeometry = try await l.request(T.streamStart, StreamRequest(target: Target(.display, d.id), transport: t, kbps: 5000), timeout: 20)
        p.start(t, stream: g.stream); relay.ready()
        for _ in 0..<60 where first == nil { try await Task.sleep(for: .milliseconds(100)) }
        relay.player = nil; p.stop(); media?.close()
        let _: Empty = try await l.request(T.streamStop, Empty())
        return first.map { "First picture in \(Int($0 * 1000)) ms" }
    }
    /// Holds signals that arrive before the player is ready.
    @MainActor private final class Relay {
        static let shared = Relay()
        var player: VideoPlayer? { didSet { held = []; open = false } }
        private var held: [RTCSignal] = [], open = false
        func take(_ s: RTCSignal) { if open { player?.signal(s) } else { held.append(s) } }
        func ready() { open = true; held.forEach { player?.signal($0) }; held = [] }
    }
}
