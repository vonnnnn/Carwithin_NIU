package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuBleAdaptiveTransferTest {
    @Test fun liveReceiptsKeepTwoRowsAcrossDigitChanges() {
        for (count in listOf(1, 9, 10, 11, 100, 1000)) {
            val rows = formatNiuBlePhotoReceipt(count, 3090, 564L, 7, 0).lines()
            assertEquals(listOf("已确认 $count 张 · 564 ms", "3090 字节 · 7 片 · 补发 0 片"), rows)
        }
        assertEquals("9216 字节 · 19 片 · 补发 2 片",
            formatNiuBlePhotoReceipt(12, 9216, 1050L, 19, 2).lines().last())
    }

    private fun transfer(upper: Int = 60) = NiuBleAdaptiveTransfer(
        upperQuality = upper,
        latencyHighMs = 900,
        latencyHealthyMs = 500,
        healthyFramesToRecover = 3,
        qualityDegradeStep = 8,
        qualityRecoverStep = 4,
        initialBackoffMs = 100,
        maxBackoffMs = 1500,
        backoffRecoverStepMs = 100,
    )

    @Test fun lowLatencyKeepsQualityAndManualShortestInterval() {
        val adaptive = transfer()
        assertFalse(adaptive.record(durationMs = 200, retransmits = 0))
        assertEquals(60, adaptive.quality)
        assertEquals(0L, adaptive.backoffMs)
        assertEquals(300L, adaptive.intervalMs(baseIntervalMs = 300))
        assertEquals(100L, adaptive.remainingDelayMs(300, elapsedMs = 200))
        assertEquals(0L, adaptive.remainingDelayMs(0, elapsedMs = 0))
        assertEquals(0L, adaptive.remainingDelayMs(0, elapsedMs = 500))
    }

    @Test fun highLatencyDegradesQualityAndBacksOffIntervalThenDeductsElapsed() {
        val adaptive = transfer()
        assertTrue(adaptive.record(durationMs = 1200, retransmits = 0))
        assertEquals(52, adaptive.quality)
        assertEquals(100L, adaptive.backoffMs)
        assertEquals(400L, adaptive.intervalMs(baseIntervalMs = 300))
        assertEquals(150L, adaptive.remainingDelayMs(300, elapsedMs = 250))
        assertEquals(0L, adaptive.remainingDelayMs(300, elapsedMs = 500))
        assertTrue(adaptive.record(durationMs = 1300, retransmits = 0))
        assertEquals(44, adaptive.quality)
        assertEquals(200L, adaptive.backoffMs)
        assertEquals(500L, adaptive.intervalMs(baseIntervalMs = 300))
    }

    @Test fun retransmitsCountAsStressEvenWhenConfirmationWasFast() {
        val adaptive = transfer()
        assertTrue(adaptive.record(durationMs = 100, retransmits = 1))
        assertEquals(52, adaptive.quality)
        assertEquals(100L, adaptive.backoffMs)
        assertEquals(100L, adaptive.intervalMs(baseIntervalMs = 0))
    }

    @Test fun consecutiveHealthyFramesRecoverQualityAndIntervalGradually() {
        val adaptive = transfer()
        adaptive.record(1500, 0)
        adaptive.record(1500, 0)
        assertEquals(44, adaptive.quality)
        assertEquals(200L, adaptive.backoffMs)

        adaptive.record(300, 0)
        adaptive.record(300, 0)
        assertEquals(44, adaptive.quality)
        assertEquals(200L, adaptive.backoffMs)
        adaptive.record(300, 0)
        assertEquals(48, adaptive.quality)
        assertEquals(100L, adaptive.backoffMs)
        adaptive.record(300, 0)
        assertEquals(52, adaptive.quality)
        assertEquals(0L, adaptive.backoffMs)
        repeat(20) { adaptive.record(300, 0) }
        assertEquals(60, adaptive.quality)
        assertEquals(0L, adaptive.backoffMs)
    }

    @Test fun mediumLatencyBreaksRecoveryStreakWithoutChangingState() {
        val adaptive = transfer()
        adaptive.record(1500, 0)
        adaptive.record(300, 0)
        adaptive.record(300, 0)
        adaptive.record(700, 0)
        assertEquals(0, adaptive.healthyStreak)
        assertEquals(52, adaptive.quality)
        assertEquals(100L, adaptive.backoffMs)
    }

    @Test fun userQualityIsCeilingAndBoundsNeverAccumulatePermanently() {
        val adaptive = transfer(upper = 30)
        assertEquals(30, adaptive.upperQuality)
        assertEquals(30, adaptive.quality)
        repeat(100) { adaptive.record(2000, 2) }
        assertEquals(1, adaptive.quality)
        assertEquals(1500L, adaptive.backoffMs)
        assertEquals(1800L, adaptive.intervalMs(baseIntervalMs = 300))
        repeat(500) { adaptive.record(100, 0) }
        assertEquals(30, adaptive.quality)
        assertEquals(0L, adaptive.backoffMs)
        assertEquals(30L, adaptive.intervalMs(baseIntervalMs = 30))

        adaptive.updateUpperQuality(12)
        assertEquals(12, adaptive.upperQuality)
        assertTrue(adaptive.quality <= 12)
        adaptive.updateUpperQuality(5)
        assertEquals(5, adaptive.quality)
        assertEquals(5, adaptive.qualityForNextFrame(forceFull = true))
    }

    @Test fun forcedFullFramesUseConfiguredQualityAndBaseIntervalWithoutReset() {
        val adaptive = transfer()
        adaptive.record(1500, 0)
        adaptive.record(1500, 0)
        assertEquals(44, adaptive.quality)
        assertEquals(60, adaptive.qualityForNextFrame(forceFull = true))
        assertEquals(44, adaptive.qualityForNextFrame())
        assertEquals(300L, adaptive.intervalMs(300, forceFull = true))
        assertEquals(500L, adaptive.intervalMs(300, forceFull = false))
        assertEquals(44, adaptive.quality)
        assertEquals(200L, adaptive.backoffMs)
    }

    @Test fun resetClearsDegradationForNewSessionAndManualSpeedIsNotClampedTo300() {
        val adaptive = transfer()
        adaptive.record(2000, 3)
        adaptive.reset(25, 4096)
        assertEquals(25, adaptive.quality)
        assertEquals(0L, adaptive.backoffMs)
        assertEquals(0, adaptive.healthyStreak)
        assertEquals(4096, adaptive.targetBytes)
        assertEquals(4096, adaptive.byteTargetForNextFrame(forceFull = true))
        val manual = NiuPhotoOptions(values = mapOf(NiuPhotoField.INTERVAL to 0))
        assertEquals(0L, manual.intervalMs(10))
        assertFalse(manual.adaptiveTransfer)
        assertFalse(manual.autoReconnect)
    }

    @Test fun dynamicByteTargetUsesRealBytesAndStaysWithinUserAndHardLimits() {
        val adaptive = NiuBleAdaptiveTransfer(
            upperQuality = 60,
            upperBytes = 3500,
        )
        assertEquals(3500, adaptive.upperBytes)
        assertEquals(3500, adaptive.byteTargetForNextFrame())
        assertTrue(adaptive.record(durationMs = 1500, retransmits = 0, bytes = 3000))
        assertEquals(1600, adaptive.targetBytes)
        assertEquals(1600, adaptive.byteTargetForNextFrame())
        assertEquals(3500, adaptive.byteTargetForNextFrame(forceFull = true))
        adaptive.record(durationMs = 1200, retransmits = 1, bytes = 1800)
        assertEquals(1024, adaptive.targetBytes)
        repeat(10) { adaptive.record(durationMs = 1200, retransmits = 1, bytes = 900) }
        assertEquals(1024, adaptive.targetBytes)
        repeat(20) { adaptive.record(durationMs = 100, retransmits = 0, bytes = 1024) }
        assertEquals(3500, adaptive.targetBytes)
        adaptive.updateUpperBytes(99999)
        assertEquals(9216, adaptive.upperBytes)
        adaptive.updateUpperBytes(1024)
        assertEquals(1024, adaptive.upperBytes)
        assertEquals(1024, adaptive.byteTargetForNextFrame())
        adaptive.updateUpperBytes(6144)
        adaptive.record(durationMs = 1500, retransmits = 0, bytes = 5000)
        val lowered = adaptive.targetBytes
        assertTrue(lowered < 6144)
        assertTrue(adaptive.fallbackToUpperBytes())
        assertEquals(6144, adaptive.targetBytes)
        assertFalse(adaptive.fallbackToUpperBytes())
    }

    @Test fun adaptivePerFrameSamplesAndFirstFrameKeepConfiguredDefaultsWithoutCumulativeDrift() {
        val wind = NiuPhotoOptions(NiuPhotoModel.WIND)
        assertEquals(300, wind[NiuPhotoField.INTERVAL])
        assertEquals(300L, wind.intervalMs(30))
        assertFalse(wind.adaptiveTransfer)
        // Per-image adaptive spacing only adds to the configured 300ms base and never lowers it.
        val adaptiveSpacing = wind.copy(adaptive = true)
        assertEquals(300L, adaptiveSpacing.intervalMs(6))
        assertEquals(400L, adaptiveSpacing.intervalMs(7))
        assertEquals(500L, adaptiveSpacing.intervalMs(10))
        assertEquals(500L, adaptiveSpacing.intervalMs(30))
        val fresh = NiuBleAdaptiveTransfer(upperQuality = 60, upperBytes = 9216)
        // First frame / forced frame uses full configured ceilings and base interval.
        assertEquals(60, fresh.qualityForNextFrame())
        assertEquals(9216, fresh.byteTargetForNextFrame())
        assertEquals(300L, fresh.intervalMs(300))
        assertEquals(0L, fresh.backoffMs)
        // Many healthy per-frame samples never degrade or treat cumulative totals as one frame.
        repeat(30) { fresh.record(durationMs = 200, retransmits = 0, bytes = 4096) }
        assertEquals(60, fresh.quality)
        assertEquals(9216, fresh.byteTargetForNextFrame())
        assertEquals(0L, fresh.backoffMs)
        assertEquals(0, fresh.healthyStreak % 1)
        // One slow frame uses only that frame's bytes for its throughput target.
        val single = NiuBleAdaptiveTransfer(upperQuality = 60, upperBytes = 9216)
        assertTrue(single.record(durationMs = 1600, retransmits = 0, bytes = 4000))
        assertEquals(2000, single.targetBytes)
        assertEquals(52, single.quality)
    }

    @Test fun throughputBudgetDistinguishesSlowConfirmDurationsAndRecoversGradually() {
        val fastSlow = NiuBleAdaptiveTransfer(upperQuality = 60, upperBytes = 9216)
        val verySlow = NiuBleAdaptiveTransfer(upperQuality = 60, upperBytes = 9216)
        assertTrue(fastSlow.record(durationMs = 950, retransmits = 0, bytes = 5000))
        assertTrue(verySlow.record(durationMs = 3000, retransmits = 0, bytes = 5000))
        assertEquals(3976, fastSlow.targetBytes)
        assertEquals(1333, verySlow.targetBytes)
        assertTrue(verySlow.targetBytes < fastSlow.targetBytes)
        val floor = NiuBleAdaptiveTransfer(upperQuality = 60, upperBytes = 5000)
        assertTrue(floor.record(durationMs = 5000, retransmits = 0, bytes = 5000))
        assertEquals(1024, floor.targetBytes)
        val ceiling = NiuBleAdaptiveTransfer(upperQuality = 60, upperBytes = 3500)
        assertTrue(ceiling.record(durationMs = 950, retransmits = 0, bytes = 9000))
        assertEquals(2476, ceiling.targetBytes)
        assertTrue(ceiling.targetBytes <= ceiling.upperBytes)
        repeat(20) { fastSlow.record(durationMs = 200, retransmits = 0, bytes = 1000) }
        assertEquals(9216, fastSlow.targetBytes)
        assertEquals(9216, fastSlow.byteTargetForNextFrame(forceFull = true))
    }

    @Test fun statsRetransmitRateCountsMultipleMissingChunksInOneFrame() {
        val stats = NiuBleTransferStats(windowMs = 3_000L)
        stats.record(completedAtMs = 1_000L, bytes = 4_096, durationMs = 300L,
            retransmits = 3, chunks = 30, targetBytes = 6_144)
        val snapshot = stats.snapshot(1_000L)!!
        assertEquals(300.0 / 33.0, snapshot.retransmitPercent, 0.0001)
    }

    @Test fun slidingStatsUseConfirmedWindowIncludingIdleGapsAndResetOnDisconnect() {
        val stats = NiuBleTransferStats(windowMs = 3_000L)
        assertNull(stats.snapshot(0))
        stats.record(completedAtMs = 1_000L, bytes = 3_000, durationMs = 200L,
            retransmits = 1, chunks = 10, targetBytes = 4_096)
        val first = stats.snapshot(1_000L)!!
        assertEquals(1, first.confirmedFrames)
        assertEquals(1.0 / 3.0, first.fps, 0.0001)
        assertEquals(200.0, first.confirmMs, 0.0001)
        assertEquals(3_000.0 / 1024.0 / 3.0, first.effectiveKiBPerSecond, 0.0001)
        assertEquals(100.0 / 11.0, first.retransmitPercent, 0.0001)
        assertEquals(4_096, first.targetBytes)
        stats.record(completedAtMs = 2_000L, bytes = 4_096, durationMs = 100L,
            retransmits = 0, chunks = 12, targetBytes = 5_120)
        val second = stats.snapshot(2_000L)!!
        assertEquals(2, second.confirmedFrames)
        assertEquals(2.0 / 3.0, second.fps, 0.0001)
        assertEquals(150.0, second.confirmMs, 0.0001)
        assertEquals(7_096.0 / 1024.0 / 3.0, second.effectiveKiBPerSecond, 0.0001)
        assertEquals(100.0 / 23.0, second.retransmitPercent, 0.0001)
        assertEquals(5_120, second.targetBytes)
        assertEquals(2, stats.snapshot(4_000L)!!.confirmedFrames)
        assertEquals(1, stats.snapshot(4_001L)!!.confirmedFrames)
        assertNull(stats.snapshot(5_001L))
        stats.reset()
        assertNull(stats.snapshot(2_000L))
        assertTrue(formatNiuBleTransferStats(null).contains("等待"))
        assertTrue(formatNiuBleTransferStats(second).contains("FPS"))
        assertEquals(2, formatNiuBleTransferStats(second).lines().size)
        assertTrue(formatNiuBleTransferStats(second).contains("KiB/s"))
        NiuBleTransferStatsStore.reset()
        NiuBleTransferStatsStore.record(1_000L, 3_000, 200L, 1, 10, 6_144)
        assertNotNull(NiuBleTransferStatsStore.snapshot.value)
        NiuBleTransferStatsStore.tick(5_000L)
        assertNull(NiuBleTransferStatsStore.snapshot.value)
    }

    @Test fun reconnectRequiresExplicitOptInAndUsesBoundIdentity() {
        val reconnect = NiuBleAutoReconnect(backoffMs = listOf(500L, 1500L, 3000L))
        assertFalse(reconnect.arm(""))
        assertTrue(reconnect.arm("AA:BB"))
        assertFalse(reconnect.onUnexpectedDisconnect(enabled = false, nowMs = 0))
        assertEquals(NiuBleAutoReconnectPhase.READY, reconnect.phase)
        assertTrue(reconnect.onUnexpectedDisconnect(enabled = true, nowMs = 100))
        assertEquals(NiuBleAutoReconnectPhase.WAITING, reconnect.phase)
        assertEquals(500L, reconnect.waitingRemainingMs(100))
        assertNull(reconnect.nextAttempt(599))
        val first = reconnect.nextAttempt(600)
        assertNotNull(first)
        assertEquals(1, first!!.attempt)
        assertEquals("AA:BB", first.identity)
        assertEquals(1, reconnect.attemptCount)
    }

    @Test fun reconnectExhaustsAfterBoundedBackoffAttempts() {
        val reconnect = NiuBleAutoReconnect(maxAttempts = 3, backoffMs = listOf(10L, 20L, 30L))
        assertTrue(reconnect.arm("dev"))
        assertTrue(reconnect.onUnexpectedDisconnect(true, 0))
        val first = reconnect.nextAttempt(10)!!
        assertTrue(reconnect.onAttemptFailed(first.token, 10, "connect"))
        assertEquals(20L, reconnect.waitingRemainingMs(10))
        val second = reconnect.nextAttempt(30)!!
        assertEquals(2, second.attempt)
        assertTrue(reconnect.onAttemptFailed(second.token, 30, "connect"))
        assertEquals(30L, reconnect.waitingRemainingMs(30))
        val third = reconnect.nextAttempt(60)!!
        assertEquals(3, third.attempt)
        assertFalse(reconnect.onAttemptFailed(third.token, 60, "connect"))
        assertEquals(NiuBleAutoReconnectPhase.EXHAUSTED, reconnect.phase)
        assertNull(reconnect.nextAttempt(10_000))
        assertFalse(reconnect.onUnexpectedDisconnect(true, 10_000))
        assertFalse(reconnect.onConnected(third.token))
    }

    @Test fun reconnectWaitsForFreshAuthorizationBeforeResume() {
        val reconnect = NiuBleAutoReconnect(backoffMs = listOf(10L, 20L, 30L))
        assertTrue(reconnect.arm("dev"))
        assertTrue(reconnect.onUnexpectedDisconnect(true, 0))
        val attempt = reconnect.nextAttempt(10)!!
        assertFalse(reconnect.onAuthorizationAvailable(attempt.token))
        assertTrue(reconnect.onConnected(attempt.token))
        assertEquals(NiuBleAutoReconnectPhase.WAITING_AUTHORIZATION, reconnect.phase)
        assertFalse(reconnect.onAuthorizationAvailable(attempt.token + 99))
        assertTrue(reconnect.onAuthorizationAvailable(attempt.token))
        assertEquals(NiuBleAutoReconnectPhase.RESUMED, reconnect.phase)
        assertTrue(reconnect.onUnexpectedDisconnect(true, 1000))
        assertEquals(NiuBleAutoReconnectPhase.WAITING, reconnect.phase)
        assertEquals(0, reconnect.attemptCount)
    }

    @Test fun reconnectCancelRejectsOldCallbacksAndAllowsFreshArm() {
        val reconnect = NiuBleAutoReconnect(backoffMs = listOf(10L, 20L, 30L))
        assertTrue(reconnect.arm("dev"))
        assertTrue(reconnect.onUnexpectedDisconnect(true, 0))
        val attempt = reconnect.nextAttempt(10)!!
        reconnect.cancel("user")
        assertEquals(NiuBleAutoReconnectPhase.CANCELLED, reconnect.phase)
        assertFalse(reconnect.onConnected(attempt.token))
        assertFalse(reconnect.onAuthorizationAvailable(attempt.token))
        assertFalse(reconnect.onAttemptFailed(attempt.token, 20, "late"))
        assertTrue(reconnect.nextAttempt(100) == null)
        assertTrue(reconnect.arm("dev"))
        assertTrue(reconnect.onUnexpectedDisconnect(true, 100))
        val fresh = reconnect.nextAttempt(110)!!
        assertTrue(fresh.token != attempt.token)
        assertTrue(reconnect.onConnected(fresh.token))
    }

    @Test fun authorizationRejectionStopsRestartUntilManualArm() {
        val reconnect = NiuBleAutoReconnect(backoffMs = listOf(10L, 20L, 30L))
        assertTrue(reconnect.arm("dev"))
        assertTrue(reconnect.onUnexpectedDisconnect(true, 0))
        val attempt = reconnect.nextAttempt(10)!!
        assertTrue(reconnect.onConnected(attempt.token))
        assertTrue(reconnect.rejectAuthorization(attempt.token, "denied"))
        assertEquals(NiuBleAutoReconnectPhase.MANUAL_RETRY, reconnect.phase)
        assertNull(reconnect.nextAttempt(1000))
        assertFalse(reconnect.onUnexpectedDisconnect(true, 1000))
        assertFalse(reconnect.onAttemptFailed(attempt.token, 1000, "late"))
        assertFalse(reconnect.onAuthorizationAvailable(attempt.token))
    }

    @Test fun reconnectWaitDecisionTerminatesInvalidResumedSessionAndUnexpectedStates() {
        assertEquals(
            NiuBleReconnectWaitDecision.Continue(120L),
            niuBleReconnectWaitDecision(
                status = NiuBleReconnectStatus.Waiting(1, 3, 500L),
                nowMs = 1_000L,
                startedAtMs = 0L,
                resumedAtMs = null,
                freshSessionReady = false,
            ),
        )
        assertEquals(
            NiuBleReconnectWaitDecision.Resume,
            niuBleReconnectWaitDecision(
                status = NiuBleReconnectStatus.Resumed,
                nowMs = 1_000L,
                startedAtMs = 0L,
                resumedAtMs = null,
                freshSessionReady = true,
            ),
        )
        assertEquals(
            NiuBleReconnectWaitDecision.Continue(100L),
            niuBleReconnectWaitDecision(
                status = NiuBleReconnectStatus.Resumed,
                nowMs = 1_500L,
                startedAtMs = 0L,
                resumedAtMs = 1_000L,
                freshSessionReady = false,
                resumeGraceMs = 3_000L,
            ),
        )
        val invalidResumed = niuBleReconnectWaitDecision(
            status = NiuBleReconnectStatus.Resumed,
            nowMs = 4_000L,
            startedAtMs = 0L,
            resumedAtMs = 1_000L,
            freshSessionReady = false,
            resumeGraceMs = 3_000L,
        )
        assertTrue(invalidResumed is NiuBleReconnectWaitDecision.Stop)
        assertTrue((invalidResumed as NiuBleReconnectWaitDecision.Stop).message.contains("手动重试"))

        val failed = niuBleReconnectWaitDecision(
            status = NiuBleReconnectStatus.Failed("车辆重新授权未通过"),
            nowMs = 1_000L,
            startedAtMs = 0L,
            resumedAtMs = null,
            freshSessionReady = false,
        )
        assertEquals(NiuBleReconnectWaitDecision.Stop("车辆重新授权未通过"), failed)
        assertEquals(
            NiuBleReconnectWaitDecision.Stop("用户停止"),
            niuBleReconnectWaitDecision(
                status = NiuBleReconnectStatus.Cancelled("用户停止"),
                nowMs = 1_000L,
                startedAtMs = 0L,
                resumedAtMs = null,
                freshSessionReady = false,
            ),
        )
        val idle = niuBleReconnectWaitDecision(
            status = NiuBleReconnectStatus.Idle,
            nowMs = 1_000L,
            startedAtMs = 0L,
            resumedAtMs = null,
            freshSessionReady = false,
        )
        assertTrue(idle is NiuBleReconnectWaitDecision.Stop)
        assertTrue((idle as NiuBleReconnectWaitDecision.Stop).message.contains("手动重试"))

        val timeout = niuBleReconnectWaitDecision(
            status = NiuBleReconnectStatus.WaitingAuthorization(1, 3),
            nowMs = NiuBleReconnectWaitLimitMs,
            startedAtMs = 0L,
            resumedAtMs = null,
            freshSessionReady = false,
        )
        assertTrue(timeout is NiuBleReconnectWaitDecision.Stop)
        assertTrue((timeout as NiuBleReconnectWaitDecision.Stop).message.contains("手动重试"))
    }

    @Test fun reconnectAfterResumedCanRecoverAgainWithFreshToken() {
        val reconnect = NiuBleAutoReconnect(backoffMs = listOf(10L, 20L, 30L))
        assertTrue(reconnect.arm("dev"))
        assertTrue(reconnect.onUnexpectedDisconnect(true, 0))
        val first = reconnect.nextAttempt(10)!!
        assertTrue(reconnect.onConnected(first.token))
        assertTrue(reconnect.onAuthorizationAvailable(first.token))
        assertEquals(NiuBleAutoReconnectPhase.RESUMED, reconnect.phase)
        assertTrue(reconnect.onUnexpectedDisconnect(true, 1000))
        assertEquals(NiuBleAutoReconnectPhase.WAITING, reconnect.phase)
        val second = reconnect.nextAttempt(1010)!!
        assertEquals(1, second.attempt)
        assertTrue(second.token != first.token)
        assertTrue(reconnect.onConnected(second.token))
        assertTrue(reconnect.onAuthorizationAvailable(second.token))
        assertEquals(NiuBleAutoReconnectPhase.RESUMED, reconnect.phase)
    }
}
