package com.example.carwithin

import android.content.SharedPreferences
import org.json.JSONObject
import java.net.Inet4Address
import java.net.InetAddress
import kotlin.math.roundToLong

/*
 * NIU Wi-Fi dashboard settings.
 *
 * The wire protocol (NiuProtocol/NiuConnection/MirrorSession) lives in the core tree.
 * This file only describes what the user can choose, how it is validated, persisted and
 * converted into an effective StreamProfile + NiuStreamOptions. Keeping it free of Android
 * UI classes lets the JVM tests check sizes, bitrate maths, presets and stored values.
 *
 * All sending controls are independent: changing the size does not silently rewrite the
 * frame rate, bitrate, checksum, SPS level, keyframe interval or display area. Strict
 * confirmation, heartbeats, timeout detection and reply logging are independent too.
 */

internal enum class NiuPresetKind {
    STANDARD,
    CUSTOM,
}

/**
 * Wire framing is independent of the dashboard size. COUNTDOWN is the Android official
 * layout (5A A5 + u24 length + descending fragment counter + checksum). TIMESTAMP is the
 * experimental layout with timestamps and byte offsets and no checksum field.
 * TIMESTAMP_COUNTDOWN is the U3 layout with Unix seconds, full access-unit size, a
 * zero-based fragment index, a descending countdown and a mandatory CRC16.
 */
internal enum class NiuPacketFormat(val title: String) {
    COUNTDOWN("倒计数（标准）"),
    TIMESTAMP("时间戳＋字节偏移"),
    TIMESTAMP_COUNTDOWN("时间戳＋倒计数"),
}

internal val niuPacketFormats = NiuPacketFormat.entries

internal enum class NiuQuality(val title: String, val bitsPerPixel: Double) {
    SAVER("省流", 0.10),
    STANDARD("标准", 0.16),
    SHARP("清晰", 0.24),
    ULTRA("超清", 0.32),
    EXTREME("极清", 0.40),
}

/** 0 selects the dynamic 10–60 FPS schedule; the other values are fixed send rates. */
internal const val NIU_DYNAMIC_FPS = 0
internal const val NIU_MAP_FPS = 6

internal fun niuMapIntervalMs(speedKmh: Double?): Long = when {
    speedKmh == null || !speedKmh.isFinite() || speedKmh <= 0 || speedKmh > 30 -> 500L
    speedKmh <= 10 -> 170L
    speedKmh <= 20 -> 200L
    speedKmh <= 25 -> 250L
    else -> 320L
}
internal val niuFrameRates = listOf(10, 13, 15, 20, 30, 40, 50, 60)
internal val niuFrameRateOptions = listOf(NIU_DYNAMIC_FPS, NIU_MAP_FPS) + niuFrameRates
internal val niuFragmentDelays = listOf(0, 1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30, 40, 50, 75, 100)
internal val niuAutoRefreshOptions =
    listOf(0, 200, 300, 500, 750, 1000, 1500, 2000, 3000, 5000, 8000, 10000, 15000, 20000, 30000, 60000, 120000, 300000)
internal val niuFixedBitrateMbps = (1..6).toList()
internal val niuGopSeconds = listOf(1, 2, 3, 5)
internal val niuHeartbeatIntervals = listOf(1, 2, 3, 5)
internal val niuHeartbeatTimeouts = listOf(0, 10, 15, 30)
internal val niuStaticFlashIntervals = listOf(0, 5, 8, 10, 15, 20, 25, 30)
internal val niuActiveDelayTenthsRange = 1..20
internal const val NIU_DEFAULT_ACTIVE_DELAY_TENTHS = 5

internal enum class NiuStaticFlashStyle(val title: String, val isAnimation: Boolean) {
    BREATHE("呼吸光影", true),
    WATER("水波光影", true),
    DIM("暗场", false),
    BLACK("黑场", false),
}

internal fun niuStaticFlashIntervalLabel(seconds: Int): String =
    if (seconds <= 0) "关闭" else "$seconds 秒"

internal fun niuActiveDelayLabel(tenths: Int): String =
    String.format(java.util.Locale.ROOT, "%.1f 秒", tenths.coerceIn(1, 20) / 10.0)

/** 0 means "leave the encoder SPS untouched"; the other values are level_idc values. */
internal val niuSpsLevels = listOf(0, 22, 30, 31, 32, 40, 42)

/** Four Android official sizes; the NXT Hyper model default is 800×260. */
internal val niuOfficialSizes = listOf(800 to 336, 800 to 480, 480 to 192, 1024 to 600)

/** The wide shortcut is available without changing the four official protocol sizes. */
internal val niuWideSize = 800 to 260
internal val niuStandardSizes = listOf(niuWideSize) + niuOfficialSizes

/** Only explicit standard-size choices on these models also select the standard video settings. */
internal fun niuUsesOfficialVideoDefaults(model: InstrumentModel): Boolean =
    model == InstrumentModel.NIU_NX_PRO_2025 || model == InstrumentModel.NIU_FX_PRO_2025

internal const val NIU_MIN_SIDE = 240
internal const val NIU_MAX_SIDE = 1920
internal const val NIU_MAX_AREA = 1920 * 1080
internal const val NIU_MIN_BITRATE = 400_000
internal const val NIU_MAX_BITRATE = 6_000_000

/** NXT and FXT Ultra 2025 share the original strict timestamp/countdown reference defaults. */
internal val niuNewSessionModels = setOf(
    InstrumentModel.NIU_NXT_MASTER_2025,
    InstrumentModel.NIU_FXT_ULTRA_2025,
)

/** Only these Android models use the dashboard-hotspot compatibility chain by default. */
internal fun niuDashboardHotspotCompatModel(model: InstrumentModel): Boolean =
    model == InstrumentModel.NIU_NX_HYPER || model == InstrumentModel.NIU_U3_2026

internal val InstrumentModel.resetsToDashboardWifiOnSelection: Boolean
    get() = this == InstrumentModel.NIU_NXT_HYPER || niuDashboardHotspotCompatModel(this)

/** Only explicit stock selection resets the route. Loading a saved preset keeps manual edits. */
internal fun NiuSettings.forBuiltinSelection(model: InstrumentModel): NiuSettings = when {
    niuPhoneHotspotCaptureModel(model) -> NiuSettings.defaultFor(model)
    niuPhoneHotspotCompatibilityModel(model) ->
        copy(connectionMode = NiuConnectionMode.PHONE_HOTSPOT, dashboardApRequested = false)
    model.resetsToDashboardWifiOnSelection ->
        copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI, dashboardApRequested = false)
    else -> this
}

/** Output preset size for NEW/default/reset settings; physical profile sizes stay untouched. */
internal fun niuModelDefaultVideoSize(model: InstrumentModel): Pair<Int, Int> = when (model) {
    InstrumentModel.NIU_NX_HYPER, InstrumentModel.NIU_NXT_HYPER -> 800 to 336
    InstrumentModel.NIU_NX_PRO_2025, InstrumentModel.NIU_FX_PRO_2025 -> 800 to 336
    else -> model.profile?.let { it.width() to it.height() } ?: (800 to 480)
}

internal object NiuResolutionRules {
    /** Returns null when the size is allowed; otherwise a short Chinese reason. */
    fun validationMessage(width: Int, height: Int): String? {
        if (width <= 0 || height <= 0) return "宽度和高度必须为正整数。"
        if (width % 2 != 0 || height % 2 != 0) return "宽度和高度需为偶数。"
        // 480×192 is the Android official small-dashboard size; its CarLife source is 800×320.
        if (width == 480 && height == 192) return null
        if (width !in NIU_MIN_SIDE..NIU_MAX_SIDE || height !in NIU_MIN_SIDE..NIU_MAX_SIDE) {
            return "宽度和高度需在 240–1920 之间（480×192 除外）。"
        }
        if (width.toLong() * height > NIU_MAX_AREA) return "画面面积不能超过 1920×1080。"
        return null
    }

    fun valid(width: Int, height: Int) = validationMessage(width, height) == null
}

internal fun niuAutoRefreshLabel(milliseconds: Int): String {
    if (milliseconds <= 0) return "关闭"
    return if (milliseconds % 1000 == 0) "${milliseconds / 1000} 秒"
    else "${milliseconds / 1000.0} 秒"
}

internal fun niuFragmentDelayLabel(milliseconds: Int) =
    if (milliseconds <= 0) "0 ms（最快）" else "$milliseconds ms"

internal fun niuSpsLevelLabel(level: Int): String = when (level) {
    0 -> "自动（保留 SPS）"
    22 -> "2.2"
    30 -> "3.0"
    31 -> "3.1"
    32 -> "3.2"
    40 -> "4.0"
    42 -> "4.2"
    else -> "自动（保留 SPS）"
}

internal fun niuFrameRateLabel(fps: Int): String = when (fps) {
    NIU_MAP_FPS -> "地图节拍（2–6 FPS）"
    NIU_DYNAMIC_FPS -> "动态（10–60 FPS）"
    15 -> "15 FPS（小牛 APP 原版）"
    else -> "$fps FPS"
}

internal fun niuHeartbeatIntervalLabel(seconds: Int) = "$seconds 秒"

