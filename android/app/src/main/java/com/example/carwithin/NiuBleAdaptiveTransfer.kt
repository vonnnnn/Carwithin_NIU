package com.example.carwithin

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * Pure, bounded continuous-projection adaptation. Confirmation latency and retransmit
 * feedback can lower the next frame's JPEG quality and add interval backoff; healthy
 * frames recover both gradually. The user's configured quality is always the ceiling,
 * quality never drops below 1, backoff never exceeds its cap, and forced/first frames
 * use the full configured quality and base interval.
 */
internal class NiuBleAdaptiveTransfer(
    upperQuality: Int = 100,
    private val latencyHighMs: Long = 900L,
    private val latencyHealthyMs: Long = 500L,
    private val healthyFramesToRecover: Int = 3,
    private val qualityDegradeStep: Int = 8,
    private val qualityRecoverStep: Int = 4,
    private val initialBackoffMs: Long = 100L,
    private val maxBackoffMs: Long = 1500L,
    private val backoffRecoverStepMs: Long = 100L,
    upperBytes: Int = NiuBleAdaptiveMaxImageBytes,
    minimumBytes: Int = 1024,
    private val byteDegradeStep: Int = 1024,
    private val byteRecoverStep: Int = 512,
    throughputBudgetMs: Long = 800L,
) {
    private val minTargetBytes = minimumBytes.coerceIn(1, NiuBleAdaptiveMaxImageBytes)
    private val budgetTargetMs = throughputBudgetMs.coerceAtLeast(1L)

    var upperQuality: Int = upperQuality.coerceIn(1, 100)
        private set

    var quality: Int = this.upperQuality
        private set

    var backoffMs: Long = 0L
        private set

    var upperBytes: Int = upperBytes.coerceIn(minTargetBytes, NiuBleAdaptiveMaxImageBytes)
        private set

    var targetBytes: Int = this.upperBytes
        private set

    var healthyStreak: Int = 0
        private set

    private val byteDegrade = byteDegradeStep.coerceAtLeast(1)
    private val byteRecover = byteRecoverStep.coerceAtLeast(0)

    private val highMs = latencyHighMs.coerceAtLeast(0L)
    private val healthyMs = latencyHealthyMs.coerceIn(0L, highMs)
    private val recoverFrames = healthyFramesToRecover.coerceAtLeast(1)
    private val degradeStep = qualityDegradeStep.coerceAtLeast(1)
    private val recoverStep = qualityRecoverStep.coerceAtLeast(0)
    private val backoffCap = maxBackoffMs.coerceAtLeast(0L)
    private val firstBackoff = initialBackoffMs.coerceIn(0L, backoffCap)
    private val backoffRecoverStep = backoffRecoverStepMs.coerceAtLeast(0L)

    fun updateUpperQuality(value: Int) {
        upperQuality = value.coerceIn(1, 100)
        quality = quality.coerceIn(1, upperQuality)
    }

    fun updateUpperBytes(value: Int) {
        upperBytes = value.coerceIn(minTargetBytes, NiuBleAdaptiveMaxImageBytes)
        targetBytes = targetBytes.coerceIn(minTargetBytes, upperBytes)
    }

    fun reset(newUpperQuality: Int) = reset(newUpperQuality, upperBytes)

    fun reset(newUpperQuality: Int, newUpperBytes: Int) {
        upperQuality = newUpperQuality.coerceIn(1, 100)
        quality = upperQuality
        upperBytes = newUpperBytes.coerceIn(minTargetBytes, NiuBleAdaptiveMaxImageBytes)
        targetBytes = upperBytes
        backoffMs = 0L
        healthyStreak = 0
    }

    fun qualityForNextFrame(forceFull: Boolean = false): Int =
        if (forceFull) upperQuality else quality.coerceIn(1, upperQuality)

    fun byteTargetForNextFrame(forceFull: Boolean = false): Int =
        if (forceFull) upperBytes else targetBytes.coerceIn(minTargetBytes, upperBytes)

    /** Restores the user's untouched per-image limit after a too-low dynamic target stalls encoding. */
    fun fallbackToUpperBytes(): Boolean {
        val changed = targetBytes < upperBytes
        targetBytes = upperBytes
        healthyStreak = 0
        return changed
    }

    /** Returns true when the feedback was treated as stress. */
    fun record(durationMs: Long, retransmits: Int, bytes: Int = 0): Boolean {
        val duration = durationMs.coerceAtLeast(0L)
        val retry = retransmits.coerceAtLeast(0)
        val actualBytes = bytes.coerceAtLeast(0)
        val stressed = retry > 0 || duration >= highMs
        val healthy = retry == 0 && duration <= healthyMs
        when {
            stressed -> {
                quality = (quality - degradeStep).coerceAtLeast(1)
                backoffMs = when {
                    backoffMs <= 0L -> firstBackoff
                    backoffMs >= backoffCap -> backoffCap
                    else -> (backoffMs * 2).coerceAtMost(backoffCap)
                }
                val basis = if (actualBytes > 0) minOf(targetBytes, actualBytes) else targetBytes
                val slowTarget = (basis - byteDegrade).coerceIn(minTargetBytes, upperBytes)
                val throughputTarget = if (actualBytes > 0 && duration > 0L) {
                    ((actualBytes.toLong() * budgetTargetMs) / duration)
                        .coerceIn(minTargetBytes.toLong(), upperBytes.toLong()).toInt()
                } else {
                    slowTarget
                }
                targetBytes = minOf(slowTarget, throughputTarget).coerceIn(minTargetBytes, upperBytes)
                healthyStreak = 0
            }
            healthy -> {
                healthyStreak++
                if (healthyStreak >= recoverFrames) {
                    quality = (quality + recoverStep).coerceAtMost(upperQuality)
                    backoffMs = (backoffMs - backoffRecoverStep).coerceAtLeast(0L)
                    targetBytes = (targetBytes + byteRecover).coerceAtMost(upperBytes)
                }
            }
            else -> healthyStreak = 0
        }
        return stressed
    }

    fun intervalMs(baseIntervalMs: Long, forceFull: Boolean = false): Long =
        baseIntervalMs.coerceAtLeast(0L) + if (forceFull) 0L else backoffMs

    /** Elapsed time of the current cycle is always deducted from the target interval. */
    fun remainingDelayMs(baseIntervalMs: Long, elapsedMs: Long, forceFull: Boolean = false): Long =
        (intervalMs(baseIntervalMs, forceFull) - elapsedMs.coerceAtLeast(0L)).coerceAtLeast(0L)
}

