package com.example.carwithin

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuFiveAdaptationTest {
    @Test
    fun presetLabelsRespectAndroidWindProDirectAndManualOverrides() {
        val wind = InstrumentModel.NIU_OS_FIVE
        assertFalse(wind.resetsToDashboardWifiOnSelection)
        val direct = NiuSettings.defaultFor(wind)
        assertEquals("Wi-Fi Direct", direct.connectionMode.presetLabel)
        assertEquals("仪表 Wi-Fi", direct.copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI).connectionMode.presetLabel)
        for (model in listOf(InstrumentModel.NIU_NXT_HYPER, InstrumentModel.NIU_NX_HYPER, InstrumentModel.NIU_U3_2026)) {
            assertTrue(model.resetsToDashboardWifiOnSelection)
            assertEquals("仪表 Wi-Fi", NiuSettings.defaultFor(model).connectionMode.presetLabel)
        }
        for (model in listOf(InstrumentModel.NIU_NX_PRO_2025, InstrumentModel.NIU_FX_PRO_2025,
                InstrumentModel.NIU_NXT_MASTER_2025, InstrumentModel.NIU_FXT_ULTRA_2025)) {
            assertFalse(model.resetsToDashboardWifiOnSelection)
            assertEquals("兼容 Wi-Fi", NiuSettings.defaultFor(model).connectionTitle)
        }
    }

    @Test
    fun adaptivePacingUsesWholeFrameTiersAndUserDelayAsLowerBound() {
        assertEquals(0.5, NiuAdaptiveFragmentPacing.delayMillis(0, 0), 0.0001)
        assertEquals(0.5, NiuAdaptiveFragmentPacing.delayMillis(8 * 1024 - 1, 0), 0.0001)
        assertEquals(1.0, NiuAdaptiveFragmentPacing.delayMillis(8 * 1024, 0), 0.0001)
        assertEquals(1.0, NiuAdaptiveFragmentPacing.delayMillis(16 * 1024 - 1, 0), 0.0001)
        assertEquals(2.0, NiuAdaptiveFragmentPacing.delayMillis(16 * 1024, 0), 0.0001)
        assertEquals(2.0, NiuAdaptiveFragmentPacing.delayMillis(24 * 1024 - 1, 0), 0.0001)
        assertEquals(4.0, NiuAdaptiveFragmentPacing.delayMillis(24 * 1024, 0), 0.0001)
        assertEquals(4.0, NiuAdaptiveFragmentPacing.delayMillis(32 * 1024 - 1, 0), 0.0001)
        assertEquals(6.0, NiuAdaptiveFragmentPacing.delayMillis(32 * 1024, 0), 0.0001)
        // User delay is a lower bound in all tiers.
        assertEquals(1.0, NiuAdaptiveFragmentPacing.delayMillis(1024, 1), 0.0001)
        assertEquals(10.0, NiuAdaptiveFragmentPacing.delayMillis(1024, 10), 0.0001)
        assertEquals(10.0, NiuAdaptiveFragmentPacing.delayMillis(64 * 1024, 10), 0.0001)
    }

    @Test
    fun linkWatchdogAddsActiveDelayMarginToWriteStallThreshold() {
        val w = NiuLinkWatchdog()
        w.reset(0L, true)
        w.markRuntimeStarted(0L)
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(20_000_000_001L, -1L, false))
        assertEquals(NiuLinkWatchdog.Trigger.REPLY_IDLE, w.evaluate(20_000_000_001L, -1L))
        w.reset(0L, true)
        w.markRuntimeStarted(0L)
        w.setWriteStallMarginNanos(500_000_000L)
        w.noteSuccessfulWrite(1_000_000_000L)
        w.noteSourceActivity(5_000_000_000L)
        w.noteInboundData(5_000_000_000L)
        // Base 4 s plus the 0.5 s active-delay margin: the write-stall boundary moves to 5.5 s.
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(5_000_000_000L, -1L))
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(5_500_000_000L, -1L))
        assertEquals(NiuLinkWatchdog.Trigger.WRITE_STALL, w.evaluate(5_500_000_001L, -1L))

        // Reset keeps the configured margin; clearing it restores the original 4 s rule.
        w.reset(0L, true)
        w.markRuntimeStarted(0L)
        w.noteSuccessfulWrite(1_000_000_000L)
        w.noteSourceActivity(5_000_000_000L)
        w.noteInboundData(5_000_000_000L)
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(5_500_000_000L, -1L))
        assertEquals(NiuLinkWatchdog.Trigger.WRITE_STALL, w.evaluate(5_500_000_001L, -1L))
        w.setWriteStallMarginNanos(0L)
        w.reset(0L, true)
        w.markRuntimeStarted(0L)
        w.noteSuccessfulWrite(1_000_000_000L)
        w.noteSourceActivity(5_000_000_000L)
        w.noteInboundData(5_000_000_000L)
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(5_000_000_000L, -1L))
        assertEquals(NiuLinkWatchdog.Trigger.WRITE_STALL, w.evaluate(5_000_000_001L, -1L))
    }

    @Test
    fun linkWatchdogHonorsBoundariesResetsPerSessionAndStopsOnRefusal() {
        val w = NiuLinkWatchdog()
        w.reset(0L, true)
        // Waiting for the first frame is excluded.
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(100_000_000_000L, 200_000L))
        w.markRuntimeStarted(0L)
        // 20 s no inbound data.
        assertEquals(NiuLinkWatchdog.Trigger.NONE,
            w.evaluate(NiuLinkWatchdog.REPLY_IDLE_NANOS - 1L, -1L))
        assertEquals(NiuLinkWatchdog.Trigger.REPLY_IDLE,
            w.evaluate(NiuLinkWatchdog.REPLY_IDLE_NANOS, -1L))
        w.noteInboundData(5_000_000_000L)
        assertEquals(NiuLinkWatchdog.Trigger.NONE,
            w.evaluate(5_000_000_000L + NiuLinkWatchdog.REPLY_IDLE_NANOS - 1L, -1L))

        // New source within 2 s but no successful write for >4 s.
        w.reset(0L, true)
        w.markRuntimeStarted(0L)
        w.noteSuccessfulWrite(1_000_000_000L)
        w.noteSourceActivity(5_000_000_000L)
        w.noteInboundData(5_000_000_000L)
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(5_000_000_000L, -1L))
        assertEquals(NiuLinkWatchdog.Trigger.WRITE_STALL, w.evaluate(5_000_000_001L, -1L))
        // Source older than 2 s never triggers the write-stall rule.
        w.noteInboundData(6_000_000_000L)
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(8_000_000_001L, -1L))

        // Backlog must stay above 96 KiB continuously for >3 s.
        w.reset(0L, true)
        w.markRuntimeStarted(0L)
        w.noteInboundData(0L)
        val over = NiuLinkWatchdog.BACKLOG_LIMIT_BYTES + 1
        assertEquals(NiuLinkWatchdog.Trigger.NONE,
            w.evaluate(0L, NiuLinkWatchdog.BACKLOG_LIMIT_BYTES))
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(1_000_000_000L, over))
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(4_000_000_000L, over))
        assertEquals(NiuLinkWatchdog.Trigger.BACKLOG, w.evaluate(4_000_000_001L, over))
        // Unsupported (-1) or small queue clears the continuous timer.
        w.reset(0L, true)
        w.markRuntimeStarted(0L)
        w.noteInboundData(0L)
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(1_000_000_000L, over))
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(2_000_000_000L, -1L))
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(4_500_000_000L, over))
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(6_000_000_000L, over))
        assertEquals(NiuLinkWatchdog.Trigger.BACKLOG, w.evaluate(7_500_000_001L, over))

        // Refusal/stop and disabled sessions never trigger; reset clears old session state.
        w.reset(0L, true)
        w.markRuntimeStarted(0L)
        w.stop()
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(30_000_000_000L, over))
        w.reset(0L, false)
        w.markRuntimeStarted(0L)
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(30_000_000_000L, over))
        w.reset(0L, true)
        w.markRuntimeStarted(0L)
        w.noteInboundData(1_000_000_000L)
        assertEquals(NiuLinkWatchdog.Trigger.NONE, w.evaluate(2_000_000_000L, -1L))
        assertTrue(NiuLinkWatchdog.message(NiuLinkWatchdog.Trigger.REPLY_IDLE).contains("20 秒"))
        assertTrue(NiuLinkWatchdog.message(NiuLinkWatchdog.Trigger.WRITE_STALL).contains("4 秒"))
        assertTrue(NiuLinkWatchdog.message(NiuLinkWatchdog.Trigger.BACKLOG).contains("96 KiB"))
    }

    @Test
    fun nxHyperDefaultsAreDashboardCompatAndSavedOffChoicesRoundTrip() {
        val model = InstrumentModel.NIU_NX_HYPER
        val defaults = NiuSettings.defaultFor(model)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, defaults.connectionMode)
        assertEquals(800, defaults.width)
        assertEquals(480, defaults.height)
        assertEquals(60, defaults.fps)
        assertEquals(6, defaults.fixedMbps)
        assertEquals(6_000_000, defaults.effectiveBitrate)
        assertEquals(NiuQuality.EXTREME, defaults.quality)
        assertEquals(NiuSourceFrameRate.FPS60, defaults.sourceFrameRate)
        assertEquals(60, defaults.resolvedSourceFps())
        assertEquals(2, defaults.gopSeconds)
        assertTrue(defaults.fragmentedWrite)
        assertEquals(1, defaults.fragmentDelayMs)
        assertEquals(3000, defaults.autoRefreshMs)
        assertFalse(defaults.refreshAfterMotion)
        assertTrue(defaults.dashboardHotspotCompatEnabled)
        assertTrue(defaults.dashboardHotspotCompatActive)
        assertTrue(defaults.effectiveAdaptiveFragmentPacing)
        assertTrue(defaults.effectiveAutoReconnectOnStall)
        assertEquals(NiuPacketFormat.COUNTDOWN, defaults.effectivePacketFormat)
        assertFalse(defaults.effectiveChecksum)
        assertFalse(defaults.effectiveStrictNavigation)
        assertFalse(defaults.effectiveHeartbeatEnabled)
        assertFalse(defaults.effectiveIdleHeartbeatEnabled)
        assertEquals(0, defaults.effectiveHeartbeatTimeoutSeconds)
        assertEquals(StreamProfile.Transport.NIU_TCP, defaults.toStreamProfile(model).transport())
        assertNull(defaults.validationMessage(model))
        assertEquals(defaults, NiuSettingsCodec.decode(NiuSettingsCodec.encode(defaults), defaults, model))

        // Disabling compat restores the saved normal session controls while keeping them intact.
        val off = defaults.copy(
            dashboardHotspotCompatEnabled = false,
            packetFormat = NiuPacketFormat.TIMESTAMP,
            checksum = true,
            strictNavigation = true,
            heartbeatEnabled = true,
            heartbeatIntervalSeconds = 5,
            heartbeatTimeoutSeconds = 30,
        )
        assertTrue(off.dashboardHotspotCompatActive)
        assertTrue(off.effectiveAdaptiveFragmentPacing)
        assertTrue(off.effectiveAutoReconnectOnStall)
        assertEquals(NiuPacketFormat.COUNTDOWN, off.effectivePacketFormat)
        assertFalse(off.effectiveChecksum)
        assertFalse(off.effectiveStrictNavigation)
        assertFalse(off.effectiveHeartbeatEnabled)
        assertEquals(3, off.effectiveHeartbeatIntervalSeconds)
        assertEquals(0, off.effectiveHeartbeatTimeoutSeconds)
        val decoded = NiuSettingsCodec.decode(NiuSettingsCodec.encode(off), defaults, model)
        assertEquals(off, decoded)
        assertTrue(decoded.dashboardHotspotCompatActive)
        // Enabling compat again overrides the saved timestamp/CRC/strict/heartbeat choices.
        val on = decoded.copy(dashboardHotspotCompatEnabled = true)
        assertEquals(NiuPacketFormat.COUNTDOWN, on.effectivePacketFormat)
        assertFalse(on.effectiveChecksum)
        assertFalse(on.effectiveStrictNavigation)
        assertFalse(on.effectiveHeartbeatEnabled)
        assertEquals(StreamProfile.Transport.NIU_TCP, on.toStreamProfile(model).transport())

        // Only dashboard Wi-Fi activates compat; P2P/phone/configured keep compatibility off.
        for (mode in listOf(
            NiuConnectionMode.WIFI_DIRECT_P2P,
            NiuConnectionMode.PHONE_HOTSPOT,
            NiuConnectionMode.CONFIGURED_NETWORK,
        )) {
            val other = defaults.copy(connectionMode = mode)
            assertFalse("$mode must not activate compat", other.dashboardHotspotCompatActive)
            assertEquals(NiuPacketFormat.COUNTDOWN, other.effectivePacketFormat)
        }
        // Manual IP stays first; blank override uses gateway route source default.
        val manual = defaults.copy(ipOverride = "192.168.1.23")
        assertEquals("192.168.1.23", manual.targetOverride())
        assertEquals("", defaults.targetOverride())
    }

    @Test
    fun nxWindPro2026IsNeverChangedByNewCompatSettingsOrFlags() {
        val model = InstrumentModel.NIU_OS_FIVE
        val defaults = NiuSettings.defaultFor(model).copy(connectionMode = NiuConnectionMode.WIFI_DIRECT_P2P)
        assertTrue(defaults.nxPro2026)
        assertFalse(defaults.nxHyper)
        assertFalse(defaults.u3Pro2026)
        assertFalse(defaults.dashboardHotspotCompatEnabled)
        assertFalse(defaults.adaptiveFragmentPacing)
        assertFalse(defaults.autoReconnectOnStall)
        assertFalse(defaults.dashboardHotspotCompatActive)
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P, defaults.connectionMode)
        assertEquals(800, defaults.width)
        assertEquals(480, defaults.height)
        assertEquals(60, defaults.fps)
        assertEquals(6_000_000, defaults.effectiveBitrate)
        assertEquals(1, defaults.gopSeconds)
        assertEquals(NiuSourceFrameRate.FPS60, defaults.sourceFrameRate)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, defaults.effectivePacketFormat)
        assertTrue(defaults.effectiveChecksum)
        assertEquals(StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP, defaults.toStreamProfile(model).transport())
        val options = defaults.toStreamOptions()
        assertTrue(options.checksum())
        assertTrue(options.nxCompatibleStartup())
        assertFalse(options.idleHeartbeatEnabled())
        assertEquals(2, options.heartbeatIntervalSeconds())
        assertEquals(30, options.heartbeatTimeoutSeconds())
        assertFalse(options.dashboardHotspotCompat())
        assertFalse(options.adaptiveFragmentPacing())
        assertFalse(options.autoReconnectOnStall())

        // Injected compat flags are sanitized away and never affect an existing Wind Pro save.
        val injected = defaults.copy(
            dashboardHotspotCompatEnabled = true,
            adaptiveFragmentPacing = true,
            autoReconnectOnStall = true,
        )
        assertFalse(injected.dashboardHotspotCompatActive)
        val sanitized = injected.sanitizedFor(model)
        assertFalse(sanitized.dashboardHotspotCompatEnabled)
        assertTrue(sanitized.adaptiveFragmentPacing)
        assertTrue(sanitized.autoReconnectOnStall)
        assertTrue(sanitized.toStreamOptions().nxCompatibleStartup())
        val normal = defaults.copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI).sanitizedFor(model)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, normal.packetFormat)
        assertEquals(StreamProfile.Transport.NIU_TCP, normal.toStreamProfile(model).transport())
        assertTrue(normal.toStreamOptions().dashboardHotspotCompat())
    }

    @Test
    fun nxHyperU3DisplayMarginsRespectMinimumSideAndStayModelScoped() {
        assertEquals(OutputDisplayArea(top = 48), niuDefaultDisplayArea(InstrumentModel.NIU_NX_HYPER, 800, 480))
        // A 320-tall frame cannot fit 48 px while keeping the 320 px minimum side.
        assertEquals(OutputDisplayArea(), niuDefaultDisplayArea(InstrumentModel.NIU_NX_HYPER, 640, 320))
        assertEquals(OutputDisplayArea(), niuDefaultDisplayArea(InstrumentModel.NIU_U3_2026, 480, 192))
        assertEquals(OutputDisplayArea(), niuDefaultDisplayArea(InstrumentModel.NIU_U3_2026, 640, 384))
        // Wind Pro reserves 32 px when it fits. Other models keep their own defaults.
        assertEquals(OutputDisplayArea(top = 32), niuDefaultDisplayArea(InstrumentModel.NIU_OS_FIVE, 800, 480))
        assertEquals(OutputDisplayArea(), niuDefaultDisplayArea(InstrumentModel.NIU_OS_FIVE, 640, 320))
        assertEquals(800 to 480, niuModelDefaultVideoSize(InstrumentModel.NIU_OS_FIVE))
        assertEquals(OutputDisplayArea(), niuDefaultDisplayArea(InstrumentModel.NIU_NXT_HYPER, 800, 260))

        val hyper = NiuSettings.defaultFor(InstrumentModel.NIU_NX_HYPER)
        val u3 = NiuSettings.defaultFor(InstrumentModel.NIU_U3_2026)
        val windPro = NiuSettings.defaultFor(InstrumentModel.NIU_OS_FIVE)
        assertEquals("output_area_NIU_NX_HYPER_800x480",
            niuDisplayAreaKey(InstrumentModel.NIU_NX_HYPER, hyper))
        assertEquals("output_area_NIU_U3_2026", niuDisplayAreaKey(InstrumentModel.NIU_U3_2026, u3))
        assertFalse(niuDisplayAreaKey(InstrumentModel.NIU_NX_HYPER, hyper) ==
            niuDisplayAreaKey(InstrumentModel.NIU_OS_FIVE, windPro))
        val custom = NiuSettings.customFor(InstrumentModel.NIU_U3_2026, 640, 384, u3)
        assertTrue(custom.u3Pro2026)
        assertTrue(custom.dashboardHotspotCompatActive)
        val u3CustomKey = niuDisplayAreaKey(InstrumentModel.NIU_U3_2026, custom)
        assertEquals("output_area_NIU_U3_2026_640x384", u3CustomKey)
        val otherCustom = NiuSettings.customFor(InstrumentModel.NIU_NXT_HYPER, 640, 384,
            NiuSettings.defaultFor(InstrumentModel.NIU_NXT_HYPER))
        assertNotEquals(u3CustomKey, niuDisplayAreaKey(InstrumentModel.NIU_NXT_HYPER, otherCustom))
    }

    @Test
    fun wifiSnapshotsPersistCompatFieldsAndLegacySnapshotsStayReadable() {
        val model = InstrumentModel.NIU_U3_2026
        val defaults = NiuSettings.defaultFor(model)
        val snapshot = NiuProfileSnapshotCodec.snapshot(defaults)
        assertTrue(snapshot.dashboardHotspotCompatEnabled)
        assertTrue(snapshot.adaptiveFragmentPacing)
        assertTrue(snapshot.autoReconnectOnStall)
        val raw = requireNotNull(
            NiuProfileSnapshotCodec.encodeWifi(snapshot, model, NiuConnectionMode.DASHBOARD_WIFI),
        )
        val decoded = requireNotNull(
            NiuProfileSnapshotCodec.decodeWifi(raw, model, NiuConnectionMode.DASHBOARD_WIFI),
        )
        assertEquals(snapshot, decoded)
        val restored = requireNotNull(NiuProfileSnapshotCodec.applyWifi(decoded, defaults))
        assertTrue(restored.dashboardHotspotCompatActive)
        assertTrue(restored.effectiveAdaptiveFragmentPacing)
        assertTrue(restored.effectiveAutoReconnectOnStall)

        // Legacy snapshot JSON without the new fields decodes as old behavior (off), never gains compat.
        val legacyRaw = JSONObject(raw).apply {
            remove("hotspotCompat")
            remove("adaptivePacing")
            remove("autoReconnect")
        }.toString()
        val legacy = requireNotNull(
            NiuProfileSnapshotCodec.decodeWifi(legacyRaw, model, NiuConnectionMode.DASHBOARD_WIFI),
        )
        assertFalse(legacy.dashboardHotspotCompatEnabled)
        assertFalse(legacy.adaptiveFragmentPacing)
        assertFalse(legacy.autoReconnectOnStall)
        val legacyRestored = requireNotNull(NiuProfileSnapshotCodec.applyWifi(legacy, defaults))
        assertTrue(legacyRestored.dashboardHotspotCompatActive)

        // Snapshot restore never injects compat into Android NX 风速 Pro and preserves its identity.
        val wind = InstrumentModel.NIU_OS_FIVE
        val windBase = NiuSettings.defaultFor(wind)
        val injected = requireNotNull(NiuProfileSnapshotCodec.applyWifi(decoded, windBase))
        assertFalse(injected.dashboardHotspotCompatEnabled)
        assertFalse(injected.dashboardHotspotCompatActive)
        assertTrue(injected.nxPro2026)
        assertEquals(StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP, injected.toStreamProfile(wind).transport())
    }

    @Test
    fun sharedBmsOverlayStillHonorsExistingVisibilitySwitchForRemoval() {
        val frame = BatteryCardFrame(
            BatteryCardConfig(enabled = true),
            BmsReading(78, 82.78, -12.3, null, null),
            "蚂蚁",
            readingEnabled = true,
        )
        assertTrue(frame.visible)
        assertFalse(frame.copy(config = frame.config.copy(enabled = false)).visible)
        assertFalse(frame.copy(readingEnabled = false).visible)
    }
}
