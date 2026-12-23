package com.example.carwithin

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.Locale

class NiuQuickSetupTest {
    private lateinit var previousLocale: Locale
    private val digest = "a".repeat(64)
    private val otherDigest = "b".repeat(64)
    private val customId = "00000000-0000-0000-0000-000000000001"
    private val wifiModel = InstrumentModel.NIU_FX_PRO_2025
    private val photoModel = NiuPhotoModel.WIND

    @Before
    fun setUp() {
        previousLocale = Locale.getDefault()
        Locale.setDefault(Locale.SIMPLIFIED_CHINESE)
    }

    @After
    fun tearDown() {
        Locale.setDefault(previousLocale)
    }

    @Test
    fun fiveChoicesMapToAndroidModesAndHaveDistinctBehavior() {
        assertEquals(5, NiuQuickSetupChoice.entries.size)
        assertEquals(5, NiuQuickSetupChoice.entries.map { it.title }.toSet().size)
        assertEquals(5, NiuQuickSetupChoice.entries.map { it.clue }.toSet().size)
        assertEquals("兼容 Wi-Fi（蓝牙唤醒）", NiuQuickSetupChoice.COMPATIBLE_WIFI.title)
        assertEquals("手机热点", NiuQuickSetupChoice.PHONE_HOTSPOT.title)
        assertEquals("仪表 Wi-Fi（常亮热点）", NiuQuickSetupChoice.INSTRUMENT_WIFI.title)
        assertEquals("Wi-Fi Direct（直连）", NiuQuickSetupChoice.WIFI_DIRECT_P2P.title)
        assertEquals("蓝牙图片投屏", NiuQuickSetupChoice.BLE_IMAGE.title)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, niuQuickSetupConnectionMode(NiuQuickSetupChoice.COMPATIBLE_WIFI))
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, niuQuickSetupConnectionMode(NiuQuickSetupChoice.PHONE_HOTSPOT))
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, niuQuickSetupConnectionMode(NiuQuickSetupChoice.INSTRUMENT_WIFI))
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P, niuQuickSetupConnectionMode(NiuQuickSetupChoice.WIFI_DIRECT_P2P))
        assertNull(niuQuickSetupConnectionMode(NiuQuickSetupChoice.BLE_IMAGE))
        assertTrue(NiuQuickSetupChoice.COMPATIBLE_WIFI.isWifi)
        assertTrue(NiuQuickSetupChoice.PHONE_HOTSPOT.isWifi)
        assertTrue(NiuQuickSetupChoice.INSTRUMENT_WIFI.isWifi)
        assertTrue(NiuQuickSetupChoice.WIFI_DIRECT_P2P.isWifi)
        assertTrue(NiuQuickSetupChoice.WIFI_DIRECT_P2P.isDirectP2p)
        assertTrue(NiuQuickSetupChoice.BLE_IMAGE.isBluetooth)
        assertTrue(NiuQuickSetupChoice.COMPATIBLE_WIFI.wifiUsesBluetooth)
        assertTrue(NiuQuickSetupChoice.PHONE_HOTSPOT.wifiUsesBluetooth)
        assertFalse(NiuQuickSetupChoice.INSTRUMENT_WIFI.wifiUsesBluetooth)
        assertFalse(NiuQuickSetupChoice.WIFI_DIRECT_P2P.wifiUsesBluetooth)
        assertFalse(NiuQuickSetupChoice.BLE_IMAGE.wifiUsesBluetooth)
        assertTrue(NiuQuickSetupChoice.COMPATIBLE_WIFI.clue.contains("NIU Link+ XXXXXX"))
        assertTrue(NiuQuickSetupChoice.COMPATIBLE_WIFI.clue.contains("投屏时才出现"))
        assertTrue(NiuQuickSetupChoice.PHONE_HOTSPOT.clue.contains("手机热点"))
        assertTrue(NiuQuickSetupChoice.INSTRUMENT_WIFI.clue.contains("NIU Link+ XXXXXX"))
        assertTrue(NiuQuickSetupChoice.INSTRUMENT_WIFI.clue.contains("上电可见"))
        assertTrue(NiuQuickSetupChoice.WIFI_DIRECT_P2P.clue.contains("DIRECT-NIU-XXXXXX"))
        assertTrue(NiuQuickSetupChoice.WIFI_DIRECT_P2P.clue.contains("上电可见"))
        assertTrue(NiuQuickSetupChoice.BLE_IMAGE.clue.contains("蓝牙"))
        assertFalse(NiuQuickSetupChoice.BLE_IMAGE.clue.contains("半屏"))
        assertEquals(
            listOf(
                NiuQuickSetupChoice.INSTRUMENT_WIFI,
                NiuQuickSetupChoice.PHONE_HOTSPOT,
                NiuQuickSetupChoice.WIFI_DIRECT_P2P,
                NiuQuickSetupChoice.COMPATIBLE_WIFI,
                NiuQuickSetupChoice.BLE_IMAGE,
            ),
            niuQuickSetupChoiceOrder,
        )
    }

    @Test
    fun accountWifiNavigationHidesBluetoothImageAndControlsRecommendation() {
        val wifiTrue = mapOf("wifi_navigation" to true, "bluetooth_pic_navigation" to true)
        val wifiFalse = mapOf("wifi_navigation" to false)
        val wifiUnknown = mapOf("bluetooth_pic_navigation" to true)

        assertTrue(niuQuickSetupAccountWifiNavigation(wifiTrue))
        assertFalse(niuQuickSetupAccountWifiNavigation(wifiFalse))
        assertFalse(niuQuickSetupAccountWifiNavigation(wifiUnknown))
        assertFalse(niuQuickSetupAccountWifiNavigation(emptyMap()))

        assertEquals(
            listOf(
                NiuQuickSetupChoice.INSTRUMENT_WIFI,
                NiuQuickSetupChoice.PHONE_HOTSPOT,
                NiuQuickSetupChoice.WIFI_DIRECT_P2P,
                NiuQuickSetupChoice.COMPATIBLE_WIFI,
            ),
            niuQuickSetupVisibleChoices(wifiTrue),
        )
        assertEquals(5, niuQuickSetupVisibleChoices(wifiFalse).size)
        assertEquals(5, niuQuickSetupVisibleChoices(wifiUnknown).size)
        assertTrue(niuQuickSetupVisibleChoices(wifiUnknown).contains(NiuQuickSetupChoice.BLE_IMAGE))
        assertFalse(niuQuickSetupChoiceAllowed(NiuQuickSetupChoice.BLE_IMAGE, wifiTrue))
        assertTrue(niuQuickSetupChoiceAllowed(NiuQuickSetupChoice.BLE_IMAGE, wifiFalse))
        assertTrue(niuQuickSetupChoiceAllowed(NiuQuickSetupChoice.BLE_IMAGE, wifiUnknown))
        assertTrue(niuQuickSetupChoiceAllowed(NiuQuickSetupChoice.COMPATIBLE_WIFI, wifiTrue))

        val fallback = niuQuickSetupRecommendation(
            accountWifiNavigation = true,
            reliableChoice = NiuQuickSetupChoice.BLE_IMAGE,
            localCapability = NiuBleLocalCapability.BLE_IMAGE,
        )
        assertEquals(NiuQuickSetupChoice.INSTRUMENT_WIFI, fallback.choice)
        assertTrue(fallback.wifiFallbackHint)
        assertEquals(
            NiuQuickSetupRecommendation(NiuQuickSetupChoice.INSTRUMENT_WIFI, wifiFallbackHint = true),
            niuQuickSetupRecommendation(
                accountWifiNavigation = true,
                reliableChoice = null,
                localCapability = NiuBleLocalCapability.BLE_IMAGE,
            ),
        )
        assertEquals(
            NiuQuickSetupRecommendation(NiuQuickSetupChoice.COMPATIBLE_WIFI),
            niuQuickSetupRecommendation(
                accountWifiNavigation = true,
                reliableChoice = NiuQuickSetupChoice.COMPATIBLE_WIFI,
            ),
        )
        assertEquals(
            NiuQuickSetupRecommendation(NiuQuickSetupChoice.INSTRUMENT_WIFI),
            niuQuickSetupRecommendation(
                accountWifiNavigation = true,
                reliableChoice = NiuQuickSetupChoice.INSTRUMENT_WIFI,
            ),
        )
        assertEquals(
            NiuQuickSetupRecommendation(NiuQuickSetupChoice.BLE_IMAGE),
            niuQuickSetupRecommendation(
                accountWifiNavigation = false,
                reliableChoice = NiuQuickSetupChoice.BLE_IMAGE,
            ),
        )
        assertEquals(
            NiuQuickSetupRecommendation(NiuQuickSetupChoice.BLE_IMAGE),
            niuQuickSetupRecommendation(
                accountWifiNavigation = false,
                reliableChoice = null,
                localCapability = NiuBleLocalCapability.BLE_IMAGE,
            ),
        )
        assertEquals(
            NiuQuickSetupRecommendation(null),
            niuQuickSetupRecommendation(
                accountWifiNavigation = false,
                reliableChoice = null,
                localCapability = NiuBleLocalCapability.WIFI_MIRROR,
            ),
        )
    }

    @Test
    fun confirmationRequiresExplicitVehicleConfirmAndRespectsLocks() {
        assertEquals(
            NiuQuickSetupConfirmAction.NEEDS_VEHICLE,
            niuQuickSetupConfirmAction(editable = true, vehicleDigest = null, hasUniqueMatch = true),
        )
        assertEquals(
            NiuQuickSetupConfirmAction.NEEDS_VEHICLE,
            niuQuickSetupConfirmAction(editable = true, vehicleDigest = "bad", hasUniqueMatch = true),
        )
        assertEquals(
            NiuQuickSetupConfirmAction.LOCKED,
            niuQuickSetupConfirmAction(editable = false, vehicleDigest = digest, hasUniqueMatch = true),
        )
        assertEquals(
            NiuQuickSetupConfirmAction.APPLY_LINK,
            niuQuickSetupConfirmAction(editable = true, vehicleDigest = digest, hasUniqueMatch = true),
        )
        assertEquals(
            NiuQuickSetupConfirmAction.CHOOSE_MODE,
            niuQuickSetupConfirmAction(editable = true, vehicleDigest = digest, hasUniqueMatch = false),
        )
    }

    @Test
    fun wifiSettingsDistinguishCompatiblePhoneAndInstrumentModesAndAppendWithoutOverwriting() {
        val base = NiuSettings.defaultFor(wifiModel).copy(
            connectionMode = NiuConnectionMode.PHONE_HOTSPOT,
            dashboardApRequested = true,
        )
        val compatible = niuQuickSetupWifiSettings(wifiModel, base, NiuQuickSetupChoice.COMPATIBLE_WIFI)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, compatible.connectionMode)
        assertTrue(compatible.dashboardApRequested)
        assertTrue(compatible.dashboardCompatibility)
        assertTrue(niuQuickSetupWifiModeMatches(NiuQuickSetupChoice.COMPATIBLE_WIFI, compatible))
        assertEquals(NiuPresetKind.CUSTOM, compatible.preset)
        assertNull(compatible.validationMessage(wifiModel))

        val phone = niuQuickSetupWifiSettings(wifiModel, base, NiuQuickSetupChoice.PHONE_HOTSPOT)
        assertEquals(NiuConnectionMode.PHONE_HOTSPOT, phone.connectionMode)
        assertFalse(phone.dashboardApRequested)
        assertFalse(phone.dashboardCompatibility)
        assertTrue(niuQuickSetupWifiModeMatches(NiuQuickSetupChoice.PHONE_HOTSPOT, phone))

        val instrument = niuQuickSetupWifiSettings(wifiModel, base, NiuQuickSetupChoice.INSTRUMENT_WIFI)
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, instrument.connectionMode)
        assertFalse(instrument.dashboardApRequested)
        assertFalse(instrument.dashboardCompatibility)
        assertTrue(niuQuickSetupWifiModeMatches(NiuQuickSetupChoice.INSTRUMENT_WIFI, instrument))

        val direct = niuQuickSetupWifiSettings(wifiModel, base, NiuQuickSetupChoice.WIFI_DIRECT_P2P)
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P, direct.connectionMode)
        assertFalse(direct.dashboardApRequested)
        assertFalse(direct.dashboardCompatibility)
        assertEquals(NiuPresetKind.CUSTOM, direct.preset)
        assertTrue(niuQuickSetupWifiModeMatches(NiuQuickSetupChoice.WIFI_DIRECT_P2P, direct))
        assertNull(direct.validationMessage(wifiModel))

        assertFalse(niuQuickSetupWifiModeMatches(NiuQuickSetupChoice.INSTRUMENT_WIFI, compatible))
        assertFalse(niuQuickSetupWifiModeMatches(NiuQuickSetupChoice.COMPATIBLE_WIFI, instrument))
        assertFalse(niuQuickSetupWifiModeMatches(NiuQuickSetupChoice.PHONE_HOTSPOT, instrument))
        assertFalse(niuQuickSetupWifiModeMatches(NiuQuickSetupChoice.WIFI_DIRECT_P2P, instrument))
        assertFalse(niuQuickSetupWifiModeMatches(NiuQuickSetupChoice.INSTRUMENT_WIFI, direct))
        assertFalse(niuQuickSetupWifiModeMatches(NiuQuickSetupChoice.BLE_IMAGE, phone))
        var rejectedBle = false
        try {
            niuQuickSetupWifiSettings(wifiModel, base, NiuQuickSetupChoice.BLE_IMAGE)
        } catch (_: IllegalArgumentException) {
            rejectedBle = true
        }
        assertTrue(rejectedBle)

        val existing = NiuCustomPreset(
            id = customId,
            name = "其他车辆",
            model = InstrumentModel.NIU_NX_PRO_2025,
            settings = NiuSettings.defaultFor(InstrumentModel.NIU_NX_PRO_2025),
        )
        val first = niuQuickSetupNewWifiCustom(listOf(existing), wifiModel, compatible)
        assertNotNull(first)
        assertNotEquals(existing.id, first!!.id)
        assertNotEquals(existing.name, first.name)
        assertTrue(first.name.startsWith("一键配置"))
        val second = niuQuickSetupNewWifiCustom(listOf(existing, first), wifiModel, direct)
        assertNotNull(second)
        assertNotEquals(first.name, second!!.name)
        assertNotEquals(first.id, second.id)

        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        NiuCustomPresetStore.save(prefs, listOf(existing, first, second))
        val loaded = NiuCustomPresetStore.load(prefs)
        assertEquals(3, loaded.size)
        assertTrue(loaded.any { it.id == existing.id && it.name == existing.name && it.model == existing.model })
        val loadedFirst = loaded.first { it.id == first.id }
        assertEquals(first.name, loadedFirst.name)
        assertEquals(wifiModel, loadedFirst.model)
        assertTrue(loadedFirst.settings.dashboardCompatibility)
        assertTrue(niuQuickSetupWifiModeMatches(NiuQuickSetupChoice.COMPATIBLE_WIFI, loadedFirst.settings))
        val loadedSecond = loaded.first { it.id == second.id }
        assertEquals(NiuConnectionMode.WIFI_DIRECT_P2P, loadedSecond.settings.connectionMode)
        assertTrue(niuQuickSetupWifiModeMatches(NiuQuickSetupChoice.WIFI_DIRECT_P2P, loadedSecond.settings))
    }

    @Test
    fun bleConfigRequiresObservedProtocolAndUsesAutoWithoutForcingCompatibility() {
        assertNull(niuQuickSetupBleConfig(null, photoModel, null))
        assertNull(niuQuickSetupBleConfig(null, photoModel, 10))
        val fresh = niuQuickSetupBleConfig(null, photoModel, 21)!!
        assertEquals(21, fresh.version)
        assertEquals(NiuBleTransferMode.AUTO, fresh.modeFor(21))
        assertNull(fresh.modeFor(20))

        val existing = NiuBleCustomPreset(
            baseModel = photoModel,
            version = 20,
            mode20 = NiuBleTransferMode.COMPATIBLE,
            mode21 = NiuBleTransferMode.STANDARD,
        )
        val next = niuQuickSetupBleConfig(existing, photoModel, 21)!!
        assertEquals(21, next.version)
        assertEquals(NiuBleTransferMode.AUTO, next.modeFor(21))
        assertEquals(NiuBleTransferMode.COMPATIBLE, next.modeFor(20))

        val oldTransfer = NiuBleTransferConfig(
            mode = NiuBleTransferMode.COMPATIBLE,
            staticKeepAlive = true,
            compatImageLimitBytes = 4096,
            confirmedStrategy = NiuBleTransferStrategy.COMPATIBLE,
        )
        val transfer = niuQuickSetupTransferConfig(oldTransfer, 20)!!
        assertEquals(NiuBleTransferMode.AUTO, transfer.mode)
        assertTrue(transfer.staticKeepAlive)
        assertEquals(4096, transfer.compatImageLimitBytes)
        assertNull(transfer.confirmedStrategy)
        assertNull(niuQuickSetupTransferConfig(oldTransfer, null))
        assertNull(niuQuickSetupTransferConfig(oldTransfer, 10))
    }

    @Test
    fun linkStoreRoundTripsDigestOnlyAndRejectsUnsafeLinks() {
        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        val wifi = NiuQuickSetupLink(
            vehicleDigest = digest,
            kind = NiuQuickSetupConfigKind.WIFI,
            wifiCustomId = customId,
            wifiModel = wifiModel,
            wifiChoice = NiuQuickSetupChoice.INSTRUMENT_WIFI,
        )
        assertTrue(NiuQuickSetupLinkStore.save(prefs, wifi))
        assertEquals(wifi, NiuQuickSetupLinkStore.load(prefs, digest))
        assertTrue(NiuQuickSetupLinkStore.save(prefs, wifi.copy(wifiChoice = NiuQuickSetupChoice.WIFI_DIRECT_P2P)))
        assertEquals(wifi.copy(wifiChoice = NiuQuickSetupChoice.WIFI_DIRECT_P2P), NiuQuickSetupLinkStore.load(prefs, digest))
        assertTrue(NiuQuickSetupLinkStore.save(prefs, wifi))
        assertNull(NiuQuickSetupLinkStore.load(prefs, otherDigest))
        val raw = prefs.getString(NiuQuickSetupLinkStore.key(digest), null)!!
        assertFalse(raw.contains("AA:BB"))
        assertFalse(raw.contains("SN"))
        assertFalse(raw.contains("password"))
        assertEquals(listOf(NiuQuickSetupLinkStore.key(digest)), prefs.all.keys.toList())

        val ble = NiuQuickSetupLink(
            vehicleDigest = digest,
            kind = NiuQuickSetupConfigKind.BLUETOOTH,
            blePhotoModel = photoModel,
            bleDeviceDigest = digest,
            bleProtocol = 20,
        )
        assertTrue(NiuQuickSetupLinkStore.save(prefs, ble))
        assertEquals(ble, NiuQuickSetupLinkStore.load(prefs, digest))

        // Cross-vehicle device, invalid protocol, missing required fields, and mixed fields are rejected.
        assertFalse(NiuQuickSetupLinkStore.save(prefs, ble.copy(bleDeviceDigest = otherDigest)))
        assertFalse(NiuQuickSetupLinkStore.save(prefs, ble.copy(bleProtocol = 10)))
        assertFalse(NiuQuickSetupLinkStore.save(prefs, ble.copy(blePhotoModel = null)))
        assertFalse(NiuQuickSetupLinkStore.save(prefs, ble.copy(wifiModel = wifiModel)))
        assertFalse(NiuQuickSetupLinkStore.save(prefs, wifi.copy(wifiChoice = NiuQuickSetupChoice.BLE_IMAGE)))
        assertFalse(NiuQuickSetupLinkStore.save(prefs, wifi.copy(wifiCustomId = "not-a-uuid")))
        assertFalse(NiuQuickSetupLinkStore.save(prefs, wifi.copy(vehicleDigest = "raw-mac")))
        assertNull(
            NiuQuickSetupLinkStore.decode(
                """{"v":1,"vehicle":"$digest","kind":"WIFI","wifiCustomId":"not-a-uuid","wifiModel":"NIU_FX_PRO_2025","wifiChoice":"PHONE_HOTSPOT"}""",
            ),
        )
        NiuQuickSetupLinkStore.remove(prefs, digest)
        assertNull(NiuQuickSetupLinkStore.load(prefs, digest))
    }

    @Test
    fun matchReusesOnlyExistingConsistentConfigurations() {
        val custom = NiuCustomPreset(
            id = customId,
            name = "一键配置",
            model = wifiModel,
            settings = niuQuickSetupWifiSettings(
                wifiModel, NiuSettings.defaultFor(wifiModel), NiuQuickSetupChoice.PHONE_HOTSPOT,
            ),
        )
        val wifiLink = NiuQuickSetupLink(
            vehicleDigest = digest,
            kind = NiuQuickSetupConfigKind.WIFI,
            wifiCustomId = customId,
            wifiModel = wifiModel,
            wifiChoice = NiuQuickSetupChoice.PHONE_HOTSPOT,
        )
        val blankBle = emptyMap<NiuPhotoModel, NiuBleCustomPreset>()
        val noBle = emptyList<NiuBlePreset>()
        assertNull(
            niuQuickSetupResolveMatch(
                digest, wifiLink, null, emptyList(), blankBle, noBle,
                { null }, { null },
            ).takeIf { it is NiuQuickSetupMatch.Matched },
        )
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_MISSING),
            niuQuickSetupResolveMatch(digest, wifiLink, null, emptyList(), blankBle, noBle, { null }, { null }),
        )
        val conflict = custom.copy(model = InstrumentModel.NIU_NX_PRO_2025)
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT),
            niuQuickSetupResolveMatch(digest, wifiLink, null, listOf(conflict), blankBle, noBle, { null }, { null }),
        )
        assertEquals(
            NiuQuickSetupMatch.Matched(wifiLink),
            niuQuickSetupResolveMatch(digest, wifiLink, null, listOf(custom), blankBle, noBle, { null }, { null }),
        )
        // Stored links must match the actual saved mode, including dashboardCompatibility.
        val compatibleCustom = custom.copy(
            settings = niuQuickSetupWifiSettings(
                wifiModel, NiuSettings.defaultFor(wifiModel), NiuQuickSetupChoice.COMPATIBLE_WIFI,
            ),
        )
        val instrumentCustom = custom.copy(
            settings = niuQuickSetupWifiSettings(
                wifiModel, NiuSettings.defaultFor(wifiModel), NiuQuickSetupChoice.INSTRUMENT_WIFI,
            ),
        )
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT),
            niuQuickSetupResolveMatch(
                digest, wifiLink, null, listOf(compatibleCustom), blankBle, noBle,
                { null }, { null },
            ),
        )
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT),
            niuQuickSetupResolveMatch(
                digest, wifiLink, null, listOf(instrumentCustom), blankBle, noBle,
                { null }, { null },
            ),
        )
        val compatibleLink = wifiLink.copy(wifiChoice = NiuQuickSetupChoice.COMPATIBLE_WIFI)
        assertEquals(
            NiuQuickSetupMatch.Matched(compatibleLink),
            niuQuickSetupResolveMatch(
                digest, compatibleLink, null, listOf(compatibleCustom), blankBle, noBle,
                { null }, { null },
            ),
        )
        val instrumentLink = wifiLink.copy(wifiChoice = NiuQuickSetupChoice.INSTRUMENT_WIFI)
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT),
            niuQuickSetupResolveMatch(
                digest, instrumentLink, null, listOf(compatibleCustom), blankBle, noBle,
                { null }, { null },
            ),
        )
        assertEquals(
            NiuQuickSetupMatch.Matched(instrumentLink),
            niuQuickSetupResolveMatch(
                digest, instrumentLink, null, listOf(instrumentCustom), blankBle, noBle,
                { null }, { null },
            ),
        )
        val directCustom = custom.copy(
            settings = niuQuickSetupWifiSettings(
                wifiModel, NiuSettings.defaultFor(wifiModel), NiuQuickSetupChoice.WIFI_DIRECT_P2P,
            ),
        )
        val directLink = wifiLink.copy(wifiChoice = NiuQuickSetupChoice.WIFI_DIRECT_P2P)
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT),
            niuQuickSetupResolveMatch(
                digest, directLink, null, listOf(instrumentCustom), blankBle, noBle,
                { null }, { null },
            ),
        )
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT),
            niuQuickSetupResolveMatch(
                digest, instrumentLink, null, listOf(directCustom), blankBle, noBle,
                { null }, { null },
            ),
        )
        assertEquals(
            NiuQuickSetupMatch.Matched(directLink),
            niuQuickSetupResolveMatch(
                digest, directLink, null, listOf(directCustom), blankBle, noBle,
                { null }, { null },
            ),
        )
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.VEHICLE_UNKNOWN),
            niuQuickSetupResolveMatch(null, wifiLink, null, listOf(custom), blankBle, noBle, { null }, { null }),
        )
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT),
            niuQuickSetupResolveMatch(
                otherDigest, wifiLink, null, listOf(custom), blankBle, noBle,
                { null }, { null },
            ),
        )
        assertEquals(
            NiuQuickSetupMatch.None,
            niuQuickSetupResolveMatch(digest, null, null, listOf(custom), blankBle, noBle, { null }, { null }),
        )

        val bleCustom = NiuBleCustomPreset(photoModel, 20).withMode(20, NiuBleTransferMode.AUTO)!!
        val blePreset = NiuBlePreset(digest, "我的仪表")
        val bleLink = NiuQuickSetupLink(
            vehicleDigest = digest,
            kind = NiuQuickSetupConfigKind.BLUETOOTH,
            blePhotoModel = photoModel,
            bleDeviceDigest = digest,
            bleProtocol = 20,
        )
        val bleCustoms = mapOf(photoModel to bleCustom)
        val blePresets = listOf(blePreset)
        assertEquals(
            NiuQuickSetupMatch.Matched(bleLink),
            niuQuickSetupResolveMatch(
                digest, bleLink, null, emptyList(), bleCustoms, blePresets,
                { d -> if (d == digest) 20 else null }, { d -> if (d == digest) photoModel else null },
            ),
        )
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.PROTOCOL_MISSING),
            niuQuickSetupResolveMatch(
                digest, bleLink, null, emptyList(), bleCustoms, blePresets,
                { null }, { d -> if (d == digest) photoModel else null },
            ),
        )
        val staleCustom = mapOf(photoModel to NiuBleCustomPreset(photoModel, 21))
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.PROTOCOL_MISSING),
            niuQuickSetupResolveMatch(
                digest, bleLink, null, emptyList(), staleCustom, blePresets,
                { 20 }, { d -> if (d == digest) photoModel else null },
            ),
        )
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.CONFIG_CONFLICT),
            niuQuickSetupResolveMatch(
                digest, bleLink, null, emptyList(), bleCustoms, blePresets,
                { 20 }, { d -> if (d == digest) NiuPhotoModel.PLAY else null },
            ),
        )
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.DEVICE_MISMATCH),
            niuQuickSetupResolveMatch(
                digest, bleLink, null, emptyList(), bleCustoms, emptyList(),
                { 20 }, { d -> if (d == digest) photoModel else null },
            ),
        )

        // Existing exact binding works without a stored quick-setup link.
        val derived = bleLink
        assertEquals(
            NiuQuickSetupMatch.Matched(derived, derived = true),
            niuQuickSetupResolveMatch(
                digest, null, derived, emptyList(), bleCustoms, blePresets,
                { 20 }, { d -> if (d == digest) photoModel else null },
            ),
        )
        // Two different valid configurations are ambiguous and must not be guessed.
        assertEquals(
            NiuQuickSetupMatch.Invalid(NiuQuickSetupInvalidReason.MULTIPLE),
            niuQuickSetupResolveMatch(
                digest, wifiLink, derived, listOf(custom), bleCustoms, blePresets,
                { 20 }, { d -> if (d == digest) photoModel else null },
            ),
        )
        // Same BLE link stored and derived is still a single consistent match.
        assertEquals(
            NiuQuickSetupMatch.Matched(bleLink),
            niuQuickSetupResolveMatch(
                digest, bleLink, derived, emptyList(), bleCustoms, blePresets,
                { 20 }, { d -> if (d == digest) photoModel else null },
            ),
        )
    }

    @Test
    fun saveGuardRechecksVehicleLockDeviceAndProtocol() {
        assertEquals(
            NiuQuickSetupGuard.OK,
            niuQuickSetupSaveGuard(digest, digest, editable = true),
        )
        assertEquals(
            NiuQuickSetupGuard.VEHICLE_CHANGED,
            niuQuickSetupSaveGuard(digest, otherDigest, editable = true),
        )
        assertEquals(
            NiuQuickSetupGuard.VEHICLE_CHANGED,
            niuQuickSetupSaveGuard("bad", "bad", editable = true),
        )
        assertEquals(
            NiuQuickSetupGuard.LOCKED,
            niuQuickSetupSaveGuard(digest, digest, editable = false),
        )
        // Wi-Fi allows no selected device, but never a different vehicle's selected device.
        assertEquals(
            NiuQuickSetupGuard.OK,
            niuQuickSetupSaveGuard(
                digest, digest, editable = true,
                expectedDeviceDigest = digest, selectedDeviceDigest = null,
                allowUnselectedDevice = true,
            ),
        )
        assertEquals(
            NiuQuickSetupGuard.DEVICE_MISMATCH,
            niuQuickSetupSaveGuard(
                digest, digest, editable = true,
                expectedDeviceDigest = digest, selectedDeviceDigest = otherDigest,
                allowUnselectedDevice = true,
            ),
        )
        // BLE requires the exact device selected and an observed matching protocol.
        assertEquals(
            NiuQuickSetupGuard.DEVICE_MISMATCH,
            niuQuickSetupSaveGuard(
                digest, digest, editable = true,
                expectedDeviceDigest = digest, selectedDeviceDigest = null,
                allowUnselectedDevice = false,
                expectedProtocol = 20, observedProtocol = 20,
            ),
        )
        assertEquals(
            NiuQuickSetupGuard.OK,
            niuQuickSetupSaveGuard(
                digest, digest, editable = true,
                expectedDeviceDigest = digest, selectedDeviceDigest = digest,
                allowUnselectedDevice = false,
                expectedProtocol = 20, observedProtocol = 20,
            ),
        )
        assertEquals(
            NiuQuickSetupGuard.PROTOCOL_MISSING,
            niuQuickSetupSaveGuard(
                digest, digest, editable = true,
                expectedDeviceDigest = digest, selectedDeviceDigest = digest,
                allowUnselectedDevice = false,
                expectedProtocol = 20, observedProtocol = 21,
            ),
        )
        assertEquals(
            NiuQuickSetupGuard.PROTOCOL_MISSING,
            niuQuickSetupSaveGuard(
                digest, digest, editable = true,
                expectedDeviceDigest = digest, selectedDeviceDigest = digest,
                allowUnselectedDevice = false,
                expectedProtocol = 10, observedProtocol = 10,
            ),
        )
    }

    @Test
    fun quickSetupStringsAndTemplatesHaveEnglishTranslations() {
        Locale.setDefault(Locale.US)
        assertEquals("Quick Setup", NiuLoc.tr("一键配置"))
        assertEquals(
            "Finish setup in four steps and automatically match this vehicle's existing configuration",
            NiuLoc.tr("四步完成首次配置，自动匹配本车已有配置"),
        )
        assertEquals("Compatible Wi-Fi (Bluetooth wake)", NiuLoc.tr("兼容 Wi-Fi（蓝牙唤醒）"))
        assertEquals("Phone hotspot", NiuLoc.tr("手机热点"))
        assertEquals("Dashboard Wi-Fi (always-on hotspot)", NiuLoc.tr("仪表 Wi-Fi（常亮热点）"))
        assertEquals("Wi-Fi Direct (direct)", NiuLoc.tr("Wi-Fi Direct（直连）"))
        assertEquals("Bluetooth image projection", NiuLoc.tr("蓝牙图片投屏"))
        assertEquals(
            "NIU Link+ XXXXXX appears only when projecting (Bluetooth wake)",
            NiuLoc.tr("投屏时才出现 NIU Link+ XXXXXX（蓝牙唤醒）"),
        )
        assertEquals(
            "Dashboard joins the phone hotspot when projecting",
            NiuLoc.tr("投屏时仪表连接手机热点"),
        )
        assertEquals(
            "NIU Link+ XXXXXX visible at power-on (phone connects directly)",
            NiuLoc.tr("上电可见 NIU Link+ XXXXXX（手机直连）"),
        )
        assertEquals(
            "DIRECT-NIU-XXXXXX visible at power-on (phone connects directly)",
            NiuLoc.tr("上电可见 DIRECT-NIU-XXXXXX（手机直连）"),
        )
        assertEquals(
            "No Wi-Fi projection; Bluetooth only",
            NiuLoc.tr("无 Wi-Fi 投屏，仅用蓝牙"),
        )
        assertEquals("Recommended", NiuLoc.tr("推荐"))
        assertEquals("Step 2/4 · Mode", NiuLoc.template("第 {1}/4 步 · {2}", 2, NiuLoc.tr("确认方式")))
        assertEquals(
            "Manual selection takes priority; recommendations are hints only and are never selected automatically.",
            NiuLoc.tr("手动选择优先；推荐仅作提示，不会自动选中。"),
        )
        assertEquals(
            "If NIU Link+ XXXXXX appears only when projecting, choose Compatible Wi-Fi instead.",
            NiuLoc.tr("若投屏时才搜到 NIU Link+ XXXXXX，请改选兼容 Wi-Fi。"),
        )
        assertEquals("Step 2 · Who connects to whom?", NiuLoc.tr("第 2 步 · 投屏时，谁连接谁？"))
        assertEquals("Quick Setup · My Model", NiuLoc.template("一键配置 · {1}", "My Model"))
        assertEquals(
            "Will be saved as Compatible Wi-Fi (Bluetooth wake) · defaults 800×336 · 60 FPS · 6 Mbps",
            NiuLoc.template(
                "将保存为{1} · 默认 {2}×{3} · {4} FPS · {5} Mbps",
                NiuLoc.tr("兼容 Wi-Fi（蓝牙唤醒）"), 800, 336, 60, 6,
            ),
        )
        assertEquals("Stop projection or disconnect before editing", NiuLoc.tr("请先停止投屏或连接再编辑"))
        assertEquals("Confirm current vehicle and continue", NiuLoc.tr("确认当前车辆，继续"))
        assertEquals("Current vehicle confirmed", NiuLoc.tr("已确认当前车辆"))
        assertEquals(
            "Confirming the current vehicle will apply this vehicle's single valid link directly; entering this page never modifies the configuration automatically.",
            NiuLoc.tr("确认当前车辆后会直接套用本车唯一有效关联，不会在进入页面时自动修改。"),
        )
        assertEquals(
            "Saved as Compatible Wi-Fi (Bluetooth wake); uses the existing compatible connection flow.",
            NiuLoc.tr("已保存为兼容 Wi-Fi（蓝牙唤醒）；沿用现有兼容连接流程。"),
        )
        assertEquals(
            "Saved on Android as a phone hotspot; the existing system confirms the actual connection.",
            NiuLoc.tr("Android 已保存为手机热点；实际连接由现有系统确认。"),
        )
        assertEquals(
            "Saved as standard Dashboard Wi-Fi; Bluetooth is not required first.",
            NiuLoc.tr("已保存为普通仪表 Wi-Fi；无需先连接蓝牙。"),
        )
        assertEquals("Bluetooth not required", NiuLoc.tr("无需蓝牙"))
        assertEquals(
            "Compatible Wi-Fi (Bluetooth wake) · uses existing compatible flow and default parameters",
            NiuLoc.tr("兼容 Wi-Fi（蓝牙唤醒）· 沿用现有兼容流程与默认参数"),
        )
        assertEquals(
            "Standard Dashboard Wi-Fi · uses this model's default parameters with no Bluetooth prerequisite",
            NiuLoc.tr("普通仪表 Wi-Fi · 沿用该车型默认参数，无蓝牙前置"),
        )
        assertEquals(
            "Saved as Wi-Fi Direct (P2P); uses the existing direct scan and system confirmation.",
            NiuLoc.tr("已保存为 Wi-Fi Direct（P2P）；沿用现有直连扫描与系统确认。"),
        )
        assertEquals(
            "Wi-Fi Direct (P2P) · uses existing direct scan and default parameters",
            NiuLoc.tr("Wi-Fi Direct（P2P）· 沿用现有直连扫描与默认参数"),
        )
        assertEquals("Open Wi-Fi Direct settings", NiuLoc.tr("打开 Wi-Fi Direct 设置"))
        assertEquals("Scan nearby Wi-Fi Direct dashboards", NiuLoc.tr("扫描附近 Wi-Fi Direct 仪表"))
        assertEquals("Direct dashboard", NiuLoc.tr("直连仪表"))
        assertTrue(
            NiuLoc.tr("小牛 App 有 Wi-Fi 投屏；上电已出现 DIRECT-NIU-XXXXXX；手机 → 仪表")
                .contains("DIRECT-NIU-XXXXXX"),
        )
        assertEquals("Open Bluetooth Management", NiuLoc.tr("打开蓝牙管理"))
        assertEquals("Open real Bluetooth connection", NiuLoc.tr("打开真实蓝牙连接"))
        assertEquals("Save and apply", NiuLoc.tr("保存并应用"))
        assertEquals("Saved and applied", NiuLoc.tr("已保存并应用"))
        assertEquals("Back to change mode", NiuLoc.tr("返回改选"))
        assertEquals("Vehicle Presets → Custom model", NiuLoc.tr("车型预设 → 自定义车型"))
        assertTrue(niuQuickSetupWifiModeNote(NiuQuickSetupChoice.COMPATIBLE_WIFI).startsWith("已保存为兼容 Wi-Fi"))
        assertTrue(niuQuickSetupWifiModeNote(NiuQuickSetupChoice.PHONE_HOTSPOT).contains("手机热点"))
        assertTrue(niuQuickSetupWifiModeNote(NiuQuickSetupChoice.INSTRUMENT_WIFI).contains("无需先连接蓝牙"))
        assertTrue(niuQuickSetupWifiModeNote(NiuQuickSetupChoice.WIFI_DIRECT_P2P).contains("Wi-Fi Direct（P2P）"))
        assertTrue(niuQuickSetupWifiModeNote(NiuQuickSetupChoice.BLE_IMAGE).contains("半屏不是必要条件"))
        assertTrue(niuQuickSetupWifiStrategySummary(NiuQuickSetupChoice.INSTRUMENT_WIFI).contains("无蓝牙前置"))
        assertTrue(niuQuickSetupWifiStrategySummary(NiuQuickSetupChoice.WIFI_DIRECT_P2P).contains("直连扫描"))
        assertEquals("Auto", NiuLoc.tr("自动"))
        assertEquals("Bluetooth 20 · Auto", NiuLoc.template("蓝牙 {1} · {2}", 20, NiuLoc.tr("自动")))
        assertTrue(
            NiuLoc.tr("蓝牙图片投屏：自动策略（沿用现有兼容参数，保留真实协商）；半屏不是必要条件。")
                .startsWith("Bluetooth image projection: Auto strategy"),
        )
        assertTrue(
            NiuLoc.tr("看安卓「车辆 WiFi」里是否显示「默认配置 / 手机热点」。")
                .startsWith("Check Android Vehicle WiFi"),
        )
        assertTrue(
            NiuLoc.tr("发现本车关联但不可直接复用：{1}。不会猜测套用，确认车辆后可重新选择方式。")
                .startsWith("Found a link for this vehicle"),
        )
        assertEquals("Re-confirm Bluetooth version", NiuLoc.tr("重新确认蓝牙版本"))
        assertEquals(
            "Bluetooth version does not match the live dashboard",
            NiuLoc.tr("蓝牙版本与实测不一致"),
        )
        assertEquals(
            "The selected version is Bluetooth 20, while this dashboard reports Bluetooth 21.",
            NiuLoc.template("当前选择的是蓝牙 {1}，本车仪表实测为蓝牙 {2}。", 20, 21),
        )
        assertEquals("Keep current choice", NiuLoc.tr("保持当前选项"))
        assertEquals(
            "Switch to Bluetooth 21 · Auto",
            NiuLoc.template("切换到蓝牙 {1} · 自动", 21),
        )
        assertEquals(
            "Switched to Bluetooth 21 · Auto; projection will continue.",
            NiuLoc.template("已切换到蓝牙 {1} · 自动，将继续本次投屏。", 21),
        )
        assertEquals(
            "Automatically switched to Standard · 系统写入失败",
            NiuLoc.template("已自动切换到{1} · {2}", NiuLoc.tr("标准"), "系统写入失败"),
        )
    }
}
