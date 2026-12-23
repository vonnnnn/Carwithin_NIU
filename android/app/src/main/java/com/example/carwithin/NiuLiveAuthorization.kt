package com.example.carwithin

/**
 * Typed host seam for an independently authorized NIU SDK adapter.
 *
 * This repository ships no authorization algorithm or offline fallback of its own. The
 * optional Kqi credential adapter is installed in-process by the BLE screen when the user
 * supplies vehicle credentials; any other adapter must install a [NiuAuthorizedSdkFactory]
 * explicitly. Without a matching factory/session the live path stays absent. A factory
 * receives the exact live BLE context (peer, connection generation and matched protocol
 * version) and may only return a session bound to that same context.
 */
internal data class NiuLiveConnectionContext(
    val peer: String,
    val generation: Long,
    val protocolVersion: Int,
) {
    override fun toString(): String =
        "NiuLiveConnectionContext(peer=<redacted>, generation=$generation, " +
            "protocolVersion=$protocolVersion)"
}

internal fun NiuLiveConnectionContext.sameAs(other: NiuLiveConnectionContext): Boolean =
    generation == other.generation &&
        protocolVersion == other.protocolVersion &&
        peer.equals(other.peer, ignoreCase = true)

/** Optional capabilities owned by one authorized SDK session. */
internal data class NiuAuthorizedSdkCapabilities(
    val projection: NiuAuthorizedProjectionEventSource? = null,
    val imageTransport: NiuAuthorizedImageTransport? = null,
    val navigationAdapter: NiuAuthorizedNavigationAdapter? = null,
    /** Shown in the live authorized status when [imageTransport] is intentionally absent. */
    val imageUnavailableReason: String? = null,
    /** True when another session already owns the image slot and must not be replaced. */
    val imageBlocked: Boolean = false,
    val hotspot: NiuHotspotBusiness? = null,
)

internal interface NiuAuthorizedSdkSession : NiuVehicleAuthProvider {
    val context: NiuLiveConnectionContext

    fun capabilities(): NiuAuthorizedSdkCapabilities

    /** Releases this session and anything it owns. Called once per accepted session. */
    fun close()
}

internal fun interface NiuAuthorizedSdkFactory {
    fun connect(context: NiuLiveConnectionContext): NiuAuthorizedSdkSession?
}

/** Explicit installation point. Replacing a different installed factory is refused. */
internal object NiuAuthorizedSdkRegistry {
    private val lock = Any()
    private var installedFactory: NiuAuthorizedSdkFactory? = null

    fun install(factory: NiuAuthorizedSdkFactory): Boolean = synchronized(lock) {
        val current = installedFactory
        if (current != null && current !== factory) return@synchronized false
        installedFactory = factory
        true
    }

    fun uninstall(factory: NiuAuthorizedSdkFactory): Boolean = synchronized(lock) {
        if (installedFactory !== factory) return@synchronized false
        installedFactory = null
        true
    }

    fun factory(): NiuAuthorizedSdkFactory? = synchronized(lock) { installedFactory }
}

internal enum class NiuLiveAuthorizationStatus(val text: String) {
    NO_SDK("缺少厂家 SDK 适配器"),
    IDLE("未启动车辆授权会话"),
    BLOCKED("连接条件不满足"),
    PENDING("等待车辆授权应答"),
    AUTHORIZED("车辆授权会话已建立"),
    DENIED("车辆拒绝授权"),
    TIMED_OUT("车辆授权超时"),
    RETRY_EXHAUSTED("授权重试耗尽"),
    CANCELLED("已停止车辆授权会话"),
    EXPIRED("车辆授权会话已失效"),
    DISCONNECTED("蓝牙连接已断开"),
    UNAVAILABLE("车辆授权不可用"),
}

internal enum class NiuLiveCapabilityState(val text: String) {
    NOT_APPLICABLE("不适用"),
    MISSING("适配器未提供"),
    BOUND("已绑定"),
    BLOCKED("已被其他会话占用"),
    FAILED("绑定后未就绪"),
}

