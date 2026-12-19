package com.example.carwithin

import kotlin.math.max
import kotlin.math.min

/**
 * Phone-hotspot-only low-bitrate adaptation. Pure policy: rate is capped at 1 Mbps and
 * 15 FPS, lowered before encoding toward ~5 FPS on slow writes/backpressure, and recovered
 * slowly after stable writes. Never exceeds the user's saved values.
 */
internal class NiuPhoneHotspotAdaptivePolicy(
    val enabled: Boolean,
    val userFps: Int,
    val userBitrate: Int,
) {
    companion object {
        const val MAX_FPS = 15
        const val MIN_FPS = 5
        const val MAX_BITRATE = 1_000_000
        const val SLOW_WRITE_MS = 120.0
        const val BACKPRESSURE_BYTES = 32L * 1024L
        const val ADJUST_INTERVAL_MS = 500L
        const val RECOVERY_STABLE_MS = 4_000L
    }

    val maxFps: Int = if (enabled) min(userFps.coerceAtLeast(1), MAX_FPS) else userFps.coerceAtLeast(1)
    val floorFps: Int = min(maxFps, MIN_FPS)
    val bitrate: Int = if (enabled) min(userBitrate.coerceAtLeast(1), MAX_BITRATE) else userBitrate
    var targetFps: Int = maxFps
        private set
    private var emaWriteMs = -1.0
    private var pressure = 0
    private var lastAdjustMs = -1L
    private var stableSinceMs = -1L

    fun effectiveFps(baseFps: Int): Int =
        if (!enabled) baseFps.coerceAtLeast(1) else min(baseFps.coerceAtLeast(1), targetFps)

    fun recordWrite(writeMillis: Double, pendingBytes: Long, nowMillis: Long) {
        if (!enabled) return
        val sample = if (writeMillis.isFinite()) writeMillis.coerceAtLeast(0.0) else SLOW_WRITE_MS
        emaWriteMs = if (emaWriteMs < 0.0) sample else emaWriteMs * 0.75 + sample * 0.25
        if (lastAdjustMs < 0L) lastAdjustMs = nowMillis
        if (nowMillis - lastAdjustMs < ADJUST_INTERVAL_MS) return
        lastAdjustMs = nowMillis
        val pressured = emaWriteMs > SLOW_WRITE_MS || pendingBytes >= BACKPRESSURE_BYTES
        if (pressured) {
            pressure = min(4, pressure + 2)
            stableSinceMs = -1L
            if (targetFps > floorFps) targetFps--
            return
        }
        pressure = max(0, pressure - 1)
        if (pressure == 0 && targetFps < maxFps) {
            if (stableSinceMs < 0L) {
                stableSinceMs = nowMillis
            } else if (nowMillis - stableSinceMs >= RECOVERY_STABLE_MS) {
                targetFps++
                stableSinceMs = nowMillis
            }
        } else if (targetFps >= maxFps) {
            stableSinceMs = -1L
        }
    }
}
