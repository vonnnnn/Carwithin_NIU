package com.example.carwithin

import org.json.JSONArray
import org.json.JSONObject
import java.io.InputStream
import java.io.StringReader
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.nio.ByteBuffer
import java.nio.charset.Charset
import java.nio.charset.CodingErrorAction
import java.util.Locale
import kotlin.math.roundToInt
import javax.xml.parsers.DocumentBuilderFactory
import org.xml.sax.InputSource

internal data class NiuGeoPoint(val latitude: Double, val longitude: Double) {
    val isValid: Boolean get() = latitude.isFinite() && longitude.isFinite() &&
        latitude in -90.0..90.0 && longitude in -180.0..180.0
}

internal const val NIU_EARTH_RADIUS_M = 6_371_008.8
internal const val NIU_FIX_MAX_AGE_MS = 5_000L
internal const val NIU_FIX_MAX_ACCURACY_M = 50f
internal const val NIU_MAX_IMPLIED_SPEED_MPS = 40.0
internal const val NIU_MAP_LAST_FIX_MAX_AGE_MS = 24 * 60 * 60 * 1000L
internal const val NIU_OFF_ROUTE_METERS = 40.0
internal const val NIU_NAV_VIEW_METERS = 300.0
internal const val NIU_MOVING_SPEED_KMH = 2.0

internal enum class NiuManeuver {
    STRAIGHT,
    CONTINUE_STRAIGHT,
    LEFT,
    SLIGHT_LEFT,
    LEFT_BACK,
    RIGHT,
    SLIGHT_RIGHT,
    RIGHT_BACK,
    UTURN,
    RIGHT_UTURN,
    ENTER_ROUNDABOUT,
    EXIT_ROUNDABOUT,
    ROUNDABOUT_LEFT,
    ROUNDABOUT_RIGHT,
    ROUNDABOUT_STRAIGHT,
    ROUNDABOUT_UTURN,
    ENTER_ROUNDABOUT_LEFT,
    EXIT_ROUNDABOUT_LEFT,
    ARRIVE,
    ;

    val isArrival: Boolean get() = this == ARRIVE
}

/**
 * Classifies explicit maneuvers for the local map HUD and voice guidance from the same
 * complete instruction parser used by the Bluetooth instrument navigation prompt.
 */
internal fun niuManeuverFor(instruction: String?): NiuManeuver? =
    when (niuNavigationTurnForInstruction(instruction)?.code) {
        0, 10, 13, 14, 15 -> NiuManeuver.ARRIVE
        1, 16, 17 -> NiuManeuver.STRAIGHT
        19 -> NiuManeuver.CONTINUE_STRAIGHT
        2 -> NiuManeuver.LEFT
        4 -> NiuManeuver.SLIGHT_LEFT
        6 -> NiuManeuver.LEFT_BACK
        3 -> NiuManeuver.RIGHT
        5 -> NiuManeuver.SLIGHT_RIGHT
        7 -> NiuManeuver.RIGHT_BACK
        8 -> NiuManeuver.UTURN
        26 -> NiuManeuver.RIGHT_UTURN
        11 -> NiuManeuver.ENTER_ROUNDABOUT
        24 -> NiuManeuver.ENTER_ROUNDABOUT_LEFT
        12 -> NiuManeuver.EXIT_ROUNDABOUT
        25 -> NiuManeuver.EXIT_ROUNDABOUT_LEFT
        20, 27 -> NiuManeuver.ROUNDABOUT_LEFT
        21, 28 -> NiuManeuver.ROUNDABOUT_RIGHT
        22, 29 -> NiuManeuver.ROUNDABOUT_STRAIGHT
        23, 30 -> NiuManeuver.ROUNDABOUT_UTURN
        else -> null
    }

/**
 * Maps local route instruction text to the official NIU instrument naviType (field 100026).
 * Covers the complete official AMap iconType -> naviType table (0–8, 10–17, 19–30, 99).
 * Returns null when the text has no explicit maneuver; callers fall back to straight (1).
 */
internal fun niuNavigationTurnForInstruction(instruction: String?): NiuNavigationTurn? {
    val raw = instruction?.trim().orEmpty()
    if (raw.isEmpty()) return null
    val lower = raw.lowercase(Locale.ROOT)
    fun has(vararg keys: String): Boolean = keys.any { key ->
        if (key.any { it.code > 0x7F }) raw.contains(key) else lower.contains(key)
    }
    if (has("环岛", "roundabout", "traffic circle", "rotary")) {
        if (has("掉头", "调头", "u-turn", "uturn", "turn around")) return NiuNavigationTurn.ROUNDABOUT_UTURN
        if (has("驶出", "出口", "离开", "exit", "leave")) {
            if (has("左侧", "左")) return NiuNavigationTurn.EXIT_ROUNDABOUT_LEFT
            return NiuNavigationTurn.EXIT_ROUNDABOUT
        }
        if (has("进入", "enter")) {
            if (has("左侧", "左")) return NiuNavigationTurn.ENTER_ROUNDABOUT_LEFT
            return NiuNavigationTurn.ENTER_ROUNDABOUT
        }
        if (has("左转", "向左", "左侧", "left")) return NiuNavigationTurn.ROUNDABOUT_LEFT
        if (has("右转", "向右", "右侧", "right")) return NiuNavigationTurn.ROUNDABOUT_RIGHT
        if (has("直行", "直走", "straight")) return NiuNavigationTurn.ROUNDABOUT_STRAIGHT
        return NiuNavigationTurn.ENTER_ROUNDABOUT
    }
    if (has("途经点", "halfway point", "waypoint")) return NiuNavigationTurn.WAYPOINT
    if (has("服务区", "service area", "rest area")) return NiuNavigationTurn.SERVICE_AREA
    if (has("收费站", "toll")) return NiuNavigationTurn.TOLLGATE
    if (has("人行横道", "斑马线", "crosswalk")) return NiuNavigationTurn.CROSSWALK
    if (has("隧道", "tunnel")) return NiuNavigationTurn.TUNNEL
    // A street name after a turn can include “终点” or “Destination”.
    val ontoRoad = has("转进入", "转入", "驶入", "转至", " onto ")
    if (has("到达", "抵达", "目的地就在", "arrive", "arrival", "on your left", "on your right") ||
        (!ontoRoad && has("目的地", "终点", "destination"))) return NiuNavigationTurn.ARRIVE
    if (has("右转掉头", "向右掉头", "右后掉头", "right and turn round", "turn right and turn round")) {
        return NiuNavigationTurn.RIGHT_UTURN
    }
    if (has("掉头", "调头", "u-turn", "uturn", "turn around")) return NiuNavigationTurn.UTURN
    if (has("左后方", "向左后方", "向左后", "左后", "left rear", "rear left", "back left")) {
        return NiuNavigationTurn.LEFT_BACK
    }
    if (has("右后方", "向右后方", "向右后", "右后", "right rear", "rear right", "back right")) {
        return NiuNavigationTurn.RIGHT_BACK
    }
    if (has("左前方", "向左前方", "左前", "靠左", "偏左", "keep left", "slight left", "bear left",
            "left front", "left lane", "left ramp", "ramp on the left", "exit on the left")) {
        return NiuNavigationTurn.SLIGHT_LEFT
    }
    if (has("右前方", "向右前方", "右前", "靠右", "偏右", "keep right", "slight right", "bear right",
            "right front", "right lane", "right ramp", "ramp on the right", "exit on the right")) {
        return NiuNavigationTurn.SLIGHT_RIGHT
    }
    if (has("左转", "向左", "左侧", "turn left", "left turn", "take the left")) return NiuNavigationTurn.LEFT
    if (has("右转", "向右", "右侧", "turn right", "right turn", "take the right")) return NiuNavigationTurn.RIGHT
    if (has("继续直行", "保持直行", "沿当前道路直行", "continue straight", "keep straight", "stay straight")) {
        return NiuNavigationTurn.CONTINUE_STRAIGHT
    }
    if (has("直行", "直走", "向前", "straight", "continue", "head ", "go forward")) {
        return NiuNavigationTurn.STRAIGHT
    }
    return null
}

internal data class NiuLocalOffsetMeters(val east: Double, val north: Double)

internal fun niuLocalOffsetMeters(origin: NiuGeoPoint, point: NiuGeoPoint): NiuLocalOffsetMeters {
    val mPerDegLat = 111_132.0
    val mPerDegLon = 111_320.0 * kotlin.math.cos(Math.toRadians(origin.latitude))
    return NiuLocalOffsetMeters(
        (point.longitude - origin.longitude) * mPerDegLon,
        (point.latitude - origin.latitude) * mPerDegLat,
    )
}

internal fun niuNavigationHeadingDeg(stats: NiuRideStats, headingDeg: Double?, follow: NiuRouteFollow?): Double? {
    if (!stats.hasRecentFix) return null
    val speed = stats.speedKmh
    val moving = speed != null && speed.isFinite() && speed >= NIU_MOVING_SPEED_KMH
    if (moving && headingDeg != null && headingDeg.isFinite()) {
        return ((headingDeg % 360.0) + 360.0) % 360.0
    }
    return follow?.segmentBearingDeg
}

internal fun niuFormatDistance(meters: Double): String =
    if (meters.isFinite() && meters >= 1000.0) String.format(Locale.ROOT, "%.1f km", meters / 1000.0)
    else String.format(Locale.ROOT, "%.0f m", meters.coerceAtLeast(0.0))

