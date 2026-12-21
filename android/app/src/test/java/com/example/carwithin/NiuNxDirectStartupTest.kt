package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuNxDirectStartupTest {
    @Test fun bleGateDecisionBlocksOccupancyAndRefusalButKeepsManualNetworkForUnverified() {
        val noBluetooth = niuBleGateOutcome(
            sessionAuthorized = false,
            notificationsAvailable = false,
            vehicleMatches = false,
            sessionReady = false,
            state = null,
            statusCode = null,
        )
        assertEquals(NiuBleGateOutcomeKind.UNVERIFIED, noBluetooth.kind)
        assertFalse(noBluetooth.blocksLaunch)
        assertTrue(noBluetooth.message.contains("未核验"))
        assertTrue(noBluetooth.message.contains("手动已连接网络"))

        val noNotify = niuBleGateOutcome(true, false, true, true, null, null)
        assertEquals(NiuBleGateOutcomeKind.UNVERIFIED, noNotify.kind)
        assertTrue(noNotify.message.contains("通知不可用"))

        val foreignVehicle = niuBleGateOutcome(true, true, false, true, NiuProjectionSessionState.USABLE, null)
        assertEquals(NiuBleGateOutcomeKind.CANCELLED, foreignVehicle.kind)
        assertTrue(foreignVehicle.blocksLaunch)
        assertTrue(foreignVehicle.message.contains("不一致"))
        assertTrue(foreignVehicle.message.contains("已取消启动"))

        // BLE business status 09 occupies Wi-Fi and blocks; it is explicitly distinct from TCP 05/09.
        val ble09 = niuBleGateOutcome(true, true, true, true, NiuProjectionSessionState.BUSY, 9)
        assertEquals(NiuBleGateOutcomeKind.BLOCKED, ble09.kind)
        assertTrue(ble09.blocksLaunch)
        assertTrue(ble09.message.contains("BLE 业务状态 09"))
        assertTrue(ble09.message.contains("不是 TCP 05/09"))
        assertTrue(ble09.message.contains("已阻止启动"))

        val ble06 = niuBleGateOutcome(true, true, true, true, NiuProjectionSessionState.BUSY, 6)
        assertEquals(NiuBleGateOutcomeKind.BLOCKED, ble06.kind)
        assertTrue(ble06.message.contains("BLE 业务状态 06"))

        val rejected = niuBleGateOutcome(true, true, true, true, NiuProjectionSessionState.REJECTED, 5)
        assertEquals(NiuBleGateOutcomeKind.BLOCKED, rejected.kind)
        assertTrue(rejected.message.contains("明确拒绝"))
        assertTrue(rejected.message.contains("已阻止启动"))

        // Historical hotspot/network failure and unknown TCP status are not P2P occupancy/refusal.
        val networkFailed = niuBleGateOutcome(true, true, true, true, NiuProjectionSessionState.NETWORK_FAILED, null)
        assertEquals(NiuBleGateOutcomeKind.UNVERIFIED, networkFailed.kind)
        assertFalse(networkFailed.blocksLaunch)
        assertTrue(networkFailed.message.contains("未核验"))

        val ready = niuBleGateOutcome(true, true, true, true, NiuProjectionSessionState.USABLE, null)
        assertEquals(NiuBleGateOutcomeKind.READY, ready.kind)
        assertTrue(ready.verified)
        assertFalse(ready.blocksLaunch)
        assertTrue(ready.message.contains("未发送密码"))

        for (state in listOf(
            null,
            NiuProjectionSessionState.DISCONNECTED,
            NiuProjectionSessionState.WAITING_NETWORK,
            NiuProjectionSessionState.WAITING_TCP,
        )) {
            val outcome = niuBleGateOutcome(true, true, true, true, state, null)
            assertEquals("$state must not block manual network", NiuBleGateOutcomeKind.UNVERIFIED, outcome.kind)
            assertFalse(outcome.blocksLaunch)
            assertTrue(outcome.message.contains("未核验"))
        }
    }

    @Test fun bleLaunchGateRejectsConcurrentStartCancellationAndStaleCallbacks() {
        val gate = NiuDirectBleLaunchGate()
        val first = requireNotNull(gate.begin("NX:digest", 7L))
        assertNull("concurrent preflight must be rejected", gate.begin("NX:digest", 7L))
        assertTrue(gate.busy)
        assertTrue(gate.cancel())
        assertFalse(gate.busy)
        // Late callback after cancel is cancelled and never evaluates the launch result.
        var evaluated = false
        val cancelled = gate.complete(first, stillValid = { true }) {
            evaluated = true
            NiuBleGateOutcome(NiuBleGateOutcomeKind.READY, "should not run")
        }
        assertEquals(NiuBleGateOutcomeKind.CANCELLED, cancelled.kind)
        assertTrue(cancelled.blocksLaunch)
        assertFalse(evaluated)

        // New attempt after cancellation gets a fresh token; a stale result cannot complete it.
        val second = requireNotNull(gate.begin("NX:digest", 7L))
        assertTrue(second.token > first.token)
        val stale = gate.complete(first, stillValid = { true }) {
            NiuBleGateOutcome(NiuBleGateOutcomeKind.READY, "stale")
        }
        assertEquals(NiuBleGateOutcomeKind.CANCELLED, stale.kind)
        assertFalse(gate.complete(second, stillValid = { false }) {
            NiuBleGateOutcome(NiuBleGateOutcomeKind.READY, "stale context")
        }.let { it.kind != NiuBleGateOutcomeKind.CANCELLED })
        // Complete the new attempt once; duplicate completion is inert.
        val third = gate.begin("NX:digest", 8L)
        assertNotNull(third)
        val ready = gate.complete(third!!, stillValid = { true }) {
            NiuBleGateOutcome(NiuBleGateOutcomeKind.READY, "ok")
        }
        assertEquals(NiuBleGateOutcomeKind.READY, ready.kind)
        assertEquals(NiuBleGateOutcomeKind.CANCELLED,
            gate.complete(third, stillValid = { true }) { NiuBleGateOutcome(NiuBleGateOutcomeKind.READY, "dup") }.kind)
        // Invalid identity/generation fails closed.
        assertNull(gate.begin("", 3L))
        assertNull(gate.begin("NX:digest", 0L))
    }

    @Test fun wifiRepairGuidanceIsManualRequiresParkingAndStopAndNeverClaimsAutoRestart() {
        assertTrue(NiuWifiRepairGuidance.available(running = false, connecting = false, carLifeRunning = false))
        assertFalse(NiuWifiRepairGuidance.available(running = true, connecting = false, carLifeRunning = false))
        assertFalse(NiuWifiRepairGuidance.available(running = false, connecting = true, carLifeRunning = false))
        assertFalse(NiuWifiRepairGuidance.available(running = false, connecting = false, carLifeRunning = true))
        assertNotNull(NiuWifiRepairGuidance.blockedReason(running = true, connecting = false, carLifeRunning = false))
        assertNotNull(NiuWifiRepairGuidance.blockedReason(running = false, connecting = false, carLifeRunning = true))
        assertNull(NiuWifiRepairGuidance.blockedReason(running = false, connecting = false, carLifeRunning = false))
        val text = listOf(NiuWifiRepairGuidance.CONFIRM_MESSAGE, NiuWifiRepairGuidance.SAFETY_NOTE) +
            NiuWifiRepairGuidance.MANUAL_STEPS
        val all = text.joinToString("\n")
        assertTrue(all.contains("安全停车"))
        assertTrue(all.contains("官方小牛 App"))
        assertTrue(all.contains("修复车辆 Wi-Fi"))
        assertTrue(all.contains("重新加入"))
        assertTrue(all.contains("重新查找") || all.contains("重新连接"))
        assertTrue(all.contains("不会自动重启"))
        assertTrue(all.contains("不会清除"))
        assertTrue(all.contains("单独确认重启仪表"))
        assertTrue(all.contains("不能保证修复"))
        assertTrue(NiuWifiRepairGuidance.MANUAL_STEPS.size >= 3)
    }

    @Test fun bleReadOnlyQuerySurfacesStatus09OccupancyAndExplicitAbnormalRejection() {
        val key = "00".repeat(16)
        fun errorFrame21(code: Int, value: Int): ByteArray {
            val head = byteArrayOf(0x5a, 0xa5.toByte(), 0, 4, code.toByte(), (value + 0x33).toByte())
            val sum = head.sum().toByte()
            return head + sum + byteArrayOf(0x96.toByte())
        }
        fun link(frame: ByteArray) = NiuPhoneHotspot20(
            "NX", 7, { key }, { true }, 21, notificationsReady = { true },
        ) { operation, _ ->
            operation.receive(frame)
            byteArrayOf()
        }
        val occupied = link(errorFrame21(0xc1, 9)).readTcpStatus(1, 7, 500)
        assertNotNull(occupied)
        assertEquals(NiuProjectionNavigationReply.BUSY, occupied!!.navigation)
        assertEquals(9, occupied.statusCode)
        val rejected = link(errorFrame21(0xc1, 7)).readTcpStatus(1, 7, 500)
        assertNotNull(rejected)
        assertEquals(NiuProjectionNavigationReply.REJECTED, rejected!!.navigation)
        assertEquals(7, rejected.statusCode)
        // Malformed reply is not promoted to explicit occupancy/rejection.
        val badChecksum = errorFrame21(0xc1, 9).also { it[6] = (it[6] + 1).toByte() }
        assertNull(link(badChecksum).readTcpStatus(1, 7, 500))
        // Notification unavailable makes the adapter unavailable for the launch gate.
        val noNotify = NiuPhoneHotspot20(
            "NX", 7, { key }, { true }, 21, notificationsReady = { false },
        ) { _, _ -> byteArrayOf() }
        assertFalse(NiuHotspotAdapter(noNotify).notificationsAvailable)
        assertFalse(NiuHotspotAdapter(noNotify).isAuthorized())
    }

    @Test fun nxStartupStrategyPersistsInWifiSnapshotOnlyForNx() {
        val nx = InstrumentModel.NIU_OS_FIVE
        val strict = NiuSettings.defaultFor(nx).copy(nxStartupStrategy = NiuNxStartupStrategy.STRICT)
        val snapshot = NiuProfileSnapshotCodec.snapshot(strict)
        assertEquals(NiuNxStartupStrategy.STRICT, snapshot.nxStartupStrategy)
        val raw = requireNotNull(
            NiuProfileSnapshotCodec.encodeWifi(snapshot, nx, NiuConnectionMode.WIFI_DIRECT_P2P),
        )
        assertTrue(raw.contains("\"nxStartup\":\"STRICT\""))
        val decoded = requireNotNull(
            NiuProfileSnapshotCodec.decodeWifi(raw, nx, NiuConnectionMode.WIFI_DIRECT_P2P),
        )
        assertEquals(NiuNxStartupStrategy.STRICT, decoded.nxStartupStrategy)
        val restored = requireNotNull(
            NiuProfileSnapshotCodec.applyWifi(decoded, strict.copy(nxStartupStrategy = NiuNxStartupStrategy.COMPATIBLE)),
        )
        assertEquals(NiuNxStartupStrategy.STRICT, restored.nxStartupStrategy)
        // Legacy snapshot JSON without nxStartup decodes as compatible.
        val legacyRaw = raw.replace("\"nxStartup\":\"STRICT\",", "")
        assertFalse(legacyRaw.contains("nxStartup"))
        val legacy = requireNotNull(
            NiuProfileSnapshotCodec.decodeWifi(legacyRaw, nx, NiuConnectionMode.WIFI_DIRECT_P2P),
        )
        assertEquals(NiuNxStartupStrategy.COMPATIBLE, legacy.nxStartupStrategy)
        // Invalid strategy fails closed instead of guessing.
        assertNull(NiuProfileSnapshotCodec.decodeWifi(
            raw.replace("\"STRICT\"", "\"UNKNOWN\""), nx, NiuConnectionMode.WIFI_DIRECT_P2P,
        ))
        // Non-NX restore never applies NX startup strategy.
        val other = InstrumentModel.NIU_NXT_HYPER
        val otherBase = NiuSettings.defaultFor(other)
        val otherSnapshot = NiuProfileSnapshotCodec.snapshot(strict)
        val otherApplied = NiuProfileSnapshotCodec.applyWifi(otherSnapshot, otherBase)!!
        assertEquals(NiuNxStartupStrategy.COMPATIBLE, otherApplied.nxStartupStrategy)
    }
}
