package com.example.carwithin

import android.media.MediaCodec
import android.os.Bundle
import org.json.JSONObject

// Keep legacy controls independent from the two low-latency links.
data class NiuLatencyOptions(
    val enabled: Boolean = true, val trigger: Int = 64, val target: Int = 48, val retries: Int = 1,
    val adaptive: Boolean = true, val coalesce: Boolean = true, val latest: Boolean = true,
    val keepAlive: Boolean = true,
) {
    fun json() = JSONObject().put("enabled", enabled).put("trigger", trigger)
        .put("target", target).put("retries", retries).put("adaptive", adaptive)
        .put("coalesce", coalesce).put("latest", latest).put("keepAlive", keepAlive)

    companion object {
        fun load(json: JSONObject): NiuLatencyOptions {
            val trigger = json.optInt("trigger").takeIf { it in NiuFrameOptions.triggers } ?: 64
            return NiuLatencyOptions(json.optBoolean("enabled", true), trigger,
                minOf(trigger, json.optInt("target").takeIf { it in NiuFrameOptions.targets } ?: 48),
                json.optInt("retries").takeIf { it in 1..2 } ?: 1, json.optBoolean("adaptive", true),
                json.optBoolean("coalesce", true), json.optBoolean("latest", true), json.optBoolean("keepAlive", true))
        }
    }
}

// Local-only settings. Preset sharing never embeds a user's media.
data class NiuFrameOptions(
    val enabled: Boolean = true,
    val trigger: Int = 128,
    val target: Int = 60,
    val retries: Int = 2,
    val sticker: Boolean = false,
    val size: Int = 30,
    val speed: Int = 80,
    val dashboard: NiuLatencyOptions? = null,
    val phone: NiuLatencyOptions? = null,
    val efficientVideo: Boolean = true,
) {
    fun latency(ap: Boolean, hotspot: Boolean): NiuLatencyOptions? {
        if (!ap && !hotspot) return null
        val saved = if (ap) dashboard else phone
        return saved ?: if (trigger == 128 && target == 60 && retries == 2)
            NiuLatencyOptions(enabled = enabled)
        else NiuLatencyOptions(enabled, trigger, target, retries)
    }

    fun resolved(tuning: NiuLatencyOptions?) = if (tuning == null) this else
        copy(enabled = tuning.enabled, trigger = tuning.trigger, target = tuning.target, retries = tuning.retries)

    fun json() = JSONObject().put("enabled", enabled).put("trigger", trigger)
        .put("target", target).put("retries", retries).put("sticker", sticker)
        .put("efficientVideo", efficientVideo)
        .put("size", size).put("speed", speed).put("dashboard", dashboard?.json()).put("phone", phone?.json())

    companion object {
        val triggers = listOf(32, 48, 60, 64, 80, 96, 128, 160, 192, 256)
        val targets = listOf(24, 32, 40, 48, 60, 64, 80, 96, 128, 160, 192, 256)
        val sizes = listOf(10, 15, 20, 25, 30, 40, 50, 60, 70)
        val speeds = listOf(40, 60, 80, 100, 140, 180, 240, 320)
        fun load(json: JSONObject?): NiuFrameOptions {
            if (json == null) return NiuFrameOptions()
            val trigger = json.optInt("trigger").takeIf { it in triggers } ?: 128
            return NiuFrameOptions(json.optBoolean("enabled", true), trigger,
                minOf(trigger, json.optInt("target").takeIf { it in targets } ?: 60),
                json.optInt("retries").takeIf { it in 1..2 } ?: 2, json.optBoolean("sticker"),
                json.optInt("size").takeIf { it in sizes } ?: 30,
                json.optInt("speed").takeIf { it in speeds } ?: 80,
                json.optJSONObject("dashboard")?.let { NiuLatencyOptions.load(it) },
                json.optJSONObject("phone")?.let { NiuLatencyOptions.load(it) },
                json.optBoolean("efficientVideo", true))
        }
    }
}

// One sample per complete write. Ignore handshake time and isolated spikes.
internal class NiuWriteFeedback(private val maxFps: Int, private val maxRate: Int) {
    var level = 0
        private set
    private var slow = 0
    private var stableSince = -1L
    private var changedAt = -1000L
    val fps get() = minOf(maxFps, maxOf(5, maxFps * (4 - level) / 4))
    val rate get() = minOf(maxRate, maxOf(200_000, maxRate * (4 - level) / 4))

