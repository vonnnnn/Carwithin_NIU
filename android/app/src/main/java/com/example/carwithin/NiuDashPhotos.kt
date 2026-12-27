package com.example.carwithin

import com.example.carwithin.LocalizedText as Text

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.RectF
import android.media.ExifInterface
import android.net.Uri
import android.os.Build
import android.util.AtomicFile
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas as ComposeCanvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import kotlin.math.roundToInt

internal const val NIU_DASH_PHOTO_MAX_SIDE = 1600
internal const val NIU_DASH_BACKGROUND_THUMBNAIL_ASPECT = 5f / 3f
internal const val NIU_DASH_CROP_FALLBACK_ASPECT = 3f
internal const val NIU_DASH_CROP_MAX_ZOOM = 5f

internal data class NiuDashCropState(
    val centerX: Float = 0.5f,
    val centerY: Float = 0.5f,
    val zoom: Float = 1f,
)

internal data class NiuDashCropFrame(
    val left: Float,
    val top: Float,
    val width: Float,
    val height: Float,
)

internal data class NiuDashCropGeometry(
    val viewWidth: Float,
    val viewHeight: Float,
    val displayWidth: Float,
    val displayHeight: Float,
    val offsetX: Float,
    val offsetY: Float,
    val sourceLeft: Float,
    val sourceTop: Float,
    val sourceWidth: Float,
    val sourceHeight: Float,
    val centerX: Float,
    val centerY: Float,
    val zoom: Float,
)

/** Aspect of the current instrument output, or 3:1 when no usable size is available yet. */
internal fun niuDashPhotoTargetAspect(width: Float, height: Float): Float =
    if (width.isFinite() && height.isFinite() && width > 0f && height > 0f) width / height
    else NIU_DASH_CROP_FALLBACK_ASPECT

/** Power-of-two sample size keeping the decoded image's longest side within [maxSide]. */
internal fun niuDashPhotoSampleSize(
    width: Int,
    height: Int,
    maxSide: Int = NIU_DASH_PHOTO_MAX_SIDE,
): Int {
    val longest = maxOf(width, height)
    if (longest <= 0) return 1
    val limit = maxSide.coerceAtLeast(1)
    var sample = 1
    while (longest / sample > limit) sample *= 2
    return sample
}

/** Largest target-aspect rectangle centered inside the available crop canvas. */
internal fun niuDashCropFrame(maxWidth: Float, maxHeight: Float, aspect: Float): NiuDashCropFrame {
    val safeAspect = aspect.takeIf { it.isFinite() && it > 0f } ?: NIU_DASH_CROP_FALLBACK_ASPECT
    val w = maxWidth.takeIf { it.isFinite() && it > 0f } ?: 1f
    val h = maxHeight.takeIf { it.isFinite() && it > 0f } ?: 1f
    val frameWidth = minOf(w, h * safeAspect)
    val frameHeight = frameWidth / safeAspect
    return NiuDashCropFrame(
        left = (w - frameWidth) / 2f,
        top = (h - frameHeight) / 2f,
        width = frameWidth,
        height = frameHeight,
    )
}

/**
 * Maps the normalized pan/zoom state into a cover-scaled image transform and its source crop.
 * The returned source rectangle is always inside the source bounds (never black edges).
 */
internal fun niuDashCropGeometry(
    srcWidth: Int,
    srcHeight: Int,
    viewWidth: Float,
    viewHeight: Float,
    state: NiuDashCropState,
    maxZoom: Float = NIU_DASH_CROP_MAX_ZOOM,
): NiuDashCropGeometry {
    val sw = srcWidth.coerceAtLeast(1).toFloat()
    val sh = srcHeight.coerceAtLeast(1).toFloat()
    val vw = viewWidth.takeIf { it.isFinite() && it > 0f } ?: 1f
    val vh = viewHeight.takeIf { it.isFinite() && it > 0f } ?: 1f
    val safeMaxZoom = maxZoom.takeIf { it.isFinite() && it >= 1f } ?: NIU_DASH_CROP_MAX_ZOOM
    val zoom = state.zoom.takeIf { it.isFinite() }?.coerceIn(1f, safeMaxZoom) ?: 1f
    val scale = maxOf(vw / sw, vh / sh) * zoom
    val displayWidth = sw * scale
    val displayHeight = sh * scale
    val halfWidth = vw / (2f * displayWidth)
    val halfHeight = vh / (2f * displayHeight)
    val requestedX = state.centerX.takeIf { it.isFinite() } ?: 0.5f
    val requestedY = state.centerY.takeIf { it.isFinite() } ?: 0.5f
    val centerX = if (halfWidth >= 0.5f) 0.5f else requestedX.coerceIn(halfWidth, 1f - halfWidth)
    val centerY = if (halfHeight >= 0.5f) 0.5f else requestedY.coerceIn(halfHeight, 1f - halfHeight)
    val offsetX = vw / 2f - centerX * displayWidth
    val offsetY = vh / 2f - centerY * displayHeight
    val sourceWidth = vw / scale
    val sourceHeight = vh / scale
    val sourceLeft = (centerX * sw - sourceWidth / 2f).coerceIn(0f, (sw - sourceWidth).coerceAtLeast(0f))
    val sourceTop = (centerY * sh - sourceHeight / 2f).coerceIn(0f, (sh - sourceHeight).coerceAtLeast(0f))
    return NiuDashCropGeometry(
        viewWidth = vw,
        viewHeight = vh,
        displayWidth = displayWidth,
        displayHeight = displayHeight,
        offsetX = offsetX,
        offsetY = offsetY,
        sourceLeft = sourceLeft,
        sourceTop = sourceTop,
        sourceWidth = sourceWidth,
        sourceHeight = sourceHeight,
        centerX = centerX,
        centerY = centerY,
        zoom = zoom,
    )
}

