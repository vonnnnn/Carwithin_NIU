package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test
import org.json.JSONObject

class NiuFrameProtectionTest {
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
        val options = NiuFrameOptions(false, 48, 32, 1, true, 40, 100)
        for (model in InstrumentModel.entries.filter { it.usesNiu && it.profile != null }) {
            val base = NiuSettings.defaultFor(model)
            assertEquals(NiuFrameOptions(), base.frames)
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