internal fun niuHeartbeatTimeoutLabel(seconds: Int) =
    if (seconds <= 0) "关闭" else "$seconds 秒"

/** UI label for the independent compatibility switch; never conflates it with periodic heartbeat. */
internal fun niuIdleHeartbeatLabel(enabled: Boolean): String =
    if (enabled) "开启（写空闲 >3 秒补发，读空闲 >10 秒超时）" else "关闭（保留原周期心跳/超时配置）"

/** Effective explanation for all four main-heartbeat / idle-policy combinations. */
internal fun niuIdleHeartbeatEffectiveLabel(heartbeatEnabled: Boolean, idleEnabled: Boolean): String = when {
    !heartbeatEnabled -> "未生效：主心跳关闭时不发送任何心跳，空闲策略不生效"
    idleEnabled -> "生效：仅写空闲 >3 秒补发心跳、有效读空闲 >10 秒超时，不叠加周期发送"
    else -> "关闭：按上方原周期心跳间隔与原超时配置执行"
}

/** NX 风速 Pro 2026 over direct P2P only: compatible launch or the old strict confirmation. */
internal enum class NiuNxStartupStrategy(val title: String, val summary: String) {
    COMPATIBLE(
        "兼容启动",
        "复用旧版非严格启动：先 05/09 握手，再 05/07 启动，不等待 06/07 即允许首帧；首帧后每 2 秒主动发送心跳，连续 30 秒无有效回包才断开。",
    ),
    STRICT(
        "严格确认",
        "仅发 05/07，收到 06/07 seq0 状态 0 后才允许首帧；10 秒确认超时，首帧后每 2 秒主动心跳，30 秒无有效回包断开。",
    ),
}

internal val niuNxStartupStrategies = NiuNxStartupStrategy.entries

internal enum class NiuSourceFrameRate(val raw: Int, val title: String) {
    AUTO(0, "自动"),
    FPS30(30, "30 FPS"),
    FPS60(60, "60 FPS"),
}

/** Auto resolves at start to 30 for fixed output <= 30 FPS, otherwise 60. */
internal object NiuSourceFrameRateResolver {
    fun resolve(source: NiuSourceFrameRate, outputFps: Int): Int = when (source) {
        NiuSourceFrameRate.FPS30 -> 30
        NiuSourceFrameRate.FPS60 -> 60
        NiuSourceFrameRate.AUTO -> if (outputFps in 1..30) 30 else 60
    }
}

/**
 * How the phone reaches the dashboard's TCP 11119 endpoint. The first entry is the
 * historical dashboard-AP route and stays the default for every saved install.
 */
internal enum class NiuConnectionMode(val title: String, val summary: String) {
    DASHBOARD_WIFI(
        "仪表 Wi-Fi（原有）",
        "使用系统 Wi-Fi 已加入的小牛仪表热点；留空时优先使用当前 Wi-Fi 网关，其次使用 192.168.1.1。",
    ),
    PHONE_HOTSPOT(
        "手机 Wi-Fi",
        "选择热点来源，开始投屏时通过已授权蓝牙自动配网。",
    ),
    CONFIGURED_NETWORK(
        "已配置网络",
        "使用当前已连接的 Wi-Fi/以太网，并连接保存的仪表 IPv4；不回退到其他网络。",
    ),
    WIFI_DIRECT_P2P(
        "Wi-Fi 直连（P2P）",
        "扫描并选择仪表，使用系统 P2P 组主地址；不使用手动 IPv4。",
    ),
}

internal val NiuConnectionMode.presetLabel: String
    get() = when (this) {
        NiuConnectionMode.DASHBOARD_WIFI -> "仪表 Wi-Fi"
        NiuConnectionMode.WIFI_DIRECT_P2P -> "Wi-Fi Direct"
        else -> title
    }

internal fun niuConnectionMode(raw: String?, fallback: NiuConnectionMode) =
    NiuConnectionMode.entries.firstOrNull { it.name == raw } ?: fallback

/** Home Wi-Fi shortcut selection; actual SSID with no mode prefix, never generic CarPlay SSID. */
internal fun niuWifiPresetSelectionLabel(mode: NiuConnectionMode, boundSSID: String?): String {
    val ssid = boundSSID?.trim().orEmpty()
    return when (mode) {
        NiuConnectionMode.DASHBOARD_WIFI ->
            if (ssid.isEmpty()) "仪表 Wi-Fi · 仅使用当前网络" else ssid
        NiuConnectionMode.PHONE_HOTSPOT ->
            if (ssid.isEmpty()) "${mode.title} · 未设置" else ssid
        NiuConnectionMode.CONFIGURED_NETWORK ->
            if (ssid.isEmpty()) "已配置网络" else ssid
        NiuConnectionMode.WIFI_DIRECT_P2P -> "Wi-Fi 直连（P2P）"
    }
}

internal fun niuWifiPresetShortcutText(mode: NiuConnectionMode, boundSSID: String?): String =
    "Wi-Fi 预设：" + niuWifiPresetSelectionLabel(mode, boundSSID) + "  ›"

internal data class NiuDashboardInterop(
    val strict: Boolean = false,
    val heartbeat: Boolean = false,
    val interval: Int = 3,
    val timeout: Int = 0,
    val idle: Boolean = false,
    val logging: Boolean = false,
    val crc16: Boolean = false,
    val compatibility: Boolean = false,
) {
    val effective: NiuDashboardInterop
        get() = if (compatibility) NiuDashboardInterop(logging = logging) else this
}

