package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuWifiSetupBleTest {
    @Test fun temporaryAuthorizationFailureOnlyReconnectsOnceBeforeHotspotSubmission() {
        fun allowed(mode: NiuConnectionMode = NiuConnectionMode.PHONE_HOTSPOT,
                    phase: NiuSetupBlePhase = NiuSetupBlePhase.AUTHORIZING,
                    status: NiuLiveAuthorizationStatus = NiuLiveAuthorizationStatus.RETRY_EXHAUSTED,
                    retried: Boolean = false, sent: Boolean = false) =
            niuPhoneSetupRetryAllowed(mode, phase, status, retried, sent)
        assertTrue(allowed())
        assertFalse(allowed(retried = true))
        assertFalse(allowed(sent = true))
        assertFalse(allowed(phase = NiuSetupBlePhase.READY))
        assertFalse(allowed(status = NiuLiveAuthorizationStatus.DENIED))
        assertFalse(allowed(status = NiuLiveAuthorizationStatus.CANCELLED))
        assertFalse(allowed(mode = NiuConnectionMode.DASHBOARD_WIFI))
    }

    @Test fun imageAuthorizationRequiresExactPresetAndVehicle() {
        assertTrue(niuPresetImageAuthorizationAllowed("a", "a", "a", true))
        assertFalse(niuPresetImageAuthorizationAllowed(null, null, null, true))
        assertFalse(niuPresetImageAuthorizationAllowed("a", "b", "a", true))
        assertFalse(niuPresetImageAuthorizationAllowed("a", "a", "b", true))
        assertFalse(niuPresetImageAuthorizationAllowed("a", "a", "a", false))
    }

    private val credentials = NiuKqiCredentials(
        bleMac = "aa:bb:cc:dd:ee:ff",
        blePassword = "test-only",
        protocolVersion = 20,
    )
    private val address = "AA:BB:CC:DD:EE:FF"
    private val digest = niuBleDeviceDigest(address)

    private fun readiness(
        creds: NiuKqiCredentials? = credentials,
        selected: String? = digest,
        permission: Boolean = true,
        bluetooth: Boolean = true,
        otherSession: Boolean = false,
    ) = niuSetupBleReadiness(creds, selected, permission, bluetooth, otherSession)

    @Test fun targetUsesOnlySavedSelectedCredentialAddress() {
        assertEquals(address, niuSetupBleAddress(credentials))
        assertTrue(readiness() is NiuSetupBleReadiness.Ready)
        assertTrue(readiness(creds = null) is NiuSetupBleReadiness.NeedLogin)
        assertTrue(readiness(creds = credentials.copy(blePassword = "")) is NiuSetupBleReadiness.NeedLogin)
        val selected = readiness() as NiuSetupBleReadiness.Ready
        assertEquals(address, selected.address)
        assertEquals(digest, selected.digest)
        assertFalse(selected.boundVehicle)
        // No preset selection may use the exact bound vehicle for this confirmed setup only.
        val auto = readiness(selected = null)
        assertTrue(auto is NiuSetupBleReadiness.Ready)
        assertTrue((auto as NiuSetupBleReadiness.Ready).boundVehicle)
        assertEquals(address, auto.address)
        assertEquals(digest, auto.digest)
        // An explicit different selection is a conflict and is never overridden.
        assertTrue(readiness(selected = niuBleDeviceDigest("11:22:33:44:55:66")) is NiuSetupBleReadiness.Mismatch)
        assertTrue(readiness(permission = false) is NiuSetupBleReadiness.NeedPermission)
        assertTrue(readiness(bluetooth = false) is NiuSetupBleReadiness.BluetoothOff)
        assertTrue(readiness(otherSession = true) is NiuSetupBleReadiness.Busy)
        val alternateFormat = credentials.copy(bleMac = " aa-bb-cc-dd-ee-ff ")
        assertEquals(address, niuSetupBleAddress(alternateFormat))
        assertEquals(digest, niuCurrentVehicleDigest(alternateFormat))
        assertTrue(readiness(creds = alternateFormat) is NiuSetupBleReadiness.Ready)
    }

    @Test fun presetsAndScanResultsMatchOnlyExactNormalizedMacNotNameOrSuffix() {
        val other = credentials.copy(bleMac = "11:22:33:dd:ee:ff")
        val currentPreset = NiuBlePreset(digest, "同名仪表")
        val otherPreset = NiuBlePreset(niuCurrentVehicleDigest(other)!!, "同名仪表")
        val ordered = niuOrderPresetsForCurrentVehicle(listOf(otherPreset, currentPreset), credentials)
        assertEquals(listOf(currentPreset, otherPreset), ordered)
        assertTrue(niuPresetIsCurrentVehicle(currentPreset, credentials))
        assertFalse(niuPresetIsCurrentVehicle(otherPreset, credentials))

        val currentDevice = NiuBleDevice("AA:BB:CC:DD:EE:FF", "NIU Link+", -70)
        val conflictDevice = NiuBleDevice("11:22:33:DD:EE:FF", "NIU Link+", -25)
        assertEquals(currentDevice.shortId, conflictDevice.shortId)
        assertEquals(currentDevice.displayName, conflictDevice.displayName)
        assertEquals(currentDevice, niuFindCurrentVehicleDevice(listOf(conflictDevice, currentDevice), credentials))
        // Missing login never invents a current vehicle.
        assertEquals(null, niuFindCurrentVehicleDevice(listOf(currentDevice, conflictDevice), null))
        assertFalse(niuPresetIsCurrentVehicle(currentPreset, null))
    }

    @Test fun setupSendIdentityBlocksAccountPresetPermissionAndProtocolChanges() {
        val expected = niuSetupSendIdentity(credentials, digest)!!
        fun valid(
            creds: NiuKqiCredentials? = credentials,
            selected: String? = digest,
            authorized: Boolean = true,
            device: String? = digest,
            sameVehicle: Boolean = true,
            protocolOk: Boolean = true,
            modeOk: Boolean = true,
        ) = niuSetupSendStillValid(expected, creds, selected, authorized, device, sameVehicle, protocolOk, modeOk)
        assertTrue(valid())
        assertFalse(valid(selected = null))
        assertTrue(niuSetupSendStillValid(
            niuSetupSendIdentity(credentials, null), credentials, null, true, digest, true, true, true))
        assertFalse(valid(creds = credentials.copy(blePassword = "other-secret")))
        assertFalse(valid(creds = null))
        assertFalse(valid(selected = null))
        assertFalse(valid(selected = niuBleDeviceDigest("11:22:33:44:55:66")))
        assertFalse(valid(authorized = false))
        assertFalse(valid(device = null))
        assertFalse(valid(device = niuBleDeviceDigest("11:22:33:44:55:66")))
        assertFalse(valid(sameVehicle = false))
        assertFalse(valid(protocolOk = false))
        assertFalse(valid(modeOk = false))
        // Conflicting selection never produces an auto-use identity.
        assertEquals(null, niuSetupSendIdentity(credentials, niuBleDeviceDigest("11:22:33:44:55:66")))
        assertEquals(null, niuSetupSendIdentity(null, null))
    }

    @Test fun presetScanPreferenceKeepsCurrentVehicleWithoutChangingExplicitSelection() {
        val selectedOther = niuBleDeviceDigest("11:22:33:44:55:66")
        assertEquals(digest, niuPresetScanPreference(true, digest, selectedOther))
        assertEquals(selectedOther, niuPresetScanPreference(true, null, selectedOther))
        assertEquals(selectedOther, niuPresetScanPreference(false, digest, selectedOther))
        val currentDevice = NiuBleDevice(address, "NIU Link+", -80)
        val others = (1..5).map { NiuBleDevice("11:22:33:44:55:0$it", "NIU Link+", -30) }
        var devices = emptyList<NiuBleDevice>()
        for (device in others) devices = niuBleMergeDevice(devices, device, max = 3, preferredDigest = digest)
        devices = niuBleMergeDevice(devices, currentDevice, max = 3, preferredDigest = digest)
        assertTrue(devices.any { niuBleDeviceDigest(it.address) == digest })
    }

    private class SetupFake(
        override var setupVehicleName: String = "car",
        override var setupDeviceDigest: String? = null,
        override var setupProtocolVersion: Int? = 20,
        private val supportedModes: Set<NiuConnectionMode> = setOf(
            NiuConnectionMode.PHONE_HOTSPOT, NiuConnectionMode.CONFIGURED_NETWORK,
            NiuConnectionMode.DASHBOARD_WIFI,
        ),
        private val authorized: Boolean = true,
        override val hotspotV21Upgrade: Boolean = false,
        override val upgradeMode: NiuConnectionMode = NiuConnectionMode.PHONE_HOTSPOT,
    ) : NiuAuthorizedNetworkSetup {
        override fun supportsSetup(mode: NiuConnectionMode) = authorized && mode in supportedModes
        override fun submitNetwork(request: NiuNetworkRequest, generation: Long, timeoutMillis: Long) =
            NiuNetworkReply.Rejected
    }

    @Test fun dashboardUpgradeDoesNotAuthorizeOtherModes() {
        val ap = SetupFake(setupDeviceDigest = digest, setupProtocolVersion = 21, hotspotV21Upgrade = true,
            upgradeMode = NiuConnectionMode.DASHBOARD_WIFI)
        for (mode in NiuConnectionMode.entries) {
            assertEquals(mode == NiuConnectionMode.DASHBOARD_WIFI, ap.matchesSetupProtocol(credentials, mode))
        }
    }

    @Test fun presetCapabilityNeedsActualAuthorizedSetupDeviceAndModeSupport() {
        val supported = credentials.copy(
            projectionFeatures = mapOf("wifi_navigation" to true, "sup_conf_network" to true),
        )
        val setup = SetupFake(setupDeviceDigest = digest)
        val upgraded = SetupFake(setupDeviceDigest = digest, setupProtocolVersion = 21, hotspotV21Upgrade = true)
        assertEquals("支持配网", niuPresetSetupCapabilityLabel(
            supported, supported, NiuConnectionMode.PHONE_HOTSPOT, true, upgraded))
        assertEquals("配网待验证", niuPresetSetupCapabilityLabel(
            supported, supported, NiuConnectionMode.PHONE_HOTSPOT, true, setup))
        assertEquals("支持配网", niuPresetSetupCapabilityLabel(
            supported, supported, NiuConnectionMode.CONFIGURED_NETWORK, true, setup))
        // Missing live setup/authorization/device/protocol/mode never claims support.
        assertEquals("配网待验证", niuPresetSetupCapabilityLabel(
            supported, supported, NiuConnectionMode.PHONE_HOTSPOT, true, null))
        assertEquals("配网待验证", niuPresetSetupCapabilityLabel(
            supported, supported, NiuConnectionMode.PHONE_HOTSPOT, false, setup))
        assertEquals("配网待验证", niuPresetSetupCapabilityLabel(
            supported, credentials, NiuConnectionMode.PHONE_HOTSPOT, true, setup))
        assertEquals("配网待验证", niuPresetSetupCapabilityLabel(
            supported, supported, null, true, setup))
        assertEquals("配网待验证", niuPresetSetupCapabilityLabel(
            supported, supported, NiuConnectionMode.PHONE_HOTSPOT, true,
            SetupFake(setupDeviceDigest = niuBleDeviceDigest("11:22:33:44:55:66"))))
        assertEquals("配网待验证", niuPresetSetupCapabilityLabel(
            supported, supported, NiuConnectionMode.PHONE_HOTSPOT, true,
            SetupFake(setupDeviceDigest = digest, setupProtocolVersion = 21)))
        assertEquals("配网待验证", niuPresetSetupCapabilityLabel(
            supported, supported, NiuConnectionMode.PHONE_HOTSPOT, true,
            SetupFake(setupDeviceDigest = digest, setupProtocolVersion = null)))
        assertEquals("配网待验证", niuPresetSetupCapabilityLabel(
            supported, supported, NiuConnectionMode.PHONE_HOTSPOT, true,
            SetupFake(setupDeviceDigest = digest, supportedModes = setOf(NiuConnectionMode.CONFIGURED_NETWORK))))
        assertEquals("配网待验证", niuPresetSetupCapabilityLabel(
            supported, supported, NiuConnectionMode.CONFIGURED_NETWORK, true,
            SetupFake(setupDeviceDigest = digest, supportedModes = setOf(NiuConnectionMode.PHONE_HOTSPOT))))
        // Explicit false sup_conf_network still allows phone hotspot but not configured-network support.
        val manual = supported.copy(projectionFeatures = mapOf("wifi_navigation" to true, "sup_conf_network" to false))
        assertEquals("支持配网", niuPresetSetupCapabilityLabel(
            manual, manual, NiuConnectionMode.PHONE_HOTSPOT, true, upgraded))
        assertEquals("配网待验证", niuPresetSetupCapabilityLabel(
            manual, manual, NiuConnectionMode.CONFIGURED_NETWORK, true, setup))
    }

    @Test fun finalRequestGuardRechecksOriginalTempHotspotWhenUsed() {
        fun guard(
            page: Boolean = true,
            resumed: Boolean = true,
            usingTemp: Boolean = true,
            tempCurrent: Boolean = true,
            session: Boolean = true,
        ) = niuSetupRequestStillValid(page, resumed, usingTemp, tempCurrent, session)
        assertTrue(guard())
        assertFalse(guard(page = false))
        assertFalse(guard(resumed = false))
        assertFalse(guard(session = false))
        assertFalse(guard(usingTemp = true, tempCurrent = false))
        assertTrue(guard(usingTemp = false, tempCurrent = false))
    }

    @Test fun dashboardBleDeclarationAndSetupCapabilityLabelsStayHonest() {
        assertEquals("仪表蓝牙：车辆声明支持", niuVehicleDashboardBleLabel(mapOf("dashboard_ble" to true)))
        assertEquals("仪表蓝牙：车辆声明不支持", niuVehicleDashboardBleLabel(mapOf("dashboard_ble" to false)))
        assertTrue(niuVehicleDashboardBleLabel(emptyMap()).contains("未知"))

        val all = NiuSetupCapabilityEvidence(
            authorized = true, currentDevice = true, currentAccount = true,
            sameMode = true, protocolSupported = true, modeSupported = true,
        )
        val phone = mapOf("wifi_navigation" to true, "dashboard_ble" to true)
        assertEquals("支持配网", niuSetupCapabilityLabel(NiuConnectionMode.PHONE_HOTSPOT, phone, all))
        // dashboard_ble or sup_conf_network alone never proves live support.
        assertEquals("配网待验证", niuSetupCapabilityLabel(
            NiuConnectionMode.PHONE_HOTSPOT, phone + ("sup_conf_network" to true), NiuSetupCapabilityEvidence()))
        for (broken in listOf(
            all.copy(authorized = false), all.copy(currentDevice = false), all.copy(currentAccount = false),
            all.copy(sameMode = false), all.copy(protocolSupported = false), all.copy(modeSupported = false),
        )) {
            assertEquals("配网待验证", niuSetupCapabilityLabel(NiuConnectionMode.PHONE_HOTSPOT, phone, broken))
        }
        // sup_conf_network is a configured-network reference and never gates phone hotspot.
        assertEquals("支持配网", niuSetupCapabilityLabel(
            NiuConnectionMode.PHONE_HOTSPOT, phone + ("sup_conf_network" to false), all))
        assertEquals("配网待验证", niuSetupCapabilityLabel(
            NiuConnectionMode.CONFIGURED_NETWORK, phone, all))
        assertEquals("支持配网", niuSetupCapabilityLabel(
            NiuConnectionMode.CONFIGURED_NETWORK, phone + ("sup_conf_network" to true), all))
        assertEquals("配网待验证", niuSetupCapabilityLabel(
            NiuConnectionMode.WIFI_DIRECT_P2P, phone + ("sup_conf_network" to true), all))
        assertEquals("配网待验证", niuSetupCapabilityLabel(null, phone, all))
    }

    private inner class Harness {
        var notifyCalls = 0
        var authorizeCalls = 0
        var session = NiuSetupBleSession(address, digest,
            requestNotify = { notifyCalls++ }, requestAuthorize = { authorizeCalls++ }, timeoutMs = 10_000L)
        var now = 0L
        var readyCalls = 0
        fun begin() = session.begin(now)
        fun poll(
            stillSelected: Boolean = true,
            connected: String? = null,
            roles: Boolean = false,
            protocol: Boolean = false,
            notifyListening: Boolean = false,
            notifyFailed: Boolean = false,
            connFailed: Boolean = false,
            authorized: Boolean = false,
            projectionBound: Boolean = false,
            authFatal: Boolean = false,
            authMessage: String = "",
        ) = session.poll(now, stillSelected, connected, roles, protocol, notifyListening, notifyFailed,
            connFailed, authorized, projectionBound, authFatal, authMessage) { readyCalls++ }
    }

    @Test fun autoConnectAdvancesOnceThroughNotifyAndAuthorizationToReady() {
        val h = Harness()
        assertTrue(h.begin())
        assertEquals(NiuSetupBlePhase.DISCOVERING, h.poll(connected = address))
        assertEquals(NiuSetupBlePhase.NOTIFYING, h.poll(connected = address, roles = true, protocol = true))
        assertEquals(1, h.notifyCalls)
        assertEquals(0, h.authorizeCalls)
        // Duplicate observation must not notify twice.
        h.poll(connected = address, roles = true, protocol = true)
        assertEquals(1, h.notifyCalls)
        assertEquals(NiuSetupBlePhase.AUTHORIZING, h.poll(connected = address, roles = true, protocol = true,
            notifyListening = true))
        assertEquals(1, h.authorizeCalls)
        assertEquals(NiuSetupBlePhase.AUTHORIZING, h.poll(connected = address, roles = true, protocol = true,
            notifyListening = true))
        assertEquals(0, h.readyCalls)
        assertEquals(NiuSetupBlePhase.READY, h.poll(connected = address, roles = true, protocol = true,
            notifyListening = true, authorized = true, projectionBound = true))
        assertEquals(1, h.readyCalls)
        // Late/duplicate authorized callbacks must never deliver READY twice.
        assertEquals(NiuSetupBlePhase.READY, h.poll(connected = address, roles = true, protocol = true,
            notifyListening = true, authorized = true, projectionBound = true))
        assertEquals(1, h.readyCalls)
        assertEquals(1, h.authorizeCalls)
        assertEquals(1, h.notifyCalls)
    }

    @Test fun unrelatedDeviceProtocolAndConnectionErrorsNeverReachAuthorization() {
        val wrong = Harness()
        wrong.begin()
        wrong.poll(connected = "11:22:33:44:55:66", roles = true, protocol = true)
        assertEquals(0, wrong.notifyCalls)
        val noProtocol = Harness()
        noProtocol.begin()
        assertEquals(NiuSetupBlePhase.FAILED,
            noProtocol.poll(connected = address, roles = true, protocol = false))
        assertFalse(noProtocol.session.message.contains(address))
        val failed = Harness()
        failed.begin()
        assertEquals(NiuSetupBlePhase.FAILED, failed.poll(connFailed = true))
        assertEquals(0, failed.notifyCalls)
    }

    @Test fun cancelChangeAndTimeoutPreventSendingAndIgnoreLateCallbacks() {
        val canceled = Harness()
        canceled.begin()
        canceled.poll(connected = address, roles = true, protocol = true, notifyListening = true)
        canceled.session.cancel("用户取消")
        assertEquals(NiuSetupBlePhase.CANCELLED, canceled.poll(connected = address, roles = true, protocol = true,
            notifyListening = true, authorized = true, projectionBound = true))
        assertEquals(0, canceled.readyCalls)

        val changed = Harness()
        changed.begin()
        changed.poll(connected = address, roles = true, protocol = true)
        assertEquals(NiuSetupBlePhase.FAILED, changed.poll(stillSelected = false, connected = address,
            roles = true, protocol = true))
        assertTrue(changed.session.message.contains("未发送"))

        val timedOut = Harness()
        timedOut.begin()
        timedOut.now = 10_001L
        assertEquals(NiuSetupBlePhase.FAILED, timedOut.poll(connected = address))
        assertTrue(timedOut.session.message.contains("超时"))
        assertEquals(NiuSetupBlePhase.FAILED, timedOut.poll(connected = address, roles = true, protocol = true,
            notifyListening = true, authorized = true, projectionBound = true))
        assertEquals(0, timedOut.notifyCalls)
        assertEquals(0, timedOut.readyCalls)
    }

    @Test fun authorizationFailureAndMissingCapabilityFailClosed() {
        val denied = Harness()
        denied.begin()
        denied.poll(connected = address, roles = true, protocol = true)
        assertEquals(NiuSetupBlePhase.AUTHORIZING, denied.poll(connected = address, roles = true,
            protocol = true, notifyListening = true))
        val phase = denied.poll(connected = address, roles = true, protocol = true, notifyListening = true,
            authFatal = true, authMessage = "车辆明确拒绝授权，未发送网络信息。")
        assertEquals(NiuSetupBlePhase.FAILED, phase)
        assertTrue(denied.session.message.contains("拒绝"))
        assertEquals(0, denied.readyCalls)

        val noCapability = Harness()
        noCapability.begin()
        noCapability.poll(connected = address, roles = true, protocol = true)
        noCapability.poll(connected = address, roles = true, protocol = true, notifyListening = true)
        assertEquals(NiuSetupBlePhase.FAILED, noCapability.poll(connected = address, roles = true,
            protocol = true, notifyListening = true, authorized = true, projectionBound = false))
        assertTrue(noCapability.session.message.contains("未提供"))
        assertEquals(0, noCapability.readyCalls)
    }

    @Test fun sessionRequiresExplicitBeginBeforeAnyCallback() {
        val h = Harness()
        assertEquals(NiuSetupBlePhase.IDLE, h.poll(connected = address, roles = true, protocol = true,
            notifyListening = true, authorized = true, projectionBound = true))
        assertEquals(0, h.readyCalls)
        assertTrue(h.begin())
        assertFalse(h.begin())
    }

    @Test fun vehicleStatusSummaryIsReadOnlyAndDistinguishesLocalHistory() {
        val info = NiuVehicleProjectionInfo(
            NiuIpv4.parse("192.168.43.2")!!, NiuVehicleHotspotState.CONNECTED, true)
        val busy = niuVehicleNetworkStatusSummary(NiuProjectionSessionState.BUSY, info, true, true)
        assertTrue(busy.contains("忙"))
        assertTrue(busy.contains("断开"))
        val unsupported = niuVehicleNetworkStatusSummary(NiuProjectionSessionState.USABLE, info, false, false)
        assertTrue(unsupported.contains("不支持"))
        val connected = niuVehicleNetworkStatusSummary(NiuProjectionSessionState.USABLE, info, false, true)
        assertTrue(connected.contains("192.168.43.2"))
        assertTrue(connected.contains("不支持强切"))
        val idle = niuVehicleNetworkStatusSummary(NiuProjectionSessionState.WAITING_NETWORK, null, false, true)
        assertTrue(idle.contains("本机历史"))
        assertTrue(idle.contains("车端"))
        val waitingTcp = niuVehicleNetworkStatusSummary(NiuProjectionSessionState.WAITING_TCP,
            info.copy(tcpReady = false), false, true)
        assertTrue(waitingTcp.contains("TCP"))
    }

    @Test fun dashboardAutoLinkDoesNotRequireExternalProfileValidation() {
        assertTrue(niuSetupAutoLinkModeSupported(NiuConnectionMode.DASHBOARD_WIFI))
        assertTrue(niuSetupAutoLinkModeSupported(NiuConnectionMode.PHONE_HOTSPOT))
        assertTrue(niuSetupAutoLinkModeSupported(NiuConnectionMode.CONFIGURED_NETWORK))
        assertFalse(niuSetupAutoLinkModeSupported(NiuConnectionMode.WIFI_DIRECT_P2P))
        assertFalse(niuSetupNeedsExternalProfile(NiuConnectionMode.DASHBOARD_WIFI))
        assertTrue(niuSetupNeedsExternalProfile(NiuConnectionMode.PHONE_HOTSPOT))
        assertTrue(niuSetupNeedsExternalProfile(NiuConnectionMode.CONFIGURED_NETWORK))
        // Dashboard only requests the AP / joins the bound preset; it never sends a password.
        assertTrue(NiuJoinProfile("ap", "").valid())
    }

    @Test fun pendingConfirmationMustMatchInputTargetForegroundAndPermissions() {
        val draft = NiuSetupDraft("Hotspot", "test-only-pass", null, true, false, address, digest)
        val ready = NiuSetupBleReadiness.Ready(address, digest)
        fun ok(
            pending: NiuSetupDraft? = draft,
            name: String = draft.name,
            password: String = draft.password,
            origin: String? = draft.presetOrigin,
            start: Boolean = draft.startAfterSetup,
            join: Boolean = draft.joinPreset,
            page: Boolean = true,
            resumed: Boolean = true,
            readiness: NiuSetupBleReadiness = ready,
            targetAddress: String = address,
            targetDigest: String = digest,
        ) = niuSetupDraftStillConfirmed(
            pending, name, password, origin, start, join, page, resumed, readiness, targetAddress, targetDigest,
        )
        assertTrue(ok())
        assertFalse(ok(pending = null))
        assertFalse(ok(name = "Other"))
        assertFalse(ok(password = "changed"))
        assertFalse(ok(origin = "preset"))
        assertFalse(ok(start = false))
        assertFalse(ok(join = true))
        assertFalse(ok(page = false))
        assertFalse(ok(resumed = false))
        assertFalse(ok(readiness = NiuSetupBleReadiness.NeedPermission))
        assertFalse(ok(readiness = NiuSetupBleReadiness.BluetoothOff))
        assertFalse(ok(readiness = NiuSetupBleReadiness.Busy))
        assertFalse(ok(readiness = NiuSetupBleReadiness.Mismatch))
        assertFalse(ok(targetAddress = "11:22:33:44:55:66"))
        assertFalse(ok(targetDigest = niuBleDeviceDigest("11:22:33:44:55:66")))
        assertTrue(ok(readiness = NiuSetupBleReadiness.Ready(address, digest, boundVehicle = true)))
        assertFalse(draft.toString().contains("test-only-pass"))
    }

    private fun Harness.reachReady() {
        assertTrue(begin())
        poll(connected = address, roles = true, protocol = true)
        poll(connected = address, roles = true, protocol = true, notifyListening = true)
        assertEquals(NiuSetupBlePhase.READY, poll(connected = address, roles = true, protocol = true,
            notifyListening = true, authorized = true, projectionBound = true))
    }

    @Test fun readyLinkStaysMonitoredWithoutRepeatingReadyAndIgnoresPreReadyTimeout() {
        val h = Harness()
        h.reachReady()
        assertEquals(1, h.readyCalls)
        h.now = 60_000L
        assertEquals(NiuSetupBlePhase.READY, h.poll(connected = address, roles = true, protocol = true,
            notifyListening = true, authorized = true, projectionBound = true))
        assertEquals(1, h.readyCalls)
        // Context/auth loss after READY must revoke the retained session.
        for (loss in listOf(
            "disconnect" to { x: Harness -> x.poll(connected = null, roles = true, protocol = true,
                notifyListening = true, authorized = true, projectionBound = true) },
            "notify" to { x: Harness -> x.poll(connected = address, roles = true, protocol = true,
                notifyListening = false, authorized = true, projectionBound = true) },
            "authorized" to { x: Harness -> x.poll(connected = address, roles = true, protocol = true,
                notifyListening = true, authorized = false, projectionBound = true) },
            "projection" to { x: Harness -> x.poll(connected = address, roles = true, protocol = true,
                notifyListening = true, authorized = true, projectionBound = false) },
            "selection" to { x: Harness -> x.poll(stillSelected = false, connected = address, roles = true,
                protocol = true, notifyListening = true, authorized = true, projectionBound = true) },
        )) {
            val target = Harness()
            target.reachReady()
            assertEquals("loss=${loss.first}", NiuSetupBlePhase.FAILED, loss.second(target))
            assertEquals(1, target.readyCalls)
            // Late READY observations are inert after revocation.
            assertEquals(NiuSetupBlePhase.FAILED, target.poll(connected = address, roles = true, protocol = true,
                notifyListening = true, authorized = true, projectionBound = true))
            assertEquals(1, target.readyCalls)
        }
    }

    @Test fun readyLinkCanBeCancelledByServiceAndReleasesMessage() {
        val h = Harness()
        h.reachReady()
        h.session.cancel("本次配网与启动结束，已释放自动连接")
        assertEquals(NiuSetupBlePhase.CANCELLED, h.session.phase)
        assertTrue(h.session.message.contains("已释放"))
        assertEquals(NiuSetupBlePhase.CANCELLED, h.poll(connected = address, roles = true, protocol = true,
            notifyListening = true, authorized = true, projectionBound = true))
        assertEquals(1, h.readyCalls)
        assertTrue(h.session.terminal)
        // Second cancel is idempotent and keeps the first reason.
        h.session.cancel("重复释放")
        assertEquals(NiuSetupBlePhase.CANCELLED, h.session.phase)
        assertTrue(h.session.message.contains("已释放"))
    }

    @Test fun detachedReadyGuardRequiresEveryContextAndAuthorizationCheck() {
        assertTrue(niuSetupReadyStillValid(true, true, true, true))
        assertFalse(niuSetupReadyStillValid(false, true, true, true))
        assertFalse(niuSetupReadyStillValid(true, false, true, true))
        assertFalse(niuSetupReadyStillValid(true, true, false, true))
        assertFalse(niuSetupReadyStillValid(true, true, true, false))
    }

    @Test fun currentDeviceDiagnosticsSeparateAccountDeclarationSessionAndUnknown() {
        val declared = credentials.copy(
            projectionFeatures = mapOf(
                "wifi_navigation" to true,
                "sup_conf_network" to false,
                "bluetooth_pic_navigation" to true,
            ),
        )
        val otherDigest = niuBleDeviceDigest("11:22:33:44:55:66")
        // A live session for another candidate must never be attributed to the current device.
        val otherSession = niuCurrentDeviceCapabilityDiagnostics(
            currentVehicle = declared,
            vaultVehicle = declared,
            currentDeviceDigest = digest,
            connectedDeviceDigest = otherDigest,
            authorizedDeviceDigest = otherDigest,
            sessionAuthorized = true,
            observedProtocolVersion = 21,
            imageState = NiuLiveCapabilityState.BOUND,
            imageUnavailableReason = null,
            setupVerifiedLabel = "支持配网",
        )
        assertTrue(otherSession.authorization.contains("未知"))
        assertTrue(otherSession.authorization.contains("会话已验证").not())
        assertTrue(otherSession.protocol.contains("未知"))
        assertTrue(otherSession.setup.contains("账户声明"))
        assertTrue(otherSession.setup.contains("Wi-Fi 导航=支持"))
        assertTrue(otherSession.setup.contains("车辆网络配置=不支持"))
        assertTrue(otherSession.image.contains("会话未验证"))
        assertTrue(otherSession.image.contains("蓝牙图片导航=支持"))

        // Current device digest, connected device and authorized device must all be the same.
        val digestMismatch = niuCurrentDeviceCapabilityDiagnostics(
            currentVehicle = declared,
            vaultVehicle = declared,
            currentDeviceDigest = otherDigest,
            connectedDeviceDigest = digest,
            authorizedDeviceDigest = digest,
            sessionAuthorized = true,
            observedProtocolVersion = 21,
            imageState = NiuLiveCapabilityState.BOUND,
            imageUnavailableReason = null,
            setupVerifiedLabel = "支持配网",
        )
        assertTrue(digestMismatch.authorization.contains("未知"))
        assertTrue(digestMismatch.authorization.contains("会话已验证").not())
        assertTrue(digestMismatch.setup.contains("会话待验证"))
        assertTrue(digestMismatch.image.contains("会话未验证"))
        val connectedMismatch = niuCurrentDeviceCapabilityDiagnostics(
            currentVehicle = declared,
            vaultVehicle = declared,
            currentDeviceDigest = digest,
            connectedDeviceDigest = otherDigest,
            authorizedDeviceDigest = digest,
            sessionAuthorized = true,
            observedProtocolVersion = 21,
            imageState = NiuLiveCapabilityState.BOUND,
            imageUnavailableReason = null,
            setupVerifiedLabel = "支持配网",
        )
        assertTrue(connectedMismatch.authorization.contains("未知"))
        assertTrue(connectedMismatch.image.contains("会话未验证"))

        // Same current device with verified session shows session-verified values.
        val currentSession = niuCurrentDeviceCapabilityDiagnostics(
            currentVehicle = declared,
            vaultVehicle = declared,
            currentDeviceDigest = digest,
            connectedDeviceDigest = digest,
            authorizedDeviceDigest = digest,
            sessionAuthorized = true,
            observedProtocolVersion = 20,
            imageState = NiuLiveCapabilityState.BOUND,
            imageUnavailableReason = null,
            setupVerifiedLabel = "支持配网",
        )
        assertTrue(currentSession.authorization.contains("会话已验证"))
        assertTrue(currentSession.protocol.contains("会话已验证 v20"))
        assertTrue(currentSession.setup.contains("会话已验证"))
        assertTrue(currentSession.image.contains("会话已验证"))

        // Unknown declarations stay unknown and never claim support.
        val unknown = niuCurrentDeviceCapabilityDiagnostics(
            currentVehicle = credentials,
            vaultVehicle = credentials,
            currentDeviceDigest = digest,
            connectedDeviceDigest = null,
            authorizedDeviceDigest = null,
            sessionAuthorized = false,
            observedProtocolVersion = null,
            imageState = null,
            imageUnavailableReason = null,
            setupVerifiedLabel = "配网待验证",
        )
        assertTrue(unknown.setup.contains("Wi-Fi 导航=未知"))
        assertTrue(unknown.setup.contains("车辆网络配置=未知"))
        assertTrue(unknown.image.contains("蓝牙图片导航=未知"))
        assertTrue(unknown.protocol.contains("未知"))
        assertEquals(4, unknown.lines.size)
    }
}
