package com.example.carwithin

import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/**
 * Session-scoped legacy BLE20 image scheduling for one explicitly selected NXT Play 2024
 * Bluetooth photo session. This object only builds and times already-authorized frames;
 * it never opens a radio, holds credentials, or substitutes for the shared session
 * protection/checksum path.
 */
internal object NiuBlePlayCompat {
    internal const val PROTOCOL_VERSION = 20
    internal const val FIRST_IMAGE_DELAY_MS = 1_300L
    internal const val INFO_OFFSET_MS = 150L
    internal const val FIRST_CHUNK_OFFSET_MS = 240L
    internal const val CHUNK_SPACING_MS = 16L
    internal const val OVERLAY_FIRST_MS = 900L
    internal const val OVERLAY_INTERVAL_MS = 5_000L
    internal const val BACKLOG_THRESHOLD = 8
    internal const val BACKLOG_EXTRA_MS = 250L

    internal data class FrameSpec(
        val offsetMs: Long,
        val header: ByteArray,
        val plaintext: ByteArray,
        val label: String,
    )

    internal fun supports(model: NiuPhotoModel?, protocolVersion: Int): Boolean =
        model == NiuPhotoModel.PLAY && protocolVersion == PROTOCOL_VERSION

    internal fun targetStartIntervalMs(chunks: Int): Long = when {
        chunks <= 6 -> 450L
        chunks <= 8 -> 550L
        else -> 650L
    }

    internal fun startIntervalMs(chunks: Int, userIntervalMs: Long, backlog: Int = 0): Long {
        val base = maxOf(userIntervalMs.coerceAtLeast(0L), targetStartIntervalMs(chunks))
        return base + if (backlog > BACKLOG_THRESHOLD) BACKLOG_EXTRA_MS else 0L
    }

    internal fun be32(value: Long): ByteArray = byteArrayOf(
        (value ushr 24).toByte(),
        (value ushr 16).toByte(),
        (value ushr 8).toByte(),
        value.toByte(),
    )

    internal fun checksum(bytes: ByteArray, count: Int): Byte {
        var sum = 0
        for (index in 0 until count) sum = (sum + (bytes[index].toInt() and 0xFF)) and 0xFF
        return sum.toByte()
    }

    internal fun encodeProtected(
        header: ByteArray,
        plaintext: ByteArray,
        protect: (ByteArray) -> ByteArray?,
    ): ByteArray? {
        if (header.size != 3 || plaintext.size != 16) return null
        val protected = try {
            protect(plaintext.copyOf())
        } catch (_: RuntimeException) {
            null
        } ?: return null
        if (protected.size != 16) return null
        val frame = ByteArray(20)
        header.copyInto(frame, 0)
        protected.copyInto(frame, 3)
        frame[19] = checksum(frame, 19)
        return frame
    }

    /**
     * Fixed offsets from the compatibility session start. Timestamp fields use this
     * session's fresh Unix seconds, never captured fixture values.
     */
    internal fun initializationSpecs(nowSeconds: Long): List<FrameSpec>? {
        if (nowSeconds < 0L || nowSeconds > 0xFFFF_FFFFL - 60L) return null
        val now = be32(nowSeconds)
        val later = be32(nowSeconds + 60L)
        fun hex(value: String): ByteArray = NiuKqiCrypto.hexToBytes(value)
        fun zeros(count: Int) = ByteArray(count)
        fun plain(vararg parts: ByteArray): ByteArray {
            val out = ByteArray(16)
            var offset = 0
            for (part in parts) {
                if (offset + part.size > out.size) return out
                part.copyInto(out, offset)
                offset += part.size
            }
            return out
        }
        val repeat664 = plain(hex("40004d40010941000810000010000610"))
        val repeat711 = plain(hex("000710000c"), zeros(11))
        val repeat825 = plain(hex("440005"), zeros(13))
        return listOf(
            FrameSpec(337L, hex("012200"), plain(hex("4400040000000c"), zeros(9)), "进入图片导航"),
            FrameSpec(
                394L,
                hex("010500"),
                plain(hex("0000000f"), now, later, hex("0000000f")),
                "状态查询",
            ),
            FrameSpec(
                459L,
                hex("012200"),
                plain(hex("40004f"), now, zeros(9)),
                "时间戳同步",
            ),
            FrameSpec(
                509L,
                hex("012100"),
                plain(hex("44000541001d"), zeros(10)),
                "导航状态读取",
            ),
            FrameSpec(664L, hex("012101"), repeat664, "导航初始化 1"),
            FrameSpec(711L, hex("010100"), repeat711, "导航初始化 2"),
            FrameSpec(825L, hex("012100"), repeat825, "导航初始化 3"),
            FrameSpec(962L, hex("012101"), repeat664.copyOf(), "导航初始化 4"),
            FrameSpec(1039L, hex("010100"), repeat711.copyOf(), "导航初始化 5"),
            FrameSpec(1210L, hex("012100"), repeat825.copyOf(), "导航初始化 6"),
        )
    }

