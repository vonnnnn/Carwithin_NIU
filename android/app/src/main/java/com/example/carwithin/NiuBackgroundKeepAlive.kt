package com.example.carwithin

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Looper

internal const val NIU_BACKGROUND_KEEPALIVE_PREFS = "niu_background_keepalive"
internal const val NIU_BACKGROUND_KEEPALIVE_KEY = "enabled"
internal const val NIU_BACKGROUND_KEEPALIVE_DEFAULT = true
internal const val NIU_BACKGROUND_KEEPALIVE_RATIONALE_TITLE = "后台定位保活需要定位权限"
internal const val NIU_BACKGROUND_KEEPALIVE_RATIONALE =
    "所有车型默认开启后台定位保活，需先授权定位。可在「设置 → 后台与保活」关闭。投屏会话期间将复用现有前台服务通知和低精度定位监听保活；坐标读取后立即丢弃，不保存、不记录、不上传，也不改变独立地图/骑行仪表自己的定位订阅。可仅授予大致位置；拒绝或稍后撤销不影响普通投屏。"
internal const val NIU_BACKGROUND_KEEPALIVE_ACTIVE_NOTICE =
    "后台定位保活已开启：仅在投屏会话期间低精度保活，坐标立即丢弃，不保存或上传。"
internal const val NIU_BACKGROUND_KEEPALIVE_DENIED_NOTICE =
    "未授予定位权限，后台定位保活未开启；可在系统应用权限中允许定位后重试。"
internal const val NIU_BACKGROUND_KEEPALIVE_STOPPED_NOTICE =
    "后台定位保活已关闭并释放定位监听。"

internal object NiuBackgroundKeepAlivePrefs {
    fun enabled(context: Context): Boolean =
        context.getSharedPreferences(NIU_BACKGROUND_KEEPALIVE_PREFS, Context.MODE_PRIVATE)
            .getBoolean(NIU_BACKGROUND_KEEPALIVE_KEY, NIU_BACKGROUND_KEEPALIVE_DEFAULT)

    fun setEnabled(context: Context, enabled: Boolean) {
        context.getSharedPreferences(NIU_BACKGROUND_KEEPALIVE_PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(NIU_BACKGROUND_KEEPALIVE_KEY, enabled).apply()
    }
}

/**
 * Global default-on preference, active only during a projection session
 * with granted location permission. Not restricted to a NIU model, link mode or P2P.
 */
internal fun niuBackgroundKeepAliveAllowed(
    enabled: Boolean,
    hasPermission: Boolean,
    sessionActive: Boolean,
): Boolean = enabled && hasPermission && sessionActive

/** Retained compatibility overload for callers that still pass model identity; it is ignored. */
@Suppress("UNUSED_PARAMETER")
internal fun niuBackgroundKeepAliveAllowed(
    enabled: Boolean,
    hasPermission: Boolean,
    sessionActive: Boolean,
    modelUsesNiu: Boolean,
): Boolean = niuBackgroundKeepAliveAllowed(enabled, hasPermission, sessionActive)

/**
 * Low-power location listener used only as a user-requested keepalive while the existing
 * ProjectionService foreground notification is visible. Coordinates are read and discarded
 * immediately; nothing is persisted or uploaded. It never touches NiuRideTracker or the
 * independent map/dashboard navigation state, and stops on stop/disable/permission loss.
 */
internal class NiuBackgroundKeepAlive(
    context: Context,
    private val onPermissionLost: () -> Unit = {},
) {
    private val app = context.applicationContext
    private var manager: LocationManager? = null
    private var listener: LocationListener? = null

    val running: Boolean get() = listener != null

    fun start(): Boolean {
        if (listener != null) return true
        if (!NiuRideTracker.hasPermission(app)) return false
        val lm = app.getSystemService(LocationManager::class.java) ?: return false
        val next = object : LocationListener {
            override fun onLocationChanged(location: Location) {
                // Intentionally discarded: keepalive only, no coordinate storage or upload.
                if (!NiuRideTracker.hasPermission(app)) {
                    stop()
                    onPermissionLost()
                }
            }
            @Deprecated("Legacy callback")
            override fun onStatusChanged(provider: String?, status: Int, extras: android.os.Bundle?) {}
            override fun onProviderEnabled(provider: String) {}
            override fun onProviderDisabled(provider: String) {}
        }
        val providers = listOf(
            LocationManager.NETWORK_PROVIDER,
            LocationManager.GPS_PROVIDER,
            LocationManager.PASSIVE_PROVIDER,
        )
        for (provider in providers) {
            try {
                if (!lm.isProviderEnabled(provider)) continue
                lm.requestLocationUpdates(provider, 30_000L, 1_000f, next, Looper.getMainLooper())
                manager = lm
                listener = next
                return true
            } catch (_: SecurityException) {
                stop()
                return false
            } catch (_: Exception) {
                // Try the next available provider; if none works, keep only the foreground notification.
            }
        }
        return false
    }

    fun stop() {
        val current = listener
        listener = null
        val lm = manager
        manager = null
        if (current != null && lm != null) {
            runCatching { lm.removeUpdates(current) }
        }
    }
}
