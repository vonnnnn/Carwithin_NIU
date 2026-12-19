package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.URLDecoder
import java.util.Locale

class NiuRideModesTest {
    @Test fun amapConsentPersistsOnlyExplicitChoices() {
        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        val fresh = NiuAspectCompensationTest.MemoryPrefs()
        val store = NiuNavigationStore
        try {
            store.restoreOnlineConsent(prefs)
            assertFalse(store.state.value.onlineConsent)
            store.setOnlineConsent(true, prefs)
            store.restoreOnlineConsent(fresh)
            assertFalse(store.state.value.onlineConsent)
            store.restoreOnlineConsent(prefs)
            assertTrue(store.state.value.onlineConsent)
            assertFalse(store.state.value.motorcyclePlateConsent)

            store.setOnlineConsent(false, prefs)
            assertFalse(store.state.value.onlineConsent)
            store.setOnlineConsent(true, fresh)
            store.restoreOnlineConsent(prefs)
            assertFalse(store.state.value.onlineConsent)
        } finally {
            store.setOnlineConsent(false, prefs)
        }
    }

    @Test fun amapConsentSurvivesKeyChangesAndNavigationCleanup() {
        val prefs = NiuAspectCompensationTest.MemoryPrefs()
        val store = NiuNavigationStore
        try {
            store.setOnlineConsent(true, prefs)
            store.cancelOnlineRequestsForInputChange()
            assertTrue(store.state.value.onlineConsent)
            store.stopNavigation()
            store.clearRoute()
            assertTrue(store.state.value.onlineConsent)
            store.forgetSessionKey()
            assertTrue(store.state.value.onlineConsent)
            assertTrue(store.sessionKey().isBlank())
        } finally {
            store.setOnlineConsent(false, prefs)
        }
    }

    @Test fun sameNamePlacesRemainDistinctAndIncludeDistrict() {
        val places = NiuAmap.parsePoiSearch("""{"status":"1","pois":[
            {"name":"中心","cityname":"甲市","adname":"北区","address":"一街","location":"116.3,39.9"},
            {"name":"中心","cityname":"甲市","adname":"南区","address":[],"location":"116.4,39.8"}]}""")
        assertEquals(listOf("甲市 北区 一街", "甲市 南区"), places.map { it.address })
    }

    private fun queryParam(url: String, name: String): String? {
        val query = url.substringAfter('?', "")
        return query.split('&').firstOrNull { it.startsWith("$name=") }
            ?.substringAfter('=')
            ?.let { URLDecoder.decode(it, "UTF-8") }
    }

    private fun expectAmapFailure(block: () -> Unit): String {
        try {
            block()
        } catch (error: NiuAmapException) {
            return error.message.orEmpty()
        }
        throw AssertionError("expected NiuAmapException")
    }

    @Test fun vehicleModeOrderTitlesAndStoredDefault() {
        assertEquals(
            listOf("自行车", "电动自行车", "摩托车（含电摩）"),
            NiuRideVehicleMode.entries.map { it.title },
        )
        assertEquals(NiuRideVehicleMode.BICYCLE, NiuRideVehicleMode.entries.first())
        assertEquals(NiuRideVehicleMode.BICYCLE, NiuRideVehicleMode.fromStored(null))
        assertEquals(NiuRideVehicleMode.BICYCLE, NiuRideVehicleMode.fromStored(""))
        assertEquals(NiuRideVehicleMode.BICYCLE, NiuRideVehicleMode.fromStored("LEGACY_VALUE"))
        assertEquals(NiuRideVehicleMode.ELECTRIC_BICYCLE, NiuRideVehicleMode.fromStored("ELECTRIC_BICYCLE"))
        assertEquals(NiuRideVehicleMode.MOTORCYCLE, NiuRideVehicleMode.fromStored("MOTORCYCLE"))
    }

