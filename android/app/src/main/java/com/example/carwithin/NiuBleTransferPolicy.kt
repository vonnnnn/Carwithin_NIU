package com.example.carwithin

import android.content.Context
import android.content.SharedPreferences

/**
 * Per-device/per-model/per-live-protocol Bluetooth image transmission policy.
 * These preferences only choose an already-authorized image transport strategy; they never
 * grant authorization, change the GATT protocol or relax checksum/ACK validation.
 */
internal enum class NiuBleTransferMode(val title: String) {
    AUTO("自动"),
    STANDARD("标准"),
    COMPATIBLE("兼容"),
}

internal enum class NiuBleTransferStrategy(val title: String) {
    STANDARD("标准"),
    COMPATIBLE("兼容"),
}

internal data class NiuBleTransferDecision(
    val strategy: NiuBleTransferStrategy,
    val reason: String,
    val manual: Boolean,
    val confirmed: Boolean,
    val autoFallbackAvailable: Boolean,
)

internal data class NiuBleTransferConfig(
    val mode: NiuBleTransferMode = NiuBleTransferMode.AUTO,
    /** Default behavior: one reliable same-version fallback during continuous projection. */
    val autoFallbackOnAckTimeout: Boolean = true,
    /** Protocol 21 standard: optional entry/exit field writes, default off. */
    val autoNavigationEntryExit: Boolean = false,
    /** Continuous projection: repeat the latest real frame while the picture is static. */
    val staticKeepAlive: Boolean = false,
    val staticKeepAliveIntervalMs: Int = 2_000,
    /** Protocol 21 compatibility: optional navigation overlay cleanup, default off. */
    val overlayCleanupEnabled: Boolean = false,
    val overlayCleanupIntervalMs: Int = 5_000,
    val compatImageLimitBytes: Int = 3_500,
    val firstImageWaitMs: Int = 1_300,
    val infoOffsetMs: Int = 150,
    val firstChunkOffsetMs: Int = 240,
    val chunkIntervalMs: Int = 16,
    val refreshIntervalMs: Int = 450,
    val receiptTimeoutMs: Int = 1_000,
    /** Only set by an explicit user action in edit Bluetooth, never by unconfirmed writes. */
    val confirmedStrategy: NiuBleTransferStrategy? = null,
) {
    fun validationMessage(): String? {
        for (field in NiuBleTransferNumericField.entries) {
            if (!field.accepts(field.read(this))) return field.errorMessage()
        }
        if (infoOffsetMs >= firstChunkOffsetMs) return "兼容信息偏移必须小于首片偏移"
        return null
    }

    fun sanitized(protocolVersion: Int): NiuBleTransferConfig {
        var result = this
        for (field in NiuBleTransferNumericField.entries) {
            val value = field.read(result)
            if (!field.accepts(value)) result = field.with(result, field.defaultFor(protocolVersion))
        }
        if (result.infoOffsetMs >= result.firstChunkOffsetMs) {
            result = result.copy(
                infoOffsetMs = NiuBleTransferNumericField.INFO_OFFSET_MS.defaultFor(protocolVersion),
                firstChunkOffsetMs = NiuBleTransferNumericField.FIRST_CHUNK_OFFSET_MS.defaultFor(protocolVersion),
            )
        }
        if (protocolVersion != 21) {
            result = result.copy(autoNavigationEntryExit = false, overlayCleanupEnabled = false)
        }
        return result
    }
}

internal fun niuBleDefaultTransferConfig(
    model: NiuPhotoModel?,
    protocolVersion: Int,
): NiuBleTransferConfig {
    val is21 = protocolVersion == 21
    val refresh = when {
        is21 -> 2_000
        else -> 450
    }
    return NiuBleTransferConfig(
        mode = NiuBleTransferMode.AUTO,
        autoFallbackOnAckTimeout = true,
        autoNavigationEntryExit = false,
        staticKeepAlive = false,
        staticKeepAliveIntervalMs = 2_000,
        overlayCleanupEnabled = false,
        overlayCleanupIntervalMs = 5_000,
        compatImageLimitBytes = 3_500,
        firstImageWaitMs = if (is21) 1_000 else 1_300,
        infoOffsetMs = if (is21) 160 else 150,
        firstChunkOffsetMs = if (is21) 260 else 240,
        chunkIntervalMs = if (is21) 18 else 16,
        refreshIntervalMs = refresh,
        receiptTimeoutMs = if (is21) 3_000 else 1_000,
        confirmedStrategy = null,
    )
}