internal data class NiuBleTransferStatsSnapshot(
    val confirmedFrames: Int,
    val fps: Double,
    val confirmMs: Double,
    val effectiveKiBPerSecond: Double,
    val retransmitPercent: Double,
    val targetBytes: Int,
)

/**
 * Bounded sliding window over real completion receipts. Frames stay in the window for a
 * fixed wall-clock span, so idle gaps lower FPS and throughput instead of keeping stale
 * peaks, and resolution drops to null (waiting) when the link is idle or reset.
 */
internal class NiuBleTransferStats(
    windowMs: Long = 3_000L,
    capacity: Int = 32,
) {
    private data class Sample(
        val atMs: Long,
        val bytes: Int,
        val durationMs: Long,
        val retransmits: Int,
        val chunks: Int,
        val targetBytes: Int,
    )

    private val spanMs = windowMs.coerceAtLeast(1L)
    private val maxSamples = capacity.coerceAtLeast(1)
    private val samples = ArrayDeque<Sample>()

    @Synchronized fun record(
        completedAtMs: Long,
        bytes: Int,
        durationMs: Long,
        retransmits: Int,
        chunks: Int,
        targetBytes: Int,
    ) {
        samples.addLast(
            Sample(
                atMs = completedAtMs,
                bytes = bytes.coerceAtLeast(0),
                durationMs = durationMs.coerceAtLeast(0L),
                retransmits = retransmits.coerceAtLeast(0),
                chunks = chunks.coerceAtLeast(0),
                targetBytes = targetBytes.coerceAtLeast(0),
            ),
        )
        while (samples.size > maxSamples) samples.removeFirst()
        prune(completedAtMs)
    }

    @Synchronized fun snapshot(nowMs: Long): NiuBleTransferStatsSnapshot? {
        prune(nowMs)
        if (samples.isEmpty()) return null
        val totalBytes = samples.sumOf { it.bytes.toLong() }
        val totalDuration = samples.sumOf { it.durationMs }
        val totalRetransmits = samples.sumOf { it.retransmits }
        val totalChunks = samples.sumOf { it.chunks }
        val sentUnits = totalChunks + totalRetransmits
        val seconds = spanMs / 1000.0
        return NiuBleTransferStatsSnapshot(
            confirmedFrames = samples.size,
            fps = samples.size / seconds,
            confirmMs = totalDuration.toDouble() / samples.size,
            effectiveKiBPerSecond = totalBytes / 1024.0 / seconds,
            retransmitPercent = if (sentUnits > 0) totalRetransmits * 100.0 / sentUnits else 0.0,
            targetBytes = samples.last().targetBytes,
        )
    }

    @Synchronized fun reset() {
        samples.clear()
    }

    private fun prune(nowMs: Long) {
        while (samples.isNotEmpty()) {
            val oldest = samples.first()
            if (oldest.atMs > nowMs || nowMs - oldest.atMs > spanMs) samples.removeFirst() else break
        }
    }
}

