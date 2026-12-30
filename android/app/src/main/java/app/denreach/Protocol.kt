package app.denreach

import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.*
import java.nio.ByteBuffer
import java.util.Base64

// The same protocol as Sources/DenReachProtocol, checked against protocol/fixtures.

const val PROTOCOL_VERSION = 1
const val DEFAULT_PORT = 47820
const val SERVICE = "_denreach._tcp"

val wire = Json { ignoreUnknownKeys = true; explicitNulls = false; encodeDefaults = true }

object Bytes : KSerializer<ByteArray> {
    override val descriptor = PrimitiveSerialDescriptor("Bytes", PrimitiveKind.STRING)
    override fun serialize(encoder: Encoder, value: ByteArray) = encoder.encodeString(Base64.getEncoder().encodeToString(value))
    override fun deserialize(decoder: Decoder): ByteArray = Base64.getDecoder().decode(decoder.decodeString())
}

@Serializable data class Pt(val x: Double, val y: Double)
@Serializable data class Dim(val w: Double, val h: Double)
@Serializable data class Rect(val x: Double, val y: Double, val w: Double, val h: Double) { val size get() = Dim(w, h) }

@Serializable class Empty
@Serializable data class WireError(val code: String, override val message: String) : Exception(message)

@Serializable data class Hello(val version: Int = PROTOCOL_VERSION, val role: String, val device: String, val platform: String = "android", val session: String? = null, val pairing: String? = null, val takeover: Boolean? = null)
@Serializable data class HostState(val desktop: String, val screenRecording: Boolean, val accessibility: Boolean, val onPower: Boolean, val awakeUntil: Double? = null)
@Serializable data class Welcome(val version: Int, val host: String, val session: String, val capabilities: List<String>, val state: HostState, val addresses: List<String>)

@Serializable data class AppInfo(val id: String, val name: String, val running: Boolean, val dock: Boolean)
@Serializable data class WindowInfo(val id: Long, val app: String, val title: String, val frame: Rect, val minimised: Boolean, val actions: List<String>)
@Serializable data class DisplayInfo(val id: Long, val name: String, val frame: Rect, val scale: Double)
@Serializable data class Catalog(val apps: List<AppInfo>, val windows: List<WindowInfo>, val displays: List<DisplayInfo>)
@Serializable data class AppRef(val app: String)
@Serializable class Icon(@Serializable(Bytes::class) val png: ByteArray)
@Serializable data class WindowRef(val window: Long? = null)
@Serializable data class WindowAction(val window: Long, val action: String)

@Serializable data class Target(val kind: String, val id: Long)
@Serializable data class StreamRequest(val target: Target, val transport: String, val fps: Int = 60, val kbps: Int = 20_000, val audio: Boolean? = null)
@Serializable data class StreamGeometry(val stream: Int, val revision: Int, val target: Target, val frame: Rect, val scale: Double, val pixels: Dim)
@Serializable data class RTCSignal(val stream: Int, val sdp: String? = null, val candidate: String? = null, val mid: String? = null, val line: Int? = null)
@Serializable data class Focus(val stream: Int, val rect: Rect? = null, val editable: Boolean, val secure: Boolean)
@Serializable data class Input(val seq: Int, val stream: Int, val revision: Int, val kind: String, val at: Pt? = null, val button: String? = null, val count: Int? = null, val delta: Pt? = null, val key: String? = null, val mods: List<String>? = null)
@Serializable data class InputRejected(val seq: Int, val reason: WireError)
@Serializable data class InsertText(val stream: Int, val revision: Int, val text: String)
@Serializable data class ReadRequest(val stream: Int, val source: String, val region: Rect? = null)
@Serializable data class ReadResult(val source: String, val text: String, val monospaced: Boolean, val partial: Boolean)
@Serializable data class DialogButton(val id: Int, val title: String, val isDefault: Boolean, val isCancel: Boolean)
@Serializable data class Dialog(val id: String, val stream: Int, val title: String, val message: String, val buttons: List<DialogButton>)
@Serializable data class DialogChanged(val dialog: Dialog? = null)
@Serializable data class DialogPress(val dialog: String, val button: Int)
@Serializable data class FitRequest(val stream: Int, val size: Dim? = null)
@Serializable class ClipboardContent(val text: String? = null, @Serializable(Bytes::class) val png: ByteArray? = null)
@Serializable data class AwakeRequest(val minutes: Int)

