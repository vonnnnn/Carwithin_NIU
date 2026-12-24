package com.example.carwithin

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.AccountCircle
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.ui.Alignment
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject

/**
 * Loads the caller's own vehicle credentials, either by signing in to the NIU
 * account or by pasting the `bleinfo` JSON produced by the reference tooling.
 *
 * Only the vehicle record is saved by [NiuKqiCredentialVault]. Credentials are never
 * logged. The plaintext password is used once for `md5()` and then dropped.
 */
@Composable
internal fun NiuKqiCredentialScreen(
    standalone: Boolean = false,
    canSwitchVehicle: () -> Boolean = { true },
    onVehicleSwitched: () -> Unit = {},
    onBusyChanged: (Boolean) -> Unit = {},
    onApplyRecommendation: ((NiuProjectionRecommendation) -> Boolean)? = null,
    onVehicleListFailure: (String) -> Unit = {},
    onDismiss: () -> Unit,
    onLoaded: (NiuKqiCredentials) -> Unit,
) {
    val loginContext = androidx.compose.ui.platform.LocalContext.current.applicationContext
    // Android may restore the account route without composing the settings list first.
    if (standalone) {
        var ready by remember(loginContext) { mutableStateOf(false) }
        androidx.compose.runtime.LaunchedEffect(loginContext) {
            withContext(Dispatchers.IO) { NiuKqiCredentialVault.install(loginContext) }
            ready = true
        }
        if (!ready) {
            LinearProgressIndicator(Modifier.fillMaxWidth())
            return
        }
    }
    var keepLogin by remember { mutableStateOf(NiuKqiCredentialVault.keepLogin(loginContext)) }
    var autoRelogin by remember { mutableStateOf(NiuKqiCredentialVault.autoRelogin(loginContext)) }
    var confirmRemove by remember { mutableStateOf(false) }
    var showPassword by remember { mutableStateOf(false) }
    var saved by remember { mutableStateOf(NiuKqiCredentialVault.current()) }
    val focus = LocalFocusManager.current
    var accountMode by remember { mutableStateOf(true) }
    var account by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    var region by remember { mutableStateOf(NiuKqiRegion.DOMESTIC) }
    var jsonText by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var message by remember { mutableStateOf<String?>(null) }
    var failed by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    var choices by remember { mutableStateOf<List<NiuKqiBoundVehicle>>(emptyList()) }
    var cloud by remember { mutableStateOf<NiuKqiCloudSession?>(null) }

    var loadedList by remember { mutableStateOf<Pair<NiuKqiCloudSession, List<NiuKqiBoundVehicle>>?>(null) }
    var switchLogin by remember { mutableStateOf<Pair<NiuKqiCloudSession, String>?>(null) }
    var fleet by remember { mutableStateOf<List<NiuKqiBoundVehicle>>(emptyList()) }
    var showFleet by remember { mutableStateOf(false) }
    var retryList by remember { mutableStateOf(false) }
    var switchMessage by remember { mutableStateOf<String?>(null) }
    var listRequest by remember { mutableStateOf(0) }

    // Read-only refresh on entry or after a new selection. Never auto-select from a restored session.
    androidx.compose.runtime.LaunchedEffect(saved, listRequest, choices.isEmpty()) {
        showFleet = false
        switchLogin = null
        fleet = emptyList()
        retryList = false
        if (!standalone || saved == null || choices.isNotEmpty()) return@LaunchedEffect
        try {
            val login = withContext(Dispatchers.IO) { NiuKqiCredentialVault.switchingLogin() }
                ?: return@LaunchedEffect
            val list = loadedList?.takeIf { it.first === login.first }?.second ?: withContext(Dispatchers.IO) {
                NiuKqiCloud.readVehicleList { NiuKqiCloud.fetchBoundVehicles(login.first).getOrThrow() }
            }
            if (!busy && NiuKqiCredentialVault.current()?.normalizedMac == saved?.normalizedMac &&
                NiuKqiCredentialVault.switchingLogin() === login) {
                loadedList = login.first to list
                switchLogin = login
                fleet = niuSwitchableVehicles(list, login.second)
            }
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            if (!busy) retryList = true
        }
    }

    fun switchVehicle(selected: NiuKqiBoundVehicle) {
        val login = switchLogin ?: return
        if (busy || selected !in fleet || selected.sn == login.second) return
        showFleet = false
        focus.clearFocus()
        message = null
        if (!canSwitchVehicle()) {
            failed = true
            switchMessage = "请先停止投屏并断开仪表，再切换车辆。"
            return
        }
        busy = true
        failed = false
        switchMessage = "正在切换车辆…"
        scope.launch {
            try {
                val value = withContext(Dispatchers.IO) {
                    check(NiuKqiCredentialVault.switchingLogin() === login)
                    val fresh = NiuKqiCloud.fetchBySerial(login.first, selected.sn).getOrThrow()
                    NiuKqiCloud.withFeatures(login.first, selected, fresh).copy(vehicleLabel = selected.selectionLabel)
                }
                if (!canSwitchVehicle()) {
                    failed = true
                    switchMessage = "请先停止投屏并断开仪表，再切换车辆。"
                    return@launch
                }
                val stored = withContext(Dispatchers.IO) {
                    NiuKqiCredentialVault.switchVehicle(login, selected, value)
                }
                if (!stored) {
                    failed = true
                    switchMessage = "登录或车辆状态已变化，未切换。请重新打开账号页或登录。"
                    listRequest++
                    return@launch
                }
                val target = niuCurrentVehicleDigest(value)
                NiuBlePresets.select(loginContext, NiuBlePresets.all(loginContext).firstOrNull { it.digest == target })
                saved = value
                onVehicleSwitched()
                onLoaded(value)
                switchMessage = "已切换至 " + selected.displayName
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                failed = true
                switchMessage = "切换失败，已保留原车。请检查网络、登录和车辆绑定状态。"
            } finally {
                busy = false
            }
        }
    }

    fun saveCredential(
        value: NiuKqiCredentials,
        cloudSession: NiuKqiCloudSession?,
        cloudSn: String?,
    ) {
        busy = true
        scope.launch {
            val stored = withContext(Dispatchers.IO) { NiuKqiCredentialVault.store(value) }
            // Bind the login only after the selected vehicle was stored.
            if (stored && cloudSession != null && cloudSn != null) {
                withContext(Dispatchers.IO) { NiuKqiCredentialVault.bindLogin(value, cloudSession, cloudSn) }
            } else {
                NiuDashCloud.invalidate()
            }
            busy = false
            if (stored) {
                onLoaded(value)
                if (!standalone) onDismiss() else {
                    saved = value
                    listRequest++
                    cloud = null
                    choices = emptyList()
                    message = "已更新本机车辆凭据"
                    failed = false
                }
            } else {
                message = "保存失败，请检查车辆凭据或移除旧凭据后重试。"
                failed = true
            }
        }
    }

    fun loadJson() {
        val text = jsonText.trim()
        if (text.isEmpty()) {
            message = "请粘贴 bleinfo JSON"
            failed = true
            return
        }
        val parsed = runCatching {
            val obj = JSONObject(text)
            val mac = obj.optString("bleMac")
            val pwd = obj.optString("blePassword")
            require(mac.isNotBlank() && pwd.isNotBlank()) { "JSON 缺少 bleMac 或 blePassword" }
            NiuKqiCredentials(
                bleMac = mac,
                blePassword = pwd,
                bleAes = obj.optString("bleAes").ifBlank { null },
                bleSign = obj.optString("bleSign").ifBlank { null },
                bleName = obj.optString("bleName").ifBlank { null },
                protocolVersion = NiuKqiCloud.bleVersion(obj),
                projectionFeatures = NiuKqiCloud.busFeatures(obj),
            )
        }
        parsed.onSuccess {
            saveCredential(it, null, null)
        }.onFailure {
            message = "JSON 无效或缺少必要字段"
            failed = true
        }
    }

    fun selectVehicle(session: NiuKqiCloudSession, selected: NiuKqiBoundVehicle) {
        busy = true
        failed = false
        message = "正在读取车辆凭据…"
        scope.launch {
            val result = withContext(Dispatchers.IO) {
                NiuKqiCloud.fetchBySerial(session, selected.sn).map { credentials ->
                    NiuKqiCloud.withFeatures(session, selected, credentials)
                }
            }
            result.onSuccess {
                saveCredential(
                    it.copy(vehicleLabel = selected.selectionLabel),
                    cloudSession = session,
                    cloudSn = selected.sn,
                )
            }.onFailure {
                busy = false
                failed = true
                message = "车辆凭据获取失败，请检查网络和绑定状态。"
            }
        }
    }

    fun signIn() {
        if (busy) return
        focus.clearFocus()
        showPassword = false
        if (account.isBlank() || password.isEmpty()) {
            message = "请输入账号和密码"
            failed = true
            return
        }
        busy = true
        message = "正在获取车辆…"
        failed = false
        switchLogin = null
        fleet = emptyList()
        retryList = false
        switchMessage = null
        loadedList = null
        val user = account.trim()
        val secret = password
        password = ""
        val selectedRegion = region
        val passwordFallback = NiuKqiCredentialVault.autoRelogin(loginContext)
        scope.launch {
            var signedIn = false
            try {
                val session = withContext(Dispatchers.IO) {
                    NiuKqiCloud.login(
                        user,
                        secret,
                        selectedRegion,
                        passwordFallback = passwordFallback,
                    ).getOrThrow()
                }
                signedIn = true
                // A new account/session never reuses the previous bound vehicle's cached cloud data.
                NiuKqiCredentialVault.resetLogin()
                val list = withContext(Dispatchers.IO) {
                    NiuKqiCloud.readVehicleList { NiuKqiCloud.fetchBoundVehicles(session).getOrThrow() }
                }
                loadedList = session to list
                when (list.size) {
                    0 -> {
                        busy = false
                        failed = true
                        message = "此账号下未找到车辆。请在小牛电动 App 中确认车辆已绑定后重试。"
                    }
                    1 -> selectVehicle(session, list.single())
                    else -> {
                        cloud = session
                        choices = list
                        busy = false
                        message = null
                    }
                }
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                busy = false
                failed = true
                if (!signedIn) listRequest++
                message = if (signedIn) NiuKqiCloud.listFailureMessage(error).also(onVehicleListFailure)
                    else "登录失败，请检查账号、密码、区域和网络。"
            }
        }
    }

    if (showFleet && fleet.isNotEmpty()) {
        AlertDialog(
            onDismissRequest = { showFleet = false },
            title = { Text("我的车辆") },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState())) {
                    fleet.forEach { item ->
                        val current = item.sn == switchLogin?.second
                        Row(
                            Modifier.fillMaxWidth().clickable(enabled = !current && !busy) { switchVehicle(item) }
                                .padding(vertical = 14.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            RawText(niuSavedVehicleSummary(item.selectionLabel), modifier = Modifier.weight(1f),
                                color = if (current) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurface)
                            if (current) Icon(Icons.Outlined.CheckCircle, "当前车辆", tint = MaterialTheme.colorScheme.primary)
                        }
                    }
                }
            },
            confirmButton = { TextButton(onClick = { showFleet = false }) { Text("取消") } },
        )
    }
    if (confirmRemove) {
        AlertDialog(
            onDismissRequest = { confirmRemove = false },
            title = { Text("移除本机车辆凭据？") },
            text = { Text("下次使用蓝牙需重新登录。小牛账号绑定和仪表预设会保留。") },
            confirmButton = {
                TextButton(onClick = {
                    confirmRemove = false
                    busy = true
                    scope.launch {
                        val ok = withContext(Dispatchers.IO) { NiuKqiCredentialVault.clear() }
                        NiuDashCloud.invalidate()
                        busy = false
                        if (ok) {
                            saved = null
                            switchMessage = null
                            loadedList = null
                            failed = false
                            message = "已移除本机车辆凭据"
                        } else {
                            failed = true
                            message = "未完全移除，请重试。"
                        }
                    }
                }) { Text("移除", color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = { TextButton(onClick = { confirmRemove = false }) { Text("取消") } },
        )
    }
    androidx.compose.runtime.SideEffect { onBusyChanged(busy) }
    val keepLoginRow: @Composable () -> Unit = {
        Column(Modifier.fillMaxWidth()) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                Text("保持登录", modifier = Modifier.weight(1f))
                androidx.compose.material3.Switch(checked = keepLogin, enabled = !busy,
                    onCheckedChange = { enabled ->
                        keepLogin = enabled
                        if (!enabled) autoRelogin = false
                        NiuKqiCredentialVault.setKeepLogin(loginContext, enabled)
                    })
            }
            Text("开启后在本机加密保存登录令牌和车辆标识。登录有效时可直接切换绑定车辆，无需再次输入密码。关闭后清除已存令牌。",
                style = MaterialTheme.typography.bodySmall)
        }
    }
    val autoReloginRow: @Composable () -> Unit = {
        Column(Modifier.fillMaxWidth()) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                Text("自动重新登录", modifier = Modifier.weight(1f))
                androidx.compose.material3.Switch(checked = autoRelogin, enabled = !busy && keepLogin,
                    onCheckedChange = { enabled ->
                        autoRelogin = enabled
                        scope.launch {
                            val saved = withContext(Dispatchers.IO) {
                                NiuKqiCredentialVault.setAutoRelogin(loginContext, enabled)
                            }
                            if (!saved) autoRelogin = NiuKqiCredentialVault.autoRelogin(loginContext)
                        }
                    })
            }
            Text(
                when {
                    !keepLogin -> "自动重新登录已关闭：需先开启保持登录。"
                    autoRelogin ->
                        "已开启自动重新登录：下次登录会加密保存账号和密码 MD5 摘要，仅在登录令牌失效时尝试重新登录。密码摘要可用于登录，请妥善保护本机。"
                    else ->
                        "自动重新登录已关闭：不会保存账号或密码摘要。开启后会在下次登录时加密保存账号和密码 MD5 摘要，仅在登录令牌失效时尝试重新登录。"
                },
                style = MaterialTheme.typography.bodySmall,
            )
        }
    }
    val form: @Composable () -> Unit = {
        Surface(shape = RoundedCornerShape(18.dp), color = MaterialTheme.colorScheme.surface) {
            Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (!standalone && accountMode) {
                    keepLoginRow()
                    autoReloginRow()
                }
                if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
                if (choices.isNotEmpty()) {
                    if (standalone) Text("选择车辆", style = MaterialTheme.typography.titleMedium)
                    Text("按车型和 SN 尾号选择，仪表预设将保留。", style = MaterialTheme.typography.bodyMedium)
                }
                if (choices.isNotEmpty()) {
                    choices.forEach { vehicle ->
                        androidx.compose.material3.OutlinedButton(
                            onClick = { cloud?.let { selectVehicle(it, vehicle) } },
                            enabled = !busy,
                            modifier = Modifier.fillMaxWidth()
                        ) { RawText(vehicle.selectionLabel) }
                    }
                } else {
                    if (!standalone) Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        FilterChip(
                            enabled = !busy,
                            selected = accountMode,
                            onClick = { accountMode = true },
                            label = { Text("账号登录") },
                        )
                        FilterChip(
                            enabled = !busy,
                            selected = !accountMode,
                            onClick = { accountMode = false },
                            label = { Text("粘贴 JSON") },
                        )
                    }
                    if (accountMode) {
                        Text("账号区域", style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                        NiuSegmentedPillBar(
                            labels = listOf("国内" to "国内", "海外" to "海外"),
                            selectedIndex = if (region == NiuKqiRegion.DOMESTIC) 0 else 1,
                            enabled = !busy,
                        ) { index ->
                            region = if (index == 0) NiuKqiRegion.DOMESTIC else NiuKqiRegion.OVERSEAS
                            message = null
                        }
                        OutlinedTextField(
                            value = account,
                            onValueChange = { account = it },
                            label = { Text("小牛账号") },
                            shape = RoundedCornerShape(14.dp),
                            leadingIcon = {
                                Icon(Icons.Outlined.AccountCircle, null, modifier = Modifier.size(23.dp),
                                    tint = MaterialTheme.colorScheme.onSurfaceVariant)
                            },
                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Next),
                            singleLine = true,
                            enabled = !busy,
                            modifier = Modifier.fillMaxWidth(),
                        )
                        OutlinedTextField(
                            value = password,
                            onValueChange = { password = it },
                            label = { Text("密码") },
                            singleLine = true,
                            enabled = !busy,
                            shape = RoundedCornerShape(14.dp),
                            leadingIcon = {
                                Icon(Icons.Outlined.Lock, null, modifier = Modifier.size(20.dp),
                                    tint = MaterialTheme.colorScheme.onSurfaceVariant)
                            },
                            trailingIcon = {
                                TextButton(onClick = { showPassword = !showPassword }, enabled = !busy) {
                                    Text(if (showPassword) "隐藏" else "显示")
                                }
                            },
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, imeAction = ImeAction.Done),
                            keyboardActions = KeyboardActions(onDone = { signIn() }),
                            visualTransformation = if (showPassword) VisualTransformation.None else PasswordVisualTransformation(),
                            modifier = Modifier.fillMaxWidth(),
                        )
                    } else {
                        OutlinedTextField(
                            value = jsonText,
                            onValueChange = { jsonText = it },
                            label = { Text("bleinfo JSON") },
                            minLines = 6,
                            enabled = !busy,
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                    Button(
                        modifier = Modifier.fillMaxWidth(), enabled = !busy,
                        onClick = { if (accountMode) signIn() else loadJson() },
                    ) { Text(if (busy) "获取中…" else if (accountMode) "登录并获取车辆" else "获取并保存") }
                }
            }
        }
        if (choices.isEmpty()) {
            if (standalone) {
                keepLoginRow()
                autoReloginRow()
            }
            if (accountMode) Text(
                "登录后自动读取绑定车辆，仅在本机加密保存所选车辆的蓝牙凭据和投屏能力。切换车辆会替换旧凭据。",
                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            if (standalone) saved?.let { vehicle ->
                Surface(shape = RoundedCornerShape(16.dp), color = MaterialTheme.colorScheme.surface) {
                    Column(Modifier.fillMaxWidth().padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            Icon(Icons.Outlined.CheckCircle, null, Modifier.size(18.dp), tint = MaterialTheme.colorScheme.primary)
                            Text("本机已保存", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.primary)
                        }
                        val summary = niuSavedVehicleSummary(vehicle.vehicleLabel ?: vehicle.bleName ?: vehicle.maskedMac())
                        if (fleet.isNotEmpty()) {
                            Column(Modifier.fillMaxWidth().clickable(enabled = !busy, onClickLabel = NiuLoc.tr("切换车辆")) {
                                showFleet = true
                            }) {
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    RawText(summary.substringBefore('\n'), Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                                    Text("切换 ›", color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.labelLarge)
                                }
                                if ('\n' in summary) RawText(summary.substringAfter('\n'), style = MaterialTheme.typography.titleMedium)
                            }
                        } else {
                            RawText(summary, style = MaterialTheme.typography.titleMedium)
                            if (retryList) TextButton(enabled = !busy, onClick = { listRequest++ }) {
                                Text("车辆列表读取失败，点此重试")
                            }
                        }
                        switchMessage?.let {
                            Text(it, style = MaterialTheme.typography.bodySmall,
                                color = if (failed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        NiuRecommendationCard(vehicle, busy, onApplyRecommendation)
                        Text("账号车辆配置", style = MaterialTheme.typography.labelMedium)
                        RawText(NiuLoc.tr("仪表分辨率 · ") + (vehicle.panelSize ?: NiuLoc.tr("未知")), style = MaterialTheme.typography.bodyMedium)
                        NiuKqiCloud.projectionLabels.forEach { (key, title) ->
                            val supported = vehicle.projectionFeatures[key]
                            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                Text(title, style = MaterialTheme.typography.bodyMedium)
                                Text(when (supported) { true -> NiuLoc.pick("支持", "Supported"); false -> "不支持"; null -> "未知" },
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = if (supported == true) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                        Text("云端配置仅供参考。仪表蓝牙仅为车辆级声明，不能指认附近广播设备；已配置网络标记不代表手机热点可用或不可用，手机热点需单独验证，改装仪表以实测为准。",
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                Surface(shape = RoundedCornerShape(16.dp), color = MaterialTheme.colorScheme.surface) {
                    TextButton(
                        modifier = Modifier.fillMaxWidth(), enabled = !busy,
                        onClick = {
                            focus.clearFocus()
                            busy = true
                            failed = false
                            switchMessage = null
                            message = "正在更新票据…"
                            NiuKqiCredentialVault.refreshBoundVehicle(loginContext, vehicle) { result, success ->
                                scope.launch {
                                    saved = NiuKqiCredentialVault.current()
                                    busy = false
                                    failed = !success
                                    message = result
                                    if (success) saved?.let(onLoaded)
                                }
                            }
                        },
                    ) { Text("更新票据") }
                }
                Surface(shape = RoundedCornerShape(16.dp), color = MaterialTheme.colorScheme.surface) {
                    TextButton(modifier = Modifier.fillMaxWidth(), onClick = { confirmRemove = true }, enabled = !busy) {
                        Text("移除", color = MaterialTheme.colorScheme.error)
                    }
                }
            }
        }
        message?.let {
            Text(
                it,
                style = MaterialTheme.typography.bodySmall,
                color = if (failed) {
                    MaterialTheme.colorScheme.error
                } else {
                    MaterialTheme.colorScheme.onSurfaceVariant
                },
            )
        }
    }
    if (standalone) {
        Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(14.dp)) { form() }
    } else {
        NiuSettingsScreen(
            grouped = false,
            onDismissRequest = { if (!busy) onDismiss() },
            title = { Text(if (choices.isNotEmpty()) "选择车辆" else "车辆凭据") },
            text = {
                Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(14.dp)) { form() }
            },
        )
    }
}

@Composable
private fun NiuRecommendationCard(
    vehicle: NiuKqiCredentials,
    busy: Boolean,
    onApply: ((NiuProjectionRecommendation) -> Boolean)?,
) {
    val advice = remember(vehicle) {
        NiuProjectionRecommendation.suggest(vehicle.vehicleLabel, vehicle.panelSize, vehicle.projectionFeatures)
    }
    var confirming by remember(vehicle) { mutableStateOf(false) }
    var result by remember(vehicle) { mutableStateOf<String?>(null) }
    val model = advice.model
    Surface(shape = RoundedCornerShape(12.dp), color = MaterialTheme.colorScheme.primaryContainer) {
        Column(Modifier.fillMaxWidth().padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text("推荐投屏方式", style = MaterialTheme.typography.labelMedium)
            Text(advice.title, style = MaterialTheme.typography.titleMedium)
            advice.preview?.let { Text(it, style = MaterialTheme.typography.bodyMedium) }
            Text(advice.guidance, style = MaterialTheme.typography.bodySmall)
            if (model != null && onApply != null) {
                Button(onClick = { confirming = true }, enabled = !busy, modifier = Modifier.fillMaxWidth()) {
                    Text("应用推荐设置")
                }
                result?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
                if (confirming) AlertDialog(
                    onDismissRequest = { confirming = false },
                    title = { Text("应用推荐设置？") },
                    text = {
                        val note = if (model == InstrumentModel.NIU_OS_FIVE || model == InstrumentModel.NIU_NXT_HYPER)
                            "已启用动态帧率时会保留。" else ""
                        Text(advice.title + "\n" + advice.preview.orEmpty() +
                            NiuLoc.tr("\n\n将切换当前输出并重设该车型的连接和视频参数，不会自动连接。$note") +
                            NiuLoc.tr("改装仪表可保留原设置。"))
                    },
                    dismissButton = { TextButton(onClick = { confirming = false }) { Text("保留原设置") } },
                    confirmButton = {
                        TextButton(enabled = !busy, onClick = {
                            confirming = false
                            result = when {
                                vehicle != NiuKqiCredentialVault.current() -> "车辆已变更，请重新打开登录页。"
                                onApply(advice) -> "已应用，可在输出设置中调整。"
                                else -> "暂时无法应用，请停止投屏并断开连接后重试。"
                            }
                        }) { Text("应用") }
                    },
                )
            }
        }
    }
}
