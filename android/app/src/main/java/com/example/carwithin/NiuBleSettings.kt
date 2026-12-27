package com.example.carwithin

import android.content.Context
import android.content.SharedPreferences

/**
 * Independent, persisted NIU Bluetooth settings. Connection changes apply to the next
 * scan/connect; image and transport values only affect the offline preview.
 */
internal fun niuBlePresetNameOnScanSave(
    advertisedName: String,
    currentVehicleLabel: String?,
    preferAccountSummary: Boolean,
    isCurrentVehicleBound: Boolean,
): String {
    if (!preferAccountSummary || !isCurrentVehicleBound) return advertisedName
    return currentVehicleLabel?.trim().takeUnless { it.isNullOrEmpty() } ?: advertisedName
}

internal enum class NiuBleImageProfile(val title: String, val note: String) {
    LEGACY(
        "原有兼容",
        "保留已有 345×255、JPEG 50/70、2048 字节最小长度和原有载荷公式。",
    ),
    ADAPTIVE_NAVIGATION(
        "导航图片（自适应）",
        "默认 345×255；CarLife 优先按仪表比例生成，比例不同时可拉伸铺满或等比显示并模糊填边，普通导入的导航图片仍居中裁剪填满；单图上限 9 KiB，首帧/单次从质量 40 起、后续 60 起，按质量二分收缩。" +
            "任务 MTU 减 16（v1/v2）或减 20（v2.1），不强制 2048 字节。",
    ),
}

internal fun niuBleImageProfile(raw: String?): NiuBleImageProfile =
    NiuBleImageProfile.entries.firstOrNull { it.name == raw } ?: NiuBleImageProfile.LEGACY

internal data class NiuBleSettings(
    val scanSeconds: Int = 12,
    val connectTimeoutSeconds: Int = 12,
    val discoveryTimeoutSeconds: Int = 8,
    val maxDevices: Int = 40,
    val imageWidth: Int = 345,
    val imageHeight: Int = 255,
    val firstQuality: Int = 50,
    val subsequentQuality: Int = 70,
    val minImageBytes: Int = 2048,
    val slowIntervalMs: Int = 2000,
    val fastIntervalMs: Int = 3000,
    val busyTimeoutMs: Int = 4000,
    val protocolVersion: Int = 0,
    val mtu: Int = 100,
    val payloadLimit: Int = 0,
    val ackGroupSize: Int = NiuBleImageFrame.MAX_CHUNKS_PER_GROUP,
    val imageProfile: NiuBleImageProfile = NiuBleImageProfile.LEGACY,
    /** Prefer the account vehicle summary when saving a scanned device bound to the current vehicle. */
    val preferAccountSummaryOnScanSave: Boolean = true,
    val photoOptions: NiuPhotoOptions? = null,
    /** Resolved per-device/model/live-protocol policy; null keeps legacy defaults. */
    val transferPolicy: NiuBleTransferConfig? = null,
) {
    fun validationMessage(): String? =
        NiuBleField.entries.firstNotNullOfOrNull { field ->
            val value = field.read(this)
            if (field.accepts(value)) null else field.errorMessage()
        }

    /** Per-field fallback; no valid stored value can break a scan or the preview. */
    fun sanitized(): NiuBleSettings {
        var result = this
        for (field in NiuBleField.entries) {
            val value = field.read(result)
            if (!field.accepts(value)) result = field.with(result, field.defaultValue)
        }
        return result
    }

    fun effectiveProtocolVersion(detectedVersion: Int?): Int =
        if (protocolVersion != 0) protocolVersion
        else detectedVersion ?: NiuBleExampleProtocolVersion

    /** Protocol budget for this profile: legacy keeps the old formula; iOS uses the task MTU. */
    fun payloadBudgetFor(mtuSize: Int, version: Int): Int =
        if (imageProfile == NiuBleImageProfile.ADAPTIVE_NAVIGATION) {
            niuBleTaskPayloadBudget(mtuSize, version)
        } else {
            niuBlePayloadBudget(mtuSize, version)
        }

    /** Manual payload limit is never rewritten; effective budget is the smaller value. */
    fun effectivePayloadBudget(detectedVersion: Int?): Int {
        val calculated = payloadBudgetFor(mtu, effectiveProtocolVersion(detectedVersion))
        return if (payloadLimit > 0) minOf(payloadLimit, calculated) else calculated
    }

    /** The adaptive navigation profile never enforces the legacy 2048-byte minimum. */
    fun effectiveMinImageBytes(): Int =
        if (imageProfile == NiuBleImageProfile.ADAPTIVE_NAVIGATION) 0 else minImageBytes

    fun imageSummary(
        jpeg: ByteArray,
        quality: Int,
        detectedVersion: Int?,
        localProfileVersion: Int? = null,
    ): NiuBleImageSummary = niuBleImageSummary(
        jpeg = jpeg,
        quality = quality,
        mtu = mtu,
        protocolVersion = niuBlePreviewVersion(this, detectedVersion, localProfileVersion).version,
        width = imageWidth,
        height = imageHeight,
        minBytes = effectiveMinImageBytes(),
        manualPayloadLimit = payloadLimit,
        ackGroupSize = ackGroupSize,
        imageProfile = imageProfile,
    )

    fun intervalMillis(speedKmh: Double?): Long =
        niuBleImageIntervalMillis(speedKmh, slowIntervalMs.toLong(), fastIntervalMs.toLong())
}

