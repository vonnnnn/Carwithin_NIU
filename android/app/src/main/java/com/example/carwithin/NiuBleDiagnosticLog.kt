package com.example.carwithin

import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** Independent in-memory histories. Local test traffic must never evict vehicle events. */
internal class NiuBleDiagnosticLog(
    private val capacity: Int = 256,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private class History {
        val lines = ArrayDeque<String>()
        var dropped = 0
    }
    private val live = History()
    private val local = History()
    private val time = SimpleDateFormat("HH:mm:ss.SSS", Locale.ROOT)
    private var rx = 0L
    private var rxBytes = 0L
    private var tx = 0L
    private var txBytes = 0L
    private var failures = 0L
    private var ackGroups = 0L
    private var burstStart = 0L
    private var pendingRx = 0
    private var pendingRxBytes = 0L
    private var pendingTx = 0
    private var pendingTxBytes = 0L

    private fun append(history: History, at: Long, text: String) {
        if (history.lines.size >= capacity.coerceAtLeast(1)) {
            history.lines.removeFirst()
            history.dropped++
        }
        history.lines.addLast(time.format(Date(at)) + "  " + text)
        if (this === processLog && history === live) NiuDiagnosticArchive.record("[蓝牙] $text", at)
    }

    private fun flush() {
        if (pendingRx + pendingTx == 0) return
        append(live, burstStart, buildList {
            if (pendingRx > 0) add("RX 通知 $pendingRx 包 / $pendingRxBytes 字节")
            if (pendingTx > 0) add("TX 导航无响应写入 $pendingTx 次 / $pendingTxBytes 字节")
        }.joinToString(" · "))
        pendingRx = 0
        pendingTx = 0
        pendingRxBytes = 0
        pendingTxBytes = 0
    }

    private fun burst() {
        val now = clock()
        if (now - burstStart !in 0L..999L) flush()
        if (pendingRx + pendingTx == 0) burstStart = now
    }

    @Synchronized fun record(message: String, offline: Boolean = false) {
        if (!offline) flush()
        append(if (offline) local else live, clock(), sanitize(message))
    }

    @Synchronized fun received(bytes: Int) {
        burst()
        rx++
        rxBytes += bytes
        pendingRx++
        pendingRxBytes += bytes
    }

    @Synchronized fun submitted(kind: String, bytes: Int, noResponse: Boolean = false) {
        tx++
        txBytes += bytes
        if (noResponse) {
            burst()
            pendingTx++
            pendingTxBytes += bytes
        } else {
            record("TX $kind · 有响应写入 $bytes 字节")
        }
    }

    @Synchronized fun writeFailed(stage: String) {
        failures++
        record("TX 失败 · $stage")
    }

    @Synchronized fun acknowledged(index: Int, missing: Int, retry: Boolean) {
        if (!retry) ackGroups++
        val type = if (retry) "补发" else "分组"
        record("业务 ACK · $type · 片号 $index · 缺失 $missing 片")
    }

    @Synchronized fun clear() {
        flush()
        for (history in listOf(live, local)) {
            history.lines.clear()
            history.dropped = 0
        }
        rx = 0
        rxBytes = 0
        tx = 0
        txBytes = 0
        failures = 0
        ackGroups = 0
    }

    data class Snapshot(val summary: String, val vehicle: List<String>, val simulation: List<String>) {
        val empty get() = vehicle.isEmpty() && simulation.isEmpty()
        fun export(version: String, now: Long): String = buildString {
            appendLine("CarWithin 蓝牙诊断日志（Android $version）")
            appendLine("Git ${BuildConfig.GIT_COMMIT}")
            niuDiagnosticDeviceLines().forEach { appendLine(it) }
            appendLine("导出时间：${niuDiagnosticTimestamp(now)}")
            appendLine(summary)
            appendLine("TX 统计已提交的写入。写入完成不代表业务确认，业务确认也不代表仪表已显示。")
            appendLine("\n【实车通信】")
            appendLine(vehicle.joinToString("\n").ifEmpty { "暂无记录" })
            appendLine("\n【本地预览与离线模拟 · 未发送至仪表】")
            appendLine(simulation.joinToString("\n").ifEmpty { "暂无记录" })
        }
    }

    @Synchronized fun summary(): String {
        flush()
        return "累计 RX $rx 包 / $rxBytes 字节 · TX $tx 次 / $txBytes 字节 · 写入失败 $failures 次 · 业务 ACK $ackGroups 组\n" +
            "实车 ${live.lines.size} 条（丢弃 ${live.dropped}） · 本地 ${local.lines.size} 条（丢弃 ${local.dropped}）"
    }

    @Synchronized fun snapshot(): Snapshot {
        flush()
        return Snapshot(summary(), live.lines.toList(), local.lines.toList())
    }

    companion object {
        private const val PROCESS_CAPACITY = 16_384
        private val processLog = NiuBleDiagnosticLog(capacity = PROCESS_CAPACITY)

        /** Process-wide history shared by every service and the diagnostic page. */
        fun shared(): NiuBleDiagnosticLog = processLog

        private val hex = Regex("""(?i)(?:[a-f0-9]{2}[ -]?){12,}""")
        private val sensitive = Regex("""(?i)(?:\b(?:ssid|blepassword|bleaes|blesign|passphrase|mac|peer)\b|NIU Link|密码|密钥|令牌|设备名称)\s*[:=： ]\s*.*""")
        fun sanitize(message: String): String {
            val line = message.replace('\n', ' ').replace('\r', ' ')
            return niuDiagnosticRedact(line.replace(sensitive, "[已隐藏]")).replace(hex, "[帧已隐藏]").take(512)
        }
    }
}
