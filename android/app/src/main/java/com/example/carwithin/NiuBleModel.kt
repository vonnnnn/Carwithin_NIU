package com.example.carwithin

/**
 * Pure bookkeeping for the standalone NIU BLE screen. It deliberately holds no Android
 * types so duplicate/stale-callback behavior can be covered by JVM tests.
 */
internal const val NiuBleMaxDevices = 40
internal const val NiuBleMaxServices = 24
internal const val NiuBleMaxCharacteristics = 32
internal const val NiuBleScanTimeoutMs = 12_000L
internal const val NiuBleConnectTimeoutMs = 12_000L
internal const val NiuBleDiscoveryTimeoutMs = 8_000L

internal const val NiuBlePropertyBroadcast = 0x01
internal const val NiuBlePropertyRead = 0x02
internal const val NiuBlePropertyWriteNoResponse = 0x04
internal const val NiuBlePropertyWrite = 0x08
internal const val NiuBlePropertyNotify = 0x10
internal const val NiuBlePropertyIndicate = 0x20
internal const val NiuBlePropertySignedWrite = 0x40
internal const val NiuBlePropertyExtended = 0x80

internal const val NiuBleImageWidth = 345
internal const val NiuBleImageHeight = 255
internal const val NiuBleImageMinBytes = 2048
internal const val NiuBleExampleProtocolVersion = 21
internal const val NiuBleExampleMtu = 100

internal enum class NiuBleConnectionPhase {
    IDLE,
    CONNECTING,
    CONNECTED,
    SERVICE_DETECTED,
    DISCONNECTED,
    ERROR,
}

internal fun niuBleConnectionPhaseText(
    phase: NiuBleConnectionPhase,
    detectedVersion: Int?,
): String = when (phase) {
    NiuBleConnectionPhase.IDLE -> "尚未连接蓝牙；仅扫描与发现 GATT。"
    NiuBleConnectionPhase.CONNECTING -> "正在连接蓝牙（仅 GATT）…"
    NiuBleConnectionPhase.CONNECTED -> "仅 GATT 已连接，正在发现服务…"
    NiuBleConnectionPhase.SERVICE_DETECTED -> if (detectedVersion != null) {
        "仅 GATT；已识别小牛服务（协议版本 $detectedVersion，按服务推断），等待授权车辆会话。蓝牙投屏会自动订阅通知，尚未发送图片。"
    } else {
        "仅 GATT 服务发现；未识别到小牛服务。通知保持关闭，也不发送文件。"
    }
    NiuBleConnectionPhase.DISCONNECTED -> "蓝牙连接已断开。"
    NiuBleConnectionPhase.ERROR -> "蓝牙连接或服务发现失败。"
}

internal data class NiuBleDevice(
    val address: String,
    val name: String?,
    val rssi: Int,
) {
    val displayName: String get() = niuBleDisplayName(name)
    val shortId: String get() = niuBleShortId(address)
}

internal data class NiuBleCharacteristic(
    val uuid: String,
    val properties: Int,
)

internal data class NiuBleService(
    val uuid: String,
    val characteristics: List<NiuBleCharacteristic>,
    val characteristicsChecked: Boolean = true,
)

internal data class NiuBleServiceMatch(
    val serviceUuid: String,
    val protocolVersion: Int,
    val requiredCharacteristicUuids: List<String>,
    val hasBothCharacteristics: Boolean?,
)

internal data class NiuBleProtocolService(
    val serviceUuid: String,
    val protocolVersion: Int,
    val characteristicUuids: List<String>,
)

internal val niuBleProtocolServices = listOf(
    NiuBleProtocolService(
        "8ec94e30-f315-4f60-9fb8-838830daea50",
        10,
        listOf(
            "8ec94e31-f315-4f60-9fb8-838830daea50",
            "8ec94e32-f315-4f60-9fb8-838830daea50",
        ),
    ),
    NiuBleProtocolService(
        "8ec94e30-f315-4f60-9fb8-838830daea51",
        20,
        listOf(
            "8ec94e31-f315-4f60-9fb8-838830daea51",
            "8ec94e32-f315-4f60-9fb8-838830daea51",
        ),
    ),
    NiuBleProtocolService(
        "8ec94e30-f315-4f60-9fb8-838830daea52",
        21,
        listOf(
            "8ec94e31-f315-4f60-9fb8-838830daea52",
            "8ec94e32-f315-4f60-9fb8-838830daea52",
        ),
    ),
)

