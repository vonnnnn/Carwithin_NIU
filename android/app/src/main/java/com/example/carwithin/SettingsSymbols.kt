package com.example.carwithin

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.PathBuilder
import androidx.compose.ui.graphics.vector.path
import androidx.compose.ui.unit.dp

internal val IconBlue = Color(0xFF317BE6)
internal val IconIndigo = Color(0xFF584CE2)
internal val IconOrange = Color(0xFFB9500D)
internal val IconRed = Color(0xFFBA3650)
internal val IconPurple = Color(0xFF9E33B7)
internal val IconGreen = Color(0xFF357E46)
internal val IconGray = Color(0xFF686870)
internal val IconTeal = Color(0xFF238293)

/** Reusable line symbols drawn on a 24dp grid with rounded 1.8px strokes. */
internal object SettingsSymbols {
    private fun icon(name: String, block: PathBuilder.() -> Unit): ImageVector =
        ImageVector.Builder(
            name = name,
            defaultWidth = 24.dp,
            defaultHeight = 24.dp,
            viewportWidth = 24f,
            viewportHeight = 24f,
        ).apply {
            path(
                fill = null,
                stroke = SolidColor(Color.White),
                strokeLineWidth = 1.8f,
                strokeLineCap = StrokeCap.Round,
                strokeLineJoin = StrokeJoin.Round,
                pathBuilder = block,
            )
        }.build()

    private fun rotation(clockwise: Boolean) = icon(if (clockwise) "Clockwise" else "CounterClockwise") {
        val endX = if (clockwise) 20f else 4f
        moveTo(endX, 15f)
        arcTo(8.5f, 8.5f, 0f, true, clockwise, endX, 9f)
        moveTo(endX, 3f); lineTo(endX, 9f); lineTo(if (clockwise) 14f else 10f, 9f)
    }

    val Clockwise = rotation(true)
    val CounterClockwise = rotation(false)

    val Width = icon("Width") {
        moveTo(4f, 12f); lineTo(20f, 12f)
        moveTo(4f, 12f); lineTo(8f, 8f)
        moveTo(4f, 12f); lineTo(8f, 16f)
        moveTo(20f, 12f); lineTo(16f, 8f)
        moveTo(20f, 12f); lineTo(16f, 16f)
    }

    val Height = icon("Height") {
        moveTo(12f, 4f); lineTo(12f, 20f)
        moveTo(12f, 4f); lineTo(8f, 8f)
        moveTo(12f, 4f); lineTo(16f, 8f)
        moveTo(12f, 20f); lineTo(8f, 16f)
        moveTo(12f, 20f); lineTo(16f, 16f)
    }

    val Photo = icon("Photo") {
        moveTo(4f, 5f); lineTo(20f, 5f); lineTo(20f, 19f); lineTo(4f, 19f); close()
        moveTo(4f, 16f); lineTo(9f, 11f); lineTo(13f, 15f); lineTo(16f, 12f); lineTo(20f, 16f)
        moveTo(15.5f, 9f); curveTo(16.3f, 9f, 17f, 9.7f, 17f, 10.5f)
        curveTo(17f, 11.3f, 16.3f, 12f, 15.5f, 12f)
        curveTo(14.7f, 12f, 14f, 11.3f, 14f, 10.5f)
        curveTo(14f, 9.7f, 14.7f, 9f, 15.5f, 9f); close()
    }

    val Sliders = icon("Sliders") {
        moveTo(4f, 6f); lineTo(20f, 6f)
        moveTo(9f, 4.5f); lineTo(9f, 7.5f)
        moveTo(4f, 12f); lineTo(20f, 12f)
        moveTo(15f, 10.5f); lineTo(15f, 13.5f)
        moveTo(4f, 18f); lineTo(20f, 18f)
        moveTo(7f, 16.5f); lineTo(7f, 19.5f)
    }

