import Foundation

public enum Wire {
    public static let version = 1
    public static let defaultPort = 47820
    public static let service = "_denreach._tcp"
    public static let maxJSON = 24 << 20      // images on the clipboard
    public static let maxUnauthenticated = 16 << 10
}

public enum FrameKind: UInt8, Sendable { case json = 0, video = 1, audio = 2, file = 3, screenSharing = 4 }

/// One JSON message. `id` marks a request, `re` its answer. Unknown types and fields are ignored.
public struct Message: Sendable {
    public var type: String
    public var id: Int?
    public var re: Int?
    public var body: Data

    public init<B: Encodable>(_ type: String, id: Int? = nil, re: Int? = nil, _ body: B) throws {
        self.type = type; self.id = id; self.re = re
        self.body = try JSONEncoder().encode(body)
    }
    public init(data: Data) throws {
        struct Head: Decodable { var t: String; var id: Int?; var re: Int? }
        let h = try JSONDecoder().decode(Head.self, from: data)
        type = h.t; id = h.id; re = h.re; body = data
    }
    public func decode<B: Decodable>(_: B.Type = B.self) throws -> B { try JSONDecoder().decode(B.self, from: body) }

    /// The envelope's keys sit beside the body's, so a message is one flat object.
    public func encoded() throws -> Data {
        struct Head: Encodable { var t: String; var id: Int?; var re: Int? }
        let head = try JSONEncoder().encode(Head(t: type, id: id, re: re))
        if body.count <= 2 { return head }
        return head.dropLast() + Data(",".utf8) + body.dropFirst()
    }
}

public struct Empty: Codable, Sendable { public init() {} }

public struct WireError: Error, Codable, Hashable, Sendable {
    public enum Code: String, Codable, Sendable {
        case unpaired, pairingDenied, pairingExpired, rateLimited, busy, revoked, version
        case locked, displayAsleep, permission, notAllowed, notFound, stale, covered, localUser, secure
        case unsupported, changed, tooLarge, failed
        public init(from d: Decoder) throws {
            self = Code(rawValue: try d.singleValueContainer().decode(String.self)) ?? .failed
        }
    }
    public var code: Code
    public var message: String
    public init(_ code: Code, _ message: String) { self.code = code; self.message = message }
}

// MARK: Session

public enum Role: String, Codable, Sendable { case control, media, files, screenSharing }

public struct Hello: Codable, Sendable {
    public var version = Wire.version
    public var role: Role
    public var device: String
    public var platform: String
    /// Joins a media or files connection to a control session of the same device.
    public var session: String?
    public var pairing: String?
    /// Take over from another device that is in control.
    public var takeover: Bool?
    public init(role: Role, device: String, platform: String, session: String? = nil, pairing: String? = nil, takeover: Bool? = nil) {
        self.role = role; self.device = device; self.platform = platform
        self.session = session; self.pairing = pairing; self.takeover = takeover
    }
}

public struct Welcome: Codable, Sendable {
    public var version = Wire.version
    public var host: String
    public var session: String
    public var capabilities: [String]
    public var state: HostState
    /// Every address the host has now, so a paired phone learns VPN addresses.
    public var addresses: [String]
    public init(host: String, session: String, capabilities: [String], state: HostState, addresses: [String]) {
        self.host = host; self.session = session; self.capabilities = capabilities; self.state = state; self.addresses = addresses
    }
}

public enum Capability {
    public static let webrtc = "webrtc", direct = "direct", files = "files", fit = "fit", ocr = "ocr", audio = "audio"
    public static let screenSharing = "screenSharing"
}

public struct HostState: Codable, Hashable, Sendable {
    public enum Desktop: String, Codable, Sendable { case ready, displayAsleep, locked, loggedOut }
    public var desktop: Desktop
    public var screenRecording: Bool
    public var accessibility: Bool
    public var onPower: Bool
    /// Unix seconds, when a stay-awake timer is running.
    public var awakeUntil: Double?
    public init(desktop: Desktop, screenRecording: Bool, accessibility: Bool, onPower: Bool, awakeUntil: Double? = nil) {
        self.desktop = desktop; self.screenRecording = screenRecording; self.accessibility = accessibility
        self.onPower = onPower; self.awakeUntil = awakeUntil
    }
}

