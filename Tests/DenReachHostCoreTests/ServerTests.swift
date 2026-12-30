@testable import DenReachHostCore
import DenReachNet
import DenReachProtocol
import DenReachTesting
import NIOCore
import NIOPosix
import XCTest

/// Everything here runs over real TLS connections on localhost.
final class ServerTests: XCTestCase {
    var dir: URL!, backend: FixtureBackend!, server: HostServer!, share: URL!
    let answer = Answer()
    final class Answer: @unchecked Sendable { var allow = true; var asked: [String] = [] }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        share = dir.appendingPathComponent("Shared")
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        backend = FixtureBackend(folders: [SharedFolder(id: "s", url: share)])
        let a = answer
        server = try HostServer(identity: Identity.generate(name: "Test Mac").identity, devices: DeviceStore(url: dir.appendingPathComponent("d.json")), backend: backend,
                                bind: "127.0.0.1", port: 0, name: { "Test Mac" }, addresses: { ["127.0.0.1"] },
                                approve: { a.asked.append($0.device); return a.allow })
    }
    override func tearDown() async throws { await server.shutdown(); try? FileManager.default.removeItem(at: dir) }

    func newDevice() throws -> Identity { try Identity.generate(name: "phone").identity }
    func open(_ id: Identity, _ role: Role = .control, name: String = "Phone", session: String? = nil, pairing: Data? = nil, takeover: Bool? = nil,
              pin: Data? = nil, onMessage: @escaping @Sendable (Message) -> Void = { _ in }, onFrame: @escaping @Sendable (Frame) -> Void = { _ in },
              onClose: @escaping @Sendable (WireError?) -> Void = { _ in }) async throws -> HostLink {
        let want = pin ?? server.identity.fingerprint
        return try await HostLink.open(identity: id, addresses: ["127.0.0.1"], port: server.port,
                                       hello: Hello(role: role, device: name, platform: "test", session: session, pairing: pairing?.base64URL, takeover: takeover),
                                       pin: { $0 == want }, onMessage: onMessage, onFrame: onFrame, onClose: onClose)
    }
    func pair(_ id: Identity, name: String = "Phone") async throws { try await open(id, name: name, pairing: server.pairingLink().link.token).close() }
    func paired() async throws -> Identity { let i = try newDevice(); try await pair(i); return i }
    func fails(_ code: WireError.Code, _ f: () async throws -> Void, line: UInt = #line) async {
        do { try await f(); XCTFail("expected \(code)", line: line) } catch { XCTAssertEqual((error as? WireError)?.code, code, "\(error)", line: line) }
    }
    func eventually(_ what: String, line: UInt = #line, _ f: @escaping () -> Bool) async {
        for _ in 0..<300 { if f() { return }; try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail(what, line: line)
    }
    func start(_ l: HostLink) async throws -> StreamGeometry {
        let g = try await media(l)
        return g
    }
    var mediaLinks: [HostLink] = []
    func media(_ l: HostLink, _ id: Identity? = nil) async throws -> StreamGeometry {
        try await l.request(T.streamStart, StreamRequest(target: Target(.window, 7), transport: .webrtc))
    }

    /// Every letter is its own message, and Return is a different kind of message. They must arrive as typed.
    func testTypingArrivesInOrder() async throws {
        let l = try await open(paired()), g = try await start(l)
        var want: [String] = []
        for n in 0..<300 {
            if n % 10 == 9 { l.send(T.input, Input(seq: n, stream: g.stream, revision: g.revision, kind: .key, key: "return")); want.append("return") }
            else { l.post(T.insert, InsertText(stream: g.stream, revision: g.revision, text: "\(n)")) { _ in }; want.append("\"\(n)\"") }
        }
        let b = backend!
        await eventually("all arrived") { b.log.filter { $0.contains("insert") || $0.contains("return") }.count == want.count }
        let got = b.log.filter { $0.contains("insert") || $0.contains("return") }
        for (a, w) in zip(got, want) { XCTAssertTrue(a.contains(w), "\(a) should be \(w)") }
        l.close()
    }

    // MARK: Pairing and identity

    func testPairThenReconnectWithoutCode() async throws {
        let id = try await paired()
        XCTAssertEqual(answer.asked, ["Phone"])
        let l = try await open(id)
        XCTAssertEqual(l.welcome.host, "Test Mac")
        let c: Catalog = try await l.request(T.catalog, Empty())
        XCTAssertEqual(c.windows.count, 2)
        l.close()
        XCTAssertEqual(answer.asked.count, 1, "asked once only")
    }
    func testManualCodePairs() async throws {
        let id = try newDevice(), code = PairingCode(server.pairingLink().code.text)!
        XCTAssertTrue(code.matches(fingerprint: server.identity.fingerprint))
        try await open(id, pairing: code.token).close()
        XCTAssertEqual(server.devices.devices.count, 1)
    }
    func testUnpairedIsRefused() async throws {
        let id = try newDevice()
        await fails(.unpaired) { _ = try await self.open(id) }
        await fails(.unpaired) { _ = try await self.open(id, .files) }
        await fails(.unpaired) { _ = try await self.open(id, .media, session: "x") }
    }
    func testDeniedOnTheMac() async throws {
        answer.allow = false
        await fails(.pairingDenied) { _ = try await self.open(self.newDevice(), pairing: self.server.pairingLink().link.token) }
        XCTAssertTrue(server.devices.devices.isEmpty)
    }
    func testCodeIsSingleUse() async throws {
        let t = server.pairingLink().link.token
        try await open(newDevice(), pairing: t).close()
        await fails(.pairingExpired) { _ = try await self.open(self.newDevice(), pairing: t) }
    }
    func testWrongGuessesWithdrawTheCode() async throws {
        let t = server.pairingLink().link.token
        for _ in 0..<5 { await fails(.unpaired) { _ = try await self.open(self.newDevice(), pairing: Data([1, 2, 3, 4, 5])) } }
        await fails(.pairingExpired) { _ = try await self.open(self.newDevice(), pairing: t) }
        for _ in 0..<4 { _ = try? await open(newDevice()) }
        _ = server.pairingLink()
        await fails(.rateLimited) { _ = try await self.open(self.newDevice(), pairing: t) }
    }
    func testCodeExpires() {
        final class Clock: @unchecked Sendable { var t = Date() }
        let clock = Clock(), desk = PairingDesk(now: { clock.t })
        let o = desk.begin()
        clock.t += PairingDesk.lifetime + 1
        XCTAssertFalse(desk.isOpen)
        XCTAssertEqual(desk.redeem(o.token, from: "a")?.code, .pairingExpired)
    }
    func testImpostorHostIsRejectedBeforeAnythingIsSent() async throws {
        await fails(.unpaired) { _ = try await self.open(self.newDevice(), pairing: self.server.pairingLink().link.token, pin: Data(repeating: 1, count: 32)) }
        XCTAssertTrue(server.desk.isOpen, "the code never reached the wrong host")
    }

    // MARK: Sessions

    func testOneControllerAndTakeover() async throws {
        let a = try await paired(), b = try newDevice()
        try await pair(b, name: "Tablet")
        let closed = expectation(description: "told why")
        let first = try await open(a, onClose: { if $0?.code == .busy { closed.fulfill() } })
        _ = first
        await fails(.busy) { _ = try await self.open(b, name: "Tablet") }
        let second = try await open(b, name: "Tablet", takeover: true)
        await fulfillment(of: [closed], timeout: 3)
        second.close()
    }
    func testSameDeviceReplacesItsOwnDeadSession() async throws {
        let a = try await paired()
        _ = try await open(a)
        let again = try await open(a)
        let _: Catalog = try await again.request(T.catalog, Empty())
        again.close()
    }
    func testDisconnectReleasesTheMouseAndStopsCapture() async throws {
        let l = try await open(paired())
        let g = try await start(l)
        l.send(T.input, Input(seq: 1, stream: g.stream, revision: g.revision, kind: .down, at: Point(10, 10)))
        await eventually("down") { self.backend.log.contains("down -290,50") }
        l.connection.close()
        await eventually("released") { self.backend.log.suffix(2) == ["release left -290,50", "stop"] }
    }
    func testStaleInputIsRejected() async throws {
        let rejected = expectation(description: "rejected"); rejected.expectedFulfillmentCount = 3
        let l = try await open(paired(), onMessage: { if $0.type == T.inputRejected, (try? $0.decode(InputRejected.self))?.reason.code == .stale { rejected.fulfill() } })
        let g = try await start(l)
        l.send(T.input, Input(seq: 1, stream: g.stream, revision: g.revision - 1, kind: .click, at: Point(10, 10)))
        l.send(T.input, Input(seq: 2, stream: g.stream + 1, revision: g.revision, kind: .key, key: "return"))
        _ = try await l.request(T.clipboardSet, ClipboardContent(text: "x"), as: Empty.self)   // ordered behind both
        backend.resizeWindow(Rect(0, 0, 500, 500))
        l.send(T.input, Input(seq: 3, stream: g.stream, revision: g.revision, kind: .click, at: Point(10, 10)))
        await fulfillment(of: [rejected], timeout: 3)
        XCTAssertFalse(backend.log.contains { $0.hasPrefix("click") || $0.hasPrefix("key") })
        l.close()
    }
    func testLockStopsCaptureAndHidesTitles() async throws {
        let told = expectation(description: "told")
        let l = try await open(paired(), onMessage: { if $0.type == T.state, (try? $0.decode(HostState.self))?.desktop == .locked { told.fulfill() } })
        let g = try await start(l)
        backend.set(desktop: .locked)
        await server.stateChanged()
        await fulfillment(of: [told], timeout: 3)
        XCTAssertEqual(backend.log.last, "stop")
        await fails(.locked) { let _: Catalog = try await l.request(T.catalog, Empty()) }
        await fails(.locked) { _ = try await self.start(l) }
        await fails(.locked) { let _: ClipboardContent = try await l.request(T.clipboardGet, Empty()) }
        await fails(.locked) { let _: Empty = try await l.request(T.insert, InsertText(stream: g.stream, revision: g.revision, text: "x")) }
        backend.set(desktop: .ready)
        await server.stateChanged()
        _ = try await start(l)
        l.close()
    }
    func testSleepingDisplayIsWoken() async throws {
        let l = try await open(paired())
        backend.set(desktop: .displayAsleep)
        _ = try await start(l)
        XCTAssertTrue(backend.log.contains("wake"))
        l.close()
    }
    func testRevokingCutsControlMediaAndFilesNow() async throws {
        let id = try await paired()
        let gone = expectation(description: "all closed"); gone.expectedFulfillmentCount = 3
        let close: @Sendable (WireError?) -> Void = { _ in gone.fulfill() }
        let c = try await open(id, onClose: close)
        let m = try await open(id, .media, session: c.welcome.session, onClose: close)
        let f = try await open(id, .files, onClose: close)
        _ = try await start(c); _ = (m, f)
        await server.revoke(id.fingerprint)
        await fulfillment(of: [gone], timeout: 3)
        XCTAssertEqual(backend.log.last, "stop")
        await fails(.unpaired) { _ = try await self.open(id) }
    }
    func testDirectVideoArrivesInOrder() async throws {
        backend.video = [Data([0, 0, 0, 1, 0x65, 1]), Data([0, 0, 0, 1, 0x41, 2])]
        let id = try await paired(), c = try await open(id)
        await fails(.failed) { let _: StreamGeometry = try await c.request(T.streamStart, StreamRequest(target: Target(.window, 7), transport: .direct)) }
        let got = expectation(description: "frames"); got.expectedFulfillmentCount = 4; got.assertForOverFulfill = false
        let m = try await open(id, .media, session: c.welcome.session, onFrame: { f in
            if f.kind == .video, let h = VideoHeader(f.data), h.stream == 1, f.data.count == VideoHeader.length + 6 { got.fulfill() }
        })
        let _: StreamGeometry = try await c.request(T.streamStart, StreamRequest(target: Target(.window, 7), transport: .direct))
        await fulfillment(of: [got], timeout: 3)
        await fails(.stale) { _ = try await self.open(id, .media, session: "wrong") }
        m.close(); c.close()
    }
    func testInsertIsCleanedAndNeverPressesReturn() async throws {
        let l = try await open(paired()), g = try await start(l)
        let _: Empty = try await l.request(T.insert, InsertText(stream: g.stream, revision: g.revision, text: "rm\u{1b}x é"))
        XCTAssertTrue(backend.log.contains("insert \"rmx é\""))
        XCTAssertFalse(backend.log.contains { $0.contains("return") })
        l.close()
    }
    func testOversizedFrameBeforePairingCloses() async throws {
        let c = try await Dialer.connect(identity: newDevice(), addresses: ["127.0.0.1"], port: server.port, pin: { _ in true })
        let closed = expectation(description: "closed")
        c.start(onFrame: { _ in }, onClose: { closed.fulfill() })
        c.send(.json, Data(count: Wire.maxUnauthenticated + 1))
        await fulfillment(of: [closed], timeout: 3)
    }

    // MARK: Files

    func fileLink(_ id: Identity) async throws -> FileLink {
        try await FileLink.open(identity: id, host: PairedHost(name: "", fingerprint: server.identity.fingerprint, addresses: ["127.0.0.1"], port: server.port),
                                hello: Hello(role: .files, device: "Phone", platform: "test"))
    }
    func testDownloadResumesAndVerifies() async throws {
        let bytes = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 7) })
        try bytes.write(to: share.appendingPathComponent("export.zip"))
        let f = try await fileLink(paired())
        let roots = try await f.roots()
        XCTAssertEqual(roots.map(\.name), ["Shared"])
        let ref = FileRef(root: "s", path: ["export.zip"]), out = dir.appendingPathComponent("out")
        let v = Box<String>()
        try await f.download(ref, to: out, version: nil, onVersion: { x, _ in v.value = x }, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: out), bytes)
        try bytes.prefix(1_234_567).write(to: out)
        try await f.download(ref, to: out, version: v.value, onVersion: { _, _ in }, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: out), bytes)
        try Data("different".utf8).write(to: share.appendingPathComponent("export.zip"))
        await fails(.changed) { try await f.download(ref, to: out, version: v.value, onVersion: { _, _ in }, progress: { _ in }) }
        f.close()
    }
    final class Box<V>: @unchecked Sendable { var value: V? }

    func testScreenSharingBridgeIsOptInAndRevocable() async throws {
        let id = try await paired()
        await fails(.notAllowed) { _ = try await self.open(id, .screenSharing) }
        // Any local server will do. This one repeats what it hears.
        let echo = try await ServerBootstrap(group: Net.group).childChannelInitializer { ch in ch.eventLoop.makeCompletedFuture { try ch.pipeline.syncOperations.addHandler(Echo()) } }.bind(host: "127.0.0.1", port: 0).get()
        backend.screenSharingPort = echo.localAddress!.port!
        let got = expectation(description: "echo"), closed = expectation(description: "closed")
        let l = try await open(id, .screenSharing, onFrame: { if $0.kind == .screenSharing, $0.data == Data("hi".utf8) { got.fulfill() } }, onClose: { _ in closed.fulfill() })
        try await l.connection.send(.screenSharing, Data("hi".utf8)).get()
        await fulfillment(of: [got], timeout: 3)
        await server.revoke(id.fingerprint)
        await fulfillment(of: [closed], timeout: 3)
        try await echo.close()
        backend.screenSharingPort = 1
        try await pair(id)
        await fails(.notFound) { _ = try await self.open(id, .screenSharing) }
    }
    final class Echo: ChannelInboundHandler { typealias InboundIn = ByteBuffer; func channelRead(context: ChannelHandlerContext, data: NIOAny) { context.writeAndFlush(data, promise: nil) } }

    func testFilesPermissionIsSeparateAndLive() async throws {
        let id = try await paired()
        try Data("x".utf8).write(to: share.appendingPathComponent("a"))
        let f = try await fileLink(id)
        backend.set(folders: [])
        await fails(.notAllowed) { _ = try await f.list(FileRef(root: "s", path: [])) }
        server.setFiles(false, for: id.fingerprint)
        await eventually("closed") { !f.isOpen }
        await fails(.notAllowed) { _ = try await self.fileLink(id) }
        try await open(id).close()   // control still works
    }
}

