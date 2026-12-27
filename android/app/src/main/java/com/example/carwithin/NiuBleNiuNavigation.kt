package com.example.carwithin

import java.util.Calendar
import kotlin.math.floor
import kotlin.math.roundToInt

/**
 * Real NIU navigation prompt fields for Bluetooth image projection (protocol 20/21).
 * Values are derived only from the current local route/position state; framing still goes
 * through the authorized mixed-session / wind-channel protect path.
 */
internal const val NIU_BLE_NAV_PROMPT_INTERVAL_MS = 1_000L
internal const val NIU_BLE_NAV_PROMPT_CLEAR_COOLDOWN_MS = 200L

internal data class NiuBleNiuNavigationPrompt(
    val turnCode: Int,
    val distanceMeters: Int,
    val progressPercent: Int,
    val remainDecametres: Int,
    val etaHour: Int,
    val etaMinute: Int,
    val roadName: String,
)

/** Maps local maneuver semantics to the instrument naviType field (AMap iconType family). */
internal fun niuBleNavigationTurnCode(maneuver: NiuManeuver?): Int = when (maneuver) {
    NiuManeuver.STRAIGHT -> 1
    NiuManeuver.CONTINUE_STRAIGHT -> 19
    NiuManeuver.LEFT -> 2
    NiuManeuver.SLIGHT_LEFT -> 4
    NiuManeuver.LEFT_BACK -> 6
    NiuManeuver.RIGHT -> 3
    NiuManeuver.SLIGHT_RIGHT -> 5
    NiuManeuver.RIGHT_BACK -> 7
    NiuManeuver.UTURN -> 8
    NiuManeuver.RIGHT_UTURN -> 26
    NiuManeuver.ENTER_ROUNDABOUT -> 11
    NiuManeuver.EXIT_ROUNDABOUT -> 12
    NiuManeuver.ROUNDABOUT_LEFT -> 20
    NiuManeuver.ROUNDABOUT_RIGHT -> 21
    NiuManeuver.ROUNDABOUT_STRAIGHT -> 22
    NiuManeuver.ROUNDABOUT_UTURN -> 23
    NiuManeuver.ENTER_ROUNDABOUT_LEFT -> 24
    NiuManeuver.EXIT_ROUNDABOUT_LEFT -> 25
    NiuManeuver.ARRIVE -> 15
    null -> 1
}

private fun niuBleClockHourMinute(ms: Long): Pair<Int, Int> {
    val calendar = Calendar.getInstance()
    calendar.timeInMillis = ms
    return calendar.get(Calendar.HOUR_OF_DAY) to calendar.get(Calendar.MINUTE)
}

internal fun niuBleNiuNavigationPrompt(
    nowMs: Long = System.currentTimeMillis(),
    state: NiuNavigationState = NiuNavigationStore.state.value,
    stats: NiuRideStats = NiuRideTracker.stats.value,
): NiuBleNiuNavigationPrompt? {
    if (!state.navigationActive) return null
    val route = state.route ?: return null
    val position = stats.position?.takeIf { stats.hasRecentFix && it.isValid }
    val follow = if (position != null) niuFollowRoute(route, position) else null
    val totalMeters = route.totalMeters.takeIf { it.isFinite() && it > 0.0 } ?: 0.0
    val remainingMeters = (follow?.remainingMeters ?: totalMeters).takeIf { it.isFinite() && it >= 0.0 } ?: 0.0
    val stepMeters = follow?.nextStepRemainingMeters
        ?.takeIf { it.isFinite() && it >= 0.0 }
        ?: remainingMeters
    val fraction = state.navigationProgress.displayedFraction(
        rawFraction = follow?.progressFraction?.toDouble(),
        onRoute = follow != null && !follow.offRoute,
    )
    val progress = if (totalMeters > 0.0) {
        (fraction * 100.0).roundToInt().coerceIn(0, 100)
    } else 0
    val anchor = state.navigationEtaAnchor
    val (etaHour, etaMinute) = if (anchor != null) {
        val clock = niuNavigationEtaDisplay(anchor, nowMs).arrivalClock
        val hour = clock.substringBefore(':').toIntOrNull() ?: 0
        val minute = clock.substringAfter(':').toIntOrNull() ?: 0
        hour.coerceIn(0, 23) to minute.coerceIn(0, 59)
    } else {
        val duration = niuEffectiveDurationSeconds(
            route = route,
            navigationActive = true,
            follow = follow,
            movingAverageSpeedKmh = state.navigationAverageSpeedKmh,
        )
        niuBleClockHourMinute(nowMs + (duration?.coerceAtLeast(0)?.toLong() ?: 0L) * 1_000L)
    }
    val step = follow?.nextStepIndex?.let { route.steps.getOrNull(it) }
    val road = step?.roadName?.trim()?.takeIf { it.isNotEmpty() }
        ?: route.viaRoad?.substringBefore(" · ")?.trim().orEmpty()
    val instruction = follow?.nextInstruction
    val rawTurnCode = if (instruction != null) {
        niuNavigationTurnForInstruction(instruction)?.code
            ?: niuBleNavigationTurnCode(follow?.nextManeuver)
    } else if (follow != null && route.steps.any { it.instruction.isNotBlank() }) {
        NiuNavigationTurn.ARRIVE.code
    } else {
        niuBleNavigationTurnCode(follow?.nextManeuver)
    }
    val distanceMeters = stepMeters.roundToInt().coerceIn(0, 0xFFFF)
    // Official g() maps iconType 15 (destination) with zero remaining distance to naviType 0.
    val turnCode = if (rawTurnCode == NiuNavigationTurn.ARRIVE.code && distanceMeters == 0) {
        NiuNavigationTurn.ARRIVED.code
    } else rawTurnCode
    return NiuBleNiuNavigationPrompt(
        turnCode = turnCode,
        distanceMeters = distanceMeters,
        progressPercent = progress,
        remainDecametres = floor(remainingMeters / 10.0).toInt().coerceIn(0, 0xFFFF),
        etaHour = etaHour,
        etaMinute = etaMinute,
        roadName = road,
    )
}

