package com.example.carwithin

import android.content.Context
import android.content.SharedPreferences
import android.net.Uri
import android.os.SystemClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.coroutines.launch

internal data class NiuNavigationState(
    val route: NiuRoute? = null,
    val pois: List<NiuPoi> = emptyList(),
    val planning: Boolean = false,
    val planningGpx: Boolean = false,
    val message: String? = null,
    val error: String? = null,
    val vehicleMode: NiuRideVehicleMode = NiuRideVehicleMode.BICYCLE,
    /** Session-memory only; never persisted, backed up or logged. */
    val motorcyclePlate: String = "",
    val motorcyclePlateConsent: Boolean = false,
    val navigationActive: Boolean = false,
    val voiceEnabled: Boolean = false,
    val recentDestinations: List<NiuRecentDestination> = emptyList(),
    val alternatives: List<NiuRoute> = emptyList(),
    val selectedRouteIndex: Int = 0,
    val routeDestination: NiuGeoPoint? = null,
    val autoReplanMeters: Int = NIU_REPLAN_DEFAULT_METERS,
    val autoReplanInFlight: Boolean = false,
    val autoReplanNotice: String? = null,
    val onlineConsent: Boolean = false,
    /** Independent map display mode; auto follows system, day/night override only the map. */
    val mapAppearanceMode: NiuMapAppearanceMode = NiuMapAppearanceMode.AUTO,
    /** Info-box background transparency percentage (0 opaque .. 100 clear); default 34. */
    val mapInfoBoxTransparencyPercent: Int = NIU_INFO_BOX_TRANSPARENCY_DEFAULT_PERCENT,
    /** Separate Open-Meteo weather switch for the independent map; defaults on once restored from prefs. */
    val mapWeatherConsent: Boolean = false,
    val mapZoomStep: Int = 0,
    val showMapSpeed: Boolean = true,
    val useBleWhiteDot: Boolean = true,
    /** Bluetooth dashboard map: send real NIU navigation prompt fields and hide map HUD cards. */
    val useBleNiuNavigationPrompt: Boolean = true,
    val weatherDownPx: Map<InstrumentModel, Int> = emptyMap(),
    val weatherLeftPx: Map<InstrumentModel, Int> = emptyMap(),
    /** Separate Open-Meteo weather switch for the dashboard; defaults on once restored from prefs. */
    val dashboardWeatherConsent: Boolean = false,
    val weather: NiuWeather? = null,
    val weatherStatus: String? = null,
    val dashboardWeather: NiuWeather? = null,
    val dashboardWeatherStatus: String? = null,
    val basemap: NiuBasemapTile? = null,
    val basemapStatus: String? = null,
    /** Persisted enhanced basemap continuity/preload switch; defaults on. */
    val basemapCacheEnabled: Boolean = NIU_BASEMAP_CACHE_DEFAULT_ENABLED,
    /** This navigation's time-weighted moving speed; null until ~10s valid movement. */
    val navigationAverageSpeedKmh: Double? = null,
    /** Session-scoped navigation ETA deadline/distance anchor; reset on start/stop/route replacement. */
    val navigationEtaAnchor: NiuNavigationEtaAnchor? = null,
    /** Display-only progress anchor kept across successful automatic reroutes; never persisted. */
    val navigationProgress: NiuNavigationProgressState = NiuNavigationProgressState(),
    /** Redacted persistence feedback for the AMap key field only. */
    val keyStorageNotice: String? = null,
    val keyStorageFailed: Boolean = false,
)

internal data class NiuRecentDestination(
    val name: String,
    val address: String,
    val latitude: Double,
    val longitude: Double,
) {
    val location: NiuGeoPoint get() = NiuGeoPoint(latitude, longitude)
    val locationKey: String get() = niuLocationKey(latitude, longitude)
    fun toPoi(): NiuPoi = NiuPoi(id = "recent", name = name, address = address, location = location)
}

internal const val NIU_RECENT_DESTINATIONS_COLLAPSED = 3
internal const val NIU_RECENT_DESTINATIONS_LIMIT = 10

internal fun niuLocationKey(latitude: Double, longitude: Double): String =
    "${Math.round(latitude * 1_000_000.0)},${Math.round(longitude * 1_000_000.0)}"

internal fun niuRecentDestinationFromPoi(poi: NiuPoi): NiuRecentDestination? {
    if (!poi.location.isValid) return null
    return NiuRecentDestination(
        name = poi.name.trim().take(120).ifBlank { "未命名地点" },
        address = poi.address.trim().take(200),
        latitude = poi.location.latitude,
        longitude = poi.location.longitude,
    )
}

internal fun niuAddRecentDestination(
    existing: List<NiuRecentDestination>,
    destination: NiuRecentDestination,
    limit: Int = NIU_RECENT_DESTINATIONS_LIMIT,
): List<NiuRecentDestination> {
    if (limit <= 0 || !destination.location.isValid) return existing.take(limit.coerceAtLeast(0))
    val key = destination.locationKey
    return (listOf(destination) + existing.filterNot { it.locationKey == key }).take(limit)
}

internal fun niuDeleteRecentDestination(
    existing: List<NiuRecentDestination>,
    target: NiuRecentDestination,
): List<NiuRecentDestination> = existing.filterNot { it.locationKey == target.locationKey }

internal object NiuRecentDestinationStore {
    private const val PREFS = "niu_ride_recent_destinations"
    private const val KEY_ITEMS = "items"

    fun load(context: Context): List<NiuRecentDestination> {
        val raw = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(KEY_ITEMS, null) ?: return emptyList()
        return runCatching {
            val array = org.json.JSONArray(raw)
            val out = ArrayList<NiuRecentDestination>()
            for (i in 0 until array.length()) {
                val item = array.optJSONObject(i) ?: continue
                val lat = item.optDouble("latitude", Double.NaN)
                val lon = item.optDouble("longitude", Double.NaN)
                val point = NiuGeoPoint(lat, lon)
                if (!point.isValid) continue
                out.add(NiuRecentDestination(
                    name = item.optString("name").trim().take(120).ifBlank { "未命名地点" },
                    address = item.optString("address").trim().take(200),
                    latitude = lat,
                    longitude = lon,
                ))
                if (out.size >= NIU_RECENT_DESTINATIONS_LIMIT) break
            }
            out
        }.getOrDefault(emptyList())
    }

    private fun save(context: Context, items: List<NiuRecentDestination>) {
        val array = org.json.JSONArray()
        items.take(NIU_RECENT_DESTINATIONS_LIMIT).forEach { item ->
            array.put(org.json.JSONObject()
                .put("name", item.name)
                .put("address", item.address)
                .put("latitude", item.latitude)
                .put("longitude", item.longitude))
        }
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putString(KEY_ITEMS, array.toString()).apply()
    }

    fun add(context: Context, current: List<NiuRecentDestination>, poi: NiuPoi): List<NiuRecentDestination> {
        val destination = niuRecentDestinationFromPoi(poi) ?: return current
        val next = niuAddRecentDestination(current, destination)
        save(context, next)
        return next
    }

    fun delete(context: Context, current: List<NiuRecentDestination>, target: NiuRecentDestination): List<NiuRecentDestination> {
        val next = niuDeleteRecentDestination(current, target)
        save(context, next)
        return next
    }

    fun clear(context: Context): List<NiuRecentDestination> {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().remove(KEY_ITEMS).apply()
        return emptyList()
    }
}

internal object NiuVoicePrefs {
    private const val PREFS = "niu_ride_navigation"
    private const val KEY_VOICE = "voice_enabled"
    private const val KEY_REPLAN = "auto_replan_meters"

    fun enabled(context: Context): Boolean =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_VOICE, false)

    fun select(context: Context, enabled: Boolean) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(KEY_VOICE, enabled).apply()
    }

    fun autoReplanMeters(context: Context): Int =
        normalizeNiuAutoReplanMeters(
            context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getInt(KEY_REPLAN, NIU_REPLAN_DEFAULT_METERS)
        )

    fun selectAutoReplan(context: Context, meters: Int) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putInt(KEY_REPLAN, normalizeNiuAutoReplanMeters(meters)).apply()
    }
}

internal const val NIU_INFO_BOX_TRANSPARENCY_DEFAULT_PERCENT = 34
internal fun niuNormalizeInfoBoxTransparencyPercent(percent: Int): Int =
    percent.coerceIn(0, 100)

/** Converts transparency percentage to an opaque background alpha: 1 - percent / 100. */
internal fun niuInfoBoxBackgroundAlpha(percent: Int): Int {
    val transparency = niuNormalizeInfoBoxTransparencyPercent(percent)
    return ((100 - transparency) * 255 + 50) / 100
}

/** Separate persisted independent-map display mode; day/night never changes other modes. */
internal object NiuMapAppearancePrefs {
    const val MAX_WEATHER_LEFT_PX = 240

    fun weatherLeftPx(context: Context, model: InstrumentModel): Int =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getInt("weather_left_" + model.name, 0).coerceIn(0, MAX_WEATHER_LEFT_PX)

    fun saveWeatherLeftPx(context: Context, model: InstrumentModel, px: Int) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putInt("weather_left_" + model.name, px).apply()
    }

    const val MAX_WEATHER_DOWN_PX = 240
    fun defaultWeatherDownPx(model: InstrumentModel) = if (model == InstrumentModel.NIU_OS_FIVE) 96 else 0

    fun weatherDownPx(context: Context, model: InstrumentModel): Int =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getInt("weather_down_" + model.name, defaultWeatherDownPx(model)).coerceIn(-MAX_WEATHER_DOWN_PX, MAX_WEATHER_DOWN_PX)

    fun saveWeatherDownPx(context: Context, model: InstrumentModel, px: Int) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putInt("weather_down_" + model.name, px).apply()
    }

    private const val PREFS = "niu_map_appearance"
    private const val KEY_MODE = "mode"
    private const val KEY_SHOW_SPEED = "show_speed"
    private const val KEY_BASEMAP_CACHE = "basemap_cache_preload"

    private const val KEY_BLE_WHITE_DOT = "ble_white_dot"
    private const val KEY_BLE_NIU_NAV_PROMPT = "ble_niu_nav_prompt"

    fun basemapCacheEnabled(context: Context): Boolean =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_BASEMAP_CACHE, NIU_BASEMAP_CACHE_DEFAULT_ENABLED)

    fun setBasemapCacheEnabled(context: Context, enabled: Boolean) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(KEY_BASEMAP_CACHE, enabled).apply()
    }

    fun useBleWhiteDot(context: Context): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(KEY_BLE_WHITE_DOT, true)

    fun setUseBleWhiteDot(context: Context, enabled: Boolean) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(KEY_BLE_WHITE_DOT, enabled).apply()
    }

    fun useBleNiuNavigationPrompt(context: Context): Boolean =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_BLE_NIU_NAV_PROMPT, true)

    fun setUseBleNiuNavigationPrompt(context: Context, enabled: Boolean) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(KEY_BLE_NIU_NAV_PROMPT, enabled).apply()
    }

    fun showMapSpeed(context: Context): Boolean =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_SHOW_SPEED, true)

    fun setShowMapSpeed(context: Context, enabled: Boolean) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(KEY_SHOW_SPEED, enabled).apply()
    }
    private const val KEY_INFO_BOX_TRANSPARENCY = "info_box_transparency_percent"

    fun mode(context: Context): NiuMapAppearanceMode =
        NiuMapAppearanceMode.fromStored(
            context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getString(KEY_MODE, null),
        )

    fun setMode(context: Context, mode: NiuMapAppearanceMode) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putString(KEY_MODE, niuMapAppearanceStoredValue(mode)).apply()
    }

    fun infoBoxTransparencyPercent(context: Context): Int = niuNormalizeInfoBoxTransparencyPercent(
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getInt(KEY_INFO_BOX_TRANSPARENCY, NIU_INFO_BOX_TRANSPARENCY_DEFAULT_PERCENT),
    )

    fun setInfoBoxTransparencyPercent(context: Context, percent: Int) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putInt(KEY_INFO_BOX_TRANSPARENCY, niuNormalizeInfoBoxTransparencyPercent(percent)).apply()
    }
}