// MARK: Apps and windows

public struct AppInfo: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var running: Bool
    public var dock: Bool
    public init(id: String, name: String, running: Bool, dock: Bool) { self.id = id; self.name = name; self.running = running; self.dock = dock }
}

public struct WindowInfo: Codable, Hashable, Identifiable, Sendable {
    public var id: UInt32
    public var app: String
    public var title: String
    public var frame: Rect
    public var minimised: Bool
    /// "close", "minimise", "fullscreen", "resize": what this window's own buttons offer.
    public var actions: [String]
    public init(id: UInt32, app: String, title: String, frame: Rect, minimised: Bool, actions: [String]) {
        self.id = id; self.app = app; self.title = title; self.frame = frame; self.minimised = minimised; self.actions = actions
    }
}

public struct DisplayInfo: Codable, Hashable, Identifiable, Sendable {
    public var id: UInt32
    public var name: String
    public var frame: Rect
    public var scale: Double
    public init(id: UInt32, name: String, frame: Rect, scale: Double) { self.id = id; self.name = name; self.frame = frame; self.scale = scale }
}

/// Windows are listed front to back.
public struct Catalog: Codable, Hashable, Sendable {
    public var apps: [AppInfo]
    public var windows: [WindowInfo]
    public var displays: [DisplayInfo]
    public init(apps: [AppInfo], windows: [WindowInfo], displays: [DisplayInfo]) { self.apps = apps; self.windows = windows; self.displays = displays }
}

public struct AppRef: Codable, Sendable { public var app: String; public init(app: String) { self.app = app } }
public struct Icon: Codable, Sendable { public var png: Data; public init(png: Data) { self.png = png } }
public struct WindowRef: Codable, Sendable { public var window: UInt32?; public init(window: UInt32?) { self.window = window } }
public struct WindowAction: Codable, Sendable {
    public enum Action: String, Codable, Sendable { case raise, close, minimise, fullscreen }
    public var window: UInt32
    public var action: Action
    public init(window: UInt32, action: Action) { self.window = window; self.action = action }
}

// MARK: Streaming

public struct StreamRequest: Codable, Sendable {
    public enum Transport: String, Codable, Sendable { case webrtc, direct }
    public var target: Target
    public var transport: Transport
    public var fps: Int
    public var kbps: Int
    public var audio: Bool?
    public init(target: Target, transport: Transport, fps: Int = 60, kbps: Int = 20_000, audio: Bool? = nil) {
        self.target = target; self.transport = transport; self.fps = fps; self.kbps = kbps; self.audio = audio
    }
}

/// WebRTC signalling. The DTLS fingerprint inside `sdp` is trusted because this travels over the paired TLS connection.
public struct RTCSignal: Codable, Sendable {
    public var stream: Int
    public var sdp: String?
    public var candidate: String?
    public var mid: String?
    public var line: Int32?
    public init(stream: Int, sdp: String? = nil, candidate: String? = nil, mid: String? = nil, line: Int32? = nil) {
        self.stream = stream; self.sdp = sdp; self.candidate = candidate; self.mid = mid; self.line = line
    }
}

/// Header of a `video` frame: flags(1) stream(4) revision(4) timestamp µs(8), then Annex B H.264.
public struct VideoHeader: Hashable, Sendable {
    public static let length = 17
    public var keyframe: Bool
    public var stream: Int
    public var revision: Int
    public var micros: UInt64
    public init(keyframe: Bool, stream: Int, revision: Int, micros: UInt64) {
        self.keyframe = keyframe; self.stream = stream; self.revision = revision; self.micros = micros
    }
    public init?(_ d: Data) {
        guard d.count >= Self.length else { return nil }
        let b = [UInt8](d.prefix(Self.length))
        func num(_ r: Range<Int>) -> UInt64 { b[r].reduce(0) { $0 << 8 | UInt64($1) } }
        keyframe = b[0] & 1 == 1; stream = Int(num(1..<5)); revision = Int(num(5..<9)); micros = num(9..<17)
    }
    public func encoded() -> Data {
        var d = Data([keyframe ? 1 : 0])
        for (v, n) in [(UInt64(stream), 4), (UInt64(revision), 4), (micros, 8)] {
            for i in (0..<n).reversed() { d.append(UInt8(truncatingIfNeeded: v >> (8 * UInt64(i)))) }
        }
        return d
    }
}

