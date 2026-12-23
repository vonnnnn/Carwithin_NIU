package com.example.carwithin

import androidx.compose.material3.AlertDialog
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import kotlinx.coroutines.launch

private enum class RepairStep { CONNECTING, CONFIRM, SENDING, DONE }

/** One foreground screen, one authenticated connection, one user-confirmed attempt. */
@Composable
internal fun DashboardRestartDialog(service: ProjectionService, model: InstrumentModel, close: () -> Unit) {
    val context = LocalContext.current.applicationContext
    val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle
    val scope = rememberCoroutineScope()
    val credentials = remember { NiuKqiCredentialVault.current() }
    var step by remember { mutableStateOf(RepairStep.CONNECTING) }
    var message by remember { mutableStateOf("正在核对车辆和蓝牙授权，尚未发送重启请求。") }
    var link by remember { mutableStateOf<NiuSetupBleLink?>(null) }

    fun current() = lifecycle?.currentState == Lifecycle.State.RESUMED &&
        step != RepairStep.DONE && service.dashboardRepairIdle(model) &&
        credentials != null && credentials === NiuKqiCredentialVault.current()

    fun finish(text: String) {
        if (step == RepairStep.DONE) return
        step = RepairStep.DONE
        message = text
        link?.cancel("仪表修复会话已结束")
        link = null
    }

    DisposableEffect(Unit) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) {
                finish(if (step == RepairStep.SENDING) NiuWifiRepairGuidance.UNCONFIRMED
                       else "已离开前台，取消重启。")
            }
        }
        lifecycle?.addObserver(observer)
        val ready = niuSetupBleReadiness(context)
        when {
            ready !is NiuSetupBleReadiness.Ready -> finish(ready.message)
            credentials?.projectionFeatures?.get(NiuKqiCloud.CAN_BUS) == null ->
                finish("缺少车辆总线信息。请刷新小牛账号车辆资料，或使用官方 App 手动修复。")
            !current() -> finish("请停止投屏和连接，并保持修复页面在前台。")
            else -> {
                val session = NiuSetupBleLink(context, service.niuBleLog, ::current,
                    phoneHotspotSetup = true, restartAttempt = NiuDashboardRestartAttempt(),
                    onWheel = { _, _ -> },
                    onPhase = { phase, detail ->
                        if (phase == NiuSetupBlePhase.FAILED || phase == NiuSetupBlePhase.CANCELLED) {
                            finish(if (step == RepairStep.SENDING) NiuWifiRepairGuidance.UNCONFIRMED else detail)
                        } else if (step == RepairStep.CONNECTING) message = detail
                    })
                link = session
                session.onReady = {
                    if (step == RepairStep.CONNECTING && current()) {
                        val vehicle = credentials.vehicleLabel ?: credentials.bleName ?: credentials.maskedMac()
                        message = "已授权车辆：$vehicle（${credentials.maskedMac()}）。\n\n重启会暂时中断仪表显示，尚未实车验证。请确认车辆已安全停稳、没有升级任务。只发送一次，不能保证恢复 Wi-Fi。"
                        step = RepairStep.CONFIRM
                    }
                }
                if (!session.begin(ready.address, ready.digest)) finish("无法建立当前车辆的独立蓝牙授权，请稍后重试。")
            }
        }
        onDispose {
            lifecycle?.removeObserver(observer)
            finish("已关闭修复页面")
        }
    }
    AlertDialog(
        onDismissRequest = { if (step != RepairStep.SENDING) close() },
        title = { Text("蓝牙重启仪表（实验）") },
        text = { Text(message) },
        confirmButton = {
            if (step == RepairStep.CONFIRM) {
                TextButton(onClick = {
                    if (step != RepairStep.CONFIRM) return@TextButton
                    val active = link
                    if (active == null || !current()) {
                        finish("会话已变化，未发送重启请求。")
                        return@TextButton
                    }
                    step = RepairStep.SENDING
                    message = "正在等待仪表应答…"
                    scope.launch { finish(active.restartDashboardOnce()) }
                }) { Text("已停车，确认重启") }
            }
        },
        dismissButton = {
            if (step != RepairStep.SENDING) TextButton(onClick = close) {
                Text(if (step == RepairStep.DONE) "完成" else "取消")
            }
        },
    )
}
