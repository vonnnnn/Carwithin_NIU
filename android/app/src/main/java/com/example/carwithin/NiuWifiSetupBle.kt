package com.example.carwithin

import android.bluetooth.BluetoothManager
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock

/**
 * Readiness for the one-shot BLE path used by the Wi-Fi setup dialog. It only ever targets
 * the already saved preset that matches the stored vehicle credential; no scan or nearby
 * device is started here.
 */
internal sealed interface NiuSetupBleReadiness {
    val message: String

    data object NeedLogin : NiuSetupBleReadiness {
        override val message = "未登录车辆凭据：请先导入小牛车辆凭据并选择车辆，未发送网络信息。"
    }
    data object NeedDevice : NiuSetupBleReadiness {
        override val message = "未选择蓝牙设备：请先在「小牛蓝牙连接」中保存并选择自己的蓝牙预设，未发送网络信息。"
    }
    data object Mismatch : NiuSetupBleReadiness {
        override val message = "已选蓝牙预设与当前登录车辆不一致：请重新选择自己的蓝牙设备，未发送网络信息。"
    }
    data object NeedPermission : NiuSetupBleReadiness {
        override val message = "缺少蓝牙连接权限：请授权后重试，未发送网络信息。"
    }
    data object BluetoothOff : NiuSetupBleReadiness {
        override val message = "系统蓝牙未开启：请先开启蓝牙后重试，未发送网络信息。"
    }
    data object Busy : NiuSetupBleReadiness {
        override val message = "已有其他蓝牙连接或授权会话正在进行，未覆盖；请先等待完成或断开后重试。"
    }
    data class Ready(
        val address: String,
        val digest: String,
        /** True only when no preset is selected and this exact bound account vehicle is used once. */
        val boundVehicle: Boolean = false,
    ) : NiuSetupBleReadiness {
        override val message: String
            get() = if (boundVehicle) {
                "未选择蓝牙预设：将仅在本次确认后使用当前账户车辆精确匹配的蓝牙设备自动连接并授权，不更改图片投屏默认预设，仅在授权成功后发送本次配网信息。"
            } else {
                "将使用已选的蓝牙设备自动连接、开启通知并完成车辆授权，仅在授权成功后发送本次配网信息。"
            }
    }
}

/** Android addresses are upper-case colon separated; credentials accept either form. */
internal fun niuSetupBleAddress(credentials: NiuKqiCredentials?): String? {
    if (credentials == null || !credentials.validForStorage()) return null
    val mac = niuNormalizedMacCompact(credentials.bleMac) ?: return null
    return mac.chunked(2).joinToString(":") { it.uppercase() }
}

/** Exact current-vehicle digest from the account's canonical MAC; never from names or suffixes. */
internal fun niuCurrentVehicleDigest(credentials: NiuKqiCredentials?): String? =
    niuSetupBleAddress(credentials)?.let(::niuBleDeviceDigest)

internal fun niuSetupBleTargetAddress(context: Context): String? =
    niuSetupBleAddress(NiuKqiCredentialVault.current())

internal fun niuPresetIsCurrentVehicle(preset: NiuBlePreset, credentials: NiuKqiCredentials?): Boolean =
    niuCurrentVehicleDigest(credentials)?.let { it == preset.digest } == true

/** Scan retention/order preference only; explicit selection and auto-connect targets stay unchanged. */
internal fun niuPresetScanPreference(
    selectingPreset: Boolean,
    currentVehicleDigest: String?,
    fallbackDigest: String?,
): String? = if (selectingPreset) currentVehicleDigest ?: fallbackDigest else fallbackDigest

/** Current vehicle exact hit first; equal names or matching tails never reorder other entries. */
internal fun niuOrderPresetsForCurrentVehicle(
    presets: List<NiuBlePreset>,
    credentials: NiuKqiCredentials?,
): List<NiuBlePreset> {
    val current = niuCurrentVehicleDigest(credentials)
    return presets.sortedWith(
        compareBy<NiuBlePreset> { if (current != null && it.digest == current) 0 else 1 }
            .thenBy { it.name }
            .thenBy { it.digest },
    )
}

internal fun niuFindCurrentVehicleDevice(
    devices: List<NiuBleDevice>,
    credentials: NiuKqiCredentials?,
): NiuBleDevice? {
    val current = niuCurrentVehicleDigest(credentials) ?: return null
    return devices.firstOrNull { niuBleDeviceDigest(it.address) == current }
}

internal fun niuVehicleDashboardBleLabel(features: Map<String, Boolean>): String =
    when (features["dashboard_ble"]) {
        true -> "仪表蓝牙：车辆声明支持"
        false -> "仪表蓝牙：车辆声明不支持"
        null -> "仪表蓝牙：未声明（未知）"
    }

internal data class NiuSetupCapabilityEvidence(
    val authorized: Boolean = false,
    val currentDevice: Boolean = false,
    val currentAccount: Boolean = false,
    val sameMode: Boolean = false,
    val protocolSupported: Boolean = false,
    val modeSupported: Boolean = false,
)

/** Only fully verified live evidence may claim support; declarations alone never do. */
internal fun niuSetupCapabilityLabel(
    mode: NiuConnectionMode?,
    features: Map<String, Boolean>,
    evidence: NiuSetupCapabilityEvidence,
): String {
    if (mode == null) return "配网待验证"
    // sup_conf_network is only a configured-network reference; phone hotspot never depends on it.
    val configuredReference = mode != NiuConnectionMode.CONFIGURED_NETWORK ||
        features["sup_conf_network"] == true
    val verified = evidence.authorized && evidence.currentDevice && evidence.currentAccount &&
        evidence.sameMode && evidence.protocolSupported && evidence.modeSupported &&
        configuredReference && mode != NiuConnectionMode.WIFI_DIRECT_P2P
    return if (verified) "支持配网" else "配网待验证"
}

internal fun NiuAuthorizedNetworkSetup.matchesSetupProtocol(
    credentials: NiuKqiCredentials, mode: NiuConnectionMode,
): Boolean = if (mode == NiuConnectionMode.PHONE_HOTSPOT && setupProtocolVersion !in setOf(20, 21)) {
    false
} else if (hotspotV21Upgrade) {
    mode == upgradeMode && credentials.protocolVersion == 20 && setupProtocolVersion == 21
} else setupProtocolVersion == credentials.protocolVersion