/** Applies one pan/zoom gesture (focus in crop-frame coordinates) and keeps the image covering the frame. */
internal fun niuDashCropApplyGesture(
    geometry: NiuDashCropGeometry,
    panX: Float,
    panY: Float,
    zoomFactor: Float,
    focusX: Float,
    focusY: Float,
    maxZoom: Float = NIU_DASH_CROP_MAX_ZOOM,
): NiuDashCropState {
    val factor = zoomFactor.takeIf { it.isFinite() && it > 0f } ?: 1f
    val safeMaxZoom = maxZoom.takeIf { it.isFinite() && it >= 1f } ?: NIU_DASH_CROP_MAX_ZOOM
    val newZoom = (geometry.zoom * factor).coerceIn(1f, safeMaxZoom)
    val ratio = newZoom / geometry.zoom
    val displayWidth = geometry.displayWidth * ratio
    val displayHeight = geometry.displayHeight * ratio
    val panXSafe = panX.takeIf { it.isFinite() } ?: 0f
    val panYSafe = panY.takeIf { it.isFinite() } ?: 0f
    val focusXSafe = focusX.takeIf { it.isFinite() } ?: (geometry.viewWidth / 2f)
    val focusYSafe = focusY.takeIf { it.isFinite() } ?: (geometry.viewHeight / 2f)
    val offsetX = focusXSafe - (focusXSafe - geometry.offsetX) * ratio + panXSafe
    val offsetY = focusYSafe - (focusYSafe - geometry.offsetY) * ratio + panYSafe
    val halfWidth = geometry.viewWidth / (2f * displayWidth)
    val halfHeight = geometry.viewHeight / (2f * displayHeight)
    val rawCenterX = (geometry.viewWidth / 2f - offsetX) / displayWidth
    val rawCenterY = (geometry.viewHeight / 2f - offsetY) / displayHeight
    return NiuDashCropState(
        centerX = if (halfWidth >= 0.5f) 0.5f else rawCenterX.coerceIn(halfWidth, 1f - halfWidth),
        centerY = if (halfHeight >= 0.5f) 0.5f else rawCenterY.coerceIn(halfHeight, 1f - halfHeight),
        zoom = newZoom,
    )
}

internal fun niuDashCropOutputSize(
    sourceWidth: Float,
    sourceHeight: Float,
    maxSide: Int = NIU_DASH_PHOTO_MAX_SIDE,
): Pair<Int, Int> {
    val w = sourceWidth.takeIf { it.isFinite() && it > 0f } ?: 1f
    val h = sourceHeight.takeIf { it.isFinite() && it > 0f } ?: 1f
    val limit = maxSide.coerceAtLeast(1)
    val scale = minOf(1f, limit / maxOf(w, h))
    return (w * scale).roundToInt().coerceAtLeast(1) to (h * scale).roundToInt().coerceAtLeast(1)
}

internal fun niuDashNextPhotoSlot(used: Set<Int>) = NIU_DASH_CUSTOM_SCENES.firstOrNull { it !in used }

/** Stable slots keep a different selected photo in place when an earlier one is removed. */
internal object NiuDashPhotos {
    private const val CROP_PREFS = "niu_dash_photo_crop"
    private val photos = MutableStateFlow<Map<Int, Bitmap>>(emptyMap())
    val images = photos.asStateFlow()
    private val lock = Any()
    @Volatile private var loaded = false

    private fun photoFile(context: Context, slot: Int): File {
        require(slot in NIU_DASH_CUSTOM_SCENES)
        return File(context.applicationContext.noBackupFilesDir, "dashboard-$slot.jpg")
    }

    private fun originalFile(context: Context, slot: Int): File {
        require(slot in NIU_DASH_CUSTOM_SCENES)
        return File(context.applicationContext.noBackupFilesDir, "dashboard-$slot-original.jpg")
    }

