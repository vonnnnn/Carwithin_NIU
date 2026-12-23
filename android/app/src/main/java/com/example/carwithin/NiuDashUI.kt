package com.example.carwithin

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.Calendar
import java.util.Locale
import java.util.TimeZone
import kotlin.math.abs
import kotlin.math.round

internal fun niuDashWeekdayLabel(dayOfWeek: Int): String = when (dayOfWeek) {
    Calendar.MONDAY -> "周一"
    Calendar.TUESDAY -> "周二"
    Calendar.WEDNESDAY -> "周三"
    Calendar.THURSDAY -> "周四"
    Calendar.FRIDAY -> "周五"
    Calendar.SATURDAY -> "周六"
    else -> "周日"
}

/** Local weekday + 24-hour two-digit clock, e.g. 周五 21:32. Pure for deterministic tests. */
internal fun niuDashClockText(
    epochMillis: Long,
    timeZone: TimeZone = TimeZone.getDefault(),
): String {
    val calendar = Calendar.getInstance(timeZone).apply { timeInMillis = epochMillis }
    val hour = calendar.get(Calendar.HOUR_OF_DAY)
    val minute = calendar.get(Calendar.MINUTE)
    return niuDashWeekdayLabel(calendar.get(Calendar.DAY_OF_WEEK)) + " " +
        hour.toString().padStart(2, '0') + ":" + minute.toString().padStart(2, '0')
}

/** Cache one formatted string per local minute; timezone-aware and thread-safe. */
internal class NiuDashClockCache {
    private var minuteKey = Long.MIN_VALUE
    private var cached = ""
    @Synchronized
    fun text(epochMillis: Long): String {
        val zone = TimeZone.getDefault()
        val key = Math.floorDiv(epochMillis + zone.getOffset(epochMillis), 60_000L)
        if (key != minuteKey) {
            minuteKey = key
            cached = niuDashClockText(epochMillis, zone)
        }
        return cached
    }
}

internal const val NIU_DASH_MODE_AUTO = 0
internal const val NIU_DASH_MODE_DAY = 1
internal const val NIU_DASH_MODE_NIGHT = 2

internal const val NIU_DASH_SCENE_SNOW = 0
internal const val NIU_DASH_SCENE_SUNSET = 1
internal const val NIU_DASH_SCENE_BLACK = 2
internal val NIU_DASH_CUSTOM_SCENES = 3..5

internal fun niuDashAvailableScene(scene: Int, available: Set<Int>): Int = when (scene) {
    in NIU_DASH_SCENE_SNOW..NIU_DASH_SCENE_BLACK -> scene
    in NIU_DASH_CUSTOM_SCENES -> if (scene in available) scene else NIU_DASH_SCENE_SNOW
    else -> NIU_DASH_SCENE_SNOW
}

internal const val NIU_DASH_CLOUD_EFFECTIVE_MASK = 3

internal const val NIU_DASH_BIT_SOC = 0
internal const val NIU_DASH_BIT_RANGE = 1
internal const val NIU_DASH_BIT_ENERGY = 2
internal const val NIU_DASH_BIT_CURRENT = 3
internal const val NIU_DASH_BIT_RESISTANCE = 4
internal const val NIU_DASH_BIT_DELTA = 5
internal const val NIU_DASH_MASK_ALL = 63
internal const val NIU_DASH_PHOTO_OVERLAY_DEFAULT_PERCENT = 20
internal const val NIU_DASH_PHOTO_OVERLAY_MIN_PERCENT = 0
internal const val NIU_DASH_PHOTO_OVERLAY_MAX_PERCENT = 100
internal const val NIU_WEATHER_CACHE_MS = 30 * 60 * 1000L

/** A zero timestamp means no fetch has completed yet, so the first weather request is never throttled. */
internal fun niuWeatherCacheExpired(nowElapsedMs: Long, fetchedAtMs: Long): Boolean =
    fetchedAtMs == 0L || nowElapsedMs - fetchedAtMs >= NIU_WEATHER_CACHE_MS

