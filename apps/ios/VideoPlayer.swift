import AVFoundation
import DenReachProtocol
import UIKit
import WebRTC

/// Shows either kind of stream in one view, sized to the Mac window in points.
final class VideoPlayer: NSObject, RTCPeerConnectionDelegate, RTCVideoRenderer, @unchecked Sendable {
    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    }
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    let view = UIView()
    var onFrame: ((Size) -> Void)?       // main thread
    var onSignal: ((RTCSignal) -> Void)?
    /// The decoder has lost its place and needs a complete picture. The Mac only sends one when asked.
    var onStuck: (() -> Void)?
    /// WebRTC was working and has stopped.
    var onLost: (() -> Void)?
    private var stuck = false, asked = Date.distantPast
    var geometry: StreamGeometry?
    private let direct = LayerView()
    private var metal: RTCMTLVideoView?
    private var pc: RTCPeerConnection?
    private var track: RTCVideoTrack?
    private var stream = 0, first = true
    private var early: [RTCIceCandidate] = [], described = false
    private let queue = DispatchQueue(label: "denreach.decode", qos: .userInteractive)
    private var format: CMVideoFormatDescription?

    override init() {
        super.init()
        view.isUserInteractionEnabled = false
        direct.frame = view.bounds; direct.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        direct.display.videoGravity = .resize
        view.addSubview(direct)
    }

    @MainActor func start(_ t: StreamRequest.Transport, stream s: Int) {
        stream = s; first = true; stuck = false
        direct.isHidden = t != .direct
        trace = "started \(t.rawValue) \(s)"
        guard t == .webrtc else {
            queue.async { [self] in current = s; let l = held; held = []; l.forEach(show) }
            return
        }
        let m = RTCMTLVideoView(frame: view.bounds)
        m.autoresizingMask = [.flexibleWidth, .flexibleHeight]; m.videoContentMode = .scaleToFill
        view.addSubview(m); metal = m
        let c = RTCConfiguration()
        c.iceServers = []; c.sdpSemantics = .unifiedPlan; c.bundlePolicy = .maxBundle; c.continualGatheringPolicy = .gatherContinually
        pc = Self.factory.peerConnection(with: c, constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: self)
    }
    @MainActor func stop() {
        if let metal { track?.remove(metal); metal.removeFromSuperview() }
        track?.remove(self); track = nil; metal = nil
        pc?.close(); pc = nil; early = []; described = false; stream = 0; geometry = nil
        queue.async { [self] in format = nil; current = 0; held = [] }
        direct.display.sampleBufferRenderer.flush(removingDisplayedImage: true)
    }

    // MARK: WebRTC

    @MainActor func signal(_ s: RTCSignal) {
        guard let pc else { return }
        if let sdp = s.sdp {
            pc.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: sdp)) { [weak self] e in
                guard let self else { return }
                DispatchQueue.main.async { self.trace += e == nil ? ", offer" : ", offer refused" }
                guard e == nil else { return }
                pc.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { a, _ in
                    guard let a else { return }
                    pc.setLocalDescription(a) { _ in
                        DispatchQueue.main.async {
                            self.onSignal?(RTCSignal(stream: s.stream, sdp: a.sdp))
                            self.described = true; self.early.forEach { pc.add($0) { _ in } }; self.early = []
                        }
                    }
                }
            }
        } else if let c = s.candidate {
            let ice = RTCIceCandidate(sdp: c, sdpMLineIndex: s.line ?? 0, sdpMid: s.mid)
            if described { pc.add(ice) { _ in } } else { early.append(ice) }
        }
    }
    func peerConnection(_ p: RTCPeerConnection, didAdd r: RTCRtpReceiver, streams: [RTCMediaStream]) {
        guard let t = r.track as? RTCVideoTrack else { return }
        DispatchQueue.main.async { [self] in guard p === pc, let metal else { return }; track = t; t.add(metal); t.add(self) }
    }
    func peerConnection(_ p: RTCPeerConnection, didGenerate c: RTCIceCandidate) {
        DispatchQueue.main.async { [self] in if p === pc { onSignal?(RTCSignal(stream: stream, candidate: c.sdp, mid: c.sdpMid, line: c.sdpMLineIndex)) } }
    }
    func setSize(_ s: CGSize) {}
    func renderFrame(_ f: RTCVideoFrame?) {
        guard let f else { return }
        let s = Size(Double(f.width), Double(f.height))
        DispatchQueue.main.async { [self] in if pc != nil { if first { first = false; trace += ", first frame" }; onFrame?(s) } }
    }
    func peerConnection(_ p: RTCPeerConnection, didChange s: RTCSignalingState) {}
    func peerConnection(_ p: RTCPeerConnection, didAdd s: RTCMediaStream) {}
    func peerConnection(_ p: RTCPeerConnection, didRemove s: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ p: RTCPeerConnection) {}
    func peerConnection(_ p: RTCPeerConnection, didChange s: RTCIceConnectionState) { DispatchQueue.main.async { [self] in if p === pc { trace += ", ice \(s.rawValue)"; if s == .failed, !first { onLost?() } } } }
    func peerConnection(_ p: RTCPeerConnection, didChange s: RTCIceGatheringState) {}
    func peerConnection(_ p: RTCPeerConnection, didRemove c: [RTCIceCandidate]) {}
    func peerConnection(_ p: RTCPeerConnection, didOpen d: RTCDataChannel) {}

    // MARK: Direct

    /// Only touched on `queue`.
    private var current = 0, held: [Data] = []
    /// Where opening has got to, for the interface test. Contains no content.
    private(set) var trace = "" { didSet { onTrace?(trace) } }
    var onTrace: ((String) -> Void)?

    func direct(_ d: Data) {
        queue.async { [self] in
            guard let h = VideoHeader(d) else { return }
            // Video has its own connection, so the first frames can beat the news of which stream they belong to.
            if h.stream == current { show(d) } else if h.stream > current { if h.keyframe { held = [] }; if held.count < 120 { held.append(d) } }
        }
    }
    private func show(_ d: Data) {
        do {
            guard let h = VideoHeader(d), h.stream == current else { return }
            let nals = Self.split(d.dropFirst(VideoHeader.length))
            if h.keyframe {
                let sets = nals.filter { [7, 8].contains($0.first.map { $0 & 0x1f } ?? 0) }.map { [UInt8]($0) }
                if sets.count >= 2 { format = Self.format(sets) }
            }
            guard let format else { return }
            var avcc = Data()
            for n in nals where [1, 5].contains(n.first! & 0x1f) { withUnsafeBytes(of: UInt32(n.count).bigEndian) { avcc.append(contentsOf: $0) }; avcc.append(n) }
            guard !avcc.isEmpty, let b = Self.sample(avcc, format) else { return }
            let dim = CMVideoFormatDescriptionGetDimensions(format)
            DispatchQueue.main.async { [self] in
                guard h.stream == stream else { return }
                let r = direct.display.sampleBufferRenderer
                if r.status == .failed || r.requiresFlushToResumeDecoding { r.flush(); stuck = true }
                if stuck {
                    guard h.keyframe else {
                        if Date().timeIntervalSince(asked) > 1 { asked = Date(); onStuck?() }
                        return
                    }
                    stuck = false
                }
                if first { first = false; trace += ", first frame" }
                r.enqueue(b)
                onFrame?(Size(Double(dim.width), Double(dim.height)))
            }
        }
    }
    static func split(_ d: Data) -> [Data] {
        let b = [UInt8](d)
        var out: [Data] = [], start: Int?, i = 0
        while i + 2 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                if let s = start { let e = i > 0 && b[i - 1] == 0 ? i - 1 : i; if e > s { out.append(Data(b[s..<e])) } }
                start = i + 3; i += 3
            } else { i += 1 }
        }
        if let s = start, s < b.count { out.append(Data(b[s...])) }
        return out
    }
    private static func format(_ sets: [[UInt8]]) -> CMVideoFormatDescription? {
        var f: CMVideoFormatDescription?
        sets[0].withUnsafeBufferPointer { a in sets[1].withUnsafeBufferPointer { b in
            let p = [a.baseAddress!, b.baseAddress!], n = [a.count, b.count]
            CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: p, parameterSetSizes: n, nalUnitHeaderLength: 4, formatDescriptionOut: &f)
        } }
        return f
    }
    private static func sample(_ d: Data, _ f: CMVideoFormatDescription) -> CMSampleBuffer? {
        guard let block = try? CMBlockBuffer(length: d.count), (try? d.withUnsafeBytes { try block.replaceDataBytes(with: $0) }) != nil else { return nil }
        var out: CMSampleBuffer?, size = d.count
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: f, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &out)
        if let out, let a = CMSampleBufferGetSampleAttachmentsArray(out, createIfNecessary: true) {
            CFDictionarySetValue(unsafeBitCast(CFArrayGetValueAtIndex(a, 0), to: CFMutableDictionary.self), Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return out
    }
}

