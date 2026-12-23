package com.example.carwithin

import android.Manifest
import android.content.Context
import android.content.res.Configuration
import android.graphics.Canvas
import android.view.View
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import kotlin.math.abs

internal fun niuHasLocationPermission(context: Context): Boolean =
    context.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == android.content.pm.PackageManager.PERMISSION_GRANTED ||
        context.checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) == android.content.pm.PackageManager.PERMISSION_GRANTED

internal fun niuCopyToClipboard(context: Context, label: String, text: String) {
    runCatching {
        val clipboard = context.getSystemService(android.content.ClipboardManager::class.java) ?: return
        clipboard.setPrimaryClip(android.content.ClipData.newPlainText(label, text))
    }
}

internal fun niuSigningCertificateSha1(context: Context): String? = runCatching {
    val packageManager = context.packageManager
    val signatures: Array<android.content.pm.Signature> = if (android.os.Build.VERSION.SDK_INT >= 28) {
        val info = if (android.os.Build.VERSION.SDK_INT >= 33) {
            packageManager.getPackageInfo(
                context.packageName,
                android.content.pm.PackageManager.PackageInfoFlags.of(
                    android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES.toLong()
                ),
            )
        } else {
            @Suppress("DEPRECATION")
            packageManager.getPackageInfo(context.packageName, android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES)
        }
        val signing = info.signingInfo
        if (signing == null) emptyArray()
        else if (signing.hasMultipleSigners()) signing.apkContentsSigners
        else signing.signingCertificateHistory ?: emptyArray()
    } else {
        @Suppress("DEPRECATION")
        packageManager.getPackageInfo(
            context.packageName,
            android.content.pm.PackageManager.GET_SIGNATURES,
        ).signatures ?: emptyArray()
    }
    val cert = signatures.firstOrNull() ?: return@runCatching null
    val digest = java.security.MessageDigest.getInstance("SHA-1").digest(cert.toByteArray())
    digest.joinToString(":") { String.format(java.util.Locale.ROOT, "%02X", it.toInt() and 0xFF) }
}.getOrNull()

/**
 * Compact live preview sized to the selected output aspect ratio. It renders the exact same
 * renderer used by the independent projection session and never starts capture or transport.
 */
