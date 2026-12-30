package app.denreach

import org.junit.Assert.*
import org.junit.Test
import java.io.*
import java.math.BigInteger
import java.security.MessageDigest
import java.util.zip.Deflater
import javax.crypto.Cipher
import javax.crypto.spec.SecretKeySpec
import kotlin.concurrent.thread

/** A stand-in for macOS Screen Sharing, checking the sign-in and the picture. The real one is tested on a Mac in CI. */
class ScreenSharingTest {
    private class Server(val accept: Boolean) {
        val fromClient = PipedOutputStream(); val input = DataInputStream(PipedInputStream(fromClient, 1 shl 16))
        lateinit var client: ScreenSharing
        var user = ""; var password = ""; val keys = ArrayList<Int>()
        private fun say(f: DataOutputStream.() -> Unit) = client.received(ByteArrayOutputStream().also { DataOutputStream(it).f() }.toByteArray())
        fun run() {
            say { write("RFB 003.889\n".encodeToByteArray()) }; ByteArray(12).also(input::readFully)
            say { write(byteArrayOf(4, 30, 33, 36, 35)) }; assertEquals(30, input.read())
            // The 1024-bit group from RFC 2409.
            val p = BigInteger("FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF", 16)
            val x = BigInteger(1000, java.util.Random(1)); val g = BigInteger.TWO
            fun fixed(b: BigInteger) = b.toByteArray().takeLast(128).toByteArray().let { ByteArray(128 - it.size) + it }
            say { writeShort(2); writeShort(128); write(fixed(p)); write(fixed(g.modPow(x, p))) }
            val c = ByteArray(128).also(input::readFully); val theirs = BigInteger(1, ByteArray(128).also(input::readFully))
            val key = MessageDigest.getInstance("MD5").digest(fixed(theirs.modPow(x, p)))
            val plain = Cipher.getInstance("AES/ECB/NoPadding").apply { init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES")) }.doFinal(c)
            fun text(at: Int) = plain.drop(at).takeWhile { it != 0.toByte() }.toByteArray().decodeToString()
            user = text(0); password = text(64)
            say { writeInt(if (accept) 0 else 1) }; if (!accept) return
            input.read(); say { writeShort(2); writeShort(2); write(ByteArray(16)); writeInt(3); write("Mac".encodeToByteArray()) }
            ByteArray(20 + 16 + 10 + 6).also(input::readFully)
            val z = Deflater()
            fun rect(y: Int, b: ByteArray) = say {
                val o = ByteArray(200); z.setInput(b); val n = z.deflate(o, 0, 200, Deflater.SYNC_FLUSH)
                write(byteArrayOf(0, 0)); writeShort(1); writeShort(0); writeShort(y); writeShort(2); writeShort(1); writeInt(6); writeInt(n); write(o, 0, n)
            }
            rect(0, byteArrayOf(1, 2, 3, 0, -1, 0, 0, 0)); rect(1, byteArrayOf(0, 0, -1, 0, 9, 9, 9, 0))
            ByteArray(10).also(input::readFully)
            repeat(4) { input.read(); input.read(); input.readShort(); keys += input.readInt() }
            client.ended()
        }
    }
    private fun session(accept: Boolean, f: (ScreenSharing, Server) -> Unit) {
        val s = Server(accept); val c = ScreenSharing { s.fromClient.write(it); s.fromClient.flush() }; s.client = c
        val t = thread { s.run() }; f(c, s); t.join(5000)
    }

    @Test fun signsInAndShowsPictures() = session(true) { c, s ->
        c.signIn("someone", "pässword")
        assertEquals("someone", s.user); assertEquals("pässword", s.password); assertEquals(2, c.width)
        var n = 0
        assertThrows(IOException::class.java) { c.run { if (++n == 2) c.type("a€") } }
        assertArrayEquals(intArrayOf(0xff030201.toInt(), 0xff0000ff.toInt(), 0xffff0000.toInt(), 0xff090909.toInt()), c.pixels)
        assertEquals(listOf(0x61, 0x61, 0x010020ac, 0x010020ac), s.keys)
    }
    @Test fun wrongPassword() = session(false) { c, _ -> assertEquals("notAllowed", assertThrows(WireError::class.java) { c.signIn("someone", "wrong") }.code) }
}
