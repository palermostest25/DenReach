import AppKit
import DenReachHostCore
import DenReachProtocol
import IOKit.ps
import IOKit.pwr_mgt
import ScreenCaptureKit

/// What the owner has switched on. Everything beyond viewing and control starts off.
final class HostSettings: ObservableObject, @unchecked Sendable {
    private let d = UserDefaults.standard
    private func flag(_ k: String) -> Bool { d.bool(forKey: k) }
    private func set(_ k: String, _ v: Bool) { objectWillChange.send(); d.set(v, forKey: k) }
    var allowFit: Bool { get { flag("allowFit") } set { set("allowFit", newValue) } }
    var allowAudio: Bool { get { flag("allowAudio") } set { set("allowAudio", newValue) } }
    var allowUnlock: Bool { get { flag("allowUnlock") } set { set("allowUnlock", newValue) } }
    var folders: [SharedFolder] {
        get { (d.data(forKey: "folders").flatMap { try? JSONDecoder().decode([SharedFolder].self, from: $0) }) ?? [] }
        set { objectWillChange.send(); d.set(try? JSONEncoder().encode(newValue), forKey: "folders") }
    }
}

final class MacBackend: HostBackend, @unchecked Sendable {
    let settings: HostSettings, fitter: Fitter
    weak var server: HostServer?
    private let lock = NSLock()
    private var awakeUntil: Date?, awakeTimer: Timer?, assertion: IOPMAssertionID = 0

    init(settings: HostSettings, support: URL) {
        self.settings = settings
        fitter = Fitter(journal: FitJournal(url: support.appendingPathComponent("fitted.json")), allowed: { settings.allowFit })
    }

    var capabilities: [String] {
        [Capability.webrtc, Capability.direct, Capability.files, Capability.ocr] + (settings.allowFit ? [Capability.fit] : []) + (settings.allowAudio ? [Capability.audio] : []) + (settings.allowUnlock ? [Capability.screenSharing] : [])
    }
    var screenSharingPort: Int? { settings.allowUnlock ? 5900 : nil }
    var files: FileService { FileService(folders: settings.folders) }

    // MARK: State

