package com.example.carwithin

/** Live-status reason when authorization succeeded but no built-in control module is installed. */
internal const val NiuKqiImageControlModuleMissingStatus =
    "车辆已授权，当前会话缺少导航启动与图片信息确认模块，无法发送图片到仪表。"

internal const val NiuKqiImageControlModuleMismatchStatus =
    "已授权，但图片控制模块与当前连接不匹配"

internal const val NiuKqiImageConnectionUnavailableStatus =
    "已授权，但当前连接或观测 MTU 已变化，图片控制模块未绑定"

internal const val NiuKqiImageBlockedStatus =
    "已授权，但图片适配器已被其他会话占用"

internal const val NiuKqiImageProtocolUnavailableStatus =
    "已授权，但当前协议版本不使用混合写入控制模块"

/**
 * Already-authorized legacy mixed-write provider that exposes the exact live connection it
 * was bound to. The handoff checks [boundContext] with [sameAs] before attaching and on
 * every subsequent readiness check, so a provider cannot alias another peer in the same
 * generation, protocol and MTU.
 */
internal interface NiuKqiBoundMixedWriteProvider : NiuBleMixedWriteProvider {
    val boundContext: NiuLiveConnectionContext
}

/**
 * Optional typed SDK hook for an already-authorized legacy mixed-write provider.
 *
 * The adapter that implements the protected navigation start/info controls installs this
 * hook. [providerFor] must return a provider whose [NiuKqiBoundMixedWriteProvider.boundContext]
 * matches the exact [context] (including peer) and [observedMtu], or null when no authorized
 * provider exists for that connection. This repository installs no hook and never fabricates
 * a target, control frame or credential.
 */
internal fun interface NiuKqiMixedWriteProviderHook {
    fun providerFor(
        context: NiuLiveConnectionContext,
        observedMtu: Int,
    ): NiuKqiBoundMixedWriteProvider?
}

/**
 * Future SDK injection site.
 *
 * The trusted vehicle-SDK adapter must install its [NiuKqiMixedWriteProviderHook] here via
 * [install] before the user starts the live authorization session (for example next to its
 * [NiuAuthorizedSdkFactory] installation in app initialization). This object deliberately
 * stores no provider, session or key; each post-grant capability lookup asks the hook for a
 * fresh provider for the exact current context and observed MTU. By default nothing is
 * installed, so the handoff fails closed with [NiuKqiImageControlModuleMissingStatus].
 */
internal object NiuKqiImageProviderHook {
    private val lock = Any()
    private var installed: NiuKqiMixedWriteProviderHook? = null

    /** Replacing a different installed hook is refused, matching the SDK factory registry. */
    fun install(hook: NiuKqiMixedWriteProviderHook): Boolean = synchronized(lock) {
        val current = installed
        if (current != null && current !== hook) return@synchronized false
        installed = hook
        true
    }

    fun uninstall(hook: NiuKqiMixedWriteProviderHook): Boolean = synchronized(lock) {
        if (installed !== hook) return@synchronized false
        installed = null
        true
    }

    internal fun current(): NiuKqiMixedWriteProviderHook? = synchronized(lock) { installed }
}

/** Narrow controller boundary used by [NiuKqiImageHandoff]; all methods are main-confined. */
internal interface NiuKqiImageHandoffHost {
    fun liveConnectionContext(): NiuLiveConnectionContext?
    fun liveObservedMtu(): Int?
    fun photoConfirmationRecorder(binding: NiuLiveConnectionContext): (() -> Unit)? = null

    fun attachAuthorizedNavigationSession(session: NiuBleAuthorizedNavigationSession)
    fun detachAuthorizedNavigationSession(session: NiuBleAuthorizedNavigationSession)
    fun requestAuthorizedNavigationWrite(session: NiuBleAuthorizedNavigationSession)
}

/**
 * Guard evaluated at posted controller attach time. The session must still be the exact
 * authorized registry session for the current live context and observed MTU, and a
 * different live session must never be overwritten by a delayed or stale attach.
 */