/**
 * Separate Open-Meteo switches for the independent map and dashboard. Each defaults on only
 * when its own key is absent; an explicit saved false sticks. Runtime state stays fail-closed
 * (false) until restoreOpenMeteoWeatherConsent has loaded these values before requesting.
 */
internal object NiuOpenMeteoWeatherPrefs {
    private const val PREFS = "niu_open_meteo_weather_v1"
    private const val KEY_MAP = "map_enabled"
    private const val KEY_DASHBOARD = "dashboard_enabled"

    fun mapEnabled(context: Context): Boolean =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_MAP, true)

    fun setMapEnabled(context: Context, enabled: Boolean) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(KEY_MAP, enabled).apply()
    }

    fun dashboardEnabled(context: Context): Boolean =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_DASHBOARD, true)

    fun setDashboardEnabled(context: Context, enabled: Boolean) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(KEY_DASHBOARD, enabled).apply()
    }
}

internal const val NIU_REPLAN_DEFAULT_METERS = 50
internal const val NIU_REPLAN_MIN_ACCURACY_M = 25f
internal const val NIU_REPLAN_LOW_THRESHOLD_ACCURACY_M = 15f
internal const val NIU_REPLAN_SUSTAIN_MS = 5_000L
internal const val NIU_REPLAN_MAX_FIX_GAP_MS = 4_000L
internal const val NIU_REPLAN_COOLDOWN_MS = 30_000L
internal val NIU_REPLAN_OPTIONS = listOf(0, 15, 30, 50, 100)

internal fun normalizeNiuAutoReplanMeters(raw: Int): Int =
    if (raw in NIU_REPLAN_OPTIONS) raw else NIU_REPLAN_DEFAULT_METERS

internal fun niuReplanAccuracyLimitMeters(optionMeters: Int): Float =
    if (optionMeters in 1..15) NIU_REPLAN_LOW_THRESHOLD_ACCURACY_M else NIU_REPLAN_MIN_ACCURACY_M

internal data class NiuReplanSample(
    val elapsedMs: Long,
    val distanceMeters: Double,
    val accuracyMeters: Float,
    val hasRecentFix: Boolean,
)

internal class NiuAutoReplanTracker {
    var optionMeters: Int = NIU_REPLAN_DEFAULT_METERS
        set(value) {
            val next = normalizeNiuAutoReplanMeters(value)
            if (field != next) {
                field = next
                resetProgress()
            }
        }
    private var offSinceMs: Long? = null
    private var lastSampleMs: Long? = null
    private var cooldownUntilMs: Long = 0L
    private var lastAcceptedMs: Long? = null
    var inFlight: Boolean = false
        private set

    fun resetProgress() {
        offSinceMs = null
        lastSampleMs = null
        lastAcceptedMs = null
    }

    fun cancel() {
        inFlight = false
        cooldownUntilMs = 0L
        resetProgress()
    }

    /** Returns true at most once per sustained off-route episode; caller must finish or fail via complete(). */
    fun onSample(sample: NiuReplanSample): Boolean {
        if (lastAcceptedMs == sample.elapsedMs) return false
        lastAcceptedMs = sample.elapsedMs
        if (optionMeters <= 0 || inFlight) return false
        val accuracyLimit = niuReplanAccuracyLimitMeters(optionMeters)
        val validAccuracy = sample.accuracyMeters.isFinite() && sample.accuracyMeters > 0f &&
            sample.accuracyMeters <= accuracyLimit
        if (!sample.hasRecentFix || !validAccuracy || !sample.distanceMeters.isFinite()) {
            offSinceMs = null
            lastSampleMs = sample.elapsedMs
            return false
        }
        val previous = lastSampleMs
        lastSampleMs = sample.elapsedMs
        if (previous != null && (sample.elapsedMs < previous || sample.elapsedMs - previous > NIU_REPLAN_MAX_FIX_GAP_MS)) {
            offSinceMs = null
            return false
        }
        if (sample.distanceMeters > optionMeters) {
            if (sample.elapsedMs < cooldownUntilMs) {
                offSinceMs = null
                return false
            }
            val start = offSinceMs ?: sample.elapsedMs.also { offSinceMs = it }
            if (sample.elapsedMs - start >= NIU_REPLAN_SUSTAIN_MS) {
                offSinceMs = null
                inFlight = true
                return true
            }
        } else {
            offSinceMs = null
        }
        return false
    }

    fun complete(nowElapsedMs: Long, success: Boolean) {
        inFlight = false
        cooldownUntilMs = nowElapsedMs + NIU_REPLAN_COOLDOWN_MS
        resetProgress()
    }
}

internal fun niuSystemDark(context: Context): Boolean =
    (context.resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK) ==
        android.content.res.Configuration.UI_MODE_NIGHT_YES

internal const val NIU_VOICE_APPROACH_FAR_METERS = 200.0
internal const val NIU_VOICE_APPROACH_NEAR_METERS = 40.0
internal const val NIU_VOICE_ARRIVAL_METERS = 15.0

internal data class NiuVoiceInput(
    val enabled: Boolean,
    val navigationActive: Boolean,
    val permissionGranted: Boolean,
    val hasRecentFix: Boolean,
    val route: NiuRoute?,
    val follow: NiuRouteFollow?,
    val endpointDistanceMeters: Double? = null,
)

internal data class NiuVoiceCue(val key: String, val text: String)

/** Pure speech gate/dedup planner. Never speaks in renderers; callers own the TTS lifecycle. */
internal class NiuVoiceGuide {
    private var routeRef: NiuRoute? = null
    private val spoken = HashSet<String>()
    private var arrivalSpoken = false

    fun reset() {
        routeRef = null
        spoken.clear()
        arrivalSpoken = false
    }

    fun next(input: NiuVoiceInput): NiuVoiceCue? {
        if (!input.enabled || !input.navigationActive || !input.permissionGranted) {
            reset()
            return null
        }
        if (!input.hasRecentFix) return null
        val route = input.route
        if (route == null) {
            reset()
            return null
        }
        if (route !== routeRef) {
            routeRef = route
            spoken.clear()
            arrivalSpoken = false
        }
        val follow = input.follow ?: return null
        if (follow.offRoute) return null
        val endpointDistance = input.endpointDistanceMeters
        if (follow.remainingMeters <= NIU_VOICE_ARRIVAL_METERS &&
            endpointDistance != null && endpointDistance.isFinite() && endpointDistance <= NIU_VOICE_ARRIVAL_METERS
        ) {
            if (!arrivalSpoken && route.points.size >= 2) {
                arrivalSpoken = true
                return NiuVoiceCue("arrival", "您已到达目的地")
            }
            return null
        }
        val instruction = follow.nextInstruction?.trim().orEmpty()
        if (instruction.isEmpty()) return null
        val maneuver = follow.nextManeuver ?: return null
        if (maneuver.isArrival) return null
        val stepIndex = follow.nextStepIndex ?: return null
        val distance = follow.nextStepRemainingMeters ?: return null
        val spokenDistance = niuTurnDistance(distance).replace(" ", "")
        val prefix = "step:$stepIndex"
        return when {
            distance <= NIU_VOICE_APPROACH_NEAR_METERS && spoken.add("$prefix:near") ->
                NiuVoiceCue("$prefix:near", "前方$spokenDistance，$instruction")
            distance <= NIU_VOICE_APPROACH_FAR_METERS && spoken.add("$prefix:far") ->
                NiuVoiceCue("$prefix:far", "前方$spokenDistance，$instruction")
            else -> null
        }
    }
}

internal fun niuNavigationStateAfterModeChange(
    current: NiuNavigationState,
    newMode: NiuRideVehicleMode,
    announce: Boolean = true,
): NiuNavigationState {
    if (current.vehicleMode == newMode) return current
    // Only an active GPX route (vehicleMode == null) survives a mode change as GPX.
    val keepGpx = current.route != null && current.route.vehicleMode == null
    val nextRoute = if (keepGpx) current.route else null
    val message = when {
        current.planningGpx -> current.message
        !announce -> current.message
        keepGpx -> "已切换为${newMode.title}路线模式；GPX 离线路线保持不变"
        else -> "已切换为${newMode.title}路线模式；已清除旧在线路线，请重新规划"
    }
    return current.copy(
        route = nextRoute,
        pois = emptyList(),
        planning = current.planningGpx,
        planningGpx = current.planningGpx,
        message = message,
        error = null,
        vehicleMode = newMode,
        motorcyclePlate = "",
        motorcyclePlateConsent = false,
        navigationActive = false,
        alternatives = if (nextRoute == null) emptyList() else listOf(nextRoute),
        selectedRouteIndex = 0,
        routeDestination = if (nextRoute == null) null else current.routeDestination,
        autoReplanInFlight = false,
        autoReplanNotice = null,
        weather = null,
        weatherStatus = null,
        dashboardWeather = null,
        dashboardWeatherStatus = null,
        basemap = null,
        basemapStatus = null,
        navigationAverageSpeedKmh = null,
        navigationEtaAnchor = null,
        navigationProgress = NiuNavigationProgressState(),
    )
}

internal fun niuNavigationStateAfterStopNavigation(current: NiuNavigationState): NiuNavigationState =
    if (!current.navigationActive) current
    else current.copy(
        navigationActive = false,
        autoReplanInFlight = false,
        autoReplanNotice = null,
        message = "已结束导航：返回路线总览并保留路线",
        navigationAverageSpeedKmh = null,
        navigationEtaAnchor = null,
        navigationProgress = NiuNavigationProgressState(),
    )

/** Background UI lifecycle must not cancel active or pending independent projection state. */
internal fun niuIndependentProjectionOwnsNavigation(running: Boolean, pending: Boolean): Boolean =
    running || pending

internal fun niuNavigationStateAfterCancel(current: NiuNavigationState): NiuNavigationState =
    if (!current.planning) current
    else current.copy(
        planning = false,
        planningGpx = false,
        pois = emptyList(),
        message = "已取消待处理请求",
        error = null,
    )

internal class NiuNavigationGeneration {
    private var generation = 0L
    @Synchronized fun next(): Long = ++generation
    @Synchronized fun isCurrent(token: Long): Boolean = token == generation
    @Synchronized fun cancel(): Long { generation++; return generation }
}

// Device-local opt-in, separate from encrypted keys, weather and license plate consent.
internal fun niuAmapConsentPrefs(context: Context): SharedPreferences =
    context.applicationContext.getSharedPreferences("niu_amap_consent", Context.MODE_PRIVATE)

