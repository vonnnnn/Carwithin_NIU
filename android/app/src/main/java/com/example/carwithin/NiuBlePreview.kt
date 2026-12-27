package com.example.carwithin

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Rect
import android.graphics.Typeface
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream

/** Offline sample graphic rendered locally; it does not depend on Bluetooth or GPS. */
internal fun niuBleSampleRouteJpeg(
    quality: Int,
    width: Int = NiuBleImageWidth,
    height: Int = NiuBleImageHeight,
): ByteArray {
    val safeWidth = width.coerceIn(64, 1024)
    val safeHeight = height.coerceIn(64, 1024)
    val bitmap = Bitmap.createBitmap(safeWidth, safeHeight, Bitmap.Config.ARGB_8888)
    try {
        val canvas = Canvas(bitmap)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        canvas.drawColor(Color.rgb(12, 18, 26))
        canvas.save()
        canvas.scale(
            safeWidth.toFloat() / NiuBleImageWidth,
            safeHeight.toFloat() / NiuBleImageHeight,
        )

        paint.style = Paint.Style.FILL
        paint.color = Color.rgb(20, 29, 39)
        for (row in 0 until 5) {
            for (column in 0 until 6) {
                val left = 18f + column * 56f
                val top = 68f + row * 32f
                canvas.drawRect(left, top, left + 42f, top + 20f, paint)
            }
        }

        paint.style = Paint.Style.STROKE
        paint.strokeWidth = 10f
        paint.strokeCap = Paint.Cap.ROUND
        paint.color = Color.rgb(38, 52, 66)
        canvas.drawLine(0f, 92f, 345f, 92f, paint)
        canvas.drawLine(0f, 186f, 345f, 186f, paint)
        canvas.drawLine(84f, 56f, 84f, 255f, paint)
        canvas.drawLine(238f, 56f, 238f, 255f, paint)

        val route = Path().apply {
            moveTo(28f, 218f)
            lineTo(62f, 184f)
            lineTo(98f, 188f)
            lineTo(130f, 152f)
            lineTo(174f, 158f)
            lineTo(212f, 112f)
            lineTo(258f, 116f)
            lineTo(316f, 68f)
        }
        paint.strokeWidth = 11f
        paint.color = Color.rgb(18, 86, 116)
        canvas.drawPath(route, paint)
        paint.strokeWidth = 6f
        paint.color = Color.rgb(70, 210, 255)
        canvas.drawPath(route, paint)

        paint.style = Paint.Style.FILL
        val points = listOf(
            28f to 218f, 62f to 184f, 98f to 188f, 130f to 152f,
            174f to 158f, 212f to 112f, 258f to 116f, 316f to 68f,
        )
        for ((x, y) in points.drop(1).dropLast(1)) {
            paint.color = Color.rgb(12, 18, 26)
            canvas.drawCircle(x, y, 5f, paint)
            paint.color = Color.rgb(140, 235, 255)
            canvas.drawCircle(x, y, 3f, paint)
        }
        paint.color = Color.rgb(80, 235, 140)
        canvas.drawCircle(28f, 218f, 8f, paint)
        paint.color = Color.rgb(255, 120, 100)
        canvas.drawCircle(316f, 68f, 8f, paint)

        paint.color = Color.WHITE
        paint.textSize = 20f
        paint.typeface = Typeface.DEFAULT_BOLD
        canvas.drawText(NiuLoc.tr("示例导航路线"), 18f, 34f, paint)
        paint.typeface = Typeface.DEFAULT
        paint.textSize = 12f
        paint.color = Color.rgb(150, 178, 200)
        canvas.drawText(NiuLoc.tr("离线生成 · 未连接 · 未发送"), 18f, 52f, paint)
        paint.textSize = 13f
        paint.color = Color.rgb(90, 220, 255)
        canvas.drawText(NiuLoc.tr("$safeWidth × $safeHeight JPEG"), 18f, 244f, paint)
        canvas.restore()

        return ByteArrayOutputStream().use { output ->
            val ok = bitmap.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(1, 100), output)
            if (ok) output.toByteArray() else byteArrayOf()
        }
    } finally {
        bitmap.recycle()
    }
}

internal enum class NiuBleTestCard(val drawable: Int, val title: String) {
    BRAND(R.drawable.carwithin_test_brand, "品牌图"),
    ROUTE(R.drawable.carwithin_test_route, "模拟导航"),
    RGB(R.drawable.carwithin_test_rgb, "RGB 三色");

    fun adjacent(forward: Boolean): NiuBleTestCard {
        val cards = entries
        val delta = if (forward) 1 else -1
        return cards[(ordinal + delta + cards.size) % cards.size]
    }
}

/**
 * Navigation image: bounded decode, exact target size and JPEG quality for the saved profile.
 * Ordinary imported images center-crop to fill; CarLife frames with fitEntireFrame keep the
 * whole source. Only a host aspect override will require different horizontal/vertical scales.
 * Android-only; no network, GPS or vehicle access.
 */
internal data class NiuBlePreparedImage(
    val jpeg: ByteArray,
    val width: Int,
    val height: Int,
    val quality: Int,
    val sourceBytes: Int,
    val maxBytes: Int,
    val attempts: Int,
    val inspection: NiuBleJpegInspection,
    val formatNote: String? = null,
)

internal sealed interface NiuBleImagePreparation {
    data class Ready(val image: NiuBlePreparedImage) : NiuBleImagePreparation
    data class Failed(val reason: String) : NiuBleImagePreparation
}