/// What has keyboard focus, relative to the streamed target's top left.
public struct Focus: Codable, Hashable, Sendable {
    public var stream: Int
    public var rect: Rect?
    public var editable: Bool
    public var secure: Bool
    public init(stream: Int, rect: Rect?, editable: Bool, secure: Bool) { self.stream = stream; self.rect = rect; self.editable = editable; self.secure = secure }
}

// MARK: Input

public enum Modifier: String, Codable, Hashable, Sendable, CaseIterable { case cmd, opt, ctrl, shift }

public struct Input: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case move, down, up, click, scroll, key }
    public enum Button: String, Codable, Sendable { case left, right, middle }
    public var seq: Int
    public var stream: Int
    public var revision: Int
    public var kind: Kind
    /// Target-relative Mac points.
    public var at: Point?
    public var button: Button?
    public var count: Int?
    /// Scroll distance in points, natural direction already applied.
    public var delta: Point?
    /// A character ("c") or a name from `KeyName`.
    public var key: String?
    public var mods: [Modifier]?
    public init(seq: Int, stream: Int, revision: Int, kind: Kind, at: Point? = nil, button: Button? = nil,
                count: Int? = nil, delta: Point? = nil, key: String? = nil, mods: [Modifier]? = nil) {
        self.seq = seq; self.stream = stream; self.revision = revision; self.kind = kind; self.at = at
        self.button = button; self.count = count; self.delta = delta; self.key = key; self.mods = mods
    }
}

public enum KeyName: String, CaseIterable, Sendable {
    case `return`, tab, space, delete, escape, forwardDelete, home, end, pageUp, pageDown, left, right, up, down
    case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12
}

public struct InputRejected: Codable, Sendable {
    public var seq: Int
    public var reason: WireError
    public init(seq: Int, reason: WireError) { self.seq = seq; self.reason = reason }
}

/// Inserts text where the caret is. Never presses Return by itself.
public struct InsertText: Codable, Sendable {
    public var stream: Int
    public var revision: Int
    public var text: String
    public init(stream: Int, revision: Int, text: String) { self.stream = stream; self.revision = revision; self.text = text }
}

// MARK: Read, dialogs, fit

public struct ReadRequest: Codable, Sendable {
    public enum Source: String, Codable, Sendable { case visible, selection, ocr }
    public var stream: Int
    public var source: Source
    /// Target-relative region for OCR.
    public var region: Rect?
    public init(stream: Int, source: Source, region: Rect? = nil) { self.stream = stream; self.source = source; self.region = region }
}

public struct ReadResult: Codable, Hashable, Sendable {
    public enum Source: String, Codable, Sendable { case accessibility, ocr }
    public var source: Source
    public var text: String
    public var monospaced: Bool
    /// More text exists above or below than was returned.
    public var partial: Bool
    public init(source: Source, text: String, monospaced: Bool, partial: Bool) { self.source = source; self.text = text; self.monospaced = monospaced; self.partial = partial }
}

