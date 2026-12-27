package com.example.carwithin

import org.junit.Assert.*
import org.junit.Test
import javax.crypto.Cipher
import javax.crypto.spec.SecretKeySpec

class NiuHotspot20Test {
    @Test fun restartAttemptRequiresV21AndCannotBeReusedEvenWithoutReply() {
        val attempt = NiuDashboardRestartAttempt()
        assertNull(attempt.claim(20, true))
        assertNull(attempt.claim(21, null))
        assertTrue(attempt.claim(21, false)?.dashboardRestart == true)
        assertNull(attempt.claim(21, false))
        assertNull(attempt.claim(21, true))
    }

    @Test fun restartUsesOneExplicitBusAndOnlyDatabaseAcknowledgements() {
        assertNull(NiuHotspot20.restartDashboard(null))
        val ordinary = NiuHotspot20.restartDashboard(false)!!
        val can = NiuHotspot20.restartDashboard(true)!!
        assertArrayEquals(hex("5aa500080243338533fc3396"), ordinary.frame)
        assertArrayEquals(hex("5aa5000a0238333e3333333f8c96"), can.frame)
        val ack = NiuHotspot20.bigFrameBytes(0x82, byteArrayOf(0))
        assertNull(ordinary.receive(NiuHotspot20.bigFrameBytes(0x93, byteArrayOf(0))))
        assertNull(ordinary.receive(ack.take(3).toByteArray()))
        assertArrayEquals(byteArrayOf(1), ordinary.receive(ack.copyOfRange(3, ack.size)))
        assertNull(ordinary.receive(ack))
        assertTrue(can.receive(NiuHotspot20.bigFrameBytes(0xc2, byteArrayOf(9)))!!.isEmpty())
        assertFalse(can.result == NiuHotspotResult.Success)
        val corrupt = ack.copyOf().apply { this[lastIndex - 1] = 0 }
        assertTrue(NiuHotspot20.restartDashboard(true)!!.receive(corrupt)!!.isEmpty())
        assertNull(NiuHotspot20.openDashboardAp().receive(ack))
        assertTrue(NiuHotspot20.restartDashboard(false)!!
            .receive(NiuHotspot20.bigFrameBytes(0x82, byteArrayOf(1)))!!.isEmpty())
    }

    private val profile = NiuJoinProfile("测试", "abcdefgh")
    private val key = "00".repeat(16)
    private val idle = byteArrayOf(78,87,0,2,0,3,0).copyOf(40)
    private val ready = byteArrayOf(78,87,0,1,10,1,1,7,2,2,3,3).copyOf(40)
    private fun packet(type: Int, index: Int, body: ByteArray = ByteArray(16)): ByteArray {
        val head = byteArrayOf(1, type.toByte(), index.toByte()) + body
        return head + head.sum().toByte()
    }
    private fun crypt(data: ByteArray) = Cipher.getInstance("AES/ECB/NoPadding").run {
        init(Cipher.ENCRYPT_MODE, SecretKeySpec(ByteArray(16), "AES"))
        doFinal(data)
    }
    private fun replies(bytes: ByteArray): List<ByteArray> {
        val cipher = crypt(bytes.copyOf(48))
        return (0..2).map { packet(if (it == 0) 0xa1 else 0x81, 2-it, cipher.copyOfRange(it*16, it*16+16)) }
    }

    private fun hex(s: String) = NiuKqiCrypto.hexToBytes(s)

    @Test fun protocol21WireExamplesAndIsolation() {
        val setup = NiuHotspot20.configure(profile, 21)
        assertArrayEquals(hex("5aa50023133c333334343f333334343d33333919e8be1be2c83e33333b9495969798999a9b4796"), setup.frame)
        assertFalse(setup.isQuery)
        val ok = hex("5aa500049333c996")
        assertNull(setup.receive(packet(0xb3, 0)))
        assertNull(setup.receive(hex("5aa5002b81818a33343d34343a35353636333333333333333333333333333333333333333333333333333333336696")))
        assertArrayEquals(byteArrayOf(1), setup.receive(ok))
        assertNull(setup.receive(ok))
        for (bad in listOf(hex("5aa500049334ca96"), hex("5aa50004d3330996"), ok + ok,
            ok.clone().also { it[3]++ }, ok.clone().also { it[6]++ }, ok.clone().also { it[7]++ })) {
            val write = NiuHotspot20.configure(profile, 21)
            assertArrayEquals(byteArrayOf(), write.receive(bad))
            assertNull(write.receive(ok))
        }
        assertNull(NiuHotspot20.configure(profile, 21).receive(ok.copyOf(6)))
        val read = NiuHotspot20.query(key, 21)
        assertTrue(read.isQuery)
        assertArrayEquals(hex("5aa50006014333890596"), read.frame)
        assertArrayEquals(hex("5aa5000601383362d396"), NiuHotspot20.query(key, 21, true).frame)
        assertNull(read.receive(ok))
        val response = hex("5aa5002b81818a33343d34343a35353636333333333333333333333333333333333333333333333333333333336696")
        assertArrayEquals(ready, read.receive(response))
        val wrongHeader = response.clone().also { it[5]++; it[6]-- }
        for (bad in listOf(hex("5aa50004c133f796"), wrongHeader, response + ok,
            response.clone().also { it[7]++ })) {
            assertArrayEquals(byteArrayOf(), NiuHotspot20.query(key, 21).receive(bad))
        }
        assertNull(NiuHotspot20.query(key, 21).receive(response.copyOf(10)))
        assertNull(NiuHotspot20.query(key).receive(response))
    }