/**
 * One editable numeric option. [range] and [allowed] are mutually exclusive; the
 * protocol version uses the explicit auto/10/20/21 set.
 */
internal enum class NiuBleField(
    val label: String,
    val unit: String,
    val range: IntRange?,
    val allowed: Set<Int>?,
    val defaultValue: Int,
) {
    SCAN_SECONDS("扫描时长", "秒", 3..60, null, 12),
    CONNECT_TIMEOUT_SECONDS("连接超时", "秒", 3..60, null, 12),
    DISCOVERY_TIMEOUT_SECONDS("服务发现超时", "秒", 3..60, null, 8),
    MAX_DEVICES("最多显示设备", "台", 5..100, null, 40),
    IMAGE_WIDTH("导航图片宽度", "px", 64..1024, null, 345),
    IMAGE_HEIGHT("导航图片高度", "px", 64..1024, null, 255),
    FIRST_QUALITY("首帧 JPEG 质量", "", 1..100, null, 50),
    SUBSEQUENT_QUALITY("后续 JPEG 质量", "", 1..100, null, 70),
    MIN_IMAGE_BYTES("最小图片长度", "字节", 0..65535, null, 2048),
    SLOW_INTERVAL_MS("低速刷新间隔", "ms", 100..60000, null, 2000),
    FAST_INTERVAL_MS("高速刷新间隔", "ms", 100..60000, null, 3000),
    BUSY_TIMEOUT_MS("忙碌超时", "ms", 100..60000, null, 4000),
    PROTOCOL_VERSION("协议版本", "", null, setOf(0, 10, 20, 21), 0),
    MTU("MTU", "字节", 23..517, null, 100),
    PAYLOAD_LIMIT("分片有效载荷上限", "字节", 0..506, null, 0),
    ACK_GROUP_SIZE("每组确认片数", "片", 1..255, null, 30),
    ;

    val key: String get() = name.lowercase()

    fun accepts(value: Int): Boolean =
        if (allowed != null) allowed.contains(value) else range!!.contains(value)

    fun errorMessage(): String =
        if (allowed != null) "可选：0（自动）、10、20、21"
        else "范围 ${range!!.first}–${range!!.last}${if (unit.isBlank()) "" else " $unit"}"

    fun read(settings: NiuBleSettings): Int = when (this) {
        SCAN_SECONDS -> settings.scanSeconds
        CONNECT_TIMEOUT_SECONDS -> settings.connectTimeoutSeconds
        DISCOVERY_TIMEOUT_SECONDS -> settings.discoveryTimeoutSeconds
        MAX_DEVICES -> settings.maxDevices
        IMAGE_WIDTH -> settings.imageWidth
        IMAGE_HEIGHT -> settings.imageHeight
        FIRST_QUALITY -> settings.firstQuality
        SUBSEQUENT_QUALITY -> settings.subsequentQuality
        MIN_IMAGE_BYTES -> settings.minImageBytes
        SLOW_INTERVAL_MS -> settings.slowIntervalMs
        FAST_INTERVAL_MS -> settings.fastIntervalMs
        BUSY_TIMEOUT_MS -> settings.busyTimeoutMs
        PROTOCOL_VERSION -> settings.protocolVersion
        MTU -> settings.mtu
        PAYLOAD_LIMIT -> settings.payloadLimit
        ACK_GROUP_SIZE -> settings.ackGroupSize
    }

    fun with(settings: NiuBleSettings, value: Int): NiuBleSettings = when (this) {
        SCAN_SECONDS -> settings.copy(scanSeconds = value)
        CONNECT_TIMEOUT_SECONDS -> settings.copy(connectTimeoutSeconds = value)
        DISCOVERY_TIMEOUT_SECONDS -> settings.copy(discoveryTimeoutSeconds = value)
        MAX_DEVICES -> settings.copy(maxDevices = value)
        IMAGE_WIDTH -> settings.copy(imageWidth = value)
        IMAGE_HEIGHT -> settings.copy(imageHeight = value)
        FIRST_QUALITY -> settings.copy(firstQuality = value)
        SUBSEQUENT_QUALITY -> settings.copy(subsequentQuality = value)
        MIN_IMAGE_BYTES -> settings.copy(minImageBytes = value)
        SLOW_INTERVAL_MS -> settings.copy(slowIntervalMs = value)
        FAST_INTERVAL_MS -> settings.copy(fastIntervalMs = value)
        BUSY_TIMEOUT_MS -> settings.copy(busyTimeoutMs = value)
        PROTOCOL_VERSION -> settings.copy(protocolVersion = value)
        MTU -> settings.copy(mtu = value)
        PAYLOAD_LIMIT -> settings.copy(payloadLimit = value)
        ACK_GROUP_SIZE -> settings.copy(ackGroupSize = value)
    }
}

