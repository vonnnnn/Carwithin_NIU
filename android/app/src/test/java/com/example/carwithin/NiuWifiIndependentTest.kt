package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuWifiIndependentTest {
    @Test fun bleOffersOnlyCarLifeAndIndependentMapAndDefaultsToInstrumentDot() {
        assertEquals(listOf(NiuWifiSourceMode.CARLIFE, NiuWifiSourceMode.NAVIGATION), niuSourceModes(true))
        assertEquals(NiuWifiSourceMode.entries, niuSourceModes(false))
        assertTrue(NiuNavigationState().useBleWhiteDot)
    }

    @Test fun rotationSwapsCaptureDimensionsWithoutChangingAspect() {
        val portrait = niuCaptureSize(1080, 2400)
        assertEquals(576 to 1280, portrait)
        assertEquals(portrait.second to portrait.first, niuCaptureSize(2400, 1080))
        assertEquals(800 to 336, niuCaptureSize(800, 336))
    }

    @Test fun rotationDetectsNestedBlackBordersButPreservesNormalScreenContent() {
        for ((width, height) in listOf(576 to 1280, 1280 to 576)) {
            fun centered(w: Int, h: Int) = niuTinyCapture(width, height) { x, y ->
                if (kotlin.math.abs(x - width / 2) < w / 2 && kotlin.math.abs(y - height / 2) < h / 2)
                    0xff4070ff.toInt() else 0xff000000.toInt()
            }
            assertTrue(centered(width / 5, height / 5))
            assertTrue(centered(width / 12, height / 4))
            assertFalse(centered(0, 0))
            assertFalse(centered(width, height))
            assertFalse(centered(width, height / 5))
            assertFalse(centered(width / 5, height))
        }
    }

    @Test fun rotationKeepsNxProViewportAtFullAspect() {
        for ((width, height) in listOf(1280 to 576, 576 to 1280, 1280 to 576, 576 to 1280)) {
            val rect = niuFitRect(width, height, 800, 336)
            assertEquals(336f, rect[3] - rect[1], .01f)
            assertEquals(336f * width / height, rect[2] - rect[0], .01f)
            assertEquals(800f, rect[0] + rect[2], .01f)
        }
    }

    @Test fun rotationIgnoresRetiredCallbacksAndRollsBackFailedSurfaceSwap() {
        val retired = mutableListOf<Any>()
        val readers = NiuCaptureReaders<Any> { retired.add(it) }
        val portrait = Any()
        val landscape = Any()
        val failed = Any()
        readers.install(portrait) {}
        readers.install(landscape) { assertTrue(readers.accepts(portrait)) }
        assertFalse(readers.accepts(portrait))
        assertTrue(readers.accepts(landscape))
        val result = runCatching {
            readers.install(failed) { throw IllegalStateException("surface unavailable") }
        }
        assertTrue(result.isFailure)
        assertTrue(readers.accepts(landscape))
        assertFalse(readers.accepts(failed))
        val restored = Any()
        readers.install(restored) {}
        assertFalse(readers.accepts(landscape))
        assertTrue(readers.accepts(restored))
        readers.clear()
        readers.clear()
        assertFalse(readers.accepts(restored))
        assertEquals(listOf(portrait, failed, landscape, restored), retired)
    }

    @Test fun sourceModesKeepCarLifeDefault() {
        assertEquals(NiuWifiSourceMode.CARLIFE, NiuWifiSourceMode.entries.first())
        assertEquals(4, NiuWifiSourceMode.entries.size)
        assertEquals(listOf("CarLife", "地图", "仪表", "投屏"),
            NiuWifiSourceMode.entries.map { it.title })
        assertEquals(listOf("CarLife", "地图", "仪表", "投屏"),
            NiuWifiSourceMode.entries.map { niuSourceFullLabel(it) })
        assertEquals(listOf("CarLife", "地图", "仪表", "投屏"),
            NiuWifiSourceMode.entries.map { niuSourceShortLabel(it) })
        assertEquals(listOf("启动 CarLife", "启动地图", "启动仪表", "启动投屏"),
            NiuWifiSourceMode.entries.map { niuSourceStartButtonTitle(it) })
        assertTrue(NiuWifiSourceMode.entries.all { it.summary.isNotBlank() })
    }

    @Test fun distanceAndBearing() {
        val a = NiuGeoPoint(39.9000, 116.4000)
        val b = NiuGeoPoint(39.9010, 116.4000)
        val d = niuDistanceMeters(a, b)
        assertEquals(111.2, d, 1.5)
        assertEquals(0.0, niuBearingDegrees(a, b), 1.0)
        val east = NiuGeoPoint(39.9000, 116.4010)
        assertEquals(90.0, niuBearingDegrees(a, east), 2.0)
        assertEquals(0.0, niuDistanceMeters(a, a), 1e-6)
    }

    @Test fun fixGatesRejectPoorAndStaleLocations() {
        val good = NiuRawFix(39.9, 116.4, 10f, 1_000L, 5.0, 10.0, true)
        assertTrue(niuFixIsValid(good, 2_000L))
        assertFalse(niuFixIsValid(good.copy(accuracyMeters = 51f), 2_000L))
        assertFalse(niuFixIsValid(good.copy(accuracyMeters = Float.NaN), 2_000L))
        assertFalse(niuFixIsValid(good, 6_001L))
        assertFalse(niuFixIsValid(good.copy(latitude = 91.0), 2_000L))
        assertFalse(niuFixIsValid(good.copy(elapsedRealtimeMs = 3_000L), 2_000L))
    }

    @Test fun accumulatorUsesOnlyValidRealFixes() {
        val acc = NiuRideAccumulator()
        val empty = acc.snapshot(1_000L)
        assertNull(empty.speedKmh)
        assertFalse(empty.hasRecentFix)
        assertEquals(0.0, empty.tripMeters, 0.0)
        assertNull(empty.position)

        // Poor accuracy update is ignored.
        acc.offer(NiuRawFix(39.9, 116.4, 80f, 1_000L, 5.0, null, true), 1_100L)
        assertFalse(acc.snapshot(1_100L).hasRecentFix)

        val first = acc.offer(NiuRawFix(39.9000, 116.4000, 10f, 1_000L, 5.0, null, true), 1_100L)
        assertTrue(first.hasRecentFix)
        assertEquals(18.0, first.speedKmh!!, 0.1)
        assertEquals(39.9, first.position!!.latitude, 1e-6)

        // ~11.1 m north in one second => ~11.1 m/s derived speed.
        val second = acc.offer(NiuRawFix(39.9001, 116.4000, 8f, 2_000L, null, null, false), 2_100L)
        assertEquals(11.12, second.tripMeters, 0.5)
        assertEquals(40.0, second.speedKmh!!, 0.5)
        assertEquals(1_100L, second.elapsedMs)

        // Stale snapshot after 5 s hides speed and position.
        val stale = acc.snapshot(8_000L)
        assertFalse(stale.hasRecentFix)
        assertNull(stale.speedKmh)
        assertNull(stale.position)
        assertEquals(0.0, stale.speedKmh ?: 0.0, 0.0)
        assertEquals(second.position, stale.mapPosition)
        assertNull(acc.snapshot(2_001L + NIU_MAP_LAST_FIX_MAX_AGE_MS).mapPosition)
    }

    @Test fun cachedMapFixNeverFeedsLiveNavigationAndRejectsJumps() {
        val acc = NiuRideAccumulator()
        val seed = NiuRawFix(39.9, 116.4, 10f, 1_000L, 5.0, null, true)
        acc.seedMap(seed, 9_000L)
        val cached = acc.snapshot(9_000L)
        assertNotNull(cached.mapPosition)
        assertNull(cached.position)
        assertFalse(cached.hasRecentFix)
        assertEquals(0, cached.pointsTracked)
        val live = acc.offer(seed.copy(elapsedRealtimeMs = 9_000L), 9_000L)
        val jump = acc.offer(seed.copy(latitude = 39.91, elapsedRealtimeMs = 10_000L), 10_000L)
        assertEquals(live.position, jump.position)
        assertEquals(1, jump.pointsTracked)
        assertEquals(1, acc.offer(seed.copy(elapsedRealtimeMs = 8_000L), 10_000L).pointsTracked)
        acc.reset()
        assertNull(acc.snapshot(10_000L).mapPosition)
    }

    @Test fun routeFollowProgressRemainingCueAndOffRoute() {
        val p0 = NiuGeoPoint(39.9000, 116.4000)
        val p1 = NiuGeoPoint(39.9010, 116.4000)
        val p2 = NiuGeoPoint(39.9010, 116.4020)
        val route = NiuRoute(
            points = listOf(p0, p1, p2),
            steps = listOf(
                NiuRouteStep("直行 111 米", 0.0, 111.0),
                NiuRouteStep("右转 170 米", 111.0, 280.0),
            ),
            label = "test",
            mapLabel = "路线模式（无底图）",
            attribution = "test",
        )
        assertTrue(route.hasTurnInstructions)
        assertTrue(route.totalMeters > 250.0)

        val mid = niuFollowRoute(route, NiuGeoPoint(39.9005, 116.4000))!!
        assertEquals(55.6, mid.progressMeters, 2.0)
        assertTrue(mid.progressFraction in 0.15f..0.25f)
        assertFalse(mid.offRoute)
        assertEquals("右转", mid.nextInstruction)
        assertEquals(NiuManeuver.RIGHT, mid.nextManeuver)
        assertEquals(55.4, mid.nextStepRemainingMeters!!, 2.0)
        assertEquals(0.0, mid.segmentBearingDeg!!, 1.0)
        assertTrue(mid.remainingMeters < route.totalMeters)

        val second = niuFollowRoute(route, NiuGeoPoint(39.9010, 116.4010))!!
        assertTrue(second.progressMeters > 111.0)
        // Already past the turn. Do not repeat it at the end of the final segment.
        assertNull(second.nextInstruction)
        assertNull(second.nextManeuver)
        assertNull(second.guidanceText)
        assertFalse(second.offRoute)

        val off = niuFollowRoute(route, NiuGeoPoint(39.9100, 116.4000))!!
        assertTrue(off.offRoute)
        assertTrue(off.distanceFromRouteMeters > NIU_OFF_ROUTE_METERS)
        assertNotNull(off.matchedPoint)

        val end = niuFollowRoute(route, NiuGeoPoint(39.9010, 116.4020))!!
        assertTrue(end.remainingMeters < 1.0)
        assertNull(end.nextInstruction)
        assertNull(niuFollowRoute(route, null))
    }

    @Test fun gpxParsesOfflineRouteWithoutTurnInstructions() {
        val xml = """
            <?xml version="1.0"?>
            <gpx version="1.1">
              <trk><trkseg>
                <trkpt lat="39.9000" lon="116.4000"/>
                <trkpt lat="39.9000" lon="116.4000"/>
                <trkpt lat="39.9010" lon="116.4000"/>
                <trkpt lat="39.9010" lon="116.4020"/>
              </trkseg></trk>
            </gpx>
        """.trimIndent().toByteArray()
        val route = NiuGpx.parse(xml)
        assertEquals(3, route.points.size)
        assertFalse(route.hasTurnInstructions)
        assertTrue(route.label.contains("GPX"))
        assertTrue(route.steps.isEmpty())
    }

    @Test fun gpxRejectsDoctypeAndTooFewPoints() {
        val doctype = """
            <?xml version="1.0"?>
            <!DOCTYPE gpx [<!ENTITY x SYSTEM "file:///etc/passwd">]>
            <gpx><rte><rtept lat="39.9" lon="116.4"/><rtept lat="39.91" lon="116.4"/></rte></gpx>
        """.trimIndent().toByteArray()
        var rejected = false
        try { NiuGpx.parse(doctype) } catch (_: Exception) { rejected = true }
        assertTrue(rejected)

        val tooFew = "<gpx><trk><trkseg><trkpt lat='39.9' lon='116.4'/></trkseg></trk></gpx>".toByteArray()
        var fewRejected = false
        try { NiuGpx.parse(tooFew) } catch (_: Exception) { fewRejected = true }
        assertTrue(fewRejected)
    }

    @Test fun gcj02RoundTripAndAmapUrlsStayOnHttpsHost() {
        val wgs = NiuGeoPoint(39.9087, 116.3975)
        val gcj = niuWgs84ToGcj02(wgs)
        assertTrue(kotlin.math.abs(gcj.latitude - wgs.latitude) > 0.0005)
        val back = niuGcj02ToWgs84(gcj)
        assertEquals(wgs.latitude, back.latitude, 1e-5)
        assertEquals(wgs.longitude, back.longitude, 1e-5)
        assertTrue(niuDistanceMeters(wgs, back) < 2.0)

        val dest = NiuGeoPoint(39.9150, 116.4100)
        val url = NiuAmap.bicyclingUrl("test-key", wgs, dest)
        assertTrue(url.startsWith("https://restapi.amap.com/v5/direction/bicycling?"))
        assertTrue(url.contains("show_fields=polyline%2Ccost%2Cnavi") || url.contains("show_fields=polyline,cost,navi"))
        assertTrue(url.contains("origin=") && url.contains("destination=") && url.contains("key=test-key"))
        val poiUrl = NiuAmap.poiSearchUrl("地铁站", "北京", "test-key")
        assertTrue(poiUrl.startsWith("https://restapi.amap.com/v3/place/text?"))
        assertTrue(poiUrl.contains("keywords="))
    }

    @Test fun amapBicyclingParsingBuildsRouteAndCues() {
        val json = """
            {"status":"1","route":{"paths":[{"distance":"280","steps":[
              {"instruction":"沿长安街向东骑行","distance":"111","polyline":"116.400000,39.900000;116.400000,39.901000"},
              {"instruction":"右转进入东单北大街","distance":"170","polyline":"116.400000,39.901000;116.402000,39.901000"}
            ]}]}}
        """.trimIndent()
        val route = NiuAmap.parseBicycling(json)
        assertEquals(3, route.points.size)
        assertTrue(route.hasTurnInstructions)
        assertEquals(2, route.steps.size)
        assertEquals("沿长安街向东骑行", route.steps[0].instruction)
        assertEquals("右转进入东单北大街", route.steps[1].instruction)
        assertTrue(route.totalMeters > 250.0)
        assertTrue(route.attribution.contains("高德"))
        assertTrue(route.mapLabel.contains("无底图"))
    }

    @Test fun amapPoiSearchParsingConvertsGcjToWgs() {
        val json = """
            {"status":"1","pois":[{"id":"B001","name":"天安门","address":"东长安街","location":"116.397477,39.908692"}]}
        """.trimIndent()
        val pois = NiuAmap.parsePoiSearch(json)
        assertEquals(1, pois.size)
        assertEquals("天安门", pois[0].name)
        assertTrue(pois[0].location.isValid)
        // The public GCJ coordinate differs from WGS84 by several hundred metres in Beijing.
        assertTrue(niuDistanceMeters(pois[0].location, NiuGeoPoint(39.908692, 116.397477)) > 100.0)
    }

    @Test fun fitRectPreservesAspectAndCenters() {
        val landscape = niuFitRect(1920, 1080, 800, 480)
        assertEquals(800f, landscape[2] - landscape[0], 0.01f)
        assertEquals(450f, landscape[3] - landscape[1], 0.01f)
        assertEquals(15f, landscape[1], 0.01f)
        assertEquals(465f, landscape[3], 0.01f)
        val portrait = niuFitRect(1080, 1920, 800, 480)
        assertEquals(270f, portrait[2] - portrait[0], 0.01f)
        assertEquals(480f, portrait[3] - portrait[1], 0.01f)
        assertEquals(265f, portrait[0], 0.01f)
    }

    @Test fun pendingTicketBindsModelConnectionAndTimeout() {
        val ticket = NiuPendingTicket(
            token = 7L,
            mode = NiuWifiSourceMode.NAVIGATION,
            modelName = InstrumentModel.NIU_NXT_HYPER.name,
            connectionMode = NiuConnectionMode.DASHBOARD_WIFI,
            startedAtElapsedMs = 10_000L,
        )
        assertTrue(ticket.matches(InstrumentModel.NIU_NXT_HYPER.name, NiuConnectionMode.DASHBOARD_WIFI, 10_500L))
        assertFalse(ticket.matches(InstrumentModel.NIU_FX_PRO_2025.name, NiuConnectionMode.DASHBOARD_WIFI, 10_500L))
        assertFalse(ticket.matches(InstrumentModel.NIU_NXT_HYPER.name, NiuConnectionMode.PHONE_HOTSPOT, 10_500L))
        assertFalse(ticket.matches(InstrumentModel.NIU_NXT_HYPER.name, NiuConnectionMode.DASHBOARD_WIFI, 9_999L))
        assertTrue(ticket.matches(
            InstrumentModel.NIU_NXT_HYPER.name,
            NiuConnectionMode.DASHBOARD_WIFI,
            10_000L + NIU_INDEPENDENT_PENDING_TIMEOUT_MS,
        ))
        assertFalse(ticket.matches(
            InstrumentModel.NIU_NXT_HYPER.name,
            NiuConnectionMode.DASHBOARD_WIFI,
            10_000L + NIU_INDEPENDENT_PENDING_TIMEOUT_MS + 1L,
        ))
        assertTrue(niuIndependentModelEligible(InstrumentModel.NIU_NXT_HYPER))
        assertFalse(niuIndependentModelEligible(InstrumentModel.NIU_BLE))
        assertFalse(niuIndependentModelEligible(InstrumentModel.BROWSER))
    }

    @Test fun navigationGenerationDiscardsStaleResultsAfterClearOrCancel() {
        val gate = NiuNavigationGeneration()
        val first = gate.next()
        assertTrue(gate.isCurrent(first))
        val second = gate.next()
        assertFalse(gate.isCurrent(first))
        assertTrue(gate.isCurrent(second))
        gate.cancel()
        assertFalse(gate.isCurrent(second))
        val third = gate.next()
        assertTrue(gate.isCurrent(third))
        assertFalse(gate.isCurrent(second))
        assertFalse(gate.isCurrent(first))
    }

    @Test fun gpxEncodingEdgeCasesAndUtf16DoctypeRejection() {
        val body = "<gpx><trk><trkseg><trkpt lat=\"39.9\" lon=\"116.4\"/><trkpt lat=\"39.91\" lon=\"116.4\"/></trkseg></trk></gpx>"
        val utf8 = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>$body"
        val withBom = byteArrayOf(0xEF.toByte(), 0xBB.toByte(), 0xBF.toByte()) + utf8.toByteArray(Charsets.UTF_8)
        assertEquals(2, NiuGpx.parse(withBom).points.size)

        val utf16Le = byteArrayOf(0xFF.toByte(), 0xFE.toByte()) +
            utf8.replace("UTF-8", "UTF-16").toByteArray(Charsets.UTF_16LE)
        assertEquals(2, NiuGpx.parse(utf16Le).points.size)

        val utf16Be = byteArrayOf(0xFE.toByte(), 0xFF.toByte()) +
            utf8.replace("UTF-8", "UTF-16").toByteArray(Charsets.UTF_16BE)
        assertEquals(2, NiuGpx.parse(utf16Be).points.size)

        val utf16Doctype = byteArrayOf(0xFF.toByte(), 0xFE.toByte()) +
            "<?xml version=\"1.0\" encoding=\"UTF-16\"?><!DOCTYPE gpx [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><gpx/>"
                .toByteArray(Charsets.UTF_16LE)
        var doctypeRejected = false
        try { NiuGpx.parse(utf16Doctype) } catch (_: Exception) { doctypeRejected = true }
        assertTrue(doctypeRejected)

        val mismatched = "<?xml version=\"1.0\" encoding=\"UTF-16\"?>$body".toByteArray(Charsets.UTF_8)
        var mismatchRejected = false
        try { NiuGpx.parse(mismatched) } catch (_: Exception) { mismatchRejected = true }
        assertTrue(mismatchRejected)

        val unsupported = "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?>$body".toByteArray(Charsets.UTF_8)
        var unsupportedRejected = false
        try { NiuGpx.parse(unsupported) } catch (_: Exception) { unsupportedRejected = true }
        assertTrue(unsupportedRejected)

        val invalidUtf8 = byteArrayOf(0xC3.toByte(), 0x28)
        var invalidRejected = false
        try { NiuGpx.parse(invalidUtf8) } catch (_: Exception) { invalidRejected = true }
        assertTrue(invalidRejected)
    }

    @Test fun navigationStoreCancelAndClearResetPlanningAndKeyIsSessionMemoryOnly() {
        NiuNavigationStore.cancelPending()
        assertFalse(NiuNavigationStore.state.value.planning)
        NiuNavigationStore.clearPois()
        assertFalse(NiuNavigationStore.state.value.planning)
        assertTrue(NiuNavigationStore.state.value.pois.isEmpty())
        NiuNavigationStore.clearRoute()
        assertFalse(NiuNavigationStore.state.value.planning)
        assertNull(NiuNavigationStore.state.value.route)
        assertTrue(NiuNavigationStore.state.value.pois.isEmpty())

        NiuNavigationStore.rememberSessionKey("  session-key  ")
        assertEquals("session-key", NiuNavigationStore.sessionKey())
        NiuNavigationStore.forgetSessionKey()
        assertEquals("", NiuNavigationStore.sessionKey())
    }
}