    @Test fun protocol21StatusNotificationParsesOnlyExactCommand2Field() {
        val field = byteArrayOf(78, 87, 0, 1, 10, 1, 1, 7, 2, 2, 3, 3).copyOf(40)
        val frame = NiuHotspot20.bigFrameBytes(2, byteArrayOf(16, 0, 86) + field)
        assertArrayEquals(field, NiuHotspot20.statusNotification(frame))
        assertEquals("10 00 56", NiuHotspot20.statusNotificationNotice(frame)?.table)
        // CAN dashboards use the 05 00 2F table for the same 40-byte status notification.
        val canFrame = NiuHotspot20.bigFrameBytes(2, byteArrayOf(5, 0, 0x2f) + field)
        assertArrayEquals(field, NiuHotspot20.statusNotification(canFrame))
        assertEquals("05 00 2F", NiuHotspot20.statusNotificationNotice(canFrame)?.table)
        assertArrayEquals(field, NiuHotspot20.statusNotificationNotice(canFrame)?.field)
        assertNull(NiuHotspot20.statusNotificationNotice(frame.clone().also { it[4] = 1 }))
        assertNull(NiuHotspot20.statusNotification(NiuHotspot20.bigFrameBytes(2, byteArrayOf(16, 0, 85) + field)))
        assertNull(NiuHotspot20.statusNotification(NiuHotspot20.bigFrameBytes(2, byteArrayOf(5, 0, 0x2e) + field)))
        assertNull(NiuHotspot20.statusNotification(frame.clone().also { it[it.size - 2]++ }))
        assertNull(NiuHotspot20.statusNotification(frame.clone().also { it[it.lastIndex] = 0 }))
        assertNull(NiuHotspot20.statusNotification(frame.copyOf(frame.size - 1)))
        // The query parser still ignores proactive notifications.
        assertNull(NiuHotspot20.query(key, 21, canBus = false, phone = true).receive(frame))
        assertNull(NiuHotspot20.query(key, 21, canBus = true, phone = true).receive(canFrame))
    }

    @Test fun protocol21FragmentedAckAndStateAtEverySplitPoint() {
        val ack = hex("5aa500049333c996")
        val state = hex("5aa5002b81818a33343d34343a35353636333333333333333333333333333333333333333333333333333333336696")
        for (cut in 1 until ack.size) {
            val op = NiuHotspot20.configure(profile, 21)
            assertNull(op.receive(ack.copyOfRange(0, cut)))
            assertArrayEquals(byteArrayOf(1), op.receive(ack.copyOfRange(cut, ack.size)))
            assertNull(op.receive(ack))
        }
        val tinyAck = NiuHotspot20.configure(profile, 21)
        ack.forEachIndexed { index, byte ->
            val reply = tinyAck.receive(byteArrayOf(byte))
            if (index == ack.lastIndex) assertArrayEquals(byteArrayOf(1), reply) else assertNull(reply)
        }
        assertNull(tinyAck.receive(ack))
        for (cut in 1 until state.size) {
            val op = NiuHotspot20.query(key, 21)
            assertNull(op.receive(state.copyOfRange(0, cut)))
            assertArrayEquals(ready, op.receive(state.copyOfRange(cut, state.size)))
            assertNull(op.receive(state))
        }
        val tinyState = NiuHotspot20.query(key, 21)
        state.forEachIndexed { index, byte ->
            val reply = tinyState.receive(byteArrayOf(byte))
            if (index == state.lastIndex) assertArrayEquals(ready, reply) else assertNull(reply)
        }
        assertNull(tinyState.receive(state))
    }

    @Test fun protocol21FragmentedBusyAndErrorReplies() {
        val busy = hex("5aa50004d33c1296")
        for (cut in 1 until busy.size) {
            val op = NiuHotspot20.configure(profile, 21, vehicleNetwork = true)
            assertNull(op.receive(busy.copyOfRange(0, cut)))
            assertArrayEquals(byteArrayOf(), op.receive(busy.copyOfRange(cut, busy.size)))
            assertTrue(op.channelOccupied)
            assertNull(op.receive(busy))
        }
        val tinyBusy = NiuHotspot20.configure(profile, 21, vehicleNetwork = true)
        busy.forEachIndexed { index, byte ->
            val reply = tinyBusy.receive(byteArrayOf(byte))
            if (index == busy.lastIndex) assertArrayEquals(byteArrayOf(), reply) else assertNull(reply)
        }
        assertTrue(tinyBusy.channelOccupied)
        val error = hex("5aa50004d3330996")
        val op = NiuHotspot20.configure(profile, 21)
        assertNull(op.receive(error.copyOfRange(0, 3)))
        assertArrayEquals(byteArrayOf(), op.receive(error.copyOfRange(3, error.size)))
        assertFalse(op.channelOccupied)
        assertNull(op.receive(error))
    }

