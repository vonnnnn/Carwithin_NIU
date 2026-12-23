package com.example.carwithin

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.graphics.Rect
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.view.WindowManager
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicBoolean

/**
 * One MediaProjection consent -> one foreground mediaProjection service -> one virtual display.
 * Frames are held only in memory for the independent H.264 sender; nothing is recorded or stored.
 */
class NiuWifiProjectionService : Service() {
    companion object {
        private const val CHANNEL = "niu_wifi_projection"
        private const val NOTIFICATION_ID = 8704
        private const val ACTION_STOP = "com.example.carwithin.NIU_WIFI_PROJECTION_STOP"
        private val active = AtomicBoolean(false)
        private val lock = Any()
        private var latestTime = 0L
        private var latestBitmap: Bitmap? = null
        private var activeToken = 0L
        private var nextToken = 0L

        fun isActive(): Boolean = active.get()

        /** Returns the current service session token, or 0 when no projection is active. */
        fun activeToken(): Long = synchronized(lock) { if (active.get()) activeToken else 0L }

        fun isTokenActive(token: Long): Boolean = token != 0L && active.get() && synchronized(lock) { activeToken == token }

        fun start(context: Context, consent: Intent, targetWidth: Int, targetHeight: Int): Boolean {
            return runCatching {
                context.startForegroundService(
                    Intent(context, NiuWifiProjectionService::class.java)
                        .putExtra("consent", consent)
                        .putExtra("target_width", targetWidth)
                        .putExtra("target_height", targetHeight),
                )
                true
            }.getOrDefault(false)
        }

        fun stop(context: Context) {
            runCatching { context.stopService(Intent(context, NiuWifiProjectionService::class.java)) }
        }

        /** Draws the newest frame for this projection token under the swap/recycle lock. */
        fun withLatestFrame(token: Long, block: (Long, Bitmap) -> Unit): Boolean = synchronized(lock) {
            val bitmap = latestBitmap
            if (token == 0L || activeToken != token || bitmap == null || bitmap.isRecycled) false
            else {
                block(latestTime, bitmap)
                true
            }
        }

        private fun publishFrame(token: Long, time: Long, bitmap: Bitmap) {
            synchronized(lock) {
                if (!active.get() || activeToken != token) {
                    if (!bitmap.isRecycled) bitmap.recycle()
                    return
                }
                val old = latestBitmap
                latestBitmap = bitmap
                latestTime = time
                if (old != null && old !== bitmap && !old.isRecycled) old.recycle()
            }
        }

        private fun endSession(token: Long) = synchronized(lock) {
            if (token == 0L || token != activeToken) return@synchronized
            active.set(false)
            latestBitmap?.let { if (!it.isRecycled) it.recycle() }
            latestBitmap = null
            latestTime = 0L
            activeToken = 0L
        }
    }

    private var serviceToken = 0L
    private var display: VirtualDisplay? = null
    private val readers = NiuCaptureReaders<ImageReader> { input ->
        runCatching { input.setOnImageAvailableListener(null, null) }
        runCatching { input.close() }
    }
    private var projection: MediaProjection? = null
    private var captureHandler: Handler? = null
    private var hasContentBounds = false
    @Volatile private var readErrors = 0
    private var callback: MediaProjection.Callback? = null
    private var displayListener: DisplayManager.DisplayListener? = null
    private var captureWidth = 0
    private var captureHeight = 0
    private var lastPublished = 0L

    private val callbackHandler = Handler(Looper.getMainLooper())

    override fun onBind(intent: Intent?) = null

    @Suppress("DEPRECATION")
    private fun consentExtra(intent: Intent): Intent? =
        if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra("consent", Intent::class.java)
        else intent.getParcelableExtra("consent")

