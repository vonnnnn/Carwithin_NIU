package com.example.carwithin

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.net.Uri
import android.util.AtomicFile
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

internal fun niuDashNextPhotoSlot(used: Set<Int>) = NIU_DASH_CUSTOM_SCENES.firstOrNull { it !in used }

/** Stable slots keep a different selected photo in place when an earlier one is removed. */
internal object NiuDashPhotos {
    private val photos = MutableStateFlow<Map<Int, Bitmap>>(emptyMap())
    val images = photos.asStateFlow()
    private var loaded = false

    private fun file(context: Context, slot: Int): File {
        require(slot in NIU_DASH_CUSTOM_SCENES)
        return File(context.noBackupFilesDir, "dashboard-$slot.jpg")
    }

    @Synchronized fun load(context: Context) {
        if (loaded) return
        photos.value = NIU_DASH_CUSTOM_SCENES.mapNotNull { slot ->
            val file = file(context, slot)
            if (!file.exists()) return@mapNotNull null
            BitmapFactory.decodeFile(file.path)?.let { slot to it }
        }.toMap()
        loaded = true
    }

    private fun decode(context: Context, uri: Uri): Bitmap {
        fun stream() = requireNotNull(context.contentResolver.openInputStream(uri))
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        stream().use { BitmapFactory.decodeStream(it, null, bounds) }
        require(bounds.outWidth > 0 && bounds.outHeight > 0)
        val options = BitmapFactory.Options().apply {
            while (maxOf(bounds.outWidth, bounds.outHeight) / inSampleSize > 1600) inSampleSize *= 2
        }
        val bitmap = requireNotNull(stream().use { BitmapFactory.decodeStream(it, null, options) })
        val orientation = runCatching {
            stream().use { ExifInterface(it).getAttributeInt(ExifInterface.TAG_ORIENTATION, 1) }
        }.getOrDefault(1)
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

    @Synchronized fun add(context: Context, uri: Uri): Int {
        load(context)
        val slot = checkNotNull(niuDashNextPhotoSlot(photos.value.keys))
        val bitmap = decode(context, uri)
        val target = AtomicFile(file(context, slot))
        val stream = target.startWrite()
        try {
            check(bitmap.compress(Bitmap.CompressFormat.JPEG, 90, stream))
            target.finishWrite(stream)
        } catch (error: Exception) {
            target.failWrite(stream)
            throw error
        }
        photos.value = photos.value + (slot to bitmap)
        return slot
    }

    @Synchronized fun remove(context: Context, slot: Int) {
        val file = file(context, slot)
        check(!file.exists() || file.delete())
        photos.value = photos.value - slot
    }
}

@Composable
internal fun NiuDashPhotoPicker(selected: Int) {
    val context = LocalContext.current
    val photos by NiuDashPhotos.images.collectAsState()
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(true) }
    var removing by remember { mutableStateOf<Int?>(null) }
    LaunchedEffect(context) {
        withContext(Dispatchers.IO) { NiuDashPhotos.load(context) }
        busy = false
    }
    fun select(slot: Int) {
        NiuDashPrefs.setOptions(context, NiuDashPrefs.options.value.copy(scene = slot))
    }
    fun change(action: () -> Int?) {
        busy = true
        scope.launch {
            try {
                // Save the selection together with the file even if the page closes mid-import.
                withContext(Dispatchers.IO) { action()?.let { select(it) } }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                Toast.makeText(context, "无法更新自定义背景，请重试", Toast.LENGTH_SHORT).show()
            } finally {
                busy = false
            }
        }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
        if (uri != null) change { NiuDashPhotos.add(context, uri) }
    }
    OutlinedButton(
        onClick = { picker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) },
        enabled = !busy && niuDashNextPhotoSlot(photos.keys) != null,
        modifier = Modifier.fillMaxWidth(),
        shape = RoundedCornerShape(10.dp),
    ) {
        Text(when {
            busy -> "正在处理…"
            photos.size == 3 -> "自定义背景已满（3/3）"
            else -> "＋ 添加自定义背景（${photos.size}/3）"
        })
    }
    if (photos.isNotEmpty()) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            photos.toSortedMap().forEach { (slot, bitmap) ->
                val chosen = selected == slot
                val shape = RoundedCornerShape(9.dp)
                Column(Modifier.weight(1f)) {
                    Image(
                        bitmap.asImageBitmap(), "自定义背景 ${slot - 2}",
                        Modifier.fillMaxWidth().aspectRatio(1f / 0.45f)
                            .border(if (chosen) 2.dp else 1.dp,
                                if (chosen) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outlineVariant, shape)
                            .clip(shape).selectable(chosen, enabled = !busy, role = Role.RadioButton) { select(slot) },
                        contentScale = ContentScale.Crop,
                    )
                    TextButton({ removing = slot }, Modifier.fillMaxWidth(), enabled = !busy) {
                        Text("移除", color = MaterialTheme.colorScheme.error)
                    }
                }
            }
            repeat(3 - photos.size) { Spacer(Modifier.weight(1f)) }
        }
    }
    removing?.let { slot ->
        AlertDialog(
            onDismissRequest = { removing = null },
            title = { Text("移除这张自定义背景？") },
            text = { Text("不会删除相册中的原图。") },
            confirmButton = {
                TextButton(onClick = {
                    removing = null
                    change {
                        NiuDashPhotos.remove(context, slot)
                        if (NiuDashPrefs.options.value.scene == slot) NIU_DASH_SCENE_SNOW else null
                    }
                }) { Text("移除") }
            },
            dismissButton = { TextButton({ removing = null }) { Text("取消") } },
        )
    }
}
