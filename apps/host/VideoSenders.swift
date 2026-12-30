import CoreMedia
import DenReachHostCore
import DenReachProtocol
import Foundation
import VideoToolbox
import WebRTC

protocol VideoSender: AnyObject {
    func send(_ b: CVPixelBuffer, revision: Int)
    func keyframe()
    func stop()
}

/// Hardware H.264 over the paired TLS connection. Works on any route the control connection works on.
final class DirectSender: VideoSender, @unchecked Sendable {
    private let out: StreamOutput, stream: Int, maxKbps: Int, fps: Int
    private var session: VTCompressionSession?
    private var size = (0, 0), wantKey = true
    private var kbps: Double, lastDrop = Date.distantPast, lastRaise = Date()
    private let start = DispatchTime.now().uptimeNanoseconds

    init(out: StreamOutput, stream: Int, kbps: Int, fps: Int) {
        self.out = out; self.stream = stream; maxKbps = kbps; self.fps = fps; self.kbps = Double(kbps)
    }

    func keyframe() { wantKey = true }

    func send(_ b: CVPixelBuffer, revision: Int) {
        let limit = max(96 << 10, Int(kbps * 1000 / 8 * 0.2))
        guard out.ready(limit: limit) else {   // behind: skip, slow down, keep the picture sharp
            if Date().timeIntervalSince(lastDrop) > 0.5 { kbps = max(kbps * 0.75, 800); lastDrop = Date(); applyRate() }
            return
        }
        if kbps < Double(maxKbps), Date().timeIntervalSince(lastDrop) > 3, Date().timeIntervalSince(lastRaise) > 1 {
            kbps = min(kbps * 1.15, Double(maxKbps)); lastRaise = Date(); applyRate()
        }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        if session == nil || size != (w, h) { make(w, h) }
        guard let session else { return }
        let micros = (DispatchTime.now().uptimeNanoseconds - start) / 1000
        let props = wantKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        wantKey = false
        VTCompressionSessionEncodeFrame(session, imageBuffer: b, presentationTimeStamp: CMTime(value: CMTimeValue(micros), timescale: 1_000_000), duration: .invalid,
                                        frameProperties: props, infoFlagsOut: nil) { [out, stream] status, _, sample in
            guard status == noErr, let sample, let (key, data) = Self.annexB(sample) else { return }
            out.video(VideoHeader(keyframe: key, stream: stream, revision: revision, micros: micros), data)
        }
    }

    private func make(_ w: Int, _ h: Int) {
        stop()
        size = (w, h); wantKey = true
        VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                   imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard let session else { return }
        for (k, v) in [kVTCompressionPropertyKey_RealTime: kCFBooleanTrue!, kVTCompressionPropertyKey_AllowFrameReordering: kCFBooleanFalse!,
                       kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel, kVTCompressionPropertyKey_MaxKeyFrameInterval: 3600 as CFNumber,
                       kVTCompressionPropertyKey_ExpectedFrameRate: fps as CFNumber, kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
                       kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2, kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2] as [CFString: CFTypeRef] {
            VTSessionSetProperty(session, key: k, value: v)
        }
        applyRate()
        VTCompressionSessionPrepareToEncodeFrames(session)
    }
    private func applyRate() {
        guard let session else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: Int(kbps * 1000) as CFNumber)
    }
    func stop() {
        guard let s = session else { return }
        VTCompressionSessionInvalidate(s); session = nil
    }

    private static func annexB(_ s: CMSampleBuffer) -> (Bool, Data)? {
        guard let block = CMSampleBufferGetDataBuffer(s) else { return nil }
        let att = (CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: false) as? [[CFString: Any]])?.first
        let key = !(att?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let code = Data([0, 0, 0, 1])
        var out = Data()
        if key, let f = CMSampleBufferGetFormatDescription(s) {
            var n = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &n, nalUnitHeaderLengthOut: nil)
            for i in 0..<n {
                var p: UnsafePointer<UInt8>?, len = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let p { out += code; out.append(p, count: len) }
            }
        }
        guard let raw = try? block.dataBytes() else { return nil }
        var i = raw.startIndex
        while i + 4 <= raw.endIndex {
            let len = raw[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }
            guard len > 0, i + 4 + len <= raw.endIndex else { break }
            out += code; out += raw[(i + 4)..<(i + 4 + len)]
            i += 4 + len
        }
        return (key, out)
    }
}

