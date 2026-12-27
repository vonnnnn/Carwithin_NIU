package com.example.carwithin

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Typeface
import android.os.SystemClock
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.util.Locale

private data class NiuStreamPreparedOutcome(
    val success: Boolean,
    val reason: String?,
    val jpeg: ByteArray?,
    val quality: Int?,
)

/**
 * Continuous local navigation-image test. Frames are captured, prepared and sent through
 * the existing local loopback only; nothing here opens a BLE session or claims vehicle ACK.
 * The live authorization gate is rendered separately and has no adapter by default.
 */
@Composable
internal fun NiuBleStreamDialog(
    settings: NiuBleSettings,
    detectedProtocolVersion: Int?,
    localProfileVersion: Int?,
    localCapability: NiuBleLocalCapability? = null,
    currentPreviewFrame: (() -> NiuBleFrame?)? = null,
    authorizedProvider: NiuStreamAuthorizedProvider? = null,
    onLog: (String) -> Unit = {},
    onLiveLog: (String) -> Unit = onLog,
    onDismiss: () -> Unit = {},
) {
    val now = { SystemClock.elapsedRealtime() }
    val engine = remember { NiuStreamEngine<ByteArray>(nowMillis = now) }
    val coordinator = remember(authorizedProvider) {
        NiuStreamCapabilityCoordinator(authorizedProvider, nowMillis = now)
    }
    val lifecycleOwner = LocalLifecycleOwner.current

    var source by remember { mutableStateOf(NiuStreamSource.SAMPLE) }
    var fps by remember { mutableStateOf(NiuStreamDefaultFps) }
    var running by remember { mutableStateOf(false) }
    var runToken by remember { mutableStateOf(0L) }
    var metrics by remember { mutableStateOf(engine.metrics()) }
    var previewImage by remember { mutableStateOf<ImageBitmap?>(null) }
    var lastStatus by remember {
        mutableStateOf("尚未开始。本地回环不会连接车辆，也不代表车辆确认。")
    }
    var failureLogged by remember { mutableStateOf(false) }

    var liveState by remember { mutableStateOf(coordinator.liveState()) }
    var liveSyncRunning by remember { mutableStateOf(false) }
    var liveSyncToken by remember { mutableStateOf(0L) }
    var liveSyncPhase by remember { mutableStateOf(coordinator.syncPhase) }
    var liveSyncDetail by remember { mutableStateOf(coordinator.syncDetail) }
    var liveElapsed by remember { mutableStateOf(0L) }

    var localScenario by remember { mutableStateOf(NiuStreamLocalSyncScenario.SUCCESS) }
    var localSyncRunning by remember { mutableStateOf(false) }
    var localSyncToken by remember { mutableStateOf(0L) }
    var localSyncPhase by remember { mutableStateOf(NiuStreamSyncPhase.IDLE) }
    var localElapsed by remember { mutableStateOf(0L) }

    val stopStream: (String?) -> Unit = { reason ->
        if (running || engine.isRunning) {
            engine.stop()
            running = false
            metrics = engine.metrics()
            lastStatus = reason ?: "已手动停止。"
            onLog(
                NiuLoc.tr("连续导航图片：停止 · ${reason ?: "手动"} · 采集 ${metrics.captured} · ") +
                    "成功 ${metrics.accepted} · 失败 ${metrics.failed} · 丢弃 ${metrics.dropped} · " +
                    NiuLoc.tr("用时 ${metrics.elapsedMillis / 1000.0} 秒"),
            )
        }
    }
    val dismiss = {
        stopStream("关闭页面")
        onDismiss()
    }
    val invalidateSyncs: (String) -> Unit = { reason ->
        coordinator.invalidate(reason)
        liveSyncRunning = false
        localSyncRunning = false
        if (localSyncPhase == NiuStreamSyncPhase.PENDING) {
            localSyncPhase = NiuStreamSyncPhase.INVALIDATED
        }
        liveSyncPhase = coordinator.syncPhase
        liveSyncDetail = coordinator.syncDetail
    }

    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) {
                stopStream("应用进入后台")
                invalidateSyncs("应用进入后台")
                previewImage = null
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
            engine.stop()
            invalidateSyncs("页面关闭")
            previewImage = null
        }
    }

    val startStream: () -> Unit = {
        if (!running) {
            if (source == NiuStreamSource.CURRENT_VIDEO && currentPreviewFrame == null) {
                lastStatus = "当前投屏画面不可用：没有 CarLife 输出回调；已拒绝启动，未使用样图替代。"
                onLog("连续导航图片：启动失败 · 当前投屏画面不可用")
            } else {
                engine.start()
                failureLogged = false
                metrics = engine.metrics()
                previewImage = null
                lastStatus = "本地回环运行中，等待首帧…"
                runToken++
                running = true
                onLog("连续导航图片：开始 · 本地回环 · ${source.title} · $fps FPS")
            }
        }
    }

    LaunchedEffect(runToken, running) {
        if (!running) return@LaunchedEffect
        val runGeneration = engine.currentGeneration
        val sourceAtStart = source
        val fpsAtStart = fps
        val runStartedAt = SystemClock.elapsedRealtime()
        val protocolVersion = niuBlePreviewVersion(
            settings,
            detectedProtocolVersion,
            localProfileVersion,
        ).version
        val interval = (1_000L / fpsAtStart).coerceAtLeast(100L)

        suspend fun process(start: NiuStreamRequest<ByteArray>) {
            var request: NiuStreamRequest<ByteArray>? = start
            while (request != null && engine.isActive(runGeneration)) {
                val current = request ?: break
                val outcome = withContext(Dispatchers.Default) {
                    runCatching {
                        niuBlePrepareAndLoopback(
                            raw = current.frame.payload,
                            settings = settings,
                            protocolVersion = protocolVersion,
                            isActive = { engine.isActive(runGeneration) },
                            fitEntireFrame = sourceAtStart == NiuStreamSource.CURRENT_VIDEO,
                        )
                    }.getOrElse {
                        NiuStreamPreparedOutcome(false, "本地准备或回环异常", null, null)
                    }
                }
                if (!engine.isActive(runGeneration)) break
                outcome.jpeg?.let { jpeg ->
                    val image = withContext(Dispatchers.Default) {
                        runCatching {
                            BitmapFactory.decodeByteArray(
                                jpeg,
                                0,
                                jpeg.size,
                                BitmapFactory.Options().apply { inSampleSize = 2 },
                            )?.asImageBitmap()
                        }.getOrNull()
                    }
                    withContext(Dispatchers.Main) {
                        if (engine.isActive(runGeneration)) previewImage = image
                    }
                }
                request = engine.complete(current, outcome.success)
                withContext(Dispatchers.Main) {
                    if (!engine.isActive(runGeneration)) return@withContext
                    metrics = engine.metrics()
                    lastStatus = if (outcome.success) {
                        NiuLoc.tr("本地回环成功 · 完整性一致") +
                            (outcome.quality?.let { " · Q$it" } ?: "")
                    } else {
                        "本地回环失败：${outcome.reason ?: "未知原因"}"
                    }
                    if (!outcome.success && !failureLogged) {
                        failureLogged = true
                        onLog("连续导航图片：本地回环失败 · ${outcome.reason ?: "未知原因"}")
                    }
                }
            }
        }

        coroutineScope {
            launch(Dispatchers.Default) {
                var sequence = 0L
                var missing = 0
                while (isActive && engine.isActive(runGeneration)) {
                    val raw = runCatching {
                        when (sourceAtStart) {
                            NiuStreamSource.SAMPLE -> {
                                sequence++
                                niuBleDynamicSampleJpeg(
                                    sequence = sequence,
                                    elapsedMillis = SystemClock.elapsedRealtime() - runStartedAt,
                                    quality = 92,
                                    width = settings.imageWidth,
                                    height = settings.imageHeight,
                                ).takeIf { it.isNotEmpty() }
                            }
                            NiuStreamSource.CURRENT_VIDEO ->
                                currentPreviewFrame?.invoke()?.let { frame ->
                                    // Only the offline loopback engine requires a file as input.
                                    ByteArrayOutputStream().use { out ->
                                        if (frame.bitmap.compress(Bitmap.CompressFormat.PNG, 100, out))
                                            out.toByteArray() else null
                                    }
                                }
                        }
                    }.getOrNull()
                    if (raw == null) {
                        missing++
                        if (missing >= 3) {
                            val reason = when (sourceAtStart) {
                                NiuStreamSource.SAMPLE -> "动态样图生成失败或读取异常，已停止。"
                                NiuStreamSource.CURRENT_VIDEO ->
                                    NiuLoc.tr("当前投屏画面不可用：未运行、尚未出帧或读取异常；") +
                                        NiuLoc.tr("已停止，未使用样图替代。")
                            }
                            withContext(Dispatchers.Main) {
                                if (engine.isActive(runGeneration)) stopStream(reason)
                            }
                            break
                        }
                    } else {
                        missing = 0
                        engine.offer(raw, runGeneration)?.let { request ->
                            launch(Dispatchers.Default) { process(request) }
                        }
                    }
                    delay(interval)
                }
            }
        }
    }

    val startLiveSync: () -> Unit = {
        if (coordinator.startSync()) {
            liveSyncRunning = true
            liveSyncToken++
            liveSyncPhase = coordinator.syncPhase
            liveSyncDetail = coordinator.syncDetail
            liveState = coordinator.liveState()
            liveElapsed = 0L
            onLiveLog("连续导航图片：实时速率同步请求已发出（第 ${coordinator.attemptToken} 次）")
        } else {
            liveSyncPhase = coordinator.syncPhase
            liveSyncDetail = coordinator.syncDetail
            liveState = coordinator.liveState()
            onLiveLog(
                "连续导航图片：实时速率同步未开始 · ${coordinator.liveState().text}" +
                    (coordinator.syncDetail?.let { " · $it" } ?: ""),
            )
        }
    }

    LaunchedEffect(authorizedProvider) {
        if (authorizedProvider == null) return@LaunchedEffect
        while (isActive) {
            liveState = coordinator.liveState()
            liveSyncPhase = coordinator.tick()
            liveSyncDetail = coordinator.syncDetail
            delay(250)
        }
    }

    LaunchedEffect(liveSyncToken, liveSyncRunning) {
        if (!liveSyncRunning) return@LaunchedEffect
        val startedAt = now()
        while (isActive && liveSyncRunning) {
            val phase = coordinator.tick()
            liveSyncPhase = phase
            liveSyncDetail = coordinator.syncDetail
            liveState = coordinator.liveState()
            liveElapsed = (now() - startedAt).coerceAtLeast(0L)
            if (phase != NiuStreamSyncPhase.PENDING) {
                liveSyncRunning = false
                onLiveLog(
                    "连续导航图片：实时速率同步结果 · ${phase.text}" +
                        (coordinator.syncDetail?.let { " · $it" } ?: ""),
                )
                break
            }
            delay(100)
        }
    }

    val startLocalSync: () -> Unit = {
        localSyncPhase = NiuStreamSyncPhase.PENDING
        localElapsed = 0L
        localSyncToken++
        localSyncRunning = true
        onLog("连续导航图片：本地同步演练开始 · ${localScenario.title}（不发送命令）")
    }

    LaunchedEffect(localSyncToken, localSyncRunning) {
        if (!localSyncRunning) return@LaunchedEffect
        val simulator = NiuStreamLocalSyncSimulator(localScenario)
        simulator.start(now())
        while (isActive && localSyncRunning) {
            val phase = simulator.tick(now())
            localSyncPhase = phase
            localElapsed = simulator.elapsedMillis(now())
            if (phase != NiuStreamSyncPhase.PENDING) {
                localSyncRunning = false
                onLog(
                    "连续导航图片：本地同步演练结果 · ${niuStreamLocalPhaseText(phase)}",
                )
                break
            }
            delay(100)
        }
    }

    val localPhaseText = niuStreamLocalPhaseText(localSyncPhase)
    val liveSyncAction = when (liveSyncPhase) {
        NiuStreamSyncPhase.FAILED,
        NiuStreamSyncPhase.TIMED_OUT,
        NiuStreamSyncPhase.INVALIDATED -> "重试速率同步"
        NiuStreamSyncPhase.PENDING -> "速率同步中…"
        NiuStreamSyncPhase.CONFIRMED -> "速率同步已确认"
        NiuStreamSyncPhase.IDLE -> "开始速率同步"
    }

    NiuSettingsScreen(
        onDismissRequest = dismiss,
        title = { Text("连续导航图片（本地回环）") },
        text = {
            Column(
                Modifier
                    .verticalScroll(rememberScrollState()),
            ) {
                Text(
                    NiuLoc.tr("持续采集、准备并传输导航 JPEG。当前仅在本地回环中验证完整链路；") +
                        NiuLoc.tr("本地成功不等于车辆 ACK，也不会写入任何蓝牙特征。"),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Spacer(Modifier.height(8.dp))
                Text("图片来源", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    NiuStreamSource.entries.forEach { option ->
                        FilterChip(
                            selected = source == option,
                            onClick = {
                                source = option
                                previewImage = null
                                lastStatus = "已切换图片来源，尚未开始。"
                            },
                            enabled = !running,
                            label = { Text(option.title) },
                        )
                    }
                }
                Text(
                    when (source) {
                        NiuStreamSource.SAMPLE -> "动态样图每帧移动标记并更新时间戳，不是复用同一份字节。"
                        NiuStreamSource.CURRENT_VIDEO ->
                            "仅读取当前 CarLife 输出画面，不截取其他应用，也不需要屏幕捕获权限。"
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                if (source == NiuStreamSource.CURRENT_VIDEO && currentPreviewFrame == null) {
                    Text(
                        "当前投屏画面不可用：未绑定 CarLife 输出。开始时会明确拒绝，不会替换为样图。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                    )
                }
                Spacer(Modifier.height(8.dp))
                Text("节奏", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    NiuStreamCadences.forEach { option ->
                        FilterChip(
                            selected = fps == option,
                            onClick = { fps = option },
                            enabled = !running,
                            label = { Text("$option FPS") },
                        )
                    }
                }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(onClick = startStream, enabled = !running) { Text("开始") }
                    OutlinedButton(onClick = { stopStream(null) }, enabled = running) { Text("停止") }
                    TextButton(
                        onClick = {
                            engine.resetMetrics()
                            metrics = engine.metrics()
                            lastStatus = "统计已重置。"
                        },
                        enabled = !running,
                    ) { Text("重置统计") }
                }
                Text(
                    if (running) "运行中 · 本地回环 · ${source.title} · $fps FPS" else "已停止",
                    style = MaterialTheme.typography.bodySmall,
                    fontWeight = FontWeight.SemiBold,
                )
                lastStatus.let {
                    Text(
                        it,
                        style = MaterialTheme.typography.bodySmall,
                        color = if (it.contains("失败") || it.contains("不可用")) {
                            MaterialTheme.colorScheme.error
                        } else {
                            MaterialTheme.colorScheme.onSurfaceVariant
                        },
                    )
                }
                Spacer(Modifier.height(8.dp))
                if (previewImage != null) {
                    Image(
                        bitmap = previewImage!!,
                        contentDescription = NiuLoc.tr("连续导航图片最新 JPEG 预览"),
                        modifier = Modifier
                            .fillMaxWidth()
                            .aspectRatio(settings.imageWidth.toFloat() / settings.imageHeight)
                            .clip(RoundedCornerShape(6.dp)),
                        contentScale = ContentScale.Fit,
                    )
                } else {
                    Text(
                        "尚无预览；开始后显示最新一帧 JPEG。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                Text(
                    NiuLoc.tr("图片设置：${settings.imageWidth}×${settings.imageHeight} · ") +
                        NiuLoc.tr("${settings.imageProfile.title} · MTU ${settings.mtu} · 版本 ${
                            niuBlePreviewVersion(
                                settings,
                                detectedProtocolVersion,
                                localProfileVersion,
                            ).version
                        }"),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Spacer(Modifier.height(8.dp))
                Text("指标（本地回环）", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                Text(
                    NiuLoc.tr("采集 ${metrics.captured} · 成功 ${metrics.accepted} · 失败 ${metrics.failed} · ") +
                        NiuLoc.tr("丢弃 ${metrics.dropped}"),
                    style = MaterialTheme.typography.bodyMedium,
                )
                Text(
                    NiuLoc.tr("完成成功率 ${metrics.successPercent}% · 平均完成延迟 ${metrics.meanLatencyMillis} ms · ") +
                        NiuLoc.tr("成功帧率 ${String.format(Locale.US, "%.2f", metrics.successfulFps)} FPS"),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text(
                    NiuLoc.tr("停止后指标冻结；下次开始自动清零。丢弃包含被更新帧替换的待处理帧，") +
                        NiuLoc.tr("以及停止时放弃的在途/待处理帧。"),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Spacer(Modifier.height(10.dp))
                HorizontalDivider()
                Spacer(Modifier.height(8.dp))
                Text(
                    "实时授权路径（与本地回环分离）",
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                )
                RawText(
                    NiuLoc.tr("状态：") + NiuLoc.tr(liveState.text),
                    style = MaterialTheme.typography.bodyMedium,
                    color = if (liveState == NiuStreamLiveState.READY) {
                        MaterialTheme.colorScheme.primary
                    } else {
                        MaterialTheme.colorScheme.error
                    },
                )
                Text(
                    NiuLoc.tr("本地能力提示：${localCapability?.title ?: "未保存，或当前连接的不是本地档案"} · ") +
                        NiuLoc.tr("仅提示，不代表车辆支持、授权或就绪。"),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                localCapability?.guidance?.let {
                    Text(
                        it,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                Text(
                    NiuLoc.tr("速率同步：${liveSyncPhase.text}") +
                        (liveSyncDetail?.let { " · $it" } ?: "") +
                        (if (liveSyncPhase == NiuStreamSyncPhase.PENDING) {
                            NiuLoc.tr(" · 已用 $liveElapsed ms")
                        } else {
                            ""
                        }),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(
                        onClick = startLiveSync,
                        enabled = authorizedProvider != null &&
                            liveSyncPhase != NiuStreamSyncPhase.PENDING &&
                            liveState == NiuStreamLiveState.RATE_NOT_READY,
                    ) {
                        Text(liveSyncAction)
                    }
                }
                if (authorizedProvider == null) {
                    Text(
                        "未绑定已授权适配器：实时路径不可用，不会开始真实发送。用户选择或本地测试不会授予车辆就绪。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                    )
                }
                Spacer(Modifier.height(8.dp))
                Text(
                    "本地同步演练（不连接车辆，不发送命令）",
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    NiuStreamLocalSyncScenario.entries.forEach { option ->
                        FilterChip(
                            selected = localScenario == option,
                            onClick = {
                                localScenario = option
                                localSyncPhase = NiuStreamSyncPhase.IDLE
                                localElapsed = 0L
                            },
                            enabled = !localSyncRunning,
                            label = { Text(option.title) },
                        )
                    }
                }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(
                        onClick = startLocalSync,
                        enabled = !localSyncRunning,
                    ) {
                        Text(
                            if (localSyncPhase == NiuStreamSyncPhase.IDLE) "开始本地演练"
                            else "重试本地演练",
                        )
                    }
                }
                Text(
                    NiuLoc.tr("演练状态：$localPhaseText · 已用 $localElapsed ms。") +
                        NiuLoc.tr("结果只影响本地显示，不会改变上方实时授权状态。"),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Spacer(Modifier.height(8.dp))
                Text(
                    "诊断日志只记录开始、停止、首次失败、超时和同步结果，不记录每帧、原始字节或设备标识。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        },
    )
}

private fun niuStreamLocalPhaseText(phase: NiuStreamSyncPhase): String = when (phase) {
    NiuStreamSyncPhase.IDLE -> "未开始"
    NiuStreamSyncPhase.PENDING -> "模拟等待中（本地）"
    NiuStreamSyncPhase.CONFIRMED -> "模拟成功（本地，非车辆确认）"
    NiuStreamSyncPhase.FAILED -> "模拟失败（本地）"
    NiuStreamSyncPhase.TIMED_OUT -> "模拟超时（本地）"
    NiuStreamSyncPhase.INVALIDATED -> "模拟已失效（本地）"
}

private fun niuBlePrepareAndLoopback(
    raw: ByteArray,
    settings: NiuBleSettings,
    protocolVersion: Int,
    isActive: () -> Boolean,
    fitEntireFrame: Boolean = false,
): NiuStreamPreparedOutcome {
    if (!isActive()) return NiuStreamPreparedOutcome(false, "已停止", null, null)
    return when (
        val prepared = niuBlePrepareNavigationImage(
            raw,
            settings,
            fitEntireFrame = fitEntireFrame,
        )
    ) {
        is NiuBleImagePreparation.Failed ->
            NiuStreamPreparedOutcome(false, prepared.reason, null, null)
        is NiuBleImagePreparation.Ready -> {
            val image = prepared.image
            if (!isActive()) {
                return NiuStreamPreparedOutcome(false, "已停止", image.jpeg, image.quality)
            }
            val loopback = NiuBleLocalLoopbackSession(
                mtu = settings.mtu,
                protocolVersion = protocolVersion,
                dropOneChunk = true,
            )
            val result = NiuBleFileTransfer.transfer(
                file = image.jpeg,
                settings = settings,
                session = loopback,
                verifyReassembled = {
                    loopback.assembledBytes()?.contentEquals(image.jpeg) == true
                },
                isCancelled = { !isActive() },
            )
            NiuStreamPreparedOutcome(
                success = result.success,
                reason = result.reason,
                jpeg = image.jpeg,
                quality = image.quality,
            )
        }
    }
}

/** Dynamic offline sample: the marker and timestamp change on every frame. */
private fun niuBleDynamicSampleJpeg(
    sequence: Long,
    elapsedMillis: Long,
    quality: Int,
    width: Int,
    height: Int,
): ByteArray {
    val safeWidth = width.coerceIn(64, 1024)
    val safeHeight = height.coerceIn(64, 1024)
    val bitmap = Bitmap.createBitmap(safeWidth, safeHeight, Bitmap.Config.ARGB_8888)
    try {
        val canvas = Canvas(bitmap)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        canvas.drawColor(Color.rgb(10, 16, 24))
        canvas.save()
        canvas.scale(
            safeWidth.toFloat() / NiuBleImageWidth,
            safeHeight.toFloat() / NiuBleImageHeight,
        )

        paint.style = Paint.Style.FILL
        paint.color = Color.rgb(20, 29, 39)
        for (row in 0 until 5) {
            for (column in 0 until 6) {
                val left = 18f + column * 56f
                val top = 68f + row * 32f
                canvas.drawRect(left, top, left + 42f, top + 20f, paint)
            }
        }
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = 10f
        paint.strokeCap = Paint.Cap.ROUND
        paint.color = Color.rgb(38, 52, 66)
        canvas.drawLine(0f, 92f, 345f, 92f, paint)
        canvas.drawLine(0f, 186f, 345f, 186f, paint)
        canvas.drawLine(84f, 56f, 84f, 255f, paint)
        canvas.drawLine(238f, 56f, 238f, 255f, paint)

        val route = Path().apply {
            moveTo(28f, 218f)
            lineTo(62f, 184f)
            lineTo(98f, 188f)
            lineTo(130f, 152f)
            lineTo(174f, 158f)
            lineTo(212f, 112f)
            lineTo(258f, 116f)
            lineTo(316f, 68f)
        }
        paint.strokeWidth = 11f
        paint.color = Color.rgb(18, 86, 116)
        canvas.drawPath(route, paint)
        paint.strokeWidth = 6f
        paint.color = Color.rgb(70, 210, 255)
        canvas.drawPath(route, paint)

        val points = listOf(
            28f to 218f, 62f to 184f, 98f to 188f, 130f to 152f,
            174f to 158f, 212f to 112f, 258f to 116f, 316f to 68f,
        )
        paint.style = Paint.Style.FILL
        paint.color = Color.rgb(80, 235, 140)
        canvas.drawCircle(28f, 218f, 8f, paint)
        paint.color = Color.rgb(255, 120, 100)
        canvas.drawCircle(316f, 68f, 8f, paint)
        val marker = pointAlong(points, (sequence % 100) / 99f)
        paint.color = Color.rgb(80, 235, 140)
        canvas.drawCircle(marker.first, marker.second, 10f, paint)
        paint.color = Color.WHITE
        canvas.drawCircle(marker.first, marker.second, 4f, paint)

        paint.color = Color.WHITE
        paint.textSize = 20f
        paint.typeface = Typeface.DEFAULT_BOLD
        canvas.drawText(NiuLoc.tr("连续导航样图"), 18f, 34f, paint)
        paint.typeface = Typeface.DEFAULT
        paint.textSize = 12f
        paint.color = Color.rgb(150, 178, 200)
        canvas.drawText(NiuLoc.tr("帧 $sequence · ${elapsedMillis} ms · 本地生成"), 18f, 52f, paint)
        paint.textSize = 13f
        paint.color = Color.rgb(90, 220, 255)
        canvas.drawText(NiuLoc.tr("$safeWidth × $safeHeight · 本地回环"), 18f, 244f, paint)
        canvas.restore()

        return ByteArrayOutputStream().use { output ->
            if (bitmap.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(1, 100), output)) {
                output.toByteArray()
            } else {
                byteArrayOf()
            }
        }
    } finally {
        bitmap.recycle()
    }
}

private fun pointAlong(
    points: List<Pair<Float, Float>>,
    fraction: Float,
): Pair<Float, Float> {
    if (points.size < 2) return points.firstOrNull() ?: (0f to 0f)
    val scaled = fraction.coerceIn(0f, 1f) * (points.size - 1)
    val index = scaled.toInt().coerceIn(0, points.size - 2)
    val offset = scaled - index
    val from = points[index]
    val to = points[index + 1]
    return (from.first + (to.first - from.first) * offset) to
        (from.second + (to.second - from.second) * offset)
}
