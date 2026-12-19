package com.example.carwithin

import java.util.ArrayDeque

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
internal class NiuBleMixedWriteSession(
    private val provider: NiuBleMixedWriteProvider,
    private val queueCapacity: Int = 32,
    private val writeCompletionTimeoutMillis: Long = 4_000L,
    private val ackTimeoutMillis: Long = 1_000L,
    private val clockMillis: () -> Long = { System.nanoTime() / 1_000_000L },
) : NiuBleAuthorizedFileSession {
    private enum class State { IDLE, ACTIVE, FAILED, CANCELLED }

    private data class PendingWrite(
        val index: Int,
        val frame: ByteArray,
        val mode: NiuBleWriteMode,
        val isTail: Boolean,
        val isTargetedRetry: Boolean = false,
    ) {
        fun navigationWrite() = NiuBleNavigationWrite(frame.copyOf(), mode)
    }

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

    override val connectionId: Long get() = provider.connectionId
    override val mtu: Int get() = provider.mtu
    override val protocolVersion: Int get() = provider.protocolVersion
    private val module = provider.navigationModule
    private val boundId = provider.connectionId
    private val boundMtu = provider.mtu
    private val boundTarget = provider.target
    private val boundVersion = provider.protocolVersion
    override val checksumCapability = module?.checksum
    override val navigationTaskMtu = module?.taskMtu
    override val supportsGroupTailBusinessAcks get() = protocolVersion == 21 && module?.supportsV21 == true
    override val supportsMixedLegacyWrites get() = protocolVersion in setOf(10, 20)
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
            module is NiuWindPhotoChannel ->
                NiuBlePhotoPolicy.blocked(NiuKqiCredentialVault.current(), module.boundContext)
                    ?: NiuBlePhotoPolicy.AUTH_CHANGED
            else -> "图片通道未就绪，请检查连接和授权。"
        }
    }
    private var photoReserved = false
    private var photoTimedOut = false
    private var photoStartedAt: Long? = null

    internal fun reservePhoto(log: NiuBleDiagnosticLog? = null): Boolean = synchronized(lock) {
        if (photoReserved || starting || !ready) return false
        photoReserved = true
        photoLog = log
        photoTimedOut = false
        true
    }

    internal fun finishPhoto(success: Boolean) {
        var record: (() -> Unit)? = null
        val abort = synchronized(lock) {
            if (success && photoReserved && ready) {
                record = onFirstPhotoConfirmed
                onFirstPhotoConfirmed = null
            }
            val cancel = !success && photoStartedAt != null && state == State.ACTIVE
            if (cancel) failLocked("图片任务未完成")
            photoStartedAt = null
            photoReserved = false
            photoLog = null
            cancel || photoTimedOut
        }
        if (abort) abortOnce(lastAckError ?: "图片任务未完成")
        // Outside the BLE lock. Persistence is advisory and cannot fail a completed transfer.
        runCatching { record?.invoke() }
    }

    // One monotonic budget covers both controls, the payload and all retries.
    private fun remainingPhotoMillis(): Long =
        photoStartedAt?.let { 4_000L - (clockMillis() - it) } ?: Long.MAX_VALUE

    private fun expiredLocked(): Boolean {
        if (remainingPhotoMillis() > 0L) return false
        if (state == State.ACTIVE) {
            photoTimedOut = true
            val stage = when {
                !starting || control == 0 -> "图片分片或补发确认"
                !controlWritten -> controlLabel(control) + " · 等待系统写入完成"
                unmatchedReply -> controlLabel(control) + " · 收到回包但未通过校验"
                else -> controlLabel(control) + " · 系统写入完成，未收到仪表业务确认"
            }
            failLocked("$stage（图片任务超过 4 秒）· 响应超时")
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
            else prepareNavigation(module) && exchange(start, module, 1) && exchange(start, module, 2)
        } catch (_: RuntimeException) {
            false
        }
        synchronized(lock) {
            if (accepted && state == State.ACTIVE && providerReadyLocked()) {
                starting = false
                return true
            }
        }
        val failure = lastAckError ?: (controlLabel(control) + "未确认或已断线")
        fail(failure)
        abortOnce(failure)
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
                    failLocked(controlLabel(child) + if (controlWritten) " · 仪表响应超时" else " · 系统写入超时")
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
            if (chunk.payload.size > NiuBleLegacyMaxPayload) return false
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
            }
            val retransmit = !sentIndexes.add(chunk.index)
            val frame = NiuBleImageFrame.chunk(
                version = protocolVersion,
                target = provider.target,
                index = chunk.index,
                retransmit = retransmit,
                payload = chunk.payload,
            ) ?: return false
            if (protocolVersion != 21 && !niuBleIsValidatedLegacyChunk(frame)) return false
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
            failure?.let { abortOnce(it) }
            return false
        }
        runCatching { provider.wake() }
        if (!isTail) return synchronized(lock) { state == State.ACTIVE }
        // The acknowledged tail write must complete first; only then may the caller start
        // the business-ACK deadline. A notification that arrived earlier stays buffered.
        val completed = awaitTailCompletion()
        if (!completed) {
            val reason = synchronized(lock) { lastError } ?: "组尾写入失败"
            abortOnce(reason)
        }
        return completed
    }

    private fun awaitTailCompletion(): Boolean {
        synchronized(lock) {
            val deadline = clockMillis() + writeCompletionTimeoutMillis
            while (state == State.ACTIVE && !tailCompleted) {
                val remaining = deadline - clockMillis()
                if (remaining <= 0L) {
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
            if (chunk.payload.size > NiuBleLegacyMaxPayload) return false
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
            if (protocolVersion != 21 && !niuBleIsValidatedLegacyChunk(frame)) return false
            if (niuBleIsValidatedLegacyJpegChunk(frame)) return false
            if (protocolVersion != 21 && (frame[0].toInt() and 0xFF) != NiuBleLegacyRetransmitAckCommand) return false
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
                    failLocked("重传写入超时")
                    return false
                }
                waitLocked(remaining)
            }
            return state == State.ACTIVE && retryCompleted
        }
    }

    override fun nextWrite(): NiuBleNavigationWrite? = synchronized(lock) {
        if (state != State.ACTIVE || !providerReadyLocked() || inFlight != null) return null
        if (queue.isEmpty()) return null
        val blocker = try { module?.let { startup.blocked(it, request = false) } }
            catch (_: RuntimeException) { "导航状态读取失败" }
        if (blocker != null) {
            failLocked(blocker)
            return null
        }
        val next = queue.pollFirst() ?: return null
        inFlight = next
        if (next.isTargetedRetry) {
            if (next.index != retryExpectedIndex ||
                retryExpectedCommand != NiuBleLegacyRetransmitAckCommand
            ) {
                failLocked("重传状态不一致")
                return null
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

    override fun nextEncodedFrame(): ByteArray? = nextWrite()?.frame

    override fun onWriteCompleted(mode: NiuBleWriteMode, success: Boolean) {
        var failure: String? = null
        synchronized(lock) {
            if (expiredLocked()) return
            val current = inFlight ?: return
            // A late or foreign callback must not complete the current write. An
            // acknowledged callback for a requested no-response frame is the safe fallback
            // and still belongs to this write; the reverse is never accepted.
            val sameWrite = current.mode == mode ||
                (current.mode == NiuBleWriteMode.NO_RESPONSE &&
                    mode == NiuBleWriteMode.ACKNOWLEDGED)
            if (!sameWrite) return
            inFlight = null
            if (!success) {
                failure = "写入失败"
                failLocked("写入失败")
            } else if (current.index < 0) {
                controlWritten = current.index == -control
            } else if (current.isTargetedRetry) {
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
            } else if (current.isTail) {
                tailInFlight = false
                tailCompleted = true
                ackDeadline = clockMillis() + ackTimeoutMillis
                earlyAck?.let {
                    earlyAck = null
                    deliveredAck = it
                }
            }
            lock.notifyAll()
        }
        if (failure != null) {
            abortOnce(failure)
        } else {
            runCatching { provider.wake() }
        }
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
        synchronized(lock) {
            if (generation != connectionId || state != State.ACTIVE) return false
            if (!providerReadyLocked()) return false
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
                                failLocked(stage.label + " · 仪表返回异常，未发送图片")
                                return false
                            }
                            null -> return false
                        }
                    } else if (boundVersion == 21) {
                        NiuBleImageFrame.controlFailure21(payload, boundTarget, expected)?.let {
                            failLocked(it)
                            return false
                        }
                        codec.accepts(boundVersion, boundTarget, expected, payload)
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
                            failLocked("$stage · 仪表返回异常" + (status?.let { "（状态 $it）" } ?: "（CD 回执）"))
                            return false
                        }
                        true
                    }
                } catch (_: RuntimeException) {
                    failLocked("图片业务回执解析失败")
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
            if (tailCompleted && ackDeadline >= 0L && clockMillis() > ackDeadline) return false
            if (tailCompleted && deliveredAck != null) return false
            val groupStart = (expected / groupSize) * groupSize
            val ack = if (protocolVersion == 21) {
                val reply = NiuBleImageFrame.reply(21, provider.target, payload, 3, expected)
                    as? NiuBleImageFrame.Reply.Chunk ?: return false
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
                    false
                }
                is NiuBleInnerAckResult.Accepted -> {
                    if (tailCompleted) {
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

    private fun onRetryNotificationLocked(payload: ByteArray): Boolean {
        val expected = retryExpectedIndex
        if (expected < 0 || expected !in 0 until totalChunks) return false
        if (retryExpectedCommand != NiuBleLegacyRetransmitAckCommand) return false
        if (!retryInFlight && !retryCompleted) {
            lastError = "重传写入尚未在途"
            return false
        }
        val now = clockMillis()
        if (retryDeadline < 0L || now > retryDeadline) {
            lastError = "重传确认超时"
            return false
        }
        if (retryInFlight && retryEarlyAck != null) return false
        if (retryCompleted && retryDeliveredAck != null) return false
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
                false
            }
            is NiuBleInnerAckResult.Accepted -> {
                if (retryCompleted) {
                    retryDeliveredAck = decoded.ack
                } else {
                    retryEarlyAck = decoded.ack
                }
                lock.notifyAll()
                true
            }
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
                val remaining = deadline - clockMillis()
                if (remaining <= 0L) break
                waitLocked(remaining)
            }
            // Timeout or cancellation drops any buffered early ACK.
            earlyAck = null
            if (state == State.ACTIVE) lastError = "确认超时"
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
            val remaining = deadline - clockMillis()
            if (remaining <= 0L) break
            waitLocked(remaining)
        }
        val stillActive = state == State.ACTIVE
        clearRetryLocked()
        if (stillActive) lastError = "确认超时"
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
        connectionGeneration == connectionId && ready

    override fun isReady(): Boolean = ready

    /** Explicit local cancellation from the host or a disconnected provider. */
    fun cancel(reason: String = "已取消") {
        synchronized(lock) {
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
            lastError = reason
            photoLog?.record("图片任务取消 · $reason")
            lock.notifyAll()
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
        if (control != 0) photoLog?.record("图片初始化 · " + reason)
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
        lock.notifyAll()
    }

    private fun providerReadyLocked(): Boolean = try {
        !expiredLocked() && provider.isReady() && provider.navigationModule === module &&
            module?.checksum == checksumCapability && module?.taskMtu == navigationTaskMtu &&
            boundId == provider.connectionId && boundMtu == provider.mtu &&
            boundTarget == provider.target && boundVersion == provider.protocolVersion &&
            provider.hasNavigationProfile()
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