/** In-memory route store shared by the navigation controls and the independent sender. */
internal object NiuNavigationStore {
    private const val ONLINE_CONSENT = "online_consent_v1"
    private const val LEGACY_PREFS = "niu_navigation"
    private const val LEGACY_KEY = "amap_key"
    private val requests = NiuNavigationGeneration()
    private val _state = MutableStateFlow(NiuNavigationState())
    val state: StateFlow<NiuNavigationState> = _state.asStateFlow()
    @Volatile private var sessionKey: String = ""
    private val keyLock = Any()
    @Volatile private var onlinePending: Boolean = false
    private val replanScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var replanGeneration = 0L
    private val weatherLock = Any()
    private class WeatherSlot {
        var generation = 0L
        var fetchedAtMs = 0L
        var fetchedLatitude = Double.NaN
        var fetchedLongitude = Double.NaN
        var inFlight = false
        var failures = 0
        var nextAttemptMs = 0L
        var report: NiuWeather? = null
        var status: String? = null
        var job: Job? = null
    }
    private val mapWeatherSlot = WeatherSlot()
    private val dashboardWeatherSlot = WeatherSlot()
    @Volatile private var mapProjectionWeatherActive = false
    @Volatile private var dashboardPreviewWeatherActive = false
    @Volatile private var dashboardProjectionWeatherActive = false
    private val keyEditGeneration = java.util.concurrent.atomic.AtomicLong(0L)
    private val basemapLock = Any()
    private var basemapGeneration = 0L
    /** Physical single-request guard; cleared only by the request's own finally block. */
    @Volatile private var basemapInFlight = false
    private var lastBasemapRequestAtMs = 0L
    private var basemapStandardUntilMs = 0L
    private var basemapErrorBackoffUntilMs = 0L
    private var basemapFailures = 0
    private var basemapLastRequestHeadingDeg: Double? = null
    private var basemapLastRequestReason: String = ""
    @Volatile private var basemapLastDiagnostic: String = ""
    private var basemapRetryJob: Job? = null
    private var overviewCameraCache: NiuBasemapCamera? = null
    private var overviewCameraKey: Any? = null
    @Volatile private var navigationUiVisible = false
    private val replanTracker = NiuAutoReplanTracker()
    private val etaTracker = NiuRideMovingSpeedTracker()
    /** Identity of the last accepted fix that derived the ETA anchor; repeated observations skip. */
    private val etaAnchorLock = Any()
    private var lastEtaFixTrackedCount: Int = -1
    /** Identity of the last accepted fix sampled for display progress; repeated observations skip. */
    private var lastProgressFixTrackedCount: Int = -1

    private fun resetEtaTracking() {
        synchronized(etaAnchorLock) {
            etaTracker.reset()
            lastEtaFixTrackedCount = -1
            lastProgressFixTrackedCount = -1
        }
    }

    private fun markCurrentEtaFixObserved() {
        synchronized(etaAnchorLock) {
            lastEtaFixTrackedCount = NiuRideTracker.stats.value.pointsTracked
        }
    }

    fun setNavigationUiVisible(visible: Boolean) {
        navigationUiVisible = visible
        if (!visible && !mapProjectionWeatherActive) releaseMapWeatherIfUnused()
    }

    /** Invalidates in-flight basemap work and delayed retries without discarding the shown tile. */
    fun cancelBasemapRequests() {
        synchronized(basemapLock) {
            basemapGeneration++
            basemapRetryJob?.cancel()
            basemapRetryJob = null
            basemapLastRequestHeadingDeg = null
        }
    }

    /** Location permission was revoked: drop the shown tile and invalidate any late result. */
    fun onLocationAccessLost() {
        synchronized(basemapLock) {
            basemapGeneration++
            basemapErrorBackoffUntilMs = 0L
            basemapFailures = 0
            basemapLastRequestHeadingDeg = null
            basemapRetryJob?.cancel()
            basemapRetryJob = null
            overviewCameraCache = null
            overviewCameraKey = null
            val current = _state.value
            if (current.basemap != null || current.basemapStatus != null) {
                _state.update { it.copy(basemap = null, basemapStatus = null) }
                recordBasemapDiagnostic("已清理（定位权限不可用）")
            }
        }
    }

    private fun recordBasemapDiagnostic(state: String) {
        if (basemapLastDiagnostic == state) return
        basemapLastDiagnostic = state
        NiuDiagnosticArchive.record("独立地图底图：$state")
    }

    private fun basemapConsumerActive(): Boolean = navigationUiVisible || mapProjectionWeatherActive

    /** Called from the independent projection worker when it stops; keep requesting only if a screen is visible. */
    fun onIndependentProjectionStopped() {
        if (!navigationUiVisible) cancelBasemapRequests()
        mapProjectionWeatherActive = false
        dashboardProjectionWeatherActive = false
        releaseMapWeatherIfUnused()
        releaseDashboardWeatherIfUnused()
    }

    private fun cancelBasemap(clear: Boolean) {
        synchronized(basemapLock) {
            basemapGeneration++
            // A blocking HTTP call cannot be aborted; keep the single-request guard until its
            // finally block, and reject its result via the generation token.
            basemapErrorBackoffUntilMs = 0L
            basemapFailures = 0
            basemapLastRequestHeadingDeg = null
            basemapLastRequestReason = ""
            basemapRetryJob?.cancel()
            basemapRetryJob = null
            overviewCameraCache = null
            overviewCameraKey = null
            if (clear) {
                val had = _state.value.basemap != null || _state.value.basemapStatus != null
                _state.update { it.copy(basemap = null, basemapStatus = null) }
                if (had) recordBasemapDiagnostic("已清理（条件或路线变化）")
            }
        }
    }

    private fun cancelAutoReplan() {
        replanGeneration++
        replanTracker.cancel()
        _state.update { it.copy(autoReplanInFlight = false, autoReplanNotice = null) }
    }

    private fun cancelSlotLocked(slot: WeatherSlot, clear: Boolean) {
        slot.generation++
        slot.job?.cancel()
        slot.job = null
        slot.inFlight = false
        slot.nextAttemptMs = 0L
        if (clear) {
            slot.report = null
            slot.fetchedAtMs = 0L
            slot.fetchedLatitude = Double.NaN
            slot.fetchedLongitude = Double.NaN
            slot.failures = 0
            slot.status = null
        }
    }

    private fun cancelMapWeather(clear: Boolean) {
        synchronized(weatherLock) { cancelSlotLocked(mapWeatherSlot, clear) }
        if (clear) _state.update { it.copy(weather = null, weatherStatus = null) }
    }

    private fun cancelDashboardWeather(clear: Boolean) {
        synchronized(weatherLock) { cancelSlotLocked(dashboardWeatherSlot, clear) }
        if (clear) _state.update { it.copy(dashboardWeather = null, dashboardWeatherStatus = null) }
    }

    /** Memory copy only; persistence is explicit through the user-edit helpers below. */
    fun sessionKey(): String = sessionKey

    fun rememberSessionKey(key: String) {
        val normalized = niuNormalizeAmapKey(key)
        synchronized(keyLock) { sessionKey = normalized }
    }

    private fun setKeyStorageNotice(notice: String, failed: Boolean) {
        _state.update { it.copy(keyStorageNotice = notice, keyStorageFailed = failed) }
    }

    /** User input/paste/clear: memory updates immediately; encrypted persistence is async latest-wins. */
    fun updateSessionKeyInput(context: Context, raw: String) {
        val normalized = niuNormalizeAmapKey(raw)
        val generation = synchronized(keyLock) {
            val next = keyEditGeneration.incrementAndGet()
            sessionKey = normalized
            next
        }
        if (normalized.isEmpty()) {
            // Clearing the field must stop current online work immediately.
            cancelOnlineRequestsForInputChange()
            NiuAmapKeyStore.deleteAsync(context) { ok ->
                if (keyEditGeneration.get() != generation) return@deleteAsync
                setKeyStorageNotice(
                    if (ok) "已清空输入框并永久删除本机 Key。"
                    else "删除本机 Key 失败，请重试。",
                    failed = !ok,
                )
            }
        } else {
            NiuAmapKeyStore.saveAsync(context, normalized) { ok ->
                if (keyEditGeneration.get() != generation) return@saveAsync
                setKeyStorageNotice(
                    if (ok) "Key 已加密保存到本机，重启后自动恢复；勾选在线同意后才会联网。"
                    else "Key 加密保存失败：本次仅在内存中使用，请检查系统后重试。",
                    failed = !ok,
                )
            }
            if (_state.value.onlineConsent) refreshBasemap(context)
        }
    }

    /** Loads encrypted key off the main thread; never enables online consent automatically. */
    fun restoreSavedSessionKey(context: Context): String {
        val generation = keyEditGeneration.get()
        val result = NiuAmapKeyStore.load(context)
        // Serialize the apply with edits/deletes: a delete/return must never be overwritten by restore.
        synchronized(keyLock) {
            if (keyEditGeneration.get() != generation) return sessionKey
            return when (result) {
                NiuAmapKeyLoadResult.Missing -> sessionKey
                is NiuAmapKeyLoadResult.Restored -> {
                    if (sessionKey.isBlank()) sessionKey = result.key
                    val current = sessionKey
                    if (current.isNotEmpty()) {
                        setKeyStorageNotice(
                            "已从本机恢复 Key；勾选在线同意后才会联网。",
                            failed = false,
                        )
                        if (_state.value.onlineConsent) refreshBasemap(context)
                    }
                    current
                }
                NiuAmapKeyLoadResult.Failed -> {
                    setKeyStorageNotice("本机保存的 Key 读取失败，请重新输入。", failed = true)
                    sessionKey
                }
            }
        }
    }

    /** Session-only forget: service/process cleanup must not delete the persisted key. */
    fun forgetSessionKey() {
        synchronized(keyLock) { sessionKey = "" }
        cancelAutoReplan()
        cancelMapWeather(clear = true)
        cancelDashboardWeather(clear = true)
        cancelBasemap(clear = true)
        val wasOnline = cancelOnlineForPrivacyChange()
        val motorRoute = _state.value.route?.vehicleMode == NiuRideVehicleMode.MOTORCYCLE
        if (motorRoute) resetEtaTracking()
        _state.update { state ->
            val hadPlate = state.motorcyclePlate.isNotEmpty() || state.motorcyclePlateConsent
            if (wasOnline || motorRoute || hadPlate) {
                state.copy(
                    route = if (motorRoute) null else state.route,
                    planning = if (wasOnline) false else state.planning,
                    navigationActive = if (motorRoute) false else state.navigationActive,
                    alternatives = if (motorRoute) emptyList() else state.alternatives,
                    routeDestination = if (motorRoute) null else state.routeDestination,
                    error = null,
                    message = if (wasOnline || motorRoute) "已清除 Key 与待处理请求；请重新规划路线" else state.message,
                    motorcyclePlate = "",
                    motorcyclePlateConsent = false,
                    navigationAverageSpeedKmh = if (motorRoute) null else state.navigationAverageSpeedKmh,
                    navigationEtaAnchor = if (motorRoute) null else state.navigationEtaAnchor,
                    navigationProgress = if (motorRoute) NiuNavigationProgressState() else state.navigationProgress,
                )
            } else state
        }
    }