/**
 * Exact, case-insensitive service match in version priority order. Only the 8ec94e30
 * service families identify an NIU protocol; HID 1812 and wrong suffixes never do.
 */
internal fun niuBleDetectServices(services: List<NiuBleService>): List<NiuBleServiceMatch> {
    return niuBleProtocolServices.mapNotNull { definition ->
        val service = services.firstOrNull {
            it.uuid.trim().equals(definition.serviceUuid, ignoreCase = true)
        } ?: return@mapNotNull null
        val checked = service.characteristicsChecked
        val characteristicUuids = service.characteristics
            .map { it.uuid.trim().lowercase() }
            .toSet()
        val hasBoth = if (!checked) null else definition.characteristicUuids.all {
            characteristicUuids.contains(it.lowercase())
        }
        NiuBleServiceMatch(
            serviceUuid = definition.serviceUuid,
            protocolVersion = definition.protocolVersion,
            requiredCharacteristicUuids = definition.characteristicUuids,
            hasBothCharacteristics = hasBoth,
        )
    }
}

internal fun niuBleDetectedProtocolVersion(matches: List<NiuBleServiceMatch>): Int? =
    matches.firstOrNull()?.protocolVersion

internal fun niuBleMatchStatus(match: NiuBleServiceMatch): String = when (match.hasBothCharacteristics) {
    null -> "配套特征：还未检查"
    true -> "配套特征：齐全"
    false -> "配套特征：缺少配套特征"
}

/** Discovery-only property flags; this never reads or subscribes to a characteristic. */
internal fun niuBlePropertyLabels(properties: Int): List<String> {
    val labels = mutableListOf<String>()
    if (properties and NiuBlePropertyRead != 0) labels += "读取"
    if (properties and NiuBlePropertyWrite != 0) labels += "写入"
    if (properties and NiuBlePropertyWriteNoResponse != 0) labels += "无响应写入"
    if (properties and NiuBlePropertyNotify != 0) labels += "通知"
    if (properties and NiuBlePropertyIndicate != 0) labels += "指示"
    if (properties and NiuBlePropertyBroadcast != 0) labels += "广播"
    if (properties and NiuBlePropertySignedWrite != 0) labels += "签名写入"
    if (properties and NiuBlePropertyExtended != 0) labels += "扩展属性"
    return if (labels.isEmpty()) listOf("无标准属性") else labels
}

internal data class NiuBleImageSummary(
    val quality: Int,
    val byteCount: Int,
    val tooSmall: Boolean,
    val metadataHex: String,
    val fileInfoHex: String,
    val payloadBudget: Int,
    val chunkCount: Int,
    val lastChunkBytes: Int,
    val ackGroupSize: Int,
    val ackBatches: Int,
    val sum16: Int,
)

/** 12-byte big-endian navigation-image metadata from the offline reference format. */
internal fun niuBleMetadata(
    width: Int = NiuBleImageWidth,
    height: Int = NiuBleImageHeight,
    length: Int,
): ByteArray {
    val safeWidth = width.coerceIn(0, 0xFFFF)
    val safeHeight = height.coerceIn(0, 0xFFFF)
    val safeLength = length.coerceAtLeast(0)
    return byteArrayOf(
        (safeWidth ushr 8).toByte(),
        safeWidth.toByte(),
        (safeHeight ushr 8).toByte(),
        safeHeight.toByte(),
        (safeLength ushr 24).toByte(),
        (safeLength ushr 16).toByte(),
        (safeLength ushr 8).toByte(),
        safeLength.toByte(),
        0,
        1,
        0,
        0,
    )
}

internal fun niuBleHex(bytes: ByteArray): String =
    bytes.joinToString(" ") { "%02X".format(it.toInt() and 0xFF) }

/** Android observed ATT MTU is capped at 512 before subtracting the protocol overhead. */
internal const val NiuBleAttMtuCap = 512
internal const val NiuBleLegacyMaxPayload = 501

/** Legacy 10/20 observed-ATT overhead after the 512-byte ATT cap: 8 protocol + 3 ATT bytes. */
internal const val NiuBleLegacyMtuOverhead = 11
internal const val NiuBleV21AttMtuOverhead = 18

/**
 * Observed v2.1 JPEG payload ceiling on 08: each `sendNewGenJpeg` slice carries at most 494
 * JPEG bytes; the 15-byte v21 envelope makes a 509-byte frame, still within the generic
 * 512-byte encoder capability. Only the v21 send path applies this cap; 10/20 stay unchanged.
 */
