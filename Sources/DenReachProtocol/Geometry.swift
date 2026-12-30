import Foundation

public struct Point: Codable, Hashable, Sendable {
    public var x, y: Double
    public init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
}

public struct Size: Codable, Hashable, Sendable {
    public var w, h: Double
    public init(_ w: Double, _ h: Double) { self.w = w; self.h = h }
}

public struct Rect: Codable, Hashable, Sendable {
    public var x, y, w, h: Double
    public init(_ x: Double, _ y: Double, _ w: Double, _ h: Double) { self.x = x; self.y = y; self.w = w; self.h = h }
    public var origin: Point { Point(x, y) }
    public var size: Size { Size(w, h) }
    public var mid: Point { Point(x + w / 2, y + h / 2) }
    public func contains(_ p: Point) -> Bool { p.x >= x && p.y >= y && p.x < x + w && p.y < y + h }
    public func isClose(to o: Rect, tolerance: Double = 1.5) -> Bool {
        abs(x - o.x) <= tolerance && abs(y - o.y) <= tolerance && abs(w - o.w) <= tolerance && abs(h - o.h) <= tolerance
    }
}

/// Maps what the phone shows to the Mac's logical points. Everything here is in logical units:
/// `content` in Mac points, `view` in phone points. Backing pixels only affect sharpness.
/// The Android client has the same maths; both are checked against protocol/fixtures/viewport.json.
public struct Viewport: Codable, Hashable, Sendable {
    public var content: Size
    public var view: Size
    /// Phone points per Mac point.
    public var scale: Double
    /// Mac point shown at the view's top-left corner. Negative when the content is centred.
    public var origin: Point

    /// macOS body text is 13 pt. Showing it at 16 pt or more needs this scale.
    public static let readableScale = 16.0 / 13.0
    public static let maxScale = 6.0

    public init(content: Size, view: Size, scale: Double, origin: Point) {
        self.content = content; self.view = view; self.scale = scale; self.origin = origin
        clamp()
    }

    /// Opens at the preferred size anchored to `focus`, or bigger if the whole width still fits.
    public init(content: Size, view: Size, preferredScale: Double?, focus: Rect?) {
        self.content = content; self.view = view; origin = Point(0, 0)
        scale = max(preferredScale ?? Self.readableScale, 0.01)
        if preferredScale == nil { scale = min(max(scale, view.w / max(content.w, 1)), Self.readableScale * 1.5) }
        if let focus { center(on: focus) } else { clamp() }
    }

    public var fitScale: Double { min(view.w / max(content.w, 1), view.h / max(content.h, 1)) }
    /// The part of the Mac window currently on screen.
    public var visible: Rect { Rect(origin.x, origin.y, view.w / scale, view.h / scale) }

    public func toContent(_ p: Point) -> Point? {
        let c = Point(origin.x + p.x / scale, origin.y + p.y / scale)
        return Rect(0, 0, content.w, content.h).contains(c) ? c : nil
    }
    public func toView(_ p: Point) -> Point { Point((p.x - origin.x) * scale, (p.y - origin.y) * scale) }

    public mutating func clamp() {
        scale = min(max(scale, min(fitScale, 1)), Self.maxScale)
        func axis(_ o: Double, _ content: Double, _ visible: Double) -> Double {
            visible >= content ? (content - visible) / 2 : min(max(o, 0), content - visible)
        }
        origin.x = axis(origin.x, content.w, view.w / scale)
        // Short content sits at the top, where the thumb-side controls don't cover it.
        origin.y = view.h / scale >= content.h ? 0 : axis(origin.y, content.h, view.h / scale)
    }

    public mutating func pan(byView d: Point) {
        origin.x -= d.x / scale; origin.y -= d.y / scale
        clamp()
    }

    public mutating func zoom(by factor: Double, around p: Point) {
        let anchor = Point(origin.x + p.x / scale, origin.y + p.y / scale)
        scale *= factor
        scale = min(max(scale, min(fitScale, 1)), Self.maxScale)
        origin = Point(anchor.x - p.x / scale, anchor.y - p.y / scale)
        clamp()
    }

    public mutating func center(on r: Rect) {
        let v = visible
        // Text fields wider than the view: show where the text starts.
        let x = r.w > v.w ? r.x - 8 : r.mid.x - v.w / 2
        origin = Point(x, r.mid.y - v.h / 2)
        clamp()
    }

    /// Moves only when `r` leaves the middle of the view, and only as far as needed. Returns whether it moved.
    @discardableResult
    public mutating func follow(_ r: Rect, deadZone: Double = 0.15) -> Bool {
        let v = visible, before = origin
        let mx = v.w * deadZone, my = v.h * deadZone
        func axis(_ o: Double, _ len: Double, _ m: Double, _ lo: Double, _ hi: Double) -> Double {
            if hi - lo > len - 2 * m { return lo < o || lo > o + len - m ? lo - m : o }
            if lo < o + m { return lo - m }
            if hi > o + len - m { return hi + m - len }
            return o
        }
        origin.x = axis(origin.x, v.w, mx, r.x, r.x + r.w)
        origin.y = axis(origin.y, v.h, my, r.y, r.y + r.h)
        clamp()
        return abs(origin.x - before.x) > 0.01 || abs(origin.y - before.y) > 0.01
    }

    /// Keyboard, rotation or split-screen changed the space available.
    public mutating func resize(view new: Size, keep focus: Rect?) {
        let mid = visible.mid
        view = new
        origin = Point(mid.x - new.w / scale / 2, mid.y - new.h / scale / 2)
        clamp()
        if let focus { follow(focus) }
    }

    /// The Mac window changed size. Keeps the reading size and position.
    public mutating func resize(content new: Size) { content = new; clamp() }
}

/// Where a captured window or display sits, for one stream. `revision` changes whenever
/// a tap aimed at the old picture could land on the wrong thing.
public struct StreamGeometry: Codable, Hashable, Sendable {
    public var stream: Int
    public var revision: Int
    public var target: Target
    /// Global Mac points, origin at the top left of the main display. Other displays can be negative.
    public var frame: Rect
    /// Backing pixels per point.
    public var scale: Double
    public var pixels: Size
    public init(stream: Int, revision: Int, target: Target, frame: Rect, scale: Double, pixels: Size) {
        self.stream = stream; self.revision = revision; self.target = target
        self.frame = frame; self.scale = scale; self.pixels = pixels
    }
    /// H.264 hardware limits a side to 4096 px and needs even sizes.
    public static func pixels(for size: Size, scale: Double, limit: Double = 4096) -> Size {
        let s = min(scale, limit / max(size.w, size.h, 1))
        func even(_ v: Double) -> Double { max(2, (v * s / 2).rounded(.down) * 2) }
        return Size(even(size.w), even(size.h))
    }
}

public struct Target: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case window, display }
    public var kind: Kind
    public var id: UInt32
    public init(_ kind: Kind, _ id: UInt32) { self.kind = kind; self.id = id }
}