internal enum class NiuBleTransferNumericField(
    val label: String,
    val unit: String,
    val range: IntRange,
) {
    STATIC_KEEPALIVE_INTERVAL_MS("静止保活间隔", "ms", 500..60_000),
    OVERLAY_CLEANUP_INTERVAL_MS("覆盖层清理周期", "ms", 1_000..60_000),
    COMPAT_IMAGE_LIMIT_BYTES("兼容 JPEG 上限", "字节", 1_024..9_216),
    FIRST_IMAGE_WAIT_MS("兼容首图等待", "ms", 0..10_000),
    INFO_OFFSET_MS("兼容信息偏移", "ms", 0..5_000),
    FIRST_CHUNK_OFFSET_MS("兼容首片偏移", "ms", 1..5_000),
    CHUNK_INTERVAL_MS("兼容片间隔", "ms", 1..1_000),
    REFRESH_INTERVAL_MS("刷新间隔", "ms", 100..60_000),
    RECEIPT_TIMEOUT_MS("业务回执超时", "ms", 200..10_000),
    ;

    fun accepts(value: Int): Boolean = value in range

    fun errorMessage(): String = "范围 ${range.first}–${range.last} $unit"

    fun defaultFor(protocolVersion: Int): Int {
        val defaults = niuBleDefaultTransferConfig(null, protocolVersion)
        return read(defaults)
    }

    fun read(config: NiuBleTransferConfig): Int = when (this) {
        STATIC_KEEPALIVE_INTERVAL_MS -> config.staticKeepAliveIntervalMs
        OVERLAY_CLEANUP_INTERVAL_MS -> config.overlayCleanupIntervalMs
        COMPAT_IMAGE_LIMIT_BYTES -> config.compatImageLimitBytes
        FIRST_IMAGE_WAIT_MS -> config.firstImageWaitMs
        INFO_OFFSET_MS -> config.infoOffsetMs
        FIRST_CHUNK_OFFSET_MS -> config.firstChunkOffsetMs
        CHUNK_INTERVAL_MS -> config.chunkIntervalMs
        REFRESH_INTERVAL_MS -> config.refreshIntervalMs
        RECEIPT_TIMEOUT_MS -> config.receiptTimeoutMs
    }

    fun with(config: NiuBleTransferConfig, value: Int): NiuBleTransferConfig = when (this) {
        STATIC_KEEPALIVE_INTERVAL_MS -> config.copy(staticKeepAliveIntervalMs = value)
        OVERLAY_CLEANUP_INTERVAL_MS -> config.copy(overlayCleanupIntervalMs = value)
        COMPAT_IMAGE_LIMIT_BYTES -> config.copy(compatImageLimitBytes = value)
        FIRST_IMAGE_WAIT_MS -> config.copy(firstImageWaitMs = value)
        INFO_OFFSET_MS -> config.copy(infoOffsetMs = value)
        FIRST_CHUNK_OFFSET_MS -> config.copy(firstChunkOffsetMs = value)
        CHUNK_INTERVAL_MS -> config.copy(chunkIntervalMs = value)
        REFRESH_INTERVAL_MS -> config.copy(refreshIntervalMs = value)
        RECEIPT_TIMEOUT_MS -> config.copy(receiptTimeoutMs = value)
    }
}

internal fun niuBleTransferNumericValues(config: NiuBleTransferConfig): Map<NiuBleTransferNumericField, String> =
    NiuBleTransferNumericField.entries.associateWith { it.read(config).toString() }

/** Explicit single version for built-in models; dual-version models return null and follow the live GATT protocol. */
internal fun niuPhotoModelExplicitBleVersion(model: NiuPhotoModel?): Int? =
    when (model) {
        null -> null
        else -> when (niuPhotoModelReferenceProtocol(model)) {
            "20" -> 20
            "21" -> 21
            else -> null
        }
    }

