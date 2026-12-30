import AppKit
import Carbon.HIToolbox
import DenReachHostCore
import DenReachProtocol

/// Posts input as if from a mouse and keyboard, and always lets go of what it holds.
final class Injector: @unchecked Sendable {
    /// Marks our own events, so they aren't mistaken for the person at the Mac.
    static let tag: Int64 = 0x44_52_45_41
    private let source = CGEventSource(stateID: .privateState)
    private var held = HeldButtons()

    private func post(_ e: CGEvent?, _ mods: [Modifier] = []) {
        guard let e else { return }
        e.setIntegerValueField(.eventSourceUserData, value: Self.tag)
        e.flags = CGEventFlags(mods.map { [.cmd: .maskCommand, .opt: .maskAlternate, .ctrl: .maskControl, .shift: .maskShift][$0]! })
        e.post(tap: .cghidEventTap)
    }
    private static func types(_ b: Input.Button) -> (CGMouseButton, down: CGEventType, up: CGEventType, drag: CGEventType) {
        switch b {
        case .left: (.left, .leftMouseDown, .leftMouseUp, .leftMouseDragged)
        case .right: (.right, .rightMouseDown, .rightMouseUp, .rightMouseDragged)
        case .middle: (.center, .otherMouseDown, .otherMouseUp, .otherMouseDragged)
        }
    }
    private func mouse(_ t: CGEventType, _ p: Point, _ b: CGMouseButton, count: Int = 1, _ mods: [Modifier]) {
        let e = CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: CGPoint(x: p.x, y: p.y), mouseButton: b)
        e?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        post(e, mods)
    }

    var isDragging: Bool { !held.isEmpty }

    func move(_ p: Point, _ mods: [Modifier]) {
        if let b = held.dragging { let t = Self.types(b); held.moved(to: p); mouse(t.drag, p, t.0, mods) } else { mouse(.mouseMoved, p, .left, mods) }
    }
    func down(_ b: Input.Button, _ p: Point, count: Int, _ mods: [Modifier]) { held.down(b, at: p); let t = Self.types(b); mouse(t.down, p, t.0, count: count, mods) }
    func up(_ b: Input.Button, _ p: Point, count: Int, _ mods: [Modifier]) { guard held.up(b) else { return }; let t = Self.types(b); mouse(t.up, p, t.0, count: count, mods) }
    func click(_ b: Input.Button, _ p: Point, count: Int, _ mods: [Modifier]) {
        move(p, mods)
        // One call per tap: the phone sends count 2 for the second tap, as a mouse would.
        down(b, p, count: count, mods); up(b, p, count: count, mods)
    }
    func scroll(_ d: Point, at p: Point, _ mods: [Modifier]) {
        move(p, mods)
        let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(d.y.clamped(2000)), wheel2: Int32(d.x.clamped(2000)), wheel3: 0)
        e?.location = CGPoint(x: p.x, y: p.y)
        post(e, mods)
    }
    func releaseAll() { for (b, p) in held.drain() { let t = Self.types(b); mouse(t.up, p, t.0, []) } }

    // MARK: Keys

    func key(_ name: String, _ mods: [Modifier]) throws {
        guard let (code, shift) = Self.code(name) else { throw WireError(.unsupported, "The Mac’s keyboard layout has no “\(name)” key.") }
        var m = mods
        if shift, !m.contains(.shift) { m.append(.shift) }
        // Down and up together, so no key is ever left held.
        for d in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: d)
            post(e, m)
        }
    }

    func type(_ text: String) {
        // Whole characters only: splitting an emoji would type rubbish.
        var chunk: [UniChar] = []
        func flush() {
            guard !chunk.isEmpty else { return }
            for d in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: d)
                e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                post(e)
            }
            chunk = []
            usleep(3000)
        }
        for c in text { let u = Array(String(c).utf16); if chunk.count + u.count > 18 { flush() }; chunk += u }
        flush()
    }

    private static let named: [String: Int] = [
        "return": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "delete": kVK_Delete, "escape": kVK_Escape, "forwardDelete": kVK_ForwardDelete,
        "home": kVK_Home, "end": kVK_End, "pageUp": kVK_PageUp, "pageDown": kVK_PageDown, "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
    ]
    /// Characters depend on the Mac's keyboard layout, so ⌘Z is right on AZERTY too.
    private static func code(_ name: String) -> (CGKeyCode, Bool)? {
        if let c = named[name] { return (CGKeyCode(c), false) }
        return DispatchQueue.main.sync {   // text input sources are main-thread only
            guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
                  let p = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return nil }
            let data = Unmanaged<CFData>.fromOpaque(p).takeUnretainedValue() as Data
            return data.withUnsafeBytes { raw in
                let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!
                for shift in [false, true] {
                    for k in UInt16(0)..<51 {
                        var dead: UInt32 = 0, n = 0, buf = [UniChar](repeating: 0, count: 4)
                        UCKeyTranslate(layout, k, UInt16(kUCKeyActionDown), shift ? UInt32(shiftKey >> 8) : 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &n, &buf)
                        if n > 0, String(utf16CodeUnits: buf, count: n) == name { return (k, shift) }
                    }
                }
                return nil
            }
        }
    }
}

extension Double { func clamped(_ m: Double) -> Double { isFinite ? Swift.min(Swift.max(self, -m), m) : 0 } }

/// Notices the person at the Mac using the mouse or keyboard. They always come first.
final class LocalUser: @unchecked Sendable {
    static let shared = LocalUser()
    private let lock = NSLock()
    private var last = Date.distantPast
    private var monitors: [Any] = []
    var isActive: Bool { lock.withLock { Date().timeIntervalSince(last) < 1.5 } }
    func start() {
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel, .keyDown]
        let seen: (NSEvent) -> Void = { [self] e in
            if e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Injector.tag { lock.withLock { last = Date() } }
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: seen) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { seen($0); return $0 }) { monitors.append(m) }
    }
}
