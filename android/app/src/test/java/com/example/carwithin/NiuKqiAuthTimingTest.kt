package com.example.carwithin

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.Locale

class NiuKqiAuthTimingTest {
    private lateinit var previousLocale: Locale

    @Before
    fun setUp() {
        previousLocale = Locale.getDefault()
        Locale.setDefault(Locale.SIMPLIFIED_CHINESE)
    }

    @After
    fun tearDown() {
        Locale.setDefault(previousLocale)
    }

    @Test
    fun measuredBluetooth20PacesAndUnknownFallsBackToAccount20() {
        assertTrue(NiuKqiAuthTimingPolicy.pacingApplies(20, 21))
        assertTrue(NiuKqiAuthTimingPolicy.pacingApplies(20, 20))
        assertFalse(NiuKqiAuthTimingPolicy.pacingApplies(21, 20))
        assertFalse(NiuKqiAuthTimingPolicy.pacingApplies(10, 20))
        assertTrue(NiuKqiAuthTimingPolicy.pacingApplies(null, 20))
        assertFalse(NiuKqiAuthTimingPolicy.pacingApplies(null, 21))
        assertFalse(NiuKqiAuthTimingPolicy.pacingApplies(null, 10))
    }

    @Test
    fun firstFrameWaitsUntilSubscriptionAgeIs125ms() {
        assertEquals(125L, NiuKqiAuthTimingPolicy.remainingFirstFrameDelayMs(1000L, 1000L))
        assertEquals(125L, NiuKqiAuthTimingPolicy.remainingFirstFrameDelayMs(1000L, null))
        assertEquals(65L, NiuKqiAuthTimingPolicy.remainingFirstFrameDelayMs(1060L, 1000L))
        assertEquals(1L, NiuKqiAuthTimingPolicy.remainingFirstFrameDelayMs(1124L, 1000L))
        assertEquals(0L, NiuKqiAuthTimingPolicy.remainingFirstFrameDelayMs(1125L, 1000L))
        assertEquals(0L, NiuKqiAuthTimingPolicy.remainingFirstFrameDelayMs(1500L, 1000L))
    }

    @Test
    fun secondFrameWaitsOnlyRemainingTimeAfterValidReply() {
        assertEquals(10L, NiuKqiAuthTimingPolicy.remainingSecondFrameDelayMs(2000L, 2000L))
        assertEquals(3L, NiuKqiAuthTimingPolicy.remainingSecondFrameDelayMs(2007L, 2000L))
        assertEquals(0L, NiuKqiAuthTimingPolicy.remainingSecondFrameDelayMs(2010L, 2000L))
        assertEquals(0L, NiuKqiAuthTimingPolicy.remainingSecondFrameDelayMs(2050L, 2000L))
        assertEquals(0L, NiuKqiAuthTimingPolicy.remainingSecondFrameDelayMs(2000L, null))
    }

    @Test
    fun replyKindWhitelistsOnlyExpectedHeaders() {
        assertEquals(NiuKqiAuthReplyKind.B4, niuKqiAuthReplyKind(byteArrayOf(0x01, 0xb4.toByte(), 0x00)))
        assertEquals(NiuKqiAuthReplyKind.V94, niuKqiAuthReplyKind(byteArrayOf(0x01, 0x94.toByte())))
        assertEquals(NiuKqiAuthReplyKind.D4, niuKqiAuthReplyKind(byteArrayOf(0x01, 0xd4.toByte())))
        assertEquals(NiuKqiAuthReplyKind.F4, niuKqiAuthReplyKind(byteArrayOf(0x01, 0xf4.toByte())))
        assertEquals(NiuKqiAuthReplyKind.OTHER, niuKqiAuthReplyKind(byteArrayOf(0x01, 0xa3.toByte())))
        assertEquals(NiuKqiAuthReplyKind.OTHER, niuKqiAuthReplyKind(byteArrayOf(0x02, 0xb4.toByte())))
        assertEquals(NiuKqiAuthReplyKind.OTHER, niuKqiAuthReplyKind(byteArrayOf(0x01)))
    }

    @Test
    fun unknownMeasuredVersionIsUnknownNotMatched() {
        val diagnostic = NiuKqiAuthDiagnostic(
            phase = NiuKqiAuthLogPhase.PREPARING,
            accountProtocolVersion = 20,
            measuredProtocolVersion = null,
            authProtocolVersion = 20,
            binding = NiuKqiAuthLogBinding.UNKNOWN,
        )
        assertEquals(NiuKqiAuthLogVersionState.UNKNOWN, diagnostic.versionState)
        val chinese = diagnostic.localizedText()
        assertTrue(chinese.contains("仪表实测 未知"))
        assertTrue(chinese.contains("版本未知"))
        assertTrue(chinese.contains("车辆/蓝牙未知"))
        assertFalse(chinese.contains("版本匹配"))
        assertFalse(chinese.contains("车辆/蓝牙匹配"))

        Locale.setDefault(Locale.US)
        val english = diagnostic.localizedText()
        assertTrue(english.startsWith("Vehicle auth diagnostic"))
        assertTrue(english.contains("Dashboard Unknown"))
        assertTrue(english.contains("Version Unknown"))
        assertFalse(english.contains("Version Matched"))
    }