    @Test fun protocol21FragmentedRejectsCorruptionAndUnrelatedNotifications() {
        val ack = hex("5aa500049333c996")
        val state = hex("5aa5002b81818a33343d34343a35353636333333333333333333333333333333333333333333333333333333336696")
        val ignored = NiuHotspot20.configure(profile, 21)
        assertNull(ignored.receive(state))
        assertNull(ignored.receive(hex("5aa50004c133f796")))
        assertArrayEquals(byteArrayOf(1), ignored.receive(ack))
        assertNull(ignored.receive(ack))
        val partialThenGarbage = NiuHotspot20.configure(profile, 21)
        assertNull(partialThenGarbage.receive(ack.copyOfRange(0, 3)))
        assertArrayEquals(byteArrayOf(), partialThenGarbage.receive(state))
        assertNull(partialThenGarbage.receive(ack))
        val overlong = NiuHotspot20.configure(profile, 21)
        assertArrayEquals(byteArrayOf(), overlong.receive(ack + ByteArray(40)))
        assertNull(overlong.receive(ack))
        val wrongLength = NiuHotspot20.configure(profile, 21)
        assertArrayEquals(byteArrayOf(), wrongLength.receive(hex("5aa500059333c996")))
        assertNull(wrongLength.receive(ack))
        val wrongLengthPartial = NiuHotspot20.query(key, 21)
        assertNull(wrongLengthPartial.receive(state.copyOfRange(0, 4)))
        assertArrayEquals(byteArrayOf(), wrongLengthPartial.receive(byteArrayOf(0x2a) + state.copyOfRange(5, state.size)))
        assertNull(wrongLengthPartial.receive(state))
        val unknownStatus = state.clone().also { it[5]++; it[6]-- }
        val unknownOp = NiuHotspot20.query(key, 21)
        assertNull(unknownOp.receive(unknownStatus.copyOfRange(0, 12)))
        assertArrayEquals(byteArrayOf(), unknownOp.receive(unknownStatus.copyOfRange(12, unknownStatus.size)))
        assertNull(unknownOp.receive(state))
        val wrongChecksum = state.clone().also { it[9]++ }
        val checksumOp = NiuHotspot20.query(key, 21)
        assertNull(checksumOp.receive(wrongChecksum.copyOfRange(0, 20)))
        assertArrayEquals(byteArrayOf(), checksumOp.receive(wrongChecksum.copyOfRange(20, wrongChecksum.size)))
        val first = NiuHotspot20.query(key, 21)
        assertNull(first.receive(state.copyOfRange(0, 10)))
        val second = NiuHotspot20.query(key, 21)
        assertArrayEquals(ready, second.receive(state))
        assertArrayEquals(ready, first.receive(state.copyOfRange(10, state.size)))
    }

    @Test fun protocol20QuerySelectsOrdinaryAndCanFields() {
        val ordinaryTable = byteArrayOf(0x10, 0, 0x56).copyOf(16)
        val canTable = byteArrayOf(0x05, 0, 0x2f).copyOf(16)
        val ordinary = NiuHotspot20.query(key)
        val can = NiuHotspot20.query(key, 20, true)
        assertArrayEquals(packet(0x21, 0, crypt(ordinaryTable)), ordinary.frame)
        assertArrayEquals(packet(0x21, 0, crypt(canTable)), can.frame)
        assertFalse(ordinary.frame.contentEquals(can.frame))
    }

    @Test fun protocol20And21NormalNonzeroAndAbnormalCodesAreStructured() {
        fun frame21(code: Int, payload: ByteArray): ByteArray {
            val head = byteArrayOf(0x5a, 0xa5.toByte(), 0, (payload.size + 3).toByte(), code.toByte())
            val body = head + ByteArray(payload.size) { (payload[it] + 0x33).toByte() }
            return body + body.sum().toByte() + byteArrayOf(0x96.toByte())
        }
        val cases = listOf(
            Triple(20, packet(0xb3, 0, byteArrayOf(5).copyOf(16)), NiuNetworkReply.StatusCode(5)),
            Triple(21, frame21(0x93, byteArrayOf(5)), NiuNetworkReply.StatusCode(5)),
            Triple(20, packet(0xf0, 0, byteArrayOf(9).copyOf(16)), NiuNetworkReply.ChannelOccupied),
            Triple(21, frame21(0xd3, byteArrayOf(9)), NiuNetworkReply.ChannelOccupied),
            Triple(20, packet(0xf0, 0, byteArrayOf(6).copyOf(16)), NiuNetworkReply.BluetoothOccupied),
            Triple(21, frame21(0xd3, byteArrayOf(6)), NiuNetworkReply.BluetoothOccupied),
            Triple(20, packet(0xf0, 0, byteArrayOf(7).copyOf(16)), NiuNetworkReply.Abnormal(7)),
            Triple(21, frame21(0xd3, byteArrayOf(7)), NiuNetworkReply.Abnormal(7)),
        )
        for ((version, frame, expected) in cases) {
            val op = NiuHotspot20.configure(profile, version)
            assertArrayEquals(byteArrayOf(), op.receive(frame))
            assertNull(op.receive(frame))
            var writes = 0
            val link = NiuPhoneHotspot20("FX", 7, { key }, { true }, version) { operation, _ ->
                if (operation.isQuery) idle else {
                    writes++
                    operation.receive(frame)
                }
            }
            assertEquals(expected, link.startHotConfig(profile, 1, 7, 5000))
            assertEquals(1, writes)
            assertEquals(40, link.readTcpStatus(1, 7, 1000)?.data?.size)
            assertEquals(1, writes)
        }
        val corrupt = NiuHotspot20.configure(profile, 20)
        val bad = packet(0xb3, 0, byteArrayOf(5).copyOf(16)).also { it[19]++ }
        assertArrayEquals(byteArrayOf(), corrupt.receive(bad))
        assertEquals(NiuHotspotResult.Rejected, corrupt.result)
        assertNull(corrupt.receive(packet(0xb3, 0)))
    }

