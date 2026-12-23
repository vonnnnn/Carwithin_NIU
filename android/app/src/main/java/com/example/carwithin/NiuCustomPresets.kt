package com.example.carwithin

import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.net.Uri
import androidx.core.content.FileProvider
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.util.UUID

internal class NiuPresetFormatException(message: String) : Exception(message)

internal const val NIU_PRESET_SHARE_FORMAT = "carwithin.niu.preset"
internal const val NIU_PRESET_SHARE_VERSION = 1
internal const val NIU_PRESET_SHARE_MAX_BYTES = 64 * 1024

internal data class NiuPresetShare(
    val format: String,
    val version: Int,
    val name: String,
    val model: String,
    val mode: String,
    val width: Int,
    val height: Int,
    val fps: Int,
    val sourceFps: Int,
    val quality: Int,
    val mbps: Int,
    val gop: Int,
    val fragmented: Boolean,
    val fragmentDelayMs: Int,
    val autoRefreshMs: Int,
    val afterMotion: Boolean,
    val sps: Int,
    val packet: Int,
    val crc16: Boolean,
    val strict: Boolean,
    val heartbeat: Boolean,
    val heartbeatInterval: Int,
    val heartbeatTimeout: Int,
    val idleHeartbeat: Boolean,
    val mergeKeyframe: Boolean,
    val compatibility: Boolean,
    val adaptive: Boolean,
    val watchdog: Boolean,
    val staticSeconds: Int,
    val style: String,
    val glow: Boolean,
    val encoding: Boolean,
    val delayEnabled: Boolean,
    val delayTenths: Int,
)

internal const val NIU_SHARE_GENERIC_MODEL = "generic"

internal fun niuShareModelKey(model: InstrumentModel): String? = when (model) {
    InstrumentModel.NIU_NXT_HYPER -> "nxtHyper"
    InstrumentModel.NIU_OS_FIVE -> "nxWindPro2026"
    InstrumentModel.NIU_NX_HYPER -> "nxHyper"
    InstrumentModel.NIU_NX_PRO_2025 -> "nxPro2025"
    InstrumentModel.NIU_FX_PRO_2025 -> "fxPro2025"
    InstrumentModel.NIU_NXT_MASTER_2025 -> "nxtUltra"
    InstrumentModel.NIU_FXT_ULTRA_2025 -> "fxtUltra"
    InstrumentModel.NIU_U3_2026 -> "u3Pro"
    InstrumentModel.NIU_480, InstrumentModel.NIU_1024 -> NIU_SHARE_GENERIC_MODEL
    else -> null
}

internal fun niuShareModelFor(key: String): InstrumentModel? = when (key) {
    "nxtHyper" -> InstrumentModel.NIU_NXT_HYPER
    "nxWindPro2026" -> InstrumentModel.NIU_OS_FIVE
    "nxHyper" -> InstrumentModel.NIU_NX_HYPER
    "nxPro2025" -> InstrumentModel.NIU_NX_PRO_2025
    "fxPro2025" -> InstrumentModel.NIU_FX_PRO_2025
    "nxtUltra" -> InstrumentModel.NIU_NXT_MASTER_2025
    "fxtUltra" -> InstrumentModel.NIU_FXT_ULTRA_2025
    "u3Pro" -> InstrumentModel.NIU_U3_2026
    NIU_SHARE_GENERIC_MODEL -> InstrumentModel.NIU_480
    else -> null
}

internal fun niuShareModeKey(mode: NiuConnectionMode): String = when (mode) {
    NiuConnectionMode.DASHBOARD_WIFI -> "instrument"
    NiuConnectionMode.WIFI_DIRECT_P2P -> "p2p"
    NiuConnectionMode.PHONE_HOTSPOT -> "hotspot"
    NiuConnectionMode.CONFIGURED_NETWORK -> "joined"
}