/**
 * Validates the actual encoded bytes before they can reach a session. Malformed headers and
 * a header size that differs from the rendered target fail preparation; a standard-size
 * non-4:2:0 header gets one bounded lower-quality retry and otherwise stays visible but is
 * blocked by the preview preflight.
 */
private fun niuBleFinalizePreparedImage(
    jpeg: ByteArray,
    quality: Int,
    attempts: Int,
    targetWidth: Int,
    targetHeight: Int,
    sourceBytes: Int,
    maxBytes: Int,
    encode: (Int) -> ByteArray?,
): NiuBleImagePreparation {
    val initial = niuBleInspectJpeg(jpeg)
    if (!initial.valid) {
        return NiuBleImagePreparation.Failed("JPEG 头无法解析：${initial.error ?: "未知错误"}")
    }
    if (initial.width != targetWidth || initial.height != targetHeight) {
        return NiuBleImagePreparation.Failed(
            "JPEG 尺寸不符：文件 ${initial.width}×${initial.height}，设置 ${targetWidth}×$targetHeight",
        )
    }
    var finalJpeg = jpeg
    var finalQuality = quality
    var finalAttempts = attempts
    var finalInspection = initial
    var formatNote: String? = null
    if (initial.standardDimensions && !initial.standardCompatible) {
        val retry = niuBleRetryStandardJpeg(
            jpeg = jpeg,
            quality = quality,
            maxBytes = maxBytes,
            encode = encode,
        )
        finalAttempts += retry.attempts
        if (retry.adopted) {
            finalJpeg = retry.jpeg
            finalQuality = retry.quality
            finalInspection = retry.inspection
            formatNote = "Q${retry.quality} 得到 4:2:0（${jpeg.size}→${finalJpeg.size} 字节）"
        } else {
            formatNote = "Q${retry.retryQuality ?: "-"} 未得到 4:2:0，已保留原图"
        }
    }
    return NiuBleImagePreparation.Ready(
        NiuBlePreparedImage(
            jpeg = finalJpeg,
            width = targetWidth,
            height = targetHeight,
            quality = finalQuality,
            sourceBytes = sourceBytes,
            maxBytes = maxBytes,
            attempts = finalAttempts,
            inspection = finalInspection,
            formatNote = formatNote,
        ),
    )
}

internal fun niuBlePrepareNavigationImage(
    raw: ByteArray,
    settings: NiuBleSettings,
    subsequent: Boolean = false,
    testCard: Boolean = false,
    qualityOverride: Int? = null,
    previousHdQuality: Int? = null,
    fitEntireFrame: Boolean = false,
): NiuBleImagePreparation {
    if (raw.isEmpty()) return NiuBleImagePreparation.Failed("图片为空")
    if (raw.size > 32 * 1024 * 1024) return NiuBleImagePreparation.Failed("源文件超过 32 MiB")
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(raw, 0, raw.size, bounds)
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
        return NiuBleImagePreparation.Failed("不是可解码图片")
    }
    val targetWidth = settings.imageWidth.coerceIn(64, 1024)
    val targetHeight = settings.imageHeight.coerceIn(64, 1024)
    var sample = 1
    while (bounds.outWidth / (sample * 2) >= targetWidth &&
        bounds.outHeight / (sample * 2) >= targetHeight
    ) {
        sample *= 2
    }
    val decoded = BitmapFactory.decodeByteArray(
        raw, 0, raw.size,
        BitmapFactory.Options().apply {
            inSampleSize = sample
            inPreferredConfig = Bitmap.Config.ARGB_8888
        },
    ) ?: return NiuBleImagePreparation.Failed("图片解码失败")
    return try {
        niuBlePrepareNavigationImage(decoded, settings, subsequent, testCard, qualityOverride,
            previousHdQuality, fitEntireFrame, raw.size)
    } finally {
        decoded.recycle()
    }
}

/** Published snapshots belong to the producer and are never mutated or recycled by the encoder. */
internal data class NiuBleFrame(val serial: Long, val bitmap: Bitmap)

