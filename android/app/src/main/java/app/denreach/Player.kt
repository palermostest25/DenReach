package app.denreach

import android.content.Context
import android.graphics.SurfaceTexture
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.view.Surface
import org.webrtc.*

/** Decodes either kind of stream onto one surface. Callbacks come on the main thread. */
class Player(private val context: Context) {
    var onFrame: () -> Unit = {}
    var onSignal: (RTCSignal) -> Unit = {}
    /** The decoder needs a complete picture. The Mac only sends one when asked. */
    var onStuck: () -> Unit = {}
    /** WebRTC was working and has stopped. */
    var onLost: () -> Unit = {}
    private var asked = 0L
    private fun stuck() { val n = System.nanoTime(); if (n - asked > 1_000_000_000) { asked = n; main.post { if (stream != 0) onStuck() } } }
    private val main = Handler(Looper.getMainLooper())
    private val thread = HandlerThread("decode").apply { start() }
    private val worker = Handler(thread.looper)
    private var texture: SurfaceTexture? = null
    private var surface: Surface? = null
    private var codec: MediaCodec? = null
    @Volatile private var stream = 0
    private var transport = ""
    private var size = 0 to 0

    // MARK: life

    fun start(transport: String, g: StreamGeometry) {
        this.transport = transport; stream = g.stream; size = g.pixels.w.toInt() to g.pixels.h.toInt()
        if (transport == "webrtc") startRtc() else worker.post(::release)
    }
    fun stop() {
        stream = 0; early.clear(); described = false
        pc?.dispose(); pc = null
        renderer?.let { it.releaseEglSurface {}; it.release() }; renderer = null
        worker.post { releaseCodec(); held.clear() }
    }
    fun attach(t: SurfaceTexture) {
        texture = t
        if (transport == "webrtc") { t.setDefaultBufferSize(size.first, size.second); renderer?.createEglSurface(t) }
        else { val s = Surface(t); worker.post { surface = s; release() } }
    }
    fun detach() { texture = null; renderer?.releaseEglSurface {}; worker.post { releaseCodec(); surface?.release(); surface = null } }
    fun resize(g: StreamGeometry) { size = g.pixels.w.toInt() to g.pixels.h.toInt(); if (transport == "webrtc") texture?.setDefaultBufferSize(size.first, size.second) }

    // MARK: Direct

    private fun releaseCodec() { runCatching { codec?.stop() }; runCatching { codec?.release() }; codec = null; free.clear() }
    private val free = ArrayDeque<Int>()
    private val queue = ArrayDeque<Pair<ByteArray, VideoHeader>>()

