package com.example.carwithin

import android.content.SharedPreferences

// Only the authorized session owns the control key. Never log or save it.
// v2.1 reuses the same authorized image channel but sends plain v21 start/info/chunk frames
// (no legacy AES transform and no v20-only preparation/write commands).
internal class NiuWindPhotoChannel(
    override val boundContext: NiuLiveConnectionContext,
    override val mtu: Int,
    private val canBus: Boolean? = null,
    private val currentKey: () -> String?,
) : NiuKqiBoundMixedWriteProvider, NiuBleNavigationModule {
    override val connectionId = boundContext.generation
    override val protocolVersion = boundContext.protocolVersion
    override val checksum = NiuNavigationChecksumCapability(v3 = true, v4 = false)
    override val target = requireNotNull(checksum.target)
    override val navigationModule get() = this
    override val supportsV21: Boolean get() = protocolVersion == 21
    @Volatile private var stopped = false

    internal val navigationCanBus: Boolean? get() = canBus

    /** Protocol 2.1 entry/exit field write only while this exact grant is still live. */
    internal fun navigationEntryFrame(action: NiuPhotoEntryAction): ByteArray? {
        if (protocolVersion != 21 || stopped || !isReady()) return null
        val bus = canBus ?: return null
        return NiuPhotoEntryFrame.frame(bus, action)
    }

    private fun authorizedSession(): String? {
        if (stopped || protocolVersion !in setOf(10, 20, 21) ||
            protocolVersion != boundContext.protocolVersion ||
            connectionId <= 0 || mtu !in 23..517) return null
        return currentKey()
    }

    private fun key(): String? {
        val session = authorizedSession() ?: return null
        // v2.1 frames are not legacy-AES protected; a live authorized session reference is
        // still required for readiness. 10/20 keep the exact 16-byte key check.
        if (protocolVersion == 21) return session
        return session.takeIf { runCatching { NiuKqiCrypto.keyBytes(it).size == 16 }.getOrDefault(false) }
    }
    override fun isReady() = key() != null
    private fun transform(block: ByteArray, decrypt: Boolean): ByteArray? {
        if (protocolVersion != 10 && protocolVersion != 20) return null
        if (block.size != 16) return null
        val secret = key() ?: return null
        val hex = NiuKqiCrypto.bytesToHex(block)
        return NiuKqiCrypto.hexToBytes(if (decrypt) NiuKqiCrypto.aesDecryptHex(hex, secret)
            else NiuKqiCrypto.aesEncryptHex(hex, secret))
    }
    override fun protect(block: ByteArray) = transform(block, false)
    override fun unprotect(block: ByteArray) = transform(block, true)
    // Only these two navigation operations are allowed before the first photo.
    enum class Preparation(val label: String, val command: Int) {
        ENTER("进入图片导航", 0x22), STATUS("读取导航状态", 0x21);

        fun reply(frame: ByteArray): Boolean? {
            if (frame.size != 20 || frame[0].toInt() != 1 || frame[2].toInt() != 0 ||
                frame.take(19).sum().toByte() != frame[19]) return null
            val op = frame[1].toInt() and 255
            return when (op) {
                command + 0x80, command + 0x60 -> true
                command + 0xA0, command + 0xC0 -> false
                else -> null
            }
        }
    }

    fun prepareFrame(stage: Preparation): ByteArray? {
        if (protocolVersion != 20) return null
        val body = ByteArray(16)
        body[0] = 0x44
        if (stage == Preparation.ENTER) {
            body[2] = 4
            body[6] = 12
        } else {
            body[2] = 5
        }
        val encrypted = protect(body) ?: return null
        val frame = byteArrayOf(1, stage.command.toByte(), 0) + encrypted
        return frame + frame.sum().toByte()
    }

    override fun beginTransfer(start: NiuBleFileEvent.TransferStart) = false // two control replies required
    override fun abortTransfer(reason: String) { stopped = true }
    override fun wake() = Unit // routed by NiuKqiImageHandoff
}