/** Process-local live stats for the home BLE card; reset on disconnect or stop. */
internal object NiuBleTransferStatsStore {
    private val stats = NiuBleTransferStats()
    private val _snapshot = MutableStateFlow<NiuBleTransferStatsSnapshot?>(null)
    val snapshot: StateFlow<NiuBleTransferStatsSnapshot?> = _snapshot.asStateFlow()

    @Synchronized fun record(
        nowMs: Long,
        bytes: Int,
        durationMs: Long,
        retransmits: Int,
        chunks: Int,
        targetBytes: Int,
    ) {
        stats.record(nowMs, bytes, durationMs, retransmits, chunks, targetBytes)
        _snapshot.value = stats.snapshot(nowMs)
    }

    @Synchronized fun tick(nowMs: Long) {
        val next = stats.snapshot(nowMs)
        if (next != _snapshot.value) _snapshot.value = next
    }

    @Synchronized fun reset() {
        stats.reset()
        if (_snapshot.value != null) _snapshot.value = null
    }
}

internal fun formatNiuBlePhotoReceipt(count: Int, bytes: Int, elapsedMs: Long, chunks: Int, retries: Int): String =
    "已确认 $count 张 · $elapsedMs ms\n$bytes 字节 · $chunks 片 · 补发 $retries 片"

internal fun formatNiuBleTransferStats(snapshot: NiuBleTransferStatsSnapshot?): String {
    if (snapshot == null) return "传输统计 · 等待确认真实回执"
    return String.format(
        java.util.Locale.ROOT,
        "确认 %.1f FPS · %.0f ms · %.1f KiB/s\n重传 %.1f%% · 目标 %.1f KiB",
        snapshot.fps,
        snapshot.confirmMs,
        snapshot.effectiveKiBPerSecond,
        snapshot.retransmitPercent,
        snapshot.targetBytes / 1024.0,
    )
}

internal enum class NiuBleAutoReconnectPhase {
    IDLE,
    READY,
    WAITING,
    CONNECTING,
    WAITING_AUTHORIZATION,
    RESUMED,
    EXHAUSTED,
    CANCELLED,
    MANUAL_RETRY,
}

internal data class NiuBleReconnectAttempt(
    val token: Long,
    val attempt: Int,
    val identity: String,
)

/**
 * Pure, token-guarded reconnect state machine. It is armed only for an explicitly
 * enabled active continuous session and never authorizes anything itself. Every
 * transition invalidates older callback tokens; authorization rejection or exhaustion
 * ends in a terminal state that requires manual retry.
 */
