package app.denreach

import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.*

/** Checks the real thing: a fresh connection away from home, and video over the same route. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable fun AwayScreen(model: AppModel, done: () -> Unit) {
    val c = LocalContext.current; val scope = rememberCoroutineScope()
    val steps = remember { mutableStateListOf<Triple<String, Boolean, String>>() }
    var running by remember { mutableStateOf(false) }
    val net = remember { c.getSystemService(ConnectivityManager::class.java) }
    fun has(t: Int) = net.getNetworkCapabilities(net.activeNetwork)?.hasTransport(t) == true
    BackHandler(onBack = done)
    fun test() { running = true; steps.clear(); scope.launch {
        val wifi = has(NetworkCapabilities.TRANSPORT_WIFI); val vpn = has(NetworkCapabilities.TRANSPORT_VPN)
        try { model.testRoute { a, ok, b -> steps += Triple(a, ok, b) } }
        catch (e: CancellationException) { throw e } catch (e: Exception) {
            val w = e as? WireError
            steps += Triple("Reach the Mac", false, w?.takeIf { it.code !in setOf("failed", "notFound") }?.message ?: if (vpn) "The VPN is on, but the Mac didn’t answer. Check that the VPN routes to the Mac’s network, or add its VPN address in Settings." else "No VPN is on. Your home network can’t be reached from outside without one.")
        }
        steps += if (wifi) Triple("Tested on Wi-Fi", false, "This doesn’t prove it works away, unless this Wi-Fi isn’t yours. Turn off Wi-Fi, or use a phone’s hotspot, and test again.") else Triple("Tested without Wi-Fi", true, "This is what you’ll have when you’re away.")
        running = false; model.connect()
    } }
    Scaffold(topBar = { TopAppBar({ Text("Away access") }, navigationIcon = { IconButton(done) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back") } }) }) { pad ->
        Column(Modifier.padding(pad).verticalScroll(rememberScrollState()).padding(16.dp).widthIn(max = 600.dp), Arrangement.spacedBy(12.dp)) {
            Text("1. Turn off Wi-Fi, or join a phone’s hotspot."); Text("2. Turn on your VPN: WireGuard, UniFi Teleport or Tailscale.")
            Text("Leave the Mac plugged in, lid open and signed in. DenReach can’t wake a sleeping Mac.", color = MaterialTheme.colorScheme.onSurfaceVariant)
            Button(::test, Modifier.heightIn(min = 52.dp), enabled = !running) { Text(if (running) "Testing…" else "Test now") }
            steps.forEach { (t, ok, d) -> ListItem({ Text(t) }, supportingContent = { Text(d) }, leadingContent = { Icon(if (ok) Icons.Outlined.CheckCircle else Icons.Outlined.ErrorOutline, if (ok) "Worked" else "Didn’t work", tint = if (ok) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.error) }) }
        }
    }
}