internal fun niuShareModeForKey(key: String): NiuConnectionMode? = when (key) {
    "instrument" -> NiuConnectionMode.DASHBOARD_WIFI
    "p2p" -> NiuConnectionMode.WIFI_DIRECT_P2P
    "hotspot" -> NiuConnectionMode.PHONE_HOTSPOT
    "joined" -> NiuConnectionMode.CONFIGURED_NETWORK
    else -> null
}

internal fun niuShareStyleKey(style: NiuStaticFlashStyle): String = when (style) {
    NiuStaticFlashStyle.BREATHE -> "breathe"
    NiuStaticFlashStyle.WATER -> "water"
    NiuStaticFlashStyle.DIM -> "dim"
    NiuStaticFlashStyle.BLACK -> "black"
}

internal fun niuShareStyleFor(key: String): NiuStaticFlashStyle? = when (key) {
    "breathe" -> NiuStaticFlashStyle.BREATHE
    "water" -> NiuStaticFlashStyle.WATER
    "dim" -> NiuStaticFlashStyle.DIM
    "black" -> NiuStaticFlashStyle.BLACK
    else -> null
}

internal fun niuShareQualityValue(quality: NiuQuality): Int = when (quality) {
    NiuQuality.SAVER -> 0
    NiuQuality.STANDARD -> 1
    NiuQuality.SHARP -> 2
    NiuQuality.ULTRA -> 3
    NiuQuality.EXTREME -> 4
}

internal fun niuQualityForShare(value: Int): NiuQuality? = when (value) {
    0 -> NiuQuality.SAVER
    1 -> NiuQuality.STANDARD
    2 -> NiuQuality.SHARP
    3 -> NiuQuality.ULTRA
    4 -> NiuQuality.EXTREME
    else -> null
}

internal fun niuSharePacketValue(format: NiuPacketFormat): Int = when (format) {
    NiuPacketFormat.COUNTDOWN -> 0
    NiuPacketFormat.TIMESTAMP -> 1
    NiuPacketFormat.TIMESTAMP_COUNTDOWN -> 2
}

internal fun niuPacketForShare(value: Int): NiuPacketFormat? = when (value) {
    0 -> NiuPacketFormat.COUNTDOWN
    1 -> NiuPacketFormat.TIMESTAMP
    2 -> NiuPacketFormat.TIMESTAMP_COUNTDOWN
    else -> null
}

internal fun niuShareSourceFpsValue(rate: NiuSourceFrameRate): Int = when (rate) {
    NiuSourceFrameRate.AUTO -> 0
    NiuSourceFrameRate.FPS30 -> 30
    NiuSourceFrameRate.FPS60 -> 60
}

internal fun niuSourceFrameRateForShare(value: Int): NiuSourceFrameRate? = when (value) {
    0 -> NiuSourceFrameRate.AUTO
    30 -> NiuSourceFrameRate.FPS30
    60 -> NiuSourceFrameRate.FPS60
    else -> null
}

private val NIU_SHARE_FPS_VALUES = niuFrameRateOptions.toSet()

internal fun niuNormalizePresetName(raw: String): String? {
    val trimmed = raw.trim()
    if (trimmed.isEmpty() || trimmed.length > 64) return null
    if (trimmed.any { it.code < 0x20 || it.code == 0x7f }) return null
    return trimmed
}

internal val NIU_PRESET_SHARE_KEYS = listOf(
    "format", "version", "name", "model", "mode", "width", "height", "fps",
    "sourceFps", "quality", "mbps", "gop", "fragmented", "fragmentDelayMs",
    "autoRefreshMs", "afterMotion", "sps", "packet", "crc16", "strict",
    "heartbeat", "heartbeatInterval", "heartbeatTimeout", "idleHeartbeat",
    "mergeKeyframe", "compatibility", "adaptive", "watchdog", "staticSeconds",
    "style", "glow", "encoding", "delayEnabled", "delayTenths",
)