internal class NiuBleAutoReconnect(
    val maxAttempts: Int = 3,
    private val backoffMs: List<Long> = listOf(500L, 1500L, 3000L),
) {
    init {
        require(maxAttempts >= 1)
        require(backoffMs.isNotEmpty() && backoffMs.all { it >= 0L })
    }

    var phase: NiuBleAutoReconnectPhase = NiuBleAutoReconnectPhase.IDLE
        private set

    var currentToken: Long = 0L
        private set

    var attemptCount: Int = 0
        private set

    var identity: String? = null
        private set

    var lastFailure: String? = null
        private set

    private var nextAttemptAtMs = 0L

    val isRecovering: Boolean
        get() = phase == NiuBleAutoReconnectPhase.WAITING ||
            phase == NiuBleAutoReconnectPhase.CONNECTING ||
            phase == NiuBleAutoReconnectPhase.WAITING_AUTHORIZATION

    fun isCurrent(token: Long): Boolean = token != 0L && token == currentToken

    fun arm(newIdentity: String): Boolean {
        val clean = newIdentity.trim()
        if (clean.isEmpty()) {
            cancel(null)
            return false
        }
        currentToken++
        identity = clean
        attemptCount = 0
        lastFailure = null
        nextAttemptAtMs = 0L
        phase = NiuBleAutoReconnectPhase.READY
        return true
    }

    fun onUnexpectedDisconnect(enabled: Boolean, nowMs: Long): Boolean {
        if (!enabled || identity == null) return false
        if (phase != NiuBleAutoReconnectPhase.READY && phase != NiuBleAutoReconnectPhase.RESUMED) {
            return false
        }
        currentToken++
        attemptCount = 0
        lastFailure = null
        nextAttemptAtMs = nowMs + backoffMs[0]
        phase = NiuBleAutoReconnectPhase.WAITING
        return true
    }

    fun waitingRemainingMs(nowMs: Long): Long =
        if (phase == NiuBleAutoReconnectPhase.WAITING) {
            (nextAttemptAtMs - nowMs).coerceAtLeast(0L)
        } else {
            -1L
        }

    fun nextAttempt(nowMs: Long): NiuBleReconnectAttempt? {
        if (phase != NiuBleAutoReconnectPhase.WAITING || nowMs < nextAttemptAtMs) return null
        if (attemptCount >= maxAttempts) {
            currentToken++
            phase = NiuBleAutoReconnectPhase.EXHAUSTED
            return null
        }
        currentToken++
        attemptCount++
        phase = NiuBleAutoReconnectPhase.CONNECTING
        return NiuBleReconnectAttempt(currentToken, attemptCount, identity ?: return null)
    }

    fun onConnected(token: Long): Boolean {
        if (token != currentToken || phase != NiuBleAutoReconnectPhase.CONNECTING) return false
        phase = NiuBleAutoReconnectPhase.WAITING_AUTHORIZATION
        return true
    }

    fun onAuthorizationAvailable(token: Long): Boolean {
        if (token != currentToken || phase != NiuBleAutoReconnectPhase.WAITING_AUTHORIZATION) {
            return false
        }
        phase = NiuBleAutoReconnectPhase.RESUMED
        return true
    }

    /** Returns true when another bounded attempt was scheduled. */
    fun onAttemptFailed(token: Long, nowMs: Long, reason: String? = null): Boolean {
        if (token != currentToken) return false
        if (phase != NiuBleAutoReconnectPhase.CONNECTING &&
            phase != NiuBleAutoReconnectPhase.WAITING_AUTHORIZATION
        ) return false
        lastFailure = reason
        currentToken++
        if (attemptCount >= maxAttempts) {
            phase = NiuBleAutoReconnectPhase.EXHAUSTED
            return false
        }
        val index = attemptCount.coerceAtMost(backoffMs.lastIndex)
        nextAttemptAtMs = nowMs + backoffMs[index]
        phase = NiuBleAutoReconnectPhase.WAITING
        return true
    }

    /** Permission or authorization rejection permanently ends this reconnect sequence. */
    fun rejectAuthorization(token: Long, reason: String? = null): Boolean {
        if (token != currentToken) return false
        if (phase != NiuBleAutoReconnectPhase.CONNECTING &&
            phase != NiuBleAutoReconnectPhase.WAITING_AUTHORIZATION
        ) return false
        lastFailure = reason
        currentToken++
        phase = NiuBleAutoReconnectPhase.MANUAL_RETRY
        return true
    }

    fun cancel(reason: String? = null) {
        currentToken++
        identity = null
        attemptCount = 0
        lastFailure = reason
        nextAttemptAtMs = 0L
        phase = NiuBleAutoReconnectPhase.CANCELLED
    }
}

internal sealed interface NiuBleReconnectStatus {
    data object Idle : NiuBleReconnectStatus
    data class Waiting(val attempt: Int, val maxAttempts: Int, val delayMs: Long) : NiuBleReconnectStatus
    data class Reconnecting(val attempt: Int, val maxAttempts: Int) : NiuBleReconnectStatus
    data class WaitingAuthorization(val attempt: Int, val maxAttempts: Int) : NiuBleReconnectStatus
    data object Resumed : NiuBleReconnectStatus
    data class Failed(val message: String) : NiuBleReconnectStatus
    data class Cancelled(val message: String) : NiuBleReconnectStatus
}

internal const val NiuBleReconnectWaitLimitMs = 120_000L
internal const val NiuBleReconnectResumedGraceMs = 3_000L

