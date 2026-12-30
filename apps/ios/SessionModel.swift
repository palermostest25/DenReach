import DenReachNet
import DenReachProtocol
import SwiftUI

/// One live view of the Mac. Owns the stream, where the phone is looking, and input to it.
@MainActor final class SessionModel: ObservableObject {
    unowned let model: AppModel
    private let link: HostLink
    private var media: HostLink?

    @Published private(set) var geometry: StreamGeometry?
    @Published private(set) var viewport: Viewport?
    @Published private(set) var app = ""
    @Published private(set) var window: WindowInfo?
    @Published private(set) var focus: Focus?
    @Published var dialog: Dialog?
    @Published private(set) var live = false
    /// Why there is no picture. The window offers to try again.
    @Published private(set) var problem: String?
    @Published private(set) var following = true
    @Published private(set) var toast: String?
    @Published private(set) var panning = false
    @Published private(set) var fitted = false
    @Published var trackpad = UserDefaults.standard.bool(forKey: "trackpad") { didSet { UserDefaults.standard.set(trackpad, forKey: "trackpad") } }
    @Published var sound = false
    @Published private(set) var transport = StreamRequest.Transport.direct
    /// Shown in Settings and by the away test.
    @Published private(set) var firstFrame: TimeInterval?

    let player = VideoPlayer()
    private let audio = AudioPlayer()
    private var view = Size(390, 600)
    private var seq = 0
    private var began = Date()
    private var fallback: Task<Void, Never>?, starting: Task<Void, Never>?, toastTask: Task<Void, Never>?, panTask: Task<Void, Never>?
    private var early: [RTCSignal] = []
    private var wanted: Target?
    private var mediaNumber = 0, ended = false
    /// Where to go back to from Desktop.
    private(set) var previous: (app: String, window: WindowInfo, scale: Double)?
    private var restoreScale: Double?, beforeOverview: Double?
    /// The pointer in trackpad mode, in Mac points.
    private(set) var cursor = Point(0, 0)
    /// Set once WebRTC has failed on this connection, so switching apps doesn't wait for it again.
    private var directOnly: Bool

    init(app m: AppModel, link: HostLink) {
        model = m; self.link = link
        directOnly = UserDefaults.standard.string(forKey: "transport") == "direct" || !link.welcome.capabilities.contains(Capability.webrtc)
        player.onFrame = { [weak self] size in self?.frameArrived(size) }
        player.onSignal = { [weak self] s in self?.link.send(T.rtc, s) }
        player.onStuck = { [weak self] in self?.link.send(T.streamRefresh, Empty()) }
        player.onLost = { [weak self] in self?.directOnly = true; self?.reopen() }
    }

