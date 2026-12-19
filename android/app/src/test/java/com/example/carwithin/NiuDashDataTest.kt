package com.example.carwithin

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuDashDataTest {
    private fun stats(
        tripMeters: Double,
        elapsedMs: Long,
        points: Int = 1,
        recent: Boolean = true,
        fixAgeMs: Long? = 0L,
    ) = NiuRideStats(
        tripMeters = tripMeters,
        elapsedMs = elapsedMs,
        hasRecentFix = recent,
        fixAgeMs = fixAgeMs,
        pointsTracked = points,
    )

    private fun fillWindow(window: NiuDashWindow, km: Int, whPerKm: Double = 20.0): NiuDashWindow {
        repeat(km) { assertTrue(window.add(1_000.0, whPerKm)) }
        return window
    }

    @Test fun rollingWindowDistributesLegsKeepsPartialAndRequires200Km() {
        val window = NiuDashWindow()
        assertFalse(window.add(500.0, 10.0))
        assertEquals(500.0, window.partialMeters, 1e-9)
        assertEquals(10.0, window.partialWh, 1e-9)
        assertTrue(window.add(500.0, 10.0))
        assertEquals(1, window.kmWh.size)
        assertEquals(20.0, window.kmWh.single(), 1e-9)
        assertEquals(0.0, window.partialMeters, 1e-9)
        assertNull(window.whPerKm())

        assertTrue(window.add(1_500.0, 30.0))
        assertEquals(2, window.kmWh.size)
        assertEquals(20.0, window.kmWh[1], 1e-9)
        assertEquals(500.0, window.partialMeters, 1e-9)
        assertEquals(10.0, window.partialWh, 1e-9)

        val full = NiuDashWindow()
        fillWindow(full, 199)
        assertNull(full.whPerKm())
        assertNull(niuDashLocalRangeKm(full.whPerKm(), 20.0, 50.0))
        fillWindow(full, 1)
        assertEquals(20.0, full.whPerKm()!!, 1e-9)

        // Bounded to the last 200 completed km; the oldest kilometre is evicted.
        assertTrue(full.add(1_000.0, 60.0))
        assertEquals(NIU_DASH_WINDOW_KM, full.kmWh.size)
        assertEquals(60.0, full.kmWh.last(), 1e-9)
        assertEquals((199 * 20.0 + 60.0) / 200.0, full.whPerKm()!!, 1e-9)
    }

    @Test fun regenerationSubtractsAndCompletedKilometresNeverGoNegative() {
        val partial = NiuDashWindow()
        assertFalse(partial.add(500.0, 20.0))
        assertTrue(partial.add(500.0, -5.0))
        assertEquals(15.0, partial.kmWh.single(), 1e-9)

        val regenKm = NiuDashWindow()
        assertTrue(regenKm.add(1_000.0, -10.0))
        assertEquals(0.0, regenKm.kmWh.single(), 1e-9)

        val negativePartial = NiuDashWindow()
        assertFalse(negativePartial.add(250.0, -3.0))
        assertEquals(-3.0, negativePartial.partialWh, 1e-9)
        assertTrue(negativePartial.add(750.0, 13.0))
        assertEquals(10.0, negativePartial.kmWh.single(), 1e-9)
    }

    @Test fun localRangeRoundsAndPreservesZeroOnlyWhenInputsAreValid() {
        assertEquals(50, niuDashLocalRangeKm(20.0, 20.0, 50.0))
        assertEquals(26, niuDashLocalRangeKm(20.0, 10.0, 51.2))
        assertEquals(0, niuDashLocalRangeKm(20.0, 0.0, 50.0))
        assertNull(niuDashLocalRangeKm(null, 20.0, 50.0))
        assertNull(niuDashLocalRangeKm(0.0, 20.0, 50.0))
        assertNull(niuDashLocalRangeKm(-1.0, 20.0, 50.0))
        assertNull(niuDashLocalRangeKm(20.0, null, 50.0))
        assertNull(niuDashLocalRangeKm(20.0, 20.0, null))
        assertNull(niuDashLocalRangeKm(20.0, 20.0, 0.0))
        assertNull(niuDashLocalRangeKm(20.0, -1.0, 50.0))
        assertNull(niuDashLocalRangeKm(Double.NaN, 20.0, 50.0))
    }

    @Test fun windowCodecPreservesPartialBoundAndRejectsInvalidInput() {
        val window = NiuDashWindow().also {
            it.add(1_250.0, 25.0)
            it.add(500.0, -2.5)
        }
        val decoded = decodeNiuDashWindow(encodeNiuDashWindow(window))
        assertEquals(window.kmWh, decoded.kmWh)
        assertEquals(window.partialMeters, decoded.partialMeters, 1e-9)
        assertEquals(window.partialWh, decoded.partialWh, 1e-9)
        assertTrue(decodeNiuDashWindow(null).kmWh.isEmpty())
        assertTrue(decodeNiuDashWindow("").kmWh.isEmpty())
        assertTrue(decodeNiuDashWindow("broken").kmWh.isEmpty())
        assertTrue(decodeNiuDashWindow("1000;0;10").kmWh.isEmpty())
        assertTrue(decodeNiuDashWindow("0;NaN;10").kmWh.isEmpty())

        val overlong = decodeNiuDashWindow("0;0;" + List(205) { "1" }.joinToString(","))
        assertEquals(NIU_DASH_WINDOW_KM, overlong.kmWh.size)
        val sanitized = decodeNiuDashWindow("0;0;-5,10")
        assertEquals(listOf(0.0, 10.0), sanitized.kmWh)
    }

    @Test fun stableBoardKeyHidesRawIdentifier() {
        val a = niuDashBoardKey("AA:BB:CC:DD:EE:FF")
        val b = niuDashBoardKey("AA:BB:CC:DD:EE:FF")
        val c = niuDashBoardKey("xiaoha/another-board")
        assertEquals(a, b)
        assertNotEquals(a, c)
        assertEquals(32, a.length)
        assertTrue(a.matches(Regex("[0-9a-f]{32}")))
        assertFalse(a.contains("AA"))
    }

    @Test fun energyTrackerIntegratesSignedPowerAndDeduplicatesReads() {
        val tracker = NiuDashEnergyTracker()
        val window = NiuDashWindow()
        tracker.selectBoard("board-a", window)
        assertFalse(tracker.sample(0, stats(0.0, 0L, points = 1), true, 360.0).changed)
        assertTrue(tracker.sample(1_000, stats(10.0, 1_000, points = 2), true, 360.0).changed)
        assertEquals(10.0, window.partialMeters, 1e-9)
        assertEquals(0.1, window.partialWh, 1e-9)

        // Duplicate preview/live reads at the same timestamp must not double count or reset.
        assertFalse(tracker.sample(1_000, stats(10.0, 1_000, points = 2), true, 360.0).changed)
        assertEquals(10.0, window.partialMeters, 1e-9)
        assertEquals(0.1, window.partialWh, 1e-9)

        val regenTracker = NiuDashEnergyTracker()
        val regenWindow = NiuDashWindow()
        regenTracker.selectBoard("board-a", regenWindow)
        assertFalse(regenTracker.sample(0, stats(0.0, 0L), true, -360.0).changed)
        assertTrue(regenTracker.sample(1_000, stats(10.0, 1_000, points = 2), true, -360.0).changed)
        assertEquals(10.0, regenWindow.partialMeters, 1e-9)
        assertEquals(-0.1, regenWindow.partialWh, 1e-9)
        assertTrue(regenTracker.sample(2_000, stats(20.0, 2_000, points = 3), true, 360.0).changed)
        assertEquals(20.0, regenWindow.partialMeters, 1e-9)
        assertEquals(-0.1, regenWindow.partialWh, 1e-9)
        assertTrue(regenTracker.sample(3_000, stats(30.0, 3_000, points = 4), true, 360.0).changed)
        assertEquals(30.0, regenWindow.partialMeters, 1e-9)
        assertEquals(0.0, regenWindow.partialWh, 1e-9)
    }

    @Test fun energyTrackerResetsAnchorsOnStaleFixGapTripResetAndJump() {
        val tracker = NiuDashEnergyTracker()
        val window = NiuDashWindow()
        tracker.selectBoard("board-a", window)
        assertFalse(tracker.sample(0, stats(0.0, 0L), true, 360.0).changed)

        // Stale fix resets the anchor; the next fresh sample is only a new baseline.
        assertFalse(tracker.sample(1_000, stats(100.0, 1_000, points = 2, recent = false), true, 360.0).changed)
        assertEquals(0.0, window.partialMeters, 1e-9)
        assertFalse(tracker.sample(2_000, stats(100.0, 2_000, points = 2), true, 360.0).changed)
        assertEquals(0.0, window.partialMeters, 1e-9)
        assertTrue(tracker.sample(3_000, stats(110.0, 3_000, points = 3), true, 360.0).changed)
        assertEquals(10.0, window.partialMeters, 1e-9)

        // Time gap resets without integrating the missed interval.
        assertFalse(tracker.sample(9_000, stats(150.0, 9_000, points = 4), true, 360.0).changed)
        assertEquals(10.0, window.partialMeters, 1e-9)
        assertTrue(tracker.sample(10_000, stats(160.0, 10_000, points = 5), true, 360.0).changed)
        assertEquals(20.0, window.partialMeters, 1e-9)

        // Trip reset resets baseline; displayed trip restarting at 0 adds no phantom leg.
        assertFalse(tracker.sample(11_000, stats(0.0, 0L, points = 1), true, 360.0).changed)
        assertEquals(20.0, window.partialMeters, 1e-9)
        assertTrue(tracker.sample(12_000, stats(5.0, 1_000, points = 2), true, 360.0).changed)
        assertEquals(25.0, window.partialMeters, 1e-9)
    }

    @Test fun energyTrackerPairsFrameEnergyWithNextValidatedGpsIncrement() {
        val tracker = NiuDashEnergyTracker()
        val window = NiuDashWindow()
        tracker.selectBoard("board-a", window)
        assertFalse(tracker.sample(0, stats(0.0, 0L, points = 1), true, 360.0).changed)
        assertFalse(tracker.sample(100, stats(0.0, 0L, points = 1), true, 360.0).changed)
        assertFalse(tracker.sample(200, stats(0.0, 0L, points = 1), true, 360.0).changed)
        assertTrue(tracker.sample(300, stats(10.0, 300, points = 2), true, 360.0).changed)
        assertEquals(10.0, window.partialMeters, 1e-9)
        assertEquals(0.03, window.partialWh, 1e-9)

        // Stationary energy older than maxGap must not be applied to the next moving leg.
        val stationary = NiuDashEnergyTracker()
        val stationaryWindow = NiuDashWindow()
        stationary.selectBoard("board-a", stationaryWindow)
        assertFalse(stationary.sample(0, stats(0.0, 0L, points = 1), true, 360.0).changed)
        for (second in 1..6) {
            assertFalse(
                stationary.sample(
                    second * 1_000L,
                    stats(0.0, second * 1_000L, points = 1 + second),
                    true,
                    360.0,
                ).changed,
            )
        }
        assertEquals(0.0, stationaryWindow.partialWh, 1e-9)
        assertTrue(stationary.sample(7_000, stats(10.0, 7_000, points = 8), true, 360.0).changed)
        assertEquals(10.0, stationaryWindow.partialMeters, 1e-9)
        assertEquals(0.1, stationaryWindow.partialWh, 1e-9)
    }

    @Test fun energyTracker60FrameRepeatedGpsSampleOf360WOneSecondIs0Point1Wh() {
        val tracker = NiuDashEnergyTracker()
        val window = NiuDashWindow()
        tracker.selectBoard("board-a", window)
        val repeated = stats(0.0, 0L, points = 1)
        for (frame in 0..60) {
            val nowMs = frame * 1_000L / 60L
            val current = if (frame == 60) stats(10.0, 1_000L, points = 2) else repeated
            val step = tracker.sample(nowMs, current, true, 360.0)
            if (frame == 60) assertTrue(step.changed) else assertFalse(step.changed)
        }
        assertEquals(10.0, window.partialMeters, 1e-9)
        assertEquals(0.1, window.partialWh, 1e-9)
    }

    @Test fun energyTrackerSeparatesBoardsAndResetsOnDisconnect() {
        val tracker = NiuDashEnergyTracker()
        val a = NiuDashWindow()
        val b = NiuDashWindow()
        tracker.selectBoard("board-a", a)
        assertFalse(tracker.sample(0, stats(0.0, 0L), true, 360.0).changed)
        assertTrue(tracker.sample(1_000, stats(10.0, 1_000, points = 2), true, 360.0).changed)
        assertEquals(10.0, a.partialMeters, 1e-9)

        tracker.selectBoard("board-b", b)
        assertEquals(0.0, b.partialMeters, 1e-9)
        assertFalse(tracker.sample(2_000, stats(10.0, 2_000, points = 2), true, 360.0).changed)
        assertTrue(tracker.sample(3_000, stats(20.0, 3_000, points = 3), true, 360.0).changed)
        assertEquals(10.0, b.partialMeters, 1e-9)
        assertEquals(10.0, a.partialMeters, 1e-9)

        // Disconnect/stale BMS resets anchors and never creates a phantom leg.
        assertFalse(tracker.sample(4_000, stats(40.0, 4_000, points = 4), false, null).changed)
        assertEquals(10.0, b.partialMeters, 1e-9)
        assertFalse(tracker.sample(5_000, stats(40.0, 5_000, points = 4), true, 360.0).changed)
        assertTrue(tracker.sample(6_000, stats(50.0, 6_000, points = 5), true, 360.0).changed)
        assertEquals(20.0, b.partialMeters, 1e-9)
        assertEquals(10.0, a.partialMeters, 1e-9)
    }

    private fun putLe(packet: ByteArray, offset: Int, value: Int) {
        packet[offset] = (value and 0xFF).toByte()
        packet[offset + 1] = ((value ushr 8) and 0xFF).toByte()
    }

    private fun jkIntegerPacket(
        version: Int,
        active: List<Int>,
        resistances: Map<Int, Int>,
    ): ByteArray {
        val packet = ByteArray(300)
        packet[0] = 0x55.toByte()
        packet[1] = 0xAA.toByte()
        packet[2] = 0xEB.toByte()
        packet[3] = 0x90.toByte()
        packet[4] = 2.toByte()
        val offset = if (version < 11) -32 else 0
        val mask = active.fold(0) { acc, index -> acc or (1 shl index) }
        val maskOffset = 70 + offset / 2
        putLe(packet, maskOffset, mask and 0xFFFF)
        putLe(packet, maskOffset + 2, (mask ushr 16) and 0xFFFF)
        active.forEach { index -> putLe(packet, 6 + index * 2, 3_300 + index * 10) }
        resistances.forEach { (index, raw) -> putLe(packet, 80 + index * 2, raw and 0xFFFF) }
        putLe(packet, 150 + offset, 50_000 and 0xFFFF)
        putLe(packet, 152 + offset, 50_000 ushr 16)
        packet[173 + offset] = 80.toByte()
        putLe(packet, 174 + offset, 20_000 and 0xFFFF)
        putLe(packet, 176 + offset, 0)
        putLe(packet, 178 + offset, 10_000 and 0xFFFF)
        putLe(packet, 180 + offset, 0)
        var sum = 0
        for (i in 0 until 299) sum = (sum + (packet[i].toInt() and 0xFF)) and 0xFF
        packet[299] = sum.toByte()
        return packet
    }

    @Test fun jkResistanceSpreadUsesOnlyActiveLittleEndianCellsAndSkipsUnavailable() {
        val packet = jkIntegerPacket(11, listOf(0, 1, 2, 3), mapOf(0 to 12, 1 to 25, 2 to 0, 3 to 0xFFFF))
        assertEquals(13.0, jk02CellResistanceSpreadMOhm(packet, listOf(0, 1, 2, 3))!!, 0.0)
        // Active validated subset only; unavailable/sentinel values are skipped.
        assertNull(jk02CellResistanceSpreadMOhm(packet, listOf(2, 3)))
        assertNull(jk02CellResistanceSpreadMOhm(packet, listOf(1, 2)))
        assertNull(jk02CellResistanceSpreadMOhm(packet, listOf(0)))
        assertNull(jk02CellResistanceSpreadMOhm(ByteArray(10), listOf(0, 1)))
        assertEquals(13.0, jk02CellResistanceSpreadMOhm(packet, listOf(0, 1, 3)) ?: 0.0, 0.0)
        val sparse = jkIntegerPacket(11, listOf(0, 1, 2, 3), mapOf(0 to 5, 1 to 0, 2 to 30, 3 to 0xFFFF))
        assertEquals(25.0, jk02CellResistanceSpreadMOhm(sparse, listOf(0, 1, 2, 3))!!, 0.0)
        val equal = jkIntegerPacket(11, listOf(0, 1), mapOf(0 to 12, 1 to 12))
        assertEquals(0.0, jk02CellResistanceSpreadMOhm(equal, listOf(0, 1))!!, 0.0)
    }

    @Test fun jkDecodeDerivesResistanceOnlyForJk0232sIntegerLayout() {
        val modern = jkIntegerPacket(11, listOf(0, 1), mapOf(0 to 12, 1 to 25))
        val decoded = ReadOnlyBms.JK.decode(modern, 11)!!
        assertEquals(80, decoded.percent)
        assertEquals(50.0, decoded.volts!!, 0.0)
        assertEquals(0.0, decoded.amps!!, 0.0)
        assertEquals(20.0, decoded.remaining!!, 0.0)
        assertEquals(10.0, decoded.capacity!!, 0.0)
        assertEquals(0.01, decoded.cellDelta!!, 1e-9)
        assertEquals(13.0, decoded.cellResistanceSpreadMOhm!!, 0.0)

        val older = jkIntegerPacket(10, listOf(0, 1), mapOf(0 to 12, 1 to 25))
        val olderDecoded = ReadOnlyBms.JK.decode(older, 10)!!
        assertNull(olderDecoded.cellResistanceSpreadMOhm)
        assertEquals(80, olderDecoded.percent)
        assertEquals(20.0, olderDecoded.remaining!!, 0.0)
    }

    private fun envelope(json: String): NiuKqiBatteryInfo? =
        NiuKqiCloud.parseBatteryInfoEnvelope(JSONObject(json))

    private fun antPacket(workState: Int, rawCurrent: Int): ByteArray {
        val packet = ByteArray(108)
        packet[0] = 0x7e.toByte()
        packet[1] = 0xa1.toByte()
        packet[2] = 0x11.toByte()
        packet[3] = 0.toByte()
        packet[4] = 0.toByte()
        packet[5] = 100.toByte()
        packet[7] = workState.toByte()
        packet[8] = 0.toByte()
        packet[9] = 1.toByte()
        putLe(packet, 34, 3_300)
        val core = 34 + 2 * (0 + 1)
        putLe(packet, core + 4, 5_000)
        putLe(packet, core + 6, rawCurrent and 0xFFFF)
        putLe(packet, core + 8, 80)
        var crc = 65535
        for (i in 1 until packet.size - 2) {
            crc = crc xor (packet[i].toInt() and 0xFF)
            repeat(8) {
                crc = if (crc and 1 == 0) crc ushr 1 else (crc ushr 1) xor 0xA001
            }
        }
        putLe(packet, packet.size - 2, crc and 0xFFFF)
        return packet
    }

    @Test fun antDecoderKeepsRawSignAndDashboardNormalizesAmpsByWorkState() {
        val chargingRaw = ReadOnlyBms.ANT.decode(antPacket(2, 120))!!
        assertEquals(12.0, chargingRaw.amps!!, 0.0)
        assertEquals("2", chargingRaw.details["工作状态码"])
        val dischargingRaw = ReadOnlyBms.ANT.decode(antPacket(4, -120))!!
        assertEquals(-12.0, dischargingRaw.amps!!, 0.0)
        assertEquals("4", dischargingRaw.details["工作状态码"])
        val state1 = ReadOnlyBms.ANT.decode(antPacket(1, 120))!!
        assertEquals(12.0, state1.amps!!, 0.0)

        // Dashboard-only normalization: state 2 charging negative, state 4 discharging positive.
        assertEquals(-12.0, niuDashNormalizeAmps(chargingRaw.amps, chargingRaw.details["工作状态码"])!!, 0.0)
        assertEquals(12.0, niuDashNormalizeAmps(dischargingRaw.amps, dischargingRaw.details["工作状态码"])!!, 0.0)
        assertEquals(-12.0, niuDashNormalizeAmps(-12.0, "2")!!, 0.0)
        assertEquals(12.0, niuDashNormalizeAmps(-12.0, "4")!!, 0.0)
        assertEquals(12.0, niuDashNormalizeAmps(12.0, "4")!!, 0.0)
        assertEquals(12.0, niuDashNormalizeAmps(state1.amps, state1.details["工作状态码"])!!, 0.0)
        assertEquals(-12.0, niuDashNormalizeAmps(-12.0, "0")!!, 0.0)
        assertEquals(0.0, niuDashNormalizeAmps(0.0, "2")!!, 0.0)
        assertNull(niuDashNormalizeAmps(null, "2"))
        assertNull(niuDashNormalizeAmps(Double.NaN, "4"))
    }

    @Test fun cloudParserUsesConnectedValidCompartmentsMinimumAndIgnoresCentreBattery() {
        assertEquals(
            NiuKqiBatteryInfo(68, 39),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":68}},"centreCtrlBattery":100,"estimatedMileage":39}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(72, 50),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80},"compartmentB":{"isConnected":true,"batteryCharging":72}},"centreCtrlBattery":"100","estimatedMileage":"50"}}"""),
        )
        // Disconnected or invalid A is skipped; connected valid B may be used.
        assertEquals(
            NiuKqiBatteryInfo(55, 12),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":false,"batteryCharging":90},"compartmentB":{"isConnected":true,"batteryCharging":55}},"estimatedMileage":12}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(61, 12),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":"bad"},"compartmentB":{"isConnected":true,"batteryCharging":"61"}},"estimatedMileage":12}}"""),
        )
        // centreCtrlBattery is never a fallback; a valid remaining field is still a partial success.
        assertEquals(
            NiuKqiBatteryInfo(null, 39),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":false,"batteryCharging":80}},"centreCtrlBattery":100,"estimatedMileage":39}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(null, 39),
            envelope("""{"status":0,"data":{"batteries":{},"centreCtrlBattery":"100","estimatedMileage":39}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(null, 39),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":101}},"estimatedMileage":39}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(null, 39),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":-1}},"estimatedMileage":39}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(null, 39),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"batteryCharging":80}},"estimatedMileage":39}}"""),
        )
        // estimatedMileage is parsed even when batteries are missing; SOC alone is also partial.
        assertEquals(
            NiuKqiBatteryInfo(null, 39),
            envelope("""{"status":0,"data":{"estimatedMileage":39}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(80, null),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80}}}}"""),
        )
        // Only both invalid/missing fields reject the response.
        assertNull(envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":false,"batteryCharging":80}}}}"""))
        assertNull(envelope("""{"status":0,"data":{"batteries":{}}}"""))
    }

    @Test fun cloudParserAcceptsDecimalFieldsRoundsHalfUpAndRejectsImplausibleRange() {
        assertEquals(
            NiuKqiBatteryInfo(73, 40),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":72.5}},"estimatedMileage":39.5}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(72, 20),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80.5},"compartmentB":{"isConnected":true,"batteryCharging":72.4}},"estimatedMileage":20}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(100, 0),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":99.5}},"estimatedMileage":0.4}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(68, 40),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":"67.5"}},"estimatedMileage":"39.5"}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(100, 9_999),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":100}},"estimatedMileage":9998.5}}"""),
        )
        // Out-of-bounds fields are rejected independently; the other valid field remains usable.
        assertEquals(
            NiuKqiBatteryInfo(null, 40),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":100.4}},"estimatedMileage":40}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(80, null),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80}},"estimatedMileage":9999.4}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(80, null),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80}},"estimatedMileage":9999.5}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(80, null),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80}},"estimatedMileage":10000}}"""),
        )
        assertNull(envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":100.4}},"estimatedMileage":10000}}"""))
    }

    @Test fun cloudBatteryInfoUrlUsesExistingRegionOnlyAndValidatesSn() {
        val domestic = NiuKqiCloudSession("test-session-token", NiuKqiRegion.DOMESTIC, "test-app")
        val overseas = NiuKqiCloudSession("test-session-token", NiuKqiRegion.OVERSEAS, "test-app")
        assertEquals(
            "https://app-api.niu.com/v3/motor_data/battery_info?sn=TEST1234",
            NiuKqiCloud.batteryInfoUrl(domestic, "TEST1234"),
        )
        assertEquals(
            "https://app-api-fk.niu.com/v3/motor_data/battery_info?sn=AB_12-34",
            NiuKqiCloud.batteryInfoUrl(overseas, "AB_12-34"),
        )
        assertNull(NiuKqiCloud.batteryInfoUrl(domestic, ""))
        assertNull(NiuKqiCloud.batteryInfoUrl(domestic, "bad sn"))
        assertNull(NiuKqiCloud.batteryInfoUrl(domestic, "../other"))
        val url = NiuKqiCloud.batteryInfoUrl(domestic, "TEST1234")!!
        assertFalse(url.contains("test-session-token"))
    }

    @Test fun cloudParserPreservesZeroAndRejectsMissingOrInvalidStatusAndFields() {
        assertEquals(
            NiuKqiBatteryInfo(0, 0),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":"0"}},"estimatedMileage":"0"}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(0, 0),
            envelope("""{"status":"0","data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":0}},"estimatedMileage":0}}"""),
        )
        // Zero is preserved per field, not replaced with null or a fallback.
        assertEquals(
            NiuKqiBatteryInfo(0, null),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":0}}}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(null, 0),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":false,"batteryCharging":80}},"estimatedMileage":0}}"""),
        )
        assertNull(envelope("""{"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80}},"estimatedMileage":39}}"""))
        assertNull(envelope("""{"status":1,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80}},"estimatedMileage":39}}"""))
        assertNull(envelope("""{"status":"bad","data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80}},"estimatedMileage":39}}"""))
        assertNull(envelope("""{"status":true,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80}},"estimatedMileage":39}}"""))
        assertNull(envelope("""{"status":null,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80}},"estimatedMileage":39}}"""))
        assertNull(envelope("""{"status":0,"data":""}"""))
        assertNull(envelope("""{"status":0,"data":null}"""))
        assertNull(envelope("""{"status":0,"data":{"batteries":{}}}"""))
        assertNull(envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":"NaN"}},"estimatedMileage":"NaN"}}"""))
        assertNull(envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":"Infinity"}},"estimatedMileage":"Infinity"}}"""))
        assertNull(envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":true}},"estimatedMileage":"abc"}}"""))
        // Malformed/missing estimatedMileage rejects only that field; valid SOC stays usable.
        assertEquals(
            NiuKqiBatteryInfo(80, null),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80}},"estimatedMileage":"abc"}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(80, null),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80}},"estimatedMileage":-1}}"""),
        )
        assertEquals(
            NiuKqiBatteryInfo(80, null),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":80}},"estimatedMileage":null}}"""),
        )
        // Malformed SOC rejects only that field; valid mileage stays usable.
        assertEquals(
            NiuKqiBatteryInfo(null, 39),
            envelope("""{"status":0,"data":{"batteries":{"compartmentA":{"isConnected":true,"batteryCharging":true}},"estimatedMileage":39}}"""),
        )
    }

    @Test fun cloudMissingMetricNoteOnlyReflectsRequestedFields() {
        val age = "云端更新于 5 秒前"
        val both = NiuKqiBatteryInfo(70, 40)
        val socOnly = NiuKqiBatteryInfo(70, null)
        val rangeOnly = NiuKqiBatteryInfo(null, 40)
        val neither = NiuKqiBatteryInfo()
        assertEquals(age, niuCloudNoteForSelection(age, both, true, true))
        assertEquals(age, niuCloudNoteForSelection(age, socOnly, true, false))
        assertEquals(NIU_CLOUD_MISSING_RANGE_NOTE, niuCloudNoteForSelection(age, socOnly, false, true))
        assertEquals(NIU_CLOUD_MISSING_RANGE_NOTE, niuCloudNoteForSelection(age, socOnly, true, true))
        assertEquals(NIU_CLOUD_MISSING_SOC_NOTE, niuCloudNoteForSelection(age, rangeOnly, true, false))
        assertEquals(NIU_CLOUD_MISSING_SOC_NOTE, niuCloudNoteForSelection(age, rangeOnly, true, true))
        assertEquals(age, niuCloudNoteForSelection(age, rangeOnly, false, true))
        assertEquals(age, niuCloudNoteForSelection(age, both, false, false))
        assertEquals(NIU_CLOUD_MISSING_BOTH_NOTE, niuCloudNoteForSelection(age, neither, true, true))
        assertEquals(NIU_CLOUD_MISSING_SOC_NOTE, niuCloudNoteForSelection(age, neither, true, false))
        assertEquals(NIU_CLOUD_MISSING_RANGE_NOTE, niuCloudNoteForSelection(age, neither, false, true))
        assertEquals(NIU_CLOUD_UNAVAILABLE_NOTE, niuCloudNoteForSelection(NIU_CLOUD_UNAVAILABLE_NOTE, null, true, true))
    }

    @Test fun dashValuesSelectSourcesByMaskAndCloudChoiceWithoutImplicitFallback() {
        val local = niuDashBuildValues(
            mask = 63,
            cloudSoc = false,
            cloudRange = false,
            bmsFresh = true,
            bmsSoc = 0,
            bmsAmps = 0.0,
            bmsResistanceMOhm = 0.0,
            bmsDeltaMV = 0.0,
            localWhKm = 20.0,
            localRangeKm = 50,
            cloud = NiuKqiBatteryInfo(77, 44),
            cloudNote = "ignored",
        )
        assertEquals(NiuDashValues(0, 50, 20.0, 0.0, 0.0, 0.0, bmsFresh = true, cloudNote = ""), local)

        val masterOff = local.copy(soc = null, rangeKm = null, whKm = null, amps = null,
            resistanceMOhm = null, deltaMV = null)
        assertEquals(
            masterOff,
            niuDashBuildValues(0, true, true, true, 80, 1.5, 9.0, 12.0, 20.0, 50,
                NiuKqiBatteryInfo(70, 40), NIU_CLOUD_LOGIN_NOTE),
        )

        val cloudSocFallbackForbidden = niuDashBuildValues(
            mask = NIU_DASH_MASK_SOC,
            cloudSoc = true,
            cloudRange = false,
            bmsFresh = true,
            bmsSoc = 80,
            bmsAmps = 1.0,
            bmsResistanceMOhm = 2.0,
            bmsDeltaMV = 3.0,
            localWhKm = 20.0,
            localRangeKm = 50,
            cloud = null,
            cloudNote = NIU_CLOUD_LOGIN_NOTE,
        )
        assertNull(cloudSocFallbackForbidden.soc)
        assertNull(cloudSocFallbackForbidden.rangeKm)
        assertNull(cloudSocFallbackForbidden.amps)
        assertEquals(NIU_CLOUD_LOGIN_NOTE, cloudSocFallbackForbidden.cloudNote)
        assertTrue(cloudSocFallbackForbidden.bmsFresh)

        val cloudRangeOnly = niuDashBuildValues(
            mask = NIU_DASH_MASK_SOC or NIU_DASH_MASK_RANGE,
            cloudSoc = false,
            cloudRange = true,
            bmsFresh = true,
            bmsSoc = 80,
            bmsAmps = null,
            bmsResistanceMOhm = null,
            bmsDeltaMV = null,
            localWhKm = 20.0,
            localRangeKm = 50,
            cloud = NiuKqiBatteryInfo(70, 40),
            cloudNote = "云端更新于 5 秒前",
        )
        assertEquals(80, cloudRangeOnly.soc)
        assertEquals(40, cloudRangeOnly.rangeKm)
        assertEquals("云端更新于 5 秒前", cloudRangeOnly.cloudNote)
        assertNull(cloudRangeOnly.whKm)
        assertNull(cloudRangeOnly.amps)

        val cloudRangeNoFallback = niuDashBuildValues(
            mask = NIU_DASH_MASK_RANGE,
            cloudSoc = false,
            cloudRange = true,
            bmsFresh = true,
            bmsSoc = 80,
            bmsAmps = null,
            bmsResistanceMOhm = null,
            bmsDeltaMV = null,
            localWhKm = 20.0,
            localRangeKm = 50,
            cloud = null,
            cloudNote = NIU_CLOUD_UNAVAILABLE_NOTE,
        )
        assertNull(cloudRangeNoFallback.rangeKm)
        assertEquals(NIU_CLOUD_UNAVAILABLE_NOTE, cloudRangeNoFallback.cloudNote)

        val partialCloud = niuDashBuildValues(
            mask = NIU_DASH_MASK_SOC or NIU_DASH_MASK_RANGE,
            cloudSoc = true,
            cloudRange = true,
            bmsFresh = true,
            bmsSoc = 80,
            bmsAmps = null,
            bmsResistanceMOhm = null,
            bmsDeltaMV = null,
            localWhKm = 20.0,
            localRangeKm = 50,
            cloud = NiuKqiBatteryInfo(70, null),
            cloudNote = NIU_CLOUD_MISSING_RANGE_NOTE,
        )
        assertEquals(70, partialCloud.soc)
        assertNull(partialCloud.rangeKm)
        assertEquals(NIU_CLOUD_MISSING_RANGE_NOTE, partialCloud.cloudNote)

        val staleLocal = niuDashBuildValues(
            mask = 63,
            cloudSoc = false,
            cloudRange = false,
            bmsFresh = false,
            bmsSoc = 80,
            bmsAmps = 1.0,
            bmsResistanceMOhm = 2.0,
            bmsDeltaMV = 3.0,
            localWhKm = 20.0,
            localRangeKm = 50,
            cloud = null,
            cloudNote = "",
        )
        assertEquals(NiuDashValues(), staleLocal)
    }

    @Test fun socFallbackPreservesValidZeroRejectsInvalidAndRespectsMask() {
        val slot = NiuDashSocSlot()
        assertEquals(0, slot.remember("board-a", 0))
        assertEquals(0, slot.last("board-a"))
        assertNull(slot.remember("board-a", 101))
        assertNull(slot.remember("board-a", -1))
        assertNull(slot.remember("board-a", null))
        assertEquals(0, slot.last("board-a"))
        assertEquals(100, slot.remember("board-a", 100))
        assertEquals(100, slot.last("board-a"))
        assertNull(slot.remember("", 50))
        assertNull(slot.remember(null, 50))
        assertNull(slot.last(null))

        assertEquals(NiuDashSocDisplay(0, false), niuDashResolveSoc(NIU_DASH_MASK_SOC, false, 0, null, 80))
        assertEquals(NiuDashSocDisplay(0, true), niuDashResolveSoc(NIU_DASH_MASK_SOC, false, null, null, 0))
        assertEquals(NiuDashSocDisplay(null, false), niuDashResolveSoc(0, false, 0, null, 80))
        assertEquals(NiuDashSocDisplay(null, false), niuDashResolveSoc(0, true, null, 67, 80))
        assertEquals(NiuDashSocDisplay(null, false), niuDashResolveSoc(NIU_DASH_MASK_SOC, false, null, null, null))
    }

    @Test fun socFallbackFlagsMissingSocDisconnectAndFreshResume() {
        // Fresh readings always win and are not marked historical.
        assertEquals(NiuDashSocDisplay(81, false), niuDashResolveSoc(NIU_DASH_MASK_SOC, false, 81, 67, 80))
        assertEquals(NiuDashSocDisplay(76, false), niuDashResolveSoc(NIU_DASH_MASK_SOC, false, 76, null, 80))
        // Missing SOC or disconnect uses only the selected source's last valid SOC historically.
        assertEquals(NiuDashSocDisplay(80, true), niuDashResolveSoc(NIU_DASH_MASK_SOC, false, null, 67, 80))
        assertEquals(NiuDashSocDisplay(80, true), niuDashResolveSoc(NIU_DASH_MASK_SOC, false, 101, 67, 80))
        // A valid reading stored before prefs init survives a disconnect as the slot's last value.
        val bmsSlot = NiuDashSocSlot()
        assertEquals(80, bmsSlot.remember("board-a", 80))
        assertEquals(NiuDashSocDisplay(80, true), niuDashResolveSoc(NIU_DASH_MASK_SOC, false, null, null, bmsSlot.last("board-a")))
        // Cloud missing SOC / failed or expired info null falls back to cloud's last valid SOC.
        assertEquals(NiuDashSocDisplay(67, true), niuDashResolveSoc(NIU_DASH_MASK_SOC, true, null, 67, 80))
        assertEquals(NiuDashSocDisplay(67, true), niuDashResolveSoc(NIU_DASH_MASK_SOC, true, 101, 67, 80))
        assertEquals(NiuDashSocDisplay(70, false), niuDashResolveSoc(NIU_DASH_MASK_SOC, true, 70, 67, 80))
        assertEquals(NiuDashSocDisplay(null, false), niuDashResolveSoc(NIU_DASH_MASK_SOC, true, null, null, 80))
    }

    @Test fun socFallbackIsolatesSourcesDevicesAndHashKeys() {
        val bms = NiuDashSocSlot()
        val cloud = NiuDashSocSlot()
        val boardA = niuDashBoardKey("AA:BB:CC:DD:EE:FF")
        val boardB = niuDashBoardKey("11:22:33:44:55:66")
        val cloudA = niuDashCloudKey("AA:BB:CC:DD:EE:FF")
        val cloudB = niuDashCloudKey("11:22:33:44:55:66")
        assertNotEquals(boardA, boardB)
        assertNotEquals(boardA, cloudA)
        assertNotEquals(cloudA, cloudB)
        assertEquals(32, cloudA.length)
        assertTrue(cloudA.matches(Regex("[0-9a-f]{32}")))
        assertFalse(cloudA.contains("AA"))

        bms.remember(boardA, 80)
        cloud.remember(cloudA, 67)
        assertEquals(80, bms.last(boardA))
        assertNull(bms.last(boardB))
        assertEquals(67, cloud.last(cloudA))
        assertNull(cloud.last(cloudB))
        assertNull(bms.last(cloudA))
        assertNull(cloud.last(boardA))

        // Source selection and device selection never mix last-known values.
        assertEquals(NiuDashSocDisplay(80, true), niuDashResolveSoc(NIU_DASH_MASK_SOC, false, null, 67, 80))
        assertEquals(NiuDashSocDisplay(67, true), niuDashResolveSoc(NIU_DASH_MASK_SOC, true, null, 67, 80))
        val disabledKey: String? = null
        assertNull(bms.last(disabledKey))
        cloud.clear()
        assertEquals(NiuDashSocDisplay(null, false), niuDashResolveSoc(NIU_DASH_MASK_SOC, true, null, cloud.last(cloudA), 80))
        assertEquals(80, bms.last(boardA))
    }

    @Test fun cloudSocGenerationInvalidatesOnBindMismatchAndInvalidateButNotNormalRefresh() {
        NiuDashCloud.invalidate()
        val session = NiuKqiCloudSession("test-session-token", NiuKqiRegion.DOMESTIC, "test-app")
        NiuDashCloud.bind(session, "TEST1234", "label")
        val first = NiuDashCloud.view(1_000, true, "label")
        val boundGeneration = first.generation
        assertNotNull(first.attempt)
        NiuDashCloud.finish(first.attempt!!, Result.success(NiuKqiBatteryInfo(70, 42)), 1_200)
        val ready = NiuDashCloud.view(2_000, true, "label")
        assertEquals(boundGeneration, ready.generation)
        assertEquals(NiuKqiBatteryInfo(70, 42), ready.info)

        val mismatch = NiuDashCloud.view(3_000, true, "different-label")
        assertNull(mismatch.info)
        assertTrue(mismatch.generation > ready.generation)

        NiuDashCloud.bind(session, "OTHER5678", "label")
        val rebound = NiuDashCloud.view(4_000, true, "label")
        assertTrue(rebound.generation > mismatch.generation)

        NiuDashCloud.invalidate()
        val invalidated = NiuDashCloud.view(5_000, true, "label")
        assertTrue(invalidated.generation > rebound.generation)
        assertNull(invalidated.info)
        assertEquals(NIU_CLOUD_LOGIN_NOTE, invalidated.note)
        NiuDashCloud.invalidate()
    }

    @Test fun cloudAgeNoteIsShortChineseAge() {
        assertEquals("云端更新于 0 秒前", niuCloudAgeNote(0))
        assertEquals("云端更新于 59 秒前", niuCloudAgeNote(59_999))
        assertEquals("云端更新于 1 分钟前", niuCloudAgeNote(60_000))
        assertEquals("云端更新于 3 分钟前", niuCloudAgeNote(NIU_CLOUD_MAX_AGE_MS))
    }

    @Test fun cloudSourceEffectiveMaskPreservesLocalBitsAndHidesBmsMetrics() {
        val masterOff = NiuDashOptions(mask = 0, cloudSoc = false, cloudRange = false)
        assertEquals(0, masterOff.effectiveMask)
        val cloudMasterOff = masterOff.copy(cloudSoc = true)
        assertEquals(3, cloudMasterOff.effectiveMask)
        assertEquals(0, cloudMasterOff.mask)
        assertTrue(niuDashCloudRequested(cloudMasterOff))
        assertTrue(niuDashCloudRequested(NiuDashOptions(mask = 0, cloudSoc = true, cloudRange = false)))
        assertTrue(niuDashCloudRequested(NiuDashOptions(mask = 0, cloudSoc = true, cloudRange = true)))

        // Range-only cloud keeps the stored local BMS mask and restores untouched when cloud SOC is toggled.
        val rangeCloud = NiuDashOptions(mask = 63, cloudSoc = false, cloudRange = true)
        assertEquals(63, rangeCloud.effectiveMask)
        assertTrue(niuDashCloudRequested(rangeCloud))
        assertEquals(0, NiuDashOptions(mask = 0, cloudSoc = false, cloudRange = true).effectiveMask)
        assertFalse(niuDashCloudRequested(NiuDashOptions(mask = 0, cloudSoc = false, cloudRange = true)))
        assertTrue(niuDashCloudRequested(NiuDashOptions(mask = 2, cloudSoc = false, cloudRange = true)))
        assertFalse(niuDashCloudRequested(NiuDashOptions(mask = 63, cloudSoc = false, cloudRange = false)))

        val localBits = NiuDashOptions(mask = 1 or 4 or 8, cloudSoc = false, cloudRange = false)
        val cloudOn = localBits.copy(cloudSoc = true)
        assertEquals(3, cloudOn.effectiveMask)
        assertEquals(13, cloudOn.mask)
        assertEquals(13, cloudOn.copy(cloudSoc = false).effectiveMask)
        assertEquals(0, cloudOn.copy(cloudSoc = false, mask = 0).effectiveMask)
        // Persisted sanitize keeps original bits; effective mask is computed only at read time.
        val sanitizedCloud = niuDashSanitize(NiuDashOptions(mask = 64 or 5 or 8, cloudSoc = true))
        assertEquals(13, sanitizedCloud.mask)
        assertEquals(3, sanitizedCloud.effectiveMask)
        assertEquals(13, sanitizedCloud.copy(cloudSoc = false).effectiveMask)

        val cloud = niuDashBuildValues(
            mask = cloudOn.effectiveMask,
            cloudSoc = true,
            cloudRange = true,
            bmsFresh = true,
            bmsSoc = 80,
            bmsAmps = 4.5,
            bmsResistanceMOhm = 12.0,
            bmsDeltaMV = 35.0,
            localWhKm = 20.0,
            localRangeKm = 50,
            cloud = NiuKqiBatteryInfo(67, 42),
            cloudNote = "云端更新于 5 秒前",
        )
        assertEquals(67, cloud.soc)
        assertEquals(42, cloud.rangeKm)
        assertNull(cloud.whKm)
        assertNull(cloud.amps)
        assertNull(cloud.resistanceMOhm)
        assertNull(cloud.deltaMV)
        assertEquals("云端更新于 5 秒前", cloud.cloudNote)

        // Cloud SOC with real-time range (master previously off) shows only cloud SOC + local range.
        val cloudLocalRange = niuDashBuildValues(
            mask = cloudMasterOff.effectiveMask,
            cloudSoc = true,
            cloudRange = false,
            bmsFresh = true,
            bmsSoc = 80,
            bmsAmps = 4.5,
            bmsResistanceMOhm = 12.0,
            bmsDeltaMV = 35.0,
            localWhKm = 20.0,
            localRangeKm = 50,
            cloud = NiuKqiBatteryInfo(67, 42),
            cloudNote = "云端更新于 5 秒前",
        )
        assertEquals(67, cloudLocalRange.soc)
        assertEquals(50, cloudLocalRange.rangeKm)
        assertNull(cloudLocalRange.whKm)
        assertNull(cloudLocalRange.amps)
        assertNull(cloudLocalRange.resistanceMOhm)
        assertNull(cloudLocalRange.deltaMV)

        // Range-only cloud selection must not disable local BMS fields.
        val rangeOnly = niuDashBuildValues(
            mask = rangeCloud.effectiveMask,
            cloudSoc = false,
            cloudRange = true,
            bmsFresh = true,
            bmsSoc = 80,
            bmsAmps = 4.5,
            bmsResistanceMOhm = 12.0,
            bmsDeltaMV = 35.0,
            localWhKm = 20.0,
            localRangeKm = 50,
            cloud = NiuKqiBatteryInfo(67, 42),
            cloudNote = "云端更新于 5 秒前",
        )
        assertEquals(80, rangeOnly.soc)
        assertEquals(42, rangeOnly.rangeKm)
        assertEquals(20.0, rangeOnly.whKm!!, 0.0)
        assertEquals(4.5, rangeOnly.amps!!, 0.0)
        assertEquals(12.0, rangeOnly.resistanceMOhm!!, 0.0)
        assertEquals(35.0, rangeOnly.deltaMV!!, 0.0)
    }

    @Test fun cloudCacheRequiresBindSingleflightsThrottlesAndDiscardsStaleResults() {
        NiuDashCloud.invalidate()
        val invisible = NiuDashCloud.view(1_000, false, "label")
        assertEquals("", invisible.note)
        assertNull(invisible.info)
        assertNull(invisible.attempt)
        val login = NiuDashCloud.view(1_000, true, "label")
        assertEquals(NIU_CLOUD_LOGIN_NOTE, login.note)
        assertNull(login.attempt)

        val session = NiuKqiCloudSession("test-session-token", NiuKqiRegion.DOMESTIC, "test-app")
        NiuDashCloud.bind(session, "TEST1234", "label")
        val first = NiuDashCloud.view(1_000, true, "label")
        assertNotNull(first.attempt)
        assertNull(first.info)
        assertEquals(NIU_CLOUD_LOADING_NOTE, first.note)
        val duplicate = NiuDashCloud.view(1_100, true, "label")
        assertNull(duplicate.attempt)

        NiuDashCloud.finish(first.attempt!!, Result.success(NiuKqiBatteryInfo(70, 42)), 1_200)
        val ready = NiuDashCloud.view(3_200, true, "label")
        assertEquals(NiuKqiBatteryInfo(70, 42), ready.info)
        assertEquals("云端更新于 2 秒前", ready.note)
        assertNull(ready.attempt)

        val refresh = NiuDashCloud.view(61_000, true, "label")
        assertNotNull(refresh.attempt)
        assertEquals(70, refresh.info?.soc)
        assertEquals("云端更新于 59 秒前", refresh.note)
        NiuDashCloud.finish(refresh.attempt!!, Result.failure<NiuKqiBatteryInfo>(NiuKqiCloudError("failure")), 62_000)
        val failed = NiuDashCloud.view(70_000, true, "label")
        assertNull(failed.info)
        assertEquals(NIU_CLOUD_UNAVAILABLE_NOTE, failed.note)
        assertNull(failed.attempt)

        val retry = NiuDashCloud.view(121_000, true, "label")
        assertNotNull(retry.attempt)
        assertNull(retry.info)
        // Vehicle/session change must discard the in-flight old result and fetch for the new binding.
        NiuDashCloud.bind(session, "OTHER5678", "label")
        NiuDashCloud.finish(retry.attempt!!, Result.success(NiuKqiBatteryInfo(99, 99)), 122_000)
        val afterChange = NiuDashCloud.view(123_000, true, "label")
        assertNull(afterChange.info)
        assertNotNull(afterChange.attempt)
        assertEquals(NIU_CLOUD_LOADING_NOTE, afterChange.note)
        NiuDashCloud.finish(afterChange.attempt!!, Result.failure<NiuKqiBatteryInfo>(NiuKqiCloudError("failure")), 123_500)

        // A credential label mismatch invalidates instead of returning cached data.
        val mismatch = NiuDashCloud.view(124_000, true, "different-vehicle")
        assertNull(mismatch.info)
        assertEquals(NIU_CLOUD_LOGIN_NOTE, mismatch.note)
        val afterMismatch = NiuDashCloud.view(125_000, true, "label")
        assertEquals(NIU_CLOUD_LOGIN_NOTE, afterMismatch.note)
        assertNull(afterMismatch.attempt)

        NiuDashCloud.invalidate()
        val afterInvalidate = NiuDashCloud.view(126_000, true, "label")
        assertNull(afterInvalidate.info)
        assertEquals(NIU_CLOUD_LOGIN_NOTE, afterInvalidate.note)
    }

    @Test fun cloudExplicitRefreshBypassesAutomaticIntervalDebouncesAndCoalesces() {
        NiuDashCloud.invalidate()
        val session = NiuKqiCloudSession("test-session-token", NiuKqiRegion.DOMESTIC, "test-app")
        NiuDashCloud.bind(session, "TEST1234", "label")
        val first = NiuDashCloud.view(1_000, true, "label")
        assertNotNull(first.attempt)
        NiuDashCloud.finish(first.attempt!!, Result.success(NiuKqiBatteryInfo(70, 42)), 1_200)
        // Automatic interval still holds.
        val auto = NiuDashCloud.view(2_000, true, "label")
        assertNull(auto.attempt)
        assertEquals("云端更新于 0 秒前", auto.note)
        // Explicit refresh bypasses the automatic interval immediately.
        val explicit = NiuDashCloud.view(2_100, true, "label", refresh = true)
        val refreshAttempt = explicit.attempt
        assertNotNull(refreshAttempt)
        // Rapid re-tap while in flight coalesces into the same request.
        val inFlight = NiuDashCloud.view(2_200, true, "label", refresh = true)
        assertNull(inFlight.attempt)
        NiuDashCloud.finish(refreshAttempt!!, Result.failure(NiuKqiCloudError("failure")), 2_300)
        // Rapid tap after failure is bounded by the explicit debounce.
        val debounced = NiuDashCloud.view(2_400, true, "label", refresh = true)
        assertNull(debounced.attempt)
        assertEquals(NIU_CLOUD_UNAVAILABLE_NOTE, debounced.note)
        // After debounce, another explicit refresh is allowed without waiting for the automatic interval.
        val retried = NiuDashCloud.view(2_100 + NiuDashCloud.EXPLICIT_REFRESH_DEBOUNCE_MS, true, "label", refresh = true)
        assertNotNull(retried.attempt)
        NiuDashCloud.finish(retried.attempt!!, Result.success(NiuKqiBatteryInfo(66, 39)), 3_000)
        // Vehicle/session change invalidates old in-flight and can fetch immediately.
        val hold = NiuDashCloud.view(70_000, true, "label", refresh = true)
        assertNotNull(hold.attempt)
        NiuDashCloud.bind(session, "NEW5678", "label")
        val rebound = NiuDashCloud.view(70_100, true, "label", refresh = true)
        assertNotNull(rebound.attempt)
        NiuDashCloud.finish(hold.attempt!!, Result.success(NiuKqiBatteryInfo(11, 11)), 70_200)
        NiuDashCloud.finish(rebound.attempt!!, Result.success(NiuKqiBatteryInfo(88, 55)), 70_300)
        val latest = NiuDashCloud.view(70_400, true, "label")
        assertEquals(88, latest.info?.soc)
        assertEquals(55, latest.info?.rangeKm)
        // No valid in-memory account: persisted BLE credentials alone are not cloud login.
        NiuDashCloud.invalidate()
        val login = NiuDashCloud.view(80_000, true, "saved-ble-label", refresh = true)
        assertNull(login.info)
        assertNull(login.attempt)
        assertTrue(login.note.contains("登录") && login.note.contains("选择车辆"))
    }

    @Test fun cloudAutomaticRefreshUses30SecondInterval() {
        NiuDashCloud.invalidate()
        val session = NiuKqiCloudSession("test-session-token", NiuKqiRegion.DOMESTIC, "test-app")
        NiuDashCloud.bind(session, "TEST1234", "label")
        val first = NiuDashCloud.view(1_000, true, "label")
        assertNotNull(first.attempt)
        NiuDashCloud.finish(first.attempt!!, Result.success(NiuKqiBatteryInfo(70, 42)), 1_200)

        val beforeDue = NiuDashCloud.view(30_999, true, "label")
        assertNull(beforeDue.attempt)
        assertEquals(NiuKqiBatteryInfo(70, 42), beforeDue.info)

        val due = NiuDashCloud.view(31_000, true, "label")
        assertNotNull(due.attempt)
        assertEquals(NiuKqiBatteryInfo(70, 42), due.info)
        NiuDashCloud.finish(due.attempt!!, Result.success(NiuKqiBatteryInfo(71, 43)), 31_100)
        NiuDashCloud.invalidate()
    }

    @Test fun cloudCacheAgesOutAfterThreeMinutes() {
        NiuDashCloud.invalidate()
        val session = NiuKqiCloudSession("test-session-token", NiuKqiRegion.DOMESTIC, "test-app")
        NiuDashCloud.bind(session, "TEST1234", "label")
        val attempt = NiuDashCloud.view(1_000, true, "label").attempt
        assertNotNull(attempt)
        NiuDashCloud.finish(attempt!!, Result.success(NiuKqiBatteryInfo(50, 30)), 1_100)

        val boundary = NiuDashCloud.view(1_100 + NIU_CLOUD_MAX_AGE_MS, true, "label")
        assertEquals(NiuKqiBatteryInfo(50, 30), boundary.info)
        assertEquals("云端更新于 3 分钟前", boundary.note)
        assertNotNull(boundary.attempt)
        NiuDashCloud.finish(boundary.attempt!!, Result.failure<NiuKqiBatteryInfo>(NiuKqiCloudError("failure")), 1_100 + NIU_CLOUD_MAX_AGE_MS)

        val expired = NiuDashCloud.view(1_100 + NIU_CLOUD_MAX_AGE_MS + 1, true, "label")
        assertNull(expired.info)
        NiuDashCloud.invalidate()
    }
}
