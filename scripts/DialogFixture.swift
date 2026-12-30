// A tiny app for scripts/mac-e2e.sh: one window that keeps showing an ordinary alert, and says in its title which button was pressed.
import AppKit

final class Fixture: NSObject, NSApplicationDelegate {
    let window = NSWindow(contentRect: NSRect(x: 120, y: 200, width: 420, height: 260), styleMask: [.titled, .closable], backing: .buffered, defer: false)
    func applicationDidFinishLaunching(_ n: Notification) {
        window.title = "Dialog fixture"; window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        // Shown when asked, so the test can have the window open first.
        signal(SIGUSR1, SIG_IGN)
        source.setEventHandler { [self] in ask() }; source.resume()
    }
    let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    func ask() {
        let a = NSAlert(); a.messageText = "Delete the draft?"; a.informativeText = "This can’t be undone."
        a.addButton(withTitle: "Keep"); a.addButton(withTitle: "Delete")
        a.beginSheetModal(for: window) { r in self.window.title = r == .alertFirstButtonReturn ? "Pressed Keep" : "Pressed Delete" }
    }
}
let delegate = Fixture()
NSApplication.shared.setActivationPolicy(.regular); NSApp.delegate = delegate; NSApp.run()
