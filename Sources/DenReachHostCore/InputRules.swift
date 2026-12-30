import DenReachProtocol
import Foundation

/// A window as the window server lists it, front to back.
public struct StackedWindow: Hashable, Sendable {
    public var id: UInt32
    public var pid: Int32
    public var layer: Int
    public var alpha: Double
    public var frame: Rect
    /// System overlays that never take clicks, such as the pointer.
    public var passive: Bool
    public init(id: UInt32, pid: Int32, layer: Int, alpha: Double = 1, frame: Rect, passive: Bool = false) {
        self.id = id; self.pid = pid; self.layer = layer; self.alpha = alpha; self.frame = frame; self.passive = passive
    }
}

public enum HitTest {
    public enum Result: Equatable, Sendable { case hit, covered(by: UInt32), missing }
    /// Whether a click at `p` would land on the streamed window, or on a menu or popover its app put in front of it.
    /// `receiver` is the process Accessibility finds at `p`. The Dock and others keep see-through windows over the whole
    /// screen, which the window list can't tell from real ones. Ordinary windows always count as covering.
    public static func check(_ p: Point, target: UInt32, stack all: [StackedWindow], receiver: Int32? = nil) -> Result {
        let stack = all.filter { $0.layer == 0 || receiver == nil || $0.pid == receiver }
        guard let t = stack.first(where: { $0.id == target }) else { return .missing }
        guard let top = stack.first(where: { !$0.passive && $0.alpha > 0.01 && $0.frame.contains(p) }) else { return .missing }
        if top.id == target || (top.pid == t.pid && top.layer > t.layer) { return .hit }
        return .covered(by: top.id)
    }
}

/// Decides whether an input still means what the person saw, and maps it to the screen.
public enum InputRules {
    public static func resolve(_ i: Input, geometry g: StreamGeometry, current frame: Rect?) throws -> Point? {
        guard i.stream == g.stream, i.revision == g.revision else { throw WireError(.stale, "The window changed. Try again.") }
        guard let frame else { throw WireError(.notFound, "That window has closed.") }
        // A moved window is fine: the point is relative to it. A resized one is not.
        guard abs(frame.w - g.frame.w) < 1.5, abs(frame.h - g.frame.h) < 1.5 else { throw WireError(.stale, "The window changed. Try again.") }
        guard let p = i.at else { return nil }
        guard p.x.isFinite, p.y.isFinite, p.x >= 0, p.y >= 0, p.x < frame.w, p.y < frame.h else { throw WireError(.stale, "Outside the window.") }
        return Point(frame.x + p.x, frame.y + p.y)
    }
}

/// Mouse buttons currently held for the remote side, so they can always be let go.
public struct HeldButtons: Sendable {
    private var held: [Input.Button: Point] = [:]
    public init() {}
    public var isEmpty: Bool { held.isEmpty }
    public mutating func down(_ b: Input.Button, at p: Point) { held[b] = p }
    public mutating func moved(to p: Point) { for k in held.keys { held[k] = p } }
    /// False when the button wasn't down, so a stray release is never posted.
    public mutating func up(_ b: Input.Button) -> Bool { held.removeValue(forKey: b) != nil }
    public var dragging: Input.Button? { held.keys.first }
    public mutating func drain() -> [(Input.Button, Point)] { defer { held = [:] }; return held.map { ($0.key, $0.value) } }
}