    /** Explicit user clear: session cleanup plus permanent deletion of the saved ciphertext. */
    fun forgetSessionKey(context: Context) {
        val generation: Long
        synchronized(keyLock) {
            generation = keyEditGeneration.incrementAndGet()
            sessionKey = ""
        }
        forgetSessionKey()
        NiuAmapKeyStore.deleteAsync(context) { ok ->
            if (keyEditGeneration.get() != generation) return@deleteAsync
            setKeyStorageNotice(
                if (ok) "已永久删除本机 Key；重启后不会恢复。" else "删除本机 Key 失败，请重试。",
                failed = !ok,
            )
        }
    }

    /** Removes a key persisted by an earlier build so it is not backed up or reused. */
    fun purgeLegacyStoredKey(context: Context) {
        runCatching {
            val prefs = context.applicationContext.getSharedPreferences(LEGACY_PREFS, Context.MODE_PRIVATE)
            if (prefs.contains(LEGACY_KEY)) prefs.edit().remove(LEGACY_KEY).apply()
        }
        restoreVehicleMode(NiuRideModePrefs.selected(context))
    }

    private fun cancelOnlineForPrivacyChange(): Boolean {
        val wasOnline = onlinePending
        if (wasOnline) {
            requests.cancel()
            onlinePending = false
        }
        return wasOnline
    }

    /** Cancel any in-flight request and make its late result stale. */
    fun cancelPending() {
        onlinePending = false
        requests.cancel()
        _state.update { niuNavigationStateAfterCancel(it) }
    }

    /** Key edits or consent revocation cancel online work and discard stale search results. */
    fun cancelOnlineRequestsForInputChange() {
        cancelAutoReplan()
        cancelBasemap(clear = true)
        val wasOnline = cancelOnlineForPrivacyChange()
        _state.update { state ->
            when {
                state.planningGpx -> state.copy(pois = emptyList())
                wasOnline || state.onlineConsent -> state.copy(
                    planning = false,
                    pois = emptyList(),
                    message = null,
                    error = null,
                )
                state.pois.isNotEmpty() -> state.copy(pois = emptyList())
                else -> state
            }
        }
    }

    fun restoreVehicleMode(mode: NiuRideVehicleMode) {
        if (_state.value.vehicleMode != mode) switchVehicleMode(mode, announce = false)
    }

    fun selectVehicleMode(mode: NiuRideVehicleMode) {
        if (_state.value.vehicleMode != mode) switchVehicleMode(mode, announce = true)
    }

    private fun switchVehicleMode(mode: NiuRideVehicleMode, announce: Boolean) {
        // Cancel only pending online work; an in-flight offline GPX load is allowed to finish.
        cancelAutoReplan()
        cancelMapWeather(clear = true)
        cancelDashboardWeather(clear = true)
        cancelBasemap(clear = true)
        cancelOnlineForPrivacyChange()
        resetEtaTracking()
        _state.update { niuNavigationStateAfterModeChange(it, mode, announce) }
    }

    // Local autofill must not cancel an active route or grant permission to send the plate.
    fun restoreMotorcyclePlate(raw: String) {
        val value = raw.trim().take(32)
        if (value.isEmpty()) return
        _state.update { current ->
            if (current.vehicleMode == NiuRideVehicleMode.MOTORCYCLE && current.motorcyclePlate.isBlank()) {
                current.copy(motorcyclePlate = value, motorcyclePlateConsent = false)
            } else current
        }
    }

    fun updateMotorcyclePlate(raw: String) {
        if (_state.value.vehicleMode != NiuRideVehicleMode.MOTORCYCLE) {
            if (_state.value.motorcyclePlate.isNotEmpty() || _state.value.motorcyclePlateConsent) {
                _state.update { it.copy(motorcyclePlate = "", motorcyclePlateConsent = false) }
            }
            return
        }
        val next = raw.trim().take(32)
        if (_state.value.motorcyclePlate == next) return
        invalidateForPlateChange()
        // Editing or erasing a plate always clears the previous opt-in.
        _state.update { it.copy(motorcyclePlate = next, motorcyclePlateConsent = false) }
    }

    fun setMotorcyclePlateConsent(enabled: Boolean) {
        if (_state.value.vehicleMode != NiuRideVehicleMode.MOTORCYCLE) return
        if (_state.value.motorcyclePlateConsent == enabled) return
        invalidateForPlateChange()
        _state.update { it.copy(motorcyclePlateConsent = enabled) }
    }

    fun clearMotorcyclePlate() {
        val current = _state.value
        if (current.motorcyclePlate.isEmpty() && !current.motorcyclePlateConsent) return
        invalidateForPlateChange()
        _state.update { it.copy(motorcyclePlate = "", motorcyclePlateConsent = false) }
    }

    private fun invalidateForPlateChange() {
        cancelAutoReplan()
        cancelBasemap(clear = true)
        val wasOnline = cancelOnlineForPrivacyChange()
        _state.update { state ->
            val motorRoute = state.route?.vehicleMode == NiuRideVehicleMode.MOTORCYCLE
            if (wasOnline || motorRoute) {
                state.copy(
                    route = if (motorRoute) null else state.route,
                    planning = if (wasOnline) false else state.planning,
                    planningGpx = if (wasOnline) false else state.planningGpx,
                    navigationActive = if (motorRoute) false else state.navigationActive,
                    alternatives = if (motorRoute) emptyList() else state.alternatives,
                    routeDestination = if (motorRoute) null else state.routeDestination,
                    error = null,
                    message = "号牌信息已更改，已取消待处理请求并清除旧摩托车路线；请重新规划",
                    navigationEtaAnchor = if (motorRoute) null else state.navigationEtaAnchor,
                    navigationProgress = if (motorRoute) NiuNavigationProgressState() else state.navigationProgress,
                )
            } else state
        }
    }

    suspend fun search(context: Context, key: String, keywords: String, city: String?) {
        val app = context.applicationContext
        val consent = _state.value.onlineConsent
        if (!consent) {
            _state.update { it.copy(error = "请先勾选同意向高德发送搜索词与位置") }
            return
        }
        if (key.isBlank()) {
            _state.update { it.copy(error = "请先填写自己申请的高德 Web 服务 Key") }
            return
        }
        if (keywords.isBlank()) {
            _state.update { it.copy(error = "请输入目的地关键词") }
            return
        }
        if (_state.value.planning) return
        rememberSessionKey(key)
        val token = requests.next()
        onlinePending = true
        _state.update { it.copy(planning = true, planningGpx = false, pois = emptyList(), error = null, message = "正在搜索目的地…") }
        try {
            val result = withContext(Dispatchers.IO) { NiuAmap.search(app, key, keywords, city, consent) }
            if (!requests.isCurrent(token)) return
            onlinePending = false
            _state.update {
                it.copy(
                    planning = false,
                    planningGpx = false,
                    pois = result,
                    message = if (result.isEmpty()) "未找到匹配地点" else "请选择目的地，将用当前有效 GPS 位置规划${it.vehicleMode.title}路线",
                )
            }
        } catch (cancelled: CancellationException) {
            if (requests.isCurrent(token)) {
                onlinePending = false
                _state.update { it.copy(planning = false, planningGpx = false, pois = emptyList(), message = null) }
            }
            throw cancelled
        } catch (failure: Exception) {
            if (!requests.isCurrent(token)) return
            onlinePending = false
            _state.update {
                it.copy(
                    planning = false,
                    planningGpx = false,
                    pois = emptyList(),
                    message = null,
                    error = failure.message?.takeIf { m -> m.isNotBlank() } ?: "搜索失败",
                )
            }
        }
    }

    suspend fun planTo(context: Context, key: String, poi: NiuPoi) {
        val app = context.applicationContext
        val consent = _state.value.onlineConsent
        if (!consent) {
            _state.update { it.copy(error = "请先勾选同意向高德发送当前位置与目的地") }
            return
        }
        if (key.isBlank()) {
            _state.update { it.copy(error = "请先填写自己申请的高德 Web 服务 Key") }
            return
        }
        val stats = NiuRideTracker.stats.value
        val origin = stats.takeIf { it.hasRecentFix }?.position
        if (origin == null) {
            _state.update { it.copy(error = "尚无可用的最近 GPS 定位（5 秒内、精度 ≤ 50 m），请先开启定位预览并等待定位有效") }
            return
        }
        val snapshot = _state.value
        if (snapshot.planning) return
        val mode = snapshot.vehicleMode
        val plate = snapshot.motorcyclePlate
        val plateConsent = snapshot.motorcyclePlateConsent
        rememberSessionKey(key)
        cancelAutoReplan()
        cancelMapWeather(clear = true)
        cancelBasemap(clear = true)
        resetEtaTracking()
        val token = requests.next()
        onlinePending = true
        // Clear any old route immediately so stale guidance is never shown under the new request.
        _state.update {
            it.copy(
                route = null,
                alternatives = emptyList(),
                selectedRouteIndex = 0,
                routeDestination = null,
                planning = true,
                planningGpx = false,
                navigationActive = false,
                error = null,
                message = "正在规划${mode.title}路线…",
                navigationAverageSpeedKmh = null,
                navigationEtaAnchor = null,
                navigationProgress = NiuNavigationProgressState(),
            )
        }
        try {
            val routes = withContext(Dispatchers.IO) {
                NiuAmap.planRouteAlternatives(app, key, mode, origin, poi.location, consent, plate, plateConsent)
            }
            if (!routes.isNotEmpty()) throw NiuAmapException("高德路线规划失败：未找到可用路线")
            if (!requests.isCurrent(token)) return
            onlinePending = false
            val route = routes.first()
            val updatedRecents = NiuRecentDestinationStore.add(app, _state.value.recentDestinations, poi)
            _state.update {
                val success = buildString {
                    append("已规划到「${poi.name}」的${mode.title}路线")
                    if (routes.size > 1) append("（共 ${routes.size} 条可选）")
                    append("；断网后仍可沿已规划路线导航")
                    route.restrictionNote?.takeIf { note -> note.isNotBlank() }?.let { note -> append("。").append(note) }
                }
                it.copy(
                    route = route,
                    alternatives = routes,
                    selectedRouteIndex = 0,
                    routeDestination = poi.location,
                    planning = false,
                    planningGpx = false,
                    navigationActive = false,
                    recentDestinations = updatedRecents,
                    pois = emptyList(),
                    error = null,
                    autoReplanNotice = null,
                    message = success,
                )
            }
            maybeRefreshMapWeather(app, force = true)
            resetReplanTracker()
            requestBasemapIfNeeded(app, NiuRideTracker.stats.value, SystemClock.elapsedRealtime())
        } catch (cancelled: CancellationException) {
            if (requests.isCurrent(token)) {
                onlinePending = false
                _state.update { it.copy(planning = false, planningGpx = false, pois = emptyList(), message = null) }
            }
            throw cancelled
        } catch (failure: Exception) {
            if (!requests.isCurrent(token)) return
            onlinePending = false
            _state.update {
                it.copy(
                    planning = false,
                    planningGpx = false,
                    message = null,
                    error = failure.message?.takeIf { m -> m.isNotBlank() } ?: "路线规划失败",
                )
            }
        }
    }