final class FileBoundaryTests: XCTestCase {
    func testNothingOutsideTheFolder() async throws {
        let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString), root = dir.appendingPathComponent("root")
        try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        try Data("secret".utf8).write(to: dir.appendingPathComponent("secret"))
        try Data("ok".utf8).write(to: root.appendingPathComponent("sub/ok.txt"))
        try Data("h".utf8).write(to: root.appendingPathComponent(".hidden"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: dir.appendingPathComponent("secret"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("up"), withDestinationURL: dir)
        mkfifo(root.appendingPathComponent("pipe").path, 0o600)
        let s = FileService(folders: [SharedFolder(id: "r", url: root)])
        XCTAssertEqual(try s.list(FileRef(root: "r", path: [])).map(\.name), ["sub"])
        for path in [["..", "secret"], ["link"], ["up", "secret"], ["sub/../../secret"], [""], ["."], [".hidden"], ["sub", "..", "..", "secret"], ["a\0b"]] {
            do { _ = try await s.read(FileRead(file: FileRef(root: "r", path: path)), started: { _ in }, chunk: { _ in }); XCTFail("\(path)") }
            catch { XCTAssertEqual((error as? WireError)?.code, .notAllowed, "\(path)") }
        }
        for path in [["pipe"], ["sub"]] {
            do { _ = try await s.read(FileRead(file: FileRef(root: "r", path: path)), started: { _ in }, chunk: { _ in }); XCTFail("\(path)") }
            catch { XCTAssertEqual((error as? WireError)?.code, .unsupported, "\(path)") }
        }
        XCTAssertThrowsError(try s.list(FileRef(root: "r", path: ["up"])))
        XCTAssertThrowsError(try s.list(FileRef(root: "other", path: [])))
        var got = Data()
        _ = try await s.read(FileRead(file: FileRef(root: "r", path: ["sub", "ok.txt"])), started: { _ in }, chunk: { got += $0 })
        XCTAssertEqual(got, Data("ok".utf8))
    }
}

final class RuleTests: XCTestCase {
    func testMappingOnADisplayLeftOfTheMain() throws {
        let g = StreamGeometry(stream: 1, revision: 2, target: Target(.window, 5), frame: Rect(-1500, -200, 800, 600), scale: 2, pixels: Size(1600, 1200))
        let i = Input(seq: 1, stream: 1, revision: 2, kind: .click, at: Point(799, 599))
        XCTAssertEqual(try InputRules.resolve(i, geometry: g, current: g.frame), Point(-701, 399))
        XCTAssertEqual(try InputRules.resolve(i, geometry: g, current: Rect(0, 0, 800, 600)), Point(799, 599), "moved, not resized")
        XCTAssertThrowsError(try InputRules.resolve(i, geometry: g, current: Rect(0, 0, 700, 600)))
        XCTAssertThrowsError(try InputRules.resolve(i, geometry: g, current: nil))
        var o = i; o.at = Point(800, 10); XCTAssertThrowsError(try InputRules.resolve(o, geometry: g, current: g.frame))
        o.at = Point(.nan, 10); XCTAssertThrowsError(try InputRules.resolve(o, geometry: g, current: g.frame))
    }
    func testHitTest() {
        let doc = StackedWindow(id: 1, pid: 10, layer: 0, frame: Rect(0, 0, 500, 500))
        let other = StackedWindow(id: 2, pid: 20, layer: 0, frame: Rect(100, 100, 100, 100))
        let menu = StackedWindow(id: 3, pid: 10, layer: 101, frame: Rect(100, 100, 50, 50))
        let ghost = StackedWindow(id: 4, pid: 30, layer: 25, alpha: 0, frame: Rect(0, 0, 500, 500))
        let cursor = StackedWindow(id: 5, pid: 40, layer: 2000, frame: Rect(0, 0, 500, 500), passive: true)
        let p = Point(120, 120)
        XCTAssertEqual(HitTest.check(p, target: 1, stack: [cursor, ghost, doc, other]), .hit)
        XCTAssertEqual(HitTest.check(p, target: 1, stack: [cursor, other, doc]), .covered(by: 2))
        XCTAssertEqual(HitTest.check(p, target: 1, stack: [menu, doc]), .hit)
        XCTAssertEqual(HitTest.check(p, target: 9, stack: [doc]), .missing)
        let dock = StackedWindow(id: 8, pid: 50, layer: 20, frame: Rect(0, 0, 1000, 1000))
        XCTAssertEqual(HitTest.check(p, target: 1, stack: [dock, doc]), .covered(by: 8))
        XCTAssertEqual(HitTest.check(p, target: 1, stack: [dock, doc], receiver: 10), .hit, "see-through overlay")
        XCTAssertEqual(HitTest.check(p, target: 1, stack: [dock, doc], receiver: 50), .covered(by: 8), "the Dock itself")
        XCTAssertEqual(HitTest.check(p, target: 1, stack: [dock, other, doc], receiver: 10), .covered(by: 2))
        let sibling = StackedWindow(id: 6, pid: 10, layer: 0, frame: Rect(0, 0, 500, 500))
        XCTAssertEqual(HitTest.check(p, target: 1, stack: [sibling, doc]), .covered(by: 6), "another document of the same app")
    }
    func testRestoreOnlyWhatWeChanged() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let j = FitJournal(url: url), orig = Rect(0, 0, 1200, 800), fit = Rect(0, 0, 500, 800)
        func e(_ o: Rect, _ a: Rect) -> FitJournal.Entry { .init(window: 1, pid: 5, started: 100, app: "a", display: 1, original: o, applied: a) }
        try j.record(e(orig, fit))
        try j.record(e(fit, Rect(0, 0, 400, 800)))
        let back = FitJournal(url: url)   // as after a crash
        let x = try XCTUnwrap(back.entry(1))
        XCTAssertEqual(x.original, orig)
        func live(_ f: Rect, pid: Int32 = 5, started: Double = 100) -> FitJournal.Live { .init(pid: pid, started: started, app: "a", frame: f) }
        XCTAssertEqual(FitJournal.decide(x, live: live(x.applied), displays: [1]), .restore(orig))
        XCTAssertEqual(FitJournal.decide(x, live: live(Rect(50, 0, 400, 800)), displays: [1]), .leave, "moved by hand")
        XCTAssertEqual(FitJournal.decide(x, live: live(x.applied, started: 900), displays: [1]), .leave, "reused pid")
        XCTAssertEqual(FitJournal.decide(x, live: live(x.applied), displays: [2]), .leave, "display unplugged")
        XCTAssertEqual(FitJournal.decide(x, live: nil, displays: [1]), .leave)
        try j.record(e(Rect(9, 9, 900, 700), Rect(9, 9, 400, 700)))
        XCTAssertEqual(j.entry(1)?.original, Rect(9, 9, 900, 700), "a size set by hand becomes the one to restore")
    }
    func testStrayReleaseIsDropped() {
        var h = HeldButtons()
        XCTAssertFalse(h.up(.left)); h.down(.left, at: Point(1, 1)); h.moved(to: Point(5, 5))
        XCTAssertEqual(h.drain().first?.1, Point(5, 5)); XCTAssertTrue(h.isEmpty)
    }
}
