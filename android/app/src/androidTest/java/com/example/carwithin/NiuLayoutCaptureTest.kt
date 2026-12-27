package com.example.carwithin

import android.graphics.Bitmap
import android.graphics.Canvas
import androidx.test.platform.app.InstrumentationRegistry
import android.graphics.Color
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.SystemClock
import com.example.carwithin.vendor.media.H264Decoder
import java.io.File
import org.junit.Test

/** Device-only visual inspection. No live vehicle, GPS, or external map requests. */
class NiuLayoutCaptureTest {
    @Test
    fun singleTestCardsWrapAndEncodeTheSelectedArtwork() {
        val cards = NiuBleTestCard.entries
        check(cards.first() == NiuBleTestCard.BRAND)
        check(cards.first().adjacent(false) == NiuBleTestCard.RGB)
        check(cards.last().adjacent(true) == NiuBleTestCard.BRAND)
        check(cards.first().adjacent(true) == NiuBleTestCard.ROUTE)
        val resources = InstrumentationRegistry.getInstrumentation().targetContext.resources
        val settings = NiuBleSettings(imageProfile = NiuBleImageProfile.ADAPTIVE_NAVIGATION)
        val results = cards.map { card ->
            check(card.adjacent(true).adjacent(false) == card)
            val raw = resources.openRawResource(card.drawable).use { it.readBytes() }
            val result = niuBlePrepareNavigationImage(raw, settings, testCard = true)
            check(result is NiuBleImagePreparation.Ready) { result.toString() }
            val bytes = result.image.jpeg
            check(bytes.size in 1..settings.photoMaxBytes)
            val preview = android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
            check(preview.width == settings.imageWidth && preview.height == settings.imageHeight)
            if (card == NiuBleTestCard.RGB) {
                val y = preview.height / 2
                check(Color.red(preview.getPixel(preview.width / 6, y)) > 200)
                check(Color.green(preview.getPixel(preview.width / 2, y)) > 200)
                check(Color.blue(preview.getPixel(5 * preview.width / 6, y)) > 200)
            }
            preview.recycle()
            bytes.contentHashCode()
        }
        check(results.toSet().size == 3)
    }

