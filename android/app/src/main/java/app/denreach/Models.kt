package app.denreach

import android.app.Activity
import android.app.Application
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Build
import android.os.PersistableBundle
import android.provider.Settings
import androidx.compose.runtime.*
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.*
import kotlinx.serialization.encodeToString
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.round

enum class Status(val text: String) { Locked("Locked"), Connecting("Connecting…"), Ready("Ready"), MacLocked("The Mac is locked"), LoggedOut("Nobody is signed in"), Unreachable("Can’t reach the Mac"), Refused("Not allowed"), Busy("Another device is in control") }

fun hello(c: Context, role: String) = Hello(role = role, device = Settings.Global.getString(c.contentResolver, Settings.Global.DEVICE_NAME) ?: Build.MODEL)

class AppModel(app: Application) : AndroidViewModel(app) {
    val prefs = PairedHost.prefs(app)
    var hosts by mutableStateOf(PairedHost.saved(app)); private set
    var current by mutableStateOf(prefs.getString("host", null)); private set
    var status by mutableStateOf(Status.Locked); private set
    var why by mutableStateOf(""); private set
    var catalog by mutableStateOf<Catalog?>(null); private set
    var hostState by mutableStateOf<HostState?>(null); private set
    val icons = mutableStateMapOf<String, Bitmap>()
    var session by mutableStateOf<SessionModel?>(null); private set
    var notice by mutableStateOf<String?>(null)
    var pairing by mutableStateOf<Pairing?>(null)
    var link: Link? = null; private set
    var identity: DeviceIdentity? = null; private set
    private var unlockedAt = 0L
    var activity: Activity? = null
    private var job: Job? = null
    private var resume: Pair<String, WindowInfo?>? = null
    private var suspended = true

    sealed interface Pairing { data object Code : Pairing; data class Confirm(val link: PairingLink) : Pairing }

    val host get() = hosts.firstOrNull { it.fingerprint == current } ?: hosts.firstOrNull()
    val capabilities get() = link?.welcome?.capabilities ?: emptyList()
    val lastApp get() = prefs.getString("lastApp", "")!!
    val lastAppName get() = prefs.getString("lastAppName", "")!!
    fun save(h: List<PairedHost>) { hosts = h; prefs.edit().putString("hosts", wire.encodeToString(h)).apply() }
    fun editHost(f: (PairedHost) -> PairedHost) { val h = host ?: return; save(hosts.map { if (it.fingerprint == h.fingerprint) f(it) else it }) }

    suspend fun unlocked(): DeviceIdentity {
        // The key stops working fifteen minutes after an unlock, so a later connection asks again.
        identity?.let { if (System.currentTimeMillis() - unlockedAt < (Vault.VALID - 30) * 1000L) return it }
        return Vault.unlock(activity ?: throw WireError("locked", "DenReach is locked.")).also { identity = it; unlockedAt = System.currentTimeMillis() }
    }
    fun hello(role: String, takeover: Boolean = false, pairing: String? = null) = hello(getApplication(), role).copy(session = if (role == "media") link?.welcome?.session else null, takeover = if (takeover) true else null, pairing = pairing)

    // Connection

    fun onResume() { if (suspended && hosts.isNotEmpty()) { suspended = false; connect() } }
    /** In the background nothing stays connected, and the key needs unlocking again. */
    fun onStop() {
        suspended = true
        session?.let { resume = it.app to it.window }
        disconnect(); identity = null; catalog = null; status = Status.Locked
    }
    fun disconnect() { job?.cancel(); session?.end(); session = null; val l = link; link = null; l?.close() }
    fun select(h: PairedHost) { current = h.fingerprint; prefs.edit().putString("host", current).apply(); disconnect(); connect() }

