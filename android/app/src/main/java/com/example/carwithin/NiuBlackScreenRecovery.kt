package com.example.carwithin

/**
 * FX Pro 黑屏恢复的有界状态机：仅用户点击推进，每次会话最多一次补关键帧
 * （带 SPS/PPS）和一次深度重连，随后彻底停止；不自动续传，不把写入当显示。
 */
/** 明确返回拒绝/占用才提示停止其它投屏并停止重试；未知回包、心跳缺失或 TCP 成功都不算。 */
internal object NiuOccupancyMessages {
    @JvmStatic
    fun refusalMessage(status: Int): String =
        "小牛仪表拒绝导航启动，状态 $status，已停止自动重试；若提示通道占用，请先停止其它投屏或蓝牙连接后手动重试"
}

/**
 * Manual Wi-Fi repair guidance only. No verified color-screen restart or Wi-Fi repair
 * command is available in this codebase, so this never constructs or sends a command,
 * never auto-restarts the dashboard, never clears saved passwords/presets and never
 * claims success.
 */
internal object NiuWifiRepairGuidance {
    const val ENTRY_TITLE = "修复仪表 Wi-Fi"

    fun available(running: Boolean, connecting: Boolean, carLifeRunning: Boolean): Boolean =
        !running && !connecting && !carLifeRunning

    fun blockedReason(running: Boolean, connecting: Boolean, carLifeRunning: Boolean): String? = when {
        running || connecting -> "投屏或连接正在进行：请先停止投屏并确认车辆已安全停车。"
        carLifeRunning -> "CarLife 正在运行：请先结束 CarLife 并确认车辆已安全停车。"
        else -> null
    }

    const val CONFIRM_MESSAGE =
        "请先确认车辆已安全停车，并已停止本应用投屏/CarLife。官方重启彩屏目前只有 selector，没有可靠已验证协议；本应用不会自动重启彩屏、不会发送猜测的重启指令、不会清除已保存 Wi-Fi 密码或预设，也不会伪报成功。确认后仅显示手动修复步骤。"

    val MANUAL_STEPS: List<String> = listOf(
        "1. 打开官方小牛 App，在车辆连接页使用官方「修复车辆 WiFi」（修复车辆 Wi-Fi）功能，按官方提示完成操作；本应用无法代替该操作。",
        "2. 按官方提示或系统提示重新加入仪表 Wi-Fi（也可在本应用「Wi-Fi 管理 / Wi-Fi 预设」中重新连接），确认手机已连到对应仪表网络。",
        "3. 回到本应用「Wi-Fi 输出设置」或「Wi-Fi 预设」页使用可用的重查/重试入口（例如重新查找仪表 IP 或重新连接），再手动重新开始投屏；不要同时开启两路投屏。",
    )

    const val SAFETY_NOTE =
        "本入口只提供手动步骤，不会发送重启彩屏、强切网络或修复指令，也不会改动已保存的 SSID、密码、预设或车辆身份。"
}

/** Fixed, redacted recovery summary reason; never echoes raw error text or payload details. */
internal fun niuRecoveryFixedReason(raw: String?): String {
    val text = raw.orEmpty()
    return when {
        text.contains("占用") -> "通道被占用或仪表拒绝启动，已停止自动重试"
        text.contains("拒绝") -> "仪表拒绝启动或网络请求，已停止自动重试"
        text.contains("超时") || text.contains("timeout", ignoreCase = true) -> "连接、确认或启动超时，未确认仪表恢复"
        text.contains("中断") || text.contains("断开") || text.contains("失败") ||
            text.contains("fail", ignoreCase = true) || text.contains("error", ignoreCase = true) ->
            "连接中断或写入失败，未确认仪表恢复"
        else -> "投屏会话已结束，未确认仪表恢复"
    }
}

internal enum class NiuRecoveryAction { KEYFRAME, DEEP_RECONNECT, REJECTED }

internal data class NiuRecoveryResult(val action: NiuRecoveryAction, val message: String)

internal class NiuBlackScreenRecoveryState(
    private val minimumSpacingMs: Long = 2000L,
) {
    private var stage = 0
    private var lastActionAt: Long? = null

    fun reset() {
        stage = 0
        lastActionAt = null
    }

    private fun cooldownRemaining(nowMs: Long): Long {
        val last = lastActionAt ?: return 0L
        return (minimumSpacingMs - (nowMs - last)).coerceIn(0L, minimumSpacingMs)
    }

    fun request(
        nowMs: Long,
        running: Boolean,
        isFxPro: Boolean,
        navigationBusy: Boolean = false,
        userStopped: Boolean = false,
        staleSession: Boolean = false,
    ): NiuRecoveryResult {
        if (!isFxPro) return NiuRecoveryResult(NiuRecoveryAction.REJECTED, "黑屏恢复仅用于小牛 FX Pro 2025。")
        if (userStopped) return NiuRecoveryResult(NiuRecoveryAction.REJECTED, "投屏已主动停止，不执行恢复或重连。")
        if (!running) return NiuRecoveryResult(NiuRecoveryAction.REJECTED, "投屏未运行，无法执行黑屏恢复。")
        if (staleSession) return NiuRecoveryResult(NiuRecoveryAction.REJECTED, "投屏会话已变化，忽略旧会话恢复或重连。")
        if (navigationBusy) {
            return NiuRecoveryResult(
                NiuRecoveryAction.REJECTED,
                "车辆导航忙，暂不执行黑屏恢复或重连，未中断其他会话；请稍后手动重试。",
            )
        }
        val last = lastActionAt
        if (last != null && nowMs - last in 0 until minimumSpacingMs) {
            return NiuRecoveryResult(NiuRecoveryAction.REJECTED, "恢复进行中，请稍候再试（冷却 ${cooldownRemaining(nowMs)} ms）。")
        }
        return when (stage) {
            0 -> {
                stage = 1
                lastActionAt = nowMs
                NiuRecoveryResult(
                    NiuRecoveryAction.KEYFRAME,
                    "黑屏恢复 1/2：补发关键帧与 SPS/PPS；已写入不代表实车已显示",
                )
            }
            1 -> {
                stage = 2
                lastActionAt = nowMs
                NiuRecoveryResult(
                    NiuRecoveryAction.DEEP_RECONNECT,
                    "黑屏恢复 2/2：有界深度重连仪表，不自动续传",
                )
            }
            else -> NiuRecoveryResult(
                NiuRecoveryAction.REJECTED,
                "本次会话已完成有界恢复，仍黑屏请停止投屏后重新开始。",
            )
        }
    }

    /** User-visible bounded recovery availability; never claims the screen is displaying. */
    fun status(nowMs: Long, running: Boolean, isFxPro: Boolean, navigationBusy: Boolean = false): String {
        if (!isFxPro) return "不适用（仅小牛 FX Pro 2025）"
        if (navigationBusy) return "车辆导航忙，暂不可用（不会重连或影响其他会话）"
        if (!running) return "投屏未运行，不可用"
        val cooling = cooldownRemaining(nowMs)
        return when (stage) {
            0 -> if (cooling > 0) "可补关键帧（冷却剩余 $cooling ms）"
                else "可用：下一步补关键帧 1/2（成功写入不代表显示）"
            1 -> if (cooling > 0) "下一步深度重连（冷却剩余 $cooling ms）"
                else "可用：下一步深度重连 2/2（不自动续传）"
            else -> "本次会话恢复次数已用完；仍黑屏请停止投屏后重新开始"
        }
    }
}
