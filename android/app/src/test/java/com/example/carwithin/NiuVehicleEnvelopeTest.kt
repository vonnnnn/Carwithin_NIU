package com.example.carwithin

import javax.crypto.KeyGenerator
import org.junit.Assert.*
import org.junit.Test

class NiuVehicleEnvelopeTest {
    @Test fun switcherRequiresTwoDistinctVehiclesAndAnExactCurrentSerial() {
        val a = NiuKqiBoundVehicle("FIRST1234", "同名", "U MAX")
        val b = a.copy(sn = "OTHER1234")
        assertEquals(a.selectionLabel, b.selectionLabel)
        assertTrue(niuSwitchableVehicles(listOf(a), a.sn).isEmpty())
        assertTrue(niuSwitchableVehicles(listOf(a, a), a.sn).isEmpty())
        assertTrue(niuSwitchableVehicles(listOf(a, b), "1234").isEmpty())
        assertEquals(listOf(a, b), niuSwitchableVehicles(listOf(a, b, a), b.sn))
    }

    @Test fun vehicleListRetryIsBoundedAndDoesNotExposeRawErrors() {
        kotlinx.coroutines.runBlocking {
            var calls = 0
            val result = NiuKqiCloud.readVehicleList {
                if (++calls == 1) throw java.net.SocketTimeoutException()
                emptyList()
            }
            assertEquals(2, calls)
            assertTrue(result.isEmpty())
            calls = 0
            val outage = runCatching {
                NiuKqiCloud.readVehicleList { calls++; throw java.net.UnknownHostException("private-data") }
            }.exceptionOrNull()!!
            assertEquals(2, calls)
            assertFalse(NiuKqiCloud.listFailureMessage(outage).contains("private-data"))
            calls = 0
            val refusal = runCatching {
                NiuKqiCloud.readVehicleList { calls++; throw NiuKqiCloudError("private-data") }
            }.exceptionOrNull()!!
            assertEquals(1, calls)
            assertFalse(NiuKqiCloud.listFailureMessage(refusal).contains("private-data"))
            val hint = "账户已登录，但未能读取车辆列表。请在小牛 APP 中重新登录账号然后回到 Carwithin 重新登录账号尝试，或检查网络后重试。"
            assertEquals(hint, NiuKqiCloud.listFailureMessage(refusal))
            assertEquals(hint, NiuKqiCloud.listFailureMessage(IllegalStateException()))
        }
    }

    private val value = NiuKqiCredentials("00:11:22:33:44:55", "synthetic-only", "sample",
        null, "试验车辆", 20)
    private fun key() = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()

    @Test fun protocol21AndCanTableSurviveCredentialStorageIndependently() {
        val response = org.json.JSONObject("""{"bus_protocol_type":1,"protocolVersion":"21"}""")
        val flags = NiuKqiCloud.projectionFeatures(response)
        assertEquals(21, NiuKqiCloud.bleVersion(response))
        assertEquals(true, flags[NiuKqiCloud.CAN_BUS])
        val vehicle = value.copy(protocolVersion = 21, projectionFeatures = flags)
        val k = key()
        assertEquals(vehicle, NiuVehicleEnvelope.open(NiuVehicleEnvelope.seal(vehicle, k), k))
        assertEquals(20, NiuKqiCloud.bleVersion(org.json.JSONObject("""{"bus_protocol_type":2}""")))
        assertEquals(21, NiuKqiCloud.bleVersion(org.json.JSONObject("""{"bus_protocol_type":21}""")))
    }

    @Test fun projectionFeaturesAreExplicitOptionalAndBoundToSavedVehicle() {
        val response = org.json.JSONObject("""{"features":[
            {"featureName":"wifi_navigation","isSupport":true},
            {"feature_name":"bluetooth_pic_navigation","is_support":0},
            {"featureName":"sup_conf_network","isSupport":1},
            {"featureName":"p2p_navigation","isSupport":true},
            {"featureName":"p2p_navigation","isSupport":false},
            {"featureName":"bluetooth_navigation","isSupport":"maybe"},
            {"featureName":"unrelated","isSupport":true}
        ]}""")
        val flags = NiuKqiCloud.projectionFeatures(response)
        assertEquals(mapOf("wifi_navigation" to true, "bluetooth_pic_navigation" to false,
            "sup_conf_network" to true), flags)
        val k = key()
        for (entry in listOf(value, value.copy(vehicleLabel = "Test"), value.copy(vehicleLabel = "Test", projectionFeatures = flags))) {
            assertEquals(entry, NiuVehicleEnvelope.open(NiuVehicleEnvelope.seal(entry, k), k))
        }
        assertTrue(NiuKqiCloud.projectionFeatures(org.json.JSONObject()).isEmpty())
    }

