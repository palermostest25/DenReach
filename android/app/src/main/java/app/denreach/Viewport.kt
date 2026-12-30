package app.denreach

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/** Same maths as Viewport in Sources/DenReachProtocol/Geometry.swift, checked against the same fixtures. Logical units only. */
data class Viewport(val content: Dim, val view: Dim, val scale: Double, val origin: Pt) {
    val fitScale get() = min(view.w / max(content.w, 1.0), view.h / max(content.h, 1.0))
    val visible get() = Rect(origin.x, origin.y, view.w / scale, view.h / scale)

    fun toContent(x: Double, y: Double): Pt? = Pt(origin.x + x / scale, origin.y + y / scale).takeIf { it.x >= 0 && it.y >= 0 && it.x < content.w && it.y < content.h }

    private fun limit(s: Double) = min(max(s, min(fitScale, 1.0)), MAX)
    fun clamped(): Viewport {
        val s = limit(scale); val vw = view.w / s; val vh = view.h / s
        val x = if (vw >= content.w) (content.w - vw) / 2 else min(max(origin.x, 0.0), content.w - vw)
        val y = if (vh >= content.h) 0.0 else min(max(origin.y, 0.0), content.h - vh)
        return copy(scale = s, origin = Pt(x, y))
    }
    fun pan(dx: Double, dy: Double) = copy(origin = Pt(origin.x - dx / scale, origin.y - dy / scale)).clamped()
    fun zoom(by: Double, x: Double, y: Double): Viewport {
        val ax = origin.x + x / scale; val ay = origin.y + y / scale; val s = limit(scale * by)
        return copy(scale = s, origin = Pt(ax - x / s, ay - y / s)).clamped()
    }
    fun center(r: Rect): Viewport {
        val v = visible
        val x = if (r.w > v.w) r.x - 8 else r.x + r.w / 2 - v.w / 2
        return copy(origin = Pt(x, r.y + r.h / 2 - v.h / 2)).clamped()
    }
    fun follow(r: Rect, deadZone: Double = 0.15): Viewport {
        val v = visible
        fun axis(o: Double, len: Double, m: Double, lo: Double, hi: Double) = when {
            hi - lo > len - 2 * m -> if (lo < o || lo > o + len - m) lo - m else o
            lo < o + m -> lo - m
            hi > o + len - m -> hi + m - len
            else -> o
        }
        return copy(origin = Pt(axis(origin.x, v.w, v.w * deadZone, r.x, r.x + r.w), axis(origin.y, v.h, v.h * deadZone, r.y, r.y + r.h))).clamped()
    }
    fun resizeView(new: Dim, keep: Rect?): Viewport {
        val v = visible; val mx = v.x + v.w / 2; val my = v.y + v.h / 2
        val n = copy(view = new, origin = Pt(mx - new.w / scale / 2, my - new.h / scale / 2)).clamped()
        return if (keep != null) n.follow(keep) else n
    }
    fun resizeContent(new: Dim) = copy(content = new).clamped()

    companion object {
        const val READABLE = 16.0 / 13.0
        const val MAX = 6.0
        fun open(content: Dim, view: Dim, preferred: Double?, focus: Rect?): Viewport {
            val s = preferred ?: min(max(READABLE, view.w / max(content.w, 1.0)), READABLE * 1.5)
            val v = Viewport(content, view, max(s, 0.01), Pt(0.0, 0.0))
            return if (focus != null) v.center(focus) else v.clamped()
        }
    }
    fun moved(o: Viewport?) = o == null || abs(o.origin.x - origin.x) > 0.01 || abs(o.origin.y - origin.y) > 0.01 || o.scale != scale
}