internal data class NiuBleParseResult(
    val settings: NiuBleSettings?,
    val errors: Map<NiuBleField, String>,
)

internal fun niuBleFieldValues(settings: NiuBleSettings): Map<NiuBleField, String> =
    NiuBleField.entries.associateWith { it.read(settings).toString() }

internal fun niuBleParseSettings(values: Map<NiuBleField, String>): NiuBleParseResult {
    var settings = NiuBleSettings()
    val errors = linkedMapOf<NiuBleField, String>()
    for (field in NiuBleField.entries) {
        val raw = values[field] ?: field.defaultValue.toString()
        val parsed = raw.trim().toIntOrNull()
        when {
            parsed == null -> errors[field] = "请输入整数"
            !field.accepts(parsed) -> errors[field] = field.errorMessage()
            else -> settings = field.with(settings, parsed)
        }
    }
    return NiuBleParseResult(if (errors.isEmpty()) settings else null, errors)
}

internal object NiuBleSettingsCodec {
    fun encode(settings: NiuBleSettings): Map<String, Int> =
        NiuBleField.entries.associate { it.key to it.read(settings) }

    fun encodeProfile(settings: NiuBleSettings): String = settings.imageProfile.name

    fun decode(
        values: Map<String, Int?>,
        imageProfile: NiuBleImageProfile = NiuBleImageProfile.LEGACY,
    ): NiuBleSettings {
        var settings = NiuBleSettings(imageProfile = imageProfile)
        for (field in NiuBleField.entries) {
            val stored = values[field.key]
            val value = stored?.takeIf(field::accepts) ?: field.defaultValue
            settings = field.with(settings, value)
        }
        return settings
    }
}

internal object NiuBleSettingsStore {
    private const val PREFERENCES = "niu_ble_settings"
    private const val PROFILE_KEY = "image_profile"
    private const val PREFER_ACCOUNT_SUMMARY_KEY = "prefer_account_summary_on_scan_save"

