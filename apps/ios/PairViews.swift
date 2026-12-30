import AVFoundation
import DenReachNet
import DenReachProtocol
import Network
import SwiftUI

struct WelcomeView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer()
            Text("Your Mac, one window at a time").font(.largeTitle.bold())
            Text("Open DenReach on your Mac, choose Pair a Device, then scan the code it shows.").font(.title3).foregroundStyle(.secondary)
            Spacer()
            Button { model.pairing = .scan } label: { Text("Scan the code").frame(maxWidth: .infinity, minHeight: 32) }.buttonStyle(.borderedProminent)
            Button { model.pairing = .code } label: { Text("Enter code").frame(maxWidth: .infinity, minHeight: 32) }.buttonStyle(.bordered)
        }.controlSize(.large).padding(24)
    }
}

struct PairSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let start: AppModel.PairingStart
    @StateObject private var finder = MacFinder()
    @State private var scanned: PairingLink?
    @State private var typing = false
    @State private var code = ""
    @State private var address = ""
    @State private var working: String?
    @State private var problem: String?

    /// Decided before the first draw, so a link or a typed code never asks for the camera.
    init(start: AppModel.PairingStart) {
        self.start = start
        if case .code = start { _typing = State(initialValue: true) }
        if case .link(let l) = start { _scanned = State(initialValue: l) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let working { VStack(spacing: 14) { ProgressView(); Text(working).multilineTextAlignment(.center) }.padding().frame(maxHeight: .infinity) }
                else if let l = scanned { confirm(l) }
                else if typing { form }
                else {
                    ZStack(alignment: .bottom) {
                        Scanner { s in if let u = URL(string: s), let l = PairingLink(url: u) { scanned = l } }.ignoresSafeArea()
                        Button("Enter code instead") { typing = true }.buttonStyle(.borderedProminent).controlSize(.large).padding(24)
                    }
                }
            }
            .navigationTitle("Pair with a Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .alert("Not paired", isPresented: .init(get: { problem != nil }, set: { if !$0 { problem = nil } })) { Button("OK") {} } message: { Text(problem ?? "") }
        }
    }

    /// Opening a link from elsewhere must not pair by itself.
    private func confirm(_ l: PairingLink) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "laptopcomputer").font(.system(size: 52)).foregroundStyle(.tint)
            Text("Pair with “\(l.name)”?").font(.title2.bold())
            Text("Only continue if this code is on your own Mac’s screen right now.").foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { go { try await model.pair(addresses: l.addresses, port: l.port, token: l.token, pin: { $0 == l.fingerprint }, own: false, waiting: waiting) } } label: { Text("Pair").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
        }.padding(24).frame(maxHeight: .infinity)
    }

    private var form: some View {
        Form {
            Section("Code on the Mac") {
                TextField("XXXX-XXXX-XXXX-XXXX-XXXX-XXXX", text: $code, axis: .vertical).font(.system(.title3, design: .monospaced)).textInputAutocapitalization(.characters).autocorrectionDisabled().accessibilityIdentifier("code")
            }
            Section("Mac") {
                ForEach(finder.found) { m in Button { address = m.id } label: { HStack { Text(m.name); Spacer(); if address == m.id { Image(systemName: "checkmark") } } } }
                TextField("Address, if it isn’t listed", text: $address).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("address")
            }
            Button("Pair") {
                guard let c = PairingCode(code) else { problem = "Check the code. It has 24 letters and numbers."; return }
                go {
                    let a = try await finder.resolve(address)
                    try await model.pair(addresses: a.hosts, port: a.port, token: c.token, pin: { c.matches(fingerprint: $0) }, own: a.typed, waiting: waiting)
                }
            }.disabled(code.isEmpty || address.isEmpty)
        }.onAppear { finder.start() }
    }

    private var waiting: @Sendable () -> Void { { Task { @MainActor in working = "Now choose Allow on the Mac." } } }
    private func go(_ f: @escaping () async throws -> Void) {
        working = "Finding the Mac…"
        Task { do { try await f() } catch { problem = (error as? WireError)?.message ?? "Couldn’t reach the Mac. Check both are on the same network."; scanned = nil; typing = true }; working = nil }
    }
}

/// Macs advertising DenReach on this network.
@MainActor final class MacFinder: ObservableObject {
    struct Found: Identifiable, Hashable { let id: String; let name: String; let endpoint: NWEndpoint }
    @Published var found: [Found] = []
    private var browser: NWBrowser?
    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: Wire.service, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] rs, _ in
            let f = rs.compactMap { r -> Found? in if case .service(let n, _, _, _) = r.endpoint { return Found(id: n, name: n, endpoint: r.endpoint) }; return nil }
            Task { @MainActor in self?.found = f.sorted { $0.name < $1.name } }
        }
        b.start(queue: .main); browser = b
    }
    func resolve(_ s: String) async throws -> (hosts: [String], port: Int, typed: Bool) {
        guard let f = found.first(where: { $0.id == s }) else {
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.filter({ $0 == ":" }).count == 1, let i = t.lastIndex(of: ":"), let p = Int(t[t.index(after: i)...]) { return ([String(t[..<i])], p, true) }
            return ([t], Wire.defaultPort, true)
        }
        let c = NWConnection(to: f.endpoint, using: .tcp)
        defer { c.cancel() }
        return try await withCheckedThrowingContinuation { k in
            var done = false
            func finish(_ r: Result<(hosts: [String], port: Int, typed: Bool), Error>) { if !done { done = true; k.resume(with: r) } }
            c.stateUpdateHandler = { st in
                switch st {
                case .ready: if case .hostPort(let h, let p)? = c.currentPath?.remoteEndpoint { finish(.success(([String("\(h)".split(separator: "%")[0])], Int(p.rawValue), false))) }
                case .failed(let e): finish(.failure(e))
                default: break
                }
            }
            c.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { finish(.failure(WireError(.notFound, "That Mac didn’t answer."))) }
        }
    }
}

struct Scanner: UIViewRepresentable {
    var found: (String) -> Void
    func makeCoordinator() -> C { C(found) }
    func makeUIView(context: Context) -> Preview {
        let v = Preview(); v.backgroundColor = .black
        let s = context.coordinator.session
        AVCaptureDevice.requestAccess(for: .video) { ok in
            DispatchQueue.main.async {
                guard ok, let d = AVCaptureDevice.default(for: .video), let i = try? AVCaptureDeviceInput(device: d), s.canAddInput(i) else { return }
                s.addInput(i)
                let o = AVCaptureMetadataOutput(); s.addOutput(o)
                o.setMetadataObjectsDelegate(context.coordinator, queue: .main); o.metadataObjectTypes = [.qr]
                v.video.session = s; v.video.videoGravity = .resizeAspectFill
                DispatchQueue.global().async { s.startRunning() }
            }
        }
        return v
    }
    func updateUIView(_ v: Preview, context: Context) {}
    static func dismantleUIView(_ v: Preview, coordinator: C) { let s = coordinator.session; DispatchQueue.global().async { s.stopRunning() } }
    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var video: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
    final class C: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession(), found: (String) -> Void
        init(_ f: @escaping (String) -> Void) { found = f }
        func metadataOutput(_ o: AVCaptureMetadataOutput, didOutput m: [AVMetadataObject], from c: AVCaptureConnection) {
            if let s = (m.first as? AVMetadataMachineReadableCodeObject)?.stringValue { found(s) }
        }
    }
}