    @Test fun protocol21RequiresCurrentIdleSessionAndNeverWritesTwice() {
        var active = true
        var writes = 0
        var polls = 0
        val link = NiuPhoneHotspot20("test", 7, { if (active) key else null }, { true }, 21) { op, _ ->
            if (op.isQuery) {
                polls++
                op.receive(hex(if (polls == 1) "5aa5002b81818a33353336333333333333333333333333333333333333333333333333333333333333333333334d96" else "5aa5002b81818a33343d34343a35353636333333333333333333333333333333333333333333333333333333336696"))
            } else {
                writes++
                op.receive(hex("5aa500049333c996"))
            }
        }
        assertSame(NiuNetworkReply.Rejected, link.startHotConfig(profile, 1, 8, 5000))
        assertSame(NiuNetworkReply.Accepted, link.startHotConfig(profile, 1, 7, 5000))
        assertSame(NiuNetworkReply.Reusing, link.startHotConfig(profile, 1, 7, 5000))
        active = false
        assertNull(link.readTcpStatus(1, 7, 1000))
        assertEquals(2, polls)
        assertEquals(1, writes)
    }

    @Test fun dashboardHasNoCredentialsAndDoesNotInterruptAnActiveNetwork() {
        for (version in listOf(20, 21)) {
            var current = ready
            var count = 0
            val link = NiuPhoneHotspot20("test", 7, { key }, { true }, version) { op, _ ->
                if (op.isQuery) current else {
                    count++
                    val fields = if (version == 20) op.frame.copyOfRange(7, op.frame.size - 1)
                        else ByteArray(op.frame.size - 7) { (op.frame[it + 5] - 0x33).toByte() }
                    assertArrayEquals(hex("09000001000c00000101"), fields)
                    op.receive(if (version == 20) packet(0xb3, 0) else hex("5aa500049333c996"))
                }
            }
            val adapter = NiuHotspotAdapter(link)
            fun submit() = adapter.submitNetwork(NiuNetworkRequest.PrepareDashboard, 7, 5000)
            // Existing/ready service is handled read-only, never re-sent or called accepted.
            assertSame(NiuNetworkReply.Observing, submit())
            assertEquals(0, count)
            current = idle
            assertSame(NiuNetworkReply.DashboardRequested, submit())
            assertFalse(adapter.dashboardTcpReady(500))
            current = idle.clone().also { it[4] = 2 }
            assertTrue(adapter.dashboardTcpReady(500))
            current = current.clone().also { it[39] = 2 }
            assertFalse(adapter.dashboardTcpReady(500))
            assertEquals(1, count)
        }
    }

    @Test fun phoneHotspotUsesOfficialFieldNineOneEvenWhenVehicleNetworkIsSupported() {
        // Official NXT Hyper v20 capture: phone hotspot writes 58-byte 01 33 with field 9 = 1,
        // field 12 = 1, SSID 17 chars and password 15 chars; reply 01 B3 00 00.
        val officialSized = NiuJoinProfile("TestHotspot_12345", "abcdefghijklmno")
        for (version in listOf(20, 21)) {
            var writes = 0
            val link = NiuPhoneHotspot20(
                "test", 7, { key }, { true }, version,
                supportsVehicleNetwork = true,
            ) { op, _ ->
                if (op.isQuery) op.receive(
                    if (version == 20) replies(idle).reduce { a, b -> a + b } else {
                        val body = byteArrayOf(0x5a, 0xa5.toByte(), 0, 43, 0x81.toByte()) +
                            ByteArray(40) { (idle[it] + 0x33).toByte() }
                        body + body.sum().toByte() + byteArrayOf(0x96.toByte())
                    },
                ) else {
                    writes++
                    if (version == 20) {
                        assertEquals(58, op.frame.size)
                        // Frame: 01 33 00000000 32, then field 9 = 1 (09 00 00 01 01).
                        assertEquals("01330000000032" + "0900000101" + "0c00000101",
                            NiuKqiCrypto.bytesToHex(op.frame.copyOfRange(0, 17)).lowercase())
                    } else {
                        assertEquals(1, (op.frame[9].toInt() - 0x33).toByte().toInt())
                    }
                    op.receive(if (version == 20) packet(0xb3, 0) else hex("5aa500049333c996"))
                }
            }
            val adapter = NiuHotspotAdapter(link)
            assertSame(NiuNetworkReply.Accepted, adapter.submitNetwork(
                NiuNetworkRequest.JoinPhoneHotspot(officialSized), 7, 5000))
            assertEquals(1, writes)
        }
    }

    @Test fun nxtHyperStatusWithPrefixByte5AndEmptyStatesAllowsPhoneHotspotWrite() {
        // Captured NXT Hyper v20 status: NW, prefix 0x05, tag 1 = 0.0.0.0, no TCP/hotspot tags.
        val nxtStatus = byteArrayOf(78, 87, 5, 1, 0, 0, 0, 0).copyOf(40)
        val officialSized = NiuJoinProfile("TestHotspot_12345", "abcdefghijklmno")
        var writes = 0
        val link = NiuPhoneHotspot20("test", 7, { key }, { true }, 20) { op, _ ->
            if (op.isQuery) op.receive(replies(nxtStatus).reduce { a, b -> a + b })
            else {
                writes++
                assertEquals(58, op.frame.size)
                assertEquals("0133000000003209000001010c00000101",
                    NiuKqiCrypto.bytesToHex(op.frame.copyOfRange(0, 17)).lowercase())
                op.receive(packet(0xb3, 0))
            }
        }
        assertSame(NiuNetworkReply.Accepted, link.startHotConfig(officialSized, 1, 7, 5000))
        assertEquals(1, writes)
    }

