package app.denreach

import android.app.AuthenticationRequiredException
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.database.Cursor
import android.database.MatrixCursor
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract.Document
import android.provider.DocumentsContract.Root
import android.provider.DocumentsProvider
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.encodeToString
import java.io.FileNotFoundException

/** The Mac's shared folders in Android's own file picker. Read only, and only within a few minutes of unlocking DenReach. */
class Documents : DocumentsProvider() {
    private val mutex = Mutex()
    private var link: FileLink? = null
    private var idle: Job? = null
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val app: Context get() = context!!

    override fun onCreate() = true
    private fun host() = PairedHost.current(app)

    override fun queryRoots(p: Array<String>?): Cursor {
        val c = MatrixCursor(p ?: arrayOf(Root.COLUMN_ROOT_ID, Root.COLUMN_DOCUMENT_ID, Root.COLUMN_TITLE, Root.COLUMN_SUMMARY, Root.COLUMN_FLAGS, Root.COLUMN_ICON))
        host()?.let { h -> c.newRow().add(Root.COLUMN_ROOT_ID, "mac").add(Root.COLUMN_DOCUMENT_ID, TOP).add(Root.COLUMN_TITLE, h.name).add(Root.COLUMN_SUMMARY, "DenReach").add(Root.COLUMN_FLAGS, 0).add(Root.COLUMN_ICON, R.mipmap.ic_launcher) }
        return c
    }
    private fun cursor(p: Array<String>?) = MatrixCursor(p ?: arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED, Document.COLUMN_FLAGS))
    private fun MatrixCursor.add(id: String, name: String, folder: Boolean, size: Long? = null, modified: Double? = null) {
        newRow().add(Document.COLUMN_DOCUMENT_ID, id).add(Document.COLUMN_DISPLAY_NAME, name).add(Document.COLUMN_MIME_TYPE, if (folder) Document.MIME_TYPE_DIR else Files.type(name))
            .add(Document.COLUMN_SIZE, size).add(Document.COLUMN_LAST_MODIFIED, modified?.let { (it * 1000).toLong() }).add(Document.COLUMN_FLAGS, if (folder) Document.FLAG_DIR_PREFERS_LAST_MODIFIED else 0)
    }
    private fun id(r: FileRef) = wire.encodeToString(r)
    private fun ref(id: String): FileRef = try { wire.decodeFromString(id) } catch (_: Exception) { throw FileNotFoundException() }

    override fun queryDocument(id: String, p: Array<String>?): Cursor = cursor(p).apply {
        if (id == TOP) add(TOP, host()?.name ?: "Mac", true) else {
            val r = ref(id)
            if (r.path.isEmpty()) add(id, call { roots() }.firstOrNull { it.id == r.root }?.name ?: throw FileNotFoundException(), true)
            else { val e = call { list(r.copy(path = r.path.dropLast(1))) }.firstOrNull { it.name == r.path.last() } ?: throw FileNotFoundException(); add(id, e.name, e.folder, e.size, e.modified) }
        }
    }
    override fun queryChildDocuments(id: String, p: Array<String>?, sort: String?): Cursor = cursor(p).apply {
        if (id == TOP) call { roots() }.forEach { add(id(FileRef(it.id, emptyList())), it.name, true) }
        else { val r = ref(id); call { list(r) }.forEach { add(id(r.copy(path = r.path + it.name)), it.name, it.folder, it.size, it.modified) } }
    }
    override fun openDocument(id: String, mode: String, stop: CancellationSignal?): ParcelFileDescriptor {
        if (mode != "r") throw UnsupportedOperationException("read only")
        val r = ref(id)
        return ParcelFileDescriptor.open(call(stop) { Files.fetch(app, this, r, {}, {}) }, ParcelFileDescriptor.MODE_READ_ONLY)
    }

    private fun <T> call(stop: CancellationSignal? = null, f: suspend FileLink.() -> T): T {
        val h = host() ?: throw FileNotFoundException("No Mac is paired.")
        val work = scope.async { mutex.withLock {
            idle?.cancel()
            try { (link?.takeIf { it.open } ?: FileLink.open(Vault.withoutAsking(app), h, hello(app, "files")).also { link = it }).f() }
            finally { idle = scope.launch { delay(60_000); mutex.withLock { link?.close(); link = null } } }
        } }
        stop?.setOnCancelListener { work.cancel() }
        try { return runBlocking { work.await() } } catch (e: Exception) {
            if ((e as? WireError)?.code == "locked") throw AuthenticationRequiredException(e, PendingIntent.getActivity(app, 0, Intent(app, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
            throw FileNotFoundException(e.message ?: "Couldn’t reach the Mac.")
        }
    }
    private companion object { const val TOP = "top" }
}
