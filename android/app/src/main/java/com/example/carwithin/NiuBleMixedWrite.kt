package com.example.carwithin

import java.util.ArrayDeque
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/**
 * Provider boundary for one already-authorized legacy navigation transfer. The provider
 * owns authentication, target selection and protected start/info control frames; this file
 * only builds validated JPEG data chunks and never invents a control payload or wire ACK.
 */
internal interface NiuBleMixedWriteProvider {
    val navigationModule: NiuBleNavigationModule? get() = null
    /** Positive live BLE generation captured at authorization time. */
    val connectionId: Long
    /** Observed ATT MTU, never an estimate. */
    val mtu: Int
    /** 10 or 20. Version 21 stays on the existing acknowledged-only path. */
    val protocolVersion: Int
    /** Authorized one-byte navigation target. */
    val target: Int

    fun isReady(): Boolean

    /**
     * Handles protected legacy start/info controls through the provider's own authorized
     * writer. Returning false aborts the transfer before any JPEG data is queued.
     */
    fun beginTransfer(start: NiuBleFileEvent.TransferStart): Boolean

    /** Local abort only; must not write or manufacture a confirmation. */
    fun abortTransfer(reason: String)

    /** Ask the host to schedule [NiuBleController.requestAuthorizedNavigationWrite]. */
    fun wake()
}

/**
 * Reusable bridge between the semantic [NiuBleFileTransfer] and the controller's
 * single-flight GATT path.
 *
 * Worker thread: [send] queues validated legacy chunks and, for an acknowledged group tail,
 * waits only for the local write callback before returning so the caller can start the
 * business-ACK timeout afterwards. [receiveAck] then waits for the validated 20-byte legacy
 * notification.
 *
 * Main thread: [nextWrite] hands one frame to the controller and [onWriteCompleted] consumes
 * the local GATT callback. Neither method blocks. A notification that arrives while the
 * acknowledged tail is still in flight is buffered; it can never complete the tail by
 * itself. Wrong indexes, malformed frames, stale generations, timeout, cancellation and
 * write errors all fail closed and discard pending work.
 */
internal enum class NiuBleStandardFailureKind {
    BUSINESS_RECEIPT_TIMEOUT,
    REJECTED,
    MALFORMED,
    WRITE_FAILURE,
    CANCELLED,
    AUTH_CHANGED,
    OTHER,
}

internal data class NiuBleAutoFallbackFailure(
    val stage: String,
    val reason: String,
)

