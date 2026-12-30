package app.denreach

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.text.InputType
import android.view.*
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import kotlin.math.abs
import kotlin.math.hypot

/** The Mac's picture, the gestures on it, and the keyboard. */
@SuppressLint("ViewConstructor")
class CanvasView(context: Context, private val session: SessionModel) : FrameLayout(context) {
    var mods: Set<String> = emptySet()
    var onMods: (Set<String>) -> Unit = {}
    private val density = resources.displayMetrics.density.toDouble()
    private val texture = TextureView(context)
    private var stream = 0

    init {
        isFocusable = true; isFocusableInTouchMode = true; defaultFocusHighlightEnabled = false
        addView(texture, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
        texture.isOpaque = false
        texture.surfaceTextureListener = object : TextureView.SurfaceTextureListener {
            override fun onSurfaceTextureAvailable(s: SurfaceTexture, w: Int, h: Int) = session.player.attach(s)
            override fun onSurfaceTextureSizeChanged(s: SurfaceTexture, w: Int, h: Int) {}
            override fun onSurfaceTextureDestroyed(s: SurfaceTexture): Boolean { session.player.detach(); return true }
            override fun onSurfaceTextureUpdated(s: SurfaceTexture) {}
        }
    }
    /** So a hardware keyboard works before the first touch. */
    override fun onAttachedToWindow() { super.onAttachedToWindow(); post { requestFocus() } }
    override fun onSizeChanged(w: Int, h: Int, ow: Int, oh: Int) { super.onSizeChanged(w, h, ow, oh); post { session.resized(w / density, h / density) } }

    fun place(v: Viewport?) {
        if (v == null || width == 0) return
        // The texture is stretched over the view first; this puts the window's real shape and position back.
        val m = Matrix(); val k = (v.scale * density).toFloat()
        m.setScale((v.content.w * k / width).toFloat(), (v.content.h * k / height).toFloat())
        m.postTranslate((-v.origin.x * k).toFloat(), (-v.origin.y * k).toFloat())
        texture.setTransform(m); texture.invalidate()
    }

    // MARK: Touch

    private val slop = ViewConfiguration.get(context).scaledTouchSlop
    private val holdDelay = (session.model.prefs.getFloat("hold", 0.45f) * 1000).toLong()
    private enum class Mode { None, Undecided, Pan, Drag, Two, Zoom, Done }
    private var mode = Mode.None
    private var sx = 0f; private var sy = 0f; private var lx = 0f; private var ly = 0f; private var span = 0f; private var downAt = 0L
    private var lastTap = 0L; private var tapX = 0f; private var tapY = 0f; private var taps = 0
    private val hold = Runnable { if (mode == Mode.Undecided) { mode = Mode.Drag; performHapticFeedback(HapticFeedbackConstants.LONG_PRESS); session.drag("down", dp(sx), dp(sy)) } }
    private fun dp(v: Float) = v / density
    private fun take(): List<String> = mods.toList().also { if (mods.isNotEmpty()) onMods(emptySet()) }

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(e: MotionEvent): Boolean {
        if (e.getToolType(0) == MotionEvent.TOOL_TYPE_MOUSE) return mouse(e)
        if (e.actionMasked == MotionEvent.ACTION_DOWN) requestFocus()
        if (session.precise) {
            removeCallbacks(hold)
            val x = dp(e.x); val y = dp(e.y)
            when (e.actionMasked) { MotionEvent.ACTION_DOWN -> session.lens(x, y, down = true); MotionEvent.ACTION_MOVE -> session.lens(x, y); MotionEvent.ACTION_UP -> session.lens(x, y, up = true); MotionEvent.ACTION_CANCEL -> session.lens(x, y, cancel = true) }
            mode = Mode.Done; return true
        }
        val n = e.pointerCount
        val cx = (0 until n).sumOf { e.getX(it).toDouble() }.toFloat() / n; val cy = (0 until n).sumOf { e.getY(it).toDouble() }.toFloat() / n
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> { mode = Mode.Undecided; sx = e.x; sy = e.y; lx = sx; ly = sy; downAt = e.eventTime; postDelayed(hold, holdDelay) }
            MotionEvent.ACTION_POINTER_DOWN -> {
                removeCallbacks(hold)
                if (mode == Mode.Drag) { session.drag("up", dp(lx), dp(ly)); mode = Mode.Done }
                else if (n == 2) { mode = Mode.Two; span = hypot(e.getX(0) - e.getX(1), e.getY(0) - e.getY(1)); sx = cx; sy = cy; lx = cx; ly = cy } else mode = Mode.Done
            }
            MotionEvent.ACTION_MOVE -> when (mode) {
                Mode.Undecided -> if (hypot(e.x - sx, e.y - sy) > slop) { removeCallbacks(hold); mode = Mode.Pan; lx = e.x; ly = e.y }
                Mode.Pan -> {
                    val dx = dp(e.x - lx); val dy = dp(e.y - ly); lx = e.x; ly = e.y
                    if (session.trackpad) session.moveCursor(dx, dy) else if (session.canPan) session.pan(dx, dy) else session.scroll(dx, dy, dp(e.x), dp(e.y))
                }
                Mode.Drag -> { if (session.trackpad) session.moveCursor(dp(e.x - lx), dp(e.y - ly)) else session.drag("move", dp(e.x), dp(e.y)); lx = e.x; ly = e.y }
                Mode.Two, Mode.Zoom -> if (n >= 2) {
                    val s = hypot(e.getX(0) - e.getX(1), e.getY(0) - e.getY(1))
                    if (mode == Mode.Two && abs(s - span) > slop * 2) { mode = Mode.Zoom; span = s }
                    if (mode == Mode.Zoom) { if (span > 0) session.zoom((s / span).toDouble(), dp(cx), dp(cy), false); span = s } else session.scroll(dp(cx - lx), dp(cy - ly), dp(cx), dp(cy))
                    lx = cx; ly = cy
                }
                else -> {}
            }
            MotionEvent.ACTION_POINTER_UP -> {
                if (mode == Mode.Two && hypot(lx - sx, ly - sy) < slop && e.eventTime - downAt < 350) { performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY); session.click(dp(sx), dp(sy), "right", mods = take()) }
                if (mode == Mode.Zoom) session.zoom(1.0, dp(lx), dp(ly), true)
                mode = Mode.Done
            }
            MotionEvent.ACTION_UP -> {
                removeCallbacks(hold)
                if (mode == Mode.Undecided) tap(e) else if (mode == Mode.Drag) session.drag("up", dp(e.x), dp(e.y))
                mode = Mode.None
            }
            MotionEvent.ACTION_CANCEL -> { removeCallbacks(hold); if (mode == Mode.Drag) session.drag("up", dp(lx), dp(ly)); mode = Mode.None }
        }
        return true
    }
    /** The first tap acts at once. A quick second one in the same place is sent as a double click. */
    private fun tap(e: MotionEvent) {
        taps = if (e.eventTime - lastTap < 350 && hypot(e.x - tapX, e.y - tapY) < 24 * density) minOf(taps + 1, 3) else 1
        lastTap = e.eventTime; tapX = e.x; tapY = e.y
        performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY); session.click(dp(e.x), dp(e.y), count = taps, mods = take())
    }

    // MARK: Mouse and trackpad

    private var mouseDown = false
    private fun mouse(e: MotionEvent): Boolean {
        val x = dp(e.x); val y = dp(e.y)
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> { requestFocus(); if (e.isButtonPressed(MotionEvent.BUTTON_SECONDARY)) session.click(x, y, "right", mods = take()) else { mouseDown = true; session.drag("down", x, y) } }
            MotionEvent.ACTION_MOVE -> if (mouseDown) session.drag("move", x, y)
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> if (mouseDown) { mouseDown = false; session.drag("up", x, y) }
        }
        return true
    }
    override fun onGenericMotionEvent(e: MotionEvent): Boolean {
        if (e.actionMasked == MotionEvent.ACTION_SCROLL) { session.scroll(e.getAxisValue(MotionEvent.AXIS_HSCROLL) * -48.0, e.getAxisValue(MotionEvent.AXIS_VSCROLL) * 48.0, dp(e.x), dp(e.y)); return true }
        if (e.actionMasked == MotionEvent.ACTION_HOVER_MOVE) { session.hover(dp(e.x), dp(e.y)); return true }
        return super.onGenericMotionEvent(e)
    }
    override fun onHoverEvent(e: MotionEvent): Boolean { if (e.actionMasked == MotionEvent.ACTION_HOVER_MOVE && e.getToolType(0) == MotionEvent.TOOL_TYPE_MOUSE) { session.hover(dp(e.x), dp(e.y)); return true }; return super.onHoverEvent(e) }
    /** The Mac draws the pointer, so Android's would be a second one. */
    override fun onResolvePointerIcon(e: MotionEvent, i: Int): PointerIcon = PointerIcon.getSystemIcon(context, if (session.live) PointerIcon.TYPE_NULL else PointerIcon.TYPE_ARROW)

    // MARK: Keys

    fun press(k: String, extra: List<String> = emptyList()) = session.key(k, take() + extra)
    fun keyboard(show: Boolean) {
        val m = context.getSystemService(InputMethodManager::class.java)
        if (show) { requestFocus(); post { m.showSoftInput(this, 0) } } else m.hideSoftInputFromWindow(windowToken, 0)
    }
    private fun type(s: String) {
        if (s == "\n") return press("return")
        if (s.length == 1 && mods.any { it != "shift" }) return press(s.lowercase())
        session.type(if ("shift" in mods) s.uppercase() else s); if (mods.isNotEmpty()) onMods(emptySet())
    }

    override fun onCheckIsTextEditor() = true
    override fun onCreateInputConnection(i: EditorInfo): InputConnection {
        // Plain keys only: no correction, no suggestions, no learned words.
        i.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        i.imeOptions = EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING or EditorInfo.IME_ACTION_NONE
        return object : BaseInputConnection(this, false) {
            private var composing = ""
            private fun replace(new: String) {
                val same = composing.commonPrefixWith(new).length
                repeat(composing.codePointCount(same, composing.length)) { press("delete") }
                if (same < new.length) type(new.substring(same))
            }
            override fun setComposingText(t: CharSequence, p: Int): Boolean { replace(t.toString()); composing = t.toString(); return true }
            override fun commitText(t: CharSequence, p: Int): Boolean { replace(t.toString()); composing = ""; return true }
            override fun finishComposingText(): Boolean { composing = ""; return true }
            override fun deleteSurroundingText(b: Int, a: Int): Boolean { repeat(b) { press("delete") }; repeat(a) { press("forwardDelete") }; return true }
            override fun performEditorAction(a: Int): Boolean { press("return"); return true }
            override fun sendKeyEvent(e: KeyEvent): Boolean { if (e.action == KeyEvent.ACTION_DOWN) handle(e); return true }
        }
    }
    override fun onKeyDown(c: Int, e: KeyEvent) = handle(e) || super.onKeyDown(c, e)

    private fun handle(e: KeyEvent): Boolean {
        val m = buildList { if (e.isMetaPressed) add("cmd"); if (e.isAltPressed) add("opt"); if (e.isCtrlPressed) add("ctrl"); if (e.isShiftPressed) add("shift") }
        val named = NAMED[e.keyCode]
        if (named != null) { press(named, m); return true }
        if (KeyEvent.isModifierKey(e.keyCode) || e.isSystem) return false
        if (e.isMetaPressed || e.isCtrlPressed) { val u = e.getUnicodeChar(0); if (u == 0) return false; press(String(Character.toChars(u)), m); return true }
        val u = e.unicodeChar and KeyCharacterMap.COMBINING_ACCENT_MASK
        if (u == 0) return false
        type(String(Character.toChars(u))); return true
    }
    private companion object {
        val NAMED = mapOf(
            KeyEvent.KEYCODE_ENTER to "return", KeyEvent.KEYCODE_NUMPAD_ENTER to "return", KeyEvent.KEYCODE_TAB to "tab", KeyEvent.KEYCODE_DEL to "delete", KeyEvent.KEYCODE_FORWARD_DEL to "forwardDelete", KeyEvent.KEYCODE_ESCAPE to "escape",
            KeyEvent.KEYCODE_DPAD_LEFT to "left", KeyEvent.KEYCODE_DPAD_RIGHT to "right", KeyEvent.KEYCODE_DPAD_UP to "up", KeyEvent.KEYCODE_DPAD_DOWN to "down", KeyEvent.KEYCODE_MOVE_HOME to "home", KeyEvent.KEYCODE_MOVE_END to "end",
            KeyEvent.KEYCODE_PAGE_UP to "pageUp", KeyEvent.KEYCODE_PAGE_DOWN to "pageDown") + (0..11).associate { KeyEvent.KEYCODE_F1 + it to "f${it + 1}" }
    }
}