internal fun niuTurnDistance(meters: Double): String =
    if (meters >= 1000) NiuLoc.template("{1} 公里", String.format(Locale.ROOT, "%.1f", meters / 1000))
    else meters.roundToInt().toString() + NiuLoc.tr(" 米")

internal fun niuFormatMinutes(seconds: Int): String {
    val safe = seconds.coerceAtLeast(0)
    return if (safe >= 3600) NiuLoc.template("{1} 小时 {2} 分钟", safe / 3600, (safe % 3600) / 60)
    else NiuLoc.template("{1} 分钟", ((safe + 59) / 60).coerceAtLeast(1))
}

internal fun niuEtaClock(nowMs: Long, remainingSeconds: Int, timeZone: java.util.TimeZone = java.util.TimeZone.getDefault()): String {
    val format = java.text.SimpleDateFormat("HH:mm", Locale.ROOT)
    format.timeZone = timeZone
    return format.format(java.util.Date(nowMs + remainingSeconds.coerceAtLeast(0) * 1000L))
}

internal fun niuDistanceMeters(a: NiuGeoPoint, b: NiuGeoPoint): Double {
    val lat1 = Math.toRadians(a.latitude)
    val lat2 = Math.toRadians(b.latitude)
    val dLat = lat2 - lat1
    val dLon = Math.toRadians(b.longitude - a.longitude)
    val h = kotlin.math.sin(dLat / 2) * kotlin.math.sin(dLat / 2) +
        kotlin.math.cos(lat1) * kotlin.math.cos(lat2) *
        kotlin.math.sin(dLon / 2) * kotlin.math.sin(dLon / 2)
    return 2 * NIU_EARTH_RADIUS_M * kotlin.math.asin(kotlin.math.sqrt(h.coerceIn(0.0, 1.0)))
}

internal fun niuBearingDegrees(a: NiuGeoPoint, b: NiuGeoPoint): Double {
    val lat1 = Math.toRadians(a.latitude)
    val lat2 = Math.toRadians(b.latitude)
    val dLon = Math.toRadians(b.longitude - a.longitude)
    val y = kotlin.math.sin(dLon) * kotlin.math.cos(lat2)
    val x = kotlin.math.cos(lat1) * kotlin.math.sin(lat2) -
        kotlin.math.sin(lat1) * kotlin.math.cos(lat2) * kotlin.math.cos(dLon)
    return (Math.toDegrees(kotlin.math.atan2(y, x)) + 360.0) % 360.0
}

/** Raw LocationManager observation. All values come from a real location update. */
internal data class NiuRawFix(
    val latitude: Double,
    val longitude: Double,
    val accuracyMeters: Float,
    val elapsedRealtimeMs: Long,
    val speedMps: Double?,
    val bearingDeg: Double?,
    val hasSpeed: Boolean,
)

internal data class NiuRideStats(
    val speedKmh: Double? = null,
    val tripMeters: Double = 0.0,
    val elapsedMs: Long = 0L,
    val accuracyMeters: Float? = null,
    val hasRecentFix: Boolean = false,
    val fixAgeMs: Long? = null,
    val position: NiuGeoPoint? = null,
    val pointsTracked: Int = 0,
    // Display only. A stale point must never become a live routing, ETA or weather sample.
    val lastMapPosition: NiuGeoPoint? = null,
) {
    val mapPosition: NiuGeoPoint?
        get() = (if (hasRecentFix) position else lastMapPosition)?.takeIf { it.isValid }
}

internal fun niuFixIsValid(
    fix: NiuRawFix,
    nowElapsedMs: Long,
    maxAgeMs: Long = NIU_FIX_MAX_AGE_MS,
    maxAccuracyMeters: Float = NIU_FIX_MAX_ACCURACY_M,
): Boolean {
    if (!fix.latitude.isFinite() || !fix.longitude.isFinite()) return false
    if (fix.latitude !in -90.0..90.0 || fix.longitude !in -180.0..180.0) return false
    if (!fix.accuracyMeters.isFinite() || fix.accuracyMeters <= 0f || fix.accuracyMeters > maxAccuracyMeters) return false
    val age = nowElapsedMs - fix.elapsedRealtimeMs
    return age in 0..maxAgeMs
}

/** Accumulates only valid recent fixes; no mock data or fabricated values. */
internal class NiuRideAccumulator {
    private var last: NiuRawFix? = null
    private var mapSeed: NiuRawFix? = null

    fun seedMap(fix: NiuRawFix, nowElapsedMs: Long) {
        if (niuFixIsValid(fix, nowElapsedMs, maxAgeMs = NIU_MAP_LAST_FIX_MAX_AGE_MS) &&
            fix.elapsedRealtimeMs > (mapSeed?.elapsedRealtimeMs ?: -1L)) mapSeed = fix
    }
    private var startedAtMs = 0L
    private var started = false
    private var distanceMeters = 0.0
    private var derivedSpeedKmh: Double? = null
    private var tracked = 0

    fun reset() {
        last = null
        mapSeed = null
        started = false
        startedAtMs = 0L
        distanceMeters = 0.0
        derivedSpeedKmh = null
        tracked = 0
    }

    fun offer(raw: NiuRawFix, nowElapsedMs: Long): NiuRideStats {
        if (!niuFixIsValid(raw, nowElapsedMs)) return snapshot(nowElapsedMs)
        val previous = last
        if (previous != null) {
            val dt = (raw.elapsedRealtimeMs - previous.elapsedRealtimeMs) / 1000.0
            if (dt <= 0) return snapshot(nowElapsedMs)
            if (dt <= 15.0) {
                val d = niuDistanceMeters(
                    NiuGeoPoint(previous.latitude, previous.longitude),
                    NiuGeoPoint(raw.latitude, raw.longitude),
                )
                // Allow both fixes' accuracy radii, but reject impossible position jumps.
                if (d > NIU_MAX_IMPLIED_SPEED_MPS * dt + raw.accuracyMeters + previous.accuracyMeters) {
                    return snapshot(nowElapsedMs)
                }
                val implied = d / dt
                if (dt >= 0.05 && implied <= NIU_MAX_IMPLIED_SPEED_MPS && d.isFinite()) {
                    distanceMeters += d
                    if (implied * 3.6 <= 120.0) derivedSpeedKmh = implied * 3.6
                }
            }
        }
        if (!started) {
            started = true
            startedAtMs = raw.elapsedRealtimeMs
        }
        last = raw
        tracked++
        return snapshot(nowElapsedMs)
    }

    fun snapshot(nowElapsedMs: Long): NiuRideStats {
        val fix = last
        val age = fix?.let { nowElapsedMs - it.elapsedRealtimeMs }
        val recent = fix != null && age != null && age in 0..NIU_FIX_MAX_AGE_MS
        val speed = if (recent && fix != null) {
            if (fix.hasSpeed && fix.speedMps != null && fix.speedMps.isFinite() && fix.speedMps >= 0.0) {
                (fix.speedMps * 3.6).takeIf { it <= 120.0 }
            } else derivedSpeedKmh
        } else null
        return NiuRideStats(
            speedKmh = speed,
            tripMeters = if (started) distanceMeters else 0.0,
            elapsedMs = if (started) (nowElapsedMs - startedAtMs).coerceAtLeast(0L) else 0L,
            accuracyMeters = if (recent) fix?.accuracyMeters else null,
            hasRecentFix = recent,
            fixAgeMs = if (fix != null && age != null && age >= 0) age else null,
            position = if (recent && fix != null) NiuGeoPoint(fix.latitude, fix.longitude) else null,
            pointsTracked = tracked,
            lastMapPosition = if (recent) null else (fix ?: mapSeed)
                ?.takeIf { niuFixIsValid(it, nowElapsedMs, maxAgeMs = NIU_MAP_LAST_FIX_MAX_AGE_MS) }
                ?.let { NiuGeoPoint(it.latitude, it.longitude) },
        )
    }
}

// Parse static lengths once per step. A turn after riding a distance belongs at
// the end of the polyline. Keep the original instruction for route details.
private val niuStepLength = Regex(
    """(?:约\s*)?[0-9]+(?:\.[0-9]+)?\s*(?:公里|千米|米|km|m)\s*(?:后)?[\s，,、]*(?=左转|右转|向左|向右|靠左|靠右|左前方|右前方|掉头|调头|直行|到达|抵达|进入|$)""",
)
private val niuTravelVerbs = listOf("骑行", "行驶", "步行", "直行", "前行", "行进", "前方")

internal data class NiuRouteStep(
    val instruction: String,
    val startDistanceMeters: Double,
    val endDistanceMeters: Double,
    /** AMap step road name when supplied; blank for offline GPX or unnamed steps. */
    val roadName: String = "",
) {
    val cueText: String
    val approach: String
    val maneuverMeters: Double
    init {
        val original = instruction.trim()
        val length = niuStepLength.find(original)
        if (length == null) {
            cueText = original
            approach = ""
            maneuverMeters = startDistanceMeters
        } else {
            val lead = original.substring(0, length.range.first).trim()
            val action = original.substring(length.range.last + 1)
            val atEnd = action.isNotEmpty() && (lead.isEmpty() || niuTravelVerbs.any { lead.endsWith(it) })
            approach = if (atEnd && lead.startsWith("沿")) lead else ""
            cueText = if (atEnd) action else (lead + action).trim(' ', '，', ',', '、')
            maneuverMeters = if (atEnd) endDistanceMeters else startDistanceMeters
        }
    }
}