internal const val NiuBleV21MaxPayload = 494
internal const val NiuBleV21FrameOverhead = 15
internal const val NiuBleV21CompatibleMaxFrameBytes = NiuBleV21MaxPayload + NiuBleV21FrameOverhead

/**
 * Example payload budget formula, kept independent of any real negotiated MTU.
 * Versions 10/20 keep the existing 8-byte protocol deduction, apply the native 3-byte ATT
 * header deduction for every negotiated MTU and never exceed 501 JPEG bytes. Version 21
 * keeps its 15-byte envelope deduction and never exceeds the 494-byte JPEG payload cap.
 */
/**
 * Observed Android ATT MTU budget (different source from the iOS/task `mtu_size` formula).
 * For ATT MTU above the minimum 23, cap the observed MTU at 512 first: legacy 10/20 subtract
 * 11 (full 501 bytes), v2.1 subtract 18 (full 494 bytes). Never pass a task `mtu_size` here.
 */
internal fun niuBlePayloadBudget(mtu: Int, protocolVersion: Int): Int {
    if (protocolVersion >= 21) {
        if (mtu <= 23) return minOf(NiuBleV21MaxPayload, mtu - NiuBleV21FrameOverhead).coerceAtLeast(0)
        val capped = mtu.coerceAtMost(NiuBleAttMtuCap)
        return minOf(NiuBleV21MaxPayload, capped - NiuBleV21AttMtuOverhead).coerceAtLeast(0)
    }
    val capped = mtu.coerceAtMost(NiuBleAttMtuCap)
    return minOf(NiuBleLegacyMaxPayload, capped - NiuBleLegacyMtuOverhead).coerceAtLeast(0)
}

/**
 * Adaptive navigation task contract: the authorized session supplies the task `mtu_size`,
 * not the OS `maximumWriteValueLength`. Usable bytes are mtu_size - 16 for v1/v2 (10/20)
 * and mtu_size - 20 for v2.1 (21). No legacy deduction is applied on top, and non-positive
 * results must be rejected by the caller.
 */
internal fun niuBleTaskPayloadBudget(mtuSize: Int, protocolVersion: Int): Int =
    mtuSize - if (protocolVersion >= 21) 20 else 16

internal fun niuBleChunkCount(byteCount: Int, payloadBudget: Int): Int {
    if (byteCount <= 0 || payloadBudget <= 0) return 0
    return (byteCount + payloadBudget - 1) / payloadBudget
}

internal fun niuBleLastChunkBytes(byteCount: Int, payloadBudget: Int): Int {
    if (byteCount <= 0 || payloadBudget <= 0) return 0
    val remainder = byteCount % payloadBudget
    return if (remainder == 0) payloadBudget else remainder
}

/** The tail group is acknowledged too, so a non-empty run always has at least one batch. */
internal fun niuBleAckBatches(chunkCount: Int, groupSize: Int = NiuBleImageFrame.MAX_CHUNKS_PER_GROUP): Int =
    if (chunkCount <= 0 || groupSize <= 0) 0 else (chunkCount + groupSize - 1) / groupSize

internal fun niuBleSum16(bytes: ByteArray): Int {
    var sum = 0
    for (byte in bytes) sum = (sum + (byte.toInt() and 0xFF)) and 0xFFFF
    return sum
}

/** Speed is intentionally absent offline; null means the fast/safe interval. */
internal fun niuBleImageIntervalMillis(
    speedKmh: Double?,
    slowMillis: Long = 2_000L,
    fastMillis: Long = 3_000L,
): Long = if (speedKmh != null && speedKmh < 30.0) slowMillis else fastMillis

/** Adaptive navigation profile: a single image must never exceed this many JPEG bytes. */
internal const val NiuBleAdaptiveMaxImageBytes = 9 * 1024
internal const val NiuBleAdaptiveFirstQuality = 40
internal const val NiuBleAdaptiveSubsequentQuality = 60
internal const val NiuBleAdaptiveMinQuality = 1

internal data class NiuBleAdaptiveJpegResult(
    val bytes: ByteArray?,
    val quality: Int?,
    val attempts: Int,
    val reason: String? = null,
    val exceededBudget: Boolean = false,
) {
    val success: Boolean get() = bytes != null
}

