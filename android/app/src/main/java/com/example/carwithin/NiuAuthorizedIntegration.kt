package com.example.carwithin

/**
 * Narrow in-process seam for a future vehicle-authorized adapter.
 *
 * This repository deliberately ships no implementation and no handshake. External project
 * code may inject a wheel session and an image transport; both are gated on readiness and
 * are cleared on stop. No raw GATT write, packet construction or invented session exists
 * here. The transport must expose the existing semantic [NiuBleFileSession] so the normal
 * ACK/missing-chunk sender and channel are reused.
 */
internal interface NiuAuthorizedImageTransport {
    fun isReady(): Boolean

    /** Returns the live semantic file session, or null when none is available. */
    fun session(): NiuBleFileSession?

    fun stop()
}

internal data class NiuImageTransportAvailability(
    val available: Boolean,
    val session: NiuBleFileSession? = null,
    val reason: String,
)

/**
 * Authorized navigation adapter. The local tester must not use this with a user-selected
 * family: [family] and [supportsExtended] are the live session's own capability.
 */
internal interface NiuAuthorizedNavigationAdapter {
    fun isReady(): Boolean
    fun family(): NiuNavigationFamily
    fun supportsExtended(): Boolean
    fun generation(): Long

    /**
     * Returns true only when the adapter accepted the validated payload. The callback is
     * invoked exactly once with the explicit vehicle acknowledgement (or timeout/failure).
     */
    fun submit(preview: NiuNavigationPreview, acknowledged: (Boolean) -> Unit): Boolean
    fun stop()
}

internal data class NiuNavigationAdapterAvailability(
    val available: Boolean,
    val family: NiuNavigationFamily? = null,
    val extended: Boolean = false,
    val reason: String,
)

/** Read-only decoded db_wifi_projection_info source; no pairing or raw GATT access. */
internal interface NiuAuthorizedVehicleProjectionSession {
    fun isReady(): Boolean

    /** The adapter's active connection generation, checked before and after a query. */
    fun generation(): Long

    /** Bounded synchronous query; implementations must honor the timeout and return null. */
    fun queryProjectionInfo(timeoutMillis: Long): NiuVehicleProjectionInfo?

    fun stop()
}

internal data class NiuProjectionSessionAvailability(
    val available: Boolean,
    val session: NiuAuthorizedVehicleProjectionSession? = null,
    val reason: String,
)

internal enum class NiuProjectionSessionState(val text: String) {
    MISSING_PROVIDER("未绑定已授权的投影事件源"),
    DISCONNECTED("车辆会话已断开或读取无效"),
    BUSY("车辆导航忙，暂不允许读取"),
    /** Vehicle returned a structurally valid explicit abnormal/refusal business reply. */
    REJECTED("车辆明确拒绝投影请求"),
    WAITING_NETWORK("等待车辆热点连接"),
    NETWORK_FAILED("仪表入网失败，请检查热点名称与密码。"),
    WAITING_TCP("等待车辆 TCP 投影就绪"),
    USABLE("投影地址可用"),
}

/**
 * Read-only coordinator for one injected authorized provider. It binds to the provider
 * identity and positive generation captured at registration, rejects stale callbacks and
 * never invents authorization. Only an explicit idle/allowed navigation reply, a connected
 * hotspot, a provider-confirmed TCP readiness and a successfully decoded status may produce
 * a typed address snapshot.
 */
