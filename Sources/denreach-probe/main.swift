// Scripts and measures a real host over the network, the way the phone does.
//   denreach-probe pair <link> | catalog | warm [n] | mac-e2e | locked | watch <seconds>
// State (this tool's own key and the paired host) is kept in $DENREACH_PROBE or ./probe-state.
import DenReachNet
import DenReachProtocol
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DENREACH_PROBE"] ?? "probe-state")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let keyFile = dir.appendingPathComponent("key"), hostFile = dir.appendingPathComponent("host.json")
let identity: Identity
if let d = try? Data(contentsOf: keyFile) { identity = try Identity(stored: d) } else { let g = try Identity.generate(name: "probe"); try g.stored.write(to: keyFile); identity = g.identity }

final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var _messages: [Message] = [], _video: [(VideoHeader, Int, Date)] = [], _last: Data?
    func add(_ m: Message) { lock.withLock { _messages.append(m) } }
    func add(_ f: Frame) { if f.kind == .video, let h = VideoHeader(f.data) { lock.withLock { _video.append((h, f.data.count, Date())); if h.keyframe { _last = f.data } } } }
    var messages: [Message] { lock.withLock { _messages } }
    var video: [(VideoHeader, Int, Date)] { lock.withLock { _video } }
    var lastKeyframe: Data? { lock.withLock { _last } }
    func latest<B: Decodable>(_ t: String, _: B.Type) -> B? { messages.last { $0.type == t }.flatMap { try? $0.decode() } }
    func count(_ t: String) -> Int { messages.filter { $0.type == t }.count }
}
#if os(macOS)
import AppKit
/// Shows what Accessibility says about an app's windows, to explain a failed check. Used with this script's own test windows.
func dumpWindows(_ app: String) {
    guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: app).first?.processIdentifier else { return print("not running") }
    func get(_ e: AXUIElement, _ a: String) -> CFTypeRef? { var v: CFTypeRef?; let r = AXUIElementCopyAttributeValue(e, a as CFString, &v); if r != .success, a == kAXWindowsAttribute { print("windows: error \(r.rawValue)") }; return v }
    func show(_ e: AXUIElement, _ d: Int) {
        guard d < 7 else { return }
        print(String(repeating: "  ", count: d), get(e, kAXRoleAttribute) ?? "?" as CFString, get(e, kAXSubroleAttribute) ?? "" as CFString, "modal", get(e, kAXModalAttribute) ?? "-" as CFString, "title", get(e, kAXTitleAttribute) ?? "-" as CFString, "value", String("\(get(e, kAXValueAttribute) ?? "-" as CFString)".prefix(40)))
        for c in (get(e, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(12) { show(c, d + 1) }
    }
    print("trusted \(AXIsProcessTrusted())"); for w in get(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? [] { show(w, 0) }
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list.prefix(12) { print(w["kCGWindowOwnerName"] ?? "", w["kCGWindowLayer"] ?? "", w["kCGWindowName"] ?? "", w["kCGWindowBounds"] ?? "") }
}
#else
func dumpWindows(_ app: String) {}
#endif
struct Session { var control: HostLink; var media: HostLink; var inbox: Inbox }

func host() throws -> PairedHost { try JSONDecoder().decode(PairedHost.self, from: Data(contentsOf: hostFile)) }
func open(media: Bool = true) async throws -> Session {
    let h = try host(), box = Inbox()
    let c = try await HostLink.open(identity: identity, addresses: h.allAddresses, port: h.port, hello: Hello(role: .control, device: "Probe", platform: "cli"), pin: { $0 == h.fingerprint }, onMessage: { box.add($0) })
    let m = try await HostLink.open(identity: identity, addresses: [c.connection.remoteAddress], port: h.port, hello: Hello(role: .media, device: "Probe", platform: "cli", session: c.welcome.session), pin: { $0 == h.fingerprint }, onFrame: { box.add($0) })
    return Session(control: c, media: m, inbox: box)
}
func wait(_ what: String, _ seconds: Double = 5, _ f: () -> Bool) async throws {
    let end = Date(timeIntervalSinceNow: seconds)
    while !f() { if Date() > end { throw WireError(.failed, "timed out: \(what)") }; try await Task.sleep(nanoseconds: 5_000_000) }
}
func percentile(_ v: [Double], _ p: Double) -> Double { let s = v.sorted(); return s.isEmpty ? .nan : s[min(s.count - 1, Int((Double(s.count) * p).rounded(.up)) - 1)] }

var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "PASS" : "FAIL", what); if !ok { failures += 1 } }
func test(_ what: String, _ f: () async throws -> Void) async { do { try await f() } catch { check(false, "\(what): \((error as? WireError)?.message ?? "\(error)")") } }

