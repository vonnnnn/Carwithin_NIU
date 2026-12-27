package com.example.carwithin

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.res.Configuration
import android.media.projection.MediaProjectionManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.height
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material.icons.outlined.LocationOn
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Checkbox
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Slider
import androidx.compose.material3.Surface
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
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal fun niuSourceFullLabel(mode: NiuWifiSourceMode): String =
    if (mode == NiuWifiSourceMode.SCREEN) "手机屏幕" else niuSourceShortLabel(mode)

internal fun niuSourceShortLabel(mode: NiuWifiSourceMode): String = when (mode) {
    NiuWifiSourceMode.CARLIFE -> "CarLife"
    NiuWifiSourceMode.NAVIGATION -> "地图"
    NiuWifiSourceMode.DASHBOARD -> "仪表"
    NiuWifiSourceMode.SCREEN -> "投屏"
}

internal fun niuSourceStartButtonTitle(mode: NiuWifiSourceMode): String = when (mode) {
    NiuWifiSourceMode.CARLIFE -> "启动 CarLife"
    NiuWifiSourceMode.NAVIGATION -> "启动地图"
    NiuWifiSourceMode.DASHBOARD -> "启动仪表"
    NiuWifiSourceMode.SCREEN -> "启动投屏"
}

@Composable
private fun NiuMapZoomControl(step: Int, onChange: (Int) -> Unit) {
    val colors = MaterialTheme.colorScheme
    val label = listOf("0.25×", "0.5×", "自动", "2×", "4×")[step + 2]
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Text("地图缩放", Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
        Surface(shape = CircleShape, color = colors.surface) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                ZoomStepButton(false, step > -2) { onChange(step - 1) }
                Box(Modifier.clickable(role = Role.Button, onClickLabel = NiuLoc.tr("恢复自动缩放")) { onChange(0) }
                    .padding(vertical = 6.dp).widthIn(min = 68.dp).heightIn(min = 36.dp)
                    .background(colors.primary.copy(alpha = 0.12f), CircleShape).padding(horizontal = 8.dp),
                    contentAlignment = Alignment.Center) {
                    Text(label, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold,
                        color = colors.primary, maxLines = 1)
                }
                ZoomStepButton(true, step < 2) { onChange(step + 1) }
            }
        }
    }
}

@Composable
private fun ZoomStepButton(increase: Boolean, enabled: Boolean, onClick: () -> Unit) {
    val color = MaterialTheme.colorScheme.primary.copy(alpha = if (enabled) 1f else 0.3f)
    IconButton(enabled = enabled, onClick = onClick) {
        Canvas(Modifier.size(14.dp), contentDescription = if (increase) NiuLoc.tr("放大地图") else NiuLoc.tr("缩小地图")) {
            val stroke = 2.dp.toPx()
            val round = androidx.compose.ui.graphics.StrokeCap.Round
            drawLine(color, Offset(0f, center.y), Offset(size.width, center.y), stroke, round)
            if (increase) drawLine(color, Offset(center.x, 0f), Offset(center.x, size.height), stroke, round)
        }
    }
}