    fun direct(b: ByteArray) = worker.post {
        val h = VideoHeader.parse(b) ?: return@post
        // Video has its own connection, so the first frames can beat the news of which stream they belong to.
        if (h.stream != stream || surface == null) {
            if (h.stream >= stream) { if (h.keyframe) held.clear(); if (held.size < 120) held.addLast(b) else held.clear() }
            return@post
        }
        val s = surface!!
        // A keyframe carries its parameter sets, so a new size just needs a new decoder.
        if (h.keyframe) { queue.clear(); if (codec == null || h.revision != revision) { releaseCodec(); revision = h.revision; make(s) } }
        if (codec == null) return@post stuck()
        queue.addLast(b to h); feed()
    }
    private val held = ArrayDeque<ByteArray>()
    private fun release() { val l = held.toList(); held.clear(); l.forEach(::direct) }
    private var revision = 0
    private fun make(s: Surface) {
        val f = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, size.first, size.second)
        f.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 8 shl 20)
        if (Build.VERSION.SDK_INT >= 30) f.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        val c = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        c.setCallback(object : MediaCodec.Callback() {
            override fun onInputBufferAvailable(m: MediaCodec, i: Int) { if (m === codec) { free.addLast(i); feed() } }
            override fun onOutputBufferAvailable(m: MediaCodec, i: Int, x: MediaCodec.BufferInfo) { if (m === codec) { m.releaseOutputBuffer(i, true); main.post { if (stream != 0) onFrame() } } }
            override fun onError(m: MediaCodec, e: MediaCodec.CodecException) { if (m === codec) releaseCodec() }
            override fun onOutputFormatChanged(m: MediaCodec, f: MediaFormat) {}
        }, worker)
        codec = c
        try { c.configure(f, s, null, 0); c.start() } catch (_: Exception) { releaseCodec() }
    }
    private fun feed() {
        val c = codec ?: return
        while (free.isNotEmpty() && queue.isNotEmpty()) {
            val (b, h) = queue.removeFirst(); val i = free.removeFirst()
            val n = b.size - VideoHeader.LENGTH
            c.getInputBuffer(i)!!.apply { clear(); put(b, VideoHeader.LENGTH, n) }
            c.queueInputBuffer(i, 0, n, h.micros, 0)
        }
    }

    // MARK: WebRTC. Between the two devices only: no STUN, no TURN. Signals travel over the paired TLS connection.

    private var pc: PeerConnection? = null
    private var renderer: EglRenderer? = null
    private val early = ArrayList<IceCandidate>()
    private var described = false

    private fun startRtc() {
        val (factory, egl) = shared(context)
        val r = EglRenderer("mac"); r.init(egl.eglBaseContext, EglBase.CONFIG_PLAIN, GlRectDrawer()); renderer = r
        texture?.let { attach(it) }
        val c = PeerConnection.RTCConfiguration(emptyList()).apply { sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN; bundlePolicy = PeerConnection.BundlePolicy.MAXBUNDLE; continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_CONTINUALLY }
        val id = stream
        pc = factory.createPeerConnection(c, object : PeerConnection.Observer {
            override fun onIceCandidate(c: IceCandidate) { main.post { if (stream == id) onSignal(RTCSignal(id, candidate = c.sdp, mid = c.sdpMid, line = c.sdpMLineIndex)) } }
            override fun onTrack(t: RtpTransceiver) {
                (t.receiver.track() as? VideoTrack)?.addSink { f -> renderer?.onFrame(f); main.post { if (stream == id) onFrame() } }
            }
            override fun onSignalingChange(s: PeerConnection.SignalingState?) {}
            override fun onIceConnectionChange(s: PeerConnection.IceConnectionState?) { if (s == PeerConnection.IceConnectionState.FAILED) main.post { if (stream == id) onLost() } }
            override fun onIceConnectionReceivingChange(b: Boolean) {}
            override fun onIceGatheringChange(s: PeerConnection.IceGatheringState?) {}
            override fun onIceCandidatesRemoved(c: Array<out IceCandidate>?) {}
            override fun onAddStream(s: MediaStream?) {}
            override fun onRemoveStream(s: MediaStream?) {}
            override fun onDataChannel(d: DataChannel?) {}
            override fun onRenegotiationNeeded() {}
        })
    }
    fun signal(s: RTCSignal) {
        val p = pc ?: return
        if (s.sdp != null) p.setRemoteDescription(Sdp {
            p.createAnswer(Sdp(created = { a -> p.setLocalDescription(Sdp { main.post { if (stream == s.stream) { onSignal(RTCSignal(s.stream, sdp = a.description)); described = true; early.forEach(p::addIceCandidate); early.clear() } } }, a) }), MediaConstraints())
        }, SessionDescription(SessionDescription.Type.OFFER, s.sdp))
        else if (s.candidate != null) { val c = IceCandidate(s.mid, s.line ?: 0, s.candidate); if (described) p.addIceCandidate(c) else early += c }
    }
    private class Sdp(val created: (SessionDescription) -> Unit = {}, val set: () -> Unit = {}) : SdpObserver {
        override fun onCreateSuccess(d: SessionDescription) = created(d)
        override fun onSetSuccess() = set()
        override fun onCreateFailure(e: String?) {}
        override fun onSetFailure(e: String?) {}
    }

    companion object {
        private var made: Pair<PeerConnectionFactory, EglBase>? = null
        private fun shared(c: Context) = made ?: run {
            PeerConnectionFactory.initialize(PeerConnectionFactory.InitializationOptions.builder(c.applicationContext).createInitializationOptions())
            val egl = EglBase.create()
            (PeerConnectionFactory.builder().setVideoDecoderFactory(DefaultVideoDecoderFactory(egl.eglBaseContext)).createPeerConnectionFactory() to egl).also { made = it }
        }
    }
}

/** 16-bit stereo at 48 kHz. Drops sound rather than letting it lag. */
class Sound {
    private var track: AudioTrack? = null
    @Synchronized fun play(b: ByteArray) {
        val t = track ?: AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).build())
            .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT).setSampleRate(48_000).setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).build())
            .setBufferSizeInBytes(48_000 * 4 / 5).setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY).build().also { it.play(); track = it }
        t.write(b, 0, b.size, AudioTrack.WRITE_NON_BLOCKING)
    }
    @Synchronized fun stop() { track?.release(); track = null }
}