    private fun cropPrefs(context: Context) =
        context.applicationContext.getSharedPreferences(CROP_PREFS, Context.MODE_PRIVATE)

    fun cropState(context: Context, slot: Int): NiuDashCropState {
        val prefs = cropPrefs(context)
        return NiuDashCropState(
            centerX = prefs.getFloat("${slot}_x", 0.5f),
            centerY = prefs.getFloat("${slot}_y", 0.5f),
            zoom = prefs.getFloat("${slot}_zoom", 1f),
        )
    }

    private fun saveCropState(context: Context, slot: Int, state: NiuDashCropState) {
        cropPrefs(context).edit()
            .putFloat("${slot}_x", state.centerX)
            .putFloat("${slot}_y", state.centerY)
            .putFloat("${slot}_zoom", state.zoom)
            .apply()
    }

    private fun clearCropState(context: Context, slot: Int) {
        cropPrefs(context).edit()
            .remove("${slot}_x")
            .remove("${slot}_y")
            .remove("${slot}_zoom")
            .apply()
    }

    fun load(context: Context) {
        synchronized(lock) {
            if (loaded) return
            photos.value = NIU_DASH_CUSTOM_SCENES.mapNotNull { slot ->
                val file = photoFile(context, slot)
                if (!file.exists()) return@mapNotNull null
                BitmapFactory.decodeFile(file.path)?.let { slot to it }
            }.toMap()
            loaded = true
        }
    }

    private const val SOURCE_MAX_BYTES = 64 * 1024 * 1024