    val Stopwatch = icon("Stopwatch") {
        moveTo(12f, 7f); arcTo(6.5f, 6.5f, 0f, false, true, 12f, 20f)
        arcTo(6.5f, 6.5f, 0f, false, true, 12f, 7f)
        moveTo(12f, 7f); lineTo(12f, 4.5f)
        moveTo(10f, 3f); lineTo(14f, 3f)
        moveTo(18f, 6f); lineTo(19.5f, 4.5f)
        moveTo(12f, 13.5f); lineTo(12f, 10f)
        moveTo(12f, 13.5f); lineTo(15f, 15f)
    }

    val Layers = icon("Layers") {
        moveTo(12f, 3f); lineTo(21f, 8f); lineTo(12f, 13f); lineTo(3f, 8f); close()
        moveTo(3f, 12f); lineTo(12f, 17f); lineTo(21f, 12f)
        moveTo(3f, 16f); lineTo(12f, 21f); lineTo(21f, 16f)
    }

    val ShieldCheck = icon("ShieldCheck") {
        moveTo(12f, 3f); lineTo(19f, 6f); lineTo(19f, 12f)
        curveTo(19f, 16.5f, 16f, 19.5f, 12f, 21f)
        curveTo(8f, 19.5f, 5f, 16.5f, 5f, 12f); lineTo(5f, 6f); close()
        moveTo(9f, 12f); lineTo(11.2f, 14.2f); lineTo(15.5f, 9.8f)
    }

    val RotateCcw = icon("RotateCcw") {
        moveTo(5f, 9f)
        curveTo(6.5f, 5.5f, 11f, 4f, 14.7f, 5.5f)
        curveTo(18.5f, 7f, 20f, 11f, 18.5f, 14.7f)
        curveTo(17f, 18.5f, 13f, 20f, 9.3f, 18.5f)
        curveTo(7f, 17.7f, 5.3f, 16f, 4.5f, 13.5f)
        moveTo(4f, 5f); lineTo(5f, 9f); lineTo(9f, 8f)
    }

    val Speedometer = icon("Speedometer") {
        moveTo(4f, 16f); arcTo(8f, 8f, 0f, false, true, 20f, 16f)
        moveTo(12f, 16f); lineTo(16f, 10f)
        moveTo(12f, 7.5f); lineTo(12f, 9f)
        moveTo(6.5f, 10f); lineTo(7.6f, 11f)
        moveTo(17.5f, 10f); lineTo(16.4f, 11f)
        moveTo(3.5f, 16f); lineTo(5f, 16f)
        moveTo(19f, 16f); lineTo(20.5f, 16f)
    }

    val SkipNext = icon("SkipNext") {
        moveTo(5f, 5f); lineTo(5f, 19f); lineTo(15f, 12f); close()
        moveTo(19f, 5f); lineTo(19f, 19f)
    }

    val Cube = icon("Cube") {
        moveTo(12f, 3f); lineTo(20.5f, 7.5f); lineTo(20.5f, 16.5f)
        lineTo(12f, 21f); lineTo(3.5f, 16.5f); lineTo(3.5f, 7.5f); close()
        moveTo(12f, 12f); lineTo(12f, 21f)
        moveTo(12f, 12f); lineTo(20.5f, 7.5f)
        moveTo(12f, 12f); lineTo(3.5f, 7.5f)
    }

    val Book = icon("Book") {
        moveTo(12f, 6f)
        curveTo(9f, 4f, 5f, 4f, 3f, 5f); lineTo(3f, 19f)
        curveTo(5f, 18f, 9f, 18f, 12f, 20f)
        moveTo(12f, 6f)
        curveTo(15f, 4f, 19f, 4f, 21f, 5f); lineTo(21f, 19f)
        curveTo(19f, 18f, 15f, 18f, 12f, 20f)
        moveTo(12f, 6f); lineTo(12f, 20f)
    }

    val Account = icon("Account") {
        moveTo(12f, 4f); arcTo(4f, 4f, 0f, false, true, 12f, 12f)
        arcTo(4f, 4f, 0f, false, true, 12f, 4f)
        moveTo(4f, 21f); lineTo(4f, 19f)
        curveTo(4f, 16f, 8f, 14f, 12f, 14f)
        curveTo(16f, 14f, 20f, 16f, 20f, 19f); lineTo(20f, 21f)
    }