/** Explicit route mode chosen by the user; never inferred from the vehicle or account. */
internal enum class NiuRideVehicleMode(val title: String, val apiPath: String, val routeLabel: String) {
    BICYCLE("自行车", "bicycling", "高德自行车路线"),
    ELECTRIC_BICYCLE("电动自行车", "electrobike", "高德电动自行车路线"),
    MOTORCYCLE("摩托车（含电摩）", "motor", "高德摩托车路线");

    companion object {
        /** Backwards compatible default for existing installs and unknown stored values. */
        fun fromStored(raw: String?): NiuRideVehicleMode =
            entries.firstOrNull { it.name == raw } ?: BICYCLE
    }
}

internal enum class NiuMapAppearanceMode(val storedValue: String, val title: String) {
    AUTO("auto", "自动"),
    DAY("day", "日间"),
    NIGHT("night", "夜间");

    fun isNight(systemDark: Boolean): Boolean = when (this) {
        AUTO -> systemDark
        DAY -> false
        NIGHT -> true
    }

    companion object {
        fun fromStored(raw: String?): NiuMapAppearanceMode {
            val normalized = raw?.trim()?.lowercase(Locale.ROOT)
            return entries.firstOrNull { it.storedValue == normalized } ?: AUTO
        }
    }
}

internal fun niuMapAppearanceFromStored(raw: String?): NiuMapAppearanceMode =
    NiuMapAppearanceMode.fromStored(raw)

internal fun niuMapAppearanceStoredValue(mode: NiuMapAppearanceMode): String = mode.storedValue

internal fun niuMapAppearanceIsNight(mode: NiuMapAppearanceMode, systemDark: Boolean): Boolean =
    mode.isNight(systemDark)

internal class NiuRoute(
    val points: List<NiuGeoPoint>,
    val steps: List<NiuRouteStep> = emptyList(),
    val label: String,
    val mapLabel: String,
    val attribution: String,
    /** Non-null only for online AMap routes; null marks a GPX offline route. */
    val vehicleMode: NiuRideVehicleMode? = null,
    val durationSeconds: Int? = null,
    val restrictionNote: String? = null,
    val viaRoad: String? = null,
) {
    val cumulativeMeters: DoubleArray = DoubleArray(points.size).also { values ->
        for (i in 1 until points.size) {
            values[i] = values[i - 1] + niuDistanceMeters(points[i - 1], points[i])
        }
    }
    val totalMeters: Double get() = cumulativeMeters.lastOrNull() ?: 0.0
    val hasTurnInstructions: Boolean get() = steps.any { it.instruction.isNotBlank() }
}

internal data class NiuRouteFollow(
    val matchedPoint: NiuGeoPoint,
    val progressMeters: Double,
    val totalMeters: Double,
    val remainingMeters: Double,
    val offRoute: Boolean,
    val distanceFromRouteMeters: Double,
    val progressFraction: Float,
    val nextInstruction: String?,
    val nextStepRemainingMeters: Double?,
    val nextManeuver: NiuManeuver? = null,
    val nextStepIndex: Int? = null,
    val segmentBearingDeg: Double? = null,
    val approach: String = "",
) {
    val guidanceText: String? get() {
        if (offRoute || nextStepRemainingMeters == null || nextInstruction.isNullOrBlank()) return null
        val prefix = if (approach.isEmpty()) "" else approach + "，"
        return prefix + niuTurnDistance(nextStepRemainingMeters) + NiuLoc.tr("后") + nextInstruction
    }
}

/** Display-only progress anchor retained across successful automatic route changes. */
internal data class NiuNavigationProgressAnchor(
    val baseFraction: Double,
    val startFraction: Double,
)

internal data class NiuNavigationProgressState(
    val anchor: NiuNavigationProgressAnchor? = null,
    val lastDisplayedFraction: Double? = null,
) {
    private val previous: Double
        get() = lastDisplayedFraction?.takeIf { it.isFinite() }?.coerceIn(0.0, 1.0) ?: 0.0

    /** Invalid, off-route or regressing samples keep the last displayed fraction. */
    fun displayedFraction(rawFraction: Double?, onRoute: Boolean): Double {
        val previous = previous
        if (!onRoute || rawFraction == null || !rawFraction.isFinite()) return previous
        return maxOf(previous, map(rawFraction, anchor))
    }

    fun accept(rawFraction: Double?, onRoute: Boolean): NiuNavigationProgressState =
        copy(lastDisplayedFraction = displayedFraction(rawFraction, onRoute))

    /** Installs a new leg anchor on a successful automatic reroute without a displayed jump. */
    fun installAutoReplanAnchor(
        previousDisplayedFraction: Double? = null,
        replacementStartFraction: Double? = null,
    ): NiuNavigationProgressState {
        val requested = previousDisplayedFraction?.takeIf { it.isFinite() }?.coerceIn(0.0, 1.0)
        val base = maxOf(previous, requested ?: previous)
        val start = replacementStartFraction?.takeIf { it.isFinite() }?.coerceIn(0.0, 1.0) ?: 0.0
        return NiuNavigationProgressState(
            anchor = NiuNavigationProgressAnchor(base, start),
            lastDisplayedFraction = base,
        )
    }

    companion object {
        private const val EPSILON = 1e-9

        private fun clamp(value: Double): Double = value.coerceIn(0.0, 1.0)

        private fun map(rawFraction: Double, anchor: NiuNavigationProgressAnchor?): Double {
            val raw = clamp(rawFraction)
            if (anchor == null) return raw
            val base = if (anchor.baseFraction.isFinite()) clamp(anchor.baseFraction) else 0.0
            val start = if (anchor.startFraction.isFinite()) clamp(anchor.startFraction) else 0.0
            val span = 1.0 - start
            if (span <= EPSILON) return if (raw >= 1.0) 1.0 else base
            val normalized = ((raw - start) / span).coerceIn(0.0, 1.0)
            return (base + normalized * (1.0 - base)).coerceIn(0.0, 1.0)
        }
    }
}

/** Trim only the visible polyline, keeping the matched point inside its current segment. */
internal fun NiuRoute.remainingPolyline(follow: NiuRouteFollow?): List<NiuGeoPoint> {
    if (follow == null || follow.offRoute || follow.progressMeters <= 0.0) return points
    val next = cumulativeMeters.indexOfFirst { it > follow.progressMeters }
    if (next < 0) return listOf(points.last())
    return listOf(follow.matchedPoint) + points.subList(next, points.size)
}

internal fun niuFollowRoute(
    route: NiuRoute?,
    position: NiuGeoPoint?,
    offRouteThresholdMeters: Double = NIU_OFF_ROUTE_METERS,
    previousProgressMeters: Double? = null,
): NiuRouteFollow? {
    if (route == null || position == null || route.points.size < 2) return null
    var bestDistance = Double.MAX_VALUE
    var bestPoint = route.points.first()
    var bestProgress = 0.0
    var bestBearing: Double? = null
    fun scan(forwardOnly: Boolean) {
        for (i in 0 until route.points.size - 1) {
            if (forwardOnly && previousProgressMeters != null &&
                route.cumulativeMeters[i + 1] + 25.0 < previousProgressMeters) continue
            val a = route.points[i]
            val b = route.points[i + 1]
            val latRad = Math.toRadians((a.latitude + b.latitude) / 2.0)
            val mPerDegLat = 111_132.0
            val mPerDegLon = 111_320.0 * kotlin.math.cos(latRad)
            val bx = (b.longitude - a.longitude) * mPerDegLon
            val by = (b.latitude - a.latitude) * mPerDegLat
            val px = (position.longitude - a.longitude) * mPerDegLon
            val py = (position.latitude - a.latitude) * mPerDegLat
            val len2 = bx * bx + by * by
            val t = if (len2 <= 1e-9) 0.0 else ((px * bx + py * by) / len2).coerceIn(0.0, 1.0)
            val dx = px - bx * t
            val dy = py - by * t
            val distance = kotlin.math.sqrt(dx * dx + dy * dy)
            if (distance < bestDistance) {
                bestDistance = distance
                bestPoint = NiuGeoPoint(
                    a.latitude + (b.latitude - a.latitude) * t,
                    a.longitude + (b.longitude - a.longitude) * t,
                )
                val segment = route.cumulativeMeters[i + 1] - route.cumulativeMeters[i]
                bestProgress = route.cumulativeMeters[i] + segment * t
                bestBearing = if (len2 > 1e-9) niuBearingDegrees(a, b) else null
            }
        }
    }
    scan(true)
    if (bestDistance == Double.MAX_VALUE) scan(false)
    if (bestBearing == null) {
        for (i in 0 until route.points.size - 1) {
            if (niuDistanceMeters(route.points[i], route.points[i + 1]) > 0.01) {
                bestBearing = niuBearingDegrees(route.points[i], route.points[i + 1]); break
            }
        }
    }
    val total = route.totalMeters
    val progress = bestProgress.coerceIn(0.0, total)
    val remaining = (total - progress).coerceAtLeast(0.0)
    // A turn at a step's start must not be announced again at its end.
    val chosen = route.steps.withIndex().firstOrNull {
        it.value.cueText.isNotBlank() && it.value.maneuverMeters > progress + 0.001
    }
    val nextInstruction = chosen?.value?.cueText
    return NiuRouteFollow(
        matchedPoint = bestPoint,
        progressMeters = progress,
        totalMeters = total,
        remainingMeters = remaining,
        offRoute = bestDistance > offRouteThresholdMeters,
        distanceFromRouteMeters = bestDistance,
        progressFraction = if (total > 0.0) (progress / total).toFloat().coerceIn(0f, 1f) else 0f,
        nextInstruction = nextInstruction,
        nextStepRemainingMeters = chosen?.value?.let { it.maneuverMeters - progress },
        approach = chosen?.value?.approach.orEmpty(),
        nextManeuver = niuManeuverFor(nextInstruction),
        nextStepIndex = chosen?.index,
        segmentBearingDeg = bestBearing,
    )
}