    private fun readSourceBytes(context: Context, uri: Uri): ByteArray {
        val input = requireNotNull(context.contentResolver.openInputStream(uri))
        return input.use { stream ->
            val output = ByteArrayOutputStream()
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val count = stream.read(buffer)
                if (count < 0) break
                check(output.size() + count <= SOURCE_MAX_BYTES) { "Selected image is too large" }
                output.write(buffer, 0, count)
            }
            output.toByteArray()
        }
    }

    private fun decodeBitmapSource(bytes: ByteArray): Bitmap {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        require(bounds.outWidth > 0 && bounds.outHeight > 0) { "Image bounds unavailable" }
        val options = BitmapFactory.Options().apply {
            inSampleSize = niuDashPhotoSampleSize(bounds.outWidth, bounds.outHeight)
        }
        val bitmap = requireNotNull(BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options))
        val orientation = runCatching {
            ExifInterface(ByteArrayInputStream(bytes))
                .getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
        }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)
        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.setScale(-1f, 1f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.setRotate(180f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.setScale(1f, -1f)
            ExifInterface.ORIENTATION_TRANSPOSE -> { matrix.setRotate(90f); matrix.postScale(-1f, 1f) }
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.setRotate(90f)
            ExifInterface.ORIENTATION_TRANSVERSE -> { matrix.setRotate(270f); matrix.postScale(-1f, 1f) }
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.setRotate(270f)
            else -> return bitmap
        }
        return Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
    }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.P)
    private fun decodeImageDecoderSource(context: Context, uri: Uri, bytes: ByteArray?): Bitmap {
        val source = if (bytes != null && bytes.isNotEmpty()) {
            ImageDecoder.createSource(ByteBuffer.wrap(bytes))
        } else {
            ImageDecoder.createSource(context.contentResolver, uri)
        }
        return ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            if (info.size.width > 0 && info.size.height > 0) {
                decoder.setTargetSampleSize(niuDashPhotoSampleSize(info.size.width, info.size.height))
            }
        }
    }

    /** Reads with EXIF correction and bounded sampling; used for both new imports and re-uploads. */
    fun decodeUri(context: Context, uri: Uri): Bitmap {
        val bytes = runCatching { readSourceBytes(context, uri) }.getOrNull()
        var failure: Throwable? = null
        if (bytes != null) {
            try {
                return decodeBitmapSource(bytes)
            } catch (error: Throwable) {
                failure = error
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                return decodeImageDecoderSource(context, uri, bytes)
            } catch (error: Throwable) {
                val current = failure
                if (current != null) current.addSuppressed(error) else failure = error
            }
        }
        throw IllegalStateException("Unable to decode selected image", failure)
    }

    /** Original normalized copy for re-cropping; legacy entries without a copy fall back to the current photo. */
    fun original(context: Context, slot: Int): Bitmap? {
        val copy = originalFile(context, slot)
        if (copy.exists()) BitmapFactory.decodeFile(copy.path)?.let { return it }
        return photos.value[slot] ?: photoFile(context, slot).takeIf { it.exists() }?.let {
            BitmapFactory.decodeFile(it.path)
        }
    }

    private fun writeAtomic(file: File, bytes: ByteArray) {
        val target = AtomicFile(file)
        val stream = target.startWrite()
        try {
            stream.write(bytes)
            target.finishWrite(stream)
        } catch (error: Exception) {
            target.failWrite(stream)
            throw error
        }
    }

    private fun hasUsableOriginal(context: Context, slot: Int): Boolean {
        val copy = originalFile(context, slot)
        if (!copy.exists() || copy.length() == 0L) return false
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(copy.path, bounds)
        return bounds.outWidth > 0 && bounds.outHeight > 0
    }

    /** Replaces the pair together; if a later write fails, already-written files are restored or removed. */
    private fun writeFilesTogether(entries: List<Pair<File, ByteArray>>) {
        val backups = entries.map { (file, _) ->
            file to if (file.exists()) file.readBytes() else null
        }
        var written = 0
        try {
            entries.forEach { (file, bytes) ->
                writeAtomic(file, bytes)
                written += 1
            }
        } catch (error: Exception) {
            for (index in 0 until written) {
                val (file, old) = backups[index]
                runCatching {
                    if (old != null) writeAtomic(file, old)
                    else if (file.exists()) check(file.delete())
                }
            }
            throw error
        }
    }

    private fun jpegBytes(bitmap: Bitmap): ByteArray =
        ByteArrayOutputStream().use { output ->
            check(bitmap.compress(Bitmap.CompressFormat.JPEG, 90, output))
            output.toByteArray()
        }

    /**
     * Crops [source] for [aspect] and persists the rendered photo plus, only when needed,
     * a normalized source copy. Neither the slot map nor crop state changes unless writing succeeds.
     */
    fun save(
        context: Context,
        slot: Int?,
        source: Bitmap,
        sourceChanged: Boolean,
        aspect: Float,
        state: NiuDashCropState,
    ): Int {
        load(context)
        val safeAspect = aspect.takeIf { it.isFinite() && it > 0f } ?: NIU_DASH_CROP_FALLBACK_ASPECT
        val geometry = niuDashCropGeometry(source.width, source.height, safeAspect, 1f, state)
        val (outputWidth, outputHeight) = niuDashCropOutputSize(geometry.sourceWidth, geometry.sourceHeight)
        val output = Bitmap.createBitmap(outputWidth, outputHeight, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(output)
        val paint = Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG)
        val sourceRect = RectF(
            geometry.sourceLeft,
            geometry.sourceTop,
            geometry.sourceLeft + geometry.sourceWidth,
            geometry.sourceTop + geometry.sourceHeight,
        )
        val destinationRect = RectF(0f, 0f, outputWidth.toFloat(), outputHeight.toFloat())
        val matrix = Matrix()
        matrix.setRectToRect(sourceRect, destinationRect, Matrix.ScaleToFit.FILL)
        canvas.drawBitmap(source, matrix, paint)
        val croppedBytes = jpegBytes(output)
        synchronized(lock) {
            val targetSlot = slot ?: niuDashNextPhotoSlot(photos.value.keys)
                ?: throw IllegalStateException("自定义背景已满（3/3）")
            require(targetSlot in NIU_DASH_CUSTOM_SCENES)
            val needsOriginal = slot == null || sourceChanged || !hasUsableOriginal(context, targetSlot)
            val entries = buildList {
                add(photoFile(context, targetSlot) to croppedBytes)
                if (needsOriginal) add(originalFile(context, targetSlot) to jpegBytes(source))
            }
            writeFilesTogether(entries)
            photos.value = photos.value + (targetSlot to output)
            saveCropState(context, targetSlot, NiuDashCropState(geometry.centerX, geometry.centerY, geometry.zoom))
            return targetSlot
        }
    }

    fun remove(context: Context, slot: Int) {
        if (slot !in NIU_DASH_CUSTOM_SCENES) return
        synchronized(lock) {
            val files = listOf(photoFile(context, slot), originalFile(context, slot))
            files.forEach { file -> check(!file.exists() || file.delete()) }
            photos.value = photos.value - slot
            clearCropState(context, slot)
        }
    }
}

private data class DashPhotoEditor(
    val slot: Int?,
    val source: Bitmap,
    val state: NiuDashCropState,
)