internal fun niuBlePrepareNavigationImage(
    decoded: Bitmap,
    settings: NiuBleSettings,
    subsequent: Boolean = false,
    testCard: Boolean = false,
    qualityOverride: Int? = null,
    previousHdQuality: Int? = null,
    fitEntireFrame: Boolean = false,
    sourceBytes: Int = decoded.byteCount,
): NiuBleImagePreparation {
    val targetWidth = settings.imageWidth.coerceIn(64, 1024)
    val targetHeight = settings.imageHeight.coerceIn(64, 1024)
    val output = Bitmap.createBitmap(targetWidth, targetHeight, Bitmap.Config.ARGB_8888)
    val aspect = settings.photoOptions?.compensation ?: NiuAspectCompensation.NONE
    try {
        if (testCard) {
            // Keep the full chart, including the corner marks, on custom display sizes.
            Canvas(output).drawBitmap(decoded, null, Rect(0, 0, targetWidth, targetHeight),
                Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG))
        } else if (fitEntireFrame && (aspect.enabled || settings.photoOptions?.stretchVideo == false) &&
            (aspect.hasEffect() || decoded.width * targetHeight != decoded.height * targetWidth)
        ) {
            val canvas = Canvas(output)
            val paint = Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG)
            // Downsample twice, then bilinearly enlarge only the backdrop. This keeps the
            // filler soft and cheap to encode without requiring RenderEffect / Android 12.
            val small = Bitmap.createScaledBitmap(decoded, 32, 32, true)
            val blur = Bitmap.createScaledBitmap(small, 8, 8, true)
            if (small !== decoded) small.recycle()
            canvas.drawBitmap(blur, null, Rect(0, 0, targetWidth, targetHeight), paint)
            blur.recycle()
            // FIT already cancels host stretch exactly. Apply only user trim on top of it.
            val bounds = niuAspectFitRect(decoded.width, decoded.height, targetWidth, targetHeight, aspect)
            val content = android.graphics.RectF(bounds[0], bounds[1], bounds[2], bounds[3])
            canvas.drawBitmap(decoded, null, content, paint)
        } else {
            val sourceRatio = decoded.width.toFloat() / decoded.height
            val targetRatio = targetWidth.toFloat() / targetHeight
            // CarLife normally supplies the exact dashboard aspect (736×544 → 345×255).
            // If a host forces another aspect, keep every edge and fill the JPEG anyway.
            val src = if (fitEntireFrame) {
                null
            } else if (sourceRatio > targetRatio) {
                val width = (decoded.height * targetRatio).toInt().coerceIn(1, decoded.width)
                val left = (decoded.width - width) / 2
                Rect(left, 0, left + width, decoded.height)
            } else {
                val height = (decoded.width / targetRatio).toInt().coerceIn(1, decoded.height)
                val top = (decoded.height - height) / 2
                Rect(0, top, decoded.width, top + height)
            }
            Canvas(output).drawBitmap(
                decoded,
                src,
                Rect(0, 0, targetWidth, targetHeight),
                Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG),
            )
        }
        if (settings.imageProfile == NiuBleImageProfile.ADAPTIVE_NAVIGATION) {
            val start = if (subsequent && qualityOverride != null) {
                qualityOverride.coerceIn(1, 100)
            } else {
                settings.photoOptions?.get(if (subsequent) NiuPhotoField.NEXT else NiuPhotoField.FIRST)
                    ?: NiuBleAdaptiveFirstQuality
            }
            if (settings.photoOptions?.hdNavigation == true) {
                NiuHdJpeg.prepare(output, sourceBytes, settings.photoMaxBytes, start,
                    previousHdQuality, qualityOverride != null)?.let { return it }
            }
            val sized = niuBleAdaptiveJpeg(
                maxBytes = settings.photoMaxBytes,
                startQuality = start,
            ) { quality ->
                ByteArrayOutputStream().use { stream ->
                    if (output.compress(Bitmap.CompressFormat.JPEG, quality, stream)) {
                        stream.toByteArray()
                    } else {
                        null
                    }
                }
            }
            val jpeg = sized.bytes
                ?: return NiuBleImagePreparation.Failed(sized.reason ?: "JPEG 编码失败")
            return niuBleFinalizePreparedImage(
                jpeg = jpeg,
                quality = sized.quality ?: NiuBleAdaptiveFirstQuality,
                attempts = sized.attempts,
                targetWidth = targetWidth,
                targetHeight = targetHeight,
                sourceBytes = sourceBytes,
                maxBytes = settings.photoMaxBytes,
                encode = { retryQuality ->
                    ByteArrayOutputStream().use { stream ->
                        if (output.compress(Bitmap.CompressFormat.JPEG, retryQuality, stream)) {
                            stream.toByteArray()
                        } else {
                            null
                        }
                    }
                },
            )
        }
        val quality = settings.subsequentQuality.coerceIn(1, 100)
        val jpeg = ByteArrayOutputStream().use { stream ->
            if (output.compress(Bitmap.CompressFormat.JPEG, quality, stream)) stream.toByteArray()
            else null
        } ?: return NiuBleImagePreparation.Failed("JPEG 编码失败")
        return niuBleFinalizePreparedImage(
            jpeg = jpeg,
            quality = quality,
            attempts = 1,
            targetWidth = targetWidth,
            targetHeight = targetHeight,
            sourceBytes = sourceBytes,
            maxBytes = 0,
            encode = { retryQuality ->
                ByteArrayOutputStream().use { stream ->
                    if (output.compress(Bitmap.CompressFormat.JPEG, retryQuality, stream)) {
                        stream.toByteArray()
                    } else {
                        null
                    }
                }
            },
        )
    } finally {
        output.recycle()
    }
}

/**
 * Adaptive sample route JPEG for the new profile. It reuses the same drawing and runs the
 * injected-size search so offline simulation and real sending share the sizing contract.
 */
internal fun niuBleAdaptiveSampleRouteJpeg(
    startQuality: Int,
    width: Int = NiuBleImageWidth,
    height: Int = NiuBleImageHeight,
    maxBytes: Int = NiuBleAdaptiveMaxImageBytes,
): NiuBleAdaptiveJpegResult = niuBleAdaptiveJpeg(startQuality = startQuality, maxBytes = maxBytes) { quality ->
    niuBleSampleRouteJpeg(quality, width, height)
}

private fun niuBleRetrySampleJpeg(
    result: NiuBleAdaptiveJpegResult,
    width: Int,
    height: Int,
    maxBytes: Int,
): NiuBleJpegRetryResult? {
    val bytes = result.bytes ?: return null
    val quality = result.quality ?: return null
    return niuBleRetryStandardJpeg(bytes, quality, maxBytes) { retryQuality ->
        niuBleSampleRouteJpeg(retryQuality, width, height)
    }
}

