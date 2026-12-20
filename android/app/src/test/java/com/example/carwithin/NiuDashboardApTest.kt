package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test

class NiuDashboardApTest {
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