internal class NiuProjectionSessionCoordinator(
    private val provider: NiuAuthorizedProjectionEventSource,
    private val boundGeneration: Long,
) : NiuAuthorizedVehicleProjectionSession {
    @Volatile
    var state: NiuProjectionSessionState = NiuProjectionSessionState.DISCONNECTED
        private set
    /** Fixed explicit status code (for example BLE business status 09) from the latest read. */
    @Volatile
    var lastStatusCode: Int? = null
        private set
    @Volatile
    var phoneStatusSummary: String? = null
        private set
    @Volatile
    private var stopped = false

    override fun isReady(): Boolean {
        if (stopped) return false
        val authorized = runCatching { provider.isAuthorized() }.getOrDefault(false)
        val generation = runCatching { provider.activeGeneration() }.getOrDefault(-1L)
        return authorized && generation == boundGeneration
    }

    val networkSetup: NiuAuthorizedNetworkSetup?
        get() = if (isReady()) provider as? NiuAuthorizedNetworkSetup else null

    override fun generation(): Long = if (boundGeneration > 0L) boundGeneration else -1L

    override fun queryProjectionInfo(timeoutMillis: Long): NiuVehicleProjectionInfo? =
        queryProjectionInfoWith(timeoutMillis) { timeout ->
            provider.requestProjectionStatus(timeout)
        }

    /**
     * Legacy v20 phone-hotspot channels such as NXT Hyper may report only the IPv4 tag
     * without TCP/hotspot tags. Only the phone setup path may turn that into a route-checked
     * TCP candidate; ordinary reads keep the strict decoder.
     */
    fun queryProjectionInfoAllowMissingPhoneTcp(timeoutMillis: Long): NiuVehicleProjectionInfo? =
        queryProjectionInfoWith(timeoutMillis, allowMissingPhoneTcp = true) { timeout ->
            provider.requestProjectionStatus(timeout)
        }

    /** FX attempt polling uses only the attempt token and the fixed v21 projection query. */
    fun queryFxProjectionInfo(token: Long, timeoutMillis: Long, allowMissingPhoneTcp: Boolean = false): NiuVehicleProjectionInfo? {
        if (token <= 0L) return null
        val fxSource = provider as? NiuHotspotAdapter ?: return null
        return queryProjectionInfoWith(timeoutMillis, allowMissingPhoneTcp) { timeout ->
            fxSource.pollFxPhoneStatus(token, timeout)
        }
    }

    private fun queryProjectionInfoWith(
        timeoutMillis: Long,
        allowMissingPhoneTcp: Boolean = false,
        readStatus: (Long) -> NiuAuthorizedProjectionStatusReply?,
    ): NiuVehicleProjectionInfo? {
        phoneStatusSummary = null
        lastStatusCode = null
        val authorizedBefore = runCatching { provider.isAuthorized() }.getOrDefault(false)
        val generationBefore = runCatching { provider.activeGeneration() }.getOrDefault(-1L)
        if (stopped || !authorizedBefore || generationBefore != boundGeneration) {
            state = NiuProjectionSessionState.DISCONNECTED
            return null
        }
        val reply = runCatching { readStatus(timeoutMillis) }.getOrNull()
            ?: run {
                state = NiuProjectionSessionState.DISCONNECTED
                return null
            }
        val authorizedAfter = runCatching { provider.isAuthorized() }.getOrDefault(false)
        val generationAfter = runCatching { provider.activeGeneration() }.getOrDefault(-1L)
        if (stopped || reply.generation != boundGeneration ||
            generationAfter != boundGeneration ||
            !authorizedAfter
        ) {
            state = NiuProjectionSessionState.DISCONNECTED
            return null
        }
        if (reply.navigation != NiuProjectionNavigationReply.ALLOWED_IDLE) {
            lastStatusCode = reply.statusCode
            state = when (reply.navigation) {
                NiuProjectionNavigationReply.BUSY -> NiuProjectionSessionState.BUSY
                NiuProjectionNavigationReply.REJECTED -> NiuProjectionSessionState.REJECTED
                else -> NiuProjectionSessionState.DISCONNECTED
            }
            return null
        }
        var progress = NiuVehicleHotspotState.UNKNOWN
        val result = niuDecodeProjectionStatus(niuStatusField(reply.data) ?: reply.data,
            allowMissingPhoneTcp = allowMissingPhoneTcp) { progress = it }
        if (allowMissingPhoneTcp) {
            phoneStatusSummary = when (result) {
                is NiuProjectionStatusDecode.Invalid -> result.reason
                is NiuProjectionStatusDecode.Decoded -> with(result.snapshot) {
                    val ip = if (serverAddress.value == 0) "未分配" else "已返回"
                    "热点=${hotspotState.title}，TCP=${tcpRawStatus ?: "未上报"}，IPv4=$ip"
                }
            }
        }
        if (progress == NiuVehicleHotspotState.FAILED) {
            state = NiuProjectionSessionState.NETWORK_FAILED
            return null
        }
        val decoded = when (result) {
            is NiuProjectionStatusDecode.Decoded -> result.snapshot
            is NiuProjectionStatusDecode.Invalid -> {
                state = when (progress) {
                    NiuVehicleHotspotState.CONNECTED -> NiuProjectionSessionState.WAITING_TCP
                    NiuVehicleHotspotState.DISCONNECTED, NiuVehicleHotspotState.CONNECTING ->
                        NiuProjectionSessionState.WAITING_NETWORK
                    else -> NiuProjectionSessionState.DISCONNECTED
                }
                return null
            }
        }
        if (!allowMissingPhoneTcp && decoded.hotspotState != NiuVehicleHotspotState.CONNECTED) {
            state = NiuProjectionSessionState.WAITING_NETWORK
            return null
        }
        val tcpReady = decoded.hotspotState == NiuVehicleHotspotState.CONNECTED &&
            decoded.tcpRawStatus?.let { runCatching { provider.isTcpReady(it) }.getOrDefault(false) } == true
        val candidate = allowMissingPhoneTcp && !tcpReady
        if (!tcpReady && !candidate) {
            state = NiuProjectionSessionState.WAITING_TCP
            return null
        }
        if (stopped || runCatching { provider.activeGeneration() }.getOrDefault(-1L) != boundGeneration ||
            !runCatching { provider.isAuthorized() }.getOrDefault(false)
        ) {
            state = NiuProjectionSessionState.DISCONNECTED
            return null
        }
        state = NiuProjectionSessionState.USABLE
        return NiuVehicleProjectionInfo(
            serverAddress = decoded.serverAddress,
            hotspotState = decoded.hotspotState,
            tcpReady = tcpReady,
            phoneTcpCandidate = candidate,
        )
    }

    override fun stop() {
        stopped = true
        lastStatusCode = null
        state = NiuProjectionSessionState.DISCONNECTED
    }
}

