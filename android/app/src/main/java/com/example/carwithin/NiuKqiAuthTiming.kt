package com.example.carwithin

/**
 * Pure scheduling policy for the NIU BLE two-step authorization handshake.
 * Protocol 20 waits for a confirmed subscription before the first frame and
 * keeps the two handshake writes at least 10 ms apart. All times use the same
 * monotonic clock (elapsedRealtime milliseconds).
 */
internal object NiuKqiAuthTimingPolicy {
    const val SUBSCRIPTION_TO_FIRST_FRAME_MS = 125L
    const val REPLY_TO_SECOND_FRAME_MS = 10L

    fun pacingApplies(measuredProtocolVersion: Int?, accountProtocolVersion: Int): Boolean {
        if (measuredProtocolVersion != null && measuredProtocolVersion in setOf(10, 20, 21)) {
            return measuredProtocolVersion == 20
        }
        return accountProtocolVersion == 20
    }

    fun remainingFirstFrameDelayMs(nowMs: Long, listeningSinceMs: Long?): Long {
        if (listeningSinceMs == null) return SUBSCRIPTION_TO_FIRST_FRAME_MS
        val elapsed = (nowMs - listeningSinceMs).coerceAtLeast(0L)
        return (SUBSCRIPTION_TO_FIRST_FRAME_MS - elapsed).coerceAtLeast(0L)
    }

    fun remainingSecondFrameDelayMs(nowMs: Long, validReplyAtMs: Long?): Long {
        if (validReplyAtMs == null) return 0L
        val elapsed = (nowMs - validReplyAtMs).coerceAtLeast(0L)
        return (REPLY_TO_SECOND_FRAME_MS - elapsed).coerceAtLeast(0L)
    }
}

internal enum class NiuKqiAuthReplyKind { B4, V94, D4, F4, OTHER }

/** Whitelisted handshake reply classification; no payload or identifier is retained. */
internal fun niuKqiAuthReplyKind(bytes: ByteArray): NiuKqiAuthReplyKind {
    if (bytes.size < 2 || bytes[0] != 0x01.toByte()) return NiuKqiAuthReplyKind.OTHER
    return when (bytes[1].toInt() and 0xff) {
        0xb4 -> NiuKqiAuthReplyKind.B4
        0x94 -> NiuKqiAuthReplyKind.V94
        0xd4 -> NiuKqiAuthReplyKind.D4
        0xf4 -> NiuKqiAuthReplyKind.F4
        else -> NiuKqiAuthReplyKind.OTHER
    }
}

internal enum class NiuKqiAuthLogPhase { PREPARING, FIRST_FRAME, REPLY, SECOND_FRAME, FINISHED }
internal enum class NiuKqiAuthLogVersionState { MATCHED, MISMATCHED, UNKNOWN }
internal enum class NiuKqiAuthLogBinding { MATCHED, MISMATCHED, UNBOUND, UNKNOWN }
internal enum class NiuKqiAuthLogOutcome { AUTHORIZED, REJECTED, ABNORMAL, TIMEOUT, DISCONNECTED, LOCAL_FAILURE }

/** Controlled, exportable handshake diagnostic with no free-text or payload fields. */
internal data class NiuKqiAuthDiagnostic(
    val phase: NiuKqiAuthLogPhase,
    val accountProtocolVersion: Int,
    val measuredProtocolVersion: Int?,
    val authProtocolVersion: Int,
    val binding: NiuKqiAuthLogBinding,
    val subscriptionToFirstFrameMs: Long? = null,
    val writeToReplyMs: Long? = null,
    val replyToSecondFrameMs: Long? = null,
    val replyKind: NiuKqiAuthReplyKind? = null,
    val outcome: NiuKqiAuthLogOutcome? = null,
) {
    val versionState: NiuKqiAuthLogVersionState
        get() {
            val measured = measuredProtocolVersion ?: return NiuKqiAuthLogVersionState.UNKNOWN
            return if (accountProtocolVersion == authProtocolVersion && measured == authProtocolVersion) {
                NiuKqiAuthLogVersionState.MATCHED
            } else {
                NiuKqiAuthLogVersionState.MISMATCHED
            }
        }

    fun localizedText(): String {
        val phaseText = NiuLoc.tr(when (phase) {
            NiuKqiAuthLogPhase.PREPARING -> "准备"
            NiuKqiAuthLogPhase.FIRST_FRAME -> "首帧"
            NiuKqiAuthLogPhase.REPLY -> "有效回复"
            NiuKqiAuthLogPhase.SECOND_FRAME -> "次帧"
            NiuKqiAuthLogPhase.FINISHED -> "结束"
        })
        val measuredText = measuredProtocolVersion?.let { "v$it" } ?: NiuLoc.tr("未知")
        val versionText = NiuLoc.tr(when (versionState) {
            NiuKqiAuthLogVersionState.MATCHED -> "匹配"
            NiuKqiAuthLogVersionState.MISMATCHED -> "不一致"
            NiuKqiAuthLogVersionState.UNKNOWN -> "未知"
        })
        val bindingText = NiuLoc.tr(when (binding) {
            NiuKqiAuthLogBinding.MATCHED -> "匹配"
            NiuKqiAuthLogBinding.MISMATCHED -> "不一致"
            NiuKqiAuthLogBinding.UNBOUND -> "未绑定"
            NiuKqiAuthLogBinding.UNKNOWN -> "未知"
        })
        val replyText = when (replyKind) {
            NiuKqiAuthReplyKind.B4 -> "B4"
            NiuKqiAuthReplyKind.V94 -> "94"
            NiuKqiAuthReplyKind.D4 -> "D4"
            NiuKqiAuthReplyKind.F4 -> "F4"
            NiuKqiAuthReplyKind.OTHER -> NiuLoc.tr("其他")
            null -> "—"
        }
        val outcomeText = when (outcome) {
            NiuKqiAuthLogOutcome.AUTHORIZED -> NiuLoc.tr("成功")
            NiuKqiAuthLogOutcome.REJECTED -> NiuLoc.tr("明确拒绝")
            NiuKqiAuthLogOutcome.ABNORMAL -> NiuLoc.tr("异常")
            NiuKqiAuthLogOutcome.TIMEOUT -> NiuLoc.tr("超时")
            NiuKqiAuthLogOutcome.DISCONNECTED -> NiuLoc.tr("断连")
            NiuKqiAuthLogOutcome.LOCAL_FAILURE -> NiuLoc.tr("本地失败")
            null -> "—"
        }
        return NiuLoc.template(
            "车辆认证诊断 · 阶段 {1} · 账号版 {2} · 仪表实测 {3} · 实际认证 {4} · 版本{5} · 车辆/蓝牙{6} · 订阅→首帧 {7}ms · 发送→回复 {8}ms · 回复→次帧 {9}ms · 回复类型 {10} · 结果 {11}",
            phaseText,
            "v$accountProtocolVersion",
            measuredText,
            "v$authProtocolVersion",
            versionText,
            bindingText,
            millisecondsText(subscriptionToFirstFrameMs),
            millisecondsText(writeToReplyMs),
            millisecondsText(replyToSecondFrameMs),
            replyText,
            outcomeText,
        )
    }

    private fun millisecondsText(value: Long?): String =
        value?.let { it.coerceAtLeast(0L).toString() } ?: "—"
}