internal class NiuBleMixedWriteSession(
    private val provider: NiuBleMixedWriteProvider,
    private val queueCapacity: Int = 32,
    private val writeCompletionTimeoutMillis: Long = 4_000L,
    ackTimeoutMillis: Long? = null,
    private val clockMillis: () -> Long = { System.nanoTime() / 1_000_000L },
    private val unixSeconds: () -> Long = { System.currentTimeMillis() / 1_000L },
    private val localHourMinute: () -> Pair<Int, Int> = {
        val calendar = java.util.Calendar.getInstance()
        calendar.get(java.util.Calendar.HOUR_OF_DAY) to calendar.get(java.util.Calendar.MINUTE)
    },
    private val compatClockEnabled: Boolean = true,
    private val entryReplyTimeoutMillis: Long = NiuPhotoEntryFrame.ENTRY_REPLY_TIMEOUT_MILLIS,
    private val exitReplyTimeoutMillis: Long = NiuPhotoEntryFrame.EXIT_REPLY_TIMEOUT_MILLIS,
) : NiuBleAuthorizedFileSession {
    private enum class State { IDLE, ACTIVE, EXITING, FAILED, CANCELLED }
    private enum class PhotoNavigationState { NOT_STARTED, ENTERED, MANUAL, STOPPED }

    private data class PendingWrite(
        val index: Int,
        val frame: ByteArray,
        val mode: NiuBleWriteMode,
        val isTail: Boolean,
        val isTargetedRetry: Boolean = false,
        val entryAction: NiuPhotoEntryAction? = null,
    ) {
        fun navigationWrite() = NiuBleNavigationWrite(frame.copyOf(), mode)
    }

    private enum class CompatKind { INIT, OVERLAY, PHOTO_START, PHOTO_INFO, PHOTO_CHUNK }

    private data class CompatInFlight(
        val kind: CompatKind,
        val requestedMode: NiuBleWriteMode,
        val stage: String,
        val initIndex: Int = -1,
        val overlayFrame: Int = -1,
        val chunkIndex: Int = -1,
        val startedAt: Long = 0L,
    )

    private data class CompatPhotoJob(
        val id: Long,
        val file: ByteArray,
        val settings: NiuBleSettings,
        val startEvent: NiuBleFileEvent.TransferStart,
        val startFrame: ByteArray,
        val infoFrame: ByteArray,
        val chunkFrames: List<ByteArray>,
        val chunkCount: Int,
        val payloadBudget: Int,
        val persistent: Boolean,
        val userIntervalMs: Long,
        val submittedAt: Long,
    )

    private data class CompatOverlayBatch(
        val hour: Int,
        val minute: Int,
        val dueAt: Long,
        val prompt: NiuBleNiuNavigationPrompt? = null,
    )

    private val lock = java.lang.Object()
    private val queue = ArrayDeque<PendingWrite>()
    private val sentIndexes = mutableSetOf<Int>()

    private var state = State.IDLE
    private var totalChunks = 0
    private var payloadBudget = 0
    private var groupSize = 0
    private var expectedTailIndex = -1
    private var inFlight: PendingWrite? = null
    private var tailInFlight = false
    private var tailCompleted = false
    private var ackDeadline = -1L
    private var earlyAck: NiuBleFileAck? = null
    private var deliveredAck: NiuBleFileAck? = null
    private var retryExpectedIndex = -1
    private var retryExpectedCommand = 0
    private var retryInFlight = false
    private var retryCompleted = false
    private var retryDeadline = -1L
    private var retryEarlyAck: NiuBleFileAck? = null
    private var retryDeliveredAck: NiuBleFileAck? = null
    private var lastError: String? = null
    private var groupAckRejected = false

    // Protocol 21 navigation entry/exit lifecycle. State lives for this exact
    // authorized mixed session and is never retried after a timeout fallback.
    private var navigationState = PhotoNavigationState.NOT_STARTED
    private var navigationReplyReader = NiuPhotoEntryReplyReader()
    private var entryActive = false
    private var entryWritten = false
    private var entryPendingReply: NiuPhotoEntryReply? = null
    private var entryReply: NiuPhotoEntryReply? = null
    private var entryWriteDeadline = -1L
    private var entryReplyDeadline = -1L
    private var entryTimedOutFallback = false
    private var lateEntryReplyLogged = false
    private var exitPending: PendingWrite? = null
    private var exitWritten = false
    private var exitPendingReply: NiuPhotoEntryReply? = null
    private var exitWriteDeadline = -1L
    private var exitReplyDeadline = -1L
    private var exitCancelsSession = false
    private var exitFinished = true
    private var fragmentationModeLogged = false
    private var fragmentationFallbackLogged = false

    // Policy and structured auto-fallback state. Only an already-authorized session that
    // was configured by the transfer worker may enter this path.
    private var policyModel: NiuPhotoModel? = null
    private var transferPolicy = niuBleDefaultTransferConfig(null, provider.protocolVersion)
    private var transferDecision = niuBleResolveTransferStrategy(
        transferPolicy,
        null,
        provider.protocolVersion,
    )
    private val explicitAckTimeoutMillis = ackTimeoutMillis
    private var autoFallbackArmed = false
    private var autoFallbackDeferred = false
    private var autoFallbackActivated = false
    private var autoFallbackToStrategy: NiuBleTransferStrategy? = null
    private var compatFallbackDeferred = false
    private var compatFallbackStage: String? = null
    private var compatFallbackReason: String? = null
    private var autoSwitchCount = 0
    private var autoSwitchReason: String? = null
    private var autoSwitchSkipReason: String? = null
    private var standardFailureKind: NiuBleStandardFailureKind? = null
    private var standardFailureStage: String? = null
    private var standardFailureReason: String? = null
    private var standardBusinessTimeout = false

    override val connectionId: Long get() = provider.connectionId
    override val mtu: Int get() = provider.mtu
    override val protocolVersion: Int get() = provider.protocolVersion
    private val module = provider.navigationModule
    private val boundId = provider.connectionId
    private val boundMtu = provider.mtu
    private val boundTarget = provider.target
    private val boundVersion = provider.protocolVersion
    private val v21Photo = boundVersion == 21 && module?.supportsV21 == true
    private var ackTimeoutMillis = ackTimeoutMillis ?: if (v21Photo)
        NiuBleFileTransfer.V21_ACK_TIMEOUT_MILLIS else NiuBleFileTransfer.ACK_TIMEOUT_MILLIS
    override val checksumCapability = module?.checksum
    override val navigationTaskMtu = module?.taskMtu
    override val supportsGroupTailBusinessAcks get() = protocolVersion == 21 && module?.supportsV21 == true
    override val supportsMixedLegacyWrites get() = protocolVersion in setOf(10, 20)
    override val supportsV21InteriorNoResponse get() =
        protocolVersion == 21 && module?.supportsV21 == true
    private val startup = NiuPhotoStartup(boundId, clockMillis)
    private var lastBaudNote: String? = null
    private var control = 0
    private var controlWritten = false
    private var controlAccepted = false
    private var unmatchedReply = false
    private var photoLog: NiuBleDiagnosticLog? = null
    private var navigationPrepared = false
    private var preparation: NiuWindPhotoChannel.Preparation? = null
    private fun controlLabel(child: Int) = preparation?.label ?: if (child == 1) "开始传输" else "图片信息"
    private var starting = false
    internal val hasControlModule get() = module != null
    internal val usesWindChannel get() = module is NiuWindPhotoChannel
    internal val synchronizingBaudRate get() = module?.synchronizingBaudRate == true

    // Called only on the file worker. Never hold the BLE lock while invoking the adapter.
    internal fun awaitPhotoPreparation(cancelled: () -> Boolean, report: (String) -> Unit): String? {
        val codec = module ?: return null
        fun stop(reason: String): String {
            startup.cancelBaud()
            return reason
        }
        val deadline = System.nanoTime() + minOf(writeCompletionTimeoutMillis, 4000L) * 1_000_000L
        var last: String? = null
        while (true) {
            if (cancelled() || Thread.currentThread().isInterrupted) return stop("图片准备已取消")
            if (!ready) return stop("车辆授权会话已变化")
            if (last != null && System.nanoTime() >= deadline) return stop("$last 超时，未发送图片")
            val reason = try {
                startup.blocked(codec, request = true) ?: run {
                    if (!ready) return stop("车辆授权会话已变化")
                    if (lastBaudNote != startup.baudNote) {
                        lastBaudNote = startup.baudNote
                        report(startup.baudNote)
                    }
                    return null
                }
            } catch (_: RuntimeException) { return stop("导航准备失败，请重新连接") }
            if (reason != last) report(reason)
            last = reason
            if (!startup.waiting) return stop(reason)
            try { Thread.sleep(40) } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                return stop("图片准备已取消")
            }
        }
    }
    // Only live handoffs install a recorder. Loopback and previews never write device evidence.
    internal var onFirstPhotoConfirmed: (() -> Unit)? = null
    internal fun photoRefusal(): String = synchronized(lock) {
        when {
            photoReserved || starting -> NiuBlePhotoPolicy.BUSY
            lastError != null -> lastError!!
            module is NiuWindPhotoChannel -> {
                val current = NiuKqiCredentialVault.current()
                val detail = NiuBlePhotoPolicy.diagnostic(current, module.boundContext)
                    ?: NiuBlePhotoPolicy.DIAGNOSTIC_CHANNEL_NOT_READY
                NiuBleDiagnosticLog.shared().record(detail)
                NiuBlePhotoPolicy.blocked(current, module.boundContext)
                    ?: NiuBlePhotoPolicy.AUTH_CHANGED
            }
            else -> "图片通道未就绪，请检查连接和授权。"
        }
    }
    private var photoReserved = false
    private var photoTimedOut = false
    private var photoStartedAt: Long? = null
    // Reserve one extra reply window per v21 image, never per chunk/group.
    private var photoBudgetMillis = 4_000L

    // Explicit NXT2 Citi/Sport 2026 v21 only: phone-side pacing handed in by the worker.
    private var nxt2Pacing: NiuBleNxt2PhotoPacing? = null
    private var nxt2Cancelled: () -> Boolean = { false }
    private var nxt2FirstPhotoPending = true

    // Session-scoped NXT Play BLE20 compatibility state. Only explicit selected model
    // PLAY + authorized protocol 20 enters this path; the normal state machine above is
    // left untouched for every other model and protocol.
    private var compatModel: NiuPhotoModel? = null
    private var compatActive = false
    private var compatStartedAt = -1L
    private var compatInitSpecs: List<NiuBlePlayCompat.FrameSpec>? = null
    private var compatInitNext = 0
    private var compatNextOverlayAt = -1L
    private val compatOverlayQueue = ArrayDeque<CompatOverlayBatch>()
    private var compatOverlayActive: CompatOverlayBatch? = null
    private var compatOverlayFrame = 0
    private var compatPhoto: CompatPhotoJob? = null
    private var compatPhotoStartedAt = -1L
    private var compatPhotoFrame = 0
    private var compatLastChunkAt = -1L
    private var compatLastPhotoStartedAt = -1L
    private var compatLastPhotoChunkCount = 0
    private var compatLastPhotoUserIntervalMs = 0L
    private var compatSentChunks = 0
    private var compatLastConfirmedThrough = -1
    private var compatAckGroups = 0
    private var compatInFlight: CompatInFlight? = null
    private var compatWriteDeadline = -1L
    private var compatFailed = false
    private var compatResultId = -1L
    private var compatResult: NiuPlayCompatResult? = null
    private var compatJobSequence = 0L
    private var compatWakeFuture: ScheduledFuture<*>? = null
    private var compatPolicy: NiuBleTransferConfig =
        niuBleDefaultTransferConfig(null, provider.protocolVersion)
    private var compatOverlayFrames: List<ByteArray>? = null
    private var compatPlayTimeline = false
    private var compatIgnoreChunkAcks = false

    // Real NIU navigation prompt fields shared by compatibility scheduling and the
    // standard inter-photo sender. Protocol 20/21 only; framing always uses module protect.
    private var niuNavigationPromptEnabled = true
    private var niuNavigationPrompt: NiuBleNiuNavigationPrompt? = null
    private var niuNavigationPromptClearPending = false
    private var niuNavigationPromptWasActive = false
    private var niuNavigationPromptLastSentAt = -1L
    private var niuNavigationPromptLastCleanupAt = -1L
    private var stdNaviFrames: List<ByteArray>? = null
    private var stdNaviFrameIndex = 0
    private var stdNaviInFlight = -1
    private var stdNaviDone = false
    private var stdNaviFailed = false
    private var stdNaviDeadline = -1L

    private fun effectivePolicyFor(model: NiuPhotoModel?): NiuBleTransferConfig =
        if (policyModel == model) transferPolicy
        else niuBleDefaultTransferConfig(model, boundVersion).sanitized(boundVersion)

    internal fun deviceDigestHint(): String? = runCatching {
        val wind = module as? NiuWindPhotoChannel ?: return@runCatching null
        niuBleMaskedDigest(niuBleDeviceDigest(wind.boundContext.peer))
    }.getOrNull()

    internal fun effectiveAckTimeoutMillis(): Long = synchronized(lock) { ackTimeoutMillis }

    private fun autoSwitchedStrategyLocked(): NiuBleTransferStrategy? =
        if (autoFallbackActivated) autoFallbackToStrategy else null

    internal fun autoSwitchedStrategy(): NiuBleTransferStrategy? = synchronized(lock) {
        autoSwitchedStrategyLocked()
    }

    private fun compatShouldUse(model: NiuPhotoModel?): Boolean {
        if (boundVersion !in setOf(20, 21)) return false
        if (!usesWindChannel || module == null) return false
        if (boundVersion == 21 && module?.supportsV21 != true) return false
        val decision = if (policyModel == model) {
            niuBleResolveTransferStrategy(
                transferPolicy, model, boundVersion,
                autoSwitchedStrategy = autoSwitchedStrategyLocked(),
            )
        } else {
            niuBleResolveTransferStrategy(
                niuBleDefaultTransferConfig(model, boundVersion),
                model,
                boundVersion,
                autoSwitchedStrategy = autoSwitchedStrategyLocked(),
            )
        }
        return decision.strategy == NiuBleTransferStrategy.COMPATIBLE
    }

    internal fun configureTransferPolicy(model: NiuPhotoModel?, policy: NiuBleTransferConfig?) {
        val safe = (policy ?: niuBleDefaultTransferConfig(model, boundVersion)).sanitized(boundVersion)
        var wake = false
        var cancelled: Pair<Long, NiuPlayCompatResult>? = null
        synchronized(lock) {
            val modelChanged = policyModel != null && policyModel != model
            policyModel = model
            transferPolicy = safe
            if (explicitAckTimeoutMillis == null) {
                ackTimeoutMillis = safe.receiptTimeoutMs.toLong()
            }
            transferDecision = niuBleResolveTransferStrategy(
                safe,
                model,
                boundVersion,
                autoSwitchedStrategy = autoSwitchedStrategyLocked(),
            )
            if (modelChanged && (compatActive || compatPhoto != null || compatInFlight != null)) {
                cancelled = cancelCompatResultLocked("车型切换", "车型配置已变化，已取消兼容发送")
                endCompatTimelineLocked()
                wake = true
            } else if (!compatShouldUse(model) &&
                (compatActive || compatPhoto != null || compatInFlight != null)
            ) {
                cancelled = cancelCompatResultLocked("策略切换", "投屏策略已变化，已取消兼容发送")
                endCompatTimelineLocked()
                wake = true
            }
            // Keep cancellation results visible to the waiting worker before any new work.
            cancelled?.let { (id, result) ->
                compatResultId = id
                compatResult = result
            }
        }
        if (wake) runCatching { provider.wake() }
    }

    private fun cancelCompatResultLocked(stage: String, reason: String): Pair<Long, NiuPlayCompatResult>? {
        val job = compatPhoto ?: return null
        val result = NiuPlayCompatResult(
            success = false,
            cancelled = true,
            byteCount = job.file.size,
            chunks = job.chunkCount,
            writtenChunks = compatSentChunks,
            ackGroups = compatAckGroups,
            businessConfirmed = false,
            stage = stage,
            reason = reason,
        )
        return job.id to result
    }

    internal fun configurePlayCompatModel(model: NiuPhotoModel?) {
        configureTransferPolicy(model, if (policyModel == model) transferPolicy else null)
    }

    internal fun currentTransferDecision(): NiuBleTransferDecision = synchronized(lock) {
        niuBleResolveTransferStrategy(
            transferPolicy, policyModel, boundVersion,
            autoSwitchedStrategy = autoSwitchedStrategyLocked(),
        )
    }

    internal fun currentTransferPolicy(): NiuBleTransferConfig = synchronized(lock) { transferPolicy }

    internal fun autoFallbackActive(): Boolean = synchronized(lock) { autoFallbackActivated }

    internal fun armAutoFallback(allow: Boolean) {
        synchronized(lock) {
            autoFallbackArmed = allow && !autoFallbackActivated &&
                transferPolicy.mode == NiuBleTransferMode.AUTO &&
                transferPolicy.autoFallbackOnAckTimeout &&
                boundVersion in setOf(20, 21) &&
                policyModel != null
            autoFallbackDeferred = false
            compatFallbackDeferred = false
            compatFallbackStage = null
            compatFallbackReason = null
            autoSwitchSkipReason = null
            standardFailureKind = null
            standardFailureStage = null
            standardFailureReason = null
            standardBusinessTimeout = false
        }
    }

    internal fun resetAutoFallbackForNewStart() {
        synchronized(lock) {
            if (autoFallbackActivated) {
                autoFallbackActivated = false
                autoFallbackToStrategy = null
                transferDecision = niuBleResolveTransferStrategy(
                    transferPolicy,
                    policyModel,
                    boundVersion,
                    autoSwitchedStrategy = null,
                )
                if (compatActive || compatPhoto != null || compatInFlight != null) {
                    endCompatTimelineLocked()
                    if (state == State.ACTIVE) state = State.IDLE
                }
            }
            autoSwitchCount = 0
            autoSwitchReason = null
            autoSwitchSkipReason = null
            autoFallbackDeferred = false
            compatFallbackDeferred = false
            compatFallbackStage = null
            compatFallbackReason = null
            autoFallbackArmed = false
            standardFailureKind = null
            standardFailureStage = null
            standardFailureReason = null
            standardBusinessTimeout = false
        }
    }

    internal fun autoSwitchCount(): Int = synchronized(lock) { autoSwitchCount }

    internal fun autoSwitchReason(): String? = synchronized(lock) { autoSwitchReason }

    internal fun autoSwitchSkipReason(): String? = synchronized(lock) { autoSwitchSkipReason }

    internal fun autoSwitchEligibleFailure(): NiuBleAutoFallbackFailure? = synchronized(lock) {
        if (!autoFallbackDeferred || standardFailureKind != NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT) {
            null
        } else {
            NiuBleAutoFallbackFailure(
                stage = standardFailureStage ?: "业务确认",
                reason = standardFailureReason ?: lastError ?: "业务回执超时",
            )
        }
    }

    internal fun autoFallbackCanActivateNow(): Boolean = synchronized(lock) {
        if (!autoFallbackDeferred || autoFallbackActivated || autoSwitchCount >= 1) return@synchronized false
        if (boundVersion !in setOf(20, 21) || policyModel == null) return@synchronized false
        if (niuBleDefaultAutoStrategy(policyModel, boundVersion) != NiuBleTransferStrategy.STANDARD) {
            return@synchronized false
        }
        if (transferPolicy.mode != NiuBleTransferMode.AUTO || !transferPolicy.autoFallbackOnAckTimeout) {
            return@synchronized false
        }
        if (state == State.CANCELLED || state == State.EXITING || state == State.FAILED) {
            return@synchronized false
        }
        if (!providerOwnedLocked()) return@synchronized false
        if (boundVersion == 21 && module?.supportsV21 != true) return@synchronized false
        true
    }

    /**
     * Called by the transfer worker after a structured business-receipt timeout. Old
     * standard state has already been drained; no write is in flight. Enables compatibility
     * for this exact live generation and returns false if any condition changed.
     */
    internal fun activateAutoCompatFallback(): Boolean = synchronized(lock) {
        if (!autoFallbackCanActivateNow()) {
            autoSwitchSkipReason = "当前授权连接或自动切换条件已变化，未切换兼容"
            return@synchronized false
        }
        val stage = standardFailureStage ?: "业务确认"
        val reason = standardFailureReason ?: "业务回执超时"
        autoFallbackActivated = true
        autoFallbackToStrategy = NiuBleTransferStrategy.COMPATIBLE
        autoSwitchCount++
        autoSwitchReason = "标准 $stage 系统写入成功但业务回执超时（$reason）"
        compatIgnoreChunkAcks = true
        autoFallbackDeferred = false
        compatFallbackDeferred = false
        compatFallbackStage = null
        compatFallbackReason = null
        standardFailureKind = null
        transferDecision = niuBleResolveTransferStrategy(
            transferPolicy,
            policyModel,
            boundVersion,
            autoSwitchedStrategy = NiuBleTransferStrategy.COMPATIBLE,
        )
        // Drain any residual standard bookkeeping and isolate late callbacks.
        state = State.IDLE
        starting = false
        queue.clear()
        inFlight = null
        control = 0
        controlWritten = false
        controlAccepted = false
        unmatchedReply = false
        preparation = null
        sentIndexes.clear()
        expectedTailIndex = -1
        tailInFlight = false
        tailCompleted = false
        ackDeadline = -1L
        earlyAck = null
        deliveredAck = null
        clearRetryLocked()
        groupAckRejected = false
        lastError = null
        compatFailed = false
        true
    }

    internal fun autoFallbackWasDeferred(): Boolean = synchronized(lock) { autoFallbackDeferred }

    internal fun autoSwitchIneligibilityReason(continuous: Boolean): String? = synchronized(lock) {
        when {
            autoSwitchCount >= 1 -> "本次启动已自动切换过一次，不再重复切换"
            !continuous -> "仅连续投屏支持失败时自动切换，单张测试不切换"
            state == State.CANCELLED || state == State.EXITING ->
                "已手动停止或取消，不自动切换"
            transferPolicy.mode != NiuBleTransferMode.AUTO -> "仅自动模式支持失败时自动切换"
            !transferPolicy.autoFallbackOnAckTimeout -> "未开启失败时自动同版本切换"
            standardFailureKind != NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT ->
                "失败不是明确的业务回执超时（拒绝、格式错误、系统写入失败、授权变化或停止），不自动切换"
            !providerOwnedLocked() -> "当前授权连接已变化，不自动切换"
            else -> null
        }
    }

    /** Base live-session conditions; deliberately independent of deferred failure evidence. */
    private fun autoStandardFallbackBaseEligibleLocked(persistent: Boolean): Boolean =
        persistent && autoFallbackArmed && !autoFallbackActivated && autoSwitchCount < 1 &&
            boundVersion in setOf(20, 21) && policyModel != null &&
            niuBleDefaultAutoStrategy(policyModel, boundVersion) == NiuBleTransferStrategy.COMPATIBLE &&
            transferPolicy.mode == NiuBleTransferMode.AUTO &&
            transferPolicy.autoFallbackOnAckTimeout &&
            state != State.CANCELLED && state != State.EXITING && state != State.FAILED &&
            providerOwnedLocked()

    private fun autoStandardFallbackSkipReasonLocked(persistent: Boolean): String? = when {
        autoSwitchCount >= 1 -> "本次启动已自动切换过一次，不再重复切换"
        !persistent -> "单张测试不支持失败时自动切换策略"
        state == State.CANCELLED || state == State.EXITING -> "已手动停止或取消，不自动切换"
        !compatFallbackDeferred -> "未发生可回退的兼容传输失败"
        policyModel == null -> "尚未关联车型，不自动切换"
        niuBleDefaultAutoStrategy(policyModel, boundVersion) != NiuBleTransferStrategy.COMPATIBLE ->
            "当前自动策略不是兼容优先，不执行常规回退"
        transferPolicy.mode != NiuBleTransferMode.AUTO -> "手动模式不自动切换"
        !transferPolicy.autoFallbackOnAckTimeout -> "未开启失败时自动同版本切换"
        !autoFallbackArmed -> "当前连接未启用自动回退"
        !providerOwnedLocked() -> "当前授权连接或设备已变化，不自动切换"
        else -> null
    }

    internal fun autoStandardFallbackSkipReason(persistent: Boolean): String? = synchronized(lock) {
        autoStandardFallbackSkipReasonLocked(persistent)
    }

    /** Compatibility-first models may retry standard once after a reliable transport failure. */
    internal fun activateAutoStandardFallback(persistent: Boolean): Boolean = synchronized(lock) {
        if (!compatFallbackDeferred || !autoStandardFallbackBaseEligibleLocked(persistent)) {
            autoSwitchSkipReason = autoStandardFallbackSkipReasonLocked(persistent)
                ?: "当前条件已变化，未切换标准模式"
            compatFallbackDeferred = false
            return@synchronized false
        }
        val stage = compatFallbackStage ?: "兼容传输"
        val reason = compatFallbackReason ?: lastError ?: "兼容传输失败"
        endCompatTimelineLocked()
        autoFallbackActivated = true
        autoFallbackToStrategy = NiuBleTransferStrategy.STANDARD
        autoSwitchCount++
        autoSwitchReason = "兼容 $stage 可靠传输失败（$reason）"
        compatFallbackDeferred = false
        compatFallbackStage = null
        compatFallbackReason = null
        compatFailed = false
        compatIgnoreChunkAcks = false
        state = State.IDLE
        starting = false
        queue.clear()
        inFlight = null
        control = 0
        controlWritten = false
        controlAccepted = false
        unmatchedReply = false
        preparation = null
        sentIndexes.clear()
        expectedTailIndex = -1
        tailInFlight = false
        tailCompleted = false
        ackDeadline = -1L
        earlyAck = null
        deliveredAck = null
        clearRetryLocked()
        groupAckRejected = false
        lastError = null
        photoStartedAt = null
        photoTimedOut = false
        transferDecision = niuBleResolveTransferStrategy(
            transferPolicy,
            policyModel,
            boundVersion,
            autoSwitchedStrategy = NiuBleTransferStrategy.STANDARD,
        )
        lock.notifyAll()
        true
    }

    internal fun markAutoFallbackSkipped(reason: String) {
        synchronized(lock) {
            if (autoSwitchSkipReason == null) autoSwitchSkipReason = reason
        }
    }

    private fun deferStandardFailureLocked(
        kind: NiuBleStandardFailureKind,
        stage: String,
        reason: String,
    ): Boolean {
        if (kind == NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT &&
            standardFailureKind != null &&
            standardFailureKind != NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT
        ) {
            return false
        }
        val imageStartOrInfo = preparation == null && control in 1..2 &&
            controlWritten && !controlAccepted && !unmatchedReply
        val imageTail = control == 0 && tailCompleted && !groupAckRejected && !unmatchedReply
        if (kind == NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT &&
            !entryActive && !(imageStartOrInfo || imageTail)
        ) {
            return false
        }
        val eligible = autoFallbackArmed && !autoFallbackActivated && autoSwitchCount < 1 &&
            kind == NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT &&
            boundVersion in setOf(20, 21) && policyModel != null &&
            niuBleDefaultAutoStrategy(policyModel, boundVersion) == NiuBleTransferStrategy.STANDARD &&
            transferPolicy.mode == NiuBleTransferMode.AUTO &&
            transferPolicy.autoFallbackOnAckTimeout &&
            !groupAckRejected && !unmatchedReply &&
            providerOwnedLocked() && state == State.ACTIVE
        standardFailureKind = kind
        standardFailureStage = stage
        standardFailureReason = reason
        standardBusinessTimeout = kind == NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT
        if (!eligible) return false
        autoFallbackDeferred = true
        // Preserve the session for the worker's structured fallback decision. Clear only
        // old transfer bookkeeping; never abort the authorized provider here.
        starting = false
        queue.clear()
        inFlight = null
        control = 0
        controlWritten = false
        controlAccepted = false
        unmatchedReply = false
        preparation = null
        sentIndexes.clear()
        expectedTailIndex = -1
        tailInFlight = false
        tailCompleted = false
        ackDeadline = -1L
        earlyAck = null
        deliveredAck = null
        clearRetryLocked()
        groupAckRejected = false
        lastError = reason
        photoStartedAt = null
        photoTimedOut = false
        state = State.IDLE
        lock.notifyAll()
        return true
    }

    internal fun endPlayCompatSession(reason: String = "投屏会话结束") {
        synchronized(lock) {
            nxt2FirstPhotoPending = true
            if (compatActive || compatPhoto != null || compatInFlight != null || compatOverlayActive != null ||
                compatOverlayQueue.isNotEmpty()
            ) {
                val job = compatPhoto
                if (job != null) {
                    compatResultId = job.id
                    compatResult = NiuPlayCompatResult(
                        success = false,
                        cancelled = true,
                        byteCount = job.file.size,
                        chunks = job.chunkCount,
                        writtenChunks = compatSentChunks,
                        ackGroups = compatAckGroups,
                        businessConfirmed = false,
                        stage = "停止",
                        reason = reason,
                    )
                }
                endCompatTimelineLocked()
                lock.notifyAll()
            }
        }
    }

    private fun endCompatTimelineLocked() {
        compatActive = false
        compatPlayTimeline = false
        compatIgnoreChunkAcks = false
        compatOverlayFrames = null
        compatInitSpecs = null
        compatInitNext = 0
        compatNextOverlayAt = -1L
        compatOverlayQueue.clear()
        compatOverlayActive = null
        compatOverlayFrame = 0
        compatPhoto = null
        compatPhotoStartedAt = -1L
        compatPhotoFrame = 0
        compatLastChunkAt = -1L
        compatLastPhotoStartedAt = -1L
        compatLastPhotoChunkCount = 0
        compatLastPhotoUserIntervalMs = 0L
        compatSentChunks = 0
        compatLastConfirmedThrough = -1
        compatAckGroups = 0
        compatInFlight = null
        compatWriteDeadline = -1L
        compatWakeFuture?.cancel(false)
        compatWakeFuture = null
        if (state == State.ACTIVE) state = State.IDLE
        lock.notifyAll()
    }

    private fun rescheduleCompatWakeLocked() {
        if (!compatClockEnabled) return
        compatWakeFuture?.cancel(false)
        compatWakeFuture = null
        if (!compatActive || compatFailed) return
        val now = clockMillis()
        var next = Long.MAX_VALUE
        val flight = compatInFlight
        if (flight != null) {
            if (compatWriteDeadline >= 0L) next = minOf(next, compatWriteDeadline)
        } else {
            if (compatNextOverlayAt >= 0L && compatOverlayQueue.isEmpty() && compatOverlayActive == null) {
                next = minOf(next, compatNextOverlayAt)
            }
            val photoActive = compatPhoto != null && compatPhotoStartedAt >= 0L
            if (photoActive) {
                val due = compatPhotoNextDueLocked(now)
                if (due != null) next = minOf(next, due)
            } else if (compatOverlayActive == null && compatOverlayQueue.isEmpty()) {
                val specs = compatInitSpecs
                if (specs != null && compatInitNext < specs.size && compatStartedAt >= 0L) {
                    next = minOf(next, compatStartedAt + specs[compatInitNext].offsetMs)
                }
                val photo = compatPhoto
                if (photo != null && compatPhotoAllowedAtLocked(photo) != Long.MAX_VALUE) {
                    val due = compatPhotoNextDueLocked(now)
                    if (due != null) next = minOf(next, due)
                }
            }
        }
        if (next == Long.MAX_VALUE) return
        val delay = (next - now).coerceAtLeast(1L)
        compatWakeFuture = NiuPlayCompatScheduler.schedule(delay) { onPlayCompatTimer() }
    }

    private fun onPlayCompatTimer() {
        var wake = false
        var abort: String? = null
        synchronized(lock) {
            if (!compatActive || compatFailed) return
            val now = clockMillis()
            val flight = compatInFlight
            if (flight != null && compatWriteDeadline >= 0L && now >= compatWriteDeadline) {
                val deferred = failPlayCompatLocked("系统写入超时", "系统写入超时（$writeCompletionTimeoutMillis ms）")
                if (!deferred) abort = "系统写入超时"
            } else if (flight == null) {
                prepareCompatOverlaysLocked(now)
                wake = true
            }
            rescheduleCompatWakeLocked()
        }
        if (wake) runCatching { provider.wake() }
        if (abort != null) abortOnce(abort)
    }

    private fun compatNavigationPromptActiveLocked(): Boolean =
        niuNavigationPromptEnabled && niuNavigationPrompt != null

    private fun compatOverlayIntervalMs(): Long = when {
        boundVersion !in setOf(20, 21) -> NiuBlePlayCompat.OVERLAY_INTERVAL_MS
        compatNavigationPromptActiveLocked() -> NIU_BLE_NAV_PROMPT_INTERVAL_MS
        niuNavigationPromptClearPending -> 500L
        boundVersion == 21 -> compatPolicy.overlayCleanupIntervalMs.toLong().coerceAtLeast(1_000L)
        else -> NiuBlePlayCompat.OVERLAY_INTERVAL_MS
    }

    private fun compatLegacyOverlayAllowedLocked(): Boolean = when {
        boundVersion == 21 -> compatPolicy.overlayCleanupEnabled &&
            navigationState == PhotoNavigationState.ENTERED
        boundVersion == 20 -> compatPlayTimeline
        else -> false
    }

    private fun compatOverlayAllowedLocked(): Boolean =
        compatNavigationPromptActiveLocked() || niuNavigationPromptClearPending ||
            compatLegacyOverlayAllowedLocked()

    private fun prepareCompatOverlaysLocked(now: Long) {
        if (!compatActive || compatNextOverlayAt < 0L || !compatOverlayAllowedLocked()) return
        if (now >= compatNextOverlayAt) {
            val due = compatNextOverlayAt
            val prompt = if (niuNavigationPromptEnabled) niuNavigationPrompt else null
            val clearOnly = prompt == null && niuNavigationPromptClearPending
            val (hour, minute) = localHourMinute()
            if (compatOverlayQueue.size < 4) {
                compatOverlayQueue.addLast(
                    CompatOverlayBatch(hour.coerceIn(0, 23), minute.coerceIn(0, 59), due, prompt),
                )
                if (clearOnly) niuNavigationPromptClearPending = false
                photoLog?.record(
                    when {
                        prompt != null -> "兼容调度 · 小牛导航提示排队 · 6 字段"
                        clearOnly -> "兼容调度 · 小牛导航提示清除排队"
                        boundVersion == 21 -> "兼容调度 · 21 导航覆盖层清理排队 · 6 字段"
                        else -> "兼容调度 · 导航覆盖层清理排队 · 4 帧"
                    },
                )
            } else {
                photoLog?.record("兼容调度 · 覆盖层清理队列已满，本次合并跳过")
            }
            do { compatNextOverlayAt += compatOverlayIntervalMs() } while (compatNextOverlayAt <= now)
        }
    }

    private fun moduleProtect(plaintext: ByteArray): ByteArray? =
        try {
            module?.protect(plaintext.copyOf())
        } catch (_: RuntimeException) {
            null
        }

    private fun compatProtectedFrame(header: ByteArray, plaintext: ByteArray): ByteArray? =
        NiuBlePlayCompat.encodeProtected(header, plaintext, ::moduleProtect)

    private fun compatStartIntervalMs(previousChunks: Int, userInterval: Long): Long =
        if (boundVersion == 21) {
            maxOf(userInterval.coerceAtLeast(0L), 0L)
        } else {
            NiuBlePlayCompat.startIntervalMs(previousChunks, userInterval, 0)
        }

    private fun compatPhotoAllowedAtLocked(job: CompatPhotoJob): Long {
        if (!compatActive || compatStartedAt < 0L) return Long.MAX_VALUE
        val specs = compatInitSpecs
        if (specs != null && compatInitNext < specs.size) return Long.MAX_VALUE
        val first = maxOf(job.submittedAt, compatStartedAt + compatPolicy.firstImageWaitMs.toLong())
        if (compatLastPhotoStartedAt < 0L) return first
        val previousChunks = compatLastPhotoChunkCount.coerceAtLeast(1)
        val userInterval = maxOf(compatLastPhotoUserIntervalMs, job.userIntervalMs)
        val interval = compatStartIntervalMs(previousChunks, userInterval)
        return maxOf(job.submittedAt, compatLastPhotoStartedAt + interval)
    }

    private fun compatPhotoNextDueLocked(now: Long): Long? {
        val job = compatPhoto ?: return null
        if (compatPhotoStartedAt < 0L) return compatPhotoAllowedAtLocked(job)
        return when (compatPhotoFrame) {
            0 -> compatPhotoAllowedAtLocked(job)
            1 -> compatPhotoStartedAt + compatPolicy.infoOffsetMs.toLong()
            2 -> compatPhotoStartedAt + compatPolicy.firstChunkOffsetMs.toLong()
            else -> compatLastChunkAt + compatPolicy.chunkIntervalMs.toLong()
        }
    }

    internal fun supportsPlayCompatTransfer(): Boolean =
        protocolVersion == NiuBlePlayCompat.PROTOCOL_VERSION && usesWindChannel && module != null

    internal fun supportsCompatTransfer(): Boolean =
        protocolVersion in setOf(20, 21) && usesWindChannel && module != null &&
            (protocolVersion != 21 || (module?.supportsV21 == true && mtu >= 26))

    internal fun playCompatAllowsNoResponse(requested: NiuBleWriteMode): Boolean =
        synchronized(lock) {
            requested == NiuBleWriteMode.NO_RESPONSE && compatActive && !compatFailed &&
                boundVersion in setOf(20, 21) && compatInFlight != null
        }

    internal fun submitPlayCompatTransfer(
        file: ByteArray,
        settings: NiuBleSettings,
        persistent: Boolean,
    ): NiuPlayCompatStartResult {
        val model = settings.photoOptions?.model
        val suppliedPolicy = settings.transferPolicy?.sanitized(boundVersion)
        if (suppliedPolicy != null && (policyModel != model || transferPolicy != suppliedPolicy)) {
            configureTransferPolicy(model, suppliedPolicy)
        }
        if (!compatShouldUse(model) || !supportsCompatTransfer()) {
            return NiuPlayCompatStartResult.Rejected("当前车型或协议不适用兼容调度")
        }
        val module = module ?: return NiuPlayCompatStartResult.Rejected("缺少已授权导航模块")
        if (!provider.hasNavigationProfile()) return NiuPlayCompatStartResult.Rejected("导航能力未就绪")
        if (provider.target !in 0..0xFF || provider.mtu !in 23..517) {
            return NiuPlayCompatStartResult.Rejected("蓝牙会话目标或 MTU 无效")
        }
        if (file.size > 9 * 1024) return NiuPlayCompatStartResult.Rejected("图片超过 9 KiB 上限")
        val checksum = module.checksum.resolve(boundVersion, file)
            ?: return NiuPlayCompatStartResult.Rejected("缺少明确校验能力")
        if (checksum.target != module.checksum.target || checksum.kind != module.checksum.kind) {
            return NiuPlayCompatStartResult.Rejected("校验目标或算法不一致")
        }
        val calculated = niuBlePayloadBudget(provider.mtu, boundVersion)
        val taskMtu = module.taskMtu
        val taskBudget = if (taskMtu != null) {
            when (val limits = niuBleNavigationBudget(taskMtu, boundVersion, provider.mtu - 3, settings.payloadLimit)) {
                is NiuBleNavigationBudgetResult.Usable -> minOf(calculated, limits.budget)
                is NiuBleNavigationBudgetResult.Rejected -> return NiuPlayCompatStartResult.Rejected(limits.reason)
            }
        } else if (settings.payloadLimit > 0) {
            minOf(settings.payloadLimit, calculated)
        } else calculated
        val budget = if (boundVersion == 21) minOf(taskBudget, NiuBleV21MaxPayload) else taskBudget
        val maxPayload = if (boundVersion == 21) NiuBleV21MaxPayload else NiuBleLegacyMaxPayload
        if (budget <= 0 || budget > maxPayload) {
            return NiuPlayCompatStartResult.Rejected("有效载荷预算无效")
        }
        if (settings.ackGroupSize <= 0 || settings.ackGroupSize > NiuBleImageFrame.MAX_CHUNKS_PER_GROUP) {
            return NiuPlayCompatStartResult.Rejected("分组大小无效")
        }
        val chunks = niuBleChunkCount(file.size, budget)
        if (chunks <= 0 || chunks > 0xFFFF) return NiuPlayCompatStartResult.Rejected("分片数无效")
        val metadata = niuBleMetadata(settings.imageWidth, settings.imageHeight, file.size)
        if (metadata.size != 12 || niuBleNavigationFileInfo(metadata, file.size) == null) {
            return NiuPlayCompatStartResult.Rejected("图片元数据无效")
        }
        val startEvent = NiuBleFileEvent.TransferStart(
            metadata = metadata,
            totalBytes = file.size,
            chunkCount = chunks,
            payloadBudget = budget,
            groupSize = settings.ackGroupSize,
            fileChecksum = checksum,
            writeMode = NiuBleWriteMode.ACKNOWLEDGED,
        )
        val startFrame = try { module.controlFrame(startEvent, 1) } catch (_: RuntimeException) { null }
            ?: return NiuPlayCompatStartResult.Rejected("开始传输帧编码失败")
        val infoFrame = try { module.controlFrame(startEvent, 2) } catch (_: RuntimeException) { null }
            ?: return NiuPlayCompatStartResult.Rejected("图片信息帧编码失败")
        if (startFrame.size > provider.mtu - 3 || infoFrame.size > provider.mtu - 3) {
            return NiuPlayCompatStartResult.Rejected("控制帧超过当前 MTU")
        }
        val chunkFrames = ArrayList<ByteArray>(chunks)
        for (index in 0 until chunks) {
            val from = index * budget
            val to = minOf(from + budget, file.size)
            val payload = file.copyOfRange(from, to)
            val frame = NiuBleImageFrame.chunk(boundVersion, provider.target, index, false, payload)
                ?: return NiuPlayCompatStartResult.Rejected("分片帧编码失败")
            val valid = if (boundVersion == 21) niuBleIsValidatedV21JpegChunk(frame)
            else niuBleIsValidatedLegacyJpegChunk(frame)
            if (!valid || frame.size > provider.mtu - 3) {
                return NiuPlayCompatStartResult.Rejected("分片校验失败")
            }
            chunkFrames += frame
        }
        val policy = effectivePolicyFor(model)
        if (boundVersion == 21 && policy.autoNavigationEntryExit &&
            synchronized(lock) { navigationState != PhotoNavigationState.ENTERED &&
                navigationState != PhotoNavigationState.MANUAL }
        ) {
            if (policyModel != model || transferPolicy != policy) {
                configureTransferPolicy(model, policy)
            }
            val preflight = prepareV21EntryPreflight()
            if (!preflight) {
                val reason = lastAckError ?: "导航入场失败"
                fail(reason)
                return NiuPlayCompatStartResult.Rejected(reason)
            }
        }
        val effectiveRefresh = maxOf(
            policy.refreshIntervalMs.toLong(),
            settings.photoOptions?.intervalMs(chunks)?.toLong() ?: 0L,
        ).coerceAtLeast(100L)

        var wake = false
        val rejected = synchronized(lock) {
            if (!compatShouldUse(model) || compatFailed && state == State.FAILED) return@synchronized "当前会话已停止，请重新连接"
            if (compatPhoto != null || compatResultId >= 0L && compatResult != null) return@synchronized "已有兼容图片发送在进行"
            if (!ready) return@synchronized (lastError ?: "会话未就绪")
            val now = clockMillis()
            if (!compatActive) {
                val playTimeline = boundVersion == 20 && model == NiuPhotoModel.PLAY
                val specs = if (playTimeline) {
                    val seconds = unixSeconds()
                    NiuBlePlayCompat.initializationSpecs(seconds)
                        ?: return@synchronized "当前时间戳无效"
                } else null
                compatPolicy = policy
                compatPlayTimeline = playTimeline
                compatStartedAt = now
                compatInitSpecs = specs
                compatInitNext = 0
                compatOverlayFrames = null
                val overlayAllowed = (niuNavigationPromptEnabled &&
                    (niuNavigationPrompt != null || niuNavigationPromptClearPending)) ||
                    (boundVersion == 21 && policy.overlayCleanupEnabled &&
                        navigationState == PhotoNavigationState.ENTERED) ||
                    (boundVersion == 20 && playTimeline && model == NiuPhotoModel.PLAY)
                compatNextOverlayAt = if (overlayAllowed) now + NiuBlePlayCompat.OVERLAY_FIRST_MS else -1L
                compatLastPhotoStartedAt = -1L
                compatLastPhotoChunkCount = 0
                compatLastPhotoUserIntervalMs = 0L
                compatOverlayQueue.clear()
                compatOverlayActive = null
                compatOverlayFrame = 0
                compatFailed = false
                compatAckGroups = 0
                compatLastConfirmedThrough = -1
                compatActive = true
                playCompatModel = model
            } else if (compatModel != model) {
                endCompatTimelineLocked()
                return@synchronized "车型配置已变化，已取消旧兼容任务"
            }
            compatModel = model
            compatJobSequence += 1L
            val id = compatJobSequence
            compatPhoto = CompatPhotoJob(
                id = id,
                file = file.copyOf(),
                settings = settings,
                startEvent = startEvent,
                startFrame = startFrame,
                infoFrame = infoFrame,
                chunkFrames = chunkFrames,
                chunkCount = chunks,
                payloadBudget = budget,
                persistent = persistent,
                userIntervalMs = effectiveRefresh,
                submittedAt = now,
            )
            compatPhotoStartedAt = -1L
            compatPhotoFrame = 0
            compatLastChunkAt = -1L
            compatSentChunks = 0
            compatLastConfirmedThrough = -1
            compatAckGroups = 0
            compatResult = null
            compatResultId = id
            photoTimedOut = false
            photoStartedAt = now
            state = State.ACTIVE
            lastError = null
            wake = true
            rescheduleCompatWakeLocked()
            null
        }
        if (rejected != null) return NiuPlayCompatStartResult.Rejected(rejected)
        if (wake) runCatching { provider.wake() }
        val id = synchronized(lock) { compatPhoto?.id ?: -1L }
        if (id < 0L) return NiuPlayCompatStartResult.Rejected(lastAckError ?: "兼容发送未启动")
        return NiuPlayCompatStartResult.Started(id)
    }

    private var playCompatModel: NiuPhotoModel? = null

    private fun compatPhotoPayloadFrameLocked(job: CompatPhotoJob, index: Int): ByteArray? =
        when (index) {
            0 -> job.startFrame
            1 -> job.infoFrame
            else -> job.chunkFrames.getOrNull(index - 2)
        }

    private fun nextPlayCompatWriteLocked(): NiuBleNavigationWrite? {
        if (!compatActive || compatFailed) return null
        if (compatInFlight != null) return null
        val now = clockMillis()
        prepareCompatOverlaysLocked(now)
        if (!providerReadyLocked()) {
            if (compatPhoto != null) {
                failPlayCompatLocked("会话失效", lastError ?: "车辆授权会话已变化", reliableFailure = false)
            } else {
                endCompatTimelineLocked()
            }
            return null
        }
        // An active photo owns the link as one atomic batch; periodic overlay work is
        // queued and runs only between photo batches.
        val activePhoto = compatPhoto
        if (activePhoto != null && compatPhotoStartedAt >= 0L) {
            return nextPlayCompatPhotoFrameLocked(activePhoto, now)
        }
        // Overlay cleanup is queued as a whole batch and never interleaves with photo frames.
        val specs = compatInitSpecs
        val nextInitDue = if (specs != null && compatInitNext < specs.size) {
            compatStartedAt + specs[compatInitNext].offsetMs
        } else Long.MAX_VALUE
        val overlayHeadDue = compatOverlayQueue.peekFirst()?.dueAt ?: Long.MAX_VALUE
        val initReadyNow = nextInitDue <= now
        val overlayReadyNow = compatOverlayActive != null || overlayHeadDue <= now
        if (compatOverlayActive == null && compatOverlayQueue.isNotEmpty() &&
            (!initReadyNow || overlayHeadDue <= nextInitDue)
        ) {
            compatOverlayActive = compatOverlayQueue.removeFirst()
            compatOverlayFrame = 0
        }
        compatOverlayActive?.let { batch ->
            val prompt = batch.prompt
            val frames: List<ByteArray>? = if (boundVersion == 21) {
                val fields = if (prompt != null) {
                    niuBleNiuNavigationFields21(prompt, niuBleNiuNavigationRoadBytesForMtu(mtu))
                } else NiuBlePlayCompat.overlayFields21(batch.hour, batch.minute)
                NiuBlePlayCompat.frames21(fields)
            } else if (prompt != null) {
                NiuBlePlayCompat.protectedFrames20(
                    niuBleNiuNavigationPayload(prompt),
                    ::moduleProtect,
                )
            } else {
                NiuBlePlayCompat.protectedFrames20(
                    NiuBlePlayCompat.overlayPlaintext(batch.hour, batch.minute),
                    ::moduleProtect,
                )
            }
            if (frames == null) {
                failPlayCompatLocked("导航提示", "小牛导航提示保护失败", reliableFailure = false)
                return null
            }
            val frame = frames.getOrNull(compatOverlayFrame) ?: run {
                compatOverlayActive = null
                compatOverlayFrame = 0
                null
            }
            if (frame != null) {
                if (frame.size > mtu - 3) {
                    failPlayCompatLocked("导航提示", "导航提示帧超过当前 MTU", reliableFailure = false)
                    return null
                }
                val flight = CompatInFlight(
                    kind = CompatKind.OVERLAY,
                    requestedMode = NiuBleWriteMode.NO_RESPONSE,
                    stage = if (prompt != null) "小牛导航提示 ${compatOverlayFrame + 1}/${frames.size}"
                    else "导航覆盖层清理 ${compatOverlayFrame + 1}/${frames.size}",
                    overlayFrame = compatOverlayFrame,
                    startedAt = now,
                )
                compatInFlight = flight
                compatWriteDeadline = now + writeCompletionTimeoutMillis
                rescheduleCompatWakeLocked()
                return NiuBleNavigationWrite(frame, flight.requestedMode)
            }
        }
        if (!initReadyNow && overlayReadyNow) {
            rescheduleCompatWakeLocked()
            return null
        }
        if (specs != null && compatInitNext < specs.size) {
            if (now >= nextInitDue) {
                val spec = specs[compatInitNext]
                val frame = compatProtectedFrame(spec.header, spec.plaintext) ?: run {
                    failPlayCompatLocked("初始化", "初始化帧保护失败 · ${spec.label}", reliableFailure = false)
                    return null
                }
                val flight = CompatInFlight(
                    kind = CompatKind.INIT,
                    requestedMode = NiuBleWriteMode.NO_RESPONSE,
                    stage = "初始化 · ${spec.label}",
                    initIndex = compatInitNext,
                    startedAt = now,
                )
                compatInFlight = flight
                compatWriteDeadline = now + writeCompletionTimeoutMillis
                rescheduleCompatWakeLocked()
                return NiuBleNavigationWrite(frame, flight.requestedMode)
            }
            rescheduleCompatWakeLocked()
            return null
        }
        val photo = compatPhoto ?: run {
            rescheduleCompatWakeLocked()
            return null
        }
        if (compatPhotoStartedAt < 0L) {
            val allowed = compatPhotoAllowedAtLocked(photo)
            if (now < allowed) {
                rescheduleCompatWakeLocked()
                return null
            }
            compatPhotoStartedAt = now
            compatLastPhotoStartedAt = now
            compatPhotoFrame = 1 // frame 0 is being handed off now; next frame is info
            val frame = compatPhotoPayloadFrameLocked(photo, 0) ?: run {
                failPlayCompatLocked("开始传输", "开始传输帧缺失", reliableFailure = false)
                return null
            }
            val flight = CompatInFlight(
                kind = CompatKind.PHOTO_START,
                requestedMode = NiuBleWriteMode.NO_RESPONSE,
                stage = "开始传输",
                startedAt = now,
            )
            compatInFlight = flight
            compatWriteDeadline = now + writeCompletionTimeoutMillis
            rescheduleCompatWakeLocked()
            return NiuBleNavigationWrite(frame, flight.requestedMode)
        }
        return nextPlayCompatPhotoFrameLocked(photo, now)
    }

    private fun nextPlayCompatPhotoFrameLocked(photo: CompatPhotoJob, now: Long): NiuBleNavigationWrite? {
        val due = when (compatPhotoFrame) {
            1 -> compatPhotoStartedAt + compatPolicy.infoOffsetMs.toLong()
            2 -> compatPhotoStartedAt + compatPolicy.firstChunkOffsetMs.toLong()
            else -> compatLastChunkAt + compatPolicy.chunkIntervalMs.toLong()
        }
        if (now < due) {
            rescheduleCompatWakeLocked()
            return null
        }
        val frame = compatPhotoPayloadFrameLocked(photo, compatPhotoFrame) ?: run {
            failPlayCompatLocked("分片发送", "图片帧缺失 · 索引 ${compatPhotoFrame}", reliableFailure = false)
            return null
        }
        val kind = when (compatPhotoFrame) {
            1 -> CompatKind.PHOTO_INFO
            else -> CompatKind.PHOTO_CHUNK
        }
        val stage = when (kind) {
            CompatKind.PHOTO_INFO -> "图片信息"
            else -> "分片 ${compatPhotoFrame - 2}/${photo.chunkCount}"
        }
        val flight = CompatInFlight(
            kind = kind,
            requestedMode = NiuBleWriteMode.NO_RESPONSE,
            stage = stage,
            chunkIndex = if (kind == CompatKind.PHOTO_CHUNK) compatPhotoFrame - 2 else -1,
            startedAt = now,
        )
        compatInFlight = flight
        compatWriteDeadline = now + writeCompletionTimeoutMillis
        rescheduleCompatWakeLocked()
        return NiuBleNavigationWrite(frame, flight.requestedMode)
    }

    private fun completeCompatPhotoLocked(success: Boolean, cancelled: Boolean, stage: String?, reason: String?) {
        val job = compatPhoto ?: return
        val previousChunks = compatSentChunks
        val result = NiuPlayCompatResult(
            success = success,
            cancelled = cancelled,
            byteCount = job.file.size,
            chunks = job.chunkCount,
            writtenChunks = compatSentChunks,
            ackGroups = compatAckGroups,
            businessConfirmed = success && compatLastConfirmedThrough >= job.chunkCount - 1,
            stage = stage,
            reason = reason,
        )
        compatResultId = job.id
        compatResult = result
        compatPhoto = null
        compatPhotoStartedAt = -1L
        compatPhotoFrame = 0
        compatLastChunkAt = -1L
        compatInFlight = null
        compatWriteDeadline = -1L
        compatIgnoreChunkAcks = false
        if (!job.persistent) {
            endCompatTimelineLocked()
            compatResultId = job.id
            compatResult = result
        } else {
            compatLastPhotoChunkCount = previousChunks.coerceAtLeast(1)
            compatLastPhotoUserIntervalMs = job.userIntervalMs
            rescheduleCompatWakeLocked()
        }
        lock.notifyAll()
    }

    private fun failPlayCompatLocked(stage: String, reason: String, reliableFailure: Boolean = true): Boolean {
        val job = compatPhoto
        if (job != null) {
            compatResultId = job.id
            compatResult = NiuPlayCompatResult(
                success = false,
                cancelled = false,
                byteCount = job.file.size,
                chunks = job.chunkCount,
                writtenChunks = compatSentChunks,
                ackGroups = compatAckGroups,
                businessConfirmed = false,
                stage = stage,
                reason = reason,
            )
        }
        if (reliableFailure && job != null) {
            compatFallbackStage = stage
            compatFallbackReason = reason
            compatFallbackDeferred = autoStandardFallbackBaseEligibleLocked(job.persistent)
        } else {
            compatFallbackDeferred = false
        }
        val deferred = compatFallbackDeferred
        lastError = reason
        compatIgnoreChunkAcks = false
        compatActive = false
        compatInitSpecs = null
        compatOverlayQueue.clear()
        compatOverlayActive = null
        compatPhoto = null
        compatInFlight = null
        compatWriteDeadline = -1L
        compatLastPhotoChunkCount = 0
        compatLastPhotoUserIntervalMs = 0L
        compatWakeFuture?.cancel(false)
        compatWakeFuture = null
        photoLog?.record("兼容调度失败 · 阶段：$stage · 原因：$reason · 已写 $compatSentChunks 片")
        if (deferred) {
            compatFailed = false
            state = State.IDLE
            lock.notifyAll()
            return true
        }
        compatFailed = true
        state = State.FAILED
        abortOnce(reason)
        lock.notifyAll()
        return false
    }

    private fun handlePlayCompatNotificationLocked(payload: ByteArray, generation: Long): Boolean {
        if (generation != connectionId || !compatActive && compatPhoto == null) return false
        if (compatFailed) return false
        val module = module ?: return false
        val bytes = payload
        if (boundVersion == 21) {
            for (child in 1..2) {
                NiuBleImageFrame.controlFailure21(bytes, boundTarget, child)?.let { reason ->
                    failPlayCompatLocked(if (child == 1) "开始传输" else "图片信息", reason)
                    return true
                }
            }
            val generic = NiuPhotoEntryReplyReader().accept(bytes)
            if (generic is NiuPhotoEntryReply.BusinessRejected) {
                failPlayCompatLocked("业务回执", "仪表明确拒绝（状态 ${generic.status}）")
                return true
            }
            if (generic is NiuPhotoEntryReply.Abnormal) {
                failPlayCompatLocked("业务回执", "仪表异常回执 0xC2（代码 ${generic.code}）")
                return true
            }
            val job = compatPhoto
            if (job != null && bytes.size in setOf(13, 14)) {
                val errorIndex = niuBleV21ChunkErrorIndex(bytes, boundTarget, 0x03)
                    ?: niuBleV21ChunkErrorIndex(bytes, boundTarget, 0x04)
                if (errorIndex != null && errorIndex in 0 until job.chunkCount) {
                    val subtype = bytes.getOrNull(6)?.toInt()?.and(0xFF) ?: 0
                    NiuBleImageFrame.chunkFailure21(bytes, boundTarget, subtype, errorIndex)?.let { reason ->
                        failPlayCompatLocked("业务回执", reason)
                        return true
                    }
                }
            }
            if (job != null && !compatIgnoreChunkAcks) {
                val parsed = NiuBleImageFrame.parseV21ChunkAck(bytes, boundTarget)
                if (parsed != null) {
                    val echoed = parsed.first
                    if (echoed !in 0 until job.chunkCount) return false
                    val inFlightChunk = compatInFlight
                        ?.takeIf { it.kind == CompatKind.PHOTO_CHUNK }
                        ?.chunkIndex ?: -1
                    val writtenOrInFlight = compatSentChunks > echoed ||
                        echoed == inFlightChunk
                    if (!writtenOrInFlight) return false
                    val groupStart = (echoed / job.settings.ackGroupSize * job.settings.ackGroupSize)
                    when (val decoded = niuBleDecodeInnerAck(
                        data = parsed.second,
                        connectionId = connectionId,
                        expectedThroughIndex = echoed.toLong(),
                        groupStart = groupStart,
                        groupEnd = echoed,
                    )) {
                        is NiuBleInnerAckResult.Accepted -> {
                            if (decoded.status == NiuBleAckStatusSuccess &&
                                decoded.ack.throughIndex > compatLastConfirmedThrough
                            ) {
                                compatLastConfirmedThrough = decoded.ack.throughIndex
                                compatAckGroups++
                            }
                            return true
                        }
                        is NiuBleInnerAckResult.Rejected -> {
                            failPlayCompatLocked("业务回执", decoded.reason, reliableFailure = false)
                            return true
                        }
                    }
                }
            }
            return false
        }
        // Explicit refusal on the init/status family: 01 C1/E1/C2/E2 00 ... checksum.
        if (bytes.size == 20 && bytes[0].toInt() == 1 && bytes[2].toInt() == 0 &&
            (bytes[19].toInt() and 0xFF) == (NiuBlePlayCompat.checksum(bytes, 19).toInt() and 0xFF)
        ) {
            val command = bytes[1].toInt() and 0xFF
            if (command in setOf(0xC1, 0xE1, 0xC2, 0xE2)) {
                failPlayCompatLocked("初始化", "仪表明确拒绝或异常（0x%02X）".format(command))
                return true
            }
        }
        if (bytes.size == 20 && bytes[0].toInt() == 1 && bytes[2].toInt() == 0) {
            val command = bytes[1].toInt() and 0xFF
            if (command == 0xCD || command == 0x8D) {
                for (child in 1..2) {
                    val body = NiuBleImageFrame.legacyControlBody(
                        boundVersion, boundTarget, child, bytes, command, module::unprotect,
                    ) ?: continue
                    val stage = if (child == 1) "开始传输" else "图片信息"
                    val status = if (command == 0x8D) module.controlStatus(child, body) else null
                    if (command == 0xCD || (status != null && status != 0)) {
                        failPlayCompatLocked(
                            stage,
                            if (command == 0xCD) "仪表异常回执 CD" else "仪表返回异常（状态 $status）",
                        )
                        return true
                    }
                    return true
                }
            }
        }
        // Chunk ACK is optional and recorded independently from write completion.
        // Only a verified .success status may confirm; missing is incomplete and an
        // explicit error status fails closed. Early/stale/duplicate replies never confirm.
        if (!compatIgnoreChunkAcks && bytes.size == 20 && bytes[0].toInt() == 0x04 &&
            (bytes[19].toInt() and 0xFF) == (NiuBlePlayCompat.checksum(bytes, 19).toInt() and 0xFF)
        ) {
            val echoed = ((bytes[1].toLong() and 0xFF) shl 24) or
                ((bytes[2].toLong() and 0xFF) shl 16) or
                ((bytes[3].toLong() and 0xFF) shl 8) or
                (bytes[4].toLong() and 0xFF)
            val job = compatPhoto
            if (job != null && echoed in 0L until job.chunkCount.toLong()) {
                val inFlightChunk = compatInFlight
                    ?.takeIf { it.kind == CompatKind.PHOTO_CHUNK }
                    ?.chunkIndex ?: -1
                val writtenOrInFlight = compatSentChunks.toLong() > echoed ||
                    echoed.toInt() == inFlightChunk
                if (!writtenOrInFlight) return false
                val groupStart = (echoed / job.settings.ackGroupSize * job.settings.ackGroupSize).toInt()
                when (val decoded = niuBleDecodeLegacyChunkAck(
                    frame = bytes,
                    connectionId = connectionId,
                    expectedThroughIndex = echoed.toInt(),
                    groupStart = groupStart,
                )) {
                    is NiuBleInnerAckResult.Accepted -> {
                        if (decoded.status == NiuBleAckStatusSuccess &&
                            decoded.ack.throughIndex > compatLastConfirmedThrough
                        ) {
                            compatLastConfirmedThrough = decoded.ack.throughIndex
                            compatAckGroups++
                        }
                        return true
                    }
                    is NiuBleInnerAckResult.Rejected -> {
                        failPlayCompatLocked("业务回执", decoded.reason, reliableFailure = false)
                        return true
                    }
                }
            }
        }
        return false
    }

    private fun niuBleV21ChunkErrorIndex(frame: ByteArray, target: Int, subtype: Int): Int? {
        val size = frame.size
        if (subtype !in setOf(0x03, 0x04)) return null
        if (size != 13 && size != 14) return null
        fun byte(at: Int) = frame[at].toInt() and 0xFF
        if (byte(0) != 0x5A || byte(1) != 0xA5 || byte(2) != 0 || byte(3) != size - 4) return null
        if (byte(5) != target || byte(6) != subtype) return null
        if (byte(size - 1) != 0x96) return null
        if ((niuBleAdditiveChecksum(frame, size - 2).toInt() and 0xFF) != byte(size - 2)) return null
        return ((byte(7) shl 24) or (byte(8) shl 16) or (byte(9) shl 8) or byte(10))
    }

    internal fun playCompatResultReady(id: Long): Boolean = synchronized(lock) {
        (compatResultId == id && compatResult != null) || (compatFailed && compatPhoto == null)
    }

    internal fun playCompatHasPendingWork(): Boolean = synchronized(lock) {
        compatActive || compatPhoto != null || compatInFlight != null ||
            compatOverlayActive != null || compatOverlayQueue.isNotEmpty() ||
            compatWakeFuture?.isCancelled == false
    }

    internal fun awaitPlayCompatResult(
        id: Long,
        cancelled: () -> Boolean,
    ): NiuPlayCompatResult? {
        synchronized(lock) {
            while (true) {
                if (compatResultId == id && compatResult != null) {
                    val result = compatResult
                    compatResult = null
                    compatResultId = -1L
                    return result
                }
                if (compatFailed && compatPhoto == null) {
                    return NiuPlayCompatResult(
                        success = false,
                        cancelled = false,
                        byteCount = 0,
                        chunks = 0,
                        writtenChunks = 0,
                        ackGroups = 0,
                        businessConfirmed = false,
                        stage = "兼容调度",
                        reason = lastError ?: "兼容调度失败",
                    )
                }
                if (cancelled()) {
                    if (state == State.EXITING && !exitFinished) {
                        return NiuPlayCompatResult(
                            success = false,
                            cancelled = true,
                            byteCount = 0,
                            chunks = 0,
                            writtenChunks = 0,
                            ackGroups = 0,
                            businessConfirmed = false,
                            stage = "已取消",
                            reason = "传输已取消",
                        )
                    }
                    endCompatTimelineLocked()
                    if (state != State.FAILED) state = State.CANCELLED
                    lastError = "传输已取消"
                    lock.notifyAll()
                    return NiuPlayCompatResult(
                        success = false,
                        cancelled = true,
                        byteCount = 0,
                        chunks = 0,
                        writtenChunks = 0,
                        ackGroups = 0,
                        businessConfirmed = false,
                        stage = "已取消",
                        reason = "传输已取消",
                    )
                }
                if (!providerReadyLocked()) {
                    failPlayCompatLocked("会话失效", lastError ?: "车辆授权会话已断开", reliableFailure = false)
                    continue
                }
                try {
                    lock.wait(50)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    lastError = "等待被中断"
                    return NiuPlayCompatResult(
                        success = false,
                        cancelled = false,
                        byteCount = 0,
                        chunks = 0,
                        writtenChunks = 0,
                        ackGroups = 0,
                        businessConfirmed = false,
                        stage = "等待",
                        reason = lastError,
                    )
                }
            }
        }
    }

    internal fun reservePhoto(log: NiuBleDiagnosticLog? = null): Boolean = synchronized(lock) {
        if (photoReserved || starting || !ready) return false
        photoReserved = true
        photoLog = log
        photoTimedOut = false
        true
    }

    internal fun resetNxt2PhotoStream() {
        synchronized(lock) { nxt2FirstPhotoPending = true }
    }

    internal fun nxt2FirstPhotoPending(): Boolean = synchronized(lock) { nxt2FirstPhotoPending }

    internal fun markNxt2FirstPhotoStarted() {
        synchronized(lock) { nxt2FirstPhotoPending = false }
    }

    internal fun configureNxt2Pacing(
        pacing: NiuBleNxt2PhotoPacing?,
        isCancelled: () -> Boolean = { false },
    ) {
        synchronized(lock) {
            nxt2Pacing = pacing
            nxt2Cancelled = isCancelled
        }
    }

    internal fun finishPhoto(
        success: Boolean,
        businessConfirmed: Boolean = success,
        failureReason: String? = null,
        preserveForAutoFallback: Boolean = false,
    ) {
        var record: (() -> Unit)? = null
        var abort = false
        var abortReason: String? = null
        synchronized(lock) {
            if (success && businessConfirmed && photoReserved && ready) {
                record = onFirstPhotoConfirmed
                onFirstPhotoConfirmed = null
            }
            if (!success && preserveForAutoFallback && autoFallbackDeferred) {
                photoStartedAt = null
                photoReserved = false
                photoLog = null
                nxt2Pacing = null
                nxt2Cancelled = { false }
                return@synchronized
            }
            val wasDeferred = !success && autoFallbackDeferred
            if (wasDeferred) autoFallbackDeferred = false
            val cancel = !success && (wasDeferred || (photoStartedAt != null && state == State.ACTIVE))
            if (cancel) {
                failLocked(failureReason ?: "图片任务未完成")
                abort = true
                abortReason = lastAckError ?: failureReason ?: "图片任务未完成"
            }
            photoStartedAt = null
            photoReserved = false
            photoLog = null
            nxt2Pacing = null
            nxt2Cancelled = { false }
            if (!abort) abort = cancel || photoTimedOut
        }
        if (abort) abortOnce(abortReason ?: lastAckError ?: "图片任务未完成")
        // Outside the BLE lock. Persistence is advisory and cannot fail a completed transfer.
        runCatching { record?.invoke() }
    }

    // One monotonic budget covers both controls, the payload and all retries.
    private fun remainingPhotoMillis(): Long =
        photoStartedAt?.let { photoBudgetMillis - (clockMillis() - it) } ?: Long.MAX_VALUE

    private fun expiredLocked(): Boolean {
        if (remainingPhotoMillis() > 0L) return false
        if (compatActive || compatPhoto != null || compatInFlight != null) {
            photoTimedOut = true
            if (compatPhoto != null) {
                failPlayCompatLocked("图片任务超过 4 秒", "兼容调度图片任务超过 4 秒 · 响应超时")
            } else {
                endCompatTimelineLocked()
            }
            return true
        }
        if (state == State.ACTIVE) {
            photoTimedOut = true
            val stage = when {
                !starting || control == 0 -> "图片分片或补发确认"
                !controlWritten -> controlLabel(control) + " · 等待系统写入完成"
                unmatchedReply -> controlLabel(control) + " · 收到回包但未通过校验"
                else -> controlLabel(control) + " · 系统写入完成，未收到仪表业务确认"
            }
            val noEarlierError = standardFailureKind == null ||
                standardFailureKind == NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT
            val imageStartOrInfo = preparation == null && control in 1..2 &&
                controlWritten && !controlAccepted && !unmatchedReply && noEarlierError
            val imageTail = control == 0 && tailCompleted && !groupAckRejected &&
                !unmatchedReply && noEarlierError
            if (imageStartOrInfo) {
                val label = controlLabel(control)
                if (deferStandardFailureLocked(
                        NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT,
                        label,
                        "$label · 仪表响应超时",
                    )
                ) {
                    return true
                }
                standardFailureKind = NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT
                standardFailureStage = label
                standardFailureReason = "$label · 仪表响应超时"
                standardBusinessTimeout = true
            } else if (imageTail) {
                val reason = "组尾业务回执超时"
                if (deferStandardFailureLocked(
                        NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT,
                        "组尾",
                        reason,
                    )
                ) {
                    return true
                }
                standardFailureKind = NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT
                standardFailureStage = "组尾"
                standardFailureReason = reason
                standardBusinessTimeout = true
            } else if (standardFailureKind == null) {
                standardFailureKind = when {
                    unmatchedReply -> NiuBleStandardFailureKind.MALFORMED
                    control in 3..4 -> NiuBleStandardFailureKind.OTHER
                    else -> NiuBleStandardFailureKind.OTHER
                }
                standardFailureStage = stage
                standardFailureReason = stage
            }
            failLocked("$stage（图片任务超过 ${photoBudgetMillis / 1000} 秒）· 响应超时")
        }
        return true
    }
    override val supportsMixedLegacyRetransmitAcks: Boolean
        get() = protocolVersion in setOf(10, 20)

    override val ready: Boolean
        get() = synchronized(lock) {
            // IDLE is the attachable state before the first TransferStart; FAILED and
            // CANCELLED stay unavailable until the provider replaces the session.
            (state == State.IDLE || state == State.ACTIVE) && providerReadyLocked()
        }

    /** Last local reject reason; kept for focused tests only. */
    val lastAckError: String?
        get() = synchronized(lock) { lastError }

    val terminalPhotoReason: String?
        get() = synchronized(lock) { lastError.takeIf { state == State.CANCELLED || state == State.FAILED } }

    /** Bounded queue depth used to prove backpressure without exposing frames. */
    val queuedWrites: Int
        get() = synchronized(lock) { queue.size }

    /** True only while a matching ACK arrived before the tail write callback. */
    internal val hasBufferedEarlyAck: Boolean
        get() = synchronized(lock) { earlyAck != null }

    /** True only after the acknowledged tail write callback succeeded. */
    internal val isTailCompleted: Boolean
        get() = synchronized(lock) { tailCompleted }

    /** True only while a matching command-05 reply arrived before its write callback. */
    internal val hasBufferedEarlyRetryAck: Boolean
        get() = synchronized(lock) { retryEarlyAck != null }

    /** True only after the acknowledged targeted retry write callback succeeded. */
    internal val isRetryCompleted: Boolean
        get() = synchronized(lock) { retryCompleted }

    /** One already-authorized legacy transfer at a time; a completed transfer may restart. */
    override fun send(event: NiuBleFileEvent): Boolean = when (event) {
        is NiuBleFileEvent.TransferStart -> begin(event)
        is NiuBleFileEvent.DataChunk -> enqueue(event)
        // The mixed path never sends a synthetic legacy confirmation write.
        is NiuBleFileEvent.ConfirmRequest -> false
    }

    private fun begin(start: NiuBleFileEvent.TransferStart): Boolean {
        if (!provider.hasNavigationProfile()) return false
        if (module != null && (start.fileChecksum?.target != provider.target ||
            start.fileChecksum.protocolVersion != protocolVersion ||
            start.fileChecksum.kind != checksumCapability?.kind ||
            start.totalBytes > 9 * 1024 || start.groupSize > NiuBleImageFrame.MAX_CHUNKS_PER_GROUP ||
            start.payloadBudget > mtu - 3 - (if (protocolVersion == 21) 15 else 8) ||
            // Actual v21 send path applies the measured 494-byte JPEG payload ceiling.
            (protocolVersion == 21 && start.payloadBudget > NiuBleV21MaxPayload))) return false
        if (provider.target !in 0..0xFF) return false
        if (provider.mtu !in 23..517) return false
        if (start.chunkCount <= 0 || start.payloadBudget <= 0 || start.groupSize <= 0) return false
        if (start.payloadBudget > NiuBleLegacyMaxPayload) return false
        if (start.totalBytes <= 0) return false
        if (start.chunkCount != niuBleChunkCount(start.totalBytes, start.payloadBudget)) return false
        if (niuBleNavigationFileInfo(start.metadata, start.totalBytes) == null) return false
        synchronized(lock) {
            if (starting || !ready || synchronizingBaudRate || inFlight != null || queue.isNotEmpty()) return false
            starting = true
            abortNotified = false
            photoBudgetMillis = 4_000L
            if (photoReserved) photoStartedAt = clockMillis()
            state = State.ACTIVE
            totalChunks = start.chunkCount
            payloadBudget = start.payloadBudget
            groupSize = start.groupSize
            sentIndexes.clear()
            expectedTailIndex = -1
            tailInFlight = false
            tailCompleted = false
            ackDeadline = -1L
            earlyAck = null
            deliveredAck = null
            clearRetryLocked()
            lastError = null
            groupAckRejected = false
            standardFailureKind = null
            standardFailureStage = null
            standardFailureReason = null
            standardBusinessTimeout = false
        }
        val blocker = try { module?.let { startup.blocked(it, request = true) } }
            catch (_: RuntimeException) { "导航准备失败，请重新连接" }
        if (blocker != null) {
            synchronized(lock) {
                starting = false
                if (state == State.ACTIVE) {
                    state = State.IDLE
                    photoStartedAt = null
                    lastError = blocker
                }
            }
            return false
        }
        val accepted = try {
            if (module == null) provider.beginTransfer(start)
            else prepareNavigation(module) && ensureV21NavigationEntry(module) &&
                exchange(start, module, 1) &&
                awaitNxt2InfoWindow(module) && exchange(start, module, 2)
        } catch (_: RuntimeException) {
            false
        }
        synchronized(lock) {
            if (accepted && state == State.ACTIVE && providerReadyLocked()) {
                starting = false
                return true
            }
        }
        if (synchronized(lock) { autoFallbackDeferred }) {
            return false
        }
        val failure = lastAckError ?: (controlLabel(control) + "未确认或已断线")
        fail(failure)
        abortOnce(failure)
        return false
    }

    private fun providerOwnedLocked(): Boolean = try {
        provider.isReady() && provider.navigationModule === module &&
            module?.checksum == checksumCapability && module?.taskMtu == navigationTaskMtu &&
            boundId == provider.connectionId && boundMtu == provider.mtu &&
            boundTarget == provider.target && boundVersion == provider.protocolVersion &&
            provider.hasNavigationProfile()
    } catch (_: RuntimeException) {
        false
    }

    private fun restoreIdleAfterPreflightLocked() {
        entryActive = false
        entryWritten = false
        entryPendingReply = null
        entryReply = null
        entryWriteDeadline = -1L
        entryReplyDeadline = -1L
        navigationReplyReader.reset()
        queue.clear()
        inFlight = null
        control = 0
        preparation = null
        starting = false
        photoStartedAt = null
        if (state == State.ACTIVE) state = State.IDLE
        lock.notifyAll()
    }

    private fun prepareV21EntryPreflight(): Boolean {
        val codec = module ?: return true
        synchronized(lock) {
            if (state == State.CANCELLED || state == State.FAILED || state == State.EXITING) {
                lastError = lastError ?: "导航入场 · 当前会话已停止"
                return false
            }
            if (state != State.IDLE) {
                lastError = "导航入场 · 当前会话正忙"
                return false
            }
            if (!providerReadyLocked()) {
                lastError = "导航入场 · 车辆授权或连接已变化"
                return false
            }
            state = State.ACTIVE
            starting = true
            abortNotified = false
            lastError = null
        }
        val ok = ensureV21NavigationEntry(codec, restoreIdleAfter = true)
        if (!ok) {
            synchronized(lock) { starting = false }
        }
        return ok
    }

    /**
     * Protocol 21 only, optional (default off): submit the single navigation-entry field
     * write before the first image of this authorized session. Explicit rejection fails
     * closed with its status; a completed system write without a business reply falls back
     * to manual entry after the bounded 1500 ms window (no retry and no exit write later).
     * Unknown bus is never probed.
     */
    private fun ensureV21NavigationEntry(
        codec: NiuBleNavigationModule,
        restoreIdleAfter: Boolean = false,
    ): Boolean {
        val wind = codec as? NiuWindPhotoChannel ?: return true
        if (boundVersion != 21) return true
        if (!transferPolicy.autoNavigationEntryExit) return true
        var canBus: Boolean? = null
        var savedPhotoStart: Long? = null
        var fallback = false
        var accepted = false
        var failure: String? = null
        synchronized(lock) {
            when (navigationState) {
                PhotoNavigationState.ENTERED, PhotoNavigationState.MANUAL -> {
                    if (restoreIdleAfter) restoreIdleAfterPreflightLocked()
                    return true
                }
                PhotoNavigationState.STOPPED -> navigationState = PhotoNavigationState.NOT_STARTED
                PhotoNavigationState.NOT_STARTED -> Unit
            }
            canBus = wind.navigationCanBus
            val bus = canBus
            if (bus == null) {
                navigationState = PhotoNavigationState.MANUAL
                lateEntryReplyLogged = false
                photoLog?.record("导航入场 · " + NiuPhotoEntryFrame.UNKNOWN_BUS_HINT)
                if (restoreIdleAfter) restoreIdleAfterPreflightLocked()
                return true
            }
            val frame = wind.navigationEntryFrame(NiuPhotoEntryAction.START)
            if (frame == null) {
                lastError = "导航入场不可用：车辆授权已失效或连接已变化"
                return false
            }
            if (frame.size > mtu - 3) {
                lastError = "导航入场帧超出当前 MTU"
                return false
            }
            savedPhotoStart = photoStartedAt
            photoStartedAt = null
            entryActive = true
            entryWritten = false
            entryPendingReply = null
            entryReply = null
            entryWriteDeadline = clockMillis() + writeCompletionTimeoutMillis
            entryReplyDeadline = -1L
            navigationReplyReader.reset()
            queue.addLast(
                PendingWrite(
                    index = -1,
                    frame = frame,
                    mode = NiuBleWriteMode.ACKNOWLEDGED,
                    isTail = false,
                    entryAction = NiuPhotoEntryAction.START,
                ),
            )
            photoLog?.record("导航入场 · 总线 ${NiuPhotoEntryFrame.busLabel(bus)} · 等待写入和仪表确认")
        }
        runCatching { provider.wake() }
        synchronized(lock) {
            while (state == State.ACTIVE && providerOwnedLocked()) {
                val reply = entryReply
                if (reply != null) {
                    when (reply) {
                        NiuPhotoEntryReply.Accepted -> {
                            navigationState = PhotoNavigationState.ENTERED
                            lateEntryReplyLogged = false
                            photoLog?.record(
                                "导航入场 · 总线 ${NiuPhotoEntryFrame.busLabel(canBus == true)} · " +
                                    "仪表已确认（本会话首次传图前仅提交一次）",
                            )
                            accepted = true
                        }
                        is NiuPhotoEntryReply.BusinessRejected ->
                            failure = NiuPhotoEntryFrame.rejectionMessage(NiuPhotoEntryAction.START, reply.status)
                        is NiuPhotoEntryReply.Abnormal ->
                            failure = NiuPhotoEntryFrame.abnormalMessage(NiuPhotoEntryAction.START, reply.code)
                        is NiuPhotoEntryReply.Malformed ->
                            failure = NiuPhotoEntryFrame.malformedMessage(NiuPhotoEntryAction.START, reply.reason)
                        else -> failure = NiuPhotoEntryFrame.malformedMessage(NiuPhotoEntryAction.START, "回执无效")
                    }
                    break
                }
                val now = clockMillis()
                if (!entryWritten) {
                    val remaining = entryWriteDeadline - now
                    if (remaining <= 0L) {
                        failure = "导航入场 · 系统写入超时"
                        break
                    }
                    waitLocked(remaining)
                } else {
                    val remaining = entryReplyDeadline - now
                    if (remaining <= 0L) {
                        navigationState = PhotoNavigationState.MANUAL
                        entryTimedOutFallback = true
                        lateEntryReplyLogged = false
                        fallback = true
                        photoLog?.record(
                            "导航入场 · 未收到仪表业务回执（$entryReplyTimeoutMillis ms），已回退手动入场传图，不再重试",
                        )
                        break
                    }
                    waitLocked(remaining)
                }
            }
            if (accepted || fallback) {
                entryActive = false
                entryWritten = false
                entryPendingReply = null
                entryReply = null
                entryWriteDeadline = -1L
                entryReplyDeadline = -1L
                navigationReplyReader.reset()
                if (savedPhotoStart != null) photoStartedAt = clockMillis()
                if (restoreIdleAfter) restoreIdleAfterPreflightLocked()
            } else {
                if (failure == null) {
                    failure = if (state == State.ACTIVE) "导航入场已取消"
                    else lastError ?: "导航入场已取消"
                }
                entryActive = false
                entryWritten = false
                entryPendingReply = null
                entryReply = null
                entryWriteDeadline = -1L
                entryReplyDeadline = -1L
                navigationReplyReader.reset()
                lastError = failure
            }
            lock.notifyAll()
        }
        return failure == null && (accepted || fallback)
    }

    private fun awaitNxt2InfoWindow(codec: NiuBleNavigationModule): Boolean {
        val pacing = synchronized(lock) { nxt2Pacing } ?: return true
        if (boundVersion != 21 || !codec.supportsV21) return true
        val cancelled = synchronized(lock) { nxt2Cancelled }
        val completed = pacing.awaitImageInfo(
            isCancelled = { cancelled() || Thread.currentThread().isInterrupted },
            valid = { synchronized(lock) { state == State.ACTIVE && providerReadyLocked() } },
        )
        if (completed) return true
        val reason = when {
            cancelled() || Thread.currentThread().isInterrupted -> "传输已取消"
            else -> synchronized(lock) { lastError } ?: "文件会话已断开或身份变化"
        }
        synchronized(lock) {
            if (state == State.ACTIVE) failLocked(reason)
            else if (lastError == null) lastError = reason
        }
        return false
    }

    private fun prepareNavigation(codec: NiuBleNavigationModule): Boolean {
        if (navigationPrepared || codec !is NiuWindPhotoChannel || boundVersion != 20) return true
        for (stage in NiuWindPhotoChannel.Preparation.entries) {
            val frame = codec.prepareFrame(stage) ?: return false
            if (!exchangeFrame(frame, 3 + stage.ordinal, stage)) return false
        }
        navigationPrepared = true
        return true
    }

    private fun exchange(start: NiuBleFileEvent.TransferStart, codec: NiuBleNavigationModule, child: Int): Boolean {
        return exchangeFrame(codec.controlFrame(start, child) ?: return false, child, null)
    }

    private fun exchangeFrame(frame: ByteArray, child: Int, stage: NiuWindPhotoChannel.Preparation?): Boolean {
        val exchangeStarted = clockMillis()
        synchronized(lock) {
            if (!ready || state != State.ACTIVE || frame.size > mtu - 3) return false
            preparation = stage
            control = child
            unmatchedReply = false
            photoLog?.record(controlLabel(child) + " · 等待写入和仪表确认")
            controlWritten = false
            controlAccepted = false
            queue.addLast(PendingWrite(-child, frame, NiuBleWriteMode.ACKNOWLEDGED, false))
        }
        val deadline = clockMillis() + writeCompletionTimeoutMillis
        provider.wake()
        synchronized(lock) {
            while (state == State.ACTIVE && providerReadyLocked()) {
                val remaining = deadline - clockMillis()
                if (remaining <= 0) {
                    val label = controlLabel(child)
                    val imageExchange = stage == null && child in 1..2
                    val reason = label + if (controlWritten) " · 仪表响应超时" else " · 系统写入超时"
                    if (imageExchange && controlWritten && !unmatchedReply && deferStandardFailureLocked(
                            NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT,
                            label,
                            reason,
                        )
                    ) {
                        control = 0
                        preparation = null
                        return false
                    }
                    if (standardFailureKind == null || standardFailureKind == NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT) {
                        standardFailureKind = when {
                            !controlWritten -> NiuBleStandardFailureKind.WRITE_FAILURE
                            !imageExchange -> NiuBleStandardFailureKind.OTHER
                            unmatchedReply -> NiuBleStandardFailureKind.MALFORMED
                            else -> NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT
                        }
                        standardFailureStage = label
                        standardFailureReason = reason
                    }
                    failLocked(reason)
                    return false
                }
                if (controlWritten && controlAccepted) {
                    photoLog?.record(
                        controlLabel(child) + " · 业务回执匹配 · 耗时 " +
                            (clockMillis() - exchangeStarted).coerceAtLeast(0L) + " ms",
                    )
                    control = 0
                    preparation = null
                    return true
                }
                waitLocked(remaining)
            }
            return false
        }
    }

    private fun enqueue(chunk: NiuBleFileEvent.DataChunk): Boolean {
        val targetedRetry = synchronized(lock) {
            if (starting) return false
            chunk.index in sentIndexes
        }
        if (targetedRetry) return enqueueTargetedRetry(chunk)
        var isTail = false
        var enqueued = false
        var failure: String? = null
        synchronized(lock) {
            if (state != State.ACTIVE || !providerReadyLocked()) return false
            if (retryExpectedIndex >= 0 || retryInFlight || retryCompleted) return false
            if (chunk.index !in 0 until totalChunks) return false
            if (chunk.payload.isEmpty() || chunk.payload.size > payloadBudget) return false
            val maxPayload = if (protocolVersion == 21) NiuBleV21MaxPayload else NiuBleLegacyMaxPayload
            if (chunk.payload.size > maxPayload) return false
            val groupStart = (chunk.index / groupSize) * groupSize
            val groupEnd = minOf(groupStart + groupSize - 1, totalChunks - 1)
            isTail = chunk.index == groupEnd
            if (chunk.index == groupStart) {
                // Drop any stale notification from the previous group before the new tail
                // is even on the wire.
                expectedTailIndex = -1
                tailInFlight = false
                tailCompleted = false
                ackDeadline = -1L
                earlyAck = null
                deliveredAck = null
                clearRetryLocked()
                groupAckRejected = false
            }
            val retransmit = !sentIndexes.add(chunk.index)
            val frame = NiuBleImageFrame.chunk(
                version = protocolVersion,
                target = provider.target,
                index = chunk.index,
                retransmit = retransmit,
                payload = chunk.payload,
            ) ?: return false
            if (protocolVersion == 21) {
                if (!niuBleIsValidatedV21JpegChunk(frame)) return false
            } else if (!niuBleIsValidatedLegacyChunk(frame)) {
                return false
            }
            val requestedMode = if (isTail) NiuBleWriteMode.ACKNOWLEDGED else chunk.writeMode
            val mode = niuBleAuthorizedWriteMode(
                requested = requestedMode,
                protocolVersion = protocolVersion,
                supportsNoResponse = true,
                frame = frame,
            )
            val deadline = clockMillis() + writeCompletionTimeoutMillis
            while (queue.size >= queueCapacity && state == State.ACTIVE) {
                val remaining = deadline - clockMillis()
                if (remaining <= 0L) {
                    failLocked("写入队列已满")
                    break
                }
                waitLocked(remaining)
            }
            if (state == State.ACTIVE) {
                queue.addLast(PendingWrite(chunk.index, frame, mode, isTail))
                if (isTail) expectedTailIndex = chunk.index
                enqueued = true
            } else {
                failure = lastError
            }
        }
        if (!enqueued) {
            if (failure != null && !synchronized(lock) { autoFallbackDeferred }) abortOnce(failure)
            return false
        }
        runCatching { provider.wake() }
        if (!isTail) return synchronized(lock) { state == State.ACTIVE }
        // The acknowledged tail write must complete first; only then may the caller start
        // the business-ACK deadline. A notification that arrived earlier stays buffered.
        val completed = awaitTailCompletion()
        if (!completed) {
            val deferred = synchronized(lock) { autoFallbackDeferred }
            val reason = synchronized(lock) { lastError } ?: "组尾写入失败"
            if (!deferred) abortOnce(reason)
        }
        return completed
    }

    private fun awaitTailCompletion(): Boolean {
        synchronized(lock) {
            val deadline = clockMillis() + writeCompletionTimeoutMillis
            while (state == State.ACTIVE && !tailCompleted) {
                val remaining = deadline - clockMillis()
                if (remaining <= 0L) {
                    standardFailureKind = NiuBleStandardFailureKind.WRITE_FAILURE
                    standardFailureStage = "组尾"
                    standardFailureReason = "组尾写入超时"
                    failLocked("组尾写入超时")
                    return false
                }
                waitLocked(remaining)
            }
            return state == State.ACTIVE && tailCompleted
        }
    }

    /**
     * Serializes one receiver-reported missing JPEG chunk: emit exactly one acknowledged
     * command-05 frame, wait for its link completion, then leave the matching 05 reply
     * expected until [receiveAck] consumes and resets it.
     */
    private fun enqueueTargetedRetry(chunk: NiuBleFileEvent.DataChunk): Boolean {
        synchronized(lock) {
            if (state != State.ACTIVE || !providerReadyLocked()) return false
            if (!supportsGroupTailBusinessAcks && !supportsMixedLegacyRetransmitAcks) return false
            if (chunk.index !in 0 until totalChunks) return false
            if (chunk.payload.isEmpty() || chunk.payload.size > payloadBudget) return false
            val maxPayload = if (protocolVersion == 21) NiuBleV21MaxPayload else NiuBleLegacyMaxPayload
            if (chunk.payload.size > maxPayload) return false
            if (chunk.index !in sentIndexes) return false
            if (retryExpectedIndex >= 0 || retryInFlight || retryCompleted ||
                retryEarlyAck != null || retryDeliveredAck != null
            ) {
                return false
            }
            if (inFlight != null || queue.isNotEmpty()) return false
            val frame = NiuBleImageFrame.chunk(
                version = protocolVersion,
                target = provider.target,
                index = chunk.index,
                retransmit = true,
                payload = chunk.payload,
            ) ?: return false
            if (protocolVersion == 21) {
                if (!niuBleIsValidatedV21ChunkFrame(frame, 0x04)) return false
            } else {
                if (!niuBleIsValidatedLegacyChunk(frame)) return false
                if (niuBleIsValidatedLegacyJpegChunk(frame)) return false
                if ((frame[0].toInt() and 0xFF) != NiuBleLegacyRetransmitAckCommand) return false
            }
            val mode = niuBleAuthorizedWriteMode(
                requested = NiuBleWriteMode.ACKNOWLEDGED,
                protocolVersion = protocolVersion,
                supportsNoResponse = true,
                frame = frame,
            )
            if (mode != NiuBleWriteMode.ACKNOWLEDGED) return false
            // A retry reply must never be confused with the normal 04 tail expectation.
            expectedTailIndex = -1
            tailInFlight = false
            tailCompleted = false
            ackDeadline = -1L
            earlyAck = null
            deliveredAck = null
            retryExpectedIndex = chunk.index
            retryExpectedCommand = NiuBleLegacyRetransmitAckCommand
            retryInFlight = false
            retryCompleted = false
            retryDeadline = clockMillis() + writeCompletionTimeoutMillis
            retryEarlyAck = null
            retryDeliveredAck = null
            queue.addLast(
                PendingWrite(
                    index = chunk.index,
                    frame = frame,
                    mode = mode,
                    isTail = false,
                    isTargetedRetry = true,
                ),
            )
        }
        runCatching { provider.wake() }
        val completed = awaitRetryWriteCompletion()
        if (!completed) {
            val reason = synchronized(lock) { lastError } ?: "重传写入失败"
            abortOnce(reason)
        }
        return completed
    }

    private fun awaitRetryWriteCompletion(): Boolean {
        synchronized(lock) {
            val deadline = clockMillis() + writeCompletionTimeoutMillis
            while (state == State.ACTIVE && !retryCompleted) {
                val remaining = deadline - clockMillis()
                if (remaining <= 0L) {
                    standardFailureKind = NiuBleStandardFailureKind.WRITE_FAILURE
                    standardFailureStage = "补发"
                    standardFailureReason = "重传写入超时"
                    failLocked("重传写入超时")
                    return false
                }
                waitLocked(remaining)
            }
            return state == State.ACTIVE && retryCompleted
        }
    }

    internal fun updateNiuNavigationPrompt(enabled: Boolean, prompt: NiuBleNiuNavigationPrompt?) {
        var wake = false
        var reschedule = false
        synchronized(lock) {
            val now = clockMillis()
            val effective = if (enabled) prompt else null
            val wasActive = niuNavigationPromptWasActive
            niuNavigationPromptEnabled = enabled
            niuNavigationPrompt = effective
            if (effective != null) {
                niuNavigationPromptWasActive = true
                niuNavigationPromptClearPending = false
                if (compatActive && (!wasActive || compatNextOverlayAt < 0L ||
                        compatNextOverlayAt > now + NIU_BLE_NAV_PROMPT_INTERVAL_MS)
                ) {
                    compatNextOverlayAt = now + 120L
                    reschedule = true
                }
            } else {
                if (wasActive) {
                    niuNavigationPromptClearPending = true
                    if (compatActive && (compatNextOverlayAt < 0L ||
                            compatNextOverlayAt > now + 120L)
                    ) {
                        compatNextOverlayAt = now + 120L
                        reschedule = true
                    }
                }
                niuNavigationPromptWasActive = false
            }
            if (reschedule && compatActive && !compatFailed) {
                rescheduleCompatWakeLocked()
                wake = true
            }
        }
        if (wake) runCatching { provider.wake() }
    }

    private fun buildNiuNavigationPromptFramesLocked(
        prompt: NiuBleNiuNavigationPrompt,
    ): List<ByteArray>? = when {
        boundVersion == 21 && v21Photo ->
            NiuBlePlayCompat.frames21(
                niuBleNiuNavigationFields21(prompt, niuBleNiuNavigationRoadBytesForMtu(mtu)),
            )
        boundVersion == 20 ->
            NiuBlePlayCompat.protectedFrames20(niuBleNiuNavigationPayload(prompt), ::moduleProtect)
        else -> null
    }

    private fun buildNiuNavigationCleanupFramesLocked(): List<ByteArray>? {
        val (hour, minute) = localHourMinute()
        val safeHour = hour.coerceIn(0, 23)
        val safeMinute = minute.coerceIn(0, 59)
        return when {
            boundVersion == 21 && v21Photo ->
                NiuBlePlayCompat.overlayFrames21(safeHour, safeMinute)
            boundVersion == 20 ->
                NiuBlePlayCompat.protectedFrames20(
                    NiuBlePlayCompat.overlayPlaintext(safeHour, safeMinute),
                    ::moduleProtect,
                )
            else -> null
        }
    }

    /**
     * Standard (non-compatibility) path: sends one whole real navigation prompt block or
     * one cleanup block between image transfers. Call only from the single image worker
     * thread, never concurrently with a transfer. Returns true only when every frame write
     * completed; failures or timeouts drop this block without aborting the photo session.
     */
    internal fun sendNiuNavigationPromptIfDue(
        enabled: Boolean,
        prompt: NiuBleNiuNavigationPrompt?,
    ): Boolean {
        updateNiuNavigationPrompt(enabled, prompt)
        synchronized(lock) {
            if (compatActive || compatFailed) return false
            if (state != State.ACTIVE || !providerReadyLocked()) return false
            if (inFlight != null || queue.isNotEmpty() || starting || entryActive ||
                stdNaviFrames != null
            ) return false
            if (boundVersion !in setOf(20, 21)) return false
            val effective = if (enabled) prompt else null
            val now = clockMillis()
            val wantPrompt = effective != null
            val wantClear = effective == null && niuNavigationPromptClearPending
            if (!wantPrompt && !wantClear) return false
            if (wantPrompt &&
                now - niuNavigationPromptLastSentAt in 0L until NIU_BLE_NAV_PROMPT_INTERVAL_MS
            ) return false
            if (!wantPrompt &&
                now - niuNavigationPromptLastCleanupAt in 0L until NIU_BLE_NAV_PROMPT_CLEAR_COOLDOWN_MS
            ) return false
            val built = if (wantPrompt) {
                buildNiuNavigationPromptFramesLocked(effective!!) ?: return false
            } else {
                buildNiuNavigationCleanupFramesLocked() ?: return false
            }
            if (built.isEmpty() || built.any { it.size > mtu - 3 }) return false
            if (wantPrompt) {
                niuNavigationPromptLastSentAt = now
            } else {
                niuNavigationPromptLastCleanupAt = now
                niuNavigationPromptClearPending = false
            }
            tailCompleted = false
            expectedTailIndex = -1
            ackDeadline = -1L
            earlyAck = null
            deliveredAck = null
            groupAckRejected = false
            clearRetryLocked()
            stdNaviFrames = built
            stdNaviFrameIndex = 0
            stdNaviInFlight = -1
            stdNaviDone = false
            stdNaviFailed = false
            stdNaviDeadline = now + writeCompletionTimeoutMillis
        }
        runCatching { provider.wake() }
        synchronized(lock) {
            while (state == State.ACTIVE && stdNaviFrames != null && providerReadyLocked()) {
                if (stdNaviFailed) break
                val remaining = stdNaviDeadline - clockMillis()
                if (remaining <= 0L) {
                    stdNaviFailed = true
                    stdNaviFrames = null
                    stdNaviInFlight = -1
                    break
                }
                waitLocked(remaining)
            }
            val ok = stdNaviDone && !stdNaviFailed
            stdNaviFrames = null
            stdNaviInFlight = -1
            stdNaviDone = false
            stdNaviFailed = false
            tailCompleted = false
            expectedTailIndex = -1
            ackDeadline = -1L
            earlyAck = null
            deliveredAck = null
            lock.notifyAll()
            return ok
        }
    }

    private fun handleStdNaviWriteCompleted(mode: NiuBleWriteMode, success: Boolean) {
        var wake = false
        synchronized(lock) {
            if (stdNaviInFlight < 0) return
            if (mode != NiuBleWriteMode.NO_RESPONSE && mode != NiuBleWriteMode.ACKNOWLEDGED) return
            stdNaviInFlight = -1
            if (!success) {
                stdNaviFailed = true
                stdNaviFrames = null
                lock.notifyAll()
                return
            }
            val frames = stdNaviFrames
            if (frames == null) {
                lock.notifyAll()
                return
            }
            stdNaviFrameIndex++
            if (stdNaviFrameIndex >= frames.size) {
                stdNaviDone = true
                stdNaviFrames = null
                lock.notifyAll()
            } else {
                stdNaviDeadline = clockMillis() + writeCompletionTimeoutMillis
                lock.notifyAll()
                wake = true
            }
        }
        if (wake) runCatching { provider.wake() }
    }

    override fun nextWrite(): NiuBleNavigationWrite? {
        var exitFailure: String? = null
        var exitAbort = false
        val write = synchronized(lock) {
            if (state == State.EXITING) {
                if (inFlight != null) return@synchronized null
                val next = exitPending ?: return@synchronized null
                if (!providerOwnedLocked()) {
                    exitFailure = "导航退出 · 车辆授权或会话所有权已失效，未发送退出"
                    exitAbort = finishNavigationExitLocked(exitFailure)
                    return@synchronized null
                }
                exitPending = null
                inFlight = next
                exitWritten = false
                exitWriteDeadline = clockMillis() + writeCompletionTimeoutMillis
                return@synchronized next.navigationWrite()
            }
            if (compatActive || compatFailed && compatResultId >= 0L) {
                return@synchronized nextPlayCompatWriteLocked()
            }
            if (state != State.ACTIVE || !providerReadyLocked() || inFlight != null) {
                return@synchronized null
            }
            val naviFrames = stdNaviFrames
            if (naviFrames != null) {
                val index = stdNaviFrameIndex
                if (index >= naviFrames.size) {
                    stdNaviFrames = null
                    stdNaviDone = true
                    lock.notifyAll()
                    return@synchronized null
                }
                stdNaviInFlight = index
                stdNaviDeadline = clockMillis() + writeCompletionTimeoutMillis
                return@synchronized NiuBleNavigationWrite(
                    naviFrames[index],
                    NiuBleWriteMode.ACKNOWLEDGED,
                )
            }
            if (queue.isEmpty()) return@synchronized null
            val blocker = try { module?.let { startup.blocked(it, request = false) } }
                catch (_: RuntimeException) { "导航状态读取失败" }
            if (blocker != null) {
                failLocked(blocker)
                return@synchronized null
            }
            val next = queue.pollFirst() ?: return@synchronized null
            inFlight = next
            if (next.isTargetedRetry) {
                if (next.index != retryExpectedIndex ||
                    retryExpectedCommand != NiuBleLegacyRetransmitAckCommand
                ) {
                    failLocked("重传状态不一致")
                    return@synchronized null
                }
                retryInFlight = true
                retryCompleted = false
                retryDeadline = clockMillis() + writeCompletionTimeoutMillis
            } else if (next.isTail) {
                tailInFlight = true
                tailCompleted = false
                ackDeadline = -1L
            }
            next.navigationWrite()
        }
        if (exitFailure != null && exitAbort) abortOnce(exitFailure!!)
        return write
    }

    override fun nextEncodedFrame(): ByteArray? = nextWrite()?.frame

    private fun handlePlayCompatWriteCompleted(mode: NiuBleWriteMode, success: Boolean) {
        var wake = false
        synchronized(lock) {
            val flight = compatInFlight ?: return
            if (!compatActive || compatFailed) return
            val sameWrite = flight.requestedMode == mode ||
                (flight.requestedMode == NiuBleWriteMode.NO_RESPONSE && mode == NiuBleWriteMode.ACKNOWLEDGED)
            if (!sameWrite) return
            compatInFlight = null
            compatWriteDeadline = -1L
            val now = clockMillis()
            if (!success) {
                failPlayCompatLocked(flight.stage, "系统写入失败 · ${flight.stage}")
                return
            }
            when (flight.kind) {
                CompatKind.INIT -> {
                    compatInitNext = flight.initIndex + 1
                    photoLog?.record("兼容调度初始化 · ${flight.stage} · 系统写入完成")
                }
                CompatKind.OVERLAY -> {
                    compatOverlayFrame++
                    val activeBatch = compatOverlayActive
                    val total = if (boundVersion == 21) NiuBlePlayCompat.overlayFields21(0, 0).size
                    else NiuBlePlayCompat.overlayHeaders.size
                    if (compatOverlayFrame >= total) {
                        compatOverlayActive = null
                        compatOverlayFrame = 0
                        photoLog?.record(
                            when {
                                activeBatch?.prompt != null -> "兼容调度 · 小牛导航提示完成 · $total 字段"
                                boundVersion == 21 -> "兼容调度 · 21 导航覆盖层清理完成 · $total 字段"
                                else -> "兼容调度 · 导航覆盖层清理完成 · 4 帧"
                            },
                        )
                    }
                }
                CompatKind.PHOTO_START -> Unit
                CompatKind.PHOTO_INFO -> compatPhotoFrame = 2
                CompatKind.PHOTO_CHUNK -> {
                    compatSentChunks++
                    compatLastChunkAt = now
                    compatPhotoFrame++
                    val job = compatPhoto
                    if (job != null && compatPhotoFrame >= job.chunkCount + 2) {
                        completeCompatPhotoLocked(true, false, null, null)
                    }
                }
            }
            if (compatActive && !compatFailed) {
                rescheduleCompatWakeLocked()
                wake = true
            }
            lock.notifyAll()
        }
        if (wake) runCatching { provider.wake() }
    }

    override fun onWriteCompleted(mode: NiuBleWriteMode, success: Boolean) {
        if (compatActive) {
            handlePlayCompatWriteCompleted(mode, success)
            return
        }
        if (stdNaviInFlight >= 0) {
            handleStdNaviWriteCompleted(mode, success)
            return
        }
        var failure: String? = null
        var exitFinish: String? = null
        var exitAbort = false
        var exitWriteDone = false
        synchronized(lock) {
            if (state != State.EXITING && expiredLocked()) return
            val current = inFlight ?: return
            // A late or foreign callback must not complete the current write. An
            // acknowledged callback for a requested no-response frame is the safe fallback
            // and still belongs to this write; the reverse is never accepted.
            val sameWrite = current.mode == mode ||
                (current.mode == NiuBleWriteMode.NO_RESPONSE &&
                    mode == NiuBleWriteMode.ACKNOWLEDGED)
            if (!sameWrite) return
            inFlight = null
            if (current.mode == NiuBleWriteMode.NO_RESPONSE &&
                mode == NiuBleWriteMode.ACKNOWLEDGED && v21Photo &&
                !fragmentationFallbackLogged
            ) {
                fragmentationFallbackLogged = true
                photoLog?.record("协议 21 · 分片回退 · 组内普通片改用有响应写入")
            }
            when {
                current.entryAction == NiuPhotoEntryAction.STOP -> {
                    if (!success) {
                        exitPendingReply = null
                        exitWriteDeadline = -1L
                        exitFinish = "导航退出 · 系统写入失败"
                        exitAbort = finishNavigationExitLocked(exitFinish)
                    } else if (!providerOwnedLocked()) {
                        exitPendingReply = null
                        exitWriteDeadline = -1L
                        exitFinish = "导航退出 · 授权或会话所有权已失效"
                        exitAbort = finishNavigationExitLocked(exitFinish)
                    } else {
                        exitWritten = true
                        exitWriteDeadline = -1L
                        exitReplyDeadline = clockMillis() + exitReplyTimeoutMillis
                        val pendingReply = exitPendingReply
                        exitPendingReply = null
                        if (pendingReply != null) {
                            val failureMessage = exitReplyFailureMessage(pendingReply)
                            exitFinish = failureMessage ?: "导航退出 · 仪表已确认"
                            exitAbort = finishNavigationExitLocked(exitFinish)
                        } else {
                            photoLog?.record(
                                "导航退出 · 写入完成，等待仪表回执（限时 $exitReplyTimeoutMillis ms）",
                            )
                            exitWriteDone = true
                        }
                    }
                }
                !success -> {
                    failure = if (current.entryAction == NiuPhotoEntryAction.START) {
                        entryPendingReply = null
                        "导航入场 · 系统写入失败"
                    } else {
                        "写入失败"
                    }
                    if (current.entryAction == null) {
                        standardFailureKind = NiuBleStandardFailureKind.WRITE_FAILURE
                        standardFailureStage = current.stageLabel()
                        standardFailureReason = failure
                    }
                    failLocked(failure)
                }
                current.entryAction == NiuPhotoEntryAction.START -> {
                    if (!providerOwnedLocked()) {
                        entryPendingReply = null
                        failure = "导航入场 · 车辆授权或会话所有权已失效"
                        failLocked(failure)
                    } else {
                        entryWritten = true
                        entryReplyDeadline = clockMillis() + entryReplyTimeoutMillis
                        val pendingReply = entryPendingReply
                        entryPendingReply = null
                        if (pendingReply != null) entryReply = pendingReply
                        photoLog?.record(
                            "导航入场 · 写入完成，等待仪表回执（限时 $entryReplyTimeoutMillis ms）",
                        )
                    }
                }
                current.index < 0 -> {
                    controlWritten = current.index == -control
                }
                current.isTargetedRetry -> {
                    if (current.index != retryExpectedIndex) {
                        failure = "重传状态不一致"
                        failLocked(failure)
                    } else {
                        retryInFlight = false
                        retryCompleted = true
                        retryDeadline = clockMillis() + ackTimeoutMillis
                        retryEarlyAck?.let {
                            retryEarlyAck = null
                            retryDeliveredAck = it
                        }
                    }
                }
                current.isTail -> {
                    tailInFlight = false
                    tailCompleted = true
                    if (v21Photo) photoBudgetMillis = 4_000L + ackTimeoutMillis
                    ackDeadline = clockMillis() + ackTimeoutMillis
                    earlyAck?.let {
                        earlyAck = null
                        deliveredAck = it
                    }
                }
            }
            lock.notifyAll()
        }
        if (exitFinish != null) {
            if (exitAbort) abortOnce(exitFinish!!)
            return
        }
        if (failure != null) {
            if (!synchronized(lock) { autoFallbackDeferred }) abortOnce(failure)
        } else if (!exitWriteDone) {
            runCatching { provider.wake() }
        }
    }

    private fun PendingWrite.stageLabel(): String = when {
        isTail -> "组尾"
        isTargetedRetry -> "补发"
        index < 0 -> controlLabel(-index)
        else -> "分片 $index"
    }

    override fun onNotification(payload: ByteArray) {
        onNotificationForGeneration(payload, provider.connectionId)
    }

    /**
     * Returns true only for a structurally valid, matching legacy chunk ACK from the live
     * generation. Early notifications are buffered only while the tail write is in flight;
     * after completion they are delivered within the armed deadline. While a targeted
     * missing-chunk retry is active, only its strict 20-byte command-05 reply is accepted.
     */
    internal fun onNotificationForGeneration(payload: ByteArray, generation: Long): Boolean {
        if (synchronized(lock) { state == State.EXITING }) {
            return onExitNotification(payload, generation)
        }
        synchronized(lock) {
            if (generation != connectionId) return false
            if (compatActive || compatPhoto != null) {
                return handlePlayCompatNotificationLocked(payload, generation)
            }
            if (state != State.ACTIVE) {
                logLateEntryReplyLocked(payload)
                return false
            }
            if (!providerReadyLocked()) return false
            logLateEntryReplyLocked(payload)
            if (entryActive) {
                if (entryReply != null) return false
                if (!entryWritten) {
                    if (inFlight?.entryAction != NiuPhotoEntryAction.START) return false
                    if (entryPendingReply != null) return false
                    return when (val reply = navigationReplyReader.accept(payload)) {
                        NiuPhotoEntryReply.NeedMore, NiuPhotoEntryReply.Unrelated -> false
                        NiuPhotoEntryReply.Accepted -> {
                            entryPendingReply = reply
                            true
                        }
                        is NiuPhotoEntryReply.BusinessRejected,
                        is NiuPhotoEntryReply.Abnormal,
                        is NiuPhotoEntryReply.Malformed -> {
                            entryPendingReply = reply
                            false
                        }
                    }
                }
                if (entryReplyDeadline < 0L || clockMillis() >= entryReplyDeadline) return false
                return when (val reply = navigationReplyReader.accept(payload)) {
                    NiuPhotoEntryReply.NeedMore, NiuPhotoEntryReply.Unrelated -> false
                    NiuPhotoEntryReply.Accepted -> {
                        entryReply = reply
                        lock.notifyAll()
                        true
                    }
                    is NiuPhotoEntryReply.BusinessRejected,
                    is NiuPhotoEntryReply.Abnormal,
                    is NiuPhotoEntryReply.Malformed -> {
                        entryReply = reply
                        lock.notifyAll()
                        false
                    }
                }
            }
            if (starting) {
                if (control == 0 || controlAccepted || (!controlWritten && inFlight?.index != -control)) return false
                val expected = control
                val valid = try {
                    val codec = module ?: return false
                    val stage = preparation
                    if (stage != null) {
                        when (stage.reply(payload)) {
                            true -> true
                            false -> {
                                standardFailureKind = NiuBleStandardFailureKind.REJECTED
                                standardFailureStage = stage.label
                                standardFailureReason = stage.label + " · 仪表返回异常，未发送图片"
                                failLocked(standardFailureReason!!)
                                return false
                            }
                            null -> return false
                        }
                    } else if (boundVersion == 21) {
                        NiuBleImageFrame.controlFailure21(payload, boundTarget, expected)?.let {
                            standardFailureKind = NiuBleStandardFailureKind.REJECTED
                            standardFailureStage = if (expected == 1) "开始传输" else "图片信息"
                            standardFailureReason = it
                            failLocked(it)
                            return false
                        }
                        val accepted = codec.accepts(boundVersion, boundTarget, expected, payload)
                        if (!accepted && payload.size >= 7 &&
                            (payload[0].toInt() and 0xFF) == 0x5A &&
                            (payload[1].toInt() and 0xFF) == 0xA5 &&
                            (payload[5].toInt() and 0xFF) == boundTarget &&
                            (payload[6].toInt() and 0xFF) == expected
                        ) {
                            unmatchedReply = true
                        }
                        accepted
                    } else {
                        val command = payload.getOrNull(1)?.toInt()?.and(255) ?: return false
                        val body = NiuBleImageFrame.legacyControlBody(
                            boundVersion, boundTarget, expected, payload, command, codec::unprotect
                        ) ?: run {
                            if (command == 0x8D || command == 0xCD) unmatchedReply = true
                            return false
                        }
                        val status = if (command == 0x8D) codec.controlStatus(expected, body) else null
                        if (command == 0xCD || (status != null && status != 0)) {
                            val stage = if (expected == 1) "开始传输" else "图片信息"
                            val reason = "$stage · 仪表返回异常" +
                                (status?.let { "（状态 $it）" } ?: "（CD 回执）")
                            standardFailureKind = NiuBleStandardFailureKind.REJECTED
                            standardFailureStage = stage
                            standardFailureReason = reason
                            failLocked(reason)
                            return false
                        }
                        true
                    }
                } catch (_: RuntimeException) {
                    standardFailureKind = NiuBleStandardFailureKind.MALFORMED
                    standardFailureStage = controlLabel(expected)
                    standardFailureReason = "图片业务回执解析失败"
                    failLocked(standardFailureReason!!)
                    return false
                }
                if (!valid || !providerReadyLocked() || state != State.ACTIVE || control != expected) return false
                controlAccepted = true
                lock.notifyAll()
                return controlAccepted
            }
            if (retryExpectedIndex >= 0) return onRetryNotificationLocked(payload)
            val expected = expectedTailIndex
            if (expected < 0 || groupSize <= 0) return false
            if (!tailInFlight && !tailCompleted) return false
            if (tailCompleted && ackDeadline >= 0L && replyExpired(clockMillis(), ackDeadline)) return false
            if (tailCompleted && deliveredAck != null) return false
            if (groupAckRejected) return false
            val groupStart = (expected / groupSize) * groupSize
            if (protocolVersion == 21) {
                NiuBleImageFrame.chunkFailure21(payload, provider.target, 0x03, expected)?.let { reason ->
                    lastError = reason
                    standardFailureKind = NiuBleStandardFailureKind.REJECTED
                    standardFailureStage = "组尾 $expected"
                    standardFailureReason = reason
                    groupAckRejected = true
                    lock.notifyAll()
                    return false
                }
            }
            val ack = if (protocolVersion == 21) {
                val reply = NiuBleImageFrame.reply(21, provider.target, payload, 3, expected)
                    as? NiuBleImageFrame.Reply.Chunk
                if (reply == null) {
                    val looksLikeReply = payload.size >= 7 &&
                        (payload[0].toInt() and 0xFF) == 0x5A &&
                        (payload[1].toInt() and 0xFF) == 0xA5 &&
                        (payload[5].toInt() and 0xFF) == provider.target &&
                        (payload[6].toInt() and 0xFF) == 0x03
                    if (looksLikeReply) {
                        lastError = "图片业务回执格式无效"
                        standardFailureKind = NiuBleStandardFailureKind.MALFORMED
                        standardFailureStage = "组尾 $expected"
                        standardFailureReason = lastError
                        lock.notifyAll()
                    }
                    return false
                }
                niuBleDecodeInnerAck(reply.field, connectionId, expected.toLong(), groupStart, expected)
            } else niuBleDecodeLegacyChunkAck(
                frame = payload,
                connectionId = connectionId,
                expectedThroughIndex = expected,
                groupStart = groupStart,
            )
            return when (val decoded = ack) {
                is NiuBleInnerAckResult.Rejected -> {
                    lastError = decoded.reason
                    standardFailureKind = NiuBleStandardFailureKind.MALFORMED
                    standardFailureStage = "组尾 $expected"
                    standardFailureReason = decoded.reason
                    if (protocolVersion == 21) {
                        groupAckRejected = true
                        lock.notifyAll()
                    }
                    false
                }
                is NiuBleInnerAckResult.Accepted -> {
                    lastError = null
                    if (standardFailureKind == NiuBleStandardFailureKind.MALFORMED) standardFailureKind = null
                    if (tailCompleted) {
                        recordDelayedAck("组尾", expected, ackDeadline)
                        deliveredAck = decoded.ack
                    } else if (earlyAck == null) {
                        earlyAck = decoded.ack
                    }
                    lock.notifyAll()
                    true
                }
            }
        }
    }

    private fun logLateEntryReplyLocked(payload: ByteArray) {
        if (!entryTimedOutFallback || lateEntryReplyLogged) return
        val parsed = NiuPhotoEntryReplyReader().accept(payload)
        if (parsed == NiuPhotoEntryReply.Accepted ||
            parsed is NiuPhotoEntryReply.BusinessRejected ||
            parsed is NiuPhotoEntryReply.Abnormal
        ) {
            lateEntryReplyLogged = true
            photoLog?.record("导航入场 · 迟到的回执已忽略（未认成成功）")
        }
    }

    private fun onRetryNotificationLocked(payload: ByteArray): Boolean {
        val expected = retryExpectedIndex
        if (expected < 0 || expected !in 0 until totalChunks) return false
        if (retryExpectedCommand != NiuBleLegacyRetransmitAckCommand) return false
        if (!retryInFlight && !retryCompleted) {
            lastError = "重传写入尚未在途"
            return false
        }
        val now = clockMillis()
        if (retryDeadline < 0L || replyExpired(now, retryDeadline)) {
            lastError = "重传确认超时"
            return false
        }
        if (retryInFlight && retryEarlyAck != null) return false
        if (retryCompleted && retryDeliveredAck != null) return false
        if (groupAckRejected) return false
        if (protocolVersion == 21) {
            NiuBleImageFrame.chunkFailure21(payload, provider.target, 0x04, expected)?.let { reason ->
                lastError = reason
                standardFailureKind = NiuBleStandardFailureKind.REJECTED
                standardFailureStage = "补发 $expected"
                standardFailureReason = reason
                groupAckRejected = true
                lock.notifyAll()
                return false
            }
        }
        val ack = if (protocolVersion == 21) {
            if (NiuBleImageFrame.reply(21, provider.target, payload, 4, expected)
                !is NiuBleImageFrame.Reply.Retransmit) return false
            NiuBleInnerAckResult.Accepted(NiuBleFileAck(connectionId, expected, emptyList()), 0)
        } else niuBleDecodeLegacyRetransmitAck(
            frame = payload,
            connectionId = connectionId,
            expectedIndex = expected,
        )
        return when (val decoded = ack) {
            is NiuBleInnerAckResult.Rejected -> {
                lastError = decoded.reason
                standardFailureKind = NiuBleStandardFailureKind.MALFORMED
                standardFailureStage = "补发 $expected"
                standardFailureReason = decoded.reason
                if (protocolVersion == 21) {
                    groupAckRejected = true
                    lock.notifyAll()
                }
                false
            }
            is NiuBleInnerAckResult.Accepted -> {
                if (retryCompleted) {
                    recordDelayedAck("补发", expected, retryDeadline)
                    retryDeliveredAck = decoded.ack
                } else {
                    retryEarlyAck = decoded.ack
                }
                lock.notifyAll()
                true
            }
        }
    }

    private fun replyExpired(now: Long, deadline: Long) =
        now > deadline || (v21Photo && now == deadline)

    private fun recordDelayedAck(stage: String, index: Int, deadline: Long) {
        if (boundVersion != 21) return
        val wait = clockMillis() - (deadline - ackTimeoutMillis)
        if (wait >= NiuBleFileTransfer.ACK_TIMEOUT_MILLIS) {
            photoLog?.record("协议 21 · $stage $index 延迟回执已匹配 · 等待 $wait ms")
        }
    }

    override fun receiveAck(timeoutMillis: Long): NiuBleFileAck? {
        synchronized(lock) {
            if (expiredLocked()) return null
            retryDeliveredAck?.let {
                retryDeliveredAck = null
                clearRetryLocked()
                return it
            }
            deliveredAck?.let {
                deliveredAck = null
                return it
            }
            if (state != State.ACTIVE) return null
            if (groupAckRejected) {
                earlyAck = null
                return null
            }
            if (retryExpectedIndex >= 0) return receiveRetryAckLocked(timeoutMillis)
            if (!tailCompleted) {
                val deadline = clockMillis() + writeCompletionTimeoutMillis
                while (state == State.ACTIVE && !tailCompleted) {
                    val remaining = deadline - clockMillis()
                    if (remaining <= 0L) return null
                    waitLocked(remaining)
                }
            }
            if (state != State.ACTIVE || !tailCompleted) return null
            deliveredAck?.let {
                deliveredAck = null
                return it
            }
            val start = clockMillis()
            val completionDeadline = start + timeoutMillis.coerceAtLeast(0L)
            val armedDeadline = if (ackDeadline >= 0L) ackDeadline else completionDeadline
            val deadline = minOf(completionDeadline, armedDeadline)
            while (state == State.ACTIVE) {
                deliveredAck?.let {
                    deliveredAck = null
                    return it
                }
                if (groupAckRejected) {
                    earlyAck = null
                    return null
                }
                val remaining = deadline - clockMillis()
                if (remaining <= 0L) break
                waitLocked(remaining)
            }
            // Timeout or cancellation drops any buffered early ACK. Keep an explicit
            // business-error reason from a strictly parsed but rejected reply.
            earlyAck = null
            if (state == State.ACTIVE && !groupAckRejected) {
                val stage = "组尾"
                val reason = "组尾业务回执超时（${timeoutMillis.coerceAtLeast(0L)} ms）"
                if (standardFailureKind == null ||
                    standardFailureKind == NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT
                ) {
                    if (deferStandardFailureLocked(
                            NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT,
                            stage,
                            reason,
                        )
                    ) {
                        return null
                    }
                    standardFailureKind = NiuBleStandardFailureKind.BUSINESS_RECEIPT_TIMEOUT
                    standardFailureStage = stage
                    standardFailureReason = reason
                    standardBusinessTimeout = true
                    lastError = "确认超时"
                }
            }
            return null
        }
    }

    private fun receiveRetryAckLocked(timeoutMillis: Long): NiuBleFileAck? {
        if (!retryCompleted) {
            val deadline = clockMillis() + writeCompletionTimeoutMillis
            while (state == State.ACTIVE && !retryCompleted) {
                val remaining = deadline - clockMillis()
                if (remaining <= 0L) {
                    failLocked("重传写入超时")
                    return null
                }
                waitLocked(remaining)
            }
        }
        if (state != State.ACTIVE || !retryCompleted) return null
        if (groupAckRejected) {
            clearRetryLocked()
            return null
        }
        retryDeliveredAck?.let {
            clearRetryLocked()
            return it
        }
        val start = clockMillis()
        val completionDeadline = start + timeoutMillis.coerceAtLeast(0L)
        val armedDeadline = if (retryDeadline >= 0L) retryDeadline else completionDeadline
        val deadline = minOf(completionDeadline, armedDeadline)
        while (state == State.ACTIVE) {
            retryDeliveredAck?.let {
                clearRetryLocked()
                return it
            }
            if (groupAckRejected) {
                clearRetryLocked()
                return null
            }
            val remaining = deadline - clockMillis()
            if (remaining <= 0L) break
            waitLocked(remaining)
        }
        val stillActive = state == State.ACTIVE
        val rejected = groupAckRejected
        clearRetryLocked()
        if (stillActive && !rejected) {
            standardFailureKind = NiuBleStandardFailureKind.OTHER
            standardFailureStage = "补发"
            standardFailureReason = "补发确认超时"
            lastError = "确认超时"
        }
        return null
    }

    private fun clearRetryLocked() {
        retryExpectedIndex = -1
        retryExpectedCommand = 0
        retryInFlight = false
        retryCompleted = false
        retryDeadline = -1L
        retryEarlyAck = null
        retryDeliveredAck = null
    }

    override fun isBoundTo(connectionGeneration: Long): Boolean =
        connectionGeneration == connectionId && synchronized(lock) {
            (state == State.EXITING && !exitFinished) || ready
        }

    override fun isReady(): Boolean = ready

    override val isExitingNavigation: Boolean
        get() = synchronized(lock) { state == State.EXITING && !exitFinished }

    internal val navigationEntryHint: String?
        get() = synchronized(lock) {
            if (navigationState != PhotoNavigationState.MANUAL) return@synchronized null
            if (entryTimedOutFallback) {
                "导航入场未收到仪表回执，已回退手动入场，请确认仪表已进入图片导航"
            } else {
                NiuPhotoEntryFrame.UNKNOWN_BUS_HINT
            }
        }

    internal fun hasQueuedNavigationExit(): Boolean = synchronized(lock) {
        state == State.EXITING && !exitFinished && (exitPending != null || exitWritten)
    }

    internal fun navigationExitReplyDelayMillis(): Long? = synchronized(lock) {
        if (state != State.EXITING || exitFinished || !exitWritten || exitReplyDeadline < 0L) {
            null
        } else {
            (exitReplyDeadline - clockMillis()).coerceAtLeast(0L)
        }
    }

    internal fun expireNavigationExitIfNeeded() {
        var abortReason: String? = null
        synchronized(lock) {
            if (state != State.EXITING || exitFinished) return
            val now = clockMillis()
            if (!exitWritten) {
                if (exitWriteDeadline < 0L || now < exitWriteDeadline) return
                val message = "导航退出 · 系统写入超时，已结束"
                val cancel = finishNavigationExitLocked(message)
                if (cancel) abortReason = lastError ?: "图片导航已退出"
            } else {
                if (exitReplyDeadline < 0L || now < exitReplyDeadline) return
                val message = "导航退出 · 未收到仪表回执（$exitReplyTimeoutMillis ms，已结束）"
                val cancel = finishNavigationExitLocked(message)
                if (cancel) abortReason = lastError ?: "图片导航已退出"
            }
        }
        if (abortReason != null) abortOnce(abortReason!!)
    }

    /**
     * Normal user-initiated exit: cancel the active photo and, when the grant and session
     * ownership are still live and this session previously confirmed entry, submit one stop
     * field write. Disconnect/revocation paths call [cancel] and never write.
     */
    fun cancelForNormalExit(reason: String = "已取消") {
        var normalCancel = false
        var wake = false
        synchronized(lock) {
            if (state == State.CANCELLED || state == State.FAILED || state == State.EXITING) return
            val codec = module as? NiuWindPhotoChannel
            val canExit = boundVersion == 21 && v21Photo &&
                navigationState == PhotoNavigationState.ENTERED
            if (!canExit) {
                normalCancel = true
            } else {
                val frame = if (codec != null && providerOwnedLocked()) {
                    codec.navigationEntryFrame(NiuPhotoEntryAction.STOP)
                } else null
                if (frame == null) {
                    photoLog?.record("导航退出 · 授权或会话所有权已失效，未发送")
                    navigationState = PhotoNavigationState.STOPPED
                    normalCancel = true
                } else if (frame.size > mtu - 3) {
                    photoLog?.record("导航退出 · 停止帧超出当前 MTU，未发送")
                    navigationState = PhotoNavigationState.STOPPED
                    normalCancel = true
                } else {
                    val job = compatPhoto
                    if (job != null && !(compatResultId == job.id && compatResult != null)) {
                        compatResultId = job.id
                        compatResult = NiuPlayCompatResult(
                            success = false,
                            cancelled = true,
                            byteCount = job.file.size,
                            chunks = job.chunkCount,
                            writtenChunks = compatSentChunks,
                            ackGroups = compatAckGroups,
                            businessConfirmed = false,
                            stage = "导航退出",
                            reason = reason,
                        )
                    }
                    endCompatTimelineLocked()
                    state = State.EXITING
                    exitCancelsSession = true
                    exitFinished = false
                    starting = false
                    queue.clear()
                    inFlight = null
                    control = 0
                    controlWritten = false
                    controlAccepted = false
                    unmatchedReply = false
                    preparation = null
                    expectedTailIndex = -1
                    tailInFlight = false
                    tailCompleted = false
                    ackDeadline = -1L
                    earlyAck = null
                    deliveredAck = null
                    clearRetryLocked()
                    entryActive = false
                    entryWritten = false
                    entryPendingReply = null
                    entryReply = null
                    entryWriteDeadline = -1L
                    entryReplyDeadline = -1L
                    photoStartedAt = null
                    photoTimedOut = false
                    autoFallbackDeferred = false
                    lastError = reason
                    exitPending = PendingWrite(
                        index = -1,
                        frame = frame,
                        mode = NiuBleWriteMode.ACKNOWLEDGED,
                        isTail = false,
                        entryAction = NiuPhotoEntryAction.STOP,
                    )
                    exitWritten = false
                    exitPendingReply = null
                    exitWriteDeadline = clockMillis() + writeCompletionTimeoutMillis
                    exitReplyDeadline = -1L
                    navigationReplyReader.reset()
                    photoLog?.record(
                        "导航退出 · 总线 ${NiuPhotoEntryFrame.busLabel(codec!!.navigationCanBus == true)} · " +
                            "等待写入和仪表确认",
                    )
                    lock.notifyAll()
                    wake = true
                }
            }
        }
        if (normalCancel) {
            cancel(reason)
            return
        }
        if (wake) runCatching { provider.wake() }
    }

    /** Explicit normal stop between images: send one stop without cancelling the session. */
    fun requestPhotoNavigationExit() {
        var wake = false
        synchronized(lock) {
            if (boundVersion != 21 || !v21Photo ||
                navigationState != PhotoNavigationState.ENTERED
            ) return
            if (state != State.ACTIVE || starting || inFlight != null || queue.isNotEmpty()) return
            val codec = module as? NiuWindPhotoChannel ?: return
            if (!providerOwnedLocked()) {
                photoLog?.record("导航退出 · 授权或会话所有权已失效，未发送")
                navigationState = PhotoNavigationState.STOPPED
                return
            }
            val frame = codec.navigationEntryFrame(NiuPhotoEntryAction.STOP)
            if (frame == null) {
                photoLog?.record("导航退出 · 授权或会话所有权已失效，未发送")
                navigationState = PhotoNavigationState.STOPPED
                return
            }
            if (frame.size > mtu - 3) {
                photoLog?.record("导航退出 · 停止帧超出当前 MTU，未发送")
                navigationState = PhotoNavigationState.STOPPED
                return
            }
            endCompatTimelineLocked()
            state = State.EXITING
            exitCancelsSession = false
            exitFinished = false
            exitPending = PendingWrite(
                index = -1,
                frame = frame,
                mode = NiuBleWriteMode.ACKNOWLEDGED,
                isTail = false,
                entryAction = NiuPhotoEntryAction.STOP,
            )
            exitWritten = false
            exitPendingReply = null
            exitWriteDeadline = clockMillis() + writeCompletionTimeoutMillis
            exitReplyDeadline = -1L
            navigationReplyReader.reset()
            photoLog?.record(
                "导航退出 · 总线 ${NiuPhotoEntryFrame.busLabel(codec.navigationCanBus == true)} · " +
                    "等待写入和仪表确认",
            )
            lock.notifyAll()
            wake = true
        }
        if (wake) runCatching { provider.wake() }
    }

    private fun exitReplyFailureMessage(reply: NiuPhotoEntryReply): String? = when (reply) {
        NiuPhotoEntryReply.Accepted -> null
        is NiuPhotoEntryReply.BusinessRejected ->
            NiuPhotoEntryFrame.rejectionMessage(NiuPhotoEntryAction.STOP, reply.status)
        is NiuPhotoEntryReply.Abnormal ->
            NiuPhotoEntryFrame.abnormalMessage(NiuPhotoEntryAction.STOP, reply.code)
        is NiuPhotoEntryReply.Malformed ->
            NiuPhotoEntryFrame.malformedMessage(NiuPhotoEntryAction.STOP, reply.reason)
        else -> NiuPhotoEntryFrame.malformedMessage(NiuPhotoEntryAction.STOP, "回执无效")
    }

    private fun onExitNotification(payload: ByteArray, generation: Long): Boolean {
        var abortReason: String? = null
        var result = false
        synchronized(lock) {
            if (generation != connectionId || state != State.EXITING || exitFinished) return false
            if (!exitWritten) {
                if (inFlight?.entryAction != NiuPhotoEntryAction.STOP) return false
                if (exitPendingReply != null) return false
                return when (val reply = navigationReplyReader.accept(payload)) {
                    NiuPhotoEntryReply.NeedMore, NiuPhotoEntryReply.Unrelated -> false
                    NiuPhotoEntryReply.Accepted -> {
                        exitPendingReply = reply
                        true
                    }
                    is NiuPhotoEntryReply.BusinessRejected,
                    is NiuPhotoEntryReply.Abnormal,
                    is NiuPhotoEntryReply.Malformed -> {
                        exitPendingReply = reply
                        false
                    }
                }
            }
            if (exitReplyDeadline >= 0L && clockMillis() >= exitReplyDeadline) {
                val message = "导航退出 · 迟到的回执已忽略（超时，已结束）"
                val cancel = finishNavigationExitLocked(message)
                if (cancel) abortReason = lastError ?: "图片导航已退出"
                lock.notifyAll()
            } else when (val reply = navigationReplyReader.accept(payload)) {
                NiuPhotoEntryReply.NeedMore, NiuPhotoEntryReply.Unrelated -> return false
                NiuPhotoEntryReply.Accepted,
                is NiuPhotoEntryReply.BusinessRejected,
                is NiuPhotoEntryReply.Abnormal,
                is NiuPhotoEntryReply.Malformed -> {
                    val failureMessage = exitReplyFailureMessage(reply)
                    val message = failureMessage ?: "导航退出 · 仪表已确认"
                    val cancel = finishNavigationExitLocked(message)
                    if (cancel) abortReason = failureMessage ?: (lastError ?: "图片导航已退出")
                    result = reply == NiuPhotoEntryReply.Accepted
                }
            }
            lock.notifyAll()
        }
        if (abortReason != null) abortOnce(abortReason!!)
        return result
    }

    private fun finishNavigationExitLocked(logMessage: String? = null): Boolean {
        if (exitFinished) return false
        exitFinished = true
        if (navigationState == PhotoNavigationState.ENTERED) {
            navigationState = PhotoNavigationState.STOPPED
        }
        val cancelSession = exitCancelsSession
        exitPending = null
        exitWritten = false
        exitPendingReply = null
        exitWriteDeadline = -1L
        exitReplyDeadline = -1L
        navigationReplyReader.reset()
        if (inFlight?.entryAction == NiuPhotoEntryAction.STOP) inFlight = null
        if (logMessage != null) photoLog?.record(logMessage)
        if (cancelSession) {
            if (state == State.EXITING) state = State.CANCELLED
        } else if (state == State.EXITING) {
            state = State.ACTIVE
        }
        lock.notifyAll()
        return cancelSession
    }

    /** Explicit local cancellation from the host or a disconnected provider. */
    fun cancel(reason: String = "已取消") {
        synchronized(lock) {
            val compatWork = compatActive || compatPhoto != null || compatInFlight != null ||
                compatOverlayActive != null || compatOverlayQueue.isNotEmpty()
            if (compatWork) {
                val job = compatPhoto
                if (job != null && !(compatResultId == job.id && compatResult != null)) {
                    compatResultId = job.id
                    compatResult = NiuPlayCompatResult(
                        success = false,
                        cancelled = true,
                        byteCount = job.file.size,
                        chunks = job.chunkCount,
                        writtenChunks = compatSentChunks,
                        ackGroups = compatAckGroups,
                        businessConfirmed = false,
                        stage = "已取消",
                        reason = reason,
                    )
                }
                endCompatTimelineLocked()
                state = State.CANCELLED
                lastError = reason
                photoLog?.record("兼容调度取消 · $reason")
                lock.notifyAll()
            } else {
                if (state == State.CANCELLED || state == State.FAILED) return
                state = State.CANCELLED
                starting = false
                queue.clear()
                inFlight = null
                control = 0
                controlWritten = false
                controlAccepted = false
                unmatchedReply = false
                preparation = null
                expectedTailIndex = -1
                tailInFlight = false
                tailCompleted = false
                ackDeadline = -1L
                earlyAck = null
                deliveredAck = null
                clearRetryLocked()
                groupAckRejected = false
                entryActive = false
                entryWritten = false
                entryPendingReply = null
                entryReply = null
                entryWriteDeadline = -1L
                entryReplyDeadline = -1L
                exitPending = null
                exitWritten = false
                exitPendingReply = null
                exitWriteDeadline = -1L
                exitReplyDeadline = -1L
                exitFinished = true
                navigationReplyReader.reset()
                autoFallbackDeferred = false
                autoFallbackArmed = false
                compatIgnoreChunkAcks = false
                if (standardFailureKind == null) {
                    standardFailureKind = NiuBleStandardFailureKind.CANCELLED
                    standardFailureStage = "取消"
                    standardFailureReason = reason
                }
                lastError = reason
                photoLog?.record("图片任务取消 · $reason")
                lock.notifyAll()
            }
        }
        abortOnce(reason)
    }

    private var abortNotified = false
    private fun abortOnce(reason: String) {
        synchronized(lock) {
            if (abortNotified) return
            abortNotified = true
        }
        runCatching { provider.abortTransfer(reason) }
    }

    private fun fail(reason: String) {
        synchronized(lock) {
            if (state != State.ACTIVE) return
            failLocked(reason)
        }
        abortOnce(reason)
    }

    private fun failLocked(reason: String) {
        if (control != 0 || entryActive) photoLog?.record("图片初始化 · " + reason)
        if (state == State.ACTIVE) state = State.FAILED
        lastError = reason
        starting = false
        queue.clear()
        inFlight = null
        control = 0
        controlWritten = false
        controlAccepted = false
        unmatchedReply = false
        preparation = null
        expectedTailIndex = -1
        tailInFlight = false
        tailCompleted = false
        ackDeadline = -1L
        earlyAck = null
        deliveredAck = null
        clearRetryLocked()
        groupAckRejected = false
        entryActive = false
        entryWritten = false
        entryPendingReply = null
        entryReply = null
        entryWriteDeadline = -1L
        entryReplyDeadline = -1L
        navigationReplyReader.reset()
        autoFallbackDeferred = false
        compatIgnoreChunkAcks = false
        if (standardFailureKind == null) {
            standardFailureKind = NiuBleStandardFailureKind.OTHER
            standardFailureStage = "图片任务"
            standardFailureReason = reason
        }
        lock.notifyAll()
    }

    private fun providerReadyLocked(): Boolean = try {
        !expiredLocked() && providerOwnedLocked()
    } catch (_: RuntimeException) {
        false
    }

    private fun waitLocked(millis: Long) {
        try {
            val remaining = minOf(millis, remainingPhotoMillis())
            if (remaining > 0L) lock.wait(remaining)
            expiredLocked()
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            failLocked("等待被中断")
        }
    }
}