internal fun niuWindPhotoValid(bytes: ByteArray, settings: NiuBleSettings): Boolean {
    if (settings.photoOptions == null) return false
    val limit = settings.photoMaxBytes
    return settings.imageWidth in 64..1024 && settings.imageHeight in 64..1024 &&
        bytes.size in 4..limit && bytes[bytes.size - 2] == 0xff.toByte() && bytes.last() == 0xd9.toByte() &&
        niuBleJpegPreflight(niuBleInspectJpeg(bytes), settings.imageWidth, settings.imageHeight, bytes.size, limit).sendable
}

internal enum class NiuPhotoField(val title: String, val unit: String, val range: IntRange, val initial: Int) {
    WIDTH("图片宽度", "px", 64..1024, 345),
    HEIGHT("图片高度", "px", 64..1024, 255),
    LIMIT("图片大小上限", "字节", 1024..9216, 9216),
    FIRST("首图 JPEG 质量", "%", 1..100, 40),
    NEXT("后续 JPEG 质量", "%", 1..100, 30),
    INTERVAL("最短发送间隔", "ms", 0..60000, 300),
    PAYLOAD("分片载荷上限", "字节", 64..501, 501),
    GROUP("每组确认片数", "片", 1..30, 30);
}

internal enum class NiuPhotoModel(val title: String) {
    WIND("小牛 NX 风速 2026 4.3 寸"),
    FX_WIND("小牛 FX 风速 2026 4.3 寸"),
    NX_WIND_PLUS("小牛 NX 风速 Plus 2026 4.3 寸"),
    FX_WIND_PLUS("小牛 FX 风速 Plus 2026 4.3 寸"),
    MT_SPORT_2026("小牛 MT Sport 2026 4.3 寸"),
    NL_CITI_2025("小牛 NL Citi 2025 4.3 寸"),
    NLT_CITI_2025("小牛 NLT Citi 2025 4.3 寸"),
    NST_SPORT_2025("小牛 NST Sport 2025 4.3 寸"),
    NST_CITI_2026("小牛 NST Citi 2026 4.3 寸"),
    FS_CITI_2026("小牛 FS Citi 2026 4.3 寸"),
    FXT_SPORT("小牛 FXT Sport 2025 5 寸"),
    NXT_SPORT("小牛 NXT Sport 2025 5 寸"),
    PLAY("小牛 NXT Play 2024 5 寸"),
    NXT2_CITI_2026("小牛 NXT2 Citi 2026 5 寸"),
    NXT2_SPORT_2026("小牛 NXT2 Sport 2026 5 寸"),
    NX_MARATHON_2026("小牛 NX 马拉松 2026 5 寸");

    companion object { val sizePresets = listOf(4096, 6144, 9216) }

    val isWind get() = this == WIND || this == FX_WIND
    val isUnverifiedNew get() = this == NX_WIND_PLUS || this == FX_WIND_PLUS
    val skipSameByDefault get() = isWind || this == FS_CITI_2026
    // Matches the README vehicle table. Transfer policy is independent of this badge.
    val needsVerification: Boolean
        get() = when (this) {
            WIND, MT_SPORT_2026, NLT_CITI_2025, NST_SPORT_2025, FXT_SPORT, PLAY -> false
            else -> true
        }
    val isExplicitlyUnverified get() = needsVerification
    val showsVerificationBadge get() = needsVerification
    val listVerificationText: String? get() = if (needsVerification) "未验证" else null
    val detailVerificationText: String? get() = listVerificationText

    fun initial(field: NiuPhotoField): Int {
        if (this == NST_SPORT_2025) return NLT_CITI_2025.initial(field)
        if (this == FS_CITI_2026) return WIND.initial(field)
        if (this == NL_CITI_2025 || this == NLT_CITI_2025 || this == NST_CITI_2026) return MT_SPORT_2026.initial(field)
        if (this == NXT2_CITI_2026 || this == NXT2_SPORT_2026 || this == NX_MARATHON_2026) return when (field) {
            NiuPhotoField.FIRST -> 50
            NiuPhotoField.NEXT -> 70
            NiuPhotoField.INTERVAL -> 300
            NiuPhotoField.PAYLOAD -> 494
            else -> field.initial
        }
        return when {
            (this == PLAY || isUnverifiedNew) && field == NiuPhotoField.LIMIT -> 3500
            !isWind && field == NiuPhotoField.FIRST -> 50
            this == MT_SPORT_2026 && field == NiuPhotoField.NEXT -> 70
            else -> field.initial
        }
    }
}