/** Automatic table only chooses strategy; resolution, image size and transport parameters stay untouched. */
internal fun niuBleDefaultAutoStrategy(
    model: NiuPhotoModel?,
    protocolVersion: Int,
): NiuBleTransferStrategy {
    if (protocolVersion == 20 &&
        (model == NiuPhotoModel.NX_WIND_PLUS || model == NiuPhotoModel.FX_WIND_PLUS ||
            model == NiuPhotoModel.PLAY)
    ) return NiuBleTransferStrategy.COMPATIBLE
    return NiuBleTransferStrategy.STANDARD
}

internal fun niuBleAutoStrategyReason(
    model: NiuPhotoModel?,
    protocolVersion: Int,
    strategy: NiuBleTransferStrategy,
): String = when {
    strategy == NiuBleTransferStrategy.COMPATIBLE && model == NiuPhotoModel.PLAY ->
        "自动 · NXT Play 蓝牙 20 兼容优先"
    strategy == NiuBleTransferStrategy.COMPATIBLE && model != null ->
        "自动 · ${model.title} + 蓝牙 20 兼容优先（未验证）"
    protocolVersion == 21 && model == NiuPhotoModel.NX_MARATHON_2026 ->
        "自动 · NX 马拉松 2026 + 蓝牙 21 标准优先"
    protocolVersion == 21 &&
        (model == NiuPhotoModel.NXT2_CITI_2026 || model == NiuPhotoModel.NXT2_SPORT_2026) ->
        "自动 · NXT2 Citi/Sport 2026 + 蓝牙 21 标准优先"
    model == null -> "自动 · 蓝牙 $protocolVersion 标准优先"
    model == NiuPhotoModel.FXT_SPORT || model == NiuPhotoModel.NXT_SPORT ->
        "自动 · ${model.title} + 蓝牙 $protocolVersion 标准优先（双版本）"
    else -> "自动 · ${model.title} + 蓝牙 $protocolVersion 标准优先"
}

internal fun niuBleResolveTransferStrategy(
    config: NiuBleTransferConfig,
    model: NiuPhotoModel?,
    protocolVersion: Int,
    autoSwitchedToCompat: Boolean = false,
    autoSwitchedToStandard: Boolean = false,
    autoSwitchedStrategy: NiuBleTransferStrategy? = null,
): NiuBleTransferDecision {
    if (protocolVersion != 20 && protocolVersion != 21) {
        return NiuBleTransferDecision(
            strategy = NiuBleTransferStrategy.STANDARD,
            reason = "协议 v$protocolVersion 不受蓝牙 20/21 投屏策略影响，沿用现有路径",
            manual = false,
            confirmed = false,
            autoFallbackAvailable = false,
        )
    }
    val switched = autoSwitchedStrategy ?: when {
        autoSwitchedToCompat -> NiuBleTransferStrategy.COMPATIBLE
        autoSwitchedToStandard -> NiuBleTransferStrategy.STANDARD
        else -> null
    }
    if (switched != null) {
        return NiuBleTransferDecision(
            strategy = switched,
            reason = "自动切换 · 同协议同代已使用${switched.title}策略",
            manual = false,
            confirmed = false,
            autoFallbackAvailable = false,
        )
    }
    when (config.mode) {
        NiuBleTransferMode.STANDARD -> return NiuBleTransferDecision(
            strategy = NiuBleTransferStrategy.STANDARD,
            reason = "手动选择标准模式（覆盖车型自动表）",
            manual = true,
            confirmed = false,
            autoFallbackAvailable = false,
        )
        NiuBleTransferMode.COMPATIBLE -> return NiuBleTransferDecision(
            strategy = NiuBleTransferStrategy.COMPATIBLE,
            reason = "手动选择兼容模式",
            manual = true,
            confirmed = false,
            autoFallbackAvailable = false,
        )
        NiuBleTransferMode.AUTO -> Unit
    }
    // Legacy remembered strategies are intentionally ignored: AUTO always starts from the model table.
    val preferred = niuBleDefaultAutoStrategy(model, protocolVersion)
    return NiuBleTransferDecision(
        strategy = preferred,
        reason = niuBleAutoStrategyReason(model, protocolVersion, preferred),
        manual = false,
        confirmed = false,
        autoFallbackAvailable = config.autoFallbackOnAckTimeout,
    )
}