    @Test fun phoneHotspotAllowsReconfigureAfterFailedStateWhileActiveStatesStayReadOnly() {
        fun status(tcp: Int?, hotspot: Int?): ByteArray {
            var data = byteArrayOf(78, 87, 0)
            if (tcp != null) data += byteArrayOf(2, tcp.toByte())
            if (hotspot != null) data += byteArrayOf(3, hotspot.toByte())
            return data.copyOf(40)
        }
        val cases = listOf(
            // Previously failed hotspot (raw 2) or empty idle status still allows one explicit write.
            status(0, 2) to NiuNetworkReply.Accepted,
            status(0, 0) to NiuNetworkReply.Accepted,
            status(null, null) to NiuNetworkReply.Accepted,
            // Active/joining states remain read-only.
            status(2, 0) to NiuNetworkReply.Observing,
            status(0, 1) to NiuNetworkReply.Observing,
            status(0, 3) to NiuNetworkReply.Observing,
        )
        for ((state, expected) in cases) {
            var writes = 0
            val link = NiuPhoneHotspot20("test", 7, { key }, { true }, 20) { op, _ ->
                if (op.isQuery) op.receive(replies(state).reduce { a, b -> a + b })
                else {
                    writes++
                    op.receive(packet(0xb3, 0))
                }
            }
            assertSame(expected, link.startHotConfig(profile, 1, 7, 5000))
            assertEquals(if (expected == NiuNetworkReply.Accepted) 1 else 0, writes)
        }
    }

    @Test fun configuredNetworkUsesOnlyModeFourAndChecksStatusAgain() {
        for (version in listOf(20, 21)) {
            var current = idle
            var writes = 0
            val link = NiuPhoneHotspot20("test", 7, { key }, { true }, version, supportsVehicleNetwork = true) { op, _ ->
                if (op.isQuery) current else {
                    writes++
                    if (version == 20) assertEquals(4, op.frame[11].toInt())
                    else assertArrayEquals(hex("5aa50023133c333334373f333334343d33333919e8be1be2c83e33333b9495969798999a9b4a96"), op.frame)
                    op.receive(if (version == 20) packet(0xb3, 0) else hex("5aa500049333c996"))
                }
            }
            val adapter = NiuHotspotAdapter(link)
            val request = NiuNetworkRequest.JoinConfiguredNetwork(profile)
            assertSame(NiuNetworkWaitRoute.HOTSPOT, adapter.networkWaitRoute)
            assertSame(NiuNetworkReply.Rejected, adapter.submitNetwork(request, 8, 5000))
            assertSame(NiuNetworkReply.Accepted, adapter.submitNetwork(request, 7, 5000))
            current = idle.clone().also { it[6] = 1 }
            assertSame(NiuNetworkReply.Observing, adapter.submitNetwork(request, 7, 5000))
            current = ready
            assertSame(NiuNetworkReply.Reusing, adapter.submitNetwork(NiuNetworkRequest.JoinPhoneHotspot(profile), 7, 5000))
            assertArrayEquals(ready, adapter.requestProjectionStatus(1000)?.data)
            assertEquals(1, writes)
        }
    }

    @Test fun channelBusyRequiresAnIntactMatchingNegativeReply() {
        for (version in listOf(20, 21)) {
            val busy = if (version == 21) hex("5aa50004d33c1296") else packet(0xf0, 0, byteArrayOf(9).copyOf(16))
            val link = NiuPhoneHotspot20("test", 7, { key }, { true }, version) { op, _ ->
                if (op.isQuery) idle else op.receive(busy)
            }
            assertSame(NiuNetworkReply.ChannelOccupied, link.startHotConfig(profile, 1, 7, 5000))
            busy[busy.lastIndex - 1]++
            assertSame(NiuNetworkReply.Rejected, link.startHotConfig(profile, 1, 7, 5000))
        }
    }

    @Test fun utf8LengthAndAcknowledgement() {
        val op = NiuHotspot20.configure(profile)
        assertEquals(40, op.frame.size)
        assertEquals("0133000000002009000001010c000001010a000006e6b58be8af950b0000086162636465666768",
            NiuKqiCrypto.bytesToHex(op.frame.dropLast(1).toByteArray()).lowercase())
        assertEquals(op.frame.dropLast(1).sum().toByte(), op.frame.last())
        assertNull(op.receive(packet(0xa1, 2)))
        assertArrayEquals(byteArrayOf(1), op.receive(packet(0xb3, 0)))
        assertNull(op.receive(packet(0xb3, 0)))
        for (bad in listOf(packet(0xf0, 0), packet(0xb3, 1),
            packet(0xb3, 0, byteArrayOf(1).copyOf(16)), packet(0xb3, 0).take(5).toByteArray(),
            packet(0xb3, 0).also { it[19]++ })) {
            assertArrayEquals(byteArrayOf(), NiuHotspot20.configure(profile).receive(bad))
        }
    }

    @Test fun encryptedReadChecksOrderChecksumAndHeader() {
        val op = NiuHotspot20.query(key)
        assertArrayEquals(packet(0x21, 0, crypt(byteArrayOf(16,0,86).copyOf(16))), op.frame)
        val (a,b,c) = replies(ready)
        assertNull(op.receive(a))
        assertArrayEquals(ready, op.receive(b+c))
        assertNull(op.receive(c))
        for (bad in listOf(a+a+c, a+c+b, a+b+c+c, packet(0xe1, 0),
            (a+b+c).also { it[21]++ }, replies(ByteArray(40)).reduce { x,y -> x+y })) {
            assertArrayEquals(byteArrayOf(), NiuHotspot20.query(key).receive(bad))
        }
    }

