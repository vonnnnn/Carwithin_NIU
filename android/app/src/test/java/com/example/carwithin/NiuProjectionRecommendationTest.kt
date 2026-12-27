package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test

class NiuProjectionRecommendationTest {
    private val wifi = mapOf("wifi_navigation" to true, "p2p_navigation" to false)
    private val direct = wifi + ("p2p_navigation" to true)

    private fun suggest(sku: String, size: String?, flags: Map<String, Boolean> = wifi) =
        NiuProjectionRecommendation.suggest("测试车 · $sku · SN …TEST", size, flags)

    @Test fun u3PrefersInstrumentHotspotEvenWhenCloudListsOtherModes() {
        for (flags in listOf(wifi, direct, wifi + ("sup_conf_network" to true))) {
            val advice = suggest("U3 Pro 2026", "480×192", flags)
            assertEquals("仪表 Wi-Fi", advice.title)
            assertEquals(InstrumentModel.NIU_U3_2026, advice.model)
            assertEquals(NiuConnectionMode.DASHBOARD_WIFI, advice.preferredMode)
        }
        assertNull(suggest("U3 Pro 2026", "800×480", direct).model)
    }

    @Test fun fxtUltraKeepsItsIdentityWithNxtUltraSettings() {
        val fxt = InstrumentModel.NIU_FXT_ULTRA_2025
        val nxt = InstrumentModel.NIU_NXT_MASTER_2025
        assertEquals(nxt.ordinal + 1, fxt.ordinal)
        assertEquals(NiuSettings.defaultFor(nxt), NiuSettings.defaultFor(fxt))
        assertEquals("fxtUltra", niuShareModelKey(fxt))
        assertEquals(fxt, niuShareModelFor("fxtUltra"))
        assertNotEquals(niuPhoneHotspotKey(nxt), niuPhoneHotspotKey(fxt))
        for (label in listOf("FXT Ultra 2025", "小牛 FXT 2025款 Ultra", "FXT-Ultra")) {
            val result = suggest(label, "800×336")
            assertEquals(fxt, result.model)
            assertEquals(NiuConnectionMode.PHONE_HOTSPOT, result.preferredMode)
        }
        assertNull(suggest("FXT Ultra 2025", "800×480").model)
        assertNull(suggest("FXT Ultra 2026", "800×336").model)
    }