/** Aspect-preserving centered FIT rect in output pixels [left, top, right, bottom]. */
internal fun niuFitRect(sourceWidth: Int, sourceHeight: Int, outputWidth: Int, outputHeight: Int): FloatArray {
    require(sourceWidth > 0 && sourceHeight > 0) { "源尺寸无效" }
    val outW = outputWidth.coerceAtLeast(1).toDouble()
    val outH = outputHeight.coerceAtLeast(1).toDouble()
    val scale = kotlin.math.min(outW / sourceWidth, outH / sourceHeight)
    val drawnW = sourceWidth * scale
    val drawnH = sourceHeight * scale
    val left = (outW - drawnW) / 2.0
    val top = (outH - drawnH) / 2.0
    return floatArrayOf(left.toFloat(), top.toFloat(), (left + drawnW).toFloat(), (top + drawnH).toFloat())
}

// ------------------------------- GPX ---------------------------------

internal const val NIU_GPX_MAX_BYTES = 2 * 1024 * 1024
internal const val NIU_GPX_MAX_POINTS = 20_000

internal object NiuGpx {
    private val XML_DECLARATION_ENCODING = Regex(
        "^\\s*<\\?xml[^>]*encoding\\s*=\\s*[\"']([^\"']+)[\"']",
        RegexOption.IGNORE_CASE,
    )

    private fun decodeStrict(bytes: ByteArray, offset: Int, charset: Charset): String {
        val decoder = charset.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
        return try {
            decoder.decode(ByteBuffer.wrap(bytes, offset, bytes.size - offset)).toString()
        } catch (_: Exception) {
            throw IllegalArgumentException("GPX 文本编码无效或不受支持")
        }
    }

    /** Decodes UTF-8/UTF-16 with BOM/declaration checks and returns characters, never raw bytes. */
    internal fun decodeXml(bytes: ByteArray): String {
        require(bytes.size <= NIU_GPX_MAX_BYTES) { "GPX 文件超过 2 MiB 上限" }
        require(bytes.isNotEmpty()) { "GPX 文件为空" }
        val detected: String
        val text: String
        when {
            bytes.size >= 3 && bytes[0] == 0xEF.toByte() && bytes[1] == 0xBB.toByte() && bytes[2] == 0xBF.toByte() -> {
                detected = "UTF-8"
                text = decodeStrict(bytes, 3, Charsets.UTF_8)
            }
            bytes.size >= 2 && bytes[0] == 0xFF.toByte() && bytes[1] == 0xFE.toByte() -> {
                detected = "UTF-16LE"
                text = decodeStrict(bytes, 2, Charset.forName("UTF-16LE"))
            }
            bytes.size >= 2 && bytes[0] == 0xFE.toByte() && bytes[1] == 0xFF.toByte() -> {
                detected = "UTF-16BE"
                text = decodeStrict(bytes, 2, Charset.forName("UTF-16BE"))
            }
            bytes.size >= 4 && bytes[0] == 0x3C.toByte() && bytes[1] == 0x00.toByte() &&
                bytes[2] == 0x3F.toByte() && bytes[3] == 0x00.toByte() -> {
                detected = "UTF-16LE"
                text = decodeStrict(bytes, 0, Charset.forName("UTF-16LE"))
            }
            bytes.size >= 4 && bytes[0] == 0x00.toByte() && bytes[1] == 0x3C.toByte() &&
                bytes[2] == 0x00.toByte() && bytes[3] == 0x3F.toByte() -> {
                detected = "UTF-16BE"
                text = decodeStrict(bytes, 0, Charset.forName("UTF-16BE"))
            }
            else -> {
                detected = "UTF-8"
                text = decodeStrict(bytes, 0, Charsets.UTF_8)
            }
        }
        val markup = text.removePrefix("\uFEFF")
        val declared = XML_DECLARATION_ENCODING.find(markup)?.groupValues?.get(1)?.trim()?.lowercase(Locale.ROOT)
        if (declared != null) {
            val supported = setOf("utf-8", "utf8", "utf-16", "utf-16le", "utf-16be")
            require(declared in supported) { "GPX 仅支持 UTF-8 或 UTF-16 编码" }
            val consistent = when (detected) {
                "UTF-8" -> declared == "utf-8" || declared == "utf8"
                "UTF-16LE" -> declared == "utf-16" || declared == "utf-16le"
                "UTF-16BE" -> declared == "utf-16" || declared == "utf-16be"
                else -> false
            }
            require(consistent) { "GPX 编码声明与内容不一致" }
        }
        return markup
    }

    fun parse(bytes: ByteArray): NiuRoute {
        val markup = decodeXml(bytes)
        require(!markup.contains("<!DOCTYPE", ignoreCase = true) && !markup.contains("<!ENTITY", ignoreCase = true)) {
            "GPX 不允许 DOCTYPE 或实体声明"
        }
        val factory = DocumentBuilderFactory.newInstance().apply {
            isNamespaceAware = false
            // Avoid isXIncludeAware/setXIncludeAware: Android throw UnsupportedOperationException on some versions.
            runCatching { isExpandEntityReferences = false }
            runCatching { setFeature("http://apache.org/xml/features/disallow-doctype-decl", true) }
            runCatching { setFeature("http://xml.org/sax/features/external-general-entities", false) }
            runCatching { setFeature("http://xml.org/sax/features/external-parameter-entities", false) }
            runCatching { setFeature("http://apache.org/xml/features/nonvalidating/load-external-dtd", false) }
        }
        val doc = factory.newDocumentBuilder().parse(InputSource(StringReader(markup)))
        val nodes = doc.getElementsByTagName("*")
        val points = ArrayList<NiuGeoPoint>()
        for (i in 0 until nodes.length) {
            val element = nodes.item(i) as? org.w3c.dom.Element ?: continue
            val local = element.tagName.substringAfter(':')
            if (local != "trkpt" && local != "rtept") continue
            val lat = element.getAttribute("lat").trim().toDoubleOrNull() ?: continue
            val lon = element.getAttribute("lon").trim().toDoubleOrNull() ?: continue
            val point = NiuGeoPoint(lat, lon)
            if (!point.isValid) continue
            if (points.lastOrNull() == point) continue
            if (points.size >= NIU_GPX_MAX_POINTS) throw IllegalArgumentException("GPX 轨迹点超过 $NIU_GPX_MAX_POINTS 上限")
            points.add(point)
        }
        require(points.size >= 2) { "GPX 未包含至少两个有效轨迹点" }
        return NiuRoute(
            points = points,
            steps = emptyList(),
            label = "GPX 离线路线（仅路线）",
            mapLabel = "路线模式（无底图）",
            attribution = "轨迹来源：用户选择的 GPX 文件 · 不推断转向提示",
        )
    }
}

// ---------------------------- GCJ-02 / WGS-84 ------------------------

private const val GCJ_A = 6378245.0
private const val GCJ_EE = 0.00669342162296594323

private fun niuOutOfChina(p: NiuGeoPoint): Boolean =
    p.longitude < 72.004 || p.longitude > 137.8347 || p.latitude < 0.8293 || p.latitude > 55.8271

private fun gcjTransformLat(x: Double, y: Double): Double {
    var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * kotlin.math.sqrt(kotlin.math.abs(x))
    ret += (20.0 * kotlin.math.sin(6.0 * x * Math.PI) + 20.0 * kotlin.math.sin(2.0 * x * Math.PI)) * 2.0 / 3.0
    ret += (20.0 * kotlin.math.sin(y * Math.PI) + 40.0 * kotlin.math.sin(y / 3.0 * Math.PI)) * 2.0 / 3.0
    ret += (160.0 * kotlin.math.sin(y / 12.0 * Math.PI) + 320.0 * kotlin.math.sin(y * Math.PI / 30.0)) * 2.0 / 3.0
    return ret
}

private fun gcjTransformLon(x: Double, y: Double): Double {
    var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * kotlin.math.sqrt(kotlin.math.abs(x))
    ret += (20.0 * kotlin.math.sin(6.0 * x * Math.PI) + 20.0 * kotlin.math.sin(2.0 * x * Math.PI)) * 2.0 / 3.0
    ret += (20.0 * kotlin.math.sin(x * Math.PI) + 40.0 * kotlin.math.sin(x / 3.0 * Math.PI)) * 2.0 / 3.0
    ret += (150.0 * kotlin.math.sin(x / 12.0 * Math.PI) + 300.0 * kotlin.math.sin(x / 30.0 * Math.PI)) * 2.0 / 3.0
    return ret
}

internal fun niuWgs84ToGcj02(p: NiuGeoPoint): NiuGeoPoint {
    if (niuOutOfChina(p)) return p
    val dLat0 = gcjTransformLat(p.longitude - 105.0, p.latitude - 35.0)
    val dLon0 = gcjTransformLon(p.longitude - 105.0, p.latitude - 35.0)
    val radLat = p.latitude / 180.0 * Math.PI
    var magic = kotlin.math.sin(radLat)
    magic = 1.0 - GCJ_EE * magic * magic
    val sqrtMagic = kotlin.math.sqrt(magic)
    val dLat = (dLat0 * 180.0) / ((GCJ_A * (1.0 - GCJ_EE)) / (magic * sqrtMagic) * Math.PI)
    val dLon = (dLon0 * 180.0) / (GCJ_A / sqrtMagic * kotlin.math.cos(radLat) * Math.PI)
    return NiuGeoPoint(p.latitude + dLat, p.longitude + dLon)
}