internal fun niuKqiCanAttachAuthorizedSession(
    session: NiuBleAuthorizedNavigationSession,
    current: NiuBleAuthorizedNavigationSession?,
    connectionToken: Long,
    live: NiuLiveConnectionContext?,
    observedMtu: Int?,
    registryTransport: NiuAuthorizedImageTransport?,
    registryAvailability: NiuImageTransportAvailability,
): Boolean = runCatching {
    if (connectionToken <= 0L) return@runCatching false
    if (live == null ||
        live.peer.isBlank() ||
        live.generation != connectionToken
    ) return@runCatching false
    val mtu = observedMtu ?: return@runCatching false
    if (mtu !in 23..517) return@runCatching false
    val fileSession = session as? NiuBleFileSession ?: return@runCatching false
    if (fileSession.connectionId != live.generation ||
        fileSession.protocolVersion != live.protocolVersion ||
        fileSession.mtu != mtu
    ) return@runCatching false
    if (!session.isBoundTo(connectionToken) || !session.isReady()) {
        return@runCatching false
    }
    if (registryTransport == null ||
        registryTransport.session() !== session ||
        !registryTransport.isReady()
    ) return@runCatching false
    if (!registryAvailability.available || registryAvailability.session !== session) {
        return@runCatching false
    }
    val existing = current
    if (existing != null && existing !== session &&
        existing.isBoundTo(connectionToken) && existing.isReady()
    ) return@runCatching false
    true
}.getOrDefault(false)

/**
 * Context-bound post-grant handoff from the default Kqi factory to the existing serialized
 * image writer. It only builds a transport after the live grant, asks the optional hook for
 * a provider matching the exact peer/generation/protocol and observed MTU, and attaches the
 * SAME [NiuBleMixedWriteSession] to the controller for TX, write callbacks and RX once the
 * generic image registry has really bound the owned transport. No transfer is started here.
 */
