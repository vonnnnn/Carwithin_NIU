package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test

class NiuDashboardDiscoveryTest {
    private fun ip(s: String) = requireNotNull(NiuIpv4.parse(s))

    @Test fun noAutomaticChoiceWithConflictingOrUnverifiedEvidence() {
        val target = ip("192.168.5.2")
        val other = ip("192.168.5.3")
        assertTrue(niuAgreedDashboard(target, setOf(target)))
        assertFalse(niuAgreedDashboard(null, setOf(target)))
        assertFalse(niuAgreedDashboard(target, emptySet()))
        assertFalse(niuAgreedDashboard(target, setOf(other)))
        assertFalse(niuAgreedDashboard(target, setOf(target, other)))
    }

    @Test fun candidatesStayOnTheSelectedNetwork() {
        val local = NiuSubnetInterface("ap0", ip("192.168.5.1"), 28)
        val links = listOf(local)
        val mode = NiuConnectionMode.PHONE_HOTSPOT
        assertEquals(local, niuDiscoveryInterface(mode, ip("192.168.5.2"), links))
        assertEquals(local, niuDiscoveryInterface(NiuConnectionMode.CONFIGURED_NETWORK, ip("192.168.5.2"), links))
        for (host in listOf("192.168.5.0", "192.168.5.1", "192.168.5.15", "192.168.5.17", "127.0.0.1", "224.0.0.1")) {
            assertNull(niuDiscoveryInterface(mode, ip(host), links))
        }
        assertNull(niuDiscoveryInterface(mode, ip("192.168.5.2"), links + local.copy(name = "ap1")))
        assertNull(niuDiscoveryInterface(NiuConnectionMode.DASHBOARD_WIFI, ip("192.168.5.2"), links))
        assertNull(niuDiscoveryInterface(NiuConnectionMode.WIFI_DIRECT_P2P, ip("192.168.5.2"), links))
    }

    @Test fun dashboardWifiRemotePrefersCurrentGatewayThenFixedFallback() {
        val fallback = ip("192.168.1.1")
        val gateway = ip("192.168.1.254")
        assertEquals(listOf(gateway, fallback), niuDashboardWifiRemoteCandidates(null, null, gateway, fallback))
        assertEquals(listOf(fallback), niuDashboardWifiRemoteCandidates(null, null, null, fallback))
        assertEquals(listOf(fallback), niuDashboardWifiRemoteCandidates(null, null, ip("0.0.0.0"), fallback))
        assertEquals(listOf(fallback), niuDashboardWifiRemoteCandidates(null, null, fallback, fallback))
        val manual = ip("10.0.0.8")
        assertEquals(listOf(manual), niuDashboardWifiRemoteCandidates(manual, ip("10.0.0.9"), gateway, fallback))
        val setup = ip("10.0.0.9")
        assertEquals(listOf(setup), niuDashboardWifiRemoteCandidates(null, setup, gateway, fallback))
        // The candidate still has to pass the existing local subnet check.
        val local = ip("192.168.1.33")
        assertNull(niuAddressProblem(local, gateway, 24))
        assertNotNull(niuAddressProblem(local, ip("10.0.0.8"), 24))
    }

    @Test fun decodedStatusRequiresOneConsistentSnapshot() {
        val source = NiuProjectionHint()
        fun observe(fields: String) = source.observe("""{"db_wifi_projection_info":{$fields}}""".encodeToByteArray(), 100)
        val status = """"tcpServerStatus":2,"hotspotConnectionStatus":3"""
        for (key in listOf("tcpServreIP", "tcpServerIP")) {
            observe(""""$key":"10.1.2.3",$status""")
            assertTrue(source.ready(101))
            assertEquals(ip("10.1.2.3"), source.current(101))
            observe(status)
            assertEquals(NiuVehicleHotspotState.CONNECTED, source.progress(102))
            assertEquals(NiuVehicleHotspotState.UNKNOWN, source.progress(15101))
            assertFalse(source.ready(102))
            assertNull(source.current(102))
        }
        observe(""""tcpServreIP":"10.1.2.3","tcpServerIP":"10.1.2.4",$status""")
        assertNull(source.current(102))
        observe(""""tcpServerIP":"10.1.2.3","tcpServerStatus":true,"hotspotConnectionStatus":3""")
        assertNull(source.current(102))
    }

    @Test fun authorizedStatusSupportsHexAndBusinessReplies() {
        val source = NiuProjectionHint()
        val hex = "4e5700010a01020302090303".padEnd(80, '0')
        val json = """{"db_wifi_projection_info":"$hex"}"""
        source.observe(json.encodeToByteArray(), 100)
        assertEquals(ip("10.1.2.3"), source.current(101))
        source.observe("{}".encodeToByteArray(), 110)
        assertEquals(ip("10.1.2.3"), source.current(111))
        source.observe("""{"db_wifi_projection_info":"bad"}""".encodeToByteArray(), 120)
        assertNull(source.current(121))
        source.observe(hex.uppercase().encodeToByteArray(), 130)
        assertEquals(ip("10.1.2.3"), source.current(131))
        source.observe("4e57".encodeToByteArray(), 140)
        assertNull(source.current(141))
    }

    @Test fun tcpReadyRequiresCurrentConnectedStatusAndValueTwo() {
        val hint = NiuProjectionHint()
        for (tcp in listOf(0, 1, 2, 3, 9, 255)) for (network in 0..4) {
            val packet = byteArrayOf(0x4e, 0x57, 0, 1, 10, 1, 2, 3, 2, tcp.toByte(), 3, network.toByte())
            hint.observe(packet.copyOf(40), 100)
            assertEquals(tcp == 2 && network == 3, hint.ready(101))
            assertFalse(hint.ready(15101))
        }
    }

    @Test fun freshConnectedStatusIsOnlyAnAddressHint() {
        val source = NiuProjectionHint()
        val data = byteArrayOf(0x4e, 0x57, 0, 1, 10, 1, 2, 3, 2, 9, 3, 3).copyOf(40)
        source.observe(data, 100)
        assertEquals(ip("10.1.2.3"), source.current(101))
        assertNull(source.current(15_101))
        source.observe(data, 20000)
        source.observe(data.copyOf(12), 20001)
        assertNull(source.current(20002))
        source.observe(data, 30000)
        data[11] = 0
        source.observe(data, 30001)
        assertNull(source.current(30002))
    }
}