/** Preset page label from the actual authorized network setup only; never starts a connection. */
internal fun niuPresetSetupCapabilityLabel(
    credentials: NiuKqiCredentials?,
    currentVaultCredentials: NiuKqiCredentials?,
    mode: NiuConnectionMode?,
    sessionAuthorized: Boolean,
    setup: NiuAuthorizedNetworkSetup?,
): String {
    if (credentials == null || currentVaultCredentials !== credentials || mode == null ||
        !sessionAuthorized || setup == null || setup.setupVehicleName.isBlank()) return "配网待验证"
    val currentDigest = niuCurrentVehicleDigest(credentials) ?: return "配网待验证"
    val setupDigest = setup.setupDeviceDigest ?: return "配网待验证"
    if (setupDigest != currentDigest) return "配网待验证"
    val protocol = setup.setupProtocolVersion ?: return "配网待验证"
    val protocolSupported = setup.matchesSetupProtocol(credentials, mode) &&
        protocol in setOf(20, 21) &&
        credentials.projectionFeatures["wifi_navigation"] == true &&
        credentials.projectionFeatures["sup_conf_network"] != null
    val modeSupported = runCatching { setup.supportsSetup(mode) }.getOrDefault(false)
    return niuSetupCapabilityLabel(mode, credentials.projectionFeatures, NiuSetupCapabilityEvidence(
        authorized = sessionAuthorized,
        currentDevice = true,
        currentAccount = true,
        sameMode = true,
        protocolSupported = protocolSupported,
        modeSupported = modeSupported,
    ))
}

private fun niuFeatureDeclaration(features: Map<String, Boolean>, key: String): String =
    when (features[key]) {
        true -> NiuLoc.pick("支持", "Supported")
        false -> "不支持"
        null -> "未知"
    }

internal data class NiuCurrentDeviceCapabilityDiagnostics(
    val authorization: String,
    val protocol: String,
    val setup: String,
    val image: String,
) {
    val lines: List<String> get() = listOf(authorization, protocol, setup, image)
}

/**
 * Honest current-device diagnostics only. Account declarations never become session proof;
 * a live session result is shown only when its exact device digest matches the current
 * account vehicle, so another preset/candidate can never inherit the active session.
 */
internal fun niuCurrentDeviceCapabilityDiagnostics(
    currentVehicle: NiuKqiCredentials?,
    vaultVehicle: NiuKqiCredentials?,
    currentDeviceDigest: String?,
    connectedDeviceDigest: String?,
    authorizedDeviceDigest: String?,
    sessionAuthorized: Boolean,
    observedProtocolVersion: Int?,
    imageState: NiuLiveCapabilityState?,
    imageUnavailableReason: String?,
    setupVerifiedLabel: String,
): NiuCurrentDeviceCapabilityDiagnostics {
    val currentDigest = niuCurrentVehicleDigest(currentVehicle)
    val accountMatches = currentVehicle != null && vaultVehicle === currentVehicle && currentDigest != null
    val sameDevice = accountMatches && currentDeviceDigest != null && currentDeviceDigest == currentDigest
    val sameConnected = sameDevice && connectedDeviceDigest != null &&
        connectedDeviceDigest == currentDigest
    val sameAuthorized = sameConnected && sessionAuthorized &&
        authorizedDeviceDigest != null && authorizedDeviceDigest == currentDigest
    val features = currentVehicle?.projectionFeatures.orEmpty()
    val authorization = if (sameAuthorized) {
        "授权：会话已验证（当前设备）"
    } else {
        "授权：未知（尚未验证当前设备会话）"
    }
    val protocol = when {
        sameAuthorized && observedProtocolVersion in setOf(10, 20, 21) ->
            "协议：会话已验证 v$observedProtocolVersion"
        sameConnected && observedProtocolVersion in setOf(10, 20, 21) ->
            "协议：当前设备服务已推断 v$observedProtocolVersion（未验证授权）"
        else -> "协议：未知"
    }
    val setup = if (accountMatches && sameAuthorized && setupVerifiedLabel == "支持配网") {
        "配网：会话已验证（支持配网）"
    } else {
        "配网：会话待验证 · 账户声明 Wi-Fi 导航=${niuFeatureDeclaration(features, "wifi_navigation")}" +
            " · 车辆网络配置=${niuFeatureDeclaration(features, "sup_conf_network")}"
    }
    val image = when {
        !accountMatches -> "图片：未知（未载入当前账户车辆）"
        sameAuthorized -> when (imageState) {
            NiuLiveCapabilityState.BOUND -> "图片：会话已验证（图片通道已绑定）"
            NiuLiveCapabilityState.FAILED, NiuLiveCapabilityState.MISSING,
            NiuLiveCapabilityState.BLOCKED -> "图片：会话验证未绑定（${imageState.text}" +
                (imageUnavailableReason?.takeIf { it.isNotBlank() }?.let { "：$it" } ?: "") + "）"
            else -> "图片：会话已验证，图片能力状态未知"
        }
        else -> "图片：会话未验证 · 账户声明 蓝牙图片导航=" +
            niuFeatureDeclaration(features, "bluetooth_pic_navigation")
    }
    return NiuCurrentDeviceCapabilityDiagnostics(authorization, protocol, setup, image)
}

internal fun niuSetupBleReadiness(
    credentials: NiuKqiCredentials?,
    selectedDigest: String?,
    permissionGranted: Boolean,
    bluetoothEnabled: Boolean,
    otherSessionActive: Boolean,
): NiuSetupBleReadiness {
    val address = niuSetupBleAddress(credentials) ?: return NiuSetupBleReadiness.NeedLogin
    val targetDigest = niuBleDeviceDigest(address)
    // A conflicting saved selection is never overridden; no selection may use the exact bound
    // target once for this confirmed setup without changing the saved picture-projection preset.
    if (selectedDigest != null && selectedDigest != targetDigest) return NiuSetupBleReadiness.Mismatch
    if (otherSessionActive) return NiuSetupBleReadiness.Busy
    if (!permissionGranted) return NiuSetupBleReadiness.NeedPermission
    if (!bluetoothEnabled) return NiuSetupBleReadiness.BluetoothOff
    return NiuSetupBleReadiness.Ready(address, targetDigest, boundVehicle = selectedDigest == null)
}

