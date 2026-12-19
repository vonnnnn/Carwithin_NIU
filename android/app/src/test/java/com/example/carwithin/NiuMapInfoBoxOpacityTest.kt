package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuMapInfoBoxOpacityTest {
    @Test fun defaultTransparencyIsThirtyFourPercentWithOpaqueAlphaZeroPointSixSix() {
        assertEquals(34, NIU_INFO_BOX_TRANSPARENCY_DEFAULT_PERCENT)
        assertEquals(34, NiuNavigationState().mapInfoBoxTransparencyPercent)
        assertEquals(168, niuInfoBoxBackgroundAlpha(NIU_INFO_BOX_TRANSPARENCY_DEFAULT_PERCENT))
        for (night in listOf(false, true)) {
            val colors = niuNavPalette(night).infoBoxes(night, 34)
            assertEquals(168, colors.card ushr 24)
            assertEquals(if (night) 0x091321 else 0xFFFFFF, colors.card and 0xFFFFFF)
            assertEquals(if (night) 0xFFFFFF else 0x091321, colors.textPrimary and 0xFFFFFF)
            assertEquals(255, colors.textPrimary ushr 24)
            assertEquals(240, colors.textSecondary ushr 24)
        }
    }

    @Test fun transparencyAffectsOnlyTheSurfaceAndBorder() {
        for (night in listOf(false, true)) {
            val palette = niuNavPalette(night)
            val clear = palette.infoBoxes(night, 100)
            val solid = palette.infoBoxes(night, 0)
            assertEquals(0, clear.card ushr 24)
            assertEquals(0, clear.cardBorder ushr 24)
            assertEquals(255, solid.card ushr 24)
            assertEquals(solid.textPrimary, clear.textPrimary)
            assertEquals(solid.accentTeal, clear.accentTeal)
            assertEquals(palette.routeCore, solid.routeCore)
        }
    }

    private fun luminance(rgb: Int): Double {
        fun channel(shift: Int): Double {
            val x = ((rgb ushr shift) and 255) / 255.0
            return if (x <= 0.04045) x / 12.92 else Math.pow((x + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    private fun contrast(a: Int, b: Int): Double {
        val x = luminance(a) + 0.05
        val y = luminance(b) + 0.05
        return maxOf(x, y) / minOf(x, y)
    }

    @Test fun defaultContrastStaysReadableOnBrightAndDarkTiles() {
        fun blend(over: Int, under: Int): Int {
            val alpha = over ushr 24
            fun channel(shift: Int) = ((((over ushr shift) and 255) * alpha +
                ((under ushr shift) and 255) * (255 - alpha) + 127) / 255) shl shift
            return channel(16) or channel(8) or channel(0)
        }
        for (night in listOf(false, true)) {
            val colors = niuNavPalette(night).infoBoxes(night, NIU_INFO_BOX_TRANSPARENCY_DEFAULT_PERCENT)
            for (tile in listOf(0, 0xFFFFFF)) {
                val bg = blend(colors.card, tile)
                val back = luminance(bg) + 0.05
                for (ink in listOf(colors.textPrimary, colors.textSecondary, colors.accentTeal)) {
                    val front = luminance(blend(ink, bg)) + 0.05
                    assertTrue(maxOf(front, back) / minOf(front, back) >= if (ink == colors.accentTeal) 3.0 else 4.5)
                }
            }
        }
    }

    @Test fun alternativeRouteStaysDistinctOnRoadsWaterParksAndDarkMaps() {
        for (width in listOf(480f, 568f, 800f, 1024f)) {
            val style = NiuRouteLineStyle(width)
            assertTrue(style.width >= 2.5f && style.outerWidth - style.width >= 2f)
            assertTrue(style.mainWidth > style.width && style.mainOuterWidth > style.outerWidth)
        }
        for (night in listOf(false, true)) {
            val colors = niuNavPalette(night)
            val core = colors.routeAlternative
            val edge = colors.routeAlternativeEdge
            assertTrue(core != colors.routeCore)
            assertTrue(contrast(core, edge) >= 6.0)
            for (tile in listOf(0xFFFFFF, 0xF9DC86, 0xB5DFFB, 0xB2DBB1, 0x1B263A, 0x34465B, 0x000000)) {
                assertTrue(maxOf(contrast(core, tile), contrast(edge, tile)) >= 3.0)
            }
        }
    }

    @Test fun transparencyConversionHandlesBoundsAndRoundTripsPercent() {
        assertEquals(255, niuInfoBoxBackgroundAlpha(0))
        assertEquals(0, niuInfoBoxBackgroundAlpha(100))
        assertEquals(128, niuInfoBoxBackgroundAlpha(50))
        assertEquals(204, niuInfoBoxBackgroundAlpha(20))
        assertEquals(0, niuNormalizeInfoBoxTransparencyPercent(-20))
        assertEquals(0, niuNormalizeInfoBoxTransparencyPercent(Int.MIN_VALUE))
        assertEquals(100, niuNormalizeInfoBoxTransparencyPercent(120))
        assertEquals(100, niuNormalizeInfoBoxTransparencyPercent(Int.MAX_VALUE))
        assertEquals(255, niuInfoBoxBackgroundAlpha(-20))
        assertEquals(0, niuInfoBoxBackgroundAlpha(120))
        for (percent in 0..100) {
            val normalized = niuNormalizeInfoBoxTransparencyPercent(percent)
            val alpha = niuInfoBoxBackgroundAlpha(percent)
            assertEquals(percent, normalized)
            assertTrue(alpha in 0..255)
            assertTrue(kotlin.math.abs((1.0 - percent / 100.0) - alpha / 255.0) < 0.01)
        }
    }
}