internal sealed interface NiuBleReconnectWaitDecision {
    data class Continue(val delayMs: Long) : NiuBleReconnectWaitDecision
    data object Resume : NiuBleReconnectWaitDecision
    data class Stop(val message: String) : NiuBleReconnectWaitDecision
}

/**
 * Bounded decision for the live-loop wait after an unexpected disconnect. Terminal or
 * unexpected status stops instead of spinning, an invalid resumed session gets only a
 * short grace period, and the whole wait has a hard limit.
 */
internal fun niuBleReconnectWaitDecision(
    status: NiuBleReconnectStatus,
    nowMs: Long,
    startedAtMs: Long,
    resumedAtMs: Long?,
    freshSessionReady: Boolean,
    overallTimeoutMs: Long = NiuBleReconnectWaitLimitMs,
    resumeGraceMs: Long = NiuBleReconnectResumedGraceMs,
): NiuBleReconnectWaitDecision {
    if ((nowMs - startedAtMs).coerceAtLeast(0L) >= overallTimeoutMs) {
        return NiuBleReconnectWaitDecision.Stop("自动重连等待超时，请手动重试")
    }
    return when (status) {
        NiuBleReconnectStatus.Idle ->
            NiuBleReconnectWaitDecision.Stop("自动重连已取消，请手动重试")
        is NiuBleReconnectStatus.Failed ->
            NiuBleReconnectWaitDecision.Stop(status.message)
        is NiuBleReconnectStatus.Cancelled ->
            NiuBleReconnectWaitDecision.Stop(status.message)
        NiuBleReconnectStatus.Resumed -> when {
            freshSessionReady -> NiuBleReconnectWaitDecision.Resume
            resumedAtMs == null ||
                (nowMs - resumedAtMs).coerceAtLeast(0L) < resumeGraceMs ->
                NiuBleReconnectWaitDecision.Continue(100L)
            else ->
                NiuBleReconnectWaitDecision.Stop("自动重连已恢复但图片会话不可用，请手动重试")
        }
        is NiuBleReconnectStatus.Waiting,
        is NiuBleReconnectStatus.Reconnecting,
        is NiuBleReconnectStatus.WaitingAuthorization ->
            NiuBleReconnectWaitDecision.Continue(120L)
    }
}

/**
 * Main-thread runtime for one NiuBleSection. It only reconnects the originally bound
 * address when the user enabled auto reconnect, and restarts the existing GATT,
 * notification and vehicle authorization flow. It never grants authorization itself.
 */
