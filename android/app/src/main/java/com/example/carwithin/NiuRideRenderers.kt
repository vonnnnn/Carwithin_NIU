package com.example.carwithin

import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import java.util.Locale
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

private const val TOP_CARD_HEIGHT = 58f

internal data class NiuMapHudLayout(val w: Float, val h: Float, val showSpeed: Boolean = true) {
    // Reserve room for both bottom cards and a clear lane around the vehicle.
    // Scale cards independently of the map and position marker. Target ~35% width
    // for the turn card, with a height cap on short displays.
    val mapScale = minOf(w / 390f, h / 230f, max(0.9f, min(w / 800f, h / 260f)))
    val scale = max(mapScale, min(w / 560f, h / 236f))
    val turnLeft = (if (showSpeed) 12f + TOP_CARD_HEIGHT + 10f else 12f) * scale
    val topCardRight = turnLeft + 198f * scale
    val bottomCardLimit = w * 0.5f - 30f * scale
    fun weatherBelow(width: Float) = w - 12f * scale - width < topCardRight + 8f * scale
    fun weatherLeft(width: Float, shiftPx: Int): Float =
        max(topCardRight + 8f * scale, w - 12f * scale - width - shiftPx.coerceAtLeast(0))
    fun weatherTop(shiftPx: Int): Float {
        val limit = h - (2 * TOP_CARD_HEIGHT + 20f) * scale
        return (12f * scale + shiftPx).coerceIn(0f, max(0f, limit))
    }
    fun bottomEdge(lowerWeather: Boolean) = h - (if (lowerWeather) 30f else 12f) * scale
    fun trackEnd(lowerWeather: Boolean) = if (lowerWeather) bottomEdge(true) - 74f * scale else h - 30f * scale
}

internal object NiuDashboardRenderer {
    internal fun fitText(text: String, paint: Paint, maxWidth: Float): String {
        if (paint.measureText(text) <= maxWidth) return text
        var end = text.length
        while (end > 1 && paint.measureText(text.substring(0, end) + "…") > maxWidth) end--
        return text.substring(0, end) + "…"
    }
}

internal fun niuRouteBadges(routes: List<NiuRoute>, durationValues: List<Int?>): List<List<String>> {
    val minDuration = durationValues.filterNotNull().minOrNull()
    val fastestIndex = if (routes.size > 1 && minDuration != null && durationValues.none { it == null } &&
        durationValues.count { it == minDuration } == 1
    ) durationValues.indexOf(minDuration) else -1
    val minDistance = routes.minOfOrNull { it.totalMeters }
    val shortestIndex = if (routes.size > 1 && minDistance != null &&
        routes.count { abs(it.totalMeters - minDistance) < 0.5 } == 1
    ) routes.indexOfFirst { abs(it.totalMeters - minDistance) < 0.5 } else -1
    return routes.indices.map { index ->
        listOfNotNull(
            NiuLoc.tr("建议").takeIf { index == 0 && routes.size > 1 },
            NiuLoc.tr("最快").takeIf { index == fastestIndex },
            NiuLoc.tr("最短").takeIf { index == shortestIndex },
        )
    }
}

internal class NiuRouteLineStyle(viewportWidth: Float) {
    val scale = (viewportWidth / 800f).coerceIn(0.6f, 2f)
    val width = 7f * scale
    val outerWidth = width + max(2f, 3f * scale)
    val mainWidth = 10f * scale
    val mainOuterWidth = 14f * scale
}

internal data class NiuNavPalette(
    val mapBackground: Int,
    val card: Int,
    val cardBorder: Int,
    val cardShadow: Int,
    val textPrimary: Int,
    val textSecondary: Int,
    val accentTeal: Int,
    val routeCasing: Int,
    val routeCore: Int,
    val riderFill: Int,
    val riderEdge: Int,
    val destination: Int,
    val start: Int,
    val warningBackground: Int,
    val warningText: Int,
    val dangerBackground: Int,
    val dangerText: Int,
    val routeAlternative: Int,
    val routeAlternativeEdge: Int,
)

/** Keep route geometry and basemap colors independent from navigation cards. */
internal fun NiuNavPalette.infoBoxes(night: Boolean, transparency: Int): NiuNavPalette {
    val alpha = niuInfoBoxBackgroundAlpha(transparency)
    val ink = if (night) 0xFFFFFF else 0x091321
    val surface = if (night) 0x091321 else 0xFFFFFF
    return copy(
        card = (alpha shl 24) or surface,
        cardBorder = (minOf(56, alpha) shl 24) or ink,
        cardShadow = 0,
        textPrimary = 0xFF000000.toInt() or ink,
        textSecondary = 0xF0000000.toInt() or ink,
        accentTeal = if (night) 0xFF76FFDE.toInt() else 0xFF004C50.toInt(),
    )
}

internal fun niuNavPalette(dark: Boolean): NiuNavPalette = if (dark) {
    NiuNavPalette(
        mapBackground = 0xFF070B12.toInt(),
        card = 0xFF101012.toInt(),
        cardBorder = 0xFF2A2D34.toInt(),
        cardShadow = 0x66000000,
        textPrimary = 0xFFF8FAFC.toInt(),
        textSecondary = 0xFFA8B3C2.toInt(),
        accentTeal = 0xFF2DD4BF.toInt(),
        routeCasing = 0xFF679FFC.toInt(),
        routeCore = 0xFF54D694.toInt(),
        riderFill = 0xFF387DFA.toInt(),
        riderEdge = 0xFFFFFFFF.toInt(),
        destination = 0xFFEF4444.toInt(),
        start = 0xFF94A3B8.toInt(),
        warningBackground = 0xFF422F0A.toInt(),
        warningText = 0xFFFFD166.toInt(),
        dangerBackground = 0xFF451A1A.toInt(),
        dangerText = 0xFFFF8A8A.toInt(),
        routeAlternative = 0xFFA9CEFF.toInt(),
        routeAlternativeEdge = 0xFF153056.toInt(),
    )
} else {
    NiuNavPalette(
        mapBackground = 0xFFEEF3F8.toInt(),
        card = 0xFFFFFFFF.toInt(),
        cardBorder = 0xFFD8E0EA.toInt(),
        cardShadow = 0x26000000,
        textPrimary = 0xFF101012.toInt(),
        textSecondary = 0xFF5B6470.toInt(),
        accentTeal = 0xFF0D9488.toInt(),
        routeCasing = 0xFF2458CC.toInt(),
        routeCore = 0xFF86D780.toInt(),
        riderFill = 0xFF387DFA.toInt(),
        riderEdge = 0xFFFFFFFF.toInt(),
        destination = 0xFFDC2626.toInt(),
        start = 0xFF64748B.toInt(),
        warningBackground = 0xFFFFF3CD.toInt(),
        warningText = 0xFF7A4B00.toInt(),
        dangerBackground = 0xFFFEE2E2.toInt(),
        dangerText = 0xFFB91C1C.toInt(),
        routeAlternative = 0xFFBDD6FF.toInt(),
        routeAlternativeEdge = 0xFF29477B.toInt(),
    )
}

internal object NiuNavRenderer {
    internal fun modeBadgeText(mode: NiuRideVehicleMode): String =
        NiuLoc.template("模式：{1}", NiuLoc.tr(mode.title))