    private fun wireUp(l: Link) {
        l.onMessage = { m -> viewModelScope.launch(Dispatchers.Main.immediate) { received(m) } }
        l.onClose = { e -> viewModelScope.launch { closed(l, e) } }
    }
    /** `tries` is more than one after a connection is lost, when the way back may take a moment to appear. */
    fun connect(takeover: Boolean = false, tries: Int = 1) {
        val h = host ?: return
        job?.cancel(); link?.let { link = null; it.close() }
        status = Status.Connecting
        job = viewModelScope.launch {
            try {
                val id = unlocked()
                val l = Link.open(id, h.all, h.port, hello("control", takeover), setUp = ::wireUp) { it.hex() == h.fingerprint }
                if (!isActive) { l.close(); return@launch }
                adopt(l); editHost { it.copy(name = l.welcome.host, addresses = l.welcome.addresses) }
                refresh()
                resume?.takeIf { status == Status.Ready }?.let { (app, w) ->
                    resume = null
                    val same = catalog?.windows?.firstOrNull { it.id == w?.id && it.app == app }
                    if (same != null) open(same) else if (app.isNotEmpty()) open(app)
                }
            } catch (e: CancellationException) { throw e } catch (e: Exception) {
                val w = e as? WireError
                if (tries > 1 && w?.code !in setOf("busy", "locked", "unpaired", "revoked", "notAllowed", "permission", "version", "rateLimited")) { delay(2000); connect(tries = tries - 1); return@launch }
                why = w?.message ?: ""
                status = when (w?.code) { "busy" -> Status.Busy; "locked" -> Status.Locked; "unpaired", "revoked", "notAllowed", "permission", "version", "rateLimited" -> Status.Refused; else -> { why = "The Mac may be asleep, off, or on a network this device can’t reach."; Status.Unreachable } }
            }
        }
    }
    private fun adopt(l: Link) { link = l; hostState = l.welcome.state; applyDesktop() }
    private fun applyDesktop() {
        status = when (hostState?.desktop) { "locked" -> Status.MacLocked; "loggedOut" -> Status.LoggedOut; else -> Status.Ready }
        if (status != Status.Ready) { catalog = null; session?.end(); session = null }
    }
    private fun closed(l: Link, e: WireError?) {
        if (link !== l) return
        link = null; catalog = null
        session?.let { resume = it.app to it.window; it.end() }; session = null
        if (e != null) { resume = null; why = e.message; status = if (e.code == "busy") Status.Busy else Status.Refused; return }
        connect(tries = 4)   // for a change of network, or a Mac too busy to answer for a moment. Nothing typed is ever sent again.
    }
    private fun received(m: Message) {
        if (m.type != "state") { session?.received(m); return }
        val was = hostState?.desktop
        hostState = m.body(); applyDesktop()
        if (hostState?.desktop == "ready" && (was == "locked" || was == "loggedOut")) viewModelScope.launch { refresh() }
    }
    suspend fun refresh() {
        val l = link ?: return
        if (status != Status.Ready) return
        try {
            val c = l.request<Empty, Catalog>("catalog", Empty()); catalog = c
            viewModelScope.launch { for (a in c.apps) if (a.id !in icons) runCatching { l.request<AppRef, Icon>("icon", AppRef(a.id)) }.getOrNull()?.let { i -> BitmapFactory.decodeByteArray(i.png, 0, i.png.size)?.let { icons[a.id] = it } } }
        } catch (e: Exception) { if (link === l) report(e) }
    }
    /** Text being composed, so losing the connection doesn't lose it. Only ever in memory, and never sent by itself. */
    class Draft(val app: String, var text: String, var open: Boolean)
    var draft: Draft? = null
    fun report(e: Throwable) { if (e !is CancellationException) notice = e.message ?: "Something went wrong." }

