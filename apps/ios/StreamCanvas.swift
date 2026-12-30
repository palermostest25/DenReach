import DenReachProtocol
import SwiftUI
import UIKit

/// The Mac's picture, the gestures on it, and the keyboard.
struct StreamCanvas: UIViewRepresentable {
    @ObservedObject var session: SessionModel
    @Binding var typing: Bool
    @Binding var mods: Set<Modifier>
    var compose: () -> Void

    func makeUIView(context: Context) -> CanvasView { let v = CanvasView(session: session); update(v); return v }
    func updateUIView(_ v: CanvasView, context: Context) { update(v) }
    private func update(_ v: CanvasView) {
        v.place(session.viewport)
        v.accessibilityLabel = session.title + " on your Mac"
        v.accessibilityIdentifier = "stream-" + session.transport.rawValue
        #if DEBUG
        session.player.onTrace = { [weak v] in v?.accessibilityValue = $0 }
        v.accessibilityValue = session.player.trace
        #endif
        v.mods = mods
        v.onMods = { m in if m != mods { mods = m } }
        v.onTyping = { t in if t != typing { typing = t } }
        v.onCompose = compose
        if typing, !v.showsKeyboard { v.showsKeyboard = true; DispatchQueue.main.async { v.reloadInputViews(); v.becomeFirstResponder() } }
        if !typing, v.showsKeyboard { v.showsKeyboard = false; DispatchQueue.main.async { v.reloadInputViews() } }
    }
}

final class CanvasView: UIView, UIKeyInput, UIGestureRecognizerDelegate {
    let session: SessionModel
    var mods: Set<Modifier> = [] { didSet { if mods != oldValue { bar.update(mods) } } }
    var onMods: (Set<Modifier>) -> Void = { _ in }, onTyping: (Bool) -> Void = { _ in }, onCompose: () -> Void = {}
    var showsKeyboard = false
    private lazy var bar = KeyBar(self)
    private var lastTap = (Date.distantPast, CGPoint.zero, 0)
    private var repeating: [UIKeyboardHIDUsage: Task<Void, Never>] = [:]
    private let click = UIImpactFeedbackGenerator(style: .light)

