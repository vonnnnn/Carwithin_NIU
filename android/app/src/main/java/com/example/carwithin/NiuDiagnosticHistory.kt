package com.example.carwithin

import java.io.File
import java.io.OutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore

/** Only the archive writer accesses these files. Never import legacy unfiltered logs. */
internal class NiuDiagnosticHistory(
    private val dir: File,
    private val basicLimit: Int = 512 * 1024,
    private val debugLimit: Int = 4 * 1024 * 1024,
) {
    private val formatter = SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.ROOT)
    private val daily = Regex("""CarWithin-\d{4}-\d\d-\d\d\.txt""")
    private fun days() = dir.listFiles().orEmpty().filter { daily.matches(it.name) }.sortedBy { it.name }
    private var lastDay = ""

    fun append(at: Long, message: String, debug: Boolean) {
        val stamp = formatter.format(Date(at))
        val bytes = ("$stamp  " + NiuBleDiagnosticLog.sanitize(message) + "\n").toByteArray()
        val limit = if (debug) debugLimit else basicLimit
        if (bytes.size > limit) return
        if (!dir.isDirectory) check(dir.mkdirs())
        val name = if (debug) "CarWithin-" + stamp.take(10) + ".txt" else "current.log"
        val file = File(dir, name)
        if (file.length() + bytes.size > limit) {
            val skip = (file.length() - minOf(limit / 2, limit - bytes.size)).coerceAtLeast(0)
            val tail = file.inputStream().use { input ->
                input.channel.position(skip)
                input.readBytes()
            }
            val start = tail.indexOf(10.toByte())
            file.writeBytes(if (start < 0) byteArrayOf() else tail.copyOfRange(start + 1, tail.size))
        }
        file.appendBytes(bytes)
        if (debug && name != lastDay) {
            days().filter { it != file }.dropLast(3).forEach { check(it.delete()) }
            lastDay = name
        }
    }

    private fun files() = (days() + File(dir, "current.log")).filter { it.isFile }.sortedBy { it.lastModified() }

    fun sizes() = files().asReversed().associate { it.name to it.length() }

    fun preview(name: String): String {
        val file = files().firstOrNull { it.name == name } ?: return "日志文件已清理"
        val offset = (file.length() - 128 * 1024).coerceAtLeast(0)
        return file.inputStream().use { input ->
            input.channel.position(offset)
            val text = input.bufferedReader().readText()
            if (offset == 0L) text else "仅显示文件末尾，完整内容请导出。\n" + text.substringAfter('\n', "")
        }
    }

    fun writeTo(output: OutputStream) {
        files().forEach { file ->
            output.write("\n--- ${file.name} ---\n".toByteArray())
            file.inputStream().use { it.copyTo(output) }
        }
    }

    fun clear() {
        files().forEach { check(it.delete()) }
        lastDay = ""
    }
}

internal object NiuDiagnosticArchive {
    private val writer = Executors.newSingleThreadExecutor()
    private val slots = Semaphore(1024)
    @Volatile private var history: NiuDiagnosticHistory? = null
    @Volatile var debug = false

    @Synchronized fun install(dir: File, enabled: Boolean) {
        debug = enabled
        if (history == null) history = NiuDiagnosticHistory(dir)
    }

    fun record(message: String, at: Long = System.currentTimeMillis()) {
        val store = history ?: return
        if (!slots.tryAcquire()) return
        val detailed = debug
        writer.execute {
            try {
                runCatching { store.append(at, message, detailed) }
                    .onFailure { android.util.Log.w("CarWithin", "无法写入本地诊断记录") }
            } finally { slots.release() }
        }
    }

    // Called on Dispatchers.IO. Queue behind earlier writes, including BLE events.
    fun sizes() = writer.submit<Map<String, Long>> { history?.sizes().orEmpty() }.get()

    fun preview(name: String) = writer.submit<String> { history?.preview(name).orEmpty() }.get()

    fun writeTo(output: OutputStream) {
        writer.submit { history?.writeTo(output) }.get()
    }

    fun clear(legacy: File) {
        writer.submit {
            history?.clear()
            if (legacy.exists()) check(legacy.delete())
        }.get()
    }
}
