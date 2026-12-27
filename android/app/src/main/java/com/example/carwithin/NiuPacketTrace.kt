package com.example.carwithin

import java.text.SimpleDateFormat
import java.util.ArrayDeque
import java.util.Date
import java.util.Locale

/**
 * Bounded in-memory raw Bluetooth/network trace used only by the explicit full-log export.
 * Packets are kept as raw bytes and converted to HEX only when the user exports.
 */
internal object NiuPacketTrace {
    private const val MAX_BYTES = 4 * 1024 * 1024
    private const val MAX_ENTRIES = 32_768

    private class Entry(
        val at: Long,
        val transport: String,
        val tx: Boolean,
        val bytes: ByteArray,
    )

    private val entries = ArrayDeque<Entry>()
    private var retainedBytes = 0
    private var dropped = 0
    private val time = SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.ROOT)
    private val exportTime = SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.ROOT)

    @Synchronized
    fun record(transport: String, tx: Boolean, data: ByteArray, offset: Int = 0, length: Int = data.size) {
        if (length <= 0 || offset < 0 || offset + length > data.size) return
        val copy = data.copyOfRange(offset, offset + length)
        entries.addLast(Entry(System.currentTimeMillis(), transport, tx, copy))
        retainedBytes += copy.size
        while (entries.size > MAX_ENTRIES || retainedBytes > MAX_BYTES) {
            val removed = entries.removeFirst()
            retainedBytes -= removed.bytes.size
            dropped++
        }
    }

    @JvmStatic
    fun bleTx(data: ByteArray) = record("蓝牙", true, data)

    @JvmStatic
    fun bleRx(data: ByteArray) = record("蓝牙", false, data)

    @JvmStatic
    @JvmOverloads
    fun netTx(data: ByteArray, offset: Int = 0, length: Int = data.size) = record("网络", true, data, offset, length)

    @JvmStatic
    @JvmOverloads
    fun netRx(data: ByteArray, offset: Int = 0, length: Int = data.size) = record("网络", false, data, offset, length)

    @Synchronized
    fun export(now: Long = System.currentTimeMillis()): String = buildString {
        appendLine("===== 完整蓝牙与网络收发日志 =====")
        niuDiagnosticDeviceLines().forEach { appendLine(it) }
        appendLine("导出时间：${exportTime.format(Date(now))}")
        appendLine(
            "说明：按记录顺序保存原始收发字节（HEX）。最多保留最近 ${MAX_BYTES / 1024 / 1024} MB 或 " +
                "$MAX_ENTRIES 条，超出后丢弃最早记录；本次丢弃 $dropped 条。",
        )
        appendLine("注意：原始收发数据可能包含账号、密码、令牌、热点名称、设备地址等敏感信息，请仅在私密环境查看和分享。")
        if (entries.isEmpty()) {
            appendLine("（暂无蓝牙或网络收发记录）")
            return@buildString
        }
        appendLine("----")
        for (entry in entries) {
            append(time.format(Date(entry.at)))
            append("  ")
            append(entry.transport)
            append(' ')
            append(if (entry.tx) "TX" else "RX")
            append("  ")
            append(entry.bytes.size)
            append("B  ")
            append(hex(entry.bytes))
            append('\n')
        }
    }

    @Synchronized
    fun clear() {
        entries.clear()
        retainedBytes = 0
        dropped = 0
    }

    private fun hex(bytes: ByteArray): String {
        val out = CharArray(bytes.size * 3)
        val digits = "0123456789ABCDEF"
        var pos = 0
        for ((index, byte) in bytes.withIndex()) {
            val value = byte.toInt() and 0xFF
            out[pos++] = digits[value ushr 4]
            out[pos++] = digits[value and 0x0F]
            if (index != bytes.lastIndex) out[pos++] = ' '
        }
        return String(out)
    }
}