internal fun niuPresetShareValidationError(share: NiuPresetShare): String? {
    if (share.format != NIU_PRESET_SHARE_FORMAT) return "不支持的配置格式"
    if (share.version != NIU_PRESET_SHARE_VERSION) return "不支持的配置版本：${share.version}"
    if (niuNormalizePresetName(share.name) == null) return "配置名称需为 1–64 个非控制字符"
    if (niuShareModelFor(share.model) == null) return "未知车型标识：${share.model}"
    if (niuShareModeForKey(share.mode) == null) return "未知连接方式标识：${share.mode}"
    NiuResolutionRules.validationMessage(share.width, share.height)?.let { return it }
    if (share.fps !in NIU_SHARE_FPS_VALUES) return "不支持的帧率档位：${share.fps}"
    if (niuSourceFrameRateForShare(share.sourceFps) == null) return "不支持的源帧率：${share.sourceFps}"
    if (niuQualityForShare(share.quality) == null) return "画质需在 0–4 之间"
    if (share.mbps !in 0..6) return "码率需为 0（自动）或 1–6 Mbps"
    if (share.gop !in niuGopSeconds) return "关键帧间隔需为 1、2、3 或 5 秒"
    if (share.fragmentDelayMs !in niuFragmentDelays) return "逐片间隔不在可选范围内"
    if (share.autoRefreshMs !in niuAutoRefreshOptions) return "自动刷新间隔不在可选范围内"
    if (share.sps !in niuSpsLevels) return "H.264 等级不在可选范围内"
    if (niuPacketForShare(share.packet) == null) return "未知分片格式标识：${share.packet}"
    if (share.heartbeatInterval !in niuHeartbeatIntervals) return "心跳发送间隔不在可选范围内"
    if (share.heartbeatTimeout !in niuHeartbeatTimeouts) return "心跳超时检测不在可选范围内"
    if (share.staticSeconds !in niuStaticFlashIntervals) return "静止刷新间隔不在可选范围内"
    if (niuShareStyleFor(share.style) == null) return "未知静止刷新方式：${share.style}"
    if (share.delayTenths !in niuActiveDelayTenthsRange) return "主动延迟需在 0.1–2.0 秒之间"
    if (share.mergeKeyframe && niuShareModelFor(share.model) != InstrumentModel.NIU_FX_PRO_2025) {
        return "关键帧合并仅支持 FX Pro 2025，未导入以免改变其它车型协议"
    }
    return null
}

internal fun niuValidatePresetShare(share: NiuPresetShare) {
    niuPresetShareValidationError(share)?.let { throw NiuPresetFormatException(it) }
}

internal fun niuJsonString(value: String): String = buildString {
    append('"')
    for (ch in value) {
        when (ch) {
            '"' -> append("\\\"")
            '\\' -> append("\\\\")
            '\b' -> append("\\b")
            '\u000C' -> append("\\f")
            '\n' -> append("\\n")
            '\r' -> append("\\r")
            '\t' -> append("\\t")
            else -> if (ch.code < 0x20) append(String.format(java.util.Locale.ROOT, "\\u%04x", ch.code)) else append(ch)
        }
    }
    append('"')
}

internal fun encodeNiuPresetShare(share: NiuPresetShare): String {
    niuValidatePresetShare(share)
    val values = listOf(
        niuJsonString(share.format),
        share.version.toString(),
        niuJsonString(share.name),
        niuJsonString(share.model),
        niuJsonString(share.mode),
        share.width.toString(),
        share.height.toString(),
        share.fps.toString(),
        share.sourceFps.toString(),
        share.quality.toString(),
        share.mbps.toString(),
        share.gop.toString(),
        share.fragmented.toString(),
        share.fragmentDelayMs.toString(),
        share.autoRefreshMs.toString(),
        share.afterMotion.toString(),
        share.sps.toString(),
        share.packet.toString(),
        share.crc16.toString(),
        share.strict.toString(),
        share.heartbeat.toString(),
        share.heartbeatInterval.toString(),
        share.heartbeatTimeout.toString(),
        share.idleHeartbeat.toString(),
        share.mergeKeyframe.toString(),
        share.compatibility.toString(),
        share.adaptive.toString(),
        share.watchdog.toString(),
        share.staticSeconds.toString(),
        niuJsonString(share.style),
        share.glow.toString(),
        share.encoding.toString(),
        share.delayEnabled.toString(),
        share.delayTenths.toString(),
    )
    return NIU_PRESET_SHARE_KEYS.indices.joinToString(",", "{", "}") { index ->
        niuJsonString(NIU_PRESET_SHARE_KEYS[index]) + ":" + values[index]
    }
}

