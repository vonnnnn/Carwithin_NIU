package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuSettingsTest {
    @Test fun explicitHotspotSourceWinsOverStaleCredentials() {
        assertEquals(NiuPhoneHotspotAutoSource.MANUAL, niuPhoneHotspotAutoSource(false, true, true, false))
        assertEquals(null, niuPhoneHotspotAutoSource(false, true, false, false))
        assertEquals(NiuPhoneHotspotAutoSource.NEED_TEMP, niuPhoneHotspotAutoSource(false, false, true, true))
        assertEquals(NiuPhoneHotspotAutoSource.ACTIVE_TEMP, niuPhoneHotspotAutoSource(false, true, true, true))
        assertEquals(null, niuPhoneHotspotAutoSource(true, true, true, true))
    }

    @Test fun initialWifiProfileIsOnlyForSizingUntilConfirmed() {
        val first = ProjectionState(model = InstrumentModel.NIU_NXT_HYPER, needsNiuWifiPreset = true)
        assertEquals(true, first.needsNiuModelSelection)
        assertEquals(false, first.copy(needsNiuWifiPreset = false).needsNiuModelSelection)
        assertEquals(false, first.copy(model = InstrumentModel.NIU_BLE).needsNiuModelSelection)
    }

    @Test fun phoneDiscoveryIsConfinedToThePrivateHotspot() {
        fun hosts(ip: String, prefix: Int) = NiuPhonePeers(
            NiuSubnetInterface("ap0", requireNotNull(NiuIpv4.parse(ip)), prefix), null,
        ).addresses().map { it.toString() }
        assertEquals((2..14).map { "172.20.10.$it" }, hosts("172.20.10.1", 28))
        assertEquals(253, hosts("192.168.43.1", 24).size)
        assertEquals(253, hosts("10.3.4.1", 16).size)
        assertTrue(hosts("192.168.1.1", 31).isEmpty())
        assertTrue(hosts("203.0.113.1", 24).isEmpty())
        val peers = NiuPhonePeers(NiuSubnetInterface("ap0", NiuIpv4.parse("192.168.43.1")!!, 24),
            NiuIpv4.parse("192.168.43.2"))
        assertNull(peers.next(null, Long.MAX_VALUE) { true })
        assertNull(peers.next(null, System.nanoTime() - 1) { false })
    }

    @Test fun hotspotStockDefaultsArePassiveAndKeepReplyLoggingOptIn() {
        for (model in niuNewSessionModels + setOf(InstrumentModel.NIU_NX_PRO_2025, InstrumentModel.NIU_FX_PRO_2025)) {
            val stock = NiuSettings.defaultFor(model)
            assertFalse(stock.effectiveHeartbeatEnabled)
            assertFalse(stock.effectiveReplyLogging)
            assertFalse(stock.toStreamOptions().replyLogging())
            val enabled = NiuSettingsCodec.encode(stock.copy(replyLogging = true))
            assertTrue(NiuSettingsCodec.decode(enabled, stock, model).toStreamOptions().replyLogging())
            val edited = stock.copy(heartbeatEnabled = true, replyLogging = model !in niuNewSessionModels)
            val saved = NiuSettingsCodec.encode(edited)
            val legacy = org.json.JSONObject(saved).apply { remove("phoneDefaultsV2") }.toString()
            val upgraded = NiuSettingsCodec.decode(legacy, stock, model)
            assertFalse(upgraded.effectiveHeartbeatEnabled)
            assertFalse(upgraded.effectiveReplyLogging)
            assertTrue(NiuSettingsCodec.decode(saved, stock, model).effectiveHeartbeatEnabled)
        }
    }

    @Test fun phonePollAllowsAnExtendedNwFieldButDoesNotFabricateReadiness() {
        val field = byteArrayOf(78, 87, 1, 1, 10, 0, 0, 2, 7, 1).copyOf(40)
        assertTrue(niuDecodeProjectionStatus(field) is NiuProjectionStatusDecode.Invalid)
        val result = niuDecodeProjectionStatus(field, allowMissingPhoneTcp = true) as NiuProjectionStatusDecode.Decoded
        assertEquals("10.0.0.2", result.snapshot.serverAddress.toString())
        assertNull(result.snapshot.tcpRawStatus)
    }
    @Test fun dashboardInteropRoundTripDoesNotChangePhoneOrP2p() {
        val model = InstrumentModel.NIU_FX_PRO_2025
        val phone = NiuSettings.defaultFor(model)
        val wifi = phone.copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI)
        assertFalse(wifi.effectiveChecksum)
        val options = NiuDashboardInterop(true, true, 5, 30, true, true, true)
        val edited = wifi.copy(dashboardInterop = options)
        val saved = NiuSettingsCodec.decode(NiuSettingsCodec.encode(edited), wifi, model)
        assertEquals(options, saved.dashboardInterop)
        val snapshot = NiuProfileSnapshotCodec.snapshot(saved)
        val json = NiuProfileSnapshotCodec.encodeWifi(snapshot, model, wifi.connectionMode)
        val decoded = NiuProfileSnapshotCodec.decodeWifi(json, model, wifi.connectionMode)!!
        assertEquals(options, NiuProfileSnapshotCodec.applyWifi(decoded, wifi)?.dashboardInterop)
        assertTrue(saved.toStreamOptions().checksum())
        assertTrue(saved.effectiveStrictNavigation && saved.effectiveHeartbeatEnabled)
        assertTrue(saved.effectiveReplyLogging && saved.effectiveIdleHeartbeatEnabled)
        assertEquals(5, saved.effectiveHeartbeatIntervalSeconds)
        assertEquals(30, saved.effectiveHeartbeatTimeoutSeconds)
        val compat = saved.copy(dashboardInterop = options.copy(compatibility = true))
        assertFalse(compat.effectiveStrictNavigation || compat.effectiveChecksum || compat.effectiveHeartbeatEnabled)
        assertEquals(0, compat.effectiveHeartbeatTimeoutSeconds)
        assertTrue(compat.effectiveReplyLogging)
        for (mode in listOf(NiuConnectionMode.PHONE_HOTSPOT, NiuConnectionMode.WIFI_DIRECT_P2P)) {
            assertEquals(phone.copy(connectionMode = mode).toStreamOptions(), saved.copy(connectionMode = mode).toStreamOptions())
        }
    }

    @Test fun dashboardReplyDoesNotImplyFirstFrameOrDisplay() {
        assertTrue(niuHomeLinkStatus(false, true).contains("等待首帧"))
        assertFalse(niuHomeLinkStatus(false, true).contains("首帧已发送"))
        assertTrue(niuHomeLinkStatus(true, true).contains("显示待确认"))
        assertFalse(niuHomeLinkStatus(true, false).contains("有回包"))
    }

    @Test fun fxDashboardUsesLegacyHandshakeEvenWithOldStrictSetting() {
        val fx = InstrumentModel.NIU_FX_PRO_2025
        val stock = NiuSettings.defaultFor(fx)
        val wifi = stock.copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI, dashboardApRequested = false)
        assertFalse(wifi.toStreamOptions().strictNavigation())
        assertTrue(stock.copy(strictNavigation = false).effectiveStrictNavigation)
        val saved = NiuSettingsCodec.encode(wifi.copy(fxDashboardStrict = true))
        assertFalse(NiuSettingsCodec.decode(saved, stock, fx).effectiveStrictNavigation)
        assertFalse(NiuSettings.defaultFor(InstrumentModel.NIU_NX_PRO_2025)
            .copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI, dashboardApRequested = false).effectiveStrictNavigation)
    }

    private val model = InstrumentModel.NIU_OS_FIVE
    private val models = listOf(
        InstrumentModel.NIU_NXT_HYPER,
        InstrumentModel.NIU_NX_HYPER,
        InstrumentModel.NIU_OS_FIVE,
        InstrumentModel.NIU_NXT_MASTER_2025,
        InstrumentModel.NIU_FXT_ULTRA_2025,
        InstrumentModel.NIU_U3_2026,
        InstrumentModel.NIU_480,
        InstrumentModel.NIU_1024,
    )
    private val legacyModels = listOf(
        InstrumentModel.NIU_480,
        InstrumentModel.NIU_1024,
    )
    private val u3ReferenceModels = listOf(
        InstrumentModel.NIU_NXT_MASTER_2025,
        InstrumentModel.NIU_FXT_ULTRA_2025,
        InstrumentModel.NIU_U3_2026,
    )

    @Test
    fun standardDefaultsAreSixMbpsSixtyFpsOneSecondCountdown() {
        val expected = mapOf(
            InstrumentModel.NIU_480 to (480 to 192),
            InstrumentModel.NIU_1024 to (1024 to 600),
        )
        for ((candidate, size) in expected) {
            val settings = NiuSettings.defaultFor(candidate)
            assertEquals(size.first, settings.width)
            assertEquals(size.second, settings.height)
            assertEquals(NiuPresetKind.STANDARD, settings.preset)
            assertEquals(60, settings.fps)
            assertFalse(settings.autoBitrate)
            assertEquals(6, settings.fixedMbps)
            assertEquals(6_000_000, settings.effectiveBitrate)
            assertEquals(1, settings.gopSeconds)
            assertTrue(settings.fragmentedWrite)
            assertEquals(1, settings.fragmentDelayMs)
            assertEquals(3000, settings.autoRefreshMs)
            assertFalse(settings.refreshAfterMotion)
            assertTrue(settings.checksum)
            assertEquals(0, settings.spsLevel)
            assertEquals(NiuPacketFormat.COUNTDOWN, settings.packetFormat)
            assertFalse(settings.strictNavigation)
            assertTrue(settings.heartbeatEnabled)
            assertEquals(2, settings.heartbeatIntervalSeconds)
            assertEquals(0, settings.heartbeatTimeoutSeconds)
            assertFalse(settings.replyLogging)
            assertNull(settings.validationMessage(candidate))
        }
    }

    @Test
    fun motionRefreshDefaultsOffAndExplicitOptInSurvivesReload() {
        for (vehicle in InstrumentModel.entries.filter { it.usesNiu }) {
            val defaults = NiuSettings.defaultFor(vehicle)
            assertFalse(defaults.refreshAfterMotion)
            assertFalse(defaults.toStreamOptions().refreshAfterMotion())
            val enabled = defaults.copy(refreshAfterMotion = true)
            val saved = NiuSettingsCodec.encode(enabled)
            val restored = NiuSettingsCodec.decode(saved, defaults, vehicle)
            assertTrue(restored.toStreamOptions().refreshAfterMotion())
            assertFalse(NiuSettings.standardFor(vehicle, restored).refreshAfterMotion)
            assertFalse(NiuSettingsCodec.decode("{}", defaults, vehicle).refreshAfterMotion)
        }
    }

    @Test
    fun nxAndFxOfficialSizesApplyStandardVideoAndKeepConnectionSettings() {
        for (vehicle in listOf(InstrumentModel.NIU_NX_PRO_2025, InstrumentModel.NIU_FX_PRO_2025)) {
            val defaults = NiuSettings.defaultFor(vehicle)
            for (rate in listOf(20, NIU_MAP_FPS, NIU_DYNAMIC_FPS)) {
                val current = defaults.copy(
                    fps = rate, autoBitrate = true, fixedMbps = 2, gopSeconds = 3,
                    spsLevel = 30, checksum = false, hotspotIpOverride = "172.20.10.4",
                    keyframeMergeEnabled = vehicle == InstrumentModel.NIU_FX_PRO_2025,
                )
                for ((width, height) in niuStandardSizes) {
                    val selected = NiuSettings.standardSizeFor(vehicle, width, height, current)
                    val sizeOnly = current.copy(width = width, height = height, preset = NiuPresetKind.CUSTOM)
                    assertEquals(sizeOnly, NiuSettings.customFor(vehicle, width, height, current))
                    assertEquals(sizeOnly.copy(
                        fps = if (rate == NIU_DYNAMIC_FPS) rate else 60,
                        autoBitrate = false, fixedMbps = 6, packetFormat = NiuPacketFormat.COUNTDOWN,
                    ), selected)
                    assertEquals(StreamProfile.Transport.NIU_TCP, selected.toStreamProfile(vehicle).transport())
                    assertEquals(6_000_000, selected.effectiveBitrate)
                    assertEquals(selected, NiuSettingsCodec.decode(NiuSettingsCodec.encode(selected), defaults, vehicle))
                }
            }
        }
    }

    @Test
    fun standardSizesKeepOtherModelsVideoSettings() {
        for (vehicle in models) {
            val current = NiuSettings.defaultFor(vehicle).copy(fps = 20, fixedMbps = 3)
            for ((width, height) in niuStandardSizes) {
                assertEquals(NiuSettings.customFor(vehicle, width, height, current),
                    NiuSettings.standardSizeFor(vehicle, width, height, current))
            }
        }
    }

    @Test
    fun nxPro2025SharesFxPro2025DefaultsAndMigratesOnlyUnmodifiedStock() {
        val fx = InstrumentModel.NIU_FX_PRO_2025
        val nx = InstrumentModel.NIU_NX_PRO_2025
        val settings = NiuSettings.defaultFor(nx)
        val fxDefaults = NiuSettings.defaultFor(fx)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, settings.connectionMode)
        assertEquals(800, settings.width)
        assertEquals(336, settings.height)
        assertEquals(60, settings.effectiveFps())
        assertEquals(6_000_000, settings.effectiveBitrate)
        assertEquals(1, settings.gopSeconds)
        assertEquals(0, settings.spsLevel)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, settings.effectivePacketFormat)
        assertTrue(settings.strictNavigation)
        assertFalse(settings.heartbeatEnabled)
        assertEquals(3, settings.heartbeatIntervalSeconds)
        assertEquals(15, settings.heartbeatTimeoutSeconds)
        assertFalse(settings.replyLogging)
        assertEquals(NiuSourceFrameRate.FPS60, settings.sourceFrameRate)
        assertEquals(60, settings.resolvedSourceFps())
        assertFalse(settings.keyframeMergeEnabled)
        assertFalse(settings.effectiveKeyframeMerge)
        assertTrue(settings.nxPro2025)
        assertFalse(settings.fxPro2025)
        assertNull(settings.validationMessage(nx))
        // Functional parity with FX, while keeping the separate identity flags/ids.
        assertEquals(fxDefaults.copy(nxPro2025 = true, fxPro2025 = false), settings)
        assertEquals(fxDefaults.toStreamProfile(fx).width(), settings.toStreamProfile(nx).width())
        assertEquals(fxDefaults.toStreamProfile(fx).height(), settings.toStreamProfile(nx).height())
        assertEquals(fxDefaults.toStreamProfile(fx).fps(), settings.toStreamProfile(nx).fps())
        assertEquals(fxDefaults.toStreamProfile(fx).bitrate(), settings.toStreamProfile(nx).bitrate())
        assertEquals(fxDefaults.toStreamProfile(fx).transport(), settings.toStreamProfile(nx).transport())
        val fxOptions = fxDefaults.toStreamOptions()
        val nxOptions = settings.toStreamOptions()
        assertTrue(nxOptions.strictNavigation() && nxOptions.separateParameterSets())
        assertTrue(nxOptions.sendParameterSetsOnChange())
        assertTrue(!nxOptions.heartbeatEnabled() && !nxOptions.replyLogging())
        assertTrue(fxOptions.keyframeMergeEnabled())
        assertEquals(fxDefaults.copy(fxPro2025 = false, nxPro2025 = true).toStreamOptions(), nxOptions)
        assertFalse(nxOptions.keyframeMergeEnabled())
        assertEquals(settings, NiuSettingsCodec.decode(NiuSettingsCodec.encode(settings), settings, nx))

        // Reset/default restores shared defaults while preserving manual network fields.
        val custom = NiuSettings.customFor(nx, 640, 384, settings.copy(
            connectionMode = NiuConnectionMode.CONFIGURED_NETWORK,
            configuredIpOverride = "10.0.0.5", fps = 30, fixedMbps = 4, spsLevel = 30,
        ))
        val reset = NiuSettings.standardFor(nx, custom)
        assertEquals(NiuPresetKind.STANDARD, reset.preset)
        assertEquals(800, reset.width)
        assertEquals(336, reset.height)
        assertEquals(60, reset.fps)
        assertEquals(6, reset.fixedMbps)
        assertEquals(0, reset.spsLevel)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, reset.packetFormat)
        assertEquals(NiuSourceFrameRate.FPS60, reset.sourceFrameRate)
        assertFalse(reset.heartbeatEnabled)
        assertEquals(15, reset.heartbeatTimeoutSeconds)
        assertFalse(reset.replyLogging)
        assertEquals(NiuConnectionMode.CONFIGURED_NETWORK, reset.connectionMode)
        assertEquals("10.0.0.5", reset.configuredIpOverride)
        // Explicit saved custom sizes stay custom and are never globally reset.
        val customRoundTrip = NiuSettingsCodec.decode(NiuSettingsCodec.encode(custom), settings, nx)
        assertEquals(NiuPresetKind.CUSTOM, customRoundTrip.preset)
        assertEquals(640, customRoundTrip.width)
        assertEquals(384, customRoundTrip.height)
        assertEquals(30, customRoundTrip.fps)
        assertEquals(4, customRoundTrip.fixedMbps)
        assertEquals(30, customRoundTrip.spsLevel)

        // Exact unmodified restored stock and original experimental stock migrate to shared defaults.
        val restoredStock = """
            {"v":2,"preset":"STANDARD","w":800,"h":480,"fps":20,"auto":false,"mbps":2,
             "quality":"EXTREME","gop":1,"frag":true,"delay":1,"refresh":3000,
             "motion":true,"checksum":true,"level":31,"format":"TIMESTAMP_COUNTDOWN","ip":"",
             "mode":"DASHBOARD_WIFI","hotspotIp":"","configuredIp":"","wheel":false,"wheelInvert":false,
             "strict":true,"beat":false,"beatInt":2,"beatTimeout":0,"idleBeat":false,
             "keyframeMerge":false,"replyLog":false,"source":"FPS30",
             "aspect":false,"aspectH":100,"aspectV":100}
        """.trimIndent()
        assertEquals(settings, NiuSettingsCodec.decode(restoredStock, settings, nx))
        val previousStock = """
            {"v":2,"preset":"STANDARD","w":800,"h":336,"fps":15,"auto":false,"mbps":1,
             "quality":"EXTREME","gop":1,"frag":true,"delay":1,"refresh":3000,
             "motion":true,"checksum":true,"level":31,"format":"TIMESTAMP_COUNTDOWN","ip":"",
             "mode":"PHONE_HOTSPOT","hotspotIp":"","configuredIp":"","wheel":false,"wheelInvert":false,
             "strict":true,"beat":false,"beatInt":2,"beatTimeout":0,"idleBeat":false,
             "keyframeMerge":false,"replyLog":false,"source":"FPS30",
             "aspect":false,"aspectH":100,"aspectV":100}
        """.trimIndent()
        assertEquals(settings, NiuSettingsCodec.decode(previousStock, settings, nx))
        // Any manual change or custom profile is preserved rather than migrated.
        val manualFps = restoredStock.replace("\"fps\":20", "\"fps\":30")
        val decodedManual = NiuSettingsCodec.decode(manualFps, settings, nx)
        assertEquals(30, decodedManual.fps)
        assertEquals(2, decodedManual.fixedMbps)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, decodedManual.connectionMode)
        assertEquals(800, decodedManual.width)
        assertEquals(480, decodedManual.height)
        val customDefaultShape = restoredStock.replace("\"preset\":\"STANDARD\"", "\"preset\":\"CUSTOM\"")
        val decodedCustomDefaultShape = NiuSettingsCodec.decode(customDefaultShape, settings, nx)
        assertEquals(NiuPresetKind.CUSTOM, decodedCustomDefaultShape.preset)
        assertEquals(800, decodedCustomDefaultShape.width)
        assertEquals(480, decodedCustomDefaultShape.height)
        assertEquals(20, decodedCustomDefaultShape.fps)
        assertEquals(2, decodedCustomDefaultShape.fixedMbps)
        // NX never enables or persists the FX-only experimental merge toggle.
        val nxMerge = settings.copy(keyframeMergeEnabled = true)
        assertFalse(nxMerge.effectiveKeyframeMerge)
        assertFalse(nxMerge.sanitizedFor(nx).keyframeMergeEnabled)
        assertFalse(nxMerge.toStreamOptions().keyframeMergeEnabled())
        assertTrue(nxMerge.toStreamOptions().separateParameterSets())
        assertTrue(nxMerge.toStreamOptions().sendParameterSetsOnChange())
    }

    @Test
    fun fxPro2025NewDefaultsUse800x33660Fps6MbpsAndPreserveOldOrCustomSettings() {
        val fx = InstrumentModel.NIU_FX_PRO_2025
        val defaults = NiuSettings.defaultFor(fx)
        assertEquals(800, defaults.width)
        assertEquals(336, defaults.height)
        assertEquals(60, defaults.fps)
        assertFalse(defaults.autoBitrate)
        assertEquals(6, defaults.fixedMbps)
        assertEquals(6_000_000, defaults.effectiveBitrate)
        assertEquals(1, defaults.gopSeconds)
        assertEquals(NiuPresetKind.STANDARD, defaults.preset)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, defaults.effectivePacketFormat)
        assertTrue(defaults.strictNavigation)
        assertEquals(NiuSourceFrameRate.FPS60, defaults.sourceFrameRate)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, defaults.connectionMode)
        assertNull(defaults.validationMessage(fx))
        // New standard round-trips without becoming a custom preset.
        val roundTrip = NiuSettingsCodec.decode(NiuSettingsCodec.encode(defaults), defaults, fx)
        assertEquals(NiuPresetKind.STANDARD, roundTrip.preset)
        assertEquals(800, roundTrip.width)
        assertEquals(336, roundTrip.height)
        assertEquals(60, roundTrip.fps)
        assertEquals(6, roundTrip.fixedMbps)

        // Reset/default restores 800×336 / 60 FPS / 6 Mbps while keeping manual network fields.
        val custom = NiuSettings.customFor(fx, 640, 384, defaults.copy(
            connectionMode = NiuConnectionMode.CONFIGURED_NETWORK,
            configuredIpOverride = "10.0.0.5", fps = 30, fixedMbps = 4,
        ))
        val reset = NiuSettings.standardFor(fx, custom)
        assertEquals(NiuPresetKind.STANDARD, reset.preset)
        assertEquals(800, reset.width)
        assertEquals(336, reset.height)
        assertEquals(60, reset.fps)
        assertEquals(6, reset.fixedMbps)
        assertNull(reset.validationMessage(fx))
        assertEquals(NiuConnectionMode.CONFIGURED_NETWORK, reset.connectionMode)
        assertEquals("10.0.0.5", reset.configuredIpOverride)

        // Previous saved old FX defaults (800×480) and saved custom sizes are never overwritten.
        for (version in listOf(1, 2)) {
            val legacy = """
                {"v":$version,"preset":"STANDARD","w":800,"h":480,"fps":20,"auto":false,"mbps":2,
                 "quality":"EXTREME","gop":1,"frag":true,"delay":1,"refresh":3000,
                 "motion":true,"checksum":true,"level":31,"format":"TIMESTAMP_COUNTDOWN","ip":""}
            """.trimIndent()
            val decoded = NiuSettingsCodec.decode(legacy, defaults, fx)
            assertEquals(NiuPresetKind.CUSTOM, decoded.preset)
            assertEquals(800, decoded.width)
            assertEquals(480, decoded.height)
            assertEquals(20, decoded.fps)
            assertEquals(2, decoded.fixedMbps)
        }
        val customJson = NiuSettingsCodec.encode(custom.copy(width = 480, height = 192))
        val decodedCustom = NiuSettingsCodec.decode(customJson, defaults, fx)
        assertEquals(NiuPresetKind.CUSTOM, decodedCustom.preset)
        assertEquals(480, decodedCustom.width)
        assertEquals(192, decodedCustom.height)

        // FX-specific strict/heartbeat/merge and other model defaults stay untouched.
        val fxDefaults = NiuSettings.defaultFor(fx)
        assertFalse(fxDefaults.heartbeatEnabled)
        assertEquals(3, fxDefaults.heartbeatIntervalSeconds)
        assertEquals(15, fxDefaults.heartbeatTimeoutSeconds)
        assertFalse(fxDefaults.replyLogging)
        assertTrue(fxDefaults.toStreamOptions().sendParameterSetsOnChange())
        // Physical profiles used by capability panels remain 800×480.
        assertEquals(800, fx.profile!!.width())
        assertEquals(480, fx.profile!!.height())
        // Other models keep their previous video defaults.
        assertEquals(480, NiuSettings.defaultFor(InstrumentModel.NIU_OS_FIVE).height)
        assertEquals(60, NiuSettings.defaultFor(InstrumentModel.NIU_OS_FIVE).fps)
        assertEquals(6, NiuSettings.defaultFor(InstrumentModel.NIU_OS_FIVE).fixedMbps)
        assertEquals(336, NiuSettings.defaultFor(InstrumentModel.NIU_NXT_HYPER).height)
        assertEquals(800, NiuSettings.defaultFor(InstrumentModel.NIU_NXT_MASTER_2025).width)
        assertEquals(336, NiuSettings.defaultFor(InstrumentModel.NIU_NXT_MASTER_2025).height)
        assertEquals(60, NiuSettings.defaultFor(InstrumentModel.NIU_NXT_MASTER_2025).fps)
        assertEquals(6, NiuSettings.defaultFor(InstrumentModel.NIU_NXT_MASTER_2025).fixedMbps)
        // Unmodified old FX 800×336 / 15 FPS / 1 Mbps saves are preserved until reset/reselect;
        // old 15 FPS is never blindly rewritten for edited or snapshot settings.
        val oldStock = """
            {"v":2,"preset":"STANDARD","w":800,"h":336,"fps":15,"auto":false,"mbps":1,
             "quality":"EXTREME","gop":1,"frag":true,"delay":1,"refresh":3000,
             "motion":true,"checksum":true,"level":0,"format":"TIMESTAMP_COUNTDOWN","ip":"",
             "mode":"PHONE_HOTSPOT","hotspotIp":"","configuredIp":"","wheel":false,"wheelInvert":false,
             "strict":true,"beat":true,"beatInt":3,"beatTimeout":15,"idleBeat":false,
             "keyframeMerge":false,"replyLog":true,"source":"FPS30",
             "aspect":false,"aspectH":100,"aspectV":100}
        """.trimIndent()
        val kept = NiuSettingsCodec.decode(oldStock, defaults, fx)
        assertEquals(15, kept.fps)
        assertEquals(1, kept.fixedMbps)
        assertEquals(1_000_000, kept.effectiveBitrate)
        assertEquals(NiuSourceFrameRate.FPS30, kept.sourceFrameRate)
        assertEquals(NiuPresetKind.STANDARD, kept.preset)
    }

    @Test
    fun nxProUsesP2pTimestampCountdownAndTwoSecondHeartbeat() {
        val settings = NiuSettings.defaultFor(InstrumentModel.NIU_OS_FIVE)
        assertTrue(settings.nxPro2026)
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P, settings.connectionMode)
        assertEquals(800, settings.width)
        assertEquals(480, settings.height)
        assertEquals(60, settings.fps)
        assertEquals(6_000_000, settings.effectiveBitrate)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, settings.packetFormat)
        assertTrue(settings.strictNavigation)
        assertFalse(settings.heartbeatEnabled)
        assertEquals(2, settings.heartbeatIntervalSeconds)
        assertEquals(0, settings.heartbeatTimeoutSeconds)
        assertEquals(NiuSourceFrameRate.FPS60, settings.sourceFrameRate)
        assertNull(settings.validationMessage(InstrumentModel.NIU_OS_FIVE))
        assertTrue(settings.p2pTransmitActive)
        assertEquals(NiuNxStartupStrategy.COMPATIBLE, settings.nxStartupStrategy)
        assertTrue(settings.nxCompatibleStartupActive)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, settings.effectivePacketFormat)
        assertTrue(settings.effectiveChecksum)
        assertFalse(settings.effectiveStrictNavigation)
        assertTrue(settings.effectiveHeartbeatEnabled)
        assertFalse(settings.effectiveIdleHeartbeatEnabled)
        assertEquals(2, settings.effectiveHeartbeatIntervalSeconds)
        assertEquals(30, settings.effectiveHeartbeatTimeoutSeconds)
        val profile = settings.toStreamProfile(InstrumentModel.NIU_OS_FIVE)
        assertEquals(StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP, profile.transport())
        val options = settings.toStreamOptions()
        assertTrue(options.checksum())
        assertFalse(options.strictNavigation())
        assertTrue(options.heartbeatEnabled())
        assertFalse(options.idleHeartbeatEnabled())
        assertEquals(2, options.heartbeatIntervalSeconds())
        assertEquals(30, options.heartbeatTimeoutSeconds())
        assertTrue(options.nxCompatibleStartup())
    }

    @Test
    fun nxStrictStrategyPreservesOldStrictPathAndRoundTripsWithoutTouchingNormalRoute() {
        val nx = InstrumentModel.NIU_OS_FIVE
        val defaults = NiuSettings.defaultFor(nx)
        val strict = defaults.copy(connectionMode = NiuConnectionMode.WIFI_DIRECT_P2P, nxStartupStrategy = NiuNxStartupStrategy.STRICT)
        assertTrue(strict.p2pTransmitActive)
        assertTrue(strict.effectiveStrictNavigation)
        assertTrue(strict.effectiveHeartbeatEnabled)
        assertFalse(strict.effectiveIdleHeartbeatEnabled)
        val options = strict.toStreamOptions()
        assertTrue(options.strictNavigation())
        assertTrue(options.heartbeatEnabled())
        assertFalse(options.idleHeartbeatEnabled())
        assertFalse(options.nxCompatibleStartup())
        val decoded = NiuSettingsCodec.decode(NiuSettingsCodec.encode(strict), defaults, nx)
        assertEquals(NiuNxStartupStrategy.STRICT, decoded.nxStartupStrategy)
        assertEquals(strict, decoded)
        // Legacy save without nxStartup defaults to compatible.
        val legacy = NiuSettingsCodec.decode(
            """{"v":2,"preset":"STANDARD","w":800,"h":480,"mode":"WIFI_DIRECT_P2P","beat":false,"strict":true}""",
            defaults, nx,
        )
        assertEquals(NiuNxStartupStrategy.COMPATIBLE, legacy.nxStartupStrategy)
        assertTrue(legacy.nxCompatibleStartupActive)
        // Normal NX route is not polluted by direct strategy or its forced policy.
        val normal = strict.copy(
            connectionMode = NiuConnectionMode.CONFIGURED_NETWORK,
            strictNavigation = false,
            heartbeatEnabled = true,
            heartbeatIntervalSeconds = 5,
            heartbeatTimeoutSeconds = 30,
            idleHeartbeatEnabled = false,
        )
        assertFalse(normal.p2pTransmitActive)
        assertFalse(normal.nxCompatibleStartupActive)
        assertFalse(normal.effectiveStrictNavigation)
        assertTrue(normal.effectiveHeartbeatEnabled)
        assertFalse(normal.effectiveIdleHeartbeatEnabled)
        assertEquals(5, normal.effectiveHeartbeatIntervalSeconds)
        assertEquals(30, normal.effectiveHeartbeatTimeoutSeconds)
        val normalOptions = normal.toStreamOptions()
        assertFalse(normalOptions.strictNavigation())
        assertTrue(normalOptions.heartbeatEnabled())
        assertFalse(normalOptions.idleHeartbeatEnabled())
        assertFalse(normalOptions.nxCompatibleStartup())
        // Other models keep defaults and never persist the NX strategy.
        val other = InstrumentModel.NIU_480
        val otherStrict = NiuSettings.defaultFor(other).copy(nxStartupStrategy = NiuNxStartupStrategy.STRICT)
        assertFalse(otherStrict.p2pTransmitActive)
        assertFalse(otherStrict.effectiveStrictNavigation)
        assertFalse(otherStrict.toStreamOptions().nxCompatibleStartup())
        val otherDecoded = NiuSettingsCodec.decode(NiuSettingsCodec.encode(otherStrict), NiuSettings.defaultFor(other), other)
        assertEquals(NiuNxStartupStrategy.COMPATIBLE, otherDecoded.nxStartupStrategy)
        assertFalse(otherDecoded.nxCompatibleStartupActive)
        // Standard/reset restores compatible strategy.
        assertEquals(NiuNxStartupStrategy.COMPATIBLE, NiuSettings.standardFor(nx, strict).nxStartupStrategy)
    }

    @Test
    fun nxtUltraUsesStrictStartPassiveMonitoringAndReplyLogging() {
        val candidate = InstrumentModel.NIU_NXT_MASTER_2025
        val settings = NiuSettings.defaultFor(candidate)
        assertEquals(800, settings.width)
        assertEquals(336, settings.height)
        assertEquals(60, settings.fps)
        assertEquals(6, settings.fixedMbps)
        assertEquals(6_000_000, settings.effectiveBitrate)
        assertEquals(1, settings.gopSeconds)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, settings.packetFormat)
        assertTrue(settings.strictNavigation)
        assertFalse(settings.heartbeatEnabled)
        assertEquals(3, settings.heartbeatIntervalSeconds)
        assertEquals(10, settings.heartbeatTimeoutSeconds)
        assertFalse(settings.replyLogging)
        assertEquals(NiuSourceFrameRate.FPS60, settings.sourceFrameRate)
        assertEquals(60, settings.resolvedSourceFps())
        assertEquals(60, settings.effectiveFps())
        assertNull(settings.validationMessage(candidate))
        val profile = settings.toStreamProfile(candidate)
        assertEquals(StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP, profile.transport())
        assertEquals(60, profile.fps())
        assertEquals(6_000_000, profile.bitrate())
        val options = settings.toStreamOptions()
        assertTrue(options.strictNavigation())
        assertFalse(options.heartbeatEnabled())
        assertEquals(3, options.heartbeatIntervalSeconds())
        assertEquals(10, options.heartbeatTimeoutSeconds())
        assertFalse(options.dynamicFps())
        assertEquals(60, options.sourceFps())
        // Saved old 15/1 settings stay until the user resets/reselects the standard preset.
        val oldSaved = NiuSettingsCodec.decode(
            """{"v":2,"preset":"STANDARD","w":800,"h":336,"fps":15,"mbps":1,"format":"TIMESTAMP_COUNTDOWN","source":"FPS30"}""",
            settings, candidate,
        )
        assertEquals(15, oldSaved.fps)
        assertEquals(1, oldSaved.fixedMbps)
        val reset = NiuSettings.standardFor(candidate, oldSaved)
        assertEquals(60, reset.fps)
        assertEquals(6, reset.fixedMbps)
    }

    @Test
    fun u3ProDefaultsKeep480x192WithCompatibilityDefaultsAndGenericCustomSize() {
        val candidate = InstrumentModel.NIU_U3_2026
        val settings = NiuSettings.defaultFor(candidate)
        assertEquals(480, settings.width)
        assertEquals(192, settings.height)
        assertEquals(NiuPresetKind.STANDARD, settings.preset)
        assertEquals(60, settings.fps)
        assertEquals(6, settings.fixedMbps)
        assertEquals(6_000_000, settings.effectiveBitrate)
        assertEquals(NiuQuality.EXTREME, settings.quality)
        assertEquals(2, settings.gopSeconds)
        assertEquals(1, settings.fragmentDelayMs)
        assertEquals(3000, settings.autoRefreshMs)
        assertFalse(settings.refreshAfterMotion)
        assertEquals(NiuSourceFrameRate.FPS60, settings.sourceFrameRate)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, settings.connectionMode)
        assertTrue(settings.u3Pro2026)
        assertTrue(settings.dashboardHotspotCompatEnabled)
        assertTrue(settings.dashboardHotspotCompatActive)
        assertEquals(NiuPacketFormat.COUNTDOWN, settings.effectivePacketFormat)
        assertFalse(settings.effectiveChecksum)
        assertFalse(settings.effectiveStrictNavigation)
        assertFalse(settings.effectiveHeartbeatEnabled)
        assertFalse(settings.effectiveIdleHeartbeatEnabled)
        assertEquals(0, settings.effectiveHeartbeatTimeoutSeconds)
        assertTrue(settings.effectiveAdaptiveFragmentPacing)
        assertTrue(settings.effectiveAutoReconnectOnStall)
        assertNull(settings.validationMessage(candidate))
        assertEquals(StreamProfile.Transport.NIU_TCP, settings.toStreamProfile(candidate).transport())
        assertEquals(480, settings.toStreamProfile(candidate).width())
        assertEquals(192, settings.toStreamProfile(candidate).height())
        val options = settings.toStreamOptions()
        assertFalse(options.checksum())
        assertEquals(1, options.fragmentDelayMs())
        assertEquals(2, options.keyframeSeconds())
        assertEquals(3000, options.autoRefreshMs())
        assertTrue(options.dashboardHotspotCompat())
        assertTrue(options.adaptiveFragmentPacing())
        assertTrue(options.autoReconnectOnStall())
        assertFalse(options.heartbeatEnabled())
        assertFalse(options.strictNavigation())
        assertEquals(60, options.sourceFps())
        // The generic custom editor still accepts normal valid even sizes without
        // changing U3 model identity or the compatibility chain.
        assertEquals(listOf(800 to 336, 800 to 480, 480 to 192, 1024 to 600), niuOfficialSizes)
        assertEquals(listOf(800 to 260) + niuOfficialSizes, niuStandardSizes)
        val custom = NiuSettings.customFor(candidate, 640, 384, settings)
        assertEquals(NiuPresetKind.CUSTOM, custom.preset)
        assertEquals(640, custom.width)
        assertEquals(384, custom.height)
        assertTrue(custom.u3Pro2026)
        assertTrue(custom.dashboardHotspotCompatActive)
        // Saved old U3 defaults/params are preserved rather than overwritten.
        val oldSaved = NiuSettingsCodec.decode(
            """{"v":2,"preset":"STANDARD","w":480,"h":192,"fps":15,"auto":false,"mbps":1,
               "quality":"EXTREME","gop":1,"frag":true,"delay":1,"refresh":3000,
               "motion":true,"checksum":true,"level":0,"format":"TIMESTAMP_COUNTDOWN","ip":"",
               "mode":"DASHBOARD_WIFI","strict":true,"beat":true,"beatInt":3,"beatTimeout":10,
               "replyLog":false,"source":"FPS30","aspect":false,"aspectH":100,"aspectV":100}""",
            settings, candidate,
        )
        assertEquals(480, oldSaved.width)
        assertEquals(192, oldSaved.height)
        assertEquals(15, oldSaved.fps)
        assertEquals(1, oldSaved.fixedMbps)
        assertEquals(NiuPacketFormat.COUNTDOWN, oldSaved.effectivePacketFormat)
        assertFalse(oldSaved.effectiveStrictNavigation)
        assertFalse(oldSaved.effectiveHeartbeatEnabled)
        assertTrue(oldSaved.dashboardHotspotCompatActive)
        // Reselect/reset restores the new 480×192 compatibility preset.
        val reset = NiuSettings.standardFor(candidate, oldSaved)
        assertEquals(NiuPresetKind.STANDARD, reset.preset)
        assertEquals(480, reset.width)
        assertEquals(192, reset.height)
        assertEquals(60, reset.fps)
        assertEquals(6, reset.fixedMbps)
        assertTrue(reset.dashboardHotspotCompatActive)
    }

    @Test
    fun legacyModelsKeepLenientTwoSecondHeartbeatDefaults() {
        for (candidate in legacyModels) {
            val settings = NiuSettings.defaultFor(candidate)
            assertFalse(settings.strictNavigation)
            assertTrue(settings.heartbeatEnabled)
            assertEquals(2, settings.heartbeatIntervalSeconds)
            assertEquals(0, settings.heartbeatTimeoutSeconds)
            assertFalse(settings.replyLogging)
            assertEquals(NiuSourceFrameRate.FPS60, settings.sourceFrameRate)
        }
    }

    @Test
    fun thirdFormatAlwaysMapsToTimestampCountdownTransport() {
        val settings = NiuSettings.defaultFor(model).copy(
            connectionMode = NiuConnectionMode.CONFIGURED_NETWORK,
            packetFormat = NiuPacketFormat.TIMESTAMP_COUNTDOWN,
            checksum = false,
        )
        assertEquals(StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP, settings.toStreamProfile(model).transport())
        assertFalse(settings.toStreamOptions().checksum())
        assertTrue(settings.toStreamProfile(model).label().contains("倒计数"))
    }

    @Test
    fun dynamicFrameRateNeverProducesZeroFpsOrBitrate() {
        val dynamic = NiuSettings.defaultFor(model).copy(
            fps = NIU_DYNAMIC_FPS,
            autoBitrate = true,
            sourceFrameRate = NiuSourceFrameRate.AUTO,
        )
        assertEquals(60, dynamic.resolvedSourceFps())
        assertEquals(60, dynamic.effectiveFps())
        assertTrue(dynamic.effectiveBitrate > 0)
        assertEquals(60, dynamic.toStreamProfile(model).fps())
        assertTrue(dynamic.toStreamOptions().dynamicFps())
        assertEquals(60, dynamic.toStreamOptions().sourceFps())
        val profile = dynamic.copy(fps = 15, sourceFrameRate = NiuSourceFrameRate.AUTO)
        assertEquals(30, profile.resolvedSourceFps())
        assertEquals(15, profile.toStreamProfile(model).fps())
        assertEquals(30, profile.toStreamOptions().sourceFps())
        assertEquals(1_000_000, profile.copy(autoBitrate = false, fixedMbps = 1).effectiveBitrate)
    }

    @Test
    fun sourceFrameRateAutoResolvesFromFixedOutputRate() {
        assertEquals(30, NiuSourceFrameRateResolver.resolve(NiuSourceFrameRate.AUTO, 15))
        assertEquals(30, NiuSourceFrameRateResolver.resolve(NiuSourceFrameRate.AUTO, 30))
        assertEquals(60, NiuSourceFrameRateResolver.resolve(NiuSourceFrameRate.AUTO, 40))
        assertEquals(60, NiuSourceFrameRateResolver.resolve(NiuSourceFrameRate.AUTO, 60))
        assertEquals(30, NiuSourceFrameRateResolver.resolve(NiuSourceFrameRate.FPS30, 60))
        assertEquals(60, NiuSourceFrameRateResolver.resolve(NiuSourceFrameRate.FPS60, 10))
    }

    @Test
    fun legacySavedSettingsWithoutSourceUseGlobalFallback() {
        val json = """
            {"preset":"STANDARD","w":800,"h":480,"fps":15,"auto":false,"mbps":1,
             "quality":"EXTREME","gop":1,"frag":true,"delay":1,"refresh":3000,
             "motion":true,"checksum":true,"level":0,"format":"TIMESTAMP","ip":""}
        """.trimIndent()
        val from30 = NiuSettingsCodec.decode(json, NiuSettings.defaultFor(model), model, legacySourceFps = 20)
        assertEquals(NiuSourceFrameRate.FPS30, from30.sourceFrameRate)
        assertEquals(30, from30.resolvedSourceFps())
        val from60 = NiuSettingsCodec.decode(json, NiuSettings.defaultFor(model), model, legacySourceFps = 60)
        assertEquals(NiuSourceFrameRate.FPS60, from60.sourceFrameRate)
        assertEquals(60, from60.resolvedSourceFps())
    }

    @Test
    fun fifteenFpsLabelMatchesSmallNiuApp() {
        assertEquals("15 FPS（小牛 APP 原版）", niuFrameRateLabel(15))
        assertEquals("30 FPS", niuFrameRateLabel(30))
        assertEquals("动态（10–60 FPS）", niuFrameRateLabel(NIU_DYNAMIC_FPS))
    }

    @Test
    fun newDefaultDelayIsOneButSavedZeroAndMigrationChoicesStay() {
        val base = NiuSettings.defaultFor(model)
        assertEquals(1, base.fragmentDelayMs)
        val savedZero = NiuSettingsCodec.decode(
            NiuSettingsCodec.encode(base.copy(fragmentDelayMs = 0)),
            base,
            model,
        )
        assertEquals(0, savedZero.fragmentDelayMs)
        assertEquals(1, niuMigrationSettings(model).fragmentDelayMs)
    }

    @Test
    fun freshCustomSizeKeepsIndependentDefaults() {
        val base = NiuSettings.defaultFor(model).copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI)
        val custom = NiuSettings.customFor(model, 720, 432, base)
        assertEquals(NiuPresetKind.CUSTOM, custom.preset)
        assertEquals(720, custom.width)
        assertEquals(432, custom.height)
        assertEquals(60, custom.fps)
        assertEquals(6_000_000, custom.effectiveBitrate)
        assertEquals(1, custom.gopSeconds)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, custom.packetFormat)
        assertTrue(custom.checksum)
    }

    @Test
    fun everySendingControlCanChangeWithoutTouchingTheOthers() {
        val base = NiuSettings.defaultFor(model).copy(connectionMode = NiuConnectionMode.CONFIGURED_NETWORK)
        val changed = base.copy(
            fps = 30,
            autoBitrate = true,
            quality = NiuQuality.SHARP,
            gopSeconds = 2,
            spsLevel = 31,
            packetFormat = NiuPacketFormat.TIMESTAMP,
            fragmentDelayMs = 12,
            autoRefreshMs = 10000,
            refreshAfterMotion = false,
            checksum = false,
            width = 720,
            height = 432,
            preset = NiuPresetKind.CUSTOM,
        )
        assertEquals(30, changed.fps)
        assertEquals(NiuQuality.SHARP, changed.quality)
        assertEquals(2, changed.gopSeconds)
        assertEquals(31, changed.spsLevel)
        assertEquals(NiuPacketFormat.TIMESTAMP, changed.packetFormat)
        assertEquals(12, changed.fragmentDelayMs)
        assertEquals(10000, changed.autoRefreshMs)
        assertFalse(changed.refreshAfterMotion)
        assertFalse(changed.checksum)
        assertEquals(720, changed.width)
        assertEquals(432, changed.height)
        assertNull(changed.validationMessage(model))
        assertEquals(StreamProfile.Transport.NIU_NX2025_TCP, changed.toStreamProfile(model).transport())
        val options = changed.toStreamOptions()
        assertFalse(options.checksum())
        assertEquals(12, options.fragmentDelayMs())
        assertEquals(10000, options.autoRefreshMs())
        assertFalse(options.refreshAfterMotion())
        assertEquals(2, options.keyframeSeconds())
        assertEquals(31, options.spsLevel())
    }

    @Test
    fun changingFormatPreservesChecksumAndMarginsAreNotPartOfSettings() {
        val base = NiuSettings.defaultFor(model).copy(
            connectionMode = NiuConnectionMode.CONFIGURED_NETWORK,
            checksum = false,
            fragmentDelayMs = 3,
        )
        val timestamp = base.copy(packetFormat = NiuPacketFormat.TIMESTAMP)
        assertEquals(NiuPacketFormat.TIMESTAMP, timestamp.packetFormat)
        assertFalse(timestamp.checksum)
        assertEquals(3, timestamp.fragmentDelayMs)
        assertEquals(StreamProfile.Transport.NIU_NX2025_TCP, timestamp.toStreamProfile(model).transport())
        val back = timestamp.copy(packetFormat = NiuPacketFormat.COUNTDOWN)
        assertFalse(back.checksum)
        assertEquals(3, back.fragmentDelayMs)
        assertEquals(StreamProfile.Transport.NIU_TCP, back.toStreamProfile(model).transport())
        assertFalse(back.toStreamOptions().checksum())
    }

    @Test
    fun presetSelectionIsUnambiguousAndOnlyStandardResetClearsFormat() {
        val custom = NiuSettings.customFor(model, 640, 384, NiuSettings.defaultFor(model).copy(
            connectionMode = NiuConnectionMode.DASHBOARD_WIFI,
            packetFormat = NiuPacketFormat.TIMESTAMP, checksum = false, spsLevel = 42,
        ))
        assertEquals(NiuPresetKind.CUSTOM, custom.preset)
        assertEquals(NiuPacketFormat.TIMESTAMP, custom.packetFormat)
        assertFalse(custom.checksum)
        assertEquals(42, custom.spsLevel)

        val reset = NiuSettings.standardFor(model, custom)
        assertEquals(NiuPresetKind.STANDARD, reset.preset)
        assertEquals(800, reset.width)
        assertEquals(480, reset.height)
        assertEquals(60, reset.fps)
        assertEquals(6_000_000, reset.effectiveBitrate)
        assertEquals(1, reset.gopSeconds)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, reset.packetFormat)
        assertTrue(reset.checksum)
        assertEquals(0, reset.spsLevel)
    }

    @Test
    fun sizeRulesAcceptOfficialAndCustomEvenSizes() {
        assertTrue(NiuResolutionRules.valid(240, 240))
        assertTrue(NiuResolutionRules.valid(480, 192))
        assertTrue(NiuResolutionRules.valid(800, 480))
        assertTrue(NiuResolutionRules.valid(1920, 1080))
        assertTrue(NiuResolutionRules.valid(240, 722))
        assertTrue(NiuResolutionRules.valid(722, 240))
        assertTrue(NiuResolutionRules.valid(1920, 240))
        assertTrue(NiuResolutionRules.valid(240, 1920))
        assertNotNull(NiuResolutionRules.validationMessage(239, 240))
        assertNotNull(NiuResolutionRules.validationMessage(800, 481))
        assertNotNull(NiuResolutionRules.validationMessage(1920, 1082))
        assertNotNull(NiuResolutionRules.validationMessage(240, 721))
        assertNotNull(NiuResolutionRules.validationMessage(0, 480))
    }

    @Test
    fun autoBitrateRoundsAndClamps() {
        assertEquals(921_600, NiuSettings(
            width = 800, height = 480, fps = 15, autoBitrate = true, quality = NiuQuality.STANDARD,
        ).effectiveBitrate)
        assertEquals(NIU_MIN_BITRATE, NiuSettings(
            width = 240, height = 240, fps = 10, autoBitrate = true, quality = NiuQuality.SAVER,
        ).effectiveBitrate)
        assertEquals(NIU_MAX_BITRATE, NiuSettings(
            width = 1920, height = 1080, fps = 60, autoBitrate = true, quality = NiuQuality.EXTREME,
        ).effectiveBitrate)
        assertEquals(4_423_680, NiuSettings(
            width = 1024, height = 600, fps = 30, autoBitrate = true, quality = NiuQuality.SHARP,
        ).effectiveBitrate)
    }

    @Test
    fun codecRoundTripKeepsAllIndependentValues() {
        val settings = NiuSettings.defaultFor(model).copy(
            width = 720,
            height = 432,
            preset = NiuPresetKind.CUSTOM,
            fps = 50,
            autoBitrate = true,
            quality = NiuQuality.ULTRA,
            gopSeconds = 2,
            spsLevel = 40,
            packetFormat = NiuPacketFormat.TIMESTAMP,
            fragmentedWrite = false,
            fragmentDelayMs = 25,
            autoRefreshMs = 15000,
            refreshAfterMotion = false,
            checksum = false,
            ipOverride = "192.168.1.23",
            connectionMode = NiuConnectionMode.DASHBOARD_WIFI,
            strictNavigation = true,
            heartbeatEnabled = false,
            heartbeatIntervalSeconds = 5,
            heartbeatTimeoutSeconds = 15,
            replyLogging = true,
            sourceFrameRate = NiuSourceFrameRate.FPS60,
        )
        val decoded = NiuSettingsCodec.decode(NiuSettingsCodec.encode(settings), NiuSettings.defaultFor(model), model)
        assertEquals(settings, decoded)
        assertTrue(decoded.nxPro2026)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, decoded.connectionMode)
    }

    @Test
    fun corruptStoredValuesFallBackSafely() {
        val json = """
            {"preset":"CUSTOM","w":721,"h":432,"fps":999,"auto":false,"mbps":9,
             "quality":"UNKNOWN","gop":4,"frag":false,"delay":999,"refresh":123,
             "motion":false,"checksum":false,"level":33,"format":"UNKNOWN","ip":"999.1.1.1",
             "mode":"DASHBOARD_WIFI"}
        """.trimIndent()
        val decoded = NiuSettingsCodec.decode(json, NiuSettings.defaultFor(model), model)
        assertEquals(NiuPresetKind.STANDARD, decoded.preset)
        assertEquals(800, decoded.width)
        assertEquals(480, decoded.height)
        assertEquals(60, decoded.fps)
        assertEquals(6, decoded.fixedMbps)
        assertEquals(NiuQuality.EXTREME, decoded.quality)
        assertEquals(1, decoded.gopSeconds)
        assertFalse(decoded.fragmentedWrite)
        assertEquals(1, decoded.fragmentDelayMs)
        assertEquals(3000, decoded.autoRefreshMs)
        assertFalse(decoded.refreshAfterMotion)
        assertFalse(decoded.checksum)
        assertEquals(0, decoded.spsLevel)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, decoded.packetFormat)
        assertEquals("", decoded.ipOverride)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, decoded.connectionMode)
        assertTrue(decoded.nxPro2026)
        assertTrue(decoded.strictNavigation)
        assertFalse(decoded.heartbeatEnabled)
        assertEquals(2, decoded.heartbeatIntervalSeconds)
        assertEquals(0, decoded.heartbeatTimeoutSeconds)
        assertFalse(decoded.replyLogging)
    }

    @Test
    fun nxtHyperAndNxHyperUseCapturedPhoneHotspotProfileAndLegacyStockMigrates() {
        for ((model, oldHeight) in listOf(
            InstrumentModel.NIU_NXT_HYPER to 260,
            InstrumentModel.NIU_NX_HYPER to 480,
        )) {
            val defaults = NiuSettings.defaultFor(model)
            assertEquals(800, defaults.width)
            assertEquals(336, defaults.height)
            assertEquals(NiuPresetKind.STANDARD, defaults.preset)
            assertEquals(NiuConnectionMode.PHONE_HOTSPOT, defaults.connectionMode)
            assertEquals(10, defaults.fps)
            assertEquals(1, defaults.fixedMbps)
            assertEquals(1_000_000, defaults.effectiveBitrate)
            assertEquals(3, defaults.gopSeconds)
            assertEquals(NiuSourceFrameRate.FPS30, defaults.sourceFrameRate)
            assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, defaults.packetFormat)
            assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, defaults.effectivePacketFormat)
            assertTrue(defaults.checksum)
            assertTrue(defaults.effectiveChecksum)
            assertTrue(defaults.phoneHotspotCapture)
            assertTrue(defaults.strictNavigation)
            assertTrue(defaults.effectiveStrictNavigation)
            assertFalse(defaults.heartbeatEnabled)
            assertFalse(defaults.effectiveHeartbeatEnabled)
            assertFalse(defaults.idleHeartbeatEnabled)
            assertFalse(defaults.dashboardHotspotCompatEnabled)
            assertFalse(defaults.dashboardHotspotCompatActive)
            assertEquals(StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP, defaults.toStreamProfile(model).transport())
            val options = defaults.toStreamOptions()
            assertTrue(options.phoneHotspot())
            assertTrue(options.phoneHotspotCaptureStartup())
            assertTrue(options.separateParameterSets())
            assertTrue(options.sendParameterSetsOnChange())
            assertFalse(options.heartbeatEnabled())
            assertFalse(options.idleHeartbeatEnabled())
            assertEquals(3, options.keyframeSeconds())
            assertEquals(0, options.heartbeatTimeoutSeconds())
            assertEquals(defaults, NiuSettingsCodec.decode(NiuSettingsCodec.encode(defaults), defaults, model))
            assertEquals(defaults, defaults.forBuiltinSelection(model))
            assertEquals(defaults, NiuProjectionRecommendation.settingsFor(model, defaults))
            // Old stock default saves (standard countdown, legacy dashboard Wi-Fi or old phone-hotspot) migrate.
            for (version in listOf(1, 2)) {
                val legacy = """
                    {"v":$version,"preset":"STANDARD","w":800,"h":$oldHeight,"fps":60,"auto":false,"mbps":6,
                     "quality":"EXTREME","gop":1,"frag":true,"delay":1,"refresh":3000,
                     "motion":true,"checksum":true,"level":0,"format":"COUNTDOWN","ip":"",
                     "mode":"DASHBOARD_WIFI"}
                """.trimIndent()
                val decoded = NiuSettingsCodec.decode(legacy, defaults, model)
                assertEquals(defaults, decoded)
            }
            // Legacy custom layout/format is still kept as a custom preset.
            val custom = NiuSettingsCodec.decode(
                """{"v":2,"preset":"CUSTOM","w":800,"h":260,"fps":15,"mbps":1,"format":"COUNTDOWN","mode":"DASHBOARD_WIFI"}""",
                defaults, model,
            )
            assertEquals(NiuPresetKind.CUSTOM, custom.preset)
            assertEquals(800, custom.width)
            assertEquals(260, custom.height)
            assertEquals(NiuPacketFormat.COUNTDOWN, custom.effectivePacketFormat)
        }
    }

    @Test
    fun oldSavedNx2025ModelMigratesToStandardFiveInchTimestamp() {
        assertEquals(InstrumentModel.NIU_OS_FIVE, niuMigratedModel("NIU_NX_2025"))
        assertNull(niuMigratedModel("NIU_OS_FIVE"))
        val migrated = niuMigrationSettings(InstrumentModel.NIU_OS_FIVE)
        assertEquals(NiuPresetKind.STANDARD, migrated.preset)
        assertEquals(800, migrated.width)
        assertEquals(480, migrated.height)
        assertEquals(15, migrated.fps)
        assertEquals(1_000_000, migrated.effectiveBitrate)
        assertEquals(1, migrated.gopSeconds)
        assertEquals(NiuPacketFormat.TIMESTAMP, migrated.packetFormat)
    }

    @Test
    fun oldExperimentalPresetNameMigratesToCustomSizeWithoutTouchingOtherValues() {
        val json = """
            {"preset":"NX2025","w":800,"h":480,"fps":15,"auto":false,"mbps":1,
             "quality":"SAVER","gop":2,"frag":true,"delay":4,"refresh":5000,
             "motion":true,"checksum":true,"level":30,"format":"COUNTDOWN","ip":""}
        """.trimIndent()
        val decoded = NiuSettingsCodec.decode(json, NiuSettings.defaultFor(model), model)
        assertEquals(NiuPresetKind.CUSTOM, decoded.preset)
        assertEquals(800, decoded.width)
        assertEquals(480, decoded.height)
        assertEquals(15, decoded.fps)
        assertEquals(1, decoded.fixedMbps)
        assertEquals(NiuQuality.SAVER, decoded.quality)
        assertEquals(2, decoded.gopSeconds)
        assertEquals(4, decoded.fragmentDelayMs)
        assertEquals(5000, decoded.autoRefreshMs)
        assertEquals(30, decoded.spsLevel)
        assertEquals(NiuPacketFormat.COUNTDOWN, decoded.packetFormat)
    }

    @Test
    fun checksumChoiceIsIndependentAndDefaultsToCrc16() {
        val base = NiuSettings.defaultFor(model).copy(
            connectionMode = NiuConnectionMode.CONFIGURED_NETWORK,
            packetFormat = NiuPacketFormat.COUNTDOWN,
        )
        assertTrue(base.checksum)
        assertTrue(base.toStreamOptions().checksum())
        val zero = base.copy(checksum = false)
        assertFalse(zero.checksum)
        assertFalse(zero.toStreamOptions().checksum())
        assertEquals(NiuPacketFormat.COUNTDOWN, zero.packetFormat)
        assertEquals(StreamProfile.Transport.NIU_TCP, zero.toStreamProfile(model).transport())
    }

    @Test
    fun p2pUsesSelectedStartupStrategyWithoutOverwritingSavedNormalChoicesAndRestoresThemOnLeave() {
        val stale = NiuSettings.defaultFor(model).copy(
            connectionMode = NiuConnectionMode.WIFI_DIRECT_P2P,
            packetFormat = NiuPacketFormat.COUNTDOWN,
            checksum = false,
            strictNavigation = false,
            heartbeatEnabled = true,
            heartbeatIntervalSeconds = 5,
            heartbeatTimeoutSeconds = 30,
            replyLogging = true,
            fragmentDelayMs = 12,
            spsLevel = 31,
        )
        assertTrue(stale.nxPro2026)
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P, stale.connectionMode)
        assertEquals(NiuPacketFormat.COUNTDOWN, stale.packetFormat)
        assertFalse(stale.checksum)
        assertFalse(stale.strictNavigation)
        assertTrue(stale.heartbeatEnabled)
        assertTrue(stale.p2pTransmitActive)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, stale.effectivePacketFormat)
        assertTrue(stale.effectiveChecksum)
        // Default compatible strategy: no forced strict wait; 2s periodic heartbeat and 30s reply timeout.
        assertFalse(stale.effectiveStrictNavigation)
        assertTrue(stale.effectiveHeartbeatEnabled)
        assertFalse(stale.effectiveIdleHeartbeatEnabled)
        assertEquals(2, stale.effectiveHeartbeatIntervalSeconds)
        assertEquals(30, stale.effectiveHeartbeatTimeoutSeconds)

        val profile = stale.toStreamProfile(model)
        assertEquals(StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP, profile.transport())
        val options = stale.toStreamOptions()
        assertTrue(options.checksum())
        assertFalse(options.strictNavigation())
        assertTrue(options.heartbeatEnabled())
        assertFalse(options.idleHeartbeatEnabled())
        assertTrue(options.nxCompatibleStartup())
        assertEquals(2, options.heartbeatIntervalSeconds())
        assertEquals(30, options.heartbeatTimeoutSeconds())
        assertTrue(options.replyLogging())
        assertEquals(12, options.fragmentDelayMs())
        assertEquals(31, options.spsLevel())
        assertEquals("时间戳＋倒计数", stale.packetFormatLabel)
        val summary = stale.detailSummary(model, stale.resolvedSourceFps())
        assertTrue(summary.contains("时间戳＋倒计数 TCP"))
        assertTrue(summary.contains("CRC16（固定）"))
        assertTrue(summary.contains("启动策略 兼容启动"))

        // Switching to strict strategy keeps strict ACK gate and starts periodic heartbeats only after video.
        val strict = stale.copy(nxStartupStrategy = NiuNxStartupStrategy.STRICT)
        assertTrue(strict.effectiveStrictNavigation)
        assertTrue(strict.effectiveHeartbeatEnabled)
        assertFalse(strict.effectiveIdleHeartbeatEnabled)
        val strictOptions = strict.toStreamOptions()
        assertTrue(strictOptions.strictNavigation())
        assertTrue(strictOptions.heartbeatEnabled())
        assertFalse(strictOptions.idleHeartbeatEnabled())
        assertFalse(strictOptions.nxCompatibleStartup())
        assertEquals(2, strictOptions.heartbeatIntervalSeconds())
        assertEquals(30, strictOptions.heartbeatTimeoutSeconds())
        assertTrue(strict.detailSummary(model, strict.resolvedSourceFps()).contains("启动策略 严格确认"))

        val decoded = NiuSettingsCodec.decode(
            NiuSettingsCodec.encode(stale),
            NiuSettings.defaultFor(model),
            model,
        )
        assertEquals(stale, decoded)
        assertTrue(decoded.nxPro2026)
        assertEquals(NiuPacketFormat.COUNTDOWN, decoded.packetFormat)
        assertFalse(decoded.checksum)
        assertFalse(decoded.strictNavigation)
        assertTrue(decoded.heartbeatEnabled)
        assertEquals(NiuNxStartupStrategy.COMPATIBLE, decoded.nxStartupStrategy)

        val back = decoded.copy(connectionMode = NiuConnectionMode.CONFIGURED_NETWORK)
        assertFalse(back.p2pTransmitActive)
        assertFalse(back.nxCompatibleStartupActive)
        assertEquals(NiuPacketFormat.COUNTDOWN, back.effectivePacketFormat)
        assertEquals(StreamProfile.Transport.NIU_TCP, back.toStreamProfile(model).transport())
        val backOptions = back.toStreamOptions()
        assertFalse(backOptions.checksum())
        assertFalse(backOptions.strictNavigation())
        assertTrue(backOptions.heartbeatEnabled())
        assertFalse(backOptions.idleHeartbeatEnabled())
        assertFalse(backOptions.nxCompatibleStartup())
        assertEquals(5, backOptions.heartbeatIntervalSeconds())
        assertEquals(30, backOptions.heartbeatTimeoutSeconds())
        assertTrue(backOptions.replyLogging())
        assertEquals("倒计数（标准）", back.packetFormatLabel)
    }

    @Test
    fun sanitizedForUsesModelIdentityNotDimensions() {
        val nx = NiuSettings.defaultFor(model).copy(nxPro2026 = false).sanitizedFor(model)
        assertTrue(nx.nxPro2026)
        val other = NiuSettings.defaultFor(InstrumentModel.NIU_NXT_HYPER).copy(
            nxPro2026 = true,
            preset = NiuPresetKind.CUSTOM,
            width = 800,
            height = 480,
        ).sanitizedFor(InstrumentModel.NIU_NXT_HYPER)
        assertFalse(other.nxPro2026)
        assertEquals(800, other.width)
        assertEquals(480, other.height)
    }

    @Test
    fun sameSizeNonNxP2pKeepsSavedManualPolicy() {
        val settings = NiuSettings.customFor(
            InstrumentModel.NIU_NXT_HYPER,
            800,
            480,
            NiuSettings.defaultFor(InstrumentModel.NIU_NXT_HYPER).copy(
                connectionMode = NiuConnectionMode.WIFI_DIRECT_P2P,
                packetFormat = NiuPacketFormat.COUNTDOWN,
                checksum = false,
                strictNavigation = false,
                heartbeatEnabled = true,
            ),
        )
        assertFalse(settings.nxPro2026)
        assertEquals(800, settings.width)
        assertEquals(480, settings.height)
        assertFalse(settings.p2pTransmitActive)
        assertEquals(NiuPacketFormat.COUNTDOWN, settings.effectivePacketFormat)
        assertFalse(settings.effectiveChecksum)
        assertFalse(settings.effectiveStrictNavigation)
        assertTrue(settings.effectiveHeartbeatEnabled)
        assertEquals(StreamProfile.Transport.NIU_TCP, settings.toStreamProfile(InstrumentModel.NIU_NXT_HYPER).transport())
        val options = settings.toStreamOptions()
        assertFalse(options.checksum())
        assertFalse(options.strictNavigation())
        assertTrue(options.heartbeatEnabled())
    }

    @Test
    fun u3P2pDisablesCompatAndKeepsExplicitSavedSessionControls() {
        // Default U3 outside dashboard Wi-Fi: compatibility chain is inactive and the saved
        // new defaults are used as-is (no forced old timestamp/heartbeat policy).
        val defaultP2p = NiuSettings.defaultFor(InstrumentModel.NIU_U3_2026)
            .copy(connectionMode = NiuConnectionMode.WIFI_DIRECT_P2P)
        assertFalse(defaultP2p.nxPro2026)
        assertFalse(defaultP2p.p2pTransmitActive)
        assertFalse(defaultP2p.dashboardHotspotCompatActive)
        assertTrue(defaultP2p.effectiveAdaptiveFragmentPacing)
        assertTrue(defaultP2p.effectiveAutoReconnectOnStall)
        assertEquals(NiuPacketFormat.COUNTDOWN, defaultP2p.effectivePacketFormat)
        assertFalse(defaultP2p.effectiveChecksum)
        assertFalse(defaultP2p.effectiveStrictNavigation)
        assertTrue(defaultP2p.effectiveHeartbeatEnabled)

        // Explicit saved controls survive when switching away from dashboard Wi-Fi.
        val saved = defaultP2p.copy(
            packetFormat = NiuPacketFormat.TIMESTAMP_COUNTDOWN,
            checksum = true,
            strictNavigation = true,
            heartbeatEnabled = true,
            heartbeatIntervalSeconds = 3,
            heartbeatTimeoutSeconds = 10,
        )
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, saved.effectivePacketFormat)
        assertTrue(saved.effectiveChecksum)
        assertTrue(saved.effectiveStrictNavigation)
        assertTrue(saved.effectiveHeartbeatEnabled)
        val options = saved.toStreamOptions()
        assertTrue(options.checksum())
        assertTrue(options.strictNavigation())
        assertTrue(options.heartbeatEnabled())
        assertEquals(2, options.heartbeatIntervalSeconds())
        assertEquals(30, options.heartbeatTimeoutSeconds())
        assertEquals(StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP,
            saved.toStreamProfile(InstrumentModel.NIU_U3_2026).transport())
    }

    @Test
    fun h264AvcLevelForNiuTracksEightHundredByFourEightyFrameRate() {
        assertEquals(30, StreamProfile.avcLevelForNiu(800, 480, 27))
        assertEquals(31, StreamProfile.avcLevelForNiu(800, 480, 30))
        assertEquals(31, StreamProfile.avcLevelForNiu(800, 480, 60))
    }

    @Test
    fun ipv4ValidationRejectsInvalidSelfMulticastBroadcastAndOtherSubnets() {
        val local = requireNotNull(NiuIpv4.parse("192.168.1.10"))
        assertNull(niuAddressProblem(local, requireNotNull(NiuIpv4.parse("192.168.1.1")), 24))
        assertNull(niuAddressProblem(local, requireNotNull(NiuIpv4.parse("192.168.1.254")), 24))
        assertNotNull(NiuIpv4.parse("255.255.255.255"))
        assertNull(NiuIpv4.parse("192.168.1"))
        assertNull(NiuIpv4.parse("192.168.1.256"))
        assertNull(NiuIpv4.parse("192.168.1.1.1"))
        assertNotNull(niuAddressProblem(local, requireNotNull(NiuIpv4.parse("0.0.0.0")), 24))
        assertNotNull(niuAddressProblem(local, requireNotNull(NiuIpv4.parse("127.0.0.1")), 24))
        assertNotNull(niuAddressProblem(local, requireNotNull(NiuIpv4.parse("169.254.1.2")), 24))
        assertNotNull(niuAddressProblem(local, requireNotNull(NiuIpv4.parse("224.0.0.1")), 24))
        assertNotNull(niuAddressProblem(local, requireNotNull(NiuIpv4.parse("255.255.255.255")), 24))
        assertNotNull(niuAddressProblem(local, local, 24))
        assertNotNull(niuAddressProblem(local, requireNotNull(NiuIpv4.parse("192.168.1.255")), 24))
        assertNotNull(niuAddressProblem(local, requireNotNull(NiuIpv4.parse("10.0.0.1")), 24))
        assertNull(niuAddressProblem(local, requireNotNull(NiuIpv4.parse("192.168.2.1")), 16))
    }

    @Test
    fun customLevelAndGopAreValidatedIndependently() {
        val base = NiuSettings.defaultFor(model)
        assertEquals(0, base.spsLevel)
        for (level in niuSpsLevels) {
            assertNull(base.copy(spsLevel = level).validationMessage(model))
        }
        assertNotNull(base.copy(spsLevel = 33).validationMessage(model))
        // Keyframe intervals now include 1/2/3/5 seconds; other values remain invalid.
        for (seconds in listOf(1, 2, 3, 5)) {
            assertNull(base.copy(gopSeconds = seconds).validationMessage(model))
            assertEquals(seconds, base.copy(gopSeconds = seconds).sanitizedFor(model).gopSeconds)
        }
        assertNotNull(base.copy(gopSeconds = 4).validationMessage(model))
        assertNotNull(base.copy(gopSeconds = 6).validationMessage(model))
        assertEquals(0, base.copy(spsLevel = 33).sanitizedFor(model).spsLevel)
        assertEquals(1, base.copy(gopSeconds = 4).sanitizedFor(model).gopSeconds)
        assertEquals(1, base.copy(gopSeconds = 6).sanitizedFor(model).gopSeconds)
    }

    @Test
    fun fxProKeyframeMergeIsOptInPersistentResetOffAndNeverTouchesOtherModelsOrCodecDefaults() {
        val fx = InstrumentModel.NIU_FX_PRO_2025
        val other = InstrumentModel.NIU_NXT_HYPER
        for (candidate in InstrumentModel.entries.filter { it.usesNiu }) {
            val defaults = NiuSettings.defaultFor(candidate)
            assertFalse("$candidate merge must default off", defaults.keyframeMergeEnabled)
            assertEquals(candidate == fx, defaults.effectiveKeyframeMerge)
            assertEquals(candidate == fx, defaults.toStreamOptions().keyframeMergeEnabled())
            assertFalse(defaults.copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI).effectiveKeyframeMerge)
        }
        val base = NiuSettings.defaultFor(fx)
        val before = base.toStreamOptions()
        val enabled = base.copy(keyframeMergeEnabled = true)
        assertTrue(enabled.effectiveKeyframeMerge)
        val options = enabled.toStreamOptions()
        assertTrue(options.keyframeMergeEnabled())
        // Existing protocol/codec defaults and parameter-set fields stay exactly unchanged.
        assertTrue(options.strictNavigation())
        assertTrue(options.separateParameterSets())
        assertTrue(options.sendParameterSetsOnChange())
        assertEquals(before.spsLevel(), options.spsLevel())
        assertEquals(before.keyframeSeconds(), options.keyframeSeconds())
        assertEquals(before.heartbeatEnabled(), options.heartbeatEnabled())
        assertEquals(before.heartbeatIntervalSeconds(), options.heartbeatIntervalSeconds())
        assertEquals(before.heartbeatTimeoutSeconds(), options.heartbeatTimeoutSeconds())
        assertEquals(before.fragmentDelayMs(), options.fragmentDelayMs())
        assertEquals(before.replyLogging(), options.replyLogging())

        // Persisted for FX Pro 2025 only; legacy JSON defaults off.
        val decoded = NiuSettingsCodec.decode(NiuSettingsCodec.encode(enabled), base, fx)
        assertTrue(decoded.keyframeMergeEnabled)
        assertTrue(decoded.toStreamOptions().keyframeMergeEnabled())
        val legacy = NiuSettingsCodec.decode(
            """{"v":2,"preset":"STANDARD","w":800,"h":480,"mode":"PHONE_HOTSPOT"}""",
            base, fx,
        )
        assertFalse(legacy.keyframeMergeEnabled)
        // Standard/reset defaults turn it off.
        assertFalse(NiuSettings.standardFor(fx, enabled).keyframeMergeEnabled)
        assertTrue(NiuSettings.standardFor(fx, enabled).toStreamOptions().keyframeMergeEnabled())

        // Other models never gain the switch, even from persisted or copied settings.
        val otherEnabled = NiuSettings.defaultFor(other).copy(keyframeMergeEnabled = true)
        assertFalse(otherEnabled.effectiveKeyframeMerge)
        assertFalse(otherEnabled.sanitizedFor(other).keyframeMergeEnabled)
        assertFalse(otherEnabled.toStreamOptions().keyframeMergeEnabled())
        val otherDecoded = NiuSettingsCodec.decode(
            NiuSettingsCodec.encode(otherEnabled), NiuSettings.defaultFor(other), other,
        )
        assertFalse(otherDecoded.keyframeMergeEnabled)
        assertFalse(otherDecoded.toStreamOptions().keyframeMergeEnabled())
        val injected = NiuSettingsCodec.decode(
            NiuSettingsCodec.encode(enabled), NiuSettings.defaultFor(other), other,
        )
        assertFalse(injected.keyframeMergeEnabled)
        assertFalse(injected.toStreamOptions().keyframeMergeEnabled())
        // NX shares split+dedupe but never enables or persists the FX-only merge toggle.
        val nx = InstrumentModel.NIU_NX_PRO_2025
        val nxBase = NiuSettings.defaultFor(nx)
        val nxMerge = nxBase.copy(keyframeMergeEnabled = true)
        assertFalse(nxMerge.effectiveKeyframeMerge)
        assertFalse(nxMerge.sanitizedFor(nx).keyframeMergeEnabled)
        val nxOptions = nxMerge.toStreamOptions()
        assertFalse(nxOptions.keyframeMergeEnabled())
        assertTrue(nxOptions.separateParameterSets())
        assertTrue(nxOptions.sendParameterSetsOnChange())
        val nxDecoded = NiuSettingsCodec.decode(NiuSettingsCodec.encode(nxMerge), nxBase, nx)
        assertFalse(nxDecoded.keyframeMergeEnabled)
        assertFalse(nxDecoded.toStreamOptions().keyframeMergeEnabled())
        // Sanitizing FX settings for another model keeps its switch off.
        assertFalse(enabled.sanitizedFor(other).keyframeMergeEnabled)
    }

    @Test
    fun fxPhoneHotspotAndNxDefaultsKeepManualChoicesAcrossReloadAndLeaveOthersUnchanged() {
        val fx = InstrumentModel.NIU_FX_PRO_2025
        val nx = InstrumentModel.NIU_NX_PRO_2025
        val fxDefaults = NiuSettings.defaultFor(fx)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, fxDefaults.connectionMode)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, NiuSettings.defaultFor(nx).connectionMode)
        for (candidate in listOf(nx, fx)) {
            val defaults = NiuSettings.defaultFor(candidate)
            for (mode in listOf(
                NiuConnectionMode.DASHBOARD_WIFI,
                NiuConnectionMode.CONFIGURED_NETWORK,
                NiuConnectionMode.PHONE_HOTSPOT,
                NiuConnectionMode.WIFI_DIRECT_P2P,
            )) {
                val saved = defaults.copy(connectionMode = mode)
                assertEquals(mode, NiuSettingsCodec.decode(NiuSettingsCodec.encode(saved), defaults, candidate).connectionMode)
                // Standard/default reset preserves the user's manual network mode.
                assertEquals(mode, NiuSettings.standardFor(candidate, saved).connectionMode)
            }
        }
        val fxLegacy = NiuSettingsCodec.decode(
            """{"v":2,"preset":"STANDARD","w":800,"h":480}""", fxDefaults, fx,
        )
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, fxLegacy.connectionMode)
        val nxLegacy = NiuSettingsCodec.decode(
            """{"v":2,"preset":"STANDARD","w":800,"h":480}""", NiuSettings.defaultFor(nx), nx,
        )
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, nxLegacy.connectionMode)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT,
            NiuSettings.defaultFor(InstrumentModel.NIU_NXT_HYPER).connectionMode)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT,
            NiuSettings.defaultFor(InstrumentModel.NIU_NX_HYPER).connectionMode)
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P,
            NiuSettings.defaultFor(InstrumentModel.NIU_OS_FIVE).connectionMode)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT,
            NiuSettings.defaultFor(InstrumentModel.NIU_NXT_MASTER_2025).connectionMode)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI,
            NiuSettings.defaultFor(InstrumentModel.NIU_U3_2026).connectionMode)
    }

    @Test
    fun modelsWithTimestampFormatStillResolveTheSameDimensions() {
        for (candidate in models) {
            val settings = NiuSettings.defaultFor(candidate)
            val timestamp = settings.copy(
                connectionMode = NiuConnectionMode.CONFIGURED_NETWORK,
                packetFormat = NiuPacketFormat.TIMESTAMP,
                dashboardHotspotCompatEnabled = false,
            )
            assertEquals(settings.width, timestamp.toStreamProfile(candidate).width())
            assertEquals(settings.height, timestamp.toStreamProfile(candidate).height())
            assertEquals(StreamProfile.Transport.NIU_NX2025_TCP, timestamp.toStreamProfile(candidate).transport())
            if (candidate == InstrumentModel.NIU_U3_2026) {
                // The compat chain overrides saved timestamp/CRC choices while active.
                val forced = settings.copy(
                    connectionMode = NiuConnectionMode.DASHBOARD_WIFI,
                    packetFormat = NiuPacketFormat.TIMESTAMP,
                    checksum = true,
                )
                assertTrue(forced.dashboardHotspotCompatActive)
                assertEquals(NiuPacketFormat.COUNTDOWN, forced.effectivePacketFormat)
                assertFalse(forced.effectiveChecksum)
                assertEquals(StreamProfile.Transport.NIU_TCP, forced.toStreamProfile(candidate).transport())
            }
        }
    }

    @Test
    fun wifiPresetShortcutShowsActualNiuModeAndNeverCarplayLabel() {
        assertEquals("NIU Link+ 123456",
            niuWifiPresetSelectionLabel(NiuConnectionMode.DASHBOARD_WIFI, "NIU Link+ 123456"))
        assertEquals("仪表 Wi-Fi · 仅使用当前网络",
            niuWifiPresetSelectionLabel(NiuConnectionMode.DASHBOARD_WIFI, null))
        assertEquals("仪表 Wi-Fi · 仅使用当前网络",
            niuWifiPresetSelectionLabel(NiuConnectionMode.DASHBOARD_WIFI, "  "))
        assertEquals("MyPhone", niuWifiPresetSelectionLabel(NiuConnectionMode.PHONE_HOTSPOT, "MyPhone"))
        assertEquals("手机 Wi-Fi · 未设置", niuWifiPresetSelectionLabel(NiuConnectionMode.PHONE_HOTSPOT, null))
        assertEquals("HomeAP", niuWifiPresetSelectionLabel(NiuConnectionMode.CONFIGURED_NETWORK, "HomeAP"))
        assertEquals("已配置网络", niuWifiPresetSelectionLabel(NiuConnectionMode.CONFIGURED_NETWORK, null))
        assertEquals("Wi-Fi 直连（P2P）", niuWifiPresetSelectionLabel(NiuConnectionMode.WIFI_DIRECT_P2P, null))
        assertEquals("Wi-Fi 预设：MyPhone  ›",
            niuWifiPresetShortcutText(NiuConnectionMode.PHONE_HOTSPOT, "MyPhone"))
        assertEquals("Wi-Fi 预设：手机 Wi-Fi · 未设置  ›",
            niuWifiPresetShortcutText(NiuConnectionMode.PHONE_HOTSPOT, null))
        assertEquals("Wi-Fi 预设：NIU Link+ 123456  ›",
            niuWifiPresetShortcutText(NiuConnectionMode.DASHBOARD_WIFI, "NIU Link+ 123456"))
        assertFalse(niuWifiPresetShortcutText(NiuConnectionMode.PHONE_HOTSPOT, "MyPhone").contains("CarPlay"))
        assertEquals("MyPhone", niuPhoneHotspotProfile(" MyPhone ", "12345678")?.name)
        assertEquals(null, niuPhoneHotspotProfile("MyPhone", ""))
        assertEquals(null, niuPhoneHotspotProfile("MyPhone", "short"))
        assertEquals(null, niuPhoneHotspotProfile("NIU Link+ XXXXXX", "12345678"))
        assertEquals(null, niuPhoneHotspotProfile("", "12345678"))
        assertEquals("niu.phonehotspot." + InstrumentModel.NIU_NXT_HYPER.name,
            niuPhoneHotspotKey(InstrumentModel.NIU_NXT_HYPER))
        assertTrue(niuPhoneHotspotKey(InstrumentModel.NIU_NXT_HYPER) !=
            niuJoinKey(InstrumentModel.NIU_NXT_HYPER, NiuConnectionMode.DASHBOARD_WIFI))
        assertEquals(null, niuPhoneHotspotAutoSource(
            hasWorkingRoute = true, tempHotspotReady = false, manualProfileValid = false))
        assertEquals(NiuPhoneHotspotAutoSource.ACTIVE_TEMP, niuPhoneHotspotAutoSource(
            hasWorkingRoute = false, tempHotspotReady = true, manualProfileValid = true))
        assertEquals(NiuPhoneHotspotAutoSource.MANUAL, niuPhoneHotspotAutoSource(
            hasWorkingRoute = false, tempHotspotReady = false, manualProfileValid = true))
        assertEquals(NiuPhoneHotspotAutoSource.NEED_TEMP, niuPhoneHotspotAutoSource(
            hasWorkingRoute = false, tempHotspotReady = false, manualProfileValid = false))
    }
}