internal fun niuGcj02ToWgs84(p: NiuGeoPoint): NiuGeoPoint {
    if (niuOutOfChina(p)) return p
    var guess = p
    repeat(6) {
        val forward = niuWgs84ToGcj02(guess)
        guess = NiuGeoPoint(
            guess.latitude + (p.latitude - forward.latitude),
            guess.longitude + (p.longitude - forward.longitude),
        )
    }
    return guess
}

// ------------------------------- AMap --------------------------------

internal data class NiuPoi(
    val id: String,
    val name: String,
    val address: String,
    val location: NiuGeoPoint,
)

internal class NiuAmapException(message: String) : Exception(message)

internal object NiuAmap {
    const val HOST = "restapi.amap.com"
    const val ATTRIBUTION = "路线示意（无底图） · 路线数据来源：高德地图 Web 服务"
    private const val MAX_RESPONSE_BYTES = 1_048_576
    private val routeRateLimiter = NiuAmapRouteRateLimiter()

    private fun enc(value: String): String = URLEncoder.encode(value, "UTF-8")

    fun poiSearchUrl(keywords: String, city: String?, key: String): String {
        require(key.trim().isNotEmpty()) { "请填写高德 Web 服务 Key" }
        require(keywords.trim().isNotEmpty()) { "请输入目的地关键词" }
        val params = buildString {
            append("key=").append(enc(key.trim()))
            append("&keywords=").append(enc(keywords.trim()))
            if (!city.isNullOrBlank()) append("&city=").append(enc(city.trim()))
            append("&offset=10&page=1&extensions=base")
        }
        return "https://$HOST/v3/place/text?$params"
    }

    private fun formatGcj02(p: NiuGeoPoint): String {
        val gcj = niuWgs84ToGcj02(p)
        return String.format(Locale.US, "%.6f,%.6f", gcj.longitude, gcj.latitude)
    }

    /**
     * Builds the documented v5 direction URL for the chosen mode.
     * strategy=0 is kept only for ordinary bicycles; electric bicycles and motorcycles omit
     * strategy so AMap uses each service's documented default (motor default 10).
     * A plate is attached only for motorcycles when explicitly supplied by the caller; other
     * modes ignore it even if passed.
     */
    fun directionUrl(
        mode: NiuRideVehicleMode,
        key: String,
        originWgs84: NiuGeoPoint,
        destinationWgs84: NiuGeoPoint,
        plate: String? = null,
    ): String {
        require(key.trim().isNotEmpty()) { "请填写高德 Web 服务 Key" }
        require(originWgs84.isValid && destinationWgs84.isValid) { "坐标无效" }
        val params = buildString {
            append("key=").append(enc(key.trim()))
            append("&origin=").append(enc(formatGcj02(originWgs84)))
            append("&destination=").append(enc(formatGcj02(destinationWgs84)))
            append("&show_fields=polyline,cost,navi")
            when (mode) {
                NiuRideVehicleMode.BICYCLE -> append("&strategy=0&alternative_route=3")
                NiuRideVehicleMode.ELECTRIC_BICYCLE -> append("&alternative_route=3")
                NiuRideVehicleMode.MOTORCYCLE -> {
                    append("&strategy=10&alternative_route=1")
                    val trimmedPlate = plate?.trim().orEmpty()
                    if (trimmedPlate.isNotEmpty()) append("&plate=").append(enc(trimmedPlate))
                }
            }
        }
        return "https://$HOST/v5/direction/${mode.apiPath}?$params"
    }

    fun bicyclingUrl(key: String, originWgs84: NiuGeoPoint, destinationWgs84: NiuGeoPoint): String =
        directionUrl(NiuRideVehicleMode.BICYCLE, key, originWgs84, destinationWgs84)

    /** Plate is transmitted only for an explicitly opted-in motorcycle request. */
    fun effectivePlateForRequest(mode: NiuRideVehicleMode, plate: String?, plateConsent: Boolean): String? {
        if (mode != NiuRideVehicleMode.MOTORCYCLE || !plateConsent) return null
        return plate?.trim()?.takeIf { it.isNotEmpty() }
    }

