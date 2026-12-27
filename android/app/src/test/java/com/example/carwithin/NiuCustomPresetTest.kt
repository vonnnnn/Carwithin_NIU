package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test

class NiuCustomPresetTest {
    private val model = InstrumentModel.NIU_OS_FIVE
    private val sample = """{"format":"carwithin.niu.preset","version":1,"name":"城市通勤","model":"nxWindPro2026","mode":"p2p","width":800,"height":480,"fps":60,"sourceFps":60,"quality":4,"mbps":6,"gop":2,"fragmented":true,"fragmentDelayMs":1,"autoRefreshMs":3000,"afterMotion":true,"sps":0,"packet":0,"crc16":false,"strict":false,"heartbeat":false,"heartbeatInterval":3,"heartbeatTimeout":0,"idleHeartbeat":false,"mergeKeyframe":false,"compatibility":true,"adaptive":true,"watchdog":true,"staticSeconds":15,"style":"breathe","glow":false,"encoding":false,"delayEnabled":false,"delayTenths":5}"""
    private val builtin = NiuSettings.defaultFor(model)

    @Test fun phoneFileRoundTripsWithoutPrivateValues() {
        val file = decodeNiuPresetShare(sample)
        assertEquals(sample, encodeNiuPresetShare(file))
        val local = builtin.copy(ipOverride = "192.168.20.1", replyLogging = true)
        val imported = niuLocalSettingsFromShare(file, model, local)
        assertEquals(local.ipOverride, imported.ipOverride)
        assertTrue(imported.replyLogging)
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P, imported.connectionMode)
        val json = encodeNiuPresetShare(niuPresetShareFromLocal(file.name, model, imported).getOrThrow())
        assertEquals(file, decodeNiuPresetShare(json))
        assertFalse(json.contains(local.ipOverride))
        assertFalse(json.contains("replyLogging"))
    }

    @Test fun advancedOptionsAreAvailableWithoutSwitchingTheHotspotProtocol() {
        val file = decodeNiuPresetShare(sample).copy(mode = "hotspot", compatibility = false,
            encoding = true, delayEnabled = true)
        assertTrue(niuShareCompatibilityNotice(file) == null)
        val imported = niuLocalSettingsFromShare(file, model, builtin)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, imported.connectionMode)
        assertTrue(imported.effectiveEncodingStrategy)
        assertEquals(500, imported.effectiveActiveDelayMillis)
        assertEquals(15, imported.effectiveStaticFlashSeconds)
        assertFalse(imported.dashboardHotspotCompatActive)
    }

    @Test fun untrustedFilesAreRejected() {
        val invalid = listOf(
            "", sample + " junk", " ".repeat(65537),
            sample.replace("\"version\":1", "\"version\":2"),
            sample.replace("800", "true"), sample.replace("800", "0"),
            sample.replace("800", "4294968096"), sample.replace("true", "1"),
            sample.replace("p2p", "other"), sample.replace("城市通勤", "   "),
            sample.replace("城市通勤", "x".repeat(65)),
            sample.replace("\"gop\":2", "\"gop\":4"),
            sample.replaceFirst("{", "{\"password\":\"secret\","),
        )
        invalid.forEach { assertTrue(runCatching { decodeNiuPresetShare(it) }.exceptionOrNull() is NiuPresetFormatException) }
    }

    @Test fun actualVideoEditCreatesOneIndependentCopyAndPersistsSelection() {
        assertNull(niuEditedPreset(emptyList(), null, model, builtin, builtin))
        assertNull(niuEditedPreset(emptyList(), null, model, builtin, builtin.copy(ipOverride = "192.168.0.2")))
        val first = niuEditedPreset(emptyList(), null, model, builtin, builtin.copy(gopSeconds = 5))!!
        val edited = niuEditedPreset(listOf(first), first, model, first.settings, first.settings.copy(gopSeconds = 3))!!
        assertEquals(first.id, edited.id)
        assertEquals(5, first.settings.gopSeconds)
        assertEquals(3, edited.settings.gopSeconds)
        assertEquals(NiuSettings.defaultFor(model), builtin)
        val second = niuEditedPreset(listOf(edited), null, model, builtin, builtin.copy(gopSeconds = 5))!!
        assertNotEquals(first.id, second.id)
        assertEquals(first.name + " 2", second.name)
        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        NiuCustomPresetStore.save(prefs, listOf(edited, second))
        NiuCustomPresetStore.setActiveId(prefs, second.id)
        assertEquals(second.id, NiuCustomPresetStore.activeId(prefs))
        assertEquals(listOf(edited, second), NiuCustomPresetStore.load(prefs))
        NiuCustomPresetStore.setActiveId(prefs, null)
        NiuCustomPresetStore.save(prefs, listOf(edited))
        assertNull(NiuCustomPresetStore.activeId(prefs))
        assertEquals(listOf(edited), NiuCustomPresetStore.load(prefs))
    }

    @Test fun nameConflictsDoNotOverwrite() {
        val item = NiuCustomPreset("id", "Ride", model, builtin)
        assertNull(niuUniqueCustomPresetName("  ", listOf(item)))
        assertEquals("ride 2", niuUniqueCustomPresetName(" ride ", listOf(item)))
        assertEquals("Ride", niuUniqueCustomPresetName("Ride", listOf(item), item.id))
        val escaped = decodeNiuPresetShare(sample).copy(name = "测试 \"XYZ\" 🌆")
        assertEquals(escaped, decodeNiuPresetShare(encodeNiuPresetShare(escaped)))
    }

    @Test fun bleCustomStoreIsSeparateFromWifiCustomPresets() {
        val wifiPrefs = NiuAspectCompensationTest.MemoryPrefs()
        val blePrefs = NiuAspectCompensationTest.MemoryPrefs()
        val bleCustom = NiuBleCustomPreset(
            baseModel = NiuPhotoModel.NXT2_CITI_2026,
            version = 20,
            mode20 = NiuBleTransferMode.STANDARD,
        )
        assertNotNull(NiuBleCustomPresetStore.saveActive(blePrefs, bleCustom))
        assertTrue(NiuCustomPresetStore.load(wifiPrefs).isEmpty())
        val wifiCustom = NiuCustomPreset("00000000-0000-0000-0000-000000000001", "通勤", model, builtin)
        NiuCustomPresetStore.save(wifiPrefs, listOf(wifiCustom))
        NiuCustomPresetStore.setActiveId(wifiPrefs, wifiCustom.id)
        assertTrue(NiuBleCustomPresetStore.load(wifiPrefs).isEmpty())
        assertNull(NiuBleCustomPresetStore.active(wifiPrefs))
        assertEquals(bleCustom, NiuBleCustomPresetStore.active(blePrefs))
        val loadedWifi = NiuCustomPresetStore.load(wifiPrefs)
        assertEquals(1, loadedWifi.size)
        assertEquals(wifiCustom.id, loadedWifi.single().id)
        assertEquals(wifiCustom.name, loadedWifi.single().name)
        assertTrue(NiuCustomPresetStore.load(blePrefs).isEmpty())
    }

    @Test fun everyBuiltInModelUsesAPortableIdentifier() {
        for (vehicle in InstrumentModel.entries.filter { it.usesNiu }) {
            val file = niuPresetShareFromLocal("通勤", vehicle, NiuSettings.defaultFor(vehicle)).getOrThrow()
            assertEquals(file, decodeNiuPresetShare(encodeNiuPresetShare(file)))
        }
    }

    @Test fun wifiFactoryCustomPresetCopiesChosenModelDefaults() {
        val nxPro = niuFactoryCustomSettings(InstrumentModel.NIU_OS_FIVE)
        assertEquals(NiuPresetKind.CUSTOM, nxPro.preset)
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P, nxPro.connectionMode)
        assertEquals(800 to 480, nxPro.width to nxPro.height)
        assertEquals(60, nxPro.fps)
        assertEquals(6, nxPro.fixedMbps)
        assertEquals(NiuQuality.EXTREME, nxPro.quality)
        assertEquals(1, nxPro.gopSeconds)

        val nxPro2025 = niuFactoryCustomSettings(InstrumentModel.NIU_NX_PRO_2025)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, nxPro2025.connectionMode)
        assertEquals(800 to 336, nxPro2025.width to nxPro2025.height)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, nxPro2025.packetFormat)
        assertTrue(nxPro2025.strictNavigation)
        assertFalse(nxPro2025.heartbeatEnabled)

        val nxHyper = niuFactoryCustomSettings(InstrumentModel.NIU_NX_HYPER)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, nxHyper.connectionMode)
        assertEquals(800 to 336, nxHyper.width to nxHyper.height)
        assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, nxHyper.packetFormat)
        assertEquals(3, nxHyper.gopSeconds)
        assertFalse(nxHyper.dashboardCompatibility)
        assertTrue(nxHyper.phoneHotspotCapture)

        val nxtHyper = niuFactoryCustomSettings(InstrumentModel.NIU_NXT_HYPER)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, nxtHyper.connectionMode)
        assertEquals(800 to 336, nxtHyper.width to nxtHyper.height)
        assertEquals(NiuPresetKind.CUSTOM, nxtHyper.preset)

        for (vehicle in InstrumentModel.entries.filter { it.usesNiu }) {
            val factory = niuFactoryCustomSettings(vehicle)
            val expected = NiuSettings.defaultFor(vehicle)
                .sanitizedFor(vehicle, preserveAdvanced = true)
                .copy(preset = NiuPresetKind.CUSTOM)
            assertEquals("factory defaults for ${vehicle.name}", expected, factory)
            assertNotEquals(NiuPresetKind.STANDARD, factory.preset)
        }
    }

    @Test fun bleFactoryCustomPresetUsesDefaultGenerationAndAutoMode() {
        for (photo in NiuPhotoModel.entries) {
            val factory = niuFactoryBleCustomPreset(photo)!!
            val version = niuPhotoModelDefaultBleVersion(photo)
            assertEquals(photo, factory.baseModel)
            assertEquals(version, factory.version)
            assertEquals(NiuBleTransferMode.AUTO, factory.modeFor(version))
            assertEquals(null, factory.modeFor(if (version == 20) 21 else 20))
            assertEquals(factory, factory.sanitized())
        }
        val play = niuFactoryBleCustomPreset(NiuPhotoModel.PLAY)!!
        assertEquals(20, play.version)
        assertEquals(NiuBleTransferMode.AUTO, play.modeFor(20))
        val marathon = niuFactoryBleCustomPreset(NiuPhotoModel.NX_MARATHON_2026)!!
        assertEquals(21, marathon.version)
        assertEquals(NiuBleTransferMode.AUTO, marathon.modeFor(21))
        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        assertNotNull(NiuBleCustomPresetStore.saveActive(prefs, play))
        assertNotNull(NiuBleCustomPresetStore.saveActive(prefs, marathon))
        assertNotNull(NiuBleCustomPresetStore.saveActive(prefs, niuFactoryBleCustomPreset(NiuPhotoModel.NXT2_CITI_2026)!!))
        assertEquals(3, NiuBleCustomPresetStore.load(prefs).size)
        assertEquals(NiuBleTransferMode.AUTO, NiuBleCustomPresetStore.load(prefs)[NiuPhotoModel.PLAY]?.modeFor(20))
        assertTrue(NiuBleCustomPresetStore.activate(prefs, NiuPhotoModel.PLAY))
        assertEquals(NiuBleTransferMode.AUTO, NiuBleCustomPresetStore.activeForModel(prefs, NiuPhotoModel.PLAY)?.modeFor(20))
    }

    @Test fun bleFactoryResetRestoresSharedSettingsSafely() {
        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        val edited = NiuPhotoModel.NXT2_CITI_2026
        val other = NiuPhotoModel.FX_WIND
        prefs.edit()
            .putInt(edited.name + "." + NiuPhotoField.WIDTH.name, 512)
            .putInt(edited.name + "." + NiuPhotoField.INTERVAL.name, 1200)
            .putBoolean(edited.name + "skipSame", true)
            .putBoolean(edited.name + "adaptive", true)
            .putInt(other.name + "." + NiuPhotoField.WIDTH.name, 640)
            .apply()
        assertTrue(niuPhotoOptionsHaveFactoryOverrides(prefs, edited))
        assertTrue(niuPhotoOptionsHaveFactoryOverrides(prefs, other))
        niuResetPhotoOptionsToFactory(prefs, edited)
        assertFalse(niuPhotoOptionsHaveFactoryOverrides(prefs, edited))
        assertTrue(niuPhotoOptionsHaveFactoryOverrides(prefs, other))
        assertEquals(640, prefs.getInt(other.name + "." + NiuPhotoField.WIDTH.name, 0))
        assertEquals(345, NiuPhotoOptions(edited)[NiuPhotoField.WIDTH])
        assertEquals(300, NiuPhotoOptions(edited)[NiuPhotoField.INTERVAL])
        assertFalse(NiuPhotoOptions(edited).skipSame)
        assertFalse(NiuPhotoOptions(edited).adaptive)
        prefs.edit().putBoolean("fast", true).apply()
        niuResetPhotoOptionsToFactory(prefs, NiuPhotoModel.WIND)
        assertFalse(prefs.contains("fast"))
    }
}
