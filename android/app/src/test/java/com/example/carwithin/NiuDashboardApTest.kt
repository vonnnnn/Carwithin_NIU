package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test

class NiuDashboardApTest {
    @Test fun healthyStaticSourceAndStaleDashboardAreNotRestarted() {
        val watch = NiuDashboardSourceWatch()
        assertFalse(watch.restart(100))
        assertFalse(watch.probeOnReply(5000, 1000))
        assertTrue(watch.probeOnReply(8000, 1000))
        assertFalse(watch.probeResult(8001, 1000, true))
        assertFalse(watch.probeOnReply(9000, 1000))
        assertTrue(watch.probeOnReply(11000, 1000))
        assertFalse(watch.probeResult(11001, 1000, false))
        assertTrue(watch.probeOnReply(14000, 2000))
        assertFalse(watch.probeResult(14001, 2000, false))
        assertTrue(watch.probeOnReply(17000, 2000))
        assertTrue(watch.probeResult(17001, 2000, false))
        assertFalse(watch.restart(18000))
        assertFalse(watch.restart(50000))
        watch.probeOnReply(51000, 51000)
        assertTrue(watch.restart(51001))
        watch.probeOnReply(91000, 91000)
        assertFalse(watch.restart(91001))
    }

    @Test fun rejoinOnlyOnSecondConsecutiveAckTimeout() {
        val policy = NiuDashboardRecovery()
        policy.requireStartupCheck()
        assertFalse(policy.rejoinRequired)
        policy.recordFailure(true)
        assertFalse(policy.rejoinRequired)
        policy.recordFailure(false)
        policy.recordFailure(true)
        assertFalse(policy.rejoinRequired)
        policy.recordFailure(true)
        assertTrue(policy.rejoinRequired)
        policy.recordFailure(true)
        assertFalse(policy.rejoinRequired)
        assertFalse(NiuDashboardRecovery().rejoinRequired)
    }

    private fun status(tcp: Int, host: Boolean) = ByteArray(40).also {
        byteArrayOf(0x4e, 0x57, 40, 1).copyInto(it)
        if (host) byteArrayOf(-64, -88, 1, 2).copyInto(it, 4)
        it[8] = 2
        it[9] = tcp.toByte()
    }

    @Test fun coldDashboardWritesBeforeReadingEvenWithoutExternalNetworkSupport() {
        val commands = mutableListOf<Int>()
        val business = NiuPhoneHotspot20("test", 7, { "test" }, { true }, protocolVersion = 21,
            canBus = true, supportsVehicleNetwork = false, dashboardSetup = true) { op, timeout ->
            assertTrue(timeout <= 3200)
            val command = op.frame[4].toInt()
            commands.add(command)
            if (command == 0x13) {
                assertArrayEquals(byteArrayOf(9,0,0,1,0,12,0,0,1,0,13,0,0,1,0),
                    ByteArray(op.frame.size - 7) { (op.frame[it + 5] - 0x33).toByte() })
                op.receive(NiuHotspot20.bigFrameBytes(0x93, byteArrayOf(0)))
            } else {
                assertArrayEquals(byteArrayOf(0x43,0x33,0x89.toByte()), op.frame.copyOfRange(5,8))
                op.receive(NiuHotspot20.bigFrameBytes(0x81, status(2, true)))
            }
        }
        assertSame(NiuNetworkReply.Rejected, business.prepareDashboard(8, 5000))
        assertSame(NiuNetworkReply.DashboardRequested, business.prepareDashboard(7, 5000))
        val reply = business.readTcpStatus(1, 7, 1500)!!
        assertEquals("192.168.1.2", NiuDashboardStatus.parse(reply.data)?.server.toString())
        assertEquals(listOf(19, 1), commands)
    }