internal fun decodeNiuPresetShare(raw: String): NiuPresetShare {
    if (raw.toByteArray(Charsets.UTF_8).size > NIU_PRESET_SHARE_MAX_BYTES) {
        throw NiuPresetFormatException("配置文件超过 64 KiB 上限")
    }
    val json = try {
        val tokens = org.json.JSONTokener(raw)
        val root = tokens.nextValue() as? JSONObject ?: throw NiuPresetFormatException("需要 JSON 对象")
        if (tokens.nextClean() != '\u0000') throw NiuPresetFormatException("配置文件包含额外数据")
        root
    } catch (_: Exception) {
        throw NiuPresetFormatException("配置文件不是有效的 JSON 对象")
    }
    if (json.length() != NIU_PRESET_SHARE_KEYS.size || NIU_PRESET_SHARE_KEYS.any { !json.has(it) }) {
        throw NiuPresetFormatException("配置文件包含缺失或未知字段")
    }
    fun str(key: String): String = json.opt(key) as? String
        ?: throw NiuPresetFormatException("字段 $key 类型必须为字符串")
    fun bool(key: String): Boolean = json.opt(key) as? Boolean
        ?: throw NiuPresetFormatException("字段 $key 类型必须为布尔值")
    fun int(key: String): Int {
        val value = json.opt(key)
        val number = when (value) {
            is Int -> value.toLong()
            is Long -> value
            else -> throw NiuPresetFormatException("字段 $key 类型必须为整数")
        }
        if (number !in Int.MIN_VALUE.toLong()..Int.MAX_VALUE.toLong()) {
            throw NiuPresetFormatException("字段 $key 超出整数范围")
        }
        return number.toInt()
    }
    val share = NiuPresetShare(
        format = str("format"),
        version = int("version"),
        name = str("name"),
        model = str("model"),
        mode = str("mode"),
        width = int("width"),
        height = int("height"),
        fps = int("fps"),
        sourceFps = int("sourceFps"),
        quality = int("quality"),
        mbps = int("mbps"),
        gop = int("gop"),
        fragmented = bool("fragmented"),
        fragmentDelayMs = int("fragmentDelayMs"),
        autoRefreshMs = int("autoRefreshMs"),
        afterMotion = bool("afterMotion"),
        sps = int("sps"),
        packet = int("packet"),
        crc16 = bool("crc16"),
        strict = bool("strict"),
        heartbeat = bool("heartbeat"),
        heartbeatInterval = int("heartbeatInterval"),
        heartbeatTimeout = int("heartbeatTimeout"),
        idleHeartbeat = bool("idleHeartbeat"),
        mergeKeyframe = bool("mergeKeyframe"),
        compatibility = bool("compatibility"),
        adaptive = bool("adaptive"),
        watchdog = bool("watchdog"),
        staticSeconds = int("staticSeconds"),
        style = str("style"),
        glow = bool("glow"),
        encoding = bool("encoding"),
        delayEnabled = bool("delayEnabled"),
        delayTenths = int("delayTenths"),
    )
    niuValidatePresetShare(share)
    return share
}

