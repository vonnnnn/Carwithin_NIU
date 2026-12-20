package com.example.carwithin

import android.graphics.Bitmap
import kotlin.math.cos
import kotlin.math.ln
import kotlin.math.sin
import kotlin.math.tan
import kotlin.math.min
import kotlin.math.max

internal const val NIU_BASEMAP_OVERVIEW_WIDTH = 1024
internal const val NIU_BASEMAP_OVERVIEW_HEIGHT = 760
internal const val NIU_BASEMAP_OVERVIEW_CENTRAL_HEIGHT = 320.0
internal const val NIU_BASEMAP_FOLLOW_SIZE = 1024
internal const val NIU_BASEMAP_MIN_INTERVAL_MS = 6_000L
internal const val NIU_BASEMAP_ERROR_BACKOFF_MS = 15_000L

internal data class NiuWorldPoint(val x: Double, val y: Double)

internal data class NiuBasemapCamera(
    val centerGcj: NiuGeoPoint,
    val zoom: Int,
    val widthPx: Int,
    val heightPx: Int,
)

internal data class NiuBasemapTile(
    val bitmap: Bitmap,
    val centerGcj: NiuGeoPoint,
    val zoom: Int,
    val widthPx: Int,
    val heightPx: Int,
    val isFollowing: Boolean = false,
) {
    // One conversion per tile, shared by preview, overview and navigation.
    private val dayBitmap by lazy { if (bitmap.width == widthPx) prepare(false) else bitmap }
    private val nightBitmap by lazy { prepare(true) }

    private fun prepare(night: Boolean): Bitmap {
        val w = bitmap.width
        val h = bitmap.height
        val pixels = IntArray(w * h)
        bitmap.getPixels(pixels, 0, w, 0, 0, w, h)
        if (night) for (i in pixels.indices) pixels[i] = niuAmapNightPixel(pixels[i])
        if (w == widthPx) niuSmoothAmapEdges(pixels, w, h, night)
        return Bitmap.createBitmap(pixels, w, h, Bitmap.Config.ARGB_8888)
    }

    fun image(night: Boolean): Bitmap = if (night) nightBitmap else dayBitmap
}

// Only soften stair steps in a standard-density tile, before overlays and rotation.
internal fun niuSmoothAmapEdges(pixels: IntArray, width: Int, height: Int, night: Boolean) {
    if (width < 3 || height < 3 || pixels.size / width < height) return
    val threshold = if (night) 18 else 4
    val tones = if (night) 30..170 else 202..255
    var above = pixels.copyOf(width)
    var row = IntArray(width)
    fun green(pixel: Int) = (pixel ushr 8) and 255
    for (y in 1 until height - 1) {
        val offset = y * width
        pixels.copyInto(row, 0, offset, offset + width)
        for (x in 1 until width - 1) {
            val center = row[x]
            if (green(center) !in tones) continue
            val left = row[x - 1]
            val right = row[x + 1]
            if (kotlin.math.abs(green(left) - green(right)) < threshold) continue
            val top = above[x]
            val bottom = pixels[offset + x + width]
            if (kotlin.math.abs(green(top) - green(bottom)) < threshold ||
                green(left) !in tones || green(right) !in tones ||
                green(top) !in tones || green(bottom) !in tones) continue
            var result = center and 0xFF000000.toInt()
            for (shift in 0..16 step 8) {
                val sum = ((left ushr shift) and 255) + ((right ushr shift) and 255) +
                    ((top ushr shift) and 255) + ((bottom ushr shift) and 255)
                val value = (4 * ((center ushr shift) and 255) + sum + 4) / 8
                result = result or (value shl shift)
            }
            pixels[offset + x] = result
        }
        val old = above
        above = row
        row = old
    }
}

internal fun niuAmapNightPixel(pixel: Int): Int {
    val r = (pixel ushr 16) and 255
    val g = (pixel ushr 8) and 255
    val b = pixel and 255
    val alpha = pixel and 0xFF000000.toInt()
    val y = (54 * r + 183 * g + 19 * b) shr 8
    val spread = maxOf(r, g, b) - minOf(r, g, b)
    if (spread >= 18) {
        if (b > r && b >= g) return alpha or 0x103B59
        if (g > r && g > b) return alpha or 0x163C3B
        if (r > b && r >= g) return alpha or 0xA3855F
    }
    val street = (max(0, minOf(r, g, b) - 242) * 128 + 6) / 13
    val light = max(street, minOf(192, max(0, 232 - y) * 2))
    return alpha or ((23 + light) shl 16) or ((35 + light) shl 8) or (50 + light)
}

/** Widget size in CSS/world pixels at the given integer zoom. */
internal fun niuMercatorWorldSize(zoom: Int): Double = 256.0 * (1 shl zoom.coerceIn(0, 20))

