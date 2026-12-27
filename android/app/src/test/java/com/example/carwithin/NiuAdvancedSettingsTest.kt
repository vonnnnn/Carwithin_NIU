package com.example.carwithin

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuAdvancedSettingsTest {
    private val nxHyper = InstrumentModel.NIU_NX_HYPER
    private val u3 = InstrumentModel.NIU_U3_2026
    private val wind = InstrumentModel.NIU_OS_FIVE

    private fun enabledCompat(model: InstrumentModel) = NiuSettings.defaultFor(model).copy(
        staticFlashSeconds = 15,
        staticFlashStyle = NiuStaticFlashStyle.WATER,
        staticGlowEnabled = true,
        encodingStrategyEnabled = true,
        activeDelayEnabled = true,
        activeDelayTenths = 12,
    )

    @Test fun newOptionsDefaultOffOnCompatibleModels() {
        for (model in listOf(nxHyper, u3)) {
            val settings = NiuSettings.defaultFor(model)
            assertEquals(0, settings.staticFlashSeconds)
            assertEquals(NiuStaticFlashStyle.BREATHE, settings.staticFlashStyle)
            assertFalse(settings.staticGlowEnabled)
            assertFalse(settings.encodingStrategyEnabled)
            assertFalse(settings.activeDelayEnabled)
            assertEquals(NIU_DEFAULT_ACTIVE_DELAY_TENTHS, settings.activeDelayTenths)
            assertEquals(model == u3, settings.dashboardHotspotCompatActive)
            assertEquals(0, settings.effectiveStaticFlashSeconds)
            assertFalse(settings.effectiveStaticGlow)
            assertFalse(settings.effectiveEncodingStrategy)
            assertEquals(0, settings.effectiveActiveDelayMillis)
            assertEquals(0, settings.effectiveSpsLevel)

            val options = settings.toStreamOptions()
            assertEquals(0, options.activeDelayMs())
            assertEquals(0, options.staticFlashSeconds())
            assertEquals(NiuStaticFlashStyle.BREATHE.ordinal, options.staticFlashStyle())
            assertFalse(options.staticFlashGlow())
            assertFalse(options.encodingStrategy())
        }
    }

    @Test fun effectiveValuesFollowCompatSessionAndSpsLevelStrategy() {
        val settings = enabledCompat(nxHyper).copy(width = 800, height = 480, fps = 60)
        assertEquals(15, settings.effectiveStaticFlashSeconds)
        assertEquals(NiuStaticFlashStyle.WATER, settings.effectiveStaticFlashStyle)
        assertTrue(settings.effectiveStaticGlow)
        assertTrue(settings.effectiveEncodingStrategy)
        // 800×480 at 60 FPS exceeds level 2.2's 27 FPS macroblock budget.
        assertEquals(30, settings.effectiveSpsLevel)
        assertEquals(1200, settings.effectiveActiveDelayMillis)
        val options = settings.toStreamOptions(60)
        assertEquals(1200, options.activeDelayMs())
        assertEquals(15, options.staticFlashSeconds())
        assertEquals(NiuStaticFlashStyle.WATER.ordinal, options.staticFlashStyle())
        assertTrue(options.staticFlashGlow())
        assertTrue(options.encodingStrategy())
        assertEquals(30, options.spsLevel())

        // U3 Pro 480×192 at 60 FPS fits level 2.2.
        val u3Settings = NiuSettings.defaultFor(u3).copy(encodingStrategyEnabled = true)
        assertTrue(u3Settings.effectiveEncodingStrategy)
        assertEquals(22, u3Settings.effectiveSpsLevel)

        // 800×480 at 20 FPS fits level 2.2; at 30 FPS it does not.
        assertEquals(22, settings.copy(fps = 20).effectiveSpsLevel)
        assertEquals(30, settings.copy(fps = 30).effectiveSpsLevel)

        // Glow only works with animation styles and an enabled interval.
        assertFalse(settings.copy(staticFlashStyle = NiuStaticFlashStyle.DIM).effectiveStaticGlow)
        assertFalse(settings.copy(staticFlashStyle = NiuStaticFlashStyle.BLACK).effectiveStaticGlow)
        assertFalse(settings.copy(staticFlashSeconds = 0).effectiveStaticGlow)

        for (mode in NiuConnectionMode.entries) {
            val other = settings.copy(connectionMode = mode, dashboardHotspotCompatEnabled = false)
            assertEquals(mode == NiuConnectionMode.DASHBOARD_WIFI, other.dashboardHotspotCompatActive)
            assertEquals(15, other.effectiveStaticFlashSeconds)
            assertEquals(NiuStaticFlashStyle.WATER, other.effectiveStaticFlashStyle)
            assertTrue(other.effectiveStaticGlow)
            assertTrue(other.effectiveEncodingStrategy)
            assertEquals(1200, other.effectiveActiveDelayMillis)
            assertEquals(NiuStaticFlashStyle.WATER.ordinal, other.toStreamOptions(60).staticFlashStyle())
        }
    }

    @Test fun allWifiModelsRetainExplicitSettings() {
        for (model in listOf(wind, InstrumentModel.NIU_NXT_HYPER, InstrumentModel.NIU_FX_PRO_2025,
            InstrumentModel.NIU_NX_PRO_2025, InstrumentModel.NIU_NXT_MASTER_2025)) {
            val dirty = NiuSettings.defaultFor(model).copy(
                staticFlashSeconds = 15,
                staticFlashStyle = NiuStaticFlashStyle.BLACK,
                staticGlowEnabled = true,
                encodingStrategyEnabled = true,
                activeDelayEnabled = true,
                activeDelayTenths = 20,
            )
            val clean = dirty.sanitizedFor(model)
            assertEquals(15, clean.staticFlashSeconds)
            assertEquals(NiuStaticFlashStyle.BLACK, clean.staticFlashStyle)
            assertTrue(clean.staticGlowEnabled)
            assertFalse(clean.effectiveStaticGlow)
            assertTrue(clean.encodingStrategyEnabled)
            assertTrue(clean.activeDelayEnabled)
            assertEquals(20, clean.activeDelayTenths)
            assertEquals(15, clean.effectiveStaticFlashSeconds)
            assertEquals(2000, clean.effectiveActiveDelayMillis)
        }
    }

    @Test fun windPro2026KeepsOriginalStreamOptions() {
        val settings = NiuSettings.defaultFor(wind).copy(connectionMode = NiuConnectionMode.WIFI_DIRECT_P2P,
            staticFlashSeconds = 15,
            staticFlashStyle = NiuStaticFlashStyle.WATER,
            staticGlowEnabled = true,
            encodingStrategyEnabled = true,
            activeDelayEnabled = true,
            activeDelayTenths = 5,
        ).sanitizedFor(wind)
        val options = settings.toStreamOptions()
        assertEquals(500, options.activeDelayMs())
        assertEquals(15, options.staticFlashSeconds())
        assertEquals(NiuStaticFlashStyle.WATER.ordinal, options.staticFlashStyle())
        assertTrue(options.staticFlashGlow())
        assertTrue(options.encodingStrategy())
        // Existing NX direct defaults and strict/heartbeat behavior are untouched.
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, settings.effectivePacketFormat)
        assertEquals(1, settings.gopSeconds)
        assertFalse(settings.dashboardHotspotCompatActive)
    }

    @Test fun intervalAndDelayRangesValidate() {
        val base = NiuSettings.defaultFor(nxHyper)
        for (seconds in listOf(0, 5, 8, 10, 15, 20, 25, 30)) {
            assertNull(base.copy(staticFlashSeconds = seconds).validationMessage(nxHyper))
        }
        assertNotNull(base.copy(staticFlashSeconds = 7).validationMessage(nxHyper))
        assertNotNull(base.copy(staticFlashSeconds = 31).validationMessage(nxHyper))
        for (tenths in 1..20) {
            assertNull(base.copy(activeDelayTenths = tenths).validationMessage(nxHyper))
            assertEquals(tenths * 100, base.copy(activeDelayEnabled = true, activeDelayTenths = tenths)
                .effectiveActiveDelayMillis)
        }
        assertNotNull(base.copy(activeDelayTenths = 0).validationMessage(nxHyper))
        assertNotNull(base.copy(activeDelayTenths = 21).validationMessage(nxHyper))
        assertEquals("0.5 秒", niuActiveDelayLabel(5))
        assertEquals("关闭", niuStaticFlashIntervalLabel(0))
        assertEquals("15 秒", niuStaticFlashIntervalLabel(15))
    }

    @Test fun codecRoundTripsNewFieldsAndLegacyJsonLeavesThemOff() {
        val settings = enabledCompat(nxHyper)
        val raw = NiuSettingsCodec.encode(settings)
        val decoded = NiuSettingsCodec.decode(raw, NiuSettings.defaultFor(nxHyper), nxHyper)
        assertEquals(settings, decoded)
        assertEquals(15, decoded.staticFlashSeconds)
        assertEquals(NiuStaticFlashStyle.WATER, decoded.staticFlashStyle)
        assertTrue(decoded.staticGlowEnabled)
        assertTrue(decoded.encodingStrategyEnabled)
        assertTrue(decoded.activeDelayEnabled)
        assertEquals(12, decoded.activeDelayTenths)

        // Legacy/partial JSON must leave the new options off with defaults.
        val legacy = JSONObject(raw).apply {
            remove("staticFlashSeconds")
            remove("staticFlashStyle")
            remove("staticGlow")
            remove("encodingStrategy")
            remove("activeDelay")
            remove("activeDelayTenths")
        }.toString()
        val loaded = NiuSettingsCodec.decode(legacy, NiuSettings.defaultFor(nxHyper), nxHyper)
        assertEquals(0, loaded.staticFlashSeconds)
        assertEquals(NiuStaticFlashStyle.BREATHE, loaded.staticFlashStyle)
        assertFalse(loaded.staticGlowEnabled)
        assertFalse(loaded.encodingStrategyEnabled)
        assertFalse(loaded.activeDelayEnabled)
        assertEquals(NIU_DEFAULT_ACTIVE_DELAY_TENTHS, loaded.activeDelayTenths)
    }

    @Test fun snapshotRoundTripsNewFieldsAndLegacySnapshotKeepsDefaults() {
        val settings = enabledCompat(nxHyper)
        val snapshot = NiuProfileSnapshotCodec.snapshot(settings)
        val raw = NiuProfileSnapshotCodec.encodeWifi(snapshot, nxHyper, NiuConnectionMode.DASHBOARD_WIFI)
        assertNotNull(raw)
        val decoded = NiuProfileSnapshotCodec.decodeWifi(raw, nxHyper, NiuConnectionMode.DASHBOARD_WIFI)
        assertEquals(15, decoded?.staticFlashSeconds)
        assertEquals(NiuStaticFlashStyle.WATER, decoded?.staticFlashStyle)
        assertEquals(true, decoded?.staticGlowEnabled)
        assertEquals(true, decoded?.encodingStrategyEnabled)
        assertEquals(true, decoded?.activeDelayEnabled)
        assertEquals(12, decoded?.activeDelayTenths)
        val restored = NiuProfileSnapshotCodec.applyWifi(decoded!!, NiuSettings.defaultFor(nxHyper))!!
        assertEquals(15, restored.staticFlashSeconds)
        assertEquals(NiuStaticFlashStyle.WATER, restored.staticFlashStyle)
        assertTrue(restored.staticGlowEnabled)
        assertTrue(restored.encodingStrategyEnabled)
        assertTrue(restored.activeDelayEnabled)
        assertEquals(12, restored.activeDelayTenths)

        // A snapshot for another model must never enable these fields there.
        val other = NiuProfileSnapshotCodec.applyWifi(snapshot, NiuSettings.defaultFor(wind))!!
        assertEquals(0, other.staticFlashSeconds)
        assertFalse(other.staticGlowEnabled)
        assertFalse(other.encodingStrategyEnabled)
        assertFalse(other.activeDelayEnabled)

        // Old snapshots without the new keys decode with defaults off.
        val legacy = JSONObject(raw!!).apply {
            remove("staticFlashSeconds")
            remove("staticFlashStyle")
            remove("staticGlow")
            remove("encodingStrategy")
            remove("activeDelay")
            remove("activeDelayTenths")
        }.toString()
        val legacySnapshot = NiuProfileSnapshotCodec.decodeWifi(legacy, nxHyper, NiuConnectionMode.DASHBOARD_WIFI)
        assertNotNull(legacySnapshot)
        assertEquals(0, legacySnapshot!!.staticFlashSeconds)
        assertEquals(NiuStaticFlashStyle.BREATHE, legacySnapshot.staticFlashStyle)
        assertFalse(legacySnapshot.staticGlowEnabled)
        assertFalse(legacySnapshot.encodingStrategyEnabled)
        assertFalse(legacySnapshot.activeDelayEnabled)
        assertEquals(NIU_DEFAULT_ACTIVE_DELAY_TENTHS, legacySnapshot.activeDelayTenths)
    }

    @Test fun statefulOverlayHelpersStayInBounds() {
        assertEquals(0.0, NiuStaticOverlay.brightnessDelta(0L), 1e-9)
        assertEquals(0.0, NiuStaticOverlay.brightnessDelta(2_500L), 0.0001)
        assertTrue(NiuStaticOverlay.brightnessAlpha(1_250L) > 0)
        assertTrue(NiuStaticOverlay.brightnessAlpha(1_250L) <= 255)
        assertTrue(NiuStaticOverlay.waterCenterX(0L, 480) >= 0f)
        assertTrue(NiuStaticOverlay.waterCenterX(0L, 480) <= 480f)
        assertTrue(NiuStaticOverlay.ringCenterY(0L, 192) >= 0f)
        assertTrue(NiuStaticOverlay.ringRadius(480, 192) > 0f)
    }

    @Test fun overlayUsesSpecifiedPeriodsAmplitudesSoftGlowAndDarkAlpha() {
        assertEquals(0.03, NiuStaticOverlay.brightnessDelta(1_300L), 1e-4)
        assertEquals(-0.03, NiuStaticOverlay.brightnessDelta(3_800L), 1e-4)
        assertEquals(0.0, NiuStaticOverlay.brightnessDelta(5_000L), 1e-6)
        assertEquals(0.0, NiuStaticOverlay.animationAngle(0L), 1e-6)
        assertEquals(0.0, NiuStaticOverlay.animationAngle(8_000L), 1e-6)
        assertTrue(NiuStaticOverlay.animationAngle(4_000L) > 2.5)
        // 8 s circular trajectory: water and the opposite soft glow move in opposite directions.
        val waterX = NiuStaticOverlay.waterCenterX(0L, 480)
        val ringX = NiuStaticOverlay.ringCenterX(0L, 480)
        assertEquals(374.4f, waterX, 0.01f)
        assertEquals(86.4f, ringX, 0.01f)
        assertTrue(waterX > 240f && ringX < 240f)
        assertEquals(192f * 0.42f, NiuStaticOverlay.waterRadius(480, 192), 0.01f)
        assertEquals(192f * 0.55f, NiuStaticOverlay.ringRadius(480, 192), 0.01f)
        assertEquals(15, NiuStaticOverlay.glowAlpha()) // 0.06 * 255
        assertEquals(31, NiuStaticOverlay.dimAlpha()) // 0.12 * 255
    }
}