@Composable
internal fun NiuDashPhotoPicker(selected: Int, targetWidth: Int = 0, targetHeight: Int = 0) {
    val context = LocalContext.current
    val photos by NiuDashPhotos.images.collectAsState()
    val scope = rememberCoroutineScope()
    var loading by remember { mutableStateOf(true) }
    var busy by remember { mutableStateOf(false) }
    var importing by remember { mutableStateOf(false) }
    var removing by remember { mutableStateOf<Int?>(null) }
    var editor by remember { mutableStateOf<DashPhotoEditor?>(null) }
    val targetAspect = niuDashPhotoTargetAspect(targetWidth.toFloat(), targetHeight.toFloat())

    LaunchedEffect(context) {
        withContext(Dispatchers.IO) { NiuDashPhotos.load(context) }
        loading = false
    }

    fun select(slot: Int) {
        NiuDashPrefs.setOptions(context, NiuDashPrefs.options.value.copy(scene = slot))
    }

    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
        if (uri == null || importing) return@rememberLauncherForActivityResult
        importing = true
        scope.launch {
            val decoded = withContext(Dispatchers.IO) {
                runCatching { NiuDashPhotos.decodeUri(context, uri) }.getOrNull()
            }
            importing = false
            when {
                decoded == null -> NiuToast.makeText(
                    context, "无法读取图片，请重试或选择其他图片", Toast.LENGTH_SHORT,
                ).show()
                niuDashNextPhotoSlot(photos.keys) == null -> NiuToast.makeText(
                    context, "自定义背景已满（3/3）", Toast.LENGTH_SHORT,
                ).show()
                else -> editor = DashPhotoEditor(slot = null, source = decoded, state = NiuDashCropState())
            }
        }
    }

    fun launchPicker() {
        if (!loading && !busy && !importing && niuDashNextPhotoSlot(photos.keys) != null) {
            picker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly))
        }
    }

    fun editPhoto(slot: Int) {
        if (busy) return
        busy = true
        scope.launch {
            val original = withContext(Dispatchers.IO) {
                runCatching { NiuDashPhotos.original(context, slot) }.getOrNull()
            }
            busy = false
            if (original == null) {
                NiuToast.makeText(context, "无法读取自定义背景，请重试", Toast.LENGTH_SHORT).show()
            } else {
                editor = DashPhotoEditor(
                    slot = slot,
                    source = original,
                    state = NiuDashPhotos.cropState(context, slot),
                )
            }
        }
    }

    val existingSlots = NIU_DASH_CUSTOM_SCENES.filter { photos[it] != null }
    val showUpload = existingSlots.size < 3
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        existingSlots.forEach { slot ->
            val bitmap = photos.getValue(slot)
            val chosen = selected == slot
            val shape = RoundedCornerShape(9.dp)
            Box(
                Modifier.weight(1f).aspectRatio(NIU_DASH_BACKGROUND_THUMBNAIL_ASPECT)
                    .clip(shape)
                    .border(
                        if (chosen) 2.dp else 1.dp,
                        if (chosen) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outlineVariant,
                        shape,
                    )
                    .selectable(selected = chosen, enabled = !busy, role = Role.RadioButton) {
                        select(slot)
                    }
                    .semantics { contentDescription = NiuLoc.tr("自定义背景 ${slot - 2}") },
            ) {
                Image(
                    bitmap.asImageBitmap(),
                    contentDescription = null,
                    modifier = Modifier.fillMaxSize(),
                    contentScale = ContentScale.Crop,
                )
                BoxWithConstraints(Modifier.fillMaxSize()) {
                    val diameter = minOf(maxWidth * 0.35f, 42.dp)
                    val gap = minOf(maxWidth * 0.10f, 12.dp)
                    val iconSize = diameter * 0.56f
                    Row(
                        Modifier.align(Alignment.Center),
                        horizontalArrangement = Arrangement.spacedBy(gap),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        DashPhotoOverlayButton(
                            icon = Icons.Outlined.Edit,
                            description = "编辑自定义背景 ${slot - 2}",
                            enabled = !busy,
                            diameter = diameter,
                            iconSize = iconSize,
                        ) { editPhoto(slot) }
                        DashPhotoOverlayButton(
                            icon = Icons.Outlined.Delete,
                            description = "删除自定义背景 ${slot - 2}",
                            enabled = !busy,
                            diameter = diameter,
                            iconSize = iconSize,
                        ) { removing = slot }
                    }
                }
            }
        }
        if (showUpload) {
            val accent = MaterialTheme.colorScheme.primary
            val outline = MaterialTheme.colorScheme.outlineVariant
            Box(
                Modifier.weight(1f).aspectRatio(NIU_DASH_BACKGROUND_THUMBNAIL_ASPECT)
                    .clip(RoundedCornerShape(9.dp))
                    .drawBehind {
                        val inset = 0.5.dp.toPx()
                        drawRoundRect(
                            color = outline,
                            topLeft = Offset(inset, inset),
                            size = Size(size.width - inset * 2, size.height - inset * 2),
                            style = Stroke(
                                width = 1.dp.toPx(),
                                pathEffect = PathEffect.dashPathEffect(
                                    floatArrayOf(4.dp.toPx(), 3.dp.toPx()),
                                ),
                            ),
                            cornerRadius = CornerRadius(8.5.dp.toPx()),
                        )
                    }
                    .clickable(
                        enabled = !loading && !busy && !importing,
                    ) { launchPicker() }
                    .semantics { contentDescription = NiuLoc.tr("上传自定义背景") },
                contentAlignment = Alignment.Center,
            ) {
                val labelSize = with(LocalDensity.current) { 12.dp.toSp() }
                val labelLineHeight = with(LocalDensity.current) { 15.dp.toSp() }
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                    modifier = Modifier.padding(horizontal = 4.dp),
                ) {
                    if (loading || importing) {
                        CircularProgressIndicator(
                            Modifier.size(22.dp),
                            strokeWidth = 2.dp,
                            color = accent,
                        )
                    } else {
                        NiuDashUploadGlyph(
                            color = accent,
                            modifier = Modifier.size(22.dp),
                        )
                    }
                    Text(
                        "上传",
                        fontSize = labelSize,
                        lineHeight = labelLineHeight,
                        fontWeight = FontWeight.Medium,
                        color = accent,
                        maxLines = 1,
                        softWrap = false,
                    )
                }
            }
        }
        repeat((3 - existingSlots.size - if (showUpload) 1 else 0).coerceAtLeast(0)) {
            Spacer(Modifier.weight(1f).aspectRatio(NIU_DASH_BACKGROUND_THUMBNAIL_ASPECT))
        }
    }

    editor?.let { current ->
        NiuDashPhotoCropDialog(
            slot = current.slot,
            source = current.source,
            initialState = current.state,
            targetAspect = targetAspect,
            onDismiss = { editor = null },
            onApplied = { savedSlot ->
                editor = null
                if (current.slot == null || selected == savedSlot) select(savedSlot)
            },
        )
    }

    removing?.let { slot ->
        AlertDialog(
            onDismissRequest = { if (!busy) removing = null },
            title = { Text("删除这张自定义背景？") },
            text = { Text("不会删除相册中的原图。") },
            confirmButton = {
                TextButton(enabled = !busy, onClick = {
                    val target = removing ?: return@TextButton
                    if (busy) return@TextButton
                    removing = null
                    busy = true
                    scope.launch {
                        val ok = runCatching {
                            withContext(Dispatchers.IO) {
                                NiuDashPhotos.remove(context, target)
                                if (NiuDashPrefs.options.value.scene == target) {
                                    NiuDashPrefs.setOptions(
                                        context,
                                        NiuDashPrefs.options.value.copy(scene = NIU_DASH_SCENE_SNOW),
                                    )
                                }
                            }
                        }.isSuccess
                        busy = false
                        if (!ok) {
                            NiuToast.makeText(context, "无法删除自定义背景，请重试", Toast.LENGTH_SHORT).show()
                        }
                    }
                }) { Text("删除") }
            },
            dismissButton = {
                TextButton(enabled = !busy, onClick = { removing = null }) { Text("取消") }
            },
        )
    }
}