    fun load(context: Context): NiuBleSettings {
        val preferences = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
        val values = NiuBleField.entries.associate { field ->
            field.key to runCatching {
                if (preferences.contains(field.key)) {
                    preferences.getInt(field.key, field.defaultValue)
                } else {
                    null
                }
            }.getOrNull()
        }
        val profile = niuBleImageProfile(
            runCatching { preferences.getString(PROFILE_KEY, null) }.getOrNull(),
        )
        val preferSummary = runCatching {
            preferences.getBoolean(PREFER_ACCOUNT_SUMMARY_KEY, true)
        }.getOrDefault(true)
        return NiuBleSettingsCodec.decode(values, profile)
            .copy(preferAccountSummaryOnScanSave = preferSummary)
    }

    fun save(context: Context, settings: NiuBleSettings) {
        val preferences = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
        val safe = settings.sanitized()
        val editor = preferences.edit()
        for (field in NiuBleField.entries) editor.putInt(field.key, field.read(safe))
        editor.putString(PROFILE_KEY, NiuBleSettingsCodec.encodeProfile(safe))
        editor.putBoolean(PREFER_ACCOUNT_SUMMARY_KEY, safe.preferAccountSummaryOnScanSave)
        editor.apply()
    }

    fun savePreferAccountSummaryOnScanSave(context: Context, enabled: Boolean) {
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(PREFER_ACCOUNT_SUMMARY_KEY, enabled)
            .apply()
    }
}

/**
 * Small dedicated BLE custom vehicle store keyed by the standard base model. It never writes
 * into the Wi-Fi custom preset store and keeps only version/strategy overrides; other image
 * settings stay on the base model's existing per-model preference keys.
 */
internal object NiuBleCustomPresetStore {
    internal const val PREFERENCES = "niu_ble_custom_presets_v1"
    private const val PRESET_PREFIX = "preset."
    private const val ACTIVE_MODEL = "active_model"

    fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)

    internal fun load(prefs: SharedPreferences): Map<NiuPhotoModel, NiuBleCustomPreset> {
        val result = linkedMapOf<NiuPhotoModel, NiuBleCustomPreset>()
        for (model in NiuPhotoModel.entries) {
            val raw = runCatching { prefs.getString(PRESET_PREFIX + model.name, null) }.getOrNull() ?: continue
            decode(model, raw)?.let { result[model] = it }
        }
        return result
    }

    private fun decodeMode(raw: String?): NiuBleTransferMode? {
        if (raw.isNullOrEmpty()) return null
        return NiuBleTransferMode.entries.firstOrNull { it.name == raw } ?: NiuBleTransferMode.AUTO
    }

    private fun decode(model: NiuPhotoModel, raw: String): NiuBleCustomPreset? {
        val parts = raw.split('|')
        if (parts.firstOrNull() == "v2") {
            val version = parts.getOrNull(1)?.toIntOrNull() ?: return null
            return NiuBleCustomPreset(
                baseModel = model,
                version = version,
                mode20 = decodeMode(parts.getOrNull(2)),
                mode21 = decodeMode(parts.getOrNull(3)),
            ).sanitized()
        }
        // Legacy v1 "version|mode": the single stored mode belongs only to that version.
        val version = parts.getOrNull(0)?.toIntOrNull() ?: return null
        val legacyMode = decodeMode(parts.getOrNull(1)) ?: NiuBleTransferMode.AUTO
        return NiuBleCustomPreset(
            baseModel = model,
            version = version,
            mode20 = legacyMode.takeIf { version == NiuBleCustomPresetVersion20 },
            mode21 = legacyMode.takeIf { version == NiuBleCustomPresetVersion21 },
        ).sanitized()
    }

    private fun encode(preset: NiuBleCustomPreset): String =
        "v2|${preset.version}|${preset.mode20?.name.orEmpty()}|${preset.mode21?.name.orEmpty()}"

    fun load(context: Context): Map<NiuPhotoModel, NiuBleCustomPreset> = load(prefs(context))

    internal fun save(prefs: SharedPreferences, preset: NiuBleCustomPreset): Boolean {
        val safe = preset.sanitized() ?: return false
        prefs.edit()
            .putString(PRESET_PREFIX + safe.baseModel.name, encode(safe))
            .apply()
        return true
    }

    fun save(context: Context, preset: NiuBleCustomPreset): Boolean = save(prefs(context), preset)

    internal fun active(prefs: SharedPreferences): NiuBleCustomPreset? {
        val modelName = runCatching { prefs.getString(ACTIVE_MODEL, null) }.getOrNull() ?: return null
        val model = NiuPhotoModel.entries.firstOrNull { it.name == modelName } ?: return null
        return load(prefs)[model]
    }

    fun active(context: Context): NiuBleCustomPreset? = active(prefs(context))

    internal fun activeForModel(prefs: SharedPreferences, model: NiuPhotoModel?): NiuBleCustomPreset? =
        if (model == null) null else active(prefs)?.takeIf { it.baseModel == model }

    fun activeForModel(context: Context, model: NiuPhotoModel?): NiuBleCustomPreset? =
        activeForModel(prefs(context), model)

    /** Persists then activates the custom copy; the base model's other photo settings are untouched. */
    internal fun saveActive(prefs: SharedPreferences, preset: NiuBleCustomPreset): NiuBleCustomPreset? {
        val safe = preset.sanitized() ?: return null
        if (!save(prefs, safe)) return null
        prefs.edit().putString(ACTIVE_MODEL, safe.baseModel.name).apply()
        return safe
    }

    fun saveActive(context: Context, preset: NiuBleCustomPreset): NiuBleCustomPreset? =
        saveActive(prefs(context), preset)

    /** Selecting a built-in model restores its defaults without deleting the saved custom copy. */
    internal fun clearActive(prefs: SharedPreferences) {
        prefs.edit().remove(ACTIVE_MODEL).apply()
    }

    fun clearActive(context: Context) = clearActive(prefs(context))

    internal fun activate(prefs: SharedPreferences, model: NiuPhotoModel?): Boolean {
        if (model == null) {
            clearActive(prefs)
            return true
        }
        if (load(prefs)[model] == null) return false
        prefs.edit().putString(ACTIVE_MODEL, model.name).apply()
        return true
    }

    fun activate(context: Context, model: NiuPhotoModel?): Boolean = activate(prefs(context), model)

    internal fun remove(prefs: SharedPreferences, model: NiuPhotoModel): Boolean {
        val active = active(prefs)?.baseModel == model
        val edit = prefs.edit().remove(PRESET_PREFIX + model.name)
        if (active) edit.remove(ACTIVE_MODEL)
        edit.apply()
        return true
    }

    fun remove(context: Context, model: NiuPhotoModel): Boolean = remove(prefs(context), model)
}

/** Per-output wheel controls for NIU Bluetooth image projection (separate from Wi-Fi presets). */
internal data class NiuBleWheelSettings(
    val wheelZoomEnabled: Boolean = true,
    val wheelInvert: Boolean = false,
)

internal object NiuBleWheelSettingsStore {
    internal const val PREFERENCES = "niu_ble_wheel_settings_v1"
    private const val ENABLED = "wheel"
    private const val INVERT = "wheelInvert"

    internal fun load(prefs: SharedPreferences): NiuBleWheelSettings = NiuBleWheelSettings(
        wheelZoomEnabled = prefs.getBoolean(ENABLED, true),
        wheelInvert = prefs.getBoolean(INVERT, false),
    )

    fun load(context: Context): NiuBleWheelSettings =
        load(context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE))

    internal fun save(prefs: SharedPreferences, settings: NiuBleWheelSettings) {
        prefs.edit()
            .putBoolean(ENABLED, settings.wheelZoomEnabled)
            .putBoolean(INVERT, settings.wheelInvert)
            .apply()
    }

    fun save(context: Context, settings: NiuBleWheelSettings) =
        save(context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE), settings)
}
