package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuLiveAuthorizationTest {
    @Test fun lateFactoryInstallationRefreshesIdleStateWithoutAuthorizing() {
        var factory: FakeFactory? = null
        val host = NiuLiveAuthorizationHost(factoryLookup = { factory })
        assertEquals(NiuLiveAuthorizationStatus.NO_SDK, host.state.status)
        var updates = 0
        host.onStateChanged = { updates++ }
        factory = FakeFactory(null)
        host.refreshSdkAvailability()
        host.refreshSdkAvailability()
        assertEquals(1, updates)
        assertEquals(NiuLiveAuthorizationStatus.IDLE, host.state.status)
        assertFalse(host.state.authorized)
    }

    private class FakeSession(
        override val context: NiuLiveConnectionContext,
        var capabilitiesValue: NiuAuthorizedSdkCapabilities,
        var authorized: Boolean = true,
        var activeGeneration: Long = context.generation,
        var acceptSubmit: Boolean = true,
        var readyForHandshake: Boolean = false,
        var authorizeOnAccept: Boolean = true,
    ) : NiuAuthorizedSdkSession, NiuVehicleAuthReadiness {
        var submits = 0
        var closes = 0
        var lastRequest: NiuVehicleAuthRequest? = null
        private var callback: ((NiuVehicleAuthResponse) -> Unit)? = null

        override fun isAuthorized(): Boolean = authorized
        override fun generation(): Long = activeGeneration
        override fun readyToAuthenticate(generation: Long): Boolean =
            readyForHandshake && !authorized && generation == context.generation
        override fun submit(
            request: NiuVehicleAuthRequest,
            onResponse: (NiuVehicleAuthResponse) -> Unit,
        ): Boolean {
            submits += 1
            lastRequest = request
            callback = onResponse
            return acceptSubmit
        }
        override fun capabilities(): NiuAuthorizedSdkCapabilities = capabilitiesValue
        override fun close() { closes += 1 }

        fun accept() {
            if (authorizeOnAccept) authorized = true
            val request = lastRequest ?: return
            callback?.invoke(
                NiuVehicleAuthResponse.Accepted(request.runId, request.attemptId, request.generation),
            )
        }

        fun reject() {
            authorized = false
            val request = lastRequest ?: return
            callback?.invoke(
                NiuVehicleAuthResponse.Rejected(request.runId, request.attemptId, request.generation),
            )
        }

        fun transientFailure() {
            authorized = false
            val request = lastRequest ?: return
            callback?.invoke(
                NiuVehicleAuthResponse.TransientFailure(
                    request.runId,
                    request.attemptId,
                    request.generation,
                ),
            )
        }
    }

    private class FakeFactory(var session: NiuAuthorizedSdkSession?) : NiuAuthorizedSdkFactory {
        var connects = 0
        override fun connect(context: NiuLiveConnectionContext): NiuAuthorizedSdkSession? {
            connects += 1
            return session
        }
    }

    private class FakeProjection(
        var authorized: Boolean = true,
        var activeGeneration: Long,
    ) : NiuAuthorizedProjectionEventSource {
        var stopped = false
        override fun isAuthorized(): Boolean = authorized
        override fun activeGeneration(): Long = activeGeneration
        override fun requestProjectionStatus(timeoutMillis: Long): NiuAuthorizedProjectionStatusReply? = null
        override fun isTcpReady(rawStatus: Int): Boolean = true
        override fun stop() { stopped = true }
    }

    private class FakeImage(private val file: NiuBleFileSession) : NiuAuthorizedImageTransport {
        var ready = true
        var stopped = false
        override fun isReady(): Boolean = ready
        override fun session(): NiuBleFileSession = file
        override fun stop() { stopped = true }
    }

    private class FakeNavigation(
        var generation: Long,
        var ready: Boolean = true,
    ) : NiuAuthorizedNavigationAdapter {
        var stopped = false
        override fun isReady(): Boolean = ready
        override fun family(): NiuNavigationFamily = NiuNavigationFamily.DB_PNG_V3
        override fun supportsExtended(): Boolean = false
        override fun generation(): Long = generation
        override fun submit(
            preview: NiuNavigationPreview,
            acknowledged: (Boolean) -> Unit,
        ): Boolean {
            acknowledged(true)
            return true
        }
        override fun stop() { stopped = true }
    }

    private fun context(generation: Long = 5L, protocolVersion: Int = 21) =
        NiuLiveConnectionContext("AA:BB:CC:DD:EE:FF", generation, protocolVersion)

    private fun fileSession(connection: NiuLiveConnectionContext) =
        NiuBleLocalLoopbackSession(
            mtu = 247,
            protocolVersion = connection.protocolVersion,
            connectionId = connection.generation,
        )

    private fun capabilitiesFor(
        connection: NiuLiveConnectionContext,
    ): Triple<NiuAuthorizedSdkCapabilities, FakeProjection, FakeImage> {
        val projection = FakeProjection(activeGeneration = connection.generation)
        val image = FakeImage(fileSession(connection))
        val navigation = FakeNavigation(generation = connection.generation)
        return Triple(
            NiuAuthorizedSdkCapabilities(
                projection = projection,
                imageTransport = image,
                navigationAdapter = navigation,
            ),
            projection,
            image,
        )
    }

    private fun assertIntegrationsUnavailable() {
        assertFalse(NiuAuthorizedIntegration.navigationAvailability().available)
        assertFalse(NiuAuthorizedIntegration.imageAvailability().available)
        assertFalse(NiuAuthorizedIntegration.projectionAvailability().available)
    }

    @Test
    fun closingDetailsDoesNotReleaseHostButParentStopDoes() {
        val connection = context()
        val (capabilities, _, _) = capabilitiesFor(connection)
        val session = FakeSession(connection, capabilities)
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            session.accept()
            assertEquals(NiuLiveAuthorizationStatus.AUTHORIZED, host.state.status)
            // Dismissing the details dialog only hides UI; it must not call host.stop/dispose.
            assertTrue(NiuAuthorizedIntegration.imageAvailability().available)
            assertTrue(NiuAuthorizedIntegration.navigationAvailability().available)
            assertEquals(NiuLiveAuthorizationStatus.AUTHORIZED, host.state.status)

            // Parent BLE page exit is the explicit release point.
            host.stop()
            assertEquals(NiuLiveAuthorizationStatus.CANCELLED, host.state.status)
            assertIntegrationsUnavailable()
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }
    }

    @Test
    fun terminalFailureAndStopClearContextAndSnapshot() {
        val connection = context()
        val (capabilities, _, _) = capabilitiesFor(connection)
        val session = FakeSession(connection, capabilities)
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            session.accept()
            assertEquals(NiuLiveAuthorizationStatus.AUTHORIZED, host.state.status)
            assertEquals(connection, host.state.context)
            host.stop()
            assertEquals(NiuLiveAuthorizationStatus.CANCELLED, host.state.status)
            assertNull(host.state.context)
            assertNull(host.state.snapshot)
            assertIntegrationsUnavailable()
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }

        val deniedSession = FakeSession(connection, capabilities)
        val deniedFactory = FakeFactory(deniedSession)
        assertTrue(NiuAuthorizedSdkRegistry.install(deniedFactory))
        val deniedHost = NiuLiveAuthorizationHost()
        try {
            assertTrue(deniedHost.start(connection))
            deniedSession.reject()
            assertEquals(NiuLiveAuthorizationStatus.DENIED, deniedHost.state.status)
            assertNull(deniedHost.state.context)
            assertNull(deniedHost.state.snapshot)
        } finally {
            deniedHost.dispose()
            NiuAuthorizedSdkRegistry.uninstall(deniedFactory)
        }
    }

    @Test
    fun connectionContextToStringNeverExposesPeer() {
        val text = context().toString()
        assertFalse(text.contains("AA:BB:CC"))
        assertTrue(text.contains("<redacted>"))
        assertTrue(text.contains("generation=5"))
    }

    @Test
    fun noInstalledFactoryKeepsLivePathUnavailable() {
        assertNull(NiuAuthorizedSdkRegistry.factory())
        val host = NiuLiveAuthorizationHost()
        try {
            assertEquals(NiuLiveAuthorizationStatus.NO_SDK, host.state.status)
            assertFalse(host.start(context()))
            assertEquals(NiuLiveAuthorizationStatus.NO_SDK, host.state.status)
            assertNull(host.state.context)
            assertNull(host.state.snapshot)
            assertTrue(host.state.reason.contains("未安装"))
            assertIntegrationsUnavailable()
        } finally {
            host.dispose()
        }
    }

    @Test
    fun externalSessionRoutesAllCapabilitiesAndStopRemovesThem() {
        val connection = context()
        val (capabilities, _, _) = capabilitiesFor(connection)
        val session = FakeSession(connection, capabilities)
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            assertEquals(NiuLiveAuthorizationStatus.PENDING, host.state.status)
            assertEquals(1, session.submits)
            assertIntegrationsUnavailable()

            session.accept()
            assertEquals(NiuLiveAuthorizationStatus.AUTHORIZED, host.state.status)
            assertEquals(NiuLiveCapabilityState.BOUND, host.state.projection)
            assertEquals(NiuLiveCapabilityState.BOUND, host.state.image)
            assertEquals(NiuLiveCapabilityState.BOUND, host.state.navigation)
            assertTrue(NiuAuthorizedIntegration.projectionAvailability().available)
            assertTrue(NiuAuthorizedIntegration.imageAvailability().available)
            assertTrue(NiuAuthorizedIntegration.navigationAvailability().available)

            val network = NiuLiveNetworkSnapshot(
                hotspotInterfaces = listOf(
                    NiuSubnetInterface("ap0", requireNotNull(NiuIpv4.parse("192.168.43.1")), 24),
                ),
                configuredInterfaces = listOf(
                    NiuSubnetInterface("wlan0", requireNotNull(NiuIpv4.parse("192.168.43.1")), 24),
                ),
                wifiDirectSupported = true,
                wifiDirectRouteAvailable = true,
            )
            val target = requireNotNull(NiuIpv4.parse("192.168.43.2"))
            NiuLiveRouteKind.entries.forEach { kind ->
                assertEquals(
                    NiuLiveRouteState.READY,
                    niuLiveRouteStatus(
                        kind, authorized = true, projectionCapability = true,
                        imageCapability = true, target = target, network = network,
                    ).state,
                )
            }

            host.stop()
            assertEquals(NiuLiveAuthorizationStatus.CANCELLED, host.state.status)
            assertEquals(NiuLiveCapabilityState.NOT_APPLICABLE, host.state.projection)
            assertEquals(NiuLiveCapabilityState.NOT_APPLICABLE, host.state.image)
            assertEquals(NiuLiveCapabilityState.NOT_APPLICABLE, host.state.navigation)
            assertEquals(1, session.closes)
            assertIntegrationsUnavailable()

            // A late provider callback after stop/disposal must not resurrect capabilities.
            session.accept()
            assertEquals(NiuLiveAuthorizationStatus.CANCELLED, host.state.status)
            assertIntegrationsUnavailable()
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }
    }

    @Test
    fun initiallyUnauthenticatedSessionStartsHandshakeAndAuthorizesOnlyAfterSuccess() {
        val connection = context()
        val session = FakeSession(
            connection,
            NiuAuthorizedSdkCapabilities(),
            authorized = false,
            readyForHandshake = true,
        )
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            assertEquals(NiuLiveAuthorizationStatus.PENDING, host.state.status)
            assertEquals(1, session.submits)
            assertFalse(session.isAuthorized())
            assertIntegrationsUnavailable()

            session.accept()
            assertEquals(NiuLiveAuthorizationStatus.AUTHORIZED, host.state.status)
            assertTrue(session.isAuthorized())
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }
    }

    @Test
    fun acceptedEnvelopeWithoutIndependentAuthorizationIsDiscarded() {
        val connection = context()
        val (capabilities, _, _) = capabilitiesFor(connection)
        val session = FakeSession(
            connection,
            capabilities,
            authorized = false,
            readyForHandshake = true,
            authorizeOnAccept = false,
        )
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            assertEquals(NiuLiveAuthorizationStatus.PENDING, host.state.status)
            session.accept()
            assertEquals(NiuLiveAuthorizationStatus.DISCONNECTED, host.state.status)
            assertFalse(session.isAuthorized())
            assertIntegrationsUnavailable()
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }
    }

    @Test
    fun authorizationOnlySessionStaysAuthorizedWithMissingBusinessCapabilities() {
        val connection = context()
        val session = FakeSession(
            connection,
            NiuAuthorizedSdkCapabilities(),
            authorized = false,
            readyForHandshake = true,
        )
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            session.accept()
            assertEquals(NiuLiveAuthorizationStatus.AUTHORIZED, host.state.status)
            assertEquals(NiuLiveCapabilityState.MISSING, host.state.projection)
            assertEquals(NiuLiveCapabilityState.MISSING, host.state.image)
            assertEquals(NiuLiveCapabilityState.MISSING, host.state.navigation)
            assertTrue(host.state.reason.contains("未提供"))
            assertTrue(host.state.reason.contains("不可用"))
            assertIntegrationsUnavailable()
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }
    }

    @Test
    fun capabilitiesDiscoveredAfterAuthorizationAreBoundAtSuccess() {
        val connection = context()
        val (capabilities, _, _) = capabilitiesFor(connection)
        val session = FakeSession(
            connection,
            NiuAuthorizedSdkCapabilities(),
            authorized = false,
            readyForHandshake = true,
        )
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            assertEquals(NiuLiveAuthorizationStatus.PENDING, host.state.status)
            assertIntegrationsUnavailable()

            // Capabilities become available only after the trusted handshake succeeds.
            session.capabilitiesValue = capabilities
            session.accept()
            assertEquals(NiuLiveAuthorizationStatus.AUTHORIZED, host.state.status)
            assertEquals(NiuLiveCapabilityState.BOUND, host.state.projection)
            assertEquals(NiuLiveCapabilityState.BOUND, host.state.image)
            assertEquals(NiuLiveCapabilityState.BOUND, host.state.navigation)
            assertTrue(NiuAuthorizedIntegration.projectionAvailability().available)
            assertTrue(NiuAuthorizedIntegration.imageAvailability().available)
            assertTrue(NiuAuthorizedIntegration.navigationAvailability().available)
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }
        assertIntegrationsUnavailable()
    }

    @Test
    fun transientFailureRetriesThePreAuthorizationHandshake() {
        val connection = context()
        val session = FakeSession(
            connection,
            NiuAuthorizedSdkCapabilities(),
            authorized = false,
            readyForHandshake = true,
        )
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            session.transientFailure()
            assertEquals(NiuLiveAuthorizationStatus.PENDING, host.state.status)
            assertEquals(1, session.submits)

            host.tick(NIU_VEHICLE_AUTH_BACKOFF_BASE_MILLIS)
            assertEquals(NiuLiveAuthorizationStatus.PENDING, host.state.status)
            assertEquals(2, session.submits)

            session.accept()
            assertEquals(NiuLiveAuthorizationStatus.AUTHORIZED, host.state.status)
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }
    }

    @Test
    fun lateAcceptAfterConnectionLossNeverResurrectsAuthorization() {
        val connection = context()
        val (capabilities, _, _) = capabilitiesFor(connection)
        val session = FakeSession(
            connection,
            capabilities,
            authorized = false,
            readyForHandshake = true,
        )
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            assertEquals(NiuLiveAuthorizationStatus.PENDING, host.state.status)
            host.onConnectionLost()
            assertEquals(NiuLiveAuthorizationStatus.DISCONNECTED, host.state.status)

            session.accept()
            assertEquals(NiuLiveAuthorizationStatus.DISCONNECTED, host.state.status)
            assertNull(host.state.context)
            assertIntegrationsUnavailable()
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }
    }

    @Test
    fun denialAndTimeoutNeverAttachCapabilities() {
        val connection = context()
        val (capabilities, _, _) = capabilitiesFor(connection)
        val session = FakeSession(connection, capabilities)
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            assertEquals(NiuLiveAuthorizationStatus.PENDING, host.state.status)
            assertIntegrationsUnavailable()
            session.reject()
            assertEquals(NiuLiveAuthorizationStatus.DENIED, host.state.status)
            assertEquals(NiuLiveCapabilityState.NOT_APPLICABLE, host.state.image)
            assertIntegrationsUnavailable()
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }

        val timeoutSession = FakeSession(connection, capabilities)
        val timeoutFactory = FakeFactory(timeoutSession)
        assertTrue(NiuAuthorizedSdkRegistry.install(timeoutFactory))
        val timeoutHost = NiuLiveAuthorizationHost()
        try {
            assertTrue(timeoutHost.start(connection))
            var guard = 0
            while (timeoutHost.state.status == NiuLiveAuthorizationStatus.PENDING && guard < 12) {
                guard += 1
                timeoutHost.tick(6_000L)
            }
            assertEquals(NiuLiveAuthorizationStatus.TIMED_OUT, timeoutHost.state.status)
            assertIntegrationsUnavailable()
        } finally {
            timeoutHost.dispose()
            NiuAuthorizedSdkRegistry.uninstall(timeoutFactory)
        }
    }

    @Test
    fun mismatchedPeerProtocolOrGenerationIsRefused() {
        val connection = context()
        val (capabilities, _, _) = capabilitiesFor(connection)
        val wrongPeer = FakeSession(
            connection.copy(peer = "11:22:33:44:55:66"),
            capabilities,
        )
        val wrongProtocol = FakeSession(connection.copy(protocolVersion = 20), capabilities)
        val wrongGeneration = FakeSession(connection, capabilities, activeGeneration = 6L)
        val factory = FakeFactory(wrongPeer)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertFalse(host.start(connection))
            assertEquals(NiuLiveAuthorizationStatus.UNAVAILABLE, host.state.status)
            assertEquals(1, wrongPeer.closes)

            factory.session = wrongProtocol
            assertFalse(host.start(connection))
            assertEquals(NiuLiveAuthorizationStatus.UNAVAILABLE, host.state.status)

            factory.session = wrongGeneration
            assertFalse(host.start(connection))
            assertEquals(NiuLiveAuthorizationStatus.UNAVAILABLE, host.state.status)
            assertIntegrationsUnavailable()
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }
    }

    @Test
    fun factoryChangeAndProviderGenerationChangeExpireAndDetach() {
        val connection = context()
        val (capabilities, _, _) = capabilitiesFor(connection)
        val session = FakeSession(connection, capabilities)
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            assertEquals(NiuLiveAuthorizationStatus.PENDING, host.state.status)
            assertTrue(NiuAuthorizedSdkRegistry.uninstall(factory))
            host.tick(100L)
            assertEquals(NiuLiveAuthorizationStatus.EXPIRED, host.state.status)
            assertIntegrationsUnavailable()
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }

        val secondConnection = context(generation = 7L)
        val (secondCapabilities, _, _) = capabilitiesFor(secondConnection)
        val secondSession = FakeSession(secondConnection, secondCapabilities)
        val secondFactory = FakeFactory(secondSession)
        assertTrue(NiuAuthorizedSdkRegistry.install(secondFactory))
        val secondHost = NiuLiveAuthorizationHost()
        try {
            assertTrue(secondHost.start(secondConnection))
            secondSession.activeGeneration = 8L
            secondHost.tick(0L)
            assertEquals(NiuLiveAuthorizationStatus.EXPIRED, secondHost.state.status)
            assertEquals(NiuLiveCapabilityState.NOT_APPLICABLE, secondHost.state.image)
            assertIntegrationsUnavailable()
        } finally {
            secondHost.dispose()
            NiuAuthorizedSdkRegistry.uninstall(secondFactory)
        }
    }

    @Test
    fun staleCapabilityGenerationIsNeverPublishedAndIsRemoved() {
        val connection = context()
        val (capabilities, projection, image) = capabilitiesFor(connection)
        val session = FakeSession(connection, capabilities)
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            session.accept()
            assertEquals(NiuLiveAuthorizationStatus.AUTHORIZED, host.state.status)
            assertEquals(NiuLiveCapabilityState.BOUND, host.state.projection)

            projection.activeGeneration = 6L
            host.tick(0L)
            assertEquals(NiuLiveCapabilityState.FAILED, host.state.projection)
            assertFalse(NiuAuthorizedIntegration.hasProjectionSource())
            assertEquals(NiuLiveCapabilityState.BOUND, host.state.image)
            assertEquals(NiuLiveCapabilityState.BOUND, host.state.navigation)

            image.ready = false
            host.tick(0L)
            assertEquals(NiuLiveCapabilityState.FAILED, host.state.image)
            assertTrue(host.state.imagePreviewNotice(false, "").contains("蓝牙图片通道已失效"))
            assertFalse(NiuAuthorizedIntegration.hasImageTransport())
            assertEquals(NiuLiveCapabilityState.BOUND, host.state.navigation)
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }
    }

    @Test
    fun mismatchedImageAndNavigationGenerationsStayUnbound() {
        val connection = context()
        val wrongImage = FakeImage(
            NiuBleLocalLoopbackSession(
                mtu = 247,
                protocolVersion = connection.protocolVersion,
                connectionId = connection.generation + 1L,
            ),
        )
        val wrongNavigation = FakeNavigation(generation = connection.generation + 1L)
        val session = FakeSession(
            connection,
            NiuAuthorizedSdkCapabilities(
                imageTransport = wrongImage,
                navigationAdapter = wrongNavigation,
            ),
        )
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            session.accept()
            assertEquals(NiuLiveAuthorizationStatus.AUTHORIZED, host.state.status)
            assertEquals(NiuLiveCapabilityState.FAILED, host.state.image)
            assertTrue(host.state.imagePreviewNotice(false, "").contains("蓝牙图片通道已失效"))
            assertEquals(NiuLiveCapabilityState.FAILED, host.state.navigation)
            assertFalse(NiuAuthorizedIntegration.hasImageTransport())
            assertFalse(NiuAuthorizedIntegration.hasNavigationAdapter())
        } finally {
            host.dispose()
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }
    }

    @Test
    fun disconnectDetachesOwnedCapabilitiesButNeverForeignBindings() {
        val connection = context()
        val (capabilities, _, _) = capabilitiesFor(connection)
        val foreign = FakeImage(fileSession(connection))
        NiuAuthorizedIntegration.attachImageTransport(foreign)
        val session = FakeSession(connection, capabilities)
        val factory = FakeFactory(session)
        assertTrue(NiuAuthorizedSdkRegistry.install(factory))
        val host = NiuLiveAuthorizationHost()
        try {
            assertTrue(host.start(connection))
            session.accept()
            assertEquals(NiuLiveCapabilityState.BLOCKED, host.state.image)
            assertSame(foreign, NiuAuthorizedIntegration.boundImageTransport())

            host.onConnectionLost()
            assertEquals(NiuLiveAuthorizationStatus.DISCONNECTED, host.state.status)
            assertEquals(NiuLiveCapabilityState.NOT_APPLICABLE, host.state.image)
            assertEquals(NiuLiveCapabilityState.NOT_APPLICABLE, host.state.projection)
            assertSame(foreign, NiuAuthorizedIntegration.boundImageTransport())
            assertFalse(NiuAuthorizedIntegration.hasProjectionSource())
        } finally {
            host.dispose()
            NiuAuthorizedIntegration.detachImageTransport(foreign)
            NiuAuthorizedSdkRegistry.uninstall(factory)
        }
    }

    @Test
    fun offlineRouteCheckIsDeterministicAndDoesNotTouchRegistries() {
        val projectionBefore = NiuAuthorizedIntegration.projectionSourceState()
        val imageBefore = NiuAuthorizedIntegration.imageAvailability().available
        val navigationBefore = NiuAuthorizedIntegration.navigationAvailability().available
        val first = NiuOfflineRouteSimulation.run()
        val second = NiuOfflineRouteSimulation.run()
        assertEquals(first, second)
        assertEquals(3, first.size)
        assertTrue(first.first().routes.all { it.state == NiuLiveRouteState.READY })
        val imageOnly = first[1].routes.associateBy { it.kind }
        assertEquals(NiuLiveRouteState.WAITING_CAPABILITY,
            imageOnly.getValue(NiuLiveRouteKind.PHONE_HOTSPOT).state)
        assertEquals(NiuLiveRouteState.WAITING_CAPABILITY,
            imageOnly.getValue(NiuLiveRouteKind.CONFIGURED_NETWORK).state)
        assertEquals(NiuLiveRouteState.READY,
            imageOnly.getValue(NiuLiveRouteKind.WIFI_DIRECT).state)
        assertEquals(NiuLiveRouteState.READY,
            imageOnly.getValue(NiuLiveRouteKind.BLE_IMAGE).state)
        val unauthorized = first[2].routes.associateBy { it.kind }
        assertEquals(NiuLiveRouteState.WAITING_AUTHORIZATION,
            unauthorized.getValue(NiuLiveRouteKind.PHONE_HOTSPOT).state)
        assertEquals(NiuLiveRouteState.READY,
            unauthorized.getValue(NiuLiveRouteKind.WIFI_DIRECT).state)
        assertEquals(projectionBefore, NiuAuthorizedIntegration.projectionSourceState())
        assertEquals(imageBefore, NiuAuthorizedIntegration.imageAvailability().available)
        assertEquals(navigationBefore, NiuAuthorizedIntegration.navigationAvailability().available)
    }

    @Test
    fun manualTargetsRemainIndependentAndRegistrationRefusesReplacement() {
        val base = NiuSettings.defaultFor(InstrumentModel.NIU_OS_FIVE)
        val hotspot = base.withTargetOverride(NiuConnectionMode.PHONE_HOTSPOT, "192.168.43.2")
        assertEquals("192.168.43.2", hotspot.hotspotIpOverride)
        assertEquals("", hotspot.configuredIpOverride)
        assertEquals(base.ipOverride, hotspot.ipOverride)

        val first = FakeFactory(null)
        val second = FakeFactory(null)
        assertTrue(NiuAuthorizedSdkRegistry.install(first))
        try {
            assertFalse(NiuAuthorizedSdkRegistry.install(second))
            assertSame(first, NiuAuthorizedSdkRegistry.factory())
        } finally {
            assertTrue(NiuAuthorizedSdkRegistry.uninstall(first))
        }
    }
}