internal fun niuPresetShareFromLocal(
    name: String,
    model: InstrumentModel,
    settings: NiuSettings,
): Result<NiuPresetShare> = runCatching {
    val normalizedName = niuNormalizePresetName(name)
        ?: throw NiuPresetFormatException("配置名称需为 1–64 个非控制字符")
    val modelKey = niuShareModelKey(model)
        ?: throw NiuPresetFormatException("当前车型不支持跨端配置文件")
    val share = NiuPresetShare(
        format = NIU_PRESET_SHARE_FORMAT,
        version = NIU_PRESET_SHARE_VERSION,
        name = normalizedName,
        model = modelKey,
        mode = niuShareModeKey(settings.connectionMode),
        width = settings.width,
        height = settings.height,
        fps = settings.fps,
        sourceFps = niuShareSourceFpsValue(settings.sourceFrameRate),
        quality = niuShareQualityValue(settings.quality),
        mbps = if (settings.autoBitrate) 0 else settings.fixedMbps,
        gop = settings.gopSeconds,
        fragmented = settings.fragmentedWrite,
        fragmentDelayMs = settings.fragmentDelayMs,
        autoRefreshMs = settings.autoRefreshMs,
        afterMotion = settings.refreshAfterMotion,
        sps = settings.spsLevel,
        packet = niuSharePacketValue(settings.packetFormat),
        crc16 = settings.checksum,
        strict = settings.strictNavigation,
        heartbeat = settings.heartbeatEnabled,
        heartbeatInterval = settings.heartbeatIntervalSeconds,
        heartbeatTimeout = settings.heartbeatTimeoutSeconds,
        idleHeartbeat = settings.idleHeartbeatEnabled,
        mergeKeyframe = settings.keyframeMergeEnabled,
        compatibility = if (model == InstrumentModel.NIU_OS_FIVE &&
            settings.connectionMode == NiuConnectionMode.WIFI_DIRECT_P2P) {
            settings.nxStartupStrategy == NiuNxStartupStrategy.COMPATIBLE
        } else settings.dashboardHotspotCompatEnabled,
        adaptive = settings.adaptiveFragmentPacing,
        watchdog = settings.autoReconnectOnStall,
        staticSeconds = settings.staticFlashSeconds,
        style = niuShareStyleKey(settings.staticFlashStyle),
        glow = settings.staticGlowEnabled,
        encoding = settings.encodingStrategyEnabled,
        delayEnabled = settings.activeDelayEnabled,
        delayTenths = settings.activeDelayTenths,
    )
    niuPresetShareValidationError(share)?.let { throw NiuPresetFormatException(it) }
    share
}

internal fun niuLocalSettingsFromShare(
    share: NiuPresetShare,
    model: InstrumentModel,
    localBase: NiuSettings,
): NiuSettings {
    niuValidatePresetShare(share)
    if (niuShareModelFor(share.model) != model) throw NiuPresetFormatException("配置车型与目标车型不一致")
    val connectionMode = niuShareModeForKey(share.mode)
        ?: throw NiuPresetFormatException("未知连接方式标识")
    val quality = niuQualityForShare(share.quality)
        ?: throw NiuPresetFormatException("画质需在 0–4 之间")
    val packet = niuPacketForShare(share.packet)
        ?: throw NiuPresetFormatException("未知分片格式标识")
    val source = niuSourceFrameRateForShare(share.sourceFps)
        ?: throw NiuPresetFormatException("不支持的源帧率")
    val style = niuShareStyleFor(share.style)
        ?: throw NiuPresetFormatException("未知静止刷新方式")
    val compatibilityMode = model == InstrumentModel.NIU_OS_FIVE &&
        connectionMode == NiuConnectionMode.WIFI_DIRECT_P2P
    val next = localBase.copy(
        width = share.width,
        height = share.height,
        preset = NiuPresetKind.CUSTOM,
        fps = share.fps,
        autoBitrate = share.mbps == 0,
        fixedMbps = if (share.mbps == 0) localBase.fixedMbps.coerceIn(1, 6) else share.mbps,
        quality = quality,
        gopSeconds = share.gop,
        fragmentedWrite = share.fragmented,
        fragmentDelayMs = share.fragmentDelayMs,
        autoRefreshMs = share.autoRefreshMs,
        refreshAfterMotion = share.afterMotion,
        checksum = share.crc16,
        spsLevel = share.sps,
        packetFormat = packet,
        connectionMode = connectionMode,
        strictNavigation = share.strict,
        heartbeatEnabled = share.heartbeat,
        heartbeatIntervalSeconds = share.heartbeatInterval,
        heartbeatTimeoutSeconds = share.heartbeatTimeout,
        idleHeartbeatEnabled = share.idleHeartbeat,
        keyframeMergeEnabled = share.mergeKeyframe,
        sourceFrameRate = source,
        aspectCompensation = if (localBase.width == share.width && localBase.height == share.height) {
            localBase.aspectCompensation
        } else NiuAspectCompensation.defaultFor(model, share.width, share.height),
        nxStartupStrategy = if (compatibilityMode) {
            if (share.compatibility) NiuNxStartupStrategy.COMPATIBLE else NiuNxStartupStrategy.STRICT
        } else {
            localBase.nxStartupStrategy
        },
        dashboardHotspotCompatEnabled = share.compatibility,
        adaptiveFragmentPacing = share.adaptive,
        autoReconnectOnStall = share.watchdog,
        staticFlashSeconds = share.staticSeconds,
        staticFlashStyle = style,
        staticGlowEnabled = share.glow,
        encodingStrategyEnabled = share.encoding,
        activeDelayEnabled = share.delayEnabled,
        activeDelayTenths = share.delayTenths,
    )
    return next.sanitizedFor(model, preserveAdvanced = true).copy(preset = NiuPresetKind.CUSTOM)
}

