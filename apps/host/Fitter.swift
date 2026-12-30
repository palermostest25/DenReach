import AppKit
import DenReachHostCore
import DenReachProtocol

/// Resizes one window for the phone and puts it back.
final class Fitter: @unchecked Sendable {
    private let journal: FitJournal, allowed: () -> Bool
    init(journal: FitJournal, allowed: @escaping () -> Bool) { self.journal = journal; self.allowed = allowed }

    private static func displays() -> [(UInt32, Rect)] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        return ids.prefix(Int(n)).map { ($0, Rect(CGDisplayBounds($0))) }
    }

    func fit(_ w: CGWindow, to size: Size) throws {
        guard allowed() else { throw WireError(.notAllowed, "Turn on “Fit windows” in DenReach on the Mac.") }
        guard let ax = w.ax, ax.subrole == kAXStandardWindowSubrole, !ax.bool("AXFullScreen"), ax.settable(kAXSizeAttribute), let now = ax.frame,
              let screen = Self.displays().first(where: { $0.1.contains(now.mid) }) else { throw WireError(.unsupported, "This window can’t be resized.") }
        guard size.w.isFinite, size.h.isFinite else { return }
        // Keeps the top-left corner. The app applies its own minimum.
        let want = Size(min(max(size.w, 200), screen.1.w), min(max(size.h, 200), screen.1.y + screen.1.h - now.y))
        var target = now; target.w = want.w; target.h = want.h
        let app = NSRunningApplication(processIdentifier: w.pid)?.bundleIdentifier ?? ""
        try journal.record(.init(window: w.id, pid: w.pid, started: ProcessStart.time(w.pid), app: app, display: screen.0, original: now, applied: target))
        ax.setFrame(position: nil, size: want)
        usleep(150_000)
        guard let got = ax.frame else { return }
        try journal.applied(w.id, got)
        if got.isClose(to: now) { try journal.forget(w.id); throw WireError(.unsupported, "This app keeps its window size.") }
    }

    func restore(window id: UInt32) { if let e = journal.entry(id) { restore(e) } }
    /// After a crash: put back whatever is still exactly as we left it.
    func recover() { journal.entries.forEach(restore) }

    private func restore(_ e: FitJournal.Entry) {
        defer { try? journal.forget(e.window) }
        guard let w = CGWindow.one(e.window), let ax = w.ax else { return }
        let live = FitJournal.Live(pid: w.pid, started: ProcessStart.time(w.pid), app: NSRunningApplication(processIdentifier: w.pid)?.bundleIdentifier ?? "", frame: ax.frame ?? w.frame)
        if case .restore(let r) = FitJournal.decide(e, live: live, displays: Self.displays().map(\.0)) {
            ax.setFrame(position: r.origin, size: r.size)
        }
    }
}

enum Pasteboard {
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"), transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    static func content() throws -> ClipboardContent {
        let p = NSPasteboard.general
        if p.types?.contains(concealed) == true { throw WireError(.secure, "The Mac’s clipboard holds a password.") }
        if let s = p.string(forType: .string) { return ClipboardContent(text: s) }
        if let d = p.data(forType: .png) ?? p.data(forType: .tiff).flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) {
            guard d.count < 12 << 20 else { throw WireError(.tooLarge, "The image is too big to send. Save it as a file instead.") }
            return ClipboardContent(png: d)
        }
        return ClipboardContent()
    }
    static func set(_ c: ClipboardContent) {
        let p = NSPasteboard.general
        p.clearContents()
        if let t = c.text { p.setString(t, forType: .string) } else if let d = c.png { p.setData(d, forType: .png) }
    }
    static func borrow(_ text: String, _ paste: () throws -> Void) async throws {
        let p = NSPasteboard.general
        let saved = (p.pasteboardItems ?? []).map { i in i.types.compactMap { t in i.data(forType: t).map { (t, $0) } } }
        p.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string); item.setData(Data(), forType: transient)
        p.writeObjects([item])
        let mine = p.changeCount
        defer {
            if p.changeCount == mine {   // unless something else was copied meanwhile
                p.clearContents()
                p.writeObjects(saved.map { s in let i = NSPasteboardItem(); for (t, d) in s { i.setData(d, forType: t) }; return i })
            }
        }
        try paste()
        try? await Task.sleep(for: .milliseconds(500))
    }
}