    @Test fun directionUrlsUseDocumentedPathsCoordinatesOptionsAndPlatePrivacy() {
        val origin = NiuGeoPoint(39.9087, 116.3975)
        val destination = NiuGeoPoint(39.9150, 116.4100)
        val expectedOrigin = niuWgs84ToGcj02(origin).let {
            String.format(Locale.US, "%.6f,%.6f", it.longitude, it.latitude)
        }
        val expectedDestination = niuWgs84ToGcj02(destination).let {
            String.format(Locale.US, "%.6f,%.6f", it.longitude, it.latitude)
        }

        val bicycle = NiuAmap.directionUrl(NiuRideVehicleMode.BICYCLE, "test-key", origin, destination, "京A12345")
        assertTrue(bicycle.startsWith("https://restapi.amap.com/v5/direction/bicycling?"))
        assertTrue(bicycle.contains("key=test-key"))
        assertTrue(bicycle.contains("strategy=0"))
        assertEquals("3", queryParam(bicycle, "alternative_route"))
        assertEquals("polyline,cost,navi", queryParam(bicycle, "show_fields"))
        assertEquals(expectedOrigin, queryParam(bicycle, "origin"))
        assertEquals(expectedDestination, queryParam(bicycle, "destination"))
        assertTrue(queryParam(bicycle, "origin")!!.matches(Regex("^-?\\d+\\.\\d{6},-?\\d+\\.\\d{6}$")))
        assertFalse(URLDecoder.decode(bicycle, "UTF-8").contains("plate="))
        assertFalse(bicycle.contains("京A12345"))

        val electrobike = NiuAmap.directionUrl(NiuRideVehicleMode.ELECTRIC_BICYCLE, "test-key", origin, destination, "京A12345")
        assertTrue(electrobike.startsWith("https://restapi.amap.com/v5/direction/electrobike?"))
        assertFalse(electrobike.contains("strategy="))
        assertEquals("3", queryParam(electrobike, "alternative_route"))
        assertFalse(URLDecoder.decode(electrobike, "UTF-8").contains("plate="))
        assertEquals("polyline,cost,navi", queryParam(electrobike, "show_fields"))

        val motorNoPlate = NiuAmap.directionUrl(NiuRideVehicleMode.MOTORCYCLE, "test-key", origin, destination, null)
        assertTrue(motorNoPlate.startsWith("https://restapi.amap.com/v5/direction/motor?"))
        assertEquals("10", queryParam(motorNoPlate, "strategy"))
        assertEquals("1", queryParam(motorNoPlate, "alternative_route"))
        assertFalse(URLDecoder.decode(motorNoPlate, "UTF-8").contains("plate="))
        assertEquals(expectedOrigin, queryParam(motorNoPlate, "origin"))

        val motorWithPlate = NiuAmap.directionUrl(NiuRideVehicleMode.MOTORCYCLE, "test-key", origin, destination, " 京A·12345 ")
        assertTrue(motorWithPlate.contains("&plate="))
        assertTrue(motorWithPlate.contains(URLDecoder.decode("京A·12345", "UTF-8").let {
            java.net.URLEncoder.encode(it, "UTF-8")
        }))
        assertEquals("京A·12345", queryParam(motorWithPlate, "plate"))
        assertEquals("polyline,cost,navi", queryParam(motorWithPlate, "show_fields"))

        val poi = NiuAmap.poiSearchUrl("地铁站", "北京", "test-key")
        assertTrue(poi.startsWith("https://restapi.amap.com/v3/place/text?"))
        assertFalse(poi.contains("plate"))
        assertFalse(URLDecoder.decode(poi, "UTF-8").contains("京A"))
    }

    @Test fun plateIsTransmittedOnlyForOptedInMotorcycleRequests() {
        assertNull(NiuAmap.effectivePlateForRequest(NiuRideVehicleMode.BICYCLE, "京A12345", true))
        assertNull(NiuAmap.effectivePlateForRequest(NiuRideVehicleMode.ELECTRIC_BICYCLE, "京A12345", true))
        assertNull(NiuAmap.effectivePlateForRequest(NiuRideVehicleMode.MOTORCYCLE, "京A12345", false))
        assertNull(NiuAmap.effectivePlateForRequest(NiuRideVehicleMode.MOTORCYCLE, "   ", true))
        assertNull(NiuAmap.effectivePlateForRequest(NiuRideVehicleMode.MOTORCYCLE, null, true))
        assertEquals("京A12345", NiuAmap.effectivePlateForRequest(NiuRideVehicleMode.MOTORCYCLE, " 京A12345 ", true))
    }