internal class NiuKqiImageHandoff(
    private val host: NiuKqiImageHandoffHost,
    private val hookLookup: () -> NiuKqiMixedWriteProviderHook? = {
        NiuKqiImageProviderHook.current()
    },
) : NiuKqiCapabilityProvider {
    private val lock = Any()
    private var active: NiuKqiActiveHandoff? = null

    override fun capabilitiesFor(context: NiuLiveConnectionContext) = capabilitiesFor(context, null)

    fun capabilitiesFor(
        context: NiuLiveConnectionContext,
        wind: NiuKqiMixedWriteProviderHook?,
    ): NiuAuthorizedSdkCapabilities {
        stop()
        val live = runCatching { host.liveConnectionContext() }.getOrNull()
        if (live == null || !live.sameAs(context) ||
            context.generation <= 0L || context.peer.isBlank()
        ) {
            return NiuAuthorizedSdkCapabilities(
                imageUnavailableReason = NiuKqiImageConnectionUnavailableStatus,
            )
        }
        val mtu = runCatching { host.liveObservedMtu() }.getOrNull()
        if (mtu == null || mtu !in 23..517) {
            return NiuAuthorizedSdkCapabilities(
                imageUnavailableReason = NiuKqiImageConnectionUnavailableStatus,
            )
        }
        if (context.protocolVersion !in setOf(10, 20, 21)) {
            return NiuAuthorizedSdkCapabilities(
                imageUnavailableReason = NiuKqiImageProtocolUnavailableStatus,
            )
        }
        // Never steal an existing image adapter; preserve foreign bindings and other caps.
        if (NiuAuthorizedIntegration.hasImageTransport()) {
            return NiuAuthorizedSdkCapabilities(
                imageBlocked = true,
                imageUnavailableReason = NiuKqiImageBlockedStatus,
            )
        }
        val hook = runCatching { hookLookup() ?: wind }.getOrNull()
            ?: return NiuAuthorizedSdkCapabilities(
                imageUnavailableReason = NiuKqiImageControlModuleMissingStatus,
            )
        val provider = runCatching { hook.providerFor(context, mtu) }.getOrNull()
            ?: return NiuAuthorizedSdkCapabilities(
                imageUnavailableReason = NiuKqiImageControlModuleMissingStatus,
            )
        if (!providerMatches(provider, context, mtu)) {
            return NiuAuthorizedSdkCapabilities(
                imageUnavailableReason = NiuKqiImageControlModuleMismatchStatus,
            )
        }
        val slot = NiuKqiSessionSlot()
        val wrapped = NiuKqiWakingProvider(
            delegate = provider,
            context = context,
            observedMtu = mtu,
            session = { slot.session },
            routeWake = { session -> host.requestAuthorizedNavigationWrite(session) },
        )
        val mixed = NiuBleMixedWriteSession(wrapped)
        if (mixed.usesWindChannel && wind != null) {
            mixed.onFirstPhotoConfirmed = host.photoConfirmationRecorder(context)
        }
        slot.session = mixed
        val transport = NiuKqiHandoffTransport(
            context = context,
            observedMtu = mtu,
            host = host,
            provider = wrapped,
            mixedSession = mixed,
            onStopped = { stopped ->
                synchronized(lock) {
                    if (active?.transport === stopped) active = null
                }
            },
        )
        val candidate = NiuKqiActiveHandoff(context, mtu, wrapped, mixed, transport)
        val raced = synchronized(lock) {
            if (active != null) {
                true
            } else {
                active = candidate
                false
            }
        }
        if (raced) {
            candidate.transport.stop()
            return NiuAuthorizedSdkCapabilities(
                imageBlocked = true,
                imageUnavailableReason = NiuKqiImageBlockedStatus,
            )
        }
        return NiuAuthorizedSdkCapabilities(imageTransport = candidate.transport)
    }

    /**
     * Called from the live host state callback. A stale callback for another context is
     * ignored; the same session is bound to the controller only once the host has really
     * bound this owned transport and the live context/MTU still match.
     */
    fun onLiveState(state: NiuLiveAuthorizationState) {
        if (!state.authorized || state.image != NiuLiveCapabilityState.BOUND) return
        val boundContext = state.context ?: return
        val current = synchronized(lock) { active } ?: return
        if (!current.context.sameAs(boundContext)) return
        val live = runCatching { host.liveConnectionContext() }.getOrNull()
        val mtu = runCatching { host.liveObservedMtu() }.getOrNull()
        val registryBound = runCatching {
            NiuAuthorizedIntegration.boundImageTransport() === current.transport &&
                NiuAuthorizedIntegration.imageAvailability().let {
                    it.available && it.session === current.mixedSession
                }
        }.getOrDefault(false)
        val matchesCurrent = live != null &&
            live.sameAs(current.context) &&
            mtu == current.observedMtu &&
            !current.transport.isStopped() &&
            current.transport.isReady() &&
            current.mixedSession.ready
        if (matchesCurrent && registryBound) {
            host.attachAuthorizedNavigationSession(current.mixedSession)
            return
        }
        val removed = synchronized(lock) {
            if (active === current) {
                active = null
                true
            } else {
                false
            }
        }
        if (removed) current.transport.stop()
    }

    /**
     * Explicitly propagates the selected photo model to the bound compatibility session so a
     * model switch cancels any pending Play-only scheduler work without touching other paths.
     */
    fun onPhotoModelChanged(model: NiuPhotoModel?) {
        val current = synchronized(lock) { active } ?: return
        runCatching { current.mixedSession.configurePlayCompatModel(model) }
    }

    fun currentPhotoSession(binding: NiuLiveConnectionContext): NiuBleFileSession? {
        val current = synchronized(lock) { active } ?: return null
        val live = host.liveConnectionContext() ?: return null
        if (!binding.sameAs(live) || !current.context.sameAs(live) ||
            current.observedMtu != host.liveObservedMtu() ||
            NiuAuthorizedIntegration.boundImageTransport() !== current.transport) return null
        val available = NiuAuthorizedIntegration.imageAvailability()
        return current.mixedSession.takeIf { available.available && available.session === it && it.ready }
    }

    /** Explicit local stop: cancel the mixed session, detach controller and registry. */
    fun stop() {
        val current = synchronized(lock) {
            val found = active
            active = null
            found
        }
        current?.transport?.stop()
    }

    private fun providerMatches(
        provider: NiuKqiBoundMixedWriteProvider,
        context: NiuLiveConnectionContext,
        mtu: Int,
    ): Boolean = runCatching {
        val boundContext = provider.boundContext
        val id = provider.connectionId
        val protocol = provider.protocolVersion
        val providerMtu = provider.mtu
        val target = provider.target
        boundContext.sameAs(context) &&
            id == context.generation &&
            id > 0L &&
            protocol == context.protocolVersion &&
            provider.hasNavigationProfile() &&
            providerMtu == mtu &&
            providerMtu in 23..517 &&
            target in 0..0xFF &&
            provider.isReady()
    }.getOrDefault(false)
}