    @Test fun numericFeaturesAndPanelSize() {
        val info = org.json.JSONObject("""{"features":[{"featureType":16,"isSupport":true},
            {"feature_type":"17","is_support":1},{"featureType":52,"isSupport":false}],
            "featureDic":{"17":{"isSupport":0},"18":{"isSupport":1},"54":{"isSupport":true}}}""")
        val flags = NiuKqiCloud.projectionFeatures(info)
        assertEquals(mapOf("cast_navigation" to true, "bluetooth_pic_navigation" to true,
            "sup_conf_network" to false, "p2p_navigation" to true), flags)
        assertEquals("800×480", NiuKqiCloud.screenSize("800x480"))
        assertNull(NiuKqiCloud.screenSize("invalid"))
        val k = key()
        for (entry in listOf(value.copy(panelSize = "800×480"),
            value.copy(panelSize = "480×272", projectionFeatures = flags))) {
            assertEquals(entry, NiuVehicleEnvelope.open(NiuVehicleEnvelope.seal(entry, k), k))
        }
    }

    @Test fun dashboardBleNamedFlagIsStoredCompatibleAndConflictsStayUnknown() {
        val response = org.json.JSONObject("""{"features":[
            {"featureName":"dashboard_ble","isSupport":true},
            {"featureName":"wifi_navigation","isSupport":1}
        ]}""")
        val flags = NiuKqiCloud.projectionFeatures(response)
        assertEquals(mapOf("dashboard_ble" to true, "wifi_navigation" to true), flags)
        assertEquals("仪表蓝牙：车辆声明支持", niuVehicleDashboardBleLabel(flags))
        assertEquals("仪表蓝牙：车辆声明不支持",
            niuVehicleDashboardBleLabel(mapOf("dashboard_ble" to false)))

        val conflict = NiuKqiCloud.projectionFeatures(org.json.JSONObject("""{"features":[
            {"featureName":"dashboard_ble","isSupport":true},
            {"featureName":"dashboard_ble","isSupport":false}
        ]}"""))
        assertFalse(conflict.containsKey("dashboard_ble"))
        assertEquals("仪表蓝牙：未声明（未知）", niuVehicleDashboardBleLabel(conflict))
        // Numeric type or unrelated names never invent dashboard_ble.
        val numeric = NiuKqiCloud.projectionFeatures(org.json.JSONObject("""{"features":[
            {"featureType":99,"isSupport":true},{"featureName":"dashboard","isSupport":true}
        ]}"""))
        assertTrue(numeric.isEmpty())
        assertEquals("仪表蓝牙：未声明（未知）", niuVehicleDashboardBleLabel(numeric))

        val k = key()
        val stored = value.copy(projectionFeatures = flags)
        assertEquals(stored, NiuVehicleEnvelope.open(NiuVehicleEnvelope.seal(stored, k), k))
        // Old stored records without any new field still open and report unknown.
        assertEquals(value, NiuVehicleEnvelope.open(NiuVehicleEnvelope.seal(value, k), k))
        assertEquals("仪表蓝牙：未声明（未知）", niuVehicleDashboardBleLabel(value.projectionFeatures))
    }

    @Test fun featureDicUnknownIdsAcceptOnlyExplicitDashboardBleAndKeepConflictsUnknown() {
        val dict = NiuKqiCloud.projectionFeatures(org.json.JSONObject("""{"featureDic":{
            "17":{"isSupport":true},
            "999":{"featureName":"dashboard_ble","isSupport":true},
            "998":{"feature_name":"wifi_navigation","isSupport":true},
            "997":{"featureType":16,"isSupport":true}
        }}"""))
        assertEquals(mapOf("wifi_navigation" to true, "dashboard_ble" to true), dict)
        assertEquals("仪表蓝牙：车辆声明支持", niuVehicleDashboardBleLabel(dict))

        val falseDict = NiuKqiCloud.projectionFeatures(org.json.JSONObject("""{"featureDic":{
            "999":{"featureName":"dashboard_ble","isSupport":0}
        }}"""))
        assertEquals(mapOf("dashboard_ble" to false), falseDict)
        assertEquals("仪表蓝牙：车辆声明不支持", niuVehicleDashboardBleLabel(falseDict))

        val conflict = NiuKqiCloud.projectionFeatures(org.json.JSONObject("""{
            "features":[{"featureName":"dashboard_ble","isSupport":true}],
            "featureDic":{"999":{"featureName":"dashboard_ble","isSupport":false}}
        }"""))
        assertFalse(conflict.containsKey("dashboard_ble"))
        assertEquals("仪表蓝牙：未声明（未知）", niuVehicleDashboardBleLabel(conflict))
    }