/**
 * Structural validation for one legacy 10/20 normal JPEG chunk (command 04). Retransmit
 * chunks (05) are deliberately rejected here so they can never become no-response writes.
 */
internal fun niuBleIsValidatedLegacyJpegChunk(frame: ByteArray): Boolean =
    niuBleIsValidatedLegacyChunk(frame) && (frame[0].toInt() and 0xFF) == 0x04

/**
 * Structural validation for one protocol 21 normal JPEG chunk (plain 5A A5 envelope,
 * subtype 03). Start/info/retransmit frames (subtypes 01/02/04) are deliberately rejected
 * here so they can never become no-response writes.
 */
internal fun niuBleIsValidatedV21JpegChunk(frame: ByteArray): Boolean =
    niuBleIsValidatedV21ChunkFrame(frame, 0x03)

internal fun niuBleIsValidatedV21ChunkFrame(frame: ByteArray, expectedSubtype: Int): Boolean {
    if (expectedSubtype != 0x03 && expectedSubtype != 0x04) return false
    if (frame.size < 14 || frame.size > NiuBleImageFrame.MAX_FRAME_BYTES) return false
    fun byte(index: Int) = frame[index].toInt() and 0xFF
    if (byte(0) != 0x5A || byte(1) != 0xA5) return false
    if (((byte(2) shl 8) or byte(3)) != frame.size - 4) return false
    if (byte(4) != 0x0D || byte(6) != expectedSubtype) return false
    if (byte(frame.size - 1) != 0x96) return false
    val index = ((byte(7).toLong() shl 24) or (byte(8).toLong() shl 16) or
        (byte(9).toLong() shl 8) or byte(10).toLong())
    if (index !in 0L..NiuBleImageFrame.MAX_INDEX.toLong()) return false
    val payloadLength = (byte(11) shl 8) or byte(12)
    if (payloadLength !in 1..NiuBleV21MaxPayload) return false
    if (frame.size != 15 + payloadLength) return false
    return niuBleAdditiveChecksum(frame, frame.size - 2) == frame[frame.size - 2]
}

/** Shared framing check for legacy JPEG chunks used before any authorized write. */
internal fun niuBleIsValidatedLegacyChunk(frame: ByteArray): Boolean {
    if (frame.size < 9 || frame.size > NiuBleImageFrame.MAX_FRAME_BYTES) return false
    val command = frame[0].toInt() and 0xFF
    if (command != 0x04 && command != 0x05) return false
    val index = ((frame[1].toLong() and 0xFF) shl 24) or
        ((frame[2].toLong() and 0xFF) shl 16) or
        ((frame[3].toLong() and 0xFF) shl 8) or
        (frame[4].toLong() and 0xFF)
    if (index !in 0L..NiuBleImageFrame.MAX_INDEX.toLong()) return false
    val length = ((frame[5].toInt() and 0xFF) shl 8) or (frame[6].toInt() and 0xFF)
    if (length !in 1..NiuBleLegacyMaxPayload) return false
    if (frame.size != 8 + length) return false
    val actual = niuBleAdditiveChecksum(frame, frame.size - 1)
    return actual == frame[frame.size - 1]
}