/** User-facing note when a cross-platform marker is preserved but not effective on Android. */
internal fun niuShareCompatibilityNotice(share: NiuPresetShare): String? {
    val model = niuShareModelFor(share.model) ?: return null
    val mode = niuShareModeForKey(share.mode) ?: return null
    val notes = mutableListOf<String>()
    val compatActive = when {
        model == InstrumentModel.NIU_OS_FIVE && mode == NiuConnectionMode.WIFI_DIRECT_P2P -> true
        niuDashboardHotspotCompatModel(model) && mode == NiuConnectionMode.DASHBOARD_WIFI -> true
        else -> false
    }
    if (share.compatibility && !compatActive) {
        notes += "compatibility 标记会随配置保留和再次分享，但 Android 当前车型/连接方式按原有协议逻辑运行，不会切换兼容链"
    }
    return notes.takeIf { it.isNotEmpty() }?.joinToString("；")
}

internal fun niuPresetShareSummary(share: NiuPresetShare): String {
    val model = niuShareModelFor(share.model)
    val mode = niuShareModeForKey(share.mode)
    val quality = niuQualityForShare(share.quality)?.title ?: share.quality.toString()
    val bitrate = if (share.mbps == 0) "自动码率" else "${share.mbps} Mbps"
    val fps = if (share.fps == 0) "动态" else "$share.fps FPS"
    return listOf(
        "车型：${model?.title ?: share.model}",
        "连接方式：${mode?.title ?: share.mode}",
        "参数：${share.width}×${share.height} · $fps · 源 ${share.sourceFps} FPS · $quality · $bitrate · GOP ${share.gop} 秒",
        "协议：分片 ${share.packet} · CRC16 ${if (share.crc16) "开" else "关"} · 严格 ${if (share.strict) "开" else "关"} · 兼容 ${if (share.compatibility) "开" else "关"}",
        "静止刷新：${if (share.staticSeconds == 0) "关闭" else "${share.staticSeconds} 秒 / ${share.style} / 白圈 ${if (share.glow) "开" else "关"}"} · 编码策略 ${if (share.encoding) "开" else "关"} · 主动延迟 ${if (share.delayEnabled) "${share.delayTenths / 10.0} 秒" else "关"}",
    ).joinToString("\n")
}

// ---------- Local custom presets ----------

internal data class NiuCustomPreset(
    val id: String,
    val name: String,
    val model: InstrumentModel,
    val settings: NiuSettings,
)