    val PhoneHotspot = icon("PhoneHotspot") {
        for (radius in listOf(4f, 7.5f, 11f)) {
            val endY = 12f + radius * 0.8660254f
            moveTo(12f - radius / 2, endY)
            arcTo(radius, radius, 0f, true, true, 12f + radius / 2, endY)
        }
        moveTo(11.25f, 12f); lineTo(12.75f, 12f)
    }
    val Wifi = icon("Wifi") {
        moveTo(3.5f, 9.5f); curveTo(7f, 6.5f, 17f, 6.5f, 20.5f, 9.5f)
        moveTo(6.5f, 13f); curveTo(9f, 11f, 15f, 11f, 17.5f, 13f)
        moveTo(9.5f, 16.5f); curveTo(11f, 15.3f, 13f, 15.3f, 14.5f, 16.5f)
        moveTo(12f, 19.3f); lineTo(12.2f, 19.3f)
    }

    val Antenna = icon("Antenna") {
        moveTo(7f, 7f); lineTo(17f, 17f); lineTo(12f, 21f); lineTo(12f, 3f); lineTo(17f, 7f); lineTo(7f, 17f)
    }

    val ShareTriangle = icon("ShareTriangle") {
        moveTo(12f, 15f); lineTo(12f, 4f)
        moveTo(8f, 8f); lineTo(12f, 4f); lineTo(16f, 8f)
        moveTo(6f, 12f); lineTo(6f, 19f); lineTo(18f, 19f); lineTo(18f, 12f)
    }

    val Monitor = icon("Monitor") {
        moveTo(3f, 5f); lineTo(21f, 5f); lineTo(21f, 16f); lineTo(3f, 16f); close()
        moveTo(12f, 16f); lineTo(12f, 20f)
        moveTo(8f, 20f); lineTo(16f, 20f)
    }

    private fun volumeAction(plus: Boolean, doubleTap: Boolean) =
        icon("Volume" + (if (plus) "Up" else "Down") + (if (doubleTap) "Double" else "")) {
            if (doubleTap) {
                moveTo(12f, 3f); arcTo(9f, 9f, 0f, false, true, 12f, 21f)
                arcTo(9f, 9f, 0f, false, true, 12f, 3f)
            } else {
                moveTo(2f, 9f); lineTo(6f, 9f); lineTo(11f, 5f); lineTo(11f, 19f)
                lineTo(6f, 15f); lineTo(2f, 15f); close()
            }
            val x = if (doubleTap) 12f else 18f
            moveTo(x - 3f, 12f); lineTo(x + 3f, 12f)
            if (plus) { moveTo(x, 9f); lineTo(x, 15f) }
        }

    val VolumeUp = volumeAction(plus = true, doubleTap = false)
    val VolumeDown = volumeAction(plus = false, doubleTap = false)
    val DoublePlus = volumeAction(plus = true, doubleTap = true)
    val DoubleMinus = volumeAction(plus = false, doubleTap = true)

    val Speaker = icon("Speaker") {
        moveTo(4f, 9f); lineTo(8f, 9f); lineTo(13f, 5f); lineTo(13f, 19f)
        lineTo(8f, 15f); lineTo(4f, 15f); close()
        moveTo(16f, 9f); curveTo(17.5f, 10.5f, 17.5f, 13.5f, 16f, 15f)
        moveTo(18.5f, 7f); curveTo(21.5f, 10f, 21.5f, 14f, 18.5f, 17f)
    }

    val Stethoscope = icon("Stethoscope") {
        moveTo(6f, 4f); lineTo(6f, 12f)
        curveTo(6f, 16f, 9f, 19f, 12f, 19f)
        curveTo(15f, 19f, 18f, 16f, 18f, 12f); lineTo(18f, 4f)
        moveTo(6f, 8f); lineTo(18f, 8f)
        moveTo(12f, 19f); lineTo(12f, 21f)
        moveTo(9f, 21f); lineTo(15f, 21f)
    }

