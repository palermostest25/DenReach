// Records what macOS lets a signed-in user's process capture and control, awake, display-asleep and locked.
import AppKit
import ApplicationServices
import ScreenCaptureKit

func state() -> String {
    let d = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
    let locked = d["CGSSessionScreenIsLocked"] as? Bool ?? false
    return "locked=\(locked) onConsole=\(d["kCGSSessionOnConsoleKey"] ?? "?") displayAsleep=\(CGDisplayIsAsleep(CGMainDisplayID()))"
}
@MainActor func probe(_ label: String) async {
    print("== \(label): \(state()) capturePreflight=\(CGPreflightScreenCaptureAccess()) ax=\(AXIsProcessTrusted()) post=\(CGPreflightPostEventAccess())")
    do {
        let c = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        print("displays", c.displays.map { "\($0.displayID) \($0.frame)" })
        let named = c.windows.filter { ($0.title ?? "") != "" && $0.windowLayer == 0 }
        print("windows", named.prefix(12).map { "\($0.owningApplication?.applicationName ?? "?"):\($0.title ?? ""):\($0.frame)" })
        if let w = named.first(where: { $0.owningApplication?.bundleIdentifier == "com.apple.TextEdit" }) {
            let f = SCContentFilter(desktopIndependentWindow: w)
            let cfg = SCStreamConfiguration()
            cfg.width = Int(w.frame.width * CGFloat(f.pointPixelScale)); cfg.height = Int(w.frame.height * CGFloat(f.pointPixelScale))
            let img = try await SCScreenshotManager.captureImage(contentFilter: f, configuration: cfg)
            let rep = NSBitmapImageRep(cgImage: img)
            try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "probe-window-\(label).png"))
            print("window image", img.width, img.height, "scale", f.pointPixelScale)
        }
        if let d = c.displays.first {
            let img = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: d, excludingWindows: []), configuration: SCStreamConfiguration())
            try NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "probe-display-\(label).png"))
            print("display image", img.width, img.height)
        }
    } catch { print("capture error:", error) }
    if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").first {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        var v: CFTypeRef?
        let r = AXUIElementCopyAttributeValue(ax, kAXFocusedUIElementAttribute as CFString, &v)
        print("AX focused:", r.rawValue)
        if let v { var t: CFTypeRef?; _ = AXUIElementCopyAttributeValue(v as! AXUIElement, kAXValueAttribute as CFString, &t); print("AX text length:", (t as? String)?.count ?? -1) }
    }
}
await probe(CommandLine.arguments.dropFirst().first ?? "awake")
