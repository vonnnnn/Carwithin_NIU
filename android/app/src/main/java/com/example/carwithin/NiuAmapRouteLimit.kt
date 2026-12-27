package com.example.carwithin

import org.json.JSONObject
import java.util.Locale

/**
 * AMap Web Service routing quota is one request per second. Keep a small
 * scheduling margin so adjacent requests from initial planning, manual retry
 * and automatic reroute never land in the same one-second quota bucket.
 */
internal const val NiuAmapRouteMinimumIntervalMs = 1_150L
internal const val NiuAmapRouteQpsRetryDelayMs = 1_300L
internal const val NiuAmapRouteMaxQpsRetries = 1

/**
 * Pure monotonic gate shared by every AMap v5 routing request path.
 * [delayUntilNextStart] reserves a start slot and returns how long the caller
 * must wait before issuing that request.
 */
internal class NiuAmapRouteRateLimiter(
    private val minimumIntervalMs: Long = NiuAmapRouteMinimumIntervalMs,
) {
    private val lock = Any()
    private var nextAllowedAtMs = Long.MIN_VALUE

    fun delayUntilNextStart(nowMs: Long): Long = synchronized(lock) {
        val start = maxOf(nowMs, nextAllowedAtMs)
        nextAllowedAtMs = start + minimumIntervalMs.coerceAtLeast(0L)
        (start - nowMs).coerceAtLeast(0L)
    }

    fun deferNextStartUntil(timeMs: Long) = synchronized(lock) {
        nextAllowedAtMs = maxOf(nextAllowedAtMs, timeMs)
    }
}

/**
 * Only a QPS/concurrency rejection is eligible for one bounded retry.
 * Daily quota, key or permission failures are never retried automatically.
 */
internal fun niuAmapIsQpsRateLimitResponse(json: String): Boolean {
    val root = runCatching { JSONObject(json) }.getOrNull() ?: return false
    if (root.optString("status") == "1") return false
    val code = root.optString("infocode").trim()
    val info = root.optString("info").uppercase(Locale.ROOT)
    return code == "10004" || info.contains("CUQPS") || info.contains("QPS") ||
        info.contains("TOO_FREQUENT")
}
