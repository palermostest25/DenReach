package app.denreach

import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.serialization.Serializable
import java.io.DataInputStream
import java.io.File
import java.io.RandomAccessFile
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.security.Principal
import java.security.PrivateKey
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import javax.net.ssl.*

fun sha256(b: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(b)

class DeviceIdentity(val key: PrivateKey, val certificate: X509Certificate)

@Serializable data class PairedHost(val name: String, val fingerprint: String, val addresses: List<String>, val port: Int, val own: List<String> = emptyList()) {
    val all get() = (own + addresses).distinct()
    companion object {
        fun saved(c: android.content.Context) = prefs(c).getString("hosts", null)?.let { runCatching { wire.decodeFromString<List<PairedHost>>(it) }.getOrNull() } ?: emptyList()
        fun current(c: android.content.Context) = saved(c).let { l -> l.firstOrNull { it.fingerprint == prefs(c).getString("host", null) } ?: l.firstOrNull() }
        fun prefs(c: android.content.Context) = c.getSharedPreferences("denreach", android.content.Context.MODE_PRIVATE)!!
    }
}

private const val JSON = 0
const val VIDEO = 1
const val AUDIO = 2
const val FILE = 3

/** One authenticated connection. Nothing is ever resent: a request that loses its connection fails. */
class Link private constructor(private val socket: SSLSocket, val fingerprint: ByteArray, private val scope: CoroutineScope) {
    lateinit var welcome: Welcome private set
    var onMessage: (Message) -> Unit = {}
    var onFrame: (Int, ByteArray) -> Unit = { _, _ -> }
    var onClose: (WireError?) -> Unit = {}
    @Volatile var roundTrip: Long? = null; private set
    @Volatile var open = true; private set
    val address: String get() = socket.inetAddress?.hostAddress?.substringBefore('%') ?: ""
    private val out = Channel<ByteArray>(Channel.UNLIMITED)
    private val waiting = ConcurrentHashMap<Int, CompletableDeferred<Message>>()
    private val next = AtomicInteger(1)
    @Volatile private var last = System.nanoTime()
    private var pinged = 0L
    private var reason: WireError? = null

    private fun frame(kind: Int, b: ByteArray) = ByteBuffer.allocate(b.size + 5).putInt(b.size).put(kind.toByte()).put(b).array()
    fun sendRaw(b: ByteArray) { out.trySend(frame(JSON, b)) }
    fun sendFrame(kind: Int, b: ByteArray) { out.trySend(frame(kind, b)) }
    inline fun <reified B> send(type: String, body: B) = sendRaw(Message.encode(type, body))

    suspend inline fun <reified B, reified R> request(type: String, body: B, timeout: Long = 15_000): R = requestRaw(timeout) { Message.encode(type, body, it) }.body()
    suspend fun requestRaw(timeout: Long, encode: (Int) -> ByteArray): Message {
        if (!open) throw WireError("failed", "The connection was lost")
        val id = next.incrementAndGet(); val d = CompletableDeferred<Message>()
        waiting[id] = d
        try {
            sendRaw(encode(id))
            return withTimeoutOrNull(timeout) { d.await() } ?: throw WireError("failed", "The Mac didn’t answer")
        } finally { waiting.remove(id) }
    }

    private fun read(input: DataInputStream): Pair<Int, ByteArray> {
        val n = input.readInt()
        if (n < 0 || n > 24 shl 20) throw java.io.IOException("bad frame")
        val k = input.readUnsignedByte(); val b = ByteArray(n); input.readFully(b)
        last = System.nanoTime()
        return k to b
    }

    private fun run(input: DataInputStream) {
        scope.launch(Dispatchers.IO) { try { val o = socket.outputStream; for (b in out) o.write(b) } catch (_: Exception) { socket.closeQuietly() } }
        scope.launch {
            while (open) {
                if (pinged == 0L) pinged = System.nanoTime()
                send("ping", Empty()); delay(2000)
                if (System.nanoTime() - last > 8_000_000_000) socket.closeQuietly()
            }
        }
        scope.launch(Dispatchers.IO) {
            try { while (true) { val (k, b) = read(input); if (k == JSON) handle(Message.parse(b)) else onFrame(k, b) } } catch (_: Exception) {}
            open = false; out.close(); socket.closeQuietly()
            waiting.values.forEach { it.completeExceptionally(WireError("failed", "The connection was lost")) }
            onClose(reason)
        }
    }
    private fun handle(m: Message) {
        val re = m.re
        when {
            m.type == "pong" -> { roundTrip = (System.nanoTime() - pinged) / 1_000_000; pinged = 0 }
            re != null -> waiting.remove(re)?.let { if (m.type == "error") it.completeExceptionally(m.body<WireError>()) else it.complete(m) }
            else -> { if (m.type == "bye") reason = runCatching { m.body<WireError>() }.getOrNull(); onMessage(m) }
        }
    }
    fun close() { if (open) { send("bye", Empty()); scope.launch { delay(100); socket.closeQuietly() } } }

    companion object {
        private fun Socket.closeQuietly() { runCatching { close() } }

        private fun dial(id: DeviceIdentity, address: String, port: Int, pin: (ByteArray) -> Boolean): Pair<SSLSocket, ByteArray> {
            var seen: ByteArray? = null; var wrong = false
            val trust = object : X509ExtendedTrustManager() {
                // Pinning by fingerprint replaces names and authorities entirely.
                fun check(c: Array<X509Certificate>) { val f = sha256(c[0].encoded); if (!pin(f)) { wrong = true; throw CertificateException("not the paired Mac") }; seen = f }
                override fun checkServerTrusted(c: Array<X509Certificate>, a: String) = check(c)
                override fun checkServerTrusted(c: Array<X509Certificate>, a: String, s: Socket) = check(c)
                override fun checkServerTrusted(c: Array<X509Certificate>, a: String, e: SSLEngine) = check(c)
                override fun checkClientTrusted(c: Array<X509Certificate>, a: String) = throw CertificateException()
                override fun checkClientTrusted(c: Array<X509Certificate>, a: String, s: Socket) = throw CertificateException()
                override fun checkClientTrusted(c: Array<X509Certificate>, a: String, e: SSLEngine) = throw CertificateException()
                override fun getAcceptedIssuers() = emptyArray<X509Certificate>()
            }
            val keys = object : X509ExtendedKeyManager() {
                override fun chooseClientAlias(t: Array<String>?, i: Array<Principal>?, s: Socket?) = "k"
                override fun chooseEngineClientAlias(t: Array<String>?, i: Array<Principal>?, e: SSLEngine?) = "k"
                override fun getCertificateChain(a: String?) = arrayOf(id.certificate)
                override fun getPrivateKey(a: String?) = id.key
                override fun getClientAliases(t: String?, i: Array<Principal>?) = arrayOf("k")
                override fun getServerAliases(t: String?, i: Array<Principal>?) = emptyArray<String>()
                override fun chooseServerAlias(t: String?, i: Array<Principal>?, s: Socket?): String? = null
            }
            val ctx = SSLContext.getInstance("TLSv1.3").apply { init(arrayOf(keys), arrayOf(trust), null) }
            val plain = Socket()
            try {
                plain.connect(InetSocketAddress(address, port), 6000); plain.tcpNoDelay = true; plain.soTimeout = 8000
                val s = ctx.socketFactory.createSocket(plain, address, port, true) as SSLSocket
                s.enabledProtocols = arrayOf("TLSv1.3"); s.startHandshake(); s.soTimeout = 0
                return s to seen!!
            } catch (e: Exception) {
                plain.closeQuietly()
                if (wrong) throw WireError("unpaired", "A different computer answered at this address")
                throw e
            }
        }

        /** Tries every address, a little apart, and keeps the first that proves it is the pinned host. */
        suspend fun open(id: DeviceIdentity, addresses: List<String>, port: Int, hello: Hello, onWaiting: () -> Unit = {}, setUp: (Link) -> Unit = {}, pin: (ByteArray) -> Boolean): Link = withContext(Dispatchers.IO) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
            val list = addresses.map { it.trim() }.filter { it.isNotEmpty() }.distinct()
            if (list.isEmpty()) throw WireError("notFound", "No address to try")
            val results = Channel<Result<Pair<SSLSocket, ByteArray>>>(Channel.UNLIMITED)
            var won = false; val lock = Any()
            list.forEachIndexed { i, a -> scope.launch(Dispatchers.IO) {
                delay(i * 150L)
                if (synchronized(lock) { won }) return@launch
                val r = runCatching { dial(id, a, port, pin) }
                val late = r.isSuccess && synchronized(lock) { won.also { won = true } }
                if (late) r.getOrNull()!!.first.closeQuietly() else results.trySend(r)
            } }
            var got: Pair<SSLSocket, ByteArray>? = null; var error: Throwable? = null
            repeat(list.size) {
                if (got == null) results.receive().onSuccess { got = it }.onFailure { if ((error as? WireError)?.code != "unpaired") error = it }
            }
            val (s, fp) = got ?: throw error!!
            val l = Link(s, fp, scope)
            try {
                s.outputStream.write(l.frame(JSON, Message.encode("hello", hello)))
                val input = DataInputStream(s.inputStream.buffered(256 shl 10))
                s.soTimeout = 70_000   // someone has to walk to the Mac and press Allow
                while (true) {
                    val m = Message.parse(l.read(input).second)
                    if (m.type == "error") throw m.body<WireError>()
                    if (m.type == "pairing.waiting") onWaiting()
                    if (m.type == "welcome") { l.welcome = m.body(); break }
                }
                s.soTimeout = 0
                setUp(l); l.run(input); l
            } catch (e: Exception) { s.closeQuietly(); throw if (e is WireError) e else WireError("failed", "The Mac closed the connection") }
        }
    }
}