/**
 * Pure decision table for the NX direct P2P launch BLE occupancy/readiness check.
 * It never constructs a write command or password; only read-only status results are used.
 * Occupancy/explicit refusal blocks launch; missing/unverified BLE keeps the manually
 * connected network usable with a clear unverified notice.
 */
internal enum class NiuBleGateOutcomeKind { READY, UNVERIFIED, BLOCKED, CANCELLED }

internal data class NiuBleGateOutcome(
    val kind: NiuBleGateOutcomeKind,
    val message: String,
) {
    val blocksLaunch: Boolean get() = kind == NiuBleGateOutcomeKind.BLOCKED || kind == NiuBleGateOutcomeKind.CANCELLED
    val verified: Boolean get() = kind == NiuBleGateOutcomeKind.READY
}

internal fun niuBleGateOutcome(
    sessionAuthorized: Boolean,
    notificationsAvailable: Boolean,
    vehicleMatches: Boolean,
    sessionReady: Boolean,
    state: NiuProjectionSessionState?,
    statusCode: Int?,
): NiuBleGateOutcome {
    if (!sessionAuthorized || !sessionReady) {
        return NiuBleGateOutcome(
            NiuBleGateOutcomeKind.UNVERIFIED,
            "未检测到已授权且可用的车辆蓝牙会话，BLE 通道占用未核验；继续使用手动已连接网络。",
        )
    }
    if (!notificationsAvailable) {
        return NiuBleGateOutcome(
            NiuBleGateOutcomeKind.UNVERIFIED,
            "车辆蓝牙通知不可用，BLE 通道占用未核验；继续使用手动已连接网络。",
        )
    }
    if (!vehicleMatches) {
        return NiuBleGateOutcome(
            NiuBleGateOutcomeKind.CANCELLED,
            "已授权蓝牙会话与当前车辆、凭据或蓝牙预设不一致，已取消启动；未使用该会话核验。",
        )
    }
    return when (state) {
        NiuProjectionSessionState.BUSY -> when (statusCode) {
            9 -> NiuBleGateOutcome(
                NiuBleGateOutcomeKind.BLOCKED,
                "车辆蓝牙报告 Wi-Fi 通道被其它设备占用（BLE 业务状态 09，不是 TCP 05/09 握手/心跳）；已阻止启动，请断开其它投屏后手动重试。",
            )
            6 -> NiuBleGateOutcome(
                NiuBleGateOutcomeKind.BLOCKED,
                "车辆蓝牙报告蓝牙通道被占用（BLE 业务状态 06，不是 TCP 05/09）；已阻止启动，请结束其它蓝牙连接后手动重试。",
            )
            else -> NiuBleGateOutcome(
                NiuBleGateOutcomeKind.BLOCKED,
                "车辆导航或投屏通道正忙（BLE 只读查询结果，非 TCP 05/09）；已阻止启动，请停止其它投屏后手动重试。",
            )
        }
        NiuProjectionSessionState.REJECTED -> NiuBleGateOutcome(
            NiuBleGateOutcomeKind.BLOCKED,
            "车辆蓝牙对只读占用查询返回明确拒绝/异常回执" +
                (statusCode?.let { "（BLE 业务状态 ${it.toString().padStart(2, '0')}）" } ?: "") +
                "；已阻止启动，未自动重试，请核对车辆状态后手动重试。",
        )
        NiuProjectionSessionState.NETWORK_FAILED -> NiuBleGateOutcome(
            NiuBleGateOutcomeKind.UNVERIFIED,
            "车辆蓝牙仅报告历史入网失败/等待状态（不是本次占用或明确拒绝），占用未核验；继续使用手动已连接网络。",
        )
        NiuProjectionSessionState.USABLE -> NiuBleGateOutcome(
            NiuBleGateOutcomeKind.READY,
            "BLE 只读占用/服务就绪核验通过：车辆空闲且 TCP 服务就绪；未请求切换网络，未发送密码。",
        )
        else -> NiuBleGateOutcome(
            NiuBleGateOutcomeKind.UNVERIFIED,
            "蓝牙只读查询未取得已验证的占用/服务就绪结果（未确认占用，也未确认拒绝），未核验；继续使用手动已连接网络。",
        )
    }
}

