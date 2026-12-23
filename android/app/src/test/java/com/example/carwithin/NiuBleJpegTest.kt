package com.example.carwithin

import java.io.ByteArrayOutputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuBleJpegTest {
    @Test fun windPresetRejectsMismatchedOrOversizeImages() {
        val settings = NiuPhotoOptions(NiuPhotoModel.PLAY).applyTo(NiuBleSettings())
        assertTrue(niuWindPhotoValid(jpeg(), settings))
        assertFalse(niuWindPhotoValid(jpeg(width = 480, height = 272), settings))
        assertFalse(niuWindPhotoValid(jpeg(includeEoi = false), settings))
        assertFalse(niuWindPhotoValid(jpeg(entropy = ByteArray(3500)), settings))
        assertFalse(niuWindPhotoValid(jpeg(entropy = ByteArray(2000)), NiuPhotoOptions(values = mapOf(NiuPhotoField.LIMIT to 2000)).applyTo(settings)))
    }

    @Test fun photoPresetsKeepModelLimitsAndHonorManualOverrides() {
        val wind = NiuPhotoOptions()
        val play = NiuPhotoOptions(NiuPhotoModel.PLAY)
        assertTrue(wind.skipSame)
        assertFalse(play.skipSame)
        assertEquals(40, wind[NiuPhotoField.FIRST])
        assertEquals(50, play[NiuPhotoField.FIRST])
        assertEquals(9216, wind[NiuPhotoField.LIMIT])
        assertEquals(3500, play[NiuPhotoField.LIMIT])
        assertEquals(9216, NiuPhotoOptions(values = mapOf(NiuPhotoField.LIMIT to 9217))[NiuPhotoField.LIMIT])
        for (options in listOf(wind, play)) {
            val settings = options.applyTo(NiuBleSettings())
            assertEquals(options[NiuPhotoField.FIRST], settings.firstQuality)
            assertEquals(30, settings.subsequentQuality)
            assertEquals(501, settings.payloadLimit)
            assertFalse(options.adaptive)
            assertEquals(300L, options.intervalMs(11))
            assertEquals(listOf(300L, 400L, 500L), listOf(6, 7, 9).map(options.copy(adaptive = true)::intervalMs))
            val manual = options.copy(values = mapOf(NiuPhotoField.INTERVAL to 1500, NiuPhotoField.NEXT to 60))
            assertEquals(1500L, manual.intervalMs(9))
            assertEquals(60, manual.applyTo(settings).subsequentQuality)
        }
    }

    @Test fun customSizeAndShortcutsPreserveQualityAndModel() {
        assertEquals(listOf(4096, 6144, 9216), NiuPhotoModel.sizePresets)
        for (model in NiuPhotoModel.entries) {
            val defaults = NiuPhotoOptions(model)
            for (bytes in NiuPhotoModel.sizePresets + listOf(1024, 3500, 5487, 9217)) {
                val options = defaults.copy(values = mapOf(NiuPhotoField.LIMIT to bytes))
                val settings = options.applyTo(NiuBleSettings())
                assertEquals(if (bytes <= 9216) bytes else defaults[NiuPhotoField.LIMIT], settings.photoMaxBytes)
                assertEquals(defaults[NiuPhotoField.FIRST], settings.firstQuality)
                assertEquals(defaults[NiuPhotoField.NEXT], settings.subsequentQuality)
            }
        }
    }

    @Test fun localPacingAcceptsZeroAndSubtractsTimeSpentTransferring() {
        for (model in NiuPhotoModel.entries) {
            fun custom(ms: Int) = NiuPhotoOptions(model, mapOf(NiuPhotoField.INTERVAL to ms))
            fun defaultInterval(model: NiuPhotoModel) = model.initial(NiuPhotoField.INTERVAL).toLong()
            assertEquals(0L, custom(0).remainingDelayMs(10, 0L))
            assertEquals(0L, custom(0).remainingDelayMs(10, 500L))
            assertEquals(1L, custom(1).remainingDelayMs(10, 0L))
            assertEquals(20L, custom(100).remainingDelayMs(10, 80L))
            assertEquals(0L, custom(299).remainingDelayMs(10, 300L))
            assertEquals(defaultInterval(model), custom(-1).intervalMs(10))
            assertEquals(defaultInterval(model), custom(60001).intervalMs(10))
            assertEquals(200L, custom(0).copy(adaptive = true).intervalMs(10))
        }
    }

    @Test fun baseline345x255WithYuv420IsTheOnlyFullyCompatibleProfile() {
        val inspection = niuBleInspectJpeg(jpeg())
        assertTrue(inspection.detail, inspection.valid)
        assertEquals(345, inspection.width)
        assertEquals(255, inspection.height)
        assertEquals(8, inspection.precision)
        assertEquals(3, inspection.componentCount)
        assertEquals(NiuBleJpegSofBaseline, inspection.sofMarker)
        assertEquals(NiuBleJpegSampling.YUV420, inspection.sampling)
        assertTrue(inspection.hasSos)
        assertTrue(inspection.hasEoi)
        assertTrue(inspection.standardCompatible)
        assertEquals(NiuBleJpegStandardYuv420Bytes, niuBleAlignedYuv420Bytes(345, 255))

        val preflight = niuBleJpegPreflight(inspection, 345, 255, jpeg().size, 9 * 1024)
        assertTrue(preflight.sendable)
        assertTrue(preflight.standardCompatible)
        assertNull(preflight.blockReason)
        assertNull(preflight.advisory)
    }

    @Test fun yuv422AndYuv444AreParsedButNotCompatibleAtTheStandardSize() {
        val yuv422 = niuBleInspectJpeg(jpeg(sampling = byteArrayOf(0x21, 0x11, 0x11)))
        assertTrue(yuv422.valid)
        assertEquals(NiuBleJpegSampling.YUV422, yuv422.sampling)
        assertFalse(yuv422.standardCompatible)
        val block422 = niuBleJpegPreflight(yuv422, 345, 255, 1_000, 9 * 1024)
        assertFalse(block422.sendable)
        assertTrue(block422.blockReason!!.contains("4:2:0"))

        val yuv444 = niuBleInspectJpeg(jpeg(sampling = byteArrayOf(0x11, 0x11, 0x11)))
        assertTrue(yuv444.valid)
        assertEquals(NiuBleJpegSampling.YUV444, yuv444.sampling)
        assertFalse(yuv444.standardCompatible)
        val block444 = niuBleJpegPreflight(yuv444, 345, 255, 1_000, 9 * 1024)
        assertFalse(block444.sendable)
        assertTrue(block444.blockReason!!.contains("4:4:4"))
    }

    @Test fun progressiveSof2IsParsedAndBlocked() {
        val inspection = niuBleInspectJpeg(jpeg(sofMarker = 0xC2))
        assertTrue(inspection.valid)
        assertTrue(inspection.progressive)
        assertFalse(inspection.baseline)
        assertFalse(inspection.standardCompatible)
        val preflight = niuBleJpegPreflight(inspection, 345, 255, 1_000, 9 * 1024)
        assertFalse(preflight.sendable)
        assertTrue(preflight.blockReason!!.contains("渐进"))
    }

    @Test fun malformedLengthTruncationAndMissingEoiNeverParseAsCompatible() {
        val malformedLength = jpeg().also {
            it[4] = 0x7F
            it[5] = 0xFF.toByte()
        }
        val badLength = niuBleInspectJpeg(malformedLength)
        assertFalse(badLength.valid)
        assertNotNull(badLength.error)
        assertFalse(badLength.standardCompatible)

        val truncated = niuBleInspectJpeg(jpeg().copyOfRange(0, 18))
        assertFalse(truncated.valid)
        assertNotNull(truncated.error)
        assertFalse(truncated.standardCompatible)

        val noEoi = niuBleInspectJpeg(jpeg(includeEoi = false))
        assertFalse(noEoi.valid)
        assertTrue(noEoi.error!!.contains("EOI"))
        assertFalse(noEoi.standardCompatible)

        val noSos = niuBleInspectJpeg(jpeg(includeSos = false))
        assertFalse(noSos.valid)
        assertTrue(noSos.error!!.contains("SOS"))
    }

    @Test fun missingSoiNeverParsesAsCompatible() {
        val inspection = niuBleInspectJpeg(jpeg().also { it[0] = 0 })
        assertFalse(inspection.valid)
        assertTrue(inspection.error!!.contains("SOI"))
        val preflight = niuBleJpegPreflight(inspection, 345, 255, 1_000, 9 * 1024)
        assertFalse(preflight.sendable)
        assertFalse(preflight.standardCompatible)
    }

    @Test fun sosSegmentLengthMustBeExactlySixPlusTwoComponents() {
        val inspection = niuBleInspectJpeg(jpeg(sosLengthDelta = 1))
        assertFalse(inspection.valid)
        assertTrue(inspection.error!!.contains("SOS 段长度无效"))
    }

    @Test fun incompleteBaselineSosSelectorFailsClosed() {
        val inspection = niuBleInspectJpeg(
            jpeg(sosPayload = byteArrayOf(1, 1, 0, 0, 63, 0)),
        )
        assertFalse(inspection.valid)
        assertTrue(inspection.error!!.contains("基线扫描未包含全部分量"))
    }

    @Test fun duplicateSosSelectorsFailClosed() {
        val inspection = niuBleInspectJpeg(
            jpeg(sosPayload = byteArrayOf(3, 1, 0, 1, 0, 3, 0, 0, 63, 0)),
        )
        assertFalse(inspection.valid)
        assertTrue(inspection.error!!.contains("SOS 分量重复"))
    }

    @Test fun unknownSosComponentFailsClosed() {
        val inspection = niuBleInspectJpeg(
            jpeg(sosPayload = byteArrayOf(3, 1, 0, 2, 0, 9, 0, 0, 63, 0)),
        )
        assertFalse(inspection.valid)
        assertTrue(inspection.error!!.contains("SOS 分量不在 SOF 中"))
    }

    @Test fun invalidBaselineSpectralFieldsFailClosed() {
        val inspection = niuBleInspectJpeg(
            jpeg(sosPayload = byteArrayOf(3, 1, 0, 2, 0, 3, 0, 1, 63, 0)),
        )
        assertFalse(inspection.valid)
        assertTrue(inspection.error!!.contains("基线扫描参数无效"))
    }

    @Test fun emptyBaselineScanImmediatelyFollowedByEoiIsRejected() {
        val inspection = niuBleInspectJpeg(jpeg(entropy = ByteArray(0)))
        assertFalse(inspection.valid)
        assertTrue(inspection.error!!.contains("立即结束"))
    }

    @Test fun trailingGarbageAfterEoiIsRejected() {
        val inspection = niuBleInspectJpeg(jpeg() + byteArrayOf(0))
        assertFalse(inspection.valid)
        assertTrue(inspection.error!!.contains("尾随"))
    }

    @Test fun dimensionMismatchIsBlockedEvenWithAValidHeader() {
        val inspection = niuBleInspectJpeg(jpeg(width = 400, height = 300))
        assertTrue(inspection.valid)
        assertFalse(inspection.standardCompatible)
        val preflight = niuBleJpegPreflight(inspection, 345, 255, 1_000, 9 * 1024)
        assertFalse(preflight.sendable)
        assertTrue(preflight.blockReason!!.contains("尺寸不符"))
        assertTrue(preflight.blockReason!!.contains("400×300"))
    }

    @Test fun standardHeaderAgainstACustomTargetIsStillADimensionMismatch() {
        val inspection = niuBleInspectJpeg(jpeg())
        assertTrue(inspection.standardCompatible)
        val preflight = niuBleJpegPreflight(inspection, 400, 300, 1_000, 0)
        assertFalse(preflight.sendable)
        assertFalse(preflight.standardCompatible)
        assertTrue(preflight.blockReason!!.contains("尺寸不符"))
        assertTrue(preflight.blockReason!!.contains("345×255"))
    }

    @Test fun embeddedFakeSoiAndSofInAppSegmentIsIgnored() {
        val fakeHeader = byteArrayOf(
            0xFF.toByte(), 0xD8.toByte(),
            0xFF.toByte(), 0xC0.toByte(), 0x00, 0x11, 0x08,
            0x01, 0xE0.toByte(), 0x02, 0x80.toByte(), 0x03,
            0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01,
        )
        val inspection = niuBleInspectJpeg(jpeg(appPayload = fakeHeader))
        assertTrue(inspection.valid)
        assertEquals(345, inspection.width)
        assertEquals(255, inspection.height)
        assertTrue(inspection.standardCompatible)
    }

    @Test fun customResolutionIsUsableWithAnAdvisoryOnly() {
        val inspection = niuBleInspectJpeg(
            jpeg(width = 400, height = 300, sampling = byteArrayOf(0x21, 0x11, 0x11)),
        )
        assertTrue(inspection.valid)
        assertFalse(inspection.standardCompatible)
        val preflight = niuBleJpegPreflight(inspection, 400, 300, 5_000, 0)
        assertTrue(preflight.sendable)
        assertFalse(preflight.standardCompatible)
        assertNull(preflight.blockReason)
        assertTrue(preflight.advisory!!.contains("自定义尺寸"))
        assertTrue(preflight.advisory!!.contains("4:2:2"))
        val text = niuBleJpegPreflightText(preflight, channelAvailable = true, channelReason = "")
        assertTrue(text.contains("格式：可用"))
        assertTrue(text.contains("4:2:2"))
        assertEquals(182_400, niuBleAlignedYuv420Bytes(400, 300))
    }

    @Test fun standardNon420RetriesOnceAtLowerQualityAndAdoptsOnlyAMatchingHeader() {
        val original = jpeg(sampling = byteArrayOf(0x21, 0x11, 0x11))
        val retried = jpeg()
        val calls = mutableListOf<Int>()
        val result = niuBleRetryStandardJpeg(original, quality = 70, maxBytes = 9 * 1024) { quality ->
            calls += quality
            retried
        }
        assertTrue(result.adopted)
        assertEquals(listOf(56), calls)
        assertEquals(1, result.attempts)
        assertEquals(56, result.quality)
        assertEquals(70, result.originalQuality)
        assertEquals(original.size, result.originalBytes)
        assertEquals(retried.size, result.jpeg.size)
        assertTrue(result.inspection.standardCompatible)
        assertNull(result.reason)
    }

    @Test fun retryQualityIsAtMostEightyPercentAndStrictlyLower() {
        var seen = -1
        assertEquals(80, niuBleRetryStandardJpeg(
            jpeg(sampling = byteArrayOf(0x11, 0x11, 0x11)),
            quality = 100,
            maxBytes = 0,
        ) { quality ->
            seen = quality
            jpeg()
        }.quality)
        assertEquals(80, seen)

        val noRoom = niuBleRetryStandardJpeg(
            jpeg(sampling = byteArrayOf(0x11, 0x11, 0x11)),
            quality = 1,
            maxBytes = 0,
        ) { error("must not encode") }
        assertFalse(noRoom.adopted)
        assertEquals(0, noRoom.attempts)
        assertNull(noRoom.retryQuality)
        assertNotNull(noRoom.reason)
    }

    @Test fun retryIsNotAdoptedWhenTheCandidateStillFailsOrExceedsTheBudget() {
        val original = jpeg(sampling = byteArrayOf(0x21, 0x11, 0x11))
        val still422 = niuBleRetryStandardJpeg(original, quality = 80, maxBytes = 0) {
            jpeg(sampling = byteArrayOf(0x21, 0x11, 0x11))
        }
        assertFalse(still422.adopted)
        assertEquals(1, still422.attempts)
        assertTrue(still422.reason!!.contains("仍为"))
        assertEquals(original.size, still422.jpeg.size)

        val overBudget = niuBleRetryStandardJpeg(original, quality = 80, maxBytes = 10) {
            jpeg()
        }
        assertFalse(overBudget.adopted)
        assertTrue(overBudget.reason!!.contains("上限"))
        assertEquals(original.size, overBudget.jpeg.size)
        assertEquals(80, overBudget.quality)
    }

    @Test fun preflightTextIsCompactAndSeparatesFormatFromChannel() {
        val badFormat = niuBleJpegPreflight(
            niuBleInspectJpeg(jpeg(sampling = byteArrayOf(0x21, 0x11, 0x11))),
            345,
            255,
            1_000,
            9 * 1024,
        )
        val both = niuBleJpegPreflightText(
            preflight = badFormat,
            channelAvailable = false,
            channelReason = "未绑定已授权图片适配器（无车辆授权会话）。",
        )
        assertTrue(both.contains("格式：不兼容"))
        assertTrue(both.contains("通道：不可用"))
        assertTrue(both.contains("4:2:0"))
        assertTrue(both.contains("图片序号 1 · 手机类型 0"))
        assertFalse(both.contains("135168"))
        assertFalse(both.contains("分片："))
        assertFalse(both.contains("结论"))
        assertEquals(3, both.lines().size)

        val goodFormat = niuBleJpegPreflight(
            niuBleInspectJpeg(jpeg()),
            345,
            255,
            1_000,
            9 * 1024,
        )
        val channelOnly = niuBleJpegPreflightText(
            preflight = goodFormat,
            channelAvailable = false,
            channelReason = "未绑定已授权图片适配器（无车辆授权会话）。",
        )
        assertTrue(channelOnly.contains("格式：兼容"))
        assertTrue(channelOnly.contains("通道：不可用"))
        assertFalse(channelOnly.contains("预检通过"))
        assertFalse(channelOnly.contains("已禁止发送"))

        val ready = niuBleJpegPreflightText(
            preflight = goodFormat,
            channelAvailable = true,
            channelReason = "",
            formatNote = "Q56 重试得到 4:2:0",
        )
        assertTrue(ready.contains("通道：可用"))
        assertTrue(ready.contains("重试：Q56 重试得到 4:2:0"))
        assertFalse(ready.contains("预检通过"))
        assertEquals(4, ready.lines().size)
    }

    @Test fun fragmentGroupBoundariesAt29And30And31Chunks() {
        val settings = NiuBleSettings(
            imageProfile = NiuBleImageProfile.ADAPTIVE_NAVIGATION,
            mtu = 247,
            protocolVersion = 21,
            ackGroupSize = 30,
        )
        for (chunks in listOf(29, 30, 31)) {
            val summary = settings.imageSummary(ByteArray(227 * chunks), 40, null)
            assertEquals(chunks, summary.chunkCount)
            assertEquals(227, summary.lastChunkBytes)
            assertEquals(if (chunks <= 30) 1 else 2, summary.ackBatches)
        }
    }
}