    @Test fun strictRecordCannotMistakeAnEmptyOrUnrelatedReplyForReady() {
        assertNull(NiuDashboardStatus.parse(status(2, false)))
        assertNull(NiuDashboardStatus.parse(status(3, true)))
        assertNull(NiuDashboardStatus.parse(status(2, true).also { it[39] = 1 }))
        assertNull(NiuDashboardStatus.parse(status(2, true).also { it[2] = 0 }))
        assertNull(NiuDashboardStatus.parse(status(2, true).copyOf(39)))
        assertTrue(NiuDashboardStatus.parse(status(2, true))!!.ready)
    }

    @Test fun twoClosedSamplesRequiredAndOnlyOneReopenBeforeIdr() {
        val policy = NiuDashboardRecovery()
        fun check(tcp: Int, ip: Boolean = false) = policy.observe(NiuDashboardStatus.parse(status(tcp, ip)))
        assertEquals(NiuDashboardRecovery.Step.POLL, check(0))
        assertEquals(NiuDashboardRecovery.Step.POLL, check(0, true))
        assertEquals(NiuDashboardRecovery.Step.POLL, check(0))
        assertEquals(NiuDashboardRecovery.Step.POLL, check(1))
        assertEquals(NiuDashboardRecovery.Step.POLL, check(0))
        assertEquals(NiuDashboardRecovery.Step.REOPEN, check(0))
        assertEquals(NiuDashboardRecovery.Step.POLL, check(0))
        assertEquals(NiuDashboardRecovery.Step.POLL, check(0))
        assertEquals(NiuDashboardRecovery.Step.READY, check(2, true))
        assertEquals(NiuDashboardRecovery.Step.STOP, policy.observe(null))
    }

    @Test fun restartWaitsForFreshEvidenceAndStopsWhenExhausted() {
        val unknown = NiuDashboardStatus.parse(status(2, false))
        val ready = NiuDashboardStatus.parse(status(2, true))
        val closed = NiuDashboardStatus.parse(status(0, false))
        val stale = NiuDashboardStatus.parse(status(0, true))
        val starting = NiuDashboardStatus.parse(status(1, false))
        fun steps(vararg replies: NiuDashboardStatus?): List<NiuDashboardRecovery.Step> {
            val policy = NiuDashboardRecovery()
            return replies.mapIndexed { index, reply -> policy.restartStep(reply, index + 1) }
        }
        val poll = NiuDashboardRecovery.Step.POLL
        val stop = NiuDashboardRecovery.Step.STOP
        assertEquals(4, NiuDashboardRecovery.RESTART_CHECKS)
        assertEquals(listOf(poll, poll, poll, stop), steps(null, unknown, null, null))
        assertEquals(listOf(poll, poll, poll, stop), steps(closed, stale, unknown, closed))
        assertEquals(listOf(poll, poll, poll, NiuDashboardRecovery.Step.READY), steps(null, closed, starting, ready))
        assertEquals(listOf(poll, poll, poll, NiuDashboardRecovery.Step.REOPEN), steps(closed, unknown, closed, closed))
    }

    @Test fun onlyAnExplicitStartCanFallBackOnceAfterFourUnknownReads() {
        val policy = NiuDashboardRecovery()
        val missing = NiuDashboardRead(null)
        for (i in 1..3) assertEquals(NiuDashboardRecovery.Step.POLL, policy.launchStep(missing, i, true))
        assertEquals(NiuDashboardRecovery.Step.COLD_START, policy.launchStep(missing, 4, true))
        assertEquals(NiuDashboardRecovery.Step.STOP, policy.launchStep(missing, 4, true))
        assertEquals(NiuDashboardRecovery.Step.STOP, NiuDashboardRecovery().launchStep(missing, 4, true))
        for (sample in listOf(missing, NiuDashboardRead(NiuDashboardStatus(1, null)),
            NiuDashboardRead(NiuDashboardStatus(0, null)), NiuDashboardRead(NiuDashboardStatus.parse(status(0, true))))) {
            val mixed = NiuDashboardRecovery()
            val user = sample != missing
            val steps = (1..4).map { mixed.launchStep(if (it == 2) sample else missing, it, user) }
            assertEquals(NiuDashboardRecovery.Step.STOP, steps.last())
        }
        val blocked = NiuDashboardRecovery()
        for (i in 1..3) blocked.launchStep(missing, i, true)
        assertEquals(NiuDashboardRecovery.Step.STOP, blocked.launchStep(NiuDashboardRead(null, true), 4, true))
    }

