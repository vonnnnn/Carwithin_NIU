package com.example.carwithin

import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.key
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.IntOffset
import kotlin.math.roundToInt
import androidx.compose.ui.platform.LocalContext
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp

/** Shared manual Wi-Fi list editor. New draft and saved-row edit draft are fully independent. */
@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
internal fun NiuSharedNetworkEditorDialog(
    service: ProjectionService,
    model: InstrumentModel,
    mode: NiuConnectionMode,
    tempProfile: NiuJoinProfile? = null,
    initialName: String = "",
    onDismiss: () -> Unit,
    onUsed: () -> Unit,
) {
    var version by remember { mutableStateOf(0) }
    val shared = remember(version, model) { service.niuSharedNetworks() }
    var newName by remember { mutableStateOf(initialName) }
    var newPassword by remember { mutableStateOf("") }
    var newOpen by remember { mutableStateOf(false) }
    var newReveal by remember { mutableStateOf(false) }
    var status by remember { mutableStateOf("") }
    var editing by remember { mutableStateOf<NiuJoinProfile?>(null) }
    var editName by remember { mutableStateOf("") }
    var editPassword by remember { mutableStateOf("") }
    var editOpen by remember { mutableStateOf(false) }
    var editReveal by remember { mutableStateOf(false) }
    var deleteTarget by remember { mutableStateOf<String?>(null) }
    val hotspotNeedsWpa2 = mode == NiuConnectionMode.PHONE_HOTSPOT

    val context = LocalContext.current
    var scanning by remember { mutableStateOf(false) }
    val hotspotNames = remember(version, model) { runCatching { service.niuJoinStore.hotspotNames() }.getOrDefault(emptySet()) }
    val selected = remember(service, version, model, mode) {
        service.niuSelectedNetworkSsid(model, mode)
    }
    val canUse = mode != NiuConnectionMode.WIFI_DIRECT_P2P
    DisposableEffect(service) {
        service.setNiuPresetEditing(true)
        onDispose { service.setNiuPresetEditing(false) }
    }
    val owner = androidx.lifecycle.compose.LocalLifecycleOwner.current
    DisposableEffect(owner) {
        val observer = androidx.lifecycle.LifecycleEventObserver { _, event ->
            if (event == androidx.lifecycle.Lifecycle.Event.ON_PAUSE) {
                editReveal = false
                newReveal = false
            }
        }
        owner.lifecycle.addObserver(observer)
        onDispose { owner.lifecycle.removeObserver(observer) }
    }
    fun fail(message: String) { status = message }
    fun saveNew() {
        if (lockedForEditor(service, model)) return
        if (newOpen && hotspotNeedsWpa2) {
            fail("手机热点需要 WPA2 密码，开放网络不能用于手机热点。")
            return
        }
        when (service.saveNiuSharedNetwork(newName, newPassword, newOpen, createdAsHotspot = hotspotNeedsWpa2)) {
            NiuJoinStore.SharedSaveResult.SAVED -> {
                version++
                newName = ""; newPassword = ""; newOpen = false; newReveal = false
                status = "已新建并加入共用清单；未发送配网信息。"
            }
            NiuJoinStore.SharedSaveResult.DUPLICATE -> fail("同名网络已存在，请在下方已保存清单中编辑，未覆盖原密码。")
            NiuJoinStore.SharedSaveResult.INVALID -> fail("名称需 1–32 字节；受保护网络需 8–63 位可打印 ASCII 密码。")
            NiuJoinStore.SharedSaveResult.FAILED -> fail("无法保存网络，请重试。")
        }
    }
    fun beginEdit(profile: NiuJoinProfile) {
        if (lockedForEditor(service, model)) return
        editing = profile
        editName = profile.name
        editPassword = profile.password
        editOpen = profile.password.isEmpty()
        editReveal = false
        status = ""
    }
    fun saveEdit() {
        if (lockedForEditor(service, model)) return
        val current = editing ?: return
        if (editOpen && hotspotNeedsWpa2) {
            fail("手机热点需要 WPA2 密码，开放网络不能用于手机热点。")
            return
        }
        when (service.saveNiuSharedNetwork(editName, editPassword, editOpen, updating = current.name)) {
            NiuJoinStore.SharedSaveResult.SAVED -> {
                version++
                editing = null; editName = ""; editPassword = ""; editOpen = false; editReveal = false
                status = "已保存修改；同一记录的其它模式会读取最新密码。"
            }
            NiuJoinStore.SharedSaveResult.DUPLICATE -> fail("同名网络已存在，请更换名称。")
            NiuJoinStore.SharedSaveResult.INVALID -> fail("名称需 1–32 字节；受保护网络需 8–63 位可打印 ASCII 密码。")
            NiuJoinStore.SharedSaveResult.FAILED -> fail("无法保存修改，请重试。")
        }
    }
    fun use(profile: NiuJoinProfile) {
        if (lockedForEditor(service, model)) return
        if (profile.password.isEmpty() && hotspotNeedsWpa2) {
            fail("该记录是开放网络，手机热点需要 WPA2 密码，不能使用；请编辑为其设置密码或另选记录。")
            return
        }
        if (service.useNiuSharedNetwork(model, mode, profile)) {
            status = "已使用「${profile.name}」到当前模式；仅保存选择，未发送配网信息。"
            onUsed()
        } else fail("无法使用该网络，请检查当前模式与密码后重试。")
    }

    if (scanning) {
        InstrumentQrDialog(useLabel = if (canUse) "保存并选用" else "填入 Wi-Fi 预设", onUseWifi = { qr ->
            scanning = false
            val profile = NiuJoinProfile(qr.ssid, qr.password)
            val existing = shared.firstOrNull { it.name == qr.ssid }
            when {
                lockedForEditor(service, model) -> fail("投屏期间不能修改网络。")
                !canUse -> { newName = qr.ssid; newPassword = qr.password; newOpen = false; newReveal = false }
                !profile.valid() || qr.password.isEmpty() -> fail("二维码缺少可用的 WPA2 密码，请手动填写。")
                existing != null && existing.password != qr.password -> fail("同名网络密码不同，请长按已保存记录核对后修改。")
                existing != null -> use(existing)
                else -> {
                    if (service.saveNiuSharedNetwork(qr.ssid, qr.password, false, createdAsHotspot = hotspotNeedsWpa2)
                        == NiuJoinStore.SharedSaveResult.SAVED) {
                        version++
                        use(profile)
                    } else fail("未能保存网络，请检查名称与密码。")
                }
            }
        }) { scanning = false }
        return
    }
    NiuSettingsScreen(
        onDismissRequest = onDismiss,
        title = { Text("Wi-Fi 管理") },
        text = {
            Column(
                Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                if (editing == null) {
                    TextButton(onClick = { scanning = true }, enabled = !lockedForEditor(service, model)) {
                        Text("扫描 Wi-Fi 二维码")
                    }
                    if (hotspotNeedsWpa2 && tempProfile != null) {
                        Text("系统临时热点（只读）：${tempProfile.name} · 密码由系统提供，仅本次内存保留，不保存、不加入共用清单。",
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.primary)
                    }
                    TextButton(onClick = { context.startActivity(android.content.Intent(android.provider.Settings.ACTION_WIFI_SETTINGS)) }) { Text("打开系统设置") }
                    Text("新建网络", style = MaterialTheme.typography.titleSmall)
                    OutlinedTextField(newName, { newName = it; status = "" }, Modifier.fillMaxWidth(),
                        label = { Text("Wi-Fi 名称") }, singleLine = true)
                    OutlinedTextField(newPassword, { newPassword = it; status = "" }, Modifier.fillMaxWidth(),
                        label = { Text(if (newOpen) "密码（开放网络无需密码）" else "密码") }, singleLine = true,
                        enabled = !newOpen, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                        visualTransformation = if (newReveal) VisualTransformation.None else PasswordVisualTransformation(),
                        trailingIcon = {
                            TextButton(onClick = { newReveal = !newReveal }, enabled = !newOpen) {
                                Text(if (newReveal) "隐藏" else "显示")
                            }
                        })
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Text("开放网络", Modifier.weight(1f))
                        Switch(checked = newOpen,
                            enabled = !hotspotNeedsWpa2,
                            onCheckedChange = { newOpen = it; if (it) newPassword = ""; status = "" })
                    }
                    if (hotspotNeedsWpa2) Text("手机热点需要 WPA2 密码，不支持开放网络。",
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                    OutlinedButton(onClick = { saveNew() }, enabled = !lockedForEditor(service, model)) { Text("新建") }
                }
                if (status.isNotEmpty()) Text(status, style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.primary)

                editing?.let { current ->
                    Text("编辑已保存「${current.name}」", style = MaterialTheme.typography.titleSmall)
                    OutlinedTextField(editName, { editName = it; status = "" }, Modifier.fillMaxWidth(),
                        label = { Text("Wi-Fi 名称") }, singleLine = true)
                    OutlinedTextField(editPassword, { editPassword = it; status = "" }, Modifier.fillMaxWidth(),
                        label = { Text(if (editOpen) "密码（开放网络无需密码）" else "密码") }, singleLine = true,
                        enabled = !editOpen, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                        visualTransformation = if (editReveal) VisualTransformation.None else PasswordVisualTransformation(),
                        trailingIcon = {
                            TextButton(onClick = { editReveal = !editReveal }, enabled = !editOpen) {
                                Text(if (editReveal) "隐藏" else "显示")
                            }
                        })
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Text("开放网络", Modifier.weight(1f))
                        Switch(checked = editOpen, enabled = !hotspotNeedsWpa2,
                            onCheckedChange = { editOpen = it; if (it) editPassword = ""; status = "" })
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                        TextButton(onClick = { saveEdit() }) { Text("保存修改") }
                        TextButton(onClick = {
                            editing = null; editName = ""; editPassword = ""; editOpen = false; editReveal = false; status = ""
                        }) { Text("取消编辑") }
                    }
                }

                if (editing == null) {
                    Text("已保存", style = MaterialTheme.typography.titleSmall)
                    if (shared.isEmpty()) Text("暂无已保存网络", style = MaterialTheme.typography.bodySmall)
                    else Text(if (canUse) "轻点选中，长按编辑，左滑可编辑或删除。"
                        else "直连请扫描仪表。长按编辑，左滑可编辑或删除。", style = MaterialTheme.typography.bodySmall)
                    shared.forEach { profile ->
                        key(profile.name) {
                            SavedNetworkRow(
                                profile, profile.name in hotspotNames, selected == profile.name,
                                enabled = !lockedForEditor(service, model),
                                select = { if (canUse) use(profile) else fail("Wi-Fi 直连请扫描并选择仪表。") },
                                edit = { beginEdit(profile) }, delete = { deleteTarget = profile.name },
                            )
                        }
                    }
                }
            }
        },
    )
    deleteTarget?.let { target ->
        AlertDialog(
            onDismissRequest = { deleteTarget = null },
            title = { Text("删除已保存网络？") },
            text = { Text("确认删除「$target」？仅删除该共用记录及对应模式绑定，不影响其他网络。") },
            confirmButton = {
                TextButton(onClick = {
                    val ok = !lockedForEditor(service, model) && service.deleteNiuSharedNetwork(target)
                    if (editing?.name == target) { editing = null; editPassword = ""; editReveal = false }
                    if (ok) { version++; status = "已删除「$target」及其对应模式绑定。" } else fail("删除失败，请重试。")
                    deleteTarget = null
                }) { Text("删除") }
            },
            dismissButton = { TextButton(onClick = { deleteTarget = null }) { Text("取消") } },
        )
    }
}

