package app.denreach

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.ArrowForward
import androidx.compose.material.icons.automirrored.outlined.Article
import androidx.compose.material.icons.automirrored.outlined.VolumeUp
import androidx.compose.material.icons.automirrored.outlined.WrapText
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import kotlinx.coroutines.launch
import java.text.DateFormat
import java.util.Date

@Composable fun DenReachTheme(content: @Composable () -> Unit) {
    val dark = isSystemInDarkTheme(); val c = LocalContext.current
    MaterialTheme(if (Build.VERSION.SDK_INT >= 31) { if (dark) dynamicDarkColorScheme(c) else dynamicLightColorScheme(c) } else if (dark) darkColorScheme() else lightColorScheme(), content = content)
}

private enum class Page { Home, Files, Settings, Away, Unlock }

@Composable fun Root(model: AppModel) {
    var page by remember { mutableStateOf(Page.Home) }
    val s = model.session
    when {
        model.pairing != null -> PairScreen(model)
        model.hosts.isEmpty() -> Welcome(model)
        s != null -> key(s) { SessionScreen(model, s) }
        page == Page.Files -> FilesScreen(model) { page = Page.Home }
        page == Page.Settings -> SettingsScreen(model, { page = Page.Away }) { page = Page.Home }
        page == Page.Away -> AwayScreen(model) { page = Page.Home }
        page == Page.Unlock -> UnlockScreen(model) { page = Page.Home }
        else -> Home(model, { page = Page.Files }, { page = Page.Settings }, { page = Page.Away }, { page = Page.Unlock })
    }
    model.notice?.let { AlertDialog({ model.notice = null }, { TextButton({ model.notice = null }) { Text("OK") } }, text = { Text(it) }) }
}

@Composable private fun scanner(model: AppModel): () -> Unit {
    val l = rememberLauncherForActivityResult(ScanContract()) { r -> r.contents?.let(model::openedLink) }
    return { l.launch(ScanOptions().setDesiredBarcodeFormats(ScanOptions.QR_CODE).setPrompt("Scan the code DenReach shows on your Mac").setBeepEnabled(false).setOrientationLocked(false)) }
}