/**
 * Deterministic adaptive JPEG sizing. It starts at [startQuality], then binary-searches
 * lower qualities and keeps the highest result that fits [maxBytes]. At most 10 search
 * steps are used; a final minimum-quality attempt is made before failing explicitly.
 * The encoder is injected so tests never need a hardware codec. Android JPEG quality is an
 * integer percentage, so the final fallback is the minimum 1% rather than a float step.
 */
internal fun niuBleAdaptiveJpeg(
    maxBytes: Int = NiuBleAdaptiveMaxImageBytes,
    startQuality: Int = NiuBleAdaptiveFirstQuality,
    encode: (Int) -> ByteArray?,
): NiuBleAdaptiveJpegResult {
    if (maxBytes <= 0) return NiuBleAdaptiveJpegResult(null, null, 0, "图片上限无效")
    val first = startQuality.coerceIn(NiuBleAdaptiveMinQuality, 100)
    var attempts = 0
    fun attempt(quality: Int): ByteArray? {
        attempts++
        return try {
            encode(quality)?.takeIf { it.isNotEmpty() }
        } catch (_: RuntimeException) {
            null
        }
    }
    val initial = attempt(first)
        ?: return NiuBleAdaptiveJpegResult(null, null, attempts, "JPEG 编码失败")
    if (initial.size <= maxBytes) {
        return NiuBleAdaptiveJpegResult(initial, first, attempts)
    }
    var low = NiuBleAdaptiveMinQuality
    var high = first - 1
    var best: Pair<ByteArray, Int>? = null
    var iterations = 0
    while (low <= high && iterations < 10) {
        iterations++
        val mid = (low + high) / 2
        val candidate = attempt(mid)
            ?: return NiuBleAdaptiveJpegResult(null, null, attempts, "JPEG 编码失败")
        if (candidate.size <= maxBytes) {
            best = candidate to mid
            low = mid + 1
        } else {
            high = mid - 1
        }
    }
    best?.let { return NiuBleAdaptiveJpegResult(it.first, it.second, attempts) }
    if (first > NiuBleAdaptiveMinQuality) {
        val fallback = attempt(NiuBleAdaptiveMinQuality)
            ?: return NiuBleAdaptiveJpegResult(null, null, attempts, "JPEG 编码失败")
        if (fallback.size <= maxBytes) {
            return NiuBleAdaptiveJpegResult(fallback, NiuBleAdaptiveMinQuality, attempts)
        }
    }
    return NiuBleAdaptiveJpegResult(
        null,
        null,
        attempts,
        "最低质量仍超过 ${maxBytes / 1024} KiB，已拒绝发送",
        exceededBudget = true,
    )
}

internal fun niuBleImageSummary(
    jpeg: ByteArray,
    quality: Int,
    mtu: Int = NiuBleExampleMtu,
    protocolVersion: Int = NiuBleExampleProtocolVersion,
    width: Int = NiuBleImageWidth,
    height: Int = NiuBleImageHeight,
    minBytes: Int = NiuBleImageMinBytes,
    manualPayloadLimit: Int = 0,
    ackGroupSize: Int = NiuBleImageFrame.MAX_CHUNKS_PER_GROUP,
    imageProfile: NiuBleImageProfile = NiuBleImageProfile.LEGACY,
): NiuBleImageSummary {
    val calculatedBudget = if (imageProfile == NiuBleImageProfile.ADAPTIVE_NAVIGATION) {
        niuBleTaskPayloadBudget(mtu, protocolVersion)
    } else {
        niuBlePayloadBudget(mtu, protocolVersion)
    }
    val effectiveBudget = if (manualPayloadLimit > 0) {
        minOf(manualPayloadLimit, calculatedBudget)
    } else {
        calculatedBudget
    }
    val chunks = niuBleChunkCount(jpeg.size, effectiveBudget)
    val threshold = if (imageProfile == NiuBleImageProfile.ADAPTIVE_NAVIGATION) 0 else minBytes
    return NiuBleImageSummary(
        quality = quality,
        byteCount = jpeg.size,
        tooSmall = jpeg.size < threshold,
        metadataHex = niuBleHex(niuBleMetadata(width = width, height = height, length = jpeg.size)),
        fileInfoHex = niuBleHex(
            niuBleNavigationFileInfo(width = width, height = height, length = jpeg.size),
        ),
        payloadBudget = effectiveBudget,
        chunkCount = chunks,
        lastChunkBytes = niuBleLastChunkBytes(jpeg.size, effectiveBudget),
        ackGroupSize = ackGroupSize,
        ackBatches = niuBleAckBatches(chunks, ackGroupSize),
        sum16 = niuBleSum16(jpeg),
    )
}