@Composable
internal fun NiuBleImagePreviewDialog(
    settings: NiuBleSettings,
    detectedProtocolVersion: Int?,
    localProfileVersion: Int?,
    liveState: NiuLiveAuthorizationState,
    diagnostics: NiuBleDiagnosticLog,
    onLiveLog: (String) -> Unit,
    observedMtu: Int?,
    onLog: (String) -> Unit = {},
    onConfirmed: (ByteArray) -> Unit = {},
    singleTest: Boolean = false,
    preparationStatus: String? = null,
    testConnectionValid: () -> Boolean = { false },
    onDismiss: () -> Unit,
) {
    val adaptive = settings.imageProfile == NiuBleImageProfile.ADAPTIVE_NAVIGATION
    val firstQuality = if (adaptive && settings.photoOptions == null) NiuBleAdaptiveFirstQuality else settings.firstQuality
    val subsequentQuality = if (adaptive && settings.photoOptions == null) NiuBleAdaptiveSubsequentQuality else settings.subsequentQuality
    var testCard by remember { mutableStateOf(NiuBleTestCard.BRAND) }
    // Drop the previous JPEG synchronously before starting the next background encode.
    val cardSettings = if (singleTest) settings else null
    var prepared by remember(testCard, cardSettings) { mutableStateOf<NiuBlePreparedImage?>(null) }
    val firstResult = remember(
        settings.photoOptions, settings.imageProfile, settings.imageWidth, settings.imageHeight, settings.firstQuality,
    ) {
        if (singleTest) NiuBleAdaptiveJpegResult(null, null, 0)
        else if (adaptive) {
            niuBleAdaptiveSampleRouteJpeg(firstQuality, settings.imageWidth, settings.imageHeight, settings.photoMaxBytes)
        } else {
            NiuBleAdaptiveJpegResult(
                niuBleSampleRouteJpeg(firstQuality, settings.imageWidth, settings.imageHeight),
                firstQuality,
                1,
            )
        }
    }
    val subsequentResult = remember(
        settings.photoOptions, settings.imageProfile, settings.imageWidth, settings.imageHeight, settings.subsequentQuality,
    ) {
        if (singleTest) NiuBleAdaptiveJpegResult(null, null, 0)
        else if (adaptive) {
            niuBleAdaptiveSampleRouteJpeg(subsequentQuality, settings.imageWidth, settings.imageHeight, settings.photoMaxBytes)
        } else {
            NiuBleAdaptiveJpegResult(
                niuBleSampleRouteJpeg(subsequentQuality, settings.imageWidth, settings.imageHeight),
                subsequentQuality,
                1,
            )
        }
    }
    var firstFrame by remember { mutableStateOf(true) }
    val sampleResult = if (firstFrame) firstResult else subsequentResult
    val sampleMaxBytes = if (adaptive) settings.photoMaxBytes else 0
    val firstSampleRetry = remember(
        firstResult, settings.imageWidth, settings.imageHeight, sampleMaxBytes, prepared == null,
    ) {
        if (prepared != null) {
            null
        } else {
            niuBleRetrySampleJpeg(
                firstResult,
                settings.imageWidth,
                settings.imageHeight,
                sampleMaxBytes,
            )
        }
    }
    val subsequentSampleRetry = remember(
        subsequentResult, settings.imageWidth, settings.imageHeight, sampleMaxBytes, prepared == null,
    ) {
        if (prepared != null) {
            null
        } else {
            niuBleRetrySampleJpeg(
                subsequentResult,
                settings.imageWidth,
                settings.imageHeight,
                sampleMaxBytes,
            )
        }
    }
    val sampleRetry = if (firstFrame) firstSampleRetry else subsequentSampleRetry
    val sampleJpeg = sampleRetry?.jpeg ?: sampleResult.bytes ?: ByteArray(0)
    val sampleQuality = sampleRetry?.quality
        ?: sampleResult.quality
        ?: if (firstFrame) firstQuality else subsequentQuality
    val sampleFormatNote = sampleRetry?.takeIf { it.retryQuality != null }?.let { retry ->
        if (retry.adopted) {
            "Q${retry.quality} 得到 4:2:0（${retry.originalBytes}→${retry.jpeg.size} 字节）"
        } else {
            "Q${retry.retryQuality ?: "-"} 未得到 4:2:0，保留原图"
        }
    }
    val firstSampleBytes = firstSampleRetry?.jpeg?.size ?: firstResult.bytes?.size ?: 0
    val subsequentSampleBytes =
        subsequentSampleRetry?.jpeg?.size ?: subsequentResult.bytes?.size ?: 0
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    var prepareFailure by remember(testCard, cardSettings) { mutableStateOf<String?>(null) }
    var pickStatus by remember { mutableStateOf<String?>(null) }
    var transferBusy by remember { mutableStateOf(false) }
    var transferStatus by remember { mutableStateOf<String?>(null) }
    var cancelRequested by remember { mutableStateOf(false) }
    if (singleTest) LaunchedEffect(settings, testCard) {
        val requested = testCard
        val result = withContext(Dispatchers.IO) {
            runCatching {
                val raw = context.resources.openRawResource(requested.drawable).use { it.readBytes() }
                niuBlePrepareNavigationImage(raw, settings, testCard = true)
            }.getOrElse { NiuBleImagePreparation.Failed("无法读取测试图。") }
        }
        if (!isActive || requested != testCard) return@LaunchedEffect
        when (result) {
            is NiuBleImagePreparation.Ready -> {
                prepared = result.image
                val photo = result.image
                onLiveLog("测试图已准备 · ${photo.width}×${photo.height} · ${photo.jpeg.size}/${photo.maxBytes} 字节 · 尚未发送")
            }
            is NiuBleImagePreparation.Failed -> {
                prepareFailure = result.reason
                onLiveLog("测试图准备失败 · ${result.reason} · ${settings.imageWidth}×${settings.imageHeight} · 上限 ${settings.photoMaxBytes} 字节")
            }
        }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { uri ->
        if (uri == null) return@rememberLauncherForActivityResult
        pickStatus = "正在读取并缩放所选图片…"
        prepareFailure = null
        scope.launch {
            val raw = withContext(Dispatchers.IO) {
                runCatching {
                    context.contentResolver.openInputStream(uri)?.use { it.readBytes() }
                }.getOrNull()
            }
            if (raw == null) {
                pickStatus = "无法读取所选图片。"
                prepareFailure = pickStatus
                return@launch
            }
            when (val preparedResult = withContext(Dispatchers.Default) {
                niuBlePrepareNavigationImage(raw, settings)
            }) {
                is NiuBleImagePreparation.Ready -> {
                    val image = preparedResult.image
                    prepared = image
                    prepareFailure = null
                    pickStatus = NiuLoc.tr("已准备：源 ${image.sourceBytes} 字节 → JPEG ${image.jpeg.size} 字节 · ") +
                        NiuLoc.tr("${image.width}×${image.height} · Q${image.quality} · ${image.attempts} 次编码") +
                        (if (image.maxBytes > 0) NiuLoc.tr(" · 上限 ${image.maxBytes} 字节") else "")
                    onLog(
                        "蓝牙图片准备：成功 · 源 ${raw.size} 字节 · JPEG ${image.jpeg.size} 字节 · " +
                            "Q${image.quality} · ${image.attempts} 次 · ${settings.imageProfile.title} · " +
                            image.inspection.detail,
                    )
                }
                is NiuBleImagePreparation.Failed -> {
                    prepared = null
                    prepareFailure = preparedResult.reason
                    pickStatus = "准备失败：${preparedResult.reason}"
                    onLog("蓝牙图片准备：失败 · ${preparedResult.reason}")
                }
            }
        }
    }
    val jpeg = prepared?.jpeg ?: sampleJpeg
    val quality = prepared?.quality ?: sampleQuality
    val summary = remember(jpeg, quality, settings, detectedProtocolVersion, localProfileVersion) {
        settings.imageSummary(jpeg, quality, detectedProtocolVersion, localProfileVersion)
    }
    val effectivePreview = niuBlePreviewVersion(
        settings,
        detectedProtocolVersion,
        localProfileVersion,
    )
    val effectiveVersion = effectivePreview.version
    val versionLabel = when (effectivePreview.source) {
        NiuBleVersionSource.MANUAL -> "手动覆盖 v$effectiveVersion（仅估算）"
        NiuBleVersionSource.LIVE -> "BLE 检测 v$effectiveVersion（按服务推断）"
        NiuBleVersionSource.LOCAL_PROFILE -> "本地档案 v$effectiveVersion（未授权，按保存记录）"
        NiuBleVersionSource.EXAMPLE -> "未检测且无本地档案，示例假设 v$effectiveVersion"
    }
    val calculatedBudget = settings.payloadBudgetFor(settings.mtu, effectiveVersion)
    val payloadLabel = if (settings.payloadLimit > 0) {
        "手动上限 ${settings.payloadLimit}，有效预算 ${summary.payloadBudget} = min(手动, 协议预算 $calculatedBudget)"
    } else {
        "自动预算 ${summary.payloadBudget}（协议预算 $calculatedBudget）"
    }
    val slowInterval = settings.intervalMillis(29.9)
    val fastInterval = settings.intervalMillis(30.0)
    val image = remember(jpeg) {
        BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size)?.asImageBitmap()
    }
    LaunchedEffect(jpeg, settings) {
        if (!singleTest) transferBusy = false
        if (!transferBusy) {
            transferStatus = null
            cancelRequested = false
        }
    }
    val availability = NiuAuthorizedIntegration.imageAvailability()
    val testReady = !singleTest || (preparationStatus == null && liveState.authorized &&
        liveState.image == NiuLiveCapabilityState.BOUND)
    val imageMaxBytes = prepared?.maxBytes ?: sampleMaxBytes
    val inspection = remember(jpeg, prepared, sampleRetry) {
        prepared?.inspection ?: sampleRetry?.inspection ?: niuBleInspectJpeg(jpeg)
    }
    val jpegPreflight = remember(inspection, settings.imageWidth, settings.imageHeight, summary.byteCount, imageMaxBytes) {
        niuBleJpegPreflight(
            inspection = inspection,
            expectedWidth = settings.imageWidth,
            expectedHeight = settings.imageHeight,
            byteCount = summary.byteCount,
            maxBytes = imageMaxBytes,
        )
    }
    val preflightText = remember(jpegPreflight, availability, prepared?.formatNote, sampleFormatNote) {
        niuBleJpegPreflightText(
            preflight = jpegPreflight,
            channelAvailable = availability.available,
            channelReason = availability.reason,
            formatNote = prepared?.formatNote ?: sampleFormatNote,
        )
    }
    val overAdaptiveLimit = prepared?.let { it.maxBytes > 0 && it.jpeg.size > it.maxBytes } == true
    NiuSettingsScreen(
        onDismissRequest = onDismiss,
        title = { Text(if (singleTest) "测试发送一张图片" else "蓝牙导航图片测试") },
        text = {
            Column(
                Modifier
                    .verticalScroll(rememberScrollState()),
            ) {
                Text(
                    preparationStatus ?: liveState.imagePreviewNotice(availability.available, availability.reason),
                    style = MaterialTheme.typography.bodyMedium,
                    color = if (availability.available) MaterialTheme.colorScheme.primary
                        else MaterialTheme.colorScheme.onSurface,
                )
                if (liveState.authorized) Text(
                    liveState.imageChannelSummary(observedMtu),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Spacer(Modifier.height(8.dp))
                if (!singleTest) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        FilterChip(
                            selected = firstFrame,
                            onClick = { firstFrame = true },
                            enabled = !transferBusy,
                            label = { Text("首帧 Q$firstQuality") },
                        )
                        FilterChip(
                            selected = !firstFrame,
                            onClick = { firstFrame = false },
                            enabled = !transferBusy,
                            label = { Text("后续 Q$subsequentQuality") },
                        )
                    }
                    Text(
                        NiuLoc.tr("首帧 $firstSampleBytes 字节 · 后续 $subsequentSampleBytes 字节") +
                            if (prepared != null) " · 当前使用自定义图片" else " · 当前使用示例图",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    if (adaptive) {
                        Text(
                            NiuLoc.tr("自适应上限 ${sampleMaxBytes} 字节/图；首帧/单次从 Q$firstQuality、") +
                                NiuLoc.tr("后续从 Q$subsequentQuality 起，超限时按质量二分收缩。"),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(onClick = { picker.launch("image/*") }, enabled = !transferBusy) {
                            Text("选择导航图片")
                        }
                        if (prepared != null || prepareFailure != null) {
                            TextButton(onClick = {
                                prepared = null
                                prepareFailure = null
                                pickStatus = null
                            }, enabled = !transferBusy) { Text("清除自定义图片") }
                        }
                    }
                    pickStatus?.let {
                        Text(it, style = MaterialTheme.typography.bodySmall,
                            color = if (prepareFailure != null) MaterialTheme.colorScheme.error
                            else MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    Spacer(Modifier.height(8.dp))
                }
                if (singleTest) {
                    Text("CarWithin · 发送前预览", fontWeight = FontWeight.SemiBold)
                    Spacer(Modifier.height(8.dp))
                    Box(
                        modifier = Modifier.fillMaxWidth()
                            .aspectRatio(settings.imageWidth.toFloat() / settings.imageHeight)
                            .clip(RoundedCornerShape(6.dp))
                            .pointerInput(transferBusy) {
                                if (transferBusy) return@pointerInput
                                val threshold = 32.dp.toPx()
                                var distance = 0f
                                detectHorizontalDragGestures(
                                    onDragStart = { distance = 0f },
                                    onHorizontalDrag = { change, delta ->
                                        change.consume()
                                        distance += delta
                                    },
                                    onDragEnd = {
                                        if (!transferBusy && kotlin.math.abs(distance) >= threshold) {
                                            testCard = testCard.adjacent(forward = distance < 0)
                                        }
                                    },
                                )
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        if (image != null) {
                            Image(bitmap = image, contentDescription = NiuLoc.tr(testCard.title),
                                modifier = Modifier.fillMaxWidth(), contentScale = ContentScale.Fit)
                        } else {
                            Text(prepareFailure ?: if (prepared == null) "正在生成测试图…" else "预览解码失败。")
                        }
                    }
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        NiuBleTestCard.entries.forEach { card ->
                            FilterChip(
                                modifier = Modifier.weight(1f),
                                selected = card == testCard,
                                onClick = { if (!transferBusy) testCard = card },
                                enabled = !transferBusy,
                                label = { Text(card.title, style = MaterialTheme.typography.labelMedium) },
                            )
                        }
                    }
                    Text("左右滑动预览图可切换测试图。", style = MaterialTheme.typography.bodySmall)
                } else if (image != null) {
                    Image(
                        bitmap = image,
                        contentDescription = NiuLoc.tr("${settings.imageWidth}×${settings.imageHeight} 离线示例导航路线 JPEG"),
                        modifier = Modifier
                            .fillMaxWidth()
                            .aspectRatio(settings.imageWidth.toFloat() / settings.imageHeight)
                            .clip(RoundedCornerShape(6.dp)),
                        contentScale = ContentScale.Fit,
                    )
                } else {
                    Text(
                        if (adaptive && sampleResult.reason != null) {
                            "预览不可用：${sampleResult.reason}"
                        } else {
                            "预览解码失败。"
                        },
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                    )
                }
                Spacer(Modifier.height(8.dp))
                Text(
                    NiuLoc.tr("JPEG ${settings.imageWidth}×${settings.imageHeight} · ${summary.byteCount} 字节 · 质量 ${summary.quality}") +
                        if (prepared != null) " · ${prepared!!.attempts} 次编码" else "",
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.SemiBold,
                )
                if (!singleTest) {
                    Text(
                        when {
                            jpeg.isEmpty() -> "没有可发送的 JPEG：请调整图片或改用原有兼容档。"
                            adaptive -> {
                                NiuLoc.tr("导航图片（自适应）不强制最小长度；单图上限 ${sampleMaxBytes} 字节，") +
                                    NiuLoc.tr("当前 ${summary.byteCount} 字节，未超限。")
                            }
                            summary.tooSmall -> "小于 ${settings.minImageBytes} 字节，按规则跳过（示例未发送）。"
                            else -> "≥ ${settings.minImageBytes} 字节，满足示例阈值（未发送）。"
                        },
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Spacer(Modifier.height(6.dp))
                    Text(
                        preflightText + remember(jpeg) {
                            val sums = niuBleNavigationChecksumListing(jpeg)
                            "\n整图候选校验（仅预览）· Sum16 %04X · MODBUS %04X · CRC32 %08X"
                                .format(sums.sum16, sums.crc16Modbus, sums.crc32)
                        },
                        style = MaterialTheme.typography.bodySmall,
                        color = if (jpegPreflight.sendable) {
                            MaterialTheme.colorScheme.onSurfaceVariant
                        } else {
                            MaterialTheme.colorScheme.error
                        },
                    )
                    Spacer(Modifier.height(6.dp))
                    Text(
                        "元数据 12 字节（大端）：${summary.metadataHex}",
                        style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace,
                    )
                    Text(
                        "导航文件信息 13 字节（0x01 + 元数据）：${summary.fileInfoHex}",
                        style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace,
                    )
                    Text(
                        "协议：$versionLabel；任务 MTU ${settings.mtu}（授权会话提供的 mtu_size，不是系统 maximumWriteValueLength；离线值仅用于估算）。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Text(
                        "分片：$payloadLabel → ${summary.chunkCount} 块，末块 ${summary.lastChunkBytes} 字节；每组 ${summary.ackGroupSize} 片请求确认，共 ${summary.ackBatches} 批（尾组也确认）。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Text(
                        "示例 sum16：0x${summary.sum16.toString(16).uppercase().padStart(4, '0')}",
                        style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace,
                    )
                    Text(
                        "时序示例：低速（<30 km/h）$slowInterval ms；高速（≥30 km/h）$fastInterval ms；每批确认忙碌超时 ${settings.busyTimeoutMs} ms（仅估算）。未读取 GPS 或速度。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Spacer(Modifier.height(10.dp))
                    OutlinedButton(
                        onClick = {
                            if (transferBusy) return@OutlinedButton
                            transferBusy = true
                            cancelRequested = false
                            transferStatus = "文件传输 · 仅本地回环：正在传输 ${jpeg.size} 字节…"
                            val transferVersion = effectiveVersion
                            scope.launch {
                                val report = withContext(Dispatchers.Default) {
                                    val lines = mutableListOf<String>()
                                    for (losses in 0..2) {
                                        val peer = NiuBleLocalLoopbackSession(
                                            mtu = settings.mtu, protocolVersion = transferVersion,
                                            dropOneChunk = losses == 1, dropTwoChunks = losses == 2,
                                        )
                                        val result = NiuBleFileTransfer.transfer(
                                            file = jpeg, settings = settings, session = peer,
                                            verifyReassembled = { peer.assembledBytes()?.contentEquals(jpeg) == true },
                                            isCancelled = { cancelRequested || !scope.isActive },
                                        )
                                        val label = if (losses == 0) "无丢片" else "模拟丢 ${losses} 片"
                                        val status = when {
                                            result.skipped -> "跳过（${result.reason}）"
                                            !result.success || !result.integrity -> "失败（${result.reason ?: "重组不一致"}）"
                                            peer.simulatedLosses != losses -> "跳过（分片数不足）"
                                            result.retransmits != losses -> "失败（重传次数异常）"
                                            else -> "通过 · ${result.chunks} 片 · ACK ${result.ackGroups} 组 · 补 ${result.retransmits} 片"
                                        }
                                        lines += "$label · $status"
                                        if (!result.success || cancelRequested) break
                                    }
                                    lines.joinToString("\n")
                                }
                                transferStatus = "单图离线测试 · JPEG ${jpeg.size} 字节 · 未发送到车辆\n$report"
                                onLog("蓝牙单图离线测试 · JPEG ${settings.imageWidth}×${settings.imageHeight} Q$quality · ${jpeg.size} 字节 · " + report.replace("\n", " / "))
                                transferBusy = false
                            }
                        },
                        modifier = Modifier.fillMaxWidth(),
                        enabled = !transferBusy && jpeg.isNotEmpty(),
                    ) {
                        Text(if (transferBusy) "本地回环传输中…" else "单张图片测试（离线）")
                    }
                }
                OutlinedButton(
                    onClick = {
                        if (transferBusy || !testReady) return@OutlinedButton
                        if (singleTest && (image == null || prepared?.jpeg !== jpeg)) return@OutlinedButton
                        prepareFailure?.let {
                            transferStatus = "已拒绝真实发送：自定义图片准备失败（$it）"
                            return@OutlinedButton
                        }
                        if (jpeg.isEmpty() || overAdaptiveLimit || summary.tooSmall ||
                            !jpegPreflight.sendable
                        ) {
                            transferStatus = "已拒绝真实发送：${jpegPreflight.blockReason ?: "没有可发送的合规 JPEG"}"
                            return@OutlinedButton
                        }
                        val live = NiuAuthorizedIntegration.imageAvailability()
                        val session = live.session
                        if (singleTest && (session !== availability.session || !testConnectionValid())) {
                            transferStatus = "仪表连接或授权已变化，请重新打开测试。"
                            return@OutlinedButton
                        }
                        if (!live.available || session == null) {
                            transferStatus = "真实发送不可用：${live.reason}"
                            return@OutlinedButton
                        }
                        transferBusy = true
                        cancelRequested = false
                        onLiveLog("图片准备完成 · JPEG ${settings.imageWidth}×${settings.imageHeight} Q$quality · ${jpeg.size} 字节")
                        transferStatus = "已授权图片传输：正在发送 ${jpeg.size} 字节…"
                        scope.launch {
                            val result = withContext(Dispatchers.Default) {
                                NiuBleFileTransfer.transfer(
                                    file = jpeg,
                                    settings = settings,
                                    session = session,
                                    diagnostics = diagnostics,
                                    isCancelled = { cancelRequested || !scope.isActive },
                                )
                            }
                            if (result.success && !result.skipped && result.ackGroups > 0 &&
                                (!result.compatibility || result.businessConfirmed) &&
                                session === NiuAuthorizedIntegration.imageAvailability().session) onConfirmed(jpeg)
                            transferStatus = when {
                                result.skipped -> "已授权图片传输：已跳过（${result.reason}）"
                                result.compatibility && result.success ->
                                    NiuLoc.tr("兼容调度写入完成：${result.bytes} 字节 · ${result.chunks} 片 · ${result.durationMillis} ms\n") +
                                        if (result.businessConfirmed) "已收到完整业务回执"
                                        else "未收到完整业务回执（仅表示系统写入完成，不代表仪表已显示）"
                                result.compatibility ->
                                    NiuLoc.tr("兼容调度失败（${result.failureStage ?: "发送"}）：${result.reason}\n") +
                                        NiuLoc.tr("已写 ${result.chunks} 片 · 完整性：${if (result.integrity) "一致" else "未验证"}")
                                result.success -> NiuLoc.tr("已授权图片传输：分组已确认，出图需实车核对 · ") + result.durationMillis + " ms\n" +
                                    NiuLoc.tr("JPEG ${result.bytes} 字节 · ${result.chunks} 片 · ${result.ackGroups} 组 ACK · ") +
                                    NiuLoc.tr("重传 ${result.retransmits} 片 · 完整性：${if (result.integrity) "一致" else "未验证"}")
                                else -> "已授权图片传输：失败（${result.reason}）"
                            }
                            onLiveLog(if (result.success) {
                                if (result.compatibility) {
                                    NiuLoc.tr("蓝牙图片兼容调度写入完成 · ${result.bytes} 字节 · ${result.chunks} 片 · ") +
                                        (if (result.businessConfirmed) NiuLoc.tr("已收到完整业务回执") else NiuLoc.tr("未收到完整业务回执")) +
                                        " · ${result.durationMillis} ms"
                                } else {
                                    NiuLoc.tr("蓝牙图片授权传输：分组已确认 · ${result.bytes} 字节 · ${result.chunks} 片 · ") +
                                        NiuLoc.tr("${result.ackGroups} 组 ACK · 重传 ${result.retransmits} 片 · ${result.durationMillis} ms")
                                }
                            } else {
                                if (result.compatibility) {
                                    NiuLoc.tr("蓝牙图片兼容调度：失败 · 阶段 ${result.failureStage ?: "发送"} · ") +
                                        NiuLoc.tr("${result.reason ?: "原因未知"}")
                                } else {
                                    "蓝牙图片授权传输：${if (result.skipped) "跳过" else "失败"} · ${result.reason ?: "原因未知"}"
                                }
                            })
                            transferBusy = false
                        }
                    },
                    modifier = Modifier.fillMaxWidth(),
                    enabled = !transferBusy && testReady && availability.available && !summary.tooSmall &&
                        (!singleTest || (image != null && prepared != null)) &&
                        jpeg.isNotEmpty() && !overAdaptiveLimit && jpegPreflight.sendable &&
                        prepareFailure == null,
                ) {
                    Text(
                        when {
                            prepareFailure != null -> "自定义图片准备失败"
                            !testReady -> "等待仪表就绪"
                            !jpegPreflight.sendable -> "格式预检未通过"
                            availability.available -> if (singleTest) "已停车，确认发送一次" else "通过已授权适配器发送"
                            else -> "真实发送不可用"
                        },
                    )
                }
                if (singleTest) Text(
                    NiuLoc.tr("首图 Q$firstQuality · 上限 $sampleMaxBytes 字节 · 分片上限 ") + settings.payloadLimit +
                        NiuLoc.tr(" 字节 · 每 ") + settings.ackGroupSize + NiuLoc.tr(" 片确认。传输确认后请核对仪表画面。"),
                    style = MaterialTheme.typography.bodySmall,
                ) else Text(
                    when {
                        prepareFailure != null ->
                            "自定义图片准备失败，真实发送已禁用；可清除后重试，本地回环仍可诊断。"
                        availability.available && jpegPreflight.sendable ->
                            "已绑定并确认就绪的授权适配器；发送仍走现有语义分片、ACK 和缺片重传。"
                        availability.available ->
                            "授权通道已就绪，但当前图片格式未通过预检，真实发送已禁用；本地回环仍可离线诊断。"
                        else ->
                            "真实发送不可用：${availability.reason} 未绑定适配器时不会声称已发送到车辆。"
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                if (transferBusy) {
                    TextButton(onClick = {
                        cancelRequested = true
                        NiuAuthorizedIntegration.stopImageTransport()
                    }) { Text("停止/取消传输") }
                }
                Text(
                    transferStatus ?: if (singleTest) preflightText else "本地回环不连接车辆、不读写 BLE、不发送网络数据；依次检查正常传输、丢 1 片和丢 2 片后的图片重组。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Spacer(Modifier.height(8.dp))
                if (!singleTest) Text(
                    "图片准备、离线回环均为本地诊断；只有成功绑定授权适配器后，按钮才会调用现有文件发送器。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.error,
                )
            }
        },
    )
}