internal data class NiuLiveAuthorizationState(
    val status: NiuLiveAuthorizationStatus,
    val context: NiuLiveConnectionContext? = null,
    val snapshot: NiuVehicleAuthSnapshot? = null,
    val projection: NiuLiveCapabilityState = NiuLiveCapabilityState.NOT_APPLICABLE,
    val image: NiuLiveCapabilityState = NiuLiveCapabilityState.NOT_APPLICABLE,
    val navigation: NiuLiveCapabilityState = NiuLiveCapabilityState.NOT_APPLICABLE,
    val reason: String,
) {
    val active: Boolean
        get() = status == NiuLiveAuthorizationStatus.PENDING ||
            status == NiuLiveAuthorizationStatus.AUTHORIZED

    val authorized: Boolean get() = status == NiuLiveAuthorizationStatus.AUTHORIZED
}

internal fun NiuLiveAuthorizationState.imageChannelSummary(observedMtu: Int?): String {
    if (!authorized) return status.text
    val version = context?.protocolVersion?.toString() ?: "未知"
    val mtu = observedMtu?.takeIf { it in 23..517 }?.toString() ?: "未知"
    return "协议 $version · 协商 MTU $mtu · 图片通道 ${image.text}"
}

internal fun NiuLiveAuthorizationState.imagePreviewNotice(available: Boolean, unavailableReason: String): String =
    when {
        available -> "图片通道已就绪。预览不会自动发送，请检查图片后手动发送。"
        authorized && image != NiuLiveCapabilityState.BOUND -> "仅本地预览。$reason"
        authorized -> "仅本地预览。$unavailableReason"
        else -> "仅本地预览。${status.text}。请在「小牛蓝牙连接」内完成授权，再点「图片预览」。关闭连接页会停止会话。"
    }


/** What the BLE screen may show once a live authorized session is published. */
internal data class NiuBleLiveAuthorizationBinding(
    val generation: Long,
    val projection: Boolean,
    val image: Boolean,
    val navigation: Boolean,
    /** Live authorized session current owner for the auxiliary wheel link (no config writes). */
    val wheel: Boolean = false,
)

private const val NIU_LIVE_NO_SDK_REASON =
    "未安装已授权的厂家 SDK 适配器；不会使用离线模拟、手动目标或替代数据。"

/**
 * Main-confined lifecycle for one live authorized connection. It uses the existing auth
 * engine in live mode, validates the bound context and provider liveness before and after
 * every transition, and only attaches capabilities after an explicit live success.
 */