/** Dashboard freshness stays local to the dashboard and never alters navigation fix rules. */
internal fun niuDashFixFresh(stats: NiuRideStats): Boolean =
    stats.hasRecentFix && (stats.fixAgeMs == null || stats.fixAgeMs in 0..NIU_FIX_MAX_AGE_MS)

/**
 * User-selectable riding dashboard presentation. Persisted by [NiuDashPrefs]; [mask] is the
 * effective visible bit mask (0 means the master "电池与 BMS" switch is off).
 */
internal data class NiuDashOptions(
    /** 0 auto (follow system), 1 day, 2 night. */
    val mode: Int = NIU_DASH_MODE_AUTO,
    /** 0 snowy mountains, 1 sunset, 2 pure black, 3–5 local photos. */
    val scene: Int = NIU_DASH_SCENE_SNOW,
    /** true selects cloud SOC, false selects BMS SOC. */
    val cloudSoc: Boolean = true,
    /** true selects cloud range, false selects live range. */
    val cloudRange: Boolean = true,
    /** Bits 1 SOC, 2 range, 4 energy, 8 current, 16 resistance, 32 voltage delta. */
    val mask: Int = NIU_DASH_MASK_ALL,
    /** Independent cloud tire options, default off. */
    val wheelPressure: Boolean = false,
    val wheelTemperature: Boolean = false,
    /** Uniform full-image overlay opacity for custom photos, 0..100 percent each. */
    val photoOverlayDayPercent: Int = NIU_DASH_PHOTO_OVERLAY_DEFAULT_PERCENT,
    val photoOverlayNightPercent: Int = NIU_DASH_PHOTO_OVERLAY_DEFAULT_PERCENT,
) {
    /**
     * Effective data mask: cloud battery source shows only SOC and selected range (3 bits)
     * while the original [mask] is preserved for persistence and restoring local BMS choices.
     * Range-only cloud selection (`cloudSoc = false`) keeps the stored local BMS mask.
     */
    val effectiveMask: Int
        get() = if (cloudSoc) NIU_DASH_CLOUD_EFFECTIVE_MASK else mask and NIU_DASH_MASK_ALL
}

internal object NiuDashPhotoOverlay {
    fun clamped(percent: Int): Int = percent.coerceIn(
        NIU_DASH_PHOTO_OVERLAY_MIN_PERCENT,
        NIU_DASH_PHOTO_OVERLAY_MAX_PERCENT,
    )

    fun percent(day: Int, night: Int, isNight: Boolean): Int = clamped(if (isNight) night else day)

    fun alphaByte(percent: Int): Int = (clamped(percent) * 255 + 50) / 100

    fun argb(percent: Int, dark: Boolean): Int =
        (alphaByte(percent) shl 24) or (if (dark) 0x000000 else 0xFFFFFF)

    /** Updates only the active day/night slot; returns the same instance when unchanged. */
    fun updated(options: NiuDashOptions, isNight: Boolean, percent: Int): NiuDashOptions {
        val safe = clamped(percent)
        return if (isNight) {
            if (options.photoOverlayNightPercent == safe) options
            else options.copy(photoOverlayNightPercent = safe)
        } else {
            if (options.photoOverlayDayPercent == safe) options
            else options.copy(photoOverlayDayPercent = safe)
        }
    }
}

internal fun niuDashSanitize(options: NiuDashOptions): NiuDashOptions = options.copy(
    mode = if (options.mode in NIU_DASH_MODE_AUTO..NIU_DASH_MODE_NIGHT) options.mode else NIU_DASH_MODE_AUTO,
    scene = if (options.scene in NIU_DASH_SCENE_SNOW..NIU_DASH_CUSTOM_SCENES.last) options.scene else NIU_DASH_SCENE_SNOW,
    mask = options.mask and NIU_DASH_MASK_ALL,
    photoOverlayDayPercent = NiuDashPhotoOverlay.clamped(options.photoOverlayDayPercent),
    photoOverlayNightPercent = NiuDashPhotoOverlay.clamped(options.photoOverlayNightPercent),
)

