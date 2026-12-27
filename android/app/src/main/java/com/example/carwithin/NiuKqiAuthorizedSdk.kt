package com.example.carwithin

/**
 * Live NIU authorization provider backed by the KQi/Link BLE handshake.
 *
 * The BLE screen installs this factory in-process. Without supplied credentials
 * [connect] returns null, so the live path stays unavailable and no fallback is used.
 *
 * Scope note: this adapter proves the vehicle authorized this phone. It does not
 * invent projection, image or navigation capabilities; those stay optional and
 * absent until a real business protocol implementation provides them.
 */
internal interface NiuKqiAuthHost {
    val networkController: NiuBleController? get() = null
    /**
     * Runs the handshake on the current live GATT link. Returns false when the
     * link, notifications or TX characteristic are not usable.
     */
    fun authenticate(
        credentials: NiuKqiCredentials,
        generation: Long,
        callback: (NiuKqiAuthResult) -> Unit,
    ): Boolean
}

internal const val NIU_KQI_CREDENTIAL_STORE_INVALID_LOG =
    "车辆凭据保存失败：凭据格式无效或协议不受支持，未更新本机车辆。"
internal const val NIU_KQI_CREDENTIAL_STORE_WRITE_FAILED_LOG =
    "车辆凭据保存失败：本机加密存储写入失败，未更新本机车辆。"

/** Restores only the most recently saved vehicle. Reconnection still requires live authorization. */
internal object NiuKqiCredentialVault {
    private val lock = Any()
    private var credentials: NiuKqiCredentials? = null

    private var storage: NiuKqiCredentialStore? = null
    private var unavailable = false
    private var account: Pair<NiuKqiCloudSession, String>? = null
    private var revision = 0L
    // A photo channel is bound to the exact credentials object. A foreground refresh
    // must not replace it mid-transfer, including a fetch already in flight.
    private val activePhotoStreams = mutableSetOf<Any>()

    fun startPhotoStream(): Any = synchronized(lock) {
        Any().also { activePhotoStreams.add(it) }
    }

    fun endPhotoStream(token: Any) = synchronized(lock) { activePhotoStreams.remove(token) }
    private val refreshExecutor = java.util.concurrent.Executors.newSingleThreadExecutor()
    private val queued = java.util.concurrent.atomic.AtomicBoolean(false)
    fun keepLogin(context: android.content.Context): Boolean = synchronized(lock) {
        (storage ?: NiuKqiCredentialStore(context.applicationContext)).keepLogin()
    }
    fun autoRelogin(context: android.content.Context): Boolean = synchronized(lock) {
        (storage ?: NiuKqiCredentialStore(context.applicationContext)).autoRelogin()
    }
    fun setKeepLogin(context: android.content.Context, enable: Boolean) = synchronized(lock) {
        val vault = storage ?: NiuKqiCredentialStore(context.applicationContext)
        vault.enableLogin(enable)
        if (!enable) account?.first?.clearPasswordFallback()
        if (enable) account?.let { pair ->
            credentials?.let { runCatching { vault.saveLogin(pair.first, pair.second, it.normalizedMac) } }
        }
    }
    fun setAutoRelogin(context: android.content.Context, enable: Boolean): Boolean = synchronized(lock) {
        val vault = storage ?: NiuKqiCredentialStore(context.applicationContext)
        if (!vault.setAutoRelogin(enable)) return@synchronized false
        if (!enable) account?.first?.clearPasswordFallback()
        true
    }
    fun resetLogin() = synchronized(lock) {
        revision++
        account = null
        runCatching { storage?.forgetLogin() }
        NiuDashCloud.invalidate()
        VehicleWidgetData.clear()
    }
    fun bindLogin(value: NiuKqiCredentials, session: NiuKqiCloudSession, sn: String): Boolean = synchronized(lock) {
        if (credentials !== value || sn.isBlank()) return@synchronized false
        revision++
        account = session to sn
        NiuDashCloud.bind(session, sn, value.vehicleLabel)
        VehicleWidgetData.refresh(session, sn)
        runCatching { storage?.saveLogin(session, sn, value.normalizedMac) == true }.getOrDefault(false)
    }