internal fun niuDefaultCustomPresetName(model: InstrumentModel): String {
    val base = model.title.removeSuffix("（实验）").trim()
    return "$base 自定义"
}

/** Factory defaults for a built-in Wi-Fi model source; independent from live settings. */
internal fun niuFactoryCustomSettings(model: InstrumentModel): NiuSettings {
    require(model.usesNiu && model != InstrumentModel.NIU_BLE) { "需要小牛 Wi-Fi 车型" }
    return NiuSettings.defaultFor(model)
        .sanitizedFor(model, preserveAdvanced = true)
        .copy(preset = NiuPresetKind.CUSTOM)
}

internal fun niuUniqueCustomPresetName(
    desired: String,
    existing: List<NiuCustomPreset>,
    ignoreId: String? = null,
): String? {
    val normalized = niuNormalizePresetName(desired) ?: return null
    val names = existing.asSequence().filter { it.id != ignoreId }.map { it.name.lowercase() }.toHashSet()
    if (normalized.lowercase() !in names) return normalized
    var index = 2
    while (true) {
        val suffix = " $index"
        val base = normalized.take(64 - suffix.length).trimEnd().dropLastWhile { it.isHighSurrogate() }
        val candidate = base + suffix
        if (candidate.lowercase() !in names) return candidate
        index++
    }
}

/** A network binding alone is not a video edit. Subsequent edits replace only the active copy. */
internal fun niuEditedPreset(
    list: List<NiuCustomPreset>, active: NiuCustomPreset?, model: InstrumentModel,
    before: NiuSettings, after: NiuSettings,
): NiuCustomPreset? {
    val value = after.copy(preset = NiuPresetKind.CUSTOM)
    if (active != null) return active.copy(settings = value)
    val previous = before.copy(
        preset = NiuPresetKind.CUSTOM,
        ipOverride = after.ipOverride, configuredIpOverride = after.configuredIpOverride,
        hotspotIpOverride = after.hotspotIpOverride,
    )
    if (previous == value) return null
    val name = niuUniqueCustomPresetName(niuDefaultCustomPresetName(model), list) ?: return null
    return NiuCustomPreset(NiuCustomPresetStore.newId(), name, model, value)
}

internal const val NIU_CUSTOM_PRESET_PREFS = "niu_custom_presets_v1"
private const val NIU_CUSTOM_PRESET_LIST_KEY = "presets"
private const val NIU_CUSTOM_PRESET_ACTIVE_KEY = "active_id"

internal object NiuCustomPresetStore {
    fun newId(): String = UUID.randomUUID().toString()

    fun load(prefs: SharedPreferences): List<NiuCustomPreset> {
        val raw = prefs.getString(NIU_CUSTOM_PRESET_LIST_KEY, null) ?: return emptyList()
        val array = runCatching { JSONArray(raw) }.getOrNull() ?: return emptyList()
        val result = mutableListOf<NiuCustomPreset>()
        for (index in 0 until array.length()) {
            val item = array.optJSONObject(index) ?: continue
            val id = item.optString("id", "").takeIf { runCatching { UUID.fromString(it) }.isSuccess } ?: continue
            val name = niuNormalizePresetName(item.optString("name", "")) ?: continue
            val model = InstrumentModel.entries.firstOrNull {
                it.name == item.optString("model", "") && it.usesNiu && it != InstrumentModel.NIU_BLE && it.profile != null
            } ?: continue
            val settingsRaw = item.optString("settings", "")
            if (settingsRaw.isBlank()) continue
            val fallback = NiuSettings.defaultFor(model)
            val settings = runCatching {
                NiuSettingsCodec.decode(settingsRaw, fallback, model, preserveAdvanced = true)
            }.getOrNull() ?: continue
            val normalized = settings.copy(preset = NiuPresetKind.CUSTOM)
            if (result.none { it.id == id }) result += NiuCustomPreset(id, name, model, normalized)
        }
        return result
    }