internal object NiuAuthorizedIntegration {
    private val lock = Any()
    private var wheelSink: NiuWheelCommandSink? = null
    private var wheelSession: NiuAuthorizedWheelSession? = null
    private var imageTransport: NiuAuthorizedImageTransport? = null
    private var navigationAdapter: NiuAuthorizedNavigationAdapter? = null
    private var projectionSession: NiuAuthorizedVehicleProjectionSession? = null
    private var projectionProvider: NiuAuthorizedProjectionEventSource? = null
    private var projectionCoordinator: NiuProjectionSessionCoordinator? = null

    fun attachWheelSink(sink: NiuWheelCommandSink) {
        synchronized(lock) {
            wheelSink = sink
            wheelSession?.let(sink::bindSession)
        }
    }

    fun detachWheelSink(sink: NiuWheelCommandSink) {
        synchronized(lock) {
            if (wheelSink === sink) wheelSink = null
        }
    }

    fun bindWheelSession(session: NiuAuthorizedWheelSession) {
        synchronized(lock) {
            wheelSession = session
            wheelSink?.bindSession(session)
        }
    }

    fun unbindWheelSession() {
        synchronized(lock) {
            wheelSession = null
            wheelSink?.unbindSession()
        }
    }

    /** Typed delivery for an adapter that already decoded db_app_cmd in DB_PNG_V3/V4. */
    fun deliverWheelCommand(rawDbAppCmd: Int): NiuWheelResult {
        val sink = synchronized(lock) { wheelSink }
            ?: return NiuWheelResult(
                NiuWheelOutcome.NOT_BOUND,
                message = "未绑定车辆业务会话，未旋转",
            )
        return sink.submit(rawDbAppCmd)
    }

    fun attachImageTransport(transport: NiuAuthorizedImageTransport) {
        synchronized(lock) { imageTransport = transport }
    }

    fun detachImageTransport(transport: NiuAuthorizedImageTransport) {
        synchronized(lock) {
            if (imageTransport === transport) imageTransport = null
        }
    }

    /** Ownership probe used by the live host so it never silently replaces a foreign binding. */
    internal fun hasImageTransport(): Boolean = synchronized(lock) { imageTransport != null }

    /** Atomic attach-if-empty so a live host cannot replace another session's transport. */
    internal fun attachImageTransportIfEmpty(transport: NiuAuthorizedImageTransport): Boolean =
        synchronized(lock) {
            if (imageTransport != null) return@synchronized false
            imageTransport = transport
            true
        }