@Composable
internal fun NiuSegmentedPillBar(
    labels: List<Pair<String, String>>,
    selectedIndex: Int,
    enabled: Boolean,
    modifier: Modifier = Modifier,
    onSelected: (Int) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    BoxWithConstraints(modifier.fillMaxWidth()) {
        val useShort = maxWidth < 280.dp
        Surface(
            shape = RoundedCornerShape(15.dp),
            color = colors.surfaceVariant,
            tonalElevation = 0.dp,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth().padding(3.dp),
                horizontalArrangement = Arrangement.spacedBy(3.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                labels.forEachIndexed { index, (full, short) ->
                    val chosen = index == selectedIndex
                    val selectedShape = RoundedCornerShape(12.dp)
                    val background = if (chosen) colors.surface else Color.Transparent
                    val content = if (enabled) {
                        if (chosen) colors.onSurface else colors.onSurfaceVariant
                    } else colors.onSurfaceVariant.copy(alpha = 0.55f)
                    Box(
                        modifier = Modifier.weight(1f).heightIn(min = 40.dp)
                            .clip(selectedShape).background(background)
                            .clickable(enabled = enabled, role = Role.Tab) { onSelected(index) }
                            .padding(horizontal = 2.dp, vertical = 8.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = if (useShort) short else full,
                            style = if (useShort) MaterialTheme.typography.labelMedium
                            else MaterialTheme.typography.labelSmall,
                            fontWeight = if (chosen) FontWeight.Bold else FontWeight.Medium,
                            color = content,
                            textAlign = TextAlign.Center,
                            maxLines = 1,
                            softWrap = false,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        }
    }
}

/** Shared selection, status, permission launchers and guarded start/stop for Home and detail. */
internal class NiuIndependentControl(
    private val service: ProjectionService?,
    private val appContext: Context,
) {
    val ble = service?.state?.value?.model == InstrumentModel.NIU_BLE
    val modes = niuSourceModes(ble)
    var selected by mutableStateOf(NiuWifiSourcePrefs.selected(appContext, ble))
    var localMessage by mutableStateOf<String?>(null)
    var permissionTick by mutableStateOf(0)
    var key by mutableStateOf(NiuNavigationStore.sessionKey())
    internal var keyEdited: Boolean = false
    private var pendingStartMode: NiuWifiSourceMode? = null
    private var awaitingScreenConsent = false
    private var requestLocationAction: (() -> Unit)? = null
    private var requestScreenAction: (() -> Unit)? = null
    private var onStartCarLife: () -> Boolean = { false }
    private var onStopCarLife: () -> Unit = {}

    fun bindLifecycleCallbacks(startCarLife: () -> Boolean, stopCarLife: () -> Unit) {
        onStartCarLife = startCarLife
        onStopCarLife = stopCarLife
    }

    fun bindLaunchers(requestLocation: () -> Unit, requestScreen: () -> Unit) {
        requestLocationAction = requestLocation
        requestScreenAction = requestScreen
    }

    fun detachLaunchers() {
        requestLocationAction = null
        requestScreenAction = null
    }

    private fun independent(): NiuIndependentState =
        service?.niuIndependentState?.value ?: NiuIndependentState()

    private fun projectionState(): ProjectionState = service?.state?.value ?: ProjectionState()

    val busyOther: Boolean
        get() {
            val state = projectionState()
            val independent = independent()
            return state.carLifeRunning || state.outputRunning ||
                (state.connecting && !independent.pending && !independent.running)
        }

    val selectingLocked: Boolean
        get() {
            val independent = independent()
            return independent.running || independent.pending || busyOther
        }

    fun selectMode(mode: NiuWifiSourceMode) {
        if (selectingLocked) return
        if (mode == NiuWifiSourceMode.DASHBOARD) NiuKqiCredentialVault.refreshBoundVehicle(appContext)
        if (selected == mode) return
        if (selected == NiuWifiSourceMode.NAVIGATION && mode != NiuWifiSourceMode.NAVIGATION) {
            NiuNavigationStore.stopNavigation()
            NiuNavigationStore.cancelPending()
            NiuNavigationStore.clearPois()
            NiuNavigationStore.clearMotorcyclePlate()
        }
        selected = mode
        localMessage = null
        service?.selectNiuWifiSource(mode)
    }

    fun requestLocationForPreview() {
        pendingStartMode = null
        val action = requestLocationAction
        if (action == null) {
            localMessage = "无法打开定位权限请求，请在系统设置中允许定位"
        } else action()
    }

    fun requestStartSelected() {
        val svc = service ?: return
        val independent = independent()
        val state = projectionState()
        if (independent.running || independent.pending) {
            stopOrCancel()
            return
        }
        if (selected == NiuWifiSourceMode.CARLIFE && state.carLifeRunning) {
            onStopCarLife()
            return
        }
        if (busyOther) {
            localMessage = "CarLife 或其他投屏运行中，请先停止后再开始。"
            return
        }
        localMessage = null
        when (selected) {
            NiuWifiSourceMode.CARLIFE -> {
                if (state.carLifeRunning) onStopCarLife()
                else if (!onStartCarLife()) localMessage = "无法启动 CarLife，请查看连接设置。"
            }
            NiuWifiSourceMode.NAVIGATION, NiuWifiSourceMode.DASHBOARD -> {
                if (!niuHasLocationPermission(appContext)) {
                    pendingStartMode = selected
                    val action = requestLocationAction
                    if (action == null) {
                        pendingStartMode = null
                        localMessage = "无法打开定位权限请求，请在系统设置中允许定位"
                    } else action()
                } else if (!svc.startIndependentNiuSource(selected, null)) {
                    localMessage = if (ble) independent().status else "无法开始独立投屏，请查看状态说明。"
                }
            }
            NiuWifiSourceMode.SCREEN -> {
                // BLE asks for consent only from the authorized image session on Home.
                if (ble) {
                    if (!svc.startIndependentNiuSource(selected)) localMessage = independent().status
                    return
                }
                if (awaitingScreenConsent) return
                val action = requestScreenAction
                if (action == null) {
                    localMessage = "无法打开系统录屏授权，请稍后重试。"
                } else {
                    awaitingScreenConsent = true
                    action()
                }
            }
        }
    }

    fun stopOrCancel() {
        service?.stopIndependentNiuSource()
        localMessage = null
    }

    fun handleLocationPermissionResult(grants: Map<String, Boolean>) {
        permissionTick++
        val granted = grants[Manifest.permission.ACCESS_FINE_LOCATION] == true ||
            grants[Manifest.permission.ACCESS_COARSE_LOCATION] == true ||
            niuHasLocationPermission(appContext)
        val pending = pendingStartMode
        pendingStartMode = null
        if (!granted) {
            localMessage = "未授予位置权限，无法读取真实 GPS 定位。"
            if (!independent().running && !independent().pending) {
                NiuRideTracker.setLocalPreview(appContext, false)
            }
            service?.reportNiuIndependentNotice(localMessage.orEmpty())
            return
        }
        if (pending != null && pending == selected && pending in setOf(
                NiuWifiSourceMode.NAVIGATION, NiuWifiSourceMode.DASHBOARD,
            )) {
            val ok = service?.startIndependentNiuSource(pending, null) == true
            localMessage = if (ok) null else if (ble) independent().status else "无法开始独立投屏，请查看状态说明。"
            if (ble) return
            service?.reportNiuIndependentNotice(
                if (ok) "定位权限已授予，正在按所选模式开始独立投屏" else "定位权限已授予，但独立投屏未启动",
            )
        } else {
            localMessage = "定位权限已授予，本地预览将自动开始；点击开始才会连接仪表。"
        }
    }

    fun handleScreenConsentResult(resultCode: Int, data: android.content.Intent?) {
        awaitingScreenConsent = false
        val message = if (resultCode == Activity.RESULT_OK && data != null) {
            val ok = service?.startIndependentNiuSource(NiuWifiSourceMode.SCREEN, data) == true
            if (ok) null else "无法开始手机整屏发送，请查看状态说明。"
        } else {
            "已取消系统录屏授权，未开始手机整屏发送。"
        }
        localMessage = message
        if (message != null) service?.reportNiuIndependentNotice(message)
    }

    fun screenConsentLaunchFailed(message: String) {
        awaitingScreenConsent = false
        localMessage = message
    }

    fun onHostResume() {
        permissionTick++
    }

    fun updateKey(raw: String) {
        val next = niuNormalizeAmapKey(raw)
        if (next == key) return
        keyEdited = true
        key = next
        // Revoke current online work before writing the new key so no request starts with mixed state.
        NiuNavigationStore.cancelOnlineRequestsForInputChange()
        NiuNavigationStore.updateSessionKeyInput(appContext, next)
    }

    fun restoreKeyIfNeeded(restored: String) {
        if (!keyEdited && key.isEmpty() && restored.isNotEmpty()) key = restored
    }

    fun clearKey() {
        keyEdited = true
        key = ""
        NiuNavigationStore.forgetSessionKey(appContext)
    }
}

@Composable
internal fun rememberNiuIndependentControl(
    service: ProjectionService?,
    onStartCarLife: () -> Boolean,
    onStopCarLife: () -> Unit,
    loadSavedKey: Boolean = true,
): NiuIndependentControl {
    val context = LocalContext.current
    val control = remember(service, service?.state?.value?.model) {
        NiuIndependentControl(service, context.applicationContext)
    }
    SideEffect { control.bindLifecycleCallbacks(onStartCarLife, onStopCarLife) }
    val locationLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) { grants -> control.handleLocationPermissionResult(grants) }
    val screenLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) { result -> control.handleScreenConsentResult(result.resultCode, result.data) }
    SideEffect {
        control.bindLaunchers(
            requestLocation = {
                locationLauncher.launch(arrayOf(
                    Manifest.permission.ACCESS_FINE_LOCATION,
                    Manifest.permission.ACCESS_COARSE_LOCATION,
                ))
            },
            requestScreen = {
                try {
                    val manager = context.getSystemService(MediaProjectionManager::class.java)
                    if (manager == null) {
                        control.screenConsentLaunchFailed("系统不支持 MediaProjection 录屏")
                    } else {
                        screenLauncher.launch(manager.createScreenCaptureIntent())
                    }
                } catch (_: Exception) {
                    control.screenConsentLaunchFailed("无法打开系统录屏授权，请稍后重试")
                }
            },
        )
    }
    LaunchedEffect(control, service, loadSavedKey) {
        if (service != null && loadSavedKey) {
            val state = service.niuIndependentState.value
            if (!state.running && !state.pending && state.mode != control.selected) {
                service.selectNiuWifiSource(control.selected)
            }
        }
    }
    LaunchedEffect(control, loadSavedKey) {
        if (!loadSavedKey) return@LaunchedEffect
        NiuNavigationStore.restoreOnlineConsent(niuAmapConsentPrefs(context))
        val restored = withContext(Dispatchers.IO) {
            NiuNavigationStore.restoreSavedSessionKey(context.applicationContext)
        }
        control.restoreKeyIfNeeded(restored)
    }
    DisposableEffect(control) {
        onDispose { control.detachLaunchers() }
    }
    return control
}

@Composable
internal fun NiuIndependentHomeCard(
    service: ProjectionService,
    control: NiuIndependentControl,
    onOpen: () -> Unit,
) {
    val independent by service.niuIndependentState.collectAsState()
    val colors = MaterialTheme.colorScheme
    val labels = control.modes.map { niuSourceFullLabel(it) to niuSourceShortLabel(it) }
    val active = independent.running || independent.pending
    val selected = control.selected
    Group("小牛独立投屏来源") {
        Column(
            Modifier.padding(horizontal = 14.dp, vertical = 14.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            NiuSegmentedPillBar(
                labels = labels,
                selectedIndex = control.modes.indexOf(selected).coerceAtLeast(0),
                enabled = !control.selectingLocked,
            ) { index -> control.selectMode(control.modes[index]) }
            Text(
                if (control.ble) "选择蓝牙预设后，可投送 CarLife、地图、骑行仪表或手机屏幕。"
                else "地图与骑行仪表在独立投屏页面本地预览；开始后才连接仪表，不影响 CarLife 默认流程。",
                style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant,
            )
            Text(
                when {
                    independent.pending -> "等待中：${independent.status}"
                    independent.running -> "运行中：${independent.status}"
                    else -> independent.status.ifBlank { "${niuSourceFullLabel(selected)} · 未开始" }
                },
                style = MaterialTheme.typography.bodySmall,
                color = if (active) colors.primary else colors.onSurfaceVariant,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            FilledTonalButton(
                onClick = onOpen,
                modifier = Modifier.fillMaxWidth().heightIn(min = 44.dp),
                shape = RoundedCornerShape(14.dp),
            ) { Text("打开设置") }
            control.localMessage?.let {
                Text(it, style = MaterialTheme.typography.bodySmall, color = colors.error)
            }
        }
    }
}

@Composable
internal fun NiuIndependentPage(
    service: ProjectionService,
    state: ProjectionState,
    control: NiuIndependentControl,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val independent by service.niuIndependentState.collectAsState()
    val nav by NiuNavigationStore.state.collectAsState()
    val stats by NiuRideTracker.stats.collectAsState()
    val gpsStatus by NiuRideTracker.status.collectAsState()
    val voiceHost = remember { NiuRideVoiceHost(context) }
    val selected = control.selected
    val gpsMode = selected == NiuWifiSourceMode.NAVIGATION || selected == NiuWifiSourceMode.DASHBOARD
    var lifecycleVisible by remember {
        mutableStateOf(lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED))
    }
    if (selected == NiuWifiSourceMode.NAVIGATION && lifecycleVisible) {
        val prefs = remember(context) { niuAmapConsentPrefs(context) }
        var needsConsent by remember(prefs) { mutableStateOf(!NiuNavigationStore.hasOnlineConsentDecision(prefs)) }
        if (needsConsent && !nav.onlineConsent) {
            fun chooseConsent(grant: Boolean) {
                needsConsent = false
                NiuNavigationStore.setOnlineConsent(grant, prefs)
                if (grant) NiuNavigationStore.refreshBasemap(context)
            }
            androidx.compose.material3.AlertDialog(
                onDismissRequest = { chooseConsent(false) },
                title = { Text("允许向高德地图发送位置和搜索信息吗？") },
                text = { Text("CarWithin 会将搜索词、当前位置（含底图中心）和目的地发送给高德，用于搜索、路线规划、偏航重算和加载底图。你可以随时在地图设置中关闭。") },
                confirmButton = { TextButton(onClick = { chooseConsent(true) }) { Text("同意") } },
                dismissButton = { TextButton(onClick = { chooseConsent(false) }) { Text("暂不") } },
            )
        }
    }
    val permissionTick = control.permissionTick
    val hasPermission = niuHasLocationPermission(context)
    val settings = remember(state.model) { service.niuIndependentPageSettings(state.model) }
    val projectionSampleOwner = independent.running && !independent.pending

    LaunchedEffect(Unit) {
        NiuNavigationStore.restoreVehicleMode(NiuRideModePrefs.selected(context))
        NiuNavigationStore.restoreRecentDestinations(context)
        NiuNavigationStore.restoreVoicePreference(context)
        NiuNavigationStore.restoreAutoReplanOption(context)
        NiuNavigationStore.restoreOpenMeteoWeatherConsent(context)
    }
    LaunchedEffect(state.model) {
        NiuNavigationStore.restoreMapAppearance(context, state.model)
    }
    LaunchedEffect(selected, lifecycleVisible) {
        val navigationVisible = selected == NiuWifiSourceMode.NAVIGATION && lifecycleVisible
        NiuNavigationStore.setNavigationUiVisible(navigationVisible)
        val current = service.niuIndependentState.value
        val isProjecting = niuIndependentProjectionOwnsNavigation(current.running, current.pending)
        if (!navigationVisible && !isProjecting) {
            NiuNavigationStore.cancelBasemapRequests()
        }
    }
    // Local foreground preview starts automatically for map/dashboard while this page is visible.
    // It never starts instrument connection or transport; granting permission retries automatically.
    LaunchedEffect(selected, permissionTick, lifecycleVisible) {
        val hasLocation = niuHasLocationPermission(context)
        val active = (selected == NiuWifiSourceMode.NAVIGATION || selected == NiuWifiSourceMode.DASHBOARD) &&
            lifecycleVisible && hasLocation
        NiuRideTracker.setLocalPreview(context, active)
        if (selected == NiuWifiSourceMode.NAVIGATION && !hasLocation) {
            NiuNavigationStore.onLocationAccessLost()
        }
        NiuNavigationStore.setDashboardPreviewWeatherActive(
            selected == NiuWifiSourceMode.DASHBOARD && lifecycleVisible && hasLocation,
        )
    }
    val livePosition = stats.position.takeIf { stats.hasRecentFix && selected == NiuWifiSourceMode.NAVIGATION }
    val liveFollow = remember(nav.route, livePosition) { niuFollowRoute(nav.route, livePosition) }
    LaunchedEffect(stats, nav, permissionTick, selected, lifecycleVisible, projectionSampleOwner) {
        val permission = niuHasLocationPermission(context)
        val route = nav.route
        val position = stats.takeIf { it.hasRecentFix }?.position
        if (selected == NiuWifiSourceMode.NAVIGATION && lifecycleVisible && permission && !projectionSampleOwner) {
            NiuNavigationStore.onTrackerSample(context, stats, android.os.SystemClock.elapsedRealtime())
        }
        if (selected == NiuWifiSourceMode.DASHBOARD && lifecycleVisible && permission && !projectionSampleOwner) {
            NiuNavigationStore.onDashboardSample(context, stats, android.os.SystemClock.elapsedRealtime())
        }
        voiceHost.update(NiuVoiceInput(
            enabled = nav.voiceEnabled,
            navigationActive = nav.navigationActive,
            permissionGranted = permission,
            hasRecentFix = stats.hasRecentFix,
            route = route,
            follow = liveFollow,
            endpointDistanceMeters = if (position != null && route != null && route.points.isNotEmpty()) {
                niuDistanceMeters(position, route.points.last())
            } else null,
        ))
    }
    DisposableEffect(voiceHost) {
        onDispose { voiceHost.shutdown() }
    }
    DisposableEffect(lifecycleOwner, service) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_START -> {
                    lifecycleVisible = true
                    control.onHostResume()
                }
                Lifecycle.Event.ON_STOP -> {
                    lifecycleVisible = false
                    NiuNavigationStore.setNavigationUiVisible(false)
                    val current = service.niuIndependentState.value
                    val isProjecting = niuIndependentProjectionOwnsNavigation(current.running, current.pending)
                    NiuRideTracker.setLocalPreview(context, false)
                    NiuNavigationStore.setDashboardPreviewWeatherActive(false)
                    if (!isProjecting) {
                        NiuNavigationStore.cancelBasemapRequests()
                        NiuNavigationStore.cancelPending()
                        voiceHost.reset()
                    }
                }
                else -> Unit
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
            lifecycleVisible = false
            NiuNavigationStore.setNavigationUiVisible(false)
            val current = service.niuIndependentState.value
            val isProjecting = niuIndependentProjectionOwnsNavigation(current.running, current.pending)
            NiuRideTracker.setLocalPreview(context, false)
            NiuNavigationStore.setDashboardPreviewWeatherActive(false)
            if (!isProjecting) {
                NiuNavigationStore.cancelBasemapRequests()
                NiuNavigationStore.cancelPending()
            }
            voiceHost.stop()
        }
    }

    val active = independent.running || independent.pending
    val colors = MaterialTheme.colorScheme
    val isMap = selected == NiuWifiSourceMode.NAVIGATION
    val isDashboard = selected == NiuWifiSourceMode.DASHBOARD
    val isTopControl = isMap || isDashboard
    val warningColor = if (isSystemInDarkTheme()) Color(0xFFFFB74D) else Color(0xFFC26A00)

    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (!isTopControl) {
            Text(
                "画面来源",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.Bold,
                color = colors.onSurface,
            )
        }
        NiuSegmentedPillBar(
            labels = control.modes.map { niuSourceFullLabel(it) to niuSourceShortLabel(it) },
            selectedIndex = control.modes.indexOf(selected).coerceAtLeast(0),
            enabled = !control.selectingLocked,
        ) { index -> control.selectMode(control.modes[index]) }

        if (!isTopControl) {
            Text(
                selected.summary,
                style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant,
            )
            Text(
                when (selected) {
                    NiuWifiSourceMode.SCREEN ->
                        "不录音、不保存画面。请在停车时设置和观看。"
                    NiuWifiSourceMode.CARLIFE -> "沿用原有本机 CarLife 与会话流程，不改变默认行为。"
                    else -> "独立来源只在主动点击开始后运行，不启动 CarLife，也不改变默认投屏设置。"
                },
                style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant,
            )
        } else {
            Column(
                modifier = Modifier.fillMaxWidth(),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                if (active) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Box(Modifier.size(8.dp).background(
                            if (independent.running && independent.connected) Color(0xFF34C759) else colors.primary,
                            CircleShape,
                        ))
                        Text(
                            when {
                                independent.pending -> "等待中（未投屏） · ${settings.width}×${settings.height}"
                                independent.connected -> "投屏中 · ${settings.width}×${settings.height}"
                                else -> "连接中（未投屏） · ${settings.width}×${settings.height}"
                            },
                            modifier = Modifier.weight(1f),
                            style = MaterialTheme.typography.bodyMedium,
                            color = colors.onSurface,
                        )
                        TextButton(
                            onClick = { control.stopOrCancel() },
                            colors = ButtonDefaults.textButtonColors(contentColor = colors.error),
                        ) {
                            Text(if (independent.pending) "取消等待" else "停止投屏")
                        }
                    }
                } else {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Box(
                            Modifier.size(8.dp).background(
                                if (hasPermission) Color(0xFF34C759) else colors.onSurfaceVariant,
                                CircleShape,
                            ),
                        )
                        Text(
                            if (hasPermission) "本机预览中（未投屏） · ${settings.width}×${settings.height}"
                            else "等待定位权限（未投屏） · ${settings.width}×${settings.height}",
                            modifier = Modifier.weight(1f),
                            style = MaterialTheme.typography.bodyMedium,
                            color = colors.onSurface,
                        )
                    }
                    Button(
                        onClick = { control.requestStartSelected() },
                        enabled = !control.busyOther,
                        modifier = Modifier.fillMaxWidth().heightIn(min = 44.dp),
                        shape = RoundedCornerShape(12.dp),
                    ) { Text("开始投屏") }
                }
                if (control.busyOther && !active) {
                    Text(
                        "CarLife 或其他投屏运行中，请先停止后再开始。",
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.error,
                    )
                }
            }
        }

        if (selected == NiuWifiSourceMode.SCREEN && !control.ble) NiuVideoCropControls()

        if (gpsMode) {
            if (!hasPermission) {
                Surface(
                    shape = RoundedCornerShape(14.dp),
                    color = colors.secondaryContainer,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Column(
                        Modifier.padding(12.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Text(
                            "需要位置权限",
                            fontWeight = FontWeight.Bold,
                            color = colors.onSecondaryContainer,
                        )
                        Text(
                            "允许定位后自动开始预览；不会连接仪表或开始投屏。若系统未弹出授权，请在应用权限中允许位置。",
                            style = MaterialTheme.typography.bodySmall,
                            color = colors.onSecondaryContainer,
                        )
                        Button(
                            onClick = { control.requestLocationForPreview() },
                            shape = RoundedCornerShape(12.dp),
                        ) { Text("允许定位并预览") }
                    }
                }
            }
            NiuSourcePreview(service, state, selected, Modifier.fillMaxWidth())
            if (isMap) {
                NiuMapZoomControl(nav.mapZoomStep) { NiuNavigationStore.setMapZoom(context, it) }
            }
        }

        if (isMap) {
            val rawStatus = independent.status.trim()
            val statusText = when {
                independent.pending -> rawStatus.ifBlank { "正在等待 Wi-Fi 入网或路由就绪…" }
                nav.planning -> nav.message?.takeIf { it.isNotBlank() } ?: "正在处理…"
                !nav.autoReplanNotice.isNullOrBlank() -> nav.autoReplanNotice.orEmpty()
                hasPermission && nav.error.isNullOrBlank() && liveFollow?.guidanceText != null ->
                    NiuLoc.tr(if (nav.navigationActive) "导航中" else "骑行路线") +
                        NiuLoc.tr(" · 下一步：") + liveFollow.guidanceText
                !nav.message.isNullOrBlank() -> nav.message.orEmpty()
                independent.running -> rawStatus.ifBlank { if (independent.connected) "投屏中" else "正在连接…" }
                rawStatus.isNotBlank() && !rawStatus.startsWith("未开始") -> rawStatus
                !hasPermission -> "需要位置权限后才能开启本机预览"
                stats.hasRecentFix -> "本机预览中 · 定位有效"
                else -> "本机预览中 · 等待有效定位"
            }
            val statusFailed = !independent.running && (
                statusText.contains("失败") || statusText.contains("无法") ||
                    statusText.contains("错误") || statusText.contains("超时")
                )
            Column(
                modifier = Modifier.fillMaxWidth(),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(
                        statusText,
                        modifier = Modifier.weight(1f),
                        style = MaterialTheme.typography.bodyMedium,
                        color = if (statusFailed) colors.error else colors.primary,
                    )
                    if (nav.planning) {
                        TextButton(onClick = { NiuNavigationStore.cancelPending() }) { Text("取消") }
                    }
                }
                control.localMessage?.takeIf { it.isNotBlank() }?.let {
                    Text(it, style = MaterialTheme.typography.bodySmall, color = colors.error)
                }
                independent.detail.takeIf { it.isNotBlank() }?.let {
                    Text(it, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                }
                nav.error?.takeIf { it.isNotBlank() }?.let {
                    Text(it, style = MaterialTheme.typography.bodySmall, color = colors.error)
                }
                nav.basemapStatus?.takeIf { it.isNotBlank() }?.let {
                    Text(it, style = MaterialTheme.typography.bodySmall, color = warningColor)
                }
            }
            NiuRouteOptionsRow(nav, Modifier.fillMaxWidth())
            NiuNavigationSections(
                model = state.model,
                control = control,
                nav = nav,
                stats = stats,
                gpsStatus = gpsStatus,
                hasPermission = hasPermission,
                warningColor = warningColor,
                reconnectGuidance = if (independent.mode == selected) independent.reconnectGuidance else "",
                outputSummary = if (control.ble) "蓝牙 JPEG ${settings.width}×${settings.height}"
                    else "输出 ${settings.width}×${settings.height} · ${settings.effectiveFps()} FPS",
            )
        } else {
            val rawStatus = independent.status.trim()
            val statusText = when {
                independent.pending -> rawStatus.ifBlank { "正在等待 Wi-Fi 入网或路由就绪…" }
                independent.running -> rawStatus.ifBlank { if (independent.connected) "投屏中" else "正在连接…" }
                rawStatus.isNotBlank() && !rawStatus.startsWith("未开始") -> rawStatus
                selected == NiuWifiSourceMode.DASHBOARD ->
                    if (hasPermission) "本机预览中（未投屏）" else "等待定位权限（未投屏）"
                selected == NiuWifiSourceMode.CARLIFE && state.carLifeRunning -> "CarLife 运行中"
                selected == NiuWifiSourceMode.CARLIFE -> "CarLife 未启动"
                else -> "未开始独立投屏"
            }
            val statusFailed = !independent.running && (
                statusText.contains("失败") || statusText.contains("无法") ||
                    statusText.contains("错误") || statusText.contains("超时")
                )
            Column(
                modifier = Modifier.fillMaxWidth(),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Text(
                    statusText,
                    style = MaterialTheme.typography.bodyMedium,
                    color = if (statusFailed) colors.error else colors.primary,
                )
                control.localMessage?.takeIf { it.isNotBlank() }?.let {
                    Text(it, style = MaterialTheme.typography.bodySmall, color = colors.error)
                }
                independent.detail.takeIf { it.isNotBlank() }?.let {
                    Text(it, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                }
                if (control.busyOther && !active) {
                    Text(
                        "CarLife 或其他投屏运行中，请先停止后再开始。",
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.error,
                    )
                }
                if (independent.pending) {
                    Text(
                        "等待 Wi-Fi 入网或路由就绪；可点击取消等待，超时或失败会自动释放本次授权。",
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                }
                if (selected != NiuWifiSourceMode.CARLIFE &&
                    independent.mode == selected &&
                    independent.reconnectGuidance.isNotBlank() &&
                    (statusFailed || independent.status.contains("断开") || independent.status.contains("中断"))
                ) {
                    Text(
                        independent.reconnectGuidance,
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                }
            }
            Text(
                "输出 ${settings.width}×${settings.height} · ${settings.effectiveFps()} FPS",
                style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant,
            )
            if (selected == NiuWifiSourceMode.DASHBOARD) {
                NiuDashboardSections(
                    nav, stats, hasPermission,
                    targetWidth = settings.width, targetHeight = settings.height,
                )
            }
            if (!isTopControl) {
                Button(
                    onClick = { control.requestStartSelected() },
                    enabled = active || (selected == NiuWifiSourceMode.CARLIFE && state.carLifeRunning) || !control.busyOther,
                    modifier = Modifier.fillMaxWidth().heightIn(min = 46.dp),
                    shape = RoundedCornerShape(14.dp),
                ) {
                    Text(
                        when {
                            independent.pending -> "取消等待"
                            independent.running -> "停止独立投屏"
                            selected == NiuWifiSourceMode.CARLIFE && state.carLifeRunning -> "停止 CarLife"
                            selected == NiuWifiSourceMode.CARLIFE -> "启动 CarLife"
                            else -> niuSourceStartButtonTitle(selected)
                        },
                    )
                }
            }
        }
    }
}

@Composable
private fun NiuDashPhotoOverlaySlider(
    options: NiuDashOptions,
    isNight: Boolean,
    onPercentChange: (Int) -> Unit,
) {
    val percent = NiuDashPhotoOverlay.percent(
        day = options.photoOverlayDayPercent,
        night = options.photoOverlayNightPercent,
        isNight = isNight,
    )
    val status = NiuLoc.template(if (isNight) "夜间 · 黑色 {1}%" else "日间 · 白色 {1}%", percent)
    val colors = MaterialTheme.colorScheme
    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(
                "整图遮罩",
                style = MaterialTheme.typography.bodySmall,
                fontWeight = FontWeight.SemiBold,
                color = colors.onSurfaceVariant,
                modifier = Modifier.weight(1f),
            )
            RawText(
                status,
                style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant,
                textAlign = TextAlign.End,
            )
        }
        Slider(
            value = percent.toFloat(),
            onValueChange = { value ->
                onPercentChange(NiuDashPhotoOverlay.clamped(kotlin.math.round(value).toInt()))
            },
            valueRange = NIU_DASH_PHOTO_OVERLAY_MIN_PERCENT.toFloat()..
                NIU_DASH_PHOTO_OVERLAY_MAX_PERCENT.toFloat(),
            modifier = Modifier.fillMaxWidth().semantics {
                contentDescription = NiuLoc.tr("整图遮罩")
                stateDescription = status
            },
        )
    }
}