    suspend fun loadGpx(context: Context, uri: Uri) {
        val app = context.applicationContext
        if (_state.value.planning) return
        onlinePending = false
        cancelAutoReplan()
        cancelMapWeather(clear = true)
        cancelBasemap(clear = true)
        val token = requests.next()
        resetEtaTracking()
        _state.update {
            it.copy(
                route = null, alternatives = emptyList(), selectedRouteIndex = 0, routeDestination = null,
                planning = true, planningGpx = true, navigationActive = false, error = null,
                message = "正在读取 GPX 路线…",
                navigationAverageSpeedKmh = null,
                navigationEtaAnchor = null,
                navigationProgress = NiuNavigationProgressState(),
            )
        }
        try {
            val route = withContext(Dispatchers.IO) {
                val stream = app.contentResolver.openInputStream(uri)
                    ?: throw IllegalArgumentException("无法打开所选 GPX 文件")
                val bytes = niuReadBoundedBytes(stream, NIU_GPX_MAX_BYTES)
                NiuGpx.parse(bytes)
            }
            if (!requests.isCurrent(token)) return
            _state.update {
                it.copy(
                    route = route,
                    alternatives = listOf(route),
                    selectedRouteIndex = 0,
                    routeDestination = null,
                    planning = false,
                    planningGpx = false,
                    navigationActive = false,
                    weather = null,
                    pois = emptyList(),
                    error = null,
                    message = "已加载 GPX 路线：${route.points.size} 个轨迹点（仅路线模式，无转向提示）",
                    navigationEtaAnchor = null,
                )
            }
        } catch (cancelled: CancellationException) {
            if (requests.isCurrent(token)) {
                _state.update { it.copy(planning = false, planningGpx = false, message = null) }
            }
            throw cancelled
        } catch (failure: Exception) {
            if (!requests.isCurrent(token)) return
            _state.update {
                it.copy(
                    planning = false,
                    planningGpx = false,
                    message = null,
                    error = failure.message?.takeIf { m -> m.isNotBlank() } ?: "GPX 读取失败",
                )
            }
        }
    }

    fun clearRoute() {
        requests.cancel()
        onlinePending = false
        cancelAutoReplan()
        cancelMapWeather(clear = true)
        cancelBasemap(clear = true)
        resetEtaTracking()
        _state.update {
            it.copy(
                route = null,
                alternatives = emptyList(),
                selectedRouteIndex = 0,
                routeDestination = null,
                pois = emptyList(),
                planning = false,
                planningGpx = false,
                navigationActive = false,
                error = null,
                autoReplanNotice = null,
                message = "已清除路线",
                motorcyclePlateConsent = false,
                navigationAverageSpeedKmh = null,
                navigationEtaAnchor = null,
                navigationProgress = NiuNavigationProgressState(),
            )
        }
    }

    fun startNavigation() {
        resetReplanTracker()
        resetEtaTracking()
        val nowMs = System.currentTimeMillis()
        _state.update { state ->
            val route = state.route
            if (route == null || route.points.size < 2 || state.planning) return@update state
            state.copy(
                navigationActive = true,
                autoReplanNotice = null,
                message = "已开始导航：跟随真实定位，航向朝上",
                navigationAverageSpeedKmh = null,
                navigationEtaAnchor = niuPlannedNavigationEtaAnchor(route, nowMs),
                navigationProgress = NiuNavigationProgressState(),
            )
        }
        if (_state.value.navigationActive) markCurrentEtaFixObserved()
    }

    fun stopNavigation() {
        cancelAutoReplan()
        cancelBasemap(clear = true)
        replanTracker.cancel()
        resetEtaTracking()
        _state.update { niuNavigationStateAfterStopNavigation(it) }
    }

    fun selectRouteVariant(index: Int) {
        val state = _state.value
        if (state.navigationActive) return
        if (index !in state.alternatives.indices) return
        if (state.selectedRouteIndex == index && state.route === state.alternatives[index]) return
        cancelAutoReplan()
        cancelBasemap(clear = true)
        replanTracker.resetProgress()
        resetEtaTracking()
        _state.update {
            it.copy(
                route = it.alternatives[index],
                selectedRouteIndex = index,
                autoReplanNotice = null,
                message = "已切换为路线 ${index + 1}",
                navigationAverageSpeedKmh = null,
                navigationEtaAnchor = null,
                navigationProgress = NiuNavigationProgressState(),
            )
        }
    }

    fun setAutoReplanOption(context: Context, meters: Int) {
        val next = normalizeNiuAutoReplanMeters(meters)
        if (_state.value.autoReplanMeters == next) return
        NiuVoicePrefs.selectAutoReplan(context, next)
        if (next == 0) cancelAutoReplan()
        else replanTracker.optionMeters = next
        replanTracker.resetProgress()
        _state.update { it.copy(autoReplanMeters = next, autoReplanInFlight = false, autoReplanNotice = null) }
    }

    fun restoreAutoReplanOption(context: Context) {
        val meters = NiuVoicePrefs.autoReplanMeters(context)
        replanTracker.optionMeters = meters
        _state.update { it.copy(autoReplanMeters = meters) }
    }

    fun hasOnlineConsentDecision(prefs: SharedPreferences) = prefs.contains(ONLINE_CONSENT)

    fun restoreOnlineConsent(prefs: SharedPreferences) {
        val granted = prefs.getBoolean(ONLINE_CONSENT, false)
        _state.update { it.copy(onlineConsent = granted) }
    }

    fun setOnlineConsent(granted: Boolean, prefs: SharedPreferences) {
        _state.update { it.copy(onlineConsent = granted) }
        if (!granted) cancelOnlineRequestsForInputChange()
        prefs.edit().putBoolean(ONLINE_CONSENT, granted).apply()
    }

    fun setShowMapSpeed(context: Context, enabled: Boolean) {
        NiuMapAppearancePrefs.setShowMapSpeed(context, enabled)
        _state.update { it.copy(showMapSpeed = enabled) }
    }

    fun setUseBleWhiteDot(context: Context, enabled: Boolean) {
        NiuMapAppearancePrefs.setUseBleWhiteDot(context, enabled)
        _state.update { it.copy(useBleWhiteDot = enabled) }
    }

    fun setUseBleNiuNavigationPrompt(context: Context, enabled: Boolean) {
        NiuMapAppearancePrefs.setUseBleNiuNavigationPrompt(context, enabled)
        _state.update { it.copy(useBleNiuNavigationPrompt = enabled) }
    }

    /** Persisted switch; toggling invalidates old-strategy requests and applies immediately. */
    fun setBasemapCacheEnabled(context: Context, enabled: Boolean) {
        val app = context.applicationContext
        NiuMapAppearancePrefs.setBasemapCacheEnabled(app, enabled)
        val changed: Boolean
        synchronized(basemapLock) {
            val previous = _state.value.basemapCacheEnabled
            if (previous != enabled) {
                _state.update { it.copy(basemapCacheEnabled = enabled) }
            }
            changed = previous != enabled
            if (changed) {
                // Invalidate in-flight results from either strategy and reset enhanced state.
                basemapGeneration++
                basemapErrorBackoffUntilMs = 0L
                basemapFailures = 0
                basemapLastRequestHeadingDeg = null
                basemapLastRequestReason = ""
                basemapRetryJob?.cancel()
                basemapRetryJob = null
            }
        }
        if (!changed) return
        if (enabled) {
            recordBasemapDiagnostic("已开启预加载")
            refreshBasemap(app)
        } else {
            recordBasemapDiagnostic("已关闭预加载，恢复原有刷新")
            // Keep a still-covering tile on screen; subsequent refreshes follow legacy rules.
            refreshBasemap(app)
        }
    }

    fun setMapZoom(context: Context, step: Int) {
        _state.update { it.copy(mapZoomStep = step.coerceIn(-2, 2)) }
        refreshBasemap(context)
    }

    fun refreshBasemap(context: Context) {
        requestBasemapIfNeeded(context.applicationContext, NiuRideTracker.stats.value, SystemClock.elapsedRealtime())
    }

    fun setMapWeatherConsent(granted: Boolean, context: Context? = null) {
        if (context != null) NiuOpenMeteoWeatherPrefs.setMapEnabled(context.applicationContext, granted)
        if (!granted) {
            cancelMapWeather(clear = true)
            _state.update { it.copy(mapWeatherConsent = false) }
            return
        }
        synchronized(weatherLock) {
            mapWeatherSlot.failures = 0
            mapWeatherSlot.nextAttemptMs = 0L
            mapWeatherSlot.status = null
        }
        _state.update { it.copy(mapWeatherConsent = true) }
        val app = context?.applicationContext ?: return
        maybeRefreshMapWeather(app, force = true, nowMs = SystemClock.elapsedRealtime())
    }

    /** Dashboard weather uses its own Open-Meteo opt-in and works without a route or AMap key. */
    fun setDashboardWeatherConsent(granted: Boolean, context: Context? = null) {
        if (context != null) NiuOpenMeteoWeatherPrefs.setDashboardEnabled(context.applicationContext, granted)
        if (!granted) {
            cancelDashboardWeather(clear = true)
            _state.update { it.copy(dashboardWeatherConsent = false) }
            return
        }
        synchronized(weatherLock) {
            dashboardWeatherSlot.failures = 0
            dashboardWeatherSlot.nextAttemptMs = 0L
            dashboardWeatherSlot.status = null
        }
        _state.update { it.copy(dashboardWeatherConsent = true) }
        val app = context?.applicationContext ?: return
        maybeRefreshDashboardWeather(app, force = true, nowMs = SystemClock.elapsedRealtime())
    }

    fun setWeatherLeftPx(context: Context, model: InstrumentModel, value: Int) {
        val px = value.coerceIn(0, NiuMapAppearancePrefs.MAX_WEATHER_LEFT_PX)
        NiuMapAppearancePrefs.saveWeatherLeftPx(context, model, px)
        _state.update { it.copy(weatherLeftPx = it.weatherLeftPx + (model to px)) }
    }

    fun setWeatherDownPx(context: Context, model: InstrumentModel, value: Int) {
        val px = value.coerceIn(-NiuMapAppearancePrefs.MAX_WEATHER_DOWN_PX, NiuMapAppearancePrefs.MAX_WEATHER_DOWN_PX)
        NiuMapAppearancePrefs.saveWeatherDownPx(context, model, px)
        _state.update { it.copy(weatherDownPx = it.weatherDownPx + (model to px)) }
    }

    fun restoreMapAppearance(context: Context, model: InstrumentModel) {
        val app = context.applicationContext
        val mode = NiuMapAppearancePrefs.mode(app)
        val showSpeed = NiuMapAppearancePrefs.showMapSpeed(app)
        val bleDot = NiuMapAppearancePrefs.useBleWhiteDot(app)
        val bleNiuNavigationPrompt = NiuMapAppearancePrefs.useBleNiuNavigationPrompt(app)
        val transparency = NiuMapAppearancePrefs.infoBoxTransparencyPercent(app)
        val leftPx = NiuMapAppearancePrefs.weatherLeftPx(app, model)
        val downPx = NiuMapAppearancePrefs.weatherDownPx(app, model)
        val basemapCache = NiuMapAppearancePrefs.basemapCacheEnabled(app)
        _state.update {
            it.copy(
                weatherLeftPx = it.weatherLeftPx + (model to leftPx),
                weatherDownPx = it.weatherDownPx + (model to downPx),
                mapAppearanceMode = mode,
                mapInfoBoxTransparencyPercent = transparency,
                showMapSpeed = showSpeed,
                useBleWhiteDot = bleDot,
                useBleNiuNavigationPrompt = bleNiuNavigationPrompt,
                basemapCacheEnabled = basemapCache,
            )
        }
    }