internal fun niuDashIsNight(options: NiuDashOptions, systemDark: Boolean): Boolean = when (niuDashSanitize(options).mode) {
    NIU_DASH_MODE_DAY -> false
    NIU_DASH_MODE_NIGHT -> true
    else -> systemDark
}

internal fun niuDashHasLightSky(options: NiuDashOptions, systemDark: Boolean): Boolean =
    !niuDashIsNight(options, systemDark) && niuDashSanitize(options).scene != NIU_DASH_SCENE_BLACK

internal fun niuDashMaskEnabled(options: NiuDashOptions): Boolean = (options.mask and NIU_DASH_MASK_ALL) != 0

internal fun niuDashBitVisible(options: NiuDashOptions, bit: Int): Boolean =
    bit in 0..5 && (options.mask and (1 shl bit)) != 0

/** Master switch: turning off stores effective mask 0 while keeping the last individual bits. */
internal fun niuDashWithMaster(
    options: NiuDashOptions,
    savedBits: Int,
    enabled: Boolean,
): Pair<NiuDashOptions, Int> {
    val safeSaved = savedBits.takeIf { it in 1..NIU_DASH_MASK_ALL } ?: NIU_DASH_MASK_ALL
    val current = options.mask and NIU_DASH_MASK_ALL
    return if (enabled) {
        val restored = if (current != 0) current else safeSaved
        options.copy(mask = restored) to restored
    } else {
        val preserved = if (current != 0) current else safeSaved
        options.copy(mask = 0) to preserved
    }
}

/** Independent bit toggle. Unchecking the last visible bit turns the master switch off. */
internal fun niuDashWithBit(
    options: NiuDashOptions,
    savedBits: Int,
    bit: Int,
    checked: Boolean,
): Pair<NiuDashOptions, Int> {
    if (bit !in 0..5) return options to savedBits.coerceIn(1, NIU_DASH_MASK_ALL)
    val bitMask = 1 shl bit
    val current = options.mask and NIU_DASH_MASK_ALL
    val saved = savedBits.takeIf { it in 1..NIU_DASH_MASK_ALL } ?: NIU_DASH_MASK_ALL
    val base = if (current != 0) current else saved
    val next = if (checked) (base or bitMask) else (base and bitMask.inv())
    return if (next == 0) {
        options.copy(mask = 0) to NIU_DASH_MASK_ALL
    } else {
        options.copy(mask = next) to next
    }
}

internal enum class NiuDashLayout { WIDE, STANDARD, SMALL, SQUARE }

internal fun niuDashLayoutFor(ratio: Float): NiuDashLayout = when {
    ratio >= 2.25f -> NiuDashLayout.WIDE
    ratio >= 1.5f -> NiuDashLayout.STANDARD
    ratio >= 1.2f -> NiuDashLayout.SMALL
    else -> NiuDashLayout.SQUARE
}

/**
 * Logical dashboard size after pixel aspect compensation. Compensation only changes the logical
 * width; the fixed output height is kept and the logical layout is stretched back into it.
 */
internal fun niuDashLogicalSize(
    outputWidth: Int,
    outputHeight: Int,
    compensation: NiuAspectCompensation,
): Pair<Float, Float> {
    val w = outputWidth.coerceAtLeast(1).toFloat()
    val h = outputHeight.coerceAtLeast(1).toFloat()
    val logicalW = if (compensation.hasEffect()) {
        (w * (compensation.verticalPercent.toDouble() / compensation.horizontalPercent.toDouble())).toFloat()
    } else w
    return logicalW.coerceAtLeast(1f) to h
}

internal fun niuDashPreviewAspectRatio(
    outputWidth: Int,
    outputHeight: Int,
    compensation: NiuAspectCompensation,
): Float {
    val (w, h) = niuDashLogicalSize(outputWidth, outputHeight, compensation)
    return (w / h.coerceAtLeast(1f)).coerceIn(0.2f, 6f)
}

internal fun niuDashCompactWide(ratio: Float, logicalHeight: Float): Boolean {
    if (niuDashLayoutFor(ratio) != NiuDashLayout.WIDE) return false
    val normalizedW = 260f * ratio
    return normalizedW < 715f || logicalHeight < 220f
}