    internal val overlayHeaders: List<ByteArray> = listOf(
        NiuKqiCrypto.hexToBytes("012203"),
        NiuKqiCrypto.hexToBytes("010202"),
        NiuKqiCrypto.hexToBytes("010201"),
        NiuKqiCrypto.hexToBytes("010200"),
    )

    /** 64-byte navigation-overlay cleanup block, zero padded after the local time fields. */
    internal fun overlayPlaintext(hour: Int, minute: Int): ByteArray {
        require(hour in 0..23 && minute in 0..59)
        val payload = ByteArray(64)
        var offset = 0
        fun putHex(value: String) {
            val bytes = NiuKqiCrypto.hexToBytes(value)
            bytes.copyInto(payload, offset)
            offset += bytes.size
        }
        putHex("1000260001")
        putHex("1000290000")
        putHex("10002500")
        putHex("1000270000")
        putHex("100028")
        payload[offset++] = hour.toByte()
        payload[offset++] = minute.toByte()
        putHex("10002a")
        return payload
    }

    internal fun overlaySpecs(hour: Int, minute: Int): List<Pair<ByteArray, ByteArray>> =
        payloadSpecs(overlayPlaintext(hour, minute))

    /** Splits one encrypted 64-byte navigation field block into the four v20 frames. */
    internal fun payloadSpecs(payload: ByteArray): List<Pair<ByteArray, ByteArray>> {
        require(payload.size == 64)
        return overlayHeaders.mapIndexed { index, header ->
            header to payload.copyOfRange(index * 16, index * 16 + 16)
        }
    }

    internal fun protectedFrames20(
        payload: ByteArray,
        protect: (ByteArray) -> ByteArray?,
    ): List<ByteArray>? {
        val out = ArrayList<ByteArray>(4)
        for ((header, plaintext) in payloadSpecs(payload)) {
            out += encodeProtected(header, plaintext, protect) ?: return null
        }
        return out
    }

    internal fun frames21(fields: List<ByteArray>): List<ByteArray> =
        fields.map { field -> NiuPhotoEntryFrame.bigFrame(NiuPhotoEntryFrame.COMMAND, field) }

    /**
     * Protocol 21 compatibility cleanup reuses the verified Play cleanup field values, but
     * sends each ordinary navigation field as a 5A A5 reversible field-write frame. No AES
     * block and no legacy Play control header is used on protocol 21.
     */
    internal fun overlayFields21(hour: Int, minute: Int): List<ByteArray> {
        require(hour in 0..23 && minute in 0..59)
        fun hex(value: String): ByteArray = NiuKqiCrypto.hexToBytes(value)
        return listOf(
            hex("1000260001"),
            hex("1000290000"),
            hex("10002500"),
            hex("1000270000"),
            hex("100028") + byteArrayOf(hour.toByte(), minute.toByte()),
            hex("10002a"),
        )
    }

    internal fun overlayFrames21(hour: Int, minute: Int): List<ByteArray> =
        frames21(overlayFields21(hour, minute))
}

internal object NiuPlayCompatScheduler {
    private val executor: ScheduledExecutorService by lazy {
        Executors.newSingleThreadScheduledExecutor { runnable ->
            Thread(runnable, "niu-play-compat").apply { isDaemon = true }
        }
    }

    fun schedule(delayMillis: Long, action: () -> Unit): ScheduledFuture<*> =
        executor.schedule(action, delayMillis.coerceAtLeast(1L), TimeUnit.MILLISECONDS)
}

internal data class NiuPlayCompatResult(
    val success: Boolean,
    val cancelled: Boolean,
    val byteCount: Int,
    val chunks: Int,
    val writtenChunks: Int,
    val ackGroups: Int,
    val businessConfirmed: Boolean,
    val stage: String?,
    val reason: String?,
)

internal sealed interface NiuPlayCompatStartResult {
    data class Started(val id: Long) : NiuPlayCompatStartResult
    data class Rejected(val reason: String) : NiuPlayCompatStartResult
}
