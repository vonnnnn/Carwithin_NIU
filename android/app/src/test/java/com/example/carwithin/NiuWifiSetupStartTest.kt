package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuWifiSetupStartTest {
    private fun check(
        requested: Boolean = true,
        userConfirmed: Boolean = true,
        pageActive: Boolean = true,
        live: Boolean = true,
        sameVehicle: Boolean = true,
        sameModel: Boolean = true,
        sameMode: Boolean = true,
        samePreset: Boolean = true,
        sameGeneration: Boolean = true,
        noConflict: Boolean = true,
        accepted: Boolean = true,
        fresh: Boolean = true,
        ip: Boolean = true,
        route: Boolean = true,
        joined: Boolean = true,
        already: Boolean = false,
    ) = NiuAutoStartCheck(
        requested = requested, userConfirmed = userConfirmed, pageActive = pageActive, live = live,
        sameVehicle = sameVehicle, sameModel = sameModel, sameMode = sameMode, samePreset = samePreset,
        sameGeneration = sameGeneration, noConflict = noConflict, replyAllowsStart = accepted,
        freshStatusReady = fresh, ipMatchesLocalSubnet = ip, routeMatches = route,
        dashboardPresetJoined = joined, alreadyStarted = already,
    )

    @Test fun missingAckOnlyAllowsVerifiedPhoneAttempt() {
        fun allows(mode: NiuConnectionMode, active: Boolean, fresh: Boolean) =
            niuSetupReplyAllowsStart(NiuReplyClass.UNACKNOWLEDGED, mode, active, fresh)
        for (mode in NiuConnectionMode.values()) {
            assertEquals(mode == NiuConnectionMode.PHONE_HOTSPOT, allows(mode, true, true))
            assertFalse(allows(mode, false, true))
            assertFalse(allows(mode, true, false))
        }
        for (reply in listOf(NiuReplyClass.BUSY, NiuReplyClass.UNKNOWN, NiuReplyClass.ABNORMAL,
                NiuReplyClass.REJECTED, NiuReplyClass.PREFLIGHT_ONLY)) {
            assertFalse(niuSetupReplyAllowsStart(reply, NiuConnectionMode.PHONE_HOTSPOT, true, true))
        }
    }

    @Test fun startRequiresEveryFreshConfirmedCondition() {
        assertTrue(niuAutoStartAllowed(check()))
        val blocked = listOf(
            check(requested = false),
            check(userConfirmed = false),
            check(pageActive = false),
            check(live = false),
            check(sameVehicle = false),
            check(sameModel = false),
            check(sameMode = false),
            check(samePreset = false),
            check(sameGeneration = false),
            check(noConflict = false),
            check(accepted = false), // refused, unknown, preflight-only or timeout
            check(fresh = false), // waiting network/TCP/IP or expired
            check(ip = false),
            check(route = false),
            check(joined = false),
            check(already = true),
        )
        blocked.forEachIndexed { index, value ->
            assertFalse("condition $index must block launch", niuAutoStartAllowed(value))
        }
    }

    @Test fun duplicateCallbackAndCanceledGateNeverLaunchTwice() {
        val gate = NiuAutoStartGate()
        assertTrue(gate.consume(check()))
        assertFalse(gate.consume(check()))
        assertFalse(gate.consume(check(already = false, sameGeneration = false)))
        val canceled = NiuAutoStartGate()
        assertFalse(canceled.consume(check(pageActive = false)))
        assertFalse(canceled.consume(check()))
    }

    @Test fun repliesSeparateAcceptedReusedUnknownBusyAndRejected() {
        for (mode in listOf(NiuConnectionMode.PHONE_HOTSPOT, NiuConnectionMode.CONFIGURED_NETWORK)) {
            assertEquals(NiuReplyClass.ACCEPTED, niuReplyClass(mode, NiuNetworkReply.Accepted))
            assertEquals(NiuReplyClass.REUSED, niuReplyClass(mode, NiuNetworkReply.Reusing))
            assertEquals(NiuReplyClass.PREFLIGHT_ONLY, niuReplyClass(mode, NiuNetworkReply.Observing))
            assertEquals(NiuReplyClass.UNKNOWN, niuReplyClass(mode, NiuNetworkReply.StatusCode(5)))
            assertEquals(NiuReplyClass.BUSY, niuReplyClass(mode, NiuNetworkReply.ChannelOccupied))
            assertEquals(NiuReplyClass.BUSY, niuReplyClass(mode, NiuNetworkReply.BluetoothOccupied))
            assertEquals(NiuReplyClass.ABNORMAL, niuReplyClass(mode, NiuNetworkReply.Abnormal(7)))
            assertEquals(NiuReplyClass.REJECTED, niuReplyClass(mode, NiuNetworkReply.Rejected))
        }
        assertEquals(NiuReplyClass.ACCEPTED,
            niuReplyClass(NiuConnectionMode.DASHBOARD_WIFI, NiuNetworkReply.DashboardRequested))
        // Existing services or in-progress joins are read-only verification, never accepted.
        assertEquals(NiuReplyClass.PREFLIGHT_ONLY,
            niuReplyClass(NiuConnectionMode.DASHBOARD_WIFI, NiuNetworkReply.Observing))
        assertEquals(NiuReplyClass.PREFLIGHT_ONLY,
            niuReplyClass(NiuConnectionMode.DASHBOARD_WIFI, NiuNetworkReply.Reusing))
        assertEquals(NiuReplyClass.UNKNOWN,
            niuReplyClass(NiuConnectionMode.DASHBOARD_WIFI, NiuNetworkReply.StatusCode(5)))
        assertEquals(NiuReplyClass.REJECTED,
            niuReplyClass(NiuConnectionMode.WIFI_DIRECT_P2P, NiuNetworkReply.Accepted))
    }

    @Test fun unknownStatusIsNeverAcceptedOrReusedForLaunch() {
        for (mode in listOf(NiuConnectionMode.DASHBOARD_WIFI, NiuConnectionMode.PHONE_HOTSPOT,
            NiuConnectionMode.CONFIGURED_NETWORK)) {
            val replyClass = niuReplyClass(mode, NiuNetworkReply.StatusCode(3))
            assertEquals(NiuReplyClass.UNKNOWN, replyClass)
            assertFalse(niuAutoStartAllowed(check(
                accepted = replyClass == NiuReplyClass.ACCEPTED || replyClass == NiuReplyClass.REUSED,
            )))
        }
    }

    @Test fun staleRouteOrGenerationRecordsNoConfirmedAddress() {
        val address = NiuIpv4.parse("192.168.43.2")!!
        val ok = niuValidateVehicleProjection(
            NiuVehicleProjectionInfo(address, NiuVehicleHotspotState.CONNECTED, true),
            NiuConnectionMode.PHONE_HOTSPOT, 7, 7,
            listOf(NiuSubnetInterface("ap0", NiuIpv4.parse("192.168.43.1")!!, 24)),
        )
        assertTrue(ok is NiuVehicleAddressResult.Valid)
        val wrongSubnet = niuValidateVehicleProjection(
            NiuVehicleProjectionInfo(address, NiuVehicleHotspotState.CONNECTED, true),
            NiuConnectionMode.PHONE_HOTSPOT, 7, 7,
            listOf(NiuSubnetInterface("wlan0", NiuIpv4.parse("10.0.0.5")!!, 24)),
        )
        assertTrue(wrongSubnet is NiuVehicleAddressResult.Rejected)
        val stale = niuValidateVehicleProjection(
            NiuVehicleProjectionInfo(address, NiuVehicleHotspotState.CONNECTED, true),
            NiuConnectionMode.CONFIGURED_NETWORK, 7, 8,
            listOf(NiuSubnetInterface("wlan0", NiuIpv4.parse("192.168.43.1")!!, 24)),
        )
        assertTrue(stale is NiuVehicleAddressResult.Rejected)
    }

    private class Vehicle : NiuAuthorizedVehicleProjectionSession, NiuAuthorizedNetworkSetup {
        var id = 3L
        override val setupVehicleName = "car"
        override fun generation() = id
        override fun isReady() = true
        override fun supportsSetup(mode: NiuConnectionMode) = true
        override fun queryProjectionInfo(timeoutMillis: Long) = null
        override fun stop() = Unit
        override fun submitNetwork(request: NiuNetworkRequest, generation: Long, timeoutMillis: Long) =
            NiuNetworkReply.Rejected
        fun attempt(mode: NiuConnectionMode) = NiuNetworkSetupAttempt(
            this, mode, InstrumentModel.NIU_NXT_HYPER, this)
    }

    @Test fun statusAndUnknownRepliesNeverBecomeAcceptedAttempt() {
        val profile = NiuJoinProfile("lab", "test-only")
        val vehicle = Vehicle()
        val unknown = vehicle.attempt(NiuConnectionMode.PHONE_HOTSPOT)
        assertTrue(unknown.request(vehicle, profile) is NiuNetworkRequest.JoinPhoneHotspot)
        assertFalse(unknown.accept(vehicle, NiuNetworkReply.StatusCode(5)))
        assertFalse(unknown.accepted)
        assertFalse(unknown.accept(vehicle, NiuNetworkReply.Accepted))
        val dashboardUnknown = vehicle.attempt(NiuConnectionMode.DASHBOARD_WIFI)
        assertTrue(dashboardUnknown.request(vehicle, null) === NiuNetworkRequest.PrepareDashboard)
        assertFalse(dashboardUnknown.accept(vehicle, NiuNetworkReply.StatusCode(4)))
        assertFalse(dashboardUnknown.accepted)
        // Dashboard graceful read-only handling processes the flow without faking acceptance.
        val dashboardObserving = vehicle.attempt(NiuConnectionMode.DASHBOARD_WIFI)
        assertTrue(dashboardObserving.request(vehicle, null) === NiuNetworkRequest.PrepareDashboard)
        assertTrue(dashboardObserving.accept(vehicle, NiuNetworkReply.Observing))
        assertFalse(dashboardObserving.accepted)
        assertFalse(dashboardObserving.confirmDashboardJoined(vehicle))
        assertFalse(dashboardObserving.accept(vehicle, NiuNetworkReply.DashboardRequested))
        val dashboardReusing = vehicle.attempt(NiuConnectionMode.DASHBOARD_WIFI)
        assertTrue(dashboardReusing.request(vehicle, null) === NiuNetworkRequest.PrepareDashboard)
        assertTrue(dashboardReusing.accept(vehicle, NiuNetworkReply.Reusing))
        assertFalse(dashboardReusing.accepted)
        assertFalse(dashboardReusing.confirmDashboardJoined(vehicle))
        val reused = vehicle.attempt(NiuConnectionMode.CONFIGURED_NETWORK)
        assertTrue(reused.request(vehicle, profile) is NiuNetworkRequest.JoinConfiguredNetwork)
        assertTrue(reused.accept(vehicle, NiuNetworkReply.Reusing))
        assertTrue(reused.accepted)
        assertFalse(reused.confirmDashboardJoined(vehicle))
    }

    @Test fun addressConfirmationIsScopedToAcceptedPhoneAndConfiguredAttempts() {
        val address = NiuIpv4.parse("192.168.1.20")!!
        val dashboard = Vehicle().attempt(NiuConnectionMode.DASHBOARD_WIFI)
        dashboard.confirmAddress(address)
        assertNull(dashboard.confirmedAddress)
        val phone = Vehicle().attempt(NiuConnectionMode.PHONE_HOTSPOT)
        phone.confirmAddress(address)
        assertNull(phone.confirmedAddress)
    }

    @Test fun actualProjectionStatusMustBeConnectedReadyAndMatchAddress() {
        val address = NiuIpv4.parse("10.1.2.3")!!
        val profile = NiuJoinProfile("lab", "test-only")
        val vehicle = Vehicle()
        val attempt = vehicle.attempt(NiuConnectionMode.PHONE_HOTSPOT)
        assertTrue(attempt.request(vehicle, profile) is NiuNetworkRequest.JoinPhoneHotspot)
        assertTrue(attempt.accept(vehicle, NiuNetworkReply.Accepted))
        attempt.confirmStatus(NiuVehicleProjectionInfo(address, NiuVehicleHotspotState.CONNECTED, false), address)
        assertNull(attempt.confirmedInfo)
        attempt.confirmStatus(NiuVehicleProjectionInfo(address, NiuVehicleHotspotState.FAILED, true), address)
        assertNull(attempt.confirmedInfo)
        attempt.confirmStatus(NiuVehicleProjectionInfo(address, NiuVehicleHotspotState.CONNECTED, true), address)
        assertEquals(address, attempt.confirmedAddress)
        assertEquals(NiuVehicleHotspotState.CONNECTED, attempt.confirmedInfo?.hotspotState)
    }

    @Test fun nearbyWifiFiltersDeduplicatesAndSortsWithoutChangingValidNames() {
        val raw = listOf(
            NiuWifiScanEntry("Home", -70),
            NiuWifiScanEntry("Home", -40),
            NiuWifiScanEntry("", -20),
            NiuWifiScanEntry("   ", -20),
            NiuWifiScanEntry("unknown", -30),
            NiuWifiScanEntry("<unknown ssid>", -30),
            NiuWifiScanEntry("Unknown", -25),
            NiuWifiScanEntry("bad\u0000name", -10),
            NiuWifiScanEntry("x".repeat(33), -10),
            NiuWifiScanEntry(NIU_SSID_EXAMPLE, -10),
            NiuWifiScanEntry(" My WiFi ", -60),
            NiuWifiScanEntry(" Café ", -50),
            NiuWifiScanEntry("Home", -80),
        )
        val result = niuNearbyWifiResults(raw)
        assertEquals(listOf("Home", " Café ", " My WiFi "), result.map { it.ssid })
        assertEquals(listOf(-40, -50, -60), result.map { it.rssi })
        assertTrue(niuNearbyWifiResults(emptyList()).isEmpty())
    }

    @Test fun profileSourceAllowsPhoneHotspotWithoutJoinKeyAndBlocksStaleLocalPresets() {
        fun allowed(
            mode: NiuConnectionMode,
            hasJoinKey: Boolean,
            profileValid: Boolean = true,
            origin: NiuSetupProfileOrigin,
            single: Boolean,
            history: Boolean,
        ) = niuSetupProfileSourceAllowed(mode, hasJoinKey, profileValid, origin, single, history)

        // Phone hotspot intentionally has no join key; its this-session manual profile is valid.
        assertTrue(allowed(NiuConnectionMode.PHONE_HOTSPOT, false, origin = NiuSetupProfileOrigin.MANUAL,
            single = false, history = false))
        assertFalse(allowed(NiuConnectionMode.PHONE_HOTSPOT, false, origin = NiuSetupProfileOrigin.PRESET,
            single = true, history = true))
        assertFalse(allowed(NiuConnectionMode.PHONE_HOTSPOT, false, origin = NiuSetupProfileOrigin.HISTORY,
            single = true, history = true))
        assertFalse(allowed(NiuConnectionMode.PHONE_HOTSPOT, false, profileValid = false,
            origin = NiuSetupProfileOrigin.MANUAL, single = false, history = false))

        // Configured network accepts explicit manual/QR input and valid saved presets.
        assertTrue(allowed(NiuConnectionMode.CONFIGURED_NETWORK, true,
            origin = NiuSetupProfileOrigin.MANUAL, single = false, history = false))
        assertTrue(allowed(NiuConnectionMode.CONFIGURED_NETWORK, true,
            origin = NiuSetupProfileOrigin.PRESET, single = true, history = false))
        assertTrue(allowed(NiuConnectionMode.CONFIGURED_NETWORK, true,
            origin = NiuSetupProfileOrigin.HISTORY, single = false, history = true))
        // Changed/deleted asynchronously before submit or before auto-start: never downgrade to manual.
        assertFalse(allowed(NiuConnectionMode.CONFIGURED_NETWORK, true,
            origin = NiuSetupProfileOrigin.PRESET, single = false, history = false))
        assertFalse(allowed(NiuConnectionMode.CONFIGURED_NETWORK, true,
            origin = NiuSetupProfileOrigin.HISTORY, single = false, history = false))
        assertFalse(allowed(NiuConnectionMode.CONFIGURED_NETWORK, false,
            origin = NiuSetupProfileOrigin.PRESET, single = true, history = true))
        assertFalse(allowed(NiuConnectionMode.CONFIGURED_NETWORK, true, profileValid = false,
            origin = NiuSetupProfileOrigin.MANUAL, single = false, history = false))

        // Dashboard/P2P use their own paths and are rejected by this profile-source gate.
        assertFalse(allowed(NiuConnectionMode.DASHBOARD_WIFI, true,
            origin = NiuSetupProfileOrigin.MANUAL, single = true, history = true))
        assertFalse(allowed(NiuConnectionMode.WIFI_DIRECT_P2P, true,
            origin = NiuSetupProfileOrigin.MANUAL, single = true, history = true))
    }

    @Test fun automaticRestartAfterSuspendStillRequiresActiveVisitedPageAndFreshState() {
        val gate = NiuAutoStartGate()
        assertFalse(gate.consume(check(pageActive = false)))
        assertFalse(gate.consume(check(pageActive = true)))
        val stale = NiuAutoStartGate()
        assertFalse(stale.consume(check(live = false, fresh = false, route = false)))
        assertFalse(stale.consume(check()))
        val fresh = NiuAutoStartGate()
        assertTrue(fresh.consume(check()))
        assertFalse(fresh.consume(check(already = false)))
    }

    @Test fun historySavingIsConfiguredOnlyAndPresetDeleteRemovesOnlySameName() {
        val model = InstrumentModel.NIU_NXT_HYPER
        val configuredId = niuJoinKey(model, NiuConnectionMode.CONFIGURED_NETWORK)!!
        val dashboardId = niuJoinKey(model, NiuConnectionMode.DASHBOARD_WIFI)!!
        assertEquals(NiuConnectionMode.CONFIGURED_NETWORK, niuJoinModeForKey(configuredId))
        assertEquals(NiuConnectionMode.DASHBOARD_WIFI, niuJoinModeForKey(dashboardId))
        assertTrue(niuHistorySaveAllowed(configuredId))
        assertFalse(niuHistorySaveAllowed(dashboardId))
        assertFalse(niuHistorySaveAllowed("niu.join.NIU_NXT_HYPER.PHONE_HOTSPOT"))
        assertNull(niuJoinModeForKey("other"))

        val home = NiuJoinProfile("Home", "test-only-a")
        val home2 = NiuJoinProfile("Home 2", "test-only-b")
        val other = NiuJoinProfile("Other", "test-only-c")
        val before = listOf(home, home2, other)
        assertEquals(listOf("Home 2", "Other"),
            niuHistoryAfterPresetDelete(before, "Home", clearAll = false).map { it.name })
        assertEquals(listOf("Home", "Home 2", "Other"),
            niuHistoryAfterPresetDelete(before, null, clearAll = false).map { it.name })
        // Dashboard remove clears hidden legacy copies for its own key only.
        assertTrue(niuHistoryAfterPresetDelete(before, "Home", clearAll = true).isEmpty())
        assertFalse(niuHistoryAfterPresetDelete(before, "Home", clearAll = false).any { it.name == "Home" })
    }

    @Test fun onlyAbnormalFramesMapHexCodesAndOrdinaryStatusIsDistinct() {
        assertEquals("蓝牙业务超时", niuBleErrorLabel(0x04))
        assertEquals("帧结构异常", niuBleErrorLabel(0x08))
        assertEquals("无数据", niuBleErrorLabel(0x10))
        assertEquals("指令未定义", niuBleErrorLabel(0x20))
        assertNull(niuBleErrorLabel(0x05))
        assertNull(niuBleErrorLabel(0x06))
        assertNull(niuBleErrorLabel(0x09))
        val abnormal = niuAbnormalReplyMessage(0x04)
        assertTrue(abnormal.contains("蓝牙业务超时"))
        assertTrue(abnormal.contains("原始值 0x04 / 4"))
        for (mode in listOf(NiuConnectionMode.PHONE_HOTSPOT, NiuConnectionMode.CONFIGURED_NETWORK,
            NiuConnectionMode.DASHBOARD_WIFI)) {
            assertEquals(NiuReplyClass.UNKNOWN, niuReplyClass(mode, NiuNetworkReply.StatusCode(4)))
            assertEquals(NiuReplyClass.ABNORMAL, niuReplyClass(mode, NiuNetworkReply.Abnormal(4)))
            assertEquals(NiuReplyClass.BUSY, niuReplyClass(mode, NiuNetworkReply.ChannelOccupied))
            assertEquals(NiuReplyClass.BUSY, niuReplyClass(mode, NiuNetworkReply.BluetoothOccupied))
        }
        assertFalse(niuAutoStartAllowed(check(
            accepted = niuReplyClass(NiuConnectionMode.PHONE_HOTSPOT, NiuNetworkReply.StatusCode(4)) ==
                NiuReplyClass.ACCEPTED,
        )))
        assertFalse(niuAutoStartAllowed(check(
            accepted = niuReplyClass(NiuConnectionMode.PHONE_HOTSPOT, NiuNetworkReply.Abnormal(4)) ==
                NiuReplyClass.ACCEPTED,
        )))
    }
}