internal class NiuBleLiveReconnectController(
    context: Context,
    private val controller: NiuBleController,
    private val liveHost: NiuLiveAuthorizationHost,
    private val diagnostics: NiuBleDiagnosticLog,
) {
    private val context = context.applicationContext
    private val main = Handler(Looper.getMainLooper())
    private val machine = NiuBleAutoReconnect()
    private val _status = MutableStateFlow<NiuBleReconnectStatus>(NiuBleReconnectStatus.Idle)
    val status: StateFlow<NiuBleReconnectStatus> = _status.asStateFlow()

    private var boundAddress: String? = null
    private var boundPresetDigest: String? = null
    private var boundModel: NiuPhotoModel? = null
    private var armed = false
    private var channelRetryAt = 0L
    private var reconnectActive = false
    private var scheduled: Runnable? = null
    private var watcher: Runnable? = null
    private var attemptStartedAt = 0L
    private var sawConnecting = false
    private var notifyRequested = false
    private var authRequested = false

    fun readStatus(): NiuBleReconnectStatus = _status.value

    fun arm(model: NiuPhotoModel, session: NiuBleFileSession?, autoReconnect: Boolean) {
        stopTimers()
        reconnectActive = false
        armed = false
        boundAddress = null
        boundPresetDigest = null
        boundModel = null
        channelRetryAt = 0L
        val address = liveHost.state.context?.peer?.takeIf { it.isNotBlank() }
            ?: controller.state.value.connectedAddress
        if (!autoReconnect || session == null || address == null) {
            machine.cancel(null)
            _status.value = NiuBleReconnectStatus.Idle
            return
        }
        val preset = NiuBlePresets.selected(context)
        val credentials = NiuKqiCredentialVault.current()
        if (preset?.digest != niuBleDeviceDigest(address) ||
            credentials?.matchesPeer(address) != true
        ) {
            machine.cancel(null)
            _status.value = NiuBleReconnectStatus.Idle
            return
        }
        boundAddress = address
        boundPresetDigest = preset?.digest
        boundModel = model
        armed = machine.arm(address)
        _status.value = NiuBleReconnectStatus.Idle
    }

    fun beginUnexpectedDisconnect(
        autoReconnect: Boolean,
        screenCapture: Boolean,
        failedSession: NiuBleFileSession,
    ): Boolean {
        if (!autoReconnect || screenCapture) return false
        val address = boundAddress ?: return false
        if (!armed || !contextMatches(address)) {
            armed = false
            machine.cancel("context")
            _status.value = NiuBleReconnectStatus.Failed("预设或车辆已切换，无法自动重连，请手动重试。")
            return false
        }
        val current = controller.state.value
        if (current.connectedAddress?.equals(address, ignoreCase = true) == false ||
            current.connectingAddress != null) return false
        val linkLost = current.connectedAddress == null || !current.notify.listening
        val now = SystemClock.elapsedRealtime()
        if (!linkLost) {
            val auth = liveHost.state
            if (!niuCanRecoverImageChannel(failedSession.connectionId,
                    controller.liveConnectionContext()?.generation, auth.context?.generation,
                    auth.authorized, NiuAuthorizedIntegration.imageAvailability().session != null,
                    now, channelRetryAt)) return false
        }
        if (!machine.onUnexpectedDisconnect(true, now)) return false
        if (!linkLost) {
            channelRetryAt = now + 30_000L
            diagnostics.record("蓝牙仍连接，原图片通道失效 · 重新连接同一仪表并重新授权")
            liveHost.stop()
            controller.disconnect()
        }
        reconnectActive = true
        armed = false
        _status.value = NiuBleReconnectStatus.Waiting(1, machine.maxAttempts,
            machine.waitingRemainingMs(now))
        diagnostics.record("连续投屏意外断连 · 自动重连 1/${machine.maxAttempts} 等待退避")
        scheduleNext(machine.waitingRemainingMs(now), machine.currentToken)
        return true
    }

    fun onContextChanged(model: NiuPhotoModel?, presetDigest: String?, autoReconnect: Boolean) {
        if (boundAddress == null && !reconnectActive) return
        val changed = (boundModel != null && model != boundModel) ||
            (boundPresetDigest != null && presetDigest != boundPresetDigest) ||
            !autoReconnect
        if (!changed) return
        if (reconnectActive || machine.isRecovering) {
            stopTimers()
            machine.cancel("context")
            reconnectActive = false
            armed = false
            boundAddress = null
            boundPresetDigest = null
            boundModel = null
            liveHost.stop()
            controller.disconnect()
            _status.value = NiuBleReconnectStatus.Failed("预设、车型或模式已切换，已停止自动重连，请手动重试。")
            diagnostics.record("自动重连已取消 · 预设、车型或模式切换")
        } else {
            stopTimers()
            machine.cancel(null)
            armed = false
            boundAddress = null
            boundPresetDigest = null
            boundModel = null
        }
    }

    fun cancel(reason: String) {
        val wasActive = reconnectActive || machine.isRecovering
        stopTimers()
        machine.cancel(reason)
        reconnectActive = false
        armed = false
        boundAddress = null
        boundPresetDigest = null
        boundModel = null
        if (wasActive) {
            liveHost.stop()
            controller.disconnect()
            _status.value = NiuBleReconnectStatus.Cancelled("$reason，已停止自动重连。")
            diagnostics.record("自动重连已取消 · $reason")
        } else {
            _status.value = NiuBleReconnectStatus.Idle
        }
    }

    fun dispose() {
        cancel("连续发送结束")
        main.removeCallbacksAndMessages(null)
    }

    private fun contextMatches(address: String): Boolean =
        boundPresetDigest != null &&
            NiuBlePresets.selected(context)?.digest == boundPresetDigest &&
            niuBleDeviceDigest(address) == boundPresetDigest &&
            NiuKqiCredentialVault.current()?.matchesPeer(address) == true

    private fun scheduleNext(delayMs: Long, scheduleToken: Long) {
        scheduled?.let(main::removeCallbacks)
        val runnable = Runnable {
            scheduled = null
            if (!reconnectActive || machine.phase != NiuBleAutoReconnectPhase.WAITING ||
                machine.currentToken != scheduleToken
            ) return@Runnable
            val attempt = machine.nextAttempt(SystemClock.elapsedRealtime())
            if (attempt == null) {
                reconnectActive = false
                armed = false
                _status.value = NiuBleReconnectStatus.Failed("自动重连已用完，请检查蓝牙与授权后手动重试。")
                diagnostics.record("自动重连失败次数耗尽 · 需手动重试")
                return@Runnable
            }
            runAttempt(attempt)
        }
        scheduled = runnable
        main.postDelayed(runnable, delayMs.coerceAtLeast(0L))
    }

    private fun runAttempt(attempt: NiuBleReconnectAttempt) {
        if (!reconnectActive || !machine.isCurrent(attempt.token)) return
        if (!contextMatches(attempt.identity)) {
            abort(context = true, token = attempt.token,
                message = "预设或车辆已切换，无法自动重连，请手动重试。")
            return
        }
        if (!NiuBleController.hasPermissions(context, NiuBleController.connectPermissions())) {
            abort(context = true, token = attempt.token,
                message = "缺少蓝牙权限，已停止自动重连，请手动重试。")
            return
        }
        attemptStartedAt = SystemClock.elapsedRealtime()
        sawConnecting = false
        notifyRequested = false
        authRequested = false
        _status.value = NiuBleReconnectStatus.Reconnecting(attempt.attempt, machine.maxAttempts)
        diagnostics.record("自动重连尝试 ${attempt.attempt}/${machine.maxAttempts} · 原绑定仪表")
        controller.connect(attempt.identity)
        scheduleWatch(attempt)
    }

    private fun scheduleWatch(attempt: NiuBleReconnectAttempt) {
        watcher?.let(main::removeCallbacks)
        val runnable = object : Runnable {
            override fun run() {
                watcher = null
                if (!reconnectActive || !machine.isCurrent(attempt.token)) return
                pollAttempt(attempt)
            }
        }
        watcher = runnable
        main.postDelayed(runnable, 150L)
    }

    private fun pollAttempt(attempt: NiuBleReconnectAttempt) {
        if (!contextMatches(attempt.identity)) {
            abort(context = true, token = attempt.token,
                message = "预设或车辆已切换，已停止自动重连，请手动重试。")
            return
        }
        val now = SystemClock.elapsedRealtime()
        val current = controller.state.value
        if (machine.phase == NiuBleAutoReconnectPhase.CONNECTING) {
            if (current.connectingAddress != null) sawConnecting = true
            val targetConnected = current.connectedAddress?.equals(attempt.identity, ignoreCase = true) == true
            if (targetConnected) {
                if (current.gattRoles != null && !notifyRequested &&
                    current.notify.phase == NiuBleNotifyPhase.OFF
                ) {
                    if (!NiuBleController.hasPermissions(context, NiuBleController.connectPermissions())) {
                        abort(context = true, token = attempt.token,
                            message = "缺少蓝牙权限，已停止自动重连，请手动重试。")
                        return
                    }
                    notifyRequested = true
                    controller.startNotifications()
                }
                when (current.notify.phase) {
                    NiuBleNotifyPhase.LISTENING -> {
                        val binding = controller.liveConnectionContext()
                        if (binding != null && !authRequested && machine.onConnected(attempt.token)) {
                            authRequested = true
                            _status.value = NiuBleReconnectStatus.WaitingAuthorization(
                                attempt.attempt, machine.maxAttempts,
                            )
                            diagnostics.record("自动重连已恢复连接与通知 · 等待重新授权")
                            if (!liveHost.start(binding)) {
                                val auth = liveHost.state
                                if (auth.status in fatalAuthorizationStatuses) {
                                    abort(context = false, token = attempt.token,
                                        message = "车辆重新授权不可用，请手动重试。")
                                } else {
                                    failAttempt(attempt, auth.reason)
                                }
                                return
                            }
                        }
                    }
                    NiuBleNotifyPhase.ERROR, NiuBleNotifyPhase.TIMEOUT -> {
                        failAttempt(attempt, "通知恢复失败")
                        return
                    }
                    else -> Unit
                }
            } else if (current.connectedAddress == null && current.connectingAddress == null &&
                (current.phase == NiuBleConnectionPhase.ERROR ||
                    current.phase == NiuBleConnectionPhase.DISCONNECTED) &&
                (sawConnecting || now - attemptStartedAt > 300L)
            ) {
                failAttempt(attempt, "蓝牙连接失败")
                return
            }
            if (now - attemptStartedAt > 35_000L) {
                failAttempt(attempt, "自动重连超时")
                return
            }
        } else if (machine.phase == NiuBleAutoReconnectPhase.WAITING_AUTHORIZATION) {
            val linkUp = current.connectedAddress?.equals(attempt.identity, ignoreCase = true) == true &&
                current.notify.listening
            if (!linkUp) {
                failAttempt(attempt, "重连后链路再次断开")
                return
            }
            val auth = liveHost.state
            if (auth.authorized && auth.image == NiuLiveCapabilityState.BOUND &&
                auth.context?.peer?.equals(attempt.identity, ignoreCase = true) == true
            ) {
                val live = NiuAuthorizedIntegration.imageAvailability()
                val session = live.session
                if (live.available && session != null &&
                    session.connectionId == auth.context?.generation &&
                    machine.onAuthorizationAvailable(attempt.token)
                ) {
                    reconnectActive = false
                    armed = true
                    stopTimers()
                    _status.value = NiuBleReconnectStatus.Resumed
                    diagnostics.record("自动重连并重新授权成功 · 从首图恢复")
                    return
                }
            } else if (auth.status in fatalAuthorizationStatuses) {
                abort(context = false, token = attempt.token,
                    message = "车辆重新授权未通过，已停止自动重连，请手动重试。")
                return
            }
            if (now - attemptStartedAt > 45_000L) {
                failAttempt(attempt, "重新授权超时")
                return
            }
        } else {
            return
        }
        scheduleWatch(attempt)
    }

    private val fatalAuthorizationStatuses = setOf(
        NiuLiveAuthorizationStatus.DENIED,
        NiuLiveAuthorizationStatus.TIMED_OUT,
        NiuLiveAuthorizationStatus.RETRY_EXHAUSTED,
        NiuLiveAuthorizationStatus.CANCELLED,
        NiuLiveAuthorizationStatus.EXPIRED,
        NiuLiveAuthorizationStatus.UNAVAILABLE,
        NiuLiveAuthorizationStatus.NO_SDK,
        NiuLiveAuthorizationStatus.BLOCKED,
    )

    private fun failAttempt(attempt: NiuBleReconnectAttempt, reason: String) {
        if (!machine.isCurrent(attempt.token)) return
        stopTimers()
        liveHost.stop()
        controller.disconnect()
        val retry = machine.onAttemptFailed(attempt.token, SystemClock.elapsedRealtime(), reason)
        if (retry) {
            val next = (machine.attemptCount + 1).coerceAtMost(machine.maxAttempts)
            val remaining = machine.waitingRemainingMs(SystemClock.elapsedRealtime())
            _status.value = NiuBleReconnectStatus.Waiting(next, machine.maxAttempts, remaining)
            diagnostics.record("自动重连第 ${attempt.attempt}/${machine.maxAttempts} 次未成功 · 继续退避")
            scheduleNext(remaining, machine.currentToken)
        } else {
            reconnectActive = false
            armed = false
            _status.value = NiuBleReconnectStatus.Failed("自动重连已用完，请检查蓝牙与授权后手动重试。")
            diagnostics.record("自动重连失败次数耗尽 · 需手动重试")
        }
    }

    private fun abort(context: Boolean, token: Long, message: String) {
        if (!machine.isCurrent(token)) return
        stopTimers()
        if (context) {
            machine.cancel(message)
        } else {
            machine.rejectAuthorization(token, message)
        }
        reconnectActive = false
        armed = false
        boundAddress = null
        boundPresetDigest = null
        boundModel = null
        liveHost.stop()
        if (context) controller.disconnect()
        _status.value = NiuBleReconnectStatus.Failed(message)
        diagnostics.record("自动重连已停止 · 需手动重试")
    }

    private fun stopTimers() {
        scheduled?.let(main::removeCallbacks)
        scheduled = null
        watcher?.let(main::removeCallbacks)
        watcher = null
    }
}

internal fun niuCanRecoverImageChannel(
    failedId: Long, connectedId: Long?, authorizedId: Long?, authorized: Boolean,
    hasReadySession: Boolean, now: Long, retryAt: Long,
): Boolean = failedId > 0 && connectedId == failedId && authorizedId == failedId &&
    authorized && !hasReadySession && now >= retryAt
