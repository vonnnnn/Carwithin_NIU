package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuWheelTest {
    private val originalLocale = java.util.Locale.getDefault()

    @org.junit.After fun restoreWheelTestState() {
        java.util.Locale.setDefault(originalLocale)
        NiuWheelCapture.resetForTest()
    }

    private fun hexText(value: ByteArray): String =
        value.joinToString(" ") { String.format(java.util.Locale.ROOT, "%02X", it.toInt() and 0xFF) }

    private fun wheelBytes(hex: String): ByteArray =
        hex.trim().split(Regex("\\s+")).map { it.toInt(16).toByte() }.toByteArray()

    private fun nxtHyperClockwiseFrame(): ByteArray = wheelBytes(
        "01 22 00 7C E7 A9 55 AF 0F BE 37 B4 0F A3 40 0D 3C 81 B3 5A",
    )

    private fun nxtHyperCounterClockwiseFrame(): ByteArray = wheelBytes(
        "01 22 00 50 C2 7C 41 27 D3 A8 39 C0 C2 86 10 7D 8E 55 37 7C",
    )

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

    @Test fun bleWheelSettingsAndGestureDirectionStayIndependentFromWifi() {
        val defaults = NiuBleWheelSettings()
        assertTrue(defaults.wheelZoomEnabled)
        assertFalse(defaults.wheelInvert)
        assertEquals(HandlebarAction.NONE, defaults.wheelDoubleAction)
        assertEquals(NiuWheelMediaKey.NEXT, defaults.wheelDoubleKey)

        val prefs = MemoryPrefs()
        val empty = NiuBleWheelSettingsStore.load(prefs)
        assertEquals(HandlebarAction.NONE, empty.wheelDoubleAction)
        assertEquals(NiuWheelMediaKey.NEXT, empty.wheelDoubleKey)
        val saved = NiuBleWheelSettings(
            wheelZoomEnabled = true,
            wheelInvert = true,
            wheelDoubleAction = HandlebarAction.PREVIOUS_TRACK,
            wheelDoubleKey = NiuWheelMediaKey.PREVIOUS,
        )
        NiuBleWheelSettingsStore.save(prefs, saved)
        assertEquals(saved, NiuBleWheelSettingsStore.load(prefs))
        NiuBleWheelSettingsStore.save(prefs, saved.copy(wheelDoubleAction = HandlebarAction.NONE))
        val unmapped = NiuBleWheelSettingsStore.load(prefs)
        assertEquals(HandlebarAction.NONE, unmapped.wheelDoubleAction)
        assertEquals(NiuWheelMediaKey.PREVIOUS, unmapped.wheelDoubleKey)
        prefs.edit().putString("wheelDoubleAction", "OK").apply()
        val legacySelect = NiuBleWheelSettingsStore.load(prefs)
        assertEquals(HandlebarAction.NONE, legacySelect.wheelDoubleAction)
        assertEquals(NiuWheelMediaKey.PREVIOUS, legacySelect.wheelDoubleKey)
        prefs.edit().putString("wheelDoubleAction", "NEXT_TRACK").apply()
        assertEquals(HandlebarAction.NEXT_TRACK, NiuBleWheelSettingsStore.load(prefs).wheelDoubleAction)
        prefs.edit().putString("wheelDoubleAction", "UNKNOWN")
            .putString("wheelDoubleKey", "UNKNOWN").apply()
        val safe = NiuBleWheelSettingsStore.load(prefs)
        assertEquals(HandlebarAction.NONE, safe.wheelDoubleAction)
        assertEquals(NiuWheelMediaKey.NEXT, safe.wheelDoubleKey)

        assertEquals(BarGesture.PLUS, NiuWheelDirection.ZOOM_IN.carLifeGesture(inverted = false))
        assertEquals(BarGesture.MINUS, NiuWheelDirection.ZOOM_IN.carLifeGesture(inverted = true))
        assertEquals(BarGesture.MINUS, NiuWheelDirection.ZOOM_OUT.carLifeGesture(inverted = false))
        assertEquals(BarGesture.PLUS, NiuWheelDirection.ZOOM_OUT.carLifeGesture(inverted = true))
        assertEquals(2, NiuWheelDirection.ZOOM_IN.mapZoomStep(2, inverted = false, enabled = true))
        assertEquals(-2, NiuWheelDirection.ZOOM_OUT.mapZoomStep(-2, inverted = false, enabled = true))
        assertEquals(1, NiuWheelDirection.ZOOM_IN.mapZoomStep(1, inverted = true, enabled = false))
    }

    @Test fun doubleClickOnlyOffersPreviousNextAndUnassigned() {
        assertEquals(
            listOf(HandlebarAction.PREVIOUS_TRACK, HandlebarAction.NEXT_TRACK, HandlebarAction.NONE),
            NIU_WHEEL_DOUBLE_OUTPUT_OPTIONS,
        )
        assertEquals(listOf("上一曲", "下一曲", "不映射"), NIU_WHEEL_DOUBLE_OUTPUT_OPTIONS.map { it.title })
        assertEquals(HandlebarAction.PREVIOUS_TRACK, niuWheelDoubleOutput(HandlebarAction.PREVIOUS_TRACK))
        assertEquals(HandlebarAction.NEXT_TRACK, niuWheelDoubleOutput(HandlebarAction.NEXT_TRACK))
        for (action in HandlebarAction.entries) {
            if (action == HandlebarAction.PREVIOUS_TRACK || action == HandlebarAction.NEXT_TRACK) continue
            assertEquals(HandlebarAction.NONE, canonicalWheelDoubleAction(action))
            assertNull(niuWheelDoubleOutput(action))
        }
        assertEquals(HandlebarAction.NONE, parseWheelDoubleAction(null))
        assertEquals(HandlebarAction.NONE, parseWheelDoubleAction(""))
        assertEquals(HandlebarAction.NONE, parseWheelDoubleAction("OK"))
        assertEquals(HandlebarAction.NONE, parseWheelDoubleAction("BACK"))
        assertEquals(HandlebarAction.PREVIOUS_TRACK, parseWheelDoubleAction("PREVIOUS_TRACK"))
        assertEquals(HandlebarAction.NEXT_TRACK, parseWheelDoubleAction("NEXT_TRACK"))
    }

    @Test fun bleWheelDispatchHonorsOwnerModeInvertMapToggleAndStop() {
        val enabled = NiuBleWheelSettings()
        assertEquals(
            NiuBleWheelDispatch.Ignored,
            niuBleDispatchWheel(NiuWheelDirection.ZOOM_IN, enabled, sessionReady = false,
                mapActive = true, mapZoomEnabled = true, mapStep = 0, carLifeActive = true),
        )
        assertEquals(
            NiuBleWheelDispatch.Ignored,
            niuBleDispatchWheel(NiuWheelDirection.ZOOM_IN, enabled.copy(wheelZoomEnabled = false),
                sessionReady = true, mapActive = true, mapZoomEnabled = true, mapStep = 0, carLifeActive = true),
        )
        assertEquals(
            NiuBleWheelDispatch.MapZoom(1),
            niuBleDispatchWheel(NiuWheelDirection.ZOOM_IN, enabled, sessionReady = true,
                mapActive = true, mapZoomEnabled = true, mapStep = 0, carLifeActive = true),
        )
        assertEquals(
            NiuBleWheelDispatch.MapZoom(-1),
            niuBleDispatchWheel(NiuWheelDirection.ZOOM_IN, enabled.copy(wheelInvert = true), sessionReady = true,
                mapActive = true, mapZoomEnabled = true, mapStep = 0, carLifeActive = false),
        )
        assertEquals(
            NiuBleWheelDispatch.Ignored,
            niuBleDispatchWheel(NiuWheelDirection.ZOOM_IN, enabled, sessionReady = true,
                mapActive = true, mapZoomEnabled = false, mapStep = 0, carLifeActive = true),
        )
        // Map zoom bounds/off still return ignored without drifting.
        assertEquals(
            NiuBleWheelDispatch.Ignored,
            niuBleDispatchWheel(NiuWheelDirection.ZOOM_IN, enabled, sessionReady = true,
                mapActive = true, mapZoomEnabled = true, mapStep = 2, carLifeActive = false),
        )
        // Stopping map/CarLife owners falls back to ignored; no stale active owner.
        assertEquals(
            NiuBleWheelDispatch.Ignored,
            niuBleDispatchWheel(NiuWheelDirection.ZOOM_OUT, enabled, sessionReady = true,
                mapActive = false, mapZoomEnabled = true, mapStep = 0, carLifeActive = false),
        )
        assertEquals(
            NiuBleWheelDispatch.CarLife(BarGesture.MINUS),
            niuBleDispatchWheel(NiuWheelDirection.ZOOM_IN, enabled.copy(wheelInvert = true), sessionReady = true,
                mapActive = false, mapZoomEnabled = true, mapStep = 0, carLifeActive = true),
        )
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

    @Test fun nxtHyperCompatibilityFramesMatchOnlyExactFullPatterns() {
        val clockwise = nxtHyperClockwiseFrame()
        val counterClockwise = nxtHyperCounterClockwiseFrame()
        assertEquals(20, clockwise.size)
        assertEquals(20, counterClockwise.size)
        // Original 12-byte decoder remains first/unchanged and rejects compatibility frames.
        assertNull(niuWheelFrame(clockwise))
        assertNull(niuWheelFrame(counterClockwise))
        assertNull(niuWheelNotification(clockwise))
        assertEquals(
            NiuWheelFrame(NiuWheelField.NXT_HYPER_COMPAT, NiuWheelDirection.ZOOM_IN),
            niuWheelCompatibilityFrame(clockwise),
        )
        assertEquals(
            NiuWheelFrame(NiuWheelField.NXT_HYPER_COMPAT, NiuWheelDirection.ZOOM_OUT),
            niuWheelCompatibilityFrame(counterClockwise),
        )
        for (frame in listOf(clockwise, counterClockwise)) {
            for (index in frame.indices) {
                val damaged = frame.copyOf().apply { this[index] = (this[index].toInt() xor 1).toByte() }
                assertNull(niuWheelCompatibilityFrame(damaged))
            }
            // Even a recomputed-looking trailing byte can never turn a modified frame into a match.
            val recomputed = frame.copyOf().apply {
                this[9] = (this[9].toInt() xor 1).toByte()
                var sum = 0
                for (index in 0..18) sum += this[index].toInt() and 0xFF
                this[19] = sum.toByte()
            }
            assertNull(niuWheelCompatibilityFrame(recomputed))
            assertNull(niuWheelCompatibilityFrame(frame.copyOf(19)))
            assertNull(niuWheelCompatibilityFrame(frame.copyOf(3)))
            assertNull(niuWheelCompatibilityFrame(frame.copyOf(5)))
            assertNull(niuWheelCompatibilityFrame(frame + 0))
            assertNull(niuWheelCompatibilityFrame(frame + frame))
            for (length in 0 until 20) assertNull(niuWheelCompatibilityFrame(frame.copyOf(length)))
        }
        val sharedHeader = wheelBytes("01 22 00") + ByteArray(17)
        assertNull(niuWheelCompatibilityFrame(sharedHeader))
        assertNull(niuWheelCompatibilityFrame(wheelBytes("01 22 00")))
        assertNull(niuWheelCompatibilityFrame(byteArrayOf(90, -91, 0, 8, 2, 67, 51, -78, 51, 53, -103, -106)))
    }

    @Test fun nxtHyperCompatibilityDefaultsOnAndRequiresModelVersionAuthAndSwitches() {
        val model = InstrumentModel.NIU_NXT_HYPER
        val defaults = NiuSettings.defaultFor(model)
        assertTrue(defaults.wheelCompatibilityEnabled)
        val explicitOff = defaults.copy(wheelCompatibilityEnabled = false)
        assertTrue(niuWheelCompatibilityAllowed(model, defaults, 20, authorizedAuxiliary = true))
        assertTrue(niuWheelCompatibilityAllowed(model, defaults.copy(wheelInvert = true), 20,
            authorizedAuxiliary = true))
        assertFalse(niuWheelCompatibilityAllowed(InstrumentModel.NIU_NX_HYPER, defaults, 20,
            authorizedAuxiliary = true))
        assertFalse(niuWheelCompatibilityAllowed(model, explicitOff, 20, authorizedAuxiliary = true))
        assertFalse(niuWheelCompatibilityAllowed(model, defaults, 21, authorizedAuxiliary = true))
        assertFalse(niuWheelCompatibilityAllowed(model, defaults, null, authorizedAuxiliary = true))
        assertFalse(niuWheelCompatibilityAllowed(model, defaults, 20, authorizedAuxiliary = false))
        assertFalse(niuWheelCompatibilityAllowed(model, defaults.copy(wheelZoomEnabled = false), 20,
            authorizedAuxiliary = true))
        assertFalse(niuWheelCompatibilityAllowed(
            model, defaults.copy(connectionMode = NiuConnectionMode.PHONE_HOTSPOT), 20,
            authorizedAuxiliary = true,
        ))
        assertFalse(niuWheelCompatibilityAllowed(
            model, defaults.copy(connectionMode = NiuConnectionMode.DASHBOARD_WIFI, dashboardApRequested = true),
            20, authorizedAuxiliary = true,
        ))
        // Legacy JSON without the key takes the NXT Hyper default; explicit false still wins.
        val legacy = org.json.JSONObject(NiuSettingsCodec.encode(defaults)).apply {
            remove("wheelCompatibility")
        }.toString()
        assertTrue(NiuSettingsCodec.decode(legacy, defaults, model).wheelCompatibilityEnabled)
        val explicitOffJson = org.json.JSONObject(NiuSettingsCodec.encode(defaults)).apply {
            put("wheelCompatibility", false)
        }.toString()
        assertFalse(NiuSettingsCodec.decode(explicitOffJson, defaults, model).wheelCompatibilityEnabled)
        val other = InstrumentModel.NIU_NX_HYPER
        val otherDefaults = NiuSettings.defaultFor(other)
        assertFalse(otherDefaults.wheelCompatibilityEnabled)
        assertFalse(NiuSettingsCodec.decode(legacy, otherDefaults, other).wheelCompatibilityEnabled)
        val prefs = MemoryPrefs()
        assertTrue(NiuSettingsStore.load(prefs, model).wheelCompatibilityEnabled)
        NiuSettingsStore.save(prefs, model, defaults)
        assertTrue(NiuSettingsStore.load(prefs, model).wheelCompatibilityEnabled)
        NiuSettingsStore.save(prefs, model, explicitOff)
        assertFalse(NiuSettingsStore.load(prefs, model).wheelCompatibilityEnabled)
        assertFalse(NiuSettingsStore.load(prefs, other).wheelCompatibilityEnabled)
        assertFalse(defaults.copy().sanitizedFor(other).wheelCompatibilityEnabled)
        assertFalse(defaults.copy().sanitizedFor(InstrumentModel.NIU_OS_FIVE).wheelCompatibilityEnabled)
        assertTrue(defaults.withWheelControls(defaults).wheelCompatibilityEnabled)
        assertFalse(defaults.withWheelControls(explicitOff).wheelCompatibilityEnabled)
        assertTrue(NiuSettings.standardFor(model, defaults).wheelCompatibilityEnabled)
        assertFalse(NiuSettings.standardFor(model, explicitOff).wheelCompatibilityEnabled)
        assertFalse(NiuSettings.standardFor(other, defaults).wheelCompatibilityEnabled)
    }

    @Test fun nxtHyperCompatibilityReusesExistingRoutingInvertAndKeepsNormalWheelUnchanged() {
        val clockwise = requireNotNull(niuWheelCompatibilityFrame(nxtHyperClockwiseFrame()))
        val counterClockwise = requireNotNull(niuWheelCompatibilityFrame(nxtHyperCounterClockwiseFrame()))
        assertEquals(NiuWheelDirection.ZOOM_IN, clockwise.direction)
        assertEquals(NiuWheelDirection.ZOOM_OUT, counterClockwise.direction)
        val sent = mutableListOf<BarGesture>()
        val session = Session()
        val normal = NiuWheelIntegration(true, false) { sent.add(it) }
        normal.bindSession(session)
        repeat(10) { normal.submit(clockwise.direction.dbAppCmd) }
        repeat(10) { normal.submit(counterClockwise.direction.dbAppCmd) }
        assertEquals(List(10) { BarGesture.PLUS } + List(10) { BarGesture.MINUS }, sent)
        val invertedSent = mutableListOf<BarGesture>()
        val inverted = NiuWheelIntegration(true, true) { invertedSent.add(it) }
        inverted.bindSession(session)
        repeat(10) { inverted.submit(clockwise.direction.dbAppCmd) }
        repeat(10) { inverted.submit(counterClockwise.direction.dbAppCmd) }
        assertEquals(List(10) { BarGesture.MINUS } + List(10) { BarGesture.PLUS }, invertedSent)
        var step = -2
        repeat(10) { step = NiuWheelDirection.ZOOM_IN.mapZoomStep(step, inverted = false, enabled = true) }
        assertEquals(2, step)
        repeat(10) { step = NiuWheelDirection.ZOOM_OUT.mapZoomStep(step, inverted = false, enabled = true) }
        assertEquals(-2, step)
        assertEquals(-1, NiuWheelDirection.ZOOM_IN.mapZoomStep(0, inverted = true, enabled = true))
        assertEquals(1, NiuWheelDirection.ZOOM_OUT.mapZoomStep(0, inverted = true, enabled = true))
        // Ordinary/CAN 12-byte decoder and default (compat off) dispatch remain unchanged.
        val ordinaryOut = byteArrayOf(90, -91, 0, 8, 2, 67, 51, -78, 51, 52, -104, -106)
        val ordinaryIn = ordinaryOut.copyOf().apply { this[9] = 53; this[10] = -103 }
        assertEquals(NiuWheelDirection.ZOOM_OUT, niuWheelNotification(ordinaryOut))
        assertEquals(NiuWheelDirection.ZOOM_IN, niuWheelNotification(ordinaryIn))
        val ordinarySent = mutableListOf<BarGesture>()
        val ordinary = NiuWheelIntegration(true, false) { ordinarySent.add(it) }
        ordinary.bindSession(session)
        ordinary.submit(ordinaryOut[9].toInt() - 0x33)
        ordinary.submit(ordinaryIn[9].toInt() - 0x33)
        assertEquals(listOf(BarGesture.MINUS, BarGesture.PLUS), ordinarySent)
    }

    @Test fun nxtHyperCompatibilityCaptureCountsOnlyEligibleFramesAndKeepsRawExport() {
        java.util.Locale.setDefault(java.util.Locale.SIMPLIFIED_CHINESE)
        NiuWheelCapture.resetForTest()
        val clockwise = nxtHyperClockwiseFrame()
        val counterClockwise = nxtHyperCounterClockwiseFrame()
        val damaged = clockwise.copyOf().apply { this[4] = (this[4].toInt() xor 1).toByte() }
        NiuWheelCapture.start()
        NiuWheelCapture.record(clockwise, 20, false, "LISTENING", compatibilityEligible = false, at = 1000L)
        NiuWheelCapture.record(counterClockwise, 20, false, "LISTENING", compatibilityEligible = false, at = 1100L)
        var snap = NiuWheelCapture.snapshot()
        assertEquals(0, snap.zoomIn)
        assertEquals(0, snap.zoomOut)
        assertEquals(2, snap.unknown)
        assertFalse(snap.entries.any { it.contains("NXT Hyper v20 兼容帧") || it.contains("普通 U16") || it.contains("CAN U16") })
        NiuWheelCapture.record(clockwise, 20, false, "LISTENING", compatibilityEligible = true, at = 1200L)
        NiuWheelCapture.record(counterClockwise, 20, false, "LISTENING", compatibilityEligible = true, at = 1300L)
        NiuWheelCapture.record(damaged, 20, false, "LISTENING", compatibilityEligible = true, at = 1400L)
        snap = NiuWheelCapture.snapshot()
        assertEquals(1, snap.zoomIn)
        assertEquals(1, snap.zoomOut)
        assertEquals(3, snap.unknown)
        assertTrue(snap.entries.any { it.contains("NXT Hyper v20 兼容帧") && it.contains("值 2") })
        assertTrue(snap.entries.any { it.contains("NXT Hyper v20 兼容帧") && it.contains("值 1") })
        assertFalse(snap.entries.any { it.contains("HEX") || it.contains("普通 U16") || it.contains("CAN U16") })
        NiuWheelCapture.stop()
        val exported = NiuWheelCapture.exportText()
        val lines = exported.lines()
        assertTrue(lines.any { it.endsWith(" · HEX: ${hexText(clockwise)}") })
        assertTrue(lines.any { it.endsWith(" · HEX: ${hexText(counterClockwise)}") })
        assertEquals("EOF · 通知 5 条 · 原始字节 100 字节", lines.last())
        NiuWheelCapture.resetForTest()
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

    @Test fun ordinaryAndCanWheelFramesValidateStrictly() {
        val out = byteArrayOf(90, -91, 0, 8, 2, 67, 51, -78, 51, 52, -104, -106)
        val inside = out.copyOf().apply { this[9] = 53; this[10] = -103 }
        assertEquals(NiuWheelField.ORDINARY, niuWheelFrame(out)?.field)
        assertEquals(NiuWheelDirection.ZOOM_OUT, niuWheelNotification(out))
        assertEquals(NiuWheelDirection.ZOOM_IN, niuWheelNotification(inside))
        val canOut = byteArrayOf(90, -91, 0, 8, 2, 56, 51, 107, 51, 52, 70, -106)
        val canIn = canOut.copyOf().apply { this[9] = 53; this[10] = 71 }
        assertEquals(NiuWheelFrame(NiuWheelField.CAN, NiuWheelDirection.ZOOM_OUT), niuWheelFrame(canOut))
        assertEquals(NiuWheelFrame(NiuWheelField.CAN, NiuWheelDirection.ZOOM_IN), niuWheelFrame(canIn))
        assertEquals(-1, niuWheelNotification(canOut)!!.zoomDelta(false))
        assertEquals(1, niuWheelNotification(canIn)!!.zoomDelta(false))
        assertEquals(-1, niuWheelNotification(canIn)!!.zoomDelta(true))
        for (frame in listOf(out, inside, canOut, canIn)) {
            for (i in frame.indices) assertNull(niuWheelFrame(frame.copyOf().apply { this[i]++ }))
            assertNull(niuWheelFrame(frame.copyOf(frame.size - 1)))
            assertNull(niuWheelFrame(frame + 0))
            assertNull(niuWheelFrame(frame.copyOf().apply { this[9] = 54; this[10] = (this[10] + 1).toByte() }))
        }
        // Mismatched field prefix with another field's checksum must never decode.
        val mismatched = canOut.copyOf().apply { this[5] = 67; this[6] = 51; this[7] = -78; this[8] = 51 }
        assertNull(niuWheelFrame(mismatched))
    }

    @Test fun captureCountsRealFramesAndExportsFullHexWhileUiStaysRedacted() {
        java.util.Locale.setDefault(java.util.Locale.SIMPLIFIED_CHINESE)
        NiuWheelCapture.resetForTest()
        val ordinaryIn = byteArrayOf(90, -91, 0, 8, 2, 67, 51, -78, 51, 53, -103, -106)
        val canOut = byteArrayOf(90, -91, 0, 8, 2, 56, 51, 107, 51, 52, 70, -106)
        val secret = "SECRET-TOKEN-123".toByteArray()
        val candidate47 = byteArrayOf(0x5A, 0xA5.toByte(), 0, 8, 2) + ByteArray(40) + byteArrayOf(0x80.toByte(), 0xFF.toByte())
        val unknown50 = byteArrayOf(0x00, 0x80.toByte(), 0xFF.toByte()) + ByteArray(46) { 0xAA.toByte() } + byteArrayOf(0)
        assertEquals(47, candidate47.size)
        assertEquals(50, unknown50.size)
        val ordinaryHex = hexText(ordinaryIn)
        val canOutHex = hexText(canOut)
        val secretHex = hexText(secret)
        NiuWheelCapture.record(ordinaryIn, 20, false, "LISTENING", at = 1000L)
        assertEquals(0, NiuWheelCapture.snapshot().zoomIn)
        assertEquals(0, NiuWheelCapture.snapshot().entries.size)
        assertFalse(NiuWheelCapture.exportText().contains(" · HEX:"))
        NiuWheelCapture.updateStatus(false, "未连接", null, null)
        assertTrue(NiuWheelCapture.liveStatusText().contains("未连接"))
        NiuWheelCapture.start()
        assertEquals(0, NiuWheelCapture.snapshot().zoomIn + NiuWheelCapture.snapshot().zoomOut + NiuWheelCapture.snapshot().unknown)
        assertEquals(1, NiuWheelCapture.snapshot().entries.size)
        NiuWheelCapture.record(ordinaryIn, 20, false, "LISTENING", at = 1000L)
        NiuWheelCapture.record(canOut, 21, true, "LISTENING", at = 1100L)
        NiuWheelCapture.record(secret, 20, null, "LISTENING", at = 1200L)
        NiuWheelCapture.record(candidate47, 20, false, "LISTENING", at = 1300L)
        NiuWheelCapture.record(unknown50, 21, true, "LISTENING", at = 1400L)
        NiuWheelCapture.updateStatus(true, "监听中", 21, true, sourceId = 1)
        NiuWheelCapture.updateStatus(false, "未连接", null, null, sourceId = 2)
        assertTrue(NiuWheelCapture.liveStatusText().contains("已连接"))
        assertTrue(NiuWheelCapture.liveStatusText().contains("监听中"))
        val snap = NiuWheelCapture.snapshot()
        assertTrue(snap.capturing)
        assertEquals(1, snap.zoomIn)
        assertEquals(1, snap.zoomOut)
        assertEquals(3, snap.unknown)
        assertTrue(snap.entries.any { it.contains("开始抓取") })
        assertTrue(snap.entries.any { it.contains("普通 U16 10 00 7F") && it.contains("值 2") })
        assertTrue(snap.entries.any { it.contains("CAN U16 05 00 38") && it.contains("值 1") })
        assertTrue(snap.entries.any { it.contains("未知通知") })
        assertTrue(snap.entries.any { it.contains("监听中") && it.contains("v21") && it.contains("CAN") })
        assertFalse(snap.entries.any {
            it.contains("SECRET-TOKEN-123") || it.contains("HEX") || it.contains(secretHex) ||
                it.contains(ordinaryHex) || it.contains(canOutHex)
        })
        val ordinaryEntry = snap.entries.first { it.contains("普通 U16 10 00 7F") }
        NiuWheelCapture.updateStatus(false, "未连接", null, null, sourceId = 1)
        NiuWheelCapture.stop()
        val stoppedCount = NiuWheelCapture.snapshot().entries.size
        NiuWheelCapture.record(ordinaryIn, 20, false, "LISTENING", at = 1500L)
        assertFalse(NiuWheelCapture.snapshot().capturing)
        assertEquals(stoppedCount, NiuWheelCapture.snapshot().entries.size)
        val exported = NiuWheelCapture.exportText()
        assertTrue(exported.contains("导出包含本次手动抓取的全部通知及完整原始字节（HEX）"))
        assertTrue(exported.contains("开始抓取"))
        assertTrue(exported.contains("停止抓取"))
        assertTrue(exported.contains("连接状态：未连接"))
        assertTrue(exported.contains("放大 1"))
        assertTrue(exported.contains("缩小 1"))
        assertTrue(exported.contains("未知通知 3"))
        assertFalse(exported.contains("SECRET-TOKEN-123"))
        val lines = exported.lines()
        assertTrue(lines.any { it == "$ordinaryEntry · HEX: $ordinaryHex" })
        assertTrue(lines.any { it.endsWith(" · HEX: $ordinaryHex") })
        assertTrue(lines.any { it.endsWith(" · HEX: $canOutHex") })
        assertTrue(lines.any { it.endsWith(" · HEX: $secretHex") })
        assertTrue(lines.any { it.contains("长度 47 字节") && it.endsWith(" · HEX: ${hexText(candidate47)}") })
        assertTrue(lines.any { it.contains("长度 50 字节") && it.endsWith(" · HEX: ${hexText(unknown50)}") })
        assertTrue(exported.contains("00 80 FF") && exported.contains("AA AA"))
        val expectedBytes = ordinaryIn.size + canOut.size + secret.size + candidate47.size + unknown50.size
        assertEquals("EOF · 通知 5 条 · 原始字节 $expectedBytes 字节", lines.last())
        assertTrue(exported.contains("条目（完整会话导出）："))
        assertFalse(exported.contains("条目（最多"))
        NiuWheelCapture.resetForTest()
        val empty = NiuWheelCapture.exportText()
        assertTrue(empty.contains("已停止"))
        assertEquals("EOF · 通知 0 条 · 原始字节 0 字节", empty.lines().last())
        assertFalse(empty.contains(" · HEX:"))
        NiuWheelCapture.start()
        NiuWheelCapture.stop()
        val zero = NiuWheelCapture.exportText()
        assertTrue(zero.contains("放大 0") && zero.contains("缩小 0") && zero.contains("未知通知 0"))
        assertFalse(zero.contains(" · HEX:"))
        assertEquals("EOF · 通知 0 条 · 原始字节 0 字节", zero.lines().last())
        NiuWheelCapture.resetForTest()
        NiuWheelCapture.start()
        val mutable = byteArrayOf(0x11, 0x22)
        NiuWheelCapture.record(mutable, 20, false, "LISTENING", at = 1600L)
        mutable[0] = 0xFF.toByte()
        NiuWheelCapture.record(byteArrayOf(0x33, 0x44), 20, false, "LISTENING", at = 1700L)
        val live = NiuWheelCapture.exportText()
        assertTrue(live.contains("抓取中（截至点击导出的快照）"))
        assertTrue(live.contains(" · HEX: 11 22"))
        assertFalse(live.contains("FF 22"))
        assertEquals("EOF · 通知 2 条 · 原始字节 4 字节", live.lines().last())
        NiuWheelCapture.record(byteArrayOf(0x55, 0x66), 20, false, "LISTENING", at = 1800L)
        assertFalse(live.contains("55 66"))
        assertEquals("EOF · 通知 2 条 · 原始字节 4 字节", live.lines().last())
        NiuWheelCapture.stop()
        val stopped = NiuWheelCapture.exportText()
        assertTrue(stopped.contains("已停止"))
        assertTrue(stopped.contains(" · HEX: 55 66"))
        assertEquals("EOF · 通知 3 条 · 原始字节 6 字节", stopped.lines().last())
        NiuWheelCapture.resetForTest()
        NiuWheelCapture.start()
        for (index in 0 until 205) {
            NiuWheelCapture.record(byteArrayOf(index.toByte(), 0xA5.toByte()), 20, false, "LISTENING", at = 2000L + index)
        }
        NiuWheelCapture.stop()
        val bounded = NiuWheelCapture.snapshot()
        assertEquals(200, bounded.entries.size)
        assertEquals(205, bounded.unknown)
        assertEquals(0, bounded.zoomIn)
        assertEquals(0, bounded.zoomOut)
        assertFalse(bounded.entries.any { it.contains("HEX") })
        val boundedExport = NiuWheelCapture.exportText()
        val boundedLines = boundedExport.lines()
        val hexLines = boundedLines.filter { it.contains(" · HEX: ") }
        assertEquals(205, hexLines.size)
        assertTrue(hexLines.first().endsWith(" · HEX: 00 A5"))
        assertTrue(hexLines[102].endsWith(" · HEX: 66 A5"))
        assertTrue(hexLines.last().endsWith(" · HEX: CC A5"))
        for (index in 0 until 205) {
            assertTrue(hexLines[index].endsWith(" · HEX: " + hexText(byteArrayOf(index.toByte(), 0xA5.toByte()))))
        }
        assertEquals("EOF · 通知 205 条 · 原始字节 410 字节", boundedLines.last())
        assertTrue(boundedExport.contains("条目（完整会话导出）："))
        assertFalse(boundedExport.contains("条目（最多"))
        NiuWheelCapture.start()
        val restarted = NiuWheelCapture.exportText()
        assertFalse(restarted.contains("00 A5") || restarted.contains("CC A5"))
        assertTrue(restarted.contains("放大 0"))
        assertEquals("EOF · 通知 0 条 · 原始字节 0 字节", restarted.lines().last())
        NiuWheelCapture.resetForTest()
        val resetExport = NiuWheelCapture.exportText()
        assertFalse(resetExport.contains(" · HEX:") || resetExport.contains("CC A5"))
        assertEquals(0, NiuWheelCapture.snapshot().entries.size)
        assertEquals(0, NiuWheelCapture.snapshot().unknown)
        assertEquals("EOF · 通知 0 条 · 原始字节 0 字节", resetExport.lines().last())
    }

    @Test fun mediaKeyCaptureOnlyRecordsDuringManualCaptureAndKeepsBleTotals() {
        java.util.Locale.setDefault(java.util.Locale.SIMPLIFIED_CHINESE)
        NiuWheelCapture.resetForTest()
        val ordinaryIn = byteArrayOf(90, -91, 0, 8, 2, 67, 51, -78, 51, 53, -103, -106)
        NiuWheelCapture.recordMediaKey(NiuWheelMediaKey.NEXT.code, "下一曲", at = 900L)
        assertTrue(NiuWheelCapture.snapshot().entries.isEmpty())
        assertFalse(NiuWheelCapture.exportText().contains("系统媒体事件"))
        NiuWheelCapture.start()
        NiuWheelCapture.record(ordinaryIn, 20, false, "LISTENING", at = 1000L)
        NiuWheelCapture.recordMediaKey(NiuWheelMediaKey.NEXT.code, "下一曲", at = 1100L)
        NiuWheelCapture.recordMediaKey(NiuWheelMediaKey.PREVIOUS.code, at = 1200L)
        val snap = NiuWheelCapture.snapshot()
        assertEquals(1, snap.zoomIn)
        assertEquals(0, snap.zoomOut)
        assertEquals(0, snap.unknown)
        assertTrue(snap.entries.any {
            it.contains("系统媒体事件") && it.contains("下一曲") && it.contains("（87）") &&
                it.contains("已派发 → 下一曲")
        })
        assertTrue(snap.entries.any {
            it.contains("系统媒体事件") && it.contains("上一曲") && it.contains("（88）") &&
                it.contains("已忽略")
        })
        assertFalse(snap.entries.any { it.contains("HEX") })
        NiuWheelCapture.stop()
        val stoppedCount = NiuWheelCapture.snapshot().entries.size
        NiuWheelCapture.recordMediaKey(NiuWheelMediaKey.NEXT.code, "下一曲", at = 1300L)
        assertEquals(stoppedCount, NiuWheelCapture.snapshot().entries.size)
        val exported = NiuWheelCapture.exportText()
        val lines = exported.lines()
        assertTrue(lines.any {
            it.contains("系统媒体事件") && it.contains("下一曲") && it.contains("已派发 → 下一曲") &&
                !it.contains(" · HEX:")
        })
        assertTrue(lines.any {
            it.contains("系统媒体事件") && it.contains("上一曲") && it.contains("已忽略") &&
                !it.contains(" · HEX:")
        })
        assertTrue(lines.any { it.endsWith(" · HEX: " + hexText(ordinaryIn)) })
        assertTrue(exported.contains("系统实际交给本应用的媒体键事件（不证明物理双击）"))
        assertEquals("EOF · 通知 1 条 · 原始字节 12 字节", lines.last())
        NiuWheelCapture.resetForTest()
    }

    @Test fun mediaKeyCaptureLocalizesEnglishEventAndGuidance() {
        java.util.Locale.setDefault(java.util.Locale.US)
        NiuWheelCapture.resetForTest()
        NiuWheelCapture.start()
        NiuWheelCapture.recordMediaKey(NiuWheelMediaKey.NEXT.code, NiuLoc.tr("下一曲"), at = 1000L)
        NiuWheelCapture.stop()
        val exported = NiuWheelCapture.exportText()
        assertTrue(exported.contains("System media event · key Next Track (87) · Dispatched → Next Track"))
        assertTrue(exported.contains("system media-key events"))
        assertTrue(exported.contains("plus redacted media events without raw bytes"))
        NiuWheelCapture.resetForTest()
    }

    @Test fun auxiliaryLinkOnlyForPlainInstrumentWifiWithoutConflict() {
        fun eligible(
            mode: NiuConnectionMode? = NiuConnectionMode.DASHBOARD_WIFI,
            compat: Boolean = false,
            wheel: Boolean = true,
            preset: String? = "aa",
            vehicle: String? = "aa",
            other: Boolean = false,
            setup: Boolean = false,
            running: Boolean = true,
            independent: Boolean = false,
            test: Boolean = false,
        ) = niuWheelAuxiliaryEligible(
            usesNiu = true, outputRunning = running, connectionMode = mode,
            dashboardCompatibility = compat, wheelEnabled = wheel,
            selectedPresetDigest = preset, currentVehicleDigest = vehicle,
            otherBleSessionActive = other, setupBleActive = setup,
            independentNavigationActive = independent, testPattern = test,
        )
        assertTrue(eligible())
        assertTrue(eligible(running = false, independent = true))
        assertFalse(eligible(running = false))
        assertFalse(eligible(running = false, independent = true, test = true))
        assertFalse(eligible(mode = NiuConnectionMode.PHONE_HOTSPOT))
        assertFalse(eligible(mode = NiuConnectionMode.WIFI_DIRECT_P2P))
        assertFalse(eligible(mode = NiuConnectionMode.CONFIGURED_NETWORK))
        assertFalse(eligible(compat = true))
        assertFalse(eligible(wheel = false))
        assertFalse(eligible(preset = null))
        assertFalse(eligible(vehicle = null))
        assertFalse(eligible(preset = "aa", vehicle = "bb"))
        assertFalse(eligible(other = true))
        assertFalse(eligible(setup = true))
        assertFalse(eligible(running = false))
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

    private class MemoryPrefs : android.content.SharedPreferences {
        private val values = mutableMapOf<String, Any?>()
        override fun getAll(): MutableMap<String, *> = HashMap(values)
        override fun getString(key: String?, defValue: String?): String? =
            values[key] as? String ?: defValue
        override fun getStringSet(key: String?, defValues: MutableSet<String>?): MutableSet<String>? =
            defValues
        override fun getInt(key: String?, defValue: Int): Int =
            values[key] as? Int ?: defValue
        override fun getLong(key: String?, defValue: Long): Long =
            values[key] as? Long ?: defValue
        override fun getFloat(key: String?, defValue: Float): Float =
            values[key] as? Float ?: defValue
        override fun getBoolean(key: String?, defValue: Boolean): Boolean =
            values[key] as? Boolean ?: defValue
        override fun contains(key: String?): Boolean = values.containsKey(key)
        override fun edit(): android.content.SharedPreferences.Editor = object : android.content.SharedPreferences.Editor {
            private val pending = mutableMapOf<String, Any?>()
            private val removed = mutableSetOf<String>()
            override fun putString(key: String?, value: String?) =
                apply { key?.let { pending[it] = value; removed.remove(it) } }
            override fun putStringSet(key: String?, values: MutableSet<String>?) =
                apply { key?.let { pending[it] = values; removed.remove(it) } }
            override fun putInt(key: String?, value: Int) =
                apply { key?.let { pending[it] = value; removed.remove(it) } }
            override fun putLong(key: String?, value: Long) =
                apply { key?.let { pending[it] = value; removed.remove(it) } }
            override fun putFloat(key: String?, value: Float) =
                apply { key?.let { pending[it] = value; removed.remove(it) } }
            override fun putBoolean(key: String?, value: Boolean) =
                apply { key?.let { pending[it] = value; removed.remove(it) } }
            override fun remove(key: String?) = apply { key?.let { removed.add(it) } }
            override fun clear() = apply { values.clear() }
            override fun commit(): Boolean {
                removed.forEach { values.remove(it) }
                values.putAll(pending)
                return true
            }
            override fun apply() { commit() }
        }
        override fun registerOnSharedPreferenceChangeListener(
            listener: android.content.SharedPreferences.OnSharedPreferenceChangeListener?,
        ) = Unit
        override fun unregisterOnSharedPreferenceChangeListener(
            listener: android.content.SharedPreferences.OnSharedPreferenceChangeListener?,
        ) = Unit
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