/** Actual fresh GPS speed only; stale/missing negative or non-finite values are invalid for gauge/HUD. */
internal fun niuDashSpeedValue(stats: NiuRideStats): Double? {
    if (!niuDashFixFresh(stats)) return null
    val speed = stats.speedKmh ?: return null
    if (!speed.isFinite() || speed < 0.0) return null
    return speed
}

/** 骑行仪表盘速度读数：缺失、无效、过期或信号丢失时显示 "0"；有效性与表针仍由 niuDashSpeedValue 判断。 */
internal fun niuDashFormatSpeed(stats: NiuRideStats): String =
    niuDashSpeedValue(stats)?.let { String.format(Locale.ROOT, "%.0f", it) } ?: "0"

internal fun niuDashFormatInt(value: Int?): String = value?.toString() ?: "—"

internal fun niuDashFormatDecimal(value: Double?, decimals: Int = 1): String {
    if (value == null || !value.isFinite()) return "—"
    return String.format(Locale.ROOT, "%.${decimals.coerceIn(0, 4)}f", value)
}

internal fun niuDashFormatMv(value: Double?): String {
    if (value == null || !value.isFinite()) return "—"
    return if (abs(value - round(value)) < 0.05) String.format(Locale.ROOT, "%.0f", value)
    else String.format(Locale.ROOT, "%.1f", value)
}

internal fun niuDashFormatPressureBar(value: Double?): String = niuDashFormatDecimal(value, 1)

internal fun niuDashFormatWheelTemperatureC(value: Double?): String {
    if (value == null || !value.isFinite()) return "—"
    return String.format(Locale.ROOT, "%.0f", value)
}

internal fun niuDashWheelRequested(options: NiuDashOptions): Boolean =
    options.wheelPressure || options.wheelTemperature

internal data class NiuDashWheelStripLayout(
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
    val footerInset: Float,
    val rowShift: Float,
    val sideShift: Float,
    val pressureVisible: Boolean,
    val temperatureVisible: Boolean,
) {
    val width: Float get() = right - left
    val height: Float get() = bottom - top
}

internal fun niuDashWheelStripLayout(
    width: Float,
    height: Float,
    layout: NiuDashLayout,
    pressure: Boolean,
    temperature: Boolean,
    compact: Boolean,
): NiuDashWheelStripLayout? {
    if (!pressure && !temperature) return null
    val px = if (layout == NiuDashLayout.SMALL || layout == NiuDashLayout.SQUARE) 14f
    else if (compact) 18f else 30f
    val stripHeight: Float
    val bottomGap: Float
    val footerInset: Float
    val rowShift: Float
    val sideShift: Float
    when (layout) {
        NiuDashLayout.WIDE -> {
            stripHeight = 30f; bottomGap = 6f; footerInset = 32f; rowShift = 24f; sideShift = 0f
        }
        NiuDashLayout.STANDARD -> {
            stripHeight = 34f; bottomGap = 6f; footerInset = 42f; rowShift = 42f; sideShift = 0f
        }
        NiuDashLayout.SQUARE -> {
            stripHeight = 30f; bottomGap = 5f; footerInset = 36f; rowShift = 36f; sideShift = 36f
        }
        NiuDashLayout.SMALL -> {
            stripHeight = 28f; bottomGap = 4f; footerInset = 30f; rowShift = 30f; sideShift = 0f
        }
    }
    val bottom = height - bottomGap
    return NiuDashWheelStripLayout(
        left = px,
        top = bottom - stripHeight,
        right = (width - px).coerceAtLeast(px + 1f),
        bottom = bottom,
        footerInset = footerInset,
        rowShift = rowShift,
        sideShift = sideShift,
        pressureVisible = pressure,
        temperatureVisible = temperature,
    )
}

internal fun niuDashFormatTripKm(meters: Double): String {
    val safe = if (meters.isFinite()) meters.coerceAtLeast(0.0) else 0.0
    return String.format(Locale.ROOT, "%.1f", safe / 1000.0)
}