/**
 * Official 64-byte navigation field block:
 * turn(100026 U16) | curStep(100029 U16) | rate(100025 U8) | remainMileage(100027 U16/10 m) |
 * arrivalTime(100028 U16 hour<<8|minute) | name(10002A UTF-8 <=32 B), zero padded to 64.
 */
internal fun niuBleNiuNavigationPayload(
    prompt: NiuBleNiuNavigationPrompt,
    maxRoadBytes: Int = 32,
): ByteArray {
    val payload = ByteArray(64)
    var offset = 0
    fun put(vararg values: Int) {
        for (value in values) {
            if (offset < payload.size) payload[offset++] = value.toByte()
        }
    }
    fun putU16(code: Int, value: Int) {
        val safe = value.coerceIn(0, 0xFFFF)
        put(0x10, 0x00, code, (safe ushr 8) and 0xFF, safe and 0xFF)
    }
    putU16(0x26, prompt.turnCode)
    putU16(0x29, prompt.distanceMeters)
    put(0x10, 0x00, 0x25, prompt.progressPercent.coerceIn(0, 100))
    putU16(0x27, prompt.remainDecametres)
    put(0x10, 0x00, 0x28, prompt.etaHour.coerceIn(0, 23), prompt.etaMinute.coerceIn(0, 59))
    put(0x10, 0x00, 0x2A)
    val roadLimit = maxRoadBytes.coerceIn(0, 32)
    val road = niuNavigationTruncateUtf8(prompt.roadName, roadLimit).toByteArray(Charsets.UTF_8)
    road.copyInto(payload, offset)
    return payload
}

/** Protocol 21 sends each navigation field as its own 5A A5 generic field frame. */
internal fun niuBleNiuNavigationFields21(
    prompt: NiuBleNiuNavigationPrompt,
    maxRoadBytes: Int = 32,
): List<ByteArray> {
    fun be16(value: Int): ByteArray {
        val safe = value.coerceIn(0, 0xFFFF)
        return byteArrayOf(((safe ushr 8) and 0xFF).toByte(), (safe and 0xFF).toByte())
    }
    fun head(code: String) = NiuKqiCrypto.hexToBytes(code)
    val roadLimit = maxRoadBytes.coerceIn(0, 32)
    val road = niuNavigationTruncateUtf8(prompt.roadName, roadLimit).toByteArray(Charsets.UTF_8)
    return listOf(
        head("100026") + be16(prompt.turnCode),
        head("100029") + be16(prompt.distanceMeters),
        head("100025") + byteArrayOf(prompt.progressPercent.coerceIn(0, 100).toByte()),
        head("100027") + be16(prompt.remainDecametres),
        head("100028") + byteArrayOf(
            prompt.etaHour.coerceIn(0, 23).toByte(),
            prompt.etaMinute.coerceIn(0, 59).toByte(),
        ),
        head("10002A") + road,
    )
}

/** Maximum road bytes that keep the 5A A5 v21 field frame inside the current write MTU. */
internal fun niuBleNiuNavigationRoadBytesForMtu(mtu: Int): Int {
    // Frame = 3-byte field head + road + 7 bytes (5A A5 lenHi lenLo cmd sum 96).
    return (mtu - 3 - 10).coerceIn(0, 32)
}
