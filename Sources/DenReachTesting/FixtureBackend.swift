import DenReachHostCore
import DenReachNet
import DenReachProtocol
import Foundation

/// A pretend Mac for tests and for trying clients without one. Never part of an app.
public final class FixtureBackend: HostBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _log: [String] = []
    private var _state = HostState(desktop: .ready, screenRecording: true, accessibility: true, onPower: true)
    private var clip = ClipboardContent(text: "from the fixture")
    private var _folders: [SharedFolder]
    var frame = Rect(-300, 40, 1000, 700)
    /// Encoded H.264 access units to loop, for the direct transport.
    public var video: [Data] = []
    public var onLog: (@Sendable (String) -> Void)?

    public init(folders: [SharedFolder] = []) { _folders = folders }
    public var log: [String] { lock.withLock { _log } }
    func note(_ s: String) { lock.withLock { _log.append(s) }; onLog?(s) }
    public func set(desktop: HostState.Desktop) { lock.withLock { _state.desktop = desktop } }
    public func set(folders: [SharedFolder]) { lock.withLock { _folders = folders } }
    public func resizeWindow(_ r: Rect) { lock.withLock { frame = r } }
    var liveFrame: Rect { lock.withLock { frame } }

    public var capabilities: [String] { [Capability.direct, Capability.files, Capability.fit] + (screenSharingPort != nil ? [Capability.screenSharing] : []) }
    public var screenSharingPort: Int?
    public var files: FileService { FileService(folders: lock.withLock { _folders }) }
    public func state() -> HostState { lock.withLock { _state } }
    public func catalog() async throws -> Catalog {
        Catalog(apps: [AppInfo(id: "com.apple.TextEdit", name: "TextEdit", running: true, dock: true),
                       AppInfo(id: "com.apple.Terminal", name: "Terminal", running: true, dock: true),
                       AppInfo(id: "com.apple.finder", name: "Finder", running: true, dock: true)],
                windows: [WindowInfo(id: 7, app: "com.apple.TextEdit", title: "note.txt", frame: liveFrame, minimised: false, actions: ["close", "minimise", "fullscreen", "resize"]),
                          WindowInfo(id: 8, app: "com.apple.Terminal", title: "build — zsh", frame: Rect(0, 0, 800, 500), minimised: false, actions: ["close", "minimise"])],
                displays: [DisplayInfo(id: 1, name: "Built-in", frame: Rect(0, 0, 1440, 900), scale: 2),
                           DisplayInfo(id: 2, name: "Left", frame: Rect(-1920, 0, 1920, 1080), scale: 1)])
    }
    public func icon(app: String) async throws -> Data { throw WireError(.notFound, "No icon in the fixture.") }
    public func openApp(_ id: String) async throws -> UInt32? { note("open \(id)"); return id == "com.apple.Terminal" ? 8 : 7 }
    public func windowAction(_ a: WindowAction) async throws { note("window \(a.window) \(a.action)") }
    public func startStream(_ r: StreamRequest, id: Int, output: StreamOutput) async throws -> HostStream {
        note("start \(r.target.kind) \(r.target.id) \(r.transport)")
        return FixtureStream(self, r, id, output)
    }
    public func clipboard() async throws -> ClipboardContent { lock.withLock { clip } }
    public func setClipboard(_ c: ClipboardContent) async throws { lock.withLock { clip = c }; note("clipboard \(c.text ?? "image")") }
    public func stayAwake(minutes: Int) async throws { lock.withLock { _state.awakeUntil = minutes > 0 ? Date().timeIntervalSince1970 + Double(minutes) * 60 : nil } }
    public func wakeDisplay() async { note("wake"); set(desktop: .ready) }
}

final class FixtureStream: HostStream, @unchecked Sendable {
    let b: FixtureBackend, out: StreamOutput
    let geometry: StreamGeometry
    private var held = HeldButtons()
    private var pump: Task<Void, Never>?
    private let dialogID = "fixture-dialog"
    private let editor = Rect(20, 640, 960, 40)