private fun lockedForEditor(service: ProjectionService, model: InstrumentModel): Boolean {
    val state = service.state.value
    val independent = service.niuIndependentState.value
    return state.model != model || state.carLifeRunning || state.outputRunning || state.connecting ||
        independent.running || independent.pending
}

@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
private fun SavedNetworkRow(
    profile: NiuJoinProfile, hotspot: Boolean, selected: Boolean, enabled: Boolean,
    select: () -> Unit, edit: () -> Unit, delete: () -> Unit,
) {
    NiuSwipeActions(enabled, edit, delete) { modifier, close ->
        Row(modifier.combinedClickable(enabled = enabled, onLongClickLabel = "编辑", onLongClick = edit,
                onClick = { if (!close()) select() })
            .heightIn(min = 48.dp).padding(vertical = 5.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            NiuSettingIcon(if (hotspot) SettingsSymbols.PhoneHotspot else SettingsSymbols.Wifi, IconBlue, enabled)
            Column(Modifier.weight(1f)) {
                Text(profile.name, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(if (profile.password.isEmpty()) "开放网络" else "•••••••• · WPA2",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            if (selected) Text("✓", color = MaterialTheme.colorScheme.primary)
        }
    }
}

@Composable
internal fun NiuSwipeActions(
    enabled: Boolean, edit: () -> Unit, delete: () -> Unit, share: (() -> Unit)? = null,
    content: @Composable (Modifier, () -> Boolean) -> Unit,
) {
    val width = with(LocalDensity.current) { (if (share == null) 128.dp else 192.dp).toPx() }
    var shift by remember(width, enabled) { mutableStateOf(0f) }
    fun close(): Boolean {
        val open = shift != 0f
        shift = 0f
        return open
    }
    val drag = rememberDraggableState { delta -> shift = (shift + delta).coerceIn(-width, 0f) }
    Box(Modifier.fillMaxWidth().clipToBounds()) {
        if (shift < 0f) {
            Row(Modifier.align(Alignment.CenterEnd)) {
                TextButton(onClick = { close(); delete() }, modifier = Modifier.width(64.dp)) {
                    Text("删除", color = MaterialTheme.colorScheme.error)
                }
                TextButton(onClick = { close(); edit() }, modifier = Modifier.width(64.dp)) {
                    Text(if (share == null) "编辑" else "改名")
                }
                if (share != null) TextButton(onClick = { close(); share() }, modifier = Modifier.width(64.dp)) {
                    Text("分享")
                }
            }
        }
        content(Modifier.fillMaxWidth().offset { IntOffset(shift.roundToInt(), 0) }
            .background(MaterialTheme.colorScheme.surfaceContainerHigh)
            .draggable(drag, Orientation.Horizontal, enabled = enabled, onDragStopped = { velocity ->
                shift = if (velocity < -500 || (velocity <= 500 && shift < -width / 3)) -width else 0f
            }), ::close)
    }
}