internal data class NiuSettings(
    val width: Int = 800,
    val height: Int = 480,
    val preset: NiuPresetKind = NiuPresetKind.STANDARD,
    val fps: Int = 60,
    val autoBitrate: Boolean = false,
    val fixedMbps: Int = 6,
    val quality: NiuQuality = NiuQuality.EXTREME,
    val gopSeconds: Int = 1,
    val fragmentedWrite: Boolean = true,
    val fragmentDelayMs: Int = 1,
    val autoRefreshMs: Int = 3000,
    val refreshAfterMotion: Boolean = false,
    val checksum: Boolean = true,
    val spsLevel: Int = 0,
    val packetFormat: NiuPacketFormat = NiuPacketFormat.COUNTDOWN,
    val ipOverride: String = "",
    val connectionMode: NiuConnectionMode = NiuConnectionMode.DASHBOARD_WIFI,
    /** Test switch: off by default; on disables local/route validation when a manual local IP is filled. */
    val skipNetworkValidation: Boolean = false,
    val localIpOverride: String = "",
    val dashboardApRequested: Boolean = false,
    val hotspotIpOverride: String = "",
    val configuredIpOverride: String = "",
    /** Phone-hotspot-only optional low-bitrate adaptive runtime; default off, persisted. */
    val phoneHotspotLowBitrateAdaptive: Boolean = false,
    val wheelZoomEnabled: Boolean = true,
    val wheelInvert: Boolean = false,
    /** Experimental NXT Hyper 2024 v20 preference; model defaults enable it only for NXT Hyper. */
    val wheelCompatibilityEnabled: Boolean = false,
    val strictNavigation: Boolean = false,
    val fxDashboardStrict: Boolean = false,
    val heartbeatEnabled: Boolean = true,
    val heartbeatIntervalSeconds: Int = 2,
    val heartbeatTimeoutSeconds: Int = 0,
    /** Independent opt-in Android NIO compatibility policy; defaults off for every model. */
    val idleHeartbeatEnabled: Boolean = false,
    /** FX Pro 2025 only experimental strategy: SPS/PPS+IDR in one access unit; defaults off. */
    val keyframeMergeEnabled: Boolean = false,
    val replyLogging: Boolean = false,
    val sourceFrameRate: NiuSourceFrameRate = NiuSourceFrameRate.AUTO,
    /** Wi-Fi-only pixel aspect compensation; encoded output size never changes. */
    val aspectCompensation: NiuAspectCompensation = NiuAspectCompensation.NONE,
    /** NX direct launch strategy; independent of normal routes and other models. Default compatible. */
    val nxStartupStrategy: NiuNxStartupStrategy = NiuNxStartupStrategy.COMPATIBLE,
    /** NX Hyper / U3 Pro dashboard-hotspot compatibility; only effective in dashboard Wi-Fi. */
    val dashboardHotspotCompatEnabled: Boolean = false,
    val adaptiveFragmentPacing: Boolean = false,
    val autoReconnectOnStall: Boolean = false,
    /** Advanced options for all NIU Wi-Fi modes. */
    val frames: NiuFrameOptions = NiuFrameOptions(),
    val staticFlashSeconds: Int = 0,
    val staticFlashStyle: NiuStaticFlashStyle = NiuStaticFlashStyle.BREATHE,
    val staticGlowEnabled: Boolean = false,
    val encodingStrategyEnabled: Boolean = false,
    val activeDelayEnabled: Boolean = false,
    val activeDelayTenths: Int = NIU_DEFAULT_ACTIVE_DELAY_TENTHS,
    val dashboardInterop: NiuDashboardInterop = NiuDashboardInterop(),
    /** Model identity from [defaultFor], never persisted; dimensions never imply this policy. */
    val nxPro2026: Boolean = false,
    val nxPro2025: Boolean = false,
    val fxPro2025: Boolean = false,
    val nxHyper: Boolean = false,
    val u3Pro2026: Boolean = false,
    /** Model identity for the Android NXT Hyper / NX Hyper official phone-hotspot capture profile. */
    val phoneHotspotCapture: Boolean = false,
) {
    val dynamicFps: Boolean get() = fps == NIU_DYNAMIC_FPS

    /** Fixed rates keep their value; Auto resolves from the output rate. */
    fun resolvedSourceFps(): Int = NiuSourceFrameRateResolver.resolve(
        sourceFrameRate,
        if (dynamicFps) 60 else fps,
    )

    /** Never zero: dynamic mode asks the CarLife source for its resolved 30/60 rate. */
    fun effectiveFps(): Int = if (dynamicFps) resolvedSourceFps() else fps

    /** NX shares video settings across routes, but its P2P receiver requires timestamps and CRC16. */
    val p2pTransmitActive: Boolean
        get() = nxPro2026 && connectionMode == NiuConnectionMode.WIFI_DIRECT_P2P

    val dashboardCompatibility: Boolean
        get() = connectionMode == NiuConnectionMode.DASHBOARD_WIFI && dashboardApRequested

    val connectionTitle: String get() = if (dashboardCompatibility) "兼容 Wi-Fi" else connectionMode.title

    fun wifiPresetLabel(ssid: String?): String =
        if (dashboardCompatibility) listOfNotNull("兼容 Wi-Fi", ssid?.trim()?.takeIf { it.isNotEmpty() }).joinToString(" · ")
        else niuWifiPresetSelectionLabel(connectionMode, ssid)

    val wifiDirect: Boolean get() = connectionMode == NiuConnectionMode.WIFI_DIRECT_P2P

    val nxCompatibleStartupActive: Boolean
        get() = p2pTransmitActive && nxStartupStrategy == NiuNxStartupStrategy.COMPATIBLE

    val phoneHotspotLowBitrateActive: Boolean
        get() = connectionMode == NiuConnectionMode.PHONE_HOTSPOT && phoneHotspotLowBitrateAdaptive

    /** Includes both ordinary and Bluetooth-activated dashboard Wi-Fi. */
    val dashboardHotspotCompatActive: Boolean
        get() = connectionMode == NiuConnectionMode.DASHBOARD_WIFI

    val effectiveAdaptiveFragmentPacing: Boolean
        get() = adaptiveFragmentPacing

    val effectiveAutoReconnectOnStall: Boolean
        get() = autoReconnectOnStall

    val effectiveStaticFlashSeconds: Int
        get() = if (staticFlashSeconds in niuStaticFlashIntervals) {
            staticFlashSeconds
        } else 0

    val effectiveStaticFlashStyle: NiuStaticFlashStyle
        get() = staticFlashStyle

    val effectiveStaticGlow: Boolean
        get() = effectiveStaticFlashSeconds > 0 &&
            staticFlashStyle.isAnimation && staticGlowEnabled

    val effectiveEncodingStrategy: Boolean
        get() = encodingStrategyEnabled

    val effectiveSpsLevel: Int
        get() = if (effectiveEncodingStrategy) {
            NiuEncodingStrategy.spsLevelFor(width, height, effectiveFps())
        } else spsLevel

    val effectiveActiveDelayMillis: Int
        get() = if (activeDelayEnabled &&
            activeDelayTenths in niuActiveDelayTenthsRange) activeDelayTenths * 100 else 0

    val effectivePacketFormat: NiuPacketFormat
        get() = when {
            p2pTransmitActive || dashboardCompatibility -> NiuPacketFormat.TIMESTAMP_COUNTDOWN
            dashboardHotspotCompatActive -> NiuPacketFormat.COUNTDOWN
            else -> packetFormat
        }

    val effectiveChecksum: Boolean get() = when {
        p2pTransmitActive || dashboardCompatibility -> true
        dashboardHotspotCompatActive -> dashboardInterop.effective.crc16
        else -> checksum
    }

    val effectiveStrictNavigation: Boolean get() = when {
        p2pTransmitActive -> nxStartupStrategy == NiuNxStartupStrategy.STRICT
        dashboardCompatibility || connectionMode == NiuConnectionMode.PHONE_HOTSPOT -> true
        dashboardHotspotCompatActive -> dashboardInterop.effective.strict
        else -> strictNavigation
    }

    /**
     * All Wi-Fi Direct streams use a 2s periodic heartbeat and 30s reply timeout after the first frame.
     * Dashboard preferences are independent of all other modes.
     * Other models/routes keep their configured heartbeat switch.
     */
    val connectionKeepAlive: Boolean get() =
        frames.latency(dashboardCompatibility, connectionMode == NiuConnectionMode.PHONE_HOTSPOT)?.keepAlive != false

    val effectiveHeartbeatEnabled: Boolean get() = when {
        !connectionKeepAlive -> false
        wifiDirect || dashboardCompatibility -> true
        dashboardHotspotCompatActive -> dashboardInterop.effective.heartbeat
        else -> heartbeatEnabled
    }

    val effectiveIdleHeartbeatEnabled: Boolean get() = when {
        !connectionKeepAlive -> false
        wifiDirect || dashboardCompatibility -> false
        connectionMode == NiuConnectionMode.PHONE_HOTSPOT -> heartbeatEnabled
        dashboardHotspotCompatActive -> dashboardInterop.effective.idle
        else -> idleHeartbeatEnabled
    }

    val effectiveHeartbeatIntervalSeconds: Int
        get() = when {
            wifiDirect -> NiuIdleHeartbeatPolicy.P2P_HEARTBEAT_SECONDS
            dashboardCompatibility || connectionMode == NiuConnectionMode.PHONE_HOTSPOT -> 3
            dashboardHotspotCompatActive -> dashboardInterop.effective.interval
            else -> heartbeatIntervalSeconds
        }

    val effectiveHeartbeatTimeoutSeconds: Int get() = when {
        !connectionKeepAlive -> 0
        wifiDirect -> NiuIdleHeartbeatPolicy.P2P_REPLY_TIMEOUT_SECONDS
        dashboardHotspotCompatActive -> dashboardInterop.effective.timeout
        else -> heartbeatTimeoutSeconds
    }

    val effectiveReplyLogging: Boolean
        get() = if (dashboardHotspotCompatActive) dashboardInterop.logging else replyLogging

    val fpsLabel: String
        get() = when {
            dynamicFps -> "动态 10–60 FPS · 源 ${resolvedSourceFps()} FPS"
            else -> niuFrameRateLabel(fps)
        }

    val sourceFrameRateLabel: String
        get() = if (sourceFrameRate == NiuSourceFrameRate.AUTO) {
            "自动（${resolvedSourceFps()} FPS）"
        } else sourceFrameRate.title

    val effectiveBitrate: Int
        get() {
            if (!autoBitrate) return fixedMbps.coerceIn(1, 6) * 1_000_000
            val bits = width.toLong() * height * effectiveFps() * quality.bitsPerPixel
            return bits.roundToLong().coerceIn(NIU_MIN_BITRATE.toLong(), NIU_MAX_BITRATE.toLong()).toInt()
        }

    fun presetTitle(model: InstrumentModel): String = when (preset) {
        NiuPresetKind.STANDARD -> "标准预设"
        NiuPresetKind.CUSTOM -> "自定义尺寸"
    }

    fun shortSummary(model: InstrumentModel): String {
        val bitrate = if (autoBitrate) "自动 ${effectiveBitrate / 1000} kbps" else "$fixedMbps Mbps"
        return "$connectionTitle · ${presetTitle(model)} · ${width}×${height} · $packetFormatLabel · H.264 $fpsLabel · $bitrate"
    }

    /** Each mode keeps an independent target; changing mode never rewrites the others. */
    fun targetOverride(mode: NiuConnectionMode = connectionMode): String = when (mode) {
        NiuConnectionMode.DASHBOARD_WIFI -> ipOverride
        NiuConnectionMode.PHONE_HOTSPOT -> hotspotIpOverride
        NiuConnectionMode.CONFIGURED_NETWORK -> configuredIpOverride
        NiuConnectionMode.WIFI_DIRECT_P2P -> ""
    }

    fun withTargetOverride(mode: NiuConnectionMode, value: String): NiuSettings = when (mode) {
        NiuConnectionMode.DASHBOARD_WIFI -> copy(ipOverride = value)
        NiuConnectionMode.PHONE_HOTSPOT -> copy(hotspotIpOverride = value)
        NiuConnectionMode.CONFIGURED_NETWORK -> copy(configuredIpOverride = value)
        NiuConnectionMode.WIFI_DIRECT_P2P -> this
    }

    /** True when a save would invalidate the currently bound route. */
    fun connectionRouteChanged(previous: NiuSettings): Boolean =
        connectionMode != previous.connectionMode ||
            ipOverride != previous.ipOverride ||
            hotspotIpOverride != previous.hotspotIpOverride ||
            configuredIpOverride != previous.configuredIpOverride ||
            skipNetworkValidation != previous.skipNetworkValidation ||
            localIpOverride != previous.localIpOverride

    fun detailSummary(model: InstrumentModel, sourceFps: Int): String {
        val format = effectivePacketFormat
        val transport = when (format) {
            NiuPacketFormat.TIMESTAMP -> "时间戳 TCP"
            NiuPacketFormat.TIMESTAMP_COUNTDOWN -> "时间戳＋倒计数 TCP"
            NiuPacketFormat.COUNTDOWN -> "TCP"
        }
        val checksumLabel = when (format) {
            NiuPacketFormat.TIMESTAMP -> "无校验字段"
            NiuPacketFormat.TIMESTAMP_COUNTDOWN -> "CRC16（固定）"
            NiuPacketFormat.COUNTDOWN -> if (effectiveChecksum) "CRC16" else "00 00"
        }
        val startupStrategy = when {
            p2pTransmitActive -> " · 启动策略 ${nxStartupStrategy.title}"
            dashboardCompatibility -> " · 兼容 Wi-Fi"
            dashboardHotspotCompatActive -> " · 仪表直连"
            else -> ""
        }
        return "${shortSummary(model)} · 源 $sourceFps FPS · $transport 11119 · $checksumLabel$startupStrategy · 4096 字节分片"
    }

    val packetFormatLabel: String
        get() = when (effectivePacketFormat) {
            NiuPacketFormat.TIMESTAMP -> "时间戳＋字节偏移"
            NiuPacketFormat.TIMESTAMP_COUNTDOWN -> "时间戳＋倒计数"
            NiuPacketFormat.COUNTDOWN -> "倒计数（标准）"
        }

    fun sizeProblem(): String? = NiuResolutionRules.validationMessage(width, height)

    /** Validates user-edited values. Storage-safe fallbacks are applied by [sanitizedFor]. */
    fun validationMessage(model: InstrumentModel): String? {
        sizeProblem()?.let { return it }
        if (fps !in niuFrameRateOptions) return "帧率不在可选范围内。"
        if (!autoBitrate && fixedMbps !in niuFixedBitrateMbps) return "固定码率需在 1–6 Mbps 之间。"
        if (gopSeconds !in niuGopSeconds) return "关键帧间隔需为 1、2、3 或 5 秒。"
        if (spsLevel !in niuSpsLevels) return "H.264 等级不在可选范围内。"
        if (fragmentDelayMs !in niuFragmentDelays) return "逐片发送间隔不在可选范围内。"
        if (autoRefreshMs !in niuAutoRefreshOptions) return "自动刷新间隔不在可选范围内。"
        if (staticFlashSeconds !in niuStaticFlashIntervals) return "静止刷新间隔不在可选范围内。"
        if (activeDelayTenths !in niuActiveDelayTenthsRange) return "主动延迟需在 0.1–2.0 秒之间。"
        if (heartbeatIntervalSeconds !in niuHeartbeatIntervals) return "心跳发送间隔不在可选范围内。"
        if (heartbeatTimeoutSeconds !in niuHeartbeatTimeouts) return "心跳超时检测不在可选范围内。"
        if (ipOverride.isNotBlank() && NiuIpv4.parse(ipOverride) == null) return "仪表 IP 地址格式无效。"
        if (skipNetworkValidation && localIpOverride.isNotBlank() &&
            NiuIpv4.parse(localIpOverride) == null
        ) return "本机 IP 地址格式无效。"
        if (hotspotIpOverride.isNotBlank() && NiuIpv4.parse(hotspotIpOverride) == null) {
            return "手机热点中的仪表 IP 地址格式无效。"
        }
        if (configuredIpOverride.isNotBlank() && NiuIpv4.parse(configuredIpOverride) == null) {
            return "已配置网络中的仪表 IP 地址格式无效。"
        }
        aspectCompensation.validationMessage()?.let { return it }
        return null
    }

    /**
     * Applies safe fallbacks so a stale/corrupt preference can never break a session.
     * [preserveAdvanced] is used only by local custom-preset storage so cross-platform shareable
     * values stay round-trippable; runtime effective getters still gate them by model/connection.
     */
    fun sanitizedFor(model: InstrumentModel, preserveAdvanced: Boolean = false): NiuSettings {
        val (modelWidth, modelHeight) = niuModelDefaultVideoSize(model)
        var next = this

        next = when (next.preset) {
            NiuPresetKind.STANDARD -> next.copy(width = modelWidth, height = modelHeight)
            NiuPresetKind.CUSTOM -> {
                if (NiuResolutionRules.valid(next.width, next.height)) next
                else next.copy(preset = NiuPresetKind.STANDARD, width = modelWidth, height = modelHeight)
            }
        }

        val aspect = next.aspectCompensation
        val aspectDefaults = NiuAspectCompensation.defaultFor(model, next.width, next.height)
        val hotspotModel = niuDashboardHotspotCompatModel(model)
        val advancedAllowed = model.usesNiu || preserveAdvanced
        return next.copy(
            fps = next.fps.takeIf { it in niuFrameRateOptions } ?: 60,
            fixedMbps = next.fixedMbps.takeIf { it in niuFixedBitrateMbps } ?: 6,
            gopSeconds = next.gopSeconds.takeIf { it in niuGopSeconds } ?: 1,
            spsLevel = next.spsLevel.takeIf { it in niuSpsLevels } ?: 0,
            fragmentDelayMs = next.fragmentDelayMs.takeIf { it in niuFragmentDelays } ?: 1,
            autoRefreshMs = next.autoRefreshMs.takeIf { it in niuAutoRefreshOptions } ?: 3000,
            heartbeatIntervalSeconds = next.heartbeatIntervalSeconds
                .takeIf { it in niuHeartbeatIntervals } ?: 2,
            heartbeatTimeoutSeconds = next.heartbeatTimeoutSeconds
                .takeIf { it in niuHeartbeatTimeouts } ?: 0,
            ipOverride = next.ipOverride.trim().let {
                if (it.isEmpty() || NiuIpv4.parse(it) != null) it else ""
            },
            localIpOverride = next.localIpOverride.trim().let {
                if (it.isEmpty() || NiuIpv4.parse(it) != null) it else ""
            },
            hotspotIpOverride = next.hotspotIpOverride.trim().let {
                if (it.isEmpty() || NiuIpv4.parse(it) != null) it else ""
            },
            configuredIpOverride = next.configuredIpOverride.trim().let {
                if (it.isEmpty() || NiuIpv4.parse(it) != null) it else ""
            },
            aspectCompensation = NiuAspectCompensation(
                enabled = aspect.enabled,
                horizontalPercent = aspect.horizontalPercent.takeIf {
                    it in NIU_ASPECT_MIN_PERCENT..NIU_ASPECT_MAX_PERCENT
                } ?: aspectDefaults.horizontalPercent,
                verticalPercent = aspect.verticalPercent.takeIf {
                    it in NIU_ASPECT_MIN_PERCENT..NIU_ASPECT_MAX_PERCENT
                } ?: aspectDefaults.verticalPercent,
            ),
            nxStartupStrategy = if (model == InstrumentModel.NIU_OS_FIVE) {
                next.nxStartupStrategy
            } else {
                NiuNxStartupStrategy.COMPATIBLE
            },
            dashboardHotspotCompatEnabled = (hotspotModel || preserveAdvanced) && next.dashboardHotspotCompatEnabled,
            adaptiveFragmentPacing = advancedAllowed && next.adaptiveFragmentPacing,
            autoReconnectOnStall = advancedAllowed && next.autoReconnectOnStall,
            staticFlashSeconds = if (advancedAllowed && next.staticFlashSeconds in niuStaticFlashIntervals) {
                next.staticFlashSeconds
            } else 0,
            staticFlashStyle = if (advancedAllowed) next.staticFlashStyle else NiuStaticFlashStyle.BREATHE,
            staticGlowEnabled = advancedAllowed && next.staticGlowEnabled,
            encodingStrategyEnabled = advancedAllowed && next.encodingStrategyEnabled,
            activeDelayEnabled = advancedAllowed && next.activeDelayEnabled,
            activeDelayTenths = if (advancedAllowed && next.activeDelayTenths in niuActiveDelayTenthsRange) {
                next.activeDelayTenths
            } else NIU_DEFAULT_ACTIVE_DELAY_TENTHS,
            nxPro2026 = model == InstrumentModel.NIU_OS_FIVE,
            nxPro2025 = model == InstrumentModel.NIU_NX_PRO_2025,
            fxPro2025 = model == InstrumentModel.NIU_FX_PRO_2025,
            nxHyper = model == InstrumentModel.NIU_NX_HYPER,
            u3Pro2026 = model == InstrumentModel.NIU_U3_2026,
            phoneHotspotCapture = niuPhoneHotspotCaptureModel(model),
            keyframeMergeEnabled = model == InstrumentModel.NIU_FX_PRO_2025 && next.keyframeMergeEnabled,
            wheelCompatibilityEnabled = model == InstrumentModel.NIU_NXT_HYPER &&
                next.wheelCompatibilityEnabled,
        )
    }

    /** Effective merge switch: only FX Pro 2025 may ever enable the experimental strategy. */
    val effectiveKeyframeMerge: Boolean
        get() = !dashboardCompatibility && fxPro2025 && (connectionMode == NiuConnectionMode.PHONE_HOTSPOT || keyframeMergeEnabled)

    fun toStreamProfile(model: InstrumentModel): StreamProfile {
        // NX 风速 Pro 2026 over Wi-Fi Direct uses fixed framing; other models and routes keep
        // their saved choice, including the U3 defaults.
        val format = effectivePacketFormat
        val transport = when (format) {
            NiuPacketFormat.TIMESTAMP -> StreamProfile.Transport.NIU_NX2025_TCP
            NiuPacketFormat.TIMESTAMP_COUNTDOWN -> StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP
            NiuPacketFormat.COUNTDOWN -> StreamProfile.Transport.NIU_TCP
        }
        return StreamProfile(
            width, height, effectiveFps(), effectiveBitrate, 0,
            StreamProfile.Scale.FIT, StreamProfile.Codec.H264, 80, transport,
        )
    }

    /** Positional record construction: core owns the NiuStreamOptions Java record. */
    fun toStreamOptions(resolvedSourceFps: Int = resolvedSourceFps()): NiuStreamOptions {
        val capturePhoneHotspot = phoneHotspotCapture && connectionMode == NiuConnectionMode.PHONE_HOTSPOT
        return NiuStreamOptions(
            effectiveChecksum,
            fragmentedWrite,
            fragmentDelayMs,
            autoRefreshMs,
            refreshAfterMotion,
            gopSeconds,
            effectiveSpsLevel,
            effectiveStrictNavigation,
            effectiveHeartbeatEnabled,
            effectiveHeartbeatIntervalSeconds,
            effectiveHeartbeatTimeoutSeconds,
            effectiveReplyLogging,
            dynamicFps,
            resolvedSourceFps,
            dashboardCompatibility || nxPro2025 || fxPro2025 || capturePhoneHotspot,
            (!dashboardCompatibility && (nxPro2025 || fxPro2025)) || capturePhoneHotspot,
            effectiveIdleHeartbeatEnabled,
            effectiveKeyframeMerge,
            nxCompatibleStartupActive,
            dashboardHotspotCompatActive,
            effectiveAdaptiveFragmentPacing,
            effectiveAutoReconnectOnStall,
            effectiveActiveDelayMillis,
            effectiveStaticFlashSeconds,
            if (frames.sticker) 0 else effectiveStaticFlashStyle.ordinal,
            !frames.sticker && effectiveStaticGlow,
            effectiveEncodingStrategy,
            connectionMode == NiuConnectionMode.PHONE_HOTSPOT,
            phoneHotspotLowBitrateActive,
            wifiDirect,
            frames,
            dashboardCompatibility,
            capturePhoneHotspot,
            capturePhoneHotspot && nxHyper,
        )
    }

    companion object {
        fun defaultFor(model: InstrumentModel): NiuSettings {
            requireNotNull(model.profile) { "小牛设置需要仪表预设" }
            val (width, height) = niuModelDefaultVideoSize(model)
            val hotspotCompat = niuDashboardHotspotCompatModel(model)
            if (niuPhoneHotspotCaptureModel(model)) {
                // Android NXT Hyper / NX Hyper official App phone-hotspot capture:
                // 800×336 High@2.2, ~7 fps, ~0.6 Mbps, GOP ~30 frames, timestamp+countdown CRC16,
                // NXT Hyper sends two 05/07 starts; NX Hyper adds the 05/09 handshake. SPS/PPS once, no periodic heartbeat.
                return NiuSettings(
                    width = width,
                    height = height,
                    preset = NiuPresetKind.STANDARD,
                    fps = 10,
                    autoBitrate = false,
                    fixedMbps = 1,
                    quality = NiuQuality.EXTREME,
                    gopSeconds = 3,
                    fragmentedWrite = true,
                    fragmentDelayMs = 1,
                    autoRefreshMs = 3000,
                    refreshAfterMotion = false,
                    checksum = true,
                    spsLevel = 0,
                    packetFormat = NiuPacketFormat.TIMESTAMP_COUNTDOWN,
                    connectionMode = NiuConnectionMode.PHONE_HOTSPOT,
                    dashboardApRequested = false,
                    strictNavigation = true,
                    heartbeatEnabled = false,
                    heartbeatIntervalSeconds = 3,
                    heartbeatTimeoutSeconds = 0,
                    idleHeartbeatEnabled = false,
                    keyframeMergeEnabled = false,
                    replyLogging = false,
                    sourceFrameRate = NiuSourceFrameRate.FPS30,
                    aspectCompensation = NiuAspectCompensation.NONE,
                    nxStartupStrategy = NiuNxStartupStrategy.COMPATIBLE,
                    dashboardHotspotCompatEnabled = false,
                    adaptiveFragmentPacing = false,
                    autoReconnectOnStall = false,
                    wheelCompatibilityEnabled = model == InstrumentModel.NIU_NXT_HYPER,
                    nxPro2026 = false,
                    nxPro2025 = false,
                    fxPro2025 = false,
                    nxHyper = model == InstrumentModel.NIU_NX_HYPER,
                    u3Pro2026 = false,
                    phoneHotspotCapture = true,
                )
            }
            if (hotspotCompat) {
                // NX Hyper / U3 Pro 1.5.44 dashboard-hotspot defaults: 60 FPS / 6 Mbps /
                // source 60 / GOP 2 s / 1 ms minimum adaptive pacing / zero-checksum
                // standard countdown / active heartbeat off / link watchdogs.
                return NiuSettings(
                    width = width,
                    height = height,
                    preset = NiuPresetKind.STANDARD,
                    fps = 60,
                    autoBitrate = false,
                    fixedMbps = 6,
                    quality = NiuQuality.EXTREME,
                    gopSeconds = 2,
                    fragmentedWrite = true,
                    fragmentDelayMs = 1,
                    autoRefreshMs = 3000,
                    checksum = false,
                    spsLevel = 0,
                    packetFormat = NiuPacketFormat.COUNTDOWN,
                    connectionMode = NiuConnectionMode.DASHBOARD_WIFI,
                    strictNavigation = false,
                    heartbeatEnabled = false,
                    heartbeatIntervalSeconds = 2,
                    heartbeatTimeoutSeconds = 0,
                    idleHeartbeatEnabled = false,
                    keyframeMergeEnabled = false,
                    replyLogging = false,
                    sourceFrameRate = NiuSourceFrameRate.FPS60,
                    aspectCompensation = NiuAspectCompensation.defaultFor(model),
                    nxStartupStrategy = NiuNxStartupStrategy.COMPATIBLE,
                    dashboardHotspotCompatEnabled = true,
                    adaptiveFragmentPacing = true,
                    autoReconnectOnStall = true,
                    nxPro2026 = false,
                    nxPro2025 = false,
                    fxPro2025 = false,
                    nxHyper = model == InstrumentModel.NIU_NX_HYPER,
                    u3Pro2026 = model == InstrumentModel.NIU_U3_2026,
                )
            }
            val u3Reference = model in niuNewSessionModels
            val nxProReference = model == InstrumentModel.NIU_OS_FIVE
            val nx25 = model == InstrumentModel.NIU_NX_PRO_2025
            val fx25 = model == InstrumentModel.NIU_FX_PRO_2025
            val shared2025 = nx25 || fx25
            val strict = u3Reference || nxProReference || shared2025
            return NiuSettings(
                width = width,
                height = height,
                preset = NiuPresetKind.STANDARD,
                fps = 60,
                autoBitrate = false,
                fixedMbps = 6,
                quality = NiuQuality.EXTREME,
                gopSeconds = 1,
                fragmentedWrite = true,
                fragmentDelayMs = 1,
                autoRefreshMs = 3000,
                checksum = true,
                spsLevel = 0,
                packetFormat = if (strict) {
                    NiuPacketFormat.TIMESTAMP_COUNTDOWN
                } else {
                    NiuPacketFormat.COUNTDOWN
                },
                connectionMode = when {
                    nxProReference -> NiuConnectionMode.WIFI_DIRECT_P2P
                    niuPhoneHotspotCompatibilityModel(model) -> NiuConnectionMode.PHONE_HOTSPOT
                    else -> NiuConnectionMode.DASHBOARD_WIFI
                },
                strictNavigation = strict,
                heartbeatEnabled = !nxProReference && !shared2025 && !u3Reference,
                heartbeatIntervalSeconds = if (shared2025 || u3Reference) 3 else 2,
                heartbeatTimeoutSeconds = if (shared2025) 15 else if (u3Reference) 10 else 0,
            replyLogging = false,
                sourceFrameRate = NiuSourceFrameRate.FPS60,
                aspectCompensation = NiuAspectCompensation.defaultFor(model),
                nxStartupStrategy = NiuNxStartupStrategy.COMPATIBLE,
                wheelCompatibilityEnabled = model == InstrumentModel.NIU_NXT_HYPER,
                nxPro2026 = nxProReference,
                nxPro2025 = nx25,
                fxPro2025 = fx25,
                nxHyper = false,
                u3Pro2026 = false,
            )
        }

        /** Video only. Never switch the vehicle, Wi-Fi mode or saved addresses. */
        fun niuFxProVideo(current: NiuSettings): NiuSettings = current.copy(
            preset = NiuPresetKind.CUSTOM, width = 800, height = 336,
            fps = 15, sourceFrameRate = NiuSourceFrameRate.FPS30,
            autoBitrate = false, fixedMbps = 1, gopSeconds = 2, spsLevel = 22,
            packetFormat = NiuPacketFormat.TIMESTAMP_COUNTDOWN, checksum = true,
            fragmentedWrite = true, fragmentDelayMs = 0,
            phoneHotspotLowBitrateAdaptive = false, encodingStrategyEnabled = false,
            adaptiveFragmentPacing = false, keyframeMergeEnabled = false,
        )

        fun standardFor(model: InstrumentModel, current: NiuSettings): NiuSettings =
            defaultFor(model).copy(
                ipOverride = current.ipOverride,
                connectionMode = current.connectionMode,
                skipNetworkValidation = current.skipNetworkValidation,
                localIpOverride = current.localIpOverride,
                dashboardApRequested = current.dashboardCompatibility,
                hotspotIpOverride = current.hotspotIpOverride,
                configuredIpOverride = current.configuredIpOverride,
                wheelZoomEnabled = current.wheelZoomEnabled,
                wheelInvert = current.wheelInvert,
                wheelCompatibilityEnabled = model == InstrumentModel.NIU_NXT_HYPER &&
                    current.wheelCompatibilityEnabled,
            )

        fun standardSizeFor(model: InstrumentModel, width: Int, height: Int, current: NiuSettings): NiuSettings {
            val sized = customFor(model, width, height, current)
            if (!niuUsesOfficialVideoDefaults(model) || (width to height) !in niuStandardSizes) return sized
            return sized.copy(
                fps = if (current.dynamicFps) NIU_DYNAMIC_FPS else 60,
                autoBitrate = false,
                fixedMbps = 6,
                packetFormat = NiuPacketFormat.COUNTDOWN,
            )
        }

        fun customFor(model: InstrumentModel, width: Int, height: Int, current: NiuSettings): NiuSettings =
            current.copy(
                width = width,
                height = height,
                preset = NiuPresetKind.CUSTOM,
            ).sanitizedFor(model)
    }
}

