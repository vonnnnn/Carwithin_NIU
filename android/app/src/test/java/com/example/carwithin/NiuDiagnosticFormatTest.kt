package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.TimeZone

class NiuDiagnosticFormatTest {
    private val chinaTime = TimeZone.getTimeZone("Asia/Shanghai")

    @Test fun textUsesChronologicalCappedLogsAndChineseTimestamp() {
        val logs = (0 until 205).map { "log-$it" }
        val text = niuDiagnosticText(
            logsNewestFirst = logs,
            appVersion = "9.9.9",
            nowMillis = 0L,
            settingsSummary = "800×480 · 60 FPS",
            timeZone = chinaTime,
        )
        assertTrue(text.contains("应用版本：9.9.9"))
        assertTrue(text.contains("导出时间：1970-01-01 08:00:00"))
        assertTrue(text.contains("日志条数：200"))
        assertTrue(text.contains("小牛发送参数：800×480 · 60 FPS"))
        assertTrue(text.indexOf("log-199") < text.indexOf("log-0"))
        assertFalse(text.contains("log-200"))
        assertFalse(text.contains("log-204"))
    }

    @Test fun emptySnapshotIsClear() {
        val text = niuDiagnosticText(emptyList(), "1.0", 0L, timeZone = chinaTime)
        assertTrue(text.contains("日志条数：0"))
        assertTrue(text.contains("（暂无日志）"))
    }

    @Test fun exportedLogsIncludeDeviceModelAndSystemVersion() {
        val text = niuDiagnosticText(emptyList(), "1.0", 0L, timeZone = chinaTime)
        assertTrue(text.contains("设备型号："))
        assertTrue(text.contains("系统：Android"))
        assertTrue(text.contains("系统版本：Android"))
        val log = NiuBleDiagnosticLog()
        log.record("事件")
        val ble = log.snapshot().export("1.0", 0L)
        assertTrue(ble.contains("设备型号："))
        assertTrue(ble.contains("系统：Android"))
        assertTrue(ble.contains("系统版本：Android"))
        val trace = NiuPacketTrace.export(0L)
        assertTrue(trace.contains("设备型号："))
        assertTrue(trace.contains("系统版本：Android"))
    }

    @Test fun redactsNetworkIdentifiersButPreservesPort() {
        assertEquals("host [IP]:11119 ok", niuDiagnosticRedact("host 192.168.1.5:11119 ok"))
        assertEquals("mac [MAC] done", niuDiagnosticRedact("mac AA:BB:CC:DD:EE:FF done"))
        assertEquals(
            "uuid [UUID]",
            niuDiagnosticRedact("uuid 8ec94e30-f315-4f60-9fb8-838830daea50"),
        )
        assertTrue(niuDiagnosticRedact("v6 fe80::1").contains("[IP]"))
        assertEquals("v6 [IP]:443", niuDiagnosticRedact("v6 [fe80::1]:443"))
        assertEquals("time 12:34:56", niuDiagnosticRedact("time 12:34:56"))
    }

    @Test fun redactsSecretsAndCommonDeviceIds() {
        assertFalse(niuDiagnosticRedact("Authorization: Bearer abc.def").contains("Bearer"))
        assertFalse(niuDiagnosticRedact("token=abc123").contains("abc123"))
        assertFalse(niuDiagnosticRedact("password: hunter2").contains("hunter2"))
        assertFalse(niuDiagnosticRedact("SN: SN123456").contains("SN123456"))
        assertFalse(niuDiagnosticRedact("device_id: A1B2C3D4").contains("A1B2C3D4"))
        assertTrue(niuDiagnosticRedact("Authorization: Bearer abc.def").contains("[已隐藏]"))
    }

    @Test fun settingsSummaryHasEffectiveValuesAndNeverTheOverrideAddress() {
        val settings = NiuSettings(connectionMode = NiuConnectionMode.CONFIGURED_NETWORK,
            width = 800,
            height = 480,
            fps = 60,
            fixedMbps = 6,
            gopSeconds = 1,
            fragmentedWrite = true,
            fragmentDelayMs = 1,
            checksum = true,
            packetFormat = NiuPacketFormat.COUNTDOWN,
            ipOverride = "10.9.8.7",
        )
        val profile = StreamProfile(
            800, 480, 60, 6_000_000, 0,
            StreamProfile.Scale.FIT, StreamProfile.Codec.H264, 80,
            StreamProfile.Transport.NIU_TCP,
        )
        val summary = requireNotNull(niuDiagnosticSettingsSummary(settings, profile))
        assertTrue(summary.contains("800×480"))
        assertTrue(summary.contains("H.264 60 FPS"))
        assertTrue(summary.contains("6000 kbps"))
        assertTrue(summary.contains("GOP 1 s"))
        assertTrue(summary.contains("SPS 自动"))
        assertTrue(summary.contains("倒计数"))
        assertTrue(summary.contains("CRC16"))
        assertTrue(summary.contains("逐片 1 ms"))
        assertFalse(summary.contains("10.9.8.7"))
    }