    private fun openConnection(context: android.content.Context, urlText: String, timeoutMs: Int = 8_000): HttpURLConnection {
        val url = URL(urlText)
        if (url.protocol != "https" || !url.host.equals(HOST, ignoreCase = true) || (url.port != -1 && url.port != 443)) {
            throw NiuAmapException("拒绝向非高德地址发送请求")
        }
        val cm = context.getSystemService(android.net.ConnectivityManager::class.java)
            ?: throw NiuAmapException("系统网络服务不可用")
        val network = cm.activeNetwork ?: throw NiuAmapException("当前没有可用互联网连接；仪表 Wi‑Fi 通常无外网，请先切回联网网络完成规划")
        val caps = cm.getNetworkCapabilities(network)
        if (caps == null || !caps.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_INTERNET) ||
            !caps.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_VALIDATED)) {
            throw NiuAmapException("当前网络未通过互联网校验（仪表 Wi‑Fi 通常无外网）；请先切回联网网络完成规划")
        }
        val connection = network.openConnection(url) as? HttpURLConnection
            ?: throw NiuAmapException("无法建立 HTTPS 连接")
        connection.instanceFollowRedirects = false
        connection.connectTimeout = timeoutMs
        connection.readTimeout = timeoutMs
        connection.requestMethod = "GET"
        connection.setRequestProperty("Accept", "application/json")
        return connection
    }

    private fun getJson(context: android.content.Context, url: String, timeoutMs: Int = 8_000): String {
        val connection = try {
            openConnection(context, url, timeoutMs)
        } catch (error: NiuAmapException) {
            throw error
        } catch (_: Exception) {
            throw NiuAmapException("无法准备高德 HTTPS 请求，请检查网络设置")
        }
        try {
            val code = try {
                connection.responseCode
            } catch (_: Exception) {
                throw NiuAmapException("高德服务连接失败或超时，请检查互联网连接")
            }
            if (code in 300..399) throw NiuAmapException("高德服务返回重定向，已拒绝以保护 Key")
            val stream = try {
                if (code in 200..299) connection.inputStream else connection.errorStream
            } catch (_: Exception) {
                throw NiuAmapException("读取高德服务响应失败")
            }
            if (code !in 200..299) throw NiuAmapException("高德服务请求失败（HTTP $code）")
            return readBounded(stream ?: throw NiuAmapException("高德服务无响应"), MAX_RESPONSE_BYTES)
        } catch (error: NiuAmapException) {
            throw error
        } catch (_: Exception) {
            throw NiuAmapException("高德请求失败，请稍后重试")
        } finally {
            connection.disconnect()
        }
    }

    fun search(context: android.content.Context, key: String, keywords: String, city: String?, consent: Boolean): List<NiuPoi> {
        if (!consent) throw NiuAmapException("未同意向高德发送搜索词与位置")
        val json = getJson(context, poiSearchUrl(keywords, city, key))
        return parsePoiSearch(json)
    }

    fun planRoute(
        context: android.content.Context,
        key: String,
        mode: NiuRideVehicleMode,
        origin: NiuGeoPoint,
        destination: NiuGeoPoint,
        consent: Boolean,
        plate: String? = null,
        plateConsent: Boolean = false,
    ): NiuRoute = planRouteAlternatives(context, key, mode, origin, destination, consent, plate, plateConsent).first()

    fun planRouteAlternatives(
        context: android.content.Context,
        key: String,
        mode: NiuRideVehicleMode,
        origin: NiuGeoPoint,
        destination: NiuGeoPoint,
        consent: Boolean,
        plate: String? = null,
        plateConsent: Boolean = false,
    ): List<NiuRoute> {
        if (!consent) throw NiuAmapException("未同意向高德发送当前位置与目的地")
        val transmitPlate = effectivePlateForRequest(mode, plate, plateConsent)
        val url = directionUrl(mode, key, origin, destination, transmitPlate)
        var retriesLeft = NiuAmapRouteMaxQpsRetries
        while (true) {
            val waitMs = routeRateLimiter.delayUntilNextStart(android.os.SystemClock.elapsedRealtime())
            if (waitMs > 0L) Thread.sleep(waitMs)
            val json = getJson(context, url)
            if (retriesLeft > 0 && niuAmapIsQpsRateLimitResponse(json)) {
                retriesLeft--
                routeRateLimiter.deferNextStartUntil(
                    android.os.SystemClock.elapsedRealtime() + NiuAmapRouteQpsRetryDelayMs,
                )
                continue
            }
            return parseDirectionAlternatives(json, mode, plateSubmitted = transmitPlate != null)
        }
    }

    fun planBicycling(
        context: android.content.Context,
        key: String,
        origin: NiuGeoPoint,
        destination: NiuGeoPoint,
        consent: Boolean,
    ): NiuRoute = planRoute(context, key, NiuRideVehicleMode.BICYCLE, origin, destination, consent)

    fun readBounded(stream: InputStream, maxBytes: Int): String {
        val out = java.io.ByteArrayOutputStream()
        val buffer = ByteArray(8_192)
        var total = 0
        stream.use { input ->
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                total += read
                if (total > maxBytes) throw NiuAmapException("响应过大，已停止读取")
                out.write(buffer, 0, read)
            }
        }
        return out.toString("UTF-8")
    }

    private fun parseStatusRoot(json: String, action: String, mode: NiuRideVehicleMode? = null): JSONObject {
        val root = try {
            JSONObject(json)
        } catch (_: Exception) {
            throw NiuAmapException("高德${action}失败：响应格式无效")
        }
        if (root.optString("status") != "1") throw NiuAmapException(statusErrorMessage(root, action, mode))
        return root
    }

    /**
     * Maps AMap status errors to fixed human-readable text. Server-provided `info` is only used
     * for classification and is never echoed, because it may reflect the request key or plate.
     */
    private fun statusErrorMessage(root: JSONObject, action: String, mode: NiuRideVehicleMode?): String {
        val info = root.optString("info").uppercase(Locale.ROOT)
        val code = root.optString("infocode").trim()
        val permission = code == "10002" || code == "10012" || code == "10041" ||
            info.contains("PERMISSION") || info.contains("PRIVILEGE") || info.contains("DENIED") ||
            info.contains("NO_RIGHT") || info.contains("UNAUTHORIZED") || info.contains("NOT_OPEN") ||
            info.contains("SERVICE_NOT_AVAILABLE") || info.contains("NO_EFFECTIVE_INTERFACE")
        val invalidKey = code in setOf("10001", "10005", "10006", "10007", "10008", "10009", "10013", "10017", "10019") ||
            (info.contains("KEY") && (info.contains("INVALID") || info.contains("EMPTY") ||
                info.contains("RECYCLED") || info.contains("NOMATCH") || info.contains("MISMATCH")))
        val limit = code in setOf("10003", "10004", "10010", "10014", "10015", "10020", "10021", "10022", "10023", "10024", "10025", "10026", "10044") ||
            info.contains("LIMIT") || info.contains("OVER") || info.contains("TOO_FREQUENT") ||
            info.contains("QPS") || info.contains("QUOTA")
        val params = code in setOf("20000", "20001", "20002") ||
            info.contains("INVALID_PARAMS") || info.contains("MISSING_REQUIRED_PARAMS") ||
            info.contains("ILLEGAL_REQUEST")
        val noRoute = info.contains("NO_ROUTE") || info.contains("ROUTE_FAIL") || info.contains("ROUTE_NOT_FOUND")
        val detail = when {
            permission -> if (mode == NiuRideVehicleMode.MOTORCYCLE) {
                "当前 Key 没有摩托车路线规划权限或服务未开通。摩托车路线服务需在高德开放平台单独开通（付费），请检查 Key 权限；不会自动改用其他车型路线。也可用手机地图手动规划后选择「手机整屏」投屏。"
            } else {
                "当前 Key 没有该服务的权限或服务未开通，请检查高德开放平台权限配置"
            }
            invalidKey -> "Web 服务 Key 无效、类型不匹配或已失效，请检查自己申请的 Key"
            limit -> "请求频率或配额超限，请稍后再试"
            params -> "请求参数无效，请检查起终点或输入内容（不显示服务端回显）"
            noRoute -> "未找到可用路线，请调整起点或目的地后重试"
            else -> "服务返回异常状态，已隐藏服务端详情以保护 Key 与号牌信息"
        }
        return "高德${action}失败：$detail"
    }

    fun parsePoiSearch(json: String): List<NiuPoi> {
        val root = parseStatusRoot(json, "搜索")
        val array = root.optJSONArray("pois") ?: return emptyList()
        val result = ArrayList<NiuPoi>()
        for (i in 0 until array.length()) {
            val item = array.optJSONObject(i) ?: continue
            val location = parseLonLat(item.optString("location")) ?: continue
            result.add(NiuPoi(
                id = item.optString("id"),
                name = item.optString("name").ifBlank { "未命名地点" },
                address = listOf("pname", "cityname", "adname", "address")
                    .mapNotNull { field -> (item.opt(field) as? String)?.trim()?.takeIf { it.isNotBlank() && it != "[]" } }
                    .distinct().joinToString(" "),
                location = location,
            ))
        }
        return result
    }

    private fun parseLonLat(text: String): NiuGeoPoint? {
        val parts = text.split(',')
        if (parts.size != 2) return null
        val lon = parts[0].trim().toDoubleOrNull() ?: return null
        val lat = parts[1].trim().toDoubleOrNull() ?: return null
        val gcj = NiuGeoPoint(lat, lon)
        if (!gcj.isValid) return null
        return niuGcj02ToWgs84(gcj)
    }

    private fun polylinePoints(value: Any?): List<NiuGeoPoint> {
        val texts = ArrayList<String>()
        when (value) {
            is String -> texts.add(value)
            is JSONArray -> for (i in 0 until value.length()) {
                val item = value.opt(i)
                if (item is String) texts.add(item)
                else if (item is JSONArray && item.length() >= 2) {
                    val lon = item.optDouble(0, Double.NaN)
                    val lat = item.optDouble(1, Double.NaN)
                    if (lon.isFinite() && lat.isFinite()) texts.add("$lon,$lat")
                }
            }
        }
        val points = ArrayList<NiuGeoPoint>()
        for (text in texts) {
            for (segment in text.split(';')) {
                val point = parseLonLat(segment) ?: continue
                if (points.lastOrNull() != point) points.add(point)
            }
        }
        return points
    }

    private fun parseRestriction(path: JSONObject): Int? {
        if (!path.has("restriction")) return null
        val raw = path.opt("restriction") ?: return null
        val value = when (raw) {
            is Number -> raw.toDouble().takeIf { it.isFinite() && it == it.toInt().toDouble() }?.toInt()
            is String -> raw.trim().toIntOrNull()
            else -> null
        }
        return when (value) {
            0 -> 0
            1 -> 1
            else -> null
        }
    }

    private data class ParsedPath(
        val path: JSONObject,
        val points: List<NiuGeoPoint>,
        val steps: List<NiuRouteStep>,
        val viaRoad: String? = null,
    )

    private fun validDurationSeconds(value: Any?): Int? =
        value?.toString()?.trim()?.toDoubleOrNull()
            ?.takeIf { it.isFinite() && it >= 0.0 }
            ?.let { kotlin.math.round(it).toInt() }

    /** Respect path.cost.duration or path.duration; preserve raw null when both are unusable. */
    private fun parseDurationSeconds(path: JSONObject): Int? =
        validDurationSeconds(path.optJSONObject("cost")?.opt("duration"))
            ?: validDurationSeconds(path.opt("duration"))

    private fun parsePathGeometry(path: JSONObject): ParsedPath? {
        val stepsJson = path.optJSONArray("steps") ?: return null
        val points = ArrayList<NiuGeoPoint>()
        val steps = ArrayList<NiuRouteStep>()
        var viaRoad: String? = null
        var distanceAlong = 0.0
        for (i in 0 until stepsJson.length()) {
            val step = stepsJson.optJSONObject(i) ?: continue
            val stepPoints = polylinePoints(step.opt("polyline"))
            if (stepPoints.isEmpty()) continue
            val road = step.optString("road_name").trim().ifBlank { step.optString("road").trim() }
            if (road.isNotEmpty()) {
                if (viaRoad == null) viaRoad = road
                else if (!viaRoad.contains(road)) viaRoad = "$viaRoad · $road"
            }
            val startDistance = if (points.isEmpty()) 0.0 else distanceAlong
            for (p in stepPoints) {
                if (points.lastOrNull() != p) {
                    points.lastOrNull()?.let { distanceAlong += niuDistanceMeters(it, p) }
                    points.add(p)
                }
            }
            val instruction = step.optString("instruction").trim().ifBlank {
                val navi = step.optJSONObject("navi")
                val assistant = navi?.optString("assistant_action")?.trim().orEmpty()
                assistant.ifBlank { navi?.optString("action")?.trim().orEmpty() }
            }
            if (instruction.isNotBlank()) {
                steps.add(NiuRouteStep(instruction, startDistance, distanceAlong, road))
            }
        }
        if (points.size < 2) return null
        return ParsedPath(path, points, steps, viaRoad?.take(80))
    }

    private fun selectMotorcyclePath(
        paths: JSONArray,
        mode: NiuRideVehicleMode,
        plateSubmitted: Boolean,
    ): Pair<ParsedPath, String?> {
        var usableUnrestricted: ParsedPath? = null
        var usableUnknown: ParsedPath? = null
        var sawRestricted = false
        for (i in 0 until paths.length()) {
            val path = paths.optJSONObject(i) ?: continue
            val restriction = parseRestriction(path)
            if (restriction == 1) {
                sawRestricted = true
                continue
            }
            val parsed = parsePathGeometry(path) ?: continue
            if (restriction == 0) {
                if (usableUnrestricted == null) usableUnrestricted = parsed
            } else {
                if (usableUnknown == null) usableUnknown = parsed
            }
        }
        val selected = usableUnrestricted ?: usableUnknown
        if (selected == null) {
            if (sawRestricted) {
                throw NiuAmapException("高德路线规划失败：找到的摩托车路线均受限行约束，无法导航")
            }
            throw NiuAmapException("高德路线规划失败：未找到可用的${mode.title}路线")
        }
        val unknownRestriction = parseRestriction(selected.path) == null
        val notes = ArrayList<String>()
        if (unknownRestriction) notes.add("限行信息未知，请自行确认限行")
        if (!plateSubmitted) notes.add("未提供号牌，未按号牌校验")
        return selected to notes.takeIf { it.isNotEmpty() }?.joinToString("；")
    }

    fun parseDirection(json: String, mode: NiuRideVehicleMode, plateSubmitted: Boolean = false): NiuRoute =
        parseDirectionAlternatives(json, mode, plateSubmitted).first()

    /** Returns all distinct usable paths from one AMap response, without any extra request. */
    fun parseDirectionAlternatives(json: String, mode: NiuRideVehicleMode, plateSubmitted: Boolean = false): List<NiuRoute> {
        val root = parseStatusRoot(json, "路线规划", mode)
        val routeObj = root.optJSONObject("route") ?: throw NiuAmapException("高德路线规划失败：返回内容不完整")
        val paths = routeObj.optJSONArray("paths") ?: throw NiuAmapException("高德路线规划失败：返回内容不完整")
        if (paths.length() == 0) throw NiuAmapException("高德路线规划失败：未找到可用的${mode.title}路线")
        val chosen = ArrayList<Pair<ParsedPath, String?>>()
        if (mode == NiuRideVehicleMode.MOTORCYCLE) {
            val unrestricted = ArrayList<ParsedPath>()
            val unknown = ArrayList<ParsedPath>()
            var sawRestricted = false
            for (i in 0 until paths.length()) {
                val path = paths.optJSONObject(i) ?: continue
                val restriction = parseRestriction(path)
                if (restriction == 1) { sawRestricted = true; continue }
                val parsed = parsePathGeometry(path) ?: continue
                if (restriction == 0) unrestricted.add(parsed) else unknown.add(parsed)
            }
            val selected = if (unrestricted.isNotEmpty()) unrestricted else unknown
            if (selected.isEmpty()) {
                if (sawRestricted) throw NiuAmapException("高德路线规划失败：找到的摩托车路线均受限行约束，无法导航")
                throw NiuAmapException("高德路线规划失败：未找到可用的${mode.title}路线")
            }
            for (parsed in selected) {
                val notes = ArrayList<String>()
                if (parseRestriction(parsed.path) == null) notes.add("限行信息未知，请自行确认限行")
                if (!plateSubmitted) notes.add("未提供号牌，未按号牌校验")
                chosen.add(parsed to notes.takeIf { it.isNotEmpty() }?.joinToString("；"))
            }
        } else {
            for (i in 0 until paths.length()) {
                val candidate = paths.optJSONObject(i) ?: continue
                val parsed = parsePathGeometry(candidate) ?: continue
                chosen.add(parsed to null)
            }
            if (chosen.isEmpty()) throw NiuAmapException("高德路线规划失败：未找到可用的${mode.title}路线")
        }
        val result = ArrayList<NiuRoute>()
        val seen = HashSet<String>()
        for ((parsed, restrictionNote) in chosen) {
            val dedupeKey = parsed.points.joinToString(";") { "${Math.round(it.latitude * 1e5)},${Math.round(it.longitude * 1e5)}" }
            if (!seen.add(dedupeKey)) continue
            val duration = parseDurationSeconds(parsed.path)
            result.add(NiuRoute(
                points = parsed.points,
                steps = parsed.steps,
                label = mode.routeLabel,
                mapLabel = "路线示意（无底图）",
                attribution = ATTRIBUTION,
                vehicleMode = mode,
                durationSeconds = duration,
                restrictionNote = restrictionNote,
                viaRoad = parsed.viaRoad,
            ))
        }
        if (result.isEmpty()) throw NiuAmapException("高德路线规划失败：未找到可用的${mode.title}路线")
        return result
    }

    fun parseBicycling(json: String): NiuRoute = parseDirection(json, NiuRideVehicleMode.BICYCLE)

    fun staticMapUrl(key: String, centerGcj: NiuGeoPoint, zoom: Int, width: Int, height: Int, highDensity: Boolean = true): String {
        require(key.trim().isNotEmpty()) { "请填写高德 Web 服务 Key" }
        require(centerGcj.isValid) { "坐标无效" }
        require(zoom in 1..17) { "缩放级别无效" }
        require(width in 1..1024 && height in 1..1024 && width * height <= 1024 * 1024) { "底图尺寸无效" }
        val location = String.format(Locale.US, "%.6f,%.6f", centerGcj.longitude, centerGcj.latitude)
        return "https://$HOST/v3/staticmap?location=${enc(location)}&zoom=$zoom&size=$width*$height&scale=${if (highDensity && zoom < 17) 2 else 1}&key=${enc(key.trim())}"
    }

    fun fetchStaticMap(
        context: android.content.Context,
        key: String,
        centerGcj: NiuGeoPoint,
        zoom: Int,
        width: Int,
        height: Int,
        maxBytes: Int = 4 * 1024 * 1024,
        highDensity: Boolean = true,
    ): ByteArray {
        val url = try {
            staticMapUrl(key, centerGcj, zoom, width, height, highDensity)
        } catch (_: Exception) {
            throw NiuAmapException("高德底图请求参数无效")
        }
        val connection = try {
            openConnection(context, url, timeoutMs = 6_000)
        } catch (error: NiuAmapException) {
            throw error
        } catch (_: Exception) {
            throw NiuAmapException("无法准备高德底图 HTTPS 请求")
        }
        try {
            val code = try {
                connection.responseCode
            } catch (_: Exception) {
                throw NiuAmapException("高德底图连接失败或超时")
            }
            if (code in 300..399) throw NiuAmapException("高德底图返回重定向，已拒绝")
            if (code !in 200..299) throw NiuAmapException("高德底图服务暂不可用（HTTP $code）")
            val contentType = connection.contentType.orEmpty().lowercase(Locale.ROOT)
            if (!contentType.startsWith("image/") || contentType.contains("svg")) {
                throw NiuAmapException("高德底图响应不是图片")
            }
            val stream = try {
                connection.inputStream
            } catch (_: Exception) {
                throw NiuAmapException("读取高德底图失败")
            } ?: throw NiuAmapException("读取高德底图失败")
            val out = java.io.ByteArrayOutputStream()
            val buffer = ByteArray(16_384)
            var total = 0
            stream.use { input ->
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    total += read
                    if (total > maxBytes) throw NiuAmapException("高德底图响应过大")
                    out.write(buffer, 0, read)
                }
            }
            val bytes = out.toByteArray()
            if (bytes.size < 16) throw NiuAmapException("高德底图响应为空")
            val first = bytes.firstOrNull { !it.toInt().toChar().isWhitespace() }?.toInt()?.toChar()
            if (first == '<' || first == '{' || first == '[') {
                throw NiuAmapException("高德底图响应格式无效")
            }
            return bytes
        } catch (error: NiuAmapException) {
            throw error
        } catch (_: Exception) {
            throw NiuAmapException("读取高德底图失败")
        } finally {
            connection.disconnect()
        }
    }

}