    init(session: SessionModel) {
        self.session = session
        super.init(frame: .zero)
        clipsToBounds = true; backgroundColor = .secondarySystemBackground; isMultipleTouchEnabled = true
        addSubview(session.player.view)
        isAccessibilityElement = true; accessibilityTraits = .allowsDirectInteraction
        accessibilityHint = "Use Read to hear the text in this window."
        func add(_ g: UIGestureRecognizer) { g.delegate = self; addGestureRecognizer(g) }
        let fingers = [NSNumber(value: UITouch.TouchType.direct.rawValue), NSNumber(value: UITouch.TouchType.pencil.rawValue)], mouse = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        add(UITapGestureRecognizer(target: self, action: #selector(tap)))
        let two = UITapGestureRecognizer(target: self, action: #selector(secondary)); two.numberOfTouchesRequired = 2; two.allowedTouchTypes = fingers; add(two)
        let right = UITapGestureRecognizer(target: self, action: #selector(secondary)); right.buttonMaskRequired = .secondary; right.allowedTouchTypes = mouse; add(right)
        let one = UIPanGestureRecognizer(target: self, action: #selector(panOne)); one.maximumNumberOfTouches = 1; one.allowedTouchTypes = fingers; add(one)
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(panTwo)); scroll.minimumNumberOfTouches = 2; scroll.maximumNumberOfTouches = 2; scroll.allowedScrollTypesMask = .all; scroll.allowedTouchTypes = fingers; add(scroll)
        add(UIPinchGestureRecognizer(target: self, action: #selector(pinch)))
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(hold)); hold.allowedTouchTypes = fingers
        let d = UserDefaults.standard.double(forKey: "holdDelay"); hold.minimumPressDuration = d > 0 ? d : 0.45; add(hold)
        let drag = UILongPressGestureRecognizer(target: self, action: #selector(mouseDrag)); drag.minimumPressDuration = 0; drag.allowedTouchTypes = mouse; add(drag)
        aim.minimumPressDuration = 0; add(aim)
        add(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
        // Hardware keys work without showing the software keyboard.
        DispatchQueue.main.async { [weak self] in self?.becomeFirstResponder() }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = bounds.size
        DispatchQueue.main.async { [session] in session.resized(s) }
    }
    func place(_ v: Viewport?) {
        guard let v else { return }
        session.player.view.frame = CGRect(x: -v.origin.x * v.scale, y: -v.origin.y * v.scale, width: v.content.w * v.scale, height: v.content.h * v.scale)
    }

    // MARK: Gestures

    private lazy var aim = UILongPressGestureRecognizer(target: self, action: #selector(aiming))
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { (g === aim) == session.precise || g is UIHoverGestureRecognizer }
    @objc private func aiming(_ g: UILongPressGestureRecognizer) {
        session.lens(g.location(in: self), began: g.state == .began, ended: g.state == .ended, cancelled: g.state == .cancelled || g.state == .failed)
    }

    func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool {
        a is UIPinchGestureRecognizer && b is UIPanGestureRecognizer || a is UIPanGestureRecognizer && b is UIPinchGestureRecognizer || a is UIHoverGestureRecognizer || b is UIHoverGestureRecognizer
    }
    private var taken: [Modifier] { defer { if !mods.isEmpty { onMods([]) } }; return Array(mods) }

    @objc private func tap(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        if g.view == nil || mouseDown { return }
        // The first tap acts at once. A quick second one in the same place is sent as a double click.
        let again = Date().timeIntervalSince(lastTap.0) < 0.35 && hypot(p.x - lastTap.1.x, p.y - lastTap.1.y) < 24
        let n = again ? min(lastTap.2 + 1, 3) : 1
        lastTap = (Date(), p, n)
        click.impactOccurred()
        session.click(p, count: n, mods: taken)
    }
    @objc private func secondary(_ g: UITapGestureRecognizer) { click.impactOccurred(); session.click(g.location(in: self), button: .right, mods: taken) }
    @objc private func panOne(_ g: UIPanGestureRecognizer) {
        let d = g.translation(in: self); g.setTranslation(.zero, in: self)
        if session.trackpad { session.moveCursor(d) } else if session.canPan { session.pan(d) } else { session.scroll(d, at: g.location(in: self)) }
    }
    @objc private func panTwo(_ g: UIPanGestureRecognizer) {
        let d = g.translation(in: self); g.setTranslation(.zero, in: self)
        if !zooming { session.scroll(d, at: g.location(in: self)) }
    }
    private var zooming = false
    @objc private func pinch(_ g: UIPinchGestureRecognizer) {
        if g.state == .began { zooming = false }
        // A little spread while scrolling with two fingers isn't a zoom.
        if !zooming, abs(g.scale - 1) > 0.08 { zooming = true; g.scale = 1 }
        if zooming { session.zoom(g.scale, at: g.location(in: self), done: g.state == .ended); g.scale = 1 }
        if g.state == .ended || g.state == .cancelled { zooming = false }
    }
    private var holdLast = CGPoint.zero
    @objc private func hold(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began: UIImpactFeedbackGenerator(style: .medium).impactOccurred(); holdLast = p; session.drag(.down, p)
        case .changed: if session.trackpad { session.moveCursor(CGPoint(x: p.x - holdLast.x, y: p.y - holdLast.y)); holdLast = p } else { session.drag(.move, p) }
        default: session.drag(.up, p)
        }
    }
    private var mouseDown = false
    @objc private func mouseDrag(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began:
            if g.buttonMask.contains(.secondary) { return }
            mouseDown = true; session.drag(.down, p)
        case .changed: if mouseDown { session.drag(.move, p) }
        default: if mouseDown { mouseDown = false; session.drag(.up, p) }
        }
    }
    @objc private func hover(_ g: UIHoverGestureRecognizer) { if g.state == .changed { session.hover(g.location(in: self)) } }

    // MARK: Software keyboard. Plain keys only: no correction, no smart quotes, no added spaces.

    override var canBecomeFirstResponder: Bool { true }
    override var inputView: UIView? { showsKeyboard ? nil : UIView() }
    override var inputAccessoryView: UIView? { showsKeyboard ? bar : nil }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
    var smartDashesType: UITextSmartDashesType { get { .no } set {} }
    var smartInsertDeleteType: UITextSmartInsertDeleteType { get { .no } set {} }
    func insertText(_ t: String) {
        if t == "\n" { press("return") } else if t == "\t" { press("tab") }
        else if !mods.isDisjoint(with: [.cmd, .ctrl, .opt]), t.count == 1 { press(t.lowercased()) }
        else { session.type(mods.contains(.shift) ? t.uppercased() : t); if !mods.isEmpty { onMods([]) } }
    }
    func deleteBackward() { press("delete") }
    func press(_ k: String, _ extra: [Modifier] = []) { session.key(k, taken + extra) }

    // MARK: Hardware keyboard

    private static let special: [UIKeyboardHIDUsage: String] = [
        .keyboardReturnOrEnter: "return", .keypadEnter: "return", .keyboardTab: "tab", .keyboardDeleteOrBackspace: "delete", .keyboardDeleteForward: "forwardDelete", .keyboardEscape: "escape",
        .keyboardLeftArrow: "left", .keyboardRightArrow: "right", .keyboardUpArrow: "up", .keyboardDownArrow: "down", .keyboardHome: "home", .keyboardEnd: "end", .keyboardPageUp: "pageUp", .keyboardPageDown: "pageDown",
        .keyboardF1: "f1", .keyboardF2: "f2", .keyboardF3: "f3", .keyboardF4: "f4", .keyboardF5: "f5", .keyboardF6: "f6", .keyboardF7: "f7", .keyboardF8: "f8", .keyboardF9: "f9", .keyboardF10: "f10", .keyboardF11: "f11", .keyboardF12: "f12",
    ]
    override func pressesBegan(_ ps: Set<UIPress>, with e: UIPressesEvent?) {
        var rest = ps
        for p in ps {
            guard let k = p.key else { continue }
            var m: [Modifier] = []
            for (f, v) in [(UIKeyModifierFlags.command, Modifier.cmd), (.alternate, .opt), (.control, .ctrl), (.shift, .shift)] where k.modifierFlags.contains(f) { m.append(v) }
            if let n = Self.special[k.keyCode] {
                rest.remove(p); session.key(n, m)
                repeating[k.keyCode]?.cancel()
                repeating[k.keyCode] = Task { [session] in
                    try? await Task.sleep(for: .milliseconds(400))
                    while !Task.isCancelled, n != "return", n != "escape" { session.key(n, m); try? await Task.sleep(for: .milliseconds(60)) }
                }
            } else if m.contains(.cmd) || m.contains(.ctrl), let c = k.charactersIgnoringModifiers.lowercased().first { rest.remove(p); session.key(String(c), m) }
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: e) }
    }
    override func pressesEnded(_ ps: Set<UIPress>, with e: UIPressesEvent?) { stopRepeat(ps); super.pressesEnded(ps, with: e) }
    override func pressesCancelled(_ ps: Set<UIPress>, with e: UIPressesEvent?) { stopRepeat(ps); super.pressesCancelled(ps, with: e) }
    private func stopRepeat(_ ps: Set<UIPress>) { for p in ps { if let k = p.key { repeating.removeValue(forKey: k.keyCode)?.cancel() } } }
    override func resignFirstResponder() -> Bool {
        repeating.values.forEach { $0.cancel() }; repeating = [:]
        if showsKeyboard { showsKeyboard = false; onTyping(false) }
        return super.resignFirstResponder()
    }
}

/// Keys the iPhone keyboard lacks. Modifiers stay on for one key.
final class KeyBar: UIInputView {
    private weak var canvas: CanvasView?
    private var toggles: [Modifier: UIButton] = [:]
    init(_ c: CanvasView) {
        canvas = c
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 52), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        let stack = UIStackView(); stack.spacing = 6
        func button(_ t: String?, _ image: String? = nil, _ label: String, _ f: @escaping () -> Void) -> UIButton {
            var k = UIButton.Configuration.gray(); k.title = t; k.image = image.flatMap { UIImage(systemName: $0) }; k.contentInsets = .init(top: 8, leading: 10, bottom: 8, trailing: 10)
            let b = UIButton(configuration: k, primaryAction: UIAction { _ in UIDevice.current.playInputClick(); f() })
            b.accessibilityLabel = label
            b.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true; b.heightAnchor.constraint(equalToConstant: 44).isActive = true
            stack.addArrangedSubview(b); return b
        }
        _ = button(nil, "square.and.pencil", "Compose") { [weak c] in c?.onCompose() }
        _ = button("esc", nil, "Escape") { [weak c] in c?.press("escape") }
        _ = button("tab", nil, "Tab") { [weak c] in c?.press("tab") }
        for (m, s, n) in [(Modifier.ctrl, "⌃", "Control"), (.opt, "⌥", "Option"), (.cmd, "⌘", "Command"), (.shift, "⇧", "Shift")] {
            toggles[m] = button(s, nil, n) { [weak c] in guard let c else { return }; c.onMods(c.mods.symmetricDifference([m])) }
        }
        for (k, i, n) in [("left", "arrow.left", "Left"), ("down", "arrow.down", "Down"), ("up", "arrow.up", "Up"), ("right", "arrow.right", "Right")] { _ = button(nil, i, n) { [weak c] in c?.press(k) } }
        _ = button("⌃C", nil, "Control C") { [weak c] in c?.press("c", [.ctrl]) }
        _ = button("⌘V", nil, "Paste on the Mac") { [weak c] in c?.press("v", [.cmd]) }
        let scroll = UIScrollView(); scroll.showsHorizontalScrollIndicator = false
        let hide = UIButton(configuration: .plain(), primaryAction: UIAction(image: UIImage(systemName: "keyboard.chevron.compact.down")) { [weak c] _ in c?.showsKeyboard = false; c?.onTyping(false); c?.reloadInputViews() })
        hide.accessibilityLabel = "Hide keyboard"; hide.accessibilityIdentifier = "hide-keys"
        for v in [scroll, hide] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        stack.translatesAutoresizingMaskIntoConstraints = false; scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), scroll.topAnchor.constraint(equalTo: topAnchor, constant: 4), scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4), scroll.heightAnchor.constraint(equalToConstant: 44),
            hide.leadingAnchor.constraint(equalTo: scroll.trailingAnchor), hide.trailingAnchor.constraint(equalTo: trailingAnchor), hide.centerYAnchor.constraint(equalTo: scroll.centerYAnchor), hide.widthAnchor.constraint(equalToConstant: 48), hide.heightAnchor.constraint(equalToConstant: 44),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor), stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor), stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor), stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    func update(_ on: Set<Modifier>) {
        for (m, b) in toggles { b.configuration?.baseBackgroundColor = on.contains(m) ? .tintColor : nil; b.configuration?.baseForegroundColor = on.contains(m) ? .white : nil; b.accessibilityTraits = on.contains(m) ? [.button, .selected] : .button }
    }
}
