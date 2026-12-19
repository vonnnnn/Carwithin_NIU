package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test

class NiuVideoCropTest {
    private fun player(top: Int, h: Int = 36) = IntArray(64 * 72) {
        if (it / 64 in top until top + h) 70 + (it % 12) * 8 else 220
    }

    @Test fun waitsForStableEdgesAndFallsBack() {
        val detector = NiuPlayerDetector()
        assertNull(detector.sample(player(4), 72))
        assertEquals(4..39, detector.sample(player(4), 72))
        assertEquals(4..39, detector.sample(player(5), 72))
        repeat(2) { assertEquals(4..39, detector.sample(IntArray(64 * 72), 72)) }
        assertNull(detector.sample(IntArray(64 * 72), 72))
    }

    @Test fun topPlayerAndWiderVideo() {
        for ((top, h) in listOf(0 to 36, 6 to 28, 12 to 48)) {
            val d = NiuPlayerDetector()
            repeat(2) { d.sample(player(top, h), 72) }
            assertEquals(top until top + h, d.sample(player(top, h), 72))
        }
    }

    @Test fun rejectsSolidPanelShortRowAndMovingBoundaries() {
        val d = NiuPlayerDetector()
        repeat(4) {
            assertNull(d.sample(IntArray(64*72) { if (it / 64 in 4..39) 22 else 255 }, 72))
            assertNull(d.sample(player(3, 14), 72))
            assertNull(d.sample(player(4), 72))
            assertNull(d.sample(player(9), 72))
        }
    }

    @Test fun manualBoxClampsAndKeepsPositiveArea() {
        val b = NiuVideoBox()
        assertTrue(b.drag(.5f, .2f, -3f, 2f).valid())
        assertTrue(b.drag(.99f, .28f, -3f, -1f).valid())
        assertEquals(0f, b.drag(.5f, .2f, 2f, -1f).top)
        assertFalse(b.copy(top = Float.NaN).valid())
        assertFalse(b.copy(right = .001f).valid())
        assertEquals(NiuVideoMode.ORIGINAL, NiuVideoChoice().mode)
    }

    @Test fun onlyFailedChannelOnCurrentAuthorizedLinkCanRebind() {
        assertTrue(niuCanRecoverImageChannel(3, 3, 3, true, false, 101, 100))
        assertFalse(niuCanRecoverImageChannel(3, 4, 3, true, false, 101, 100))
        assertFalse(niuCanRecoverImageChannel(3, 3, 4, true, false, 101, 100))
        assertFalse(niuCanRecoverImageChannel(3, 3, 3, false, false, 101, 100))
        assertFalse(niuCanRecoverImageChannel(3, 3, 3, true, true, 101, 100))
        assertFalse(niuCanRecoverImageChannel(3, 3, 3, true, false, 99, 100))
    }
}