switch args.first {
case "pair":
    guard args.count > 1, let u = URL(string: args[1]), let l = PairingLink(url: u) else { fatalError("bad link") }
    let c = try await HostLink.open(identity: identity, addresses: ["127.0.0.1"] + l.addresses, port: l.port, hello: Hello(role: .control, device: "Probe", platform: "cli", pairing: l.token.base64URL), pin: { $0 == l.fingerprint }, onWaiting: { print("Choose Allow on the Mac") })
    try JSONEncoder().encode(PairedHost(name: c.welcome.host, fingerprint: l.fingerprint, addresses: c.welcome.addresses, port: l.port, ownAddresses: args.count > 2 ? [args[2]] : [])).write(to: hostFile)
    print("Paired with \(c.welcome.host). \(c.welcome.state)"); c.close()

case "catalog":
    let s = try await open(), c: Catalog = try await s.control.request(T.catalog, Empty())
    c.apps.forEach { print("app", $0.id, $0.name, $0.running ? "running" : "", $0.dock ? "dock" : "") }
    c.windows.forEach { print("window", $0.id, $0.app, $0.title.debugDescription, $0.frame, $0.actions) }
    c.displays.forEach { print("display", $0.id, $0.name, $0.frame, $0.scale) }
    s.control.close()

case "warm":
    // Authenticated connect to the first complete picture's arrival. Decoding on the phone comes on top.
    var times: [Double] = [], failed = 0
    for _ in 0..<(args.count > 1 ? Int(args[1])! : 20) {
        do {
            let t = Date(), s = try await open(), c: Catalog = try await s.control.request(T.catalog, Empty())
            guard let w = c.windows.first else { throw WireError(.notFound, "no window") }
            let _: StreamGeometry = try await s.control.request(T.streamStart, StreamRequest(target: Target(.window, w.id), transport: .direct))
            try await wait("first frame", 10) { !s.inbox.video.isEmpty }
            times.append(s.inbox.video[0].2.timeIntervalSince(t) * 1000); s.control.close()
            try await Task.sleep(nanoseconds: 300_000_000)
        } catch { failed += 1; print("open failed: \(error)") }
    }
    print(String(format: "warm opens: n=%d failed=%d p50=%.0f ms p95=%.0f ms max=%.0f ms", times.count, failed, percentile(times, 0.5), percentile(times, 0.95), times.max() ?? .nan))
    if failed > 0 { exit(1) }

case "bounds":
    let s = try await open(), c: Catalog = try await s.control.request(T.catalog, Empty())
    print(c.windows.first { $0.title.hasPrefix("note.txt") }.map { "\($0.frame)" } ?? "gone"); s.control.close()

case "fit":   // narrows the window and stays connected, for the test that kills the host
    let s = try await open(), c: Catalog = try await s.control.request(T.catalog, Empty()), w = c.windows.first { $0.title.hasPrefix("note.txt") }!
    let g: StreamGeometry = try await s.control.request(T.streamStart, StreamRequest(target: Target(.window, w.id), transport: .direct))
    let _: Empty = try await s.control.request(T.fit, FitRequest(stream: g.stream, size: Size(320, w.frame.h)))
    try await Task.sleep(nanoseconds: 30_000_000_000)

case "scrolling":   // steady scrolling, then stillness: how the picture keeps up, and when it comes back sharp
    let s = try await open(), c: Catalog = try await s.control.request(T.catalog, Empty()), secs = args.count > 1 ? Double(args[1])! : 8
    let w = c.windows.first { $0.title.hasPrefix("note.txt") }!
    let g: StreamGeometry = try await s.control.request(T.streamStart, StreamRequest(target: Target(.window, w.id), transport: .direct, kbps: 5000))
    try await wait("first frame", 15) { !s.inbox.video.isEmpty }
    var replies: [Double] = [], n = 0
    let began = Date()
    while Date().timeIntervalSince(began) < secs {
        n += 1; s.control.send(T.input, Input(seq: n, stream: g.stream, revision: g.revision, kind: .scroll, at: Point(100, 200), delta: Point(0, (n / 40) % 2 == 0 ? -30 : 30)))
        if n % 20 == 0 { let t = Date(); let _: Catalog = try await s.control.request(T.catalog, Empty()); replies.append(Date().timeIntervalSince(t) * 1000) }
        try await Task.sleep(nanoseconds: 33_000_000)
    }
    let moving = s.inbox.video.filter { $0.2 > began }, stopped = Date()
    try await Task.sleep(nanoseconds: 4_000_000_000)
    let still = s.inbox.video.filter { $0.2 > stopped }
    print(String(format: "scrolling: %.1f fps, %.0f kbps, control round trip p50 %.0f ms p95 %.0f ms; %d more frames after stopping, largest %d bytes, the last %.0f ms after", Double(moving.count) / secs, Double(moving.reduce(0) { $0 + $1.1 }) * 8 / 1000 / secs, percentile(replies, 0.5), percentile(replies, 0.95), still.count, still.map(\.1).max() ?? 0, (still.last?.2.timeIntervalSince(stopped) ?? 0) * 1000))
    s.control.close()

case "watch":
    let s = try await open(), c: Catalog = try await s.control.request(T.catalog, Empty()), secs = args.count > 1 ? Double(args[1])! : 5
    let g: StreamGeometry = try await s.control.request(T.streamStart, StreamRequest(target: Target(.window, c.windows[0].id), transport: .direct))
    try await Task.sleep(nanoseconds: UInt64(secs * 1e9))
    let v = s.inbox.video, bytes = v.reduce(0) { $0 + $1.1 }
    print("\(g.pixels) frames=\(v.count) fps=\(Double(v.count) / secs) kbps=\(Double(bytes) * 8 / 1000 / secs) rtt=\((s.control.roundTrip ?? 0) * 1000) ms")
    if args.count > 2, let k = s.inbox.lastKeyframe { try k.dropFirst(VideoHeader.length).write(to: URL(fileURLWithPath: args[2])) }
    s.control.close()

case "locked":
    let s = try await open()
    check(s.control.welcome.state.desktop == .locked, "reports locked")
    do { let _: Catalog = try await s.control.request(T.catalog, Empty()); check(false, "titles hidden") } catch { check((error as? WireError)?.code == .locked, "titles hidden while locked") }
    do { let _: StreamGeometry = try await s.control.request(T.streamStart, StreamRequest(target: Target(.display, 1), transport: .direct)); check(false, "no capture while locked") } catch { check((error as? WireError)?.code == .locked, "no capture while locked") }
    s.control.close()

#if os(macOS)
case "unlock":
    // unlock <user>, password in $MAC_PASSWORD: signs in to Screen Sharing through the host and types at the lock screen.
    let h = try host(), v = ScreenSharingClient(), pw = ProcessInfo.processInfo.environment["MAC_PASSWORD"] ?? ""
    let before = try await open()
    print("before: \(before.control.welcome.state.desktop)")
    try await v.connect(identity: identity, addresses: h.allAddresses, port: h.port, hello: Hello(role: .screenSharing, device: "Probe", platform: "cli"), pin: { $0 == h.fingerprint }, user: args[1], password: pw)
    check(v.width > 0, "signed in to macOS Screen Sharing over the paired connection, \(v.width)x\(v.height)")
    let seen = Inbox(); v.onUpdate = { seen.add(try! Message("u", Empty())) }
    try await wait("lock screen picture", 15) { !seen.messages.isEmpty }
    try await Task.sleep(nanoseconds: 2_000_000_000)
    if args.count > 2 {   // PPM, to look at what the phone would show
        var d = Data("P6 \(v.width) \(v.height) 255\n".utf8); let p = v.pixels
        for i in stride(from: 0, to: p.count, by: 4) { d.append(p[i + 2]); d.append(p[i + 1]); d.append(p[i]) }
        try d.write(to: URL(fileURLWithPath: args[2]))
    }
    if args[1] != NSUserName() {   // another account can look at the lock screen but not open it
        v.close(); before.control.close(); print("not the session's owner, so unlocking wasn't tried"); break
    }
    v.pointer(x: v.width / 2, y: v.height / 2, down: false); v.key(ScreenSharingClient.escapeKey)
    try await Task.sleep(nanoseconds: 1_000_000_000)
    v.type(pw); v.key(ScreenSharingClient.returnKey)
    try await wait("the host to report unlocked", 20) { before.inbox.latest(T.state, HostState.self)?.desktop == .ready }
    check(true, "the Mac is unlocked, and the waiting session was told")
    v.close()
    let c: Catalog = try await before.control.request(T.catalog, Empty())
    check(c.windows.contains { $0.title == "note.txt" }, "same user session, windows still open: \(c.windows.map(\.title))")
    let _: StreamGeometry = try await before.control.request(T.streamStart, StreamRequest(target: Target(.window, c.windows[0].id), transport: .direct))
    try await wait("frame", 10) { !before.inbox.video.isEmpty }
    check(true, "ordinary control resumes"); before.control.close()
#endif

case "mac-e2e":
    // Expects TextEdit showing a long plain-text file. Uses only what a phone would.
    let s = try await open(), l = s.control
    var seq = 0
    func catalog() async throws -> Catalog { try await l.request(T.catalog, Empty()) }
    func edit() async throws -> WindowInfo { if let w = try await catalog().windows.first(where: { $0.app == "com.apple.TextEdit" && $0.actions.contains("resize") }) { return w }; throw WireError(.notFound, "no TextEdit window") }
    func input(_ g: StreamGeometry, _ k: Input.Kind, at: Point? = nil, button: Input.Button? = nil, count: Int? = nil, delta: Point? = nil, key: String? = nil, mods: [Modifier]? = nil) {
        seq += 1; l.send(T.input, Input(seq: seq, stream: g.stream, revision: g.revision, kind: k, at: at, button: button, count: count, delta: delta, key: key, mods: mods))
    }
    func read(_ g: StreamGeometry, _ src: ReadRequest.Source = .visible) async throws -> ReadResult { try await l.request(T.read, ReadRequest(stream: g.stream, source: src), timeout: 30) }
    func insert(_ g: StreamGeometry, _ t: String) async throws { let _: Empty = try await l.request(T.insert, InsertText(stream: g.stream, revision: g.revision, text: t)) }
    func pause(_ ms: UInt64) async throws { try await Task.sleep(nanoseconds: ms * 1_000_000) }
    var g: StreamGeometry!
    let before = try await edit()
    print("window before: \(before.frame)")

    await test("open and stream") {
        let r: WindowRef = try await l.request(T.openApp, AppRef(app: "com.apple.TextEdit"))
        check(r.window != nil, "opening TextEdit returns its window")
        g = try await l.request(T.streamStart, StreamRequest(target: Target(.window, before.id), transport: .direct))
        try await wait("frame") { !s.inbox.video.isEmpty }
        check(s.inbox.video[0].0.keyframe, "first frame is a keyframe, \(s.inbox.video[0].1) bytes, \(g.pixels) at \(g.scale)x")
        let icon: Icon = try await l.request(T.icon, AppRef(app: "com.apple.TextEdit")); check(icon.png.count > 1000, "real icon, \(icon.png.count) bytes")
    }
    await test("read") {
        let r = try await read(g)
        check(r.source == .accessibility && r.text.contains("Line 3 "), "reads visible text through Accessibility, \(r.text.count) characters, partial=\(r.partial), mono=\(r.monospaced)")
        check(!r.text.contains("Line 200 "), "only the visible part")
    }
    await test("click near the bottom and type") {
        let y = before.frame.h - 40
        input(g, .click, at: Point(before.frame.w * 0.8, y), button: .left, count: 1)
        try await wait("focus event") { s.inbox.latest(T.focus, Focus.self)?.rect != nil }
        try await pause(500)
        let f = s.inbox.latest(T.focus, Focus.self)!
        check(f.editable && !f.secure, "focus is an editable, ordinary field")
        check(abs((f.rect?.mid.y ?? 0) - y) < 20, "caret at y=\(Int(f.rect?.mid.y ?? -1)) for a tap at y=\(Int(y)) in a \(Int(before.frame.h)) pt window")
        let t = Date()
        try await insert(g, " [héllo 👩‍💻 ünï]")
        try await wait("text shows") { true }
        try await pause(200)
        let r = try await read(g)
        check(r.text.contains("[héllo 👩‍💻 ünï]"), "typed Unicode arrives intact (\(Int(Date().timeIntervalSince(t) * 1000)) ms round trip)")
    }
    await test("multi-line insert keeps the clipboard") {
        let _: Empty = try await l.request(T.clipboardSet, ClipboardContent(text: "keep me"))
        try await insert(g, "\nfirst\n    second")
        try await pause(300)
        let r = try await read(g); check(r.text.contains("first\n    second"), "newlines and indentation kept")
        let c: ClipboardContent = try await l.request(T.clipboardGet, Empty()); check(c.text == "keep me", "clipboard put back")
    }
    await test("keys") {
        input(g, .key, key: "a", mods: [.cmd]); try await pause(200)
        let sel = try await read(g, .selection); check(sel.text.contains("Line 200 "), "⌘A selects everything; the selection can be read")
        input(g, .key, key: "down"); try await pause(100)
        input(g, .key, key: "return"); try await insert(g, "END-OF-FILE"); try await pause(200)
        let r = try await read(g)
        check(r.text.components(separatedBy: "END-OF-FILE").count == 2, "one Return, one insert")
        input(g, .key, key: "z", mods: [.cmd]); try await pause(200)
    }
    await test("scroll") {
        let a = try await read(g).text
        input(g, .scroll, at: Point(200, 200), delta: Point(0, 2000)); try await pause(500)
        let b = try await read(g).text; check(a != b, "scrolling moves the text")
    }
    await test("stale taps") {
        let n = s.inbox.count(T.inputRejected)
        var old = g!; old.revision -= 1; input(old, .click, at: Point(50, 100), button: .left)
        try await wait("rejection") { s.inbox.count(T.inputRejected) > n }
        check(s.inbox.latest(T.inputRejected, InputRejected.self)?.reason.code == .stale, "a tap on an old picture is refused")
    }
    await test("fit and restore") {
        guard s.control.welcome.capabilities.contains(Capability.fit) else { print("SKIP fit is off on the host"); return }
        let _: Empty = try await l.request(T.fit, FitRequest(stream: g.stream, size: Size(320, before.frame.h)))
        try await wait("geometry") { s.inbox.latest(T.geometry, StreamGeometry.self) != nil }
        let n = s.inbox.latest(T.geometry, StreamGeometry.self)!
        check(n.revision > g.revision && n.frame.w < before.frame.w, "window narrowed to \(Int(n.frame.w)) pt, revision \(n.revision)")
        let v = s.inbox.video.count; try await wait("frames at the new size") { s.inbox.video.dropFirst(v).contains { $0.0.revision == n.revision } }
        g = n
    }
    await test("OCR") {
        let r = try await read(g, .ocr); check(r.source == .ocr && r.text.contains("Line"), "OCR of the picture finds text: \(r.text.prefix(40).debugDescription)")
    }
    await test("dialog") {
        // TextEdit itself shows this alert, and osascript reports which button it really got.
        let script = Process(), out = Pipe()
        script.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        script.arguments = ["-e", "tell application \"TextEdit\" to display dialog \"Delete the draft?\" buttons {\"Keep\", \"Delete\"} default button \"Keep\""]
        script.standardOutput = out
        try script.run(); defer { script.terminate() }
        do { try await wait("dialog", 10) { s.inbox.latest(T.dialog, DialogChanged.self)?.dialog != nil } } catch { try await pause(100); print("osascript running: \(script.isRunning)"); dumpWindows("com.apple.TextEdit"); throw error }
        try await wait("dialog", 1) { s.inbox.latest(T.dialog, DialogChanged.self)?.dialog != nil }
        let d = s.inbox.latest(T.dialog, DialogChanged.self)!.dialog!
        print("dialog: \(d.title.debugDescription) \(d.message.debugDescription) \(d.buttons.map(\.title))")
        do { let _: Empty = try await l.request(T.dialogPress, DialogPress(dialog: "wrong", button: 0)); check(false, "stale press refused") } catch { check((error as? WireError)?.code == .stale, "a press for another dialog is refused") }
        guard let keep = d.buttons.first(where: { $0.title == "Keep" }) else { throw WireError(.failed, "no Keep button") }
        check(keep.isDefault, "the default button is known")
        let _: Empty = try await l.request(T.dialogPress, DialogPress(dialog: d.id, button: keep.id))
        try await wait("dialog closes") { s.inbox.latest(T.dialog, DialogChanged.self)?.dialog == nil }
        try await wait("osascript", 5) { !script.isRunning }
        check(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).contains("button returned:Keep"), "TextEdit got exactly that button")
        do { let _: Empty = try await l.request(T.dialogPress, DialogPress(dialog: d.id, button: keep.id)); check(false, "old dialog refused") } catch { check((error as? WireError)?.code == .stale, "pressing the closed dialog again is refused") }
    }
    await test("desktop") {
        let c = try await catalog(); let d = c.displays[0]
        let dg: StreamGeometry = try await l.request(T.streamStart, StreamRequest(target: Target(.display, d.id), transport: .direct))
        try await wait("desktop frame") { s.inbox.video.contains { $0.0.stream == dg.stream } }
        check(dg.frame == d.frame, "desktop streams at \(dg.pixels)")
        let now = try await edit().frame
        check(now.isClose(to: before.frame), "window put back: \(before.frame) then \(now)")
    }
    for r in s.inbox.messages where r.type == T.inputRejected { if let x: InputRejected = try? r.decode() { print("rejected input \(x.seq): \(x.reason.code) \(x.reason.message)") } }
    l.close()
    try await pause(1000)
    await test("nothing left behind") {
        let again = try await open(); let w = try await (again.control.request(T.catalog, Empty(), as: Catalog.self)).windows.first { $0.id == before.id }
        check(w?.frame.isClose(to: before.frame) == true, "window bounds after disconnecting: \(String(describing: w?.frame))"); again.control.close()
    }
    print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)

default: print("denreach-probe pair <link> [address] | catalog | warm [n] | watch <seconds> [file.h264] | locked | mac-e2e"); exit(2)
}
exit(failures == 0 ? 0 : 1)
