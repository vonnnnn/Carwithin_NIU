package com.example.carwithin

import android.content.Context
import android.content.SharedPreferences
import android.os.SystemClock
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import java.lang.ref.WeakReference
import java.security.MessageDigest
import java.util.Locale
import kotlin.math.round

internal const val NIU_DASH_WINDOW_KM = 200
internal const val NIU_DASH_BMS_FRESH_MS = 5_000L
internal const val NIU_DASH_MAX_GAP_MS = 5_000L
internal const val NIU_DASH_PERSIST_INTERVAL_MS = 15_000L
internal const val NIU_CLOUD_MIN_INTERVAL_MS = 30_000L
internal const val NIU_CLOUD_MAX_AGE_MS = 180_000L

internal const val NIU_CLOUD_LOGIN_NOTE = "请先在「小牛账号」中登录并选择车辆（已保存的 BLE 凭据不能读取云端数据）"
internal const val NIU_CLOUD_LOADING_NOTE = "正在获取云端数据…"
internal const val NIU_CLOUD_UNAVAILABLE_NOTE = "云端数据暂不可用"
internal const val NIU_CLOUD_EXPIRED_NOTE = "云端数据已过期"
internal const val NIU_CLOUD_MISSING_SOC_NOTE = "云端数据缺少电量"
internal const val NIU_CLOUD_MISSING_RANGE_NOTE = "云端数据缺少续航"
internal const val NIU_CLOUD_MISSING_BOTH_NOTE = "云端数据缺少电量与续航"
internal const val NIU_WHEEL_LOADING_NOTE = "正在获取胎压胎温数据…"
internal const val NIU_WHEEL_UNAVAILABLE_NOTE = "胎压胎温云端数据暂不可用"
internal const val NIU_WHEEL_EXPIRED_NOTE = "胎压胎温云端数据已过期"
internal const val NIU_WHEEL_MISSING_NOTE = "云端缺少所选胎压胎温数据"

internal fun niuWheelAgeNote(ageMs: Long): String {
    val seconds = ageMs.coerceAtLeast(0L) / 1_000L
    return when {
        seconds < 60L -> NiuLoc.template("云端胎压胎温更新于 {1} 秒前", seconds)
        seconds < 3_600L -> NiuLoc.template("云端胎压胎温更新于 {1} 分钟前", seconds / 60L)
        seconds < 86_400L -> NiuLoc.template("云端胎压胎温更新于 {1} 小时前", seconds / 3_600L)
        else -> NiuLoc.template("云端胎压胎温更新于 {1} 天前", seconds / 86_400L)
    }
}

private fun niuWheelUpdatedAgePhrase(ageMs: Long): String {
    val seconds = ageMs.coerceAtLeast(0L) / 1_000L
    return when {
        seconds < 60L -> NiuLoc.template("更新于 {1} 秒前", seconds)
        seconds < 3_600L -> NiuLoc.template("更新于 {1} 分钟前", seconds / 60L)
        seconds < 86_400L -> NiuLoc.template("更新于 {1} 小时前", seconds / 3_600L)
        else -> NiuLoc.template("更新于 {1} 天前", seconds / 86_400L)
    }
}

private fun niuWheelHistoricalAgeNote(frontAgeMs: Long, backAgeMs: Long): String =
    NiuLoc.template(
        "当前为最近一次传感器读数，前轮{1}，后轮{2}",
        niuWheelUpdatedAgePhrase(frontAgeMs),
        niuWheelUpdatedAgePhrase(backAgeMs),
    )

private const val NIU_WHEEL_HISTORICAL_MISSING_NOTE =
    "当前为最近一次传感器读数，所选胎压胎温数据不完整"

internal fun niuWheelInfoAgeNote(info: NiuKqiWheelInfo, nowMs: Long): String {
    fun shown(reading: NiuKqiWheelReading?): NiuKqiWheelReading? =
        reading?.takeIf { NiuKqiCloud.isDisplayableWheelReading(it, nowMs) }
    val front = listOfNotNull(shown(info.frontPressureBar), shown(info.frontTemperatureC))
    val back = listOfNotNull(shown(info.backPressureBar), shown(info.backTemperatureC))
    val all = front + back
    if (all.isEmpty()) return NIU_WHEEL_MISSING_NOTE
    if (all.any { NiuKqiCloud.isHistoricalWheelReading(it, nowMs) }) {
        if (front.isNotEmpty() && back.isNotEmpty()) {
            val frontAge = front.maxOf { NiuKqiCloud.wheelReadingAgeMs(it, nowMs) ?: 0L }
            val backAge = back.maxOf { NiuKqiCloud.wheelReadingAgeMs(it, nowMs) ?: 0L }
            return niuWheelHistoricalAgeNote(frontAge, backAge)
        }
        return NiuLoc.tr(NIU_WHEEL_HISTORICAL_MISSING_NOTE)
    }
    return niuWheelAgeNote(all.maxOf { NiuKqiCloud.wheelReadingAgeMs(it, nowMs) ?: 0L })
}

internal fun niuCloudMissingNote(missingSoc: Boolean, missingRange: Boolean): String = when {
    missingSoc && missingRange -> NIU_CLOUD_MISSING_BOTH_NOTE
    missingSoc -> NIU_CLOUD_MISSING_SOC_NOTE
    missingRange -> NIU_CLOUD_MISSING_RANGE_NOTE
    else -> ""
}

/** Replace the age/status note only when a metric that is actually selected is absent in a valid response. */
internal fun niuCloudNoteForSelection(
    baseNote: String,
    info: NiuKqiBatteryInfo?,
    socRequested: Boolean,
    rangeRequested: Boolean,
): String {
    if (info == null) return baseNote
    val missingSoc = socRequested && info.soc == null
    val missingRange = rangeRequested && info.rangeKm == null
    return if (missingSoc || missingRange) niuCloudMissingNote(missingSoc, missingRange) else baseNote
}

internal const val NIU_DASH_MASK_SOC = 1
internal const val NIU_DASH_MASK_RANGE = 2
internal const val NIU_DASH_MASK_ENERGY = 4
internal const val NIU_DASH_MASK_CURRENT = 8
internal const val NIU_DASH_MASK_RESISTANCE = 16
internal const val NIU_DASH_MASK_DELTA = 32

/** Cloud fetch/visibility follows effectiveMask so cloud SOC works even if the BMS master was off. */
internal fun niuDashCloudRequested(options: NiuDashOptions): Boolean {
    val mask = options.effectiveMask
    return ((mask and NIU_DASH_MASK_SOC) != 0 && options.cloudSoc) ||
        ((mask and NIU_DASH_MASK_RANGE) != 0 && options.cloudRange)
}

