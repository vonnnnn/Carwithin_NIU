package com.example.carwithin;

import org.junit.Test;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

public class NiuStreamOptionsTest {
    @Test public void positionalConstructorKeepsUiContract() {
        NiuStreamOptions options = new NiuStreamOptions(true, true, 5, 3000, true, 1, 42);
        assertTrue(options.checksum());
        assertTrue(options.fragmentedWrite());
        assertEquals(5, options.fragmentDelayMs());
        assertEquals(3000, options.autoRefreshMs());
        assertTrue(options.refreshAfterMotion());
        assertEquals(1, options.keyframeSeconds());
        assertEquals(42, options.spsLevel());
        assertEquals(1000L, options.keyframeMillis());
    }

    @Test public void everyOptionIsIndependent() {
        NiuStreamOptions noChecksum = new NiuStreamOptions(false, false, 0, 0, false, 1, 0);
        NiuStreamOptions noFragment = new NiuStreamOptions(true, false, 100, 0, false, 1, 0);
        assertFalse(noChecksum.checksum());
        assertTrue(noFragment.checksum());
        assertFalse(noFragment.fragmentedWrite());
        assertEquals(100, noFragment.fragmentDelayMs());
        assertEquals(NiuStreamOptions.SPS_AUTO, noChecksum.spsLevel());
    }

    @Test public void existingNiuBehaviorIsTheNullableDefaults() {
        NiuStreamOptions options = NiuStreamOptions.defaults();
        assertTrue(options.checksum());
        assertFalse(options.fragmentedWrite());
        assertEquals(0, options.fragmentDelayMs());
        assertEquals(0, options.autoRefreshMs());
        assertFalse(options.refreshAfterMotion());
        assertEquals(1, options.keyframeSeconds());
        assertEquals(NiuStreamOptions.SPS_AUTO, options.spsLevel());
    }

    @Test public void unsafeFragmentAndGopValuesAreBounded() {
        NiuStreamOptions options = new NiuStreamOptions(false, true, 250, -1, false, 10, 99);
        assertEquals(100, options.fragmentDelayMs());
        assertEquals(0, options.autoRefreshMs());
        assertEquals(2, options.keyframeSeconds());
        assertEquals(NiuStreamOptions.SPS_AUTO, options.spsLevel());
        assertEquals(0, new NiuStreamOptions(false, true, -5, 10, false, 0, 22).fragmentDelayMs());
        assertEquals(1, new NiuStreamOptions(false, true, -5, 10, false, 0, 22).keyframeSeconds());
    }

    @Test public void keyframeIntervalsOneTwoThreeAndFiveReachOptionsAndSendingLayer() {
        for (int seconds : new int[]{1, 2, 3, 5}) {
            NiuStreamOptions options = new NiuStreamOptions(false, true, 1, 3000, true, seconds, 0);
            assertEquals(seconds, options.keyframeSeconds());
            assertEquals(seconds * 1000L, options.keyframeMillis());
            assertEquals(seconds * 1000L, options.keepAliveMillis());
        }
        // Unsupported values keep the legacy safe bounded fallback (1..2).
        assertEquals(2, new NiuStreamOptions(false, true, 0, 0, false, 4, 0).keyframeSeconds());
        assertEquals(2, new NiuStreamOptions(false, true, 0, 0, false, 10, 0).keyframeSeconds());
        assertEquals(1, new NiuStreamOptions(false, true, 0, 0, false, -1, 0).keyframeSeconds());
    }

    @Test public void allOfferedSpsLevelsSurviveConstruction() {
        for (int level : new int[]{0, 22, 30, 31, 32, 40, 42}) {
            assertEquals(level, new NiuStreamOptions(true, false, 0, 0, false, 1, level).spsLevel());
        }
    }

    @Test public void sessionControlsAreIndependentAndLegacyDefaultsStayLenient() {
        NiuStreamOptions strict = new NiuStreamOptions(
            true, false, 0, 0, false, 1, 0,
            true, true, 3, 10, true, true, 30);
        assertTrue(strict.strictNavigation());
        assertTrue(strict.heartbeatEnabled());
        assertEquals(3, strict.heartbeatIntervalSeconds());
        assertEquals(3_000L, strict.heartbeatIntervalMillis());
        assertEquals(10, strict.heartbeatTimeoutSeconds());
        assertEquals(10_000L, strict.heartbeatTimeoutMillis());
        assertTrue(strict.replyLogging());
        assertTrue(strict.dynamicFps());
        assertEquals(30, strict.sourceFps());

        NiuStreamOptions legacy = new NiuStreamOptions(true, false, 0, 0, false, 1, 0);
        assertFalse(legacy.strictNavigation());
        assertTrue(legacy.heartbeatEnabled());
        assertEquals(2, legacy.heartbeatIntervalSeconds());
        assertEquals(0, legacy.heartbeatTimeoutSeconds());
        assertFalse(legacy.replyLogging());
        assertFalse(legacy.dynamicFps());
    }