internal data class NiuSetupSendIdentity(
    val deviceDigest: String,
    val credentials: NiuKqiCredentials,
    val selectedDigest: String?,
)

internal fun niuSetupSendIdentity(
    credentials: NiuKqiCredentials?,
    selectedDigest: String?,
): NiuSetupSendIdentity? {
    val address = niuSetupBleAddress(credentials) ?: return null
    val digest = niuBleDeviceDigest(address)
    if (selectedDigest != null && selectedDigest != digest) return null
    return NiuSetupSendIdentity(digest, credentials!!, selectedDigest)
}

/** Final pre-write request guard: foreground page, live setup session, and original temp hotspot. */
internal fun niuSetupRequestStillValid(
    pageActive: Boolean,
    lifecycleResumed: Boolean,
    usingTempHotspot: Boolean,
    tempHotspotCurrent: Boolean,
    sessionLive: Boolean,
): Boolean = pageActive && lifecycleResumed &&
    (!usingTempHotspot || tempHotspotCurrent) && sessionLive

/** Password/profile may be written only while account, device, selection and capabilities are unchanged. */
internal fun niuSetupSendStillValid(
    expected: NiuSetupSendIdentity?,
    currentCredentials: NiuKqiCredentials?,
    currentSelectedDigest: String?,
    sessionAuthorized: Boolean,
    sessionDeviceDigest: String?,
    sameVehicle: Boolean,
    protocolSupported: Boolean,
    modeSupported: Boolean,
): Boolean = expected != null &&
    currentCredentials === expected.credentials &&
    currentSelectedDigest == expected.selectedDigest &&
    sessionAuthorized &&
    sessionDeviceDigest == expected.deviceDigest &&
    sameVehicle &&
    protocolSupported &&
    modeSupported

internal data class NiuSetupDraft(
    val name: String,
    val password: String,
    val presetOrigin: String?,
    val startAfterSetup: Boolean,
    val joinPreset: Boolean,
    val targetAddress: String? = null,
    val targetDigest: String? = null,
) {
    override fun toString() =
        "NiuSetupDraft(name=$name, origin=$presetOrigin, start=$startAfterSetup, join=$joinPreset)"
}

internal fun niuSetupAutoLinkModeSupported(mode: NiuConnectionMode): Boolean =
    mode == NiuConnectionMode.PHONE_HOTSPOT || mode == NiuConnectionMode.CONFIGURED_NETWORK ||
        mode == NiuConnectionMode.DASHBOARD_WIFI

internal fun niuSetupNeedsExternalProfile(mode: NiuConnectionMode): Boolean =
    mode == NiuConnectionMode.PHONE_HOTSPOT || mode == NiuConnectionMode.CONFIGURED_NETWORK

/** The exact user-confirmed input, foreground page, target and permissions must still match. */
internal fun niuSetupDraftStillConfirmed(
    pending: NiuSetupDraft?,
    name: String,
    password: String,
    presetOrigin: String?,
    startAfterSetup: Boolean,
    joinPreset: Boolean,
    pageActive: Boolean,
    lifecycleResumed: Boolean,
    readiness: NiuSetupBleReadiness,
    expectedAddress: String,
    expectedDigest: String,
): Boolean = pending != null && pageActive && lifecycleResumed &&
    pending == NiuSetupDraft(name, password, presetOrigin, startAfterSetup, joinPreset,
        expectedAddress, expectedDigest) &&
    readiness is NiuSetupBleReadiness.Ready &&
    readiness.address == expectedAddress && readiness.digest == expectedDigest

/** One fresh GATT connection only before the phone profile has been submitted. */
internal fun niuPhoneSetupRetryAllowed(
    mode: NiuConnectionMode, phase: NiuSetupBlePhase, status: NiuLiveAuthorizationStatus,
    retried: Boolean, sent: Boolean, dashboardAp: Boolean = false,
): Boolean = (mode == NiuConnectionMode.PHONE_HOTSPOT ||
    (dashboardAp && mode == NiuConnectionMode.DASHBOARD_WIFI)) && phase == NiuSetupBlePhase.AUTHORIZING &&
    status == NiuLiveAuthorizationStatus.RETRY_EXHAUSTED && !retried && !sent

internal fun niuSetupBleBluetoothEnabled(context: Context): Boolean = runCatching {
    (context.applicationContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)
        ?.adapter?.isEnabled == true
}.getOrDefault(false)

internal fun niuSetupBleReadiness(context: Context): NiuSetupBleReadiness {
    val app = context.applicationContext
    val selected = NiuBlePresets.selected(app)?.digest
    val credentials = NiuKqiCredentialVault.current()
    val permission = NiuBleController.hasPermissions(app, NiuBleController.connectPermissions())
    val other = NiuAuthorizedSdkRegistry.factory() != null
    return niuSetupBleReadiness(
        credentials = credentials,
        selectedDigest = selected,
        permissionGranted = permission,
        bluetoothEnabled = niuSetupBleBluetoothEnabled(app),
        otherSessionActive = other,
    )
}

internal enum class NiuSetupBlePhase(val text: String) {
    IDLE("尚未开始蓝牙连接"),
    CONNECTING("正在连接已选蓝牙设备…"),
    DISCOVERING("已连接，正在发现并匹配服务…"),
    NOTIFYING("正在开启通知…"),
    AUTHORIZING("通知已开启，等待车辆授权…"),
    READY("车辆已授权，可发送本次配网信息。"),
    FAILED("蓝牙连接或授权未完成"),
    CANCELLED("已取消，未发送网络信息"),
}

/**
 * Pure, main-confined state machine for one explicit setup attempt. It never connects or
 * scans by itself: the Android connector feeds observations on every tick, and only the
 * exact saved address, preset and still-current page/vehicle may advance to READY.
 * Cancel, context change, timeout and late/duplicate observations are inert.
 */
