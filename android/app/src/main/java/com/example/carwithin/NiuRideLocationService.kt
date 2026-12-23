package com.example.carwithin

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build

/** Foreground location service started only by an explicit user start with location permission. */
class NiuRideLocationService : Service() {
    companion object {
        private const val CHANNEL = "niu_ride_location"
        private const val NOTIFICATION_ID = 8705
        private const val ACTION_STOP = "com.example.carwithin.NIU_RIDE_LOCATION_STOP"
        @Volatile var stopRequest: (() -> Unit)? = null

        fun start(context: Context): Boolean {
            if (!NiuRideTracker.hasPermission(context)) return false
            return runCatching {
                context.startForegroundService(Intent(context, NiuRideLocationService::class.java))
                true
            }.getOrDefault(false)
        }

        fun stop(context: Context) {
            runCatching { context.stopService(Intent(context, NiuRideLocationService::class.java)) }
        }
    }

    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            runCatching { stopRequest?.invoke() }
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(NotificationChannel(CHANNEL, NiuLoc.tr("小牛骑行定位"), NotificationManager.IMPORTANCE_LOW))
            val stop = PendingIntent.getService(
                this, 2,
                Intent(this, javaClass).setAction(ACTION_STOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val open = PendingIntent.getActivity(
                this, 0,
                Intent(this, MainActivity::class.java),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val notification: Notification = Notification.Builder(this, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_menu_mylocation)
                .setContentTitle(NiuLoc.tr("小牛独立投屏正在使用定位"))
                .setContentText(NiuLoc.tr("骑行仪表或独立导航运行中；点击停止"))
                .setContentIntent(open)
                .addAction(Notification.Action.Builder(null, NiuLoc.tr("停止"), stop).build())
                .setOngoing(true)
                .build()
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION)
            } else startForeground(NOTIFICATION_ID, notification)
        } catch (_: Exception) {
            stopSelf()
        }
        return START_NOT_STICKY
    }
}