    fun save(prefs: SharedPreferences, presets: List<NiuCustomPreset>) {
        val array = JSONArray()
        for (preset in presets) {
            array.put(JSONObject().apply {
                put("id", preset.id)
                put("name", preset.name)
                put("model", preset.model.name)
                put("settings", NiuSettingsCodec.encode(preset.settings))
            })
        }
        prefs.edit().putString(NIU_CUSTOM_PRESET_LIST_KEY, array.toString()).apply()
    }

    fun activeId(prefs: SharedPreferences): String? =
        prefs.getString(NIU_CUSTOM_PRESET_ACTIVE_KEY, null)?.takeIf { value ->
            runCatching { UUID.fromString(value) }.isSuccess
        }

    fun setActiveId(prefs: SharedPreferences, id: String?) {
        prefs.edit().apply {
            if (id == null) remove(NIU_CUSTOM_PRESET_ACTIVE_KEY) else putString(NIU_CUSTOM_PRESET_ACTIVE_KEY, id)
        }.apply()
    }
}

// ---------- Share/import file helpers ----------

internal class NiuPresetFileProvider : FileProvider()

internal object NiuPresetShareFiles {
    private const val CACHE_SUBDIR = "niu_preset_files"

    fun writeCacheProfile(context: Context, json: String): File {
        val dir = File(context.cacheDir, CACHE_SUBDIR)
        if (!dir.isDirectory && !dir.mkdirs()) throw IllegalStateException("无法创建配置缓存目录")
        val expired = System.currentTimeMillis() - 86_400_000L
        dir.listFiles()?.forEach { if (it.isFile && it.lastModified() < expired) it.delete() }
        // Random UUID file name; the user-provided preset name never becomes a path.
        val file = File(dir, UUID.randomUUID().toString() + ".cwprofile")
        file.writeText(json, Charsets.UTF_8)
        file.setReadOnly()
        return file
    }

    fun shareIntent(context: Context, file: File): Intent {
        if (!file.isFile || !file.name.endsWith(".cwprofile")) throw IllegalStateException("配置文件不存在")
        val uri = FileProvider.getUriForFile(context, context.packageName + ".niu_presets", file)
        return Intent(Intent.ACTION_SEND).apply {
            type = "application/octet-stream"
            putExtra(Intent.EXTRA_STREAM, uri)
            putExtra(Intent.EXTRA_SUBJECT, "CarWithin 小牛投屏配置")
            clipData = ClipData.newRawUri("CarWithin 小牛投屏配置", uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
    }

    fun supportsFileName(name: String?) = name?.endsWith(".cwprofile", ignoreCase = true) == true

    fun readImport(context: Context, uri: Uri, maxBytes: Int = NIU_PRESET_SHARE_MAX_BYTES): String {
        val column = android.provider.OpenableColumns.DISPLAY_NAME
        val name = context.contentResolver.query(uri, arrayOf(column), null, null, null)?.use { cursor ->
            val index = cursor.getColumnIndex(column)
            if (index >= 0 && cursor.moveToFirst()) cursor.getString(index) else null
        } ?: uri.lastPathSegment
        if (!supportsFileName(name)) throw NiuPresetFormatException("请选择 .cwprofile 配置文件")
        val input = context.contentResolver.openInputStream(uri)
            ?: throw NiuPresetFormatException("无法打开所选配置文件")
        val bytes = input.use { stream ->
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(8 * 1024)
            var total = 0
            while (true) {
                val count = stream.read(buffer)
                if (count < 0) break
                total += count
                if (total > maxBytes) throw NiuPresetFormatException("配置文件超过 64 KiB 上限")
                out.write(buffer, 0, count)
            }
            out.toByteArray()
        }
        if (bytes.isEmpty()) throw NiuPresetFormatException("配置文件为空")
        val text = try {
            Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes))
                .toString()
        } catch (_: Exception) {
            throw NiuPresetFormatException("配置文件不是有效的 UTF-8 文本")
        }
        return text.removePrefix("\uFEFF")
    }
}
