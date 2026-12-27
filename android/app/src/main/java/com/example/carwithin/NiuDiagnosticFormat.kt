package com.example.carwithin

import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

internal const val NiuDiagnosticLogLimit = 200

internal fun niuHomeLinkStatus(frameSent: Boolean, replyReceived: Boolean): String {
    val frame = if (frameSent) "首帧已发送" else "等待首帧"
    val reply = if (replyReceived) " · 仪表有回包" else ""
    return "TCP 已连通 · $frame$reply" + if (frameSent) " · 显示待确认" else ""
}

private const val REDACTED = "[已隐藏]"
private const val IP = "[IP]"
private const val MAC = "[MAC]"
private const val UUID = "[UUID]"

private val diagnosticUuid = Regex(
    "(?i)\\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\b",
)
private val diagnosticMac = Regex(
    "(?i)(?<![0-9a-f])[0-9a-f]{2}(?::[0-9a-f]{2}){5}(?![0-9a-f])",
)
private val diagnosticIpv4 = Regex(
    "(?<!\\d)(?:\\d{1,3}\\.){3}\\d{1,3}(?::\\d{1,5})?(?!\\d)",
)
private val diagnosticIpv6 = Regex(
    "(?i)\\[[0-9a-f:]+](?::\\d{1,5})?|(?:[0-9a-f]{0,4}:){2,}[0-9a-f]{0,4}(?![0-9a-f:])",
)
private val diagnosticSecret = Regex(
    "(?i)\\b(authorization|proxy-authorization|token|password|passwd|secret|api[-_]?key)\\b\\s*[:=]\\s*[^\\r\\n]+",
)
private val diagnosticDeviceId = Regex(
    "(?i)\\b(sn|s/n|serial(?:[_-]?number)?|device[_-]?id|imei|android[_-]?id|vin)\\b\\s*[:=#]?\\s*[A-Z0-9][A-Z0-9:_-]{3,}",
)

/** Redacts common network identifiers and credentials before logs leave the app. */
internal fun niuDiagnosticRedact(text: String): String {
    var out = text.replace(diagnosticSecret) { match -> "${match.groupValues[1]}: $REDACTED" }
    out = out.replace(diagnosticDeviceId) { match -> "${match.groupValues[1]}: $REDACTED" }
    out = out.replace(diagnosticUuid, UUID)
    out = out.replace(diagnosticMac, MAC)
    out = out.replace(diagnosticIpv4) { match ->
        val value = match.value
        val colon = value.lastIndexOf(':')
        val address = if (colon >= 0) value.substring(0, colon) else value
        val port = if (colon >= 0) value.substring(colon) else ""
        val valid = address.split('.').let { parts ->
            parts.size == 4 && parts.all { it.toIntOrNull() in 0..255 }
        }
        if (valid) "$IP$port" else value
    }
    out = out.replace(diagnosticIpv6) { match ->
        val value = match.value
        if (value.startsWith("[")) {
            val close = value.indexOf(']')
            "$IP${value.substring(close + 1)}"
        } else if (value.contains("::") || value.count { it == ':' } >= 4) {
            IP
        } else {
            value
        }
    }
    return out
}

internal fun niuDiagnosticTimestamp(
    epochMillis: Long,
    timeZone: TimeZone = TimeZone.getDefault(),
): String = SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.CHINA).apply {
    this.timeZone = timeZone
}.format(Date(epochMillis))

internal fun niuDiagnosticDeviceLines(): List<String> {
    val manufacturer = runCatching { android.os.Build.MANUFACTURER }.getOrNull()?.trim().orEmpty()
    val model = runCatching { android.os.Build.MODEL }.getOrNull()?.trim().orEmpty()
    val deviceModel = when {
        manufacturer.isEmpty() -> model.ifEmpty { "未知" }
        model.isEmpty() -> manufacturer
        model.startsWith(manufacturer, ignoreCase = true) -> model
        else -> "$manufacturer $model"
    }
    val release = runCatching { android.os.Build.VERSION.RELEASE }.getOrNull()?.trim().orEmpty()
        .ifEmpty { "未知" }
    val sdk = runCatching { android.os.Build.VERSION.SDK_INT }.getOrNull()?.takeIf { it > 0 }
    return listOf(
        "设备型号：$deviceModel",
        "系统：Android",
        "系统版本：Android $release" + (sdk?.let { "（API $it）" } ?: ""),
    )
}