/** Data-layer output consumed by the riding instrument renderers. Null means unavailable, never fake. */
internal data class NiuDashValues(
    val soc: Int? = null,
    val rangeKm: Int? = null,
    val whKm: Double? = null,
    val amps: Double? = null,
    val resistanceMOhm: Double? = null,
    val deltaMV: Double? = null,
    val bmsFresh: Boolean = false,
    val cloudNote: String = "",
    val socIsLastKnown: Boolean = false,
    val frontPressureBar: Double? = null,
    val backPressureBar: Double? = null,
    val frontTemperatureC: Double? = null,
    val backTemperatureC: Double? = null,
    val frontWheelHistorical: Boolean = false,
    val backWheelHistorical: Boolean = false,
    val wheelNote: String = "",
)

/** Bounded rolling record of net discharge energy in the last 200 completed kilometres. */
internal class NiuDashWindow {
    val kmWh = ArrayList<Double>()
    var partialMeters: Double = 0.0
    var partialWh: Double = 0.0

    /**
     * Adds one moving leg. [wattHours] is signed net energy taken from the pack over [meters]
     * (positive when the pack discharged, negative regeneration subtracts). Returns true when a
     * full kilometre was completed and stored.
     */
    fun add(meters: Double, wattHours: Double): Boolean {
        if (!meters.isFinite() || meters <= 0.0 || !wattHours.isFinite()) return false
        val perMeter = wattHours / meters
        var left = meters
        var closed = false
        while (left > 0.0) {
            val room = 1_000.0 - partialMeters
            if (left < room) {
                partialMeters += left
                partialWh += perMeter * left
                break
            }
            partialWh += perMeter * room
            push(partialWh.coerceAtLeast(0.0))
            partialMeters = 0.0
            partialWh = 0.0
            left -= room
            closed = true
        }
        return closed
    }

    fun whPerKm(): Double? {
        if (kmWh.size < NIU_DASH_WINDOW_KM) return null
        val sum = kmWh.sum()
        if (!sum.isFinite() || sum <= 0.0) return null
        return sum / NIU_DASH_WINDOW_KM
    }

    private fun push(wh: Double) {
        if (kmWh.size >= NIU_DASH_WINDOW_KM) kmWh.removeAt(0)
        kmWh.add(wh)
    }
}

internal fun niuDashLocalRangeKm(whPerKm: Double?, remainingAh: Double?, volts: Double?): Int? {
    val perKm = whPerKm?.takeIf { it.isFinite() && it > 0.0 } ?: return null
    val ah = remainingAh?.takeIf { it.isFinite() && it >= 0.0 } ?: return null
    val packVolts = volts?.takeIf { it.isFinite() && it > 0.0 } ?: return null
    val remainingWh = ah * packVolts
    if (!remainingWh.isFinite() || remainingWh < 0.0) return null
    if (remainingWh <= 0.0) return 0
    return round(remainingWh / perKm).toInt().coerceAtLeast(0)
}

internal fun encodeNiuDashWindow(window: NiuDashWindow): String =
    window.partialMeters.toString() + ";" + window.partialWh.toString() + ";" +
        window.kmWh.joinToString(",")

internal fun decodeNiuDashWindow(raw: String?): NiuDashWindow {
    if (raw.isNullOrBlank()) return NiuDashWindow()
    val parts = raw.split(';', limit = 3)
    if (parts.size < 3) return NiuDashWindow()
    val meters = parts[0].toDoubleOrNull()?.takeIf { it.isFinite() && it >= 0.0 && it < 1_000.0 }
        ?: return NiuDashWindow()
    val wattHours = parts[1].toDoubleOrNull()?.takeIf { it.isFinite() } ?: return NiuDashWindow()
    val stored = ArrayList<Double>()
    if (parts[2].isNotEmpty()) {
        val values = parts[2].split(',')
        val start = (values.size - NIU_DASH_WINDOW_KM).coerceAtLeast(0)
        for (index in start until values.size) {
            val wh = values[index].toDoubleOrNull()?.takeIf { it.isFinite() }
                ?: return NiuDashWindow()
            stored.add(wh.coerceAtLeast(0.0))
        }
    }
    return NiuDashWindow().also {
        it.kmWh.addAll(stored)
        it.partialMeters = meters
        it.partialWh = wattHours
    }
}

/** Stable non-reversible per-board key. Raw device identifiers are never persisted. */
internal fun niuDashBoardKey(sourceId: String): String {
    val digest = MessageDigest.getInstance("SHA-256")
        .digest(("carwithin.board:" + sourceId).toByteArray(Charsets.UTF_8))
    return digest.take(16).joinToString("") { String.format(Locale.ROOT, "%02x", it.toInt() and 0xFF) }
}

/** Stable non-reversible cloud-vehicle key. Raw normalized MAC is never persisted. */
internal fun niuDashCloudKey(normalizedMac: String): String {
    val digest = MessageDigest.getInstance("SHA-256")
        .digest(("carwithin.cloud:" + normalizedMac).toByteArray(Charsets.UTF_8))
    return digest.take(16).joinToString("") { String.format(Locale.ROOT, "%02x", it.toInt() and 0xFF) }
}

internal fun niuDashValidSoc(soc: Int?): Int? = soc?.takeIf { it in 0..100 }

internal data class NiuDashSocDisplay(val soc: Int?, val isLastKnown: Boolean)

/** Fresh valid SOC wins; otherwise only the selected source's last valid SOC is shown as historical. */
internal fun niuDashResolveSoc(
    mask: Int,
    cloudSoc: Boolean,
    freshSoc: Int?,
    cloudLastKnown: Int?,
    bmsLastKnown: Int?,
): NiuDashSocDisplay {
    if (mask and NIU_DASH_MASK_SOC == 0) return NiuDashSocDisplay(null, false)
    val fresh = niuDashValidSoc(freshSoc)
    if (fresh != null) return NiuDashSocDisplay(fresh, false)
    val last = if (cloudSoc) niuDashValidSoc(cloudLastKnown) else niuDashValidSoc(bmsLastKnown)
    return if (last != null) NiuDashSocDisplay(last, true) else NiuDashSocDisplay(null, false)
}

/** Bounded in-memory last-valid SOC cache keyed by hashed source identity. Caller serializes access. */
internal class NiuDashSocSlot(private val maxEntries: Int = 16) {
    private val values = LinkedHashMap<String, Int>()

    fun remember(key: String?, soc: Int?): Int? {
        if (key.isNullOrBlank()) return null
        val valid = niuDashValidSoc(soc) ?: return null
        values.remove(key)
        values[key] = valid
        while (values.size > maxEntries.coerceAtLeast(1)) {
            val oldest = values.entries.iterator().next().key
            values.remove(oldest)
        }
        return valid
    }

    fun last(key: String?): Int? = key?.let { values[it] }

    fun contains(key: String): Boolean = values.containsKey(key)

    fun clear() {
        values.clear()
    }
}

