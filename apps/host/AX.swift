import AppKit
import ApplicationServices
import DenReachHostCore
import DenReachProtocol

/// Thin, typed access to the public Accessibility API.
struct AXNode: Hashable {
    let raw: AXUIElement
    init(_ e: AXUIElement) { raw = e }
    init(pid: pid_t) {
        raw = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(raw, 0.5)   // a hung app must not hang the session
    }

    /// The process that would take a click at a point on the screen.
    static func receiver(at p: Point) -> pid_t? {
        var e: AXUIElement?, pid: pid_t = 0
        let all = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(all, 0.5)
        guard AXUIElementCopyElementAtPosition(all, Float(p.x), Float(p.y), &e) == .success, let e, AXUIElementGetPid(e, &pid) == .success else { return nil }
        return pid
    }

    func value(_ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(raw, a as CFString, &v) == .success ? v : nil
    }
    func string(_ a: String) -> String? { value(a) as? String }
    func bool(_ a: String) -> Bool { value(a) as? Bool ?? false }
    func node(_ a: String) -> AXNode? {
        guard let v = value(a), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXNode(v as! AXUIElement)
    }
    func nodes(_ a: String) -> [AXNode] { (value(a) as? [AXUIElement] ?? []).map(AXNode.init) }
    var children: [AXNode] { nodes(kAXChildrenAttribute) }
    var role: String { string(kAXRoleAttribute) ?? "" }
    var subrole: String { string(kAXSubroleAttribute) ?? "" }
    var title: String { string(kAXTitleAttribute) ?? "" }
    var text: String? { string(kAXValueAttribute) }
    var isSecure: Bool { subrole == kAXSecureTextFieldSubrole }

    private func ax<V: BitwiseCopyable>(_ a: String, _ t: AXValueType, _ zero: V) -> V? {
        guard let v = value(a), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var out = zero
        return AXValueGetValue(v as! AXValue, t, &out) ? out : nil
    }
    var frame: Rect? {
        guard let p = ax(kAXPositionAttribute, .cgPoint, CGPoint.zero), let s = ax(kAXSizeAttribute, .cgSize, CGSize.zero) else { return nil }
        return Rect(p.x, p.y, s.width, s.height)
    }
    func range(_ a: String) -> CFRange? { ax(a, .cfRange, CFRange()) }

    func parameterized(_ a: String, _ r: CFRange) -> CFTypeRef? {
        var r = r, out: CFTypeRef?
        guard let p = AXValueCreate(.cfRange, &r) else { return nil }
        return AXUIElementCopyParameterizedAttributeValue(raw, a as CFString, p, &out) == .success ? out : nil
    }
    func bounds(of r: CFRange) -> Rect? {
        guard let v = parameterized(kAXBoundsForRangeParameterizedAttribute, r), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var b = CGRect.zero
        guard AXValueGetValue(v as! AXValue, .cgRect, &b), b.height > 0 else { return nil }
        return Rect(b)
    }

    func settable(_ a: String) -> Bool {
        var s: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(raw, a as CFString, &s) == .success && s.boolValue
    }
    @discardableResult func set(_ a: String, _ v: CFTypeRef) -> Bool { AXUIElementSetAttributeValue(raw, a as CFString, v) == .success }
    @discardableResult func setFrame(position: Point?, size: Size?) -> Bool {
        var ok = true
        if let p = position { var c = CGPoint(x: p.x, y: p.y); ok = set(kAXPositionAttribute, AXValueCreate(.cgPoint, &c)!) && ok }
        if let s = size { var c = CGSize(width: s.w, height: s.h); ok = set(kAXSizeAttribute, AXValueCreate(.cgSize, &c)!) && ok }
        return ok
    }
    @discardableResult func perform(_ a: String) -> Bool { AXUIElementPerformAction(raw, a as CFString) == .success }

    /// Walks down in reading order, within limits. `visit` returns whether to go into the children.
    func walk(maxNodes: Int = 3000, deadline: Date = Date(timeIntervalSinceNow: 1.5), _ visit: (AXNode, Int) -> Bool) {
        var stack: [(AXNode, Int)] = [(self, 0)], n = 0
        while let (e, d) = stack.popLast(), n < maxNodes, Date() < deadline {
            n += 1
            if visit(e, d), d < 60 { for c in e.children.reversed() { stack.append((c, d + 1)) } }
        }
    }
}

extension Rect {
    init(_ r: CGRect) { self.init(r.origin.x, r.origin.y, r.width, r.height) }
    var cg: CGRect { CGRect(x: x, y: y, width: w, height: h) }
}

/// The window server's list, front to back.
struct CGWindow {
    var id: UInt32, pid: pid_t, layer: Int, alpha: Double, frame: Rect, owner: String, title: String, onScreen: Bool

    static func list(onScreenOnly: Bool = true) -> [CGWindow] {
        let o: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly] : [.optionAll]
        return (CGWindowListCopyWindowInfo(o, kCGNullWindowID) as? [[String: Any]] ?? []).compactMap(CGWindow.init)
    }
    static func one(_ id: UInt32) -> CGWindow? {
        (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first.flatMap(CGWindow.init)
    }
    private init?(_ d: [String: Any]) {
        guard let id = d[kCGWindowNumber as String] as? UInt32, let pid = d[kCGWindowOwnerPID as String] as? pid_t,
              let b = d[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b) else { return nil }
        self.id = id; self.pid = pid; frame = Rect(r)
        layer = d[kCGWindowLayer as String] as? Int ?? 0
        alpha = d[kCGWindowAlpha as String] as? Double ?? 1
        owner = d[kCGWindowOwnerName as String] as? String ?? ""
        title = d[kCGWindowName as String] as? String ?? ""
        onScreen = d[kCGWindowIsOnscreen as String] as? Bool ?? false
    }
    var stacked: StackedWindow {
        // The window server draws the pointer and other overlays itself; they never take clicks.
        StackedWindow(id: id, pid: pid, layer: layer, alpha: alpha, frame: frame, passive: owner == "Window Server")
    }

    /// The matching Accessibility window. There is no public link between the two, so an ambiguous match is no match.
    var ax: AXNode? {
        let c = AXNode(pid: pid).nodes(kAXWindowsAttribute).filter { $0.frame?.isClose(to: frame, tolerance: 2) == true }
        if c.count == 1 { return c[0] }
        let t = c.filter { $0.title == title }
        return t.count == 1 ? t[0] : nil
    }
}

enum ProcessStart {
    static func time(_ pid: pid_t) -> Double {
        var i = kinfo_proc(), n = MemoryLayout<kinfo_proc>.stride, mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &i, &n, nil, 0) == 0, n > 0 else { return 0 }
        let t = i.kp_proc.p_starttime
        return Double(t.tv_sec) + Double(t.tv_usec) / 1e6
    }
}