    static func desktop() -> HostState.Desktop {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any], d[kCGSessionOnConsoleKey as String] as? Bool == true,
              d[kCGSessionLoginDoneKey as String] as? Bool != false else { return .loggedOut }
        // macOS keeps letting us capture while locked, so this check is what protects the screen.
        if d["CGSSessionScreenIsLocked"] as? Bool == true { return .locked }
        return CGDisplayIsAsleep(CGMainDisplayID()) != 0 ? .displayAsleep : .ready
    }
    static var onPower: Bool {
        let s = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        return IOPSGetProvidingPowerSourceType(s)?.takeUnretainedValue() as String? == kIOPSACPowerValue
    }
    func state() -> HostState {
        HostState(desktop: Self.desktop(), screenRecording: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted(),
                  onPower: Self.onPower, awakeUntil: lock.withLock { awakeUntil }?.timeIntervalSince1970)
    }

    func wakeDisplay() async {
        var id: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("DenReach session" as CFString, kIOPMUserActiveLocal, &id)
        for _ in 0..<30 where Self.desktop() == .displayAsleep { try? await Task.sleep(for: .milliseconds(100)) }
        // Capture isn't ready the instant the display reports it is awake.
        trace("wake: display reports \(Self.desktop())")
        for _ in 0..<20 {
            if let c = try? await Shareable.content(excludingDesktop: true, limit: 3), !c.displays.isEmpty { break }
            if Self.desktop() == .locked { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        trace("wake: capture is ready")
    }

    func stayAwake(minutes: Int) async throws {
        if minutes > 0, !Self.onPower { throw WireError(.notAllowed, "The Mac is on battery. Staying awake only works on power.") }
        await MainActor.run { setAwake(minutes: min(minutes, 12 * 60)) }
    }
    @MainActor func setAwake(minutes: Int) {
        awakeTimer?.invalidate(); awakeTimer = nil
        if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
        lock.withLock { awakeUntil = nil }
        guard minutes > 0, Self.onPower else { return }
        IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "DenReach: stay awake" as CFString, &assertion)
        let end = Date(timeIntervalSinceNow: Double(minutes) * 60)
        lock.withLock { awakeUntil = end }
        awakeTimer = .scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            // Unplugging ends it too, so a forgotten timer can't drain the battery.
            MainActor.assumeIsolated { if Date() >= end || !Self.onPower { self?.setAwake(minutes: 0) } }
        }
    }

    // MARK: Apps and windows

    private static func dockApps() -> [(id: String, name: String)] {
        let tiles = CFPreferencesCopyAppValue("persistent-apps" as CFString, "com.apple.dock" as CFString) as? [[String: Any]] ?? []
        let pinned: [(id: String, name: String)] = tiles.compactMap {
            guard let t = $0["tile-data"] as? [String: Any], let id = t["bundle-identifier"] as? String else { return nil }
            return (id, t["file-label"] as? String ?? id)
        }
        return [(id: "com.apple.finder", name: "Finder")] + pinned
    }

    func catalog() async throws -> Catalog {
        let me = ProcessInfo.processInfo.processIdentifier
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != me && $0.bundleIdentifier != nil }
        var apps: [AppInfo] = [], seen = Set<String>()
        for a in Self.dockApps() where seen.insert(a.id).inserted { apps.append(AppInfo(id: a.id, name: a.name, running: running.contains { $0.bundleIdentifier == a.id }, dock: true)) }
        for a in running where seen.insert(a.bundleIdentifier!).inserted { apps.append(AppInfo(id: a.bundleIdentifier!, name: a.localizedName ?? a.bundleIdentifier!, running: true, dock: false)) }

        let byPID = Dictionary(running.map { ($0.processIdentifier, $0.bundleIdentifier!) }, uniquingKeysWith: { a, _ in a })
        // `optionOnScreenOnly` is front to back. Windows on other Spaces and minimised ones follow.
        let front = CGWindow.list(), known = Set(front.map(\.id))
        let all = front + CGWindow.list(onScreenOnly: false).filter { !known.contains($0.id) }
        var axWindows: [pid_t: [(AXNode, Rect, String)]] = [:]
        var out: [WindowInfo] = []
        for w in all where w.layer == 0 && w.frame.w >= 80 && w.frame.h >= 60 && w.alpha > 0 {
            guard let app = byPID[w.pid] else { continue }
            if axWindows[w.pid] == nil { axWindows[w.pid] = AXNode(pid: w.pid).nodes(kAXWindowsAttribute).compactMap { n in n.frame.map { (n, $0, n.title) } } }
            let m = axWindows[w.pid]!.filter { $0.1.isClose(to: w.frame, tolerance: 2) }
            let ax = m.count == 1 ? m[0].0 : m.first { $0.2 == w.title }?.0
            // Off-screen windows Accessibility doesn't know are internal ones nobody can see.
            if !w.onScreen, ax == nil { continue }
            var actions: [String] = []
            if let ax {
                if ax.node(kAXCloseButtonAttribute)?.bool(kAXEnabledAttribute) == true { actions.append("close") }
                if ax.node(kAXMinimizeButtonAttribute)?.bool(kAXEnabledAttribute) == true { actions.append("minimise") }
                if ax.settable("AXFullScreen") { actions.append("fullscreen") }
                if ax.settable(kAXSizeAttribute) { actions.append("resize") }
            }
            out.append(WindowInfo(id: w.id, app: app, title: ax?.title ?? w.title, frame: w.frame, minimised: ax?.bool(kAXMinimizedAttribute) ?? false, actions: actions))
        }
        let screens = await MainActor.run {
            NSScreen.screens.compactMap { s -> DisplayInfo? in
                guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
                return DisplayInfo(id: id, name: s.localizedName, frame: Rect(CGDisplayBounds(id)), scale: s.backingScaleFactor)
            }
        }
        return Catalog(apps: apps, windows: out, displays: screens)
    }

    func icon(app: String) async throws -> Data {
        guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) else { throw WireError(.notFound, "No such app.") }
        let img = NSWorkspace.shared.icon(forFile: u.path), px = 192
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw WireError(.failed, "No icon.") }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        img.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { throw WireError(.failed, "No icon.") }
        return png
    }

    func openApp(_ id: String) async throws -> UInt32? {
        guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { throw WireError(.notFound, "That app isn’t on the Mac any more.") }
        let c = NSWorkspace.OpenConfiguration()
        c.activates = true
        let app = try await NSWorkspace.shared.openApplication(at: u, configuration: c)
        for _ in 0..<50 {
            // Its frontmost ordinary window.
            if let w = CGWindow.list().first(where: { $0.pid == app.processIdentifier && $0.layer == 0 && $0.frame.w >= 80 && $0.frame.h >= 60 && $0.alpha > 0 }) { return w.id }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    /// Brings one window forward and waits for it to get there.
    func raise(_ w: CGWindow) async throws {
        guard let app = NSRunningApplication(processIdentifier: w.pid) else { throw WireError(.notFound, "That app has quit.") }
        let ax = w.ax
        if ax?.bool(kAXMinimizedAttribute) == true { ax?.set(kAXMinimizedAttribute, kCFBooleanFalse) }
        ax?.set(kAXMainAttribute, kCFBooleanTrue)
        ax?.perform(kAXRaiseAction)
        // Setting AXFrontmost works from a background app; activate() alone may be ignored since macOS 14.
        AXNode(pid: w.pid).set(kAXFrontmostAttribute, kCFBooleanTrue)
        app.activate()
        for _ in 0..<20 {
            if let top = CGWindow.list().first(where: { $0.layer == 0 && $0.alpha > 0 && $0.frame.w > 40 }), top.pid == w.pid, app.isActive { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func windowAction(_ a: WindowAction) async throws {
        guard let w = CGWindow.one(a.window) else { throw WireError(.notFound, "That window has closed.") }
        if a.action == .raise { return try await raise(w) }
        guard let ax = w.ax else { throw WireError(.unsupported, "DenReach can’t tell that window apart from another one.") }
        let ok: Bool
        switch a.action {
        // Presses the real button, so the app still asks about unsaved changes.
        case .close: ok = ax.node(kAXCloseButtonAttribute)?.perform(kAXPressAction) ?? false
        case .minimise: ok = ax.set(kAXMinimizedAttribute, ax.bool(kAXMinimizedAttribute) ? kCFBooleanFalse : kCFBooleanTrue)
        case .fullscreen: ok = ax.set("AXFullScreen", ax.bool("AXFullScreen") ? kCFBooleanFalse : kCFBooleanTrue)
        case .raise: ok = true
        }
        if !ok { throw WireError(.unsupported, "This window doesn’t allow that.") }
    }

    func startStream(_ r: StreamRequest, id: Int, output: StreamOutput) async throws -> HostStream { try await WindowStream.start(self, r, id: id, output: output) }
    func clipboard() async throws -> ClipboardContent { try Pasteboard.content() }
    func setClipboard(_ c: ClipboardContent) async throws { Pasteboard.set(c) }
}

/// Step timings for tests. Never window names or anything on screen.
func trace(_ s: @autoclosure () -> String) {
    #if DEBUG
    print(String(format: "trace %.3f ", Date().timeIntervalSince1970) + s()); fflush(stdout)
    #endif
}

/// What macOS will let us capture.
enum Shareable {
    /// macOS can leave this question unanswered for many seconds while a display powers up.
    /// So ask again every second, and take whichever answer comes first.
    static func content(excludingDesktop: Bool, limit: Int = 8) async throws -> SCShareableContent {
        try await withCheckedThrowingContinuation { k in
            let once = Once(k)
            for n in 0..<limit {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .seconds(n)) {
                    guard once.waiting else { return }
                    if n > 0 { trace("shareable content: asking again") }
                    SCShareableContent.getExcludingDesktopWindows(excludingDesktop, onScreenWindowsOnly: false) { c, e in
                        if let c { once.finish(.success(c)) } else { once.finish(.failure(e ?? WireError(.failed, "macOS didn’t list its windows."))) }
                    }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(limit)) { once.finish(.failure(WireError(.failed, "macOS isn’t ready to show its windows. Try again."))) }
        }
    }
}

/// Resumes a continuation with whichever answer comes first.
final class Once<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var k: CheckedContinuation<T, Error>?
    init(_ k: CheckedContinuation<T, Error>) { self.k = k }
    var waiting: Bool { lock.withLock { k != nil } }
    /// False when there already was an answer.
    @discardableResult func finish(_ r: Result<T, Error>) -> Bool {
        let c = lock.withLock { let c = k; k = nil; return c }
        c?.resume(with: r); return c != nil
    }
}