    @Test fun bicycleElectrobikeAndMotorFixturesParseCorrectly() {
        val bicycleJson = """
            {"status":"1","route":{"paths":[{"distance":"280","cost":{"duration":"75"},"steps":[
              {"instruction":"沿长安街向东骑行","distance":"111","polyline":"116.400000,39.900000;116.400000,39.901000"},
              {"instruction":"右转进入东单北大街","distance":"170","polyline":"116.400000,39.901000;116.402000,39.901000"}
            ]}]}}
        """.trimIndent()
        val bicycle = NiuAmap.parseDirection(bicycleJson, NiuRideVehicleMode.BICYCLE)
        assertEquals(NiuRideVehicleMode.BICYCLE, bicycle.vehicleMode)
        assertEquals("高德自行车路线", bicycle.label)
        assertEquals(3, bicycle.points.size)
        assertEquals(2, bicycle.steps.size)
        assertEquals("沿长安街向东骑行", bicycle.steps[0].instruction)
        assertEquals("右转进入东单北大街", bicycle.steps[1].instruction)
        assertEquals(75, bicycle.durationSeconds)
        assertNull(bicycle.restrictionNote)
        assertTrue(bicycle.attribution.contains("高德"))

        val electrobikeJson = """
            {"status":"1","route":{"paths":[{"cost":{"duration":"90"},"steps":[
              {"instruction":"","navi":{"assistant_action":"左转","action":"左转"},"polyline":"116.410000,39.910000;116.411000,39.910000"}
            ]}]}}
        """.trimIndent()
        val electrobike = NiuAmap.parseDirection(electrobikeJson, NiuRideVehicleMode.ELECTRIC_BICYCLE)
        assertEquals(NiuRideVehicleMode.ELECTRIC_BICYCLE, electrobike.vehicleMode)
        assertEquals("高德电动自行车路线", electrobike.label)
        assertEquals(2, electrobike.points.size)
        assertEquals(1, electrobike.steps.size)
        assertEquals("左转", electrobike.steps[0].instruction)
        assertEquals(90, electrobike.durationSeconds)
        assertNull(electrobike.restrictionNote)

        val motorJson = """
            {"status":"1","route":{"paths":[
              {"restriction":"1","cost":{"duration":"100"},"steps":[
                {"instruction":"受限路线","polyline":"116.420000,39.920000;116.421000,39.920000"}
              ]},
              {"restriction":"0","cost":{"duration":"300"},"steps":[
                {"instruction":"可通行路线","navi":{"assistant_action":"直行"},"polyline":"116.430000,39.930000;116.431000,39.930000"}
              ]}
            ]}}
        """.trimIndent()
        val motor = NiuAmap.parseDirection(motorJson, NiuRideVehicleMode.MOTORCYCLE, plateSubmitted = true)
        assertEquals(NiuRideVehicleMode.MOTORCYCLE, motor.vehicleMode)
        assertEquals("高德摩托车路线", motor.label)
        assertEquals(2, motor.points.size)
        assertTrue(motor.points.first().longitude > 116.42)
        assertEquals("可通行路线", motor.steps[0].instruction)
        assertEquals(300, motor.durationSeconds)
        assertNull(motor.restrictionNote)

        val motorNoPlate = NiuAmap.parseDirection(motorJson, NiuRideVehicleMode.MOTORCYCLE, plateSubmitted = false)
        assertTrue(motorNoPlate.restrictionNote!!.contains("未提供号牌"))
        assertTrue(motorNoPlate.restrictionNote!!.contains("未按号牌"))
    }

