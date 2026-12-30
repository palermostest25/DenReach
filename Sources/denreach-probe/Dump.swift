#if os(macOS)
import AppKit
import ApplicationServices

private func get(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
}
private func text(_ e: AXUIElement, _ a: String) -> String {
    guard let v = get(e, a) else { return "-" }
    return String("\(v)".prefix(40))
}
private func show(_ e: AXUIElement, _ depth: Int) {
    if depth > 6 { return }
    let indent = String(repeating: "  ", count: depth)
    print(indent + text(e, kAXRoleAttribute), text(e, kAXSubroleAttribute), "modal=" + text(e, kAXModalAttribute), "title=" + text(e, kAXTitleAttribute), "value=" + text(e, kAXValueAttribute))
    let children = get(e, kAXChildrenAttribute) as? [AXUIElement] ?? []
    for c in children.prefix(12) { show(c, depth + 1) }
}

/// Shows what Accessibility says about an app's windows, to explain a failed check. Used with this tool's own test windows.
func dumpWindows(_ app: String) {
    guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: app).first?.processIdentifier else { return print("not running") }
    let windows = get(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
    print("trusted \(AXIsProcessTrusted()), \(windows.count) windows")
    for w in windows { show(w, 0) }
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list.prefix(12) {
        let owner = w["kCGWindowOwnerName"] as? String ?? "", layer = w["kCGWindowLayer"] as? Int ?? 0, name = w["kCGWindowName"] as? String ?? ""
        print("on screen:", owner, layer, name)
    }
}
#else
func dumpWindows(_ app: String) {}
#endif
