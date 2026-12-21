package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuWheelTest {
    @Test fun classicAndLegacyCustomMappingsStaySeparate() {
        assertEquals(BarMapping.CLASSIC, BarMapping.resolve(null, false))
        assertEquals(BarMapping.CUSTOM, BarMapping.resolve(null, true))
        val classic = BarMapping.resolve("CLASSIC", true)
        assertEquals(BarMapping.CLASSIC, classic)
        assertEquals(BarGesture.PLUS.default, classic.action(BarGesture.PLUS, "BACK"))
        assertEquals(HandlebarAction.BACK, BarMapping.CUSTOM.action(BarGesture.PLUS, "BACK"))
        assertEquals(HandlebarAction.NONE, BarMapping.CUSTOM.action(BarGesture.DOUBLE_PLUS, "NONE"))
    }

    @Test fun settingsTakeEffectWithoutReplacingTheAuthorizedWheelSession() {
        val sent = mutableListOf<BarGesture>()
        val wheel = NiuWheelIntegration(true, false, sent::add)
        wheel.bindSession(Session())
        wheel.submit(2)
        wheel.update(false, true)
        assertEquals(NiuWheelOutcome.DISABLED, wheel.submit(2).outcome)
        wheel.update(true, true)
        wheel.submit(2)
        assertEquals(listOf(BarGesture.PLUS, BarGesture.MINUS), sent)
    }

    @Test fun mapZoomToggleRespectsDirectionAndBounds() {
        for (direction in NiuWheelDirection.entries) {
            for (inverted in listOf(false, true)) {
                assertEquals(1, direction.mapZoomStep(1, inverted, enabled = false))
                assertEquals(direction.zoomDelta(inverted), direction.mapZoomStep(0, inverted, enabled = true))
            }
        }
        assertEquals(2, NiuWheelDirection.ZOOM_IN.mapZoomStep(2, false, true))
        assertEquals(-2, NiuWheelDirection.ZOOM_OUT.mapZoomStep(-2, false, true))
    }

    @Test fun mediaKeysMatchOnlyDashboardOrSelectedDevice() {
        assertTrue(niuWheelDeviceMatches("NIU Link 9A43", "NIU Link+ 3A9A43"))
        assertTrue(niuWheelDeviceMatches("My dashboard", "My dashboard"))
        assertFalse(niuWheelDeviceMatches("NIU Link 0000", "NIU Link 9A43"))
        assertFalse(niuWheelDeviceMatches("Headphones", "NIU Link 9A43"))
        assertFalse(niuWheelDeviceMatches("", null))
    }

    @Test fun hidDownRepeatAndUpAreOneActionAndOtherKeysPassThrough() {
        val gate = NiuWheelMediaPress()
        var sent = 0
        val key = NiuWheelMediaKey.NEXT.code
        assertTrue(gate.handle(7, key, true, 0) { sent++; true })
        assertTrue(gate.handle(7, key, true, 1) { error("repeat") })
        assertFalse(gate.handle(9, key, false, 0) { error("unrelated release") })
        assertTrue(gate.handle(7, key, false, 0) { error("release") })
        assertFalse(gate.handle(7, key, true, 0) { false })
        assertFalse(gate.handle(7, key, false, 0) { error("unmapped release") })
        assertEquals(1, sent)
        assertTrue(gate.handle(7, key, true, 0) { true })
        gate.reset()
        assertFalse(gate.handle(7, key, false, 0) { error("stale release") })
    }

    @Test fun dashboardFramesValidateFieldLengthChecksumAndDirection() {
        val out = byteArrayOf(90, -91, 0, 8, 2, 67, 51, -78, 51, 52, -104, -106)
        val inside = out.copyOf().apply { this[9] = 53; this[10] = -103 }
        assertEquals(NiuWheelDirection.ZOOM_OUT, niuWheelNotification(out))
        assertEquals(NiuWheelDirection.ZOOM_IN, niuWheelNotification(inside))
        assertEquals(-1, niuWheelNotification(out)!!.zoomDelta(false))
        assertEquals(1, niuWheelNotification(inside)!!.zoomDelta(false))
        assertEquals(-1, niuWheelNotification(inside)!!.zoomDelta(true))
        for (i in out.indices) assertNull(niuWheelNotification(out.copyOf().apply { this[i]++ }))
        assertNull(niuWheelNotification(out.copyOf(11)))
        assertNull(niuWheelNotification(out + inside))
        assertNull(niuWheelNotification(out.copyOf().apply { this[9] = 54; this[10] = -102 }))
    }

    @Test fun liveRotationRequiresCurrentGrantAndDoesNotReplaceAdapter() {
        val sent = mutableListOf<BarGesture>()
        val integration = NiuWheelIntegration(true, false, sent::add)
        var current = true
        val grant = NiuLiveWheelSession { current }
        repeat(2) { integration.submit(2, grant) }
        current = false
        assertEquals(NiuWheelOutcome.NOT_READY, integration.submit(2, grant).outcome)
        assertEquals(NiuWheelOutcome.NOT_BOUND, integration.submit(2).outcome)
        assertEquals(listOf(BarGesture.PLUS, BarGesture.PLUS), sent)
    }

    private class Session(private var ready: Boolean = true) : NiuAuthorizedWheelSession {
        var stopped = false
        override fun isReady(): Boolean = ready
        override fun stop() { stopped = true }
    }

    @Test fun onlyRotationOneAndTwoMapToDirections() {
        assertEquals(NiuWheelDirection.ZOOM_OUT, NiuWheelDirection.fromDbAppCmd(1))
        assertEquals(NiuWheelDirection.ZOOM_IN, NiuWheelDirection.fromDbAppCmd(2))
        for (raw in listOf(0, 3, 4, 9, -1)) assertNull(NiuWheelDirection.fromDbAppCmd(raw))
    }

    @Test fun carLifeReadsTheCurrentMappingAndRespectsInversion() {
        val bindings = mutableMapOf(BarGesture.PLUS to HandlebarAction.BACK, BarGesture.MINUS to HandlebarAction.VOICE)
        val sent = mutableListOf<HandlebarAction>()
        fun controller(inverted: Boolean) = NiuWheelIntegration(true, inverted) { sent.add(bindings.getValue(it)) }
        val normal = controller(false)
        val reversed = controller(true)
        for (wheel in listOf(normal, reversed)) {
            wheel.bindSession(Session())
            wheel.submit(2)
            wheel.submit(1)
        }
        bindings[BarGesture.PLUS] = HandlebarAction.OK
        normal.submit(2)
        assertEquals(listOf(HandlebarAction.BACK, HandlebarAction.VOICE, HandlebarAction.VOICE,
            HandlebarAction.BACK, HandlebarAction.OK), sent)
    }

    @Test fun rejectedRotationsNeverSendCarLifeActions() {
        val disabled = NiuWheelIntegration(false, false) { error("disabled") }
        assertEquals(NiuWheelOutcome.DISABLED, disabled.submit(2, Session()).outcome)
        val wheel = NiuWheelIntegration(true, false) { error("invalid") }
        assertEquals(NiuWheelOutcome.NOT_BOUND, wheel.submit(2).outcome)
        assertEquals(NiuWheelOutcome.NOT_READY, wheel.submit(2, Session(false)).outcome)
        assertEquals(NiuWheelOutcome.IGNORED_COMMAND, wheel.submit(7, Session()).outcome)
        val session = Session()
        wheel.bindSession(session)
        wheel.stop()
        assertTrue(session.stopped)
        assertEquals(NiuWheelOutcome.NOT_BOUND, wheel.submit(1, session).outcome)
    }
}