    val Document = icon("Document") {
        moveTo(6f, 3f); lineTo(14f, 3f); lineTo(19f, 8f); lineTo(19f, 21f); lineTo(6f, 21f); close()
        moveTo(14f, 3f); lineTo(14f, 8f); lineTo(19f, 8f)
        moveTo(9f, 12f); lineTo(16f, 12f)
        moveTo(9f, 16f); lineTo(16f, 16f)
    }

    val Phone = icon("Phone") {
        moveTo(7f, 3f); lineTo(17f, 3f); lineTo(17f, 21f); lineTo(7f, 21f); close()
        moveTo(10f, 18f); lineTo(14f, 18f)
    }

    val Router = icon("Router") {
        moveTo(4f, 14f); lineTo(20f, 14f); lineTo(20f, 20f); lineTo(4f, 20f); close()
        moveTo(7f, 14f); lineTo(7f, 9f)
        moveTo(17f, 14f); lineTo(17f, 9f)
        moveTo(7f, 17f); lineTo(9f, 17f)
        moveTo(12f, 17f); lineTo(14f, 17f)
    }

    val Qr = icon("Qr") {
        moveTo(4f, 4f); lineTo(9f, 4f); lineTo(9f, 9f); lineTo(4f, 9f); close()
        moveTo(15f, 4f); lineTo(20f, 4f); lineTo(20f, 9f); lineTo(15f, 9f); close()
        moveTo(4f, 15f); lineTo(9f, 15f); lineTo(9f, 20f); lineTo(4f, 20f); close()
        moveTo(12f, 4f); lineTo(12f, 8f)
        moveTo(12f, 12f); lineTo(16f, 12f)
        moveTo(15f, 15f); lineTo(20f, 15f); lineTo(20f, 20f); lineTo(15f, 20f); close()
        moveTo(4f, 12f); lineTo(8f, 12f)
        moveTo(12f, 17f); lineTo(12f, 20f)
    }

    val Gamepad = icon("Gamepad") {
        moveTo(7f, 9f); lineTo(17f, 9f)
        curveTo(20f, 9f, 21f, 12f, 21f, 15f)
        curveTo(21f, 18f, 19f, 20f, 17f, 20f)
        curveTo(15f, 20f, 14f, 18f, 13f, 17f)
        lineTo(11f, 17f)
        curveTo(10f, 18f, 9f, 20f, 7f, 20f)
        curveTo(5f, 20f, 3f, 18f, 3f, 15f)
        curveTo(3f, 12f, 4f, 9f, 7f, 9f); close()
        moveTo(8f, 13f); lineTo(8f, 17f)
        moveTo(6f, 15f); lineTo(10f, 15f)
        moveTo(15f, 13f); lineTo(16f, 13f)
        moveTo(15f, 17f); lineTo(16f, 17f)
    }

    val SignalBars = icon("SignalBars") {
        moveTo(5f, 19f); lineTo(5f, 15f)
        moveTo(10f, 19f); lineTo(10f, 12f)
        moveTo(15f, 19f); lineTo(15f, 8f)
        moveTo(20f, 19f); lineTo(20f, 4f)
    }

    val Film = icon("Film") {
        moveTo(4f, 4f); lineTo(20f, 4f); lineTo(20f, 20f); lineTo(4f, 20f); close()
        moveTo(8f, 4f); lineTo(8f, 20f)
        moveTo(16f, 4f); lineTo(16f, 20f)
        moveTo(4f, 8f); lineTo(8f, 8f); moveTo(4f, 12f); lineTo(8f, 12f); moveTo(4f, 16f); lineTo(8f, 16f)
        moveTo(16f, 8f); lineTo(20f, 8f); moveTo(16f, 12f); lineTo(20f, 12f); moveTo(16f, 16f); lineTo(20f, 16f)
    }

    val Car = icon("Car") {
        moveTo(4f, 15f); lineTo(5f, 10f); lineTo(7f, 7f); lineTo(17f, 7f); lineTo(19f, 10f); lineTo(20f, 15f)
        lineTo(20f, 18f); lineTo(4f, 18f); close()
        moveTo(4f, 10f); lineTo(20f, 10f)
        moveTo(7f, 15f); lineTo(8f, 15f)
        moveTo(16f, 15f); lineTo(17f, 15f)
    }

