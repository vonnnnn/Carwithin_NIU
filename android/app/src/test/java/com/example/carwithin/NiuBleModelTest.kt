package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuBleModelTest {
    @Test fun dashboardProtocolDefaultsRespectObservedServices() {
        for (model in listOf(InstrumentModel.NIU_NX_PRO_2025, InstrumentModel.NIU_FX_PRO_2025,
                             InstrumentModel.NIU_NXT_MASTER_2025)) {
            assertEquals(21, niuDashboardBlePreference(model, null))
            assertEquals(20, niuDashboardBlePreference(model, 20))
            assertEquals(21, niuDashboardBlePreference(model, 21))
        }
        assertNull(niuDashboardBlePreference(InstrumentModel.NIU_FXT_ULTRA_2025, null))
        assertNull(niuDashboardBlePreference(InstrumentModel.NIU_NXT_HYPER, null))
    }

    @Test fun linkNamesAreRankedWithoutMatchingOtherBrands() {
        listOf("NIU Link 9913", " nIu   link+ 12 ", "NIU-Link", "NIU_LINK123").forEach {
            assertTrue(niuIsLinkName(it))
        }
        listOf(null, "NIU", "other NIU Link", "NIU Linker", "midea").forEach {
            assertFalse(niuIsLinkName(it))
        }
    }

    @Test fun presetConflictNeverGuessesVehicleFromLinkNameOrRssi() {
        val vehicleA = niuBleDeviceDigest("AA:BB:CC:DD:EE:01")
        val vehicleB = niuBleDeviceDigest("AA:BB:CC:DD:EE:02")
        assertNull(niuBlePresetConflictMessage(null, vehicleA))
        assertNull(niuBlePresetConflictMessage(vehicleA, vehicleA))
        // Missing credentials or another vehicle's preset must not auto-connect.
        assertTrue(niuBlePresetConflictMessage(vehicleA, null)!!.contains("无法核实"))
        val mismatch = niuBlePresetConflictMessage(vehicleB, vehicleA)!!
        assertTrue(mismatch.contains("不一致"))
        assertTrue(mismatch.contains("不会自动连接"))
        // Even NIU Link names and stronger RSSI are irrelevant to identity conflict.
        val devices = listOf(
            NiuBleDevice("AA:BB:CC:DD:EE:01", "NIU Link 1111", -90),
            NiuBleDevice("AA:BB:CC:DD:EE:02", "NIU Link+ 2222", -35),
        )
        val matched = devices.firstOrNull { niuBleDeviceDigest(it.address) == vehicleA }!!
        assertEquals("AA:BB:CC:DD:EE:01", matched.address)
        assertTrue(niuBlePresetConflictMessage(vehicleB, vehicleA) != null)
    }

    @Test fun observedAttMtuAndTaskMtuStaySeparateAcrossProtocolBoundaries() {
        assertEquals(512, NiuBleAttMtuCap)
        assertEquals(501, niuBlePayloadBudget(512, 20))
        assertEquals(501, niuBlePayloadBudget(513, 20))
        assertEquals(501, niuBlePayloadBudget(517, 10))
        assertEquals(494, niuBlePayloadBudget(512, 21))
        assertEquals(494, niuBlePayloadBudget(517, 21))
        assertEquals(12, niuBlePayloadBudget(23, 10))
        assertEquals(8, niuBlePayloadBudget(23, 21))
        // Task-layer mtu_size uses different 16/20 deductions and is never the ATT source.
        assertEquals(496, niuBleTaskPayloadBudget(512, 20))
        assertEquals(492, niuBleTaskPayloadBudget(512, 21))
        assertEquals(231, niuBleTaskPayloadBudget(247, 20))
        assertEquals(227, niuBleTaskPayloadBudget(247, 21))
        assertEquals(236, niuBlePayloadBudget(247, 20))
        assertEquals(229, niuBlePayloadBudget(247, 21))
        assertTrue(niuBleTaskPayloadBudget(512, 20) != niuBlePayloadBudget(512, 20))
        assertTrue(niuBleTaskPayloadBudget(512, 21) != niuBlePayloadBudget(512, 21))
        // The settings preview uses the task-source formula; runtime Android ATT source stays separate.
        assertEquals(231, NiuBleSettings(mtu = 247, protocolVersion = 20,
            imageProfile = NiuBleImageProfile.ADAPTIVE_NAVIGATION).effectivePayloadBudget(null))
        assertEquals(236, niuBlePayloadBudget(247, 20))
    }

    @Test fun lateLinkDisplacesOnlyAnOrdinaryDeviceInPresetMode() {
        val ordinary = NiuBleDevice("01", null, -45)
        val saved = NiuBleDevice("02", "saved", -50)
        val link = NiuBleDevice("03", "NIU Link 9913", -85)
        val preferred = niuBleDeviceDigest(saved.address)
        val devices = listOf(ordinary, saved)
        assertSame(devices, niuBleMergeDevice(devices, link, 2, preferred))
        val merged = niuBleMergeDevice(devices, link, 2, preferred, preferLink = true)
        assertEquals(listOf(saved, link), merged)
        assertSame(merged, niuBleMergeDevice(merged, link.copy(name = "cached"), 2, preferred, true))
        assertSame(merged, niuBleMergeDevice(merged, link.copy(address = "04"), 2, preferred, true))
    }

    @Test fun savedDeviceCanArriveAfterTheDisplayLimit() {
        val other = NiuBleDevice("AA:BB:CC:DD:EE:01", "Same name", -52)
        val saved = other.copy(address = "AA:BB:CC:DD:EE:02")
        val preferred = niuBleDeviceDigest(saved.address)
        assertEquals(listOf(saved), niuBleMergeDevice(listOf(other), saved, 1, preferred))
        assertEquals(listOf(saved), niuBleMergeDevice(listOf(saved), other, 1, preferred))
    }

    @Test fun unnamedDevicesGetAStableFallback() {
        assertEquals("未命名设备", niuBleDisplayName(null))
        assertEquals("未命名设备", niuBleDisplayName(""))
        assertEquals("未命名设备", niuBleDisplayName("   "))
        assertEquals("NIU Link+", niuBleDisplayName("  NIU Link+  "))
    }

    @Test fun shortIdKeepsOnlyTheDistinguishingTail() {
        assertEquals("…EEFF", niuBleShortId("AA:BB:CC:DD:EE:FF"))
        assertEquals("…EEFF", niuBleShortId("aa-bb-cc-dd-ee-ff"))
        assertEquals("1234", niuBleShortId("1234"))
        assertEquals("----", niuBleShortId(""))
    }

    @Test fun duplicateScanResultsReplaceRssiInPlaceAndKeepKnownName() {
        val first = NiuBleDevice("AA:BB:CC:DD:EE:01", "NIU Link+", -80)
        val second = NiuBleDevice("AA:BB:CC:DD:EE:02", null, -70)
        val devices = listOf(first, second)
        val merged = niuBleMergeDevice(
            devices,
            NiuBleDevice("aa:bb:cc:dd:ee:01", null, -55),
        )
        assertEquals(2, merged.size)
        assertEquals(first.address, merged[0].address)
        assertEquals("NIU Link+", merged[0].name)
        assertEquals(-55, merged[0].rssi)
        assertSame(second, merged[1])
    }

    @Test fun identicalDuplicateDoesNotReallocateTheList() {
        val device = NiuBleDevice("AA:BB:CC:DD:EE:01", "NIU", -60)
        val devices = listOf(device)
        assertSame(devices, niuBleMergeDevice(devices, device.copy()))
    }

    @Test fun listIsCappedAfterDeduplication() {
        val devices = listOf(
            NiuBleDevice("AA:BB:CC:DD:EE:01", "A", -40),
            NiuBleDevice("AA:BB:CC:DD:EE:02", "B", -50),
        )
        val capped = niuBleMergeDevice(
            devices,
            NiuBleDevice("AA:BB:CC:DD:EE:03", "C", -60),
            max = 2,
        )
        assertSame(devices, capped)
        val updated = niuBleMergeDevice(
            capped,
            NiuBleDevice("AA:BB:CC:DD:EE:02", "B", -45),
            max = 2,
        )
        assertEquals(2, updated.size)
        assertEquals(-45, updated[1].rssi)
    }

    @Test fun blankAddressesAreIgnored() {
        val devices = listOf(NiuBleDevice("AA:BB:CC:DD:EE:01", "A", -40))
        assertSame(devices, niuBleMergeDevice(devices, NiuBleDevice("  ", "B", -50)))
        assertSame(devices, niuBleMergeDevice(devices, NiuBleDevice("AA:BB:CC:DD:EE:02", "B", -50), max = 0))
    }

    @Test fun oldGenerationCallbacksBecomeStaleAfterCancelOrReconnect() {
        val generation = NiuBleGeneration()
        val first = generation.next()
        assertTrue(generation.isCurrent(first))
        val second = generation.next()
        assertFalse(generation.isCurrent(first))
        assertTrue(generation.isCurrent(second))
        generation.invalidate()
        assertFalse(generation.isCurrent(second))
    }

    @Test fun bluetoothPresetVehicleNameFollowsWifiModelWhenWifiOutputSelected() {
        val wifiTitle = "小牛 NX Pro 2025 5 寸（实验）"
        val bleCustom = "小牛 NX 风速 Plus 2026 4.3 寸 自定义"
        val bleTitle = "小牛 NX 风速 2026 4.3 寸"
        assertEquals(wifiTitle, niuBlePresetVehicleName(
            usesNiuWiFi = true, needsNiuModelSelection = false,
            wifiModelTitle = wifiTitle, wifiCustomName = null,
            bleCustomName = bleCustom, bleBaseTitle = bleTitle))
        assertEquals("我的 NX Pro 配置", niuBlePresetVehicleName(
            usesNiuWiFi = true, needsNiuModelSelection = false,
            wifiModelTitle = wifiTitle, wifiCustomName = "我的 NX Pro 配置",
            bleCustomName = bleCustom, bleBaseTitle = bleTitle))
        assertEquals("未选择", niuBlePresetVehicleName(
            usesNiuWiFi = true, needsNiuModelSelection = true,
            wifiModelTitle = wifiTitle, wifiCustomName = "我的 NX Pro 配置",
            bleCustomName = null, bleBaseTitle = bleTitle))
        // Bluetooth photo output keeps its own model/custom name.
        assertEquals(bleCustom, niuBlePresetVehicleName(
            usesNiuWiFi = false, needsNiuModelSelection = false,
            wifiModelTitle = wifiTitle, wifiCustomName = null,
            bleCustomName = bleCustom, bleBaseTitle = bleTitle))
        assertEquals(bleTitle, niuBlePresetVehicleName(
            usesNiuWiFi = false, needsNiuModelSelection = true,
            wifiModelTitle = wifiTitle, wifiCustomName = "我的 NX Pro 配置",
            bleCustomName = null, bleBaseTitle = bleTitle))
        // Translation applies only to app-authored titles, never to user custom names.
        assertEquals("NIU NX Pro 2025 5-inch (Experimental)", niuBlePresetVehicleName(
            usesNiuWiFi = true, needsNiuModelSelection = false,
            wifiModelTitle = wifiTitle, wifiCustomName = null,
            bleCustomName = bleCustom, bleBaseTitle = bleTitle) {
            if (it == wifiTitle) "NIU NX Pro 2025 5-inch (Experimental)" else it
        })
        assertEquals("我的 NX Pro 配置", niuBlePresetVehicleName(
            usesNiuWiFi = true, needsNiuModelSelection = false,
            wifiModelTitle = wifiTitle, wifiCustomName = "我的 NX Pro 配置",
            bleCustomName = bleCustom, bleBaseTitle = bleTitle) { "translated" })
        assertEquals("Unselected", niuBlePresetVehicleName(
            usesNiuWiFi = true, needsNiuModelSelection = true,
            wifiModelTitle = wifiTitle, wifiCustomName = null,
            bleCustomName = bleCustom, bleBaseTitle = bleTitle) {
            if (it == "未选择") "Unselected" else it
        })
    }
}
