package com.example.carwithin

import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.os.Bundle
import android.text.format.DateFormat
import android.view.View
import android.widget.RemoteViews
import java.util.Date

internal enum class WidgetSize {
    SMALL, WIDE, LARGE;

    companion object {
        fun forBounds(width: Int, height: Int) = when {
            width >= 215 && width > height * 1.35 -> WIDE
            width >= 205 && height >= 200 -> LARGE
            else -> SMALL
        }
    }
}

class CarLifeWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        refresh(context)
        VehicleWidgetData.install(context.applicationContext)
        val pending = goAsync()
        Thread {
            try {
                NiuKqiCredentialVault.install(context)
                NiuKqiCredentialVault.switchingLogin()?.let { VehicleWidgetData.refresh(it.first, it.second) }
            } finally { pending?.finish() }
        }.start()
    }

    override fun onAppWidgetOptionsChanged(context: Context, manager: AppWidgetManager, id: Int, options: Bundle) {
        refresh(context)
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == EXPIRE) refresh(context) else super.onReceive(context, intent)
    }

    override fun onDisabled(context: Context) {
        context.getSystemService(AlarmManager::class.java)?.cancel(expiry(context))
        preview = null
    }

    companion object {
        internal const val FROM_WIDGET = "com.example.carwithin.extra.WIDGET"
        private const val EXPIRE = "com.example.carwithin.widget.EXPIRE"
        private const val FLAGS = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        private const val PREVIEW_MS = 300_000L
        private var active = false
        private var ready = false
        private var capturedAt = 0L
        private var preview: Bitmap? = null

        private fun expiry(context: Context) = PendingIntent.getBroadcast(context, 0,
            Intent(context, CarLifeWidget::class.java).setAction(EXPIRE), FLAGS)

        internal fun installed(context: Context) = AppWidgetManager.getInstance(context)
            ?.getAppWidgetIds(ComponentName(context, CarLifeWidget::class.java))?.isNotEmpty() == true

        @Synchronized internal fun session(context: Context, running: Boolean, pictureReady: Boolean) {
            active = running
            ready = running && pictureReady
            if (!ready) preview = null
            refresh(context)
        }

        // Never persist frames or capture account screens. Only a widget-initiated session can supply a frame.
        @Synchronized internal fun display(context: Context, picture: Bitmap?) {
            preview = picture
            capturedAt = System.currentTimeMillis()
            refresh(context)
        }

        private fun ring(percent: Int): Bitmap {
            val bitmap = Bitmap.createBitmap(64, 64, Bitmap.Config.ARGB_8888)
            val canvas = Canvas(bitmap)
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = 0x55888888
                style = Paint.Style.STROKE
                strokeWidth = 11f
                strokeCap = Paint.Cap.ROUND
            }
            canvas.drawCircle(32f, 32f, 25f, paint)
            paint.color = if (percent <= 15) Color.rgb(245, 15, 36) else Color.rgb(32, 201, 91)
            canvas.drawArc(7f, 7f, 57f, 57f, -90f, percent * 3.6f, false, paint)
            return bitmap
        }

        private fun views(context: Context, size: WidgetSize, art: Bitmap?, reading: WidgetReading?, picture: Bitmap?): RemoteViews {
            val launch = Intent(context, CarLifeShortcutActivity::class.java)
                .setAction(CarLifeShortcut.START.id)
                .putExtra(FROM_WIDGET, true)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_MULTIPLE_TASK)
            val layout = if (size == WidgetSize.WIDE) R.layout.carlife_widget_wide else R.layout.carlife_widget
            val data = reading?.takeIf { !active && size != WidgetSize.SMALL }
            val percent = data?.info?.soc
            val text = when {
                ready -> NiuLoc.tr("投屏中")
                active -> NiuLoc.tr("连接中")
                else -> listOfNotNull(percent?.let { "$it%" }, data?.info?.rangeKm?.let { "$it km" }).joinToString("  ")
            }
            val clock = DateFormat.getTimeFormat(context)
            val time = when {
                picture != null -> NiuLoc.tr("预览 ") + clock.format(Date(capturedAt))
                data != null -> NiuLoc.tr("更新于 ") + clock.format(Date(data.time))
                else -> ""
            }
            return RemoteViews(context.packageName, layout).apply {
                setOnClickPendingIntent(R.id.widget_root, PendingIntent.getActivity(context, 0, launch, FLAGS))
                if (picture != null || art != null) setImageViewBitmap(R.id.widget_picture, picture ?: art)
                else setImageViewResource(R.id.widget_picture, R.drawable.widget_scooter)
                setViewVisibility(R.id.widget_details, if (text.isBlank()) View.GONE else View.VISIBLE)
                setViewVisibility(R.id.widget_ring, if (percent != null) View.VISIBLE else View.GONE)
                if (percent != null) setImageViewBitmap(R.id.widget_ring, ring(percent))
                setTextViewText(R.id.widget_status, text)
                setTextViewText(R.id.widget_time, time)
                setViewVisibility(R.id.widget_time, if (time.isBlank()) View.GONE else View.VISIBLE)
                setTextViewText(R.id.widget_action, NiuLoc.tr(if (active) "↗  返回 CarLife" else "▶  启动 CarLife"))
            }
        }

        @Synchronized internal fun refresh(context: Context) {
            val manager = AppWidgetManager.getInstance(context) ?: return
            val ids = manager.getAppWidgetIds(ComponentName(context, CarLifeWidget::class.java))
            if (ids.isEmpty()) return
            val now = System.currentTimeMillis()
            if (now - capturedAt !in 0 until PREVIEW_MS) preview = null
            val reading = VehicleWidgetData.reading?.takeIf { it.fresh(now) }
            val alarm = context.getSystemService(AlarmManager::class.java)
            val deadline = listOfNotNull(preview?.let { capturedAt + PREVIEW_MS },
                reading?.let { it.time + WidgetReading.LIFETIME }).minOrNull()
            if (deadline == null) alarm?.cancel(expiry(context))
            else alarm?.set(AlarmManager.RTC, deadline, expiry(context))
            val config = context.resources.configuration
            val dark = (config.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
            val art = if (preview == null) VehicleWidgetData.artwork(context, dark) else null
            for (id in ids) {
                val options = manager.getAppWidgetOptions(id)
                val landscape = config.orientation == Configuration.ORIENTATION_LANDSCAPE
                val width = options.getInt(if (landscape) AppWidgetManager.OPTION_APPWIDGET_MAX_WIDTH
                    else AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 280)
                val height = options.getInt(if (landscape) AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT
                    else AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT, 130)
                val size = WidgetSize.forBounds(width, height)
                runCatching { manager.updateAppWidget(id, views(context, size, art, reading, preview)) }
                    .onFailure { runCatching { manager.updateAppWidget(id, views(context, size, null, reading, null)) } }
            }
        }
    }
}