    // The pair is an identity token too: even another login for the same SN invalidates it.
    fun switchingLogin(): Pair<NiuKqiCloudSession, String>? = synchronized(lock) {
        val current = credentials ?: return@synchronized null
        val login = account ?: storage?.restoreLogin(current.normalizedMac)?.also {
            account = it
            NiuDashCloud.bind(it.first, it.second, current.vehicleLabel)
        } ?: return@synchronized null
        if (!login.first.isUsable()) {
            resetLogin()
            return@synchronized null
        }
        login
    }

    fun switchVehicle(
        expected: Pair<NiuKqiCloudSession, String>,
        selected: NiuKqiBoundVehicle,
        value: NiuKqiCredentials,
    ): Boolean = synchronized(lock) {
        val previous = credentials ?: return@synchronized false
        if (account !== expected || activePhotoStreams.isNotEmpty() ||
            selected.sn.isBlank() || selected.sn == expected.second ||
            !expected.first.isUsable() ||
            value.normalizedMac == previous.normalizedMac || storage == null) return@synchronized false
        if (!store(value)) return@synchronized false
        runCatching { storage?.disableAutoRelogin() }
        expected.first.clearPasswordFallback()
        // A new binding gets a fresh cloud-session identity so old async work cannot touch it.
        val nextSession = expected.first.copyForNewBinding()
        bindLogin(value, nextSession, selected.sn)
        true
    }

    fun refreshBoundVehicle(
        context: android.content.Context,
        expected: NiuKqiCredentials? = null,
        completion: ((String, Boolean) -> Unit)? = null,
    ) {
        val app = context.applicationContext
        if (!queued.compareAndSet(false, true)) {
            completion?.invoke("正在更新票据，请稍后再试。", false)
            return
        }
        refreshExecutor.execute {
            var message = "票据更新失败，原凭据已保留。请检查网络或重新登录。"
            var success = false
            try {
                install(app)
                val (previous, login, generation) = synchronized(lock) {
                    if (expected == null && activePhotoStreams.isNotEmpty()) return@execute
                    val current = credentials ?: return@execute
                    if (expected != null && current !== expected) {
                        message = "已保存车辆已变化，请重新打开登录页。"
                        return@execute
                    }
                    message = "登录已失效或未登录，请在上方重新登录后更新票据。"
                    val pair = account ?: storage?.restoreLogin(current.normalizedMac)?.also {
                        account = it
                        NiuDashCloud.bind(it.first, it.second, current.vehicleLabel)
                    } ?: return@execute
                    if (!pair.first.isUsable()) {
                        resetLogin()
                        return@execute
                    }
                    Triple(current, pair, revision)
                }
                NiuDashPrefs.ensureLoaded(app)
                VehicleWidgetData.refresh(login.first, login.second)
                message = "票据更新失败，原凭据已保留。请检查网络或重新登录。"
                if (NiuDashPrefs.options.value.cloudSoc) NiuDashData.requestCloudRefresh()
                val fresh = NiuKqiCloud.fetchBySerial(login.first, login.second).getOrNull() ?: return@execute
                synchronized(lock) {
                    if (expected == null && activePhotoStreams.isNotEmpty()) return@execute
                    if (generation != revision || credentials !== previous || login !== account ||
                        !login.first.isUsable()) return@execute
                    val merged = mergeRefresh(previous, fresh) ?: return@execute
                    if (merged != previous) {
                        storage?.save(merged, refresh = true) ?: return@execute
                        credentials = merged
                        revision++
                    }
                    success = true
                    message = "票据已更新，连接对应车辆后可启动授权。"
                }
            } catch (_: Exception) {
                // A network or keystore failure must leave the selected vehicle usable offline.
            } finally {
                queued.set(false)
                if (completion != null) android.os.Handler(android.os.Looper.getMainLooper()).post {
                    completion(message, success)
                }
            }
        }
    }

    internal fun onSessionRenewed(session: NiuKqiCloudSession) {
        synchronized(lock) {
            val pair = account
            val current = credentials
            if (pair != null && current != null && pair.first === session) {
                runCatching { storage?.saveLogin(session, pair.second, current.normalizedMac) }
            }
        }
    }

    internal fun onPasswordRejected(session: NiuKqiCloudSession) {
        session.clearRenewalMaterial()
        synchronized(lock) {
            if (account?.first === session) {
                runCatching { storage?.disableAutoRelogin() }
                resetLogin()
            }
        }
    }

