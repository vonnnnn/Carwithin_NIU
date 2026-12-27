package com.example.carwithin

import java.util.Calendar
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuBleNiuNavigationTest {
    private val key = "0123456789abcdef"

    @Test fun payloadMatchesCapturedOfficialLayout() {
        val prompt = NiuBleNiuNavigationPrompt(
            turnCode = 2,
            distanceMeters = 0x92,
            progressPercent = 0,
            remainDecametres = 0x8B,
            etaHour = 11,
            etaMinute = 13,
            roadName = "秋竹路",
        )
        val expected = NiuKqiCrypto.hexToBytes(
            "1000260002100029009210002500100027008b1000280b0d10002a" +
                "e7a78be7abb9e8b7af" + "00".repeat(28),
        )
        val payload = niuBleNiuNavigationPayload(prompt)
        assertEquals(64, payload.size)
        assertArrayEquals(expected, payload)
    }

    @Test fun payloadTruncatesRoadOnUtf8BoundaryAndZeroPads() {
        val prompt = NiuBleNiuNavigationPrompt(
            turnCode = 15,
            distanceMeters = 0xFFFF,
            progressPercent = 100,
            remainDecametres = 0xFFFF,
            etaHour = 23,
            etaMinute = 59,
            roadName = "一二三四五六七八九十十一",
        )
        val payload = niuBleNiuNavigationPayload(prompt)
        assertEquals(64, payload.size)
        // 11 Chinese characters = 33 bytes, so only the first 10 (30 bytes) fit in 32.
        val road = payload.copyOfRange(27, 59)
        assertEquals("一二三四五六七八九十", road.copyOfRange(0, 30).toString(Charsets.UTF_8))
        assertEquals(0.toByte(), road[30])
        assertEquals(0.toByte(), road[31])
        assertTrue(payload.copyOfRange(59, 64).all { it == 0.toByte() })
        assertEquals(listOf(0x10, 0x00, 0x25, 0x64), payload.copyOfRange(10, 14).map { it.toInt() and 0xFF })
    }

    @Test fun maneuversMapToInstrumentTurnCodes() {
        assertEquals(1, niuBleNavigationTurnCode(NiuManeuver.STRAIGHT))
        assertEquals(2, niuBleNavigationTurnCode(NiuManeuver.LEFT))
        assertEquals(3, niuBleNavigationTurnCode(NiuManeuver.RIGHT))
        assertEquals(8, niuBleNavigationTurnCode(NiuManeuver.UTURN))
        assertEquals(15, niuBleNavigationTurnCode(NiuManeuver.ARRIVE))
        assertEquals(1, niuBleNavigationTurnCode(null))
    }

    @Test fun v21FieldsAreSixValidFramesWithinMtu() {
        val prompt = NiuBleNiuNavigationPrompt(
            turnCode = 3,
            distanceMeters = 146,
            progressPercent = 50,
            remainDecametres = 75,
            etaHour = 12,
            etaMinute = 34,
            roadName = "文一西路",
        )
        val fields = niuBleNiuNavigationFields21(prompt, 32)
        assertEquals(6, fields.size)
        val frames = NiuBlePlayCompat.frames21(fields)
        assertEquals(6, frames.size)
        for (frame in frames) {
            assertEquals(0x5A, frame[0].toInt() and 0xFF)
            assertEquals(0xA5, frame[1].toInt() and 0xFF)
            assertEquals(0x96, frame[frame.lastIndex].toInt() and 0xFF)
            assertTrue(frame.size <= 517 - 3)
        }
        val maxRoad = niuBleNiuNavigationRoadBytesForMtu(23)
        assertEquals(10, maxRoad)
        val smallMtuFrames = NiuBlePlayCompat.frames21(
            niuBleNiuNavigationFields21(prompt, maxRoad),
        )
        assertTrue(smallMtuFrames.all { it.size <= 20 })
    }

    @Test fun v20FramesSplitIntoFourProtectedBlocks() {
        val payload = niuBleNiuNavigationPayload(
            NiuBleNiuNavigationPrompt(2, 300, 40, 120, 10, 20, "秋竹路"),
        )
        val channel = NiuWindPhotoChannel(
            NiuLiveConnectionContext("AA:BB:CC:DD:EE:FF", 7L, 20),
            517,
        ) { key }
        val frames = NiuBlePlayCompat.protectedFrames20(payload) { channel.protect(it) }
        assertNotNull(frames)
        frames!!
        assertEquals(4, frames.size)
        assertEquals(listOf("012203", "010202", "010201", "010200"), frames.map {
            NiuKqiCrypto.bytesToHex(it.copyOfRange(0, 3))
        })
        var sum = 0
        for (index in 0 until 19) sum = (sum + (frames[0][index].toInt() and 0xFF)) and 0xFF
        assertEquals(sum, frames[0][19].toInt() and 0xFF)
        val plain = frames.flatMap { frame ->
            NiuKqiCrypto.hexToBytes(
                NiuKqiCrypto.aesDecryptHex(
                    NiuKqiCrypto.bytesToHex(frame.copyOfRange(3, 19)),
                    key,
                ),
            ).toList()
        }.toByteArray()
        assertArrayEquals(payload, plain)
    }

    @Test fun instructionClassifierCoversOfficialTurnTypes() {
        assertEquals(NiuNavigationTurn.SLIGHT_LEFT, niuNavigationTurnForInstruction("靠左进入辅路"))
        assertEquals(NiuNavigationTurn.SLIGHT_RIGHT, niuNavigationTurnForInstruction("右前方转弯"))
        assertEquals(NiuNavigationTurn.LEFT_BACK, niuNavigationTurnForInstruction("向左后方行驶"))
        assertEquals(NiuNavigationTurn.RIGHT_BACK, niuNavigationTurnForInstruction("右后方转弯"))
        assertEquals(NiuNavigationTurn.WAYPOINT, niuNavigationTurnForInstruction("到达途经点"))
        assertEquals(NiuNavigationTurn.ENTER_ROUNDABOUT, niuNavigationTurnForInstruction("进入环岛"))
        assertEquals(NiuNavigationTurn.EXIT_ROUNDABOUT, niuNavigationTurnForInstruction("进入环岛，从第2出口驶出"))
        assertEquals(NiuNavigationTurn.SERVICE_AREA, niuNavigationTurnForInstruction("到达服务区"))
        assertEquals(NiuNavigationTurn.TOLLGATE, niuNavigationTurnForInstruction("到达收费站"))
        assertEquals(NiuNavigationTurn.TUNNEL, niuNavigationTurnForInstruction("进入隧道"))
        assertEquals(NiuNavigationTurn.CROSSWALK, niuNavigationTurnForInstruction("通过人行横道"))
        assertEquals(NiuNavigationTurn.CONTINUE_STRAIGHT, niuNavigationTurnForInstruction("继续直行"))
        assertEquals(NiuNavigationTurn.ROUNDABOUT_LEFT, niuNavigationTurnForInstruction("环岛左转"))
        assertEquals(NiuNavigationTurn.ROUNDABOUT_RIGHT, niuNavigationTurnForInstruction("环岛右转"))
        assertEquals(NiuNavigationTurn.ROUNDABOUT_STRAIGHT, niuNavigationTurnForInstruction("环岛直行"))
        assertEquals(NiuNavigationTurn.ROUNDABOUT_UTURN, niuNavigationTurnForInstruction("环岛掉头"))
        assertEquals(NiuNavigationTurn.ENTER_ROUNDABOUT_LEFT, niuNavigationTurnForInstruction("左侧进入环岛"))
        assertEquals(NiuNavigationTurn.EXIT_ROUNDABOUT_LEFT, niuNavigationTurnForInstruction("左侧驶出环岛"))
        assertEquals(NiuNavigationTurn.RIGHT_UTURN, niuNavigationTurnForInstruction("右转掉头"))
        assertEquals(NiuNavigationTurn.LEFT, niuNavigationTurnForInstruction("Turn left onto Main Street"))
        assertEquals(NiuNavigationTurn.RIGHT, niuNavigationTurnForInstruction("Turn right onto Left Fork Road"))
        assertEquals(NiuNavigationTurn.SLIGHT_LEFT, niuNavigationTurnForInstruction("Keep left"))
        assertEquals(NiuNavigationTurn.RIGHT, niuNavigationTurnForInstruction("右转进入终点道路"))
        assertEquals(NiuNavigationTurn.LEFT, niuNavigationTurnForInstruction("Turn left onto Destination Drive"))
        assertEquals(NiuNavigationTurn.ARRIVE, niuNavigationTurnForInstruction("目的地在左侧"))
        assertEquals(NiuNavigationTurn.ARRIVE, niuNavigationTurnForInstruction("You have arrived at your destination"))
        assertEquals(null, niuNavigationTurnForInstruction("沿长安街向东骑行"))
        val assembled = niuNavigationAssemble(
            NiuNavigationFamily.DB_PNG_V3,
            NiuNavigationInput(turnCode = 20, remainingMetres = 100),
            compact = true,
        )
        assertTrue(assembled is NiuNavigationAssembly.Success)
    }

    @Test fun promptUsesRichInstructionTurnCode() {
        val points = listOf(NiuGeoPoint(30.0, 120.0), NiuGeoPoint(30.0, 120.01))
        val route = NiuRoute(
            points = points,
            steps = listOf(NiuRouteStep("沿秋竹路骑行 200 米后靠左进入文一西路", 0.0, 900.0, "秋竹路")),
            label = "测试路线", mapLabel = "测试路线", attribution = "",
            vehicleMode = NiuRideVehicleMode.BICYCLE, durationSeconds = 60,
        )
        val state = NiuNavigationState(route = route, navigationActive = true)
        val stats = NiuRideStats(hasRecentFix = true, accuracyMeters = 5f, position = points.first())
        assertEquals(4, niuBleNiuNavigationPrompt(0L, state, stats)?.turnCode)
        // After all destination steps pass, official destination/arrival code is sent.
        val passed = state.copy(
            route = NiuRoute(
                points = points,
                steps = listOf(NiuRouteStep("到达目的地", 0.0, 10.0)),
                label = "测试路线", mapLabel = "测试路线", attribution = "",
                vehicleMode = NiuRideVehicleMode.BICYCLE, durationSeconds = 60,
            ),
        )
        val nearEnd = NiuRideStats(
            hasRecentFix = true, accuracyMeters = 5f,
            position = NiuGeoPoint(30.0, 120.0099),
        )
        assertEquals(15, niuBleNiuNavigationPrompt(0L, passed, nearEnd)?.turnCode)
    }

    @Test fun promptDerivesTurnDistanceProgressAndRoadFromLocalRoute() {
        val now = 1_800_000_000_000L
        val points = listOf(
            NiuGeoPoint(30.0, 120.0),
            NiuGeoPoint(30.0, 120.01),
        )
        val route = NiuRoute(
            points = points,
            steps = listOf(
                NiuRouteStep("沿秋竹路骑行 300 米后右转进入西湖大道", 0.0, 900.0, "秋竹路"),
            ),
            label = "测试路线",
            mapLabel = "测试路线",
            attribution = "",
            vehicleMode = NiuRideVehicleMode.BICYCLE,
            durationSeconds = 600,
            viaRoad = "秋竹路",
        )
        val deadline = now + 9 * 60_000L
        val state = NiuNavigationState(
            route = route,
            navigationActive = true,
            navigationEtaAnchor = NiuNavigationEtaAnchor(deadline, route.totalMeters),
            navigationProgress = NiuNavigationProgressState(lastDisplayedFraction = 0.25),
        )
        val stats = NiuRideStats(
            hasRecentFix = true,
            accuracyMeters = 5f,
            position = points.first(),
        )
        val prompt = niuBleNiuNavigationPrompt(now, state, stats)
        assertNotNull(prompt)
        prompt!!
        assertEquals(3, prompt.turnCode)
        assertEquals("秋竹路", prompt.roadName)
        assertEquals(25, prompt.progressPercent)
        assertTrue(prompt.distanceMeters in 800..900)
        val calendar = Calendar.getInstance().apply { timeInMillis = deadline }
        assertEquals(calendar.get(Calendar.HOUR_OF_DAY), prompt.etaHour)
        assertEquals(calendar.get(Calendar.MINUTE), prompt.etaMinute)
        val inactive = state.copy(navigationActive = false)
        assertEquals(null, niuBleNiuNavigationPrompt(now, inactive, stats))
    }
}