    /** Opens a fresh connection and waits for a decoded picture by each kind of video. A working connection alone proves little. */
    suspend fun testRoute(step: (String, Boolean, String) -> Unit) {
        val h = host ?: return; val id = unlocked()
        disconnect()
        val began = System.currentTimeMillis(); fun ms(t: Long) = "${System.currentTimeMillis() - t} ms"
        val l = Link.open(id, h.all, h.port, hello("control")) { it.hex() == h.fingerprint }
        try {
            step("Reached ${h.name}", true, "${l.address} in ${ms(began)}")
            if (l.welcome.state.desktop != "ready" && l.welcome.state.desktop != "displayAsleep") return step("See the screen", false, "The Mac is locked, so there was no picture to test.")
            val d = l.request<Empty, Catalog>("catalog", Empty()).displays.firstOrNull() ?: return step("See the screen", false, "The Mac has no display awake.")
            for (t in listOf("webrtc", "direct").filter { it in l.welcome.capabilities }) {
                val p = Player(getApplication()); val start = System.currentTimeMillis(); val first = CompletableDeferred<String>()
                p.onFrame = { first.complete("First picture in ${ms(start)}") }; p.onSignal = { l.send("rtc", it) }
                val texture = android.graphics.SurfaceTexture(false); p.attach(texture)
                val media = if (t == "direct") Link.open(id, listOf(l.address), h.port, hello(getApplication(), "media").copy(session = l.welcome.session), setUp = { m -> m.onFrame = { k, b -> if (k == VIDEO) p.direct(b) } }) { it.hex() == h.fingerprint } else null
                val held = ArrayList<Message>(); var ready = false
                l.onMessage = { m -> if (m.type == "rtc") viewModelScope.launch { if (ready) p.signal(m.body()) else held += m } }
                try {
                    val g = l.request<StreamRequest, StreamGeometry>("stream.start", StreamRequest(Target("display", d.id), t, kbps = 5000), 20_000)
                    p.start(t, g); ready = true; held.forEach { p.signal(it.body()) }
                    val r = withTimeoutOrNull(6000) { first.await() }
                    step(if (t == "webrtc") "Low-delay video" else "Direct video", r != null, r ?: if (t == "webrtc") "Blocked on this route. DenReach will use direct video." else "No picture arrived.")
                } finally { p.stop(); p.detach(); texture.release(); media?.close() }
                l.request<Empty, Empty>("stream.stop", Empty())
            }
        } finally { l.close() }
    }

    // Opening things

    fun name(app: String) = catalog?.apps?.firstOrNull { it.id == app }?.name ?: app
    fun open(app: String) { val l = link ?: return; viewModelScope.launch {
        try {
            val r = l.request<AppRef, WindowRef>("app.open", AppRef(app)); val c = l.request<Empty, Catalog>("catalog", Empty()); catalog = c
            val w = c.windows.firstOrNull { it.id == r.window } ?: c.windows.firstOrNull { it.app == app && !it.minimised }
            if (w != null) open(w) else c.displays.firstOrNull()?.let { notice = "${name(app)} has no window open, so here is the desktop."; open(it) }
        } catch (e: Exception) { report(e) }
    } }
    fun open(w: WindowInfo) { prefs.edit().putString("lastApp", w.app).putString("lastAppName", name(w.app)).apply(); show(Target("window", w.id), w.app, w) }
    fun open(d: DisplayInfo) = show(Target("display", d.id), "", null)
    private fun show(t: Target, app: String, w: WindowInfo?) { val l = link ?: return; val s = session ?: SessionModel(this, l).also { session = it }; s.show(t, app, w) }
    fun leaveSession() { session?.end(); session = null; viewModelScope.launch { refresh() } }

    // Pins

    private var pinVersion by mutableIntStateOf(0)
    var pins: List<String>
        get() {
            pinVersion
            prefs.getString("pins", null)?.let { return it.split('\n').filter(String::isNotEmpty) }
            val apps = catalog?.apps ?: return emptyList()
            return listOfNotNull(apps.firstOrNull { it.name.startsWith("T3 Code") }?.id) + listOf("com.apple.Terminal", "com.apple.finder", "com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser", "org.mozilla.firefox").filter { id -> apps.any { it.id == id } }
        }
        set(v) { prefs.edit().putString("pins", v.joinToString("\n")).apply(); pinVersion++ }

    // Pairing