    @Test fun noPasswordBeforeIdleAndNoRepeatForConnected() {
        for (state in listOf(ready, idle, idle.clone().also { it[6] = 1 }, idle.clone().also { it[7] = 99 },
            idle.clone().also { it[4] = 2 }, ByteArray(40))) {
            var writes = 0
            val link = NiuPhoneHotspot20("FX", 7, { key }, { true }) { op, _ ->
                if (op.frame.size == 20) op.receive(replies(state).reduce { x,y -> x+y })
                else { writes++; op.receive(packet(0xb3, 0)) }
            }
            assertSame(NiuNetworkReply.Rejected, link.startHotConfig(profile, 1, 8, 5000))
            assertSame(NiuNetworkReply.Rejected, link.startHotConfig(profile, 4, 7, 5000))
            val expected = when {
                state === idle -> NiuNetworkReply.Accepted
                state === ready -> NiuNetworkReply.Reusing
                state[6].toInt() == 1 -> NiuNetworkReply.Observing
                // TCP raw 2 without failure is read-only verification, never a silent switch.
                state[4].toInt() == 2 && state[6].toInt() != 2 -> NiuNetworkReply.Observing
                else -> NiuNetworkReply.Rejected
            }
            assertSame(expected, link.startHotConfig(profile, 1, 7, 5000))
            assertEquals(if (state === idle) 1 else 0, writes)
        }
    }

    @Test fun joiningAndPartialStatusOnlyPollUntilFreshAddress() {
        for (state in listOf(idle.clone().also { it[6] = 3 }, ready.clone().also { it[9] = 1 },
            byteArrayOf(78,87,0,3,1).copyOf(40), ready.clone().also { it.fill(0, 4, 8) })) {
            var reads = 0
            val link = NiuPhoneHotspot20("FX", 7, { key }, { true }) { op, _ ->
                assertEquals(20, op.frame.size)
                if (reads++ == 0) state else ready
            }
            val adapter = NiuHotspotAdapter(link)
            assertSame(NiuNetworkReply.Observing, adapter.submitNetwork(NiuNetworkRequest.JoinPhoneHotspot(profile), 7, 5000))
            assertArrayEquals(ready, adapter.requestProjectionStatus(1000)!!.data)
            assertEquals(2, reads)
        }
    }

    @Test fun staleAndMissingRepliesNeverSucceed() {
        var active = true
        var count = 0
        val link = NiuPhoneHotspot20("FX", 7, { if (active) key else null }, { true }) { _, _ ->
            count++
            if (count == 1) idle else null
        }
        assertSame(NiuNetworkReply.Rejected, link.startHotConfig(profile, 1, 7, 5000))
        assertEquals(2, count)
        active = false
        assertNull(link.readTcpStatus(1, 7, 1500))
        assertEquals(2, count)
    }

    @Test fun writeRechecksSelectionAndCancellationAfterPrestatusButQueriesStayAvailable() {
        var allow = true
        var flipOnce = true
        var writes = 0
        var queries = 0
        val link = NiuPhoneHotspot20("FX", 7, { key }, { true }, 20) { op, _ ->
            if (op.isQuery) {
                queries++
                val received = op.receive(replies(idle).reduce { a, b -> a + b })
                // Selection changes or the page is cancelled after the non-sensitive pre-read.
                if (flipOnce) { allow = false; flipOnce = false }
                received
            } else {
                writes++
                op.receive(packet(0xb3, 0))
            }
        }
        assertSame(NiuNetworkReply.Rejected, link.startHotConfigGuarded(profile, 1, 7, 5000) { allow })
        assertEquals(1, queries)
        assertEquals(0, writes)
        // Read-only status queries do not carry credentials and remain available.
        assertNotNull(link.readTcpStatus(1, 7, 1500))
        assertEquals(0, writes)

        allow = true
        assertSame(NiuNetworkReply.Accepted, link.startHotConfigGuarded(profile, 1, 7, 5000) { allow })
        assertEquals(1, writes)

        val adapter = NiuHotspotAdapter(link)
        assertSame(NiuNetworkReply.Rejected, adapter.submitNetwork(
            NiuNetworkRequest.JoinPhoneHotspot(profile) { false }, 7, 5000))
        assertEquals(1, writes)
    }

    @Test fun phoneHotspotTypeZeroIsRejectedWithoutWriteAndTypeOneRequiresAuthorization() {
        fun state21(data: ByteArray): ByteArray {
            val body = byteArrayOf(0x5a, 0xa5.toByte(), 0, 43, 0x81.toByte()) +
                ByteArray(40) { (data[it] + 0x33).toByte() }
            return body + body.sum().toByte() + byteArrayOf(0x96.toByte())
        }
        for (version in listOf(20, 21)) {
            for (vehicleNetwork in listOf(false, true)) {
                var writes = 0
                var keyNow: String? = key
                val link = NiuPhoneHotspot20(
                    "FX", 7, { keyNow }, { true }, version,
                    supportsVehicleNetwork = vehicleNetwork,
                ) { op, _ ->
                    if (op.isQuery) op.receive(
                        if (version == 20) replies(idle).reduce { a, b -> a + b } else state21(idle)
                    ) else {
                        writes++
                        if (version == 20) assertEquals(1, op.frame[11].toInt())
                        else assertEquals(1, (op.frame[9].toInt() - 0x33).toByte().toInt())
                        op.receive(if (version == 20) packet(0xb3, 0) else hex("5aa500049333c996"))
                    }
                }
                // `type` is a protocol parameter: 0 and explicit vehicle type 4 are rejected.
                assertSame(NiuNetworkReply.Rejected, link.startHotConfig(profile, 0, 7, 5000))
                assertSame(NiuNetworkReply.Rejected, link.startHotConfig(profile, 4, 7, 5000))
                assertEquals(0, writes)
                // Phone hotspot mode 1 stays available even when the vehicle supports
                // configured networks; both versions write field 9 = 1 (official NXT Hyper).
                keyNow = null
                assertSame(NiuNetworkReply.Rejected, link.startHotConfig(profile, 1, 7, 5000))
                assertEquals(0, writes)
                keyNow = key
                assertSame(NiuNetworkReply.Accepted, link.startHotConfig(profile, 1, 7, 5000))
                assertEquals(1, writes)
                assertSame(NiuNetworkReply.Rejected, link.startHotConfig(profile, 0, 7, 5000))
                assertEquals(1, writes)
            }
        }
    }