internal class NiuSetupBleSession(
    val address: String,
    val digest: String,
    private val requestNotify: () -> Unit,
    private val requestAuthorize: () -> Unit,
    private val timeoutMs: Long = 45_000L,
) {
    var phase: NiuSetupBlePhase = NiuSetupBlePhase.IDLE
        private set
    var message: String = ""
        private set
    var token: Long = 0L
        private set
    private var startedAt = 0L
    private var notifyRequested = false
    private var authorizeRequested = false
    private var readyDelivered = false

    /** READY is still monitored for context/authorization loss and can be cancelled. */
    val terminal: Boolean
        get() = phase == NiuSetupBlePhase.FAILED || phase == NiuSetupBlePhase.CANCELLED

    @Synchronized
    fun begin(now: Long): Boolean {
        if (phase != NiuSetupBlePhase.IDLE) return false
        token++
        startedAt = now
        notifyRequested = false
        authorizeRequested = false
        readyDelivered = false
        phase = NiuSetupBlePhase.CONNECTING
        message = NiuSetupBlePhase.CONNECTING.text
        return true
    }

    /**
     * Call on the main thread. [stillSelected] covers selected preset, vehicle credentials,
     * vehicle/model/mode/page and request generation. Returns the resulting phase.
     */
    @Synchronized
    fun poll(
        now: Long,
        stillSelected: Boolean,
        connectedAddress: String?,
        rolesReady: Boolean,
        protocolMatched: Boolean,
        notifyListening: Boolean,
        notifyFailed: Boolean,
        connectionFailed: Boolean,
        authAuthorized: Boolean,
        projectionBound: Boolean,
        authFatal: Boolean,
        authMessage: String,
        onReady: () -> Unit,
    ): NiuSetupBlePhase {
        if (terminal) return phase
        if (phase == NiuSetupBlePhase.IDLE) return phase
        if (!stillSelected) return fail("所选蓝牙设备、车辆、车型或连接方式已变化，已取消自动连接，未发送网络信息。")
        // A ready link is kept alive by the service; only pre-ready waits expire.
        if (phase != NiuSetupBlePhase.READY && now - startedAt > timeoutMs) {
            return fail("蓝牙连接或车辆授权超时，未发送网络信息。")
        }
        val connected = connectedAddress?.equals(address, ignoreCase = true) == true
        if (connectionFailed && !connected) return fail("蓝牙连接失败，未发送网络信息。")
        when (phase) {
            NiuSetupBlePhase.CONNECTING, NiuSetupBlePhase.DISCOVERING -> {
                if (connected && !rolesReady) {
                    phase = NiuSetupBlePhase.DISCOVERING
                    message = NiuSetupBlePhase.DISCOVERING.text
                } else if (connected && rolesReady && !protocolMatched) {
                    return fail("未匹配到受支持的车辆蓝牙协议，未发送网络信息。")
                } else if (connected && rolesReady && protocolMatched) {
                    phase = NiuSetupBlePhase.NOTIFYING
                    message = NiuSetupBlePhase.NOTIFYING.text
                    if (!notifyRequested) {
                        notifyRequested = true
                        requestNotify()
                    }
                }
            }
            NiuSetupBlePhase.NOTIFYING -> {
                if (!connected) return fail("蓝牙连接已断开，未发送网络信息。")
                if (notifyFailed) return fail("开启通知失败，未发送网络信息。")
                if (notifyListening) {
                    phase = NiuSetupBlePhase.AUTHORIZING
                    message = NiuSetupBlePhase.AUTHORIZING.text
                    if (!authorizeRequested) {
                        authorizeRequested = true
                        requestAuthorize()
                    }
                }
            }
            NiuSetupBlePhase.AUTHORIZING -> {
                if (!connected || !notifyListening) return fail("蓝牙连接或通知已失效，未发送网络信息。")
                if (authFatal) return fail(authMessage.ifBlank { "车辆授权未通过，未发送网络信息。" })
                if (authAuthorized) {
                    if (!projectionBound) {
                        return fail("车辆已授权，但当前车辆或协议未提供该配网方式所需能力，未发送网络信息。")
                    }
                    phase = NiuSetupBlePhase.READY
                    message = NiuSetupBlePhase.READY.text
                    if (!readyDelivered) {
                        readyDelivered = true
                        onReady()
                    }
                }
            }
            NiuSetupBlePhase.READY -> {
                if (!connected || !notifyListening || !authAuthorized || !projectionBound || authFatal) {
                    return fail("配网前蓝牙连接、授权或当前车辆会话已变化，已释放自动连接，未发送新的网络信息。")
                }
            }
            else -> Unit
        }
        return phase
    }

    @Synchronized
    fun cancel(reason: String) {
        if (terminal) return
        token++
        phase = NiuSetupBlePhase.CANCELLED
        message = reason.ifBlank { "已取消，未发送网络信息。" }
    }

    private fun fail(reason: String): NiuSetupBlePhase {
        token++
        phase = NiuSetupBlePhase.FAILED
        message = reason
        return phase
    }
}

/** Pure fail-closed check for a READY link after it has been detached from the dialog UI. */
internal fun niuSetupReadyStillValid(
    guardValid: Boolean,
    liveContextMatches: Boolean,
    authorized: Boolean,
    projectionBound: Boolean,
): Boolean = guardValid && liveContextMatches && authorized && projectionBound

internal fun niuWheelAuxiliaryTerminalReason(
    status: NiuLiveAuthorizationStatus,
    connectionFailed: Boolean,
    timedOut: Boolean,
): String = when {
    status == NiuLiveAuthorizationStatus.DENIED ->
        "车辆拒绝授权，辅助连接未完成；Wi-Fi 投屏继续"
    status == NiuLiveAuthorizationStatus.TIMED_OUT ->
        "车辆授权超时，辅助连接未完成；Wi-Fi 投屏继续"
    connectionFailed ->
        "蓝牙连接失败或断开，辅助连接未完成；Wi-Fi 投屏继续"
    timedOut ->
        "辅助连接超时，未完成；Wi-Fi 投屏继续"
    else -> "辅助连接未完成，已释放；Wi-Fi 投屏继续"
}