/**
 * Dashboard-only current sign normalization. ANT keeps its raw decoder sign for the existing
 * battery module/history, while the riding instrument maps work state 2 (charging) negative and
 * 4 (discharging) positive from the decoded ANT details. Other protocols/states keep the raw sign.
 */
internal fun niuDashNormalizeAmps(rawAmps: Double?, workState: String?): Double? {
    val amps = rawAmps?.takeIf { it.isFinite() } ?: return null
    if (amps == 0.0) return 0.0
    return when (workState) {
        "2" -> -kotlin.math.abs(amps)
        "4" -> kotlin.math.abs(amps)
        else -> amps
    }
}

/** Pure option/source selection: visible mask bits only, explicit cloud choice, never implicit fallback. */
internal fun niuDashBuildValues(
    mask: Int,
    cloudSoc: Boolean,
    cloudRange: Boolean,
    bmsFresh: Boolean,
    bmsSoc: Int?,
    bmsAmps: Double?,
    bmsResistanceMOhm: Double?,
    bmsDeltaMV: Double?,
    localWhKm: Double?,
    localRangeKm: Int?,
    cloud: NiuKqiBatteryInfo?,
    cloudNote: String,
): NiuDashValues {
    val socVisible = mask and NIU_DASH_MASK_SOC != 0
    val rangeVisible = mask and NIU_DASH_MASK_RANGE != 0
    val energyVisible = mask and NIU_DASH_MASK_ENERGY != 0
    val currentVisible = mask and NIU_DASH_MASK_CURRENT != 0
    val resistanceVisible = mask and NIU_DASH_MASK_RESISTANCE != 0
    val deltaVisible = mask and NIU_DASH_MASK_DELTA != 0
    val cloudVisible = (socVisible && cloudSoc) || (rangeVisible && cloudRange)
    return NiuDashValues(
        soc = when {
            !socVisible -> null
            cloudSoc -> cloud?.soc
            bmsFresh -> bmsSoc
            else -> null
        },
        rangeKm = when {
            !rangeVisible -> null
            cloudRange -> cloud?.rangeKm
            bmsFresh -> localRangeKm
            else -> null
        },
        whKm = if (energyVisible && bmsFresh) localWhKm else null,
        amps = if (currentVisible && bmsFresh) bmsAmps else null,
        resistanceMOhm = if (resistanceVisible && bmsFresh) bmsResistanceMOhm else null,
        deltaMV = if (deltaVisible && bmsFresh) bmsDeltaMV else null,
        bmsFresh = bmsFresh,
        cloudNote = if (cloudVisible) cloudNote else "",
    )
}

internal data class NiuDashEnergyStep(val changed: Boolean, val kmClosed: Boolean)

/**
 * Pure per-board energy integrator. It pairs validated GPS trip increments from [NiuRideStats]
 * with signed discharge power integrated over monotonic elapsed time. Anchors are reset on
 * stale fixes, stale/disconnected BMS, board switches, trip resets and time gaps so no leg can
 * span a discontinuity.
 */
internal class NiuDashEnergyTracker(
    private val maxGapMs: Long = NIU_DASH_MAX_GAP_MS,
) {
    var boardKey: String? = null
        private set
    var window: NiuDashWindow = NiuDashWindow()
        private set

    private var anchored = false
    private var lastTimeMs = 0L
    private var lastTripMeters = 0.0
    private var lastElapsedMs = 0L
    private var lastPowerW = 0.0
    private var lastPoints = 0
    private var pendingWh = 0.0
    private var lastDistanceChangeMs = 0L

    fun selectBoard(key: String, loaded: NiuDashWindow) {
        if (boardKey == key) return
        boardKey = key
        window = loaded
        resetAnchors()
    }

    fun resetAnchors() {
        anchored = false
        lastTimeMs = 0L
        lastTripMeters = 0.0
        lastElapsedMs = 0L
        lastPowerW = 0.0
        lastPoints = 0
        pendingWh = 0.0
        lastDistanceChangeMs = 0L
    }

    private fun anchor(nowMs: Long, tripMeters: Double, elapsedMs: Long, powerW: Double, points: Int) {
        anchored = true
        lastTimeMs = nowMs
        lastTripMeters = tripMeters
        lastElapsedMs = elapsedMs
        lastPowerW = powerW
        lastPoints = points
        pendingWh = 0.0
        lastDistanceChangeMs = nowMs
    }

    fun sample(
        nowMs: Long,
        stats: NiuRideStats,
        fresh: Boolean,
        dischargePowerW: Double?,
    ): NiuDashEnergyStep {
        val power = dischargePowerW?.takeIf { it.isFinite() }
        val fixFresh = stats.hasRecentFix &&
            (stats.fixAgeMs == null || stats.fixAgeMs in 0..NIU_FIX_MAX_AGE_MS)
        if (!fresh || power == null || !fixFresh) {
            resetAnchors()
            return NiuDashEnergyStep(false, false)
        }
        val tripMeters = stats.tripMeters
        val elapsedMs = stats.elapsedMs
        if (!tripMeters.isFinite() || tripMeters < 0.0 || elapsedMs < 0L) {
            resetAnchors()
            return NiuDashEnergyStep(false, false)
        }
        if (!anchored) {
            anchor(nowMs, tripMeters, elapsedMs, power, stats.pointsTracked)
            return NiuDashEnergyStep(false, false)
        }
        val dtMs = nowMs - lastTimeMs
        if (dtMs == 0L) {
            // Repeated preview/live reads can share a timestamp; do not double count or reset.
            if (tripMeters == lastTripMeters && elapsedMs == lastElapsedMs && power == lastPowerW) {
                return NiuDashEnergyStep(false, false)
            }
            anchor(nowMs, tripMeters, elapsedMs, power, stats.pointsTracked)
            return NiuDashEnergyStep(false, false)
        }
        if (dtMs < 0L || dtMs > maxGapMs ||
            tripMeters + 0.01 < lastTripMeters ||
            elapsedMs + 1L < lastElapsedMs ||
            stats.pointsTracked < lastPoints) {
            // Time gap, trip reset or tracker reset: start a new anchor without a phantom leg.
            anchor(nowMs, tripMeters, elapsedMs, power, stats.pointsTracked)
            return NiuDashEnergyStep(false, false)
        }
        val deltaMeters = tripMeters - lastTripMeters
        if (deltaMeters < 0.0) {
            anchor(nowMs, tripMeters, elapsedMs, power, stats.pointsTracked)
            return NiuDashEnergyStep(false, false)
        }
        val dtSeconds = dtMs / 1_000.0
        val deltaWh = (lastPowerW + power) * 0.5 * dtSeconds / 3_600.0
        var changed = false
        var closed = false
        if (deltaWh.isFinite()) {
            if (deltaMeters > 0.0) {
                // GPS distance arrives once per fix; pair it with all energy integrated since the
                // previous distance change. Stationary energy older than maxGap is discarded.
                val recentEnergy = if (nowMs - lastDistanceChangeMs <= maxGapMs) pendingWh else 0.0
                closed = window.add(deltaMeters, recentEnergy + deltaWh)
                pendingWh = 0.0
                lastDistanceChangeMs = nowMs
                changed = true
            } else if (nowMs - lastDistanceChangeMs <= maxGapMs) {
                pendingWh += deltaWh
            } else {
                pendingWh = 0.0
            }
        }
        lastTimeMs = nowMs
        lastTripMeters = tripMeters
        lastElapsedMs = elapsedMs
        lastPowerW = power
        lastPoints = stats.pointsTracked
        return NiuDashEnergyStep(changed, closed)
    }
}

