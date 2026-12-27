package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test
import org.json.JSONObject

class NiuFrameProtectionTest {
    @Test fun compatibleAndPhoneAreIndependentWithLegacyFallback() {
        val base = NiuFrameOptions()
        assertTrue(64 in NiuFrameOptions.triggers && 64 in NiuFrameOptions.targets)
        assertNull(base.latency(false, false))
        assertEquals(128, base.resolved(null).trigger)
        val defaults = NiuLatencyOptions()
        assertEquals(defaults, base.latency(true, false))
        assertEquals(defaults, base.latency(false, true))
        assertEquals(64, defaults.trigger)
        assertEquals(48, defaults.target)
        assertEquals(1, defaults.retries)
        assertTrue(defaults.enabled && defaults.latest && defaults.adaptive && defaults.coalesce && defaults.keepAlive)
        val legacy = NiuFrameOptions(false, 80, 60, 2, true)
        assertEquals(legacy, legacy.resolved(legacy.latency(true, false)))
        val off = defaults.copy(enabled = false, adaptive = false, coalesce = false, latest = false,
            keepAlive = false, target = 64)
        val choices = base.copy(dashboard = off, phone = defaults.copy(trigger = 96))
        assertEquals(choices, NiuFrameOptions.load(choices.json()))
        for (model in InstrumentModel.entries.filter { it.usesNiu && it.profile != null }) {
            val preset = NiuSettings.defaultFor(model)
            val ap = preset.copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI, dashboardApRequested = true,
                frames = choices, heartbeatEnabled = true)
            val saved = NiuSettingsCodec.decode(NiuSettingsCodec.encode(ap), preset, model)
            assertEquals(choices, saved.frames)
            val stream = ap.toStreamOptions()
            assertTrue(stream.dashboardAP())
            assertTrue(stream.strictNavigation())
            assertFalse(stream.heartbeatEnabled())
            assertEquals(0, stream.heartbeatTimeoutSeconds())
            assertTrue(ap.copy(frames = base).toStreamOptions().heartbeatEnabled())
            val phone = ap.copy(connectionMode = NiuConnectionMode.PHONE_HOTSPOT, heartbeatEnabled = false)
            assertTrue(phone.connectionKeepAlive)
            assertFalse(phone.toStreamOptions().heartbeatEnabled())
            val guard = NiuFrameProtection(stream, 6_000_000, 60)
            assertFalse(guard.latest)
            assertFalse(guard.adaptive)
            assertTrue(guard.needsAutoSync(0))
            val phoneGuard = NiuFrameProtection(phone.toStreamOptions(), 6_000_000, 60)
            assertTrue(phoneGuard.latest && phoneGuard.adaptive)
            assertFalse(phoneGuard.canSubmit(1, 10))
            val delayed = NiuFrameProtection(ap.copy(frames = base, activeDelayEnabled = true).toStreamOptions(), 6_000_000, 60)
            assertFalse(delayed.latest)
        }
    }

    @Test fun writePressureAndRecoveryRespectCeilings() {
        val control = NiuWriteFeedback(60, 6_000_000)
        assertFalse(control.record(700.0, 10))
        assertFalse(control.record(3.0, 30))
        assertFalse(control.record(60.0, 100))
        assertTrue(control.record(65.0, 200))
        assertEquals(45, control.fps)
        assertEquals(4_500_000, control.rate)
        assertFalse(control.record(100.0, 300))
        assertFalse(control.record(100.0, 400))
        assertFalse(control.record(3.0, 500))
        assertFalse(control.record(3.0, 4499))
        assertTrue(control.record(3.0, 4500))
        assertEquals(60, control.fps)
        assertEquals(6_000_000, control.rate)
        val low = NiuWriteFeedback(15, 1_000_000)
        repeat(15) { low.record(500.0, it * 500L) }
        assertEquals(5, low.fps)
        assertEquals(250_000, low.rate)
    }

    @Test fun bluetoothImageWarningsRespectAccountAndExplicitPreset() {
        val wifi = mapOf("wifi_navigation" to true, "bluetooth_navigation" to true)
        val wifiOnly = wifi + ("bluetooth_pic_navigation" to false)
        fun warning(flags: Map<String, Boolean>, preset: Boolean) =
            NiuProjectionRecommendation.bluetoothImageWarning(flags, preset)
        assertNull(warning(wifi, false))
        assertNull(warning(wifi + ("bluetooth_pic_navigation" to true), false))
        assertNull(warning(mapOf("bluetooth_pic_navigation" to false), false))
        assertTrue(warning(emptyMap(), true)!!.contains("系统不兼容蓝牙投屏"))
        assertTrue(warning(wifiOnly, false)!!.contains("不兼容蓝牙图片导航"))
        assertEquals(warning(wifiOnly, true), warning(wifiOnly, false))
    }

    @Test fun optionsRoundTripAllWifiModes() {
        val options = NiuFrameOptions(false, 48, 32, 1, true, 40, 100, efficientVideo = false)
        for (model in InstrumentModel.entries.filter { it.usesNiu && it.profile != null }) {
            val base = NiuSettings.defaultFor(model)
            assertEquals(NiuFrameOptions(), base.frames)
            assertTrue(base.frames.efficientVideo)
            for (mode in NiuConnectionMode.entries) {
                val local = base.copy(connectionMode = mode, frames = options, staticFlashSeconds = 5)
                val loaded = NiuSettingsCodec.decode(NiuSettingsCodec.encode(local), base, model)
                assertEquals(options, loaded.toStreamOptions().frames())
                assertEquals(5, loaded.toStreamOptions().staticFlashSeconds())
                val codec = NiuProfileSnapshotCodec
                val raw = codec.encodeWifi(codec.snapshot(local), model, mode)
                val snapshot = requireNotNull(codec.decodeWifi(raw, model, mode))
                val restored = requireNotNull(codec.applyWifi(snapshot, base))
                assertEquals(options, restored.frames)
                assertEquals(5, restored.staticFlashSeconds)
            }
        }
    }

    @Test fun sceneLimitsAreAbsoluteAndRecoverImmediately() {
        assertTrue(NiuFrameOptions.load(JSONObject()).efficientVideo)
        val scene = NiuSceneBudget(800, 480, 60)
        for (ms in 0L..1400L step 100) scene.sample(0.0, ms)
        assertEquals(Int.MAX_VALUE, scene.rateLimit)
        scene.sample(0.03, 1500)
        assertEquals(30, scene.frameLimit)
        assertEquals(2_995_200, scene.rateLimit)
        for (ms in 1600L..3500L step 100) scene.sample(0.0, ms)
        assertEquals(12, scene.frameLimit)
        assertEquals(1_198_080, scene.rateLimit)
        scene.sample(0.09, 3510)
        assertEquals(Int.MAX_VALUE, scene.rateLimit)
        assertEquals(Int.MAX_VALUE, scene.frameLimit)
        scene.sample(0.0, 9000)
        assertEquals(Int.MAX_VALUE, scene.rateLimit)
    }

    @Test fun sceneDoesNotMultiplyNetworkOrPeakReductions() {
        val policy = NiuPeakRate(6_000_000, NiuFrameOptions())
        policy.setCeiling(4_500_000)
        policy.adjust(4_500_000)
        policy.adjust(requireNotNull(policy.sceneTarget(3_000_000)))
        assertEquals(3_000_000, policy.rate)
        assertEquals(843_750, policy.lower(160 * 1024))
        assertEquals(4_500_000, policy.sceneTarget(Int.MAX_VALUE))
        policy.adjust(650_000)
        assertNull(policy.sceneTarget(1_200_000))
        assertNull(policy.sceneTarget(Int.MAX_VALUE))
        assertEquals(650_000, policy.rate)
        val calm = NiuPeakRate(6_000_000, NiuFrameOptions(trigger = 64, target = 48))
        calm.adjust(requireNotNull(calm.sceneTarget(1_200_000)))
        assertEquals(900_000, calm.lower(64 * 1024))
        val hotspot = NiuPeakRate(1_000_000, NiuFrameOptions())
        assertNull(hotspot.sceneTarget(1_200_000))
        assertEquals(1_000_000, hotspot.cap)
    }

    @Test fun edgeHintsUse16PixelBlocksAndCanBeCleared() {
        val detector = NiuMotionDetector()
        detector.observe(IntArray(1200) { if (it % 40 < 20) 0 else -1 })
        val map = detector.edgeOffsets(800, 336, true)
        assertEquals(50 * 21, map.size)
        assertTrue(map.any { it.toInt() == -2 })
        assertTrue(map.count { it.toInt() == 0 } > 900)
        assertTrue(detector.edgeOffsets(801, 337, false).all { it.toInt() == 0 })
    }

    @Test fun invalidSettingsAndLegacyDefaults() {
        assertEquals(NiuFrameOptions(), NiuFrameOptions.load(null))
        val settings = NiuFrameOptions.load(JSONObject().put("trigger", 32).put("target", 128)
            .put("retries", 10).put("size", 500).put("speed", -1))
        assertEquals(NiuFrameOptions(trigger = 32, target = 32), settings)
    }

    @Test fun honorsCeilingCooldownAndDisabledSwitch() {
        val off = NiuPeakRate(1000000, NiuFrameOptions(enabled = false))
        assertFalse(off.start(300 * 1024, 0L))
        val policy = NiuPeakRate(1000000, NiuFrameOptions())
        assertFalse(policy.start(128 * 1024, 0))
        assertTrue(policy.start(160 * 1024, 100))
        assertFalse(policy.start(160 * 1024, 599))
        policy.adjust(policy.lower(160 * 1024)!!)
        assertEquals(200000, policy.rate)
        assertNull(policy.lower(80 * 1024))
        assertNull(policy.recovery(6099))
        policy.adjust(policy.recovery(6100)!!)
        assertEquals(600000, policy.rate)
        assertNull(policy.recovery(8099))
        policy.adjust(policy.recovery(8100)!!)
        policy.adjust(policy.recovery(10100)!!)
        assertEquals(1000000, policy.rate)
        assertNull(policy.recovery(12100))
    }
}