public struct Dialog: Codable, Hashable, Identifiable, Sendable {
    public struct Button: Codable, Hashable, Identifiable, Sendable {
        public var id: Int
        public var title: String
        public var isDefault: Bool
        public var isCancel: Bool
        public init(id: Int, title: String, isDefault: Bool, isCancel: Bool) { self.id = id; self.title = title; self.isDefault = isDefault; self.isCancel = isCancel }
    }
    /// Names this exact dialog: app, window, wording and buttons. A press with an old one is refused.
    public var id: String
    public var stream: Int
    public var title: String
    public var message: String
    public var buttons: [Button]
    public init(id: String, stream: Int, title: String, message: String, buttons: [Button]) { self.id = id; self.stream = stream; self.title = title; self.message = message; self.buttons = buttons }
}
/// `dialog` is nil when it closed.
public struct DialogChanged: Codable, Sendable { public var dialog: Dialog?; public init(dialog: Dialog?) { self.dialog = dialog } }
public struct DialogPress: Codable, Sendable {
    public var dialog: String
    public var button: Int
    public init(dialog: String, button: Int) { self.dialog = dialog; self.button = button }
}

/// Resizes the window to this many Mac points, or restores it when `size` is nil.
public struct FitRequest: Codable, Sendable {
    public var stream: Int
    public var size: Size?
    public init(stream: Int, size: Size?) { self.stream = stream; self.size = size }
}

public struct ClipboardContent: Codable, Hashable, Sendable {
    public var text: String?
    public var png: Data?
    public init(text: String? = nil, png: Data? = nil) { self.text = text; self.png = png }
}

public struct AwakeRequest: Codable, Sendable { public var minutes: Int; public init(minutes: Int) { self.minutes = minutes } }

// MARK: Files

public struct FileRoot: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}
public struct FileRoots: Codable, Sendable { public var roots: [FileRoot]; public init(roots: [FileRoot]) { self.roots = roots } }

public struct FileRef: Codable, Hashable, Sendable {
    public var root: String
    /// Path components below the root. Never contains "..", "/" or empty parts.
    public var path: [String]
    public init(root: String, path: [String]) { self.root = root; self.path = path }
}
public struct FileEntry: Codable, Hashable, Identifiable, Sendable {
    public var name: String
    public var folder: Bool
    public var size: Int64
    public var modified: Double
    public var id: String { name }
    public init(name: String, folder: Bool, size: Int64, modified: Double) { self.name = name; self.folder = folder; self.size = size; self.modified = modified }
}
public struct FileList: Codable, Sendable { public var entries: [FileEntry]; public init(entries: [FileEntry]) { self.entries = entries } }
/// `version` and `offset` resume an interrupted download of the same unchanged file.
public struct FileRead: Codable, Sendable {
    public var file: FileRef
    public var offset: Int64
    public var version: String?
    public init(file: FileRef, offset: Int64 = 0, version: String? = nil) { self.file = file; self.offset = offset; self.version = version }
}
/// Answered first. Then `file` frames with the bytes, then a `file.end` message.
public struct FileStart: Codable, Sendable {
    public var size: Int64
    public var version: String
    public init(size: Int64, version: String) { self.size = size; self.version = version }
}
/// SHA-256 of the whole file, hex. The client compares it before offering the file.
public struct FileEnd: Codable, Sendable {
    public var sha256: String?
    public var error: WireError?
    public init(sha256: String?, error: WireError? = nil) { self.sha256 = sha256; self.error = error }
}

/// Message type names.
public enum T {
    public static let hello = "hello", welcome = "welcome", waiting = "pairing.waiting", ok = "ok", error = "error", bye = "bye"
    public static let ping = "ping", pong = "pong", state = "state"
    public static let catalog = "catalog", icon = "icon", openApp = "app.open", windowAction = "window.action"
    public static let streamStart = "stream.start", streamStop = "stream.stop", streamRefresh = "stream.refresh"
    public static let geometry = "stream.geometry", focus = "focus", rtc = "rtc"
    public static let input = "input", inputRejected = "input.rejected", insert = "text.insert"
    public static let read = "read", dialog = "dialog", dialogPress = "dialog.press", fit = "fit"
    public static let clipboardGet = "clipboard.get", clipboardSet = "clipboard.set", awake = "awake"
    public static let fileRoots = "file.roots", fileList = "file.list", fileRead = "file.read", fileEnd = "file.end"
}
