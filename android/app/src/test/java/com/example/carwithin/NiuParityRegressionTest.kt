package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuParityRegressionTest {
    @Test fun niuColdStartRestoresTheSelectedSourceOnceForEachTransport() {
        for (model in listOf(InstrumentModel.NIU_BLE, InstrumentModel.NIU_NX_PRO_2025, InstrumentModel.NIU_NXT_MASTER_2025)) {
            for (mode in NiuWifiSourceMode.entries) {
                val launch = NiuColdStart()
                // Restoring SCREEN selects the source only. Capture still needs a fresh user grant.
                assertEquals(mode, launch.consume(true, model, mode, true))
                assertNull(launch.consume(true, model, NiuWifiSourceMode.CARLIFE, true))
            }
        }
    }

    @Test fun niuColdStartNeverReplaysOnResumeOrAfterFailedChecks() {
        val model = InstrumentModel.NIU_NX_PRO_2025
        val source = NiuWifiSourceMode.CARLIFE
        val cancelled = NiuColdStart().apply { cancel() }
        assertNull(cancelled.consume(true, model, source, true))
        fun skipped(enabled: Boolean = true, vehicle: InstrumentModel = model, ready: Boolean = true) {
            val launch = NiuColdStart()
            assertNull(launch.consume(enabled, vehicle, source, ready))
            assertNull(launch.consume(true, model, source, true))
        }
        skipped(enabled = false)
        skipped(vehicle = InstrumentModel.TAILING)
        skipped(ready = false)
    }

    private val nxHyper = InstrumentModel.NIU_NX_HYPER
    private val u3 = InstrumentModel.NIU_U3_2026

    @Test fun keyframeOneTwoThreeFiveFlowThroughSettingsStorageSnapshotAndOptions() {
        assertEquals(listOf(1, 2, 3, 5), niuGopSeconds)
        // Capture NXT/NX Hyper defaults use the official GOP ~30 frames; other model families stay unchanged.
        assertEquals(3, NiuSettings.defaultFor(nxHyper).gopSeconds)
        assertEquals(3, NiuSettings.defaultFor(InstrumentModel.NIU_NXT_HYPER).gopSeconds)
        assertEquals(2, NiuSettings.defaultFor(u3).gopSeconds)
        assertEquals(1, NiuSettings.defaultFor(InstrumentModel.NIU_OS_FIVE).gopSeconds)
        assertEquals(1, NiuSettings.defaultFor(InstrumentModel.NIU_NX_PRO_2025).gopSeconds)
        assertEquals(1, NiuSettings.defaultFor(InstrumentModel.NIU_FX_PRO_2025).gopSeconds)

        for (model in listOf(nxHyper, u3, InstrumentModel.NIU_OS_FIVE)) {
            for (seconds in listOf(1, 2, 3, 5)) {
                val base = NiuSettings.defaultFor(model)
                val settings = base.copy(gopSeconds = seconds)
                assertNull(settings.validationMessage(model))
                assertEquals(seconds, settings.sanitizedFor(model).gopSeconds)

                val encoded = NiuSettingsCodec.encode(settings)
                val decoded = NiuSettingsCodec.decode(encoded, base, model)
                assertEquals(seconds, decoded.gopSeconds)

                val snapshot = NiuProfileSnapshotCodec.snapshot(settings)
                val raw = NiuProfileSnapshotCodec.encodeWifi(snapshot, model, NiuConnectionMode.DASHBOARD_WIFI)
                assertNotNull(raw)
                val decodedSnapshot = NiuProfileSnapshotCodec.decodeWifi(
                    raw, model, NiuConnectionMode.DASHBOARD_WIFI,
                )
                assertNotNull(decodedSnapshot)
                assertEquals(seconds, decodedSnapshot!!.gopSeconds)
                val restored = NiuProfileSnapshotCodec.applyWifi(decodedSnapshot, base)
                assertNotNull(restored)
                assertEquals(seconds, restored!!.gopSeconds)
                assertNull(restored.validationMessage(model))

                val options = settings.toStreamOptions()
                assertEquals(seconds, options.keyframeSeconds())
                assertEquals(seconds * 1000L, options.keyframeMillis())
                assertEquals(seconds * 1000L, options.keepAliveMillis())
            }
        }
        // Invalid values remain rejected and storage falls back safely to 1 s.
        val invalid = NiuSettings.defaultFor(nxHyper).copy(gopSeconds = 4)
        assertNotNull(invalid.validationMessage(nxHyper))
        assertEquals(1, invalid.sanitizedFor(nxHyper).gopSeconds)
    }

    @Test fun u3ProKeepsDefaultAndRestoresPreviouslySavedCustomSize() {
        val defaults = NiuSettings.defaultFor(u3)
        assertEquals(480, defaults.width)
        assertEquals(192, defaults.height)
        assertEquals(NiuPresetKind.STANDARD, defaults.preset)
        assertTrue(defaults.u3Pro2026)
        assertTrue(defaults.dashboardHotspotCompatActive)
        assertEquals(2, defaults.gopSeconds)
        assertEquals(60, defaults.fps)
        assertEquals(6_000_000, defaults.effectiveBitrate)

        assertTrue(NiuResolutionRules.valid(568, 320))
        assertTrue(NiuResolutionRules.valid(480, 192))
        assertNull(NiuResolutionRules.validationMessage(568, 320))

        val chosen = NiuSettings.customFor(u3, 568, 320, defaults)
        assertEquals(568, chosen.width)
        assertEquals(320, chosen.height)
        assertEquals(NiuPresetKind.CUSTOM, chosen.preset)
        assertTrue(chosen.u3Pro2026)
        assertTrue(chosen.dashboardHotspotCompatActive)
        assertNull(chosen.validationMessage(u3))

        val decoded = NiuSettingsCodec.decode(NiuSettingsCodec.encode(chosen), defaults, u3)
        assertEquals(568, decoded.width)
        assertEquals(320, decoded.height)
        assertEquals(NiuPresetKind.CUSTOM, decoded.preset)
        assertTrue(decoded.u3Pro2026)
        assertTrue(decoded.dashboardHotspotCompatActive)

        val snapshot = NiuProfileSnapshotCodec.snapshot(chosen)
        val raw = NiuProfileSnapshotCodec.encodeWifi(snapshot, u3, NiuConnectionMode.DASHBOARD_WIFI)
        assertNotNull(raw)
        val decodedSnapshot = NiuProfileSnapshotCodec.decodeWifi(
            raw, u3, NiuConnectionMode.DASHBOARD_WIFI,
        )
        assertNotNull(decodedSnapshot)
        val restored = NiuProfileSnapshotCodec.applyWifi(decodedSnapshot!!, defaults)
        assertNotNull(restored)
        assertEquals(568, restored!!.width)
        assertEquals(320, restored.height)
        assertEquals(NiuPresetKind.CUSTOM, restored.preset)
        assertTrue(restored.u3Pro2026)
        assertTrue(restored.dashboardHotspotCompatActive)

        // 480x192 and manual custom sizes remain available; standard reset restores the default.
        assertTrue(NiuResolutionRules.valid(480, 192))
        val manual = NiuSettings.customFor(u3, 640, 384, defaults)
        assertEquals(640, manual.width)
        assertEquals(384, manual.height)
        assertTrue(manual.u3Pro2026)
        val reset = NiuSettings.standardFor(u3, chosen)
        assertEquals(480, reset.width)
        assertEquals(192, reset.height)
        assertEquals(NiuPresetKind.STANDARD, reset.preset)
        assertTrue(reset.u3Pro2026)

        // NXT/NX Hyper use the captured 800×336 phone-hotspot profile; other defaults stay untouched.
        assertEquals(800 to 336, niuModelDefaultVideoSize(nxHyper))
        assertEquals(800 to 336, niuModelDefaultVideoSize(InstrumentModel.NIU_NX_PRO_2025))
        assertEquals(800 to 336, niuModelDefaultVideoSize(InstrumentModel.NIU_FX_PRO_2025))
        assertEquals(800 to 336, niuModelDefaultVideoSize(InstrumentModel.NIU_NXT_HYPER))
        assertEquals(listOf(800 to 336, 800 to 480, 480 to 192, 1024 to 600), niuOfficialSizes)
    }

    @Test fun usageGuideRemainsAvailableWithoutAStartupPrompt() {
        assertTrue(niuUsageNotes.contains("年款"))
        assertTrue(niuDashboardGuide.contains("480×192"))
        assertFalse(niuDashboardGuide.contains("568×320"))
        assertTrue(niuGuideRequiresBle(true, null))
        assertTrue(niuGuideRequiresBle(false, NiuConnectionMode.PHONE_HOTSPOT))
        assertFalse(niuGuideRequiresBle(false, NiuConnectionMode.DASHBOARD_WIFI))
        assertFalse(niuGuideRequiresBle(false, NiuConnectionMode.WIFI_DIRECT_P2P))
    }

    @Test fun fullscreenExitFadePolicyHasRequiredTimingsAndAlpha() {
        assertEquals(5_000L, NiuFullscreenExitFadePolicy.IDLE_DELAY_MS)
        assertEquals(300, NiuFullscreenExitFadePolicy.FADE_OUT_DURATION_MS)
        assertEquals(180, NiuFullscreenExitFadePolicy.FADE_IN_DURATION_MS)
        assertEquals(0.3f, NiuFullscreenExitFadePolicy.IDLE_ALPHA, 0f)
        assertEquals(1f, NiuFullscreenExitFadePolicy.VISIBLE_ALPHA, 0f)
    }

    @Test fun backgroundKeepAliveRationaleDocumentsOptionalPrivacyAndLimits() {
        val rationale = NIU_BACKGROUND_KEEPALIVE_RATIONALE
        assertTrue(rationale.contains("默认开启"))
        assertTrue(rationale.contains("需先授权定位"))
        assertTrue(rationale.contains("可在「设置 → 后台与保活」关闭"))
        assertTrue(rationale.contains("不保存"))
        assertTrue(rationale.contains("不上传"))
        assertTrue(rationale.contains("不影响普通投屏"))
        assertTrue(NIU_BACKGROUND_KEEPALIVE_DENIED_NOTICE.contains("未授予"))
    }
}
