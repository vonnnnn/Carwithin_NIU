package com.example.carwithin

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.graphics.Bitmap
import android.net.wifi.p2p.WifiP2pDevice
import android.net.wifi.WifiManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface
import android.os.Binder
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.view.Surface
import com.example.carwithin.vendor.carlife.CarLifeLink
import com.example.carwithin.vendor.media.H264Decoder
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.Executors

internal val carLifeFrameRates = listOf(20, 30, 60)
private const val DEFAULT_CARLIFE_FPS = 60

private class HandlerNiuLocalHotspotScheduler(private val main: Handler) : NiuLocalHotspotScheduler {
    override fun postDelayed(delayMs: Long, action: () -> Unit): () -> Unit {
        val runnable = Runnable { action() }
        main.postDelayed(runnable, delayMs)
        return { main.removeCallbacks(runnable) }
    }
}

internal enum class CarLifeResolutionMode(val title: String, val note: String) {
    INSTRUMENT_PROPORTIONAL("车机等比高清", "默认·按当前仪表比例放大"),
    INSTRUMENT_SMOOTH("车机等比流畅", "低延迟，800MT-X 推荐"),
    PHONE_PROPORTIONAL("手机等比横屏", "按手机屏幕比例自动适配"),
    HD_1080("1920×1080", "16:9 1080p"),
    HD_900("1600×900", "16:9 超清"),
    HD_720("1280×720", "16:9 偏大字"),
    SD_480("848×480", "原版小屏大字"),
}

private val DEFAULT_CARLIFE_RESOLUTION_MODE = CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL

internal val ProjectionState.needsNiuModelSelection: Boolean
    get() = needsNiuWifiPreset && model.usesNiu

/** Migration only: the removed experimental model maps to the standard 800×480 five-inch preset. */
internal fun niuMigratedModel(savedName: String?): InstrumentModel? =
    if (savedName == "NIU_NX_2025") InstrumentModel.NIU_OS_FIVE else null

internal fun defaultCarLifeResolutionMode(model: InstrumentModel): CarLifeResolutionMode =
    if (model == InstrumentModel.CFMOTO_800MTX) CarLifeResolutionMode.INSTRUMENT_SMOOTH
    else DEFAULT_CARLIFE_RESOLUTION_MODE

internal fun proportionalCanvasSize(
    sourceWidth: Int,
    sourceHeight: Int,
    forceLandscape: Boolean,
    maxLong: Int = 1920,
    maxShort: Int = 1080,
): Pair<Int, Int> {
    val rawW = sourceWidth.coerceAtLeast(1)
    val rawH = sourceHeight.coerceAtLeast(1)
    val (w, h) = if (forceLandscape && rawH > rawW) rawH to rawW else rawW to rawH
    val landscape = w >= h
    val limitW = if (landscape) maxLong else maxShort
    val limitH = if (landscape) maxShort else maxLong
    val scale = minOf(limitW.toDouble() / w, limitH.toDouble() / h)
    fun align8(value: Double, limit: Int): Int {
        val rounded = ((value / 8.0) + 0.5).toInt() * 8
        return rounded.coerceIn(320, limit and -8)
    }
    return align8(w * scale, limitW) to align8(h * scale, limitH)
}

internal fun resolveCarLifeCanvas(
    mode: CarLifeResolutionMode,
    model: InstrumentModel,
    phoneWidth: Int,
    phoneHeight: Int,
    niuProfile: StreamProfile? = null,
    aspectCompensation: NiuAspectCompensation = NiuAspectCompensation.defaultFor(model),
    bleImageSize: Pair<Int, Int> = 345 to 255,
): Pair<Int, Int> {
    val activeAspect = if (model.usesNiu && aspectCompensation.hasEffect()) {
        aspectCompensation
    } else {
        NiuAspectCompensation.NONE
    }
    return when (mode) {
        CarLifeResolutionMode.PHONE_PROPORTIONAL ->
            proportionalCanvasSize(phoneWidth, phoneHeight, forceLandscape = true)
        CarLifeResolutionMode.INSTRUMENT_SMOOTH -> {
            if (model == InstrumentModel.NIU_BLE) {
                niuBleCarLifeCanvas(bleImageSize.first, bleImageSize.second)
            } else {
                val profile = if (activeAspect.hasEffect()) {
                    niuProfile ?: model.profile
                } else {
                    model.profile
                }
                if (profile != null) {
                    val maxLong = maxOf(1104, maxOf(profile.width(), profile.height())).coerceAtMost(1920)
                    val maxShort = maxOf(720, minOf(profile.width(), profile.height())).coerceAtMost(1080)
                    val (layoutWidth, layoutHeight) =
                        activeAspect.requestedSourceLayout(profile.width(), profile.height())
                    proportionalCanvasSize(
                        layoutWidth, layoutHeight,
                        forceLandscape = false, maxLong = maxLong, maxShort = maxShort,
                    )
                } else proportionalCanvasSize(phoneWidth, phoneHeight, forceLandscape = true, maxLong = 1280, maxShort = 720)
            }
        }
        CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL -> {
            if (model == InstrumentModel.NIU_BLE) {
                niuBleCarLifeCanvas(bleImageSize.first, bleImageSize.second)
            } else {
                val profile = model.profile
                if (profile != null) {
                    if (model.usesNiu) {
                        val effective = niuProfile ?: profile
                        if (activeAspect.hasEffect()) {
                            val (layoutWidth, layoutHeight) =
                                activeAspect.requestedSourceLayout(effective.width(), effective.height())
                            niuCompensatedCarLifeCanvas(layoutWidth, layoutHeight)
                        } else niuCarLifeCanvas(effective.width(), effective.height())
                    } else proportionalCanvasSize(profile.width(), profile.height(), forceLandscape = false)
                } else proportionalCanvasSize(phoneWidth, phoneHeight, forceLandscape = true)
            }
        }
        CarLifeResolutionMode.HD_1080 -> 1920 to 1080
        CarLifeResolutionMode.HD_900 -> 1600 to 900
        CarLifeResolutionMode.HD_720 -> 1280 to 720
        CarLifeResolutionMode.SD_480 -> InstrumentOutput.WIDTH to InstrumentOutput.HEIGHT
    }
}

/**
 * CarLife hosts reject canvases below 320 px. Scale only the source canvas; the NIU
 * encoder still streams the preset's actual size.
 */
internal fun niuCarLifeCanvas(width: Int, height: Int): Pair<Int, Int> {
    val shortSide = minOf(width, height).coerceAtLeast(1)
    val factor = if (shortSide < 320) 320.0 / shortSide else 1.0
    fun align8(value: Double) = ((value / 8.0) + 0.5).toInt() * 8
    return align8(width * factor) to align8(height * factor)
}

/** Aspect-compensated source canvas: same minimum short side, plus upper bounds. */
internal fun niuCompensatedCarLifeCanvas(width: Int, height: Int): Pair<Int, Int> {
    val rawWidth = width.coerceAtLeast(1).toDouble()
    val rawHeight = height.coerceAtLeast(1).toDouble()
    val shortSide = minOf(rawWidth, rawHeight)
    val factor = if (shortSide < 320) 320.0 / shortSide else 1.0
    var scaledWidth = rawWidth * factor
    var scaledHeight = rawHeight * factor
    val landscape = scaledWidth >= scaledHeight
    val maxWidth = if (landscape) 1920.0 else 1080.0
    val maxHeight = if (landscape) 1080.0 else 1920.0
    val fit = minOf(1.0, maxWidth / scaledWidth, maxHeight / scaledHeight)
    scaledWidth *= fit
    scaledHeight *= fit
    fun align8(value: Double, limit: Int): Int {
        val rounded = ((value / 8.0) + 0.5).toInt() * 8
        return rounded.coerceIn(320, limit and -8)
    }
    return align8(scaledWidth, maxWidth.toInt()) to align8(scaledHeight, maxHeight.toInt())
}

// Preserve the standard recovery canvas if a host cannot start with a custom size.
internal fun preferFixedCarLifeCanvas(
    host: LocalCarLifeHost?, model: InstrumentModel, requested: Pair<Int, Int>,
): Boolean = requested != (848 to 480) &&
    (model == InstrumentModel.NIU_BLE || host?.keepExactCanvas == true)

/** BLE photo aspect at the largest aligned exact multiple within host-friendly bounds. */
internal fun niuBleCarLifeCanvas(width: Int, height: Int): Pair<Int, Int> {
    val rawWidth = width.coerceAtLeast(1)
    val rawHeight = height.coerceAtLeast(1)
    fun gcd(a: Int, b: Int): Int {
        var x = a
        var y = b
        while (y != 0) {
            val remainder = x % y
            x = y
            y = remainder
        }
        return x
    }
    val divisor = gcd(rawWidth, rawHeight)
    val unitLong = maxOf(rawWidth, rawHeight) / divisor
    val unitShort = minOf(rawWidth, rawHeight) / divisor
    val scale = (minOf(960 / unitLong, 544 / unitShort) / 8) * 8
    val exactLong = unitLong * scale
    val exactShort = unitShort * scale
    if (scale > 0 && exactShort >= 320) {
        return if (rawWidth >= rawHeight) exactLong to exactShort else exactShort to exactLong
    }
    return proportionalCanvasSize(
        rawWidth, rawHeight, forceLandscape = false, maxLong = 960, maxShort = 544,
    )
}

internal fun browserCanvasSize(width: Int, height: Int): Pair<Int, Int>? {
    if (width !in 320..8192 || height !in 320..8192) return null
    val scale = minOf(1.0, 1920.0 / width, 1080.0 / height)
    val fittedWidth = (width * scale).toInt() and -2
    val fittedHeight = (height * scale).toInt() and -2
    return (fittedWidth to fittedHeight).takeIf { fittedWidth >= 320 && fittedHeight >= 320 }
}

// Wi-Fi Direct group and independent video TCP have different lifetimes.
internal fun ProjectionState.withIndependentTransport(
    p2pHost: String?, status: String, disconnected: String = "小牛独立源未连接仪表",
): ProjectionState = copy(
    connecting = false,
    connected = p2pHost != null,
    connection = if (p2pHost != null) "小牛 P2P 已连接 · $p2pHost:11119" else disconnected,
    output = status,
)

// A pending TCP handshake can have a verified group already. Only cancel discovery
// when there is no group to recheck. Explicit disconnect() still removes our group.
internal enum class NiuP2pStopAction { RECHECK, CANCEL_PENDING, NONE }

internal fun ProjectionState.niuP2pStopAction(direct: Boolean, hasGroupRoute: Boolean): NiuP2pStopAction =
    when {
        direct && hasGroupRoute && !testPattern -> NiuP2pStopAction.RECHECK
        connecting -> NiuP2pStopAction.CANCEL_PENDING
        else -> NiuP2pStopAction.NONE
    }

internal data class ProjectionState(
    val source: String = "CarLife 未连接",
    val connection: String = "仪表未连接",
    val output: String = "投屏未开始",
    val niuLinkStage: String = "",
    val niuLastReply: String = "",
    /** Redacted NX direct BLE occupancy/readiness preflight notice (verified/unverified). */
    val niuBleGateNotice: String = "",
    val peers: List<WifiP2pDevice> = emptyList(),
    val showAllP2pDevices: Boolean = false,
    val existingPeer: Target? = null,
    val hotspot: Hotspot? = null,
    val lastReplyMs: Long = 0,
    val outputStartedMs: Long = 0,
    val testFinished: Boolean = false,
    val outputFailure: String? = null,
    val connected: Boolean = false,
    val connecting: Boolean = false,
    val carLifeRunning: Boolean = false,
    /** User tapped 启动本机 CarLife before P2P was connected; launch the host once the route is up. */
    val pendingCarLifeStart: Boolean = false,
    val pictureReady: Boolean = false,
    /** Kept here rather than in the activity, which the system may recreate while the user is in the car host. */
    val fullAmapPending: Boolean = false,
    val width: Int = InstrumentOutput.WIDTH,
    val height: Int = InstrumentOutput.HEIGHT,
    val outputRunning: Boolean = false,
    val testPattern: Boolean = false,
    val fps: Int = DEFAULT_CARLIFE_FPS,
    val resolutionMode: CarLifeResolutionMode = DEFAULT_CARLIFE_RESOLUTION_MODE,
    val resolvedCanvasWidth: Int = InstrumentOutput.WIDTH,
    val resolvedCanvasHeight: Int = InstrumentOutput.HEIGHT,
    val model: InstrumentModel = InstrumentModel.BROWSER,
    val imported: VehicleProfile? = null,
    val logs: List<String> = emptyList(),
    val browserUrl: String? = null,
    val browserSound: Boolean = false,
    val browserScreens: List<String> = emptyList(),
    val vehicleLabel: String = "",
    val thinkerRideDevice: ThinkerRideBle.Device? = null,
    val easyConnBleDevice: EasyConnBleLink.Device? = null,
    val backgroundLocationKeepAlive: Boolean = NIU_BACKGROUND_KEEPALIVE_DEFAULT,
    /** Bumped when the selected Wi-Fi preset changes so visible labels recompose. */
    val niuPresetRevision: Int = 0,
    /** Active custom NIU Wi-Fi preset id/name; null when a built-in model is selected. */
    val niuActiveCustomPresetId: String? = null,
    val niuActiveCustomPresetName: String? = null,
    val needsNiuWifiPreset: Boolean = false,
)

class ProjectionService : Service() {
    internal inner class LocalBinder : Binder() {
        val service get() = this@ProjectionService
    }

    private val main = Handler(Looper.getMainLooper())
    private val receiver = Executors.newSingleThreadExecutor()
    private val sender = Executors.newSingleThreadExecutor()
    @Volatile private var addressRequest = 0L
    @Volatile private var pendingNiuGateTicket: NiuBleGateTicket? = null
    private val niuQuery = Executors.newSingleThreadExecutor()
    private val mutableState = MutableStateFlow(ProjectionState())
    internal val state = mutableState.asStateFlow()
    private var widgetObserver: kotlinx.coroutines.Job? = null
    internal var widgetSession: Any? = null

    private fun endWidgetSession() {
        if (widgetSession == null) return
        widgetSession = null
        runCatching { CarLifeWidget.display(this, null) }
    }

    internal val niuBleLog get() = NiuBleDiagnosticLog.shared()
    internal val niuWifiOwner = NiuWifiBleOwner(::onNiuWheel) {
        state.value.let { it.model.usesNiu && (it.connecting || it.connected || it.outputRunning) }
    }
    private var wheelAuxiliaryLink: NiuWheelAuxiliaryLink? = null
    private var wheelAuxiliaryOwner: Any? = null
    private var wheelAuxiliaryDigest: String? = null
    private val wheelAuxiliaryDiagnosticGate = NiuWheelAuxiliaryDiagnosticGate()
    private var setupBleLink: NiuSetupBleLink? = null
    private var setupBleUntil = 0L
    private enum class NiuBleGatePurpose { OUTPUT, INDEPENDENT }
    private val niuBleLaunchGate = NiuDirectBleLaunchGate()
    private var niuBleGatePurpose: NiuBleGatePurpose? = null

    // Auto stop on vehicle disconnect: event hooks plus a lifecycle-bound 250 ms sample only
    // while a NIU projection/armed grace is active. No timer runs while idle.
    private enum class NiuAutoStopKind { CARPLAY_WIFI, INDEPENDENT_WIFI, BLE_MAP, BLE_PHOTO }
    private data class NiuAutoStopSnapshot(
        val enabled: Boolean,
        val session: String?,
        val kind: NiuAutoStopKind?,
        val primary: NiuAutoStopLink?,
        val sessionActive: Boolean,
        val primaryConnected: Boolean,
        val connected: Set<NiuAutoStopLink>,
    )
    private val niuAutoStopPolicy = NiuAutoStopPolicy()
    private var niuAutoStopScheduled = false
    private var niuAutoStopOutputRunActive = false
    private var niuAutoStopOutputRunId = 0L
    private var niuAutoStopOutputRetryExhausted = false
    private var niuAutoStopIndependentRunActive = false
    private var niuAutoStopIndependentRunId = 0L
    private var niuAutoStopBlePhotoActive = false
    private var niuAutoStopBlePhotoRunActive = false
    private var niuAutoStopBlePhotoRunId = 0L
    private var niuAutoStopBleLinkConnected = false
    private var niuAutoStopBleLinkDigest: String? = null
    private val niuAutoStopBleStopEventsFlow = MutableSharedFlow<Unit>(extraBufferCapacity = 1)
    internal val niuAutoStopBleStopEvents = niuAutoStopBleStopEventsFlow.asSharedFlow()

    /** Cancels any in-flight NX direct BLE preflight; late query callbacks become inert. */
    private fun cancelNiuBleLaunchGate(purpose: NiuBleGatePurpose? = null): Boolean {
        val activePurpose = niuBleGatePurpose
        if (activePurpose == null || (purpose != null && activePurpose != purpose)) return false
        pendingNiuGateTicket = null
        niuBleGatePurpose = null
        niuBleLaunchGate.cancel()
        if (activePurpose == NiuBleGatePurpose.INDEPENDENT) {
            niuIndependentStateFlow.update {
                if (!it.running && !it.pending) it
                else it.copy(running = false, pending = false, connected = false,
                    status = "已取消 BLE 占用核验，未启动独立源", detail = "")
            }
        }
        if (!state.value.outputRunning) {
            mutableState.update {
                it.copy(
                    connecting = false,
                    output = if (it.output.startsWith("正在通过已授权蓝牙只读核验")) {
                        "已取消 BLE 占用核验，未启动投屏"
                    } else it.output,
                    niuBleGateNotice = "",
                )
            }
        }
        releaseForegroundIfIdle()
        return true
    }

    /**
     * NX direct P2P launch preparation using only the already-authorized, current-vehicle,
     * notification-ready BLE session's read-only status query. It never calls
     * prepareDashboard/network switch and never sends any Wi-Fi password. Unavailable BLE
     * yields an explicit unverified notice while manual network stays usable; explicit
     * occupancy/rejection blocks launch. Cross-vehicle and cancellation fail closed.
     */
    private fun withNiuDirectBleGate(
        purpose: NiuBleGatePurpose,
        onResult: (NiuBleGateOutcome) -> Unit,
    ): Boolean {
        val model = state.value.model
        val niu = runCatching { if (model.usesNiu) niuSettings(model) else null }.getOrNull()
        if (niu == null || !niu.p2pTransmitActive) {
            onResult(NiuBleGateOutcome(NiuBleGateOutcomeKind.READY, ""))
            return true
        }
        if (niuBleLaunchGate.busy) {
            record("小牛直连启动：已有 BLE 占用核验/启动正在进行，忽略重复请求")
            return false
        }
        val expectedRoute = route
        if (expectedRoute == null) {
            onResult(NiuBleGateOutcome(
                NiuBleGateOutcomeKind.CANCELLED,
                "小牛直连路由尚未就绪，已取消 BLE 占用核验，未启动投屏。",
            ))
            return true
        }
        val identity = niuSetupSendIdentity(
            NiuKqiCredentialVault.current(),
            NiuBlePresets.selected(this)?.digest,
        )
        val availability = runCatching { NiuAuthorizedIntegration.projectionAvailability() }.getOrNull()
        val session = availability?.session
        val setup = session?.let(::networkSetupFor)
        val sessionAuthorized = availability?.available == true && session != null
        val sessionReady = sessionAuthorized && session != null && runCatching {
            session.isReady() && session.generation() > 0L
        }.getOrDefault(false)
        val notifications = sessionAuthorized && setup?.notificationsAvailable == true
        val vehicleMatches = identity != null && setup != null &&
            setup.setupVehicleName.isNotBlank() &&
            setup.setupDeviceDigest == identity.deviceDigest &&
            (setup.setupProtocolVersion == null ||
                setup.setupProtocolVersion == identity.credentials.protocolVersion)
        if (!sessionAuthorized || !sessionReady || !notifications) {
            // No authorized/notifying BLE available: keep manually connected network usable.
            onResult(niuBleGateOutcome(
                sessionAuthorized = sessionAuthorized,
                notificationsAvailable = notifications,
                vehicleMatches = true,
                sessionReady = sessionReady,
                state = null,
                statusCode = null,
            ))
            return true
        }
        if (!vehicleMatches || identity == null || setup == null) {
            // An authorized BLE session exists but cannot be proven to belong to this vehicle/preset.
            onResult(NiuBleGateOutcome(
                NiuBleGateOutcomeKind.CANCELLED,
                "已授权蓝牙会话与当前车辆、凭据或蓝牙预设不一致，已取消启动；未使用该会话核验。",
            ))
            return true
        }
        val expectedIdentity = identity
        val expectedSetup = setup
        val expectedVehicleName = setup.setupVehicleName
        val activeSession = session!!
        val generation = runCatching { activeSession.generation() }.getOrDefault(-1L)
        fun gateIdentityStillValid(): Boolean {
            val currentProvider = runCatching { niuValidatedProvider() }.getOrNull() ?: return false
            if (currentProvider !== activeSession) return false
            val currentSetup = runCatching { networkSetupFor(activeSession) }.getOrNull() ?: return false
            val credentialsNow = NiuKqiCredentialVault.current()
            val selectedNow = NiuBlePresets.selected(applicationContext)?.digest
            val protocolNow = currentSetup.setupProtocolVersion
            val protocolSupported = credentialsNow != null && protocolNow != null &&
                protocolNow == credentialsNow.protocolVersion &&
                protocolNow == expectedIdentity.credentials.protocolVersion
            val sameVehicle = currentSetup === expectedSetup &&
                currentSetup.setupVehicleName.isNotBlank() &&
                currentSetup.setupVehicleName == expectedVehicleName
            val sessionLive = runCatching {
                activeSession.isReady() && activeSession.generation() == generation
            }.getOrDefault(false)
            val notifyNow = runCatching { currentSetup.notificationsAvailable }.getOrDefault(false)
            return niuSetupSendStillValid(
                expected = expectedIdentity,
                currentCredentials = credentialsNow,
                currentSelectedDigest = selectedNow,
                sessionAuthorized = sessionLive && notifyNow,
                sessionDeviceDigest = currentSetup.setupDeviceDigest,
                sameVehicle = sameVehicle,
                protocolSupported = protocolSupported,
                modeSupported = true,
            )
        }
        val boundDigest = expectedIdentity.deviceDigest
        val ticket = niuBleLaunchGate.begin("${model.name}:$boundDigest", generation)
        if (ticket == null) {
            record("小牛直连启动：BLE 占用核验未能开始（身份或代次无效），忽略启动请求")
            return false
        }
        pendingNiuGateTicket = ticket
        niuBleGatePurpose = purpose
        mutableState.update {
            it.copy(
                connecting = true,
                output = "正在通过已授权蓝牙只读核验通道占用/服务就绪（不发送密码/不切换网络）…",
                niuBleGateNotice = "",
            )
        }
        niuQuery.execute {
            if (pendingNiuGateTicket?.token != ticket.token) return@execute
            val outcome = try {
                // Existing read-only status snapshot only; no prepareDashboard/network write in P2P.
                val info = activeSession.queryProjectionInfo(3_000L)
                val coordinator = activeSession as? NiuProjectionSessionCoordinator
                val stateNow = coordinator?.state ?: if (info != null) NiuProjectionSessionState.USABLE else null
                val code = coordinator?.lastStatusCode
                if (!gateIdentityStillValid()) {
                    NiuBleGateOutcome(
                        NiuBleGateOutcomeKind.CANCELLED,
                        "预检期间车辆蓝牙会话、凭据、设备/选择或车辆身份已变化，已取消启动，结果已丢弃。",
                    )
                } else {
                    niuBleGateOutcome(
                        sessionAuthorized = true,
                        notificationsAvailable = true,
                        vehicleMatches = true,
                        sessionReady = true,
                        state = stateNow,
                        statusCode = code,
                    )
                }
            } catch (_: Exception) {
                if (!gateIdentityStillValid()) {
                    NiuBleGateOutcome(
                        NiuBleGateOutcomeKind.CANCELLED,
                        "预检期间车辆蓝牙会话、凭据、设备/选择或车辆身份已变化，已取消启动，异常结果已丢弃。",
                    )
                } else {
                    NiuBleGateOutcome(
                        NiuBleGateOutcomeKind.UNVERIFIED,
                        "BLE 只读占用查询超时或异常，未核验；继续使用手动已连接网络。",
                    )
                }
            }
            main.post {
                if (pendingNiuGateTicket?.token != ticket.token) {
                    // Cancelled/replaced while waiting: never start or overwrite newer state.
                    return@post
                }
                pendingNiuGateTicket = null
                niuBleGatePurpose = null
                val finalized = niuBleLaunchGate.complete(
                    ticket,
                    stillValid = {
                        val modelNow = state.value.model
                        val niuNow = runCatching {
                            if (modelNow.usesNiu) niuSettings(modelNow) else null
                        }.getOrNull()
                        modelNow == model &&
                            niuNow?.p2pTransmitActive == true &&
                            route === expectedRoute &&
                            output == null &&
                            gateIdentityStillValid()
                    },
                ) { outcome }
                if (finalized.kind == NiuBleGateOutcomeKind.CANCELLED) {
                    record("小牛直连 BLE 占用核验已取消：${finalized.message}")
                    if (purpose == NiuBleGatePurpose.INDEPENDENT) {
                        niuIndependentStateFlow.update {
                            it.copy(running = false, pending = false, connected = false,
                                status = finalized.message, detail = "")
                        }
                    }
                    mutableState.update {
                        if (it.outputRunning) it
                        else it.copy(connecting = false, connected = false,
                            output = finalized.message, connection = finalized.message,
                            niuLinkStage = "BLE 占用核验已取消 · 未启动",
                            niuBleGateNotice = "")
                    }
                    releaseForegroundIfIdle()
                    return@post
                }
                onResult(finalized)
            }
        }
        return true
    }
    private val setupBleWatch = object : Runnable {
        override fun run() {
            val link = setupBleLink ?: return
            if (link.isReleased) {
                setupBleLink = null
                main.removeCallbacks(this)
                return
            }
            val active = state.value.let { it.connecting || it.connected || it.outputRunning }
            if (!active && SystemClock.elapsedRealtime() >= setupBleUntil) {
                releaseNiuSetupBleLink(link)
            } else {
                main.postDelayed(this, 500L)
            }
        }
    }

    /** Keeps the one-shot setup BLE link alive across the launch transition; never holds a password or Activity. */
    internal fun retainNiuSetupBleLink(link: NiuSetupBleLink) {
        if (setupBleLink === link) return
        releaseNiuSetupBleLink()
        val model = state.value.model
        val mode = runCatching { niuSettings(model).connectionMode }.getOrNull() ?: return
        val provider = niuSetupProvider
        val generation = niuSetupGeneration
        val setupStillValid = serviceValid@{
            if (state.value.model != model) return@serviceValid false
            if (runCatching { niuSettings(model).connectionMode }.getOrNull() != mode) return@serviceValid false
            if (provider != null) {
                if (niuSetupProvider !== provider || niuSetupGeneration != generation) return@serviceValid false
                if (niuValidatedProvider() !== provider) return@serviceValid false
                if (runCatching { provider.generation() }.getOrNull() != generation) return@serviceValid false
            }
            true
        }
        link.detachUi(setupStillValid)
        setupBleLink = link
        setupBleUntil = SystemClock.elapsedRealtime() + 120_000L
        main.postDelayed(setupBleWatch, 500L)
    }

    internal fun releaseNiuSetupBleLink(expected: NiuSetupBleLink? = null) {
        val link = setupBleLink ?: return
        if (expected != null && link !== expected) return
        setupBleLink = null
        main.removeCallbacks(setupBleWatch)
        link.cancel("本次配网与启动结束，已释放自动蓝牙连接，未发送新的网络信息。")
    }

    private fun niuWheelAuxiliaryStillValid(digest: String, address: String, owner: Any?): Boolean {
        val live = state.value
        val model = live.model
        if (!model.usesNiu || setupBleLink != null) return false
        val projectionActive = when (owner) {
            is NiuIndependentSession -> niuIndependent === owner &&
                niuIndependentStateFlow.value.let {
                    it.running && !it.pending && it.mode == NiuWifiSourceMode.NAVIGATION
                }
            null -> false
            else -> output === owner && live.outputRunning && !live.testPattern
        }
        if (!projectionActive) return false
        val niu = runCatching { niuSettings(model) }.getOrNull() ?: return false
        if (niu.connectionMode != NiuConnectionMode.DASHBOARD_WIFI || niu.dashboardCompatibility ||
            !niu.wheelZoomEnabled) return false
        val preset = NiuBlePresets.selected(applicationContext) ?: return false
        if (preset.digest != digest) return false
        val credentials = NiuKqiCredentialVault.current() ?: return false
        return niuSetupBleAddress(credentials) == address && credentials.matchesPeer(address)
    }

    /** Optional wheel-only BLE alongside plain instrument Wi-Fi; never blocks or ends Wi-Fi. */
    private fun syncNiuWheelAuxiliaryLink() {
        val live = state.value
        val model = live.model
        val niu = runCatching { if (model.usesNiu) niuSettings(model) else null }.getOrNull()
        val preset = NiuBlePresets.selected(applicationContext)
        val credentials = NiuKqiCredentialVault.current()
        val address = niuSetupBleAddress(credentials)
        val currentDigest = niuCurrentVehicleDigest(credentials)
        val digest = preset?.digest
        val independentState = niuIndependentStateFlow.value
        val independentSession = niuIndependent?.takeIf {
            independentState.running && !independentState.pending &&
                independentState.mode == NiuWifiSourceMode.NAVIGATION
        }
        val outputSession = output?.takeIf { live.outputRunning && !live.testPattern }
        val owner: Any? = when {
            outputSession != null -> outputSession
            independentSession != null -> independentSession
            else -> null
        }
        val registeredFactory = NiuAuthorizedSdkRegistry.factory()
        val otherBleSessionActive = registeredFactory != null &&
            wheelAuxiliaryLink?.ownsFactory(registeredFactory) != true
        val eligible = niuWheelAuxiliaryEligible(
            usesNiu = model.usesNiu,
            outputRunning = live.outputRunning,
            connectionMode = niu?.connectionMode,
            dashboardCompatibility = niu?.dashboardCompatibility == true,
            wheelEnabled = niu?.wheelZoomEnabled == true,
            selectedPresetDigest = digest,
            currentVehicleDigest = currentDigest,
            otherBleSessionActive = otherBleSessionActive,
            setupBleActive = setupBleLink != null,
            independentNavigationActive = independentSession != null,
            testPattern = live.testPattern,
        )
        val blocker = if (owner != null) {
            niuWheelAuxiliaryBlockReason(
                usesNiu = model.usesNiu,
                outputRunning = live.outputRunning,
                connectionMode = niu?.connectionMode,
                dashboardCompatibility = niu?.dashboardCompatibility == true,
                wheelEnabled = niu?.wheelZoomEnabled == true,
                selectedPresetDigest = digest,
                currentVehicleDigest = currentDigest,
                otherBleSessionActive = otherBleSessionActive,
                setupBleActive = setupBleLink != null,
                independentNavigationActive = independentSession != null,
                testPattern = live.testPattern,
            )
        } else null
        wheelAuxiliaryDiagnosticGate.update(blocker)?.let { record(it) }
        if (!eligible || owner == null) {
            stopNiuWheelAuxiliaryLink("投屏、魔术轮或预设条件已结束")
            return
        }
        wheelAuxiliaryLink?.let { existing ->
            if (!existing.isReleased && wheelAuxiliaryOwner === owner && wheelAuxiliaryDigest == digest) return
            stopNiuWheelAuxiliaryLink("投屏会话或预设已变化")
        }
        val linkAddress = address ?: return
        val linkDigest = digest ?: return
        if (!NiuBleController.hasPermissions(applicationContext, NiuBleController.connectPermissions()) ||
            !niuSetupBleBluetoothEnabled(applicationContext)) {
            record("魔术轮蓝牙：缺少权限或蓝牙未开启，跳过辅助连接；Wi-Fi 投屏继续")
            return
        }
        val compatibilityTarget: () -> Pair<InstrumentModel, NiuSettings>? = {
            val live = state.value
            val model = live.model
            val independentState = niuIndependentStateFlow.value
            val independentActive = niuIndependent != null && independentState.running &&
                !independentState.pending && independentState.mode == NiuWifiSourceMode.NAVIGATION
            if (model != InstrumentModel.NIU_NXT_HYPER || live.testPattern ||
                (!live.outputRunning && !independentActive)) {
                null
            } else {
                runCatching { model to niuSettings(model) }.getOrNull()
            }
        }
        val link = NiuWheelAuxiliaryLink(
            applicationContext, niuBleLog, linkAddress, linkDigest,
            stillValid = {
                niuWheelAuxiliaryStillValid(linkDigest, linkAddress, owner) &&
                    wheelAuxiliaryLink != null && wheelAuxiliaryOwner === owner
            },
            compatibilityTarget = compatibilityTarget,
            onWheel = ::onNiuWheel,
        )
        wheelAuxiliaryLink = link
        wheelAuxiliaryOwner = owner
        wheelAuxiliaryDigest = linkDigest
        if (!link.begin()) {
            stopNiuWheelAuxiliaryLink("辅助连接未启动；Wi-Fi 投屏继续")
        }
    }

    private fun stopNiuWheelAuxiliaryLink(reason: String) {
        val link = wheelAuxiliaryLink
        wheelAuxiliaryLink = null
        wheelAuxiliaryOwner = null
        wheelAuxiliaryDigest = null
        link?.cancel(reason)
    }

    // MARK: - NIU auto stop on vehicle disconnect

    private val niuAutoStopPoll = object : Runnable {
        override fun run() {
            niuAutoStopScheduled = false
            if (!shouldSampleNiuAutoStop()) return
            sampleNiuAutoStop(SystemClock.elapsedRealtime())
            scheduleNiuAutoStopSampling()
        }
    }

    private fun shouldSampleNiuAutoStop(): Boolean =
        niuAutoStopOutputRunActive || niuAutoStopIndependentRunActive ||
            niuAutoStopBlePhotoActive || niuAutoStopBlePhotoRunActive ||
            bleIndependentSource != null || niuAutoStopPolicy.isArmed

    private fun scheduleNiuAutoStopSampling() {
        if (niuAutoStopScheduled || !shouldSampleNiuAutoStop()) return
        niuAutoStopScheduled = true
        main.postDelayed(niuAutoStopPoll, 250L)
    }

    private fun sampleNiuAutoStopNow() {
        if (!shouldSampleNiuAutoStop()) return
        sampleNiuAutoStop(SystemClock.elapsedRealtime())
    }

    private fun niuAutoStopAuxiliaryBleConnected(): Boolean =
        setupBleLink?.isConnected == true ||
            wheelAuxiliaryLink?.isConnected == true ||
            niuWifiOwner.isConnected()

    private fun niuAutoStopSnapshot(): NiuAutoStopSnapshot {
        val enabled = NiuAutoStopSettings.enabled(this)
        val live = state.value
        val model = live.model
        val selectedDigest = NiuBlePresets.selected(this)?.digest
        val bleLinkCurrent = niuAutoStopBleLinkConnected &&
            niuAutoStopBleLinkDigest != null && niuAutoStopBleLinkDigest == selectedDigest
        if (bleIndependentSource != null) {
            val indep = niuIndependentStateFlow.value
            return NiuAutoStopSnapshot(
                enabled = enabled,
                session = "ble:${indep.mode}:${model.name}:${selectedDigest.orEmpty()}",
                kind = NiuAutoStopKind.BLE_MAP,
                primary = NiuAutoStopLink.BLE,
                sessionActive = indep.running || indep.pending,
                primaryConnected = bleLinkCurrent && indep.connected,
                connected = if (bleLinkCurrent) setOf(NiuAutoStopLink.BLE) else emptySet(),
            )
        }
        if (model == InstrumentModel.NIU_BLE &&
            (niuAutoStopBlePhotoRunActive || niuAutoStopBlePhotoActive)) {
            val linkUp = bleLinkCurrent
            return NiuAutoStopSnapshot(
                enabled = enabled,
                session = "blephoto:$niuAutoStopBlePhotoRunId:${model.name}:${selectedDigest.orEmpty()}",
                kind = NiuAutoStopKind.BLE_PHOTO,
                primary = NiuAutoStopLink.BLE,
                sessionActive = niuAutoStopBlePhotoRunActive,
                primaryConnected = niuAutoStopBlePhotoActive && linkUp,
                connected = if (linkUp) setOf(NiuAutoStopLink.BLE) else emptySet(),
            )
        }
        val indep = niuIndependentStateFlow.value
        if (niuAutoStopIndependentRunActive || niuIndependent != null || indep.running || indep.pending) {
            val primaryConnected = niuIndependent != null && indep.connected && !indep.pending
            val links = buildSet {
                if (primaryConnected) add(NiuAutoStopLink.WIFI)
                if (niuAutoStopAuxiliaryBleConnected()) add(NiuAutoStopLink.BLE)
            }
            val session = "indep:$niuAutoStopIndependentRunId:${indep.mode.name}:${model.name}"
            return NiuAutoStopSnapshot(
                enabled = enabled,
                session = session,
                kind = NiuAutoStopKind.INDEPENDENT_WIFI,
                primary = NiuAutoStopLink.WIFI,
                sessionActive = niuAutoStopIndependentRunActive || indep.running || indep.pending,
                primaryConnected = primaryConnected,
                connected = links,
            )
        }
        if (niuAutoStopOutputRunActive && model.usesNiu && model != InstrumentModel.NIU_BLE) {
            val primaryConnected = live.outputRunning && live.connected && !live.connecting &&
                !live.testPattern && output != null
            val links = buildSet {
                if (primaryConnected) add(NiuAutoStopLink.WIFI)
                if (niuAutoStopAuxiliaryBleConnected()) add(NiuAutoStopLink.BLE)
            }
            return NiuAutoStopSnapshot(
                enabled = enabled,
                session = "output:$niuAutoStopOutputRunId:${model.name}:${selectedDigest.orEmpty()}",
                kind = NiuAutoStopKind.CARPLAY_WIFI,
                primary = NiuAutoStopLink.WIFI,
                sessionActive = true,
                primaryConnected = primaryConnected,
                connected = links,
            )
        }
        return NiuAutoStopSnapshot(enabled, null, null, null, false, false, emptySet())
    }