internal fun niuDashFormatElapsed(elapsedMs: Long): String {
    val total = (elapsedMs / 1000L).coerceAtLeast(0L)
    val hours = total / 3600L
    val minutes = (total % 3600L) / 60L
    val seconds = total % 60L
    return String.format(Locale.ROOT, "%02d:%02d:%02d", hours, minutes, seconds)
}

internal fun niuDashWeatherTemperature(weather: NiuWeather?): String {
    val raw = weather?.temperature?.trim().orEmpty()
    if (raw.isEmpty()) return "—"
    return if (raw.endsWith("°C") || raw.endsWith("℃") || raw.endsWith("°")) raw else "${raw}°C"
}

internal fun niuDashWeatherCondition(weather: NiuWeather?): String =
    weather?.weather?.trim()?.takeIf { it.isNotEmpty() } ?: "—"

internal enum class NiuDashWeatherGlyph { CLEAR, PARTLY_CLOUDY, CLOUDY, RAIN, THUNDER, SNOW, FOG }

internal fun niuDashWeatherGlyph(condition: String): NiuDashWeatherGlyph {
    val text = condition.trim().lowercase(Locale.ROOT)
    if (text.isEmpty()) return NiuDashWeatherGlyph.CLOUDY
    return when {
        text.contains("雷") || text.contains("thunder") || text.contains("storm") || text.contains("bolt") ->
            NiuDashWeatherGlyph.THUNDER
        text.contains("雪") || text.contains("snow") || text.contains("sleet") -> NiuDashWeatherGlyph.SNOW
        text.contains("雨") || text.contains("rain") || text.contains("shower") || text.contains("drizzle") ->
            NiuDashWeatherGlyph.RAIN
        text.contains("雾") || text.contains("霾") || text.contains("fog") || text.contains("haze") ||
            text.contains("mist") -> NiuDashWeatherGlyph.FOG
        text.contains("多云") || text.contains("少云") || text.contains("晴间") || text.contains("partly") ->
            NiuDashWeatherGlyph.PARTLY_CLOUDY
        text.contains("晴") || text.contains("clear") || text.contains("sun") || text.contains("fair") ->
            NiuDashWeatherGlyph.CLEAR
        else -> NiuDashWeatherGlyph.CLOUDY
    }
}

internal fun niuDashWeatherUsesMoon(condition: String, night: Boolean): Boolean =
    night && (niuDashWeatherGlyph(condition) == NiuDashWeatherGlyph.CLEAR ||
        niuDashWeatherGlyph(condition) == NiuDashWeatherGlyph.PARTLY_CLOUDY)

/** Persists dashboard options; individual mask bits survive the master switch being off. */
internal object NiuDashPrefs {
    private const val PREFS = "niu_dash_options"
    private const val KEY_MODE = "mode"
    private const val KEY_SCENE = "scene"
    private const val KEY_CLOUD_SOC = "cloud_soc"
    private const val KEY_CLOUD_RANGE = "cloud_range"
    private const val KEY_MASK = "mask"
    private const val KEY_SAVED_BITS = "saved_bits"
    private const val KEY_WHEEL_PRESSURE = "wheel_pressure"
    private const val KEY_WHEEL_TEMPERATURE = "wheel_temperature"
    private const val KEY_PHOTO_OVERLAY_DAY = "photo_overlay_day"
    private const val KEY_PHOTO_OVERLAY_NIGHT = "photo_overlay_night"

    private val _options = MutableStateFlow(NiuDashOptions())
    val options: StateFlow<NiuDashOptions> = _options.asStateFlow()

    private val _savedBits = MutableStateFlow(NIU_DASH_MASK_ALL)
    val savedBits: StateFlow<Int> = _savedBits.asStateFlow()

    private val lock = Any()
    @Volatile private var loaded = false

    fun ensureLoaded(context: Context) {
        if (loaded) return
        synchronized(lock) {
            if (loaded) return
            val prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val (options, saved) = loadPersisted(prefs)
            if (options.scene in NIU_DASH_CUSTOM_SCENES) NiuDashPhotos.load(context)
            _options.value = options.copy(scene = niuDashAvailableScene(options.scene, NiuDashPhotos.images.value.keys))
            _savedBits.value = saved
            loaded = true
        }
    }