internal data class NiuBleVersionMismatch(
    val model: NiuPhotoModel,
    val selectedVersion: Int,
    val liveVersion: Int,
)

internal fun niuBleVersionMismatch(
    model: NiuPhotoModel?,
    custom: NiuBleCustomPreset?,
    liveProtocol: Int?,
): NiuBleVersionMismatch? {
    if (model == null) return null
    val live = liveProtocol ?: return null
    if (live !in setOf(20, 21)) return null
    val selected = custom?.takeIf { it.baseModel == model && it.valid }?.version
        ?: niuPhotoModelExplicitBleVersion(model)
        ?: return null
    if (selected == live) return null
    return NiuBleVersionMismatch(model, selected, live)
}

/** Confirmation is accepted only while the exact same authorized live connection and vehicle remain. */
internal fun niuBleVersionSwitchStillValid(
    expectedPeerDigest: String?,
    currentPeerDigest: String?,
    expectedGeneration: Long,
    currentGeneration: Long?,
    expectedLiveVersion: Int,
    currentLiveVersion: Int?,
    authorized: Boolean,
    sameVehicle: Boolean,
    sameLiveConnection: Boolean,
): Boolean = authorized && sameVehicle && sameLiveConnection &&
    niuConfirmedVehicleDigestValid(expectedPeerDigest) &&
    expectedPeerDigest == currentPeerDigest &&
    expectedGeneration > 0L && expectedGeneration == currentGeneration &&
    expectedLiveVersion in setOf(20, 21) && currentLiveVersion == expectedLiveVersion

/**
 * Selection-time confirmation writes only a local custom preset, so it needs the same live
 * GATT connection, vehicle, device and unchanged selection but not an authorized send session.
 */
internal fun niuBleSelectionVersionSwitchStillValid(
    expectedPeerDigest: String?,
    currentPeerDigest: String?,
    expectedGeneration: Long,
    currentGeneration: Long?,
    expectedLiveVersion: Int,
    currentLiveVersion: Int?,
    sameVehicle: Boolean,
    sameLiveConnection: Boolean,
    currentModelMatches: Boolean,
    currentSelectionMatches: Boolean,
): Boolean = sameVehicle && sameLiveConnection && currentModelMatches && currentSelectionMatches &&
    niuConfirmedVehicleDigestValid(expectedPeerDigest) &&
    expectedPeerDigest == currentPeerDigest &&
    expectedGeneration > 0L && expectedGeneration == currentGeneration &&
    expectedLiveVersion in setOf(20, 21) && currentLiveVersion == expectedLiveVersion

internal fun niuBleVersionSelectionStillMatches(
    expectedMismatch: NiuBleVersionMismatch,
    expectedCustom: NiuBleCustomPreset?,
    currentModel: NiuPhotoModel?,
    currentCustom: NiuBleCustomPreset?,
): Boolean = currentModel == expectedMismatch.model &&
    currentCustom == expectedCustom &&
    niuBleVersionMismatch(currentModel, currentCustom, expectedMismatch.liveVersion) == expectedMismatch

internal data class NiuBleVersionGateIdentity(
    val model: NiuPhotoModel,
    val selectedVersion: Int,
    val liveVersion: Int,
    val isCustomPreset: Boolean,
    val peerDigest: String,
)

internal fun niuBleVersionGateIdentity(
    mismatch: NiuBleVersionMismatch,
    peerDigest: String,
    customPreset: NiuBleCustomPreset?,
): NiuBleVersionGateIdentity = NiuBleVersionGateIdentity(
    model = mismatch.model,
    selectedVersion = mismatch.selectedVersion,
    liveVersion = mismatch.liveVersion,
    isCustomPreset = customPreset != null,
    peerDigest = peerDigest,
)

internal fun niuBleVersionGateKey(
    mismatch: NiuBleVersionMismatch,
    context: NiuLiveConnectionContext,
    peerDigest: String,
    customPreset: NiuBleCustomPreset?,
): String = listOf(
    context.generation,
    peerDigest,
    mismatch.model.name,
    mismatch.selectedVersion,
    mismatch.liveVersion,
    customPreset?.version ?: -1,
    customPreset?.modeFor(mismatch.liveVersion)?.name ?: "NONE",
    if (customPreset == null) "builtin" else "custom",
).joinToString("|")