internal data class NiuWeather(
    val district: String,
    val weather: String,
    val temperature: String,
    val dayTemp: String? = null,
    val nightTemp: String? = null,
)

internal enum class NiuWeatherFixSource { GPS, NETWORK }

internal data class NiuWeatherFix(
    val latitude: Double,
    val longitude: Double,
    val timestampMs: Long,
    val source: NiuWeatherFixSource = NiuWeatherFixSource.GPS,
) {
    val isValid: Boolean get() = latitude.isFinite() && longitude.isFinite() &&
        latitude in -90.0..90.0 && longitude in -180.0..180.0
}

internal data class NiuWeatherReport(
    val temperatureC: Int,
    val weatherCode: Int,
    val condition: String,
    val dayMaxC: Int?,
    val dayMinC: Int?,
) {
    fun toNiuWeather(): NiuWeather = NiuWeather(
        district = "当前位置",
        weather = condition,
        temperature = temperatureC.toString(),
        dayTemp = dayMaxC?.toString(),
        nightTemp = dayMinC?.toString(),
    )
}

internal class NiuWeatherException(message: String) : Exception(message)

internal const val NIU_OPEN_METEO_ENDPOINT = "https://api.open-meteo.com/v1/forecast"
internal const val NIU_OPEN_METEO_HOST = "api.open-meteo.com"
internal const val NIU_OPEN_METEO_REFRESH_MS = 20 * 60 * 1000L
internal const val NIU_OPEN_METEO_MOVE_METERS = 3_000.0
internal const val NIU_WEATHER_GPS_FRESH_MS = 10 * 60 * 1000L
internal const val NIU_WEATHER_NETWORK_FRESH_MS = 30 * 60 * 1000L
internal const val NIU_WEATHER_MAX_FIX_AGE_MS = 6 * 60 * 60 * 1000L
internal const val NIU_WEATHER_MAX_RESPONSE_BYTES = 131_072
internal const val NIU_WEATHER_GPS_ACCURACY_M = 30f

/** Open-Meteo WMO weather mapping matching the BMS_app_WearOS Weather.kt table. */
internal fun niuWeatherPhrase(code: Int): String = when (code) {
    0 -> "晴"
    1 -> "大部晴"
    2 -> "多云"
    3 -> "阴"
    45, 48 -> "雾"
    51, 53, 55, 56, 57 -> "毛毛雨"
    61, 80 -> "小雨"
    63, 81 -> "中雨"
    65, 82 -> "大雨"
    66, 67 -> "冻雨"
    71, 85 -> "小雪"
    73 -> "中雪"
    75, 86 -> "大雪"
    77 -> "雪粒"
    95 -> "雷暴"
    96, 99 -> "雷暴冰雹"
    else -> "未知"
}

