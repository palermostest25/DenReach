package app.denreach

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.text.format.DateUtils
import android.text.format.Formatter
import android.webkit.MimeTypeMap
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.InsertDriveFile
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import kotlinx.coroutines.*
import java.io.File

/** Copies kept on this device until they're cleared or a day old. */
object Files {
    fun dir(c: Context) = File(c.cacheDir, "files").apply { mkdirs() }
    fun shared(c: Context, name: String) = File(dir(c), name)
    fun uri(c: Context, f: File) = FileProvider.getUriForFile(c, "${c.packageName}.files", f)!!
    fun tidy(c: Context) { dir(c).listFiles()?.filter { it.lastModified() < System.currentTimeMillis() - 86_400_000 }?.forEach { it.deleteRecursively() } }
    fun clear(c: Context) { dir(c).deleteRecursively() }
    fun type(n: String) = MimeTypeMap.getSingleton().getMimeTypeFromExtension(n.substringAfterLast('.', "").lowercase()) ?: "application/octet-stream"

    /** Picks up an interrupted download where it stopped if the file hasn't changed. */
    suspend fun fetch(c: Context, l: FileLink, r: FileRef, size: (Long) -> Unit, progress: (Long) -> Unit): File {
        val d = File(dir(c), sha256((r.root + "/" + r.path.joinToString("/")).encodeToByteArray()).hex().take(16)).apply { mkdirs() }
        val part = File(d, ".partial"); val ver = File(d, ".version"); val out = File(d, r.path.last())
        val v = if (part.exists() && ver.exists()) ver.readText() else null
        suspend fun go(v: String?) = l.download(r, part, v, { ver.writeText(it.version); size(it.size) }, progress)
        try { go(v) } catch (e: WireError) { if (e.code == "changed" && v != null) go(null) else throw e }
        out.delete(); part.renameTo(out); d.setLastModified(System.currentTimeMillis())
        return out
    }
}

