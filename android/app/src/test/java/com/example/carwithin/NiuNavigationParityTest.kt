package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuNavigationParityTest {
    @Test fun liveTurnUsesStepEndAndOneDistanceAcrossHudStatusAndVoice() {
        val raw = "沿栗庙路向西北骑行426米左转"
        val route = NiuRoute(
            points = listOf(NiuGeoPoint(0.0, 0.0), NiuGeoPoint(0.0, 0.006)),
            steps = listOf(NiuRouteStep(raw, 0.0, 426.0), NiuRouteStep("骑行200米后右转", 426.0, 626.0)),
            label = "test", mapLabel = "test", attribution = "test",
            vehicleMode = NiuRideVehicleMode.ELECTRIC_BICYCLE,
        )
        fun at(meters: Double) = niuFollowRoute(route, NiuGeoPoint(0.0, 0.006 * meters / route.totalMeters))!!
        val follow = at(358.3)
        assertEquals(raw, route.steps.first().instruction)
        assertEquals("左转", follow.nextInstruction)
        assertEquals("68 米", niuTurnDistance(follow.nextStepRemainingMeters!!))
        assertEquals("沿栗庙路向西北骑行，68 米后左转", follow.guidanceText)
        val voice = NiuVoiceGuide().next(NiuVoiceInput(true, true, true, true, route, follow, 309.0))
        assertEquals("前方68米，左转", voice?.text)
        assertEquals("沿栗庙路向西北骑行，28 米后左转", at(398.0).guidanceText)
        assertEquals("199 米后右转", at(427.0).guidanceText)
        assertNull(at(630.0).guidanceText)
        assertNull(follow.copy(offRoute = true).guidanceText)
        assertEquals("左转进入G318国道", NiuRouteStep("骑行 1.2 公里后，左转进入G318国道", 0.0, 1200.0).cueText)
        assertEquals("右转进入500米大道", NiuRouteStep("右转进入500米大道", 0.0, 10.0).cueText)
    }

    private fun route(): NiuRoute = NiuRoute(
        points = listOf(
            NiuGeoPoint(39.9000, 116.4000),
            NiuGeoPoint(39.9010, 116.4000),
            NiuGeoPoint(39.9010, 116.4020),
        ),
        steps = listOf(
            NiuRouteStep("沿长安街向东骑行", 0.0, 111.0),
            NiuRouteStep("右转进入东单北大街", 111.0, 280.0),
            NiuRouteStep("到达目的地", 280.0, 280.0),
        ),
        label = "test",
        mapLabel = "路线示意（无底图）",
        attribution = "test",
        vehicleMode = NiuRideVehicleMode.BICYCLE,
        durationSeconds = 600,
    )

    @Test fun maneuverClassificationAvoidsFalseTurnsAndGpxInventions() {
        assertEquals(NiuManeuver.LEFT, niuManeuverFor("左转进入路口"))
        assertEquals(NiuManeuver.RIGHT, niuManeuverFor("右转进入辅路"))
        assertEquals(NiuManeuver.UTURN, niuManeuverFor("前方掉头"))
        assertEquals(NiuManeuver.STRAIGHT, niuManeuverFor("直行通过路口"))
        assertEquals(NiuManeuver.ARRIVE, niuManeuverFor("到达目的地"))
        assertEquals(NiuManeuver.SLIGHT_LEFT, niuManeuverFor("靠左进入辅路"))
        assertEquals(NiuManeuver.SLIGHT_RIGHT, niuManeuverFor("右前方转弯"))
        assertEquals(NiuManeuver.LEFT_BACK, niuManeuverFor("向左后方行驶"))
        assertEquals(NiuManeuver.RIGHT_BACK, niuManeuverFor("右后方转弯"))
        assertEquals(NiuManeuver.RIGHT_UTURN, niuManeuverFor("右转掉头"))
        assertEquals(NiuManeuver.CONTINUE_STRAIGHT, niuManeuverFor("继续直行"))
        assertEquals(NiuManeuver.ENTER_ROUNDABOUT, niuManeuverFor("进入环岛"))
        assertEquals(NiuManeuver.EXIT_ROUNDABOUT, niuManeuverFor("进入环岛，从第2出口驶出"))
        assertEquals(NiuManeuver.ROUNDABOUT_LEFT, niuManeuverFor("环岛左转"))
        assertEquals(NiuManeuver.ROUNDABOUT_RIGHT, niuManeuverFor("环岛右转"))
        assertEquals(NiuManeuver.ROUNDABOUT_STRAIGHT, niuManeuverFor("环岛直行"))
        assertEquals(NiuManeuver.ROUNDABOUT_UTURN, niuManeuverFor("环岛掉头"))
        assertNull(niuManeuverFor("沿长安街向东骑行"))
        assertNull(niuManeuverFor(""))
    }

    @Test fun headingUsesFreshMovingBearingOrSegmentForwardBearing() {
        val r = route()
        val follow = niuFollowRoute(r, NiuGeoPoint(39.9005, 116.4000))!!
        val moving = NiuRideStats(hasRecentFix = true, speedKmh = 20.0, position = NiuGeoPoint(39.9005, 116.4000))
        assertEquals(123.0, niuNavigationHeadingDeg(moving, 123.0, follow)!!, 1e-6)
        val stopped = moving.copy(speedKmh = 0.0)
        assertEquals(0.0, niuNavigationHeadingDeg(stopped, 123.0, follow)!!, 1.0)
        val stale = moving.copy(hasRecentFix = false)
        assertNull(niuNavigationHeadingDeg(stale, 123.0, follow))
        val eastRoute = NiuRoute(listOf(NiuGeoPoint(39.9, 116.4), NiuGeoPoint(39.9, 116.401)), label = "e", mapLabel = "m", attribution = "a")
        val east = niuFollowRoute(eastRoute, NiuGeoPoint(39.9, 116.4005))!!
        assertEquals(90.0, east.segmentBearingDeg!!, 2.0)
    }

    @Test fun gpxFollowHasDistanceButNoInventedManeuver() {
        val gpx = NiuGpx.parse("""
            <?xml version="1.0"?><gpx><trk><trkseg>
            <trkpt lat="39.9000" lon="116.4000"/><trkpt lat="39.9010" lon="116.4000"/>
            </trkseg></trk></gpx>
        """.trimIndent().toByteArray())
        val follow = niuFollowRoute(gpx, NiuGeoPoint(39.9004, 116.4000))!!
        assertNull(follow.nextInstruction)
        assertNull(follow.nextManeuver)
        assertTrue(follow.remainingMeters > 0.0)
    }

    @Test fun recentDestinationsDedupMoveFrontCap10AndDelete() {
        var list = emptyList<NiuRecentDestination>()
        for (i in 1..12) {
            list = niuAddRecentDestination(list, NiuRecentDestination("P$i", "A$i", 39.9 + i * 0.001, 116.4))
        }
        assertEquals(10, list.size)
        assertEquals("P12", list.first().name)
        val moved = niuAddRecentDestination(list, NiuRecentDestination("P5 新名", "新地址", 39.905, 116.4))
        assertEquals(10, moved.size)
        assertEquals("P5 新名", moved.first().name)
        assertEquals("新地址", moved.first().address)
        assertEquals(1, moved.count { it.locationKey == moved.first().locationKey })
        val deleted = niuDeleteRecentDestination(moved, moved.first())
        assertEquals(9, deleted.size)
        assertFalse(deleted.any { it.locationKey == moved.first().locationKey })
        // Coordinates are kept exactly as planned; no key/plate fields exist on the model.
        val poi = NiuPoi("id", "天安门", "东长安街", NiuGeoPoint(39.908692, 116.397477))
        val recent = niuRecentDestinationFromPoi(poi)!!
        assertEquals(39.908692, recent.latitude, 0.0)
        assertEquals(116.397477, recent.longitude, 0.0)
    }

    @Test fun navigationLifecycleStartStopClearAndModeChange() {
        NiuNavigationStore.clearRoute()
        NiuNavigationStore.selectVehicleMode(NiuRideVehicleMode.BICYCLE)
        val r = route()
        val active = NiuNavigationState(route = r, navigationActive = true, vehicleMode = NiuRideVehicleMode.BICYCLE)
        val switched = niuNavigationStateAfterModeChange(active, NiuRideVehicleMode.MOTORCYCLE)
        assertFalse(switched.navigationActive)
        assertNull(switched.route)

        val gpx = NiuGpx.parse("""
            <?xml version="1.0"?><gpx><trk><trkseg>
            <trkpt lat="39.9000" lon="116.4000"/><trkpt lat="39.9010" lon="116.4000"/>
            </trkseg></trk></gpx>
        """.trimIndent().toByteArray())
        val gpxState = NiuNavigationState(route = gpx, navigationActive = true, vehicleMode = NiuRideVehicleMode.BICYCLE)
        val gpxSwitched = niuNavigationStateAfterModeChange(gpxState, NiuRideVehicleMode.MOTORCYCLE)
        assertNotNull(gpxSwitched.route)
        assertFalse(gpxSwitched.navigationActive)
    }

    @Test fun voiceGuideGatesOnSwitchActiveFixPermissionOffRouteAndDedups() {
        val guide = NiuVoiceGuide()
        val r = route()
        val mid = NiuFollowAt(r, 55.0) // right turn ~56m ahead
        fun input(
            enabled: Boolean = true,
            active: Boolean = true,
            permission: Boolean = true,
            fix: Boolean = true,
            route: NiuRoute? = r,
            follow: NiuRouteFollow? = mid,
            endpoint: Double? = 200.0,
        ) = NiuVoiceInput(enabled, active, permission, fix, route, follow, endpoint)

        assertNull(guide.next(input(enabled = false)))
        assertNull(guide.next(input(active = false)))
        assertNull(guide.next(input(permission = false)))
        assertNull(guide.next(input(fix = false)))
        assertNull(guide.next(input(follow = mid.copy(offRoute = true))))

        // GPX/no-maneuver and no-fix/off-route never speak.
        val gpx = NiuGpx.parse("""
            <?xml version="1.0"?><gpx><trk><trkseg>
            <trkpt lat="39.9000" lon="116.4000"/><trkpt lat="39.9010" lon="116.4000"/>
            </trkseg></trk></gpx>
        """.trimIndent().toByteArray())
        val gpxFollow = niuFollowRoute(gpx, NiuGeoPoint(39.9005, 116.4))!!
        assertNull(guide.next(input(route = gpx, follow = gpxFollow)))

        // Far approach once per step, near once, arrival once.
        val far = NiuVoiceGuide()
        val farFollow = NiuFollowAt(r, 0.0).copy(nextStepRemainingMeters = 180.0)
        val farCue = far.next(input(follow = farFollow))
        assertNotNull(farCue)
        assertTrue(farCue!!.key.contains("far"))
        assertNull(far.next(input(follow = farFollow)))
        val nearFollow = farFollow.copy(nextStepRemainingMeters = 35.0)
        val nearCue = far.next(input(follow = nearFollow))
        assertNotNull(nearCue)
        assertTrue(nearCue!!.key.contains("near"))
        assertNull(far.next(input(follow = nearFollow)))
        val arrivalFollow = farFollow.copy(remainingMeters = 5.0, nextStepRemainingMeters = null)
        assertNull(far.next(input(follow = arrivalFollow, endpoint = 30.0)))
        val arrival = far.next(input(follow = arrivalFollow, endpoint = 5.0))
        assertNotNull(arrival)
        assertEquals("arrival", arrival!!.key)
        assertNull(far.next(input(follow = arrivalFollow, endpoint = 5.0)))
    }

    private fun NiuFollowAt(route: NiuRoute, progress: Double): NiuRouteFollow {
        val pos = if (progress < 100.0) NiuGeoPoint(39.9000 + progress / 111_132.0, 116.4000)
        else NiuGeoPoint(39.9010, 116.4000 + (progress - 111.0) / (111_320.0 * kotlin.math.cos(Math.toRadians(39.901))))
        return niuFollowRoute(route, pos)!!
    }

    @Test fun amapAlternativesParseDistinctUsablePathsAndViaRoad() {
        val json = """
            {"status":"1","route":{"paths":[
              {"cost":{"duration":"600"},"steps":[
                {"instruction":"沿长安街向东骑行","road_name":"长安街","polyline":"116.400000,39.900000;116.401000,39.900000"}
              ]},
              {"cost":{"duration":"720"},"steps":[
                {"instruction":"右转进入东单北大街","road_name":"东单北大街","polyline":"116.400000,39.900000;116.400000,39.901000"}
              ]},
              {"cost":{"duration":"999"},"steps":[
                {"instruction":"重复路线","polyline":"116.400000,39.900000;116.401000,39.900000"}
              ]}
            ]}}
        """.trimIndent()
        val routes = NiuAmap.parseDirectionAlternatives(json, NiuRideVehicleMode.BICYCLE)
        assertEquals(2, routes.size)
        assertEquals(600, routes[0].durationSeconds)
        assertEquals(720, routes[1].durationSeconds)
        assertEquals("长安街", routes[0].viaRoad)
        assertEquals("东单北大街", routes[1].viaRoad)
        assertTrue(routes[0].points.first() != routes[1].points.last())

        val motor = """
            {"status":"1","route":{"paths":[
              {"restriction":"1","steps":[{"instruction":"受限","polyline":"116.42,39.92;116.43,39.92"}]},
              {"restriction":"0","steps":[{"instruction":"安全","polyline":"116.40,39.90;116.41,39.90"}]},
              {"steps":[{"instruction":"未知","polyline":"116.40,39.90;116.40,39.91"}]}
            ]}}
        """.trimIndent()
        val motorRoutes = NiuAmap.parseDirectionAlternatives(motor, NiuRideVehicleMode.MOTORCYCLE, plateSubmitted = true)
        assertEquals(1, motorRoutes.size)
        assertEquals("安全", motorRoutes[0].steps[0].instruction)
    }

    @Test fun mapDisplayModeResolutionAndInvalidFallback() {
        assertEquals(NiuMapAppearanceMode.AUTO, niuMapAppearanceFromStored(null))
        assertEquals(NiuMapAppearanceMode.AUTO, niuMapAppearanceFromStored(""))
        assertEquals(NiuMapAppearanceMode.AUTO, niuMapAppearanceFromStored("invalid"))
        assertEquals(NiuMapAppearanceMode.AUTO, niuMapAppearanceFromStored(" AUTO "))
        assertEquals(NiuMapAppearanceMode.DAY, niuMapAppearanceFromStored("day"))
        assertEquals(NiuMapAppearanceMode.NIGHT, niuMapAppearanceFromStored("NIGHT"))
        assertEquals("auto", niuMapAppearanceStoredValue(NiuMapAppearanceMode.AUTO))
        assertEquals("day", niuMapAppearanceStoredValue(NiuMapAppearanceMode.DAY))
        assertEquals("night", niuMapAppearanceStoredValue(NiuMapAppearanceMode.NIGHT))
        assertFalse(niuMapAppearanceIsNight(NiuMapAppearanceMode.AUTO, systemDark = false))
        assertTrue(niuMapAppearanceIsNight(NiuMapAppearanceMode.AUTO, systemDark = true))
        assertFalse(niuMapAppearanceIsNight(NiuMapAppearanceMode.DAY, systemDark = true))
        assertTrue(niuMapAppearanceIsNight(NiuMapAppearanceMode.NIGHT, systemDark = false))
        assertEquals(listOf("自动", "日间", "夜间"), NiuMapAppearanceMode.entries.map { it.title })
        assertEquals(NiuMapAppearanceMode.AUTO, NiuNavigationState().mapAppearanceMode)
        // Existing dashboard/CarLife appearance settings stay independent fields.
        assertEquals(NiuMapAppearanceMode.AUTO, NiuNavigationState(
            vehicleMode = NiuRideVehicleMode.BICYCLE,
        ).mapAppearanceMode)
    }

    @Test fun openMeteoWeatherUrlParserAndWmoMappingStayIndependentOfAmap() {
        val url = NiuOpenMeteo.forecastUrl(39.90874, 116.39751)!!
        assertTrue(url.startsWith("https://api.open-meteo.com/v1/forecast?"))
        assertTrue(url.contains("latitude=39.9087"))
        assertTrue(url.contains("longitude=116.3975"))
        assertTrue(url.contains("current=temperature_2m,weather_code"))
        assertTrue(url.contains("daily=temperature_2m_max,temperature_2m_min"))
        assertTrue(url.contains("timezone=auto") && url.contains("forecast_days=1"))
        assertTrue(url.contains("latitude=39.9087") && !url.contains("key="))
        assertNull(NiuOpenMeteo.forecastUrl(91.0, 0.0))
        assertNull(NiuOpenMeteo.forecastUrl(Double.NaN, 116.0))

        val report = NiuOpenMeteo.parse(
            """{"current":{"temperature_2m":23.6,"weather_code":2},"daily":{"temperature_2m_max":[28.4],"temperature_2m_min":[18.2]}}""",
        )
        assertEquals(24, report.temperatureC)
        assertEquals(2, report.weatherCode)
        assertEquals("多云", report.condition)
        assertEquals(28, report.dayMaxC)
        assertEquals(18, report.dayMinC)
        assertEquals("当前位置", report.toNiuWeather().district)
        assertEquals("24", report.toNiuWeather().temperature)

        val mappings = mapOf(
            0 to "晴", 1 to "大部晴", 2 to "多云", 3 to "阴", 45 to "雾", 48 to "雾",
            51 to "毛毛雨", 53 to "毛毛雨", 55 to "毛毛雨", 56 to "毛毛雨", 57 to "毛毛雨",
            61 to "小雨", 80 to "小雨", 63 to "中雨", 81 to "中雨", 65 to "大雨", 82 to "大雨",
            66 to "冻雨", 67 to "冻雨", 71 to "小雪", 85 to "小雪", 73 to "中雪",
            75 to "大雪", 86 to "大雪", 77 to "雪粒", 95 to "雷暴", 96 to "雷暴冰雹",
            99 to "雷暴冰雹", -1 to "未知", 999 to "未知",
        )
        mappings.forEach { (code, phrase) -> assertEquals(phrase, niuWeatherPhrase(code)) }

        val missingTemp = runCatching { NiuOpenMeteo.parse("""{"current":{"weather_code":1}}""") }.exceptionOrNull()
        assertTrue(missingTemp is NiuWeatherException && missingTemp.message!!.contains("气温"))
        val invalid = runCatching { NiuOpenMeteo.parse("not json") }.exceptionOrNull()
        assertTrue(invalid is NiuWeatherException)
        val unknownCode = NiuOpenMeteo.parse("""{"current":{"temperature_2m":"12.4"}}""")
        assertEquals(12, unknownCode.temperatureC)
        assertEquals("未知", unknownCode.condition)
    }

    @Test fun openMeteoFixSelectionRefreshPolicyAndFailureBackoff() {
        val now = 10_000_000L
        val freshGps = NiuWeatherFix(39.9, 116.4, now - 5 * 60_000L, NiuWeatherFixSource.GPS)
        val freshNetwork = NiuWeatherFix(39.91, 116.41, now - 1 * 60_000L, NiuWeatherFixSource.NETWORK)
        assertEquals(freshGps, niuChooseWeatherFix(freshGps, freshNetwork, now))
        assertNull(niuChooseWeatherFix(null, null, now))

        val olderGps = freshGps.copy(timestampMs = now - 10 * 60_000L - 1)
        assertEquals(freshNetwork, niuChooseWeatherFix(olderGps, freshNetwork, now))
        val staleNetwork = freshNetwork.copy(timestampMs = now - 30 * 60_000L - 1)
        // Both are outside fresh GPS/network windows but still within 6h: use the most recent fix.
        assertEquals(olderGps, niuChooseWeatherFix(olderGps, staleNetwork, now))
        // Most recent fix within 6h remains usable for weather (not navigation/speed).
        val oldGps = freshGps.copy(timestampMs = now - 3 * 60 * 60_000L)
        val oldNetwork = freshNetwork.copy(timestampMs = now - 2 * 60 * 60_000L)
        assertEquals(oldNetwork, niuChooseWeatherFix(oldGps, oldNetwork, now))
        val tooOld = freshGps.copy(timestampMs = now - 6 * 60 * 60_000L - 1)
        assertNull(niuChooseWeatherFix(tooOld, null, now))
        // Future or invalid coordinates are never accepted.
        assertNull(niuChooseWeatherFix(freshGps.copy(timestampMs = now + 1), null, now))
        assertNull(niuChooseWeatherFix(freshGps.copy(latitude = 99.0), null, now))

        assertTrue(niuShouldRefreshOpenMeteoWeather(false, 0L, 0.0, 0.0, freshGps, now))
        assertFalse(niuShouldRefreshOpenMeteoWeather(true, now - 20 * 60_000L + 1, 39.9, 116.4, freshGps, now))
        assertTrue(niuShouldRefreshOpenMeteoWeather(true, now - 20 * 60_000L, 39.9, 116.4, freshGps, now))
        val moved = NiuWeatherFix(39.93, 116.4, now, NiuWeatherFixSource.GPS)
        assertTrue(niuShouldRefreshOpenMeteoWeather(true, now - 1_000L, 39.9, 116.4, moved, now))
        val nearby = NiuWeatherFix(39.9 + 0.01, 116.4, now, NiuWeatherFixSource.GPS)
        assertFalse(niuShouldRefreshOpenMeteoWeather(true, now - 1_000L, 39.9, 116.4, nearby, now))

        assertEquals(0L, niuWeatherFailureBackoffMs(0))
        assertEquals(60_000L, niuWeatherFailureBackoffMs(1))
        assertEquals(120_000L, niuWeatherFailureBackoffMs(2))
        assertEquals(240_000L, niuWeatherFailureBackoffMs(3))
        assertTrue(niuWeatherFailureBackoffMs(20) <= 15 * 60_000L)
        assertEquals(niuWeatherFailureBackoffMs(20), niuWeatherFailureBackoffMs(21))
    }

    @Test fun autoReplanTrackerSustainAccuracyGapCooldownAndFailureRetention() {
        val tracker = NiuAutoReplanTracker()
        tracker.optionMeters = 50
        fun sample(t: Long, d: Double = 60.0, acc: Float = 10f, fix: Boolean = true) =
            NiuReplanSample(t, d, acc, fix)
        assertFalse(tracker.onSample(sample(0)))
        assertFalse(tracker.onSample(sample(2_000)))
        assertFalse(tracker.onSample(sample(4_999)))
        assertTrue(tracker.onSample(sample(5_000)))
        assertFalse(tracker.onSample(sample(5_500))) // single flight
        tracker.complete(6_000, success = false)
        // Cooldown 30s even after failure; sustained episode must start again.
        assertFalse(tracker.onSample(sample(7_000)))
        assertFalse(tracker.onSample(sample(12_000)))
        assertFalse(tracker.onSample(sample(20_000)))
        assertFalse(tracker.onSample(sample(25_000)))
        assertFalse(tracker.onSample(sample(30_000)))
        assertFalse(tracker.onSample(sample(33_000)))
        // After cooldown expires at 36s, sustained off-route for 5s triggers.
        assertFalse(tracker.onSample(sample(36_000)))
        assertFalse(tracker.onSample(sample(40_000)))
        assertTrue(tracker.onSample(sample(41_000)))
        tracker.complete(41_000, success = true)

        // Poor accuracy resets sustain.
        val accTracker = NiuAutoReplanTracker()
        assertFalse(accTracker.onSample(sample(0, acc = 10f)))
        assertFalse(accTracker.onSample(sample(3_000, acc = 10f)))
        assertFalse(accTracker.onSample(sample(4_000, acc = 30f)))
        assertFalse(accTracker.onSample(sample(5_000, acc = 10f)))
        assertFalse(accTracker.onSample(sample(9_000, acc = 10f)))
        assertTrue(accTracker.onSample(sample(10_000, acc = 10f)))
        // Long gap resets timer and does not trigger on the gap sample.
        val gapTracker = NiuAutoReplanTracker()
        assertFalse(gapTracker.onSample(sample(0)))
        assertFalse(gapTracker.onSample(sample(10_000)))
        assertFalse(gapTracker.onSample(sample(11_000)))
        // Option off never triggers.
        val offTracker = NiuAutoReplanTracker()
        offTracker.optionMeters = 0
        assertFalse(offTracker.onSample(sample(0)))
        assertFalse(offTracker.onSample(sample(10_000)))
        // 15/30/50/100m thresholds persisted values normalized; legacy/invalid falls back to 50.
        assertEquals(50, normalizeNiuAutoReplanMeters(999))
        assertEquals(15, normalizeNiuAutoReplanMeters(15))
        assertEquals(30, normalizeNiuAutoReplanMeters(30))
        assertEquals(listOf(0, 15, 30, 50, 100), NIU_REPLAN_OPTIONS)
        assertEquals(15f, niuReplanAccuracyLimitMeters(15))
        assertEquals(25f, niuReplanAccuracyLimitMeters(30))
        assertEquals(25f, niuReplanAccuracyLimitMeters(50))

        // 15m mode triggers above 15m with accurate fixes, requires accuracy <=15m,
        // keeps 5s persistence and 30s cooldown.
        val tight = NiuAutoReplanTracker()
        tight.optionMeters = 15
        assertFalse(tight.onSample(sample(0, d = 16.0, acc = 10f)))
        assertFalse(tight.onSample(sample(3_000, d = 16.0, acc = 10f)))
        assertFalse(tight.onSample(sample(4_000, d = 16.0, acc = 20f))) // >15m accuracy resets
        assertFalse(tight.onSample(sample(5_000, d = 16.0, acc = 10f)))
        assertFalse(tight.onSample(sample(9_000, d = 16.0, acc = 10f)))
        assertTrue(tight.onSample(sample(10_000, d = 16.0, acc = 15f)))
        tight.complete(11_000, success = false)
        assertFalse(tight.onSample(sample(12_000, d = 16.0, acc = 10f)))
        assertFalse(tight.onSample(sample(16_000, d = 16.0, acc = 10f)))
        assertFalse(tight.onSample(sample(40_999, d = 16.0, acc = 10f)))
        assertFalse(tight.onSample(sample(41_000, d = 16.0, acc = 10f)))
        assertFalse(tight.onSample(sample(45_000, d = 16.0, acc = 10f)))
        assertTrue(tight.onSample(sample(46_000, d = 16.0, acc = 10f)))
        tight.complete(46_000, success = true)
        // Distance within threshold does not trigger even with a clean fix.
        val within = NiuAutoReplanTracker()
        within.optionMeters = 15
        assertFalse(within.onSample(sample(0, d = 14.0, acc = 5f)))
        assertFalse(within.onSample(sample(10_000, d = 14.0, acc = 5f)))
    }

    @Test fun basemapUrlGcjProjectionAndProviderNames() {
        val wgs = NiuGeoPoint(39.9087, 116.3975)
        val gcj = niuWgs84ToGcj02(wgs)
        val url = NiuAmap.staticMapUrl("test-key", gcj, 16, 1024, 340)
        assertTrue(url.startsWith("https://restapi.amap.com/v3/staticmap?"))
        assertTrue(url.contains("zoom=16"))
        assertTrue(url.contains("size=1024*340"))
        assertTrue(url.contains("scale=2"))
        assertTrue(NiuAmap.staticMapUrl("k", gcj, 17, 1024, 340).contains("scale=1"))
        assertTrue(NiuAmap.staticMapUrl("k", gcj, 16, 1024, 340, false).contains("scale=1"))
        assertTrue(url.contains("key=test-key"))
        assertFalse(url.contains("traffic"))
        assertFalse(url.contains("markers"))
        // Exactly six decimals in lon,lat GCJ-02 order.
        assertTrue(url.contains("location=${String.format(java.util.Locale.US, "%.6f,%.6f", gcj.longitude, gcj.latitude).replace(",", "%2C")}") ||
            url.contains("location=${String.format(java.util.Locale.US, "%.6f,%.6f", gcj.longitude, gcj.latitude)}"))
        var rejected = false
        try { NiuAmap.staticMapUrl("test-key", gcj, 18, 1024, 1024) } catch (_: Exception) { rejected = true }
        assertTrue(rejected)
        var rejectedSize = false
        try { NiuAmap.staticMapUrl("test-key", gcj, 16, 2048, 1024) } catch (_: Exception) { rejectedSize = true }
        assertTrue(rejectedSize)

        val world = niuProjectMercator(gcj, 16)
        val back = niuUnprojectMercator(world, 16)
        assertEquals(gcj.latitude, back.latitude, 1e-6)
        assertEquals(gcj.longitude, back.longitude, 1e-6)
        // East is +x, north is -y in Web Mercator world pixels.
        val east = niuProjectMercator(NiuGeoPoint(gcj.latitude, gcj.longitude + 0.01), 16)
        val north = niuProjectMercator(NiuGeoPoint(gcj.latitude + 0.01, gcj.longitude), 16)
        assertTrue(east.x > world.x)
        assertTrue(north.y < world.y)

        val route = route()
        val camera = niuBasemapOverviewCamera(listOf(route))!!
        assertTrue(camera.zoom in 1..17)
        assertEquals(1024, camera.widthPx)
        assertEquals(760, camera.heightPx)
        val follow = niuBasemapFollowCamera(NiuGeoPoint(39.9000, 116.4000), 25.0)
        assertEquals(1024, follow.widthPx)
        assertTrue(follow.zoom in 1..17)
        assertTrue(niuBasemapDesiredSpanMeters(0.0) == 220.0)
        assertTrue(niuBasemapDesiredSpanMeters(60.0) == 420.0)
        assertEquals("高德地图", niuMapProviderName(route))
        assertTrue(niuBasemapEligible(route, "key", onlineConsent = true, planning = false, planningGpx = false))
        assertFalse(niuBasemapEligible(null, "key", onlineConsent = true, planning = false, planningGpx = false))
        assertFalse(niuBasemapEligible(route, "", onlineConsent = true, planning = false, planningGpx = false))
        assertFalse(niuBasemapEligible(route, "key", onlineConsent = false, planning = false, planningGpx = false))
        assertFalse(niuBasemapEligible(route, "key", onlineConsent = true, planning = true, planningGpx = false))
        assertFalse(niuBasemapEligible(route, "key", onlineConsent = true, planning = false, planningGpx = true))
        val gpx = NiuGpx.parse("""
            <?xml version="1.0"?><gpx><trk><trkseg>
            <trkpt lat="39.9000" lon="116.4000"/><trkpt lat="39.9010" lon="116.4000"/>
            </trkseg></trk></gpx>
        """.trimIndent().toByteArray())
        assertFalse(niuBasemapEligible(gpx, "key", onlineConsent = true, planning = false, planningGpx = false))
        assertEquals("GPX", niuMapProviderName(gpx))
    }

    @Test fun basemapOverviewCoversPreviewShapesAndFollowScaleCoversRotationCorners() {
        // Cover scale means no letterboxing for either 345:255 or 800:260.
        for ((w, h) in listOf(345f to 255f, 800f to 260f)) {
            val scale = niuBasemapOverviewScale(w, h, 1024, 760)
            assertTrue(1024 * scale >= w - 0.01f)
            assertTrue(760 * scale >= h - 0.01f)
        }
        val farthestCorner = maxOf(
            kotlin.math.hypot(400.0, 260.0 * 0.68),
            kotlin.math.hypot(400.0, 260.0 * 0.32),
        )
        val halfSide = 512.0
        val dx = 200.0
        val scale = niuBasemapFollowScale(
            width = 800f,
            height = 260f,
            tileWidthPx = 1024,
            tileHeightPx = 1024,
            metersPerPixel = 0.928,
            desiredSpanMeters = 220.0,
            dxWorldPx = dx,
            dyWorldPx = 0.0,
        )
        val coverageTerm = farthestCorner * 1.03 / (halfSide - dx)
        assertTrue(scale >= coverageTerm - 1e-9)
        // The scaled square tile still covers the farthest viewport corner after offset.
        assertTrue(halfSide * scale - dx >= farthestCorner * 1.03)

        val slow = niuBasemapFollowScale(800f, 260f, 1024, 1024, 0.928, 220.0, 0.0, 0.0)
        val fast = niuBasemapFollowScale(800f, 260f, 1024, 1024, 0.928, 420.0, 0.0, 0.0)
        assertTrue(slow > fast)

        // Orientation helper matches Canvas rotate(-heading): ahead maps up, rider anchor preserved.
        val pos = niuProjectMercator(NiuGeoPoint(39.9, 116.4), 17)
        val north = niuProjectMercator(NiuGeoPoint(39.901, 116.4), 17)
        val northScreen = niuBasemapFollowScreenPoint(north.x, north.y, pos.x, pos.y, 1.0, 0.0, 400f, 176.8f)
        assertEquals(400f, northScreen.first, 0.01f)
        assertTrue(northScreen.second < 176.8f)
        val east = niuProjectMercator(NiuGeoPoint(39.9, 116.401), 17)
        val eastAhead = niuBasemapFollowScreenPoint(east.x, east.y, pos.x, pos.y, 1.0, 90.0, 400f, 176.8f)
        assertEquals(400f, eastAhead.first, 0.05f)
        assertTrue(eastAhead.second < 176.8f)
        val self = niuBasemapFollowScreenPoint(pos.x, pos.y, pos.x, pos.y, 1.0, 123.0, 400f, 176.8f)
        assertEquals(400f, self.first, 0.01f)
        assertEquals(176.8f, self.second, 0.01f)
    }

    @Test fun stopNavigationRetainsAlternativesDestinationAndSourceLabels() {
        val first = route()
        val second = NiuRoute(
            points = listOf(NiuGeoPoint(39.9000, 116.4000), NiuGeoPoint(39.9000, 116.4020), NiuGeoPoint(39.9010, 116.4020)),
            steps = emptyList(),
            label = "第二条",
            mapLabel = "路线示意（无底图）",
            attribution = "路线示意（无底图） · 路线数据来源：高德地图 Web 服务",
            vehicleMode = NiuRideVehicleMode.BICYCLE,
            durationSeconds = 700,
        )
        val destination = NiuGeoPoint(39.9010, 116.4020)
        val active = NiuNavigationState(
            route = second,
            alternatives = listOf(first, second),
            selectedRouteIndex = 1,
            routeDestination = destination,
            navigationActive = true,
            vehicleMode = NiuRideVehicleMode.BICYCLE,
        )
        val stopped = niuNavigationStateAfterStopNavigation(active)
        assertFalse(stopped.navigationActive)
        assertEquals(listOf(first, second), stopped.alternatives)
        assertEquals(1, stopped.selectedRouteIndex)
        assertEquals(destination, stopped.routeDestination)
        assertEquals(second, stopped.route)

        assertEquals("", NiuNavRenderer.attributionText(first, true))
        val fallback = NiuNavRenderer.attributionText(first, false)
        assertTrue(fallback.startsWith("路线示意（无底图）"))
        assertEquals(1, Regex("路线示意（无底图）").findAll(fallback).count())
        assertTrue(fallback.contains("test"))
        assertEquals("底图 · 高德路线", NiuNavRenderer.routeMapSourceText(first, true))
        assertEquals("路线示意（无底图） · 高德路线", NiuNavRenderer.routeMapSourceText(first, false))

        val gpx = NiuGpx.parse("""
            <?xml version="1.0"?><gpx><trk><trkseg>
            <trkpt lat="39.9000" lon="116.4000"/><trkpt lat="39.9010" lon="116.4000"/>
            </trkseg></trk></gpx>
        """.trimIndent().toByteArray())
        assertEquals("${gpx.mapLabel} · GPX 离线路线", NiuNavRenderer.routeMapSourceText(gpx, true))
    }

    @Test fun formattingHelpersHandleEtaDistanceAndUnknowns() {
        assertEquals("120 m", niuFormatDistance(120.0))
        assertEquals("1.5 km", niuFormatDistance(1500.0))
        assertEquals("10 分钟", niuFormatMinutes(600))
        val zone = java.util.TimeZone.getTimeZone("UTC")
        val now = 0L
        assertEquals("00:10", niuEtaClock(now, 600, zone))
    }

    @Test fun autoReplanProgressPreservesDisplayedFractionAcrossRepeatedReroutes() {
        var progress = NiuNavigationProgressState()
        progress = progress.accept(0.4, onRoute = true)
        assertEquals(0.4, progress.lastDisplayedFraction!!, 1e-6)
        progress = progress.installAutoReplanAnchor(replacementStartFraction = 0.0)
        assertEquals(0.4, progress.displayedFraction(0.0, onRoute = true), 1e-6)
        progress = progress.accept(0.5, onRoute = true)
        assertEquals(0.7, progress.lastDisplayedFraction!!, 1e-6)
        progress = progress.installAutoReplanAnchor(replacementStartFraction = 0.0)
        assertEquals(0.7, progress.displayedFraction(0.0, onRoute = true), 1e-6)
        progress = progress.accept(0.5, onRoute = true)
        assertEquals(0.85, progress.lastDisplayedFraction!!, 1e-6)
        progress = progress.accept(1.0, onRoute = true)
        assertEquals(1.0, progress.lastDisplayedFraction!!, 1e-6)
    }

    @Test fun autoReplanProgressNormalizesAdvancedReplacementStartWithoutJump() {
        var progress = NiuNavigationProgressState()
        progress = progress.accept(0.4, onRoute = true)
        progress = progress.installAutoReplanAnchor(replacementStartFraction = 0.1)
        assertEquals(0.4, progress.displayedFraction(0.1, onRoute = true), 1e-6)
        progress = progress.accept(0.55, onRoute = true)
        assertEquals(0.7, progress.lastDisplayedFraction!!, 1e-6)
    }

    @Test fun progressDisplayRetainsValueOnInvalidOffRouteNoiseAndRepeatedRenders() {
        var progress = NiuNavigationProgressState()
        progress = progress.accept(0.4, onRoute = true)
        progress = progress.installAutoReplanAnchor(replacementStartFraction = 0.0)
        progress = progress.accept(0.5, onRoute = true)
        assertEquals(0.7, progress.lastDisplayedFraction!!, 1e-6)
        assertEquals(0.7, progress.displayedFraction(0.5, onRoute = true), 1e-6)
        assertEquals(0.7, progress.displayedFraction(0.5, onRoute = true), 1e-6)
        progress = progress.accept(0.35, onRoute = true)
        assertEquals(0.7, progress.lastDisplayedFraction!!, 1e-6)
        progress = progress.accept(null, onRoute = true)
        assertEquals(0.7, progress.lastDisplayedFraction!!, 1e-6)
        progress = progress.accept(Double.NaN, onRoute = true)
        assertEquals(0.7, progress.lastDisplayedFraction!!, 1e-6)
        progress = progress.accept(0.9, onRoute = false)
        assertEquals(0.7, progress.lastDisplayedFraction!!, 1e-6)
        assertEquals(0.7, progress.displayedFraction(Double.POSITIVE_INFINITY, onRoute = true), 1e-6)
    }

    @Test fun progressAnchorResetInvalidDataAndNavigationLifecycleClampSafely() {
        var progress = NiuNavigationProgressState()
        progress = progress.accept(0.6, onRoute = true)
        progress = NiuNavigationProgressState()
        progress = progress.accept(0.2, onRoute = true)
        assertEquals(0.2, progress.lastDisplayedFraction!!, 1e-6)
        assertNull(progress.anchor)
        progress = progress.installAutoReplanAnchor(
            previousDisplayedFraction = Double.NaN,
            replacementStartFraction = Double.POSITIVE_INFINITY,
        )
        assertEquals(0.2, progress.lastDisplayedFraction!!, 1e-6)
        assertEquals(0.2, progress.anchor!!.baseFraction, 1e-6)
        assertEquals(0.0, progress.anchor!!.startFraction, 1e-6)
        assertEquals(1.0, NiuNavigationProgressState().accept(5.0, onRoute = true).lastDisplayedFraction!!, 1e-6)
        assertEquals(0.0, NiuNavigationProgressState().accept(-2.0, onRoute = true).lastDisplayedFraction!!, 1e-6)
        val badAnchor = NiuNavigationProgressState(
            anchor = NiuNavigationProgressAnchor(Double.NaN, Double.POSITIVE_INFINITY),
            lastDisplayedFraction = Double.NaN,
        )
        assertEquals(0.5, badAnchor.displayedFraction(0.5, onRoute = true), 1e-6)

        val active = NiuNavigationState(
            navigationActive = true,
            navigationProgress = NiuNavigationProgressState(
                NiuNavigationProgressAnchor(0.4, 0.0), 0.4,
            ),
        )
        assertNull(niuNavigationStateAfterStopNavigation(active).navigationProgress.anchor)
        assertNull(niuNavigationStateAfterModeChange(active, NiuRideVehicleMode.MOTORCYCLE).navigationProgress.anchor)
    }
}