    @Test fun timestampCountdownSummaryReportsFixedCrcAndSessionControls() {
        val settings = NiuSettings(connectionMode = NiuConnectionMode.CONFIGURED_NETWORK,
            width = 480,
            height = 192,
            fps = 15,
            fixedMbps = 1,
            packetFormat = NiuPacketFormat.TIMESTAMP_COUNTDOWN,
            checksum = false,
            strictNavigation = true,
            heartbeatEnabled = true,
            heartbeatIntervalSeconds = 3,
            heartbeatTimeoutSeconds = 10,
            replyLogging = false,
        )
        val profile = StreamProfile(
            480, 192, 15, 1_000_000, 0,
            StreamProfile.Scale.FIT, StreamProfile.Codec.H264, 80,
            StreamProfile.Transport.NIU_TIMESTAMP_COUNTDOWN_TCP,
        )
        val summary = requireNotNull(niuDiagnosticSettingsSummary(settings, profile))
        assertTrue(summary.contains("时间戳＋倒计数"))
        assertTrue(summary.contains("CRC16"))
        assertTrue(summary.contains("严格确认"))
        assertTrue(summary.contains("心跳 3 s"))
        assertTrue(summary.contains("超时 10 s"))
        val phone = NiuSettings.defaultFor(InstrumentModel.NIU_NXT_MASTER_2025).copy(connectionMode = NiuConnectionMode.PHONE_HOTSPOT, dashboardApRequested = false)
        val phoneSummary = requireNotNull(niuDiagnosticSettingsSummary(phone, profile))
        assertTrue(phoneSummary.contains("心跳关闭"))
        assertTrue(phoneSummary.contains("06/09 超时 8 s"))
        assertTrue(phoneSummary.contains("回包日志关"))
    }

    @Test fun nxP2pSummaryShowsStartupAndPeriodicHeartbeatForBothStrategies() {
        val settings = NiuSettings.defaultFor(InstrumentModel.NIU_OS_FIVE).copy(connectionMode = NiuConnectionMode.WIFI_DIRECT_P2P,
            packetFormat = NiuPacketFormat.COUNTDOWN,
            checksum = false,
            strictNavigation = false,
            heartbeatEnabled = true,
            heartbeatTimeoutSeconds = 30,
            replyLogging = true,
        )
        val profile = settings.toStreamProfile(InstrumentModel.NIU_OS_FIVE)
        val summary = requireNotNull(niuDiagnosticSettingsSummary(settings, profile))
        assertTrue(summary.contains("时间戳＋倒计数"))
        assertTrue(summary.contains("CRC16"))
        assertTrue(summary.contains("NX 直连 · 兼容启动"))
        assertTrue(summary.contains("主动心跳 2s"))
        assertTrue(summary.contains("无有效回包>30s 保护"))
        assertTrue(summary.contains("回包日志开"))
        assertEquals(NiuPacketFormat.COUNTDOWN, settings.packetFormat)
        assertFalse(settings.checksum)

        val strict = settings.copy(nxStartupStrategy = NiuNxStartupStrategy.STRICT)
        val strictSummary = requireNotNull(niuDiagnosticSettingsSummary(strict, strict.toStreamProfile(InstrumentModel.NIU_OS_FIVE)))
        assertTrue(strictSummary.contains("NX 直连 · 严格确认"))
        assertTrue(strictSummary.contains("主动心跳 2s"))
        assertTrue(strictSummary.contains("无有效回包>30s 保护"))
    }

    @Test fun timestampFormatReportsNoChecksumField() {
        val settings = NiuSettings(connectionMode = NiuConnectionMode.CONFIGURED_NETWORK,
            width = 800,
            height = 480,
            fragmentDelayMs = 3,
            packetFormat = NiuPacketFormat.TIMESTAMP,
        )
        val profile = StreamProfile(
            800, 480, 60, 6_000_000, 0,
            StreamProfile.Scale.FIT, StreamProfile.Codec.H264, 80,
            StreamProfile.Transport.NIU_NX2025_TCP,
        )
        val summary = requireNotNull(niuDiagnosticSettingsSummary(settings, profile))
        assertTrue(summary.contains("时间戳分片"))
        assertTrue(summary.contains("无校验字段"))
        assertTrue(summary.contains("逐片 3 ms"))
    }
}
