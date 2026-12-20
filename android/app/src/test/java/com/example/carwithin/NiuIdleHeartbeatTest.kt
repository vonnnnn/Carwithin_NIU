package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuIdleHeartbeatTest {
    @Test fun directHeartbeatOverridesAllModelsOnlyWhileUsingP2p() {
        for (model in InstrumentModel.entries.filter { it.usesNiu }) {
            val saved = NiuSettings.defaultFor(model).copy(heartbeatEnabled = false,
                heartbeatIntervalSeconds = 5, heartbeatTimeoutSeconds = 15, idleHeartbeatEnabled = true)
            val original = saved.toStreamOptions()
            for (strategy in NiuNxStartupStrategy.entries) {
                val direct = saved.copy(connectionMode = NiuConnectionMode.WIFI_DIRECT_P2P, nxStartupStrategy = strategy)
                val options = direct.toStreamOptions()
                assertTrue(options.wifiDirect())
                assertTrue(options.heartbeatEnabled())
                assertFalse(options.idleHeartbeatEnabled())
                assertEquals(2, options.heartbeatIntervalSeconds())
                assertEquals(30, options.heartbeatTimeoutSeconds())
                assertEquals(original, direct.copy(connectionMode = saved.connectionMode,
                    nxStartupStrategy = saved.nxStartupStrategy).toStreamOptions())
            }
        }
    }

    @Test fun nxDirectSendsPeriodicHeartbeatsEvenWhenVideoIsContinuous() {
        val options = NiuSettings.defaultFor(InstrumentModel.NIU_OS_FIVE).copy(connectionMode = NiuConnectionMode.WIFI_DIRECT_P2P).toStreamOptions()
        val interval = options.heartbeatIntervalMillis()
        val timeout = options.heartbeatTimeoutMillis() * 1_000_000L
        assertEquals(2_000L, interval)
        assertEquals(30_000_000_000L, timeout)
        fun due(started: Boolean, now: Long) = NiuIdleHeartbeatPolicy.periodicHeartbeatDue(
            started, options.heartbeatEnabled(), options.idleHeartbeatEnabled(), interval, now)
        assertFalse(due(false, interval))
        assertFalse(due(true, interval - 1))
        assertTrue(due(true, interval))
        val lastReply = 1_000_000_000L
        assertFalse(NiuIdleHeartbeatPolicy.readIdleExpired(true, lastReply, lastReply + 10_000_000_001L, timeout))
        assertFalse(NiuIdleHeartbeatPolicy.readIdleExpired(true, lastReply, lastReply + timeout, timeout))
        assertTrue(NiuIdleHeartbeatPolicy.readIdleExpired(true, lastReply, lastReply + timeout + 1, timeout))
    }

    @Test fun writeIdleUsesStrictThreeSecondBoundaryAndRequiresExplicitEnable() {
        val last = 1_000_000_000L
        assertFalse(NiuIdleHeartbeatPolicy.writeIdleDue(false, last, last + 3_000_000_000L))
        assertFalse(NiuIdleHeartbeatPolicy.writeIdleDue(false, last, last + 9_000_000_000L))
        assertFalse(NiuIdleHeartbeatPolicy.writeIdleDue(true, 0L, last + 9_000_000_000L))
        assertFalse(NiuIdleHeartbeatPolicy.writeIdleDue(true, last, last + 3_000_000_000L))
        assertTrue(NiuIdleHeartbeatPolicy.writeIdleDue(true, last, last + 3_000_000_001L))
        // A newer successful write pushes the next idle heartbeat boundary.
        val newer = last + 2_500_000_000L
        assertFalse(NiuIdleHeartbeatPolicy.writeIdleDue(true, newer, last + 5_000_000_000L))
        assertTrue(NiuIdleHeartbeatPolicy.writeIdleDue(true, newer, newer + 3_000_000_001L))
    }

    @Test fun readIdleUsesStrictTenSecondBoundaryAndNeverRefreshesFromWrites() {
        val lastReply = 5_000_000_000L
        assertFalse(NiuIdleHeartbeatPolicy.readIdleExpired(false, lastReply, lastReply + 99_000_000_000L))
        assertFalse(NiuIdleHeartbeatPolicy.readIdleExpired(true, 0L, lastReply + 99_000_000_000L))
        assertFalse(NiuIdleHeartbeatPolicy.readIdleExpired(true, lastReply, lastReply + 10_000_000_000L))
        assertTrue(NiuIdleHeartbeatPolicy.readIdleExpired(true, lastReply, lastReply + 10_000_000_001L))
        // A valid reply at a later time refreshes the read-idle baseline.
        val laterReply = lastReply + 7_000_000_000L
        assertFalse(NiuIdleHeartbeatPolicy.readIdleExpired(true, laterReply, laterReply + 10_000_000_000L))
        assertTrue(NiuIdleHeartbeatPolicy.readIdleExpired(true, laterReply, laterReply + 10_000_000_001L))
    }

    @Test fun idleOptionIsIndependentDefaultOffPersistsAndKeepsLegacyHeartbeatConfig() {
        for (model in InstrumentModel.entries.filter { it.usesNiu }) {
            val defaults = NiuSettings.defaultFor(model)
            assertFalse("$model idle must default off", defaults.idleHeartbeatEnabled)
            val options = defaults.toStreamOptions()
            if (defaults.connectionMode == NiuConnectionMode.DASHBOARD_WIFI) {
                assertEquals(defaults.dashboardCompatibility, options.heartbeatEnabled())
                assertFalse(options.idleHeartbeatEnabled())
                assertFalse(options.nxCompatibleStartup())
                assertEquals(0, options.heartbeatTimeoutSeconds())
            } else if (defaults.connectionMode == NiuConnectionMode.PHONE_HOTSPOT) {
                assertEquals(options.heartbeatEnabled(), options.idleHeartbeatEnabled())
                assertEquals(3, options.heartbeatIntervalSeconds())
            } else {
                assertFalse(options.idleHeartbeatEnabled())
            }
            assertEquals(3_000L, NiuStreamOptions.IDLE_HEARTBEAT_WRITE_MS)
            assertEquals(10_000L, NiuStreamOptions.IDLE_HEARTBEAT_READ_MS)
            assertEquals(2_000L, NiuStreamOptions.NX_COMPATIBLE_WRITE_IDLE_MS)
            assertEquals(10_000L, NiuStreamOptions.NX_COMPATIBLE_READ_IDLE_MS)
        }
        val model = InstrumentModel.NIU_FX_PRO_2025
        val base = NiuSettings.defaultFor(model)
        val enabled = base.copy(idleHeartbeatEnabled = true)
        val decoded = NiuSettingsCodec.decode(NiuSettingsCodec.encode(enabled), base, model)
        assertTrue(decoded.idleHeartbeatEnabled)
        assertEquals(base.heartbeatEnabled, decoded.heartbeatEnabled)
        assertEquals(base.heartbeatIntervalSeconds, decoded.heartbeatIntervalSeconds)
        assertEquals(base.heartbeatTimeoutSeconds, decoded.heartbeatTimeoutSeconds)

        // Explicitly disabling periodic heartbeat stays disabled even if idle compatibility is on.
        val noPeriodic = base.copy(connectionMode = NiuConnectionMode.PHONE_HOTSPOT, dashboardApRequested = false,
            heartbeatEnabled = false, heartbeatIntervalSeconds = 5, heartbeatTimeoutSeconds = 15,
            idleHeartbeatEnabled = true)
        val orders = noPeriodic.toStreamOptions()
        assertFalse(orders.heartbeatEnabled())
        assertFalse(orders.idleHeartbeatEnabled())
        assertEquals(3, orders.heartbeatIntervalSeconds())
        assertEquals(5, noPeriodic.heartbeatIntervalSeconds)
        assertEquals(15, orders.heartbeatTimeoutSeconds())

        // Legacy settings JSON without idleBeat keeps old values and never enables idle heartbeat.
        val legacyRaw = """{"v":2,"preset":"STANDARD","w":800,"h":480,"mode":"DASHBOARD_WIFI","beat":false,"beatInt":5,"beatTimeout":15}"""
        val legacy = NiuSettingsCodec.decode(legacyRaw, NiuSettings.defaultFor(InstrumentModel.NIU_NXT_HYPER),
            InstrumentModel.NIU_NXT_HYPER)
        assertFalse(legacy.idleHeartbeatEnabled)
        assertFalse(legacy.heartbeatEnabled)
        assertEquals(5, legacy.heartbeatIntervalSeconds)
        assertEquals(15, legacy.heartbeatTimeoutSeconds)
        assertFalse(legacy.toStreamOptions().idleHeartbeatEnabled())
        assertEquals("关闭（保留原周期心跳/超时配置）", niuIdleHeartbeatLabel(false))
        assertTrue(niuIdleHeartbeatLabel(true).contains("3 秒"))
        assertTrue(niuIdleHeartbeatLabel(true).contains("10 秒"))
    }

    @Test fun legacySixteenArgumentOptionsAndSnapshotStayOffCompatible() {
        val legacyOptions = NiuStreamOptions(
            true, false, 0, 0, false, 1, 0, false, false, 5, 15, false, false, 30, false, true,
        )
        assertFalse(legacyOptions.idleHeartbeatEnabled())
        assertFalse(legacyOptions.heartbeatEnabled())
        assertEquals(5, legacyOptions.heartbeatIntervalSeconds())
        assertEquals(15, legacyOptions.heartbeatTimeoutSeconds())
        assertEquals(true, legacyOptions.sendParameterSetsOnChange())

        val settings = NiuSettings.defaultFor(InstrumentModel.NIU_FX_PRO_2025).copy(idleHeartbeatEnabled = true)
        val snapshot = NiuProfileSnapshotCodec.snapshot(settings)
        assertTrue(snapshot.idleHeartbeatEnabled)
        val raw = NiuProfileSnapshotCodec.encodeWifi(snapshot, InstrumentModel.NIU_FX_PRO_2025,
            NiuConnectionMode.PHONE_HOTSPOT)!!
        assertTrue(raw.contains("\"idleBeat\":true"))
        val decoded = NiuProfileSnapshotCodec.decodeWifi(raw, InstrumentModel.NIU_FX_PRO_2025,
            NiuConnectionMode.PHONE_HOTSPOT)!!
        assertTrue(decoded.idleHeartbeatEnabled)
        val restored = NiuProfileSnapshotCodec.applyWifi(decoded, settings.copy(idleHeartbeatEnabled = false))!!
        assertTrue(restored.idleHeartbeatEnabled)

        // Old snapshot JSON without idleBeat decodes as off; non-boolean corrupt values fail closed.
        val legacyRaw = raw.replace("\"idleBeat\":true,", "")
        assertFalse(legacyRaw.contains("idleBeat"))
        val legacy = NiuProfileSnapshotCodec.decodeWifi(legacyRaw, InstrumentModel.NIU_FX_PRO_2025,
            NiuConnectionMode.PHONE_HOTSPOT)
        assertNotNull(legacy)
        assertFalse(legacy!!.idleHeartbeatEnabled)
        assertNull(NiuProfileSnapshotCodec.decodeWifi(raw.replace("\"idleBeat\":true", "\"idleBeat\":\"yes\""),
            InstrumentModel.NIU_FX_PRO_2025, NiuConnectionMode.PHONE_HOTSPOT))
    }

    @Test fun fourHeartbeatCombinationsUseRealConfiguredOptions() {
        fun options(heartbeat: Boolean, idle: Boolean) = NiuSettings.defaultFor(InstrumentModel.NIU_NXT_HYPER)
            .copy(connectionMode = NiuConnectionMode.CONFIGURED_NETWORK, heartbeatEnabled = heartbeat, heartbeatIntervalSeconds = 5, heartbeatTimeoutSeconds = 15,
                idleHeartbeatEnabled = idle)
            .toStreamOptions()
        // 1) main off + idle off: no periodic, no idle, original configured timeout only.
        val offOff = options(false, false)
        assertFalse(offOff.heartbeatEnabled())
        assertFalse(NiuIdleHeartbeatPolicy.periodicModeActive(offOff.heartbeatEnabled(), offOff.idleHeartbeatEnabled()))
        assertFalse(NiuIdleHeartbeatPolicy.idleModeActive(offOff.heartbeatEnabled(), offOff.idleHeartbeatEnabled()))
        assertFalse(NiuConnection(null, NiuProtocol.FORMAT_COUNTDOWN, offOff).idleHeartbeatConfigured())
        // 2) main off + idle on: idle selection is stored but can never send or apply 3s/10s policy.
        val offOn = options(false, true)
        assertFalse(offOn.heartbeatEnabled())
        assertTrue(offOn.idleHeartbeatEnabled())
        assertFalse(NiuIdleHeartbeatPolicy.periodicModeActive(offOn.heartbeatEnabled(), offOn.idleHeartbeatEnabled()))
        assertFalse(NiuIdleHeartbeatPolicy.idleModeActive(offOn.heartbeatEnabled(), offOn.idleHeartbeatEnabled()))
        assertFalse(NiuConnection(null, NiuProtocol.FORMAT_COUNTDOWN, offOn).idleHeartbeatConfigured())
        assertTrue(niuIdleHeartbeatEffectiveLabel(false, true).contains("不发送任何心跳"))
        // 3) main on + idle off: original periodic sending and original timeout.
        val onOff = options(true, false)
        assertTrue(NiuIdleHeartbeatPolicy.periodicModeActive(onOff.heartbeatEnabled(), onOff.idleHeartbeatEnabled()))
        assertFalse(NiuIdleHeartbeatPolicy.idleModeActive(onOff.heartbeatEnabled(), onOff.idleHeartbeatEnabled()))
        assertTrue(onOff.heartbeatEnabled())
        assertEquals(5, onOff.heartbeatIntervalSeconds())
        assertEquals(15, onOff.heartbeatTimeoutSeconds())
        assertFalse(NiuConnection(null, NiuProtocol.FORMAT_COUNTDOWN, onOff).idleHeartbeatConfigured())
        // 4) main on + idle on: only idle 3s/10s policy, periodic sending is not stacked.
        val onOn = options(true, true)
        assertTrue(NiuIdleHeartbeatPolicy.idleModeActive(onOn.heartbeatEnabled(), onOn.idleHeartbeatEnabled()))
        assertFalse(NiuIdleHeartbeatPolicy.periodicModeActive(onOn.heartbeatEnabled(), onOn.idleHeartbeatEnabled()))
        assertTrue(NiuConnection(null, NiuProtocol.FORMAT_COUNTDOWN, onOn).idleHeartbeatConfigured())
        assertTrue(niuIdleHeartbeatEffectiveLabel(true, true).contains("不叠加周期发送"))
        assertTrue(niuIdleHeartbeatEffectiveLabel(true, false).contains("原周期心跳"))
        assertFalse(onOn.idleHeartbeatEnabled() == onOff.idleHeartbeatEnabled())
    }

    @Test fun independentAndMirrorHeartbeatGateOnFirstFrameAndConfiguredModes() {
        // Never send periodic or idle heartbeats before the first frame starts the session.
        assertFalse(NiuIdleHeartbeatPolicy.periodicHeartbeatDue(false, true, false, 0L, 9_999L))
        assertFalse(NiuIdleHeartbeatPolicy.idleHeartbeatEligible(false, true, true))
        assertFalse(NiuIdleHeartbeatPolicy.periodicHeartbeatDue(true, false, false, 0L, 9_999L))
        assertFalse(NiuIdleHeartbeatPolicy.periodicHeartbeatDue(true, false, true, 0L, 9_999L))
        assertFalse(NiuIdleHeartbeatPolicy.idleHeartbeatEligible(true, false, true))
        // Original periodic mode waits for the configured beat interval.
        assertFalse(NiuIdleHeartbeatPolicy.periodicHeartbeatDue(true, true, false, 2_000L, 1_999L))
        assertTrue(NiuIdleHeartbeatPolicy.periodicHeartbeatDue(true, true, false, 2_000L, 2_000L))
        // Compatibility idle mode never stacks periodic sends.
        assertFalse(NiuIdleHeartbeatPolicy.periodicHeartbeatDue(true, true, true, 2_000L, 9_999L))
        assertTrue(NiuIdleHeartbeatPolicy.idleHeartbeatEligible(true, true, true))
        assertFalse(NiuIdleHeartbeatPolicy.idleHeartbeatEligible(true, true, false))
    }

    @Test fun recoveryFailureSummaryNeverEchoesRawErrorText() {
        val raw = "小牛仪表连接中断：private-raw-detail 192.168.1.9 secret"
        for ((input, expected) in listOf(
            "通道占用" to "占用",
            "仪表拒绝启动" to "拒绝",
            "连接超时" to "超时",
            "连接中断" to "中断",
            "session failed" to "失败",
            null to "会话已结束",
        )) {
            val reason = niuRecoveryFixedReason(input)
            assertTrue(reason.contains(expected))
            assertFalse(reason.contains("192.168.1.9"))
            assertFalse(reason.contains("private-raw-detail"))
        }
        val safe = niuRecoveryFixedReason(raw)
        assertFalse(safe.contains("192.168.1.9"))
        assertFalse(safe.contains("secret"))
        assertFalse(safe.contains("private-raw-detail"))
    }

    @Test fun recoveryRejectsBusyStoppedAndStaleSessionsWithoutConsumingSteps() {
        val state = NiuBlackScreenRecoveryState(minimumSpacingMs = 2_000L)
        assertEquals(NiuRecoveryAction.REJECTED, state.request(0, true, true, navigationBusy = true).action)
        assertEquals(NiuRecoveryAction.REJECTED, state.request(0, true, true, userStopped = true).action)
        assertEquals(NiuRecoveryAction.REJECTED, state.request(0, true, true, staleSession = true).action)
        // Rejections above must not consume the one-session budget or start cooldown.
        assertEquals(NiuRecoveryAction.KEYFRAME, state.request(0, true, true).action)
        assertTrue(state.status(0, true, true).contains("冷却"))
        assertEquals(NiuRecoveryAction.REJECTED, state.request(500, true, true).action)
        assertEquals(NiuRecoveryAction.DEEP_RECONNECT, state.request(2_000, true, true).action)
        assertEquals(NiuRecoveryAction.REJECTED, state.request(4_000, true, true, navigationBusy = true).action)
        assertEquals(NiuRecoveryAction.REJECTED, state.request(4_000, true, true).action)
        assertTrue(state.status(4_000, true, true).contains("已用完"))
        assertTrue(state.status(4_000, true, true, navigationBusy = true).contains("导航忙"))
        assertTrue(state.status(0, false, true).contains("未运行"))
        assertTrue(state.status(0, true, false).contains("不适用"))
    }
}