private class NiuKqiSessionSlot {
    @Volatile var session: NiuBleAuthorizedNavigationSession? = null
}

private class NiuKqiWakingProvider(
    private val delegate: NiuKqiBoundMixedWriteProvider,
    private val context: NiuLiveConnectionContext,
    private val observedMtu: Int,
    private val session: () -> NiuBleAuthorizedNavigationSession?,
    private val routeWake: (NiuBleAuthorizedNavigationSession) -> Unit,
) : NiuBleMixedWriteProvider {
    @Volatile private var stopped = false

    override val connectionId: Long get() = delegate.connectionId
    override val mtu: Int get() = delegate.mtu
    override val protocolVersion: Int get() = delegate.protocolVersion
    override val target: Int get() = delegate.target
    override val navigationModule = delegate.navigationModule

    override fun isReady(): Boolean =
        !stopped && delegate.navigationModule === navigationModule && matchesContext() &&
            runCatching { delegate.isReady() }.getOrDefault(false)

    override fun beginTransfer(start: NiuBleFileEvent.TransferStart): Boolean =
        !stopped && delegate.navigationModule === navigationModule && matchesContext() &&
            runCatching { delegate.beginTransfer(start) }.getOrDefault(false)

    override fun abortTransfer(reason: String) {
        runCatching { delegate.abortTransfer(reason) }
    }

    override fun wake() {
        if (stopped || !matchesContext()) return
        runCatching { delegate.wake() }
        if (stopped) return
        val bound = session() ?: return
        routeWake(bound)
    }

    fun markStopped() {
        stopped = true
    }

    private fun matchesContext(): Boolean = runCatching {
        delegate.boundContext.sameAs(context) &&
            connectionId == context.generation &&
            context.generation > 0L &&
            context.peer.isNotBlank() &&
            protocolVersion == context.protocolVersion &&
            delegate.hasNavigationProfile() &&
            mtu == observedMtu &&
            mtu in 23..517 &&
            target in 0..0xFF
    }.getOrDefault(false)
}

private class NiuKqiHandoffTransport(
    private val context: NiuLiveConnectionContext,
    private val observedMtu: Int,
    private val host: NiuKqiImageHandoffHost,
    private val provider: NiuKqiWakingProvider,
    val mixedSession: NiuBleMixedWriteSession,
    private val onStopped: (NiuKqiHandoffTransport) -> Unit,
) : NiuAuthorizedImageTransport {
    @Volatile private var stopped = false

    fun isStopped(): Boolean = stopped

    override fun isReady(): Boolean {
        if (stopped) return false
        val live = runCatching { host.liveConnectionContext() }.getOrNull() ?: return false
        if (!live.sameAs(context)) return false
        val mtu = runCatching { host.liveObservedMtu() }.getOrNull() ?: return false
        if (mtu != observedMtu) return false
        if (!provider.isReady()) return false
        if (!mixedSession.ready && !mixedSession.isExitingNavigation) return false
        return mixedSession.connectionId == context.generation &&
            mixedSession.mtu == observedMtu &&
            mixedSession.protocolVersion == context.protocolVersion
    }

    override fun session(): NiuBleFileSession? = if (stopped) null else mixedSession

    override fun stop() {
        if (stopped) return
        stopped = true
        provider.markStopped()
        // Local cancellation only; the provider owns any abort semantics and no wire write.
        runCatching { mixedSession.cancel("授权图片通道已停止") }
        runCatching { host.detachAuthorizedNavigationSession(mixedSession) }
        runCatching { NiuAuthorizedIntegration.detachImageTransport(this) }
        onStopped(this)
    }
}

private class NiuKqiActiveHandoff(
    val context: NiuLiveConnectionContext,
    val observedMtu: Int,
    val provider: NiuKqiWakingProvider,
    val mixedSession: NiuBleMixedWriteSession,
    val transport: NiuKqiHandoffTransport,
)
