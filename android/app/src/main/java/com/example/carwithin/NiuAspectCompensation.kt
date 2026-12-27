package com.example.carwithin

import kotlin.math.min
import kotlin.math.roundToInt

internal const val NIU_ASPECT_MIN_PERCENT = 50
internal const val NIU_ASPECT_MAX_PERCENT = 150
internal const val NIU_ASPECT_DEFAULT_PERCENT = 100
internal const val NIU_ASPECT_NXT_HYPER_HORIZONTAL_PERCENT = 125
internal val niuAspectPercentOptions: List<Int> =
    (NIU_ASPECT_MIN_PERCENT..NIU_ASPECT_MAX_PERCENT step 5).toList()

/**
 * NIU Wi-Fi pixel aspect compensation. The encoded/transport size never changes; only the
 * requested CarLife layout and the fixed-output draw geometry are adjusted.
 *
 * For ratio X:Y (horizontalPercent:verticalPercent), the source layout is requested as
 * W*Y/X by H, then drawn into the fixed W×H output using centered FIT with relative scale X:Y.
 * When disabled or when both axes are equal, normal 1:1 FIT behavior is preserved.
 */
internal data class NiuAspectCompensation(
    val enabled: Boolean = false,
    val horizontalPercent: Int = NIU_ASPECT_DEFAULT_PERCENT,
    val verticalPercent: Int = NIU_ASPECT_DEFAULT_PERCENT,
) {
    val horizontalRatio: Double get() = horizontalPercent / 100.0
    val verticalRatio: Double get() = verticalPercent / 100.0

    /** True only when enabled and the axes differ; equal percentages cancel into plain FIT. */
    fun hasEffect(): Boolean = enabled && horizontalPercent != verticalPercent

    fun validationMessage(): String? {
        if (horizontalPercent !in NIU_ASPECT_MIN_PERCENT..NIU_ASPECT_MAX_PERCENT) {
            return "画面比例补偿水平比例需在 50%–150% 之间。"
        }
        if (verticalPercent !in NIU_ASPECT_MIN_PERCENT..NIU_ASPECT_MAX_PERCENT) {
            return "画面比例补偿垂直比例需在 50%–150% 之间。"
        }
        return null
    }

    /** Requested source layout: W*Y/X by H, unscaled. Callers apply their source limits. */
    fun requestedSourceLayout(outputWidth: Int, outputHeight: Int): Pair<Int, Int> {
        val width = outputWidth.coerceAtLeast(1)
        val height = outputHeight.coerceAtLeast(1)
        if (!hasEffect()) return width to height
        val layoutWidth = (width * verticalRatio / horizontalRatio).roundToInt().coerceAtLeast(1)
        return layoutWidth to height
    }

    /** Effective state shown in the settings page and diagnostics. */
    fun effectiveSummary(outputWidth: Int, outputHeight: Int): String {
        val width = outputWidth.coerceAtLeast(1)
        val height = outputHeight.coerceAtLeast(1)
        if (!enabled) {
            return "关闭：按 1:1 居中适配 ${width}×${height}，不裁剪。"
        }
        if (!hasEffect()) {
            return "开启（水平 ${horizontalPercent}% / 垂直 ${verticalPercent}%）：两轴等比，画面与原始一致。"
        }
        val (layoutWidth, layoutHeight) = requestedSourceLayout(width, height)
        return "开启：水平 ${horizontalPercent}% / 垂直 ${verticalPercent}% · " +
            "请求源布局 ${layoutWidth}×${layoutHeight} → 固定输出 ${width}×${height}，居中适配不裁剪。"
    }

    companion object {
        val NONE = NiuAspectCompensation()

        fun defaultFor(model: InstrumentModel, width: Int, height: Int): NiuAspectCompensation =
            if (model == InstrumentModel.NIU_NXT_HYPER && width == 800 && height == 260) {
                NiuAspectCompensation(
                    enabled = true,
                    horizontalPercent = NIU_ASPECT_NXT_HYPER_HORIZONTAL_PERCENT,
                    verticalPercent = NIU_ASPECT_DEFAULT_PERCENT,
                )
            } else {
                NiuAspectCompensation()
            }

        fun defaultFor(model: InstrumentModel): NiuAspectCompensation {
            val (width, height) = niuModelDefaultVideoSize(model)
            return defaultFor(model, width, height)
        }
    }
}

internal fun niuAspectRequestedSourceLayout(
    outputWidth: Int,
    outputHeight: Int,
    compensation: NiuAspectCompensation,
): Pair<Int, Int> = compensation.requestedSourceLayout(outputWidth, outputHeight)

/**
 * Centered FIT geometry in output pixels for the actual decoded source bitmap. Relative scale
 * X:Y is applied first, then the largest uniform factor that keeps the whole picture visible is
 * chosen. If the actual source differs from the requested layout (phone aspect, fixed modes,
 * scaled CarLife canvas), the image is letterboxed instead of cropped, zoomed or stretched twice.
 */
internal fun niuAspectFitRect(
    sourceWidth: Int,
    sourceHeight: Int,
    outputWidth: Int,
    outputHeight: Int,
    compensation: NiuAspectCompensation,
): FloatArray {
    require(sourceWidth > 0 && sourceHeight > 0) { "源尺寸无效" }
    val outW = outputWidth.coerceAtLeast(1).toDouble()
    val outH = outputHeight.coerceAtLeast(1).toDouble()
    val active = compensation.hasEffect()
    val x = if (active) compensation.horizontalRatio else 1.0
    val y = if (active) compensation.verticalRatio else 1.0
    val scale = min(outW / (sourceWidth * x), outH / (sourceHeight * y))
    val drawnWidth = sourceWidth * x * scale
    val drawnHeight = sourceHeight * y * scale
    val left = (outW - drawnWidth) / 2.0
    val top = (outH - drawnHeight) / 2.0
    return floatArrayOf(
        left.toFloat(),
        top.toFloat(),
        (left + drawnWidth).toFloat(),
        (top + drawnHeight).toFloat(),
    )
}
