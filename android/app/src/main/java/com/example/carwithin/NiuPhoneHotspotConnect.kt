package com.example.carwithin

import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.PortUnreachableException
import java.net.SocketException
import java.net.SocketTimeoutException

/** Shared phone-hotspot first TCP connection wait policy and redacted UI/diagnostic text. */
internal object NiuPhoneHotspotTcpWait {
    const val BUDGET_MS = 90_000L
    const val CONNECT_TIMEOUT_MS = 1_500L

    fun discoveryUntil(now: Long, deadline: Long): Long =
        minOf(now + 3_000_000_000L, deadline - CONNECT_TIMEOUT_MS * 1_000_000L)

    // Whitelist symbolic errno values only. Exception messages may contain network addresses.
    private val errorName = Regex("""\b(?:ECONNREFUSED|ECONNRESET|ETIMEDOUT|ENETUNREACH|EHOSTUNREACH|ENETDOWN|EADDRNOTAVAIL|EAGAIN|EINTR|EACCES|EPERM)\b""")
    fun connectCode(error: Throwable): String {
        var current: Throwable? = error
        repeat(6) {
            val cause = current ?: return@repeat
            errorName.find(cause.message.orEmpty())?.let { return it.value }
            current = cause.cause
        }
        return if (error is SocketTimeoutException) "CONNECT_TIMEOUT" else error.javaClass.simpleName
    }

    fun gapAfterFailure(failedAttempts: Int): Long = when (failedAttempts) {
        0, 1, 2 -> 2_000L
        else -> 5_000L
    }

    fun connectTimeoutMs(remainingMs: Long, attempt: Int = 1): Long =
        remainingMs.coerceIn(1L, if (attempt >= 4) 4_000L else CONNECT_TIMEOUT_MS)

    fun shouldRecheckAddress(failures: Int, remainingMs: Long): Boolean =
        failures >= 2 && (failures - 2) % 3 == 0 && remainingMs >= 3_000L

    /** Only transient network/service-not-ready errors may be retried; auth/config errors are terminal. */
    fun isTransientConnectError(error: Throwable): Boolean {
        var current: Throwable? = error
        while (current != null) {
            when (current) {
                is SocketTimeoutException, is ConnectException, is NoRouteToHostException,
                is PortUnreachableException -> return true
                is SocketException -> {
                    val text = current.message.orEmpty().lowercase()
                    if (text.contains("network is unreachable") || text.contains("network is down") ||
                        text.contains("host is unreachable") || text.contains("connection refused") ||
                        text.contains("connection timed out") || text.contains("enetunreach") ||
                        text.contains("enetdown") || text.contains("ehostunreach") ||
                        text.contains("econnrefused") || text.contains("etimedout") ||
                        text.contains("eaddrnotavail") || text.contains("eagain")) return true
                }
                else -> Unit
            }
            current = current.cause
        }
        return false
    }

    data class Progress(
        val uiTitle: String,
        val uiDetail: String,
        val diagnostic: String,
    )

    fun progress(
        attempt: Int,
        elapsedMs: Long,
        remainingMs: Long,
        retrying: Boolean,
        gapMs: Long = 0,
        address: String? = null,
    ): Progress {
        val elapsedSec = (elapsedMs.coerceAtLeast(0L) / 1000L)
        val remainingSec = (remainingMs.coerceAtLeast(0L) + 999L) / 1000L
        val shownAddress = address?.takeIf { it.isNotBlank() }?.let { " $it" }.orEmpty()
        val retryNote = if (retrying) "连接暂未就绪，${((gapMs + 999L) / 1000L).coerceAtLeast(1L)} 秒后重试" else "正在尝试连接"
        val suggestion = "若持续超时，请确认仪表投屏服务已开启后手动重试"
        val uiTitle = "已获取仪表地址$shownAddress，正在等待仪表投屏服务（TCP 11119）… 第 $attempt 次尝试 · 已用 $elapsedSec 秒 / 剩余 $remainingSec 秒 · $retryNote"
        val uiDetail = "手机热点 TCP 等待 · 第 $attempt 次 · 已用 ${elapsedSec}s / 剩余 ${remainingSec}s · 画面未确认"
        val diagnostic = "小牛手机热点：已获取有效仪表地址（已脱敏） · 等待仪表投屏服务 TCP 11119 · " +
            "第 $attempt 次尝试 · 已用 $elapsedSec 秒 / 剩余 $remainingSec 秒 · $retryNote · $suggestion · 未报告出画"
        return Progress(uiTitle, uiDetail, diagnostic)
    }

    fun timeoutMessage(): String =
        "等待仪表投屏服务超时（90 秒）。自动重试后仍未连上 TCP 11119，请确认仪表已加入本机热点或与手机连接同一个允许设备互访的外部热点，并开启仪表投屏，再点启动重试。"

    fun nonTransientMessage(error: Throwable): String =
        "手机热点启动配置失败，已停止自动重试：${error.message ?: error.javaClass.simpleName}。未放宽凭据或会话检查，未报告已出画。"
}
