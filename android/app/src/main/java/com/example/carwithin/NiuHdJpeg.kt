package com.example.carwithin

import android.graphics.Bitmap
import androidx.annotation.Keep

/** Called on the already fitted BLE canvas. A missing codec never blocks system JPEG. */
@Keep
internal object NiuHdJpeg {
    private val available by lazy {
        runCatching { System.loadLibrary("navigationjpeg") }.isSuccess
    }

    private external fun encodeBitmap(
        bitmap: Bitmap, hint: Int, ceiling: Int, limit: Int, metadata: IntArray,
    ): ByteArray?

    fun prepare(
        bitmap: Bitmap, sourceBytes: Int, limit: Int, start: Int, previous: Int?, adaptive: Boolean,
    ): NiuBleImagePreparation.Ready? {
        if (!available || limit !in 1..NiuBleAdaptiveMaxImageBytes) return null
        // Respect the transfer controller's ceiling during congestion management.
        val ceiling = if (adaptive) start else (start + 20).coerceAtMost(100)
        val metadata = IntArray(2)
        val bytes = try {
            encodeBitmap(bitmap, previous ?: start, ceiling, limit, metadata)
        } catch (_: LinkageError) {
            null
        } ?: return null
        if (bytes.isEmpty() || bytes.size > limit) return null
        val header = niuBleInspectJpeg(bytes)
        if (!header.valid || !header.baseline || header.precision != 8 ||
            !header.hasSos || !header.hasEoi || header.sampling != NiuBleJpegSampling.YUV420 ||
            header.width != bitmap.width || header.height != bitmap.height
        ) return null
        return NiuBleImagePreparation.Ready(
            NiuBlePreparedImage(bytes, bitmap.width, bitmap.height, metadata[0], sourceBytes,
                limit, metadata[1], header),
        )
    }
}
