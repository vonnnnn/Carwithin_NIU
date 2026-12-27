package com.example.carwithin

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuDashWheelTest {
    private val now = 1_700_000_000_000L

    private fun envelope(data: Map<String, Any?>, status: Any? = 0, sn: String? = null): JSONObject {
        val objectData = JSONObject()
        for ((key, value) in data) objectData.put(key, value ?: JSONObject.NULL)
        if (sn != null) objectData.put("sn", sn)
        return JSONObject().put("status", status ?: JSONObject.NULL).put("data", objectData)
    }

    @Test fun parsesRepresentativePayloadSecondsMillisecondsStringsAndZeroTemperature() {
        val response = envelope(
            mapOf(
                "front_wheel_pressure" to "2.2",
                "back_wheel_pressure" to 2.4,
                "front_wheel_temperature" to 15,
                "back_wheel_temperature" to 0,
                "front_wheel_update_timestamp" to now / 1_000L,
                "back_wheel_update_timestamp" to (now - 1_000L).toString(),
            ),
            sn = "TEST1234",
        )
        val info = NiuKqiCloud.parseWheelInfoEnvelope(response, "TEST1234", now)
        assertNotNull(info)
        assertEquals(2.2, info!!.frontPressureBar!!.value, 0.0)
        assertEquals(now, info.frontPressureBar!!.updatedAtMs)
        assertEquals(2.4, info.backPressureBar!!.value, 0.0)
        assertEquals(now - 1_000L, info.backPressureBar!!.updatedAtMs)
        assertEquals(15.0, info.frontTemperatureC!!.value, 0.0)
        assertEquals(0.0, info.backTemperatureC!!.value, 0.0)
    }

    @Test fun rejectsInvalidFieldsIndependentlyAndNeverInventsValues() {
        val response = envelope(
            mapOf(
                "front_wheel_pressure" to true,
                "back_wheel_pressure" to "2.3",
                "front_wheel_temperature" to "NaN",
                "back_wheel_temperature" to -12,
                "front_wheel_update_timestamp" to now,
                "back_wheel_update_timestamp" to now,
            ),
        )
        val partial = NiuKqiCloud.parseWheelInfoEnvelope(response, "TEST1234", now)
        assertNotNull(partial)
        assertNull(partial!!.frontPressureBar)
        assertEquals(2.3, partial.backPressureBar!!.value, 0.0)
        assertNull(partial.frontTemperatureC)
        assertEquals(-12.0, partial.backTemperatureC!!.value, 0.0)

        val invalid = envelope(
            mapOf(
                "front_wheel_pressure" to 0,
                "back_wheel_pressure" to -1,
                "front_wheel_temperature" to 999,
                "back_wheel_temperature" to "null",
                "front_wheel_update_timestamp" to now,
                "back_wheel_update_timestamp" to now,
            ),
        )
        assertNull(NiuKqiCloud.parseWheelInfoEnvelope(invalid, "TEST1234", now))
    }

    @Test fun rejectsBadEnvelopeSnAndStaleOrFutureTimestamps() {
        val validData = mapOf(
            "front_wheel_pressure" to 2.2,
            "front_wheel_temperature" to 15,
            "front_wheel_update_timestamp" to now,
        )
        assertNull(NiuKqiCloud.parseWheelInfoEnvelope(envelope(validData, status = 1), "TEST1234", now))
        assertNull(NiuKqiCloud.parseWheelInfoEnvelope(envelope(validData, status = "bad"), "TEST1234", now))
        assertNull(NiuKqiCloud.parseWheelInfoEnvelope(envelope(validData, sn = "OTHER123"), "TEST1234", now))
        val offline = envelope(validData).put("data", envelope(validData).getJSONObject("data")
            .put("ss_online_sta", 0))
        assertNotNull(NiuKqiCloud.parseWheelInfoEnvelope(offline, "TEST1234", now))

        val staleData = mapOf(
            "front_wheel_pressure" to 2.2,
            "front_wheel_update_timestamp" to now - NiuKqiCloud.WHEEL_FRESH_MAX_AGE_MS - 1L,
        )
        val stale = NiuKqiCloud.parseWheelInfoEnvelope(envelope(staleData), "TEST1234", now)
        assertNotNull(stale)
        assertTrue(stale!!.frontPressureBar!!.historicalAllowed)
        assertTrue(NiuKqiCloud.isHistoricalWheelReading(stale.frontPressureBar!!, now))
        val atHistoryLimit = mapOf(
            "front_wheel_pressure" to 2.2,
            "front_wheel_update_timestamp" to now - NiuKqiCloud.WHEEL_HISTORY_MAX_AGE_MS,
        )
        assertNotNull(NiuKqiCloud.parseWheelInfoEnvelope(envelope(atHistoryLimit), "TEST1234", now))
        val beyondHistory = mapOf(
            "front_wheel_pressure" to 2.2,
            "front_wheel_update_timestamp" to now - NiuKqiCloud.WHEEL_HISTORY_MAX_AGE_MS - 1L,
        )
        assertNull(NiuKqiCloud.parseWheelInfoEnvelope(envelope(beyondHistory), "TEST1234", now))

        val futureData = mapOf(
            "front_wheel_pressure" to 2.2,
            "front_wheel_update_timestamp" to now + NiuKqiCloud.WHEEL_FRESH_FUTURE_TOLERANCE_MS + 1L,
        )
        assertNull(NiuKqiCloud.parseWheelInfoEnvelope(envelope(futureData), "TEST1234", now))
        val boundaryFuture = mapOf(
            "front_wheel_pressure" to 2.2,
            "front_wheel_update_timestamp" to now + NiuKqiCloud.WHEEL_FRESH_FUTURE_TOLERANCE_MS,
        )
        assertNotNull(NiuKqiCloud.parseWheelInfoEnvelope(envelope(boundaryFuture), "TEST1234", now))

        val badTimestamp = mapOf(
            "front_wheel_pressure" to 2.2,
            "front_wheel_update_timestamp" to true,
        )
        assertNull(NiuKqiCloud.parseWheelInfoEnvelope(envelope(badTimestamp), "TEST1234", now))

        val infoTimestampOnly = NiuKqiCloud.parseWheelInfoEnvelope(
            envelope(mapOf(
                "front_wheel_pressure" to 2.2,
                "back_wheel_pressure" to 2.01,
                "infoTimestamp" to now - 110_000L,
                "ss_online_sta" to 0,
            )),
            "TEST1234", now,
        )
        assertNotNull(infoTimestampOnly)
        assertEquals(2.2, infoTimestampOnly!!.frontPressureBar!!.value, 0.0)
        assertEquals(2.01, infoTimestampOnly.backPressureBar!!.value, 0.0)
        assertEquals(now - 110_000L, infoTimestampOnly.frontPressureBar!!.updatedAtMs)
        assertTrue(infoTimestampOnly.frontPressureBar!!.historicalAllowed)
        assertTrue(NiuKqiCloud.isHistoricalWheelReading(infoTimestampOnly.frontPressureBar!!, now))
    }

    @Test fun wheelUrlMatchesRegionAndUsesDedicatedRealtimePrimaryAndLegacyFallback() {
        val domestic = NiuKqiCloudSession("test-session-token", NiuKqiRegion.DOMESTIC, "test-app")
        val overseas = NiuKqiCloudSession("test-session-token", NiuKqiRegion.OVERSEAS, "test-app")
        assertEquals(
            "https://app-api.niu.com/v5/tire_gauge/realtime?sn=TEST1234",
            NiuKqiCloud.wheelRealtimeUrl(domestic, "TEST1234"),
        )
        assertEquals(
            "https://app-api-fk.niu.com/v5/tire_gauge/realtime?sn=AB_12-34",
            NiuKqiCloud.wheelRealtimeUrl(overseas, "AB_12-34"),
        )
        assertNull(NiuKqiCloud.wheelRealtimeUrl(domestic, ""))
        assertNull(NiuKqiCloud.wheelRealtimeUrl(domestic, "bad sn"))
        assertNull(NiuKqiCloud.wheelRealtimeUrl(domestic, "../other"))
        assertEquals(
            "https://app-api.niu.com/v5/scooter/motor_data/index_info?sn=TEST1234",
            NiuKqiCloud.wheelInfoUrl(domestic, "TEST1234"),
        )
        assertEquals(
            "https://app-api-fk.niu.com/v5/scooter/motor_data/index_info?sn=AB_12-34",
            NiuKqiCloud.wheelInfoUrl(overseas, "AB_12-34"),
        )
        assertNull(NiuKqiCloud.wheelInfoUrl(domestic, ""))
        assertNull(NiuKqiCloud.wheelInfoUrl(domestic, "bad sn"))
        assertNull(NiuKqiCloud.wheelInfoUrl(domestic, "../other"))
    }

    private fun realtimeWheel(
        pressure: Any? = JSONObject.NULL,
        temperature: Any? = JSONObject.NULL,
        lastupdate: Any? = JSONObject.NULL,
        paired: Any? = null,
        connected: Any? = null,
    ): JSONObject {
        val wheel = JSONObject()
        if (pressure != JSONObject.NULL) wheel.put("pressure", pressure)
        if (temperature != JSONObject.NULL) wheel.put("temperature", temperature)
        if (lastupdate != JSONObject.NULL) wheel.put("lastupdate", lastupdate)
        if (paired != null || connected != null) {
            val status = JSONObject()
            if (paired != null) status.put("paired", paired)
            if (connected != null) status.put("connected", connected)
            wheel.put("status", status)
        }
        return wheel
    }

    private fun realtimeEnvelope(
        front: JSONObject? = null,
        rear: JSONObject? = null,
        sn: String? = null,
        status: Any? = 0,
    ): JSONObject {
        val data = JSONObject()
        if (front != null) data.put("front", front)
        if (rear != null) data.put("rear", rear)
        if (sn != null) data.put("sn", sn)
        return JSONObject().put("status", status ?: JSONObject.NULL).put("data", data)
    }

    @Test fun dedicatedRealtimeParserReadsPerWheelPressureTemperatureTimestampsAndNestedStatus() {
        val front = realtimeWheel(2.15, 0, now / 1_000L, paired = true, connected = false)
        val rear = realtimeWheel("2.23", "12", (now - 20_000L).toString(), paired = true, connected = false)
        val response = realtimeEnvelope(front, rear, sn = "TEST1234")
        val info = NiuKqiCloud.parseWheelRealtimeEnvelope(response, "TEST1234", now)
        assertNotNull(info)
        assertEquals(2.15, info!!.frontPressureBar!!.value, 0.0)
        assertEquals(now, info.frontPressureBar!!.updatedAtMs)
        assertEquals(0.0, info.frontTemperatureC!!.value, 0.0)
        assertEquals(2.23, info.backPressureBar!!.value, 0.0)
        assertEquals(now - 20_000L, info.backPressureBar!!.updatedAtMs)
        assertEquals(12.0, info.backTemperatureC!!.value, 0.0)
        assertTrue(info.frontPressureBar!!.historicalAllowed)
        assertTrue(info.frontPressureBar!!.disconnected)
        assertTrue(info.backTemperatureC!!.historicalAllowed)
        assertTrue(info.backTemperatureC!!.disconnected)
        assertTrue(NiuKqiCloud.isDisplayableWheelReading(info.frontPressureBar!!, now))
        assertFalse(NiuKqiCloud.isFreshWheelReading(info.frontPressureBar!!, now))
        assertTrue(NiuKqiCloud.isHistoricalWheelReading(info.frontPressureBar!!, now))

        val state = NiuKqiCloud.wheelDisplayState(info, true, true, now)
        assertEquals(2.15, state.frontPressureBar!!, 0.0)
        assertEquals(2.23, state.backPressureBar!!, 0.0)
        assertEquals(0.0, state.frontTemperatureC!!, 0.0)
        assertEquals(12.0, state.backTemperatureC!!, 0.0)
        assertTrue(state.frontHistorical && state.backHistorical)
        val pressureOnly = NiuKqiCloud.wheelDisplayState(info, true, false, now)
        assertEquals(2.15, pressureOnly.frontPressureBar!!, 0.0)
        assertNull(pressureOnly.frontTemperatureC)
        assertNull(pressureOnly.backTemperatureC)
        val off = NiuKqiCloud.wheelDisplayState(info, false, false, now)
        assertEquals(NiuKqiWheelDisplayState(), off)
    }

    @Test fun dedicatedPerWheelHistoryTransitionsUseRunningWallTime() {
        val freshFront = realtimeWheel(2.2, 25, now / 1_000L, paired = true, connected = true)
        val freshRear = realtimeWheel(2.4, 26, now / 1_000L, paired = true, connected = true)
        val info = NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(freshFront, freshRear), "TEST1234", now,
        )!!
        val fresh = NiuKqiCloud.wheelDisplayState(info, true, true, now + 5_000L)
        assertEquals(2.2, fresh.frontPressureBar!!, 0.0)
        assertFalse(fresh.frontHistorical || fresh.backHistorical)

        val historical = NiuKqiCloud.wheelDisplayState(info, true, true, now + 61_000L)
        assertEquals(2.2, historical.frontPressureBar!!, 0.0)
        assertEquals(26.0, historical.backTemperatureC!!, 0.0)
        assertTrue(historical.frontHistorical && historical.backHistorical)

        val atLimit = NiuKqiCloud.wheelDisplayState(
            info, true, true, now + NiuKqiCloud.WHEEL_HISTORY_MAX_AGE_MS,
        )
        assertEquals(2.2, atLimit.frontPressureBar!!, 0.0)
        assertTrue(atLimit.frontHistorical)
        val pastLimit = NiuKqiCloud.wheelDisplayState(
            info, true, true, now + NiuKqiCloud.WHEEL_HISTORY_MAX_AGE_MS + 1L,
        )
        assertNull(pastLimit.frontPressureBar)
        assertNull(pastLimit.backPressureBar)
        assertSiteHistoryCleared(pastLimit)

        val oneWheel = NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.2, 25, now / 1_000L, paired = true, connected = true),
                realtimeWheel(2.4, 26, (now - 90_000L) / 1_000L, paired = true, connected = false),
            ),
            "TEST1234", now,
        )!!
        val mixed = NiuKqiCloud.wheelDisplayState(oneWheel, true, true, now + 5_000L)
        assertFalse(mixed.frontHistorical)
        assertTrue(mixed.backHistorical)
        assertEquals(2.2, mixed.frontPressureBar!!, 0.0)
        assertEquals(2.4, mixed.backPressureBar!!, 0.0)

        val disconnectedEarly = NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.1, 10, (now - 10_000L) / 1_000L, paired = true, connected = false),
                realtimeWheel(2.3, 12, (now - 90_000L) / 1_000L, paired = true, connected = false),
            ),
            "TEST1234", now,
        )!!
        val earlyState = NiuKqiCloud.wheelDisplayState(disconnectedEarly, true, false, now)
        assertEquals(2.1, earlyState.frontPressureBar!!, 0.0)
        assertTrue(earlyState.frontHistorical && earlyState.backHistorical)
        assertFalse(NiuKqiCloud.isFreshWheelReading(disconnectedEarly.frontPressureBar!!, now))

        val future = NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.2, 25, now + 5_000L, paired = true, connected = true),
                realtimeWheel(2.4, 26, now + 5_001L, paired = true, connected = true),
            ),
            "TEST1234", now,
        )!!
        val futureState = NiuKqiCloud.wheelDisplayState(future, true, true, now)
        assertEquals(2.2, futureState.frontPressureBar!!, 0.0)
        assertNull(futureState.backPressureBar)
    }

    private fun assertSiteHistoryCleared(state: NiuKqiWheelDisplayState) {
        assertFalse(state.frontHistorical)
        assertFalse(state.backHistorical)
    }

    @Test fun dedicatedParserRejectsUnpairedMissingInvalidFutureOfflineAndWrongSn() {
        val validFront = realtimeWheel(2.2, 0, now / 1_000L, paired = true, connected = true)
        val validRear = realtimeWheel(2.4, 12, now / 1_000L, paired = true, connected = true)

        val unpairedFront = NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.2, 25, now / 1_000L, paired = false, connected = true),
                validRear,
            ),
            "TEST1234", now,
        )
        assertNotNull(unpairedFront)
        assertNull(unpairedFront!!.frontPressureBar)
        assertNull(unpairedFront.frontTemperatureC)
        assertEquals(2.4, unpairedFront.backPressureBar!!.value, 0.0)
        assertNull(NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.2, 25, now / 1_000L, paired = false, connected = true),
                realtimeWheel(2.4, 12, now / 1_000L, paired = false, connected = true),
            ),
            "TEST1234", now,
        ))

        val partial = NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(true, 0, now / 1_000L, paired = true, connected = true),
                realtimeWheel("2.3", 999, now / 1_000L, paired = true, connected = true),
            ),
            "TEST1234", now,
        )
        assertNotNull(partial)
        assertNull(partial!!.frontPressureBar)
        assertEquals(0.0, partial.frontTemperatureC!!.value, 0.0)
        assertEquals(2.3, partial.backPressureBar!!.value, 0.0)
        assertNull(partial.backTemperatureC)

        assertNull(NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.2, 15, paired = true, connected = true),
                validRear,
            ),
            "TEST1234", now,
        )?.frontPressureBar)
        assertNull(NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.2, 15, true, paired = true, connected = true),
                validRear,
            ),
            "TEST1234", now,
        )?.frontPressureBar)
        assertNull(NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.2, 15, now + 5_001L, paired = true, connected = true),
                validRear,
            ),
            "TEST1234", now,
        )?.frontPressureBar)
        assertNull(NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.2, 15, now - NiuKqiCloud.WHEEL_HISTORY_MAX_AGE_MS - 1L),
                validRear,
            ),
            "TEST1234", now,
        )?.frontPressureBar)

        val wrongDataSn = realtimeEnvelope(validFront, validRear, sn = "OTHER123")
        val mismatch = NiuKqiCloud.parseWheelRealtimeResult(wrongDataSn, "TEST1234", now)
        assertTrue(mismatch is NiuKqiWheelRealtimeParse.IdentityMismatch)
        assertNull(NiuKqiCloud.parseWheelRealtimeEnvelope(wrongDataSn, "TEST1234", now))
        val wrongRoot = realtimeEnvelope(validFront, validRear).put("sn", "OTHER123")
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(wrongRoot, "TEST1234", now)
            is NiuKqiWheelRealtimeParse.IdentityMismatch)

        assertNull(NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(validFront, validRear, status = 1), "TEST1234", now,
        ))
        assertNull(NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(validFront, validRear, status = "bad"), "TEST1234", now,
        ))
        assertNull(NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(validFront, validRear, status = true), "TEST1234", now,
        ))
        val offline = realtimeEnvelope(validFront, validRear)
        offline.getJSONObject("data").put("ss_online_sta", 0)
        assertNotNull(NiuKqiCloud.parseWheelRealtimeEnvelope(offline, "TEST1234", now))
        val online = realtimeEnvelope(validFront, validRear)
        online.getJSONObject("data").put("ss_online_sta", 1)
        assertNotNull(NiuKqiCloud.parseWheelRealtimeEnvelope(online, "TEST1234", now))
        val invalidNestedStatus = realtimeWheel(
            2.2, 15, now / 1_000L, paired = "maybe", connected = true,
        )
        assertNull(NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(invalidNestedStatus, validRear), "TEST1234", now,
        )?.frontPressureBar)
    }

    @Test fun wheelRealtimeFallbackOutcomeRejectsMalformedStatusAndBothUnpaired() {
        val validFront = realtimeWheel(2.2, 25, now / 1_000L, paired = true, connected = true)
        val validRear = realtimeWheel(2.4, 26, now / 1_000L, paired = true, connected = true)
        val missingStatus = realtimeEnvelope(validFront, validRear).apply { remove("status") }
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(missingStatus, "TEST1234", now)
            is NiuKqiWheelRealtimeParse.Unusable)
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(
            realtimeEnvelope(validFront, validRear, status = "bad"), "TEST1234", now,
        ) is NiuKqiWheelRealtimeParse.Unusable)
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(
            realtimeEnvelope(validFront, validRear, status = true), "TEST1234", now,
        ) is NiuKqiWheelRealtimeParse.Unusable)
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(
            realtimeEnvelope(validFront, validRear, status = 1131), "TEST1234", now,
        ) is NiuKqiWheelRealtimeParse.Unusable)
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(
            JSONObject().put("status", 0), "TEST1234", now,
        ) is NiuKqiWheelRealtimeParse.NoSupportedReadings)
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(
            JSONObject().put("status", 0).put("data", JSONObject.NULL), "TEST1234", now,
        ) is NiuKqiWheelRealtimeParse.NoSupportedReadings)
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(
            JSONObject().put("status", 0).put("data", JSONObject()), "TEST1234", now,
        ) is NiuKqiWheelRealtimeParse.NoSupportedReadings)
        val invalidFront = realtimeWheel(true, "NaN", now / 1_000L, paired = true, connected = true)
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(
            realtimeEnvelope(invalidFront, null), "TEST1234", now,
        ) is NiuKqiWheelRealtimeParse.NoSupportedReadings)
        val bothUnpaired = realtimeEnvelope(
            realtimeWheel(2.2, 25, now / 1_000L, paired = false, connected = true),
            realtimeWheel(2.4, 26, now / 1_000L, paired = false, connected = true),
        )
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(bothUnpaired, "TEST1234", now)
            is NiuKqiWheelRealtimeParse.Unusable)
        val malformedNested = realtimeWheel(2.2, 25, now / 1_000L, paired = "maybe", connected = true)
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(
            realtimeEnvelope(malformedNested, null), "TEST1234", now,
        ) is NiuKqiWheelRealtimeParse.Unusable)
        val wrongTopSnNoData = JSONObject().put("status", 0).put("sn", "OTHER123")
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(wrongTopSnNoData, "TEST1234", now)
            is NiuKqiWheelRealtimeParse.IdentityMismatch)
        assertTrue(NiuKqiCloud.parseWheelRealtimeResult(
            realtimeEnvelope(validFront, validRear, sn = "OTHER123"), "TEST1234", now,
        ) is NiuKqiWheelRealtimeParse.IdentityMismatch)
    }

    @Test fun cloudUserAgentMatchesExactDomesticAndOverseasHosts() {
        val domesticAgent =
            "manager/5.12.2 (android; Pixel 8 14);lang=zh-CN;clientIdentifier=Domestic;timezone=Asia/Shanghai"
        val overseasAgent =
            "manager/5.12.2 (android; Pixel 8 14);lang=zh-CN;clientIdentifier=Overseas;timezone=Asia/Shanghai"
        val domestic = NiuKqiCloudSession("test-session-token", NiuKqiRegion.DOMESTIC, "test-app")
        val overseas = NiuKqiCloudSession("test-session-token", NiuKqiRegion.OVERSEAS, "test-app")

        assertEquals(domesticAgent, NiuKqiCloud.userAgentForHost("account.niu.com"))
        assertEquals(domesticAgent, NiuKqiCloud.userAgentForHost("app-api.niu.com"))
        assertEquals(domesticAgent, NiuKqiCloud.userAgentForHost("ACCOUNT.NIU.COM"))
        assertEquals(domesticAgent, NiuKqiCloud.userAgentForHost("App-Api.Niu.Com"))
        assertEquals(domesticAgent, NiuKqiCloud.userAgentForUrl(
            domestic.region.accountHost + "v3/api/oauth2/token",
        ))
        assertEquals(domesticAgent, NiuKqiCloud.userAgentForUrl(
            NiuKqiCloud.wheelRealtimeUrl(domestic, "TEST1234")!!,
        ))
        assertEquals(domesticAgent, NiuKqiCloud.userAgentForUrl(
            NiuKqiCloud.wheelInfoUrl(domestic, "TEST1234")!!,
        ))
        assertEquals(domesticAgent, NiuKqiCloud.userAgentForUrl(
            NiuKqiCloud.batteryInfoUrl(domestic, "TEST1234")!!,
        ))

        assertEquals(overseasAgent, NiuKqiCloud.userAgentForHost("account-fk.niu.com"))
        assertEquals(overseasAgent, NiuKqiCloud.userAgentForHost("app-api-fk.niu.com"))
        assertEquals(overseasAgent, NiuKqiCloud.userAgentForUrl(
            overseas.region.accountHost + "v3/api/oauth2/token",
        ))
        assertEquals(overseasAgent, NiuKqiCloud.userAgentForUrl(
            NiuKqiCloud.wheelRealtimeUrl(overseas, "TEST1234")!!,
        ))
        assertEquals(overseasAgent, NiuKqiCloud.userAgentForUrl(
            NiuKqiCloud.wheelInfoUrl(overseas, "TEST1234")!!,
        ))
        assertEquals(overseasAgent, NiuKqiCloud.userAgentForUrl(
            NiuKqiCloud.batteryInfoUrl(overseas, "TEST1234")!!,
        ))

        for (lookalike in listOf(
            "account.niu.com.evil.test",
            "evil-account.niu.com",
            "app-api.niu.com.evil.test",
            "evil.app-api.niu.com",
            "account.niu.com.",
            "www.niu.com",
            "",
            null,
        )) {
            assertEquals(lookalike.toString(), overseasAgent, NiuKqiCloud.userAgentForHost(lookalike))
        }
        assertEquals(overseasAgent, NiuKqiCloud.userAgentForUrl("not a url"))
        assertEquals(overseasAgent, NiuKqiCloud.userAgentForUrl(
            "https://account.niu.com.evil.test/v3/api/oauth2/token",
        ))
    }

    @Test fun dedicatedNoteUsesSensorTimestampsAndHistoricalMarkerAndFallbackPolicyIsNarrow() {
        val now = 1_700_000_000_000L
        val fresh = NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.2, 25, (now - 15_000L) / 1_000L, paired = true, connected = true),
                realtimeWheel(2.4, 26, (now - 15_000L) / 1_000L, paired = true, connected = true),
            ),
            "TEST1234", now,
        )!!
        val freshNote = niuWheelNoteForSelection("base", fresh, true, true, now)
        assertEquals(NiuLoc.template("云端胎压胎温更新于 {1} 秒前", 15), freshNote)

        val historical = NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.15, 0, (now - 70_000L) / 1_000L, paired = true, connected = false),
                realtimeWheel(2.23, 12, (now - 90_000L) / 1_000L, paired = true, connected = false),
            ),
            "TEST1234", now,
        )!!
        val historicalNote = niuWheelNoteForSelection("base", historical, true, false, now)
        assertFalse(historicalNote.startsWith("~"))
        assertTrue(historicalNote.contains("当前为最近一次传感器读数"))
        assertTrue(historicalNote.contains(NiuLoc.template("更新于 {1} 分钟前", 1)))
        assertEquals(niuWheelNoteForSelection("base", historical, false, true, now), historicalNote)
        val expired = niuWheelNoteForSelection(
            "base", historical, true, true, now + NiuKqiCloud.WHEEL_HISTORY_MAX_AGE_MS + 1L,
        )
        assertEquals(NIU_WHEEL_MISSING_NOTE, expired)

        val partial = NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.15, 0, now / 1_000L, paired = true, connected = true),
                null,
            ),
            "TEST1234", now,
        )!!
        assertEquals(NIU_WHEEL_MISSING_NOTE, niuWheelNoteForSelection("base", partial, true, false, now))
        val partialHistorical = NiuKqiCloud.parseWheelRealtimeEnvelope(
            realtimeEnvelope(
                realtimeWheel(2.15, 0, (now - 70_000L) / 1_000L, paired = true, connected = false),
                null,
            ),
            "TEST1234", now,
        )!!
        val partialHistoricalState = NiuKqiCloud.wheelDisplayState(partialHistorical, true, false, now)
        assertTrue(partialHistoricalState.frontHistorical)
        assertFalse(partialHistoricalState.backHistorical)
        assertEquals(
            NiuLoc.tr("当前为最近一次传感器读数，所选胎压胎温数据不完整"),
            niuWheelNoteForSelection("base", partialHistorical, true, false, now),
        )

        assertTrue(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("missing", httpCode = 404),
        ))
        assertTrue(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("method", httpCode = 405),
        ))
        assertTrue(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("gone", httpCode = 410),
        ))
        assertTrue(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("not implemented", httpCode = 501),
        ))
        assertTrue(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("unsupported status", httpCode = 200, cloudStatus = 404),
        ))
        assertTrue(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("unsupported body", httpCode = 200),
        ))
        assertTrue(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("unsupported", httpCode = 200, cloudStatus = 1),
        ))
        assertFalse(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("auth status", httpCode = 200, cloudStatus = 1131),
        ))
        assertFalse(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("auth status on missing route", httpCode = 404, cloudStatus = 1131),
        ))
        assertTrue(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("rate limit", httpCode = 200, cloudStatus = 20021),
        ))
        assertFalse(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("unauthorized", httpCode = 401),
        ))
        assertTrue(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("forbidden", httpCode = 403),
        ))
        assertFalse(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("auth required", authRequired = true),
        ))
        assertTrue(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("server error", httpCode = 500),
        ))
        assertTrue(NiuKqiCloud.wheelRealtimeFallbackAllowed(
            NiuKqiCloudError("network timeout"),
        ))
    }

    @Test fun optionsDefaultsGatingAndFormatting() {
        val defaults = NiuDashOptions()
        assertFalse(defaults.wheelPressure)
        assertFalse(defaults.wheelTemperature)
        assertFalse(niuDashWheelRequested(defaults))
        assertTrue(niuDashWheelRequested(defaults.copy(wheelPressure = true)))
        assertTrue(niuDashWheelRequested(defaults.copy(wheelTemperature = true)))
        assertEquals(defaults.effectiveMask, defaults.copy(wheelPressure = true, wheelTemperature = true).effectiveMask)
        assertTrue(niuDashCloudRequested(defaults))
        assertFalse(niuDashCloudRequested(defaults.copy(cloudSoc = false, cloudRange = false)))
        assertTrue(niuDashWheelRequested(defaults.copy(mask = 0, cloudSoc = false, cloudRange = false,
            wheelPressure = true)))
        assertEquals("2.2", niuDashFormatPressureBar(2.24))
        assertEquals("—", niuDashFormatPressureBar(null))
        assertEquals("15", niuDashFormatWheelTemperatureC(15.2))
        assertEquals("0", niuDashFormatWheelTemperatureC(0.0))
        assertEquals("-5", niuDashFormatWheelTemperatureC(-5.0))
        assertEquals("—", niuDashFormatWheelTemperatureC(Double.NaN))
        val sanitized = niuDashSanitize(defaults.copy(
            mode = NIU_DASH_MODE_NIGHT, scene = NIU_DASH_SCENE_SUNSET,
            wheelPressure = true, wheelTemperature = false,
        ))
        assertTrue(sanitized.wheelPressure)
        assertFalse(sanitized.wheelTemperature)
        assertEquals(NIU_DASH_MODE_NIGHT, sanitized.mode)
        assertEquals(NIU_DASH_SCENE_SUNSET, sanitized.scene)
        val both = niuDashSanitize(sanitized.copy(wheelTemperature = true))
        assertTrue(both.wheelPressure && both.wheelTemperature)
    }

    @Test fun newWheelStringsHaveDistinctEnglishTranslations() {
        val previous = java.util.Locale.getDefault()
        try {
            java.util.Locale.setDefault(java.util.Locale.US)
            assertEquals("Tire pressure", NiuLoc.tr("胎压"))
            assertEquals("Tire temperature", NiuLoc.tr("胎温"))
            assertEquals("F", NiuLoc.tr("前"))
            assertEquals("R", NiuLoc.tr("后"))
            assertTrue(NiuLoc.tr("胎压和胎温来自小牛云端，需要登录小牛账号并绑定车辆，且车辆传感器支持并由云端提供数据。")
                .contains("NIU cloud"))
            val englishAge = NiuLoc.template("云端胎压胎温更新于 {1} 秒前", 15)
            assertEquals("Tire pressure and temperature cloud data updated 15 s ago", englishAge)
            assertEquals(englishAge, NiuLoc.tr(niuWheelAgeNote(15_000L)))
            val historical = NiuLoc.template(
                "当前为最近一次传感器读数，前轮{1}，后轮{2}",
                NiuLoc.template("更新于 {1} 秒前", 70),
                NiuLoc.template("更新于 {1} 分钟前", 2),
            )
            assertEquals(
                "Showing the most recent sensor readings. Front updated 70 s ago. Rear updated 2 min ago.",
                historical,
            )
            assertEquals(
                "updated 3 h ago",
                NiuLoc.template("更新于 {1} 小时前", 3),
            )
            assertEquals(
                "Tire pressure and temperature cloud data updated 2 d ago",
                NiuLoc.template("云端胎压胎温更新于 {1} 天前", 2),
            )
            val partialHistorical = NiuLoc.tr("当前为最近一次传感器读数，所选胎压胎温数据不完整")
            assertEquals(
                "Showing the most recent sensor readings. Some selected tire pressure or temperature data is missing.",
                partialHistorical,
            )
            assertFalse(historical.contains(":") || historical.contains(";"))
            assertFalse(partialHistorical.contains(":") || partialHistorical.contains(";"))
            assertFalse(englishAge.contains(":") || englishAge.contains(";"))
        } finally {
            java.util.Locale.setDefault(previous)
        }
    }

    @Test fun wheelCloudSingleflightCadenceGenerationAndIndependentErrors() {
        NiuDashCloud.invalidate()
        val session = NiuKqiCloudSession("test-session-token", NiuKqiRegion.DOMESTIC, "test-app")
        NiuDashCloud.bind(session, "TEST1234", "label")
        val first = NiuDashCloud.view(
            1_000L, visible = true, credentialLabel = "label",
            batteryRequested = false, wheelRequested = true,
        )
        assertNull(first.attempt)
        assertNull(first.info)
        assertNotNull(first.wheelAttempt)
        assertEquals(NIU_WHEEL_LOADING_NOTE, first.wheelNote)
        val duplicate = NiuDashCloud.view(
            1_100L, visible = true, credentialLabel = "label",
            batteryRequested = false, wheelRequested = true,
        )
        assertNull(duplicate.wheelAttempt)
        val wallNow = 1_700_000_000_000L
        val wheelInfo = NiuKqiWheelInfo(
            frontPressureBar = NiuKqiWheelReading(2.2, wallNow - 2_000L),
            backTemperatureC = NiuKqiWheelReading(15.0, wallNow - 2_000L),
        )
        NiuDashCloud.finishWheels(first.wheelAttempt!!, Result.success(wheelInfo), 1_200L)
        val ready = NiuDashCloud.view(
            3_200L, visible = true, credentialLabel = "label",
            batteryRequested = false, wheelRequested = true, wallNowMs = wallNow,
        )
        assertEquals(wheelInfo, ready.wheelInfo)
        assertEquals(NiuLoc.template("云端胎压胎温更新于 {1} 秒前", 2), ready.wheelNote)
        val beforeDue = NiuDashCloud.view(
            30_999L, visible = true, credentialLabel = "label",
            batteryRequested = false, wheelRequested = true,
        )
        assertNull(beforeDue.wheelAttempt)
        val due = NiuDashCloud.view(
            31_000L, visible = true, credentialLabel = "label",
            batteryRequested = false, wheelRequested = true,
        )
        assertNotNull(due.wheelAttempt)
        val expired = NiuDashCloud.view(
            1_200L + NIU_CLOUD_MAX_AGE_MS + 1L, visible = true, credentialLabel = "label",
            batteryRequested = false, wheelRequested = true,
        )
        assertNull(expired.wheelInfo)
        assertEquals(NIU_WHEEL_LOADING_NOTE, expired.wheelNote)

        // Battery and tire errors are independent; a late result for an old binding is discarded.
        NiuDashCloud.invalidate()
        NiuDashCloud.bind(session, "TEST1234", "label")
        val both = NiuDashCloud.view(
            10_000L, visible = true, credentialLabel = "label",
            batteryRequested = true, wheelRequested = true,
        )
        assertNotNull(both.attempt)
        assertNotNull(both.wheelAttempt)
        NiuDashCloud.finish(both.attempt!!, Result.failure(NiuKqiCloudError("battery failure")), 10_100L)
        NiuDashCloud.finishWheels(both.wheelAttempt!!, Result.success(wheelInfo), 10_100L)
        val independent = NiuDashCloud.view(
            11_000L, visible = true, credentialLabel = "label",
            batteryRequested = true, wheelRequested = true,
        )
        assertNull(independent.info)
        assertEquals(NIU_CLOUD_UNAVAILABLE_NOTE, independent.note)
        assertEquals(wheelInfo, independent.wheelInfo)

        NiuDashCloud.bind(session, "OTHER5678", "label")
        NiuDashCloud.finishWheels(both.wheelAttempt, Result.success(wheelInfo), 12_000L)
        val afterRebind = NiuDashCloud.view(
            12_100L, visible = true, credentialLabel = "label",
            batteryRequested = false, wheelRequested = true,
        )
        assertNull(afterRebind.wheelInfo)
        assertNotNull(afterRebind.wheelAttempt)
        NiuDashCloud.invalidate()
    }

    @Test fun wheelStripDisabledOneBothAndAllAspectRatiosStayInsideBounds() {
        val sizes = listOf(
            800 to 260, 800 to 336, 480 to 192, 480 to 272,
            320 to 240, 360 to 360, 1024 to 600,
        )
        for ((outputW, outputH) in sizes) {
            for (compensation in listOf(
                NiuAspectCompensation.NONE,
                NiuAspectCompensation(true, 125, 100),
                NiuAspectCompensation(true, 100, 125),
            )) {
                val (logicalW, logicalH) = niuDashLogicalSize(outputW, outputH, compensation)
                val ratio = logicalW / logicalH
                val layout = niuDashLayoutFor(ratio)
                val small = ratio < 1.5f
                val scale = if (small) logicalW / 345f else logicalH / (if (layout == NiuDashLayout.WIDE) 260f else 420f)
                val W = logicalW / scale
                val H = logicalH / scale
                val compact = niuDashCompactWide(ratio, logicalH)
                assertNull(niuDashWheelStripLayout(W, H, layout, false, false, compact))
                for ((pressure, temperature) in listOf(true to false, false to true, true to true)) {
                    val strip = niuDashWheelStripLayout(W, H, layout, pressure, temperature, compact)
                    assertNotNull(strip)
                    strip!!
                    assertTrue(strip.left >= 0f && strip.right <= W && strip.left < strip.right)
                    assertTrue(strip.top >= 0f && strip.bottom <= H && strip.top < strip.bottom)
                    assertEquals(pressure, strip.pressureVisible)
                    assertEquals(temperature, strip.temperatureVisible)
                    assertTrue(strip.footerInset > 0f)
                }
            }
        }
    }

    @Test fun compactBoundaryGeometryKeepsDialAboveFooterAndBands() {
        // Virtual square 345x288 with BMS rows and side SOC must leave readable dial and no band overlap.
        val squareH = 288f
        val rowShift = 36f
        val bandTop = squareH - 87f - 18f - rowShift
        val sideY = bandTop - 17f
        val top = 34f
        val plateLimit = bandTop - 4f
        val arcLimit = sideY - 15f
        val radius = maxOf(34f, minOf(116f, minOf((plateLimit - top) / 1.579f, (arcLimit - top) / 1.246f)))
        val cy = maxOf(top + radius, minOf(164f, minOf(plateLimit - 0.579f * radius, arcLimit - 0.246f * radius)))
        assertTrue(cy - radius >= top - 0.01f)
        assertTrue(cy + 0.579f * radius <= plateLimit + 0.01f)
        assertTrue(cy + 0.246f * radius <= arcLimit + 0.01f)
        assertTrue(radius >= 45f)
        assertTrue(sideY + 13f <= bandTop)

        // Virtual small 345x230 with BMS rows keeps values above relocated footer.
        for (smallH in listOf(230f, 255f, 288f)) {
            val smallShift = maxOf(30f, 278f - smallH)
            val valueBaseline = 205f - smallShift
            val footerLineY = smallH - 30f - 39f
            assertTrue(valueBaseline <= footerLineY - 4f + 0.01f)
            val contentBottom = 181f - smallShift - 16f
            val smallRadius = maxOf(34f, minOf(76f, (contentBottom - 34f) / 1.579f))
            val smallCy = maxOf(34f + smallRadius, minOf(120f, contentBottom - 0.579f * smallRadius))
            assertTrue(smallCy + 0.579f * smallRadius <= contentBottom + 0.01f)
            assertTrue(smallCy - smallRadius >= 34f - 0.01f)
        }

        // Standard width range and mask off dial stay above footer/band.
        for (standardW in listOf(630f, 735f, 945f)) {
            val radius = maxOf(34f, minOf(202f, (309f - 34f) / 1.579f))
            val cy = maxOf(34f + radius, minOf(220f, 309f - 0.579f * radius))
            assertTrue(cy - radius >= 34f - 0.01f)
            assertTrue(cy + 0.579f * radius <= 309f + 0.01f)
            assertTrue(standardW > 0f)
        }
    }
}
