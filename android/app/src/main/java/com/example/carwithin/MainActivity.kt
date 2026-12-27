package com.example.carwithin

import android.Manifest
import androidx.compose.material3.OutlinedButton
import android.app.Activity
import android.app.ActivityManager
import android.app.ActivityOptions
import android.app.PictureInPictureParams
import android.content.res.Configuration
import android.util.Rational
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.hardware.display.DisplayManager
import android.graphics.Bitmap
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.view.PixelCopy
import android.view.ViewConfiguration
import kotlin.math.abs
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.view.MotionEvent
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.runtime.remember
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import kotlin.math.roundToInt
import com.example.carwithin.ui.theme.CarWithinTheme
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.imePadding
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.ArrowForward
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.outlined.Send
import androidx.compose.material.icons.outlined.Build
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material.icons.automirrored.outlined.List
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.DateRange
import androidx.compose.material.icons.outlined.Email
import androidx.compose.material.icons.outlined.FavoriteBorder
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material.icons.outlined.PlayArrow
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.outlined.AccountCircle
import androidx.compose.material.icons.outlined.Share
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.res.vectorResource
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.systemGestureExclusion
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.TextButton
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color as UiColor
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.launch

// Keep supported brands and their presets in the order used by the iOS output menu.
private val instrumentBrands = listOf(
    "小牛" to listOf(
        InstrumentModel.NIU_NXT_HYPER, InstrumentModel.NIU_NX_HYPER, InstrumentModel.NIU_OS_FIVE,
        InstrumentModel.NIU_U3_2026, InstrumentModel.NIU_NX_PRO_2025, InstrumentModel.NIU_FX_PRO_2025,
        InstrumentModel.NIU_NXT_MASTER_2025, InstrumentModel.NIU_FXT_ULTRA_2025, InstrumentModel.NIU_BLE,
    ),
    "九号" to listOf(InstrumentModel.NINEBOT_JPEG, InstrumentModel.NINEBOT_FIVE, InstrumentModel.NINEBOT_SEVEN),
    "台铃" to listOf(InstrumentModel.TAILING, InstrumentModel.TAILING_SEVEN),
    "极核" to listOf(InstrumentModel.ZEEHO, InstrumentModel.ZEEHO_AE5I, InstrumentModel.ZEEHO_SEPLUS, InstrumentModel.ZEEHO_AE2, InstrumentModel.ZEEHO_AE4I, InstrumentModel.ZEEHO_AE6, InstrumentModel.ZEEHO_AE3),
    "春风" to listOf(InstrumentModel.CFMOTO_5, InstrumentModel.CFMOTO_62, InstrumentModel.CFMOTO_700MT,
        InstrumentModel.CFMOTO_800MT, InstrumentModel.CFMOTO_800MTX, InstrumentModel.CFMOTO_675SRR, InstrumentModel.CFMOTO_500SR,
        InstrumentModel.CFMOTO_450MT, InstrumentModel.CFMOTO_450NK, InstrumentModel.CFMOTO_675NK, InstrumentModel.CFMOTO_800NK_ADVANCED),
    "本田" to listOf(InstrumentModel.HONDA_NS150LA, InstrumentModel.HONDA_NS125LA, InstrumentModel.HONDA_NS150GX, InstrumentModel.HONDA_NWG150, InstrumentModel.HONDA_NWZ150, InstrumentModel.HONDA_NWF150, InstrumentModel.WUYANG_NWT150_PRO_2025),
    "光阳" to listOf(InstrumentModel.KYMCO_H150),
    "三阳" to listOf(InstrumentModel.SYM_CRUISYM_250_2026, InstrumentModel.SYM_HUSKY150_2026),
    "力刻" to listOf(InstrumentModel.LIKEMOTO),
    "赛科龙" to listOf(InstrumentModel.ZONGSHEN_RT150E, InstrumentModel.ZONGSHEN_RT250, InstrumentModel.ZONGSHEN_RC401),
    "贝纳利" to listOf(InstrumentModel.BENELLI_TRK, InstrumentModel.BENELLI_552X_2024,
        InstrumentModel.BENELLI_552X_2024_TEST2, InstrumentModel.BENELLI_552X_2025, InstrumentModel.BENELLI_552X_2026),
    "高金" to listOf(InstrumentModel.GAOKIN_STORR500),
    "无极" to listOf(InstrumentModel.VOGE_250RR, InstrumentModel.VOGE_DS625X_2026, InstrumentModel.VOGE_DS800X, InstrumentModel.VOGE_SR150C, InstrumentModel.VOGE_SR250GT),
    "升仕" to listOf(InstrumentModel.ZONTES_150D, InstrumentModel.ZONTES_368E, InstrumentModel.ZONTES_368G, InstrumentModel.ZONTES_703RR),
    "豪爵" to listOf(InstrumentModel.HAOJUE_UFR150_VVL),
    "钱江" to listOf(InstrumentModel.QJ_SRT550, InstrumentModel.QJ_SAISA_450, InstrumentModel.QJ_SAISA_550_ES, InstrumentModel.QJ_SAI_600_RS, InstrumentModel.QJ_XIAO_600_2024),
    "首驱" to listOf(InstrumentModel.SHOUQU_43, InstrumentModel.SHOUQU_FIVE, InstrumentModel.SHOUQU_FIVE_JPEG, InstrumentModel.SHOUQU_62),
    "张雪" to listOf(InstrumentModel.ZXMOTO_820R, InstrumentModel.ZXMOTO_500RR_2025, InstrumentModel.ZXMOTO_500RR_2026),
    "凯越" to listOf(InstrumentModel.KOVE_625X, InstrumentModel.KOVE_450RR_MAN_ISLAND_1, InstrumentModel.KOVE_450R_2024, InstrumentModel.KOVE_450RR_MAN_ISLAND_2, InstrumentModel.KOVE_450RR_HP, InstrumentModel.KOVE_450R, InstrumentModel.KOVE_450_RALLY, InstrumentModel.KOVE_800X, InstrumentModel.KOVE_800X_HARD, InstrumentModel.KOVE_800X_TRAVEL_2023),
    "摩托莫里尼" to listOf(InstrumentModel.MORINI_XCAPE_1200),
)

internal fun loadPhotoOptions(prefs: android.content.SharedPreferences, model: NiuPhotoModel): NiuPhotoOptions {
    val prefix = model.name + "."
    val values = NiuPhotoField.entries.associateWith { field ->
        val fallback = if (model == NiuPhotoModel.WIND && field == NiuPhotoField.INTERVAL &&
            prefs.getBoolean("fast", false)) 300 else model.initial(field)
        prefs.getInt(prefix + field.name, fallback)
    }
    return NiuPhotoOptions(model, values, prefs.getBoolean(prefix + "skipSame", model.skipSameByDefault),
        prefs.getBoolean(prefix + "adaptive", false),
        prefs.getBoolean(prefix + "adaptiveTransfer", false),
        prefs.getBoolean(prefix + "autoReconnect", false),
        prefs.getBoolean(prefix + "stretchVideo", true),
        NiuAspectCompensation(prefs.getBoolean(prefix + "aspectEnabled", true),
            prefs.getInt(prefix + "aspectX", 100).coerceIn(50, 150),
            prefs.getInt(prefix + "aspectY", 100).coerceIn(50, 150)),
        hdNavigation = prefs.getBoolean(prefix + "hdNavigation", true))
}

class MainActivity : ComponentActivity() {
    private companion object {
        // Shared across NIU presets, independent of the per-model instrument probe.
        const val NIU_AUTO_START = "niu.launchAutoStart"
        const val PENDING_BATTERY_OPTIMIZATION_PROMPT = "pendingBatteryOptimizationPrompt"
        val niuColdStart = NiuColdStart()
    }

    private fun niuAutoStopSummary(start: Boolean, stop: Boolean): String = when {
        start && stop -> "自动投屏与自动停止已开启"
        start -> "自动投屏已开启"
        stop -> "自动停止已开启"
        else -> "已关闭"
    }

    private var projection by mutableStateOf<ProjectionService?>(null)
    private var niuPhotoWarning by mutableStateOf<String?>(null)

