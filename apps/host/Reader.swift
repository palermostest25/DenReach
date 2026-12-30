import AppKit
import Carbon.HIToolbox
import CryptoKit
import DenReachProtocol
import ScreenCaptureKit
import Vision

/// Reads only what is selected or on screen, and never near a password field.
enum Reader {
    static func read(_ r: ReadRequest, window w: CGWindow) async throws -> ReadResult {
        guard AXIsProcessTrusted(), let root = w.ax else { throw WireError(.unsupported, "DenReach can’t tell what this window contains.") }
        let app = AXNode(pid: w.pid)
        // Asks Electron apps to publish their text. Documented by Electron; others ignore it.
        app.set("AXManualAccessibility", kCFBooleanTrue)
        let focused = app.node(kAXFocusedUIElementAttribute)
        if focused?.isSecure == true { throw WireError(.secure, "A password field is active.") }
        switch r.source {
        case .selection:
            guard let t = focused?.string(kAXSelectedTextAttribute), !t.isEmpty else { throw WireError(.notFound, "Nothing is selected.") }
            return ReadResult(source: .accessibility, text: t, monospaced: focused.map(isMono) ?? false, partial: false)
        case .visible: return try visible(root, focused: focused, window: w)
        case .ocr: return try await ocr(root, window: w, region: r.region ?? Rect(0, 0, w.frame.w, w.frame.h))
        }
    }

    private static func visible(_ root: AXNode, focused: AXNode?, window w: CGWindow) throws -> ReadResult {
        func area(_ e: AXNode) -> ReadResult? {
            guard e.role == kAXTextAreaRole, let v = e.range(kAXVisibleCharacterRangeAttribute), v.length > 0, v.length < 200_000,
                  let s = e.parameterized(kAXStringForRangeParameterizedAttribute, v) as? String,
                  !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let total = e.value(kAXNumberOfCharactersAttribute) as? Int ?? 0
            return ReadResult(source: .accessibility, text: s, monospaced: isMono(e), partial: total > v.length)
        }
        // A web app's composer is a text area too; there the page is what's worth reading.
        var web: AXNode?, areas: [(AXNode, Double)] = []
        root.walk(maxNodes: 1500, deadline: Date(timeIntervalSinceNow: 1)) { e, _ in
            let role = e.role
            if role == "AXWebArea" { if web == nil { web = e }; return false }
            if role == kAXTextAreaRole, let f = e.frame { areas.append((e, f.w * f.h)); return false }
            return !e.isSecure
        }
        if web == nil {
            if let f = focused, areas.contains(where: { $0.0 == f }), let r = area(f) { return r }
            for (e, _) in areas.sorted(by: { $0.1 > $1.1 }) { if let r = area(e) { return r } }
        }
        return try collect(web ?? root, window: w)
    }

    /// Joins the pieces of text inside the window, keeping those on one line together.
    private static func collect(_ root: AXNode, window w: CGWindow) throws -> ReadResult {
        var out = "", last: Rect?, partial = false
        root.walk { e, _ in
            if e.isSecure { return false }
            let role = e.role
            guard let f = e.frame, f.w > 0, f.h > 0 else { return role != kAXStaticTextRole }
            if f.y + f.h < w.frame.y || f.y > w.frame.y + w.frame.h { partial = true; return false }
            guard role == kAXStaticTextRole || role == kAXTextFieldRole || role == kAXTextAreaRole else { return true }
            guard let t = e.text, !t.isEmpty else { return true }
            if let l = last { out += abs(l.y - f.y) < min(l.h, f.h) / 2 ? (f.x - (l.x + l.w) > 3 ? " " : "") : (f.y - (l.y + l.h) > f.h * 0.6 ? "\n\n" : "\n") }
            out += t; last = f
            return false
        }
        guard !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw WireError(.unsupported, "This app doesn’t share its text.") }
        return ReadResult(source: .accessibility, text: out, monospaced: false, partial: partial)
    }

    private static func isMono(_ e: AXNode) -> Bool {
        let r = e.range(kAXVisibleCharacterRangeAttribute) ?? CFRange(location: 0, length: 1)
        guard r.length > 0, let v = e.parameterized(kAXAttributedStringForRangeParameterizedAttribute, CFRange(location: r.location, length: 1)),
              let s = v as? NSAttributedString, s.length > 0,
              let font = s.attribute(.init("AXFont"), at: 0, effectiveRange: nil) as? [String: Any], let name = font["AXFontName"] as? String else { return false }
        return NSFont(name: name, size: 12)?.isFixedPitch ?? name.localizedCaseInsensitiveContains("mono")
    }

    static func hasSecureField(_ root: AXNode, in region: Rect) -> Bool {
        var found = false
        root.walk { e, _ in
            if e.isSecure, let f = e.frame, f.cg.intersects(region.cg) { found = true }
            return !found
        }
        return found
    }

    private static func ocr(_ root: AXNode, window w: CGWindow, region: Rect) async throws -> ReadResult {
        let global = Rect(w.frame.x + region.x, w.frame.y + region.y, region.w, region.h)
        if IsSecureEventInputEnabled() || hasSecureField(root, in: global) { throw WireError(.secure, "There’s a password field in view.") }
        let c = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard let sw = c.windows.first(where: { $0.windowID == w.id }) else { throw WireError(.notFound, "That window has closed.") }
        let f = SCContentFilter(desktopIndependentWindow: sw), cfg = SCStreamConfiguration(), k = Double(f.pointPixelScale)
        cfg.width = Int(w.frame.w * k); cfg.height = Int(w.frame.h * k); cfg.showsCursor = false; cfg.ignoreShadowsSingleWindow = true
        let full = try await SCScreenshotManager.captureImage(contentFilter: f, configuration: cfg)
        guard let img = full.cropping(to: CGRect(x: region.x * k, y: region.y * k, width: region.w * k, height: region.h * k)) else { throw WireError(.failed, "Nothing to read there.") }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate; req.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: img).perform([req])
        let lines = (req.results ?? []).compactMap { o in o.topCandidates(1).first.map { (o.boundingBox, $0.string) } }
        guard !lines.isEmpty else { throw WireError(.notFound, "No text was found there.") }
        return ReadResult(source: .ocr, text: layout(lines), monospaced: true, partial: false)
    }

    /// Puts recognised pieces back in rows, with indentation estimated from their position.
    static func layout(_ pieces: [(CGRect, String)]) -> String {
        let widths = pieces.filter { $0.1.count > 3 }.map { $0.0.width / Double($0.1.count) }.sorted()
        let ch = widths.isEmpty ? 0.01 : widths[widths.count / 2]
        let left = pieces.map(\.0.minX).min() ?? 0
        var rows: [[(CGRect, String)]] = []
        for p in pieces.sorted(by: { $0.0.midY > $1.0.midY }) {
            if let l = rows.last?.first, abs(l.0.midY - p.0.midY) < min(l.0.height, p.0.height) / 2 { rows[rows.count - 1].append(p) } else { rows.append([p]) }
        }
        return rows.map { row in
            var s = ""
            for (b, t) in row.sorted(by: { $0.0.minX < $1.0.minX }) {
                let col = Int(((b.minX - left) / ch).rounded())
                s += String(repeating: " ", count: max(col - s.count, s.isEmpty ? 0 : 1)) + t
            }
            return s
        }.joined(separator: "\n")
    }
}