    val Clock = icon("Clock") {
        moveTo(12f, 3f); arcTo(9f, 9f, 0f, false, true, 12f, 21f)
        arcTo(9f, 9f, 0f, false, true, 12f, 3f)
        moveTo(12f, 7f); lineTo(12f, 12f); lineTo(16f, 14f)
    }

    val DoubleArrow = icon("DoubleArrow") {
        moveTo(5f, 9f); curveTo(7f, 5f, 15f, 4f, 19f, 8f)
        moveTo(19f, 8f); lineTo(19f, 4f); moveTo(19f, 8f); lineTo(15f, 8f)
        moveTo(19f, 15f); curveTo(17f, 19f, 9f, 20f, 5f, 16f)
        moveTo(5f, 16f); lineTo(5f, 20f); moveTo(5f, 16f); lineTo(9f, 16f)
    }

    val Wave = icon("Wave") {
        moveTo(3f, 12f); lineTo(7f, 12f); lineTo(9f, 7f); lineTo(12f, 17f)
        lineTo(15f, 10f); lineTo(17f, 12f); lineTo(21f, 12f)
    }

    val Bolt = icon("Bolt") {
        moveTo(13f, 2f); lineTo(4f, 14f); lineTo(11f, 14f); lineTo(10f, 22f); lineTo(20f, 9f)
        lineTo(13f, 9f); close()
    }

    val Refresh = icon("Refresh") {
        moveTo(5f, 9f)
        curveTo(6.5f, 5.5f, 11f, 4f, 14.7f, 5.5f)
        curveTo(18.5f, 7f, 20f, 11f, 18.5f, 14.7f)
        curveTo(17f, 18.5f, 13f, 20f, 9.3f, 18.5f)
        curveTo(7f, 17.7f, 5.3f, 16f, 4.5f, 13.5f)
        moveTo(4f, 5f); lineTo(5f, 9f); lineTo(9f, 8f)
    }

    val Compass = icon("Compass") {
        moveTo(12f, 3f); arcTo(9f, 9f, 0f, false, true, 12f, 21f)
        arcTo(9f, 9f, 0f, false, true, 12f, 3f)
        moveTo(15.5f, 8.5f); lineTo(13.5f, 13.5f); lineTo(8.5f, 15.5f); lineTo(10.5f, 10.5f); close()
    }

    val Repeat = icon("Repeat") {
        moveTo(5f, 10f); lineTo(5f, 7f); lineTo(19f, 7f); lineTo(19f, 11f)
        moveTo(19f, 14f); lineTo(19f, 17f); lineTo(5f, 17f); lineTo(5f, 13f)
        moveTo(8f, 4f); lineTo(5f, 7f); lineTo(8f, 10f)
        moveTo(16f, 14f); lineTo(19f, 17f); lineTo(16f, 20f)
    }

    val Key = icon("Key") {
        moveTo(8f, 8f); arcTo(4f, 4f, 0f, false, true, 8f, 16f)
        arcTo(4f, 4f, 0f, false, true, 8f, 8f)
        moveTo(12f, 12f); lineTo(21f, 12f)
        moveTo(17f, 12f); lineTo(17f, 15f)
        moveTo(20f, 12f); lineTo(20f, 14f)
    }

    val Heart = icon("Heart") {
        moveTo(12f, 20f)
        curveTo(5f, 15f, 3f, 11f, 3f, 8f)
        curveTo(3f, 5f, 5.5f, 3.5f, 8f, 4.5f)
        curveTo(10f, 5.3f, 11.3f, 7f, 12f, 8.5f)
        curveTo(12.7f, 7f, 14f, 5.3f, 16f, 4.5f)
        curveTo(18.5f, 3.5f, 21f, 5f, 21f, 8f)
        curveTo(21f, 11f, 19f, 15f, 12f, 20f); close()
    }
}