    private fun sampleNiuAutoStop(now: Long) {
        // Cheap disabled fast path: no preset/settings parsing while off.
        if (!NiuAutoStopSettings.enabled(this)) {
            if (niuAutoStopPolicy.isArmed) niuAutoStopPolicy.reset()
            if (niuAutoStopOutputRetryExhausted) {
                // Do not keep polling after retry exhaustion once the user turned auto stop off.
                niuAutoStopOutputRetryExhausted = false
                niuAutoStopOutputRunActive = false
            }
            return
        }
        val snap = niuAutoStopSnapshot()
        val due = niuAutoStopPolicy.update(
            enabled = snap.enabled,
            session = snap.session,
            primary = snap.primary,
            sessionActive = snap.sessionActive,
            primaryConnected = snap.primaryConnected,
            connected = snap.connected,
            now = now,
        )
        if (!due) return
        // Recheck the live session, setting and all links immediately before stopping.
        val fresh = niuAutoStopSnapshot()
        val stillDue = niuAutoStopPolicy.update(
            enabled = fresh.enabled,
            session = fresh.session,
            primary = fresh.primary,
            sessionActive = fresh.sessionActive,
            primaryConnected = fresh.primaryConnected,
            connected = fresh.connected,
            now = now,
        )
        if (!stillDue || fresh.session != snap.session) return
        if (niuAutoStopPolicy.confirmAndFire(fresh.session, fresh.enabled)) {
            performNiuAutoStop(fresh.kind)
        }
    }

    private fun performNiuAutoStop(kind: NiuAutoStopKind?) {
        record("自动停止 · 车辆连接已断开超过 3 秒")
        niuAutoStopPolicy.reset()
        when (kind) {
            NiuAutoStopKind.BLE_MAP, NiuAutoStopKind.INDEPENDENT_WIFI -> stopIndependentNiuSource()
            NiuAutoStopKind.BLE_PHOTO -> {
                niuAutoStopBlePhotoActive = false
                niuAutoStopBlePhotoRunActive = false
                // Run the normal full stop for the NIU BLE CarLife stream, not just hide the panel.
                if (state.value.carLifeRunning || source != null) stopCarLife()
                if (output != null) pauseOutput()
                niuAutoStopBleStopEventsFlow.tryEmit(Unit)
                record("自动停止 · 已停止蓝牙图片投屏")
            }
            NiuAutoStopKind.CARPLAY_WIFI -> {
                if (state.value.carLifeRunning || source != null) stopCarLife() else pauseOutput()
                if (output != null) pauseOutput()
                niuWifiOwner.stop()
                releaseNiuSetupBleLink()
                niuAutoStopOutputRetryExhausted = false
                niuAutoStopOutputRunActive = false
            }
            null -> Unit
        }
    }

    internal fun updateNiuBleLinkState(connected: Boolean, address: String?) {
        val digest = if (connected) address?.let(::niuBleDeviceDigest) else null
        val selected = NiuBlePresets.selected(this)?.digest
        val matched = digest != null && digest == selected
        niuAutoStopBleLinkConnected = matched
        niuAutoStopBleLinkDigest = if (matched) selected else null
        if (matched && niuAutoStopBlePhotoActive) {
            niuAutoStopBlePhotoRunActive = true
            sampleNiuAutoStopNow()
        } else if (matched && !niuAutoStopBlePhotoActive && niuAutoStopBlePhotoRunActive) {
            // The link returned after the photo stream ended: cancel pending auto stop.
            niuAutoStopBlePhotoRunActive = false
            niuAutoStopPolicy.disarm()
        }
        scheduleNiuAutoStopSampling()
    }

    internal fun updateNiuBlePhotoProjection(active: Boolean) {
        val selected = NiuBlePresets.selected(this)?.digest
        val linkOk = niuAutoStopBleLinkConnected && niuAutoStopBleLinkDigest == selected
        if (active) {
            if (!niuAutoStopBlePhotoActive || !niuAutoStopBlePhotoRunActive) {
                if (!niuAutoStopBlePhotoRunActive) niuAutoStopBlePhotoRunId++
                niuAutoStopBlePhotoActive = true
                niuAutoStopBlePhotoRunActive = true
            }
            if (linkOk) sampleNiuAutoStopNow()
        } else {
            niuAutoStopBlePhotoActive = false
            if (linkOk || !niuAutoStopPolicy.isArmed) {
                niuAutoStopBlePhotoRunActive = false
                niuAutoStopPolicy.disarm()
            }
        }
        scheduleNiuAutoStopSampling()
    }

    internal fun clearNiuBlePhotoProjection() {
        niuAutoStopBlePhotoActive = false
        niuAutoStopBlePhotoRunActive = false
        niuAutoStopPolicy.reset()
    }
    private val preview = VideoPreview()
    private val batteryPrefs by lazy { getSharedPreferences("bms_connection", MODE_PRIVATE) }
    private val batteryEnabledState by lazy { MutableStateFlow(batteryPrefs.getBoolean("enabled", false)) }
    internal val batteryEnabled get() = batteryEnabledState.asStateFlow()
    private val batteryDeviceState by lazy {
        val id = batteryPrefs.getString("id", null)
        val name = batteryPrefs.getString("name", null)
        val remembered = if (id != null && name != null) {
            RememberedBattery(id, name, batteryPrefs.getString("protocol", null))
        } else {
            getSharedPreferences("xiaoha_battery", MODE_PRIVATE).getString("device", null)
                ?.let { RememberedBattery("xiaoha/$it", it, null) }
        }
        MutableStateFlow(remembered)
    }
    internal val rememberedBattery get() = batteryDeviceState.asStateFlow()

    private val stopBatteryDiscoveryTask = Runnable { stopBatteryDiscovery() }
    private val recoverableBms = setOf(ReadOnlyBms.ANT.name, ReadOnlyBms.LUXING.name)
    private var antRetryDelay = 2000L
    private val retryAntBattery = Runnable { reconnectRememberedAnt() }

    private fun reconnectRememberedAnt() {
        val device = batteryDeviceState.value ?: return
        if (batteryEnabledState.value && device.protocol in recoverableBms) {
            if (device.protocol == ReadOnlyBms.LUXING.name) bms.rediscoverLuxing(device.id)
            else bms.reconnectAnt(device.id, device.name)
        }
    }

    internal fun resumeAntBattery() {
        main.removeCallbacks(retryAntBattery)
        antRetryDelay = 2000L
        reconnectRememberedAnt()
    }

    private fun scheduleAntRetry() {
        if (!batteryEnabledState.value || batteryDeviceState.value?.protocol !in recoverableBms) return
        main.removeCallbacks(retryAntBattery)
        main.postDelayed(retryAntBattery, antRetryDelay)
        antRetryDelay = (antRetryDelay * 2).coerceAtMost(30000L)
    }

    internal fun findBatteryDevices() {
        if (!batteryEnabledState.value) return
        main.removeCallbacks(retryAntBattery)
        bms.stopScan()
        bms.start()
        xiaoha.start()
        main.removeCallbacks(stopBatteryDiscoveryTask)
        main.postDelayed(stopBatteryDiscoveryTask, 15000)
    }

    internal fun stopBatteryDiscovery() {
        main.removeCallbacks(stopBatteryDiscoveryTask)
        bms.stopScan()
        if (batteryDeviceState.value?.id?.startsWith("xiaoha/") != true) xiaoha.stop(clearResults = false)
    }

    internal fun setBatteryReading(enabled: Boolean) {
        batteryPrefs.edit().putBoolean("enabled", enabled).apply()
        batteryEnabledState.value = enabled
        NiuDashData.selectBattery(if (enabled) batteryDeviceState.value?.id else null)
        batteryCard.setReadingEnabled(enabled, batteryDeviceState.value?.name)
        if (!enabled) {
            NiuDashData.clearBattery()
            main.removeCallbacks(retryAntBattery)
            main.removeCallbacks(stopBatteryDiscoveryTask)
            bms.stopScan()
            bms.disconnect()
            xiaoha.stop()
        }
    }

    internal fun rememberBattery(device: BmsDevice) {
        NiuDashData.clearBattery()
        if (!batteryEnabledState.value || bms.state.value.devices.none { it.device.address == device.device.address }) return
        val saved = batteryDeviceState.value
        val trial = device.protocol.requiresTrial &&
            (saved?.id != device.device.address || saved.protocol != device.protocol.name)
        main.removeCallbacks(retryAntBattery)
        if (!trial) {
            rememberBattery(RememberedBattery(device.device.address, device.label, device.protocol.name))
        } else {
            NiuDashData.selectBattery(null)
        }
        xiaoha.stop()
        batteryCard.read(device.label, null)
        bms.connect(device, trial)
    }

    internal fun confirmTrialBoard() {
        val current = bms.state.value
        val id = current.address ?: return
        val name = current.connected ?: return
        if (!batteryEnabledState.value) return
        val protocol = bms.confirmTrial() ?: return
        rememberBattery(RememberedBattery(id, name, protocol.name))
        batteryCard.read(name, current.reading)
    }

    internal fun rememberXiaoha(identity: String) {
        NiuDashData.clearBattery()
        rememberBattery(RememberedBattery("xiaoha/$identity", identity, null))
        bms.stopScan()
        bms.disconnect()
        batteryCard.read(identity, null)
        xiaoha.select(identity)
        xiaoha.start()
    }

    private fun rememberBattery(device: RememberedBattery) {
        main.removeCallbacks(retryAntBattery)
        antRetryDelay = 2000L
        batteryDeviceState.value = device
        batteryPrefs.edit().putString("id", device.id).putString("name", device.name)
            .putString("protocol", device.protocol).apply()
        NiuDashData.selectBattery(if (batteryEnabledState.value) device.id else null)
    }

    internal fun resumeRememberedBattery(): Boolean {
        val device = batteryDeviceState.value ?: return false
        if (!batteryEnabledState.value) return false
        if (device.protocol in recoverableBms) resumeAntBattery()
        else if (device.protocol == null) xiaoha.start()
        else bms.start { candidate ->
            if (candidate.device.address == device.id) {
                val saved = ReadOnlyBms.entries.firstOrNull { it.name == device.protocol }
                if (candidate.protocol == saved) rememberBattery(candidate)
                else if (candidate.sharedService && (saved == ReadOnlyBms.JBD || saved == ReadOnlyBms.TIANPOWER))
                    rememberBattery(candidate.copy(protocol = saved))
            }
        }
        return true
    }
    internal val batteryCard by lazy { BatteryCard(this, preview::setBatteryCard) }
    internal val batteryHistory by lazy { BatteryRideHistory(this) }
    internal val xiaoha: XiaohaBattery by lazy {
        XiaohaBattery(this) {
            val source = xiaoha.state.value
            val id = source.selected?.let { id -> "xiaoha/$id" }.orEmpty()
            if (id.isNotEmpty() && batteryEnabledState.value && batteryDeviceState.value?.id == id) {
                batteryCard.read("小哈", it)
                batteryHistory.read(id, it)
                NiuDashData.publishBattery(id, it)
            }
        }
    }
    internal val bms: BmsBattery by lazy {
        BmsBattery(this, ::scheduleAntRetry) {
            if (it != null && batteryDeviceState.value?.protocol in recoverableBms) {
                antRetryDelay = 2000L
            }
            val source = bms.state.value
            val address = source.address
            if (source.trial == null && batteryEnabledState.value && address != null && batteryDeviceState.value?.id == address) {
                batteryCard.read(source.connected.orEmpty(), it)
                batteryHistory.read(address, it)
                NiuDashData.publishBattery(address, it)
            } else if (source.trial != null) {
                NiuDashData.selectBattery(null)
            }
        }
    }
    private var previewSurface: Surface? = null
    private lateinit var p2p: P2pController
    private lateinit var profileAp: ProfileApController
    internal lateinit var vehicleBle: NinebotVehicleBle
        private set
    internal val thinkerRideScanner by lazy { ThinkerRideBle.Scanner(this) }
    internal val easyConnBleScanner by lazy { EasyConnBleLink.Scanner(this) }
    private var easyConnBleLink: EasyConnBleLink? = null
    private var route: P2pController.Route? = null
    private var apRoute = false
    private var bypassApRoute = false
    private var pendingProfileApSave: Triple<String, PanelAp, String>? = null
    private var selectedAp: Hotspot? = null
    private var inspection = 0
    private var source: CarLifeSession? = null
    private var output: InstrumentOutput? = null
    private var pendingCarLifeOutput = false
    @Volatile private var hotspotDecoderRecovery: NiuDecoderRecovery? = null
    private var dashboardSourceWatch: NiuDashboardSourceWatch? = null
    private data class PendingIndependent(val ticket: NiuPendingTicket, val consent: Intent?)

    private var niuIndependent: NiuIndependentSession? = null
    @Volatile private var bleIndependentSource: NiuBleIndependentSource? = null
    private var pendingIndependent: PendingIndependent? = null
    private var pendingIndependentTimeout: Runnable? = null
    private var pendingIndependentToken = 0L
    private val niuIndependentStateFlow = MutableStateFlow(NiuIndependentState())
    internal val niuIndependentState get() = niuIndependentStateFlow.asStateFlow()
    private var lastIndependentLog = ""
    private var browser: LanPreviewServer? = null
    @Volatile private var browserAvc: BrowserAvcFeed? = null
    private var browserUsesJpeg = false
    private var browserOwner = BrowserScreenOwner()
    private var rejectedCanvas: Pair<Int, Int>? = null
    private var wantedCanvas: Pair<Int, Int>? = null
    private var resizeTask: Runnable? = null
    private var lastResize = -10000L
    private var foreground = false
    private val backgroundKeepAlive by lazy {
        NiuBackgroundKeepAlive(this) { setBackgroundLocationKeepAlive(false) }
    }
    private val niuAutoMatchExecutor = Executors.newSingleThreadExecutor()
    private var niuAutoMatchGeneration = 0L
    private var niuAutoMatchPending = false
    private var niuPresetEditingActive = false
    private val niuCustomPrefs by lazy {
        getSharedPreferences(NIU_CUSTOM_PRESET_PREFS, MODE_PRIVATE)
    }
    @Volatile private var niuCustomPresetList: List<NiuCustomPreset> = emptyList()
    @Volatile private var activeNiuCustomPresetId: String? = null
    private var autoOutput = false
    private var promptedForInstrument = false
    private val recovery = TransportRecovery()
    private var needsVehicleNavigation = false
    private var vehicleNavigationReady = false
    private var canReconnectVehicleWifi = false
    private var pendingVehicleTarget: Target? = null
    private val settings by lazy { getSharedPreferences("projection", MODE_PRIVATE) }
    internal val niuJoinStore by lazy { NiuJoinStore(settings) }
    internal fun hasNiuJoinProfile(id: String) = settings.contains(id)
    private val niuJoin by lazy { NiuWifiJoin(getSystemService(ConnectivityManager::class.java), main) }
    internal val niuWifiConfirmation get() = niuJoin.confirmation
    private var niuTempHotspotController: NiuLocalHotspotController? = null
    private fun tempHotspotController(): NiuLocalHotspotController =
        niuTempHotspotController ?: NiuLocalHotspotController(
            backend = AndroidNiuLocalHotspotBackend(
                runCatching { getSystemService(WifiManager::class.java) }.getOrNull(),
                main,
            ),
            scheduler = HandlerNiuLocalHotspotScheduler(main),
        ).also { controller ->
            controller.onStatusChanged = { status ->
                main.post { handleNiuTempHotspotStatus(status) }
            }
            niuTempHotspotController = controller
        }

    private fun handleNiuTempHotspotStatus(status: NiuTempHotspotStatus) {
        when (status) {
            is NiuTempHotspotStatus.Ready -> record("本机临时热点已就绪")
            is NiuTempHotspotStatus.Starting -> record("正在启动本机临时热点")
            is NiuTempHotspotStatus.Failed -> record("临时热点启动失败或已停止 · 系统停止=" + status.systemStopped)
            else -> Unit
        }
        val failed = status as? NiuTempHotspotStatus.Failed ?: return
        val current = state.value
        val active = current.model.usesNiu && (current.outputRunning || current.connecting ||
            current.connected || current.carLifeRunning || output != null || niuJoin.pending || independentBusy())
        val message = niuTempHotspotLostMessage(active, failed.systemStopped) ?: return
        record(message)
        mutableState.update {
            it.copy(
                connection = message,
                output = if (it.outputRunning || it.connecting) message else it.output,
            )
        }
    }

    internal val niuTempHotspotState get() = tempHotspotController().status
    private val niuPhoneHotspotMemory = mutableMapOf<String, NiuJoinProfile>()
    private val niuPhoneHotspotTemporary = mutableSetOf<String>()
    private val niuAutoProvisionFlow = MutableStateFlow<NiuAutoProvisionRequest?>(null)
    internal val niuAutoProvisionRequest = niuAutoProvisionFlow.asStateFlow()
    private var niuAutoProvisionSeq = 0L

    internal fun niuSharedNetworks(): List<NiuJoinProfile> = runCatching { niuJoinStore.sharedNetworks() }.getOrDefault(emptyList())
    internal fun niuSelectedNetworkSsid(model: InstrumentModel, mode: NiuConnectionMode): String? {
        if (mode == NiuConnectionMode.PHONE_HOTSPOT) return niuPhoneHotspotDisplayProfile(model)?.name
        val key = niuJoinKey(model, mode) ?: return null
        return runCatching { niuJoinStore.read(key)?.name }.getOrNull()
    }

    internal fun saveNiuSharedNetwork(name: String, password: String, isOpen: Boolean, updating: String? = null,
                                      createdAsHotspot: Boolean = false):
        NiuJoinStore.SharedSaveResult = niuJoinStore.saveSharedNetwork(name, password, isOpen, updating, createdAsHotspot)
    internal fun deleteNiuSharedNetwork(ssid: String): Boolean = niuJoinStore.deleteSharedNetwork(ssid)
    /** Explicit use of a shared record in the current mode; never auto-joins or sends credentials. */
    internal fun useNiuSharedNetwork(model: InstrumentModel, mode: NiuConnectionMode, profile: NiuJoinProfile): Boolean {
        if (!model.usesNiu || !profile.valid()) return false
        if (mode == NiuConnectionMode.PHONE_HOTSPOT) {
            if (profile.password.isEmpty()) return false
            val result = saveNiuPhoneHotspot(model, profile)
            if (result == NiuPhoneHotspotSaveResult.FAILED || result == NiuPhoneHotspotSaveResult.INVALID) return false
            selectNiuAppHotspot(model, false)
            return true
        }
        val id = niuJoinKey(model, mode) ?: return false
        return runCatching {
            niuJoinStore.save(id, profile)
            if (niuHistorySaveAllowed(id)) niuJoinStore.rememberProfile(id, profile)
            notifyNiuPresetSelectionChanged()
            true
        }.getOrDefault(false)
    }

    internal fun niuPhoneHotspotProfile(model: InstrumentModel): NiuJoinProfile? {
        if (!model.usesNiu) return null
        val key = niuPhoneHotspotKey(model)
        niuPhoneHotspotMemory[key]?.let { return it }
        return runCatching { niuJoinStore.read(key) }.getOrNull()
            ?.takeIf { it.valid() && it.password.isNotEmpty() }
    }

    internal fun niuPhoneHotspotTemporary(model: InstrumentModel): Boolean =
        model.usesNiu && niuPhoneHotspotKey(model) in niuPhoneHotspotTemporary

    internal fun saveNiuPhoneHotspot(model: InstrumentModel, profile: NiuJoinProfile?): NiuPhoneHotspotSaveResult {
        if (!model.usesNiu) return NiuPhoneHotspotSaveResult.FAILED
        val key = niuPhoneHotspotKey(model)
        if (profile == null) {
            niuPhoneHotspotMemory.remove(key)
            niuPhoneHotspotTemporary.remove(key)
            val cleared = runCatching { niuJoinStore.save(key, null) }.isSuccess
            return if (cleared) NiuPhoneHotspotSaveResult.CLEARED else NiuPhoneHotspotSaveResult.FAILED
        }
        if (!profile.valid() || profile.password.isEmpty()) return NiuPhoneHotspotSaveResult.INVALID
        val persisted = runCatching { niuJoinStore.save(key, profile) }.isSuccess
        return if (persisted) {
            niuPhoneHotspotMemory.remove(key)
            niuPhoneHotspotTemporary.remove(key)
            NiuPhoneHotspotSaveResult.SAVED
        } else {
            niuPhoneHotspotMemory[key] = profile
            niuPhoneHotspotTemporary.add(key)
            NiuPhoneHotspotSaveResult.MEMORY_ONLY
        }
    }

    internal fun usesNiuAppHotspot(model: InstrumentModel): Boolean {
        val key = niuPhoneHotspotKey(model) + ".useTemporary"
        return if (settings.contains(key)) settings.getBoolean(key, true)
            else niuPhoneHotspotProfile(model) == null
    }

    internal fun selectNiuAppHotspot(model: InstrumentModel, enabled: Boolean) {
        if (!model.usesNiu) return
        settings.edit().putBoolean(niuPhoneHotspotKey(model) + ".useTemporary", enabled).apply()
        if (!enabled) releaseNiuTempHotspotIfUnused()
        notifyNiuPresetSelectionChanged()
    }

    internal fun niuPhoneHotspotDisplayProfile(model: InstrumentModel): NiuJoinProfile? =
        if (usesNiuAppHotspot(model)) niuTempHotspotController?.profile() else niuPhoneHotspotProfile(model)

    internal fun startNiuTempHotspot(mode: NiuConnectionMode? = null): Boolean {
        val model = state.value.model
        if (independentBusy()) {
            tempHotspotController().fail("小牛独立源正在启动或运行，请先停止后再创建热点。")
            return false
        }
        if (!usesNiuAppHotspot(model)) return false
        val requestedMode = mode ?: niuSettings(model).connectionMode
        if (!model.usesNiu || requestedMode != NiuConnectionMode.PHONE_HOTSPOT) {
            tempHotspotController().fail("当前连接方式不是手机热点，未创建临时热点。")
            return false
        }
        val check = niuLocalHotspotPreflight(this)
        if (check != NiuLocalHotspotPreflight.READY) {
            tempHotspotController().fail(check.message)
            return false
        }
        return tempHotspotController().start()
    }
    internal fun closeNiuTempHotspot(reason: String? = null): Boolean =
        niuTempHotspotController?.release(reason) == true
    internal fun releaseNiuTempHotspotIfUnused(reason: String? = null): Boolean =
        niuTempHotspotController?.releaseIfUnused(reason) == true
    internal fun niuTempHotspotProfile(): NiuJoinProfile? =
        if (usesNiuAppHotspot(state.value.model)) niuTempHotspotController?.profile() else null
    internal fun niuTempHotspotIdentity(profile: NiuJoinProfile?): Long? =
        niuTempHotspotController?.identityFor(profile)
    internal fun niuTempHotspotIdentityCurrent(identity: Long?): Boolean =
        niuTempHotspotController?.isCurrent(identity) == true
    internal fun adoptNiuTempHotspot(identity: Long?): Boolean =
        niuTempHotspotController?.adoptIdentity(identity) == true

    private fun niuPhoneHotspotRouteUsable(niu: NiuSettings): Boolean {
        // Neither a manual IP nor a previous successful route proves current BLE authorization.
        val session = niuValidatedProvider() ?: return false
        val setup = networkSetupFor(session) ?: return false
        val identity = niuSetupSendIdentity(NiuKqiCredentialVault.current(),
            NiuBlePresets.selected(this)?.digest) ?: return false
        if (!session.isReady() || setup.setupDeviceDigest != identity.deviceDigest ||
            !setup.matchesSetupProtocol(identity.credentials, NiuConnectionMode.PHONE_HOTSPOT)) return false
        if (route != null) return true
        val target = niuModeTarget(niu).trim()
        return target.isNotEmpty() && niuHotspotRoute(target).route != null
    }

    private var lastApVehicle: Pair<InstrumentModel, String>? = null
    private var dashboardAttempt: NiuNetworkSetupAttempt? = null

    internal fun shouldRecheckDashboard(model: InstrumentModel): Boolean {
        val digest = currentNiuVehicleDigest() ?: return false
        return lastApVehicle == (model to digest)
    }

    private fun needsDashboardSetup(model: InstrumentModel, niu: NiuSettings): Boolean {
        if (!niu.dashboardCompatibility) return false
        if (niuManualLocalOverride(niu) != null) return false
        if (shouldRecheckDashboard(model)) return true
        val key = niuJoinKey(model, niu.connectionMode) ?: return true
        val bound = runCatching { niuJoinStore.read(key) }.getOrNull() ?: return true
        return niuReadCurrentWifiSsid(this) != bound.name || niuDashboardWifiRoute(niu).route == null
    }

    private fun queueDashboardSetup(model: InstrumentModel, kind: NiuAutoStartKind): Boolean {
        if (independentBusy() || source != null || output != null || state.value.carLifeRunning ||
            state.value.outputRunning || state.value.connecting || niuJoin.pending) return false
        if (niuAutoProvisionFlow.value != null) return true
        if (kind is NiuAutoStartKind.Independent) selectNiuWifiSource(kind.mode)
        niuAutoProvisionFlow.value = NiuAutoProvisionRequest(
            ++niuAutoProvisionSeq, model, null, kind, NiuConnectionMode.DASHBOARD_WIFI,
        )
        val message = "正在通过已授权蓝牙准备仪表热点…"
        mutableState.update { it.copy(connection = message, output = message) }
        return true
    }

    private fun canAutoProvisionNiuPhone(model: InstrumentModel, niu: NiuSettings): Boolean =
        model.usesNiu && model != InstrumentModel.NIU_BLE &&
            niuManualLocalOverride(niu) == null &&
            niu.connectionMode == NiuConnectionMode.PHONE_HOTSPOT && !niuPhoneHotspotRouteUsable(niu)

    /** Explicit CarLife start intercept: queue one automatic provisioning before starting output. */
    internal fun requestNiuAutoProvisionForCarLife(
        withInstrument: Boolean,
        host: LocalCarLifeHost?,
    ): Boolean {
        val model = state.value.model
        if (!model.usesNiu || model == InstrumentModel.NIU_BLE) return false
        val niu = niuSettings(model)
        if (state.value.needsNiuModelSelection) return false
        if (niuManualLocalOverride(niu) != null) return false
        if (needsDashboardSetup(model, niu)) return queueDashboardSetup(model, NiuAutoStartKind.CarLife(withInstrument, host))
        if (niu.connectionMode != NiuConnectionMode.PHONE_HOTSPOT) return false
        record("手机热点配网预检 · " + model.title)
        val tempProfile = niuTempHotspotProfile()?.takeIf { it.valid() && it.password.isNotEmpty() }
        val manual = niuPhoneHotspotProfile(model)
        val autoSource = niuPhoneHotspotAutoSource(
            hasWorkingRoute = niuPhoneHotspotRouteUsable(niu),
            tempHotspotReady = tempProfile != null,
            manualProfileValid = manual != null,
            appHotspot = usesNiuAppHotspot(model),
        ) ?: return false
        if (independentBusy() || source != null || output != null || state.value.carLifeRunning ||
            state.value.connecting || niuJoin.pending) return false
        if (niuAutoProvisionFlow.value != null) return true
        val request = NiuAutoProvisionRequest(
            id = ++niuAutoProvisionSeq,
            model = model,
            manualProfile = if (autoSource == NiuPhoneHotspotAutoSource.MANUAL) manual else null,
            kind = NiuAutoStartKind.CarLife(withInstrument, host),
        )
        niuAutoProvisionFlow.value = request
        mutableState.update {
            it.copy(
                connection = if (request.manualProfile != null) "正在通过已授权蓝牙自动配网…" else "正在准备手机热点并自动配网…",
                output = if (request.manualProfile != null) "正在通过已授权蓝牙自动配网…" else "正在准备手机热点并自动配网…",
            )
        }
        return true
    }

    private fun queueIndependentNiuPhoneAutoProvision(
        model: InstrumentModel,
        niu: NiuSettings,
        mode: NiuWifiSourceMode,
        screenConsent: Intent?,
    ): Boolean {
        val tempProfile = niuTempHotspotProfile()?.takeIf { it.valid() && it.password.isNotEmpty() }
        val manual = niuPhoneHotspotProfile(model)
        val autoSource = niuPhoneHotspotAutoSource(
            hasWorkingRoute = niuPhoneHotspotRouteUsable(niu),
            tempHotspotReady = tempProfile != null,
            manualProfileValid = manual != null,
            appHotspot = usesNiuAppHotspot(model),
        ) ?: return false
        if (independentBusy() || source != null || output != null || state.value.carLifeRunning ||
            state.value.outputRunning || state.value.connecting || niuJoin.pending) return false
        if (niuAutoProvisionFlow.value != null) return false
        selectNiuWifiSource(mode)
        val request = NiuAutoProvisionRequest(
            id = ++niuAutoProvisionSeq,
            model = model,
            manualProfile = if (autoSource == NiuPhoneHotspotAutoSource.MANUAL) manual else null,
            kind = NiuAutoStartKind.Independent(mode, screenConsent),
        )
        niuAutoProvisionFlow.value = request
        val message = if (request.manualProfile != null) "正在通过已授权蓝牙自动配网…"
        else if (autoSource == NiuPhoneHotspotAutoSource.ACTIVE_TEMP) "正在使用已创建的临时热点自动配网…"
        else "正在创建手机热点并自动配网…"
        mutableState.update { it.copy(connection = message, output = message) }
        return true
    }

    internal fun cancelNiuAutoProvision(requestId: Long): Boolean {
        val request = niuAutoProvisionFlow.value ?: return false
        if (request.id != requestId) return false
        niuAutoProvisionFlow.value = null
        when (request.kind) {
            is NiuAutoStartKind.Independent -> {
                if (pendingIndependent == null && niuIndependent == null) {
                    mutableState.update {
                        it.copy(connecting = false, connection = "已取消自动配网", output = "已取消自动配网")
                    }
                    releaseForegroundIfIdle()
                }
            }
            is NiuAutoStartKind.CarLife -> {
                if (!state.value.carLifeRunning && source == null && output == null && route == null) {
                    mutableState.update {
                        it.copy(connecting = false, connection = "已取消自动配网", output = "已取消自动配网")
                    }
                    releaseForegroundIfIdle()
                }
            }
        }
        releaseNiuTempHotspotIfUnused()
        return true
    }

    internal fun clearNiuAutoProvision(requestId: Long): Boolean {
        val request = niuAutoProvisionFlow.value ?: return false
        if (request.id != requestId) return false
        niuAutoProvisionFlow.value = null
        return true
    }

    internal fun resumeNiuIndependentAfterAutoProvision(requestId: Long): Boolean {
        val request = niuAutoProvisionFlow.value ?: return false
        if (request.id != requestId) return false
        val kind = request.kind as? NiuAutoStartKind.Independent ?: return false
        val model = state.value.model
        val niu = niuSettings(model)
        if (model != request.model || !niuIndependentModelEligible(model) ||
            niu.connectionMode != request.mode ||
            (request.mode == NiuConnectionMode.DASHBOARD_WIFI && !niu.dashboardCompatibility) ||
            independentBusy() || source != null || output != null ||
            state.value.carLifeRunning || state.value.outputRunning ||
            state.value.connecting || niuJoin.pending) {
            return false
        }
        autoOutput = false
        selectNiuWifiSource(kind.mode)
        val token = ++pendingIndependentToken
        val ticket = NiuPendingTicket(
            token = token,
            mode = kind.mode,
            modelName = model.name,
            connectionMode = niu.connectionMode,
            startedAtElapsedMs = SystemClock.elapsedRealtime(),
        )
        pendingIndependent = PendingIndependent(ticket, kind.consent)
        schedulePendingIndependentTimeout(token)
        niuIndependentStateFlow.update {
            it.copy(
                mode = kind.mode,
                running = true,
                pending = true,
                connected = false,
                status = "正在启动小牛独立源（${kind.mode.title}）…",
                detail = "",
            )
        }
        keepRunning()
        val resolved = connectNiuAp(null)
        val current = pendingIndependent
        if (current == null && niuIndependent != null) return true
        if (!resolved) {
            if (current != null && current.ticket.token == ticket.token) {
                abortPendingIndependent("无法启动独立源：${state.value.output.ifBlank { "Wi-Fi 路由未就绪" }}")
            }
            return false
        }
        return pendingIndependent == null && niuIndependent != null
    }

    private fun releaseNiuTempHotspotOnLifecycle() {
        niuTempHotspotController?.let { controller ->
            runCatching { controller.release() }
        }
    }
    private var niuSetupJoinToken = 0
    private var niuJoinOwnerKey: String? = null
    private var niuJoinOwnerProfile: NiuJoinProfile? = null

    private fun clearNiuJoinOwner() {
        niuJoinOwnerKey = null
        niuJoinOwnerProfile = null
    }

    /** Drop the active join callback as well as any token-derived cleanup still queued. */
    private fun releaseNiuJoin() {
        niuSetupJoinToken++
        clearNiuJoinOwner()
        niuJoin.release()
    }

    private fun endNiuJoin(message: String) {
        releaseNiuJoin()
        clearLearnedNiuTarget()
        stopOutput(message)
        route = null
        apRoute = false
        mutableState.update { it.copy(connected = false, connecting = false, connection = message, output = message) }
        abortPendingIndependent(message, cancelJoin = false)
        if (niuIndependent != null) stopIndependentNiuSource()
    }

    private fun requestNiuWifi(model: InstrumentModel, mode: NiuConnectionMode): Boolean {
        val id = niuJoinKey(model, mode) ?: return false
        if (model.usesNiu) {
            autoMatchNiuCurrentWifiNow(model)
        }
        val profile = try {
            niuJoinStore.read(id) ?: return false
        } catch (_: Exception) {
            endNiuJoin("无法读取已保存的网络，请重新配置或移除预设")
            return true
        }
        val owner = niuJoinOwnerProfile
        val sameOwner = niuJoinOwnerKey == id && owner != null &&
            owner.name == profile.name && owner.password == profile.password
        if (niuJoin.network != null) {
            if (sameOwner) return false
            releaseNiuJoin()
        } else if (niuJoin.pending) {
            if (sameOwner) return true
            releaseNiuJoin()
        }
        val requestToken = ++niuSetupJoinToken
        niuJoinOwnerKey = id
        niuJoinOwnerProfile = profile
        mutableState.update { it.copy(connecting = true, connection = "正在请求指定 Wi-Fi，请留意系统确认…") }
        niuJoin.start(profile, dashboard = mode == NiuConnectionMode.DASHBOARD_WIFI, ready = {
            if (requestToken != niuSetupJoinToken) return@start
            if (state.value.model != model || niuSettings(model).connectionMode != mode) {
                endNiuJoin("车型或连接方式已变化，已取消入网")
            } else {
                mutableState.update { it.copy(connecting = false, connection = "已加入指定 Wi-Fi，正在核对仪表地址…") }
                if (!connectNiuAp() && requestToken == niuSetupJoinToken) releaseNiuJoin()
            }
        }, failed = { message, _ ->
            if (requestToken == niuSetupJoinToken) endNiuJoin(message)
        })
        return true
    }
    private var niuReconnectToken = 0
    private var niuReconnectAttempts = 0
    private var niuWheelIntegration: NiuWheelIntegration? = null
    private var niuLearnedTarget: NiuIpv4? = null
    private var niuLearnedMode: NiuConnectionMode? = null
    private var niuLearnedModel: InstrumentModel? = null
    private var niuLearnedProvider: NiuAuthorizedVehicleProjectionSession? = null
    private var niuLearnedGeneration: Long = -1L
    private var niuSetupTarget: NiuIpv4? = null
    private var niuSetupPeers: NiuPhonePeers? = null
    private var niuSetupMode: NiuConnectionMode? = null
    private var niuSetupModel: InstrumentModel? = null
    private var niuSetupProvider: NiuAuthorizedVehicleProjectionSession? = null
    private var niuSetupGeneration: Long = -1L
    private val niuVehicleAddressState = MutableStateFlow(NiuVehicleAddressUiState())
    internal val niuVehicleAddressStatus get() = niuVehicleAddressState.asStateFlow()