/** Only the currently selected preset, current vehicle identity and a real live GATT match can trigger. */
internal fun niuBleSelectionVersionMismatchContext(
    model: NiuPhotoModel?,
    custom: NiuBleCustomPreset?,
    selectedPresetDigest: String?,
    credentials: NiuKqiCredentials?,
    contexts: List<NiuLiveConnectionContext>,
): NiuLiveConnectionContext? {
    if (model == null) return null
    val vehicle = credentials ?: return null
    val vehicleDigest = niuCurrentVehicleDigest(vehicle) ?: return null
    val selectedDigest = selectedPresetDigest?.takeIf { it.isNotBlank() } ?: return null
    if (selectedDigest != vehicleDigest) return null
    return contexts.firstOrNull { context ->
        context.protocolVersion in setOf(20, 21) &&
            vehicle.matchesPeer(context.peer) &&
            niuBleDeviceDigest(context.peer) == vehicleDigest &&
            niuBleVersionMismatch(model, custom, context.protocolVersion) != null
    }
}

/** Reads the actual applied Bluetooth photo model for confirmation revalidation. */
internal fun niuBleSelectedPhotoModel(context: Context): NiuPhotoModel =
    context.getSharedPreferences("niu_photo", Context.MODE_PRIVATE)
        .getString("model", null)
        ?.let { name -> NiuPhotoModel.entries.firstOrNull { it.name == name } }
        ?: NiuPhotoModel.WIND

internal fun niuBleCustomPresetForLiveVersion(
    existing: NiuBleCustomPreset?,
    model: NiuPhotoModel,
    liveVersion: Int,
): NiuBleCustomPreset? {
    if (liveVersion !in setOf(20, 21)) return null
    val base = existing?.takeIf { it.baseModel == model } ?: NiuBleCustomPreset(model, liveVersion)
    return base.copy(version = liveVersion)
        .withMode(liveVersion, NiuBleTransferMode.AUTO)
        .sanitized()
}

internal object NiuBleTransferConfigCodec {
    private const val FORMAT = "v1"

    fun encode(config: NiuBleTransferConfig): String = buildList {
        add(FORMAT)
        add("mode=${config.mode.name}")
        add("autoFallback=${if (config.autoFallbackOnAckTimeout) 1 else 0}")
        add("autoNav=${if (config.autoNavigationEntryExit) 1 else 0}")
        add("keepAlive=${if (config.staticKeepAlive) 1 else 0}")
        add("keepAliveInterval=${config.staticKeepAliveIntervalMs}")
        add("overlay=${if (config.overlayCleanupEnabled) 1 else 0}")
        add("overlayInterval=${config.overlayCleanupIntervalMs}")
        add("compatLimit=${config.compatImageLimitBytes}")
        add("firstWait=${config.firstImageWaitMs}")
        add("infoOffset=${config.infoOffsetMs}")
        add("firstChunk=${config.firstChunkOffsetMs}")
        add("chunkInterval=${config.chunkIntervalMs}")
        add("refresh=${config.refreshIntervalMs}")
        add("receiptTimeout=${config.receiptTimeoutMs}")
        add("confirmed=${config.confirmedStrategy?.name ?: "NONE"}")
    }.joinToString(";")

