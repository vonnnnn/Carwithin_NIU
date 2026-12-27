package com.example.carwithin

import com.example.carwithin.LocalizedText as Text
import androidx.compose.material3.Text as RawText

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp

internal data class OutputDisplayArea(val left: Int = 0, val right: Int = 0, val top: Int = 0, val bottom: Int = 0) {
    fun encode() = "$left,$right,$top,$bottom"

    fun bounded(width: Int, height: Int): OutputDisplayArea {
        val left = left.coerceIn(0, width - MIN_SIZE)
        val top = top.coerceIn(0, height - MIN_SIZE)
        return OutputDisplayArea(left, right.coerceIn(0, width - MIN_SIZE - left),
            top, bottom.coerceIn(0, height - MIN_SIZE - top))
    }

    companion object {
        const val MIN_SIZE = 64
        fun decode(value: String?): OutputDisplayArea {
            val margins = value?.split(",")?.mapNotNull(String::toIntOrNull)
            return if (margins?.size == 4) OutputDisplayArea(margins[0], margins[1], margins[2], margins[3])
            else OutputDisplayArea()
        }
    }
}

internal fun defaultOutputDisplayArea(model: InstrumentModel): OutputDisplayArea = when (model) {
    InstrumentModel.ZEEHO_AE5I -> OutputDisplayArea(top = 58, bottom = 58)
    InstrumentModel.KOVE_800X_HARD -> OutputDisplayArea(bottom = 30)
    else -> OutputDisplayArea()
}

/** Render in output pixels. Clip as well as translate because drawColor and maps can fill the canvas. */
internal inline fun OutputDisplayArea.drawInside(
    canvas: android.graphics.Canvas, width: Int, height: Int, draw: (Int, Int) -> Unit,
) {
    val w = width - left - right
    val h = height - top - bottom
    val checkpoint = canvas.save()
    try {
        canvas.translate(left.toFloat(), top.toFloat())
        canvas.clipRect(0, 0, w, h)
        draw(w, h)
    } finally {
        canvas.restoreToCount(checkpoint)
    }
}

internal const val NIU_DEFAULT_TOP_MARGIN = 48
internal const val NIU_DEFAULT_MIN_SIDE = 320

/**
 * NX Wind Pro (32 px) and NX Hyper (48 px) top inset is applied only when the 320 px
 * minimum-side rule still fits. U3 Pro keeps its 480×192 frame full so source scaling
 * to the minimum short side never loses content. NX Pro reserves its bottom strip.
 */
internal fun niuDefaultDisplayArea(model: InstrumentModel, width: Int, height: Int): OutputDisplayArea {
    val inset = when (model) {
        InstrumentModel.NIU_NX_PRO_2025 -> return OutputDisplayArea(
            bottom = (height - NIU_DEFAULT_MIN_SIDE).coerceIn(0, 16),
        ).bounded(width, height)
        InstrumentModel.NIU_OS_FIVE -> 32
        InstrumentModel.NIU_NX_HYPER -> NIU_DEFAULT_TOP_MARGIN
        else -> return defaultOutputDisplayArea(model).bounded(width, height)
    }
    val top = if (height >= NIU_DEFAULT_MIN_SIDE + inset) inset else 0
    return OutputDisplayArea(top = top).bounded(width, height)
}

/** NX Hyper / U3 Pro margins are model-scoped; U3 keeps its legacy 480×192 key. */
internal fun niuDisplayAreaKey(model: InstrumentModel, settings: NiuSettings): String {
    if (model == InstrumentModel.NIU_NX_HYPER || model == InstrumentModel.NIU_U3_2026) {
        if (model == InstrumentModel.NIU_U3_2026 && settings.width == 480 && settings.height == 192) {
            return "output_area_${model.name}"
        }
        return "output_area_${model.name}_${settings.width}x${settings.height}"
    }
    val profile = model.profile
    return if (profile != null && settings.width == profile.width() && settings.height == profile.height())
        "output_area_${model.name}"
    else "output_area_niu_${settings.width}x${settings.height}"
}

@Composable
internal fun OutputDisplayAreaDialog(
    model: InstrumentModel,
    initial: OutputDisplayArea,
    imported: VehicleProfile? = null,
    dismiss: () -> Unit,
    apply: (OutputDisplayArea) -> Unit,
    profile: StreamProfile = imported?.profile ?: requireNotNull(model.profile),
    summary: String? = null,
) {
    val width = profile.width()
    val height = profile.height()
    var area by remember(model, initial, profile) { mutableStateOf(initial) }
    val green = MaterialTheme.colorScheme.tertiary
    NiuSettingsScreen(
        onDismissRequest = dismiss,
        title = { RawText(NiuLoc.tr("显示区域 · ") + (imported?.name ?: NiuLoc.tr(model.title))) },
        text = {
            Column(
                Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                if (summary != null) {
                    RawText(summary, style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                BoxWithConstraints(
                    Modifier.fillMaxWidth().heightIn(max = 260.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    val ratio = width.toFloat() / height.coerceAtLeast(1)
                    val heightLimit = if (maxHeight < 260.dp) maxHeight else 260.dp
                    var previewWidth = maxWidth
                    var previewHeight = previewWidth / ratio
                    if (previewHeight > heightLimit) {
                        previewHeight = heightLimit
                        previewWidth = previewHeight * ratio
                    }
                    Canvas(Modifier.size(previewWidth, previewHeight)) {
                        val x = size.width / width
                        val y = size.height / height
                        drawRect(Color.Black)
                        drawRect(green, Offset(area.left * x, area.top * y),
                            Size((width - area.left - area.right) * x, (height - area.top - area.bottom) * y))
                    }
                }
                MarginControl("左", area.left, width - area.right - OutputDisplayArea.MIN_SIZE) { area = area.copy(left = it) }
                MarginControl("右", area.right, width - area.left - OutputDisplayArea.MIN_SIZE) { area = area.copy(right = it) }
                MarginControl("上", area.top, height - area.bottom - OutputDisplayArea.MIN_SIZE) { area = area.copy(top = it) }
                MarginControl("下", area.bottom, height - area.top - OutputDisplayArea.MIN_SIZE) { area = area.copy(bottom = it) }
                TextButton(onClick = { area = niuDefaultDisplayArea(model, width, height) }) { Text("恢复默认") }
            }
        },
        confirmButton = { TextButton(onClick = { apply(area) }) { Text("应用") } },
    )
}

@Composable
private fun MarginControl(label: String, value: Int, maximum: Int, set: (Int) -> Unit) {
    Row {
        RawText(NiuLoc.tr(label) + "  $value px", Modifier.weight(1f).padding(top = 12.dp))
        TextButton(enabled = value > 0, onClick = { set((value - 8).coerceAtLeast(0)) }) { Text("缩小") }
        TextButton(enabled = value < maximum, onClick = { set((value + 8).coerceAtMost(maximum)) }) { Text("增大") }
    }
}