@Composable private fun Welcome(model: AppModel) = Surface(Modifier.fillMaxSize()) {
    val scan = scanner(model)
    Box(Modifier.safeDrawingPadding().padding(24.dp), Alignment.Center) { Column(Modifier.widthIn(max = 480.dp), Arrangement.spacedBy(16.dp)) {
        Text("Your Mac, one window at a time", style = MaterialTheme.typography.headlineLarge)
        Text("Open DenReach on your Mac, choose Pair a Device, then scan the code it shows.", style = MaterialTheme.typography.bodyLarge)
        Button(scan, Modifier.fillMaxWidth().heightIn(min = 56.dp)) { Text("Scan the code") }
        OutlinedButton({ model.pairing = AppModel.Pairing.Code }, Modifier.fillMaxWidth().heightIn(min = 56.dp)) { Text("Enter code") }
    } }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable private fun PairScreen(model: AppModel) {
    val scope = rememberCoroutineScope(); val p = model.pairing
    var code by remember { mutableStateOf("") }; var address by remember { mutableStateOf("") }
    var working by remember { mutableStateOf<String?>(null) }; var problem by remember { mutableStateOf<String?>(null) }
    val found = remember { mutableStateMapOf<String, Pair<String, Int>>() }
    if (p is AppModel.Pairing.Code) Discover { n, a, port -> found[n] = a to port }
    fun go(f: suspend () -> Unit) { working = "Finding the Mac…"; problem = null; scope.launch { try { f() } catch (e: Exception) { problem = (e as? WireError)?.message ?: "Couldn’t reach the Mac. Check both are on the same network." }; working = null } }
    val waiting = { working = "Now choose Allow on the Mac." }
    BackHandler { model.pairing = null }
    Scaffold(topBar = { TopAppBar({ Text("Pair with a Mac") }, navigationIcon = { IconButton({ model.pairing = null }) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back") } }) }) { pad ->
        Box(Modifier.padding(pad).fillMaxSize().imePadding().padding(24.dp), Alignment.TopCenter) { Column(Modifier.widthIn(max = 520.dp).verticalScroll(rememberScrollState()), Arrangement.spacedBy(16.dp)) {
            problem?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            if (working != null) { LinearProgressIndicator(Modifier.fillMaxWidth()); Text(working!!, style = MaterialTheme.typography.titleMedium) }
            else if (p is AppModel.Pairing.Confirm) {
                // Opening a link from elsewhere must not pair by itself.
                Text("Pair with “${p.link.name}”?", style = MaterialTheme.typography.headlineSmall)
                Text("Only continue if this code is on your own Mac’s screen right now.")
                Button({ go { model.pair(p.link.addresses, p.link.port, p.link.token, false, waiting) { it.contentEquals(p.link.fingerprint) } } }, Modifier.fillMaxWidth().heightIn(min = 56.dp)) { Text("Pair") }
            } else {
                OutlinedTextField(code, { code = it }, Modifier.fillMaxWidth(), label = { Text("Code on the Mac") }, placeholder = { Text("XXXX-XXXX-XXXX-XXXX-XXXX-XXXX") }, textStyle = LocalTextStyle.current.copy(fontFamily = FontFamily.Monospace), keyboardOptions = KeyboardOptions(KeyboardCapitalization.Characters, false))
                found.forEach { (n, a) -> FilterChip(address == a.first, { address = a.first }, { Text(n) }, Modifier.heightIn(min = 48.dp)) }
                OutlinedTextField(address, { address = it }, Modifier.fillMaxWidth(), label = { Text("Address of the Mac") }, singleLine = true, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri))
                Button({
                    val c = PairingCode.parse(code)
                    if (c == null) problem = "Check the code. It has 24 letters and numbers."
                    else {
                        val near = found.values.firstOrNull { it.first == address }; val t = address.trim()
                        val (h, port) = near ?: if (t.count { it == ':' } == 1) t.substringBefore(':') to (t.substringAfter(':').toIntOrNull() ?: DEFAULT_PORT) else t to DEFAULT_PORT
                        go { model.pair(listOf(h), port, c.token, near == null, waiting, c::matches) }
                    }
                }, Modifier.fillMaxWidth().heightIn(min = 56.dp), enabled = code.isNotBlank() && address.isNotBlank()) { Text("Pair") }
            }
        } }
    }
}

/** Macs advertising DenReach on this network. */
@Composable private fun Discover(found: (String, String, Int) -> Unit) {
    val c = LocalContext.current
    DisposableEffect(Unit) {
        val m = c.getSystemService(Context.NSD_SERVICE) as NsdManager
        val l = object : NsdManager.DiscoveryListener {
            @Suppress("DEPRECATION") override fun onServiceFound(i: NsdServiceInfo) = m.resolveService(i, object : NsdManager.ResolveListener {
                override fun onResolveFailed(i: NsdServiceInfo?, e: Int) {}
                override fun onServiceResolved(i: NsdServiceInfo) { i.host?.hostAddress?.let { a -> c.mainExecutor.execute { found(i.serviceName, a.substringBefore('%'), i.port) } } }
            })
            override fun onServiceLost(i: NsdServiceInfo?) {}
            override fun onDiscoveryStarted(t: String?) {}
            override fun onDiscoveryStopped(t: String?) {}
            override fun onStartDiscoveryFailed(t: String?, e: Int) {}
            override fun onStopDiscoveryFailed(t: String?, e: Int) {}
        }
        m.discoverServices(SERVICE, NsdManager.PROTOCOL_DNS_SD, l)
        onDispose { runCatching { m.stopServiceDiscovery(l) } }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable private fun Home(model: AppModel, files: () -> Unit, settings: () -> Unit, away: () -> Unit, unlock: () -> Unit) {
    var search by remember { mutableStateOf("") }; var editing by remember { mutableStateOf(false) }; var macs by remember { mutableStateOf(false) }
    val scan = scanner(model)
    Scaffold(topBar = { TopAppBar({ Column(Modifier.clickable(enabled = model.hosts.size > 1) { macs = true }) { Text(model.host?.name ?: "Mac"); DropdownMenu(macs, { macs = false }) { model.hosts.forEach { h -> DropdownMenuItem({ Text(h.name) }, { macs = false; model.select(h) }) } } } }, actions = { IconButton(settings) { Icon(Icons.Outlined.Settings, "Settings") } }) },
        bottomBar = { Surface(tonalElevation = 3.dp) { Row(Modifier.fillMaxWidth().navigationBarsPadding().padding(12.dp), Arrangement.spacedBy(12.dp)) {
            FilledTonalButton(files, Modifier.weight(1f).heightIn(min = 52.dp), enabled = model.link != null) { Icon(Icons.Outlined.Folder, null); Spacer(Modifier.width(8.dp)); Text("Files") }
            FilledTonalButton({ model.catalog?.displays?.firstOrNull()?.let(model::open) }, Modifier.weight(1f).heightIn(min = 52.dp), enabled = model.catalog?.displays?.isNotEmpty() == true) { Icon(Icons.Outlined.DesktopWindows, null); Spacer(Modifier.width(8.dp)); Text("Desktop") } } } }) { pad ->
        BoxWithConstraints(Modifier.padding(pad).fillMaxSize()) {
            val wide = maxWidth >= 720.dp; val c = model.catalog
            @Composable fun status() = Row(Modifier.padding(horizontal = 16.dp, vertical = 8.dp).heightIn(min = 40.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
                if (model.status == Status.Connecting) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp) else Icon(if (model.status == Status.Ready) Icons.Outlined.CheckCircle else Icons.Outlined.ErrorOutline, null)
                Text(model.status.text, style = MaterialTheme.typography.titleMedium) }
            @Composable fun resume() { if (model.lastApp.isNotEmpty() && search.isEmpty()) Button({ model.open(model.lastApp) }, Modifier.fillMaxWidth().padding(horizontal = 16.dp).heightIn(min = 72.dp), shape = RoundedCornerShape(20.dp)) {
                model.icons[model.lastApp]?.let { Image(it.asImageBitmap(), null, Modifier.size(44.dp)) }
                Column(Modifier.weight(1f).padding(horizontal = 14.dp)) { Text("Resume", style = MaterialTheme.typography.titleLarge); Text(model.lastAppName) }; Icon(Icons.AutoMirrored.Outlined.ArrowForward, null) } }
            if (model.status != Status.Ready || c == null) Column(Modifier.widthIn(max = 560.dp)) { status(); Trouble(model, scan, away, unlock) }
            else {
                @Composable fun find() = OutlinedTextField(search, { search = it }, Modifier.fillMaxWidth().padding(16.dp, 8.dp), placeholder = { Text("Apps and windows") }, leadingIcon = { Icon(Icons.Outlined.Search, null) }, singleLine = true)
                val hit = { s: String -> search.isEmpty() || s.contains(search, true) }
                val apps = if (search.isEmpty() && !wide) model.pins.mapNotNull { id -> c.apps.firstOrNull { it.id == id } } else if (wide && search.isEmpty()) (model.pins.mapNotNull { id -> c.apps.firstOrNull { it.id == id } } + c.apps).distinct() else c.apps.filter { hit(it.name) }
                val ws = c.windows.filter { hit(it.title) || hit(model.name(it.app)) }.let { if (search.isEmpty() && !wide) it.take(6) else it }
                @Composable fun head(t: String, edit: Boolean) = Row(Modifier.fillMaxWidth().padding(start = 16.dp, end = 8.dp).heightIn(min = 48.dp), Arrangement.SpaceBetween, Alignment.CenterVertically) { Text(t, style = MaterialTheme.typography.titleMedium); if (edit) TextButton({ editing = true }) { Text("Edit") } }
                // On a tablet the apps stay beside the windows. On a phone they stack.
                if (wide) Row {
                    Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(bottom = 16.dp)) { status(); resume(); head("Apps", true); AppGrid(model, apps, 84) { model.open(it) } }
                    VerticalDivider()
                    Column(Modifier.weight(1f)) { find(); head("Windows", false); LazyColumn { items(ws, { it.id }) { WindowRow(model, it, null) { model.open(it) } } } }
                } else LazyColumn { item { status(); resume(); find(); head(if (search.isEmpty()) "Pinned" else "Apps", search.isEmpty()); AppGrid(model, apps, 76) { model.open(it) }; head(if (search.isEmpty()) "Recent windows" else "Windows", false) }
                    items(ws, { it.id }) { WindowRow(model, it, null) { model.open(it) } } }
            }
        }
    }
    if (editing) PinEditor(model) { editing = false }
}

@Composable private fun Trouble(model: AppModel, scan: () -> Unit, away: () -> Unit, unlock: () -> Unit) = Column(Modifier.padding(16.dp), Arrangement.spacedBy(12.dp)) {
    when (model.status) {
        Status.Locked -> { Text("DenReach is locked."); Button({ model.connect() }) { Text("Unlock") } }
        Status.MacLocked -> { val can = "screenSharing" in model.capabilities
            Text("DenReach shows nothing while the Mac is locked. Unlock it at the Mac" + if (can) ", or from here with your Mac password." else ", or turn on “Unlock through Screen Sharing” in DenReach on the Mac before you leave.")
            if (can) Button(unlock) { Text("Unlock…") }; Text("Files still work.") }
        Status.LoggedOut -> Text("Someone needs to sign in at the Mac before it can be used from here.")
        Status.Busy -> { Text(model.why); Button({ model.connect(true) }) { Text("Take over") } }
        Status.Refused -> { Text(model.why); Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) { Button(scan) { Text("Pair again") }; OutlinedButton({ model.connect() }) { Text("Try again") } } }
        Status.Unreachable -> { Text(model.why); Text("Away from home, turn on your VPN first."); Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) { Button({ model.connect() }) { Text("Try again") }; OutlinedButton(away) { Text("Check the connection") } } }
        else -> {}
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable private fun AppGrid(model: AppModel, apps: List<AppInfo>, size: Int, open: (String) -> Unit) = FlowRow(Modifier.padding(horizontal = 12.dp)) { apps.forEach { AppIcon(model, it, size) { open(it.id) } } }

@Composable private fun AppIcon(model: AppModel, a: AppInfo, size: Int, label: Boolean = true, open: () -> Unit) =
    Column(Modifier.clip(RoundedCornerShape(16.dp)).clickable(onClick = open).padding(6.dp).width(size.dp).clearAndSetSemantics { contentDescription = a.name; if (a.running) stateDescription = "Running"; role = Role.Button; onClick { open(); true } }, horizontalAlignment = Alignment.CenterHorizontally) {
        val i = model.icons[a.id]; val s = (size - 12).dp
        if (i != null) Image(i.asImageBitmap(), null, Modifier.size(s)) else Surface(Modifier.size(s).padding(6.dp), RoundedCornerShape(14.dp), tonalElevation = 6.dp) { Box(contentAlignment = Alignment.Center) { Text(a.name.take(1), style = MaterialTheme.typography.titleLarge) } }
        if (label) Text(a.name, style = MaterialTheme.typography.labelMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Box(Modifier.padding(top = 2.dp).size(4.dp).background(if (a.running) MaterialTheme.colorScheme.onSurfaceVariant else androidx.compose.ui.graphics.Color.Transparent, CircleShape))
    }

@Composable private fun WindowRow(model: AppModel, w: WindowInfo, act: ((WindowInfo, String) -> Unit)?, show: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    ListItem({ Text(w.title.ifEmpty { model.name(w.app) }, maxLines = 2, overflow = TextOverflow.Ellipsis) }, Modifier.clickable(onClick = show), supportingContent = { Text(model.name(w.app) + if (w.minimised) ", minimised" else "") },
        leadingContent = { val i = model.icons[w.app]; if (i != null) Image(i.asImageBitmap(), null, Modifier.size(36.dp)) else Icon(Icons.Outlined.Window, null, Modifier.size(36.dp)) },
        trailingContent = if (act == null || w.actions.isEmpty()) null else { { Box { IconButton({ menu = true }) { Icon(Icons.Outlined.MoreVert, "Actions for ${w.title}") }
            DropdownMenu(menu, { menu = false }) {
                if ("minimise" in w.actions) DropdownMenuItem({ Text(if (w.minimised) "Restore" else "Minimise") }, { menu = false; act(w, "minimise") })
                if ("fullscreen" in w.actions) DropdownMenuItem({ Text("Full screen") }, { menu = false; act(w, "fullscreen") })
                if ("close" in w.actions) DropdownMenuItem({ Text("Close on the Mac") }, { menu = false; act(w, "close") }) } } } })
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable private fun PinEditor(model: AppModel, done: () -> Unit) = ModalBottomSheet(done) {
    val apps = model.catalog?.apps ?: emptyList(); val pins = model.pins
    LazyColumn {
        items(pins, { "p$it" }) { id -> val i = pins.indexOf(id)
            ListItem({ Text(model.name(id)) }, trailingContent = { Row {
                IconButton({ model.pins = pins.toMutableList().apply { add(i - 1, removeAt(i)) } }, enabled = i > 0) { Icon(Icons.Outlined.ArrowUpward, "Move ${model.name(id)} up") }
                IconButton({ model.pins = pins.toMutableList().apply { add(i + 1, removeAt(i)) } }, enabled = i < pins.lastIndex) { Icon(Icons.Outlined.ArrowDownward, "Move ${model.name(id)} down") }
                IconButton({ model.pins = pins - id }) { Icon(Icons.Outlined.RemoveCircleOutline, "Unpin ${model.name(id)}") } } }) }
        items(apps.filter { it.id !in pins }, { "a${it.id}" }) { a -> ListItem({ Text(a.name) }, Modifier.clickable { model.pins = pins + a.id }, trailingContent = { Icon(Icons.Outlined.AddCircleOutline, "Pin") }) }
    }
}

// MARK: Session

@OptIn(ExperimentalMaterial3Api::class)
@Composable private fun SessionScreen(model: AppModel, s: SessionModel) {
    var typing by remember { mutableStateOf(false) }; var mods by remember { mutableStateOf(emptySet<String>()) }
    var apps by remember { mutableStateOf(false) }; var read by remember { mutableStateOf(false) }; var compose by remember { mutableStateOf(model.draft?.let { it.open && it.app == s.app } == true) }
    var canvas by remember { mutableStateOf<CanvasView?>(null) }
    val screen = LocalConfiguration.current
    BackHandler { model.leaveSession() }
    val ime = WindowInsets.isImeVisible()
    LaunchedEffect(ime) { if (!ime) typing = false }
    Surface(Modifier.fillMaxSize()) { BoxWithConstraints(Modifier.safeDrawingPadding()) {
        val wide = maxWidth >= 720.dp && screen.screenHeightDp >= 480   // not maxHeight, which shrinks when the keyboard opens
        Row {
            // A tablet has room for the Mac's Dock beside the window.
            if (wide) Column(Modifier.fillMaxHeight().width(80.dp).verticalScroll(rememberScrollState()), horizontalAlignment = Alignment.CenterHorizontally) {
                model.catalog?.apps?.filter { it.dock || it.running }?.forEach { a -> AppIcon(model, a, 60, false) { model.open(a.id) } }
            }
            Column(Modifier.weight(1f)) {
                Box(Modifier.weight(1f).fillMaxWidth()) {
                    AndroidView({ c -> CanvasView(c, s).also { canvas = it } }, Modifier.fillMaxSize().semantics { contentDescription = "${s.title} on your Mac. Use Read to hear its text." }) { v -> v.mods = mods; v.onMods = { mods = it }; v.place(s.viewport) }
                    s.mark?.let { m -> Icon(Icons.Outlined.MyLocation, null, Modifier.offset((m.x - 18).dp, (m.y - 18).dp).size(36.dp), MaterialTheme.colorScheme.primary) }
                    val problem = s.problem
                    if (problem != null && !s.live) Surface(Modifier.align(Alignment.Center).padding(16.dp).widthIn(max = 360.dp), RoundedCornerShape(16.dp), tonalElevation = 4.dp) {
                        Column(Modifier.padding(20.dp), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
                            Text("Couldn’t show ${s.title}", style = MaterialTheme.typography.titleMedium); Text(problem, style = MaterialTheme.typography.bodyMedium)
                            Button({ s.retry() }, Modifier.heightIn(min = 48.dp)) { Text("Try again") }
                        }
                    } else if (!s.live) Surface(Modifier.align(Alignment.Center), RoundedCornerShape(16.dp), tonalElevation = 4.dp) { Row(Modifier.padding(20.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) { CircularProgressIndicator(Modifier.size(24.dp)); Text("Opening ${s.title}…") } }
                    s.previous?.let { p -> ElevatedButton({ s.backToWindow() }, Modifier.align(Alignment.TopStart).padding(8.dp)) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, null); Spacer(Modifier.width(6.dp)); Text("Back to ${model.name(p.first)}") } }
                    if (s.panning && s.canPan) MiniMap(s, Modifier.align(Alignment.TopEnd).padding(10.dp))
                    if (!s.following && s.focus?.rect != null && !s.trackpad) SmallFloatingActionButton({ s.returnToFocus() }, Modifier.align(Alignment.BottomEnd).padding(10.dp).sizeIn(48.dp, 48.dp)) { Icon(Icons.Outlined.TextFields, "Return to the text cursor") }
                    s.toast?.let { Surface(Modifier.align(Alignment.TopCenter).padding(8.dp).semantics { liveRegion = LiveRegionMode.Polite }, CircleShape, tonalElevation = 6.dp) { Text(it, Modifier.padding(16.dp, 10.dp)) } }
                }
                if (ime) KeyRow(canvas, mods, { mods = it }, { compose = true }) { canvas?.keyboard(false) }
                else Strip(model, s, wide, { apps = true }, { typing = true; canvas?.keyboard(true) }, { read = true }, { compose = true })
            }
        }
    } }
    if (apps) ModalBottomSheet({ apps = false }) { Switcher(model, s) { apps = false } }
    if (read) ReadScreen(model, s) { read = false }
    if (compose) ComposeSheet(model, s) { model.draft?.open = false; compose = false }
    s.dialog?.let { d -> AlertDialog({ s.dialog = null }, title = { Text(d.title) }, text = { Text(d.message) },
        confirmButton = { Column(horizontalAlignment = Alignment.End) { d.buttons.forEach { b -> if (b.isDefault) Button({ s.press(d, b) }) { Text(b.title) } else TextButton({ s.press(d, b) }) { Text(b.title) } }; TextButton({ s.dialog = null }) { Text("Show it in the window") } } }) }
}
@OptIn(ExperimentalLayoutApi::class) @Composable private fun WindowInsets.Companion.isImeVisible() = WindowInsets.isImeVisible

@Composable private fun Strip(model: AppModel, s: SessionModel, wide: Boolean, apps: () -> Unit, keys: () -> Unit, read: () -> Unit, compose: () -> Unit) {
    var menu by remember { mutableStateOf(false) }; val c = LocalContext.current
    @Composable fun RowScope.item(t: String, i: ImageVector, on: Boolean = true, f: () -> Unit) = Column(Modifier.weight(1f).clip(RoundedCornerShape(12.dp)).clickable(on, onClick = f).heightIn(min = 52.dp).padding(4.dp), Arrangement.Center, Alignment.CenterHorizontally) { Icon(i, null, tint = LocalContentColor.current.copy(alpha = if (on) 1f else 0.4f)); Text(t, style = MaterialTheme.typography.labelSmall) }
    Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp)) {
        item("Apps", Icons.Outlined.Apps, f = apps); item("Keyboard", Icons.Outlined.Keyboard, f = keys); if (wide) item("Compose", Icons.Outlined.EditNote, f = compose); item("Read", Icons.AutoMirrored.Outlined.Article, !s.isDesktop, read)
        Box(Modifier.weight(1f)) { Row { item("More", Icons.Outlined.MoreHoriz) { menu = true } }
            DropdownMenu(menu, { menu = false }) {
                @Composable fun entry(t: String, i: ImageVector, f: () -> Unit) = DropdownMenuItem({ Text(t) }, { menu = false; f() }, leadingIcon = { Icon(i, null) })
                entry("Disconnect", Icons.Outlined.Cancel) { model.leaveSession() }
                entry(if (s.trackpad) "Use direct touch" else "Use as trackpad", Icons.Outlined.TouchApp) { s.useTrackpad(!s.trackpad) }
                entry("Precise tap", Icons.Outlined.MyLocation) { s.togglePrecise() }
                HorizontalDivider()
                entry("Larger", Icons.Outlined.ZoomIn) { s.step(1.18) }; entry("Smaller", Icons.Outlined.ZoomOut) { s.step(0.85) }
                entry(if (s.overview != null) "Back to reading size" else "Overview", Icons.Outlined.ZoomOutMap) { s.toggleOverview() }
                if ("fit" in model.capabilities && s.window?.actions?.contains("resize") == true) entry(if (s.fitted) "Restore window size" else "Fit window to this device", Icons.Outlined.AspectRatio) { s.toggleFit() }
                HorizontalDivider()
                model.catalog?.displays?.forEach { d -> entry(d.name, Icons.Outlined.DesktopWindows) { model.open(d) } }
                HorizontalDivider()
                entry("Copy from Mac", Icons.Outlined.ContentCopy) { s.getClipboard(c) }; entry("Send to Mac", Icons.Outlined.ContentPasteGo) { s.sendClipboard(c) }
                if ("audio" in model.capabilities) entry(if (s.sound) "Turn sound off" else "Play Mac’s sound", Icons.AutoMirrored.Outlined.VolumeUp) { s.toggleSound() }
            } }
    }
}

/** Keys the software keyboard lacks. Modifiers stay on for one key. */
@Composable private fun KeyRow(v: CanvasView?, mods: Set<String>, set: (Set<String>) -> Unit, compose: () -> Unit, hide: () -> Unit) = Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
    Row(Modifier.weight(1f).horizontalScroll(rememberScrollState()).padding(4.dp), Arrangement.spacedBy(6.dp)) {
        @Composable fun key(t: String, d: String, on: Boolean = false, f: () -> Unit) = FilledTonalButton(f, Modifier.heightIn(min = 48.dp).widthIn(min = 48.dp).semantics { contentDescription = d; selected = on }, contentPadding = PaddingValues(12.dp, 0.dp), shape = RoundedCornerShape(12.dp), colors = if (on) ButtonDefaults.buttonColors() else ButtonDefaults.filledTonalButtonColors()) { Text(t) }
        key("✎", "Compose", f = compose); key("esc", "Escape") { v?.press("escape") }; key("tab", "Tab") { v?.press("tab") }
        for ((m, t, d) in listOf(Triple("ctrl", "⌃", "Control"), Triple("opt", "⌥", "Option"), Triple("cmd", "⌘", "Command"), Triple("shift", "⇧", "Shift"))) key(t, d, m in mods) { set(if (m in mods) mods - m else mods + m) }
        for ((k, t, d) in listOf(Triple("left", "←", "Left"), Triple("down", "↓", "Down"), Triple("up", "↑", "Up"), Triple("right", "→", "Right"))) key(t, d) { v?.press(k) }
        key("⌃C", "Control C") { v?.press("c", listOf("ctrl")) }; key("⌘V", "Paste on the Mac") { v?.press("v", listOf("cmd")) }
    }
    IconButton(hide) { Icon(Icons.Outlined.KeyboardHide, "Hide keyboard") }
}

@Composable private fun MiniMap(s: SessionModel, m: Modifier) {
    val v = s.viewport ?: return; val k = minOf(120 / v.content.w, 120 / v.content.h); val tint = MaterialTheme.colorScheme.primary
    Surface(m.size((v.content.w * k).dp, (v.content.h * k).dp).pointerInput(v.content) { detectTapGestures { s.lookAt(it.x / density / k, it.y / density / k) } }, RoundedCornerShape(4.dp), tonalElevation = 6.dp) {
        Canvas(Modifier.fillMaxSize()) { val r = v.visible; val u = (k * density).toFloat(); drawRect(tint, Offset(maxOf(r.x, 0.0).toFloat() * u, maxOf(r.y, 0.0).toFloat() * u), Size(minOf(r.w, v.content.w).toFloat() * u, minOf(r.h, v.content.h).toFloat() * u), style = Stroke(2.dp.toPx())) }
    }
}

@Composable private fun Switcher(model: AppModel, s: SessionModel, done: () -> Unit) {
    var q by remember { mutableStateOf("") }; val c = model.catalog
    LaunchedEffect(Unit) { model.refresh() }
    LazyColumn(Modifier.fillMaxWidth()) {
        item { OutlinedTextField(q, { q = it }, Modifier.fillMaxWidth().padding(16.dp, 4.dp), placeholder = { Text("Apps and windows") }, singleLine = true, leadingIcon = { Icon(Icons.Outlined.Search, null) }); AppGrid(model, c?.apps?.filter { it.name.contains(q, true) } ?: emptyList(), 68) { model.open(it); done() } }
        items(c?.windows?.filter { it.title.contains(q, true) || model.name(it.app).contains(q, true) } ?: emptyList(), { it.id }) { w -> WindowRow(model, w, s::act) { model.open(w); done() } }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable private fun ReadScreen(model: AppModel, s: SessionModel, done: () -> Unit) {
    val prefs = model.prefs; val scope = rememberCoroutineScope(); val c = LocalContext.current
    var size by remember { mutableIntStateOf(prefs.getInt("readSize", 18)) }; var wrap by remember { mutableStateOf(prefs.getBoolean("readWrap", true)) }
    var r by remember { mutableStateOf<ReadResult?>(null) }; var problem by remember { mutableStateOf<WireError?>(null) }; var last by remember { mutableStateOf("visible") }
    fun load(src: String) { last = src; scope.launch { try { r = s.read(src); problem = null } catch (e: WireError) { problem = e; r = null } } }
    fun resize(n: Int) { size = n.coerceIn(12, 48); prefs.edit().putInt("readSize", size).apply() }
    LaunchedEffect(Unit) { load("visible") }
    ModalBottomSheet(done, sheetState = rememberModalBottomSheetState(true)) { Column(Modifier.fillMaxHeight(0.95f)) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            TextButton(done) { Text("Window") }; Spacer(Modifier.weight(1f))
            IconButton({ resize(size - 2) }) { Icon(Icons.Outlined.TextDecrease, "Smaller text") }; IconButton({ resize(size + 2) }) { Icon(Icons.Outlined.TextIncrease, "Larger text") }
            IconToggleButton(wrap, { wrap = it; prefs.edit().putBoolean("readWrap", it).apply() }) { Icon(Icons.AutoMirrored.Outlined.WrapText, "Wrap lines") }
            IconButton({ load(last) }) { Icon(Icons.Outlined.Refresh, "Refresh") }; IconButton({ r?.let { SessionModel.copy(c, it.text); s.say("Copied") } }, enabled = r != null) { Icon(Icons.Outlined.ContentCopy, "Copy all") }
        }
        val t = r; val p = problem
        if (t != null) {
            if (t.source == "ocr") Surface(color = MaterialTheme.colorScheme.tertiaryContainer) { Text("Read from a picture. It may contain mistakes and won’t update.", Modifier.fillMaxWidth().padding(12.dp)) }
            SelectionContainer(Modifier.weight(1f).verticalScroll(rememberScrollState()).then(if (wrap) Modifier else Modifier.horizontalScroll(rememberScrollState())).padding(16.dp)) { Text(t.text, fontSize = size.sp, lineHeight = (size * 1.4).sp, softWrap = wrap, fontFamily = if (t.monospaced) FontFamily.Monospace else FontFamily.Default) }
        } else if (p != null) Column(Modifier.padding(24.dp), Arrangement.spacedBy(12.dp)) { Text(if (p.code == "secure") "Hidden for safety" else "No text to show", style = MaterialTheme.typography.titleLarge); Text(p.message); if (p.code == "unsupported" && "ocr" in model.capabilities) Button({ load("ocr") }) { Text("Read from the picture") } }
        else CircularProgressIndicator(Modifier.padding(32.dp).align(Alignment.CenterHorizontally))
    } }
}

/** Inserting and pressing Return are separate. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable private fun ComposeSheet(model: AppModel, s: SessionModel, done: () -> Unit) {
    val field = remember { androidx.compose.foundation.text.input.TextFieldState(model.draft?.takeIf { it.app == s.app }?.text ?: "") }; val text = field.text.toString(); var inserted by remember { mutableStateOf(false) }; var checking by remember { mutableStateOf(false) }; var busy by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    fun insert(t: String) { busy = true; checking = false; scope.launch { try { s.insert(t); model.draft = null; inserted = true } catch (e: WireError) { model.report(e); done() }; busy = false } }
    ModalBottomSheet(done, sheetState = rememberModalBottomSheetState(true)) { Column(Modifier.padding(16.dp).imePadding(), Arrangement.spacedBy(12.dp)) {
        if (inserted) {
            Text("Inserted, not sent", style = MaterialTheme.typography.titleLarge); Text("Look at it on the Mac, then press Return there if you’re ready.")
            Button({ s.key("return"); done() }, Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text("Press Return on the Mac") }; OutlinedButton(done, Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text("Look first") }
        } else {
            val focus = remember { androidx.compose.ui.focus.FocusRequester() }
            LaunchedEffect(Unit) { kotlinx.coroutines.delay(150); runCatching { focus.requestFocus() } }
            // Kept when swiped away, too: the next Compose for this app starts with it.
            LaunchedEffect(Unit) { val d = AppModel.Draft(s.app, text, true).also { model.draft = it }; snapshotFlow { field.text.toString() }.collect { d.text = it } }
            OutlinedTextField(field, Modifier.fillMaxWidth().heightIn(min = 140.dp).focusRequester(focus), label = { Text("Text for ${s.title}") }, textStyle = LocalTextStyle.current.copy(fontFamily = if (s.isTerminal) FontFamily.Monospace else FontFamily.Default),
                keyboardOptions = if (s.isTerminal) KeyboardOptions(KeyboardCapitalization.None, false, KeyboardType.Password) else KeyboardOptions(KeyboardCapitalization.Sentences))
            if (s.focus?.editable != true) Text("Tap a text field on the Mac first.", style = MaterialTheme.typography.bodySmall)
            if (checking) {
                Text("This has line breaks. In a terminal each one can run a command.")
                if (Paste.trailingNewlines(text) > 0) Button({ insert(Paste.withoutTrailingNewlines(text)) }) { Text("Remove the last line break and insert") }
                OutlinedButton({ insert(text) }) { Text("Insert as it is") }
            } else Button({ if (s.isTerminal && Paste.needsPreview(text)) checking = true else insert(text) }, Modifier.fillMaxWidth().heightIn(min = 52.dp), enabled = text.isNotEmpty() && !busy) { Text("Insert") }
        }
    } }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable private fun SettingsScreen(model: AppModel, away: () -> Unit, done: () -> Unit) {
    val prefs = model.prefs; val c = LocalContext.current; val scope = rememberCoroutineScope(); val scan = scanner(model)
    var address by remember { mutableStateOf("") }; var direct by remember { mutableStateOf(prefs.getString("transport", "auto") == "direct") }; var kbps by remember { mutableIntStateOf(prefs.getInt("kbps", 0)) }; var hold by remember { mutableFloatStateOf(prefs.getFloat("hold", 0.45f)) }
    fun awake(m: Int) { scope.launch { runCatching { model.link?.request<AwakeRequest, Empty>("awake", AwakeRequest(m)) }.onFailure(model::report) } }
    BackHandler(onBack = done)
    Scaffold(topBar = { TopAppBar({ Text("Settings") }, navigationIcon = { IconButton(done) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back") } }) }) { pad ->
        Column(Modifier.padding(pad).verticalScroll(rememberScrollState()).widthIn(max = 640.dp)) {
            @Composable fun head(t: String) = Text(t, Modifier.padding(16.dp, 20.dp, 16.dp, 4.dp), style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.primary)
            model.host?.let { h ->
                head(h.name)
                ListItem({ Text("Test away access") }, Modifier.clickable(onClick = away))
                h.own.forEach { a -> ListItem({ Text(a) }, trailingContent = { IconButton({ model.editHost { it.copy(own = it.own - a) } }) { Icon(Icons.Outlined.Delete, "Remove $a") } }) }
                Row(Modifier.padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) { OutlinedTextField(address, { address = it }, Modifier.weight(1f), label = { Text("VPN name or address") }, singleLine = true); TextButton({ model.editHost { it.copy(own = it.own + address.trim()) }; address = "" }, enabled = address.isNotBlank()) { Text("Add") } }
                model.hostState?.let { st ->
                    if (st.awakeUntil != null) ListItem({ Text("Mac stays awake until ${DateFormat.getTimeInstance(DateFormat.SHORT).format(Date((st.awakeUntil * 1000).toLong()))}") }, trailingContent = { TextButton({ awake(0) }) { Text("End") } })
                    else ListItem({ Text("Keep the Mac awake") }, supportingContent = { if (!st.onPower) Text("The Mac is on battery, so it can sleep.") else Row { listOf(1, 4, 8, 12).forEach { n -> TextButton({ awake(n * 60) }) { Text("$n h") } } } })
                }
            }
            head("Macs")
            model.hosts.forEach { h -> ListItem({ Text(h.name) }, trailingContent = { IconButton({ model.forget(h) }) { Icon(Icons.Outlined.Delete, "Forget ${h.name}") } }) }
            ListItem({ Text("Pair another Mac") }, Modifier.clickable { scan() })
            head("Touch")
            ListItem({ Text("Hold to drag after ${"%.2f".format(hold)} seconds") }, supportingContent = { Slider(hold, { hold = it }, valueRange = 0.2f..1f, onValueChangeFinished = { prefs.edit().putFloat("hold", hold).apply() }) })
            head("Connection")
            ListItem({ Text("Always use direct video") }, supportingContent = { Text("Sends video through the same encrypted connection as everything else. Try it if a VPN shows no picture.") }, trailingContent = { Switch(direct, { direct = it; prefs.edit().putString("transport", if (it) "direct" else "auto").apply() }) })
            ListItem({ Text("Most data to use") }, supportingContent = { Row { listOf(0 to "Automatic", 5000 to "5 Mbps", 2000 to "2 Mbps").forEach { (n, t) -> FilterChip(kbps == n, { kbps = n; prefs.edit().putInt("kbps", n).apply() }, { Text(t) }, Modifier.padding(end = 8.dp)) } } })
            head("Files"); ListItem({ Text("Delete copies on this device") }, Modifier.clickable { Files.clear(c) })
            head("Diagnostics")
            ListItem({ Text("Address in use") }, supportingContent = { Text(model.link?.address ?: "None") }); ListItem({ Text("Round trip") }, supportingContent = { Text(model.link?.roundTrip?.let { "$it ms" } ?: "None") })
            model.hostState?.let { ListItem({ Text("Mac permissions") }, supportingContent = { Text("Screen Recording ${if (it.screenRecording) "on" else "off"}, Accessibility ${if (it.accessibility) "on" else "off"}") }) }
            ListItem({ Text("Version") }, supportingContent = { Text(BuildConfig.VERSION_NAME) })
        }
    }
}
