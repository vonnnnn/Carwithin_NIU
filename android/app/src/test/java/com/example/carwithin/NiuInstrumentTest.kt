package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuInstrumentTest {
    private val standardModels = listOf(
        InstrumentModel.NIU_480,
        InstrumentModel.NIU_1024,
    )

    @Test
    fun allNiuWifiPresetsRequest60FpsUnlessManuallyOverridden() {
        for (model in InstrumentModel.entries.filter { it.usesNiu }) {
            val defaults = NiuSettings.defaultFor(model)
            val capture = niuPhoneHotspotCaptureModel(model)
            val expectedSource = if (capture) NiuSourceFrameRate.FPS30 else NiuSourceFrameRate.FPS60
            val expectedFps = if (capture) 30 else 60
            assertEquals(model.name, expectedSource, defaults.sourceFrameRate)
            assertEquals(model.name, expectedFps, defaults.toStreamOptions().sourceFps())
            val manual = defaults.copy(sourceFrameRate = NiuSourceFrameRate.FPS60)
            assertEquals(60, NiuSettingsCodec.decode(NiuSettingsCodec.encode(manual), defaults, model).resolvedSourceFps())
            assertEquals(expectedFps, NiuSettings.standardFor(model, manual).resolvedSourceFps())
        }
    }

    @Test
    fun niuModelsExposeTheirSuggestedSizes() {
        val expected = mapOf(
            InstrumentModel.NIU_NXT_HYPER to (800 to 260),
            InstrumentModel.NIU_NX_HYPER to (800 to 480),
            InstrumentModel.NIU_OS_FIVE to (800 to 480),
            InstrumentModel.NIU_NX_PRO_2025 to (800 to 480),
            InstrumentModel.NIU_FX_PRO_2025 to (800 to 480),
            InstrumentModel.NIU_NXT_MASTER_2025 to (800 to 336),
            InstrumentModel.NIU_FXT_ULTRA_2025 to (800 to 336),
            InstrumentModel.NIU_U3_2026 to (480 to 192),
            InstrumentModel.NIU_480 to (480 to 192),
            InstrumentModel.NIU_1024 to (1024 to 600),
        )
        for ((model, size) in expected) {
            val profile = requireNotNull(model.profile)
            assertEquals(size.first, profile.width())
            assertEquals(size.second, profile.height())
            assertEquals(StreamProfile.Transport.NIU_TCP, profile.transport())
            assertEquals(StreamProfile.Codec.H264, profile.codec())
            assertEquals(StreamProfile.Scale.FIT, profile.scale())
            assertEquals(60, profile.fps())
            assertEquals(6_000_000, profile.bitrate())
            assertTrue(model.usesNiu)
            assertTrue(model.usesWifiApOnly)
            assertTrue(model.supportsAp)
            assertEquals("192.168.1.1", model.apGateway)
            assertFalse(model.usesNamedAp)
            assertFalse(model.supportsVehicleBle)
            assertFalse(model.matches("NIU Link+ 1234"))
            assertFalse(model.matchesP2p("NIU Link+ 1234", false))
            assertEquals(profile, StreamProfile.decode(profile.encode()))
        }
    }

    @Test
    fun bothPacketFormatsAreAvailableOnEveryLegacyStandardModel() {
        for (model in standardModels) {
            val countdown = NiuSettings.defaultFor(model).copy(
                connectionMode = NiuConnectionMode.CONFIGURED_NETWORK,
            )
            assertEquals(NiuPacketFormat.COUNTDOWN, countdown.packetFormat)
            assertEquals(60, countdown.fps)
            assertEquals(6_000_000, countdown.effectiveBitrate)
            assertEquals(1, countdown.gopSeconds)
            assertEquals(StreamProfile.Transport.NIU_TCP, countdown.toStreamProfile(model).transport())
            assertTrue(countdown.toStreamOptions().checksum())

            val timestamp = countdown.copy(packetFormat = NiuPacketFormat.TIMESTAMP)
            assertEquals(StreamProfile.Transport.NIU_NX2025_TCP, timestamp.toStreamProfile(model).transport())
            assertTrue(timestamp.toStreamOptions().checksum())
        }
    }

    @Test
    fun nxtUltraAndU3DefaultsUseSixtyFpsSixMbps() {
        val ultra = NiuSettings.defaultFor(InstrumentModel.NIU_NXT_MASTER_2025)
        assertEquals(800, ultra.width)
        assertEquals(336, ultra.height)
        assertEquals(60, ultra.fps)
        assertEquals(6_000_000, ultra.effectiveBitrate)
        assertEquals(NiuSourceFrameRate.FPS60, ultra.sourceFrameRate)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, ultra.effectivePacketFormat)
        assertTrue(ultra.strictNavigation)
        assertFalse(ultra.heartbeatEnabled)
        assertFalse(ultra.replyLogging)

        val u3 = NiuSettings.defaultFor(InstrumentModel.NIU_U3_2026)
        assertEquals(480, u3.width)
        assertEquals(192, u3.height)
        assertEquals(60, u3.fps)
        assertEquals(6_000_000, u3.effectiveBitrate)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, u3.connectionMode)
        assertTrue(u3.dashboardHotspotCompatActive)
    }

    @Test
    fun nxProSupportsExplicitP2pTimestampCountdownAndCompatibleStartupKeepingManualChoiceOutsideP2p() {
        val p2p = NiuSettings.defaultFor(InstrumentModel.NIU_OS_FIVE).copy(connectionMode = NiuConnectionMode.WIFI_DIRECT_P2P)
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P, p2p.connectionMode)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, p2p.packetFormat)
        assertTrue(p2p.strictNavigation)
        assertFalse(p2p.heartbeatEnabled)
        assertTrue(p2p.p2pTransmitActive)
        assertEquals(NiuNxStartupStrategy.COMPATIBLE, p2p.nxStartupStrategy)
        assertTrue(p2p.nxCompatibleStartupActive)
        assertEquals(StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP, p2p.toStreamProfile(InstrumentModel.NIU_OS_FIVE).transport())
        val options = p2p.toStreamOptions()
        assertTrue(options.checksum())
        assertFalse(options.strictNavigation())
        assertTrue(options.heartbeatEnabled())
        assertFalse(options.idleHeartbeatEnabled())
        assertTrue(options.nxCompatibleStartup())
        assertEquals(2, options.heartbeatIntervalSeconds())
        assertEquals(30, options.heartbeatTimeoutSeconds())

        val dashboard = p2p.copy(
            connectionMode = NiuConnectionMode.DASHBOARD_WIFI,
            packetFormat = NiuPacketFormat.COUNTDOWN,
            checksum = false,
            strictNavigation = false,
            heartbeatEnabled = true,
        )
        assertFalse(dashboard.p2pTransmitActive)
        assertEquals(StreamProfile.Transport.NIU_TCP, dashboard.toStreamProfile(InstrumentModel.NIU_OS_FIVE).transport())
        assertFalse(dashboard.toStreamOptions().checksum())
        assertFalse(dashboard.toStreamOptions().strictNavigation())
        assertFalse(dashboard.toStreamOptions().heartbeatEnabled())
    }

    @Test
    fun sourceCanvasKeepsNiuStreamAtItsActualSize() {
        val phoneWidth = 1220
        val phoneHeight = 2656
        assertEquals(984 to 320, resolveCarLifeCanvas(
            CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL, InstrumentModel.NIU_NXT_HYPER, phoneWidth, phoneHeight))
        assertEquals(800 to 320, resolveCarLifeCanvas(
            CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL, InstrumentModel.NIU_480, phoneWidth, phoneHeight))
        assertEquals(1024 to 600, resolveCarLifeCanvas(
            CarLifeResolutionMode.INSTRUMENT_PROPORTIONAL, InstrumentModel.NIU_1024, phoneWidth, phoneHeight))
        assertEquals(800 to 320, niuCarLifeCanvas(480, 192))
        assertEquals(480, InstrumentModel.NIU_480.profile?.width())
        assertEquals(192, InstrumentModel.NIU_480.profile?.height())
    }

    @Test(expected = IllegalArgumentException::class)
    fun niuTransportRejectsJpeg() {
        StreamProfile(
            480, 192, 15, 1_000_000, 0, StreamProfile.Scale.FIT,
            StreamProfile.Codec.JPEG, 80, StreamProfile.Transport.NIU_TCP,
        )
    }
}