internal fun niuPhotoSizeLabel(bytes: Int): String {
    val kib = if (bytes % 1024 == 0) (bytes / 1024).toString()
        else String.format(java.util.Locale.ROOT, "%.2f", bytes / 1024.0)
    return "$kib KiB · $bytes 字节"
}

internal data class NiuPhotoOptions(
    val model: NiuPhotoModel = NiuPhotoModel.WIND,
    val values: Map<NiuPhotoField, Int> = emptyMap(),
    val skipSame: Boolean = model.skipSameByDefault,
    val adaptive: Boolean = false,
    val adaptiveTransfer: Boolean = false,
    val autoReconnect: Boolean = false,
    val stretchVideo: Boolean = true,
    val compensation: NiuAspectCompensation = NiuAspectCompensation(enabled = true),
    val hdNavigation: Boolean = true,
) {
    operator fun get(field: NiuPhotoField): Int =
        values[field]?.takeIf { it in field.range } ?: model.initial(field)

    fun intervalMs(chunks: Int): Long {
        val base = get(NiuPhotoField.INTERVAL)
        return if (adaptive) base + (if (chunks > 8) 200L else if (chunks > 6) 100L else 0L) else base.toLong()
    }

    fun remainingDelayMs(chunks: Int, elapsedMs: Long): Long =
        (intervalMs(chunks) - elapsedMs).coerceAtLeast(0L)

    fun applyTo(base: NiuBleSettings) = base.copy(
        imageProfile = NiuBleImageProfile.ADAPTIVE_NAVIGATION, protocolVersion = 0,
        imageWidth = get(NiuPhotoField.WIDTH), imageHeight = get(NiuPhotoField.HEIGHT),
        firstQuality = get(NiuPhotoField.FIRST), subsequentQuality = get(NiuPhotoField.NEXT),
        payloadLimit = get(NiuPhotoField.PAYLOAD), ackGroupSize = get(NiuPhotoField.GROUP),
        photoOptions = this,
    )
}

internal val NiuBleSettings.photoMaxBytes: Int
    get() = photoOptions?.get(NiuPhotoField.LIMIT) ?: NiuBleAdaptiveMaxImageBytes

internal fun NiuBleSettings.withPhotoLimit(limit: Int): NiuBleSettings {
    val options = photoOptions ?: return this
    val clamped = limit.coerceIn(NiuPhotoField.LIMIT.range.first, NiuPhotoField.LIMIT.range.last)
    return copy(photoOptions = options.copy(values = options.values + (NiuPhotoField.LIMIT to clamped)))
}

internal fun niuPhotoOptionsHaveFactoryOverrides(prefs: SharedPreferences, model: NiuPhotoModel): Boolean {
    val prefix = model.name + "."
    if (NiuPhotoField.entries.any { prefs.contains(prefix + it.name) }) return true
    if (model == NiuPhotoModel.WIND && prefs.contains("fast")) return true
    return listOf(
        "skipSame", "adaptive", "adaptiveTransfer", "hdNavigation", "autoReconnect", "stretchVideo",
        "aspectEnabled", "aspectX", "aspectY",
    ).any { prefs.contains(prefix + it) }
}

/** Restores the base model's shared factory image/send settings; other models stay untouched. */
internal fun niuResetPhotoOptionsToFactory(prefs: SharedPreferences, model: NiuPhotoModel) {
    val prefix = model.name + "."
    val edit = prefs.edit()
    NiuPhotoField.entries.forEach { edit.remove(prefix + it.name) }
    listOf(
        "skipSame", "adaptive", "adaptiveTransfer", "hdNavigation", "autoReconnect", "stretchVideo",
        "aspectEnabled", "aspectX", "aspectY",
    ).forEach { edit.remove(prefix + it) }
    if (model == NiuPhotoModel.WIND) edit.remove("fast")
    edit.apply()
}