@Composable
internal fun NiuSourcePreview(
    service: ProjectionService,
    state: ProjectionState,
    mode: NiuWifiSourceMode,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    NiuDashPrefs.ensureLoaded(context)
    val stats by NiuRideTracker.stats.collectAsState()
    val gpsStatus by NiuRideTracker.status.collectAsState()
    val heading by NiuRideTracker.heading.collectAsState()
    val nav by NiuNavigationStore.state.collectAsState()
    val dashOptions by NiuDashPrefs.options.collectAsState()
    val dashPhotos by NiuDashPhotos.images.collectAsState()
    val cloudRevision by NiuDashCloud.revision.collectAsState()
    val configuration = LocalConfiguration.current
    val darkTheme = (configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
    val revision by service.displayAreaRevision.collectAsState()
    val settings = remember(state.model, revision) { service.niuIndependentPageSettings(state.model) }
    val area = remember(state.model, revision) {
        if (state.model == InstrumentModel.NIU_BLE) OutputDisplayArea() else service.displayArea(state.model)
    }
    // Preview the usable content only. The encoder adds the instrument's black margins.
    val contentWidth = settings.width - area.left - area.right
    val contentHeight = settings.height - area.top - area.bottom
    val ratio = if (mode == NiuWifiSourceMode.DASHBOARD) {
        niuDashPreviewAspectRatio(contentWidth, contentHeight, settings.aspectCompensation)
    } else {
        contentWidth.toFloat() / contentHeight
    }
    AndroidView(
        modifier = modifier.fillMaxWidth().aspectRatio(ratio).clip(RoundedCornerShape(12.dp)),
        factory = { ctx -> NiuPreviewView(ctx) },
        update = { view ->
            view.mode = mode
            view.stats = stats
            view.heading = heading
            view.gpsStatus = if (!niuHasLocationPermission(context)) {
                "需要位置权限：允许定位后自动预览"
            } else gpsStatus
            view.route = nav.route
            view.routeAlternatives = nav.alternatives
            view.weather = nav.weather
            view.basemap = nav.basemap
            view.vehicleMode = nav.vehicleMode
            view.navigationActive = nav.navigationActive
            view.etaAverageSpeedKmh = nav.navigationAverageSpeedKmh
            view.navigationEtaAnchor = nav.navigationEtaAnchor
            view.navigationProgress = nav.navigationProgress
            view.darkTheme = darkTheme
            view.mapDarkTheme = nav.mapAppearanceMode.isNight(darkTheme)
            view.mapInfoBoxTransparencyPercent = nav.mapInfoBoxTransparencyPercent
            view.mapZoomStep = nav.mapZoomStep
            view.showMapSpeed = nav.showMapSpeed
            view.weatherDownPx = nav.weatherDownPx[state.model] ?: NiuMapAppearancePrefs.defaultWeatherDownPx(state.model)
            view.weatherLeftPx = nav.weatherLeftPx[state.model] ?: 0
            view.dashOptions = dashOptions
            view.dashPhotoRevision = dashPhotos.hashCode()
            view.dashWeather = if (nav.dashboardWeatherConsent) nav.dashboardWeather else null
            view.dashCloudRevision = cloudRevision
            view.compensation = settings.aspectCompensation
            view.frameWidth = contentWidth
            view.frameHeight = contentHeight
            view.invalidate()
        },
    )
}

@Composable
internal fun NiuRouteOptionsRow(nav: NiuNavigationState, modifier: Modifier = Modifier) {
    if (nav.route == null || nav.navigationActive) return
    val routes = if (nav.alternatives.isNotEmpty()) nav.alternatives else listOfNotNull(nav.route)
    if (routes.isEmpty()) return
    val durationValues = routes.map { niuEffectiveDurationSeconds(it) }
    val routeBadges = niuRouteBadges(routes, durationValues)
    val nowMs = System.currentTimeMillis()
    val colors = MaterialTheme.colorScheme
    Row(
        modifier = modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        routes.forEachIndexed { index, option ->
            val selected = index == nav.selectedRouteIndex
            val duration = durationValues[index]
            val estimated = option.vehicleMode != null && (option.durationSeconds ?: 0) <= 0
            val durationText = duration?.let {
                (if (estimated) NiuLoc.tr("约 ") else "") + niuFormatMinutes(it)
            } ?: "--"
            val arrivalText = duration?.let {
                (if (estimated) NiuLoc.tr("约 ") else "") + niuEtaClock(nowMs, it) + NiuLoc.tr(" 到达")
            } ?: "到达时间 --"
            val viaRoad = option.viaRoad?.trim().orEmpty()
            val via = when {
                viaRoad.isNotEmpty() -> if (viaRoad.startsWith("途经")) viaRoad else "途经 $viaRoad"
                else -> option.steps.firstOrNull { it.instruction.isNotBlank() }?.instruction
                    ?: option.steps.takeIf { it.isNotEmpty() }?.let { "共 ${it.size} 段" }
                    ?: option.label
            }
            val badges = routeBadges[index].joinToString(" · ")
            val shape = RoundedCornerShape(14.dp)
            Surface(
                modifier = Modifier.width(190.dp).heightIn(min = 112.dp).clip(shape)
                    .clickable(enabled = !nav.planning) { NiuNavigationStore.selectRouteVariant(index) },
                shape = shape,
                color = if (selected) colors.primary.copy(alpha = 0.12f) else colors.surface,
                border = BorderStroke(
                    if (selected) 2.dp else 1.dp,
                    if (selected) colors.primary else colors.outlineVariant,
                ),
                tonalElevation = 0.dp,
            ) {
                Column(
                    Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 8.dp),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Row(
                        Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            "路线 ${index + 1}",
                            modifier = Modifier.weight(1f),
                            style = MaterialTheme.typography.bodyMedium,
                            fontWeight = FontWeight.SemiBold,
                            color = colors.onSurface,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        if (badges.isNotEmpty()) {
                            Text(
                                badges,
                                style = MaterialTheme.typography.labelSmall,
                                color = colors.primary,
                                maxLines = 1,
                            )
                        }
                    }
                    Text(
                        durationText,
                        style = MaterialTheme.typography.titleLarge,
                        fontWeight = FontWeight.Bold,
                        color = colors.onSurface,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        "${niuFormatDistance(option.totalMeters)} · $arrivalText",
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    RawText(
                        via,
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurface,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    option.restrictionNote?.takeIf { it.isNotBlank() }?.let { note ->
                        RawText(
                            note,
                            style = MaterialTheme.typography.labelSmall,
                            color = colors.error,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        }
    }
}

internal class NiuPreviewView(context: Context) : View(context) {
    var mode: NiuWifiSourceMode = NiuWifiSourceMode.DASHBOARD
    var stats: NiuRideStats = NiuRideStats()
    var heading: Double? = null
    var gpsStatus: String = "尚未开启定位"
    var route: NiuRoute? = null
    var routeAlternatives: List<NiuRoute> = emptyList()
    var weather: NiuWeather? = null
    var basemap: NiuBasemapTile? = null
    var vehicleMode: NiuRideVehicleMode = NiuRideVehicleMode.BICYCLE
    var navigationActive: Boolean = false
    var etaAverageSpeedKmh: Double? = null
    var navigationEtaAnchor: NiuNavigationEtaAnchor? = null
    var navigationProgress: NiuNavigationProgressState = NiuNavigationProgressState()
    var darkTheme: Boolean = true
    var mapDarkTheme: Boolean = true
    var mapInfoBoxTransparencyPercent: Int = NIU_INFO_BOX_TRANSPARENCY_DEFAULT_PERCENT
    var dashOptions: NiuDashOptions = NiuDashOptions()
    var dashWeather: NiuWeather? = null
    var dashCloudRevision: Long = 0L
    var dashPhotoRevision: Int = 0
    var compensation = NiuAspectCompensation.NONE
    var mapZoomStep = 0
    var showMapSpeed = true
    var weatherDownPx = 0
    var weatherLeftPx = 0
    var frameWidth = 800
    var frameHeight = 260

    override fun onDraw(target: Canvas) {
        val saved = target.save()
        target.scale(width.toFloat() / frameWidth, height.toFloat() / frameHeight)
        drawContent(target, frameWidth, frameHeight)
        target.restoreToCount(saved)
    }

    private fun drawContent(target: Canvas, width: Int, height: Int) {
        if (mode == NiuWifiSourceMode.NAVIGATION) {
            NiuNavRenderer.render(
                target, width, height, route, stats, heading, gpsStatus, vehicleMode,
                navigationActive, mapDarkTheme, routeAlternatives = routeAlternatives, weather = weather,
                basemap = basemap, etaAverageSpeedKmh = etaAverageSpeedKmh,
                navigationEtaAnchor = navigationEtaAnchor,
                navigationProgress = navigationProgress,
                infoBoxTransparencyPercent = mapInfoBoxTransparencyPercent,
                weatherDownPx = weatherDownPx,
                weatherLeftPx = weatherLeftPx, mapZoomStep = mapZoomStep,
                showMapSpeed = showMapSpeed,
            )
        } else {
            val values = NiuDashData.read(context.applicationContext, stats, dashOptions)
            NiuDashRenderer.render(
                target, width, height, stats, dashOptions, values, dashWeather, darkTheme,
                compensation = compensation,
            )
        }
    }
}