    internal fun onManualLoginRequired(session: NiuKqiCloudSession) {
        session.clearRenewalMaterial()
        synchronized(lock) {
            if (account?.first === session) resetLogin()
        }
    }

    internal fun mergeRefresh(previous: NiuKqiCredentials, fresh: NiuKqiCredentials): NiuKqiCredentials? {
        if (!fresh.validForStorage() || fresh.normalizedMac != previous.normalizedMac ||
            fresh.protocolVersion != previous.protocolVersion) return null
        return fresh.copy(bleName = fresh.bleName ?: previous.bleName,
            vehicleLabel = previous.vehicleLabel, panelSize = previous.panelSize,
            projectionFeatures = previous.projectionFeatures,
            bleAes = fresh.bleAes ?: previous.bleAes, bleSign = fresh.bleSign ?: previous.bleSign)
    }

    fun install(context: android.content.Context) = synchronized(lock) {
        VehicleWidgetData.install(context.applicationContext)
        if (storage == null) storage = NiuKqiCredentialStore(context.applicationContext)
        if (credentials == null) {
            val restored = runCatching { storage?.load() }
            unavailable = restored.isFailure
            credentials = restored.getOrNull()
        }
    }

    fun store(value: NiuKqiCredentials): Boolean = synchronized(lock) {
        if (!value.validForStorage()) {
            NiuBleDiagnosticLog.shared().record(NIU_KQI_CREDENTIAL_STORE_INVALID_LOG)
            return@synchronized false
        }
        if (runCatching { storage?.save(value) }.isFailure) {
            NiuBleDiagnosticLog.shared().record(NIU_KQI_CREDENTIAL_STORE_WRITE_FAILED_LOG)
            return@synchronized false
        }
        resetLogin()
        credentials = value
        unavailable = false
        true
    }

    fun clear(): Boolean = synchronized(lock) {
        val vault = storage
        if (vault != null) runCatching { vault.disableAutoRelogin() }
        account?.first?.clearPasswordFallback()
        resetLogin()
        credentials = null
        unavailable = runCatching { vault?.remove() }.isFailure
        !unavailable
    }

    fun current(): NiuKqiCredentials? = synchronized(lock) { credentials }

    fun describe(): String = synchronized(lock) {
        if (unavailable) return@synchronized "无法读取加密凭据，请移除后重新导入"
        credentials?.let {
            "已载入 ${it.vehicleLabel ?: it.bleName ?: "车辆"} · ${it.maskedMac()} · 协议 ${it.protocolVersion}"
        } ?: "未载入车辆凭据"
    }
}

/**
 * Trusted, optional post-authorization integration point for business capabilities.
 *
 * It is invoked only after the Kqi handshake succeeded, with the exact live connection
 * context. Implementations must return capability objects already bound to that context
 * (using the existing semantic interfaces); they must never fabricate a provider or expose
 * the raw GATT link. The default returns no capabilities. The app BLE screen installs
 * [NiuKqiImageHandoff] here; future protected-control SDKs inject their provider through
 * [NiuKqiImageProviderHook].
 */
internal fun interface NiuKqiCapabilityProvider {
    fun capabilitiesFor(context: NiuLiveConnectionContext): NiuAuthorizedSdkCapabilities
}

private val NIU_KQI_NO_CAPABILITIES = NiuKqiCapabilityProvider {
    NiuAuthorizedSdkCapabilities()
}

internal const val NIU_KQI_FACTORY_CREDENTIALS_UNAVAILABLE =
    "小牛授权工厂：本机车辆凭据缺失或无法读取，未创建授权会话。"
internal const val NIU_KQI_FACTORY_GENERATION_INVALID =
    "小牛授权工厂：连接代次无效，未创建授权会话。"
internal const val NIU_KQI_FACTORY_CREDENTIALS_INVALID =
    "小牛授权工厂：本机车辆凭据无效或协议不受支持，未创建授权会话。"
internal const val NIU_KQI_FACTORY_PEER_MISMATCH =
    "小牛授权工厂：已保存车辆凭据与当前蓝牙设备不匹配，未创建授权会话。"