/**
 * Optional auxiliary link for plain instrument Wi-Fi projection: connects the selected preset,
 * subscribes notifications and completes the existing authorization handshake only. It never
 * sends Wi-Fi config, AP commands, restart or any other business write. Failures are local and
 * never touch the Wi-Fi projection.
 */
internal class NiuWheelAuxiliaryLink(
    context: Context,
    private val diagnostics: NiuBleDiagnosticLog,
    private val address: String,
    private val digest: String,
    private val stillValid: () -> Boolean,
    private val compatibilityTarget: () -> Pair<InstrumentModel, NiuSettings>?,
    private val onWheel: (NiuWheelDirection, NiuAuthorizedWheelSession) -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    private val appContext = context.applicationContext
    private val controller = NiuBleController(appContext, diagnostics)
    private val liveHost = NiuLiveAuthorizationHost(dispatch = { block -> main.post(block) })
    private val factory = NiuKqiAuthorizedSdkFactory(
        host = object : NiuKqiAuthHost {
            override fun authenticate(
                credentials: NiuKqiCredentials,
                generation: Long,
                callback: (NiuKqiAuthResult) -> Unit,
            ): Boolean = controller.authenticateWithKqi(credentials, generation, callback)
        },
        capabilityProvider = NiuKqiCapabilityProvider { NiuAuthorizedSdkCapabilities() },
        windEnabled = false,
    )
    private var released = false
    private var startedAt = 0L
    private var notifyRequested = false
    private var authRequested = false
    private var sawConnecting = false
    private var boundCredentials: NiuKqiCredentials? = null
    private var boundPresetDigest: String? = null
    private val ticker = object : Runnable {
        override fun run() = tick()
    }

    val isReleased: Boolean get() = released
    /** Authoritative physical GATT connection for this exact bound preset address. */
    val isConnected: Boolean
        get() {
            if (released) return false
            val state = controller.state.value
            if (state.connectedAddress?.equals(address, ignoreCase = true) != true) return false
            return controller.liveConnectionContext()?.peer?.equals(address, ignoreCase = true) == true
        }

    fun ownsFactory(candidate: NiuAuthorizedSdkFactory?): Boolean =
        candidate != null && candidate === factory

    fun begin(): Boolean {
        if (released) return false
        val credentials = NiuKqiCredentialVault.current() ?: return false
        val selectedDigest = NiuBlePresets.selected(appContext)?.digest
        if (selectedDigest != digest || niuSetupBleAddress(credentials) != address ||
            !credentials.matchesPeer(address)) return false
        boundCredentials = credentials
        boundPresetDigest = selectedDigest
        if (!NiuAuthorizedSdkRegistry.install(factory)) {
            diagnostics.record("魔术轮蓝牙：已有其他蓝牙会话，未启动辅助连接；Wi-Fi 投屏继续")
            return false
        }
        controller.onWheelNotification = { owner, direction ->
            onWheel(direction, NiuLiveWheelSession {
                !released && stillValid() && liveHost.state.authorized &&
                    liveHost.state.context?.sameAs(owner) == true &&
                    controller.liveConnectionContext()?.sameAs(owner) == true &&
                    NiuKqiCredentialVault.current() === boundCredentials &&
                    NiuBlePresets.selected(appContext)?.digest == boundPresetDigest
            })
        }
        controller.wheelCompatibilityEligible = { protocolVersion ->
            val target = compatibilityTarget()
            val authorized = !released && liveHost.state.authorized &&
                boundPresetDigest != null &&
                NiuBlePresets.selected(appContext)?.digest == boundPresetDigest
            target != null && niuWheelCompatibilityAllowed(
                model = target.first,
                settings = target.second,
                protocolVersion = protocolVersion,
                authorizedAuxiliary = authorized,
            )
        }
        liveHost.onStateChanged = onState@{ state ->
            if (released) return@onState
            val context = state.context
            val live = controller.liveConnectionContext()
            if (state.authorized && context != null && live != null && live.sameAs(context) &&
                stillValid() && NiuKqiCredentialVault.current() === boundCredentials &&
                NiuBlePresets.selected(appContext)?.digest == boundPresetDigest) {
                controller.publishLiveAuthorizationBinding(
                    NiuBleLiveAuthorizationBinding(
                        generation = context.generation,
                        projection = state.projection == NiuLiveCapabilityState.BOUND,
                        image = false,
                        navigation = state.navigation == NiuLiveCapabilityState.BOUND,
                        wheel = true,
                    ),
                )
            } else {
                controller.clearLiveAuthorizationBinding()
            }
        }
        liveHost.refreshSdkAvailability()
        startedAt = SystemClock.elapsedRealtime()
        diagnostics.record("魔术轮蓝牙：后台辅助连接已选预设（仅连接、通知与授权，不写入配置）")
        main.post { if (!released) controller.connect(address) }
        main.postDelayed(ticker, 150L)
        return true
    }

    fun cancel(reason: String) {
        if (released) return
        released = true
        main.removeCallbacks(ticker)
        controller.onWheelNotification = null
        controller.wheelCompatibilityEligible = null
        liveHost.onStateChanged = null
        controller.clearLiveAuthorizationBinding()
        liveHost.dispose()
        controller.release()
        NiuAuthorizedSdkRegistry.uninstall(factory)
        boundCredentials = null
        boundPresetDigest = null
        diagnostics.record("魔术轮蓝牙：$reason")
    }

    private fun tick() {
        if (released) return
        if (!stillValid()) {
            cancel("投屏或魔术轮条件已结束，已释放辅助连接")
            return
        }
        val current = controller.state.value
        val liveContext = controller.liveConnectionContext()
        liveHost.onObservedConnection(liveContext)
        liveHost.tick(250L)
        val auth = liveHost.state
        if (current.connectingAddress != null) sawConnecting = true
        val connected = current.connectedAddress?.equals(address, ignoreCase = true) == true
        if (!notifyRequested && connected && current.gattRoles != null) {
            notifyRequested = true
            controller.startNotifications()
        }
        if (!authRequested && current.notify.listening) {
            if (liveContext == null || !liveContext.peer.equals(address, ignoreCase = true)) {
                cancel("辅助连接上下文不匹配，已释放；Wi-Fi 投屏继续")
                return
            }
            authRequested = true
            liveHost.start(liveContext)
        }
        val now = SystemClock.elapsedRealtime()
        val fatal = setOf(
            NiuLiveAuthorizationStatus.NO_SDK,
            NiuLiveAuthorizationStatus.BLOCKED,
            NiuLiveAuthorizationStatus.DENIED,
            NiuLiveAuthorizationStatus.TIMED_OUT,
            NiuLiveAuthorizationStatus.RETRY_EXHAUSTED,
            NiuLiveAuthorizationStatus.CANCELLED,
            NiuLiveAuthorizationStatus.EXPIRED,
            NiuLiveAuthorizationStatus.DISCONNECTED,
            NiuLiveAuthorizationStatus.UNAVAILABLE,
        )
        val connectionFailed = !connected && current.connectingAddress == null &&
            (current.phase == NiuBleConnectionPhase.ERROR || current.phase == NiuBleConnectionPhase.DISCONNECTED) &&
            (sawConnecting || now - startedAt > 1500L)
        val timedOut = now - startedAt > 45_000L && auth.status != NiuLiveAuthorizationStatus.AUTHORIZED
        if (connectionFailed || auth.status in fatal || timedOut) {
            val reason = niuWheelAuxiliaryTerminalReason(
                status = auth.status,
                connectionFailed = connectionFailed,
                timedOut = timedOut && auth.status !in fatal,
            )
            cancel(reason)
            return
        }
        main.postDelayed(ticker, if (auth.status == NiuLiveAuthorizationStatus.AUTHORIZED) 500L else 200L)
    }
}