    @Test
    fun bluetoothJpegKeepsAllEdgesAndOnlyStretchesOnHostAspectOverride() {
        val dir = File(InstrumentationRegistry.getInstrumentation().targetContext.filesDir, "margins").apply { mkdirs() }
        val settings = NiuBleSettings(imageProfile = NiuBleImageProfile.ADAPTIVE_NAVIGATION)
        for ((width, height) in listOf(736 to 544, 768 to 432, 432 to 768)) {
            val source = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            val paint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG)
            Canvas(source).apply {
                drawColor(Color.rgb(215, 230, 247))
                paint.color = Color.BLUE
                drawCircle(width / 2f, height / 2f, 96f, paint)
                for (x in listOf(0f, width - 64f)) {
                    for (y in listOf(0f, height - 64f)) {
                        paint.color = Color.RED
                        drawRect(x, y, x + 64, y + 64, paint)
                    }
                }
            }
            val raw = java.io.ByteArrayOutputStream().use {
                check(source.compress(Bitmap.CompressFormat.PNG, 100, it))
                it.toByteArray()
            }
            source.recycle()
            val result = niuBlePrepareNavigationImage(raw, settings, fitEntireFrame = true)
            check(result is NiuBleImagePreparation.Ready) { result.toString() }
            val bytes = result.image.jpeg
            check(bytes.size <= settings.photoMaxBytes)
            File(dir, "ble-$width.jpg").writeBytes(bytes)
            val jpeg = android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
            check(jpeg.width == 345 && jpeg.height == 255)
            val cx = jpeg.width / 2
            val cy = jpeg.height / 2
            for ((x, y) in listOf(cx to 0, cx to 254, 0 to cy, 344 to cy)) {
                check(Color.blue(jpeg.getPixel(x, y)) > 120) { "Black padding at $x,$y" }
            }
            fun blue(x: Int, y: Int) = Color.red(jpeg.getPixel(x, y)) < 90
            val dx = (0 until jpeg.width).count { blue(it, cy) }
            val dy = (0 until jpeg.height).count { blue(cx, it) }
            val scaleX = 345f / width
            val scaleY = 255f / height
            check(kotlin.math.abs(dx - 192 * scaleX) <= 2 && kotlin.math.abs(dy - 192 * scaleY) <= 2)
            if (width == 736) check(kotlin.math.abs(dx - dy) <= 2) { "Distorted circle $dx x $dy" }
            for (sx in listOf(-1, 1)) for (sy in listOf(-1, 1)) {
                val pixel = jpeg.getPixel(cx + sx * ((width / 2 - 32) * scaleX).toInt(),
                                          cy + sy * ((height / 2 - 32) * scaleY).toInt())
                check(Color.red(pixel) > 180 && Color.green(pixel) < 80)
            }
            jpeg.recycle()

            val noStretch = NiuPhotoOptions(stretchVideo = false, compensation = NiuAspectCompensation.NONE).applyTo(settings)
            val fit = niuBlePrepareNavigationImage(raw, noStretch, fitEntireFrame = true)
            check(fit is NiuBleImagePreparation.Ready)
            val fittedBytes = fit.image.jpeg
            for (model in NiuPhotoModel.entries) {
                val automatic = NiuPhotoOptions(model).applyTo(settings)
                if (automatic.imageWidth != 345 || automatic.imageHeight != 255) continue
                val corrected = niuBlePrepareNavigationImage(raw, automatic, fitEntireFrame = true)
                check(corrected is NiuBleImagePreparation.Ready)
                val reference = NiuPhotoOptions(model, stretchVideo = false,
                    compensation = NiuAspectCompensation.NONE).applyTo(settings)
                val expected = niuBlePrepareNavigationImage(raw, reference, fitEntireFrame = true)
                check(expected is NiuBleImagePreparation.Ready && corrected.image.jpeg.contentEquals(expected.image.jpeg))
            }
            if (width == 736) check(bytes.contentEquals(fittedBytes))
            File(dir, "ble-$width-fit.jpg").writeBytes(fittedBytes)
            val fitted = android.graphics.BitmapFactory.decodeByteArray(fittedBytes, 0, fittedBytes.size)
            val scale = minOf(scaleX, scaleY)
            val diameterX = (0 until fitted.width).count { Color.red(fitted.getPixel(it, cy)) < 90 }
            val diameterY = (0 until fitted.height).count { Color.red(fitted.getPixel(cx, it)) < 90 }
            check(kotlin.math.abs(diameterX - diameterY) <= 2 && diameterX > 50)
            for (sx in listOf(-1, 1)) for (sy in listOf(-1, 1)) {
                val pixel = fitted.getPixel(cx + sx * ((width / 2 - 32) * scale).toInt(),
                                            cy + sy * ((height / 2 - 32) * scale).toInt())
                check(Color.red(pixel) > 180 && Color.green(pixel) < 80)
            }
            for ((x, y) in listOf(cx to 0, cx to 254, 0 to cy, 344 to cy)) {
                check(Color.blue(fitted.getPixel(x, y)) > 120)
            }
            fitted.recycle()
        }
    }

    /** Use the production GL upload and a real AVC round-trip, including top/bottom orientation. */
    private fun verifyEncodedMargin(frame: Bitmap, output: File) {
        val w = frame.width
        val h = frame.height
        val result = java.util.concurrent.atomic.AtomicReference<Bitmap>()
        val error = java.util.concurrent.atomic.AtomicReference<String>()
        val decoder = H264Decoder(object : H264Decoder.Listener {
            override fun onDecoderReady(width: Int, height: Int) = Unit
            override fun onFrameRendered(totalFrames: Long, luminance: Int) = Unit
            override fun onDecoderError(message: String) { error.set(message) }
            override fun onBitmap(bitmap: Bitmap) {
                if (result.get() == null) result.set(bitmap.copy(Bitmap.Config.ARGB_8888, false))
            }
        }, w, h, 60)
        val encoder = MediaCodec.createEncoderByType("video/avc")
        try {
            val format = MediaFormat.createVideoFormat("video/avc", w, h).apply {
                setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                setInteger(MediaFormat.KEY_BIT_RATE, 6000000)
                setInteger(MediaFormat.KEY_FRAME_RATE, 60)
                setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            }
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            GpuEncoderSurface(encoder.createInputSurface(), w, h).use { gpu ->
                encoder.start()
                val info = MediaCodec.BufferInfo()
                val until = SystemClock.elapsedRealtime() + 6000
                var config = byteArrayOf()
                var pts = 0L
                while (result.get() == null && error.get() == null && SystemClock.elapsedRealtime() < until) {
                    gpu.submit(frame, pts, true)
                    pts += 16667L
                    var slot = encoder.dequeueOutputBuffer(info, 30000)
                    while (slot >= 0) {
                        val data = ByteArray(info.size)
                        encoder.getOutputBuffer(slot)!!.get(data)
                        encoder.releaseOutputBuffer(slot, false)
                        if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) config = data
                        else if (data.isNotEmpty()) {
                            val bytes = config + data
                            config = byteArrayOf()
                            decoder.feed(bytes, 0, bytes.size, info.presentationTimeUs, w, h)
                        }
                        slot = encoder.dequeueOutputBuffer(info, 0)
                    }
                }
            }
        } finally {
            decoder.release()
            encoder.release()
        }
        val decoded = checkNotNull(result.get()) { error.get() ?: "AVC round-trip timed out" }
        check(decoded.width == w && decoded.height == h)
        for (x in 8 until w step 32) {
            check(Color.green(decoded.getPixel(x, 39)) < 50)
            check(Color.green(decoded.getPixel(x, 40)) > 160)
        }
        output.outputStream().use { check(decoded.compress(Bitmap.CompressFormat.PNG, 100, it)) }
        decoded.recycle()
    }

    @Test fun phonePreviewFillsContentWithoutSenderMargins() {
        val runner = InstrumentationRegistry.getInstrumentation()
        runner.runOnMainSync {
            val context = runner.targetContext
            val view = NiuPreviewView(context).apply {
                mode = NiuWifiSourceMode.NAVIGATION
                frameWidth = 800
                frameHeight = 440
                mapDarkTheme = false
                layout(0, 0, 800, 440)
            }
            val preview = Bitmap.createBitmap(800, 440, Bitmap.Config.ARGB_8888)
            for (mode in listOf(NiuWifiSourceMode.NAVIGATION, NiuWifiSourceMode.DASHBOARD)) {
                view.mode = mode
                view.darkTheme = false
                preview.eraseColor(Color.BLACK)
                view.draw(Canvas(preview))
                for (y in listOf(0, 439)) {
                    for (x in listOf(0, 400, 799)) check(Color.green(preview.getPixel(x, y)) > 30)
                }
            }
            preview.recycle()
        }
    }

    @Test fun captureNavigationAndDashboard() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val dir = File(context.filesDir, "layouts").apply { mkdirs() }
        val point = NiuGeoPoint(30.543, 114.342)
        val stats = NiuRideStats(25.4, 12460.0, 1873000L, 5f, true, 200L, point, 180)
        val route = NiuRoute(
            listOf(NiuGeoPoint(30.541, 114.342), NiuGeoPoint(30.544, 114.342),
                NiuGeoPoint(30.544, 114.346), NiuGeoPoint(30.546, 114.346), NiuGeoPoint(30.547, 114.347)),
            listOf(NiuRouteStep("沿东湖路直行", 0.0, 334.0), NiuRouteStep("右转进入沿湖大道", 334.0, 718.0)),
            "武汉站", "骑行路线", "离线测试", NiuRideVehicleMode.ELECTRIC_BICYCLE, 1200,
        )
        val weather = NiuWeather("武昌区", "小雨", "12", "16", "8")
        val edgeDir = File(context.filesDir, "margins").apply { mkdirs() }
        val routes = listOf(route,
            NiuRoute(listOf(route.points.first(), NiuGeoPoint(30.541, 114.351), NiuGeoPoint(30.546, 114.351),
                route.points.last()), label = "B", mapLabel = "B", attribution = "", durationSeconds = 950),
            NiuRoute(listOf(route.points.first(), NiuGeoPoint(30.542, 114.336), NiuGeoPoint(30.547, 114.336),
                route.points.last()), label = "C", mapLabel = "C", attribution = "", durationSeconds = 1540))
        for (night in listOf(true, false)) for (w in listOf(480, 800)) {
            val h = if (w == 480) 192 else 400
            val image = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
            NiuNavRenderer.render(Canvas(image), w, h, route, stats, 0.0, "", darkTheme = night,
                routeAlternatives = routes, weather = weather)
            File(edgeDir, "routes-$w-$night.png").outputStream().use { image.compress(Bitmap.CompressFormat.PNG, 100, it) }
            image.recycle()
        }
        val corners = mutableListOf<Int>()
        for (zoom in -2..2) {
            val image = Bitmap.createBitmap(800, 400, Bitmap.Config.ARGB_8888)
            // Use a bend 42 m ahead so it stays inside the viewport even at 4x.
            val nearTurn = stats.copy(position = NiuGeoPoint(30.54362, 114.342))
            NiuNavRenderer.render(Canvas(image), 800, 400, route, nearTurn, 0.0, "",
                navigationActive = true, darkTheme = false, mapZoomStep = zoom)
            val core = niuNavPalette(false).routeCore
            corners.add((0 until 400).firstOrNull { (456..480).any { x -> image.getPixel(x, it) == core } } ?: -1)
            File(edgeDir, "zoom-$zoom.png").outputStream().use { image.compress(Bitmap.CompressFormat.PNG, 100, it) }
            image.recycle()
        }
        check(corners.last() > 0 && corners.zipWithNext().all { (a, b) -> a > b }) { "Zoom $corners" }
        // Feed a real navigation layout through the same JPEG path as a host video frame.
        for ((w, h) in listOf(736 to 544, 768 to 432)) {
            val nav = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
            NiuNavRenderer.render(Canvas(nav), w, h, route, stats, 0.0, "定位正常",
                NiuRideVehicleMode.ELECTRIC_BICYCLE, true, false, weather = weather)
            val raw = java.io.ByteArrayOutputStream().use {
                check(nav.compress(Bitmap.CompressFormat.PNG, 100, it))
                it.toByteArray()
            }
            nav.recycle()
            for (stretch in listOf(true, false)) {
                val settings = NiuPhotoOptions(stretchVideo = stretch, compensation = NiuAspectCompensation.NONE).applyTo(NiuBleSettings())
                val encoded = niuBlePrepareNavigationImage(raw, settings, fitEntireFrame = true)
                check(encoded is NiuBleImagePreparation.Ready)
                check(encoded.image.jpeg.size <= settings.photoMaxBytes)
                File(edgeDir, "nav-ble-$w-$stretch.jpg").writeBytes(encoded.image.jpeg)
            }
        }
        for (h in listOf(400, 480)) {
            val nx = Bitmap.createBitmap(800, h, Bitmap.Config.ARGB_8888)
            val nxCanvas = Canvas(nx)
            nxCanvas.drawColor(Color.BLACK)
            val area = OutputDisplayArea(top = 32)
            for (shift in listOf(0, NiuMapAppearancePrefs.defaultWeatherDownPx(InstrumentModel.NIU_OS_FIVE))) {
                area.drawInside(nxCanvas, 800, h) { cw, ch ->
                    NiuNavRenderer.render(nxCanvas, cw, ch, route, stats, 0.0, "定位正常",
                        NiuRideVehicleMode.ELECTRIC_BICYCLE, true, false, weather = weather,
                        weatherDownPx = shift, navigationEtaAnchor =
                            niuPlannedNavigationEtaAnchor(route, System.currentTimeMillis()))
                }
                File(edgeDir, "nx-$h-$shift.png").outputStream().use { nx.compress(Bitmap.CompressFormat.PNG, 100, it) }
            }
            area.drawInside(nxCanvas, 800, h) { cw, ch ->
                NiuNavRenderer.render(nxCanvas, cw, ch, route, stats, 0.0, "定位正常",
                    NiuRideVehicleMode.ELECTRIC_BICYCLE, true, false, weather = weather,
                    weatherDownPx = 96, showMapSpeed = false, navigationEtaAnchor =
                        niuPlannedNavigationEtaAnchor(route, System.currentTimeMillis()))
            }
            File(edgeDir, "nx-$h-no-speed.png").outputStream().use { nx.compress(Bitmap.CompressFormat.PNG, 100, it) }
            nx.recycle()
        }
        val frame = Bitmap.createBitmap(800, 480, Bitmap.Config.ARGB_8888)
        val surface = Canvas(frame)
        val defaultArea = niuDefaultDisplayArea(InstrumentModel.NIU_OS_FIVE, 800, 480)
        check(defaultArea.top == 32)
        for (area in listOf(OutputDisplayArea(), defaultArea, OutputDisplayArea(top = 40),
            OutputDisplayArea(left = 18, right = 24, top = 40, bottom = 12))) {
            val black = android.graphics.Color.BLACK
            surface.drawColor(black)
            area.drawInside(surface, 800, 480) { w, h ->
                NiuNavRenderer.render(surface, w, h, route, stats, 0.0, "定位正常",
                    NiuRideVehicleMode.ELECTRIC_BICYCLE, true, false, weather = weather,
                    etaAverageSpeedKmh = 24.2, navigationEtaAnchor =
                        niuPlannedNavigationEtaAnchor(route, System.currentTimeMillis()))
            }
            check(surface.saveCount == 1)
            val pixels = IntArray(800 * 480)
            frame.getPixels(pixels, 0, 800, 0, 0, 800, 480)
            for (y in 0 until 480) for (x in 0 until 800) {
                val outside = y < area.top || y >= 480 - area.bottom || x < area.left || x >= 800 - area.right
                if (outside) check(pixels[y * 800 + x] == black)
            }
            check(pixels[area.top * 800 + area.left] != black)
            check(pixels[(479 - area.bottom) * 800 + 799 - area.right] != black)
            if (area == OutputDisplayArea(top = 40)) {
                verifyEncodedMargin(frame, File(edgeDir, "decoded-40.png"))
            }
            File(edgeDir, "nav-" + area.encode().replace(',', '-') + ".png").outputStream().use {
                check(frame.compress(Bitmap.CompressFormat.PNG, 100, it))
            }
        }
        frame.recycle()
        val values = NiuDashValues(86, 108, 24.6, 12.3, 4.5, 21.0, true)
        for ((w,h) in niuStandardSizes) {
            for (night in listOf(false, true)) {
                for (kind in listOf("nav", "bms", "cloud")) {
                    val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                    val canvas = Canvas(bmp)
                    if (kind == "nav") {
                        NiuNavRenderer.render(canvas, w, h, route, stats, 0.0, "定位正常",
                            NiuRideVehicleMode.ELECTRIC_BICYCLE, true, night, weather = weather,
                            etaAverageSpeedKmh = 24.2, navigationEtaAnchor =
                                niuPlannedNavigationEtaAnchor(route, System.currentTimeMillis()))
                    } else {
                        val cloud = kind == "cloud"
                        NiuDashRenderer.render(canvas, w, h, stats,
                            NiuDashOptions(cloudSoc = cloud, cloudRange = cloud),
                            if (cloud) NiuDashValues(86, 108) else values,
                            weather, night, outputHeightHint = h.toFloat())
                    }
                    val theme = if (night) "night" else "day"
                    File(dir, "$w-x-$h-$kind-$theme.png").outputStream().use {
                        check(bmp.compress(Bitmap.CompressFormat.PNG, 100, it))
                    }
                    bmp.recycle()
                }
            }
        }
    }
}
