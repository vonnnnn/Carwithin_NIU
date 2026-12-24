package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuConnectionSettingsTest {
    @Test fun handlebarEditsCannotOverwriteWifiOrVideoSettings() {
        val base = NiuSettings.defaultFor(InstrumentModel.NIU_NX_PRO_2025)
        val edited = base.copy(wheelZoomEnabled = false, wheelInvert = true,
            wheelDoubleAction = HandlebarAction.PREVIOUS_TRACK, wheelDoubleKey = NiuWheelMediaKey.PREVIOUS)
        assertEquals(edited, base.withWheelControls(edited.copy(ipOverride = "192.168.1.42", width = 640)))
    }

    @Test fun wheelDoubleActionDefaultsToUnassignedAndKeepsOnlyTrackActions() {
        val vehicle = InstrumentModel.NIU_NX_PRO_2025
        val base = NiuSettings.defaultFor(vehicle)
        assertEquals(HandlebarAction.NONE, base.wheelDoubleAction)
        val custom = base.copy(wheelDoubleAction = HandlebarAction.PREVIOUS_TRACK,
            wheelDoubleKey = NiuWheelMediaKey.PREVIOUS, wheelInvert = true)
        val read = NiuSettingsCodec.decode(NiuSettingsCodec.encode(custom), base, vehicle)
        assertEquals(HandlebarAction.PREVIOUS_TRACK, read.wheelDoubleAction)
        assertEquals(NiuWheelMediaKey.PREVIOUS, read.wheelDoubleKey)
        assertTrue(read.wheelInvert)
        val missing = NiuSettingsCodec.decode("""{"wheelDoubleKey":"PREVIOUS"}""", base, vehicle)
        assertEquals(HandlebarAction.NONE, missing.wheelDoubleAction)
        assertEquals(NiuWheelMediaKey.PREVIOUS, missing.wheelDoubleKey)
        val explicitNext = NiuSettingsCodec.decode("""{"wheelDoubleAction":"NEXT_TRACK"}""", base, vehicle)
        assertEquals(HandlebarAction.NEXT_TRACK, explicitNext.wheelDoubleAction)
        val savedNone = base.copy(wheelDoubleAction = HandlebarAction.NONE)
        assertEquals(HandlebarAction.NONE,
            NiuSettingsCodec.decode(NiuSettingsCodec.encode(savedNone), base, vehicle).wheelDoubleAction)
        val explicitNone = NiuSettingsCodec.decode("""{"wheelDoubleAction":"NONE"}""", base, vehicle)
        assertEquals(HandlebarAction.NONE, explicitNone.wheelDoubleAction)
        for (raw in listOf("OK", "BACK", "PREVIOUS", "NEXT", "UNSUPPORTED")) {
            val unsupported = NiuSettingsCodec.decode("""{"wheelDoubleAction":"$raw"}""", base, vehicle)
            assertEquals(HandlebarAction.NONE, unsupported.wheelDoubleAction)
        }
        val legacy = base.copy(wheelDoubleAction = HandlebarAction.OK,
            wheelDoubleKey = NiuWheelMediaKey.PREVIOUS)
        val sanitized = legacy.sanitizedFor(vehicle)
        assertEquals(HandlebarAction.NONE, sanitized.wheelDoubleAction)
        assertEquals(NiuWheelMediaKey.PREVIOUS, sanitized.wheelDoubleKey)
    }

    @Test fun wheelDefaultsOnButRespectsSavedOffForEveryNiuModel() {
        for (vehicle in InstrumentModel.entries.filter { it.usesNiu }) {
            val base = NiuSettings.defaultFor(vehicle)
            assertTrue(base.wheelZoomEnabled)
            assertFalse(base.wheelInvert)
            val off = NiuSettingsCodec.encode(base.copy(wheelZoomEnabled = false))
            assertFalse(NiuSettingsCodec.decode(off, base, vehicle).wheelZoomEnabled)
        }
    }

    @Test fun onlyFour2025ModelsDefaultAndReselectToPhoneHotspot() {
        val phoneModels = setOf(
            InstrumentModel.NIU_NX_PRO_2025, InstrumentModel.NIU_FX_PRO_2025,
            InstrumentModel.NIU_NXT_MASTER_2025, InstrumentModel.NIU_FXT_ULTRA_2025,
        )
        for (vehicle in InstrumentModel.entries.filter { it.usesNiu }) {
            val stock = NiuSettings.defaultFor(vehicle)
            assertEquals(vehicle in phoneModels, stock.connectionMode == NiuConnectionMode.PHONE_HOTSPOT)
            if (vehicle !in phoneModels) continue
            val manual = stock.copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI, dashboardApRequested = true, fixedMbps = 4)
            assertEquals(stock.copy(fixedMbps = 4), manual.forBuiltinSelection(vehicle))
            assertEquals(stock, NiuProjectionRecommendation.settingsFor(vehicle, manual))
            assertEquals("手机 Wi-Fi", stock.connectionMode.presetLabel)
        }
    }

    @Test fun dashboardCompatibilityIsOptInAndSurvivesReload() {
        for (vehicle in InstrumentModel.entries.filter { it.usesNiu }) {
            val base = NiuSettings.defaultFor(vehicle)
            assertFalse(base.dashboardCompatibility)
            val enabled = base.copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI, dashboardApRequested = true)
            val restored = NiuSettingsCodec.decode(NiuSettingsCodec.encode(enabled), base, vehicle)
            assertTrue(restored.dashboardCompatibility)
            assertTrue(restored.effectiveStrictNavigation)
            assertTrue(restored.effectiveChecksum)
            assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, restored.effectivePacketFormat)
            assertTrue(restored.toStreamOptions().dashboardAP())
            assertFalse(restored.effectiveKeyframeMerge)
            assertEquals("兼容 Wi-Fi", restored.wifiPresetLabel(null))
            assertEquals("兼容 Wi-Fi · Dashboard", restored.wifiPresetLabel("Dashboard"))
            assertFalse(restored.copy(connectionMode = NiuConnectionMode.PHONE_HOTSPOT).dashboardCompatibility)
            assertFalse(restored.copy(connectionMode = NiuConnectionMode.WIFI_DIRECT_P2P).dashboardCompatibility)
            val normal = restored.copy(dashboardApRequested = false)
            assertFalse(NiuSettingsCodec.decode(NiuSettingsCodec.encode(normal), base, vehicle).dashboardCompatibility)
        }
    }

    @Test fun dashboardAckTimeoutRequiresFreshStatusBeforeSecondSocket() {
        val options = NiuSettings.defaultFor(InstrumentModel.NIU_FX_PRO_2025)
            .copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI, dashboardApRequested = true).toStreamOptions()
        assertTrue(options.dashboardAP())
        NiuConnectionTest.checkDashboardRecovery(options)
    }

    @Test fun nxProPhoneAndDashboardApSendIdenticalVideoPackets() {
        val phone = NiuSettings.defaultFor(InstrumentModel.NIU_NX_PRO_2025)
        val ap = phone.copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI, dashboardApRequested = true)
        for (settings in listOf(phone, ap)) {
            assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, settings.effectivePacketFormat)
            NiuConnectionTest.checkDoubleStartVideo(settings.toStreamOptions())
        }
    }

    private val model = InstrumentModel.NIU_OS_FIVE

    @Test fun allDashboardRoutesIgnoreOldHandshakeAndOtherNetworkOptions() {
        for (vehicle in InstrumentModel.entries.filter { it.usesNiu }) {
            val saved = NiuSettings.defaultFor(vehicle).copy(
                connectionMode = NiuConnectionMode.CONFIGURED_NETWORK, dashboardApRequested = false,
                strictNavigation = true, heartbeatEnabled = true, checksum = true,
                packetFormat = NiuPacketFormat.TIMESTAMP_COUNTDOWN, configuredIpOverride = "192.168.8.1",
            )
            val direct = saved.withSupportedConnectionMode()
            assertEquals(saved.copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI), direct)
            assertFalse(direct.effectiveStrictNavigation)
            assertFalse(direct.effectiveHeartbeatEnabled)
            assertFalse(direct.effectiveChecksum)
            assertEquals(NiuPacketFormat.COUNTDOWN, direct.effectivePacketFormat)
        }
    }

    @Test fun nxProSharesVideoSettingsButNotConnectionPolicy() {
        val p2p = NiuSettings.defaultFor(model)
        val wifi = p2p.copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI)
        assertTrue(p2p.wifiDirect)
        assertFalse(wifi.wifiDirect)
        assertEquals(StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP, p2p.toStreamProfile(model).transport())
        assertEquals(StreamProfile.Transport.NIU_TCP, wifi.toStreamProfile(model).transport())
        assertTrue(p2p.toStreamOptions().checksum())
        assertFalse(wifi.toStreamOptions().checksum())
        assertEquals(wifi.gopSeconds, p2p.gopSeconds)
        assertEquals(wifi.effectiveSpsLevel, p2p.effectiveSpsLevel)
        assertEquals(wifi.effectiveFps(), p2p.effectiveFps())
        assertEquals(wifi.effectiveBitrate, p2p.effectiveBitrate)
        assertFalse(wifi.effectiveHeartbeatEnabled)
        assertTrue(p2p.effectiveHeartbeatEnabled)
    }

    @Test fun nxDefaultConnectionIsDirectAndWheelOn() {
        val settings = NiuSettings.defaultFor(model)
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P, settings.connectionMode)
        assertEquals("", settings.targetOverride())
        assertEquals("", settings.hotspotIpOverride)
        assertEquals("", settings.configuredIpOverride)
        assertTrue(settings.wheelZoomEnabled)
        assertFalse(settings.wheelInvert)
        assertNull(settings.validationMessage(model))
    }

    @Test fun nonNxDefaultConnectionKeepsDashboardRoute() {
        val settings = NiuSettings.defaultFor(InstrumentModel.NIU_NXT_HYPER)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, settings.connectionMode)
        assertFalse(settings.nxPro2026)
    }

    @Test fun modeAndTargetsRoundTripIndependently() {
        val settings = NiuSettings.defaultFor(model).copy(
            connectionMode = NiuConnectionMode.PHONE_HOTSPOT,
            ipOverride = "192.168.1.1",
            hotspotIpOverride = "192.168.43.2",
            configuredIpOverride = "10.0.0.23",
            wheelZoomEnabled = true,
            wheelInvert = true,
        )
        val decoded = NiuSettingsCodec.decode(
            NiuSettingsCodec.encode(settings),
            NiuSettings.defaultFor(model),
            model,
        )
        assertEquals(settings, decoded)
        assertEquals("192.168.43.2", decoded.targetOverride())
        assertEquals("192.168.1.1", decoded.targetOverride(NiuConnectionMode.DASHBOARD_WIFI))
        assertEquals("10.0.0.23", decoded.targetOverride(NiuConnectionMode.CONFIGURED_NETWORK))
    }

    @Test fun changingModeNeverOverwritesTheOtherTargets() {
        val base = NiuSettings.defaultFor(model).copy(
            ipOverride = "192.168.1.1",
            hotspotIpOverride = "192.168.43.2",
        )
        val switched = base.copy(connectionMode = NiuConnectionMode.CONFIGURED_NETWORK)
            .withTargetOverride(NiuConnectionMode.CONFIGURED_NETWORK, "10.0.0.23")
        assertEquals("192.168.1.1", switched.ipOverride)
        assertEquals("192.168.43.2", switched.hotspotIpOverride)
        assertEquals("10.0.0.23", switched.configuredIpOverride)
        assertEquals(NiuConnectionMode.CONFIGURED_NETWORK, switched.connectionMode)
    }

    @Test fun unknownStoredModeFallsBackWithoutBreakingLegacySettings() {
        assertEquals(
            NiuConnectionMode.DASHBOARD_WIFI,
            niuConnectionMode("SOMETHING_NEW", NiuConnectionMode.DASHBOARD_WIFI),
        )
        val decoded = NiuSettingsCodec.decode(
            """{"v":2,"preset":"STANDARD","w":800,"h":480,"mode":"FUTURE","ip":"192.168.1.1"}""",
            NiuSettings.defaultFor(model),
            model,
        )
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P, decoded.connectionMode)
        assertEquals("192.168.1.1", decoded.ipOverride)
    }

    @Test fun nxExplicitDashboardModeSurvivesRoundTrip() {
        val settings = NiuSettings.defaultFor(model).copy(
            connectionMode = NiuConnectionMode.DASHBOARD_WIFI,
            checksum = false,
            strictNavigation = false,
            heartbeatEnabled = true,
        )
        val decoded = NiuSettingsCodec.decode(
            NiuSettingsCodec.encode(settings),
            NiuSettings.defaultFor(model),
            model,
        )
        assertEquals(settings, decoded)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, decoded.connectionMode)
        assertFalse(decoded.p2pTransmitActive)
        assertFalse(decoded.toStreamOptions().checksum())
        assertFalse(decoded.toStreamOptions().strictNavigation())
        assertFalse(decoded.toStreamOptions().heartbeatEnabled())
    }

    @Test fun invalidTargetsAreRejectedAndSanitizedPerMode() {
        val bad = NiuSettings.defaultFor(model).copy(
            ipOverride = "999.1.1.1",
            hotspotIpOverride = "bad",
            configuredIpOverride = "10.0.0.256",
        )
        assertTrue(bad.validationMessage(model)!!.contains("格式无效"))
        val safe = bad.sanitizedFor(model)
        assertEquals("", safe.ipOverride)
        assertEquals("", safe.hotspotIpOverride)
        assertEquals("", safe.configuredIpOverride)
    }

    @Test fun subnetSelectionNeverGuessesTheFirstLanPeer() {
        val target = requireNotNull(NiuIpv4.parse("192.168.43.2"))
        val unrelated = NiuSubnetInterface(
            "wlan0", requireNotNull(NiuIpv4.parse("192.168.1.10")), 24,
        )
        val hotspot = NiuSubnetInterface(
            "ap0", requireNotNull(NiuIpv4.parse("192.168.43.1")), 24,
        )
        val selected = niuChooseSubnetInterface(listOf(unrelated, hotspot), target)
        assertEquals(NiuSubnetChoice.Selected(hotspot), selected)
        assertEquals(NiuSubnetChoice.NoMatch, niuChooseSubnetInterface(listOf(unrelated), target))
        val ambiguous = niuChooseSubnetInterface(
            listOf(hotspot, hotspot.copy(name = "wlan1")),
            target,
        )
        assertEquals(NiuSubnetChoice.Ambiguous, ambiguous)
    }

    @Test fun addressValidationRejectsSelfLoopbackAndOtherSubnets() {
        val local = requireNotNull(NiuIpv4.parse("192.168.43.1"))
        assertNull(
            niuAddressProblem(local, requireNotNull(NiuIpv4.parse("192.168.43.2")), 24).toString(),
            niuAddressProblem(local, requireNotNull(NiuIpv4.parse("192.168.43.2")), 24),
        )
        assertTrue(
            niuAddressProblem(local, local, 24).toString(),
            niuAddressProblem(local, local, 24)?.contains("相同") == true,
        )
        assertTrue(
            niuAddressProblem(local, requireNotNull(NiuIpv4.parse("127.0.0.1")), 24).toString(),
            niuAddressProblem(local, requireNotNull(NiuIpv4.parse("127.0.0.1")), 24)?.contains("回环") == true,
        )
        assertTrue(
            niuAddressProblem(local, requireNotNull(NiuIpv4.parse("10.0.0.2")), 24).toString(),
            niuAddressProblem(local, requireNotNull(NiuIpv4.parse("10.0.0.2")), 24)?.contains("网段") == true,
        )
    }
}