    internal fun routeTitleText(route: NiuRoute?): String = route?.label ?: NiuLoc.tr("无路线")

    internal fun previewLabel(mode: NiuRideVehicleMode, route: NiuRoute?): String =
        NiuLoc.template("当前模式：{1} · 路线：{2}", NiuLoc.tr(mode.title), route?.label ?: NiuLoc.tr("无路线"))

    internal fun attributionText(route: NiuRoute?, basemapDrawn: Boolean): String {
        if (basemapDrawn) return ""
        if (route == null) return NiuLoc.tr("本地预览 · 需有效定位、自己的高德 Key 与在线同意后显示底图")
        val detail = route.attribution
            .removePrefix("路线示意（无底图） · ")
            .removePrefix(NiuLoc.tr("路线示意（无底图）") + " · ").trim()
        return if (detail.isBlank()) NiuLoc.tr("路线示意（无底图）")
        else NiuLoc.template("路线示意（无底图） · {1}", detail)
    }

    internal fun routeMapSourceText(route: NiuRoute?, basemapReady: Boolean): String = when {
        route == null -> NiuLoc.tr("路线示意（无底图）")
        route.vehicleMode == null -> NiuLoc.template("{1} · GPX 离线路线", NiuLoc.tr(route.mapLabel))
        basemapReady -> NiuLoc.tr("底图 · 高德路线")
        else -> NiuLoc.template("{1} · 高德路线", NiuLoc.tr(route.mapLabel))
    }

    fun render(
        canvas: Canvas,
        width: Int,
        height: Int,
        route: NiuRoute?,
        stats: NiuRideStats,
        headingDeg: Double?,
        status: String,
        vehicleMode: NiuRideVehicleMode? = null,
        navigationActive: Boolean = false,
        darkTheme: Boolean = true,
        nowMs: Long = System.currentTimeMillis(),
        routeAlternatives: List<NiuRoute> = emptyList(),
        weather: NiuWeather? = null,
        basemap: NiuBasemapTile? = null,
        etaAverageSpeedKmh: Double? = null,
        navigationEtaAnchor: NiuNavigationEtaAnchor? = null,
        navigationProgress: NiuNavigationProgressState = NiuNavigationProgressState(),
        infoBoxTransparencyPercent: Int = NIU_INFO_BOX_TRANSPARENCY_DEFAULT_PERCENT,
        weatherLeftPx: Int = 0,
        weatherDownPx: Int = 0,
        mapZoomStep: Int = 0,
        showMapSpeed: Boolean = true,
        useInstrumentDot: Boolean = false,
        hideNavigationGuidanceCards: Boolean = false,
    ) {
        val w = width.coerceAtLeast(1).toFloat()
        val h = height.coerceAtLeast(1).toFloat()
        val hud = NiuMapHudLayout(w, h, showMapSpeed)
        val s = hud.scale
        val palette = niuNavPalette(darkTheme)
        val infoCardAlpha = niuInfoBoxBackgroundAlpha(infoBoxTransparencyPercent)
        val infoPalette = palette.infoBoxes(darkTheme, infoBoxTransparencyPercent)
        val position = stats.mapPosition
        val follow = niuFollowRoute(route, stats.position.takeIf { stats.hasRecentFix })
        val alternatives = if (routeAlternatives.size > 1) routeAlternatives else emptyList()
        val basemapUsable = basemap != null && (
            if (route == null) {
                position != null && basemap.isFollowing &&
                    niuBasemapCovers(basemap, position, NIU_BASEMAP_FOLLOW_MARGIN)
            } else {
                route.vehicleMode != null && basemap.isFollowing == navigationActive &&
                    (!navigationActive || (position != null &&
                        niuBasemapCovers(basemap, position, NIU_BASEMAP_FOLLOW_MARGIN)))
            }
        )

        canvas.drawColor(palette.mapBackground)
        val basemapDrawn = drawMap(
            canvas, w, h, hud.mapScale, route, stats, headingDeg, status, position, follow, navigationActive, palette,
            alternatives, if (basemapUsable) basemap else null, night = darkTheme, zoomStep = mapZoomStep.coerceIn(-2, 2),
            useInstrumentDot = useInstrumentDot,
        )

        if (showMapSpeed) drawSpeedCard(canvas, w, h, s, stats, infoPalette)
        val hideGuidanceCards = hideNavigationGuidanceCards && navigationActive
        if (!hideGuidanceCards) {
            drawNextCard(canvas, hud.turnLeft, s, route, stats, follow, navigationActive, infoPalette)
        }
        val weatherRect = drawWeather(canvas, hud, weather, infoPalette, darkTheme, weatherLeftPx, weatherDownPx)
        val lowerWeather = weatherRect != null && weatherRect.left <= 12f * s
        drawWarning(canvas, w, h, s, route, stats, follow, navigationActive, infoPalette, palette,
            infoCardAlpha, if (lowerWeather) 0f else weatherRect?.bottom ?: 0f)
        val progressFraction = if (navigationActive) {
            val onRoute = follow != null && !follow.offRoute
            navigationProgress.displayedFraction(follow?.progressFraction?.toDouble(), onRoute)
        } else {
            follow?.progressFraction?.toDouble()?.takeIf { it.isFinite() }?.coerceIn(0.0, 1.0) ?: 0.0
        }
        drawProgressTrack(canvas, hud.trackEnd(lowerWeather), s, route, progressFraction)
        val etaReserve = min(w * 0.56f, 200f * s)
        drawAttribution(canvas, w, h, s, route, etaReserve, palette, basemapDrawn, lowerWeather)
        if (!hideGuidanceCards) {
            drawEtaPill(canvas, hud, hud.bottomEdge(lowerWeather), route, follow, navigationActive, infoPalette, nowMs,
                etaAverageSpeedKmh, navigationEtaAnchor)
        }
    }