    @Test
    fun knownMeasuredVersionReportsMatchOrMismatch() {
        val matched = NiuKqiAuthDiagnostic(
            phase = NiuKqiAuthLogPhase.FIRST_FRAME,
            accountProtocolVersion = 20,
            measuredProtocolVersion = 20,
            authProtocolVersion = 20,
            binding = NiuKqiAuthLogBinding.MATCHED,
        )
        assertEquals(NiuKqiAuthLogVersionState.MATCHED, matched.versionState)
        assertTrue(matched.localizedText().contains("版本匹配"))
        val mismatched = matched.copy(authProtocolVersion = 21, measuredProtocolVersion = 21)
        assertEquals(NiuKqiAuthLogVersionState.MISMATCHED, mismatched.versionState)
        assertTrue(mismatched.localizedText().contains("版本不一致"))
    }

    @Test
    fun diagnosticLineCarriesOnlyControlledFieldsAndExportsSafely() {
        val diagnostic = NiuKqiAuthDiagnostic(
            phase = NiuKqiAuthLogPhase.FINISHED,
            accountProtocolVersion = 20,
            measuredProtocolVersion = 20,
            authProtocolVersion = 20,
            binding = NiuKqiAuthLogBinding.MATCHED,
            subscriptionToFirstFrameMs = 125,
            writeToReplyMs = 8,
            replyToSecondFrameMs = 10,
            replyKind = NiuKqiAuthReplyKind.B4,
            outcome = NiuKqiAuthLogOutcome.REJECTED,
        )
        val line = diagnostic.localizedText()
        assertTrue(line.contains("阶段 结束"))
        assertTrue(line.contains("账号版 v20"))
        assertTrue(line.contains("仪表实测 v20"))
        assertTrue(line.contains("实际认证 v20"))
        assertTrue(line.contains("版本匹配"))
        assertTrue(line.contains("车辆/蓝牙匹配"))
        assertTrue(line.contains("订阅→首帧 125ms"))
        assertTrue(line.contains("发送→回复 8ms"))
        assertTrue(line.contains("回复→次帧 10ms"))
        assertTrue(line.contains("回复类型 B4"))
        assertTrue(line.contains("结果 明确拒绝"))
        for (forbidden in listOf("AA:BB:CC:DD:EE:01", "010203040506", "pass123", "secret", "BLE" + "rror")) {
            assertFalse(line.contains(forbidden))
        }
        val log = NiuBleDiagnosticLog()
        log.record(line)
        val exported = niuCompleteDiagnosticText(emptyList(), "test", 0, null, log.snapshot())
        assertTrue(exported != null && exported.contains(line))
    }

    @Test
    fun outcomesAndReplyKindsAreDistinct() {
        val base = NiuKqiAuthDiagnostic(
            phase = NiuKqiAuthLogPhase.FINISHED,
            accountProtocolVersion = 20,
            measuredProtocolVersion = 20,
            authProtocolVersion = 20,
            binding = NiuKqiAuthLogBinding.UNBOUND,
        )
        val outcomes = listOf(
            NiuKqiAuthLogOutcome.AUTHORIZED to "成功",
            NiuKqiAuthLogOutcome.REJECTED to "明确拒绝",
            NiuKqiAuthLogOutcome.ABNORMAL to "异常",
            NiuKqiAuthLogOutcome.TIMEOUT to "超时",
            NiuKqiAuthLogOutcome.DISCONNECTED to "断连",
            NiuKqiAuthLogOutcome.LOCAL_FAILURE to "本地失败",
        )
        for ((outcome, expected) in outcomes) {
            assertTrue(base.copy(outcome = outcome).localizedText().contains("结果 $expected"))
        }
        for ((kind, expected) in listOf(
            NiuKqiAuthReplyKind.B4 to "B4",
            NiuKqiAuthReplyKind.V94 to "94",
            NiuKqiAuthReplyKind.D4 to "D4",
            NiuKqiAuthReplyKind.F4 to "F4",
            NiuKqiAuthReplyKind.OTHER to "其他",
        )) {
            assertTrue(base.copy(replyKind = kind).localizedText().contains("回复类型 $expected"))
        }
        assertTrue(base.localizedText().contains("车辆/蓝牙未绑定"))
    }

    @Test
    fun englishLocalizationCoversNewDiagnosticLabels() {
        Locale.setDefault(Locale.US)
        assertEquals("Mismatch", NiuLoc.tr("不一致"))
        assertEquals("Other", NiuLoc.tr("其他"))
        assertEquals("Disconnected", NiuLoc.tr("断连"))
        assertEquals("Local failure", NiuLoc.tr("本地失败"))
        assertEquals("Valid reply", NiuLoc.tr("有效回复"))
        assertEquals("Second frame", NiuLoc.tr("次帧"))
        assertEquals("Finished", NiuLoc.tr("结束"))
        assertEquals("Vehicle authentication cancelled", NiuLoc.tr("车辆认证已取消"))
        assertEquals(
            "Vehicle credentials changed; authentication cancelled",
            NiuLoc.tr("车辆凭据已变化，认证已取消"),
        )
        val line = NiuKqiAuthDiagnostic(
            phase = NiuKqiAuthLogPhase.FINISHED,
            accountProtocolVersion = 20,
            measuredProtocolVersion = 20,
            authProtocolVersion = 20,
            binding = NiuKqiAuthLogBinding.MATCHED,
            subscriptionToFirstFrameMs = 125,
            writeToReplyMs = 8,
            replyToSecondFrameMs = 10,
            replyKind = NiuKqiAuthReplyKind.V94,
            outcome = NiuKqiAuthLogOutcome.TIMEOUT,
        ).localizedText()
        assertTrue(line.startsWith("Vehicle auth diagnostic"))
        assertTrue(line.contains("Phase Finished"))
        assertTrue(line.contains("Reply type 94"))
        assertTrue(line.contains("Result Timed out"))
        assertTrue(line.contains("Subscribe→first frame 125 ms"))
    }
}