    fun setMapAppearanceMode(context: Context, mode: NiuMapAppearanceMode) {
        NiuMapAppearancePrefs.setMode(context.applicationContext, mode)
        _state.update { if (it.mapAppearanceMode == mode) it else it.copy(mapAppearanceMode = mode) }
    }

    /** Immediate preview update; no network, weather, route or basemap work is triggered. */
    fun setMapInfoBoxTransparency(context: Context, percent: Int) {
        val normalized = niuNormalizeInfoBoxTransparencyPercent(percent)
        NiuMapAppearancePrefs.setInfoBoxTransparencyPercent(context.applicationContext, normalized)
        _state.update {
            if (it.mapInfoBoxTransparencyPercent == normalized) it
            else it.copy(mapInfoBoxTransparencyPercent = normalized)
        }
    }

    fun restoreOpenMeteoWeatherConsent(context: Context) {
        val app = context.applicationContext
        val mapEnabled = NiuOpenMeteoWeatherPrefs.mapEnabled(app)
        val dashboardEnabled = NiuOpenMeteoWeatherPrefs.dashboardEnabled(app)
        _state.update {
            if (it.mapWeatherConsent == mapEnabled && it.dashboardWeatherConsent == dashboardEnabled) it
            else it.copy(mapWeatherConsent = mapEnabled, dashboardWeatherConsent = dashboardEnabled)
        }
        if (!mapEnabled) cancelMapWeather(clear = true)
        if (!dashboardEnabled) cancelDashboardWeather(clear = true)
    }

    fun setMapProjectionWeatherActive(active: Boolean) {
        mapProjectionWeatherActive = active
        if (!active) releaseMapWeatherIfUnused()
    }

    private fun mapWeatherActiveLocked(): Boolean = navigationUiVisible || mapProjectionWeatherActive

    private fun releaseMapWeatherIfUnused() {
        if (!mapWeatherActiveLocked()) cancelMapWeather(clear = true)
    }

    fun setDashboardPreviewWeatherActive(active: Boolean) {
        synchronized(weatherLock) { dashboardPreviewWeatherActive = active }
        if (!active) releaseDashboardWeatherIfUnused()
    }

    fun setDashboardProjectionWeatherActive(active: Boolean) {
        synchronized(weatherLock) { dashboardProjectionWeatherActive = active }
        if (!active) releaseDashboardWeatherIfUnused()
    }

    private fun dashboardWeatherActiveLocked(): Boolean =
        dashboardPreviewWeatherActive || dashboardProjectionWeatherActive

    private fun releaseDashboardWeatherIfUnused() {
        val dashboardActive = synchronized(weatherLock) { dashboardWeatherActiveLocked() }
        if (!dashboardActive) cancelDashboardWeather(clear = true)
    }

    /** Called from foreground dashboard preview/projection frames, never from a renderer. */
    fun onDashboardSample(context: Context, stats: NiuRideStats, elapsedMs: Long) {
        NiuWeatherFixCache.record(stats, elapsedMs)
        val snapshot = _state.value
        if (!snapshot.dashboardWeatherConsent) return
        if (!synchronized(weatherLock) { dashboardWeatherActiveLocked() }) return
        maybeRefreshDashboardWeather(context.applicationContext, force = false, nowMs = elapsedMs)
    }

    fun refreshBasemapForCurrentPosition(context: Context) = refreshBasemap(context)

    private fun resetReplanTracker() {
        replanTracker.optionMeters = _state.value.autoReplanMeters
        replanTracker.resetProgress()
    }

    /** Called from foreground GPS observers only; never from renderers. */
    fun onTrackerSample(context: Context, stats: NiuRideStats, elapsedMs: Long) {
        val app = context.applicationContext
        NiuWeatherFixCache.record(stats, elapsedMs)
        val snapshot = _state.value
        val route = snapshot.route
        val position = stats.takeIf { it.hasRecentFix }?.position
        // Key samples by the actual fix timestamp so repeated observations of one fix are not distinct samples.
        val sampleElapsedMs = if (stats.hasRecentFix && stats.fixAgeMs != null) {
            (elapsedMs - stats.fixAgeMs).coerceAtLeast(0L)
        } else elapsedMs
        val etaSample = NiuRideEtaSample(
            elapsedMs = sampleElapsedMs,
            hasRecentFix = stats.hasRecentFix && position != null,
            position = position,
            accuracyMeters = stats.accuracyMeters,
        )
        var sampleFollowReady = false
        var sampleFollowValue: NiuRouteFollow? = null
        fun followForSample(): NiuRouteFollow? {
            if (!sampleFollowReady) {
                sampleFollowValue = if (route != null && position != null) niuFollowRoute(route, position) else null
                sampleFollowReady = true
            }
            return sampleFollowValue
        }
        if (snapshot.navigationActive && route != null) {
            val average = etaTracker.offer(etaSample)
            // Derive the ETA anchor once per newly accepted fix; repeated observations keep it fixed.
            val nextAnchor = synchronized(etaAnchorLock) {
                if (stats.hasRecentFix && position != null && stats.pointsTracked != lastEtaFixTrackedCount) {
                    lastEtaFixTrackedCount = stats.pointsTracked
                    val follow = followForSample()
                    niuProgressedNavigationEtaAnchor(
                        route = route,
                        follow = follow,
                        movingAverageSpeedKmh = average,
                        nowMs = System.currentTimeMillis(),
                    )
                } else null
            }
            var hasProgressUpdate = false
            var progressFollow: NiuRouteFollow? = null
            if (stats.hasRecentFix && position != null) {
                synchronized(etaAnchorLock) {
                    if (stats.pointsTracked != lastProgressFixTrackedCount) {
                        lastProgressFixTrackedCount = stats.pointsTracked
                        progressFollow = followForSample()
                        hasProgressUpdate = true
                    }
                }
            }
            val hasAnchorUpdate = nextAnchor != null
            if (snapshot.navigationAverageSpeedKmh != average || hasAnchorUpdate || hasProgressUpdate) {
                _state.update { current ->
                    if (!current.navigationActive) return@update current
                    val anchor = if (hasAnchorUpdate && current.route === route) {
                        nextAnchor
                    } else current.navigationEtaAnchor
                    val follow = progressFollow
                    val nextProgress = if (hasProgressUpdate && current.route === route && follow != null) {
                        current.navigationProgress.accept(
                            rawFraction = follow.progressFraction.toDouble(),
                            onRoute = !follow.offRoute,
                        )
                    } else current.navigationProgress
                    if (current.navigationAverageSpeedKmh == average &&
                        current.navigationEtaAnchor == anchor &&
                        current.navigationProgress == nextProgress
                    ) current else current.copy(
                        navigationAverageSpeedKmh = average,
                        navigationEtaAnchor = anchor,
                        navigationProgress = nextProgress,
                    )
                }
            }
        } else {
            resetEtaTracking()
            if (snapshot.navigationAverageSpeedKmh != null || snapshot.navigationEtaAnchor != null) {
                _state.update { it.copy(navigationAverageSpeedKmh = null, navigationEtaAnchor = null) }
            }
        }
        replanTracker.optionMeters = snapshot.autoReplanMeters
        val eligible = snapshot.navigationActive && route != null && route.vehicleMode != null &&
            snapshot.onlineConsent && sessionKey().isNotBlank() && !snapshot.planning &&
            snapshot.routeDestination != null && !snapshot.planningGpx
        if (!eligible) {
            replanTracker.resetProgress()
        } else {
            val follow = followForSample()
            val distance = follow?.distanceFromRouteMeters ?: Double.MAX_VALUE
            val accuracy = stats.accuracyMeters ?: Float.NaN
            val trigger = replanTracker.onSample(NiuReplanSample(
                elapsedMs = sampleElapsedMs,
                distanceMeters = distance,
                accuracyMeters = accuracy,
                hasRecentFix = stats.hasRecentFix && position != null,
            ))
            if (trigger) startAutoReplan(app, snapshot, position, elapsedMs)
        }
        if (_state.value.mapWeatherConsent && mapWeatherActiveLocked()) {
            maybeRefreshMapWeather(app, force = false, nowMs = elapsedMs)
        }
        // Overview basemap must be requested even while not following.
        requestBasemapIfNeeded(app, stats, elapsedMs)
    }

    private fun scheduleBasemapRetryLocked(app: Context, waitMs: Long) {
        synchronized(basemapLock) {
            // A pending retry already targets the current generation; avoid cancelling and
            // recreating it on every preview/projection frame while throttled or backing off.
            if (basemapRetryJob?.isActive == true) return
            if (!basemapConsumerActive()) return
            val token = basemapGeneration
            basemapRetryJob = replanScope.launch {
                delay(waitMs.coerceAtLeast(100L))
                var proceed = false
                synchronized(basemapLock) {
                    if (token == basemapGeneration) {
                        basemapRetryJob = null
                        if (basemapConsumerActive()) proceed = true
                    }
                }
                if (proceed) {
                    requestBasemapIfNeeded(app, NiuRideTracker.stats.value, SystemClock.elapsedRealtime(), token)
                }
            }
        }
    }

