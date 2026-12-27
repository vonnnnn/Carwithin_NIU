package com.example.carwithin

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.os.Build
import android.os.Bundle

/** Session-local ceilings, always calculated from the original output geometry.
 * Raise immediately on motion. Wait for sustained calm before reducing either budget. */
internal class NiuSceneBudget(width: Int, height: Int, private val fps: Int) {
    private val pixels = width.toLong() * height
    private var previous = -1L
    private var busy = 0L
    private var moving = 0L
    var frameLimit = Int.MAX_VALUE
        private set
    var rateLimit = Int.MAX_VALUE
        private set

    fun sample(ratio: Double, now: Long) {
        val restart = previous < 0 || now - previous > 750
        previous = now
        if (restart || ratio > 0.08) busy = now
        if (restart || ratio > 0.005) moving = now
        frameLimit = when {
            now - busy < 1500 -> Int.MAX_VALUE
            now - moving < 2000 -> 30
            else -> 12
        }
        // Allow ~0.26 bits per pixel per frame, with room for labels on slow maps.
        rateLimit = if (frameLimit == Int.MAX_VALUE) Int.MAX_VALUE
            else maxOf(1_000_000L, pixels * minOf(frameLimit, fps) * 26 / 100).coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
    }
}

/** Reuse the sparse luma grid. Bias high-contrast edges only, without another bitmap read. */
internal class NiuEdgeQuality(private val width: Int, private val height: Int) {
    private var available: Boolean? = null
    private var nextUpdate = 0L
    private var active = false

    fun update(codec: MediaCodec, detector: NiuMotionDetector, calm: Boolean, now: Long) {
        if (Build.VERSION.SDK_INT < 35 || available == false || (!calm && !active) ||
            (calm && now < nextUpdate)) return
        try {
            if (available == null) available = codec.codecInfo.getCapabilitiesForType("video/avc")
                .isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_Roi)
            if (available != true) return
            val offsets = detector.edgeOffsets(width, height, calm)
            codec.setParameters(Bundle().apply { putByteArray(MediaCodec.PARAMETER_KEY_QP_OFFSET_MAP, offsets) })
            active = calm
            nextUpdate = now + 500
        } catch (_: RuntimeException) {
            available = false // Optional hint. Never restart the codec or the vehicle session.
        }
    }
}
