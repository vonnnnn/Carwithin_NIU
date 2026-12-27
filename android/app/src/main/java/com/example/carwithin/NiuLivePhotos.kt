package com.example.carwithin

import android.app.Activity
import android.media.projection.MediaProjectionManager
import android.os.SystemClock
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.OutlinedButton
import com.example.carwithin.LocalizedText as Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.*

/** Consume once per authorization. Stopping or losing the first frame must not rearm it. */
internal class NiuPhotoAutoStart {
    private var consumed: NiuLiveConnectionContext? = null

    fun reset() {
        consumed = null
    }

    fun claim(binding: NiuLiveConnectionContext?, pictureReady: Boolean, busy: Boolean): Boolean {
        if (binding == null || consumed?.sameAs(binding) == true) return false
        if (!pictureReady && !busy) return false
        consumed = binding
        return !busy
    }
}

/** Serial sampling deliberately leaves no pending images behind a slow receiver. */
@Composable
internal fun NiuLivePhotos(
    settings: NiuBleSettings,
    diagnostics: NiuBleDiagnosticLog,
    currentFrame: (() -> NiuBleFrame?)?,
    ready: Boolean,
    sendBlocked: Boolean = false,
    blockedMessage: String? = null,
    capture: MutableState<NiuScreenCaptureService.Capture?>,
    onLog: (String) -> Unit,
    pictureReady: Boolean = false,
    onConfirmed: (ByteArray) -> Unit = {},
    independentMode: NiuWifiSourceMode? = null,
    independentStreamEnded: (() -> Unit)? = null,
    carLifeStream: MutableState<Boolean>? = null,
    preview: (@Composable () -> Unit)? = null,
    reconnect: NiuBleLiveReconnectController? = null,
    autoBinding: NiuLiveConnectionContext? = null,
    autoSession: ((NiuLiveConnectionContext) -> NiuBleFileSession?)? = null,
    onStreamActiveChanged: ((Boolean) -> Unit)? = null,
    onProjectionStop: (() -> Unit)? = null,
    autoStopToken: Int = 0,
) {
    val options = settings.photoOptions ?: return
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    val owner = LocalLifecycleOwner.current
    val independent = independentMode != null
    val screenOnly = independentMode == NiuWifiSourceMode.SCREEN
    var status by remember(independentMode) {
        mutableStateOf(when (independentMode) {
            NiuWifiSourceMode.NAVIGATION -> "等待蓝牙仪表确认地图画面"
            NiuWifiSourceMode.DASHBOARD -> "等待蓝牙仪表确认骑行画面"
            else -> "共享屏幕会发送可见内容，建议只共享地图应用。"
        })
    }
    var sending by remember { mutableStateOf<Job?>(null) }
    var pending by remember { mutableStateOf<NiuBleFileSession?>(null) }
    var transferringSession by remember { mutableStateOf<NiuBleFileSession?>(null) }
    var runningSession by remember { mutableStateOf<NiuBleFileSession?>(null) }

    var refreshPending by remember { mutableStateOf(false) }
    var single by remember { mutableStateOf(false) }
    var stopping by remember { mutableStateOf(false) }
    fun cancelTransferSession(reason: String, normalExit: Boolean = false) {
        val active = transferringSession
        transferringSession = null
        if (active == null) return
        // Cancel this exact transfer session only: never perform a global registry lookup then
        // stop another (possibly replacement-generation) session. Mixed sessions clear queued
        // frames, timers, in-flight callbacks and run the existing provider abort path.
        val mixed = active as? NiuBleMixedWriteSession
        if (normalExit) mixed?.cancelForNormalExit(reason) else mixed?.cancel(reason)
    }

    fun stop(reason: String, allowNavigationExit: Boolean = false) {
        pending = null
        reconnect?.cancel(reason)
        if (transferringSession != null) {
            cancelTransferSession(reason, normalExit = allowNavigationExit)
        } else if (allowNavigationExit) {
            (runningSession as? NiuBleMixedWriteSession)?.let {
                runCatching { it.requestPhotoNavigationExit() }
            }
        }
        if (sending == null) return
        // Intentional stop (button, lifecycle, auto-stop token) cancels any pending link-loss timer.
        onProjectionStop?.invoke()
        diagnostics.record("停止图片发送 · $reason · 已取消当前在途发送与计时器")
        capture.value?.stop(context)
        capture.value = null
        sending?.cancel()
        status = "连续发送已停止 · $reason"
    }

    fun start(session: NiuBleFileSession, screen: NiuScreenCaptureService.Capture?, once: Boolean = false) {
        if (sendBlocked) {
            screen?.stop(context)
            status = blockedMessage ?: "请先确认蓝牙协议版本后再发送。"
            return
        }
        if (screenOnly && screen == null) return
        if (sending != null || session !== NiuAuthorizedIntegration.imageAvailability().session) {
            screen?.stop(context)
            status = "授权会话已变化，未发送"
            return
        }
        single = once
        stopping = false
        runningSession = session
        (session as? NiuBleMixedWriteSession)?.resetAutoFallbackForNewStart()
        carLifeStream?.value = !once && screen == null
        refreshPending = false
        capture.value = screen
        reconnect?.arm(options.model, session, options.autoReconnect && !once && screen == null)
        val job = scope.launch(start = CoroutineStart.LAZY) {
            val adaptive = NiuBleAdaptiveTransfer(
                settings.subsequentQuality.coerceIn(1, 100),
                upperBytes = settings.photoMaxBytes,
            )
            val keepAlivePolicy = settings.transferPolicy
            val keepAliveEnabled = keepAlivePolicy?.staticKeepAlive == true
            if (!once) NiuBleTransferStatsStore.reset()
            var previous: ByteArray? = null
            var previousHdQuality: Int? = null
            var count = 0
            var serial: Long? = null
            var missingSince = SystemClock.elapsedRealtime()
            val keepAliveTracker = NiuBleKeepAliveTracker { SystemClock.elapsedRealtime() }
            keepAliveTracker.reset()
            var activeSession = session
            var reconnectAttempted = false
            NiuBleFileTransfer.resetNxt2PhotoStream(activeSession)
            status = "等待首张画面…"

            suspend fun updateBleNiuNavigationPrompt(session: NiuBleFileSession) {
                if (independent && independentMode != NiuWifiSourceMode.NAVIGATION) return
                val mixed = session as? NiuBleMixedWriteSession ?: return
                val enabled = NiuNavigationStore.state.value.useBleNiuNavigationPrompt
                val prompt = if (enabled) niuBleNiuNavigationPrompt() else null
                withContext(Dispatchers.IO) {
                    mixed.sendNiuNavigationPromptIfDue(enabled, prompt)
                }
            }

            suspend fun recoverAfterUnexpectedDisconnect(): Boolean {
                reconnectAttempted = false
                if (!once) NiuBleTransferStatsStore.reset()
                val bridge = reconnect ?: return false
                if (!isActive || once || stopping || screen != null || !options.autoReconnect) return false
                if (!bridge.beginUnexpectedDisconnect(true, screenCapture = false, failedSession = activeSession)) {
                    when (val state = bridge.readStatus()) {
                        is NiuBleReconnectStatus.Failed -> {
                            status = state.message
                            reconnectAttempted = true
                        }
                        is NiuBleReconnectStatus.Cancelled -> {
                            status = state.message
                            reconnectAttempted = true
                        }
                        else -> Unit
                    }
                    return false
                }
                reconnectAttempted = true
                status = "蓝牙意外断开，正在自动重连并等待重新授权…"
                onLog("连续投屏意外断连 · 开始有限自动重连")
                val waitStartedAt = SystemClock.elapsedRealtime()
                var resumedAt: Long? = null
                while (isActive) {
                    if (stopping) {
                        bridge.cancel("用户停止")
                        status = "已完成当前图片，按要求停止"
                        return false
                    }
                    val now = SystemClock.elapsedRealtime()
                    val waitState = bridge.readStatus()
                    val liveNow = NiuAuthorizedIntegration.imageAvailability()
                    val nextSession = liveNow.session
                    val freshSessionReady = liveNow.available && nextSession != null &&
                        nextSession.ready && nextSession !== activeSession
                    when (val decision = niuBleReconnectWaitDecision(
                        status = waitState,
                        nowMs = now,
                        startedAtMs = waitStartedAt,
                        resumedAtMs = resumedAt,
                        freshSessionReady = freshSessionReady,
                    )) {
                        NiuBleReconnectWaitDecision.Resume -> {
                            val readySession = nextSession
                            if (readySession == null) {
                                bridge.cancel("恢复等待结束")
                                status = "自动重连已恢复但图片会话不可用，请手动重试"
                                return false
                            }
                            activeSession = readySession
                            runningSession = readySession
                            (readySession as? NiuBleMixedWriteSession)?.resetAutoFallbackForNewStart()
                            NiuBleFileTransfer.resetNxt2PhotoStream(activeSession)
                            previous = null
                            previousHdQuality = null
                            count = 0
                            serial = null
                            missingSince = SystemClock.elapsedRealtime()
                            keepAliveTracker.reset()
                            refreshPending = false
                            adaptive.reset(settings.subsequentQuality, settings.photoMaxBytes)
                            if (!once) NiuBleTransferStatsStore.reset()
                            status = "蓝牙已恢复并重新授权，从首图继续…"
                            onLog("自动重连恢复 · 已重新授权，从首图继续")
                            return true
                        }
                        is NiuBleReconnectWaitDecision.Stop -> {
                            bridge.cancel("恢复等待结束")
                            status = decision.message
                            return false
                        }
                        is NiuBleReconnectWaitDecision.Continue -> {
                            if (waitState is NiuBleReconnectStatus.Resumed && resumedAt == null) {
                                resumedAt = now
                            }
                            delay(decision.delayMs)
                        }
                    }
                }
                return false
            }

            val streamToken = if (!once && screen == null) NiuKqiCredentialVault.startPhotoStream() else null
            try {
                while (isActive) {
                    val start = SystemClock.elapsedRealtime()
                    val live = NiuAuthorizedIntegration.imageAvailability()
                    if (!live.available || live.session !== activeSession || screen?.active == false) {
                        if (screen?.active == false) {
                            status = "屏幕共享已结束"
                            break
                        }
                        if (recoverAfterUnexpectedDisconnect()) continue
                        if (!reconnectAttempted) {
                            status = when {
                                options.autoReconnect && screen == null && !once ->
                                    "蓝牙连接已断开，无法自动恢复，请手动重试"
                                options.autoReconnect && screen != null && !once ->
                                    "蓝牙或屏幕共享已断开，不会自动续开屏幕录制，请手动重试"
                                else -> "共享已结束或车辆会话失效，已停止"
                            }
                        }
                        break
                    }
                    updateBleNiuNavigationPrompt(activeSession)
                    val frame = withContext(Dispatchers.Default) {
                        if (screen != null) screen.latest.get() else currentFrame?.invoke()
                    }
                    if (frame == null) {
                        if (start - missingSince > 5000) {
                            status = "没有可用画面，已停止。请先启动所选画面来源或重新授权共享。"
                            break
                        }
                        delay(150)
                        continue
                    }
                    missingSince = start
                    val force = refreshPending
                    refreshPending = false
                    val sessionPolicy = settings.transferPolicy
                    val sessionDecision = niuBleResolveTransferStrategy(
                        sessionPolicy ?: niuBleDefaultTransferConfig(options.model, activeSession.protocolVersion),
                        options.model,
                        activeSession.protocolVersion,
                        autoSwitchedStrategy = (activeSession as? NiuBleMixedWriteSession)?.autoSwitchedStrategy(),
                    )
                    val compatLimit = niuBleTransferCompatibleLimit(settings, sessionPolicy)
                    val useCompatLimit = sessionDecision.strategy == NiuBleTransferStrategy.COMPATIBLE
                    val activeSettings = if (useCompatLimit) {
                        settings.withPhotoLimit(compatLimit)
                    } else settings
                    val sameSerial = !force && serial == frame.serial
                    var keepAliveSend = false
                    if (sameSerial) {
                        if (!once && keepAliveTracker.shouldRepeat(
                                keepAliveEnabled,
                                previous != null,
                                frame != null,
                                keepAlivePolicy?.staticKeepAliveIntervalMs ?: 2_000,
                            )
                        ) {
                            keepAliveSend = true
                        } else {
                            delay(200)
                            continue
                        }
                    }
                    var jpeg: ByteArray
                    if (keepAliveSend) {
                        jpeg = previous!!
                    } else {
                        serial = frame.serial
                        adaptive.updateUpperQuality(activeSettings.subsequentQuality)
                        adaptive.updateUpperBytes(activeSettings.photoMaxBytes)
                        val adaptiveFrame = options.adaptiveTransfer && count > 0 && !force && !once
                        val qualityOverride = if (adaptiveFrame) {
                            adaptive.qualityForNextFrame()
                        } else {
                            null
                        }
                        var usedAdaptiveLimit = false
                        var prepareSettings = activeSettings
                        if (adaptiveFrame) {
                            val target = adaptive.byteTargetForNextFrame()
                            if (target < activeSettings.photoMaxBytes) {
                                prepareSettings = activeSettings.withPhotoLimit(target)
                                usedAdaptiveLimit = true
                            }
                        }
                        var prepared = withContext(Dispatchers.Default) {
                            niuBlePrepareNavigationImage(
                                frame.bitmap,
                                prepareSettings,
                                subsequent = count > 0,
                                qualityOverride = qualityOverride,
                                previousHdQuality = previousHdQuality,
                                fitEntireFrame = screen == null && !independent,
                            )
                        }
                        if (prepared !is NiuBleImagePreparation.Ready && usedAdaptiveLimit) {
                            adaptive.fallbackToUpperBytes()
                            onLog("自适应单图目标过低，已回退用户上限 ${activeSettings.photoMaxBytes} 字节")
                            prepared = withContext(Dispatchers.Default) {
                                niuBlePrepareNavigationImage(
                                    frame.bitmap,
                                    activeSettings,
                                    subsequent = count > 0,
                                    qualityOverride = qualityOverride,
                                    previousHdQuality = previousHdQuality,
                                    fitEntireFrame = screen == null && !independent,
                                )
                            }
                        }
                        val image = prepared as? NiuBleImagePreparation.Ready
                        if (image == null) {
                            val reason = (prepared as? NiuBleImagePreparation.Failed)?.reason
                            status = NiuLoc.tr("图片准备失败") + (reason?.let { "：$it" } ?: "") + NiuLoc.tr("，已停止")
                            break
                        }
                        jpeg = image.image.jpeg
                        if (options.hdNavigation) previousHdQuality = image.image.quality
                        if (!force && options.skipSame && jpeg.contentEquals(previous)) {
                            if (!once && keepAliveTracker.shouldRepeat(
                                    keepAliveEnabled,
                                    previous != null,
                                    frame != null,
                                    keepAlivePolicy?.staticKeepAliveIntervalMs ?: 2_000,
                                )
                            ) {
                                keepAliveSend = true
                                jpeg = previous!!
                            } else {
                                delay(250)
                                continue
                            }
                        }
                    }
                    if (screen?.active == false) {
                        status = "屏幕共享已结束"
                        break
                    }
                    // Keep the last receipt visible until the next one arrives. Replacing
                    // it with a shorter progress message moves the preview on every frame.
                    val v21Photo = activeSession.protocolVersion == 21 &&
                        activeSession.supportsGroupTailBusinessAcks
                    if (count == 0) status = if (v21Photo) {
                        "协议 21 · 正在发送首图，请确认仪表已进入图片导航"
                    } else "正在发送首图，等待仪表确认…"
                    transferringSession = activeSession
                    val result = try {
                        withContext(Dispatchers.IO) {
                            val transfer = coroutineContext.job
                            NiuBleFileTransfer.transfer(jpeg, activeSettings, activeSession, diagnostics = diagnostics,
                                isCancelled = { !transfer.isActive || screen?.active == false },
                                persistentCompatibilitySession = !once,
                                reencodeForCompat = { limit ->
                                    val prepared = niuBlePrepareNavigationImage(
                                        frame.bitmap,
                                        activeSettings.withPhotoLimit(limit),
                                        subsequent = count > 0,
                                        fitEntireFrame = screen == null && !independent,
                                    )
                                    (prepared as? NiuBleImagePreparation.Ready)?.image?.jpeg
                                })
                        }
                    } finally {
                        if (transferringSession === activeSession) transferringSession = null
                    }
                    if (activeSession !== NiuAuthorizedIntegration.imageAvailability().session) {
                        val liveNow = NiuAuthorizedIntegration.imageAvailability()
                        if (!liveNow.available || liveNow.session !== activeSession) {
                            reconnectAttempted = false
                            if (recoverAfterUnexpectedDisconnect()) continue
                            if (reconnectAttempted) break
                            status = if (options.autoReconnect && screen == null && !once) {
                                "蓝牙连接已断开，无法自动恢复，请手动重试"
                            } else if (options.autoReconnect && screen != null) {
                                "蓝牙或屏幕共享已断开，不会自动续开屏幕录制，请手动重试"
                            } else {
                                "车辆会话已变化，已停止"
                            }
                            break
                        }
                        status = "车辆会话已变化，已停止"
                        break
                    }
                    if (!result.success || result.skipped ||
                        (!result.compatibility && result.ackGroups < 1)
                    ) {
                        val liveNow = NiuAuthorizedIntegration.imageAvailability()
                        val sessionLost = !liveNow.available || liveNow.session !== activeSession
                        // Non-skipped failures already fail/abort this exact mixed session in
                        // finishPhoto; do not globally stop a replacement session. Skipped small
                        // images keep the session usable for the next frame.
                        reconnectAttempted = false
                        if (sessionLost && recoverAfterUnexpectedDisconnect()) continue
                        if (reconnectAttempted) break
                        status = if (sessionLost && options.autoReconnect && screen == null && !once) {
                            "蓝牙连接已断开，无法自动恢复，请手动重试"
                        } else if (sessionLost && options.autoReconnect && screen != null) {
                            "蓝牙或屏幕共享已断开，不会自动续开屏幕录制，请手动重试"
                        } else if (result.compatibility) {
                            "第 ${count + 1} 张兼容调度失败 · ${result.failureStage ?: "发送"} · ${result.reason ?: "未确认"}"
                        } else {
                            "第 ${count + 1} 张未获完整确认，已停止 · ${result.reason ?: "未确认"}"
                        }
                        result.autoSwitchSkipReason?.let {
                            status += "\n未自动切换：$it"
                        }
                        break
                    }
                    if (!result.compatibility || result.businessConfirmed) onConfirmed(jpeg)
                    previous = jpeg
                    count++
                    keepAliveTracker.recordSent()
                    val elapsed = SystemClock.elapsedRealtime() - start
                    val confirmDuration = result.durationMillis.takeIf { it > 0L } ?: elapsed
                    if ((!result.compatibility || result.businessConfirmed) && options.adaptiveTransfer && !once) {
                        adaptive.record(confirmDuration, result.retransmits, jpeg.size)
                    }
                    if (!once && (!result.compatibility || result.businessConfirmed)) {
                        val nextTarget = if (options.adaptiveTransfer) {
                            adaptive.byteTargetForNextFrame()
                        } else {
                            activeSettings.photoMaxBytes
                        }
                        NiuBleTransferStatsStore.record(
                            nowMs = SystemClock.elapsedRealtime(),
                            bytes = jpeg.size,
                            durationMs = confirmDuration,
                            retransmits = result.retransmits,
                            chunks = result.chunks,
                            targetBytes = nextTarget,
                        )
                    }
                    status = if (result.compatibility) {
                        val receipt = if (result.businessConfirmed) {
                            "已收到完整业务回执"
                        } else {
                            "未收到完整业务回执（仅兼容写入完成，不代表仪表已显示）"
                        }
                        "兼容写入 $count 张 · $elapsed ms\n${jpeg.size} 字节 · ${result.chunks} 片 · $receipt"
                    } else {
                        formatNiuBlePhotoReceipt(count, jpeg.size, elapsed, result.chunks, result.retransmits)
                    }
                    if (result.autoSwitched) {
                        val switched = NiuLoc.tr(result.autoSwitchStrategy?.title ?: if (result.compatibility) "兼容" else "标准")
                        status += "\n" + NiuLoc.template(
                            "已自动切换到{1} · {2}",
                            switched,
                            result.autoSwitchReason ?: "传输失败",
                        )
                    }
                    if (keepAliveSend) {
                        status = "静止画面保活 · $status"
                    }
                    if (v21Photo && count == 1) {
                        val entryHint = (activeSession as? NiuBleMixedWriteSession)?.navigationEntryHint
                        status += "\n" + (entryHint ?: "首图回执完整，若未出图请检查仪表图片导航模式")
                    }
                    val baseInterval = options.intervalMs(result.chunks)
                    val effectiveInterval = if (options.adaptiveTransfer) {
                        adaptive.intervalMs(baseInterval, forceFull = refreshPending)
                    } else {
                        baseInterval
                    }
                    if (count == 1 || count % 10 == 0) {
                        val adaptiveNote = if (options.adaptiveTransfer) {
                            " · 自适应 Q${adaptive.quality} · 目标 ${adaptive.byteTargetForNextFrame()} 字节 · 退避 ${adaptive.backoffMs} ms"
                        } else {
                            ""
                        }
                        onLog("${status.replace('\n', ' ')} · 目标间隔 $effectiveInterval ms$adaptiveNote")
                    }
                    if (stopping) {
                        status = "已完成当前图片，按要求停止"
                        break
                    }
                    if (once) break
                    val delayMs = if (options.adaptiveTransfer) {
                        adaptive.remainingDelayMs(
                            baseInterval,
                            SystemClock.elapsedRealtime() - start,
                            forceFull = refreshPending,
                        )
                    } else {
                        options.remainingDelayMs(result.chunks, SystemClock.elapsedRealtime() - start)
                    }
                    if (delayMs > 250L) {
                        var remainingDelay = delayMs
                        while (remainingDelay > 0L && isActive && !stopping) {
                            val step = minOf(remainingDelay, 250L)
                            delay(step)
                            remainingDelay -= step
                            if (remainingDelay > 0L) updateBleNiuNavigationPrompt(activeSession)
                        }
                    } else {
                        delay(delayMs)
                    }
                    updateBleNiuNavigationPrompt(activeSession)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                status = "画面获取或传输异常，已停止"
            } finally {
                NiuBleFileTransfer.resetNxt2PhotoStream(activeSession)
                (activeSession as? NiuBleMixedWriteSession)?.endPlayCompatSession("连续投屏结束")
                streamToken?.let { NiuKqiCredentialVault.endPhotoStream(it) }
                if (!once) NiuBleTransferStatsStore.reset()
                reconnect?.cancel("连续发送结束")
                screen?.stop(context)
                capture.value = null
                sending = null
                runningSession = null
                carLifeStream?.value = false
                if (!once) independentStreamEnded?.invoke()
                stopping = false
                single = false
                refreshPending = false
                onLog("连续图片结束 · 已确认 $count 张 · ${status.replace('\n', ' ')}")
            }
        }
        sending = job
        job.start()
    }

    LaunchedEffect(sending != null) {
        onStreamActiveChanged?.invoke(sending != null)
    }
    DisposableEffect(Unit) {
        onDispose { onStreamActiveChanged?.invoke(false) }
    }
    LaunchedEffect(autoStopToken) {
        if (autoStopToken > 0 && sending != null) {
            stop("车辆已断开，自动停止")
        }
    }

    val autoStart = remember { NiuPhotoAutoStart() }
    var blockedStopPending by remember { mutableStateOf(false) }
    LaunchedEffect(sendBlocked, blockedMessage) {
        if (!sendBlocked) return@LaunchedEffect
        autoStart.reset()
        val message = blockedMessage ?: "请先确认蓝牙协议版本后再发送。"
        if (sending != null) {
            blockedStopPending = true
            stop("蓝牙协议版本需要确认")
        } else {
            blockedStopPending = false
            status = message
        }
    }
    LaunchedEffect(autoBinding, pictureReady, ready, sendBlocked, sending, carLifeStream?.value) {
        if (sendBlocked || screenOnly) return@LaunchedEffect
        val binding = autoBinding ?: return@LaunchedEffect
        if (!ready || currentFrame == null || carLifeStream == null) return@LaunchedEffect
        // Existing streams own their reconnects. Never request screen capture automatically.
        val busy = sending != null || pending != null || capture.value != null || carLifeStream.value
        if (sending != null) {
            if (!blockedStopPending) autoStart.claim(binding, pictureReady, busy)
            return@LaunchedEffect
        }
        if (!autoStart.claim(binding, pictureReady, busy)) return@LaunchedEffect
        val session = autoSession?.invoke(binding)
        if (session == null) {
            status = "车辆、预设或图片通道已变化，请重新连接仪表。"
            onLog("蓝牙投屏：未自动发送 · $status")
            return@LaunchedEffect
        }
        blockedStopPending = false
        onLog("蓝牙投屏：已授权且画面就绪，自动连续发送当前画面")
        start(session, null)
    }

    val consent = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val session = pending
        pending = null
        val data = result.data
        if (session != null && result.resultCode == Activity.RESULT_OK && data != null &&
            session === NiuAuthorizedIntegration.imageAvailability().session) {
            val source = NiuScreenCaptureService.start(context, data)
            if (source != null) start(session, source) else status = "无法启动屏幕共享"
        } else status = "未授权共享或车辆会话已变化"
    }
    DisposableEffect(owner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP && capture.value == null && carLifeStream?.value != true) {
                stop("页面进入后台")
            }
        }
        owner.lifecycle.addObserver(observer)
        onDispose {
            owner.lifecycle.removeObserver(observer)
            stop("离开发送页面")
        }
    }
    LaunchedEffect(ready) {
        if (!ready && sending != null) {
            val deferToReconnect = options.autoReconnect && carLifeStream?.value == true
            if (!deferToReconnect) stop("授权或图片通道失效")
        }
    }
    if (preview != null) {
        OutlinedButton(
            enabled = !sendBlocked && ready && pending == null && !single && !refreshPending &&
                (sending != null || (!screenOnly && pictureReady && currentFrame != null)),
            modifier = Modifier.fillMaxWidth(), onClick = {
                if (sendBlocked) return@OutlinedButton
                if (sending != null) {
                    refreshPending = true
                } else {
                    val live = NiuAuthorizedIntegration.imageAvailability()
                    if (live.available && live.session != null) start(live.session, null, once = true)
                    else status = live.reason
                }
            }) { Text(if (refreshPending) "等待刷新…" else "刷新画面") }
        preview()
        if (!ready && sending == null) return
    }
    Text(
        status, modifier = Modifier.fillMaxWidth(),
        minLines = 2, maxLines = if (sending != null) 2 else Int.MAX_VALUE,
        overflow = TextOverflow.Ellipsis,
    )
    if (sending != null) {
        OutlinedButton(enabled = !stopping, onClick = {
            stop("用户停止", allowNavigationExit = true)
        },
            modifier = Modifier.fillMaxWidth()) { Text(if (single) "停止发送" else "停止连续发送") }
    } else {
        if (!screenOnly) {
            OutlinedButton(enabled = !sendBlocked && ready && pending == null && currentFrame != null && (preview == null || pictureReady),
                modifier = Modifier.fillMaxWidth(), onClick = {
                    if (sendBlocked) return@OutlinedButton
                    val live = NiuAuthorizedIntegration.imageAvailability()
                    if (live.available && live.session != null) start(live.session, null) else status = live.reason
                }) {
                Text(when (independentMode) {
                    NiuWifiSourceMode.NAVIGATION -> "已停车，连续发送地图"
                    NiuWifiSourceMode.DASHBOARD -> "已停车，连续发送骑行仪表"
                    else -> "已停车，连续发送 CarLife 画面"
                })
            }
            if (independent) return
        }
        OutlinedButton(enabled = !sendBlocked && ready && pending == null, modifier = Modifier.fillMaxWidth(), onClick = {
            if (sendBlocked) return@OutlinedButton
            val live = NiuAuthorizedIntegration.imageAvailability()
            if (live.available && live.session != null) {
                pending = live.session
                try {
                    consent.launch(context.getSystemService(MediaProjectionManager::class.java).createScreenCaptureIntent())
                } catch (_: Exception) {
                    pending = null
                    status = "系统无法启动屏幕共享"
                }
            } else status = live.reason
        }) { Text("共享手机屏幕并连续发送…") }
    }
}