internal object NiuSettingsCodec {
    private const val VERSION = 2

    fun encodeInterop(d: NiuDashboardInterop) = JSONObject().apply {
        put("strict", d.strict)
        put("heartbeat", d.heartbeat)
        put("interval", d.interval)
        put("timeout", d.timeout)
        put("idle", d.idle)
        put("logging", d.logging)
        put("compatibility", d.compatibility)
        put("crc16", d.crc16)
    }

    fun decodeInterop(d: JSONObject?): NiuDashboardInterop {
        if (d == null) return NiuDashboardInterop()
        return NiuDashboardInterop(
            strict = d.optBoolean("strict", false),
            heartbeat = d.optBoolean("heartbeat", false),
            interval = d.optInt("interval", 3).takeIf { it in niuHeartbeatIntervals } ?: 3,
            timeout = d.optInt("timeout", 0).takeIf { it in niuHeartbeatTimeouts } ?: 0,
            idle = d.optBoolean("idle", false),
            logging = d.optBoolean("logging", false),
            crc16 = d.optBoolean("crc16", false),
            compatibility = d.optBoolean("compatibility", false),
        )
    }

    fun encode(settings: NiuSettings): String = JSONObject().apply {
        put("v", VERSION)
        put("preset", settings.preset.name)
        put("w", settings.width)
        put("h", settings.height)
        put("fps", settings.fps)
        put("auto", settings.autoBitrate)
        put("mbps", settings.fixedMbps)
        put("quality", settings.quality.name)
        put("gop", settings.gopSeconds)
        put("frag", settings.fragmentedWrite)
        put("delay", settings.fragmentDelayMs)
        put("refresh", settings.autoRefreshMs)
        put("motion", settings.refreshAfterMotion)
        put("checksum", settings.checksum)
        put("level", settings.spsLevel)
        put("format", settings.packetFormat.name)
        put("ip", settings.ipOverride)
        put("mode", settings.connectionMode.name)
        put("skipValidation", settings.skipNetworkValidation)
        put("localIp", settings.localIpOverride)
        if (settings.dashboardCompatibility) put("dashboardAp", true)
        put("hotspotIp", settings.hotspotIpOverride)
        put("configuredIp", settings.configuredIpOverride)
        put("phoneLowBitrate", settings.phoneHotspotLowBitrateAdaptive)
        put("wheel", settings.wheelZoomEnabled)
        put("wheelInvert", settings.wheelInvert)
        put("wheelCompatibility", settings.wheelCompatibilityEnabled)
        put("dashboardInterop", encodeInterop(settings.dashboardInterop))
        put("strict", settings.strictNavigation)
        put("fxDashboardStrict", settings.fxDashboardStrict)
        put("phoneDefaultsV2", true)
        put("beat", settings.heartbeatEnabled)
        put("beatInt", settings.heartbeatIntervalSeconds)
        put("beatTimeout", settings.heartbeatTimeoutSeconds)
        put("idleBeat", settings.idleHeartbeatEnabled)
        put("keyframeMerge", settings.keyframeMergeEnabled)
        put("replyLog", settings.replyLogging)
        put("source", settings.sourceFrameRate.name)
        put("aspect", settings.aspectCompensation.enabled)
        put("aspectH", settings.aspectCompensation.horizontalPercent)
        put("aspectV", settings.aspectCompensation.verticalPercent)
        put("nxStartup", settings.nxStartupStrategy.name)
        put("hotspotCompat", settings.dashboardHotspotCompatEnabled)
        put("adaptivePacing", settings.adaptiveFragmentPacing)
        put("autoReconnect", settings.autoReconnectOnStall)
        put("frames", settings.frames.json())
        put("staticFlashSeconds", settings.staticFlashSeconds)
        put("staticFlashStyle", settings.staticFlashStyle.name)
        put("staticGlow", settings.staticGlowEnabled)
        put("encodingStrategy", settings.encodingStrategyEnabled)
        put("activeDelay", settings.activeDelayEnabled)
        put("activeDelayTenths", settings.activeDelayTenths)
    }.toString()

