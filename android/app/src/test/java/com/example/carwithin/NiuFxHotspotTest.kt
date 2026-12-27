package com.example.carwithin

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuFxHotspotTest {
    private val profile = NiuJoinProfile("测试", "abcdefgh")
    private val key = "0123456789abcdef"
    private fun hex(value: String) = NiuKqiCrypto.hexToBytes(value)
    private fun hexString(bytes: ByteArray) = NiuKqiCrypto.bytesToHex(bytes).lowercase()
    private val ack = hex("5aa500049333c996")
    private val busyWifi = hex("5aa50004d33c1296")

    @Test fun nxProFieldNotificationsNeverReplaceTheRequestedStatusOrHideBusy() {
        val query = NiuFxHotspotProtocol.query(key)
        val setup = NiuHotspot20.configure(profile, 21)
        for (ready in listOf(false, true)) {
            val field = byteArrayOf(78, 87, 40, 1, 0, 0, 0, 0, 2, 0).copyOf(40)
            if (ready) byteArrayOf(192.toByte(), 168.toByte(), 83, 44, 2, 2).copyInto(field, 4)
            val notice = NiuHotspot20.bigFrameBytes(2, byteArrayOf(16, 0, 86) + field)
            assertNull(query.receive(notice))
            assertNull(setup.receive(notice))
        }
        assertNull(query.receive(NiuHotspot20.bigFrameBytes(0x82, byteArrayOf(0))))
        assertArrayEquals(readyStatus(), query.receive(maybeStatus()))
        assertTrue(setup.receive(busyWifi)!!.isEmpty())
        assertSame(NiuHotspotResult.WifiOccupied, setup.result)
    }

    private fun readyStatus(ip: String = "192.168.43.2"): ByteArray {
        val octets = ip.split('.').map { it.toInt().toByte() }
        val data = byteArrayOf(78, 87, 0, 1) + octets.toByteArray() + byteArrayOf(2, 2, 3, 3)
        return data.copyOf(40)
    }

    private fun maybeStatus(ip: String = "192.168.43.2"): ByteArray {
        val body = byteArrayOf(0x5a, 0xa5.toByte(), 0, 43, 0x81.toByte()) +
            ByteArray(40) { (readyStatus(ip)[it] + 0x33).toByte() }
        return body + body.sum().toByte() + byteArrayOf(0x96.toByte())
    }

    @Test fun phoneQueryAcceptsEmbeddedNwAndBothTextEncodingsWithoutFakingReadiness() {
        val address = "192.168.43.2"
        val text = "ip=$address:11119".toByteArray()
        val onlyAddress = readyStatus().copyOf(8).copyOf(40)
        for (payload in listOf(text, text.map { (it - 0x33).toByte() }.toByteArray(), byteArrayOf(7) + onlyAddress)) {
            val frame = NiuHotspot20.bigFrameBytes(0x81, payload)
            val query = NiuFxHotspotProtocol.query(key)
            assertNull(query.receive(frame.copyOfRange(0, 5)))
            assertArrayEquals(onlyAddress, query.receive(frame.copyOfRange(5, frame.size)))
            assertTrue(niuDecodeProjectionStatus(onlyAddress) is NiuProjectionStatusDecode.Invalid)
            val parsed = niuDecodeProjectionStatus(onlyAddress, allowMissingPhoneTcp = true)
                as NiuProjectionStatusDecode.Decoded
            assertFalse(parsed.snapshot.reportsTcpReady)
            assertEquals(address, parsed.snapshot.serverAddress.toString())
            frame[frame.lastIndex - 1]++
            assertTrue(NiuFxHotspotProtocol.query(key).receive(frame)!!.isEmpty())
        }
    }

    private fun challengeFrame(plainHex: String, challengeKey: String = key): ByteArray {
        val body = hex("012500" + NiuKqiCrypto.aesEncryptHex(plainHex, challengeKey))
        return body + hex(NiuKqiCrypto.checksum(hexString(body)))
    }

    @Test fun networkFrameUsesExactTlvOrderNoTag13AndFixedQueryEvenForCanModel() {
        val plan = NiuFxHotspotProtocol.plan(profile, key)
        assertArrayEquals(
            hex("5aa50023133c333334343f333334343d33333919e8be1be2c83e33333b9495969798999a9b4796"),
            plan.setupFrame,
        )
        val payloadSize = plan.setupFrame.size - 7
        assertEquals(32, payloadSize)
        val payload = ByteArray(payloadSize) { (plan.setupFrame[5 + it] - 0x33).toByte() }
        val tags = mutableListOf<Int>()
        var index = 0
        while (index < payload.size) {
            val tag = payload[index].toInt() and 0xFF
            val length = ((payload[index + 1].toInt() and 0xFF) shl 16) or
                ((payload[index + 2].toInt() and 0xFF) shl 8) or (payload[index + 3].toInt() and 0xFF)
            val value = payload.copyOfRange(index + 4, index + 4 + length)
            tags += tag
            when (tag) {
                9 -> assertArrayEquals(byteArrayOf(1), value)
                12 -> assertArrayEquals(byteArrayOf(1), value)
                10 -> assertArrayEquals("测试".toByteArray(), value)
                11 -> assertArrayEquals("abcdefgh".toByteArray(), value)
                else -> fail("unexpected tag $tag")
            }
            index += 4 + length
        }
        assertEquals(listOf(9, 12, 10, 11), tags)
        assertFalse(tags.contains(13))
        assertEquals(0x96.toByte(), plan.setupFrame.last())
        var sum = 0
        for (i in 0 until plan.setupFrame.size - 2) sum += plan.setupFrame[i].toInt() and 0xFF
        assertEquals(sum.toByte(), plan.setupFrame[plan.setupFrame.size - 2])
        assertEquals(0x96.toByte(), plan.setupFrame.last())

        val query = NiuFxHotspotProtocol.query("any-session-key")
        assertArrayEquals(hex("5aa50006014333890596"), query.frame)
        query.frame.fill(0)
        plan.wipe()
        assertTrue(plan.setupFrame.all { it == 0.toByte() })
        assertTrue(plan.prepFrames.all { frame -> frame.all { it == 0.toByte() } })
    }

    @Test fun preparationFramesMatchExactReadOnlyVectorsAndChecksums() {
        val vectorKey = "000102030405060708090a0b0c0d0e0f"
        val plan = NiuFxHotspotProtocol.plan(profile, vectorKey, 1700000000L)
        assertEquals(6, plan.prepFrames.size)
        assertArrayEquals(hex("0105009e98b116ae651b655a58a6476a046f889a"), plan.prepFrames[0])
        assertArrayEquals(hex("5aa5000a0273338298862433a896"), plan.prepFrames[1])
        assertArrayEquals(hex("010500be95528ed397feca0f00ced8058d19ad78"), plan.prepFrames[2])
        val next = NiuFxHotspotProtocol.plan(profile, vectorKey, 1700000001L)
        for (i in 0..2) assertFalse(plan.prepFrames[i].contentEquals(next.prepFrames[i]))
        next.wipe()
        for (invalid in listOf("", "0123456789abcde中", "z".repeat(32))) {
            assertTrue(runCatching { NiuFxHotspotProtocol.plan(profile, invalid) }.isFailure)
        }
        for (invalid in listOf(-1L, 0xffff_ffffL - 59)) {
            assertTrue(runCatching { NiuFxHotspotProtocol.plan(profile, key, invalid) }.isFailure)
        }
        val expected = listOf(
            Triple(1, "44000541001d", 13),
            Triple(1, "40004d40010941000810000010000610000710000c", 28),
            Triple(1, "40004d40010941000810000010000610000710000c", 28),
        )
        expected.forEachIndexed { i, (command, payloadHex, total) ->
            val frame = plan.prepFrames[i + 3]
            assertEquals(total, frame.size)
            assertEquals(0x5a, frame[0].toInt() and 0xFF)
            assertEquals(0xa5, frame[1].toInt() and 0xFF)
            assertEquals(0, frame[2].toInt())
            assertEquals((total - 4), frame[3].toInt() and 0xFF)
            assertEquals(command, frame[4].toInt() and 0xFF)
            val decoded = ByteArray(total - 7) { (frame[5 + it] - 0x33).toByte() }
            assertEquals(payloadHex, hexString(decoded))
            assertEquals(0x96.toByte(), frame.last())
            var sum = 0
            for (j in 0 until frame.size - 2) sum += frame[j].toInt() and 0xFF
            assertEquals(sum.toByte(), frame[frame.size - 2])
        }
        assertArrayEquals(plan.prepFrames[4], plan.prepFrames[5])
        assertEquals(200L, NIU_FX_HOTSPOT_PREP_SPACING_MS)
        assertEquals(1_000L, NIU_FX_HOTSPOT_POLL_INTERVAL_MS)
        assertEquals(18_000L, NIU_FX_HOTSPOT_POLL_BUDGET_MS)
        plan.wipe()
    }

    @Test fun secondaryChallengeEchoesFirstFourBytesWithZerosAndExistingChecksum() {
        val plainHex = "11223344556677889900aabbccddeeff"
        val challenge = challengeFrame(plainHex)
        val response = NiuFxHotspotProtocol.challengeResponse(challenge, key)!!
        val expectedPlain = "11223344" + "00".repeat(12)
        val expectedBody = hex("01a500" + NiuKqiCrypto.aesEncryptHex(expectedPlain, key))
        val expected = expectedBody + hex(NiuKqiCrypto.checksum(hexString(expectedBody)))
        assertArrayEquals(expected, response)
        assertEquals(20, response.size)
        assertEquals(0x01.toByte(), response[0])
        assertEquals(0xa5.toByte(), response[1])
        assertEquals(0x00.toByte(), response[2])
        assertTrue(NiuKqiCrypto.checksumOk(hexString(response)))
        assertNull(NiuFxHotspotProtocol.challengeResponse(challenge, null))
        assertNull(NiuFxHotspotProtocol.challengeResponse(challenge, "short"))
        assertNull(NiuFxHotspotProtocol.challengeResponse(challenge.copyOf(19), key))
        assertNull(NiuFxHotspotProtocol.challengeResponse(challenge + byteArrayOf(0), key))
        val badChecksum = challenge.copyOf().also { it[19] = (it[19] + 1).toByte() }
        assertNull(NiuFxHotspotProtocol.challengeResponse(badChecksum, key))
        val wrongHeader = challenge.copyOf().also { it[1] = 0x24 }
        assertNull(NiuFxHotspotProtocol.challengeResponse(wrongHeader, key))
    }

    private class Driver(plan: NiuFxHotspotPlan, keySource: () -> String?, permitted: () -> Boolean) {
        val session = NiuFxHotspotSetupSession(plan, keySource, permitted)
        val writes = mutableListOf<Pair<NiuFxHotspotWriteKind, ByteArray>>()
        var pending: NiuFxHotspotAction.DelayedWrite? = null
        var outcome: NiuFxHotspotOutcome? = null

        fun handle(actions: List<NiuFxHotspotAction>) {
            for (action in actions) {
                when (action) {
                    is NiuFxHotspotAction.Write -> writes += action.kind to action.frame.copyOf()
                    is NiuFxHotspotAction.DelayedWrite -> {
                        pending = action
                        return
                    }
                    is NiuFxHotspotAction.Finish -> {
                        outcome = action.outcome
                        return
                    }
                }
            }
        }

        fun start() = handle(session.start())

        fun fireDelayed(): Boolean {
            val action = pending ?: return false
            pending = null
            if (!session.markWriteStarted(action.kind)) {
                outcome = session.result ?: NiuFxHotspotOutcome.Rejected
                return false
            }
            writes += action.kind to action.frame.copyOf()
            return true
        }

        fun writeComplete(success: Boolean = true) = handle(session.onWriteCompleted(success))
        fun notify(bytes: ByteArray) = handle(session.onNotification(bytes))
    }

    private fun readyForSetup(plan: NiuFxHotspotPlan, permitted: () -> Boolean = { true }, keySource: () -> String? = { key }): Driver {
        val driver = Driver(plan, keySource, permitted)
        driver.start()
        repeat(5) {
            driver.writeComplete()
            assertTrue("prep delayed write should be scheduled", driver.pending != null)
            assertEquals(NiuFxHotspotWriteKind.PREPARATION, driver.pending?.kind)
            assertEquals(200L, driver.pending?.delayMs)
            assertTrue(driver.fireDelayed())
        }
        driver.writeComplete()
        assertNotNull(driver.pending)
        assertEquals(NiuFxHotspotWriteKind.SETUP, driver.pending?.kind)
        assertEquals(200L, driver.pending?.delayMs)
        assertTrue(driver.fireDelayed())
        return driver
    }

    @Test fun preparationIsSpacedIgnoredThenExactlyOneSetupWriteAndAckCompletes() {
        val plan = NiuFxHotspotProtocol.plan(profile, key)
        val driver = Driver(plan, { key }, { true })
        driver.start()
        assertEquals(1, driver.writes.size)
        assertEquals(NiuFxHotspotWriteKind.PREPARATION, driver.writes[0].first)
        // Unrelated/prep responses are ignored and cannot advance or finish the flow.
        driver.notify(ack)
        driver.notify(challengeFrame("11223344556677889900aabbccddeeff"))
        assertNull(driver.outcome)
        assertTrue(driver.pending == null)
        driver.writeComplete()
        assertEquals(200L, driver.pending?.delayMs)
        driver.notify(ack)
        assertNull(driver.outcome)
        assertTrue(driver.fireDelayed())
        repeat(4) {
            driver.writeComplete()
            assertEquals(200L, driver.pending?.delayMs)
            assertTrue(driver.fireDelayed())
        }
        assertEquals(6, driver.writes.count { it.first == NiuFxHotspotWriteKind.PREPARATION })
        assertEquals(0, driver.writes.count { it.first == NiuFxHotspotWriteKind.SETUP })
        driver.writeComplete()
        assertNotNull(driver.pending)
        assertEquals(NiuFxHotspotWriteKind.SETUP, driver.pending?.kind)
        assertEquals(200L, driver.pending?.delayMs)
        assertTrue(driver.fireDelayed())
        assertEquals(6, driver.writes.count { it.first == NiuFxHotspotWriteKind.PREPARATION })
        assertEquals(1, driver.writes.count { it.first == NiuFxHotspotWriteKind.SETUP })
        driver.writeComplete()
        assertNull(driver.outcome)
        driver.notify(ack)
        assertEquals(NiuFxHotspotOutcome.Acked, driver.outcome)
        assertNull(driver.pending)
        assertTrue(driver.session.onTimeout().isEmpty())
        assertTrue(driver.session.onNotification(ack).isEmpty())
        plan.wipe()
    }

    @Test fun explicitNegativeRepliesAndWriteFailuresNeverLookLikeTimeoutSuccess() {
        fun frame21(code: Int, value: Int): ByteArray {
            val body = byteArrayOf(0x5a, 0xa5.toByte(), 0, 4, code.toByte(), (value + 0x33).toByte())
            return body + body.sum().toByte() + byteArrayOf(0x96.toByte())
        }
        val badChecksum = frame21(0x93, 9).also { it[it.lastIndex - 1] = (it[it.lastIndex - 1] + 1).toByte() }
        for ((frame, expected) in listOf(
            busyWifi to NiuFxHotspotOutcome.WifiOccupied,
            frame21(0x93, 9) to NiuFxHotspotOutcome.StatusCode(9),
            frame21(0xd3, 6) to NiuFxHotspotOutcome.BluetoothOccupied,
            frame21(0xd3, 7) to NiuFxHotspotOutcome.Abnormal(7),
            badChecksum to NiuFxHotspotOutcome.Rejected,
        )) {
            val plan = NiuFxHotspotProtocol.plan(profile, key)
            val driver = readyForSetup(plan)
            driver.writeComplete(true)
            driver.notify(frame)
            assertEquals(expected, driver.outcome)
            assertEquals(1, driver.writes.count { it.first == NiuFxHotspotWriteKind.SETUP })
            plan.wipe()
        }
        val plan = NiuFxHotspotProtocol.plan(profile, key)
        val failedWrite = readyForSetup(plan)
        failedWrite.writeComplete(false)
        assertEquals(NiuFxHotspotOutcome.Rejected, failedWrite.outcome)
        assertEquals(1, failedWrite.writes.count { it.first == NiuFxHotspotWriteKind.SETUP })
        plan.wipe()

        // Timeout without a successful setup write is rejected, never unacknowledged success.
        val earlyPlan = NiuFxHotspotProtocol.plan(profile, key)
        val early = Driver(earlyPlan, { key }, { true })
        early.start()
        early.handle(early.session.onTimeout())
        assertEquals(NiuFxHotspotOutcome.Rejected, early.outcome)
        earlyPlan.wipe()
    }

    @Test fun timeoutAfterSuccessfulGattWriteIsOnlyUnacknowledgedReadOnlyAndCancellationStillRejects() {
        val plan = NiuFxHotspotProtocol.plan(profile, key)
        val driver = readyForSetup(plan)
        driver.writeComplete(true)
        driver.handle(driver.session.onTimeout())
        assertEquals(NiuFxHotspotOutcome.AckAbsentAfterWrite, driver.outcome)
        assertEquals(1, driver.writes.count { it.first == NiuFxHotspotWriteKind.SETUP })
        assertEquals(NiuNetworkReply.WriteUnacknowledged, NiuFxHotspotOutcome.AckAbsentAfterWrite.toNetworkReply())
        plan.wipe()

        val partialPlan = NiuFxHotspotProtocol.plan(profile, key)
        val partial = readyForSetup(partialPlan)
        partial.writeComplete(true)
        partial.notify(ack.copyOf(6))
        partial.handle(partial.session.onTimeout())
        assertEquals(NiuFxHotspotOutcome.Rejected, partial.outcome)
        partialPlan.wipe()

        val cancelPlan = NiuFxHotspotProtocol.plan(profile, key)
        var allowed = true
        val cancel = readyForSetup(cancelPlan, { allowed })
        cancel.writeComplete(true)
        allowed = false
        cancel.handle(cancel.session.onTimeout())
        assertEquals(NiuFxHotspotOutcome.Rejected, cancel.outcome)
        cancelPlan.wipe()
    }

    @Test fun challengeIsAnsweredOnceOnlyWithValidKeyAndChecksumAndAllowedOperation() {
        val expectedPlain = "11223344" + "00".repeat(12)
        val expectedBody = hex("01a500" + NiuKqiCrypto.aesEncryptHex(expectedPlain, key))
        val expectedResponse = expectedBody + hex(NiuKqiCrypto.checksum(hexString(expectedBody)))
        val challenge = challengeFrame("11223344556677889900aabbccddeeff")

        val plan = NiuFxHotspotProtocol.plan(profile, key)
        val driver = readyForSetup(plan)
        // Challenge before setup write completion is queued and answered only after GATT write success.
        driver.notify(challenge)
        assertEquals(0, driver.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
        driver.writeComplete(true)
        assertEquals(1, driver.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
        assertArrayEquals(expectedResponse, driver.writes.last().second)
        assertTrue(driver.session.challenged)
        // ACK while the challenge response write is in flight waits for write completion.
        driver.notify(ack)
        assertNull(driver.outcome)
        driver.writeComplete(true)
        assertEquals(NiuFxHotspotOutcome.Acked, driver.outcome)
        assertEquals(1, driver.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
        plan.wipe()

        // Duplicate challenge never produces a second response and fails closed during setup.
        val duplicatePlan = NiuFxHotspotProtocol.plan(profile, key)
        val duplicate = readyForSetup(duplicatePlan)
        duplicate.writeComplete(true)
        duplicate.notify(challenge)
        assertEquals(1, duplicate.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
        duplicate.writeComplete(true)
        duplicate.notify(challenge)
        assertEquals(NiuFxHotspotOutcome.Rejected, duplicate.outcome)
        assertEquals(1, duplicate.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
        duplicatePlan.wipe()

        // One additional distinct valid challenge is answered once; a third or duplicate fails closed.
        val distinctPlain = "5566778899aabbccddeeff0011223344"
        val distinctChallenge = challengeFrame(distinctPlain)
        val distinctExpectedPlain = "55667788" + "00".repeat(12)
        val distinctExpectedBody = hex("01a500" + NiuKqiCrypto.aesEncryptHex(distinctExpectedPlain, key))
        val distinctExpected = distinctExpectedBody + hex(NiuKqiCrypto.checksum(hexString(distinctExpectedBody)))
        val secondPlan = NiuFxHotspotProtocol.plan(profile, key)
        val second = readyForSetup(secondPlan)
        second.writeComplete(true)
        second.notify(challenge)
        assertEquals(1, second.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
        second.writeComplete(true)
        second.notify(distinctChallenge)
        assertEquals(2, second.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
        assertArrayEquals(distinctExpected, second.writes.last().second)
        second.writeComplete(true)
        second.notify(distinctChallenge)
        assertEquals(NiuFxHotspotOutcome.Rejected, second.outcome)
        assertEquals(2, second.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
        secondPlan.wipe()

        val thirdPlan = NiuFxHotspotProtocol.plan(profile, key)
        val third = readyForSetup(thirdPlan)
        third.writeComplete(true)
        third.notify(challenge)
        third.writeComplete(true)
        third.notify(distinctChallenge)
        third.writeComplete(true)
        third.notify(challengeFrame("0102030405060708090a0b0c0d0e0f10"))
        assertEquals(NiuFxHotspotOutcome.Rejected, third.outcome)
        assertEquals(2, third.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
        thirdPlan.wipe()

        // Bad checksum/size and missing session key never produce a response.
        for (badFrame in listOf(challenge.copyOf().also { it[19]++ }, challenge.copyOf(19))) {
            val badPlan = NiuFxHotspotProtocol.plan(profile, key)
            val badDriver = readyForSetup(badPlan)
            badDriver.writeComplete(true)
            badDriver.notify(badFrame)
            assertEquals(NiuFxHotspotOutcome.Rejected, badDriver.outcome)
            assertEquals(0, badDriver.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
            badPlan.wipe()
        }
        val missingKeyPlan = NiuFxHotspotProtocol.plan(profile, key)
        var keyNow: String? = key
        val missingKey = readyForSetup(missingKeyPlan, keySource = { keyNow })
        missingKey.writeComplete(true)
        keyNow = null
        missingKey.notify(challenge)
        assertEquals(NiuFxHotspotOutcome.Rejected, missingKey.outcome)
        assertEquals(0, missingKey.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
        missingKeyPlan.wipe()

        // Not permitted any more: never answer or write again.
        val deniedPlan = NiuFxHotspotProtocol.plan(profile, key)
        var allowed = true
        val denied = readyForSetup(deniedPlan, { allowed })
        allowed = false
        denied.notify(challenge)
        assertEquals(NiuFxHotspotOutcome.Rejected, denied.outcome)
        assertEquals(0, denied.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
        deniedPlan.wipe()
    }

    @Test fun recoveredSessionResumesOnlyPollingAndNeverSubmitsAnotherPassword() {
        fun session(generation: Long): NiuNetworkSetupAttempt {
            val adapter = NiuHotspotAdapter(FakeLegacy(fxSupported = true, generation = generation))
            return NiuNetworkSetupAttempt(NiuProjectionSessionCoordinator(adapter, generation),
                NiuConnectionMode.PHONE_HOTSPOT, InstrumentModel.NIU_FX_PRO_2025, adapter)
        }
        val first = session(7)
        val next = session(8)
        assertFalse(next.resumePhonePolling(first, next.session))
        assertNotNull(first.request(first.session, profile))
        assertTrue(first.accept(first.session, NiuNetworkReply.WriteUnacknowledged))
        assertFalse(next.resumePhonePolling(first, first.session))
        assertTrue(next.resumePhonePolling(first, next.session))
        assertFalse(first.fxPhoneCompatibility)
        assertTrue(next.fxPhoneCompatibility)
        assertNull(next.request(next.session, profile))
        next.endFxPolling()
    }

    private class FakeLegacy(
        var keyNow: String? = "0123456789abcdef",
        var auth: Boolean = true,
        var idle: Boolean = true,
        var fxSupported: Boolean = false,
        var legacyReply: NiuNetworkReply = NiuNetworkReply.Accepted,
        var fxReply: NiuNetworkReply = NiuNetworkReply.Accepted,
        override var generation: Long = 7L,
        override var protocolVersion: Int? = 20,
        override var supportsVehicleNetwork: Boolean? = false,
    ) : NiuHotspotBusiness {
        override val vehicleName: String = "car"
        override val deviceDigest: String? = "d".repeat(64)
        override val canPrepareDashboard: Boolean = true
        val events = mutableListOf<String>()
        var statusData: ByteArray = ByteArray(40)
        var statusGeneration: Long = generation
        var fxStatusMiss = false
        override val supportsFxPhoneHotspot: Boolean get() = fxSupported
        override fun authorized() = auth && keyNow != null
        override fun navigationIdle() = idle
        override fun prepareDashboard(generation: Long, timeoutMs: Long): NiuNetworkReply {
            events += "prepareDashboard"
            return NiuNetworkReply.DashboardRequested
        }
        override fun startHotConfig(profile: NiuJoinProfile, type: Int, generation: Long, timeoutMs: Long): NiuNetworkReply {
            events += "legacyPhone$type"
            return legacyReply
        }
        override fun startVehicleNetwork(profile: NiuJoinProfile, generation: Long, timeoutMs: Long): NiuNetworkReply {
            events += "legacyVehicle"
            return legacyReply
        }
        override fun startFxPhoneHotspotGuarded(
            profile: NiuJoinProfile,
            generation: Long,
            timeoutMs: Long,
            stillValid: () -> Boolean,
        ): NiuNetworkReply {
            events += "fxPhone"
            return fxReply
        }
        private fun status() = NiuAuthorizedProjectionStatusReply(statusGeneration, NiuProjectionNavigationReply.ALLOWED_IDLE, statusData)
        override fun readHotspotStatus(generation: Long, timeoutMs: Long): NiuAuthorizedProjectionStatusReply {
            events += "readHotspot"
            return status()
        }
        override fun readTcpStatus(type: Int, generation: Long, timeoutMs: Long): NiuAuthorizedProjectionStatusReply {
            events += "readTcp$type"
            return status()
        }
        override fun readFxHotspotStatus(generation: Long, timeoutMs: Long): NiuAuthorizedProjectionStatusReply? {
            events += "readFx"
            if (fxStatusMiss) return null
            return status()
        }
    }

    @Test fun fxWrapperUsesV21FramesOnlyOnNegotiatedV21AndWipesCredentialPlan() {
        val legacy = FakeLegacy(protocolVersion = 20, fxSupported = false)
        var capturedPlan: NiuFxHotspotPlan? = null
        var capturedFrameHex = ""
        var outcome: NiuFxHotspotOutcome = NiuFxHotspotOutcome.Acked
        var timeoutSeen = 0L
        val wrapper = NiuFxPhoneHotspot(
            legacy = legacy,
            exchangeSetup = { plan, timeout, _ ->
                capturedPlan = plan
                capturedFrameHex = hexString(plan.setupFrame)
                timeoutSeen = timeout
                outcome
            },
            readFxStatus = { _, _ -> null },
            sessionKey = { legacy.keyNow },
            negotiatedProtocolVersion = 21,
        )
        assertTrue(wrapper.supportsFxPhoneHotspot)
        assertEquals(NiuNetworkReply.Accepted, wrapper.startFxPhoneHotspotGuarded(profile, 7, 5_000L) { true })
        assertEquals(5_000L, timeoutSeen)
        assertEquals(
            "5aa50023133c333334343f333334343d33333919e8be1be2c83e33333b9495969798999a9b4796",
            capturedFrameHex,
        )
        assertTrue(capturedPlan!!.setupFrame.all { it == 0.toByte() })
        assertTrue(capturedPlan!!.prepFrames.all { f -> f.all { it == 0.toByte() } })
        assertTrue(legacy.events.isEmpty())

        outcome = NiuFxHotspotOutcome.AckAbsentAfterWrite
        assertEquals(NiuNetworkReply.WriteUnacknowledged, wrapper.startFxPhoneHotspotGuarded(profile, 7, 5_000L) { true })
        outcome = NiuFxHotspotOutcome.WifiOccupied
        assertEquals(NiuNetworkReply.ChannelOccupied, wrapper.startFxPhoneHotspotGuarded(profile, 7, 5_000L) { true })
        outcome = NiuFxHotspotOutcome.StatusCode(4)
        assertEquals(NiuNetworkReply.StatusCode(4), wrapper.startFxPhoneHotspotGuarded(profile, 7, 5_000L) { true })
        outcome = NiuFxHotspotOutcome.Acked
        assertSame(NiuNetworkReply.Rejected, wrapper.startFxPhoneHotspotGuarded(profile, 8, 5_000L) { true })
        assertSame(NiuNetworkReply.Rejected, wrapper.startFxPhoneHotspotGuarded(profile, 7, 5_000L) { false })
        assertSame(NiuNetworkReply.Rejected, wrapper.startFxPhoneHotspotGuarded(NiuJoinProfile("ap", ""), 7, 5_000L) { true })
        legacy.idle = false
        assertSame(NiuNetworkReply.Rejected, wrapper.startFxPhoneHotspotGuarded(profile, 7, 5_000L) { true })
        legacy.idle = true
        legacy.keyNow = null
        assertSame(NiuNetworkReply.Rejected, wrapper.startFxPhoneHotspotGuarded(profile, 7, 5_000L) { true })

        // Non-FX modes still delegate to legacy unchanged.
        legacy.events.clear()
        assertEquals(NiuNetworkReply.Accepted, wrapper.startHotConfig(profile, 1, 7, 5_000L))
        assertEquals(listOf("legacyPhone1"), legacy.events)
    }

    @Test fun fxWrapperFixedStatusQueryUses40ByteNwAndScopesStaleToken() {
        val legacy = FakeLegacy()
        var queryRef: NiuHotspot20? = null
        var queryHex = ""
        var data = readyStatus()
        var mutateAfterRead: (() -> Unit)? = null
        val wrapper = NiuFxPhoneHotspot(
            legacy = legacy,
            exchangeSetup = { _, _, _ -> NiuFxHotspotOutcome.Rejected },
            readFxStatus = { op, _ ->
                if (queryRef == null) {
                    queryRef = op
                    queryHex = hexString(op.frame)
                }
                mutateAfterRead?.invoke()
                data
            },
            sessionKey = { legacy.keyNow },
            negotiatedProtocolVersion = 21,
        )
        val reply = wrapper.readFxHotspotStatus(7, 1_000L)
        assertNotNull(reply)
        assertArrayEquals(data, reply!!.data)
        assertEquals(40, reply.data.size)
        assertEquals("5aa50006014333890596", queryHex)
        assertTrue(queryRef!!.frame.all { it == 0.toByte() })

        data = ByteArray(39)
        assertNull(wrapper.readFxHotspotStatus(7, 1_000L))
        data = readyStatus()
        assertNull(wrapper.readFxHotspotStatus(8, 1_000L))
        legacy.auth = false
        assertNull(wrapper.readFxHotspotStatus(7, 1_000L))
        legacy.auth = true
        mutateAfterRead = { legacy.generation = 8L }
        assertNull(wrapper.readFxHotspotStatus(7, 1_000L))
    }

    @Test fun fxWrapperKeepsNegotiatedV20OnLegacyV20HotspotChain() {
        val legacy = FakeLegacy(protocolVersion = 20)
        var fxCalled = false
        val wrapper = NiuFxPhoneHotspot(
            legacy = legacy,
            exchangeSetup = { _, _, _ -> fxCalled = true; NiuFxHotspotOutcome.Acked },
            readFxStatus = { _, _ -> fxCalled = true; readyStatus() },
            sessionKey = { legacy.keyNow },
            negotiatedProtocolVersion = 20,
        )
        assertFalse(wrapper.supportsFxPhoneHotspot)
        assertSame(NiuNetworkReply.Rejected, wrapper.startFxPhoneHotspotGuarded(profile, 7, 5_000L) { true })
        assertNull(wrapper.readFxHotspotStatus(7, 1_000L))
        assertFalse(fxCalled)
        assertEquals(NiuNetworkReply.Accepted, wrapper.startHotConfig(profile, 1, 7, 5_000L))
        assertNotNull(wrapper.readTcpStatus(1, 7, 1_000L))
        assertEquals(listOf("legacyPhone1", "readTcp1"), legacy.events)
    }

    @Test fun fxWrapperRetriesCanTableAfterShortReplyBeforeStatusNotice() {
        val legacy = FakeLegacy()
        val canStatus = readyStatus("192.168.43.10")
        val notice = readyStatus("192.168.43.9")
        val queries = mutableListOf<String>()
        fun wrapper(replies: List<ByteArray>) = NiuFxPhoneHotspot(
            legacy = legacy,
            exchangeSetup = { _, _, _ -> NiuFxHotspotOutcome.Rejected },
            readFxStatus = { op, _ ->
                queries += hexString(op.frame)
                replies.getOrElse(queries.size - 1) { byteArrayOf() }
            },
            sessionKey = { legacy.keyNow },
            negotiatedProtocolVersion = 21,
            readStatusNotice = { notice },
        )
        // A short ordinary reply triggers one CAN-table query, whose 40-byte status wins.
        assertArrayEquals(canStatus, wrapper(listOf(byteArrayOf(), canStatus)).readFxHotspotStatus(7, 1_000L)!!.data)
        assertEquals("5aa50006014333890596", queries[0])
        assertEquals("5aa5000601383362d396", queries[1])
        // A complete ordinary reply never performs the extra CAN query.
        queries.clear()
        val ordinaryStatus = readyStatus("192.168.43.8")
        assertArrayEquals(ordinaryStatus, wrapper(listOf(ordinaryStatus)).readFxHotspotStatus(7, 1_000L)!!.data)
        assertEquals(1, queries.size)
        // Both queries short -> the validated proactive status notice is still the fallback.
        queries.clear()
        assertArrayEquals(notice, wrapper(listOf(byteArrayOf(), byteArrayOf())).readFxHotspotStatus(7, 1_000L)!!.data)
        assertEquals(2, queries.size)
    }

    @Test fun fxWrapperUsesValidatedStatusNoticeOnlyWhenQueryCarriesNoStatus() {
        val legacy = FakeLegacy()
        val notice = readyStatus("192.168.43.9")
        var queryData: ByteArray = byteArrayOf()
        var noticeData: ByteArray? = notice
        val wrapper = NiuFxPhoneHotspot(
            legacy = legacy,
            exchangeSetup = { _, _, _ -> NiuFxHotspotOutcome.Rejected },
            readFxStatus = { _, _ -> queryData },
            sessionKey = { legacy.keyNow },
            negotiatedProtocolVersion = 21,
            readStatusNotice = { noticeData },
        )
        val reply = wrapper.readFxHotspotStatus(7, 1_000L)
        assertNotNull(reply)
        assertArrayEquals(notice, reply!!.data)
        // A complete 40-byte query reply still wins over an older notification.
        queryData = readyStatus("192.168.43.10")
        assertArrayEquals(queryData, wrapper.readFxHotspotStatus(7, 1_000L)!!.data)
        // Without a complete 40-byte notice, no status is fabricated.
        queryData = byteArrayOf()
        noticeData = ByteArray(39)
        assertNull(wrapper.readFxHotspotStatus(7, 1_000L))
        legacy.auth = false
        noticeData = notice
        assertNull(wrapper.readFxHotspotStatus(7, 1_000L))
    }

    @Test fun adapterUsesAuthorizedHotspotForAllNiuWifiModels() {
        for (model in InstrumentModel.entries.filter { it.usesNiu }) {
            val link = FakeLegacy(fxSupported = true)
            link.statusData = readyStatus()
            val adapter = NiuHotspotAdapter(link)
            val session = NiuProjectionSessionCoordinator(adapter, 7)
            fun attempt(mode: NiuConnectionMode, candidate: InstrumentModel = model) =
                NiuNetworkSetupAttempt(session, mode, candidate, adapter)
            val phone = attempt(NiuConnectionMode.PHONE_HOTSPOT)
            assertSame(NiuNetworkWaitRoute.FX_HOTSPOT, phone.waitRoute)
            val request = phone.request(session, profile) as NiuNetworkRequest.JoinPhoneHotspot
            assertTrue(request.fxCompatibility)
            assertTrue(phone.fxPhoneCompatibility)
            assertSame(NiuNetworkReply.Accepted, adapter.submitNetwork(request, 7, 5_000L))
            assertEquals(listOf("fxPhone"), link.events)
            assertEquals(18_000L, phone.waitRoute.budgetMs)
            assertEquals(1_000L, phone.waitRoute.delayMs(true))
            assertEquals(1_000L, phone.waitRoute.delayMs(false))

            link.events.clear()
            val info = phone.queryProjectionStatus(1_000L)
            assertNotNull(info)
            assertEquals(NiuIpv4.parse("192.168.43.2"), info!!.serverAddress)
            assertTrue(info.tcpReady)
            assertTrue(info.hotspotState == NiuVehicleHotspotState.CONNECTED)
            assertEquals(listOf("readFx"), link.events)
            phone.endFxPolling()
            link.events.clear()
            phone.queryProjectionStatus(1_000L)
            assertEquals(listOf("readTcp1"), link.events)

            // Dashboard and configured-network requests for these models never select FX.
            link.events.clear()
            val dashboard = attempt(NiuConnectionMode.DASHBOARD_WIFI)
            assertSame(NiuNetworkWaitRoute.TCP, dashboard.waitRoute)
            val dashRequest = dashboard.request(session, null)
            assertSame(NiuNetworkRequest.PrepareDashboard, dashRequest)
            assertSame(NiuNetworkReply.DashboardRequested, adapter.submitNetwork(dashRequest!!, 7, 5_000L))
            assertEquals(listOf("prepareDashboard"), link.events)

            val configuredLink = FakeLegacy(fxSupported = true, supportsVehicleNetwork = true)
            val configuredAdapter = NiuHotspotAdapter(configuredLink)
            val configuredSession = NiuProjectionSessionCoordinator(configuredAdapter, 7)
            val configured = NiuNetworkSetupAttempt(
                configuredSession, NiuConnectionMode.CONFIGURED_NETWORK, model, configuredAdapter,
            )
            val configuredRequest = configured.request(configuredSession, profile) as NiuNetworkRequest.JoinConfiguredNetwork
            assertSame(NiuNetworkReply.Accepted, configuredAdapter.submitNetwork(configuredRequest, 7, 5_000L))
            assertEquals(listOf("legacyVehicle"), configuredLink.events)
        }

        assertFalse(niuPhoneHotspotCompatibility(InstrumentModel.BROWSER, NiuConnectionMode.PHONE_HOTSPOT))
    }

    @Test fun tcpRetryReadsNewAddressWithoutRepeatingSetupOrUsingStaleSession() {
        val link = FakeLegacy(fxSupported = true)
        val adapter = NiuHotspotAdapter(link)
        val session = NiuProjectionSessionCoordinator(adapter, 7)
        val attempt = NiuNetworkSetupAttempt(session, NiuConnectionMode.PHONE_HOTSPOT,
            InstrumentModel.NIU_NX_PRO_2025, adapter)
        assertNull(adapter.recheckPhoneStatus(session, 1000L))
        val request = attempt.request(session, profile) as NiuNetworkRequest.JoinPhoneHotspot
        assertSame(NiuNetworkReply.Accepted, adapter.submitNetwork(request, 7, 5000L))
        assertNull(adapter.recheckPhoneStatus(session, 1000L))
        attempt.endFxPolling()
        link.statusData = readyStatus("192.168.43.7")
        assertEquals(NiuIpv4.parse("192.168.43.7"), adapter.recheckPhoneStatus(session, 1000L)?.serverAddress)
        link.fxStatusMiss = true
        assertNull(adapter.recheckPhoneStatus(session, 1000L))
        link.fxStatusMiss = false
        link.statusData = readyStatus("192.168.43.8")
        assertEquals(NiuIpv4.parse("192.168.43.8"), adapter.recheckPhoneStatus(session, 1000L)?.serverAddress)
        link.generation++
        assertNull(adapter.recheckPhoneStatus(session, 1000L))
        assertEquals(listOf("fxPhone", "readFx", "readFx", "readFx"), link.events)
    }

    @Test fun adapterPollingTokenIsAttemptScopedAndStaleTokenCannotRead() {
        val link = FakeLegacy(fxSupported = true)
        link.statusData = readyStatus()
        val adapter = NiuHotspotAdapter(link)
        val first = adapter.beginFxPhoneAttempt()
        val second = adapter.beginFxPhoneAttempt()
        assertTrue(first > 0L && second > first)
        assertNull(adapter.pollFxPhoneStatus(first, 1_000L))
        assertNotNull(adapter.pollFxPhoneStatus(second, 1_000L))
        adapter.endFxPhoneAttempt(first)
        assertNotNull(adapter.pollFxPhoneStatus(second, 1_000L))
        adapter.endFxPhoneAttempt(second)
        assertNull(adapter.pollFxPhoneStatus(second, 1_000L))
        assertEquals(listOf("readFx", "readFx"), link.events)
        // Without the FX capability the adapter grants no token; legacy mode can proceed.
        val legacyAdapter = NiuHotspotAdapter(FakeLegacy(fxSupported = false))
        assertEquals(0L, legacyAdapter.beginFxPhoneAttempt())
    }

    @Test fun ownFxPendingDoesNotRequireExclusiveIdleButOtherTransactionsAndCancellationDo() {
        val legacy = FakeLegacy(idle = false)
        var operationLive = true
        var pageActive = true
        var cancelMidway = false
        lateinit var wrapper: NiuFxPhoneHotspot
        wrapper = NiuFxPhoneHotspot(
            legacy = legacy,
            exchangeSetup = { _, _, stillValid ->
                if (cancelMidway) {
                    pageActive = false
                    assertFalse(stillValid())
                    NiuFxHotspotOutcome.Rejected
                } else {
                    assertTrue(stillValid())
                    assertTrue(wrapper.navigationIdle())
                    NiuFxHotspotOutcome.Acked
                }
            },
            readFxStatus = { _, _ -> null },
            sessionKey = { legacy.keyNow },
            negotiatedProtocolVersion = 21,
            operationAllowed = { operationLive },
        )
        val adapter = NiuHotspotAdapter(wrapper)
        val coordinator = NiuProjectionSessionCoordinator(adapter, 7)
        val attempt = NiuNetworkSetupAttempt(coordinator, NiuConnectionMode.PHONE_HOTSPOT,
            InstrumentModel.NIU_FX_PRO_2025, adapter)
        assertSame(NiuNetworkWaitRoute.FX_HOTSPOT, attempt.waitRoute)
        val request = attempt.request(coordinator, profile) {
            pageActive && attempt.live(coordinator) && adapter.supportsSetup(NiuConnectionMode.PHONE_HOTSPOT)
        } as NiuNetworkRequest.JoinPhoneHotspot
        assertTrue(request.fxCompatibility)
        // legacy/controller exclusive idle remains false (as when controller owns this FX task),
        // yet the owner's own operation chain must stay live for the UI and wrapper checks.
        assertFalse(legacy.idle)
        assertTrue(wrapper.navigationIdle())
        assertSame(NiuNetworkReply.Accepted, adapter.submitNetwork(request, 7, 5_000L))
        assertTrue(attempt.live(coordinator))

        // Cancellation during the own pending operation still rejects and never becomes accepted.
        cancelMidway = true
        pageActive = true
        val cancelAttempt = NiuNetworkSetupAttempt(coordinator, NiuConnectionMode.PHONE_HOTSPOT,
            InstrumentModel.NIU_FX_PRO_2025, adapter)
        val cancelRequest = cancelAttempt.request(coordinator, profile) {
            pageActive && cancelAttempt.live(coordinator) && adapter.supportsSetup(NiuConnectionMode.PHONE_HOTSPOT)
        } as NiuNetworkRequest.JoinPhoneHotspot
        assertSame(NiuNetworkReply.Rejected, adapter.submitNetwork(cancelRequest, 7, 5_000L))

        // Losing own-operation liveness (other transaction/authorization loss) rejects new starts.
        operationLive = false
        val blocked = NiuNetworkSetupAttempt(coordinator, NiuConnectionMode.PHONE_HOTSPOT,
            InstrumentModel.NIU_FX_PRO_2025, adapter)
        assertNull(blocked.request(coordinator, profile))
    }

    @Test fun adapterDoesNotHoldMonitorDuringBlockedSubmitAndRejectsConcurrentSubmit() {
        val legacy = FakeLegacy(idle = false)
        val entered = java.util.concurrent.CountDownLatch(1)
        val release = java.util.concurrent.CountDownLatch(1)
        val wrapper = NiuFxPhoneHotspot(
            legacy = legacy,
            exchangeSetup = { _, _, stillValid ->
                entered.countDown()
                assertTrue(release.await(5, java.util.concurrent.TimeUnit.SECONDS))
                if (stillValid()) NiuFxHotspotOutcome.Acked else NiuFxHotspotOutcome.Rejected
            },
            readFxStatus = { _, _ -> null },
            sessionKey = { legacy.keyNow },
            negotiatedProtocolVersion = 21,
            operationAllowed = { true },
        )
        val adapter = NiuHotspotAdapter(wrapper)
        val coordinator = NiuProjectionSessionCoordinator(adapter, 7)
        val attempt = NiuNetworkSetupAttempt(coordinator, NiuConnectionMode.PHONE_HOTSPOT,
            InstrumentModel.NIU_FX_PRO_2025, adapter)
        val request = attempt.request(coordinator, profile) {
            adapter.supportsSetup(NiuConnectionMode.PHONE_HOTSPOT)
        } as NiuNetworkRequest.JoinPhoneHotspot
        val executor = java.util.concurrent.Executors.newSingleThreadExecutor()
        try {
            val future = executor.submit<NiuNetworkReply> { adapter.submitNetwork(request, 7, 5_000L) }
            assertTrue(entered.await(2, java.util.concurrent.TimeUnit.SECONDS))
            // Main-side token/poll controls must not wait behind the blocked GATT transaction.
            val lockFree = java.util.concurrent.CountDownLatch(1)
            Thread {
                adapter.endFxPhoneAttempt(0L)
                lockFree.countDown()
            }.start()
            assertTrue(lockFree.await(1, java.util.concurrent.TimeUnit.SECONDS))
            // A second concurrent submission is rejected instead of interleaving writes.
            assertSame(NiuNetworkReply.Rejected, adapter.submitNetwork(request, 7, 5_000L))
            release.countDown()
            assertSame(NiuNetworkReply.Accepted, future.get(2, java.util.concurrent.TimeUnit.SECONDS))
        } finally {
            release.countDown()
            executor.shutdownNow()
        }
    }

    @Test fun benignMissedFxPollContinuesAttemptAndReturnsOnlyFreshStatus() {
        val link = FakeLegacy(fxSupported = true)
        link.statusData = readyStatus("192.168.43.2")
        val adapter = NiuHotspotAdapter(link)
        val coordinator = NiuProjectionSessionCoordinator(adapter, 7)
        val attempt = NiuNetworkSetupAttempt(coordinator, NiuConnectionMode.PHONE_HOTSPOT,
            InstrumentModel.NIU_FX_PRO_2025, adapter)
        val request = attempt.request(coordinator, profile) {
            attempt.live(coordinator) && adapter.supportsSetup(NiuConnectionMode.PHONE_HOTSPOT)
        } as NiuNetworkRequest.JoinPhoneHotspot
        assertSame(NiuNetworkReply.Accepted, adapter.submitNetwork(request, 7, 5_000L))
        assertNotNull(attempt.queryProjectionStatus(1_000L))
        link.fxStatusMiss = true
        assertNull(attempt.queryProjectionStatus(1_000L))
        assertTrue(attempt.live(coordinator))
        assertTrue(adapter.supportsSetup(NiuConnectionMode.PHONE_HOTSPOT))
        link.fxStatusMiss = false
        link.statusData = readyStatus("192.168.43.9")
        val fresh = attempt.queryProjectionStatus(1_000L)
        assertNotNull(fresh)
        assertEquals(NiuIpv4.parse("192.168.43.9"), fresh!!.serverAddress)
        assertEquals(listOf("fxPhone", "readFx", "readFx", "readFx"), link.events)
    }

    @Test fun malformedSetupReplyAndFailedWriteStayRejectedAcrossTimeout() {
        val malformedPlan = NiuFxHotspotProtocol.plan(profile, key)
        val malformed = readyForSetup(malformedPlan)
        malformed.writeComplete(true)
        malformed.notify(hex("5aa500059333c996"))
        assertEquals(NiuFxHotspotOutcome.Rejected, malformed.outcome)
        malformed.handle(malformed.session.onTimeout())
        assertEquals(NiuFxHotspotOutcome.Rejected, malformed.outcome)
        malformedPlan.wipe()

        val failedPlan = NiuFxHotspotProtocol.plan(profile, key)
        val failed = readyForSetup(failedPlan)
        failed.writeComplete(false)
        failed.handle(failed.session.onTimeout())
        assertEquals(NiuFxHotspotOutcome.Rejected, failed.outcome)
        failedPlan.wipe()
    }

    @Test fun headbeatFirstAndLateRotationChallengeGuardsAcrossPollingAttempt() {
        // A 06 09 heartbeat/publication before the setup acknowledgement is ignored; strict start remains.
        val plan = NiuFxHotspotProtocol.plan(profile, key)
        val driver = readyForSetup(plan)
        driver.writeComplete(true)
        assertEquals(1, driver.writes.count { it.first == NiuFxHotspotWriteKind.SETUP })
        val heartbeat = hex("5aa50007060900000000")
        driver.notify(heartbeat)
        assertNull(driver.outcome)
        assertEquals(1, driver.writes.count { it.first == NiuFxHotspotWriteKind.SETUP })
        driver.notify(ack)
        assertEquals(NiuFxHotspotOutcome.Acked, driver.outcome)
        assertEquals(1, driver.writes.count { it.first == NiuFxHotspotWriteKind.SETUP })
        plan.wipe()

        // Setup response consumes one challenge; polling shares the same guard and answers only
        // one additional distinct valid challenge, ignoring malformed/duplicate/foreign frames.
        val guard = NiuFxHotspotChallengeGuard()
        val sharedPlan = NiuFxHotspotProtocol.plan(profile, key)
        val sharedSession = NiuFxHotspotSetupSession(sharedPlan, { key }, { true }, challengeGuard = guard)
        val sharedDriver = DriverWithGuard(sharedPlan, sharedSession)
        sharedDriver.start()
        repeat(5) { sharedDriver.writeComplete(); sharedDriver.fireDelayed() }
        sharedDriver.writeComplete(); sharedDriver.fireDelayed()
        sharedDriver.writeComplete()
        val first = challengeFrame("11223344556677889900aabbccddeeff")
        sharedDriver.notify(first)
        assertEquals(1, sharedDriver.writes.count { it.first == NiuFxHotspotWriteKind.CHALLENGE })
        sharedDriver.writeComplete()
        sharedDriver.notify(ack)
        assertEquals(NiuFxHotspotOutcome.Acked, sharedDriver.outcome)
        assertEquals(1, guard.answered)

        val second = challengeFrame("5566778899aabbccddeeff0011223344")
        val secondResponse = guard.answer(second, key)
        assertNotNull(secondResponse)
        assertEquals(2, guard.answered)
        assertNull(guard.answer(second, key)) // duplicate after polling response
        assertNull(guard.answer(first, key)) // stale duplicate of setup challenge
        assertNull(guard.answer(second.copyOf().also { it[19]++ }, key)) // malformed checksum
        assertNull(guard.answer(second.copyOf(19), key)) // malformed size
        assertNull(guard.answer(challengeFrame("0102030405060708090a0b0c0d0e0f10"), key)) // budget exhausted
        guard.clear()
        assertEquals(0, guard.answered)
        sharedPlan.wipe()
    }

    private class DriverWithGuard(plan: NiuFxHotspotPlan, val session: NiuFxHotspotSetupSession) {
        val writes = mutableListOf<Pair<NiuFxHotspotWriteKind, ByteArray>>()
        var pending: NiuFxHotspotAction.DelayedWrite? = null
        var outcome: NiuFxHotspotOutcome? = null
        fun handle(actions: List<NiuFxHotspotAction>) {
            for (action in actions) {
                when (action) {
                    is NiuFxHotspotAction.Write -> writes += action.kind to action.frame.copyOf()
                    is NiuFxHotspotAction.DelayedWrite -> { pending = action; return }
                    is NiuFxHotspotAction.Finish -> { outcome = action.outcome; return }
                }
            }
        }
        fun start() = handle(session.start())
        fun fireDelayed(): Boolean {
            val action = pending ?: return false
            pending = null
            if (!session.markWriteStarted(action.kind)) {
                outcome = session.result ?: NiuFxHotspotOutcome.Rejected
                return false
            }
            writes += action.kind to action.frame.copyOf()
            return true
        }
        fun writeComplete(success: Boolean = true) = handle(session.onWriteCompleted(success))
        fun notify(bytes: ByteArray) = handle(session.onNotification(bytes))
    }

    @Test fun setupLiveGuardAllowsOnlyOwnActiveFxSetupOrPoll() {
        fun allowed(
            kind: NiuHotspotPendingKind,
            owned: Boolean = true,
            active: Boolean = true,
        ) = niuFxHotspotSetupLiveAllowed(
            ownerMatches = true,
            generationMatches = true,
            pendingKind = kind,
            pendingOwnedByOwner = owned,
            pendingActiveUnexpiredAuthorized = active,
        )
        assertTrue(allowed(NiuHotspotPendingKind.NONE, owned = false, active = false))
        assertFalse(niuFxHotspotSetupLiveAllowed(false, true, NiuHotspotPendingKind.NONE, false, false))
        assertFalse(niuFxHotspotSetupLiveAllowed(true, false, NiuHotspotPendingKind.NONE, false, false))

        assertTrue(allowed(NiuHotspotPendingKind.FX_SETUP))
        assertFalse(allowed(NiuHotspotPendingKind.FX_SETUP, owned = false))
        assertFalse(allowed(NiuHotspotPendingKind.FX_SETUP, active = false))

        // Same-owner authenticated FX tcpHost poll remains live so a late 01 25 can queue.
        assertTrue(allowed(NiuHotspotPendingKind.FX_POLL))
        assertFalse("other owner poll must not authorize", allowed(NiuHotspotPendingKind.FX_POLL, owned = false))
        assertFalse("cancelled/expired/unauthorized poll must not authorize",
            allowed(NiuHotspotPendingKind.FX_POLL, active = false))
        assertFalse("legacy or conflicting transaction must not authorize",
            allowed(NiuHotspotPendingKind.OTHER))
    }

    @Test fun wrapperAllowsOwnedFxPollButRejectsLegacyOtherCancelledAndExpired() {
        val legacy = FakeLegacy(fxSupported = true, idle = false)
        legacy.statusData = readyStatus()
        var kind = NiuHotspotPendingKind.FX_SETUP
        var owned = true
        var active = true
        var reads = 0
        val wrapper = NiuFxPhoneHotspot(
            legacy = legacy,
            exchangeSetup = { _, _, stillValid ->
                if (stillValid()) NiuFxHotspotOutcome.Acked else NiuFxHotspotOutcome.Rejected
            },
            readFxStatus = { _, _ ->
                reads++
                legacy.statusData
            },
            sessionKey = { legacy.keyNow },
            negotiatedProtocolVersion = 21,
            operationAllowed = {
                niuFxHotspotSetupLiveAllowed(true, true, kind, owned, active)
            },
        )
        val adapter = NiuHotspotAdapter(wrapper)
        val coordinator = NiuProjectionSessionCoordinator(adapter, 7)
        val attempt = NiuNetworkSetupAttempt(
            coordinator, NiuConnectionMode.PHONE_HOTSPOT, InstrumentModel.NIU_FX_PRO_2025, adapter,
        )
        val request = attempt.request(coordinator, profile) {
            adapter.supportsSetup(NiuConnectionMode.PHONE_HOTSPOT)
        } as NiuNetworkRequest.JoinPhoneHotspot
        assertSame(NiuNetworkReply.Accepted, adapter.submitNetwork(request, 7, 5_000L))

        kind = NiuHotspotPendingKind.FX_POLL
        val polled = attempt.queryProjectionStatus(1_000L)
        assertNotNull(polled)
        assertTrue(polled!!.tcpReady)
        assertEquals(1, reads)

        owned = false // other owner's FX poll
        assertNull(attempt.queryProjectionStatus(1_000L))
        owned = true
        active = false // cancelled/expired/unauthorized poll
        assertNull(attempt.queryProjectionStatus(1_000L))
        active = true
        kind = NiuHotspotPendingKind.OTHER // legacy/conflicting transaction
        assertNull(attempt.queryProjectionStatus(1_000L))
        assertEquals(1, reads)
    }

    @Test fun wrapperEndsLateChallengeAttemptOnlyForMatchingGeneration() {
        val legacy = FakeLegacy()
        var ended = 0
        val wrapper = NiuFxPhoneHotspot(
            legacy = legacy,
            exchangeSetup = { _, _, _ -> NiuFxHotspotOutcome.Rejected },
            readFxStatus = { _, _ -> null },
            sessionKey = { legacy.keyNow },
            negotiatedProtocolVersion = 21,
            endAttempt = { ended++ },
        )
        wrapper.endFxHotspotAttempt(7)
        assertEquals(1, ended)
        wrapper.endFxHotspotAttempt(8)
        assertEquals(1, ended)
        legacy.generation = 9
        wrapper.endFxHotspotAttempt(7)
        assertEquals(1, ended)
    }

    @Test fun replyClassificationAndTerminologyStayExplicit() {
        assertSame(NiuReplyClass.UNACKNOWLEDGED, niuReplyClass(NiuConnectionMode.PHONE_HOTSPOT, NiuNetworkReply.WriteUnacknowledged))
        assertSame(NiuReplyClass.REJECTED, niuReplyClass(NiuConnectionMode.CONFIGURED_NETWORK, NiuNetworkReply.WriteUnacknowledged))
        assertSame(NiuReplyClass.REJECTED, niuReplyClass(NiuConnectionMode.DASHBOARD_WIFI, NiuNetworkReply.WriteUnacknowledged))
        assertEquals("WriteUnacknowledged", niuNetworkReplyLogLabel(NiuNetworkReply.WriteUnacknowledged))
        assertFalse(niuNetworkReplyLogLabel(NiuNetworkReply.WriteUnacknowledged).contains("abcdefgh"))
        assertTrue(niuPhoneHotspotCompatibilityModel(InstrumentModel.NIU_NX_PRO_2025))
        assertTrue(niuPhoneHotspotCompatibilityModel(InstrumentModel.NIU_FX_PRO_2025))
        assertFalse(niuPhoneHotspotCompatibilityModel(InstrumentModel.NIU_OS_FIVE))
        assertTrue(niuPhoneHotspotCompatibility(InstrumentModel.NIU_NX_PRO_2025, NiuConnectionMode.PHONE_HOTSPOT))
        assertTrue(niuPhoneHotspotCompatibility(InstrumentModel.NIU_FX_PRO_2025, NiuConnectionMode.PHONE_HOTSPOT))
        assertFalse(niuPhoneHotspotCompatibility(InstrumentModel.NIU_FX_PRO_2025, NiuConnectionMode.DASHBOARD_WIFI))
        assertFalse(niuPhoneHotspotCompatibility(InstrumentModel.NIU_NX_PRO_2025, NiuConnectionMode.CONFIGURED_NETWORK))
        assertTrue(niuPhoneHotspotCompatibility(InstrumentModel.NIU_NXT_HYPER, NiuConnectionMode.PHONE_HOTSPOT))
    }

    @Test fun nxtHyperV20PhonePollingAcceptsIpv4OnlyStatusWithoutFxToken() {
        val link = FakeLegacy(fxSupported = false, protocolVersion = 20, supportsVehicleNetwork = true)
        link.statusData = byteArrayOf(78, 87, 5, 1, 192.toByte(), 168.toByte(), 43, 2).copyOf(40)
        val adapter = NiuHotspotAdapter(link)
        val session = NiuProjectionSessionCoordinator(adapter, 7)
        val attempt = NiuNetworkSetupAttempt(
            session, NiuConnectionMode.PHONE_HOTSPOT, InstrumentModel.NIU_NXT_HYPER, adapter,
        )
        val request = attempt.request(session, profile) as NiuNetworkRequest.JoinPhoneHotspot
        assertFalse(request.fxCompatibility)
        assertFalse(attempt.fxPhoneCompatibility)
        assertSame(NiuNetworkWaitRoute.HOTSPOT, attempt.waitRoute)
        assertSame(NiuNetworkReply.Accepted, adapter.submitNetwork(request, 7, 5_000L))
        val info = attempt.queryProjectionStatus(1_000L)
        assertNotNull(info)
        assertEquals("192.168.43.2", info!!.serverAddress.toString())
        assertEquals(NiuVehicleHotspotState.UNKNOWN, info.hotspotState)
        assertFalse(info.tcpReady)
        assertTrue(info.phoneTcpCandidate)
        assertTrue(info.canTryTcp(NiuConnectionMode.PHONE_HOTSPOT))
        assertEquals(listOf("legacyPhone1", "readHotspot"), link.events)

        link.events.clear()
        val rechecked = adapter.recheckPhoneStatus(session, 1_000L, allowMissingPhoneTcp = true)
        assertNotNull(rechecked)
        assertEquals("192.168.43.2", rechecked!!.serverAddress.toString())
        assertTrue(rechecked.phoneTcpCandidate)
        assertEquals(listOf("readHotspot"), link.events)
    }

    private fun fail(message: String): Nothing = throw AssertionError(message)
}