    fun decode(raw: String?, protocolVersion: Int): NiuBleTransferConfig {
        val defaults = niuBleDefaultTransferConfig(null, protocolVersion)
        if (raw.isNullOrBlank()) return defaults
        val parts = raw.split(';')
        if (parts.firstOrNull() != FORMAT) return defaults
        val values = parts.drop(1).mapNotNull { part ->
            val index = part.indexOf('=')
            if (index <= 0) null else part.substring(0, index) to part.substring(index + 1)
        }.toMap()
        fun int(key: String, fallback: Int): Int =
            values[key]?.trim()?.toIntOrNull() ?: fallback
        fun bool(key: String, fallback: Boolean): Boolean = when (values[key]) {
            "1" -> true
            "0" -> false
            else -> fallback
        }
        val mode = NiuBleTransferMode.entries.firstOrNull { it.name == values["mode"] } ?: defaults.mode
        val confirmed = values["confirmed"]?.let { rawValue ->
            if (rawValue == "NONE") null else NiuBleTransferStrategy.entries.firstOrNull { it.name == rawValue }
        }
        return NiuBleTransferConfig(
            mode = mode,
            autoFallbackOnAckTimeout = bool("autoFallback", defaults.autoFallbackOnAckTimeout),
            autoNavigationEntryExit = bool("autoNav", defaults.autoNavigationEntryExit),
            staticKeepAlive = bool("keepAlive", defaults.staticKeepAlive),
            staticKeepAliveIntervalMs = int(
                "keepAliveInterval",
                defaults.staticKeepAliveIntervalMs,
            ),
            overlayCleanupEnabled = bool("overlay", defaults.overlayCleanupEnabled),
            overlayCleanupIntervalMs = int("overlayInterval", defaults.overlayCleanupIntervalMs),
            compatImageLimitBytes = int("compatLimit", defaults.compatImageLimitBytes),
            firstImageWaitMs = int("firstWait", defaults.firstImageWaitMs),
            infoOffsetMs = int("infoOffset", defaults.infoOffsetMs),
            firstChunkOffsetMs = int("firstChunk", defaults.firstChunkOffsetMs),
            chunkIntervalMs = int("chunkInterval", defaults.chunkIntervalMs),
            refreshIntervalMs = int("refresh", defaults.refreshIntervalMs),
            receiptTimeoutMs = int("receiptTimeout", defaults.receiptTimeoutMs),
            confirmedStrategy = confirmed,
        ).sanitized(protocolVersion)
    }
}

internal object NiuBleTransferConfigStore {
    internal const val PREFERENCES = "niu_ble_presets"
    internal const val PREFIX = "meta.transferConfig."
    internal const val MODEL_PREFIX = "meta.modelTransferConfig."

    internal fun key(digest: String, model: NiuPhotoModel?, protocolVersion: Int): String =
        PREFIX + digest + "." + (model?.name ?: "NONE") + "." + protocolVersion

    internal fun modelKey(model: NiuPhotoModel, protocolVersion: Int): String =
        MODEL_PREFIX + model.name + "." + protocolVersion

    internal fun deviceOverride(
        prefs: SharedPreferences,
        digest: String,
        model: NiuPhotoModel?,
        protocolVersion: Int,
    ): NiuBleTransferConfig? {
        if (digest.isBlank() || protocolVersion !in setOf(20, 21)) return null
        val raw = runCatching { prefs.getString(key(digest, model, protocolVersion), null) }.getOrNull()
        return raw?.let { NiuBleTransferConfigCodec.decode(it, protocolVersion) }
    }

