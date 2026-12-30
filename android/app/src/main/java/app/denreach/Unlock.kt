package app.denreach

import android.graphics.Bitmap
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.text.input.clearText
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.*

/** macOS's own lock screen, through macOS's own Screen Sharing. Nothing typed here is kept. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable fun UnlockScreen(model: AppModel, done: () -> Unit) {
    val scope = rememberCoroutineScope()
    var user by remember { mutableStateOf("") }
    // Held by the field itself: fields that echo a String back can swap letters typed quickly.
    val password = remember { TextFieldState() }; val typed = remember { TextFieldState() }
    var busy by remember { mutableStateOf(false) }; var problem by remember { mutableStateOf<String?>(null) }
    var live by remember { mutableStateOf<Pair<Link, ScreenSharing>?>(null) }; var picture by remember { mutableStateOf<ImageBitmap?>(null) }
    BackHandler(onBack = done)
    DisposableEffect(Unit) { onDispose { live?.first?.close() } }
    LaunchedEffect(model.status) { if (model.status != Status.MacLocked) done() }
    val secret = KeyboardOptions(KeyboardCapitalization.None, false, KeyboardType.Password, ImeAction.Go)
    fun connect() { busy = true; problem = null; scope.launch {
        try {
            val s = ScreenSharing.open(model.unlocked(), model.host!!, model.hello("screenSharing"), user, password.text.toString()); live = s
            launch(Dispatchers.IO) {
                var last = 0L
                val e = runCatching { s.second.run { val n = System.nanoTime(); if (n - last > 100_000_000) { last = n; val v = s.second; val b = Bitmap.createBitmap(v.pixels, v.width, v.height, Bitmap.Config.ARGB_8888).asImageBitmap(); scope.launch { picture = b } } } }.exceptionOrNull()
                scope.launch { live = null; picture = null; problem = (e as? WireError)?.message ?: "Screen Sharing closed the connection." }
            }
        } catch (e: CancellationException) { throw e } catch (e: Exception) { problem = e.message }
        password.clearText(); busy = false
    } }
    fun enter() { val s = live?.second ?: return; val t = typed.text.toString(); typed.clearText(); if (t.isNotEmpty()) { s.type(t); s.key(ScreenSharing.RETURN) } }
    Scaffold(topBar = { TopAppBar({ Text("Unlock the Mac") }, navigationIcon = { IconButton(done) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back") } }) }) { pad ->
        Box(Modifier.padding(pad).imePadding().fillMaxSize().padding(16.dp), Alignment.TopCenter) {
            if (live == null) Column(Modifier.widthIn(max = 480.dp), Arrangement.spacedBy(12.dp)) {
                OutlinedTextField(user, { user = it }, Modifier.fillMaxWidth(), label = { Text("Mac account name") }, singleLine = true, keyboardOptions = KeyboardOptions(KeyboardCapitalization.None, false))
                OutlinedSecureTextField(password, Modifier.fillMaxWidth(), label = { Text("Password") }, textObfuscationMode = TextObfuscationMode.Hidden, keyboardOptions = secret, onKeyboardAction = { if (!busy && user.isNotEmpty() && password.text.isNotEmpty()) connect() })
                Text("This signs in to Screen Sharing on your Mac, then shows its lock screen. DenReach doesn’t save either one.", style = MaterialTheme.typography.bodyMedium)
                problem?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                Button({ connect() }, Modifier.fillMaxWidth().heightIn(min = 52.dp), enabled = !busy && user.isNotEmpty() && password.text.isNotEmpty()) { Text(if (busy) "Signing in…" else "Show the lock screen") }
            } else Column(verticalArrangement = Arrangement.spacedBy(12.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                Box(Modifier.weight(1f).fillMaxWidth(), Alignment.Center) {
                    val p = picture; val s = live!!.second
                    if (p == null) CircularProgressIndicator()
                    else Image(p, "The Mac’s screen", Modifier.aspectRatio(p.width.toFloat() / p.height).pointerInput(p.width, p.height) { detectTapGestures { s.tap((it.x / size.width * p.width).toInt(), (it.y / size.height * p.height).toInt()) } })
                }
                Row(Modifier.widthIn(max = 560.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
                    OutlinedSecureTextField(typed, Modifier.weight(1f), label = { Text("Type your Mac password") }, textObfuscationMode = TextObfuscationMode.Hidden, keyboardOptions = secret, onKeyboardAction = { enter() })
                    Button({ enter() }, Modifier.heightIn(min = 52.dp), enabled = typed.text.isNotEmpty()) { Text("Enter") }
                }
                Text("Tap the password field on the Mac if it isn’t ready for typing. This closes by itself when the Mac unlocks.", style = MaterialTheme.typography.bodySmall)
            }
        }
    }
}
