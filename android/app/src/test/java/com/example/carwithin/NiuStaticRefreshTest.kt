package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuStaticRefreshTest {
    private fun refresh(style: NiuStaticRefresh.Effect, intervalSeconds: Int = 10, glow: Boolean = false):
        NiuStaticRefresh {
        val value = NiuStaticRefresh()
        val styleOrdinal = when (style) {
            NiuStaticRefresh.Effect.BREATHE -> NiuStaticRefresh.STYLE_BREATHE
            NiuStaticRefresh.Effect.WATER -> NiuStaticRefresh.STYLE_WATER
            NiuStaticRefresh.Effect.DIM -> NiuStaticRefresh.STYLE_DIM
            NiuStaticRefresh.Effect.BLACK -> NiuStaticRefresh.STYLE_BLACK
            else -> NiuStaticRefresh.STYLE_BREATHE
        }
        value.configure(0, intervalSeconds, styleOrdinal, glow, 0)
        value.noteFirstPicture(0)
        return value
    }

    @Test fun defaultOffAndDisabledByActiveDelay() {
        val off = refresh(NiuStaticRefresh.Effect.BREATHE, intervalSeconds = 0, glow = true)
        assertFalse(off.enabled())
        assertFalse(off.suppressesPeriodicAutoRefresh())
        off.noteFirstPicture(0)
        assertFalse(off.update(60_000, true))
        assertFalse(off.hasPendingFrame())
        assertFalse(off.animationPhaseDue(60_000))
        assertFalse(off.isKeyframeRequested())

        val delayed = NiuStaticRefresh()
        delayed.configure(0, 15, NiuStaticRefresh.STYLE_BLACK, true, 500)
        assertFalse(delayed.enabled())
        assertFalse(delayed.suppressesPeriodicAutoRefresh())
        delayed.noteFirstPicture(0)
        assertFalse(delayed.update(60_000, true))
        assertFalse(delayed.hasPendingFrame())
        assertFalse(delayed.isKeyframeRequested())
    }

    @Test fun animationSuppressesPeriodicSoftRefreshWhileWaitingAndKeepsDimBlackThreshold() {
        // 15 s animation must not have its still timer interrupted by the 3 s auto refresh.
        val animation = refresh(NiuStaticRefresh.Effect.BREATHE, intervalSeconds = 15)
        assertTrue(animation.suppressesPeriodicAutoRefresh())
        for (now in listOf(3_000L, 6_000L, 9_000L, 12_000L, 14_999L)) {
            assertFalse(animation.update(now, true))
            assertFalse(animation.hasPendingFrame())
            assertFalse(animation.animationPhaseDue(now))
        }
        assertTrue(animation.update(15_000, true))
        assertTrue(animation.animationPhaseDue(15_000))
        assertEquals(NiuStaticRefresh.Effect.BREATHE, animation.beginFrame(15_000, true))

        // Dim/black keep the normal one-shot threshold path (auto refresh suppression is animation-only).
        for ((style, effect) in listOf(
            NiuStaticRefresh.STYLE_DIM to NiuStaticRefresh.Effect.DIM,
            NiuStaticRefresh.STYLE_BLACK to NiuStaticRefresh.Effect.BLACK,
        )) {
            val flash = NiuStaticRefresh()
            flash.configure(0, 15, style, true, 0)
            flash.noteFirstPicture(0)
            assertFalse(flash.suppressesPeriodicAutoRefresh())
            assertFalse(flash.update(14_999, true))
            assertFalse(flash.hasPendingFlash())
            assertFalse(flash.update(15_000, true))
            assertTrue(flash.hasPendingFlash())
            assertEquals(effect, flash.beginFrame(15_000, false))
            assertEquals(NiuStaticRefresh.Effect.RESTORE, flash.beginFrame(15_001, false))
        }
    }

    @Test fun continuousTenHertzAnimationNeverRedrawsSamePhaseTwice() {
        val value = refresh(NiuStaticRefresh.Effect.WATER, intervalSeconds = 5, glow = true)
        assertTrue(value.update(5_000, true))
        assertTrue(value.animationPhaseDue(5_000))
        assertEquals(NiuStaticRefresh.Effect.WATER, value.beginFrame(5_000, true))
        assertFalse(value.animationPhaseDue(5_050))
        assertEquals(NiuStaticRefresh.Effect.NONE, value.beginFrame(5_050, true))

        for (step in 1..30) {
            val phaseStart = 5_000L + step * 100L
            assertTrue("phase $step should be due", value.animationPhaseDue(phaseStart))
            assertEquals(NiuStaticRefresh.Effect.WATER, value.beginFrame(phaseStart, true))
            assertFalse(value.animationPhaseDue(phaseStart + 99L))
            assertEquals(NiuStaticRefresh.Effect.NONE, value.beginFrame(phaseStart + 99L, true))
        }
        assertEquals(50L, NiuStaticRefresh.animationPhase(5_000L))
        assertEquals(50L, NiuStaticRefresh.animationPhase(5_099L))
        assertEquals(51L, NiuStaticRefresh.animationPhase(5_100L))
    }

    @Test fun motionRestartsStillTimerAfterExitingContinuousAnimation() {
        val value = refresh(NiuStaticRefresh.Effect.BREATHE, intervalSeconds = 15)
        assertTrue(value.update(15_000, true))
        assertTrue(value.update(15_100, true))
        assertEquals(NiuStaticRefresh.Effect.BREATHE, value.beginFrame(15_000, true))
        value.noteActivity(15_500)
        assertTrue(value.isKeyframeRequested())
        assertTrue(value.consumeKeyframeRequest())
        assertFalse(value.update(15_600, true))
        assertFalse(value.animationPhaseDue(15_600))
        assertEquals(NiuStaticRefresh.Effect.NONE, value.beginFrame(15_600, false))
        // A full interval of new stillness is required before animation restarts.
        assertFalse(value.update(30_499, true))
        assertTrue(value.update(30_500, true))
        assertTrue(value.animationPhaseDue(30_500))
        assertEquals(NiuStaticRefresh.Effect.BREATHE, value.beginFrame(30_500, true))
    }

    @Test fun animationStartsAfterIntervalExitsOnActivityAndRequestsKeyframe() {
        val value = refresh(NiuStaticRefresh.Effect.WATER, intervalSeconds = 15, glow = true)
        assertFalse(value.update(14_999, true))
        assertTrue(value.update(15_000, true))
        assertTrue(value.glowEnabled())
        assertEquals(NiuStaticRefresh.Effect.WATER, value.beginFrame(15_100, true))
        assertFalse(value.isKeyframeRequested())

        value.noteActivity(16_000)
        assertTrue(value.isKeyframeRequested())
        assertTrue(value.consumeKeyframeRequest())
        assertFalse(value.isKeyframeRequested())
        assertFalse(value.update(16_001, true))
        assertEquals(NiuStaticRefresh.Effect.NONE, value.beginFrame(16_001, false))
    }

    @Test fun glowOnlyAppliesToAnimationStylesAndDisabledWhenOff() {
        val noGlow = refresh(NiuStaticRefresh.Effect.BREATHE, glow = false)
        assertTrue(noGlow.update(10_000, true))
        assertFalse(noGlow.glowEnabled())

        val dim = refresh(NiuStaticRefresh.Effect.DIM, glow = true)
        assertFalse(dim.glowEnabled())
        val black = refresh(NiuStaticRefresh.Effect.BLACK, glow = true)
        assertFalse(black.glowEnabled())
        val water = refresh(NiuStaticRefresh.Effect.WATER, glow = true)
        assertTrue(water.glowEnabled())
    }

    @Test fun dimAndBlackEmitOneFlashThenRestoreWithKeyframe() {
        for ((effect, styleOrdinal) in listOf(
            NiuStaticRefresh.Effect.DIM to NiuStaticRefresh.STYLE_DIM,
            NiuStaticRefresh.Effect.BLACK to NiuStaticRefresh.STYLE_BLACK,
        )) {
            val value = NiuStaticRefresh()
            value.configure(0, 10, styleOrdinal, false, 0)
            value.noteFirstPicture(0)
            assertFalse(value.update(9_999, true))
            assertFalse(value.hasPendingFrame())
            assertFalse(value.update(10_000, true))
            assertTrue(value.hasPendingFlash())
            assertTrue(value.hasPendingFrame())

            assertEquals(effect, value.beginFrame(10_000, false))
            assertFalse(value.hasPendingFlash())
            assertTrue(value.hasPendingRestore())
            assertTrue(value.isKeyframeRequested())
            assertTrue(value.consumeKeyframeRequest())

            assertEquals(NiuStaticRefresh.Effect.RESTORE, value.beginFrame(10_050, false))
            assertFalse(value.hasPendingFrame())
            assertTrue(value.isKeyframeRequested())
            assertTrue(value.consumeKeyframeRequest())
            assertEquals(NiuStaticRefresh.Effect.NONE, value.beginFrame(10_100, false))

            // A new flash only starts after another full quiet interval.
            assertFalse(value.update(19_999, true))
            assertFalse(value.hasPendingFlash())
            assertFalse(value.update(20_000, true))
            assertTrue(value.hasPendingFlash())

            // Motion during the pending flash cancels it and asks for a keyframe.
            value.noteActivity(20_001)
            assertFalse(value.hasPendingFrame())
            assertTrue(value.isKeyframeRequested())
        }
    }

    @Test fun missingPictureCancelsAnimationAndRequestsKeyframe() {
        val value = refresh(NiuStaticRefresh.Effect.BREATHE, intervalSeconds = 5)
        assertTrue(value.update(5_000, true))
        value.noteActivity(5_100)
        assertTrue(value.isKeyframeRequested())
        value.consumeKeyframeRequest()
        assertFalse(value.update(10_099, true))
        assertTrue(value.update(10_100, true))
        assertFalse(value.update(10_101, false))
        assertTrue(value.isKeyframeRequested())
        assertTrue(value.consumeKeyframeRequest())
        assertTrue(value.update(10_200, true))
    }
}
