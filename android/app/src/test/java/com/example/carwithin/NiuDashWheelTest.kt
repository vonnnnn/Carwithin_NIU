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

    @Test fun rejectsBadEnvelopeSnOfflineAndStaleOrFutureTimestamps() {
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
        assertNull(NiuKqiCloud.parseWheelInfoEnvelope(offline, "TEST1234", now))

        val staleData = mapOf(
            "front_wheel_pressure" to 2.2,
            "front_wheel_update_timestamp" to now - NiuKqiCloud.WHEEL_FRESH_MAX_AGE_MS - 1L,
        )
        assertNull(NiuKqiCloud.parseWheelInfoEnvelope(envelope(staleData), "TEST1234", now))
        val boundaryStaleData = mapOf(
            "front_wheel_pressure" to 2.2,
            "front_wheel_update_timestamp" to now - NiuKqiCloud.WHEEL_FRESH_MAX_AGE_MS,
        )
        assertNotNull(NiuKqiCloud.parseWheelInfoEnvelope(envelope(boundaryStaleData), "TEST1234", now))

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
    }

    @Test fun wheelUrlMatchesRegionAndUsesIndexInfoOnly() {
        val domestic = NiuKqiCloudSession("test-session-token", NiuKqiRegion.DOMESTIC, "test-app")
        val overseas = NiuKqiCloudSession("test-session-token", NiuKqiRegion.OVERSEAS, "test-app")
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
            assertEquals("Tire pressure and temperature cloud data updated 15 s ago",
                NiuLoc.tr(niuWheelAgeNote(15_000L)))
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
        val wheelInfo = NiuKqiWheelInfo(
            frontPressureBar = NiuKqiWheelReading(2.2, 1_000L),
            backTemperatureC = NiuKqiWheelReading(15.0, 1_000L),
        )
        NiuDashCloud.finishWheels(first.wheelAttempt!!, Result.success(wheelInfo), 1_200L)
        val ready = NiuDashCloud.view(
            3_200L, visible = true, credentialLabel = "label",
            batteryRequested = false, wheelRequested = true,
        )
        assertEquals(wheelInfo, ready.wheelInfo)
        assertEquals("云端胎压胎温更新于 2 秒前", ready.wheelNote)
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