/** Process-memory only cache for the selected bound vehicle's cloud session and serial number. */
internal object NiuDashCloud {
    private class Bound(
        val session: NiuKqiCloudSession,
        val sn: String,
        val credentialLabel: String,
    ) {
        override fun toString(): String = "NiuDashCloudBound(sn=****)"
    }

    private data class CloudData(val info: NiuKqiBatteryInfo, val updatedAtMs: Long)
    private data class WheelData(val info: NiuKqiWheelInfo, val updatedAtMs: Long)

    private enum class Status { IDLE, LOADING, SUCCESS, FAILURE }

    internal class Attempt(
        val generation: Long,
        val session: NiuKqiCloudSession,
        val sn: String,
    ) {
        override fun toString(): String = "NiuDashCloudAttempt(generation=$generation)"
    }

    internal data class View(
        val info: NiuKqiBatteryInfo?,
        val note: String,
        val attempt: Attempt?,
        val generation: Long = 0L,
        val wheelInfo: NiuKqiWheelInfo? = null,
        val wheelNote: String = "",
        val wheelAttempt: Attempt? = null,
    )

    /** Bounded tap/explicit-refresh debounce; the automatic interval still applies. */
    internal const val EXPLICIT_REFRESH_DEBOUNCE_MS = 800L

    private val lock = Any()
    @Volatile private var generation = 0L
    internal val currentGeneration: Long get() = generation
    private var bound: Bound? = null
    private var inFlight: Attempt? = null
    private var lastAttemptMs = -1L
    private var lastExplicitMs = -1L
    private var status = Status.IDLE
    private var data: CloudData? = null
    private var wheelInFlight: Attempt? = null
    private var wheelLastAttemptMs = -1L
    private var wheelLastExplicitMs = -1L
    private var wheelStatus = Status.IDLE
    private var wheelData: WheelData? = null

    /** Bumped when an attempt starts/finishes or binding changes so Compose/AndroidView refresh. */
    val revision = MutableStateFlow(0L)

    private fun bumpRevision() {
        revision.update { it + 1L }
    }

    /** Called only after a bound vehicle credential was successfully stored from account selection. */
    fun bind(session: NiuKqiCloudSession, sn: String, credentialLabel: String?) {
        synchronized(lock) {
            generation++
            bound = Bound(session, sn, credentialLabel.orEmpty())
            // A new vehicle/session must not wait for the old in-flight request; late results are stale.
            inFlight = null
            data = null
            lastAttemptMs = -1L
            lastExplicitMs = -1L
            status = Status.IDLE
            wheelInFlight = null
            wheelData = null
            wheelLastAttemptMs = -1L
            wheelLastExplicitMs = -1L
            wheelStatus = Status.IDLE
            bumpRevision()
        }
    }

    /** Invalidate on credential replacement/removal or account change. */
    fun invalidate() {
        synchronized(lock) {
            generation++
            bound = null
            inFlight = null
            data = null
            lastAttemptMs = -1L
            lastExplicitMs = -1L
            status = Status.IDLE
            wheelInFlight = null
            wheelData = null
            wheelLastAttemptMs = -1L
            wheelLastExplicitMs = -1L
            wheelStatus = Status.IDLE
            bumpRevision()
        }
    }

    /**
     * Returns the current cloud view and optionally one singleflight attempt to run off the
     * caller thread. Never performs network I/O itself and never schedules a timer.
     * [refresh] is an explicit user request (tap 云端 / refresh): it bypasses the automatic
     * interval but is coalesced in-flight and bounded by [EXPLICIT_REFRESH_DEBOUNCE_MS].
     */
    fun view(
        nowMs: Long,
        visible: Boolean,
        credentialLabel: String?,
        refresh: Boolean = false,
        batteryRequested: Boolean = true,
        wheelRequested: Boolean = false,
        wallNowMs: Long = System.currentTimeMillis(),
    ): View {
        synchronized(lock) {
            if (!visible) return View(null, "", null, generation)
            val current = bound ?: return View(
                null, if (batteryRequested) NIU_CLOUD_LOGIN_NOTE else "", null, generation,
                null, if (wheelRequested) NIU_CLOUD_LOGIN_NOTE else "", null,
            )
            if (credentialLabel == null || credentialLabel != current.credentialLabel) {
                // Credential changed without a matching bound selection; never reuse this session.
                generation++
                bound = null
                inFlight = null
                data = null
                lastAttemptMs = -1L
                lastExplicitMs = -1L
                status = Status.IDLE
                wheelInFlight = null
                wheelData = null
                wheelLastAttemptMs = -1L
                wheelLastExplicitMs = -1L
                wheelStatus = Status.IDLE
                bumpRevision()
                return View(null, NIU_CLOUD_LOGIN_NOTE, null, generation,
                    null, if (wheelRequested) NIU_CLOUD_LOGIN_NOTE else "", null)
            }
            val currentData = data
            val age = currentData?.let { nowMs - it.updatedAtMs }
            val validData = currentData != null && age != null && age in 0..NIU_CLOUD_MAX_AGE_MS
            val currentWheelData = wheelData
            val wheelAge = currentWheelData?.let { nowMs - it.updatedAtMs }
            val validWheelData = currentWheelData != null && wheelAge != null &&
                wheelAge in 0..NIU_CLOUD_MAX_AGE_MS

            var attempt: Attempt? = null
            if (batteryRequested) {
                val autoDue = lastAttemptMs < 0L || nowMs < lastAttemptMs ||
                    nowMs - lastAttemptMs >= NIU_CLOUD_MIN_INTERVAL_MS
                val explicitDue = lastExplicitMs < 0L || nowMs < lastExplicitMs ||
                    nowMs - lastExplicitMs >= EXPLICIT_REFRESH_DEBOUNCE_MS
                val launch = inFlight == null && if (refresh) explicitDue else autoDue
                if (launch) {
                    if (refresh) lastExplicitMs = nowMs
                    lastAttemptMs = nowMs
                    val next = Attempt(generation, current.session, current.sn)
                    inFlight = next
                    status = Status.LOADING
                    attempt = next
                    bumpRevision()
                }
            }
            var wheelAttempt: Attempt? = null
            if (wheelRequested) {
                val wheelAutoDue = wheelLastAttemptMs < 0L || nowMs < wheelLastAttemptMs ||
                    nowMs - wheelLastAttemptMs >= NIU_CLOUD_MIN_INTERVAL_MS
                val wheelExplicitDue = wheelLastExplicitMs < 0L || nowMs < wheelLastExplicitMs ||
                    nowMs - wheelLastExplicitMs >= EXPLICIT_REFRESH_DEBOUNCE_MS
                val wheelLaunch = wheelInFlight == null &&
                    if (refresh) wheelExplicitDue else wheelAutoDue
                if (wheelLaunch) {
                    if (refresh) wheelLastExplicitMs = nowMs
                    wheelLastAttemptMs = nowMs
                    val next = Attempt(generation, current.session, current.sn)
                    wheelInFlight = next
                    wheelStatus = Status.LOADING
                    wheelAttempt = next
                    bumpRevision()
                }
            }

            val batteryInfo: NiuKqiBatteryInfo?
            val batteryNote: String
            if (!batteryRequested) {
                batteryInfo = null
                batteryNote = ""
            } else if (validData) {
                batteryInfo = currentData?.info
                batteryNote = niuCloudAgeNote(age ?: 0L)
            } else {
                batteryInfo = null
                batteryNote = when {
                    inFlight != null -> NIU_CLOUD_LOADING_NOTE
                    status == Status.FAILURE -> NIU_CLOUD_UNAVAILABLE_NOTE
                    currentData != null && age != null && age > NIU_CLOUD_MAX_AGE_MS -> NIU_CLOUD_EXPIRED_NOTE
                    else -> NIU_CLOUD_LOADING_NOTE
                }
            }
            val wheelInfo: NiuKqiWheelInfo?
            val wheelNote: String
            if (!wheelRequested) {
                wheelInfo = null
                wheelNote = ""
            } else if (validWheelData) {
                wheelInfo = currentWheelData?.info
                wheelNote = currentWheelData?.info?.let { niuWheelInfoAgeNote(it, wallNowMs) } ?: ""
            } else {
                wheelInfo = null
                wheelNote = when {
                    wheelInFlight != null -> NIU_WHEEL_LOADING_NOTE
                    wheelStatus == Status.FAILURE -> NIU_WHEEL_UNAVAILABLE_NOTE
                    currentWheelData != null && wheelAge != null && wheelAge > NIU_CLOUD_MAX_AGE_MS ->
                        NIU_WHEEL_EXPIRED_NOTE
                    else -> NIU_WHEEL_LOADING_NOTE
                }
            }
            return View(batteryInfo, batteryNote, attempt, generation,
                wheelInfo, wheelNote, wheelAttempt)
        }
    }

