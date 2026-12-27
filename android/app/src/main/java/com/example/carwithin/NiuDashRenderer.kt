package com.example.carwithin

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RadialGradient
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.view.View
import androidx.core.graphics.PathParser
import java.util.Locale
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Native renderer for the approved NIU riding dashboard. It draws the full-bleed sky scenes and
 * instrument layout directly on a Canvas; no WebView is involved. All numeric values come from
 * [NiuDashValues] and [NiuRideStats]; missing values render as "—".
 */
internal object NiuDashRenderer {
    private val photoPaint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val clockCache = NiuDashClockCache()
    fun render(
        canvas: Canvas,
        width: Int,
        height: Int,
        stats: NiuRideStats,
        options: NiuDashOptions,
        values: NiuDashValues,
        weather: NiuWeather?,
        systemDark: Boolean,
        compensation: NiuAspectCompensation = NiuAspectCompensation.NONE,
        outputHeightHint: Float? = null,
        nowMillis: Long = System.currentTimeMillis(),
    ) {
        val targetW = width.coerceAtLeast(1)
        val targetH = height.coerceAtLeast(1)
        val sanitized = niuDashSanitize(options)
        val dark = niuDashIsNight(sanitized, systemDark)
        val pale = !dark && sanitized.scene != NIU_DASH_SCENE_BLACK
        val (logicalW, logicalH) = niuDashLogicalSize(targetW, targetH, compensation)
        val ratio = logicalW / logicalH.coerceAtLeast(1f)
        val layout = niuDashLayoutFor(ratio)
        val wide = layout == NiuDashLayout.WIDE
        val small = ratio < 1.5f
        val square = ratio < 1.2f
        val standard = !wide && !small
        val scale = if (small) logicalW / 345f else logicalH / (if (wide) 260f else 420f)
        val W = logicalW / scale
        val H = logicalH / scale
        val compact = wide && ((outputHeightHint ?: logicalH) < 220f || W < 715f)

        canvas.save()
        // Logical layout is stretched back into the fixed output (pixel aspect compensation once).
        canvas.scale(targetW / logicalW, targetH / logicalH)
        val photo = NiuDashPhotos.images.value[sanitized.scene]
        if (photo != null) {
            val fill = max(logicalW / photo.width, logicalH / photo.height)
            val dx = (logicalW - photo.width * fill) / 2f
            val dy = (logicalH - photo.height * fill) / 2f
            canvas.drawBitmap(photo, null, RectF(dx, dy, logicalW - dx, logicalH - dy), photoPaint)
            val overlayPercent = NiuDashPhotoOverlay.percent(
                day = sanitized.photoOverlayDayPercent,
                night = sanitized.photoOverlayNightPercent,
                isNight = dark,
            )
            canvas.drawColor(NiuDashPhotoOverlay.argb(overlayPercent, dark))
        } else {
            val bgScale = max(logicalW / 800f, logicalH / 260f)
            canvas.save()
            canvas.translate((logicalW - 800f * bgScale) / 2f, (logicalH - 260f * bgScale) / 2f)
            canvas.scale(bgScale, bgScale)
            drawSky(canvas, sanitized.scene.takeUnless { it in NIU_DASH_CUSTOM_SCENES } ?: NIU_DASH_SCENE_SNOW, dark)
            canvas.restore()
        }

        canvas.save()
        canvas.scale(scale, scale)
        DashDraw(
            canvas = canvas,
            W = W,
            H = H,
            options = sanitized,
            values = values,
            stats = stats,
            weather = weather,
            dark = dark,
            pale = pale,
            wide = wide,
            small = small,
            square = square,
            standard = standard,
            compact = compact,
            clockText = clockCache.text(nowMillis),
        ).draw()
        canvas.restore()
        canvas.restore()
    }

    internal fun drawThumbnail(canvas: Canvas, width: Int, height: Int, scene: Int, dark: Boolean) {
        val w = width.coerceAtLeast(1)
        val h = height.coerceAtLeast(1)
        canvas.save()
        canvas.clipRect(0f, 0f, w.toFloat(), h.toFloat())
        val scale = max(w / 800f, h / 260f)
        canvas.translate((w - 800f * scale) / 2f, (h - 260f * scale) / 2f)
        canvas.scale(scale, scale)
        drawSky(canvas, niuDashSanitize(NiuDashOptions(scene = scene)).scene, dark)
        canvas.restore()
    }
}

/** Small native sky swatch used by the scene selector. */
internal class NiuDashSceneThumbView(context: Context) : View(context) {
    var scene: Int = NIU_DASH_SCENE_SNOW
    var dark: Boolean = true

    fun setSceneState(scene: Int, dark: Boolean) {
        if (this.scene != scene || this.dark != dark) {
            this.scene = scene
            this.dark = dark
            invalidate()
        }
    }

    override fun onDraw(canvas: Canvas) {
        NiuDashRenderer.drawThumbnail(canvas, width.coerceAtLeast(1), height.coerceAtLeast(1), scene, dark)
    }
}

// ------------------------------- scene cache -------------------------------

private data class DashStar(val cx: Float, val cy: Float, val r: Float, val alpha: Float)
private data class DashSnowBucket(val path: Path, val alpha: Float)

private class DashSceneGeometry(
    val iceFar: Path,
    val crest: Path,
    val crestOutline: Path,
    val snowBuckets: List<DashSnowBucket>,
    val stars: List<DashStar>,
    val mid: Path,
    val near: Path,
    val iceHighlight: Path,
    val cHighlight: Path,
)

private class DashRng(seed: Long) {
    private var seed = seed
    fun next(): Double {
        seed = (seed * 16807L) % 2147483647L
        return seed.toDouble() / 2147483647.0
    }
}

private fun dashRound(value: Float): Float = floor(value + 0.5f)

private fun dashRidge(
    points: List<Pair<Float, Float>>,
    rough: Float,
    rng: DashRng,
): List<Pair<Float, Float>> {
    val arr = ArrayList<Pair<Float, Float>>()
    if (points.isEmpty()) return arr
    arr.add(points[0])
    fun seg(x: Float, y: Float, u: Float, v: Float, h: Float) {
        if (u - x < 3f) {
            arr.add(u to v)
            return
        }
        val mx = (x + u) / 2f
        val my = (y + v) / 2f + ((rng.next() - 0.5) * h).toFloat()
        seg(x, y, mx, my, h * 0.62f)
        seg(mx, my, u, v, h * 0.62f)
    }
    for (i in 1 until points.size) {
        val a = points[i - 1]
        val b = points[i]
        seg(a.first, a.second, b.first, b.second, rough)
    }
    return arr.map { dashRound(it.first) to dashRound(it.second) }
}

private fun dashPolygon(points: List<Pair<Float, Float>>): Path {
    val path = Path()
    if (points.isEmpty()) return path
    path.moveTo(points[0].first, points[0].second)
    for (i in 1 until points.size) path.lineTo(points[i].first, points[i].second)
    path.lineTo(800f, 260f)
    path.lineTo(0f, 260f)
    path.close()
    return path
}

private fun dashPolyline(points: List<Pair<Float, Float>>): Path {
    val path = Path()
    if (points.isEmpty()) return path
    path.moveTo(points[0].first, points[0].second)
    for (i in 1 until points.size) path.lineTo(points[i].first, points[i].second)
    return path
}

private object NiuDashSceneCache {
    @Volatile private var cached: DashSceneGeometry? = null

    fun get(): DashSceneGeometry = cached ?: synchronized(this) {
        cached ?: build().also { cached = it }
    }

    private fun build(): DashSceneGeometry {
        val rng = DashRng(397L)
        val peaks = listOf(
            0f to 107f, 47f to 127f, 99f to 95f, 154f to 128f, 206f to 82f,
            226f to 98f, 240f to 93f, 287f to 138f, 308f to 131f, 363f to 167f,
            429f to 170f, 494f to 133f, 520f to 138f, 568f to 95f, 594f to 111f,
            637f to 75f, 695f to 121f, 732f to 106f, 800f to 134f,
        )
        val crestPoints = dashRidge(peaks, 19f, rng)

        val stars = ArrayList<DashStar>(112)
        repeat(112) {
            val cx = dashRound((rng.next() * 800.0).toFloat())
            val cy = dashRound((rng.next() * 103.0).toFloat())
            val r = if (rng.next() > 0.93) 1f else 0.55f
            val opacity = 0.14 + rng.next() * 0.6
            stars.add(DashStar(cx, cy, r, opacity.toFloat()))
        }

        val buckets = Array(8) { Path() }
        for ((x, y) in peaks) {
            for (j in 0 until 14) {
                val l = 8.0 + rng.next() * 49.0
                val d = if (x < 400f) 1.0 else -1.0
                val dx = d * (rng.next() * 22.0 - 6.0)
                val opacity = rng.next() * 0.5
                val dx1 = dashRound(dx.toFloat())
                val dy1 = dashRound((l * 0.53).toFloat())
                val dx2 = dashRound((d * rng.next() * 13.0).toFloat())
                val dy2 = dashRound((l * 0.4).toFloat())
                val dx3 = dashRound((-d * rng.next() * 12.0).toFloat())
                val p1x = x + dx1
                val p1y = y + dy1
                val p2x = p1x + dx2
                val p2y = p1y + dy2
                val p3x = p2x + dx3
                val p3y = p2y - 6f
                val bucket = ((opacity / 0.5) * 8.0).toInt().coerceIn(0, 7)
                val path = buckets[bucket]
                path.moveTo(x, y)
                path.lineTo(p1x, p1y)
                path.lineTo(p2x, p2y)
                path.lineTo(p3x, p3y)
                path.close()
            }
        }
        val snowBuckets = buckets.mapIndexed { index, path ->
            DashSnowBucket(path, ((index + 0.5f) / 8f) * 0.5f)
        }

        val icePoints = dashRidge(
            listOf(
                0f to 103f, 89f to 85f, 143f to 103f, 175f to 96f, 229f to 120f,
                274f to 99f, 355f to 142f, 421f to 148f, 507f to 114f, 530f to 102f,
                619f to 112f, 687f to 82f, 800f to 93f,
            ),
            23f,
            rng,
        )
        val midPoints = dashRidge(
            listOf(
                0f to 134f, 110f to 112f, 195f to 161f, 250f to 124f, 315f to 161f,
                375f to 181f, 452f to 174f, 555f to 139f, 590f to 148f, 677f to 111f,
                800f to 154f,
            ),
            12f,
            rng,
        )
        val nearPoints = dashRidge(
            listOf(
                0f to 127f, 93f to 157f, 156f to 145f, 212f to 169f, 262f to 162f,
                366f to 188f, 449f to 186f, 541f to 160f, 636f to 148f, 680f to 156f,
                800f to 115f,
            ),
            9f,
            rng,
        )
        return DashSceneGeometry(
            iceFar = dashPolygon(icePoints),
            crest = dashPolygon(crestPoints),
            crestOutline = dashPolyline(crestPoints),
            snowBuckets = snowBuckets,
            stars = stars,
            mid = dashPolygon(midPoints),
            near = dashPolygon(nearPoints),
            iceHighlight = NiuDashVectors.iceHighlight,
            cHighlight = NiuDashVectors.cHighlight,
        )
    }
}