    private fun requestBasemapIfNeeded(
        context: Context,
        stats: NiuRideStats,
        elapsedMs: Long,
        expectedGeneration: Long? = null,
    ) {
        val app = context.applicationContext
        synchronized(basemapLock) {
            if (expectedGeneration != null &&
                (expectedGeneration != basemapGeneration || !basemapConsumerActive())
            ) return
            val snapshot = _state.value
            val route = snapshot.route
            val key = sessionKey()
            val hasPermission = NiuRideTracker.hasPermission(app)
            val position = stats.mapPosition?.takeIf { hasPermission }
            val routeEligible = hasPermission &&
                niuBasemapEligible(route, key, snapshot.onlineConsent, snapshot.planning, snapshot.planningGpx)
            val preRouteEligible = route == null && hasPermission &&
                niuBasemapPreRouteEligible(position != null, key, snapshot.onlineConsent, snapshot.planning, snapshot.planningGpx)
            if (!routeEligible && !preRouteEligible) {
                if (snapshot.basemap != null || snapshot.basemapStatus != null ||
                    basemapRetryJob != null || basemapLastRequestHeadingDeg != null
                ) {
                    basemapGeneration++
                    basemapErrorBackoffUntilMs = 0L
                    basemapFailures = 0
                    basemapLastRequestHeadingDeg = null
                    basemapRetryJob?.cancel()
                    basemapRetryJob = null
                    overviewCameraCache = null
                    overviewCameraKey = null
                    if (snapshot.basemap != null || snapshot.basemapStatus != null) {
                        _state.update { it.copy(basemap = null, basemapStatus = null) }
                        recordBasemapDiagnostic("已清理（当前不满足联网条件）")
                    }
                }
                return
            }
            if (basemapInFlight) {
                // The single physical request in progress will return here in its finally block
                // if it belongs to an invalidated generation.
                return
            }
            val activeRoute = route
            val active = snapshot.navigationActive
            val tile = snapshot.basemap
            val preload = snapshot.basemapCacheEnabled
            // Request wider map coverage for zoom-out. Zoom-in uses the cached imagery.
            fun wider(camera: NiuBasemapCamera) = camera.copy(
                zoom = (camera.zoom + minOf(0, snapshot.mapZoomStep)).coerceAtLeast(1))
            val camera: NiuBasemapCamera
            val followHeading: Double?
            val requestReason: String
            if (activeRoute == null || active) {
                val followPosition = position ?: return
                val followCamera = niuBasemapFollowCamera(followPosition, stats.speedKmh)
                camera = wider(followCamera)
                val follow = if (activeRoute != null) niuFollowRoute(activeRoute, followPosition) else null
                followHeading = niuNavigationHeadingDeg(stats, NiuRideTracker.heading.value, follow)
                val reason = niuBasemapFollowRefreshReason(
                    tile = tile?.geometry(),
                    camera = camera,
                    positionWgs84 = followPosition,
                    speedKmh = stats.speedKmh,
                    headingDeg = followHeading,
                    lastRequestHeadingDeg = basemapLastRequestHeadingDeg,
                    preloadEnabled = preload,
                    expectedFollowing = true,
                )
                if (reason == NiuBasemapRefreshReason.NONE) return
                requestReason = when (reason) {
                    NiuBasemapRefreshReason.EDGE_MARGIN -> "接近覆盖边缘，提前刷新"
                    NiuBasemapRefreshReason.HEADING_TURN -> "方向变化，提前刷新"
                    NiuBasemapRefreshReason.OUT_OF_COVERAGE -> "已离开当前覆盖范围，刷新"
                    NiuBasemapRefreshReason.NO_TILE -> "首次加载"
                    NiuBasemapRefreshReason.TILE_MISMATCH -> "缩放或模式变化，刷新"
                    NiuBasemapRefreshReason.NONE -> "刷新"
                }
            } else {
                val routes = if (snapshot.alternatives.isNotEmpty()) snapshot.alternatives else listOf(activeRoute)
                val cacheKey: Any = if (snapshot.alternatives.isNotEmpty()) snapshot.alternatives else activeRoute
                val cached = if (overviewCameraKey === cacheKey) overviewCameraCache else null
                val overview = cached ?: niuBasemapOverviewCamera(routes)?.also {
                    overviewCameraCache = it
                    overviewCameraKey = cacheKey
                } ?: return
                camera = wider(overview)
                if (tile != null && !tile.isFollowing && tile.zoom == camera.zoom &&
                    tile.widthPx == camera.widthPx && tile.heightPx == camera.heightPx &&
                    niuBasemapTileMatchesOverview(tile, camera)
                ) return
                followHeading = null
                requestReason = if (tile == null) "首次加载总览" else "路线总览刷新"
            }
            val errorWait = basemapErrorBackoffUntilMs - elapsedMs
            if (errorWait > 0L) {
                if (preload && basemapConsumerActive() && basemapRetryJob == null) {
                    scheduleBasemapRetryLocked(app, errorWait + 100L)
                }
                return
            }
            val throttleWait = niuBasemapThrottleWaitMs(lastBasemapRequestAtMs, elapsedMs)
            if (throttleWait > 0L) {
                scheduleBasemapRetryLocked(app, throttleWait + 20L)
                return
            }
            val token = ++basemapGeneration
            basemapInFlight = true
            lastBasemapRequestAtMs = elapsedMs
            basemapLastRequestHeadingDeg = followHeading
            basemapRetryJob?.cancel()
            basemapRetryJob = null
            val preRouteRequest = activeRoute == null
            val requestedFollowing = preRouteRequest || active
            val mode = activeRoute?.vehicleMode
            val destination = snapshot.routeDestination
            val activeAtRequest = active
            val preloadAtRequest = preload
            val highDensity = camera.zoom < 17 && elapsedMs >= basemapStandardUntilMs
            val requestState = "$requestReason（${if (preloadAtRequest) "预加载开" else "原有联网"}）"
            if (basemapLastRequestReason != requestState) {
                basemapLastRequestReason = requestState
                recordBasemapDiagnostic(requestState)
            }
            replanScope.launch {
                var rejectedNeedsRetry = false
                try {
                    val bytes = NiuAmap.fetchStaticMap(app, key, camera.centerGcj, camera.zoom,
                        camera.widthPx, camera.heightPx, highDensity = highDensity)
                    val bounds = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
                    val standard = bounds.outWidth == camera.widthPx && bounds.outHeight == camera.heightPx
                    val retina = highDensity && bounds.outWidth == 2 * camera.widthPx && bounds.outHeight == 2 * camera.heightPx
                    if (!standard && !retina) {
                        throw NiuAmapException("高德底图尺寸不匹配")
                    }
                    val options = android.graphics.BitmapFactory.Options().apply {
                        inSampleSize = 1
                        inPreferredConfig = android.graphics.Bitmap.Config.ARGB_8888
                    }
                    val bitmap = android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
                        ?: throw NiuAmapException("高德底图解码失败")
                    synchronized(basemapLock) {
                        if (token != basemapGeneration) return@launch
                        val current = _state.value
                        val latestStats = NiuRideTracker.stats.value
                        val hasPermissionNow = NiuRideTracker.hasPermission(app)
                        val latestPosition = latestStats.mapPosition?.takeIf { hasPermissionNow }
                        val matches = hasPermissionNow && current.basemapCacheEnabled == preloadAtRequest &&
                            if (preRouteRequest) {
                                current.route == null && current.onlineConsent
                            } else {
                                current.route?.vehicleMode == mode && current.route?.vehicleMode != null &&
                                    current.navigationActive == activeAtRequest &&
                                    (activeAtRequest || current.routeDestination == destination)
                            }
                        if (sessionKey() == key && current.onlineConsent && matches) {
                            val followHeadingNow = if (requestedFollowing) {
                                val latestFollow = if (current.route != null && latestPosition != null) {
                                    niuFollowRoute(current.route, latestPosition)
                                } else null
                                niuNavigationHeadingDeg(latestStats, NiuRideTracker.heading.value, latestFollow)
                            } else null
                            val candidateGeometry = NiuBasemapGeometry(
                                centerGcj = camera.centerGcj,
                                zoom = camera.zoom,
                                widthPx = camera.widthPx,
                                heightPx = camera.heightPx,
                                isFollowing = requestedFollowing,
                            )
                            val decision = niuBasemapResultDecision(
                                result = candidateGeometry,
                                current = current.basemap?.geometry(),
                                positionWgs84 = if (requestedFollowing) latestPosition else null,
                                expectedFollowing = requestedFollowing,
                            )
                            if (decision == NiuBasemapResultDecision.ACCEPT) {
                                val candidate = NiuBasemapTile(
                                    bitmap = bitmap,
                                    centerGcj = camera.centerGcj,
                                    zoom = camera.zoom,
                                    widthPx = camera.widthPx,
                                    heightPx = camera.heightPx,
                                    isFollowing = requestedFollowing,
                                )
                                _state.update {
                                    it.copy(basemap = candidate, basemapStatus = null)
                                }
                                basemapFailures = 0
                                basemapErrorBackoffUntilMs = 0L
                                basemapLastRequestHeadingDeg = followHeadingNow
                                recordBasemapDiagnostic("已更新并显示")
                            } else {
                                rejectedNeedsRetry = true
                                basemapLastRequestHeadingDeg = followHeadingNow
                                recordBasemapDiagnostic(
                                    when (decision) {
                                        NiuBasemapResultDecision.REJECT_OUT_OF_COVERAGE -> "已丢弃结果（覆盖范围已变化）"
                                        NiuBasemapResultDecision.REJECT_TOO_FAR -> "已丢弃结果（偏离当前位置过远）"
                                        NiuBasemapResultDecision.REJECT_FARTHER_THAN_CURRENT -> "已保留旧图（新结果偏离更远）"
                                        else -> "已丢弃结果（类型不匹配）"
                                    }
                                )
                            }
                        }
                    }
                } catch (_: Exception) {
                    synchronized(basemapLock) {
                        if (token == basemapGeneration) {
                            val now = SystemClock.elapsedRealtime()
                            if (highDensity) basemapStandardUntilMs = now + 300_000L
                            val enhanced = _state.value.basemapCacheEnabled
                            basemapFailures = if (enhanced) {
                                (basemapFailures + 1).coerceAtMost(10)
                            } else 0
                            val waitMs = if (enhanced) {
                                niuBasemapFailureBackoffMs(basemapFailures)
                            } else {
                                NIU_BASEMAP_ERROR_BACKOFF_MS
                            }
                            basemapErrorBackoffUntilMs = now + waitMs
                            val latestStats = NiuRideTracker.stats.value
                            val hasPermissionNow = NiuRideTracker.hasPermission(app)
                            val latestPosition = latestStats.mapPosition?.takeIf { hasPermissionNow }
                            _state.update { current ->
                                val preRouteError = current.route == null && current.onlineConsent &&
                                    sessionKey() == key
                                if ((current.route == null && !preRouteError) ||
                                    (current.route != null && current.route?.vehicleMode == null)
                                ) current
                                else {
                                    val existing = current.basemap
                                    val routeNow = current.route
                                    val existingUsable = hasPermissionNow && existing != null && when {
                                        routeNow == null -> latestPosition != null && existing.isFollowing &&
                                            niuBasemapCovers(existing, latestPosition, NIU_BASEMAP_FOLLOW_MARGIN)
                                        else -> existing.isFollowing == current.navigationActive &&
                                            (!current.navigationActive || (latestPosition != null &&
                                                niuBasemapCovers(existing, latestPosition, NIU_BASEMAP_FOLLOW_MARGIN)))
                                    }
                                    current.copy(
                                        basemapStatus = niuBasemapFailureStatus(existingUsable, preRouteError),
                                    )
                                }
                            }
                            recordBasemapDiagnostic("刷新失败（连续 ${basemapFailures.coerceAtLeast(1)} 次，退避 ${waitMs / 1000}s）")
                            if (enhanced && basemapConsumerActive()) {
                                scheduleBasemapRetryLocked(app, waitMs + 100L)
                            }
                        }
                    }
                } finally {
                    synchronized(basemapLock) {
                        basemapInFlight = false
                        if (basemapConsumerActive() &&
                            (token != basemapGeneration || rejectedNeedsRetry)
                        ) {
                            scheduleBasemapRetryLocked(app, 250L)
                        }
                    }
                }
            }
        }
    }