    fun finish(attempt: Attempt, result: Result<NiuKqiBatteryInfo>, nowMs: Long) {
        synchronized(lock) {
            var changed = false
            if (inFlight === attempt) {
                inFlight = null
                changed = true
            }
            if (bound == null || attempt.generation != generation) {
                if (changed) bumpRevision()
                return
            }
            if (result.isSuccess) {
                data = CloudData(result.getOrThrow(), nowMs)
                VehicleWidgetData.battery(result.getOrThrow(), generation)
                status = Status.SUCCESS
            } else {
                data = null
                status = Status.FAILURE
            }
            bumpRevision()
        }
    }

    fun finishWheels(attempt: Attempt, result: Result<NiuKqiWheelInfo>, nowMs: Long) {
        synchronized(lock) {
            var changed = false
            if (wheelInFlight === attempt) {
                wheelInFlight = null
                changed = true
            }
            if (bound == null || attempt.generation != generation) {
                if (changed) bumpRevision()
                return
            }
            if (result.isSuccess) {
                wheelData = WheelData(result.getOrThrow(), nowMs)
                wheelStatus = Status.SUCCESS
            } else {
                wheelData = null
                wheelStatus = Status.FAILURE
            }
            bumpRevision()
        }
    }
}

internal fun niuCloudAgeNote(ageMs: Long): String {
    val seconds = ageMs.coerceAtLeast(0L) / 1_000L
    return if (seconds < 60L) "云端更新于 ${seconds} 秒前"
    else "云端更新于 ${seconds / 60L} 分钟前"
}

internal fun niuWheelNoteForSelection(
    baseNote: String,
    info: NiuKqiWheelInfo?,
    pressureRequested: Boolean,
    temperatureRequested: Boolean,
    nowMs: Long,
): String {
    if (info == null) return baseNote
    val state = NiuKqiCloud.wheelDisplayState(info, pressureRequested, temperatureRequested, nowMs)
    val missingSelected =
        (pressureRequested && (state.frontPressureBar == null || state.backPressureBar == null)) ||
            (temperatureRequested && (state.frontTemperatureC == null || state.backTemperatureC == null))
    if (missingSelected) {
        return if (state.frontHistorical || state.backHistorical) {
            NiuLoc.tr(NIU_WHEEL_HISTORICAL_MISSING_NOTE)
        } else {
            NIU_WHEEL_MISSING_NOTE
        }
    }
    fun selected(front: Boolean): List<NiuKqiWheelReading> {
        val readings = buildList {
            if (front) {
                if (pressureRequested) info.frontPressureBar?.let(::add)
                if (temperatureRequested) info.frontTemperatureC?.let(::add)
            } else {
                if (pressureRequested) info.backPressureBar?.let(::add)
                if (temperatureRequested) info.backTemperatureC?.let(::add)
            }
        }
        return readings.filter { NiuKqiCloud.isDisplayableWheelReading(it, nowMs) }
    }
    val front = selected(true)
    val back = selected(false)
    val all = front + back
    if (all.isEmpty()) return baseNote
    if (all.any { NiuKqiCloud.isHistoricalWheelReading(it, nowMs) } &&
        front.isNotEmpty() && back.isNotEmpty()
    ) {
        val frontAge = front.maxOf { NiuKqiCloud.wheelReadingAgeMs(it, nowMs) ?: 0L }
        val backAge = back.maxOf { NiuKqiCloud.wheelReadingAgeMs(it, nowMs) ?: 0L }
        return niuWheelHistoricalAgeNote(frontAge, backAge)
    }
    return niuWheelAgeNote(all.maxOf { NiuKqiCloud.wheelReadingAgeMs(it, nowMs) ?: 0L })
}

internal object NiuDashData {
    private const val PREFS_NAME = "niu_dash_energy_v1"
    private const val PREF_PREFIX = "board_"
    private const val PREF_SOC_BMS_PREFIX = "soc_bms_"
    private const val PREF_SOC_CLOUD_PREFIX = "soc_cloud_"
    private const val MAX_CACHED_WINDOWS = 8
    private const val MAX_CACHED_SOCS = 16