@Composable
private fun NiuDashboardSections(
    nav: NiuNavigationState,
    stats: NiuRideStats,
    hasPermission: Boolean,
    targetWidth: Int,
    targetHeight: Int,
) {
    val context = LocalContext.current
    val configuration = LocalConfiguration.current
    val systemDark = (configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
    NiuDashPrefs.ensureLoaded(context)
    val options by NiuDashPrefs.options.collectAsState()
    val dashPhotos by NiuDashPhotos.images.collectAsState()
    val cloudRevision by NiuDashCloud.revision.collectAsState()
    val effectiveDark = niuDashIsNight(options, systemDark)
    val values = remember(stats, options, cloudRevision) {
        NiuDashData.read(context.applicationContext, stats, options)
    }
    val colors = MaterialTheme.colorScheme
    val masterOn = niuDashMaskEnabled(options)

    NiuCard {
        Column(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(
                "骑行仪表",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.Bold,
                color = colors.onSurface,
            )
            Text(
                "显示模式",
                style = MaterialTheme.typography.bodySmall,
                fontWeight = FontWeight.SemiBold,
                color = colors.onSurfaceVariant,
            )
            NiuSegmentedPillBar(
                labels = listOf("自动" to "自动", "日间" to "日间", "夜间" to "夜间"),
                selectedIndex = options.mode.coerceIn(0, 2),
                enabled = true,
            ) { index -> NiuDashPrefs.setOptions(context, options.copy(mode = index)) }
            Text(
                when (options.mode) {
                    0 -> "跟随系统 · 当前${if (systemDark) "夜间" else "日间"}"
                    1 -> "固定日间模式"
                    else -> "固定夜间模式"
                },
                style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant,
            )
            Text(
                "背景设置",
                style = MaterialTheme.typography.bodySmall,
                fontWeight = FontWeight.SemiBold,
                color = colors.onSurfaceVariant,
            )
            Row(
                Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                val scenes = listOf(0 to "雪山", 1 to "日落余晖", 2 to "纯黑")
                scenes.forEach { (sceneValue, label) ->
                    val selected = options.scene == sceneValue
                    Column(
                        Modifier.weight(1f).selectable(selected = selected, role = Role.RadioButton) {
                            NiuDashPrefs.setOptions(context, options.copy(scene = sceneValue))
                        },
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Box(
                            Modifier.fillMaxWidth().aspectRatio(NIU_DASH_BACKGROUND_THUMBNAIL_ASPECT)
                                .border(
                                    if (selected) 2.dp else 1.dp,
                                    if (selected) colors.primary else colors.outlineVariant,
                                    RoundedCornerShape(9.dp),
                                )
                                .clip(RoundedCornerShape(9.dp))
                                .background(Color.Black),
                        ) {
                            AndroidView(
                                modifier = Modifier.fillMaxSize(),
                                factory = { ctx -> NiuDashSceneThumbView(ctx) },
                                update = { view -> view.setSceneState(sceneValue, effectiveDark) },
                            )
                        }
                        Text(
                            label,
                            style = MaterialTheme.typography.bodySmall,
                            fontWeight = if (selected) FontWeight.Bold else FontWeight.Normal,
                            color = if (selected) colors.primary else colors.onSurfaceVariant,
                            textAlign = TextAlign.Center,
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                }
            }
            NiuDashPhotoPicker(options.scene, targetWidth, targetHeight)
            if (options.scene in NIU_DASH_CUSTOM_SCENES && dashPhotos[options.scene] != null) {
                NiuDashPhotoOverlaySlider(
                    options = options,
                    isNight = effectiveDark,
                ) { percent ->
                    val latest = NiuDashPrefs.options.value
                    val isNight = niuDashIsNight(latest, systemDark)
                    val next = NiuDashPhotoOverlay.updated(latest, isNight, percent)
                    if (next != latest) NiuDashPrefs.setOptions(context, next)
                }
            }
            HorizontalDivider(thickness = 0.5.dp, color = colors.outlineVariant)
            BoxWithConstraints(Modifier.fillMaxWidth()) {
                val narrow = maxWidth < 340.dp
                if (narrow) {
                    Column(
                        Modifier.fillMaxWidth(),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        NiuDashSourceControl(
                            title = "电量来源",
                            labels = listOf("BMS" to "BMS", "云端" to "云端"),
                            selectedIndex = if (options.cloudSoc) 1 else 0,
                            modifier = Modifier.fillMaxWidth(),
                        ) { index ->
                            NiuDashPrefs.setOptions(context, options.copy(cloudSoc = index == 1))
                            if (index == 1) NiuDashData.requestCloudRefresh(context)
                        }
                        NiuDashSourceControl(
                            title = "预计续航",
                            labels = listOf("实时" to "实时", "云端" to "云端"),
                            selectedIndex = if (options.cloudRange) 1 else 0,
                            modifier = Modifier.fillMaxWidth(),
                        ) { index ->
                            NiuDashPrefs.setOptions(context, options.copy(cloudRange = index == 1))
                            if (index == 1) NiuDashData.requestCloudRefresh(context)
                        }
                    }
                } else {
                    Row(
                        Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        NiuDashSourceControl(
                            title = "电量来源",
                            labels = listOf("BMS" to "BMS", "云端" to "云端"),
                            selectedIndex = if (options.cloudSoc) 1 else 0,
                            modifier = Modifier.weight(1f),
                        ) { index ->
                            NiuDashPrefs.setOptions(context, options.copy(cloudSoc = index == 1))
                            if (index == 1) NiuDashData.requestCloudRefresh(context)
                        }
                        NiuDashSourceControl(
                            title = "预计续航",
                            labels = listOf("实时" to "实时", "云端" to "云端"),
                            selectedIndex = if (options.cloudRange) 1 else 0,
                            modifier = Modifier.weight(1f),
                        ) { index ->
                            NiuDashPrefs.setOptions(context, options.copy(cloudRange = index == 1))
                            if (index == 1) NiuDashData.requestCloudRefresh(context)
                        }
                    }
                }
            }
            val cloudSocVisible = options.cloudSoc
            val cloudRangeVisible = options.cloudRange && niuDashBitVisible(options, NIU_DASH_BIT_RANGE)
            val batteryCloudVisible = cloudSocVisible || cloudRangeVisible
            val wheelVisible = options.wheelPressure || options.wheelTemperature
            if (batteryCloudVisible || wheelVisible) {
                val cloudNotes = buildList {
                    if (batteryCloudVisible) {
                        add(values.cloudNote.trim().ifEmpty { NIU_CLOUD_LOADING_NOTE })
                    }
                    if (wheelVisible) {
                        add(NiuLoc.tr(values.wheelNote.trim()).ifEmpty { NiuLoc.tr(NIU_WHEEL_LOADING_NOTE) })
                    }
                }
                Row(
                    Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(
                        cloudNotes.distinct().joinToString("\n"),
                        modifier = Modifier.weight(1f),
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                    TextButton(onClick = { NiuDashData.requestCloudRefresh(context) }) { Text("刷新云端数据") }
                }
            }
            if (!options.cloudSoc) {
                Row(
                    Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    Text(
                        "电池与 BMS",
                        style = MaterialTheme.typography.bodyMedium,
                        fontWeight = FontWeight.Bold,
                        color = colors.onSurface,
                        modifier = Modifier.weight(1f),
                    )
                    Switch(
                        checked = masterOn,
                        onCheckedChange = { NiuDashPrefs.setMaster(context, it) },
                    )
                }
                val fields = listOf(
                    0 to "电量",
                    1 to "预计续航",
                    2 to "平均能耗",
                    3 to "电流",
                    4 to "内阻差",
                    5 to "压差",
                )
                fields.chunked(2).forEach { rowItems ->
                    Row(
                        Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        rowItems.forEach { (bit, label) ->
                            Row(
                                Modifier.weight(1f),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(4.dp),
                            ) {
                                Text(
                                    label,
                                    modifier = Modifier.weight(1f),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = if (masterOn) colors.onSurface else colors.onSurfaceVariant,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                Switch(
                                    checked = masterOn && niuDashBitVisible(options, bit),
                                    onCheckedChange = { checked -> NiuDashPrefs.setBit(context, bit, checked) },
                                    enabled = masterOn,
                                )
                            }
                        }
                    }
                }
                if (!masterOn) {
                    Text(
                        "电池信息已隐藏，重新开启可恢复之前的选择。",
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                } else {
                    val rangeVisible = niuDashBitVisible(options, NIU_DASH_BIT_RANGE)
                    val energyVisible = niuDashBitVisible(options, NIU_DASH_BIT_ENERGY)
                    if (energyVisible || (rangeVisible && !options.cloudRange)) {
                        Text(
                            "实时续航和平均能耗需同一块电池累计 200 km 有效骑行数据。",
                            style = MaterialTheme.typography.bodySmall,
                            color = colors.onSurfaceVariant,
                        )
                    }
                    if (niuDashBitVisible(options, NIU_DASH_BIT_RESISTANCE)) {
                        Text(
                            "内阻差取自 JK 保护板各通道电阻读数，可能包含采样线电阻，不等同于电芯实测内阻。",
                            style = MaterialTheme.typography.bodySmall,
                            color = colors.onSurfaceVariant,
                        )
                    }
                }
            }
            Text(
                "胎压与胎温",
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.SemiBold,
                color = colors.onSurface,
            )
            Row(
                Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                listOf<Triple<String, Boolean, (Boolean) -> Unit>>(
                    Triple("胎压", options.wheelPressure, { checked: Boolean ->
                        NiuDashPrefs.setOptions(context, options.copy(wheelPressure = checked))
                        if (checked || options.wheelTemperature) NiuDashData.requestCloudRefresh(context)
                    }),
                    Triple("胎温", options.wheelTemperature, { checked: Boolean ->
                        NiuDashPrefs.setOptions(context, options.copy(wheelTemperature = checked))
                        if (checked || options.wheelPressure) NiuDashData.requestCloudRefresh(context)
                    }),
                ).forEach { (label, checked, onChange) ->
                    Row(
                        Modifier.weight(1f),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Text(
                            label,
                            modifier = Modifier.weight(1f),
                            style = MaterialTheme.typography.bodySmall,
                            color = colors.onSurface,
                            maxLines = 2,
                        )
                        Switch(checked = checked, onCheckedChange = onChange)
                    }
                }
            }
            Text(
                "胎压和胎温来自小牛云端，需要登录小牛账号并绑定车辆，且车辆传感器支持并由云端提供数据。",
                style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant,
            )
            HorizontalDivider(thickness = 0.5.dp, color = colors.outlineVariant)
            Row(
                Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    "仪表天气",
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = colors.onSurface,
                    modifier = Modifier.weight(1f),
                )
                Switch(
                    checked = nav.dashboardWeatherConsent,
                    onCheckedChange = { NiuNavigationStore.setDashboardWeatherConsent(it, context) },
                )
            }
            if (nav.dashboardWeatherConsent) {
                val weather = nav.dashboardWeather
                val weatherStatus = nav.dashboardWeatherStatus
                val status = when {
                    !hasPermission -> "需要允许定位后才能获取 Open-Meteo 天气。"
                    !weatherStatus.isNullOrBlank() -> weatherStatus
                    weather == null -> "已开启：等待有效定位（GPS 10 分钟内 / 网络 30 分钟内）后自动获取 Open-Meteo 天气。"
                    else -> "当前天气（Open-Meteo）：${weather.weather.ifBlank { "—" }} ${niuDashWeatherTemperature(weather)}（20 分钟或移动 3 km 后刷新）"
                }
                Text(
                    status,
                    style = MaterialTheme.typography.bodySmall,
                    color = when {
                        weatherStatus.isNullOrBlank() -> colors.onSurfaceVariant
                        weatherStatus.startsWith("正在") -> colors.primary
                        else -> colors.error
                    },
                )
            }
        }
    }
}

@Composable
private fun NiuDashSourceControl(
    title: String,
    labels: List<Pair<String, String>>,
    selectedIndex: Int,
    modifier: Modifier = Modifier,
    onSelected: (Int) -> Unit,
) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(
            title,
            style = MaterialTheme.typography.bodySmall,
            fontWeight = FontWeight.SemiBold,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        NiuSegmentedPillBar(
            labels = labels,
            selectedIndex = selectedIndex,
            enabled = true,
            modifier = Modifier.fillMaxWidth(),
            onSelected = onSelected,
        )
    }
}

@Composable
private fun NiuNavigationSections(
    model: InstrumentModel,
    control: NiuIndependentControl,
    nav: NiuNavigationState,
    stats: NiuRideStats,
    gpsStatus: String,
    hasPermission: Boolean,
    warningColor: Color,
    reconnectGuidance: String,
    outputSummary: String,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val uriHandler = LocalUriHandler.current
    val signingSha1 = remember(context) { niuSigningCertificateSha1(context) }
    val colors = MaterialTheme.colorScheme
    var keywords by remember { mutableStateOf("") }
    var city by remember { mutableStateOf("") }
    var showCityFilter by remember { mutableStateOf(false) }
    var showAllRecents by remember { mutableStateOf(false) }
    var confirmClearRecents by remember { mutableStateOf(false) }
    var showKeyHelp by remember { mutableStateOf(false) }
    var showSdkInfo by remember { mutableStateOf(false) }
    var showRouteInfo by remember { mutableStateOf(false) }
    var isEditingDestination by remember { mutableStateOf(false) }
    val gpxLauncher = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) {
            scope.launch {
                val previousRoute = NiuNavigationStore.state.value.route
                NiuNavigationStore.loadGpx(context, uri)
                val state = NiuNavigationStore.state.value
                if (state.route != null && state.route !== previousRoute && !state.planning && state.error == null) {
                    isEditingDestination = false
                    keywords = ""
                    NiuNavigationStore.clearPois()
                }
            }
        }
    }
    val mode = nav.vehicleMode
    val readyForOnline = nav.onlineConsent && control.key.isNotBlank() && !nav.planning
    val route = nav.route
    val routeReady = route != null
    val showDestinationReady = routeReady && !isEditingDestination
    val destinationName = remember(nav.routeDestination, nav.recentDestinations, nav.route) {
        val destination = nav.routeDestination
        if (destination != null) {
            val key = niuLocationKey(destination.latitude, destination.longitude)
            nav.recentDestinations.firstOrNull { it.locationKey == key }?.name
                ?.takeIf { it.isNotBlank() } ?: "已选目的地"
        } else {
            when {
                nav.route == null -> "已选目的地"
                nav.route?.vehicleMode == null -> "GPX 离线路线"
                else -> "已选目的地"
            }
        }
    }
    val recents = nav.recentDestinations
    val showRecents = recents.isNotEmpty() && !showDestinationReady && !nav.planning && nav.pois.isEmpty()

    fun planDestination(poi: NiuPoi) {
        scope.launch {
            val previousRoute = NiuNavigationStore.state.value.route
            val previousDestination = NiuNavigationStore.state.value.routeDestination
            NiuNavigationStore.planTo(context, control.key, poi)
            val state = NiuNavigationStore.state.value
            val plannedNewRoute = state.route != null && !state.planning && state.error == null &&
                state.routeDestination != null &&
                (state.route !== previousRoute || state.routeDestination != previousDestination)
            if (plannedNewRoute) {
                isEditingDestination = false
                keywords = ""
                NiuNavigationStore.clearPois()
            }
        }
    }

    NiuCard {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Icon(
                Icons.Outlined.LocationOn,
                contentDescription = null,
                tint = colors.primary,
                modifier = Modifier.size(20.dp),
            )
            Text("我的位置", style = MaterialTheme.typography.bodyLarge, color = colors.onSurface)
        }
        HorizontalDivider(
            modifier = Modifier.padding(horizontal = 12.dp),
            thickness = 0.5.dp,
            color = colors.outlineVariant,
        )
        if (showDestinationReady) {
            Row(
                modifier = Modifier.fillMaxWidth().padding(start = 12.dp, end = 8.dp, top = 10.dp, bottom = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Icon(
                    Icons.Outlined.LocationOn,
                    contentDescription = null,
                    tint = colors.error,
                    modifier = Modifier.size(20.dp),
                )
                RawText(
                    destinationName,
                    modifier = Modifier.weight(1f),
                    style = MaterialTheme.typography.bodyLarge,
                    color = colors.onSurface,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                TextButton(
                    onClick = {
                        isEditingDestination = true
                        keywords = ""
                        NiuNavigationStore.clearPois()
                    },
                ) { Text("更换") }
            }
        } else {
            Row(
                modifier = Modifier.fillMaxWidth().padding(start = 12.dp, end = 4.dp, top = 4.dp, bottom = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Icon(
                    Icons.Outlined.LocationOn,
                    contentDescription = null,
                    tint = colors.error,
                    modifier = Modifier.size(20.dp),
                )
                BasicTextField(
                    value = keywords,
                    onValueChange = { value ->
                        keywords = value.take(80)
                        if (nav.pois.isNotEmpty() || nav.planning) NiuNavigationStore.clearPois()
                    },
                    singleLine = true,
                    textStyle = MaterialTheme.typography.bodyLarge.copy(color = colors.onSurface),
                    cursorBrush = SolidColor(colors.primary),
                    modifier = Modifier.weight(1f),
                    decorationBox = { inner ->
                        Box(
                            Modifier.heightIn(min = 44.dp),
                            contentAlignment = Alignment.CenterStart,
                        ) {
                            if (keywords.isEmpty()) {
                                Text(
                                    "输入目的地",
                                    style = MaterialTheme.typography.bodyLarge,
                                    color = colors.onSurfaceVariant,
                                )
                            }
                            inner()
                        }
                    },
                )
                IconButton(
                    onClick = {
                        NiuNavigationStore.rememberSessionKey(control.key)
                        scope.launch {
                            NiuNavigationStore.search(
                                context,
                                control.key,
                                keywords,
                                city.trim().ifBlank { null },
                            )
                        }
                    },
                    enabled = readyForOnline && keywords.isNotBlank(),
                    modifier = Modifier.size(40.dp),
                ) {
                    Icon(
                        Icons.Outlined.Search,
                        contentDescription = NiuLoc.tr("搜索终点"),
                        tint = if (readyForOnline && keywords.isNotBlank()) colors.primary
                        else colors.onSurfaceVariant.copy(alpha = 0.5f),
                    )
                }
            }
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                TextButton(
                    onClick = { showCityFilter = !showCityFilter },
                    modifier = Modifier.weight(1f),
                ) {
                    if (city.isBlank()) Text("城市筛选（可选）")
                    else RawText(NiuLoc.template("城市筛选：{1}", city))
                }
                if (routeReady) {
                    TextButton(
                        onClick = {
                            isEditingDestination = false
                            keywords = ""
                            NiuNavigationStore.clearPois()
                        },
                    ) { Text("取消") }
                }
            }
            if (showCityFilter) {
                NiuCompactTextField(
                    value = city,
                    onValueChange = { city = it.take(40) },
                    placeholder = "城市（可选）",
                    modifier = Modifier.fillMaxWidth().padding(start = 12.dp, end = 12.dp, bottom = 8.dp),
                )
            }
            if (nav.pois.isNotEmpty()) {
                HorizontalDivider(thickness = 0.5.dp, color = colors.outlineVariant)
                nav.pois.forEach { poi ->
                    Row(
                        modifier = Modifier.fillMaxWidth()
                            .clickable(enabled = readyForOnline) { planDestination(poi) }
                            .padding(horizontal = 12.dp, vertical = 10.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Icon(
                            Icons.Outlined.LocationOn,
                            contentDescription = null,
                            tint = colors.primary,
                            modifier = Modifier.size(18.dp),
                        )
                        Column(Modifier.weight(1f)) {
                            RawText(
                                poi.name,
                                style = MaterialTheme.typography.bodyMedium,
                                color = colors.onSurface,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            val distance = stats.position?.takeIf { stats.hasRecentFix && it.isValid }?.let {
                                NiuLoc.tr("直线 ") + niuFormatDistance(niuDistanceMeters(it, poi.location))
                            }
                            val detail = listOfNotNull(distance, poi.address.takeIf { it.isNotBlank() })
                                .joinToString(" · ").ifEmpty {
                                    String.format(java.util.Locale.ROOT, "%.5f, %.5f", poi.location.latitude, poi.location.longitude)
                                }
                            RawText(detail, style = MaterialTheme.typography.bodySmall,
                                color = colors.onSurfaceVariant, maxLines = 2, overflow = TextOverflow.Ellipsis)
                        }
                    }
                }
            }
        }
    }

    if (showRecents) {
        Column(
            modifier = Modifier.fillMaxWidth(),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Text(
                    "最近目的地",
                    modifier = Modifier.weight(1f).padding(start = 4.dp),
                    style = MaterialTheme.typography.labelLarge,
                    color = colors.onSurfaceVariant,
                )
                TextButton(onClick = { showAllRecents = !showAllRecents }) {
                    Text(if (showAllRecents) "收起" else "查看全部")
                }
                if (showAllRecents) {
                    TextButton(
                        onClick = { confirmClearRecents = true },
                        colors = ButtonDefaults.textButtonColors(contentColor = colors.error),
                    ) { Text("清空") }
                }
            }
            if (confirmClearRecents) {
                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        "确认清空全部最近目的地？",
                        modifier = Modifier.weight(1f),
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                    TextButton(onClick = {
                        confirmClearRecents = false
                        showAllRecents = false
                        NiuNavigationStore.clearRecentDestinations(context)
                    }) { Text("确认清空") }
                    TextButton(onClick = { confirmClearRecents = false }) { Text("取消") }
                }
            }
            val visibleRecents = if (showAllRecents) recents.take(NIU_RECENT_DESTINATIONS_LIMIT)
            else recents.take(NIU_RECENT_DESTINATIONS_COLLAPSED)
            visibleRecents.forEach { recent ->
                Surface(
                    shape = RoundedCornerShape(12.dp),
                    color = colors.surface,
                    tonalElevation = 0.dp,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth()
                            .clickable(enabled = readyForOnline && !nav.planning) {
                                planDestination(recent.toPoi())
                            }
                            .padding(start = 12.dp, end = 4.dp, top = 8.dp, bottom = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Icon(
                            Icons.Outlined.LocationOn,
                            contentDescription = null,
                            tint = colors.onSurfaceVariant,
                            modifier = Modifier.size(18.dp),
                        )
                        Column(Modifier.weight(1f)) {
                            RawText(
                                recent.name,
                                style = MaterialTheme.typography.bodyMedium,
                                color = colors.onSurface,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            if (recent.address.isNotBlank()) {
                                RawText(
                                    recent.address,
                                    style = MaterialTheme.typography.bodySmall,
                                    color = colors.onSurfaceVariant,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                        IconButton(
                            onClick = { NiuNavigationStore.deleteRecentDestination(context, recent) },
                            modifier = Modifier.size(36.dp),
                        ) {
                            Icon(
                                Icons.Outlined.Close,
                                contentDescription = NiuLoc.tr("删除"),
                                tint = colors.onSurfaceVariant,
                                modifier = Modifier.size(18.dp),
                            )
                        }
                    }
                }
            }
        }
    }

    if (route != null) {
        Column(
            modifier = Modifier.fillMaxWidth(),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            route.restrictionNote?.takeIf { it.isNotBlank() }?.let { note ->
                RawText(
                    NiuLoc.tr("限行提示：") + note,
                    style = MaterialTheme.typography.bodySmall,
                    color = if (note.contains("未知")) colors.error else warningColor,
                )
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                if (nav.navigationActive) {
                    Button(
                        onClick = { NiuNavigationStore.stopNavigation() },
                        modifier = Modifier.weight(1f).heightIn(min = 44.dp),
                        shape = RoundedCornerShape(12.dp),
                    ) { Text("结束导航") }
                } else {
                    Button(
                        onClick = { NiuNavigationStore.startNavigation() },
                        enabled = route.points.size >= 2 && !nav.planning,
                        modifier = Modifier.weight(1f).heightIn(min = 44.dp),
                        shape = RoundedCornerShape(12.dp),
                    ) { Text("开始导航") }
                }
                OutlinedButton(
                    onClick = {
                        NiuNavigationStore.clearRoute()
                        isEditingDestination = false
                        keywords = ""
                        showAllRecents = false
                        confirmClearRecents = false
                    },
                    modifier = Modifier.weight(1f).heightIn(min = 44.dp),
                    shape = RoundedCornerShape(12.dp),
                ) { Text("清除路线") }
            }
        }
    }

    NiuCard {
        Column(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    "路线服务",
                    modifier = Modifier.weight(1f),
                    style = MaterialTheme.typography.labelLarge,
                    color = colors.onSurfaceVariant,
                )
                Text(
                    "高德 Web / GPX",
                    style = MaterialTheme.typography.labelSmall,
                    color = colors.onSurfaceVariant,
                )
            }
            Text(
                "地图显示模式",
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.SemiBold,
                color = colors.onSurface,
            )
            NiuSegmentedPillBar(
                labels = NiuMapAppearanceMode.entries.map { it.title to it.title },
                selectedIndex = nav.mapAppearanceMode.ordinal,
                enabled = true,
            ) { index ->
                val mode = NiuMapAppearanceMode.entries[index]
                NiuNavigationStore.setMapAppearanceMode(context, mode)
            }
            Text(
                "自动跟随系统外观；日间/夜间仅影响独立地图底图、路线与指引配色，不改变骑行仪表或 CarLife。",
                style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant,
            )
        }
    }

    NiuCard {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text("显示速度", style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold,
                color = colors.onSurface, modifier = Modifier.weight(1f))
            Switch(
                checked = nav.showMapSpeed,
                onCheckedChange = { NiuNavigationStore.setShowMapSpeed(context, it) },
            )
        }
    }

    if (model == InstrumentModel.NIU_BLE) {
        NiuCard {
            Column(modifier = Modifier.fillMaxWidth()) {
                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text("对齐仪表白点并隐藏车辆箭头", style = MaterialTheme.typography.bodyMedium,
                        fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                    Switch(checked = nav.useBleWhiteDot,
                        onCheckedChange = { NiuNavigationStore.setUseBleWhiteDot(context, it) })
                }
                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text("使用小牛导航提示", style = MaterialTheme.typography.bodyMedium,
                        fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                    Switch(checked = nav.useBleNiuNavigationPrompt,
                        onCheckedChange = { NiuNavigationStore.setUseBleNiuNavigationPrompt(context, it) })
                }
            }
        }
    }

    NiuCard {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(
                "信息框透明度",
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.SemiBold,
                color = colors.onSurface,
            )
            Slider(
                value = nav.mapInfoBoxTransparencyPercent.toFloat(),
                onValueChange = { value ->
                    NiuNavigationStore.setMapInfoBoxTransparency(context, kotlin.math.round(value).toInt())
                },
                valueRange = 0f..100f,
                modifier = Modifier.weight(1f),
            )
            Text(
                "${nav.mapInfoBoxTransparencyPercent}%",
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.SemiBold,
                color = colors.primary,
            )
        }
    }

    NiuCard {
        Column(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    "地图天气",
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = colors.onSurface,
                    modifier = Modifier.weight(1f),
                )
                Switch(
                    checked = nav.mapWeatherConsent,
                    onCheckedChange = { NiuNavigationStore.setMapWeatherConsent(it, context) },
                )
            }
            if (nav.mapWeatherConsent) {
                val shift = nav.weatherLeftPx[model] ?: 0
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("天气左移", style = MaterialTheme.typography.bodyMedium)
                    Slider(
                        value = shift.toFloat(),
                        onValueChange = { NiuNavigationStore.setWeatherLeftPx(context, model, kotlin.math.round(it).toInt()) },
                        valueRange = 0f..NiuMapAppearancePrefs.MAX_WEATHER_LEFT_PX.toFloat(),
                        modifier = Modifier.weight(1f),
                    )
                    Text("$shift px", style = MaterialTheme.typography.bodyMedium, color = colors.primary)
                }
                val vertical = nav.weatherDownPx[model] ?: NiuMapAppearancePrefs.defaultWeatherDownPx(model)
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("上下偏移", style = MaterialTheme.typography.bodyMedium)
                    Slider(
                        value = vertical.toFloat(),
                        onValueChange = { NiuNavigationStore.setWeatherDownPx(context, model, kotlin.math.round(it).toInt()) },
                        valueRange = -NiuMapAppearancePrefs.MAX_WEATHER_DOWN_PX.toFloat()..NiuMapAppearancePrefs.MAX_WEATHER_DOWN_PX.toFloat(),
                        modifier = Modifier.weight(1f),
                    )
                    Text((if (vertical < 0) NiuLoc.tr("上 ") else if (vertical > 0) NiuLoc.tr("下 ") else "") + kotlin.math.abs(vertical) + " px", style = MaterialTheme.typography.bodyMedium, color = colors.primary)
                }
                val issue = if (!hasPermission) "需要允许定位后才能获取 Open-Meteo 天气。"
                    else nav.weatherStatus?.takeUnless { it.isBlank() || it.startsWith("正在") }
                if (issue != null) Text(issue, style = MaterialTheme.typography.bodySmall, color = colors.error)
            }
        }
    }

    NiuCard {
        Column(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Row(
                Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    NIU_BASEMAP_CACHE_TITLE,
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = colors.onSurface,
                    modifier = Modifier.weight(1f),
                )
                Switch(
                    checked = nav.basemapCacheEnabled,
                    onCheckedChange = { NiuNavigationStore.setBasemapCacheEnabled(context, it) },
                )
            }
            Text(
                NIU_BASEMAP_CACHE_DESCRIPTION,
                style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant,
            )
        }
    }

    NiuCard {
        Column(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text("高德出行方式", style = MaterialTheme.typography.labelLarge,
                color = colors.onSurfaceVariant)
            NiuSegmentedPillBar(
                labels = listOf(
                    "自行车" to "自行车",
                    "电动自行车" to "电自",
                    "摩托车" to "摩托",
                ),
                selectedIndex = mode.ordinal,
                enabled = true,
            ) { index ->
                val candidate = NiuRideVehicleMode.entries[index]
                if (candidate != mode) {
                    NiuNavigationStore.selectVehicleMode(candidate)
                    NiuRideModePrefs.select(context, candidate)
                }
            }
            if (mode == NiuRideVehicleMode.MOTORCYCLE) {
                var plateWarning by remember { mutableStateOf(false) }
                var edited by remember { mutableStateOf(false) }
                LaunchedEffect(Unit) {
                    val restored = withContext(Dispatchers.IO) { NiuMotorPlateStore.load(context) }
                    if (!edited && NiuNavigationStore.state.value.motorcyclePlate.isBlank()) {
                        when (restored) {
                            is NiuAmapKeyLoadResult.Restored -> NiuNavigationStore.restoreMotorcyclePlate(restored.key)
                            NiuAmapKeyLoadResult.Failed -> plateWarning = true
                            NiuAmapKeyLoadResult.Missing -> Unit
                        }
                    }
                }
                fun editPlate(raw: String) {
                    edited = true
                    val value = raw.trim().take(32)
                    NiuNavigationStore.updateMotorcyclePlate(value)
                    NiuMotorPlateStore.saveAsync(context, value) { saved ->
                        scope.launch { plateWarning = !saved }
                    }
                }
                NiuCompactTextField(
                    value = nav.motorcyclePlate,
                    onValueChange = { editPlate(it) },
                    placeholder = "号牌（可选，本机加密保存）",
                    modifier = Modifier.fillMaxWidth(),
                )
                if (plateWarning) Text("无法读写本机加密号牌，请检查后重试。", color = colors.error)
                if (nav.motorcyclePlate.isNotBlank()) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Text(
                            "同意在摩托车算路和偏航重算时向高德发送号牌，用于限行判断。",
                            modifier = Modifier.weight(1f),
                            style = MaterialTheme.typography.bodySmall,
                            color = colors.onSurface,
                        )
                        Checkbox(
                            checked = nav.motorcyclePlateConsent,
                            onCheckedChange = { NiuNavigationStore.setMotorcyclePlateConsent(it) },
                        )
                    }
                    if (!nav.motorcyclePlateConsent) {
                        Text(
                            "未同意时不会发送号牌，也不按号牌校验限行。",
                            style = MaterialTheme.typography.bodySmall,
                            color = colors.onSurfaceVariant,
                        )
                    }
                    TextButton(onClick = { editPlate("") }) { Text("清除号牌") }
                }
            }
            Text(
                "电轻摩、电摩请选择摩托车。",
                style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant,
            )
            NiuCompactTextField(
                value = control.key,
                onValueChange = { control.updateKey(it) },
                placeholder = "高德 Web 服务 Key（自备，仅本机加密保存）",
                visualTransformation = PasswordVisualTransformation(),
                modifier = Modifier.fillMaxWidth(),
            )
            Text(
                "Key 仅加密保存在本机，不写入日志或备份。下方的同意选项会保存在本机，可随时关闭。",
                style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant,
            )
            nav.keyStorageNotice?.let { notice ->
                Text(
                    notice,
                    style = MaterialTheme.typography.bodySmall,
                    color = if (nav.keyStorageFailed) colors.error else colors.primary,
                )
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                TextButton(
                    onClick = { showKeyHelp = !showKeyHelp },
                    modifier = Modifier.weight(1f),
                ) {
                    Text(if (showKeyHelp) "收起如何获取" else "如何获取高德 Web 服务 Key")
                }
                TextButton(onClick = { control.clearKey() }) { Text("清除 Key") }
            }
            if (showKeyHelp) {
                Text(
                    "请在高德开放平台控制台选择「Web服务」创建 Key，不要选择 Android平台、iOS平台或 Web端(JS API)。当前在线搜索、路线规划与偏航自动重算使用 Web 服务 Key，不需要填写包名或证书 SHA-1。",
                    style = MaterialTheme.typography.bodySmall,
                    color = colors.onSurfaceVariant,
                )
                TextButton(onClick = { runCatching { uriHandler.openUri("https://console.amap.com/dev/key/app") } }) {
                    Text("打开高德开放平台控制台（https://console.amap.com/dev/key/app）")
                }
                TextButton(onClick = { showSdkInfo = !showSdkInfo }) {
                    Text(if (showSdkInfo) "收起 Android SDK 信息（仅参考）" else "查看 Android SDK 信息（仅参考）")
                }
                if (showSdkInfo) {
                    val buildLabel = NiuLoc.tr(if (BuildConfig.DEBUG) "debug（调试）" else "release（发布）")
                    Text(
                        "当前构建：$buildLabel。以下仅用于 Android SDK 配置，当前 Web 服务 Key 不需要它们；仅展示当前安装包实际值。",
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(
                            "包名：${context.packageName}",
                            style = MaterialTheme.typography.bodySmall,
                            modifier = Modifier.weight(1f),
                        )
                        TextButton(onClick = { niuCopyToClipboard(context, "包名", context.packageName) }) { Text("复制") }
                    }
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(
                            "签名证书 SHA-1：${signingSha1 ?: "读取失败"}",
                            style = MaterialTheme.typography.bodySmall,
                            modifier = Modifier.weight(1f),
                        )
                        if (signingSha1 != null) {
                            TextButton(onClick = { niuCopyToClipboard(context, "SHA-1", signingSha1) }) { Text("复制") }
                        }
                    }
                }
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    "同意向高德发送搜索词、当前位置（含底图中心）与目的地，用于搜索、路线规划、偏航重算与底图加载。",
                    modifier = Modifier.weight(1f),
                    style = MaterialTheme.typography.bodySmall,
                    color = colors.onSurface,
                )
                Switch(
                    checked = nav.onlineConsent,
                    onCheckedChange = { checked ->
                        NiuNavigationStore.setOnlineConsent(checked, niuAmapConsentPrefs(context))
                        if (checked) NiuNavigationStore.refreshBasemap(context)
                    },
                )
            }
            OutlinedButton(
                onClick = { gpxLauncher.launch(arrayOf("*/*")) },
                enabled = !nav.planning,
                modifier = Modifier.fillMaxWidth().heightIn(min = 40.dp),
                shape = RoundedCornerShape(12.dp),
            ) { Text("选择 GPX 路线（离线）") }
        }
    }

    NiuCard {
        Column(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(
                "偏航自动重算",
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.SemiBold,
                color = colors.onSurface,
            )
            Text(
                "仅在线路线，需已勾选在线同意。连续 5 秒偏离后自动重算，失败保留原路线。定位精度需 ≤25m，15m 挡位需 ≤15m。",
                style = MaterialTheme.typography.bodySmall,
                color = colors.onSurfaceVariant,
            )
            val options = listOf(0 to "关闭", 15 to "15m", 30 to "30m", 50 to "50m", 100 to "100m")
            val selectedIndex = options.indexOfFirst { it.first == nav.autoReplanMeters }.coerceAtLeast(0)
            NiuSegmentedPillBar(
                labels = options.map { it.second to it.second },
                selectedIndex = selectedIndex,
                enabled = true,
            ) { index -> NiuNavigationStore.setAutoReplanOption(context, options[index].first) }
        }
    }

    NiuCard {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Text(
                "语音播报",
                modifier = Modifier.weight(1f),
                style = MaterialTheme.typography.bodyLarge,
                color = colors.onSurface,
            )
            Switch(
                checked = nav.voiceEnabled,
                onCheckedChange = { NiuNavigationStore.setVoiceEnabled(context, it) },
            )
        }
    }

    val basemap = nav.basemap
    val basemapPosition = stats.mapPosition
    val basemapReady = route != null && basemap != null && route.vehicleMode != null &&
        basemap.isFollowing == nav.navigationActive &&
        (!nav.navigationActive || (basemapPosition != null &&
            niuBasemapCovers(basemap, basemapPosition, NIU_BASEMAP_FOLLOW_MARGIN)))
    NiuCard {
        Row(
            modifier = Modifier.fillMaxWidth().clickable { showRouteInfo = !showRouteInfo }
                .padding(horizontal = 12.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Icon(
                Icons.Outlined.Info,
                contentDescription = null,
                tint = colors.onSurfaceVariant,
                modifier = Modifier.size(18.dp),
            )
            Text(
                "骑行路线说明",
                modifier = Modifier.weight(1f),
                style = MaterialTheme.typography.bodyMedium,
                color = colors.onSurfaceVariant,
            )
            Icon(
                if (showRouteInfo) Icons.Outlined.KeyboardArrowDown
                else Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                contentDescription = null,
                tint = colors.onSurfaceVariant,
                modifier = Modifier.size(18.dp),
            )
        }
        if (showRouteInfo) {
            HorizontalDivider(thickness = 0.5.dp, color = colors.outlineVariant)
            Column(
                modifier = Modifier.fillMaxWidth().padding(12.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                if (route != null) {
                    val total = niuFormatDistance(route.totalMeters)
                    val duration = niuEffectiveDurationSeconds(route)?.let { seconds ->
                        val safe = seconds.coerceAtLeast(0)
                        if (safe >= 3600) NiuLoc.template(
                            " · 全程约 {1} 小时 {2} 分钟",
                            safe / 3600, (safe % 3600) / 60,
                        ) else NiuLoc.template(
                            " · 全程约 {1} 分钟",
                            ((safe + 59) / 60).coerceAtLeast(1),
                        )
                    }.orEmpty()
                    RawText(
                        NiuLoc.tr("路线：") + route.label + " · " + NiuLoc.template("全程 {1}", total) + duration + " · " +
                            NiuLoc.tr(if (route.hasTurnInstructions) "含转向提示" else "仅路线模式，无转向提示"),
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurface,
                    )
                    RawText(
                        NiuLoc.tr("地图：") + NiuNavRenderer.routeMapSourceText(route, basemapReady),
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                    if (route.steps.isNotEmpty()) {
                        route.steps.forEachIndexed { index, step ->
                            RawText(
                                "${index + 1}. ${step.instruction}",
                                style = MaterialTheme.typography.bodySmall,
                                color = colors.onSurfaceVariant,
                            )
                        }
                    }
                } else {
                    Text(
                        "尚未规划路线。",
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                }
                Text(
                    outputSummary,
                    style = MaterialTheme.typography.bodySmall,
                    color = colors.onSurfaceVariant,
                )
                Text(
                    "仅使用真实定位（最近 5 秒内、精度 ≤ ${NIU_FIX_MAX_ACCURACY_M.toInt()} m）；无有效定位时显示 --。",
                    style = MaterialTheme.typography.bodySmall,
                    color = colors.onSurfaceVariant,
                )
                if (!hasPermission) {
                    Text(
                        "尚未授予位置权限；允许定位后自动预览，不会连接仪表。",
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.error,
                    )
                } else if (gpsStatus.isNotBlank()) {
                    RawText(
                        NiuLoc.tr("当前定位：") + NiuLoc.tr(gpsStatus),
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                }
                Text(
                    "开始/结束导航只影响地图跟随与语音，不会启动或停止定位预览/仪表投屏。导航中按真实 GPS 定位航向朝上跟随；结束导航返回总览并保留路线。",
                    style = MaterialTheme.typography.bodySmall,
                    color = colors.onSurfaceVariant,
                )
                Text(
                    "电轻摩、电摩请选择摩托车；高德摩托车路线需单独开通服务（付费），也可用手机整屏投送地图。",
                    style = MaterialTheme.typography.bodySmall,
                    color = colors.onSurfaceVariant,
                )
                Text(
                    "底图不可用或离线时显示路线示意并保留导航与语音；最近目的地仅保存在本机；高德 Key 仅本机加密保存，清空即删除；偏航重算失败保留原路线。",
                    style = MaterialTheme.typography.bodySmall,
                    color = colors.onSurfaceVariant,
                )
                if (reconnectGuidance.isNotBlank()) {
                    RawText(
                        NiuLoc.tr("连接说明：") + NiuLoc.tr(reconnectGuidance),
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                    )
                }
            }
        }
    }
}

@Composable
private fun NiuCard(
    modifier: Modifier = Modifier,
    content: @Composable ColumnScope.() -> Unit,
) {
    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = RoundedCornerShape(14.dp),
        color = MaterialTheme.colorScheme.surface,
        tonalElevation = 0.dp,
    ) {
        Column(Modifier.fillMaxWidth(), content = content)
    }
}

@Composable
private fun NiuCompactTextField(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    modifier: Modifier = Modifier,
    visualTransformation: VisualTransformation = VisualTransformation.None,
) {
    val colors = MaterialTheme.colorScheme
    Surface(
        modifier = modifier,
        shape = RoundedCornerShape(10.dp),
        color = colors.surfaceVariant,
        border = BorderStroke(1.dp, colors.outlineVariant),
        tonalElevation = 0.dp,
    ) {
        BasicTextField(
            value = value,
            onValueChange = onValueChange,
            singleLine = true,
            visualTransformation = visualTransformation,
            textStyle = MaterialTheme.typography.bodyMedium.copy(color = colors.onSurface),
            cursorBrush = SolidColor(colors.primary),
            modifier = Modifier.fillMaxWidth(),
            decorationBox = { inner ->
                Box(
                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                    contentAlignment = Alignment.CenterStart,
                ) {
                    if (value.isEmpty()) {
                        Text(
                            placeholder,
                            style = MaterialTheme.typography.bodyMedium,
                            color = colors.onSurfaceVariant,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    inner()
                }
            },
        )
    }
}

@Composable
private fun NiuVideoCropControls() {
    val context = LocalContext.current
    var choice by remember { mutableStateOf(NiuVideoChoice.load(context)) }
    val colors = MaterialTheme.colorScheme
    Text("智能视频投屏", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
    NiuSegmentedPillBar(
        labels = NiuVideoMode.entries.map { it.title to when (it) {
            NiuVideoMode.ORIGINAL -> "原始"
            NiuVideoMode.SMART -> "智能识别"
            NiuVideoMode.MANUAL -> "手动框选"
        } },
        selectedIndex = choice.mode.ordinal, enabled = true,
    ) { index ->
        choice = choice.copy(mode = NiuVideoMode.entries[index])
        choice.save(context)
    }
    Text(when (choice.mode) {
        NiuVideoMode.ORIGINAL -> "按原比例显示完整画面。"
        NiuVideoMode.SMART -> "自动识别竖屏上方的横向视频。未识别或转为横屏时显示完整画面，可能包含通知。"
        NiuVideoMode.MANUAL -> "竖屏示意图 · 拖动选框移动，拖动边角调整大小。横屏时显示完整画面。"
    }, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
    if (choice.mode != NiuVideoMode.MANUAL) return
    val metrics = context.resources.displayMetrics
    val ratio = minOf(metrics.widthPixels, metrics.heightPixels).toFloat() /
        maxOf(metrics.widthPixels, metrics.heightPixels).coerceAtLeast(1)
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(20.dp, Alignment.CenterHorizontally)) {
        Canvas(Modifier.height(288.dp).aspectRatio(ratio).clip(RoundedCornerShape(12.dp))
            .background(colors.surfaceVariant).pointerInput(context) {
                var start = Offset.Zero
                var initial = choice.box
                detectDragGestures(
                    onDragStart = { start = it; initial = choice.box },
                    onDragEnd = { choice.save(context) },
                    onDragCancel = { choice = choice.copy(box = initial) },
                ) { change, _ ->
                    change.consume()
                    val w = size.width.toFloat()
                    val h = size.height.toFloat()
                    choice = choice.copy(box = initial.drag(start.x / w, start.y / h,
                        (change.position.x - start.x) / w, (change.position.y - start.y) / h))
                }
            }) {
            val box = choice.box
            val a = Offset(box.left * size.width, box.top * size.height)
            val b = Offset(box.right * size.width, box.bottom * size.height)
            val frame = Size(b.x - a.x, b.y - a.y)
            drawRect(colors.primary.copy(alpha = .2f), a, frame)
            drawRect(colors.primary, a, frame, style = Stroke(2.dp.toPx()))
            for (x in listOf(a.x, b.x)) for (y in listOf(a.y, b.y)) {
                drawCircle(colors.primary, 6.dp.toPx(), Offset(x, y))
            }
        }
        Column(horizontalAlignment = Alignment.CenterHorizontally) {
            val b = choice.box
            val text = MaterialTheme.typography.bodySmall
            Text("选区占比", style = text)
            Text("宽 ${((b.right - b.left) * 100).toInt()}%")
            Text("高 ${((b.bottom - b.top) * 100).toInt()}%")
            Text("距顶 ${(b.top * 100).toInt()}%", style = text)
            TextButton(onClick = {
                choice = choice.copy(box = NiuVideoBox(bottom = .04f + ratio * 9 / 16))
                choice.save(context)
            }) { Text("重置 16:9") }
        }
    }
}
