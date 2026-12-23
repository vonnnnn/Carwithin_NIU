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
import java.io.ByteArrayOutputStream
import java.util.UUID
import java.util.concurrent.atomic.AtomicReference

/** One consent, one virtual display, one in-memory frame. */
class NiuScreenCaptureService : Service() {
    internal class Capture {
        val id = UUID.randomUUID().toString()
        val latest = AtomicReference<Pair<Long, ByteArray>?>(null)
        val active get() = current.get() === this

        fun stop(context: Context) {
            if (current.compareAndSet(this, null)) {
                latest.set(null)
                context.stopService(Intent(context, NiuScreenCaptureService::class.java))
            }
        }
    }

    companion object {
        private val current = AtomicReference<Capture?>(null)
        private const val CHANNEL = "niu_image_capture"
        internal fun start(context: Context, consent: Intent): Capture? {
            val capture = Capture()
            if (!current.compareAndSet(null, capture)) return null
            return try {
                context.startForegroundService(Intent(context, NiuScreenCaptureService::class.java)
                    .putExtra("id", capture.id).putExtra("consent", consent))
                capture
            } catch (_: Exception) {
                current.compareAndSet(capture, null)
                null
            }
        }
    }

    private var display: VirtualDisplay? = null
    private var reader: ImageReader? = null
    private var projection: MediaProjection? = null
    private var owner: Capture? = null
    private var thread: HandlerThread? = null
    private val callback = object : MediaProjection.Callback() {
        override fun onStop() { stopSelf() }
    }
    override fun onBind(intent: Intent?) = null

    @Suppress("DEPRECATION")
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val capture = current.get()
        if (intent?.action == "stop" && intent.getStringExtra("id") != capture?.id) {
            if (owner == null) stopSelf()
            return START_NOT_STICKY
        }
        if (capture == null || intent == null || intent.getStringExtra("id") != capture.id ||
            intent.action == "stop" || owner != null) {
            stopSelf()
            return START_NOT_STICKY
        }
        owner = capture
        try {
            val consent = requireNotNull(intent.getParcelableExtra<Intent>("consent"))
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(CHANNEL, NiuLoc.tr("蓝牙画面共享"), NotificationManager.IMPORTANCE_LOW))
            val stop = PendingIntent.getService(this, 0,
                Intent(this, javaClass).setAction("stop").putExtra("id", capture.id),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            val notification = Notification.Builder(this, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_menu_camera)
                .setContentTitle(NiuLoc.tr("正在向小牛仪表发送屏幕画面"))
                .setContentText(NiuLoc.tr("点击停止共享")).setContentIntent(stop).setOngoing(true).build()
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(8703, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
            } else startForeground(8703, notification)
            val mp = requireNotNull(getSystemService(MediaProjectionManager::class.java)
                .getMediaProjection(Activity.RESULT_OK, consent))
            projection = mp
            mp.registerCallback(callback, Handler(Looper.getMainLooper()))
            val metrics = resources.displayMetrics
            val size = if (Build.VERSION.SDK_INT >= 30) {
                getSystemService(android.view.WindowManager::class.java).maximumWindowMetrics.bounds
            } else Rect(0, 0, metrics.widthPixels, metrics.heightPixels)
            val scale = minOf(1f, 600f / minOf(size.width(), size.height()), 1600f / maxOf(size.width(), size.height()))
            val w = (size.width() * scale).toInt().coerceAtLeast(2)
            val h = (size.height() * scale).toInt().coerceAtLeast(2)
            val input = ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, 2)
            reader = input
            val worker = HandlerThread("NiuPhotoSource").also { thread = it; it.start() }
            var previous = 0L
            input.setOnImageAvailableListener({ source ->
                try {
                    source.acquireLatestImage()?.use { image ->
                        val now = SystemClock.elapsedRealtime()
                        if (!capture.active || now - previous < 250) return@use
                        previous = now
                        val plane = image.planes[0]
                        check(plane.pixelStride == 4 && plane.rowStride >= w * 4)
                        val buffer = plane.buffer
                        val packed = java.nio.ByteBuffer.allocate(w * h * 4)
                        for (row in 0 until h) {
                            buffer.limit(row * plane.rowStride + w * 4)
                            buffer.position(row * plane.rowStride)
                            packed.put(buffer)
                        }
                        packed.flip()
                        val bitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                        try {
                            bitmap.copyPixelsFromBuffer(packed)
                            val output = ByteArrayOutputStream()
                            check(bitmap.compress(Bitmap.CompressFormat.JPEG, 80, output))
                            if (capture.active) capture.latest.set(now to output.toByteArray())
                        } finally { bitmap.recycle() }
                    }
                } catch (_: Exception) {
                    if (capture.active) stopSelf()
                }
            }, Handler(worker.looper))
            display = requireNotNull(mp.createVirtualDisplay("NIU navigation", w, h, metrics.densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, input.surface, null, null))
        } catch (_: Exception) { stopSelf() }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        owner?.let { current.compareAndSet(it, null); it.latest.set(null) }
        display?.release()
        reader?.close()
        thread?.quitSafely()
        projection?.unregisterCallback(callback)
        projection?.stop()
        super.onDestroy()
    }
}
