import DenReachProtocol
import XCTest

func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../protocol/fixtures/\(name)"))
}

final class ProtocolTests: XCTestCase {
    func testMessageFixtures() throws {
        let all = try JSONSerialization.jsonObject(with: fixture("messages.json")) as! [String: Any]
        func m<B: Decodable>(_ k: String, _: B.Type) throws -> (Message, B) {
            let m = try Message(data: JSONSerialization.data(withJSONObject: all[k]!))
            return (m, try m.decode(B.self))
        }
        XCTAssertEqual(try m("hello", Hello.self).1.role, .control)
        XCTAssertEqual(try m("welcome", Welcome.self).1.state.desktop, .locked)
        let c = try m("catalog", Catalog.self)
        XCTAssertEqual(c.0.re, 3)
        XCTAssertEqual(c.1.windows[0].id, .max)
        XCTAssertEqual(c.1.windows[0].title, "héllo – 👋")
        XCTAssertEqual(try m("geometry", StreamGeometry.self).1.pixels, Size(2000, 1400))
        XCTAssertEqual(try m("input", Input.self).1.mods, [.cmd, .shift])
        XCTAssertEqual(try m("rejected", InputRejected.self).1.reason.code, .stale)
        XCTAssertEqual(try m("unknownCode", WireError.self).1.code, .failed)
        XCTAssertEqual(try m("dialog", DialogChanged.self).1.dialog?.buttons.count, 1)
        XCTAssertNil(try m("dialogClosed", DialogChanged.self).1.dialog)
        XCTAssertEqual(try m("read", ReadResult.self).1.text, "a\n    b\t\"c\"")
        XCTAssertNotNil(try m("fileEnd", FileEnd.self).1.sha256)
    }

    func testEnvelopeRoundTrip() throws {
        let i = Input(seq: 1, stream: 2, revision: 3, kind: .key, key: "c", mods: [.cmd])
        let m = try Message(data: Message(T.input, id: 4, i).encoded())
        XCTAssertEqual(m.type, T.input); XCTAssertEqual(m.id, 4); XCTAssertEqual(try m.decode(), i)
        XCTAssertEqual(try Message(data: Message(T.ping, Empty()).encoded()).type, T.ping)
    }

    func testPairingFixtures() throws {
        struct F: Decodable { var fingerprint, token, code, sloppyCode, link, videoHeader: String }
        let f = try JSONDecoder().decode(F.self, from: fixture("pairing.json"))
        let code = PairingCode(fingerprint: Data((0..<32).map { UInt8($0) }), token: Data([0xff, 0xfe, 0xfd, 0xfc, 0xfb]))
        XCTAssertEqual(code.text, f.code)
        XCTAssertEqual(PairingCode(f.sloppyCode), code)
        XCTAssertNil(PairingCode(String(f.code.dropLast())))
        XCTAssertTrue(code.matches(fingerprint: Data((0..<32).map { UInt8($0) })))
        let l = try XCTUnwrap(PairingLink(url: URL(string: f.link)!))
        XCTAssertEqual(l.fingerprint.hex, f.fingerprint); XCTAssertEqual(l.token.hex, f.token)
        XCTAssertEqual(l.addresses, ["192.168.1.2", "fd00::1"]); XCTAssertEqual(l.name, "My Mac")
        XCTAssertEqual(PairingLink(url: l.url), l)
        let h = VideoHeader(keyframe: true, stream: 2, revision: 5, micros: 0x01020304)
        XCTAssertEqual(h.encoded().hex, f.videoHeader); XCTAssertEqual(VideoHeader(h.encoded()), h)
        XCTAssertNil(VideoHeader(Data([1, 2])))
    }

    func testPasteRules() {
        XCTAssertEqual(PasteRisk.trailingNewlines("ls\n\n"), 2)
        XCTAssertEqual(PasteRisk.removingTrailingNewlines("a\nb\r\n"), "a\nb")
        XCTAssertEqual(PasteRisk.cleaned("a\u{1b}[200~\tb\r\nc\u{7f}👩‍💻é"), "a[200~\tb\nc👩‍💻é")
    }
}