/** Web Mercator world-pixel projection (GCJ-02 coordinates for AMap static imagery). */
internal fun niuProjectMercator(point: NiuGeoPoint, zoom: Int): NiuWorldPoint {
    val zoomClamped = zoom.coerceIn(0, 20)
    val lat = point.latitude.coerceIn(-85.05112878, 85.05112878)
    val world = niuMercatorWorldSize(zoomClamped)
    val x = (point.longitude + 180.0) / 360.0 * world
    val sinLat = sin(Math.toRadians(lat))
    val y = (0.5 - ln((1.0 + sinLat) / (1.0 - sinLat)) / (4.0 * Math.PI)) * world
    return NiuWorldPoint(x, y)
}

internal fun niuUnprojectMercator(worldPoint: NiuWorldPoint, zoom: Int): NiuGeoPoint {
    val world = niuMercatorWorldSize(zoom)
    val lon = worldPoint.x / world * 360.0 - 180.0
    val n = Math.PI - 2.0 * Math.PI * worldPoint.y / world
    val lat = Math.toDegrees(kotlin.math.atan(kotlin.math.sinh(n)))
    return NiuGeoPoint(lat, lon)
}

internal fun niuMercatorMetersPerPixel(latitude: Double, zoom: Int): Double =
    156543.03392 * cos(Math.toRadians(latitude.coerceIn(-85.0, 85.0))) / (1 shl zoom.coerceIn(0, 20))

internal fun niuBasemapDesiredSpanMeters(speedKmh: Double?): Double {
    val fraction = (speedKmh ?: 0.0).coerceIn(0.0, 60.0) / 60.0
    return 220.0 + 200.0 * fraction
}

/** Fits the union of all alternatives and start/end in padded request pixels; largest integer zoom. */
internal fun niuBasemapOverviewCamera(
    routes: List<NiuRoute>,
    widthPx: Int = NIU_BASEMAP_OVERVIEW_WIDTH,
    heightPx: Int = NIU_BASEMAP_OVERVIEW_HEIGHT,
): NiuBasemapCamera? {
    val gcjPoints = routes.flatMap { it.points }
        .filter { it.isValid }
        .map { niuWgs84ToGcj02(it) }
    if (gcjPoints.size < 2) return null
    val fitWidth = widthPx * 0.78
    // Fit route bounds into the central 1024x~320 band, leaving vertical imagery for tall previews.
    val fitHeight = min(heightPx.toDouble(), NIU_BASEMAP_OVERVIEW_CENTRAL_HEIGHT) * 0.78
    for (zoom in 17 downTo 1) {
        val projected = gcjPoints.map { niuProjectMercator(it, zoom) }
        val minX = projected.minOf { it.x }
        val maxX = projected.maxOf { it.x }
        val minY = projected.minOf { it.y }
        val maxY = projected.maxOf { it.y }
        val spanX = maxX - minX
        val spanY = maxY - minY
        if (spanX <= fitWidth && spanY <= fitHeight) {
            val center = niuUnprojectMercator(NiuWorldPoint((minX + maxX) / 2.0, (minY + maxY) / 2.0), zoom)
            return NiuBasemapCamera(center, zoom, widthPx, heightPx)
        }
    }
    val zoom = 1
    val projected = gcjPoints.map { niuProjectMercator(it, zoom) }
    val center = niuUnprojectMercator(
        NiuWorldPoint(
            (projected.minOf { it.x } + projected.maxOf { it.x }) / 2.0,
            (projected.minOf { it.y } + projected.maxOf { it.y }) / 2.0,
        ),
        zoom,
    )
    return NiuBasemapCamera(center, zoom, widthPx, heightPx)
}

internal fun niuBasemapEligible(
    route: NiuRoute?,
    sessionKey: String,
    onlineConsent: Boolean,
    planning: Boolean,
    planningGpx: Boolean,
): Boolean = route != null && route.vehicleMode != null && onlineConsent && sessionKey.isNotBlank() &&
    !planning && !planningGpx

/** Pre-route local preview: may load the current-position follow basemap before any route exists. */
internal fun niuBasemapPreRouteEligible(
    hasValidPosition: Boolean,
    sessionKey: String,
    onlineConsent: Boolean,
    planning: Boolean,
    planningGpx: Boolean,
): Boolean = hasValidPosition && sessionKey.isNotBlank() && onlineConsent && !planning && !planningGpx

internal fun niuBasemapOverviewScale(outWidth: Float, outHeight: Float, tileWidth: Int, tileHeight: Int): Float {
    val w = outWidth.coerceAtLeast(1f)
    val h = outHeight.coerceAtLeast(1f)
    return max(w / tileWidth.coerceAtLeast(1), h / tileHeight.coerceAtLeast(1))
}

/**
 * Follow-screen scale k. Keeps the speed-based vertical span target and guarantees the rotated
 * bitmap covers every screen corner even when the current GPS offset from the tile center is large.
 */