internal fun jpeg(
    width: Int = 345,
    height: Int = 255,
    sofMarker: Int = 0xC0,
    sampling: ByteArray = byteArrayOf(0x22, 0x11, 0x11),
    precision: Int = 8,
    includeSos: Boolean = true,
    includeEoi: Boolean = true,
    entropy: ByteArray = byteArrayOf(
        0x11, 0x22, 0xFF.toByte(), 0x00, 0x33, 0xFF.toByte(), 0xD0.toByte(), 0x44,
    ),
    sosPayload: ByteArray? = null,
    sosLengthDelta: Int = 0,
    appPayload: ByteArray = byteArrayOf(
        'J'.code.toByte(), 'F'.code.toByte(), 'I'.code.toByte(), 'F'.code.toByte(),
        0, 1, 1, 0, 0, 1, 0, 1, 0, 0,
    ),
): ByteArray {
    val output = ByteArrayOutputStream()
    output.write(byteArrayOf(0xFF.toByte(), 0xD8.toByte()))
    output.write(segment(0xE0, appPayload))
    output.write(segment(0xDB, byteArrayOf(0, 1, 2, 3)))
    val sof = byteArrayOf(
        precision.toByte(),
        (height ushr 8).toByte(), height.toByte(),
        (width ushr 8).toByte(), width.toByte(),
        3,
        1, sampling[0], 0,
        2, sampling[1], 1,
        3, sampling[2], 1,
    )
    output.write(segment(sofMarker, sof))
    if (includeSos) {
        val sos = sosPayload ?: byteArrayOf(3, 1, 0, 2, 0, 3, 0, 0, 63, 0)
        output.write(segment(0xDA, sos, sos.size + 2 + sosLengthDelta))
        output.write(entropy)
    }
    if (includeEoi) output.write(byteArrayOf(0xFF.toByte(), 0xD9.toByte()))
    return output.toByteArray()
}

private fun segment(marker: Int, payload: ByteArray, lengthOverride: Int? = null): ByteArray {
    val length = lengthOverride ?: (payload.size + 2)
    return byteArrayOf(
        0xFF.toByte(),
        marker.toByte(),
        (length ushr 8).toByte(),
        length.toByte(),
    ) + payload
}
