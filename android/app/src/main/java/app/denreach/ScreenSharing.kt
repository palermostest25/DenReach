package app.denreach

import kotlinx.coroutines.*
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.PipedInputStream
import java.io.PipedOutputStream
import java.math.BigInteger
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.zip.Inflater
import javax.crypto.Cipher
import javax.crypto.spec.SecretKeySpec

const val SCREEN_SHARING = 4

/**
 * A small viewer for macOS's own Screen Sharing, used only to get past the lock screen.
 * It runs inside the paired TLS connection, which is what protects it: the sign-in below is Apple's older VNC scheme and
 * wouldn't be safe on its own. macOS checks the account, not DenReach. The name and password are used once and never stored.
 */
class ScreenSharing(private val send: (ByteArray) -> Unit) {
    var width = 0; private set
    var height = 0; private set
    /** ARGB. Changes on the reading thread, inside [run]. */
    var pixels = IntArray(0); private set
    private val feed = PipedOutputStream()
    private val input = DataInputStream(PipedInputStream(feed, 1 shl 20))
    private val inflater = Inflater()

    fun received(b: ByteArray) { runCatching { feed.write(b); feed.flush() } }
    fun ended() { runCatching { feed.close() } }
    private fun out(f: DataOutputStream.() -> Unit) = send(ByteArrayOutputStream().also { DataOutputStream(it).f() }.toByteArray())
    private fun bytes(n: Int): ByteArray { if (n !in 0..(200 shl 20)) throw WireError("tooLarge", "Too much data."); return ByteArray(n).also(input::readFully) }