internal fun niuBleDisplayName(name: String?): String =
    name?.trim()?.takeIf { it.isNotEmpty() } ?: "未命名设备"

internal fun niuIsLinkName(name: String?): Boolean {
    val compact = name?.filterNot { it.isWhitespace() || it == '-' || it == '_' } ?: return false
    return compact.startsWith("NIULink", ignoreCase = true) && compact.getOrNull(7)?.isLetter() != true
}

/** Last four address characters are enough to tell nearby devices apart on screen. */
/** A saved BLE preset must never be auto-connected across vehicles or by name/RSSI guesses. */
internal fun niuBlePresetConflictMessage(
    selectedDigest: String?,
    currentVehicleDigest: String?,
): String? = when {
    selectedDigest.isNullOrBlank() -> null
    currentVehicleDigest.isNullOrBlank() ->
        "已选蓝牙预设无法核实车辆身份：请先登录车辆凭据，或手动选择设备；不会按名称或信号强度自动换车。"
    selectedDigest != currentVehicleDigest ->
        "已选蓝牙预设与当前登录车辆不一致：不会自动连接，也不会按 NIU Link 名称或 RSSI 猜测换车；请重新选择自己的仪表预设或手动连接。"
    else -> null
}

internal fun niuBleShortId(address: String): String {
    val compact = address.filter { it.isLetterOrDigit() }.uppercase()
    return when {
        compact.isEmpty() -> "----"
        compact.length <= 4 -> compact
        else -> "…" + compact.takeLast(4)
    }
}

/**
 * Merges one scan result by address while preserving discovery order. A later unnamed
 * advertisement keeps the previously seen name; duplicates replace RSSI in place and the
 * list never grows past [max].
 */
internal fun niuBleMergeDevice(
    devices: List<NiuBleDevice>,
    candidate: NiuBleDevice,
    max: Int = NiuBleMaxDevices,
    preferredDigest: String? = null,
    preferLink: Boolean = false,
): List<NiuBleDevice> {
    if (candidate.address.isBlank() || max <= 0) return devices
    val index = devices.indexOfFirst { it.address.equals(candidate.address, ignoreCase = true) }
    if (index >= 0) {
        val previous = devices[index]
        val merged = candidate.copy(
            address = previous.address,
            name = if (preferLink && niuIsLinkName(previous.name) && !niuIsLinkName(candidate.name))
                previous.name else candidate.name?.takeIf { it.isNotBlank() } ?: previous.name,
        )
        if (merged == previous) return devices
        return devices.toMutableList().also { it[index] = merged }
    }
    if (devices.size >= max) {
        if (preferredDigest != null && niuBleDeviceDigest(candidate.address) == preferredDigest) {
            return listOf(candidate) + devices.take(max - 1)
        }
        if (preferLink && niuIsLinkName(candidate.name)) {
            val slot = devices.indexOfLast {
                !niuIsLinkName(it.name) && (preferredDigest == null || niuBleDeviceDigest(it.address) != preferredDigest)
            }
            if (slot >= 0) return devices.toMutableList().apply { removeAt(slot); add(candidate) }
        }
        return devices
    }
    return devices + candidate
}

/** Monotonic token used to discard callbacks from an older scan/connect attempt. */
internal class NiuBleGeneration {
    private var current = 0L
    fun next(): Long = ++current
    fun isCurrent(token: Long): Boolean = token == current
    fun invalidate() { current++ }
}

internal const val NiuBleCustomPresetVersion20 = 20
internal const val NiuBleCustomPresetVersion21 = 21

/** Wi-Fi dashboard preset UI only. Never select GATT services or change account credentials here. */
internal fun niuDashboardBlePreference(model: InstrumentModel, observed: Int?): Int? = when (model) {
    InstrumentModel.NIU_NX_PRO_2025, InstrumentModel.NIU_FX_PRO_2025,
    InstrumentModel.NIU_NXT_MASTER_2025 -> observed?.takeIf { it == 20 || it == 21 } ?: 21
    else -> null
}

/** Default BLE version hint from the standard vehicle model; unknown models fall back to a preference or 20. */
internal fun niuPhotoModelDefaultBleVersion(
    model: NiuPhotoModel,
    observedProtocol: Int? = null,
): Int = when (niuPhotoModelReferenceProtocol(model)) {
    "21" -> NiuBleCustomPresetVersion21
    "20" -> NiuBleCustomPresetVersion20
    else -> observedProtocol?.takeIf { it in setOf(20, 21) } ?: NiuBleCustomPresetVersion20
}