    fun decode(
        raw: String?,
        fallback: NiuSettings,
        model: InstrumentModel,
        legacySourceFps: Int? = null,
        preserveAdvanced: Boolean = false,
    ): NiuSettings {
        if (raw.isNullOrBlank()) return fallback.sanitizedFor(model, preserveAdvanced)
        val json = runCatching { JSONObject(raw) }.getOrNull() ?: return fallback.sanitizedFor(model, preserveAdvanced)
        // Migration only: settings written by the removed 2025 experimental preset.
        val storedPreset = json.optString("preset")
        val selectedPreset = when (storedPreset) {
            "NX2025" -> NiuPresetKind.CUSTOM
            else -> enumValue(storedPreset, fallback.preset)
        }
        val (modelWidth, modelHeight) = niuModelDefaultVideoSize(model)
        val storedWidth = json.optInt("w", fallback.width)
        val storedHeight = json.optInt("h", fallback.height)
        // Old stock NXT Hyper / NX Hyper saves (standard countdown, legacy dashboard Wi-Fi or
        // old phone-hotspot defaults) migrate to the captured official phone-hotspot profile.
        if (niuPhoneHotspotCaptureModel(model) && selectedPreset == NiuPresetKind.STANDARD &&
            json.has("mode") && json.optString("mode") in setOf(
                NiuConnectionMode.DASHBOARD_WIFI.name, NiuConnectionMode.PHONE_HOTSPOT.name,
            ) && json.has("format") && json.optString("format") == NiuPacketFormat.COUNTDOWN.name
        ) {
            val fresh = NiuSettings.defaultFor(model)
            return fresh.copy(
                wheelZoomEnabled = json.optBoolean("wheel", fresh.wheelZoomEnabled),
                wheelInvert = json.optBoolean("wheelInvert", fresh.wheelInvert),
                wheelCompatibilityEnabled = json.optBoolean("wheelCompatibility", fresh.wheelCompatibilityEnabled),
                hotspotIpOverride = json.optString("hotspotIp", fresh.hotspotIpOverride),
                phoneHotspotLowBitrateAdaptive = json.optBoolean("phoneLowBitrate", false),
            ).sanitizedFor(model, preserveAdvanced)
        }
        // Exact unmodified old NX Pro 2025 stock defaults migrate to the shared
        // NX/FX 2025 profile; any manual change or custom profile is preserved below.
        if (model == InstrumentModel.NIU_NX_PRO_2025 &&
            selectedPreset == NiuPresetKind.STANDARD &&
            (isUnmodifiedPreviousNxPro2025Default(json) ||
                isUnmodifiedRestoredNxPro2025Default(json))) {
            return NiuSettings.defaultFor(model).sanitizedFor(model)
        }
        // Defaults that moved (NXT Hyper -> 800×260, NX/FX Pro 2025 -> 800×336) keep any
        // previous saved size/frame rate as CUSTOM instead of overwriting the user's choice.
        // U3 Pro keeps 480×192 as its default (generic custom sizes remain available).
        val movedDefault = model == InstrumentModel.NIU_NXT_HYPER ||
            model == InstrumentModel.NIU_NX_PRO_2025 || model == InstrumentModel.NIU_FX_PRO_2025
        val preset = if (movedDefault
            && json.optInt("v", 1) in 1..2
            && selectedPreset == NiuPresetKind.STANDARD
            && json.has("w") && json.has("h")
            && (storedWidth != modelWidth || storedHeight != modelHeight)
        ) {
            NiuPresetKind.CUSTOM
        } else {
            selectedPreset
        }
        val source = if (json.has("source")) {
            enumValue(json.optString("source"), fallback.sourceFrameRate)
        } else if (legacySourceFps != null) {
            // Existing installs keep the global CarLife source as the starting fallback.
            if (legacySourceFps <= 30) NiuSourceFrameRate.FPS30 else NiuSourceFrameRate.FPS60
        } else {
            fallback.sourceFrameRate
        }
        // Only migrate the old built-in phone profile. A saved edit in this version always wins.
        val oldPhoneDefaults = !json.has("phoneDefaultsV2") && preset == NiuPresetKind.STANDARD &&
            niuPhoneHotspotCompatibilityModel(model) &&
            json.optString("mode") == NiuConnectionMode.PHONE_HOTSPOT.name &&
            json.optBoolean("beat", false) && !json.optBoolean("idleBeat", false) &&
            json.optInt("beatInt") == 3 && json.optInt("beatTimeout") == fallback.heartbeatTimeoutSeconds &&
            json.optBoolean("replyLog") == (model !in niuNewSessionModels)
        val candidate = fallback.copy(
            preset = preset,
            width = storedWidth,
            height = storedHeight,
            fps = json.optInt("fps", fallback.fps),
            autoBitrate = json.optBoolean("auto", fallback.autoBitrate),
            fixedMbps = json.optInt("mbps", fallback.fixedMbps),
            quality = enumValue(json.optString("quality"), fallback.quality),
            gopSeconds = json.optInt("gop", fallback.gopSeconds),
            fragmentedWrite = json.optBoolean("frag", fallback.fragmentedWrite),
            fragmentDelayMs = json.optInt("delay", fallback.fragmentDelayMs),
            autoRefreshMs = json.optInt("refresh", fallback.autoRefreshMs),
            refreshAfterMotion = json.optBoolean("motion", fallback.refreshAfterMotion),
            checksum = json.optBoolean("checksum", fallback.checksum),
            spsLevel = json.optInt("level", fallback.spsLevel),
            packetFormat = enumValue(json.optString("format"), fallback.packetFormat),
            ipOverride = json.optString("ip", fallback.ipOverride),
            connectionMode = niuConnectionMode(json.optString("mode"), fallback.connectionMode),
            skipNetworkValidation = if (json.has("skipValidation")) {
                json.optBoolean("skipValidation", fallback.skipNetworkValidation)
            } else fallback.skipNetworkValidation,
            localIpOverride = json.optString("localIp", fallback.localIpOverride),
            dashboardApRequested = if (!json.has("mode")) fallback.dashboardCompatibility else
                json.optString("mode") == NiuConnectionMode.DASHBOARD_WIFI.name && json.optBoolean("dashboardAp", false),
            hotspotIpOverride = json.optString("hotspotIp", fallback.hotspotIpOverride),
            configuredIpOverride = json.optString("configuredIp", fallback.configuredIpOverride),
            phoneHotspotLowBitrateAdaptive = json.optBoolean("phoneLowBitrate", false),
            wheelZoomEnabled = json.optBoolean("wheel", fallback.wheelZoomEnabled),
            wheelInvert = json.optBoolean("wheelInvert", fallback.wheelInvert),
            wheelCompatibilityEnabled = json.optBoolean(
                "wheelCompatibility",
                fallback.wheelCompatibilityEnabled,
            ),
            dashboardInterop = decodeInterop(json.optJSONObject("dashboardInterop")),
            strictNavigation = json.optBoolean("strict", fallback.strictNavigation),
            fxDashboardStrict = json.optBoolean("fxDashboardStrict", false),
            heartbeatEnabled = !oldPhoneDefaults && json.optBoolean("beat", fallback.heartbeatEnabled),
            heartbeatIntervalSeconds = json.optInt("beatInt", fallback.heartbeatIntervalSeconds),
            heartbeatTimeoutSeconds = json.optInt("beatTimeout", fallback.heartbeatTimeoutSeconds),
            // Legacy JSON without idleBeat always stays off; old snapshots never gain heartbeats.
            idleHeartbeatEnabled = json.optBoolean("idleBeat", false),
            // Legacy/other-model JSON never enables the FX Pro 2025 experimental strategy.
            keyframeMergeEnabled = json.optBoolean("keyframeMerge", false),
            replyLogging = !oldPhoneDefaults && json.optBoolean("replyLog", fallback.replyLogging),
            sourceFrameRate = source,
            aspectCompensation = NiuAspectCompensation.NONE,
            // Legacy saves without nxStartup default to the new compatible NX direct startup.
            nxStartupStrategy = enumValue(
                json.optString("nxStartup"),
                NiuNxStartupStrategy.COMPATIBLE,
            ),
            // Legacy JSON never gains the new compatibility chain or advanced options.
            dashboardHotspotCompatEnabled = json.optBoolean("hotspotCompat", false),
            adaptiveFragmentPacing = json.optBoolean("adaptivePacing", false),
            autoReconnectOnStall = json.optBoolean("autoReconnect", false),
            frames = NiuFrameOptions.load(json.optJSONObject("frames")),
            staticFlashSeconds = json.optInt("staticFlashSeconds", 0),
            staticFlashStyle = enumValue(json.optString("staticFlashStyle"), NiuStaticFlashStyle.BREATHE),
            staticGlowEnabled = json.optBoolean("staticGlow", false),
            encodingStrategyEnabled = json.optBoolean("encodingStrategy", false),
            activeDelayEnabled = json.optBoolean("activeDelay", false),
            activeDelayTenths = json.optInt("activeDelayTenths", NIU_DEFAULT_ACTIVE_DELAY_TENTHS),
        )
        val sanitized = candidate.sanitizedFor(model, preserveAdvanced)
        val aspectDefaults = NiuAspectCompensation.defaultFor(model, sanitized.width, sanitized.height)
        val aspectEnabled = if (json.has("aspect")) {
            json.optBoolean("aspect", aspectDefaults.enabled)
        } else aspectDefaults.enabled
        val aspectHorizontal = if (json.has("aspectH")) {
            json.optInt("aspectH", aspectDefaults.horizontalPercent)
                .takeIf { it in NIU_ASPECT_MIN_PERCENT..NIU_ASPECT_MAX_PERCENT }
                ?: aspectDefaults.horizontalPercent
        } else aspectDefaults.horizontalPercent
        val aspectVertical = if (json.has("aspectV")) {
            json.optInt("aspectV", aspectDefaults.verticalPercent)
                .takeIf { it in NIU_ASPECT_MIN_PERCENT..NIU_ASPECT_MAX_PERCENT }
                ?: aspectDefaults.verticalPercent
        } else aspectDefaults.verticalPercent
        return sanitized.copy(
            aspectCompensation = NiuAspectCompensation(
                enabled = aspectEnabled,
                horizontalPercent = aspectHorizontal,
                verticalPercent = aspectVertical,
            ),
        )
    }