/// WebRTC media between the two devices only: no STUN, no TURN, no signalling server.
/// The offer and answer, with their DTLS fingerprints, travel over the paired TLS connection.
final class RTCSender: NSObject, VideoSender, RTCPeerConnectionDelegate, @unchecked Sendable {
    /// libwebrtc offers level 3.1, which limits a Retina window to a few frames a second. The Mac's encoder does 5.2.
    final class Encoders: NSObject, RTCVideoEncoderFactory {
        private let base = RTCDefaultVideoEncoderFactory()
        func createEncoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoEncoder)? { base.createEncoder(info) }
        func supportedCodecs() -> [RTCVideoCodecInfo] {
            ["640c34", "42e034"].map { RTCVideoCodecInfo(name: kRTCVideoCodecH264Name, parameters: ["profile-level-id": $0, "level-asymmetry-allowed": "1", "packetization-mode": "1"]) }
        }
    }
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: Encoders(), decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    private let out: StreamOutput, stream: Int
    private let source: RTCVideoSource, capturer: RTCVideoCapturer
    private var pc: RTCPeerConnection?
    private var early: [RTCIceCandidate] = [], answered = false
    /// The phone can receive now. Anything sent earlier was lost.
    var onReady: (() -> Void)?

    init?(out: StreamOutput, stream: Int, kbps: Int, fps: Int) {
        self.out = out; self.stream = stream
        source = Self.factory.videoSource(forScreenCast: true)
        capturer = RTCVideoCapturer(delegate: source)
        super.init()
        let c = RTCConfiguration()
        c.iceServers = []; c.sdpSemantics = .unifiedPlan; c.bundlePolicy = .maxBundle; c.continualGatheringPolicy = .gatherContinually
        guard let pc = Self.factory.peerConnection(with: c, constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: self) else { return nil }
        self.pc = pc
        let track = Self.factory.videoTrack(with: source, trackId: "screen")
        let i = RTCRtpTransceiverInit()
        i.direction = .sendOnly; i.streamIds = ["mac"]
        guard let t = pc.addTransceiver(with: track, init: i) else { return nil }
        let p = t.sender.parameters
        p.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)   // fewer frames before softer text
        for e in p.encodings { e.maxBitrateBps = NSNumber(value: kbps * 1000); e.maxFramerate = NSNumber(value: fps) }
        t.sender.parameters = p
        pc.setBweMinBitrateBps(300_000, currentBitrateBps: NSNumber(value: min(kbps, 6000) * 1000), maxBitrateBps: NSNumber(value: kbps * 1000))
    }

    /// Call once the client knows the stream's number.
    func offer() {
        pc?.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { [weak self] sdp, _ in
            guard let self, let sdp else { return }
            self.pc?.setLocalDescription(sdp) { e in
                if e == nil { self.out.event(T.rtc, RTCSignal(stream: self.stream, sdp: sdp.sdp)) }
            }
        }
    }
    func signal(_ s: RTCSignal) {
        if let sdp = s.sdp {
            // Clients advertise their decoder's default level, but decode what our capture produces.
            let raised = sdp.replacingOccurrences(of: "profile-level-id=(64[0-9a-f]{2}|42[0-9a-f]{2})[0-9a-f]{2}", with: "profile-level-id=$134", options: .regularExpression)
            pc?.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: raised)) { [weak self] _ in
                DispatchQueue.main.async { guard let self else { return }; self.answered = true; self.early.forEach { self.pc?.add($0) { _ in } }; self.early = [] }
            }
        } else if let c = s.candidate {
            let ice = RTCIceCandidate(sdp: c, sdpMLineIndex: s.line ?? 0, sdpMid: s.mid)
            DispatchQueue.main.async { [self] in if answered { pc?.add(ice) { _ in } } else { early.append(ice) } }
        }
    }
    func send(_ b: CVPixelBuffer, revision: Int) {
        source.capturer(capturer, didCapture: RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: b), rotation: ._0, timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds)))
    }
    func keyframe() {}   // the receiver asks through RTCP
    func stop() { pc?.close(); pc = nil }

    func peerConnection(_ p: RTCPeerConnection, didGenerate c: RTCIceCandidate) { out.event(T.rtc, RTCSignal(stream: stream, candidate: c.sdp, mid: c.sdpMid, line: c.sdpMLineIndex)) }
    func peerConnection(_ p: RTCPeerConnection, didChange s: RTCSignalingState) {}
    func peerConnection(_ p: RTCPeerConnection, didAdd s: RTCMediaStream) {}
    func peerConnection(_ p: RTCPeerConnection, didRemove s: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ p: RTCPeerConnection) {}
    func peerConnection(_ p: RTCPeerConnection, didChange s: RTCIceConnectionState) { if s == .connected { onReady?() } }
    func peerConnection(_ p: RTCPeerConnection, didChange s: RTCIceGatheringState) {}
    func peerConnection(_ p: RTCPeerConnection, didRemove c: [RTCIceCandidate]) {}
    func peerConnection(_ p: RTCPeerConnection, didOpen d: RTCDataChannel) {}
}