    init(_ b: FixtureBackend, _ r: StreamRequest, _ id: Int, _ out: StreamOutput) {
        self.b = b; self.out = out
        let f = b.liveFrame
        geometry = StreamGeometry(stream: id, revision: 1, target: r.target, frame: f, scale: 2, pixels: StreamGeometry.pixels(for: f.size, scale: 2))
        let g = geometry
        out.event(T.focus, Focus(stream: id, rect: editor, editable: true, secure: false))
        pump = Task { [weak b] in
            guard let units = b?.video, !units.isEmpty else { return }
            var i = 0
            while !Task.isCancelled {
                out.video(VideoHeader(keyframe: i % units.count == 0, stream: g.stream, revision: g.revision, micros: UInt64(i) * 66_666), units[i % units.count])
                i += 1
                try? await Task.sleep(nanoseconds: 66_666_000)
            }
        }
    }
    func input(_ i: Input) async throws {
        let p = try InputRules.resolve(i, geometry: geometry, current: b.liveFrame)
        switch i.kind {
        case .down: held.down(i.button ?? .left, at: p!)
        case .up: guard held.up(i.button ?? .left) else { return }
        default: break
        }
        b.note("\(i.kind) \(p.map { "\(Int($0.x)),\(Int($0.y))" } ?? "")\(i.key.map { " \($0)" } ?? "")\((i.mods ?? []).map { "+\($0)" }.joined())")
        if i.button == .right || i.key == "f12" {   // f12 because adb can’t make a two-finger tap
            out.event(T.dialog, DialogChanged(dialog: Dialog(id: dialogID, stream: geometry.stream, title: "Save changes to “note.txt”?", message: "Your changes will be lost if you don’t save them.",
                                                            buttons: [.init(id: 0, title: "Save", isDefault: true, isCancel: false), .init(id: 1, title: "Cancel", isDefault: false, isCancel: true)])))
        }
    }
    func insert(_ t: InsertText) async throws {
        guard t.stream == geometry.stream, t.revision == geometry.revision else { throw WireError(.stale, "The window changed. Try again.") }
        b.note("insert \(PasteRisk.cleaned(t.text).debugDescription)")
    }
    func read(_ r: ReadRequest) async throws -> ReadResult {
        ReadResult(source: r.source == .ocr ? .ocr : .accessibility, text: "func build() {\n    print(\"héllo 👋\")\n}\nerror: no such module 'Fixture'\n", monospaced: true, partial: false)
    }
    func press(_ p: DialogPress) async throws {
        guard p.dialog == dialogID else { throw WireError(.stale, "That dialog has changed.") }
        b.note("press \(p.button)"); out.event(T.dialog, DialogChanged(dialog: nil))
    }
    func fit(_ size: Size?) async throws { b.note("fit \(size.map { "\(Int($0.w))x\(Int($0.h))" } ?? "restore")") }
    func refresh() {}
    func signal(_ s: RTCSignal) async {}
    func stop() async {
        pump?.cancel()
        for (k, p) in held.drain() { b.note("release \(k) \(Int(p.x)),\(Int(p.y))") }
        b.note("stop")
    }
}

/// Splits an Annex B elementary stream into access units. Expects one slice per frame.
public func accessUnits(_ d: Data) -> [Data] {
    let b = [UInt8](d)
    var starts: [Int] = [], i = 0
    while i + 3 < b.count { if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 { starts.append(i > 0 && b[i - 1] == 0 ? i - 1 : i); i += 3 } else { i += 1 } }
    var out: [Data] = [], cur = Data()
    for (n, s) in starts.enumerated() {
        let e = n + 1 < starts.count ? starts[n + 1] : b.count
        let h = b[s] == 0 && b[s + 1] == 0 && b[s + 2] == 0 ? s + 4 : s + 3
        cur.append(contentsOf: b[s..<e])
        if [1, 5].contains(b[h] & 0x1f) { out.append(cur); cur = Data() }
    }
    return out
}