    @Test fun motorRestrictionsChooseUsablePathOrFailAndUnknownIsNotUnrestricted() {
        val restrictedOnly = """
            {"status":"1","route":{"paths":[
              {"restriction":1,"steps":[{"instruction":"受限","polyline":"116.42,39.92;116.43,39.93"}]}
            ]}}
        """.trimIndent()
        val restrictedMessage = expectAmapFailure {
            NiuAmap.parseDirection(restrictedOnly, NiuRideVehicleMode.MOTORCYCLE, plateSubmitted = true)
        }
        assertTrue(restrictedMessage.contains("限行"))

        val missingRestriction = """
            {"status":"1","route":{"paths":[
              {"steps":[{"instruction":"未知限行","polyline":"116.42,39.92;116.43,39.93"}]}
            ]}}
        """.trimIndent()
        val unknown = NiuAmap.parseDirection(missingRestriction, NiuRideVehicleMode.MOTORCYCLE, plateSubmitted = true)
        assertNotNull(unknown.restrictionNote)
        assertTrue(unknown.restrictionNote!!.contains("未知"))
        assertFalse(unknown.restrictionNote!!.contains("未受限"))
        val unknownNoPlate = NiuAmap.parseDirection(missingRestriction, NiuRideVehicleMode.MOTORCYCLE, plateSubmitted = false)
        assertTrue(unknownNoPlate.restrictionNote!!.contains("未提供号牌"))
        assertTrue(unknownNoPlate.restrictionNote!!.contains("未知"))

        val restrictedAndUnknown = """
            {"status":"1","route":{"paths":[
              {"restriction":1,"steps":[{"instruction":"受限","polyline":"116.42,39.92;116.43,39.93"}]},
              {"steps":[{"instruction":"未知","polyline":"116.44,39.94;116.45,39.95"}]}
            ]}}
        """.trimIndent()
        val fallbackUnknown = NiuAmap.parseDirection(restrictedAndUnknown, NiuRideVehicleMode.MOTORCYCLE, plateSubmitted = true)
        assertTrue(fallbackUnknown.restrictionNote!!.contains("未知"))
        assertTrue(fallbackUnknown.points.first().longitude > 116.43)

        val skipMalformedUnrestricted = """
            {"status":"1","route":{"paths":[
              {"restriction":1,"steps":[{"instruction":"受限","polyline":"116.40,39.90;116.41,39.91"}]},
              {"restriction":0,"steps":[{"instruction":"缺少几何"}]},
              {"restriction":0,"steps":[{"instruction":"可用路线","polyline":"116.46,39.96;116.47,39.97"}]}
            ]}}
        """.trimIndent()
        val usable = NiuAmap.parseDirection(skipMalformedUnrestricted, NiuRideVehicleMode.MOTORCYCLE, plateSubmitted = true)
        assertEquals("可用路线", usable.steps[0].instruction)
        assertTrue(usable.points.first().longitude > 116.45)
        assertNull(usable.restrictionNote)
    }

    @Test fun malformedMissingAndNoRouteResponsesFailClearly() {
        val malformed = expectAmapFailure { NiuAmap.parseDirection("{not-json", NiuRideVehicleMode.BICYCLE) }
        assertTrue(malformed.contains("格式无效"))

        val missingRoute = expectAmapFailure { NiuAmap.parseDirection("""{"status":"1"}""", NiuRideVehicleMode.ELECTRIC_BICYCLE) }
        assertTrue(missingRoute.contains("不完整"))
        assertFalse(missingRoute.contains("route"))

        val missingPaths = expectAmapFailure {
            NiuAmap.parseDirection("""{"status":"1","route":{}}""", NiuRideVehicleMode.MOTORCYCLE, plateSubmitted = true)
        }
        assertTrue(missingPaths.contains("不完整"))
        assertFalse(missingPaths.contains("paths"))

        val emptyPaths = expectAmapFailure {
            NiuAmap.parseDirection("""{"status":"1","route":{"paths":[]}}""", NiuRideVehicleMode.BICYCLE)
        }
        assertTrue(emptyPaths.contains("路线"))

        val noGeometry = expectAmapFailure {
            NiuAmap.parseDirection(
                """{"status":"1","route":{"paths":[{"steps":[{"instruction":"仅文字"}]}]}}""",
                NiuRideVehicleMode.BICYCLE,
            )
        }
        assertTrue(noGeometry.contains("路线"))
        assertFalse(noGeometry.contains("几何"))
    }