    @Test fun preflightNeverWritesOnFailureConflictUnknownOrMalformedStructure() {
        fun status20(tcp: Int?, hotspot: Int?, vararg extra: Pair<Int, ByteArray>): ByteArray {
            var data = byteArrayOf(78, 87, 0)
            if (tcp != null) data += byteArrayOf(2, tcp.toByte())
            if (hotspot != null) data += byteArrayOf(3, hotspot.toByte())
            for ((tag, value) in extra) data += byteArrayOf(tag.toByte()) + value
            return data.copyOf(40)
        }
        val cases = listOf(
            // Hotspot FAILED is never explicit idle, even with TCP 0; TCP=2+FAILED is conflict.
            status20(0, 2) to NiuNetworkReply.Rejected,
            status20(2, 2) to NiuNetworkReply.Rejected,
            // Missing status / unknown / conflicting values never write.
            ByteArray(40) to NiuNetworkReply.Rejected,
            status20(null, 0) to NiuNetworkReply.Rejected,
            status20(0, null) to NiuNetworkReply.Rejected,
            status20(1, 0) to NiuNetworkReply.Rejected,
            status20(9, 0) to NiuNetworkReply.Rejected,
            status20(0, 9) to NiuNetworkReply.Rejected,
            // Structurally valid explicit idle even without IPv4 may submit once.
            status20(0, 0) to NiuNetworkReply.Accepted,
            // AP-only TCP=2 without failure is read-only verification for every mode.
            status20(2, null) to NiuNetworkReply.Observing,
            status20(2, 0) to NiuNetworkReply.Observing,
        )
        for (version in listOf(20, 21)) {
            for ((state, expected) in cases) {
                var writes = 0
                val link = NiuPhoneHotspot20("FX", 7, { key }, { true }, version,
                    supportsVehicleNetwork = true) { op, _ ->
                    if (op.isQuery) {
                        if (version == 20) op.receive(replies(state).reduce { a, b -> a + b })
                        else {
                            val body = byteArrayOf(0x5a, 0xa5.toByte(), 0, 43, 0x81.toByte()) +
                                ByteArray(40) { (state[it] + 0x33).toByte() }
                            op.receive(body + body.sum().toByte() + byteArrayOf(0x96.toByte()))
                        }
                        if (state[0] == 78.toByte() && state[1] == 87.toByte()) state.copyOf(40) else byteArrayOf()
                    } else {
                        writes++
                        if (version == 20) op.receive(packet(0xb3, 0))
                        else op.receive(hex("5aa500049333c996"))
                    }
                }
                assertSame("v$version state=${state.joinToString()}", expected,
                    link.startVehicleNetwork(profile, 7, 5000))
                assertEquals("v$version state=${state.joinToString()}", if (expected == NiuNetworkReply.Accepted) 1 else 0, writes)
                // Dashboard AP preflight uses the same gate; Observing/Rejected never write.
                val adapter = NiuHotspotAdapter(link)
                val dashboard = adapter.submitNetwork(NiuNetworkRequest.PrepareDashboard, 7, 5000)
                val expectedDashboard = if (expected == NiuNetworkReply.Accepted)
                    NiuNetworkReply.DashboardRequested else expected
                assertSame("v$version dashboard state=${state.joinToString()}", expectedDashboard, dashboard)
                assertEquals("dashboard writes only on explicit idle",
                    if (expected == NiuNetworkReply.Accepted) 2 else 0, writes)
            }
        }
        // Malformed structure with idle-looking bytes (nonzero padding / duplicate tags) never writes.
        for (bad in listOf(
            status20(0, 0).also { it[39] = 2 },
            status20(0, 0, 2 to byteArrayOf(1), 2 to byteArrayOf(0)),
            status20(0, 0, 9 to byteArrayOf(1)),
        )) {
            var writes = 0
            val link = NiuPhoneHotspot20("FX", 7, { key }, { true }, 20) { op, _ ->
                if (op.isQuery) op.receive(replies(bad).reduce { a, b -> a + b })
                else { writes++; op.receive(packet(0xb3, 0)) }
            }
            assertSame(NiuNetworkReply.Rejected, link.startHotConfig(profile, 1, 7, 5000))
            assertEquals(0, writes)
            val adapter = NiuHotspotAdapter(link)
            assertSame(NiuNetworkReply.Rejected, adapter.submitNetwork(NiuNetworkRequest.PrepareDashboard, 7, 5000))
            assertEquals(0, writes)
        }
    }