    fun deviceOverride(
        context: Context,
        digest: String,
        model: NiuPhotoModel?,
        protocolVersion: Int,
    ): NiuBleTransferConfig? = deviceOverride(
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE),
        digest, model, protocolVersion,
    )

    internal fun modelProfile(
        prefs: SharedPreferences,
        model: NiuPhotoModel?,
        protocolVersion: Int,
    ): NiuBleTransferConfig? {
        if (model == null || protocolVersion !in setOf(20, 21)) return null
        val raw = runCatching { prefs.getString(modelKey(model, protocolVersion), null) }.getOrNull()
        return raw?.let { NiuBleTransferConfigCodec.decode(it, protocolVersion) }
    }

    internal fun loadModelOrDefault(
        prefs: SharedPreferences,
        model: NiuPhotoModel?,
        protocolVersion: Int,
    ): NiuBleTransferConfig = modelProfile(prefs, model, protocolVersion)
        ?: niuBleDefaultTransferConfig(model, protocolVersion)

    fun loadModelOrDefault(
        context: Context,
        model: NiuPhotoModel?,
        protocolVersion: Int,
    ): NiuBleTransferConfig = loadModelOrDefault(
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE),
        model,
        protocolVersion,
    )

    internal fun saveModel(
        prefs: SharedPreferences,
        model: NiuPhotoModel?,
        protocolVersion: Int,
        config: NiuBleTransferConfig,
    ): Boolean {
        if (model == null || protocolVersion !in setOf(20, 21)) return false
        val safe = config.sanitized(protocolVersion)
        prefs.edit()
            .putString(modelKey(model, protocolVersion), NiuBleTransferConfigCodec.encode(safe))
            .apply()
        return true
    }

    fun saveModel(
        context: Context,
        model: NiuPhotoModel?,
        protocolVersion: Int,
        config: NiuBleTransferConfig,
    ): Boolean = saveModel(
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE),
        model,
        protocolVersion,
        config,
    )

    internal fun clearModel(
        prefs: SharedPreferences,
        model: NiuPhotoModel?,
        protocolVersion: Int,
    ) {
        if (model == null || protocolVersion !in setOf(20, 21)) return
        prefs.edit().remove(modelKey(model, protocolVersion)).apply()
    }

    fun clearModel(context: Context, model: NiuPhotoModel?, protocolVersion: Int) =
        clearModel(context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE), model, protocolVersion)

    internal fun clearDeviceOverride(
        prefs: SharedPreferences,
        digest: String,
        model: NiuPhotoModel?,
        protocolVersion: Int,
    ) {
        if (digest.isBlank() || protocolVersion !in setOf(20, 21)) return
        prefs.edit().remove(key(digest, model, protocolVersion)).apply()
    }

    fun clearDeviceOverride(context: Context, digest: String, model: NiuPhotoModel?, protocolVersion: Int) =
        clearDeviceOverride(
            context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE),
            digest, model, protocolVersion,
        )

    internal fun load(
        prefs: SharedPreferences,
        digest: String,
        model: NiuPhotoModel?,
        protocolVersion: Int,
    ): NiuBleTransferConfig {
        if (protocolVersion !in setOf(20, 21)) {
            return niuBleDefaultTransferConfig(model, protocolVersion)
        }
        if (digest.isNotBlank()) {
            val raw = runCatching { prefs.getString(key(digest, model, protocolVersion), null) }.getOrNull()
            if (raw != null) return NiuBleTransferConfigCodec.decode(raw, protocolVersion)
        }
        return loadModelOrDefault(prefs, model, protocolVersion)
    }

    fun load(
        context: Context,
        digest: String,
        model: NiuPhotoModel?,
        protocolVersion: Int,
    ): NiuBleTransferConfig = load(
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE),
        digest,
        model,
        protocolVersion,
    )

    internal fun save(
        prefs: SharedPreferences,
        digest: String,
        model: NiuPhotoModel?,
        protocolVersion: Int,
        config: NiuBleTransferConfig,
    ): Boolean {
        if (digest.isBlank() || protocolVersion !in setOf(20, 21)) return false
        val safe = config.sanitized(protocolVersion)
        prefs.edit()
            .putString(key(digest, model, protocolVersion), NiuBleTransferConfigCodec.encode(safe))
            .apply()
        return true
    }

    fun save(
        context: Context,
        digest: String,
        model: NiuPhotoModel?,
        protocolVersion: Int,
        config: NiuBleTransferConfig,
    ): Boolean = save(
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE),
        digest,
        model,
        protocolVersion,
        config,
    )

    internal fun clearDevice(prefs: SharedPreferences, digest: String) {
        val prefix = PREFIX + digest + "."
        val edit = prefs.edit()
        prefs.all.keys.filter { it.startsWith(prefix) }.forEach(edit::remove)
        edit.apply()
    }

    fun clearDevice(context: Context, digest: String) =
        clearDevice(context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE), digest)
}

/**
 * Saves a device/model/protocol transfer config and keeps the active custom BLE vehicle's mode
 * for that protocol in sync when this device is selected. Moved from the Edit Bluetooth dialog
 * with the protocol settings section.
 */
internal fun saveNiuBleDeviceTransferConfig(
    context: Context,
    digest: String,
    model: NiuPhotoModel,
    protocolVersion: Int,
    config: NiuBleTransferConfig,
): Boolean {
    val prefs = context.getSharedPreferences(NiuBleTransferConfigStore.PREFERENCES, Context.MODE_PRIVATE)
    val previousMode = NiuBleTransferConfigStore.load(prefs, digest, model, protocolVersion).mode
    if (!NiuBleTransferConfigStore.save(prefs, digest, model, protocolVersion, config)) return false
    if (NiuBlePresets.selected(context)?.digest == digest) {
        val active = NiuBleCustomPresetStore.activeForModel(context, model)
        val activeMode = active?.modeFor(protocolVersion)
        val strategyChanged = if (activeMode != null) {
            activeMode != config.mode
        } else {
            config.mode != previousMode
        }
        if (active != null && strategyChanged) {
            NiuBleCustomPresetStore.saveActive(context, active.withMode(protocolVersion, config.mode))
        }
    }
    return true
}