internal fun niuBleCustomPresetName(model: NiuPhotoModel): String = "${model.title} 自定义"

/** English-aware display name; keeps the original localized model title and adds the custom marker. */
internal fun niuBleCustomPresetDisplayName(preset: NiuBleCustomPreset): String =
    NiuLoc.template("{1} 自定义", NiuLoc.tr(preset.baseModel.title))

/**
 * 「蓝牙预设」页顶部“当前车型”：Wi-Fi 投屏时显示当前 Wi-Fi 车型或自定义预设名，
 * 避免继续显示蓝牙图片投屏的默认车型（NX 风速）；蓝牙图片投屏及其它输出保持蓝牙车型。
 */
internal fun niuBlePresetVehicleName(
    usesNiuWiFi: Boolean,
    needsNiuModelSelection: Boolean,
    wifiModelTitle: String,
    wifiCustomName: String?,
    bleCustomName: String?,
    bleBaseTitle: String,
    translate: (String) -> String = { it },
): String = when {
    usesNiuWiFi -> when {
        needsNiuModelSelection -> translate("未选择")
        wifiCustomName != null -> wifiCustomName
        else -> translate(wifiModelTitle)
    }
    bleCustomName != null -> bleCustomName
    else -> translate(bleBaseTitle)
}

/** Local-only custom BLE vehicle: preferred version plus independent 20/21 strategy overrides. */
internal data class NiuBleCustomPreset(
    val baseModel: NiuPhotoModel,
    val version: Int,
    val mode20: NiuBleTransferMode? = null,
    val mode21: NiuBleTransferMode? = null,
) {
    val id: String get() = baseModel.name
    val name: String get() = niuBleCustomPresetName(baseModel)
    val valid: Boolean get() = version in setOf(20, 21)

    /** Null means this protocol has no custom override and keeps its existing per-device/model/default path. */
    fun modeFor(protocolVersion: Int): NiuBleTransferMode? = when (protocolVersion) {
        NiuBleCustomPresetVersion20 -> mode20
        NiuBleCustomPresetVersion21 -> mode21
        else -> null
    }

    fun withMode(protocolVersion: Int, mode: NiuBleTransferMode?): NiuBleCustomPreset = when (protocolVersion) {
        NiuBleCustomPresetVersion20 -> copy(mode20 = mode)
        NiuBleCustomPresetVersion21 -> copy(mode21 = mode)
        else -> this
    }

    fun sanitized(): NiuBleCustomPreset? =
        if (valid) copy(version = version.coerceIn(20, 21)) else null
}

/**
 * Factory custom source: the model's default Bluetooth generation with Auto mode for that
 * generation, preserving the model preference table in automatic strategy resolution.
 */
internal fun niuFactoryBleCustomPreset(model: NiuPhotoModel): NiuBleCustomPreset? {
    val version = niuPhotoModelDefaultBleVersion(model)
    return NiuBleCustomPreset(model, version)
        .withMode(version, NiuBleTransferMode.AUTO)
        .sanitized()
}

internal fun niuBleEditedCustomPreset(
    existing: NiuBleCustomPreset?,
    baseModel: NiuPhotoModel,
    currentVersion: Int,
    currentModeFor: (Int) -> NiuBleTransferMode,
    nextVersion: Int? = null,
    nextMode: NiuBleTransferMode? = null,
    protocolVersion: Int = existing?.version ?: currentVersion,
): NiuBleCustomPreset? {
    val version = nextVersion ?: existing?.version ?: currentVersion
    if (version !in setOf(20, 21)) return null
    val isNew = existing == null || existing.baseModel != baseModel
    val current = existing?.takeIf { it.baseModel == baseModel }
        ?: NiuBleCustomPreset(baseModel, version)
    var next = current.copy(version = version)
    val modeProtocol = protocolVersion.takeIf { it in setOf(20, 21) }
    if (nextMode != null && modeProtocol != null) next = next.withMode(modeProtocol, nextMode)
    if (isNew) {
        val versionChanged = version != currentVersion
        val modeChanged = nextMode != null && modeProtocol != null &&
            nextMode != currentModeFor(modeProtocol)
        if (!versionChanged && !modeChanged) return null
    }
    return next.sanitized()
}