private object NiuDashVectors {
    val icons: Array<Path> by lazy {
        arrayOf(
            "M4 7h13v11H4z M20 10v5 M11 9l-2 4h4l-2 3",
            "M3 19L9 5m12 14L15 5M12 6v3m0 5v4",
            "M5 18c-4-8 4-12 15-14 0 10-3 18-13 15M3 22l12-12",
            "M14 2L4 14h7l-1 8 10-13h-7Z",
            "M1 12h4l2-5 4 10 4-10 3 5h5",
            "M2 13h4l3-8 6 14 3-6h4",
            "M7 5h10a4 4 0 0 1 0 8H7a3.5 3.5 0 0 0 0 7h10 M6 5a2.2 2.2 0 1 1-4.4 0 2.2 2.2 0 1 1 4.4 0 M22 20a2.2 2.2 0 1 1-4.4 0 2.2 2.2 0 1 1 4.4 0",
            "M12 3a9 9 0 1 1 0 18 9 9 0 0 1 0-18M12 7v5l4 2",
        ).map { parsePath(it) }.toTypedArray()
    }
    val arrow: Path by lazy { parsePath("M21.6 2.4 13 21.5a1 1 0 0 1-1.9-.2L9 15l-6.3-2.1a1 1 0 0 1-.2-1.9l19.1-8.6Z") }
    val moon: Path by lazy { parsePath("M20 1a9.5 9.5 0 1 0 11 12A9.5 9 0 0 1 20 1Z") }
    val star: Path by lazy { parsePath("m28 0 1 3 3 1-3 1-1 3-1-3-3-1 3-1z") }
    val sunRays: Path by lazy { parsePath("M21 1v-1m10 11h2M28 4l1.6-1.6M14 4l-1.4-1.4") }
    val cloud: Path by lazy { parsePath("M7 25a6 6 0 0 1-1-12 8.1 8.1 0 0 1 15 1 5.6 5.6 0 1 1 1 11Z") }
    val bolt: Path by lazy { parsePath("M21 13L12 24h5l-2 8 8-11h-5l3-8Z") }
    val iceHighlight: Path by lazy { parsePath("M385 184Q346 191 106 228L194 219Z M415 184Q471 198 693 228L568 213Z") }
    val cHighlight: Path by lazy { parsePath("M388 184L211 218L239 216Z M412 184L589 218L561 216Z") }

    private fun parsePath(data: String): Path = PathParser.createPathFromPathData(data) ?: Path()
}

private val DASH_REGULAR: Typeface = Typeface.create("sans-serif", Typeface.NORMAL)
private val DASH_MEDIUM: Typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
private val DASH_BOLD: Typeface = Typeface.create("sans-serif", Typeface.BOLD)

private fun dashTypeface(weight: Int): Typeface = when {
    weight >= 600 -> DASH_BOLD
    weight >= 500 -> DASH_MEDIUM
    else -> DASH_REGULAR
}

private fun withAlpha(color: Int, alpha: Float): Int {
    val a = (alpha.coerceIn(0f, 1f) * 255f).roundToInt()
    return (a shl 24) or (color and 0x00FFFFFF)
}

private val DASH_NIGHT_PALETTES: Array<IntArray> = arrayOf(
    intArrayOf(
        0xFF01040B.toInt(), 0xFF081B37.toInt(), 0xFF337FAB.toInt(), 0xFF4D8DBB.toInt(),
        0xFF102A48.toInt(), 0xFF071528.toInt(), 0xFF030912.toInt(), 0xFF54D0EF.toInt(), 0xFF237CAF.toInt(),
    ),
    intArrayOf(
        0xFF0F0817.toInt(), 0xFF38203A.toInt(), 0xFFBF6146.toInt(), 0xFFC9836C.toInt(),
        0xFF522539.toInt(), 0xFF2E172B.toInt(), 0xFF130A19.toInt(), 0xFFFFBB72.toInt(), 0xFFDD6140.toInt(),
    ),
    intArrayOf(
        0xFF000000.toInt(), 0xFF000000.toInt(), 0xFF000000.toInt(), 0xFF000000.toInt(),
        0xFF000000.toInt(), 0xFF000000.toInt(), 0xFF000000.toInt(), 0xFF58C8E3.toInt(), 0xFF2476B3.toInt(),
    ),
)

private val DASH_DAY_PALETTES: Array<IntArray> = arrayOf(
    intArrayOf(
        0xFFEFF9FF.toInt(), 0xFF96CDF4.toInt(), 0xFFC9F2FF.toInt(), 0xFFFFFFFF.toInt(),
        0xFF6396BD.toInt(), 0xFF90B9D3.toInt(), 0xFFD4E9F6.toInt(), 0xFF0459AE.toInt(), 0xFF009FD5.toInt(),
    ),
    intArrayOf(
        0xFFFFF7ED.toInt(), 0xFFFFCDAB.toInt(), 0xFFFFE1A8.toInt(), 0xFFFFF6E5.toInt(),
        0xFFBA785E.toInt(), 0xFFE3A882.toInt(), 0xFFFFDFC1.toInt(), 0xFFA53C14.toInt(), 0xFFEE761B.toInt(),
    ),
    intArrayOf(
        0xFF000000.toInt(), 0xFF000000.toInt(), 0xFF000000.toInt(), 0xFF000000.toInt(),
        0xFF000000.toInt(), 0xFF000000.toInt(), 0xFF000000.toInt(), 0xFF65E6FF.toInt(), 0xFF3283FF.toInt(),
    ),
)

private fun dashPalette(dark: Boolean, scene: Int): IntArray =
    (if (dark) DASH_NIGHT_PALETTES else DASH_DAY_PALETTES)[scene.coerceIn(0, 2)]

private fun drawSky(canvas: Canvas, scene: Int, dark: Boolean) {
    if (scene == NIU_DASH_SCENE_BLACK) {
        canvas.drawColor(Color.BLACK)
        return
    }
    val colors = dashPalette(dark, scene)
    val a = colors[0]
    val b = colors[1]
    val c = colors[2]
    val ice = colors[3]
    val far = colors[4]
    val mid = colors[5]
    val near = colors[6]
    val geom = NiuDashSceneCache.get()
    val p = Paint(Paint.ANTI_ALIAS_FLAG)
    p.style = Paint.Style.FILL
    p.shader = LinearGradient(
        0f, 0f, 0f, 260f,
        intArrayOf(a, b, c, near),
        floatArrayOf(0f, 0.36f, 0.65f, 1f),
        Shader.TileMode.CLAMP,
    )
    canvas.drawRect(0f, 0f, 800f, 260f, p)
    if (dark) {
        p.shader = null
        for (star in geom.stars) {
            p.color = withAlpha(Color.WHITE, star.alpha)
            canvas.drawCircle(star.cx, star.cy, star.r, p)
        }
    }
    if (scene == NIU_DASH_SCENE_SUNSET) {
        p.shader = null
        p.color = 0xFFFFE4A8.toInt()
        canvas.drawCircle(510f, 124f, 22f, p)
    }
    p.shader = null
    p.color = withAlpha(ice, 0.45f)
    canvas.drawPath(geom.iceFar, p)
    p.color = far
    canvas.drawPath(geom.crest, p)
    canvas.save()
    canvas.clipPath(geom.crest)
    for (bucket in geom.snowBuckets) {
        p.color = withAlpha(ice, bucket.alpha)
        canvas.drawPath(bucket.path, p)
    }
    canvas.restore()
    p.style = Paint.Style.STROKE
    p.strokeWidth = 1.3f
    p.color = withAlpha(ice, 0.7f)
    canvas.drawPath(geom.crestOutline, p)
    p.style = Paint.Style.FILL
    p.color = mid
    canvas.drawPath(geom.mid, p)
    p.color = near
    canvas.drawPath(geom.near, p)
    p.shader = LinearGradient(
        0f, 0f, 0f, 260f,
        intArrayOf(
            withAlpha(a, 0.8f), withAlpha(a, 0.66f), withAlpha(a, 0.03f), withAlpha(a, 0.62f),
            withAlpha(a, 0.03f), withAlpha(a, 0.69f), withAlpha(a, 0.85f),
        ),
        floatArrayOf(0f, 0.23f, 0.36f, 0.5f, 0.64f, 0.77f, 1f),
        Shader.TileMode.CLAMP,
    )
    canvas.drawRect(0f, 0f, 800f, 260f, p)
    p.shader = null
    p.color = withAlpha(ice, 0.36f)
    canvas.drawPath(geom.iceHighlight, p)
    p.color = withAlpha(c, 0.65f)
    canvas.drawPath(geom.cHighlight, p)
    p.shader = LinearGradient(
        0f, 160f, 0f, 260f,
        intArrayOf(withAlpha(near, 0f), a),
        floatArrayOf(0f, 1f),
        Shader.TileMode.CLAMP,
    )
    canvas.drawRect(0f, 160f, 800f, 100f, p)
}