    @Test fun apiErrorsAreHumanReadableAndNeverEchoKeyPlateOrServerText() {
        val secretKey = "SECRET_KEY_ABC123"
        val secretPlate = "京A99999"
        val secretEcho = "echo=$secretKey&plate=$secretPlate"

        val invalidKey = expectAmapFailure {
            NiuAmap.parseDirection(
                """{"status":"0","info":"INVALID_USER_KEY $secretEcho","infocode":"10001"}""",
                NiuRideVehicleMode.MOTORCYCLE,
                plateSubmitted = true,
            )
        }
        assertTrue(invalidKey.contains("Key"))
        assertFalse(invalidKey.contains(secretKey))
        assertFalse(invalidKey.contains(secretPlate))
        assertFalse(invalidKey.contains(secretEcho))

        val permission = expectAmapFailure {
            NiuAmap.parseDirection(
                """{"status":"0","info":"INSUFFICIENT_PRIVILEGES $secretEcho","infocode":"10012"}""",
                NiuRideVehicleMode.MOTORCYCLE,
                plateSubmitted = true,
            )
        }
        assertTrue(permission.contains("权限") || permission.contains("未开通"))
        assertTrue(permission.contains("摩托车"))
        assertTrue(permission.contains("单独开通"))
        assertTrue(permission.contains("手机整屏"))
        assertFalse(permission.contains(secretKey))
        assertFalse(permission.contains(secretPlate))

        val expiredEntitlement = expectAmapFailure {
            NiuAmap.parseDirection(
                """{"status":"0","info":"NO_EFFECTIVE_INTERFACE $secretEcho","infocode":"10041"}""",
                NiuRideVehicleMode.MOTORCYCLE,
                plateSubmitted = true,
            )
        }
        assertTrue(expiredEntitlement.contains("单独开通"))
        assertTrue(expiredEntitlement.contains("手机整屏"))
        assertFalse(expiredEntitlement.contains(secretKey))
        assertFalse(expiredEntitlement.contains(secretPlate))

        val limit = expectAmapFailure {
            NiuAmap.parseDirection(
                """{"status":"0","info":"DAILY_QUERY_OVER_LIMIT $secretEcho","infocode":"10003"}""",
                NiuRideVehicleMode.ELECTRIC_BICYCLE,
            )
        }
        assertTrue(limit.contains("超限"))
        assertFalse(limit.contains(secretKey))
        assertFalse(limit.contains(secretPlate))

        for (limitCode in listOf("10044", "10021")) {
            val limited = expectAmapFailure {
                NiuAmap.parseDirection(
                    """{"status":"0","info":"QUOTA $secretEcho","infocode":"$limitCode"}""",
                    NiuRideVehicleMode.MOTORCYCLE,
                    plateSubmitted = true,
                )
            }
            assertTrue(limited.contains("超限"))
            assertFalse(limited.contains(secretKey))
            assertFalse(limited.contains(secretPlate))
        }

        val unknown = expectAmapFailure {
            NiuAmap.parseDirection(
                """{"status":"0","info":"UNEXPECTED $secretEcho","infocode":"99999"}""",
                NiuRideVehicleMode.BICYCLE,
            )
        }
        assertTrue(unknown.contains("隐藏服务端详情"))
        assertFalse(unknown.contains(secretKey))
        assertFalse(unknown.contains(secretPlate))

        val poiError = expectAmapFailure {
            NiuAmap.parsePoiSearch("""{"status":"0","info":"INVALID_USER_KEY $secretEcho","infocode":"10001"}""")
        }
        assertTrue(poiError.contains("Key"))
        assertFalse(poiError.contains(secretKey))
        assertFalse(poiError.contains(secretPlate))
    }

    @Test fun modeChangeClearsOnlineRouteButPreservesGpxOfflineRoute() {
        val points = listOf(NiuGeoPoint(39.9, 116.4), NiuGeoPoint(39.901, 116.401))
        val online = NiuRoute(
            points = points,
            steps = listOf(NiuRouteStep("直行", 0.0, 100.0)),
            label = "高德电动自行车路线",
            mapLabel = "路线示意（无底图）",
            attribution = NiuAmap.ATTRIBUTION,
            vehicleMode = NiuRideVehicleMode.ELECTRIC_BICYCLE,
        )
        val state = NiuNavigationState(
            route = online,
            pois = listOf(NiuPoi("B1", "天安门", "东长安街", points.first())),
            planning = true,
            message = "旧路线",
            error = "旧错误",
            vehicleMode = NiuRideVehicleMode.ELECTRIC_BICYCLE,
            motorcyclePlate = "京A12345",
            motorcyclePlateConsent = true,
        )
        val changed = niuNavigationStateAfterModeChange(state, NiuRideVehicleMode.MOTORCYCLE)
        assertEquals(NiuRideVehicleMode.MOTORCYCLE, changed.vehicleMode)
        assertNull(changed.route)
        assertTrue(changed.pois.isEmpty())
        assertFalse(changed.planning)
        assertNull(changed.error)
        assertEquals("", changed.motorcyclePlate)
        assertFalse(changed.motorcyclePlateConsent)

        val gpxXml = """
            <?xml version="1.0"?>
            <gpx version="1.1"><trk><trkseg>
              <trkpt lat="39.9000" lon="116.4000"/>
              <trkpt lat="39.9010" lon="116.4010"/>
            </trkseg></trk></gpx>
        """.trimIndent().toByteArray()
        val gpx = NiuGpx.parse(gpxXml)
        assertNull(gpx.vehicleMode)
        val gpxState = NiuNavigationState(route = gpx, vehicleMode = NiuRideVehicleMode.BICYCLE)
        val changedGpx = niuNavigationStateAfterModeChange(gpxState, NiuRideVehicleMode.MOTORCYCLE)
        assertEquals(NiuRideVehicleMode.MOTORCYCLE, changedGpx.vehicleMode)
        assertNotNull(changedGpx.route)
        assertEquals(gpx, changedGpx.route)
        assertNull(changedGpx.route!!.vehicleMode)
        assertTrue(changedGpx.message!!.contains("GPX"))
        assertTrue(NiuNavRenderer.previewLabel(changedGpx.vehicleMode, changedGpx.route).contains("GPX"))
    }

