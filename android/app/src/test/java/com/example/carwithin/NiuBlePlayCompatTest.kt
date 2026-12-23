package com.example.carwithin

import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuBlePlayCompatTest {
    private val key = "0123456789abcdef"
    private val context = NiuLiveConnectionContext("AA:BB:CC:DD:EE:FF", 7L, 20)

    private class Provider(
        override val connectionId: Long = 7L,
        override val mtu: Int = 517,
        override val protocolVersion: Int = 20,
        override val target: Int = 0x12,
        override val navigationModule: NiuBleNavigationModule,
    ) : NiuBleMixedWriteProvider {
        @Volatile var ready = true
        val aborts = AtomicInteger()
        val wakes = AtomicInteger()
        override fun isReady(): Boolean = ready
        override fun beginTransfer(start: NiuBleFileEvent.TransferStart): Boolean = ready
        override fun abortTransfer(reason: String) { aborts.incrementAndGet() }
        override fun wake() { wakes.incrementAndGet() }
    }

    private fun module(protocolVersion: Int = 20, mtu: Int = 517): NiuWindPhotoChannel =
        NiuWindPhotoChannel(context.copy(protocolVersion = protocolVersion), mtu) { key }

    private fun provider(
        protocolVersion: Int = 20,
        mtu: Int = 517,
        module: NiuWindPhotoChannel = module(protocolVersion, mtu),
    ) = Provider(protocolVersion = protocolVersion, mtu = mtu, target = module.target, navigationModule = module)

    private fun settings(
        model: NiuPhotoModel = NiuPhotoModel.PLAY,
        protocolVersion: Int = 20,
        mtu: Int = 517,
        interval: Int? = null,
    ): NiuBleSettings {
        val values = if (interval == null) emptyMap() else mapOf(NiuPhotoField.INTERVAL to interval)
        return NiuPhotoOptions(model, values).applyTo(
            NiuBleSettings(mtu = mtu, protocolVersion = protocolVersion),
        )
    }

    private fun session(
        provider: Provider,
        clock: AtomicLong,
        hourMinute: Pair<Int, Int> = 9 to 41,
        unix: Long = 1_700_000_000L,
    ): NiuBleMixedWriteSession = NiuBleMixedWriteSession(
        provider = provider,
        writeCompletionTimeoutMillis = 4_000L,
        clockMillis = { clock.get() },
        unixSeconds = { unix },
        localHourMinute = { hourMinute },
        compatClockEnabled = false,
    )

    private fun bytes(hex: String): ByteArray = NiuKqiCrypto.hexToBytes(hex)

    private fun decrypt(frame: ByteArray, key: String = this.key): ByteArray =
        bytes(NiuKqiCrypto.aesDecryptHex(NiuKqiCrypto.bytesToHex(frame.copyOfRange(3, 19)), key))

    private fun checksumOk(frame: ByteArray): Boolean {
        if (frame.isEmpty()) return false
        var sum = 0
        for (index in 0 until frame.size - 1) sum = (sum + (frame[index].toInt() and 0xFF)) and 0xFF
        return sum == (frame.last().toInt() and 0xFF)
    }

    private data class Record(
        val at: Long,
        val frame: ByteArray,
        val mode: NiuBleWriteMode,
    )

    private fun drive(
        session: NiuBleMixedWriteSession,
        clock: AtomicLong,
        ready: () -> Boolean,
        limitMs: Long = 20_000L,
        onWrite: (Int, Record) -> Boolean = { _, _ -> true },
    ): List<Record> {
        val records = mutableListOf<Record>()
        while (!ready() && clock.get() <= limitMs) {
            val write = session.nextWrite()
            if (write == null) {
                clock.incrementAndGet()
                continue
            }
            val record = Record(clock.get(), write.frame.copyOf(), write.mode)
            records += record
            val ok = onWrite(records.size - 1, record)
            session.onWriteCompleted(write.mode, ok)
            if (!ok) break
        }
        return records
    }

    private fun submit(
        session: NiuBleMixedWriteSession,
        file: ByteArray,
        settings: NiuBleSettings = settings(),
        persistent: Boolean = false,
    ): Long {
        assertTrue(session.reservePhoto())
        val started = session.submitPlayCompatTransfer(file, settings, persistent)
        assertTrue(started.toString(), started is NiuPlayCompatStartResult.Started)
        return (started as NiuPlayCompatStartResult.Started).id
    }

    @Test fun onlyExplicitPlayBle20UsesCompatibilityPolicy() {
        assertTrue(NiuBlePlayCompat.supports(NiuPhotoModel.PLAY, 20))
        assertFalse(NiuBlePlayCompat.supports(NiuPhotoModel.PLAY, 21))
        assertFalse(NiuBlePlayCompat.supports(NiuPhotoModel.PLAY, 10))
        assertFalse(NiuBlePlayCompat.supports(NiuPhotoModel.NXT_SPORT, 20))
        assertFalse(NiuBlePlayCompat.supports(null, 20))

        assertEquals(450L, NiuBlePlayCompat.targetStartIntervalMs(1))
        assertEquals(450L, NiuBlePlayCompat.targetStartIntervalMs(6))
        assertEquals(550L, NiuBlePlayCompat.targetStartIntervalMs(7))
        assertEquals(550L, NiuBlePlayCompat.targetStartIntervalMs(8))
        assertEquals(650L, NiuBlePlayCompat.targetStartIntervalMs(9))
        assertEquals(650L, NiuBlePlayCompat.startIntervalMs(9, 300L))
        assertEquals(2_000L, NiuBlePlayCompat.startIntervalMs(3, 2_000L))
        assertEquals(650L, NiuBlePlayCompat.startIntervalMs(9, 300L, backlog = 8))
        assertEquals(900L, NiuBlePlayCompat.startIntervalMs(9, 300L, backlog = 9))

        val fmt20 = module(20)
        assertNotNull(fmt20)
        assertTrue(NiuBleMixedWriteSession(provider()).supportsPlayCompatTransfer())
        assertFalse(NiuBleMixedWriteSession(provider(protocolVersion = 21, module = module(21))).supportsPlayCompatTransfer())
        assertFalse(NiuBleMixedWriteSession(provider(protocolVersion = 10, module = module(10))).supportsPlayCompatTransfer())
        // Explicit NXT Sport or BLE21 does not enter the compatibility path.
        val clock = AtomicLong(0L)
        val provider = provider()
        val sport = session(provider, clock)
        sport.configurePlayCompatModel(NiuPhotoModel.NXT_SPORT)
        assertEquals(null, sport.nextWrite())
        assertEquals(0, provider.wakes.get())
        assertFalse(NiuBlePlayCompat.supports(NiuPhotoModel.NXT_SPORT, 20))
    }

    @Test fun initializationScheduleMatchesVerifiedFramesAndFreshTimestamps() {
        val now = 1_700_000_000L
        val specs = NiuBlePlayCompat.initializationSpecs(now)!!
        assertEquals(listOf(337L, 394L, 459L, 509L, 664L, 711L, 825L, 962L, 1039L, 1210L), specs.map { it.offsetMs })
        assertEquals("012200", NiuKqiCrypto.bytesToHex(specs[0].header).lowercase())
        assertEquals("4400040000000c000000000000000000", NiuKqiCrypto.bytesToHex(specs[0].plaintext).lowercase())
        assertEquals("010500", NiuKqiCrypto.bytesToHex(specs[1].header).lowercase())
        val nowBytes = NiuBlePlayCompat.be32(now)
        assertTrue(specs[1].plaintext.contentEquals(bytes("0000000f") + nowBytes + NiuBlePlayCompat.be32(now + 60) + bytes("0000000f")))
        assertEquals("012200", NiuKqiCrypto.bytesToHex(specs[2].header).lowercase())
        assertTrue(specs[2].plaintext.contentEquals(bytes("40004f") + nowBytes + ByteArray(9)))
        assertEquals("44000541001d", NiuKqiCrypto.bytesToHex(specs[3].plaintext).lowercase().substring(0, 12))
        assertTrue(specs[3].plaintext.copyOfRange(6, 16).all { it == 0.toByte() })
        assertEquals("40004d40010941000810000010000610", NiuKqiCrypto.bytesToHex(specs[4].plaintext).lowercase())
        assertEquals("000710000c", NiuKqiCrypto.bytesToHex(specs[5].plaintext).lowercase().substring(0, 10))
        assertTrue(specs[6].plaintext.contentEquals(bytes("440005") + ByteArray(13)))
        assertTrue(specs[7].plaintext.contentEquals(specs[4].plaintext))
        assertTrue(specs[8].plaintext.contentEquals(specs[5].plaintext))
        assertTrue(specs[9].plaintext.contentEquals(specs[6].plaintext))
        val later = NiuBlePlayCompat.initializationSpecs(now + 1)!!
        assertFalse(specs[1].plaintext.contentEquals(later[1].plaintext))
        assertFalse(specs[2].plaintext.contentEquals(later[2].plaintext))
        // Old captured fixture values are never embedded; caller supplies current seconds.
        assertTrue(NiuBlePlayCompat.initializationSpecs(-1L) == null)
        assertTrue(NiuBlePlayCompat.initializationSpecs(0xFFFF_FFFFL) == null)

        // Protected frame checksum and AES round trip use the authorized session block.
        val protect = { block: ByteArray -> bytes(NiuKqiCrypto.aesEncryptHex(NiuKqiCrypto.bytesToHex(block), key)) }
        val frame = NiuBlePlayCompat.encodeProtected(specs[0].header, specs[0].plaintext, protect)!!
        assertEquals(20, frame.size)
        assertEquals("012200", NiuKqiCrypto.bytesToHex(frame.copyOfRange(0, 3)).lowercase())
        assertTrue(decrypt(frame).contentEquals(specs[0].plaintext))
        assertTrue(checksumOk(frame))
        assertFalse(NiuBlePlayCompat.encodeProtected(bytes("0122"), specs[0].plaintext, protect) != null)
        assertFalse(NiuBlePlayCompat.encodeProtected(specs[0].header, ByteArray(15), protect) != null)
    }

    @Test fun overlayCleanupUsesSixtyFourByteBlockAndFourHeaders() {
        val hour = 14
        val minute = 7
        val payload = NiuBlePlayCompat.overlayPlaintext(hour, minute)
        assertEquals(64, payload.size)
        assertTrue(
            payload.contentEquals(
                bytes("10002600011000290000100025001000270000100028") +
                    byteArrayOf(hour.toByte(), minute.toByte()) +
                    bytes("10002a") +
                    ByteArray(37),
            ),
        )
        val protectCalls = mutableListOf<ByteArray>()
        val protect = { block: ByteArray ->
            protectCalls += block.copyOf()
            bytes(NiuKqiCrypto.aesEncryptHex(NiuKqiCrypto.bytesToHex(block), key))
        }
        val specs = NiuBlePlayCompat.overlaySpecs(hour, minute)
        assertEquals(4, specs.size)
        assertEquals(
            listOf("012203", "010202", "010201", "010200"),
            specs.map { NiuKqiCrypto.bytesToHex(it.first).lowercase() },
        )
        val joined = specs.map { it.second }.reduce { left, right -> left + right }
        assertTrue(joined.contentEquals(payload))
        val frames = specs.map { (header, plain) ->
            NiuBlePlayCompat.encodeProtected(header, plain, protect)!!
        }
        assertTrue(frames.all { it.size == 20 && checksumOk(it) })
        val decoded = frames.map { decrypt(it) }.reduce { left, right -> left + right }
        assertTrue(decoded.contentEquals(payload))
        assertEquals(4, protectCalls.size)
        assertEquals(listOf(16, 16, 16, 16), protectCalls.map { it.size })
    }

    @Test fun firstPhotoWaitsForInitOverlayAndScheduledImageOffsets() {
        val clock = AtomicLong(0L)
        val provider = provider()
        val session = session(provider, clock)
        val file = ByteArray(1_500) { (it % 251 + 1).toByte() }
        val id = submit(session, file, settings(), persistent = false)
        val records = drive(session, clock, { session.playCompatResultReady(id) }, 6_000L)
        val result = session.awaitPlayCompatResult(id) { false }!!
        session.finishPhoto(result.success, result.businessConfirmed)
        assertTrue(result.success)
        assertFalse(result.cancelled)
        assertTrue(result.compatibilityResultForTest())
        assertEquals(3, result.chunks)
        assertEquals(3, result.writtenChunks)
        assertEquals(0, result.ackGroups)
        assertFalse(result.businessConfirmed)

        // Exact init offsets, then the 4-frame overlay batch at 900ms.
        val at = { ms: Long -> records.filter { it.at == ms } }
        assertEquals(1, at(337).size)
        assertEquals(1, at(394).size)
        assertEquals(1, at(459).size)
        assertEquals(1, at(509).size)
        assertEquals(1, at(664).size)
        assertEquals(1, at(711).size)
        assertEquals(1, at(825).size)
        val overlay = at(900)
        assertEquals(4, overlay.size)
        assertEquals(
            listOf("012203", "010202", "010201", "010200"),
            overlay.map { NiuKqiCrypto.bytesToHex(it.frame.copyOfRange(0, 3)).lowercase() },
        )
        val overlayPlain = overlay.map { decrypt(it.frame) }.reduce { l, r -> l + r }
        assertTrue(overlayPlain.contentEquals(NiuBlePlayCompat.overlayPlaintext(9, 41)))
        assertEquals(1, at(962).size)
        assertEquals(1, at(1039).size)
        assertEquals(1, at(1210).size)
        // Init/overlay frames use no-response preference and valid session protection/checksum.
        assertTrue(records.take(14).all { it.mode == NiuBleWriteMode.NO_RESPONSE && it.frame.size == 20 && checksumOk(it.frame) })
        assertEquals("012200", NiuKqiCrypto.bytesToHex(at(337)[0].frame.copyOfRange(0, 3)).lowercase())
        val tsPlain = decrypt(at(459)[0].frame)
        assertTrue(tsPlain.copyOfRange(3, 7).contentEquals(NiuBlePlayCompat.be32(1_700_000_000L)))

        // Photo: start +0, info +150, first chunk +240, later chunks >=16ms.
        val start = records.first { NiuKqiCrypto.bytesToHex(it.frame.copyOfRange(0, 3)).equals("010d00", true) && it.at >= 1_300L }
        assertEquals(1_300L, start.at)
        val startPlain = decrypt(start.frame)
        assertEquals(0x12, startPlain[0].toInt() and 0xFF)
        assertEquals(1, startPlain[1].toInt() and 0xFF)
        assertEquals(1, startPlain[2].toInt() and 0xFF)
        assertEquals(1, startPlain[3].toInt() and 0xFF)
        assertEquals(0x00, startPlain[4].toInt() and 0xFF)
        assertEquals(0x03, startPlain[5].toInt() and 0xFF)
        val sum16 = niuBleSum16(file) and 0xFFFF
        assertEquals((sum16 ushr 8) and 0xFF, startPlain[6].toInt() and 0xFF)
        assertEquals(sum16 and 0xFF, startPlain[7].toInt() and 0xFF)
        val info = records.first { it.at > start.at && (it.frame[0].toInt() and 0xFF) != 0x04 && (it.frame[0].toInt() and 0xFF) != 0x05 }
        assertEquals(start.at + 150L, info.at)
        val infoPlain = decrypt(info.frame)
        assertEquals(0x12, infoPlain[0].toInt() and 0xFF)
        assertEquals(0x02, infoPlain[1].toInt() and 0xFF)
        assertEquals(0x01, infoPlain[2].toInt() and 0xFF)
        assertEquals(0x01, infoPlain[3].toInt() and 0xFF)
        assertEquals(0x01, infoPlain[4].toInt() and 0xFF)
        assertEquals(0x59, infoPlain[5].toInt() and 0xFF)
        assertEquals(0x00, infoPlain[6].toInt() and 0xFF)
        assertEquals(0xFF, infoPlain[7].toInt() and 0xFF)
        // JPEG length 1500 = 0x000005DC
        assertEquals(listOf(0, 0, 0x05, 0xDC), (8..11).map { infoPlain[it].toInt() and 0xFF })
        val chunks = records.filter { (it.frame[0].toInt() and 0xFF) == 0x04 }
        assertEquals(3, chunks.size)
        assertEquals(start.at + 240L, chunks[0].at)
        assertTrue(chunks.zipWithNext().all { (a, b) -> b.at - a.at >= 16L })
        assertTrue(chunks.all { niuBleIsValidatedLegacyJpegChunk(it.frame) })
        assertEquals(501, chunks[0].frame.size - 8)
        assertEquals(501, chunks[1].frame.size - 8)
        assertEquals(498, chunks[2].frame.size - 8)
        assertTrue(chunks.all { it.mode == NiuBleWriteMode.NO_RESPONSE })
        // No business ACK was ever received, yet the scheduled writes completed without fake ACK.
        assertEquals(0, provider.aborts.get())
    }

    private fun NiuPlayCompatResult.compatibilityResultForTest(): Boolean =
        !cancelled && chunkCountIsSane()

    private fun NiuPlayCompatResult.chunkCountIsSane(): Boolean = chunks == writtenChunks && chunks > 0

    @Test fun continuousStartIntervalOverlayAtomicityAndCleanupPeriodic() {
        val clock = AtomicLong(0L)
        val provider = provider()
        val session = session(provider, clock)
        val file = ByteArray(1_500) { (it % 251 + 1).toByte() }
        val firstId = submit(session, file, settings(interval = 300), persistent = true)
        val firstRecords = drive(session, clock, { session.playCompatResultReady(firstId) }, 6_000L)
        val firstResult = session.awaitPlayCompatResult(firstId) { false }!!
        session.finishPhoto(firstResult.success, firstResult.businessConfirmed)
        assertTrue(firstResult.success)
        val firstStart = firstRecords.first { it.at >= 1_300L && NiuKqiCrypto.bytesToHex(it.frame.copyOfRange(0, 3)).equals("010d00", true) }.at
        assertEquals(1_300L, firstStart)

        // Keep the persistent timeline idle to 5.8s, then start a second photo near the 5.9s overlay.
        clock.set(5_800L)
        val secondId = submit(session, file, settings(interval = 300), persistent = true)
        val secondRecords = mutableListOf<Record>()
        secondRecords += drive(session, clock, { session.playCompatResultReady(secondId) }, 8_000L)
        val secondResult = session.awaitPlayCompatResult(secondId) { false }!!
        session.finishPhoto(secondResult.success, secondResult.businessConfirmed)
        assertTrue(secondResult.success)
        val secondStartRecord = secondRecords.first { NiuKqiCrypto.bytesToHex(it.frame.copyOfRange(0, 3)).equals("010d00", true) }
        assertEquals(5_800L, secondStartRecord.at)
        val secondChunks = secondRecords.filter { (it.frame[0].toInt() and 0xFF) == 0x04 }
        val lastChunkAt = secondChunks.last().at
        val lastChunkIndex = secondRecords.indexOf(secondChunks.last())
        // Drain the overlay batch that became due while the second photo owned the link.
        secondRecords += drive(session, clock, { false }, clock.get() + 100L)
        val overlayHeaders = setOf("012203", "010202", "010201", "010200")
        val overlayRecords = secondRecords.filter {
            NiuKqiCrypto.bytesToHex(it.frame.copyOfRange(0, 3)).lowercase() in overlayHeaders
        }
        assertTrue("periodic overlay at 5.9s should run after the active photo batch", overlayRecords.isNotEmpty())
        assertTrue(overlayRecords.first().at >= lastChunkAt)
        assertEquals(4, overlayRecords.size)
        assertEquals(
            listOf("012203", "010202", "010201", "010200"),
            overlayRecords.map { NiuKqiCrypto.bytesToHex(it.frame.copyOfRange(0, 3)).lowercase() },
        )
        assertTrue(overlayRecords.zipWithNext().all { (a, b) -> b.at >= a.at })
        // No overlay frame was interleaved between the second photo's start and its final chunk.
        assertTrue(secondRecords.indexOf(overlayRecords.first()) > lastChunkIndex)

        // Second persistent photo must respect max(user=300, target 450) start spacing.
        val thirdClock = AtomicLong(0L)
        val thirdProvider = provider()
        val third = session(thirdProvider, thirdClock)
        val id1 = submit(third, file, settings(interval = 300), persistent = true)
        val r1 = drive(third, thirdClock, { third.playCompatResultReady(id1) }, 6_000L)
        val res1 = third.awaitPlayCompatResult(id1) { false }!!
        third.finishPhoto(res1.success, res1.businessConfirmed)
        val start1 = r1.first { it.at >= 1_300L && NiuKqiCrypto.bytesToHex(it.frame.copyOfRange(0, 3)).equals("010d00", true) }.at
        val id2 = submit(third, file, settings(interval = 300), persistent = true)
        val r2 = drive(third, thirdClock, { third.playCompatResultReady(id2) }, 6_000L)
        val res2 = third.awaitPlayCompatResult(id2) { false }!!
        third.finishPhoto(res2.success, res2.businessConfirmed)
        val start2 = r2.first { NiuKqiCrypto.bytesToHex(it.frame.copyOfRange(0, 3)).equals("010d00", true) }.at
        assertTrue("start2=$start2 start1=$start1", start2 - start1 >= 450L)
        third.cancel("test done")
        assertFalse(third.playCompatHasPendingWork())
    }

    @Test fun slowUserIntervalIsPreservedForCompatibilityPhotos() {
        val clock = AtomicLong(0L)
        val provider = provider()
        val s = session(provider, clock)
        val file = ByteArray(1_500) { (it % 251 + 1).toByte() }
        val id1 = submit(s, file, settings(interval = 2_000), persistent = true)
        val r1 = drive(s, clock, { s.playCompatResultReady(id1) }, 4_000L)
        val res1 = s.awaitPlayCompatResult(id1) { false }!!
        s.finishPhoto(res1.success, res1.businessConfirmed)
        val firstStart = r1.first { it.at >= 1_300L && NiuKqiCrypto.bytesToHex(it.frame.copyOfRange(0, 3)).equals("010d00", true) }.at
        val id2 = submit(s, file, settings(interval = 2_000), persistent = true)
        val r2 = drive(s, clock, { s.playCompatResultReady(id2) }, 7_000L)
        val res2 = s.awaitPlayCompatResult(id2) { false }!!
        s.finishPhoto(res2.success, res2.businessConfirmed)
        val secondStart = r2.first { NiuKqiCrypto.bytesToHex(it.frame.copyOfRange(0, 3)).equals("010d00", true) }.at
        assertTrue("slow user interval should keep >=2000ms spacing", secondStart - firstStart >= 2_000L)
        s.endPlayCompatSession("test")
        assertFalse(s.playCompatHasPendingWork())
    }

    @Test fun writeFailureExplicitRejectionCancelAndModelSwitchLeaveNoTasks() {
        // System write failure stops immediately and reports the failed stage.
        val clock1 = AtomicLong(0L)
        val p1 = provider()
        val s1 = session(p1, clock1)
        val id1 = submit(s1, ByteArray(1_500), settings(), persistent = true)
        val r1 = drive(s1, clock1, { s1.playCompatResultReady(id1) }, 5_000L) { _, record ->
            !(record.frame.size > 2 && (record.frame[0].toInt() and 0xFF) == 0x04)
        }
        val res1 = s1.awaitPlayCompatResult(id1) { false }!!
        s1.finishPhoto(false)
        assertFalse(res1.success)
        assertTrue(res1.stage.orEmpty().contains("分片"))
        assertEquals(1, p1.aborts.get())
        assertFalse(s1.ready)
        assertFalse(s1.playCompatHasPendingWork())
        val countAfterFail = r1.size
        clock1.addAndGet(10_000L)
        assertEquals(null, s1.nextWrite())
        assertEquals(countAfterFail, r1.size)

        // Explicit refusal notification during initialization stops before photo.
        val clock2 = AtomicLong(0L)
        val p2 = provider()
        val s2 = session(p2, clock2)
        val id2 = submit(s2, ByteArray(500), settings(), persistent = false)
        val r2 = drive(s2, clock2, { s2.playCompatResultReady(id2) }, 5_000L) { index, _ ->
            if (index == 0) {
                val rejection = ByteArray(20)
                rejection[0] = 1
                rejection[1] = 0xC2.toByte()
                rejection[2] = 0
                rejection[19] = NiuBlePlayCompat.checksum(rejection, 19)
                assertTrue(s2.onNotificationForGeneration(rejection, p2.connectionId))
                false
            } else true
        }
        val res2 = s2.awaitPlayCompatResult(id2) { false }!!
        s2.finishPhoto(false)
        assertFalse(res2.success)
        assertTrue(res2.stage.orEmpty().contains("初始化"))
        assertEquals(1, p2.aborts.get())
        assertFalse(s2.playCompatHasPendingWork())
        assertTrue(r2.size <= 1)

        // Explicit command-CD refusal for photo start stops at start stage.
        val clock3 = AtomicLong(0L)
        val module3 = module()
        val p3 = provider(module = module3)
        val s3 = session(p3, clock3)
        val id3 = submit(s3, ByteArray(500), settings(), persistent = true)
        var injectedPhotoCd = false
        val r3 = drive(s3, clock3, { s3.playCompatResultReady(id3) }, 4_000L) { _, record ->
            if (!injectedPhotoCd && NiuKqiCrypto.bytesToHex(record.frame.copyOfRange(0, 3)).equals("010d00", true) && record.at >= 1_300L) {
                injectedPhotoCd = true
                val body = ByteArray(16)
                body[0] = 0x12
                body[1] = 1
                val protected = module3.protect(body)!!
                val cd = ByteArray(20)
                cd[0] = 1
                cd[1] = 0xCD.toByte()
                cd[2] = 0
                protected.copyInto(cd, 3)
                cd[19] = NiuBlePlayCompat.checksum(cd, 19)
                assertTrue(s3.onNotificationForGeneration(cd, p3.connectionId))
                false
            } else true
        }
        val res3 = s3.awaitPlayCompatResult(id3) { false }!!
        s3.finishPhoto(false)
        assertTrue(injectedPhotoCd)
        assertFalse(res3.success)
        assertTrue(res3.stage.orEmpty().contains("开始传输"))
        assertFalse(s3.playCompatHasPendingWork())

        // Stop/cancel cancels queued work and late callbacks cannot send more frames.
        val clock4 = AtomicLong(0L)
        val p4 = provider()
        val s4 = session(p4, clock4)
        val id4 = submit(s4, ByteArray(1_500), settings(), persistent = true)
        drive(s4, clock4, { s4.playCompatResultReady(id4) }, 6_000L)
        val res4 = s4.awaitPlayCompatResult(id4) { false }!!
        s4.finishPhoto(res4.success, res4.businessConfirmed)
        assertTrue(s4.playCompatHasPendingWork())
        s4.cancel("用户停止")
        assertFalse(s4.playCompatHasPendingWork())
        assertEquals(null, s4.nextWrite())
        assertFalse(s4.ready)

        // Model switch away from Play cancels persistent maintenance work.
        val clock5 = AtomicLong(0L)
        val p5 = provider()
        val s5 = session(p5, clock5)
        val id5 = submit(s5, ByteArray(500), settings(), persistent = true)
        drive(s5, clock5, { s5.playCompatResultReady(id5) }, 4_000L)
        val res5 = s5.awaitPlayCompatResult(id5) { false }!!
        s5.finishPhoto(res5.success, res5.businessConfirmed)
        assertTrue(s5.playCompatHasPendingWork())
        s5.configurePlayCompatModel(NiuPhotoModel.WIND)
        assertFalse(s5.playCompatHasPendingWork())
        clock5.addAndGet(10_000L)
        assertEquals(null, s5.nextWrite())
        // Non-Play configuration does not start compatibility sends.
        s5.configurePlayCompatModel(NiuPhotoModel.NXT_SPORT)
        assertEquals(null, s5.nextWrite())
    }

    @Test fun verificationStateKeepsOriginalSemanticsAndHidesOnlyPlayBadge() {
        assertEquals(
            listOf(
                NiuPhotoModel.NX_WIND_PLUS,
                NiuPhotoModel.FX_WIND_PLUS,
                NiuPhotoModel.NXT_SPORT,
                NiuPhotoModel.PLAY,
                NiuPhotoModel.NXT2_CITI_2026,
                NiuPhotoModel.NXT2_SPORT_2026,
                NiuPhotoModel.NX_MARATHON_2026,
            ),
            NiuPhotoModel.entries.filter { it.needsVerification },
        )
        assertEquals(
            listOf(
                NiuPhotoModel.NX_WIND_PLUS,
                NiuPhotoModel.FX_WIND_PLUS,
                NiuPhotoModel.NXT_SPORT,
                NiuPhotoModel.NXT2_CITI_2026,
                NiuPhotoModel.NXT2_SPORT_2026,
                NiuPhotoModel.NX_MARATHON_2026,
            ),
            NiuPhotoModel.entries.filter { it.showsVerificationBadge },
        )
        assertEquals("未验证", NiuPhotoModel.NX_WIND_PLUS.listVerificationText)
        assertEquals("未验证", NiuPhotoModel.FX_WIND_PLUS.listVerificationText)
        assertEquals("未验证", NiuPhotoModel.NX_WIND_PLUS.detailVerificationText)
        assertEquals("未验证", NiuPhotoModel.FX_WIND_PLUS.detailVerificationText)
        assertEquals("未验证", NiuPhotoModel.NX_MARATHON_2026.listVerificationText)
        assertEquals("未验证", NiuPhotoModel.NX_MARATHON_2026.detailVerificationText)
        assertEquals("未验证", NiuPhotoModel.NXT_SPORT.listVerificationText)
        assertEquals("未验证", NiuPhotoModel.NXT2_SPORT_2026.listVerificationText)
        assertEquals("未验证", NiuPhotoModel.NXT_SPORT.detailVerificationText)
        assertEquals("未验证", NiuPhotoModel.NXT2_SPORT_2026.detailVerificationText)
        assertNull(NiuPhotoModel.PLAY.listVerificationText)
        assertNull(NiuPhotoModel.WIND.listVerificationText)
        assertTrue(NiuPhotoModel.PLAY.needsVerification)
        assertFalse(NiuPhotoModel.PLAY.showsVerificationBadge)
        assertTrue(NiuPhotoModel.NXT_SPORT.showsVerificationBadge)
        assertTrue(NiuPhotoModel.NXT2_CITI_2026.needsVerification)
        assertTrue(NiuPhotoModel.NXT2_CITI_2026.showsVerificationBadge)
        assertTrue(NiuPhotoModel.NXT2_SPORT_2026.needsVerification)
        assertTrue(NiuPhotoModel.NXT2_SPORT_2026.showsVerificationBadge)
        assertTrue(NiuPhotoModel.NX_MARATHON_2026.needsVerification)
        assertTrue(NiuPhotoModel.NX_MARATHON_2026.showsVerificationBadge)
        assertTrue(NiuPhotoModel.NX_MARATHON_2026.isExplicitlyUnverified)
        assertFalse(NiuPhotoModel.NXT2_SPORT_2026.isExplicitlyUnverified)
    }

    @Test fun previousPhotoChunkCountControlsNextStartInterval() {
        val clock = AtomicLong(0L)
        val provider = provider()
        val s = session(provider, clock)
        // First image: 4008 bytes / 501 = 8 chunks -> target interval 550 ms.
        val first = ByteArray(4_008) { (it % 251 + 1).toByte() }
        val second = ByteArray(1_500) { (it % 251 + 1).toByte() }
        val id1 = submit(s, first, settings(interval = 300), persistent = true)
        val r1 = drive(s, clock, { s.playCompatResultReady(id1) }, 5_000L)
        val res1 = s.awaitPlayCompatResult(id1) { false }!!
        s.finishPhoto(res1.success, res1.businessConfirmed)
        assertEquals(8, res1.chunks)
        val start1 = r1.first { it.at >= 1_300L && NiuKqiCrypto.bytesToHex(it.frame.copyOfRange(0, 3)).equals("010d00", true) }.at
        val id2 = submit(s, second, settings(interval = 300), persistent = true)
        val r2 = drive(s, clock, { s.playCompatResultReady(id2) }, 6_000L)
        val res2 = s.awaitPlayCompatResult(id2) { false }!!
        s.finishPhoto(res2.success, res2.businessConfirmed)
        assertEquals(3, res2.chunks)
        val start2 = r2.first { NiuKqiCrypto.bytesToHex(it.frame.copyOfRange(0, 3)).equals("010d00", true) }.at
        assertTrue("8->3 chunks must keep previous 550ms target, start1=$start1 start2=$start2", start2 - start1 >= 550L)
        s.endPlayCompatSession("test")
    }

    private fun errorAck(index: Int, status: Int): ByteArray {
        val frame = ByteArray(20)
        frame[0] = 0x04
        frame[1] = (index ushr 24).toByte()
        frame[2] = (index ushr 16).toByte()
        frame[3] = (index ushr 8).toByte()
        frame[4] = index.toByte()
        frame[5] = status.toByte()
        frame[19] = NiuBlePlayCompat.checksum(frame, 19)
        return frame
    }

    private fun runAckScenario(ack: (Int) -> ByteArray, expectSuccess: Boolean, expectConfirmed: Boolean, expectStage: String?): NiuPlayCompatResult {
        val clock = AtomicLong(0L)
        val p = provider()
        val s = session(p, clock)
        val id = submit(s, ByteArray(1_000), settings(), persistent = false)
        var chunkSeen = 0
        var ackFrame: ByteArray? = null
        drive(s, clock, { s.playCompatResultReady(id) }, 3_000L) { _, record ->
            if ((record.frame[0].toInt() and 0xFF) == 0x04) {
                chunkSeen++
                if (chunkSeen == 2) {
                    ackFrame = ack(1)
                    assertTrue(s.onNotificationForGeneration(ackFrame!!, p.connectionId))
                }
            }
            true
        }
        val result = s.awaitPlayCompatResult(id) { false }!!
        s.finishPhoto(result.success, result.businessConfirmed)
        assertNotNull(ackFrame)
        assertEquals(expectSuccess, result.success)
        assertEquals(expectConfirmed, result.businessConfirmed)
        if (expectStage != null) {
            assertTrue("stage=${result.stage}", result.stage.orEmpty().contains(expectStage))
        }
        return result
    }

    @Test fun businessAcknowledgementOnlyCountsSuccessAndExplicitErrorsStop() {
        val success = runAckScenario({ index -> niuBleEncodeLegacyChunkAck(index) }, true, true, null)
        assertEquals(1, success.ackGroups)
        val missing = runAckScenario(
            { index -> niuBleEncodeLegacyChunkAck(index, listOf(0)) },
            true,
            false,
            null,
        )
        assertEquals(0, missing.ackGroups)
        val explicitError = runAckScenario({ index -> errorAck(index, 2) }, false, false, "业务回执")
        assertEquals(0, explicitError.ackGroups)
    }
}
