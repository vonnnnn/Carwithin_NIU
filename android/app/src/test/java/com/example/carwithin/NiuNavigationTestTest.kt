package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuNavigationTestTest {
    private val input = NiuNavigationInput(
        turnCode = 2,
        remainingMetres = 600,
        totalMetres = 2400,
        etaHour = 9,
        etaMinute = 35,
        nextRoad = "中山路",
    )

    @Test fun semanticFieldFamiliesUseTheExpectedKeys() {
        val v3 = niuNavigationFields(NiuNavigationFamily.DB_PNG_V3)
        assertEquals("db_navigation_text_turn_information", v3.turn)
        assertEquals("db_navigation_distance", v3.distance)
        assertEquals("db_navigation_rate", v3.rate)
        assertEquals("db_navigation_remain_mileage", v3.remainMileage)
        assertEquals("db_navigation_remain_min", v3.remainMin)
        assertEquals("db_navigation_name", v3.name)

        val k = niuNavigationFields(NiuNavigationFamily.DB_K_PNG_V3)
        assertEquals("db_k_navigation_turn", k.turn)
        assertEquals("db_k_navigation_distance", k.distance)
        assertEquals("db_k_navigation_remain_mileage", k.remainMileage)
        assertEquals("db_k_navigation_remain_min", k.remainMin)
        assertEquals("db_navigation_rate", k.rate)
        assertEquals("db_navigation_name", k.name)

        val v4 = niuNavigationFields(NiuNavigationFamily.ECU_PNG_V4)
        assertEquals("ecu_db_navigation_turn", v4.turn)
        assertEquals("ecu_db_navigation_distance", v4.distance)
        assertEquals("ecu_db_navigation_rate", v4.rate)
        assertEquals("ecu_db_navigation_remain_mileage", v4.remainMileage)
        assertEquals("ecu_db_navigation_remain_min", v4.remainMin)
        assertEquals("db_navigation_name", v4.name)
    }

    @Test fun twoFieldCompactContainsOnlyRotationAndDistance() {
        val assembled = niuNavigationAssemble(NiuNavigationFamily.DB_PNG_V3, input, compact = true)
        val preview = (assembled as NiuNavigationAssembly.Success).preview
        assertEquals(NiuNavigationTurn.LEFT, preview.turn)
        assertEquals(600, preview.remainingMetres)
        assertEquals(2, preview.fieldCount)
        val summary = preview.summary()
        assertTrue(summary.contains("db_navigation_text_turn_information=2"))
        assertTrue(summary.contains("db_navigation_distance=600"))
        assertFalse(summary.contains("db_navigation_rate"))
        assertFalse(summary.contains("db_navigation_name"))
    }

    @Test fun sixFieldExtendedComputesProgressDecametresAndEta() {
        val assembled = niuNavigationAssemble(NiuNavigationFamily.DB_K_PNG_V3, input, compact = false)
        val preview = (assembled as NiuNavigationAssembly.Success).preview
        assertEquals(6, preview.fieldCount)
        assertEquals(75, preview.progressPercent)
        assertEquals(60, preview.remainDecametres)
        assertEquals((9 shl 8) or 35, preview.etaEncoded)
        assertEquals("09:35", preview.etaLabel)
        assertEquals(60, preview.remainDecametres)
        assertEquals("中山路", preview.nextRoad)
        assertEquals(9, preview.nextRoadBytes)
        val summary = preview.summary()
        assertTrue(summary.contains("db_k_navigation_remain_mileage=60"))
        assertTrue(summary.contains("db_k_navigation_remain_min=0x0923"))
        assertTrue(summary.contains("db_navigation_name=\"中山路\""))
    }

    @Test fun zeroTotalDistanceProducesZeroProgress() {
        val preview = (niuNavigationAssemble(
            NiuNavigationFamily.ECU_PNG_V4,
            input.copy(totalMetres = 0),
            compact = false,
        ) as NiuNavigationAssembly.Success).preview
        assertEquals(0, preview.progressPercent)
        assertEquals(60, preview.remainDecametres)
    }

    @Test fun unicodeTruncationNeverSplitsACodePoint() {
        val cjk = "a" + "中".repeat(20)
        val truncated = niuNavigationTruncateUtf8(cjk, 32)
        assertEquals(31, truncated.toByteArray(Charsets.UTF_8).size)
        assertTrue(truncated.endsWith("中"))
        val emoji = "😀".repeat(9)
        val emojiBytes = niuNavigationTruncateUtf8(emoji, 32).toByteArray(Charsets.UTF_8)
        assertEquals(32, emojiBytes.size)
        assertEquals("😀".repeat(8), niuNavigationTruncateUtf8(emoji, 32))
    }

    @Test fun invalidTurnDistanceAndInconsistentRangeAreRejected() {
        fun failure(candidate: NiuNavigationInput): String =
            (niuNavigationAssemble(NiuNavigationFamily.DB_PNG_V3, candidate, compact = false)
                as NiuNavigationAssembly.Failure).reason

        assertTrue(failure(input.copy(turnCode = 9)).contains("转向码"))
        assertTrue(failure(input.copy(remainingMetres = -1)).contains("剩余距离"))
        assertTrue(failure(input.copy(totalMetres = 100, remainingMetres = 600)).contains("不能大于"))
        assertTrue(failure(input.copy(etaHour = 24)).contains("ETA"))
        assertTrue(failure(input.copy(etaMinute = 60)).contains("ETA"))
    }

    @Test fun localDiagnosticFixturesExerciseAssemblyAndValidation() {
        assertTrue(
            niuNavigationDiagnostic(
                NiuNavigationFamily.DB_PNG_V3, input, true, NiuNavigationFixture.SUCCESS,
            ) is NiuNavigationDiagnostic.Success,
        )
        val failed = niuNavigationDiagnostic(
            NiuNavigationFamily.DB_PNG_V3, input, false, NiuNavigationFixture.FAILURE,
        )
        assertTrue(failed is NiuNavigationDiagnostic.Failure)
        assertTrue((failed as NiuNavigationDiagnostic.Failure).reason.contains("转向码"))
        assertEquals(
            NiuNavigationDiagnostic.Timeout,
            niuNavigationDiagnostic(
                NiuNavigationFamily.DB_PNG_V3, input, true, NiuNavigationFixture.TIMEOUT,
            ),
        )
    }

    @Test fun hotspotStateMappingMatchesProviderContract() {
        assertEquals(NiuVehicleHotspotState.DISCONNECTED, niuVehicleHotspotState(0))
        assertEquals(NiuVehicleHotspotState.CONNECTING, niuVehicleHotspotState(1))
        assertEquals(NiuVehicleHotspotState.FAILED, niuVehicleHotspotState(2))
        assertEquals(NiuVehicleHotspotState.CONNECTED, niuVehicleHotspotState(3))
        assertEquals(NiuVehicleHotspotState.UNKNOWN, niuVehicleHotspotState(4))
        assertEquals(NiuVehicleHotspotState.UNKNOWN, niuVehicleHotspotState(9))
    }

    @Test fun projectionStatusDecoderAcceptsUnorderedTagsAndZeroPadding() {
        val decoded = niuDecodeProjectionStatus(
            projectionStatus(
                1 to byteArrayOf(192.toByte(), 168.toByte(), 43.toByte(), 2.toByte()),
                3 to byteArrayOf(3),
                2 to byteArrayOf(7),
                4 to byteArrayOf(1),
                5 to byteArrayOf(2),
                6 to byteArrayOf(3),
            ),
        )
        assertTrue(decoded is NiuProjectionStatusDecode.Decoded)
        val snapshot = (decoded as NiuProjectionStatusDecode.Decoded).snapshot
        assertEquals("192.168.43.2", snapshot.serverAddress.toString())
        assertEquals(7, snapshot.tcpRawStatus)
        assertEquals(NiuVehicleHotspotState.CONNECTED, snapshot.hotspotState)
    }

    @Test fun projectionStatusDecoderFailsClosedOnMalformedInput() {
        fun invalid(data: ByteArray): String =
            ((niuDecodeProjectionStatus(data) as NiuProjectionStatusDecode.Invalid).reason)

        assertTrue(invalid(ByteArray(39)).contains("40"))
        assertTrue(invalid(projectionStatus().also { it[0] = 'X'.code.toByte() }).contains("标识"))
        // NXT Hyper v20 reports prefix byte 0x05; the official parser ignores byte 2.
        val withPrefix = projectionStatus(
            1 to byteArrayOf(192.toByte(), 168.toByte(), 43.toByte(), 2.toByte()),
            2 to byteArrayOf(2),
            3 to byteArrayOf(3),
        ).also { it[2] = 5 }
        assertTrue(niuDecodeProjectionStatus(withPrefix) is NiuProjectionStatusDecode.Decoded)
        assertTrue(invalid(projectionStatus(3 to byteArrayOf(3), 7 to byteArrayOf(1))).contains("未知"))
        assertTrue(
            invalid(
                projectionStatus(
                    1 to byteArrayOf(192.toByte(), 168.toByte(), 43.toByte(), 2.toByte()),
                    2 to byteArrayOf(7),
                    2 to byteArrayOf(8),
                    3 to byteArrayOf(3),
                ),
            ).contains("重复"),
        )
        assertTrue(
            invalid(
                projectionStatus(
                    1 to byteArrayOf(192.toByte(), 168.toByte(), 43.toByte(), 2.toByte()),
                    2 to byteArrayOf(7),
                ),
            ).contains("缺少热点"),
        )
        val truncated = ByteArray(40).also {
            it[0] = 'N'.code.toByte()
            it[1] = 'W'.code.toByte()
            it[39] = 2
        }
        assertTrue(niuDecodeProjectionStatus(truncated) is NiuProjectionStatusDecode.Invalid)
        val garbage = projectionStatus(
            1 to byteArrayOf(192.toByte(), 168.toByte(), 43.toByte(), 2.toByte()),
            2 to byteArrayOf(7),
            3 to byteArrayOf(3),
        ).also { it[20] = 1 }
        assertTrue(invalid(garbage).contains("填充"))
    }

    private fun projectionStatus(vararg fields: Pair<Int, ByteArray>): ByteArray {
        val data = ByteArray(40)
        data[0] = 'N'.code.toByte()
        data[1] = 'W'.code.toByte()
        data[2] = 0
        var index = 3
        for ((tag, value) in fields) {
            data[index++] = tag.toByte()
            value.copyInto(data, index)
            index += value.size
        }
        return data
    }

    @Test fun learnedAddressIsReusableOnlyForSameReadyProviderGenerationAndMode() {
        val model = InstrumentModel.NIU_OS_FIVE
        assertTrue(
            niuLearnedAddressReusable(
                model, NiuConnectionMode.PHONE_HOTSPOT, model, NiuConnectionMode.PHONE_HOTSPOT,
                sameProvider = true, providerReady = true, generation = 4, learnedGeneration = 4,
            ),
        )
        assertFalse(
            niuLearnedAddressReusable(
                model, NiuConnectionMode.PHONE_HOTSPOT, model, NiuConnectionMode.PHONE_HOTSPOT,
                sameProvider = false, providerReady = true, generation = 4, learnedGeneration = 4,
            ),
        )
        assertFalse(
            niuLearnedAddressReusable(
                model, NiuConnectionMode.PHONE_HOTSPOT, model, NiuConnectionMode.PHONE_HOTSPOT,
                sameProvider = true, providerReady = false, generation = 4, learnedGeneration = 4,
            ),
        )
        assertFalse(
            niuLearnedAddressReusable(
                model, NiuConnectionMode.PHONE_HOTSPOT, model, NiuConnectionMode.PHONE_HOTSPOT,
                sameProvider = true, providerReady = true, generation = 5, learnedGeneration = 4,
            ),
        )
        assertFalse(
            niuLearnedAddressReusable(
                model, NiuConnectionMode.CONFIGURED_NETWORK, model, NiuConnectionMode.PHONE_HOTSPOT,
                sameProvider = true, providerReady = true, generation = 4, learnedGeneration = 4,
            ),
        )
    }

    @Test fun projectionAddressNeedsFreshGenerationConnectedAndLocalSubnet() {
        val local = NiuSubnetInterface(
            "ap0", requireNotNull(NiuIpv4.parse("192.168.43.1")), 24,
        )
        val info = NiuVehicleProjectionInfo(
            serverAddress = requireNotNull(NiuIpv4.parse("192.168.43.2")),
            hotspotState = NiuVehicleHotspotState.CONNECTED,
            tcpReady = true,
        )
        val valid = niuValidateVehicleProjection(
            info, NiuConnectionMode.PHONE_HOTSPOT, 7, 7, listOf(local),
        )
        assertTrue(valid is NiuVehicleAddressResult.Valid)

        val stale = niuValidateVehicleProjection(
            info, NiuConnectionMode.PHONE_HOTSPOT, 6, 7, listOf(local),
        )
        assertTrue((stale as NiuVehicleAddressResult.Rejected).reason.contains("过期"))

        val disconnected = niuValidateVehicleProjection(
            info.copy(hotspotState = NiuVehicleHotspotState.CONNECTING),
            NiuConnectionMode.PHONE_HOTSPOT, 7, 7, listOf(local),
        )
        assertTrue((disconnected as NiuVehicleAddressResult.Rejected).reason.contains("连接中"))

        val notReady = niuValidateVehicleProjection(
            info.copy(tcpReady = false), NiuConnectionMode.PHONE_HOTSPOT, 7, 7, listOf(local),
        )
        assertTrue((notReady as NiuVehicleAddressResult.Rejected).reason.contains("尚未就绪"))

        val otherSubnet = niuValidateVehicleProjection(
            info.copy(serverAddress = requireNotNull(NiuIpv4.parse("10.0.0.2"))),
            NiuConnectionMode.CONFIGURED_NETWORK, 7, 7, listOf(local),
        )
        assertTrue((otherSubnet as NiuVehicleAddressResult.Rejected).reason.contains("同一网段"))

        val self = niuValidateVehicleProjection(
            info.copy(serverAddress = requireNotNull(NiuIpv4.parse("192.168.43.1"))),
            NiuConnectionMode.PHONE_HOTSPOT, 7, 7, listOf(local),
        )
        assertTrue((self as NiuVehicleAddressResult.Rejected).reason.contains("相同"))

        val wrongMode = niuValidateVehicleProjection(
            info, NiuConnectionMode.DASHBOARD_WIFI, 7, 7, listOf(local),
        )
        assertTrue((wrongMode as NiuVehicleAddressResult.Rejected).reason.contains("仅适用于"))
    }
}