    fun load(context: Context): NiuDashOptions {
        ensureLoaded(context)
        return _options.value
    }

    internal fun loadPersisted(prefs: android.content.SharedPreferences): Pair<NiuDashOptions, Int> {
        val rawMask = prefs.getInt(KEY_MASK, NIU_DASH_MASK_ALL) and NIU_DASH_MASK_ALL
        val rawSaved = prefs.getInt(KEY_SAVED_BITS, rawMask.takeIf { it != 0 } ?: NIU_DASH_MASK_ALL)
            .takeIf { it in 1..NIU_DASH_MASK_ALL } ?: NIU_DASH_MASK_ALL
        val saved = if (rawMask != 0) rawMask else rawSaved
        val options = niuDashSanitize(
            NiuDashOptions(
                mode = prefs.getInt(KEY_MODE, NIU_DASH_MODE_AUTO),
                scene = prefs.getInt(KEY_SCENE, NIU_DASH_SCENE_SNOW),
                cloudSoc = prefs.getBoolean(KEY_CLOUD_SOC, true),
                cloudRange = prefs.getBoolean(KEY_CLOUD_RANGE, true),
                mask = rawMask,
                wheelPressure = prefs.getBoolean(KEY_WHEEL_PRESSURE, false),
                wheelTemperature = prefs.getBoolean(KEY_WHEEL_TEMPERATURE, false),
                photoOverlayDayPercent = prefs.getInt(KEY_PHOTO_OVERLAY_DAY, NIU_DASH_PHOTO_OVERLAY_DEFAULT_PERCENT),
                photoOverlayNightPercent = prefs.getInt(KEY_PHOTO_OVERLAY_NIGHT, NIU_DASH_PHOTO_OVERLAY_DEFAULT_PERCENT),
            ),
        )
        return options to saved
    }

    internal fun persist(prefs: android.content.SharedPreferences, options: NiuDashOptions, saved: Int) {
        prefs.edit()
            .putInt(KEY_MODE, options.mode)
            .putInt(KEY_SCENE, options.scene)
            .putBoolean(KEY_CLOUD_SOC, options.cloudSoc)
            .putBoolean(KEY_CLOUD_RANGE, options.cloudRange)
            .putInt(KEY_MASK, options.mask)
            .putInt(KEY_SAVED_BITS, saved)
            .putBoolean(KEY_WHEEL_PRESSURE, options.wheelPressure)
            .putBoolean(KEY_WHEEL_TEMPERATURE, options.wheelTemperature)
            .putInt(KEY_PHOTO_OVERLAY_DAY, NiuDashPhotoOverlay.clamped(options.photoOverlayDayPercent))
            .putInt(KEY_PHOTO_OVERLAY_NIGHT, NiuDashPhotoOverlay.clamped(options.photoOverlayNightPercent))
            .apply()
    }

    fun update(context: Context, next: NiuDashOptions, savedBits: Int? = null) {
        ensureLoaded(context)
        synchronized(lock) {
            val sanitized = niuDashSanitize(next)
            val requested = savedBits ?: _savedBits.value
            val safeSaved = requested.takeIf { it in 1..NIU_DASH_MASK_ALL } ?: NIU_DASH_MASK_ALL
            val saved = if (sanitized.mask != 0) sanitized.mask else safeSaved
            if (sanitized == _options.value && saved == _savedBits.value) return
            val prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            persist(prefs, sanitized, saved)
            _options.value = sanitized
            _savedBits.value = saved
        }
    }

    fun setOptions(context: Context, next: NiuDashOptions) {
        ensureLoaded(context)
        update(context, next, _savedBits.value)
    }

    fun setMaster(context: Context, enabled: Boolean) {
        ensureLoaded(context)
        val (next, saved) = niuDashWithMaster(_options.value, _savedBits.value, enabled)
        update(context, next, saved)
    }

    fun setBit(context: Context, bit: Int, checked: Boolean) {
        ensureLoaded(context)
        val (next, saved) = niuDashWithBit(_options.value, _savedBits.value, bit, checked)
        update(context, next, saved)
    }
}
