package com.example.carwithin

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.SystemClock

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
        hideNavigationGuidanceCards = model == InstrumentModel.NIU_BLE && nav.useBleNiuNavigationPrompt,
        weatherDownPx = nav.weatherDownPx[model] ?: NiuMapAppearancePrefs.defaultWeatherDownPx(model),
        weatherLeftPx = nav.weatherLeftPx[model] ?: 0,
    )
}

internal fun renderIndependentDashboard(
    context: Context, canvas: Canvas, contentWidth: Int, contentHeight: Int,
    now: Long, compensation: NiuAspectCompensation,
) {
    val stats = NiuRideTracker.stats.value
    NiuNavigationStore.onDashboardSample(context.applicationContext, stats, now)
    val nav = NiuNavigationStore.state.value
    val options = NiuDashPrefs.load(context)
    val values = NiuDashData.read(context.applicationContext, stats, options)
    NiuDashRenderer.render(
        canvas, contentWidth, contentHeight, stats, options, values,
        weather = if (nav.dashboardWeatherConsent) nav.dashboardWeather else null,
        systemDark = niuSystemDark(context),
        compensation = compensation,
    )
}

/** The authorized BLE sender pulls a frame on its worker only when ready for the next image. */
internal class NiuBleIndependentSource(
    private val context: Context,
    val mode: NiuWifiSourceMode,
    private val options: NiuPhotoOptions,
) {
    fun frame(): NiuBleFrame? {
        // Screen frames belong exclusively to the consent-bound capture service.
        if (mode != NiuWifiSourceMode.NAVIGATION && mode != NiuWifiSourceMode.DASHBOARD) return null
        val width = options[NiuPhotoField.WIDTH]
        val height = options[NiuPhotoField.HEIGHT]
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        if (mode == NiuWifiSourceMode.DASHBOARD) {
            renderIndependentDashboard(context, Canvas(bitmap), width, height,
                SystemClock.elapsedRealtime(), options.compensation)
        } else {
            renderIndependentMap(context, Canvas(bitmap), width, height, InstrumentModel.NIU_BLE)
        }
        return NiuBleFrame(SystemClock.elapsedRealtimeNanos(), bitmap)
    }
}