/** One vector set for the phone preview, navigation and dashboard encoder frames. */
internal fun drawNiuWeatherIcon(
    canvas: Canvas, dataAvailable: Boolean, condition: String, dark: Boolean, pale: Boolean,
    paint: Paint = Paint(Paint.ANTI_ALIAS_FLAG),
) {
    fun shape(style: Paint.Style, color: Int): Paint = paint.apply {
        reset()
        isAntiAlias = true
        this.style = style
        this.color = color
    }
    val alpha = if (dataAvailable) 1f else 0.45f
    val glyph = if (dataAvailable) niuDashWeatherGlyph(condition) else NiuDashWeatherGlyph.CLOUDY
    // Center the visible vector, including the lower rain, snow and fog strokes.
    val iconMidY = when (glyph) {
        NiuDashWeatherGlyph.CLEAR -> 10f
        NiuDashWeatherGlyph.PARTLY_CLOUDY -> 12.5f
        NiuDashWeatherGlyph.CLOUDY -> 16.5f
        NiuDashWeatherGlyph.THUNDER -> 20f
        else -> 21f
    }
    canvas.translate(0f, -iconMidY)
    val cloudFill = if (dark) 0xFFA9C5DD.toInt() else 0xFFF5FBFF.toInt()
    fun drawMoon() {
        val p = shape(Paint.Style.FILL, withAlpha(0xFFEDC98C.toInt(), alpha))
        canvas.drawPath(NiuDashVectors.moon, p)
        p.color = withAlpha(0xFFC0DEEF.toInt(), alpha)
        canvas.drawPath(NiuDashVectors.star, p)
    }
    fun drawSun() {
        val p = shape(Paint.Style.FILL, withAlpha(0xFFFFAE15.toInt(), alpha))
        canvas.drawCircle(21f, 11f, 7.6f, p)
        val rays = shape(Paint.Style.STROKE, withAlpha(0xFFED9206.toInt(), alpha))
        rays.strokeWidth = 2.2f
        rays.strokeCap = Paint.Cap.ROUND
        canvas.drawPath(NiuDashVectors.sunRays, rays)
    }
    fun drawCloud() {
        val cloud = shape(Paint.Style.FILL, withAlpha(cloudFill, alpha))
        canvas.drawPath(NiuDashVectors.cloud, cloud)
        if (pale) {
            val stroke = shape(Paint.Style.STROKE, withAlpha(0xFF35658A.toInt(), alpha))
            stroke.strokeWidth = 1.6f
            stroke.strokeJoin = Paint.Join.ROUND
            canvas.drawPath(NiuDashVectors.cloud, stroke)
        }
    }
    when (glyph) {
        NiuDashWeatherGlyph.CLEAR ->
            if (dataAvailable && niuDashWeatherUsesMoon(condition, dark)) drawMoon() else drawSun()
        NiuDashWeatherGlyph.PARTLY_CLOUDY -> {
            if (dataAvailable && niuDashWeatherUsesMoon(condition, dark)) drawMoon() else drawSun()
            drawCloud()
        }
        NiuDashWeatherGlyph.CLOUDY -> drawCloud()
        NiuDashWeatherGlyph.RAIN -> {
            drawCloud()
            val rain = shape(Paint.Style.STROKE, withAlpha(
                if (pale) 0xFF2E7FBF.toInt() else 0xFF5DB8F5.toInt(), alpha,
            ))
            rain.strokeWidth = 2.2f
            rain.strokeCap = Paint.Cap.ROUND
            canvas.drawLine(12f, 27f, 10f, 33f, rain)
            canvas.drawLine(19f, 27f, 17f, 33f, rain)
            canvas.drawLine(26f, 27f, 24f, 33f, rain)
        }
        NiuDashWeatherGlyph.THUNDER -> {
            drawCloud()
            val bolt = shape(Paint.Style.FILL, withAlpha(0xFFFFD24A.toInt(), alpha))
            canvas.drawPath(NiuDashVectors.bolt, bolt)
        }
        NiuDashWeatherGlyph.SNOW -> {
            drawCloud()
            val snow = shape(Paint.Style.FILL, withAlpha(
                if (pale) 0xFF3F86A6.toInt() else 0xFFDDF4FF.toInt(), alpha,
            ))
            canvas.drawCircle(11f, 29f, 2.2f, snow)
            canvas.drawCircle(19f, 32f, 2.2f, snow)
            canvas.drawCircle(27f, 29f, 2.2f, snow)
        }
        NiuDashWeatherGlyph.FOG -> {
            drawCloud()
            val fog = shape(Paint.Style.STROKE, withAlpha(
                if (pale) 0xFF35658A.toInt() else cloudFill, alpha,
            ))
            fog.strokeWidth = 2.2f
            fog.strokeCap = Paint.Cap.ROUND
            canvas.drawLine(9f, 29f, 27f, 29f, fog)
            canvas.drawLine(12f, 34f, 24f, 34f, fog)
        }
    }
}