/** Files never start video. They use their own connection and their own permission on the Mac. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable fun FilesScreen(model: AppModel, done: () -> Unit) {
    val c = LocalContext.current; val scope = rememberCoroutineScope()
    var link by remember { mutableStateOf<FileLink?>(null) }
    var roots by remember { mutableStateOf<List<FileRoot>?>(null) }
    var at by remember { mutableStateOf<FileRef?>(null) }
    var entries by remember { mutableStateOf<List<FileEntry>?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    var moving by remember { mutableStateOf<Triple<String, Long, Long>?>(null) }
    var job by remember { mutableStateOf<Job?>(null) }
    var saving by remember { mutableStateOf<File?>(null) }
    val save = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("*/*")) { u ->
        val f = saving; saving = null
        if (u != null && f != null) scope.launch(Dispatchers.IO) { runCatching { c.contentResolver.openOutputStream(u)!!.use { o -> f.inputStream().use { it.copyTo(o) } } }.onFailure { problem = "Couldn’t save it there." } }
    }
    suspend fun open(): FileLink {
        link?.takeIf { it.open }?.let { return it }
        return FileLink.open(model.unlocked(), model.host!!, model.hello("files")).also { link = it }
    }
    suspend fun load() {
        try {
            val l = open(); if (roots == null) { roots = l.roots(); if (roots!!.size == 1) at = FileRef(roots!![0].id, emptyList()) }
            at?.let { entries = null; entries = l.list(it) }; problem = null
        } catch (e: CancellationException) { throw e } catch (e: Exception) { problem = e.message ?: "Couldn’t reach the Mac." }
    }
    fun get(e: FileEntry, then: (File) -> Unit) {
        val r = at ?: return; problem = null; moving = Triple(e.name, 0, e.size)
        job = scope.launch {
            try { then(Files.fetch(c, open(), r.copy(path = r.path + e.name), { n -> moving = moving?.copy(third = n) }, { n -> moving = moving?.copy(second = n) })) }
            catch (x: CancellationException) { throw x } catch (x: Exception) { problem = x.message ?: "The transfer stopped." } finally { moving = null }
        }
    }
    fun send(f: File, action: String) {
        val u = Files.uri(c, f); val t = Files.type(f.name)
        val i = Intent(action).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        if (action == Intent.ACTION_VIEW) i.setDataAndType(u, t) else { i.type = t; i.putExtra(Intent.EXTRA_STREAM, u) }
        try { c.startActivity(if (action == Intent.ACTION_VIEW) i else Intent.createChooser(i, f.name)) } catch (_: ActivityNotFoundException) { if (action == Intent.ACTION_VIEW) send(f, Intent.ACTION_SEND) }
    }
    fun back() { val r = at; if (r != null && r.path.isNotEmpty()) at = r.copy(path = r.path.dropLast(1)) else if (r != null && (roots?.size ?: 0) > 1) at = null else done() }
    BackHandler { back() }
    LaunchedEffect(Unit) { withContext(Dispatchers.IO) { Files.tidy(c) } }
    LaunchedEffect(at) { load() }
    DisposableEffect(Unit) { onDispose { link?.close() } }

    Scaffold(topBar = { TopAppBar(title = { Text(at?.path?.lastOrNull() ?: roots?.firstOrNull { it.id == at?.root }?.name ?: "Files") },
        navigationIcon = { IconButton({ back() }) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back") } }, actions = { IconButton({ scope.launch { load() } }) { Icon(Icons.Outlined.Refresh, "Refresh") } }) },
        bottomBar = { moving?.let { (n, d, t) -> Surface(tonalElevation = 3.dp) { Row(Modifier.fillMaxWidth().navigationBarsPadding().padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) { Text(n, maxLines = 1); LinearProgressIndicator({ if (t > 0) d.toFloat() / t else 0f }, Modifier.fillMaxWidth().padding(top = 8.dp)) }
            TextButton({ job?.cancel() }) { Text("Cancel") } } } } }) { pad ->
        LazyColumn(Modifier.padding(pad).fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally) {
            problem?.let { p -> item { Text(p, Modifier.padding(16.dp).fillMaxWidth(), color = MaterialTheme.colorScheme.error) } }
            if (at == null) {
                if (roots?.isEmpty() == true) item { Text("Nothing is shared. On the Mac, open DenReach Settings, choose Files, then share a folder such as Downloads.", Modifier.padding(24.dp)) }
                else items(roots ?: emptyList()) { r -> ListItem({ Text(r.name) }, Modifier.clickable { at = FileRef(r.id, emptyList()) }, leadingContent = { Icon(Icons.Outlined.Folder, null) }) }
            } else if (entries?.isEmpty() == true) item { Text("This folder is empty.", Modifier.padding(24.dp)) }
            else items(entries ?: emptyList(), key = { it.name }) { e ->
                var menu by remember { mutableStateOf(false) }
                ListItem({ Text(e.name) }, Modifier.clickable(enabled = moving == null) { if (e.folder) at = at!!.copy(path = at!!.path + e.name) else get(e) { send(it, Intent.ACTION_VIEW) } },
                    supportingContent = { Text(DateUtils.getRelativeTimeSpanString((e.modified * 1000).toLong()).toString() + if (e.folder) "" else ", " + Formatter.formatShortFileSize(c, e.size)) },
                    leadingContent = { Icon(if (e.folder) Icons.Outlined.Folder else Icons.AutoMirrored.Outlined.InsertDriveFile, null) },
                    trailingContent = { if (!e.folder) Box { IconButton({ menu = true }, enabled = moving == null) { Icon(Icons.Outlined.MoreVert, "Save or share ${e.name}") }
                        DropdownMenu(menu, { menu = false }) {
                            DropdownMenuItem({ Text("Save to this device") }, { menu = false; get(e) { saving = it; save.launch(it.name) } })
                            DropdownMenuItem({ Text("Share") }, { menu = false; get(e) { send(it, Intent.ACTION_SEND) } }) } } })
            }
            if (at != null && entries != null) item { Text("Files you open are copied to this device for up to a day. Copies you save or share stay, even if this device is removed on the Mac.", Modifier.padding(16.dp), style = MaterialTheme.typography.bodySmall) }
            if (entries == null && problem == null && (at != null || roots == null)) item { CircularProgressIndicator(Modifier.padding(32.dp)) }
        }
    }
}
