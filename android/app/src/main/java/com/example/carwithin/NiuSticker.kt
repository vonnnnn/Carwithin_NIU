package com.example.carwithin

import android.content.Context
import android.graphics.*
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.util.AtomicFile
import java.io.*
import kotlin.math.*

/** A single private asset, replaced atomically only after extraction succeeds. */
internal object NiuStickerStore {
    private fun file(context: Context) = AtomicFile(File(context.noBackupFilesDir, "niu-frames.bin"))
    fun exists(context: Context) = file(context).baseFile.exists()
    @Synchronized fun delete(context: Context) = file(context).delete()

    @Synchronized fun load(context: Context): List<Bitmap> = runCatching {
        DataInputStream(file(context).openRead().buffered()).use { input ->
            val count = input.readInt()
            require(count in 1..50)
            List(count) {
                val data = ByteArray(input.readInt().also { require(it in 1..1048576) })
                input.readFully(data)
                requireNotNull(BitmapFactory.decodeByteArray(data, 0, data.size))
            }
        }
    }.getOrDefault(emptyList())

    private fun clean(src: Bitmap, green: Boolean): Bitmap {
        val factor = min(1f, 320f / max(src.width, src.height))
        val w = max(1, (src.width * factor).roundToInt())
        val h = max(1, (src.height * factor).roundToInt())
        val image = Bitmap.createScaledBitmap(src, w, h, true)
        val pixels = IntArray(w * h)
        image.getPixels(pixels, 0, w, 0, 0, w, h)
        if (green || pixels.none { Color.alpha(it) < 250 }) {
            for (i in pixels.indices) {
                val p = pixels[i]
                val excess = Color.green(p) - max(Color.red(p), Color.blue(p))
                if (excess > 24) pixels[i] = Color.argb((255 - (excess - 24) * 5).coerceAtLeast(0),
                    Color.red(p), Color.green(p) - excess, Color.blue(p))
            }
        }
        if (image !== src) image.recycle()
        src.recycle()
        return Bitmap.createBitmap(pixels, w, h, Bitmap.Config.ARGB_8888)
    }

    fun importMedia(context: Context, uri: Uri) {
        val resolver = context.contentResolver
        val frames = if (resolver.getType(uri)?.startsWith("video/") == true) {
            val video = MediaMetadataRetriever()
            try {
                video.setDataSource(context, uri)
                val duration = video.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
                require(duration in 1L..5000L) { "视频长度需在 5 秒内" }
                List(((duration + 99) / 100).toInt()) { i ->
                    val frame = if (android.os.Build.VERSION.SDK_INT >= 27)
                        video.getScaledFrameAtTime(i * 100000L, MediaMetadataRetriever.OPTION_CLOSEST, 320, 320)
                    else video.getFrameAtTime(i * 100000L, MediaMetadataRetriever.OPTION_CLOSEST)
                    clean(requireNotNull(frame), true)
                }
            } finally { video.release() }
        } else {
            val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            resolver.openInputStream(uri).use { BitmapFactory.decodeStream(it, null, options) }
            require(options.outMimeType == "image/png" && options.outWidth in 1..16384 && options.outHeight in 1..16384)
            options.inJustDecodeBounds = false
            while (max(options.outWidth, options.outHeight) / options.inSampleSize.coerceAtLeast(1) > 640)
                options.inSampleSize = options.inSampleSize.coerceAtLeast(1) * 2
            listOf(clean(requireNotNull(resolver.openInputStream(uri).use {
                BitmapFactory.decodeStream(it, null, options)
            }), false))
        }
        val crop = Rect()
        for (frame in frames) {
            require(frame.width == frames.first().width && frame.height == frames.first().height)
            val row = IntArray(frame.width)
            for (y in 0 until frame.height) {
                frame.getPixels(row, 0, row.size, 0, y, row.size, 1)
                val l = row.indexOfFirst { Color.alpha(it) > 12 }
                if (l >= 0) crop.union(l, y, row.indexOfLast { Color.alpha(it) > 12 } + 1, y + 1)
            }
        }
        require(!crop.isEmpty) { "图案没有可见内容" }
        synchronized(this) {
            val store = file(context)
            val out = store.startWrite()
            try {
                val writer = DataOutputStream(out.buffered())
                writer.writeInt(frames.size)
                for (frame in frames) {
                    val bytes = ByteArrayOutputStream()
                    val part = Bitmap.createBitmap(frame, crop.left, crop.top, crop.width(), crop.height())
                    check(part.compress(Bitmap.CompressFormat.PNG, 100, bytes))
                    writer.writeInt(bytes.size())
                    bytes.writeTo(writer)
                    if (part !== frame) part.recycle()
                    frame.recycle()
                }
                writer.flush()
                store.finishWrite(out)
            } catch (e: Throwable) {
                store.failWrite(out)
                throw e
            }
        }
    }
}

class NiuSticker(context: Context, private val options: NiuFrameOptions) {
    private val frames = if (options.sticker) NiuStickerStore.load(context) else emptyList()
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private var start = 0L
    private var last = -1000L
    fun draw(canvas: Canvas, w: Int, h: Int, now: Long): Boolean {
        if (frames.isEmpty()) return false
        if (now - last > 800L) start = now
        last = now
        val elapsed = now - start
        val image = frames[((elapsed / 100) % frames.size).toInt()]
        val scale = min(w, h) * options.size / 100f / max(image.width, image.height)
        val width = image.width * scale
        val height = image.height * scale
        val distance = elapsed / 1000f * options.speed * h / 480f
        fun bounce(limit: Float, speed: Float): Float {
            if (limit <= 0) return 0f
            return limit - abs((distance * speed + limit * 0.2f) % (2 * limit) - limit)
        }
        val x = bounce(w - width, 0.829f)
        val y = bounce(h - height, 0.559f)
        canvas.drawBitmap(image, null, RectF(x, y, x + width, y + height), paint)
        return true
    }
}
