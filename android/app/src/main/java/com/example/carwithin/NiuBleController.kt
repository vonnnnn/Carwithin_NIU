package com.example.carwithin

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.UUID

internal data class NiuBleUiState(
    val devices: List<NiuBleDevice> = emptyList(),
    val scanning: Boolean = false,
    val status: String = "尚未扫描附近蓝牙设备。",
    val phase: NiuBleConnectionPhase = NiuBleConnectionPhase.IDLE,
    val connectingAddress: String? = null,
    val connectedAddress: String? = null,
    val connectedName: String? = null,
    val services: List<NiuBleService> = emptyList(),
    val protocolMatches: List<NiuBleServiceMatch> = emptyList(),
    val detectedProtocolVersion: Int? = null,
    val gattRoles: NiuBleGattRoles? = null,
    val gattRoleFailure: NiuBleGattRoleFailure? = null,
    val observedMtu: Int? = null,
    val notify: NiuBleNotifyState = NiuBleNotifyState(),
    val businessSessionAvailable: Boolean = false,
    val liveAuthorization: NiuBleLiveAuthorizationBinding? = null,
) {
    val connected: Boolean get() = connectedAddress != null
}

/**
 * Foreground-only scanner, GATT service viewer and opt-in notification listener. It never
 * pairs, authenticates, reads, sends files or talks to the network; it also never
 * persists or logs an address or notification contents.
 *
 * Notifications stay off until the user explicitly enables them after discovery. The only
 * write path is the tightly scoped internal authorized-navigation transport, which has no
 * provider in this build, so TX remains disabled. All Android callbacks and state changes
 * are posted to the main looper and checked against the live connection generation.
 */