internal fun niuKqiFactoryDiagnostic(
    credentials: NiuKqiCredentials?,
    context: NiuLiveConnectionContext,
): String? = when {
    credentials == null -> NIU_KQI_FACTORY_CREDENTIALS_UNAVAILABLE
    context.generation <= 0L -> NIU_KQI_FACTORY_GENERATION_INVALID
    !credentials.validForStorage() -> NIU_KQI_FACTORY_CREDENTIALS_INVALID
    !credentials.matchesPeer(context.peer) -> NIU_KQI_FACTORY_PEER_MISMATCH
    credentials.protocolVersion !in setOf(10, 20, 21) -> NIU_KQI_FACTORY_CREDENTIALS_INVALID
    else -> null
}

internal class NiuKqiAuthorizedSdkFactory(
    private val host: NiuKqiAuthHost,
    private val capabilityProvider: NiuKqiCapabilityProvider = NIU_KQI_NO_CAPABILITIES,
    private val windEnabled: Boolean = false,
    private val phoneHotspotSetup: Boolean = false,
    private val dashboardSetup: Boolean = false,
) : NiuAuthorizedSdkFactory {
    override fun connect(context: NiuLiveConnectionContext): NiuAuthorizedSdkSession? {
        val credentials = NiuKqiCredentialVault.current()
        niuKqiFactoryDiagnostic(credentials, context)?.let {
            NiuBleDiagnosticLog.shared().record(it)
            return null
        }
        if (credentials == null) return null
        return NiuKqiAuthorizedSdkSession(context, credentials, host, capabilityProvider, windEnabled,
            phoneHotspotSetup = phoneHotspotSetup, dashboardSetup = dashboardSetup)
    }
}

/**
 * Phone/external setup needs matching protocol, Wi-Fi navigation, and an explicit
 * sup_conf_network branch: false selects manual phone hotspot, true selects vehicle network,
 * missing/unknown must block instead of guessing false.
 */
internal fun niuPhoneHotspotCapable(
    windEnabled: Boolean,
    contextProtocolVersion: Int,
    credentials: NiuKqiCredentials,
    hasNetworkController: Boolean,
): Boolean = !windEnabled &&
    contextProtocolVersion in setOf(20, 21) &&
    credentials.protocolVersion == contextProtocolVersion &&
    hasNetworkController &&
    credentials.projectionFeatures["wifi_navigation"] == true &&
    credentials.projectionFeatures["sup_conf_network"] != null

// The Android GATT peer must match the full account MAC. Keep the original
// vault object for identity checks and change only the session handshake.
internal fun niuSetupHandshakeCredentials(
    credentials: NiuKqiCredentials, context: NiuLiveConnectionContext, phoneHotspotSetup: Boolean,
): NiuKqiCredentials = if (phoneHotspotSetup && context.generation > 0 &&
    credentials.protocolVersion == 20 && context.protocolVersion == 21 &&
    credentials.matchesPeer(context.peer) && credentials.projectionFeatures["wifi_navigation"] == true &&
    credentials.projectionFeatures["sup_conf_network"] != null
) credentials.copy(protocolVersion = 21) else credentials