@Serializable data class FileRoot(val id: String, val name: String)
@Serializable data class FileRoots(val roots: List<FileRoot>)
@Serializable data class FileRef(val root: String, val path: List<String>)
@Serializable data class FileEntry(val name: String, val folder: Boolean, val size: Long, val modified: Double)
@Serializable data class FileList(val entries: List<FileEntry>)
@Serializable data class FileRead(val file: FileRef, val offset: Long = 0, val version: String? = null)
@Serializable data class FileStart(val size: Long, val version: String)
@Serializable data class FileEnd(val sha256: String? = null, val error: WireError? = null)

/** One flat JSON object: the envelope's t, id and re sit beside the body's keys. */
class Message(val json: JsonObject) {
    val type: String get() = json["t"]?.jsonPrimitive?.content ?: ""
    val id: Int? get() = json["id"]?.let { it as? JsonPrimitive }?.intOrNull
    val re: Int? get() = json["re"]?.jsonPrimitive?.intOrNull
    inline fun <reified B> body(): B = wire.decodeFromJsonElement(json)

    companion object {
        fun parse(b: ByteArray) = Message(wire.parseToJsonElement(b.decodeToString()).jsonObject)
        inline fun <reified B> encode(type: String, body: B, id: Int? = null): ByteArray {
            val m = LinkedHashMap(wire.encodeToJsonElement(body).jsonObject)
            m["t"] = JsonPrimitive(type); if (id != null) m["id"] = JsonPrimitive(id)
            return JsonObject(m).toString().encodeToByteArray()
        }
    }
}

data class VideoHeader(val keyframe: Boolean, val stream: Int, val revision: Int, val micros: Long) {
    companion object {
        const val LENGTH = 17
        fun parse(b: ByteArray): VideoHeader? {
            if (b.size < LENGTH) return null
            val d = ByteBuffer.wrap(b)
            return VideoHeader(d.get().toInt() and 1 == 1, d.int, d.int, d.long)
        }
    }
}

fun ByteArray.hex() = joinToString("") { "%02x".format(it) }
fun ByteArray.base64Url(): String = Base64.getUrlEncoder().withoutPadding().encodeToString(this)
fun String.fromBase64Url(): ByteArray? = runCatching { Base64.getUrlDecoder().decode(this) }.getOrNull()

data class PairingLink(val name: String, val fingerprint: ByteArray, val token: ByteArray, val port: Int, val addresses: List<String>, val expires: Long) {
    companion object {
        fun parse(url: String): PairingLink? {
            if (!url.startsWith("denreach://pair?")) return null
            val q = url.substringAfter('?').split('&').associate { it.substringBefore('=') to java.net.URLDecoder.decode(it.substringAfter('=', "").replace("+", "%2B"), "UTF-8") }
            val f = q["f"]?.fromBase64Url() ?: return null
            val t = q["t"]?.fromBase64Url() ?: return null
            val p = q["p"]?.toIntOrNull() ?: return null
            if (q["v"] != "1" || f.size != 32 || t.size < 5 || p !in 1..65535) return null
            return PairingLink(q["n"] ?: "Mac", f, t, p, (q["a"] ?: "").split(',').filter { it.isNotEmpty() }, q["e"]?.toLongOrNull() ?: return null)
        }
    }
}

/** 80 bits of the host's fingerprint, then a 40-bit single-use token, typed by hand. */
class PairingCode private constructor(private val prefix: ByteArray, val token: ByteArray) {
    fun matches(fingerprint: ByteArray) = fingerprint.copyOf(10).contentEquals(prefix)
    companion object {
        private const val ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
        fun parse(typed: String): PairingCode? {
            var bits = 0; var value = 0; val out = ArrayList<Byte>()
            for (ch in typed.uppercase()) {
                if (ch == '-' || ch.isWhitespace()) continue
                val i = ALPHABET.indexOf(when (ch) { 'O' -> '0'; 'I', 'L' -> '1'; else -> ch })
                if (i < 0) return null
                value = value shl 5 or i; bits += 5
                if (bits >= 8) { bits -= 8; out += (value shr bits).toByte(); value = value and ((1 shl bits) - 1) }
            }
            if (out.size != 15 || bits != 0) return null
            val b = out.toByteArray()
            return PairingCode(b.copyOfRange(0, 10), b.copyOfRange(10, 15))
        }
    }
}

object Paste {
    fun trailingNewlines(s: String) = s.takeLastWhile { it == '\n' || it == '\r' }.length
    fun withoutTrailingNewlines(s: String) = s.trimEnd('\n', '\r')
    fun needsPreview(s: String) = s.any { it == '\n' || it == '\r' }
}
