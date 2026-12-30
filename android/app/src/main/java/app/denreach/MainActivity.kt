package app.denreach

import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels

class MainActivity : ComponentActivity() {
    private val model: AppModel by viewModels()
    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        enableEdgeToEdge()
        // Keeps the Mac out of the recent apps picture.
        if (Build.VERSION.SDK_INT >= 33) setRecentsScreenshotEnabled(false) else window.setFlags(WindowManager.LayoutParams.FLAG_SECURE, WindowManager.LayoutParams.FLAG_SECURE)
        model.activity = this
        if (b == null) take(intent)
        setContent { DenReachTheme { Root(model) } }
    }
    override fun onNewIntent(i: Intent) { super.onNewIntent(i); take(i) }
    private fun take(i: Intent?) { i?.data?.takeIf { it.scheme == "denreach" }?.let { model.openedLink(it.toString()) } }
    override fun onStart() { super.onStart(); model.activity = this; model.onResume() }
    override fun onStop() { super.onStop(); if (!isChangingConfigurations) model.onStop() }
    override fun onDestroy() { super.onDestroy(); if (model.activity === this) model.activity = null }
}