private class DashDraw(
    val canvas: Canvas,
    val W: Float,
    val H: Float,
    val options: NiuDashOptions,
    val values: NiuDashValues,
    val stats: NiuRideStats,
    val weather: NiuWeather?,
    val dark: Boolean,
    val pale: Boolean,
    val wide: Boolean,
    val small: Boolean,
    val square: Boolean,
    val standard: Boolean,
    val compact: Boolean,
    val clockText: String,
) {
    private val scene = options.scene.takeUnless { it in NIU_DASH_CUSTOM_SCENES } ?: NIU_DASH_SCENE_SNOW
    private val palette = dashPalette(dark, scene)
    private val accent = palette[7]
    private val startColor = palette[8]
    private val green = when {
        pale -> 0xFF006342.toInt()
        dark -> 0xFF58D7AB.toInt()
        else -> 0xFF58EFB7.toInt()
    }
    private val dim = when {
        pale -> 0xFF233C53.toInt()
        dark -> 0xFFA1B6C9.toInt()
        else -> 0xFFC6D6E4.toInt()
    }
    private val ink = when {
        pale -> 0xFF071B32.toInt()
        dark -> 0xFFC5D6E7.toInt()
        else -> 0xFFF8FCFF.toInt()
    }
    private val paper = when {
        pale -> if (scene == NIU_DASH_SCENE_SUNSET) 0xFFFFF4E9.toInt() else 0xFFF1FAFF.toInt()
        else -> 0xFF020916.toInt()
    }
    private val white = ink
    private val plateColor = if (pale) {
        if (scene == NIU_DASH_SCENE_SNOW) 0xFFF5FBFF.toInt() else 0xFFFFF8EF.toInt()
    } else 0xFF030711.toInt()
    private val trackColor = if (pale) 0xFF385577.toInt() else 0xFFB4DFFF.toInt()

    private val shapePaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG)

    private fun shape(style: Paint.Style = Paint.Style.FILL, color: Int = Color.WHITE): Paint {
        shapePaint.reset()
        shapePaint.isAntiAlias = true
        shapePaint.style = style
        shapePaint.color = color
        shapePaint.strokeWidth = 0f
        shapePaint.strokeCap = Paint.Cap.BUTT
        shapePaint.strokeJoin = Paint.Join.MITER
        shapePaint.shader = null
        return shapePaint
    }

    private fun prepareText(
        size: Float,
        weight: Int,
        color: Int,
        align: Paint.Align,
        letterSpacingEm: Float = 0f,
        skewX: Float = 0f,
    ): Paint {
        textPaint.reset()
        textPaint.isAntiAlias = true
        textPaint.style = Paint.Style.FILL
        textPaint.typeface = dashTypeface(weight)
        textPaint.textSize = size
        textPaint.color = color
        textPaint.textAlign = align
        textPaint.letterSpacing = letterSpacingEm
        textPaint.textSkewX = skewX
        return textPaint
    }

    private fun ellipsize(text: String, paint: Paint, maxWidth: Float): String {
        if (maxWidth <= 0f) return ""
        if (paint.measureText(text) <= maxWidth) return text
        val ellipsis = "…"
        var end = text.length
        while (end > 1 && paint.measureText(text.substring(0, end) + ellipsis) > maxWidth) end--
        val candidate = if (end <= 0) ellipsis else text.substring(0, end) + ellipsis
        return if (paint.measureText(candidate) <= maxWidth) candidate else ""
    }

    private val rowBounds = android.graphics.Rect()

    private fun text(
        text: String,
        x: Float,
        y: Float,
        size: Float,
        weight: Int = 500,
        color: Int = ink,
        align: Paint.Align = Paint.Align.LEFT,
        maxWidth: Float? = null,
        minSize: Float = size * 0.55f,
        letterSpacingEm: Float = 0f,
        skewX: Float = 0f,
        centerY: Float? = null,
    ): Float {
        val shownText = NiuLoc.tr(text)
        if (shownText.isEmpty()) return 0f
        val p = prepareText(size, weight, color, align, letterSpacingEm, skewX)
        fun baseline(shown: String): Float {
            val center = centerY ?: return y
            p.getTextBounds(shown, 0, shown.length, rowBounds)
            return center - rowBounds.exactCenterY()
        }
        if (maxWidth != null && maxWidth > 0f) {
            val measured = p.measureText(shownText)
            if (measured > maxWidth) {
                val fitted = (size * maxWidth / measured).coerceAtLeast(minSize)
                p.textSize = fitted
                if (p.measureText(shownText) > maxWidth) {
                    val shown = ellipsize(shownText, p, maxWidth)
                    if (shown.isEmpty()) return 0f
                    canvas.drawText(shown, x, baseline(shown), p)
                    return p.measureText(shown)
                }
            }
        }
        canvas.drawText(shownText, x, baseline(shownText), p)
        return p.measureText(shownText)
    }

    private fun measureTextFor(size: Float, weight: Int, text: String): Float {
        val p = Paint(Paint.ANTI_ALIAS_FLAG)
        p.typeface = dashTypeface(weight)
        p.textSize = size
        return p.measureText(NiuLoc.tr(text))
    }

    private fun valueUnitCentered(
        value: String,
        unit: String,
        cx: Float,
        y: Float,
        valueSize: Float,
        unitSize: Float,
        valueWeight: Int,
        unitWeight: Int,
        valueColor: Int,
        unitColor: Int,
        maxWidth: Float,
    ) {
        val vp = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            typeface = dashTypeface(valueWeight)
            textSize = valueSize
            color = valueColor
        }
        val up = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            typeface = dashTypeface(unitWeight)
            textSize = unitSize
            color = unitColor
        }
        val shownValue = NiuLoc.tr(value)
        val shownUnit = NiuLoc.tr(unit)
        var gap = valueSize * 0.22f
        var total = vp.measureText(shownValue) + gap + up.measureText(shownUnit)
        if (maxWidth > 0f && total > maxWidth) {
            val factor = (maxWidth / total).coerceAtLeast(0.1f)
            vp.textSize = valueSize * factor
            up.textSize = unitSize * factor
            gap *= factor
            total = vp.measureText(shownValue) + gap + up.measureText(shownUnit)
        }
        val start = cx - total / 2f
        val vw = vp.measureText(shownValue)
        canvas.drawText(shownValue, start, y, vp)
        canvas.drawText(shownUnit, start + vw + gap, y, up)
    }

    private fun valueThenUnit(
        value: String,
        unit: String,
        x: Float,
        y: Float,
        valueSize: Float,
        unitSize: Float,
        valueWeight: Int,
        unitWeight: Int,
        valueColor: Int,
        unitColor: Int,
        maxValueWidth: Float,
        maxUnitWidth: Float,
        gap: Float,
        unitDy: Float = 0f,
        centerY: Float? = null,
    ): Float {
        val vw = text(
            value, x, y, valueSize, valueWeight, valueColor, Paint.Align.LEFT,
            if (maxValueWidth > 0f) maxValueWidth else null, valueSize * 0.5f, centerY = centerY,
        )
        val unitX = x + vw + gap
        val uw = text(
            unit, unitX, y + unitDy, unitSize, unitWeight, unitColor, Paint.Align.LEFT,
            if (maxUnitWidth > 0f) maxUnitWidth else null, unitSize * 0.6f, centerY = centerY,
        )
        return unitX + uw
    }

    private fun valueRightThenUnit(
        value: String,
        unit: String,
        valueEndX: Float,
        unitX: Float,
        y: Float,
        valueSize: Float,
        unitSize: Float,
        valueWeight: Int,
        unitWeight: Int,
        valueColor: Int,
        unitColor: Int,
        maxValueWidth: Float,
        maxUnitWidth: Float,
        unitDy: Float = 0f,
    ) {
        text(
            value, valueEndX, y, valueSize, valueWeight, valueColor, Paint.Align.RIGHT,
            if (maxValueWidth > 0f) maxValueWidth else null, valueSize * 0.5f,
        )
        text(
            unit, unitX, y + unitDy, unitSize, unitWeight, unitColor, Paint.Align.LEFT,
            if (maxUnitWidth > 0f) maxUnitWidth else null, unitSize * 0.6f,
        )
    }

    private fun icon(index: Int, x: Float, y: Float, s: Float, color: Int) {
        val path = NiuDashVectors.icons.getOrNull(index) ?: return
        canvas.save()
        canvas.translate(x, y)
        canvas.scale(s / 24f, s / 24f)
        val p = shape(Paint.Style.STROKE, color)
        p.strokeWidth = 2f
        p.strokeCap = Paint.Cap.ROUND
        p.strokeJoin = Paint.Join.ROUND
        canvas.drawPath(path, p)
        canvas.restore()
    }

    private fun chargeBar(x: Float, y: Float, bw: Float, height: Float) {
        val soc = values.soc
        val filled = if (soc == null) 0 else floor(soc / 5.0 + 0.5).toInt().coerceIn(0, 20)
        val cellW = bw / 20f
        val emptyColor = if (pale) 0xFFA4BBBE.toInt() else 0xFF415261.toInt()
        val p = shape()
        val cellRight = (cellW - 1.65f).coerceAtLeast(0.5f)
        for (j in 0 until 20) {
            val left = x + j * cellW
            p.color = if (j < filled) green else emptyColor
            canvas.drawRoundRect(RectF(left, y, left + cellRight, y + height), 1.2f, 1.2f, p)
        }
    }

    private fun dial(cx: Float, cy: Float, r: Float, col: Int, start: Int, speedKmh: Double?) {
        canvas.save()
        canvas.translate(cx, cy)
        canvas.scale(r / 126f, r / 126f)

        val platePaint = Paint(Paint.ANTI_ALIAS_FLAG)
        platePaint.style = Paint.Style.FILL
        platePaint.shader = RadialGradient(
            0f, 0f, 130f,
            intArrayOf(withAlpha(plateColor, 0.30f), withAlpha(plateColor, 0.257f), withAlpha(plateColor, 0f)),
            floatArrayOf(0f, 0.65f, 1f),
            Shader.TileMode.CLAMP,
        )
        canvas.save()
        canvas.translate(0f, -32f)
        canvas.scale(1f, 105f / 130f)
        canvas.drawCircle(0f, 0f, 130f, platePaint)
        canvas.restore()

        val fraction = if (speedKmh != null) (speedKmh.coerceIn(0.0, 120.0) / 120.0).toFloat() else 0f
        val startAngle = -194f
        val fullSweep = 208f
        val arcRect = RectF(-126f, -126f, 126f, 126f)

        val stroke = Paint(Paint.ANTI_ALIAS_FLAG)
        stroke.style = Paint.Style.STROKE
        stroke.strokeCap = Paint.Cap.ROUND
        stroke.strokeWidth = 5f
        stroke.color = withAlpha(trackColor, 0.21f)
        canvas.drawArc(arcRect, startAngle, fullSweep, false, stroke)

        if (speedKmh != null && fraction > 0.001f) {
            val sweep = fullSweep * fraction
            val glow = Paint(Paint.ANTI_ALIAS_FLAG)
            glow.style = Paint.Style.STROKE
            glow.strokeCap = Paint.Cap.ROUND
            glow.strokeWidth = 14f
            glow.color = withAlpha(col, 0.09f)
            canvas.drawArc(arcRect, startAngle, sweep, false, glow)
            val progress = Paint(Paint.ANTI_ALIAS_FLAG)
            progress.style = Paint.Style.STROKE
            progress.strokeCap = Paint.Cap.ROUND
            progress.strokeWidth = 6f
            progress.shader = LinearGradient(
                -126f, 0f, 126f, 0f,
                intArrayOf(start, col),
                floatArrayOf(0f, 0.8f),
                Shader.TileMode.CLAMP,
            )
            canvas.drawArc(arcRect, startAngle, sweep, false, progress)
        }

        val tick = Paint(Paint.ANTI_ALIAS_FLAG)
        tick.style = Paint.Style.STROKE
        tick.strokeCap = Paint.Cap.BUTT
        val litLimit = if (speedKmh != null) floor(fraction * 60f + 0.0001f).toInt() else -1
        for (i in 0..60) {
            val angleDeg = -104f + 208f * i / 60f
            val rad = Math.toRadians(angleDeg.toDouble())
            val sinA = sin(rad).toFloat()
            val cosA = cos(rad).toFloat()
            val major = i % 5 == 0
            val length = if (major) 11f else 5f
            val x1 = 117f * sinA
            val y1 = -117f * cosA
            val x2 = (117f - length) * sinA
            val y2 = -(117f - length) * cosA
            tick.color = withAlpha(if (i <= litLimit) col else trackColor, if (major) 0.95f else 0.56f)
            tick.strokeWidth = if (major) 2.5f else 1.25f
            canvas.drawLine(x1, y1, x2, y2, tick)
        }

        if (speedKmh != null) {
            val angleDeg = -104f + 208f * fraction
            val rad = Math.toRadians(angleDeg.toDouble())
            val mx = 126f * sin(rad).toFloat()
            val my = -126f * cos(rad).toFloat()
            val marker = shape(Paint.Style.FILL, col)
            canvas.drawCircle(mx, my, 8f, marker)
            marker.color = Color.WHITE
            canvas.drawCircle(mx, my, 4.5f, marker)
        }

        val speedColor = when {
            pale -> 0xFF061B33.toInt()
            dark -> 0xFFDDE9F4.toInt()
            else -> 0xFFFFFFFF.toInt()
        }
        text(
            niuDashFormatSpeed(stats), 0f, 28f, 128f, 700, speedColor, Paint.Align.CENTER,
            maxWidth = 196f, minSize = 64f, skewX = -0.14f,
        )
        text(
            "km/h", 0f, 54f, 21f, 600, col, Paint.Align.CENTER,
            maxWidth = 120f, minSize = 12f, letterSpacingEm = 1f / 21f,
        )
        canvas.restore()
    }

    private fun drawWheelStrip(strip: NiuDashWheelStripLayout) {
        val radius = min(9f, strip.height / 2f)
        val rect = RectF(strip.left, strip.top, strip.right, strip.bottom)
        if (scene != NIU_DASH_SCENE_BLACK) {
            val fill = shape(Paint.Style.FILL, withAlpha(paper, 0.63f))
            canvas.drawRoundRect(rect, radius, radius, fill)
        }
        val border = shape(Paint.Style.STROKE, withAlpha(ink, 0.18f))
        border.strokeWidth = 1f
        canvas.drawRoundRect(rect, radius, radius, border)
        val dividerX = (strip.left + strip.right) / 2f
        val divider = shape(Paint.Style.STROKE, withAlpha(ink, 0.18f))
        divider.strokeWidth = 1f
        canvas.drawLine(dividerX, strip.top + 6f, dividerX, strip.bottom - 6f, divider)
        val padding = if (strip.height < 30f) 7f else 9f
        val halfWidth = strip.width / 2f
        for (index in 0..1) {
            val left = strip.left + index * halfWidth
            val right = left + halfWidth
            val label = if (index == 0) "前" else "后"
            val pressure = if (index == 0) values.frontPressureBar else values.backPressureBar
            val temperature = if (index == 0) values.frontTemperatureC else values.backTemperatureC
            drawWheelStripColumn(
                left, right, strip.top, strip.bottom, label, pressure, temperature,
                strip.pressureVisible, strip.temperatureVisible, padding,
            )
        }
    }

    private fun drawWheelStripColumn(
        left: Float,
        right: Float,
        top: Float,
        bottom: Float,
        label: String,
        pressure: Double?,
        temperature: Double?,
        pressureOn: Boolean,
        temperatureOn: Boolean,
        padding: Float,
    ) {
        val compact = bottom - top < 30f
        val labelSize = if (compact) 10.5f else 12f
        val centerY = (top + bottom) / 2f
        val labelWidth = measureTextFor(labelSize, 600, label)
        val labelX = left + padding
        text(
            label, labelX, 0f, labelSize, 600, dim, Paint.Align.LEFT,
            centerY = centerY, maxWidth = max(10f, labelWidth + 1f), minSize = labelSize * 0.7f,
        )
        val metricLeft = labelX + max(10f, labelWidth) + 5f
        val available = max(16f, right - padding - metricLeft)
        val count = (if (pressureOn) 1 else 0) + (if (temperatureOn) 1 else 0)
        if (count == 0) return
        val gap = if (count > 1) 5f else 0f
        val cellWidth = max(12f, (available - gap * (count - 1)) / count)
        val valueSize = if (compact) 14f else 16f
        val unitSize = if (compact) 9.5f else 10.5f
        val baseline = centerY + valueSize * 0.34f
        var x = metricLeft
        if (pressureOn) {
            valueUnitCentered(
                niuDashFormatPressureBar(pressure), "bar", x + cellWidth / 2f, baseline,
                valueSize, unitSize, 700, 500, ink, dim, cellWidth,
            )
            x += cellWidth + gap
        }
        if (temperatureOn) {
            valueUnitCentered(
                niuDashFormatWheelTemperatureC(temperature), "°C", x + cellWidth / 2f, baseline,
                valueSize, unitSize, 700, 500, ink, dim, cellWidth,
            )
        }
    }

    private fun drawWideWheelSideColumn(
        W: Float,
        px: Float,
        compact: Boolean,
        pressureOn: Boolean,
        temperatureOn: Boolean,
    ) {
        if (!pressureOn && !temperatureOn) return
        val center = W * 0.84f
        val dialHalf = min(127f, W * 0.18f)
        val minLeft = W / 2f + dialHalf + 8f
        val maxRight = W - px
        val halfWidth = max(24f, min(center - minLeft, maxRight - center))
        val maxWidth = halfWidth * 2f
        val separatorY = (106f + 163f) / 2f
        val separator = shape(Paint.Style.STROKE, withAlpha(ink, 0.18f))
        separator.strokeWidth = 1f
        canvas.drawLine(center - halfWidth + 4f, separatorY, center + halfWidth - 4f, separatorY, separator)
        drawWideWheelRow(
            center, maxWidth, 106f, compact, "前",
            values.frontPressureBar, values.frontTemperatureC, pressureOn, temperatureOn,
        )
        drawWideWheelRow(
            center, maxWidth, 163f, compact, "后",
            values.backPressureBar, values.backTemperatureC, pressureOn, temperatureOn,
        )
    }

    private fun drawWideWheelRow(
        centerX: Float,
        maxWidth: Float,
        baseline: Float,
        compact: Boolean,
        label: String,
        pressure: Double?,
        temperature: Double?,
        pressureOn: Boolean,
        temperatureOn: Boolean,
    ) {
        if (!pressureOn && !temperatureOn) return
        var labelSize = if (compact) 14f else 16f
        var valueSize = if (compact) 20f else 23f
        var unitSize = if (compact) 11f else 13f
        val iconSize = 16f
        val pressureText = niuDashFormatPressureBar(pressure)
        val temperatureText = niuDashFormatWheelTemperatureC(temperature)
        fun metricWidth(value: String, unit: String): Float =
            measureTextFor(valueSize, 700, value) + 2f + measureTextFor(unitSize, 500, unit)
        fun totalWidth(currentLabelSize: Float): Float {
            val labelWidth = measureTextFor(currentLabelSize, 600, label)
            val pressureWidth = if (pressureOn) metricWidth(pressureText, "bar") else 0f
            val temperatureWidth = if (temperatureOn) metricWidth(temperatureText, "°C") else 0f
            val gap = if (pressureOn && temperatureOn) 7f else 0f
            return iconSize + 4f + labelWidth + 6f + pressureWidth + gap + temperatureWidth
        }
        var total = totalWidth(labelSize)
        if (total > maxWidth && total > 0f) {
            val factor = maxWidth / total
            valueSize = max(13f, valueSize * factor)
            unitSize = max(8f, unitSize * factor)
            labelSize = max(10f, labelSize * factor)
            total = totalWidth(labelSize)
        }
        val labelWidth = measureTextFor(labelSize, 600, label)
        val startX = centerX - total / 2f
        val centerY = baseline - valueSize * 0.32f
        drawTirePressureIcon(startX, centerY - iconSize / 2f, iconSize, accent)
        val labelX = startX + iconSize + 4f
        text(
            label, labelX, 0f, labelSize, 600, dim, Paint.Align.LEFT,
            centerY = centerY, maxWidth = max(9f, labelWidth + 1f), minSize = labelSize * 0.7f,
        )
        var x = labelX + labelWidth + 6f
        if (pressureOn) {
            x += drawWheelMetricInline(pressureText, "bar", x, centerY, valueSize, unitSize)
            if (temperatureOn) x += 7f
        }
        if (temperatureOn) {
            drawWheelMetricInline(temperatureText, "°C", x, centerY, valueSize, unitSize)
        }
    }

    private fun drawWheelMetricInline(
        value: String,
        unit: String,
        x: Float,
        centerY: Float,
        valueSize: Float,
        unitSize: Float,
    ): Float {
        val valueWidth = text(
            value, x, 0f, valueSize, 700, ink, Paint.Align.LEFT,
            centerY = centerY, minSize = valueSize * 0.7f,
        )
        val unitWidth = text(
            unit, x + valueWidth + 2f, 0f, unitSize, 500, dim, Paint.Align.LEFT,
            centerY = centerY, minSize = unitSize * 0.7f,
        )
        return valueWidth + 2f + unitWidth
    }

    // Rounded tire cross-section, three tread blocks and a gauge needle.
    private fun drawTirePressureIcon(x: Float, y: Float, size: Float, color: Int) {
        if (size <= 0f) return
        val save = canvas.save()
        canvas.translate(x, y)
        canvas.scale(size / 24f, size / 24f)
        val outline = Path().apply {
            moveTo(6f, 3.5f)
            cubicTo(2.1f, 7.6f, 1.4f, 13.1f, 4.3f, 17.5f)
            quadTo(4.9f, 18.5f, 6.3f, 18.5f)
            lineTo(17.7f, 18.5f)
            quadTo(19.1f, 18.5f, 19.7f, 17.5f)
            cubicTo(22.6f, 13.1f, 21.9f, 7.6f, 18f, 3.5f)
            for (cx in 7..17 step 5) {
                moveTo(cx.toFloat(), 18.5f)
                lineTo(cx.toFloat(), 20.7f)
            }
            moveTo(11f, 12.3f)
            lineTo(15.2f, 8.1f)
        }
        val stroke = shape(Paint.Style.STROKE, color).apply {
            strokeWidth = 2.5f
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }
        canvas.drawPath(outline, stroke)
        canvas.drawCircle(11f, 12.3f, 2.25f, shape(Paint.Style.FILL, color))
        canvas.restoreToCount(save)
    }

    fun draw() {
        val mask = options.effectiveMask
        val show = BooleanArray(6) { (mask and (1 shl it)) != 0 }
        val hasLeft = (mask and 3) != 0
        val rows = listOf(2, 3, 4, 5).filter { show[it] }
        val tight = small && rows.isNotEmpty()
        val speedValue = niuDashSpeedValue(stats)
        val socIsLastKnown = values.soc != null && values.socIsLastKnown
        val socText = niuDashFormatInt(values.soc).let { if (socIsLastKnown) "↺$it" else it }
        val socLabel = if (socIsLastKnown) "上次" else "电量"
        val rangeText = niuDashFormatInt(values.rangeKm)
        val vals = listOf(
            socText,
            rangeText,
            niuDashFormatDecimal(values.whKm, 1),
            niuDashFormatDecimal(values.amps, 1),
            niuDashFormatDecimal(values.resistanceMOhm, 1),
            niuDashFormatMv(values.deltaMV),
        )
        val labels = listOf(socLabel, "预计续航", "平均能耗", "电流", "电阻差", "压差")
        val units = listOf("%", "km", "Wh/km", "A", "mΩ", "mV")
        val wheelPressure = options.wheelPressure
        val wheelTemperature = options.wheelTemperature
        val wheelActive = wheelPressure || wheelTemperature
        val specialWideTire = wide && wheelActive && (options.cloudSoc || rows.isEmpty())
        val dashLayout = when {
            wide -> NiuDashLayout.WIDE
            square -> NiuDashLayout.SQUARE
            standard -> NiuDashLayout.STANDARD
            else -> NiuDashLayout.SMALL
        }
        val wheelStrip = if (wheelActive && !specialWideTire) {
            niuDashWheelStripLayout(W, H, dashLayout, wheelPressure, wheelTemperature, compact)
        } else null

        if (scene != NIU_DASH_SCENE_BLACK) {
            val midAlpha = if (pale) (if (wide) 0.24f else 0.5f) else (if (wide) 0.14f else 0.37f)
            val endAlpha = if (pale) 0.4f else 0.18f
            val overlay = shape(Paint.Style.FILL)
            overlay.shader = LinearGradient(
                0f, 0f, 0f, H,
                intArrayOf(withAlpha(paper, 0f), withAlpha(paper, midAlpha), withAlpha(paper, endAlpha)),
                floatArrayOf(0f, 0.48f, 1f),
                Shader.TileMode.CLAMP,
            )
            canvas.drawRect(0f, 0f, W, H, overlay)
            overlay.shader = null
        }

        val px = if (small) 14f else if (compact) 18f else 30f
        val top = if (small) 24f else 37f
        val headerY = top - (if (small) 6f else 8f)
        val weatherValue = weather
        val weatherHasData = weatherValue != null &&
            (weatherValue.temperature.isNotBlank() || weatherValue.weather.isNotBlank())
        val weatherIconScale = if (small) 0.72f else 1f
        canvas.save()
        canvas.translate(px, headerY)
        canvas.scale(weatherIconScale, weatherIconScale)
        drawNiuWeatherIcon(canvas, weatherHasData, weatherValue?.weather.orEmpty(), dark, pale, shapePaint)
        canvas.restore()

        val needBMS = show[0] && !options.cloudSoc && values.bmsFresh
        val end = W - px
        val clockWeek = clockText.substringBefore(' ')
        val clockTime = clockText.substringAfter(' ')
        val timeSize = if (small) 16f else 20f
        val weekSize = if (small) 10.5f else 12.5f
        val timeW = measureTextFor(timeSize, 700, clockTime)
        val weekW = measureTextFor(weekSize, 500, clockWeek)
        val clockGap = if (small) 3f else 5f
        val clockWidth = weekW + clockGap + timeW
        val clockLeft = end - clockWidth
        val dividerX = clockLeft - if (small) 7f else 10f
        val divider = shape(Paint.Style.STROKE, withAlpha(dim, 0.32f))
        divider.strokeWidth = 1f
        canvas.drawLine(dividerX, headerY - timeSize * 0.55f, dividerX, headerY + timeSize * 0.55f, divider)
        text(clockWeek, clockLeft, top, weekSize, 500, dim, Paint.Align.LEFT, centerY = headerY)
        text(clockTime, end, top, timeSize, 700, white, Paint.Align.RIGHT, centerY = headerY)
        val bmsRight = dividerX - (if (small) 7f else 10f)
        val bmsSize = if (small) 12f else 17f
        val bmsW = if (needBMS) measureTextFor(bmsSize, 650, "BMS") else 0f
        val bmsBlock = if (needBMS) bmsW + (if (small) 11f else 15f) else 0f
        val arrowSize = if (small) 17f else 24f
        val arrowScale = if (small) 0.76f else 1f
        val arrowRight = bmsRight - if (needBMS) bmsBlock + (if (small) 4f else 6f) else 0f
        val tempX = px + if (small) 30f else 42f
        val condX = px + if (small) 73f else 104f
        val headerRight = arrowRight - arrowSize - 6f
        val tempMax = (condX - 6f - tempX).coerceAtLeast(20f)
        val condMax = (headerRight - condX).coerceAtLeast(16f)
        text(
            niuDashWeatherTemperature(weatherValue), tempX, top, if (small) 16f else 22f, 650, ink,
            Paint.Align.LEFT, centerY = headerY, maxWidth = tempMax, minSize = if (small) 9f else 11f,
        )
        text(
            niuDashWeatherCondition(weatherValue), condX, top - 1f, if (small) 13f else 17f, 500, dim,
            Paint.Align.LEFT, centerY = headerY, maxWidth = condMax, minSize = if (small) 8f else 10f,
        )

        canvas.save()
        canvas.translate(arrowRight - arrowSize, headerY - 12f * arrowScale)
        canvas.scale(arrowScale, arrowScale)
        val arrowValid = niuDashFixFresh(stats)
        val arrowFill = if (arrowValid) accent else withAlpha(dim, 0.45f)
        val arrow = shape(Paint.Style.FILL, arrowFill)
        canvas.drawPath(NiuDashVectors.arrow, arrow)
        arrow.style = Paint.Style.STROKE
        arrow.color = if (arrowValid) accent else withAlpha(dim, 0.55f)
        arrow.strokeWidth = 1.2f
        arrow.strokeJoin = Paint.Join.ROUND
        canvas.drawPath(NiuDashVectors.arrow, arrow)
        canvas.restore()

        if (needBMS) {
            val dotGap = if (small) 5f else 7f
            val dotR = if (small) 3.2f else 4.2f
            val dotX = bmsRight - bmsW - dotGap - dotR
            val dotY = headerY
            val dot = shape(Paint.Style.FILL, green)
            canvas.drawCircle(dotX, dotY, dotR, dot)
            text(
                "BMS", bmsRight, top, bmsSize, 650, white, Paint.Align.RIGHT,
                centerY = headerY, maxWidth = if (small) 36f else 48f, minSize = 8f,
            )
        }

        val cloudWide = wide && options.cloudSoc
        if (specialWideTire) {
            dial(W / 2f, 149f, min(127f, W * 0.18f), accent, startColor, speedValue)
            val left = px
            val bw = if (compact) 161f else 184f
            if (show[0]) {
                val y = if (show[1]) 110f else 128f
                icon(0, left, y - 35f, 38f, green)
                val valueStart = left + 49f
                val pctW = measureTextFor(29f, 650, "%")
                val maxValW = max(36f, bw - 49f - pctW - 6f)
                valueThenUnit(
                    socText, "%", valueStart, y, 57f, 29f, 750, 650, green, green,
                    maxValW, pctW + 4f, 2f, unitDy = -1f,
                )
                chargeBar(left, y + 12f, bw, 9f)
            }
            if (show[1]) {
                val y = if (show[0]) 188f else 147f
                val valueEndX = left + if (compact) 133f else 152f
                val unitX = left + if (compact) 139f else 159f
                val valueSize = if (compact) 32f else 37f
                val valueMaxWidth = (valueEndX - left - 5f).coerceAtLeast(24f)
                val digitsWidth = minOf(valueMaxWidth, measureTextFor(valueSize, 700, "999"))
                val labelMax = (valueMaxWidth - digitsWidth - 6f).coerceAtLeast(24f)
                val labelW = text(
                    "预计续航", left, y - 4f, 18f, 500, dim, Paint.Align.LEFT,
                    maxWidth = labelMax, minSize = 7f,
                )
                val valueMax = maxOf(digitsWidth, valueEndX - (left + labelW + 5f))
                val unitMax = (W / 2f - min(127f, W * 0.18f) - unitX - 8f).coerceAtLeast(12f)
                valueRightThenUnit(
                    rangeText, "km", valueEndX, unitX, y, valueSize, 18f,
                    700, 600, ink, dim, valueMax, unitMax,
                )
            }
            drawWideWheelSideColumn(W, px, compact, wheelPressure, wheelTemperature)
        } else if (cloudWide) {
            // Match the iOS 260-unit canvas. The two readings flank the dial,
            // leaving the entire bottom row for trip distance and elapsed time.
            dial(W / 2f, 149f, min(127f, W * 0.18f), accent, startColor, speedValue)
            val side = W * 0.16f
            val span = min(176f, side * 1.55f)
            val valueSize = if (compact) 50f else 57f
            icon(0, side - 36f, 67f, 25f, green)
            text(socLabel, side - 6f, 86f, 18f, 500, dim, Paint.Align.LEFT, maxWidth = 60f, minSize = 12f)
            valueUnitCentered(socText, "%", side, 150f, valueSize, 25f, 750, 650, green, green, span)
            chargeBar(side - span / 2f, 166f, span, 8f)
            val right = W - side
            icon(1, right - 51f, 67f, 25f, accent)
            text("预计续航", right - 21f, 86f, 18f, 500, dim, Paint.Align.LEFT, maxWidth = 86f, minSize = 12f)
            valueUnitCentered(rangeText, "km", right, 150f, valueSize, 22f, 700, 500, ink, dim, span)
        } else if (standard || square) {
            val strip = wheelStrip
            val n = rows.size
            val split = show[0] && show[1]
            val mid = W / 2f
            var r = if (square) {
                if (n > 0) { if (hasLeft) 89f else 119f } else { if (hasLeft) 116f else 145f }
            } else if (options.cloudSoc) {
                min(172f, W * 0.20f)
            } else {
                if (n > 0) { if (hasLeft) W * 0.203f else 154f } else { if (hasLeft) W * 0.22f else 202f }
            }
            var cy = if (square) {
                if (hasLeft) { if (n > 0) 134f else 164f } else { if (n > 0) 161f else 186f }
            } else {
                if (n > 0) 178f else 220f
            }
            var squareSideY = (if (n > 0) 215f else 267f) - (strip?.sideShift ?: 0f)
            if (strip != null) {
                val footerBottom = H - strip.footerInset
                if (square) {
                    val footerLineY = footerBottom - 39f
                    if (n > 0) {
                        val bandTop = H - 87f - 18f - strip.rowShift
                        squareSideY = bandTop - 17f
                        val topLimit = 34f
                        val plateLimit = bandTop - 4f
                        val arcLimit = if (hasLeft) squareSideY - 15f else plateLimit
                        val rPlate = (plateLimit - topLimit) / 1.579f
                        val rArc = (arcLimit - topLimit) / 1.246f
                        r = maxOf(34f, minOf(r, minOf(rPlate, rArc)))
                        cy = maxOf(topLimit + r,
                            minOf(cy, minOf(plateLimit - 0.579f * r, arcLimit - 0.246f * r)))
                    } else {
                        squareSideY = minOf(squareSideY, footerLineY - 17f)
                        val topLimit = 34f
                        val plateLimit = footerLineY - 4f
                        r = maxOf(34f, minOf(r, (plateLimit - topLimit) / 1.579f))
                        cy = maxOf(topLimit + r, minOf(cy, plateLimit - 0.579f * r))
                    }
                } else {
                    val footerLineY = footerBottom - 65f
                    val bandTop = 288f - 25f - strip.rowShift
                    val plateLimit = if (n > 0) bandTop - 6f else footerLineY - 4f
                    val topLimit = 34f
                    r = maxOf(34f, minOf(r, (plateLimit - topLimit) / 1.579f))
                    cy = maxOf(topLimit + r, minOf(cy, plateLimit - 0.579f * r))
                }
            }
            dial(mid, cy, r, accent, startColor, speedValue)
            if (square) {
                val y = squareSideY
                val compactRow = strip != null && H < 320f
                if (show[0]) {
                    val x = if (split) 20f else mid - 64f
                    val iconSize = if (compactRow) 22f else 27f
                    icon(0, x, y - iconSize + 3f, iconSize, green)
                    val pctSize = if (compactRow) 18f else 20f
                    val pctW = measureTextFor(pctSize, 650, "%")
                    val valueStart = x + if (compactRow) 29f else 35f
                    val availableRight = if (split) 185f else x + 125f
                    val maxValW = (availableRight - valueStart - pctW - 6f).coerceAtLeast(18f)
                    valueThenUnit(
                        socText, "%", valueStart, y, if (compactRow) 30f else 35f, pctSize,
                        750, 650, green, green, maxValW, pctW + 6f, 3f,
                    )
                    chargeBar(x, y + if (compactRow) 5f else 7f, 125f, if (compactRow) 5f else 6f)
                }
                if (show[1]) {
                    val x = if (split) 190f else mid - 69f
                    val labelSize = if (compactRow) 12f else 13f
                    val valueSize = if (compactRow) 24f else 28f
                    val unitSize = if (compactRow) 14f else 15f
                    val valueRight = x + 112f
                    val unitX = x + 117f
                    val valueMaxWidth = (valueRight - x - 4f).coerceAtLeast(20f)
                    val digitsWidth = minOf(valueMaxWidth, measureTextFor(valueSize, 700, "999"))
                    val labelMax = (valueMaxWidth - digitsWidth - 4f).coerceAtLeast(22f)
                    val labelDrawn = text(
                        "预计续航", x, y, labelSize, 500, dim, Paint.Align.LEFT,
                        maxWidth = labelMax, minSize = 7f,
                    )
                    val valueMax = maxOf(digitsWidth, valueRight - (x + labelDrawn + 5f))
                    val unitMax = (end - unitX).coerceAtLeast(12f)
                    valueRightThenUnit(
                        rangeText, "km", valueRight, unitX, y + 2f, valueSize, unitSize,
                        700, 500, white, dim, valueMax, unitMax, unitDy = -1f,
                    )
                }
            } else {
                val side = W * 0.15f
                val cySide = if (n > 0) 154f else 202f
                if (show[0]) {
                    icon(0, side - 38f, cySide - 71f, 24f, green)
                    text(
                        socLabel, side - 6f, cySide - 52f, 20f, 500, dim, Paint.Align.LEFT,
                        maxWidth = side + 45f, minSize = 12f,
                    )
                    valueUnitCentered(socText, "%", side, cySide + 33f, 63f, 30f, 750, 650, green, green, 144f)
                    chargeBar(side - 72f, cySide + 52f, 144f, 9f)
                }
                if (show[1]) {
                    val x = W - side
                    icon(1, x - 53f, cySide - 71f, 25f, accent)
                    text(
                        "预计续航", x - 23f, cySide - 52f, 20f, 500, dim, Paint.Align.LEFT,
                        maxWidth = (end - (x - 23f)).coerceAtLeast(40f), minSize = 12f,
                    )
                    text(
                        rangeText, x, cySide + 33f, 58f, 700, white, Paint.Align.CENTER,
                        maxWidth = 144f, minSize = 26f,
                    )
                    text(
                        "km", x, cySide + 78f, 21f, 600, dim, Paint.Align.CENTER,
                        maxWidth = 80f, minSize = 12f,
                    )
                }
            }
            if (n > 0) {
                val p = if (square) 8f else 18f
                val area = W - 2f * p
                val extra = if (n > 1 && rows[0] == 2) (if (square) 15f else 23f) else 0f
                val step = (area - extra) / n
                val y = (if (square) H - 87f else 288f) - (strip?.rowShift ?: 0f)
                val bandTop = y - if (square) 18f else 25f
                val bandHeight = if (square) 64f else 92f
                if (scene != NIU_DASH_SCENE_BLACK) {
                    val band = shape(Paint.Style.FILL, withAlpha(paper, 0.63f))
                    canvas.drawRect(0f, bandTop, W, bandTop + bandHeight, band)
                }
                rows.forEachIndexed { j, i ->
                    val x = p + j * step + if (j > 0) extra else 0f
                    val colWidth = if (j == 0) step + extra else step
                    val center = x + colWidth / 2f
                    if (j > 0) {
                        val divider = shape(Paint.Style.STROKE, withAlpha(white, 0.2f))
                        divider.strokeWidth = 1f
                        canvas.drawLine(x, y - 10f, x, y - 10f + if (square) 40f else 62f, divider)
                    }
                    text(
                        labels[i], center, y, if (square) 13f else 18f, 500, dim, Paint.Align.CENTER,
                        maxWidth = (colWidth - 6f).coerceAtLeast(20f), minSize = if (square) 8f else 10f,
                    )
                    valueUnitCentered(
                        vals[i], units[i], center, y + if (square) 26f else 41f,
                        if (square) 19f else 32f, if (square) 11.5f else 17f, 700, 500, white, dim,
                        (colWidth - 6f).coerceAtLeast(20f),
                    )
                }
            }
        } else {
            val strip = wheelStrip
            val footerMoves = !small && strip != null && mask != 0 && rows.isNotEmpty() && hasLeft
            val radius = if (footerMoves) min(104f, W * 0.16f)
            else if (mask != 0) min(127f, W * 0.18f) else min(145f, W * 0.19f)
            val smallRowShift = if (small && strip != null && tight)
                maxOf(strip.rowShift, 278f - H) else 0f
            if (small) {
                val dx = if (hasLeft) 86f else 172.5f
                var dy = if (tight) 120f else 146f
                var dr = if (tight) 76f else if (hasLeft) 81f else 103f
                if (strip != null) {
                    val footerLineY = H - strip.footerInset - 39f
                    val topLimit = 34f
                    if (tight) {
                        val contentBottom = (181f - smallRowShift) - 16f
                        dr = maxOf(34f, minOf(dr, (contentBottom - topLimit) / 1.579f))
                        dy = maxOf(topLimit + dr, minOf(dy, contentBottom - 0.579f * dr))
                    } else {
                        val plateLimit = footerLineY - 2f
                        dr = maxOf(34f, minOf(dr, (plateLimit - topLimit) / 1.579f))
                        dy = maxOf(topLimit + dr, minOf(dy, plateLimit - 0.579f * dr))
                    }
                }
                dial(dx, dy, dr, accent, startColor, speedValue)
            } else {
                dial(W / 2f, if (footerMoves) 130f else if (mask != 0) 149f else 162f,
                    radius, accent, startColor, speedValue)
            }
            val left = if (small) 180f else px
            val bw = if (small) 147f else if (compact) 161f else 184f
            val leftShift = if (footerMoves) 14f else 0f
            val leftRangeShift = if (footerMoves) 24f else 0f
            val tightTire = small && strip != null && tight
            if (show[0]) {
                val baseY = if (small) {
                    if (show[1]) { if (tight) 82f else 102f } else { if (tight) 109f else 130f }
                } else {
                    if (show[1]) 110f else 128f
                }
                val y = if (tightTire) {
                    (181f - smallRowShift - 16f) - (if (show[1]) 44f else 24f)
                } else baseY - (if (!small && footerMoves) leftShift else 0f)
                val iconSize = if (small) 29f else 38f
                icon(0, left, y - (if (small) 27f else 35f), iconSize, green)
                val valueSize = if (small) 40f else 57f
                val pctSize = if (small) 21f else 29f
                val valueStart = left + (if (small) 37f else 49f)
                val pctW = measureTextFor(pctSize, 650, "%")
                val availableEnd = if (small) end else left + bw
                val maxValW = (availableEnd - valueStart - pctW - 6f).coerceAtLeast(20f)
                valueThenUnit(
                    socText, "%", valueStart, y, valueSize, pctSize, 750, 650, green, green,
                    maxValW, pctW + 4f, if (small) 3f else 4f, unitDy = if (small) 0f else -1f,
                )
                chargeBar(left, y + (if (small) 9f else 12f), bw, if (small) 7f else 9f)
            }
            if (show[1]) {
                val baseY = if (small) {
                    if (show[0]) { if (tight) 146f else 176f } else { if (tight) 112f else 142f }
                } else {
                    if (show[0]) 188f else 147f
                }
                var y = baseY - (if (!small && footerMoves) leftRangeShift else 0f)
                if (small && strip != null) {
                    y = if (tight) (181f - smallRowShift) - 16f
                    else minOf(y, H - strip.footerInset - 39f - 4f)
                }
                val labelSize = if (small) 13f else if (compact) 17f else 18f
                val valueEndX = left + if (small) 114f else if (compact) 133f else 152f
                val unitX = left + if (small) 119f else if (compact) 139f else 159f
                val unitSize = if (small) 14f else 18f
                val valueSize = if (small) 27f else if (compact) 32f else 37f
                val valueMaxWidth = (valueEndX - left - 5f).coerceAtLeast(24f)
                val digitsWidth = minOf(valueMaxWidth, measureTextFor(valueSize, 700, "999"))
                val labelMax = (valueMaxWidth - digitsWidth - 6f).coerceAtLeast(24f)
                val labelW = text(
                    "预计续航", left, y - (if (small) 3f else 4f), labelSize, 500, dim, Paint.Align.LEFT,
                    maxWidth = labelMax, minSize = 7f,
                )
                val valueMax = maxOf(digitsWidth, valueEndX - (left + labelW + 5f))
                val unitMax = (end - unitX).coerceAtLeast(12f)
                valueRightThenUnit(
                    rangeText, "km", valueEndX, unitX, y, valueSize, unitSize,
                    700, 600, white, dim, valueMax, unitMax,
                )
            }
            if (small) {
                val n = rows.size
                val rowShift = smallRowShift
                rows.forEachIndexed { idx, i ->
                    val spread = if (n == 4) floatArrayOf(54f, 142f, 220f, 297f) else null
                    val x = spread?.get(idx) ?: (9f + (idx + 0.5f) * 327f / n)
                    val colWidth = if (spread != null) {
                        when (idx) {
                            0 -> 101f
                            1 -> 79f
                            2 -> 80f
                            else -> 85f
                        }
                    } else (327f / n)
                    text(
                        labels[i], x, 181f - rowShift, 12f, 500, dim, Paint.Align.CENTER,
                        maxWidth = (colWidth - 4f).coerceAtLeast(20f), minSize = 8f,
                    )
                    valueUnitCentered(
                        vals[i], units[i], x, 205f - rowShift, 19f, 11.5f, 700, 500, white, dim,
                        (colWidth - 4f).coerceAtLeast(20f),
                    )
                    if (idx > 0) {
                        val dividerX = if (spread != null) {
                            when (idx) {
                                1 -> 101f
                                2 -> 180f
                                else -> 260f
                            }
                        } else x - 163.5f / n
                        val divider = shape(Paint.Style.STROKE, withAlpha(white, 0.22f))
                        divider.strokeWidth = 1f
                        canvas.drawLine(dividerX, 174f - rowShift, dividerX, 205f - rowShift, divider)
                    }
                }
            } else {
                val rowShift = strip?.rowShift ?: 0f
                rows.forEachIndexed { idx, i ->
                    val y = 137f + (idx - (rows.size - 1) / 2f) * (if (rows.size == 4) 39f else 47f) - rowShift
                    if (!compact) icon(i, W - 252f, y - 17f, 21f, accent)
                    val labelX = W - (if (compact) 196f else 224f)
                    val labelSize = if (compact) 16f else 17f
                    val labelW = text(
                        labels[i], labelX, y, labelSize, 500, dim, Paint.Align.LEFT,
                        maxWidth = (W - px - labelX - 20f).coerceAtLeast(24f), minSize = 10f,
                    )
                    val valueEndX = W - (if (compact) 73f else 89f)
                    val unitX = W - (if (compact) 67f else 80f)
                    val valueSize = if (compact) 24f else 27f
                    val unitSize = 16f
                    val valueMax = (valueEndX - (labelX + labelW + 5f)).coerceAtLeast(20f)
                    val unitMax = (W - px - unitX).coerceAtLeast(12f)
                    valueRightThenUnit(
                        vals[i], units[i], valueEndX, unitX, y, valueSize, unitSize,
                        650, 500, white, dim, valueMax, unitMax,
                    )
                }
            }
        }

        val tripText = niuDashFormatTripKm(stats.tripMeters)
        val elapsedText = niuDashFormatElapsed(stats.elapsedMs)
        if (wide && !cloudWide && !specialWideTire && mask != 0 && (rows.isEmpty() || !hasLeft)) {
            val side = if (hasLeft) W - (if (compact) 194f else 246f) else px
            canvas.save()
            canvas.translate(side, 0f)
            if (!compact) {
                icon(6, 0f, 91f, 21f, accent)
                icon(7, 0f, 146f, 21f, accent)
            }
            val off = if (compact) 0f else 29f
            val panelWidth = (W - px - side).coerceAtLeast(80f)
            text(
                "本次里程", off, 108f, 17f, 500, dim, Paint.Align.LEFT,
                maxWidth = (panelWidth - off - 20f).coerceAtLeast(40f), minSize = 10f,
            )
            val kmW = measureTextFor(17f, 500, "km")
            val tripStart = off + 87f
            val tripMax = (panelWidth - tripStart - kmW - 6f).coerceAtLeast(20f)
            valueThenUnit(
                tripText, "km", tripStart, 109f, 23f, 17f, 700, 500, white, dim,
                tripMax, kmW + 4f, 6f,
            )
            text(
                "骑行用时", off, 163f, 17f, 500, dim, Paint.Align.LEFT,
                maxWidth = (panelWidth - off - 20f).coerceAtLeast(40f), minSize = 10f,
            )
            val elapsedStart = off + 81f
            text(
                elapsedText, elapsedStart, 164f, 22f, 650, white, Paint.Align.LEFT,
                maxWidth = (panelWidth - elapsedStart - 2f).coerceAtLeast(30f), minSize = 12f,
            )
            canvas.restore()
        } else if (wide && !specialWideTire && mask == 0) {
            val right = W - (if (compact) 190f else 215f)
            icon(6, px, 84f, 21f, accent)
            text(
                "本次里程", px + 30f, 101f, 18f, 500, dim, Paint.Align.LEFT,
                maxWidth = (right - px - 38f).coerceAtLeast(40f), minSize = 10f,
            )
            val kmW = measureTextFor(20f, 500, "km")
            val tripMax = (right - px - kmW - 16f).coerceAtLeast(30f)
            valueThenUnit(
                tripText, "km", px, 162f, 49f, 20f, 700, 500, white, dim,
                tripMax, kmW + 6f, 6f,
            )
            icon(7, right, 84f, 21f, accent)
            text(
                "骑行用时", right + 31f, 101f, 18f, 500, dim, Paint.Align.LEFT,
                maxWidth = (W - px - (right + 31f)).coerceAtLeast(30f), minSize = 10f,
            )
            text(
                elapsedText, right, 160f, if (compact) 38f else 43f, 700, white, Paint.Align.LEFT,
                maxWidth = (W - px - right).coerceAtLeast(40f), minSize = if (compact) 20f else 24f,
            )
        } else {
            val footerBottom = H - (wheelStrip?.footerInset ?: 0f)
            val y = footerBottom - (if (small) 14f else if (standard) 24f else 15f)
            val sepY = footerBottom - (if (small) 39f else if (standard) 65f else 47f)
            val sep = shape(Paint.Style.STROKE, withAlpha(white, 0.22f))
            sep.strokeWidth = 1f
            canvas.drawLine(px, sepY, end, sepY, sep)
            val iconSize = if (small) 15f else 21f
            val footerY = (footerBottom + sepY) / 2f
            val iconY = footerY - iconSize / 2f
            val labelSize = if (small) 12f else 17f
            val valueSize = if (small) 16f else 22f
            val unitSize = if (small) 12f else 16f
            val tripLabelX = px + (if (small) 21f else 30f)
            val tripValueX = px + (if (small) 76f else 113f)
            val elapsedIconX = end - (if (small) 143f else 216f)
            val elapsedLabelX = end - (if (small) 122f else 186f)

            icon(6, px, iconY, iconSize, accent)
            text(
                "本次里程", tripLabelX, y, labelSize, 500, dim, Paint.Align.LEFT,
                centerY = footerY, maxWidth = (tripValueX - tripLabelX - 4f).coerceAtLeast(20f), minSize = if (small) 8f else 10f,
            )
            val kmW = measureTextFor(unitSize, 500, "km")
            val tripMaxEnd = (elapsedLabelX - 8f).coerceAtLeast(tripValueX + 20f)
            val tripMax = (tripMaxEnd - tripValueX - kmW - 8f).coerceAtLeast(14f)
            valueThenUnit(
                tripText, "km", tripValueX, y, valueSize, unitSize, 650, 500, white, dim,
                tripMax, kmW + 4f, if (small) 3f else 5f, centerY = footerY,
            )

            icon(7, elapsedIconX, iconY, iconSize, accent)
            val elapsedLabelW = text(
                "骑行用时", elapsedLabelX, y, labelSize, 500, dim, Paint.Align.LEFT,
                centerY = footerY, maxWidth = (end - elapsedLabelX - 8f).coerceAtLeast(20f),
                minSize = if (small) 8f else 10f,
            )
            val elapsedMax = (end - (elapsedLabelX + elapsedLabelW + 4f)).coerceAtLeast(20f)
            text(
                elapsedText, end, y, valueSize, 650, white, Paint.Align.RIGHT,
                centerY = footerY, maxWidth = elapsedMax, minSize = valueSize * 0.55f,
            )
        }
        wheelStrip?.let { drawWheelStrip(it) }
    }
}