final class ViewportTests: XCTestCase {
    struct Case: Codable {
        var name: String
        var content: Size, view: Size
        var preferred: Double?
        var focus: Rect?
        var steps: [Step]
        var scale: Double, origin: Point
        struct Step: Codable { var op: String; var p: Point?; var by: Double?; var rect: Rect?; var size: Size? }
    }
    static func run(_ c: Case) -> Viewport {
        var v = Viewport(content: c.content, view: c.view, preferredScale: c.preferred, focus: c.focus)
        for s in c.steps {
            switch s.op {
            case "pan": v.pan(byView: s.p!)
            case "zoom": v.zoom(by: s.by!, around: s.p!)
            case "follow": v.follow(s.rect!)
            case "view": v.resize(view: s.size!, keep: s.rect)
            case "content": v.resize(content: s.size!)
            default: XCTFail(s.op)
            }
        }
        return v
    }
    /// The same cases run in the Android tests. DENREACH_RECORD=1 rewrites the expected values.
    func testSharedFixtures() throws {
        var cases = try JSONDecoder().decode([Case].self, from: fixture("viewport.json"))
        for i in cases.indices {
            let v = Self.run(cases[i])
            if ProcessInfo.processInfo.environment["DENREACH_RECORD"] != nil { cases[i].scale = v.scale; cases[i].origin = v.origin; continue }
            XCTAssertEqual(v.scale, cases[i].scale, accuracy: 1e-6, cases[i].name)
            XCTAssertEqual(v.origin.x, cases[i].origin.x, accuracy: 1e-6, cases[i].name)
            XCTAssertEqual(v.origin.y, cases[i].origin.y, accuracy: 1e-6, cases[i].name)
        }
        if ProcessInfo.processInfo.environment["DENREACH_RECORD"] != nil {
            let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .prettyPrinted]
            try e.encode(cases).write(to: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../protocol/fixtures/viewport.json"))
        }
    }

    func testOpensReadableNotFitted() {
        let v = Viewport(content: Size(1440, 900), view: Size(390, 700), preferredScale: nil, focus: nil)
        XCTAssertGreaterThanOrEqual(13 * v.scale, 16)
        // The mistake this avoids: a whole desktop squeezed into the width.
        XCTAssertLessThan(14 * v.fitScale, 4)
    }
    func testBottomFieldStaysVisibleAboveKeyboard() {
        let field = Rect(20, 850, 1400, 30)
        var v = Viewport(content: Size(1440, 900), view: Size(390, 700), preferredScale: nil, focus: field)
        v.resize(view: Size(390, 330), keep: field)
        XCTAssertGreaterThanOrEqual(v.toView(field.origin).y, 0)
        XCTAssertLessThanOrEqual(v.toView(Point(0, field.y + field.h)).y, 330.01)
    }
    func testTapRoundTripAndLetterbox() {
        var v = Viewport(content: Size(300, 200), view: Size(390, 700), preferredScale: 1, focus: nil)
        XCTAssertNil(v.toContent(Point(5, 5)), "a tap beside the window is not a click")
        XCTAssertNil(v.toContent(Point(200, 600)))
        v.zoom(by: 3, around: Point(100, 100))
        let p = Point(123, 210), c = v.toContent(p)!
        XCTAssertEqual(v.toView(c).x, p.x, accuracy: 1e-9); XCTAssertEqual(v.toView(c).y, p.y, accuracy: 1e-9)
    }
    func testFollowHasADeadZone() {
        var v = Viewport(content: Size(1440, 900), view: Size(390, 700), preferredScale: 1.2, focus: Rect(500, 400, 2, 16))
        let o = v.origin
        XCTAssertFalse(v.follow(Rect(520, 420, 2, 16)), "a small caret move doesn't scroll")
        XCTAssertEqual(v.origin, o)
        XCTAssertTrue(v.follow(Rect(1000, 420, 2, 16)))
    }
    func testBackingPixels() {
        XCTAssertEqual(StreamGeometry.pixels(for: Size(1440.5, 900), scale: 2), Size(2880, 1800))
        let big = StreamGeometry.pixels(for: Size(3008, 1692), scale: 2)
        XCTAssertEqual(big.w, 4096); XCTAssertEqual(big.h, 2304)
    }
}
