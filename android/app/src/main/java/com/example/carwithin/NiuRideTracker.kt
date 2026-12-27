package com.example.carwithin

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Single foreground location subscription for the independent navigation/dashboard sources. */
internal object NiuRideTracker {
    private val main = Handler(Looper.getMainLooper())
    private val accumulator = NiuRideAccumulator()
    private val accumulatorLock = Any()
    private val _stats = MutableStateFlow(NiuRideStats())
    val stats = _stats.asStateFlow()
    private val _status = MutableStateFlow("尚未开启定位")
    val status = _status.asStateFlow()
    private val _heading = MutableStateFlow<Double?>(null)
    val heading = _heading.asStateFlow()
    private var manager: LocationManager? = null
    private var listener: LocationListener? = null
    private var appContext: Context? = null
    private var lastPoint: NiuGeoPoint? = null
    private var lastGpsFixAtMs = 0L
    @Volatile private var localPreviewRequested = false
    @Volatile private var projectionRequested = false
    private val requestLock = Any()

    /** Local foreground page preview hold; never stops a real independent projection's GPS. */
    fun setLocalPreview(context: Context, active: Boolean) {
        synchronized(requestLock) {
            localPreviewRequested = active
            syncRequestedLocked(context)
        }
    }

    /** Independent projection hold; stopping projection preserves an active local preview without resetting GPS. */
    fun setProjection(context: Context, active: Boolean) {
        synchronized(requestLock) {
            projectionRequested = active
            syncRequestedLocked(context)
        }
    }

    private fun syncRequestedLocked(context: Context) {
        val app = context.applicationContext
        when {
            (localPreviewRequested || projectionRequested) && hasPermission(app) -> start(app)
            !localPreviewRequested && !projectionRequested -> stop()
            !hasPermission(app) -> stop() // never keep GPS updates without permission
        }
    }
    private val ticker = object : Runnable {
        override fun run() {
            if (listener == null) return
            publish()
            main.postDelayed(this, 500L)
        }
    }