    @Test fun explicitStartPreservesFreshReadinessAndConfirmedClosure() {
        val policy = NiuDashboardRecovery()
        val closed = NiuDashboardRead(NiuDashboardStatus(0, null))
        val ready = NiuDashboardRead(NiuDashboardStatus.parse(status(2, true)))
        assertEquals(NiuDashboardRecovery.Step.READY, NiuDashboardRecovery().launchStep(ready, 1, true))
        assertEquals(NiuDashboardRecovery.Step.POLL, policy.launchStep(closed, 1, true))
        assertEquals(NiuDashboardRecovery.Step.REOPEN, policy.launchStep(closed, 2, true))
    }

    @Test fun dashboardReadDistinguishesMissingRepliesFromExplicitRefusalAndStaleAddresses() {
        var response: ByteArray? = null
        var idle = true
        val business = NiuPhoneHotspot20("test", 7, { "test" }, { idle }, protocolVersion = 21,
            supportsVehicleNetwork = false, dashboardSetup = true) { op, _ ->
            assertTrue(op.isQuery)
            response?.let { op.receive(it) }
        }
        val adapter = NiuHotspotAdapter(business)
        assertEquals(NiuDashboardRead(null), adapter.readDashboard(1500))
        for (code in listOf(6, 9, 12)) {
            response = NiuHotspot20.bigFrameBytes(0xc1, byteArrayOf(code.toByte()))
            assertTrue(adapter.readDashboard(1500).blocked)
        }
        response = NiuHotspot20.bigFrameBytes(0x81, status(3, true))
        assertTrue(adapter.readDashboard(1500).blocked)
        response = NiuHotspot20.bigFrameBytes(0x81, status(2, false))
        assertEquals(NiuDashboardRead(null), adapter.readDashboard(1500))
        idle = false
        assertTrue(adapter.readDashboard(1500).blocked)
    }

    @Test fun earlyAuthNotificationAdvancesExactlyOnceAfterWrite() {
        val order = NiuAuthWriteOrder()
        val step = NiuKqiAuthStep.Write("01")
        assertTrue(order.deferUntilWritten(step, true))
        assertSame(step, order.take())
        assertNull(order.take())
        assertTrue(order.deferUntilWritten(step, true))
        order.clear()
        assertNull(order.take())
        assertFalse(order.deferUntilWritten(step, false))
    }

    @Test fun retryOnlyTemporaryAuthorizationBeforeSubmission() {
        fun allowed(sent: Boolean = false, retried: Boolean = false, ap: Boolean = true,
            reason: NiuLiveAuthorizationStatus = NiuLiveAuthorizationStatus.RETRY_EXHAUSTED) =
            niuPhoneSetupRetryAllowed(NiuConnectionMode.DASHBOARD_WIFI, NiuSetupBlePhase.AUTHORIZING,
                reason, retried, sent, ap)
        assertTrue(allowed())
        assertFalse(allowed(sent = true))
        assertFalse(allowed(retried = true))
        assertFalse(allowed(ap = false))
        assertFalse(allowed(reason = NiuLiveAuthorizationStatus.DENIED))
    }

    @Test fun noRetryAfterCancelOrPermissionDenial() {
        assertFalse(niuDashboardRetryJoin(NiuDashboardJoinOutcome.Stale))
        assertFalse(niuDashboardRetryJoin(NiuDashboardJoinOutcome.Failed("系统未允许请求网络")))
        assertTrue(niuDashboardRetryJoin(NiuDashboardJoinOutcome.Failed("目标 Wi-Fi 未分配有效 IPv4，请重试")))
    }
}
