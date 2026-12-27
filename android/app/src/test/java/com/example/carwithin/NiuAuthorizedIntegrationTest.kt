package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuAuthorizedIntegrationTest {
    private class Adapter(
        private var ready: Boolean = true,
        private val family: NiuNavigationFamily = NiuNavigationFamily.DB_PNG_V3,
        private val extended: Boolean = false,
        private val advanceOnSubmit: Boolean = false,
        private val callAck: Boolean = true,
    ) : NiuAuthorizedNavigationAdapter {
        var submitted: Int = 0
        var acknowledgedCallbacks: Int = 0
        var stopped: Boolean = false
        private var generationValue: Long = 5L
        override fun isReady(): Boolean = ready
        override fun family(): NiuNavigationFamily = family
        override fun supportsExtended(): Boolean = extended
        override fun generation(): Long = generationValue
        override fun submit(preview: NiuNavigationPreview, acknowledged: (Boolean) -> Unit): Boolean {
            submitted++
            acknowledgedCallbacks++
            if (advanceOnSubmit) generationValue++
            if (callAck) acknowledged(true)
            return ready
        }
        override fun stop() { stopped = true }
    }

    private class Transport(private var ready: Boolean = true) : NiuAuthorizedImageTransport {
        var stopped = false
        override fun isReady(): Boolean = ready
        override fun session(): NiuBleFileSession = NiuBleLocalLoopbackSession(247, 21)
        override fun stop() { stopped = true }
    }

    private class Projection(
        private var ready: Boolean = true,
        private val value: NiuVehicleProjectionInfo? = null,
    ) : NiuAuthorizedVehicleProjectionSession {
        override fun isReady(): Boolean = ready
        override fun generation(): Long = 3L
        override fun queryProjectionInfo(timeoutMillis: Long): NiuVehicleProjectionInfo? =
            if (ready) value else null
        override fun stop() = Unit
    }

    private class ProjectionProvider(
        private var authorized: Boolean = true,
        private var activeGeneration: Long = 5L,
        private var replyGeneration: Long = 5L,
        private var navigation: NiuProjectionNavigationReply = NiuProjectionNavigationReply.ALLOWED_IDLE,
        private var data: ByteArray = projectionStatus(),
        private var tcpReady: Boolean = true,
        private var statusCode: Int? = null,
    ) : NiuAuthorizedProjectionEventSource {
        var stopped = false
        override fun isAuthorized(): Boolean = authorized
        override fun activeGeneration(): Long = activeGeneration
        override fun requestProjectionStatus(timeoutMillis: Long): NiuAuthorizedProjectionStatusReply =
            NiuAuthorizedProjectionStatusReply(replyGeneration, navigation, data, statusCode)
        override fun isTcpReady(rawStatus: Int): Boolean = tcpReady
        override fun stop() { stopped = true }
        fun setAuthorized(value: Boolean) { authorized = value }
        fun setActiveGeneration(value: Long) { activeGeneration = value }
        fun setReplyGeneration(value: Long) { replyGeneration = value }
        fun setNavigation(value: NiuProjectionNavigationReply) { navigation = value }
        fun setData(value: ByteArray) { data = value }
        fun setTcpReady(value: Boolean) { tcpReady = value }
        fun setStatusCode(value: Int?) { statusCode = value }
    }

    private companion object {
        fun projectionStatus(
            address: ByteArray = byteArrayOf(192.toByte(), 168.toByte(), 43.toByte(), 2.toByte()),
            tcp: Int = 7,
            hotspot: Int = 3,
            padding: Int = 0,
        ): ByteArray {
            val data = ByteArray(40) { padding.toByte() }
            data[0] = 'N'.code.toByte()
            data[1] = 'W'.code.toByte()
            data[2] = 0
            var index = 3
            data[index++] = 3
            data[index++] = hotspot.toByte()
            data[index++] = 1
            address.copyInto(data, index)
            index += address.size
            data[index++] = 2
            data[index++] = tcp.toByte()
            data[index++] = 4
            data[index++] = 0
            data[index++] = 5
            data[index++] = 0
            data[index++] = 6
            data[index] = 0
            return data
        }
    }

    @Test fun noInjectedAdapterKeepsEveryRealPathUnavailable() {
        assertFalse(NiuAuthorizedIntegration.navigationAvailability().available)
        assertFalse(NiuAuthorizedIntegration.imageAvailability().available)
        assertFalse(NiuAuthorizedIntegration.projectionAvailability().available)
        assertFalse(NiuAuthorizedIntegration.submitNavigation(
            (niuNavigationAssemble(
                NiuNavigationFamily.DB_PNG_V3,
                NiuNavigationInput(2, 100),
                true,
            ) as NiuNavigationAssembly.Success).preview,
        ))
    }

    @Test fun navigationAvailabilityComesFromTheSessionNotTheLocalPicker() {
        val adapter = Adapter(extended = true, family = NiuNavigationFamily.ECU_PNG_V4)
        NiuAuthorizedIntegration.attachNavigationAdapter(adapter)
        try {
            val available = NiuAuthorizedIntegration.navigationAvailability()
            assertTrue(available.available)
            assertEquals(NiuNavigationFamily.ECU_PNG_V4, available.family)
            assertTrue(available.extended)
            val preview = (niuNavigationAssemble(
                NiuNavigationFamily.ECU_PNG_V4,
                NiuNavigationInput(3, 80, 1000, 10, 5, "路"),
                false,
            ) as NiuNavigationAssembly.Success).preview
            assertEquals(0, adapter.submitted)
            var acknowledged = false
            assertTrue(NiuAuthorizedIntegration.submitNavigation(preview) { acknowledged = it })
            assertEquals(1, adapter.submitted)
            assertEquals(1, adapter.acknowledgedCallbacks)
            assertTrue(acknowledged)
            val wrongFamily = preview.copy(family = NiuNavigationFamily.DB_PNG_V3)
            assertFalse(NiuAuthorizedIntegration.submitNavigation(wrongFamily))
            assertEquals(1, adapter.submitted)
        } finally {
            NiuAuthorizedIntegration.detachNavigationAdapter(adapter)
        }
    }

    @Test fun staleGenerationAcknowledgementIsNotCountedAsSuccess() {
        val adapter = Adapter(advanceOnSubmit = true)
        NiuAuthorizedIntegration.attachNavigationAdapter(adapter)
        try {
            val preview = (niuNavigationAssemble(
                NiuNavigationFamily.DB_PNG_V3, NiuNavigationInput(2, 100), true,
            ) as NiuNavigationAssembly.Success).preview
            var acknowledged = true
            assertTrue(NiuAuthorizedIntegration.submitNavigation(preview) { acknowledged = it })
            assertFalse(acknowledged)
        } finally {
            NiuAuthorizedIntegration.detachNavigationAdapter(adapter)
        }
    }

    @Test fun booleanAcceptanceIsNotAnAcknowledgement() {
        val adapter = Adapter(callAck = false)
        NiuAuthorizedIntegration.attachNavigationAdapter(adapter)
        try {
            val preview = (niuNavigationAssemble(
                NiuNavigationFamily.DB_PNG_V3, NiuNavigationInput(2, 100), true,
            ) as NiuNavigationAssembly.Success).preview
            var acknowledged = false
            assertTrue(NiuAuthorizedIntegration.submitNavigation(preview) { acknowledged = it })
            assertFalse(acknowledged)
            assertEquals(1, adapter.acknowledgedCallbacks)
        } finally {
            NiuAuthorizedIntegration.detachNavigationAdapter(adapter)
        }
    }

    @Test fun notReadyAdaptersRefuseWithoutCountingASubmit() {
        val adapter = Adapter(ready = false)
        NiuAuthorizedIntegration.attachNavigationAdapter(adapter)
        try {
            assertFalse(NiuAuthorizedIntegration.navigationAvailability().available)
            val preview = (niuNavigationAssemble(
                NiuNavigationFamily.DB_PNG_V3, NiuNavigationInput(2, 100), true,
            ) as NiuNavigationAssembly.Success).preview
            assertFalse(NiuAuthorizedIntegration.submitNavigation(preview))
            assertEquals(0, adapter.submitted)
        } finally {
            NiuAuthorizedIntegration.detachNavigationAdapter(adapter)
        }
    }

    @Test fun imageTransportAvailabilityExplainsUnreadyAndReadyStates() {
        val transport = Transport(ready = false)
        NiuAuthorizedIntegration.attachImageTransport(transport)
        try {
            assertFalse(NiuAuthorizedIntegration.imageAvailability().available)
            assertTrue(NiuAuthorizedIntegration.imageAvailability().reason.contains("未就绪"))
        } finally {
            NiuAuthorizedIntegration.detachImageTransport(transport)
        }
        val ready = Transport()
        NiuAuthorizedIntegration.attachImageTransport(ready)
        try {
            val available = NiuAuthorizedIntegration.imageAvailability()
            assertTrue(available.available)
            assertEquals(247, available.session!!.mtu)
        } finally {
            NiuAuthorizedIntegration.detachImageTransport(ready)
        }
    }

    @Test fun projectionAvailabilityRequiresAReadyVehicleSession() {
        val projection = Projection(ready = false)
        NiuAuthorizedIntegration.attachProjectionSession(projection)
        try {
            assertFalse(NiuAuthorizedIntegration.projectionAvailability().available)
            assertNull(projection.queryProjectionInfo(1_000L))
        } finally {
            NiuAuthorizedIntegration.detachProjectionSession(projection)
        }
        val ready = Projection()
        NiuAuthorizedIntegration.attachProjectionSession(ready)
        try {
            assertTrue(NiuAuthorizedIntegration.projectionAvailability().available)
            assertEquals(3L, NiuAuthorizedIntegration.projectionAvailability().session!!.generation())
        } finally {
            NiuAuthorizedIntegration.detachProjectionSession(ready)
        }
    }

    @Test fun partialProgressCannotSupplyAnAddressOrSurviveMalformedData() {
        val provider = ProjectionProvider()
        val session = NiuProjectionSessionCoordinator(provider, provider.activeGeneration())
        assertNotNull(session.queryProjectionInfo(1000))
        for ((raw, phase) in listOf(1 to NiuProjectionSessionState.WAITING_NETWORK,
            3 to NiuProjectionSessionState.WAITING_TCP, 2 to NiuProjectionSessionState.NETWORK_FAILED)) {
            val partial = projectionStatus(hotspot = raw).copyOf(5).copyOf(40)
            provider.setData(partial)
            assertNull(session.queryProjectionInfo(1000))
            assertEquals(phase, session.state)
            partial[39] = 1
            provider.setData(partial)
            assertNull(session.queryProjectionInfo(1000))
            assertEquals(NiuProjectionSessionState.DISCONNECTED, session.state)
        }
        assertEquals(20_000L, NiuNetworkWaitRoute.HOTSPOT.budgetMs)
        assertEquals(1_000L, NiuNetworkWaitRoute.HOTSPOT.delayMs(false))
        assertEquals(15_000L, NiuNetworkWaitRoute.TCP.budgetMs)
        assertEquals(2_000L, NiuNetworkWaitRoute.TCP.delayMs(true))
        assertEquals(500L, NiuNetworkWaitRoute.TCP.delayMs(false))
    }

    @Test fun coordinatorOnlyExposesUsableAfterIdleNetworkTcpAndDecode() {
        val provider = ProjectionProvider()
        assertTrue(NiuAuthorizedIntegration.registerAuthorizedProjectionSource(provider))
        try {
            val session = NiuAuthorizedIntegration.projectionAvailability().session!!
            assertEquals(
                NiuProjectionSessionState.DISCONNECTED,
                NiuAuthorizedIntegration.projectionSourceState(),
            )
            val first = session.queryProjectionInfo(1_000L)
            assertNotNull(first)
            assertEquals("192.168.43.2", first!!.serverAddress.toString())
            assertEquals(NiuVehicleHotspotState.CONNECTED, first.hotspotState)
            assertTrue(first.tcpReady)
            assertEquals(NiuProjectionSessionState.USABLE, NiuAuthorizedIntegration.projectionSourceState())

            provider.setNavigation(NiuProjectionNavigationReply.BUSY)
            assertNull(session.queryProjectionInfo(1_000L))
            assertEquals(NiuProjectionSessionState.BUSY, NiuAuthorizedIntegration.projectionSourceState())

            provider.setNavigation(NiuProjectionNavigationReply.ALLOWED_IDLE)
            provider.setData(projectionStatus(hotspot = 1))
            assertNull(session.queryProjectionInfo(1_000L))
            assertEquals(
                NiuProjectionSessionState.WAITING_NETWORK,
                NiuAuthorizedIntegration.projectionSourceState(),
            )
            provider.setData(projectionStatus(hotspot = 2))
            assertNull(session.queryProjectionInfo(1_000L))
            assertEquals(
                NiuProjectionSessionState.NETWORK_FAILED,
                NiuAuthorizedIntegration.projectionSourceState(),
            )

            provider.setData(projectionStatus(hotspot = 3))
            provider.setTcpReady(false)
            assertNull(session.queryProjectionInfo(1_000L))
            assertEquals(
                NiuProjectionSessionState.WAITING_TCP,
                NiuAuthorizedIntegration.projectionSourceState(),
            )

            provider.setTcpReady(true)
            assertNotNull(session.queryProjectionInfo(1_000L))
            assertEquals(NiuProjectionSessionState.USABLE, NiuAuthorizedIntegration.projectionSourceState())
        } finally {
            NiuAuthorizedIntegration.unregisterAuthorizedProjectionSource(provider)
        }
        assertEquals(
            NiuProjectionSessionState.MISSING_PROVIDER,
            NiuAuthorizedIntegration.projectionSourceState(),
        )
    }

    @Test fun coordinatorSurfacesExplicitBleOccupancyRejectionAndStatusCodes() {
        val provider = ProjectionProvider()
        assertTrue(NiuAuthorizedIntegration.registerAuthorizedProjectionSource(provider))
        try {
            val session = NiuAuthorizedIntegration.projectionAvailability().session!!
            assertNotNull(session.queryProjectionInfo(1_000L))
            // BLE business status 09 (Wi-Fi occupied) is surfaced as BUSY + fixed code 9.
            provider.setNavigation(NiuProjectionNavigationReply.BUSY)
            provider.setStatusCode(9)
            assertNull(session.queryProjectionInfo(1_000L))
            assertEquals(NiuProjectionSessionState.BUSY, NiuAuthorizedIntegration.projectionSourceState())
            assertEquals(9, (session as NiuProjectionSessionCoordinator).lastStatusCode)
            // Explicit abnormal/refusal is distinct from timeout/unverified.
            provider.setNavigation(NiuProjectionNavigationReply.REJECTED)
            provider.setStatusCode(5)
            assertNull(session.queryProjectionInfo(1_000L))
            assertEquals(NiuProjectionSessionState.REJECTED, (session as NiuProjectionSessionCoordinator).state)
            assertEquals(5, session.lastStatusCode)
            // Success clears the old explicit code and returns to usable/idle state.
            provider.setNavigation(NiuProjectionNavigationReply.ALLOWED_IDLE)
            provider.setStatusCode(null)
            assertNotNull(session.queryProjectionInfo(1_000L))
            assertEquals(NiuProjectionSessionState.USABLE, session.state)
            assertNull(session.lastStatusCode)
        } finally {
            NiuAuthorizedIntegration.unregisterAuthorizedProjectionSource(provider)
        }
    }

    @Test fun staleOrDisconnectedProviderDropsPreviouslyUsableAddress() {
        val provider = ProjectionProvider()
        NiuAuthorizedIntegration.registerAuthorizedProjectionSource(provider)
        try {
            val session = NiuAuthorizedIntegration.projectionAvailability().session!!
            assertNotNull(session.queryProjectionInfo(1_000L))
            provider.setReplyGeneration(4L)
            assertNull(session.queryProjectionInfo(1_000L))
            assertEquals(
                NiuProjectionSessionState.DISCONNECTED,
                NiuAuthorizedIntegration.projectionSourceState(),
            )
            provider.setReplyGeneration(5L)
            provider.setActiveGeneration(6L)
            assertFalse(session.isReady())
            assertNull(session.queryProjectionInfo(1_000L))
            provider.setActiveGeneration(5L)
            provider.setAuthorized(false)
            assertNull(session.queryProjectionInfo(1_000L))
            assertEquals(
                NiuProjectionSessionState.DISCONNECTED,
                NiuAuthorizedIntegration.projectionSourceState(),
            )
        } finally {
            NiuAuthorizedIntegration.unregisterAuthorizedProjectionSource(provider)
        }
    }

    @Test fun replacementProviderCannotBeReadThroughOldCoordinator() {
        val first = ProjectionProvider()
        assertTrue(NiuAuthorizedIntegration.registerAuthorizedProjectionSource(first))
        val oldSession = NiuAuthorizedIntegration.projectionAvailability().session!!
        assertNotNull(oldSession.queryProjectionInfo(1_000L))
        val second = ProjectionProvider(replyGeneration = 8L)
        second.setActiveGeneration(8L)
        try {
            assertTrue(NiuAuthorizedIntegration.registerAuthorizedProjectionSource(second))
            assertNull(oldSession.queryProjectionInfo(1_000L))
            val current = NiuAuthorizedIntegration.projectionAvailability().session!!
            assertNotNull(current.queryProjectionInfo(1_000L))
            assertEquals(NiuProjectionSessionState.USABLE, NiuAuthorizedIntegration.projectionSourceState())
        } finally {
            NiuAuthorizedIntegration.unregisterAuthorizedProjectionSource(second)
        }
    }

    @Test fun legacyPhoneIpv4OnlyStatusIsCandidateOnlyWhenPhoneSetupAllowsIt() {
        val provider = ProjectionProvider()
        val onlyIp = byteArrayOf(78, 87, 5, 1, 192.toByte(), 168.toByte(), 43, 2).copyOf(40)
        provider.setData(onlyIp)
        val session = NiuProjectionSessionCoordinator(provider, provider.activeGeneration())
        // Strict reads still reject the partial field, so other models/modes never treat it as ready.
        assertNull(session.queryProjectionInfo(1_000L))
        val candidate = session.queryProjectionInfoAllowMissingPhoneTcp(1_000L)
        assertNotNull(candidate)
        assertEquals("192.168.43.2", candidate!!.serverAddress.toString())
        assertEquals(NiuVehicleHotspotState.UNKNOWN, candidate.hotspotState)
        assertFalse(candidate.tcpReady)
        assertTrue(candidate.phoneTcpCandidate)
        assertTrue(candidate.canTryTcp(NiuConnectionMode.PHONE_HOTSPOT))
        assertFalse(candidate.canTryTcp(NiuConnectionMode.CONFIGURED_NETWORK))
        val polled = pollNiuProjectionStatus(
            session, provider.activeGeneration(), automatic = true, budget = 1_000L,
            active = { true }, elapsed = { 0L }, pause = { _ -> },
            allowPhoneTcpCandidate = true,
        )
        assertNotNull(polled)
        assertTrue(polled!!.phoneTcpCandidate)
        assertNull(pollNiuProjectionStatus(
            session, provider.activeGeneration(), automatic = true, budget = 1_000L,
            active = { true }, elapsed = { 0L }, pause = { _ -> },
        ))
    }

    @Test fun registrationFailsClosedWithoutAuthorizationOrPositiveGeneration() {
        val unauthorized = ProjectionProvider(authorized = false)
        assertFalse(NiuAuthorizedIntegration.registerAuthorizedProjectionSource(unauthorized))
        val zero = ProjectionProvider(activeGeneration = 0L)
        assertFalse(NiuAuthorizedIntegration.registerAuthorizedProjectionSource(zero))
        assertEquals(
            NiuProjectionSessionState.MISSING_PROVIDER,
            NiuAuthorizedIntegration.projectionSourceState(),
        )
    }
}