    override fun onCreate() {
        super.onCreate()
        widgetObserver = kotlinx.coroutines.CoroutineScope(Dispatchers.Main.immediate).launch {
            state.map { it.carLifeRunning to it.pictureReady }.distinctUntilChanged().collect { (active, ready) ->
                CarLifeWidget.session(this@ProjectionService, active, ready)
            }
        }
        NiuDiagnosticArchive.install(java.io.File(noBackupFilesDir, "Diagnostics"),
            getSharedPreferences("niu_diagnostic_export", MODE_PRIVATE).getBoolean("debug", false))
        NiuDiagnosticArchive.record("投屏服务启动 · ${BuildConfig.VERSION_NAME} · Git ${BuildConfig.GIT_COMMIT}")
        NiuNavigationStore.purgeLegacyStoredKey(this)
        niuIndependentStateFlow.value = NiuIndependentState(
            mode = NiuWifiSourcePrefs.selected(this),
            status = "CarLife 保持默认；选择独立源后可从此页开始",
        )

        niuCustomPresetList = NiuCustomPresetStore.load(niuCustomPrefs)
        val savedActiveCustom = NiuCustomPresetStore.activeId(niuCustomPrefs)
        activeNiuCustomPresetId = savedActiveCustom?.takeIf { id -> niuCustomPresetList.any { it.id == id } }
        if (savedActiveCustom != null && activeNiuCustomPresetId == null) {
            NiuCustomPresetStore.setActiveId(niuCustomPrefs, null)
        }
        val activeCustom = niuCustomPresetList.firstOrNull { it.id == activeNiuCustomPresetId }
        val savedName = settings.getString("model", null)
        val migratedModel = niuMigratedModel(savedName)
        // A transport profile is needed for canvas sizing even before the first selection.
        val pendingModel = settings.getBoolean("niu.needsFirstWifiModel",
            savedName == null && activeCustom == null &&
                !getSharedPreferences("niu_photo", MODE_PRIVATE)
                    .getBoolean(NiuProjectionRecommendation.WIFI_PRESET_SELECTED, false))
        if (pendingModel) settings.edit().putBoolean("niu.needsFirstWifiModel", true).apply()
        val savedModel = if (savedName == "PHONE") InstrumentModel.BROWSER
            else InstrumentModel.entries.find { it.name == savedName }
        val initialProfile = profiles().firstOrNull { it.id == settings.getString("selected_preset",null) }
        val initialModel = activeCustom?.model ?: migratedModel ?: savedModel?.takeUnless { it == InstrumentModel.IMPORTED && initialProfile == null } ?: InstrumentModel.NIU_NXT_HYPER
        if (activeCustom != null && settings.getString("model", null) != initialModel.name) {
            settings.edit().putString("model", initialModel.name).apply()
        }
        if (migratedModel != null) {
            settings.edit().putString("model", initialModel.name).apply()
            NiuSettingsStore.seedIfAbsent(settings, initialModel, niuMigrationSettings(initialModel))
        }
        val savedResKey = settings.getString("carlife_resolution_mode", null)
        val savedResMode = CarLifeResolutionMode.entries.find { it.name == savedResKey }
            ?: defaultCarLifeResolutionMode(initialModel)
        val (phoneW, phoneH) = phoneScreenSize()
        val initialNiu = if (initialModel.usesNiu) niuSettings(initialModel) else null
        val (canvasW, canvasH) = resolveCarLifeCanvas(
            savedResMode, initialModel, phoneW, phoneH,
            initialNiu?.toStreamProfile(initialModel),
            initialNiu?.aspectCompensation ?: NiuAspectCompensation.NONE,
            if (initialModel == InstrumentModel.NIU_BLE) niuBlePhotoSize() else 345 to 255,
        )
        mutableState.update {
            it.copy(fps = settings.getInt("fps", DEFAULT_CARLIFE_FPS).takeIf { fps -> fps in carLifeFrameRates } ?: DEFAULT_CARLIFE_FPS,
                resolutionMode = savedResMode,
                resolvedCanvasWidth = canvasW,
                resolvedCanvasHeight = canvasH,
                model = initialModel, imported = initialProfile.takeIf { initialModel == InstrumentModel.IMPORTED }, needsNiuWifiPreset = pendingModel, browserScreens = savedBrowserScreens(),
                browserSound = settings.getBoolean("browser_sound", false),
                showAllP2pDevices = settings.getBoolean("show_all_p2p_devices", false),
                vehicleLabel = settings.getString("vehicle_label", "").orEmpty(),
                thinkerRideDevice = settings.getString("thinkerride_address", null)?.let { address ->
                    ThinkerRideBle.Device(address, settings.getString("thinkerride_name", "ThinkerRide") ?: "ThinkerRide")
                },
                easyConnBleDevice = settings.getString("easyconn_ble_address", null)?.let { address ->
                    EasyConnBleLink.Device(address, settings.getString("easyconn_ble_name", "EasyConn") ?: "EasyConn")
                },
                backgroundLocationKeepAlive = NiuBackgroundKeepAlivePrefs.enabled(this),
                niuActiveCustomPresetId = activeCustom?.id,
                niuActiveCustomPresetName = activeCustom?.name)
        }
        vehicleBle = NinebotVehicleBle(this, ::record, ::vehicleNavigationChanged)
        vehicleBle.useSize(state.value.model)
        p2p = P2pController(this, object : P2pController.Listener {
            override fun log(message: String) {
                // NIU Wi-Fi modes that do not use Wi-Fi Direct ignore P2P controller
                // chatter (for example a stale "已断开 P2P" while stopping CarLife).
                if (!p2pStateRelevant()) return
                record(message)
            }
            override fun peers(peers: List<WifiP2pDevice>) = mutableState.update { it.copy(peers = peers) }
            override fun route(next: P2pController.Route?) {
                if (state.value.model.usesNiu) {
                    if (!niuP2pMode()) return
                    if (next != route) {
                        cancelNiuBleLaunchGate()
                        if (independentBusy()) stopIndependentNiuSource()
                        stopOutput()
                    }
                    route = next
                    apRoute = false
                    mutableState.update { it.copy(
                        connected = next != null,
                        connecting = false,
                        connection = next?.let {
                            "小牛 P2P 已连接 · ${it.remote().hostAddress}:11119"
                        } ?: it.connection,
                        output = if (next == null && autoOutput) "等待连接仪表" else it.output,
                    ) }
                    if (next != null) {
                        val key = state.value.model.name
                        settings.edit().putString("niu_p2p_target_name_" + key, next.target().name())
                            .putString("niu_p2p_target_mac_" + key, next.target().mac()).apply()
                        if (autoOutput) startOutput(false)
                    }
                    return
                }
                if (apRoute || bypassApRoute || state.value.model.usesEasyConnBle || !state.value.model.isInstrument) return
                if (next != route) stopOutput()
                if (route != null && next == null && !intentionallyDisconnected) autoBlocked = false
                intentionallyDisconnected = false
                route = next
                mutableState.update { it.copy(
                    connected = next != null, existingPeer = null, hotspot = null, testFinished = false,
                    connecting = false,
                    connection = next?.let { "P2P 已连接 · " + it.target().name() } ?: it.connection,
                    output = if (next == null && autoOutput) "等待连接仪表" else it.output,
                ) }
                if (next != null) {
                    val key = connectionKey(state.value.model)
                    settings.edit().putString("target_name_" + key, next.target().name())
                        .putString("target_mac_" + key, next.target().mac()).apply()
                    if (needsVehicleNavigation && vehicleNavigationReady && pendingVehicleTarget == next.target()) {
                        bindVehicleTarget(next.target())
                    }
                    pendingVehicleTarget = null
                    if (autoOutput) startOutput(false)
                }
            }
            override fun connectionStatus(message: String, connecting: Boolean) {
                if (state.value.model.usesNiu) {
                    if (!niuP2pMode()) return
                    mutableState.update { it.copy(connection = message, connecting = connecting) }
                    return
                }
                if (apRoute || bypassApRoute || state.value.model.usesEasyConnBle || !state.value.model.isInstrument) return
                mutableState.update { it.copy(connection = message, connecting = connecting,
                    pendingCarLifeStart = if (!connecting && route == null) false else it.pendingCarLifeStart) }
            }
        }, java.util.function.BooleanSupplier { p2pStateRelevant() })
        profileAp = ProfileApController(
            context = this,
            onLog = ::record,
            onStatus = { message, connecting ->
                if (!bypassApRoute || state.value.model != InstrumentModel.IMPORTED) return@ProfileApController
                mutableState.update {
                    it.copy(
                        connection = message,
                        connecting = connecting,
                        connected = route != null && !connecting,
                    )
                }
                if (!connecting && route == null) {
                    bypassApRoute = false
                    pendingProfileApSave = null
                }
            },
            onRoute = { next ->
                if (!bypassApRoute || state.value.model != InstrumentModel.IMPORTED) return@ProfileApController
                if (next != route) stopOutput()
                route = next
                apRoute = next != null
                if (next == null) {
                    bypassApRoute = false
                    pendingProfileApSave = null
                } else {
                    pendingProfileApSave?.let { (presetId, ap, pass) ->
                        if (next.target().name() == ap.ssid && next.target().mac().equals(ap.bssid, true)) {
                            settings.edit()
                                .putString("profile_ap_ssid_$presetId", ap.ssid)
                                .putString("profile_ap_bssid_$presetId", next.target().mac())
                                .putString("profile_ap_pass_$presetId", pass)
                                .apply()
                        }
                    }
                    pendingProfileApSave = null
                }
                mutableState.update {
                    it.copy(
                        connected = next != null,
                        existingPeer = null,
                        hotspot = null,
                        testFinished = false,
                        connecting = false,
                        connection = next?.let { r ->
                            "已连接仪表热点 · ${r.target().name()} (${r.remote().hostAddress})"
                        } ?: it.connection,
                        output = if (next == null && autoOutput) "等待连接仪表" else it.output,
                    )
                }
                if (next != null && autoOutput) startOutput(false)
            },
        )
        val notifications = getSystemService(NotificationManager::class.java)
        notifications.createNotificationChannel(NotificationChannel(CHANNEL, NiuLoc.tr("投屏会话"), NotificationManager.IMPORTANCE_LOW))
        batteryCard.setReadingEnabled(batteryEnabledState.value, batteryDeviceState.value?.name)
        NiuDashData.selectBattery(
            if (batteryEnabledState.value) batteryDeviceState.value?.id else null,
        )
        if (batteryEnabledState.value && NinebotVehicleBle.permissions(true).all {
                checkSelfPermission(it) == android.content.pm.PackageManager.PERMISSION_GRANTED
            }) resumeRememberedBattery()
    }