    private inline fun <reified T : Enum<T>> enumValue(raw: String, fallback: T): T =
        enumValues<T>().firstOrNull { it.name == raw } ?: fallback

    /** Exact match for the unmodified restored NX Pro 2025 standard only. */
    private fun isUnmodifiedRestoredNxPro2025Default(json: JSONObject): Boolean =
        json.optInt("v", 0) == 2 &&
            json.optInt("w", -1) == 800 && json.optInt("h", -1) == 480 &&
            json.optInt("fps", -1) == 20 &&
            !json.optBoolean("auto", true) &&
            json.optInt("mbps", -1) == 2 &&
            json.optString("quality") == NiuQuality.EXTREME.name &&
            json.optInt("gop", -1) == 1 &&
            json.optBoolean("frag", false) &&
            json.optInt("delay", -1) == 1 &&
            json.optInt("refresh", -1) == 3000 &&
            json.optBoolean("motion", false) &&
            json.optBoolean("checksum", false) &&
            json.optInt("level", -1) == 31 &&
            json.optString("format") == NiuPacketFormat.TIMESTAMP_COUNTDOWN.name &&
            json.optString("ip").isEmpty() &&
            json.optString("mode") == NiuConnectionMode.DASHBOARD_WIFI.name &&
            json.optString("hotspotIp").isEmpty() &&
            json.optString("configuredIp").isEmpty() &&
            !json.optBoolean("wheel", true) &&
            !json.optBoolean("wheelInvert", true) &&
            json.optBoolean("strict", false) &&
            !json.optBoolean("beat", true) &&
            json.optInt("beatInt", -1) == 2 &&
            json.optInt("beatTimeout", -1) == 0 &&
            !json.optBoolean("idleBeat", true) &&
            !json.optBoolean("keyframeMerge", true) &&
            !json.optBoolean("replyLog", true) &&
            json.optString("source") == NiuSourceFrameRate.FPS30.name &&
            !json.optBoolean("aspect", true) &&
            json.optInt("aspectH", 100) == 100 &&
            json.optInt("aspectV", 100) == 100