    fun hasPermission(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED ||
            context.checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED

    @SuppressLint("MissingPermission")
    fun start(context: Context): Boolean {
        val app = context.applicationContext
        if (!hasPermission(app)) {
            _status.value = "需要位置权限：请允许定位后再开始"
            return false
        }
        main.post {
            if (listener != null) return@post
            val lm = app.getSystemService(LocationManager::class.java)
            if (lm == null) {
                _status.value = "系统定位服务不可用"
                return@post
            }
            synchronized(accumulatorLock) {
                accumulator.reset()
                lastPoint = null
                lastGpsFixAtMs = 0L
            }
            _stats.value = NiuRideStats()
            _heading.value = null
            appContext = app
            manager = lm
            val next = object : LocationListener {
                override fun onLocationChanged(location: Location) = onFix(location)
                override fun onProviderDisabled(provider: String) {
                    if (listener === this) _status.value = "定位提供者已关闭：$provider"
                }
                override fun onProviderEnabled(provider: String) {
                    if (listener === this) _status.value = "定位已开启，等待有效定位…"
                }
                @Deprecated("Legacy callback")
                override fun onStatusChanged(provider: String?, status: Int, extras: android.os.Bundle?) {}
            }
            listener = next
            var requested = false
            for (provider in listOf(LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER)) {
                val enabled = runCatching { lm.isProviderEnabled(provider) }.getOrDefault(false)
                if (!enabled) continue
                runCatching { lm.getLastKnownLocation(provider) }.getOrNull()?.let { cached ->
                    synchronized(accumulatorLock) {
                        accumulator.seedMap(rawFix(cached), SystemClock.elapsedRealtime())
                    }
                }
                // GPS can often report faster than 1 Hz; ask for 500 ms to reduce dashboard speed lag,
                // while the network provider stays at a low-power 1 s cadence.
                val intervalMs = if (provider == LocationManager.GPS_PROVIDER) 500L else 1000L
                runCatching { lm.requestLocationUpdates(provider, intervalMs, 0f, next, Looper.getMainLooper()) }
                    .onSuccess { requested = true }
            }
            if (!requested) {
                _status.value = "GPS/网络定位未开启，请在系统设置中开启定位"
                unpublishOnly()
            } else {
                _status.value = "正在等待最近 5 秒内的有效定位…"
                publish()
                main.removeCallbacks(ticker)
                main.postDelayed(ticker, 500L)
            }
        }
        return true
    }

    private fun unpublishOnly() {
        listener?.let { old -> runCatching { manager?.removeUpdates(old) } }
        listener = null
        manager = null
        main.removeCallbacks(ticker)
    }

    private fun rawFix(location: Location): NiuRawFix {
        val elapsedMs = location.elapsedRealtimeNanos / 1_000_000L
        return NiuRawFix(
            latitude = location.latitude,
            longitude = location.longitude,
            accuracyMeters = if (location.hasAccuracy()) location.accuracy else Float.NaN,
            elapsedRealtimeMs = elapsedMs,
            speedMps = if (location.hasSpeed()) location.speed.toDouble() else null,
            bearingDeg = if (location.hasBearing()) location.bearing.toDouble() else null,
            hasSpeed = location.hasSpeed(),
        )
    }

    private fun onFix(location: Location) {
        if (listener == null || appContext?.let { hasPermission(it) } != true) return
        val now = SystemClock.elapsedRealtime()
        // Network fixes usually carry no speed and can overwrite the latest GPS fix, making the
        // dashboard speed drop to 0/jitter. Keep them only as a fallback when GPS is absent.
        if (location.provider != LocationManager.GPS_PROVIDER) {
            synchronized(accumulatorLock) {
                if (lastGpsFixAtMs != 0L && now - lastGpsFixAtMs in 0..NIU_FIX_MAX_AGE_MS) return
            }
        }
        val fix = rawFix(location)
        val elapsedMs = fix.elapsedRealtimeMs
        if (!niuFixIsValid(fix, now)) {
            val age = now - elapsedMs
            _status.value = when {
                location.hasAccuracy() && location.accuracy > NIU_FIX_MAX_ACCURACY_M ->
                    "定位精度不足（${location.accuracy.toInt()} m），等待更好的定位"
                age !in 0..NIU_FIX_MAX_AGE_MS -> "定位数据过旧或时间无效，等待新的有效定位"
                else -> "定位无效，等待新的有效定位"
            }
            publish()
            return
        }
        val point = NiuGeoPoint(fix.latitude, fix.longitude)
        val previous = lastPoint
        val result = synchronized(accumulatorLock) {
            val before = accumulator.snapshot(now).pointsTracked
            val accepted = accumulator.offer(fix, now)
            if (accepted.pointsTracked == before) return
            lastPoint = point
            if (location.provider == LocationManager.GPS_PROVIDER) lastGpsFixAtMs = now
            accepted
        }
        val bearing = fix.bearingDeg
        _heading.value = if (bearing != null && bearing.isFinite()) bearing
        else if (previous != null && niuDistanceMeters(previous, point) > 1.0) niuBearingDegrees(previous, point)
        else _heading.value
        _stats.value = result
        _status.value = "定位有效 · 精度 ${fix.accuracyMeters.toInt()} m"
    }

    private fun publish() {
        if (appContext?.let { hasPermission(it) } != true) {
            synchronized(accumulatorLock) { accumulator.reset() }
            lastPoint = null
            _stats.value = NiuRideStats()
            _heading.value = null
            _status.value = "定位权限已关闭"
            return
        }
        val snapshot = synchronized(accumulatorLock) { accumulator.snapshot(SystemClock.elapsedRealtime()) }
        _stats.value = snapshot
        if (!snapshot.hasRecentFix && listener != null) {
            _heading.value = null
            _status.value = if (snapshot.mapPosition != null) "上次定位 · 等待有效 GPS"
                else "等待最近 5 秒内的有效定位（精度 ≤ ${NIU_FIX_MAX_ACCURACY_M.toInt()} m）"
        }
    }

    fun currentValidPosition(): NiuGeoPoint? = _stats.value.position

    fun stop() {
        synchronized(requestLock) {
            localPreviewRequested = false
            projectionRequested = false
        }
        main.post {
            unpublishOnly()
            synchronized(accumulatorLock) {
                accumulator.reset()
                lastPoint = null
                lastGpsFixAtMs = 0L
            }
            _stats.value = NiuRideStats()
            _heading.value = null
            _status.value = "定位已停止"
            appContext = null
        }
    }
}