    private fun screenBounds(): Rect {
        val wm = getSystemService(WindowManager::class.java)
        if (Build.VERSION.SDK_INT >= 30 && wm != null) {
            val bounds = wm.maximumWindowMetrics.bounds
            if (bounds.width() > 0 && bounds.height() > 0) return bounds
        }
        val metrics = resources.displayMetrics
        return Rect(0, 0, metrics.widthPixels, metrics.heightPixels)
    }

    private fun captureSize(bounds: Rect) = niuCaptureSize(bounds.width(), bounds.height())

    @Suppress("DEPRECATION")
    private fun createReader(token: Long, w: Int, h: Int): ImageReader {
        val input = ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 2)
        input.setOnImageAvailableListener({ source ->
            if (!isTokenActive(token) || !readers.accepts(source)) return@setOnImageAvailableListener
            try {
                source.acquireLatestImage()?.use { image ->
                    val now = SystemClock.elapsedRealtime()
                    if (!isTokenActive(token) || now - lastPublished < 33L) return@use
                    val plane = image.planes[0]
                    if (image.width != w || image.height != h ||
                        plane.pixelStride != 4 || plane.rowStride < w * 4) return@use
                    val buffer = plane.buffer
                    val packed = ByteBuffer.allocate(w * h * 4)
                    for (row in 0 until h) {
                        buffer.limit(row * plane.rowStride + w * 4)
                        buffer.position(row * plane.rowStride)
                        packed.put(buffer)
                    }
                    packed.flip()
                    val bitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                    try {
                        bitmap.copyPixelsFromBuffer(packed)
                    } catch (e: Exception) {
                        bitmap.recycle()
                        throw e
                    }
                    if (lastPublished == 0L) {
                        NiuDiagnosticArchive.record("屏幕采集：收到首帧 $w×$h")
                    }
                    lastPublished = now
                    readErrors = 0
                    publishFrame(token, now, bitmap)
                }
            } catch (e: Exception) {
                if (!isTokenActive(token) || !readers.accepts(source)) return@setOnImageAvailableListener
                // A display change can invalidate an individual buffer. Never end a session for one bad frame.
                if (++readErrors == 1) NiuDiagnosticArchive.record("屏幕采集：跳过异常帧 ${e.javaClass.simpleName}")
                if (readErrors == 8) {
                    callbackHandler.post {
                        if (isTokenActive(token) && readers.accepts(source) && readErrors >= 8) {
                            NiuDiagnosticArchive.record("屏幕采集：连续读取失败，停止共享")
                            stopSelf()
                        }
                    }
                }
            }
        }, requireNotNull(captureHandler))
        return input
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            NiuDiagnosticArchive.record("屏幕采集：通知栏停止共享")
            endSession(serviceToken)
            stopSelf()
            return START_NOT_STICKY
        }
        if (intent == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (display != null || active.get()) {
            // Reject a duplicate consent request without tearing down the live projection.
            return START_NOT_STICKY
        }
        try {
            val consent = consentExtra(intent) ?: throw IllegalArgumentException("缺少录屏授权结果")
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(NotificationChannel(CHANNEL, NiuLoc.tr("小牛手机整屏发送"), NotificationManager.IMPORTANCE_LOW))
            val stop = PendingIntent.getService(
                this, 1,
                Intent(this, javaClass).setAction(ACTION_STOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val open = PendingIntent.getActivity(
                this, 0,
                Intent(this, MainActivity::class.java),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val notification: Notification = Notification.Builder(this, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_menu_camera)
                .setContentTitle(NiuLoc.tr("正在向小牛仪表发送手机整屏"))
                .setContentText(NiuLoc.tr("仅内存编码发送，不录音、不保存画面；点击停止"))
                .setContentIntent(open)
                .addAction(Notification.Action.Builder(null, NiuLoc.tr("停止"), stop).build())
                .setOngoing(true)
                .build()
            val token = synchronized(lock) {
                nextToken++
                activeToken = nextToken
                nextToken
            }
            serviceToken = token
            lastPublished = 0L
            active.set(true)
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
            } else startForeground(NOTIFICATION_ID, notification)

            val mp = requireNotNull(
                getSystemService(MediaProjectionManager::class.java).getMediaProjection(Activity.RESULT_OK, consent)
            )
            projection = mp
            val cb = object : MediaProjection.Callback() {
                override fun onCapturedContentResize(width: Int, height: Int) {
                    if (width <= 0 || height <= 0 || !isTokenActive(token)) return
                    hasContentBounds = true
                    scheduleResize(token, Rect(0, 0, width, height))
                }

                override fun onStop() {
                    if (!isTokenActive(token)) return
                    NiuDiagnosticArchive.record("屏幕采集：系统结束共享（MediaProjection.onStop）")
                    endSession(token)
                    stopSelf()
                }
            }
            callback = cb
            // Android 14+: register callback before creating the virtual display.
            mp.registerCallback(cb, callbackHandler)

            val source = captureSize(screenBounds())
            captureWidth = source.first
            captureHeight = source.second
            val thread = HandlerThread("NiuWifiProjection").apply { start() }
            captureHandler = Handler(thread.looper)
            val imageReader = createReader(token, captureWidth, captureHeight)
            readers.install(imageReader) {}
            display = requireNotNull(
                mp.createVirtualDisplay(
                    "NIU Wifi screen",
                    captureWidth, captureHeight,
                    resources.displayMetrics.densityDpi,
                    DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                    imageReader.surface,
                    null,
                    Handler(thread.looper),
                )
            )
            val dm = getSystemService(DisplayManager::class.java)
            val listener = object : DisplayManager.DisplayListener {
                override fun onDisplayAdded(displayId: Int) {}
                override fun onDisplayRemoved(displayId: Int) {}
                override fun onDisplayChanged(displayId: Int) {
                    if (displayId == android.view.Display.DEFAULT_DISPLAY && !hasContentBounds) {
                        scheduleResize(token, null)
                    }
                }
            }
            displayListener = listener
            dm?.registerDisplayListener(listener, callbackHandler)
        } catch (e: Exception) {
            NiuDiagnosticArchive.record("屏幕采集：启动失败 ${e.javaClass.simpleName}")
            stopSelf()
        }
        return START_NOT_STICKY
    }

    @Volatile private var pendingResize: Runnable? = null

    // Delay legacy bounds sampling until rotation has settled. A newer event supersedes retries.
    private fun scheduleResize(token: Long, bounds: Rect?) {
        if (!isTokenActive(token)) return
        val handler = captureHandler ?: return
        pendingResize?.let { handler.removeCallbacks(it) }
        val request = object : Runnable {
            private var retries = 0
            override fun run() {
                if (!isTokenActive(token) || pendingResize !== this) return
                try {
                    val current = bounds ?: screenBounds()
                    if (current.width() <= 0 || current.height() <= 0) return
                    resizeForRotation(token, captureSize(current))
                } catch (e: Exception) {
                    NiuDiagnosticArchive.record("屏幕采集：切换尺寸失败，保留原画面 ${e.javaClass.simpleName}")
                    if (retries++ < 2 && isTokenActive(token)) handler.postDelayed(this, 250)
                }
            }
        }
        pendingResize = request
        handler.postDelayed(request, 180L)
    }

    // Run on the image callback looper, so no Image is in use while its reader is retired.
    private fun resizeForRotation(token: Long, size: Pair<Int, Int>, repair: Boolean = false) {
        val currentDisplay = display ?: return
        if (!repair && size.first == captureWidth && size.second == captureHeight) return
        val dpi = resources.displayMetrics.densityDpi
        val previous = currentDisplay.surface
        val reader = createReader(token, size.first, size.second)
        readers.install(reader) { next ->
            try {
                // Avoid rendering the new orientation into the old surface.
                currentDisplay.surface = null
                currentDisplay.resize(size.first, size.second, dpi)
                currentDisplay.surface = next.surface
            } catch (e: Exception) {
                runCatching { currentDisplay.resize(captureWidth, captureHeight, dpi) }
                runCatching { currentDisplay.surface = previous }
                throw e
            }
        }
        captureWidth = size.first
        captureHeight = size.second
        lastPublished = 0L
        readErrors = 0
        NiuDiagnosticArchive.record("屏幕采集：已切换至 ${captureWidth}×$captureHeight，沿用本次共享")
        if (!repair) checkRotation(token, reader, size)
    }

    // Rebind once if two settled samples agree. A newer reader cancels this check.
    // Never crop a dark scene or request a second projection.
    private fun checkRotation(token: Long, reader: ImageReader, size: Pair<Int, Int>) {
        val handler = captureHandler ?: return
        fun problem(): String? {
            if (!isTokenActive(token) || !readers.accepts(reader)) return null
            if (lastPublished == 0L) return "未收到新帧"
            var tiny = false
            withLatestFrame(token) { _, frame ->
                tiny = niuTinyCapture(frame.width, frame.height) { x, y -> frame.getPixel(x, y) }
            }
            return if (tiny) "画面集中在中央小区域" else null
        }
        handler.postDelayed({
            val issue = problem() ?: return@postDelayed
            handler.postDelayed(recheck@{
                if (problem() != issue) return@recheck
                NiuDiagnosticArchive.record("屏幕采集：旋转后持续$issue，重新绑定一次采集画面")
                try {
                    resizeForRotation(token, size, repair = true)
                } catch (e: Exception) {
                    NiuDiagnosticArchive.record("屏幕采集：重新绑定失败 " + e.javaClass.simpleName)
                }
            }, 450L)
        }, 650L)
    }

    override fun onDestroy() {
        endSession(serviceToken)
        displayListener?.let { listener ->
            runCatching { getSystemService(DisplayManager::class.java)?.unregisterDisplayListener(listener) }
        }
        displayListener = null
        callback?.let { cb -> runCatching { projection?.unregisterCallback(cb) } }
        callback = null
        val mp = projection
        projection = null
        val handler = captureHandler
        val release = Runnable {
            runCatching { display?.release() }
            display = null
            readers.clear()
            runCatching { mp?.stop() }
        }
        if (handler == null || !handler.post(release)) release.run()
        handler?.looper?.quitSafely()
        serviceToken = 0L
        super.onDestroy()
    }
}

// Both axes must have broad dark margins. Ignore black frames and normal letterboxing.
internal inline fun niuTinyCapture(width: Int, height: Int, pixel: (Int, Int) -> Int): Boolean {
    if (width < 64 || height < 64) return false
    var visible = 0
    for (row in 0 until 48) {
        for (column in 0 until 48) {
            val rgb = pixel((2 * column + 1) * width / 96, (2 * row + 1) * height / 96)
            if ((rgb and 0x00f0f0f0) == 0) continue
            if (column !in 14..33 || row !in 14..33) return false
            visible++
        }
    }
    return visible >= 6
}

internal fun niuCaptureSize(width: Int, height: Int): Pair<Int, Int> {
    val scale = minOf(1f, 1280f / maxOf(width, height).coerceAtLeast(1))
    fun even(px: Int) = ((px * scale).toInt() + 1).and(-2).coerceAtLeast(2)
    return even(width) to even(height)
}

/** Single writer on the capture looper. A queued callback can outlive its reader. */
internal class NiuCaptureReaders<T : Any>(private val release: (T) -> Unit) {
    @Volatile private var current: T? = null

    fun accepts(reader: T) = current === reader

    fun install(next: T, attach: (T) -> Unit) {
        try {
            attach(next)
        } catch (e: Exception) {
            release(next)
            throw e
        }
        val old = current
        current = next
        old?.let(release)
    }

    fun clear() {
        val old = current
        current = null
        old?.let(release)
    }
}