/** Real Android connector that reuses the existing controller, authorization host and Kqi adapter. */
internal class NiuSetupBleLink(
    context: Context,
    diagnostics: NiuBleDiagnosticLog,
    stillValid: (() -> Boolean)?,
    phoneHotspotSetup: Boolean,
    dashboardSetup: Boolean = false,
    private val restartAttempt: NiuDashboardRestartAttempt? = null,
    private val onWheel: (NiuWheelDirection, NiuAuthorizedWheelSession) -> Unit,
    onPhase: ((NiuSetupBlePhase, String) -> Unit)?,
) {
    private val main = Handler(Looper.getMainLooper())
    private val appContext = context.applicationContext
    private val controller = NiuBleController(appContext, diagnostics, phoneHotspotSetup = phoneHotspotSetup || dashboardSetup)
    private val liveHost = NiuLiveAuthorizationHost(dispatch = { block -> main.post(block) })
    // No image handoff is wired here: setup must not start Bluetooth image business.
    private val factory = NiuKqiAuthorizedSdkFactory(
        host = object : NiuKqiAuthHost {
            override val networkController: NiuBleController = controller
            override fun authenticate(
                credentials: NiuKqiCredentials,
                generation: Long,
                callback: (NiuKqiAuthResult) -> Unit,
            ): Boolean = controller.authenticateWithKqi(credentials, generation, callback)
        },
        capabilityProvider = NiuKqiCapabilityProvider { NiuAuthorizedSdkCapabilities() },
        windEnabled = false,
        phoneHotspotSetup = phoneHotspotSetup,
        dashboardSetup = dashboardSetup,
    )
    var onReady: (() -> Unit)? = null
    var onTemporaryAuthFailure: ((NiuSetupBlePhase, NiuLiveAuthorizationStatus) -> Boolean)? = null
    private var uiValid: (() -> Boolean)? = stillValid
    private var uiPhase: ((NiuSetupBlePhase, String) -> Unit)? = onPhase
    private var serviceGuard: (() -> Boolean)? = null
    private var detached = false
    private var readyContext: NiuLiveConnectionContext? = null
    private var session: NiuSetupBleSession? = null
    private var startedAt = 0L
    private var boundCredentials: NiuKqiCredentials? = null
    private var boundPresetDigest: String? = null
    private var authStartIssue: String? = null
    private var sawConnecting = false
    private var released = false
    private var boundAddress: String? = null
    private var lastPhase: NiuSetupBlePhase? = null
    private var lastMessage = ""

    val isReleased: Boolean get() = released
    /** Authoritative physical GATT connection for this setup/control link. */
    val isConnected: Boolean
        get() {
            if (released) return false
            val addr = boundAddress ?: return false
            val state = controller.state.value
            if (state.connectedAddress?.equals(addr, ignoreCase = true) != true) return false
            return controller.liveConnectionContext()?.peer?.equals(addr, ignoreCase = true) == true
        }

    // Called from the explicit confirmation only. Recheck the original link again
    // on the GATT thread at dispatch, including the case where the UI was closed.
    suspend fun restartDashboardOnce(): String {
        val owner = readyContext
        val credentials = boundCredentials
        if (owner == null || credentials == null || restartAttempt == null || owner.protocolVersion != 21) {
            return "需要当前车辆的蓝牙 v21 授权，未发送重启请求。"
        }
        fun valid() = !released && !detached && contextStillValidNow() &&
            readyContext === owner && liveHost.state.authorized &&
            liveHost.state.context?.sameAs(owner) == true &&
            liveHost.state.projection == NiuLiveCapabilityState.BOUND &&
            credentials === NiuKqiCredentialVault.current() && credentials.matchesPeer(owner.peer) &&
            NiuBlePresets.selected(appContext)?.digest == boundPresetDigest
        if (!valid()) return "车辆或授权已变化，未发送重启请求。"
        val op = restartAttempt.claim(owner.protocolVersion, credentials.projectionFeatures[NiuKqiCloud.CAN_BUS])
            ?: return "总线类型未知或已尝试重启，未发送新请求。"
        val reply = try {
            kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                controller.exchangeHotspot(owner, op, 1_000L, ::valid)
            }
        } catch (_: SecurityException) {
            return NiuWifiRepairGuidance.UNCONFIRMED
        } catch (_: InterruptedException) {
            return NiuWifiRepairGuidance.UNCONFIRMED
        }
        return when {
            reply == null -> NiuWifiRepairGuidance.UNCONFIRMED
            reply.singleOrNull() == 1.toByte() && op.result == NiuHotspotResult.Success ->
                "仪表已应答。请观察仪表，确认重启完成后再手动连接。"
            op.result == NiuHotspotResult.Rejected -> NiuWifiRepairGuidance.UNCONFIRMED
            else -> "车辆未接受重启请求，未重试。请使用官方小牛 App 检查。"
        }
    }

    /**
     * Drops every dialog/form/Activity callback and keeps only the service guard plus the
     * internal BLE context, credential, preset and authorization checks.
     */
    fun detachUi(serviceGuard: () -> Boolean) {
        if (released) return
        uiValid = null
        uiPhase = null
        onTemporaryAuthFailure = null
        onReady = null
        this.serviceGuard = serviceGuard
        detached = true
    }

    private fun contextStillValidNow(): Boolean {
        if (!detached) return uiValid?.invoke() == true
        val baseline = readyContext ?: return false
        val live = controller.liveConnectionContext() ?: return false
        val auth = liveHost.state
        return niuSetupReadyStillValid(
            guardValid = serviceGuard?.invoke() == true,
            liveContextMatches = live.sameAs(baseline),
            authorized = auth.authorized,
            projectionBound = auth.projection == NiuLiveCapabilityState.BOUND &&
                auth.context?.sameAs(baseline) == true,
        )
    }

    private val ticker = object : Runnable {
        override fun run() {
            if (!released) tick()
        }
    }

    fun begin(address: String, digest: String): Boolean {
        if (session != null || released) return false
        val currentCredentials = NiuKqiCredentialVault.current()
        val selectedDigest = NiuBlePresets.selected(appContext)?.digest
        if (currentCredentials == null || niuSetupBleAddress(currentCredentials) != address ||
            niuBleDeviceDigest(address) != digest ||
            (selectedDigest != null && selectedDigest != digest)) {
            report(NiuSetupBlePhase.FAILED, NiuSetupBleReadiness.Mismatch.message)
            return false
        }
        boundCredentials = currentCredentials
        boundPresetDigest = selectedDigest
        boundAddress = address
        if (!NiuAuthorizedSdkRegistry.install(factory)) {
            boundAddress = null
            report(NiuSetupBlePhase.FAILED, "已有其他蓝牙连接或授权会话正在进行，未覆盖；请先等待完成或断开后重试。")
            return false
        }
        controller.onWheelNotification = { owner, direction ->
            onWheel(direction, NiuLiveWheelSession {
                val auth = liveHost.state
                !released && contextStillValidNow() && auth.authorized &&
                    auth.context?.sameAs(owner) == true && auth.projection == NiuLiveCapabilityState.BOUND &&
                    boundCredentials === NiuKqiCredentialVault.current() &&
                    NiuBlePresets.selected(appContext)?.digest == boundPresetDigest
            })
        }
        liveHost.onStateChanged = onState@{ state ->
            if (released) return@onState
            val context = state.context
            if (state.authorized && context != null) {
                controller.publishLiveAuthorizationBinding(
                    NiuBleLiveAuthorizationBinding(
                        generation = context.generation,
                        projection = state.projection == NiuLiveCapabilityState.BOUND,
                        image = false,
                        navigation = state.navigation == NiuLiveCapabilityState.BOUND,
                    ),
                )
            } else {
                controller.clearLiveAuthorizationBinding()
            }
        }
        val active = NiuSetupBleSession(
            address = address,
            digest = digest,
            requestNotify = { controller.startNotifications() },
            requestAuthorize = {
                val binding = controller.liveConnectionContext()
                if (binding == null || !binding.peer.equals(address, ignoreCase = true)) {
                    authStartIssue = "蓝牙连接、代次或通知状态已变化，未启动车辆授权，未发送网络信息。"
                } else {
                    liveHost.start(binding)
                }
            },
        )
        session = active
        startedAt = SystemClock.elapsedRealtime()
        if (!active.begin(startedAt)) return false
        report(active.phase, active.message)
        main.post { if (!released) controller.connect(address) }
        main.postDelayed(ticker, 150L)
        return true
    }

    fun cancel(reason: String) {
        if (released) return
        released = true
        main.removeCallbacks(ticker)
        session?.cancel(reason)
        val message = session?.message?.ifBlank { reason } ?: reason
        report(NiuSetupBlePhase.CANCELLED, message)
        releaseResources()
    }

    private fun releaseResources() {
        onTemporaryAuthFailure = null
        onReady = null
        liveHost.onStateChanged = null
        liveHost.dispose()
        controller.release()
        NiuAuthorizedSdkRegistry.uninstall(factory)
        uiValid = null
        uiPhase = null
        serviceGuard = null
        readyContext = null
        boundCredentials = null
        boundPresetDigest = null
        boundAddress = null
    }

    private fun tick() {
        if (released) return
        val active = session ?: return
        if (active.terminal) return
        val now = SystemClock.elapsedRealtime()
        if (!contextStillValidNow()) {
            finish(active, NiuSetupBlePhase.CANCELLED, if (detached) {
                "账号、预设、授权、车辆或蓝牙连接已变化，已释放自动连接，未发送新的网络信息。"
            } else {
                "车型、连接方式或配网页已变化，已取消自动连接，未发送网络信息。"
            })
            return
        }
        val selectedDigestNow = NiuBlePresets.selected(appContext)?.digest
        val credentials = NiuKqiCredentialVault.current()
        val stillSelected = selectedDigestNow == boundPresetDigest && credentials != null &&
            credentials === boundCredentials &&
            credentials.matchesPeer(active.address) &&
            niuSetupBleAddress(credentials) == active.address
        val current = controller.state.value
        val liveContext = controller.liveConnectionContext()
        liveHost.onObservedConnection(liveContext)
        liveHost.tick(250L)
        val authNow = liveHost.state
        if (current.connectingAddress != null) sawConnecting = true
        val connected = current.connectedAddress?.equals(active.address, ignoreCase = true) == true
        val failed = !connected && current.connectingAddress == null &&
            (current.phase == NiuBleConnectionPhase.ERROR || current.phase == NiuBleConnectionPhase.DISCONNECTED) &&
            (sawConnecting || now - startedAt > 1500L)
        val baseline = readyContext
        val authContext = authNow.context
        val authContextMatches = liveContext != null && authContext != null &&
            liveContext.sameAs(authContext) &&
            (baseline == null || liveContext.sameAs(baseline))
        val authAuthorized = authNow.authorized && authContextMatches
        val authFatal = authNow.status in fatalStatuses || !stillSelected
        if (!detached && stillSelected && connected && current.notify.listening && authStartIssue == null &&
            authNow.status == NiuLiveAuthorizationStatus.RETRY_EXHAUSTED &&
            onTemporaryAuthFailure?.invoke(active.phase, authNow.status) == true) {
            released = true
            main.removeCallbacks(ticker)
            releaseResources()
            return
        }
        val next = active.poll(
            now = now,
            stillSelected = stillSelected && contextStillValidNow(),
            connectedAddress = current.connectedAddress,
            rolesReady = current.gattRoles != null,
            protocolMatched = niuBlePrimaryCompleteMatch(current.protocolMatches, current.detectedProtocolVersion) != null,
            notifyListening = current.notify.listening,
            notifyFailed = current.notify.phase == NiuBleNotifyPhase.ERROR ||
                current.notify.phase == NiuBleNotifyPhase.TIMEOUT,
            connectionFailed = failed,
            authAuthorized = authAuthorized,
            projectionBound = authAuthorized && authNow.projection == NiuLiveCapabilityState.BOUND,
            authFatal = authFatal || authStartIssue != null,
            authMessage = authStartIssue ?: when (authNow.status) {
                NiuLiveAuthorizationStatus.NO_SDK -> "未载入可用车辆凭据或厂家适配器不可用，未发送网络信息。"
                NiuLiveAuthorizationStatus.DENIED -> "车辆明确拒绝授权，未发送网络信息。"
                NiuLiveAuthorizationStatus.TIMED_OUT -> "车辆授权超时，未发送网络信息。"
                NiuLiveAuthorizationStatus.RETRY_EXHAUSTED -> "车辆授权重试耗尽，未发送网络信息。"
                NiuLiveAuthorizationStatus.DISCONNECTED -> "蓝牙连接已断开，授权已失效，未发送网络信息。"
                else -> authNow.reason.ifBlank { authNow.status.text + "，未发送网络信息。" }
            },
            onReady = {
                val callback = onReady
                onTemporaryAuthFailure = null
                onReady = null
                readyContext = liveContext
                if (!released && !detached && uiValid?.invoke() == true) {
                    callback?.invoke()
                } else if (!detached) {
                    active.cancel("页面或车辆已变化，已取消，未发送网络信息。")
                }
            },
        )
        if (next != lastPhase || active.message != lastMessage) report(next, active.message)
        if (next == NiuSetupBlePhase.FAILED || next == NiuSetupBlePhase.CANCELLED) {
            finish(active, next, active.message)
            return
        }
        // READY keeps the link alive (slower tick) until the dialog or service releases it.
        main.postDelayed(ticker, if (next == NiuSetupBlePhase.READY) 500L else 200L)
    }

    private fun finish(active: NiuSetupBleSession, phase: NiuSetupBlePhase, message: String) {
        if (released) return
        active.cancel(message)
        released = true
        main.removeCallbacks(ticker)
        report(phase, message)
        releaseResources()
    }

    private fun report(phase: NiuSetupBlePhase, message: String) {
        lastPhase = phase
        lastMessage = message
        uiPhase?.invoke(phase, message)
    }

    private val fatalStatuses = setOf(
        NiuLiveAuthorizationStatus.NO_SDK,
        NiuLiveAuthorizationStatus.BLOCKED,
        NiuLiveAuthorizationStatus.DENIED,
        NiuLiveAuthorizationStatus.TIMED_OUT,
        NiuLiveAuthorizationStatus.RETRY_EXHAUSTED,
        NiuLiveAuthorizationStatus.CANCELLED,
        NiuLiveAuthorizationStatus.EXPIRED,
        NiuLiveAuthorizationStatus.DISCONNECTED,
        NiuLiveAuthorizationStatus.UNAVAILABLE,
    )
}