    private fun drawMap(
        canvas: Canvas,
        w: Float,
        h: Float,
        s: Float,
        route: NiuRoute?,
        stats: NiuRideStats,
        headingDeg: Double?,
        status: String,
        position: NiuGeoPoint?,
        follow: NiuRouteFollow?,
        navigationActive: Boolean,
        palette: NiuNavPalette,
        alternatives: List<NiuRoute>,
        basemap: NiuBasemapTile?,
        night: Boolean,
        zoomStep: Int,
        useInstrumentDot: Boolean,
    ): Boolean {
        val magnification = Math.scalb(1f, zoomStep)
        if (route == null || route.points.size < 2) {
            if (route == null && basemap != null && position != null) {
                drawPreRouteBasemap(canvas, w, h, s, stats, headingDeg, position, palette, basemap, night, useInstrumentDot, magnification)
                return true
            }
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = palette.textSecondary
                textAlign = Paint.Align.CENTER
                textSize = 15f * s
                typeface = Typeface.DEFAULT_BOLD
            }
            val message = when {
                route != null -> route.label
                position != null -> NiuLoc.tr("已定位 · 等待高德底图\n需自己的 Key 与在线同意")
                status.isNotBlank() && !status.startsWith("定位已停止") -> NiuLoc.tr(status)
                else -> NiuLoc.tr("尚未规划路线\n规划后显示路线，或允许定位后查看当前位置")
            }
            val lines = message.split('\n')
            val startY = h * 0.5f - (lines.size - 1) * 11f * s
            lines.forEachIndexed { index, line ->
                canvas.drawText(
                    NiuDashboardRenderer.fitText(line, paint, w * 0.82f),
                    w / 2f,
                    startY + index * 22f * s,
                    paint,
                )
            }
            if (position != null && !useInstrumentDot) drawRider(canvas, w / 2f, h * 0.68f, s, palette)
            return false
        }
        if (basemap != null && route.vehicleMode != null) {
            if (navigationActive && position != null) {
                drawActiveMapWithBasemap(canvas, w, h, s, route, stats, headingDeg, position, follow, palette, basemap, night, useInstrumentDot, magnification)
                return true
            }
            if (!navigationActive) {
                drawOverviewBasemap(canvas, w, h, s, route, position, palette, alternatives, basemap, night, zoomStep)
                return true
            }
        }
        if (navigationActive && position != null) {
            drawActiveMap(canvas, w, h, s, route, stats, headingDeg, position, follow, palette, useInstrumentDot, magnification)
        } else {
            drawOverviewMap(canvas, w, h, s, route, position, palette, alternatives, magnification)
        }
        return false
    }

    private val basemapPaint = Paint(Paint.FILTER_BITMAP_FLAG)

    private fun drawPreRouteBasemap(
        canvas: Canvas,
        w: Float,
        h: Float,
        s: Float,
        stats: NiuRideStats,
        headingDeg: Double?,
        position: NiuGeoPoint,
        palette: NiuNavPalette,
        tile: NiuBasemapTile,
        night: Boolean,
        useInstrumentDot: Boolean,
        magnification: Float,
    ) {
        val heading = niuNavigationHeadingDeg(stats, headingDeg, null) ?: 0.0
        val posGcj = niuWgs84ToGcj02(position)
        val posW = niuProjectMercator(posGcj, tile.zoom)
        val centerW = niuProjectMercator(tile.centerGcj, tile.zoom)
        val centerX = w / 2f
        val centerY = h * 0.68f
        val dxWorld = centerW.x - posW.x
        val dyWorld = centerW.y - posW.y
        val mpp = niuMercatorMetersPerPixel(posGcj.latitude, tile.zoom)
        val k = niuBasemapFollowScale(
            width = w,
            height = h,
            tileWidthPx = tile.widthPx,
            tileHeightPx = tile.heightPx,
            metersPerPixel = mpp,
            desiredSpanMeters = niuBasemapDesiredSpanMeters(stats.speedKmh) / magnification,
            dxWorldPx = dxWorld,
            dyWorldPx = dyWorld,
        )
        canvas.save()
        canvas.translate(centerX, centerY)
        canvas.rotate((-heading).toFloat())
        val imageRect = RectF(
            ((dxWorld - tile.widthPx / 2.0) * k).toFloat(),
            ((dyWorld - tile.heightPx / 2.0) * k).toFloat(),
            ((dxWorld + tile.widthPx / 2.0) * k).toFloat(),
            ((dyWorld + tile.heightPx / 2.0) * k).toFloat(),
        )
        canvas.drawBitmap(tile.image(night), null, imageRect, basemapPaint)
        canvas.restore()
        if (!useInstrumentDot) drawRider(canvas, centerX, centerY, s, palette)
    }

    private fun drawOverviewBasemap(
        canvas: Canvas,
        w: Float,
        h: Float,
        s: Float,
        route: NiuRoute,
        position: NiuGeoPoint?,
        palette: NiuNavPalette,
        alternatives: List<NiuRoute>,
        tile: NiuBasemapTile,
        night: Boolean,
        zoomStep: Int,
    ) {
        val worldCenter = niuProjectMercator(tile.centerGcj, tile.zoom)
        val scale = niuBasemapOverviewScale(w, h, tile.widthPx, tile.heightPx) * Math.scalb(1f, max(0, zoomStep))
        val baseLeft = (w - tile.widthPx * scale) / 2f
        val baseTop = (h - tile.heightPx * scale) / 2f
        val dest = RectF(baseLeft, baseTop, baseLeft + tile.widthPx * scale, baseTop + tile.heightPx * scale)
        canvas.drawBitmap(tile.image(night), null, dest, basemapPaint)
        val worldLeft = worldCenter.x - tile.widthPx / 2.0
        val worldTop = worldCenter.y - tile.heightPx / 2.0
        fun project(p: NiuGeoPoint): Pair<Float, Float> {
            val wp = niuProjectMercator(niuWgs84ToGcj02(p), tile.zoom)
            return Pair(
                (baseLeft + (wp.x - worldLeft) * scale).toFloat(),
                (baseTop + (wp.y - worldTop) * scale).toFloat(),
            )
        }
        drawOverviewRoutes(canvas, w, h, route, alternatives, palette, position, ::project)
        val start = project(route.points.first())
        drawDot(canvas, start.first, start.second, 5f * s, palette.start, palette.riderEdge, 1.5f * s)
        val end = project(route.points.last())
        drawDestination(canvas, end.first, end.second, s, palette)
        if (position != null) {
            val marker = project(position)
            drawRider(canvas, marker.first, marker.second, s, palette)
        }
    }

    private fun drawActiveMapWithBasemap(
        canvas: Canvas,
        w: Float,
        h: Float,
        s: Float,
        route: NiuRoute,
        stats: NiuRideStats,
        headingDeg: Double?,
        position: NiuGeoPoint,
        follow: NiuRouteFollow?,
        palette: NiuNavPalette,
        tile: NiuBasemapTile,
        night: Boolean,
        useInstrumentDot: Boolean,
        magnification: Float,
    ) {
        val heading = niuNavigationHeadingDeg(stats, headingDeg, follow) ?: 0.0
        val posGcj = niuWgs84ToGcj02(position)
        val posW = niuProjectMercator(posGcj, tile.zoom)
        val centerW = niuProjectMercator(tile.centerGcj, tile.zoom)
        val centerX = w / 2f
        val centerY = h * 0.68f
        val dxWorld = centerW.x - posW.x
        val dyWorld = centerW.y - posW.y
        val mpp = niuMercatorMetersPerPixel(posGcj.latitude, tile.zoom)
        val k = niuBasemapFollowScale(
            width = w,
            height = h,
            tileWidthPx = tile.widthPx,
            tileHeightPx = tile.heightPx,
            metersPerPixel = mpp,
            desiredSpanMeters = niuBasemapDesiredSpanMeters(stats.speedKmh) / magnification,
            dxWorldPx = dxWorld,
            dyWorldPx = dyWorld,
        )
        canvas.save()
        canvas.translate(centerX, centerY)
        canvas.rotate((-heading).toFloat())
        val imageRect = RectF(
            ((dxWorld - tile.widthPx / 2.0) * k).toFloat(),
            ((dyWorld - tile.heightPx / 2.0) * k).toFloat(),
            ((dxWorld + tile.widthPx / 2.0) * k).toFloat(),
            ((dyWorld + tile.heightPx / 2.0) * k).toFloat(),
        )
        canvas.drawBitmap(tile.image(night), null, imageRect, basemapPaint)
        fun project(p: NiuGeoPoint): Pair<Float, Float> {
            val wp = niuProjectMercator(niuWgs84ToGcj02(p), tile.zoom)
            return Pair(
                ((wp.x - posW.x) * k).toFloat(),
                ((wp.y - posW.y) * k).toFloat(),
            )
        }
        val projected = route.remainingPolyline(follow).map { project(it) }
        drawRouteGeometry(canvas, w, projected, palette)
        val dest = projected.last()
        drawDestination(canvas, dest.first, dest.second, s, palette)
        canvas.restore()
        if (!useInstrumentDot) drawRider(canvas, centerX, centerY, s, palette)
    }

    private fun drawOverviewMap(
        canvas: Canvas,
        w: Float,
        h: Float,
        s: Float,
        route: NiuRoute,
        position: NiuGeoPoint?,
        palette: NiuNavPalette,
        alternatives: List<NiuRoute>,
        magnification: Float,
    ) {
        val origin = route.points.first()
        val allPoints = ArrayList<NiuGeoPoint>()
        allPoints.addAll(route.points)
        alternatives.forEach { alt -> if (alt !== route) allPoints.addAll(alt.points) }
        val offsets = allPoints.map { niuLocalOffsetMeters(origin, it) }
        var minE = Double.MAX_VALUE
        var maxE = -Double.MAX_VALUE
        var minN = Double.MAX_VALUE
        var maxN = -Double.MAX_VALUE
        for (p in offsets) {
            minE = min(minE, p.east); maxE = max(maxE, p.east)
            minN = min(minN, p.north); maxN = max(maxN, p.north)
        }
        val rect = RectF(w * 0.08f, h * 0.29f, w * 0.92f, h * 0.72f)
        val spanE = max(maxE - minE, 20.0)
        val spanN = max(maxN - minN, 20.0)
        val scale = min(rect.width() / spanE, rect.height() / spanN) * magnification
        val offsetX = rect.left + ((rect.width() - (maxE - minE) * scale) / 2.0).toFloat()
        val offsetY = rect.top + ((rect.height() - (maxN - minN) * scale) / 2.0).toFloat()
        fun project(p: NiuGeoPoint): Pair<Float, Float> {
            val local = niuLocalOffsetMeters(origin, p)
            return Pair(
                (offsetX + ((local.east - minE) * scale)).toFloat(),
                (offsetY + ((maxN - local.north) * scale)).toFloat(),
            )
        }
        drawOverviewRoutes(canvas, w, h, route, alternatives, palette, position, ::project)
        val start = project(route.points.first())
        drawDot(canvas, start.first, start.second, 5f * s, palette.start, palette.riderEdge, 1.5f * s)
        val dest = project(route.points.last())
        drawDestination(canvas, dest.first, dest.second, s, palette)
        if (position != null) {
            val marker = project(position)
            drawRider(canvas, marker.first, marker.second, s, palette)
        }
    }

    private fun drawActiveMap(
        canvas: Canvas,
        w: Float,
        h: Float,
        s: Float,
        route: NiuRoute,
        stats: NiuRideStats,
        headingDeg: Double?,
        position: NiuGeoPoint,
        follow: NiuRouteFollow?,
        palette: NiuNavPalette,
        useInstrumentDot: Boolean,
        magnification: Float,
    ) {
        val heading = niuNavigationHeadingDeg(stats, headingDeg, follow) ?: 0.0
        val rad = Math.toRadians(heading)
        val sin = kotlin.math.sin(rad)
        val cos = kotlin.math.cos(rad)
        val centerX = w / 2f
        val centerY = h * 0.68f
        val pxPerMeter = h * magnification / NIU_NAV_VIEW_METERS
        fun project(p: NiuGeoPoint): Pair<Float, Float> {
            val local = niuLocalOffsetMeters(position, p)
            val forward = local.east * sin + local.north * cos
            val right = local.east * cos - local.north * sin
            return Pair(
                (centerX + right * pxPerMeter).toFloat(),
                (centerY - forward * pxPerMeter).toFloat(),
            )
        }
        val projected = route.remainingPolyline(follow).map { project(it) }
        drawRouteGeometry(canvas, w, projected, palette)
        val dest = projected.last()
        drawDestination(canvas, dest.first, dest.second, s, palette)
        if (!useInstrumentDot) drawRider(canvas, centerX, centerY, s, palette)
    }

    private fun drawRouteGeometry(
        canvas: Canvas, w: Float, points: List<Pair<Float, Float>>, palette: NiuNavPalette,
        primary: Boolean = true,
    ): Path {
        val path = Path()
        points.forEachIndexed { index, pair ->
            if (index == 0) path.moveTo(pair.first, pair.second) else path.lineTo(pair.first, pair.second)
        }
        val line = NiuRouteLineStyle(w)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
            color = if (primary) palette.routeCasing else palette.routeAlternativeEdge
            strokeWidth = if (primary) line.mainOuterWidth else line.outerWidth
        }
        canvas.drawPath(path, paint)
        paint.color = if (primary) palette.routeCore else palette.routeAlternative
        paint.strokeWidth = if (primary) line.mainWidth else line.width
        canvas.drawPath(path, paint)
        if (primary) {
            val s = line.scale
            val arrow = Path().apply {
                moveTo(-3*s, -4*s); lineTo(0f, -4*s); lineTo(4*s, 0f)
                lineTo(0f, 4*s); lineTo(-3*s, 4*s); lineTo(s, 0f); close()
            }
            paint.color = Color.WHITE
            paint.pathEffect = android.graphics.PathDashPathEffect(
                arrow, 54*s, 27*s, android.graphics.PathDashPathEffect.Style.ROTATE)
            canvas.drawPath(path, paint)
        }
        return path
    }

    private fun drawOverviewRoutes(
        canvas: Canvas, w: Float, h: Float, selected: NiuRoute, alternatives: List<NiuRoute>,
        palette: NiuNavPalette, position: NiuGeoPoint?, project: (NiuGeoPoint) -> Pair<Float, Float>,
    ) {
        val routes = alternatives.takeIf { selected in it } ?: listOf(selected)
        val selectedIndex = routes.indexOf(selected)
        val order = routes.indices.sortedBy { it == selectedIndex }
        val paths = order.associateWith { index ->
            drawRouteGeometry(canvas, w, routes[index].points.map(project), palette, index == selectedIndex)
        }
        val times = routes.map { niuEffectiveDurationSeconds(it) }
        val badges = niuRouteBadges(routes, times)
        val hud = NiuMapHudLayout(w, h)
        val s = (w / 800f).coerceIn(0.62f, 2f)
        val dark = Color.red(palette.mapBackground) < 100
        val blocked = mutableListOf(
            RectF(w - 215*hud.scale, h - 75*hud.scale, w, h),
        )
        // Reserve the visible strokes too, especially where two options share a long segment.
        val lines = android.graphics.Region()
        val clip = android.graphics.Region(0, 0, w.toInt(), h.toInt())
        val outline = Paint().apply { style = Paint.Style.STROKE; strokeWidth = 14*s }
        for (path in paths.values) {
            val stroke = Path()
            outline.getFillPath(path, stroke)
            val mask = android.graphics.Region()
            mask.setPath(stroke, clip)
            lines.op(mask, android.graphics.Region.Op.UNION)
        }
        for (point in listOfNotNull(selected.points.first(), selected.points.last(), position)) {
            val (x, y) = project(point)
            blocked.add(RectF(x - 19*s, y - 19*s, x + 19*s, y + 19*s))
        }
        // Place the selected label first. Anchor by path length, not by vertex count.
        for (index in order.reversed()) {
            val time = times[index]?.takeIf { it > 0 } ?: continue
            val estimated = (routes[index].durationSeconds ?: 0) <= 0
            val title = (if (estimated) NiuLoc.tr("约") else "") + ((time.toLong() + 59) / 60) + NiuLoc.tr("分钟")
            val badge = badges[index].take(if (w < 600) 1 else 2).joinToString(" · ")
            val main = index == selectedIndex
            val text = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                textSize = 19*s
                typeface = Typeface.DEFAULT_BOLD
                textAlign = Paint.Align.CENTER
                color = if (main) Color.WHITE else if (dark) palette.routeAlternative else 0xFF2363CF.toInt()
            }
            val detail = Paint(text).apply { textSize = 14*s }
            val width = max(text.measureText(title), detail.measureText(badge)) + (if (w < 600) 14 else 22)*s
            val height = (if (badge.isEmpty()) 32 else 50)*s
            val path = android.graphics.PathMeasure(paths.getValue(index), false)
            val xy = FloatArray(2)
            val bg = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = if (main) 0xFF3478F6.toInt() else if (dark) 0xFF2B323D.toInt() else Color.WHITE
                setShadowLayer(5*s, 0f, 2*s, 0x44000000)
            }
            place@ for (fraction in floatArrayOf(0.5f, 0.32f, 0.68f, 0.2f, 0.8f, 0.42f, 0.58f)) {
                if (!path.getPosTan(path.length * fraction, xy, null)) continue
                val x = xy[0]
                val y = xy[1]
                if (x !in 0f..w || y !in 0f..h) continue
                val dir = if (x < w/2) -1 else 1
                val vertical = if (y < h/2) 1 else -1
                for ((sx, sy) in listOf(dir to 0, -dir to 0, 0 to vertical, 0 to -vertical, dir to 1, -dir to 1)) {
                    val cx = if (sx == 0) x - dir*width*0.35f else x + sx*(width/2 + (14 + sy*21)*s)
                    val cy = if (sx != 0) y else y + sy*(height/2 + 14*s)
                    val box = RectF(cx-width/2, cy-height/2, cx+width/2, cy+height/2)
                    if (box.left < 54*hud.scale || box.right > w-6*s ||
                        box.top < 74*hud.scale || box.bottom > h-42*hud.scale ||
                        blocked.any { RectF.intersects(it, box) }) continue
                    val overlap = android.graphics.Region(box.left.toInt(), box.top.toInt(),
                        box.right.toInt(), box.bottom.toInt())
                    if (overlap.op(lines, android.graphics.Region.Op.INTERSECT)) continue
                    val tail = Path().apply {
                        moveTo(x, y)
                        lineTo(cx-9*s, cy-9*s); lineTo(cx+9*s, cy+9*s); close()
                    }
                    canvas.drawPath(tail, bg)
                    canvas.drawRoundRect(box, 12*s, 12*s, bg)
                    canvas.drawText(title, cx, box.top + 23*s, text)
                    if (badge.isNotEmpty()) canvas.drawText(badge, cx, box.top + 42*s, detail)
                    box.inset(-6*s, -6*s)
                    blocked.add(box)
                    break@place
                }
            }
        }
    }

    private fun drawRider(canvas: Canvas, x: Float, y: Float, s: Float, palette: NiuNavPalette) {
        val r = 16f * s
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        paint.color = 0x33000000
        canvas.drawCircle(x, y + s, r + 2f * s, paint)
        paint.color = Color.WHITE
        canvas.drawCircle(x, y, r, paint)
        paint.color = palette.riderFill
        val inner = r - 1.6f * s
        canvas.drawCircle(x, y, inner, paint)
        paint.color = 0x66D1E1FF
        canvas.drawArc(RectF(x - inner, y - inner, x + inner, y + inner), 56f, 68f, true, paint)
        val arrow = Path().apply {
            moveTo(x, y - r * 0.68f)
            lineTo(x + r * 0.54f, y + r * 0.52f)
            lineTo(x, y + r * 0.30f)
            lineTo(x - r * 0.54f, y + r * 0.52f)
            close()
        }
        paint.color = Color.WHITE
        paint.style = Paint.Style.FILL_AND_STROKE
        paint.strokeJoin = Paint.Join.ROUND
        paint.strokeWidth = 1.6f * s
        canvas.drawPath(arrow, paint)
    }

    private fun drawDestination(canvas: Canvas, x: Float, y: Float, s: Float, palette: NiuNavPalette) {
        val radius = 7f * s
        canvas.drawCircle(x, y, radius + 2.5f * s, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = palette.riderEdge })
        canvas.drawCircle(x, y, radius, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = palette.destination })
    }

    private fun drawDot(canvas: Canvas, x: Float, y: Float, radius: Float, fill: Int, edge: Int, edgeWidth: Float) {
        canvas.drawCircle(x, y, radius + edgeWidth, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = edge })
        canvas.drawCircle(x, y, radius, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = fill })
    }

    private fun drawCard(canvas: Canvas, rect: RectF, radius: Float, s: Float, palette: NiuNavPalette) {
        val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = palette.card }
        canvas.drawRoundRect(rect, radius, radius, fill)
        val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            color = palette.cardBorder
            strokeWidth = max(1f, 1f * s)
        }
        canvas.drawRoundRect(rect, radius, radius, stroke)
    }

    private const val SPEED_CENTER = 12f + TOP_CARD_HEIGHT / 2

    private fun drawSpeedCard(canvas: Canvas, w: Float, h: Float, s: Float, stats: NiuRideStats, palette: NiuNavPalette) {
        val cx = SPEED_CENTER * s
        val cy = SPEED_CENTER * s
        val r = TOP_CARD_HEIGHT * s / 2
        canvas.drawCircle(cx, cy, r, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = palette.card })
        canvas.drawCircle(cx, cy, r, Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            color = palette.cardBorder
            strokeWidth = max(1f, 1f * s)
        })
        val hasSpeed = stats.hasRecentFix && stats.speedKmh != null
        val speed = if (hasSpeed) String.format(Locale.ROOT, "%.0f", stats.speedKmh) else "--"
        val speedPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = palette.textPrimary
            typeface = Typeface.DEFAULT_BOLD
            textAlign = Paint.Align.CENTER
            textSize = 30f * s
        }
        while (speedPaint.measureText(speed) > (TOP_CARD_HEIGHT - 6f) * s && speedPaint.textSize > 11f * s) speedPaint.textSize -= 1f * s
        canvas.drawText(speed, cx, cy + 4f * s, speedPaint)
        val unitPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = palette.textPrimary
            typeface = Typeface.DEFAULT_BOLD
            textAlign = Paint.Align.CENTER
            textSize = 11f * s
        }
        canvas.drawText("km/h", cx, cy + 18f * s, unitPaint)
    }

    private fun drawNextCard(
        canvas: Canvas,
        left: Float,
        s: Float,
        route: NiuRoute?,
        stats: NiuRideStats,
        follow: NiuRouteFollow?,
        navigationActive: Boolean,
        palette: NiuNavPalette,
    ) {
        val top = 12f * s
        val rect = RectF(left, top, left + 198f * s, top + TOP_CARD_HEIGHT * s)
        drawCard(canvas, rect, 14f * s, s, palette)
        val ink = palette.textPrimary
        val arrowInk = palette.accentTeal
        val hasTurns = route?.hasTurnInstructions == true
        val staleActive = navigationActive && route != null && !stats.hasRecentFix
        val offRoute = follow?.offRoute == true
        val maneuver = if (route != null && hasTurns && !staleActive && !offRoute) follow?.nextManeuver else null
        val instruction = when {
            !stats.hasRecentFix && stats.mapPosition != null -> NiuLoc.tr("上次定位 · 等待有效 GPS")
            staleActive -> NiuLoc.tr("定位过期，等待有效 GPS")
            offRoute -> NiuLoc.tr("已偏离路线，请返回路线")
            follow?.nextInstruction != null -> follow.nextInstruction
            route == null -> NiuLoc.tr("尚未规划路线")
            route.vehicleMode == null -> NiuLoc.tr("沿 GPX 路线骑行（无转向提示）")
            !route.hasTurnInstructions -> NiuLoc.tr("沿规划路线骑行（无转向提示）")
            else -> NiuLoc.tr("沿路线骑行")
        }
        val distance = when {
            staleActive || offRoute -> "--"
            follow != null && follow.nextStepRemainingMeters != null && follow.nextInstruction != null ->
                niuTurnDistance(follow.nextStepRemainingMeters)
            follow != null -> niuFormatDistance(follow.remainingMeters)
            route != null && !navigationActive -> niuFormatDistance(route.totalMeters)
            else -> "--"
        }
        val iconCx = left + 25f * s
        val iconCy = top + TOP_CARD_HEIGHT * s / 2
        if (route != null && hasTurns && maneuver != null && !staleActive) {
            drawManeuverArrow(canvas, iconCx, iconCy, s, maneuver, arrowInk)
        } else if (route != null && !staleActive && !offRoute) {
            drawNeutralRouteIcon(canvas, iconCx, iconCy, s, arrowInk)
        }
        val textLeft = left + 46f * s
        val textMax = 198f * s - 46f * s - 10f * s
        val distancePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = ink
            typeface = Typeface.DEFAULT_BOLD
            textSize = 25f * s
        }
        val distanceWidth = distancePaint.measureText(distance)
        if (distanceWidth > textMax) distancePaint.textSize *= textMax / distanceWidth
        canvas.drawText(distance, textLeft, top + 27f * s, distancePaint)
        val instructionPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = ink
            typeface = Typeface.DEFAULT_BOLD
            textSize = 14f * s
        }
        val instructionWidth = instructionPaint.measureText(instruction)
        if (instructionWidth > textMax) instructionPaint.textSize = max(11f * s, instructionPaint.textSize * textMax / instructionWidth)
        canvas.drawText(
            NiuDashboardRenderer.fitText(instruction, instructionPaint, textMax),
            textLeft,
            top + 51f * s,
            instructionPaint,
        )
    }

    private fun drawManeuverArrow(canvas: Canvas, cx: Float, cy: Float, s: Float, maneuver: NiuManeuver, color: Int) {
        val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            this.color = color
            style = Paint.Style.STROKE
            strokeWidth = 3.2f * s
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }
        val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = color }
        val path = Path()
        fun arrowHead(x: Float, y: Float, dx: Float, dy: Float) {
            val len = kotlin.math.sqrt(dx * dx + dy * dy).coerceAtLeast(0.001f)
            val ux = dx / len
            val uy = dy / len
            val back = 6f * s
            val wing = 5f * s
            path.moveTo(x, y)
            path.lineTo(x - ux * back - uy * wing, y - uy * back + ux * wing)
            path.moveTo(x, y)
            path.lineTo(x - ux * back + uy * wing, y - uy * back - ux * wing)
        }
        fun roundabout(entry: Boolean, dx: Float, dy: Float) {
            val radius = 7.5f * s
            val circle = Path().apply { addCircle(cx, cy, radius, Path.Direction.CW) }
            canvas.drawPath(circle, stroke)
            path.reset()
            if (entry) {
                path.moveTo(cx, cy + 18f * s)
                path.lineTo(cx, cy + radius + 1f * s)
                arrowHead(cx, cy + radius, 0f, -1f)
            } else {
                arrowHead(cx + dx * (radius + 2f * s), cy + dy * (radius + 2f * s), dx, dy)
            }
            canvas.drawPath(path, stroke)
        }
        fun diagonalArrow(startX: Float, startY: Float, endX: Float, endY: Float, dx: Float, dy: Float) {
            path.reset()
            path.moveTo(startX, startY)
            path.lineTo(endX, endY)
            arrowHead(endX, endY, dx, dy)
            canvas.drawPath(path, stroke)
        }
        when (maneuver) {
            NiuManeuver.STRAIGHT, NiuManeuver.CONTINUE_STRAIGHT -> {
                path.moveTo(cx, cy + 12f * s); path.lineTo(cx, cy - 12f * s)
                canvas.drawPath(path, stroke)
                arrowHead(cx, cy - 12f * s, 0f, -1f)
                canvas.drawPath(path, stroke)
            }
            NiuManeuver.LEFT -> {
                path.moveTo(cx + 3f * s, cy + 12f * s); path.lineTo(cx + 3f * s, cy - 1f * s)
                path.quadTo(cx + 3f * s, cy - 9f * s, cx - 5f * s, cy - 9f * s)
                path.lineTo(cx - 10f * s, cy - 9f * s)
                canvas.drawPath(path, stroke)
                arrowHead(cx - 10f * s, cy - 9f * s, -1f, 0f)
                canvas.drawPath(path, stroke)
            }
            NiuManeuver.SLIGHT_LEFT -> diagonalArrow(cx + 5f * s, cy + 12f * s, cx - 6f * s, cy - 8f * s, -0.7f, -0.7f)
            NiuManeuver.LEFT_BACK -> diagonalArrow(cx + 6f * s, cy - 11f * s, cx - 6f * s, cy + 6f * s, -0.7f, 0.7f)
            NiuManeuver.RIGHT -> {
                path.moveTo(cx - 3f * s, cy + 12f * s); path.lineTo(cx - 3f * s, cy - 1f * s)
                path.quadTo(cx - 3f * s, cy - 9f * s, cx + 5f * s, cy - 9f * s)
                path.lineTo(cx + 10f * s, cy - 9f * s)
                canvas.drawPath(path, stroke)
                arrowHead(cx + 10f * s, cy - 9f * s, 1f, 0f)
                canvas.drawPath(path, stroke)
            }
            NiuManeuver.SLIGHT_RIGHT -> diagonalArrow(cx - 5f * s, cy + 12f * s, cx + 6f * s, cy - 8f * s, 0.7f, -0.7f)
            NiuManeuver.RIGHT_BACK -> diagonalArrow(cx - 6f * s, cy - 11f * s, cx + 6f * s, cy + 6f * s, 0.7f, 0.7f)
            NiuManeuver.UTURN -> {
                path.moveTo(cx + 5f * s, cy + 12f * s); path.lineTo(cx + 5f * s, cy - 3f * s)
                path.quadTo(cx + 5f * s, cy - 11f * s, cx - 1f * s, cy - 11f * s)
                path.quadTo(cx - 7f * s, cy - 11f * s, cx - 7f * s, cy - 3f * s)
                path.lineTo(cx - 7f * s, cy + 5f * s)
                canvas.drawPath(path, stroke)
                arrowHead(cx - 7f * s, cy + 5f * s, 0f, 1f)
                canvas.drawPath(path, stroke)
            }
            NiuManeuver.RIGHT_UTURN -> {
                path.moveTo(cx - 5f * s, cy + 12f * s); path.lineTo(cx - 5f * s, cy - 3f * s)
                path.quadTo(cx - 5f * s, cy - 11f * s, cx + 1f * s, cy - 11f * s)
                path.quadTo(cx + 7f * s, cy - 11f * s, cx + 7f * s, cy - 3f * s)
                path.lineTo(cx + 7f * s, cy + 5f * s)
                canvas.drawPath(path, stroke)
                arrowHead(cx + 7f * s, cy + 5f * s, 0f, 1f)
                canvas.drawPath(path, stroke)
            }
            NiuManeuver.ENTER_ROUNDABOUT, NiuManeuver.ENTER_ROUNDABOUT_LEFT -> roundabout(true, 0f, -1f)
            NiuManeuver.EXIT_ROUNDABOUT -> roundabout(false, 1f, 0f)
            NiuManeuver.EXIT_ROUNDABOUT_LEFT -> roundabout(false, -1f, 0f)
            NiuManeuver.ROUNDABOUT_LEFT -> roundabout(false, -1f, 0f)
            NiuManeuver.ROUNDABOUT_RIGHT -> roundabout(false, 1f, 0f)
            NiuManeuver.ROUNDABOUT_STRAIGHT -> roundabout(false, 0f, -1f)
            NiuManeuver.ROUNDABOUT_UTURN -> roundabout(false, 0f, 1f)
            NiuManeuver.ARRIVE -> {
                canvas.drawCircle(cx, cy + 4f * s, 5f * s, fill)
                canvas.drawCircle(cx, cy + 4f * s, 1.6f * s, fill)
            }
        }
    }

    private fun drawNeutralRouteIcon(canvas: Canvas, cx: Float, cy: Float, s: Float, color: Int) {
        val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            this.color = color
            style = Paint.Style.STROKE
            strokeWidth = 3f * s
            strokeCap = Paint.Cap.ROUND
        }
        canvas.drawCircle(cx, cy, 5.5f * s, stroke)
        canvas.drawCircle(cx, cy, 2f * s, Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = color })
    }

    private fun drawWarning(
        canvas: Canvas,
        w: Float,
        h: Float,
        s: Float,
        route: NiuRoute?,
        stats: NiuRideStats,
        follow: NiuRouteFollow?,
        navigationActive: Boolean,
        infoPalette: NiuNavPalette,
        warningPalette: NiuNavPalette,
        infoCardAlpha: Int,
        weatherBottomY: Float,
    ) {
        val stale = navigationActive && route != null && !stats.hasRecentFix
        val offRoute = follow?.offRoute == true
        if (!stale && !offRoute) return
        val text = NiuLoc.tr(if (stale) "定位过期 · 等待有效 GPS" else "已偏离路线，请返回路线")
        val bg = if (stale) warningPalette.warningBackground else warningPalette.dangerBackground
        val fg = if (stale) warningPalette.warningText else warningPalette.dangerText
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = fg
            typeface = Typeface.DEFAULT_BOLD
            textSize = 10.5f * s
        }
        val maxTextWidth = min(w * 0.38f, 220f * s)
        val shown = NiuDashboardRenderer.fitText(text, paint, maxTextWidth)
        val width = paint.measureText(shown) + 20f * s
        // The next-turn card already contains the warning on narrow displays.
        if (weatherBottomY == 0f && w - width < 312f * s) return
        val top = if (weatherBottomY > 0f && weatherBottomY < 98f * s) weatherBottomY + 4f * s else 12f * s
        val rect = RectF(w - 12f * s - width, top, w - 12f * s, top + 26f * s)
        drawCard(canvas, rect, 13f * s, s, infoPalette)
        // Keep warning/danger colors while matching the configurable info-box transparency.
        canvas.drawRoundRect(rect, 13f * s, 13f * s, Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = bg
            alpha = infoCardAlpha
        })
        canvas.drawText(shown, rect.left + 10f * s, rect.top + 17f * s, paint)
    }

    private fun drawProgressTrack(
        canvas: Canvas,
        bottomY: Float,
        s: Float,
        route: NiuRoute?,
        progressFraction: Double,
    ) {
        if (route == null) return
        val x = SPEED_CENTER * s
        val topY = (12f + TOP_CARD_HEIGHT + 22f) * s
        if (bottomY <= topY + 4f * s) return
        val progress = progressFraction.takeIf { it.isFinite() }?.coerceIn(0.0, 1.0)?.toFloat() ?: 0f
        val currentY = bottomY - (bottomY - topY) * progress
        // Night mode can still have a light static map. Keep both edges opaque.
        val rail = 0xFF14212C.toInt()
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            strokeWidth = 10f * s
            strokeCap = Paint.Cap.ROUND
        }
        canvas.drawLine(x, topY, x, bottomY, paint)
        paint.color = rail
        paint.strokeWidth = 7f * s
        canvas.drawLine(x, topY, x, bottomY, paint)
        if (currentY < bottomY - 0.5f * s) {
            paint.color = 0xFF40EBC5.toInt()
            paint.strokeWidth = 4f * s
            canvas.drawLine(x, bottomY, x, currentY, paint)
        }

        // Centre the chevron on the route progress, including at both endpoints.
        paint.color = rail
        canvas.drawCircle(x, currentY, 10f * s, paint)
        paint.color = Color.WHITE
        canvas.drawCircle(x, currentY, 8f * s, paint)
        val arrow = Path().apply {
            moveTo(x, currentY - 5.8f * s)
            lineTo(x + 5.5f * s, currentY + 4.5f * s)
            lineTo(x, currentY + 2f * s)
            lineTo(x - 5.5f * s, currentY + 4.5f * s)
            close()
        }
        paint.color = rail
        canvas.drawPath(arrow, paint)
    }

    private fun drawEtaPill(
        canvas: Canvas,
        hud: NiuMapHudLayout,
        bottom: Float,
        route: NiuRoute?,
        follow: NiuRouteFollow?,
        navigationActive: Boolean,
        palette: NiuNavPalette,
        nowMs: Long,
        etaAverageSpeedKmh: Double?,
        navigationEtaAnchor: NiuNavigationEtaAnchor?,
    ) {
        if (route == null) return
        val w = hud.w
        val s = hud.scale
        val anchorDisplay = if (navigationActive) {
            navigationEtaAnchor?.let { niuNavigationEtaDisplay(it, nowMs) }
        } else null
        val overviewDuration = if (!navigationActive) {
            niuEffectiveDurationSeconds(
                route = route,
                navigationActive = false,
                follow = null,
                movingAverageSpeedKmh = null,
            )
        } else null
        val useColumns = navigationActive || overviewDuration != null
        val cardHeight = 58f * s
        val valuePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = palette.textPrimary
            typeface = Typeface.DEFAULT_BOLD
            textSize = 19f * s
            textAlign = Paint.Align.CENTER
        }
        val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = palette.textPrimary
            typeface = Typeface.DEFAULT_BOLD
            textSize = 12f * s
            textAlign = Paint.Align.CENTER
        }
        if (useColumns) {
            val arrival: String
            val minutesText: String
            val km: String
            if (navigationActive) {
                if (anchorDisplay != null) {
                    arrival = anchorDisplay.arrivalClock
                    minutesText = anchorDisplay.minutes.toString()
                    km = anchorDisplay.km
                } else {
                    // No session anchor yet (offline GPX without duration): placeholders only.
                    arrival = "--"
                    minutesText = "--"
                    val meters = follow?.remainingMeters ?: route.totalMeters
                    km = String.format(Locale.ROOT, "%.1f", meters.coerceAtLeast(0.0) / 1000.0)
                }
            } else {
                val seconds = overviewDuration!!.coerceAtLeast(0)
                arrival = niuEtaClock(nowMs, seconds)
                minutesText = ((seconds + 59) / 60).coerceAtLeast(if (seconds > 0) 1 else 0).toString()
                val meters = route.totalMeters
                km = String.format(Locale.ROOT, "%.1f", meters.coerceAtLeast(0.0) / 1000.0)
            }
            val width = min(188f * s, hud.bottomCardLimit)
            val colW = (width - 16f * s) / 3
            val rect = RectF(w - 12f * s - width, bottom - cardHeight, w - 12f * s, bottom)
            drawOpaquePill(canvas, rect, 16f * s, s, palette)
            val arrivalLabel = NiuLoc.tr("预计到达")
            val minutesLabel = NiuLoc.tr("分钟")
            val kmLabel = NiuLoc.tr("公里")
            if (labelPaint.measureText(arrivalLabel) > colW - 2f * s) {
                labelPaint.textSize *= (colW - 2f * s) / labelPaint.measureText(arrivalLabel)
            }
            val valueMetrics = valuePaint.fontMetrics
            val labelMetrics = labelPaint.fontMetrics
            val valueHeight = valueMetrics.descent - valueMetrics.ascent
            val labelHeight = labelMetrics.descent - labelMetrics.ascent
            val gap = 1f * s
            val contentTop = rect.centerY() - (valueHeight + gap + labelHeight) / 2f
            val cols = listOf(Triple(arrival, arrivalLabel, 0), Triple(minutesText, minutesLabel, 1), Triple(km, kmLabel, 2))
            cols.forEach { (value, label, index) ->
                val cx = rect.left + 8f * s + colW * index + colW / 2f
                valuePaint.textSize = 19f * s
                val measured = valuePaint.measureText(value)
                if (measured > colW - 2f * s) valuePaint.textSize *= (colW - 2f * s) / measured
                canvas.drawText(value, cx, contentTop - valueMetrics.ascent, valuePaint)
                canvas.drawText(label, cx, contentTop + valueHeight + gap - labelMetrics.ascent, labelPaint)
            }
        } else {
            val meters = route.totalMeters
            val text = NiuLoc.template("全程 {1}", niuFormatDistance(meters))
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = palette.textPrimary
                typeface = Typeface.DEFAULT_BOLD
                textSize = 11f * s
            }
            val shown = NiuDashboardRenderer.fitText(text, paint, hud.bottomCardLimit - 24f * s)
            val width = paint.measureText(shown) + 24f * s
            val rect = RectF(w - 12f * s - width, bottom - cardHeight, w - 12f * s, bottom)
            drawOpaquePill(canvas, rect, 17f * s, s, palette)
            val baseline = rect.centerY() - (paint.ascent() + paint.descent()) / 2f
            canvas.drawText(shown, rect.left + 12f * s, baseline, paint)
        }
    }

    private fun drawOpaquePill(canvas: Canvas, rect: RectF, radius: Float, s: Float, palette: NiuNavPalette) {
        val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = palette.card; style = Paint.Style.FILL }
        canvas.drawRoundRect(rect, radius, radius, fill)
        val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = palette.cardBorder
            style = Paint.Style.STROKE
            strokeWidth = max(1f, 1f * s)
        }
        canvas.drawRoundRect(rect, radius, radius, stroke)
    }

    private fun drawWeather(
        canvas: Canvas,
        hud: NiuMapHudLayout,
        weather: NiuWeather?,
        palette: NiuNavPalette,
        night: Boolean,
        weatherLeftPx: Int,
        weatherDownPx: Int,
    ): RectF? {
        if (weather == null) return null
        val s = hud.scale
        val temp = weather.temperature.trim()
        val desc = weather.weather.trim()
        val label = when {
            temp.isNotEmpty() -> if (temp.endsWith("°") || temp.endsWith("°C") || temp.endsWith("℃")) temp else "${temp}°C"
            desc.isNotEmpty() -> NiuLoc.tr(desc)
            else -> return null
        }
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = palette.textPrimary
            typeface = Typeface.DEFAULT_BOLD
            textSize = 26f * s
        }
        val lower = hud.weatherBelow(72f * s + paint.measureText(label))
        val textLimit = if (lower) hud.bottomCardLimit - 72f * s else 160f * s
        if (temp.isNotBlank() && paint.measureText(label) > textLimit) {
            paint.textSize *= textLimit / paint.measureText(label)
        }
        val shown = NiuDashboardRenderer.fitText(label, paint, textLimit + 0.1f)
        val width = 72f * s + paint.measureText(shown)
        val left = if (lower) 12f * s else hud.weatherLeft(width, weatherLeftPx)
        val right = left + width
        val height = TOP_CARD_HEIGHT * s
        val top = if (lower) hud.bottomEdge(true) - height else hud.weatherTop(weatherDownPx)
        val rect = RectF(left, top, right, top + height)
        drawOpaquePill(canvas, rect, 28f * s, s, palette)
        val cx = rect.left + 28f * s
        val cy = rect.centerY()
        val iconScale = 0.9f * s
        val checkpoint = canvas.save()
        canvas.translate(cx - 16f * iconScale, cy)
        canvas.scale(iconScale, iconScale)
        drawNiuWeatherIcon(canvas, desc.isNotBlank(), desc, night, !night)
        canvas.restoreToCount(checkpoint)
        val baseline = rect.centerY() - (paint.ascent() + paint.descent()) / 2f
        canvas.drawText(shown, rect.left + 48f * s, baseline, paint)
        return rect
    }

    private fun drawAttribution(
        canvas: Canvas,
        w: Float,
        h: Float,
        s: Float,
        route: NiuRoute?,
        etaReserve: Float,
        palette: NiuNavPalette,
        basemapDrawn: Boolean,
        lowerWeather: Boolean,
    ) {
        val text = attributionText(route, basemapDrawn)
        if (text.isNotBlank()) {
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = palette.textSecondary
                textSize = 8.5f * s
            }
            val left = (if (lowerWeather) 12f else 56f) * s
            val reserve = if (lowerWeather) 0f else etaReserve
            val maxWidth = (w - reserve - 8f * s - left).coerceAtLeast(32f * s)
            val y = h - (if (lowerWeather) 10f else 36f) * s
            val shown = NiuDashboardRenderer.fitText(text, paint, maxWidth)
            canvas.drawText(shown, left, y, paint)
        }
    }
}
