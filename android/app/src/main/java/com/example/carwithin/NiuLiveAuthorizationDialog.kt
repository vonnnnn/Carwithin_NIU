package com.example.carwithin

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Compact live authorization debug section. It is deliberately separate from the offline
 * authorization tester: this page only starts the existing auth engine in live mode when a
 * trusted SDK factory is installed, and it never installs offline results into production.
 */
@Composable
internal fun NiuLiveAuthorizationDialog(
    controller: NiuBleController,
    host: NiuLiveAuthorizationHost,
    state: NiuLiveAuthorizationState,
    onDismiss: () -> Unit,
) {
    val bleState by controller.state.collectAsState()
    val scope = rememberCoroutineScope()
    val auth = state
    var network by remember { mutableStateOf(controller.liveNetworkSnapshot()) }
    var targetText by remember { mutableStateOf("") }
    var projectedAddress by remember { mutableStateOf<NiuIpv4?>(null) }
    var projectedRoute by remember { mutableStateOf<NiuConnectionMode?>(null) }
    var readRoute by remember { mutableStateOf(NiuConnectionMode.PHONE_HOTSPOT) }
    var projectionMessage by remember { mutableStateOf<String?>(null) }
    var projectionBusy by remember { mutableStateOf(false) }
    var offlineReports by remember { mutableStateOf<List<NiuOfflineRouteReport>?>(null) }
    var credentialOpen by remember { mutableStateOf(false) }
    val appContext = androidx.compose.ui.platform.LocalContext.current.applicationContext
    var credentialLabel by remember { mutableStateOf("正在读取本机凭据…") }
    var vaultReady by remember { mutableStateOf(false) }
    LaunchedEffect(appContext) {
        withContext(Dispatchers.IO) { NiuKqiCredentialVault.install(appContext) }
        credentialLabel = NiuKqiCredentialVault.describe()
        vaultReady = true
    }
    var instructionMessage by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(auth.active, auth.projection) {
        if (!auth.active || auth.projection != NiuLiveCapabilityState.BOUND) {
            projectedAddress = null
            projectedRoute = null
            projectionMessage = null
        }
    }

    val liveContext = controller.liveConnectionContext()
    val match = niuBlePrimaryCompleteMatch(
        bleState.protocolMatches,
        bleState.detectedProtocolVersion,
    )
    val missingConditions = buildList {
        if (bleState.connectedAddress == null) add("蓝牙未连接")
        if (!bleState.notify.listening) add("通知未开启")
        if (match == null) add("主协议配套特征未完成匹配")
        if (liveContext == null && bleState.connectedAddress != null && match != null) {
            add("连接代次或通知状态不完整")
        }
    }
    val factoryInstalled = NiuAuthorizedSdkRegistry.factory() != null
    val manualTarget = targetText.trim().takeIf { it.isNotEmpty() }?.let(NiuIpv4::parse)
    val manualTargetInvalid = targetText.isNotBlank() && manualTarget == null
    val target = if (targetText.isBlank()) {
        projectedAddress?.takeIf { projectedRoute == readRoute }
    } else {
        manualTarget
    }
    val authorized = auth.authorized
    val projectionBound = auth.projection == NiuLiveCapabilityState.BOUND
    val imageBound = auth.image == NiuLiveCapabilityState.BOUND
    val navigationBound = auth.navigation == NiuLiveCapabilityState.BOUND
    val projectedKind = when (projectedRoute) {
        NiuConnectionMode.PHONE_HOTSPOT -> NiuLiveRouteKind.PHONE_HOTSPOT
        NiuConnectionMode.CONFIGURED_NETWORK -> NiuLiveRouteKind.CONFIGURED_NETWORK
        else -> null
    }
    val routeStatuses = NiuLiveRouteKind.entries.map { kind ->
        val routeTarget = if (targetText.isBlank()) {
            projectedAddress?.takeIf { projectedKind == kind }
        } else {
            manualTarget
        }
        niuLiveRouteStatus(
            kind = kind,
            authorized = authorized,
            projectionCapability = projectionBound,
            imageCapability = imageBound,
            target = routeTarget,
            network = network,
        )
    }

    NiuSettingsScreen(
        onDismissRequest = onDismiss,
        title = { Text("车辆授权会话") },
        text = {
            Column(
                Modifier
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Text(
                    "真实路径：仅在已连接、协议匹配且通知监听中时，由用户显式启动已安装的厂家 SDK 适配器。本页不实现授权算法、不创建 P2P 组、不自动发送图片。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text(
                    NiuLoc.tr("厂家 SDK：${if (factoryInstalled) "已安装（in-process）" else "未安装"} · ") +
                        NiuLoc.tr("离线“车辆认证（离线测试）”保持独立。"),
                    style = MaterialTheme.typography.bodySmall,
                    color = if (factoryInstalled) {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    } else {
                        MaterialTheme.colorScheme.error
                    },
                )
                RawText(
                    NiuLoc.tr("车辆凭据：") + credentialLabel,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                TextButton(
                    onClick = { credentialOpen = true },
                    enabled = vaultReady && !auth.active,
                ) {
                    Text(if (NiuKqiCredentialVault.current() == null) "导入车辆凭据" else "更新车辆凭据")
                }
                TextButton(enabled = vaultReady && !auth.active, onClick = {
                    vaultReady = false
                    scope.launch {
                        val removed = withContext(Dispatchers.IO) { NiuKqiCredentialVault.clear() }
                        credentialLabel = if (removed) "已移除本机车辆凭据" else "未完全移除，请重试"
                        vaultReady = true
                    }
                }) { Text("移除本机车辆凭据") }
                RawText(
                    NiuLoc.tr("状态：") + NiuLoc.tr(auth.status.text),
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.SemiBold,
                )
                RawText(
                    auth.reason,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                auth.snapshot?.let { snapshot ->
                    Text(
                        NiuLoc.tr("引擎：${snapshot.phase.text} · 尝试 ${snapshot.attempt}/${snapshot.maxAttempts} · ") +
                            NiuLoc.tr("连接代次 ${snapshot.generation}"),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                Text(
                    NiuLoc.tr("连接条件：") + if (missingConditions.isEmpty()) {
                        "已连接、协议已匹配、通知监听中。"
                    } else {
                        missingConditions.joinToString("；")
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = if (missingConditions.isEmpty()) {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    } else {
                        MaterialTheme.colorScheme.error
                    },
                )
                liveContext?.let {
                    Text(
                        "当前设备 ${niuBleShortId(it.peer)} · 代次 ${it.generation} · 协议 v${it.protocolVersion}",
                        style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace,
                    )
                }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(
                        enabled = auth.active || (vaultReady && liveContext != null),
                        onClick = {
                            if (auth.active) {
                                host.stop()
                            } else {
                                liveContext?.let(host::start)
                            }
                        },
                    ) {
                        Text(if (auth.active) "停止车辆授权会话" else "启动车辆授权会话")
                    }
                }

                HorizontalDivider()
                Text("真实能力（仅成功授权后附加）", style = MaterialTheme.typography.titleSmall)
                CapabilityLine("投影地址", auth.projection)
                CapabilityLine("蓝牙图片", auth.image)
                CapabilityLine("导航字段", auth.navigation)
                if (authorized && (!imageBound || !navigationBound)) {
                    val missing = buildList {
                        if (!imageBound) add("蓝牙图片")
                        if (!navigationBound) add("导航")
                    }
                    Text(
                        NiuLoc.tr("车辆已通过授权，但当前适配器未提供${missing.joinToString("、")}能力；") +
                            NiuLoc.tr("相关功能保持不可用，授权成功不代表投屏或导航可用。"),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                    )
                }
                Text(
                    "能力为“已绑定”只表示适配器已就绪；投影地址、BLE 会话和仪表实际显示是三件事，本页不声称屏幕成功。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )

                HorizontalDivider()
                Text("Wi-Fi 与图片路由状态", style = MaterialTheme.typography.titleSmall)
                Text(
                    NIU_DASHBOARD_WIFI_INDEPENDENT_TEXT,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                OutlinedTextField(
                    value = targetText,
                    onValueChange = { targetText = it.take(15) },
                    label = { Text("仪表 IPv4（仅校验，不保存；留空用车辆地址）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                if (manualTargetInvalid) {
                    Text(
                        "仪表 IPv4 格式无效；不会回退到其他地址。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                    )
                }
                RawText(
                    NiuLoc.tr("当前校验地址：") + (target?.toString() ?: NiuLoc.tr("无（等待车辆读取或手动填写）")) +
                        NiuLoc.tr(" · 来源：") + when {
                            targetText.isNotBlank() -> NiuLoc.tr("手动输入")
                            projectedAddress != null ->
                                NiuLoc.template("当前投影会话（{1}）", projectedRoute?.title ?: NiuLoc.tr("已校验"))
                            else -> NiuLoc.tr("无")
                        },
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    FilterChip(
                        selected = readRoute == NiuConnectionMode.PHONE_HOTSPOT,
                        enabled = !projectionBusy,
                        onClick = {
                            if (!projectionBusy && readRoute != NiuConnectionMode.PHONE_HOTSPOT) {
                                readRoute = NiuConnectionMode.PHONE_HOTSPOT
                                projectedAddress = null
                                projectedRoute = null
                                projectionMessage = null
                            }
                        },
                        label = { Text(NiuConnectionMode.PHONE_HOTSPOT.title) },
                    )
                    FilterChip(
                        selected = readRoute == NiuConnectionMode.CONFIGURED_NETWORK,
                        enabled = !projectionBusy,
                        onClick = {
                            if (!projectionBusy && readRoute != NiuConnectionMode.CONFIGURED_NETWORK) {
                                readRoute = NiuConnectionMode.CONFIGURED_NETWORK
                                projectedAddress = null
                                projectedRoute = null
                                projectionMessage = null
                            }
                        },
                        label = { Text(NiuConnectionMode.CONFIGURED_NETWORK.title) },
                    )
                }
                Text(
                    "读取校验使用上方所选路由；不会切换网络或改写手动目标。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(
                        enabled = authorized && projectionBound && !projectionBusy,
                        onClick = {
                            val session = NiuAuthorizedIntegration
                                .projectionAvailability().session
                            if (session == null) {
                                projectedAddress = null
                                projectedRoute = null
                                projectionMessage = "投影读取能力尚未绑定；不会使用离线地址。"
                                return@OutlinedButton
                            }
                            val requestedRoute = readRoute
                            val requestedInterfaces = if (
                                requestedRoute == NiuConnectionMode.PHONE_HOTSPOT
                            ) {
                                network.hotspotInterfaces
                            } else {
                                network.configuredInterfaces
                            }
                            projectionBusy = true
                            scope.launch {
                                val before = runCatching { session.generation() }
                                    .getOrDefault(-1L)
                                val info = withContext(Dispatchers.IO) {
                                    runCatching { session.queryProjectionInfo(3_000L) }.getOrNull()
                                }
                                val after = runCatching { session.generation() }
                                    .getOrDefault(-2L)
                                val currentContext = controller.liveConnectionContext()
                                val currentSession = NiuAuthorizedIntegration
                                    .projectionAvailability().session
                                projectionBusy = false
                                if (before <= 0L || after != before ||
                                    currentContext?.generation != after ||
                                    currentSession !== session ||
                                    readRoute != requestedRoute ||
                                    !runCatching { session.isReady() }.getOrDefault(false)
                                ) {
                                    projectedAddress = null
                                    projectedRoute = null
                                    projectionMessage = "车辆会话已变化，读取结果已丢弃。"
                                } else if (info == null) {
                                    projectedAddress = null
                                    projectedRoute = null
                                    projectionMessage =
                                        "未读取到可用投影信息（可能忙、热点未连接或 TCP 未就绪）。"
                                } else {
                                    when (val validation = niuValidateVehicleProjection(
                                        info = info,
                                        mode = requestedRoute,
                                        responseGeneration = after,
                                        activeGeneration = currentContext.generation,
                                        localInterfaces = requestedInterfaces,
                                    )) {
                                        is NiuVehicleAddressResult.Valid -> {
                                            projectedAddress = validation.address
                                            projectedRoute = requestedRoute
                                            projectionMessage =
                                                NiuLoc.template("已读取并校验 {1}（{2}）；",
                                                    validation.address, NiuLoc.tr(requestedRoute.title)) +
                                                    NiuLoc.tr("地址可用不等于仪表已显示或投屏成功。")
                                        }
                                        is NiuVehicleAddressResult.Rejected -> {
                                            projectedAddress = null
                                            projectedRoute = null
                                            projectionMessage =
                                                NiuLoc.template("读取结果未通过 {1} 校验：", NiuLoc.tr(requestedRoute.title)) +
                                                    NiuLoc.tr(validation.reason)
                                        }
                                    }
                                }
                            }
                        },
                    ) {
                        Text(if (projectionBusy) "正在读取…" else "从车辆读取投影地址")
                    }
                    TextButton(onClick = {
                        network = controller.liveNetworkSnapshot()
                        projectedAddress = null
                        projectedRoute = null
                        projectionMessage = "已刷新本机网络快照（只读）；请重新读取车辆地址。"
                    }) {
                        Text("刷新网络快照")
                    }
                }
                RouteLine(routeStatuses.first { it.kind == NiuLiveRouteKind.PHONE_HOTSPOT })
                RouteLine(routeStatuses.first { it.kind == NiuLiveRouteKind.CONFIGURED_NETWORK })
                RouteLine(routeStatuses.first { it.kind == NiuLiveRouteKind.WIFI_DIRECT })
                RouteLine(routeStatuses.first { it.kind == NiuLiveRouteKind.BLE_IMAGE })
                projectionMessage?.let {
                    Text(
                        it,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                Text(
                    "Wi-Fi 直连只沿用系统已有 P2P 路由；授权不会创建组、不会自动配对，也不把授权当作 P2P 证据。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )

                HorizontalDivider()
                Text("指令调试（只读）", style = MaterialTheme.typography.titleSmall)
                Text(
                    "只发送读取类指令；失败不重试，TX/RX 会写入诊断日志。需要已连接且通知已开启。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(onClick = {
                        instructionMessage = "获取 HID 状态：发送中…"
                        controller.sendInstruction(NiuInstruction.HID_STATUS) { result ->
                            instructionMessage = when (result) {
                                NiuInstructionResult.Acknowledged -> "获取 HID 状态：已确认"
                                NiuInstructionResult.Rejected -> "获取 HID 状态：车辆拒绝"
                                is NiuInstructionResult.Failed -> "获取 HID 状态：${result.reason}"
                            }
                        }
                    }) { Text("获取 HID 状态") }
                    OutlinedButton(onClick = {
                        instructionMessage = "获取多媒体状态：发送中…"
                        controller.sendInstruction(NiuInstruction.MULTIMEDIA_STATUS) { result ->
                            instructionMessage = when (result) {
                                NiuInstructionResult.Acknowledged -> "获取多媒体状态：已确认"
                                NiuInstructionResult.Rejected -> "获取多媒体状态：车辆拒绝"
                                is NiuInstructionResult.Failed -> "获取多媒体状态：${result.reason}"
                            }
                        }
                    }) { Text("获取多媒体状态") }
                }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(onClick = {
                        val version = match?.protocolVersion ?: 20
                        val field = NiuDbField.PROJECTION_INFO
                        val label = field.describe(version)
                        instructionMessage = "$label：发送中…"
                        controller.sendFieldRead(field, version) { result ->
                            instructionMessage = when (result) {
                                NiuInstructionResult.Acknowledged -> "$label：已确认"
                                NiuInstructionResult.Rejected -> "$label：车辆拒绝"
                                is NiuInstructionResult.Failed -> "$label：${result.reason}"
                            }
                        }
                    }) { Text("读取投屏信息（V2 0x56 / V1 0x2F）") }
                    OutlinedButton(onClick = {
                        val version = 20
                        val field = NiuDbField.PROJECTION_INFO
                        val code = field.code(version)
                        val label = "V2 A5 5A · 0x%02X".format(code)
                        instructionMessage = "$label：发送中…"
                        controller.sendV2FieldRead(field, version) { result ->
                            instructionMessage = when (result) {
                                NiuInstructionResult.Acknowledged -> "$label：已确认"
                                NiuInstructionResult.Rejected -> "$label：车辆拒绝"
                                is NiuInstructionResult.Failed -> "$label：${result.reason}"
                            }
                        }
                    }) { Text("实验性：V2 A5 5A") }
                }
                Text(
                    NiuLoc.tr("字段码按本次匹配到的协议版本选择：V2 用 0x56，V1 用 0x2F。") +
                        NiuLoc.tr("此读取仍属实验性，帧布局尚未验证，失败不重试。"),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                instructionMessage?.let {
                    Text(it, style = MaterialTheme.typography.bodySmall)
                }

                HorizontalDivider()
                Text("离线路由检查（纯函数）", style = MaterialTheme.typography.titleSmall)
                Text(
                    "使用与上方完全相同的路由分类函数；不读取设备、不触碰真实注册表、不连接车辆。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                OutlinedButton(onClick = {
                    offlineReports = NiuOfflineRouteSimulation.run()
                }) {
                    Text("运行离线路由检查")
                }
                offlineReports?.forEach { report ->
                    Text(report.title, style = MaterialTheme.typography.bodyMedium,
                        fontWeight = FontWeight.SemiBold)
                    report.routes.forEach { RouteLine(it) }
                }
                Spacer(Modifier.height(4.dp))
                Text(
                    "停止、断开、通知关闭、代次变化或对话框销毁时，只撤销本会话拥有的能力；不会替换其他会话的绑定。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        },
    )

    if (credentialOpen) {
        NiuKqiCredentialScreen(
            onDismiss = { credentialOpen = false },
            onLoaded = { credentialLabel = NiuKqiCredentialVault.describe() },
        )
    }
}

@Composable
private fun CapabilityLine(label: String, state: NiuLiveCapabilityState) {
    RawText(
        NiuLoc.tr(label) + NiuLoc.pick("：", ": ") + NiuLoc.tr(state.text),
        style = MaterialTheme.typography.bodySmall,
        color = if (state == NiuLiveCapabilityState.BOUND) {
            MaterialTheme.colorScheme.primary
        } else {
            MaterialTheme.colorScheme.onSurfaceVariant
        },
    )
}

@Composable
private fun RouteLine(status: NiuLiveRouteStatus) {
    RawText(
        NiuLoc.tr(status.kind.title) + NiuLoc.pick("：", ": ") + NiuLoc.tr(status.state.text) +
            " · " + NiuLoc.tr(status.detail),
        style = MaterialTheme.typography.bodySmall,
        color = if (status.state == NiuLiveRouteState.READY) {
            MaterialTheme.colorScheme.primary
        } else {
            MaterialTheme.colorScheme.onSurfaceVariant
        },
    )
}
