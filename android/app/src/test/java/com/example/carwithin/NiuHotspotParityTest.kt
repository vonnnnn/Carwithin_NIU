package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test

class NiuHotspotParityTest {
    @Test fun onlyOverBudgetJpegRequestsSimplerTestArtwork() {
        assertTrue(niuBleAdaptiveJpeg(maxBytes = 3500) { ByteArray(3501) }.exceededBudget)
        assertFalse(niuBleAdaptiveJpeg(maxBytes = 3500) { ByteArray(3500) }.exceededBudget)
        assertFalse(niuBleAdaptiveJpeg(maxBytes = 3500) { null }.exceededBudget)
    }

    @Test fun candidateSearchLeavesTimeForOriginalAddressAndKeepsErrorsPrivate() {
        val wait = NiuPhoneHotspotTcpWait
        assertEquals(13_000_000_000L, wait.discoveryUntil(10_000_000_000L, 90_000_000_000L))
        assertEquals(88_500_000_000L, wait.discoveryUntil(88_000_000_000L, 90_000_000_000L))
        val e = java.net.ConnectException("172.20.10.3:11119 ECONNREFUSED (Connection refused)")
        assertEquals("ECONNREFUSED", wait.connectCode(java.io.IOException("wrapped", e)))
        assertEquals("CONNECT_TIMEOUT", wait.connectCode(java.net.SocketTimeoutException("172.20.10.3")))
        assertEquals("ConnectException", wait.connectCode(java.net.ConnectException("172.20.10.3")))
    }

    @Test fun absentTcpMayOnlyBeProbedAfterAcceptedHotspotSetup() {
        val field = byteArrayOf(78, 87, 0, 1, 10, 0, 0, 5, 3, 3).copyOf(40)
        assertTrue(niuDecodeProjectionStatus(field) is NiuProjectionStatusDecode.Invalid)
        val decoded = niuDecodeProjectionStatus(field, allowMissingPhoneTcp = true) as NiuProjectionStatusDecode.Decoded
        assertNull(decoded.snapshot.tcpRawStatus)
        assertFalse(decoded.snapshot.reportsTcpReady)
        val candidate = NiuVehicleProjectionInfo(decoded.snapshot.serverAddress, decoded.snapshot.hotspotState, false, true)
        assertTrue(candidate.canTryTcp(NiuConnectionMode.PHONE_HOTSPOT))
        assertFalse(candidate.canTryTcp(NiuConnectionMode.CONFIGURED_NETWORK))
        field[9] = 2
        assertTrue(niuDecodeProjectionStatus(field, allowMissingPhoneTcp = true) is NiuProjectionStatusDecode.Invalid)
    }

    @Test fun fxVideoPresetPreservesVehicleAndConnectionSettings() {
        for (model in listOf(InstrumentModel.NIU_FX_PRO_2025, InstrumentModel.NIU_NX_PRO_2025)) {
            val current = NiuSettings.defaultFor(model).copy(hotspotIpOverride = "192.168.45.2")
            val fx = NiuSettings.niuFxProVideo(current).sanitizedFor(model)
            assertEquals(800 to 336, fx.width to fx.height)
            assertEquals(15, fx.effectiveFps())
            assertEquals(1_000_000, fx.effectiveBitrate)
            assertEquals(2, fx.gopSeconds)
            assertEquals(22, fx.effectiveSpsLevel)
            assertEquals(NiuPacketFormat.TIMESTAMP_COUNTDOWN, fx.effectivePacketFormat)
            assertEquals(current.connectionMode, fx.connectionMode)
            assertEquals(current.hotspotIpOverride, fx.hotspotIpOverride)
            assertEquals(current.nxPro2025, fx.nxPro2025)
            assertEquals(current.fxPro2025, fx.fxPro2025)
            assertEquals(fx, NiuSettings.niuFxProVideo(fx))
        }
    }

    @Test fun serviceStartupRetriesAreBoundedAndDiagnosticsRedactAddresses() {
        val wait = NiuPhoneHotspotTcpWait
        assertEquals(90_000L, wait.BUDGET_MS)
        assertEquals(listOf(2000L, 2000L, 2000L, 5000L, 5000L), (0..4).map(wait::gapAfterFailure))
        assertEquals(175L, wait.connectTimeoutMs(175))
        assertEquals(1500L, wait.connectTimeoutMs(90_000))
        assertEquals(4_000L, wait.connectTimeoutMs(90_000, 4))
        assertEquals(175L, wait.connectTimeoutMs(175, 7))
        assertEquals(listOf(2, 5, 8), (1..9).filter { wait.shouldRecheckAddress(it, 10_000) })
        assertFalse(wait.shouldRecheckAddress(5, 2_999))
        assertTrue(wait.isTransientConnectError(java.net.ConnectException()))
        assertFalse(wait.isTransientConnectError(IllegalArgumentException()))
        val address = "192.0.2.42"
        val progress = wait.progress(2, 1000, 44000, true, 2000, address)
        assertFalse(progress.diagnostic.contains(address))
    }

    @Test fun pressureLowersFrameRateThenStableWritesRecoverWithoutExceedingUserLimits() {
        val policy = NiuPhoneHotspotAdaptivePolicy(true, 60, 6_000_000)
        assertEquals(15, policy.targetFps)
        assertEquals(1_000_000, policy.bitrate)
        for (tick in 0..12) policy.recordWrite(5.0, 32768, tick * 500L)
        assertEquals(5, policy.targetFps)
        for (tick in 13..120) policy.recordWrite(5.0, 0, tick * 500L)
        assertEquals(15, policy.targetFps)
        assertEquals(3, policy.effectiveFps(3))
        assertEquals(500_000, NiuPhoneHotspotAdaptivePolicy(true, 3, 500_000).bitrate)
        assertEquals(60, NiuPhoneHotspotAdaptivePolicy(false, 60, 6_000_000).targetFps)
    }

    @Test fun ticketRefreshPreservesVehicleAndRejectsDifferentIdentityOrProtocol() {
        val bound = NiuKqiCredentials("00:11:22:33:44:55", "previous", vehicleLabel = "Ultra")
        val fresh = bound.copy(blePassword = "replacement", vehicleLabel = null)
        assertEquals(bound.copy(blePassword = "replacement"), NiuKqiCredentialVault.mergeRefresh(bound, fresh))
        assertNull(NiuKqiCredentialVault.mergeRefresh(bound, fresh.copy(bleMac = "00:11:22:33:44:56")))
        assertNull(NiuKqiCredentialVault.mergeRefresh(bound, fresh.copy(protocolVersion = 21)))
    }
}