/** Read-only summary for the already-authorized setup session; never writes network config. */
internal fun niuVehicleNetworkStatusSummary(
    phase: NiuProjectionSessionState?,
    info: NiuVehicleProjectionInfo?,
    busy: Boolean,
    setupSupported: Boolean,
): String = when {
    busy || phase == NiuProjectionSessionState.BUSY ->
        "车端状态：车辆导航或投屏忙，暂不可查询/切换；请先在车端或本机断开当前连接，未发送网络信息。"
    !setupSupported ->
        "车端状态：当前车辆或连接方式不支持该配网操作（仅可查询状态），未发送网络信息。"
    phase == NiuProjectionSessionState.NETWORK_FAILED ->
        "车端状态：仪表上次入网失败，请检查热点名称与密码；未发送网络信息。"
    info != null && info.hotspotState == NiuVehicleHotspotState.CONNECTED && info.tcpReady ->
        "车端状态：已入网且 TCP 就绪，仪表 IP ${info.serverAddress}。如需切换网络，请先在仪表端断开当前网络；不支持强切。"
    info != null && info.hotspotState == NiuVehicleHotspotState.CONNECTED ->
        "车端状态：已入网，等待 TCP 服务就绪；如需切换网络，请先在仪表端断开当前网络；不支持强切。"
    phase == NiuProjectionSessionState.WAITING_NETWORK ->
        "车端状态：仪表当前未入网或正在入网，可发送本次配置；本机历史列表只是手机保存，不代表车端列表。"
    phase == NiuProjectionSessionState.WAITING_TCP ->
        "车端状态：已入网，等待 TCP 服务就绪；未发送网络信息。"
    else ->
        "车端状态：空闲或未入网，可发送本次配置；本机历史列表只是手机保存，无法读取或替换车端已保存网络。"
}