/// Finds ordinary app dialogs that can be shown faithfully as text and buttons.
enum Dialogs {
    static func find(pid: pid_t, window: AXNode?, stream: Int) -> (Dialog, [AXNode])? {
        let app = AXNode(pid: pid)
        var candidates = window?.children.filter { $0.role == kAXSheetRole } ?? []
        candidates += app.nodes(kAXWindowsAttribute).filter { $0.bool(kAXModalAttribute) || $0.subrole == kAXDialogSubrole || $0.subrole == kAXSystemDialogSubrole }
        for d in candidates { if let r = describe(d, pid: pid, stream: stream) { return r } }
        return nil
    }

    private static func describe(_ d: AXNode, pid: pid_t, stream: Int) -> (Dialog, [AXNode])? {
        var texts: [String] = [], buttons: [AXNode] = [], plain = true
        d.walk(maxNodes: 80, deadline: Date(timeIntervalSinceNow: 0.3)) { e, _ in
            switch e.role {
            case kAXStaticTextRole: if let t = e.text, !t.isEmpty { texts.append(t) }; return false
            case kAXButtonRole:
                if [kAXCloseButtonSubrole, kAXMinimizeButtonSubrole, kAXZoomButtonSubrole, kAXFullScreenButtonSubrole].contains(e.subrole) { return false }
                buttons.append(e); return false
            // AppleScript puts its message in a text area nobody can edit. That is still just a message.
            case kAXTextAreaRole where !e.settable(kAXValueAttribute): if let t = e.text, !t.isEmpty { texts.append(t) }; return false
            // Anything to fill in or choose means a title and buttons wouldn't tell the whole story.
            case kAXTextFieldRole, kAXTextAreaRole, kAXPopUpButtonRole, kAXComboBoxRole, kAXTableRole, kAXOutlineRole, kAXBrowserRole, "AXWebArea": plain = false; return false
            default: return true
            }
        }
        guard plain, !texts.isEmpty, (1...4).contains(buttons.count), buttons.allSatisfy({ !$0.title.isEmpty }) else { return nil }
        let def = d.node(kAXDefaultButtonAttribute), cancel = d.node(kAXCancelButtonAttribute)
        let shown = buttons.enumerated().filter { $0.element.bool(kAXEnabledAttribute) }
        let key = "\(pid)|\(ProcessStart.time(pid))|\(CFHash(d.raw))|\(texts)|\(shown.map { "\($0.offset)\($0.element.title)" })"
        let id = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let dialog = Dialog(id: id, stream: stream, title: texts[0], message: texts.dropFirst().joined(separator: "\n"),
                            buttons: shown.map { .init(id: $0.offset, title: $0.element.title, isDefault: $0.element == def, isCancel: $0.element == cancel) })
        return (dialog, buttons)
    }

    /// Looks the dialog up again right before pressing. Any difference and nothing is pressed.
    static func press(_ p: DialogPress, pid: pid_t, window: AXNode?, stream: Int) throws {
        guard let (d, buttons) = find(pid: pid, window: window, stream: stream), d.id == p.dialog, d.buttons.contains(where: { $0.id == p.button }) else {
            throw WireError(.stale, "That dialog has changed.")
        }
        guard buttons[p.button].perform(kAXPressAction) else { throw WireError(.failed, "The Mac couldn’t press that button.") }
    }
}