    /** Exact match for the unmodified 1947459 NX Pro 2025 accidental default only. */
    private fun isUnmodifiedPreviousNxPro2025Default(json: JSONObject): Boolean =
        json.optInt("v", 0) == 2 &&
            json.optInt("w", -1) == 800 && json.optInt("h", -1) == 336 &&
            json.optInt("fps", -1) == 15 &&
            !json.optBoolean("auto", true) &&
            json.optInt("mbps", -1) == 1 &&
            json.optString("quality") == NiuQuality.EXTREME.name &&
            json.optInt("gop", -1) == 1 &&
            json.optBoolean("frag", false) &&
            json.optInt("delay", -1) == 1 &&
            json.optInt("refresh", -1) == 3000 &&
            json.optBoolean("motion", false) &&
            json.optBoolean("checksum", false) &&
            json.optInt("level", -1) == 31 &&
            json.optString("format") == NiuPacketFormat.TIMESTAMP_COUNTDOWN.name &&
            json.optString("ip").isEmpty() &&
            json.optString("mode") == NiuConnectionMode.PHONE_HOTSPOT.name &&
            json.optString("hotspotIp").isEmpty() &&
            json.optString("configuredIp").isEmpty() &&
            !json.optBoolean("wheel", true) &&
            !json.optBoolean("wheelInvert", true) &&
            json.optBoolean("strict", false) &&
            !json.optBoolean("beat", true) &&
            json.optInt("beatInt", -1) == 2 &&
            json.optInt("beatTimeout", -1) == 0 &&
            !json.optBoolean("idleBeat", true) &&
            !json.optBoolean("keyframeMerge", true) &&
            !json.optBoolean("replyLog", true) &&
            json.optString("source") == NiuSourceFrameRate.FPS30.name &&
            !json.optBoolean("aspect", true) &&
            json.optInt("aspectH", 100) == 100 &&
            json.optInt("aspectV", 100) == 100
}

