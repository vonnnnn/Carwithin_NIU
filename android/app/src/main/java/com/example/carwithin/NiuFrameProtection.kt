package com.example.carwithin

import android.media.MediaCodec
import android.os.Bundle
import org.json.JSONObject

// Local-only settings. Preset sharing never embeds a user's media.
data class NiuFrameOptions(
    val enabled: Boolean = true,
    val trigger: Int = 128,
    val target: Int = 60,
    val retries: Int = 2,
    val sticker: Boolean = false,
    val size: Int = 30,
    val speed: Int = 80,
) {
    fun json() = JSONObject().put("enabled", enabled).put("trigger", trigger)
        .put("target", target).put("retries", retries).put("sticker", sticker)
        .put("size", size).put("speed", speed)

    companion object {
        val triggers = listOf(32, 48, 60, 80, 96, 128, 160, 192, 256)
        val targets = listOf(24, 32, 40, 48, 60, 80, 96, 128, 160, 192, 256)
        val sizes = listOf(10, 15, 20, 25, 30, 40, 50, 60, 70)
        val speeds = listOf(40, 60, 80, 100, 140, 180, 240, 320)
        fun load(json: JSONObject?): NiuFrameOptions {
            if (json == null) return NiuFrameOptions()
            val trigger = json.optInt("trigger").takeIf { it in triggers } ?: 128
            return NiuFrameOptions(json.optBoolean("enabled", true), trigger,
                minOf(trigger, json.optInt("target").takeIf { it in targets } ?: 60),
                json.optInt("retries").takeIf { it in 1..2 } ?: 2, json.optBoolean("sticker"),
                json.optInt("size").takeIf { it in sizes } ?: 30,
                json.optInt("speed").takeIf { it in speeds } ?: 80)
        }
    }
}

internal class NiuPeakRate(private val cap: Int, private val config: NiuFrameOptions) {
    var rate = cap
        private set
    private var lastPeak = -10000L
    private var lastRaise = -10000L
    fun start(bytes: Int, now: Long): Boolean {
        if (!config.enabled || bytes <= config.trigger * 1024 || now - lastPeak < 500) return false
        lastPeak = now
        return true
    }
    fun lower(bytes: Int): Int? {
        val scaled = rate.toLong() * config.target * 1024 / (2L * maxOf(1, bytes))
        return maxOf(200000, scaled.toInt()).takeIf { it <= rate - 25000 }
    }
    fun adjust(value: Int) { rate = value }
    fun recovery(now: Long): Int? {
        if (rate >= cap || now - lastPeak < 6000 || now - lastRaise < 2000) return null
        lastRaise = now
        return minOf(cap, rate + maxOf(250000, (cap - rate + 1) / 2))
    }
}

/** Invoked on the codec thread after Annex B assembly, before the delivery delay queue.
 * Keep the previous output until a replacement IDR actually arrives. Some codecs
 * ignore a sync request. In that case send both frames in reference order. */
class NiuFrameProtection(private val options: NiuFrameOptions, cap: Int) {
    private val policy = NiuPeakRate(cap, options)
    private var pending: ByteArray? = null
    private var started = 0L
    private var original = 0
    private var attempts = 0
    private var events = 0
    private var misses = 0
    private var totalRetries = 0
    private var lastLog = -2000L
    var diagnostic: String? = null
        private set

    fun canSubmit(count: Int, idleMs: Long): Boolean =
        count == 0 || !options.enabled || idleMs >= 80L

    // If the fallback YUV encoder cannot take another input, keep the original
    // frame in the stream. The next encoder output can still reference it.
    fun abandonRetry() {
        pending = null
        misses++
        totalRetries--
    }

    private fun setRate(codec: MediaCodec, rate: Int, sync: Boolean): Boolean = try {
        codec.setParameters(Bundle().apply {
            putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, rate)
            if (sync) putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0)
        })
        policy.adjust(rate)
        true
    } catch (_: RuntimeException) { false }

    // null means send normally, empty means re-submit the same bitmap, otherwise
    // prepend the returned reference frame to this output.
    fun process(codec: MediaCodec, data: ByteArray, now: Long, canRetry: Boolean): ByteArray? {
        diagnostic = null
        if (!options.enabled) return null
        val previous = pending
        pending = null
        if (previous == null) {
            if (!policy.start(data.size, now)) {
                policy.recovery(now)?.let { rate ->
                    if (setRate(codec, rate, false)) diagnostic = "小牛大帧保护 · 码率恢复至 " + rate / 1000 + " kbps"
                    else diagnostic = "小牛大帧保护 · 编码器拒绝恢复码率，稍后重试"
                }
                return null
            }
            started = now
            original = data.size
            attempts = 0
            events++
        }
        val missingIDR = previous != null && !Avc.hasNal(data, 5)
        val target = options.target * 1024
        if (!missingIDR && canRetry && data.size > target && attempts < options.retries) {
            val next = policy.lower(data.size)
            if (next != null && setRate(codec, next, true)) {
                pending = data
                attempts++
                totalRetries++
                return ByteArray(0)
            }
        }
        if (missingIDR || data.size > target) misses++
        if (now - lastLog >= 1500) {
            lastLog = now
            diagnostic = "小牛大帧保护 #$events · $original → ${data.size} B · 重编 $attempts 次 · " +
                "${now - started} ms · ${policy.rate / 1000} kbps · 累计重编 $totalRetries，未达标 $misses" +
                if (missingIDR) " · 未返回 IDR，保留参考帧" else ""
        }
        return if (missingIDR) previous else null
    }
}