    private data class BmsSnapshot(
        val boardKey: String,
        val soc: Int?,
        val volts: Double?,
        val amps: Double?,
        val remaining: Double?,
        val deltaMV: Double?,
        val resistanceMOhm: Double?,
        val powerW: Double?,
        val updatedAtMs: Long,
    )

    private val lock = Any()
    private var prefs: SharedPreferences? = null
    private var bmsSnapshot: BmsSnapshot? = null
    private val tracker = NiuDashEnergyTracker()
    private val windows = LinkedHashMap<String, NiuDashWindow>(MAX_CACHED_WINDOWS + 1, 0.75f, true)
    private val dirtyKeys = HashSet<String>()
    private val lastPersistByKey = HashMap<String, Long>()
    private val bmsLastSoc = NiuDashSocSlot(MAX_CACHED_SOCS)
    private val cloudLastSoc = NiuDashSocSlot(MAX_CACHED_SOCS)
    private val pendingBmsSocKeys = HashSet<String>()
    private val pendingCloudSocKeys = HashSet<String>()
    private var bmsSelectionKnown = false
    private var bmsSelectedKey: String? = null
    private var cloudSlotGeneration: Long? = null
    private val credentialCacheLock = Any()
    private var cachedCredentialRef: WeakReference<Any>? = null
    private var cachedCloudKey: String? = null

    /**
     * Selection hint from the service: only the selected enabled, non-trial battery may use or
     * restore last-known BMS charge. Pass null when disabled, changed away from, or in trial.
     */
    fun selectBattery(sourceId: String?) {
        val key = sourceId?.takeIf { it.isNotBlank() }?.let(::niuDashBoardKey)
        synchronized(lock) {
            bmsSelectionKnown = true
            bmsSelectedKey = key
        }
    }

    /**
     * Feed from the existing selected, enabled battery/BMS callback only. Pass null when the
     * BMS becomes stale, disconnects, or the selected device changes.
     */
    fun publishBattery(sourceId: String, reading: BmsReading?) {
        val now = SystemClock.elapsedRealtime()
        val key = niuDashBoardKey(sourceId)
        synchronized(lock) {
            bmsSelectionKnown = true
            bmsSelectedKey = key
            if (reading == null) {
                prefs?.let { flushDirtyLocked(it, now) }
                bmsSnapshot = null
                tracker.resetAnchors()
                return
            }
            val storage = prefs
            if (bmsSnapshot?.boardKey != key && storage != null) flushDirtyLocked(storage, now)
            val next = snapshotOf(key, reading, now)
            bmsSnapshot = next
            if (next.soc != null) {
                rememberSocLocked(
                    storage = storage,
                    slot = bmsLastSoc,
                    pending = pendingBmsSocKeys,
                    prefix = PREF_SOC_BMS_PREFIX,
                    key = key,
                    soc = next.soc,
                )
            }
            if (tracker.boardKey != null && tracker.boardKey != key) tracker.resetAnchors()
        }
    }

    fun clearBattery() {
        val now = SystemClock.elapsedRealtime()
        synchronized(lock) {
            prefs?.let { flushDirtyLocked(it, now) }
            bmsSnapshot = null
            tracker.resetAnchors()
        }
    }

    private fun snapshotOf(key: String, reading: BmsReading, now: Long): BmsSnapshot {
        val volts = reading.volts?.takeIf { it.isFinite() && it > 0.0 }
        val amps = niuDashNormalizeAmps(reading.amps, reading.details["工作状态码"])
        // After dashboard-only ANT state normalization, positive amps = discharge and negative =
        // charging/regeneration for the energy integrator; real zero stays zero.
        val power = if (volts != null && amps != null) volts * amps else null
        return BmsSnapshot(
            boardKey = key,
            soc = reading.percent?.takeIf { it in 0..100 },
            volts = volts,
            amps = amps,
            remaining = reading.remaining?.takeIf { it.isFinite() && it >= 0.0 },
            deltaMV = reading.cellDelta?.takeIf { it.isFinite() && it >= 0.0 }?.times(1_000.0),
            resistanceMOhm = reading.cellResistanceSpreadMOhm?.takeIf { it.isFinite() && it >= 0.0 },
            powerW = power?.takeIf { it.isFinite() },
            updatedAtMs = now,
        )
    }

    private fun ensurePrefsLocked(context: Context): SharedPreferences =
        prefs ?: context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .also {
                prefs = it
                flushPendingSocLocked(it)
            }

    private fun loadBatterySelectionLocked(context: Context) {
        bmsSelectionKnown = true
        bmsSelectedKey = null
        val batteryPrefs = runCatching {
            context.applicationContext.getSharedPreferences("bms_connection", Context.MODE_PRIVATE)
        }.getOrNull() ?: return
        if (!batteryPrefs.getBoolean("enabled", false)) return
        val id = batteryPrefs.getString("id", null)
        val name = batteryPrefs.getString("name", null)
        val sourceId = if (id != null && name != null) {
            id
        } else {
            runCatching {
                context.applicationContext.getSharedPreferences("xiaoha_battery", Context.MODE_PRIVATE)
                    .getString("device", null)
            }.getOrNull()?.let { "xiaoha/$it" }
        }
        bmsSelectedKey = sourceId?.takeIf { it.isNotBlank() }?.let(::niuDashBoardKey)
    }

    private fun rememberSocLocked(
        storage: SharedPreferences?,
        slot: NiuDashSocSlot,
        pending: MutableSet<String>,
        prefix: String,
        key: String?,
        soc: Int?,
    ) {
        val valid = niuDashValidSoc(soc) ?: return
        if (key.isNullOrBlank()) return
        if (slot.last(key) == valid) {
            if (storage != null && key in pending) {
                persistSocLocked(storage, pending, prefix, key, valid)
            }
            return
        }
        slot.remember(key, valid)
        if (storage != null) {
            persistSocLocked(storage, pending, prefix, key, valid)
        } else {
            pending.add(key)
        }
    }

    private fun persistSocLocked(
        storage: SharedPreferences,
        pending: MutableSet<String>,
        prefix: String,
        key: String,
        value: Int,
    ) {
        runCatching { storage.edit().putInt(prefix + key, value).apply() }
        pending.remove(key)
    }

    private fun flushPendingSocLocked(storage: SharedPreferences) {
        if (pendingBmsSocKeys.isNotEmpty()) {
            val editor = storage.edit()
            for (key in pendingBmsSocKeys) {
                bmsLastSoc.last(key)?.let { editor.putInt(PREF_SOC_BMS_PREFIX + key, it) }
            }
            runCatching { editor.apply() }
            pendingBmsSocKeys.clear()
        }
        if (pendingCloudSocKeys.isNotEmpty()) {
            val editor = storage.edit()
            for (key in pendingCloudSocKeys) {
                cloudLastSoc.last(key)?.let { editor.putInt(PREF_SOC_CLOUD_PREFIX + key, it) }
            }
            runCatching { editor.apply() }
            pendingCloudSocKeys.clear()
        }
    }