internal fun NiuSettings.withWheelControls(from: NiuSettings) = copy(
    wheelZoomEnabled = from.wheelZoomEnabled,
    wheelInvert = from.wheelInvert,
    wheelCompatibilityEnabled = from.wheelCompatibilityEnabled,
)

internal object NiuSettingsStore {
    private const val PREFIX = "niu_settings_v1_"

    fun key(model: InstrumentModel) = PREFIX + model.name

    fun load(
        preferences: SharedPreferences,
        model: InstrumentModel,
        legacySourceFps: Int? = null,
    ): NiuSettings {
        val fallback = NiuSettings.defaultFor(model)
        return NiuSettingsCodec.decode(preferences.getString(key(model), null), fallback, model, legacySourceFps)
            .withSupportedConnectionMode()
    }

    fun save(preferences: SharedPreferences, model: InstrumentModel, settings: NiuSettings) {
        preferences.edit().putString(key(model), NiuSettingsCodec.encode(settings.sanitizedFor(model))).apply()
    }

    /** Seeds migrated defaults only when the user has no saved NIU settings for the model. */
    fun seedIfAbsent(preferences: SharedPreferences, model: InstrumentModel, settings: NiuSettings): Boolean {
        if (preferences.contains(key(model))) return false
        save(preferences, model, settings)
        return true
    }
}

/** Migration only: initial 15 FPS / 1 Mbps / timestamp values, never applied over new choices. */
internal fun niuMigrationSettings(model: InstrumentModel): NiuSettings =
    NiuSettings.defaultFor(model).copy(
        width = 800,
        height = 480,
        preset = NiuPresetKind.STANDARD,
        fps = 15,
        autoBitrate = false,
        fixedMbps = 1,
        gopSeconds = 1,
        packetFormat = NiuPacketFormat.TIMESTAMP,
        checksum = true,
    )

/** Strict IPv4 literal parsing. Never performs DNS resolution. */
internal data class NiuIpv4(val value: Int) {
    override fun toString(): String = listOf(24, 16, 8, 0)
        .joinToString(".") { shift -> ((value ushr shift) and 0xff).toString() }

    fun toInet4Address(): Inet4Address = InetAddress.getByAddress(
        byteArrayOf(
            ((value ushr 24) and 0xff).toByte(),
            ((value ushr 16) and 0xff).toByte(),
            ((value ushr 8) and 0xff).toByte(),
            (value and 0xff).toByte(),
        ),
    ) as Inet4Address

    companion object {
        fun parse(text: String): NiuIpv4? {
            val parts = text.trim().split('.')
            if (parts.size != 4) return null
            var value = 0
            for (part in parts) {
                if (part.isEmpty() || part.length > 3 || part.any { it !in '0'..'9' }) return null
                val octet = part.toIntOrNull() ?: return null
                if (octet !in 0..255) return null
                value = (value shl 8) or octet
            }
            return NiuIpv4(value)
        }

        fun of(address: Inet4Address): NiuIpv4 {
            val bytes = address.address
            return NiuIpv4(
                ((bytes[0].toInt() and 0xff) shl 24) or
                    ((bytes[1].toInt() and 0xff) shl 16) or
                    ((bytes[2].toInt() and 0xff) shl 8) or
                    (bytes[3].toInt() and 0xff),
            )
        }
    }
}

private fun niuMask(prefixLength: Int): Int = when {
    prefixLength <= 0 -> 0
    prefixLength >= 32 -> -1
    else -> -1 shl (32 - prefixLength)
}

private fun isLoopback(value: Int) = (value ushr 24) == 127
private fun isLinkLocal(value: Int) = (value ushr 16) == 0xa9fe // 169.254.0.0/16
private fun isMulticast(value: Int) = value ushr 28 == 0xe // 224.0.0.0/4

/**
 * Validates a local Wi-Fi unicast address and an instrument target.
 * Returns null when the target is usable, otherwise a Chinese user-facing reason.
 */
internal fun niuAddressProblem(local: NiuIpv4, remote: NiuIpv4, prefixLength: Int = 24): String? {
    val prefix = prefixLength.takeIf { it in 1..32 } ?: 24
    if (local.value == 0 || isLoopback(local.value) || isLinkLocal(local.value) || isMulticast(local.value)) {
        return "本机 Wi-Fi 地址不是可用的 IPv4 单播地址。"
    }
    if (remote.value == 0) return "仪表 IP 不能为 0.0.0.0。"
    if (isLoopback(remote.value)) return "仪表 IP 不能是本机回环地址。"
    if (isLinkLocal(remote.value)) return "仪表 IP 不能是链路本地地址。"
    if (isMulticast(remote.value)) return "仪表 IP 不能是组播地址。"
    if (remote.value == -1) return "仪表 IP 不能是广播地址。"
    if (remote.value == local.value) return "仪表 IP 不能与本机地址相同。"
    val mask = niuMask(prefix)
    val broadcast = local.value or mask.inv()
    if (remote.value == broadcast) return "仪表 IP 不能是网段广播地址。"
    if ((local.value and mask) != (remote.value and mask)) {
        return "仪表 IP ${remote} 与本机 ${local} 不在同一网段（/$prefix）。"
    }
    return null
}

/**
 * Remote target order for dashboard Wi-Fi: manual IP, this setup's confirmed target,
 * current Wi-Fi IPv4 default gateway, then 192.168.1.1. Callers still verify each
 * candidate against the local subnet and fall through when the gateway is unusable.
 */
internal fun niuDashboardWifiRemoteCandidates(
    configured: NiuIpv4?,
    setupTarget: NiuIpv4?,
    gateway: NiuIpv4?,
    fallback: NiuIpv4,
): List<NiuIpv4> = when {
    configured != null -> listOf(configured)
    setupTarget != null -> listOf(setupTarget)
    gateway != null && gateway.value != 0 && gateway != fallback -> listOf(gateway, fallback)
    else -> listOf(fallback)
}

/** One local IPv4 interface candidate; the name is used only for diagnostics and binding. */
internal data class NiuSubnetInterface(
    val name: String,
    val local: NiuIpv4,
    val prefixLength: Int,
)

internal sealed interface NiuSubnetChoice {
    data class Selected(val candidate: NiuSubnetInterface) : NiuSubnetChoice
    data object NoMatch : NiuSubnetChoice
    data object Ambiguous : NiuSubnetChoice
}

/**
 * Picks the single local interface whose actual prefix contains [target]. It never returns
 * the first LAN peer: zero or multiple matching interfaces fail closed and the caller must
 * show an actionable message instead of guessing.
 */
internal fun niuChooseSubnetInterface(
    interfaces: List<NiuSubnetInterface>,
    target: NiuIpv4,
): NiuSubnetChoice {
    val matches = interfaces.filter {
        niuAddressProblem(it.local, target, it.prefixLength) == null
    }
    return when (matches.size) {
        0 -> NiuSubnetChoice.NoMatch
        1 -> NiuSubnetChoice.Selected(matches.single())
        else -> NiuSubnetChoice.Ambiguous
    }
}

// Keep legacy network data for backups, but do not activate a retired route.
internal fun NiuSettings.withSupportedConnectionMode(): NiuSettings =
    if (connectionMode == NiuConnectionMode.CONFIGURED_NETWORK)
        copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI)
    else this