    @Test fun configuredNetworkRequiresMatchingProfileAndExplicitCapability() {
        val shared = wifi + ("sup_conf_network" to true)
        // FX Pro 2025 prefers the phone-hotspot compatibility flow over configured network.
        val fxAdvice = suggest("FX Pro 2025", "800×480", shared)
        val fxModel = requireNotNull(fxAdvice.model)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, fxAdvice.preferredMode)
        val fxSettings = NiuProjectionRecommendation.settingsFor(
            fxModel, NiuSettings.defaultFor(fxModel), fxAdvice.preferredMode,
        )
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, fxSettings.connectionMode)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, suggest("FX Pro 2025", "800×480", wifi).preferredMode)
        // NX Pro 2025 shares the phone-hotspot compatibility preference and defaults with FX.
        val nxAdvice = suggest("NX Pro 2025", "800×480", shared)
        assertEquals(InstrumentModel.NIU_NX_PRO_2025, nxAdvice.model)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, nxAdvice.preferredMode)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, suggest("NX Pro 2025", "800×480", wifi).preferredMode)
        // NXT Ultra now starts on the phone hotspot as well.
        val other = suggest("NXT Ultra", "800×336", shared)
        assertEquals(InstrumentModel.NIU_NXT_MASTER_2025, other.model)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, other.preferredMode)
        val settings = NiuProjectionRecommendation.settingsFor(
            requireNotNull(other.model), NiuSettings.defaultFor(requireNotNull(other.model)), other.preferredMode,
        )
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, settings.connectionMode)
        assertNull(suggest("NX Pro 2025", "800×260", shared).preferredMode)
        assertNull(suggest("NX 2026 风速Pro", "800×480", shared + direct).preferredMode)
    }

    @Test fun fxTopUsesHotspotWithoutDirectOrBluetooth() {
        val advice = suggest("FX 顶配版 活力橙", "800×480")
        assertEquals(InstrumentModel.NIU_FX_PRO_2025, advice.model)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, advice.preferredMode)
        assertEquals(advice, suggest("小牛 FX Pro 2025", "800×480"))
        val settings = NiuSettings.defaultFor(requireNotNull(advice.model))
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, settings.connectionMode)
        assertTrue(!settings.heartbeatEnabled)
        assertEquals(3, settings.heartbeatIntervalSeconds)
        assertEquals(15, settings.heartbeatTimeoutSeconds)
        assertEquals(60, settings.fps)
        assertEquals(6, settings.fixedMbps)
        assertEquals(800, settings.width)
        assertEquals(336, settings.height)
        val options = settings.toStreamOptions()
        assertTrue(options.strictNavigation() && options.separateParameterSets() && options.sendParameterSetsOnChange())
        assertFalse(options.replyLogging())
        val nxDefaults = NiuSettings.defaultFor(InstrumentModel.NIU_NX_PRO_2025)
        assertTrue(nxDefaults.toStreamOptions().sendParameterSetsOnChange())
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, suggest("NX Pro 2025", "800×480").preferredMode)
        assertNull(suggest("FX Pro 2026", "800×480").model)
        // Physical 800×480 and new 800×336 capability panels both resolve to this exact model.
        assertEquals(InstrumentModel.NIU_FX_PRO_2025, suggest("FX 顶配版", "800×336").model)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, suggest("FX 顶配版", "800×336").preferredMode)
        assertNull(suggest("FX 顶配版", "800×480", direct).model)
        assertNull(suggest("FX 顶配版", "800×260").model)
    }

    @Test fun fxAcceptsBothCompatibilityPanelSizesAndNxSharesSharedDefaults() {
        val fx = InstrumentModel.NIU_FX_PRO_2025
        for (panel in listOf("800×480", "800×336")) {
            val advice = suggest("FX Pro 2025", panel, wifi)
            assertEquals(fx, advice.model)
            assertEquals(NiuConnectionMode.PHONE_HOTSPOT, advice.preferredMode)
            assertTrue(advice.preview!!.contains("800×336 · 60 FPS · 6 Mbps"))
            val current = NiuSettings.defaultFor(fx).copy(
                width = 640, height = 384, preset = NiuPresetKind.CUSTOM,
                ipOverride = "192.168.1.9", fps = 30,
            )
            val applied = NiuProjectionRecommendation.settingsFor(fx, current, advice.preferredMode)
            assertEquals(800, applied.width)
            assertEquals(336, applied.height)
            assertEquals(60, applied.fps)
            assertEquals(6, applied.fixedMbps)
            assertEquals(6_000_000, applied.effectiveBitrate)
            assertEquals(NiuSourceFrameRate.FPS60, applied.sourceFrameRate)
            assertTrue(applied.strictNavigation)
            assertEquals(NiuConnectionMode.PHONE_HOTSPOT, applied.connectionMode)
            assertEquals(current.ipOverride, applied.ipOverride)
            assertEquals(NiuPresetKind.STANDARD, applied.preset)
        }
        assertNull(suggest("FX Pro 2025", "800×260", wifi).model)
        assertNull(suggest("FX Pro 2025", "1024×600", wifi).model)

        // NX Pro 2025 shares 800×336 / 60 FPS / 6 Mbps phone-hotspot compatibility defaults.
        val nx = InstrumentModel.NIU_NX_PRO_2025
        for (panel in listOf("800×480", "800×336")) {
            val nxAdvice = suggest("NX Pro 2025", panel, wifi)
            assertEquals(nx, nxAdvice.model)
            assertEquals(NiuConnectionMode.PHONE_HOTSPOT, nxAdvice.preferredMode)
            assertTrue(nxAdvice.preview!!.contains("800×336 · 60 FPS · 6 Mbps"))
        }
        assertNull(suggest("NX Pro 2025", "800×260", wifi).model)
        assertNull(suggest("NX Pro 2025", "1024×600", wifi).model)
        val nxCurrent = NiuSettings.defaultFor(nx).copy(
            width = 640, height = 384, preset = NiuPresetKind.CUSTOM,
            ipOverride = "192.168.1.9", fps = 30,
        )
        val nxApplied = NiuProjectionRecommendation.settingsFor(nx, nxCurrent)
        assertEquals(800, nxApplied.width)
        assertEquals(336, nxApplied.height)
        assertEquals(60, nxApplied.fps)
        assertEquals(6, nxApplied.fixedMbps)
        assertEquals(6_000_000, nxApplied.effectiveBitrate)
        assertEquals(0, nxApplied.spsLevel)
        assertEquals(NiuSourceFrameRate.FPS60, nxApplied.sourceFrameRate)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, nxApplied.connectionMode)
        assertEquals(nxCurrent.ipOverride, nxApplied.ipOverride)
        assertEquals(NiuPresetKind.STANDARD, nxApplied.preset)
        assertEquals(
            NiuSettings.defaultFor(nx).copy(ipOverride = nxCurrent.ipOverride,
                nxPro2025 = true, fxPro2025 = false),
            nxApplied,
        )
        // Generic 800×336 does not steal NXT Ultra identity, and NXT Ultra keeps its own panel check.
        assertEquals(InstrumentModel.NIU_NXT_MASTER_2025, suggest("NXT Ultra", "800×336", wifi).model)
        assertNull(suggest("NXT Ultra", "800×480", wifi).model)
        assertNull(suggest("NX 2026 风速Pro", "800×336", wifi + ("p2p_navigation" to true)).model)
    }

    @Test fun windProUsesDirectWithoutGeneralNavigationFlag() {
        val advice = suggest("NX 2026 风速Pro 冰川白", "800×480", direct)
        assertEquals(InstrumentModel.NIU_OS_FIVE, advice.model)
        assertEquals("Wi-Fi 直连（P2P）", advice.title)
        assertTrue(advice.preview!!.contains("800×480 · 60 FPS · 6 Mbps"))
        assertEquals(advice, suggest("NX 风速 Pro 2026", "800×480", direct))
    }

    @Test fun modifiedVehicleAndUnrecognizedModelsKeepManualPreset() {
        val advice = suggest("U MAX 动力版", null, wifi + ("bluetooth_navigation" to true))
        assertEquals("仪表 Wi-Fi", advice.title)
        assertNull(advice.model)
        assertNull(NiuProjectionRecommendation.suggest("NX Pro 2025 · U MAX · SN …TEST", "800×480", wifi).model)
        assertNull(NiuProjectionRecommendation.suggest("NX 2026 风速Pro · SN …TEST", "800×480", direct).model)
        assertNull(suggest("NX 2026 风速", "800×480", direct).model)
        assertNull(suggest("NX Pro", "800×480").model)
        assertNull(suggest("NXT Hyper 2027", "800×260").model)
    }

    @Test fun explicitPresetsUseExistingDefaults() {
        val old = suggest("NX Pro 2025", "800×480")
        assertEquals(InstrumentModel.NIU_NX_PRO_2025, old.model)
        assertTrue(old.preview!!.contains("800×336 · 60 FPS · 6 Mbps"))
        assertEquals(InstrumentModel.NIU_NXT_HYPER, suggest("NXT Hyper", null).model)
        assertEquals(InstrumentModel.NIU_NXT_MASTER_2025, suggest("NXT 2025 大师版", "800×336").model)
        val ultra = suggest("NXT Ultra", "800×336")
        assertEquals(InstrumentModel.NIU_NXT_MASTER_2025, ultra.model)
        assertTrue(ultra.preview!!.contains("800×336 · 60 FPS · 6 Mbps"))
        val u3 = suggest("U3 Pro 2026", "480×192")
        assertEquals(InstrumentModel.NIU_U3_2026, u3.model)
        assertTrue(u3.preview!!.contains("480×192 · 60 FPS · 6 Mbps"))
    }

    @Test fun nxHyperMatchesItsOwnNamesAndNeverNxtHyperOrNxPro2025() {
        val wifi = mapOf("wifi_navigation" to true, "p2p_navigation" to false)
        for (sku in listOf("NX Hyper", "NX 赛道版", "NX Hyper 5 寸", "小牛 NX Hyper 2024 5 寸", "小牛 NX 赛道版")) {
            val advice = suggest(sku, "800×480", wifi)
            assertEquals(sku, InstrumentModel.NIU_NX_HYPER, advice.model)
            assertEquals("手机 Wi-Fi", advice.title)
            assertEquals(NiuConnectionMode.PHONE_HOTSPOT, advice.preferredMode)
            assertNull(suggest(sku, "800×480", wifi + ("p2p_navigation" to true)).preferredMode)
            assertTrue(advice.preview!!.contains("800×336 · 10 FPS · 1 Mbps"))
        }
        assertEquals(InstrumentModel.NIU_NX_PRO_2025, suggest("NX Pro 2025", "800×480", wifi).model)
        assertNull(suggest("NX Hyper 2027", "800×480", wifi + ("p2p_navigation" to true)).model)
        val nxt = suggest("NXT Hyper", "800×260", wifi)
        assertEquals(InstrumentModel.NIU_NXT_HYPER, nxt.model)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, nxt.preferredMode)
        assertEquals("手机 Wi-Fi", nxt.title)
        assertTrue(nxt.preview!!.contains("800×336 · 10 FPS · 1 Mbps"))
        val hyper = NiuSettings.defaultFor(InstrumentModel.NIU_NX_HYPER)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, hyper.connectionMode)
        assertEquals(800, hyper.width)
        assertEquals(336, hyper.height)
        assertEquals(10, hyper.fps)
        assertEquals(1, hyper.fixedMbps)
        assertEquals(NiuSourceFrameRate.FPS30, hyper.sourceFrameRate)
        assertEquals(3, hyper.gopSeconds)
        assertTrue(hyper.phoneHotspotCapture)
        assertFalse(hyper.dashboardHotspotCompatActive)
        val options = hyper.toStreamOptions()
        assertTrue(options.phoneHotspotCaptureStartup())
        assertTrue(options.sendParameterSetsOnChange())
        assertEquals(StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP, hyper.toStreamProfile(InstrumentModel.NIU_NX_HYPER).transport())
        // Default/reselect of U3 keeps 480×192 identity and compatibility defaults.
        val applied = NiuProjectionRecommendation.settingsFor(
            InstrumentModel.NIU_U3_2026,
            NiuSettings.defaultFor(InstrumentModel.NIU_U3_2026).copy(
                width = 640, height = 384, preset = NiuPresetKind.CUSTOM,
                ipOverride = "192.168.1.9", fps = 30, fixedMbps = 3,
            ),
        )
        assertEquals(NiuPresetKind.STANDARD, applied.preset)
        assertEquals(480, applied.width)
        assertEquals(192, applied.height)
        assertEquals(60, applied.fps)
        assertEquals(6, applied.fixedMbps)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, applied.connectionMode)
        assertEquals("192.168.1.9", applied.ipOverride)
        assertTrue(applied.dashboardHotspotCompatActive)
        assertTrue(applied.u3Pro2026)
    }

    @Test fun applyRestoresModelRouteButPreservesSavedAddressesAndControls() {
        val model = InstrumentModel.NIU_OS_FIVE
        val current = NiuSettings.defaultFor(model).copy(
            connectionMode = NiuConnectionMode.PHONE_HOTSPOT, hotspotIpOverride = "192.168.50.2",
            configuredIpOverride = "192.168.60.2", ipOverride = "192.168.1.2",
            wheelZoomEnabled = true, fps = NIU_DYNAMIC_FPS, fixedMbps = 3,
        )
        val next = NiuProjectionRecommendation.settingsFor(model, current)
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P, next.connectionMode)
        assertEquals(current.ipOverride, next.ipOverride)
        assertEquals(current.hotspotIpOverride, next.hotspotIpOverride)
        assertEquals(current.configuredIpOverride, next.configuredIpOverride)
        assertTrue(next.wheelZoomEnabled && next.dynamicFps)
        assertEquals(6, next.fixedMbps)
        val nx = NiuProjectionRecommendation.settingsFor(InstrumentModel.NIU_NX_PRO_2025, current)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, nx.connectionMode)
        assertEquals(60, nx.fps)
        assertEquals(800, nx.width)
        assertEquals(336, nx.height)
        assertEquals(6, nx.fixedMbps)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, NiuSettings.defaultFor(InstrumentModel.NIU_FX_PRO_2025).connectionMode)
    }

    @Test fun conflictingOrMissingCapabilitiesCannotChangeSettings() {
        assertNull(suggest("NX 2026 风速Pro", "800×480").model)
        assertNull(suggest("NX 2026 风速Pro", "800×336", direct).model)
        assertNull(suggest("NX 2026 风速Pro", null, direct + ("wifi_navigation" to false)).model)
        assertNull(suggest("NX Pro 2025", "800×480", direct).model)
        assertNull(suggest("NX Pro 2025", null, emptyMap()).model)
        assertNull(suggest("NX 2026 风速Pro", null, mapOf("p2p_navigation" to true)).model)
    }

    @Test fun windWithoutProRecommendsBluetoothPicturesAndNoWifiPreset() {
        val flags = mapOf("wifi_navigation" to false, "p2p_navigation" to false,
            "bluetooth_pic_navigation" to true, "bluetooth_navigation" to true, "sup_conf_network" to false)
        val wind = suggest("NX 风速 幻影紫", "480×272", flags)
        assertEquals("蓝牙图片投屏", wind.title)
        assertNull(wind.model)
        assertNull(wind.preview)
    }

    @Test fun bluetoothHintsAndProvisioningAloneDoNotImplyImageSupport() {
        val hints = mapOf("bluetooth_navigation" to true, "cast_navigation" to true, "sup_conf_network" to true)
        assertEquals("手动选择", suggest("U MAX", null, hints).title)
        val picture = hints + ("bluetooth_pic_navigation" to true)
        val advice = suggest("U MAX", null, picture)
        assertEquals("蓝牙图片投屏", advice.title)
        assertNull(advice.model)
        assertEquals("仪表 Wi-Fi", suggest("U MAX", null, picture + wifi).title)
    }

    @Test fun soleBluetoothNavigationHintReturnsUnsupportedWithoutApplyTarget() {
        val only = mapOf("bluetooth_navigation" to true)
        for (flags in listOf(
            only,
            only + ("can_bus" to true),
            only + mapOf(
                "cast_navigation" to false,
                "wifi_navigation" to false,
                "bluetooth_pic_navigation" to false,
                "p2p_navigation" to false,
                "sup_conf_network" to false,
                "dashboard_ble" to false,
            ),
        )) {
            val advice = suggest("U MAX", null, flags)
            assertEquals("不支持", advice.title)
            assertEquals("当前车辆仅支持蓝牙导航提示，不支持画面投屏。", advice.guidance)
            assertNull(advice.model)
            assertNull(advice.preferredMode)
            assertNull(advice.preview)
        }
        // Missing, false or hidden flags never count as a visible supported row.
        for (flags in listOf(
            emptyMap(),
            mapOf("can_bus" to true),
            mapOf("bluetooth_navigation" to false),
            mapOf("bluetooth_navigation" to false, "wifi_navigation" to false),
        )) {
            val advice = suggest("U MAX", null, flags)
            assertNotEquals("不支持", advice.title)
            assertEquals("手动选择", advice.title)
        }
        // Any other visible row explicitly supported keeps the existing recommendation logic.
        for (other in listOf(
            "cast_navigation",
            "wifi_navigation",
            "bluetooth_pic_navigation",
            "p2p_navigation",
            "sup_conf_network",
            "dashboard_ble",
        )) {
            val advice = suggest("U MAX", null, only + (other to true))
            assertNotEquals("不支持", advice.title)
            assertFalse(advice.guidance.contains("仅支持蓝牙导航提示"))
        }
    }

    @Test fun simultaneousWifiAndBluetoothHintKeepsWifiAndModelPreferences() {
        val both = mapOf("wifi_navigation" to true, "bluetooth_navigation" to true)
        val umax = suggest("U MAX", null, both)
        assertEquals("仪表 Wi-Fi", umax.title)
        assertNull(umax.model)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, suggest("NX Pro 2025", "800×480", both).preferredMode)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, suggest("FX Pro 2025", "800×480", both).preferredMode)
        assertEquals("Wi-Fi 直连（P2P）",
            suggest("NX 2026 风速Pro", "800×480", both + ("p2p_navigation" to true)).title)
        // A visible supported row plus unsupported-only bluetooth hint is not the sole-hint case.
        assertEquals(InstrumentModel.NIU_FX_PRO_2025, suggest("FX Pro 2025", "800×336", both).model)
    }
}