    internal fun boundImageTransport(): NiuAuthorizedImageTransport? =
        synchronized(lock) { imageTransport }

    /** Clear unavailable reasons instead of letting the UI claim a transfer is possible. */
    fun imageAvailability(): NiuImageTransportAvailability {
        val transport = synchronized(lock) { imageTransport }
            ?: return NiuImageTransportAvailability(
                available = false,
                reason = "未绑定已授权图片适配器（无车辆授权会话）。",
            )
        val ready = runCatching { transport.isReady() }.getOrDefault(false)
        if (!ready) {
            return NiuImageTransportAvailability(
                available = false,
                reason = "已授权图片适配器未就绪。",
            )
        }
        val session = runCatching { transport.session() }.getOrNull()
            ?: return NiuImageTransportAvailability(
                available = false,
                reason = "已授权适配器未提供文件会话。",
            )
        if (!session.ready) {
            return NiuImageTransportAvailability(
                available = false,
                session = session,
                reason = "文件会话尚未就绪（连接已断开或未完成授权）。",
            )
        }
        if (session.mtu !in 23..517) {
            return NiuImageTransportAvailability(
                available = false,
                session = session,
                reason = "文件会话的任务 MTU 无效（${session.mtu}）。",
            )
        }
        if (session.protocolVersion !in setOf(10, 20, 21)) {
            return NiuImageTransportAvailability(
                available = false,
                session = session,
                reason = "文件会话的协议版本无效（${session.protocolVersion}）。",
            )
        }
        return NiuImageTransportAvailability(available = true, session = session, reason = "已绑定并就绪。")
    }

    fun stopImageTransport() {
        val transport = synchronized(lock) { imageTransport } ?: return
        runCatching { transport.stop() }
    }

    fun attachNavigationAdapter(adapter: NiuAuthorizedNavigationAdapter) {
        synchronized(lock) { navigationAdapter = adapter }
    }

    fun detachNavigationAdapter(adapter: NiuAuthorizedNavigationAdapter) {
        synchronized(lock) {
            if (navigationAdapter === adapter) navigationAdapter = null
        }
    }

    /** Ownership probe used by the live host so it never silently replaces a foreign binding. */
    internal fun hasNavigationAdapter(): Boolean = synchronized(lock) { navigationAdapter != null }

    /** Atomic attach-if-empty so a live host cannot replace another session's adapter. */
    internal fun attachNavigationAdapterIfEmpty(adapter: NiuAuthorizedNavigationAdapter): Boolean =
        synchronized(lock) {
            if (navigationAdapter != null) return@synchronized false
            navigationAdapter = adapter
            true
        }

    internal fun boundNavigationAdapter(): NiuAuthorizedNavigationAdapter? =
        synchronized(lock) { navigationAdapter }

    fun navigationAvailability(): NiuNavigationAdapterAvailability {
        val adapter = synchronized(lock) { navigationAdapter }
            ?: return NiuNavigationAdapterAvailability(
                available = false,
                reason = "未绑定已授权导航适配器（无车辆业务会话）。",
            )
        val ready = runCatching { adapter.isReady() }.getOrDefault(false)
        if (!ready) {
            return NiuNavigationAdapterAvailability(
                available = false,
                reason = "已授权导航适配器未就绪。",
            )
        }
        val family = runCatching { adapter.family() }.getOrNull()
            ?: return NiuNavigationAdapterAvailability(
                available = false,
                reason = "适配器未提供导航字段族。",
            )
        val extended = runCatching { adapter.supportsExtended() }.getOrDefault(false)
        return NiuNavigationAdapterAvailability(
            available = true,
            family = family,
            extended = extended,
            reason = "已绑定会话：${family.title} · ${if (extended) "完整" else "精简"}字段",
        )
    }