    @Test fun explicitIdleAcceptsMissingOrAllZeroAddressButRejectsIllegalIpv4() {
        fun idleWithIp(vararg octets: Int): ByteArray {
            var data = byteArrayOf(78, 87, 0, 1)
            for (o in octets) data += o.toByte()
            data += byteArrayOf(2, 0, 3, 0)
            return data.copyOf(40)
        }
        val acceptedIdle = listOf(
            "no-address" to idle,
            "0.0.0.0" to idleWithIp(0, 0, 0, 0),
            "192.168.43.2" to idleWithIp(192, 168, 43, 2),
        )
        val rejectedIdle = listOf(
            "127.0.0.1" to idleWithIp(127, 0, 0, 1),
            "224.0.0.1" to idleWithIp(224, 0, 0, 1),
            "169.254.1.1" to idleWithIp(169, 254, 1, 1),
            "255.255.255.255" to idleWithIp(255, 255, 255, 255),
            "0.1.2.3" to idleWithIp(0, 1, 2, 3),
        )
        for ((label, state) in acceptedIdle + rejectedIdle) {
            var writes = 0
            val link = NiuPhoneHotspot20("FX", 7, { key }, { true }, 20) { op, _ ->
                if (op.isQuery) op.receive(replies(state).reduce { a, b -> a + b })
                else { writes++; op.receive(packet(0xb3, 0)) }
            }
            val expected = if (acceptedIdle.any { it.first == label }) NiuNetworkReply.Accepted
            else NiuNetworkReply.Rejected
            assertSame(label, expected, link.startHotConfig(profile, 1, 7, 5000))
            assertEquals(label, if (expected == NiuNetworkReply.Accepted) 1 else 0, writes)
            // Dashboard AP uses the same idle address validation; illegal idle IP never writes.
            val adapter = NiuHotspotAdapter(link)
            val dashboard = adapter.submitNetwork(NiuNetworkRequest.PrepareDashboard, 7, 5000)
            assertSame(label + " dashboard",
                if (expected == NiuNetworkReply.Accepted) NiuNetworkReply.DashboardRequested else NiuNetworkReply.Rejected,
                dashboard)
            assertEquals(label, if (expected == NiuNetworkReply.Accepted) 2 else 0, writes)
        }
        // A ready snapshot with unassigned all-zero IP is never reusable for a new projection.
        val zeroReady = byteArrayOf(78, 87, 0, 1, 0, 0, 0, 0, 2, 2, 3, 3).copyOf(40)
        var writes = 0
        val link = NiuPhoneHotspot20("FX", 7, { key }, { true }, 20) { op, _ ->
            if (op.isQuery) op.receive(replies(zeroReady).reduce { a, b -> a + b })
            else { writes++; op.receive(packet(0xb3, 0)) }
        }
        assertSame(NiuNetworkReply.Observing, link.startHotConfig(profile, 1, 7, 5000))
        assertEquals(0, writes)
        assertEquals(NiuProjectionPreflightVerdict.REUSABLE,
            niuProjectionPreflight(idleWithIp(192, 168, 43, 2).also { it[9] = 2; it[11] = 3 }))
        assertEquals(NiuProjectionPreflightVerdict.OBSERVING,
            niuProjectionPreflight(zeroReady))
        assertEquals(NiuProjectionPreflightVerdict.EXPLICIT_IDLE,
            niuProjectionPreflight(idleWithIp(0, 0, 0, 0)))
        assertEquals(NiuProjectionPreflightVerdict.REJECTED,
            niuProjectionPreflight(idleWithIp(127, 0, 0, 1)))
    }

    @Test fun dashboardTcpReadyUsesTcpQueryAndRequiresConnectedHotspotNotFailureState() {
        var current = idle.clone().also { it[4] = 2 } // hotspot DISCONNECTED (0), TCP ready (2)
        var reads = 0
        val link = NiuPhoneHotspot20(
            "FX", 7, { key }, { true }, 20, supportsVehicleNetwork = true,
        ) { op, _ ->
            if (op.isQuery) {
                reads++
                op.receive(replies(current).reduce { a, b -> a + b })
            } else { op.receive(packet(0xb3, 0)); byteArrayOf(1) }
        }
        val adapter = NiuHotspotAdapter(link)
        assertTrue(adapter.dashboardTcpReady(500)) // TCP route reads TCP snapshot once
        assertEquals(1, reads)
        // Hotspot status 2 (FAILED) with TCP raw 2 must not be reported as ready.
        current = current.copyOf().also { it[6] = 2 }
        assertFalse(adapter.dashboardTcpReady(500))
        assertEquals(2, reads)
        // Connected hotspot (3) with TCP raw 2 is ready, but TCP raw 1 is still waiting.
        current = current.copyOf().also { it[6] = 3 }
        assertTrue(adapter.dashboardTcpReady(500))
        current = current.copyOf().also { it[4] = 1 }
        assertFalse(adapter.dashboardTcpReady(500))
        assertEquals(4, reads)
        // TCP-only partial snapshot (no hotspot field, no IPv4) is a valid AP TCP-ready state.
        current = byteArrayOf(78, 87, 0, 2, 2).copyOf(40)
        assertTrue(adapter.dashboardTcpReady(500))
        assertEquals(5, reads)
        // A snapshot with only hotspot and no TCP field is not ready.
        current = byteArrayOf(78, 87, 0, 3, 3).copyOf(40)
        assertFalse(adapter.dashboardTcpReady(500))
        // Invalid padding is structurally rejected even when TCP raw status says 2.
        current = byteArrayOf(78, 87, 0, 2, 2).copyOf(40).also { it[39] = 2 }
        assertFalse(adapter.dashboardTcpReady(500))
        assertEquals(7, reads)
    }
}