    fun openedLink(s: String) { val l = PairingLink.parse(s); if (l == null) notice = "That isn’t a DenReach pairing code." else pairing = Pairing.Confirm(l) }
    suspend fun pair(addresses: List<String>, port: Int, token: ByteArray, own: Boolean, waiting: () -> Unit, pin: (ByteArray) -> Boolean) {
        val l = Link.open(unlocked(), addresses, port, hello("control", pairing = token.base64Url()), onWaiting = waiting, setUp = ::wireUp, pin = pin)
        disconnect()
        val h = PairedHost(l.welcome.host, l.fingerprint.hex(), l.welcome.addresses, port, if (own) addresses else emptyList())
        save(hosts.filter { it.fingerprint != h.fingerprint } + h); current = h.fingerprint; prefs.edit().putString("host", current).apply()
        suspended = false; adopt(l)
        viewModelScope.launch { refresh() }   // not in the pairing screen’s scope, which is about to go away
        pairing = null
    }
    fun forget(h: PairedHost) { if (h == host) disconnect(); save(hosts - h); if (hosts.isNotEmpty()) connect() else status = Status.Locked }
}

/** One live view of the Mac. Owns the stream, where the tablet is looking, and input to it. */
class SessionModel(val model: AppModel, private val link: Link) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val prefs = model.prefs
    val player = Player(model.getApplication())
    private val audio = Sound()
    private var media: Link? = null

    var geometry by mutableStateOf<StreamGeometry?>(null); private set
    var viewport by mutableStateOf<Viewport?>(null); private set
    var app by mutableStateOf(""); private set
    var window by mutableStateOf<WindowInfo?>(null); private set
    var focus by mutableStateOf<Focus?>(null); private set
    var dialog by mutableStateOf<Dialog?>(null)
    var live by mutableStateOf(false); private set
    /** Why there is no picture. The window offers to try again. */
    var problem by mutableStateOf<String?>(null); private set
    private var wanted: Target? = null
    var following by mutableStateOf(true); private set
    var toast by mutableStateOf<String?>(null); private set
    var panning by mutableStateOf(false); private set
    var fitted by mutableStateOf(false); private set
    var sound by mutableStateOf(false); private set
    var overview by mutableStateOf<Double?>(null); private set
    var trackpad by mutableStateOf(prefs.getBoolean("trackpad", false)); private set
    var previous by mutableStateOf<Triple<String, WindowInfo, Double>?>(null); private set
    var transport by mutableStateOf("direct"); private set
    private var view = Dim(400.0, 700.0)
    private var seq = 0
    private var began = 0L
    private var starting: Job? = null; private var fallback: Job? = null; private var toastJob: Job? = null; private var panJob: Job? = null
    private val early = ArrayList<RTCSignal>()
    private var restoreScale: Double? = null
    private var cursor = Pt(0.0, 0.0)
    private var directOnly = prefs.getString("transport", "auto") == "direct" || "webrtc" !in model.capabilities

    init { player.onFrame = { if (!live) { live = true; fallback?.cancel() } }; player.onSignal = { link.send("rtc", it) }
        player.onStuck = { link.send("stream.refresh", Empty()) }; player.onLost = { if (live) { directOnly = true; reopen() } } }

    val isDesktop get() = geometry?.target?.kind == "display"
    val isTerminal get() = app in setOf("com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty")
    val title get() = if (isDesktop) "Desktop" else window?.title?.ifEmpty { null } ?: model.name(app)
    fun useTrackpad(on: Boolean) { trackpad = on; prefs.edit().putBoolean("trackpad", on).apply() }

    fun show(t: Target, app: String, w: WindowInfo?) {
        val v = viewport; val old = window
        if (t.kind == "display" && !isDesktop && old != null && v != null) previous = Triple(this.app, old, v.scale)
        this.app = app; window = w; dialog = null; focus = null; fitted = false
        begin(t, directOnly)
    }
    fun backToWindow() { val p = previous ?: return; restoreScale = p.third; previous = null; show(Target("window", p.second.id), p.first, p.second) }

    private fun begin(t: Target, direct: Boolean) {
        starting?.cancel(); fallback?.cancel(); player.stop(); audio.stop()
        live = false; problem = null; wanted = t; geometry = null; viewport = null; following = true; early.clear(); overview = null; began = System.currentTimeMillis()
        transport = if (direct) "direct" else "webrtc"
        starting = scope.launch {
            try {
                if (direct || sound) openMedia() else { media?.close(); media = null }
                val cap = prefs.getInt("kbps", 0)
                val g = link.request<StreamRequest, StreamGeometry>("stream.start", StreamRequest(t, transport, kbps = if (cap > 0) cap else 20_000, audio = if (sound) true else null), 20_000)
                player.start(transport, g); apply(g)
                early.filter { it.stream == g.stream }.forEach(player::signal); early.clear()
                fallback = scope.launch {
                    if (direct) { delay(15_000); if (!live) problem = "No picture arrived from the Mac." }
                    else { delay(4000); if (!live) { directOnly = true; begin(t, true) } }
                }
            } catch (e: CancellationException) { throw e } catch (e: Exception) {
                if ((e as? WireError)?.code == "notFound") { model.report(e); model.leaveSession() } else problem = e.message ?: "Something went wrong."
            }
        }
    }
    /** Video stopped while the rest still works. Opens the same thing again at the same size. */
    private fun reopen() { restoreScale = viewport?.scale; retry() }
    private fun mediaClosed(l: Link?) { scope.launch {
        if (l == null || media !== l) return@launch
        media = null
        delay(500)   // if the Mac itself has gone, this session ends in the meantime
        if (media == null) reopen()
    } }
    fun retry() { wanted?.let { begin(it, directOnly) } }
    private suspend fun openMedia() {
        if (media?.open == true) return
        val h = model.host ?: return
        media = Link.open(model.unlocked(), listOf(link.address) + h.all, h.port, model.hello("media"), setUp = { l -> l.onClose = { mediaClosed(l) }; l.onFrame = { k, b -> if (k == VIDEO) player.direct(b) else if (k == AUDIO) audio.play(b) } }) { it.hex() == h.fingerprint }
    }
    fun end() { scope.cancel(); player.stop(); audio.stop(); media?.close(); link.send("stream.stop", Empty()) }

    fun received(m: Message) {
        when (m.type) {
            "stream.geometry" -> m.body<StreamGeometry>().let { if (it.stream == geometry?.stream) { player.resize(it); apply(it) } }
            "focus" -> {
                val f = m.body<Focus>(); if (geometry != null && f.stream != geometry?.stream) return
                val first = focus?.rect == null; focus = f
                val r = f.rect; val v = viewport
                if (following && r != null && v != null) viewport = if (first && System.currentTimeMillis() - began < 2000) v.center(r) else v.follow(r)
            }
            "dialog" -> dialog = m.body<DialogChanged>().dialog
            "rtc" -> m.body<RTCSignal>().let { if (geometry == null) early += it else if (it.stream == geometry?.stream) player.signal(it) }
            "input.rejected" -> say(m.body<InputRejected>().reason.message)
            "stream.stop" -> { val e = runCatching { m.body<WireError>().message }.getOrNull(); model.leaveSession(); model.notice = e }
        }
    }
    private fun apply(g: StreamGeometry) {
        geometry = g; val v = viewport; val r = focus?.rect
        viewport = if (v != null) v.resizeContent(g.frame.size).let { if (following && r != null) it.follow(r) else it }
        else { cursor = Pt(g.frame.w / 2, g.frame.h / 2); Viewport.open(g.frame.size, view, restoreScale ?: prefs.getFloat(scaleKey, 0f).toDouble().takeIf { it > 0 }, r).also { restoreScale = null } }
    }

    // Looking

    private val scaleKey get() = "scale." + if (isDesktop) "desktop" else app
    fun resized(w: Double, h: Double) { if (w > 0 && h > 0 && Dim(w, h) != view) { view = Dim(w, h); viewport = viewport?.resizeView(view, if (following) focus?.rect else null) } }
    val canPan get() = viewport?.let { it.visible.w < it.content.w - 1 || it.visible.h < it.content.h - 1 } ?: false
    fun pan(dx: Double, dy: Double) { val v = viewport ?: return; val n = v.pan(dx, dy); if (n.moved(v)) { viewport = n; following = false; map() } }
    fun zoom(f: Double, x: Double, y: Double, done: Boolean) { viewport = viewport?.zoom(f, x, y); overview = null; map(); if (done) viewport?.let { prefs.edit().putFloat(scaleKey, it.scale.toFloat()).apply() } }
    fun step(f: Double) = zoom(f, view.w / 2, view.h / 2, true)
    fun toggleOverview() {
        val v = viewport ?: return; val s = overview
        if (s != null) { viewport = v.zoom(s / v.scale, view.w / 2, view.h / 2).let { n -> focus?.rect?.let(n::center) ?: n }; overview = null }
        else { viewport = v.zoom(v.fitScale / v.scale, view.w / 2, view.h / 2); overview = v.scale }
    }
    /** Precise tap. Touching zooms in, a mark above the finger shows the spot, lifting clicks it and zooms back. */
    var precise by mutableStateOf(false); private set
    var mark by mutableStateOf<Pt?>(null); private set
    private var beforeLens: Viewport? = null
    fun togglePrecise() { precise = !precise; if (precise) say("Touch, slide to aim, lift to click") }
    fun lens(x: Double, y: Double, down: Boolean = false, up: Boolean = false, cancel: Boolean = false) {
        if (!live) return
        val at = Pt(x, max(y - 56, 0.0))
        if (down) viewport?.let { beforeLens = it; following = false; viewport = it.zoom(2.5, at.x, at.y) }
        mark = at
        if (!up && !cancel) return
        if (up) viewport?.toContent(at.x, at.y)?.let { cursor = it; send("click", it, "left", 1) }
        beforeLens?.let { viewport = it }; beforeLens = null; mark = null; precise = false; following = true
    }
    fun returnToFocus() { following = true; focus?.rect?.let { viewport = viewport?.center(it) } }
    fun lookAt(x: Double, y: Double) { viewport = viewport?.center(Rect(x, y, 0.0, 0.0)); following = false; map() }
    private fun map() { panning = true; panJob?.cancel(); panJob = scope.launch { delay(2000); panning = false } }
    fun say(s: String) { toast = s; toastJob?.cancel(); toastJob = scope.launch { delay(2500); toast = null } }

    // Input

    private fun send(kind: String, at: Pt? = null, button: String? = null, count: Int? = null, delta: Pt? = null, key: String? = null, mods: List<String>? = null) {
        val g = geometry ?: return
        if (live) link.send("input", Input(++seq, g.stream, g.revision, kind, at, button, count, delta, key, mods?.ifEmpty { null }))
    }
    fun click(x: Double, y: Double, button: String = "left", count: Int = 1, mods: List<String> = emptyList()) { val p = (if (trackpad) cursor else viewport?.toContent(x, y)) ?: return; cursor = p; send("click", p, button, count, mods = mods) }
    fun drag(kind: String, x: Double, y: Double) {
        val v = viewport ?: return
        if (!trackpad) cursor = Pt(min(max(v.origin.x + x / v.scale, 0.0), v.content.w - 1), min(max(v.origin.y + y / v.scale, 0.0), v.content.h - 1))
        send(kind, cursor, "left")
    }
    private var lastMove = 0L
    private fun due(): Boolean { val n = System.nanoTime(); return (n - lastMove > 16_000_000).also { if (it) lastMove = n } }
    fun hover(x: Double, y: Double) { val p = viewport?.toContent(x, y) ?: return; if (due()) { cursor = p; send("move", p) } }
    fun moveCursor(dx: Double, dy: Double) {
        val v = viewport ?: return; val k = 1 + min(hypot(dx, dy) / 12, 2.0)
        cursor = Pt(min(max(cursor.x + dx * k / v.scale, 0.0), v.content.w - 1), min(max(cursor.y + dy * k / v.scale, 0.0), v.content.h - 1))
        viewport = v.follow(Rect(cursor.x, cursor.y, 1.0, 1.0), 0.1); following = false
        if (due()) send("move", cursor)
    }
    private var rx = 0.0; private var ry = 0.0
    fun scroll(dx: Double, dy: Double, x: Double, y: Double) {
        val v = viewport ?: return; val p = (if (trackpad) cursor else v.toContent(x, y)) ?: return
        rx += dx / v.scale; ry += dy / v.scale
        if ((abs(rx) >= 1 || abs(ry) >= 1) && due()) { send("scroll", p, delta = Pt(round(rx), round(ry))); rx = 0.0; ry = 0.0 }
    }
    fun key(k: String, mods: List<String> = emptyList()) { if (!following) returnToFocus(); send("key", key = k, mods = mods) }
    fun type(s: String) { if (!following) returnToFocus(); scope.launch { runCatching { insert(s) }.onFailure { say(it.message ?: "Not sent") } } }
    suspend fun insert(s: String) {
        val g = geometry
        if (!live || g == null) throw WireError("stale", "The window isn’t showing yet.")
        link.request<InsertText, Empty>("text.insert", InsertText(g.stream, g.revision, s), 30_000)
    }

    // Everything else

    suspend fun read(source: String): ReadResult {
        val g = geometry; val v = viewport?.visible
        if (g == null || v == null) throw WireError("stale", "The window isn’t showing yet.")
        val x = max(v.x, 0.0); val y = max(v.y, 0.0)
        return link.request("read", ReadRequest(g.stream, source, if (source == "ocr") Rect(x, y, min(v.x + v.w, g.frame.w) - x, min(v.y + v.h, g.frame.h) - y) else null), 20_000)
    }
    fun press(d: Dialog, b: DialogButton) { dialog = null; scope.launch { runCatching { link.request<DialogPress, Empty>("dialog.press", DialogPress(d.id, b.id)) }.onFailure { say(it.message ?: "Not pressed") } } }
    fun act(w: WindowInfo, a: String) { scope.launch { runCatching { link.request<WindowAction, Empty>("window.action", WindowAction(w.id, a)) }.onFailure(model::report); delay(400); model.refresh() } }
    fun toggleFit() {
        val g = geometry ?: return; val v = viewport ?: return
        val s = if (fitted) null else Dim(round(view.w / Viewport.READABLE), v.content.h)
        scope.launch { runCatching { link.request<FitRequest, Empty>("fit", FitRequest(g.stream, s)) }.onSuccess { fitted = !fitted }.onFailure(model::report) }
    }
    fun getClipboard(c: Context) { scope.launch {
        runCatching {
            val r = link.request<Empty, ClipboardContent>("clipboard.get", Empty(), 60_000)
            if (r.text != null) { copy(c, r.text); say("Copied from the Mac") }
            else if (r.png != null) { val f = Files.shared(c, "clipboard.png"); f.writeBytes(r.png); c.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newUri(c.contentResolver, "Mac", Files.uri(c, f))); say("Picture copied from the Mac") }
            else say("The Mac’s clipboard is empty")
        }.onFailure(model::report)
    } }
    fun sendClipboard(c: Context) { scope.launch {
        runCatching {
            val i = c.getSystemService(ClipboardManager::class.java).primaryClip?.getItemAt(0)
            val png = i?.uri?.takeIf { u -> c.contentResolver.getType(u)?.startsWith("image/") == true }?.let { u ->
                withContext(Dispatchers.IO) { c.contentResolver.openInputStream(u)?.use(BitmapFactory::decodeStream)?.let { b -> java.io.ByteArrayOutputStream().also { b.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray() } } }
            if ((png?.size ?: 0) > 12 shl 20) throw WireError("tooLarge", "That picture is too big to send.")
            val text = if (png == null) i?.coerceToText(c)?.toString() else null
            if (png == null && text.isNullOrEmpty()) say("Nothing to send") else { link.request<ClipboardContent, Empty>("clipboard.set", ClipboardContent(text, png), 60_000); say("Sent to the Mac’s clipboard") }
        }.onFailure(model::report)
    } }
    fun toggleSound() { sound = !sound; geometry?.let { restoreScale = viewport?.scale; begin(it.target, transport == "direct") } }

    companion object {
        /** Marked sensitive, so Android doesn't show it in the clipboard preview. */
        fun copy(c: Context, s: String) {
            val d = ClipData.newPlainText("Mac", s)
            if (Build.VERSION.SDK_INT >= 33) d.description.extras = PersistableBundle().apply { putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true) }
            c.getSystemService(ClipboardManager::class.java).setPrimaryClip(d)
        }
    }
}
