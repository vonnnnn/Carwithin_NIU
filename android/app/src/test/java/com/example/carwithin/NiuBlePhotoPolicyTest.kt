package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test

class NiuBlePhotoPolicyTest {
    private val binding = NiuLiveConnectionContext("01:02:03:04:05:06", 1L, 20)

    private class SyntheticAuthHost : NiuKqiAuthHost {
        private var pending: ((NiuKqiAuthResult) -> Unit)? = null

        override fun authenticate(
            credentials: NiuKqiCredentials,
            generation: Long,
            callback: (NiuKqiAuthResult) -> Unit,
        ): Boolean {
            pending = callback
            return true
        }

        fun authorize() {
            pending?.invoke(NiuKqiAuthResult.Authorized("synthetic-session-key"))
        }
    }

    private fun authorizedSdkSession(
        credentials: NiuKqiCredentials,
        context: NiuLiveConnectionContext,
    ): NiuKqiAuthorizedSdkSession {
        val host = SyntheticAuthHost()
        val session = NiuKqiAuthorizedSdkSession(context, credentials, host, windEnabled = true)
        val request = NiuVehicleAuthRequest(
            runId = 1L,
            attemptId = 1L,
            generation = context.generation,
            attempt = 1,
            maxAttempts = NIU_VEHICLE_AUTH_MAX_ATTEMPTS,
            timeoutMillis = NIU_VEHICLE_AUTH_TIMEOUT_MILLIS,
            origin = NiuVehicleAuthOrigin.AUTHORIZED_ADAPTER,
        )
        assertTrue(session.submit(request) {})
        host.authorize()
        assertTrue(session.isAuthorized())
        return session
    }

