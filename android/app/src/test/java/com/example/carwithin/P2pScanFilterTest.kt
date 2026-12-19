package com.example.carwithin

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class P2pScanFilterTest {
    @Test fun carLifeStopRechecksAnExistingGroupEvenDuringTcpStartup() {
        for (pendingTcp in listOf(false, true)) {
            val state = ProjectionState(connected = !pendingTcp, connecting = pendingTcp, outputRunning = true)
            check(state.niuP2pStopAction(direct = true, hasGroupRoute = true) == NiuP2pStopAction.RECHECK)
            check(state.niuP2pStopAction(direct = false, hasGroupRoute = true) != NiuP2pStopAction.RECHECK)
            check(state.copy(testPattern = true).niuP2pStopAction(true, true) != NiuP2pStopAction.RECHECK)
        }
        check(ProjectionState(connecting = true).niuP2pStopAction(true, false) == NiuP2pStopAction.CANCEL_PENDING)
        check(ProjectionState().niuP2pStopAction(true, false) == NiuP2pStopAction.NONE)
    }

    @Test fun independentVideoDoesNotOwnTheVerifiedWifiGroup() {
        val host = "192.168.49.1"
        val streaming = ProjectionState(connected = true).withIndependentTransport(host, "starting")
        val stopped = streaming.withIndependentTransport(host, "stopped")
        check(streaming.connected && stopped.connected && !stopped.connecting)
        check(stopped.connection.contains(host) && stopped.output == "stopped")
        val dropped = streaming.withIndependentTransport(null, "stopped", "P2P disconnected")
        check(!dropped.connected && !dropped.connecting && dropped.connection == "P2P disconnected")
        val restarted = stopped.withIndependentTransport(host, "starting")
        check(restarted.connected && restarted.output == "starting")
    }

    @Test
    fun fiveInchAcceptsOriginalAndReportedNameFamilies() {
        val five = InstrumentModel.NINEBOT_FIVE
        assertTrue(five.matchesP2p("DIRECT-9c4hIpQe5", false))
        assertTrue(five.matchesP2p("DIRECT-c7Ab123", false))
        assertTrue(five.matchesP2p("C7Ab123", false))
        assertTrue(five.matchesP2p("DIRECT-082gAb123456", false))
        assertFalse(five.matchesP2p("DIRECT-082gAb123", false))
        assertFalse(five.matchesP2p("DIRECT-083gAb123456", false))
        assertFalse(InstrumentModel.NINEBOT_JPEG.matchesP2p("DIRECT-082gAb123456", false))
        assertFalse(five.matchesP2p("DIRECT-c9Ab123", false))
        assertFalse(InstrumentModel.NINEBOT_JPEG.matchesP2p("DIRECT-c7Ab123", false))
    }

    @Test
    fun showAllAllowsUnrecognizedNamesForManualSelection() {
        val five = InstrumentModel.NINEBOT_FIVE
        assertFalse(ProjectionState().showAllP2pDevices)
        assertFalse(five.matchesP2p("OtherPeer", false))
        assertTrue(five.matchesP2p("OtherPeer", true))
        assertFalse(five.matchesP2p(" ", true))
        assertFalse(InstrumentModel.BROWSER.matchesP2p("OtherPeer", true))
    }
}