    @Test fun domesticVehiclesUseSerialAndModelFromItems() {
        val cars = NiuKqiCloud.parseBoundVehicles(org.json.JSONObject("""{"data":{"items":[
            {"sn_id":" TEST0001 ","scooter_name":"A","sku_name":"NX","product_type":"B"},
            {"sn_id":"TEST0002","sku_name":"","product_type":"NXT"},{"sn":"TEST0001"}
        ]}}"""))
        assertEquals(listOf("TEST0001", "TEST0002"), cars.map { it.sn })
        assertEquals("A · NX · SN …0001", cars.first().selectionLabel)
        assertEquals("NXT", cars.last().model)
    }

    @Test fun vehicleListSupportsDirectAndNestedArrays() {
        fun parse(json: String) = NiuKqiCloud.parseBoundVehicles(org.json.JSONObject(json))
        val cars = parse("""{"data":[{"sn":" TEST0001 ","name":"A","skuName":"NX"},{"sn":"TEST0002","model":"NXT"},{"sn":"TEST0001"}]}""")
        assertEquals(listOf("TEST0001", "TEST0002"), cars.map { it.sn })
        assertEquals("A · NX · SN …0001", cars.first().selectionLabel)
        assertEquals("NXT", cars.last().model)
        assertEquals(1, parse("""{"data":{"list":[{"sn":"TEST0001"}]}}""").size)
        assertTrue(parse("""{"data":[]}""").isEmpty())
        assertTrue(runCatching { parse("""{"data":[{"sn":null}]}""") }.isFailure)
    }

    @Test fun savedSummaryKeepsModelAndMaskedSerialTogetherWithoutChangingPicker() {
        val vehicle = NiuKqiBoundVehicle("TEST1234", "U MAX", "U MAX 动力版 哑光珍珠白")
        assertEquals("U MAX · U MAX 动力版 哑光珍珠白 · SN …1234", vehicle.selectionLabel)
        assertEquals("U MAX\nU MAX 动力版 哑光珍珠白 · SN …1234", niuSavedVehicleSummary(vehicle.selectionLabel))
        assertEquals("通勤\nNX · 蓝 · SN …****", niuSavedVehicleSummary("通勤 · NX · 蓝 · SN …****"))
        assertEquals("通勤\nSN …0001", niuSavedVehicleSummary("通勤 · SN …0001"))
        assertEquals("NIU Link · AB12", niuSavedVehicleSummary("NIU Link · AB12"))
    }

    @Test fun restoresOnlyWithOriginalKey() {
        val key = key()
        val bytes = NiuVehicleEnvelope.seal(value, key)
        assertEquals(value, NiuVehicleEnvelope.open(bytes, key))
        val vehicle = NiuKqiBoundVehicle("TEST0007", "通勤", "NX")
        assertEquals("通勤 · NX · SN …0007", vehicle.selectionLabel)
        val named = value.copy(vehicleLabel = vehicle.selectionLabel)
        assertEquals(named, NiuVehicleEnvelope.open(NiuVehicleEnvelope.seal(named, key), key))
        assertFalse(bytes.contentEquals(NiuVehicleEnvelope.seal(value, key)))
        assertFalse(bytes.decodeToString().contains(value.blePassword))
        assertTrue(runCatching { NiuVehicleEnvelope.open(bytes, this.key()) }.isFailure)
        bytes[bytes.lastIndex] = (bytes.last().toInt() xor 1).toByte()
        assertTrue(runCatching { NiuVehicleEnvelope.open(bytes, key) }.isFailure)
        assertTrue(runCatching { NiuVehicleEnvelope.open(bytes.copyOf(10), key) }.isFailure)
    }

    @Test fun rejectsAnUnrelatedVehicleOrInvalidRecord() {
        assertTrue(value.matchesPeer("00-11-22-33-44-55"))
        assertFalse(value.matchesPeer("00-11-22-33-44-56"))
        assertFalse(value.copy(bleMac = "x").validForStorage())
        assertFalse(value.copy(blePassword = "").validForStorage())
        assertFalse(value.copy(protocolVersion = 0).validForStorage())
        assertFalse(value.toString().contains(value.blePassword))
    }
}
