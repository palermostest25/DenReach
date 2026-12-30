import AppKit
import AVFoundation
import DenReachHostCore
import DenReachProtocol
import ScreenCaptureKit

/// One window or display being shown to the phone: capture, video, input and what has focus.
final class WindowStream: NSObject, HostStream, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let backend: MacBackend, out: StreamOutput, request: StreamRequest, pid: pid_t
    private let queue = DispatchQueue(label: "denreach.capture", qos: .userInteractive)
    private let watchQueue = DispatchQueue(label: "denreach.watch", qos: .utility)
    private let lock = NSLock()
    private var _geometry: StreamGeometry
    private var sender: VideoSender!
    private var capture: SCStream?
    private var last: CVPixelBuffer?
    private var repeats = 0, lastFrame = Date.distantPast, repeater: DispatchSourceTimer?, watcher: DispatchSourceTimer?
    private var lastFocus: Focus?, lastDialog: String?
    private let inject = Injector()
    private var stopped = false
    private var awake: NSObjectProtocol?

    var geometry: StreamGeometry { lock.withLock { _geometry } }
    private var isDisplay: Bool { request.target.kind == .display }

    static func start(_ backend: MacBackend, _ r: StreamRequest, id: Int, output: StreamOutput) async throws -> WindowStream {
        trace("open: start")
        let content = try await Shareable.content(excludingDesktop: false)
        trace("open: windows listed")
        let filter: SCContentFilter, frame: Rect, pid: pid_t
        switch r.target.kind {
        case .window:
            guard let info = CGWindow.one(r.target.id) else { throw WireError(.notFound, "That window has closed.") }
            try await backend.raise(info)
            trace("open: raised")
            guard let w = content.windows.first(where: { $0.windowID == r.target.id }), let now = CGWindow.one(r.target.id) else { throw WireError(.notFound, "That window has closed.") }
            filter = SCContentFilter(desktopIndependentWindow: w); frame = now.frame; pid = now.pid
        case .display:
            guard let d = content.displays.first(where: { $0.displayID == r.target.id }) else { throw WireError(.notFound, "That display isn’t connected.") }
            filter = SCContentFilter(display: d, excludingWindows: []); frame = Rect(d.frame); pid = 0
        }
        let scale = Double(filter.pointPixelScale)
        let g = StreamGeometry(stream: id, revision: 1, target: r.target, frame: frame, scale: scale, pixels: StreamGeometry.pixels(for: frame.size, scale: scale))
        let s = try WindowStream(backend, r, g, output, pid)
        do { try await s.begin(filter) } catch { await s.stop(); throw error as? WireError ?? WireError(.failed, "macOS wouldn’t start the capture: \(error.localizedDescription)") }
        return s
    }

    private init(_ b: MacBackend, _ r: StreamRequest, _ g: StreamGeometry, _ o: StreamOutput, _ pid: pid_t) throws {
        backend = b; request = r; _geometry = g; out = o; self.pid = pid
        super.init()
        let kbps = min(max(r.kbps, 500), 60_000), fps = min(max(r.fps, 5), 60)
        if r.transport == .direct { sender = DirectSender(out: o, stream: g.stream, kbps: kbps, fps: fps) }
        else { guard let s = RTCSender(out: o, stream: g.stream, kbps: kbps, fps: fps) else { throw WireError(.failed, "WebRTC wouldn’t start.") }; sender = s }
    }

    // ScreenCaptureKit doesn't keep the colour it is given, so these must outlive every stream.
    private static let light = CGColor(gray: 0.95, alpha: 1), dark = CGColor(gray: 0.11, alpha: 1)
    private func configuration(_ g: StreamGeometry) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = Int(g.pixels.w); c.height = Int(g.pixels.h)
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(min(max(request.fps, 5), 60)))
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorSpaceName = CGColorSpace.sRGB
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.showsCursor = true; c.ignoreShadowsSingleWindow = true; c.queueDepth = 5; c.scalesToFit = true
        // Fills the corners outside a window's rounded edge, which would otherwise be black.
        c.backgroundColor = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? Self.dark : Self.light
        if request.audio == true, backend.settings.allowAudio { c.capturesAudio = true; c.excludesCurrentProcessAudio = true; c.sampleRate = 48_000; c.channelCount = 2 }
        return c
    }

    private func begin(_ filter: SCContentFilter) async throws {
        awake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated, .latencyCritical], reason: "A DenReach session is showing this Mac")
        let s = SCStream(filter: filter, configuration: configuration(geometry), delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if request.audio == true, backend.settings.allowAudio { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        capture = s
        try await start(s)
        trace("open: capturing")
        // A still window produces no frames. Repeating the last one lets the encoder sharpen text after motion,
        // and gives a late joiner something to decode.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in
            guard let self, let b = self.last, Date().timeIntervalSince(self.lastFrame) > 0.09 else { return }
            self.repeats += 1
            if self.repeats <= 12 || self.repeats % 10 == 0 { self.sender.send(b, revision: self.geometry.revision) }
        }
        t.resume(); repeater = t
        let w = DispatchSource.makeTimerSource(queue: watchQueue)
        w.schedule(deadline: .now() + 0.05, repeating: 0.2)
        w.setEventHandler { [weak self] in self?.watch() }
        w.resume(); watcher = w
        (sender as? RTCSender)?.onReady = { [weak self] in self?.refresh() }
        if let r = sender as? RTCSender { queue.asyncAfter(deadline: .now() + 0.01) { r.offer() } }
    }

    /// macOS can take very long to answer when it is overloaded. Give up before the phone does, and stop a capture that starts too late.
    private func start(_ s: SCStream) async throws {
        do {
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                let once = Once(k)
                s.startCapture { e in
                    let used = once.finish(e.map { .failure($0) } ?? .success(()))
                    if !used, e == nil { s.stopCapture { _ in } }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 10) { once.finish(.failure(WireError(.failed, "macOS took too long to start showing this. Try again."))) }
            }
        } catch { capture = nil; throw error }
    }

    func stop() async {
        let first: Bool = lock.withLock { defer { stopped = true }; return !stopped }
        guard first else { return }
        inject.releaseAll()
        watcher?.cancel(); watcher = nil
        try? await capture?.stopCapture()
        queue.sync { repeater?.cancel(); repeater = nil; last = nil; sender.stop() }
        capture = nil
        if let awake { ProcessInfo.processInfo.endActivity(awake) }
        if !isDisplay { backend.fitter.restore(window: request.target.id) }
    }

    // MARK: Capture

    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { return audio(b) }
        guard type == .screen, let att = (CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              (att[.status] as? Int).flatMap(SCFrameStatus.init) == .complete, let p = CMSampleBufferGetImageBuffer(b) else { return }
        let g = geometry
        // A frame from before a resize would be drawn, and tapped, at the wrong size.
        guard CVPixelBufferGetWidth(p) == Int(g.pixels.w), CVPixelBufferGetHeight(p) == Int(g.pixels.h) else { return }
        // macOS can deliver a still window sixty times a second. Sending those would cost battery and data for nothing.
        if let last, Self.same(last, p) { return }
        last = p; repeats = 0; lastFrame = Date()
        sender.send(p, revision: g.revision)
    }
    private static func same(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        let n = CVPixelBufferGetPlaneCount(a)
        guard n > 0, n == CVPixelBufferGetPlaneCount(b), CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b) else { return false }
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        for i in 0..<n {
            guard let x = CVPixelBufferGetBaseAddressOfPlane(a, i), let y = CVPixelBufferGetBaseAddressOfPlane(b, i) else { return false }
            let ra = CVPixelBufferGetBytesPerRowOfPlane(a, i), rb = CVPixelBufferGetBytesPerRowOfPlane(b, i)
            let used = CVPixelBufferGetWidthOfPlane(a, i) * (i == 0 ? 1 : 2)   // brightness, then pairs of colour
            for r in 0..<CVPixelBufferGetHeightOfPlane(a, i) where memcmp(x + r * ra, y + r * rb, used) != 0 { return false }
        }
        return true
    }
    func stream(_ s: SCStream, didStopWithError e: Error) {
        guard !lock.withLock({ stopped }) else { return }
        out.event(T.streamStop, WireError(.failed, "macOS stopped the capture."))
        Task { await stop() }
    }
    /// 16-bit interleaved stereo at 48 kHz.
    private func audio(_ b: CMSampleBuffer) {
        try? b.withAudioBufferList { list, _ in
            let ch = list.compactMap { $0.mData.map { p in p.assumingMemoryBound(to: Float.self) } }
            guard ch.count == 2 else { return }
            let n = Int(list[0].mDataByteSize) / 4
            var pcm = [Int16](repeating: 0, count: n * 2)
            for i in 0..<n { for c in 0..<2 { pcm[i * 2 + c] = Int16(max(-1, min(1, ch[c][i])) * 32767) } }
            out.audio(pcm.withUnsafeBytes { Data($0) })
        }
    }

    func refresh() { queue.async { [self] in sender.keyframe(); repeats = 0 } }
    func signal(_ s: RTCSignal) async { (sender as? RTCSender)?.signal(s) }

    // MARK: Watching the window

    private func watch() {
        guard !lock.withLock({ stopped }) else { return }
        if backend.state().desktop != .ready { Task { await backend.server?.stateChanged() }; return }
        if isDisplay { return watchFocus(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0, origin: geometry.frame) }
        guard let w = CGWindow.one(request.target.id) else {
            out.event(T.streamStop, WireError(.notFound, "That window has closed."))
            Task { await stop() }
            return
        }
        let old = geometry
        if abs(w.frame.w - old.frame.w) > 0.5 || abs(w.frame.h - old.frame.h) > 0.5 {
            var g = old
            g.revision += 1; g.frame = w.frame; g.pixels = StreamGeometry.pixels(for: w.frame.size, scale: g.scale)
            lock.withLock { _geometry = g }
            inject.releaseAll()
            queue.sync { last = nil }
            capture?.updateConfiguration(configuration(g)) { _ in }
            out.event(T.geometry, g)
        } else if w.frame != old.frame { lock.withLock { _geometry.frame = w.frame } }
        watchFocus(pid: w.pid, origin: w.frame)
        let found = Dialogs.find(pid: w.pid, window: w.ax, stream: old.stream)?.0
        if found?.id != lastDialog { lastDialog = found?.id; out.event(T.dialog, DialogChanged(dialog: found)) }
    }

    private func watchFocus(pid: pid_t, origin o: Rect) {
        guard pid > 0 else { return }
        let e = AXNode(pid: pid).node(kAXFocusedUIElementAttribute)
        var f = Focus(stream: geometry.stream, rect: nil, editable: false, secure: e?.isSecure == true)
        if let e {
            let sel = e.range(kAXSelectedTextRangeAttribute)
            f.editable = f.secure || e.settable(kAXValueAttribute) && sel != nil || [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(e.role)
            // The caret when the app tells us, otherwise the whole control.
            let caret = sel.flatMap { e.bounds(of: CFRange(location: $0.location, length: max($0.length, 1))) ?? e.bounds(of: CFRange(location: max($0.location - 1, 0), length: 1)) }
            if let r = caret ?? e.frame, o.cg.intersects(r.cg) || o.cg.contains(r.cg.origin) { f.rect = Rect(r.x - o.x, r.y - o.y, r.w, r.h) }
        }
        if f != lastFocus { lastFocus = f; out.event(T.focus, f) }
    }

    // MARK: Input

    private var liveFrame: Rect? { isDisplay ? geometry.frame : CGWindow.one(request.target.id)?.frame }

    func input(_ i: Input) async throws {
        let p = try InputRules.resolve(i, geometry: geometry, current: liveFrame)
        guard backend.state().accessibility else { throw WireError(.permission, "Turn on Accessibility for DenReach on the Mac.") }
        let mods = i.mods ?? [], count = min(max(i.count ?? 1, 1), 3)
        // Letting go is always allowed.
        if i.kind == .up, let p { inject.up(i.button ?? .left, p, count: count, mods); return }
        if LocalUser.shared.isActive { inject.releaseAll(); throw WireError(.localUser, "Someone is using the Mac.") }
        switch i.kind {
        case .key:
            guard let k = i.key else { return }
            try await requireKeyFocus()
            try inject.key(k, mods)
        case .move: if let p { inject.move(p, mods) }
        case .down: if let p { try await requireTop(p); inject.down(i.button ?? .left, p, count: count, mods) }
        case .click: if let p { try await requireTop(p); inject.click(i.button ?? .left, p, count: count, mods) }
        case .scroll: if let p, let d = i.delta { try await requireTop(p); inject.scroll(d, at: p, mods) }
        case .up: break
        }
    }

    /// Checks what is under the point right now. Brings the window forward once if something covers it.
    private func requireTop(_ p: Point) async throws {
        if isDisplay { return }
        for attempt in 0..<2 {
            switch HitTest.check(p, target: request.target.id, stack: CGWindow.list().map(\.stacked), receiver: AXNode.receiver(at: p)) {
            case .hit: return
            case .missing: throw WireError(.notFound, "That window isn’t on screen.")
            case .covered:
                if attempt == 0, let w = CGWindow.one(request.target.id) { try await backend.raise(w) }
                else { throw WireError(.covered, "Something is in front of that spot. Open Desktop to see it.") }
            }
        }
    }

    /// Keys go to whatever is active, so make sure that is the window on the phone.
    private func requireKeyFocus() async throws {
        if isDisplay { return }
        for attempt in 0..<2 {
            guard let w = CGWindow.one(request.target.id) else { throw WireError(.notFound, "That window has closed.") }
            let focused = AXNode(pid: w.pid).node(kAXFocusedWindowAttribute)
            let ours = focused?.frame?.isClose(to: w.frame, tolerance: 2) == true && focused?.title == w.title
            let sheet = focused.map { $0.role == kAXSheetRole || $0.bool(kAXModalAttribute) || $0.subrole == kAXDialogSubrole } ?? false
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == w.pid, focused == nil || ours || sheet { return }
            if attempt == 0 { try await backend.raise(w) }
        }
        throw WireError(.covered, "Another window on the Mac has the keyboard.")
    }

    func insert(_ t: InsertText) async throws {
        guard t.stream == geometry.stream, t.revision == geometry.revision else { throw WireError(.stale, "The window changed. Try again.") }
        guard backend.state().accessibility else { throw WireError(.permission, "Turn on Accessibility for DenReach on the Mac.") }
        if LocalUser.shared.isActive { throw WireError(.localUser, "Someone is using the Mac.") }
        let text = PasteRisk.cleaned(t.text)
        guard !text.isEmpty else { return }
        try await requireKeyFocus()
        if !text.contains("\n"), !text.contains("\t"), text.utf16.count < 500 { inject.type(text); return }
        // Typing a newline would press Return, which sends in chat apps. Pasting inserts it. The clipboard is put back.
        try await Pasteboard.borrow(text) { try inject.key("v", [.cmd]) }
    }

    func read(_ r: ReadRequest) async throws -> ReadResult {
        guard !isDisplay else { throw WireError(.unsupported, "Open a window to read its text.") }
        guard let w = CGWindow.one(request.target.id) else { throw WireError(.notFound, "That window has closed.") }
        return try await Reader.read(r, window: w)
    }
    func press(_ p: DialogPress) async throws {
        guard !isDisplay, let w = CGWindow.one(request.target.id) else { throw WireError(.stale, "That window has closed.") }
        if LocalUser.shared.isActive { throw WireError(.localUser, "Someone is using the Mac.") }
        try Dialogs.press(p, pid: w.pid, window: w.ax, stream: geometry.stream)
    }
    func fit(_ size: Size?) async throws {
        guard !isDisplay, let w = CGWindow.one(request.target.id) else { throw WireError(.unsupported, "Only windows can be fitted.") }
        if let size { try backend.fitter.fit(w, to: size) } else { backend.fitter.restore(window: w.id) }
    }
}
