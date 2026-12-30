import DenReachProtocol
import Foundation

/// Remembers windows DenReach resized, so they can be put back, even after a crash.
/// A window is only put back if it is certainly the same one and nobody has changed it since.
public final class FitJournal: @unchecked Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public var window: UInt32
        public var pid: Int32
        /// Process start time. A reused pid or window number won't match it.
        public var started: Double
        public var app: String
        public var display: UInt32
        public var original: Rect
        public var applied: Rect
        public init(window: UInt32, pid: Int32, started: Double, app: String, display: UInt32, original: Rect, applied: Rect) {
            self.window = window; self.pid = pid; self.started = started; self.app = app
            self.display = display; self.original = original; self.applied = applied
        }
    }
    public struct Live: Sendable {
        public var pid: Int32, started: Double, app: String, frame: Rect
        public init(pid: Int32, started: Double, app: String, frame: Rect) { self.pid = pid; self.started = started; self.app = app; self.frame = frame }
    }
    public enum Decision: Equatable, Sendable { case restore(Rect), leave }

    private let url: URL
    private let lock = NSLock()
    private var items: [Entry]
    public init(url: URL) {
        self.url = url
        items = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))) ?? []
    }
    public var entries: [Entry] { lock.withLock { items } }

    /// Written before the window is touched. Fitting twice keeps the first, true original.
    public func record(_ e: Entry) throws {
        try change {
            if let i = $0.firstIndex(where: { $0.window == e.window && $0.pid == e.pid && $0.started == e.started }) {
                // Resized by hand since our last fit: that is the size to go back to.
                if $0[i].applied.isClose(to: e.original) { $0[i].applied = e.applied } else { $0[i] = e }
            } else { $0.append(e) }
        }
    }
    /// What the app actually did with the requested size.
    public func applied(_ window: UInt32, _ r: Rect) throws { try change { for i in $0.indices where $0[i].window == window { $0[i].applied = r } } }
    public func forget(_ window: UInt32) throws { try change { $0.removeAll { $0.window == window } } }
    public func entry(_ window: UInt32) -> Entry? { lock.withLock { items.first { $0.window == window } } }

    public static func decide(_ e: Entry, live: Live?, displays: [UInt32]) -> Decision {
        guard let live, live.pid == e.pid, abs(live.started - e.started) < 1, live.app == e.app,
              live.frame.isClose(to: e.applied), displays.contains(e.display) else { return .leave }
        return .restore(e.original)
    }
    private func change(_ f: (inout [Entry]) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        f(&items)
        try JSONEncoder().encode(items).write(to: url, options: .atomic)
    }
}
