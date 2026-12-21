package com.example.carwithin

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.AtomicFile
import org.json.JSONObject
import java.io.File
import java.net.URI
import java.net.URL
import java.util.concurrent.Executors
import javax.net.ssl.HttpsURLConnection

internal data class NiuWidgetArt(val day: List<String> = emptyList(), val night: List<String> = emptyList()) {
    companion object {
        fun parse(data: JSONObject): NiuWidgetArt {
            fun links(suffix: String) = listOf("index_scooter_img", "list_scooter_img").mapNotNull { key ->
                val raw = data.optString(key + suffix).trim()
                runCatching {
                    val uri = URI(if (raw.startsWith("//")) "https:$raw" else raw)
                    val host = uri.host?.lowercase() ?: return@mapNotNull null
                    if (uri.scheme?.lowercase() !in listOf("https", "http") || uri.userInfo != null || uri.port != -1 ||
                        listOf("niu.com", "niucache.com", "niu.net").none { host == it || host.endsWith(".$it") }
                    ) return@mapNotNull null
                    "https:" + uri.rawSchemeSpecificPart
                }.getOrNull()
            }.distinct()
            return NiuWidgetArt(links(""), links("_dark"))
        }
    }
}

internal data class WidgetReading(val info: NiuKqiBatteryInfo, val time: Long) {
    fun fresh(now: Long) = now - time in 0 until LIFETIME
    companion object { const val LIFETIME = 900_000L }
}

// The cache only contains the current scooter's transparent artwork. Never save account
// identifiers, image URLs or video frames. Session generations reject late cloud responses.
internal object VehicleWidgetData {
    private val worker = Executors.newSingleThreadExecutor()
    private val downloader = Executors.newSingleThreadExecutor()
    @Volatile private var app: Context? = null
    @Volatile var reading: WidgetReading? = null
        private set
    fun install(context: Context) { app = context }

    private fun file(context: Context, dark: Boolean) =
        AtomicFile(File(context.noBackupFilesDir, if (dark) "vehicle-night.png" else "vehicle-day.png"))

    fun artwork(context: Context, dark: Boolean): Bitmap? {
        fun read(night: Boolean) = runCatching {
            file(context, night).openRead().use { BitmapFactory.decodeStream(it) }
        }.getOrNull()
        return if (dark) read(true) ?: read(false) else read(false)
    }

    fun clear() {
        val context = app ?: return
        reading = null
        worker.execute {
            file(context, false).delete()
            file(context, true).delete()
            CarLifeWidget.refresh(context)
        }
    }

    fun battery(value: NiuKqiBatteryInfo, generation: Long) {
        val context = app ?: return
        worker.execute {
            if (generation != NiuDashCloud.currentGeneration) return@execute
            reading = WidgetReading(value, System.currentTimeMillis())
            CarLifeWidget.refresh(context)
        }
    }

    fun refresh(session: NiuKqiCloudSession, sn: String) {
        val context = app ?: return
        val generation = NiuDashCloud.currentGeneration
        worker.execute {
            if (generation != NiuDashCloud.currentGeneration || !CarLifeWidget.installed(context)) return@execute
            if (System.currentTimeMillis() - (reading?.time ?: 0L) >= 300_000) NiuDashData.requestCloudRefresh()
            if (file(context, false).baseFile.exists()) return@execute
            // A slow CDN must not delay a vehicle change, logout or battery update.
            downloader.execute {
                if (generation == NiuDashCloud.currentGeneration && !file(context, false).baseFile.exists()) {
                    val links = NiuKqiCloud.widgetArt(session, sn)
                    cache(context, generation, links.day, false)
                    cache(context, generation, links.night, true)
                }
            }
        }
    }

    private fun cache(context: Context, generation: Long, links: List<String>, night: Boolean) {
        if (generation != NiuDashCloud.currentGeneration) return
        val image = links.firstNotNullOfOrNull { runCatching { download(it) }.getOrNull() } ?: return
        worker.execute {
            if (generation != NiuDashCloud.currentGeneration) return@execute
            val target = file(context, night && file(context, false).baseFile.exists())
            runCatching {
                val stream = target.startWrite()
                if (runCatching { image.compress(Bitmap.CompressFormat.PNG, 100, stream) }.getOrDefault(false))
                    target.finishWrite(stream) else target.failWrite(stream)
            }
            CarLifeWidget.refresh(context)
        }
    }

    private fun download(url: String): Bitmap? {
        val conn = URL(url).openConnection() as HttpsURLConnection
        val bytes = try {
            conn.instanceFollowRedirects = false
            conn.connectTimeout = 4500
            conn.readTimeout = 6000
            conn.useCaches = false
            val limit = 6 * 1024 * 1024
            if (conn.responseCode != 200 || conn.contentLength > limit) return null
            conn.inputStream.use { input ->
                val output = java.io.ByteArrayOutputStream()
                val buffer = ByteArray(8192)
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    if (n + output.size() > limit) return null
                    output.write(buffer, 0, n)
                }
                output.toByteArray()
            }
        } finally { conn.disconnect() }
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
        if (options.outWidth !in 1..8192 || options.outHeight !in 1..8192) return null
        options.inJustDecodeBounds = false
        options.inSampleSize = 1
        while (maxOf(options.outWidth, options.outHeight) / options.inSampleSize > 800) options.inSampleSize *= 2
        val img = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options) ?: return null
        val row = IntArray(img.width)
        var left = img.width
        var right = -1
        var top = img.height
        var bottom = -1
        for (y in 0 until img.height) {
            img.getPixels(row, 0, img.width, 0, y, img.width, 1)
            for (x in row.indices) if ((row[x] ushr 24) > 12) {
                left = minOf(left, x)
                right = maxOf(right, x)
                top = minOf(top, y)
                bottom = maxOf(bottom, y)
            }
        }
        if (right <= left || bottom <= top) return null
        return Bitmap.createBitmap(img, left, top, right - left + 1, bottom - top + 1)
    }
}