    @Test fun savedPlateRestoresOnlyInMotorcycleModeWithoutReplacingEditsOrConsent() {
        val store = NiuNavigationStore
        val previous = store.state.value.vehicleMode
        try {
            store.selectVehicleMode(NiuRideVehicleMode.BICYCLE)
            store.restoreMotorcyclePlate("京B00002")
            assertEquals("", store.state.value.motorcyclePlate)
            store.selectVehicleMode(NiuRideVehicleMode.MOTORCYCLE)
            store.restoreMotorcyclePlate(" 京B00002 ")
            assertEquals("京B00002", store.state.value.motorcyclePlate)
            assertFalse(store.state.value.motorcyclePlateConsent)
            store.updateMotorcyclePlate("京C00003")
            store.setMotorcyclePlateConsent(true)
            store.restoreMotorcyclePlate("京B00002")
            assertEquals("京C00003", store.state.value.motorcyclePlate)
            assertTrue(store.state.value.motorcyclePlateConsent)
        } finally {
            store.clearMotorcyclePlate()
            store.selectVehicleMode(previous)
        }
    }

    @Test fun storeModeAndPlateMemoryLifecycle() {
        NiuNavigationStore.clearRoute()
        NiuNavigationStore.clearMotorcyclePlate()
        NiuNavigationStore.selectVehicleMode(NiuRideVehicleMode.BICYCLE)
        assertEquals(NiuRideVehicleMode.BICYCLE, NiuNavigationStore.state.value.vehicleMode)

        // Plate can never be remembered outside motorcycle mode.
        NiuNavigationStore.updateMotorcyclePlate("京A12345")
        NiuNavigationStore.setMotorcyclePlateConsent(true)
        assertEquals("", NiuNavigationStore.state.value.motorcyclePlate)
        assertFalse(NiuNavigationStore.state.value.motorcyclePlateConsent)

        NiuNavigationStore.selectVehicleMode(NiuRideVehicleMode.MOTORCYCLE)
        NiuNavigationStore.updateMotorcyclePlate(" 京A12345 ")
        assertEquals("京A12345", NiuNavigationStore.state.value.motorcyclePlate)
        NiuNavigationStore.setMotorcyclePlateConsent(true)
        assertTrue(NiuNavigationStore.state.value.motorcyclePlateConsent)

        // Editing or erasing the plate must clear the previous opt-in.
        NiuNavigationStore.updateMotorcyclePlate("京A54321")
        assertEquals("京A54321", NiuNavigationStore.state.value.motorcyclePlate)
        assertFalse(NiuNavigationStore.state.value.motorcyclePlateConsent)
        NiuNavigationStore.setMotorcyclePlateConsent(true)
        assertTrue(NiuNavigationStore.state.value.motorcyclePlateConsent)
        NiuNavigationStore.updateMotorcyclePlate("")
        assertEquals("", NiuNavigationStore.state.value.motorcyclePlate)
        assertFalse(NiuNavigationStore.state.value.motorcyclePlateConsent)

        NiuNavigationStore.updateMotorcyclePlate("京A12345")
        NiuNavigationStore.setMotorcyclePlateConsent(true)
        assertTrue(NiuNavigationStore.state.value.motorcyclePlateConsent)

        // Switching out of motorcycle wipes the plate and consent.
        NiuNavigationStore.selectVehicleMode(NiuRideVehicleMode.ELECTRIC_BICYCLE)
        assertEquals("", NiuNavigationStore.state.value.motorcyclePlate)
        assertFalse(NiuNavigationStore.state.value.motorcyclePlateConsent)

        NiuNavigationStore.selectVehicleMode(NiuRideVehicleMode.MOTORCYCLE)
        NiuNavigationStore.updateMotorcyclePlate("京B00001")
        NiuNavigationStore.setMotorcyclePlateConsent(true)
        NiuNavigationStore.clearRoute()
        assertEquals("京B00001", NiuNavigationStore.state.value.motorcyclePlate)
        assertFalse(NiuNavigationStore.state.value.motorcyclePlateConsent)
        assertEquals(NiuRideVehicleMode.MOTORCYCLE, NiuNavigationStore.state.value.vehicleMode)

        NiuNavigationStore.updateMotorcyclePlate("京C00002")
        NiuNavigationStore.setMotorcyclePlateConsent(true)
        NiuNavigationStore.forgetSessionKey()
        assertEquals("", NiuNavigationStore.state.value.motorcyclePlate)
        assertFalse(NiuNavigationStore.state.value.motorcyclePlateConsent)
        assertEquals("", NiuNavigationStore.sessionKey())
    }