    @Test fun explicitFlagsAndPeerMatch() {
        val vehicle = NiuKqiCredentials(binding.peer, "test")
        assertNull(NiuBlePhotoPolicy.blocked(vehicle, binding))
        assertNull(NiuBlePhotoPolicy.blocked(vehicle.copy(projectionFeatures =
            mapOf("bluetooth_pic_navigation" to true, "wifi_navigation" to true)), binding))
        assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, NiuBlePhotoPolicy.blocked(null, binding))
        assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, NiuBlePhotoPolicy.blocked(vehicle, binding.copy(protocolVersion = 21)))
        assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, NiuBlePhotoPolicy.blocked(vehicle, binding.copy(peer = "12:23:34:45:56:67")))
    }

    @Test fun onlyExplicitTrueTicket20OnLive21KeepsOtherMismatchesRefused() {
        val p = NiuBlePhotoPolicy
        for (ticket in listOf(10, 20, 21, 30)) for (live in listOf(10, 20, 21)) {
            for (support in listOf(true, false, null)) {
                val features = support?.let { mapOf("bluetooth_pic_navigation" to it) }.orEmpty()
                val credentials = NiuKqiCredentials(binding.peer, "synthetic-secret",
                    protocolVersion = ticket, projectionFeatures = features)
                val context = binding.copy(protocolVersion = live)
                val same = ticket == live && ticket in setOf(10, 20, 21)
                val compatible = ticket == 20 && live == 21 && support == true
                val allowed = (same && support != false) || compatible
                val reason = p.blocked(credentials, context)
                assertEquals("ticket=$ticket live=$live support=$support", allowed, reason == null)
                if (allowed) {
                    assertNull(p.diagnostic(credentials, context))
                } else {
                    assertNotNull(reason)
                    if (support == false) assertEquals(p.UNSUPPORTED, reason)
                    else assertEquals(p.AUTH_CHANGED, reason)
                }
                if (support == true) {
                    assertEquals(p.AUTH_CHANGED, p.blocked(credentials, context.copy(peer = "12:23:34:45:56:67")))
                    assertEquals(p.AUTH_CHANGED, p.blocked(credentials, context.copy(generation = 0L)))
                    assertEquals(p.AUTH_CHANGED, p.blocked(null, context))
                    val detail = p.diagnostic(credentials, context)
                    assertFalse(detail.orEmpty().contains("synthetic-secret"))
                    assertFalse(detail.orEmpty().contains(binding.peer))
                }
            }
        }
    }

    @Test fun reverseTicket21OnLive20RequiresValidLegacySessionKeyAndSafeDiagnostics() {
        val p = NiuBlePhotoPolicy
        val context = binding.copy(protocolVersion = 20)
        val ticket = NiuKqiCredentials(
            binding.peer,
            "synthetic-secret",
            protocolVersion = 21,
            projectionFeatures = mapOf("bluetooth_pic_navigation" to true),
        )
        val validKeys = listOf("0123456789abcdef", "00112233445566778899aabbccddeeff")
        for (key in validKeys) {
            assertTrue(key, p.validLegacy20SessionKey(key))
            assertNull(p.blocked(ticket, context, key))
            assertNull(p.blocked(ticket, context, sessionKey = key))
            assertNull(p.diagnostic(ticket, context, sessionKey = key))
            assertTrue(p.evidenceAllowed(ticket, context))
            assertEquals(p.AUTH_CHANGED, p.blocked(ticket, context, key, credentialsChanged = true))
            assertEquals(p.DIAGNOSTIC_CREDENTIALS_CHANGED,
                p.diagnostic(ticket, context, credentialsChanged = true, sessionKey = key))
            assertEquals(p.AUTH_CHANGED,
                p.blocked(ticket, context.copy(peer = "12:23:34:45:56:67"), key))
            assertEquals(p.AUTH_CHANGED, p.blocked(ticket, context.copy(generation = 0L), key))
        }
        for (key in listOf(
            null, "", "00", "0".repeat(31), "z".repeat(32), "00112233445566778899aabbccddee0g",
        )) {
            assertFalse(key.orEmpty(), p.validLegacy20SessionKey(key))
            assertEquals(key, p.AUTH_CHANGED, p.blocked(ticket, context, key))
            assertNotNull(key, p.blocked(ticket, context, key))
            val detail = p.diagnostic(ticket, context, sessionKey = key)
            assertEquals(p.DIAGNOSTIC_SESSION_KEY_INVALID, detail)
            assertFalse(detail!!.contains("synthetic-secret"))
            if (!key.isNullOrEmpty() && key == "z".repeat(32)) assertFalse(detail.contains(key))
            // Evidence is recorded only after the strictly key-checked channel confirms.
            assertTrue(p.evidenceAllowed(ticket, context))
        }
        // Forward v20 ticket on live v21 still needs no legacy key.
        val forward = ticket.copy(protocolVersion = 20)
        val live21 = binding.copy(protocolVersion = 21)
        for (key in listOf(null, "00")) {
            assertNull(p.blocked(forward, live21, key))
            assertTrue(p.evidenceAllowed(forward, live21))
        }
        // Same-version, unknown/null support and explicit false keep prior semantics.
        assertNull(p.blocked(ticket, binding.copy(protocolVersion = 21), null))
        assertTrue(p.evidenceAllowed(ticket, binding.copy(protocolVersion = 21)))
        val denied = ticket.copy(projectionFeatures = mapOf("bluetooth_pic_navigation" to false))
        assertEquals(p.UNSUPPORTED, p.blocked(denied, context, validKeys[0]))
        assertFalse(p.evidenceAllowed(denied, context))
        val unknown = ticket.copy(projectionFeatures = emptyMap())
        assertEquals(p.AUTH_CHANGED, p.blocked(unknown, context, validKeys[0]))
        assertNotNull(p.diagnostic(unknown, context, sessionKey = validKeys[0]))
        assertFalse(p.evidenceAllowed(unknown, context))
        // Evidence history requires the same device, valid generation and protocol capability.
        assertFalse(p.evidenceAllowed(null, context))
        assertFalse(p.evidenceAllowed(ticket, context.copy(peer = "12:23:34:45:56:67")))
        assertFalse(p.evidenceAllowed(ticket, context.copy(generation = 0L)))
        assertFalse(p.evidenceAllowed(ticket.copy(protocolVersion = 10), context))
        assertTrue(p.evidenceAllowed(ticket.copy(projectionFeatures = emptyMap()), live21))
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

    @Test fun photoPolicyDiagnosticsKeepLegacyStringsAndSeparatePreconditions() {
        val saved20 = NiuKqiCredentials(binding.peer, "synthetic-secret", protocolVersion = 20)
        assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, NiuBlePhotoPolicy.blocked(null, binding))
        assertEquals(NiuBlePhotoPolicy.DIAGNOSTIC_CREDENTIALS_UNAVAILABLE,
            NiuBlePhotoPolicy.diagnostic(null, binding))
        assertEquals(NiuBlePhotoPolicy.DIAGNOSTIC_CREDENTIALS_CHANGED,
            NiuBlePhotoPolicy.diagnostic(saved20, binding, credentialsChanged = true))
        assertEquals(NiuBlePhotoPolicy.DIAGNOSTIC_SESSION_CHANGED,
            NiuBlePhotoPolicy.diagnostic(saved20, binding.copy(generation = 0L)))
        val protocolMismatch = NiuBlePhotoPolicy.diagnostic(saved20, binding.copy(protocolVersion = 21))
        assertEquals("图片通道未开启：已保存协议 v20 与当前 GATT v21 不一致。", protocolMismatch)
        assertEquals(NiuBlePhotoPolicy.DIAGNOSTIC_PEER_MISMATCH,
            NiuBlePhotoPolicy.diagnostic(saved20, binding.copy(peer = "12:23:34:45:56:67")))
        val unsupported = saved20.copy(projectionFeatures = mapOf("bluetooth_pic_navigation" to false))
        assertEquals(NiuBlePhotoPolicy.UNSUPPORTED, NiuBlePhotoPolicy.blocked(unsupported, binding))
        assertEquals(NiuBlePhotoPolicy.UNSUPPORTED, NiuBlePhotoPolicy.diagnostic(unsupported, binding))
        assertNull(NiuBlePhotoPolicy.diagnostic(saved20, binding))
        val invalidProtocol = NiuBlePhotoPolicy.diagnostic(saved20.copy(protocolVersion = 30), binding)
        assertEquals("图片通道未开启：已保存协议 无效版本 与当前 GATT v20 不一致。", invalidProtocol)
        assertFalse(invalidProtocol!!.contains("30"))
        assertFalse(protocolMismatch!!.contains(binding.peer))
        assertFalse(protocolMismatch.contains("synthetic-secret"))
    }

    @Test fun kqiFactoryDiagnosticsDistinguishMissingAndMismatchedCredentials() {
        val valid = NiuKqiCredentials(
            bleMac = binding.peer,
            blePassword = "synthetic-secret",
            bleName = "PRIVATE-NAME",
            protocolVersion = 20,
        )
        val diagnostics = listOf(
            niuKqiFactoryDiagnostic(null, binding),
            niuKqiFactoryDiagnostic(valid, binding.copy(generation = 0L)),
            niuKqiFactoryDiagnostic(valid.copy(protocolVersion = 30), binding),
            niuKqiFactoryDiagnostic(valid, binding.copy(peer = "12:23:34:45:56:67")),
        )
        assertEquals(NIU_KQI_FACTORY_CREDENTIALS_UNAVAILABLE, diagnostics[0])
        assertEquals(NIU_KQI_FACTORY_GENERATION_INVALID, diagnostics[1])
        assertEquals(NIU_KQI_FACTORY_CREDENTIALS_INVALID, diagnostics[2])
        assertEquals(NIU_KQI_FACTORY_PEER_MISMATCH, diagnostics[3])
        assertNull(niuKqiFactoryDiagnostic(valid, binding))
        for (line in diagnostics.filterNotNull()) {
            assertFalse(line.contains("synthetic-secret"))
            assertFalse(line.contains("PRIVATE-NAME"))
            assertFalse(line.contains(binding.peer))
            assertFalse(line.contains("12:23:34:45:56:67"))
        }
    }

    @Test fun sdkImageDecisionLogsExactSafeReasonsWithoutChangingLegacyReason() {
        val log = NiuBleDiagnosticLog.shared()
        val context = NiuLiveConnectionContext(binding.peer, 7L, 21)
        val saved = NiuKqiCredentials(
            bleMac = binding.peer,
            blePassword = "synthetic-secret",
            bleAes = "synthetic-aes",
            bleName = "PRIVATE-NAME",
            protocolVersion = 20,
            vehicleLabel = "PRIVATE-LABEL",
        )
        try {
            NiuKqiCredentialVault.clear()
            val session = authorizedSdkSession(saved, context)

            log.clear()
            var capabilities = session.capabilities()
            assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, capabilities.imageUnavailableReason)
            assertTrue(log.snapshot().vehicle.single().endsWith(
                NiuBlePhotoPolicy.DIAGNOSTIC_CREDENTIALS_UNAVAILABLE))

            NiuKqiCredentialVault.store(saved)
            log.clear()
            capabilities = session.capabilities()
            assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, capabilities.imageUnavailableReason)
            assertTrue(log.snapshot().vehicle.single().endsWith(
                "图片通道未开启：已保存协议 v20 与当前 GATT v21 不一致。"))

            NiuKqiCredentialVault.store(saved.copy(vehicleLabel = "PRIVATE-CHANGED"))
            log.clear()
            capabilities = session.capabilities()
            assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, capabilities.imageUnavailableReason)
            assertTrue(log.snapshot().vehicle.single().endsWith(
                NiuBlePhotoPolicy.DIAGNOSTIC_CREDENTIALS_CHANGED))

            val safeText = log.snapshot().vehicle.joinToString()
            for (private in listOf("synthetic-secret", "synthetic-aes", "synthetic-session-key",
                "PRIVATE-NAME", "PRIVATE-LABEL", "PRIVATE-CHANGED", binding.peer)) {
                assertFalse(private, safeText.contains(private))
            }
        } finally {
            NiuKqiCredentialVault.clear()
            log.clear()
        }
    }

    @Test fun windPhotoRefusalLogsExactReasonAndKeepsLegacyFailureString() {
        val log = NiuBleDiagnosticLog.shared()
        val context = NiuLiveConnectionContext(binding.peer, 7L, 21)
        val channel = NiuWindPhotoChannel(context, 247) { null }
        val session = NiuBleMixedWriteSession(channel)
        try {
            NiuKqiCredentialVault.clear()
            log.clear()
            assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, session.photoRefusal())
            assertTrue(log.snapshot().vehicle.single().endsWith(
                NiuBlePhotoPolicy.DIAGNOSTIC_CREDENTIALS_UNAVAILABLE))

            NiuKqiCredentialVault.store(NiuKqiCredentials(
                bleMac = binding.peer, blePassword = "synthetic-secret", protocolVersion = 20))
            log.clear()
            assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, session.photoRefusal())
            assertTrue(log.snapshot().vehicle.single().endsWith(
                "图片通道未开启：已保存协议 v20 与当前 GATT v21 不一致。"))

            NiuKqiCredentialVault.store(NiuKqiCredentials(
                bleMac = binding.peer, blePassword = "synthetic-secret", protocolVersion = 21))
            log.clear()
            assertEquals(NiuBlePhotoPolicy.AUTH_CHANGED, session.photoRefusal())
            assertTrue(log.snapshot().vehicle.single().endsWith(
                NiuBlePhotoPolicy.DIAGNOSTIC_CHANNEL_NOT_READY))
            assertNotEquals(NiuBlePhotoPolicy.DIAGNOSTIC_CREDENTIALS_CHANGED,
                NiuBlePhotoPolicy.DIAGNOSTIC_CHANNEL_NOT_READY)

            NiuKqiCredentialVault.store(NiuKqiCredentials(
                bleMac = binding.peer, blePassword = "synthetic-secret", protocolVersion = 21,
                projectionFeatures = mapOf("bluetooth_pic_navigation" to false)))
            log.clear()
            assertEquals(NiuBlePhotoPolicy.UNSUPPORTED, session.photoRefusal())
            assertTrue(log.snapshot().vehicle.single().endsWith(NiuBlePhotoPolicy.UNSUPPORTED))
        } finally {
            NiuKqiCredentialVault.clear()
            log.clear()
        }
    }

    @Test fun credentialStoreFailureLogsFixedSafeReasonWithoutChangingResult() {
        val log = NiuBleDiagnosticLog.shared()
        try {
            NiuKqiCredentialVault.clear()
            log.clear()
            val invalid = NiuKqiCredentials(
                bleMac = binding.peer,
                blePassword = "synthetic-secret",
                bleName = "PRIVATE-NAME",
                protocolVersion = 30,
            )
            assertFalse(NiuKqiCredentialVault.store(invalid))
            assertNull(NiuKqiCredentialVault.current())
            val line = log.snapshot().vehicle.single()
            val body = Regex(
                """^\d{2}:\d{2}:\d{2}\.\d{3}  (${Regex.escape(NIU_KQI_CREDENTIAL_STORE_INVALID_LOG)})$""",
            ).matchEntire(line)?.groupValues?.get(1)
            assertNotNull(line, body)
            assertFalse(line.contains("synthetic-secret"))
            assertFalse(line.contains("PRIVATE-NAME"))
            assertFalse(line.contains(binding.peer))
            assertFalse(body!!.contains("30"))
        } finally {
            NiuKqiCredentialVault.clear()
            log.clear()
        }
    }

    @Test fun wheelAuxiliaryDiagnosticsExplainCredentialAndPresetBlockersOncePerCause() {
        fun blocker(
            preset: String? = "aa",
            vehicle: String? = "aa",
            wheel: Boolean = true,
            mode: NiuConnectionMode? = NiuConnectionMode.DASHBOARD_WIFI,
            compatibility: Boolean = false,
            running: Boolean = true,
        ) = niuWheelAuxiliaryBlockReason(
            usesNiu = true,
            outputRunning = running,
            connectionMode = mode,
            dashboardCompatibility = compatibility,
            wheelEnabled = wheel,
            selectedPresetDigest = preset,
            currentVehicleDigest = vehicle,
            otherBleSessionActive = false,
            setupBleActive = false,
        )
        assertEquals(NiuWheelAuxiliaryBlocker.NO_CREDENTIALS, blocker(vehicle = null))
        assertEquals(NiuWheelAuxiliaryBlocker.NO_PRESET, blocker(preset = null))
        assertEquals(NiuWheelAuxiliaryBlocker.PRESET_MISMATCH, blocker(preset = "bb", vehicle = "aa"))
        assertNull(blocker(preset = "aa", vehicle = "aa"))
        assertNull(blocker(vehicle = null, wheel = false))
        assertNull(blocker(preset = null, compatibility = true))
        assertNull(blocker(preset = null, mode = NiuConnectionMode.PHONE_HOTSPOT))
        assertNull(blocker(preset = null, running = false))
        assertEquals(
            "魔术轮蓝牙：缺少已保存的车辆凭据，跳过辅助连接；Wi-Fi 投屏继续",
            NiuWheelAuxiliaryBlocker.NO_CREDENTIALS.message,
        )
        assertEquals(
            "魔术轮蓝牙：未选择蓝牙预设，跳过辅助连接；Wi-Fi 投屏继续",
            NiuWheelAuxiliaryBlocker.NO_PRESET.message,
        )
        assertEquals(
            "魔术轮蓝牙：所选蓝牙预设与当前车辆不匹配，跳过辅助连接；Wi-Fi 投屏继续",
            NiuWheelAuxiliaryBlocker.PRESET_MISMATCH.message,
        )
        val gate = NiuWheelAuxiliaryDiagnosticGate()
        assertEquals(NiuWheelAuxiliaryBlocker.NO_CREDENTIALS.message,
            gate.update(NiuWheelAuxiliaryBlocker.NO_CREDENTIALS))
        assertNull(gate.update(NiuWheelAuxiliaryBlocker.NO_CREDENTIALS))
        assertEquals(NiuWheelAuxiliaryBlocker.NO_PRESET.message,
            gate.update(NiuWheelAuxiliaryBlocker.NO_PRESET))
        assertNull(gate.update(null))
        assertEquals(NiuWheelAuxiliaryBlocker.NO_PRESET.message,
            gate.update(NiuWheelAuxiliaryBlocker.NO_PRESET))
        for (reason in NiuWheelAuxiliaryBlocker.entries) {
            assertTrue(reason.message.startsWith("魔术轮蓝牙："))
            assertFalse(reason.message.contains(binding.peer))
        }
    }

    @Test fun wheelTerminalDiagnosticsSeparateVehicleDenialAndTimeout() {
        assertEquals("车辆拒绝授权，辅助连接未完成；Wi-Fi 投屏继续",
            niuWheelAuxiliaryTerminalReason(
                status = NiuLiveAuthorizationStatus.DENIED,
                connectionFailed = false,
                timedOut = false,
            ))
        assertEquals("车辆授权超时，辅助连接未完成；Wi-Fi 投屏继续",
            niuWheelAuxiliaryTerminalReason(
                status = NiuLiveAuthorizationStatus.TIMED_OUT,
                connectionFailed = false,
                timedOut = false,
            ))
        assertEquals("蓝牙连接失败或断开，辅助连接未完成；Wi-Fi 投屏继续",
            niuWheelAuxiliaryTerminalReason(
                status = NiuLiveAuthorizationStatus.PENDING,
                connectionFailed = true,
                timedOut = false,
            ))
        assertEquals("辅助连接超时，未完成；Wi-Fi 投屏继续",
            niuWheelAuxiliaryTerminalReason(
                status = NiuLiveAuthorizationStatus.PENDING,
                connectionFailed = false,
                timedOut = true,
            ))
    }
}