    private fun warnIfWifiOnly(): Boolean {
        val flags = NiuKqiCredentialVault.current()?.projectionFeatures.orEmpty()
        val wifiPreset = getSharedPreferences("niu_photo", MODE_PRIVATE)
            .getBoolean(NiuProjectionRecommendation.WIFI_PRESET_SELECTED, false)
        niuPhotoWarning = NiuProjectionRecommendation.bluetoothImageWarning(flags, wifiPreset) ?: return false
        return true
    }
    private var wifiPermissionDenied by mutableStateOf(false)
    private var pendingQuickDirectScan by mutableStateOf(false)
    private var apRequest by mutableStateOf(0)
    private var bound = false
    private var resumed by mutableStateOf(false)
    private var floatingPreview by mutableStateOf(false)
    private var widgetOpenRequest by mutableStateOf<Any?>(null)
    private var widgetSurface: java.lang.ref.WeakReference<PreviewView>? = null
    private var captureNumber = 0
    private var honorAdapterNeedsHost by mutableStateOf(false)
    private val navigationPreferences by lazy { getSharedPreferences("android_navigation", MODE_PRIVATE) }
    private var fullAmapEnabled by mutableStateOf(false)
    private var unrestricted by mutableStateOf(true)
    private var pendingBatteryOptimizationPrompt = false
    private var immersiveFullscreen by mutableStateOf(false)
    private var cutoutModeBeforeImmersive: Int? = null

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        floatingPreview = isInPictureInPictureMode
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        // Re-hide bars after a dialog, notification shade, or PiP return gives the window focus back.
        if (hasFocus && immersiveFullscreen) applyImmersiveWindow(true)
    }

    private fun updateImmersiveFullscreen(enabled: Boolean) {
        if (immersiveFullscreen == enabled) return
        immersiveFullscreen = enabled
        applyImmersiveWindow(enabled)
    }

    private fun applyImmersiveWindow(enabled: Boolean) {
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        if (enabled) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                if (cutoutModeBeforeImmersive == null) cutoutModeBeforeImmersive = window.attributes.layoutInDisplayCutoutMode
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
                } else {
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                }
                if (window.attributes.layoutInDisplayCutoutMode != mode) {
                    window.attributes = window.attributes.apply { layoutInDisplayCutoutMode = mode }
                }
            }
            // Sticky immersive: edge swipe transiently reveals bars, then they auto-hide.
            controller.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            controller.hide(WindowInsetsCompat.Type.systemBars())
        } else {
            controller.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_DEFAULT
            controller.show(WindowInsetsCompat.Type.systemBars())
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                cutoutModeBeforeImmersive?.let { mode ->
                    window.attributes = window.attributes.apply { layoutInDisplayCutoutMode = mode }
                }
            }
            cutoutModeBeforeImmersive = null
        }
    }
    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName, binder: IBinder) {
            projection = (binder as ProjectionService.LocalBinder).service
            if (resumed) {
                projection?.resumeAntBattery()
                projection?.requestAutoMatchNiuCurrentWifi(projection?.state?.value?.model ?: InstrumentModel.BROWSER)
            }
            runCarLifeShortcut()
        }

        override fun onServiceDisconnected(name: ComponentName) {
            projection = null
        }
    }
    private val initialNetworkAccess = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        wifiPermissionDenied = !hasWifiPermission()
        if (checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
            NiuToast.makeText(this, "未开启精确位置，可手动连接 Wi-Fi，或稍后到系统设置授权。", android.widget.Toast.LENGTH_LONG).show()
        }
        if (pendingBatteryOptimizationPrompt) {
            pendingBatteryOptimizationPrompt = false
            requestBatteryOptimizationOnFirstLaunchIfNeeded()
        }
    }

    private fun requestInitialNetworkAccess() {
        val key = "niu.initialNetworkAccess.v1"
        if (hostPreferences.getBoolean(key, false)) return
        val missing = mutableListOf<String>()
        if (checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
            missing += Manifest.permission.ACCESS_COARSE_LOCATION
            missing += Manifest.permission.ACCESS_FINE_LOCATION
        }
        if (Build.VERSION.SDK_INT >= 33 && !hasWifiPermission()) missing += Manifest.permission.NEARBY_WIFI_DEVICES
        hostPreferences.edit().putBoolean(key, true).apply()
        if (missing.isNotEmpty()) {
            pendingBatteryOptimizationPrompt = true
            niuColdStart.cancel()
            initialNetworkAccess.launch(missing.toTypedArray())
        }
    }

    private val permissions = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        val quickDirect = pendingQuickDirectScan
        pendingQuickDirectScan = false
        if (hasWifiPermission()) {
            wifiPermissionDenied = false
            if (quickDirect) projection?.scanNiuQuickDirect() else projection?.scan()
        } else {
            projection?.record("请授予附近 Wi-Fi 设备或精确位置权限，然后重新扫描")
            wifiPermissionDenied = true
        }
    }
    private val instrumentHotspotPermission = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        apRequest++
    }
    private val thinkerRidePermissions = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        if (ThinkerRideBle.hasPermissions(this, scan = true)) projection?.scanThinkerRide()
        else NiuToast.makeText(this, "请允许仪表蓝牙扫描权限", android.widget.Toast.LENGTH_SHORT).show()
    }

    private fun scanThinkerRide() {
        val missing = ThinkerRideBle.permissions(scan = true).filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isEmpty()) projection?.scanThinkerRide() else thinkerRidePermissions.launch(missing.toTypedArray())
    }
    private var pendingEasyConnBleConnect: EasyConnBleLink.Device? = null
    private var pendingEasyConnBleShowAll = false
    private val easyConnBlePermissions = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        val connectTarget = pendingEasyConnBleConnect
        val showAll = pendingEasyConnBleShowAll
        pendingEasyConnBleConnect = null
        pendingEasyConnBleShowAll = false
        if (connectTarget != null) {
            if (EasyConnBleLink.hasPermissions(this, scan = false)) projection?.connectEasyConnBle(connectTarget)
            else NiuToast.makeText(this, "请允许蓝牙与附近 Wi-Fi 设备权限", android.widget.Toast.LENGTH_SHORT).show()
        } else {
            if (EasyConnBleLink.hasPermissions(this, scan = true)) projection?.scanEasyConnBle(showAll)
            else NiuToast.makeText(this, "请允许蓝牙与附近 Wi-Fi 设备权限", android.widget.Toast.LENGTH_SHORT).show()
        }
    }

    private fun scanEasyConnBle(showAll: Boolean = false) {
        val missing = EasyConnBleLink.permissions(scan = true).filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isEmpty()) projection?.scanEasyConnBle(showAll) else {
            pendingEasyConnBleConnect = null
            pendingEasyConnBleShowAll = showAll
            easyConnBlePermissions.launch(missing.toTypedArray())
        }
    }

    private fun connectEasyConnBle(device: EasyConnBleLink.Device) {
        val missing = EasyConnBleLink.permissions(scan = false).filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isEmpty()) projection?.connectEasyConnBle(device) else {
            pendingEasyConnBleConnect = device
            pendingEasyConnBleShowAll = false
            easyConnBlePermissions.launch(missing.toTypedArray())
        }
    }
    private var pendingVehicleScan = false
    private var restoreBatteryAfterPermission = false
    private fun performBatteryScan() {
        val service = projection ?: return
        if (!restoreBatteryAfterPermission || !service.resumeRememberedBattery()) service.findBatteryDevices()
    }
    private val batteryPermissions = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        if (NinebotVehicleBle.permissions(true).all { checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED })
            performBatteryScan()
    }

    private var backgroundLocationNotice by mutableStateOf<String?>(null)
    private val backgroundLocationPermissions = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        if (NiuRideTracker.hasPermission(this)) {
            projection?.setBackgroundLocationKeepAlive(true)
            backgroundLocationNotice = NIU_BACKGROUND_KEEPALIVE_ACTIVE_NOTICE
        } else {
            projection?.setBackgroundLocationKeepAlive(false)
            backgroundLocationNotice = NIU_BACKGROUND_KEEPALIVE_DENIED_NOTICE
        }
    }

    private fun requestBatteryScan(restore: Boolean = false) {
        restoreBatteryAfterPermission = restore
        val missing = NinebotVehicleBle.permissions(true).filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isEmpty()) performBatteryScan() else batteryPermissions.launch(missing.toTypedArray())
    }
    private var pendingVehiclePair: NinebotVehicle? = null
    private val vehiclePermissions = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        val scan = pendingVehicleScan
        val pair = pendingVehiclePair
        pendingVehicleScan = false
        pendingVehiclePair = null
        if (NinebotVehicleBle.permissions(scan).all { checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }) {
            if (scan) projection?.vehicleBle?.scan()
            else if (pair != null) projection?.vehicleBle?.pair(pair)
        } else {
            projection?.record("请在应用权限中允许九号车辆蓝牙访问")
            NiuToast.makeText(this, "请允许九号车辆蓝牙权限", android.widget.Toast.LENGTH_SHORT).show()
        }
    }

    private fun requestVehicleAccess(vehicle: NinebotVehicle? = null) {
        val scan = vehicle == null
        val missing = NinebotVehicleBle.permissions(scan).filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isEmpty()) {
            if (vehicle == null) projection?.vehicleBle?.scan() else projection?.vehicleBle?.pair(vehicle)
        } else {
            pendingVehicleScan = scan
            pendingVehiclePair = vehicle
            vehiclePermissions.launch(missing.toTypedArray())
        }
    }

    private val hostPreferences by lazy { getPreferences(MODE_PRIVATE) }
    private var preferredHost by mutableStateOf<LocalCarLifeHost?>(null)
    private var installedHosts by mutableStateOf(emptyList<LocalCarLifeHost>())
    private val selectedHost: LocalCarLifeHost?
        get() = LocalCarLifeHost.resolve(preferredHost, installedHosts)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        pendingBatteryOptimizationPrompt =
            savedInstanceState?.getBoolean(PENDING_BATTERY_OPTIMIZATION_PROMPT) ?: false
        if (savedInstanceState != null || intent.action != Intent.ACTION_MAIN ||
            !intent.hasCategory(Intent.CATEGORY_LAUNCHER) || !isTaskRoot) niuColdStart.cancel()
        fullAmapEnabled = Build.VERSION.SDK_INT >= 29 && navigationPreferences.getBoolean("full_amap", false)
        enableEdgeToEdge()
        val savedHost = hostPreferences.getString("carlife_host", null)
        preferredHost = LocalCarLifeHost.entries.firstOrNull { it.name == savedHost }
        bound = bindService(Intent(this, ProjectionService::class.java), connection, Context.BIND_AUTO_CREATE)
        setContent { CarWithinTheme { Interface() } }
        CarLifeShortcut.publish(this)
        if (savedInstanceState == null && intent.action == Intent.ACTION_MAIN) requestInitialNetworkAccess()
        if (savedInstanceState == null) {
            window.decorView.post { requestBatteryOptimizationOnFirstLaunchIfNeeded() }
        }
    }

    override fun onResume() {
        super.onResume()
        NiuKqiCredentialVault.refreshBoundVehicle(applicationContext)
        NiuMapSpeed.foreground(true)
        resumed = true
        projection?.record("应用回到前台")
        projection?.resumeAntBattery()
        projection?.syncBackgroundLocationKeepAlive()
        projection?.let { service ->
            service.requestAutoMatchNiuCurrentWifi(service.state.value.model)
        }
        unrestricted = isUnrestricted()
        installedHosts = LocalCarLifeHost.installed(this)
        honorAdapterNeedsHost = LocalCarLifeHost.honorAdapterNeedsSeparateHost { name ->
            runCatching { packageManager.getPackageInfo(name, 0) }.isSuccess
        }
        runCarLifeShortcut()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        niuColdStart.cancel()
        setIntent(intent)
        runCarLifeShortcut()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putBoolean(PENDING_BATTERY_OPTIMIZATION_PROMPT, pendingBatteryOptimizationPrompt)
    }

    private fun runCarLifeShortcut() {
        val service = projection ?: return
        if (!resumed) return
        val request = CarLifeShortcut.consume(intent) ?: return
        when (request.command) {
            CarLifeShortcut.START -> {
                if (!request.widget) startLocalCarLife(service)
                else {
                    if (!service.state.value.carLifeRunning) startLocalCarLife(service, withInstrument = false)
                    if (service.state.value.carLifeRunning) {
                        val token = Any()
                        service.widgetSession = token
                        widgetOpenRequest = token
                    }
                }
            }
            CarLifeShortcut.STOP -> {
                service.niuAutoProvisionRequest.value?.let { request ->
                    if (request.kind is NiuAutoStartKind.CarLife) service.cancelNiuAutoProvision(request.id)
                }
                // An idle stop shortcut must not release a map or screen-capture session.
                if (service.state.value.carLifeRunning) service.stopCarLife()
            }
        }
    }

    private fun startLocalCarLife(
        service: ProjectionService,
        withInstrument: Boolean = true,
        resumeExisting: Boolean = false,
        allowNiuAutoProvision: Boolean = true,
        hostOverride: LocalCarLifeHost? = null,
    ): Boolean {
        niuColdStart.cancel()
        if (withInstrument && service.state.value.needsNiuModelSelection) return false
        if (withInstrument && service.state.value.model == InstrumentModel.NIU_BLE && warnIfWifiOnly()) return false
        val host = hostOverride ?: selectedHost
        if (resumeExisting && withInstrument && service.state.value.carLifeRunning) {
            if (!service.attachInstrumentToRunningCarLife(canReconnect = hasWifiPermission())) return false
            service.setFullAmapPending(fullAmapEnabled)
            if (fullAmapEnabled && !unrestricted) service.record("省电策略未设为无限制，锁屏后 CarLife 会断流")
            if (host == LocalCarLifeHost.XIAOMI && fullAmapEnabled) warmUpAmapForXiaomi()
            return true
        }
        val live = service.state.value
        if (withInstrument && live.model == InstrumentModel.LIKEMOTO && !live.connected && !live.connecting &&
            hasWifiPermission() && service.connectRememberedPeer(launchWhenReady = true)) return true
        if (allowNiuAutoProvision && withInstrument &&
            service.requestNiuAutoProvisionForCarLife(withInstrument, host)) return true
        if (!service.startCarLife(withInstrument = withInstrument, canReconnect = hasWifiPermission(), host = host)) return false
        service.setFullAmapPending(fullAmapEnabled)
        if (fullAmapEnabled && !unrestricted) service.record("省电策略未设为无限制，锁屏后 CarLife 会断流")
        if (host == LocalCarLifeHost.XIAOMI && fullAmapEnabled) warmUpAmapForXiaomi()
        if (host == null) service.record("请手动打开系统车联组件或独立百度 CarLife+")
        else host.launch(this, service::record)
        return true
    }

    private fun captureWidgetPicture(service: ProjectionService) {
        val session = service.widgetSession ?: return
        val surface = widgetSurface?.get() ?: return
        if (!surface.isShown || !surface.holder.surface.isValid || surface.width <= 0 || surface.height <= 0) return
        val scale = minOf(1f, 480f / maxOf(surface.width, surface.height))
        val number = ++captureNumber
        // Copy only the video surface. Never capture overlays, account screens or other app content.
        runCatching {
            val picture = android.graphics.Bitmap.createBitmap(
                (surface.width * scale).toInt().coerceAtLeast(1), (surface.height * scale).toInt().coerceAtLeast(1),
                android.graphics.Bitmap.Config.ARGB_8888)
            android.view.PixelCopy.request(surface, picture, { result ->
                if (result == android.view.PixelCopy.SUCCESS && number == captureNumber &&
                    service.widgetSession === session && service.state.value.pictureReady) {
                    runCatching { CarLifeWidget.display(service, picture) }
                }
            }, android.os.Handler(mainLooper))
        }
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        val service = projection ?: return
        val state = service.state.value
        if (service.widgetSession == null || !state.pictureReady || isInPictureInPictureMode ||
            widgetSurface?.get()?.isShown != true) return
        captureWidgetPicture(service)
        if (packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)) {
            runCatching { openFloatingWindow(state) }
        }
    }

    private val barHandler = android.os.Handler(android.os.Looper.getMainLooper())
    private var pendingBar: Runnable? = null
    private var pendingCode = 0

    private val heldBarKeys = mutableSetOf<Int>()

    override fun onKeyUp(keyCode: Int, event: android.view.KeyEvent): Boolean =
        heldBarKeys.remove(keyCode) || super.onKeyUp(keyCode,event)

    override fun onKeyDown(keyCode: Int, event: android.view.KeyEvent): Boolean {
        val service = projection
        val live = service?.state?.value
        val plus = event.keyCode == android.view.KeyEvent.KEYCODE_VOLUME_UP
        val volume = plus || event.keyCode == android.view.KeyEvent.KEYCODE_VOLUME_DOWN
        if (!volume || !resumed || service == null || live == null || !live.pictureReady ||
            !live.outputRunning || live.testPattern || !service.inputEnabled("volume_keys"))
            return super.onKeyDown(keyCode,event)
        val single = service.mapped(if (plus) BarGesture.PLUS else BarGesture.MINUS)
        val double = service.mapped(if (plus) BarGesture.DOUBLE_PLUS else BarGesture.DOUBLE_MINUS)
        if (single == HandlebarAction.NONE && double == HandlebarAction.NONE) return super.onKeyDown(keyCode,event)
        heldBarKeys.add(keyCode)
        if (event.repeatCount > 0) return true
        pendingBar?.let { last ->
            barHandler.removeCallbacks(last)
            pendingBar = null
            if (pendingCode == event.keyCode) {
                service.sendKey(double)
                return true
            }
            last.run()
        }
        if (double == HandlebarAction.NONE) service.sendKey(single)
        else {
            pendingCode = event.keyCode
            pendingBar = Runnable {
                pendingBar = null
                val now = service.state.value
                if (resumed && now.outputRunning && now.outputStartedMs == live.outputStartedMs &&
                    service.inputEnabled("volume_keys")) service.sendKey(single)
            }.also { barHandler.postDelayed(it, 300) }
        }
        return true
    }

    override fun onPause() {
        niuColdStart.cancel()
        projection?.record("应用离开前台")
        heldBarKeys.clear()
        barHandler.removeCallbacksAndMessages(null)
        pendingBar = null
        resumed = false
        NiuMapSpeed.foreground(false)
        super.onPause()
    }

    private enum class Page { HOME, SETTINGS, AUTO_START, NIU_GUIDE, NIU_QUICK_SETUP, NIU_ACCOUNT, OUTPUT, NIU_NETWORK, NIU_BLE_PRESETS, NIU_VIDEO, NIU_PRESETS, VEHICLES, VEHICLE_NAME, BATTERY, BATTERY_DEVICE, BATTERY_SUPPORT, BATTERY_CARD, BATTERY_FIELDS, BATTERY_RECORDS, BATTERY_DETAILS, HANDLEBAR, SOUND, ABOUT, HISTORY, FEEDBACK, HCI_GUIDE, WIFI_GUIDE, DIAGNOSTICS, LOGS, COFFEE, THANKS, SUPPORT_INFO, FULLSCREEN, NIU_INDEPENDENT }

    @Composable
    private fun Interface() {
        var page by rememberSaveable { mutableStateOf(Page.HOME) }
        var accountBusy by remember(page) { mutableStateOf(false) }
        var pairingParent by rememberSaveable { mutableStateOf(Page.SETTINGS) }
        fun showPairing() {
            pairingParent = page
            page = Page.VEHICLES
        }
        var outputParent by rememberSaveable { mutableStateOf(Page.HOME) }
        var niuNetworkParent by rememberSaveable { mutableStateOf(Page.OUTPUT) }
        var niuBlePresetParent by rememberSaveable { mutableStateOf(Page.SETTINGS) }
        var niuAccountParent by rememberSaveable { mutableStateOf(Page.SETTINGS) }
        var independentParent by rememberSaveable { mutableStateOf(Page.HOME) }
        var niuPresetParent by rememberSaveable { mutableStateOf(Page.SETTINGS) }
        var supportRoot by rememberSaveable { mutableStateOf(Page.COFFEE) }
        var supportParent by rememberSaveable { mutableStateOf(Page.SETTINGS) }
        var feedbackParent by rememberSaveable { mutableStateOf(Page.SETTINGS) }
        var feedbackShortcut by rememberSaveable { mutableStateOf<Page?>(null) }
        var quickSetupStep by rememberSaveable { mutableStateOf(1) }
        var quickSetupSession by rememberSaveable { mutableStateOf(0) }
        var diagnosticsParent by rememberSaveable { mutableStateOf(Page.SETTINGS) }
        fun showFeedback() {
            feedbackParent = page
            feedbackShortcut = null
            page = Page.FEEDBACK
        }
        fun feedbackDepth() = if (feedbackParent == Page.ABOUT) 3 else 2
        var contactAuthor by rememberSaveable { mutableStateOf(false) }
        fun showOutput(parent: Page) {
            outputParent = parent
            page = Page.OUTPUT
        }
        fun depth(destination: Page) = when (destination) {
            Page.HOME -> 0
            Page.OUTPUT -> if (outputParent == Page.SETTINGS) 2 else 1
            Page.NIU_NETWORK -> if (niuNetworkParent == Page.HOME) 1 else if (niuNetworkParent == Page.NIU_GUIDE || niuNetworkParent == Page.NIU_QUICK_SETUP || outputParent == Page.SETTINGS) 3 else 2
            Page.NIU_BLE_PRESETS -> if (niuBlePresetParent == Page.HOME) 1 else if (niuBlePresetParent == Page.NIU_GUIDE || outputParent == Page.SETTINGS) 3 else 2
            Page.NIU_VIDEO -> if (outputParent == Page.SETTINGS) 3 else 2
            Page.NIU_INDEPENDENT -> when (independentParent) {
                Page.HOME -> 1
                Page.OUTPUT -> if (outputParent == Page.SETTINGS) 3 else 2
                Page.AUTO_START -> 3
                Page.NIU_VIDEO -> if (outputParent == Page.SETTINGS) 4 else 3
                else -> 1
            }
            Page.SETTINGS, Page.FULLSCREEN -> 1
            Page.NIU_QUICK_SETUP -> 2
            Page.AUTO_START -> 2
            Page.FEEDBACK -> feedbackDepth()
            Page.HCI_GUIDE, Page.WIFI_GUIDE -> feedbackDepth() + 1
            Page.DIAGNOSTICS -> if (feedbackShortcut == Page.DIAGNOSTICS) feedbackDepth() + 1 else 2
            Page.LOGS -> when (feedbackShortcut) {
                Page.LOGS -> feedbackDepth() + 1
                Page.DIAGNOSTICS -> feedbackDepth() + 2
                else -> 3
            }
            Page.ABOUT, Page.VEHICLES, Page.VEHICLE_NAME, Page.BATTERY, Page.HANDLEBAR, Page.SOUND, Page.NIU_GUIDE -> 2
            Page.NIU_ACCOUNT -> if (niuAccountParent == Page.NIU_GUIDE || niuAccountParent == Page.NIU_QUICK_SETUP) 3 else 2
            Page.NIU_PRESETS -> if (niuPresetParent == Page.NIU_GUIDE || niuPresetParent == Page.NIU_QUICK_SETUP || (niuPresetParent == Page.OUTPUT && outputParent == Page.SETTINGS)) 3 else 2
            Page.COFFEE, Page.THANKS -> (if (supportParent == Page.ABOUT) 3 else 2) + if (destination == supportRoot) 0 else 1
            Page.BATTERY_DEVICE, Page.BATTERY_SUPPORT, Page.BATTERY_CARD, Page.BATTERY_RECORDS, Page.BATTERY_DETAILS, Page.HISTORY -> 3
            Page.BATTERY_FIELDS -> 4
            Page.SUPPORT_INFO -> if (supportParent == Page.ABOUT) 4 else 3
        }
        var checking by remember { mutableStateOf(false) }
        var fullscreenMenuOpen by remember { mutableStateOf(false) }
        // 0 = drawer fully hidden, 1 = fully open. Dragging snaps this value so the drawer follows the finger;
        // releasing animates it to the nearest settled state.
        val fullscreenDrawerProgress = remember { Animatable(0f) }
        val fullscreenDrawerScope = rememberCoroutineScope()
        fun setFullscreenMenuOpen(open: Boolean, animate: Boolean = true) {
            fullscreenMenuOpen = open
            fullscreenDrawerScope.launch {
                if (animate) {
                    fullscreenDrawerProgress.animateTo(
                        if (open) 1f else 0f,
                        tween(if (open) 220 else 180, easing = FastOutSlowInEasing),
                    )
                } else {
                    fullscreenDrawerProgress.snapTo(if (open) 1f else 0f)
                }
            }
        }
        var fullscreenMenuHint by remember { mutableStateOf(false) }
        var result by remember { mutableStateOf<UpdateResult?>(null) }
        var document by remember { mutableStateOf<UpdateResult?>(null) }
        var releaseDetails by remember { mutableStateOf<AndroidReleaseDetails?>(null) }
        var downloadingUpdate by remember { mutableStateOf<Pair<AndroidUpdates.Update, Boolean>?>(null) }
        var loadingRelease by remember { mutableStateOf<AndroidUpdates.Release?>(null) }
        var releaseError by remember { mutableStateOf<String?>(null) }
        var showBackgroundKeepAliveRationale by remember { mutableStateOf(false) }
        val service = projection
        val state = service?.state?.collectAsState()?.value ?: ProjectionState()
        niuSelectionVersionPrompt?.let { prompt ->
            val mismatch = prompt.mismatch
            AlertDialog(
                onDismissRequest = { rejectNiuSelectionVersionPrompt(prompt) },
                title = { Text("蓝牙版本与实测不一致") },
                text = {
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(
                            NiuLoc.template(
                                "当前选择的是蓝牙 {1}，本车仪表实测为蓝牙 {2}。",
                                mismatch.selectedVersion, mismatch.liveVersion,
                            ),
                        )
                        Text(
                            NiuLoc.template(
                                "是否切换到“蓝牙 {1} · 自动”？确认前本次蓝牙图片投屏暂停；保持当前选项会保留原配置并停止本次发送。",
                                mismatch.liveVersion,
                            ),
                        )
                    }
                },
                confirmButton = {
                    TextButton(onClick = {
                        val serviceNow = service
                        if (serviceNow != null) confirmNiuSelectionVersionPrompt(serviceNow, prompt)
                        else rejectNiuSelectionVersionPrompt(prompt)
                    }) { Text(NiuLoc.template("切换到蓝牙 {1} · 自动", mismatch.liveVersion)) }
                },
                dismissButton = {
                    TextButton(onClick = { rejectNiuSelectionVersionPrompt(prompt) }) {
                        Text("保持当前选项")
                    }
                },
            )
        }
        niuPhotoWarning?.let { message ->
            AlertDialog(
                onDismissRequest = { niuPhotoWarning = null },
                title = { Text("小牛蓝牙投屏") },
                text = { Text(message) },
                confirmButton = { TextButton(onClick = { niuPhotoWarning = null }) { Text("知道了") } },
            )
        }
        val autoProvisionRequest = service?.niuAutoProvisionRequest?.collectAsState()?.value
        val niuControl = rememberNiuIndependentControl(
            service = service,
            onStartCarLife = { service != null && startLocalCarLife(service) },
            onStopCarLife = { service?.stopCarLife() },
            loadSavedKey = niuIndependentModelEligible(state.model) || state.model == InstrumentModel.NIU_BLE,
        )
        var editingArea by remember(state.model) { mutableStateOf(false) }
        val niuPageActions = remember(page, state.model) { NiuSettingsPageActions() }
        LaunchedEffect(service, state.model, state.needsNiuModelSelection) {
            val active = service
            if (active != null && state.model.usesNiu && !state.needsNiuModelSelection) saveNiuWifiModel(active, state.model)
        }
        if (service != null) {
            val addresses by service.niuAddressChoices.collectAsState()
            val confirmation by service.niuWifiConfirmation.collectAsState()
            confirmation?.let { answer ->
                AlertDialog(
                    onDismissRequest = { answer(false) },
                    title = { Text("使用当前 Wi-Fi？") },
                    text = { Text("系统无法读取网络名称。请确认手机已连接仪表热点，仅本次使用当前网络，保留原预设。") },
                    confirmButton = { TextButton(onClick = { answer(true) }) { Text("本次使用当前网络") } },
                    dismissButton = { TextButton(onClick = { answer(false) }) { Text("取消") } },
                )
            }
            if (addresses.isNotEmpty()) {
                AlertDialog(
                    onDismissRequest = { service.chooseNiuDashboard(null) },
                    title = { Text("确认仪表 IP") },
                    text = {
                        Column(Modifier.verticalScroll(rememberScrollState())) {
                            Text("仅选择你能确认的仪表。局域网服务名称不能证明设备身份。地址只用于本次连接。")
                            addresses.forEach { ip ->
                                TextButton(onClick = { service.chooseNiuDashboard(ip) }) { RawText(ip) }
                            }
                        }
                    },
                    confirmButton = { TextButton(onClick = { service.chooseNiuDashboard(null) }) { Text("取消") } },
                )
            }
        }
        if (service != null && autoProvisionRequest != null) {
            val request = autoProvisionRequest
            val setupModeActive = runCatching {
                service.niuSettings(request.model).let {
                    it.connectionMode == request.mode && (request.mode != NiuConnectionMode.DASHBOARD_WIFI || it.dashboardCompatibility)
                }
            }.getOrDefault(false)
            if (state.model != request.model || !setupModeActive) {
                LaunchedEffect(request.id, state.model, setupModeActive) {
                    service.cancelNiuAutoProvision(request.id)
                }
            } else {
                NiuNetworkSetupDialog(
                    service, request.model, request.mode,
                    dismiss = { service.cancelNiuAutoProvision(request.id) },
                    onStartProjection = {
                        val started = when (val kind = request.kind) {
                            is NiuAutoStartKind.CarLife -> startLocalCarLife(
                                service,
                                withInstrument = kind.withInstrument,
                                allowNiuAutoProvision = false,
                                hostOverride = kind.host,
                            )
                            is NiuAutoStartKind.Independent ->
                                service.resumeNiuIndependentAfterAutoProvision(request.id)
                        }
                        if (started) service.clearNiuAutoProvision(request.id)
                        started
                    },
                    autoMode = true,
                    autoProfile = request.manualProfile,
                    onOpenManualPhoneSettings = {
                        service.cancelNiuAutoProvision(request.id)
                        niuNetworkParent = Page.HOME
                        page = Page.NIU_NETWORK
                    },
                )
            }
        }
        var wifiManager by remember { mutableStateOf(false) }
    if (wifiManager && service != null && state.model.usesNiu) {
        NiuSharedNetworkEditorDialog(service, state.model, service.niuSettings(state.model).connectionMode,
            onDismiss = { wifiManager = false }, onUsed = { wifiManager = false })
    }
    var presetPicker by remember { mutableStateOf(false) }
    var bluetoothManager by remember { mutableStateOf(false) }
        var bleConnection by remember { mutableStateOf(false) }
        var attemptedBle by rememberSaveable { mutableStateOf(false) }
        val bleModel = state.model == InstrumentModel.NIU_BLE
        val selectedPreset = remember(service, presetPicker, bluetoothManager, page, blePresetRevision) {
            service?.let { NiuBlePresets.selected(it) }
        }
        val presetCapabilityMode = if (state.model.usesNiu) {
            service?.let { runCatching { it.niuSettings(state.model).connectionMode }.getOrNull() }
        } else null
        val independentState = service?.niuIndependentState?.collectAsState()?.value
        val independentRunning = independentState?.running == true
        val niuAutoStopTokenState = remember(service) { mutableStateOf(0) }
        val niuAutoStopEvents = service?.niuAutoStopBleStopEvents
        LaunchedEffect(niuAutoStopEvents) {
            niuAutoStopEvents?.collect {
                niuAutoStopTokenState.value++
                bleConnection = false
            }
        }
        val bleIndependent = bleModel && independentRunning
        val bleRunning = state.carLifeRunning || bleIndependent
        val bleReady = bleIndependent || state.pictureReady
        var wasBleIndependent by remember(service) { mutableStateOf(false) }
        LaunchedEffect(bleIndependent) {
            if (bleIndependent && page == Page.NIU_INDEPENDENT) page = Page.HOME
            if (wasBleIndependent && !bleIndependent) bleConnection = false
            wasBleIndependent = bleIndependent
        }
        LaunchedEffect(bleModel, bleRunning, bleReady, resumed, page, presetPicker, bluetoothManager) {
            if (!bleModel || !bleRunning) attemptedBle = false
            if (!bleModel) bleConnection = false
            if (service != null && bleModel && bleRunning && bleReady &&
                resumed && page == Page.HOME && !attemptedBle && !presetPicker && !bluetoothManager) {
                attemptedBle = true
                if (selectedPreset != null && warnIfWifiOnly()) {
                    if (bleIndependent) service.stopIndependentNiuSource()
                    return@LaunchedEffect
                }
                if (selectedPreset != null) {
                    service.record("蓝牙投屏：画面就绪，开始匹配预设仪表")
                    bleConnection = true
                } else {
                    service.record("蓝牙投屏：画面已就绪，未选择蓝牙预设，等待手动连接")
                }
            }
        }
        if (service != null && (presetPicker || bluetoothManager)) {
            NiuBleSection(diagnostics = service.niuBleLog, onLog = service::record,
                currentPreviewFrame = service::currentPreviewFrame, requestFrames = service::requestNiuFrames,
                capabilityMode = presetCapabilityMode,
                presetManagement = bluetoothManager,
                presetRevision = blePresetRevision,
                onPresetChanged = { blePresetRevision++ },
                onOpenManagement = {
                    presetPicker = false
                    bluetoothManager = true
                },
                homeDismiss = {
                    if (bluetoothManager) blePresetRevision++
                    bleConnection = false
                    presetPicker = false
                    bluetoothManager = false
                },
                onManualConnect = if (page == Page.HOME && bleModel) {
                    { if (!warnIfWifiOnly()) { attemptedBle = true; bleConnection = true } }
                } else null)
        }
        // Move the running sender with its composition rather than disposing the BLE
        // owner when AnimatedContent removes HOME. No new capture or authorization.
        val activePhotos = remember(service) { mutableStateOf(false) }
        val bleSource = independentState?.mode?.takeIf { bleIndependent }
        val homePanel = remember(service, bleSource) {
            androidx.compose.runtime.movableContentOf<Boolean> { ready ->
                if (service != null) {
                    val options = remember(page, activePhotos.value, photoSelection, blePresetRevision) { currentPhotoOptions(service) }
                    NiuBleSection(diagnostics = service.niuBleLog, onLog = service::record,
                        currentPreviewFrame = if (bleIndependent) service::currentBleIndependentFrame else service::currentPreviewFrame,
                        requestFrames = { if (!bleIndependent) service.requestNiuFrames(it) },
                        onPhotoConfirmed = { if (bleIndependent) service.confirmBleIndependentFrame() },
                        independentMode = bleSource,
                        independentStreamEnded = if (bleIndependent) service.bleIndependentEndCallback() else null,
                        photoOptions = options, homeDismiss = {
                            bleConnection = false
                            service.clearNiuBlePhotoProjection()
                            if (bleIndependent) service.stopIndependentNiuSource()
                        }, pictureReady = ready,
                        homeStream = activePhotos,
                        presetRevision = blePresetRevision,
                        onBleLinkStateChanged = service::updateNiuBleLinkState,
                        onBlePhotoActiveChanged = service::updateNiuBlePhotoProjection,
                        onBlePhotoStopped = service::clearNiuBlePhotoProjection,
                        autoStopToken = niuAutoStopTokenState.value,
                        onWheel = { direction, session -> service.onNiuBleWheel(direction, session) })
                }
            }
        }
        LaunchedEffect(bleRunning, activePhotos.value) {
            if (activePhotos.value && !bleRunning) bleConnection = false
        }
        if (page != Page.HOME && (activePhotos.value || bleIndependent) && bleModel && bleConnection && bleRunning) {
            Box(Modifier.size(0.dp).clipToBounds()) { homePanel(bleReady) }
        }
        val pageState = rememberSaveableStateHolder()
        LaunchedEffect(widgetOpenRequest, resumed, state.pictureReady, state.carLifeRunning, service) {
            val token = widgetOpenRequest ?: return@LaunchedEffect
            if (service == null || !resumed) return@LaunchedEffect
            if (service.widgetSession !== token) {
                widgetOpenRequest = null
                return@LaunchedEffect
            }
            if (!state.pictureReady) return@LaunchedEffect
            page = Page.FULLSCREEN
            delay(750)
            if (service.widgetSession === token && page == Page.FULLSCREEN) captureWidgetPicture(service)
            if (widgetOpenRequest === token) widgetOpenRequest = null
        }
        LaunchedEffect(resumed, state.pictureReady, state.fullAmapPending) {
            if (resumed && state.pictureReady && state.fullAmapPending && service != null) {
                // The car host can still bring its default navigation to the front after the first video frame.
                delay(2_500)
                service.setFullAmapPending(false)
                openFullAmap(service, state.width, state.height)
            }
        }
        LaunchedEffect(service, resumed, state.pendingCarLifeStart, state.connected) {
            if (service != null && resumed && state.pendingCarLifeStart && state.connected && !state.carLifeRunning) {
                startLocalCarLife(service)
            }
        }
        val idle = service != null && !state.carLifeRunning && !state.outputRunning && !state.connecting
        fun check(manual: Boolean) {
            if (checking || downloadingUpdate != null || loadingRelease != null) return
            val currentSession = projection?.state?.value
            if (currentSession?.let { it.carLifeRunning || it.outputRunning || it.connecting } == true) {
                if (manual) result = UpdateResult("请先停止投屏", "结束连接或投屏后再检查更新。")
                return
            }
            checking = true
            lifecycleScope.launch {
                try {
                    val check = AndroidUpdates.inspect()
                    AndroidUpdates.markChecked(this@MainActivity)
                    val current = projection?.state?.value
                    val stillIdle = current != null && !current.carLifeRunning && !current.outputRunning && !current.connecting
                    if (manual) {
                        if (check == null) result = UpdateResult("尚无 Android 发布", "公开发布后，可在这里查看版本与下载入口。")
                        else {
                            // A release without update.json is still shown, but only links to GitHub.
                            releaseError = null
                            releaseDetails = AndroidReleaseDetails(check.release, check.update, automatic = false)
                        }
                    } else if (resumed && stillIdle && page == Page.HOME && releaseDetails == null && result == null) {
                        val update = check?.update
                        val release = check?.release
                        if (update != null && release != null && update.build > BuildConfig.VERSION_CODE &&
                            update.minSdk <= Build.VERSION.SDK_INT &&
                            !AndroidUpdates.isIgnored(this@MainActivity, update.build)) {
                            releaseError = null
                            releaseDetails = AndroidReleaseDetails(release, update, automatic = true)
                        }
                    }
                } catch (cancelled: kotlinx.coroutines.CancellationException) {
                    throw cancelled
                } catch (failure: Exception) {
                    AndroidUpdates.markChecked(this@MainActivity, failed = true)
                    if (manual) result = UpdateResult("检查更新失败", failure.message ?: "请稍后重试")
                } finally {
                    checking = false
                }
            }
        }
        val canAutoCheck = resumed && idle && !checking && downloadingUpdate == null &&
            releaseDetails == null && result == null && page == Page.HOME
        LaunchedEffect(service, resumed) {
            if (service == null || !resumed || !niuColdStart.pending) return@LaunchedEffect
            val current = service.state.value
            val ready = canAutoCheck && !isInPictureInPictureMode && !current.needsNiuModelSelection &&
                !presetPicker && !bluetoothManager && !wifiManager && !editingArea && niuPhotoWarning == null &&
                service.niuAutoProvisionRequest.value == null && service.canEditNiuPresets()
            val enabled = hostPreferences.getBoolean(NIU_AUTO_START, false)
            val source = niuColdStart.consume(enabled, current.model, niuControl.selected, ready)
            if (source == null) {
                if (enabled && current.model.isNiuProjection) {
                    service.record("自动启动已跳过 · " + when {
                        current.needsNiuModelSelection -> "尚未选择车型预设"
                        !ready -> "首页未就绪或已有操作正在进行"
                        else -> "当前预设不支持所选来源"
                    })
                }
                return@LaunchedEffect
            }
            val settings = if (current.model.usesNiu) service.niuSettings(current.model) else null
            val needsBle = current.model == InstrumentModel.NIU_BLE || settings?.dashboardCompatibility == true ||
                settings?.connectionMode == NiuConnectionMode.PHONE_HOTSPOT
            val missing = when {
                source == NiuWifiSourceMode.CARLIFE && selectedHost == null -> "请先安装或选择本机车联组件"
                needsBle && NiuBlePresets.selected(service) == null -> "请先选择蓝牙预设"
                else -> null
            }
            if (missing != null) {
                service.record("自动启动已跳过 · $missing")
                NiuToast.makeText(this@MainActivity, missing, android.widget.Toast.LENGTH_SHORT).show()
                return@LaunchedEffect
            }
            service.record("自动启动 · 按上次选择启动 " + source.title)
            if (source == NiuWifiSourceMode.CARLIFE) {
                startLocalCarLife(service)
            } else {
                // Use the same location / screen consent launchers as the home button.
                niuControl.requestStartSelected()
            }
        }
        LaunchedEffect(canAutoCheck, service, state.model, selectedHost) {
            if (canAutoCheck && service != null && service.automatic(state.model) && selectedHost != null) {
                while (true) {
                    delay(2500)
                    if (service.instrumentReady(hasWifiPermission()) && resumed && page == Page.HOME) {
                        startLocalCarLife(service)
                        break
                    }

                }
            }
        }
        LaunchedEffect(canAutoCheck) {
            if (!canAutoCheck) return@LaunchedEffect
            delay(2_000)
            while (true) {
                if (AndroidUpdates.isDue(this@MainActivity)) check(false)
                delay(60_000)
            }
        }
        LaunchedEffect(Unit) {
            if (BuildConfig.DEBUG && intent.getBooleanExtra("show_update_preview", false)) {
                intent.removeExtra("show_update_preview")
                val release = AndroidUpdates.Release("android-v1.0.8", "CarWithin Android 1.0.8",
                    "此弹窗用于预览自动更新界面。", "", 14_000_000L, true)
                val update = AndroidUpdates.Update(release, "1.0.8", BuildConfig.VERSION_CODE + 1,
                    26, release.notes, "", 14_000_000L, "")
                releaseDetails = AndroidReleaseDetails(release, update, automatic = true, preview = true)
            }
        }
        fun back() {
            if (page == Page.NIU_ACCOUNT && accountBusy) return
            if (page == Page.NIU_QUICK_SETUP && quickSetupStep > 1) {
                quickSetupStep--
                return
            }
            if (page == Page.NIU_VIDEO && niuPageActions.advanced) {
                niuPageActions.advanced = false
                return
            }
            if (page == Page.FULLSCREEN) widgetOpenRequest = null
            page = when (page) {
                Page.VEHICLES -> pairingParent
                Page.FEEDBACK -> feedbackParent
                Page.HCI_GUIDE, Page.WIFI_GUIDE -> Page.FEEDBACK
                Page.DIAGNOSTICS -> if (feedbackShortcut == Page.DIAGNOSTICS) Page.FEEDBACK else diagnosticsParent
                Page.ABOUT, Page.VEHICLE_NAME, Page.BATTERY, Page.HANDLEBAR, Page.SOUND, Page.NIU_GUIDE, Page.AUTO_START -> Page.SETTINGS
                Page.NIU_QUICK_SETUP -> Page.SETTINGS
                Page.NIU_ACCOUNT -> niuAccountParent
                Page.LOGS -> if (feedbackShortcut == Page.LOGS) Page.FEEDBACK else Page.DIAGNOSTICS
                Page.NIU_PRESETS -> niuPresetParent
                Page.NIU_BLE_PRESETS -> niuBlePresetParent
                Page.BATTERY_FIELDS -> Page.BATTERY_CARD
                Page.BATTERY_DEVICE, Page.BATTERY_SUPPORT, Page.BATTERY_CARD, Page.BATTERY_RECORDS, Page.BATTERY_DETAILS -> Page.BATTERY
                Page.HISTORY -> Page.ABOUT
                Page.SUPPORT_INFO -> supportRoot
                Page.COFFEE, Page.THANKS -> if (page != supportRoot) supportRoot else supportParent
                Page.OUTPUT -> outputParent
                Page.NIU_NETWORK -> niuNetworkParent
                Page.NIU_VIDEO -> Page.OUTPUT
                Page.NIU_INDEPENDENT -> independentParent
                else -> Page.HOME
            }
        }
        BackHandler(page != Page.HOME) { back() }
        val inFullscreen = (page == Page.FULLSCREEN || floatingPreview) && service != null
        val previewVisible = inFullscreen ||
            (page == Page.HOME && service != null && state.carLifeRunning && state.pictureReady)
        val hasModal = result != null || releaseDetails != null || downloadingUpdate != null
        val otherDialogOpen = wifiManager || hasModal || editingArea || contactAuthor || presetPicker ||
            bluetoothManager || bleConnection || autoProvisionRequest != null || showBackgroundKeepAliveRationale
        val projecting = state.carLifeRunning || state.outputRunning || state.browserUrl != null || independentRunning
        val canExplainKeepAlive = service != null && projecting && state.backgroundLocationKeepAlive &&
            resumed && !otherDialogOpen
        LaunchedEffect(canExplainKeepAlive) {
            if (!canExplainKeepAlive || NiuRideTracker.hasPermission(this@MainActivity)) return@LaunchedEffect
            val key = "niu.keepAliveRationaleShown.v1"
            if (!hostPreferences.getBoolean(key, false)) {
                hostPreferences.edit().putBoolean(key, true).apply()
                showBackgroundKeepAliveRationale = true
            }
        }
        val preserveVirtualIme = previewVisible && fullAmapEnabled && !hasModal
        // Normal fullscreen stays focusable for Back even with the virtual IME; Home and fullscreen
        // use FLAG_ALT_FOCUSABLE_IM. PiP keeps the existing non-focusable overlay behavior.
        val previewFocusFlag = if (inFullscreen && floatingPreview) WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
            else WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM
        DisposableEffect(preserveVirtualIme, previewFocusFlag) {
            if (preserveVirtualIme) window.addFlags(previewFocusFlag)
            onDispose {
                if (preserveVirtualIme) window.clearFlags(previewFocusFlag)
            }
        }
        val immersiveFullscreen = page == Page.FULLSCREEN && service != null && !floatingPreview
        DisposableEffect(immersiveFullscreen) {
            updateImmersiveFullscreen(immersiveFullscreen)
            onDispose { if (immersiveFullscreen) updateImmersiveFullscreen(false) }
        }
        LaunchedEffect(immersiveFullscreen) {
            if (!immersiveFullscreen) {
                setFullscreenMenuOpen(false, animate = false)
                fullscreenMenuHint = false
                return@LaunchedEffect
            }
            if (!navigationPreferences.getBoolean("fullscreen_drawer_hint_seen_v2", false)) {
                navigationPreferences.edit().putBoolean("fullscreen_drawer_hint_seen_v2", true).apply()
                fullscreenMenuHint = true
                delay(3_200)
                fullscreenMenuHint = false
            }
        }
        val fullscreenLandscape = page == Page.FULLSCREEN && !floatingPreview && service != null && state.width >= state.height
        DisposableEffect(fullscreenLandscape) {
            requestedOrientation = if (fullscreenLandscape) {
                ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
            } else {
                ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
            }
            onDispose { requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED }
        }
        val exitButtonVisible = inFullscreen && !floatingPreview
        val exitTargetAlpha = remember { mutableFloatStateOf(NiuFullscreenExitFadePolicy.VISIBLE_ALPHA) }
        val exitButtonAlpha by animateFloatAsState(
            targetValue = exitTargetAlpha.floatValue,
            animationSpec = tween(
                durationMillis = if (exitTargetAlpha.floatValue < NiuFullscreenExitFadePolicy.VISIBLE_ALPHA) {
                    NiuFullscreenExitFadePolicy.FADE_OUT_DURATION_MS
                } else {
                    NiuFullscreenExitFadePolicy.FADE_IN_DURATION_MS
                },
            ),
            label = "fullscreenExitAlpha",
        )
        val exitFadeHandler = remember { Handler(Looper.getMainLooper()) }
        val exitFadeRunnable = remember {
            Runnable { exitTargetAlpha.floatValue = NiuFullscreenExitFadePolicy.IDLE_ALPHA }
        }
        fun scheduleExitFade() {
            exitFadeHandler.removeCallbacks(exitFadeRunnable)
            exitFadeHandler.postDelayed(exitFadeRunnable, NiuFullscreenExitFadePolicy.IDLE_DELAY_MS)
        }
        fun wakeExitFade() {
            exitTargetAlpha.floatValue = NiuFullscreenExitFadePolicy.VISIBLE_ALPHA
            scheduleExitFade()
        }
        DisposableEffect(exitButtonVisible) {
            if (exitButtonVisible) {
                exitTargetAlpha.floatValue = NiuFullscreenExitFadePolicy.VISIBLE_ALPHA
                scheduleExitFade()
            } else {
                exitFadeHandler.removeCallbacks(exitFadeRunnable)
            }
            onDispose { exitFadeHandler.removeCallbacks(exitFadeRunnable) }
        }
        if (inFullscreen) {
            BoxWithConstraints(Modifier.fillMaxSize().background(UiColor(0xFF030819))) {
                val videoRatio = state.width.toFloat() / state.height.coerceAtLeast(1)
                val containerRatio = if (maxHeight > 0.dp) maxWidth / maxHeight else videoRatio
                val fit = if (containerRatio > videoRatio) {
                    Modifier.fillMaxHeight().aspectRatio(videoRatio, matchHeightConstraintsFirst = true)
                } else {
                    Modifier.fillMaxWidth().aspectRatio(videoRatio)
                }
                Box(fit.align(Alignment.Center)) {
                    AndroidView(
                        modifier = Modifier.fillMaxSize(),
                        factory = { previewView(it, service, ::wakeExitFade) },
                    )
                    val card by service.batteryCard.frame.collectAsState()
                    BatteryOverlay(card, Modifier.fillMaxSize())
                }
                if (!floatingPreview) {
                    Button(
                        onClick = { back() },
                        modifier = Modifier.align(Alignment.TopStart).safeDrawingPadding().padding(12.dp)
                            .heightIn(min = 48.dp)
                            .graphicsLayer { alpha = exitButtonAlpha },
                        shape = RoundedCornerShape(14.dp),
                        colors = ButtonDefaults.buttonColors(
                            containerColor = UiColor(0xD9111827),
                            contentColor = UiColor.White,
                        ),
                        contentPadding = androidx.compose.foundation.layout.PaddingValues(horizontal = 14.dp, vertical = 8.dp),
                    ) {
                        Icon(Icons.Outlined.Close, contentDescription = null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("退出全屏", fontWeight = FontWeight.Bold)
                    }
                    val drawerWidth = (maxWidth * 0.38f).coerceAtMost(360.dp)
                        .coerceAtLeast(minOf(280.dp, maxWidth * 0.86f))
                    val density = LocalDensity.current
                    val drawerWidthPx = with(density) { drawerWidth.toPx() }
                    val openThreshold = with(density) { 24.dp.toPx() }
                    val closeThreshold = with(density) { 48.dp.toPx() }
                    // Keep the activation strip narrow so the map remains touchable:
                    // swipe left to open the drawer, including gestures that start right at the bezel.
                    Box(
                        Modifier
                            .align(Alignment.CenterEnd)
                            .fillMaxHeight(0.65f)
                            .width(24.dp)
                            .systemGestureExclusion()
                            .pointerInput(drawerWidthPx) {
                                var drag = 0f
                                var startProgress = 0f
                                var snapJob: Job? = null
                                detectHorizontalDragGestures(
                                    onDragStart = {
                                        drag = 0f
                                        startProgress = fullscreenDrawerProgress.value
                                    },
                                    onHorizontalDrag = { change, dragAmount ->
                                        drag += dragAmount
                                        change.consume()
                                        snapJob?.cancel()
                                        snapJob = fullscreenDrawerScope.launch {
                                            fullscreenDrawerProgress.snapTo(
                                                (startProgress - drag / drawerWidthPx).coerceIn(0f, 1f),
                                            )
                                        }
                                    },
                                    onDragEnd = {
                                        snapJob?.cancel()
                                        if (drag <= -openThreshold) {
                                            fullscreenMenuHint = false
                                            setFullscreenMenuOpen(true)
                                        } else {
                                            setFullscreenMenuOpen(false)
                                        }
                                    },
                                    onDragCancel = {
                                        snapJob?.cancel()
                                        setFullscreenMenuOpen(false)
                                    },
                                )
                            },
                    )
                    BackHandler(enabled = fullscreenMenuOpen) { setFullscreenMenuOpen(false) }
                    if (fullscreenDrawerProgress.value > 0f || fullscreenMenuOpen) {
                        Box(
                            Modifier
                                .fillMaxSize()
                                .graphicsLayer { alpha = fullscreenDrawerProgress.value * 0.45f }
                                .background(UiColor.Black)
                                .pointerInput(Unit) { detectTapGestures { setFullscreenMenuOpen(false) } },
                        )
                    }
                    // Offset (not graphicsLayer translation) keeps hit testing aligned with the visible drawer.
                    Surface(
                        modifier = Modifier
                            .align(Alignment.CenterEnd)
                            .fillMaxHeight()
                            .width(drawerWidth)
                            .offset {
                                IntOffset(
                                    (drawerWidthPx * (1f - fullscreenDrawerProgress.value)).roundToInt(),
                                    0,
                                )
                            }
                            .systemGestureExclusion()
                            .clickable(
                                interactionSource = remember { MutableInteractionSource() },
                                indication = null,
                                onClick = {},
                            )
                            .pointerInput(drawerWidthPx) {
                                var drag = 0f
                                var startProgress = 1f
                                var snapJob: Job? = null
                                detectHorizontalDragGestures(
                                    onDragStart = {
                                        drag = 0f
                                        startProgress = fullscreenDrawerProgress.value
                                    },
                                    onHorizontalDrag = { change, dragAmount ->
                                        drag += dragAmount
                                        if (drag > 0f) change.consume()
                                        snapJob?.cancel()
                                        snapJob = fullscreenDrawerScope.launch {
                                            fullscreenDrawerProgress.snapTo(
                                                (startProgress - drag / drawerWidthPx).coerceIn(0f, 1f),
                                            )
                                        }
                                    },
                                    onDragEnd = {
                                        snapJob?.cancel()
                                        setFullscreenMenuOpen(drag < closeThreshold)
                                    },
                                    onDragCancel = {
                                        snapJob?.cancel()
                                        setFullscreenMenuOpen(true)
                                    },
                                )
                            },
                        color = MaterialTheme.colorScheme.surface,
                        contentColor = MaterialTheme.colorScheme.onSurface,
                        shape = RoundedCornerShape(topStart = 24.dp, bottomStart = 24.dp),
                        tonalElevation = 3.dp,
                        shadowElevation = 12.dp,
                    ) {
                        Column(
                            Modifier
                                .fillMaxSize()
                                .safeDrawingPadding()
                                .verticalScroll(rememberScrollState())
                                .padding(vertical = 8.dp),
                        ) {
                            FullscreenDrawerAction("退出全屏") {
                                setFullscreenMenuOpen(false)
                                back()
                            }
                            HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.35f),
                                modifier = Modifier.padding(horizontal = 16.dp))
                            if (state.carLifeRunning && packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)) {
                                FullscreenDrawerAction("悬浮窗") {
                                    setFullscreenMenuOpen(false)
                                    openFloatingWindow(state)
                                }
                                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.35f),
                                    modifier = Modifier.padding(horizontal = 16.dp))
                            }
                            FullscreenDrawerAction("停止 CarLife", danger = true) {
                                setFullscreenMenuOpen(false)
                                service.stopCarLife()
                                back()
                            }
                        }
                    }
                    AnimatedVisibility(
                        visible = fullscreenMenuHint,
                        modifier = Modifier.align(Alignment.BottomCenter).safeDrawingPadding().padding(bottom = 28.dp),
                        enter = fadeIn(tween(200)),
                        exit = fadeOut(tween(300)),
                        label = "CarLife fullscreen hint",
                    ) {
                        Text("从屏幕右侧边缘向左滑，打开全屏菜单",
                            modifier = Modifier
                                .background(UiColor.Black.copy(alpha = 0.74f), RoundedCornerShape(20.dp))
                                .padding(horizontal = 18.dp, vertical = 10.dp),
                            color = UiColor.White,
                            style = MaterialTheme.typography.bodyMedium)
                    }
                }
            }
        } else {
            Scaffold(
                containerColor = MaterialTheme.colorScheme.background,
                topBar = {
                    Box(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.background)
                        .statusBarsPadding().heightIn(min = 58.dp).padding(horizontal = 16.dp)) {
                        val title = when (page) {
                            Page.HOME -> "CarWithin"
                            Page.SETTINGS -> "设置"
                            Page.AUTO_START -> if (state.model.isNiuProjection) "自动启停" else "自动启动"
                            Page.NIU_GUIDE -> "使用说明"
                            Page.NIU_QUICK_SETUP -> "一键配置"
                            Page.NIU_ACCOUNT -> "小牛账号"
                            Page.OUTPUT -> state.model.settingsTitle
                            Page.NIU_NETWORK -> "Wi-Fi 预设"
                            Page.NIU_BLE_PRESETS -> "蓝牙预设"
                            Page.NIU_VIDEO -> if (niuPageActions.advanced) "高级投屏选项" else "Wi-Fi 输出设置"
                            Page.NIU_INDEPENDENT -> "小牛独立投屏"
                            Page.NIU_PRESETS -> "车型预设"
                            Page.VEHICLES -> "车辆配对"
                            Page.VEHICLE_NAME -> "车辆名称与按钮"
                            Page.HANDLEBAR -> "车把按键"
                            Page.BATTERY -> "电池与 BMS"
                            Page.BATTERY_DEVICE -> "BMS 连接设备"
                            Page.BATTERY_SUPPORT -> "板型与支持范围"
                            Page.BATTERY_CARD -> "BMS 卡片显示"
                            Page.BATTERY_FIELDS -> "字段顺序"
                            Page.BATTERY_RECORDS -> "本次统计与记录"
                            Page.BATTERY_DETAILS -> "电池详情"
                            Page.SOUND -> "声音"
                            Page.FEEDBACK -> "反馈和建议"
                            Page.HCI_GUIDE -> "蓝牙 HCI 抓包"
                            Page.WIFI_GUIDE -> "Wi-Fi 抓包"
                            Page.ABOUT -> "关于"
                            Page.HISTORY -> "版本记录"
                            Page.DIAGNOSTICS -> "诊断与实验"
                            Page.LOGS -> "日志"
                            Page.COFFEE -> "请我喝杯咖啡"
                            Page.THANKS -> "赞赏与支持"
                            Page.SUPPORT_INFO -> "名单说明"
                            Page.FULLSCREEN -> "CarLife"
                        }
                        Text(title, modifier = Modifier.align(Alignment.Center).padding(horizontal = 56.dp),
                            textAlign = TextAlign.Center,
                            style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                        if (page != Page.HOME && page != Page.SETTINGS) {
                            NavigationButton(Icons.AutoMirrored.Outlined.ArrowBack, "返回",
                                Modifier.align(Alignment.CenterStart), enabled = !accountBusy, onClick = ::back)
                        }
                        when (page) {
                            Page.HOME -> NavigationButton(Icons.Outlined.Settings, "设置",
                                Modifier.align(Alignment.CenterEnd)) { page = Page.SETTINGS }
                            Page.SETTINGS -> NavigationButton(Icons.Outlined.Check, "完成",
                                Modifier.align(Alignment.CenterEnd), primary = true, onClick = ::back)
                            Page.NIU_NETWORK, Page.NIU_VIDEO -> NavigationButton(Icons.Outlined.Check, "保存",
                                Modifier.align(Alignment.CenterEnd), primary = true,
                                enabled = niuPageActions.canSave) { niuPageActions.save?.invoke() }
                            Page.NIU_INDEPENDENT -> NavigationButton(Icons.Outlined.Check, "完成",
                                Modifier.align(Alignment.CenterEnd), primary = true, onClick = ::back)
                            Page.NIU_BLE_PRESETS -> NavigationButton(Icons.Outlined.Check, "完成",
                                Modifier.align(Alignment.CenterEnd), primary = true, onClick = ::back)
                            Page.COFFEE, Page.THANKS -> NavigationButton(Icons.Outlined.Info, "名单说明",
                                Modifier.align(Alignment.CenterEnd)) { page = Page.SUPPORT_INFO }
                            else -> Unit
                        }
                    }
                },
            ) { padding ->
                AnimatedContent(
                    targetState = page,
                    modifier = Modifier.fillMaxSize().padding(padding).clipToBounds(),
                    transitionSpec = {
                        val direction = if (depth(targetState) >= depth(initialState)) 1 else -1
                        (slideInHorizontally(tween(250, easing = FastOutSlowInEasing)) { direction * it / 5 } +
                            fadeIn(tween(200))) togetherWith
                            (slideOutHorizontally(tween(220, easing = FastOutSlowInEasing)) { -direction * it / 7 } +
                                fadeOut(tween(140)))
                    },
                    label = "CarWithin page transition",
                ) { visiblePage ->
                    pageState.SaveableStateProvider(visiblePage.name) {
                        if (visiblePage == Page.COFFEE || visiblePage == Page.THANKS) {
                            SupportContent(coffee = visiblePage == Page.COFFEE)
                            return@SaveableStateProvider
                        }
                        val mainScroll = rememberScrollState()
                        val advancedScroll = rememberScrollState()
                        Column(
                            Modifier.fillMaxSize()
                                .then(if (visiblePage == Page.NIU_ACCOUNT) Modifier.imePadding() else Modifier)
                                .verticalScroll(
                                    if (visiblePage == Page.NIU_VIDEO && niuPageActions.advanced) advancedScroll else mainScroll
                                ).padding(horizontal = 20.dp, vertical = 18.dp),
                            verticalArrangement = Arrangement.spacedBy(22.dp),
                        ) {
                            when (visiblePage) {
                                Page.HOME -> {
                                    if (service == null) Text("正在启动投屏服务…")
                                    else Home(service, state, { showOutput(Page.HOME) }, ::showPairing, { page = Page.FULLSCREEN }, visiblePage == page,
                                        openPresets = {
                                            niuBlePresetParent = Page.HOME
                                            bleConnection = false
                                            page = Page.NIU_BLE_PRESETS
                                        },
                                        openModels = { niuPresetParent = Page.HOME; page = Page.NIU_PRESETS },
                                        bleConnection = bleConnection, closeBle = { bleConnection = false; service?.clearNiuBlePhotoProjection() },
                                        homePanel = { if (page == Page.HOME) homePanel(bleReady) },
                                        preset = selectedPreset,
                                        niuControl = niuControl,
                                        openNiuNetwork = {
                                            niuNetworkParent = Page.HOME
                                            page = Page.NIU_NETWORK
                                        },
                                        onOpenNiuIndependent = {
                                            independentParent = Page.HOME
                                            page = Page.NIU_INDEPENDENT
                                        })
                                }
                                Page.OUTPUT -> if (service != null) Output(service, state, ::showPairing,
                                    openNiuPresets = {
                                        niuPresetParent = Page.OUTPUT
                                        page = Page.NIU_PRESETS
                                    },
                                    openNiuNetwork = {
                                        niuNetworkParent = Page.OUTPUT
                                        page = Page.NIU_NETWORK
                                    },
                                    openNiuVideo = { page = Page.NIU_VIDEO },
                                    openNiuIndependent = {
                                        independentParent = Page.OUTPUT
                                        page = Page.NIU_INDEPENDENT
                                    },
                                    openDisplayArea = { editingArea = true },
                                    onOpenBle = {
                                        niuBlePresetParent = Page.OUTPUT
                                        page = Page.NIU_BLE_PRESETS
                                    })
                                Page.NIU_NETWORK -> if (service != null) {
                                    NiuNetworkSettingsPage(
                                        service, state, niuPageActions,
                                        onScanP2p = ::scan,
                                        wifiPermissionDenied = wifiPermissionDenied,
                                        onOpenAppSettings = {
                                            open("package:$packageName", android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                                        },
                                    ) { page = niuNetworkParent }
                                }
                                Page.NIU_VIDEO -> if (service != null) {
                                    NiuVideoSettingsPage(service, state, niuPageActions,
                                        onSaved = { page = Page.OUTPUT },
                                        onSavedEditArea = {
                                            editingArea = true
                                            page = Page.OUTPUT
                                        },
                                        onOpenIndependent = {
                                            independentParent = Page.NIU_VIDEO
                                            page = Page.NIU_INDEPENDENT
                                        },
                                        onOpenNetwork = {
                                            niuNetworkParent = Page.NIU_VIDEO
                                            page = Page.NIU_NETWORK
                                        })
                                }
                                Page.AUTO_START -> if (service != null) {
                                    val niuLaunch = state.model.isNiuProjection
                                    val supported = niuLaunch || state.model.canProbe
                                    Group("应用启动") {
                                        var automatic by remember(service, state.model) {
                                            mutableStateOf(if (niuLaunch) hostPreferences.getBoolean(NIU_AUTO_START, false)
                                                else service.automatic(state.model))
                                        }
                                        val autoStartLabel = when {
                                            niuLaunch -> "打开应用时自动投屏"
                                            supported -> "检测到仪表后自动启动"
                                            else -> "应用启动"
                                        }
                                        Setting(Icons.Outlined.PlayArrow, Green, autoStartLabel,
                                            subtitle = when {
                                                niuLaunch -> "完全退出后打开 App，按上次选择的模式启动。整屏投屏需要系统授权。从后台返回时不会重复启动。"
                                                state.model == InstrumentModel.LIKEMOTO -> "在首页自动连接已记住的戈壁仪表，收到应答后启动 CarLife。"
                                                supported -> "在首页收到仪表应答后启动本机 CarLife。"
                                                else -> "当前输出不支持自动启动。"
                                            },
                                            enabled = supported,
                                            trailing = {
                                                if (supported) {
                                                    Switch(automatic, { enabled ->
                                                        automatic = enabled
                                                        if (niuLaunch) hostPreferences.edit().putBoolean(NIU_AUTO_START, enabled).apply()
                                                        else service.setAutomatic(enabled)
                                                    })
                                                }
                                            })
                                        if (niuLaunch) {
                                            Rule()
                                            var autoStop by remember(service, state.model) {
                                                mutableStateOf(NiuAutoStopSettings.enabled(applicationContext))
                                            }
                                            Setting(Icons.Outlined.PlayArrow, Red, "断开车辆时自动停止",
                                                subtitle = "投屏连接建立后，当前车辆相关链路全部断开约 3 秒时停止本次投屏。默认关闭。",
                                                trailing = {
                                                    Switch(autoStop, { enabled ->
                                                        autoStop = enabled
                                                        NiuAutoStopSettings.setEnabled(applicationContext, enabled)
                                                    })
                                                })
                                        }
                                    }
                                    if (niuLaunch) {
                                        val source = niuControl.selected
                                        Group("画面来源") {
                                            Setting(SettingsSymbols.Monitor, Green, "画面来源",
                                                detail = niuSourceFullLabel(source),
                                                enabled = !niuControl.selectingLocked,
                                                subtitle = source.summary + if (niuControl.selectingLocked) " · 投屏运行或等待连接时不可切换" else " · 停止投屏后可切换") {
                                                independentParent = Page.AUTO_START
                                                page = Page.NIU_INDEPENDENT
                                            }
                                        }
                                    }
                                }
                                Page.NIU_INDEPENDENT -> if (service != null) {
                                    NiuIndependentPage(service, state, niuControl)
                                }
                                Page.NIU_BLE_PRESETS -> if (service != null) {
                                    NiuBlePresetPage(service, state, onOpenManagement = {
                                        bleConnection = false
                                        presetPicker = false
                                        bluetoothManager = true
                                    })
                                }
                                Page.NIU_PRESETS -> if (service != null) NiuPresetPage(service, state) { page = niuPresetParent }
                                Page.VEHICLES -> if (service != null) VehiclePairing(service, state)
                                Page.VEHICLE_NAME -> if (service != null) VehicleName(service, state)
                                Page.HANDLEBAR -> if (service != null && (state.model.isInstrument || state.model == InstrumentModel.NIU_BLE)) {
                                    HandlebarOptions(service, state)
                                }
                                Page.BATTERY -> if (service != null) BatteryOverview(service,
                                    toggle = { enabled ->
                                        service.setBatteryReading(enabled)
                                        if (enabled && service.rememberedBattery.value != null) requestBatteryScan(restore = true)
                                    }, device = { page = Page.BATTERY_DEVICE }, support = { page = Page.BATTERY_SUPPORT },
                                    card = { page = Page.BATTERY_CARD }, records = { page = Page.BATTERY_RECORDS },
                                    details = { page = Page.BATTERY_DETAILS })
                                Page.BATTERY_DEVICE -> if (service != null) BatteryConnectionSettings(service) {
                                    if (service.bms.state.value.scanning) service.stopBatteryDiscovery()
                                    else {
                                        service.setBatteryReading(true)
                                        requestBatteryScan()
                                    }
                                }
                                Page.BATTERY_SUPPORT -> if (service != null) BatterySupportSettings(service)
                                Page.BATTERY_CARD -> if (service != null) {
                                    val frame by service.batteryCard.frame.collectAsState()
                                    BatteryCardSettings(frame.config, frame.reading, state.imported?.profile ?: state.model.profile,
                                        onFields = { page = Page.BATTERY_FIELDS }, update = service.batteryCard::update)
                                }
                                Page.BATTERY_FIELDS -> if (service != null) {
                                    val config by service.batteryCard.config.collectAsState()
                                    BatteryFieldSettings(config, service.batteryCard::update)
                                }
                                Page.BATTERY_RECORDS -> if (service != null) {
                                    val remembered by service.rememberedBattery.collectAsState()
                                    Group("骑行记录") {
                                        BatteryRideSettings(service.batteryHistory,
                                            remembered?.id, remembered?.name, state.vehicleLabel)
                                    }
                                }
                                Page.BATTERY_DETAILS -> if (service != null) BatteryDetailSettings(service)
                                Page.SOUND -> if (service != null) SoundSettings(service, state)
                                Page.NIU_QUICK_SETUP -> if (service != null) {
                                    NiuQuickSetupScreen(
                                        service = service,
                                        state = state,
                                        step = quickSetupStep,
                                        session = quickSetupSession,
                                        onStepChange = { quickSetupStep = it },
                                        refreshToken = blePresetRevision,
                                        onOpenAccount = {
                                            niuAccountParent = Page.NIU_QUICK_SETUP
                                            page = Page.NIU_ACCOUNT
                                        },
                                        onOpenBluetoothManager = {
                                            bleConnection = false
                                            presetPicker = false
                                            bluetoothManager = true
                                        },
                                        onOpenBluetoothConnection = {
                                            diagnosticsParent = Page.NIU_QUICK_SETUP
                                            page = Page.DIAGNOSTICS
                                        },
                                        onOpenWifiPreset = {
                                            niuNetworkParent = Page.NIU_QUICK_SETUP
                                            page = Page.NIU_NETWORK
                                        },
                                        onOpenPresets = {
                                            niuPresetParent = Page.NIU_QUICK_SETUP
                                            page = Page.NIU_PRESETS
                                        },
                                        onScanDirect = ::scanNiuQuickDirect,
                                        wifiPermissionDenied = wifiPermissionDenied,
                                        onSelectPhotoModel = { photo ->
                                            selectPhotoModel(
                                                service.getSharedPreferences("niu_photo", MODE_PRIVATE),
                                                photo,
                                            )
                                        },
                                        onBleRevisionBump = { blePresetRevision++ },
                                        onDone = {
                                            quickSetupStep = 1
                                            page = Page.SETTINGS
                                        },
                                    )
                                }
                                Page.NIU_GUIDE -> {
                                    val ble = state.model == InstrumentModel.NIU_BLE
                                    val label = when {
                                        state.needsNiuModelSelection || service == null -> "未选择"
                                        ble -> {
                                            val photoModel = selectedPhotoModel(service.getSharedPreferences("niu_photo", MODE_PRIVATE))
                                            NiuBleCustomPresetStore.activeForModel(service, photoModel)
                                                ?.let(::niuBleCustomPresetDisplayName)
                                                ?: niuPresetSummaryLabel(photoModel.title)
                                        }
                                        else -> state.niuActiveCustomPresetName ?: niuPresetSummaryLabel(niuPresetLabel(state.model))
                                    }
                                    NiuUsageGuide(
                                        model = label, rawModel = !state.needsNiuModelSelection && service != null &&
                                            !ble && state.niuActiveCustomPresetName != null,
                                        ble = ble, firstUse = state.needsNiuModelSelection,
                                        mode = if (ble) null else service?.niuSettings(state.model)?.connectionMode,
                                        dashboardAP = !ble && service?.niuSettings(state.model)?.dashboardCompatibility == true,
                                        editable = service != null && !state.carLifeRunning && !state.outputRunning &&
                                            !state.connected && !state.connecting,
                                        openModels = { niuPresetParent = Page.NIU_GUIDE; page = Page.NIU_PRESETS },
                                        openAccount = { niuAccountParent = Page.NIU_GUIDE; page = Page.NIU_ACCOUNT },
                                        openBle = {
                                            niuBlePresetParent = Page.NIU_GUIDE
                                            bleConnection = false
                                            page = Page.NIU_BLE_PRESETS
                                        },
                                        openWifi = { niuNetworkParent = Page.NIU_GUIDE; page = Page.NIU_NETWORK },
                                    )
                                }
                                Page.NIU_ACCOUNT -> NiuKqiCredentialScreen(
                                    standalone = true,
                                    onVehicleListFailure = { service?.record("小牛账户 · $it") },
                                    canSwitchVehicle = {
                                        !bleConnection && autoProvisionRequest == null && service?.canEditNiuPresets() == true
                                    },
                                    onApplyRecommendation = { service?.applyNiuRecommendation(it) == true },
                                    onBusyChanged = { if (page == Page.NIU_ACCOUNT) accountBusy = it },
                                    onDismiss = ::back,
                                    onLoaded = {},
                                    onVehicleSwitched = {
                                        service?.niuWifiOwner?.stop()
                                        service?.releaseNiuSetupBleLink()
                                    },
                                )
                                Page.SETTINGS -> {
                                    Group("连接与输出") {
                                        Setting(SettingsSymbols.Book, Orange, "使用说明") {
                                            if (state.model.usesNiu || state.model == InstrumentModel.NIU_BLE) {
                                                page = Page.NIU_GUIDE
                                            } else document = UpdateResult("使用说明", state.model.usage)
                                        }
                                        Rule()
                                        Setting(NiuQuickSetupWand, Blue, "一键配置",
                                            subtitle = "四步完成首次配置，自动匹配本车已有配置",
                                            enabled = service != null) {
                                            quickSetupStep = 1
                                            quickSetupSession++
                                            page = Page.NIU_QUICK_SETUP
                                        }
                                        Rule()
                                        NiuAccountSetting { niuAccountParent = Page.SETTINGS; page = Page.NIU_ACCOUNT }
                                        Rule()
                                        val selectedSsid = if (service != null && state.model.usesNiu) {
                                            val mode = service.niuSettings(state.model).connectionMode
                                            remember(service, state.model, mode, state.niuPresetRevision, wifiManager) {
                                                service.niuSelectedNetworkSsid(state.model, mode) ?: "未选择"
                                            }
                                        } else null
                                        Setting(SettingsSymbols.Wifi, Blue, "Wi-Fi 管理", selectedSsid,
                                            rawDetail = selectedSsid != null && selectedSsid != "未选择") {
                                            if (service != null && state.model.usesNiu) wifiManager = true
                                            else open("", android.provider.Settings.ACTION_WIFI_SETTINGS)
                                        }
                                        Rule()
                                        Setting(SettingsSymbols.Antenna, Blue, "蓝牙管理",
                                            selectedPreset?.name ?: "未选择",
                                            enabled = service != null,
                                            rawDetail = selectedPreset != null) { bluetoothManager = true }
                                        Rule()
                                        Setting(SettingsSymbols.Antenna, Blue, "蓝牙预设",
                                            selectedPreset?.name ?: "未选择",
                                            enabled = service != null,
                                            rawDetail = selectedPreset != null) {
                                            niuBlePresetParent = Page.SETTINGS
                                            page = Page.NIU_BLE_PRESETS
                                        }
                                        Rule()
                                        if (service != null) ModelSelector(service, state)
                                        else Setting(SettingsSymbols.ShareTriangle, Indigo, "当前输出", state.imported?.name ?: state.model.title, enabled = false, rawDetail = state.imported != null)
                                        if (service != null && (state.model.usesNiu || state.model == InstrumentModel.NIU_BLE)) {
                                            val photoPrefs = remember(service) { service.getSharedPreferences("niu_photo", MODE_PRIVATE) }
                                            val bleCustom = if (state.model == InstrumentModel.NIU_BLE) {
                                                blePresetRevision
                                                NiuBleCustomPresetStore.activeForModel(service, selectedPhotoModel(photoPrefs))
                                            } else null
                                            val presetName = if (state.needsNiuModelSelection) "未选择" else if (state.model.usesNiu) {
                                                state.niuActiveCustomPresetName ?: niuPresetSummaryLabel(niuPresetLabel(state.model))
                                            } else if (bleCustom != null) {
                                                niuBleCustomPresetDisplayName(bleCustom)
                                            } else {
                                                niuPresetSummaryLabel(selectedPhotoModel(photoPrefs).title)
                                            }
                                            Rule()
                                            Setting(SettingsSymbols.Cube, Blue, "车型预设", presetName,
                                                enabled = !state.carLifeRunning && !state.outputRunning && !state.connected && !state.connecting,
                                                rawDetail = (state.model.usesNiu && state.niuActiveCustomPresetName != null) || bleCustom != null) {
                                                niuPresetParent = Page.SETTINGS
                                                page = Page.NIU_PRESETS
                                            }
                                        }
                                        if (service != null && state.model.supportsVehicleBle) {
                                            val ble by service.vehicleBle.state.collectAsState()
                                            Rule()
                                            Setting(Icons.Outlined.Share, Blue, "车辆配对", ble.saved?.name ?: "未选车辆", rawDetail = ble.saved != null) {
                                                showPairing()
                                            }
                                        }
                                        Rule()
                                        Setting(SettingsSymbols.Sliders, Gray, state.model.settingsTitle) { showOutput(Page.SETTINGS) }
                                        if (service != null) {
                                            var presets by remember { mutableStateOf(false) }
                                            Rule()
                                            val canImport = state.canChangeModel && !independentRunning && independentState?.pending != true
                                            Setting(SettingsSymbols.Cube, Blue, "导入与管理外部车型", enabled = canImport,
                                                subtitle = if (canImport) null else "停播后可导入与管理") { presets = true }
                                            if (presets) VehicleProfileDialog(service) { presets = false }
                                        }
                                    }
                                    Group("CarLife") {
                                        Box {
                                            var hostsExpanded by remember { mutableStateOf(false) }
                                            val hostLabel = if (preferredHost in installedHosts) selectedHost?.title
                                                else selectedHost?.let { "自动 · ${it.title}" } ?: "自动"
                                            Setting(SettingsSymbols.Car, Blue, "本机车联组件", hostLabel,
                                                enabled = !state.carLifeRunning, selector = true) { hostsExpanded = true }
                                            DropdownMenu(hostsExpanded, { hostsExpanded = false }) {
                                                (listOf(null) + installedHosts).forEach { host ->
                                                    DropdownMenuItem(text = { Text(host?.title ?: "自动") }, onClick = {
                                                        preferredHost = host
                                                        hostPreferences.edit().putString("carlife_host", host?.name).apply()
                                                        hostsExpanded = false
                                                    })
                                                }
                                            }
                                        }
                                        Rule()
                                        if (!state.model.usesNiu) {
                                            if (service != null && state.model.isInstrument) {
                                                Setting(SettingsSymbols.Monitor, Gray, "显示区域", enabled = !state.outputRunning) { editingArea = true }
                                                Rule()
                                            }
                                            var expanded by remember { mutableStateOf(false) }
                                            Box {
                                                Setting(SettingsSymbols.Monitor, Green, "画面", "${state.fps} FPS",
                                                    enabled = idle, selector = true) { expanded = true }
                                                DropdownMenu(expanded, { expanded = false }) {
                                                    carLifeFrameRates.forEach { fps ->
                                                        DropdownMenuItem(text = { Text("$fps FPS") }, onClick = {
                                                            service?.selectFps(fps)
                                                            expanded = false
                                                        })
                                                    }
                                                }
                                            }
                                        } else {
                                            Setting(SettingsSymbols.Monitor, Green, "画面", "仪表固定尺寸",
                                                enabled = idle) { showOutput(Page.SETTINGS) }
                                        }
                                        Text(if (state.model.usesNiu)
                                            "本机 CarLife 请求的源帧率。小牛可在「Wi-Fi 输出设置」中按机型选择自动/30/60，发送帧率独立设置。"
                                        else "本机 CarLife 请求的帧率。九号 5 寸投屏最高 30 FPS，其他仪表使用各自的预设。",
                                            modifier = Modifier.padding(horizontal = 16.dp, vertical = 10.dp),
                                            style = MaterialTheme.typography.bodySmall,
                                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                                        Rule()
                                        val niuLaunch = state.model.isNiuProjection
                                        val autoStartSupported = service != null && (niuLaunch || state.model.canProbe)
                                        val autoStartEnabled = autoStartSupported && if (niuLaunch) {
                                            hostPreferences.getBoolean(NIU_AUTO_START, false)
                                        } else {
                                            service?.automatic(state.model) == true
                                        }
                                        val autoStartLabel = if (niuLaunch) "自动启停" else "自动启动"
                                        val autoStopEnabled = niuLaunch && NiuAutoStopSettings.enabled(applicationContext)
                                        Setting(Icons.Outlined.PlayArrow, Green, autoStartLabel,
                                            detail = when {
                                                !autoStartSupported -> "不支持"
                                                niuLaunch -> niuAutoStopSummary(autoStartEnabled, autoStopEnabled)
                                                autoStartEnabled -> "已开启"
                                                else -> "已关闭"
                                            }) { page = Page.AUTO_START }
                                        Rule()
                                        Setting(SettingsSymbols.Speaker, Orange, "声音",
                                            if (state.model == InstrumentModel.BROWSER && state.browserSound) "Wi-Fi 伴音" else "手机输出") { page = Page.SOUND }
                                        Rule()
                                        Setting(SettingsSymbols.Gamepad, Indigo, "车辆名称与按钮") { page = Page.VEHICLE_NAME }
                                        if (state.model.isInstrument || state.model == InstrumentModel.NIU_BLE) {
                                            Rule()
                                            Setting(SettingsSymbols.Clockwise, IconPurple, "车把按键") { page = Page.HANDLEBAR }
                                        }
                                    }
                                    if (Build.VERSION.SDK_INT >= 29) {
                                        Group("导航") {
                                            Setting(Icons.AutoMirrored.Outlined.ArrowForward, Blue, "高德完整地图", trailing = {
                                                Switch(fullAmapEnabled, onCheckedChange = { enabled ->
                                                    fullAmapEnabled = enabled
                                                    if (!enabled) projection?.setFullAmapPending(false)
                                                    navigationPreferences.edit().putBoolean("full_amap", enabled).apply()
                                                })
                                            })
                                            if ((fullAmapEnabled || state.model == InstrumentModel.CFMOTO_800MTX) &&
                                                state.model != InstrumentModel.BROWSER) {
                                                Rule()
                                                var resolutionExpanded by remember { mutableStateOf(false) }
                                                Box {
                                                    val currentCanvas = service?.resolvedCanvasFor(state.resolutionMode, state.model)
                                                        ?: (state.resolvedCanvasWidth to state.resolvedCanvasHeight)
                                                    val resValue = when (state.resolutionMode) {
                                                        CarLifeResolutionMode.PHONE_PROPORTIONAL,
                                                        CarLifeResolutionMode.INSTRUMENT_SMOOTH,
                                                        CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL ->
                                                            "${state.resolutionMode.title}（${currentCanvas.first}×${currentCanvas.second}）"
                                                        else -> state.resolutionMode.title
                                                    }
                                                    Setting(SettingsSymbols.Monitor, IconTeal, "画布分辨率", resValue,
                                                        enabled = idle, selector = true) { resolutionExpanded = true }
                                                    DropdownMenu(resolutionExpanded, { resolutionExpanded = false }) {
                                                        CarLifeResolutionMode.entries.forEach { mode ->
                                                            val size = service?.resolvedCanvasFor(mode, state.model)
                                                            val label = when (mode) {
                                                                CarLifeResolutionMode.PHONE_PROPORTIONAL,
                                                                CarLifeResolutionMode.INSTRUMENT_SMOOTH,
                                                                CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL ->
                                                                    if (size != null) "${mode.title} · ${size.first}×${size.second}（${mode.note}）"
                                                                    else "${mode.title}（${mode.note}）"
                                                                else -> "${mode.title}（${mode.note}）"
                                                            }
                                                            DropdownMenuItem(text = { Text(label) }, onClick = {
                                                                service?.selectResolutionMode(mode)
                                                                resolutionExpanded = false
                                                            })
                                                        }
                                                    }
                                                }
                                            }
                                            Rule()
                                            Setting(Icons.Outlined.CheckCircle, if (unrestricted) Green else Orange, "锁屏继续投屏",
                                                if (unrestricted) "已允许" else "去设置", external = !unrestricted) { requestIgnoreBatteryOptimization() }
                                        }
                                    }
                                    Group("后台与保活") {
                                        Column(
                                            Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                                            verticalArrangement = Arrangement.spacedBy(6.dp),
                                        ) {
                                            Row(verticalAlignment = Alignment.CenterVertically) {
                                                Column(Modifier.weight(1f)) {
                                                    Text("后台定位保活")
                                                    Text(
                                                        if (state.backgroundLocationKeepAlive && !NiuRideTracker.hasPermission(this@MainActivity))
                                                            "定位尚未授权，保活暂未生效。可在系统设置中允许大致位置。"
                                                        else
                                                            "所有车型默认开启。仅在投屏期间使用低精度定位，不保存、不上传坐标。停止投屏、关闭开关或失去权限时停止监听。",
                                                        style = MaterialTheme.typography.bodySmall,
                                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                                    )
                                                }
                                                Switch(
                                                    checked = state.backgroundLocationKeepAlive,
                                                    enabled = service != null,
                                                    onCheckedChange = { enabled ->
                                                        if (enabled) {
                                                            if (NiuRideTracker.hasPermission(this@MainActivity)) {
                                                                service?.setBackgroundLocationKeepAlive(true)
                                                                backgroundLocationNotice = NIU_BACKGROUND_KEEPALIVE_ACTIVE_NOTICE
                                                            } else {
                                                                showBackgroundKeepAliveRationale = true
                                                            }
                                                        } else {
                                                            service?.setBackgroundLocationKeepAlive(false)
                                                            backgroundLocationNotice = NIU_BACKGROUND_KEEPALIVE_STOPPED_NOTICE
                                                        }
                                                    },
                                                )
                                            }
                                            backgroundLocationNotice?.let {
                                                Text(
                                                    it,
                                                    style = MaterialTheme.typography.bodySmall,
                                                    color = MaterialTheme.colorScheme.primary,
                                                )
                                            }
                                        }
                                    }
                                    Group("电池") {
                                        Setting(Icons.Outlined.CheckCircle, Green, "电池与 BMS") { page = Page.BATTERY }
                                    }
                                    Group("帮助") {
                                        Setting(Icons.AutoMirrored.Outlined.List, Orange, "使用说明") {
                                            result = UpdateResult("使用说明", state.model.usage)
                                        }
                                        Rule()
                                        Setting(Icons.Outlined.Settings, Blue, "Wi-Fi 与网络") {
                                            open("", android.provider.Settings.ACTION_WIFI_SETTINGS)
                                        }
                                    }
                                    Group("支持") {
                                        Setting(Icons.Outlined.FavoriteBorder, Red, "关注作者", "抖音", external = true) { open("https://v.douyin.com/4rIBSVAOK9o/") }
                                        Rule()
                                        Setting(ImageVector.vectorResource(R.drawable.ic_support_coffee), Orange, "请我喝杯咖啡") {
                                            supportRoot = Page.COFFEE
                                            supportParent = Page.SETTINGS
                                            page = Page.COFFEE
                                        }
                                        Rule()
                                        Setting(SettingsSymbols.Stethoscope, IconTeal, "诊断与实验") {
                                            feedbackShortcut = null
                                            diagnosticsParent = Page.SETTINGS
                                            page = Page.DIAGNOSTICS
                                        }
                                        Rule()
                                        Setting(Icons.AutoMirrored.Outlined.Send, Blue, "反馈和建议", onClick = ::showFeedback)
                                        Rule()
                                        Setting(Icons.Outlined.Info, Blue, "关于", BuildConfig.VERSION_NAME) { page = Page.ABOUT }
                                    }
                                }
                                Page.ABOUT -> {
                                    Group {
                                        Column(Modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 28.dp),
                                            horizontalAlignment = Alignment.CenterHorizontally,
                                            verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                            Image(painterResource(R.drawable.carwithin_ios_icon), null,
                                                Modifier.size(76.dp).clip(RoundedCornerShape(16.dp)))
                                            Text("CarWithin", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Medium)
                                            Text(NiuLoc.tr("版本 ${BuildConfig.VERSION_NAME}（${BuildConfig.VERSION_CODE}）") +
                                                BuildConfig.GIT_COMMIT.takeIf { it.matches(Regex("[0-9a-fA-F]{7}")) }
                                                    ?.let { " · $it" }.orEmpty(),
                                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                                            Text("在 Android 手机上运行本机 CarLife，并把画面投送到兼容仪表。",
                                                modifier = Modifier.padding(top = 4.dp), textAlign = TextAlign.Center,
                                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                                style = MaterialTheme.typography.bodyMedium)
                                        }
                                    }
                                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                        Group {
                                            Setting(Icons.Outlined.Share, Indigo, "GitHub 项目", external = true) { open(AndroidUpdates.REPO) }
                                            Rule()
                                            Setting(Icons.AutoMirrored.Outlined.Send, Blue, "反馈和建议", "GitHub Issues", onClick = ::showFeedback)
                                            Rule()
                                            Setting(Icons.Outlined.Email, Blue, "联系作者", SUPPORT_EMAIL) { contactAuthor = true }
                                            Rule()
                                            Setting(Icons.Outlined.FavoriteBorder, Red, "关注作者", "抖音", external = true) { open("https://v.douyin.com/4rIBSVAOK9o/") }
                                            Rule()
                                            Setting(ImageVector.vectorResource(R.drawable.ic_support_coffee), Orange, "请我喝杯咖啡") {
                                                supportRoot = Page.COFFEE
                                                supportParent = Page.ABOUT
                                                page = Page.COFFEE
                                            }
                                            Rule()
                                            Setting(Icons.Outlined.FavoriteBorder, Orange, "赞赏与支持") {
                                                supportRoot = Page.THANKS
                                                supportParent = Page.ABOUT
                                                page = Page.THANKS
                                            }
                                            Rule()
                                            Setting(Icons.Outlined.Refresh, Blue, "检查更新", if (checking) "正在检查" else null,
                                                enabled = !checking, chevron = false) { check(true) }
                                            Rule()
                                            Setting(Icons.Outlined.DateRange, Purple, "版本记录", chevron = false) { page = Page.HISTORY }
                                        }
                                        Text("小牛版作者 LuoJuly", Modifier.padding(horizontal = 18.dp),
                                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                        Text("上游项目 Copyright © 2026 xmz28", Modifier.padding(horizontal = 18.dp),
                                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                        TextButton(onClick = {
                                            val text = listOf("CarNine-NOTICE.txt", "KCP-LICENSE.txt").joinToString("\n\n") { file ->
                                                assets.open("licenses/$file").bufferedReader().use { it.readText() }
                                            }
                                            document = UpdateResult("第三方许可", text)
                                        }) { Text("第三方许可") }
                                    }
                                }
                                Page.HISTORY -> History { release ->
                                    releaseError = null
                                    releaseDetails = AndroidReleaseDetails(release)
                                }
                                Page.FEEDBACK -> FeedbackGuide(
                                    openDiagnostics = { feedbackShortcut = Page.DIAGNOSTICS; page = Page.DIAGNOSTICS },
                                    openLogs = { feedbackShortcut = Page.LOGS; page = Page.LOGS },
                                    openBluetooth = { page = Page.HCI_GUIDE },
                                    openWifi = { page = Page.WIFI_GUIDE },
                                    openIssues = { open("${AndroidUpdates.REPO}/issues") },
                                    newIssue = { open("${AndroidUpdates.REPO}/issues/new") },
                                    contactAuthor = { contactAuthor = true },
                                )
                                Page.HCI_GUIDE -> BluetoothCaptureGuide()
                                Page.WIFI_GUIDE -> WifiCaptureGuide {
                                    open("https://github.com/emanuele-f/PCAPdroid/releases/latest")
                                }
                                Page.DIAGNOSTICS -> {
                                    service?.let { current ->
                                        val options = remember(current, state.model) {
                                            if (state.model == InstrumentModel.NIU_BLE) {
                                                val prefs = current.getSharedPreferences("niu_photo", MODE_PRIVATE)
                                                loadPhotoOptions(prefs, selectedPhotoModel(prefs))
                                            } else null
                                        }
                                        NiuBleSection(
                                            diagnostics = current.niuBleLog,
                                            onLog = current::record,
                                            currentPreviewFrame = current::currentPreviewFrame,
                                            photoOptions = options,
                                            requestFrames = current::requestNiuFrames,
                                            showConnection = true,
                                            diagnosticsLayout = true,
                                            diagnosticsExtraExperimental = {
                                                Setting(SettingsSymbols.Car, Blue,
                                                    "仅连接 CarLife", enabled = !state.carLifeRunning) {
                                                    startLocalCarLife(current, withInstrument = false)
                                                }
                                            },
                                        )
                                    }
                                    Group("诊断信息") {
                                        var debug by remember { mutableStateOf(NiuDiagnosticArchive.debug) }
                                        Setting(SettingsSymbols.Stethoscope, Orange, "调试模式", trailing = {
                                            Switch(checked = debug, onCheckedChange = { enabled ->
                                                debug = enabled
                                                NiuDiagnosticArchive.debug = enabled
                                                getSharedPreferences("niu_diagnostic_export", Context.MODE_PRIVATE)
                                                    .edit().putBoolean("debug", enabled).apply()
                                            })
                                        })
                                        Rule()
                                        Setting(SettingsSymbols.Document, Gray, "日志",
                                            "${state.logs.size} 条") { page = Page.LOGS }
                                        Rule()
                                        Setting(SettingsSymbols.Phone, Blue, "设备信息",
                                            "${Build.MODEL} · Android ${Build.VERSION.RELEASE}")
                                        Rule()
                                        Setting(Icons.Outlined.Info, Gray, "应用版本", BuildConfig.VERSION_NAME)
                                    }
                                }
                                Page.LOGS -> {
                                    Group("连接日志") {
                                        if (state.logs.isEmpty()) {
                                            Text("暂无日志", Modifier.padding(16.dp))
                                        } else {
                                            androidx.compose.foundation.lazy.LazyColumn(
                                                Modifier.fillMaxWidth().heightIn(max = 240.dp),
                                                contentPadding = androidx.compose.foundation.layout.PaddingValues(16.dp),
                                                verticalArrangement = Arrangement.spacedBy(8.dp),
                                            ) {
                                                items(state.logs.size) { index ->
                                                    RawText(state.logs[index], style = MaterialTheme.typography.bodySmall)
                                                }
                                            }
                                        }
                                    }
                                    if (state.model.usesNiu || state.model == InstrumentModel.NIU_BLE) {
                                        Group {
                                            NiuDiagnosticLogActions(
                                                logs = state.logs,
                                                clearRecent = { service?.clearRecentLogs() },
                                                appVersion = BuildConfig.VERSION_NAME,
                                                bluetooth = NiuBleDiagnosticLog.shared(),
                                                settingsSummary = service?.let { current ->
                                                    if (state.model.usesNiu) niuDiagnosticSettingsSummary(
                                                        current.niuSettings(state.model),
                                                        current.effectiveProfile(state.model),
                                                    ) else null
                                                },
                                            )
                                        }
                                        val summary = NiuBleDiagnosticLog.shared().summary()
                                        Group("蓝牙摘要") {
                                            RawText(summary, Modifier.padding(16.dp),
                                                style = MaterialTheme.typography.bodySmall,
                                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                                        }
                                    } else Group("连接日志") {
                                        LogActions(service, state.logs)
                                        if (state.logs.isEmpty()) Text("暂无日志", Modifier.padding(16.dp))
                                        else state.logs.forEach { RawText(it, Modifier.padding(horizontal = 16.dp, vertical = 7.dp),
                                            style = MaterialTheme.typography.bodySmall) }
                                    }
                                }
                                Page.COFFEE, Page.THANKS -> Unit
                                Page.SUPPORT_INFO -> SupportInfo()
                                Page.FULLSCREEN -> Unit
                            }
                        }
                    }
                }
            }
        }
        document?.let { detail ->
            NiuSettingsScreen(
                onDismissRequest = { document = null },
                title = { Text(detail.title) },
                text = { Text(detail.message, Modifier.verticalScroll(rememberScrollState())) },
            )
        }
        result?.let { detail ->
            AlertDialog(
                onDismissRequest = { result = null },
                title = { Text(detail.title) },
                text = {
                    Column(Modifier.heightIn(max = 340.dp).verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(detail.message)
                    }
                },
                confirmButton = {
                    TextButton(onClick = { result = null }) { Text("完成") }
                },
            )
        }
        releaseDetails?.takeIf { downloadingUpdate == null }?.let { detail ->
            AndroidReleaseDetailsScreen(
                detail = detail,
                busy = loadingRelease == detail.release,
                error = releaseError,
                close = { releaseDetails = null },
                open = { if (!detail.preview) open(it) },
                download = {
                    fun begin(update: AndroidUpdates.Update) {
                        val install = detail.update != null && update.build > BuildConfig.VERSION_CODE &&
                            update.minSdk <= Build.VERSION.SDK_INT
                        downloadingUpdate = update to install
                    }
                    val known = detail.update
                    if (known != null && !detail.preview) begin(known)
                    else if (!detail.preview && loadingRelease == null) {
                        loadingRelease = detail.release
                        releaseError = null
                        lifecycleScope.launch {
                            try {
                                val update = AndroidUpdates.details(detail.release)
                                if (releaseDetails === detail) begin(update)
                            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                                throw cancelled
                            } catch (failure: Exception) {
                                if (releaseDetails === detail) releaseError = failure.message ?: "无法验证发布信息"
                            } finally {
                                loadingRelease = null
                            }
                        }
                    }
                },
                snooze = {
                    if (!detail.preview) AndroidUpdates.snooze(this@MainActivity)
                    releaseDetails = null
                },
                ignore = {
                    if (!detail.preview) detail.update?.let { AndroidUpdates.ignore(this@MainActivity, it.build) }
                    releaseDetails = null
                },
            )
        }
        downloadingUpdate?.let { (update, install) ->
            UpdateInstallDialog(update, install, resumed) {
                downloadingUpdate = null
            }
        }
        if (editingArea && service != null) {
            OutputDisplayAreaDialog(
                state.model,
                service.displayArea(state.model),
                imported = state.imported,
                dismiss = { editingArea = false },
                apply = {
                    service.saveDisplayArea(state.model, it)
                    editingArea = false
                },
                profile = service.effectiveProfile(state.model) ?: requireNotNull(state.model.profile),
                summary = if (state.model.usesNiu)
                    service.niuSettings(state.model).let { niuUiDetailSummary(it, state.model, it.resolvedSourceFps()) } else null,
            )
        }
        if (showBackgroundKeepAliveRationale) {
            fun declineKeepAlive() {
                showBackgroundKeepAliveRationale = false
                service?.setBackgroundLocationKeepAlive(false)
            }
            AlertDialog(
                onDismissRequest = { declineKeepAlive() },
                title = { Text(NIU_BACKGROUND_KEEPALIVE_RATIONALE_TITLE) },
                text = { Text(NIU_BACKGROUND_KEEPALIVE_RATIONALE) },
                confirmButton = {
                    TextButton(onClick = {
                        showBackgroundKeepAliveRationale = false
                        backgroundLocationPermissions.launch(arrayOf(
                            Manifest.permission.ACCESS_FINE_LOCATION,
                            Manifest.permission.ACCESS_COARSE_LOCATION,
                        ))
                    }) { Text("继续授权") }
                },
                dismissButton = {
                    TextButton(onClick = { declineKeepAlive() }) { Text("暂不开启") }
                },
            )
        }
        if (contactAuthor) {
            AlertDialog(
                onDismissRequest = { contactAuthor = false },
                title = { Text("联系作者") },
                text = { Text(SUPPORT_EMAIL) },
                confirmButton = {
                    TextButton(onClick = {
                        contactAuthor = false
                        if (!sendSupportEmail(this@MainActivity)) {
                            copySupportEmail(this@MainActivity)
                            result = UpdateResult("未找到邮件应用", "已复制邮箱 $SUPPORT_EMAIL，可在邮件应用中手动发送。")
                        }
                    }) { Text("发送邮件") }
                },
                dismissButton = {
                    Row {
                        TextButton(onClick = {
                            contactAuthor = false
                            copySupportEmail(this@MainActivity)
                            result = UpdateResult("已复制邮箱", SUPPORT_EMAIL)
                        }) { Text("复制邮箱") }
                        TextButton(onClick = { contactAuthor = false }) { Text("取消") }
                    }
                },
            )
        }
    }

    private data class UpdateResult(
        val title: String,
        val message: String,
    )

    @Composable
    private fun History(show: (AndroidUpdates.Release) -> Unit) {
        var items by remember { mutableStateOf<List<AndroidUpdates.Release>?>(null) }
        var failed by remember { mutableStateOf(false) }
        var attempt by remember { mutableStateOf(0) }
        LaunchedEffect(attempt) {
            failed = false
            try {
                items = AndroidUpdates.history()
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                failed = true
            }
        }
        Group {
            when {
                failed -> Setting(Icons.Outlined.Refresh, Blue, "加载失败 · 重试") { attempt++ }
                items == null -> Text("正在读取 Android 发布…", Modifier.padding(16.dp))
                items.orEmpty().isEmpty() -> Text("暂无 Android 发布记录", Modifier.padding(16.dp))
                else -> items.orEmpty().forEachIndexed { index, release ->
                    if (index > 0) Rule()
                    Setting(Icons.Outlined.DateRange, Blue, release.name,
                        androidReleaseDate(release.published).takeIf(String::isNotBlank), rawLabel = true) { show(release) }
                }
            }
            Rule()
            Setting(Icons.Outlined.Share, Indigo, "在 GitHub 查看", external = true) { open(AndroidUpdates.REPO + "/releases") }
        }
    }

    @Composable
    private fun SoundSettings(service: ProjectionService, state: ProjectionState) {
        val browserOutput = state.model == InstrumentModel.BROWSER
        val wifi = browserOutput && state.browserSound
        Group {
            Setting(Icons.Outlined.PlayArrow, Orange, "由手机输出",
                subtitle = "使用系统当前的声音设备，可通过车机蓝牙播放。",
                enabled = !state.carLifeRunning, chevron = false,
                trailing = { OutputSelectionMark(!wifi) }) { service.selectSound(false) }
            if (browserOutput) {
                Rule()
                Setting(Icons.Outlined.Share, Orange, "随画面传输（Wi-Fi）",
                    subtitle = "媒体声音由浏览器播放，请在接收页点「开启声音」。",
                    enabled = !state.carLifeRunning, chevron = false,
                    trailing = { OutputSelectionMark(wifi) }) { service.selectSound(true) }
            }
        }
        if (browserOutput) Text(
            if (state.carLifeRunning) "停止 CarLife 后可切换声音输出。"
            else "更改在下次启动 CarLife 时生效。导航提示继续由手机输出。",
            modifier = Modifier.padding(horizontal = 12.dp),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            style = MaterialTheme.typography.bodySmall,
        )
    }

    private fun openFloatingWindow(state: ProjectionState) {
        val ratio = (state.width.toFloat() / state.height.coerceAtLeast(1)).coerceIn(0.5f, 2.3f)
        enterPictureInPictureMode(PictureInPictureParams.Builder()
            .setAspectRatio(Rational((ratio * 1000).toInt(), 1000)).build())
    }

    @Composable
    private fun Home(
        service: ProjectionService, state: ProjectionState, showOutput: () -> Unit, showPairing: () -> Unit, fullScreen: () -> Unit, showLiveSurface: Boolean,
        openPresets: () -> Unit, openModels: () -> Unit, openNiuNetwork: () -> Unit, preset: NiuBlePreset?,
        bleConnection: Boolean, closeBle: () -> Unit, homePanel: @Composable () -> Unit,
        niuControl: NiuIndependentControl, onOpenNiuIndependent: () -> Unit,
    ) {
        val colors = MaterialTheme.colorScheme
        val independent by service.niuIndependentState.collectAsState()
        val tempHotspot by service.niuTempHotspotState.collectAsState()
        val independentActive = independent.running || independent.pending
        val independentEligible = niuIndependentModelEligible(state.model) || state.model == InstrumentModel.NIU_BLE
        val selectedSource = niuControl.selected
        val homeNiu = if (state.model.usesNiu) service.niuSettings(state.model) else null
        val homeJoinId = homeNiu?.let { niuJoinKey(state.model, it.connectionMode) }
        val homeBoundName = if (homeJoinId != null &&
            (homeNiu?.connectionMode == NiuConnectionMode.DASHBOARD_WIFI ||
                homeNiu?.connectionMode == NiuConnectionMode.CONFIGURED_NETWORK)) {
            runCatching { service.niuJoinStore.read(homeJoinId)?.name }.getOrNull()
        } else null
        val homePhoneName = if (homeNiu?.connectionMode == NiuConnectionMode.PHONE_HOTSPOT) {
            if (tempHotspot is NiuTempHotspotStatus.Ready) service.niuPhoneHotspotDisplayProfile(state.model)?.name
            else if (service.usesNiuAppHotspot(state.model)) null else service.niuPhoneHotspotProfile(state.model)?.name
        } else null
        val homeShortcutName = if (homeNiu?.connectionMode == NiuConnectionMode.PHONE_HOTSPOT) homePhoneName else homeBoundName
        val presetShortcutLocked = state.carLifeRunning || state.outputRunning || state.connecting || independentActive
        val idleNiuStatus = homeNiu?.takeIf {
            !state.needsNiuModelSelection && !state.connecting &&
                !state.carLifeRunning && !state.outputRunning && !independentActive && !state.testPattern
        }?.let { niu ->
            val label = state.niuActiveCustomPresetName ?: niuPresetLabel(state.model)
            "等待启动 CarLife · $label · ${niu.width}×${niu.height}"
        }
        Group {
            Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    Image(painterResource(R.drawable.carwithin_ios_icon), null,
                        Modifier.size(48.dp).clip(RoundedCornerShape(11.dp)))
                    Column(Modifier.weight(1f)) {
                        Text("本机 CarLife", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
                        Text("版本 ${BuildConfig.VERSION_NAME}", style = MaterialTheme.typography.bodySmall,
                            color = colors.onSurfaceVariant)
                    }
                }
                Text(when {
                    !state.model.isInstrument -> "可先启动本机预览。接收设备连接本机热点或同一 Wi-Fi 后，打开下方地址。"
                    state.model.p2pOnly -> "本机可独立预览。投到仪表需连接 P2P，无需加入普通 Wi-Fi。"
                    else -> NiuLoc.tr("可先启动并在手机预览。仪表投屏还需连接车辆，当前方式为 ") + state.model.connectionMethod + "。"
                },
                    color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
                Surface(color = colors.primaryContainer, contentColor = colors.onPrimaryContainer,
                    shape = RoundedCornerShape(12.dp), modifier = Modifier.fillMaxWidth()) {
                    Row(Modifier.padding(horizontal = 14.dp, vertical = 10.dp),
                        horizontalArrangement = Arrangement.spacedBy(9.dp), verticalAlignment = Alignment.CenterVertically) {
                        Box(Modifier.size(8.dp).background(colors.primary, CircleShape))
                        Text(
                            when {
                                state.carLifeRunning && state.pictureReady && state.model.usesNiu &&
                                    state.model != InstrumentModel.NIU_BLE -> {
                                    val stage = when {
                                        state.outputRunning && state.niuLinkStage.isNotBlank() -> state.niuLinkStage
                                        state.connecting -> "仪表连接中"
                                        else -> "仪表未投屏"
                                    }
                                    "本机 CarLife 已显示 · $stage"
                                }
                                state.carLifeRunning -> state.source
                                independentActive -> independent.status
                                independentEligible && selectedSource != NiuWifiSourceMode.CARLIFE ->
                                    NiuLoc.tr("独立来源已选择 · ") + selectedSource.title
                                selectedHost != null -> selectedHost?.title.orEmpty()
                                LocalCarLifeHost.HONOR in installedHosts -> "请在设置中选择荣耀车联（实验）"
                                honorAdapterNeedsHost -> "荣耀内置转换盒不支持同机连接"
                                else -> "需要兼容车联组件"
                            },
                            style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold,
                        )
                    }
                }
                if (!state.carLifeRunning && selectedHost == null && honorAdapterNeedsHost &&
                    (!independentEligible || selectedSource == NiuWifiSourceMode.CARLIFE)) {
                    Text(
                        if (LocalCarLifeHost.HONOR in installedHosts) "可手动选择荣耀车联，也可安装独立百度 CarLife+。"
                        else "请在荣耀应用市场安装独立百度 CarLife+（包名 com.baidu.carlife），再返回重试。",
                        color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall,
                    )
                }
                    ModelSelector(service, state)
                if (homeNiu != null) {
                    TextButton(
                        onClick = { if (!presetShortcutLocked) openNiuNetwork() },
                        enabled = !presetShortcutLocked,
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        RawText(
                            NiuLoc.tr("Wi-Fi 预设：") + niuUiWifiPresetLabel(homeNiu, homeShortcutName),
                            modifier = Modifier.weight(1f),
                            textAlign = TextAlign.Start,
                        )
                        Text("›")
                    }
                }
                TextButton(
                    onClick = { if (!presetShortcutLocked) openPresets() },
                    enabled = !presetShortcutLocked,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    val auto = state.model == InstrumentModel.NIU_BLE && preset != null
                    RawText(NiuLoc.tr("蓝牙预设：") + (preset?.name ?: NiuLoc.tr("未选择")) + (if (auto) NiuLoc.tr(" · 自动连接") else ""),
                        modifier = Modifier.weight(1f), textAlign = TextAlign.Start)
                    Text("›")
                }
                Button(
                    onClick = {
                        when {
                            independentActive -> { closeBle(); niuControl.stopOrCancel() }
                            state.carLifeRunning -> { closeBle(); service.stopCarLife() }
                            state.needsNiuModelSelection -> openModels()
                            independentEligible && selectedSource != NiuWifiSourceMode.CARLIFE -> {
                                closeBle()
                                niuControl.requestStartSelected()
                            }
                            else -> startLocalCarLife(service)
                        }
                    },
                    enabled = independentActive || state.carLifeRunning || !niuControl.busyOther,
                    modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp),
                    shape = RoundedCornerShape(15.dp),
                ) {
                    Icon(if (independentActive || state.carLifeRunning) ImageVector.vectorResource(R.drawable.ic_stop_screen)
                        else Icons.Outlined.PlayArrow, null)
                    Spacer(Modifier.width(8.dp))
                    Text(
                        when {
                            independent.pending -> "取消等待"
                            independent.running -> "停止独立投屏"
                            state.carLifeRunning -> "停止 CarLife"
                            state.needsNiuModelSelection -> "选择车型预设"
                            independentEligible && selectedSource != NiuWifiSourceMode.CARLIFE ->
                                niuSourceStartButtonTitle(selectedSource)
                            else -> "启动本机 CarLife"
                        },
                        textAlign = TextAlign.Center,
                    )
                }
                if (fullAmapEnabled && state.carLifeRunning) {
                    // The car host may bring its own desktop back; this returns to the phone map without ending guidance.
                    FilledTonalButton(
                        onClick = { lifecycleScope.launch { openFullAmap(service, state.width, state.height, resumeExisting = true) } },
                        enabled = state.pictureReady,
                        modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                        shape = RoundedCornerShape(15.dp),
                    ) { Text("在车机画面打开高德完整地图") }
                    if (selectedHost == LocalCarLifeHost.XIAOMI) {
                        Text("若导航无语音或没有退出键，请在 CarWith 中将其他地图排在高德前面。无法打开时，先在手机上启动一次高德再试。",
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    if (!unrestricted) {
                        TextButton(onClick = ::requestIgnoreBatteryOptimization, modifier = Modifier.fillMaxWidth()) {
                            Text("锁屏会断流 · 把省电策略设为「无限制」", color = Orange)
                        }
                    }
                }
            }
        }
        if (state.model == InstrumentModel.NIU_BLE) {
            val options = remember(service, showLiveSurface, photoSelection) { currentPhotoOptions(service) }
            val bleStats by NiuBleTransferStatsStore.snapshot.collectAsState()
            LaunchedEffect(Unit) {
                while (true) {
                    NiuBleTransferStatsStore.tick(android.os.SystemClock.elapsedRealtime())
                    kotlinx.coroutines.delay(1_000L)
                }
            }
            Group {
                Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        Icon(painterResource(R.drawable.niu_nxt_hyper), null, Modifier.size(30.dp, 20.dp))
                        Text("小牛蓝牙投屏", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                    }
                    val bleCustomTitle = remember(service, blePresetRevision, options.model) {
                        NiuBleCustomPresetStore.activeForModel(service, options.model)
                            ?.let(::niuBleCustomPresetDisplayName)
                    }
                    if (bleCustomTitle != null) {
                        RawText(bleCustomTitle, style = MaterialTheme.typography.bodyMedium)
                    } else {
                        Text(options.model.title, style = MaterialTheme.typography.bodyMedium)
                    }
                    Text("${options[NiuPhotoField.WIDTH]}×${options[NiuPhotoField.HEIGHT]} · JPEG ≤ ${options[NiuPhotoField.LIMIT]} 字节 · 最短间隔 ${options[NiuPhotoField.INTERVAL]} ms",
                        color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
                    Text(formatNiuBleTransferStats(bleStats),
                        minLines = 2, maxLines = 2, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis,
                        color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
                    Text(when {
                        independentActive -> independent.status
                        selectedSource == NiuWifiSourceMode.NAVIGATION && !state.carLifeRunning -> "等待启动独立地图"
                        selectedSource == NiuWifiSourceMode.DASHBOARD && !state.carLifeRunning -> "等待启动骑行仪表"
                        selectedSource == NiuWifiSourceMode.SCREEN && !state.carLifeRunning -> "等待共享手机屏幕"
                        !state.carLifeRunning -> "等待启动 CarLife"
                        !state.pictureReady -> "等待 CarLife 首帧"
                        else -> "CarLife 画面已就绪 · ${state.width}×${state.height}"
                    },
                        color = colors.primary, style = MaterialTheme.typography.bodyMedium)
                    Text(if (selectedSource == NiuWifiSourceMode.SCREEN && !state.carLifeRunning)
                        "连接仪表后，请在首页点「共享手机屏幕并连续发送」"
                    else if (selectedSource == NiuWifiSourceMode.DASHBOARD && !state.carLifeRunning)
                        "停车后选择蓝牙预设，启动仪表并允许定位。完成车辆授权后自动发送骑行仪表画面。"
                    else if (selectedSource == NiuWifiSourceMode.NAVIGATION && !state.carLifeRunning)
                        "停车后选择蓝牙预设。启动地图并完成授权后，仪表会持续收到地图画面。"
                    else "停车后选择蓝牙预设或手动连接。授权成功且 CarLife 画面就绪后自动连续发送，切页或切后台会继续投屏，可在首页停止。修改参数后请重新开始发送，修改图片尺寸后需重新启动 CarLife 生效。",
                        color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
                    FilledTonalButton(onClick = showOutput, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                        colors = ButtonDefaults.filledTonalButtonColors(
                            containerColor = colors.primaryContainer, contentColor = colors.primary,
                        )) {
                        Text("连接设置")
                    }
                    if (bleConnection) {
                        homePanel()
                    } else {
                        OutlinedButton(onClick = {}, enabled = false, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                            Text("刷新画面")
                        }
                        Text("蓝牙输出预览 · 等待仪表确认首图", style = MaterialTheme.typography.bodySmall)
                    }
                }
            }
        }
        if (state.model == InstrumentModel.BROWSER) {
            val address = state.browserUrl ?: remember(state.browserUrl, state.carLifeRunning, resumed) {
                service.browserAddress()?.let { "http://${it.hostAddress}:9888/" }
            }
            Group {
                Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        Icon(ImageVector.vectorResource(R.drawable.ic_lan_browser), null, tint = Green)
                        Text("局域网浏览器访问", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                    }
                    Text("兼容模式（HTTP）", style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                    if (address != null) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Box(Modifier.weight(1f)) {
                                androidx.compose.foundation.text.selection.SelectionContainer {
                                    RawText(address.removeSuffix("/"), fontFamily = androidx.compose.ui.text.font.FontFamily.Monospace,
                                        style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold)
                                }
                            }
                            FilledTonalButton(onClick = {
                                getSystemService(android.content.ClipboardManager::class.java)
                                    .setPrimaryClip(android.content.ClipData.newPlainText(NiuLoc.tr("局域网浏览器地址"), address))
                            }, contentPadding = androidx.compose.foundation.layout.PaddingValues(horizontal = 12.dp)) {
                                Icon(ImageVector.vectorResource(R.drawable.ic_copy_address), null, modifier = Modifier.size(18.dp))
                                Spacer(Modifier.width(5.dp))
                                Text("复制")
                            }
                        }
                    }
                    Text(if (address == null) "可开启手机热点，或加入 Wi-Fi" else if (state.browserUrl == null) "启动 CarLife 后可访问" else "接收设备请连接本机热点或同一 Wi-Fi",
                        style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                    if (state.carLifeRunning && state.browserUrl == null && state.output.contains("启动失败")) {
                        Text(state.output, style = MaterialTheme.typography.bodySmall, color = colors.error)
                    }
                }
            }
        }
        if (state.carLifeRunning && showLiveSurface) {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Box(Modifier.fillMaxWidth().aspectRatio(state.width.toFloat() / state.height)
                    .clip(RoundedCornerShape(14.dp)).background(UiColor(0xFF080F24))) {
                    AndroidView(modifier = Modifier.fillMaxSize(), factory = { previewView(it, service) })
                    val card by service.batteryCard.frame.collectAsState()
                    BatteryOverlay(card, Modifier.fillMaxSize())
                }
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Button(onClick = fullScreen, modifier = Modifier.weight(1f)) { Text("全屏显示") }
                    if (packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)) {
                        FilledTonalButton(onClick = { openFloatingWindow(state) }, modifier = Modifier.weight(1f)) { Text("悬浮窗") }
                    }
                }
            }
        }
        if (state.model.isInstrument) Group {
            Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    if (state.model.usesNiu) {
                        Icon(painterResource(R.drawable.niu_nxt_hyper), null, Modifier.size(30.dp, 20.dp))
                    } else {
                        Icon(ImageVector.vectorResource(R.drawable.ic_output_screen), null, tint = colors.tertiary)
                    }
                    val heroTitle = if (state.model.usesNiu) {
                        state.niuActiveCustomPresetName ?: NiuLoc.tr("小牛 Wi-Fi 投屏")
                    } else {
                        state.vehicleLabel.ifBlank { state.imported?.name ?: NiuLoc.tr(state.model.title) }
                    }
                    val heroRaw = if (state.model.usesNiu) state.niuActiveCustomPresetName != null
                        else state.vehicleLabel.isNotBlank() || state.imported != null
                    if (heroRaw) RawText(heroTitle, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                    else Text(heroTitle, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                }
                if (state.model.usesNiu) {
                    Text(
                        when {
                            state.connecting -> "连接期间请保持仪表在投屏页面。"
                            state.connected -> state.output
                            homeNiu?.dashboardCompatibility == true -> "兼容 Wi-Fi 将通过已授权蓝牙开启仪表热点。绑定仪表 Wi-Fi 后，开始投屏时会自动请求加入。"
                            else -> homeNiu?.connectionMode?.summary.orEmpty()
                        },
                        style = MaterialTheme.typography.bodyMedium,
                    )
                    if (idleNiuStatus != null) {
                        Text(idleNiuStatus, color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
                        if (state.connection.isNotBlank() && state.connection != "仪表未连接") {
                            Text(state.connection, color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
                        }
                    } else {
                        Text(state.connection, color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
                    }
                } else {
                    InstrumentStatus(service, state, showPairing, onHome = true)
                }
                FilledTonalButton(onClick = showOutput, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                    colors = ButtonDefaults.filledTonalButtonColors(
                        containerColor = colors.primaryContainer, contentColor = colors.primary,
                    )) {
                    Text(when {
                        state.connected -> "连接设置与测试"
                        state.model.p2pOnly -> "连接 P2P 仪表"
                        else -> "连接设置"
                    })
                }
            }
        }
        if (independentEligible) {
            NiuIndependentHomeCard(service, niuControl, onOpenNiuIndependent)
        }
    }

    @Composable
    private fun InstrumentStatus(
        service: ProjectionService, state: ProjectionState, showPairing: () -> Unit, onHome: Boolean = false,
    ) {
        val model = state.model
        var now by remember(state.outputStartedMs, state.lastReplyMs) {
            androidx.compose.runtime.mutableLongStateOf(android.os.SystemClock.elapsedRealtime())
        }
        LaunchedEffect(state.outputStartedMs, state.lastReplyMs) {
            if (model.supportsVehicleBle && state.outputRunning) {
                val deadline = maxOf(state.outputStartedMs, state.lastReplyMs) + REPLY_WINDOW_MS
                kotlinx.coroutines.delay((deadline - now).coerceAtLeast(0))
                now = android.os.SystemClock.elapsedRealtime()
            }
        }
        val reply = state.dashboardReply(now)
        val prompt = when {
            state.connecting -> state.connection
            !state.connected && state.existingPeer != null -> "发现已有 P2P 连接，请在连接设置中选择仪表"
            !state.connected && state.hotspot != null -> "检测到 Wi-Fi，请在连接设置中确认仪表热点"
            !state.connected && state.pictureReady -> NiuLoc.tr("手机已有画面，仪表尚未连接 · ") + model.connectionMethod
            !state.connected -> NiuLoc.tr("仪表尚未连接 · ") + model.connectionMethod
            !state.outputRunning -> state.connection
            reply != null -> reply
            else -> state.output
        }
        if (onHome || reply != null) {
            Text(prompt, fontWeight = FontWeight.SemiBold, style = MaterialTheme.typography.bodyMedium)
        }
        if (onHome && state.model == InstrumentModel.LIKEMOTO && state.carLifeRunning &&
            !state.connected && !state.connecting && !state.outputRunning) {
            val peer = service.rememberedPeer(state.model)
            if (peer != null) {
                FilledTonalButton(onClick = {
                    if (!service.connectRememberedPeer()) service.inspectConnections()
                }, modifier = Modifier.fillMaxWidth()) {
                    Text("自动连接仪表 ${peer.name()}")
                }
            }
        }
        if (onHome && !state.connected && !state.connecting && !state.carLifeRunning) {
            Text(model.setup, style = MaterialTheme.typography.bodySmall)
        } else if (!state.outputRunning && state.carLifeRunning && !state.connecting) {
            val detail = if (!state.connected && state.connection != "仪表未连接") state.connection else state.output
            Text(detail, style = MaterialTheme.typography.bodySmall)
        }
        if (model.supportsVehicleBle) {
            val ble by service.vehicleBle.state.collectAsState()
            val needsHelp = reply == NO_REPLY || state.carLifeRunning && !state.outputRunning && ble.saved != null && !ble.busy
            var expanded by remember(model) { mutableStateOf(false) }
            if (needsHelp || expanded) {
                Text(when {
                    ble.saved != null -> "检查已选车辆与当前仪表的关联。若九号出行更新了密钥，请重新配对。"
                    !state.carLifeRunning -> "先启动本机 CarLife，再到九号出行开启投屏导航。也可以在这里配对车辆，启动时自动唤醒仪表。"
                    else -> model.pairingTip
                },
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                FilledTonalButton(onClick = {
                    if (state.testPattern) service.stopTest()
                    if (state.carLifeRunning) service.stopCarLife()
                    showPairing()
                }, modifier = Modifier.fillMaxWidth()) {
                    Text(if (state.canChangeModel) "前往车辆配对" else "停止投屏并前往车辆配对")
                }
            } else {
                TextButton(onClick = { expanded = true }) { Text("没有画面？查看九号车辆配对方法") }
            }
        }
    }

    @Composable
    private fun ModelSelector(service: ProjectionService, state: ProjectionState) {
        var expanded by remember { mutableStateOf(false) }
        var brand by remember { mutableStateOf<String?>(null) }
        var anchorBounds by remember { mutableStateOf<IntRect?>(null) }
        var managing by remember { mutableStateOf(false) }
        if (managing) VehicleProfileDialog(service) { managing = false }
        val independent by service.niuIndependentState.collectAsState()
        val enabled = state.canChangeModel && !independent.running && !independent.pending
        fun dismiss() {
            expanded = false
            brand = null
        }
        val choose: (InstrumentModel) -> Unit = { model ->
            if (state.model.usesNiu && !state.needsNiuModelSelection && model != state.model) saveNiuWifiModel(service, state.model)
            service.selectModel(model)
            dismiss()
        }
        val browser = OutputPickerItem(
            label = InstrumentModel.BROWSER.title,
            selected = state.model == InstrumentModel.BROWSER,
            onSelect = { choose(InstrumentModel.BROWSER) },
        )
        val brands = instrumentBrands.map { (name, models) ->
            val items = if (name == "小牛") {
                listOf(
                    OutputPickerItem("Wi-Fi 投屏", state.model.usesNiu) {
                        val target = if (state.model.usesNiu) state.model else savedNiuWifiModel(service)
                        choose(target)
                    },
                    OutputPickerItem("蓝牙投屏", state.model == InstrumentModel.NIU_BLE) {
                        choose(InstrumentModel.NIU_BLE)
                        warnIfWifiOnly()
                    },
                )
            } else {
                models.map { model ->
                    OutputPickerItem(model.title, state.model == model) { choose(model) }
                }
            }
            OutputPickerBrand(name, state.model in models, items)
        }
        val external = OutputPickerBrand("外部车型预设", state.imported != null, buildList {
            add(OutputPickerItem("导入与管理车型预设", false) {
                dismiss()
                managing = true
            })
            if (expanded) remember(expanded, state.imported) { service.profiles() }.forEach { item ->
                add(OutputPickerItem(item.name, state.imported?.id == item.id) {
                    service.selectModel(InstrumentModel.IMPORTED, item)
                    dismiss()
                })
            }
        })
        Box(Modifier.fillMaxWidth().onGloballyPositioned {
            val bounds = it.boundsInWindow()
            anchorBounds = IntRect(bounds.left.toInt(), bounds.top.toInt(), bounds.right.toInt(), bounds.bottom.toInt())
        }) {
            val title = when {
                state.model.usesNiu -> "小牛 Wi-Fi 投屏"
                state.model == InstrumentModel.NIU_BLE -> "小牛蓝牙投屏"
                else -> state.imported?.name ?: state.model.title
            }
            Setting(SettingsSymbols.ShareTriangle, Indigo, "当前输出", title, enabled = enabled, selector = true,
                rawDetail = !state.model.usesNiu && state.model != InstrumentModel.NIU_BLE && state.imported != null,
                subtitle = when {
                    state.testPattern -> "停止动态测试图后可切换"
                    !enabled -> "停止 CarLife 后可切换"
                    state.connected || state.connecting -> "换档会结束当前仪表连接"
                    else -> null
                }) {
                expanded = true
            }
            val anchor = anchorBounds
            if (expanded && enabled && anchor != null) {
                OutputPickerMenu(
                    anchorBounds = anchor,
                    browser = browser,
                    brands = brands + external,
                    selectedBrand = brand,
                    onOpenBrand = { brand = it },
                    onCollapseBrand = { brand = null },
                    onDismiss = ::dismiss,
                )
            }
        }
    }

    @Composable
    private fun OutputSelectionMark(selected: Boolean) {
        if (selected) Icon(Icons.Outlined.Check, "当前选中")
        else Spacer(Modifier.size(24.dp))
    }

    private fun currentPhotoOptions(service: ProjectionService): NiuPhotoOptions {
        val prefs = service.getSharedPreferences("niu_photo", MODE_PRIVATE)
        return loadPhotoOptions(prefs, selectedPhotoModel(prefs))
    }

    private val niuWifiPresetModels = instrumentBrands.first { it.first == "小牛" }.second.filter { it.usesNiu }

    private var photoSelection by mutableStateOf<NiuPhotoModel?>(null)
    private var blePresetRevision by mutableStateOf(0)

    private fun niuPresetPreferences(service: ProjectionService) =
        service.getSharedPreferences("niu_presets", MODE_PRIVATE)

    private fun savedNiuWifiModel(service: ProjectionService): InstrumentModel {
        val saved = niuPresetPreferences(service).getString("wifi_model", null)
        niuWifiPresetModels.firstOrNull { it.name == saved }?.let { return it }
        val legacy = service.getSharedPreferences("projection", MODE_PRIVATE).getString("model", null)
        return niuWifiPresetModels.firstOrNull { it.name == legacy } ?: InstrumentModel.NIU_NXT_HYPER
    }

    private fun saveNiuWifiModel(service: ProjectionService, model: InstrumentModel) {
        if (model in niuWifiPresetModels) {
            niuPresetPreferences(service).edit().putString("wifi_model", model.name).apply()
        }
    }

    private fun selectedPhotoModel(prefs: android.content.SharedPreferences) =
        photoSelection ?: NiuPhotoModel.entries.find { it.name == prefs.getString("model", null) } ?: NiuPhotoModel.WIND

    private fun selectPhotoModel(prefs: android.content.SharedPreferences, model: NiuPhotoModel) {
        prefs.edit().putString("model", model.name)
            .putBoolean(NiuProjectionRecommendation.WIFI_PRESET_SELECTED, false).apply()
        photoSelection = model
    }

    /** Restores only the per-model photo preference; WiFi choice and output mode stay untouched. */
    private fun restorePhotoModelFromBluetoothPreset(service: ProjectionService, model: NiuPhotoModel) {
        service.getSharedPreferences("niu_photo", MODE_PRIVATE).edit()
            .putString("model", model.name).apply()
        photoSelection = model
    }

    private class NiuSelectionVersionPromptState(
        val controller: NiuBleController,
        val context: NiuLiveConnectionContext,
        val mismatch: NiuBleVersionMismatch,
        val customPreset: NiuBleCustomPreset?,
        val peerDigest: String,
        val identity: NiuBleVersionGateIdentity,
        val after: (() -> Unit)?,
    )

    private var niuSelectionVersionPrompt by mutableStateOf<NiuSelectionVersionPromptState?>(null)

    private fun finishNiuSelectionVersionPrompt(prompt: NiuSelectionVersionPromptState) {
        if (niuSelectionVersionPrompt === prompt) niuSelectionVersionPrompt = null
        prompt.after?.invoke()
    }

    private fun promptNiuSelectionVersionIfNeeded(
        service: ProjectionService,
        model: NiuPhotoModel,
        after: (() -> Unit)? = null,
    ) {
        niuSelectionVersionPrompt = null
        NiuBleSelectionVersionGateCoordinator.clear()
        val custom = NiuBleCustomPresetStore.activeForModel(service, model)
        val selectedPresetDigest = NiuBlePresets.selected(service)?.digest
        val credentials = NiuKqiCredentialVault.current()
        for ((controller, liveContext) in NiuBleController.activeLiveGattSessions().asReversed()) {
            val matched = niuBleSelectionVersionMismatchContext(
                model, custom, selectedPresetDigest, credentials, listOf(liveContext),
            ) ?: continue
            val mismatch = niuBleVersionMismatch(model, custom, matched.protocolVersion) ?: continue
            val peerDigest = niuBleDeviceDigest(matched.peer)
            val identity = niuBleVersionGateIdentity(mismatch, peerDigest, custom)
            NiuBleSelectionVersionGateCoordinator.activate(identity)
            niuSelectionVersionPrompt = NiuSelectionVersionPromptState(
                controller = controller,
                context = matched,
                mismatch = mismatch,
                customPreset = custom,
                peerDigest = peerDigest,
                identity = identity,
                after = after,
            )
            return
        }
        after?.invoke()
    }

    private fun rejectNiuSelectionVersionPrompt(prompt: NiuSelectionVersionPromptState) {
        NiuBleSelectionVersionGateCoordinator.reject(prompt.identity)
        finishNiuSelectionVersionPrompt(prompt)
    }

    private fun confirmNiuSelectionVersionPrompt(
        service: ProjectionService,
        prompt: NiuSelectionVersionPromptState,
    ) {
        val mismatch = prompt.mismatch
        val credentialsNow = NiuKqiCredentialVault.current()
        val digestNow = niuCurrentVehicleDigest(credentialsNow)
        val selectedNow = niuBleSelectedPhotoModel(service)
        val customNow = NiuBleCustomPresetStore.activeForModel(service, selectedNow)
        val selectedPresetDigest = NiuBlePresets.selected(service)?.digest
        val liveNow = prompt.controller.liveGattConnectionContext()
        val stillValid = liveNow != null &&
            niuBleSelectionVersionSwitchStillValid(
                expectedPeerDigest = prompt.peerDigest,
                currentPeerDigest = digestNow,
                expectedGeneration = prompt.context.generation,
                currentGeneration = liveNow.generation,
                expectedLiveVersion = mismatch.liveVersion,
                currentLiveVersion = liveNow.protocolVersion,
                sameVehicle = credentialsNow?.matchesPeer(liveNow.peer) == true &&
                    digestNow == niuBleDeviceDigest(liveNow.peer) &&
                    selectedPresetDigest == digestNow,
                sameLiveConnection = liveNow.sameAs(prompt.context),
                currentModelMatches = selectedNow == mismatch.model,
                currentSelectionMatches = niuBleVersionSelectionStillMatches(
                    mismatch, prompt.customPreset, selectedNow, customNow,
                ),
            )
        if (!stillValid) {
            rejectNiuSelectionVersionPrompt(prompt)
            return
        }
        val existing = NiuBleCustomPresetStore.activeForModel(service, mismatch.model)
        val nextPreset = niuBleCustomPresetForLiveVersion(existing, mismatch.model, mismatch.liveVersion)
        val savedPreset = nextPreset != null &&
            NiuBleCustomPresetStore.saveActive(service, nextPreset) != null
        val baseConfig = NiuBleTransferConfigStore.load(
            service, prompt.peerDigest, mismatch.model, mismatch.liveVersion,
        )
        val nextConfig = baseConfig.copy(
            mode = NiuBleTransferMode.AUTO,
            autoFallbackOnAckTimeout = true,
        ).sanitized(mismatch.liveVersion)
        val savedConfig = NiuBleTransferConfigStore.save(
            service, prompt.peerDigest, mismatch.model, mismatch.liveVersion, nextConfig,
        )
        if (!savedPreset || !savedConfig) {
            rejectNiuSelectionVersionPrompt(prompt)
            return
        }
        NiuBleSelectionVersionGateCoordinator.clear()
        blePresetRevision++
        finishNiuSelectionVersionPrompt(prompt)
    }

    @Composable
    private fun rememberNiuModelConfirmation(): (String, String, () -> Unit) -> Unit {
        var pending by remember { mutableStateOf<Pair<String, () -> Unit>?>(null) }
        pending?.let { choice ->
            AlertDialog(
                onDismissRequest = { pending = null },
                title = { Text("确认车型") },
                text = { RawText(choice.first + NiuLoc.tr("\n\n请核对车辆型号和仪表规格，确认后应用此配置。")) },
                confirmButton = { TextButton(onClick = { pending = null; choice.second() }) { Text("确认使用") } },
                dismissButton = { TextButton(onClick = { pending = null }) { Text("取消") } },
            )
        }
        return { name, detail, action -> pending = "$name\n$detail" to action }
    }

    @Composable
    private fun rememberBluetoothPhotoModelConfirmation(
        service: ProjectionService,
        confirmModel: (String, String, () -> Unit) -> Unit,
    ): (NiuPhotoModel, String, () -> Unit) -> Unit {
        fun busy(): Boolean {
            val current = service.state.value
            return current.carLifeRunning || current.outputRunning || current.connected ||
                current.connecting || service.niuIndependentState.value.running
        }
        var pending by remember { mutableStateOf<Pair<NiuPhotoModel, () -> Unit>?>(null) }
        var conflict by remember { mutableStateOf<Triple<NiuBlePreset, String, () -> Unit>?>(null) }
        pending?.let { choice ->
            val model = choice.first
            val applyModel = choice.second
            val blePrefs = remember(service) { service.getSharedPreferences("niu_ble_presets", MODE_PRIVATE) }
            val devices = NiuBlePresets.associatedPresets(blePrefs, model)
            AlertDialog(
                onDismissRequest = { pending = null },
                title = { Text("选择关联蓝牙设备") },
                text = {
                    Column(Modifier.heightIn(max = 420.dp).verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text("该机型已关联已保存的蓝牙设备。选择设备会同时切换蓝牙预设，不会自动连接或更改车辆绑定或授权。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                        devices.forEach { device ->
                            TextButton(onClick = {
                                pending = null
                                if (!busy()) {
                                    val warning = niuBlePresetConflictMessage(
                                        device.digest, niuCurrentVehicleDigest(NiuKqiCredentialVault.current()))
                                    if (warning == null) {
                                        blePresetRevision++
                                        NiuBlePresets.select(service, device)
                                        applyModel()
                                    } else {
                                        conflict = Triple(device, warning, applyModel)
                                    }
                                }
                            }, modifier = Modifier.fillMaxWidth()) {
                                Column(Modifier.fillMaxWidth()) {
                                    RawText(device.name + " · " + niuBleMaskedDigest(device.digest))
                                }
                            }
                        }
                    }
                },
                confirmButton = {
                    TextButton(onClick = {
                        pending = null
                        if (!busy()) applyModel()
                    }) { Text("仅选机型") }
                },
                dismissButton = { TextButton(onClick = { pending = null }) { Text("取消") } },
            )
        }
        conflict?.let { pendingConflict ->
            val device = pendingConflict.first
            val warning = pendingConflict.second
            val applyModel = pendingConflict.third
            AlertDialog(
                onDismissRequest = { conflict = null },
                title = { Text("确认蓝牙设备") },
                text = { Text(warning) },
                confirmButton = {
                    TextButton(onClick = {
                        conflict = null
                        if (!busy()) {
                            blePresetRevision++
                            NiuBlePresets.select(service, device)
                            applyModel()
                        }
                    }) { Text("设为自动连接") }
                },
                dismissButton = { TextButton(onClick = { conflict = null }) { Text("取消") } },
            )
        }
        return { model, detail, applyModel ->
            confirmModel(NiuLoc.tr(model.title), detail) {
                if (!busy()) {
                    val blePrefs = service.getSharedPreferences("niu_ble_presets", MODE_PRIVATE)
                    if (NiuBlePresets.associatedPresets(blePrefs, model).isEmpty()) applyModel()
                    else pending = model to applyModel
                }
            }
        }
    }

    private data class NiuBleFactoryChoice(
        val model: NiuPhotoModel,
        val existing: NiuBleCustomPreset?,
        val overrides: Boolean,
    )

    @Composable
    private fun NiuCustomPresetSection(
        service: ProjectionService, state: ProjectionState, enabled: Boolean, onDone: () -> Unit,
    ) {
        val items = service.niuCustomPresets()
        val confirmModel = rememberNiuModelConfirmation()
        val chooseBluetoothModel = rememberBluetoothPhotoModelConfirmation(service, confirmModel)
        val context = LocalContext.current
        val photoPrefs = remember(service) { service.getSharedPreferences("niu_photo", MODE_PRIVATE) }
        val blePrefs = remember(service) { service.getSharedPreferences("niu_ble_presets", MODE_PRIVATE) }
        val bleCustomPrefs = remember(service) { NiuBleCustomPresetStore.prefs(service) }
        val selectedPhoto = selectedPhotoModel(photoPrefs)
        val selectedBleDigest = remember(blePresetRevision) { NiuBlePresets.selected(blePrefs)?.digest }
        val activeBleCustom = remember(blePresetRevision, selectedPhoto) {
            NiuBleCustomPresetStore.activeForModel(bleCustomPrefs, selectedPhoto)
        }
        val bleCustomPresets = remember(blePresetRevision) { NiuBleCustomPresetStore.load(bleCustomPrefs) }
        val scope = androidx.compose.runtime.rememberCoroutineScope()
        var menu by remember { mutableStateOf<NiuCustomPreset?>(null) }
        var deleting by remember { mutableStateOf<NiuCustomPreset?>(null) }
        var deletingBle by remember { mutableStateOf<Pair<NiuPhotoModel, NiuBleCustomPreset>?>(null) }
        var editing by remember { mutableStateOf<NiuCustomPreset?>(null) }
        var imported by remember { mutableStateOf<NiuPresetShare?>(null) }
        var name by remember { mutableStateOf<String?>(null) }
        var loading by remember { mutableStateOf(false) }
        var pickerOpen by remember { mutableStateOf(false) }
        var factoryWifi by remember { mutableStateOf<InstrumentModel?>(null) }
        var bleFactory by remember { mutableStateOf<NiuBleFactoryChoice?>(null) }
        val canEdit = enabled && !loading && service.canEditNiuPresets()

        fun message(text: String) {
            NiuToast.makeText(this@MainActivity, text, android.widget.Toast.LENGTH_LONG).show()
        }
        fun selected(ok: Boolean) {
            if (ok) {
                saveNiuWifiModel(service, service.state.value.model)
                onDone()
            } else message("请先停止投屏并断开连接")
        }
        fun closeEditor() {
            editing = null
            imported = null
            name = null
            factoryWifi = null
        }
        val picker = androidx.activity.compose.rememberLauncherForActivityResult(
            ActivityResultContracts.OpenDocument(),
        ) { uri ->
            if (uri == null) return@rememberLauncherForActivityResult
            loading = true
            scope.launch {
                try {
                    val file = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                        decodeNiuPresetShare(NiuPresetShareFiles.readImport(applicationContext, uri))
                    }
                    imported = file
                    name = file.name
                } catch (e: NiuPresetFormatException) {
                    message(e.message ?: "配置格式有误")
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (_: Exception) {
                    message("无法读取配置文件")
                } finally {
                    loading = false
                }
            }
        }
        fun sharePreset(item: NiuCustomPreset) {
            runCatching {
                val data = niuPresetShareFromLocal(item.name, item.model, item.settings).getOrThrow()
                val file = NiuPresetShareFiles.writeCacheProfile(applicationContext, encodeNiuPresetShare(data))
                val send = NiuPresetShareFiles.shareIntent(applicationContext, file)
                startActivity(Intent.createChooser(send, NiuLoc.tr("分享配置")))
            }.onFailure { message(if (it is NiuPresetFormatException) it.message ?: "参数有误" else "无法分享配置文件") }
        }
        if (pickerOpen) {
            AlertDialog(
                onDismissRequest = { pickerOpen = false },
                title = { Text("新建自定义投屏") },
                text = {
                    Column(
                        Modifier.heightIn(max = 460.dp).verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            "选择要复制的内置车型出厂默认参数；不会复制当前设置、网络绑定或凭据。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        Text(
                            "小牛 Wi-Fi 投屏",
                            style = MaterialTheme.typography.titleSmall,
                            fontWeight = FontWeight.SemiBold,
                        )
                        niuWifiPresetModels.forEach { model ->
                            val factory = niuFactoryCustomSettings(model)
                            TextButton(
                                enabled = canEdit,
                                modifier = Modifier.fillMaxWidth(),
                                onClick = {
                                    if (!canEdit) return@TextButton
                                    pickerOpen = false
                                    editing = null
                                    imported = null
                                    factoryWifi = model
                                    name = ""
                                },
                            ) {
                                Column(Modifier.fillMaxWidth()) {
                                    Text(
                                        niuPresetLabel(model),
                                        style = MaterialTheme.typography.bodyMedium,
                                        fontWeight = FontWeight.Medium,
                                    )
                                    RawText(
                                        NiuLoc.template(
                                            "出厂默认：{1} · {2}×{3} · {4}",
                                            NiuLoc.tr(factory.connectionTitle),
                                            factory.width,
                                            factory.height,
                                            factory.fpsLabel,
                                        ),
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    )
                                }
                            }
                        }
                        Text(
                            "小牛蓝牙投屏",
                            style = MaterialTheme.typography.titleSmall,
                            fontWeight = FontWeight.SemiBold,
                        )
                        NiuPhotoModel.entries.forEach { photo ->
                            val options = NiuPhotoOptions(photo)
                            TextButton(
                                enabled = canEdit,
                                modifier = Modifier.fillMaxWidth(),
                                onClick = {
                                    if (!canEdit) return@TextButton
                                    pickerOpen = false
                                    bleFactory = NiuBleFactoryChoice(
                                        model = photo,
                                        existing = NiuBleCustomPresetStore.load(bleCustomPrefs)[photo],
                                        overrides = niuPhotoOptionsHaveFactoryOverrides(photoPrefs, photo),
                                    )
                                },
                            ) {
                                Column(Modifier.fillMaxWidth()) {
                                    Text(
                                        photo.title,
                                        style = MaterialTheme.typography.bodyMedium,
                                        fontWeight = FontWeight.Medium,
                                    )
                                    RawText(
                                        NiuLoc.template(
                                            "出厂默认：蓝牙 {1} · 自动 · JPEG {2}×{3} · {4}%/{5}% · {6} ms",
                                            niuPhotoModelDefaultBleVersion(photo),
                                            options[NiuPhotoField.WIDTH],
                                            options[NiuPhotoField.HEIGHT],
                                            options[NiuPhotoField.FIRST],
                                            options[NiuPhotoField.NEXT],
                                            options[NiuPhotoField.INTERVAL],
                                        ),
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    )
                                }
                            }
                        }
                    }
                },
                confirmButton = {
                    TextButton(onClick = { pickerOpen = false }) { Text("取消") }
                },
            )
        }
        bleFactory?.let { choice ->
            val model = choice.model
            val options = NiuPhotoOptions(model)
            val version = niuPhotoModelDefaultBleVersion(model)
            AlertDialog(
                onDismissRequest = { bleFactory = null },
                title = { Text(if (choice.existing != null) "替换蓝牙自定义车型" else "新建蓝牙自定义车型") },
                text = {
                    Column(
                        Modifier.verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        RawText(NiuLoc.tr(model.title), fontWeight = FontWeight.Medium)
                        RawText(
                            NiuLoc.template(
                                "出厂默认：蓝牙 {1} · 自动 · JPEG {2}×{3} · {4}%/{5}% · {6} ms",
                                version,
                                options[NiuPhotoField.WIDTH],
                                options[NiuPhotoField.HEIGHT],
                                options[NiuPhotoField.FIRST],
                                options[NiuPhotoField.NEXT],
                                options[NiuPhotoField.INTERVAL],
                            ),
                            style = MaterialTheme.typography.bodySmall,
                        )
                        if (choice.existing != null) {
                            Text(
                                "该基础车型已有自定义蓝牙配置，确认后将替换为出厂默认。",
                                style = MaterialTheme.typography.bodySmall,
                            )
                        }
                        if (choice.overrides) {
                            Text(
                                "该基础车型的共享图片与发送参数已修改，确认后将恢复为出厂默认；内置与自定义共用这些参数，不会改动其他车型、设备绑定或凭据。",
                                style = MaterialTheme.typography.bodySmall,
                            )
                        } else {
                            Text(
                                "确认后仅创建并选中该车型的蓝牙自定义预设；不会改动设备绑定、凭据或其他车型。",
                                style = MaterialTheme.typography.bodySmall,
                            )
                        }
                    }
                },
                dismissButton = { TextButton(onClick = { bleFactory = null }) { Text("取消") } },
                confirmButton = {
                    TextButton(enabled = canEdit, onClick = {
                        if (!canEdit || NiuBleCustomPresetStore.load(bleCustomPrefs)[model] != choice.existing) {
                            bleFactory = null
                            message(NiuLoc.tr("配置已变化，请重新选择。"))
                        } else {
                            bleFactory = null
                            val detail = NiuLoc.template(
                                "蓝牙 {1} · 自动 · JPEG {2}×{3}",
                                version,
                                options[NiuPhotoField.WIDTH],
                                options[NiuPhotoField.HEIGHT],
                            )
                            chooseBluetoothModel(model, detail) {
                                if (state.model.usesNiu && !state.needsNiuModelSelection) {
                                    saveNiuWifiModel(service, state.model)
                                }
                                val preset = niuFactoryBleCustomPreset(model)
                                val saved = preset != null &&
                                    NiuBleCustomPresetStore.saveActive(bleCustomPrefs, preset) != null
                                if (!saved) {
                                    message(NiuLoc.tr("无法保存蓝牙配置，请重试。"))
                                } else {
                                    niuResetPhotoOptionsToFactory(photoPrefs, model)
                                    blePresetRevision++
                                    selectPhotoModel(photoPrefs, model)
                                    if (state.model != InstrumentModel.NIU_BLE) {
                                        service.selectModel(InstrumentModel.NIU_BLE)
                                    }
                                    promptNiuSelectionVersionIfNeeded(service, model) { onDone() }
                                    warnIfWifiOnly()
                                }
                            }
                        }
                    }) { Text(if (choice.existing != null) "替换并选中" else "创建并选中") }
                },
            )
        }
        Group {
            Setting(SettingsSymbols.Document, Blue, "从文件导入", enabled = canEdit) {
                picker.launch(arrayOf("*/*"))
            }
        }
        Group("小牛投屏", headerIcon = R.drawable.niu_nxt_hyper) {
            NiuPresetRow(R.drawable.niu_nxt_hyper, "自定义", "选择内置车型，复制其出厂默认参数",
                false, canEdit, onClick = { pickerOpen = true })
            items.forEach { item ->
                androidx.compose.runtime.key(item.id) {
                    Rule()
                    val video = item.settings
                    val rate = if (video.autoBitrate) "自动码率" else "${video.fixedMbps} Mbps"
                    NiuSwipeActions(canEdit, edit = { editing = item; name = item.name },
                        delete = { deleting = item }, share = { sharePreset(item) }) { modifier, close ->
                        NiuPresetRow(R.drawable.niu_nxt_hyper, item.name,
                            "${video.width}×${video.height} · ${video.fpsLabel} · $rate",
                            item.id == state.niuActiveCustomPresetId, canEdit,
                            onClick = {
                                if (!close()) confirmModel(item.name, "Wi-Fi · ${video.width}×${video.height}") {
                                    selected(service.selectNiuCustom(item.id))
                                }
                            },
                            onLongClick = { close(); menu = item }, modifier = modifier, rawLabel = true)
                    }
                }
            }
            bleCustomPresets.forEach { (photo, custom) ->
                androidx.compose.runtime.key(photo.name) {
                    Rule()
                    val options = loadPhotoOptions(photoPrefs, photo)
                    val customModeTitle = NiuLoc.tr(
                        niuBleEffectivePresetMode(context, selectedBleDigest, photo, custom, custom.version).title,
                    )
                    val customDisplayName = niuBleCustomPresetDisplayName(custom)
                    val associated = NiuBlePresets.associatedPresets(blePrefs, photo)
                    val linkedText = if (associated.isEmpty()) "" else " · " +
                        NiuLoc.template("关联设备：{1}", associated.joinToString(", ") { it.name })
                    NiuSwipeActions(canEdit, edit = null, delete = { deletingBle = photo to custom }) { modifier, close ->
                        NiuPresetRow(
                            icon = niuPhotoModelIcon(photo),
                            label = customDisplayName,
                            subtitle = NiuLoc.template(
                                "蓝牙 {1} · {2} · JPEG {3}×{4} · {5} ms{6}",
                                custom.version, customModeTitle,
                                options[NiuPhotoField.WIDTH], options[NiuPhotoField.HEIGHT],
                                options[NiuPhotoField.INTERVAL], linkedText,
                            ),
                            selected = state.model == InstrumentModel.NIU_BLE && selectedPhoto == photo && activeBleCustom != null,
                            enabled = enabled,
                            rawLabel = true,
                            rawSubtitle = true,
                            onClick = {
                                if (close()) return@NiuPresetRow
                                val detail = NiuLoc.template(
                                    "蓝牙 {1} · {2} · JPEG {3}×{4}",
                                    custom.version, customModeTitle,
                                    options[NiuPhotoField.WIDTH], options[NiuPhotoField.HEIGHT],
                                )
                                chooseBluetoothModel(photo, detail) {
                                    if (state.model.usesNiu && !state.needsNiuModelSelection) saveNiuWifiModel(service, state.model)
                                    NiuBleCustomPresetStore.activate(bleCustomPrefs, photo)
                                    blePresetRevision++
                                    selectPhotoModel(photoPrefs, photo)
                                    if (state.model != InstrumentModel.NIU_BLE) service.selectModel(InstrumentModel.NIU_BLE)
                                    promptNiuSelectionVersionIfNeeded(service, photo) { onDone() }
                                    warnIfWifiOnly()
                                }
                            },
                            onLongClick = if (canEdit) {
                                { close(); deletingBle = photo to custom }
                            } else null,
                            modifier = modifier,
                            onLongClickLabel = "删除",
                        )
                    }
                }
            }
            Rule()
            Text(
                "左滑或长按 Wi-Fi 自定义行可分享、编辑名称、删除。蓝牙自定义行可左滑或长按删除，不提供分享或改名。",
                Modifier.padding(horizontal = 18.dp, vertical = 10.dp),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        menu?.let { item ->
            AlertDialog(onDismissRequest = { menu = null }, title = { RawText(item.name) },
                text = {
                    Column {
                        TextButton(enabled = canEdit, onClick = {
                            menu = null
                            sharePreset(item)
                        }) { Text("分享") }
                        TextButton(enabled = canEdit, onClick = {
                            menu = null
                            editing = item
                            name = item.name
                        }) { Text("编辑名称") }
                        TextButton(enabled = canEdit, onClick = {
                            menu = null
                            deleting = item
                        }) { Text("删除", color = MaterialTheme.colorScheme.error) }
                    }
                }, confirmButton = { TextButton(onClick = { menu = null }) { Text("取消") } })
        }
        deleting?.let { item ->
            AlertDialog(onDismissRequest = { deleting = null },
                title = { RawText(NiuLoc.template("删除“{1}”？", item.name)) },
                text = { Text("原车型的内置配置会保留。") },
                dismissButton = { TextButton(onClick = { deleting = null }) { Text("取消") } },
                confirmButton = {
                    TextButton(enabled = canEdit, onClick = {
                        if (!service.deleteNiuCustom(item.id)) message("请先停止投屏并断开连接")
                        deleting = null
                    }) { Text("删除", color = MaterialTheme.colorScheme.error) }
                })
        }
        deletingBle?.let { (photo, expected) ->
            AlertDialog(onDismissRequest = { deletingBle = null },
                title = { RawText(NiuLoc.template("删除“{1}”？", niuBleCustomPresetDisplayName(expected))) },
                text = { Text("仅删除该蓝牙自定义配置，保留同车型内置配置、其他自定义预设、蓝牙设备、车辆绑定、Wi-Fi 和凭据。当前选中时会回到同车型内置配置。") },
                dismissButton = { TextButton(onClick = { deletingBle = null }) { Text("取消") } },
                confirmButton = {
                    TextButton(enabled = canEdit, onClick = {
                        deletingBle = null
                        if (!canEdit || !service.canEditNiuPresets() || expected.baseModel != photo ||
                            NiuBleCustomPresetStore.load(bleCustomPrefs)[photo] != expected) {
                            message(NiuLoc.tr("配置已变化，请重新选择。"))
                        } else {
                            NiuBleCustomPresetStore.remove(bleCustomPrefs, photo)
                            blePresetRevision++
                        }
                    }) { Text("删除", color = MaterialTheme.colorScheme.error) }
                })
        }
        name?.let { input ->
            val edit = editing
            val payload = imported
            val factoryModel = if (edit == null && payload == null) factoryWifi else null
            val model = payload?.let { niuShareModelFor(it.model) } ?: edit?.model
                ?: factoryModel ?: state.model.takeIf { it.usesNiu } ?: savedNiuWifiModel(service)
            val unique = niuUniqueCustomPresetName(input, items, edit?.id)
            AlertDialog(onDismissRequest = ::closeEditor,
                title = { Text(when {
                    edit != null -> "编辑名称"
                    payload != null -> "导入配置"
                    else -> "新建自定义配置"
                }) },
                text = {
                    Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        androidx.compose.material3.OutlinedTextField(value = input,
                            onValueChange = { name = it }, singleLine = true,
                            label = { Text("配置名称") }, isError = input.isNotEmpty() && unique == null)
                        if (unique == null) Text("请输入 1–64 个字符")
                        else if (unique != input.trim()) RawText(NiuLoc.template("重名，将保存为“{1}”", unique))
                        if (payload != null) {
                            RawText(niuPresetShareSummary(payload).lineSequence().joinToString("\n") { NiuLoc.tr(it) })
                            niuShareCompatibilityNotice(payload)?.let { Text(it) }
                            Text("导入后选中新配置，保留本机网络绑定。")
                        } else if (edit == null && factoryModel != null) {
                            RawText(NiuLoc.template(
                                "基于{1}的出厂默认参数；后续调整将自动保存到此配置。",
                                NiuLoc.tr(niuPresetLabel(factoryModel)),
                            ))
                        } else if (edit == null) {
                            Text("基于${niuPresetLabel(model)}，后续调整将自动保存到此配置。")
                        }
                    }
                },
                dismissButton = { TextButton(onClick = ::closeEditor) { Text("取消") } },
                confirmButton = {
                    TextButton(enabled = canEdit && unique != null, onClick = {
                        if (edit != null) {
                            if (service.renameNiuCustom(edit.id, input)) closeEditor()
                        } else {
                            try {
                                val ok = if (payload == null && factoryModel != null) {
                                    service.createNiuFactoryCustom(input, factoryModel)
                                } else {
                                    service.createNiuCustom(input, model, payload)
                                }
                                if (ok) closeEditor()
                                selected(ok)
                            } catch (e: NiuPresetFormatException) {
                                message(e.message ?: "参数有误")
                            }
                        }
                    }) { Text(if (payload != null) "导入" else "保存") }
                })
        }
    }

    @Composable
    private fun NiuPresetPage(service: ProjectionService, state: ProjectionState, onDone: () -> Unit) {
        val confirmModel = rememberNiuModelConfirmation()
        val chooseBluetoothModel = rememberBluetoothPhotoModelConfirmation(service, confirmModel)
        val enabled = !state.carLifeRunning && !state.outputRunning && !state.connected && !state.connecting
        val photoPrefs = remember(service) { service.getSharedPreferences("niu_photo", MODE_PRIVATE) }
        val blePrefs = remember(service) { service.getSharedPreferences("niu_ble_presets", MODE_PRIVATE) }
        val bleCustomPrefs = remember(service) { NiuBleCustomPresetStore.prefs(service) }
        val selectedPhoto = selectedPhotoModel(photoPrefs)
        val activeBleCustom = remember(blePresetRevision, selectedPhoto) {
            NiuBleCustomPresetStore.activeForModel(bleCustomPrefs, selectedPhoto)
        }
        NiuCustomPresetSection(service, state, enabled, onDone)
        Group("小牛 Wi-Fi 投屏", headerIcon = R.drawable.niu_nxt_hyper) {
            niuWifiPresetModels.forEachIndexed { index, model ->
                if (index > 0) Rule()
                val niu = service.niuBuiltinSettings(model)
                val rate = if (niu.autoBitrate) "自动" else "${niu.fixedMbps} Mbps"
                val selected = !state.needsNiuModelSelection && state.model == model && state.niuActiveCustomPresetId == null
                val selection = niu.forBuiltinSelection(model)
                val selectionLabel = if (selection.dashboardCompatibility) "兼容 Wi-Fi" else selection.connectionMode.presetLabel
                val rowLabel = when {
                    !selected -> selectionLabel
                    niu.dashboardCompatibility -> "兼容 Wi-Fi"
                    else -> niu.connectionMode.presetLabel
                }
                val badge = if (model == InstrumentModel.NIU_FXT_ULTRA_2025) NiuLoc.tr(" · 未验证") else ""
                NiuPresetRow(
                    icon = niuPresetIcon(model),
                    label = niuPresetLabel(model),
                    subtitle = "$rowLabel · ${niu.width}×${niu.height} · ${niu.fpsLabel} · $rate$badge",
                    selected = selected,
                    enabled = enabled && service.canEditNiuPresets(),
                    onClick = {
                        confirmModel(niuPresetLabel(model), "$selectionLabel · ${niu.width}×${niu.height}$badge") {
                            if (state.model.usesNiu && !state.needsNiuModelSelection && state.model != model)
                                saveNiuWifiModel(service, state.model)
                            if (service.selectNiuBuiltin(model)) {
                                saveNiuWifiModel(service, model)
                                onDone()
                            }
                        }
                    },
                )
            }
        }
        Group("小牛蓝牙投屏", headerIcon = R.drawable.niu_nx_wind) {
            NiuPhotoModel.entries.forEachIndexed { index, photo ->
                if (index > 0) Rule()
                val options = loadPhotoOptions(photoPrefs, photo)
                val protocolLabel = NiuBlePresets.modelProtocolLabel(blePrefs, photo)
                val associated = NiuBlePresets.associatedPresets(blePrefs, photo)
                val linkedText = if (associated.isEmpty()) "" else " · " +
                    NiuLoc.template("关联设备：{1}", associated.joinToString(", ") { it.name })
                NiuPresetRow(
                    icon = niuPhotoModelIcon(photo),
                    label = photo.title,
                    subtitle = protocolLabel + " · JPEG ${options[NiuPhotoField.WIDTH]}×${options[NiuPhotoField.HEIGHT]} · " +
                        "${options[NiuPhotoField.INTERVAL]} ms" +
                        (photo.listVerificationText?.let { NiuLoc.tr(" · $it") } ?: "") + linkedText,
                    rawSubtitle = true,
                    selected = state.model == InstrumentModel.NIU_BLE && selectedPhoto == photo && activeBleCustom == null,
                    enabled = enabled,
                    onClick = {
                        val detail = protocolLabel + " · JPEG ${options[NiuPhotoField.WIDTH]}×${options[NiuPhotoField.HEIGHT]}" +
                            (photo.listVerificationText?.let { " · $it" } ?: "")
                        chooseBluetoothModel(photo, detail) {
                            if (state.model.usesNiu && !state.needsNiuModelSelection) saveNiuWifiModel(service, state.model)
                            NiuBleCustomPresetStore.clearActive(bleCustomPrefs)
                            blePresetRevision++
                            selectPhotoModel(photoPrefs, photo)
                            if (state.model != InstrumentModel.NIU_BLE) service.selectModel(InstrumentModel.NIU_BLE)
                            promptNiuSelectionVersionIfNeeded(service, photo) { onDone() }
                            warnIfWifiOnly()
                        }
                    },
                )
            }
        }
    }

    @Composable
    private fun NiuBlePresetPage(service: ProjectionService, state: ProjectionState, onOpenManagement: () -> Unit) {
        val context = LocalContext.current
        val photoPrefs = remember(service) { service.getSharedPreferences("niu_photo", MODE_PRIVATE) }
        val bleCustomPrefs = remember(service) { NiuBleCustomPresetStore.prefs(service) }
        val selectedBase = selectedPhotoModel(photoPrefs)
        val activeCustom = remember(blePresetRevision, selectedBase, photoSelection) {
            NiuBleCustomPresetStore.activeForModel(bleCustomPrefs, selectedBase)
        }
        val selectedPreset = remember(service, blePresetRevision) { NiuBlePresets.selected(service) }
        val independent by service.niuIndependentState.collectAsState()
        val locked = state.carLifeRunning || state.outputRunning || state.connected || state.connecting ||
            independent.running || independent.pending
        val editable = !locked
        val observedProtocol = selectedPreset?.digest?.let { NiuBlePresets.lastProtocol(service, it) }
        val dashboardVersion = if (state.model.usesNiu && !state.needsNiuModelSelection) {
            niuDashboardBlePreference(state.model, observedProtocol)
        } else null
        val version = activeCustom?.version ?: dashboardVersion
            ?: niuPhotoModelDefaultBleVersion(selectedBase, observedProtocol)
        val mode = remember(context, blePresetRevision, selectedBase, selectedPreset?.digest, activeCustom, version) {
            niuBleEffectivePresetMode(
                context, selectedPreset?.digest, selectedBase, activeCustom, version,
            )
        }
        val deviceName = selectedPreset?.name
        val currentVehicleName = niuBlePresetVehicleName(
            usesNiuWiFi = state.model.usesNiu,
            needsNiuModelSelection = state.needsNiuModelSelection,
            wifiModelTitle = state.model.title,
            wifiCustomName = state.niuActiveCustomPresetName,
            bleCustomName = activeCustom?.let(::niuBleCustomPresetDisplayName),
            bleBaseTitle = selectedBase.title,
            translate = { NiuLoc.tr(it) },
        )

        fun update(nextVersion: Int? = null, nextMode: NiuBleTransferMode? = null) {
            if (!editable) return
            val next = niuBleEditedCustomPreset(
                existing = activeCustom,
                baseModel = selectedBase,
                currentVersion = version,
                currentModeFor = { protocol ->
                    NiuBleTransferConfigStore.load(
                        context, selectedPreset?.digest.orEmpty(), selectedBase, protocol,
                    ).mode
                },
                nextVersion = nextVersion,
                nextMode = nextMode,
                protocolVersion = version,
            ) ?: return
            NiuBleCustomPresetStore.saveActive(bleCustomPrefs, next)
            blePresetRevision++
        }

        Group {
            Setting(SettingsSymbols.Cube, Blue, "当前车型", currentVehicleName,
                rawDetail = true, chevron = false)
            Rule()
            Text("修改蓝牙版本或投屏协议将保存为自定义车型。",
                Modifier.padding(horizontal = 18.dp, vertical = 10.dp),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        listOf(
            20 to "蓝牙 20（老款）",
            21 to "蓝牙 21（新款）",
        ).forEach { (groupVersion, title) ->
            Group(NiuLoc.tr(title), headerIcon = R.drawable.niu_nx_wind, headerTint = Blue) {
                val selected = version == groupVersion
                NiuPresetRow(
                    icon = R.drawable.niu_nx_wind,
                    iconTint = Blue,
                    label = NiuLoc.template("蓝牙 {1}", groupVersion),
                    subtitle = if (selected) {
                        NiuLoc.template("当前预设：{1}", deviceName ?: NiuLoc.tr("未选择"))
                    } else "",
                    rawLabel = true,
                    rawSubtitle = true,
                    selected = selected,
                    enabled = editable,
                    onClick = {
                        if (!selected) update(nextVersion = groupVersion)
                    },
                )
                if (selected) {
                    Rule()
                    Column(
                        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Text("投屏协议", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                        NiuSegmentedPillBar(
                            labels = NiuBleTransferMode.entries.map {
                                val title = NiuLoc.tr(it.title)
                                title to title
                            },
                            selectedIndex = NiuBleTransferMode.entries.indexOf(mode),
                            enabled = editable,
                        ) { index ->
                            val nextMode = NiuBleTransferMode.entries.getOrNull(index) ?: return@NiuSegmentedPillBar
                            if (nextMode != mode) update(nextMode = nextMode)
                        }
                    }
                    Rule()
                    Setting(
                        SettingsSymbols.Antenna,
                        Blue,
                        "设备名称",
                        deviceName ?: NiuLoc.tr("未选择"),
                        rawDetail = true,
                        enabled = editable,
                        trailing = {
                            RawText(NiuLoc.tr("编辑蓝牙") + " ›", color = MaterialTheme.colorScheme.primary)
                        },
                        onClick = onOpenManagement,
                    )
                }
            }
        }
    }

    private fun niuPresetIcon(model: InstrumentModel): Int = when (model) {
        InstrumentModel.NIU_NXT_HYPER -> R.drawable.niu_nxt_hyper
        InstrumentModel.NIU_NX_HYPER -> R.drawable.niu_nx_hyper
        InstrumentModel.NIU_OS_FIVE -> R.drawable.niu_nx_wind_pro
        InstrumentModel.NIU_NX_PRO_2025 -> R.drawable.niu_nx_pro
        InstrumentModel.NIU_FX_PRO_2025 -> R.drawable.niu_fx_pro
        InstrumentModel.NIU_NXT_MASTER_2025 -> R.drawable.niu_nxt_ultra
        InstrumentModel.NIU_FXT_ULTRA_2025 -> R.drawable.niu_fxt_ultra
        InstrumentModel.NIU_U3_2026 -> R.drawable.niu_u3_pro
        else -> R.drawable.niu_nxt_hyper
    }

    private fun niuPhotoModelIcon(photo: NiuPhotoModel): Int = when (photo) {
        NiuPhotoModel.WIND -> R.drawable.niu_nx_wind
        NiuPhotoModel.FX_WIND -> R.drawable.niu_fx_wind
        NiuPhotoModel.NX_WIND_PLUS -> R.drawable.niu_nx_wind_plus
        NiuPhotoModel.FX_WIND_PLUS -> R.drawable.niu_fx_wind_plus
        NiuPhotoModel.PLAY -> R.drawable.niu_nxt_play
        NiuPhotoModel.MT_SPORT_2026 -> R.drawable.niu_mt_sport
        NiuPhotoModel.NL_CITI_2025 -> R.drawable.niu_nl_citi
        NiuPhotoModel.NLT_CITI_2025 -> R.drawable.niu_nlt_citi
        NiuPhotoModel.NST_SPORT_2025 -> R.drawable.niu_nst_sport
        NiuPhotoModel.NST_CITI_2026 -> R.drawable.niu_nst_citi
        NiuPhotoModel.FS_CITI_2026 -> R.drawable.niu_fs_citi
        NiuPhotoModel.FXT_SPORT -> R.drawable.niu_fxt_sport
        NiuPhotoModel.NXT_SPORT -> R.drawable.niu_nxt_sport
        NiuPhotoModel.NXT2_CITI_2026 -> R.drawable.niu_nxt2
        NiuPhotoModel.NXT2_SPORT_2026 -> R.drawable.niu_nxt2_sport
        NiuPhotoModel.NX_MARATHON_2026 -> R.drawable.niu_nx_marathon
    }

    private fun niuPresetLabel(model: InstrumentModel) =
        model.title.removeSuffix("（实验）").replace(" 寸", "\u00A0寸")

    /** Settings-root summary only: hide trailing screen size while keeping years and list labels. */
    private fun niuPresetSummaryLabel(label: String): String {
        val suffixes = arrayOf(" 5 寸", " 4.3 寸", " 5\u00A0寸", " 4.3\u00A0寸")
        return suffixes.firstOrNull { label.endsWith(it) }?.let { label.removeSuffix(it) } ?: label
    }

    @OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
    @Composable
    private fun NiuPresetRow(
        icon: Int, label: String, subtitle: String, selected: Boolean, enabled: Boolean, onClick: () -> Unit,
        onLongClick: (() -> Unit)? = null, modifier: Modifier = Modifier,
        rawLabel: Boolean = false, rawSubtitle: Boolean = false,
        iconTint: androidx.compose.ui.graphics.Color? = null,
        onLongClickLabel: String = "分享、编辑名称或删除",
    ) {
        val colors = MaterialTheme.colorScheme
        Row(
            modifier.fillMaxWidth().combinedClickable(enabled = enabled, onClick = onClick,
                onLongClickLabel = if (onLongClick == null) null else NiuLoc.tr(onLongClickLabel), onLongClick = onLongClick)
                .heightIn(min = 56.dp).padding(horizontal = 14.dp, vertical = 10.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(painterResource(icon), null, Modifier.size(32.dp, 22.dp),
                tint = iconTint ?: colors.onSurfaceVariant)
            Column(Modifier.weight(1f)) {
                if (rawLabel) RawText(label, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium,
                    color = if (enabled) colors.onSurface else colors.onSurfaceVariant)
                else Text(label, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium,
                    color = if (enabled) colors.onSurface else colors.onSurfaceVariant)
                if (subtitle.isNotEmpty()) {
                    if (rawSubtitle) RawText(subtitle, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                    else Text(subtitle, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                }
            }
            if (selected) Icon(Icons.Outlined.Check, "当前选中",
                tint = if (enabled) colors.primary else colors.onSurfaceVariant)
            else Spacer(Modifier.size(24.dp))
        }
    }


    @Composable
    private fun HotspotChoice(service: ProjectionService, state: ProjectionState) {
        val model = state.model
        val ap = state.hotspot
        var gateway by remember(model, ap?.gateway) {
            mutableStateOf(service.instrumentGateway().ifBlank { ap?.gateway.orEmpty() })
        }
        var confirming by remember(model, ap) { mutableStateOf(false) }
        if (model.usesManualGateway) {
            androidx.compose.material3.OutlinedTextField(
                value = gateway, singleLine = true,
                onValueChange = { gateway = it.trim().take(15) },
                label = { Text("仪表热点网关 IPv4") },
                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp))
        }
        if (ap != null) {
            if (model.usesNamedAp && ap.ssid == null &&
                checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
                Setting(Icons.Outlined.Settings, Blue, "允许读取热点名称", subtitle = "需要精确位置权限和系统定位开关") {
                    instrumentHotspotPermission.launch(arrayOf(Manifest.permission.ACCESS_COARSE_LOCATION, Manifest.permission.ACCESS_FINE_LOCATION))
                }
            } else {
                Setting(Icons.Outlined.Share, Indigo, "使用当前热点", subtitle = ap.label, rawSubtitle = true, enabled = !model.usesManualGateway || gateway.isNotBlank()) {
                    confirming = true
                }
            }
            if (confirming) AlertDialog(
                onDismissRequest = { confirming = false },
                title = { Text("确认这是仪表热点？") },
                text = { RawText(ap.label + NiuLoc.tr("\n请确认手机已连接自己的仪表热点。连接后可能立即投屏，切勿选择家庭或办公网络。")) },
                confirmButton = { TextButton(onClick = {
                    confirming = false
                    service.connectInstrumentAp(ap, gateway)
                }) { Text("确认连接") } },
                dismissButton = { TextButton(onClick = { confirming = false }) { Text("取消") } })
        }
    }

    @Composable
    private fun Output(
        service: ProjectionService, state: ProjectionState, showPairing: () -> Unit,
        openNiuPresets: () -> Unit = {}, openNiuNetwork: () -> Unit = {}, openNiuVideo: () -> Unit = {},
        openNiuIndependent: () -> Unit = {},
        openDisplayArea: () -> Unit = {}, onOpenBle: () -> Unit = {},
    ) {
        if (state.model == InstrumentModel.NIU_BLE) {
            val prefs = remember(service) { service.getSharedPreferences("niu_photo", MODE_PRIVATE) }
            val blePrefs = remember(service) { service.getSharedPreferences("niu_ble_presets", MODE_PRIVATE) }
            val model = selectedPhotoModel(prefs)
            val modelProtocol = NiuBlePresets.modelProtocolLabel(blePrefs, model)
            var modelOpen by remember { mutableStateOf(false) }
            val confirmModel = rememberNiuModelConfirmation()
            val chooseBluetoothModel = rememberBluetoothPhotoModelConfirmation(service, confirmModel)
            val prefix = model.name + "."
            var options by remember(prefs, model) {
                mutableStateOf(loadPhotoOptions(prefs, model))
            }
            val snapshotPrefs = remember(service) { NiuProfileSnapshotCodec.prefs(service) }
            var snapshotGeneration by remember(model) { mutableStateOf(0) }
            var snapshotNotice by remember(model) { mutableStateOf<String?>(null) }
            var snapshotConfirm by remember(model) { mutableStateOf<String?>(null) }
            val snapshotSaved = remember(model, snapshotGeneration) {
                NiuProfileSnapshotCodec.loadPhoto(snapshotPrefs, model) != null
            }
            val snapshotLocked = state.outputRunning || state.carLifeRunning || state.connecting
            if (modelOpen) AlertDialog(onDismissRequest = { modelOpen = false }, title = { Text("蓝牙车型预设") },
                text = { Column(Modifier.heightIn(max = 420.dp).verticalScroll(rememberScrollState())) {
                    val bleCustomPrefs = NiuBleCustomPresetStore.prefs(service)
                    val bleCustom = NiuBleCustomPresetStore.load(bleCustomPrefs)
                    val selectedCustomDigest = NiuBlePresets.selected(blePrefs)?.digest
                    NiuPhotoModel.entries.forEach { item ->
                        val choice = loadPhotoOptions(prefs, item)
                        val protocolLabel = NiuBlePresets.modelProtocolLabel(blePrefs, item)
                        val associated = NiuBlePresets.associatedPresets(blePrefs, item)
                        val label = NiuLoc.tr(item.title) + " · " + protocolLabel +
                            (item.listVerificationText?.let { NiuLoc.tr(" · $it") } ?: "") +
                            (if (associated.isEmpty()) "" else " · " +
                                NiuLoc.template("关联设备：{1}", associated.joinToString(", ") { it.name }))
                        TextButton(onClick = {
                            modelOpen = false
                            val detail = protocolLabel + " · JPEG ${choice[NiuPhotoField.WIDTH]}×${choice[NiuPhotoField.HEIGHT]}" +
                                (item.listVerificationText?.let { " · $it" } ?: "")
                            chooseBluetoothModel(item, detail) {
                                NiuBleCustomPresetStore.clearActive(bleCustomPrefs)
                                blePresetRevision++
                                selectPhotoModel(prefs, item)
                                promptNiuSelectionVersionIfNeeded(service, item)
                                warnIfWifiOnly()
                            }
                        }) { RawText(label) }
                        bleCustom[item]?.let { custom ->
                            TextButton(onClick = {
                                modelOpen = false
                                val customModeTitle = NiuLoc.tr(
                                    niuBleEffectivePresetMode(
                                        service, selectedCustomDigest, item, custom, custom.version,
                                    ).title,
                                )
                                val detail = NiuLoc.template(
                                    "蓝牙 {1} · {2} · JPEG {3}×{4}",
                                    custom.version, customModeTitle,
                                    choice[NiuPhotoField.WIDTH], choice[NiuPhotoField.HEIGHT],
                                )
                                chooseBluetoothModel(item, detail) {
                                    NiuBleCustomPresetStore.activate(bleCustomPrefs, item)
                                    blePresetRevision++
                                    selectPhotoModel(prefs, item)
                                    promptNiuSelectionVersionIfNeeded(service, item)
                                    warnIfWifiOnly()
                                }
                            }) {
                                val customModeTitle = NiuLoc.tr(
                                    niuBleEffectivePresetMode(
                                        service, selectedCustomDigest, item, custom, custom.version,
                                    ).title,
                                )
                                RawText("  " + NiuLoc.template(
                                    "{1} · 蓝牙 {2} · {3}",
                                    niuBleCustomPresetDisplayName(custom), custom.version, customModeTitle,
                                ))
                            }
                        }
                    }
                } }, confirmButton = { TextButton(onClick = { modelOpen = false }) { Text("取消") } })
            var editor by remember { mutableStateOf<NiuPhotoField?>(null) }
            var axis by remember(model) { mutableStateOf<String?>(null) }
            var modelAdvancedOpen by remember(model) { mutableStateOf(false) }
            var transferEditorProtocol by remember { mutableStateOf<Int?>(null) }
            val transferPreset = remember(blePresetRevision) { NiuBlePresets.selected(service) }
            val transferEditable = !state.carLifeRunning && !state.outputRunning &&
                !state.connected && !state.connecting
            transferPreset?.digest?.let { digest ->
                transferEditorProtocol?.let { version ->
                    NiuBleDeviceTransferDialog(
                        digest = digest,
                        model = model,
                        initialProtocol = version,
                        liveProtocol = null,
                        connected = false,
                        onDismiss = { transferEditorProtocol = null },
                        onSaved = { blePresetRevision++ },
                    )
                }
            }
            val modelAdvancedProtocols = remember(model) {
                when (niuPhotoModelReferenceProtocol(model)) {
                    "20" -> listOf(20)
                    "21" -> listOf(21)
                    else -> listOf(20, 21)
                }
            }
            val observedModelProtocol = remember(blePresetRevision, blePrefs, model) {
                NiuBlePresets.selected(blePrefs)?.digest?.let {
                    NiuBlePresets.lastProtocol(service, it)
                }
            }
            val modelAdvancedInitialProtocol = remember(model, modelAdvancedProtocols, observedModelProtocol) {
                niuPhotoModelDefaultBleVersion(model, observedModelProtocol)
                    .takeIf { it in modelAdvancedProtocols }
                    ?: modelAdvancedProtocols.first()
            }
            if (modelAdvancedOpen) {
                NiuBleModelAdvancedDialog(
                    model = model,
                    protocols = modelAdvancedProtocols,
                    initialProtocol = modelAdvancedInitialProtocol,
                    onDismiss = { modelAdvancedOpen = false },
                    onSave = { protocolVersion, config ->
                        if (NiuBleTransferConfigStore.saveModel(
                                blePrefs, model, protocolVersion, config,
                            )
                        ) {
                            blePresetRevision++
                        }
                        modelAdvancedOpen = false
                    },
                )
            }
            axis?.let { key ->
                val horizontal = key == "aspectX"
                AlertDialog(onDismissRequest = { axis = null },
                    title = { Text(if (horizontal) "水平微调" else "垂直微调") },
                    text = { Column(Modifier.heightIn(max = 340.dp).verticalScroll(rememberScrollState())) {
                        for (value in 50..150 step 5) {
                            TextButton(onClick = {
                                val aspect = options.compensation
                                options = options.copy(compensation = if (horizontal) aspect.copy(horizontalPercent = value)
                                    else aspect.copy(verticalPercent = value))
                                prefs.edit().putInt(prefix + key, value).apply()
                                axis = null
                            }) { Text(if (value == 100) "100%（自动）" else "$value%") }
                        }
                    } }, confirmButton = { TextButton(onClick = { axis = null }) { Text("取消") } })
            }
            Group("蓝牙输出设置") { ModelSelector(service, state) }
            Group("小牛蓝牙投屏", headerIcon = R.drawable.niu_nx_wind_pro) {
                val modelCapability = NiuLoc.tr(when {
                    model.showsVerificationBadge -> "蓝牙图片导航 · 未验证"
                    model.isWind -> "蓝牙图片导航 · 非 Pro 版"
                    model == NiuPhotoModel.MT_SPORT_2026 || model == NiuPhotoModel.NST_SPORT_2025 -> "蓝牙图片导航 · 已验证"
                    model == NiuPhotoModel.NLT_CITI_2025 -> "蓝牙图片导航"
                    else -> "蓝牙图片导航"
                })
                Setting(SettingsSymbols.Cube, Blue, "车型预设",
                    NiuBleCustomPresetStore.activeForModel(service, model)
                        ?.let(::niuBleCustomPresetDisplayName) ?: model.title,
                    subtitle = modelProtocol + " · " + modelCapability,
                    rawSubtitle = true,
                    rawDetail = NiuBleCustomPresetStore.activeForModel(service, model) != null,
                    enabled = !state.carLifeRunning && !state.outputRunning &&
                        !state.connected && !state.connecting) { modelOpen = true }
                Rule()
                Setting(SettingsSymbols.Sliders, Blue, "高级蓝牙参数", "按车型保存",
                    subtitle = "按车型和蓝牙协议保存；设备未单独覆盖时使用车型默认。",
                    enabled = !state.carLifeRunning && !state.outputRunning &&
                        !state.connected && !state.connecting) { modelAdvancedOpen = true }
                Rule()
                val aspect = options.compensation
                Setting(SettingsSymbols.Photo, Blue, "画面比例补偿", chevron = false,
                    subtitle = "按实际视频比例自动校正，保留四角并模糊填边。微调 100% 表示保持自动校正结果，下次启动生效。",
                    trailing = {
                        Switch(aspect.enabled, onCheckedChange = { enabled ->
                            options = options.copy(compensation = aspect.copy(enabled = enabled))
                            prefs.edit().putBoolean(prefix + "aspectEnabled", enabled).apply()
                        })
                    })
                if (aspect.enabled) {
                    Rule()
                    Setting(SettingsSymbols.Photo, Blue, "水平微调", aspect.horizontalPercent.toString() + "%") { axis = "aspectX" }
                    Rule()
                    Setting(SettingsSymbols.Photo, Blue, "垂直微调", aspect.verticalPercent.toString() + "%") { axis = "aspectY" }
                } else {
                    Rule()
                    Setting(SettingsSymbols.Photo, Blue, "拉伸铺满", chevron = false,
                        subtitle = "仅在 CarLife 比例与仪表不同时生效。关闭后等比显示，边缘用模糊背景填充。",
                        trailing = {
                            Switch(options.stretchVideo, onCheckedChange = { enabled ->
                                options = options.copy(stretchVideo = enabled)
                                prefs.edit().putBoolean(prefix + "stretchVideo", enabled).apply()
                            })
                        })
                }
                Rule()
                Setting(SettingsSymbols.Photo, Blue, "高清图片", if (options.hdNavigation) "开" else "关",
                    chevron = false) {
                    options = options.copy(hdNavigation = !options.hdNavigation)
                    prefs.edit().putBoolean(prefix + "hdNavigation", options.hdNavigation).apply()
                }
                Rule()
                Setting(SettingsSymbols.Speedometer, Green, "按片数调整间隔", if (options.adaptive) "开" else "关",
                    subtitle = "7–8 片增加 100 ms，超过 8 片增加 200 ms。", chevron = false) {
                    options = options.copy(adaptive = !options.adaptive)
                    prefs.edit().putBoolean(prefix + "adaptive", options.adaptive).apply()
                }
                Rule()
                Setting(SettingsSymbols.Speedometer, Green, "自适应传输", if (options.adaptiveTransfer) "开" else "关",
                    subtitle = "按确认耗时、补发与实际字节动态调整后续质量、间隔和单图目标（1024 字节至用户上限），连续健康后逐步恢复；首图、单图和强制刷新保持原设。", chevron = false) {
                    options = options.copy(adaptiveTransfer = !options.adaptiveTransfer)
                    prefs.edit().putBoolean(prefix + "adaptiveTransfer", options.adaptiveTransfer).apply()
                }
                Rule()
                Setting(SettingsSymbols.ShieldCheck, Green, "有限自动重连", if (options.autoReconnect) "开" else "关",
                    subtitle = "连续发送意外断连时仅重连原绑定仪表并重新授权，有限退避；不自动续开屏幕录制。", chevron = false) {
                    options = options.copy(autoReconnect = !options.autoReconnect)
                    prefs.edit().putBoolean(prefix + "autoReconnect", options.autoReconnect).apply()
                }
                Rule()
                Setting(SettingsSymbols.SkipNext, Green, "跳过相同画面", if (options.skipSame) "开" else "关", chevron = false) {
                    options = options.copy(skipSame = !options.skipSame)
                    prefs.edit().putBoolean(prefix + "skipSame", options.skipSame).apply()
                }
            }
            Group("投屏配置") {
                if (transferPreset == null) {
                    Text(
                        "请先在「蓝牙预设」选择或保存蓝牙设备，再调整蓝牙 20/21 投屏配置。",
                        Modifier.padding(horizontal = 16.dp, vertical = 6.dp),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                } else {
                    val digest = transferPreset.digest
                    listOf(20, 21).forEachIndexed { index, version ->
                        if (index > 0) Rule()
                        val config = remember(digest, model, version, blePresetRevision) {
                            NiuBleTransferConfigStore.load(service, digest, model, version)
                        }
                        val decision = remember(config, model, version) {
                            niuBleResolveTransferStrategy(config, model, version)
                        }
                        val detail = if (config.mode == NiuBleTransferMode.AUTO) {
                            NiuLoc.template("自动 → {1}", NiuLoc.tr(decision.strategy.title))
                        } else {
                            NiuLoc.tr(decision.strategy.title)
                        }
                        Setting(SettingsSymbols.Antenna, Blue,
                            NiuLoc.template("蓝牙 {1}", version), detail,
                            enabled = transferEditable) {
                            transferEditorProtocol = version
                        }
                    }
                }
                Text(
                    "按当前蓝牙设备、车型和协议分别保存在本机；修改后下一次启动连续投屏或单张测试生效。",
                    Modifier.padding(horizontal = 16.dp, vertical = 6.dp),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            Group("图片与发送参数") {
                NiuPhotoField.entries.forEach { field ->
                    if (field != NiuPhotoField.WIDTH) Rule()
                    val icon = when (field) {
                        NiuPhotoField.WIDTH -> SettingsSymbols.Width
                        NiuPhotoField.HEIGHT -> SettingsSymbols.Height
                        NiuPhotoField.LIMIT -> SettingsSymbols.Photo
                        NiuPhotoField.FIRST, NiuPhotoField.NEXT -> SettingsSymbols.Sliders
                        NiuPhotoField.INTERVAL -> SettingsSymbols.Stopwatch
                        NiuPhotoField.PAYLOAD -> SettingsSymbols.Layers
                        NiuPhotoField.GROUP -> SettingsSymbols.ShieldCheck
                    }
                    val label = if (field == NiuPhotoField.LIMIT) "单图上限" else field.title
                    val detail = if (field == NiuPhotoField.LIMIT) "${options[field]} 字节"
                        else "${options[field]} ${field.unit}"
                    Setting(icon, Blue, label, detail, chevron = false) { editor = field }
                }
                Rule()
                Setting(SettingsSymbols.RotateCcw, Blue, "恢复当前车型默认值", "", chevron = false,
                    subtitle = if (model == NiuPhotoModel.PLAY) "JPEG 质量越低压缩越强。单图最多 9 KiB，超限自动降质。BLE 2.0 兼容模式按兼容时序写入，业务确认独立记录。" else "JPEG 质量越低压缩越强。单图最多 9 KiB，超限自动降质。分片受 MTU 限制，等待完整回执。") {
                    options = NiuPhotoOptions(model)
                    val edit = prefs.edit().remove(prefix + "adaptive").remove(prefix + "skipSame")
                        .remove(prefix + "hdNavigation").remove(prefix + "adaptiveTransfer").remove(prefix + "autoReconnect")
                        .remove(prefix + "stretchVideo")
                        .remove(prefix + "aspectEnabled").remove(prefix + "aspectX").remove(prefix + "aspectY")
                    if (model == NiuPhotoModel.WIND) edit.remove("fast")
                    NiuPhotoField.entries.forEach { edit.remove(prefix + it.name) }
                    edit.apply()
                }
            }
            Group("实测参数快照") {
                Text(
                    "仅确认当前车型已在实车正常出图后保存本机蓝牙图片发送与自适应参数快照；不含设备标识或凭据，不跨车型覆盖。恢复时保留当前连接与设备，运行中不可修改。",
                    Modifier.padding(horizontal = 16.dp, vertical = 6.dp),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                snapshotNotice?.let {
                    Text(it, Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.primary)
                }
                Row(Modifier.padding(horizontal = 8.dp), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    TextButton(enabled = !snapshotLocked, onClick = { snapshotConfirm = "save" }) { Text("保存实测参数") }
                    TextButton(enabled = !snapshotLocked && snapshotSaved, onClick = { snapshotConfirm = "restore" }) { Text("恢复实测参数") }
                    TextButton(enabled = !snapshotLocked && snapshotSaved, onClick = { snapshotConfirm = "clear" }) { Text("清除实测参数") }
                }
            }
            snapshotConfirm?.let { action ->
                val title = when (action) {
                    "save" -> "保存蓝牙实测参数"
                    "restore" -> "恢复蓝牙实测参数"
                    else -> "清除蓝牙实测参数"
                }
                val message = when (action) {
                    "save" -> "确认当前车型已在实车正常出图后再保存？不包含设备标识或凭据。"
                    "restore" -> "将用本机快照替换当前车型的蓝牙图片发送与自适应参数，保留当前连接与设备。"
                    else -> "仅删除当前车型的本机蓝牙实测参数快照，不影响当前设置与恢复默认。"
                }
                AlertDialog(
                    onDismissRequest = { snapshotConfirm = null },
                    title = { Text(title) },
                    text = { Text(message) },
                    confirmButton = {
                        TextButton(onClick = {
                            snapshotConfirm = null
                            when (action) {
                                "save" -> {
                                    val ok = NiuProfileSnapshotCodec.savePhoto(snapshotPrefs, model, options)
                                    snapshotNotice = if (ok) "已保存当前车型的蓝牙实测参数快照" else "保存失败：参数超出边界"
                                    snapshotGeneration++
                                }
                                "restore" -> {
                                    val restored = NiuProfileSnapshotCodec.loadPhoto(snapshotPrefs, model)
                                    if (restored == null) {
                                        snapshotNotice = "恢复失败：快照不存在、已损坏或不属于当前车型"
                                    } else {
                                        options = restored
                                        val edit = prefs.edit()
                                        NiuPhotoField.entries.forEach { edit.putInt(prefix + it.name, restored[it]) }
                                        edit.putBoolean(prefix + "skipSame", restored.skipSame)
                                            .putBoolean(prefix + "adaptive", restored.adaptive)
                                            .putBoolean(prefix + "adaptiveTransfer", restored.adaptiveTransfer)
                                            .putBoolean(prefix + "hdNavigation", restored.hdNavigation)
                                            .putBoolean(prefix + "autoReconnect", restored.autoReconnect)
                                            .putBoolean(prefix + "stretchVideo", restored.stretchVideo)
                                            .putBoolean(prefix + "aspectEnabled", restored.compensation.enabled)
                                            .putInt(prefix + "aspectX", restored.compensation.horizontalPercent)
                                            .putInt(prefix + "aspectY", restored.compensation.verticalPercent)
                                            .apply()
                                        snapshotNotice = "已恢复当前车型的蓝牙实测参数，保留当前连接与设备"
                                    }
                                }
                                else -> {
                                    NiuProfileSnapshotCodec.clearPhoto(snapshotPrefs, model)
                                    snapshotNotice = "已清除当前车型的蓝牙实测参数快照"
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
            var testing by remember { mutableStateOf(false) }
            Group {
                Setting(SettingsSymbols.Photo, Blue, "测试发送一张图片", "",
                    subtitle = "左右滑动切换品牌图、模拟导航和 RGB 三色图。请停车后操作，无需启动 CarLife。") { if (!warnIfWifiOnly()) testing = true }
            }
            if (testing) NiuBleSection(diagnostics = service.niuBleLog, onLog = service::record,
                photoOptions = options, homeDismiss = { testing = false }, singleTest = true)
            editor?.let { field ->
                var text by remember(field) { mutableStateOf(options[field].toString()) }
                val number = text.toIntOrNull()?.takeIf { it in field.range }
                AlertDialog(onDismissRequest = { editor = null }, title = { Text(field.title) }, text = {
                    Column {
                        androidx.compose.material3.OutlinedTextField(
                            value = text, onValueChange = { if (it.length <= 6 && it.all(Char::isDigit)) text = it },
                            suffix = { Text(field.unit) }, singleLine = true, isError = number == null,
                            keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(
                                keyboardType = androidx.compose.ui.text.input.KeyboardType.Number))
                        Text("范围 ${field.range.first}–${field.range.last} · 默认 ${model.initial(field)} ${field.unit}")
                        if (field == NiuPhotoField.LIMIT) {
                            Text("这是每张 JPEG 的上限，超限会自动降低质量。")
                            Row {
                                NiuPhotoModel.sizePresets.forEach { bytes ->
                                    TextButton(onClick = { text = bytes.toString() }) { Text("${bytes / 1024} KiB") }
                                }
                            }
                            TextButton(onClick = { text = model.initial(field).toString() }) {
                                Text("恢复车型默认值 · ${model.initial(field)} 字节")
                            }
                        }
                        if (field == NiuPhotoField.INTERVAL) {
                            TextButton(onClick = { text = "0" }) { Text("0 ms · 收到回执后继续") }
                        }
                    }
                }, confirmButton = {
                    TextButton(enabled = number != null, onClick = {
                        if (number != null) {
                            options = options.copy(values = options.values + (field to number))
                            prefs.edit().putInt(prefix + field.name, number).apply()
                            editor = null
                        }
                    }) { Text("保存") }
                }, dismissButton = { TextButton(onClick = { editor = null }) { Text("取消") } })
            }
            return
        }
        if (!state.model.usesNiu) {
            StandardOutput(service, state, showPairing)
            return
        }
        var readingInstrumentQr by remember(state.model) { mutableStateOf(false) }
        if (readingInstrumentQr) InstrumentQrDialog { readingInstrumentQr = false }
        val independent by service.niuIndependentState.collectAsState()
        val niu = if (state.model.usesNiu) service.niuSettings(state.model) else null
        val niuP2p = niu?.connectionMode == NiuConnectionMode.WIFI_DIRECT_P2P
        val joinId = niu?.let { niuJoinKey(state.model, it.connectionMode) }
        val independentActive = independent.running || independent.pending
        LaunchedEffect(state.model, resumed, state.connected, state.connecting) {
            if (resumed && !state.connected && !state.connecting) service.inspectConnections()
        }
        Group(state.model.settingsTitle) {

            ModelSelector(service, state)
            if (state.model.usesNiu && niu != null) {
                Rule()
                val presetSsid = if (niu.connectionMode == NiuConnectionMode.PHONE_HOTSPOT) {
                    service.niuPhoneHotspotDisplayProfile(state.model)?.name
                } else {
                    remember(state.niuPresetRevision, joinId) {
                        joinId?.let { id -> runCatching { service.niuJoinStore.read(id)?.name }.getOrNull() }
                    }
                }
                val presetLabel = niuUiWifiPresetLabel(niu, presetSsid)
                Setting(SettingsSymbols.Router, IconGreen, "Wi-Fi 预设",
                    presetLabel,
                    enabled = !state.connecting && !independentActive, rawDetail = true) {
                    openNiuNetwork()
                }
                Rule()
                Setting(SettingsSymbols.Qr, IconIndigo, "仪表二维码") { readingInstrumentQr = true }
                if (!state.connected && !state.connecting) {
                    if (!niuP2p) {
                        val modeHint = when (niu.connectionMode) {
                            NiuConnectionMode.PHONE_HOTSPOT ->
                                "在 Wi-Fi 预设中选择应用临时热点或系统热点。开始投屏时通过已授权蓝牙自动配网。"
                            else -> if (niu.dashboardCompatibility)
                                "兼容 Wi-Fi 将通过已授权蓝牙开启仪表热点。绑定仪表 Wi-Fi 后，开始投屏时会自动请求加入。"
                            else "请在系统设置中连接仪表 Wi-Fi。仪表 IP 留空时使用当前网关，无需蓝牙配网。"
                        }
                        Text(modeHint,
                            Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                        if (state.model.supportsAp) {
                            Rule()
                            Setting(SettingsSymbols.Router, IconGreen, "连接：${niu.connectionTitle}") {
                                if (state.model.usesNamedAp &&
                                    checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
                                    instrumentHotspotPermission.launch(arrayOf(Manifest.permission.ACCESS_COARSE_LOCATION, Manifest.permission.ACCESS_FINE_LOCATION))
                                } else service.connectInstrumentAp()
                            }
                        }
                    } else {
                        Rule()
                        Setting(Icons.Outlined.Search, Blue, "扫描仪表", onClick = ::scan)
                        Rule()
                        Setting(Icons.Outlined.Settings, Gray, "显示全部 P2P 设备", trailing = {
                            Switch(state.showAllP2pDevices, onCheckedChange = service::setShowAllP2pDevices)
                        })
                        if (state.showAllP2pDevices || niuP2p) {
                            Text("请核对设备名称和 MAC 地址，再选择与当前输出型号对应的仪表；不会自动连接或猜测设备。",
                                Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        if (wifiPermissionDenied) {
                            Text("请在应用权限中允许附近 Wi-Fi 设备或精确位置，然后重新扫描。",
                                Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                                color = MaterialTheme.colorScheme.error)
                            TextButton(onClick = {
                                open("package:$packageName", android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                            }, modifier = Modifier.padding(horizontal = 8.dp)) { Text("打开应用权限设置") }
                        }
                        state.peers
                            .filter { niuP2p || state.model.matchesP2p(it.deviceName, state.showAllP2pDevices) }
                            .sortedBy { it.deviceName.orEmpty() }.forEach { device ->
                                Rule()
                                Setting(ImageVector.vectorResource(R.drawable.ic_output_screen), Indigo, device.deviceName.orEmpty(), device.deviceAddress.orEmpty(), rawLabel = true, rawDetail = true) {
                                    service.connect(device)
                                }
                            }
                    }
                }
                Rule()
                Setting(Icons.Outlined.CheckCircle, Blue, state.connection)
                if (state.connected || state.connecting) {
                    Rule()
                    Setting(Icons.Outlined.Close, Red, "断开仪表", onClick = service::disconnect)
                }
            }
        }
        if (state.model.usesNiu && niu != null) {
            Group {
                Setting(SettingsSymbols.Cube, Blue, "车型预设", if (state.needsNiuModelSelection) "未选择" else state.niuActiveCustomPresetName ?: niuPresetLabel(state.model),
                    enabled = !state.carLifeRunning && !state.outputRunning && !state.connected && !state.connecting && !independentActive,
                    rawDetail = !state.needsNiuModelSelection && state.niuActiveCustomPresetName != null) {
                    openNiuPresets()
                }
                Rule()
                Setting(
                    SettingsSymbols.Monitor,
                    if (independentActive) Orange else IconTeal,
                    "小牛独立投屏",
                    "${independent.mode.title} · " + when {
                        independent.pending -> "等待 Wi-Fi 入网/路由"
                        independent.running -> "运行中"
                        else -> independent.status.take(28)
                    },
                ) { openNiuIndependent() }
                Rule()
                Setting(SettingsSymbols.Sliders, Gray, "Wi-Fi 输出设置",
                    niuUiShortSummary(niu, state.model),
                    enabled = !state.connecting || independentActive) {
                    openNiuVideo()
                }
                Rule()
                Setting(SettingsSymbols.Monitor, IconTeal, "显示区域", enabled = !state.outputRunning) { openDisplayArea() }
            }
        }
        Group("连接测试与投屏") {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                if (state.model.supportsVehicleBle) InstrumentStatus(service, state, showPairing)
                if (independent.running || independent.pending) {
                    Text(
                        "小牛独立源：${independent.mode.title} · ${independent.status}",
                        Modifier.padding(vertical = 4.dp),
                        style = MaterialTheme.typography.bodyMedium,
                    )
                    if (independent.detail.isNotBlank()) {
                        Text(independent.detail,
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                } else {
                    state.outputFailure?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                    if (state.model.usesNiu) {
                        Text(state.output, style = MaterialTheme.typography.bodyMedium)
                    } else {
                        Text(when {
                            state.testPattern -> "观察仪表上的图案是否持续变化。测试结束后点「停止测试」，再启动 CarLife。"
                            state.outputRunning -> state.output
                            state.testFinished -> "测试已停止。若刚才能看到动态图案，现在可回首页启动本机 CarLife。若无画面，请核对车型与连接。"
                            !state.connected -> "先按上方步骤连接仪表。连接后可单独发送动态测试图，无需启动 CarLife。"
                            state.carLifeRunning -> "点「投送 CarLife」恢复仪表画面。要单独测试，请先停止 CarLife。"
                            else -> "先发送动态测试图，确认仪表图案持续变化，再停止测试并回首页启动 CarLife。"
                        }, style = MaterialTheme.typography.bodyMedium)
                    }
                }
            }
            Rule()
            if (independent.running || independent.pending) {
                Setting(
                    ImageVector.vectorResource(R.drawable.ic_stop_screen),
                    Red,
                    if (independent.pending) "取消等待独立源 Wi-Fi/路由" else "停止小牛独立源",
                ) { service.stopIndependentNiuSource() }
                Rule()
                Setting(SettingsSymbols.Sliders, Gray, "打开设置",
                    "切换来源、本机预览、导航/GPX 与重连说明") { openNiuIndependent() }
            } else if (state.testPattern) {
                Setting(ImageVector.vectorResource(R.drawable.ic_stop_screen), Red, "停止测试") { service.stopTest() }
            } else if (state.outputRunning) {
                Setting(ImageVector.vectorResource(R.drawable.ic_stop_screen), Red, "停止仪表投屏") { service.pauseOutput() }
            } else if (state.carLifeRunning) {
                Setting(Icons.Outlined.PlayArrow, Blue, "投送 CarLife", enabled = state.connected) {
                    service.resumeOutput(hasWifiPermission())
                }
            } else {
                Setting(ImageVector.vectorResource(R.drawable.ic_test_grid), Orange, "动态测试图", enabled = state.connected) { service.startOutput(true) }
            }
        }
        if (state.model.usesNiu) {
            Group("小牛投屏", headerIcon = R.drawable.niu_nxt_hyper) {
                Setting(SettingsSymbols.Refresh, Green, "刷新画面（不重连）",
                    "请求新关键帧，保持当前 TCP 连接",
                    enabled = state.outputRunning) { service.requestNiuRefresh() }
                Rule()
                Setting(SettingsSymbols.Bolt, Orange, "重连仪表（深度刷新）",
                    "重新查找当前 Wi-Fi、重新绑定 TCP，保留 CarLife 或测试图",
                    enabled = state.outputRunning) { service.reconnectNiuOutput() }
                Rule()
                NiuBleSection(
                    wifiOwner = service.niuWifiOwner,
                    showConnection = true,
                    diagnostics = service.niuBleLog,
                    onLog = service::record,
                    currentPreviewFrame = service::currentPreviewFrame,
                    requestFrames = service::requestNiuFrames,
                )
                if (state.niuLinkStage.isNotEmpty() || state.niuLastReply.isNotEmpty() ||
                    state.niuBleGateNotice.isNotEmpty()) {
                    Column(
                        Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        if (state.niuBleGateNotice.isNotEmpty()) {
                            RawText(NiuLoc.tr("BLE 占用核验：") + NiuLoc.tr(state.niuBleGateNotice),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.primary)
                        }
                        if (state.niuLinkStage.isNotEmpty()) {
                            RawText(NiuLoc.tr("小牛链路：") + NiuLoc.tr(state.niuLinkStage) + NiuLoc.tr("（画面是否显示无法由 App 证明）"),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        if (state.niuLastReply.isNotEmpty()) {
                            RawText(state.niuLastReply,
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                }
            }
        }
    }

    @Composable
    private fun StandardOutput(service: ProjectionService, state: ProjectionState, showPairing: () -> Unit) {
        Group { ModelSelector(service, state) }
        if (!state.model.isInstrument) {
            if (state.model == InstrumentModel.BROWSER) {
                Group("浏览器访问") {
                    Text("让接收设备连接本机热点，或让两台设备加入同一 Wi-Fi。启动 CarLife 后，用接收设备的浏览器打开首页显示的地址。", Modifier.padding(16.dp))
                    state.browserScreens.forEach { size ->
                        Rule()
                        Setting(Icons.Outlined.CheckCircle, Blue, "接收页尺寸", size)
                    }
                }
            }
            return
        }
        var readingInstrumentQr by remember(state.model) { mutableStateOf(false) }
        LaunchedEffect(state.model, state.imported, resumed, state.connected, state.connecting) {
            if (resumed && !state.connected && !state.connecting) service.inspectConnections()
        }
        if (readingInstrumentQr && (state.model.hasInstrumentQr || state.imported?.wifi?.qr == true)) InstrumentQrDialog { readingInstrumentQr = false }
        if (state.model.usesThinkerRide) ThinkerRideDashboard(service, state)
        if (!state.model.usesEasyConnBle || state.connected || state.connecting) Group("仪表连接") {
            if (state.connected || state.connecting) {
                Setting(Icons.Outlined.CheckCircle, if (state.connected) Green else Orange, state.connection)
            }
            if (!state.connected && (state.model.hasInstrumentQr || state.imported?.wifi?.qr == true)) {
                Setting(Icons.Outlined.Share, Indigo, "仪表二维码", subtitle = "扫码、从图片或文本读取配网信息") { readingInstrumentQr = true }
            }
            if (!state.connected && state.model == InstrumentModel.ZONGSHEN_RC401) {
                var address by remember { mutableStateOf("") }
                androidx.compose.material3.OutlinedTextField(
                    value = address, singleLine = true,
                    onValueChange = { address = it.trim().take(15) },
                    label = { Text("热点设备列表中的仪表 IPv4 地址") },
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp))
                Setting(Icons.Outlined.Share, Indigo, "使用本机热点连接仪表", enabled = address.isNotBlank()) {
                    service.connectRc401(address)
                }
            } else if (!state.connected && !state.connecting && (state.model.supportsPeer || state.model.supportsAp)) {
                if (state.model == InstrumentModel.LIKEMOTO) {
                    val rememberedPeer = service.rememberedPeer(state.model)
                    if (rememberedPeer != null && state.model.matches(rememberedPeer.name())) {
                        Setting(Icons.Outlined.Refresh, Blue, "重连 ${rememberedPeer.name()}",
                            subtitle = "已记住的 P2P 仪表") {
                            service.connectRememberedPeer()
                        }
                        Rule()
                    }
                }
                if (state.model.supportsPeer) {
                    Setting(Icons.Outlined.Search, Blue, "扫描 P2P 仪表", onClick = ::scan)
                    val current = state.existingPeer
                    if (current != null) {
                        Rule()
                        Setting(Icons.Outlined.CheckCircle, Green, current.name(), "已连接", rawLabel = true,
                            subtitle = if (!state.model.matchesP2p(current.name(), state.showAllP2pDevices)) "与当前车型不匹配" else null,
                            enabled = state.model.matchesP2p(current.name(), state.showAllP2pDevices)) {
                            service.reusePeer(current)
                        }
                    }
                    val available = state.peers.filter {
                        !it.deviceAddress.equals(current?.mac(), true) &&
                            state.model.matchesP2p(it.deviceName, state.showAllP2pDevices)
                    }.distinctBy { it.deviceAddress }.sortedBy { it.deviceName.orEmpty() }
                    available.forEach { device ->
                        Rule()
                        Setting(ImageVector.vectorResource(R.drawable.ic_output_screen), Indigo,
                            device.deviceName.orEmpty().ifBlank { "未命名设备" }, subtitle = device.deviceAddress,
                            rawLabel = device.deviceName.orEmpty().isNotBlank(), rawSubtitle = true) {
                            service.connect(device)
                        }
                    }
                    if (current == null && available.isEmpty() && state.connection !in listOf("", "仪表未连接")) {
                        Hint(if (state.connection == "已完成搜索") "未找到匹配的仪表，可开启下方开关查看其他设备。" else state.connection)
                    }
                    Rule()
                    Setting(Icons.Outlined.Settings, Gray, "显示全部 P2P 设备", trailing = {
                        Switch(state.showAllP2pDevices, onCheckedChange = service::setShowAllP2pDevices)
                    })
                    if (wifiPermissionDenied) {
                        Text("请在应用权限中允许附近 Wi-Fi 设备或精确位置，然后重新扫描。",
                            Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                            color = MaterialTheme.colorScheme.error)
                        TextButton(onClick = {
                            open("package:$packageName", android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                        }, modifier = Modifier.padding(horizontal = 8.dp)) { Text("打开应用权限设置") }
                    }
                }
                if (state.model.supportsAp && (state.imported == null || state.imported.rules != null)) {
                    Rule()
                    ApScan(service, state)
                }
            }
            if (state.connected || state.connecting) {
                Rule()
                Setting(Icons.Outlined.Close, Red, "断开仪表", onClick = service::disconnect)
            }
        }
        if (state.model.usesEasyConnBle) EasyConnBleDashboard(service, state)
        if (state.connected || state.testPattern || state.outputRunning) Group("投屏与测试") {
            state.outputFailure?.let { Hint(it) }
            if (state.model.supportsVehicleBle && state.outputRunning) {
                Column(Modifier.padding(horizontal = 16.dp, vertical = 8.dp)) {
                    InstrumentStatus(service, state, showPairing)
                }
            }
            if (state.testPattern) {
                Setting(ImageVector.vectorResource(R.drawable.ic_stop_screen), Red, "停止测试") { service.stopTest() }
            } else if (state.outputRunning) {
                Setting(ImageVector.vectorResource(R.drawable.ic_stop_screen), Red, "停止仪表投屏") { service.pauseOutput() }
            } else if (state.carLifeRunning) {
                Setting(Icons.Outlined.PlayArrow, Blue, "投送 CarLife", enabled = state.connected) {
                    service.resumeOutput(hasWifiPermission())
                }
            } else {
                Setting(ImageVector.vectorResource(R.drawable.ic_test_grid), Orange, "动态测试图", subtitle = "无需启动 CarLife，检查仪表能否出画", enabled = state.connected) { service.startOutput(true) }
            }
        }
        if (state.model == InstrumentModel.HONDA_NS125LA && state.outputRunning) Group {
            Setting(Icons.Outlined.Refresh, Blue, "恢复仪表投屏页", onClick = service::restoreDashboard)
        }
        val profile = state.model.profile
        if (profile?.isZeeho() == true || profile?.easyConn() == true || state.model == InstrumentModel.TAILING) Group("仪表控制") {
            if (profile?.isZeeho() == true) {
                InputOption(service, state.model, "instrument_buttons", "车把方向与媒体键")
                Rule()
            }
            InputOption(service, state.model, "instrument_touch", "仪表触控回传")
        }
        Group("帮助") {
            var expanded by remember(state.model) { mutableStateOf(false) }
            val method = if (state.imported != null && state.imported.rules == null) "P2P 直连" else state.model.connectionMethod
            Setting(Icons.AutoMirrored.Outlined.List, Blue, "连接说明", method,
                selector = true) { expanded = !expanded }
            if (expanded) Hint(when {
                state.imported == null -> state.model.setup
                state.imported.rules == null -> NiuLoc.tr("连接九号 P2P 仪表，组主地址需为 ") + state.imported.address
                else -> state.model.setup + NiuLoc.tr(" 目标地址为 ") + state.imported.address
            })
            if (state.model.supportsVehicleBle && !state.outputRunning) {
                Rule()
                Setting(Icons.Outlined.Share, Blue, "九号车辆配对", subtitle = "连接后没有画面时使用", onClick = showPairing)
            }
        }
    }

    @Composable
    private fun HandlebarOptions(service: ProjectionService, state: ProjectionState) {
        val model = state.model
        val preset = state.niuActiveCustomPresetId
        val ble = model == InstrumentModel.NIU_BLE
        var volume by remember(model, state.imported) { mutableStateOf(service.inputEnabled("volume_keys")) }
        var mapping by remember(model, state.imported) { mutableStateOf(service.barMapping) }
        var wheel by remember(model, preset, state.niuPresetRevision) {
            mutableStateOf(if (model.usesNiu) service.niuSettings(model) else null)
        }
        var bleWheel by remember(model, state.niuPresetRevision) {
            mutableStateOf(if (ble) NiuBleWheelSettingsStore.load(service) else null)
        }
        fun save(next: NiuSettings) {
            if (service.saveWheelControls(model, preset, next)) wheel = next
        }
        fun saveBle(next: NiuBleWheelSettings) {
            NiuBleWheelSettingsStore.save(service, next)
            bleWheel = next
        }
        val config = wheel
        val bleConfig = bleWheel
        val wheelAvailable = config != null || bleConfig != null
        val wheelEnabled = if (ble) bleConfig?.wheelZoomEnabled == true else config?.wheelZoomEnabled == true
        val wheelInvert = if (ble) bleConfig?.wheelInvert == true else config?.wheelInvert == true
        val wheelCompatibility = !ble && model == InstrumentModel.NIU_NXT_HYPER &&
            config?.wheelCompatibilityEnabled == true
        fun setWheelEnabled(enabled: Boolean) {
            if (ble) saveBle((bleConfig ?: NiuBleWheelSettings()).copy(wheelZoomEnabled = enabled))
            else config?.let { save(it.copy(wheelZoomEnabled = enabled)) }
        }
        fun setWheelInvert(inverted: Boolean) {
            if (ble) saveBle((bleConfig ?: NiuBleWheelSettings()).copy(wheelInvert = inverted))
            else config?.let { save(it.copy(wheelInvert = inverted)) }
        }
        fun setWheelCompatibility(enabled: Boolean) {
            if (!ble && model == InstrumentModel.NIU_NXT_HYPER) {
                config?.let { save(it.copy(wheelCompatibilityEnabled = enabled)) }
            }
        }
        val active = wheelEnabled
        val custom = mapping == BarMapping.CUSTOM
        val blePhotoModel = selectedPhotoModel(service.getSharedPreferences("niu_photo", MODE_PRIVATE))
        val bleCustom = if (ble) {
            NiuBleCustomPresetStore.activeForModel(service.applicationContext, blePhotoModel)
        } else null
        val groupTitle = state.niuActiveCustomPresetName ?: bleCustom?.let(::niuBleCustomPresetDisplayName)
            ?: state.imported?.name ?: model.title
        Group(groupTitle, rawTitle = state.niuActiveCustomPresetName != null || bleCustom != null || state.imported != null) {
            if (wheelAvailable) {
                Setting(SettingsSymbols.Gamepad, IconPurple, "小牛魔术轮", trailing = {
                    Switch(wheelEnabled, { setWheelEnabled(it) })
                })
                if (!ble && model == InstrumentModel.NIU_NXT_HYPER) {
                    Rule()
                    Setting(SettingsSymbols.Repeat, IconPurple, "兼容模式（NXT 2024）", enabled = active, trailing = {
                        Switch(wheelCompatibility, { setWheelCompatibility(it) }, enabled = active)
                    })
                }
                Rule()
                Setting(SettingsSymbols.DoubleArrow, IconPurple, "旋钮方向反转", enabled = active, trailing = {
                    Switch(wheelInvert, { setWheelInvert(it) }, enabled = active)
                })
                Rule()
                if (active && !custom) {
                    WheelDoubleRows()
                    Rule()
                }
            }
            Setting(SettingsSymbols.Speaker, Blue, "音量键控制", trailing = {
                Switch(volume, { volume = it; service.setInputEnabled("volume_keys", it) })
            })
            Rule()
            BarChoice(SettingsSymbols.Gamepad, Blue, "按键映射", mapping.title,
                BarMapping.entries.map { it.title }) {
                mapping = BarMapping.entries[it]
                service.barMapping = mapping
            }
            if (active) {
                var zoom by remember(model, state.imported) { mutableStateOf(service.wheelMapZoomEnabled) }
                Rule()
                Setting(SettingsSymbols.Compass, IconPurple, "独立地图缩放控制", trailing = {
                    Switch(zoom, { zoom = it; service.wheelMapZoomEnabled = it })
                })
            }
        }
        if (active) {
            Hint(if (ble) {
                NiuLoc.tr("魔术轮只复用当前蓝牙图片连接的真实通知，不新建蓝牙连接、不写入车辆。独立地图按方向缩放；CarLife 画面按下方映射发送。双击旋钮固定为下一首，不提供映射。")
            } else {
                "双击旋钮固定为下一首，不提供映射。关闭独立地图缩放控制后，仍可用屏幕按钮缩放。"
            })
        }
        if (!ble && model == InstrumentModel.NIU_NXT_HYPER && wheelAvailable) {
            Hint("兼容模式（NXT 2024）仅处理 NXT Hyper 仪表 Wi-Fi 辅助连接在 v20 下的两种实验性魔术轮通知，默认开启且需同时开启小牛魔术轮；未验证双击，不学习或校准。")
        }
        if (wheelAvailable) {
            NiuWheelCapturePanel(onLog = service::record)
        }
        if (custom && active) {
            Group("自定义旋钮") {
                HandlebarActionRow(service, state, BarGesture.PLUS, rotary = true, inverted = wheelInvert)
                Rule()
                HandlebarActionRow(service, state, BarGesture.MINUS, rotary = true, inverted = wheelInvert)
                Rule()
                HandlebarActionRow(service, state, BarGesture.DOUBLE_PLUS, rotary = true, inverted = wheelInvert)
                Rule()
                HandlebarActionRow(service, state, BarGesture.DOUBLE_MINUS, rotary = true, inverted = wheelInvert)
                Rule()
                WheelDoubleRows()
            }
            Hint("旋钮方向反转只交换旋转动作，不影响固定为下一首的双击。顺时针/逆时针旋钮两次默认分别为选择和返回，可改为其他动作；仅在短时间恰好连续两次同方向旋转时触发，连续多圈、长时间停顿或正反混转不会触发。")
        }
        if (custom && volume) {
            Group("自定义音量键") {
                BarGesture.entries.forEachIndexed { index, gesture ->
                    if (index > 0) Rule()
                    HandlebarActionRow(service, state, gesture)
                }
            }
            Hint("双击设为不映射时，对应的单击立即执行。")
        }
        if (volume) Hint("仅在本应用前台投屏时接管音量键。部分车联组件不响应硬键。")
    }

    @Composable
    private fun WheelDoubleRows() {
        Setting(SettingsSymbols.DoublePlus, IconPurple, "双击旋钮", "下一首", enabled = false)
    }

    @Composable
    private fun BarChoice(icon: ImageVector, color: UiColor, label: String, detail: String,
                          options: List<String>, select: (Int) -> Unit) {
        var open by remember { mutableStateOf(false) }
        Box {
            Setting(icon, color, label, detail, selector = true) { open = true }
            DropdownMenu(open, { open = false }) {
                options.forEachIndexed { index, title ->
                    DropdownMenuItem(text = { Text(title) }, onClick = { open = false; select(index) })
                }
            }
        }
    }

    @Composable
    private fun HandlebarActionRow(service: ProjectionService, state: ProjectionState, gesture: BarGesture,
                                   rotary: Boolean = false, inverted: Boolean = false) {
        val doubleGesture = gesture == BarGesture.DOUBLE_PLUS || gesture == BarGesture.DOUBLE_MINUS
        val clockwise = (gesture == BarGesture.PLUS || gesture == BarGesture.DOUBLE_PLUS) != inverted
        val label = when {
            !rotary -> gesture.title
            doubleGesture -> if (clockwise) "顺时针旋钮两次" else "逆时针旋钮两次"
            clockwise -> "顺时针旋钮"
            else -> "逆时针旋钮"
        }
        val icon = when {
            rotary -> if (clockwise) SettingsSymbols.Clockwise else SettingsSymbols.CounterClockwise
            gesture == BarGesture.PLUS -> SettingsSymbols.VolumeUp
            gesture == BarGesture.MINUS -> SettingsSymbols.VolumeDown
            gesture == BarGesture.DOUBLE_PLUS -> SettingsSymbols.DoublePlus
            else -> SettingsSymbols.DoubleMinus
        }
        val actionTitle: (HandlebarAction) -> String = { candidate ->
            if (rotary && doubleGesture && candidate == HandlebarAction.OK) "选择" else candidate.title
        }
        var action by remember(gesture, rotary, state.model, state.imported) {
            mutableStateOf(service.mapped(gesture, rotary))
        }
        BarChoice(icon, if (rotary) IconPurple else Blue, label, actionTitle(action),
            HandlebarAction.entries.map(actionTitle)) {
            action = HandlebarAction.entries[it]
            service.mapKey(gesture, action, rotary)
        }
    }

    @Composable
    private fun InputOption(service: ProjectionService, model: InstrumentModel, key: String, label: String) {
        var enabled by remember(key,model) { mutableStateOf(service.inputEnabled(key)) }
        Setting(Icons.Outlined.Settings, Indigo, label, trailing = {
            Switch(enabled, { enabled = it; service.setInputEnabled(key,it) })
        })
    }

    @Composable
    private fun Hint(content: String) {
        Text(content, Modifier.padding(horizontal = 16.dp, vertical = 10.dp),
            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }

    @OptIn(ExperimentalLayoutApi::class)
    @Suppress("DEPRECATION")
    @Composable
    private fun ApScan(service: ProjectionService, state: ProjectionState) {
        var request by remember(state.model) { mutableStateOf(apRequest) }
        val wifiProfile = state.imported?.wifi
        val presetId = state.imported?.id
        var names by remember(state.model, wifiProfile) { mutableStateOf(emptyList<PanelAp>()) }
        var choice by remember(state.model, wifiProfile) { mutableStateOf<PanelAp?>(null) }
        var copyTarget by remember(state.model, wifiProfile) { mutableStateOf<PanelAp?>(null) }
        var note by remember(state.model) { mutableStateOf("") }
        var rememberedVersion by remember(presetId) { mutableStateOf(0) }
        val remembered = remember(presetId, state.connected, rememberedVersion) {
            presetId?.let(service::rememberedProfileAp)
        }
        fun locationAllowed() = checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED
        LaunchedEffect(apRequest) {
            if (request == apRequest) return@LaunchedEffect
            request = apRequest
            names = emptyList()
            service.inspectConnections()
            if (!locationAllowed()) {
                note = "扫描热点需要精确位置权限。也可以直接打开系统 Wi-Fi。"
                return@LaunchedEffect
            }
            val wifi = applicationContext.getSystemService(android.net.wifi.WifiManager::class.java)
            note = "正在扫描附近热点…"
            val fresh = runCatching { wifi.startScan() }.getOrDefault(false)
            if (fresh) delay(3500)
            val scans = runCatching { wifi.scanResults }.getOrDefault(emptyList())
            names = scans.sortedByDescending { it.level }.mapNotNull {
                val name = it.SSID?.takeIf(String::isNotBlank) ?: return@mapNotNull null
                PanelAp(name, it.BSSID.orEmpty())
            }.distinct()
            note = if (names.isEmpty()) "未发现热点，请检查系统定位和 Wi-Fi。"
                else "请选择自己的仪表热点，长按可复制名称或 MAC 地址。"
        }
        if (remembered != null && state.model == InstrumentModel.IMPORTED && state.imported?.rules != null &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && !state.connected && !state.connecting) {
            Setting(
                icon = Icons.Outlined.CheckCircle,
                accent = Green,
                label = NiuLoc.template("重连 {1}", remembered.first.ssid),
                detail = "已记住密码",
                subtitle = remembered.first.bssid.uppercase(java.util.Locale.US),
                rawLabel = true, rawSubtitle = true,
            ) {
                service.connectProfileAp(remembered.first, remembered.second, remember = true)
            }
            TextButton(
                onClick = {
                    presetId?.let(service::forgetProfileAp)
                    rememberedVersion++
                },
                modifier = Modifier.padding(horizontal = 10.dp),
            ) { Text("清除已记住的密码", color = MaterialTheme.colorScheme.error) }
            Rule()
        }
        Setting(Icons.Outlined.Search, Blue, "扫描 AP 仪表") {
            if (locationAllowed()) apRequest++
            else instrumentHotspotPermission.launch(arrayOf(Manifest.permission.ACCESS_COARSE_LOCATION, Manifest.permission.ACCESS_FINE_LOCATION))
        }
        if (state.hotspot != null) HotspotChoice(service, state)
        if (note.isNotEmpty()) {
            Hint(note)
            val nearby = names.filterNot { it.ssid == state.hotspot?.ssid && it.bssid.equals(state.hotspot?.bssid,true) }
                .sortedByDescending { ap -> wifiProfile?.let { ap.ssid.startsWith(it.prefix) } ?: state.model.matches(ap.ssid) }
            var expanded by remember(request) { mutableStateOf(false) }
            val visibleNames = if (expanded) nearby else nearby.take(4)
            visibleNames.forEach { ap ->
                Rule()
                val canConfigureInApp = state.model == InstrumentModel.IMPORTED && state.imported?.rules != null &&
                    runCatching { Target(ap.ssid, ap.bssid) }.isSuccess &&
                    (wifiProfile == null || wifiProfile.matchesHotspot(ap.ssid, ap.bssid))
                Setting(
                    icon = Icons.Outlined.Share,
                    accent = Indigo,
                    label = ap.ssid,
                    subtitle = ap.bssid.uppercase(java.util.Locale.US),
                    rawLabel = true, rawSubtitle = true,
                    external = !canConfigureInApp,
                    onLongClick = { copyTarget = ap },
                ) {
                    if (canConfigureInApp) choice = ap
                    else open("", android.provider.Settings.ACTION_WIFI_SETTINGS)
                }
            }
            TextButton({ open("", android.provider.Settings.ACTION_WIFI_SETTINGS) }) { Text("打开系统 Wi-Fi") }
            copyTarget?.let { ap ->
                val mac = ap.bssid.trim().uppercase(java.util.Locale.US)
                fun copyText(label: String, text: String) {
                    getSystemService(android.content.ClipboardManager::class.java)
                        .setPrimaryClip(android.content.ClipData.newPlainText(label, text))
                    android.widget.Toast.makeText(this@MainActivity,
                        NiuLoc.tr("已复制 ") + NiuLoc.tr(label) + NiuLoc.pick("：", ": ") + text,
                        android.widget.Toast.LENGTH_SHORT).show()
                    copyTarget = null
                }
                AlertDialog(
                    onDismissRequest = { copyTarget = null },
                    title = { Text("复制热点信息") },
                    text = {
                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            RawText(NiuLoc.tr("名称：") + ap.ssid, style = MaterialTheme.typography.bodyMedium)
                            if (mac.isNotEmpty()) {
                                RawText(NiuLoc.tr("MAC：") + mac, style = MaterialTheme.typography.bodyMedium)
                            }
                            FilledTonalButton(
                                onClick = { copyText("名称", ap.ssid) },
                                modifier = Modifier.fillMaxWidth(),
                            ) { Text("复制名称") }
                            if (mac.isNotEmpty()) {
                                FilledTonalButton(
                                    onClick = { copyText("MAC 地址", mac) },
                                    modifier = Modifier.fillMaxWidth(),
                                ) { Text("复制 MAC 地址") }
                            }
                        }
                    },
                    confirmButton = { TextButton({ copyTarget = null }) { Text("取消") } },
                )
            }
            choice?.let { ap ->
                val hint = wifiProfile?.passwordHint
                val presetPasswords = wifiProfile?.presetPasswords.orEmpty()
                val configs = wifiProfile?.choices(ap).orEmpty()
                val savedPass = remembered?.takeIf {
                    it.first.ssid == ap.ssid && it.first.bssid.equals(ap.bssid, true)
                }?.second
                var password by remember(ap, wifiProfile, savedPass) {
                    mutableStateOf(
                        savedPass ?: if (wifiProfile?.autoFillPassword == true) presetPasswords.firstOrNull().orEmpty() else ""
                    )
                }
                var rememberPassword by remember(ap, wifiProfile, savedPass) { mutableStateOf(savedPass != null) }
                AlertDialog(
                    onDismissRequest = { choice = null },
                    shape = RoundedCornerShape(24.dp),
                    title = { Text("连接仪表热点", fontWeight = FontWeight.SemiBold) },
                    text = {
                        Column(
                            Modifier.verticalScroll(rememberScrollState()),
                            verticalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            Surface(
                                shape = RoundedCornerShape(14.dp),
                                color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.55f),
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Column(
                                    Modifier.padding(horizontal = 14.dp, vertical = 10.dp),
                                    verticalArrangement = Arrangement.spacedBy(2.dp),
                                ) {
                                    Row(
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.SpaceBetween,
                                        modifier = Modifier.fillMaxWidth(),
                                    ) {
                                        RawText(
                                            ap.ssid,
                                            style = MaterialTheme.typography.titleSmall,
                                            fontWeight = FontWeight.SemiBold,
                                        )
                                        if (savedPass != null) {
                                            Text(
                                                "已记住密码",
                                                style = MaterialTheme.typography.labelSmall,
                                                color = Green,
                                                fontWeight = FontWeight.Medium,
                                            )
                                        }
                                    }
                                    RawText(
                                        ap.bssid.uppercase(java.util.Locale.US),
                                        style = MaterialTheme.typography.bodySmall,
                                        fontFamily = androidx.compose.ui.text.font.FontFamily.Monospace,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    )
                                }
                            }
                            if (hint != null) {
                                Surface(
                                    shape = RoundedCornerShape(10.dp),
                                    color = MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.5f),
                                    modifier = Modifier.fillMaxWidth(),
                                ) {
                                    Text(
                                        "密码提示：$hint",
                                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.onPrimaryContainer,
                                    )
                                }
                            }
                            androidx.compose.material3.OutlinedTextField(
                                value = password,
                                onValueChange = { password = it.take(63) },
                                singleLine = true,
                                shape = RoundedCornerShape(14.dp),
                                label = { Text("Wi-Fi 密码") },
                                placeholder = { Text(hint ?: "请输入 8–63 位 WPA2 密码") },
                                supportingText = if (password.isNotEmpty() && !validWpa2(password)) {
                                    { Text("WPA2 密码需为 8–63 位可见字符（当前 ${password.length} 位）") }
                                } else null,
                                trailingIcon = if (password.isNotEmpty()) {
                                    {
                                        IconButton(onClick = { password = "" }) {
                                            Icon(Icons.Outlined.Close, "清空密码", modifier = Modifier.size(18.dp))
                                        }
                                    }
                                } else null,
                                modifier = Modifier.fillMaxWidth(),
                            )
                            if (presetPasswords.isNotEmpty()) {
                                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                    Text(
                                        "快捷填入",
                                        style = MaterialTheme.typography.labelMedium,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    )
                                    FlowRow(
                                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                                        verticalArrangement = Arrangement.spacedBy(6.dp),
                                    ) {
                                        presetPasswords.forEach { candidate ->
                                            FilterChip(
                                                selected = password == candidate,
                                                onClick = { password = candidate },
                                                label = { RawText(candidate, style = MaterialTheme.typography.bodySmall) },
                                            )
                                        }
                                    }
                                }
                            }
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                ) {
                                    Text("记住密码，下次启动 CarLife 时连接", style = MaterialTheme.typography.bodyMedium)
                                    Switch(checked = rememberPassword, onCheckedChange = { rememberPassword = it })
                                }
                                Button(
                                    onClick = {
                                        choice = null
                                        service.connectProfileAp(ap, password, remember = rememberPassword)
                                    },
                                    enabled = validWpa2(password),
                                    shape = RoundedCornerShape(14.dp),
                                    modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                                ) { Text("连接此热点") }
                                Text(
                                    "通过系统弹窗申请仪表本地网络。部分手机会切换 Wi-Fi，停止投屏时将释放此连接。",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                            if (configs.isNotEmpty()) {
                                HorizontalDivider()
                                Text("预设已知配置", style = MaterialTheme.typography.labelMedium,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                                configs.forEach { config ->
                                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                        FilledTonalButton(
                                            onClick = {
                                                choice = null
                                                service.connectProfileAp(ap, config.password, remember = rememberPassword)
                                            },
                                            shape = RoundedCornerShape(12.dp),
                                            modifier = Modifier.fillMaxWidth(),
                                        ) { RawText(NiuLoc.tr("直连 · ") + config.label) }
                                    }
                                }
                            }
                        }
                    },
                    dismissButton = {
                        TextButton({ open("", android.provider.Settings.ACTION_WIFI_SETTINGS) }) { Text("系统 Wi-Fi") }
                    },
                    confirmButton = {
                        TextButton({ choice = null }) { Text("取消") }
                    },
                )
            }
            if (nearby.size > 4) TextButton({ expanded = !expanded }, Modifier.padding(horizontal = 10.dp)) {
                Text(if (expanded) "收起" else NiuLoc.tr("显示全部热点（") + nearby.size + "）")
            }
        }
    }

    @Composable
    private fun ThinkerRideDashboard(service: ProjectionService, state: ProjectionState) {
        val scan by service.thinkerRideScanner.state.collectAsState()
        val selected = state.thinkerRideDevice
        Group("仪表蓝牙") {
            Text("先扫描并选择自己的仪表蓝牙。开始投屏后，请按仪表提示确认配对，并在连接过程中长按仪表向上键（UP）开启投屏。",
                Modifier.padding(16.dp), style = MaterialTheme.typography.bodyMedium)
            Rule()
            Setting(Icons.Outlined.CheckCircle, Blue, selected?.name ?: "未选择仪表蓝牙", selected?.address, chevron = false, rawLabel = selected != null, rawDetail = selected != null)
            Rule()
            Setting(Icons.Outlined.Search, Blue, "扫描仪表蓝牙", enabled = !state.outputRunning && !scan.scanning,
                onClick = ::scanThinkerRide)
            if (scan.scanning) {
                Rule()
                Setting(Icons.Outlined.Close, Red, "停止蓝牙扫描") { service.thinkerRideScanner.stop() }
            }
            if (scan.status.isNotEmpty() && (scan.scanning || scan.devices.isEmpty() || selected == null)) {
                Text(scan.status, Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            scan.devices.filter { it.address != selected?.address }.forEach { device ->
                Rule()
                Setting(Icons.Outlined.Share, Indigo, device.name, device.address, enabled = !state.outputRunning, rawLabel = true, rawDetail = true) {
                    service.selectThinkerRideDevice(device)
                }
            }
        }
    }

    @Composable
    private fun EasyConnBleDashboard(service: ProjectionService, state: ProjectionState) {
        val scan by service.easyConnBleScanner.state.collectAsState()
        val remembered = state.easyConnBleDevice
        Group("亿连蓝牙配网") {
            Text("请关闭手机个人热点、保持 Wi-Fi 与蓝牙开启，并在仪表进入「连接设置 → WIFI连接」二维码页面。点击仪表蓝牙（如 KY055D46）后会自动完成配网并建网。",
                Modifier.padding(16.dp), style = MaterialTheme.typography.bodyMedium)
            if (remembered != null) {
                Rule()
                Setting(Icons.Outlined.CheckCircle, Blue,
                    if (state.connected) "已连接 ${remembered.name}" else "重连 ${remembered.name}",
                    remembered.address,
                    enabled = !state.connected && !state.connecting,
                    chevron = !state.connected && !state.connecting) {
                    connectEasyConnBle(remembered)
                }
            }
            if (!state.connected && !state.connecting) {
                Rule()
                Setting(Icons.Outlined.Search, Blue, "扫描亿连仪表蓝牙", enabled = !scan.scanning) {
                    scanEasyConnBle(state.showAllP2pDevices)
                }
                Rule()
                Setting(Icons.Outlined.Settings, Gray, "显示全部附近蓝牙设备", trailing = {
                    Switch(state.showAllP2pDevices, onCheckedChange = service::setShowAllP2pDevices)
                })
                if (scan.scanning) {
                    Rule()
                    Setting(Icons.Outlined.Close, Red, "停止蓝牙扫描") { service.easyConnBleScanner.stop() }
                }
                if (scan.status.isNotEmpty()) {
                    Text(scan.status, Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                scan.devices.forEach { device ->
                    Rule()
                    Setting(Icons.Outlined.Share, Indigo, device.name, device.address, rawLabel = true, rawDetail = true) {
                        connectEasyConnBle(device)
                    }
                }
            }
        }
    }

    @Composable
    private fun VehicleName(service: ProjectionService, state: ProjectionState) {
        var editingVehicle by remember { mutableStateOf(false) }
        var vehicleName by remember { mutableStateOf("") }
        Group("车辆名称") {
            Setting(Icons.Outlined.Build, Blue, "编辑显示名称", state.vehicleLabel.ifBlank { NiuLoc.tr("使用默认名称") }, rawDetail = true) {
                vehicleName = state.vehicleLabel
                editingVehicle = true
            }
        }
        if (editingVehicle) {
            AlertDialog(onDismissRequest = { editingVehicle = false }, title = { Text("车辆名称") },
                text = {
                    androidx.compose.material3.OutlinedTextField(vehicleName, { vehicleName = it.take(40) },
                        singleLine = true, label = { Text("CarWithin 内的显示名称") })
                },
                confirmButton = {
                    TextButton(onClick = { service.setVehicleLabel(vehicleName); editingVehicle = false }) { Text("保存") }
                },
                dismissButton = { TextButton(onClick = { editingVehicle = false }) { Text("取消") } })
        }
    }

    @Composable
    private fun VehiclePairing(service: ProjectionService, state: ProjectionState) {
        val ble by service.vehicleBle.state.collectAsState()
        val available = !state.carLifeRunning && !state.outputRunning
        Group("九号车辆配对") {
            Text(PAIRING_STEPS, Modifier.padding(16.dp), style = MaterialTheme.typography.bodyMedium)
            if (!available) {
                Setting(Icons.Outlined.Close, Red, "停止投屏以配对") {
                    service.stopTest()
                    service.stopCarLife()
                }
            }
            Rule()
            Text(ble.status, Modifier.padding(16.dp), style = MaterialTheme.typography.bodyMedium,
                color = if (ble.pressButton) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurface,
                fontWeight = if (ble.pressButton) FontWeight.Bold else FontWeight.Normal)
            Rule()
            Setting(Icons.Outlined.Search, Blue, "扫描九号车辆", enabled = available && !ble.busy) {
                requestVehicleAccess()
            }
            if (available && ble.busy) {
                Rule()
                Setting(Icons.Outlined.Close, Red, "取消扫描或配对") { service.vehicleBle.cancelPairing() }
            }
            ble.devices.filter { device -> ble.vehicles.none { it.address == device.address } }.forEach { vehicle ->
                Rule()
                Setting(Icons.Outlined.CheckCircle, Indigo, NiuLoc.tr("配对 ") + vehicle.name, vehicle.address,
                    enabled = available && (!ble.busy || ble.scanning), rawLabel = true, rawDetail = true) { requestVehicleAccess(vehicle) }
            }
            ble.vehicles.forEach { vehicle ->
                val selected = vehicle.address == ble.saved?.address
                Rule()
                Setting(Icons.Outlined.CheckCircle, Indigo, vehicle.name,
                    if (selected) NiuLoc.tr("自动连接 · ") + vehicle.address else vehicle.address,
                    enabled = available && !ble.busy, rawLabel = true, rawDetail = true) { service.vehicleBle.select(if (selected) null else vehicle) }
                if (selected && state.connected) {
                    Rule()
                    Setting(Icons.Outlined.Share, Indigo, "将已连接仪表关联到此车辆",
                        enabled = available && !ble.busy) { service.bindConnectedVehicleTarget() }
                }
                Rule()
                Setting(Icons.Outlined.Build, Blue, "重新配对（按 P 键）", enabled = available && !ble.busy) {
                    requestVehicleAccess(vehicle)
                }
                Rule()
                Setting(Icons.Outlined.Close, Red, "删除本机配对", enabled = available && !ble.busy) {
                    service.vehicleBle.forget(vehicle)
                }
            }
        }
    }

    private fun open(url: String, action: String = Intent.ACTION_VIEW) {
        runCatching { startActivity(Intent(action).apply { if (url.isNotEmpty()) data = android.net.Uri.parse(url) }) }
            .onFailure { NiuToast.makeText(this, "找不到可打开此链接的应用", android.widget.Toast.LENGTH_SHORT).show() }
    }


    private fun hasWifiPermission(): Boolean {
        val permission = if (Build.VERSION.SDK_INT >= 33) Manifest.permission.NEARBY_WIFI_DEVICES
        else Manifest.permission.ACCESS_FINE_LOCATION
        return checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED
    }

    private fun scan() {
        pendingQuickDirectScan = false
        if (hasWifiPermission()) {
            wifiPermissionDenied = false
            projection?.scan()
        } else permissions.launch(
            if (Build.VERSION.SDK_INT >= 33) arrayOf(Manifest.permission.NEARBY_WIFI_DEVICES)
            else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION),
        )
    }

    private fun scanNiuQuickDirect() {
        if (hasWifiPermission()) {
            wifiPermissionDenied = false
            projection?.scanNiuQuickDirect()
        } else {
            pendingQuickDirectScan = true
            permissions.launch(
                if (Build.VERSION.SDK_INT >= 33) arrayOf(Manifest.permission.NEARBY_WIFI_DEVICES)
                else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION),
            )
        }
    }

    private fun previewView(
        context: Context,
        service: ProjectionService,
        onTouchObserved: () -> Unit = {},
    ) = PreviewView(context, service, { fullAmapEnabled }, onTouchObserved) {
        if (!service.state.value.fullAmapPending) {
            val state = service.state.value
            lifecycleScope.launch { openFullAmap(service, state.width, state.height, resumeExisting = true) }
        }
    }.also { widgetSurface = java.lang.ref.WeakReference(it) }

    // HyperOS may block a cold launch onto the CarWith display. Keep the current
    // navigation task intact and return to the existing CarWithin activity.
    private fun warmUpAmapForXiaomi() {
        val amap = packageManager.getLaunchIntentForPackage("com.autonavi.minimap")
            ?.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED or Intent.FLAG_ACTIVITY_NO_ANIMATION)
            ?: return
        val self = Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_NO_ANIMATION)
        runCatching { startActivities(arrayOf(amap, self)) }
    }

    private suspend fun openFullAmap(service: ProjectionService, width: Int, height: Int, resumeExisting: Boolean = false) {
        if (Build.VERSION.SDK_INT < 29 || !fullAmapEnabled) return
        val amap = if (resumeExisting || selectedHost == LocalCarLifeHost.XIAOMI) {
            // The regular launcher brings the map task forward without ending current guidance.
            packageManager.getLaunchIntentForPackage("com.autonavi.minimap")
                ?.addFlags(Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED) ?: return
        } else {
            Intent(Intent.ACTION_VIEW, Uri.parse("androidamap://rootmap?sourceApplication=CarWithin"))
                .setPackage("com.autonavi.minimap").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        if (amap.resolveActivity(packageManager) == null) return
        val displays = getSystemService(DisplayManager::class.java)
        val tasks = getSystemService(ActivityManager::class.java)
        repeat(8) {
            if (!fullAmapEnabled || !service.state.value.pictureReady) return
            // OPPO Car+ names its display Mirage_car_display. Xiaomi CarWith uses com.miui.carlink for the
            // CarLife picture and com.xiaomi.ucar.minimap for a smaller card, which the size check excludes.
            val target = displays.displays.singleOrNull {
                it.name in CAR_DISPLAYS && it.mode.physicalWidth == width && it.mode.physicalHeight == height
            }
            if (target != null) {
                val id = target.displayId
                val opened = runCatching {
                    check(tasks.isActivityStartAllowedOnDisplay(this, id, amap))
                    startActivity(amap, ActivityOptions.makeBasic().setLaunchDisplayId(id).toBundle())
                }.isSuccess
                service.record(when {
                    !opened -> "系统暂未允许在车机显示屏打开高德手机版"
                    resumeExisting -> "已在车机画面打开高德手机版"
                    else -> "已打开高德手机版 · 搜索目的地后选骑行 → 电动车，或摩托车"
                })
                return
            }
            delay(250)
        }
        service.record("未识别到与 CarLife 画面匹配的车机显示屏")
    }

    /** HyperOS freezes apps a few seconds after screen off unless their battery policy is unrestricted. */
    private fun isUnrestricted() =
        getSystemService(android.os.PowerManager::class.java).isIgnoringBatteryOptimizations(packageName)

    private fun requestBatteryOptimizationOnFirstLaunchIfNeeded() {
        if (pendingBatteryOptimizationPrompt) return
        val decision = BatteryOptimizationPrompt.firstLaunch(
            unrestricted = isUnrestricted(),
            alreadyHandled = hostPreferences.getBoolean(BatteryOptimizationPrompt.PREF_KEY, false),
        )
        if (!decision.markHandled) return
        hostPreferences.edit().putBoolean(BatteryOptimizationPrompt.PREF_KEY, true).apply()
        if (decision.request) requestIgnoreBatteryOptimization()
    }

    private fun requestIgnoreBatteryOptimization() {
        val opened = runCatching {
            startActivity(Intent(android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:$packageName")))
        }.isSuccess
        if (!opened) openAppDetails()
    }

    private fun openAppDetails() {
        runCatching {
            startActivity(Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.fromParts("package", packageName, null)))
        }
    }

    override fun onDestroy() {
        if (bound) unbindService(connection)
        super.onDestroy()
    }


}


private val Blue = UiColor(0xFF317BE6)
private val Indigo = UiColor(0xFF584CE2)
private val CAR_DISPLAYS = setOf("Mirage_car_display", "com.miui.carlink")
private val Orange = UiColor(0xFFB9500D)
private val Red = UiColor(0xFFBA3650)
private val Purple = UiColor(0xFF9E33B7)
private val Green = UiColor(0xFF357E46)
private val Gray = UiColor(0xFF686870)

@Composable
private fun FullscreenDrawerAction(label: String, danger: Boolean = false, onClick: () -> Unit) {
    TextButton(
        onClick = onClick,
        modifier = Modifier.fillMaxWidth().heightIn(min = 54.dp),
        shape = RoundedCornerShape(0.dp),
        contentPadding = PaddingValues(horizontal = 22.dp, vertical = 12.dp),
    ) {
        Text(
            label,
            modifier = Modifier.weight(1f),
            color = if (danger) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface,
            textAlign = TextAlign.Start,
            style = MaterialTheme.typography.bodyLarge,
        )
    }
}

@Composable
internal fun NavigationButton(
    icon: ImageVector, label: String, modifier: Modifier = Modifier, primary: Boolean = false,
    enabled: Boolean = true, onClick: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    IconButton(onClick, modifier.size(48.dp), enabled = enabled, colors = IconButtonDefaults.iconButtonColors(
        containerColor = if (primary) colors.primary else colors.surface,
        contentColor = if (primary) colors.onPrimary else colors.onSurface,
    )) { Icon(icon, label) }
}

@Composable
internal fun Group(
    title: String? = null,
    titleStyle: androidx.compose.ui.text.TextStyle = MaterialTheme.typography.titleSmall,
    headerIcon: Int? = null,
    headerTint: androidx.compose.ui.graphics.Color? = null,
    rawTitle: Boolean = false,
    content: @Composable ColumnScope.() -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
        if (title != null) Row(Modifier.padding(horizontal = 18.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (headerIcon != null) Icon(painterResource(headerIcon), null, Modifier.size(27.dp, 18.dp),
                tint = headerTint ?: MaterialTheme.colorScheme.onSurfaceVariant)
            if (rawTitle) RawText(title, style = titleStyle, color = MaterialTheme.colorScheme.onSurfaceVariant)
            else Text(title, style = titleStyle, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Surface(shape = RoundedCornerShape(25.dp), color = MaterialTheme.colorScheme.surface) {
            Column(Modifier.fillMaxWidth(), content = content)
        }
    }
}

@Composable
internal fun Rule() = HorizontalDivider(Modifier.padding(start = 65.dp, end = 18.dp),
    color = MaterialTheme.colorScheme.outlineVariant)

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun Setting(
    icon: ImageVector, accent: UiColor, label: String, detail: String? = null,
    enabled: Boolean = true, external: Boolean = false, trailing: (@Composable () -> Unit)? = null,
    selector: Boolean = false, chevron: Boolean = true, subtitle: String? = null,
    rawLabel: Boolean = false, rawDetail: Boolean = false, rawSubtitle: Boolean = false,
    onLongClick: (() -> Unit)? = null, onClick: (() -> Unit)? = null,
) {
    val action = when {
        onClick == null && onLongClick == null -> Modifier
        onLongClick != null -> Modifier.combinedClickable(enabled = enabled, onClick = { onClick?.invoke() }, onLongClick = onLongClick)
        else -> Modifier.clickable(enabled = enabled, onClick = requireNotNull(onClick))
    }
    val colors = MaterialTheme.colorScheme
    val detailBelow = LocalDensity.current.fontScale >= 1.3f
    BoxWithConstraints(Modifier.fillMaxWidth().then(action).heightIn(min = 56.dp)
        .padding(horizontal = 18.dp, vertical = 10.dp)) {
        val inlineDetail = !detailBelow && maxWidth >= 255.dp
        val detailWidth = if (label.length <= 4) maxWidth * 0.54f else maxWidth * 0.42f
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.size(29.dp).background(if (enabled) accent else colors.surfaceVariant, RoundedCornerShape(7.dp)),
                contentAlignment = Alignment.Center) {
                Icon(icon, contentDescription = null, tint = if (enabled) UiColor.White else colors.onSurfaceVariant,
                    modifier = Modifier.size(18.dp))
            }
            Column(Modifier.weight(1f)) {
                if (rawLabel) RawText(label, style = MaterialTheme.typography.bodyLarge,
                    color = if (enabled) colors.onSurface else colors.onSurfaceVariant)
                else Text(label, style = MaterialTheme.typography.bodyLarge,
                    color = if (enabled) colors.onSurface else colors.onSurfaceVariant)
                if (subtitle != null) {
                    if (rawSubtitle) RawText(subtitle, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                    else Text(subtitle, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                }
                if (detail != null && !inlineDetail) {
                    if (rawDetail) RawText(detail, style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant)
                    else Text(detail, style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant)
                }
            }
            if (detail != null && inlineDetail) {
                if (rawDetail) RawText(detail, Modifier.widthIn(max = detailWidth),
                    textAlign = TextAlign.End, style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant)
                else Text(detail, Modifier.widthIn(max = detailWidth),
                    textAlign = TextAlign.End, style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant)
            }
            if (trailing != null) trailing()
            else if (onClick != null && enabled && chevron) Icon(
                when {
                    external -> ImageVector.vectorResource(R.drawable.ic_external_link)
                    selector -> Icons.Outlined.KeyboardArrowDown
                    else -> Icons.AutoMirrored.Outlined.KeyboardArrowRight
                },
                contentDescription = null, tint = colors.onSurfaceVariant, modifier = Modifier.size(17.dp),
            )
        }
    }
}

private class PreviewView(
    context: Context,
    private val service: ProjectionService,
    private val fullAmapEnabled: () -> Boolean,
    private val onTouchObserved: () -> Unit = {},
    private val openAmap: () -> Unit,
) :
    SurfaceView(context), SurfaceHolder.Callback {
    private var surface: android.view.Surface? = null
    private var dragging = false
    private var lastX = 0f
    private var lastY = 0f
    private var dockDown: Pair<Float, Float>? = null
    private var gesture = 0
    private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
    private val ui = Handler(Looper.getMainLooper())

    init {
        holder.addCallback(this)
        contentDescription = NiuLoc.tr("CarLife 画面与触控区域")
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        surface = holder.surface
        service.attachPreview(holder.surface)
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = Unit

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        gesture++
        cancelTouch()
        surface?.let(service::detachPreview)
        surface = null
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        // Observe touches without consuming or reordering the original forwarding path.
        onTouchObserved()
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                gesture++
                if (fullAmapEnabled() && width > 0 && height > 0 && service.state.value.pictureReady &&
                    AmapDock.isInSlot(event.x / width, event.y / height)) {
                    dockDown = event.x to event.y
                    parent.requestDisallowInterceptTouchEvent(true)
                    return true
                }
                dragging = send(event, MotionEvent.ACTION_DOWN)
                if (dragging) parent.requestDisallowInterceptTouchEvent(true)
                return dragging
            }
            MotionEvent.ACTION_MOVE, MotionEvent.ACTION_POINTER_DOWN -> {
                val down = dockDown
                if (down != null) {
                    if (event.actionMasked == MotionEvent.ACTION_MOVE &&
                        abs(event.x - down.first) <= touchSlop && abs(event.y - down.second) <= touchSlop) return true
                    dockDown = null
                    dragging = service.touch(MotionEvent.ACTION_DOWN, down.first / width, down.second / height)
                }
                if (dragging && event.actionMasked == MotionEvent.ACTION_MOVE) send(event, MotionEvent.ACTION_MOVE)
            }
            MotionEvent.ACTION_UP -> {
                val down = dockDown
                if (down != null) {
                    dockDown = null
                    parent.requestDisallowInterceptTouchEvent(false)
                    handleDockTap(down, event.x, event.y)
                    performClick()
                    return true
                }
                if (!dragging) return false
                send(event, MotionEvent.ACTION_UP)
                dragging = false
                parent.requestDisallowInterceptTouchEvent(false)
                performClick()
                return true
            }
            MotionEvent.ACTION_CANCEL -> {
                cancelTouch()
                return true
            }
        }
        return dragging
    }

    override fun performClick(): Boolean = super.performClick()

    private fun handleDockTap(down: Pair<Float, Float>, x: Float, y: Float) {
        val startX = down.first / width
        val startY = down.second / height
        val endX = x / width
        val endY = y / height
        fun forward() {
            service.touch(MotionEvent.ACTION_DOWN, startX, startY)
            service.touch(MotionEvent.ACTION_UP, endX, endY)
        }
        if (!AmapDock.isInSlot(endX, endY) || abs(x - down.first) > touchSlop || abs(y - down.second) > touchSlop) {
            forward()
            return
        }

        val serial = gesture
        // Scale the whole video frame first. The decoder buffer size can differ from the view size.
        val pixels = Bitmap.createBitmap(320, 150, Bitmap.Config.ARGB_8888)
        try {
            PixelCopy.request(this, pixels, { result ->
                val isAmap = result == PixelCopy.SUCCESS && AmapDock.matches(
                    pixels.getPixel(7, 40), pixels.getPixel(10, 44), pixels.getPixel(12, 46))
                pixels.recycle()
                if (gesture == serial && isAttachedToWindow && service.state.value.pictureReady) {
                    if (isAmap && fullAmapEnabled()) openAmap() else forward()
                }
            }, ui)
        } catch (_: IllegalArgumentException) {
            pixels.recycle()
            forward()
        }
    }

    private fun send(event: MotionEvent, action: Int): Boolean {
        if (width <= 0 || height <= 0) return false
        lastX = (event.x / width).coerceIn(0f, 1f)
        lastY = (event.y / height).coerceIn(0f, 1f)
        return service.touch(action, lastX, lastY)
    }

    private fun cancelTouch() {
        if (dockDown != null) {
            dockDown = null
            parent?.requestDisallowInterceptTouchEvent(false)
        }
        if (dragging) {
            service.touch(MotionEvent.ACTION_UP, lastX, lastY)
            parent?.requestDisallowInterceptTouchEvent(false)
            dragging = false
        }
    }
}

@Composable
private fun NiuAccountSetting(open: () -> Unit) {
    val context = androidx.compose.ui.platform.LocalContext.current.applicationContext
    var ready by remember { mutableStateOf(false) }
    var selected by remember { mutableStateOf<String?>(null) }
    fun refresh() {
        val record = NiuKqiCredentialVault.current()
        selected = record?.vehicleLabel ?: record?.bleName ?: record?.maskedMac()
    }
    androidx.compose.runtime.LaunchedEffect(context) {
        kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            NiuKqiCredentialVault.install(context)
        }
        refresh()
        ready = true
    }
    Setting(SettingsSymbols.Account, Blue, "小牛账号", if (ready) null else "读取中…",
        enabled = ready, subtitle = selected) { open() }
}