/// 16-bit stereo at 48 kHz from the Mac. Drops sound rather than letting it lag.
final class AudioPlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "denreach.audio")
    private var engine: AVAudioEngine?, node: AVAudioPlayerNode?, queued = 0
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    func play(_ d: Data) {
        queue.async { [self] in
            if engine == nil {
                try? AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers); try? AVAudioSession.sharedInstance().setActive(true)
                let e = AVAudioEngine(), n = AVAudioPlayerNode()
                e.attach(n); e.connect(n, to: e.mainMixerNode, format: format)
                guard (try? e.start()) != nil else { return }
                n.play(); engine = e; node = n; queued = 0
            }
            let frames = d.count / 4
            guard queued < 48_000 / 5, frames > 0, let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
            b.frameLength = AVAudioFrameCount(frames)
            d.withUnsafeBytes { raw in for i in 0..<frames { for c in 0..<2 { b.floatChannelData![c][i] = Float(raw.loadUnaligned(fromByteOffset: (i * 2 + c) * 2, as: Int16.self)) / 32768 } } }
            queued += frames
            node?.scheduleBuffer(b) { [weak self] in self?.queue.async { self?.queued -= frames } }
        }
    }
    func stop() { queue.async { [self] in node?.stop(); engine?.stop(); engine = nil; node = nil } }
}