@SuppressLint("MissingPermission")
internal class NiuBleController(
    context: Context, private val diagnostics: NiuBleDiagnosticLog, private val preferLink: Boolean = false,
    private val phoneHotspotSetup: Boolean = false,
) : NiuKqiImageHandoffHost {
    private val context = context.applicationContext

    init {
        registerLiveController(this)
    }

    override fun photoConfirmationRecorder(binding: NiuLiveConnectionContext): (() -> Unit)? {
        val credentials = NiuKqiCredentialVault.current() ?: return null
        if (!NiuBlePhotoPolicy.evidenceAllowed(credentials, binding)) return null
        val key = NiuBlePhotoPolicy.key(binding, niuCurrentVehicleDigest(credentials) ?: return null)
        val prefs = context.getSharedPreferences("niu_photo_receipts", Context.MODE_PRIVATE)
        if (NiuBlePhotoPolicy.recent(prefs.getLong(key, 0L), System.currentTimeMillis())) {
            diagnostics.record(NiuBlePhotoPolicy.HISTORY)
        }
        return {
            if (NiuKqiCredentialVault.current() === credentials &&
                NiuBlePhotoPolicy.evidenceAllowed(credentials, binding)) {
                prefs.edit().putLong(key, System.currentTimeMillis()).apply()
                diagnostics.record(NiuBlePhotoPolicy.CONFIRMED)
            }
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private val mutableState = MutableStateFlow(NiuBleUiState())
    val state = mutableState.asStateFlow()

    private val generation = NiuBleGeneration()
    private var scanner: BluetoothLeScanner? = null
    private var scanCallback: ScanCallback? = null
    private var gatt: BluetoothGatt? = null
    private var scanDeviceLimit = NiuBleMaxDevices

    private var connectionToken = 0L
    private val notifyTracker = NiuBleNotifyTracker()
    private var notifyCharacteristic: BluetoothGattCharacteristic? = null
    private var cccdDescriptor: BluetoothGattDescriptor? = null
    private var txCharacteristic: BluetoothGattCharacteristic? = null
    private var observedMtu: Int? = null

    private var notifyOp = 0L
    private var notifyOperationActive = false
    private var notifyOpEnable = false
    private var mtuWaiter = 0L
    private var pendingCccd: BluetoothGattDescriptor? = null
    private var cccdWriteInFlight = false

    private val txGate = NiuBleTxGate()
    private var navigationSession: NiuBleAuthorizedNavigationSession? = null
    private var txWriteInFlight = false
    private var txWriteMode = NiuBleWriteMode.ACKNOWLEDGED
    private var txWriteSession: NiuBleAuthorizedNavigationSession? = null
    private var exitTimeoutSession: NiuBleMixedWriteSession? = null
    private val captureStatusSourceId = System.identityHashCode(this)
    private var captureBusToken = -1L
    private var captureBusLoaded = false
    private var captureBusValue: Boolean? = null

    private fun captureCanBusForCurrentConnection(): Boolean? {
        if (captureBusLoaded && captureBusToken == connectionToken) return captureBusValue
        captureBusToken = connectionToken
        captureBusLoaded = true
        captureBusValue = NiuKqiCredentialVault.current()?.projectionFeatures?.get(NiuKqiCloud.CAN_BUS)
        return captureBusValue
    }

    private fun updateCaptureStatusOnMain() {
        val current = mutableState.value
        val connected = current.connectedAddress != null
        val phase = current.notify.phase
        val notification = when {
            !connected && current.phase == NiuBleConnectionPhase.CONNECTING -> "未知"
            !connected -> "未连接"
            phase == NiuBleNotifyPhase.LISTENING -> "监听中"
            phase == NiuBleNotifyPhase.OFF -> "未开启"
            phase == NiuBleNotifyPhase.ENABLING -> "订阅中"
            phase == NiuBleNotifyPhase.STOPPING -> "停止中"
            phase == NiuBleNotifyPhase.ERROR -> "错误"
            phase == NiuBleNotifyPhase.TIMEOUT -> "超时"
            else -> "未知"
        }
        val protocol = liveConnectionContext()?.protocolVersion
            ?: current.detectedProtocolVersion?.takeIf { it in setOf(10, 20, 21) }
        val bus = if (connected) captureCanBusForCurrentConnection() else null
        val connectionLabel = if (!connected && current.phase == NiuBleConnectionPhase.CONNECTING) "连接中" else null
        NiuWheelCapture.updateStatus(connected, notification, protocol, bus, captureStatusSourceId, connectionLabel)
    }

    private class HotspotExchange(
        val op: NiuHotspot20,
        val owner: NiuLiveConnectionContext,
        val fxCompatiblePoll: Boolean,
        val valid: () -> Boolean,
    ) {
        val done = java.util.concurrent.CountDownLatch(1)
        @Volatile var cancelled = false
        var written = false
        var reply: ByteArray? = null
        var result: ByteArray? = null
        /** Safe shape only: response code and total bytes, never payload bytes. */
        var replyShape: String? = null
    }

    private class FxHotspotTask(
        val owner: NiuLiveConnectionContext,
        val deadline: Long,
        val contextValid: () -> Boolean,
    ) {
        val done = java.util.concurrent.CountDownLatch(1)
        @Volatile var cancelled = false
        @Volatile var outcome: NiuFxHotspotOutcome? = null
        var resolvingTimeout = false
        var session: NiuFxHotspotSetupSession? = null
        var attempt: FxHotspotAttemptState? = null
        var pendingRunnable: Runnable? = null
        var writeInFlight = false
        var inFlightFrame: ByteArray? = null
        fun valid(): Boolean = contextValid() && android.os.SystemClock.elapsedRealtime() < deadline
    }

    /**
     * Bounded compatibility-attempt state retained from the setup exchange through its
     * read-only polling phase so one additional distinct 01 25 challenge can be answered.
     */
    private class FxHotspotAttemptState(
        val owner: NiuLiveConnectionContext,
        val guard: NiuFxHotspotChallengeGuard,
        val sessionKey: () -> String?,
        val setup: NiuHotspot20,
        private val baseValid: () -> Boolean,
    ) {
        @Volatile var ended = false
        @Volatile var lateReplyBlocksStart = false
        fun valid(): Boolean = !ended && baseValid()
    }
    @Volatile private var hotspotPending: HotspotExchange? = null
    @Volatile private var fxHotspotPending: FxHotspotTask? = null
    private var hotspotWriteInFlight = false
    @Volatile private var fxHotspotAttempt: FxHotspotAttemptState? = null
    @Volatile private var fxStatusNotice: ByteArray? = null
    @Volatile private var fxStatusNoticeOwner: NiuLiveConnectionContext? = null
    @Volatile private var fxStatusNoticeAttempt: FxHotspotAttemptState? = null
    @Volatile private var fxStatusNoticeAt = 0L
    private var fxLateChallengeWriteInFlight = false
    private var fxLateChallengeFrame: ByteArray? = null
    private val fxLateChallengeQueue = ArrayDeque<ByteArray>()

    private fun wipeFxLateChallengeQueue() {
        while (fxLateChallengeQueue.isNotEmpty()) fxLateChallengeQueue.removeFirst().fill(0)
    }

    private fun clearFxHotspotAttemptOnMain(expected: FxHotspotAttemptState? = null) {
        if (expected != null && fxHotspotAttempt !== expected) return
        val old = fxHotspotAttempt
        fxHotspotAttempt = null
        clearFxStatusNotice()
        old?.ended = true
        old?.guard?.clear()
        wipeFxLateChallengeQueue()
    }

    @Synchronized
    private fun storeFxStatusNotice(
        owner: NiuLiveConnectionContext,
        attempt: FxHotspotAttemptState,
        field: ByteArray,
    ) {
        fxStatusNotice?.fill(0)
        fxStatusNotice = field.copyOf()
        fxStatusNoticeOwner = owner
        fxStatusNoticeAttempt = attempt
        fxStatusNoticeAt = android.os.SystemClock.elapsedRealtime()
    }

    @Synchronized
    private fun clearFxStatusNotice() {
        fxStatusNotice?.fill(0)
        fxStatusNotice = null
        fxStatusNoticeOwner = null
        fxStatusNoticeAttempt = null
        fxStatusNoticeAt = 0L
    }

    /**
     * Latest validated v21 command-0x02 status notification for this exact live FX attempt.
     * Only used when the synchronous projection query replies without a 40-byte status field.
     */
    @Synchronized
    fun latestFxStatusNotice(owner: NiuLiveConnectionContext): ByteArray? {
        val data = fxStatusNotice ?: return null
        val noticeOwner = fxStatusNoticeOwner ?: return null
        val noticeAttempt = fxStatusNoticeAttempt ?: return null
        if (!noticeOwner.sameAs(owner) || noticeOwner.generation != owner.generation) return null
        if (fxHotspotAttempt !== noticeAttempt || !noticeAttempt.valid()) return null
        if (android.os.SystemClock.elapsedRealtime() - fxStatusNoticeAt > 30_000L) return null
        return data.copyOf()
    }

    /** Releases the attempt-scoped late-challenge responder; an already-started write callback is still consumed. */
    fun endFxHotspotAttempt(owner: NiuLiveConnectionContext) {
        val action = Runnable {
            val pending = fxHotspotPending
            if (pending != null && pending.owner.sameAs(owner) && pending.owner.generation == owner.generation) {
                pending.attempt?.let { attempt ->
                    attempt.ended = true
                    attempt.guard.clear()
                }
            }
            val attempt = fxHotspotAttempt ?: return@Runnable
            if (!attempt.owner.sameAs(owner) || attempt.owner.generation != owner.generation) return@Runnable
            clearFxHotspotAttemptOnMain(attempt)
        }
        if (android.os.Looper.myLooper() == android.os.Looper.getMainLooper()) action.run() else main.post(action)
    }

    /** Sends a queued late challenge response only when no primary/query write is active. */
    private fun trySendFxLateChallengeOnMain() {
        if (fxLateChallengeWriteInFlight) return
        val attempt = fxHotspotAttempt
        if (attempt == null) {
            wipeFxLateChallengeQueue()
            return
        }
        if (!attempt.valid()) {
            clearFxHotspotAttemptOnMain(attempt)
            return
        }
        if (fxLateChallengeQueue.isEmpty()) return
        if (fxHotspotPending != null || hotspotPending != null || hotspotWriteInFlight) return
        val link = gatt ?: return
        val characteristic = txCharacteristic ?: return
        if (mutableState.value.gattRoles?.txAcknowledgedWrite != true || !notifyTracker.state.listening ||
            kqiAuth != null || kqiWriteInFlight || instructionPending != null || txWriteInFlight ||
            navigationSession != null || txGate.isBound || notifyOperationActive || cccdWriteInFlight) return
        val frame = fxLateChallengeQueue.removeFirst()
        val limit = niuBleAcknowledgedWriteLimit(observedMtu)
        if (limit <= 0 || frame.size > limit) {
            frame.fill(0)
            wipeFxLateChallengeQueue()
            return
        }
        val copy = frame.copyOf()
        frame.fill(0)
        fxLateChallengeFrame?.fill(0)
        fxLateChallengeFrame = copy
        if (!writeBusinessFrame(link, characteristic, copy)) {
            copy.fill(0)
            fxLateChallengeFrame = null
            wipeFxLateChallengeQueue()
            diagnostics.writeFailed("网络二次校验响应")
            return
        }
        fxLateChallengeWriteInFlight = true
        diagnostics.submitted("网络二次校验响应", copy.size)
    }

    /** Exclusive-busy guard used by legacy operations and other callers' begin checks. */
    fun hotspotIdle(owner: NiuLiveConnectionContext) = hotspotPending == null && fxHotspotPending == null &&
        liveConnectionContext()?.sameAs(owner) == true && mutableState.value.liveAuthorization?.generation == owner.generation

    /**
     * Live/authorized check for the owning FX compatibility chain while its own setup task
     * or authenticated FX tcpHost poll is in flight. Other owners, legacy polls, concurrent
     * transactions and cancelled/expired work remain excluded; begin checks still use the
     * exclusive [hotspotIdle] guard.
     */
    fun hotspotSetupLive(owner: NiuLiveConnectionContext): Boolean {
        val liveOwner = liveConnectionContext()?.sameAs(owner) == true
        val liveGeneration = mutableState.value.liveAuthorization?.generation == owner.generation
        val setup = fxHotspotPending
        val poll = hotspotPending
        val now = android.os.SystemClock.elapsedRealtime()
        val kind = when {
            setup != null && poll == null -> NiuHotspotPendingKind.FX_SETUP
            setup == null && poll != null ->
                if (poll.fxCompatiblePoll) NiuHotspotPendingKind.FX_POLL else NiuHotspotPendingKind.OTHER
            setup == null && poll == null -> NiuHotspotPendingKind.NONE
            else -> NiuHotspotPendingKind.OTHER
        }
        val active = when (kind) {
            NiuHotspotPendingKind.FX_SETUP -> {
                val task = setup
                task != null && !task.cancelled &&
                    task.owner.sameAs(owner) && task.owner.generation == owner.generation &&
                    (now < task.deadline || (task.resolvingTimeout && Looper.myLooper() == Looper.getMainLooper()))
            }
            NiuHotspotPendingKind.FX_POLL -> {
                val task = poll
                task != null && task.fxCompatiblePoll && !task.cancelled &&
                    task.owner.sameAs(owner) && task.owner.generation == owner.generation &&
                    task.valid()
            }
            else -> false
        }
        val owned = when (kind) {
            NiuHotspotPendingKind.FX_SETUP -> setup?.owner?.sameAs(owner) == true &&
                setup?.owner?.generation == owner.generation
            NiuHotspotPendingKind.FX_POLL -> poll?.owner?.sameAs(owner) == true &&
                poll?.owner?.generation == owner.generation
            else -> false
        }
        return niuFxHotspotSetupLiveAllowed(
            ownerMatches = liveOwner,
            generationMatches = liveGeneration,
            pendingKind = kind,
            pendingOwnedByOwner = owned,
            pendingActiveUnexpiredAuthorized = active,
        )
    }

    // Only the IO caller waits. GATT ownership and callbacks stay serialized on main.
    fun exchangeHotspot(owner: NiuLiveConnectionContext, op: NiuHotspot20, timeout: Long, authorized: () -> Boolean): ByteArray? =
        exchangeHotspotInternal(owner, op, timeout, authorized, allowFxProtocol21Query = false, closeOnTimeout = true)

    /** Fixed v21 projection query for FX phone-hotspot attempts, even on a negotiated v20 link. */
    fun exchangeFxHotspotQuery(
        owner: NiuLiveConnectionContext,
        op: NiuHotspot20,
        timeout: Long,
        authorized: () -> Boolean,
    ): ByteArray? {
        if (!op.isQuery || op.protocolVersion != 21 || owner.protocolVersion !in setOf(20, 21)) return null
        val attempt = fxHotspotAttempt
        fun allowed() = authorized() && (attempt == null ||
            (attempt === fxHotspotAttempt && attempt.owner.sameAs(owner) &&
                !attempt.ended && !attempt.lateReplyBlocksStart))
        if (!allowed()) return null
        return exchangeHotspotInternal(
            owner, op, timeout, ::allowed, allowFxProtocol21Query = true, closeOnTimeout = false,
        )?.takeIf { allowed() }
    }

    private fun exchangeHotspotInternal(
        owner: NiuLiveConnectionContext,
        op: NiuHotspot20,
        timeout: Long,
        authorized: () -> Boolean,
        allowFxProtocol21Query: Boolean,
        closeOnTimeout: Boolean,
    ): ByteArray? {
        if (Looper.myLooper() == Looper.getMainLooper() || timeout <= 0) return null
        val protocolOk = owner.protocolVersion == op.protocolVersion ||
            (allowFxProtocol21Query && owner.protocolVersion in setOf(20, 21) &&
                op.protocolVersion == 21 && op.isQuery)
        if (!protocolOk) return null
        val deadline = android.os.SystemClock.elapsedRealtime() + timeout
        val task = HotspotExchange(op, owner, allowFxProtocol21Query) {
            authorized() && liveConnectionContext()?.sameAs(owner) == true &&
                mutableState.value.liveAuthorization?.generation == owner.generation &&
                android.os.SystemClock.elapsedRealtime() < deadline
        }
        main.post {
            val link = gatt
            val characteristic = txCharacteristic
            if (op.frame.size > niuBleAcknowledgedWriteLimit(observedMtu)) {
                diagnostics.record("网络请求超过当前蓝牙单次写入上限，未发送")
                task.done.countDown()
                return@post
            }
            fxHotspotAttempt?.let { attempt -> if (!attempt.valid()) clearFxHotspotAttemptOnMain(attempt) }
            trySendFxLateChallengeOnMain()
            if (task.cancelled || !task.valid() || !hotspotIdle(owner) || link == null || characteristic == null ||
                hotspotWriteInFlight || fxLateChallengeWriteInFlight || fxLateChallengeQueue.isNotEmpty() ||
                mutableState.value.gattRoles?.txAcknowledgedWrite != true || !notifyTracker.state.listening ||
                kqiAuth != null || kqiWriteInFlight || instructionPending != null || txWriteInFlight ||
                navigationSession != null || txGate.isBound || notifyOperationActive || cccdWriteInFlight) {
                task.done.countDown()
                return@post
            }
            hotspotPending = task
            if (!writeBusinessFrame(link, characteristic, op.frame.copyOf())) finishHotspot(null)
            else {
                hotspotWriteInFlight = true
                diagnostics.submitted(when {
                    op.dashboardRestart -> "仪表重启请求"
                    op.isQuery -> "网络状态查询"
                    else -> "车辆 Wi-Fi 配网"
                }, op.frame.size)
            }
        }
        try {
            return if (task.done.await(timeout, java.util.concurrent.TimeUnit.MILLISECONDS)) task.result else null
        } finally {
            task.cancelled = true
            if (closeOnTimeout) {
                main.post {
                    // No transaction number. Retire a timed-out link before another operation.
                    if (hotspotPending === task) closeGattOnMain()
                }
            } else {
                // FX polling: retire the timed-out query without closing the live BLE session;
                // late replies are ignored because no pending task remains.
                val retired = java.util.concurrent.CountDownLatch(1)
                main.post {
                    if (hotspotPending === task) finishHotspot(null)
                    retired.countDown()
                }
                retired.await(1, java.util.concurrent.TimeUnit.SECONDS)
            }
        }
    }

    private fun finishHotspot(result: ByteArray?) {
        val task = hotspotPending ?: return
        hotspotPending = null
        if (!task.cancelled && result != null && task.valid()) task.result = result
        diagnostics.record(if (task.op.dashboardRestart) {
            if (task.result?.singleOrNull() == 1.toByte()) "仪表重启请求已应答，重启结果待确认"
            else "仪表重启请求未确认，未重试"
        } else when (task.result?.size) {
            40 -> "已收到仪表网络状态 · " + niuProjectionStatusSummary(task.result!!)
            1 -> "已收到热点配置回执"
            else -> {
                if (task.op.isQuery && !task.replyShape.isNullOrBlank()) {
                    diagnostics.record("状态查询回复 · ${task.replyShape} · 未携带 40 字节接口状态")
                }
                if (task.op.channelOccupied) "车辆报告 Wi-Fi 通道被占用" else "网络业务未确认"
            }
        })
        task.done.countDown()
        if (gatt != null && !hotspotWriteInFlight && hotspotPending == null) {
            trySendFxLateChallengeOnMain()
        }
    }

    private fun fxHotspotOutcomeLog(outcome: NiuFxHotspotOutcome): String = when (outcome) {
        NiuFxHotspotOutcome.Acked -> "已收到热点配置回执"
        NiuFxHotspotOutcome.AckAbsentAfterWrite -> "已写入手机热点配置但未收到回执，仅待只读核实"
        NiuFxHotspotOutcome.WifiOccupied -> "车辆报告 Wi-Fi 通道被占用"
        NiuFxHotspotOutcome.BluetoothOccupied -> "车辆报告蓝牙通道被占用"
        is NiuFxHotspotOutcome.StatusCode -> "热点配置状态码 ${outcome.code}"
        is NiuFxHotspotOutcome.Abnormal -> "热点配置异常回执"
        NiuFxHotspotOutcome.Rejected -> "网络业务未确认"
    }

    /**
     * FX Pro 2025 compatibility transaction: read-only preparation frames spaced 200 ms,
     * one credential write, optional single 01 25 secondary challenge response, then wait
     * for 0x93 without ever retransmitting the credential. A successful write with no ACK
     * only returns [NiuFxHotspotOutcome.AckAbsentAfterWrite] for later read-only polling.
     */
    fun exchangeFxHotspot(
        owner: NiuLiveConnectionContext,
        plan: NiuFxHotspotPlan,
        timeout: Long,
        authorized: () -> Boolean,
        sessionKey: () -> String?,
    ): NiuFxHotspotOutcome {
        if (Looper.myLooper() == Looper.getMainLooper() || timeout <= 0 ||
            owner.protocolVersion !in setOf(20, 21) || !authorized() || sessionKey() == null ||
            fxHotspotPending != null || hotspotPending != null ||
            liveConnectionContext()?.sameAs(owner) != true ||
            mutableState.value.liveAuthorization?.generation != owner.generation) {
            return NiuFxHotspotOutcome.Rejected
        }
        val deadline = android.os.SystemClock.elapsedRealtime() + timeout
        val contextValid: () -> Boolean = {
            authorized() && liveConnectionContext()?.sameAs(owner) == true &&
                mutableState.value.liveAuthorization?.generation == owner.generation
        }
        val task = FxHotspotTask(owner, deadline, contextValid)
        val guard = NiuFxHotspotChallengeGuard()
        val session = NiuFxHotspotSetupSession(plan, sessionKey, contextValid, challengeGuard = guard)
        task.session = session
        task.attempt = FxHotspotAttemptState(owner, guard, sessionKey, plan.setup, contextValid)
        main.post {
            val link = gatt
            val characteristic = txCharacteristic
            if (task.cancelled || !task.valid() || fxHotspotPending != null || hotspotPending != null ||
                hotspotWriteInFlight || fxLateChallengeWriteInFlight || fxLateChallengeQueue.isNotEmpty() ||
                link == null || characteristic == null ||
                mutableState.value.gattRoles?.txAcknowledgedWrite != true || !notifyTracker.state.listening ||
                kqiAuth != null || kqiWriteInFlight || instructionPending != null || txWriteInFlight ||
                navigationSession != null || txGate.isBound || notifyOperationActive || cccdWriteInFlight) {
                finishFxHotspotTask(task, NiuFxHotspotOutcome.Rejected)
                return@post
            }
            val limit = niuBleAcknowledgedWriteLimit(observedMtu)
            if (limit <= 0 || plan.setupFrame.size > limit || plan.prepFrames.any { it.size > limit }) {
                diagnostics.record("网络请求超过当前蓝牙单次写入上限，未发送")
                finishFxHotspotTask(task, NiuFxHotspotOutcome.Rejected)
                return@post
            }
            clearFxHotspotAttemptOnMain()
            fxHotspotPending = task
            executeFxHotspotActionsOnMain(task, session.start())
        }
        try {
            if (task.done.await(timeout, java.util.concurrent.TimeUnit.MILLISECONDS)) {
                return task.outcome ?: NiuFxHotspotOutcome.Rejected
            }
            val finalized = java.util.concurrent.CountDownLatch(1)
            main.post {
                if (fxHotspotPending === task) {
                    resolveFxTimeoutOnMain(task)
                } else if (task.outcome == null) {
                    finishFxHotspotTask(task, NiuFxHotspotOutcome.Rejected)
                }
                finalized.countDown()
            }
            finalized.await(2_000, java.util.concurrent.TimeUnit.MILLISECONDS)
            return task.outcome ?: NiuFxHotspotOutcome.Rejected
        } finally {
            task.cancelled = true
            main.post {
                task.pendingRunnable?.let { main.removeCallbacks(it) }
                task.pendingRunnable = null
                if (fxHotspotPending === task && task.outcome == null) {
                    finishFxHotspotTask(task, NiuFxHotspotOutcome.Rejected)
                }
            }
        }
    }

    private fun executeFxHotspotActionsOnMain(
        task: FxHotspotTask,
        actions: List<NiuFxHotspotAction>,
    ) {
        val session = task.session ?: return
        for (action in actions) {
            if (fxHotspotPending !== task || task.cancelled) return
            when (action) {
                is NiuFxHotspotAction.Write -> {
                    if (!task.valid() || !sendFxHotspotFrameOnMain(task, action.kind, action.frame)) {
                        val next = session.onWriteCompleted(false)
                        val outcome = next.filterIsInstance<NiuFxHotspotAction.Finish>().lastOrNull()?.outcome
                            ?: NiuFxHotspotOutcome.Rejected
                        finishFxHotspotTask(task, outcome)
                    }
                    return
                }
                is NiuFxHotspotAction.DelayedWrite -> {
                    val runnable = Runnable {
                        if (fxHotspotPending !== task || task.cancelled) return@Runnable
                        task.pendingRunnable = null
                        if (!task.valid()) {
                            finishFxHotspotTask(task, NiuFxHotspotOutcome.Rejected)
                            return@Runnable
                        }
                        if (!session.markWriteStarted(action.kind)) {
                            finishFxHotspotTask(task, session.result ?: NiuFxHotspotOutcome.Rejected)
                            return@Runnable
                        }
                        if (!sendFxHotspotFrameOnMain(task, action.kind, action.frame)) {
                            executeFxHotspotActionsOnMain(task, session.onWriteCompleted(false))
                        }
                    }
                    task.pendingRunnable = runnable
                    main.postDelayed(runnable, action.delayMs)
                    return
                }
                is NiuFxHotspotAction.Finish -> {
                    finishFxHotspotTask(task, action.outcome)
                    return
                }
            }
        }
    }

    private fun sendFxHotspotFrameOnMain(
        task: FxHotspotTask,
        kind: NiuFxHotspotWriteKind,
        frame: ByteArray,
    ): Boolean {
        if (fxHotspotPending !== task || task.cancelled || !task.valid() || task.writeInFlight) return false
        val link = gatt ?: return false
        val characteristic = txCharacteristic ?: return false
        if (mutableState.value.gattRoles?.txAcknowledgedWrite != true || !notifyTracker.state.listening ||
            kqiAuth != null || kqiWriteInFlight || instructionPending != null || txWriteInFlight ||
            navigationSession != null || txGate.isBound || notifyOperationActive || cccdWriteInFlight ||
            hotspotPending != null) return false
        val copy = frame.copyOf()
        task.inFlightFrame = copy
        if (!writeBusinessFrame(link, characteristic, copy)) {
            copy.fill(0)
            task.inFlightFrame = null
            return false
        }
        task.writeInFlight = true
        diagnostics.submitted(when (kind) {
            NiuFxHotspotWriteKind.PREPARATION -> "网络准备查询"
            NiuFxHotspotWriteKind.SETUP -> "车辆 Wi-Fi 配网"
            NiuFxHotspotWriteKind.CHALLENGE -> "网络二次校验响应"
        }, copy.size)
        return true
    }

    // Permit the owner check solely while classifying the expired operation.
    // task.valid() still enforces the original deadline on every write.
    private fun resolveFxTimeoutOnMain(task: FxHotspotTask) {
        task.resolvingTimeout = true
        val outcome = try {
            if (task.cancelled || !task.contextValid()) NiuFxHotspotOutcome.Rejected
            else task.session?.onTimeout()?.filterIsInstance<NiuFxHotspotAction.Finish>()
                ?.lastOrNull()?.outcome ?: NiuFxHotspotOutcome.Rejected
        } finally {
            task.resolvingTimeout = false
        }
        finishFxHotspotTask(task, outcome, closeGatt = outcome != NiuFxHotspotOutcome.AckAbsentAfterWrite)
    }

    private fun finishFxHotspotTask(
        task: FxHotspotTask,
        outcome: NiuFxHotspotOutcome,
        closeGatt: Boolean = false,
    ) {
        if (task.outcome != null) {
            task.done.countDown()
            return
        }
        task.outcome = outcome
        task.pendingRunnable?.let { main.removeCallbacks(it) }
        task.pendingRunnable = null
        task.session?.discard()
        task.inFlightFrame?.fill(0)
        task.inFlightFrame = null
        task.writeInFlight = false
        val wasPending = fxHotspotPending === task
        if (wasPending) fxHotspotPending = null
        val attempt = task.attempt
        if (outcome == NiuFxHotspotOutcome.Acked || outcome == NiuFxHotspotOutcome.AckAbsentAfterWrite) {
            if (attempt != null && attempt.valid()) {
                clearFxHotspotAttemptOnMain()
                fxHotspotAttempt = attempt
            } else if (attempt != null) {
                attempt.ended = true
                attempt.guard.clear()
            }
        } else if (attempt != null) {
            if (fxHotspotAttempt === attempt) clearFxHotspotAttemptOnMain(attempt)
            else {
                attempt.ended = true
                attempt.guard.clear()
            }
        }
        diagnostics.record(fxHotspotOutcomeLog(outcome))
        task.done.countDown()
        if (closeGatt && wasPending) closeGattOnMain()
    }

    private var kqiAuth: NiuKqiAuthSession? = null
    private var kqiAuthCallback: ((NiuKqiAuthResult) -> Unit)? = null
    private var kqiWriteInFlight = false
    private val authWriteOrder = NiuAuthWriteOrder()
    private var kqiAuthRun: KqiAuthRun? = null
    private var kqiAuthRunSequence = 0L
    private var kqiAuthWriteSerial = 0L
    private var kqiAuthPacingRunnable: Runnable? = null
    private var notifyListeningAtMs: Long? = null
    private var notifyListeningToken = 0L
    private val kqiTimeout = Runnable {
        finishKqiAuth(NiuKqiAuthResult.Failed("车辆认证超时"), NiuKqiAuthLogOutcome.TIMEOUT)
    }

    private class KqiAuthRun(
        val token: Long,
        val connectionToken: Long,
        val accountProtocolVersion: Int,
        val measuredProtocolVersion: Int?,
        val authProtocolVersion: Int,
        val binding: NiuKqiAuthLogBinding,
        val pacingApplies: Boolean,
        val notifyListeningAtMs: Long?,
        val credentialIdentity: String?,
    ) {
        var phase = NiuKqiAuthLogPhase.PREPARING
        var firstFrameSentAtMs: Long? = null
        var lastWriteAtMs: Long? = null
        var lastReplyAtMs: Long? = null
        var lastReplyKind: NiuKqiAuthReplyKind? = null
        var subscriptionToFirstFrameMs: Long? = null
        var writeToReplyMs: Long? = null
        var replyToSecondFrameMs: Long? = null
        var awaitingPacing = false
    }

    private var instructionPending: ((NiuInstructionResult) -> Unit)? = null
    private val instructionTimeout = Runnable {
        finishInstruction(NiuInstructionResult.Failed("指令响应超时"))
    }


    private val scanTimeout = Runnable {
        finishScanOnMain(
            if (mutableState.value.devices.isEmpty()) "未发现蓝牙设备，可重试扫描"
            else "扫描结束，请选择自己的蓝牙设备"
        )
    }
    private val connectTimeout = Runnable {
        if (mutableState.value.connectingAddress != null) {
            closeGattOnMain()
            setStatus("蓝牙连接超时，请重试", NiuBleConnectionPhase.ERROR)
        }
    }
    private val discoveryTimeout = Runnable {
        val current = mutableState.value
        if (current.connectedAddress != null && current.services.isEmpty()) {
            closeGattOnMain()
            setStatus("GATT 服务发现超时，请重试", NiuBleConnectionPhase.ERROR)
        }
    }
    private val mtuTimeout = Runnable {
        val op = mtuWaiter
        if (op == 0L) return@Runnable
        mtuWaiter = 0L
        if (!notifyOperationActive || op != notifyOp) return@Runnable
        // A descriptor write must never be overlapped by a late MTU timeout.
        if (cccdWriteInFlight) return@Runnable
        diagnostics.record("MTU 协商超时 · 保持未知")
        // The MTU stays unknown; the CCCD write is still serialized after this callback.
        writeCccdOnMain(op, enable = true)
    }
    private val notifyTimeout = Runnable {
        if (!notifyOperationActive) return@Runnable
        if (notifyOpEnable) {
            // A late descriptor callback cannot be trusted on the same handle: release it.
            failNotifyOnMain(NiuBleNotifyPhase.TIMEOUT, "开启通知超时，连接已重置")
            closeGattOnMain()
            setStatus("开启通知超时，连接已重置，请重新连接", NiuBleConnectionPhase.DISCONNECTED)
        } else {
            failNotifyOnMain(NiuBleNotifyPhase.TIMEOUT, "停止通知超时，连接已重置")
            closeGattOnMain()
            setStatus("停止通知超时，连接已重置，请重新连接", NiuBleConnectionPhase.DISCONNECTED)
        }
    }
    private val txTimeout = Runnable {
        if (!txWriteInFlight) return@Runnable
        txWriteInFlight = false
        val mode = txWriteMode
        val session = txWriteSession
        txWriteSession = null
        txGate.complete()
        txGate.unbind()
        runCatching { session?.onWriteCompleted(mode, false) }
        diagnostics.writeFailed("导航写入超时")
        setStatus("授权导航写入超时，已停止发送")
    }
    private val exitTimeout = Runnable {
        val session = exitTimeoutSession
        exitTimeoutSession = null
        runCatching { session?.expireNavigationExitIfNeeded() }
    }

    private fun armNavigationExitTimeout(session: NiuBleAuthorizedNavigationSession?) {
        val mixed = session as? NiuBleMixedWriteSession ?: return
        val delay = mixed.navigationExitReplyDelayMillis() ?: return
        exitTimeoutSession = mixed
        main.removeCallbacks(exitTimeout)
        main.postDelayed(exitTimeout, delay.coerceAtLeast(1L))
    }

    fun startScan(preferred: String? = null) = main.post { startScanOnMain(preferred) }

    fun connect(address: String) = main.post { connectOnMain(address) }

    fun stopScan() = main.post {
        finishScanOnMain("扫描已停止，请选择自己的蓝牙设备")
    }

    fun disconnect() = main.post {
        finishScanOnMain(null)
        closeGattOnMain()
        setStatus("已断开蓝牙连接", NiuBleConnectionPhase.DISCONNECTED)
    }

    fun onScreenExit() = main.post {
        val active = mutableState.value.scanning || mutableState.value.connected ||
            mutableState.value.connectingAddress != null
        finishScanOnMain(null)
        closeGattOnMain()
        if (active) setStatus("已停止蓝牙扫描并断开连接", NiuBleConnectionPhase.DISCONNECTED)
    }

    fun onBackground() = main.post {
        val active = mutableState.value.scanning || mutableState.value.connected ||
            mutableState.value.connectingAddress != null
        finishScanOnMain(null)
        closeGattOnMain()
        if (active) setStatus("应用进入后台，已停止蓝牙扫描并断开连接", NiuBleConnectionPhase.DISCONNECTED)
    }

    /** Real live GATT measurement for the current connection generation; never cached or guessed. */
    internal fun liveGattConnectionContext(): NiuLiveConnectionContext? {
        val token = connectionToken
        if (token <= 0L || !generation.isCurrent(token)) return null
        val current = mutableState.value
        val address = current.connectedAddress ?: return null
        val match = niuBlePrimaryCompleteMatch(
            current.protocolMatches,
            current.detectedProtocolVersion,
        ) ?: return null
        return NiuLiveConnectionContext(
            peer = address,
            generation = token,
            protocolVersion = match.protocolVersion,
        )
    }

    /**
     * The exact context a live SDK adapter may bind to. It stays null until GATT is connected,
     * the primary NIU service pair is complete and the user has explicitly enabled notifications.
     */
    override fun liveConnectionContext(): NiuLiveConnectionContext? {
        val current = mutableState.value
        if (current.gattRoles == null || !current.notify.listening) return null
        return liveGattConnectionContext()
    }

    /** Real observed ATT MTU only; never an offline estimate. */
    override fun liveObservedMtu(): Int? = observedMtu

    /** Records the last observed GATT protocol for the currently connected device only. */
    private fun recordObservedGattProtocolOnMain() {
        val current = mutableState.value
        val address = current.connectedAddress ?: return
        val match = niuBlePrimaryCompleteMatch(
            current.protocolMatches,
            current.detectedProtocolVersion,
        ) ?: return
        NiuBlePresets.recordProtocol(context, niuBleDeviceDigest(address), match.protocolVersion)
    }

    /** Publishes a live binding only while its generation and notification state still match. */
    internal fun publishLiveAuthorizationBinding(binding: NiuBleLiveAuthorizationBinding) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { publishLiveAuthorizationBinding(binding) }
            return
        }
        val current = mutableState.value
        val token = connectionToken
        if (token <= 0L || token != binding.generation || !generation.isCurrent(token)) return
        if (current.connectedAddress == null || !current.notify.listening) return
        if (niuBlePrimaryCompleteMatch(current.protocolMatches, current.detectedProtocolVersion) == null) {
            return
        }
        mutableState.value = current.copy(liveAuthorization = binding)
    }

    internal fun clearLiveAuthorizationBinding(generation: Long? = null) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            main.post { clearLiveAuthorizationBinding(generation) }
            return
        }
        val current = mutableState.value
        val binding = current.liveAuthorization ?: return
        if (generation != null && binding.generation != generation) return
        mutableState.value = current.copy(liveAuthorization = null)
    }

    /** Verified local IPv4 candidates for the live route status; no scan, pairing or write. */
    internal fun liveNetworkSnapshot(): NiuLiveNetworkSnapshot {
        val connectivity = context.getSystemService(ConnectivityManager::class.java)
        val configured = mutableListOf<NiuSubnetInterface>()
        val interfaceNetworks = mutableMapOf<String, android.net.Network>()
        if (connectivity != null) {
            for (network in connectivity.allNetworks) {
                val capabilities = connectivity.getNetworkCapabilities(network) ?: continue
                val wifi = capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                val ethernet = capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
                if (!wifi && !ethernet) continue
                val properties = connectivity.getLinkProperties(network) ?: continue
                val name = properties.interfaceName.orEmpty()
                if (wifi) interfaceNetworks[name] = network
                for (link in properties.linkAddresses) {
                    val address = link.address as? Inet4Address ?: continue
                    configured += NiuSubnetInterface(
                        name = name,
                        local = NiuIpv4.of(address),
                        prefixLength = link.prefixLength,
                    )
                }
            }
        }
        val blockedName = Regex("(?i)^(?:tun|tap|ppp|rmnet|ccmni|clat|v4-|dummy|lo)[0-9]*")
        val all = runCatching {
            NetworkInterface.getNetworkInterfaces().toList()
                .filter { it.isUp && !it.isLoopback }
                .filter { !blockedName.containsMatchIn(it.name) }
                .flatMap { nic ->
                    val network = interfaceNetworks[nic.name]
                    val capabilities = if (connectivity != null && network != null) {
                        connectivity.getNetworkCapabilities(network)
                    } else {
                        null
                    }
                    if (capabilities != null &&
                        (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ||
                            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR))
                    ) {
                        emptyList()
                    } else {
                        nic.interfaceAddresses.mapNotNull { link ->
                            val address = link.address as? Inet4Address ?: return@mapNotNull null
                            NiuSubnetInterface(
                                name = nic.name,
                                local = NiuIpv4.of(address),
                                prefixLength = link.networkPrefixLength.toInt()
                                    .takeIf { it in 1..32 } ?: 24,
                            )
                        }
                    }
                }
        }.getOrDefault(emptyList())
        val apLike = all.filter {
            it.name.matches(Regex("(?i)(?:ap|swlan|softap|wlan|wifi|rndis|usb|eth)[0-9]*"))
        }
        return NiuLiveNetworkSnapshot(
            hotspotInterfaces = (if (apLike.isNotEmpty()) apLike else all)
                .distinctBy { "${it.name}/${it.local}/${it.prefixLength}" },
            configuredInterfaces = configured
                .distinctBy { "${it.name}/${it.local}/${it.prefixLength}" },
            wifiDirectSupported = context.packageManager.hasSystemFeature(
                PackageManager.FEATURE_WIFI_DIRECT,
            ),
            wifiDirectRouteAvailable = false,
        )
    }

    var onWheelNotification: ((NiuLiveConnectionContext, NiuWheelDirection) -> Unit)? = null
    /** Auxiliary-link-only opt-in check for the two experimental NXT Hyper v20 frames. */
    var wheelCompatibilityEligible: ((Int?) -> Boolean)? = null

    fun release() {
        unregisterLiveController(this)
        main.post {
            onWheelNotification = null
            wheelCompatibilityEligible = null
            finishScanOnMain(null)
            closeGattOnMain()
            navigationSession = null
            main.removeCallbacksAndMessages(null)
        }
    }

    fun permissionDenied(kind: String) = main.post {
        diagnostics.record(when (kind) {
            "扫描" -> "蓝牙权限被拒绝：无法扫描"
            "连接" -> "蓝牙权限被拒绝：无法连接"
            "通知" -> "蓝牙权限被拒绝：无法订阅通知"
            else -> "蓝牙权限被拒绝：蓝牙不可用或无权限"
        })
        if (notifyOperationActive || notifyTracker.state.listening) {
            abortNotifyOnMain("蓝牙权限已拒绝，通知已关闭")
        }
        mutableState.value = mutableState.value.copy(
            scanning = false,
            status = "未授予蓝牙${kind}权限，无法继续。",
        )
    }

    fun showMessage(message: String) = main.post { setStatus(message) }

    /** Explicit user opt-in; only valid after discovery resolved the primary roles. */
    fun startNotifications() = main.post { enableNotificationsOnMain() }

    /** Explicit stop, timeout and error paths always fail closed locally. */
    fun stopNotifications() = main.post { disableNotificationsOnMain() }

    /**
     * Internal hand-off point for the live-granted authorized file/navigation session.
     * The same instance supplies TX writes, write completions and RX notifications.
     */
    override fun attachAuthorizedNavigationSession(
        session: NiuBleAuthorizedNavigationSession,
    ) {
        main.post {
            if (hotspotPending != null || fxHotspotPending != null) return@post
            val transport = NiuAuthorizedIntegration.boundImageTransport()
            val availability = NiuAuthorizedIntegration.imageAvailability()
            if (!niuKqiCanAttachAuthorizedSession(
                    session = session,
                    current = navigationSession,
                    connectionToken = connectionToken,
                    live = liveConnectionContext(),
                    observedMtu = observedMtu,
                    registryTransport = transport,
                    registryAvailability = availability,
                )
            ) return@post
            if (navigationSession !== session) {
                invalidateTxOnMain()
                navigationSession = session
            }
            maybeBindTxOnMain()
        }
    }

    internal fun detachAuthorizedNavigationSession() = main.post {
        navigationSession = null
        invalidateTxOnMain()
    }

    /** Identity-checked detach so a stale owner can never clear a replacement session. */
    override fun detachAuthorizedNavigationSession(
        session: NiuBleAuthorizedNavigationSession,
    ) {
        main.post {
            if (navigationSession !== session) return@post
            navigationSession = null
            invalidateTxOnMain()
        }
    }

    /**
     * Runs the NIU two-step verify handshake on the live GATT link.
     *
     * Requires an active connection, active notifications and a bound TX
     * characteristic. The navigation TX gate must be idle: the handshake and the
     * navigation sender never interleave a write on the same characteristic.
     * The callback runs on the main thread and is invoked exactly once.
     */
    internal fun authenticateWithKqi(
        credentials: NiuKqiCredentials,
        generation: Long,
        callback: (NiuKqiAuthResult) -> Unit,
    ) = main.post {
        val current = mutableState.value
        val accountVersion = NiuKqiCredentialVault.current()?.protocolVersion ?: credentials.protocolVersion
        val measuredVersion = current.gattRoles?.protocolVersion ?: current.detectedProtocolVersion
        val binding = niuKqiAuthBindingState(current.connectedAddress)
        fun failLocal(reason: String) {
            diagnostics.record(NiuKqiAuthDiagnostic(
                phase = NiuKqiAuthLogPhase.FINISHED,
                accountProtocolVersion = accountVersion,
                measuredProtocolVersion = measuredVersion,
                authProtocolVersion = credentials.protocolVersion,
                binding = binding,
                outcome = NiuKqiAuthLogOutcome.LOCAL_FAILURE,
            ).localizedText())
            callback(NiuKqiAuthResult.Failed(reason))
        }
        if (generation != connectionToken || generation <= 0L) {
            failLocal("连接代次已变化，请重试")
            return@post
        }
        if (kqiAuth != null) {
            failLocal("已有进行中的车辆认证")
            return@post
        }
        if (gatt == null || current.connectedAddress == null) {
            failLocal("未连接车辆蓝牙")
            return@post
        }
        if (!notifyTracker.state.listening) {
            failLocal("车辆通知未开启")
            return@post
        }
        if (txCharacteristic == null) {
            failLocal("写特征未绑定")
            return@post
        }
        if (hotspotPending != null || fxHotspotPending != null || txWriteInFlight || txGate.isBound) {
            failLocal("导航写入占用中，请稍后重试")
            return@post
        }
        val session = NiuKqiAuthSession(credentials)
        val listeningAt = notifyListeningAtMs?.takeIf { notifyListeningToken == connectionToken }
        kqiAuthRunSequence++
        val run = KqiAuthRun(
            token = kqiAuthRunSequence,
            connectionToken = connectionToken,
            accountProtocolVersion = accountVersion,
            measuredProtocolVersion = measuredVersion,
            authProtocolVersion = credentials.protocolVersion,
            binding = binding,
            pacingApplies = NiuKqiAuthTimingPolicy.pacingApplies(measuredVersion, accountVersion),
            notifyListeningAtMs = listeningAt,
            credentialIdentity = NiuKqiCredentialVault.current()?.normalizedMac,
        )
        kqiAuthRun = run
        kqiAuth = session
        kqiAuthCallback = callback
        diagnostics.record(niuKqiAuthDiagnostic(run).localizedText())
        when (val step = session.start()) {
            is NiuKqiAuthStep.Write -> scheduleKqiAuthWriteOnMain(step.frameHex, isSecond = false)
            is NiuKqiAuthStep.Done -> finishKqiAuth(step.result, NiuKqiAuthLogOutcome.ABNORMAL)
        }
    }

    private fun niuKqiAuthBindingState(address: String?): NiuKqiAuthLogBinding {
        val vault = NiuKqiCredentialVault.current() ?: return NiuKqiAuthLogBinding.UNKNOWN
        if (address == null) return NiuKqiAuthLogBinding.UNKNOWN
        if (!vault.matchesPeer(address)) return NiuKqiAuthLogBinding.MISMATCHED
        val preset = NiuBlePresets.selected(context)
        if (preset != null && preset.digest != niuBleDeviceDigest(address)) {
            return NiuKqiAuthLogBinding.MISMATCHED
        }
        return NiuKqiAuthLogBinding.MATCHED
    }

    private fun niuKqiAuthDiagnostic(
        run: KqiAuthRun,
        phase: NiuKqiAuthLogPhase = run.phase,
        outcome: NiuKqiAuthLogOutcome? = null,
    ): NiuKqiAuthDiagnostic = NiuKqiAuthDiagnostic(
        phase = phase,
        accountProtocolVersion = run.accountProtocolVersion,
        measuredProtocolVersion = run.measuredProtocolVersion,
        authProtocolVersion = run.authProtocolVersion,
        binding = run.binding,
        subscriptionToFirstFrameMs = run.subscriptionToFirstFrameMs,
        writeToReplyMs = run.writeToReplyMs,
        replyToSecondFrameMs = run.replyToSecondFrameMs,
        replyKind = run.lastReplyKind,
        outcome = outcome,
    )

    private fun cancelKqiAuthPacingOnMain() {
        kqiAuthWriteSerial++
        kqiAuthPacingRunnable?.let { main.removeCallbacks(it) }
        kqiAuthPacingRunnable = null
        kqiAuthRun?.awaitingPacing = false
    }

    private fun kqiAuthWriteStillValidOnMain(run: KqiAuthRun): Boolean {
        if (kqiAuth == null || kqiAuthRun !== run) return false
        if (gatt == null || txCharacteristic == null || !notifyTracker.state.listening ||
            connectionToken != run.connectionToken || !generation.isCurrent(connectionToken)
        ) {
            finishKqiAuth(NiuKqiAuthResult.Failed("连接已断开"), NiuKqiAuthLogOutcome.DISCONNECTED)
            return false
        }
        val expected = run.credentialIdentity
        if (expected != null && NiuKqiCredentialVault.current()?.normalizedMac != expected) {
            finishKqiAuth(
                NiuKqiAuthResult.Failed("车辆凭据已变化，认证已取消"),
                NiuKqiAuthLogOutcome.LOCAL_FAILURE,
            )
            return false
        }
        return true
    }

    private fun scheduleKqiAuthWriteOnMain(frameHex: String, isSecond: Boolean) {
        val run = kqiAuthRun ?: return
        if (kqiAuth == null) return
        if (!kqiAuthWriteStillValidOnMain(run)) return
        cancelKqiAuthPacingOnMain()
        main.removeCallbacks(kqiTimeout)
        val now = SystemClock.elapsedRealtime()
        val delay = if (!run.pacingApplies) {
            0L
        } else if (isSecond) {
            NiuKqiAuthTimingPolicy.remainingSecondFrameDelayMs(now, run.lastReplyAtMs)
        } else {
            NiuKqiAuthTimingPolicy.remainingFirstFrameDelayMs(now, run.notifyListeningAtMs)
        }
        if (delay <= 0L) {
            run.awaitingPacing = false
            writeKqiFrameOnMain(frameHex, isSecond)
            return
        }
        run.awaitingPacing = true
        val serial = kqiAuthWriteSerial
        val token = run.token
        val runnable = Runnable {
            if (serial != kqiAuthWriteSerial) return@Runnable
            if (kqiAuth == null || kqiAuthRun !== run || run.token != token) return@Runnable
            kqiAuthPacingRunnable = null
            run.awaitingPacing = false
            if (!kqiAuthWriteStillValidOnMain(run)) return@Runnable
            writeKqiFrameOnMain(frameHex, isSecond)
        }
        kqiAuthPacingRunnable = runnable
        main.postDelayed(runnable, delay)
    }

    /**
     * Single-flight write supplied by the injected adapter. The frame is never manufactured
     * here; it must already be encoded and fit the observed MTU plus the 512-byte cap.
     *
     * Legacy 10/20 JPEG interior chunks may request [NiuBleWriteMode.NO_RESPONSE] when the
     * TX characteristic advertises `PROPERTY_WRITE_NO_RESPONSE` and the frame is a
     * structurally validated normal JPEG chunk (04); control frames, group tails and
     * retransmits stay acknowledged. Both write types remain single-flight until Android's
     * `onCharacteristicWrite` or the bounded timeout. Neither completion is an image ACK.
     */
    override fun requestAuthorizedNavigationWrite(
        session: NiuBleAuthorizedNavigationSession,
    ) {
        main.post {
            val link = gatt ?: return@post
            if (navigationSession !== session) return@post
            if (fxHotspotPending != null || hotspotPending != null) return@post
            if (!session.isBoundTo(connectionToken)) return@post
            if (!notifyTracker.state.listening) return@post
            if (txWriteInFlight) return@post
            if (!txGate.isBound) return@post
            val roles = mutableState.value.gattRoles ?: return@post
            // Control and group-tail frames still need an acknowledged write path.
            if (!roles.txAcknowledgedWrite) return@post
            val characteristic = txCharacteristic ?: return@post
            val writeLimit = niuBleAcknowledgedWriteLimit(observedMtu)
            if (writeLimit <= 0) return@post
            // Never ask the adapter for a frame while it is not ready or a write is in flight.
            val ready = try {
                session.isReady()
            } catch (_: RuntimeException) {
                false
            }
            val exitWrite = (session as? NiuBleMixedWriteSession)?.hasQueuedNavigationExit() == true
            if (!ready && !exitWrite) return@post
            val write = try {
                session.nextWrite()
            } catch (_: RuntimeException) {
                null
            } ?: return@post
            if (write.frame.size > writeLimit) {
                runCatching { session.onWriteCompleted(write.mode, false) }
                return@post
            }
            val mode = if (write.mode == NiuBleWriteMode.NO_RESPONSE &&
                session is NiuBleMixedWriteSession &&
                session.playCompatAllowsNoResponse(write.mode) &&
                roles.txWriteNoResponse
            ) {
                NiuBleWriteMode.NO_RESPONSE
            } else {
                niuBleAuthorizedWriteMode(
                    requested = write.mode,
                    protocolVersion = roles.protocolVersion,
                    supportsNoResponse = roles.txWriteNoResponse,
                    frame = write.frame,
                )
            }
            if (write.mode == NiuBleWriteMode.NO_RESPONSE &&
                mode == NiuBleWriteMode.ACKNOWLEDGED &&
                roles.protocolVersion == 21
            ) {
                diagnostics.record("协议 21 · 分片回退 · TX 特征不支持无响应写入，组内普通片改用有响应")
            }
            val noResponse = mode == NiuBleWriteMode.NO_RESPONSE
            if (txGate.tryBegin(connectionToken, true, write.frame.size) != NiuBleTxDecision.ALLOWED) {
                runCatching { session.onWriteCompleted(mode, false) }
                return@post
            }
            val started = try {
                if (Build.VERSION.SDK_INT >= 33) {
                    link.writeCharacteristic(
                        characteristic,
                        write.frame,
                        if (noResponse) {
                            BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                        } else {
                            BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                        },
                    ) == BluetoothStatusCodes.SUCCESS
                } else {
                    @Suppress("DEPRECATION")
                    characteristic.value = write.frame
                    @Suppress("DEPRECATION")
                    characteristic.writeType = if (noResponse) {
                        BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                    } else {
                        BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                    }
                    @Suppress("DEPRECATION")
                    link.writeCharacteristic(characteristic)
                }
            } catch (_: SecurityException) {
                false
            } catch (_: RuntimeException) {
                false
            }
            if (!started) {
                txGate.complete()
                txGate.unbind()
                runCatching { session.onWriteCompleted(mode, false) }
                diagnostics.writeFailed("导航写入启动失败")
                setStatus("授权导航写入启动失败，已停止发送")
                return@post
            }
            NiuPacketTrace.bleTx(write.frame)
            // Android still serializes local writes and delivers onCharacteristicWrite for
            // WRITE_TYPE_NO_RESPONSE; only the peer ATT response is suppressed. Keep the gate
            // held for both modes so the next write is not queued into GATT_BUSY.
            diagnostics.submitted("导航", write.frame.size, noResponse)
            txWriteInFlight = true
            txWriteMode = mode
            txWriteSession = session
            main.removeCallbacks(txTimeout)
            main.postDelayed(txTimeout, NiuBleTxTimeoutMs)
        }
    }

    private fun startScanOnMain(preferred: String?) {
        finishScanOnMain(null)
        val settings = NiuBleSettingsStore.load(context)
        scanDeviceLimit = settings.maxDevices
        if (!hasPermissions(context, scanPermissions())) {
            setStatus("请允许蓝牙扫描权限后重试", NiuBleConnectionPhase.ERROR)
            return
        }
        val adapter = try { bluetoothAdapter() } catch (_: SecurityException) { null }
        if (adapter == null) {
            setStatus("此设备不支持蓝牙", NiuBleConnectionPhase.ERROR)
            return
        }
        if (!try { adapter.isEnabled } catch (_: SecurityException) { false }) {
            setStatus("请先在系统设置中开启蓝牙", NiuBleConnectionPhase.ERROR)
            return
        }
        try {
            val bleScanner = adapter.bluetoothLeScanner
            if (bleScanner == null) {
                setStatus("蓝牙扫描不可用，请确认蓝牙已开启", NiuBleConnectionPhase.ERROR)
                return
            }
            val candidate = object : ScanCallback() {
                override fun onScanResult(callbackType: Int, result: ScanResult) =
                    acceptScan(this, result, preferred)

                override fun onBatchScanResults(results: MutableList<ScanResult>) {
                    for (result in results) acceptScan(this, result, preferred)
                }

                override fun onScanFailed(errorCode: Int) {
                    main.post {
                        if (this !== scanCallback) return@post
                        finishScanOnMain("蓝牙扫描失败（$errorCode），请重试")
                    }
                }
            }
            diagnostics.record("开始扫描 · 预设匹配=" + (preferred != null))
            scanner = bleScanner
            scanCallback = candidate
            mutableState.value = mutableState.value.copy(
                devices = emptyList(), scanning = true,
                status = "正在扫描附近蓝牙设备…",
            )
            bleScanner.startScan(
                null,
                ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(),
                candidate,
            )
            main.postDelayed(scanTimeout, settings.scanSeconds * 1000L)
        } catch (_: SecurityException) {
            finishScanOnMain("未授予蓝牙扫描权限，无法扫描")
        } catch (_: IllegalStateException) {
            finishScanOnMain("蓝牙当前不可用，请关闭后重新开启")
        } catch (_: RuntimeException) {
            finishScanOnMain("蓝牙扫描失败，请重试")
        }
    }

    private fun acceptScan(callback: ScanCallback, result: ScanResult, preferred: String?) {
        main.post {
            if (callback !== scanCallback) return@post
            val address = runCatching { result.device.address }.getOrNull()
            if (address.isNullOrBlank()) return@post
            val advertised = result.scanRecord?.deviceName?.takeIf { it.isNotBlank() }
            val cached = if (advertised == null || preferLink) runCatching { result.device.name }.getOrNull() else null
            val name = if (preferLink && !niuIsLinkName(advertised) && niuIsLinkName(cached)) cached else advertised ?: cached
            val current = mutableState.value
            val devices = niuBleMergeDevice(
                current.devices,
                NiuBleDevice(address = address, name = name, rssi = result.rssi),
                max = scanDeviceLimit, preferredDigest = preferred, preferLink = preferLink,
            )
            if (devices !== current.devices) mutableState.value = current.copy(devices = devices)
        }
    }

    private fun connectOnMain(address: String) {
        finishScanOnMain("已停止扫描，正在连接…")
        val settings = NiuBleSettingsStore.load(context)
        if (!hasPermissions(context, connectPermissions())) {
            setStatus("请允许蓝牙连接权限后重试", NiuBleConnectionPhase.ERROR)
            return
        }
        val adapter = try { bluetoothAdapter() } catch (_: SecurityException) { null }
        if (adapter == null) {
            setStatus("此设备不支持蓝牙", NiuBleConnectionPhase.ERROR)
            return
        }
        if (!try { adapter.isEnabled } catch (_: SecurityException) { false }) {
            setStatus("请先在系统设置中开启蓝牙", NiuBleConnectionPhase.ERROR)
            return
        }
        closeGattOnMain()
        val device = try { adapter.getRemoteDevice(address) } catch (_: RuntimeException) {
            setStatus("无法连接该蓝牙设备，请重新扫描", NiuBleConnectionPhase.ERROR)
            return
        }
        val token = generation.next()
        connectionToken = token
        val displayName = mutableState.value.devices
            .firstOrNull { it.address.equals(address, ignoreCase = true) }?.displayName
            ?: "蓝牙设备"
        mutableState.value = mutableState.value.copy(
            connectingAddress = address,
            connectedAddress = null,
            connectedName = null,
            services = emptyList(),
            protocolMatches = emptyList(),
            detectedProtocolVersion = null,
            gattRoles = null,
            gattRoleFailure = null,
            observedMtu = null,
            notify = NiuBleNotifyState(),
            phase = NiuBleConnectionPhase.CONNECTING,
            status = "正在连接 $displayName…",
            liveAuthorization = null,
        )
        updateCaptureStatusOnMain()
        val callback = object : BluetoothGattCallback() {
            override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
                main.post {
                    if (!generation.isCurrent(token) || gatt !== this@NiuBleController.gatt) return@post
                    if (status != BluetoothGatt.GATT_SUCCESS ||
                        newState == BluetoothProfile.STATE_DISCONNECTED
                    ) {
                        diagnostics.record("GATT 连接结束 · 状态码 $status")
                        val wasConnected = mutableState.value.connectedAddress != null
                        closeGattOnMain()
                        setStatus(
                            if (wasConnected) "蓝牙连接已断开（$status）" else "蓝牙连接失败（$status）",
                            if (wasConnected) NiuBleConnectionPhase.DISCONNECTED
                            else NiuBleConnectionPhase.ERROR,
                        )
                        return@post
                    }
                    if (newState == BluetoothProfile.STATE_CONNECTED) {
                        diagnostics.record("GATT 已连接")
                        main.removeCallbacks(connectTimeout)
                        mutableState.value = mutableState.value.copy(
                            connectingAddress = null,
                            connectedAddress = address,
                            connectedName = displayName,
                            services = emptyList(),
                            protocolMatches = emptyList(),
                            detectedProtocolVersion = null,
                            gattRoles = null,
                            gattRoleFailure = null,
                            observedMtu = null,
                            notify = NiuBleNotifyState(),
                            phase = NiuBleConnectionPhase.CONNECTED,
                            status = "仅 GATT 已连接，正在发现服务…",
                            liveAuthorization = null,
                        )
                        updateCaptureStatusOnMain()
                        val started = try { gatt.discoverServices() } catch (_: SecurityException) { false }
                        if (!started) {
                            closeGattOnMain()
                            setStatus("无法发现 GATT 服务，请重试", NiuBleConnectionPhase.ERROR)
                        } else {
                            main.postDelayed(discoveryTimeout, settings.discoveryTimeoutSeconds * 1000L)
                        }
                    }
                }
            }

            override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
                main.post {
                    if (!generation.isCurrent(token) || gatt !== this@NiuBleController.gatt) return@post
                    main.removeCallbacks(discoveryTimeout)
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        closeGattOnMain()
                        setStatus("GATT 服务发现失败（$status）", NiuBleConnectionPhase.ERROR)
                        return@post
                    }
                    if (notifyOperationActive || notifyTracker.state.phase != NiuBleNotifyPhase.OFF) {
                        abortNotifyOnMain("服务列表已更新，通知已关闭")
                    }
                    val allServices = try {
                        gatt.services.orEmpty()
                    } catch (_: SecurityException) {
                        emptyList()
                    }
                    val mapped = try {
                        allServices.map { service ->
                            NiuBleService(
                                uuid = service.uuid.toString(),
                                characteristics = service.characteristics.orEmpty().map { characteristic ->
                                    NiuBleCharacteristic(
                                        uuid = characteristic.uuid.toString(),
                                        properties = characteristic.properties,
                                    )
                                },
                            )
                        }
                    } catch (_: SecurityException) {
                        emptyList()
                    }
                    if (mapped.isEmpty()) {
                        closeGattOnMain()
                        setStatus("未发现 GATT 服务，请重试", NiuBleConnectionPhase.ERROR)
                        return@post
                    }
                    NiuBlePhotoPolicy.gatt(mapped).forEach { diagnostics.record(it) }
                    val matches = niuBleDetectServices(mapped)
                    val matchedOrder = matches.map { it.serviceUuid.lowercase() }
                    fun matchPriority(uuid: String): Int =
                        matchedOrder.indexOf(uuid.lowercase()).let {
                            if (it < 0) Int.MAX_VALUE else it
                        }
                    val ordered = mapped.sortedBy { matchPriority(it.uuid) }
                    val truncated = ordered.size > NiuBleMaxServices ||
                        ordered.any { it.characteristics.size > NiuBleMaxCharacteristics }
                    val services = ordered.take(NiuBleMaxServices).map { service ->
                        val required = matches.firstOrNull {
                            it.serviceUuid.equals(service.uuid, ignoreCase = true)
                        }?.requiredCharacteristicUuids.orEmpty().map { it.lowercase() }
                        val characteristics = (if (required.isEmpty()) {
                            service.characteristics
                        } else {
                            val (paired, rest) = service.characteristics.partition {
                                required.contains(it.uuid.lowercase())
                            }
                            paired + rest
                        }).take(NiuBleMaxCharacteristics)
                        service.copy(characteristics = characteristics)
                    }
                    val roleResult = if (phoneHotspotSetup) {
                        val credential = NiuKqiCredentialVault.current()?.protocolVersion
                        diagnostics.record(niuHotspotGattSummary(mapped, credential))
                        niuHotspotGattRoles(mapped, credential)
                    } else niuBleResolveGattRoles(mapped)
                    val detectedVersion = roleResult.roles?.protocolVersion ?: niuBleDetectedProtocolVersion(matches)
                    val phase = if (detectedVersion != null) {
                        NiuBleConnectionPhase.SERVICE_DETECTED
                    } else {
                        NiuBleConnectionPhase.CONNECTED
                    }
                    bindRolesOnMain(roleResult)
                    val roles = roleResult.roles
                    diagnostics.record("服务 ${allServices.size} 个 · 协议 ${detectedVersion ?: "未知"} · " +
                        if (roles == null) "特征不完整" else
                            "通知可用 · 有响应写入 ${roles.txAcknowledgedWrite} · 无响应写入 ${roles.txWriteNoResponse}")
                    mutableState.value = mutableState.value.copy(
                        services = services,
                        protocolMatches = matches,
                        detectedProtocolVersion = detectedVersion,
                        gattRoles = roleResult.roles,
                        gattRoleFailure = roleResult.failure,
                        notify = notifyTracker.state,
                        phase = phase,
                        status = if (phoneHotspotSetup && roles == null)
                            "当前配网方式需要蓝牙 v20 或 v21 通道，${roleResult.failure?.text ?: "未就绪"}。请检查仪表兼容性。"
                        else niuBleConnectionPhaseText(phase, detectedVersion) +
                            " 已发现 ${allServices.size} 个 GATT 服务" +
                            (if (truncated) "（列表已截断）" else ""),
                        liveAuthorization = null,
                    )
                    recordObservedGattProtocolOnMain()
                    updateCaptureStatusOnMain()
                }
            }

            override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
                main.post {
                    if (!generation.isCurrent(token) || gatt !== this@NiuBleController.gatt) return@post
                    if (status == BluetoothGatt.GATT_SUCCESS && mtu in 23..517) {
                        observedMtu = mtu
                        diagnostics.record("协商 MTU $mtu · 写入上限 ${niuBleAcknowledgedWriteLimit(mtu)} 字节")
                    } else diagnostics.record("MTU 协商失败 · 状态码 $status")
                    val waiting = mtuWaiter
                    if (waiting != 0L) {
                        mtuWaiter = 0L
                        main.removeCallbacks(mtuTimeout)
                        if (notifyOperationActive && waiting == notifyOp &&
                            notifyOpEnable && !cccdWriteInFlight
                        ) {
                            writeCccdOnMain(waiting, enable = true)
                        }
                    }
                    publishNotifyOnMain()
                    if (notifyTracker.state.listening) maybeBindTxOnMain()
                }
            }

            override fun onDescriptorWrite(
                gatt: BluetoothGatt,
                descriptor: BluetoothGattDescriptor,
                status: Int,
            ) {
                main.post {
                    if (!generation.isCurrent(token) || gatt !== this@NiuBleController.gatt) return@post
                    if (!descriptor.uuid.toString().equals(NiuBleCccdUuid, ignoreCase = true)) return@post
                    if (!notifyOperationActive) return@post
                    // A late MTU answer must be serialized before, never during, the CCCD write.
                    if (mtuWaiter != 0L) return@post
                    if (!cccdWriteInFlight) return@post
                    val pending = pendingCccd ?: return@post
                    if (descriptor !== pending) return@post
                    if (descriptor !== cccdDescriptor) return@post
                    val notify = notifyCharacteristic ?: return@post
                    if (descriptor.characteristic !== notify) return@post
                    val roles = mutableState.value.gattRoles ?: return@post
                    if (!notify.uuid.toString().equals(roles.notifyUuid, ignoreCase = true)) {
                        return@post
                    }
                    val wasEnable = notifyOpEnable
                    completeNotifyOperation()
                    if (wasEnable) {
                        if (status == BluetoothGatt.GATT_SUCCESS &&
                            notifyTracker.subscribed(connectionToken)
                        ) {
                            notifyListeningAtMs = SystemClock.elapsedRealtime()
                            notifyListeningToken = connectionToken
                            publishNotifyOnMain()
                            setStatus("通知已开启：仅接收，不代表车辆授权或业务会话")
                            maybeBindTxOnMain()
                        } else {
                            notifyListeningAtMs = null
                            notifyListeningToken = 0L
                            failNotifyOnMain(
                                NiuBleNotifyPhase.ERROR,
                                "开启通知失败（$status），已关闭",
                            )
                        }
                    } else {
                        invalidateTxOnMain()
                        notifyListeningAtMs = null
                        notifyListeningToken = 0L
                        if (status == BluetoothGatt.GATT_SUCCESS &&
                            notifyTracker.stopped(connectionToken)
                        ) {
                            publishNotifyOnMain()
                            setStatus("通知已停止")
                        } else {
                            disableLocalNotifyOnMain()
                            notifyTracker.fail(NiuBleNotifyPhase.ERROR)
                            publishNotifyOnMain()
                            setStatus("停止通知失败（$status），已本地关闭")
                        }
                    }
                }
            }

            override fun onServiceChanged(gatt: BluetoothGatt) {
                if (gatt !== this@NiuBleController.gatt) return
                main.post {
                    if (gatt !== this@NiuBleController.gatt) return@post
                    closeGattOnMain()
                    setStatus(
                        "设备服务已变化，连接已重置，请重新扫描或连接",
                        NiuBleConnectionPhase.DISCONNECTED,
                    )
                }
            }

            @Suppress("DEPRECATION")
            override fun onCharacteristicChanged(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
            ) {
                if (Build.VERSION.SDK_INT >= 33) return
                val value = characteristic.value?.copyOf() ?: return
                handleCharacteristicChangedOnMain(gatt, characteristic, value)
            }

            override fun onCharacteristicChanged(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray,
            ) {
                handleCharacteristicChangedOnMain(gatt, characteristic, value)
            }

            override fun onCharacteristicWrite(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                status: Int,
            ) {
                main.post {
                    if (!generation.isCurrent(token) || gatt !== this@NiuBleController.gatt) return@post
                    if (characteristic !== txCharacteristic) return@post
                    if (fxLateChallengeWriteInFlight) {
                        fxLateChallengeWriteInFlight = false
                        fxLateChallengeFrame?.fill(0)
                        fxLateChallengeFrame = null
                        if (status != BluetoothGatt.GATT_SUCCESS) {
                            diagnostics.writeFailed("网络二次校验响应 · 状态码 $status")
                        }
                        trySendFxLateChallengeOnMain()
                        return@post
                    }
                    fxHotspotPending?.let { task ->
                        if (task.writeInFlight) {
                            task.writeInFlight = false
                            task.inFlightFrame?.fill(0)
                            task.inFlightFrame = null
                            val actions = if (status != BluetoothGatt.GATT_SUCCESS || !task.valid()) {
                                task.session?.onWriteCompleted(false)
                            } else {
                                task.session?.onWriteCompleted(true)
                            }
                            executeFxHotspotActionsOnMain(
                                task,
                                actions ?: listOf(NiuFxHotspotAction.Finish(NiuFxHotspotOutcome.Rejected)),
                            )
                        }
                        return@post
                    }
                    if (hotspotWriteInFlight) {
                        hotspotWriteInFlight = false
                        val task = hotspotPending
                        if (task != null) {
                            if (status != BluetoothGatt.GATT_SUCCESS || !task.valid()) finishHotspot(null)
                            else {
                                task.written = true
                                task.reply?.let { finishHotspot(it) }
                            }
                        }
                        if (hotspotPending == null && !hotspotWriteInFlight) {
                            trySendFxLateChallengeOnMain()
                        }
                        return@post
                    }
                    if (kqiWriteInFlight) {
                        val kind = if (instructionPending != null) "指令" else "认证"
                        if (status == BluetoothGatt.GATT_SUCCESS) diagnostics.record("TX $kind · 系统写入完成")
                        else diagnostics.writeFailed("$kind · 状态码 $status")
                        kqiWriteInFlight = false
                        if (instructionPending == null && status == BluetoothGatt.GATT_SUCCESS) {
                            // A notification can beat Android's write callback, including the final reply.
                            // If no notification arrived, keep the response timeout armed.
                            authWriteOrder.take()?.let(::advanceAuth)
                        }
                        if (status != BluetoothGatt.GATT_SUCCESS) {
                            if (instructionPending != null) {
                                finishInstruction(NiuInstructionResult.Failed("指令写入失败（$status）"))
                            } else {
                                finishKqiAuth(
                                    NiuKqiAuthResult.Failed("认证写入失败（$status）"),
                                    NiuKqiAuthLogOutcome.ABNORMAL,
                                )
                            }
                        }
                        return@post
                    }
                    if (!txWriteInFlight) return@post
                    main.removeCallbacks(txTimeout)
                    txWriteInFlight = false
                    val mode = txWriteMode
                    val session = txWriteSession
                    txWriteSession = null
                    txGate.complete()
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        txGate.unbind()
                        runCatching { session?.onWriteCompleted(mode, false) }
                        diagnostics.writeFailed("导航 · 状态码 $status")
                        setStatus("授权导航写入失败（$status），已停止发送")
                    } else {
                        if (mode == NiuBleWriteMode.ACKNOWLEDGED) diagnostics.record("TX 导航 · 系统写入完成")
                        runCatching { session?.onWriteCompleted(mode, true) }
                        armNavigationExitTimeout(session)
                        session?.let(::scheduleNextAuthorizedNavigationWrite)
                    }
                }
            }
        }
        val link = try {
            device.connectGatt(context, false, callback, BluetoothDevice.TRANSPORT_LE)
        } catch (_: SecurityException) {
            closeGattOnMain()
            setStatus("未授予蓝牙连接权限，无法连接", NiuBleConnectionPhase.ERROR)
            return
        } catch (_: RuntimeException) {
            closeGattOnMain()
            setStatus("蓝牙连接失败，请重新扫描", NiuBleConnectionPhase.ERROR)
            return
        }
        if (link == null) {
            closeGattOnMain()
            setStatus("蓝牙连接失败，请重新扫描", NiuBleConnectionPhase.ERROR)
            return
        }
        gatt = link
        main.postDelayed(connectTimeout, settings.connectTimeoutSeconds * 1000L)
    }

    private fun handleCharacteristicChangedOnMain(
        gatt: BluetoothGatt,
        characteristic: BluetoothGattCharacteristic,
        value: ByteArray,
    ) {
        main.post {
            if (gatt !== this@NiuBleController.gatt) return@post
            if (!generation.isCurrent(connectionToken)) return@post
            val notify = notifyCharacteristic ?: return@post
            if (characteristic !== notify) return@post
            val roles = mutableState.value.gattRoles ?: return@post
            if (!characteristic.uuid.toString().equals(roles.notifyUuid, ignoreCase = true)) {
                return@post
            }
            if (!notifyTracker.notification(connectionToken, value.size)) return@post
            publishNotifyOnMain()
            diagnostics.received(value.size)
            NiuPacketTrace.bleRx(value)
            if (value.size == 50) {
                val notice = NiuHotspot20.statusNotificationNotice(value)
                val field = notice?.field
                val attempt = fxHotspotAttempt
                val owner = liveConnectionContext()
                if (field != null && attempt != null && attempt.valid() && owner != null &&
                    attempt.owner.sameAs(owner) && attempt.owner.generation == owner.generation) {
                    storeFxStatusNotice(owner, attempt, field)
                    val detail = when (val decoded = niuDecodeProjectionStatus(field, allowMissingPhoneTcp = true)) {
                        is NiuProjectionStatusDecode.Decoded -> with(decoded.snapshot) {
                            "热点=${hotspotState.title}，TCP=${tcpRawStatus ?: "未上报"}，IPv4=" +
                                if (serverAddress.value == 0) "未分配" else "已返回"
                        }
                        is NiuProjectionStatusDecode.Invalid -> "字段无效：${decoded.reason}"
                    }
                    diagnostics.record("仪表状态通知（${notice.table}） · $detail")
                } else if (attempt != null && attempt.valid()) {
                    val reason = when {
                        field == null -> "帧校验或字段不匹配"
                        owner == null -> "当前连接上下文不可用"
                        !attempt.owner.sameAs(owner) -> "连接归属不匹配"
                        attempt.owner.generation != owner.generation -> "连接代次不匹配"
                        else -> "未匹配"
                    }
                    diagnostics.record("仪表通知 · 50 字节未匹配状态字段（$reason）")
                }
            }
            val wheelFrame = niuWheelFrame(value)
            val wheelOwner = liveConnectionContext()
            val wheelProtocol = wheelOwner?.protocolVersion
                ?: mutableState.value.detectedProtocolVersion?.takeIf { it in setOf(10, 20, 21) }
            val wheelGrant = mutableState.value.liveAuthorization
            val wheelAuthorized = wheelOwner != null &&
                wheelOwner.protocolVersion in setOf(20, 21) &&
                wheelGrant != null && wheelGrant.generation == wheelOwner.generation &&
                (wheelGrant.projection || wheelGrant.wheel)
            val compatibilityEligible = wheelOwner != null && value.size == 20 &&
                wheelProtocol == 20 && wheelAuthorized &&
                wheelCompatibilityEligible?.invoke(wheelProtocol) == true
            // Capture before any authorization/business gate; explicit export retains the full manual session.
            if (NiuWheelCapture.isCapturing) {
                NiuWheelCapture.record(
                    value = value,
                    protocolVersion = wheelProtocol,
                    canBus = captureCanBusForCurrentConnection(),
                    notificationState = notifyTracker.state.phase.text,
                    compatibilityEligible = compatibilityEligible,
                )
            }
            if (wheelFrame != null) {
                if (wheelAuthorized) {
                    onWheelNotification?.invoke(wheelOwner!!, wheelFrame.direction)
                }
                return@post
            }
            if (compatibilityEligible) {
                // Match the full 20-byte frame only; unmatched bytes fall through untouched.
                val compatibilityFrame = niuWheelCompatibilityFrame(value)
                if (compatibilityFrame != null) {
                    onWheelNotification?.invoke(wheelOwner!!, compatibilityFrame.direction)
                    return@post
                }
            }
            fxHotspotPending?.let { task ->
                if (task.valid()) {
                    val session = task.session
                    val actions = if (session == null) {
                        listOf(NiuFxHotspotAction.Finish(NiuFxHotspotOutcome.Rejected))
                    } else {
                        runCatching { session.onNotification(value.copyOf()) }
                            .getOrElse { listOf(NiuFxHotspotAction.Finish(NiuFxHotspotOutcome.Rejected)) }
                    }
                    executeFxHotspotActionsOnMain(task, actions)
                    return@post
                }
                resolveFxTimeoutOnMain(task)
                // Process this notification below, including a refusal right at the deadline.
            }
            fxHotspotAttempt?.let { attempt ->
                val setup = attempt.setup
                if (setup.result == NiuHotspotResult.Pending && (setup.hasPartialReply ||
                        (value.size >= 5 && value[0] == 0x5a.toByte() && value[1] == 0xa5.toByte() &&
                            (value[4].toInt() and 0xbf) == 0x93))) {
                    setup.receive(value)
                    attempt.lateReplyBlocksStart = setup.result != NiuHotspotResult.Success
                    return@post
                }
                if (NiuFxHotspotProtocol.isChallengeFrame(value)) {
                    if (!attempt.valid()) {
                        clearFxHotspotAttemptOnMain(attempt)
                        return@post
                    }
                    val response = attempt.guard.answer(value, attempt.sessionKey())
                    if (response != null) {
                        if (fxLateChallengeWriteInFlight ||
                            fxLateChallengeQueue.size >= NIU_FX_HOTSPOT_MAX_CHALLENGES
                        ) {
                            response.fill(0)
                        } else {
                            fxLateChallengeQueue.addLast(response)
                            trySendFxLateChallengeOnMain()
                        }
                    }
                    return@post
                }
            }
            hotspotPending?.let { task ->
                if (task.valid() && task.reply == null) {
                    if (value.size >= 5 && (value[0].toInt() and 255) == 0x5a &&
                        (value[1].toInt() and 255) == 0xa5) {
                        val code = value[4].toInt() and 255
                        // Only a single status/data byte of a complete 8-byte v21 reply is shown.
                        val single = if (value.size == 8 && (value[3].toInt() and 255) == 4 &&
                            (value[7].toInt() and 255) == 0x96
                        ) {
                            String.format(
                                java.util.Locale.US, " data=0x%02X",
                                ((value[5].toInt() and 255) - 0x33) and 0xFF,
                            )
                        } else ""
                        task.replyShape = String.format(
                            java.util.Locale.US, "0x%02X %dB%s", code, value.size, single,
                        )
                    } else {
                        task.replyShape = "${value.size}B"
                    }
                    task.reply = runCatching { task.op.receive(value) }.getOrElse { byteArrayOf() }
                    if (task.written) task.reply?.let { finishHotspot(it) }
                }
                return@post
            }
            if (instructionPending != null) {
                if (NiuInstructionFrame.isAck(value)) {
                    finishInstruction(NiuInstructionResult.Acknowledged)
                    return@post
                }
                if (NiuInstructionFrame.isError(value)) {
                    finishInstruction(NiuInstructionResult.Rejected)
                    return@post
                }
            }
            val auth = kqiAuth
            if (auth != null) {
                if (authWriteOrder.waiting) return@post
                val run = kqiAuthRun
                val waitingForWrite = run == null || run.awaitingPacing ||
                    run.firstFrameSentAtMs == null || run.lastWriteAtMs == null
                if (!waitingForWrite) {
                    val step = auth.accept(value.copyOf())
                    if (step != null) {
                        val now = SystemClock.elapsedRealtime()
                        // Keep the write timeout while an early reply waits for the system write callback.
                        if (run != null) {
                            run.lastReplyAtMs = now
                            run.lastReplyKind = niuKqiAuthReplyKind(value)
                            run.writeToReplyMs = run.lastWriteAtMs?.let { (now - it).coerceAtLeast(0L) }
                            run.phase = NiuKqiAuthLogPhase.REPLY
                            diagnostics.record(niuKqiAuthDiagnostic(run).localizedText())
                        }
                        if (authWriteOrder.deferUntilWritten(step, kqiWriteInFlight)) {
                            diagnostics.record("认证应答先到，等待系统写入完成")
                        } else advanceAuth(step)
                        return@post
                    }
                }
            }
            if (!notifyTracker.state.listening) return@post
            if (auth == null && value.isNotEmpty() && value.size <= 4096 &&
                (value[0] == 0x4e.toByte() || value[0] == '4'.code.toByte() ||
                    value[0] == '{'.code.toByte() || value[0].toInt() in 9..13 || value[0] == 32.toByte())) {
                liveConnectionContext()?.let { NiuAuthorizedAddressFeed.observe(it, value) }
            }
            val session = navigationSession ?: return@post
            if (!txGate.isBound) return@post
            if (!session.isBoundTo(connectionToken)) return@post
            // Ephemeral copy for the bound generation only; nothing is stored or logged.
            if (session is NiuBleMixedWriteSession && session.protocolVersion in setOf(10, 20)) {
                niuNavigationActivity(value)?.let { diagnostics.record(it) }
            }
            session.onNotification(value.copyOf())
        }
    }

    private fun enableNotificationsOnMain() {
        val current = mutableState.value
        if (gatt == null || current.connectedAddress == null) return
        if (notifyOperationActive) return
        if (current.notify.phase == NiuBleNotifyPhase.LISTENING ||
            current.notify.phase == NiuBleNotifyPhase.STOPPING
        ) {
            return
        }
        if (current.gattRoles == null) {
            setStatus(
                "主协议配套特征不完整（${current.gattRoleFailure?.text ?: "未识别"}），通知保持关闭",
            )
            return
        }
        if (!hasPermissions(context, connectPermissions())) {
            setStatus("请允许蓝牙连接权限后重试")
            return
        }
        val link = gatt ?: return
        val characteristic = notifyCharacteristic
        val descriptor = cccdDescriptor
        if (characteristic == null || descriptor == null) {
            setStatus("当前服务缺少通知描述符（CCCD），无法开启通知")
            return
        }
        val op = ++notifyOp
        if (!notifyTracker.begin(connectionToken)) return
        notifyListeningAtMs = null
        notifyListeningToken = 0L
        notifyOperationActive = true
        notifyOpEnable = true
        publishNotifyOnMain()
        setStatus("正在开启通知…")
        if (observedMtu == null) {
            val requested = try {
                // Legacy 10/20 and v21 use the largest usable MTU; unknown protocols keep 247.
                link.requestMtu(niuBlePreferredMtu(current.gattRoles?.protocolVersion))
            } catch (_: SecurityException) {
                false
            } catch (_: RuntimeException) {
                false
            }
            if (requested) {
                mtuWaiter = op
                main.removeCallbacks(mtuTimeout)
                main.postDelayed(mtuTimeout, NiuBleMtuTimeoutMs)
                setStatus("正在请求 MTU（可选，失败则保持未知），随后开启通知…")
                return
            }
        }
        writeCccdOnMain(op, enable = true)
    }

    private fun writeCccdOnMain(op: Long, enable: Boolean) {
        if (!notifyOperationActive || op != notifyOp) return
        val link = gatt ?: return
        val characteristic = notifyCharacteristic ?: return
        val descriptor = cccdDescriptor ?: return
        val value = if (enable) {
            BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
        } else {
            BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
        }
        val localSet = try {
            link.setCharacteristicNotification(characteristic, enable)
        } catch (_: SecurityException) {
            false
        } catch (_: RuntimeException) {
            false
        }
        if (!localSet) {
            failNotifyOnMain(
                NiuBleNotifyPhase.ERROR,
                if (enable) "无法设置本地通知状态，通知保持关闭" else "无法清除本地通知状态，已本地关闭",
            )
            return
        }
        val started = try {
            if (Build.VERSION.SDK_INT >= 33) {
                link.writeDescriptor(descriptor, value) == BluetoothStatusCodes.SUCCESS
            } else {
                @Suppress("DEPRECATION")
                descriptor.value = value
                @Suppress("DEPRECATION")
                link.writeDescriptor(descriptor)
            }
        } catch (_: SecurityException) {
            false
        } catch (_: RuntimeException) {
            false
        }
        notifyOpEnable = enable
        pendingCccd = descriptor
        cccdWriteInFlight = true
        if (!started) {
            failNotifyOnMain(
                NiuBleNotifyPhase.ERROR,
                if (enable) "通知描述符写入启动失败，通知保持关闭" else "停止通知写入启动失败，已本地关闭",
            )
            return
        }
        main.removeCallbacks(notifyTimeout)
        main.postDelayed(notifyTimeout, NiuBleNotifyTimeoutMs)
        setStatus(if (enable) "正在开启通知（等待描述符写入）…" else "正在停止通知…")
    }

    private fun disableNotificationsOnMain() {
        val current = mutableState.value
        // Stopping must never race an in-flight TX write or leave its timeout armed.
        invalidateTxOnMain()
        if (notifyOperationActive) {
            abortNotifyOnMain("已取消通知操作，通知保持关闭")
            return
        }
        if (current.notify.phase == NiuBleNotifyPhase.LISTENING) {
            if (!hasPermissions(context, connectPermissions())) {
                abortNotifyOnMain("未授予蓝牙连接权限，通知已本地关闭")
                return
            }
            if (!notifyTracker.beginStop(connectionToken)) {
                abortNotifyOnMain("通知状态已失效，通知保持关闭")
                return
            }
            notifyListeningAtMs = null
            notifyListeningToken = 0L
            publishNotifyOnMain()
            val op = ++notifyOp
            notifyOperationActive = true
            notifyOpEnable = false
            writeCccdOnMain(op, enable = false)
            return
        }
        main.removeCallbacks(notifyTimeout)
        main.removeCallbacks(mtuTimeout)
        mtuWaiter = 0L
        notifyListeningAtMs = null
        notifyListeningToken = 0L
        notifyTracker.reset()
        invalidateTxOnMain()
        publishNotifyOnMain()
        setStatus("通知已关闭")
    }

    private fun failNotifyOnMain(phase: NiuBleNotifyPhase, message: String) {
        diagnostics.record("通知失败 · $message")
        completeNotifyOperation()
        disableLocalNotifyOnMain()
        invalidateTxOnMain()
        notifyListeningAtMs = null
        notifyListeningToken = 0L
        notifyTracker.fail(phase)
        publishNotifyOnMain()
        setStatus(message)
    }

    private fun abortNotifyOnMain(message: String) {
        completeNotifyOperation()
        disableLocalNotifyOnMain()
        invalidateTxOnMain()
        notifyListeningAtMs = null
        notifyListeningToken = 0L
        notifyTracker.reset()
        publishNotifyOnMain()
        setStatus(message)
    }

    /**
     * One bounded continuation per main-loop turn: the provider's queue decides when to
     * stop, and the single-flight gate still rejects overlap. This never runs for a stale
     * session, a failed write or an unbound gate.
     */
    private fun scheduleNextAuthorizedNavigationWrite(
        session: NiuBleAuthorizedNavigationSession,
    ) {
        if (navigationSession !== session) return
        if (!txGate.isBound || txWriteInFlight) return
        main.post { requestAuthorizedNavigationWrite(session) }
    }

    private fun invalidateTxOnMain() {
        main.removeCallbacks(txTimeout)
        main.removeCallbacks(exitTimeout)
        exitTimeoutSession = null
        val active = txWriteInFlight
        val mode = txWriteMode
        val session = txWriteSession
        txWriteInFlight = false
        txWriteSession = null
        txWriteMode = NiuBleWriteMode.ACKNOWLEDGED
        txGate.unbind()
        if (active) {
            diagnostics.writeFailed("导航写入中断")
            runCatching { session?.onWriteCompleted(mode, false) }
        }
    }

    private fun advanceAuth(step: NiuKqiAuthStep) {
        when (step) {
            is NiuKqiAuthStep.Write -> scheduleKqiAuthWriteOnMain(
                step.frameHex,
                isSecond = kqiAuthRun?.firstFrameSentAtMs != null,
            )
            is NiuKqiAuthStep.Done -> finishKqiAuth(step.result, NiuKqiAuthLogOutcome.ABNORMAL)
        }
    }

    private fun writeKqiFrameOnMain(frameHex: String, isSecond: Boolean = false) {
        val run = kqiAuthRun
        val link = gatt ?: return finishKqiAuth(
            NiuKqiAuthResult.Failed("连接已断开"),
            NiuKqiAuthLogOutcome.DISCONNECTED,
        )
        val characteristic = txCharacteristic ?: return finishKqiAuth(
            NiuKqiAuthResult.Failed("写特征未绑定"),
            NiuKqiAuthLogOutcome.LOCAL_FAILURE,
        )
        if (kqiAuth == null) return
        if (run != null && !kqiAuthWriteStillValidOnMain(run)) return
        if (kqiWriteInFlight) {
            return finishKqiAuth(
                NiuKqiAuthResult.Failed("认证写入忙"),
                NiuKqiAuthLogOutcome.LOCAL_FAILURE,
            )
        }
        val frame = runCatching { NiuKqiCrypto.hexToBytes(frameHex) }.getOrNull()
            ?: return finishKqiAuth(
                NiuKqiAuthResult.Failed("认证帧编码失败"),
                NiuKqiAuthLogOutcome.LOCAL_FAILURE,
            )
        val limit = niuBleAcknowledgedWriteLimit(observedMtu).let { if (it > 0) it else frame.size }
        if (frame.size > limit) {
            return finishKqiAuth(
                NiuKqiAuthResult.Failed("MTU 不足，无法写入认证帧"),
                NiuKqiAuthLogOutcome.LOCAL_FAILURE,
            )
        }
        val started = writeBusinessFrame(link, characteristic, frame)
        if (!started) {
            diagnostics.writeFailed("认证写入启动失败")
            return finishKqiAuth(
                NiuKqiAuthResult.Failed("认证写入启动失败"),
                NiuKqiAuthLogOutcome.LOCAL_FAILURE,
            )
        }
        val sentAt = SystemClock.elapsedRealtime()
        diagnostics.submitted("认证", frame.size)
        kqiWriteInFlight = true
        main.removeCallbacks(kqiTimeout)
        main.postDelayed(kqiTimeout, NiuKqiAuthTimeoutMillis)
        val activeRun = kqiAuthRun ?: run ?: return
        activeRun.awaitingPacing = false
        if (isSecond) {
            activeRun.replyToSecondFrameMs = activeRun.lastReplyAtMs
                ?.let { (sentAt - it).coerceAtLeast(0L) }
            activeRun.phase = NiuKqiAuthLogPhase.SECOND_FRAME
        } else {
            activeRun.firstFrameSentAtMs = activeRun.firstFrameSentAtMs ?: sentAt
            activeRun.subscriptionToFirstFrameMs = activeRun.notifyListeningAtMs
                ?.let { (sentAt - it).coerceAtLeast(0L) }
            activeRun.phase = NiuKqiAuthLogPhase.FIRST_FRAME
        }
        activeRun.lastWriteAtMs = sentAt
        diagnostics.record(niuKqiAuthDiagnostic(activeRun).localizedText())
    }

    private fun finishKqiAuth(
        result: NiuKqiAuthResult,
        failureOutcome: NiuKqiAuthLogOutcome = NiuKqiAuthLogOutcome.ABNORMAL,
    ) {
        main.removeCallbacks(kqiTimeout)
        cancelKqiAuthPacingOnMain()
        val run = kqiAuthRun
        if (run != null) {
            val outcome = when (result) {
                is NiuKqiAuthResult.Authorized -> NiuKqiAuthLogOutcome.AUTHORIZED
                is NiuKqiAuthResult.Rejected -> NiuKqiAuthLogOutcome.REJECTED
                is NiuKqiAuthResult.Failed -> failureOutcome
            }
            diagnostics.record(
                niuKqiAuthDiagnostic(run, NiuKqiAuthLogPhase.FINISHED, outcome).localizedText(),
            )
        }
        val callback = kqiAuthCallback
        if (kqiWriteInFlight && result is NiuKqiAuthResult.Failed) diagnostics.writeFailed("认证写入未完成")
        authWriteOrder.clear()
        kqiAuth = null
        kqiAuthRun = null
        kqiAuthCallback = null
        kqiWriteInFlight = false
        val message = when (result) {
            is NiuKqiAuthResult.Authorized -> "车辆认证完成"
            is NiuKqiAuthResult.Rejected -> "车辆拒绝认证：${result.detail}"
            is NiuKqiAuthResult.Failed -> "车辆认证失败：${result.reason}"
        }
        setStatus(message)
        callback?.invoke(result)
    }

    /**
     * Sends one [NiuInstruction] frame on the live link.
     *
     * The frame header (`0122`) and the 16-byte payload are not yet confirmed
     * by a live capture. Callers must treat a rejected or timed-out reply as
     * failure; there is no automatic retry.
     */
    internal fun sendInstruction(
        instruction: NiuInstruction,
        callback: (NiuInstructionResult) -> Unit,
    ) = sendInstructionFrame(instruction.id, callback)

    /**
     * Sends one `dbcmd2` field read using the code that matches the negotiated
     * protocol version (V2 `0x56`, V1 `0x2F`). Read-only, single shot; same
     * no-retry contract as [sendInstruction].
     */
    internal fun sendFieldRead(
        field: NiuDbField,
        protocolVersion: Int,
        callback: (NiuInstructionResult) -> Unit,
    ) = sendInstructionFrame(field.code(protocolVersion), callback)

    private fun sendInstructionFrame(
        id: Long,
        callback: (NiuInstructionResult) -> Unit,
    ) = sendEncodedFrame(NiuInstructionFrame.create(id).encoded(), callback)

    /**
     * Sends the experimental V2 (`A5 5A`) container for one `dbcmd2` field.
     *
     * The container layout is experimental and unverified on a live link, and
     * the payload still uses the 16-byte instruction payload as a placeholder.
     * The real payload is a 32-byte value derived from the authenticated
     * `hexKey`. Diagnostic only, no retry.
     */
    internal fun sendV2FieldRead(
        field: NiuDbField,
        protocolVersion: Int,
        callback: (NiuInstructionResult) -> Unit,
    ) {
        val code = field.code(protocolVersion)
        val payload = NiuInstructionFrame.create(code).payload
        sendEncodedFrame(NiuV2Frame(code.toInt(), payload).encoded(), callback)
    }

    private fun sendEncodedFrame(
        frame: ByteArray,
        callback: (NiuInstructionResult) -> Unit,
    ) = main.post {
        val current = mutableState.value
        if (instructionPending != null) {
            callback(NiuInstructionResult.Failed("已有进行中的指令"))
            return@post
        }
        if (kqiAuth != null) {
            callback(NiuInstructionResult.Failed("车辆认证进行中"))
            return@post
        }
        if (gatt == null || current.connectedAddress == null) {
            callback(NiuInstructionResult.Failed("未连接车辆蓝牙"))
            return@post
        }
        if (!notifyTracker.state.listening) {
            callback(NiuInstructionResult.Failed("车辆通知未开启"))
            return@post
        }
        if (txCharacteristic == null) {
            callback(NiuInstructionResult.Failed("写特征未绑定"))
            return@post
        }
        if (hotspotPending != null || fxHotspotPending != null || txWriteInFlight || txGate.isBound) {
            callback(NiuInstructionResult.Failed("导航写入占用中"))
            return@post
        }
        instructionPending = callback
        writeInstructionFrame(frame)
    }

    private fun writeInstructionFrame(frame: ByteArray) {
        val link = gatt ?: return finishInstruction(NiuInstructionResult.Failed("连接已断开"))
        val characteristic = txCharacteristic
            ?: return finishInstruction(NiuInstructionResult.Failed("写特征未绑定"))
        if (instructionPending == null) return
        if (kqiWriteInFlight) return finishInstruction(NiuInstructionResult.Failed("写入忙"))
        val limit = niuBleAcknowledgedWriteLimit(observedMtu).let { if (it > 0) it else frame.size }
        if (frame.size > limit) {
            return finishInstruction(NiuInstructionResult.Failed("MTU 不足，无法写入指令"))
        }
        val started = writeBusinessFrame(link, characteristic, frame)
        if (!started) {
            diagnostics.writeFailed("指令写入启动失败")
            return finishInstruction(NiuInstructionResult.Failed("指令写入启动失败"))
        }
        diagnostics.submitted("指令", frame.size)
        kqiWriteInFlight = true
        main.removeCallbacks(instructionTimeout)
        main.postDelayed(instructionTimeout, NiuInstructionTimeoutMillis)
    }

    private fun writeBusinessFrame(link: BluetoothGatt, characteristic: BluetoothGattCharacteristic, frame: ByteArray): Boolean =
        try {
            val started = if (Build.VERSION.SDK_INT >= 33) {
                link.writeCharacteristic(
                    characteristic,
                    frame,
                    BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT,
                ) == BluetoothStatusCodes.SUCCESS
            } else {
                @Suppress("DEPRECATION")
                characteristic.value = frame
                @Suppress("DEPRECATION")
                characteristic.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                @Suppress("DEPRECATION")
                link.writeCharacteristic(characteristic)
            }
            if (started) NiuPacketTrace.bleTx(frame)
            started
        } catch (_: SecurityException) {
            false
        } catch (_: RuntimeException) {
            false
        }

    private fun finishInstruction(result: NiuInstructionResult) {
        main.removeCallbacks(instructionTimeout)
        if (kqiWriteInFlight && result is NiuInstructionResult.Failed) diagnostics.writeFailed("指令写入未完成")
        kqiWriteInFlight = false
        val callback = instructionPending
        if (callback != null) diagnostics.record(when (result) {
            NiuInstructionResult.Acknowledged -> "指令业务回执 · 已确认"
            NiuInstructionResult.Rejected -> "指令业务回执 · 被拒绝"
            is NiuInstructionResult.Failed -> "指令未完成 · ${result.reason}"
        })
        instructionPending = null
        callback?.invoke(result)
    }

    private fun completeNotifyOperation() {
        notifyOperationActive = false
        notifyOp++
        mtuWaiter = 0L
        pendingCccd = null
        cccdWriteInFlight = false
        main.removeCallbacks(notifyTimeout)
        main.removeCallbacks(mtuTimeout)
    }

    private fun disableLocalNotifyOnMain() {
        val link = gatt ?: return
        val characteristic = notifyCharacteristic ?: return
        try {
            link.setCharacteristicNotification(characteristic, false)
        } catch (_: SecurityException) {
        } catch (_: RuntimeException) {
        }
    }

    private fun publishNotifyOnMain() {
        val current = mutableState.value
        if (current.notify.phase != notifyTracker.state.phase) {
            diagnostics.record("通知 · ${notifyTracker.state.phase.text}")
        }
        mutableState.value = current.copy(
            notify = notifyTracker.state,
            observedMtu = observedMtu,
            liveAuthorization = if (notifyTracker.state.listening) current.liveAuthorization else null,
        )
        recordObservedGattProtocolOnMain()
        updateCaptureStatusOnMain()
    }

    private fun bindRolesOnMain(result: NiuBleGattRoleResult) {
        notifyCharacteristic = null
        cccdDescriptor = null
        txCharacteristic = null
        txGate.unbind()
        val roles = result.roles ?: return
        val link = gatt ?: return
        try {
            val service = link.getService(UUID.fromString(roles.serviceUuid)) ?: return
            val notify = service.getCharacteristic(UUID.fromString(roles.notifyUuid))
            val tx = service.getCharacteristic(UUID.fromString(roles.txUuid))
            notifyCharacteristic = notify
            cccdDescriptor = notify?.getDescriptor(UUID.fromString(NiuBleCccdUuid))
            txCharacteristic = tx
        } catch (_: SecurityException) {
            notifyCharacteristic = null
            cccdDescriptor = null
            txCharacteristic = null
        } catch (_: IllegalArgumentException) {
            notifyCharacteristic = null
            cccdDescriptor = null
            txCharacteristic = null
        }
    }

    private fun maybeBindTxOnMain() {
        if (txWriteInFlight) return
        txGate.unbind()
        val session = navigationSession ?: return
        if (!notifyTracker.state.listening) return
        val roles = mutableState.value.gattRoles ?: return
        if (!roles.txAcknowledgedWrite) return
        if (!session.isBoundTo(connectionToken)) return
        val maxPayload = niuBleAcknowledgedWriteLimit(observedMtu)
        if (maxPayload <= 0) return
        txGate.bind(connectionToken, acknowledgedWrite = true, maxPayload = maxPayload)
    }

    private fun finishScanOnMain(status: String?) {
        main.removeCallbacks(scanTimeout)
        val callback = scanCallback
        val activeScanner = scanner
        scanCallback = null
        scanner = null
        if (callback != null) {
            runCatching { activeScanner?.stopScan(callback) }
            diagnostics.record("结束扫描 · 发现 " + mutableState.value.devices.size + " 台 · " + (status ?: "已停止"))
        }
        val current = mutableState.value
        if (status != null || current.scanning) {
            mutableState.value = current.copy(
                scanning = false,
                status = status ?: if (current.devices.isEmpty()) {
                    "未发现蓝牙设备，可重试扫描"
                } else {
                    "扫描已停止，请选择自己的蓝牙设备"
                },
            )
        }
    }

    private fun closeGattOnMain() {
        clearFxHotspotAttemptOnMain()
        wipeFxLateChallengeQueue()
        fxLateChallengeWriteInFlight = false
        fxLateChallengeFrame?.fill(0)
        fxLateChallengeFrame = null
        hotspotWriteInFlight = false
        fxHotspotPending?.let { finishFxHotspotTask(it, NiuFxHotspotOutcome.Rejected) }
        finishHotspot(null)
        if (gatt != null) diagnostics.record("关闭 GATT 连接")
        resetNotificationOnMain()
        generation.invalidate()
        connectionToken = 0L
        val cancelled = navigationSession
        navigationSession = null
        if (cancelled is NiuBleMixedWriteSession) {
            runCatching { cancelled.cancel("连接已断开") }
        }
        main.removeCallbacks(connectTimeout)
        main.removeCallbacks(discoveryTimeout)
        val link = gatt
        gatt = null
        if (link != null) {
            runCatching { link.disconnect() }
            runCatching { link.close() }
        }
        val current = mutableState.value
        if (current.connectingAddress != null || current.connectedAddress != null ||
            current.services.isNotEmpty() || current.protocolMatches.isNotEmpty()
        ) {
            mutableState.value = current.copy(
                connectingAddress = null,
                connectedAddress = null,
                connectedName = null,
                services = emptyList(),
                protocolMatches = emptyList(),
                detectedProtocolVersion = null,
                gattRoles = null,
                gattRoleFailure = null,
                observedMtu = null,
                notify = NiuBleNotifyState(),
                liveAuthorization = null,
            )
        }
        updateCaptureStatusOnMain()
    }

    private fun resetNotificationOnMain() {
        if (instructionPending != null) {
            finishInstruction(NiuInstructionResult.Failed("连接已断开"))
        }
        if (kqiAuth != null) {
            val callback = kqiAuthCallback
            val run = kqiAuthRun
            main.removeCallbacks(kqiTimeout)
            cancelKqiAuthPacingOnMain()
            if (run != null) {
                diagnostics.record(
                    niuKqiAuthDiagnostic(
                        run,
                        NiuKqiAuthLogPhase.FINISHED,
                        NiuKqiAuthLogOutcome.DISCONNECTED,
                    ).localizedText(),
                )
            }
            authWriteOrder.clear()
            kqiAuth = null
            kqiAuthRun = null
            kqiAuthCallback = null
            kqiWriteInFlight = false
            callback?.invoke(NiuKqiAuthResult.Failed("连接已断开"))
        }
        notifyOperationActive = false
        notifyOp++
        mtuWaiter = 0L
        pendingCccd = null
        cccdWriteInFlight = false
        val activeTx = txWriteInFlight
        val activeMode = txWriteMode
        val activeSession = txWriteSession
        txWriteInFlight = false
        txWriteSession = null
        txWriteMode = NiuBleWriteMode.ACKNOWLEDGED
        if (activeTx) {
            diagnostics.writeFailed("导航写入中断")
            runCatching { activeSession?.onWriteCompleted(activeMode, false) }
        }
        main.removeCallbacks(notifyTimeout)
        main.removeCallbacks(mtuTimeout)
        main.removeCallbacks(txTimeout)
        main.removeCallbacks(exitTimeout)
        exitTimeoutSession = null
        notifyListeningAtMs = null
        notifyListeningToken = 0L
        notifyTracker.reset()
        observedMtu = null
        txGate.unbind()
        notifyCharacteristic = null
        cccdDescriptor = null
        txCharacteristic = null
    }

    private fun setStatus(
        message: String,
        phase: NiuBleConnectionPhase = mutableState.value.phase,
    ) {
        if (phase == NiuBleConnectionPhase.ERROR) diagnostics.record("连接异常 · $message")
        mutableState.value = mutableState.value.copy(
            scanning = false,
            phase = phase,
            status = message,
        )
        updateCaptureStatusOnMain()
    }

    private fun bluetoothAdapter(): BluetoothAdapter? =
        context.getSystemService(BluetoothManager::class.java)?.adapter

    companion object {
        private const val NiuKqiAuthTimeoutMillis = 5_000L
        private const val NiuInstructionTimeoutMillis = 5_000L
        private val liveRegistryLock = Any()
        private val liveControllers = mutableListOf<java.lang.ref.WeakReference<NiuBleController>>()

        private fun registerLiveController(controller: NiuBleController) {
            synchronized(liveRegistryLock) {
                liveControllers.removeAll { it.get() == null }
                liveControllers.add(java.lang.ref.WeakReference(controller))
            }
        }

        private fun unregisterLiveController(controller: NiuBleController) {
            synchronized(liveRegistryLock) {
                liveControllers.removeAll { it.get() == null || it.get() === controller }
            }
        }

        /** Weakly tracked controllers that currently have a real live GATT measurement. */
        internal fun activeLiveGattSessions(): List<Pair<NiuBleController, NiuLiveConnectionContext>> {
            val controllers = synchronized(liveRegistryLock) {
                liveControllers.removeAll { it.get() == null }
                liveControllers.mapNotNull { it.get() }
            }
            return controllers.mapNotNull { controller ->
                controller.liveGattConnectionContext()?.let { controller to it }
            }
        }

        fun scanPermissions(): Array<String> = when {
            Build.VERSION.SDK_INT >= 31 -> arrayOf(
                Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_CONNECT,
            )
            else -> arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }

        fun connectPermissions(): Array<String> = when {
            Build.VERSION.SDK_INT >= 31 -> arrayOf(Manifest.permission.BLUETOOTH_CONNECT)
            else -> emptyArray()
        }

        fun hasPermissions(context: Context, permissions: Array<String>): Boolean =
            permissions.all {
                context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
            }
    }
}
