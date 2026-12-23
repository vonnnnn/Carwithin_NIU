package com.example.carwithin

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuAutoStopPolicyTest {
    private val wifi = setOf(NiuAutoStopLink.WIFI)
    private val ble = setOf(NiuAutoStopLink.BLE)
    private val both = setOf(NiuAutoStopLink.WIFI, NiuAutoStopLink.BLE)
    private val none = emptySet<NiuAutoStopLink>()

    private fun policy(ms: Long = 3_000L) = NiuAutoStopPolicy(ms)

    private fun NiuAutoStopPolicy.feed(
        now: Long,
        enabled: Boolean = true,
        session: String? = "s1",
        primary: NiuAutoStopLink? = NiuAutoStopLink.WIFI,
        active: Boolean = true,
        primaryConnected: Boolean = true,
        connected: Set<NiuAutoStopLink> = wifi,
    ): Boolean = update(enabled, session, primary, active, primaryConnected, connected, now)

    @Test fun offNeverStops() {
        val p = policy()
        assertFalse(p.feed(0, enabled = false, primaryConnected = true, connected = wifi))
        p.disarm()
        assertFalse(p.feed(10_000, enabled = false, primaryConnected = false, connected = none))
    }

    @Test fun noPrimaryEstablishedNeverStops() {
        val p = policy()
        assertFalse(p.feed(0, primaryConnected = false, connected = none))
        assertFalse(p.feed(10_000, primaryConnected = false, connected = none))
        assertFalse(p.update(true, "s1", NiuAutoStopLink.WIFI, true, false, none, 20_000))
    }

    @Test fun batteryOnlyIgnoresWifiAndNeedsBleLoss() {
        val p = policy()
        assertFalse(p.feed(0, primary = NiuAutoStopLink.BLE, primaryConnected = true, connected = ble))
        // Irrelevant Wi-Fi appears/disappears without affecting a BLE-only session.
        assertFalse(p.feed(1_000, primary = NiuAutoStopLink.BLE, primaryConnected = true, connected = both))
        assertFalse(p.feed(2_000, primary = NiuAutoStopLink.BLE, primaryConnected = true, connected = ble))
        // BLE lost while Wi-Fi is still up must still start the grace timer for BLE-only.
        assertFalse(p.feed(3_000, primary = NiuAutoStopLink.BLE, primaryConnected = false, connected = wifi))
        assertFalse(p.feed(5_999, primary = NiuAutoStopLink.BLE, primaryConnected = false, connected = wifi))
        assertTrue(p.update(true, "s1", NiuAutoStopLink.BLE, true, false, wifi, 6_000))
    }

    @Test fun wifiOnlyDoesNotWaitForNeverConnectedBle() {
        val p = policy()
        assertFalse(p.feed(0, primaryConnected = true, connected = wifi))
        assertFalse(p.feed(1_000, primaryConnected = false, connected = none))
        assertFalse(p.feed(3_999, primaryConnected = false, connected = none))
        assertTrue(p.feed(4_000, primaryConnected = false, connected = none))
        assertTrue(p.confirmAndFire("s1", true))
        assertFalse(p.confirmAndFire("s1", true))
    }

    @Test fun dualLossWaitsForBothWifiThenBle() {
        val p = policy()
        assertFalse(p.feed(0, primaryConnected = true, connected = both))
        // Wi-Fi drops first: BLE survives longer than the retry budget, so no deadline starts.
        assertFalse(p.feed(500, primaryConnected = false, connected = ble))
        assertFalse(p.feed(20_500, primaryConnected = false, connected = ble))
        // BLE also drops: grace starts now, not at the earlier Wi-Fi loss.
        assertFalse(p.feed(20_500, primaryConnected = false, connected = none))
        assertFalse(p.feed(23_499, primaryConnected = false, connected = none))
        assertTrue(p.feed(23_500, primaryConnected = false, connected = none))
    }

    @Test fun dualLossWaitsForBothBleThenWifi() {
        val p = policy()
        assertFalse(p.feed(0, primaryConnected = true, connected = both))
        // BLE drops first: Wi-Fi survives, so no deadline starts.
        assertFalse(p.feed(500, primaryConnected = true, connected = wifi))
        assertFalse(p.feed(5_000, primaryConnected = true, connected = wifi))
        assertFalse(p.feed(5_000, primaryConnected = false, connected = none))
        assertFalse(p.feed(7_999, primaryConnected = false, connected = none))
        assertTrue(p.feed(8_000, primaryConnected = false, connected = none))
    }

    @Test fun lateAuxiliaryJoinBecomesRequired() {
        val p = policy()
        assertFalse(p.feed(0, primaryConnected = true, connected = wifi))
        // Auxiliary BLE joins later; it is now part of this session's links.
        assertFalse(p.feed(1_000, primaryConnected = true, connected = both))
        assertFalse(p.feed(2_000, primaryConnected = false, connected = ble))
        assertFalse(p.feed(4_000, primaryConnected = false, connected = none))
        assertFalse(p.feed(6_999, primaryConnected = false, connected = none))
        assertTrue(p.feed(7_000, primaryConnected = false, connected = none))
    }

    @Test fun reconnectWithinGraceCancelsTimer() {
        val p = policy()
        assertFalse(p.feed(0, primaryConnected = true, connected = both))
        assertFalse(p.feed(1_000, primaryConnected = false, connected = none))
        assertFalse(p.feed(3_000, primaryConnected = true, connected = wifi))
        // Returning link cancelled the pending deadline; another loss gets a fresh grace.
        assertFalse(p.feed(3_500, primaryConnected = false, connected = none))
        assertFalse(p.feed(6_499, primaryConnected = false, connected = none))
        assertTrue(p.feed(6_500, primaryConnected = false, connected = none))
    }

    @Test fun sessionChangeCancelsStaleTimer() {
        val p = policy()
        assertFalse(p.feed(0, session = "old", primaryConnected = true, connected = wifi))
        assertFalse(p.feed(1_000, session = "old", primaryConnected = false, connected = none))
        // New session without a newly established primary must not reuse the old deadline.
        assertFalse(p.feed(4_000, session = "new", primaryConnected = false, connected = none))
        assertFalse(p.feed(10_000, session = "new", primaryConnected = false, connected = none))
    }

    @Test fun staleConfirmRejected() {
        val p = policy()
        assertFalse(p.feed(0, session = "s1", primaryConnected = true, connected = wifi))
        assertFalse(p.feed(1_000, session = "s1", primaryConnected = false, connected = none))
        assertTrue(p.feed(4_000, session = "s1", primaryConnected = false, connected = none))
        assertFalse(p.confirmAndFire("s2", true))
        assertFalse(p.confirmAndFire("s1", false))
    }

    @Test fun disableCancelsDeadlineAndRequiresReestablish() {
        val p = policy()
        assertFalse(p.feed(0, primaryConnected = true, connected = wifi))
        assertFalse(p.feed(1_000, primaryConnected = false, connected = none))
        assertFalse(p.feed(2_000, enabled = false, primaryConnected = false, connected = none))
        // Re-enabled while still disconnected must not stop from a stale established session.
        assertFalse(p.feed(3_000, enabled = true, primaryConnected = false, connected = none))
        assertFalse(p.feed(10_000, enabled = true, primaryConnected = false, connected = none))
    }

    @Test fun staleConfirmFromAnotherSessionDoesNotFireOrConsumeNiuSession() {
        val p = policy()
        assertFalse(p.feed(0, session = "niu-output", primaryConnected = true, connected = wifi))
        assertFalse(p.feed(500, session = "niu-output", primaryConnected = false, connected = none))
        assertTrue(p.feed(4_000, session = "niu-output", primaryConnected = false, connected = none))
        // A stale callback from a different output session cannot confirm this stop.
        assertFalse(p.confirmAndFire("other-output", true))
        assertFalse(p.confirmAndFire(null, true))
        assertTrue(p.confirmAndFire("niu-output", true))
        assertFalse(p.confirmAndFire("niu-output", true))
    }

    @Test fun otherOutputSessionChangeCancelsOldDeadline() {
        val p = policy()
        assertFalse(p.feed(0, session = "niu-output", primaryConnected = true, connected = wifi))
        assertFalse(p.feed(500, session = "niu-output", primaryConnected = false, connected = none))
        assertFalse(p.feed(4_000, session = "other-output", primaryConnected = true, connected = wifi))
        assertFalse(p.confirmAndFire("niu-output", true))
        assertFalse(p.feed(10_000, session = "other-output", primaryConnected = false, connected = none))
    }
}
