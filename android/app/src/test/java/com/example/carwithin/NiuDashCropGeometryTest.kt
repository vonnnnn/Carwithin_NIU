package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

class NiuDashCropGeometryTest {
    private fun assertNear(expected: Float, actual: Float, tolerance: Float = 0.01f) {
        assertTrue("expected $expected but was $actual", abs(expected - actual) <= tolerance)
    }

    private fun assertInsideSource(geometry: NiuDashCropGeometry, srcWidth: Int, srcHeight: Int) {
        assertTrue(geometry.displayWidth >= geometry.viewWidth - 0.01f)
        assertTrue(geometry.displayHeight >= geometry.viewHeight - 0.01f)
        assertTrue(geometry.offsetX <= 0.01f)
        assertTrue(geometry.offsetY <= 0.01f)
        assertTrue(geometry.offsetX + geometry.displayWidth >= geometry.viewWidth - 0.01f)
        assertTrue(geometry.offsetY + geometry.displayHeight >= geometry.viewHeight - 0.01f)
        assertTrue(geometry.sourceLeft >= -0.01f)
        assertTrue(geometry.sourceTop >= -0.01f)
        assertTrue(geometry.sourceLeft + geometry.sourceWidth <= srcWidth + 0.01f)
        assertTrue(geometry.sourceTop + geometry.sourceHeight <= srcHeight + 0.01f)
    }

    @Test fun targetAspectUsesInstrumentSizeAndFallsBackToThreeToOne() {
        assertNear(800f / 260f, niuDashPhotoTargetAspect(800f, 260f))
        assertNear(3f, niuDashPhotoTargetAspect(0f, 260f))
        assertNear(3f, niuDashPhotoTargetAspect(800f, 0f))
        assertNear(3f, niuDashPhotoTargetAspect(Float.NaN, 260f))
        assertNear(3f, niuDashPhotoTargetAspect(800f, Float.POSITIVE_INFINITY))
    }

    @Test fun decodeSampleSizeKeepsLongestSideWithinCap() {
        assertEquals(1, niuDashPhotoSampleSize(1600, 900))
        assertEquals(2, niuDashPhotoSampleSize(1601, 900))
        assertEquals(2, niuDashPhotoSampleSize(900, 3200))
        assertEquals(4, niuDashPhotoSampleSize(6401, 4800))
        assertEquals(16, niuDashPhotoSampleSize(13000, 1000))
        assertEquals(1, niuDashPhotoSampleSize(0, 0))
        assertEquals(8, niuDashPhotoSampleSize(1000, 13000, maxSide = 2000))
    }

    @Test fun cropFrameFitsAspectAndCentersInsideSmallOrTallCanvas() {
        val wide = niuDashCropFrame(300f, 300f, 3f)
        assertNear(300f, wide.width)
        assertNear(100f, wide.height)
        assertNear(0f, wide.left)
        assertNear(100f, wide.top)

        val tall = niuDashCropFrame(200f, 400f, 3f)
        assertNear(200f, tall.width)
        assertNear(200f / 3f, tall.height)
        assertNear(0f, tall.left)
        assertNear((400f - 200f / 3f) / 2f, tall.top)

        val portrait = niuDashCropFrame(300f, 100f, 0.5f)
        assertNear(50f, portrait.width)
        assertNear(100f, portrait.height)
        assertNear(125f, portrait.left)
        assertNear(0f, portrait.top)

        val fallback = niuDashCropFrame(300f, 300f, -1f)
        assertNear(300f, fallback.width)
        assertNear(100f, fallback.height)
    }

    @Test fun defaultGeometryCoversWideAndPortraitFramesWithoutBlackEdges() {
        val wide = niuDashCropGeometry(1600, 1600, 900f, 300f, NiuDashCropState())
        assertInsideSource(wide, 1600, 1600)
        assertNear(1600f, wide.sourceWidth)
        assertNear(1600f / 3f, wide.sourceHeight)
        assertNear(0f, wide.sourceLeft)
        assertNear(1600f / 3f, wide.sourceTop)

        val portrait = niuDashCropGeometry(800, 1200, 100f, 300f, NiuDashCropState())
        assertInsideSource(portrait, 800, 1200)
        assertNear(400f, portrait.sourceWidth)
        assertNear(1200f, portrait.sourceHeight)
        assertNear(200f, portrait.sourceLeft)
        assertNear(0f, portrait.sourceTop)
    }

