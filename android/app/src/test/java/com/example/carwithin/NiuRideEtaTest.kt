package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuRideEtaTest {
    @Test fun staticMapSoftensOnlyStairStepsBeforeDrawingTheRoute() {
        val ramp = (242..255).map { (niuAmapNightPixel(it * 0x010101) ushr 8) and 255 }
        assertTrue(ramp.zipWithNext().all { (a, b) -> b - a in 1..10 })
        for (night in listOf(false, true)) {
            val land = if (night) 35 else 242
            val road = if (night) 163 else 255
            val pixels = IntArray(25) { index ->
                val limit = if (index / 5 < 2) 2 else 3
                val gray = if (index % 5 < limit) road else land
                0xFF000000.toInt() or (gray * 0x010101)
            }
            niuSmoothAmapEdges(pixels, 5, 5, night)
            assertEquals(if (night) 131 else 252, pixels[12] and 255)
            assertEquals(if (night) 67 else 245, pixels[7] and 255)
            assertEquals(road, pixels[17] and 255)
            assertEquals(255, pixels[12] ushr 24)
        }
    }

    @Test fun nightMapKeepsLandRoadsTextWaterAndParksDistinct() {
        assertEquals(0xFF172332.toInt(), niuAmapNightPixel(0xFFF9F7F2.toInt()))
        assertEquals(0xFFCFDBEA.toInt(), niuAmapNightPixel(0xFF8C8C8C.toInt()))
        assertEquals(0xFF97A3B2.toInt(), niuAmapNightPixel(0xFFFFFFFF.toInt()))
        assertEquals(0xFFA3855F.toInt(), niuAmapNightPixel(0xFFFFCF80.toInt()))
        assertEquals(0xFF54D694.toInt(), niuNavPalette(true).routeCore)
        assertEquals(0xFFA9CEFF.toInt(), niuNavPalette(true).routeAlternative)
        assertEquals(0xFF86D780.toInt(), niuNavPalette(false).routeCore)
        assertEquals(0xFFD7E3F2.toInt(), niuAmapNightPixel(0xFF000000.toInt()))
        assertEquals(0xFF103B59.toInt(), niuAmapNightPixel(0xFFA1CAF8.toInt()))
        assertEquals(0xFF163C3B.toInt(), niuAmapNightPixel(0xFFB2D7A0.toInt()))
    }

    @Test fun hidingMapSpeedMovesTurnCardToBadgeInsetWithoutResizingIt() {
        assertTrue(NiuNavigationState().showMapSpeed)
        for ((w, h) in listOf(345 to 255, 480 to 192, 800 to 260, 800 to 368, 800 to 448)) {
            val normal = NiuMapHudLayout(w.toFloat(), h.toFloat())
            val hidden = normal.copy(showSpeed = false)
            assertEquals(80f * normal.scale, normal.turnLeft, 0.001f)
            assertEquals(12f * normal.scale, hidden.turnLeft, 0.001f)
            assertEquals(normal.topCardRight - normal.turnLeft, hidden.topCardRight - hidden.turnLeft, 0.001f)
            assertTrue(hidden.weatherLeft(120f * hidden.scale, 240) > hidden.topCardRight)
        }
    }

    @Test fun navigationLineStartsAtMatchedPointWithoutChangingOriginalRoute() {
        val points = listOf(0.0, 0.001, 0.002, 0.003).map { NiuGeoPoint(31.0, 121 + it) }
        val route = NiuRoute(points, emptyList(), "终点", "路线", "测试", NiuRideVehicleMode.BICYCLE, 60)
        val fix = NiuGeoPoint(31.0, 121.0015)
        val remaining = route.remainingPolyline(niuFollowRoute(route, fix))
        assertEquals(3, remaining.size)
        assertEquals(fix.longitude, remaining.first().longitude, 1e-8)
        assertEquals(points.takeLast(2), remaining.drop(1))
        assertEquals(points.takeLast(1), route.remainingPolyline(niuFollowRoute(route, points.last())))
        assertEquals(points, route.remainingPolyline(null))
        assertEquals(points, route.remainingPolyline(niuFollowRoute(route, NiuGeoPoint(31.1, 121.002))))
        assertEquals(4, route.points.size)
    }

    @Test fun routeBadgesKeepProviderRecommendationAndSkipTiedOrUnknownFastest() {
        val route = NiuRoute(listOf(NiuGeoPoint(31.0, 121.0), NiuGeoPoint(31.1, 121.1)),
            label = "A", mapLabel = "", attribution = "")
        val routes = listOf(route, route)
        assertEquals(listOf(listOf("建议"), listOf("最快")), niuRouteBadges(routes, listOf(600, 540)))
        assertEquals(listOf("建议"), niuRouteBadges(routes, listOf(600, 600)).flatten())
        assertEquals(listOf("建议"), niuRouteBadges(routes, listOf(600, null)).flatten())
    }

    @Test fun weatherMovesInOutputPixelsWithoutCoveringNextTurn() {
        val shift = NiuMapAppearancePrefs.defaultWeatherDownPx(InstrumentModel.NIU_OS_FIVE)
        assertEquals(96, shift)
        assertEquals(0, NiuMapAppearancePrefs.defaultWeatherDownPx(InstrumentModel.NIU_NX_HYPER))
        for (height in listOf(400f, 480f)) {
            val hud = NiuMapHudLayout(800f, height - 32f)
            assertEquals(144f, hud.weatherLeft(128f, 0) - hud.weatherLeft(128f, 144), 0.01f)
            assertEquals(96f, hud.weatherTop(shift) - hud.weatherTop(0), 0.01f)
            assertEquals(0f, hud.weatherTop(-240), 0.01f)
            assertTrue(hud.weatherTop(240) + 116 * hud.scale < height - 32)
        }
        val compact = NiuMapHudLayout(480f, 192f)
        assertTrue(compact.weatherLeft(128f, 240) >= compact.topCardRight + 8 * compact.scale)
    }

    @Test fun hudAvoidsTheRouteAndCreditsAcrossDisplaySizes() {
        for ((w, h) in listOf(240 to 240, 345 to 255, 480 to 192, 480 to 272,
            800 to 260, 800 to 336, 800 to 480, 1024 to 600, 1280 to 520, 1920 to 240)) {
            val hud = NiuMapHudLayout(w.toFloat(), h.toFloat())
            val s = hud.scale
            assertTrue(hud.bottomCardLimit >= 162f * s)
            assertTrue(hud.trackEnd(true) > 92f * s)
            assertTrue(hud.trackEnd(true) + 10f * s < hud.bottomEdge(true) - 58f * s)
            for (width in listOf(114f * s, 152f * s, 232f * s)) {
                if (hud.weatherBelow(width)) {
                    assertTrue(12f * s + minOf(width, hud.bottomCardLimit) < w / 2f)
                    assertTrue(hud.bottomEdge(true) - 58f * s > 76f * s)
                } else {
                    assertTrue(w - 12f * s - width >= hud.topCardRight + 8f * s)
                }
            }
            if (w == 345) assertTrue(hud.weatherBelow(114f * s))
            if (w >= 480) assertFalse(hud.weatherBelow(114f * s))
        }
    }

    private val weather = NiuWeather("朝阳", "晴", "20", "22", "12")

    @Test fun missingAmapDurationFallsBackTo25KmhWithExpectedMinuteExamples() {
        val seconds224 = niuDurationSecondsForDistance(22_400.0)
        val seconds229 = niuDurationSecondsForDistance(22_900.0)
        assertNotNull(seconds224)
        assertNotNull(seconds229)
        assertEquals(3226, seconds224)
        assertEquals(3298, seconds229)
        assertEquals("54 分钟", niuFormatMinutes(seconds224!!))
        assertEquals("55 分钟", niuFormatMinutes(seconds229!!))
        assertNull(niuDurationSecondsForDistance(Double.NaN))
        assertNull(niuDurationSecondsForDistance(-1.0))
        assertNull(niuDurationSecondsForDistance(100.0, 0.0))
    }

    @Test fun rawMissingPreservedWhileEffectiveDurationRespectsRawAndMovingAverage() {
        fun json(pathExtra: String): String = """
            {"status":"1","route":{"paths":[{${pathExtra}"steps":[
              {"instruction":"直行","polyline":"116.400000,39.900000;116.400000,39.901000"}
            ]}]}}
        """.trimIndent()

        val missing = NiuAmap.parseDirection(json(""), NiuRideVehicleMode.BICYCLE)
        assertNull(missing.durationSeconds)
        assertNull(missing.restrictionNote)
        val estimatedFull = niuEffectiveDurationSeconds(missing)
        assertEquals(niuDurationSecondsForDistance(missing.totalMeters), estimatedFull)

        val direct = NiuAmap.parseDirection(json(""""duration":"420","""), NiuRideVehicleMode.BICYCLE)
        assertEquals(420, direct.durationSeconds)
        val costWins = NiuAmap.parseDirection(
            json(""""duration":"420","cost":{"duration":"75"},"""), NiuRideVehicleMode.BICYCLE,
        )
        assertEquals(75, costWins.durationSeconds)
        val invalidFallsBack = NiuAmap.parseDirection(
            json(""""cost":{"duration":"bad"},"duration":"600","""), NiuRideVehicleMode.BICYCLE,
        )
        assertEquals(600, invalidFallsBack.durationSeconds)
        val negativeIgnored = NiuAmap.parseDirection(
            json(""""duration":"-5","""), NiuRideVehicleMode.BICYCLE,
        )
        assertNull(negativeIgnored.durationSeconds)

        val points = listOf(NiuGeoPoint(39.9000, 116.4000), NiuGeoPoint(39.9100, 116.4000))
        val twoPoint = NiuRoute(
            points, label = "route", mapLabel = "map", attribution = "a",
            vehicleMode = NiuRideVehicleMode.BICYCLE,
        )
        val follow = niuFollowRoute(twoPoint, NiuGeoPoint(39.9050, 116.4000))!!
        val remainingAt25 = niuEffectiveDurationSeconds(twoPoint, true, follow, null)
        val remainingAt36 = niuEffectiveDurationSeconds(twoPoint, true, follow, 36.0)
        assertTrue(remainingAt36!! < remainingAt25!!)
        assertEquals(niuDurationSecondsForDistance(follow.remainingMeters, 36.0), remainingAt36)
        // Non-navigation overview always uses the raw/fallback full-route estimate.
        assertEquals(niuDurationSecondsForDistance(twoPoint.totalMeters), niuEffectiveDurationSeconds(twoPoint))
    }

    @Test fun zeroRawDurationFallsBackAndOfflineGpxNeverSynthesizesOnlineEta() {
        val points = listOf(NiuGeoPoint(39.9000, 116.4000), NiuGeoPoint(39.9100, 116.4000))
        val fallback = niuDurationSecondsForDistance(
            NiuRoute(points, label = "r", mapLabel = "m", attribution = "a").totalMeters,
        )!!
        assertTrue(fallback > 0)

        // Zero/negative raw values are unusable for a positive-length online route.
        val zeroOnline = NiuRoute(points, label = "online", mapLabel = "m", attribution = "a",
            vehicleMode = NiuRideVehicleMode.BICYCLE, durationSeconds = 0)
        assertEquals(fallback, niuEffectiveDurationSeconds(zeroOnline))
        val negativeOnline = NiuRoute(points, label = "online", mapLabel = "m", attribution = "a",
            vehicleMode = NiuRideVehicleMode.BICYCLE, durationSeconds = -5)
        assertEquals(fallback, niuEffectiveDurationSeconds(negativeOnline))
        val follow = niuFollowRoute(zeroOnline, NiuGeoPoint(39.9050, 116.4000))!!
        assertEquals(
            niuDurationSecondsForDistance(follow.remainingMeters, 36.0),
            niuEffectiveDurationSeconds(zeroOnline, true, follow, 36.0),
        )

        // Positive raw duration remains authoritative; navigation scales by remaining fraction.
        val positiveOnline = NiuRoute(points, label = "online", mapLabel = "m", attribution = "a",
            vehicleMode = NiuRideVehicleMode.BICYCLE, durationSeconds = 420)
        assertEquals(420, niuEffectiveDurationSeconds(positiveOnline))
        val positiveFollow = niuFollowRoute(positiveOnline, NiuGeoPoint(39.9050, 116.4000))!!
        assertEquals(
            (420 * (positiveFollow.remainingMeters / positiveFollow.totalMeters)).toInt().coerceAtLeast(0),
            niuEffectiveDurationSeconds(positiveOnline, true, positiveFollow, 36.0),
        )

        // Offline GPX (vehicleMode == null) must not synthesize an online ETA estimate.
        val xml = """
            <?xml version="1.0"?>
            <gpx version="1.1"><trk><trkseg>
              <trkpt lat="39.9000" lon="116.4000"/>
              <trkpt lat="39.9100" lon="116.4000"/>
            </trkseg></trk></gpx>
        """.trimIndent().toByteArray()
        val gpx = NiuGpx.parse(xml)
        assertNull(gpx.vehicleMode)
        assertNull(gpx.durationSeconds)
        assertTrue(gpx.totalMeters > 0.0)
        assertNull(niuEffectiveDurationSeconds(gpx))
        val gpxFollow = niuFollowRoute(gpx, NiuGeoPoint(39.9050, 116.4000))!!
        assertNull(niuEffectiveDurationSeconds(gpx, true, gpxFollow, 36.0))
    }

    @Test fun movingSpeedTrackerUsesDistinctReliableTimeWeightedMovementAndResets() {
        val tracker = NiuRideMovingSpeedTracker()
        val p0 = NiuGeoPoint(39.9000, 116.4000)
        val p1 = NiuGeoPoint(39.9001, 116.4000)
        val p2 = NiuGeoPoint(39.9010, 116.4000)
        fun sample(t: Long, p: NiuGeoPoint?, accuracy: Float? = 10f, recent: Boolean = true) =
            NiuRideEtaSample(t, recent, p, accuracy)

        assertNull(tracker.offer(sample(0, p0)))
        assertNull(tracker.offer(sample(0, p0))) // duplicate timestamp ignored
        assertNull(tracker.offer(sample(2_000, p1, accuracy = 80f))) // unreliable accuracy ignored
        assertNull(tracker.offer(sample(2_000, null))) // missing position ignored
        assertNull(tracker.offer(sample(2_000, p1, recent = false))) // stale fix ignored
        assertNull(tracker.offer(sample(2_000, p1))) // second 2s -> only 2s valid movement
        assertNull(tracker.offer(sample(2_000, p1))) // duplicate same fix ignored
        assertNotNull(tracker.offer(sample(12_000, p2))) // total 12s valid movement -> warm
        val d1 = niuDistanceMeters(p0, p1)
        val d2 = niuDistanceMeters(p1, p2)
        val expected = (d1 + d2) / 12.0 * 3.6
        assertEquals(expected, tracker.averageSpeedKmh()!!, 0.05)
        // Stationary sample ignored (keeps average) and advances anchor.
        assertEquals(expected, tracker.offer(sample(14_000, p2))!!, 0.05)
        // Gap > max gap ignored; new anchor at current point, average unchanged.
        val p3 = NiuGeoPoint(39.9050, 116.4000)
        assertEquals(expected, tracker.offer(sample(40_000, p3))!!, 0.05)
        assertEquals(expected, tracker.averageSpeedKmh()!!, 0.05)
        // Backwards timestamps ignored.
        assertEquals(expected, tracker.offer(sample(39_000, p3))!!, 0.05)
        tracker.reset()
        assertNull(tracker.averageSpeedKmh())
        assertNull(tracker.offer(sample(0, p0)))
    }

    @Test fun trackerRequiresTenSecondsOfActualMovementNotStationaryTime() {
        val tracker = NiuRideMovingSpeedTracker()
        val p = NiuGeoPoint(39.9000, 116.4000)
        var t = 0L
        tracker.offer(NiuRideEtaSample(t, true, p, 5f))
        // Stationary for 9 seconds: never counts toward valid movement.
        repeat(9) {
            t += 1_000
            assertNull(tracker.offer(NiuRideEtaSample(t, true, p, 5f)))
        }
        val moving = NiuGeoPoint(39.9002, 116.4000)
        t += 1_000
        assertNull(tracker.offer(NiuRideEtaSample(t, true, moving, 5f)))
        // Keep advancing with valid short segments; still null below 10s and available at 10s.
        var previous = moving
        for (i in 1..8) {
            t += 1_000
            previous = NiuGeoPoint(previous.latitude + 0.0002, previous.longitude)
            assertNull(tracker.offer(NiuRideEtaSample(t, true, previous, 5f)))
        }
        t += 1_000
        previous = NiuGeoPoint(previous.latitude + 0.0002, previous.longitude)
        assertNotNull(tracker.offer(NiuRideEtaSample(t, true, previous, 5f)))
        assertNotNull(tracker.averageSpeedKmh())
    }

    @Test fun encryptionPersistenceRoundTripsOnlyCiphertextAndDeletes() {
        var blob: ByteArray? = null
        var failWrite = false
        val persistence = NiuAmapKeyPersistence(
            hasStoredBlob = { blob != null },
            readBlob = { blob },
            writeBlob = { if (failWrite) throw IllegalStateException("disk") else blob = it },
            deleteBlob = { blob = null },
            encrypt = { bytes -> ByteArray(bytes.size) { (bytes[it].toInt() xor 0x5A).toByte() } },
            decrypt = { bytes -> ByteArray(bytes.size) { (bytes[it].toInt() xor 0x5A).toByte() } },
        )
        assertTrue(persistence.save("  test-amap-key-123  "))
        val stored = blob
        assertNotNull(stored)
        assertFalse(String(stored!!, Charsets.UTF_8).contains("test-amap-key-123"))
        val loaded = persistence.load()
        assertTrue(loaded is NiuAmapKeyLoadResult.Restored)
        assertEquals("test-amap-key-123", (loaded as NiuAmapKeyLoadResult.Restored).key)
        assertTrue(persistence.delete())
        assertNull(blob)
        assertEquals(NiuAmapKeyLoadResult.Missing, persistence.load())

        failWrite = true
        assertFalse(persistence.save("key"))
        failWrite = false
        blob = ByteArray(0)
        assertEquals(NiuAmapKeyLoadResult.Failed, persistence.load())
        assertTrue(persistence.save(""))
        assertNull(blob)
        assertEquals(NiuAmapKeyLoadResult.Missing, persistence.load())
    }

    @Test fun asyncKeyQueueLatestRapidEditOrDeleteWinsAndOnlyLatestReports() {
        val executorQueue = ArrayDeque<Runnable>()
        var blob: ByteArray? = null
        val persistence = NiuAmapKeyPersistence(
            hasStoredBlob = { blob != null },
            readBlob = { blob },
            writeBlob = { blob = it },
            deleteBlob = { blob = null },
            encrypt = { bytes -> ByteArray(bytes.size) { (bytes[it].toInt() xor 0x33).toByte() } },
            decrypt = { bytes -> ByteArray(bytes.size) { (bytes[it].toInt() xor 0x33).toByte() } },
        )
        val queue = NiuAmapKeyAsyncStore<Unit>({ executorQueue.addLast(it) }) { persistence }
        var firstResult: Boolean? = null
        var deletedResult: Boolean? = null
        queue.saveAsync(Unit, "key-a") { firstResult = it }
        queue.saveAsync(Unit, "key-b") { firstResult = it }
        queue.deleteAsync(Unit) { deletedResult = it }
        assertTrue(executorQueue.isNotEmpty())
        while (executorQueue.isNotEmpty()) executorQueue.removeFirst().run()
        assertNull(blob)
        assertNull(firstResult)
        assertEquals(true, deletedResult)
        assertEquals(NiuAmapKeyLoadResult.Missing, persistence.load())

        var savedResult: Boolean? = null
        queue.saveAsync(Unit, "key-final") { savedResult = it }
        while (executorQueue.isNotEmpty()) executorQueue.removeFirst().run()
        assertEquals(true, savedResult)
        assertEquals("key-final", (persistence.load() as NiuAmapKeyLoadResult.Restored).key)
    }

    @Test fun preRouteBasemapEligibilityIsStrictAndRouteEligibilityStaysUnchanged() {
        val key = "test-amap-key"
        assertTrue(niuBasemapPreRouteEligible(true, key, true, false, false))
        assertFalse(niuBasemapPreRouteEligible(false, key, true, false, false))
        assertFalse(niuBasemapPreRouteEligible(true, "", true, false, false))
        assertFalse(niuBasemapPreRouteEligible(true, "   ", true, false, false))
        assertFalse(niuBasemapPreRouteEligible(true, key, false, false, false))
        assertFalse(niuBasemapPreRouteEligible(true, key, true, true, false))
        assertFalse(niuBasemapPreRouteEligible(true, key, true, false, true))

        val route = NiuRoute(
            points = listOf(NiuGeoPoint(39.9, 116.4), NiuGeoPoint(39.901, 116.401)),
            label = "高德路线", mapLabel = "map", attribution = "路线示意（无底图） · 高德",
            vehicleMode = NiuRideVehicleMode.BICYCLE,
        )
        assertFalse("null route must not satisfy route basemap eligibility",
            niuBasemapEligible(null, key, true, false, false))
        assertTrue(niuBasemapEligible(route, key, true, false, false))
        assertFalse(niuBasemapEligible(route, "", true, false, false))
        assertFalse(niuBasemapEligible(route, key, false, false, false))
        assertEquals("本地预览 · 需有效定位、自己的高德 Key 与在线同意后显示底图",
            NiuNavRenderer.attributionText(null, basemapDrawn = false))
        assertEquals("", NiuNavRenderer.attributionText(null, basemapDrawn = true))
        assertEquals("", NiuNavRenderer.attributionText(route, basemapDrawn = true))
        assertEquals("路线示意（无底图） · 高德",
            NiuNavRenderer.attributionText(route, basemapDrawn = false))
    }

    @Test fun cancelPreservesActiveRouteWeatherAndProjectionOwnershipHelper() {
        val route = NiuRoute(
            points = listOf(NiuGeoPoint(39.9, 116.4), NiuGeoPoint(39.901, 116.401)),
            label = "高德路线", mapLabel = "map", attribution = "高德",
            vehicleMode = NiuRideVehicleMode.BICYCLE,
        )
        val active = NiuNavigationState(
            route = route,
            planning = true,
            navigationActive = true,
            weather = weather,
            navigationAverageSpeedKmh = 30.0,
            message = "正在搜索",
        )
        val cancelled = niuNavigationStateAfterCancel(active)
        assertFalse(cancelled.planning)
        assertEquals(route, cancelled.route)
        assertTrue(cancelled.navigationActive)
        assertEquals(weather, cancelled.weather)
        assertEquals(30.0, cancelled.navigationAverageSpeedKmh!!, 0.0)
        assertEquals("已取消待处理请求", cancelled.message)
        assertTrue(niuIndependentProjectionOwnsNavigation(running = true, pending = false))
        assertTrue(niuIndependentProjectionOwnsNavigation(running = false, pending = true))
        assertFalse(niuIndependentProjectionOwnsNavigation(running = false, pending = false))
        val stopped = niuNavigationStateAfterStopNavigation(active)
        assertFalse(stopped.navigationActive)
        assertNull(stopped.navigationAverageSpeedKmh)
        assertEquals(route, stopped.route)
    }

    @Test fun navigationEtaAnchorCountsDownAcrossGapWithFixedArrivalAndClampsAtZero() {
        val points = listOf(NiuGeoPoint(39.9000, 116.4000), NiuGeoPoint(39.9100, 116.4000))
        val route = NiuRoute(
            points, label = "route", mapLabel = "map", attribution = "a",
            vehicleMode = NiuRideVehicleMode.BICYCLE, durationSeconds = 600,
        )
        val startMs = 1_700_000_000_000L
        val utc = java.util.TimeZone.getTimeZone("UTC")
        val anchor = niuPlannedNavigationEtaAnchor(route, startMs)!!
        assertEquals(startMs + 600_000L, anchor.deadlineMs)
        assertEquals(route.totalMeters, anchor.remainingMeters, 0.01)
        val atStart = niuNavigationEtaDisplay(anchor, startMs, utc)
        assertEquals(niuEtaClock(startMs, 600, utc), atStart.arrivalClock)
        assertEquals(10, atStart.minutes)
        // Repeated redraws during a GPS gap keep the deadline/arrival fixed and count down only time.
        val afterGap = niuNavigationEtaDisplay(anchor, startMs + 180_000L, utc)
        assertEquals(atStart.arrivalClock, afterGap.arrivalClock)
        assertEquals(7, afterGap.minutes)
        assertEquals(anchor.remainingMeters, afterGap.remainingMeters, 0.0)
        val expired = niuNavigationEtaDisplay(anchor, startMs + 900_000L, utc)
        assertEquals(atStart.arrivalClock, expired.arrivalClock)
        assertEquals(0, expired.minutes)
        assertEquals(anchor.remainingMeters, expired.remainingMeters, 0.0)
    }

    @Test fun acceptedProgressUpdatesAnchorWhileOffRouteAndGpxDoNotInventEta() {
        val points = listOf(NiuGeoPoint(39.9000, 116.4000), NiuGeoPoint(39.9100, 116.4000))
        val route = NiuRoute(
            points, label = "route", mapLabel = "map", attribution = "a",
            vehicleMode = NiuRideVehicleMode.BICYCLE, durationSeconds = 600,
        )
        val startMs = 1_700_000_000_000L
        val follow = niuFollowRoute(route, NiuGeoPoint(39.9050, 116.4000))!!
        val anchor = niuProgressedNavigationEtaAnchor(route, follow, 36.0, startMs)!!
        val expectedSeconds = niuEffectiveDurationSeconds(route, true, follow, 36.0)!!
        assertEquals(startMs + expectedSeconds * 1000L, anchor.deadlineMs)
        assertEquals(follow.remainingMeters, anchor.remainingMeters, 0.0)
        assertNull(niuProgressedNavigationEtaAnchor(route, follow.copy(offRoute = true), 36.0, startMs))

        val gpx = NiuRoute(points, label = "gpx", mapLabel = "m", attribution = "a")
        assertNull(niuPlannedNavigationEtaAnchor(gpx, startMs))
        val gpxFollow = niuFollowRoute(gpx, NiuGeoPoint(39.9050, 116.4000))!!
        assertNull(niuProgressedNavigationEtaAnchor(gpx, gpxFollow, 36.0, startMs))
    }

    @Test fun navigationEtaAnchorResetsOnStopAndModeChangeButSurvivesCancel() {
        val points = listOf(NiuGeoPoint(39.9000, 116.4000), NiuGeoPoint(39.9100, 116.4000))
        val route = NiuRoute(
            points, label = "route", mapLabel = "map", attribution = "a",
            vehicleMode = NiuRideVehicleMode.BICYCLE, durationSeconds = 600,
        )
        val anchor = niuPlannedNavigationEtaAnchor(route, 1_700_000_000_000L)!!
        val active = NiuNavigationState(
            route = route,
            planning = true,
            navigationActive = true,
            navigationEtaAnchor = anchor,
        )
        val cancelled = niuNavigationStateAfterCancel(active)
        assertEquals(anchor, cancelled.navigationEtaAnchor)
        val stopped = niuNavigationStateAfterStopNavigation(active)
        assertNull(stopped.navigationEtaAnchor)
        val switched = niuNavigationStateAfterModeChange(active, NiuRideVehicleMode.MOTORCYCLE, false)
        assertNull(switched.navigationEtaAnchor)
    }
}