@Composable
private fun NiuDashUploadGlyph(color: Color, modifier: Modifier = Modifier) {
    ComposeCanvas(modifier = modifier) {
        val unit = size.minDimension / 24f
        val stroke = Stroke(
            width = 1.8f * unit,
            cap = StrokeCap.Round,
            join = StrokeJoin.Round,
        )
        val frame = Path().apply {
            moveTo(14.5f * unit, 4f * unit)
            lineTo(5.5f * unit, 4f * unit)
            quadraticTo(3f * unit, 4f * unit, 3f * unit, 6.5f * unit)
            lineTo(3f * unit, 16.5f * unit)
            quadraticTo(3f * unit, 19f * unit, 5.5f * unit, 19f * unit)
            lineTo(18.5f * unit, 19f * unit)
            quadraticTo(21f * unit, 19f * unit, 21f * unit, 16.5f * unit)
            lineTo(21f * unit, 9.5f * unit)
        }
        drawPath(frame, color = color, style = stroke)
        val mountain = Path().apply {
            moveTo(6.2f * unit, 15.7f * unit)
            lineTo(9.8f * unit, 11.4f * unit)
            lineTo(12.4f * unit, 14.1f * unit)
            lineTo(14.4f * unit, 12.1f * unit)
            lineTo(17.8f * unit, 15.7f * unit)
        }
        drawPath(mountain, color = color, style = stroke)
        val plus = Path().apply {
            moveTo(16.4f * unit, 5.4f * unit)
            lineTo(21.8f * unit, 5.4f * unit)
            moveTo(19.1f * unit, 2.7f * unit)
            lineTo(19.1f * unit, 8.1f * unit)
        }
        drawPath(plus, color = color, style = stroke)
    }
}