internal class NiuKqiAuthorizedSdkSession(
    override val context: NiuLiveConnectionContext,
    private val credentials: NiuKqiCredentials,
    private val host: NiuKqiAuthHost,
    private val capabilityProvider: NiuKqiCapabilityProvider = NIU_KQI_NO_CAPABILITIES,
    private val windEnabled: Boolean = false,
    phoneHotspotSetup: Boolean = false,
    private val dashboardSetup: Boolean = false,
) : NiuAuthorizedSdkSession, NiuVehicleAuthReadiness {
    private val lock = Any()
    @Volatile private var authorized = false
    @Volatile private var closed = false
    private var nextSubmissionToken = 0L
    private var activeToken = 0L
    private var activeRequest: NiuVehicleAuthRequest? = null

    override fun isAuthorized(): Boolean = synchronized(lock) { !closed && authorized }

    override fun generation(): Long = if (closed) 0L else context.generation

    /**
     * The first handshake may start while this exact session is still unauthenticated.
     * Readiness is never authorization and disappears after success, rejection or close.
     */
    override fun readyToAuthenticate(generation: Long): Boolean = synchronized(lock) {
        !closed &&
            !authorized &&
            generation == context.generation &&
            context.generation > 0L
    }

    private val handshakeCredentials = niuSetupHandshakeCredentials(credentials, context,
        (phoneHotspotSetup || dashboardSetup) && !windEnabled)
    private val phoneSupported = niuPhoneHotspotCapable(
        windEnabled = windEnabled,
        contextProtocolVersion = context.protocolVersion,
        credentials = handshakeCredentials,
        hasNetworkController = host.networkController != null,
    )
    private var photoKey: String? = null

    override fun capabilities(): NiuAuthorizedSdkCapabilities {
        if (!isAuthorized()) return NiuAuthorizedSdkCapabilities()
        NiuAuthorizedAddressFeed.bind(this)
        val controller = host.networkController
        if (dashboardSetup && !phoneSupported) {
            NiuBleDiagnosticLog.shared().record("兼容 Wi-Fi 未绑定 · 票据 v" + credentials.protocolVersion +
                " · GATT v" + context.protocolVersion + " · Wi-Fi 导航 " +
                credentials.projectionFeatures["wifi_navigation"] + " · 配网声明 " +
                credentials.projectionFeatures["sup_conf_network"])
        }
        if (controller != null && phoneSupported) {
            fun key(): String? {
                if (NiuKqiCredentialVault.current() !== credentials) return null
                return synchronized(lock) { if (authorized && !closed) photoKey else null }
            }
            val legacy = NiuPhoneHotspot20(
                credentials.vehicleLabel ?: credentials.bleName ?: credentials.maskedMac(), context.generation,
                ::key, { controller.hotspotIdle(context) },
                dashboardSetup = dashboardSetup,
                protocolVersion = context.protocolVersion, canBus = credentials.projectionFeatures[NiuKqiCloud.CAN_BUS] == true,
                supportsVehicleNetwork = credentials.projectionFeatures["sup_conf_network"] == true,
                deviceDigest = niuCurrentVehicleDigest(credentials),
                notificationsReady = { controller.liveConnectionContext()?.sameAs(context) == true },
            ) { operation, timeout ->
                if (dashboardSetup && operation.isQuery) {
                    controller.exchangeFxHotspotQuery(context, operation, timeout) { key() != null }
                } else controller.exchangeHotspot(context, operation, timeout) { key() != null }
            }
            val business: NiuHotspotBusiness = NiuFxPhoneHotspot(
                legacy = legacy,
                exchangeSetup = { plan, timeout, stillValid ->
                    controller.exchangeFxHotspot(
                        context,
                        plan,
                        timeout,
                        authorized = { key() != null && stillValid() },
                        sessionKey = ::key,
                    )
                },
                readFxStatus = { operation, timeout ->
                    controller.exchangeFxHotspotQuery(context, operation, timeout) { key() != null }
                },
                sessionKey = ::key,
                negotiatedProtocolVersion = context.protocolVersion,
                hotspotV21Upgrade = handshakeCredentials !== credentials,
                operationAllowed = { controller.hotspotSetupLive(context) },
                endAttempt = { controller.endFxHotspotAttempt(context) },
                readStatusNotice = { controller.latestFxStatusNotice(context) },
            )
            if (business.authorized()) return NiuAuthorizedSdkCapabilities(hotspot = business)
        }
        return runCatching {
            // Network capabilities are handled above. Do not fall through to another image
            // provider on a denial, even for the legacy protocols.
            if (windEnabled) {
                val current = NiuKqiCredentialVault.current()
                val credentialsChanged = current !== credentials
                val sessionKey = synchronized(lock) { photoKey }
                val reason = NiuBlePhotoPolicy.blocked(
                    credentials,
                    context,
                    sessionKey = sessionKey,
                    credentialsChanged = credentialsChanged,
                )
                if (reason != null) {
                    val detail = NiuBlePhotoPolicy.diagnostic(
                        current,
                        context,
                        credentialsChanged = current != null && credentialsChanged,
                        sessionKey = sessionKey,
                    ) ?: reason
                    NiuBleDiagnosticLog.shared().record(detail)
                    return NiuAuthorizedSdkCapabilities(imageUnavailableReason = reason)
                }
            }
            if (windEnabled && capabilityProvider is NiuKqiImageHandoff) {
                capabilityProvider.capabilitiesFor(context) { binding, mtu ->
                    NiuWindPhotoChannel(
                        binding,
                        mtu,
                        credentials.projectionFeatures[NiuKqiCloud.CAN_BUS],
                    ) {
                        // isReady also runs before sending queued writes. Never honor a
                        // previous authorization after a ticket change or capability update.
                        val current = NiuKqiCredentialVault.current()
                        val sessionKey = synchronized(lock) {
                            if (authorized && !closed && binding.sameAs(context)) photoKey else null
                        }
                        if (NiuBlePhotoPolicy.blocked(
                                credentials,
                                binding,
                                sessionKey = sessionKey,
                                credentialsChanged = current !== credentials,
                            ) != null
                        ) null else sessionKey
                    }
                }
            } else capabilityProvider.capabilitiesFor(context)
        }
            .getOrDefault(NiuAuthorizedSdkCapabilities())
    }

    override fun submit(
        request: NiuVehicleAuthRequest,
        onResponse: (NiuVehicleAuthResponse) -> Unit,
    ): Boolean {
        if (request.generation != context.generation) return false
        if (request.simulated) return false
        val token = synchronized(lock) {
            if (closed || activeToken != 0L) return false
            nextSubmissionToken = if (nextSubmissionToken == Long.MAX_VALUE) {
                1L
            } else {
                nextSubmissionToken + 1L
            }
            activeToken = nextSubmissionToken
            activeRequest = request
            nextSubmissionToken
        }
        val accepted = runCatching {
            host.authenticate(handshakeCredentials, context.generation) { result ->
                deliverResult(token, request, result, onResponse)
            }
        }.getOrDefault(false)
        if (!accepted) {
            synchronized(lock) {
                if (activeToken == token && sameAttempt(activeRequest, request)) {
                    activeToken = 0L
                    activeRequest = null
                }
            }
        }
        return accepted
    }

    /** Consumes one active attempt only; late, duplicate or foreign callbacks are inert. */
    private fun deliverResult(
        token: Long,
        request: NiuVehicleAuthRequest,
        result: NiuKqiAuthResult,
        onResponse: (NiuVehicleAuthResponse) -> Unit,
    ) {
        val current = synchronized(lock) {
            if (closed ||
                activeToken != token ||
                !sameAttempt(activeRequest, request) ||
                request.generation != context.generation
            ) {
                false
            } else {
                activeToken = 0L
                activeRequest = null
                authorized = result is NiuKqiAuthResult.Authorized
                photoKey = if ((windEnabled || phoneSupported) && result is NiuKqiAuthResult.Authorized) {
                    if (context.protocolVersion == 10) credentials.bleAes else result.sessionKeyHex
                } else null
                true
            }
        }
        if (!current) return
        when (result) {
            is NiuKqiAuthResult.Authorized -> onResponse(
                NiuVehicleAuthResponse.Accepted(
                    request.runId,
                    request.attemptId,
                    request.generation,
                ),
            )
            is NiuKqiAuthResult.Rejected -> onResponse(
                NiuVehicleAuthResponse.Rejected(
                    request.runId,
                    request.attemptId,
                    request.generation,
                ),
            )
            is NiuKqiAuthResult.Failed -> onResponse(
                NiuVehicleAuthResponse.TransientFailure(
                    request.runId,
                    request.attemptId,
                    request.generation,
                ),
            )
        }
    }

    override fun cancel(request: NiuVehicleAuthRequest) {
        // The BLE write itself cannot be recalled; only this exact attempt stops publishing.
        synchronized(lock) {
            if (!sameAttempt(activeRequest, request)) return
            activeToken = 0L
            activeRequest = null
        }
    }

    override fun close() {
        synchronized(lock) {
            closed = true
            photoKey = null
            authorized = false
            activeToken = 0L
            activeRequest = null
        }
        NiuAuthorizedAddressFeed.clear(this)
    }

    private fun sameAttempt(
        active: NiuVehicleAuthRequest?,
        request: NiuVehicleAuthRequest,
    ): Boolean = active != null &&
        active.runId == request.runId &&
        active.attemptId == request.attemptId &&
        active.generation == request.generation
}
