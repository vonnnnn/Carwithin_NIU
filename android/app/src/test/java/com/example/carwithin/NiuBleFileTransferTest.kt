package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuBleFileTransferTest {
    private fun settings(
        minImageBytes: Int = 0,
        groupSize: Int = 30,
        payloadLimit: Int = 0,
        mtu: Int = 100,
        protocolVersion: Int = 21,
        imageProfile: NiuBleImageProfile = NiuBleImageProfile.LEGACY,
    ) = NiuBleSettings(
        imageWidth = 345,
        imageHeight = 255,
        minImageBytes = minImageBytes,
        mtu = mtu,
        payloadLimit = payloadLimit,
        ackGroupSize = groupSize,
        protocolVersion = protocolVersion,
        imageProfile = imageProfile,
    )

    @Test fun normalTransferIncludesTailAckAndReassembles() {
        val file = ByteArray(31 * 82) { (it * 7).toByte() }
        val loopback = NiuBleLocalLoopbackSession(
            mtu = 100,
            protocolVersion = 21,
            dropOneChunk = false,
        )
        val result = NiuBleFileTransfer.transfer(file, settings(), loopback) {
            loopback.assembledBytes()?.contentEquals(file) == true
        }
        assertTrue(result.reason ?: "success", result.success)
        assertEquals(31, result.chunks)
        assertEquals(2, result.ackGroups)
        assertEquals(0, result.retransmits)
        assertTrue(result.integrity)
        assertNotNull(loopback.transferMetadata)
        assertEquals(12, loopback.transferMetadata!!.size)
    }

    @Test fun staticImageTwoLostChunksRecoverExactly() {
        for (size in listOf(500, 9216)) {
            val file = ByteArray(size) { it.toByte() }
            val peer = NiuBleLocalLoopbackSession(100, 21, dropTwoChunks = true)
            val result = NiuBleFileTransfer.transfer(file, settings(), peer) {
                peer.assembledBytes()?.contentEquals(file) == true
            }
            assertTrue(result.reason ?: "integrity", result.success && result.integrity)
            assertEquals(2, peer.simulatedLosses)
            assertEquals(2, result.retransmits)
        }
    }

    @Test fun deliberateMissingFragmentIsRetransmittedAndVerified() {
        val file = ByteArray(500) { it.toByte() }
        val loopback = NiuBleLocalLoopbackSession(
            mtu = 100,
            protocolVersion = 21,
            dropOneChunk = true,
        )
        val result = NiuBleFileTransfer.transfer(file, settings(), loopback) {
            loopback.assembledBytes()?.contentEquals(file) == true
        }
        assertTrue(result.reason ?: "success", result.success)
        assertEquals(1, result.retransmits)
        assertEquals(1, loopback.simulatedLosses)
        assertTrue(result.integrity)
        assertTrue(loopback.assembledBytes()!!.contentEquals(file))
    }

    @Test fun skipMinimumSendsNothingAndDoesNotSucceed() {
        val session = FakeSession { through -> NiuBleFileAck(9, through, emptyList()) }
        val result = NiuBleFileTransfer.transfer(
            ByteArray(100),
            settings(minImageBytes = 101),
            session,
        )
        assertFalse(result.success)
        assertTrue(result.skipped)
        assertEquals(0, session.sends)
        assertTrue(result.reason!!.contains("最小图片长度"))
    }

    @Test fun invalidMissingIndexFailsWithoutSuccess() {
        val session = FakeSession { through ->
            NiuBleFileAck(connectionId = 9, throughIndex = through, missing = listOf(999))
        }
        val result = NiuBleFileTransfer.transfer(ByteArray(500), settings(), session)
        assertFalse(result.success)
        assertTrue(result.reason!!.contains("越界"))
    }

    @Test fun wrongThroughIndexAndTooManyMissingIndicesAreRejected() {
        val wrongThrough = FakeSession { through ->
            NiuBleFileAck(9, through + 1, emptyList())
        }
        val wrongThroughResult = NiuBleFileTransfer.transfer(ByteArray(500), settings(), wrongThrough)
        assertFalse(wrongThroughResult.success)
        assertTrue(wrongThroughResult.reason!!.contains("索引越界"))

        val tooMany = FakeSession { through ->
            NiuBleFileAck(9, through, (0..6).toList())
        }
        val result = NiuBleFileTransfer.transfer(ByteArray(500), settings(), tooMany)
        assertFalse(result.success)
        assertTrue(result.reason!!.contains("超过 6"))
    }

    @Test fun timeoutAndWrongSessionAndDisconnectFailClosed() {
        val timeout = FakeSession { null }
        val timeoutResult = NiuBleFileTransfer.transfer(ByteArray(500), settings(), timeout)
        assertFalse(timeoutResult.success)
        assertTrue(timeoutResult.reason!!.contains("超时"))

        val wrongSession = FakeSession { through ->
            NiuBleFileAck(connectionId = 999, throughIndex = through, missing = emptyList())
        }
        val wrongResult = NiuBleFileTransfer.transfer(ByteArray(500), settings(), wrongSession)
        assertFalse(wrongResult.success)
        assertTrue(wrongResult.reason!!.contains("其他连接"))

        val disconnected = FakeSession(
            ack = { through -> NiuBleFileAck(9, through, emptyList()) },
            disconnectAtSend = 1,
        )
        val disconnectResult = NiuBleFileTransfer.transfer(ByteArray(500), settings(), disconnected)
        assertFalse(disconnectResult.success)
    }

    @Test fun cancelledTransferFailsWithoutSuccess() {
        val session = FakeSession { through -> NiuBleFileAck(9, through, emptyList()) }
        val result = NiuBleFileTransfer.transfer(
            file = ByteArray(500),
            settings = settings(),
            session = session,
            isCancelled = { true },
        )
        assertFalse(result.success)
        assertTrue(result.reason!!.contains("取消"))
    }

    @Test fun invalidGroupSizeIsRejectedBeforeAnySend() {
        val session = FakeSession { through -> NiuBleFileAck(9, through, emptyList()) }
        val result = NiuBleFileTransfer.transfer(
            ByteArray(500),
            settings(groupSize = 0),
            session,
        )
        assertFalse(result.success)
        assertTrue(result.reason!!.contains("设置无效"))
        assertEquals(0, session.sends)
    }

    @Test fun finalAckDisconnectOrConnectionChangeCannotSucceed() {
        val disconnected = FakeSession(
            disconnectOnAck = true,
        ) { through -> NiuBleFileAck(9, through, emptyList()) }
        val disconnects = NiuBleFileTransfer.transfer(ByteArray(100), settings(), disconnected)
        assertFalse(disconnects.success)
        assertTrue(disconnects.reason!!.contains("断开"))

        val changed = FakeSession(
            changeConnectionOnAck = true,
        ) { through -> NiuBleFileAck(9, through, emptyList()) }
        val generation = NiuBleFileTransfer.transfer(ByteArray(100), settings(), changed)
        assertFalse(generation.success)
        assertTrue(generation.reason!!.contains("身份变化"))
    }

    @Test fun successWithoutVerifierDoesNotClaimIntegrity() {
        val loopback = NiuBleLocalLoopbackSession(
            mtu = 100,
            protocolVersion = 21,
            dropOneChunk = false,
        )
        val result = NiuBleFileTransfer.transfer(ByteArray(500), settings(), loopback)
        assertTrue(result.success)
        assertFalse(result.integrity)
    }

    @Test fun sharedIosRegression12345BytesReports151ChunksAnd6Groups() {
        val file = ByteArray(12_345) { (it * 11).toByte() }
        val loopback = NiuBleLocalLoopbackSession(
            mtu = 100,
            protocolVersion = 21,
            dropOneChunk = true,
        )
        val result = NiuBleFileTransfer.transfer(
            file = file,
            settings = settings(minImageBytes = 2048),
            session = loopback,
        ) {
            loopback.assembledBytes()?.contentEquals(file) == true
        }
        assertTrue(result.reason ?: "success", result.success)
        assertEquals(151, result.chunks)
        assertEquals(6, result.ackGroups)
        assertEquals(1, result.retransmits)
        assertTrue(result.integrity)
        assertEquals(
            "01 59 00 FF 00 00 30 39 00 01 00 00",
            niuBleHex(loopback.transferMetadata!!),
        )
    }

    @Test fun controllerPhaseWordingNeverClaimsAuthorization() {
        val service = niuBleConnectionPhaseText(NiuBleConnectionPhase.SERVICE_DETECTED, 21)
        assertTrue(service.contains("仅 GATT"))
        assertTrue(service.contains("等待授权车辆会话"))
        assertTrue(service.contains("自动订阅通知"))
        assertFalse(service.contains("已授权"))
        assertTrue(
            niuBleConnectionPhaseText(NiuBleConnectionPhase.SERVICE_DETECTED, null)
                .contains("未识别到小牛服务"),
        )
    }

    @Test fun navigationFileInfoIsTheCanonicalThirteenByteVector() {
        assertEquals(
            "01 01 59 00 FF 00 00 30 39 00 01 00 00",
            niuBleHex(niuBleNavigationFileInfo(345, 255, 12_345)),
        )
        assertEquals(13, niuBleNavigationFileInfo(345, 255, 12_345).size)
        assertNull(niuBleNavigationFileInfo(ByteArray(11), 12_345))
        assertNull(niuBleNavigationFileInfo(niuBleMetadata(width = 0, length = 100), 100))
        assertNull(niuBleNavigationFileInfo(niuBleMetadata(length = 100), 101))
        assertNull(niuBleNavigationFileInfo(niuBleMetadata(length = 100), 0))
        assertEquals(
            "01 01 59 00 FF 00 00 30 39 00 01 00 00",
            niuBleHex(niuBleNavigationFileInfo(niuBleMetadata(length = 12_345), 12_345)!!),
        )
    }

    @Test fun loopbackValidatesAndExposesTheThirteenByteFileInfo() {
        val file = ByteArray(500) { it.toByte() }
        val loopback = NiuBleLocalLoopbackSession(mtu = 100, protocolVersion = 21)
        val result = NiuBleFileTransfer.transfer(file, settings(), loopback)
        assertTrue(result.reason ?: "success", result.success)
        val metadata = loopback.transferMetadata!!
        val info = loopback.transferFileInfo!!
        assertEquals(13, info.size)
        assertEquals(0x01, info[0].toInt())
        assertEquals(niuBleHex(metadata), niuBleHex(info.copyOfRange(1, 13)))
        assertNull(loopback.lastAckError)
    }

    @Test fun loopbackRejectsInconsistentTransferStartMetadata() {
        val loopback = NiuBleLocalLoopbackSession(mtu = 100, protocolVersion = 21)
        val rejected = loopback.send(
            NiuBleFileEvent.TransferStart(
                metadata = ByteArray(11),
                totalBytes = 100,
                chunkCount = 2,
                payloadBudget = 82,
                groupSize = 30,
            ),
        )
        assertFalse(rejected)
        assertNull(loopback.transferFileInfo)

        val mismatch = NiuBleLocalLoopbackSession(mtu = 100, protocolVersion = 21)
        assertFalse(
            mismatch.send(
                NiuBleFileEvent.TransferStart(
                    metadata = niuBleMetadata(length = 99),
                    totalBytes = 100,
                    chunkCount = 2,
                    payloadBudget = 82,
                    groupSize = 30,
                ),
            ),
        )
        assertNull(mismatch.transferFileInfo)
    }

    @Test fun innerAckDecodesSuccessAndMissingIndexesInWindow() {
        val success = niuBleDecodeInnerAck(
            data = ByteArray(14),
            connectionId = 9,
            expectedThroughIndex = 29,
            groupStart = 0,
            groupEnd = 29,
        )
        assertTrue(success is NiuBleInnerAckResult.Accepted)
        val acceptedSuccess = success as NiuBleInnerAckResult.Accepted
        assertEquals(9L, acceptedSuccess.ack.connectionId)
        assertEquals(29, acceptedSuccess.ack.throughIndex)
        assertTrue(acceptedSuccess.ack.missing.isEmpty())
        assertEquals(NiuBleAckStatusSuccess, acceptedSuccess.status)

        val missingData = ByteArray(14).also {
            it[0] = 1
            it[1] = 2
            it[2] = 0; it[3] = 12
            it[4] = 0; it[5] = 14
        }
        val missing = niuBleDecodeInnerAck(missingData, 9, 15, 10, 15)
        assertTrue(missing is NiuBleInnerAckResult.Accepted)
        assertEquals(listOf(12, 14), (missing as NiuBleInnerAckResult.Accepted).ack.missing)

        val encoded = niuBleEncodeInnerAck(15, listOf(10, 15))
        assertEquals(14, encoded.size)
        assertEquals(
            listOf(10, 15),
            (niuBleDecodeInnerAck(encoded, 9, 15, 10, 15) as NiuBleInnerAckResult.Accepted)
                .ack.missing,
        )
    }

    @Test fun innerAckRejectsInvalidLengthsCountsAndWindows() {
        assertRejected("长度", niuBleDecodeInnerAck(ByteArray(13), 9, 15, 10, 15))
        assertRejected("窗口", niuBleDecodeInnerAck(ByteArray(14), 9, 15, 16, 15))
        assertRejected("窗口", niuBleDecodeInnerAck(ByteArray(14), 9, 14, 10, 15))

        val successWithCount = ByteArray(14).also { it[1] = 1 }
        assertRejected("计数非零", niuBleDecodeInnerAck(successWithCount, 9, 15, 10, 15))

        val missingWithZero = ByteArray(14).also { it[0] = 1 }
        assertRejected("缺片数量无效", niuBleDecodeInnerAck(missingWithZero, 9, 15, 10, 15))

        val missingWithSeven = ByteArray(14).also {
            it[0] = 1
            it[1] = 7
        }
        assertRejected("缺片数量无效", niuBleDecodeInnerAck(missingWithSeven, 9, 15, 10, 15))

        val duplicate = ByteArray(14).also {
            it[0] = 1
            it[1] = 2
            it[3] = 12
            it[5] = 12
        }
        assertRejected("重复", niuBleDecodeInnerAck(duplicate, 9, 15, 10, 15))

        val outOfWindow = ByteArray(14).also {
            it[0] = 1
            it[1] = 2
            it[3] = 9
            it[5] = 16
        }
        assertRejected("越界", niuBleDecodeInnerAck(outOfWindow, 9, 15, 10, 15))
    }

    @Test fun innerAckRejectsFailureStatusesAndUnknownValues() {
        fun status(value: Int) = ByteArray(14).also { it[0] = value.toByte() }
        assertRejected("CRC", niuBleDecodeInnerAck(status(2), 9, 15, 10, 15))
        assertRejected("不稳定", niuBleDecodeInnerAck(status(3), 9, 15, 10, 15))
        assertRejected("序号", niuBleDecodeInnerAck(status(4), 9, 15, 10, 15))
        assertRejected("未知", niuBleDecodeInnerAck(status(9), 9, 15, 10, 15))
    }

    @Test fun echoedUInt32IndexMustMatchTheExpectedWindow() {
        val group = ByteArray(14)
        val echoed = ByteArray(18).also {
            it[0] = 0; it[1] = 0; it[2] = 0; it[3] = 15
            group.copyInto(it, 4)
        }
        val accepted = niuBleDecodeInnerAck(echoed, 9, 15, 10, 15)
        assertTrue(accepted is NiuBleInnerAckResult.Accepted)
        assertEquals(15, (accepted as NiuBleInnerAckResult.Accepted).ack.throughIndex)

        val stale = echoed.copyOf().also {
            it[0] = 0; it[1] = 0; it[2] = 0; it[3] = 14
        }
        assertRejected("索引不匹配", niuBleDecodeInnerAck(stale, 9, 15, 10, 15))
    }

    @Test fun legacyBudgetIsCappedAt501AndMtuMinus11() {
        fun budget(
            mtu: Int,
            version: Int,
            limit: Int = 0,
            profile: NiuBleImageProfile = NiuBleImageProfile.LEGACY,
        ) = NiuBleSettings(
            mtu = mtu,
            protocolVersion = version,
            payloadLimit = limit,
            imageProfile = profile,
        ).effectivePayloadBudget(null)

        assertEquals(501, budget(512, 20))
        assertEquals(501, budget(517, 10))
        assertEquals(174, budget(185, 20))
        assertEquals(12, budget(23, 10))
        assertEquals(400, budget(512, 20, limit = 400))
        assertEquals(501, budget(512, 20, limit = 506))
        // The adaptive task budget stays the more conservative limit when it is smaller.
        assertEquals(231, budget(247, 20, profile = NiuBleImageProfile.ADAPTIVE_NAVIGATION))
        // Version 21 caps JPEG payload at 494 bytes (509-byte frame with 15-byte envelope).
        assertEquals(NiuBleV21MaxPayload, budget(517, 21))
        assertEquals(494, budget(512, 21))
        assertEquals(494, budget(517, 21, limit = 506))
        assertEquals(400, budget(517, 21, limit = 400))
        assertEquals(82, budget(100, 21))
        // Legacy 10/20 stays unchanged at high MTU.
        assertEquals(501, budget(517, 20))
    }

    @Test fun version21ActualTransferRespects494BytePayloadAndLogsStageDiagnostics() {
        val file = ByteArray(600) { (it * 5).toByte() }
        val loopback = NiuBleLocalLoopbackSession(
            mtu = 517,
            protocolVersion = 21,
            dropOneChunk = true,
        )
        val diagnostics = NiuBleDiagnosticLog(capacity = 64)
        val result = NiuBleFileTransfer.transfer(
            file,
            settings(mtu = 517, protocolVersion = 21),
            loopback,
            diagnostics = diagnostics,
        ) {
            loopback.assembledBytes()?.contentEquals(file) == true
        }
        assertTrue(result.reason ?: "success", result.success)
        assertEquals(2, result.chunks)
        assertEquals(1, result.retransmits)
        assertTrue(loopback.writePayloadSizes.all { it <= 494 })
        assertTrue(loopback.writePayloadSizes.all { it + NiuBleV21FrameOverhead <= 509 })
        assertEquals(494, loopback.writePayloadSizes.maxOrNull())
        val lines = diagnostics.snapshot().vehicle
        assertTrue(lines.any { it.contains("发送完成") && it.contains("阶段耗时") && it.contains("补发 1 次") })
        assertTrue(lines.any { it.contains("已提交补发") })
        assertTrue(lines.any { it.contains("v2.1 图片说明") })
    }

    @Test fun version21ActualTransferShrinksForSmallerObservedWriteLimit() {
        val file = ByteArray(600) { (it * 5).toByte() }
        val loopback = NiuBleLocalLoopbackSession(mtu = 247, protocolVersion = 21)
        val result = NiuBleFileTransfer.transfer(
            file,
            settings(mtu = 247, protocolVersion = 21),
            loopback,
        ) {
            loopback.assembledBytes()?.contentEquals(file) == true
        }
        assertTrue(result.reason ?: "success", result.success)
        assertEquals(229, loopback.writePayloadSizes.maxOrNull())
        assertTrue(loopback.writePayloadSizes.all { it + NiuBleV21FrameOverhead <= 244 })
        assertEquals(3, result.chunks)
    }

    @Test fun failedTransferDiagnosticsIncludeFailureStageAndElapsed() {
        val diagnostics = NiuBleDiagnosticLog(capacity = 32)
        val session = FakeSession { through -> NiuBleFileAck(999, through, emptyList()) }
        val result = NiuBleFileTransfer.transfer(
            ByteArray(200),
            settings(mtu = 100, protocolVersion = 21),
            session,
            diagnostics = diagnostics,
        )
        assertFalse(result.success)
        val lines = diagnostics.snapshot().vehicle
        assertTrue(lines.any {
            it.contains("发送停止") && it.contains("位置：业务确认") && it.contains("已耗时")
        })
    }

    @Test fun authorizedWriteModeFallsBackUnlessLegacyAndSupported() {
        val normal = NiuBleImageFrame.chunk(20, 0x12, 0, false, ByteArray(3))!!
        val retransmit = NiuBleImageFrame.chunk(20, 0x12, 0, true, ByteArray(3))!!
        assertEquals(
            NiuBleWriteMode.NO_RESPONSE,
            niuBleAuthorizedWriteMode(NiuBleWriteMode.NO_RESPONSE, 10, true, normal),
        )
        assertEquals(
            NiuBleWriteMode.NO_RESPONSE,
            niuBleAuthorizedWriteMode(NiuBleWriteMode.NO_RESPONSE, 20, true, normal),
        )
        assertEquals(
            NiuBleWriteMode.ACKNOWLEDGED,
            niuBleAuthorizedWriteMode(NiuBleWriteMode.NO_RESPONSE, 21, true, normal),
        )
        assertEquals(
            NiuBleWriteMode.ACKNOWLEDGED,
            niuBleAuthorizedWriteMode(NiuBleWriteMode.NO_RESPONSE, 20, false, normal),
        )
        assertEquals(
            NiuBleWriteMode.ACKNOWLEDGED,
            niuBleAuthorizedWriteMode(NiuBleWriteMode.NO_RESPONSE, 20, true, retransmit),
        )
        assertEquals(
            NiuBleWriteMode.ACKNOWLEDGED,
            niuBleAuthorizedWriteMode(NiuBleWriteMode.ACKNOWLEDGED, 20, true, normal),
        )
        assertEquals(
            NiuBleWriteMode.ACKNOWLEDGED,
            niuBleAuthorizedWriteMode(
                NiuBleWriteMode.NO_RESPONSE,
                20,
                true,
                normal.copyOf().also {
                    it[it.size - 1] = (it[it.size - 1] + 1).toByte()
                },
            ),
        )
    }

    @Test fun legacyNavigationRequestsLargestMtuWhile21KeepsPrevious() {
        assertEquals(517, niuBlePreferredMtu(10))
        assertEquals(517, niuBlePreferredMtu(20))
        assertEquals(247, niuBlePreferredMtu(21))
        assertEquals(247, niuBlePreferredMtu(null))
    }

    @Test fun synthetic6468UsesMixedLegacyWritesAndTailBusinessAck() {
        val file = ByteArray(6_468) { (it * 13).toByte() }
        val session = MixedRecordingSession(mtu = 512, protocolVersion = 20)
        val result = NiuBleFileTransfer.transfer(
            file,
            settings(mtu = 512, protocolVersion = 20),
            session,
        )
        assertTrue(result.reason ?: "success", result.success)
        assertEquals(13, result.chunks)
        assertEquals(1, result.ackGroups)
        assertEquals(0, result.retransmits)
        assertEquals(0, session.confirmRequests)
        assertEquals(
            List(12) { NiuBleWriteMode.NO_RESPONSE } + NiuBleWriteMode.ACKNOWLEDGED,
            session.writeModes,
        )
        assertEquals(List(12) { 509 } + 464, session.writeValueLengths)
        assertEquals(12, session.ackIndex)
        // The business ACK is separate, arrives 97 ms after the tail write, and the wait
        // only starts once that acknowledged tail write has completed.
        assertEquals(session.tailCompletedAt, session.ackWaitAt)
        assertEquals(97L, session.ackDueAt - session.tailCompletedAt)
    }

    @Test fun version21NeverUsesMixedWritesEvenIfTheSessionClaimsSupport() {
        val session = MixedRecordingSession(
            mtu = 512,
            protocolVersion = 21,
            supportsMixedLegacyWrites = true,
        )
        val result = NiuBleFileTransfer.transfer(
            ByteArray(6_468) { it.toByte() },
            settings(mtu = 512, protocolVersion = 21),
            session,
        )
        assertTrue(result.reason ?: "success", result.success)
        assertTrue(session.writeModes.all { it == NiuBleWriteMode.ACKNOWLEDGED })
        assertEquals(1, session.confirmRequests)
    }

    @Test fun mixedWriteFallsBackToAcknowledgedWhenUnsupported() {
        val file = ByteArray(6_468) { (it * 13).toByte() }
        val session = MixedRecordingSession(
            mtu = 512,
            protocolVersion = 20,
            supportsMixedLegacyWrites = false,
        )
        val result = NiuBleFileTransfer.transfer(
            file,
            settings(mtu = 512, protocolVersion = 20),
            session,
        )
        assertTrue(result.reason ?: "success", result.success)
        assertEquals(13, result.chunks)
        assertTrue(session.writeModes.all { it == NiuBleWriteMode.ACKNOWLEDGED })
        assertEquals(1, session.confirmRequests)
    }

    @Test fun mixedWriteHandlesSmallMtuPartialAndSingleChunkGroups() {
        val partial = MixedRecordingSession(mtu = 185, protocolVersion = 20)
        val partialResult = NiuBleFileTransfer.transfer(
            ByteArray(400) { it.toByte() },
            settings(mtu = 185, protocolVersion = 20, groupSize = 2),
            partial,
        )
        assertTrue(partialResult.reason ?: "success", partialResult.success)
        assertEquals(3, partialResult.chunks)
        assertEquals(2, partialResult.ackGroups)
        assertEquals(
            listOf(
                NiuBleWriteMode.NO_RESPONSE,
                NiuBleWriteMode.ACKNOWLEDGED,
                NiuBleWriteMode.ACKNOWLEDGED,
            ),
            partial.writeModes,
        )
        assertEquals(listOf(182, 182, 60), partial.writeValueLengths)

        val single = MixedRecordingSession(mtu = 185, protocolVersion = 20)
        val singleResult = NiuBleFileTransfer.transfer(
            ByteArray(100) { it.toByte() },
            settings(mtu = 185, protocolVersion = 20),
            single,
        )
        assertTrue(singleResult.reason ?: "success", singleResult.success)
        assertEquals(1, singleResult.chunks)
        assertEquals(listOf(NiuBleWriteMode.ACKNOWLEDGED), single.writeModes)
        assertEquals(0, single.confirmRequests)
    }

    @Test fun mixedWriteSequenceReplayProduces377Chunks() {
        val sizes = buildList {
            repeat(7) { add(6_468) }
            add(6_463)
            add(6_474)
            add(6_463)
            add(6_472)
            repeat(3) { add(6_492) }
            repeat(15) { add(6_502) }
        }
        assertEquals(29, sizes.size)
        var chunks = 0
        for (size in sizes) {
            val session = NiuBleLocalLoopbackSession(
                mtu = 512,
                protocolVersion = 20,
                mixedLegacy = true,
            )
            val result = NiuBleFileTransfer.transfer(
                ByteArray(size),
                settings(mtu = 512, protocolVersion = 20),
                session,
            )
            assertTrue("size $size: ${result.reason}", result.success)
            assertEquals(13, result.chunks)
            chunks += result.chunks
        }
        assertEquals(377, chunks)
    }

    @Test fun legacyChunkAckDecoderRequiresExactIndexChecksumAndWindow() {
        val ack = niuBleEncodeLegacyChunkAck(12)
        assertEquals(20, ack.size)
        assertEquals(0x04, ack[0].toInt() and 0xFF)
        val accepted = niuBleDecodeLegacyChunkAck(ack, connectionId = 9, expectedThroughIndex = 12, groupStart = 0)
        assertTrue(accepted is NiuBleInnerAckResult.Accepted)
        assertEquals(12, (accepted as NiuBleInnerAckResult.Accepted).ack.throughIndex)
        assertTrue(accepted.ack.missing.isEmpty())
        assertTrue(NiuBleImageFrame.reply(20, 0x12, ack, 0x04, 12) is NiuBleImageFrame.Reply.Chunk)

        val missing = niuBleDecodeLegacyChunkAck(
            niuBleEncodeLegacyChunkAck(12, listOf(10, 12)),
            connectionId = 9,
            expectedThroughIndex = 12,
            groupStart = 0,
        )
        assertEquals(
            listOf(10, 12),
            (missing as NiuBleInnerAckResult.Accepted).ack.missing,
        )

        assertRejected(
            "索引不匹配",
            niuBleDecodeLegacyChunkAck(ack, 9, expectedThroughIndex = 11, groupStart = 0),
        )
        assertRejected(
            "校验和",
            niuBleDecodeLegacyChunkAck(
                ack.copyOf().also { it[19] = (it[19] + 1).toByte() },
                9,
                12,
                0,
            ),
        )
        assertRejected(
            "长度",
            niuBleDecodeLegacyChunkAck(ack.copyOf(19), 9, 12, 0),
        )
    }

    @Test fun legacyRetransmitReplyDecoderRequiresExactLayoutZeroFieldsAndChecksum() {
        val reply = niuBleEncodeLegacyRetransmitAck(23)
        assertEquals(20, reply.size)
        assertEquals(0x05, reply[0].toInt() and 0xFF)
        assertEquals(23L, niuBleBeU32(reply, 1))
        assertTrue(reply.copyOfRange(5, 19).all { it.toInt() == 0 })
        val accepted = niuBleDecodeLegacyRetransmitAck(reply, connectionId = 9, expectedIndex = 23)
        assertTrue(accepted is NiuBleInnerAckResult.Accepted)
        accepted as NiuBleInnerAckResult.Accepted
        assertEquals(9L, accepted.ack.connectionId)
        assertEquals(23, accepted.ack.throughIndex)
        assertTrue(accepted.ack.missing.isEmpty())

        for (offset in 5..18) {
            val nonzero = reply.copyOf().also {
                it[offset] = 1
                it[19] = niuBleAdditiveChecksum(it, 19)
            }
            assertRejected("保留", niuBleDecodeLegacyRetransmitAck(nonzero, 9, 23))
        }
        assertRejected("长度", niuBleDecodeLegacyRetransmitAck(reply.copyOf(19), 9, 23))
        assertRejected(
            "命令",
            niuBleDecodeLegacyRetransmitAck(niuBleEncodeLegacyChunkAck(23), 9, 23),
        )
        assertRejected(
            "索引",
            niuBleDecodeLegacyRetransmitAck(reply, 9, 22),
        )
        assertRejected(
            "校验和",
            niuBleDecodeLegacyRetransmitAck(
                reply.copyOf().also { it[19] = (it[19] + 1).toByte() },
                9,
                23,
            ),
        )
    }

    @Test fun retransmitAckVerificationIsOptInAndV21StaysAcknowledgedOnly() {
        val loopback = NiuBleLocalLoopbackSession(
            mtu = 512,
            protocolVersion = 20,
            mixedLegacy = true,
        )
        assertFalse(loopback.supportsMixedLegacyRetransmitAcks)
        val recording = MixedRecordingSession(mtu = 512, protocolVersion = 20)
        assertFalse(recording.supportsMixedLegacyRetransmitAcks)
    }

    @Test fun mixedTailAckWaitsForTailWriteAndEarlyAckIsBuffered() {
        val file = ByteArray(6_468) { (it * 3).toByte() }
        val early = MixedRecordingSession(
            mtu = 512,
            protocolVersion = 20,
            earlyAckDuringTailWrite = true,
        )
        val earlyResult = NiuBleFileTransfer.transfer(
            file,
            settings(mtu = 512, protocolVersion = 20),
            early,
        )
        assertTrue(earlyResult.reason ?: "success", earlyResult.success)
        assertEquals(early.tailCompletedAt, early.ackWaitAt)
        assertEquals(97L, early.ackDueAt - early.tailCompletedAt)

        val wrong = MixedRecordingSession(
            mtu = 512,
            protocolVersion = 20,
            earlyAckDuringTailWrite = true,
            wrongEarlyAck = true,
        )
        val wrongResult = NiuBleFileTransfer.transfer(
            file,
            settings(mtu = 512, protocolVersion = 20),
            wrong,
        )
        assertFalse(wrongResult.success)
        assertTrue(wrongResult.reason!!.contains("索引"))
    }

    @Test fun mixedCancelOrDisconnectCannotComplete() {
        val file = ByteArray(6_468) { (it * 5).toByte() }
        val cancelled = MixedRecordingSession(mtu = 512, protocolVersion = 20)
        val cancelResult = NiuBleFileTransfer.transfer(
            file,
            settings(mtu = 512, protocolVersion = 20),
            cancelled,
            isCancelled = { cancelled.writeIndexes.size >= 12 },
        )
        assertFalse(cancelResult.success)
        assertTrue(cancelResult.reason!!.contains("取消"))

        val disconnected = MixedRecordingSession(
            mtu = 512,
            protocolVersion = 20,
            disconnectOnAck = true,
        )
        val disconnectResult = NiuBleFileTransfer.transfer(
            file,
            settings(mtu = 512, protocolVersion = 20),
            disconnected,
        )
        assertFalse(disconnectResult.success)
        assertTrue(disconnectResult.reason!!.contains("断开"))
    }

    @Test fun nxt2PacingScheduleDeductsWaitsAndSupportsOnlyNxt2OnActual21() {
        assertTrue(NiuBleNxt2PhotoPacing.supports(NiuPhotoModel.NXT2_CITI_2026, 21))
        assertTrue(NiuBleNxt2PhotoPacing.supports(NiuPhotoModel.NXT2_SPORT_2026, 21))
        assertTrue(NiuBleNxt2PhotoPacing.supports(NiuPhotoModel.NX_MARATHON_2026, 21))
        assertFalse(NiuBleNxt2PhotoPacing.supports(NiuPhotoModel.WIND, 21))
        assertFalse(NiuBleNxt2PhotoPacing.supports(NiuPhotoModel.PLAY, 20))
        assertFalse(NiuBleNxt2PhotoPacing.supports(NiuPhotoModel.NXT2_CITI_2026, 20))
        assertFalse(NiuBleNxt2PhotoPacing.supports(NiuPhotoModel.NXT2_SPORT_2026, 20))
        assertFalse(NiuBleNxt2PhotoPacing.supports(NiuPhotoModel.NX_MARATHON_2026, 20))
        assertFalse(NiuBleNxt2PhotoPacing.supports(null, 21))

        var now = 0L
        var sleeps = 0
        val pacing = NiuBleNxt2PhotoPacing({ now }, { nanos ->
            sleeps++
            now += nanos
        })
        assertTrue(pacing.awaitFirstImageDelay({ false }, { true }))
        assertEquals(1_000_000_000L, now)
        assertTrue(sleeps > 0)
        pacing.startImage()
        val start = now
        assertTrue(pacing.awaitImageInfo({ false }, { true }))
        assertEquals(start + 160_000_000L, now)
        assertTrue(pacing.awaitNextChunk({ false }, { true }))
        assertEquals(start + 260_000_000L, now)
        pacing.noteChunkSent()
        assertTrue(pacing.awaitNextChunk({ false }, { true }))
        assertEquals(start + 278_000_000L, now)

        // A slow ACK already consumed 500 ms; it is not stacked as extra sleep.
        pacing.noteChunkSent()
        now += 500_000_000L
        val sleepsBefore = sleeps
        assertTrue(pacing.awaitNextChunk({ false }, { true }))
        assertEquals(sleepsBefore, sleeps)

        // A new image whose start/control already consumed the offsets waits only on demand.
        pacing.startImage()
        val start2 = now
        now += 300_000_000L
        val beforeElapsed = sleeps
        assertTrue(pacing.awaitImageInfo({ false }, { true }))
        assertTrue(pacing.awaitNextChunk({ false }, { true }))
        assertEquals(beforeElapsed, sleeps)
        pacing.noteChunkSent()
        assertTrue(pacing.awaitNextChunk({ false }, { true }))
        assertEquals(start2 + 318_000_000L, now)

        // Cancellation and binding loss are observed during each bounded slice.
        var checks = 0
        val cancelled = NiuBleNxt2PhotoPacing({ now }, { nanos ->
            checks++
            now += nanos
        })
        assertFalse(cancelled.awaitFirstImageDelay({ checks >= 2 }, { true }))
        assertEquals(2, checks)
        checks = 0
        val invalid = NiuBleNxt2PhotoPacing({ now }, { nanos ->
            checks++
            now += nanos
        })
        assertFalse(invalid.awaitFirstImageDelay({ false }, { checks < 2 }))
        assertEquals(2, checks)
    }

    @Test fun nxt2PacingRunsOnTransferPathAndSlowAckDoesNotStackSleep() {
        val file = ByteArray(1000) { (it * 7).toByte() }
        val settings = NiuPhotoOptions(
            model = NiuPhotoModel.NXT2_CITI_2026,
            values = mapOf(NiuPhotoField.GROUP to 2),
        ).applyTo(NiuBleSettings(mtu = 517))
        var now = 0L
        var sleeps = 0
        val pacing = NiuBleNxt2PhotoPacing({ now }, { nanos ->
            sleeps++
            now += nanos
        })
        val loopback = NiuBleLocalLoopbackSession(mtu = 517, protocolVersion = 21)
        val events = mutableListOf<Triple<String, Long, Int>>()
        var advancedAck = false
        val timed = object : NiuBleFileSession by loopback {
            override fun send(event: NiuBleFileEvent): Boolean {
                val ok = loopback.send(event)
                if (ok) {
                    val label = when (event) {
                        is NiuBleFileEvent.TransferStart -> "start"
                        is NiuBleFileEvent.DataChunk -> "chunk${event.index}"
                        is NiuBleFileEvent.ConfirmRequest -> "confirm"
                    }
                    events += Triple(label, now, sleeps)
                }
                return ok
            }

            override fun receiveAck(timeoutMillis: Long): NiuBleFileAck? {
                val ack = loopback.receiveAck(timeoutMillis)
                if (ack != null && !advancedAck && ack.throughIndex == 1) {
                    advancedAck = true
                    now += 500_000_000L
                }
                return ack
            }
        }
        NiuBleFileTransfer.resetNxt2PhotoStream(timed)
        val result = NiuBleFileTransfer.transfer(
            file,
            settings,
            timed,
            verifyReassembled = { loopback.assembledBytes()?.contentEquals(file) == true },
            photoPacing = pacing,
        )
        assertTrue(result.reason ?: "success", result.success)
        fun at(label: String) = events.first { it.first == label }
        assertEquals(1_000_000_000L, at("start").second)
        assertEquals(1_260_000_000L, at("chunk0").second)
        assertEquals(1_278_000_000L, at("chunk1").second)
        assertEquals(1_778_000_000L, at("chunk2").second)
        assertEquals(at("chunk1").third, at("chunk2").third)

        events.clear()
        val beforeSecond = now
        val second = NiuBleFileTransfer.transfer(
            file,
            settings,
            timed,
            verifyReassembled = { loopback.assembledBytes()?.contentEquals(file) == true },
            photoPacing = pacing,
        )
        assertTrue(second.reason ?: "success", second.success)
        assertEquals(beforeSecond, at("start").second)
    }

    @Test fun nxt2Sport2026SharesLive21PacingAndActual20StaysIsolated() {
        val file = ByteArray(1000) { (it * 5).toByte() }
        val settings = NiuPhotoOptions(
            model = NiuPhotoModel.NXT2_SPORT_2026,
            values = mapOf(NiuPhotoField.GROUP to 2),
        ).applyTo(NiuBleSettings(mtu = 517))
        assertEquals(494, settings.payloadLimit)
        var now = 0L
        var sleeps = 0
        val pacing = NiuBleNxt2PhotoPacing({ now }, { nanos ->
            sleeps++
            now += nanos
        })
        val loopback = NiuBleLocalLoopbackSession(mtu = 517, protocolVersion = 21)
        val events = mutableListOf<Pair<String, Long>>()
        val timed = object : NiuBleFileSession by loopback {
            override fun send(event: NiuBleFileEvent): Boolean {
                val ok = loopback.send(event)
                if (ok) {
                    val label = when (event) {
                        is NiuBleFileEvent.TransferStart -> "start"
                        is NiuBleFileEvent.DataChunk -> "chunk${event.index}"
                        is NiuBleFileEvent.ConfirmRequest -> "confirm"
                    }
                    events += label to now
                }
                return ok
            }
        }
        NiuBleFileTransfer.resetNxt2PhotoStream(timed)
        val result = NiuBleFileTransfer.transfer(
            file,
            settings,
            timed,
            verifyReassembled = { loopback.assembledBytes()?.contentEquals(file) == true },
            photoPacing = pacing,
        )
        assertTrue(result.reason ?: "success", result.success)
        fun at(label: String) = events.first { it.first == label }.second
        assertEquals(1_000_000_000L, at("start"))
        assertEquals(1_260_000_000L, at("chunk0"))
        assertEquals(1_278_000_000L, at("chunk1"))
        assertEquals(1_296_000_000L, at("chunk2"))
        assertTrue(sleeps > 0)

        events.clear()
        val beforeSecond = now
        val second = NiuBleFileTransfer.transfer(
            file,
            settings,
            timed,
            verifyReassembled = { loopback.assembledBytes()?.contentEquals(file) == true },
            photoPacing = pacing,
        )
        assertTrue(second.reason ?: "success", second.success)
        assertEquals(beforeSecond, at("start"))

        var clockCalls = 0
        var otherSleeps = 0
        val spy = NiuBleNxt2PhotoPacing({ clockCalls++; 0L }, { otherSleeps++ })
        val loopback20 = NiuBleLocalLoopbackSession(mtu = 517, protocolVersion = 20)
        val result20 = NiuBleFileTransfer.transfer(file, settings, loopback20, photoPacing = spy)
        assertTrue(result20.reason ?: "success", result20.success)
        assertEquals(0, clockCalls)
        assertEquals(0, otherSleeps)
    }

    @Test fun nxt2PacingCancellationBindingLossAndActual20StayIsolated() {
        val file = ByteArray(1000) { (it * 3).toByte() }
        val settings = NiuPhotoOptions(model = NiuPhotoModel.NXT2_CITI_2026)
            .applyTo(NiuBleSettings(mtu = 517))
        for (bindingLoss in listOf(false, true)) {
            var now = 0L
            var cancelled = false
            val loopback = NiuBleLocalLoopbackSession(mtu = 517, protocolVersion = 21)
            var sleeps = 0
            val pacing = NiuBleNxt2PhotoPacing({ now }, { nanos ->
                sleeps++
                now += nanos
                if (sleeps >= 5) {
                    if (bindingLoss) loopback.disconnect() else cancelled = true
                }
            })
            var sent = false
            val timed = object : NiuBleFileSession by loopback {
                override fun send(event: NiuBleFileEvent): Boolean {
                    sent = true
                    return loopback.send(event)
                }
            }
            NiuBleFileTransfer.resetNxt2PhotoStream(timed)
            val result = NiuBleFileTransfer.transfer(
                file,
                settings,
                timed,
                isCancelled = { cancelled },
                photoPacing = pacing,
            )
            assertFalse(result.success)
            assertFalse(sent)
            assertTrue(result.reason.orEmpty().contains(if (bindingLoss) "断开" else "取消"))
        }

        // Same model on an actual v20 session never consults pacing.
        var clockCalls = 0
        var sleeps = 0
        val spy = NiuBleNxt2PhotoPacing({ clockCalls++; 0L }, { sleeps++ })
        val loopback20 = NiuBleLocalLoopbackSession(mtu = 517, protocolVersion = 20)
        val result20 = NiuBleFileTransfer.transfer(
            file,
            settings,
            loopback20,
            photoPacing = spy,
        )
        assertTrue(result20.reason ?: "success", result20.success)
        assertEquals(0, clockCalls)
        assertEquals(0, sleeps)
    }

    private fun assertRejected(expected: String, result: NiuBleInnerAckResult) {
        assertTrue(result is NiuBleInnerAckResult.Rejected)
        assertTrue(
            (result as NiuBleInnerAckResult.Rejected).reason,
            result.reason.contains(expected),
        )
    }

    /**
     * Offline semantic peer for legacy 10/20 mixed writes. It builds real 509/464-byte
     * chunk frames, records write modes and uses virtual time so ACK ordering is asserted
     * without any sleep or radio access.
     */
    private class MixedRecordingSession(
        override val mtu: Int,
        override val protocolVersion: Int,
        override val connectionId: Long = 9L,
        override val supportsMixedLegacyWrites: Boolean = true,
        private val ackDelayMillis: Long = 97L,
        private val earlyAckDuringTailWrite: Boolean = false,
        private val wrongEarlyAck: Boolean = false,
        private val disconnectOnAck: Boolean = false,
    ) : NiuBleFileSession {
        override var ready: Boolean = true
            private set
        var now: Long = 0L
        var tailCompletedAt: Long = -1L
            private set
        var ackDueAt: Long = -1L
            private set
        var ackWaitAt: Long = -1L
            private set
        var ackIndex: Int = -1
            private set
        var confirmRequests: Int = 0
            private set
        val writeIndexes = mutableListOf<Int>()
        val writeModes = mutableListOf<NiuBleWriteMode>()
        val writeValueLengths = mutableListOf<Int>()
        private var chunkCount = 0
        private var payloadBudget = 0
        private var groupSize = 0
        private var tailIndex = -1
        private var pendingAck: NiuBleFileAck? = null
        private var pendingEarly: NiuBleFileAck? = null

        override fun send(event: NiuBleFileEvent): Boolean {
            if (!ready) return false
            when (event) {
                is NiuBleFileEvent.TransferStart -> {
                    assertEquals(NiuBleWriteMode.ACKNOWLEDGED, event.writeMode)
                    chunkCount = event.chunkCount
                    payloadBudget = event.payloadBudget
                    groupSize = event.groupSize
                    if (chunkCount <= 0 || payloadBudget <= 0 || groupSize <= 0) {
                        ready = false
                        return false
                    }
                }
                is NiuBleFileEvent.DataChunk -> {
                    writeIndexes += event.index
                    writeModes += event.writeMode
                    val frame = NiuBleImageFrame.chunk(
                        version = protocolVersion,
                        target = 0x12,
                        index = event.index,
                        retransmit = false,
                        payload = event.payload,
                    ) ?: run {
                        ready = false
                        return false
                    }
                    writeValueLengths += frame.size
                    now += if (event.writeMode == NiuBleWriteMode.NO_RESPONSE) 2 else 5
                    if (!supportsMixedLegacyWrites ||
                        event.writeMode != NiuBleWriteMode.ACKNOWLEDGED ||
                        event.index !in 0 until chunkCount
                    ) {
                        return ready
                    }
                    val groupStart = (event.index / groupSize) * groupSize
                    val groupEnd = minOf(groupStart + groupSize - 1, chunkCount - 1)
                    if (event.index == groupEnd) {
                        tailIndex = event.index
                        tailCompletedAt = now
                        ackDueAt = now + ackDelayMillis
                        if (earlyAckDuringTailWrite) {
                            pendingEarly = NiuBleFileAck(
                                connectionId = connectionId,
                                throughIndex = if (wrongEarlyAck) event.index + 1 else event.index,
                                missing = emptyList(),
                            )
                        }
                    }
                }
                is NiuBleFileEvent.ConfirmRequest -> {
                    confirmRequests++
                    pendingAck = NiuBleFileAck(connectionId, event.throughIndex, emptyList())
                }
            }
            return ready
        }

        override fun receiveAck(timeoutMillis: Long): NiuBleFileAck? {
            if (!supportsMixedLegacyWrites) return pendingAck.also { pendingAck = null }
            if (ackWaitAt < 0) ackWaitAt = now
            if (tailIndex < 0 || ackDueAt < 0) return null
            if (now + timeoutMillis < ackDueAt) return null
            now = ackDueAt
            val ack = pendingEarly ?: NiuBleFileAck(connectionId, tailIndex, emptyList())
            pendingEarly = null
            ackIndex = ack.throughIndex
            if (disconnectOnAck) ready = false
            return ack
        }
    }

    private class FakeSession(
        private val disconnectAtSend: Int? = null,
        val sessionId: Long = 9,
        private val disconnectOnAck: Boolean = false,
        private val changeConnectionOnAck: Boolean = false,
        private val ack: (Int) -> NiuBleFileAck?,
    ) : NiuBleFileSession {
        override var connectionId: Long = sessionId
            private set
        override var ready: Boolean = true
            private set
        override val mtu: Int = 100
        override val protocolVersion: Int = 21
        var sends: Int = 0
            private set
        private var lastThrough: Int? = null

        override fun send(event: NiuBleFileEvent): Boolean {
            sends++
            if (disconnectAtSend != null && sends >= disconnectAtSend) ready = false
            if (!ready) return false
            if (event is NiuBleFileEvent.ConfirmRequest) lastThrough = event.throughIndex
            return true
        }

        override fun receiveAck(timeoutMillis: Long): NiuBleFileAck? {
            val through = lastThrough ?: return null
            lastThrough = null
            val result = ack(through)
            if (result != null) {
                if (disconnectOnAck) ready = false
                if (changeConnectionOnAck) connectionId += 1
            }
            return result
        }
    }
}