    private fun startAutoReplan(
        app: Context,
        snapshot: NiuNavigationState,
        origin: NiuGeoPoint?,
        elapsedMs: Long,
    ) {
        val destination = snapshot.routeDestination
        val key = sessionKey()
        if (origin == null || destination == null || key.isBlank() || !snapshot.onlineConsent) {
            replanTracker.complete(elapsedMs, success = false)
            return
        }
        val requestRoute = snapshot.route
        val mode = snapshot.vehicleMode
        val plate = snapshot.motorcyclePlate
        val plateConsent = snapshot.motorcyclePlateConsent
        val token = ++replanGeneration
        _state.update { it.copy(autoReplanInFlight = true, autoReplanNotice = "偏航持续，正在自动重新规划…") }
        replanScope.launch {
            try {
                val routes = withContext(Dispatchers.IO) {
                    NiuAmap.planRouteAlternatives(app, key, mode, origin, destination, true, plate, plateConsent)
                }
                val now = SystemClock.elapsedRealtime()
                val current = _state.value
                if (token != replanGeneration || !current.navigationActive || !current.autoReplanInFlight ||
                    current.route !== requestRoute || current.route?.vehicleMode != mode ||
                    current.routeDestination != destination || !current.onlineConsent || sessionKey() != key ||
                    routes.isEmpty()
                ) {
                    if (token == replanGeneration) replanTracker.complete(now, success = false)
                    return@launch
                }
                replanTracker.complete(now, success = true)
                cancelBasemap(clear = true)
                val anchorNowMs = System.currentTimeMillis()
                val latestStats = NiuRideTracker.stats.value
                _state.update { state ->
                    val stillCurrent = token == replanGeneration &&
                        state.navigationActive &&
                        state.autoReplanInFlight &&
                        state.route === requestRoute &&
                        state.route?.vehicleMode == mode &&
                        state.routeDestination == destination &&
                        state.onlineConsent &&
                        sessionKey() == key
                    if (!stillCurrent) return@update state
                    val fixPosition = latestStats.takeIf { it.hasRecentFix }?.position?.takeIf { it.isValid }
                    val previousFollow = if (fixPosition != null) niuFollowRoute(state.route, fixPosition) else null
                    val carriedDisplayed = state.navigationProgress.displayedFraction(
                        rawFraction = previousFollow?.progressFraction?.toDouble(),
                        onRoute = previousFollow != null && !previousFollow.offRoute,
                    )
                    val replacementFollow = if (fixPosition != null) niuFollowRoute(routes.first(), fixPosition) else null
                    val replacementStart = replacementFollow?.takeIf {
                        !it.offRoute && it.totalMeters.isFinite() && it.totalMeters > 0.0
                    }?.progressFraction?.toDouble()
                    val nextProgress = state.navigationProgress.installAutoReplanAnchor(
                        previousDisplayedFraction = carriedDisplayed,
                        replacementStartFraction = replacementStart,
                    )
                    state.copy(
                        route = routes.first(),
                        alternatives = routes,
                        selectedRouteIndex = 0,
                        autoReplanInFlight = false,
                        autoReplanNotice = "已自动重新规划路线",
                        error = null,
                        message = "已自动重新规划到目的地的${mode.title}路线",
                        navigationEtaAnchor = niuPlannedNavigationEtaAnchor(routes.first(), anchorNowMs),
                        navigationProgress = nextProgress,
                    )
                }
                maybeRefreshMapWeather(app, force = true, nowMs = now)
            } catch (cancelled: CancellationException) {
                if (token == replanGeneration) replanTracker.complete(SystemClock.elapsedRealtime(), success = false)
                throw cancelled
            } catch (failure: Exception) {
                val now = SystemClock.elapsedRealtime()
                if (token != replanGeneration) return@launch
                replanTracker.complete(now, success = false)
                val detail = failure.message?.takeIf { it.isNotBlank() } ?: "请稍后重试"
                _state.update {
                    if (!it.navigationActive) it
                    else it.copy(
                        autoReplanInFlight = false,
                        autoReplanNotice = "自动重新规划失败，已保留当前路线：$detail",
                    )
                }
            }
        }
    }

    private fun maybeRefreshMapWeather(
        app: Context,
        force: Boolean,
        nowMs: Long = SystemClock.elapsedRealtime(),
    ) {
        val fix: NiuWeatherFix
        val token: Long
        synchronized(weatherLock) {
            val current = _state.value
            if (!current.mapWeatherConsent || !mapWeatherActiveLocked()) return
            fix = NiuWeatherFixCache.choose(nowMs) ?: return
            val slot = mapWeatherSlot
            if (slot.inFlight) return
            if (!force) {
                if (!niuShouldRefreshOpenMeteoWeather(
                        haveReport = slot.report != null,
                        fetchedAtMs = slot.fetchedAtMs,
                        fetchedLatitude = slot.fetchedLatitude,
                        fetchedLongitude = slot.fetchedLongitude,
                        fix = fix,
                        nowMs = nowMs,
                    )
                ) return
                if (nowMs < slot.nextAttemptMs) return
            }
            token = ++slot.generation
            slot.inFlight = true
            slot.status = if (slot.report == null) "正在获取 Open-Meteo 天气…" else "正在刷新 Open-Meteo 天气…"
            _state.update { it.copy(weatherStatus = slot.status) }
        }
        val job = replanScope.launch {
            try {
                val result = withContext(Dispatchers.IO) { NiuOpenMeteo.fetch(app, fix, true) }
                val doneMs = SystemClock.elapsedRealtime()
                synchronized(weatherLock) {
                    if (token == mapWeatherSlot.generation) {
                        mapWeatherSlot.report = result
                        mapWeatherSlot.fetchedAtMs = doneMs
                        mapWeatherSlot.fetchedLatitude = fix.latitude
                        mapWeatherSlot.fetchedLongitude = fix.longitude
                        mapWeatherSlot.failures = 0
                        mapWeatherSlot.nextAttemptMs = 0L
                        mapWeatherSlot.status = null
                        if (_state.value.mapWeatherConsent && mapWeatherActiveLocked()) {
                            _state.update { it.copy(weather = result, weatherStatus = null) }
                        }
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                val doneMs = SystemClock.elapsedRealtime()
                val reason = failure.message?.takeIf { it.isNotBlank() } ?: "Open-Meteo 天气获取失败"
                synchronized(weatherLock) {
                    if (token == mapWeatherSlot.generation) {
                        mapWeatherSlot.failures = (mapWeatherSlot.failures + 1).coerceAtMost(10)
                        mapWeatherSlot.nextAttemptMs = doneMs + niuWeatherFailureBackoffMs(mapWeatherSlot.failures)
                        mapWeatherSlot.status = reason
                        if (_state.value.mapWeatherConsent && mapWeatherActiveLocked()) {
                            _state.update { it.copy(weatherStatus = reason) }
                        }
                    }
                }
            } finally {
                synchronized(weatherLock) {
                    if (token == mapWeatherSlot.generation) {
                        mapWeatherSlot.inFlight = false
                        mapWeatherSlot.job = null
                    }
                }
            }
        }
        synchronized(weatherLock) {
            if (token == mapWeatherSlot.generation && mapWeatherSlot.inFlight) {
                mapWeatherSlot.job = job
            } else {
                job.cancel()
            }
        }
    }

    private fun maybeRefreshDashboardWeather(
        app: Context,
        force: Boolean,
        nowMs: Long = SystemClock.elapsedRealtime(),
    ) {
        val fix: NiuWeatherFix
        val token: Long
        synchronized(weatherLock) {
            val current = _state.value
            if (!current.dashboardWeatherConsent || !dashboardWeatherActiveLocked()) return
            fix = NiuWeatherFixCache.choose(nowMs) ?: return
            val slot = dashboardWeatherSlot
            if (slot.inFlight) return
            if (!force) {
                if (!niuShouldRefreshOpenMeteoWeather(
                        haveReport = slot.report != null,
                        fetchedAtMs = slot.fetchedAtMs,
                        fetchedLatitude = slot.fetchedLatitude,
                        fetchedLongitude = slot.fetchedLongitude,
                        fix = fix,
                        nowMs = nowMs,
                    )
                ) return
                if (nowMs < slot.nextAttemptMs) return
            }
            token = ++slot.generation
            slot.inFlight = true
            slot.status = if (slot.report == null) "正在获取 Open-Meteo 天气…" else "正在刷新 Open-Meteo 天气…"
            _state.update { it.copy(dashboardWeatherStatus = slot.status) }
        }
        val job = replanScope.launch {
            try {
                val result = withContext(Dispatchers.IO) { NiuOpenMeteo.fetch(app, fix, true) }
                val doneMs = SystemClock.elapsedRealtime()
                synchronized(weatherLock) {
                    if (token == dashboardWeatherSlot.generation) {
                        dashboardWeatherSlot.report = result
                        dashboardWeatherSlot.fetchedAtMs = doneMs
                        dashboardWeatherSlot.fetchedLatitude = fix.latitude
                        dashboardWeatherSlot.fetchedLongitude = fix.longitude
                        dashboardWeatherSlot.failures = 0
                        dashboardWeatherSlot.nextAttemptMs = 0L
                        dashboardWeatherSlot.status = null
                        if (_state.value.dashboardWeatherConsent && dashboardWeatherActiveLocked()) {
                            _state.update { it.copy(dashboardWeather = result, dashboardWeatherStatus = null) }
                        }
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                val doneMs = SystemClock.elapsedRealtime()
                val reason = failure.message?.takeIf { it.isNotBlank() } ?: "Open-Meteo 天气获取失败"
                synchronized(weatherLock) {
                    if (token == dashboardWeatherSlot.generation) {
                        dashboardWeatherSlot.failures = (dashboardWeatherSlot.failures + 1).coerceAtMost(10)
                        dashboardWeatherSlot.nextAttemptMs = doneMs + niuWeatherFailureBackoffMs(dashboardWeatherSlot.failures)
                        dashboardWeatherSlot.status = reason
                        if (_state.value.dashboardWeatherConsent && dashboardWeatherActiveLocked()) {
                            _state.update { it.copy(dashboardWeatherStatus = reason) }
                        }
                    }
                }
            } finally {
                synchronized(weatherLock) {
                    if (token == dashboardWeatherSlot.generation) {
                        dashboardWeatherSlot.inFlight = false
                        dashboardWeatherSlot.job = null
                    }
                }
            }
        }
        synchronized(weatherLock) {
            if (token == dashboardWeatherSlot.generation && dashboardWeatherSlot.inFlight) {
                dashboardWeatherSlot.job = job
            } else {
                job.cancel()
            }
        }
    }

    fun restoreRecentDestinations(context: Context) {
        val stored = NiuRecentDestinationStore.load(context)
        _state.update { it.copy(recentDestinations = stored) }
    }

    fun deleteRecentDestination(context: Context, destination: NiuRecentDestination) {
        _state.update { it.copy(recentDestinations = NiuRecentDestinationStore.delete(context, it.recentDestinations, destination)) }
    }

    fun clearRecentDestinations(context: Context) {
        _state.update { it.copy(recentDestinations = NiuRecentDestinationStore.clear(context)) }
    }

    fun restoreVoicePreference(context: Context) {
        val enabled = NiuVoicePrefs.enabled(context)
        _state.update { if (it.voiceEnabled == enabled) it else it.copy(voiceEnabled = enabled) }
    }

    fun setVoiceEnabled(context: Context, enabled: Boolean) {
        NiuVoicePrefs.select(context, enabled)
        _state.update { it.copy(voiceEnabled = enabled) }
    }

    fun clearPois() {
        requests.cancel()
        onlinePending = false
        _state.update { it.copy(pois = emptyList(), planning = false, planningGpx = false) }
    }

    fun clearError() {
        _state.update { it.copy(error = null) }
    }
}
