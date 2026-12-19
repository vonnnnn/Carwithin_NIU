package com.example.carwithin

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.SystemClock
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Independent NIU Wi-Fi H.264 sender. It never starts, waits for or shares state with CarLife.
 * One bounded frame in flight, MediaCodec Surface input, Annex-B IDR with SPS/PPS, periodic
 * keyframes and the existing NiuConnection transport/session lifecycle.
 */
internal class NiuIndependentSession(
    private val context: Context,
    private val route: P2pController.Route,
    private val model: InstrumentModel,
    private val settings: NiuSettings,
    private val mode: NiuWifiSourceMode,
    private val screenConsent: Intent?,
    initialArea: OutputDisplayArea,
    private val onState: (running: Boolean, connected: Boolean, status: String, detail: String) -> Unit,
    private val onLog: (String) -> Unit = {},
    private val gateNotice: String = "",
    private val phonePeers: NiuPhonePeers? = null,
    private val onPhoneConfirmed: (java.net.Inet4Address) -> Unit = {},
) {
    @Volatile private var displayArea = initialArea.bounded(settings.width, settings.height)

    fun updateDisplayArea(key: String, area: OutputDisplayArea) {
        if (key == niuDisplayAreaKey(model, settings)) {
            displayArea = area.bounded(settings.width, settings.height)
        }
    }

    private val running = AtomicBoolean(false)
    private val stopping = AtomicBoolean(false)
    private var worker: Thread? = null
    @Volatile private var connection: NiuConnection.Session? = null
    @Volatile private var lastStatus = ""

    fun start() {
        if (mode == NiuWifiSourceMode.CARLIFE) return
        if (!running.compareAndSet(false, true)) return
        worker = Thread({ runLoop() }, "NiuWifi-${mode.name}").also { it.start() }
    }

    fun stop() {
        if (!running.get()) return
        stopping.set(true)
        runCatching { connection?.cancel() }
        worker?.interrupt()
    }

    private fun state(connected: Boolean, status: String, detail: String = "") {
        if (status != lastStatus || detail.isNotEmpty()) {
            lastStatus = status
            onState(running.get(), connected, status, detail)
        }
    }

    private fun runLoop() {
        var finalStatus = "已停止"
        var finalDetail = ""
        var connected = false
        var codec: MediaCodec? = null
        var gpu: GpuEncoderSurface? = null
        var bitmap: Bitmap? = null
        var localConnection: NiuConnection.Session? = null
        var projectionThread: android.os.HandlerThread? = null
        var delayQueue: NiuFrameDelayQueue? = null
        try {
            if (mode == NiuWifiSourceMode.DASHBOARD) {
                NiuNavigationStore.restoreOpenMeteoWeatherConsent(context)
                NiuNavigationStore.setDashboardProjectionWeatherActive(true)
            } else if (mode == NiuWifiSourceMode.NAVIGATION) {
                NiuNavigationStore.restoreOpenMeteoWeatherConsent(context)
                NiuNavigationStore.restoreMapAppearance(context, model)
                NiuNavigationStore.setMapProjectionWeatherActive(true)
            }
            val width = settings.width.coerceAtLeast(16)
            val height = settings.height.coerceAtLeast(16)
            if (mode == NiuWifiSourceMode.SCREEN) {
                val consent = screenConsent ?: throw IllegalStateException("缺少系统录屏授权，请重新点击开始并同意录屏")
                state(false, "正在启动手机整屏共享…")
                if (!NiuWifiProjectionService.start(context, consent, width, height)) {
                    throw IllegalStateException("无法启动录屏前台服务，请检查权限或通知设置")
                }
            } else {
                if (!NiuRideTracker.hasPermission(context)) {
                    throw IllegalStateException("需要位置权限：请先允许定位后再开始")
                }
                state(false, "正在订阅真实 GPS 定位…")
                NiuRideTracker.setProjection(context, true)
                NiuRideLocationService.stopRequest = { stop() }
                NiuRideLocationService.start(context)
            }
            var fps = if (mode == NiuWifiSourceMode.SCREEN) {
                settings.effectiveFps().coerceIn(5, 30)
            } else 5
            var bitrate = settings.effectiveBitrate.coerceIn(500_000, 8_000_000)
            val options = settings.toStreamOptions()
            val adaptive = NiuPhoneHotspotAdaptivePolicy(
                options.phoneHotspotLowBitrateAdaptive(),
                fps,
                bitrate,
            )
            if (adaptive.enabled) {
                bitrate = adaptive.bitrate
                fps = adaptive.effectiveFps(fps)
            }
            val gopSeconds = options.keyframeSeconds()
            val staticAnimationConfigured = options.staticFlashSeconds() > 0 &&
                options.activeDelayMs() <= 0 &&
                (options.staticFlashStyle() == NiuStaticRefresh.STYLE_BREATHE ||
                    options.staticFlashStyle() == NiuStaticRefresh.STYLE_WATER)
            val longAnimationGop = options.encodingStrategy() && staticAnimationConfigured
            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
                setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
                setInteger(MediaFormat.KEY_FRAME_RATE, fps)
                setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, if (longAnimationGop) 60 else gopSeconds)
                setInteger(MediaFormat.KEY_PRIORITY, 0)
                setInteger(MediaFormat.KEY_LATENCY, 1)
                setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileHigh)
                if (android.os.Build.VERSION.SDK_INT >= 29) setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
                var level = StreamProfile.avcLevelForNiu(width, height, fps)
                if (options.separateParameterSets() && options.spsLevel() == 31 && level == 30) {
                    level = 31
                }
                val levelConstant = when (level) {
                    30 -> MediaCodecInfo.CodecProfileLevel.AVCLevel3
                    31 -> MediaCodecInfo.CodecProfileLevel.AVCLevel31
                    32 -> MediaCodecInfo.CodecProfileLevel.AVCLevel32
                    40 -> MediaCodecInfo.CodecProfileLevel.AVCLevel4
                    41 -> MediaCodecInfo.CodecProfileLevel.AVCLevel41
                    42 -> MediaCodecInfo.CodecProfileLevel.AVCLevel42
                    else -> 0
                }
                if (levelConstant != 0) setInteger(MediaFormat.KEY_LEVEL, levelConstant)
            }
            state(false, "正在初始化 Surface H.264 编码器…")
            val codecName = MediaCodecList(MediaCodecList.REGULAR_CODECS).findEncoderForFormat(format)
                ?: throw IllegalStateException("手机没有支持此配置的 Surface H.264 编码器")
            val encoder = MediaCodec.createByCodecName(codecName)
            codec = encoder
            try {
                encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                gpu = GpuEncoderSurface(encoder.createInputSurface(), width, height)
                encoder.start()
            } catch (failure: Exception) {
                runCatching { encoder.release() }
                codec = null
                throw IllegalStateException("Surface H.264 编码器初始化失败：${failure.message ?: failure.javaClass.simpleName}")
            }
            val profile = settings.toStreamProfile(model)
            val niuFormat = when {
                profile.isNiuTimestampCountdown -> NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN
                profile.isNiuNx2025 -> NiuProtocol.FORMAT_TIMESTAMP_OFFSET
                else -> NiuProtocol.FORMAT_COUNTDOWN
            }
            val conn = NiuConnection.Session(route, niuFormat, options,
                settings.connectionMode == NiuConnectionMode.DASHBOARD_WIFI)
            conn.setPhonePeers(phonePeers)
            localConnection = conn
            connection = conn
            conn.current().setReplyLogger { message ->
                if (message.isNotBlank()) runCatching { onLog(message) }
            }
            conn.current().setLinkObserver(object : NiuConnection.LinkObserver {
                override fun tcpConnectProgress(status: String, diagnostic: String) {
                    runCatching { onLog(diagnostic) }
                    state(false, status, diagnostic)
                }
            })
            conn.prepareNetwork()
            val frameBitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            bitmap = frameBitmap
            val canvas = Canvas(frameBitmap)
            var lastArea: OutputDisplayArea? = null
            val framePaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
            val info = MediaCodec.BufferInfo()
            val partial = ByteArrayOutputStream()
            var partialPts = -1L
            var partialKey = false
            var csd = ByteArray(0)
            var firstSent = false
            var framesSent = 0
            var inFlight = 0
            var lastEncoderActivity = 0L
            val began = SystemClock.elapsedRealtime()
            lastEncoderActivity = began
            var nextFrame = began
            var nextSync = began
            var nextNetworkCheck = began
            val beatMs = options.heartbeatIntervalMillis().coerceAtLeast(1000L)
            val beatEnabled = options.heartbeatEnabled()
            val idleBeatEnabled = options.idleHeartbeatEnabled()
            var nextBeat = Long.MAX_VALUE
            val gopMs = gopSeconds * 1000L
            val screenStart = began
            val videoCrop = if (mode == NiuWifiSourceMode.SCREEN) NiuScreenCrop(context) else null
            var projectionToken = 0L
            var waitLogged = false
            val codecStallMs = 5_000L
            delayQueue = if (options.activeDelayMs() > 0) NiuFrameDelayQueue(options.activeDelayMs()) else null
            val delayedQueue = delayQueue
            val protection = NiuFrameProtection(options.frames(), bitrate)
            val sticker = if (options.frames().sticker && options.staticFlashSeconds() > 0 &&
                options.activeDelayMs() == 0) NiuSticker(context, options.frames()) else null
            val staticRefresh = NiuStaticRefresh().also {
                it.configure(began, options.staticFlashSeconds(), options.staticFlashStyle(),
                    options.staticFlashGlow(), options.activeDelayMs())
            }
            val refreshAfterMotion = options.refreshAfterMotion() && options.activeDelayMs() <= 0
            var lastMotionAt = -1L
            var lastMotionRefreshAt = began - 1_000L
            var nextSampleAt = began
            val staticMotionDetector = if (staticRefresh.enabled() || refreshAfterMotion) {
                NiuMotionDetector()
            } else null
            val staticSamples = if (staticMotionDetector != null) {
                IntArray(NiuMotionDetector.COLUMNS * NiuMotionDetector.ROWS)
            } else null
            var staticPictureSeen = false

            fun requestSyncNow(nowMs: Long) {
                val params = android.os.Bundle()
                params.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0)
                runCatching { encoder.setParameters(params) }
                nextSync = nowMs + gopMs
            }

            fun deliverFrame(frame: ByteArray, key: Boolean, nowMs: Long) {
                val writeStartedNs = SystemClock.elapsedRealtimeNanos()
                if (!firstSent) {
                    if (!key) return
                    if (!conn.startWithFirstFrame(frame)) return
                    if (adaptive.enabled) adaptive.recordWrite(
                        (SystemClock.elapsedRealtimeNanos() - writeStartedNs) / 1e6,
                        conn.current().pendingOutputBytesForAdaptive(),
                        SystemClock.elapsedRealtime(),
                    )
                    firstSent = true
                    conn.connectedPhoneHost()?.let(onPhoneConfirmed)
                    connected = true
                    nextBeat = if (NiuIdleHeartbeatPolicy.periodicModeActive(beatEnabled, idleBeatEnabled)) {
                        nowMs + beatMs
                    } else Long.MAX_VALUE
                    framesSent++
                    state(true, "已连接小牛仪表，正在发送 H.264 画面（关键帧合并=" +
                        (if (options.keyframeMergeEnabled()) "开启" else "关闭") + "）",
                        "已发送 $framesSent 帧 · 首帧 IDR 含 SPS/PPS · 关键帧合并=" +
                            (if (options.keyframeMergeEnabled()) "开启" else "关闭") +
                            (if (gateNotice.isNotBlank()) " · $gateNotice" else ""))
                } else {
                    conn.current().send(frame)
                    if (adaptive.enabled) adaptive.recordWrite(
                        (SystemClock.elapsedRealtimeNanos() - writeStartedNs) / 1e6,
                        conn.current().pendingOutputBytesForAdaptive(),
                        SystemClock.elapsedRealtime(),
                    )
                    framesSent++
                }
            }

            fun drainDelayed(nowMs: Long) {
                val queue = delayedQueue ?: return
                val due = queue.drainDue(SystemClock.elapsedRealtimeNanos())
                for (frame in due) deliverFrame(frame.data, frame.keyframe, nowMs)
                if (queue.resyncRequested()) requestSyncNow(nowMs)
            }

            fun drainOutputs() {
                while (true) {
                    val output = encoder.dequeueOutputBuffer(info, 0)
                    if (output == MediaCodec.INFO_TRY_AGAIN_LATER) break
                    if (output == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        val actual = encoder.outputFormat
                        var nextCsd = ByteArray(0)
                        for (key in listOf("csd-0", "csd-1")) {
                            if (actual.containsKey(key)) {
                                val buffer = actual.getByteBuffer(key) ?: continue
                                nextCsd = Avc.join(nextCsd, Avc.annexB(Avc.bytes(buffer)))
                            }
                        }
                        csd = nextCsd
                        continue
                    }
                    if (output < 0) continue
                    var data: ByteArray?
                    try {
                        val buffer = encoder.getOutputBuffer(output)
                        data = if (buffer == null || info.size == 0) null else {
                            buffer.position(info.offset)
                            buffer.limit(info.offset + info.size)
                            Avc.bytes(buffer)
                        }
                    } finally {
                        encoder.releaseOutputBuffer(output, false)
                    }
                    if (data == null) continue
                    if ((info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                        csd = Avc.annexB(data)
                        continue
                    }
                    val keyFlag = (info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0
                    if (partial.size() > 0 && partialPts != info.presentationTimeUs) {
                        throw IllegalStateException("编码器分片 PTS 不一致")
                    }
                    partialPts = info.presentationTimeUs
                    partialKey = partialKey || keyFlag
                    partial.write(data, 0, data.size)
                    if ((info.flags and MediaCodec.BUFFER_FLAG_PARTIAL_FRAME) != 0) continue
                    inFlight = (inFlight - 1).coerceAtLeast(0)
                    lastEncoderActivity = SystemClock.elapsedRealtime()
                    var frame = Avc.annexB(partial.toByteArray())
                    partial.reset()
                    var key = partialKey || Avc.hasNal(frame, 5)
                    partialKey = false
                    if (key && (!Avc.hasNal(frame, 7) || !Avc.hasNal(frame, 8))) {
                        frame = if (options.keyframeMergeEnabled()) Avc.ensureParameterSets(frame, csd)
                        else Avc.join(csd, frame)
                    }
                    if (key && (!Avc.hasNal(frame, 7) || !Avc.hasNal(frame, 8))) {
                        throw IllegalStateException("关键帧缺少 SPS/PPS")
                    }
                    val outNow = SystemClock.elapsedRealtime()
                    val reference = protection.process(encoder, frame, outNow, inFlight == 0)
                    protection.diagnostic?.let(onLog)
                    if (reference != null && reference.isEmpty()) {
                        gpu!!.submit(frameBitmap, maxOf(info.presentationTimeUs + 1, (outNow - began) * 1000L), false)
                        inFlight++
                        continue
                    }
                    fun deliver(data: ByteArray, isKey: Boolean) {
                        if (delayedQueue != null) {
                            val add = delayedQueue.add(data, isKey, SystemClock.elapsedRealtimeNanos())
                            if (add != NiuFrameDelayQueue.AddResult.ACCEPTED) requestSyncNow(outNow)
                            drainDelayed(outNow)
                        } else {
                            deliverFrame(data, isKey, outNow)
                        }
                    }
                    if (reference != null) deliver(reference, Avc.hasNal(reference, 5))
                    deliver(frame, key)
                }
            }

            state(false, "正在准备可独立解码的首帧…", gateNotice)
            while (running.get() && !stopping.get()) {
                val now = SystemClock.elapsedRealtime()
                conn.current().checkHealth()
                if (now >= nextNetworkCheck) {
                    nextNetworkCheck = now + 1_000L
                    if (!routeStillAvailable()) {
                        throw IOException("小牛 Wi-Fi 网络已断开，已停止独立发送")
                    }
                }
                if (mode == NiuWifiSourceMode.SCREEN) {
                    if (projectionToken == 0L) projectionToken = NiuWifiProjectionService.activeToken()
                    if (projectionToken == 0L && now - screenStart > 1_500L) {
                        throw IllegalStateException("未能启动屏幕共享，请重新授权录屏")
                    }
                    if (projectionToken != 0L && !NiuWifiProjectionService.isTokenActive(projectionToken)) {
                        throw IllegalStateException("屏幕共享已结束，请重新授权录屏")
                    }
                }
                val loopAnimation = staticRefresh.update(now, true)
                val animationCadence = staticRefresh.suppressesPeriodicAutoRefresh()
                val animationPhaseDue = staticRefresh.animationPhaseDue(now)
                val staticPending = staticRefresh.hasPendingFrame()
                val animationFrameAllowed = !animationCadence || !loopAnimation || animationPhaseDue
                if ((staticPending || (now >= nextFrame && animationFrameAllowed)) && inFlight < 2 &&
                    protection.canSubmit(inFlight, now - lastEncoderActivity)) {
                    var ready = true
                    // Take one snapshot per frame, including any static effect. Never resize the encoder.
                    val area = displayArea
                    if (area != lastArea) {
                        if (lastArea != null) requestSyncNow(now)
                        lastArea = area
                        runCatching { onLog("独立投屏显示区域 " + width + "×" + height + " · 左右上下 px=" + area.encode()) }
                    }
                    canvas.drawColor(Color.BLACK)
                    area.drawInside(canvas, width, height) { contentWidth, contentHeight ->
                        when (mode) {
                            NiuWifiSourceMode.SCREEN -> {
                                val drew = if (projectionToken != 0L) NiuWifiProjectionService.withLatestFrame(projectionToken) { _, source ->
                                    val crop = videoCrop?.sourceRect(source, now)
                                    val rect = niuFitRect(crop?.width() ?: source.width, crop?.height() ?: source.height,
                                        contentWidth, contentHeight)
                                    canvas.drawBitmap(
                                        source, crop,
                                        RectF(rect[0], rect[1], rect[2], rect[3]),
                                        framePaint,
                                    )
                                } else false
                                if (!drew) {
                                    ready = false
                                    if (!waitLogged) {
                                        waitLogged = true
                                        state(false, "等待系统录屏画面…")
                                    }
                                    if (projectionToken != 0L && now - screenStart > 10_000L) {
                                        throw IOException("10 秒内未收到录屏画面，请重新授权录屏后重试")
                                    }
                                } else waitLogged = false
                            }
                            NiuWifiSourceMode.NAVIGATION -> {
                                val stats = NiuRideTracker.stats.value
                                NiuNavigationStore.onTrackerSample(context, stats, SystemClock.elapsedRealtime())
                                val nav = NiuNavigationStore.state.value
                                val mapDark = nav.mapAppearanceMode.isNight(niuSystemDark(context))
                                NiuNavRenderer.render(
                                    canvas, contentWidth, contentHeight,
                                    nav.route,
                                    stats,
                                    NiuRideTracker.heading.value,
                                    NiuRideTracker.status.value,
                                    nav.vehicleMode,
                                    nav.navigationActive,
                                    mapDark,
                                    routeAlternatives = nav.alternatives,
                                    weather = nav.weather,
                                    basemap = nav.basemap,
                                    etaAverageSpeedKmh = nav.navigationAverageSpeedKmh,
                                    navigationEtaAnchor = nav.navigationEtaAnchor,
                                    infoBoxTransparencyPercent = nav.mapInfoBoxTransparencyPercent,
                                    mapZoomStep = nav.mapZoomStep,
                                    showMapSpeed = nav.showMapSpeed,
                                    weatherDownPx = nav.weatherDownPx[model] ?: NiuMapAppearancePrefs.defaultWeatherDownPx(model),
                                    weatherLeftPx = nav.weatherLeftPx[model] ?: 0,
                                )
                            }
                            NiuWifiSourceMode.DASHBOARD -> {
                                val stats = NiuRideTracker.stats.value
                                NiuNavigationStore.onDashboardSample(context.applicationContext, stats, now)
                                val nav = NiuNavigationStore.state.value
                                val options = NiuDashPrefs.load(context)
                                val values = NiuDashData.read(context.applicationContext, stats, options)
                                NiuDashRenderer.render(
                                    canvas, contentWidth, contentHeight, stats, options, values,
                                    weather = if (nav.dashboardWeatherConsent) nav.dashboardWeather else null,
                                    systemDark = niuSystemDark(context),
                                    compensation = settings.aspectCompensation,
                                )
                            }
                            else -> ready = false
                        }
                    }
                    if (ready) {
                        val frameNow = SystemClock.elapsedRealtime()
                        var staticAnimation = false
                        if (staticMotionDetector != null && staticSamples != null && frameNow >= nextSampleAt) {
                            // Without static effects, limit bitmap reads to 10 Hz.
                            nextSampleAt = if (staticRefresh.enabled()) frameNow else frameNow + 100L
                            sampleNiuIndependentMotion(frameBitmap, width, height, staticSamples)
                            val changed = staticMotionDetector.observe(staticSamples)
                            if (!staticPictureSeen) {
                                staticPictureSeen = true
                                staticRefresh.noteFirstPicture(frameNow)
                            }
                            if (changed && refreshAfterMotion) lastMotionAt = frameNow
                            if (staticMotionDetector.resetsStillTimer()) staticRefresh.noteActivity(frameNow)
                        }
                        staticAnimation = staticRefresh.update(frameNow, true)
                        val staticEffect = staticRefresh.beginFrame(frameNow, staticAnimation)
                        if (staticEffect != NiuStaticRefresh.Effect.NONE) {
                            area.drawInside(canvas, width, height) { w, h ->
                                if (sticker?.draw(canvas, w, h, frameNow) != true)
                                    NiuStaticOverlay.draw(canvas, w, h, frameNow, staticEffect, staticRefresh.glowEnabled())
                            }
                        }
                        val staticKey = staticRefresh.isKeyframeRequested()
                        val periodicAllowed = !(options.encodingStrategy() && staticAnimation)
                        val settled = lastMotionAt >= 0 && FramePacing.niuMotionSettled(frameNow, lastMotionAt, lastMotionRefreshAt)
                        if (settled) {
                            lastMotionAt = -1L
                            lastMotionRefreshAt = frameNow
                        }
                        if (staticKey || settled || (periodicAllowed && now >= nextSync)) {
                            requestSyncNow(frameNow)
                            if (staticKey) staticRefresh.consumeKeyframeRequest()
                        }
                        val ptsUs = (now - began) * 1000L
                        gpu!!.submit(frameBitmap, ptsUs, true)
                        conn.current().noteSourceActivity()
                        inFlight++
                        lastEncoderActivity = now
                        val targetFps = adaptive.effectiveFps(fps)
                        nextFrame = now + 1000L / targetFps
                    }
                }
                drainOutputs()
                val afterDrain = SystemClock.elapsedRealtime()
                drainDelayed(afterDrain)
                if (inFlight > 0 && afterDrain - lastEncoderActivity > codecStallMs) {
                    throw IOException("H.264 编码器输出停顿超时，已停止发送并释放资源")
                }
                if (!stopping.get() && firstSent) {
                    if (NiuIdleHeartbeatPolicy.periodicHeartbeatDue(
                            firstSent, beatEnabled, idleBeatEnabled, nextBeat, afterDrain,
                        )
                    ) {
                        conn.current().heartbeat()
                        nextBeat = SystemClock.elapsedRealtime() + beatMs
                    } else if (NiuIdleHeartbeatPolicy.idleHeartbeatEligible(
                            firstSent, beatEnabled, idleBeatEnabled,
                        )
                    ) {
                        // NX direct compatibility uses the periodic branch above.
                        conn.current().heartbeatIfIdleDue()
                    }
                }
                if (!firstSent && now - began > 15_000L) {
                    throw IOException("15 秒内未生成可独立解码的首帧，已停止发送，请检查画面来源")
                }
                if (connected && !firstSent) connected = false
                if (firstSent && framesSent > 0) {
                    val elapsed = (SystemClock.elapsedRealtime() - began).coerceAtLeast(1L)
                    if (elapsed > 0 && framesSent % 10 == 0) {
                        val detail = "已发送 $framesSent 帧 · ${settings.width}×${settings.height} · ${fps} FPS" +
                            (if (gateNotice.isNotBlank()) " · $gateNotice" else "")
                        if (lastStatus != detail) {
                            lastStatus = detail
                            onState(true, true, "已连接小牛仪表，正在发送 H.264 画面（关键帧合并=" +
                                (if (options.keyframeMergeEnabled()) "开启" else "关闭") + "）", detail)
                        }
                    }
                }
                Thread.sleep(8L)
            }
            if (stopping.get()) {
                finalStatus = "已停止独立发送"
            } else {
                finalStatus = "已结束独立发送"
            }
        } catch (error: Exception) {
            val raw = error.message ?: error.javaClass.simpleName
            val startupFailed = localConnection?.current()?.startupConnectFailed() == true
            val reason = when {
                stopping.get() || !running.get() -> "已停止独立发送"
                startupFailed -> "独立发送启动失败：$raw 未自动重试，须检查热点与仪表投屏服务后手动重新启动独立源。"
                error is IOException -> "连接中断或发送失败：$raw。未自动重试，请检查仪表 Wi-Fi/热点、仪表 IP 与占用的其它投屏后手动重新启动独立源。"
                else -> "独立发送失败：$raw。未自动重试，须手动重新启动独立源。"
            }
            finalStatus = reason
            finalDetail = "未确认仪表已恢复；未自动重试，须手动重新启动"
        } finally {
            runCatching { delayQueue?.clear() }
            running.set(false)
            connection = null
            runCatching { localConnection?.cancel() }
            runCatching { localConnection?.close() }
            codec?.let { encoder ->
                runCatching { encoder.stop() }
                runCatching { encoder.release() }
            }
            runCatching { gpu?.close() }
            runCatching { bitmap?.recycle() }
            if (mode == NiuWifiSourceMode.SCREEN) {
                NiuWifiProjectionService.stop(context)
            } else {
                NiuRideLocationService.stopRequest = null
                NiuRideLocationService.stop(context)
                // Keep GPS/stats alive when the visible local preview still owns them.
                NiuRideTracker.setProjection(context, false)
            }
            NiuNavigationStore.onIndependentProjectionStopped()
            onState(false, false, finalStatus, finalDetail)
        }
    }

    private fun sampleNiuIndependentMotion(bitmap: Bitmap, width: Int, height: Int, samples: IntArray) {
        var index = 0
        for (row in 0 until NiuMotionDetector.ROWS) {
            val y = minOf(height - 1, (row.toLong() * height / NiuMotionDetector.ROWS).toInt())
            for (column in 0 until NiuMotionDetector.COLUMNS) {
                val x = minOf(width - 1, (column.toLong() * width / NiuMotionDetector.COLUMNS).toInt())
                samples[index++] = bitmap.getPixel(x, y)
            }
        }
    }

    /** Active route validation mirrors the legacy output check so lost Wi-Fi stops sending. */
    private fun routeStillAvailable(): Boolean {
        val network = route.network()
        if (network != null) {
            val cm = context.getSystemService(ConnectivityManager::class.java) ?: return false
            val caps = cm.getNetworkCapabilities(network) ?: return false
            if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                !caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) return false
            val link = cm.getLinkProperties(network) ?: return false
            return link.linkAddresses.any { it.address == route.local() }
        }
        return runCatching {
            val nic = NetworkInterface.getByName(route.iface()) ?: return@runCatching false
            nic.isUp && nic.interfaceAddresses.any { it.address == route.local() }
        }.getOrDefault(false)
    }
}
