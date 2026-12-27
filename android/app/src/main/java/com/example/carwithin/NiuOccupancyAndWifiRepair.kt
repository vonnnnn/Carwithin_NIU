package com.example.carwithin

/** 明确返回拒绝/占用才提示停止其它投屏并停止重试；未知回包、心跳缺失或 TCP 成功都不算。 */
internal object NiuOccupancyMessages {
    @JvmStatic
    fun refusalMessage(status: Int): String =
        "小牛仪表拒绝导航启动，状态 $status，已停止自动重试；若提示通道占用，请先停止其它投屏或蓝牙连接后手动重试"
}

/** Guidance remains available even when a verified BLE connection cannot be made. */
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
        "请先确认车辆已安全停车，并停止投屏和 CarLife。可查看手动步骤，或通过蓝牙核对车辆后单独确认重启仪表。不会自动重启，也不会清除 Wi-Fi 密码或预设。"

    const val UNCONFIRMED = "未确认重启结果，未自动重试。请先查看仪表状态，避免重复操作。"

    val MANUAL_STEPS: List<String> = listOf(
        "1. 在官方小牛 App 发起投屏导航。如果连接失败弹窗显示「修复车辆 WiFi」（修复车辆 Wi-Fi），请按官方提示操作。部分车型或错误码不显示该按钮。",
        "2. 按官方提示或系统提示重新加入仪表 Wi-Fi（也可在本应用「Wi-Fi 管理 / Wi-Fi 预设」中重新连接），确认手机已连到对应仪表网络。",
        "3. 回到本应用「Wi-Fi 输出设置」或「Wi-Fi 预设」页使用可用的重查/重试入口（例如重新查找仪表 IP 或重新连接），再手动重新开始投屏；不要同时开启两路投屏。",
    )

    const val SAFETY_NOTE =
        "重启仪表可能暂时中断车速等信息显示。收到回执也需查看实车确认，不能保证修复 Wi-Fi。"
}