@Composable
private fun DashPhotoOverlayButton(
    icon: ImageVector,
    description: String,
    enabled: Boolean,
    diameter: Dp,
    iconSize: Dp,
    onClick: () -> Unit,
) {
    Box(
        Modifier.size(diameter).clip(CircleShape)
            .background(Color.Black.copy(alpha = 0.62f))
            .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
            .semantics { contentDescription = NiuLoc.tr(description) },
        contentAlignment = Alignment.Center,
    ) {
        Icon(icon, contentDescription = null, tint = Color.White, modifier = Modifier.size(iconSize))
    }
}

@Composable
private fun NiuDashPhotoCropDialog(
    slot: Int?,
    source: Bitmap,
    initialState: NiuDashCropState,
    targetAspect: Float,
    onDismiss: () -> Unit,
    onApplied: (Int) -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val initialSource = remember { source }
    var sourceBitmap by remember { mutableStateOf(source) }
    var cropState by remember { mutableStateOf(initialState) }
    var saving by remember { mutableStateOf(false) }
    var reimporting by remember { mutableStateOf(false) }
    val aspect = targetAspect.takeIf { it.isFinite() && it > 0f } ?: NIU_DASH_CROP_FALLBACK_ASPECT
    val sourceImage = remember(sourceBitmap) { sourceBitmap.asImageBitmap() }

    val reimportPicker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
        if (uri == null) {
            reimporting = false
            return@rememberLauncherForActivityResult
        }
        scope.launch {
            val decoded = withContext(Dispatchers.IO) {
                runCatching { NiuDashPhotos.decodeUri(context, uri) }.getOrNull()
            }
            reimporting = false
            if (decoded == null) {
                NiuToast.makeText(context, "无法读取图片，请重试或选择其他图片", Toast.LENGTH_SHORT).show()
            } else {
                sourceBitmap = decoded
                cropState = NiuDashCropState()
            }
        }
    }

    Dialog(
        onDismissRequest = { if (!saving && !reimporting) onDismiss() },
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        Surface(modifier = Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            Column(
                modifier = Modifier.fillMaxSize().safeDrawingPadding().padding(horizontal = 16.dp, vertical = 12.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Text(
                    "编辑图片",
                    style = MaterialTheme.typography.titleLarge,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.onSurface,
                )
                Text(
                    "拖动图片调整位置，双指或滑杆缩放；裁剪比例与当前仪表输出一致。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Box(
                    Modifier.fillMaxWidth().weight(1f)
                        .clip(RoundedCornerShape(12.dp))
                        .background(Color.Black),
                ) {
                    ComposeCanvas(
                        modifier = Modifier.fillMaxSize().pointerInput(sourceBitmap, aspect) {
                            detectTransformGestures { centroid, pan, zoom, _ ->
                                if (saving || reimporting) return@detectTransformGestures
                                val frame = niuDashCropFrame(size.width.toFloat(), size.height.toFloat(), aspect)
                                val current = niuDashCropGeometry(
                                    sourceBitmap.width,
                                    sourceBitmap.height,
                                    frame.width,
                                    frame.height,
                                    cropState,
                                )
                                val focusX = (centroid.x - frame.left).coerceIn(0f, frame.width)
                                val focusY = (centroid.y - frame.top).coerceIn(0f, frame.height)
                                cropState = niuDashCropApplyGesture(current, pan.x, pan.y, zoom, focusX, focusY)
                            }
                        },
                    ) {
                        val frame = niuDashCropFrame(size.width, size.height, aspect)
                        val geometry = niuDashCropGeometry(
                            sourceBitmap.width,
                            sourceBitmap.height,
                            frame.width,
                            frame.height,
                            cropState,
                        )
                        drawImage(
                            image = sourceImage,
                            dstOffset = IntOffset(
                                (frame.left + geometry.offsetX).roundToInt(),
                                (frame.top + geometry.offsetY).roundToInt(),
                            ),
                            dstSize = IntSize(
                                geometry.displayWidth.roundToInt().coerceAtLeast(1),
                                geometry.displayHeight.roundToInt().coerceAtLeast(1),
                            ),
                            filterQuality = FilterQuality.High,
                        )
                        val dim = Color.Black.copy(alpha = 0.55f)
                        drawRect(dim, topLeft = Offset(0f, 0f), size = Size(size.width, frame.top))
                        drawRect(
                            dim,
                            topLeft = Offset(0f, frame.top + frame.height),
                            size = Size(size.width, (size.height - frame.top - frame.height).coerceAtLeast(0f)),
                        )
                        drawRect(dim, topLeft = Offset(0f, frame.top), size = Size(frame.left, frame.height))
                        drawRect(
                            dim,
                            topLeft = Offset(frame.left + frame.width, frame.top),
                            size = Size((size.width - frame.left - frame.width).coerceAtLeast(0f), frame.height),
                        )
                        drawRect(
                            color = Color.White,
                            topLeft = Offset(frame.left, frame.top),
                            size = Size(frame.width, frame.height),
                            style = Stroke(width = 2.dp.toPx()),
                        )
                        val gridColor = Color.White.copy(alpha = 0.55f)
                        val gridWidth = 1.dp.toPx()
                        for (index in 1..2) {
                            val x = frame.left + frame.width * index / 3f
                            val y = frame.top + frame.height * index / 3f
                            drawLine(
                                gridColor,
                                Offset(x, frame.top),
                                Offset(x, frame.top + frame.height),
                                gridWidth,
                            )
                            drawLine(
                                gridColor,
                                Offset(frame.left, y),
                                Offset(frame.left + frame.width, y),
                                gridWidth,
                            )
                        }
                        val markLength = minOf(frame.width, frame.height) * 0.14f
                        val markWidth = 3.dp.toPx()
                        val left = frame.left
                        val top = frame.top
                        val right = frame.left + frame.width
                        val bottom = frame.top + frame.height
                        drawLine(Color.White, Offset(left, top), Offset(left + markLength, top), markWidth)
                        drawLine(Color.White, Offset(left, top), Offset(left, top + markLength), markWidth)
                        drawLine(Color.White, Offset(right, top), Offset(right - markLength, top), markWidth)
                        drawLine(Color.White, Offset(right, top), Offset(right, top + markLength), markWidth)
                        drawLine(Color.White, Offset(left, bottom), Offset(left + markLength, bottom), markWidth)
                        drawLine(Color.White, Offset(left, bottom), Offset(left, bottom - markLength), markWidth)
                        drawLine(Color.White, Offset(right, bottom), Offset(right - markLength, bottom), markWidth)
                        drawLine(Color.White, Offset(right, bottom), Offset(right, bottom - markLength), markWidth)
                    }
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(
                        "缩放",
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Slider(
                        value = cropState.zoom.coerceIn(1f, NIU_DASH_CROP_MAX_ZOOM),
                        onValueChange = { if (!saving && !reimporting) cropState = cropState.copy(zoom = it) },
                        valueRange = 1f..NIU_DASH_CROP_MAX_ZOOM,
                        modifier = Modifier.weight(1f),
                        enabled = !saving && !reimporting,
                    )
                    TextButton(
                        onClick = { if (!saving && !reimporting) cropState = NiuDashCropState() },
                        enabled = !saving && !reimporting,
                    ) { Text("重置") }
                }
                OutlinedButton(
                    onClick = {
                        if (!saving && !reimporting) {
                            reimporting = true
                            reimportPicker.launch(
                                PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly),
                            )
                        }
                    },
                    enabled = !saving && !reimporting,
                    modifier = Modifier.fillMaxWidth().heightIn(min = 44.dp),
                    shape = RoundedCornerShape(12.dp),
                ) {
                    if (reimporting) {
                        CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                        Spacer(Modifier.width(8.dp))
                    }
                    Text(if (reimporting) "正在读取…" else "重新上传图片")
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    OutlinedButton(
                        onClick = onDismiss,
                        enabled = !saving && !reimporting,
                        modifier = Modifier.weight(1f).heightIn(min = 44.dp),
                        shape = RoundedCornerShape(12.dp),
                    ) { Text("取消") }
                    Button(
                        onClick = {
                            if (saving || reimporting) return@Button
                            saving = true
                            val snapshotState = cropState
                            val snapshotSource = sourceBitmap
                            val sourceChanged = snapshotSource !== initialSource
                            val targetSlot = slot
                            scope.launch {
                                val result = withContext(Dispatchers.IO) {
                                    try {
                                        Result.success(
                                            NiuDashPhotos.save(
                                                context = context,
                                                slot = targetSlot,
                                                source = snapshotSource,
                                                sourceChanged = sourceChanged,
                                                aspect = aspect,
                                                state = snapshotState,
                                            ),
                                        )
                                    } catch (cancelled: CancellationException) {
                                        throw cancelled
                                    } catch (error: Exception) {
                                        Result.failure(error)
                                    }
                                }
                                result.onSuccess { savedSlot ->
                                    saving = false
                                    onApplied(savedSlot)
                                }.onFailure {
                                    saving = false
                                    NiuToast.makeText(
                                        context, "无法保存自定义背景，请重试", Toast.LENGTH_SHORT,
                                    ).show()
                                }
                            }
                        },
                        enabled = !saving && !reimporting,
                        modifier = Modifier.weight(1f).heightIn(min = 44.dp),
                        shape = RoundedCornerShape(12.dp),
                    ) {
                        if (saving) {
                            CircularProgressIndicator(
                                Modifier.size(18.dp),
                                strokeWidth = 2.dp,
                                color = MaterialTheme.colorScheme.onPrimary,
                            )
                            Spacer(Modifier.width(8.dp))
                            Text("正在保存…")
                        } else {
                            Text("应用")
                        }
                    }
                }
            }
        }
    }
}