internal fun niuBleTransferCompatibleLimit(
    settings: NiuBleSettings,
    policy: NiuBleTransferConfig?,
): Int = (policy?.compatImageLimitBytes ?: 3_500).coerceIn(
    NiuBleTransferNumericField.COMPAT_IMAGE_LIMIT_BYTES.range,
)

/**
 * Applies the active BLE custom vehicle strategy to the real transfer config for the matching
 * negotiated protocol. Each custom vehicle remembers 20/21 separately; an unset protocol keeps
 * the existing per-device/model/default config. Protocol detection, auth and all other advanced
 * fields keep their existing rules.
 */
internal fun niuBleApplyCustomPresetStrategy(
    config: NiuBleTransferConfig,
    model: NiuPhotoModel?,
    preset: NiuBleCustomPreset?,
    protocolVersion: Int,
): NiuBleTransferConfig {
    if (preset == null || model == null || preset.baseModel != model || !preset.valid) return config
    if (protocolVersion !in setOf(20, 21)) return config
    val mode = preset.modeFor(protocolVersion) ?: return config
    return config.copy(mode = mode).sanitized(protocolVersion)
}

internal fun niuBleEffectiveTransferConfig(
    context: Context,
    digest: String?,
    model: NiuPhotoModel?,
    protocolVersion: Int,
    preset: NiuBleCustomPreset? = NiuBleCustomPresetStore.activeForModel(context, model),
): NiuBleTransferConfig {
    val base = NiuBleTransferConfigStore.load(context, digest.orEmpty(), model, protocolVersion)
    return niuBleApplyCustomPresetStrategy(base, model, preset, protocolVersion)
}

/** Read-side companion for the selected version group: custom override else existing storage. */
internal fun niuBleEffectivePresetMode(
    context: Context,
    digest: String?,
    model: NiuPhotoModel?,
    preset: NiuBleCustomPreset?,
    protocolVersion: Int,
): NiuBleTransferMode {
    val existing = NiuBleTransferConfigStore.load(context, digest.orEmpty(), model, protocolVersion).mode
    if (model == null || preset == null || preset.baseModel != model || !preset.valid) return existing
    return preset.modeFor(protocolVersion) ?: existing
}

/** Version preference only; real connections still use their detected GATT protocol. */
internal fun niuBlePreferredPresetVersion(
    context: Context,
    model: NiuPhotoModel,
    selectedDigest: String?,
): Int {
    NiuBleCustomPresetStore.activeForModel(context, model)?.let { return it.version }
    val observed = selectedDigest?.takeIf { it.isNotBlank() }?.let { NiuBlePresets.lastProtocol(context, it) }
    return niuPhotoModelDefaultBleVersion(model, observed)
}

internal fun niuBleKeepAliveDue(
    enabled: Boolean,
    hasPreviousFrame: Boolean,
    elapsedMs: Long,
    intervalMs: Int,
): Boolean = enabled && hasPreviousFrame && elapsedMs >= intervalMs.coerceAtLeast(500).toLong()

/** Runtime tracker used by continuous projection to repeat the latest real frame while static. */
internal class NiuBleKeepAliveTracker(
    private val clockMillis: () -> Long,
) {
    private var lastSentAt = -1L

    fun reset() {
        lastSentAt = clockMillis()
    }

    fun recordSent() {
        lastSentAt = clockMillis()
    }

    fun shouldRepeat(
        enabled: Boolean,
        hasPreviousFrame: Boolean,
        frameAvailable: Boolean,
        intervalMs: Int,
    ): Boolean {
        if (!enabled || !hasPreviousFrame || !frameAvailable || lastSentAt < 0L) return false
        return clockMillis() - lastSentAt >= intervalMs.coerceIn(500, 60_000).toLong()
    }
}