    fun record(ms: Double, now: Long): Boolean {
        if (ms > maxOf(40.0, 1500.0 / fps)) {
            stableSince = -1L
            slow++
            if (slow < 2 || level >= 3 || now - changedAt < 500) return false
            level++
        } else {
            slow = 0
            if (stableSince < 0) stableSince = now
            if (level == 0 || now - stableSince < 4000) return false
            level--
            stableSince = now
        }
        slow = 0
        changedAt = now
        return true
    }
}

internal class NiuPeakRate(cap: Int, private val config: NiuFrameOptions) {
    private var networkCap = cap
    private var sceneCap = Int.MAX_VALUE
    val cap get() = minOf(networkCap, sceneCap)

    fun setCeiling(value: Int) { networkCap = value }

    fun sceneTarget(value: Int): Int? {
        val old = cap
        sceneCap = value
        // A scene transition may only undo its own reduction.
        return cap.takeIf { rate > it || (rate == old && old < networkCap && it > old) }
    }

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
        // The first oversized frame gets an independent target, not a percentage of the scene discount.
        // If already below half of that budget, use the measured overshoot alone.
        val base = if (rate == sceneCap) minOf(networkCap, 2 * rate) else rate
        val scaled = base.toLong() * config.target * 1024 / (2L * maxOf(1, bytes))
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
class NiuFrameProtection(
    stream: NiuStreamOptions, cap: Int, fps: Int,
) {
    private val originalFps = fps
    private var scene: NiuSceneBudget? = null
    private var edges: NiuEdgeQuality? = null
    private var rateRejected = false
    private val tuning = stream.frames().latency(stream.dashboardAP(), stream.phoneHotspot())
    private val options = stream.frames().resolved(tuning)
    private val feedback = if (tuning?.adaptive == true) NiuWriteFeedback(fps, cap) else null
    val adaptive get() = feedback != null
    val latest = tuning?.latest == true && stream.activeDelayMs() == 0
    val summary = tuning?.let {
        "小牛大帧保护 ${it.enabled} ${it.trigger}/${it.target} KiB ×${it.retries} · 动态码率和帧率 ${it.adaptive} · 合并关键帧 ${it.coalesce} · 优先最新 $latest · 连接保活 ${it.keepAlive}"
    }
    private val quietSyncMs = stream.keyframeSeconds().coerceIn(1, 2) * 1000L
    private var lastKeyAt = -2000L

    fun effectiveFps(base: Int) = minOf(base, feedback?.fps ?: base, scene?.frameLimit ?: base)

    fun observe(codec: MediaCodec, detector: NiuMotionDetector, width: Int, height: Int, now: Long) {
        if (!options.efficientVideo || rateRejected || pending != null) return
        val budget = scene ?: NiuSceneBudget(width, height, originalFps).also { scene = it }
        val previous = budget.rateLimit
        budget.sample(detector.changedFraction(), now)
        if (previous != budget.rateLimit) {
            val target = policy.sceneTarget(budget.rateLimit)
            if (target != null && !setRate(codec, target, false)) {
                rateRejected = true
                scene = null
                policy.sceneTarget(Int.MAX_VALUE)
            }
        }
        val roi = edges ?: NiuEdgeQuality(width, height).also { edges = it }
        roi.update(codec, detector, !rateRejected && budget.rateLimit != Int.MAX_VALUE, now)
    }
    fun needsAutoSync(now: Long): Boolean {
        val quiet = scene?.frameLimit == 12 && tuning?.coalesce != false
        return now - lastKeyAt >= if (quiet) quietSyncMs else if (tuning?.coalesce == true) 800L else 0L
    }
    fun recordWrite(codec: MediaCodec, ms: Double, now: Long): String? {
        val control = feedback ?: return null
        val changed = control.record(ms, now)
        policy.setCeiling(control.rate)
        // If a peak already lowered the rate further, its own recovery respects this ceiling.
        if (policy.rate > policy.cap && !setRate(codec, policy.cap, false) && changed)
            return "小牛写入调节 · 编码器拒绝码率调整，帧率上限 ${control.fps} FPS"
        return if (changed) "小牛写入调节 · ${ms.toInt()} ms · 上限 ${control.fps} FPS / ${control.rate / 1000} kbps" else null
    }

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
        count == 0 || if (latest) idleMs >= 160L else !options.enabled || idleMs >= 80L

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
        if ((tuning?.coalesce == true || (options.efficientVideo && tuning == null)) && Avc.hasNal(data, 5)) lastKeyAt = now
        if (!options.enabled) {
            if (policy.rate < policy.cap) setRate(codec, policy.cap, false)
            return null
        }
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