    @Test fun cancelClearsStalePlanningMessageAndSearchResults() {
        val state = NiuNavigationState(
            planning = true,
            message = "正在规划电动自行车路线…",
            pois = listOf(NiuPoi("B1", "天安门", "东长安街", NiuGeoPoint(39.9, 116.4))),
            error = "旧错误",
        )
        val cancelled = niuNavigationStateAfterCancel(state)
        assertFalse(cancelled.planning)
        assertFalse(cancelled.planningGpx)
        assertTrue(cancelled.pois.isEmpty())
        assertNull(cancelled.error)
        assertFalse(cancelled.message.orEmpty().contains("正在"))
        assertEquals("已取消待处理请求", cancelled.message)
    }

    @Test fun gpxImportInProgressIsNotCompletedByModeSwitch() {
        val loading = NiuNavigationState(
            planning = true,
            planningGpx = true,
            message = "正在读取 GPX 路线…",
            vehicleMode = NiuRideVehicleMode.BICYCLE,
        )
        val switched = niuNavigationStateAfterModeChange(loading, NiuRideVehicleMode.MOTORCYCLE)
        assertTrue(switched.planning)
        assertTrue(switched.planningGpx)
        assertNull(switched.route)
        assertEquals("正在读取 GPX 路线…", switched.message)
        assertEquals(NiuRideVehicleMode.MOTORCYCLE, switched.vehicleMode)
    }

    @Test fun rendererAndPreviewLabelsShowModeAndActiveRouteName() {
        val motorRoute = NiuRoute(
            points = listOf(NiuGeoPoint(39.9, 116.4), NiuGeoPoint(39.901, 116.401)),
            steps = listOf(NiuRouteStep("直行", 0.0, 100.0)),
            label = "高德摩托车路线",
            mapLabel = "路线示意（无底图）",
            attribution = NiuAmap.ATTRIBUTION,
            vehicleMode = NiuRideVehicleMode.MOTORCYCLE,
            restrictionNote = "高德未返回 restriction，限行状态未知，请自行确认限行",
        )
        assertEquals("模式：摩托车（含电摩）", NiuNavRenderer.modeBadgeText(NiuRideVehicleMode.MOTORCYCLE))
        assertEquals("高德摩托车路线", NiuNavRenderer.routeTitleText(motorRoute))
        assertEquals("无路线", NiuNavRenderer.routeTitleText(null))
        val preview = NiuNavRenderer.previewLabel(NiuRideVehicleMode.MOTORCYCLE, motorRoute)
        assertTrue(preview.contains("摩托车（含电摩）"))
        assertTrue(preview.contains("高德摩托车路线"))
        val empty = NiuNavRenderer.previewLabel(NiuRideVehicleMode.ELECTRIC_BICYCLE, null)
        assertTrue(empty.contains("电动自行车"))
        assertTrue(empty.contains("无路线"))
    }
}