    fun submitNavigation(
        preview: NiuNavigationPreview,
        onAcknowledged: (Boolean) -> Unit = {},
    ): Boolean {
        val adapter = synchronized(lock) { navigationAdapter } ?: return false
        if (!runCatching { adapter.isReady() }.getOrDefault(false)) return false
        if (runCatching { adapter.family() }.getOrNull() != preview.family) return false
        val generation = runCatching { adapter.generation() }.getOrDefault(-1L)
        if (generation <= 0L) return false
        val delivered = java.util.concurrent.atomic.AtomicBoolean(false)
        val accepted = runCatching {
            adapter.submit(preview) { acknowledged ->
                if (delivered.compareAndSet(false, true)) {
                    val stillCurrent = synchronized(lock) { navigationAdapter === adapter }
                    val currentGeneration = runCatching { adapter.generation() }.getOrDefault(-2L)
                    onAcknowledged(acknowledged && stillCurrent && currentGeneration == generation)
                }
            }
        }.getOrDefault(false)
        if (!accepted) delivered.set(true)
        return accepted
    }

    fun stopNavigationAdapter() {
        val adapter = synchronized(lock) { navigationAdapter } ?: return
        runCatching { adapter.stop() }
    }

    fun attachProjectionSession(session: NiuAuthorizedVehicleProjectionSession) {
        synchronized(lock) {
            projectionSession = session
            projectionProvider = null
            projectionCoordinator = null
        }
    }

    fun detachProjectionSession(session: NiuAuthorizedVehicleProjectionSession) {
        synchronized(lock) {
            if (projectionSession === session) {
                projectionSession = null
                projectionProvider = null
                projectionCoordinator = null
            }
        }
    }

    /**
     * Opt-in production registration for an independently authorized read-only provider.
     * Registration fails closed without authorization or a positive active generation.
     */
    fun registerAuthorizedProjectionSource(
        provider: NiuAuthorizedProjectionEventSource,
    ): Boolean = synchronized(lock) {
        val authorized = runCatching { provider.isAuthorized() }.getOrDefault(false)
        val generation = runCatching { provider.activeGeneration() }.getOrDefault(-1L)
        if (!authorized || generation <= 0L) return@synchronized false
        val coordinator = NiuProjectionSessionCoordinator(provider, generation)
        projectionSession?.stop()
        projectionProvider = provider
        projectionCoordinator = coordinator
        projectionSession = coordinator
        true
    }

    fun unregisterAuthorizedProjectionSource(provider: NiuAuthorizedProjectionEventSource) {
        synchronized(lock) {
            if (projectionProvider !== provider) return@synchronized
            projectionCoordinator?.stop()
            projectionCoordinator = null
            projectionProvider = null
            projectionSession = null
        }
    }

    /** Atomic register-if-empty for the live host; a foreign provider is never replaced. */
    internal fun registerAuthorizedProjectionSourceIfEmpty(
        provider: NiuAuthorizedProjectionEventSource,
    ): Boolean = synchronized(lock) {
        if (hasProjectionSource()) return@synchronized false
        val authorized = runCatching { provider.isAuthorized() }.getOrDefault(false)
        val generation = runCatching { provider.activeGeneration() }.getOrDefault(-1L)
        if (!authorized || generation <= 0L) return@synchronized false
        val coordinator = NiuProjectionSessionCoordinator(provider, generation)
        projectionProvider = provider
        projectionCoordinator = coordinator
        projectionSession = coordinator
        true
    }

    internal fun boundProjectionSource(): NiuAuthorizedProjectionEventSource? =
        synchronized(lock) { projectionProvider }

    /** Clear read-only state for UI/tests without exposing provider data. */
    fun projectionSourceState(): NiuProjectionSessionState {
        val coordinator = synchronized(lock) { projectionCoordinator }
        if (coordinator != null) return coordinator.state
        return if (synchronized(lock) { projectionSession } == null) {
            NiuProjectionSessionState.MISSING_PROVIDER
        } else {
            NiuProjectionSessionState.DISCONNECTED
        }
    }

    /** Ownership probe used by the live host so it never silently replaces a foreign session. */
    internal fun hasProjectionSource(): Boolean = synchronized(lock) {
        projectionSession != null || projectionProvider != null || projectionCoordinator != null
    }