    override fun onBind(intent: Intent): IBinder = LocalBinder()

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP) {
            stopOutput()
            stopCarLife()
            stopIndependentNiuSource()
        }
        return START_NOT_STICKY
    }

    internal fun selectNiuWifiSource(mode: NiuWifiSourceMode) {
        if (niuIndependentStateFlow.value.running || niuIndependentStateFlow.value.pending ||
            niuIndependent != null || pendingIndependent != null) return
        val ble = state.value.model == InstrumentModel.NIU_BLE
        if (mode !in niuSourceModes(ble)) return
        NiuWifiSourcePrefs.select(this, mode, ble)
        niuIndependentStateFlow.update {
            it.copy(
                mode = mode,
                running = false,
                pending = false,
                connected = false,
                status = if (mode == NiuWifiSourceMode.CARLIFE) "CarLife 默认流程：请在首页或输出页启动 CarLife"
                else "未开始 · ${mode.summary}",
                detail = "",
            )
        }
    }

    internal fun reportNiuIndependentNotice(message: String) {
        niuIndependentStateFlow.update {
            if (it.running || it.pending) it else it.copy(status = message)
        }
    }

    private fun independentBusy(): Boolean =
        niuIndependent != null || pendingIndependent != null || niuIndependentStateFlow.value.running ||
            niuIndependentStateFlow.value.pending

    private fun takePendingIndependent(): PendingIndependent? {
        pendingIndependentTimeout?.let { main.removeCallbacks(it) }
        pendingIndependentTimeout = null
        val pending = pendingIndependent
        pendingIndependent = null
        // Dropping the only reference disposes a one-shot screen consent Intent.
        return pending
    }

    private fun abortPendingIndependent(reason: String, cancelJoin: Boolean = true): Boolean {
        cancelNiuBleLaunchGate(NiuBleGatePurpose.INDEPENDENT)
        stopNiuWheelAuxiliaryLink("独立投屏等待已取消")
        val hadPending = pendingIndependent != null
        takePendingIndependent()
        if (!hadPending) return false
        if (cancelJoin) {
            releaseNiuJoin()
            releaseNiuTempHotspotOnLifecycle()
            clearLearnedNiuTarget()
            if (!state.value.outputRunning && !state.value.connected) {
                apRoute = false
                route = null
            }
        }
        niuIndependentStateFlow.update {
            it.copy(running = false, pending = false, connected = false, status = reason, detail = "")
        }
        if (!niuAutoStopPolicy.isArmed) {
            niuAutoStopIndependentRunActive = false
            niuAutoStopPolicy.disarm()
        }
        mutableState.update { it.copy(connecting = false, output = reason, connection = "仪表未连接") }
        record("小牛独立源：$reason")
        releaseForegroundIfIdle()
        return true
    }

    private fun schedulePendingIndependentTimeout(token: Long) {
        pendingIndependentTimeout?.let { main.removeCallbacks(it) }
        val runnable = Runnable {
            val pending = pendingIndependent
            if (pending != null && pending.ticket.token == token) {
                abortPendingIndependent("等待 Wi-Fi 入网或路由超时，已取消独立源启动")
            }
        }
        pendingIndependentTimeout = runnable
        main.postDelayed(runnable, NIU_INDEPENDENT_PENDING_TIMEOUT_MS)
    }

    private fun pendingIndependentCurrent(pending: PendingIndependent? = pendingIndependent): Boolean {
        val item = pending ?: return false
        val model = state.value.model
        if (!niuIndependentModelEligible(model)) return false
        val currentMode = runCatching { niuSettings(model).connectionMode }.getOrNull() ?: return false
        return item.ticket.matches(model.name, currentMode, SystemClock.elapsedRealtime())
    }

    /**
     * Starts one independent NIU Wi-Fi source without touching CarLife. The route resolution
     * reuses the existing NIU Wi-Fi network/route selection; no CarLife session is created.
     */
    internal fun startIndependentNiuSource(mode: NiuWifiSourceMode, screenConsent: Intent? = null): Boolean {
        if (state.value.needsNiuModelSelection) return false
        if (mode == NiuWifiSourceMode.CARLIFE) return false
        val model = state.value.model
        if (model.usesNiu) record("启动独立投屏 · $mode · " + model.title + " · " + niuSettings(model).connectionTitle)
        val bleIndependent = model == InstrumentModel.NIU_BLE && mode in niuSourceModes(true)
        if (!bleIndependent && !niuIndependentModelEligible(model)) {
            reportNiuIndependentNotice("当前输出不是小牛 Wi-Fi 仪表，无法启动独立源")
            return false
        }
        if (independentBusy() || source != null || output != null || state.value.carLifeRunning ||
            state.value.outputRunning || state.value.connecting || niuJoin.pending) {
            reportNiuIndependentNotice("CarLife、其它连接或小牛独立源正在运行/等待，请先停止后再启动")
            return false
        }
        if (!bleIndependent && mode == NiuWifiSourceMode.SCREEN && screenConsent == null) {
            reportNiuIndependentNotice("需要先同意系统录屏授权，未开始手机整屏发送")
            return false
        }
        if ((mode == NiuWifiSourceMode.NAVIGATION || mode == NiuWifiSourceMode.DASHBOARD) &&
            !NiuRideTracker.hasPermission(this)) {
            reportNiuIndependentNotice("需要位置权限：请允许定位后再开始")
            return false
        }
        if (bleIndependent) return startBleIndependent(mode)
        if (model.usesNiu) {
            if (!niuAutoStopIndependentRunActive) {
                niuAutoStopIndependentRunId++
                niuAutoStopIndependentRunActive = true
            }
            scheduleNiuAutoStopSampling()
        }
        val niuBefore = niuSettings(model)
        if (needsDashboardSetup(model, niuBefore)) {
            return queueDashboardSetup(model, NiuAutoStartKind.Independent(mode, screenConsent))
        }
        if (canAutoProvisionNiuPhone(model, niuBefore)) {
            if (!usesNiuAppHotspot(model) && niuPhoneHotspotProfile(model) == null) {
                reportNiuIndependentNotice("请在 Wi-Fi 预设中选择系统热点网络")
                return false
            }
            if (niuAutoProvisionFlow.value != null) {
                reportNiuIndependentNotice("手机热点自动配网正在进行，请等待或先取消")
                return false
            }
            return queueIndependentNiuPhoneAutoProvision(model, niuBefore, mode, screenConsent)
        }
        autoOutput = false
        selectNiuWifiSource(mode)
        val existingRoute = route
        if (existingRoute != null) {
            launchIndependentNiu(mode, existingRoute, screenConsent)
            return true
        }
        val token = ++pendingIndependentToken
        val ticket = NiuPendingTicket(
            token = token,
            mode = mode,
            modelName = model.name,
            connectionMode = niuSettings(model).connectionMode,
            startedAtElapsedMs = SystemClock.elapsedRealtime(),
        )
        pendingIndependent = PendingIndependent(ticket, screenConsent)
        schedulePendingIndependentTimeout(token)
        niuIndependentStateFlow.update {
            it.copy(
                mode = mode,
                running = true,
                pending = true,
                connected = false,
                status = "正在等待 Wi-Fi 入网/路由就绪…（可点击停止取消）",
                detail = "",
            )
        }
        keepRunning()
        mutableState.update { it.copy(connecting = true, output = "正在准备小牛独立源 Wi-Fi 路由…") }
        val resolved = connectNiuAp(null)
        val pending = pendingIndependent
        if (pending != null && pending.ticket.token == token && pendingIndependentCurrent(pending) && route != null) {
            takePendingIndependent()
            launchIndependentNiu(pending.ticket.mode, route!!, pending.consent)
            return true
        }
        if (pending != null && pending.ticket.token == token) {
            if (!resolved) {
                val reason = "无法启动独立源：${state.value.output.ifBlank { "Wi-Fi 路由未就绪" }}"
                abortPendingIndependent(reason)
                return false
            }
            if (pendingIndependentCurrent(pending)) {
                // Async Wi-Fi join or address lookup is still pending; timeout and failure hooks own it.
                return true
            }
            abortPendingIndependent("车型、连接方式或等待状态已变化，已取消独立源启动")
            return false
        }
        // Pending may have been launched or aborted by a callback inside connectNiuAp.
        return pendingIndependent == null && niuIndependent != null
    }

    private fun independentP2pHost(): String? =
        route?.takeIf { !apRoute && niuP2pMode() }?.remote()?.hostAddress

    private fun launchIndependentNiu(mode: NiuWifiSourceMode, target: P2pController.Route, consent: Intent?) {
        val model = state.value.model
        val niu = runCatching { niuSettings(model) }.getOrNull()
        if (niu == null || !niu.p2pTransmitActive) {
            launchIndependentNiuNow(mode, target, consent, "")
            return
        }
        val started = withNiuDirectBleGate(NiuBleGatePurpose.INDEPENDENT) { outcome ->
            when (outcome.kind) {
                NiuBleGateOutcomeKind.BLOCKED, NiuBleGateOutcomeKind.CANCELLED -> {
                    record("小牛独立源启动已阻止（BLE 占用核验）：${outcome.message}")
                    niuIndependentStateFlow.update {
                        it.copy(
                            mode = mode,
                            running = false,
                            pending = false,
                            connected = false,
                            status = outcome.message,
                            detail = "",
                        )
                    }
                    val host = independentP2pHost()
                    mutableState.update {
                        it.withIndependentTransport(host, outcome.message, outcome.message).copy(
                            niuLinkStage = "BLE 占用核验未通过 · 未启动小牛 TCP",
                            niuBleGateNotice = "",
                        )
                    }
                    releaseForegroundIfIdle()
                }
                NiuBleGateOutcomeKind.READY, NiuBleGateOutcomeKind.UNVERIFIED -> {
                    record(if (outcome.kind == NiuBleGateOutcomeKind.READY) {
                        "小牛直连 BLE 核验通过：${outcome.message}"
                    } else {
                        "小牛直连 BLE 核验提示（未核验）：${outcome.message}"
                    })
                    launchIndependentNiuNow(mode, target, consent, outcome.message)
                }
            }
        }
        if (!started) {
            reportNiuIndependentNotice("已有小牛启动/BLE 占用核验正在进行，请稍候")
        }
    }

    private fun launchIndependentNiuNow(
        mode: NiuWifiSourceMode,
        target: P2pController.Route,
        consent: Intent?,
        gateNotice: String,
    ) {
        val model = state.value.model
        if (model.usesNiu) {
            autoMatchNiuCurrentWifiNow(model)
        }
        val niu = niuSettings(model)
        val cacheScope = if (niu.connectionMode == NiuConnectionMode.PHONE_HOTSPOT)
            phoneRouteScope(model) else null
        lateinit var session: NiuIndependentSession
        session = NiuIndependentSession(
            applicationContext,
            target,
            model,
            niu,
            mode,
            consent,
            initialArea = displayArea(model),
            dashboardRecovery = dashboardRecovery(model),
            phonePeers = if (niu.connectionMode == NiuConnectionMode.PHONE_HOTSPOT)
                phonePeers(model, target.local()) else null,
            onPhoneConfirmed = { host ->
                main.post {
                    if (niuIndependent === session) rememberPhoneHost(model, cacheScope, target, host)
                }
            },
            onState = { running, connected, status, detail ->
                main.post {
                    if (niuIndependent === session) {
                        niuIndependentStateFlow.update {
                            it.copy(
                                mode = mode,
                                running = running,
                                pending = false,
                                connected = connected,
                                status = status,
                                detail = detail,
                            )
                        }
                        if (status.isNotBlank() && status != lastIndependentLog) {
                            lastIndependentLog = status
                            record("小牛独立源 · ${mode.title} · $status")
                        }
                        if (!running) {
                            if (!niuAutoStopPolicy.isArmed) niuAutoStopIndependentRunActive = false
                            stopNiuWheelAuxiliaryLink("独立投屏已停止")
                            niuIndependent = null
                            syncBackgroundLocationKeepAlive()
                            if (apRoute) {
                                releaseNiuTempHotspotOnLifecycle()
                                clearLearnedNiuTarget()
                                if (niuJoin.pending || niuJoin.network != null) releaseNiuJoin()
                                apRoute = false
                                route = null
                            }
                            // A late stop callback must not resurrect a disconnected/replaced group.
                            val host = independentP2pHost()
                            val direct = niuP2pMode()
                            mutableState.update {
                                if (direct && host == null) it.copy(output = status)
                                else it.withIndependentTransport(host, status)
                            }
                            if (host != null && route == target) p2p.recheckAfterProjection()
                            releaseForegroundIfIdle()
                        }
                    }
                }
            },
            onLog = ::record,
            gateNotice = gateNotice,
        )
        niuIndependent = session
        scheduleNiuAutoStopSampling()
        syncBackgroundLocationKeepAlive()
        val host = independentP2pHost()
        mutableState.update {
            it.withIndependentTransport(host, "小牛独立源（${mode.title}）正在启动…", it.connection)
                .copy(niuBleGateNotice = gateNotice)
        }
        niuIndependentStateFlow.update {
            it.copy(
                mode = mode,
                running = true,
                pending = false,
                connected = false,
                status = "正在启动独立发送…",
                detail = "",
            )
        }
        keepRunning()
        syncNiuWheelAuxiliaryLink()
        session.start()
    }

    internal fun niuIndependentPageSettings(model: InstrumentModel): NiuSettings {
        if (model != InstrumentModel.NIU_BLE) return niuSettings(model)
        val options = niuBlePhotoOptions()
        return NiuSettings(width = options[NiuPhotoField.WIDTH], height = options[NiuPhotoField.HEIGHT],
            aspectCompensation = options.compensation)
    }

    private fun startBleIndependent(mode: NiuWifiSourceMode): Boolean {
        if (NiuBlePresets.selected(this) == null) {
            reportNiuIndependentNotice("请先在首页选择蓝牙预设，再开始独立投屏")
            return false
        }
        selectNiuWifiSource(mode)
        val session = NiuBleIndependentSource(applicationContext, mode, niuBlePhotoOptions())
        bleIndependentSource = session
        return try {
            keepRunning()
            if (mode == NiuWifiSourceMode.SCREEN) {
                // No location, capture or stored consent here. Wait for the user's
                // explicit share action in NiuLivePhotos after vehicle authorization.
                niuIndependentStateFlow.update {
                    it.copy(running = true, status = "连接仪表后，请在首页点「共享手机屏幕并连续发送」")
                }
                scheduleNiuAutoStopSampling()
                return true
            }
            NiuNavigationStore.restoreOpenMeteoWeatherConsent(this)
            if (mode == NiuWifiSourceMode.DASHBOARD) {
                NiuKqiCredentialVault.refreshBoundVehicle(applicationContext)
                NiuNavigationStore.setDashboardProjectionWeatherActive(true)
            } else {
                NiuNavigationStore.restoreMapAppearance(this, InstrumentModel.NIU_BLE)
                NiuNavigationStore.setMapProjectionWeatherActive(true)
            }
            NiuRideTracker.setProjection(this, true)
            NiuRideLocationService.stopRequest = {
                main.post { if (bleIndependentSource === session) stopIndependentNiuSource() }
            }
            check(NiuRideLocationService.start(this))
            niuIndependentStateFlow.update { it.copy(running = true, status = if (mode == NiuWifiSourceMode.DASHBOARD)
                "骑行仪表已启动，等待蓝牙仪表确认" else "地图已启动，等待蓝牙仪表确认") }
            scheduleNiuAutoStopSampling()
            true
        } catch (error: Exception) {
            stopIndependentNiuSource()
            reportNiuIndependentNotice("蓝牙独立投屏启动失败，请检查权限")
            false
        }
    }

    internal fun currentBleIndependentFrame(): NiuBleFrame? {
        val session = bleIndependentSource ?: return null
        return session.frame().takeIf { session === bleIndependentSource }
    }

    internal fun bleIndependentEndCallback(): (() -> Unit)? {
        val session = bleIndependentSource ?: return null
        return {
            if (session === bleIndependentSource) {
                niuIndependentStateFlow.update { it.copy(connected = false, status = "蓝牙发送已停止，可重新发送或停止投屏") }
                scheduleNiuAutoStopSampling()
            }
        }
    }

    internal fun confirmBleIndependentFrame() {
        if (bleIndependentSource != null && !niuIndependentStateFlow.value.connected) {
            niuIndependentStateFlow.update { it.copy(connected = true, status = "蓝牙仪表已确认投屏画面") }
            sampleNiuAutoStopNow()
            scheduleNiuAutoStopSampling()
        }
    }

    internal fun stopIndependentNiuSource() {
        niuAutoStopIndependentRunActive = false
        niuAutoStopPolicy.reset()
        stopNiuWheelAuxiliaryLink("独立投屏已停止")
        bleIndependentSource?.let { session ->
            bleIndependentSource = null
            if (session.mode != NiuWifiSourceMode.SCREEN) {
                NiuRideLocationService.stopRequest = null
                NiuRideLocationService.stop(this)
                NiuRideTracker.setProjection(this, false)
                NiuNavigationStore.onIndependentProjectionStopped()
            }
            niuIndependentStateFlow.update {
                it.copy(running = false, pending = false, connected = false, status = "蓝牙独立投屏已停止", detail = "")
            }
            releaseForegroundIfIdle()
            return
        }
        if (cancelNiuBleLaunchGate(NiuBleGatePurpose.INDEPENDENT)) {
            niuIndependentStateFlow.update {
                it.copy(running = false, pending = false, connected = false, status = "已停止独立发送", detail = "")
            }
            mutableState.update {
                it.copy(connecting = false, output = "已取消 BLE 占用核验，未启动独立源",
                    niuBleGateNotice = "")
            }
            releaseForegroundIfIdle()
            return
        }
        if (pendingIndependent != null) {
            abortPendingIndependent("已取消等待 Wi-Fi 入网/路由")
        }
        val session = niuIndependent
        if (session == null) {
            if (niuIndependentStateFlow.value.running) {
                niuIndependentStateFlow.update {
                    it.copy(running = false, pending = false, connected = false, status = "已停止独立发送", detail = "")
                }
                releaseForegroundIfIdle()
            }
            return
        }
        niuIndependentStateFlow.update { it.copy(status = "正在停止独立发送…", pending = false) }
        session.stop()
    }

    private var autoBlocked = false
    private var intentionallyDisconnected = false
    internal fun setAutomatic(enabled: Boolean) {
        intentionallyDisconnected = false
        autoBlocked = false
        settings.edit().putBoolean("auto_start_" + state.value.model.name, enabled).apply()
    }

    internal fun automatic(model: InstrumentModel) = model.canProbe &&
        settings.getBoolean("auto_start_" + model.name, false)

    private fun boundPeer(model: InstrumentModel): Target? {
        val name = settings.getString("target_name_" + connectionKey(model), null) ?: return null
        val mac = settings.getString("target_mac_" + connectionKey(model), null) ?: return null
        return runCatching { Target(name, mac) }.getOrNull()
    }

    internal fun rememberedPeer(model: InstrumentModel = state.value.model): Target? = boundPeer(model)

    /** 力刻档：用记住的 P2P 仪表直接发起连接/复用现有组，省去每次扫描再点选。 */
    internal fun connectRememberedPeer(launchWhenReady: Boolean = false): Boolean {
        val model = state.value.model
        if (model != InstrumentModel.LIKEMOTO || route != null || state.value.connecting) return false
        val target = boundPeer(model) ?: return false
        if (!model.matches(target.name())) return false
        p2p.connect(target, true)
        if (!state.value.connecting && route == null) return false
        mutableState.update { it.copy(pendingCarLifeStart = launchWhenReady) }
        return true
    }

    // Automatic checks reuse existing groups. Only the opted-in Gobi may reconnect its exact saved peer.
    internal suspend fun instrumentReady(canInspect: Boolean): Boolean {
        val model = state.value.model
        if (!automatic(model) || source != null || output != null || state.value.connecting) return false
        val current = route
        if (current == null) {
            if (autoBlocked) return false
            val peer = boundPeer(model)
            if (canInspect && peer != null) {
                val found = kotlinx.coroutines.CompletableDeferred<Target?>()
                p2p.inspect { found.complete(it) }
                val actual = kotlinx.coroutines.withTimeoutOrNull(1000) { found.await() }
                if (model != state.value.model || source != null || output != null || route != null ||
                    state.value.connecting || !automatic(model) || autoBlocked) return false
                if (model == InstrumentModel.LIKEMOTO && found.isCompleted && actual == null && model.matches(peer.name())) {
                    connectRememberedPeer()
                    return false
                }
                if (actual != null) {
                    if (actual == peer && model.matchesP2p(actual.name(), state.value.showAllP2pDevices))
                        p2p.connect(peer, true, true)
                    return false
                }
            }
            val identity = settings.getString("hotspot_" + connectionKey(model), null)
            if (model.supportsAp && identity != null) {
                val ap = selectedHotspot(model)
                if (ap != null && ap.identity == identity) connectInstrumentAp(ap, instrumentGateway())
            }
            return false
        }
        if (autoBlocked || !apRoute && current.target() != boundPeer(model)) return false
        if (apRoute) {
            val saved = settings.getString("hotspot_" + connectionKey(model), null) ?: return false
            if (selectedHotspot(model)?.identity != saved) return false
        }
        val verified = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            verifyInstrument(model, current, packageName)
        }
        if (apRoute && (selectedAp == null || selectedHotspot(model) != selectedAp)) return false
        if (verified && route === current && state.value.model == model && automatic(model) &&
            !autoBlocked && source == null && output == null && !state.value.connecting) {
            autoBlocked = true
            return true
        }
        return false
    }

    internal fun scan() {
        if (!state.value.model.supportsPeer || route != null || apRoute || state.value.connecting) return
        if (state.value.model.usesNiu && !niuP2pMode()) return
        p2p.scan()
        inspectConnections()
    }

    /** Quick setup Wi-Fi Direct uses the existing P2P scan without changing the active output preset. */
    internal fun scanNiuQuickDirect() {
        if (route != null || apRoute || state.value.connecting) return
        p2p.scan()
    }

    internal fun niuQuickP2pTarget(model: InstrumentModel): Pair<String, String>? {
        if (!model.usesNiu || model == InstrumentModel.NIU_BLE) return null
        val name = settings.getString("niu_p2p_target_name_" + model.name, null)?.trim().orEmpty()
        val mac = settings.getString("niu_p2p_target_mac_" + model.name, null)?.trim().orEmpty()
        val target = runCatching { Target(name, mac) }.getOrNull() ?: return null
        return target.name() to target.mac()
    }

    internal fun selectNiuQuickP2pTarget(model: InstrumentModel, device: WifiP2pDevice): Boolean {
        if (!model.usesNiu || model == InstrumentModel.NIU_BLE) return false
        val target = runCatching {
            Target(device.deviceName.orEmpty(), device.deviceAddress.orEmpty())
        }.getOrNull() ?: return false
        settings.edit()
            .putString("niu_p2p_target_name_" + model.name, target.name())
            .putString("niu_p2p_target_mac_" + model.name, target.mac())
            .apply()
        return true
    }

    internal fun setShowAllP2pDevices(enabled: Boolean) {
        settings.edit().putBoolean("show_all_p2p_devices", enabled).apply()
        mutableState.update { it.copy(showAllP2pDevices = enabled) }
    }

    internal fun profiles(): List<VehicleProfile> = settings.all.mapNotNull { (key,value) ->
        if (!key.startsWith("external_preset_") || value !is String) null
        else runCatching { readVehicleProfiles(value).single() }.getOrNull()
    }.sortedBy { it.name }

    internal fun saveProfiles(items: List<VehicleProfile>) {
        val old = profiles().associateBy { it.id }
        require(items.isNotEmpty() && (old.keys + items.map { it.id }).size <= 48 && state.value.canChangeModel && !independentBusy())
        val edit = settings.edit()
        items.forEach {
            require((old[it.id]?.revision ?: 0) <= it.revision)
            if (old[it.id]?.raw?.toString() != it.raw.toString()) {
                edit.remove("profile_ap_ssid_" + it.id)
                    .remove("profile_ap_bssid_" + it.id)
                    .remove("profile_ap_pass_" + it.id)
            }
            edit.putString("external_preset_" + it.id,it.raw.toString())
        }
        edit.apply()
        selectModel(InstrumentModel.IMPORTED,items.first())
    }

    internal fun removeProfile(item: VehicleProfile) {
        if (!state.value.canChangeModel || independentBusy()) return
        if (state.value.imported?.id == item.id) selectModel(InstrumentModel.BROWSER)
        forgetProfileAp(item.id)
        settings.edit().remove("external_preset_" + item.id).apply()
    }

    private fun markExplicitWifiPreset() {
        settings.edit().putBoolean("niu.needsFirstWifiModel", false).apply()
        mutableState.update { it.copy(needsNiuWifiPreset = false) }
        getSharedPreferences("niu_photo", MODE_PRIVATE).edit()
            .putBoolean(NiuProjectionRecommendation.WIFI_PRESET_SELECTED, true).apply()
    }

    internal fun applyNiuRecommendation(advice: NiuProjectionRecommendation): Boolean {
        val model = advice.model ?: return false
        if (independentBusy() || !niuIndependentModelEligible(model) || source != null || output != null || route != null ||
            state.value.connecting || state.value.connected) return false
        val preset = NiuProjectionRecommendation.settingsFor(model, niuBuiltinSettings(model), advice.preferredMode)
        selectModel(model)
        return applyNiuSettings(model, preset, resetDisplayArea = false, manual = false)
            .also { if (it) markExplicitWifiPreset() }
    }

    // Only explicit taps on these stock profiles should reset their connection route.
    internal fun selectNiuBuiltin(model: InstrumentModel): Boolean {
        if (!canEditNiuPresets()) return false
        selectModel(model)
        if (state.value.model != model || activeNiuCustomPresetId != null) return false
        markExplicitWifiPreset()
        val builtIn = niuBuiltinSettings(model)
        val selected = builtIn.forBuiltinSelection(model)
        return selected == builtIn || applyNiuSettings(model, selected, resetDisplayArea = false, manual = false)
    }

    internal fun selectModel(model: InstrumentModel, imported: VehicleProfile? = null) = switchModel(model, null, imported)

    private fun switchModel(model: InstrumentModel, custom: NiuCustomPreset?, imported: VehicleProfile? = null) {
        if (state.value.model != model) cancelNiuBleLaunchGate()
        if (pendingIndependent != null) {
            abortPendingIndependent("车型已切换，已取消独立源启动")
        }
        if (niuIndependent != null || niuIndependentStateFlow.value.running || niuIndependentStateFlow.value.pending) return
        if (source != null || output != null || !state.value.canChangeModel) return
        if ((model == InstrumentModel.IMPORTED) != (imported != null)) return
        if (state.value.model == model && state.value.imported == imported && activeNiuCustomPresetId == custom?.id) return
        cancelNiuCurrentWifiAutoMatch()
        activeNiuCustomPresetId = custom?.id
        NiuCustomPresetStore.setActiveId(niuCustomPrefs, custom?.id)
        niuReconnectToken++
        clearNiuRetryTimer()
        releaseNiuJoin()
        releaseNiuTempHotspotOnLifecycle()
        clearLearnedNiuTarget()
        autoOutput = false
        endVehicleNavigation()
        if (state.value.model.supportsVehicleBle) vehicleBle.cancelPairing()
        disconnect()
        autoBlocked = false
        if (state.value.model.usesEasyConnBle) easyConnBleScanner.stop()
        if (state.value.model.usesThinkerRide) thinkerRideScanner.stop()
        val mode = if (settings.getString("carlife_resolution_mode", null) == null) {
            defaultCarLifeResolutionMode(model)
        } else state.value.resolutionMode
        val (canvasW, canvasH) = resolvedCanvasFor(mode, model)
        mutableState.update {
            it.copy(model = model, imported = imported, niuActiveCustomPresetId = custom?.id, niuActiveCustomPresetName = custom?.name,
                resolutionMode = mode, resolvedCanvasWidth = canvasW, resolvedCanvasHeight = canvasH,
                peers = emptyList(), existingPeer = null, hotspot = null, connecting = false, connected = false,
                lastReplyMs = 0, outputFailure = null, testFinished = false, connection = "仪表未连接", output = "投屏未开始")
        }
        vehicleBle.useSize(model)
        settings.edit().putString("model", model.name).putString("selected_preset",imported?.id).apply()
    }

    internal fun scanThinkerRide() {
        if (state.value.model.usesThinkerRide && output == null) thinkerRideScanner.start()
    }

    internal fun selectThinkerRideDevice(device: ThinkerRideBle.Device) {
        if (!state.value.model.usesThinkerRide || output != null || device !in thinkerRideScanner.state.value.devices) return
        thinkerRideScanner.stop()
        settings.edit().putString("thinkerride_address", device.address).putString("thinkerride_name", device.name).apply()
        mutableState.update { it.copy(thinkerRideDevice = device) }
        if (autoOutput) prepareInstrument(canReconnectVehicleWifi)
    }

    internal fun scanEasyConnBle(includeAllNamed: Boolean = false) {
        if (state.value.model.usesEasyConnBle && !state.value.connecting && !state.value.connected) {
            easyConnBleScanner.start(includeAllNamed)
        }
    }

    internal fun connectEasyConnBle(device: EasyConnBleLink.Device) {
        if (!state.value.model.usesEasyConnBle || state.value.connecting || route != null) return
        easyConnBleScanner.stop()
        settings.edit()
            .putString("easyconn_ble_address", device.address)
            .putString("easyconn_ble_name", device.name)
            .apply()
        val phoneId = settings.getString("easyconn_ble_phone_id", null)
            ?: java.util.UUID.randomUUID().toString().also { id ->
                settings.edit().putString("easyconn_ble_phone_id", id).apply()
            }
        mutableState.update { it.copy(easyConnBleDevice = device, connecting = true, connected = false) }
        easyConnBleLink?.close()
        lateinit var link: EasyConnBleLink
        link = EasyConnBleLink(
            context = applicationContext,
            device = device,
            phoneId = phoneId,
            onStatus = { message, connecting ->
                if (easyConnBleLink === link) {
                    mutableState.update { it.copy(connection = message, connecting = connecting) }
                }
            },
            onLog = ::record,
            onRoute = { next ->
                if (easyConnBleLink !== link) return@EasyConnBleLink
                if (next != route) stopOutput()
                apRoute = false
                route = next
                mutableState.update {
                    it.copy(
                        connected = true,
                        connecting = false,
                        connection = "已连接 ${device.name} (${next.remote().hostAddress})",
                    )
                }
                if (autoOutput) startOutput(false)
            },
            onFailed = { reason ->
                if (easyConnBleLink !== link) return@EasyConnBleLink
                easyConnBleLink = null
                stopOutput()
                route = null
                mutableState.update {
                    it.copy(
                        connected = false,
                        connecting = false,
                        connection = reason,
                        output = if (autoOutput) "等待连接仪表" else it.output,
                    )
                }
            },
        )
        easyConnBleLink = link
        link.start()
    }

    internal fun connect(device: WifiP2pDevice) {
        if (independentBusy()) {
            record("小牛独立源正在启动或运行，请先停止后再连接 P2P 仪表")
            return
        }
        val current = state.value
        if (route != null || current.connecting) return
        val niuP2p = current.model.usesNiu && niuP2pMode()
        if (!niuP2p && !current.model.matchesP2p(device.deviceName, current.showAllP2pDevices)) return
        runCatching { Target(device.deviceName.orEmpty(), device.deviceAddress.orEmpty()) }
            .onSuccess {
                if (needsVehicleNavigation && vehicleNavigationReady) pendingVehicleTarget = it
                p2p.connect(it, false)
            }
            .onFailure { record("设备缺少完整名称或地址") }
    }

    internal fun reusePeer(peer: Target) {
        val current = state.value
        if (route != null || current.connecting || current.existingPeer != peer ||
            !current.model.matchesP2p(peer.name(), current.showAllP2pDevices)) return
        if (needsVehicleNavigation && vehicleNavigationReady) pendingVehicleTarget = peer
        p2p.connect(peer, false, true)
    }

    internal fun disconnect() {
        niuReconnectToken++
        cancelNiuBleLaunchGate()
        if (pendingIndependent != null) {
            abortPendingIndependent("仪表已断开，已取消独立源启动")
        }
        if (niuIndependent != null || niuIndependentStateFlow.value.running) {
            stopIndependentNiuSource()
        }
        clearNiuRetryTimer()
        niuWifiOwner.stop()
        stopNiuWheelAuxiliaryLink("连接已停止")
        releaseNiuSetupBleLink()
        releaseNiuTempHotspotOnLifecycle()
        intentionallyDisconnected = route != null && !apRoute
        autoBlocked = true
        inspection++
        selectedAp = null
        pendingVehicleTarget = null
        mutableState.update { it.copy(existingPeer = null, hotspot = null, peers = emptyList(), testFinished = false, outputFailure = null, pendingCarLifeStart = false) }
        if (niuJoin.pending || niuJoin.network != null) {
            endNiuJoin("仪表未连接")
            return
        }
        clearLearnedNiuTarget()
        val bleLink = easyConnBleLink
        if (bleLink != null) {
            easyConnBleLink = null
            bleLink.close()
            stopOutput()
            apRoute = false
            route = null
            mutableState.update { it.copy(connected = false, connecting = false, connection = "仪表未连接") }
            return
        }
        if (bypassApRoute || profileAp.isActive) {
            pendingProfileApSave = null
            stopOutput()
            bypassApRoute = false
            apRoute = false
            route = null
            profileAp.disconnect()
            mutableState.update { it.copy(connected = false, connecting = false, connection = "仪表未连接") }
            return
        }
        if (!apRoute) {
            p2p.disconnect()
            return
        }
        stopOutput()
        apRoute = false
        route = null
        mutableState.update { it.copy(connected = false, connection = "仪表未连接") }
    }

    internal fun rememberedProfileAp(presetId: String): Pair<PanelAp, String>? {
        val ssid = settings.getString("profile_ap_ssid_$presetId", null) ?: return null
        val bssid = settings.getString("profile_ap_bssid_$presetId", null) ?: return null
        val pass = settings.getString("profile_ap_pass_$presetId", null) ?: return null
        if (!validWpa2(pass) || runCatching { Target(ssid, bssid) }.isFailure) return null
        return PanelAp(ssid, bssid) to pass
    }

    internal fun forgetProfileAp(presetId: String) {
        settings.edit()
            .remove("profile_ap_ssid_$presetId")
            .remove("profile_ap_bssid_$presetId")
            .remove("profile_ap_pass_$presetId")
            .apply()
    }

    internal fun connectProfileAp(ap: PanelAp, passphrase: String, remember: Boolean = true) {
        val current = state.value
        val preset = current.imported
        if (current.model != InstrumentModel.IMPORTED || preset?.rules == null || route != null || current.connecting) return
        val wanted = runCatching { Target(ap.ssid, ap.bssid) }.getOrNull()
        if (wanted == null) {
            mutableState.update { it.copy(connection = "仪表热点名称或 BSSID 无效") }
            return
        }
        if (preset.wifi?.matchesHotspot(wanted.name(), wanted.mac()) == false) {
            mutableState.update { it.copy(connection = "热点与当前车型预设的配网信息不匹配") }
            return
        }
        if (!validWpa2(passphrase)) {
            mutableState.update { it.copy(connection = "Wi-Fi 密码须为 8–63 位可见 ASCII 字符") }
            return
        }
        inspection++
        p2p.disconnect()
        selectedAp = null
        apRoute = false
        bypassApRoute = true
        if (!remember) forgetProfileAp(preset.id)
        pendingProfileApSave = if (remember) Triple(preset.id, PanelAp(wanted.name(), wanted.mac()), passphrase) else null
        mutableState.update { it.copy(existingPeer = null, hotspot = null, connecting = true, connected = false) }
        profileAp.connect(wanted, passphrase, preset.address)
    }

    internal fun connectRc401(address: String) {
        if (state.value.model != InstrumentModel.ZONGSHEN_RC401 || route != null) return
        val target = Rc401Hotspot.route(this, address)
        if (target == null) {
            mutableState.update { it.copy(connection = "请检查本机热点和仪表 IPv4 地址") }
            return
        }
        apRoute = true
        route = target
        mutableState.update { it.copy(connected = true, connection = "已选择热点仪表 · $address") }
        if (autoOutput) startOutput(false)
    }

    private fun connectionKey(model: InstrumentModel): String {
        if (model != InstrumentModel.IMPORTED) return model.name
        // A replaced profile, even at the same revision, needs fresh confirmation.
        val raw = requireNotNull(state.value.imported).raw.toString()
        val digest = java.security.MessageDigest.getInstance("SHA-256").digest(raw.toByteArray())
        return "IMPORTED_" + android.util.Base64.encodeToString(digest, android.util.Base64.NO_WRAP)
    }

    private fun selectedHotspot(model: InstrumentModel): Hotspot? {
        val declared = if (model == InstrumentModel.IMPORTED)
            state.value.imported?.takeIf { it.rules != null }?.address ?: return null
        else null
        val hotspot = currentHotspot(model, declared, instrumentGateway()) ?: return null
        val wifi = if (model == InstrumentModel.IMPORTED) state.value.imported?.wifi else null
        return hotspot.takeIf { wifi == null || wifi.matchesHotspot(it.ssid, it.bssid) }
    }

    internal fun instrumentGateway(): String {
        val model = state.value.model
        return settings.getString("gateway_" + model.name, model.apGateway).orEmpty()
    }

    internal fun inspectConnections(tryRememberedAp: Boolean = false, onChecked: (() -> Unit)? = null) {
        val model = state.value.model
        if ((!model.supportsPeer && !model.supportsAp) || route != null || state.value.connecting) return
        val id = ++inspection
        val ap = selectedHotspot(model)
        mutableState.update { it.copy(existingPeer = null, hotspot = ap) }
        fun checked(peer: Target?) {
            if (id != inspection || state.value.model != model || route != null || state.value.connecting) return
            mutableState.update { it.copy(existingPeer = peer) }
            val remembered = settings.getString("hotspot_" + connectionKey(model), null)
            if (tryRememberedAp && autoOutput && peer == null && ap != null &&
                remembered != null && remembered == ap.identity) {
                connectInstrumentAp(ap, instrumentGateway())
            } else onChecked?.invoke()
        }
        if (model.supportsPeer) p2p.inspect { checked(it) } else checked(null)
    }

    internal fun connectInstrumentAp(expected: Hotspot? = null, gatewayOverride: String? = null) {
        val model = state.value.model
        if (model.usesNiu && independentBusy()) {
            record("小牛独立源正在启动或运行，请先停止后再连接仪表")
            return
        }
        if (!model.supportsAp || route != null || state.value.connecting) return
        if (model.usesNiu) {
            connectNiuAp()
            return
        }
        val ap = selectedHotspot(model)
        val address = gatewayOverride ?: instrumentGateway()
        val problem = when {
            ap == null -> "未检测到可用的仪表热点，请检查系统 Wi-Fi 和仪表地址"
            ap != expected -> "当前网络已改变，请重新核对热点"
            model.usesNamedAp && ap.ssid == null -> "无法读取热点名，请检查精确位置权限和系统定位开关"
            model.usesNamedAp && !model.matches(ap.ssid) -> "热点名称与所选仪表不符，请核对车型和网络"
            (model.profile?.isZeeho() == true || model.apOnly) && ap.route.target() == null -> "无法验证热点身份，请检查定位权限"
            !model.acceptsHotspot(ap.ssid, ap.gateway, address) -> "网关不匹配，请核对当前 Wi-Fi 和仪表地址"
            else -> null
        }
        if (ap == null || problem != null) {
            mutableState.update { it.copy(connection = problem.orEmpty(), hotspot = ap) }
            return
        }
        inspection++
        p2p.disconnect()
        settings.edit().apply {
            if (model.usesManualGateway) putString("gateway_" + model.name, address)
            putString("hotspot_" + connectionKey(model), ap.identity)
        }.apply()
        apRoute = true
        selectedAp = ap
        route = ap.route
        mutableState.update { it.copy(connected = true, existingPeer = null, hotspot = null,
            connection = "已选择仪表热点 · " + ap.label) }
        if (autoOutput) startOutput(false)
    }

    private data class NiuRouteAttempt(val route: P2pController.Route?, val message: String)

    private data class NiuLocalInterface(
        val name: String,
        val local: Inet4Address,
        val prefix: Int,
        val network: android.net.Network? = null,
    )

    private fun niuP2pMode(): Boolean =
        state.value.model.usesNiu &&
            niuSettings(state.value.model).connectionMode == NiuConnectionMode.WIFI_DIRECT_P2P

    /** NIU phone-hotspot/dashboard-Wi-Fi/configured-network modes never use Wi-Fi Direct. */
    private fun p2pStateRelevant(): Boolean {
        val model = state.value.model
        return !(model.usesNiu && !niuP2pMode())
    }

    private fun clearNiuSetupTarget() {
        dashboardAttempt = null
        niuSetupTarget = null
        niuSetupPeers = null
        niuSetupMode = null
        niuSetupModel = null
        niuSetupProvider = null
        niuSetupGeneration = -1L
    }

    private fun niuSetupRouteActive(mode: NiuConnectionMode): Boolean {
        if (niuSetupMode != mode || niuSetupModel != state.value.model || niuSetupProvider == null) return false
        val provider = niuValidatedProvider()
        return provider === niuSetupProvider && niuSetupGeneration > 0L &&
            runCatching { provider?.generation() }.getOrNull() == niuSetupGeneration
    }

    /** The confirmed one-shot setup target replaces stale manual input for that launch only. */
    private val phoneRouteCache by lazy { getSharedPreferences("niu.phone.lastRoute", MODE_PRIVATE) }

    private fun phoneRouteScope(model: InstrumentModel): String? {
        val digest = currentNiuVehicleDigest() ?: return null
        val name = niuPhoneHotspotDisplayProfile(model)?.name ?: return null
        return niuBleDeviceDigest("${model.name}|$digest|$name")
    }

    internal fun phonePeers(model: InstrumentModel, local: Inet4Address? = null): NiuPhonePeers? {
        if (model != state.value.model || niuSettings(model).connectionMode != NiuConnectionMode.PHONE_HOTSPOT) return null
        val link = discoveryLinks(NiuConnectionMode.PHONE_HOTSPOT)
            .filter { local == null || it.local.toInet4Address() == local }.singleOrNull() ?: return null
        val scope = phoneRouteScope(model)
        val history = if (scope != null && phoneRouteCache.getString("scope", null) == scope)
            NiuIpv4.parse(phoneRouteCache.getString("ip", null).orEmpty()) else null
        val session = niuValidatedProvider() as? NiuProjectionSessionCoordinator
        val adapter = session?.networkSetup as? NiuHotspotAdapter
        val mode = NiuConnectionMode.PHONE_HOTSPOT
        if (session == null || adapter == null || scope == null || niuSettings(model).targetOverride(mode).isNotBlank()) {
            return NiuPhonePeers(link, history)
        }
        val generation = session.generation()
        return NiuPhonePeers(link, history) { timeout ->
            fun stillBound() = state.value.model == model && niuSettings(model).connectionMode == mode &&
                niuSettings(model).targetOverride(mode).isBlank() && phoneRouteScope(model) == scope &&
                niuValidatedProvider() === session && session.generation() == generation && session.networkSetup === adapter
            if (!stillBound()) return@NiuPhonePeers null
            val info = adapter.recheckPhoneStatus(
                session, timeout, allowMissingPhoneTcp = niuPhoneHotspotCaptureModel(model),
            ) ?: return@NiuPhonePeers null
            if (!stillBound()) return@NiuPhonePeers null
            (niuValidateVehicleProjection(info, mode, generation, session.generation(), listOf(link))
                as? NiuVehicleAddressResult.Valid)?.address
        }
    }

    private fun rememberPhoneHost(
        model: InstrumentModel, scope: String?, target: P2pController.Route, host: Inet4Address,
    ) {
        if (scope == null || model != state.value.model || scope != phoneRouteScope(model) ||
            niuSettings(model).connectionMode != NiuConnectionMode.PHONE_HOTSPOT ||
            niuHotspotRoute(host.hostAddress.orEmpty()).route?.local() != target.local()) return
        phoneRouteCache.edit().putString("scope", scope)
            .putString("ip", host.hostAddress)
            .putString("local", target.local().hostAddress)
            .putLong("time", System.currentTimeMillis()).apply()
    }

    private fun cachedPhoneCandidate(niu: NiuSettings): String {
        // A candidate only. A live setup/vehicle report always owns its own address.
        if (niu.connectionMode != NiuConnectionMode.PHONE_HOTSPOT || niuSetupMode != null ||
            niuValidatedProvider() != null) return ""
        val scope = phoneRouteScope(state.value.model) ?: return ""
        if (phoneRouteCache.getString("scope", null) != scope ||
            System.currentTimeMillis() - phoneRouteCache.getLong("time", 0) !in 0L..86_400_000L) return ""
        val ip = phoneRouteCache.getString("ip", null) ?: return ""
        val link = niuHotspotRoute(ip).route ?: return ""
        return ip.takeIf { link.local().hostAddress == phoneRouteCache.getString("local", null) }.orEmpty()
    }

    private fun niuModeTarget(niu: NiuSettings): String {
        val setupMode = niuSetupMode
        if (setupMode != null && setupMode != NiuConnectionMode.DASHBOARD_WIFI) {
            val target = niuSetupTarget
            if (setupMode == niu.connectionMode && target != null && niuSetupModel == state.value.model &&
                niuSetupProvider != null && niuValidatedProvider() === niuSetupProvider &&
                niuSetupGeneration > 0L &&
                runCatching { niuSetupProvider?.generation() }.getOrNull() == niuSetupGeneration
            ) return target.toString()
            if (setupMode == niu.connectionMode) return ""
            clearNiuSetupTarget()
        }
        val manual = niu.targetOverride(niu.connectionMode)
        if (manual.isNotBlank()) return manual
        discoveredNiuTarget?.let { target ->
            if (target.valid(niu)) return target.ip.toString()
            discoveredNiuTarget = null
        }
        if (!learnedNiuTargetValid(niu)) return cachedPhoneCandidate(niu)
        return niuLearnedTarget?.toString().orEmpty()
    }

    private var discovery: NiuDashboardDiscovery? = null
    private var discoveredNiuTarget: LocalDashboard? = null
    private val addressChoices = MutableStateFlow<List<String>>(emptyList())
    internal val niuAddressChoices = addressChoices.asStateFlow()
    private var chooseAddress: ((String?) -> Unit)? = null

    private inner class LocalDashboard(
        val ip: NiuIpv4,
        val model: InstrumentModel,
        val mode: NiuConnectionMode,
        val link: NiuSubnetInterface,
        val network: android.net.Network?,
        val via: NiuKqiAuthorizedSdkSession?,
    ) {
        fun valid(settings: NiuSettings): Boolean {
            if (model != state.value.model || mode != settings.connectionMode ||
                settings.targetOverride(mode).isNotBlank() || NiuAuthorizedIntegration.projectionAvailability().session != null) return false
            if (via != null && !NiuAuthorizedAddressFeed.ready(via, ip)) return false
            if (niuDiscoveryInterface(mode, ip, discoveryLinks(mode)) != link) return false
            val current = discoveryRoute(mode, ip) ?: return false
            return current.network() == network
        }
    }

    private fun discoveryRoute(mode: NiuConnectionMode, ip: NiuIpv4) = when (mode) {
        NiuConnectionMode.PHONE_HOTSPOT -> niuHotspotRoute(ip.toString()).route
        NiuConnectionMode.CONFIGURED_NETWORK -> niuConfiguredLanRoute(ip.toString()).route
        else -> null
    }

    private fun discoveryLinks(mode: NiuConnectionMode): List<NiuSubnetInterface> {
        if (mode == NiuConnectionMode.CONFIGURED_NETWORK) return niuLocalInterfacesForMode(mode)
        // A normal Wi-Fi client interface must not be mistaken for the phone hotspot.
        val cm = getSystemService(ConnectivityManager::class.java)
        return niuLocalHotspotInterfaces().filter {
            val caps = it.network?.let(cm::getNetworkCapabilities)
            caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) != true &&
                it.name.matches(Regex("(?i)(?:ap|swlan|softap|wlan|wifi|bridge|br)[0-9]*"))
        }.map { NiuSubnetInterface(it.name, NiuIpv4.of(it.local), it.prefix) }
    }

    internal fun chooseNiuDashboard(address: String?) { chooseAddress?.invoke(address) }

    private fun discoverNiuDashboard(
        mode: NiuConnectionMode, automatic: Boolean, resumeTest: Boolean?,
    ): Boolean {
        val model = state.value.model
        val bound = niuJoin.network
        val links = discoveryLinks(mode)
        val ticket = ++addressRequest
        fun end(message: String) {
            if (ticket != addressRequest) return
            clearLearnedNiuTarget()
            val resolved = if (mode == NiuConnectionMode.PHONE_HOTSPOT)
                niuPhoneHotspotFailureMessage(message) else message
            publishNiuVehicleAddress(resolved, false)
            if (automatic) {
                if (bound != null && niuJoin.network == bound) releaseNiuJoin()
                mutableState.update { it.copy(connecting = false, connection = resolved, output = resolved) }
                abortPendingIndependent(resolved, cancelJoin = false)
            }
        }
        if (links.isEmpty() && mode != NiuConnectionMode.PHONE_HOTSPOT) {
            end("请先接入仪表所在的局域网。")
            return false
        }
        val search = NiuDashboardDiscovery(getSystemService(android.net.nsd.NsdManager::class.java), main)
        discovery = search
        val initialOwner = NiuAuthorizedAddressFeed.activeOwner()
        val baseMessage = if (links.isEmpty()) "等待手机热点分配地址…" else "正在查找仪表 IP…"
        val message = if (mode == NiuConnectionMode.PHONE_HOTSPOT)
            niuPhoneHotspotFailureMessage(baseMessage) else baseMessage
        publishNiuVehicleAddress(message, true)
        if (automatic) mutableState.update { it.copy(connecting = true, connection = message, output = message) }
        search.start(waitForNetwork = {
            if (ticket != addressRequest || initialOwner !== NiuAuthorizedAddressFeed.activeOwner()) false
            else {
                val now = discoveryLinks(mode)
                val hint = NiuAuthorizedAddressFeed.current()
                val progress = NiuAuthorizedAddressFeed.progress()
                if (progress == NiuVehicleHotspotState.FAILED) return@start false
                if (progress == NiuVehicleHotspotState.CONNECTING) {
                    publishNiuVehicleAddress(if (mode == NiuConnectionMode.PHONE_HOTSPOT)
                        niuPhoneHotspotFailureMessage("仪表正在加入网络…") else "仪表正在加入网络…", true)
                    true
                } else if (hint == null && progress == NiuVehicleHotspotState.CONNECTED) {
                    publishNiuVehicleAddress(if (mode == NiuConnectionMode.PHONE_HOTSPOT)
                        niuPhoneHotspotFailureMessage("仪表已入网，等待 TCP 地址…") else "仪表已入网，等待 TCP 地址…", true)
                    true
                } else if (hint != null && niuDiscoveryInterface(mode, hint.second, now) != null &&
                    !NiuAuthorizedAddressFeed.ready(hint.first, hint.second)) {
                    publishNiuVehicleAddress(if (mode == NiuConnectionMode.PHONE_HOTSPOT)
                        niuPhoneHotspotFailureMessage("仪表已入网，等待 TCP 服务就绪…") else "仪表已入网，等待 TCP 服务就绪…", true)
                    true
                } else mode == NiuConnectionMode.PHONE_HOTSPOT && now.isEmpty()
            }
        }) { addresses ->
            if (ticket != addressRequest) return@start
            discovery = null
            val currentLinks = discoveryLinks(mode)
            val available = if (links.isEmpty()) currentLinks else links.filter { it in currentLinks }
            if (available.isEmpty()) {
                end("未找到原网络接口，请检查手机热点或局域网。")
                return@start
            }
            val hint = NiuAuthorizedAddressFeed.current()
            if (NiuAuthorizedAddressFeed.activeOwner() !== initialOwner) {
                end("车辆会话或地址已变化，请重新查找。")
                return@start
            }
            val progress = NiuAuthorizedAddressFeed.progress()
            if (progress == NiuVehicleHotspotState.FAILED || progress == NiuVehicleHotspotState.CONNECTING) {
                end(if (progress == NiuVehicleHotspotState.FAILED) "仪表入网失败，请核对热点设置。" else "仪表仍在入网，请稍后重试。")
                return@start
            }
            if (hint == null && progress == NiuVehicleHotspotState.CONNECTED) {
                end("仪表已入网，尚未上报 TCP 地址。请稍后重试。")
                return@start
            }
            if (hint != null && niuDiscoveryInterface(mode, hint.second, available) != null &&
                !NiuAuthorizedAddressFeed.ready(hint.first, hint.second)) {
                end("仪表已入网，TCP 服务还未确认就绪。请稍后重试。")
                return@start
            }
            val candidates = (listOfNotNull(hint?.second) + addresses).distinct().mapNotNull { ip ->
                val link = niuDiscoveryInterface(mode, ip, available) ?: return@mapNotNull null
                val route = discoveryRoute(mode, ip) ?: return@mapNotNull null
                LocalDashboard(ip, model, mode, link, route.network(), hint?.takeIf { it.second == ip }?.first)
                    .takeIf { it.valid(niuSettings(model)) }
            }
            if (candidates.isEmpty()) {
                end("未发现可用仪表。请确认仪表已入网，或手动填写仪表 IPv4。")
                return@start
            }
            chooseAddress = choice@{ address ->
                if (ticket != addressRequest) return@choice
                val chosen = candidates.firstOrNull { it.ip.toString() == address }
                if (chosen == null || !chosen.valid(niuSettings(model)) || bound != niuJoin.network ||
                    initialOwner !== NiuAuthorizedAddressFeed.activeOwner() || progress != NiuAuthorizedAddressFeed.progress()) {
                    end(if (address == null) "已取消选择仪表" else "网络或车辆已变化，请重新查找仪表。")
                    return@choice
                }
                clearLearnedNiuTarget()
                discoveredNiuTarget = chosen
                publishNiuVehicleAddress("本次使用仪表 IP " + chosen.ip, false)
                if (automatic) {
                    mutableState.update { it.copy(connecting = false) }
                    if (!connectNiuAp(resumeTest) && bound != null && niuJoin.network == bound) releaseNiuJoin()
                }
            }
            if (automatic && initialOwner != null && candidates.size == 1 &&
                niuAgreedDashboard(hint?.second, addresses)) {
                chooseNiuDashboard(candidates.single().ip.toString())
                return@start
            }
            addressChoices.value = candidates.map { it.ip.toString() }
            publishNiuVehicleAddress("请确认仪表 IP", true)
            main.postDelayed({ end("选择仪表超时，请重试。") }, 30_000L)
        }
        return true
    }

    private fun clearLearnedNiuTarget(keepSetupTarget: Boolean = false) {
        discovery?.stop()
        discovery = null
        discoveredNiuTarget = null
        addressChoices.value = emptyList()
        chooseAddress = null
        addressRequest++
        if (niuVehicleAddressState.value.busy) publishNiuVehicleAddress("已取消读取仪表地址", false)
        niuLearnedTarget = null
        niuLearnedMode = null
        niuLearnedModel = null
        niuLearnedProvider = null
        niuLearnedGeneration = -1L
        if (!keepSetupTarget) clearNiuSetupTarget()
    }

    /**
     * A learned address is reusable only while the same injected provider is still the
     * active ready session, its generation is unchanged, and the model/mode still match.
     */
    private fun learnedNiuTargetValid(niu: NiuSettings): Boolean {
        val target = niuLearnedTarget
        val provider = niuLearnedProvider
        if (target == null || provider == null) return false
        val currentProvider = niuValidatedProvider()
        val ready = runCatching { provider.isReady() }.getOrDefault(false)
        val generation = runCatching { provider.generation() }.getOrDefault(-1L)
        val reusable = niuLearnedAddressReusable(
            model = state.value.model,
            mode = niu.connectionMode,
            learnedModel = niuLearnedModel,
            learnedMode = niuLearnedMode,
            sameProvider = currentProvider === provider,
            providerReady = ready,
            generation = generation,
            learnedGeneration = niuLearnedGeneration,
        )
        if (!reusable) {
            clearLearnedNiuTarget()
            return false
        }
        return true
    }

    internal fun newNiuNetworkSetup(model: InstrumentModel, mode: NiuConnectionMode): NiuNetworkSetupAttempt? {
        if (independentBusy()) return null
        val session = niuValidatedProvider() ?: return null
        val setup = networkSetupFor(session) ?: return null
        if (mode == NiuConnectionMode.DASHBOARD_WIFI &&
            niuSettings(model).dashboardCompatibility != ((setup as? NiuHotspotAdapter)?.compatibleDashboard == true)) return null
        val identity = niuSetupSendIdentity(
            NiuKqiCredentialVault.current(),
            NiuBlePresets.selected(this)?.digest,
        ) ?: return null
        val deviceDigest = setup.setupDeviceDigest ?: return null
        if (identity.deviceDigest != deviceDigest) return null
        val expectedVehicle = setup.setupVehicleName
        val identityCheck = {
            runCatching {
                val credentialsNow = NiuKqiCredentialVault.current()
                val protocol = setup.setupProtocolVersion
                val protocolSupported = credentialsNow != null && protocol != null &&
                    setup.matchesSetupProtocol(credentialsNow, mode) &&
                    protocol in setOf(20, 21) &&
                    credentialsNow.projectionFeatures["wifi_navigation"] == true &&
                    credentialsNow.projectionFeatures["sup_conf_network"] != null
                niuSetupSendStillValid(
                    expected = identity,
                    currentCredentials = credentialsNow,
                    currentSelectedDigest = NiuBlePresets.selected(this)?.digest,
                    sessionAuthorized = session.isReady(),
                    sessionDeviceDigest = setup.setupDeviceDigest,
                    sameVehicle = networkSetupFor(session) === setup &&
                        setup.setupVehicleName == expectedVehicle,
                    protocolSupported = protocolSupported,
                    modeSupported = setup.supportsSetup(mode),
                )
            }.getOrDefault(false)
        }
        return runCatching { NiuNetworkSetupAttempt(session, mode, model, setup, identityCheck) }
            .getOrNull()?.takeIf { it.live(setupSession(it)) }
    }

    /** Precise, redacted reason for the current page/log when network setup cannot be submitted. */
    internal fun niuNetworkSetupUnavailableReason(model: InstrumentModel, mode: NiuConnectionMode): String {
        if (!model.usesNiu) return "当前车型不支持小牛配网，未发送网络信息。"
        if (mode == NiuConnectionMode.WIFI_DIRECT_P2P) {
            return "当前连接方式不支持车辆配网（仅支持三种 Wi-Fi 配网方式），未发送网络信息。"
        }
        val availability = NiuAuthorizedIntegration.projectionAvailability()
        val session = availability.session
            ?: return "尚未建立车辆蓝牙连接（或未开启通知、车辆授权未通过），未发送网络信息。"
        if (!availability.available) {
            return "车辆蓝牙会话未就绪（授权未通过、已失效或已断开），未发送网络信息。"
        }
        if (state.value.model != model || niuSettings(model).connectionMode != mode) {
            return "当前车型或连接方式已变化，未发送网络信息。"
        }
        val setup = networkSetupFor(session)
            ?: return "当前车辆或协议未提供该配网方式能力（能力未知或未声明 sup_conf_network），未发送网络信息。"
        val identity = niuSetupSendIdentity(
            NiuKqiCredentialVault.current(),
            NiuBlePresets.selected(this)?.digest,
        ) ?: return "未登录车辆凭据，或已选蓝牙预设与当前账户车辆不一致，未发送网络信息。"
        val deviceDigest = setup.setupDeviceDigest
        if (deviceDigest == null || deviceDigest != identity.deviceDigest) {
            return "车辆不匹配：授权会话与当前账户车辆或所选蓝牙设备不一致，未发送网络信息。"
        }
        if (setup.setupVehicleName.isBlank()) return "车辆授权会话缺少车辆名称，未发送网络信息。"
        if (mode == NiuConnectionMode.PHONE_HOTSPOT && !setup.matchesSetupProtocol(identity.credentials, mode))
            return "手机热点要求已授权的蓝牙 v20 或 v21 通道，请重新连接仪表。未发送网络信息。"
        if (!runCatching { setup.supportsSetup(mode) }.getOrDefault(false)) {
            val block = runCatching { setup.setupBlockReason(mode) }.getOrNull()
            if (!block.isNullOrBlank()) return block
            return "当前车辆会话不允许该配网方式（可能导航占用、能力未知或模式不支持），未发送网络信息。"
        }
        return "当前会话状态已变化，未发送网络信息。"
    }

    internal fun setupSession(attempt: NiuNetworkSetupAttempt): NiuAuthorizedVehicleProjectionSession? {
        val current = state.value
        if (current.model != attempt.model || current.connecting || current.connected ||
            niuSettings(current.model).connectionMode != attempt.mode) return null
        return niuValidatedProvider()
    }

    internal fun resetNiuSetupAddress() = clearLearnedNiuTarget()

    internal fun captureNiuDashboardJoinPreset(
        attempt: NiuNetworkSetupAttempt,
        expectedSsid: String,
    ): NiuDashboardJoinSnapshot? {
        if (attempt.mode != NiuConnectionMode.DASHBOARD_WIFI || !attempt.live(setupSession(attempt))) return null
        val id = niuJoinKey(attempt.model, attempt.mode) ?: return null
        val profile = runCatching { niuJoinStore.read(id) }.getOrNull() ?: return null
        val usable = niuDashboardJoinProfileForAutoJoin(expectedSsid, profile) ?: return null
        if (!niuDashboardAutoJoinAllowed(
                requested = true, requestedSsid = expectedSsid,
                currentBindingSsid = profile.name, boundSsid = usable.name, preset = usable,
                requestConfirmed = true, tcpReady = true, live = true,
            )) return null
        return NiuDashboardJoinSnapshot(id, usable.name, usable)
    }

    // Session workers wait for a route. Network requests and state checks stay on Main.
    private fun dashboardRecovery(model: InstrumentModel): NiuDashboardRouteRecovery? {
        val attempt = dashboardAttempt?.takeIf { it.model == model } ?: return null
        val adapter = attempt.setup as? NiuHotspotAdapter ?: return null
        val id = niuJoinOwnerKey ?: return null
        val profile = niuJoinOwnerProfile ?: return null
        val snapshot = NiuDashboardJoinSnapshot(id, profile.name, profile)
        return NiuDashboardRouteRecovery { policy, stopped ->
            runBlocking {
                withContext(Dispatchers.Main) recovery@{
                    fun valid() = !stopped.asBoolean && dashboardAttempt === attempt &&
                        state.value.model == model && niuSettings(model).dashboardCompatibility &&
                        snapshot.sameAs(runCatching { niuJoinStore.read(id) }.getOrNull()) &&
                        attempt.live(niuValidatedProvider())
                    if (!valid()) return@recovery null
                    val locked = getSystemService(android.app.KeyguardManager::class.java)
                    suspend fun stableRoute(): P2pController.Route? {
                        var previous: P2pController.Route? = null
                        repeat(4) { index ->
                            if (index > 0) delay(500)
                            if (!valid()) return null
                            val route = niuDashboardWifiRoute(niuSettings(model)).route
                            val prior = previous
                            if (route != null && prior != null && route.network() == prior.network() &&
                                route.iface() == prior.iface() && route.local() == prior.local() &&
                                route.remote() == prior.remote()) return route
                            previous = route
                        }
                        record("兼容 Wi-Fi · 未确认稳定的仪表网络和地址")
                        return null
                    }
                    if (locked.isDeviceLocked && !policy.requireFreshStatus) {
                        return@recovery stableRoute()
                    }
                    if (policy.requireFreshStatus) {
                        record("兼容 Wi-Fi · 启动未确认，重连前复查授权仪表服务")
                    }
                    var check = 0
                    while (check < NiuDashboardRecovery.RESTART_CHECKS) {
                        check++
                        if (!valid()) return@recovery null
                        if (locked.isDeviceLocked) {
                            delay(NiuDashboardRecovery.RESTART_INTERVAL_MS)
                            continue
                        }
                        val status = withContext(Dispatchers.IO) { adapter.dashboardStatus(1500) }
                        if (!valid() || locked.isDeviceLocked) return@recovery null
                        val step = policy.restartStep(status, check)
                        record("兼容 Wi-Fi · 恢复复查 $check/${NiuDashboardRecovery.RESTART_CHECKS}" +
                            " · TCP=${status?.tcp ?: "未知"} · 仪表 IP 有效 ${status?.server != null} · $step")
                        when (step) {
                            NiuDashboardRecovery.Step.STOP, NiuDashboardRecovery.Step.COLD_START -> return@recovery null
                            NiuDashboardRecovery.Step.REOPEN -> {
                                if (locked.isDeviceLocked) return@recovery null
                                record("兼容 Wi-Fi · 连续两次确认热点关闭，仅重新请求一次")
                                val reply = withContext(Dispatchers.IO) {
                                    if (stopped.asBoolean) null else adapter.submitNetwork(
                                        NiuNetworkRequest.PrepareDashboard, attempt.generation, 3200)
                                }
                                if (reply !== NiuNetworkReply.DashboardRequested) return@recovery null
                                // REOPEN is single-use. Even on the last read, allow the AP time to start.
                                check = 0
                            }
                            NiuDashboardRecovery.Step.READY -> {
                                niuSetupTarget = status?.server
                                if (policy.rejoinRequired) {
                                    record("兼容 Wi-Fi · 连续两次未收到 06/07，重新申请绑定的仪表网络")
                                } else {
                                    stableRoute()?.let { return@recovery it }
                                }
                                if (!valid() || locked.isDeviceLocked) return@recovery null
                                val joined = joinNiuDashboardWithRetry(attempt, snapshot, forceRequest = policy.rejoinRequired) {
                                    valid() && !locked.isDeviceLocked
                                }
                                if (joined !is NiuDashboardJoinOutcome.Joined || !valid()) return@recovery null
                                if (policy.requireFreshStatus) {
                                    if (locked.isDeviceLocked) return@recovery null
                                    val fresh = withContext(Dispatchers.IO) { adapter.dashboardStatus(1500) }
                                    if (!valid() || fresh?.ready != true) return@recovery null
                                    niuSetupTarget = fresh.server
                                }
                                return@recovery stableRoute()
                            }
                            NiuDashboardRecovery.Step.POLL -> Unit
                        }
                        delay(NiuDashboardRecovery.RESTART_INTERVAL_MS)
                    }
                    null
                }
            }
        }
    }

    internal suspend fun joinNiuDashboardWithRetry(
        attempt: NiuNetworkSetupAttempt, snapshot: NiuDashboardJoinSnapshot, forceRequest: Boolean = false, recovering: (() -> Boolean)? = null,
    ): NiuDashboardJoinOutcome {
        repeat(3) { index ->
            val result = joinNiuDashboardSetupPreset(attempt, snapshot, recovering, forceRequest && index == 0)
            if (index == 2 || !niuDashboardRetryJoin(result)) return result
            delay(1000)
        }
        return NiuDashboardJoinOutcome.Stale
    }

    internal suspend fun joinNiuDashboardSetupPreset(
        attempt: NiuNetworkSetupAttempt,
        snapshot: NiuDashboardJoinSnapshot,
        recovering: (() -> Boolean)? = null,
        forceRequest: Boolean = false,
    ): NiuDashboardJoinOutcome {
        fun live() = if (recovering == null) attempt.live(setupSession(attempt))
            else recovering() && attempt.live(niuValidatedProvider())
        val id = niuJoinKey(attempt.model, attempt.mode) ?: return NiuDashboardJoinOutcome.Stale
        if (attempt.mode != NiuConnectionMode.DASHBOARD_WIFI || snapshot.id != id) {
            return NiuDashboardJoinOutcome.Stale
        }
        val current = runCatching { niuJoinStore.read(id) }.getOrNull()
        val liveNow = live() && snapshot.sameAs(current)
        val allowed = niuDashboardAutoJoinAllowed(
            requested = true, requestedSsid = snapshot.ssid,
            currentBindingSsid = current?.name, boundSsid = snapshot.ssid, preset = current,
            requestConfirmed = true, tcpReady = true, live = liveNow,
        )
        if (!allowed) {
            return if (!live() || liveNow) NiuDashboardJoinOutcome.Stale
            else NiuDashboardJoinOutcome.Failed("绑定的仪表热点预设已变更或已删除，未自动加入。")
        }
        val token = ++niuSetupJoinToken
        val deferred = CompletableDeferred<NiuDashboardJoinOutcome>()
        var joined = false
        var joinGeneration = 0L
        fun stillCurrent(): Boolean {
            if (token != niuSetupJoinToken || attempt.mode != NiuConnectionMode.DASHBOARD_WIFI ||
                niuJoinKey(attempt.model, attempt.mode) != snapshot.id ||
                !live()) return false
            val latest = runCatching { niuJoinStore.read(snapshot.id) }.getOrNull()
            return snapshot.sameAs(latest)
        }
        clearNiuJoinOwner()
        niuJoinOwnerKey = snapshot.id
        niuJoinOwnerProfile = snapshot.profile
        // Known networks can still be observed. Only skip a new system join request
        // if neither the nearby-device nor the location grant is present.
        val manualOnly = niuSettings(attempt.model).dashboardCompatibility && !niuWifiSsidReadPermission(this)
        if (manualOnly) record("兼容 Wi-Fi · 未获 Wi-Fi 权限，优先核对已连接网络的本机 IPv4")
        joinGeneration = niuJoin.start(snapshot.profile, dashboard = true, manualOnly = manualOnly, forceRequest = forceRequest, ready = {
            if (stillCurrent() && niuJoin.generation == joinGeneration) {
                joined = true
                deferred.complete(NiuDashboardJoinOutcome.Joined(snapshot.ssid))
            } else {
                if (token == niuSetupJoinToken) {
                    niuSetupJoinToken++
                    clearNiuJoinOwner()
                    niuJoin.release(joinGeneration)
                }
                deferred.complete(NiuDashboardJoinOutcome.Stale)
            }
        }, failed = { message, failedGeneration ->
            if (joined) {
                val owner = niuJoinOwnerProfile
                if (failedGeneration == joinGeneration && token == niuSetupJoinToken &&
                    niuJoinOwnerKey == snapshot.id && owner != null &&
                    owner.name == snapshot.ssid && owner.password == snapshot.profile.password) {
                    if (attempt === dashboardAttempt && (output != null || niuIndependent != null)) {
                        record("兼容 Wi-Fi · 仪表网络断开，等待传输层复查")
                        clearNiuJoinOwner()
                    } else endNiuJoin(message)
                }
            } else {
                if (token == niuSetupJoinToken) {
                    clearNiuJoinOwner()
                }
                deferred.complete(if (stillCurrent()) NiuDashboardJoinOutcome.Failed(message) else NiuDashboardJoinOutcome.Stale)
            }
        })
        return try {
            withTimeoutOrNull(43_000L) { deferred.await() } ?: run {
                if (token == niuSetupJoinToken) {
                    niuSetupJoinToken++
                    clearNiuJoinOwner()
                    niuJoin.release(joinGeneration)
                }
                NiuDashboardJoinOutcome.Failed("入网超时，未确认已加入目标 Wi-Fi。")
            }
        } catch (cancelled: CancellationException) {
            if (token == niuSetupJoinToken) {
                niuSetupJoinToken++
                clearNiuJoinOwner()
                niuJoin.release(joinGeneration)
            }
            throw cancelled
        }
    }

    internal fun applyNiuSetupStatus(attempt: NiuNetworkSetupAttempt, info: NiuVehicleProjectionInfo?): Boolean {
        if (!attempt.accepted || !attempt.live(setupSession(attempt))) return false
        val result = niuValidateVehicleProjection(info, attempt.mode, attempt.generation,
            attempt.generation, niuLocalInterfacesForMode(attempt.mode))
        if (result !is NiuVehicleAddressResult.Valid) {
            if (attempt.mode == NiuConnectionMode.PHONE_HOTSPOT && info?.serverAddress != null &&
                niuSettings(attempt.model).effectiveReplyLogging && result is NiuVehicleAddressResult.Rejected) {
                niuBleLog.record("手机热点地址未采用 · " + result.reason.replace(Regex("""(?:[0-9]{1,3}\.){3}[0-9]{1,3}"""), "已隐藏"))
            }
            return false
        }
        if (!attempt.live(setupSession(attempt))) return false
        if (attempt.mode == NiuConnectionMode.PHONE_HOTSPOT) {
            val tempIdentity = attempt.requestedTempHotspotId
            if (tempIdentity != null && !adoptNiuTempHotspot(tempIdentity)) return false
        }
        clearLearnedNiuTarget()
        attempt.confirmStatus(info!!, result.address)
        niuLearnedTarget = result.address
        niuLearnedMode = attempt.mode
        niuLearnedModel = attempt.model
        niuLearnedProvider = attempt.session
        niuLearnedGeneration = attempt.generation
        return true
    }

    private fun currentNiuVehicleDigest(): String? {
        val identity = niuSetupSendIdentity(
            NiuKqiCredentialVault.current(),
            NiuBlePresets.selected(this)?.digest,
        ) ?: return null
        return identity.deviceDigest.takeIf { niuConfirmedVehicleDigestValid(it) }
    }

    /** Confirmed history for the currently selected vehicle identity; unknown vehicle shows none. */
    internal fun niuConfirmedHistoryNames(id: String): Set<String> {
        if (!niuHistorySaveAllowed(id)) return emptySet()
        val digest = currentNiuVehicleDigest() ?: return emptySet()
        return runCatching { niuJoinStore.confirmedNames(id, digest) }.getOrDefault(emptySet())
    }

    /**
     * Marks a configured-network profile as confirmed only after an actually accepted, fresh
     * verified result and only when it exactly matches an explicitly saved local profile.
     * Reused/observed/timeout paths never call this; cross-vehicle identity fails closed.
     */
    internal fun markNiuNetworkConfirmed(
        attempt: NiuNetworkSetupAttempt,
        submitted: NiuJoinProfile?,
    ): Boolean {
        if (attempt.mode != NiuConnectionMode.CONFIGURED_NETWORK || submitted == null) return false
        if (!attempt.accepted || !attempt.live(setupSession(attempt))) return false
        val model = state.value.model
        if (!model.usesNiu || model != attempt.model || niuSettings(model).connectionMode != attempt.mode) {
            return false
        }
        val session = setupSession(attempt) ?: return false
        val setup = networkSetupFor(session) ?: return false
        val id = niuJoinKey(attempt.model, attempt.mode) ?: return false
        if (!niuHistorySaveAllowed(id)) return false
        val identity = niuSetupSendIdentity(
            NiuKqiCredentialVault.current(),
            NiuBlePresets.selected(this)?.digest,
        ) ?: return false
        val setupDigest = setup.setupDeviceDigest ?: return false
        if (setupDigest != identity.deviceDigest) return false
        return runCatching {
            niuJoinStore.rememberConfirmed(id, identity.deviceDigest, submitted)
        }.getOrDefault(false)
    }

    /** Fail-closed validation of the confirmed setup result and its exact local route. */
    internal fun armNiuSetupProjection(attempt: NiuNetworkSetupAttempt): NiuSetupStartPlan {
        if (independentBusy()) {
            return NiuSetupStartPlan(false, "小牛独立源正在启动或运行，未启动配网投屏；请先停止独立源。")
        }
        if (!attempt.accepted || !attempt.live(setupSession(attempt))) {
            return NiuSetupStartPlan(false, "车辆会话或确认状态已变化，未启动投屏。")
        }
        val model = state.value.model
        if (!model.usesNiu || model != attempt.model || niuSettings(model).connectionMode != attempt.mode) {
            return NiuSetupStartPlan(false, "车型或连接方式已变化，未启动投屏。")
        }
        if (attempt.mode == NiuConnectionMode.PHONE_HOTSPOT) {
            val tempIdentity = attempt.requestedTempHotspotId
            if (tempIdentity != null && !niuTempHotspotIdentityCurrent(tempIdentity)) {
                return NiuSetupStartPlan(false, "本次临时热点已失效或被替换，未启动投屏；请重新创建热点或手动重试。")
            }
        }
        if (output != null || route != null || state.value.connecting || niuJoin.pending) {
            return NiuSetupStartPlan(false, "已有投屏、系统入网或连接正在进行，未自动接管；请手动处理。")
        }
        val provider = niuValidatedProvider()
        val generationNow = runCatching { attempt.session.generation() }.getOrNull()
        if (provider !== attempt.session || generationNow != attempt.generation) {
            return NiuSetupStartPlan(false, "车辆会话代次已变化，未启动投屏。")
        }
        val niu = niuSettings(model)
        return when (attempt.mode) {
            NiuConnectionMode.PHONE_HOTSPOT, NiuConnectionMode.CONFIGURED_NETWORK -> {
                val address = attempt.confirmedAddress
                    ?: return NiuSetupStartPlan(false, "尚未确认本次仪表 IP，未启动投屏。", noConflict = true)
                val info = attempt.confirmedInfo
                    ?: return NiuSetupStartPlan(false, "尚未确认本次实际投影状态，未启动投屏。", noConflict = true)
                if (info.serverAddress != address ||
                    !info.canTryTcp(attempt.mode)) {
                    return NiuSetupStartPlan(false, "本次投影状态已失效或未就绪，未使用手填 IP，未启动投屏。",
                        noConflict = true)
                }
                val validation = niuValidateVehicleProjection(
                    info, attempt.mode, attempt.generation, attempt.generation,
                    niuLocalInterfacesForMode(attempt.mode),
                )
                if (validation !is NiuVehicleAddressResult.Valid) {
                    val reason = (validation as? NiuVehicleAddressResult.Rejected)?.reason ?: "原因未知。"
                    return NiuSetupStartPlan(false, "本次仪表地址校验失败：$reason 未启动投屏。", noConflict = true)
                }
                niuSetupTarget = address
                niuSetupPeers = attempt.discoveredPeers
                niuSetupMode = attempt.mode
                niuSetupModel = attempt.model
                niuSetupProvider = attempt.session
                niuSetupGeneration = attempt.generation
                val routeAttempt = if (attempt.mode == NiuConnectionMode.PHONE_HOTSPOT)
                    niuHotspotRoute(address.toString()) else niuConfiguredLanRoute(address.toString())
                if (routeAttempt.route == null) {
                    clearNiuSetupTarget()
                    return NiuSetupStartPlan(false, routeAttempt.message + " 未启动投屏。",
                        noConflict = true, addressMatches = true)
                }
                NiuSetupStartPlan(true, noConflict = true, addressMatches = true, routeMatches = true)
            }
            NiuConnectionMode.DASHBOARD_WIFI -> {
                if (!attempt.dashboardJoined || niuJoin.network == null) {
                    return NiuSetupStartPlan(false, "仪表热点尚未确认加入绑定预设，未启动投屏。", noConflict = true)
                }
                if (niu.dashboardCompatibility) {
                    dashboardAttempt = attempt
                    lastApVehicle = currentNiuVehicleDigest()?.let { attempt.model to it }
                }
                niuSetupTarget = (attempt.setup as? NiuHotspotAdapter)?.dashboardServer
                niuSetupMode = attempt.mode
                niuSetupModel = attempt.model
                niuSetupProvider = attempt.session
                niuSetupGeneration = attempt.generation
                val routeAttempt = niuDashboardWifiRoute(niu)
                if (routeAttempt.route == null) {
                    clearNiuSetupTarget()
                    return NiuSetupStartPlan(false, routeAttempt.message + " 未启动投屏。",
                        noConflict = true, addressMatches = true)
                }
                NiuSetupStartPlan(true, noConflict = true, addressMatches = true, routeMatches = true)
            }
            else -> NiuSetupStartPlan(false, "该连接方式不支持配网后启动投屏。")
        }
    }

    internal fun clearNiuSetupProjection(attempt: NiuNetworkSetupAttempt) {
        if (niuSetupMode == attempt.mode && niuSetupModel == attempt.model &&
            niuSetupProvider === attempt.session && niuSetupGeneration == attempt.generation) {
            clearNiuSetupTarget()
        }
    }

    private fun niuValidatedProvider(): NiuAuthorizedVehicleProjectionSession? {
        val availability = NiuAuthorizedIntegration.projectionAvailability()
        return availability.session?.takeIf { availability.available }
    }

    private fun niuPhoneHotspotStartupDiagnosis(
        niu: NiuSettings = niuSettings(state.value.model),
        targetText: String = niuModeTarget(niu),
    ): NiuHotspotStartupProblem? {
        if (niu.connectionMode != NiuConnectionMode.PHONE_HOTSPOT) return null
        val manual = niu.targetOverride(NiuConnectionMode.PHONE_HOTSPOT).trim()
        if (manual.isNotBlank() && NiuIpv4.parse(manual) == null) return null
        val trimmed = targetText.trim()
        if (trimmed.isNotEmpty() && NiuIpv4.parse(trimmed) == null) return null
        val parsed = if (trimmed.isNotEmpty()) NiuIpv4.parse(trimmed) else null
        val hasTarget = parsed != null
        val interfaces = niuLocalHotspotInterfaces()
        val hasMatching = if (parsed != null) {
            interfaces.any { niuAddressProblem(NiuIpv4.of(it.local), parsed, it.prefix) == null }
        } else {
            val apLike = interfaces.filter {
                it.name.matches(Regex("(?i)(?:ap|swlan|softap|wlan|wifi|rndis|usb|eth)[0-9]*"))
            }
            (if (apLike.isNotEmpty()) apLike else interfaces).isNotEmpty()
        }
        val availability = NiuAuthorizedIntegration.projectionAvailability()
        val session = availability.session
        val bluetooth = when {
            session != null && availability.available -> NiuHotspotBluetoothState.AUTHORIZED
            session != null -> NiuHotspotBluetoothState.CONNECTED_UNAUTHORIZED
            else -> NiuHotspotBluetoothState.UNKNOWN
        }
        val progress = NiuAuthorizedAddressFeed.progress()
        val hint = NiuAuthorizedAddressFeed.current()
        val coordinator = session as? NiuProjectionSessionCoordinator
        val vehicle = when {
            coordinator?.state == NiuProjectionSessionState.NETWORK_FAILED ||
                progress == NiuVehicleHotspotState.FAILED -> NiuHotspotVehicleState.NETWORK_FAILED
            coordinator?.state == NiuProjectionSessionState.WAITING_TCP ->
                NiuHotspotVehicleState.TCP_NOT_READY
            progress == NiuVehicleHotspotState.CONNECTED && hint != null &&
                !NiuAuthorizedAddressFeed.ready(hint.first, hint.second) ->
                NiuHotspotVehicleState.TCP_NOT_READY
            bluetooth == NiuHotspotBluetoothState.AUTHORIZED ->
                NiuHotspotVehicleState.MISSING_ADDRESS_OR_PAIRING
            else -> NiuHotspotVehicleState.UNKNOWN
        }
        val temp = when (val status = niuTempHotspotController?.status) {
            is NiuTempHotspotStatus.Failed ->
                if (status.systemStopped) NiuHotspotTempHotspotState.Lost(status.message)
                else NiuHotspotTempHotspotState.Failed(status.message)
            is NiuTempHotspotStatus.Ready, is NiuTempHotspotStatus.Starting ->
                NiuHotspotTempHotspotState.Active
            else -> NiuHotspotTempHotspotState.None
        }
        return niuPhoneHotspotStartupProblem(hasTarget, hasMatching, bluetooth, vehicle, temp)
    }

    private fun niuPhoneHotspotFailureMessage(fallback: String): String {
        val model = state.value.model
        if (!model.usesNiu) return fallback
        val niu = niuSettings(model)
        if (niu.connectionMode != NiuConnectionMode.PHONE_HOTSPOT) return fallback
        return niuPhoneHotspotStartupDiagnosis(niu)?.message ?: fallback
    }

    /**
     * Resolves the saved connection choice. Each mode has its own target and failure
     * message; a missing address or route never falls back to a different transport.
     */
    private fun connectNiuAp(startTestPattern: Boolean? = null): Boolean {
        val pendingBefore = pendingIndependent
        if (pendingBefore != null && !pendingIndependentCurrent(pendingBefore)) {
            abortPendingIndependent("车型、连接方式或等待状态已变化，已取消独立源启动")
            return false
        }
        autoMatchNiuCurrentWifiNow(state.value.model)
        val niu = niuSettings(state.value.model)
        val mode = niu.connectionMode
        val setupActive = (mode == NiuConnectionMode.PHONE_HOTSPOT ||
            mode == NiuConnectionMode.CONFIGURED_NETWORK) && niuSetupMode == mode
        val dashboardSetupActive = mode == NiuConnectionMode.DASHBOARD_WIFI &&
            niuSetupMode == NiuConnectionMode.DASHBOARD_WIFI
        // A confirmed one-shot setup launch must use this session's target, never re-join an old preset.
        if (mode == NiuConnectionMode.CONFIGURED_NETWORK && startTestPattern == null && !setupActive &&
            requestNiuWifi(state.value.model, mode)) return true
        if (niuJoin.pending) return true
        val binding = niuJoinKey(state.value.model, mode)
        if ((mode == NiuConnectionMode.CONFIGURED_NETWORK || dashboardSetupActive) &&
            binding != null && settings.contains(binding) && niuJoin.network == null && !setupActive) {
            val message = if (dashboardSetupActive) "已加入的仪表热点已断开，未启动投屏；请重新配网或手动加入。"
            else "已保存的仪表 Wi-Fi 未连接，未启动独立源；请检查仪表 Wi-Fi 或重新配网。"
            if (dashboardSetupActive) {
                mutableState.update { it.copy(connecting = false, output = message) }
            }
            abortPendingIndependent(message)
            return false
        }
        val setupFailClosed = setupActive
        val targetText = niuModeTarget(niu)
        if ((mode == NiuConnectionMode.PHONE_HOTSPOT || mode == NiuConnectionMode.CONFIGURED_NETWORK) &&
            targetText.isBlank()) {
            if (setupFailClosed) {
                val message = "本次配网确认的地址或会话已失效，未使用手填或旧地址，未启动投屏；请重新配网或手动启动。"
                mutableState.update { it.copy(connecting = false, output = message) }
                abortPendingIndependent(message)
                return false
            }
            val startedLookup = requestNiuVehicleAddress(niu, mode, automatic = true, resumeTest = startTestPattern)
            if (!startedLookup) {
                val fallback = state.value.output.ifBlank { "无法读取仪表地址，已取消独立源启动" }
                val message = niuPhoneHotspotFailureMessage(fallback)
                mutableState.update { it.copy(connecting = false, output = message) }
                abortPendingIndependent(message)
            }
            return startedLookup
        }
        val attempt = when (niu.connectionMode) {
            NiuConnectionMode.DASHBOARD_WIFI -> niuDashboardWifiRoute(niu)
            NiuConnectionMode.PHONE_HOTSPOT -> niuHotspotRoute(targetText)
            NiuConnectionMode.CONFIGURED_NETWORK -> niuConfiguredLanRoute(targetText)
            NiuConnectionMode.WIFI_DIRECT_P2P -> NiuRouteAttempt(
                null,
                "Wi-Fi 直连（P2P）模式：请在连接设置扫描并选择自己的仪表；不会回退到仪表 Wi-Fi 热点。",
            )
        }
        val target = attempt.route
        if (target == null) {
            val message = if (mode == NiuConnectionMode.PHONE_HOTSPOT)
                niuPhoneHotspotFailureMessage(attempt.message) else attempt.message
            mutableState.update {
                it.copy(connected = false, connecting = false,
                    connection = message, output = message)
            }
            abortPendingIndependent(message)
            return false
        }
        apRoute = true
        route = target
        val pendingSource = pendingIndependent
        if (pendingSource != null) {
            if (!pendingIndependentCurrent(pendingSource)) {
                abortPendingIndependent("车型、连接方式或等待状态已变化，已取消独立源启动")
                return false
            }
            takePendingIndependent()
            val willConnect = true
            mutableState.update {
                it.copy(
                    connected = false,
                    connecting = true,
                    connection = "${niu.connectionTitle} · Wi-Fi 路由已就绪（${target.remote().hostAddress}:11119），等待小牛 TCP 连接…",
                    output = "正在连接小牛仪表 TCP 11119…",
                )
            }
            launchIndependentNiu(pendingSource.ticket.mode, target, pendingSource.consent)
            return true
        }
        val willConnect = startTestPattern != null || autoOutput
        mutableState.update {
            it.copy(
                connected = !willConnect,
                connecting = willConnect,
                connection = "${niu.connectionTitle} · Wi-Fi 路由已就绪" +
                    "（${target.remote().hostAddress}:11119）" +
                    if (willConnect) "，等待小牛 TCP 连接…" else "，等待投屏",
                output = if (willConnect) "正在连接小牛仪表 TCP 11119…"
                else "Wi-Fi 路由已就绪，可调整小牛设置或启动 CarLife",
            )
        }
        if (startTestPattern != null) startOutput(startTestPattern)
        else if (autoOutput) startOutput(false)
        return true
    }

    /**
     * Dashboard AP target order: manual IP, this setup's confirmed target, current Wi-Fi
     * IPv4 default gateway, then 192.168.1.1. Bind to the selected Wi-Fi network.
     */
    private fun niuManualLocalOverride(niu: NiuSettings): NiuIpv4? {
        if (!niu.skipNetworkValidation) return null
        return NiuIpv4.parse(niu.localIpOverride)
    }

    private fun niuValidationBypassRoute(niu: NiuSettings, remote: NiuIpv4): P2pController.Route? {
        val local = niuManualLocalOverride(niu) ?: return null
        val localAddress = local.toInet4Address()
        val matched = runCatching {
            niuLocalHotspotInterfaces().firstOrNull {
                it.local.address.contentEquals(localAddress.address)
            }
        }.getOrNull()
        return P2pController.Route(
            null,
            matched?.name.orEmpty(),
            localAddress,
            remote.toInet4Address(),
            matched?.network,
        )
    }

    private fun niuDashboardGateway(
        properties: android.net.LinkProperties,
        local: Inet4Address,
        prefix: Int,
    ): Inet4Address? {
        val defaultGateway = properties.routes
            .firstOrNull { it.isDefaultRoute }
            ?.gateway as? Inet4Address
        if (defaultGateway != null && NiuIpv4.of(defaultGateway).value != 0) {
            return defaultGateway
        }
        return niuSubnetGateway(local, prefix)
    }

    private fun niuSubnetGateway(local: Inet4Address, prefix: Int): Inet4Address? {
        val bits = prefix.takeIf { it in 1..30 } ?: 24
        val value = NiuIpv4.of(local).value
        val mask = -1 shl (32 - bits)
        val network = value and mask
        if ((1 shl (32 - bits)) <= 2) return null
        return NiuIpv4(network + 1).toInet4Address()
    }

    private fun niuDashboardWifiRoute(niu: NiuSettings): NiuRouteAttempt {
        val setupRoute = niuSetupMode == NiuConnectionMode.DASHBOARD_WIFI
        if (setupRoute && !niuSetupRouteActive(NiuConnectionMode.DASHBOARD_WIFI)) {
            clearNiuSetupTarget()
            return NiuRouteAttempt(null, "本次配网会话已变化，未使用旧地址，未启动投屏；请重新配网或手动启动。")
        }
        val configured = niu.ipOverride.takeIf { it.isNotBlank() }?.let { NiuIpv4.parse(it) }
        if (niu.ipOverride.isNotBlank() && configured == null) {
            return NiuRouteAttempt(null, "仪表 IP 地址格式无效，请填写 IPv4 地址或留空使用当前 Wi-Fi 网关。")
        }
        val fallback = InetAddress.getByAddress(
            byteArrayOf(192.toByte(), 168.toByte(), 1.toByte(), 1.toByte())
        ) as Inet4Address
        val fallbackIpv4 = NiuIpv4.of(fallback)
        val setupTarget = niuSetupTarget?.takeIf { setupRoute }
        if (!setupRoute) {
            val bypassRemote = configured ?: NiuIpv4.parse("192.168.1.1")!!
            niuValidationBypassRoute(niu, bypassRemote)?.let {
                return NiuRouteAttempt(it, "")
            }
        }
        val connectivity = getSystemService(ConnectivityManager::class.java)
        val active = connectivity.activeNetwork
        var failure: String? = null
        val networks = if (setupRoute) listOfNotNull(niuJoin.network).toTypedArray()
            else connectivity.allNetworks
        val candidates = networks.mapNotNull { network ->
            if (connectivity.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) != true)
                return@mapNotNull null
            val properties = connectivity.getLinkProperties(network) ?: return@mapNotNull null
            val local = properties.linkAddresses.firstNotNullOfOrNull { it.address as? Inet4Address }
                ?: return@mapNotNull null
            val prefix = properties.linkAddresses.firstOrNull { it.address == local }?.prefixLength ?: 24
            val localIpv4 = NiuIpv4.of(local)
            val gateway = niuDashboardGateway(properties, local, prefix)?.let { NiuIpv4.of(it) }
            val remotes = niuDashboardWifiRemoteCandidates(configured, setupTarget, gateway, fallbackIpv4)
            val remote = remotes.firstOrNull { niuAddressProblem(localIpv4, it, prefix) == null }
            if (remote == null) {
                failure = niuAddressProblem(localIpv4, remotes.last(), prefix)
                return@mapNotNull null
            }
            P2pController.Route(null, properties.interfaceName.orEmpty(), local, remote.toInet4Address(), network)
        }
        val target = candidates.firstOrNull { it.network() == active } ?: candidates.firstOrNull()
        if (target != null) return NiuRouteAttempt(target, "")
        val message = failure ?: if (configured != null) {
            "未找到与仪表 IP ${configured} 同网段的 Wi-Fi，请检查仪表 IPv4 覆盖设置。"
        } else {
            "请先在系统 Wi-Fi 加入小牛仪表热点 NIU Link+"
        }
        return NiuRouteAttempt(null, message)
    }

    private fun niuLocalHotspotInterfaces(): List<NiuLocalInterface> {
        val connectivity = getSystemService(ConnectivityManager::class.java)
        val networkByInterface = buildMap {
            for (network in connectivity.allNetworks) {
                val name = connectivity.getLinkProperties(network)?.interfaceName ?: continue
                put(name, network)
            }
        }
        val blockedName = Regex("(?i)^(?:tun|tap|ppp|rmnet|ccmni|clat|v4-|dummy|lo)[0-9]*")
        return runCatching {
            NetworkInterface.getNetworkInterfaces().toList()
                .filter { it.isUp && !it.isLoopback }
                .filter { !blockedName.containsMatchIn(it.name) }
                .flatMap { nic ->
                    val network = networkByInterface[nic.name]
                    val capabilities = network?.let(connectivity::getNetworkCapabilities)
                    if (capabilities != null &&
                        (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ||
                            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR))
                    ) {
                        emptyList()
                    } else {
                        nic.interfaceAddresses.mapNotNull { link ->
                            val local = link.address as? Inet4Address ?: return@mapNotNull null
                            NiuLocalInterface(
                                name = nic.name,
                                local = local,
                                prefix = link.networkPrefixLength.toInt().takeIf { it in 1..32 } ?: 24,
                                network = network,
                            )
                        }
                    }
                }
        }.getOrDefault(emptyList())
    }

    /**
     * Phone hotspot: the tethering interface is often not a ConnectivityManager Wi-Fi
     * network, so match the saved dashboard IPv4 against live local interfaces. VPN,
     * cellular and tunnel interfaces are excluded up front; ambiguous matches fail closed.
     */
    private fun niuHotspotRoute(targetText: String): NiuRouteAttempt {
        if (targetText.isBlank()) {
            return NiuRouteAttempt(
                null,
                "手机热点模式：请先让仪表加入手机热点。启动投屏时会通过已授权蓝牙配网。已入网可查找或填写仪表 IPv4。",
            )
        }
        val parsed = NiuIpv4.parse(targetText)
            ?: return NiuRouteAttempt(null, "手机热点中的仪表 IP 地址格式无效。")
        niuValidationBypassRoute(niuSettings(state.value.model), parsed)?.let {
            return NiuRouteAttempt(it, "")
        }
        val candidates = niuLocalHotspotInterfaces()
            .filter { niuAddressProblem(NiuIpv4.of(it.local), parsed, it.prefix) == null }
        if (candidates.isEmpty()) {
            return NiuRouteAttempt(
                null,
                "手机与仪表 $parsed 不在同一网段。请让仪表加入本机热点，或让手机和仪表都连接同一个外部热点，再检查热点是否允许设备互访。",
            )
        }
        val apLike = candidates.filter {
            it.name.matches(Regex("(?i)(?:ap|swlan|softap|wlan|wifi|rndis|usb|eth)[0-9]*"))
        }
        val pool = if (apLike.isNotEmpty()) apLike else candidates
        if (pool.size != 1) {
            return NiuRouteAttempt(
                null,
                "多个本机接口都匹配仪表 IP $parsed，无法确定热点接口；请关闭其他同网段网络后重试。",
            )
        }
        val chosen = pool.single()
        return NiuRouteAttempt(
            P2pController.Route(null, chosen.name, chosen.local, parsed.toInet4Address(), chosen.network),
            "",
        )
    }

    private fun niuHotspotInterfaceLive(iface: String, local: Inet4Address): Boolean = runCatching {
        val nic = NetworkInterface.getByName(iface) ?: return@runCatching false
        nic.isUp && nic.interfaceAddresses.any { it.address == local }
    }.getOrDefault(false)

    private fun niuPhoneHotspotRouteLive(target: P2pController.Route): Boolean =
        niuHotspotInterfaceLive(target.iface(), target.local())

    /**
     * A phone-hotspot AP interface can be absent from ConnectivityManager networks, and its
     * snapshot may go stale after backgrounding or while another local CarLife host starts.
     * Re-resolve the live interface/address from the confirmed dashboard IPv4 before giving up.
     */
    private fun recoverNiuPhoneHotspotOutputRoute(previous: P2pController.Route?): P2pController.Route? {
        val model = state.value.model
        if (!model.usesNiu) return null
        val niu = niuSettings(model)
        if (niu.connectionMode != NiuConnectionMode.PHONE_HOTSPOT) return null
        val targetText = previous?.let { it.remote().hostAddress }?.takeIf { it.isNotBlank() }
            ?: niuModeTarget(niu)
        if (targetText.isBlank()) {
            record("未启动小牛投屏：手机热点路由复核失败（没有确认的仪表地址或配网会话已失效）")
            return null
        }
        val resolved = niuHotspotRoute(targetText)
        val next = resolved.route
        if (next == null) {
            record("未启动小牛投屏：手机热点路由重解析失败（${resolved.message}）")
            return null
        }
        val old = route ?: previous
        route = next
        apRoute = true
        if (old != null && old.iface() == next.iface() && old.local() == next.local()) {
            record("手机热点路由已重新确认（接口 ${next.iface()}）")
        } else {
            record("手机热点路由已更新（接口 ${next.iface()}）")
        }
        return next
    }

    /** Configured network: only a connected Wi-Fi/Ethernet Network may carry the route. */
    private fun niuConfiguredLanRoute(targetText: String): NiuRouteAttempt {
        val setupRoute = niuSetupMode == NiuConnectionMode.CONFIGURED_NETWORK
        if (setupRoute && !niuSetupRouteActive(NiuConnectionMode.CONFIGURED_NETWORK)) {
            clearNiuSetupTarget()
            return NiuRouteAttempt(null, "本次配网会话已变化，未使用旧地址，未启动投屏；请重新配网或手动启动。")
        }
        if (targetText.isBlank()) {
            return NiuRouteAttempt(null, "已配置网络模式：请填写仪表在当前局域网中的 IPv4，或从已就绪车辆蓝牙会话读取。")
        }
        val parsed = NiuIpv4.parse(targetText)
            ?: return NiuRouteAttempt(null, "已配置网络中的仪表 IP 地址格式无效。")
        if (!setupRoute) {
            niuValidationBypassRoute(niuSettings(state.value.model), parsed)?.let {
                return NiuRouteAttempt(it, "")
            }
        }
        val connectivity = getSystemService(ConnectivityManager::class.java)
        val active = connectivity.activeNetwork
        val networks = if (setupRoute) connectivity.allNetworks
            else niuJoin.network?.let { arrayOf(it) } ?: connectivity.allNetworks
        val candidates = networks.mapNotNull { network ->
            val capabilities = connectivity.getNetworkCapabilities(network) ?: return@mapNotNull null
            if (!capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                !capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
            ) return@mapNotNull null
            val properties = connectivity.getLinkProperties(network) ?: return@mapNotNull null
            val link = properties.linkAddresses.firstOrNull { it.address is Inet4Address }
                ?: return@mapNotNull null
            val local = link.address as Inet4Address
            if (niuAddressProblem(NiuIpv4.of(local), parsed, link.prefixLength) != null) {
                return@mapNotNull null
            }
            P2pController.Route(null, properties.interfaceName.orEmpty(), local, parsed.toInet4Address(), network)
        }
        if (candidates.isEmpty()) {
            return NiuRouteAttempt(
                null,
                "已配置网络模式：未找到与仪表 IP $parsed 同网段的已连接 Wi-Fi/以太网；不会回退到其他网络。",
            )
        }
        val chosen = candidates.firstOrNull { it.network() == active } ?: candidates.singleOrNull()
            ?: return NiuRouteAttempt(
                null,
                "多个网络都匹配仪表 IP $parsed，无法确定路由；请断开其他同网段网络后重试。",
            )
        return NiuRouteAttempt(chosen, "")
    }

    private fun niuLocalInterfacesForMode(mode: NiuConnectionMode): List<NiuSubnetInterface> {
        if (mode == NiuConnectionMode.CONFIGURED_NETWORK) {
            val connectivity = getSystemService(ConnectivityManager::class.java)
            return connectivity.allNetworks.mapNotNull { network ->
                val capabilities = connectivity.getNetworkCapabilities(network) ?: return@mapNotNull null
                if (!capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                    !capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
                ) return@mapNotNull null
                val properties = connectivity.getLinkProperties(network) ?: return@mapNotNull null
                val link = properties.linkAddresses.firstOrNull { it.address is Inet4Address }
                    ?: return@mapNotNull null
                NiuSubnetInterface(
                    properties.interfaceName.orEmpty(),
                    NiuIpv4.of(link.address as Inet4Address),
                    link.prefixLength,
                )
            }
        }
        val all = niuLocalHotspotInterfaces().map {
            NiuSubnetInterface(it.name, NiuIpv4.of(it.local), it.prefix)
        }
        val apLike = all.filter {
            it.name.matches(Regex("(?i)(?:ap|swlan|softap|wlan|wifi|rndis|usb|eth)[0-9]*"))
        }
        return if (apLike.isNotEmpty()) apLike else all
    }

    /**
     * Queries decoded db_wifi_projection_info on a worker thread. Application is deferred to
     * the main thread and re-checks model, mode, provider identity and generation. The
     * learned address stays memory-only and is never written to preferences.
     */
    private fun requestNiuVehicleAddress(
        niu: NiuSettings,
        mode: NiuConnectionMode,
        automatic: Boolean,
        resumeTest: Boolean? = null,
    ): Boolean {
        if (niuVehicleAddressState.value.busy) return false
        val model = state.value.model
        val manual = niu.targetOverride(mode)
        val availability = NiuAuthorizedIntegration.projectionAvailability()
        val session = availability.session
        if (session == null) return discoverNiuDashboard(mode, automatic, resumeTest)
        fun unavailable(message: String): Boolean {
            val resolved = if (mode == NiuConnectionMode.PHONE_HOTSPOT)
                niuPhoneHotspotFailureMessage(message) else message
            publishNiuVehicleAddress(resolved, false)
            if (automatic) {
                releaseNiuJoin()
                mutableState.update { it.copy(connecting = false, connection = resolved, output = resolved) }
                abortPendingIndependent(resolved, cancelJoin = false)
            }
            return false
        }
        if (!availability.available) return unavailable(availability.reason)
        val generationBefore = runCatching { session.generation() }.getOrDefault(-1L)
        if (generationBefore <= 0L) return unavailable("车辆会话代号无效，已取消读取。")
        publishNiuVehicleAddress("正在从车辆读取投影信息…", true)
        if (automatic) mutableState.update { it.copy(output = "正在从车辆读取仪表地址…") }
        val request = ++addressRequest
        val budget = if (automatic) 10_000L else 4_000L
        val boundNetwork = niuJoin.network
        if (boundNetwork != null) mutableState.update { it.copy(connecting = true) }
        fun finishLookup(connected: Boolean) {
            if (boundNetwork == null || niuJoin.network != boundNetwork || connected) return
            releaseNiuJoin()
            mutableState.update { it.copy(connecting = false, connection = "未取得可用的仪表地址，请检查设置") }
        }
        main.postDelayed({
            if (request != addressRequest) return@postDelayed
            addressRequest++
            finishLookup(false)
            val baseMessage = "仪表地址读取超时，请手动填写 IPv4 后重试。"
            val message = if (mode == NiuConnectionMode.PHONE_HOTSPOT)
                niuPhoneHotspotFailureMessage(baseMessage) else baseMessage
            publishNiuVehicleAddress(message, false)
            if (automatic) {
                mutableState.update { it.copy(output = message) }
                abortPendingIndependent("独立源等待仪表地址超时，已取消启动：$message")
            }
        }, budget)
        niuQuery.execute {
            val startedAt = SystemClock.elapsedRealtime()
            val info = pollNiuProjectionStatus(session, generationBefore, automatic, budget,
                active = { request == addressRequest },
                elapsed = { SystemClock.elapsedRealtime() - startedAt },
                pause = { SystemClock.sleep(it) },
                allowPhoneTcpCandidate = mode == NiuConnectionMode.PHONE_HOTSPOT &&
                    niuPhoneHotspotCaptureModel(model))

            val elapsed = SystemClock.elapsedRealtime() - startedAt
            val generationAfter = runCatching { session.generation() }.getOrDefault(-2L)
            val validation = when {
                elapsed > budget -> NiuVehicleAddressResult.Rejected("车辆地址读取超时，已取消。")
                generationAfter != generationBefore ->
                    NiuVehicleAddressResult.Rejected("车辆会话已变化，读取结果已过期。")
                else -> niuValidateVehicleProjection(
                    info = info,
                    mode = mode,
                    responseGeneration = generationAfter,
                    activeGeneration = generationBefore,
                    localInterfaces = niuLocalInterfacesForMode(mode),
                )
            }
            main.post {
                if (request != addressRequest) return@post
                addressRequest++
                var connected = false
                try {
                    if (state.value.model != model ||
                        niuSettings(model).targetOverride(mode) != manual ||
                        niuSettings(state.value.model).connectionMode != mode
                    ) {
                        publishNiuVehicleAddress("车型或连接方式已切换，已丢弃读取结果。", false)
                        if (automatic) {
                            mutableState.update { it.copy(output = "已取消读取仪表地址") }
                            abortPendingIndependent("车型或连接方式已变化，已取消独立源启动")
                        }
                        return@post
                    }
                    val current = niuValidatedProvider()
                    if (current !== session) {
                        publishNiuVehicleAddress("车辆蓝牙会话已变化，已丢弃读取结果。", false)
                        if (automatic) {
                            mutableState.update { it.copy(output = "车辆会话已变化，请重新读取地址") }
                            abortPendingIndependent("车辆会话已变化，已取消独立源启动")
                        }
                        return@post
                    }
                    val currentGeneration = runCatching { session.generation() }.getOrDefault(-2L)
                    if (currentGeneration != generationAfter ||
                        !runCatching { session.isReady() }.getOrDefault(false)
                    ) {
                        publishNiuVehicleAddress("车辆会话已变化或未就绪，已丢弃读取结果。", false)
                        if (automatic) {
                            mutableState.update { it.copy(output = "车辆会话已变化，请重新读取地址") }
                            abortPendingIndependent("车辆会话已变化，已取消独立源启动")
                        }
                        return@post
                    }
                    when (validation) {
                        is NiuVehicleAddressResult.Valid -> {
                            niuLearnedTarget = validation.address
                            niuLearnedMode = mode
                            niuLearnedModel = model
                            niuLearnedProvider = session
                            niuLearnedGeneration = generationAfter
                            publishNiuVehicleAddress(
                                "已从车辆读取地址并应用（不保存；手动 IPv4 仍优先）。",
                                false,
                            )
                            if (!learnedNiuTargetValid(niu)) {
                                publishNiuVehicleAddress("车辆会话已变化，请重新读取地址", false)
                                return@post
                            }
                            if (!automatic) {
                                connected = true
                                return@post
                            }
                            val started = connectNiuAp(resumeTest)
                            connected = started
                            if (!started) {
                                publishNiuVehicleAddress(
                                    "已读取车辆地址，但连接未完成：${state.value.connection}",
                                    false,
                                )
                                if (automatic) {
                                    val message = state.value.connection + " 可手动填写 IPv4 后重试。"
                                    mutableState.update { it.copy(output = message) }
                                    abortPendingIndependent("无法启动独立源：$message")
                                }
                            }
                        }
                        is NiuVehicleAddressResult.Rejected -> {
                            val fallback = validation.reason + " 请手动填写仪表 IPv4 后重试。"
                            val message = if (mode == NiuConnectionMode.PHONE_HOTSPOT)
                                niuPhoneHotspotFailureMessage(fallback) else fallback
                            publishNiuVehicleAddress(message, false)
                            if (automatic) {
                                mutableState.update { it.copy(output = message) }
                                abortPendingIndependent("无法启动独立源：$message")
                            }
                        }
                    }
                } finally {
                    finishLookup(connected)
                }
            }
        }
        return true
    }

    private fun publishNiuVehicleAddress(message: String, busy: Boolean) {
        niuVehicleAddressState.value = NiuVehicleAddressUiState(busy = busy, message = message)
    }

    /** User-visible on-demand action; manual input still takes priority and is never overwritten. */
    internal fun requestNiuVehicleAddressForUi() {
        val model = state.value.model
        if (independentBusy()) {
            publishNiuVehicleAddress("小牛独立源正在启动或运行，请先停止后再读取车辆地址", false)
            return
        }
        if (!model.usesNiu) {
            publishNiuVehicleAddress("仅小牛仪表支持从车辆读取投影地址。", false)
            return
        }
        val niu = niuSettings(model)
        val mode = niu.connectionMode
        if (mode != NiuConnectionMode.PHONE_HOTSPOT && mode != NiuConnectionMode.CONFIGURED_NETWORK) {
            publishNiuVehicleAddress("该连接方式不需要从车辆读取 IPv4。", false)
            return
        }
        if (niu.targetOverride(mode).isNotBlank()) {
            publishNiuVehicleAddress("已填写手动 IPv4，手动值优先；未覆盖。", false)
            return
        }
        if (route != null || output != null || state.value.connecting) {
            publishNiuVehicleAddress("请先停止投屏并断开当前路由，再读取车辆地址。", false)
            return
        }
        if (niuVehicleAddressState.value.busy) {
            publishNiuVehicleAddress("正在读取，请稍候…", true)
            return
        }
        clearLearnedNiuTarget()
        requestNiuVehicleAddress(niu, mode, automatic = false)
    }

    private fun vehicleTargetKey(): String? = vehicleBle.state.value.saved?.let {
        "vehicle_route_${it.address}_${state.value.model.name}"
    }

    private fun pairedVehicleTarget(): Target? {
        val key = vehicleTargetKey() ?: return null
        val name = settings.getString(key + "_name", null) ?: return null
        val mac = settings.getString(key + "_mac", null) ?: return null
        return runCatching { Target(name, mac) }.getOrNull()
    }

    internal fun bindConnectedVehicleTarget() {
        val active = route?.target() ?: return
        if (!state.value.model.supportsVehicleBle || source != null) return
        bindVehicleTarget(active)
        record("已为当前车辆保存仪表 ${active.name()}")
    }

    private fun bindVehicleTarget(target: Target) {
        val key = vehicleTargetKey() ?: return
        settings.edit().putString(key + "_name", target.name()).putString(key + "_mac", target.mac()).apply()
    }

    internal fun selectSound(browser: Boolean) {
        if (source != null) return
        settings.edit().putBoolean("browser_sound", browser).apply()
        mutableState.update { it.copy(browserSound = browser) }
    }

    internal fun selectFps(fps: Int) {
        if (source != null || output != null || fps !in carLifeFrameRates) return
        mutableState.update { it.copy(fps = fps) }
        settings.edit().putInt("fps", fps).apply()
    }

    internal fun selectResolutionMode(mode: CarLifeResolutionMode) {
        if (source != null || output != null) return
        val (canvasW, canvasH) = resolvedCanvasFor(mode)
        mutableState.update {
            it.copy(resolutionMode = mode, resolvedCanvasWidth = canvasW, resolvedCanvasHeight = canvasH)
        }
        settings.edit().putString("carlife_resolution_mode", mode.name).apply()
    }

    internal fun resolvedCanvasFor(mode: CarLifeResolutionMode, model: InstrumentModel = state.value.model): Pair<Int, Int> {
        val (phoneW, phoneH) = phoneScreenSize()
        val niu = if (model.usesNiu) niuSettings(model) else null
        return resolveCarLifeCanvas(
            mode, model, phoneW, phoneH,
            niu?.toStreamProfile(model),
            niu?.aspectCompensation ?: NiuAspectCompensation.NONE,
            if (model == InstrumentModel.NIU_BLE) niuBlePhotoSize() else 345 to 255,
        )
    }

    private fun niuBlePhotoOptions(): NiuPhotoOptions {
        val prefs = getSharedPreferences("niu_photo", MODE_PRIVATE)
        val photoModel = NiuPhotoModel.entries.find { it.name == prefs.getString("model", null) } ?: NiuPhotoModel.WIND
        return loadPhotoOptions(prefs, photoModel)
    }

    private fun niuBlePhotoSize() = niuBlePhotoOptions().let {
        it[NiuPhotoField.WIDTH] to it[NiuPhotoField.HEIGHT]
    }

    internal fun niuGlobalCurrentWifiAutoMatchEnabled(): Boolean =
        NiuGlobalCurrentWifiPrefs.autoMatchEnabled(this)

    internal fun niuWifiReadPermissionGranted(): Boolean = niuWifiSsidReadPermission(this)

    internal fun notifyNiuPresetSelectionChanged() {
        mutableState.update { it.copy(niuPresetRevision = it.niuPresetRevision + 1) }
        syncNiuWheelAuxiliaryLink()
    }

    /** New single global boolean; matching never requests permissions or connects networks. */
    internal fun setNiuGlobalCurrentWifiAutoMatchEnabled(enabled: Boolean) {
        NiuGlobalCurrentWifiPrefs.setAutoMatchEnabled(this, enabled)
        if (!enabled) cancelNiuCurrentWifiAutoMatch()
    }

    /** Page drafts / edit dialogs mark themselves so async matching cannot overwrite the selection. */
    internal fun setNiuPresetEditing(editing: Boolean) {
        niuPresetEditingActive = editing
        if (editing) cancelNiuCurrentWifiAutoMatch()
    }

    internal fun cancelNiuCurrentWifiAutoMatch() {
        niuAutoMatchGeneration++
        niuAutoMatchPending = false
    }

    private fun niuCurrentWifiBusy(includeConnecting: Boolean = true): Boolean =
        source != null || output != null || state.value.carLifeRunning || state.value.outputRunning ||
            (includeConnecting && state.value.connecting) || niuJoin.pending || niuJoin.network != null ||
            independentBusy()

    internal fun dashboardRepairIdle(model: InstrumentModel): Boolean =
        state.value.model == model && model.usesNiu && !niuCurrentWifiBusy() &&
            !niuVehicleAddressState.value.busy && !niuNavigationBusy()

    private fun niuCurrentWifiSelectionBlocked(includeConnecting: Boolean = true): Boolean =
        niuPresetEditingActive || niuCurrentWifiBusy(includeConnecting)

    private data class NiuAutoMatchOutcome(
        val result: NiuCurrentWifiResult,
        val match: NiuJoinProfile? = null,
    )

    /**
     * Explicit user action: select an existing saved app preset for the current SSID;
     * otherwise report the SSID so the UI can prefill an edit form without saving anything.
     * Never reads system passwords or auto-saves a password.
     */
    internal fun useCurrentNiuWifi(model: InstrumentModel): NiuCurrentWifiResult {
        if (!model.usesNiu) return NiuCurrentWifiResult(false, "当前输出不是小牛车型。")
        val niu = niuSettings(model)
        val mode = niu.connectionMode
        if (!niuGlobalCurrentWifiModeSupported(mode)) {
            return NiuCurrentWifiResult(false, "仅仪表 Wi-Fi 与已配置网络使用当前 Wi-Fi 预设；手机热点和 P2P 不受影响。")
        }
        if (niuCurrentWifiSelectionBlocked(includeConnecting = false)) {
            return NiuCurrentWifiResult(false, "投屏、编辑或切换连接中，保留原 Wi-Fi 选择。")
        }
        if (!niuWifiReadPermissionGranted()) {
            return NiuCurrentWifiResult(false, "未授权读取当前 Wi-Fi；请允许附近设备或位置权限后重试。")
        }
        val id = niuJoinKey(model, mode) ?: return NiuCurrentWifiResult(false, "当前连接方式没有 Wi-Fi 预设。")
        val ssid = niuReadCurrentWifiSsid(this)
            ?: return NiuCurrentWifiResult(false, "未读取到当前 Wi-Fi 名称；请确认已连接 Wi-Fi 并开启定位。")
        val primary = runCatching { niuJoinStore.read(id) }.getOrNull()
        val saved = runCatching { niuJoinStore.allSavedWifiProfiles(id) }.getOrDefault(emptyList())
        return when (val resolution = niuManualCurrentWifiResolution(true, ssid, saved)) {
            NiuManualCurrentWifiResolution.Unavailable ->
                NiuCurrentWifiResult(false, "未读取到有效的当前 Wi-Fi 名称；保留原选择。")
            is NiuManualCurrentWifiResolution.NotSaved ->
                NiuCurrentWifiResult(
                    false,
                    "当前 Wi-Fi「${resolution.ssid}」没有本应用已保存的预设；可在编辑页预填名称后手动保存（不会读取系统密码）。",
                    unmatchedSsid = resolution.ssid,
                )
            is NiuManualCurrentWifiResolution.Saved -> {
                val match = resolution.profile
                if (primary?.name == match.name && primary.password == match.password) {
                    NiuCurrentWifiResult(true, "当前 Wi-Fi 已使用已保存预设「${match.name}」（未读取系统密码）。")
                } else if (runCatching { niuJoinStore.save(id, match) }.isSuccess) {
                    notifyNiuPresetSelectionChanged()
                    NiuCurrentWifiResult(true, "已选用当前 Wi-Fi 的已保存预设「${match.name}」（未读取系统密码）。")
                } else {
                    NiuCurrentWifiResult(false, "无法保存当前 Wi-Fi 预设，请重试。")
                }
            }
        }
    }

    /**
     * Async global exact-SSID matching for page appearance, foreground resume and toggle-on.
     * Every request captures model/mode/current selection and drops stale results (including
     * while editing, switching or running). It only updates the current model's existing
     * selection key and never connects, creates a network or changes connection mode.
     */
    internal fun requestAutoMatchNiuCurrentWifi(
        model: InstrumentModel,
        onResult: ((NiuCurrentWifiResult) -> Unit)? = null,
    ): Boolean {
        if (!NiuGlobalCurrentWifiPrefs.autoMatchEnabled(this) || !model.usesNiu) return false
        if (niuCurrentWifiSelectionBlocked()) return false
        if (!niuWifiReadPermissionGranted()) return false
        val niu = niuSettings(model)
        val mode = niu.connectionMode
        if (!niuGlobalCurrentWifiModeSupported(mode)) return false
        val id = niuJoinKey(model, mode) ?: return false
        if (niuAutoMatchPending) return false
        val before = runCatching { niuJoinStore.read(id) }.getOrNull()
        if (mode == NiuConnectionMode.DASHBOARD_WIFI && before != null) return false
        val snapshot = niuAutoMatchSnapshot(model, mode, before)
        val generation = ++niuAutoMatchGeneration
        niuAutoMatchPending = true
        niuAutoMatchExecutor.execute {
            val outcome = runCatching {
                if (!niuWifiSsidReadPermission(this)) {
                    NiuAutoMatchOutcome(NiuCurrentWifiResult(false, "未授权读取当前 Wi-Fi，保留原选择。"))
                } else {
                    val ssid = niuReadCurrentWifiSsid(this)
                    if (ssid == null) {
                        NiuAutoMatchOutcome(NiuCurrentWifiResult(false, "未读取到当前 Wi-Fi 名称，保留原选择。"))
                    } else {
                        val profiles = niuJoinStore.allSavedWifiProfiles(id)
                        val match = niuGlobalCurrentWifiMatch(true, true, ssid, profiles)
                        if (match == null) {
                            NiuAutoMatchOutcome(
                                NiuCurrentWifiResult(false, "当前 Wi-Fi「$ssid」没有本应用已保存的预设，保留原选择。"),
                            )
                        } else {
                            NiuAutoMatchOutcome(
                                NiuCurrentWifiResult(true, "已匹配当前 Wi-Fi 的已保存预设「${match.name}」。"),
                                match,
                            )
                        }
                    }
                }
            }.getOrElse {
                NiuAutoMatchOutcome(NiuCurrentWifiResult(false, "读取当前 Wi-Fi 失败，保留原选择。"))
            }
            main.post {
                if (generation != niuAutoMatchGeneration) return@post
                niuAutoMatchPending = false
                val latestModel = state.value.model
                val latestNiu = if (latestModel == model && model.usesNiu) {
                    runCatching { niuSettings(model) }.getOrNull()
                } else null
                val current = runCatching { niuJoinStore.read(id) }.getOrNull()
                val valid = niuAutoMatchResultValid(
                    autoEnabled = NiuGlobalCurrentWifiPrefs.autoMatchEnabled(this),
                    snapshot = snapshot,
                    currentModel = latestModel,
                    currentMode = latestNiu?.connectionMode,
                    currentSelectedName = current?.name,
                    currentSelectedFingerprint = current?.let(::niuProfileFingerprint),
                    editing = niuPresetEditingActive,
                    busy = niuCurrentWifiBusy(),
                )
                if (!valid) return@post
                val match = outcome.match
                if (match == null) {
                    onResult?.invoke(outcome.result)
                    return@post
                }
                if (current?.name == match.name && current.password == match.password) {
                    onResult?.invoke(
                        NiuCurrentWifiResult(true, "当前 Wi-Fi 已匹配已保存预设「${match.name}」，未更改选择。"),
                    )
                    return@post
                }
                if (runCatching { niuJoinStore.save(id, match) }.isSuccess) {
                    notifyNiuPresetSelectionChanged()
                    onResult?.invoke(
                        NiuCurrentWifiResult(true, "已匹配当前 Wi-Fi 的已保存预设「${match.name}」。"),
                    )
                } else {
                    onResult?.invoke(NiuCurrentWifiResult(false, "无法更新当前 Wi-Fi 选择，保留原选择。"))
                }
            }
        }
        return true
    }

    /** Synchronous pre-start match: only updates the existing selection key, never connects. */
    internal fun autoMatchNiuCurrentWifiNow(model: InstrumentModel): Boolean {
        if (!NiuGlobalCurrentWifiPrefs.autoMatchEnabled(this) || !model.usesNiu) return false
        if (niuCurrentWifiSelectionBlocked(includeConnecting = false)) return false
        if (!niuWifiReadPermissionGranted()) return false
        val niu = niuSettings(model)
        val mode = niu.connectionMode
        if (!niuGlobalCurrentWifiModeSupported(mode)) return false
        val id = niuJoinKey(model, mode) ?: return false
        val ssid = niuReadCurrentWifiSsid(this) ?: return false
        val before = runCatching { niuJoinStore.read(id) }.getOrNull()
        if (mode == NiuConnectionMode.DASHBOARD_WIFI && before != null) return false
        val profiles = runCatching { niuJoinStore.allSavedWifiProfiles(id) }.getOrDefault(emptyList())
        val match = niuGlobalCurrentWifiMatch(true, true, ssid, profiles) ?: return false
        if (before?.name == match.name && before.password == match.password) return true
        val saved = runCatching { niuJoinStore.save(id, match) }.isSuccess
        if (saved) notifyNiuPresetSelectionChanged()
        return saved
    }

    internal fun niuCustomPresets(): List<NiuCustomPreset> = niuCustomPresetList

    private fun currentActiveNiuCustomPreset() =
        niuCustomPresetList.firstOrNull { it.id == activeNiuCustomPresetId }

    internal fun canEditNiuPresets(): Boolean = state.value.canChangeModel &&
        !state.value.connected && !state.value.connecting && !independentBusy() &&
        source == null && output == null && pendingIndependent == null

    private fun saveNiuCustomList(list: List<NiuCustomPreset>) {
        niuCustomPresetList = list
        NiuCustomPresetStore.save(niuCustomPrefs, list)
        val active = currentActiveNiuCustomPreset()
        mutableState.update { it.copy(niuPresetRevision = it.niuPresetRevision + 1,
            niuActiveCustomPresetId = active?.id, niuActiveCustomPresetName = active?.name) }
    }

    internal fun selectNiuCustom(id: String): Boolean {
        if (!canEditNiuPresets()) return false
        val item = niuCustomPresetList.firstOrNull { it.id == id } ?: return false
        switchModel(item.model, item)
        if (activeNiuCustomPresetId != id) return false
        markExplicitWifiPreset()
        return true
    }

    internal fun createNiuCustom(name: String, model: InstrumentModel, imported: NiuPresetShare?): Boolean {
        if (!canEditNiuPresets() || !model.usesNiu) return false
        val unique = niuUniqueCustomPresetName(name, niuCustomPresetList) ?: return false
        val value = if (imported == null) niuSettings(model)
            else niuLocalSettingsFromShare(imported, model, niuBuiltinSettings(model))
        val item = NiuCustomPreset(NiuCustomPresetStore.newId(), unique, model, value.copy(preset = NiuPresetKind.CUSTOM))
        saveNiuCustomList(niuCustomPresetList + item)
        return selectNiuCustom(item.id)
    }

    /** Creates and selects a Wi-Fi custom preset from the chosen built-in model's factory defaults. */
    internal fun createNiuFactoryCustom(name: String, model: InstrumentModel): Boolean {
        if (!canEditNiuPresets() || !model.usesNiu || model == InstrumentModel.NIU_BLE ||
            model.profile == null) return false
        val unique = niuUniqueCustomPresetName(name, niuCustomPresetList) ?: return false
        val before = niuCustomPresetList
        val item = NiuCustomPreset(
            NiuCustomPresetStore.newId(), unique, model, niuFactoryCustomSettings(model),
        )
        saveNiuCustomList(before + item)
        if (!selectNiuCustom(item.id)) {
            saveNiuCustomList(before)
            return false
        }
        return true
    }

    /** One-tap setup: appends a new Wi-Fi custom preset and applies it without overwriting other vehicles. */
    internal fun createNiuQuickWifiCustom(model: InstrumentModel, settings: NiuSettings): String? {
        if (!canEditNiuPresets() || !model.usesNiu || model == InstrumentModel.NIU_BLE) return null
        val before = niuCustomPresetList
        val item = niuQuickSetupNewWifiCustom(before, model, settings) ?: return null
        saveNiuCustomList(before + item)
        if (!selectNiuCustom(item.id)) {
            saveNiuCustomList(before)
            return null
        }
        return item.id
    }

    internal fun renameNiuCustom(id: String, name: String): Boolean {
        if (!canEditNiuPresets() || niuCustomPresetList.none { it.id == id }) return false
        val unique = niuUniqueCustomPresetName(name, niuCustomPresetList, id) ?: return false
        saveNiuCustomList(niuCustomPresetList.map { if (it.id == id) it.copy(name = unique) else it })
        return true
    }

    internal fun deleteNiuCustom(id: String): Boolean {
        if (!canEditNiuPresets()) return false
        if (id == activeNiuCustomPresetId) {
            selectModel(state.value.model)
            if (id == activeNiuCustomPresetId) return false
        }
        saveNiuCustomList(niuCustomPresetList.filterNot { it.id == id })
        return true
    }

    internal fun niuSettings(model: InstrumentModel = state.value.model): NiuSettings =
        currentActiveNiuCustomPreset()?.takeIf { it.model == model }?.settings?.withSupportedConnectionMode() ?: niuBuiltinSettings(model)

    internal fun niuBuiltinSettings(model: InstrumentModel): NiuSettings {
        require(model.usesNiu) { "当前输出不是小牛仪表" }
        // Existing installs without a per-model source key keep the saved global CarLife rate.
        return NiuSettingsStore.load(settings, model, legacySourceFps = state.value.fps)
    }

    internal fun effectiveProfile(model: InstrumentModel = state.value.model): StreamProfile? =
        if (model == InstrumentModel.IMPORTED) state.value.imported?.profile else niuEffectiveProfile(model) ?: model.profile

    private fun niuEffectiveProfile(model: InstrumentModel): StreamProfile? =
        if (model.usesNiu) niuSettings(model).toStreamProfile(model) else null

    internal fun applyNiuSettings(model: InstrumentModel, next: NiuSettings, resetDisplayArea: Boolean, manual: Boolean = true): Boolean {
        if (!model.usesNiu || model != state.value.model) return false
        if (source != null || output != null || state.value.connecting) {
            // Settings are immutable while projection/CarLife is running or a launch is waiting.
            return false
        }
        cancelNiuBleLaunchGate()
        if (pendingIndependent != null) {
            abortPendingIndependent("Wi-Fi 设置已更改，已取消独立源启动")
        }
        if (independentBusy()) return false
        if (source != null || output != null || state.value.connecting) return false
        val current = niuSettings(model)
        val saved = next.sanitizedFor(model, preserveAdvanced = activeNiuCustomPresetId != null)
        val edited = if (manual) niuEditedPreset(niuCustomPresetList, currentActiveNiuCustomPreset(), model, current, saved) else null
        if (edited != null) {
            val list = if (edited.id == activeNiuCustomPresetId) {
                niuCustomPresetList.map { if (it.id == edited.id) edited else it }
            } else niuCustomPresetList + edited
            activeNiuCustomPresetId = edited.id
            saveNiuCustomList(list)
            NiuCustomPresetStore.setActiveId(niuCustomPrefs, edited.id)
        } else if (activeNiuCustomPresetId == null && saved != current) {
            NiuSettingsStore.save(settings, model, saved)
        }
        if (current.connectionRouteChanged(saved)) {
            niuReconnectToken++
            stopNiuWheelAuxiliaryLink("连接方式或预设已变化")
            releaseNiuJoin()
            releaseNiuSetupBleLink()
            if (current.connectionMode == NiuConnectionMode.PHONE_HOTSPOT ||
                saved.connectionMode != NiuConnectionMode.PHONE_HOTSPOT) {
                releaseNiuTempHotspotOnLifecycle()
            }
            clearLearnedNiuTarget()
            publishNiuVehicleAddress(
                "连接方式或仪表 IP 已更改，旧地址已失效；请重新连接或读取地址。",
                false,
            )
            if (route != null) {
                route = null
                apRoute = false
                mutableState.update {
                    it.copy(connected = false, connecting = false,
                        connection = "连接方式或仪表 IP 已更改，请重新连接小牛仪表",
                        output = if (autoOutput) "等待连接仪表" else it.output)
                }
            }
        }
        if (resetDisplayArea) settings.edit().remove(niuDisplayAreaKey(model, saved)).apply()
        areaRevision.update { it + 1 }
        val (canvasW, canvasH) = resolvedCanvasFor(state.value.resolutionMode, model)
        mutableState.update { it.copy(resolvedCanvasWidth = canvasW, resolvedCanvasHeight = canvasH) }
        return true
    }

    internal fun requestNiuRefresh() {
        if (state.value.model.usesNiu) output?.requestNiuRefresh()
    }

    private fun niuNavigationBusy(): Boolean =
        if (!state.value.model.usesNiu) false
        else runCatching {
            NiuAuthorizedIntegration.projectionSourceState() == NiuProjectionSessionState.BUSY
        }.getOrDefault(false)

    private val wheelRotationRecognizer = NiuWheelDoubleRotationRecognizer()
    private var wheelRotationTimeout: Runnable? = null
    private var wheelGestureSender: ((BarGesture) -> Boolean)? = null

    private fun resetWheelRotationGesture() {
        wheelRotationTimeout?.let { main.removeCallbacks(it) }
        wheelRotationTimeout = null
        wheelGestureSender = null
        wheelRotationRecognizer.reset()
    }

    private fun scheduleWheelRotationTimeout() {
        wheelRotationTimeout?.let { main.removeCallbacks(it) }
        wheelRotationTimeout = null
        val deadline = wheelRotationRecognizer.deadlineMs ?: return
        val delay = maxOf(0L, deadline - SystemClock.elapsedRealtime())
        val runnable = object : Runnable {
            override fun run() {
                if (wheelRotationTimeout !== this) return
                wheelRotationTimeout = null
                if (barMapping != BarMapping.CUSTOM) {
                    resetWheelRotationGesture()
                    return
                }
                emitWheelRotation(wheelRotationRecognizer.tick(SystemClock.elapsedRealtime()))
                scheduleWheelRotationTimeout()
            }
        }
        wheelRotationTimeout = runnable
        main.postDelayed(runnable, delay)
    }

    private fun submitWheelRotation(gesture: BarGesture, sender: (BarGesture) -> Boolean): Boolean {
        if (barMapping != BarMapping.CUSTOM) {
            resetWheelRotationGesture()
            return sender(gesture)
        }
        wheelGestureSender = sender
        val outputs = wheelRotationRecognizer.input(gesture, SystemClock.elapsedRealtime())
        emitWheelRotation(outputs)
        scheduleWheelRotationTimeout()
        return true
    }

    private fun emitWheelRotation(outputs: List<NiuWheelRotationOutput>) {
        if (outputs.isEmpty()) return
        val sender = wheelGestureSender ?: return
        for (output in outputs) {
            val gesture = when (output) {
                is NiuWheelRotationOutput.Single -> output.gesture
                is NiuWheelRotationOutput.Double -> when (output.gesture) {
                    BarGesture.PLUS -> BarGesture.DOUBLE_PLUS
                    BarGesture.MINUS -> BarGesture.DOUBLE_MINUS
                    else -> continue
                }
            }
            sender(gesture)
        }
    }

    /**
     * NIU Bluetooth image projection reuses the already-authorized image BLE controller's wheel
     * notifications. No second BLE link or extra GATT write is created here.
     */
    internal fun onNiuBleWheel(direction: NiuWheelDirection, session: NiuAuthorizedWheelSession) {
        val live = state.value
        if (live.model != InstrumentModel.NIU_BLE) return
        val settings = NiuBleWheelSettingsStore.load(applicationContext)
        val dispatch = niuBleDispatchWheel(
            direction = direction,
            settings = settings,
            sessionReady = runCatching { session.isReady() }.getOrDefault(false),
            mapActive = bleIndependentSource?.mode == NiuWifiSourceMode.NAVIGATION,
            mapZoomEnabled = wheelMapZoomEnabled,
            mapStep = NiuNavigationStore.state.value.mapZoomStep,
            carLifeActive = live.carLifeRunning && live.pictureReady && !live.testPattern &&
                source != null && niuIndependent == null &&
                !niuIndependentStateFlow.value.running && !niuIndependentStateFlow.value.pending,
        )
        when (dispatch) {
            NiuBleWheelDispatch.Ignored -> resetWheelRotationGesture()
            is NiuBleWheelDispatch.MapZoom -> {
                resetWheelRotationGesture()
                NiuNavigationStore.setMapZoom(applicationContext, dispatch.nextStep)
            }
            is NiuBleWheelDispatch.CarLife -> {
                val sender: (BarGesture) -> Boolean = { gesture ->
                    val current = state.value
                    val currentSettings = NiuBleWheelSettingsStore.load(applicationContext)
                    if (current.model != InstrumentModel.NIU_BLE || !currentSettings.wheelZoomEnabled ||
                        !current.carLifeRunning || !current.pictureReady || current.testPattern ||
                        source == null || niuIndependent != null ||
                        niuIndependentStateFlow.value.running || niuIndependentStateFlow.value.pending ||
                        bleIndependentSource != null || !runCatching { session.isReady() }.getOrDefault(false)) {
                        false
                    } else {
                        val action = mapped(gesture, rotary = true)
                        action != HandlebarAction.NONE && source?.link?.dashboardKey(action.code) == true
                    }
                }
                submitWheelRotation(dispatch.gesture, sender)
            }
        }
    }

    internal fun onNiuWheel(direction: NiuWheelDirection, session: NiuAuthorizedWheelSession) {
        val model = state.value.model
        if (!model.usesNiu) return
        val independent = niuIndependentStateFlow.value
        if (niuIndependent != null || independent.running || independent.pending) {
            resetWheelRotationGesture()
            if (!independent.running || independent.mode != NiuWifiSourceMode.NAVIGATION || !session.isReady()) return
            val settings = niuSettings(model)
            if (!settings.wheelZoomEnabled) return
            val step = NiuNavigationStore.state.value.mapZoomStep
            val next = direction.mapZoomStep(step, settings.wheelInvert, wheelMapZoomEnabled)
            if (next != step) NiuNavigationStore.setMapZoom(applicationContext, next)
            return
        }
        if (output != null) niuWheelIntegration?.submit(direction.dbAppCmd, session)
    }

    /** Immutable identity captured when the owning MirrorSession is created, never at failure time. */
    private data class NiuRetryLaunchIdentity(
        val provider: NiuAuthorizedVehicleProjectionSession?,
        val generation: Long,
        val vehicleDigest: String?,
    )

    private var activeNiuLaunchIdentity: NiuRetryLaunchIdentity? = null

    private fun captureNiuRetryLaunchIdentity(): NiuRetryLaunchIdentity {
        val provider = niuValidatedProvider()
        return NiuRetryLaunchIdentity(
            provider = provider,
            generation = provider?.let { runCatching { it.generation() }.getOrNull() } ?: -1L,
            vehicleDigest = runCatching { currentNiuVehicleDigest() }.getOrNull(),
        )
    }

    private data class NiuRetryContext(
        val token: Int,
        val model: InstrumentModel,
        val mode: NiuConnectionMode,
        val manualTarget: String,
        val testPattern: Boolean,
        val source: CarLifeSession?,
        val setupMode: NiuConnectionMode?,
        val setupTarget: NiuIpv4?,
        val setupProvider: NiuAuthorizedVehicleProjectionSession?,
        val setupGeneration: Long,
        /** Provider/generation/vehicle identity bound when the launch started, even without setup. */
        val launchProvider: NiuAuthorizedVehicleProjectionSession?,
        val launchGeneration: Long,
        val launchVehicleDigest: String?,
    )

    private fun captureNiuRetryContext(
        model: InstrumentModel,
        testPattern: Boolean,
        activeSource: CarLifeSession?,
        launchIdentity: NiuRetryLaunchIdentity,
    ): NiuRetryContext {
        val niu = niuSettings(model)
        val mode = niu.connectionMode
        return NiuRetryContext(
            token = niuReconnectToken,
            model = model,
            mode = mode,
            manualTarget = niu.targetOverride(mode),
            testPattern = testPattern,
            source = activeSource,
            setupMode = niuSetupMode,
            setupTarget = niuSetupTarget,
            setupProvider = niuSetupProvider,
            setupGeneration = niuSetupGeneration,
            launchProvider = launchIdentity.provider,
            launchGeneration = launchIdentity.generation,
            launchVehicleDigest = launchIdentity.vehicleDigest,
        )
    }

    private var niuRetryRunnable: Runnable? = null
    private fun clearNiuRetryTimer() {
        niuRetryRunnable?.let(main::removeCallbacks)
        niuRetryRunnable = null
    }

    private fun niuRetryContextValid(context: NiuRetryContext): Boolean {
        if (niuNavigationBusy() || independentBusy()) return false
        val model = state.value.model
        val niu = runCatching { if (model.usesNiu) niuSettings(model) else null }.getOrNull()
        val modelAndModeMatch = model == context.model && niu != null &&
            model.usesNiu && niu.connectionMode == context.mode
        val targetMatches = modelAndModeMatch &&
            niu?.targetOverride(context.mode) == context.manualTarget &&
            niuSetupMode == context.setupMode && niuSetupTarget == context.setupTarget
        val provider = niuValidatedProvider()
        val launchIdentityMatches = niuRetryLaunchIdentityMatches(
            launchProviderBound = context.launchProvider != null,
            currentProviderBound = provider != null,
            sameProvider = provider != null && provider === context.launchProvider,
            providerReady = provider != null && runCatching { provider.isReady() }.getOrDefault(false),
            launchGeneration = context.launchGeneration,
            currentGeneration = provider?.let { runCatching { it.generation() }.getOrNull() ?: -1L } ?: -1L,
            launchVehicleDigest = context.launchVehicleDigest,
            currentVehicleDigest = runCatching { currentNiuVehicleDigest() }.getOrNull(),
        )
        val setupSessionMatches = launchIdentityMatches && if (context.setupMode == null) true else {
            niuSetupProvider === context.setupProvider && provider === context.setupProvider &&
                context.setupGeneration > 0L &&
                runCatching { provider?.generation() }.getOrNull() == context.setupGeneration &&
                runCatching { provider?.isReady() }.getOrNull() == true
        }
        val sourceMatches = context.testPattern || source === context.source
        return niuReconnectAllowed(
            tokenMatches = context.token == niuReconnectToken,
            modelAndModeMatch = modelAndModeMatch,
            targetMatches = targetMatches,
            setupSessionMatches = setupSessionMatches,
            outputIdle = output == null,
            sourceMatches = sourceMatches,
            independentBusy = independentBusy(),
        )
    }

    private fun cancelNiuRetryForChangedContext(context: NiuRetryContext, message: String) {
        if (context.token != niuReconnectToken) return
        clearNiuRetryTimer()
        if (independentBusy()) {
            niuAutoStopOutputRetryExhausted = false
            niuAutoStopOutputRunActive = false
            niuAutoStopPolicy.disarm()
            record("小牛重连已取消：小牛独立源正在启动或运行，未接管或释放独立源网络")
            return
        }
        niuAutoStopOutputRetryExhausted = false
        niuAutoStopOutputRunActive = false
        niuAutoStopPolicy.disarm()
        record("小牛重连已取消：车型、连接方式、仪表地址、车辆身份、授权会话或车辆导航状态已变化")
        releaseNiuJoin()
        clearNiuSetupTarget()
        releaseNiuTempHotspotOnLifecycle()
        if (output == null) {
            mutableState.update { it.copy(connecting = false, output = message) }
        }
    }

    /** Deep refresh: re-resolve the current Wi-Fi route and re-bind TCP, keeping source/test mode. */
    internal fun reconnectNiuOutput() {
        val model = state.value.model
        if (!model.usesNiu || output == null) return
        if (niuNavigationBusy()) {
            val message = "车辆导航忙，暂不深度重连；未断开其他会话，请稍后手动重试"
            record("小牛深度重连未执行：$message")
            mutableState.update { it.copy(output = message) }
            return
        }
        val wasTest = state.value.testPattern
        val activeSource = source
        val launchIdentity = activeNiuLaunchIdentity ?: captureNiuRetryLaunchIdentity()
        niuReconnectAttempts = 0
        stopOutput("正在重连小牛仪表…", retainNiuNetwork = true)
        if (!wasTest && source !== activeSource) return
        val context = captureNiuRetryContext(model, wasTest, activeSource, launchIdentity)
        if (!connectNiuAp(wasTest)) scheduleNiuRetry(context)
    }

    private fun scheduleNiuRetry(context: NiuRetryContext) {
        if (independentBusy()) {
            niuAutoStopOutputRetryExhausted = false
            niuAutoStopOutputRunActive = false
            niuAutoStopPolicy.disarm()
            clearNiuRetryTimer()
            record("小牛重连已取消：小牛独立源正在启动或运行，未接管或释放独立源网络")
            return
        }
        if (!niuRetryContextValid(context)) {
            val busy = niuNavigationBusy()
            cancelNiuRetryForChangedContext(
                context,
                if (busy) "车辆导航忙，已取消自动重连，未影响其他会话；请稍后手动重试"
                else "连接方式、仪表地址、车辆身份或授权会话已变化，已取消自动重连，请手动重试",
            )
            return
        }
        if (niuReconnectAttempts >= 5) {
            // Keep an already armed observation alive if the same CarLife source still runs
            // and a surviving vehicle BLE link may drop later; never add retry attempts.
            val keepAutoStop = niuAutoStopOutputRunActive && niuAutoStopPolicy.isArmed &&
                !context.testPattern && source != null && source === context.source
            if (keepAutoStop) {
                niuAutoStopOutputRetryExhausted = true
                scheduleNiuAutoStopSampling()
            } else {
                niuAutoStopOutputRetryExhausted = false
                niuAutoStopOutputRunActive = false
                niuAutoStopPolicy.reset()
            }
            clearNiuRetryTimer()
            releaseNiuJoin()
            clearNiuSetupTarget()
            releaseNiuTempHotspotOnLifecycle()
            mutableState.update {
                it.copy(output = "小牛仪表连接多次失败，未确认仪表已恢复，请检查 Wi-Fi 后手动重连")
            }
            return
        }
        val delay = (500L shl niuReconnectAttempts).coerceAtMost(8000L)
        niuReconnectAttempts++
        val remainingAttempts = (5 - niuReconnectAttempts).coerceAtLeast(0)
        record("小牛 TCP 重连 $niuReconnectAttempts/5（剩余 $remainingAttempts 次），等待 $delay ms")
        clearNiuRetryTimer()
        val retry = Runnable {
            niuRetryRunnable = null
            if (!niuRetryContextValid(context)) {
                val busy = niuNavigationBusy()
                cancelNiuRetryForChangedContext(
                    context,
                    if (busy) "车辆导航忙，已取消自动重连，未影响其他会话；请稍后手动重试"
                    else "连接状态、仪表地址、车辆身份或授权会话已变化，已取消自动重连，请手动重试",
                )
                return@Runnable
            }
            if (!connectNiuAp(context.testPattern)) scheduleNiuRetry(context)
        }
        niuRetryRunnable = retry
        main.postDelayed(retry, delay)
    }

    private fun phoneScreenSize(): Pair<Int, Int> {
        val wm = getSystemService(android.view.WindowManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && wm != null) {
            val bounds = wm.maximumWindowMetrics.bounds
            if (bounds.width() > 0 && bounds.height() > 0) return bounds.width() to bounds.height()
        }
        val dm = resources.displayMetrics
        return dm.widthPixels.coerceAtLeast(1) to dm.heightPixels.coerceAtLeast(1)
    }

    private val areaRevision = MutableStateFlow(0L)
    internal val displayAreaRevision = areaRevision.asStateFlow()

    internal fun displayArea(model: InstrumentModel): OutputDisplayArea {
        val profile = effectiveProfile(model) ?: return OutputDisplayArea()
        if (model.usesNiu) {
            val niu = niuSettings(model)
            val key = niuDisplayAreaKey(model, niu)
            val saved = settings.getString(key, null)
                ?: return niuDefaultDisplayArea(model, profile.width(), profile.height())
            return OutputDisplayArea.decode(saved).bounded(profile.width(), profile.height())
        }
        val saved = settings.getString("output_area_" + (if (model == InstrumentModel.IMPORTED) state.value.imported?.id else model.name), null)
        return (if (saved == null) defaultOutputDisplayArea(model) else OutputDisplayArea.decode(saved))
            .bounded(profile.width(), profile.height())
    }

    internal fun saveDisplayArea(model: InstrumentModel, area: OutputDisplayArea) {
        if (output != null || state.value.model != model) return
        val profile = effectiveProfile(model) ?: return
        val bounded = area.bounded(profile.width(), profile.height())
        val key = if (model.usesNiu) niuDisplayAreaKey(model, niuSettings(model))
        else "output_area_" + (if (model == InstrumentModel.IMPORTED) state.value.imported?.id else model.name)
        settings.edit().putString(key, bounded.encode()).apply()
        if (model.usesNiu) {
            niuIndependent?.updateDisplayArea(key, bounded)
            areaRevision.update { it + 1 }
        }
    }

    /** Reuse an already running local CarLife session and attach the instrument output once. */
    internal fun attachInstrumentToRunningCarLife(canReconnect: Boolean = false): Boolean {
        if (independentBusy()) {
            record("小牛独立源正在启动或运行，未接续 CarLife 仪表输出")
            return false
        }
        if (source == null || output != null || !state.value.model.usesNiu || state.value.connecting) return false
        keepRunning()
        niuReconnectToken++
        niuReconnectAttempts = 0
        autoOutput = true
        canReconnectVehicleWifi = canReconnect
        recovery.reset()
        mutableState.update { it.copy(output = "正在接续本机 CarLife 的小牛仪表连接…") }
        prepareInstrument(canReconnect)
        return true
    }

    internal fun startCarLife(
        withInstrument: Boolean = false,
        canReconnect: Boolean = false,
        host: LocalCarLifeHost? = null,
    ): Boolean {
        if (withInstrument && state.value.needsNiuModelSelection) return false
        val startModel = state.value.model
        if (withInstrument && startModel.usesNiu && !usesNiuAppHotspot(startModel) &&
            niuPhoneHotspotProfile(startModel) == null && canAutoProvisionNiuPhone(startModel, niuSettings(startModel))) {
            mutableState.update { it.copy(connection = "请在 Wi-Fi 预设中选择系统热点网络") }
            return false
        }
        if (startModel.usesNiu) record("启动 CarLife · " + startModel.title + " · " + niuSettings(startModel).connectionTitle)
        if (independentBusy()) {
            record("小牛独立源正在启动或运行，请先停止后再启动 CarLife")
            mutableState.update { it.copy(output = "小牛独立源正在启动或运行，请先停止后再启动 CarLife") }
            return false
        }
        if (source != null) return false
        pendingCarLifeOutput = false
        if (state.value.testPattern) stopOutput()
        keepRunning()
        niuReconnectToken++
        niuReconnectAttempts = 0
        rejectedCanvas = null
        mutableState.update { it.copy(pendingCarLifeStart = false) }
        wantedCanvas = null
        lastResize = -10000L
        autoOutput = withInstrument && state.value.model.isInstrument
        if (state.value.model == InstrumentModel.NIU_BLE) {
            niuBleLog.record("本机 CarLife · " + (host?.title ?: "手动启动") + " · 蓝牙图片输出")
        }
        recovery.reset()
        needsVehicleNavigation = autoOutput && state.value.model.supportsVehicleBle && vehicleBle.state.value.saved != null
        vehicleNavigationReady = false
        canReconnectVehicleWifi = canReconnect
        pendingVehicleTarget = null
        promptedForInstrument = false
        val retryStarterRestart = (host == LocalCarLifeHost.BAIDU_CARLIFE || host == LocalCarLifeHost.SAMSUNG) &&
            SamsungCarLifeHost.isSamsungDevice(Build.MANUFACTURER, Build.BRAND)
        connectCarLifeSource(host, retryStarterRestart)
        if (autoOutput) beginInstrument(canReconnect)
        return true
    }

    internal fun resumeOutput(canReconnect: Boolean) {
        if (source == null || route == null || output != null || !state.value.model.isInstrument) return
        if (needsVehicleNavigation && (vehicleNavigationReady || vehicleBle.state.value.busy)) {
            startOutput(false)
            return
        }
        autoOutput = true
        beginInstrument(canReconnect)
    }

    private fun beginInstrument(canReconnect: Boolean) {
        recovery.reset()
        needsVehicleNavigation = state.value.model.supportsVehicleBle && vehicleBle.state.value.saved != null
        vehicleNavigationReady = false
        canReconnectVehicleWifi = canReconnect
        pendingVehicleTarget = null
        if (needsVehicleNavigation) {
            if (vehicleBle.startNavigation()) mutableState.update { it.copy(output = "正在通过蓝牙唤醒九号仪表…") }
            else mutableState.update { it.copy(output = vehicleBle.state.value.status) }
        } else prepareInstrument(canReconnect)
    }

    private fun canvasKey(host: LocalCarLifeHost?): String? {
        val model = state.value.model
        if (model.usesNiu || model == InstrumentModel.IMPORTED || host != LocalCarLifeHost.BAIDU_CARLIFE || !model.isInstrument ||
            model == InstrumentModel.CFMOTO_800MTX ||
            getSharedPreferences("android_navigation", MODE_PRIVATE).getBoolean("full_amap", false)) return null
        return "instrument_canvas_" + model.name + "_" + displayArea(model).encode()
    }

    private fun connectCarLifeSource(
        host: LocalCarLifeHost?, retryStarterRestart: Boolean,
        target: Pair<Int, Int>? = null, fallback: Pair<Int, Int>? = null,
    ) {
        val previous = source.takeIf { target != null }
        val browserSize = if (state.value.model == InstrumentModel.BROWSER) {
            settings.getString("browser_preferred_size", null)?.split('×')?.let { parts ->
                val width = parts.getOrNull(0)?.toIntOrNull() ?: return@let null
                val height = parts.getOrNull(1)?.toIntOrNull() ?: return@let null
                browserCanvasSize(width, height)
            }
        } else null
        val fullAmap = Build.VERSION.SDK_INT >= 29 &&
            getSharedPreferences("android_navigation", MODE_PRIVATE).getBoolean("full_amap", false)
        val model = state.value.model
        val usesPortraitDefault = model == InstrumentModel.CFMOTO_800MTX
        val (preferredWidth, preferredHeight) = if (model == InstrumentModel.NIU_BLE) {
            resolvedCanvasFor(CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL)
        } else if (fullAmap || usesPortraitDefault || model.usesNiu) {
            resolvedCanvasFor(state.value.resolutionMode)
        } else if (model.isInstrument) {
            state.value.imported?.sourceSize ?: instrumentCanvas(checkNotNull(model.profile), displayArea(model))
        } else {
            InstrumentOutput.WIDTH to InstrumentOutput.HEIGHT
        }
        val niu = if (state.value.model.usesNiu) niuSettings(state.value.model) else null
        val effectiveFps = if (state.value.model.profile?.usesMtxHandshake() == true || state.value.model.is500rr) {
            state.value.model.profile?.let { minOf(state.value.fps, it.fps()) } ?: state.value.fps
        } else state.value.fps
        val remembered = canvasKey(host)?.let { cachedInstrumentSize(settings.getString(it,null)) }
        val size = target ?: browserSize ?: remembered ?: (preferredWidth to preferredHeight)
        val audio = if (state.value.model == InstrumentModel.BROWSER && state.value.browserSound)
            previous?.browserAudio ?: BrowserAudioFeed() else null
        val recoverySize = fallback ?: if (target == null &&
            (host == LocalCarLifeHost.BAIDU_CARLIFE || state.value.model == InstrumentModel.NIU_BLE) &&
            size != (848 to 480) && (!fullAmap || model == InstrumentModel.NIU_BLE) && !usesPortraitDefault) {
            if (!model.usesNiu && remembered != null && remembered != (preferredWidth to preferredHeight)) preferredWidth to preferredHeight
            else 848 to 480
        } else null
        val sourceFps = niu?.resolvedSourceFps() ?: effectiveFps
        if (niu != null) {
            record("小牛源帧率：${niu.sourceFrameRateLabel}；发送 ${niu.fpsLabel}（启动实际 ${niu.effectiveFps()} FPS）")
        }
        val session = CarLifeSession(sourceFps, size.first, size.second, audio, host, retryStarterRestart, recoverySize)
        source = session
        previous?.close()
        session.attach(previewSurface)
        val hostLabel = host?.title ?: "车联组件"
        val connectTimeout = if (host == LocalCarLifeHost.VIVO_JOVI) 60_000L else 45_000L
        mutableState.update { it.copy(carLifeRunning = true, testFinished = false, pictureReady = false, fullAmapPending = false, source = "等待 ${hostLabel} 的本机 CarLife 连接") }
        val connect = Runnable {
            if (source === session) receiver.execute { if (!session.link.isClosed) session.link.connect(connectTimeout) }
        }
        if (previous == null) connect.run() else main.postDelayed(connect, 850)
        if (fallback != null) main.postDelayed({
            if (source === session && !session.hasPicture) session.restoreCanvas()
        }, 8000)
        if (state.value.model == InstrumentModel.BROWSER) startBrowser()
        if (browserUsesJpeg || output != null && !state.value.testPattern) session.enableInstrument(true)
        main.postDelayed({
            if (source === session && !session.hasPicture) {
                receiver.execute { session.link.requestKeyframe() }
            }
        }, connectTimeout + 5_000)
        main.postDelayed({
            if (source === session && !session.hasPicture) {
                if (recoverySize != null) session.restoreCanvas()
                else finishSource(session, "等待 CarLife 首帧超时，请检查 ${hostLabel} 版本和连接界面")
            }
        }, connectTimeout + 30_000)
    }

    private fun vehicleNavigationChanged(ready: Boolean, message: String) {
        if (!needsVehicleNavigation || !autoOutput || source == null) return
        vehicleNavigationReady = ready
        if (ready) {
            prepareInstrument(canReconnectVehicleWifi)
        } else {
            stopOutput(message)
            mutableState.update { it.copy(output = message) }
        }
    }

    private fun prepareInstrument(canReconnect: Boolean) {
        if (state.value.model.usesNiu) {
            if (independentBusy()) {
                record("小牛独立源正在启动或运行，已跳过旧流程自动输出")
                return
            }
            if (route != null) {
                startOutput(false)
                return
            }
            val niu = niuSettings(state.value.model)
            if (niu.connectionMode == NiuConnectionMode.WIFI_DIRECT_P2P) {
                if (state.value.connecting) {
                    mutableState.update { it.copy(output = "正在核对小牛 P2P 仪表，连接后继续投屏…") }
                    return
                }
                val key = state.value.model.name
                val name = settings.getString("niu_p2p_target_name_$key", null)
                val mac = settings.getString("niu_p2p_target_mac_$key", null)
                val target = if (name != null && mac != null) runCatching { Target(name, mac) }.getOrNull() else null
                if (canReconnect && target != null) {
                    mutableState.update { it.copy(output = "正在通过 P2P 重连上次的小牛仪表…") }
                    p2p.connect(target, true)
                } else {
                    val message = "Wi-Fi 直连（P2P）模式：请在连接设置扫描并选择自己的小牛仪表"
                    mutableState.update { it.copy(output = message) }
                    record("CarLife 自动输出 · $message")
                }
                return
            }
            mutableState.update { it.copy(output = "正在检查小牛投屏网络…") }
            connectInstrumentAp()
            return
        }
        if (state.value.model.usesEasyConnBle) {
            if (route != null) {
                startOutput(false)
                return
            }
            val saved = state.value.easyConnBleDevice
            val canBleReconnect = canReconnect && EasyConnBleLink.hasPermissions(this, scan = false)
            val message = when {
                state.value.connecting -> "正在通过蓝牙与仪表建网…"
                saved == null -> "请先在输出设置中扫描并连接亿连仪表蓝牙"
                !canBleReconnect -> "请在输出设置中授权蓝牙与 Wi-Fi 权限后连接仪表"
                else -> "正在自动通过蓝牙重连 ${saved.name}…"
            }
            mutableState.update { it.copy(output = message) }
            record("CarLife 自动输出 · $message")
            if (saved != null && canBleReconnect && !state.value.connecting) connectEasyConnBle(saved)
            return
        }
        if (state.value.model.usesThinkerRide && state.value.thinkerRideDevice == null) {
            mutableState.update { it.copy(output = "请先扫描并选择仪表蓝牙") }
            return
        }
        val vehicleTarget = if (needsVehicleNavigation) pairedVehicleTarget() else null
        if (route != null && (!needsVehicleNavigation || route?.target() == vehicleTarget)) {
            startOutput(false)
            return
        }
        val model = state.value.model
        if (model == InstrumentModel.IMPORTED && route == null && !state.value.connecting &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val saved = state.value.imported?.id?.let(::rememberedProfileAp)
            if (saved != null) {
                val existing = selectedHotspot(model)
                if (existing != null && existing.ssid == saved.first.ssid &&
                    existing.bssid.equals(saved.first.bssid, true)) {
                    connectInstrumentAp(existing, instrumentGateway())
                    if (route != null) return
                }
                val msg = "正在自动连接已记住的仪表热点 · ${saved.first.ssid}"
                mutableState.update { it.copy(output = msg) }
                record("CarLife 自动输出 · $msg")
                connectProfileAp(saved.first, saved.second, remember = true)
                return
            }
        }
        val key = connectionKey(model)
        val name = settings.getString("target_name_" + key, null)
        val mac = settings.getString("target_mac_" + key, null)
        val target = if (needsVehicleNavigation) vehicleTarget
        else if (name != null && mac != null && model.matchesP2p(name, state.value.showAllP2pDevices)) {
            runCatching { Target(name, mac) }.getOrNull()
        } else null
        val message = when {
            needsVehicleNavigation && route != null -> "当前 Wi-Fi 仪表未与此车辆关联，请断开后重新选择仪表"
            state.value.connecting -> "等待连接仪表"
            target == null && needsVehicleNavigation -> "导航已开启，请扫描并选择这辆车的 Wi-Fi 仪表"
            model == InstrumentModel.IMPORTED -> "正在检查已有连接，首次使用请到连接设置确认仪表"
            model == InstrumentModel.ZONGSHEN_RC401 -> "请到连接设置填写加入手机热点的仪表地址"
            target == null -> "请到连接设置选择仪表 · ${model.connectionMethod}"
            !canReconnect -> "请在当前输出中授权并连接仪表"
            else -> "正在重连上次的仪表"
        }
        mutableState.update { it.copy(output = message) }
        record("CarLife 自动输出 · " + message)
        if (route == null && !state.value.connecting && (model.supportsPeer || model.supportsAp)) {
            inspectConnections(tryRememberedAp = true) {
                val existing = state.value.existingPeer
                if (autoOutput && model.supportsPeer && target != null && canReconnect) {
                    if (existing == target) p2p.connect(target, true, true)
                    else if (existing == null && model != InstrumentModel.IMPORTED) p2p.connect(target, true)
                }
            }
        }
    }

    private val dashboardTouch = DashboardTouch(::touch)
    private var lastButton = -250L
    private fun inputKey(key: String) = "input_" + (state.value.imported?.id ?: state.value.model.name) + "_" + key
    internal fun inputEnabled(key: String) = settings.getBoolean(inputKey(key),false)
    internal var barMapping: BarMapping
        get() = BarMapping.resolve(settings.getString(inputKey("mapping"), null),
            BarGesture.entries.any { settings.contains(inputKey(it.name)) || settings.contains(inputKey("wheel_" + it.name)) })
        set(value) { settings.edit().putString(inputKey("mapping"), value.name).apply() }

    // Handlebar changes must not replace a Wi-Fi profile or restart an active connection.
    internal fun saveWheelControls(model: InstrumentModel, presetId: String?, controls: NiuSettings): Boolean {
        if (!model.usesNiu || model != state.value.model || activeNiuCustomPresetId != presetId) return false
        val saved = niuSettings(model).withWheelControls(controls)
        if (presetId == null) {
            NiuSettingsStore.save(settings, model, saved)
        } else {
            val active = currentActiveNiuCustomPreset()?.takeIf { it.model == model } ?: return false
            saveNiuCustomList(niuCustomPresetList.map {
                if (it.id == active.id) it.copy(settings = it.settings.withWheelControls(controls)) else it
            })
        }
        niuWheelIntegration?.update(saved.wheelZoomEnabled, saved.wheelInvert)
        syncNiuWheelAuxiliaryLink()
        return true
    }
    internal var wheelMapZoomEnabled: Boolean
        get() = settings.getBoolean(inputKey("wheel_map_zoom"), true)
        set(value) = setInputEnabled("wheel_map_zoom", value)

    internal fun mapped(gesture: BarGesture, rotary: Boolean = false): HandlebarAction {
        val rotaryDouble = rotary && (gesture == BarGesture.DOUBLE_PLUS || gesture == BarGesture.DOUBLE_MINUS)
        val stored = if (rotaryDouble) {
            settings.getString(inputKey("wheel_" + gesture.name), null)
        } else {
            val value = if (rotary) settings.getString(inputKey("wheel_" + gesture.name), null) else null
            value ?: settings.getString(inputKey(gesture.name), null)
        }
        return barMapping.action(gesture, stored)
    }
    internal fun mapKey(gesture: BarGesture, action: HandlebarAction, rotary: Boolean = false) {
        val wheelKey = inputKey("wheel_" + gesture.name)
        val edit = settings.edit()
        // Preserve the previously shared action before changing volume for the first time.
        if (!rotary && state.value.model.usesNiu &&
            (gesture == BarGesture.PLUS || gesture == BarGesture.MINUS) && !settings.contains(wheelKey)) {
            edit.putString(wheelKey, mapped(gesture).name)
        }
        edit.putString(if (rotary) wheelKey else inputKey(gesture.name), action.name).apply()
    }
    internal fun sendKey(action: HandlebarAction) {
        if (state.value.pictureReady && action != HandlebarAction.NONE) source?.link?.dashboardKey(action.code)
    }
    internal fun setInputEnabled(key: String, enabled: Boolean) {
        if (key == "instrument_touch" && !enabled) dashboardTouch.release()
        settings.edit().putBoolean(inputKey(key),enabled).apply()
    }

    internal fun restoreDashboard() {
        val sent = state.value.model == InstrumentModel.HONDA_NS125LA && output?.restorePage() == true
        NiuToast.makeText(this, if (sent) "已请求恢复投屏页" else "请等首帧发出后再试，操作间隔 3 秒", android.widget.Toast.LENGTH_SHORT).show()
    }

    internal fun stopCarLife() {
        mutableState.update { it.copy(pendingCarLifeStart = false) }
        niuAutoStopOutputRetryExhausted = false
        niuAutoStopOutputRunActive = false
        niuAutoStopIndependentRunActive = false
        niuAutoStopBlePhotoActive = false
        niuAutoStopBlePhotoRunActive = false
        niuAutoStopPolicy.reset()
        niuWifiOwner.stop()
        stopNiuWheelAuxiliaryLink("CarLife 已停止")
        releaseNiuSetupBleLink()
        autoBlocked = true
        val session = source
        if (session != null) finishSource(session, "CarLife 已停止")
        else if (!state.value.outputRunning && profileAp.isActive) disconnect()
    }

    private fun finishSource(session: CarLifeSession, message: String) {
        if (source !== session) return
        source = null
        pendingCarLifeOutput = false
        endWidgetSession()
        wantedCanvas = null
        resizeTask?.let { main.removeCallbacks(it) }
        resizeTask = null
        stopBrowser()
        autoOutput = false
        inspection++
        endVehicleNavigation()
        val p2pAction = state.value.niuP2pStopAction(niuP2pMode(), !apRoute && route?.target() != null)
        if (p2pAction == NiuP2pStopAction.CANCEL_PENDING) disconnect()
        if (!state.value.testPattern) {
            stopOutput()
            if (p2pAction == NiuP2pStopAction.RECHECK) p2p.recheckAfterProjection()
            if (easyConnBleLink != null || profileAp.isActive ||
                state.value.model == InstrumentModel.ZONGSHEN_RC401 && apRoute) disconnect()
            mutableState.update { it.copy(output = "投屏已停止", outputFailure = null) }
        }
        session.close()
        mutableState.update { it.copy(carLifeRunning = false, pictureReady = false, fullAmapPending = false, source = message) }
        record(message)
        releaseForegroundIfIdle()
    }

    internal fun startOutput(testPattern: Boolean) {
        startOutputInternal(testPattern)
    }

    private fun startOutputInternal(
        testPattern: Boolean,
        gateNotice: String = "",
        skipBleGate: Boolean = false,
    ) {
        if (state.value.needsNiuModelSelection) {
            record("未启动投屏：尚未选择小牛车型")
            return
        }
        if (independentBusy()) {
            record("小牛独立源正在启动或运行，已阻止旧投屏/测试图启动")
            mutableState.update { it.copy(output = "小牛独立源正在启动或运行，请先停止后再启动投屏或测试图") }
            return
        }
        niuReconnectToken++
        var target = route
        if (target == null) {
            val currentModel = state.value.model
            val currentNiu = if (currentModel.usesNiu) niuSettings(currentModel) else null
            if (currentNiu?.connectionMode == NiuConnectionMode.PHONE_HOTSPOT) {
                target = recoverNiuPhoneHotspotOutputRoute(null)
            }
            if (target == null) {
                record("未启动投屏：没有可用的仪表路由（${currentNiu?.connectionTitle ?: currentModel.title}）")
                return
            }
        }
        if (apRoute && state.value.model == InstrumentModel.ZONGSHEN_RC401) {
            if (Rc401Hotspot.route(this, target.remote().hostAddress.orEmpty()) != target) {
                record("未启动投屏：热点路由与当前仪表地址不一致")
                disconnect()
                return
            }
        } else if (apRoute) {
            val routeModel = state.value.model
            val phoneHotspot = routeModel.usesNiu && runCatching {
                niuSettings(routeModel).connectionMode == NiuConnectionMode.PHONE_HOTSPOT
            }.getOrDefault(false)
            if (phoneHotspot) {
                if (!niuPhoneHotspotRouteLive(target)) {
                    val failedInterface = target.iface()
                    val refreshed = recoverNiuPhoneHotspotOutputRoute(target)
                    if (refreshed == null || !niuPhoneHotspotRouteLive(refreshed)) {
                        record("未启动小牛投屏：手机热点接口不可用（$failedInterface 未就绪或本机地址不匹配）")
                        mutableState.update {
                            it.copy(output = "手机热点接口已变化或已关闭，未启动仪表投屏；请确认手机热点仍开启后重试")
                        }
                        disconnect()
                        return
                    }
                    target = refreshed
                }
                // Tethering AP interfaces are often absent from ConnectivityManager networks;
                // the live NetworkInterface check above is authoritative in phone-hotspot mode.
            } else {
                if (!routeModel.usesNiu && !bypassApRoute && (selectedAp == null || selectedAp != selectedHotspot(routeModel))) {
                    record("未启动投屏：当前热点与所选仪表热点不一致")
                    disconnect()
                    mutableState.update { it.copy(connection = "热点已变化，请重新确认仪表网络") }
                    return
                }
                val network = target.network()
                val bypassNiuValidation = routeModel.usesNiu && runCatching {
                    niuManualLocalOverride(niuSettings(routeModel)) != null
                }.getOrDefault(false)
                if (network != null) {
                    val link = getSystemService(ConnectivityManager::class.java).getLinkProperties(network)
                    if (link == null ||
                        !bypassNiuValidation && (routeModel.usesThinkerRide || routeModel.usesNiu || routeModel.is500rr) &&
                        link.linkAddresses.none { it.address == target.local() } ||
                        !bypassNiuValidation && routeModel.is500rr && link.routes.none { it.isDefaultRoute && it.gateway == target.remote() }) {
                        record(if (link == null) {
                            "未启动投屏：仪表网络信息不可用（接口 ${target.iface()}）"
                        } else if (routeModel.is500rr && link.routes.none { it.isDefaultRoute && it.gateway == target.remote() }) {
                            "未启动投屏：500RR 默认路由不匹配（接口 ${target.iface()}）"
                        } else {
                            "未启动投屏：仪表网络地址不匹配（接口 ${target.iface()}）"
                        })
                        disconnect()
                        return
                    }
                } else if (!bypassNiuValidation && (routeModel.usesThinkerRide || routeModel.usesNiu)) {
                    val localUp = runCatching {
                        val nic = NetworkInterface.getByName(target.iface()) ?: return@runCatching false
                        nic.isUp && nic.interfaceAddresses.any { it.address == target.local() }
                    }.getOrDefault(false)
                    if (!localUp) {
                        record("未启动投屏：本机接口不可用（${target.iface()} 不存在或地址不匹配）")
                        disconnect()
                        return
                    }
                }
            }
        }
        if (needsVehicleNavigation && (!vehicleNavigationReady || target.target() != pairedVehicleTarget())) {
            record("未启动投屏：车辆导航未就绪或未关联当前仪表")
            if (vehicleNavigationReady) mutableState.update { it.copy(output = "请先在车辆配对中关联当前仪表") }
            return
        }
        if ((!testPattern && source == null) || output != null) {
            record(if (output != null) "未启动投屏：已有仪表投屏会话" else "未启动投屏：当前没有 CarLife 画面源")
            return
        }
        val settings = state.value
        val model = settings.model
        val preset = settings.imported?.profile ?: model.profile
        if (preset == null) {
            record("未启动投屏：当前车型缺少投屏参数预设")
            return
        }
        if (model == InstrumentModel.IMPORTED && settings.imported?.address != target.remote()?.hostAddress) {
            record("未启动投屏：仪表地址与所选预设不一致")
            mutableState.update { it.copy(outputFailure = "当前仪表地址与预设不符，请重新确认连接。") }
            autoOutput = false
            return
        }
        if (!testPattern && state.value.carLifeRunning && !state.value.pictureReady) {
            // CarWith/CarLife may take several seconds to open its local ports and deliver the
            // first decodable picture. Starting the dashboard session now would hit its 15 s
            // first-frame timeout before any source frame exists, leaving a black screen.
            if (!pendingCarLifeOutput) {
                pendingCarLifeOutput = true
                record("CarLife 画面尚未就绪，暂不启动仪表投屏，等待首个关键帧")
            }
            mutableState.update { it.copy(output = "等待 CarLife 画面就绪后启动投屏") }
            return
        }
        pendingCarLifeOutput = false
        if (model.usesNiu) {
            autoMatchNiuCurrentWifiNow(model)
        }
        val niu = if (model.usesNiu) niuSettings(model) else null
        if (!skipBleGate && niu != null && niu.p2pTransmitActive) {
            val started = withNiuDirectBleGate(NiuBleGatePurpose.OUTPUT) { outcome ->
                when (outcome.kind) {
                    NiuBleGateOutcomeKind.BLOCKED, NiuBleGateOutcomeKind.CANCELLED -> {
                        record("小牛直连启动已阻止（BLE 占用核验）：${outcome.message}")
                        mutableState.update {
                            it.copy(
                                connecting = false,
                                output = outcome.message,
                                connection = outcome.message,
                                niuLinkStage = "BLE 占用核验未通过 · 未启动小牛 TCP",
                                niuLastReply = "",
                                niuBleGateNotice = "",
                            )
                        }
                        releaseForegroundIfIdle()
                    }
                    NiuBleGateOutcomeKind.READY, NiuBleGateOutcomeKind.UNVERIFIED -> {
                        record(if (outcome.kind == NiuBleGateOutcomeKind.READY) {
                            "小牛直连 BLE 核验通过：${outcome.message}"
                        } else {
                            "小牛直连 BLE 核验提示（未核验）：${outcome.message}"
                        })
                        startOutputInternal(testPattern, gateNotice = outcome.message, skipBleGate = true)
                    }
                }
            }
            if (!started) {
                record("小牛启动已忽略：已有 BLE 占用核验或启动正在进行")
            }
            return
        }
        val thinkerRideBle = if (model.usesThinkerRide) {
            val device = settings.thinkerRideDevice
            val message = when {
                device == null -> "请先扫描并选择仪表蓝牙"
                !ThinkerRideBle.hasPermissions(this, scan = false) -> "请允许蓝牙权限后重新连接仪表"
                else -> null
            }
            if (device == null || message != null) {
                record("未启动投屏：${message ?: "未选择仪表蓝牙设备"}")
                mutableState.update { it.copy(output = message.orEmpty(), outputFailure = message) }
                return
            }
            thinkerRideScanner.stop()
            ThinkerRideBle(applicationContext, device.address, model.byteCatBLE)
        } else null
        keepRunning()
        lateinit var session: InstrumentOutput
        // A valid navigation ACK may arrive before the first video write.
        // These flags belong to this output session and are accessed on main.
        var niuFrameSent = false
        var niuReplyReceived = false
        val profile = when {
            model == InstrumentModel.NINEBOT_FIVE ->
                StreamProfile(preset.width(), preset.height(), settings.fps.coerceAtMost(30),
                    preset.bitrate(), 0, StreamProfile.Scale.FIT)
            niu != null -> niu.toStreamProfile(model)
            else -> preset
        }
        val niuOptions = niu?.toStreamOptions()
        val cacheScope = if (niu?.connectionMode == NiuConnectionMode.PHONE_HOTSPOT)
            phoneRouteScope(model) else null
        val phonePeers = if (niu?.connectionMode == NiuConnectionMode.PHONE_HOTSPOT) {
            val current = phonePeers(model, target.local())
            val discovered = niuSetupPeers
            niuSetupPeers = null
            discovered?.takeIf { it.link == current?.link && niuSetupTarget?.toInet4Address() == target.remote() }
                ?: current
        } else null
        val niuAspect = niu?.aspectCompensation ?: NiuAspectCompensation.NONE
        var canvasW = profile.width()
        var canvasH = profile.height()
        var failed: String? = null
        // Capture the owning session identity before MirrorSession starts; late callbacks
        // must never re-read a newer vehicle/authorization session as their launch identity.
        val niuLaunchIdentity = if (model.usesNiu) captureNiuRetryLaunchIdentity() else null
        session = InstrumentOutput(
            this, target, profile, if (testPattern) null else preview, displayArea(model),
            phonePeers = phonePeers,
            dashboardRecovery = dashboardRecovery(model),
            thinkerRideBle = thinkerRideBle,
            onGeometry = { width, height ->
                main.post {
                    canvasW = width
                    canvasH = height
                    if (output === session && !testPattern && model != InstrumentModel.CFMOTO_800MTX &&
                        !getSharedPreferences("android_navigation", MODE_PRIVATE).getBoolean("full_amap", false) &&
                        (width != profile.width() || height != profile.height())) {
                        scheduleCanvas(instrumentCanvas(profile, displayArea(model), width, height))
                    }
                }
            },
            onStatus = { status ->
                main.post {
                    if (output === session) mutableState.update { it.copy(output = status) }
                }
            },
            onLog = { message ->
                main.post {
                    if (output === session) {
                        if (message.contains("失败")) failed = message
                        record(message)
                    }
                }
            },
            onFinished = { reason ->
                main.post {
                    if (output === session) {
                        val raw = reason ?: failed ?: "仪表投屏会话已结束"
                        val message = if (model.usesNiu && (raw.contains("失败") || raw.contains("拒绝") || raw.contains("占用")))
                            if (raw.contains("拒绝") || raw.contains("占用"))
                                "$raw；未确认仪表已恢复，已停止自动重试；若提示通道占用，请先停止其它投屏或蓝牙连接后手动重试"
                            else "$raw；未确认仪表已退出导航或恢复，请检查连接后手动重试"
                        else raw
                        stopOutput(message)
                        if (profileAp.isActive) disconnect()
                        mutableState.update { it.copy(outputFailure = message) }
                        if (needsVehicleNavigation) {
                            autoOutput = false
                            endVehicleNavigation()
                        }
                    }
                }
            },
            onAcknowledged = { elapsed ->
                main.post {
                    if (output === session) {
                        recovery.acknowledged(elapsed)
                        mutableState.update { it.copy(lastReplyMs = elapsed) }
                    }
                }
            },
            imported = settings.imported,
            onInput = { button, payload ->
                if (!testPattern && payload.size <= 512) main.post {
                    if (output !== session || !state.value.pictureReady) return@post
                    if (button && profile.isZeeho() && inputEnabled("instrument_buttons")) {
                        val key = dashboardButton(payload) ?: return@post
                        val now = android.os.SystemClock.elapsedRealtime()
                        if (now - lastButton >= 200) {
                            lastButton = now
                            val action = HandlebarAction.dashboard(key)
                            if (action != null) sendKey(action)
                            else runCatching { getSystemService(android.media.AudioManager::class.java).handleDashboardKey(key) }
                        }
                    } else if (!button && inputEnabled("instrument_touch")) {
                        dashboardTouch.receive(payload,profile.isZeeho()) { x,y ->
                            val area = displayArea(model).bounded(canvasW,canvasH)
                            if (x !in area.left until canvasW-area.right || y !in area.top until canvasH-area.bottom)
                                return@receive null
                            val live = state.value
                            if (live.width <= 0 || live.height <= 0) return@receive null
                            val r = profile.rect(live.width,live.height,
                                canvasW-area.left-area.right,canvasH-area.top-area.bottom)
                            val u = (x-area.left-r[0]) / (r[2]-r[0])
                            val v = (y-area.top-r[1]) / (r[3]-r[1])
                            if (u >= 0 && u < 1 && v >= 0 && v < 1) u to v else null
                        }
                    }
                }
            },
            onTransportLost = { reason ->
                main.post {
                    if (output !== session) return@post
                    val activeSource = source
                    if (model.usesNiu) {
                        stopOutput(reason, retainNiuNetwork = true)
                        record("小牛投屏中断，仅按现有策略有限重连；未确认仪表已恢复")
                        if (!testPattern && source !== activeSource) return@post
                        val launchIdentity = niuLaunchIdentity ?: captureNiuRetryLaunchIdentity()
                        scheduleNiuRetry(captureNiuRetryContext(model, testPattern, activeSource, launchIdentity))
                        return@post
                    }
                    val sameRouteRetry = model == InstrumentModel.VOGE_SR250GT || model.is500rr
                    val recover = !testPattern && autoOutput && activeSource != null &&
                        (sameRouteRetry || model == InstrumentModel.NINEBOT_FIVE || model == InstrumentModel.NINEBOT_SEVEN) &&
                        route == target
                    stopOutput(reason)
                    if (recover) {
                        val name = if (sameRouteRetry) model.title else "九号"
                        val delayMs = recovery.nextDelay(sameRouteRetry) ?: run {
                            record("$name 连续恢复失败，请检查连接后重新启动投屏")
                            return@post
                        }
                        record("$name 传输中断，$delayMs 毫秒后重试")
                        main.postDelayed({
                            if (source === activeSource && autoOutput && route == target &&
                                state.value.model == model && output == null) {
                                startOutput(false)
                            }
                        }, delayMs)
                    }
                }
            },
            onLinkReady = {
                main.post {
                    if (output === session) {
                        session.connectedPhoneHost()?.let { rememberPhoneHost(model, cacheScope, target, it) }
                        // A short connect/drop loop must not refill the retry budget.
                        if (model.usesNiu) main.postDelayed({
                            if (output === session) niuReconnectAttempts = 0
                        }, 15_000L)
                        niuFrameSent = true
                        val stage = niuHomeLinkStatus(niuFrameSent, niuReplyReceived)
                        mutableState.update {
                            it.copy(connected = true, connecting = false,
                                connection = "小牛仪表 · $stage", niuLinkStage = stage)
                        }
                        if (model.usesNiu) {
                            niuBleLog.record("小牛投屏 · TCP 已连通且实际首帧已写入成功，画面显示待实车核实")
                        }
                    }
                }
            },
            onNiuTcpConnected = {
                main.post {
                    if (output === session) {
                        niuFrameSent = false
                        niuReplyReceived = false
                        mutableState.update {
                            it.copy(connected = false, connecting = true, niuLastReply = "",
                                connection = "小牛仪表 TCP 已连通，等待首帧写入；画面未确认",
                                niuLinkStage = niuHomeLinkStatus(false, false))
                        }
                    }
                }
            },
            onNiuValidReply = { latencyMillis ->
                main.post {
                    if (output === session) {
                        niuReplyReceived = true
                        dashboardSourceWatch?.let { watch -> source?.checkDashboardSource(watch) }
                        val stage = niuHomeLinkStatus(niuFrameSent, niuReplyReceived)
                        val detail = if (latencyMillis >= 0) "耗时 $latencyMillis ms" else "耗时未知"
                        mutableState.update {
                            it.copy(
                                niuLastReply = "最近有效回复：$detail（仅有效回包刷新；画面显示未知）",
                                connection = "小牛仪表 · $stage（$detail）",
                                niuLinkStage = stage,
                            )
                        }
                    }
                }
            },
            onNiuConnectProgress = { status, diagnostic ->
                main.post {
                    if (output === session) {
                        mutableState.update { it.copy(connection = status, output = status, niuLinkStage = "手机热点 · 等待仪表投屏服务（TCP 11119）") }
                        record(diagnostic)
                    }
                }
            },
            niuOptions = niuOptions,
            niuDashboardWifi = niu?.connectionMode == NiuConnectionMode.DASHBOARD_WIFI,
            niuAspectCompensation = niuAspect,
        )
        recovery.beginTransport()
        output = session
        if (!testPattern && model.usesNiu && model != InstrumentModel.NIU_BLE) {
            niuAutoStopOutputRetryExhausted = false
            if (!niuAutoStopOutputRunActive) {
                niuAutoStopOutputRunId++
                niuAutoStopOutputRunActive = true
            }
            scheduleNiuAutoStopSampling()
        }
        syncBackgroundLocationKeepAlive()
        activeNiuLaunchIdentity = niuLaunchIdentity
        dashboardSourceWatch = if (!testPattern && niu?.dashboardCompatibility == true)
            NiuDashboardSourceWatch() else null
        hotspotDecoderRecovery = if (!testPattern && niu != null &&
            (niu.connectionMode == NiuConnectionMode.PHONE_HOTSPOT || niu.dashboardCompatibility))
            NiuDecoderRecovery() else null
        if (niu != null && !testPattern) {
            val wheel = NiuWheelIntegration(niu.wheelZoomEnabled, niu.wheelInvert) { gesture ->
                val live = state.value
                if (output !== session || !live.outputRunning || !live.carLifeRunning ||
                    !live.pictureReady || live.testPattern || niuIndependent != null) return@NiuWheelIntegration false
                val sender: (BarGesture) -> Boolean = { chosen ->
                    val current = state.value
                    if (output !== session || niuWheelIntegration?.enabled != true ||
                        !current.outputRunning || !current.carLifeRunning || !current.pictureReady ||
                        current.testPattern || niuIndependent != null ||
                        niuIndependentStateFlow.value.running || niuIndependentStateFlow.value.pending) {
                        false
                    } else {
                        val action = mapped(chosen, rotary = true)
                        action != HandlebarAction.NONE && source?.link?.dashboardKey(action.code) == true
                    }
                }
                submitWheelRotation(gesture, sender)
            }
            niuWheelIntegration = wheel
            NiuAuthorizedIntegration.attachWheelSink(wheel)
        }
        if (!testPattern) source?.enableInstrument(true)
        mutableState.update { it.copy(
            outputRunning = true, outputStartedMs = SystemClock.elapsedRealtime(), lastReplyMs = 0, testFinished = false,
            testPattern = testPattern, outputFailure = null,
            connected = if (model.usesNiu) false else it.connected,
            connecting = if (model.usesNiu) true else it.connecting,
            niuLinkStage = if (model.usesNiu) {
                if (gateNotice.isNotBlank()) "BLE 占用核验：$gateNotice" else "等待小牛 TCP 连通"
            } else it.niuLinkStage,
            niuLastReply = if (model.usesNiu) "" else it.niuLastReply,
            niuBleGateNotice = if (model.usesNiu) gateNotice else it.niuBleGateNotice,
            output = when {
                model == InstrumentModel.NINEBOT_JPEG -> "等待九号 4.3 寸仪表回应…"
                model.usesThinkerRide -> "正在连接仪表蓝牙，请在仪表上确认配对并长按向上键（UP）"
                model.usesNiu -> "正在连接小牛仪表 TCP 11119…"
                testPattern -> "正在发送动态测试图"
                else -> "等待 CarLife 画面"
            },
        ) }
        sender.execute {
            if (profile.rc401()) Rc401Hotspot.withPower(this) { session.run() }
            else session.run()
        }
        syncNiuWheelAuxiliaryLink()
    }

    internal fun stopTest() {
        if (!state.value.testPattern) return
        val recheck = !autoOutput && independentP2pHost() != null
        stopOutput("测试已停止")
        if (recheck) p2p.recheckAfterProjection()
        if (easyConnBleLink != null || profileAp.isActive) disconnect()
        mutableState.update { it.copy(testFinished = true) }
    }

    internal fun pauseOutput() {
        niuAutoStopOutputRetryExhausted = false
        niuAutoStopOutputRunActive = false
        niuAutoStopIndependentRunActive = false
        niuAutoStopBlePhotoActive = false
        niuAutoStopBlePhotoRunActive = false
        niuAutoStopPolicy.reset()
        autoOutput = false
        cancelNiuBleLaunchGate()
        stopIndependentNiuSource()
        clearNiuRetryTimer()
        if (niuJoin.pending || niuJoin.network != null) {
            endNiuJoin("投屏已停止")
            return
        }
        endVehicleNavigation()
        val recheck = output != null && independentP2pHost() != null
        stopOutput()
        if (recheck) p2p.recheckAfterProjection()
        if (easyConnBleLink != null || profileAp.isActive) disconnect()
    }

    private fun endVehicleNavigation() {
        if (needsVehicleNavigation) vehicleBle.stopNavigation()
        needsVehicleNavigation = false
        vehicleNavigationReady = false
        pendingVehicleTarget = null
    }

    private fun stopOutput(message: String = "投屏已停止", retainNiuNetwork: Boolean = false) {
        pendingCarLifeOutput = false
        if (!retainNiuNetwork) {
            niuAutoStopOutputRetryExhausted = false
            niuAutoStopOutputRunActive = false
            niuAutoStopPolicy.reset()
        }
        dashboardTouch.release()
        resetWheelRotationGesture()
        stopNiuWheelAuxiliaryLink("投屏已停止")
        niuReconnectToken++
        cancelNiuBleLaunchGate()
        clearNiuRetryTimer()
        val niu = state.value.model.usesNiu
        if (niu) {
            if (!retainNiuNetwork) releaseNiuTempHotspotOnLifecycle()
            clearLearnedNiuTarget(keepSetupTarget = retainNiuNetwork)
            if (!retainNiuNetwork && (niuJoin.pending || niuJoin.network != null)) {
                releaseNiuJoin()
                apRoute = false
                route = null
                mutableState.update { it.copy(connected = false, connecting = false, connection = message) }
            }
        }
        val session = output ?: run {
            syncBackgroundLocationKeepAlive()
            releaseForegroundIfIdle()
            return
        }
        output = null
        syncBackgroundLocationKeepAlive()
        activeNiuLaunchIdentity = null
        hotspotDecoderRecovery = null
        dashboardSourceWatch = null
        if (state.value.model.isInstrument) {
            wantedCanvas = null
            resizeTask?.let { main.removeCallbacks(it) }
            resizeTask = null
        }
        session.stop()
        val wheel = niuWheelIntegration
        niuWheelIntegration = null
        if (wheel != null) {
            NiuAuthorizedIntegration.detachWheelSink(wheel)
            wheel.stop()
        }
        if (niu) {
            apRoute = false
            route = null
        }
        source?.enableInstrument(browserUsesJpeg)
        mutableState.update {
            it.copy(outputRunning = false, outputStartedMs = 0, lastReplyMs = 0, testPattern = false, output = message,
                connected = if (niu) false else it.connected,
                connecting = if (niu) false else it.connecting,
                niuLinkStage = if (niu) "" else it.niuLinkStage,
                niuLastReply = if (niu) "" else it.niuLastReply,
                niuBleGateNotice = if (niu) "" else it.niuBleGateNotice,
                connection = if (niu) "小牛仪表 TCP 已断开" else it.connection)
        }
        releaseForegroundIfIdle()
    }

    internal fun attachPreview(surface: Surface) {
        previewSurface = surface
        source?.let { session ->
            session.attach(surface)
            receiver.execute { session.requestFrame() }
        }
    }

    /** Latest current CarLife output JPEG for the local continuous-navigation test. */
    private var niuFramesRequested = false

    internal fun requestNiuFrames(enabled: Boolean) {
        niuFramesRequested = enabled
        source?.refreshDecoder()
    }

    internal fun currentPreviewFrame(): NiuBleFrame? = preview.bleFrame()

    internal fun setVehicleLabel(value: String) {
        val label = value.trim().take(40)
        settings.edit().putString("vehicle_label", label).apply()
        mutableState.update { it.copy(vehicleLabel = label) }
    }

    private fun savedBrowserScreens() = settings.all.entries.filter { it.key.startsWith("browser_screen_") }
        .sortedBy { it.key }.mapNotNull { it.value as? String }

    private fun scheduleCanvas(size: Pair<Int, Int>, firstFrame: Boolean = false) {
        val current = source ?: return
        if (!firstFrame && wantedCanvas == size) return
        wantedCanvas = size
        resizeTask?.let { main.removeCallbacks(it) }
        val task = Runnable {
            if (source !== current || !current.hasPicture || wantedCanvas != size) return@Runnable
            val actual = state.value.width to state.value.height
            if (size == rejectedCanvas || !needsCanvasChange(actual, size) || current.requested == size) return@Runnable
            if (current.host != LocalCarLifeHost.BAIDU_CARLIFE) {
                record("当前车联组件保留原画面，按输出区域等比显示")
                return@Runnable
            }
            lastResize = SystemClock.elapsedRealtime()
            record("跟随输出尺寸，重新协商 CarLife ${size.first}×${size.second}")
            connectCarLifeSource(current.host, false, size, actual)
        }
        resizeTask = task
        main.postDelayed(task, maxOf(1200L, lastResize + 5000L - SystemClock.elapsedRealtime()))
    }

    private fun recordBrowserScreen(id: String, width: Int, height: Int) {
        val canvas = browserCanvasSize(width, height)
        if (canvas != null && browserOwner.accepts(id, SystemClock.elapsedRealtime())) {
            scheduleCanvas(canvas)
            val preferred = "${canvas.first}×${canvas.second}"
            if (canvas != rejectedCanvas && settings.getString("browser_preferred_size", null) != preferred) {
                settings.edit().putString("browser_preferred_size", preferred).apply()
                record("浏览器尺寸 ${width}×${height}，目标画布 $preferred")
            }
        }
        val key = "browser_screen_$id"
        if (!settings.contains(key) && savedBrowserScreens().size >= 20) return
        val size = "${width}×${height}"
        if (settings.getString(key, null) == size) return
        settings.edit().putString(key, size).apply()
        mutableState.update { it.copy(browserScreens = savedBrowserScreens()) }
    }

    internal fun browserAddress(): Inet4Address? {
        val connectivity = getSystemService(ConnectivityManager::class.java)
        val networks = listOfNotNull(connectivity.activeNetwork) + connectivity.allNetworks
        // Android 的共享热点通常没有对应的上游 Network。只接受独立的本机 WLAN 接口。
        val attached = networks.mapNotNull { connectivity.getLinkProperties(it)?.interfaceName }.toSet()
        val hotspot = runCatching {
            java.net.NetworkInterface.getNetworkInterfaces().toList()
                .filter { it.isUp && !it.isLoopback && it.name !in attached }
                .flatMap { nic -> nic.inetAddresses.toList().filterIsInstance<Inet4Address>()
                    .filter { browserHotspot(nic.name, it) } }.singleOrNull()
        }.getOrNull()
        if (hotspot != null) return hotspot
        return networks.distinct().firstNotNullOfOrNull { network ->
            if (connectivity.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) != true) null
            else connectivity.getLinkProperties(network)?.linkAddresses?.map { it.address }
                ?.filterIsInstance<Inet4Address>()?.firstOrNull { !it.isLoopbackAddress && !it.isLinkLocalAddress }
        }
    }

    internal fun startBrowser() {
        main.removeCallbacks(checkBrowserNetwork)
        checkBrowserNetwork.run()
    }

    private var browserAddressInUse: Inet4Address? = null
    private val checkBrowserNetwork = object : Runnable {
        override fun run() {
            if (source == null || state.value.model != InstrumentModel.BROWSER) return
            val address = browserAddress()
            if (address != browserAddressInUse || browser == null && address != null) {
                stopBrowser()
                startBrowserAt(address)
            } else if (address == null && browser == null) {
                mutableState.update { it.copy(output = "等待手机热点或 Wi-Fi") }
            }
            main.postDelayed(this, 3000)
        }
    }

    internal fun startBrowserAt(address: Inet4Address?) {
        val current = source ?: return
        if (state.value.model != InstrumentModel.BROWSER || browser != null) return
        if (address == null) {
            record("等待手机热点或 Wi-Fi")
            mutableState.update { it.copy(output = "等待手机热点或 Wi-Fi") }
            return
        }
        try {
            val avc = BrowserAvcFeed()
            val browserBattery = BrowserBatteryCard { batteryCard.frame.value }
            lateinit var session: LanPreviewServer
            session = LanPreviewServer(address, preview::browserFrame,
                touch = { action, x, y -> main.post { if (browser === session) touch(action, x, y) } },
                viewport = { id, w, h -> main.post { if (browser === session) recordBrowserScreen(id, w, h) } },
                frameIntervalMs = 1000L / state.value.fps,
                avc = avc,
                audio = current.browserAudio,
                batteryOverlay = browserBattery::png,
                requestKeyframe = { main.post { if (browser === session) source?.let { receiver.execute { it.requestFrame() } } } },
                enableJpeg = { main.post {
                    if (browser === session && !browserUsesJpeg) {
                        browserUsesJpeg = true
                        source?.enableInstrument(true)
                        record("浏览器回退到 MJPEG")
                    }
                } },
            )
            browserAddressInUse = address
            browser = session
            browserOwner = BrowserScreenOwner()
            browserAvc = avc
            mutableState.update { it.copy(browserUrl = session.url, output = "局域网接收已开启") }
        } catch (failure: java.io.IOException) {
            record("局域网接收启动失败：${failure.message}")
            mutableState.update { it.copy(output = "局域网接收启动失败，请检查端口 9888") }
        }
    }

    private fun stopBrowser() {
        main.removeCallbacks(checkBrowserNetwork)
        browserAddressInUse = null
        val session = browser ?: return
        browser = null
        browserAvc = null
        browserUsesJpeg = false
        session.close()
        source?.enableInstrument(output != null && !state.value.testPattern)
        mutableState.update { it.copy(browserUrl = null) }
    }

    internal fun detachPreview(surface: Surface) {
        if (previewSurface !== surface) return
        previewSurface = null
        source?.attach(null)
    }

    internal fun touch(action: Int, x: Float, y: Float): Boolean {
        val session = source ?: return false
        val width = session.link.canvasWidth
        val height = session.link.canvasHeight
        if (!session.hasPicture || width <= 0 || height <= 0) return false
        return session.link.touch(action, (x * width).toInt(), (y * height).toInt())
    }

    internal fun setFullAmapPending(pending: Boolean) {
        mutableState.update { it.copy(fullAmapPending = pending && it.carLifeRunning) }
    }

    internal fun record(message: String) {
        if (message.isBlank()) return
        val safe = NiuBleDiagnosticLog.sanitize(message)
        val at = System.currentTimeMillis()
        val stamp = java.text.SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", java.util.Locale.ROOT).format(java.util.Date(at))
        val line = "$stamp $safe"
        mutableState.update { it.copy(logs = (listOf(line) + it.logs).take(200)) }
        NiuDiagnosticArchive.record(safe, at)
    }

    internal fun retainedLog(): String = java.io.ByteArrayOutputStream().use { output ->
        NiuDiagnosticArchive.writeTo(output)
        output.toString("UTF-8")
    }

    internal fun clearRecentLogs() {
        mutableState.update { it.copy(logs = emptyList()) }
    }

    private fun keepRunning() {
        if (foreground) return
        startService(Intent(this, ProjectionService::class.java))
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val stop = PendingIntent.getService(this, 0, Intent(this, ProjectionService::class.java).setAction(STOP), PendingIntent.FLAG_IMMUTABLE)
        val notification = Notification.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.ic_menu_slideshow)
            .setContentTitle("CarWithin")
            .setContentText(NiuLoc.tr("车联会话运行中"))
            .setContentIntent(open)
            .setOngoing(true)
            .addAction(Notification.Action.Builder(null, NiuLoc.tr("停止"), stop).build())
            .build()
        startForeground(1, notification)
        foreground = true
        syncBackgroundLocationKeepAlive()
    }

    private fun releaseForegroundIfIdle() {
        if (source == null && output == null && niuIndependent == null && bleIndependentSource == null && pendingIndependent == null && foreground) {
            foreground = false
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
        }
        syncBackgroundLocationKeepAlive()
    }

    private fun backgroundKeepAliveSessionActive(): Boolean =
        output != null || source != null || bleIndependentSource != null || niuIndependent != null || pendingIndependent != null ||
            browser != null || state.value.carLifeRunning || state.value.outputRunning ||
            state.value.connecting || state.value.browserUrl != null

    internal fun setBackgroundLocationKeepAlive(enabled: Boolean) {
        if (!enabled) {
            NiuBackgroundKeepAlivePrefs.setEnabled(this, false)
            backgroundKeepAlive.stop()
            mutableState.update { it.copy(backgroundLocationKeepAlive = false) }
            return
        }
        if (!NiuRideTracker.hasPermission(this)) {
            NiuBackgroundKeepAlivePrefs.setEnabled(this, false)
            backgroundKeepAlive.stop()
            mutableState.update { it.copy(backgroundLocationKeepAlive = false) }
            return
        }
        NiuBackgroundKeepAlivePrefs.setEnabled(this, true)
        mutableState.update { it.copy(backgroundLocationKeepAlive = true) }
        syncBackgroundLocationKeepAlive()
    }

    internal fun syncBackgroundLocationKeepAlive() {
        val enabled = NiuBackgroundKeepAlivePrefs.enabled(this)
        val hasPermission = NiuRideTracker.hasPermission(this)
        // Initial permission may still be pending. Only a lost active grant is a revocation.
        if (backgroundKeepAlive.running && !hasPermission) {
            setBackgroundLocationKeepAlive(false)
            return
        }
        val allowed = niuBackgroundKeepAliveAllowed(
            enabled = enabled,
            hasPermission = hasPermission,
            sessionActive = backgroundKeepAliveSessionActive(),
        )
        if (allowed) backgroundKeepAlive.start() else backgroundKeepAlive.stop()
        if (mutableState.value.backgroundLocationKeepAlive != enabled) {
            mutableState.update { it.copy(backgroundLocationKeepAlive = enabled) }
        }
    }

    override fun onDestroy() {
        niuAutoStopScheduled = false
        main.removeCallbacks(niuAutoStopPoll)
        niuAutoStopPolicy.reset()
        niuAutoStopOutputRetryExhausted = false
        niuAutoStopOutputRunActive = false
        niuAutoStopIndependentRunActive = false
        niuAutoStopBlePhotoActive = false
        niuAutoStopBlePhotoRunActive = false
        widgetObserver?.cancel()
        CarLifeWidget.session(this, false, false)
        cancelNiuBleLaunchGate()
        pendingIndependentTimeout?.let { main.removeCallbacks(it) }
        pendingIndependentTimeout = null
        pendingIndependent = null
        niuIndependent?.stop()
        niuIndependent = null
        if (bleIndependentSource != null) {
            bleIndependentSource = null
            NiuNavigationStore.onIndependentProjectionStopped()
        }
        NiuNavigationStore.cancelPending()
        NiuNavigationStore.forgetSessionKey()
        NiuWifiProjectionService.stop(this)
        backgroundKeepAlive.stop()
        NiuRideLocationService.stopRequest = null
        NiuRideLocationService.stop(this)
        NiuRideTracker.stop()
        clearNiuRetryTimer()
        niuWifiOwner.stop()
        stopNiuWheelAuxiliaryLink("服务已停止")
        releaseNiuSetupBleLink()
        endWidgetSession()
        main.removeCallbacks(retryAntBattery)
        main.removeCallbacks(stopBatteryDiscoveryTask)
        thinkerRideScanner.stop()
        easyConnBleScanner.stop()
        easyConnBleLink?.close()
        easyConnBleLink = null
        batteryHistory.stop()
        stopBrowser()
        xiaoha.stop()
        bms.stopScan()
        bms.disconnect()
        NiuDashData.clearBattery()
        output?.stop()
        output = null
        niuWheelIntegration?.let {
            NiuAuthorizedIntegration.detachWheelSink(it)
            it.stop()
        }
        niuWheelIntegration = null
        val session = source
        source = null
        session?.close()
        vehicleBle.close()
        profileAp.close()
        p2p.close()
        receiver.shutdownNow()
        sender.shutdown()
        clearLearnedNiuTarget()
        releaseNiuTempHotspotOnLifecycle()
        releaseNiuJoin()
        cancelNiuCurrentWifiAutoMatch()
        niuAutoMatchExecutor.shutdownNow()
        niuQuery.shutdownNow()
        main.removeCallbacksAndMessages(null)
        resetWheelRotationGesture()
        super.onDestroy()
    }

    private fun carWithPhysicalOutput(): android.media.AudioDeviceInfo? {
        val audio = getSystemService(android.media.AudioManager::class.java)
        val outputs = audio.getDevices(android.media.AudioManager.GET_DEVICES_OUTPUTS)
        val externalTypes = setOf(
            android.media.AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            android.media.AudioDeviceInfo.TYPE_BLE_HEADSET,
            android.media.AudioDeviceInfo.TYPE_BLE_SPEAKER,
            android.media.AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
            android.media.AudioDeviceInfo.TYPE_WIRED_HEADSET,
            android.media.AudioDeviceInfo.TYPE_USB_HEADSET,
        )
        val external = outputs.filter { it.type in externalTypes }
        // With multiple devices respect the system's route instead of guessing from enumeration order.
        return if (external.isEmpty()) outputs.firstOrNull {
            it.type == android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
        } else external.singleOrNull()
    }

    private inner class CarLifeSession(fps: Int, requestedWidth: Int, requestedHeight: Int, val browserAudio: BrowserAudioFeed?,
                                       val host: LocalCarLifeHost?,
                                       private val retryStarterRestart: Boolean,
                                       private val fallback: Pair<Int, Int>?) : CarLifeLink.Callback, H264Decoder.Listener {
        val requested = requestedWidth to requestedHeight

        fun restoreCanvas() {
            if (fallback == null || source !== this || hasPicture) return
            record("目标尺寸未出画，回退至 ${fallback.first}×${fallback.second}")
            if (state.value.model == InstrumentModel.BROWSER)
                settings.edit().putString("browser_preferred_size", "${fallback.first}×${fallback.second}").apply()
            canvasKey(host)?.let { settings.edit().remove(it).apply() }
            rejectedCanvas = requested
            connectCarLifeSource(host, false, fallback)
        }
        // CarWith routes USAGE_MEDIA to a privileged loopback mix even when capture is disabled.
        // Its navigation usage stays in the media volume group without feeding the replay back in.
        private val xiaomi = host == LocalCarLifeHost.XIAOMI
        private val physicalOutput: (() -> android.media.AudioDeviceInfo?)? =
            if (host == LocalCarLifeHost.VIVO_JOVI || host == LocalCarLifeHost.OPPO) ::carWithPhysicalOutput else null
        private val excludeFromCapture = xiaomi || physicalOutput != null
        private val mediaAudio = CarLifeAudio(
            browserAudio,
            navigation = false,
            excludeFromCapture = excludeFromCapture,
            physicalOutput = physicalOutput,
            phoneUsage = if (xiaomi) android.media.AudioAttributes.USAGE_ASSISTANCE_NAVIGATION_GUIDANCE
                else android.media.AudioAttributes.USAGE_MEDIA,
        )
        private val navigationAudio = CarLifeAudio(
            null, navigation = true, excludeFromCapture = excludeFromCapture, physicalOutput = physicalOutput,
        )

        private val devices = object : android.media.AudioDeviceCallback() {
            private fun refresh() {
                if (source !== this@CarLifeSession || closed) return
                mediaAudio.refreshRoute()
                navigationAudio.refreshRoute()
            }
            override fun onAudioDevicesAdded(added: Array<out android.media.AudioDeviceInfo>) = refresh()
            override fun onAudioDevicesRemoved(removed: Array<out android.media.AudioDeviceInfo>) = refresh()
        }
        private val routing = if (physicalOutput == null) null else runCatching {
            getSystemService(android.media.AudioManager::class.java).also { it.registerAudioDeviceCallback(devices, main) }
        }.getOrNull()

        override fun onAudioFormat(navigation: Boolean, rate: Int, channels: Int, format: Int) {
            (if (navigation) navigationAudio else mediaAudio).configure(rate, channels, format)
        }

        override fun onAudioFrame(navigation: Boolean, data: ByteArray, aac: Boolean) {
            (if (navigation) navigationAudio else mediaAudio).accept(data, aac)
        }

        override fun onAudioStopped(navigation: Boolean, pause: Boolean) {
            val audio = if (navigation) navigationAudio else mediaAudio
            when {
                pause -> audio.pause()
                navigation -> audio.endPrompt()
                else -> audio.reset()
            }
        }
        val link = CarLifeLink(this, requestedWidth, requestedHeight, fps).apply {
            // Xiaomi CarWith announces 4.1 and keeps the media channels closed until the version
            // handshake; OPPO Car+ keeps the verified 4.0 / open-everything-first behaviour.
            if (preferFixedCarLifeCanvas(host, this@ProjectionService.state.value.model, requested)) preferExactCanvas()
            host?.let { configureHost(it.protocolMinor, it.defersChannels, it.officialDeviceInfo) }
        }
        private val surfaceDecoder = SurfaceAvcDecoder(main)
        private var instrumentDecoder: H264Decoder? = null
        private var instrumentWaitingForKey = false
        private var sps: ByteArray? = null
        private var pps: ByteArray? = null
        @Volatile private var initialized = false
        private var received = 0L
        @Volatile private var videoAt = 0L
        private var lastReceived = 0L
        private var lastRendered = 0L
        private var lastRequested = 0L
        private var width = requestedWidth
        private var height = requestedHeight
        private var lastPts = 0L
        private var lastReport = 0L
        private var closed = false
        @Volatile var hasPicture = false
            private set

        override fun onState(message: String) = dispatch {
            mutableState.update { it.copy(source = message) }
            record(message)
        }

        @Synchronized
        override fun onVideoInit(width: Int, height: Int, fps: Int) {
            if (width !in 16..3840 || height !in 16..2160) {
                dispatch { finishSource(this, "收到不支持的 CarLife 画布 " + width + "×" + height) }
                return
            }
            initialized = true
            this.width = width
            this.height = height
            dispatch { mutableState.update { it.copy(width = width, height = height) } }
            onState("CarLife 已协商 " + width + "×" + height + " · " + fps + " FPS，等待画面")
        }

        @Synchronized
        override fun onVideoFrame(data: ByteArray, timestampSec: Long) {
            if (closed) return
            try {
                val bytes = Avc.annexB(data)
                videoAt = SystemClock.elapsedRealtime()
                lastPts = maxOf(lastPts + 1, SystemClock.elapsedRealtimeNanos() / 1000)
                received++
                val key = Avc.hasNal(bytes, 5)
                sps = Avc.parameterSet(bytes, 7) ?: sps
                pps = Avc.parameterSet(bytes, 8) ?: pps
                if (key && sps != null && pps != null && !hasPicture) {
                    hasPicture = true
                    dispatch {
                        mutableState.update { it.copy(pictureReady = true) }
                        if (pendingCarLifeOutput && source === this@CarLifeSession) {
                            pendingCarLifeOutput = false
                            startOutput(false)
                        }
                        canvasKey(host)?.let { key ->
                            val size = width.toString() + "x" + height
                            if (cachedInstrumentSize(size) != null && (size != "848x480" || rejectedCanvas == null)) {
                                settings.edit().putString(key,size).apply()
                            }
                        }
                        record("CarLife 已接收首个完整关键帧")
                    val current = state.value
                    if (autoOutput && !promptedForInstrument && !current.connected && !current.connecting &&
                        (!needsVehicleNavigation || vehicleNavigationReady)) {
                        promptedForInstrument = true
                        val tip = if (current.model.p2pOnly) "回到 CarWithin 连接 P2P 仪表" else "回到 CarWithin 完成仪表连接"
                        NiuToast.makeText(this@ProjectionService, "手机已有画面，$tip", android.widget.Toast.LENGTH_LONG).show()
                    }
                        if (requested != (width to height)) record("宿主调整画布，实际使用 ${width}×${height}")
                        if (current.model == InstrumentModel.NIU_BLE) {
                            val options = niuBlePhotoOptions()
                            val w = options[NiuPhotoField.WIDTH]
                            val h = options[NiuPhotoField.HEIGHT]
                            val ratio = when {
                                options.compensation.enabled -> String.format(java.util.Locale.ROOT,
                                    "自动补偿（相对拉伸水平 %.1f%%），微调 %d%% / %d%%",
                                    100.0 * width * h / (height * w), options.compensation.horizontalPercent,
                                    options.compensation.verticalPercent)
                                width * h == height * w -> "比例一致"
                                options.stretchVideo -> "宿主比例不同，拉伸铺满"
                                else -> "宿主比例不同，等比显示并模糊填边"
                            }
                            record("蓝牙图片：源 $width×$height → 仪表 $w×$h，$ratio")
                        }
                        wantedCanvas?.let { scheduleCanvas(it, firstFrame = true) }
                    }
                }
                browserAvc?.offer(bytes, key, sps, pps, width, height, lastPts)
                surfaceDecoder.feed(bytes, key, sps, pps, lastPts, width, height)
                feedInstrument(bytes, key)
                report()
            } catch (error: Exception) {
                dispatch { finishSource(this, "CarLife 视频格式异常 · " + error.message) }
            }
        }

        private val startedAt = SystemClock.elapsedRealtime()

        fun checkDashboardSource(watch: NiuDashboardSourceWatch) {
            val frame = videoAt
            if (!hasPicture || !watch.probeOnReply(SystemClock.elapsedRealtime(), frame)) return
            receiver.execute {
                if (videoAt != frame) return@execute
                val sent = link.requestKeyframe()
                dispatch {
                    if (dashboardSourceWatch !== watch || videoAt != frame || output == null) return@dispatch
                    record("兼容 Wi-Fi · 仪表仍有回包，复查 CarLife 视频，关键帧请求已发出 $sent")
                    if (watch.probeResult(SystemClock.elapsedRealtime(), frame, sent)) restoreDashboardSource()
                }
            }
        }

        private fun restoreDashboardSource() {
            record("兼容 Wi-Fi · 重建本机 CarLife，保留蓝牙和仪表连接")
            connectCarLifeSource(host, false, target = requested)
        }

        override fun onClosed(reason: String) = dispatch {
            if (hasPicture && output != null && reason.startsWith("视频通道断开") &&
                dashboardSourceWatch?.restart(SystemClock.elapsedRealtime()) == true) {
                restoreDashboardSource()
                return@dispatch
            }
            val starterRestarted = retryStarterRestart && SystemClock.elapsedRealtime() - startedAt < 15000 &&
                reason.startsWith("视频通道断开")
            if (fallback != null && !hasPicture && initialized) {
                restoreCanvas()
            } else if (starterRestarted) {
                record("三星 CarLife 启动后重置连接，正在重连一次")
                stopBrowser()
                close()
                connectCarLifeSource(host, retryStarterRestart = false)
            } else finishSource(this, reason)
        }
        override fun onDecoderReady(width: Int, height: Int) = Unit
        private fun decoderLinkName() =
            if (niuSettings(state.value.model).dashboardCompatibility) "兼容 Wi-Fi" else "小牛手机热点"

        override fun onDecoderInputTimeout(message: String) {
            val recovery = hotspotDecoderRecovery ?: return recoverInstrumentDecoder()
            val failed = instrumentDecoder ?: return
            dispatch {
                if (hotspotDecoderRecovery !== recovery || output == null) return@dispatch
                val replacement = synchronized(this) {
                    if (closed || !instrumentRequested || instrumentDecoder !== failed) return@dispatch
                    if (recovery.tryRestart(SystemClock.elapsedRealtime())) {
                        // The timed-out codec was released by feed(). Prime the new one
                        // from the cached SPS/PPS and the next complete IDR.
                        instrumentDecoder = null
                        refreshDecoder()
                        instrumentDecoder
                    } else null
                }
                if (replacement == null) {
                    record("${decoderLinkName()}：解码器短时间内连续超时，停止仪表输出")
                    stopOutput("仪表转码失败 · $message")
                    return@dispatch
                }
                record("${decoderLinkName()}：$message，保留连接，重建解码器并请求关键帧")
                checkDecoderRecovery(recovery, replacement, retry = true)
            }
        }

        private fun checkDecoderRecovery(recovery: NiuDecoderRecovery, decoder: H264Decoder, retry: Boolean) {
            main.postDelayed({
                if (source !== this || hotspotDecoderRecovery !== recovery || output == null) return@postDelayed
                val waiting = synchronized(this) {
                    if (closed || !instrumentRequested || instrumentDecoder !== decoder) return@postDelayed
                    instrumentWaitingForKey
                }
                if (!waiting) {
                    record("${decoderLinkName()}：新解码器已收到关键帧")
                } else if (retry) {
                    receiver.execute { requestFrame() }
                    checkDecoderRecovery(recovery, decoder, retry = false)
                } else {
                    record("${decoderLinkName()}：重建解码器后未收到完整关键帧，停止仪表输出")
                    stopOutput("仪表转码失败 · 等待关键帧超时")
                }
            }, 3000L)
        }

        private var lastInputTimeout = -10_000L
        @Volatile private var awaitingRecovery: H264Decoder? = null

        private fun recoverInstrumentDecoder() {
            val failed = instrumentDecoder ?: return
            dispatch {
                if (failed !== instrumentDecoder) return@dispatch
                val now = SystemClock.elapsedRealtime()
                if (output == null || now - lastInputTimeout < 10_000) {
                    onDecoderError("解码器输入缓冲区超时")
                    return@dispatch
                }
                lastInputTimeout = now
                record("仪表解码输入超时，保留连接并重建解码器")
                synchronized(this) {
                    enableInstrument(false)
                    enableInstrument(true)
                    awaitingRecovery = instrumentDecoder
                }
                val retry = instrumentDecoder ?: return@dispatch
                main.postDelayed({
                    if (source === this && retry === instrumentDecoder && awaitingRecovery === retry) {
                        receiver.execute { requestFrame() }
                    }
                }, 800)
                main.postDelayed({
                    if (source === this && retry === instrumentDecoder && awaitingRecovery === retry) {
                        onDecoderError("仪表解码重建后仍未出画")
                    }
                }, 3500)
            }
        }

        override fun onDecoderError(message: String) {
            val failed = instrumentDecoder
            dispatch {
                if (failed !== instrumentDecoder) return@dispatch
                if (instrumentRequested) stopOutput("仪表转码失败 · " + message)
                else preview.clear()
                record(message)
            }
        }

        override fun onBitmap(bitmap: Bitmap) {
            preview.update(bitmap)
            if (awaitingRecovery != null) {
                awaitingRecovery = null
                dispatch { record("仪表解码重建后已出画") }
            }
        }
        override fun onFrameRendered(totalFrames: Long, luminance: Int) = Unit

        @Synchronized
        fun attach(surface: Surface?) {
            if (!closed) surfaceDecoder.attach(surface)
        }

        fun requestFrame() {
            if (!link.isClosed) link.requestKeyframe()
        }

        private var instrumentRequested = false

        @Synchronized
        fun enableInstrument(enabled: Boolean) {
            instrumentRequested = enabled
            refreshDecoder()
        }

        @Synchronized
        fun refreshDecoder() {
            val enabled = !closed && (instrumentRequested || niuFramesRequested)
            if ((instrumentDecoder != null) == enabled) return
            instrumentDecoder?.release()
            instrumentDecoder = if (enabled) {
                val profile = state.value.imported?.profile ?: state.value.model.profile
                if (profile != null) H264Decoder(this, profile.width(), profile.height(), profile.fps() + 2)
                else H264Decoder(this, 960, 960, 30)
            } else null
            awaitingRecovery = null
            instrumentWaitingForKey = enabled
            preview.clear()
            if (enabled) receiver.execute { requestFrame() }
        }

        private fun feedInstrument(bytes: ByteArray, key: Boolean) {
            val decoder = instrumentDecoder ?: return
            var frame = bytes
            if (instrumentWaitingForKey) {
                if (!key) return
                val serial = sps ?: return
                val picture = pps ?: return
                frame = Avc.join(Avc.join(serial, picture), bytes)
                instrumentWaitingForKey = false
            }
            decoder.feed(frame, 0, frame.size, lastPts, width, height)
        }

        private fun report() {
            val now = SystemClock.elapsedRealtime()
            if (lastReport == 0L) {
                lastReport = now
                return
            }
            val duration = now - lastReport
            if (duration < 1000) return
            val rendered = surfaceDecoder.framesRendered
            val actualWidth = surfaceDecoder.width.takeIf { it > 0 } ?: width
            val actualHeight = surfaceDecoder.height.takeIf { it > 0 } ?: height
            val description = String.format(
                java.util.Locale.ROOT,
                "CarLife %d×%d · 接收 %.1f / 预览 %.1f FPS",
                actualWidth, actualHeight,
                (received - lastReceived) * 1000.0 / duration,
                (rendered - lastRendered) * 1000.0 / duration,
            )
            lastReport = now
            lastReceived = received
            lastRendered = rendered
            android.util.Log.i("CarWithinPreview", description + " · 解码输入丢帧 " + surfaceDecoder.dropped)
            dispatch { mutableState.update { it.copy(source = description, width = actualWidth, height = actualHeight) } }
            if (surfaceDecoder.needsKeyFrame && now - lastRequested >= 3000) {
                lastRequested = now
                receiver.execute { requestFrame() }
            }
        }

        private fun dispatch(block: () -> Unit) {
            main.post { if (source === this) block() }
        }

        @Synchronized
        fun close() {
            closed = true
            runCatching { routing?.unregisterAudioDeviceCallback(devices) }
            link.stop()
            mediaAudio.close()
            navigationAudio.close()
            surfaceDecoder.closeCodec()
            instrumentDecoder?.release()
            instrumentDecoder = null
            preview.clear()
        }
    }

    companion object {
        private const val CHANNEL = "projection"
        private const val STOP = "com.example.carwithin.STOP_PROJECTION"
    }
}

internal fun browserHotspot(name: String, ip: Inet4Address): Boolean =
    name.matches(Regex("(?:ap|swlan|softap|wlan|wifi)[0-9]+")) && ip.isSiteLocalAddress