internal fun niuDiagnosticSettingsSummary(
    settings: NiuSettings,
    profile: StreamProfile?,
): String? {
    if (profile == null) return null
    val formatCode = settings.effectivePacketFormat
    val format = when (formatCode) {
        NiuPacketFormat.TIMESTAMP -> "时间戳分片"
        NiuPacketFormat.TIMESTAMP_COUNTDOWN -> "时间戳＋倒计数"
        NiuPacketFormat.COUNTDOWN -> "倒计数"
    }
    val checksum = when (formatCode) {
        NiuPacketFormat.TIMESTAMP -> "无校验字段"
        NiuPacketFormat.TIMESTAMP_COUNTDOWN -> "CRC16"
        NiuPacketFormat.COUNTDOWN -> if (settings.effectiveChecksum) "CRC16" else "00 00"
    }
    val fragment = if (settings.fragmentedWrite) {
        "逐片 ${settings.fragmentDelayMs} ms"
    } else {
        "单次写入"
    }
    val session = when {
        settings.p2pTransmitActive -> "NX 直连 · ${settings.nxStartupStrategy.title}"
        settings.effectiveStrictNavigation -> "严格确认"
        else -> "旧版启动"
    }
    val heartbeat = when {
        settings.wifiDirect -> "主动心跳 2s"
        settings.effectiveHeartbeatEnabled -> "心跳 ${settings.effectiveHeartbeatIntervalSeconds} s"
        else -> "心跳关闭"
    }
    val timeout = when {
        settings.wifiDirect -> "无有效回包>30s 保护"
        settings.connectionMode == NiuConnectionMode.PHONE_HOTSPOT && settings.effectiveHeartbeatTimeoutSeconds > 0 ->
            "06/09 超时 8 s"
        settings.effectiveHeartbeatTimeoutSeconds > 0 -> "超时 ${settings.effectiveHeartbeatTimeoutSeconds} s"
        else -> "超时关闭"
    }
    val idle = when {
        settings.nxCompatibleStartupActive -> " · 兼容启动不等待06/07"
        settings.p2pTransmitActive -> " · 严格启动等待06/07，首帧后主动心跳"
        settings.connectionMode == NiuConnectionMode.PHONE_HOTSPOT && settings.effectiveHeartbeatEnabled ->
            " · 仅写空闲>3s 补发"
        NiuIdleHeartbeatPolicy.idleModeActive(settings.effectiveHeartbeatEnabled, settings.effectiveIdleHeartbeatEnabled) ->
            " · 空闲心跳兼容 写>3s/读>10s（替代周期发送）"
        else -> ""
    }
    val replyLog = if (settings.effectiveReplyLogging) "回包日志开" else "回包日志关"
    val aspect = settings.aspectCompensation
    val aspectLabel = when {
        !aspect.enabled -> "比例补偿关"
        aspect.hasEffect() -> "比例补偿 水平${aspect.horizontalPercent}%/垂直${aspect.verticalPercent}%"
        else -> "比例补偿不改变画面（${aspect.horizontalPercent}%/${aspect.verticalPercent}%）"
    }
    return "${profile.width()}×${profile.height()} · H.264 ${profile.fps()} FPS · " +
        "源 ${settings.resolvedSourceFps()} FPS · " +
        "${profile.bitrate() / 1000} kbps · GOP ${settings.gopSeconds} s · " +
        "SPS ${niuSpsLevelLabel(settings.spsLevel)} · $format · $checksum · $fragment · " +
        "$session · $heartbeat · $timeout$idle · $replyLog · $aspectLabel"
}

/**
 * Builds the exact text used by both clipboard and export. Newest-first UI logs are
 * capped and reversed into chronological order; the private historical log file is
 * never read here.
 */
internal fun niuDiagnosticText(
    logsNewestFirst: List<String>,
    appVersion: String,
    nowMillis: Long,
    settingsSummary: String? = null,
    timeZone: TimeZone = TimeZone.getDefault(),
): String {
    val snapshot = logsNewestFirst.take(NiuDiagnosticLogLimit).asReversed()
    return buildString {
        appendLine("CarWithin 连接日志")
        appendLine("应用版本：$appVersion")
        niuDiagnosticDeviceLines().forEach { appendLine(it) }
        appendLine("导出时间：${niuDiagnosticTimestamp(nowMillis, timeZone)}")
        appendLine("日志条数：${snapshot.size}")
        if (!settingsSummary.isNullOrBlank()) appendLine("小牛发送参数：$settingsSummary")
        appendLine("说明：连接部分包含当前页面最近显示的日志，已遮蔽常见网络标识与凭据。分享前请自行检查。")
        appendLine("----")
        if (snapshot.isEmpty()) {
            appendLine("（暂无日志）")
        } else {
            snapshot.forEach { appendLine(niuDiagnosticRedact(it)) }
        }
    }
}

internal fun niuCompleteDiagnosticText(
    logs: List<String>, version: String, now: Long, settingsSummary: String?, ble: NiuBleDiagnosticLog.Snapshot?,
): String? {
    if (logs.isEmpty() && (ble == null || ble.empty)) return null
    val connection = niuDiagnosticText(logs, version, now, settingsSummary)
    return if (ble == null) connection else connection + "\n===== 蓝牙完整日志 =====\n" + ble.export(version, now)
}
