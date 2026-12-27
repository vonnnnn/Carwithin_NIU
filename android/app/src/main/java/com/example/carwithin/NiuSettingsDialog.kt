package com.example.carwithin

import android.Manifest
import androidx.compose.runtime.rememberCoroutineScope
import kotlinx.coroutines.*
import android.os.Build
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner

internal class NiuSettingsPageActions {
    var advanced by mutableStateOf(false)
    var canSave by mutableStateOf(false)
    var save: (() -> Unit)? = null
}

/**
 * Full-page NIU network settings. Draft edits are discarded on back and only the
 * network fields are merged when saved.
 */
@Composable
internal fun NiuNetworkSettingsPage(
    service: ProjectionService,
    state: ProjectionState,
    actions: NiuSettingsPageActions,
    onScanP2p: (() -> Unit)? = null,
    wifiPermissionDenied: Boolean = false,
    onOpenAppSettings: (() -> Unit)? = null,
    onSaved: () -> Unit,
) {
    val model = state.model
    var appHotspot by remember(model) { mutableStateOf(service.usesNiuAppHotspot(model)) }
    val initial = remember(model) { service.niuSettings(model) }
    var draft by remember(model) { mutableStateOf(initial) }
    var ipText by remember(model) { mutableStateOf(initial.ipOverride) }
    var localIpText by remember(model) { mutableStateOf(initial.localIpOverride) }
    var hotspotText by remember(model) { mutableStateOf(initial.hotspotIpOverride) }
    var configuredText by remember(model) { mutableStateOf(initial.configuredIpOverride) }
    val addressStatus by service.niuVehicleAddressStatus.collectAsState()
    val tempHotspot by service.niuTempHotspotState.collectAsState()
    val independent by service.niuIndependentState.collectAsState()
    var tempHotspotIssue by remember(model) { mutableStateOf("") }
    var error by remember(model) { mutableStateOf<String?>(null) }

    var tempAutoRequested by remember(model, draft.connectionMode, appHotspot) { mutableStateOf(false) }
    var expandedNetworkMode by remember(model) { mutableStateOf<NiuConnectionMode?>(draft.connectionMode) }
    var networkEditorMode by remember(model) { mutableStateOf<NiuConnectionMode?>(null) }
    var sharedNetworkVersion by remember(model) { mutableStateOf(0) }
    val context = LocalContext.current
    val lifecycleView = LocalView.current
    var currentGlobalAuto by remember(model) {
        mutableStateOf(service.niuGlobalCurrentWifiAutoMatchEnabled())
    }
    var currentGlobalStatus by remember(model) { mutableStateOf("") }
    var currentEditId by remember(model) { mutableStateOf<String?>(null) }
    var currentEditInitialSsid by remember(model) { mutableStateOf<String?>(null) }
    fun handleManualCurrentWifiResult(result: NiuCurrentWifiResult) {
        currentGlobalStatus = result.message
        val unmatched = result.unmatchedSsid
        if (unmatched != null) {
            val savedMode = service.niuSettings(model).connectionMode
            val id = niuJoinKey(model, savedMode)
            if (id != null && niuGlobalCurrentWifiModeSupported(savedMode)) {
                currentEditId = id
                currentEditInitialSsid = unmatched
            }
        }
    }
    val currentWifiPermissions = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) {
        if (service.niuWifiReadPermissionGranted()) {
            handleManualCurrentWifiResult(service.useCurrentNiuWifi(model))
        } else {
            currentGlobalStatus = "未授予读取当前 Wi-Fi 权限，未读取网络名称，保留原选择。"
        }
    }
    val tempHotspotPermissions = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        val check = niuLocalHotspotPreflight(context)
        if (check == NiuLocalHotspotPreflight.READY) {
            tempHotspotIssue = ""
            service.startNiuTempHotspot(NiuConnectionMode.PHONE_HOTSPOT)
        } else {
            tempHotspotIssue = check.message
        }
    }
    fun startTempHotspot() {
        when (val check = niuLocalHotspotPreflight(context)) {
            NiuLocalHotspotPreflight.READY -> {
                tempHotspotIssue = ""
                service.startNiuTempHotspot(NiuConnectionMode.PHONE_HOTSPOT)
            }
            NiuLocalHotspotPreflight.NEED_PERMISSION -> {
                tempHotspotIssue = check.message
                tempHotspotPermissions.launch(
                    niuLocalHotspotRequiredPermissions(android.os.Build.VERSION.SDK_INT).toTypedArray()
                )
            }
            else -> tempHotspotIssue = check.message
        }
    }
    val tempProfile = if (appHotspot && tempHotspot is NiuTempHotspotStatus.Ready) service.niuTempHotspotProfile() else null
    val locked = state.carLifeRunning || state.outputRunning || state.connecting ||
        independent.running || independent.pending
    val dashboardJoinId = niuJoinKey(model, NiuConnectionMode.DASHBOARD_WIFI)
    val dashboardPresetName = remember(model, sharedNetworkVersion, state.niuPresetRevision) {
        dashboardJoinId?.let { runCatching { service.niuJoinStore.read(it) }.getOrNull()?.name }
    }
    val phoneDisplayName = remember(model, sharedNetworkVersion, appHotspot, tempProfile?.name) {
        if (appHotspot) tempProfile?.name else service.niuPhoneHotspotProfile(model)?.name
    }
    networkEditorMode?.let { editorMode ->
        NiuSharedNetworkEditorDialog(
            service = service,
            model = model,
            mode = editorMode,
            tempProfile = if (editorMode == NiuConnectionMode.PHONE_HOTSPOT) tempProfile else null,
            onDismiss = { networkEditorMode = null; sharedNetworkVersion++ },
            onUsed = {
                sharedNetworkVersion++
                networkEditorMode = null
                if (editorMode == NiuConnectionMode.PHONE_HOTSPOT) appHotspot = service.usesNiuAppHotspot(model)
            },
        )
    }
    val pageEditing = networkEditorMode != null || draft != initial ||
        ipText != initial.ipOverride ||
        localIpText != initial.localIpOverride ||
        hotspotText != initial.hotspotIpOverride ||
        configuredText != initial.configuredIpOverride ||

        currentEditId != null
    fun triggerGlobalAutoMatch() {
        if (!currentGlobalAuto) return
        if (locked || pageEditing) {
            currentGlobalStatus = "投屏运行、编辑或切换连接中，保留原 Wi-Fi 选择。"
            return
        }
        if (!service.niuWifiReadPermissionGranted()) {
            currentGlobalStatus = "已开启自动匹配当前 Wi-Fi，但尚未授权读取当前 Wi-Fi；不会自动弹窗请求权限，保留原选择。"
            return
        }
        val started = service.requestAutoMatchNiuCurrentWifi(model) { result ->
            currentGlobalStatus = result.message
        }
        if (started) currentGlobalStatus = "正在匹配当前 Wi-Fi…"
    }
    fun manualUseCurrentWifi() {
        val savedMode = service.niuSettings(model).connectionMode
        if (!niuGlobalCurrentWifiModeSupported(savedMode)) {
            currentGlobalStatus = "当前连接方式为${savedMode.title}，不使用普通 Wi-Fi 预设；不会自动改连接模式。"
            return
        }
        if (locked || pageEditing) {
            currentGlobalStatus = "投屏运行、编辑或切换连接中，保留原 Wi-Fi 选择。"
            return
        }
        if (service.niuWifiReadPermissionGranted()) {
            handleManualCurrentWifiResult(service.useCurrentNiuWifi(model))
        } else {
            currentGlobalStatus = "需要读取当前 Wi-Fi 名称；仅在本次手动点击后请求权限。"
            val permissions = mutableListOf(
                Manifest.permission.ACCESS_FINE_LOCATION,
                Manifest.permission.ACCESS_COARSE_LOCATION,
            )
            if (Build.VERSION.SDK_INT >= 33) permissions += Manifest.permission.NEARBY_WIFI_DEVICES
            currentWifiPermissions.launch(permissions.toTypedArray())
        }
    }
    LaunchedEffect(pageEditing) {
        service.setNiuPresetEditing(pageEditing)
    }
    LaunchedEffect(model, currentGlobalAuto, locked, pageEditing) {
        if (currentGlobalAuto && !locked && !pageEditing) triggerGlobalAutoMatch()
    }
    DisposableEffect(lifecycleView, model, currentGlobalAuto, locked, pageEditing) {
        val owner = lifecycleView.findViewTreeLifecycleOwner()
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME && currentGlobalAuto && !locked && !pageEditing) {
                triggerGlobalAutoMatch()
            }
        }
        owner?.lifecycle?.addObserver(observer)
        onDispose { owner?.lifecycle?.removeObserver(observer) }
    }
    DisposableEffect(service) {
        onDispose { service.setNiuPresetEditing(false) }
    }
    LaunchedEffect(model, draft.connectionMode, appHotspot, tempHotspot, tempAutoRequested, locked) {
        if (!appHotspot || locked || draft.connectionMode != NiuConnectionMode.PHONE_HOTSPOT || tempAutoRequested) return@LaunchedEffect
        tempAutoRequested = true
        when (tempHotspot) {
            is NiuTempHotspotStatus.Starting, is NiuTempHotspotStatus.Ready -> Unit
            else -> startTempHotspot()
        }
    }
    DisposableEffect(model) {
        onDispose {
            if (service.niuSettings(model).connectionMode != NiuConnectionMode.PHONE_HOTSPOT) {
                service.releaseNiuTempHotspotIfUnused()
            }
        }
    }
    val preview = draft.copy(
        ipOverride = ipText.trim(),
        localIpOverride = localIpText.trim(),
        hotspotIpOverride = hotspotText.trim(),
        configuredIpOverride = configuredText.trim(),
    )
    val validation = preview.validationMessage(model)

    fun touched() {
        error = null
    }

    fun commit(): Boolean {
        if (locked || validation != null) return false
        val base = service.niuSettings(model)
        val next = base.copy(
            connectionMode = draft.connectionMode,
            dashboardApRequested = draft.dashboardCompatibility,
            ipOverride = preview.ipOverride,
            skipNetworkValidation = preview.skipNetworkValidation,
            localIpOverride = preview.localIpOverride,
            hotspotIpOverride = preview.hotspotIpOverride,
            configuredIpOverride = preview.configuredIpOverride,
            phoneHotspotLowBitrateAdaptive = draft.phoneHotspotLowBitrateAdaptive,
            nxStartupStrategy = draft.nxStartupStrategy,
        )
        if (service.applyNiuSettings(model, next, resetDisplayArea = false)) return true
        error = "当前无法保存小牛设置，请先停止投屏和 CarLife。"
        return false
    }

    SideEffect {
        actions.canSave = !locked && validation == null
        actions.save = { if (commit()) onSaved() }
    }

    if (locked || validation != null || error != null) {
        Column(Modifier.padding(horizontal = 4.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            if (locked) Text(
                "投屏或 CarLife 运行中不能修改。请先停止投屏并结束 CarLife。",
                color = MaterialTheme.colorScheme.error,
                style = MaterialTheme.typography.bodySmall,
            )
            validation?.let {
                Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
            }
            error?.let {
                Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
            }
        }
    }

    val dashboardSubtitle = dashboardPresetName?.takeIf { it.isNotBlank() }
        ?.let { NiuLoc.tr("当前预设：") + it }
        ?: NiuLoc.tr("请在系统设置加入仪表 Wi-Fi 热点，或绑定本车热点预设。")
    val p2pSavedMode = initial.connectionMode == NiuConnectionMode.WIFI_DIRECT_P2P

    Group("仪表 Wi-Fi（手机连仪表）") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            val mode = NiuConnectionMode.DASHBOARD_WIFI
            NiuNetworkModeRow(
                icon = SettingsSymbols.Wifi,
                title = mode.title,
                subtitle = if (expandedNetworkMode == mode && !draft.dashboardCompatibility) dashboardSubtitle else "",
                rawSubtitle = expandedNetworkMode == mode && !draft.dashboardCompatibility,
                selected = draft.connectionMode == mode && !draft.dashboardCompatibility,
                enabled = !locked,
                onClick = {
                    expandedNetworkMode = if (expandedNetworkMode == mode && !draft.dashboardCompatibility) null else mode
                    draft = draft.copy(connectionMode = mode, dashboardApRequested = false)
                    touched()
                },
            )
            if (expandedNetworkMode == mode && !draft.dashboardCompatibility) {
                NiuSharedNetworkRow(
                    value = dashboardPresetName ?: "未设置",
                    enabled = !locked,
                    rawValue = dashboardPresetName != null,
                ) { networkEditorMode = mode }
                if (niuDashboardHotspotCompatModel(model)) {
                    Text("默认仪表 Wi-Fi：手机先连接 NIU Link+ 仪表热点；可复用已绑定预设，手填 IPv4 优先，留空时优先使用当前 Wi-Fi 网关，其次使用 192.168.1.1。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.primary)
                }
                Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                    Text(
                        "关闭网络校验",
                        style = MaterialTheme.typography.bodyMedium,
                        modifier = Modifier.weight(1f),
                    )
                    Switch(
                        checked = draft.skipNetworkValidation,
                        onCheckedChange = {
                            draft = draft.copy(skipNetworkValidation = it)
                            if (!it) localIpText = ""
                            touched()
                        },
                        enabled = !locked,
                    )
                }
                OutlinedTextField(
                    value = ipText,
                    onValueChange = { value ->
                        ipText = value.filter { it.isDigit() || it == '.' }.take(15)
                        touched()
                    },
                    label = { Text("仪表 Wi-Fi 目标 IPv4（留空优先使用当前 Wi-Fi 网关）") },
                    placeholder = { Text("例如 192.168.1.1") },
                    singleLine = true,
                    enabled = !locked,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = localIpText,
                    onValueChange = { value ->
                        localIpText = value.filter { it.isDigit() || it == '.' }.take(15)
                        touched()
                    },
                    label = { Text("本机 IP 地址") },
                    placeholder = { Text("自动") },
                    singleLine = true,
                    enabled = !locked && draft.skipNetworkValidation,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        }
    }

    Group("${NiuConnectionMode.PHONE_HOTSPOT.title}（仪表连手机）") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            val mode = NiuConnectionMode.PHONE_HOTSPOT
            NiuNetworkModeRow(
                icon = SettingsSymbols.Router,
                title = mode.title,
                subtitle = if (expandedNetworkMode == mode) mode.summary else "",
                selected = draft.connectionMode == mode,
                enabled = !locked,
                onClick = {
                    expandedNetworkMode = if (expandedNetworkMode == mode) null else mode
                    draft = draft.copy(connectionMode = mode, dashboardApRequested = false)
                    touched()
                },
            )
            if (expandedNetworkMode == mode) {
                NiuSegmentedPillBar(
                    labels = listOf("应用临时热点" to "临时热点", "系统热点" to "系统热点"),
                    selectedIndex = if (appHotspot) 0 else 1,
                    enabled = !locked,
                ) { index ->
                    appHotspot = index == 0
                    service.selectNiuAppHotspot(model, appHotspot)
                    tempHotspotIssue = ""
                }
                NiuSharedNetworkRow(
                    value = phoneDisplayName ?: if (appHotspot) "等待创建" else "选择网络",
                    enabled = !locked,
                    rawValue = phoneDisplayName != null,
                ) { networkEditorMode = mode }
                val hint = when {
                    !appHotspot && service.niuPhoneHotspotTemporary(model) -> NIU_PHONE_HOTSPOT_TEMPORARY_NOTICE
                    !appHotspot -> "请开启系统热点，或让手机与仪表加入同一外部热点。"
                    tempHotspotIssue.isNotEmpty() -> tempHotspotIssue
                    else -> when (val temp = tempHotspot) {
                        is NiuTempHotspotStatus.Failed -> temp.message
                        is NiuTempHotspotStatus.Ready -> "临时热点已就绪，名称和密码仅本次有效。"
                        else -> "正在创建临时热点…"
                    }
                }
                Text(hint, style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                if (!appHotspot) {
                    TextButton(enabled = !locked, onClick = {
                        runCatching { context.startActivity(android.content.Intent("android.settings.TETHER_SETTINGS")) }
                            .onFailure {
                                runCatching { context.startActivity(android.content.Intent(android.provider.Settings.ACTION_WIRELESS_SETTINGS)) }
                            }
                    }) { Text("打开系统热点设置") }
                } else if (tempHotspot is NiuTempHotspotStatus.Failed || tempHotspot is NiuTempHotspotStatus.Idle) {
                    TextButton(enabled = !locked, onClick = { startTempHotspot() }) { Text("重新创建临时热点") }
                }
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    NiuNetworkField(
                        value = hotspotText,
                        onValueChange = { value ->
                            hotspotText = value.filter { it.isDigit() || it == '.' }.take(15)
                            touched()
                        },
                        label = "仪表 IPv4（可选）",
                        enabled = !locked,
                        modifier = Modifier.weight(1f),
                    )
                    TextButton(
                        onClick = { service.requestNiuVehicleAddressForUi() },
                        enabled = !locked && !addressStatus.busy &&
                            draft.connectionMode == initial.connectionMode && hotspotText.isBlank(),
                    ) { Text(if (addressStatus.busy) "查找中…" else "查找 IP") }
                }
                if (draft.connectionMode != initial.connectionMode) {
                    Text("请先保存连接方式，再查找仪表 IP。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error)
                } else if (hotspotText.trim().isNotEmpty()) {
                    Text("手动 IPv4 优先；清除手动值并保存后可自动发现。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                } else if (addressStatus.message.isNotEmpty()) {
                    Text(addressStatus.message,
                        style = MaterialTheme.typography.bodySmall,
                        color = if (addressStatus.busy) MaterialTheme.colorScheme.primary
                        else MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
    }

    Group("Wi-Fi Direct (P2P)") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            val mode = NiuConnectionMode.WIFI_DIRECT_P2P
            NiuNetworkModeRow(
                icon = SettingsSymbols.Wifi,
                title = "Wi-Fi 直连",
                subtitle = if (expandedNetworkMode == mode) mode.summary else "",
                selected = draft.connectionMode == mode,
                enabled = !locked,
                onClick = {
                    expandedNetworkMode = if (expandedNetworkMode == mode) null else mode
                    draft = draft.copy(connectionMode = mode, dashboardApRequested = false)
                    touched()
                },
            )
            if (expandedNetworkMode == mode) {
                Text("P2P 模式不使用手动 IPv4：扫描并选择自己的仪表，系统 P2P 组主地址会作为目标。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                if (preview.p2pTransmitActive) {
                    val strategyHint = when (preview.nxStartupStrategy) {
                        NiuNxStartupStrategy.COMPATIBLE ->
                            "兼容启动（不等待 06/07；每 2 秒主动心跳，30 秒无有效回包断开）"
                        NiuNxStartupStrategy.STRICT ->
                            "严格确认（等待 06/07 状态 0；首帧后每 2 秒主动心跳，30 秒无有效回包断开）"
                    }
                    Text("NX 风速 Pro 2026 直连使用时间戳＋倒计数和 CRC16。启动策略为$strategyHint。可在「Wi-Fi 输出设置」修改，运行中不可变更。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.primary)
                }
                if (!p2pSavedMode) {
                    Text("请先保存连接方式，再扫描并选择仪表。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error)
                } else if (state.connected || state.connecting) {
                    RawText(NiuLoc.tr("当前状态：") + NiuLoc.tr(state.connection),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                } else {
                    OutlinedButton(
                        enabled = !locked && onScanP2p != null,
                        onClick = { onScanP2p?.invoke() },
                    ) { Text("扫描仪表") }
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Text("显示全部 P2P 设备", Modifier.weight(1f),
                            style = MaterialTheme.typography.bodyMedium)
                        Switch(
                            checked = state.showAllP2pDevices,
                            onCheckedChange = service::setShowAllP2pDevices,
                            enabled = !locked,
                        )
                    }
                    if (state.showAllP2pDevices) {
                        Text("请核对设备名称和 MAC 地址，再选择与当前输出型号对应的仪表；不会自动连接或猜测设备。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    if (wifiPermissionDenied) {
                        Text("请在应用权限中允许附近 Wi-Fi 设备或精确位置，然后重新扫描。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.error)
                        if (onOpenAppSettings != null) {
                            TextButton(onClick = { onOpenAppSettings() }) { Text("打开应用权限设置") }
                        }
                    }
                    state.peers
                        .filter { state.model.matchesP2p(it.deviceName, state.showAllP2pDevices) }
                        .sortedBy { it.deviceName.orEmpty() }
                        .forEach { device ->
                            TextButton(
                                enabled = !locked,
                                onClick = { service.connect(device) },
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Column(Modifier.fillMaxWidth()) {
                                    RawText(device.deviceName.orEmpty())
                                    RawText(device.deviceAddress.orEmpty(),
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                                }
                            }
                        }
                }
            }
        }
    }

    Group("兼容 Wi-Fi（蓝牙开启仪表热点）") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            val mode = NiuConnectionMode.DASHBOARD_WIFI
            val expanded = draft.dashboardCompatibility && expandedNetworkMode == mode
            NiuNetworkModeRow(
                icon = SettingsSymbols.Router,
                title = "兼容 Wi-Fi",
                subtitle = if (expanded) "通过蓝牙请求仪表开启热点，再让手机加入仪表 Wi-Fi。无需开启个人热点。" else "",
                selected = draft.dashboardCompatibility,
                enabled = !locked,
                onClick = {
                    expandedNetworkMode = if (expanded) null else mode
                    draft = draft.copy(connectionMode = mode, dashboardApRequested = true)
                    touched()
                },
            )
            if (expanded) {
                NiuSharedNetworkRow(value = dashboardPresetName ?: "未设置", enabled = !locked, rawValue = dashboardPresetName != null) {
                    networkEditorMode = mode
                }
                Text("回首页启动投屏时，应用会自动连接已选蓝牙并加入绑定的仪表 Wi-Fi。首次未绑定时，按提示加入并保存网络。",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }

    Group("当前 Wi-Fi（全局）") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            val savedMode = service.niuSettings(model).connectionMode
            val currentWifiModeSupported = niuGlobalCurrentWifiModeSupported(savedMode)
            val selectedPresetName = remember(model, state.niuPresetRevision, savedMode) {
                if (!currentWifiModeSupported) null else {
                    niuJoinKey(model, savedMode)?.let { id ->
                        runCatching { service.niuJoinStore.read(id)?.name }.getOrNull()
                    }
                }
            }
            Text(
                "「使用当前 Wi-Fi」仅在本次点击或授权后读取当前网络名称：本应用已有精确同名预设时选中并更新当前车型/连接方式的选择与显示；没有已保存预设时只把名称预填到编辑页供你核对并手动保存，绝不自动保存密码或读取系统密码。",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            if (currentWifiModeSupported) {
                val name = selectedPresetName?.takeIf { it.isNotBlank() }
                RawText(
                    NiuLoc.template("当前已选预设：{1}", name ?: NiuLoc.tr("未绑定预设（仅使用当前网络）")),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary,
                )
            } else {
                RawText(
                    NiuLoc.template("当前连接方式：{1}（不使用普通 Wi-Fi 预设）", NiuLoc.tr(savedMode.title)),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary,
                )
            }
            OutlinedButton(
                enabled = !locked && !pageEditing && currentWifiModeSupported,
                onClick = { manualUseCurrentWifi() },
            ) { Text("使用当前 Wi-Fi") }
            if (!currentWifiModeSupported) {
                RawText(
                    NiuLoc.template("当前连接方式为{1}；不会自动改为其它连接方式，也不会覆盖手机热点或 P2P 独立绑定。",
                        NiuLoc.tr(savedMode.title)),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            if (currentGlobalStatus.isNotEmpty()) {
                Text(currentGlobalStatus, style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary)
            }
            NiuSwitchRow(
                "自动匹配当前 Wi-Fi",
                "按当前 Wi-Fi 名称匹配保存的预设，不切换连接方式或更改手机热点和直连组。",
                icon = SettingsSymbols.Wifi,
                accent = IconGreen,
                checked = currentGlobalAuto,
                enabled = true,
            ) { enabled ->
                currentGlobalAuto = enabled
                service.setNiuGlobalCurrentWifiAutoMatchEnabled(enabled)
                if (!enabled) {
                    service.cancelNiuCurrentWifiAutoMatch()
                    currentGlobalStatus = "已关闭自动匹配当前 Wi-Fi；保留原选择。"
                } else {
                    triggerGlobalAutoMatch()
                }
            }
        }
    }

    if (currentEditId != null) {
        val closeEditor = {
            currentEditId = null
            currentEditInitialSsid = null
            sharedNetworkVersion++
            currentGlobalStatus = "已关闭编辑。"
        }
        NiuSharedNetworkEditorDialog(service, model, service.niuSettings(model).connectionMode,
            initialName = currentEditInitialSsid.orEmpty(), onDismiss = closeEditor, onUsed = closeEditor)
    }
}

/**
 * Full-page NIU video/output settings. Draft edits are discarded on back and only the video
 * fields are merged when saved.
 */
@Composable
internal fun NiuVideoSettingsPage(
    service: ProjectionService,
    state: ProjectionState,
    actions: NiuSettingsPageActions,
    onSaved: () -> Unit,
    onSavedEditArea: () -> Unit,
    onOpenIndependent: () -> Unit = {},
    onOpenNetwork: () -> Unit = {},
) {
    val model = state.model
    val initial = remember(model) { service.niuSettings(model) }
    var draft by remember(model) { mutableStateOf(initial) }
    var widthText by remember(model) { mutableStateOf(initial.width.toString()) }
    var heightText by remember(model) { mutableStateOf(initial.height.toString()) }
    var resetArea by remember(model) { mutableStateOf(false) }
    var error by remember(model) { mutableStateOf<String?>(null) }
    var fpsExpanded by remember { mutableStateOf(false) }
    var bitrateExpanded by remember { mutableStateOf(false) }
    var qualityExpanded by remember { mutableStateOf(false) }
    var gopExpanded by remember { mutableStateOf(false) }
    var levelExpanded by remember { mutableStateOf(false) }
    var formatExpanded by remember { mutableStateOf(false) }
    var checksumExpanded by remember { mutableStateOf(false) }
    var delayExpanded by remember { mutableStateOf(false) }
    var refreshExpanded by remember { mutableStateOf(false) }
    var sourceExpanded by remember { mutableStateOf(false) }
    var aspectHorizontalExpanded by remember { mutableStateOf(false) }
    var aspectVerticalExpanded by remember { mutableStateOf(false) }
    var heartbeatExpanded by remember { mutableStateOf(false) }
    var timeoutExpanded by remember { mutableStateOf(false) }
    var staticFlashExpanded by remember { mutableStateOf(false) }
    var staticStyleExpanded by remember { mutableStateOf(false) }
    var activeDelayExpanded by remember { mutableStateOf(false) }
    val snapshotContext = LocalContext.current
    val snapshotPrefs = remember(snapshotContext) { NiuProfileSnapshotCodec.prefs(snapshotContext) }
    var snapshotGeneration by remember(model) { mutableStateOf(0) }
    var snapshotNotice by remember(model) { mutableStateOf<String?>(null) }
    var snapshotConfirm by remember(model) { mutableStateOf<String?>(null) }

    val independent by service.niuIndependentState.collectAsState()
    val locked = state.carLifeRunning || state.outputRunning || state.connecting ||
        independent.running || independent.pending
    val addressStatus by service.niuVehicleAddressStatus.collectAsState()
    var repairStage by remember(model) { mutableStateOf(0) }
    var repairParked by remember(model) { mutableStateOf(false) }
    val repairLocked = locked
    val repairBlocked = NiuWifiRepairGuidance.blockedReason(
        running = state.outputRunning || independent.running || independent.pending,
        connecting = state.connecting,
        carLifeRunning = state.carLifeRunning,
    )
    val parsedWidth = widthText.toIntOrNull()
    val parsedHeight = heightText.toIntOrNull()
    val sizeProblem = when {
        parsedWidth == null || parsedHeight == null -> "请输入宽度和高度。"
        else -> NiuResolutionRules.validationMessage(parsedWidth, parsedHeight)
    }
    val preview = draft.copy(
        width = parsedWidth ?: draft.width,
        height = parsedHeight ?: draft.height,
    )
    val validation = sizeProblem ?: preview.validationMessage(model)
    val effectiveFormat = draft.effectivePacketFormat
    val timestampOffsetFormat = effectiveFormat == NiuPacketFormat.TIMESTAMP
    val timestampCountdownFormat = effectiveFormat == NiuPacketFormat.TIMESTAMP_COUNTDOWN

    fun usePreset(next: NiuSettings, clearArea: Boolean = false) {
        draft = next
        widthText = next.width.toString()
        heightText = next.height.toString()
        resetArea = clearArea
        error = null
    }

    fun touched() {
        resetArea = false
        error = null
    }

    fun commit(): Boolean {
        if (locked || validation != null) return false
        val base = service.niuSettings(model)
        val next = base.copy(
            width = parsedWidth ?: base.width,
            height = parsedHeight ?: base.height,
            preset = draft.preset,
            fps = draft.fps,
            autoBitrate = draft.autoBitrate,
            fixedMbps = draft.fixedMbps,
            quality = draft.quality,
            gopSeconds = draft.gopSeconds,
            fragmentedWrite = draft.fragmentedWrite,
            fragmentDelayMs = draft.fragmentDelayMs,
            autoRefreshMs = draft.autoRefreshMs,
            refreshAfterMotion = draft.refreshAfterMotion,
            checksum = draft.checksum,
            spsLevel = draft.spsLevel,
            packetFormat = draft.packetFormat,
            dashboardInterop = draft.dashboardInterop,
            strictNavigation = draft.strictNavigation,
            heartbeatEnabled = draft.heartbeatEnabled,
            heartbeatIntervalSeconds = draft.heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds = draft.heartbeatTimeoutSeconds,
            idleHeartbeatEnabled = draft.idleHeartbeatEnabled,
            keyframeMergeEnabled = draft.effectiveKeyframeMerge,
            replyLogging = draft.replyLogging,
            sourceFrameRate = draft.sourceFrameRate,
            aspectCompensation = draft.aspectCompensation,
            nxStartupStrategy = draft.nxStartupStrategy,
            phoneHotspotLowBitrateAdaptive = draft.phoneHotspotLowBitrateAdaptive,
            dashboardHotspotCompatEnabled = draft.dashboardHotspotCompatEnabled,
            adaptiveFragmentPacing = draft.adaptiveFragmentPacing,
            autoReconnectOnStall = draft.autoReconnectOnStall,
            staticFlashSeconds = draft.staticFlashSeconds,
            frames = draft.frames,
            staticFlashStyle = draft.staticFlashStyle,
            staticGlowEnabled = draft.staticGlowEnabled,
            encodingStrategyEnabled = draft.encodingStrategyEnabled,
            activeDelayEnabled = draft.activeDelayEnabled,
            activeDelayTenths = draft.activeDelayTenths,
        )
        if (service.applyNiuSettings(model, next, resetDisplayArea = resetArea)) return true
        error = "当前无法保存小牛设置，请先停止投屏和 CarLife。"
        return false
    }

    SideEffect {
        actions.canSave = !locked && validation == null
        actions.save = { if (commit()) onSaved() }
    }

    if (actions.advanced) {
        Group("高级投屏选项") {
            Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    NiuLoc.tr("当前方式：") +
                        (if (preview.frames.efficientVideo) NiuLoc.tr("高效视频压缩") + " · " else "") +
                        NiuLoc.tr("主动延迟 ${if (preview.effectiveActiveDelayMillis > 0) niuActiveDelayLabel(preview.effectiveActiveDelayMillis / 100) else "关"} · ") +
                        NiuLoc.tr("自适应 ${if (preview.effectiveAdaptiveFragmentPacing) "开" else "关"} · ") +
                        NiuLoc.tr("静止刷新 ${niuStaticFlashIntervalLabel(preview.effectiveStaticFlashSeconds)}（${preview.staticFlashStyle.title}）· ") +
                        NiuLoc.tr("白圈 ${if (preview.effectiveStaticGlow) "开" else "关"} · ") +
                        NiuLoc.tr("编码策略 ${if (preview.effectiveEncodingStrategy) "开（SPS Level ${if (preview.effectiveSpsLevel == 22) "2.2" else "3.0"}）" else "关"} · ") +
                        NiuLoc.tr("卡顿重连 ${if (preview.effectiveAutoReconnectOnStall) "开" else "关"}"),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary,
                )
                NiuSwitchRow(
                    "主动延迟",
                    "默认关；延迟真实投屏画面 0.1–2.0 秒（初值 0.5 秒），导航提示会同步滞后；有界队列按时间保序，断连/停止清空。",
                    icon = SettingsSymbols.Clock,
                    accent = IconBlue,
                    checked = draft.activeDelayEnabled,
                    enabled = !locked,
                ) {
                    draft = draft.copy(activeDelayEnabled = it)
                    touched()
                }
                NiuDropdownRow(
                    label = "延迟时间",
                    value = niuActiveDelayLabel(draft.activeDelayTenths),
                    icon = SettingsSymbols.Clock,
                    accent = IconBlue,
                    options = niuActiveDelayTenthsRange.map { niuActiveDelayLabel(it) },
                    enabled = !locked && draft.activeDelayEnabled,
                    expanded = activeDelayExpanded,
                    setExpanded = { activeDelayExpanded = it },
                ) { index ->
                    draft = draft.copy(activeDelayTenths = niuActiveDelayTenthsRange.first + index)
                    activeDelayExpanded = false
                    touched()
                }
                NiuSwitchRow(
                    "逐片自适应间隔",
                    "适用于所有小牛 Wi-Fi 连接方式。按整帧体积分档调整间隔，用户逐片间隔为下限。",
                    icon = SettingsSymbols.Layers,
                    accent = IconTeal,
                    checked = draft.adaptiveFragmentPacing,
                    enabled = !locked,
                ) {
                    draft = draft.copy(adaptiveFragmentPacing = it)
                    touched()
                }
                NiuSwitchRow(
                    NiuLoc.tr("高效视频压缩"),
                    NiuLoc.tr("按画面变化调整码率和帧率，保留原始分辨率。关闭后使用原编码模式，下次投屏生效。"),
                    icon = SettingsSymbols.Speedometer,
                    accent = IconTeal,
                    checked = draft.frames.efficientVideo,
                    enabled = !locked,
                ) {
                    draft = draft.copy(frames = draft.frames.copy(efficientVideo = it))
                    touched()
                }
                NiuFrameControls(draft.frames, !locked, draft.dashboardCompatibility,
                    draft.connectionMode == NiuConnectionMode.PHONE_HOTSPOT) { frames ->
                    draft = draft.copy(frames = frames,
                        staticFlashSeconds = if (frames.sticker && !draft.frames.sticker && draft.staticFlashSeconds == 0)
                            5 else draft.staticFlashSeconds)
                    touched()
                }
                NiuDropdownRow(
                    label = "静止刷新间隔",
                    value = niuStaticFlashIntervalLabel(draft.staticFlashSeconds),
                    icon = SettingsSymbols.Wave,
                    accent = IconPurple,
                    options = niuStaticFlashIntervals.map { niuStaticFlashIntervalLabel(it) },
                    enabled = !locked,
                    expanded = staticFlashExpanded,
                    setExpanded = { staticFlashExpanded = it },
                ) { index ->
                    draft = draft.copy(staticFlashSeconds = niuStaticFlashIntervals[index])
                    staticFlashExpanded = false
                    touched()
                }
                NiuDropdownRow(
                    label = "静止刷新方式",
                    value = draft.staticFlashStyle.title,
                    icon = SettingsSymbols.Photo,
                    accent = IconTeal,
                    options = NiuStaticFlashStyle.entries.map { it.title },
                    enabled = !locked,
                    expanded = staticStyleExpanded,
                    setExpanded = { staticStyleExpanded = it },
                ) { index ->
                    draft = draft.copy(staticFlashStyle = NiuStaticFlashStyle.entries[index])
                    staticStyleExpanded = false
                    touched()
                }
                NiuSwitchRow(
                    "显示呼吸光圈（白圈）",
                    "默认关；仅呼吸/水波光影开启时绘制缓慢移动的白色光圈，关闭仍有光影但无白圈。",
                    icon = SettingsSymbols.Photo,
                    accent = IconTeal,
                    checked = draft.staticGlowEnabled,
                    enabled = !locked,
                ) {
                    draft = draft.copy(staticGlowEnabled = it)
                    touched()
                }
                NiuSwitchRow(
                    "1.5.44 编码策略",
                    "默认关；开启后按分辨率与帧率匹配 SPS Level 2.2/3.0，静止动画期间使用 60 秒长 GOP 抑制大 IDR，恢复运动立即请求关键帧。",
                    icon = SettingsSymbols.Film,
                    accent = IconIndigo,
                    checked = draft.encodingStrategyEnabled,
                    enabled = !locked,
                ) {
                    draft = draft.copy(encodingStrategyEnabled = it)
                    touched()
                }
                NiuSwitchRow(
                    "链路卡顿自动重连",
                    "适用于所有小牛 Wi-Fi 连接方式。链路卡顿或发送积压时自动重连。",
                    icon = SettingsSymbols.Refresh,
                    accent = IconOrange,
                    checked = draft.autoReconnectOnStall,
                    enabled = !locked,
                ) {
                    draft = draft.copy(autoReconnectOnStall = it)
                    touched()
                }
                Text(
                    "画面变化超过 18% 时重新计时，局部倒计时等小变化不会中断静止刷新。呼吸/水波为静止后的轻微持续重绘；暗场/黑场只发一帧并立即还原且强制关键帧；保留 BMS 与画面比例。主动延迟开启时暂停自动刷新、大变化刷新与静止动效，需手动刷新；修改下次启动生效，运行中不可改，按车型独立保存。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
        return
    }

    if (niuIndependentModelEligible(state.model)) {
        Group("小牛独立投屏") {
            Setting(
                SettingsSymbols.Monitor, IconTeal, "打开设置",
                subtitle = "切换来源、本机预览、导航/GPX 与语音"
            ) { onOpenIndependent() }
        }
    }
    Group {
        Column(Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(
                niuUiDetailSummary(preview, model, draft.resolvedSourceFps()),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Text(
                "标准档使用 Android 官方分片；分片格式、校验方式与 H.264 等级均可独立选择。",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            RawText(
                NiuLoc.template("CarLife 源帧率：{1}；小牛发送帧率 {2}，两者独立。",
                    NiuLoc.tr(draft.sourceFrameRateLabel), NiuLoc.tr(draft.fpsLabel)),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            if (locked) {
                Text("投屏或 CarLife 运行中不能修改。请先停止投屏并结束 CarLife。",
                    color = MaterialTheme.colorScheme.error,
                    style = MaterialTheme.typography.bodySmall)
            }
            validation?.let {
                Text(it, color = MaterialTheme.colorScheme.error,
                    style = MaterialTheme.typography.bodySmall)
            }
            error?.let {
                Text(it, color = MaterialTheme.colorScheme.error,
                    style = MaterialTheme.typography.bodySmall)
            }
        }
    }

    val wifiSnapshotSaved = remember(model, snapshotGeneration, draft.connectionMode) {
        NiuProfileSnapshotCodec.loadWifi(snapshotPrefs, model, draft.connectionMode) != null
    }
    Group("实测参数快照") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text("仅确认当前车型已在实车正常出图后保存本机快照；不含 IP、SSID、密码或设备标识，不跨车型/连接方式覆盖。恢复时保留当前网络与车辆身份，运行中不可修改。",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            snapshotNotice?.let {
                Text(it, style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary)
            }
            Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                TextButton(
                    enabled = !locked && validation == null,
                    onClick = { snapshotConfirm = "save" },
                ) { Text("保存实测参数") }
                TextButton(
                    enabled = !locked && validation == null && wifiSnapshotSaved,
                    onClick = { snapshotConfirm = "restore" },
                ) { Text("恢复实测参数") }
                TextButton(
                    enabled = !locked && wifiSnapshotSaved,
                    onClick = { snapshotConfirm = "clear" },
                ) { Text("清除实测参数") }
            }
        }
    }
    snapshotConfirm?.let { action ->
        val title = when (action) {
            "save" -> "保存实测参数"
            "restore" -> "恢复实测参数"
            else -> "清除实测参数"
        }
        val message = when (action) {
            "save" -> "确认当前车型已在实车正常出图后再保存本机快照？仅保存发送参数，不包含网络、身份或凭据。"
            "restore" -> "将用本机快照替换当前车型的发送参数，保留当前网络与车辆身份。"
            else -> "仅删除当前车型与连接方式的本机快照，不影响当前设置与恢复默认。"
        }
        androidx.compose.material3.AlertDialog(
            onDismissRequest = { snapshotConfirm = null },
            title = { Text(title) },
            text = { Text(message) },
            confirmButton = {
                TextButton(onClick = {
                    snapshotConfirm = null
                    val current = service.niuSettings(model)
                    val mode = current.connectionMode
                    when (action) {
                        "save" -> {
                            val ok = NiuProfileSnapshotCodec.saveWifi(
                                snapshotPrefs, model, mode, NiuProfileSnapshotCodec.snapshot(current),
                            )
                            snapshotNotice = if (ok) "已保存当前车型与连接方式的实测参数快照" else "保存失败：参数超出边界"
                            snapshotGeneration++
                        }
                        "restore" -> {
                            val restored = NiuProfileSnapshotCodec.loadWifi(snapshotPrefs, model, mode)
                                ?.let { NiuProfileSnapshotCodec.applyWifi(it, current) }
                            when {
                                restored == null -> snapshotNotice = "恢复失败：快照不存在、已损坏或不属于当前车型/连接方式"
                                service.applyNiuSettings(model, restored, resetDisplayArea = false) -> {
                                    draft = restored
                                    widthText = restored.width.toString()
                                    heightText = restored.height.toString()
                                    resetArea = false
                                    error = null
                                    snapshotNotice = "已恢复实测参数，保留当前网络与车辆身份"
                                }
                                else -> snapshotNotice = "当前无法恢复，请先停止投屏和 CarLife"
                            }
                        }
                        else -> {
                            NiuProfileSnapshotCodec.clearWifi(snapshotPrefs, model, mode)
                            snapshotNotice = "已清除当前车型与连接方式的实测参数快照"
                            snapshotGeneration++
                        }
                    }
                }) { Text("确认") }
            },
            dismissButton = {
                TextButton(onClick = { snapshotConfirm = null }) { Text("取消") }
            },
        )
    }
    Group("发送帧率") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            NiuDropdownRow(
                label = "发送帧率",
                value = draft.fpsLabel,
                icon = SettingsSymbols.Speedometer,
                accent = IconGreen,
                options = niuFrameRateOptions.map { niuFrameRateLabel(it) },
                enabled = !locked,
                expanded = fpsExpanded,
                setExpanded = { fpsExpanded = it },
            ) { index ->
                draft = draft.copy(fps = niuFrameRateOptions[index])
                fpsExpanded = false
                touched()
            }
            if (draft.fps == NIU_MAP_FPS) {
                Text("前台按定位速度调整发送间隔（170–500 ms）。无已有定位权限、后台或速度无效时为 500 ms，不保存位置。")
            }
        }
    }

    Group("仪表与分辨率") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            val standard = NiuSettings.defaultFor(model)
            val fxVideo = NiuSettings.niuFxProVideo(draft)
            val fxSelected = draft == fxVideo && parsedWidth == 800 && parsedHeight == 336
            NiuChoiceRow(
                title = "NiuFxPro 原版视频参数",
                subtitle = "800×336 · 15 FPS · 1 Mbps · 2 秒关键帧 · H.264 2.2 · 时间戳＋倒计数",
                selected = fxSelected,
                enabled = !locked,
                onClick = { usePreset(fxVideo) },
            )
            NiuChoiceRow(
                title = "标准/恢复默认 · ${standard.width}×${standard.height}",
                subtitle = if (niuDashboardHotspotCompatModel(model)) {
                    "重设为 ${standard.fpsLabel} / ${standard.fixedMbps} Mbps / ${standard.gopSeconds} 秒关键帧；仅此处清除已保存边距"
                } else {
                    "重设为 ${standard.fpsLabel} / ${standard.fixedMbps} Mbps / 1 秒关键帧 / 全屏；仅此处清除已保存边距"
                },
                selected = draft.preset == NiuPresetKind.STANDARD,
                enabled = !locked,
                onClick = { usePreset(NiuSettings.standardFor(model, draft), clearArea = true) },
            )
            if (model in niuNewSessionModels) {
                Text("建议尺寸，未实车验证；可继续在下方编辑宽度和高度。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            if (niuPhoneHotspotCompatibilityModel(model)) {
                Text("NX Pro 2025 / FX Pro 2025 / NXT Ultra 2025 / FXT Ultra 2025 新默认预设：手机 Wi-Fi（手机热点），800×336 · 60 FPS · 6 Mbps（源 60 FPS）；已保存的旧尺寸、旧连接方式与自定义会保留在下方。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary)
            }
            if (niuPhoneHotspotCaptureModel(model)) {
                Text(if (model == InstrumentModel.NIU_NX_HYPER)
                    "新默认：手机 Wi-Fi（手机热点）· 800×336 · 10 FPS · 1 Mbps · 源 30 FPS · GOP 3 秒 · 时间戳＋倒计数 CRC16 · 抓包启动（先 05/09 握手，再两次 05/07）。保留已保存的设置。"
                else
                    "新默认：手机 Wi-Fi（手机热点）· 800×336 · 10 FPS · 1 Mbps · 源 30 FPS · GOP 3 秒 · 时间戳＋倒计数 CRC16 · 抓包启动（两次 05/07，无 05/09）。保留已保存的设置。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary)
            } else if (model == InstrumentModel.NIU_U3_2026) {
                Text("新默认：仪表 Wi-Fi · 极清 · 60 FPS · 6 Mbps · 源 60 FPS · GOP 2 秒 · 逐片 1 ms 下限自适应 · 3 秒自动刷新 · 大变化后刷新默认关闭。保留已保存的设置。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary)
            }
            Text("标准预设", style = MaterialTheme.typography.titleSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            niuStandardSizes.forEach { size ->
                val (width, height) = size
                NiuChoiceRow(
                    title = if (size == niuWideSize) "800×260 · 宽屏仪表" else "${width}×${height}",
                    subtitle = if (niuUsesOfficialVideoDefaults(model)) {
                        val rate = if (draft.dynamicFps) "保留动态帧率" else "60 FPS"
                        "$rate · 固定 6 Mbps · 标准倒计数分片 · 保留已保存边距"
                    } else if (size == niuWideSize) {
                        "保留当前发送参数与已保存边距"
                    } else {
                        "Android 官方尺寸，未验证具体仪表；保留当前发送参数与已保存边距"
                    },
                    selected = !fxSelected && draft.preset == NiuPresetKind.CUSTOM &&
                        draft.width == width && draft.height == height,
                    enabled = !locked,
                    onClick = { usePreset(NiuSettings.standardSizeFor(model, width, height, draft)) },
                )
            }
            Text("自定义尺寸（偶数，240–1920，面积 ≤ 1920×1080；480×192 例外）",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = widthText,
                    onValueChange = { value ->
                        widthText = value.filter { it.isDigit() }.take(4)
                        draft = draft.copy(preset = NiuPresetKind.CUSTOM)
                        resetArea = false
                        error = null
                    },
                    label = { Text("宽度") },
                    singleLine = true,
                    enabled = !locked,
                    modifier = Modifier.weight(1f),
                )
                OutlinedTextField(
                    value = heightText,
                    onValueChange = { value ->
                        heightText = value.filter { it.isDigit() }.take(4)
                        draft = draft.copy(preset = NiuPresetKind.CUSTOM)
                        resetArea = false
                        error = null
                    },
                    label = { Text("高度") },
                    singleLine = true,
                    enabled = !locked,
                    modifier = Modifier.weight(1f),
                )
            }
            TextButton(
                onClick = { if (commit()) onSavedEditArea() },
                enabled = !locked && validation == null,
            ) {
                Text("保存并调整顶部留白")
            }
            Text("顶部留白按当前尺寸独立保存；修改分片格式或普通尺寸不会改变已保存的边距。",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }

    Group("画面比例补偿") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            NiuSwitchRow(
                "画面比例补偿",
                "修正仪表像素比例，例如 NXT Hyper 图标纵向拉伸。固定输出 ${preview.width}×${preview.height} 与分片协议不变，不裁剪画面。",
                icon = SettingsSymbols.Sliders,
                accent = IconTeal,
                checked = draft.aspectCompensation.enabled,
                enabled = !locked,
            ) {
                draft = draft.copy(
                    aspectCompensation = draft.aspectCompensation.copy(enabled = it),
                )
                touched()
            }
            NiuDropdownRow(
                label = "水平比例",
                value = "${draft.aspectCompensation.horizontalPercent}%",
                icon = SettingsSymbols.Width,
                accent = IconBlue,
                options = niuAspectPercentOptions.map { "$it%" },
                enabled = !locked && draft.aspectCompensation.enabled,
                expanded = aspectHorizontalExpanded,
                setExpanded = { aspectHorizontalExpanded = it },
            ) { index ->
                draft = draft.copy(
                    aspectCompensation = draft.aspectCompensation.copy(
                        horizontalPercent = niuAspectPercentOptions[index],
                    ),
                )
                aspectHorizontalExpanded = false
                touched()
            }
            NiuDropdownRow(
                label = "垂直比例",
                value = "${draft.aspectCompensation.verticalPercent}%",
                icon = SettingsSymbols.Height,
                accent = IconBlue,
                options = niuAspectPercentOptions.map { "$it%" },
                enabled = !locked && draft.aspectCompensation.enabled,
                expanded = aspectVerticalExpanded,
                setExpanded = { aspectVerticalExpanded = it },
            ) { index ->
                draft = draft.copy(
                    aspectCompensation = draft.aspectCompensation.copy(
                        verticalPercent = niuAspectPercentOptions[index],
                    ),
                )
                aspectVerticalExpanded = false
                touched()
            }
            RawText(
                NiuLoc.template("当前生效：{1}",
                    NiuLoc.tr(draft.aspectCompensation.effectiveSummary(preview.width, preview.height))),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.primary,
            )
            Text(
                "水平与垂直比例均可单独调整 50%–150%，步进 5%。修改后需重新启动 CarLife 或测试图生效，已保存边距继续生效。",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }

    Group("编码") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            NiuDropdownRow(
                label = "自动画质",
                value = draft.quality.title,
                icon = SettingsSymbols.Photo,
                accent = IconPurple,
                options = NiuQuality.entries.map { it.title },
                enabled = !locked && draft.autoBitrate,
                expanded = qualityExpanded,
                setExpanded = { qualityExpanded = it },
            ) { index ->
                draft = draft.copy(quality = NiuQuality.entries[index])
                qualityExpanded = false
                touched()
            }
            if (!draft.autoBitrate) {
                Text("画质仅在自动码率时生效。当前固定 ${draft.fixedMbps} Mbps。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            NiuSwitchRow("固定码率", "关闭后按 宽×高×帧率×画质 自动计算，400 kbps–6 Mbps",
                icon = SettingsSymbols.SignalBars, accent = IconOrange,
                checked = !draft.autoBitrate, enabled = !locked) { fixed ->
                draft = draft.copy(autoBitrate = !fixed)
                if (fixed && draft.fixedMbps !in niuFixedBitrateMbps) draft = draft.copy(fixedMbps = 6)
                touched()
            }
            NiuDropdownRow(
                label = "固定码率",
                value = "${draft.fixedMbps} Mbps",
                icon = SettingsSymbols.SignalBars,
                accent = IconOrange,
                options = niuFixedBitrateMbps.map { "$it Mbps" },
                enabled = !locked && !draft.autoBitrate,
                expanded = bitrateExpanded,
                setExpanded = { bitrateExpanded = it },
            ) { index ->
                draft = draft.copy(fixedMbps = niuFixedBitrateMbps[index])
                bitrateExpanded = false
                touched()
            }
            NiuDropdownRow(
                label = "关键帧间隔",
                value = "${draft.gopSeconds} 秒",
                icon = SettingsSymbols.Stopwatch,
                accent = IconBlue,
                options = niuGopSeconds.map { "$it 秒" },
                enabled = !locked,
                expanded = gopExpanded,
                setExpanded = { gopExpanded = it },
            ) { index ->
                draft = draft.copy(gopSeconds = niuGopSeconds[index])
                gopExpanded = false
                touched()
            }
            Text("关键帧间隔 1 / 2 / 3 / 5 秒会同步到设置存档、实测快照、编码器 GOP 与发送层补帧；默认值保持不变（NX Hyper / U3 Pro 默认 2 秒，其余旧模型默认 1 秒）。",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            NiuDropdownRow(
                label = "H.264 等级",
                value = niuSpsLevelLabel(draft.spsLevel),
                icon = SettingsSymbols.ShieldCheck,
                accent = IconIndigo,
                options = niuSpsLevels.map { niuSpsLevelLabel(it) },
                enabled = !locked,
                expanded = levelExpanded,
                setExpanded = { levelExpanded = it },
            ) { index ->
                draft = draft.copy(spsLevel = niuSpsLevels[index])
                levelExpanded = false
                touched()
            }
            Text("手动等级只改写输出 SPS 的 level_idc，用来兼容仪表的声明检查；不会改变编码器真实能力或码流内容。自动保留原 SPS。",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            if (model == InstrumentModel.NIU_FX_PRO_2025 && !draft.dashboardCompatibility) {
                NiuSwitchRow(
                    "关键帧合并发送（实验）",
                    "FX Pro 2025 手机热点自动合并，其他方式默认关闭。开启后每个 H.264 IDR 以 SPS/PPS+IDR 同一访问单元发送（仍按 4096 字节分片），跳过拆分与会话内去重；不影响编码器、分辨率、帧率、SPS 等级、GOP、心跳或其它协议默认。恢复默认会关闭；修改在下次启动投屏生效，不热改在途会话；写入设置不等于画面已显示。",
                    icon = SettingsSymbols.Film,
                    accent = IconPurple,
                    checked = draft.effectiveKeyframeMerge,
                    enabled = !locked && draft.connectionMode != NiuConnectionMode.PHONE_HOTSPOT,
                ) {
                    draft = draft.copy(keyframeMergeEnabled = it)
                    touched()
                }
                Text(
                    "本次策略：${if (draft.effectiveKeyframeMerge) "关键帧合并开启（SPS/PPS+IDR 同一访问单元，不拆分/不去重）" else "关键帧合并关闭（保持原参数集处理）"}；仅在下次投屏生效，写入不等于画面。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary,
                )
            }
        }
    }

    Group("手机热点低码率自适应") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp)) {
            NiuSwitchRow(
                "低码率自适应",
                "默认关；仅手机热点运行期生效：实际编码最高 1 Mbps、发送最高 15 FPS，依据近期写帧耗时/背压逐步降至约 5 FPS，稳定后缓慢恢复；不改用户保存参数或其他输出。",
                icon = SettingsSymbols.Speedometer,
                accent = IconOrange,
                checked = draft.phoneHotspotLowBitrateAdaptive,
                enabled = !locked,
            ) {
                draft = draft.copy(phoneHotspotLowBitrateAdaptive = it)
                touched()
            }
            Text(
                if (preview.phoneHotspotLowBitrateActive) "当前生效：手机热点低码率自适应（默认最高 1 Mbps / 15 FPS，压力下调至约 5 FPS）"
                else "当前未生效：仅手机热点且开启本开关时生效；不影响其它连接方式。",
                style = MaterialTheme.typography.bodySmall,
                color = if (preview.phoneHotspotLowBitrateActive) MaterialTheme.colorScheme.primary
                else MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }

    Group("分片与刷新") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            NiuDropdownRow(
                label = "分片格式",
                value = draft.effectivePacketFormat.title,
                icon = SettingsSymbols.Film,
                accent = IconPurple,
                options = niuPacketFormats.map { it.title },
                enabled = !locked && !draft.p2pTransmitActive && !draft.dashboardHotspotCompatActive,
                expanded = formatExpanded,
                setExpanded = { formatExpanded = it },
            ) { index ->
                draft = draft.copy(packetFormat = niuPacketFormats[index])
                formatExpanded = false
                touched()
            }
            Text("标准倒计数可用零校验或 CRC16。时间戳＋字节偏移无校验字段，时间戳＋倒计数固定使用 CRC16。",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            NiuDropdownRow(
                label = "分片校验",
                value = when {
                    timestampOffsetFormat -> "无校验字段"
                    timestampCountdownFormat -> "CRC16（固定）"
                    draft.effectiveChecksum -> "CRC16"
                    else -> "00 00"
                },
                icon = SettingsSymbols.ShieldCheck,
                accent = IconGreen,
                options = when {
                    timestampOffsetFormat -> listOf("无校验字段")
                    timestampCountdownFormat -> listOf("CRC16（固定）")
                    else -> listOf("CRC16", "00 00（零校验）")
                },
                enabled = !locked && !draft.p2pTransmitActive &&
                    draft.effectivePacketFormat == NiuPacketFormat.COUNTDOWN,
                expanded = checksumExpanded,
                setExpanded = { checksumExpanded = it },
            ) { index ->
                draft = if (draft.dashboardHotspotCompatActive) {
                    draft.copy(dashboardInterop = draft.dashboardInterop.effective.copy(crc16 = index == 0))
                } else draft.copy(checksum = index == 0)
                checksumExpanded = false
                touched()
            }
            Text(
                when {
                    draft.p2pTransmitActive -> "NX 风速 Pro 直连固定使用时间戳＋倒计数和 CRC16。"
                    draft.dashboardCompatibility -> "兼容 Wi-Fi 固定使用时间戳＋倒计数和 CRC16。"
                    draft.dashboardHotspotCompatActive -> "仪表 Wi-Fi 默认使用 00 00 零校验，可选择 CRC16。"
                    timestampOffsetFormat -> "时间戳＋字节偏移分片没有校验字段，因此该校验选项不可用；切回倒计数后仍保留之前保存的校验选择。"
                    timestampCountdownFormat -> "时间戳＋倒计数始终使用 CRC16，不能关闭；切回倒计数后仍保留之前保存的校验选择。"
                    else -> "CRC16 为 Android 官方默认；兼容需要 00 00 零校验的仪表。"
                },
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            NiuDropdownRow(
                label = "CarLife 源帧率",
                value = draft.sourceFrameRateLabel,
                icon = SettingsSymbols.Car,
                accent = IconBlue,
                options = NiuSourceFrameRate.entries.map { it.title },
                enabled = !locked,
                expanded = sourceExpanded,
                setExpanded = { sourceExpanded = it },
            ) { index ->
                draft = draft.copy(sourceFrameRate = NiuSourceFrameRate.entries[index])
                sourceExpanded = false
                touched()
            }
            Text("自动在启动 CarLife 时解析：固定输出 ≤30 FPS 用 30，否则用 60；动态输出按 60 解析。发送帧率与源帧率相互独立。",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            NiuSwitchRow("逐片发送", "每个 4096 字节分片单独发送，部分仪表固件更稳定",
                icon = SettingsSymbols.Layers, accent = IconBlue,
                checked = draft.fragmentedWrite, enabled = !locked) {
                draft = draft.copy(fragmentedWrite = it)
                touched()
            }
            NiuDropdownRow(
                label = "逐片发送间隔",
                value = niuFragmentDelayLabel(draft.fragmentDelayMs),
                icon = SettingsSymbols.Clock,
                accent = IconTeal,
                options = niuFragmentDelays.map { niuFragmentDelayLabel(it) },
                enabled = !locked && draft.fragmentedWrite,
                expanded = delayExpanded,
                setExpanded = { delayExpanded = it },
            ) { index ->
                draft = draft.copy(fragmentDelayMs = niuFragmentDelays[index])
                delayExpanded = false
                touched()
            }
            NiuDropdownRow(
                label = "自动刷新画面",
                value = niuAutoRefreshLabel(draft.autoRefreshMs),
                icon = SettingsSymbols.DoubleArrow,
                accent = IconIndigo,
                options = niuAutoRefreshOptions.map { niuAutoRefreshLabel(it) },
                enabled = !locked,
                expanded = refreshExpanded,
                setExpanded = { refreshExpanded = it },
            ) { index ->
                draft = draft.copy(autoRefreshMs = niuAutoRefreshOptions[index])
                refreshExpanded = false
                touched()
            }
            NiuSwitchRow("大变化后刷新画面", "默认关闭。开启后，拖动地图等大幅变化结束时请求一次新关键帧。",
                icon = SettingsSymbols.Wave, accent = IconTeal,
                checked = draft.refreshAfterMotion, enabled = !locked) {
                draft = draft.copy(refreshAfterMotion = it)
                touched()
            }
        }
    }

    if (model.usesNiu) {
        Group {
            Setting(SettingsSymbols.Sliders, IconBlue, "高级投屏选项",
                subtitle = "主动延迟、静止刷新、编码与重连") { actions.advanced = true }
        }
    }

            Group("仪表互通") {
        Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    val dashboard = draft.dashboardHotspotCompatActive
                    val interop = draft.dashboardInterop.effective
                    if (dashboard && !draft.dashboardCompatibility) {
                        NiuSwitchRow(
                            "仪表热点兼容模式",
                            "临时使用旧握手、零校验并关闭心跳和超时。关闭可恢复原设置，手动调参会退出兼容模式。",
                            icon = SettingsSymbols.ShieldCheck,
                            accent = IconBlue,
                            checked = draft.dashboardInterop.compatibility,
                            enabled = !locked,
                        ) {
                            draft = draft.copy(dashboardInterop = draft.dashboardInterop.copy(compatibility = it))
                            touched()
                        }
                    }
                    if (draft.p2pTransmitActive) {
                Text("NX 风速 Pro 2026 · Wi-Fi 直连启动策略",
                    style = MaterialTheme.typography.titleSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                NiuNxStartupStrategy.entries.forEach { strategy ->
                    NiuChoiceRow(
                        title = strategy.title,
                        subtitle = strategy.summary,
                        selected = draft.nxStartupStrategy == strategy,
                        enabled = !locked,
                        onClick = {
                            draft = draft.copy(nxStartupStrategy = strategy)
                            touched()
                        },
                    )
                }
                Text(
                    if (draft.nxCompatibleStartupActive) {
                        "当前生效：兼容启动（05/09→05/07，不等待 06/07；首帧后每 2 秒主动发送心跳，持续推流时也发送；30 秒无有效回包断开；明确拒绝/占用仍停止）。"
                    } else {
                        "当前生效：严格确认（仅 05/07，等待 06/07 seq0 状态 0；10 秒超时；首帧后每 2 秒主动心跳，30 秒无有效回包断开）。"
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary,
                )
                Text("仅作用于 NX 直连；修改在下次启动生效，运行中不可变更。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
            } else {
                NiuSwitchRow(
                    "导航启动确认（严格）",
                    if (draft.dashboardCompatibility)
                        "先发送 05/09，再发送两次 05/07。收到有效 06/07 确认并等待仪表就绪后，分开发送 SPS/PPS 和关键帧。"
                    else if (draft.connectionMode == NiuConnectionMode.PHONE_HOTSPOT)
                        "手机热点先发送 05/09 握手，再发送两次 05/07。收到有效 06/07 确认并等待仪表就绪后发送画面。"
                    else if (dashboard) "默认关闭。开启后等待仪表确认，10 秒超时。"
                    else "只发送 05/07，收到仪表 06/07 seq0 状态 0 后才允许发送视频；10 秒超时。旧档默认关闭。",
                    icon = SettingsSymbols.ShieldCheck,
                    accent = IconBlue,
                    checked = draft.effectiveStrictNavigation,
                    enabled = !locked && !draft.dashboardCompatibility && draft.connectionMode != NiuConnectionMode.PHONE_HOTSPOT,
                ) {
                        draft = if (dashboard) draft.copy(dashboardInterop = interop.copy(strict = it))
                            else draft.copy(strictNavigation = it)
                    touched()
                }
                if (!draft.dashboardCompatibility && draft.connectionMode != NiuConnectionMode.PHONE_HOTSPOT)
                    Text("关闭时保留原有 05/09 握手和 05/07 启动顺序；开启时不再先发 05/09。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                if (draft.dashboardCompatibility) {
                    Text("开启连接保活后，兼容 Wi-Fi 在首帧后每 3 秒发送心跳。断开后检查仪表状态，等待下一关键帧恢复。",
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.primary)
                } else if (draft.wifiDirect) {
                    Text("Wi-Fi 直连在首帧后每 2 秒主动发送心跳，连续 30 秒无有效回包断开。其他连接方式的心跳设置单独保留。",
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.primary)
                } else {
                    val phoneMode = draft.connectionMode == NiuConnectionMode.PHONE_HOTSPOT
                    NiuSwitchRow(
                        if (phoneMode) "空闲心跳" else "周期心跳",
                        if (phoneMode) "需开启「连接保活」。仅在写空闲超过 3 秒时补发 05/09。" else "按间隔发送 05/09 心跳。仪表 Wi-Fi 默认关闭。",
                        icon = SettingsSymbols.Heart,
                        accent = IconRed,
                        checked = draft.effectiveHeartbeatEnabled,
                        enabled = !locked && draft.connectionKeepAlive,
                    ) {
                            draft = if (dashboard) draft.copy(dashboardInterop = interop.copy(heartbeat = it))
                                else draft.copy(heartbeatEnabled = it)
                        touched()
                    }
                    if (!phoneMode) NiuDropdownRow(
                        label = "心跳发送间隔",
                            value = niuHeartbeatIntervalLabel(if (dashboard) interop.interval else draft.heartbeatIntervalSeconds),
                        icon = SettingsSymbols.Clock,
                        accent = IconTeal,
                        options = niuHeartbeatIntervals.map { niuHeartbeatIntervalLabel(it) },
                            enabled = !locked && (dashboard || draft.effectiveHeartbeatEnabled),
                        expanded = heartbeatExpanded,
                        setExpanded = { heartbeatExpanded = it },
                    ) { index ->
                            draft = if (dashboard) draft.copy(dashboardInterop = interop.copy(interval = niuHeartbeatIntervals[index]))
                                else draft.copy(heartbeatIntervalSeconds = niuHeartbeatIntervals[index])
                        heartbeatExpanded = false
                        touched()
                    }
                    if (phoneMode) {
                        NiuSwitchRow(
                            "仪表心跳超时检测", "8 秒未收到有效 06/09 时断开，不主动发送心跳。",
                            icon = SettingsSymbols.Stopwatch, accent = IconOrange,
                            checked = draft.effectiveHeartbeatTimeoutSeconds > 0, enabled = !locked && draft.connectionKeepAlive,
                        ) {
                            draft = draft.copy(heartbeatTimeoutSeconds = if (it) 10 else 0)
                            touched()
                        }
                    } else {
                        NiuDropdownRow(
                            label = "心跳超时检测",
                                value = niuHeartbeatTimeoutLabel(draft.effectiveHeartbeatTimeoutSeconds),
                            icon = SettingsSymbols.Stopwatch,
                            accent = IconOrange,
                            options = niuHeartbeatTimeouts.map { niuHeartbeatTimeoutLabel(it) },
                            enabled = !locked,
                            expanded = timeoutExpanded,
                            setExpanded = { timeoutExpanded = it },
                        ) { index ->
                                draft = if (dashboard) draft.copy(dashboardInterop = interop.copy(timeout = niuHeartbeatTimeouts[index]))
                                    else draft.copy(heartbeatTimeoutSeconds = niuHeartbeatTimeouts[index])
                            timeoutExpanded = false
                            touched()
                        }
                        NiuSwitchRow(
                            "空闲心跳（兼容）",
                                "周期心跳开启时生效。写空闲超过 3 秒补发心跳，读空闲超过 10 秒判定超时。",
                            icon = SettingsSymbols.Heart,
                            accent = IconOrange,
                                checked = if (dashboard) interop.idle else draft.idleHeartbeatEnabled && draft.effectiveHeartbeatEnabled,
                                enabled = !locked && (dashboard || draft.effectiveHeartbeatEnabled),
                        ) {
                                draft = if (dashboard) draft.copy(dashboardInterop = interop.copy(idle = it))
                                    else draft.copy(idleHeartbeatEnabled = it)
                            touched()
                        }
                        Text("空闲心跳（兼容）：${niuIdleHeartbeatEffectiveLabel(draft.effectiveHeartbeatEnabled, draft.effectiveIdleHeartbeatEnabled)}；不改变周期心跳开关及间隔。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Text("周期心跳只指出站 05/09。入站超时检测与仪表回包日志始终按下方设置生效。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
            }
            NiuSwitchRow(
                "仪表回包日志",
                "在现有可导出日志中记录回包类型、状态、长度、CRC、耗时与脱敏分类统计；不记录载荷、SSID、SN、密钥或原包",
                icon = SettingsSymbols.Document,
                accent = IconBlue,
                    checked = draft.effectiveReplyLogging,
                enabled = !locked,
            ) {
                    draft = if (dashboard) draft.copy(dashboardInterop = draft.dashboardInterop.copy(logging = it))
                        else draft.copy(replyLogging = it)
                touched()
            }
        }
    }

    Group("仪表 Wi-Fi 修复（手动）") {
        Column(Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(
                "可手动重新连接，或在停车后通过蓝牙重启仪表（实验）。需要当前车辆授权和明确的总线类型。",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            if (repairBlocked != null) {
                Text(repairBlocked, style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.error)
            }
            OutlinedButton(
                enabled = !repairLocked,
                onClick = {
                    repairParked = false
                    repairStage = 1
                },
            ) { Text(NiuWifiRepairGuidance.ENTRY_TITLE) }
            Text("仅停车并停止投屏/CarLife 后可查看；需要二次确认车辆已安全停车，不会自动重试或重启。",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
    if (repairStage == 3 && repairParked) {
        DashboardRestartDialog(service, model) {
            repairParked = false
            repairStage = 0
        }
    }
    if (repairStage == 1) {
        AlertDialog(
            onDismissRequest = { repairStage = 0 },
            title = { RawText(NiuLoc.tr(NiuWifiRepairGuidance.ENTRY_TITLE) + NiuLoc.tr(" · 二次确认")) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(NiuWifiRepairGuidance.CONFIRM_MESSAGE)
                    repairBlocked?.let {
                        Text(it, style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.error)
                    }
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(
                            checked = repairParked,
                            enabled = !repairLocked,
                            onCheckedChange = { repairParked = it },
                        )
                        Spacer(Modifier.width(4.dp))
                        Text("我已确认车辆安全停车，且投屏/CarLife 已停止",
                            style = MaterialTheme.typography.bodySmall)
                    }
                }
            },
            confirmButton = {
                TextButton(
                    enabled = repairParked && !repairLocked && repairBlocked == null,
                    onClick = { repairStage = 2 },
                ) { Text("查看修复选项") }
            },
            dismissButton = {
                TextButton(onClick = { repairStage = 0 }) { Text("取消") }
            },
        )
    }
    if (repairStage == 2) {
        NiuSettingsScreen(
            onDismissRequest = { repairStage = 0 },
            title = { Text(NiuWifiRepairGuidance.ENTRY_TITLE) },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(NiuWifiRepairGuidance.SAFETY_NOTE,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                    OutlinedButton(enabled = repairParked && !repairLocked, onClick = { repairStage = 3 }) {
                        Text("蓝牙重启仪表（实验）")
                    }
                    NiuWifiRepairGuidance.MANUAL_STEPS.forEach { Text(it) }
                    OutlinedButton(onClick = {
                        runCatching {
                            snapshotContext.startActivity(
                                android.content.Intent(android.provider.Settings.ACTION_WIFI_SETTINGS),
                            )
                        }.onFailure {
                            runCatching {
                                snapshotContext.startActivity(
                                    android.content.Intent(android.provider.Settings.ACTION_WIRELESS_SETTINGS),
                                )
                            }
                        }
                    }) { Text("打开系统 Wi-Fi 设置") }
                if (draft.connectionMode == NiuConnectionMode.PHONE_HOTSPOT) {
                        OutlinedButton(
                            enabled = !repairLocked && !addressStatus.busy,
                            onClick = { service.requestNiuVehicleAddressForUi() },
                        ) { Text(if (addressStatus.busy) "正在重新查找…" else "重新查找仪表 IP") }
                        if (addressStatus.message.isNotBlank()) {
                            Text(addressStatus.message,
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                    OutlinedButton(
                        enabled = !repairLocked,
                        onClick = {
                            repairStage = 0
                            onOpenNetwork()
                        },
                    ) { Text("打开 Wi-Fi 预设 / 重连") }
                }
            },
        )
    }

    Group {
        Column(Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            RawText(NiuLoc.template("传输：TCP 11119 · 4096 字节分片 · {1}", NiuLoc.tr(
                when {
                    timestampOffsetFormat -> "时间戳＋字节偏移（无校验字段）"
                    timestampCountdownFormat -> "时间戳＋倒计数（CRC16 固定）"
                    draft.effectiveChecksum -> "倒计数（CRC16）"
                    else -> "倒计数（00 00）"
                }
            )),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            Text("修改尺寸/帧率/码率后需重新启动 CarLife 或测试图生效；实际 FPS 取决于手机和仪表。若画面长时间变糊，先刷新画面，再调整码率或自动刷新。",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

@Composable
private fun NiuSharedNetworkRow(
    label: String = "网络",
    value: String,
    enabled: Boolean,
    rawValue: Boolean = false,
    onClick: () -> Unit,
) {
    Row(
        Modifier.fillMaxWidth().clickable(enabled = enabled, onClick = onClick)
            .padding(vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text(label, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
        if (rawValue) RawText(value, style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant)
        else Text(value, style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant)
        Text("›", style = MaterialTheme.typography.titleMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun NiuNetworkModeRow(
    icon: ImageVector,
    title: String,
    subtitle: String,
    selected: Boolean,
    enabled: Boolean,
    onClick: () -> Unit,
    rawSubtitle: Boolean = false,
) {
    val colors = MaterialTheme.colorScheme
    Row(
        Modifier.fillMaxWidth()
            .clickable(enabled = enabled, onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        NiuSettingIcon(icon, IconBlue, enabled)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(
                title,
                style = MaterialTheme.typography.bodyLarge,
                color = if (enabled) colors.onSurface else colors.onSurfaceVariant,
            )
            if (subtitle.isNotBlank()) {
                if (rawSubtitle) RawText(
                    subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = colors.onSurfaceVariant,
                ) else Text(
                    subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = colors.onSurfaceVariant,
                )
            }
        }
        if (selected) {
            Icon(
                Icons.Outlined.Check,
                contentDescription = NiuLoc.tr("已选择"),
                modifier = Modifier.size(20.dp),
                tint = colors.primary,
            )
        }
    }
}

@Composable
private fun NiuChoiceRow(
    title: String,
    subtitle: String,
    selected: Boolean,
    enabled: Boolean,
    onClick: () -> Unit,
) {
    TextButton(onClick = onClick, enabled = enabled, modifier = Modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Icon(
                Icons.Outlined.Check,
                contentDescription = if (selected) NiuLoc.tr("已选择") else null,
                modifier = Modifier.size(18.dp),
                tint = if (selected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.surfaceVariant,
            )
            Column(Modifier.weight(1f)) {
                Text(title, fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal)
                Text(subtitle, style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

@Composable
internal fun NiuSettingIcon(icon: ImageVector, accent: Color, enabled: Boolean) {
    val colors = MaterialTheme.colorScheme
    Box(
        Modifier.size(29.dp).background(
            if (enabled) accent else colors.surfaceVariant,
            RoundedCornerShape(7.dp),
        ),
        contentAlignment = Alignment.Center,
    ) {
        Icon(
            icon,
            contentDescription = null,
            modifier = Modifier.size(18.dp),
            tint = if (enabled) Color.White else colors.onSurfaceVariant,
        )
    }
}

@Composable
private fun NiuSwitchRow(
    title: String,
    subtitle: String,
    icon: ImageVector,
    accent: Color,
    checked: Boolean,
    enabled: Boolean,
    onChange: (Boolean) -> Unit,
) {
    Row(Modifier.fillMaxWidth().padding(horizontal = 2.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically) {
        NiuSettingIcon(icon, accent, enabled)
        Spacer(Modifier.width(10.dp))
        Column(Modifier.weight(1f)) {
            Text(title)
            Text(subtitle, style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Spacer(Modifier.width(8.dp))
        Switch(checked = checked, onCheckedChange = onChange, enabled = enabled)
    }
}

@Composable
private fun NiuDropdownRow(
    label: String,
    value: String,
    icon: ImageVector,
    accent: Color,
    options: List<String>,
    enabled: Boolean,
    expanded: Boolean,
    setExpanded: (Boolean) -> Unit,
    onSelect: (Int) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    Row(Modifier.fillMaxWidth().padding(horizontal = 2.dp, vertical = 2.dp),
        verticalAlignment = Alignment.CenterVertically) {
        NiuSettingIcon(icon, accent, enabled)
        Spacer(Modifier.width(10.dp))
        Text(label, Modifier.weight(1f))
        Spacer(Modifier.width(6.dp))
        Box {
            OutlinedButton(
                onClick = { setExpanded(true) },
                enabled = enabled,
                contentPadding = PaddingValues(horizontal = 10.dp, vertical = 6.dp),
            ) { Text(value) }
            DropdownMenu(expanded, { setExpanded(false) }) {
                options.forEachIndexed { index, option ->
                    DropdownMenuItem(
                        text = { Text(option) },
                        onClick = { onSelect(index) },
                        leadingIcon = {
                            if (option == value) Icon(Icons.Outlined.Check, "当前值")
                            else Spacer(Modifier.width(18.dp))
                        },
                    )
                }
            }
        }
    }
}

@Composable
private fun NiuFrameControls(value: NiuFrameOptions, editable: Boolean, ap: Boolean, hotspot: Boolean,
                             change: (NiuFrameOptions) -> Unit) {
    val latency = value.latency(ap, hotspot)
    val protection = value.resolved(latency)
    fun save(tuning: NiuLatencyOptions) {
        change(if (ap) value.copy(dashboard = tuning) else value.copy(phone = tuning))
    }
    fun setProtection(updated: NiuFrameOptions) {
        if (latency == null) {
            // Resolve old per-model values once before changing ordinary Wi-Fi.
            change(updated.copy(dashboard = value.latency(true, false), phone = value.latency(false, true)))
        } else {
            save(latency.copy(enabled = updated.enabled, trigger = updated.trigger,
                target = updated.target, retries = updated.retries))
        }
    }
    val context = LocalContext.current.applicationContext
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var present by remember { mutableStateOf(NiuStickerStore.exists(context)) }
    var notice by remember { mutableStateOf("") }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null && editable && !busy) {
            busy = true
            scope.launch {
                try {
                    withContext(Dispatchers.IO) { NiuStickerStore.importMedia(context, uri) }
                    present = true
                    notice = "已导入本机图案"
                } catch (e: Exception) {
                    if (e is CancellationException) throw e
                    notice = "导入失败，请选择透明 PNG 或 5 秒内的绿幕视频"
                } finally { busy = false }
            }
        }
    }
    NiuSwitchRow("大帧动态压缩", "超限时尝试重编当前帧。目标大小无法保证，重编可能增加延迟。",
        icon = SettingsSymbols.Sliders, accent = IconTeal, checked = protection.enabled, enabled = editable) {
        setProtection(protection.copy(enabled = it))
    }
    if (protection.enabled) {
        NiuFrameChoice("触发阈值", protection.trigger, NiuFrameOptions.triggers, " KiB", editable) {
            setProtection(protection.copy(trigger = it, target = minOf(it, protection.target)))
        }
        NiuFrameChoice("压缩后目标", protection.target, NiuFrameOptions.targets.filter { it <= protection.trigger }, " KiB", editable) {
            setProtection(protection.copy(target = it))
        }
        NiuFrameChoice("最大重编码次数", protection.retries, listOf(1, 2), " 次", editable) {
            setProtection(protection.copy(retries = it))
        }
    }
    if (latency != null) {
        NiuSwitchRow("动态码率和帧率", "连续写入过慢时降档，稳定后逐步恢复。",
            icon = SettingsSymbols.Sliders, accent = IconTeal, checked = latency.adaptive, enabled = editable) {
            save(latency.copy(adaptive = it))
        }
        NiuSwitchRow("减少重复关键帧", "合并短时间内的自动刷新，保留手动刷新和断线恢复。",
            icon = SettingsSymbols.Wave, accent = IconBlue, checked = latency.coalesce, enabled = editable) {
            save(latency.copy(coalesce = it))
        }
        NiuSwitchRow("优先最新画面", "减少编码前的排队。开启主动延迟时暂停。",
            icon = SettingsSymbols.Clock, accent = IconPurple, checked = latency.latest, enabled = editable) {
            save(latency.copy(latest = it))
        }
        NiuSwitchRow("连接保活",
            if (ap) "启用 TCP 保活和 3 秒周期心跳。关闭后仪表热点可能休眠。"
            else "启用 TCP 保活，空闲心跳沿用原设置。关闭后暂停心跳及其超时检测。",
            icon = SettingsSymbols.Heart, accent = IconRed, checked = latency.keepAlive, enabled = editable) {
            save(latency.copy(keepAlive = it))
        }
    }
    NiuSwitchRow("自定义弹跳图案", "静止刷新时优先使用本机素材，未导入时使用呼吸光影。关闭静止刷新或启用主动延迟时暂停。",
        icon = SettingsSymbols.Photo, accent = IconPurple, checked = value.sticker, enabled = editable) {
        change(value.copy(sticker = it))
    }
    if (value.sticker) {
        TextButton(enabled = editable && !busy, onClick = { picker.launch(arrayOf("image/png", "video/*")) }) {
            Text(if (busy) "正在处理图案…" else if (present) "更换图案" else "导入 PNG 或 5 秒内绿幕视频")
        }
        if (notice.isNotEmpty()) Text(notice, style = MaterialTheme.typography.bodySmall)
        if (present) TextButton(enabled = editable && !busy, onClick = {
            NiuStickerStore.delete(context)
            present = false
            notice = "已删除本机图案"
        }) { Text("删除本机图案", color = MaterialTheme.colorScheme.error) }
        NiuFrameChoice("图案大小", value.size, NiuFrameOptions.sizes, "%", editable) { change(value.copy(size = it)) }
        NiuFrameChoice("反弹速度", value.speed, NiuFrameOptions.speeds, " 像素/秒", editable) { change(value.copy(speed = it)) }
    }
}

@Composable
private fun NiuFrameChoice(label: String, value: Int, choices: List<Int>, unit: String,
                           editable: Boolean, change: (Int) -> Unit) {
    var open by remember(label) { mutableStateOf(false) }
    NiuDropdownRow(label, "$value$unit", SettingsSymbols.Sliders, IconTeal, choices.map { "$it$unit" },
        editable, open, { open = it }) { index ->
        open = false
        change(choices[index])
    }
}