    @Test fun extremePanAndZoomStayInsideSourceBounds() {
        val base = niuDashCropGeometry(1200, 900, 600f, 200f, NiuDashCropState())
        val zoomedIn = niuDashCropApplyGesture(base, panX = 0f, panY = 0f, zoomFactor = 100f, focusX = 300f, focusY = 100f)
        assertNear(NIU_DASH_CROP_MAX_ZOOM, zoomedIn.zoom)
        val zoomedOut = niuDashCropApplyGesture(base, panX = 0f, panY = 0f, zoomFactor = 0.0001f, focusX = 300f, focusY = 100f)
        assertNear(1f, zoomedOut.zoom)

        val zoomedGeometry = niuDashCropGeometry(1200, 900, 600f, 200f, zoomedOut)
        assertInsideSource(zoomedGeometry, 1200, 900)

        val farLeft = niuDashCropApplyGesture(base, panX = 10_000f, panY = -10_000f, zoomFactor = 1f, focusX = 0f, focusY = 0f)
        val farLeftGeometry = niuDashCropGeometry(1200, 900, 600f, 200f, farLeft)
        assertInsideSource(farLeftGeometry, 1200, 900)
        assertNear(0f, farLeftGeometry.sourceLeft)
        assertNear(900f, farLeftGeometry.sourceTop + farLeftGeometry.sourceHeight)

        val farRight = niuDashCropApplyGesture(base, panX = -10_000f, panY = 10_000f, zoomFactor = 1f, focusX = 0f, focusY = 0f)
        val farRightGeometry = niuDashCropGeometry(1200, 900, 600f, 200f, farRight)
        assertInsideSource(farRightGeometry, 1200, 900)
        assertNear(1200f, farRightGeometry.sourceLeft + farRightGeometry.sourceWidth)
        assertNear(0f, farRightGeometry.sourceTop)
    }

    @Test fun zoomAroundFocusKeepsCoverageAndClampsOutOfRangeState() {
        val base = niuDashCropGeometry(1000, 1000, 300f, 300f, NiuDashCropState())
        val zoomed = niuDashCropApplyGesture(base, 0f, 0f, 2f, 75f, 220f)
        val zoomedGeometry = niuDashCropGeometry(1000, 1000, 300f, 300f, zoomed)
        assertInsideSource(zoomedGeometry, 1000, 1000)
        assertNear(2f, zoomedGeometry.zoom)
        assertNear(1000f / 2f, zoomedGeometry.sourceWidth)
        assertNear(1000f / 2f, zoomedGeometry.sourceHeight)

        val outOfRange = NiuDashCropState(centerX = -5f, centerY = 9f, zoom = 0.1f)
        val clamped = niuDashCropGeometry(1000, 1000, 300f, 300f, outOfRange)
        assertInsideSource(clamped, 1000, 1000)
        assertNear(1f, clamped.zoom)
        assertNear(0.5f, clamped.centerX)
        assertNear(0.5f, clamped.centerY)
    }

    @Test fun degenerateInputsRemainValid() {
        val geometry = niuDashCropGeometry(0, 0, 0f, 0f, NiuDashCropState(Float.NaN, Float.NaN, Float.NaN))
        assertInsideSource(geometry, 1, 1)
        assertNear(1f, geometry.zoom)

        val gesture = niuDashCropApplyGesture(
            geometry,
            panX = Float.NaN,
            panY = Float.POSITIVE_INFINITY,
            zoomFactor = Float.NaN,
            focusX = Float.NaN,
            focusY = Float.NaN,
        )
        assertNear(1f, gesture.zoom)
        assertTrue(gesture.centerX.isFinite())
        assertTrue(gesture.centerY.isFinite())
    }

    @Test fun outputSizeCapsAtMaxSideAndKeepsAspect() {
        val (w, h) = niuDashCropOutputSize(1600f, 1600f / 3f)
        assertEquals(1600, w)
        assertEquals(533, h)
        val (smallW, smallH) = niuDashCropOutputSize(300f, 100f)
        assertEquals(300, smallW)
        assertEquals(100, smallH)
        val (zeroW, zeroH) = niuDashCropOutputSize(0f, -3f)
        assertEquals(1, zeroW)
        assertEquals(1, zeroH)
        val (cappedW, cappedH) = niuDashCropOutputSize(4000f, 1000f, maxSide = 1600)
        assertEquals(1600, cappedW)
        assertEquals(400, cappedH)
    }
}
