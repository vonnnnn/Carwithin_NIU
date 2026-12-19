package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuProfileSnapshotTest {
    private val fx = InstrumentModel.NIU_FX_PRO_2025
    private val nx = InstrumentModel.NIU_NX_PRO_2025

    private fun tuned(model: InstrumentModel) = NiuSettings.defaultFor(model).copy(
        width = 800,
        height = 260,
        preset = NiuPresetKind.CUSTOM,
        fps = 15,
        autoBitrate = false,
        fixedMbps = 2,
        quality = NiuQuality.SHARP,
        gopSeconds = 2,
        fragmentedWrite = true,
        fragmentDelayMs = 4,
        autoRefreshMs = 3000,
        refreshAfterMotion = false,
        checksum = false,
        spsLevel = 31,
        packetFormat = NiuPacketFormat.TIMESTAMP_COUNTDOWN,
        strictNavigation = true,
        heartbeatEnabled = false,
        heartbeatIntervalSeconds = 3,
        heartbeatTimeoutSeconds = 15,
        replyLogging = true,
        sourceFrameRate = NiuSourceFrameRate.FPS30,
        ipOverride = "10.0.0.9",
        connectionMode = NiuConnectionMode.PHONE_HOTSPOT,
        hotspotIpOverride = "192.168.43.1",
        configuredIpOverride = "172.16.1.1",
        wheelZoomEnabled = true,
        wheelInvert = true,
    )

    @Test fun wifiSnapshotRoundTripsAndIsIsolatedByModelAndMode() {
        val settings = tuned(fx)
        val snapshot = NiuProfileSnapshotCodec.snapshot(settings)
        val raw = NiuProfileSnapshotCodec.encodeWifi(snapshot, fx, NiuConnectionMode.PHONE_HOTSPOT)
        assertNotNull(raw)
        assertEquals(snapshot, NiuProfileSnapshotCodec.decodeWifi(raw, fx, NiuConnectionMode.PHONE_HOTSPOT))
        // 不跨车型
        assertNull(NiuProfileSnapshotCodec.decodeWifi(raw, nx, NiuConnectionMode.PHONE_HOTSPOT))
        // 不跨连接模式
        assertNull(NiuProfileSnapshotCodec.decodeWifi(raw, fx, NiuConnectionMode.DASHBOARD_WIFI))
        assertNotEquals(
            NiuProfileSnapshotCodec.keyWifi(fx, NiuConnectionMode.PHONE_HOTSPOT),
            NiuProfileSnapshotCodec.keyWifi(fx, NiuConnectionMode.DASHBOARD_WIFI),
        )
        assertNotEquals(
            NiuProfileSnapshotCodec.keyWifi(fx, NiuConnectionMode.PHONE_HOTSPOT),
            NiuProfileSnapshotCodec.keyWifi(nx, NiuConnectionMode.PHONE_HOTSPOT),
        )
    }

    @Test fun wifiSnapshotRejectsCorruptVersionModelAndOutOfBounds() {
        val settings = tuned(fx)
        val snapshot = NiuProfileSnapshotCodec.snapshot(settings)
        val raw = NiuProfileSnapshotCodec.encodeWifi(snapshot, fx, NiuConnectionMode.PHONE_HOTSPOT)!!
        assertNull(NiuProfileSnapshotCodec.decodeWifi(null, fx, NiuConnectionMode.PHONE_HOTSPOT))
        assertNull(NiuProfileSnapshotCodec.decodeWifi("not-json", fx, NiuConnectionMode.PHONE_HOTSPOT))
        assertNull(NiuProfileSnapshotCodec.decodeWifi(raw.replace("\"v\":1", "\"v\":99"), fx, NiuConnectionMode.PHONE_HOTSPOT))
        assertNull(NiuProfileSnapshotCodec.decodeWifi(raw.replace("\"fps\":15", "\"fps\":99"), fx, NiuConnectionMode.PHONE_HOTSPOT))
        assertNull(NiuProfileSnapshotCodec.decodeWifi(raw.replace("\"delay\":4", "\"delay\":-1"), fx, NiuConnectionMode.PHONE_HOTSPOT))
        assertNull(NiuProfileSnapshotCodec.decodeWifi(raw.replace("\"w\":800", "\"w\":9999"), fx, NiuConnectionMode.PHONE_HOTSPOT))
        assertNull(NiuProfileSnapshotCodec.decodeWifi(raw.replace("\"beatInt\":3", "\"beatInt\":9"), fx, NiuConnectionMode.PHONE_HOTSPOT))
        assertNull(NiuProfileSnapshotCodec.encodeWifi(snapshot.copy(fps = 99), fx, NiuConnectionMode.PHONE_HOTSPOT))
    }

    @Test fun applyWifiPreservesCurrentNetworkAndVehicleIdentity() {
        val current = tuned(fx)
        val snapshot = NiuProfileSnapshotCodec.snapshot(current).copy(
            width = 480,
            height = 192,
            fps = 30,
            fixedMbps = 4,
            quality = NiuQuality.ULTRA,
            packetFormat = NiuPacketFormat.COUNTDOWN,
            strictNavigation = false,
            heartbeatEnabled = true,
            sourceFrameRate = NiuSourceFrameRate.FPS60,
        )
        val restored = NiuProfileSnapshotCodec.applyWifi(snapshot, current)!!
        assertEquals(480, restored.width)
        assertEquals(192, restored.height)
        assertEquals(30, restored.fps)
        assertEquals(4, restored.fixedMbps)
        assertEquals(NiuQuality.ULTRA, restored.quality)
        assertEquals(NiuPacketFormat.COUNTDOWN, restored.packetFormat)
        assertFalse(restored.strictNavigation)
        assertTrue(restored.heartbeatEnabled)
        assertEquals(NiuSourceFrameRate.FPS60, restored.sourceFrameRate)
        // 网络与身份保持当前值
        assertEquals(current.connectionMode, restored.connectionMode)
        assertEquals(current.ipOverride, restored.ipOverride)
        assertEquals(current.hotspotIpOverride, restored.hotspotIpOverride)
        assertEquals(current.configuredIpOverride, restored.configuredIpOverride)
        assertEquals(current.wheelZoomEnabled, restored.wheelZoomEnabled)
        assertEquals(current.wheelInvert, restored.wheelInvert)
        assertEquals(current.nxPro2025, restored.nxPro2025)
        assertEquals(current.fxPro2025, restored.fxPro2025)
        assertNull(restored.validationMessage(fx))
    }

    @Test fun photoOptionsSnapshotIsIsolatedPerModelAndRejectsCorruption() {
        val wind = NiuPhotoOptions(
            model = NiuPhotoModel.WIND,
            values = mapOf(
                NiuPhotoField.WIDTH to 345,
                NiuPhotoField.HEIGHT to 255,
                NiuPhotoField.LIMIT to 9216,
                NiuPhotoField.FIRST to 40,
                NiuPhotoField.NEXT to 30,
                NiuPhotoField.INTERVAL to 300,
                NiuPhotoField.PAYLOAD to 501,
                NiuPhotoField.GROUP to 30,
            ),
            skipSame = true,
            adaptive = true,
            adaptiveTransfer = true,
            autoReconnect = false,
            stretchVideo = false,
            compensation = NiuAspectCompensation(true, 105, 95),
        )
        val raw = NiuProfileSnapshotCodec.encodePhoto(wind)
        assertNotNull(raw)
        assertEquals(wind, NiuProfileSnapshotCodec.decodePhoto(raw, NiuPhotoModel.WIND))
        assertNull(NiuProfileSnapshotCodec.decodePhoto(raw, NiuPhotoModel.PLAY))
        assertNotEquals(
            NiuProfileSnapshotCodec.keyPhoto(NiuPhotoModel.WIND),
            NiuProfileSnapshotCodec.keyPhoto(NiuPhotoModel.PLAY),
        )
        assertNull(NiuProfileSnapshotCodec.decodePhoto("not-json", NiuPhotoModel.WIND))
        assertNull(NiuProfileSnapshotCodec.decodePhoto(raw!!.replace("\"v\":1", "\"v\":2"), NiuPhotoModel.WIND))
        assertNull(NiuProfileSnapshotCodec.decodePhoto(raw.replace("\"WIDTH\":345", "\"WIDTH\":1"), NiuPhotoModel.WIND))
        assertNull(NiuProfileSnapshotCodec.decodePhoto(raw.replace("\"adaptive\":true", "\"adaptive\":1"), NiuPhotoModel.WIND))
        assertNull(NiuProfileSnapshotCodec.encodePhoto(wind.copy(values = wind.values + (NiuPhotoField.FIRST to 199))))
        // Snapshot stores no credentials or device identifiers.
        for (secret in listOf("password", "passphrase", "bleMac", "mac", "ssid", "token", "secret")) {
            assertFalse(raw.contains(secret, ignoreCase = true))
        }
    }

    @Test fun legacyPhotoSnapshotWithoutAdaptiveFlagsStillDecodesWithSwitchesOff() {
        val current = NiuPhotoOptions(
            model = NiuPhotoModel.WIND,
            values = mapOf(NiuPhotoField.WIDTH to 345, NiuPhotoField.INTERVAL to 300),
            skipSame = true,
            adaptive = true,
            adaptiveTransfer = true,
            autoReconnect = true,
        )
        val raw = NiuProfileSnapshotCodec.encodePhoto(current)!!
        val legacy = org.json.JSONObject(raw).apply {
            remove("adaptive")
            remove("adaptiveTransfer")
            remove("autoReconnect")
            remove("stretchVideo")
            remove("aspectEnabled")
            remove("aspectX")
            remove("aspectY")
        }.toString()
        assertFalse(legacy.contains("adaptive"))
        val decoded = NiuProfileSnapshotCodec.decodePhoto(legacy, NiuPhotoModel.WIND)
        assertNotNull(decoded)
        assertEquals("adaptive", false, decoded!!.adaptive)
        assertEquals("adaptiveTransfer", false, decoded.adaptiveTransfer)
        assertEquals("autoReconnect", false, decoded.autoReconnect)
        assertEquals(true, decoded.stretchVideo)
        assertEquals(NiuAspectCompensation(enabled = true), decoded.compensation)
        assertEquals(current[NiuPhotoField.INTERVAL], decoded[NiuPhotoField.INTERVAL])
    }

    @Test fun fxRecoveryIsBoundedDebouncedAndUserDriven() {
        val state = NiuBlackScreenRecoveryState(minimumSpacingMs = 2000)
        assertEquals(NiuRecoveryAction.REJECTED, state.request(0, running = true, isFxPro = false).action)
        assertEquals(NiuRecoveryAction.REJECTED, state.request(0, running = false, isFxPro = true).action)
        val first = state.request(1000, running = true, isFxPro = true)
        assertEquals(NiuRecoveryAction.KEYFRAME, first.action)
        assertTrue(first.message.contains("已写入不代表"))
        assertEquals(NiuRecoveryAction.REJECTED, state.request(1500, running = true, isFxPro = true).action)
        assertEquals(NiuRecoveryAction.DEEP_RECONNECT, state.request(3000, running = true, isFxPro = true).action)
        assertEquals(NiuRecoveryAction.REJECTED, state.request(9000, running = true, isFxPro = true).action)
        state.reset()
        assertEquals(NiuRecoveryAction.KEYFRAME, state.request(10000, running = true, isFxPro = true).action)
    }

    @Test fun explicitRefusalAsksToStopOtherProjectionsAndStopRetrying() {
        val message = NiuOccupancyMessages.refusalMessage(3)
        assertTrue(message.contains("占用"))
        assertTrue(message.contains("已停止自动重试"))
        assertTrue(message.contains("停止其它投屏"))
        assertTrue(message.contains("手动重试"))
        assertTrue(message.contains("若提示通道占用"))
        assertFalse(message.contains("通道可能被占用"))
        assertFalse(message.contains("状态 0"))
    }
}