    private fun loadSocLocked(
        storage: SharedPreferences,
        slot: NiuDashSocSlot,
        prefix: String,
        key: String?,
    ) {
        if (key.isNullOrBlank() || slot.contains(key)) return
        val stored = runCatching { storage.getInt(prefix + key, -1) }.getOrDefault(-1)
        if (stored in 0..100) slot.remember(key, stored)
    }

    private fun clearCloudSocLocked() {
        cloudLastSoc.clear()
        pendingCloudSocKeys.clear()
    }

    private fun cloudKeyForCredential(credential: Any?, normalizedMac: () -> String?): String? {
        if (credential == null) return null
        synchronized(credentialCacheLock) {
            if (cachedCredentialRef?.get() === credential) return cachedCloudKey
        }
        val key = normalizedMac()?.takeIf { it.isNotBlank() }?.let(::niuDashCloudKey)
        synchronized(credentialCacheLock) {
            cachedCredentialRef = WeakReference(credential)
            cachedCloudKey = key
        }
        return key
    }

    private fun rememberCloudSoc(attempt: NiuDashCloud.Attempt, cloudKey: String?, soc: Int?) {
        val valid = niuDashValidSoc(soc) ?: return
        if (cloudKey.isNullOrBlank()) return
        synchronized(lock) {
            if (attempt.generation != NiuDashCloud.currentGeneration) return
            rememberSocLocked(
                storage = prefs,
                slot = cloudLastSoc,
                pending = pendingCloudSocKeys,
                prefix = PREF_SOC_CLOUD_PREFIX,
                key = cloudKey,
                soc = valid,
            )
        }
    }

    private fun windowForLocked(key: String, storage: SharedPreferences): NiuDashWindow {
        windows[key]?.let { return it }
        val loaded = runCatching { decodeNiuDashWindow(storage.getString(PREF_PREFIX + key, null)) }
            .getOrDefault(NiuDashWindow())
        windows[key] = loaded
        while (windows.size > MAX_CACHED_WINDOWS) {
            val oldest = windows.entries.iterator().next().key
            if (oldest == key) break
            windows.remove(oldest)
        }
        return loaded
    }

    private fun persistWindowLocked(storage: SharedPreferences, key: String, window: NiuDashWindow, now: Long) {
        val encoded = encodeNiuDashWindow(window)
        storage.edit().putString(PREF_PREFIX + key, encoded).apply()
        dirtyKeys.remove(key)
        lastPersistByKey[key] = now
    }

    private fun flushDirtyLocked(storage: SharedPreferences, now: Long) {
        val key = tracker.boardKey ?: return
        if (key !in dirtyKeys) return
        persistWindowLocked(storage, key, tracker.window, now)
    }

    private fun maybePersistLocked(
        storage: SharedPreferences,
        key: String,
        step: NiuDashEnergyStep,
        now: Long,
    ) {
        if (!step.changed) return
        val last = lastPersistByKey[key] ?: 0L
        val due = step.kmClosed || last == 0L || now < last ||
            now - last >= NIU_DASH_PERSIST_INTERVAL_MS
        if (due) persistWindowLocked(storage, key, tracker.window, now)
    }

    private fun launchCloudAttempt(attempt: NiuDashCloud.Attempt, cloudKey: String?) {
        val worker = Runnable {
            val result: Result<NiuKqiBatteryInfo> = try {
                NiuKqiCloud.fetchBatteryInfo(attempt.session, attempt.sn)
            } catch (_: Throwable) {
                Result.failure(NiuKqiCloudError("车辆云端数据读取失败"))
            }
            NiuDashCloud.finish(attempt, result, SystemClock.elapsedRealtime())
            if (result.isSuccess) rememberCloudSoc(attempt, cloudKey, result.getOrNull()?.soc)
        }
        try {
            Thread(worker, "niu-dash-cloud").apply {
                isDaemon = true
                start()
            }
        } catch (_: Throwable) {
            val failure: Result<NiuKqiBatteryInfo> = Result.failure(NiuKqiCloudError("车辆云端数据读取失败"))
            NiuDashCloud.finish(attempt, failure, SystemClock.elapsedRealtime())
        }
    }

    private fun launchWheelAttempt(attempt: NiuDashCloud.Attempt) {
        val worker = Runnable {
            val result: Result<NiuKqiWheelInfo> = try {
                NiuKqiCloud.fetchWheelInfo(attempt.session, attempt.sn)
            } catch (_: Throwable) {
                Result.failure(NiuKqiCloudError("车辆云端数据读取失败"))
            }
            NiuDashCloud.finishWheels(attempt, result, SystemClock.elapsedRealtime())
        }
        try {
            Thread(worker, "niu-dash-wheel").apply {
                isDaemon = true
                start()
            }
        } catch (_: Throwable) {
            val failure: Result<NiuKqiWheelInfo> = Result.failure(NiuKqiCloudError("车辆云端数据读取失败"))
            NiuDashCloud.finishWheels(attempt, failure, SystemClock.elapsedRealtime())
        }
    }

    /** Explicit user refresh: bypasses the automatic interval but coalesces/debounces. */
    fun requestCloudRefresh(context: Context? = null) {
        val now = SystemClock.elapsedRealtime()
        val wallNow = System.currentTimeMillis()
        val credential = runCatching { NiuKqiCredentialVault.current() }.getOrNull()
        val label = credential?.vehicleLabel
        val cloudKey = cloudKeyForCredential(credential) { credential?.normalizedMac }
        val options = context?.let { NiuDashPrefs.load(it.applicationContext ?: it) }
        val batteryRequested = if (options != null) niuDashCloudRequested(options) else true
        val wheelRequested = options?.let(::niuDashWheelRequested) ?: false
        val view = NiuDashCloud.view(
            now, visible = true, credentialLabel = label, refresh = true,
            batteryRequested = batteryRequested, wheelRequested = wheelRequested,
            wallNowMs = wallNow,
        )
        view.attempt?.let { launchCloudAttempt(it, cloudKey) }
        view.wheelAttempt?.let { launchWheelAttempt(it) }
    }