/** Fresh GPS <=10 min, else network <=30 min, else most recent fix <=6 h. Weather only. */
internal fun niuChooseWeatherFix(gps: NiuWeatherFix?, network: NiuWeatherFix?, nowMs: Long): NiuWeatherFix? {
    fun fresh(fix: NiuWeatherFix?, maxAgeMs: Long): Boolean {
        if (fix == null || !fix.isValid) return false
        val age = nowMs - fix.timestampMs
        return age in 0..maxAgeMs
    }
    if (fresh(gps, NIU_WEATHER_GPS_FRESH_MS)) return gps
    if (fresh(network, NIU_WEATHER_NETWORK_FRESH_MS)) return network
    return listOfNotNull(gps, network)
        .filter { fresh(it, NIU_WEATHER_MAX_FIX_AGE_MS) }
        .maxByOrNull { it.timestampMs }
}

internal fun niuShouldRefreshOpenMeteoWeather(
    haveReport: Boolean,
    fetchedAtMs: Long,
    fetchedLatitude: Double,
    fetchedLongitude: Double,
    fix: NiuWeatherFix,
    nowMs: Long,
): Boolean {
    if (!haveReport) return true
    if (nowMs - fetchedAtMs >= NIU_OPEN_METEO_REFRESH_MS) return true
    if (!fix.isValid || !fetchedLatitude.isFinite() || !fetchedLongitude.isFinite()) return true
    val moved = niuDistanceMeters(
        NiuGeoPoint(fetchedLatitude, fetchedLongitude),
        NiuGeoPoint(fix.latitude, fix.longitude),
    )
    return moved.isFinite() && moved >= NIU_OPEN_METEO_MOVE_METERS
}

internal fun niuWeatherFailureBackoffMs(consecutiveFailures: Int): Long {
    if (consecutiveFailures <= 0) return 0L
    val shift = (consecutiveFailures - 1).coerceIn(0, 10)
    val base = 60_000L shl shift
    return base.coerceAtMost(15 * 60_000L)
}

/**
 * In-memory last valid GPS/network fix for weather only. Navigation/speed keep their own
 * 5-second freshness rules and never read this cache.
 */
internal object NiuWeatherFixCache {
    private val lock = Any()
    private var gps: NiuWeatherFix? = null
    private var network: NiuWeatherFix? = null

    fun record(stats: NiuRideStats, nowMs: Long) {
        val position = stats.position?.takeIf { it.isValid } ?: return
        val age = stats.fixAgeMs?.takeIf { it >= 0L } ?: return
        if (nowMs < age) return
        val timestamp = nowMs - age
        val accuracy = stats.accuracyMeters
        val source = if (accuracy != null && accuracy.isFinite() && accuracy <= NIU_WEATHER_GPS_ACCURACY_M) {
            NiuWeatherFixSource.GPS
        } else NiuWeatherFixSource.NETWORK
        val fix = NiuWeatherFix(position.latitude, position.longitude, timestamp, source)
        synchronized(lock) {
            if (source == NiuWeatherFixSource.GPS) {
                if (gps == null || timestamp >= gps!!.timestampMs) gps = fix
            } else {
                if (network == null || timestamp >= network!!.timestampMs) network = fix
            }
        }
    }

    fun choose(nowMs: Long): NiuWeatherFix? = synchronized(lock) {
        niuChooseWeatherFix(gps, network, nowMs)
    }

    fun clear() {
        synchronized(lock) {
            gps = null
            network = null
        }
    }
}

internal object NiuOpenMeteo {
    fun forecastUrl(latitude: Double, longitude: Double): String? {
        if (!latitude.isFinite() || !longitude.isFinite()) return null
        if (latitude !in -90.0..90.0 || longitude !in -180.0..180.0) return null
        val lat = String.format(Locale.US, "%.4f", latitude)
        val lon = String.format(Locale.US, "%.4f", longitude)
        return "$NIU_OPEN_METEO_ENDPOINT?latitude=$lat&longitude=$lon" +
            "&current=temperature_2m,weather_code" +
            "&daily=temperature_2m_max,temperature_2m_min" +
            "&timezone=auto&forecast_days=1"
    }

    private fun number(value: Any?): Double? = when (value) {
        null, JSONObject.NULL -> null
        is Boolean -> null
        is Number -> value.toDouble().takeIf { it.isFinite() }
        is String -> value.trim().takeIf { it.isNotEmpty() }?.toDoubleOrNull()?.takeIf { it.isFinite() }
        else -> null
    }

    private fun boundedRoundedInt(value: Double, min: Int, max: Int): Int? {
        if (!value.isFinite() || max < min) return null
        val rounded = kotlin.math.round(value)
        if (!rounded.isFinite() || rounded < min.toDouble() || rounded > max.toDouble()) return null
        return rounded.toInt()
    }

    fun parse(jsonText: String): NiuWeatherReport {
        val root = runCatching { JSONObject(jsonText) }.getOrNull()
            ?: throw NiuWeatherException("Open-Meteo 天气数据格式无效")
        val current = root.optJSONObject("current")
            ?: throw NiuWeatherException("Open-Meteo 天气数据缺少当前天气")
        if (!current.has("temperature_2m") || current.opt("temperature_2m") == JSONObject.NULL) {
            throw NiuWeatherException("Open-Meteo 天气数据缺少气温")
        }
        val temperature = number(current.opt("temperature_2m"))
            ?: throw NiuWeatherException("Open-Meteo 天气数据格式无效")
        val temperatureC = boundedRoundedInt(temperature, -150, 150)
            ?: throw NiuWeatherException("Open-Meteo 天气数据格式无效")
        val code = number(current.opt("weather_code"))
            ?.let { boundedRoundedInt(it, -1_000, 1_000) } ?: -1
        val daily = root.optJSONObject("daily")
        fun firstRounded(key: String): Int? {
            val values = daily?.optJSONArray(key) ?: return null
            if (values.length() == 0) return null
            val value = number(values.opt(0)) ?: return null
            return boundedRoundedInt(value, -150, 150)
        }
        return NiuWeatherReport(
            temperatureC = temperatureC,
            weatherCode = code,
            condition = niuWeatherPhrase(code),
            dayMaxC = firstRounded("temperature_2m_max"),
            dayMinC = firstRounded("temperature_2m_min"),
        )
    }

    /** Read-only HTTPS request restricted to Open-Meteo. No reverse geocoder or AMap dependency. */
    fun fetch(context: android.content.Context, fix: NiuWeatherFix, consent: Boolean): NiuWeather {
        if (!consent) throw NiuWeatherException("未同意向 Open-Meteo 发送当前位置")
        val urlText = forecastUrl(fix.latitude, fix.longitude)
            ?: throw NiuWeatherException("位置无效，无法获取 Open-Meteo 天气")
        val url = try { URL(urlText) } catch (_: Exception) {
            throw NiuWeatherException("Open-Meteo 地址无效")
        }
        if (url.protocol != "https" || !url.host.equals(NIU_OPEN_METEO_HOST, ignoreCase = true) ||
            (url.port != -1 && url.port != 443) || url.path != "/v1/forecast"
        ) throw NiuWeatherException("拒绝向非 Open-Meteo 地址发送请求")
        val cm = context.getSystemService(android.net.ConnectivityManager::class.java)
            ?: throw NiuWeatherException("系统网络服务不可用")
        val network = cm.activeNetwork
            ?: throw NiuWeatherException("当前没有可用互联网连接，无法获取 Open-Meteo 天气")
        val caps = cm.getNetworkCapabilities(network)
        if (caps == null ||
            !caps.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_INTERNET) ||
            !caps.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_VALIDATED)
        ) throw NiuWeatherException("当前网络未通过互联网校验，无法获取 Open-Meteo 天气")
        val connection = try {
            network.openConnection(url) as? HttpURLConnection
                ?: throw NiuWeatherException("无法建立 Open-Meteo HTTPS 连接")
        } catch (error: NiuWeatherException) {
            throw error
        } catch (_: Exception) {
            throw NiuWeatherException("无法建立 Open-Meteo HTTPS 连接")
        }
        connection.instanceFollowRedirects = false
        connection.connectTimeout = 8_000
        connection.readTimeout = 8_000
        connection.useCaches = false
        connection.requestMethod = "GET"
        connection.setRequestProperty("Accept", "application/json")
        try {
            val code = connection.responseCode
            if (code in 300..399) throw NiuWeatherException("Open-Meteo 返回重定向，已拒绝")
            if (code !in 200..299) throw NiuWeatherException("Open-Meteo 天气服务暂不可用（HTTP $code）")
            val stream = connection.inputStream
            val out = java.io.ByteArrayOutputStream()
            val buffer = ByteArray(4_096)
            val text: String
            stream.use { input ->
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    out.write(buffer, 0, read)
                    if (out.size() > NIU_WEATHER_MAX_RESPONSE_BYTES) {
                        throw NiuWeatherException("Open-Meteo 天气响应过大")
                    }
                }
                text = out.toString("UTF-8")
            }
            return parse(text).toNiuWeather()
        } catch (error: NiuWeatherException) {
            throw error
        } catch (_: Exception) {
            throw NiuWeatherException("Open-Meteo 天气请求失败，请检查网络后重试")
        } finally {
            connection.disconnect()
        }
    }
}

internal fun niuReadBoundedBytes(input: InputStream, maxBytes: Int): ByteArray {
    val out = java.io.ByteArrayOutputStream()
    val buffer = ByteArray(8_192)
    var total = 0
    input.use { stream ->
        while (true) {
            val read = stream.read(buffer)
            if (read < 0) break
            total += read
            if (total > maxBytes) throw IllegalArgumentException("文件超过 $maxBytes 字节上限")
            out.write(buffer, 0, read)
        }
    }
    return out.toByteArray()
}