    fun signIn(user: String, password: String) {
        if (!bytes(12).decodeToString().startsWith("RFB ")) throw WireError("unsupported", "That isn’t Screen Sharing.")
        send("RFB 003.008\n".encodeToByteArray())
        val n = input.readUnsignedByte()
        if (n == 0) throw WireError("failed", bytes(input.readInt()).decodeToString())
        if (30.toByte() !in bytes(n)) throw WireError("unsupported", "This macOS doesn’t offer a sign-in DenReach knows.")
        send(byteArrayOf(30))
        // Diffie-Hellman, then the name and password under AES-128 keyed with MD5 of the shared secret.
        val g = BigInteger.valueOf(input.readUnsignedShort().toLong()); val len = input.readUnsignedShort()
        if (len !in 64..1024) throw WireError("failed", "Unexpected sign-in parameters.")
        val p = BigInteger(1, bytes(len)); val theirs = BigInteger(1, bytes(len)); val random = SecureRandom()
        val x = BigInteger(len * 8, random)
        fun fixed(v: BigInteger) = v.toByteArray().let { b -> ByteArray(len).also { o -> val c = minOf(b.size, len); b.copyInto(o, len - c, b.size - c) } }
        val key = MessageDigest.getInstance("MD5").digest(fixed(theirs.modPow(x, p)))
        val plain = ByteArray(128).also(random::nextBytes)
        listOf(0 to user, 64 to password).forEach { (at, s) ->
            val b = s.encodeToByteArray(); if (b.size > 63) throw WireError("tooLarge", "Screen Sharing allows at most 63 characters.")
            b.copyInto(plain, at); plain[at + b.size] = 0
        }
        val c = Cipher.getInstance("AES/ECB/NoPadding").apply { init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES")) }.doFinal(plain)
        plain.fill(0)
        send(c + fixed(g.modPow(x, p)))
        if (input.readInt() != 0) throw WireError("notAllowed", "macOS didn’t accept that name and password, or this account isn’t allowed to use Screen Sharing.")
        send(byteArrayOf(1))   // share with anyone already connected
        size(input.readUnsignedShort(), input.readUnsignedShort()); bytes(16); bytes(input.readInt())
        out { write(byteArrayOf(0, 0, 0, 0, 32, 24, 0, 1)); repeat(3) { writeShort(255) }; write(byteArrayOf(16, 8, 0, 0, 0, 0)) }   // BGRX
        out { write(byteArrayOf(2, 0)); writeShort(3); writeInt(6); writeInt(0); writeInt(-223) }                                    // zlib, raw, desktop size
        ask(false)
        out { writeByte(5); writeByte(0); writeShort(width / 2); writeShort(height / 2) }   // wakes the display
    }
    private fun size(w: Int, h: Int) { width = w; height = h; pixels = IntArray(w * h) }
    private fun ask(incremental: Boolean) = out { writeByte(3); writeByte(if (incremental) 1 else 0); writeInt(0); writeShort(width); writeShort(height) }

    /** Reads pictures until the connection ends. */
    fun run(updated: () -> Unit) {
        while (true) when (val t = input.readUnsignedByte()) {
            0 -> {
                input.readByte(); var asked = false
                repeat(input.readUnsignedShort()) {
                    val x = input.readUnsignedShort(); val y = input.readUnsignedShort(); val w = input.readUnsignedShort(); val h = input.readUnsignedShort(); val e = input.readInt()
                    if (e == -223) { size(w, h); ask(false); asked = true; return@repeat }
                    if (x + w > width || y + h > height) throw WireError("failed", "Screen Sharing sent a bad picture.")
                    val raw = when (e) { 0 -> bytes(w * h * 4); 6 -> inflate(bytes(input.readInt()), w * h * 4); else -> throw WireError("unsupported", "Screen Sharing sent an unknown picture format.") }
                    var i = 0
                    for (r in y until y + h) for (q in r * width + x until r * width + x + w) { pixels[q] = (0xff shl 24) or (raw[i + 2].toInt() and 255 shl 16) or (raw[i + 1].toInt() and 255 shl 8) or (raw[i].toInt() and 255); i += 4 }
                }
                updated(); if (!asked) ask(true)
            }
            1 -> { bytes(3); bytes(6 * input.readUnsignedShort()) }
            2 -> {}
            3 -> { bytes(3); bytes(input.readInt()) }
            else -> throw WireError("unsupported", "Screen Sharing sent an unknown message ($t).")
        }
    }
    /** One zlib stream runs through every rectangle. */
    private fun inflate(d: ByteArray, size: Int): ByteArray {
        val o = ByteArray(size); var n = 0; inflater.setInput(d)
        while (n < size) { val k = inflater.inflate(o, n, size - n); if (k == 0) throw WireError("failed", "Screen Sharing sent a damaged picture."); n += k }
        return o
    }

    fun tap(x: Int, y: Int) { for (b in listOf(0, 1, 0)) out { writeByte(5); writeByte(b); writeShort(x.coerceIn(0, width - 1)); writeShort(y.coerceIn(0, height - 1)) } }
    /** X11 key numbers: Latin-1 is itself, everything else in Unicode is offset. */
    fun key(sym: Int) { for (d in listOf(1, 0)) out { writeByte(4); writeByte(d); writeShort(0); writeInt(sym) } }
    fun type(s: String) = s.codePoints().forEach { key(if (it < 0x100) it else 0x01000000 or it) }

    companion object {
        const val RETURN = 0xff0d
        suspend fun open(id: DeviceIdentity, h: PairedHost, hello: Hello, user: String, password: String): Pair<Link, ScreenSharing> {
            lateinit var s: ScreenSharing
            val l = Link.open(id, h.all, h.port, hello, setUp = { l -> s = ScreenSharing { l.sendFrame(SCREEN_SHARING, it) }; l.onFrame = { k, b -> if (k == SCREEN_SHARING) s.received(b) }; l.onClose = { s.ended() } }) { it.hex() == h.fingerprint }
            try { withContext(Dispatchers.IO) { s.signIn(user, password) } } catch (e: Exception) { l.close(); throw e as? WireError ?: WireError("failed", "Screen Sharing closed the connection.") }
            return l to s
        }
    }
}