internal fun niuBasemapFollowScale(
    width: Float,
    height: Float,
    tileWidthPx: Int,
    tileHeightPx: Int,
    metersPerPixel: Double,
    desiredSpanMeters: Double,
    dxWorldPx: Double,
    dyWorldPx: Double,
    anchorFractionY: Double = 0.68,
): Double {
    val w = width.coerceAtLeast(1f).toDouble()
    val h = height.coerceAtLeast(1f).toDouble()
    val spanScale = h * metersPerPixel.coerceAtLeast(1e-9) / desiredSpanMeters.coerceAtLeast(1.0)
    val farthestCorner = max(
        kotlin.math.hypot(w / 2.0, h * anchorFractionY.coerceIn(0.0, 1.0)),
        kotlin.math.hypot(w / 2.0, h * (1.0 - anchorFractionY.coerceIn(0.0, 1.0))),
    )
    val halfSide = min(tileWidthPx, tileHeightPx) * 0.5
    val maxOffset = max(kotlin.math.abs(dxWorldPx), kotlin.math.abs(dyWorldPx))
    val safeDenominator = max(halfSide - maxOffset, 1.0)
    val coverageScale = farthestCorner * 1.03 / safeDenominator
    return max(1e-3, max(spanScale, coverageScale))
}

/** Pure equivalent of the canvas translate(anchor)-rotate(-heading) world-to-screen transform. */
internal fun niuBasemapFollowScreenPoint(
    worldX: Double,
    worldY: Double,
    positionWorldX: Double,
    positionWorldY: Double,
    scaleK: Double,
    headingDeg: Double,
    anchorX: Float,
    anchorY: Float,
): Pair<Float, Float> {
    val dx = (worldX - positionWorldX) * scaleK
    val dy = (worldY - positionWorldY) * scaleK
    val rad = Math.toRadians(-headingDeg)
    val cos = kotlin.math.cos(rad)
    val sin = kotlin.math.sin(rad)
    return Pair(
        (anchorX + dx * cos - dy * sin).toFloat(),
        (anchorY + dx * sin + dy * cos).toFloat(),
    )
}

/** Chooses the largest allowed integer zoom whose request covers the speed-based span target. */
internal fun niuBasemapFollowCamera(
    positionWgs84: NiuGeoPoint,
    speedKmh: Double?,
    widthPx: Int = NIU_BASEMAP_FOLLOW_SIZE,
    heightPx: Int = NIU_BASEMAP_FOLLOW_SIZE,
): NiuBasemapCamera {
    val centerGcj = niuWgs84ToGcj02(positionWgs84)
    val desiredSpan = niuBasemapDesiredSpanMeters(speedKmh)
    var chosen = 17
    for (zoom in 17 downTo 1) {
        val span = niuMercatorMetersPerPixel(centerGcj.latitude, zoom) * heightPx
        if (span >= desiredSpan) {
            chosen = zoom
            break
        }
    }
    return NiuBasemapCamera(centerGcj, chosen, widthPx, heightPx)
}

internal fun niuBasemapCovers(
    tile: NiuBasemapTile,
    positionWgs84: NiuGeoPoint,
    marginFraction: Double = 0.05,
): Boolean {
    val world = niuProjectMercator(niuWgs84ToGcj02(positionWgs84), tile.zoom)
    val center = niuProjectMercator(tile.centerGcj, tile.zoom)
    val margin = marginFraction.coerceIn(0.0, 0.45)
    val dx = kotlin.math.abs(world.x - center.x)
    val dy = kotlin.math.abs(world.y - center.y)
    return dx <= tile.widthPx * (0.5 - margin) && dy <= tile.heightPx * (0.5 - margin)
}

internal fun niuBasemapWorldDistanceToCenterPx(tile: NiuBasemapTile, positionWgs84: NiuGeoPoint): Double {
    val world = niuProjectMercator(niuWgs84ToGcj02(positionWgs84), tile.zoom)
    val center = niuProjectMercator(tile.centerGcj, tile.zoom)
    val dx = world.x - center.x
    val dy = world.y - center.y
    return kotlin.math.sqrt(dx * dx + dy * dy)
}

internal fun niuBasemapTileMatchesOverview(tile: NiuBasemapTile, camera: NiuBasemapCamera): Boolean {
    if (tile.zoom != camera.zoom || tile.widthPx != camera.widthPx || tile.heightPx != camera.heightPx) return false
    val tileCenter = niuProjectMercator(tile.centerGcj, tile.zoom)
    val desired = niuProjectMercator(camera.centerGcj, camera.zoom)
    return kotlin.math.hypot(tileCenter.x - desired.x, tileCenter.y - desired.y) <= 2.0
}

internal fun niuMapProviderName(route: NiuRoute?): String? {
    if (route == null) return null
    return when {
        route.vehicleMode != null -> "高德地图"
        route.label.contains("Apple", ignoreCase = true) || route.attribution.contains("Apple", ignoreCase = true) -> "Apple Map"
        else -> "GPX"
    }
}