/** Downloads over their own connection, so they never delay input. */
class FileLink(private val link: Link) {
    private var sink: RandomAccessFile? = null
    private var hash = MessageDigest.getInstance("SHA-256")
    private var got = 0L
    private var end: CompletableDeferred<FileEnd>? = null
    private var progress: (Long) -> Unit = {}
    val open get() = link.open

    companion object {
        suspend fun open(id: DeviceIdentity, h: PairedHost, hello: Hello): FileLink {
            lateinit var f: FileLink
            Link.open(id, h.all, h.port, hello, setUp = { l ->
                f = FileLink(l)
                l.onFrame = { k, b -> if (k == FILE) f.write(b) }
                l.onMessage = { m -> if (m.type == "file.end") f.end?.complete(m.body()) }
                l.onClose = { f.end?.completeExceptionally(it ?: WireError("failed", "The connection was lost")) }
            }) { it.hex() == h.fingerprint }
            return f
        }
    }
    suspend fun roots(): List<FileRoot> = link.request<Empty, FileRoots>("file.roots", Empty()).roots
    suspend fun list(r: FileRef): List<FileEntry> = link.request<FileRef, FileList>("file.list", r).entries
    fun close() = link.close()
    private fun write(b: ByteArray) { sink?.write(b); hash.update(b); got += b.size; progress(got) }

    /** Continues `partial` when `version` still matches. Throws unless the finished file's SHA-256 matches the Mac's. */
    suspend fun download(r: FileRef, partial: File, version: String?, onVersion: (FileStart) -> Unit, onProgress: (Long) -> Unit) = withContext(Dispatchers.IO) {
        hash = MessageDigest.getInstance("SHA-256"); got = 0
        if (version == null) partial.delete()
        else partial.inputStream().use { i -> val b = ByteArray(1 shl 20); while (true) { val n = i.read(b); if (n < 0) break; hash.update(b, 0, n); got += n } }
        val d = CompletableDeferred<FileEnd>(); end = d; progress = onProgress
        RandomAccessFile(partial, "rw").use { f ->
            f.seek(got); sink = f
            try {
                val s = link.request<FileRead, FileStart>("file.read", FileRead(r, got, version)); onVersion(s)
                val e = d.await()
                e.error?.let { throw it }
                if (got != s.size || hash.digest().hex() != e.sha256) throw WireError("changed", "The file didn’t arrive intact. Try again.")
            } catch (e: CancellationException) { link.close(); throw e } finally { sink = null }
        }
    }
}
