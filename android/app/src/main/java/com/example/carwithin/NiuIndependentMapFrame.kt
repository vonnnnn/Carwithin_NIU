package com.example.carwithin

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.SystemClock
import java.io.ByteArrayOutputStream

internal fun renderIndependentMap(
    context: Context,
    canvas: Canvas,
    contentWidth: Int,
    contentHeight: Int,
    model: InstrumentModel,
) {
    val stats = NiuRideTracker.stats.value
    NiuNavigationStore.onTrackerSample(context, stats, SystemClock.elapsedRealtime())
    val nav = NiuNavigationStore.state.value
    val mapDark = nav.mapAppearanceMode.isNight(niuSystemDark(context))
    NiuNavRenderer.render(
        canvas, contentWidth, contentHeight,
        nav.route,
        stats,
        NiuRideTracker.heading.value,
        NiuRideTracker.status.value,
        nav.vehicleMode,
        nav.navigationActive,
        mapDark,
        routeAlternatives = nav.alternatives,
        weather = nav.weather,
        basemap = nav.basemap,
        etaAverageSpeedKmh = nav.navigationAverageSpeedKmh,
        navigationEtaAnchor = nav.navigationEtaAnchor,
        navigationProgress = nav.navigationProgress,
        infoBoxTransparencyPercent = nav.mapInfoBoxTransparencyPercent,
        mapZoomStep = nav.mapZoomStep,
        showMapSpeed = nav.showMapSpeed,
        useInstrumentDot = model == InstrumentModel.NIU_BLE && nav.useBleWhiteDot,
        weatherDownPx = nav.weatherDownPx[model] ?: NiuMapAppearancePrefs.defaultWeatherDownPx(model),
        weatherLeftPx = nav.weatherLeftPx[model] ?: 0,
    )
}

/** The authorized BLE sender pulls a frame on its worker only when ready for the next image. */
internal class NiuBleMapSource(private val context: Context, private val width: Int, private val height: Int) {
    fun frame(): Pair<Long, ByteArray> {
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        try {
            renderIndependentMap(context, Canvas(bitmap), width, height, InstrumentModel.NIU_BLE)
            // Keep this intermediate lossless. NiuLivePhotos applies the preset JPEG byte budget once.
            val bytes = ByteArrayOutputStream()
            check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, bytes))
            return SystemClock.elapsedRealtimeNanos() to bytes.toByteArray()
        } finally {
            bitmap.recycle()
        }
    }
}