    /**
     * Cheap synchronous snapshot for preview and live projections. Any cloud refresh is only
     * triggered here while active, runs off the caller thread, and is throttled/singleflight.
     */
    fun read(context: Context, stats: NiuRideStats, options: NiuDashOptions): NiuDashValues {
        val now = SystemClock.elapsedRealtime()
        val wallNow = System.currentTimeMillis()
        NiuWeatherFixCache.record(stats, now)
        val appContext = context.applicationContext ?: context
        val batteryRequested = niuDashCloudRequested(options)
        val wheelRequested = niuDashWheelRequested(options)
        val cloudRequested = batteryRequested || wheelRequested
        // Read the vault once outside all dashboard/cloud locks; identity is only ever hashed.
        val credential = if (cloudRequested) {
            runCatching { NiuKqiCredentialVault.current() }.getOrNull()
        } else {
            null
        }
        val credentialLabel = credential?.vehicleLabel
        val cloudKey = cloudKeyForCredential(credential) { credential?.normalizedMac }
        var cloudAttempt: NiuDashCloud.Attempt? = null
        var wheelAttempt: NiuDashCloud.Attempt? = null
        val values = synchronized(lock) {
            val storage = ensurePrefsLocked(appContext)
            if (!bmsSelectionKnown) loadBatterySelectionLocked(appContext)
            val snapshot = bmsSnapshot?.takeIf { now - it.updatedAtMs in 0..NIU_DASH_BMS_FRESH_MS }
            if (snapshot == null && bmsSnapshot != null) bmsSnapshot = null
            var whPerKm: Double? = null
            var localRange: Int? = null
            if (snapshot != null) {
                if (tracker.boardKey != snapshot.boardKey) {
                    flushDirtyLocked(storage, now)
                    tracker.selectBoard(snapshot.boardKey, windowForLocked(snapshot.boardKey, storage))
                }
                val step = tracker.sample(now, stats, fresh = true, dischargePowerW = snapshot.powerW)
                if (step.changed) dirtyKeys.add(snapshot.boardKey)
                maybePersistLocked(storage, snapshot.boardKey, step, now)
                whPerKm = tracker.window.whPerKm()
                localRange = niuDashLocalRangeKm(whPerKm, snapshot.remaining, snapshot.volts)
            } else {
                tracker.sample(now, stats, fresh = false, dischargePowerW = null)
            }

            val mask = options.effectiveMask
            val socVisible = mask and NIU_DASH_MASK_SOC != 0
            val rangeVisible = mask and NIU_DASH_MASK_RANGE != 0
            val cloudVisible = cloudRequested

            // Explicit bind/invalidate bumps the cloud generation even before the next view.
            val generationNow = NiuDashCloud.currentGeneration
            val previousGeneration = cloudSlotGeneration
            if (previousGeneration == null) {
                cloudSlotGeneration = generationNow
            } else if (previousGeneration != generationNow) {
                clearCloudSocLocked()
                cloudSlotGeneration = generationNow
            }

            var cloudInfo: NiuKqiBatteryInfo? = null
            var cloudNote = ""
            var cloudFallbackSoc: Int? = null
            var wheelInfo: NiuKqiWheelInfo? = null
            var wheelNote = ""
            if (cloudVisible) {
                val view = NiuDashCloud.view(
                    now, visible = true, credentialLabel = credentialLabel,
                    batteryRequested = batteryRequested, wheelRequested = wheelRequested,
                    wallNowMs = wallNow,
                )
                val viewInvalidated = view.generation != cloudSlotGeneration
                if (viewInvalidated) {
                    clearCloudSocLocked()
                    cloudSlotGeneration = view.generation
                }
                if (batteryRequested) {
                    cloudInfo = view.info
                    cloudNote = niuCloudNoteForSelection(
                        baseNote = view.note,
                        info = view.info,
                        socRequested = socVisible && options.cloudSoc,
                        rangeRequested = rangeVisible && options.cloudRange,
                    )
                }
                cloudAttempt = view.attempt
                if (wheelRequested) {
                    wheelInfo = view.wheelInfo
                    wheelNote = niuWheelNoteForSelection(
                        baseNote = view.wheelNote,
                        info = view.wheelInfo,
                        pressureRequested = options.wheelPressure,
                        temperatureRequested = options.wheelTemperature,
                        nowMs = wallNow,
                    )
                }
                wheelAttempt = view.wheelAttempt

                if (batteryRequested && !viewInvalidated &&
                    niuDashValidSoc(cloudInfo?.soc) == null &&
                    cloudKey != null
                ) {
                    loadSocLocked(storage, cloudLastSoc, PREF_SOC_CLOUD_PREFIX, cloudKey)
                    cloudFallbackSoc = cloudLastSoc.last(cloudKey)
                }
            }

            val selectedBmsKey = bmsSelectedKey
            val bmsAvailable = selectedBmsKey != null && snapshot?.boardKey == selectedBmsKey
            val freshBmsSoc = niuDashValidSoc(snapshot?.soc?.takeIf { bmsAvailable })
            var bmsFallbackSoc: Int? = null
            if (socVisible && !options.cloudSoc && selectedBmsKey != null && freshBmsSoc == null) {
                loadSocLocked(storage, bmsLastSoc, PREF_SOC_BMS_PREFIX, selectedBmsKey)
                bmsFallbackSoc = bmsLastSoc.last(selectedBmsKey)
            }

            val fresh = snapshot != null
            val built = niuDashBuildValues(
                mask = mask,
                cloudSoc = options.cloudSoc,
                cloudRange = options.cloudRange,
                bmsFresh = fresh,
                bmsSoc = if (bmsAvailable) snapshot?.soc else null,
                bmsAmps = snapshot?.amps,
                bmsResistanceMOhm = snapshot?.resistanceMOhm,
                bmsDeltaMV = snapshot?.deltaMV,
                localWhKm = whPerKm,
                localRangeKm = localRange,
                cloud = cloudInfo,
                cloudNote = cloudNote,
            )
            val resolved = niuDashResolveSoc(
                mask = mask,
                cloudSoc = options.cloudSoc,
                freshSoc = built.soc,
                cloudLastKnown = cloudFallbackSoc,
                bmsLastKnown = bmsFallbackSoc,
            )
            val wheelState = NiuKqiCloud.wheelDisplayState(
                info = wheelInfo,
                pressureRequested = options.wheelPressure,
                temperatureRequested = options.wheelTemperature,
                nowMs = wallNow,
            )
            built.copy(
                soc = resolved.soc,
                socIsLastKnown = resolved.isLastKnown && resolved.soc != null,
                frontPressureBar = if (options.wheelPressure) wheelState.frontPressureBar else null,
                backPressureBar = if (options.wheelPressure) wheelState.backPressureBar else null,
                frontTemperatureC = if (options.wheelTemperature) wheelState.frontTemperatureC else null,
                backTemperatureC = if (options.wheelTemperature) wheelState.backTemperatureC else null,
                frontWheelHistorical = if (options.wheelPressure || options.wheelTemperature)
                    wheelState.frontHistorical else false,
                backWheelHistorical = if (options.wheelPressure || options.wheelTemperature)
                    wheelState.backHistorical else false,
                wheelNote = if (wheelRequested) wheelNote else "",
            )
        }
        cloudAttempt?.let { launchCloudAttempt(it, cloudKey) }
        wheelAttempt?.let { launchWheelAttempt(it) }
        return values
    }
}