internal class NiuLiveAuthorizationHost(
    private val factoryLookup: () -> NiuAuthorizedSdkFactory? = {
        NiuAuthorizedSdkRegistry.factory()
    },
    private val dispatch: ((() -> Unit) -> Unit) = { it() },
) {
    private var currentState: NiuLiveAuthorizationState = initialState()
    private var engine: NiuVehicleAuthEngine? = null
    private var session: NiuAuthorizedSdkSession? = null
    private var boundFactory: NiuAuthorizedSdkFactory? = null
    private var boundContext: NiuLiveConnectionContext? = null
    private var attached = false
    private var authorizationConfirmed = false
    private var disposed = false

    private var ownedProjection: NiuAuthorizedProjectionEventSource? = null
    private var ownedImage: NiuAuthorizedImageTransport? = null
    private var ownedNavigation: NiuAuthorizedNavigationAdapter? = null
    private var projectionState = NiuLiveCapabilityState.NOT_APPLICABLE
    private var imageState = NiuLiveCapabilityState.NOT_APPLICABLE
    private var navigationState = NiuLiveCapabilityState.NOT_APPLICABLE
    private var imageUnavailableReason: String? = null

    val state: NiuLiveAuthorizationState get() = currentState

    var onStateChanged: ((NiuLiveAuthorizationState) -> Unit)? = null

    // Compose installs the factory after constructing the host. Never reset a live session.
    fun refreshSdkAvailability() {
        if (disposed || engine != null || currentState.status != NiuLiveAuthorizationStatus.NO_SDK) return
        val updated = initialState()
        if (updated.status == NiuLiveAuthorizationStatus.IDLE) {
            currentState = updated
            onStateChanged?.invoke(updated)
        }
    }

    fun start(connection: NiuLiveConnectionContext): Boolean {
        if (disposed || engine != null) return false
        releaseCapabilities()
        closeSession()
        boundFactory = null
        boundContext = null

        if (connection.generation <= 0L ||
            connection.protocolVersion !in setOf(10, 20, 21) ||
            connection.peer.isBlank()
        ) {
            publish(
                NiuLiveAuthorizationStatus.BLOCKED,
                "连接上下文无效；需要已连接、已匹配协议且通知正在监听的会话。",
                context = null,
                snapshot = null,
            )
            return false
        }
        val factory = runCatching { factoryLookup() }.getOrNull()
        if (factory == null) {
            publish(
                NiuLiveAuthorizationStatus.NO_SDK,
                NIU_LIVE_NO_SDK_REASON,
                context = null,
                snapshot = null,
            )
            return false
        }
        val created = runCatching { factory.connect(connection) }.getOrNull()
        if (created == null) {
            publish(
                NiuLiveAuthorizationStatus.UNAVAILABLE,
                "厂家 SDK 未提供匹配的授权会话（可能未载入车辆凭据）；没有离线回退。",
                context = null,
                snapshot = null,
            )
            return false
        }
        if (!created.context.sameAs(connection)) {
            created.closeQuietly()
            publish(
                NiuLiveAuthorizationStatus.UNAVAILABLE,
                "厂家 SDK 返回的连接上下文不匹配（peer、代次或协议版本不同）。",
                context = null,
                snapshot = null,
            )
            return false
        }
        if (!sessionReadyForStart(created, connection)) {
            created.closeQuietly()
            publish(
                NiuLiveAuthorizationStatus.UNAVAILABLE,
                "厂家 SDK 会话既未授权，也未声明可对当前代次开始首次握手。",
                context = null,
                snapshot = null,
            )
            return false
        }

        session = created
        boundFactory = factory
        boundContext = connection
        authorizationConfirmed = runCatching { created.isAuthorized() }.getOrDefault(false)
        val provider = SerializedAuthProvider(created, dispatch) { afterProviderEvent() }
        val authEngine = NiuVehicleAuthEngine(provider)
        engine = authEngine
        authEngine.startAuthorized(connection.generation)
        syncFromEngine()
        return currentState.status == NiuLiveAuthorizationStatus.PENDING ||
            currentState.status == NiuLiveAuthorizationStatus.AUTHORIZED
    }

    /** Bounded virtual-time advance for the auth engine; callers drive this from main. */
    fun tick(millis: Long) {
        if (disposed) return
        val authEngine = engine ?: return
        if (!liveMatches()) {
            expire("车辆授权会话已失效；先前能力已撤销。")
            return
        }
        if (millis > 0L) authEngine.advance(millis)
        syncFromEngine()
        if (engine != null &&
            currentState.status == NiuLiveAuthorizationStatus.AUTHORIZED
        ) {
            if (!liveMatches()) {
                expire("车辆授权会话已失效；先前能力已撤销。")
                return
            }
            revalidateCapabilities(publishState = true)
        }
    }

    /** Re-checks the current BLE context; any loss invalidates and detaches owned abilities. */
    fun onObservedConnection(connection: NiuLiveConnectionContext?) {
        if (disposed || engine == null) return
        val expected = boundContext ?: return
        if (connection == null || !connection.sameAs(expected)) {
            onConnectionLost("蓝牙连接、代次、协议或通知状态已变化；授权结果已作废。")
        }
    }

    fun onConnectionLost(
        reason: String = "蓝牙连接已断开；授权结果已作废。",
    ) {
        if (disposed) return
        if (engine == null && currentState.status != NiuLiveAuthorizationStatus.AUTHORIZED) return
        releaseCapabilities()
        val authEngine = engine
        engine = null
        authEngine?.let { runCatching { it.onDisconnected() } }
        closeSession()
        boundFactory = null
        boundContext = null
        publish(
            NiuLiveAuthorizationStatus.DISCONNECTED,
            reason,
            context = null,
            snapshot = null,
        )
    }

    /** User-triggered stop. It also detaches every capability this host owns. */
    fun stop() {
        if (disposed) return
        val wasActive = engine != null || currentState.status == NiuLiveAuthorizationStatus.AUTHORIZED
        releaseCapabilities()
        val authEngine = engine
        engine = null
        authEngine?.let { runCatching { it.cancel() } }
        closeSession()
        boundFactory = null
        boundContext = null
        publish(
            if (wasActive) NiuLiveAuthorizationStatus.CANCELLED else NiuLiveAuthorizationStatus.IDLE,
            if (wasActive) "已停止车辆授权会话；未保留任何真实能力。" else "车辆授权会话尚未启动。",
            context = null,
            snapshot = null,
        )
    }

    fun dispose() {
        if (disposed) return
        disposed = true
        releaseCapabilities()
        val authEngine = engine
        engine = null
        authEngine?.let { runCatching { it.cancel() } }
        closeSession()
        boundFactory = null
        boundContext = null
        currentState = NiuLiveAuthorizationState(
            status = if (runCatching { factoryLookup() }.getOrNull() == null) {
                NiuLiveAuthorizationStatus.NO_SDK
            } else {
                NiuLiveAuthorizationStatus.IDLE
            },
            context = null,
            snapshot = null,
            reason = "车辆授权会话已释放。",
        )
        onStateChanged = null
    }

    private fun afterProviderEvent() {
        if (disposed || engine == null) return
        // Let the engine classify this exact reply first (a rejection legitimately carries
        // authorized=false), then invalidate any still-active flow whose live session is gone.
        syncFromEngine()
        if (engine != null && !liveMatches()) {
            expire("车辆授权会话已失效；应答已丢弃。")
        }
    }

    private fun syncFromEngine() {
        val authEngine = engine ?: return
        val snapshot = authEngine.snapshot()
        when (val outcome = snapshot.outcome) {
            is NiuVehicleAuthOutcome.LiveAuthorized -> {
                if (!liveMatches()) {
                    expire("车辆授权会话已失效；成功结果已丢弃。")
                    return
                }
                finalizeAuthorized(snapshot)
                return
            }
            is NiuVehicleAuthOutcome.Rejected -> {
                complete(
                    NiuLiveAuthorizationStatus.DENIED,
                    "车辆明确拒绝授权；未绑定任何能力。",
                )
                return
            }
            is NiuVehicleAuthOutcome.TimedOut -> {
                complete(
                    NiuLiveAuthorizationStatus.TIMED_OUT,
                    "车辆授权连续超时；未绑定任何能力。",
                )
                return
            }
            is NiuVehicleAuthOutcome.RetryExhausted -> {
                complete(
                    NiuLiveAuthorizationStatus.RETRY_EXHAUSTED,
                    "车辆授权临时失败耗尽重试；未绑定任何能力。",
                )
                return
            }
            is NiuVehicleAuthOutcome.Cancelled -> {
                complete(
                    NiuLiveAuthorizationStatus.CANCELLED,
                    "车辆授权请求已取消；未绑定任何能力。",
                )
                return
            }
            is NiuVehicleAuthOutcome.Unavailable -> {
                complete(
                    NiuLiveAuthorizationStatus.UNAVAILABLE,
                    "车辆授权不可用：${outcome.reason}",
                )
                return
            }
            is NiuVehicleAuthOutcome.SimulatedAccepted -> {
                complete(
                    NiuLiveAuthorizationStatus.UNAVAILABLE,
                    "已拒绝离线模拟结果；真实会话不接受模拟授权。",
                )
                return
            }
            null -> Unit
        }
        when (snapshot.phase) {
            NiuVehicleAuthPhase.REQUESTING,
            NiuVehicleAuthPhase.WAITING_RETRY -> {
                if (!liveMatches()) {
                    expire("车辆授权会话已失效；未完成请求作废。")
                    return
                }
                publish(
                    NiuLiveAuthorizationStatus.PENDING,
                    "已提交车辆授权请求；等待厂家适配器应答。",
                    context = boundContext,
                    snapshot = snapshot,
                )
            }
            NiuVehicleAuthPhase.IDLE -> {
                publish(
                    NiuLiveAuthorizationStatus.IDLE,
                    "车辆授权会话尚未启动。",
                    snapshot = snapshot,
                )
            }
            NiuVehicleAuthPhase.DISCONNECTED -> {
                complete(
                    NiuLiveAuthorizationStatus.DISCONNECTED,
                    "车辆授权会话已断开；结果已作废。",
                )
            }
            else -> {
                publish(
                    NiuLiveAuthorizationStatus.UNAVAILABLE,
                    "车辆授权状态不可用；未绑定任何能力。",
                    snapshot = snapshot,
                )
            }
        }
    }

    private fun finalizeAuthorized(snapshot: NiuVehicleAuthSnapshot) {
        val current = session ?: run {
            expire("车辆授权会话已失效；成功结果已丢弃。")
            return
        }
        val bound = boundContext ?: run {
            expire("车辆授权会话已失效；成功结果已丢弃。")
            return
        }
        // Independent full-authorization check at the successful response, before any
        // capability or authorized state is published. Readiness alone is never enough.
        if (!liveAuthorized(current, bound)) {
            expire("车辆授权未通过独立校验；成功结果已丢弃。")
            return
        }
        authorizationConfirmed = true
        if (!attached) {
            val capabilities = runCatching { current.capabilities() }
                .getOrNull() ?: NiuAuthorizedSdkCapabilities()
            if (!liveMatches()) {
                expire("车辆授权会话已失效；能力未绑定。")
                return
            }
            attachCapabilities(capabilities)
            attached = true
        }
        revalidateCapabilities(publishState = false)
        if (!liveMatches()) {
            expire("车辆授权会话已失效；成功结果已丢弃。")
            return
        }
        publish(
            NiuLiveAuthorizationStatus.AUTHORIZED,
            authorizedReason(),
            context = boundContext,
            snapshot = snapshot,
            projection = projectionState,
            image = imageState,
            navigation = navigationState,
        )
    }

    private fun authorizedReason(): String {
        if (imageState == NiuLiveCapabilityState.FAILED) {
            return "车辆已授权，蓝牙图片通道已失效。请断开蓝牙，重新连接并授权后再试。"
        }
        if (imageState != NiuLiveCapabilityState.BOUND) {
            imageUnavailableReason?.let { return it }
        }
        val missing = buildList {
            if (projectionState != NiuLiveCapabilityState.BOUND) add("投影")
            if (imageState != NiuLiveCapabilityState.BOUND) add("蓝牙图片")
            if (navigationState != NiuLiveCapabilityState.BOUND) add("导航")
        }
        return if (missing.isEmpty()) {
            "车辆授权会话已建立；仅附加厂家适配器确认的能力。"
        } else {
            "车辆已通过授权，但厂家适配器未提供${missing.joinToString("、")}能力；相关功能保持不可用。"
        }
    }

    private fun attachCapabilities(capabilities: NiuAuthorizedSdkCapabilities) {
        projectionState = NiuLiveCapabilityState.NOT_APPLICABLE
        imageState = NiuLiveCapabilityState.NOT_APPLICABLE
        navigationState = NiuLiveCapabilityState.NOT_APPLICABLE
        val bound = boundContext ?: return
        val current = session ?: return
        if (!liveAuthorized(current, bound)) return

        val projection = capabilities.projection ?: capabilities.hotspot?.let(::NiuHotspotAdapter)
        projectionState = when {
            projection == null -> NiuLiveCapabilityState.MISSING
            !projectionCandidateMatches(projection, bound) -> NiuLiveCapabilityState.FAILED
            !NiuAuthorizedIntegration.registerAuthorizedProjectionSourceIfEmpty(projection) ->
                NiuLiveCapabilityState.BLOCKED
            else -> {
                ownedProjection = projection
                if (projectionBoundValid(projection, bound)) {
                    NiuLiveCapabilityState.BOUND
                } else {
                    releaseProjection()
                    NiuLiveCapabilityState.FAILED
                }
            }
        }

        val image = capabilities.imageTransport
        imageUnavailableReason = capabilities.imageUnavailableReason
        imageState = when {
            image == null && capabilities.imageBlocked -> NiuLiveCapabilityState.BLOCKED
            image == null -> NiuLiveCapabilityState.MISSING
            !imageCandidateMatches(image, bound) -> {
                runCatching { image.stop() }
                NiuLiveCapabilityState.FAILED
            }
            !NiuAuthorizedIntegration.attachImageTransportIfEmpty(image) -> {
                // A failed attach never takes ownership of the existing or candidate adapter.
                if (NiuAuthorizedIntegration.boundImageTransport() !== image) {
                    runCatching { image.stop() }
                }
                NiuLiveCapabilityState.BLOCKED
            }
            else -> {
                ownedImage = image
                if (imageBoundValid(image, bound)) {
                    imageUnavailableReason = null
                    NiuLiveCapabilityState.BOUND
                } else {
                    releaseImage()
                    NiuLiveCapabilityState.FAILED
                }
            }
        }

        val navigation = capabilities.navigationAdapter
        navigationState = when {
            navigation == null -> NiuLiveCapabilityState.MISSING
            !navigationCandidateMatches(navigation, bound) -> NiuLiveCapabilityState.FAILED
            !NiuAuthorizedIntegration.attachNavigationAdapterIfEmpty(navigation) ->
                NiuLiveCapabilityState.BLOCKED
            else -> {
                ownedNavigation = navigation
                if (navigationBoundValid(navigation, bound)) {
                    NiuLiveCapabilityState.BOUND
                } else {
                    releaseNavigation()
                    NiuLiveCapabilityState.FAILED
                }
            }
        }
    }

    /** Rechecks every bound capability at use/tick time and removes any that became stale. */
    private fun revalidateCapabilities(publishState: Boolean) {
        val bound = boundContext ?: return
        var changed = false
        ownedProjection?.let {
            if (!projectionBoundValid(it, bound)) {
                releaseProjection()
                projectionState = NiuLiveCapabilityState.FAILED
                changed = true
            } else {
                projectionState = NiuLiveCapabilityState.BOUND
            }
        }
        ownedImage?.let {
            if (!imageBoundValid(it, bound)) {
                releaseImage()
                imageState = NiuLiveCapabilityState.FAILED
                changed = true
            } else {
                imageState = NiuLiveCapabilityState.BOUND
            }
        }
        ownedNavigation?.let {
            if (!navigationBoundValid(it, bound)) {
                releaseNavigation()
                navigationState = NiuLiveCapabilityState.FAILED
                changed = true
            } else {
                navigationState = NiuLiveCapabilityState.BOUND
            }
        }
        if (changed && publishState &&
            currentState.status == NiuLiveAuthorizationStatus.AUTHORIZED
        ) {
            publish(
                NiuLiveAuthorizationStatus.AUTHORIZED,
                authorizedReason() + "已撤销失效或代次不匹配的能力。",
                context = boundContext,
                projection = projectionState,
                image = imageState,
                navigation = navigationState,
            )
        }
    }

    private fun projectionCandidateMatches(
        projection: NiuAuthorizedProjectionEventSource,
        bound: NiuLiveConnectionContext,
    ): Boolean = runCatching { projection.isAuthorized() }.getOrDefault(false) &&
        runCatching { projection.activeGeneration() }.getOrDefault(-1L) == bound.generation

    private fun projectionBoundValid(
        projection: NiuAuthorizedProjectionEventSource,
        bound: NiuLiveConnectionContext,
    ): Boolean = projectionCandidateMatches(projection, bound) &&
        NiuAuthorizedIntegration.boundProjectionSource() === projection &&
        NiuAuthorizedIntegration.projectionAvailability().available

    private fun imageCandidateMatches(
        image: NiuAuthorizedImageTransport,
        bound: NiuLiveConnectionContext,
    ): Boolean {
        if (!runCatching { image.isReady() }.getOrDefault(false)) return false
        val fileSession = runCatching { image.session() }.getOrNull() ?: return false
        return (fileSession.ready || fileSession.isExitingNavigation) &&
            fileSession.connectionId == bound.generation &&
            fileSession.protocolVersion == bound.protocolVersion
    }

    private fun imageBoundValid(
        image: NiuAuthorizedImageTransport,
        bound: NiuLiveConnectionContext,
    ): Boolean {
        if (!imageCandidateMatches(image, bound)) return false
        if (NiuAuthorizedIntegration.boundImageTransport() !== image) return false
        val availability = NiuAuthorizedIntegration.imageAvailability()
        val availableSession = availability.session ?: return false
        return availability.available &&
            (availableSession.ready || availableSession.isExitingNavigation) &&
            availableSession.connectionId == bound.generation &&
            availableSession.protocolVersion == bound.protocolVersion
    }

    private fun navigationCandidateMatches(
        navigation: NiuAuthorizedNavigationAdapter,
        bound: NiuLiveConnectionContext,
    ): Boolean = runCatching { navigation.isReady() }.getOrDefault(false) &&
        runCatching { navigation.generation() }.getOrDefault(-1L) == bound.generation

    private fun navigationBoundValid(
        navigation: NiuAuthorizedNavigationAdapter,
        bound: NiuLiveConnectionContext,
    ): Boolean = navigationCandidateMatches(navigation, bound) &&
        NiuAuthorizedIntegration.boundNavigationAdapter() === navigation &&
        NiuAuthorizedIntegration.navigationAvailability().available

    private fun releaseProjection() {
        ownedProjection?.let {
            runCatching { NiuAuthorizedIntegration.unregisterAuthorizedProjectionSource(it) }
        }
        ownedProjection = null
    }

    private fun releaseImage() {
        ownedImage?.let {
            runCatching { NiuAuthorizedIntegration.detachImageTransport(it) }
            runCatching { it.stop() }
        }
        ownedImage = null
        imageUnavailableReason = null
    }

    private fun releaseNavigation() {
        ownedNavigation?.let {
            runCatching { NiuAuthorizedIntegration.detachNavigationAdapter(it) }
        }
        ownedNavigation = null
    }

    private fun releaseCapabilities() {
        releaseProjection()
        releaseImage()
        releaseNavigation()
        attached = false
        authorizationConfirmed = false
        projectionState = NiuLiveCapabilityState.NOT_APPLICABLE
        imageState = NiuLiveCapabilityState.NOT_APPLICABLE
        navigationState = NiuLiveCapabilityState.NOT_APPLICABLE
        imageUnavailableReason = null
    }

    private fun liveMatches(): Boolean {
        val current = session ?: return false
        val bound = boundContext ?: return false
        val factory = boundFactory ?: return false
        val installed = runCatching { factoryLookup() }.getOrNull()
        if (installed !== factory) return false
        return if (authorizationConfirmed) {
            liveAuthorized(current, bound)
        } else {
            livePending(current, bound)
        }
    }

    /** Same-generation session that has explicitly started (or can still start) its handshake. */
    private fun livePending(
        candidate: NiuAuthorizedSdkSession,
        connection: NiuLiveConnectionContext,
    ): Boolean = candidate.context.sameAs(connection) &&
        candidate.canStartLiveHandshake(connection.generation)

    /** Full independent authorization; readiness alone never satisfies this check. */
    private fun liveAuthorized(
        candidate: NiuAuthorizedSdkSession,
        connection: NiuLiveConnectionContext,
    ): Boolean = candidate.context.sameAs(connection) &&
        candidate.fullyAuthorizedFor(connection.generation)

    private fun sessionReadyForStart(
        candidate: NiuAuthorizedSdkSession,
        connection: NiuLiveConnectionContext,
    ): Boolean = candidate.context.sameAs(connection) &&
        candidate.canStartLiveHandshake(connection.generation)

    private fun complete(
        status: NiuLiveAuthorizationStatus,
        reason: String,
    ) {
        releaseCapabilities()
        engine = null
        closeSession()
        boundFactory = null
        boundContext = null
        publish(
            status,
            reason,
            context = null,
            snapshot = null,
        )
    }

    private fun expire(reason: String) {
        releaseCapabilities()
        val authEngine = engine
        engine = null
        authEngine?.let { runCatching { it.onDisconnected() } }
        closeSession()
        boundFactory = null
        boundContext = null
        publish(
            NiuLiveAuthorizationStatus.EXPIRED,
            reason,
            context = null,
            snapshot = null,
        )
    }

    private fun closeSession() {
        val current = session ?: return
        session = null
        current.closeQuietly()
    }

    private fun publish(
        status: NiuLiveAuthorizationStatus,
        reason: String,
        context: NiuLiveConnectionContext? = currentState.context,
        snapshot: NiuVehicleAuthSnapshot? = currentState.snapshot,
        projection: NiuLiveCapabilityState = if (status == NiuLiveAuthorizationStatus.AUTHORIZED) {
            currentState.projection
        } else {
            NiuLiveCapabilityState.NOT_APPLICABLE
        },
        image: NiuLiveCapabilityState = if (status == NiuLiveAuthorizationStatus.AUTHORIZED) {
            currentState.image
        } else {
            NiuLiveCapabilityState.NOT_APPLICABLE
        },
        navigation: NiuLiveCapabilityState = if (status == NiuLiveAuthorizationStatus.AUTHORIZED) {
            currentState.navigation
        } else {
            NiuLiveCapabilityState.NOT_APPLICABLE
        },
    ) {
        val next = NiuLiveAuthorizationState(
            status = status,
            context = context,
            snapshot = snapshot,
            projection = projection,
            image = image,
            navigation = navigation,
            reason = reason,
        )
        if (next == currentState) return
        currentState = next
        onStateChanged?.invoke(next)
    }

    private fun initialState(): NiuLiveAuthorizationState {
        val installed = runCatching { factoryLookup() }.getOrNull() != null
        return if (installed) {
            NiuLiveAuthorizationState(
                status = NiuLiveAuthorizationStatus.IDLE,
                reason = "已安装厂家 SDK 适配器；需要用户显式启动。",
            )
        } else {
            NiuLiveAuthorizationState(
                status = NiuLiveAuthorizationStatus.NO_SDK,
                reason = NIU_LIVE_NO_SDK_REASON,
            )
        }
    }
}

private class SerializedAuthProvider(
    private val delegate: NiuVehicleAuthProvider,
    private val dispatch: ((() -> Unit) -> Unit),
    private val onEvent: () -> Unit,
) : NiuVehicleAuthProvider, NiuVehicleAuthReadiness {
    override fun isAuthorized(): Boolean = delegate.isAuthorized()

    override fun generation(): Long = delegate.generation()

    override fun readyToAuthenticate(generation: Long): Boolean =
        (delegate as? NiuVehicleAuthReadiness)
            ?.let { runCatching { it.readyToAuthenticate(generation) }.getOrDefault(false) }
            ?: false

    override fun submit(
        request: NiuVehicleAuthRequest,
        onResponse: (NiuVehicleAuthResponse) -> Unit,
    ): Boolean = delegate.submit(request) { response ->
        dispatch {
            onResponse(response)
            onEvent()
        }
    }

    override fun cancel(request: NiuVehicleAuthRequest) = delegate.cancel(request)
}

private fun NiuAuthorizedSdkSession.closeQuietly() {
    runCatching { close() }
}
