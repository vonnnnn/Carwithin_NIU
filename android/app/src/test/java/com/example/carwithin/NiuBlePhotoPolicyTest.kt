package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test

class NiuBlePhotoPolicyTest {
    private val binding = NiuLiveConnectionContext("01:02:03:04:05:06", 1L, 20)

    @Test fun explicitFlagsAndPeerMatch() {
        val vehicle = NiuKqiCredentials(binding.peer, "test")
        assertNull(NiuBlePhotoPolicy.blocked(vehicle, binding))
        assertNull(NiuBlePhotoPolicy.blocked(vehicle.copy(projectionFeatures =
            mapOf("bluetooth_pic_navigation" to true, "wifi_navigation" to true)), binding))
        assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, NiuBlePhotoPolicy.blocked(null, binding))
        assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, NiuBlePhotoPolicy.blocked(vehicle, binding.copy(protocolVersion = 21)))
        assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, NiuBlePhotoPolicy.blocked(vehicle, binding.copy(peer = "12:23:34:45:56:67")))
    }

    @Test fun wifiSetupRemainsIndependentOfPhotoDenial() {
        for (version in listOf(20, 21)) for (network in listOf(false, true)) {
            val vehicle = NiuKqiCredentials(binding.peer, "test", protocolVersion = version,
                projectionFeatures = mapOf("wifi_navigation" to true, "sup_conf_network" to network,
                    "bluetooth_pic_navigation" to false))
            assertTrue(niuPhoneHotspotCapable(false, version, vehicle, true))
            assertEquals(NiuBlePhotoPolicy.UNSUPPORTED,
                NiuBlePhotoPolicy.blocked(vehicle, binding.copy(protocolVersion = version)))
        }
    }

    @Test fun historyUsesVehiclePeerAndProtocolAndExpires() {
        val p = NiuBlePhotoPolicy
        val key = p.key(binding, "a")
        assertFalse(key.contains(binding.peer))
        assertEquals(key, p.key(binding.copy(generation = 5), "a"))
        assertNotEquals(key, p.key(binding.copy(protocolVersion = 21), "a"))
        assertNotEquals(key, p.key(binding.copy(peer = "00:11:22:33:44:55"), "a"))
        assertNotEquals(key, p.key(binding, "b"))
        assertFalse(p.recent(0, 1234))
        assertFalse(p.recent(1240, 1234))
        assertFalse(p.recent(10, 10 + 30L * 86400000))
        assertTrue(p.recent(10, 12))
    }

    @Test fun gattUsesOnlyPublicFamiliesAndDiscoveredCharacteristics() {
        for (family in niuBleProtocolServices) {
            val unknown = NiuBleCharacteristic(binding.peer, 2)
            val text = NiuBlePhotoPolicy.gatt(listOf(NiuBleService(family.serviceUuid, listOf(
                NiuBleCharacteristic(family.characteristicUuids.first(), 16), unknown)))).single()
            assertTrue(text.contains("8EC94E31"))
            assertFalse(text.contains("8EC94E32"))
            assertTrue(text.contains(family.serviceUuid.takeLast(4).uppercase()))
            assertFalse(text.contains(binding.peer))
        }
    }
}
