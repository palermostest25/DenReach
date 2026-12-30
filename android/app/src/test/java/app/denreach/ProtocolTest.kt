package app.denreach

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

/** Runs the fixtures the Swift tests run. */
class ProtocolTest {
    private fun fixture(n: String) = javaClass.classLoader!!.getResource(n)!!.readText()

    @Test fun messages() {
        val all = wire.parseToJsonElement(fixture("messages.json")).jsonObject
        fun m(k: String) = Message.parse(all[k].toString().encodeToByteArray())
        assertEquals("control", m("hello").body<Hello>().role)
        assertEquals("locked", m("welcome").body<Welcome>().state.desktop)
        val c = m("catalog"); assertEquals(3, c.re)
        val w = c.body<Catalog>().windows[0]; assertEquals(4294967295L, w.id); assertEquals("héllo – 👋", w.title); assertEquals(-20.5, w.frame.y, 0.0)
        assertEquals(Dim(2000.0, 1400.0), m("geometry").body<StreamGeometry>().pixels)
        assertEquals(listOf("cmd", "shift"), m("input").body<Input>().mods)
        assertEquals("stale", m("rejected").body<InputRejected>().reason.code)
        assertEquals("somethingNew", m("unknownCode").body<WireError>().code)
        assertEquals("Save?", m("dialog").body<DialogChanged>().dialog?.title)
        assertNull(m("dialogClosed").body<DialogChanged>().dialog)
        assertEquals("a\n    b\t\"c\"", m("read").body<ReadResult>().text)
        assertNotNull(m("fileEnd").body<FileEnd>().sha256)
    }

    @Test fun envelope() {
        val i = Input(1, 2, 3, "key", key = "c", mods = listOf("cmd"))
        val m = Message.parse(Message.encode("input", i, 4))
        assertEquals("input", m.type); assertEquals(4, m.id); assertEquals(i, m.body<Input>())
        assertFalse("nulls are left out", Message.encode("input", i).decodeToString().contains("null"))
    }

    @Test fun pairing() {
        val f = wire.parseToJsonElement(fixture("pairing.json")).jsonObject
        fun s(k: String) = f[k]!!.jsonPrimitive.content
        val fp = ByteArray(32) { it.toByte() }
        for (k in listOf("code", "sloppyCode")) { val c = PairingCode.parse(s(k))!!; assertTrue(c.matches(fp)); assertEquals(s("token"), c.token.hex()) }
        assertNull(PairingCode.parse(s("code").dropLast(1)))
        val l = PairingLink.parse(s("link"))!!
        assertEquals(s("fingerprint"), l.fingerprint.hex()); assertEquals(s("token"), l.token.hex()); assertEquals("My Mac", l.name)
        assertEquals(listOf("192.168.1.2", "fd00::1"), l.addresses)
        val b = s("videoHeader").chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        assertEquals(VideoHeader(true, 2, 5, 0x01020304), VideoHeader.parse(b))
    }

    @Serializable data class Step(val op: String, val p: Pt? = null, val by: Double? = null, val rect: Rect? = null, val size: Dim? = null)
    @Serializable data class Case(val name: String, val content: Dim, val view: Dim, val preferred: Double? = null, val focus: Rect? = null, val steps: List<Step>, val scale: Double, val origin: Pt)

    @Test fun viewport() {
        val cases = wire.decodeFromString<List<Case>>(fixture("viewport.json")); assertTrue(cases.size >= 9)
        for (c in cases) {
            var v = Viewport.open(c.content, c.view, c.preferred, c.focus)
            for (s in c.steps) v = when (s.op) {
                "pan" -> v.pan(s.p!!.x, s.p.y); "zoom" -> v.zoom(s.by!!, s.p!!.x, s.p.y); "follow" -> v.follow(s.rect!!)
                "view" -> v.resizeView(s.size!!, s.rect); "content" -> v.resizeContent(s.size!!); else -> error(s.op)
            }
            assertEquals(c.name, c.scale, v.scale, 1e-6); assertEquals(c.name, c.origin.x, v.origin.x, 1e-6); assertEquals(c.name, c.origin.y, v.origin.y, 1e-6)
        }
    }
}