    var isDesktop: Bool { geometry?.target.kind == .display }
    var isTerminal: Bool { ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty"].contains(app) }
    var title: String { isDesktop ? "Desktop" : window?.title.isEmpty == false ? window!.title : model.name(app) }

    // MARK: Stream

    func show(_ t: Target, app: String, window: WindowInfo?) {
        if t.kind == .display, !isDesktop, let w = self.window, let v = viewport { previous = (self.app, w, v.scale) }
        self.app = app; self.window = window; dialog = nil; focus = nil; fitted = false
        begin(t, direct: directOnly)
    }
    func backToWindow() {
        guard let p = previous else { return }
        restoreScale = p.scale; previous = nil
        show(Target(.window, p.window.id), app: p.app, window: p.window)
    }

    private func begin(_ t: Target, direct: Bool) {
        starting?.cancel(); fallback?.cancel(); player.stop(); audio.stop()
        live = false; problem = nil; wanted = t; geometry = nil; viewport = nil; following = true; early = []; began = Date(); beforeOverview = nil
        transport = direct ? .direct : .webrtc
        starting = Task {
            do {
                if direct || sound { try await openMedia() } else { media?.close(); media = nil }
                let cell = UserDefaults.standard.integer(forKey: "kbps")
                let r = StreamRequest(target: t, transport: transport, kbps: cell > 0 ? cell : 20_000, audio: sound ? true : nil)
                let g: StreamGeometry = try await link.request(T.streamStart, r, timeout: 20)
                if Task.isCancelled { return }
                player.start(transport, stream: g.stream)
                apply(g)
                early.filter { $0.stream == g.stream }.forEach(player.signal); early = []
                if direct {
                    fallback = Task {
                        try? await Task.sleep(for: .seconds(15))
                        if !Task.isCancelled, !live { problem = "No picture arrived from the Mac." }
                    }
                } else {
                    fallback = Task {
                        try? await Task.sleep(for: .seconds(4))
                        // A tunnel that carries this connection carries the direct stream too.
                        if !Task.isCancelled, !live { directOnly = true; begin(t, direct: true) }
                    }
                }
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                if (error as? WireError)?.code == .notFound { model.report(error); model.leaveSession() }
                else { problem = (error as? WireError)?.message ?? error.localizedDescription }
            }
        }
    }

    /// Video stopped while the rest still works. Opens the same thing again at the same size.
    private func reopen() { restoreScale = viewport?.scale; retry() }
    private func mediaClosed(_ n: Int) {
        guard n == mediaNumber, media != nil else { return }
        media = nil
        Task {
            // If the Mac itself has gone, this session ends in the meantime.
            try? await Task.sleep(for: .milliseconds(500))
            if n == mediaNumber, media == nil, !ended { reopen() }
        }
    }
    func retry() { if let t = wanted { begin(t, direct: directOnly) } }

    private func openMedia() async throws {
        if media?.connection.channel.isActive == true { return }
        guard let h = model.host else { return }
        mediaNumber += 1
        let p = player, a = audio, n = mediaNumber
        media = try await HostLink.open(identity: model.unlocked(), addresses: [link.connection.remoteAddress] + h.allAddresses, port: h.port, hello: model.hello(.media), pin: { $0 == h.fingerprint },
                                        onFrame: { f in if f.kind == .video { p.direct(f.data) } else if f.kind == .audio { a.play(f.data) } },
                                        onClose: { [weak self] _ in Task { @MainActor in self?.mediaClosed(n) } })
    }

    func end() {
        ended = true
        starting?.cancel(); fallback?.cancel()
        player.stop(); audio.stop()
        media?.close(); media = nil
        link.send(T.streamStop, Empty())
    }

    func received(_ m: Message) {
        switch m.type {
        case T.geometry: if let g = try? m.decode(StreamGeometry.self), g.stream == geometry?.stream { apply(g) }
        case T.focus:
            guard let f = try? m.decode(Focus.self), geometry == nil || f.stream == geometry?.stream else { return }
            let first = focus?.rect == nil
            focus = f
            if following, let r = f.rect, var v = viewport { if first, Date().timeIntervalSince(began) < 2 { v.center(on: r) } else { v.follow(r) }; withAnimation(motion) { viewport = v } }
        case T.dialog: dialog = (try? m.decode(DialogChanged.self))?.dialog
        case T.rtc: if let s = try? m.decode(RTCSignal.self) { if geometry == nil { early.append(s) } else if s.stream == geometry?.stream { player.signal(s) } }
        case T.inputRejected: if let r = try? m.decode(InputRejected.self) { say(r.reason.message) }
        case T.streamStop:
            let why = (try? m.decode(WireError.self))?.message
            model.leaveSession(); model.notice = why
        default: break
        }
    }
    private var motion: Animation? { UIAccessibility.isReduceMotionEnabled ? nil : .easeOut(duration: 0.18) }

    private func apply(_ g: StreamGeometry) {
        geometry = g
        if var v = viewport { v.resize(content: g.frame.size); if following, let r = focus?.rect { v.follow(r) }; viewport = v }
        else {
            viewport = Viewport(content: g.frame.size, view: view, preferredScale: restoreScale ?? savedScale, focus: focus?.rect)
            restoreScale = nil
            cursor = Point(g.frame.w / 2, g.frame.h / 2)
        }
        player.geometry = g
    }
    private func frameArrived(_ s: Size) {
        if !live { live = true; firstFrame = Date().timeIntervalSince(began); fallback?.cancel() }
    }

    // MARK: Looking

    private var scaleKey: String { "scale." + (isDesktop ? "desktop" : app) }
    private var savedScale: Double? { let s = UserDefaults.standard.double(forKey: scaleKey); return s > 0 ? s : nil }
    func resized(_ s: CGSize) {
        guard s.width > 0, s.height > 0 else { return }
        view = Size(s.width, s.height)
        viewport?.resize(view: view, keep: following ? focus?.rect : nil)
    }
    func pan(_ d: CGPoint) {
        guard var v = viewport else { return }
        v.pan(byView: Point(d.x, d.y))
        if v != viewport { viewport = v; following = false; showMap() }
    }
    var canPan: Bool { viewport.map { $0.visible.w < $0.content.w - 1 || $0.visible.h < $0.content.h - 1 } ?? false }
    func zoom(_ f: Double, at p: CGPoint, done: Bool) {
        viewport?.zoom(by: f, around: Point(p.x, p.y)); beforeOverview = nil; showMap()
        if done, let v = viewport { UserDefaults.standard.set(v.scale, forKey: scaleKey) }
    }
    func step(_ f: Double) { zoom(f, at: CGPoint(x: view.w / 2, y: view.h / 2), done: true) }
    func toggleOverview() {
        guard var v = viewport else { return }
        let mid = Point(view.w / 2, view.h / 2)
        if let s = beforeOverview { v.zoom(by: s / v.scale, around: mid); if let r = focus?.rect { v.center(on: r) }; beforeOverview = nil }
        else { let s = v.scale; v.zoom(by: v.fitScale / v.scale, around: mid); beforeOverview = s }
        withAnimation(motion) { viewport = v }
    }
    var inOverview: Bool { beforeOverview != nil }
    // MARK: Precision tap. Touching zooms in, a mark above the finger shows the spot, lifting clicks it and zooms back.

    @Published private(set) var precise = false
    @Published private(set) var mark: CGPoint?
    private var beforeLens: Viewport?
    func togglePrecise() { precise.toggle(); if precise { say("Touch, slide to aim, lift to click") } }
    func lens(_ p: CGPoint, began: Bool, ended: Bool, cancelled: Bool = false) {
        guard live else { return }
        if began, var v = viewport { beforeLens = v; v.zoom(by: 2.5, around: Point(p.x, max(p.y - 56, 0))); following = false; viewport = v }
        mark = CGPoint(x: p.x, y: max(p.y - 56, 0))
        guard ended || cancelled else { return }
        if ended, let c = content(mark!) { cursor = c; send(.click, at: c, button: .left, count: 1) }
        if let b = beforeLens { withAnimation(motion) { viewport = b } }
        beforeLens = nil; mark = nil; precise = false; following = true
    }
    func returnToFocus() {
        following = true
        if let r = focus?.rect, var v = viewport { v.center(on: r); withAnimation(motion) { viewport = v } }
    }
    func look(at p: Point) { if var v = viewport { v.center(on: Rect(p.x, p.y, 0, 0)); viewport = v; following = false; showMap() } }
    private func showMap() {
        panning = true
        panTask?.cancel(); panTask = Task { try? await Task.sleep(for: .seconds(2)); if !Task.isCancelled { panning = false } }
    }
    func say(_ s: String) {
        toast = s; UIAccessibility.post(notification: .announcement, argument: s)
        toastTask?.cancel(); toastTask = Task { try? await Task.sleep(for: .seconds(2.5)); if !Task.isCancelled { toast = nil } }
    }

    // MARK: Input

    private func send(_ k: Input.Kind, at p: Point? = nil, button: Input.Button? = nil, count: Int? = nil, delta: Point? = nil, key: String? = nil, mods: [Modifier]? = nil) {
        // Nothing is sent before a picture of the current geometry is on screen.
        guard live, let g = geometry else { return }
        seq += 1
        link.send(T.input, Input(seq: seq, stream: g.stream, revision: g.revision, kind: k, at: p, button: button, count: count, delta: delta, key: key, mods: mods))
    }
    func content(_ p: CGPoint) -> Point? { viewport?.toContent(Point(p.x, p.y)) }
    func click(_ p: CGPoint, button: Input.Button = .left, count: Int = 1, mods: [Modifier] = []) {
        guard let c = trackpad ? cursor : content(p) else { return }
        cursor = c
        send(.click, at: c, button: button, count: count, mods: mods)
    }
    func drag(_ k: Input.Kind, _ p: CGPoint) {
        guard let v = viewport else { return }
        if trackpad { send(k, at: cursor, button: .left); return }
        // Sliding past the edge while dragging holds at the edge.
        let c = Point(min(max(v.origin.x + p.x / v.scale, 0), v.content.w - 1), min(max(v.origin.y + p.y / v.scale, 0), v.content.h - 1))
        cursor = c
        send(k, at: c, button: .left)
    }
    private var lastMove = Date.distantPast
    func hover(_ p: CGPoint) { if let c = content(p), Date().timeIntervalSince(lastMove) > 1 / 60 { lastMove = Date(); cursor = c; send(.move, at: c) } }
    func moveCursor(_ d: CGPoint) {
        guard let v = viewport else { return }
        let speed = 1 + min(hypot(d.x, d.y) / 12, 2)
        cursor = Point(min(max(cursor.x + d.x * speed / v.scale, 0), v.content.w - 1), min(max(cursor.y + d.y * speed / v.scale, 0), v.content.h - 1))
        var n = v; n.follow(Rect(cursor.x, cursor.y, 1, 1), deadZone: 0.1); viewport = n; following = false
        if Date().timeIntervalSince(lastMove) > 1 / 60 { lastMove = Date(); send(.move, at: cursor) }
    }
    private var scrollRest = CGPoint.zero
    func scroll(_ d: CGPoint, at p: CGPoint) {
        guard let v = viewport, let c = trackpad ? cursor : content(p) else { return }
        scrollRest.x += d.x / v.scale; scrollRest.y += d.y / v.scale
        guard abs(scrollRest.x) >= 1 || abs(scrollRest.y) >= 1, Date().timeIntervalSince(lastMove) > 1 / 60 else { return }
        lastMove = Date()
        send(.scroll, at: c, delta: Point(scrollRest.x.rounded(), scrollRest.y.rounded())); scrollRest = .zero
    }
    func key(_ k: String, _ mods: [Modifier] = []) { followTyping(); send(.key, key: k, mods: mods) }
    /// Live typing. The composer uses `insert`.
    func type(_ s: String) {
        guard live, let g = geometry else { return }
        followTyping()
        // Not from a task: letters sent from separate tasks can overtake each other.
        link.post(T.insert, InsertText(stream: g.stream, revision: g.revision, text: s)) { [weak self] r in
            guard case .failure(let e) = r else { return }
            Task { @MainActor in self?.say((e as? WireError)?.message ?? "Not sent") }
        }
    }
    func insert(_ s: String) async throws {
        guard live, let g = geometry else { throw WireError(.stale, "The window isn’t showing yet.") }
        followTyping()
        let _: Empty = try await link.request(T.insert, InsertText(stream: g.stream, revision: g.revision, text: s), timeout: 30)
    }
    private func followTyping() { if !following { returnToFocus() } }

    // MARK: Everything else

    func read(_ s: ReadRequest.Source) async throws -> ReadResult {
        guard let g = geometry, let v = viewport else { throw WireError(.stale, "The window isn’t showing yet.") }
        let r = v.visible, x = max(r.x, 0), y = max(r.y, 0)
        let region = Rect(x, y, min(r.x + r.w, g.frame.w) - x, min(r.y + r.h, g.frame.h) - y)
        return try await link.request(T.read, ReadRequest(stream: g.stream, source: s, region: s == .ocr ? region : nil), timeout: 20)
    }
    func press(_ d: Dialog, _ b: Dialog.Button) {
        dialog = nil
        Task { do { let _: Empty = try await link.request(T.dialogPress, DialogPress(dialog: d.id, button: b.id)) } catch { say((error as? WireError)?.message ?? "Not pressed") } }
    }
    func window(_ w: WindowInfo, _ a: WindowAction.Action) {
        Task {
            do { let _: Empty = try await link.request(T.windowAction, WindowAction(window: w.id, action: a)) } catch { model.report(error) }
            try? await Task.sleep(for: .milliseconds(400)); await model.refresh()
        }
    }
    func toggleFit() {
        guard let g = geometry, let v = viewport else { return }
        let size = fitted ? nil : Size((view.w / (savedScale ?? Viewport.readableScale)).rounded(), v.content.h)
        Task {
            do { let _: Empty = try await link.request(T.fit, FitRequest(stream: g.stream, size: size)); fitted.toggle() } catch { model.report(error) }
        }
    }
    func getClipboard() async throws {
        let c: ClipboardContent = try await link.request(T.clipboardGet, Empty(), timeout: 60)
        if let t = c.text { UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: t]], options: [.localOnly: true]); say("Copied from the Mac") }
        else if let d = c.png, let i = UIImage(data: d) { UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: i]], options: [.localOnly: true]); say("Picture copied from the Mac") }
        else { say("The Mac’s clipboard is empty") }
    }
    func sendClipboard() async throws {
        let p = UIPasteboard.general
        let c: ClipboardContent
        if let t = p.string { c = .init(text: t) } else if let d = p.image?.pngData() { c = .init(png: d) } else { say("Nothing to send"); return }
        guard (c.png?.count ?? 0) < 12 << 20 else { throw WireError(.tooLarge, "That picture is too big to send.") }
        let _: Empty = try await link.request(T.clipboardSet, c, timeout: 60); say("Sent to the Mac’s clipboard")
    }
    func toggleSound() { sound.toggle(); if let t = geometry?.target { restoreScale = viewport?.scale; begin(t, direct: transport == .direct) } }
}