    fun projectionAvailability(): NiuProjectionSessionAvailability {
        val session = synchronized(lock) { projectionSession }
            ?: return NiuProjectionSessionAvailability(
                available = false,
                reason = "未绑定车辆蓝牙会话，无法读取仪表地址；请手动填写或先在官方 App 连接车辆。",
            )
        val ready = runCatching { session.isReady() }.getOrDefault(false)
        if (!ready) {
            return NiuProjectionSessionAvailability(
                available = false,
                session = session,
                reason = "车辆蓝牙会话尚未就绪，无法读取仪表地址。",
            )
        }
        return NiuProjectionSessionAvailability(
            available = true,
            session = session,
            reason = "车辆蓝牙会话已就绪，可读取投影信息。",
        )
    }

    fun stopProjectionSession() {
        val session = synchronized(lock) { projectionSession } ?: return
        runCatching { session.stop() }
    }
}

/**
 * Single-flight launch gate for the NX direct BLE preflight. A token is cancelled when
 * the user stops/disconnects/changes context; a late read callback can never launch after
 * cancellation or a newer attempt. It adds no BLE write of its own.
 */
internal data class NiuBleGateTicket(
    val token: Long,
    val identity: String,
    val generation: Long,
)

internal class NiuDirectBleLaunchGate {
    private var nextToken = 0L
    private var active: NiuBleGateTicket? = null

    val busy: Boolean
        @Synchronized get() = active != null

    @Synchronized
    fun begin(identity: String, generation: Long): NiuBleGateTicket? {
        if (active != null || identity.isBlank() || generation <= 0L) return null
        nextToken++
        val ticket = NiuBleGateTicket(nextToken, identity, generation)
        active = ticket
        return ticket
    }

    @Synchronized
    fun cancel(): Boolean {
        val had = active != null
        active = null
        nextToken++
        return had
    }

    /** Completes [ticket] only once; stale, duplicate or cancelled tickets never evaluate [result]. */
    fun complete(
        ticket: NiuBleGateTicket,
        stillValid: () -> Boolean,
        result: () -> NiuBleGateOutcome,
    ): NiuBleGateOutcome = synchronized(this) {
        val current = active
        if (current == null || current.token != ticket.token) {
            return NiuBleGateOutcome(
                NiuBleGateOutcomeKind.CANCELLED,
                "BLE 占用核验已取消或已有新的启动请求，本次未启动投屏。",
            )
        }
        active = null
        if (!stillValid()) {
            return NiuBleGateOutcome(
                NiuBleGateOutcomeKind.CANCELLED,
                "车型、连接方式、车辆或蓝牙会话已变化，已取消本次启动。",
            )
        }
        result()
    }
}

/** A new association can take time to obtain an IP. Retry status reads only, never configuration writes. */
internal fun pollNiuProjectionStatus(
    session: NiuAuthorizedVehicleProjectionSession, generation: Long, automatic: Boolean, budget: Long,
    active: () -> Boolean, elapsed: () -> Long, pause: (Long) -> Unit,
    allowPhoneTcpCandidate: Boolean = false,
): NiuVehicleProjectionInfo? {
    fun live() = active() && generation > 0 && runCatching {
        session.isReady() && session.generation() == generation
    }.getOrDefault(false)
    repeat(if (automatic) 8 else 1) {
        val remaining = budget - elapsed() - 100L
        if (!live() || remaining <= 0L) return null
        val info = runCatching {
            val coordinator = session as? NiuProjectionSessionCoordinator
            if (allowPhoneTcpCandidate && coordinator != null)
                coordinator.queryProjectionInfoAllowMissingPhoneTcp(minOf(3_000L, remaining))
            else session.queryProjectionInfo(minOf(3_000L, remaining))
        }.getOrNull()
        if (!live() || elapsed() >= budget) return null
        if (!automatic || info?.hotspotState == NiuVehicleHotspotState.FAILED ||
            (info?.hotspotState == NiuVehicleHotspotState.CONNECTED && info.tcpReady && info.serverAddress != null) ||
            (allowPhoneTcpCandidate && info?.canTryTcp(NiuConnectionMode.PHONE_HOTSPOT) == true &&
                info.serverAddress != null)
        ) return info
        if (session is NiuProjectionSessionCoordinator &&
            session.state in setOf(NiuProjectionSessionState.BUSY, NiuProjectionSessionState.DISCONNECTED, NiuProjectionSessionState.NETWORK_FAILED)
        ) return null
        if (it < 7) pause(minOf(1_200L, (budget - elapsed()).coerceAtLeast(0)))
    }
    return null
}
