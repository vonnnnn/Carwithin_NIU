package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuKqiAuthorizedSdkTest {
    private class FakeHost : NiuKqiAuthHost {
        private class Attempt(val callback: (NiuKqiAuthResult) -> Unit)

        val attempts = mutableListOf<Attempt>()
        var accept = true

        override fun authenticate(
            credentials: NiuKqiCredentials,
            generation: Long,
            callback: (NiuKqiAuthResult) -> Unit,
        ): Boolean {
            attempts += Attempt(callback)
            return accept
        }

        fun authorize(index: Int) {
            attempts[index].callback(NiuKqiAuthResult.Authorized("00"))
        }

        fun reject(index: Int) {
            attempts[index].callback(NiuKqiAuthResult.Rejected(1, "synthetic"))
        }

        fun fail(index: Int) {
            attempts[index].callback(NiuKqiAuthResult.Failed("synthetic"))
        }
    }

    private val context = NiuLiveConnectionContext("AA:BB:CC:DD:EE:FF", 5L, 20)
    private val credentials = NiuKqiCredentials(
        bleMac = "AA:BB:CC:DD:EE:FF",
        blePassword = "synthetic-secret",
        protocolVersion = 20,
    )

    private fun session(host: NiuKqiAuthHost) =
        NiuKqiAuthorizedSdkSession(context, credentials, host)

    @Test fun allNiuHotspotsUseV21OnlyForTheMatchedSession() {
        val saved = credentials.copy(projectionFeatures = mapOf(
            "wifi_navigation" to true, "sup_conf_network" to false))
        val live = context.copy(protocolVersion = 21)
        for (model in InstrumentModel.entries.filter { it.usesNiu }) {
            val enabled = niuPhoneHotspotCompatibility(model, NiuConnectionMode.PHONE_HOTSPOT)
            val negotiated = niuSetupHandshakeCredentials(saved, live, enabled)
            assertEquals(saved.copy(protocolVersion = 21), negotiated)
            assertEquals(20, saved.protocolVersion)
            for (mode in NiuConnectionMode.entries.filter { it != NiuConnectionMode.PHONE_HOTSPOT }) {
                assertFalse(niuPhoneHotspotCompatibility(model, mode))
            }
        }
        assertTrue(niuSetupHandshakeCredentials(saved, live, false) === saved)
        assertTrue(niuSetupHandshakeCredentials(saved, context, true) === saved)
        assertTrue(niuSetupHandshakeCredentials(saved, live.copy(peer = "AA:BB:CC:DD:EE:00"), true) === saved)
        assertTrue(niuSetupHandshakeCredentials(saved, live.copy(generation = 0), true) === saved)
        assertTrue(niuSetupHandshakeCredentials(credentials, live, true) === credentials)
        val v21 = saved.copy(protocolVersion = 21)
        assertTrue(niuSetupHandshakeCredentials(v21, context, true) === v21)
    }

    private fun request(runId: Long, attemptId: Long) = NiuVehicleAuthRequest(
        runId = runId,
        attemptId = attemptId,
        generation = context.generation,
        attempt = 1,
        maxAttempts = NIU_VEHICLE_AUTH_MAX_ATTEMPTS,
        timeoutMillis = NIU_VEHICLE_AUTH_TIMEOUT_MILLIS,
        origin = NiuVehicleAuthOrigin.AUTHORIZED_ADAPTER,
    )

    @Test
    fun lateOrDuplicateResultFromCancelledAttemptNeverDisturbsTheActiveRetry() {
        val host = FakeHost()
        val session = session(host)
        val responsesA = mutableListOf<NiuVehicleAuthResponse>()
        val responsesB = mutableListOf<NiuVehicleAuthResponse>()

        val first = request(runId = 1L, attemptId = 1L)
        assertTrue(session.submit(first) { responsesA += it })
        session.cancel(first)

        val retry = request(runId = 1L, attemptId = 2L)
        assertTrue(session.submit(retry) { responsesB += it })

        host.authorize(0)
        assertFalse(session.isAuthorized())
        assertTrue(responsesA.isEmpty())
        assertTrue(responsesB.isEmpty())

        // Cancelling the old attempt again must not clear the active retry.
        session.cancel(first)
        host.authorize(1)
        assertTrue(session.isAuthorized())
        assertEquals(1, responsesB.size)
        assertTrue(responsesB.single() is NiuVehicleAuthResponse.Accepted)
        assertTrue(responsesA.isEmpty())

        // The same completion delivered twice is consumed only once.
        host.authorize(1)
        assertEquals(1, responsesB.size)
        assertTrue(responsesA.isEmpty())

        session.close()
        assertFalse(session.isAuthorized())
        assertEquals(0L, session.generation())
        host.authorize(1)
        assertEquals(1, responsesB.size)
    }

    @Test
    fun failedDispatchAndCloseMakeLateCallbacksInert() {
        val host = FakeHost()
        host.accept = false
        val session = session(host)
        val responses = mutableListOf<NiuVehicleAuthResponse>()

        assertFalse(session.submit(request(2L, 3L)) { responses += it })
        host.authorize(0)
        assertFalse(session.isAuthorized())
        assertTrue(responses.isEmpty())

        host.accept = true
        val pending = request(2L, 4L)
        assertTrue(session.submit(pending) { responses += it })
        session.close()
        host.authorize(1)
        assertFalse(session.isAuthorized())
        assertTrue(responses.isEmpty())
    }

    @Test
    fun phoneHotspotRequiresExplicitSupConfNetworkBranch() {
        val base = credentials.copy(
            protocolVersion = 20,
            projectionFeatures = mapOf("wifi_navigation" to true),
        )
        // Missing/unknown sup_conf_network must block instead of guessing false.
        assertFalse(niuPhoneHotspotCapable(false, 20, base, true))
        var active = base.copy(projectionFeatures = base.projectionFeatures + ("sup_conf_network" to false))
        assertTrue(niuPhoneHotspotCapable(false, 20, active, true))
        active = base.copy(projectionFeatures = base.projectionFeatures + ("sup_conf_network" to true))
        assertTrue(niuPhoneHotspotCapable(false, 20, active, true))
        // Protocol branch and capability prerequisites remain enforced.
        assertFalse(niuPhoneHotspotCapable(true, 20, active, true))
        assertFalse(niuPhoneHotspotCapable(false, 21, active, true))
        assertFalse(niuPhoneHotspotCapable(false, 20, active.copy(protocolVersion = 21), true))
        assertFalse(niuPhoneHotspotCapable(false, 20, active, false))
        assertFalse(niuPhoneHotspotCapable(false, 10, active, true))
        assertFalse(niuPhoneHotspotCapable(false, 20,
            base.copy(projectionFeatures = mapOf("wifi_navigation" to false, "sup_conf_network" to true)), true))
    }

    @Test
    fun rejectionAndTransientFailureStayInertAfterCancellation() {
        val host = FakeHost()
        val session = session(host)
        val responses = mutableListOf<NiuVehicleAuthResponse>()

        val rejected = request(3L, 5L)
        assertTrue(session.submit(rejected) { responses += it })
        session.cancel(rejected)
        host.reject(0)
        assertFalse(session.isAuthorized())
        assertTrue(responses.isEmpty())

        val transient = request(3L, 6L)
        assertTrue(session.submit(transient) { responses += it })
        session.cancel(transient)
        host.fail(1)
        assertFalse(session.isAuthorized())
        assertTrue(responses.isEmpty())
    }

    @Test
    fun v21WindPhotoChannelIsRealAndRequiresLiveSessionWithoutLegacyAes() {
        val ctx21 = NiuLiveConnectionContext("AA:BB:CC:DD:EE:FF", 7L, 21)
        var authorized = true
        val channel = NiuWindPhotoChannel(ctx21, 512) { if (authorized) "session-key-ref" else null }
        assertTrue(channel.isReady())
        assertTrue(channel.supportsV21)
        assertEquals(NiuNavigationChecksumCapability(v3 = true, v4 = false), channel.checksum)
        assertEquals(0x12, channel.target)
        assertEquals(NiuNavigationChecksumKind.SUM16, channel.checksum.kind)
        // v21 never uses the legacy v20 preparation commands or legacy AES transform.
        assertNull(channel.prepareFrame(NiuWindPhotoChannel.Preparation.ENTER))
        assertNull(channel.prepareFrame(NiuWindPhotoChannel.Preparation.STATUS))
        assertNull(channel.protect(ByteArray(16)))
        assertNull(channel.unprotect(ByteArray(16)))
        authorized = false
        assertFalse(channel.isReady())

        // Legacy 10/20 readiness still requires the exact 16-byte AES key.
        val legacy = NiuWindPhotoChannel(ctx21.copy(protocolVersion = 20), 247) { "00" }
        assertFalse(legacy.isReady())
        assertFalse(legacy.supportsV21)
        assertTrue(NiuWindPhotoChannel(ctx21.copy(protocolVersion = 20), 247) { "01".repeat(16) }.isReady())
    }
}