    @Test public void keyframeMergeIsIndependentDefaultsOffAndLegacyConstructorsStayCompatible() {
        NiuStreamOptions legacy17 = new NiuStreamOptions(
            true, false, 0, 0, false, 1, 0,
            true, true, 3, 10, true, false, 30, true, true, false);
        assertFalse(legacy17.keyframeMergeEnabled());
        assertTrue(legacy17.separateParameterSets());
        assertTrue(legacy17.sendParameterSetsOnChange());
        assertFalse(legacy17.idleHeartbeatEnabled());
        NiuStreamOptions legacy16 = new NiuStreamOptions(
            true, false, 0, 0, false, 1, 0,
            false, false, 5, 15, false, false, 30, false, true);
        assertFalse(legacy16.keyframeMergeEnabled());
        assertFalse(legacy16.idleHeartbeatEnabled());
        NiuStreamOptions merged = new NiuStreamOptions(
            true, false, 0, 0, false, 1, 0,
            true, true, 3, 10, true, false, 30, true, true, false, true);
        assertTrue(merged.keyframeMergeEnabled());
        assertFalse(merged.idleHeartbeatEnabled());
        assertEquals(merged.spsLevel(), legacy17.spsLevel());
        assertEquals(merged.keyframeSeconds(), legacy17.keyframeSeconds());
        assertEquals(merged.heartbeatIntervalSeconds(), legacy17.heartbeatIntervalSeconds());
        assertEquals(merged.heartbeatTimeoutSeconds(), legacy17.heartbeatTimeoutSeconds());
        assertEquals(merged.separateParameterSets(), legacy17.separateParameterSets());
        assertEquals(merged.sendParameterSetsOnChange(), legacy17.sendParameterSetsOnChange());
        assertFalse(NiuStreamOptions.defaults().keyframeMergeEnabled());
        assertFalse(NiuStreamOptions.defaults().nxCompatibleStartup());
        NiuStreamOptions legacy18 = new NiuStreamOptions(
            true, false, 0, 0, false, 1, 0,
            false, true, 2, 10, false, false, 30, false, true, true, false);
        assertFalse(legacy18.nxCompatibleStartup());
        NiuStreamOptions nxCompatible = new NiuStreamOptions(
            true, false, 0, 0, false, 1, 0,
            false, true, 2, 10, false, false, 30, false, true, true, false, true);
        assertTrue(nxCompatible.nxCompatibleStartup());
        assertFalse(nxCompatible.strictNavigation());
        assertFalse(nxCompatible.idleHeartbeatEnabled());
        assertTrue(nxCompatible.heartbeatEnabled());
        assertEquals(2, nxCompatible.heartbeatIntervalSeconds());
        assertEquals(30, nxCompatible.heartbeatTimeoutSeconds());
    }

    @Test public void unsafeHeartbeatAndSourceValuesAreBounded() {
        NiuStreamOptions options = new NiuStreamOptions(
            true, false, 0, 0, false, 1, 0,
            false, true, 9, 7, false, false, 120);
        assertEquals(2, options.heartbeatIntervalSeconds());
        assertEquals(0, options.heartbeatTimeoutSeconds());
        assertEquals(60, options.sourceFps());
    }

    @Test public void advancedOptionsDefaultOffForOlderConstructors() {
        NiuStreamOptions legacy22 = new NiuStreamOptions(
            false, true, 1, 3000, true, 2, 0,
            false, false, 2, 0, false, false, 60,
            false, true, false, false, false, true, true, true);
        assertTrue(legacy22.dashboardHotspotCompat());
        assertTrue(legacy22.adaptiveFragmentPacing());
        assertTrue(legacy22.autoReconnectOnStall());
        assertEquals(0, legacy22.activeDelayMs());
        assertEquals(0, legacy22.staticFlashSeconds());
        assertEquals(0, legacy22.staticFlashStyle());
        assertFalse(legacy22.staticFlashGlow());
        assertFalse(legacy22.encodingStrategy());
        assertFalse(NiuStreamOptions.defaults().activeDelayMs() > 0);
        assertFalse(NiuStreamOptions.defaults().encodingStrategy());
        assertFalse(NiuStreamOptions.defaults().staticFlashGlow());
    }

    @Test public void advancedOptionsAreIndependentAndBounded() {
        NiuStreamOptions advanced = new NiuStreamOptions(
            false, true, 1, 3000, true, 2, 30,
            false, false, 2, 0, false, false, 60,
            false, true, false, false, false, true, true, true,
            1200, 15, 1, true, true);
        assertEquals(1200, advanced.activeDelayMs());
        assertEquals(15, advanced.staticFlashSeconds());
        assertEquals(1, advanced.staticFlashStyle());
        assertTrue(advanced.staticFlashGlow());
        assertTrue(advanced.encodingStrategy());
        assertEquals(30, advanced.spsLevel());

        NiuStreamOptions clamped = new NiuStreamOptions(
            false, false, 0, 0, false, 1, 0,
            false, true, 2, 0, false, false, 0,
            false, false, false, false, false, false, false, false,
            99999, 7, 99, false, false);
        assertEquals(2000, clamped.activeDelayMs());
        assertEquals(0, clamped.staticFlashSeconds());
        assertEquals(0, clamped.staticFlashStyle());

        NiuStreamOptions upper = new NiuStreamOptions(
            false, false, 0, 0, false, 1, 0,
            false, true, 2, 0, false, false, 0,
            false, false, false, false, false, false, false, false,
            2000, 30, 3, false, true);
        assertEquals(2000, upper.activeDelayMs());
        assertEquals(30, upper.staticFlashSeconds());
        assertEquals(3, upper.staticFlashStyle());
        assertTrue(upper.encodingStrategy());
    }
}
