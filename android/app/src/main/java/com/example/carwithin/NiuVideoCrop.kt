package com.example.carwithin

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import kotlin.math.abs
import kotlin.math.roundToInt

internal enum class NiuVideoMode(val title: String) {
    ORIGINAL("原始画面"), SMART("智能识别视频区域"), MANUAL("手动框选区域")
}

// Top-left origin, relative to the upright portrait capture, never to the dashboard.
internal data class NiuVideoBox(
    val left: Float = 0f, val top: Float = .04f,
    val right: Float = 1f, val bottom: Float = .30f,
) {
    fun valid() = left >= 0 && top >= 0 && right <= 1 && bottom <= 1 &&
        right - left >= .24f && bottom - top >= .11f

    fun drag(x: Float, y: Float, dx: Float, dy: Float): NiuVideoBox {
        val horizontal = when {
            abs(x - left) < .12f && x < (left + right) / 2 -> copy(left = (left + dx).coerceIn(0f, (right - .25f).coerceAtLeast(0f)))
            abs(x - right) < .12f -> copy(right = (right + dx).coerceIn((left + .25f).coerceAtMost(1f), 1f))
            else -> this
        }
        val resized = when {
            abs(y - top) < .055f && y < (top + bottom) / 2 -> horizontal.copy(top = (top + dy).coerceIn(0f, (bottom - .12f).coerceAtLeast(0f)))
            abs(y - bottom) < .055f -> horizontal.copy(bottom = (bottom + dy).coerceIn((top + .12f).coerceAtMost(1f), 1f))
            else -> horizontal
        }
        if (resized != this || abs(x - left) < .12f || abs(x - right) < .12f ||
            abs(y - top) < .055f || abs(y - bottom) < .055f) return resized
        val moveX = dx.coerceIn(-left, 1 - right)
        val moveY = dy.coerceIn(-top, 1 - bottom)
        return NiuVideoBox(left + moveX, top + moveY, right + moveX, bottom + moveY)
    }
}

internal data class NiuVideoChoice(
    val mode: NiuVideoMode = NiuVideoMode.ORIGINAL,
    val box: NiuVideoBox = NiuVideoBox(),
) {
    fun save(context: Context) {
        with(box) {
            prefs(context).edit().putString("choice", listOf(mode.name, left, top, right, bottom).joinToString(",")).apply()
        }
    }

    companion object {
        private fun prefs(context: Context) = context.getSharedPreferences("niu_video_crop", Context.MODE_PRIVATE)
        fun load(context: Context): NiuVideoChoice {
            val parts = prefs(context).getString("choice", null)?.split(',') ?: return NiuVideoChoice()
            val mode = NiuVideoMode.entries.find { it.name == parts.first() } ?: return NiuVideoChoice()
            val v = parts.drop(1).mapNotNull { it.toFloatOrNull() }
            if (v.size != 4) return NiuVideoChoice()
            val box = NiuVideoBox(v[0], v[1], v[2], v[3])
            return if (box.valid()) NiuVideoChoice(mode, box) else NiuVideoChoice()
        }
    }
}

/** Look for two wide horizontal edges around a textured, landscape player near the top.
 * Sample only a 64-column thumbnail. Reject text rows, flat panels and ambiguous transitions. */
internal class NiuPlayerDetector {
    private var candidate: IntRange? = null
    private var misses = 0
    private var confirmed: IntRange? = null

    fun sample(luma: IntArray, rows: Int): IntRange? {
        val found = detect(luma, rows)
        val prior = candidate
        if (found != null && prior != null && abs(prior.first - found.first) <= 2 &&
            abs(prior.last - found.last) <= 2) {
            val old = confirmed
            if (old == null || abs(old.first - found.first) > 2 || abs(old.last - found.last) > 2)
                confirmed = found
            misses = 0
        } else if (++misses >= 3) confirmed = null
        candidate = found
        return confirmed
    }

    private fun detect(p: IntArray, rows: Int): IntRange? {
        if (rows < 65 || p.size < rows * 64) return null
        val edges = IntArray(rows)
        for (y in 1 until rows) {
            var count = 0
            var strength = 0
            var rising = 0
            for (x in 2..61) {
                val i = y * 64 + x
                val d = abs(p[i] - p[i - 64])
                if (d >= 18) {
                    count++
                    if (p[i] > p[i - 64]) rising++
                }
                strength += d.coerceAtMost(80)
            }
            // Inside a textured frame the gradients point both ways, unlike a player border.
            if (count >= 34 && maxOf(rising, count - rising) * 10 >= count * 7)
                edges[y] = count + strength / 60
        }
        var best = 0
        var region: IntRange? = null
        for (top in 0..22) {
            if (top != 0 && edges[top] == 0) continue
            for (h in 26..48) {
                val bottom = top + h
                if (bottom >= rows || edges[bottom] == 0) continue
                if (top == 0 && (h !in 34..38 || edges[bottom] < 90)) continue
                val score = edges[top] + edges[bottom] - 3 * abs(h - 36) - top / 2
                if (score <= best) continue
                var detail = 0
                for (y in top + 2 until bottom - 2) for (x in 3..60) {
                    val i = y * 64 + x
                    if (abs(p[i] - p[i - 1]) >= 8) detail++
                }
                if (detail < h * 3) continue
                best = score
                region = top until bottom
            }
        }
        return region
    }
}

internal class NiuScreenCrop(private val context: Context) {
    private var choice = NiuVideoChoice.load(context)
    private var width = 0
    private var height = 0
    private var nextCheck = 0L
    private var detector = NiuPlayerDetector()
    private var crop: Rect? = null
    private val small by lazy { Bitmap.createBitmap(64, 72, Bitmap.Config.ARGB_8888) }
    private val pixels by lazy { IntArray(64 * 72) }
    private val paint = Paint(Paint.FILTER_BITMAP_FLAG)

    fun sourceRect(source: Bitmap, now: Long): Rect? {
        val resized = source.width != width || source.height != height
        if (!resized && now < nextCheck) return crop
        nextCheck = now + 350
        val selected = NiuVideoChoice.load(context)
        if (resized || selected != choice) {
            width = source.width
            height = source.height
            detector = NiuPlayerDetector()
            choice = selected
        }
        val box = when {
            width >= height || choice.mode == NiuVideoMode.ORIGINAL -> null
            choice.mode == NiuVideoMode.MANUAL -> choice.box
            else -> {
                val rows = (height * 64 / width).coerceAtMost(72)
                val sourceRows = (width * rows / 64f).roundToInt()
                Canvas(small).drawBitmap(source, Rect(0, 0, width, sourceRows), Rect(0, 0, 64, rows), paint)
                small.getPixels(pixels, 0, 64, 0, 0, 64, rows)
                for (i in 0 until rows * 64) {
                    val c = pixels[i]
                    pixels[i] = ((c shr 16 and 255) * 77 + (c shr 8 and 255) * 150 + (c and 255) * 29) shr 8
                }
                detector.sample(pixels, rows)?.let {
                    val scale = width / (64f * height)
                    NiuVideoBox(top = it.first * scale, bottom = (it.last + 1) * scale)
                }
            }
        }
        crop = box?.let {
            Rect((it.left * width).roundToInt(), (it.top * height).roundToInt(),
                (it.right * width).roundToInt(), (it.bottom * height).roundToInt())
        }?.takeIf { it.width() > 0 && it.height() > 0 }
        return crop
    }
}
