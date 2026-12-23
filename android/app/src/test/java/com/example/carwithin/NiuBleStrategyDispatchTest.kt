package com.example.carwithin

import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NiuBleStrategyDispatchTest {
    private val key = "0123456789abcdef"
    private val target = 0x12
    private val peer = "AA:BB:CC:DD:EE:FF"

    private class Provider(
        override val connectionId: Long = 7L,
        override val mtu: Int = 517,
        override val protocolVersion: Int = 20,
        override val target: Int = 0x12,
        override val navigationModule: NiuWindPhotoChannel,
        @Volatile var ready: Boolean = true,
    ) : NiuBleMixedWriteProvider {
        var aborts = 0
        var wakes = 0
        override fun isReady(): Boolean = ready
        override fun beginTransfer(start: NiuBleFileEvent.TransferStart): Boolean = ready
        override fun abortTransfer(reason: String) { aborts++ }
        override fun wake() { wakes++ }
    }

    private data class Record(val at: Long, val frame: ByteArray, val mode: NiuBleWriteMode)

    private fun channel(protocol: Int, mtu: Int = 517, canBus: Boolean? = false): NiuWindPhotoChannel =
        NiuWindPhotoChannel(
            NiuLiveConnectionContext(peer, 7L, protocol),
            mtu,
            canBus,
        ) { key }

    private fun provider(protocol: Int, mtu: Int = 517, canBus: Boolean? = false): Pair<Provider, NiuWindPhotoChannel> {
        val module = channel(protocol, mtu, canBus)
        return Provider(
            mtu = mtu,
            protocolVersion = protocol,
            target = module.target,
            navigationModule = module,
        ) to module
    }

    private fun session(
        provider: Provider,
        clock: AtomicLong,
        entryTimeout: Long = 1_500L,
        exitTimeout: Long = 1_500L,
        writeTimeout: Long = 4_000L,
    ): NiuBleMixedWriteSession = NiuBleMixedWriteSession(
        provider = provider,
        writeCompletionTimeoutMillis = writeTimeout,
        clockMillis = { clock.get() },
        unixSeconds = { 1_700_000_000L },
        localHourMinute = { 9 to 41 },
        compatClockEnabled = false,
        entryReplyTimeoutMillis = entryTimeout,
        exitReplyTimeoutMillis = exitTimeout,
    )

    private fun settings(
        model: NiuPhotoModel,
        protocol: Int,
        mtu: Int = 517,
        config: NiuBleTransferConfig = niuBleDefaultTransferConfig(model, protocol),
        values: Map<NiuPhotoField, Int> = emptyMap(),
        skipSame: Boolean = model.skipSameByDefault,
    ): NiuBleSettings = NiuPhotoOptions(model, values, skipSame = skipSame)
        .applyTo(NiuBleSettings(mtu = mtu))
        .copy(transferPolicy = config)

    private fun driveTransfer(
        session: NiuBleMixedWriteSession,
        clock: AtomicLong,
        settings: NiuBleSettings,
        file: ByteArray,
        persistent: Boolean = true,
        limitMs: Long = 30_000L,
        realTime: Boolean = false,
        reencode: ((Int) -> ByteArray?)? = null,
        breakOnWriteFailure: Boolean = true,
        onWrite: (Int, NiuBleNavigationWrite, MutableList<Record>) -> Boolean = { _, _, _ -> true },
    ): Pair<NiuBleTransferResult, List<Record>> {
        val result = AtomicReference<NiuBleTransferResult?>()
        val startNanos = System.nanoTime()
        if (realTime) clock.set(0L)
        val worker = Thread {
            result.set(
                NiuBleFileTransfer.transfer(
                    file,
                    settings,
                    session,
                    persistentCompatibilitySession = persistent,
                    reencodeForCompat = reencode,
                ),
            )
        }
        worker.start()
        val records = mutableListOf<Record>()
        var idle = 0
        while (worker.isAlive && clock.get() <= limitMs) {
            if (realTime) clock.set((System.nanoTime() - startNanos) / 1_000_000L)
            val write = session.nextWrite()
            if (write == null) {
                if (realTime) {
                    Thread.sleep(1L)
                } else {
                    clock.incrementAndGet()
                    if (++idle % 200 == 0) Thread.sleep(1L)
                }
                continue
            }
            idle = 0
            records += Record(clock.get(), write.frame.copyOf(), write.mode)
            val ok = onWrite(records.size - 1, write, records)
            session.onWriteCompleted(write.mode, ok)
            if (!ok && breakOnWriteFailure) break
        }
        if (worker.isAlive) session.cancel("test timeout")
        worker.join(2_000L)
        assertFalse("transfer worker did not finish", worker.isAlive)
        val outcome = result.get()
        assertNotNull("transfer returned no result", outcome)
        return outcome!! to records
    }

    private fun legacyControlReply(
        module: NiuWindPhotoChannel,
        child: Int,
        command: Int = 0x8D,
    ): ByteArray {
        val body = ByteArray(16)
        body[0] = target.toByte()
        body[1] = child.toByte()
        val protected = module.protect(body)!!
        val frame = ByteArray(20)
        frame[0] = 0x01
        frame[1] = command.toByte()
        frame[2] = 0x00
        protected.copyInto(frame, 3)
        frame[19] = niuBleAdditiveChecksum(frame, 19)
        return frame
    }

    private fun legacyPrepareReply(module: NiuWindPhotoChannel, command: Int): ByteArray {
        val protected = module.protect(ByteArray(16))!!
        val frame = ByteArray(20)
        frame[0] = 0x01
        frame[1] = (command + 0x80).toByte()
        frame[2] = 0x00
        protected.copyInto(frame, 3)
        frame[19] = niuBleAdditiveChecksum(frame, 19)
        return frame
    }

    private fun v21ControlReply(child: Int): ByteArray {
        val frame = ByteArray(10)
        frame[0] = 0x5A
        frame[1] = 0xA5.toByte()
        frame[2] = 0
        frame[3] = 6
        frame[4] = 0x8D.toByte()
        frame[5] = target.toByte()
        frame[6] = child.toByte()
        frame[7] = 0
        frame[8] = frame.take(8).sumOf { it.toInt() and 0xFF }.toByte()
        frame[9] = 0x96.toByte()
        return frame
    }

    private fun v21ChunkAckReply(index: Int, missing: List<Int> = emptyList()): ByteArray {
        val frame = ByteArray(27)
        frame[0] = 0x5A
        frame[1] = 0xA5.toByte()
        frame[2] = 0
        frame[3] = 23
        frame[4] = 0x8D.toByte()
        frame[5] = target.toByte()
        frame[6] = 3
        frame[7] = (index ushr 24).toByte()
        frame[8] = (index ushr 16).toByte()
        frame[9] = (index ushr 8).toByte()
        frame[10] = index.toByte()
        niuBleEncodeInnerAck(index.toLong(), missing).copyInto(frame, 11)
        frame[25] = frame.take(25).sumOf { it.toInt() and 0xFF }.toByte()
        frame[26] = 0x96.toByte()
        return frame
    }

    private fun v21ControlFailure(child: Int, status: Int = 7): ByteArray {
        val frame = ByteArray(10)
        frame[0] = 0x5A
        frame[1] = 0xA5.toByte()
        frame[2] = 0
        frame[3] = 6
        frame[4] = 0xCD.toByte()
        frame[5] = target.toByte()
        frame[6] = child.toByte()
        frame[7] = status.toByte()
        frame[8] = frame.take(8).sumOf { it.toInt() and 0xFF }.toByte()
        frame[9] = 0x96.toByte()
        return frame
    }

    private fun chunkCount(file: ByteArray, protocol: Int, mtu: Int = 517): Int =
        niuBleChunkCount(file.size, niuBlePayloadBudget(mtu, protocol))

    private fun standardHandler(
        session: NiuBleMixedWriteSession,
        module: NiuWindPhotoChannel,
        protocol: Int,
        file: ByteArray,
        mtu: Int = 517,
        replyPrepare: Boolean = true,
        replyControl: Boolean = true,
        failAtWrite: ((Int, NiuBleNavigationWrite) -> Boolean)? = null,
    ): (Int, NiuBleNavigationWrite, MutableList<Record>) -> Boolean {
        return { index, write, _ ->
            val frame = write.frame
            if (failAtWrite?.invoke(index, write) == true) {
                false
            } else {
                if (protocol == 20) {
                    val command = frame[0].toInt() and 0xFF
                    if (command == 0x01 && ((frame[1].toInt() and 0xFF) == 0x22 ||
                            (frame[1].toInt() and 0xFF) == 0x21)
                    ) {
                        if (replyPrepare) {
                            val commandReply = frame[1].toInt() and 0xFF
                            assertTrue(
                                session.onNotificationForGeneration(
                                    legacyPrepareReply(module, commandReply),
                                    session.connectionId,
                                ),
                            )
                        }
                    } else if (command == 0x01 && (frame[1].toInt() and 0xFF) == 0x0D) {
                        val body = module.unprotect(frame.copyOfRange(3, 19))
                        val child = body?.get(1)?.toInt()?.and(0xFF) ?: 1
                        if (replyControl) {
                            assertTrue(
                                session.onNotificationForGeneration(
                                    legacyControlReply(module, child),
                                    session.connectionId,
                                ),
                            )
                        }
                    }
                } else if (frame.size >= 7 && (frame[0].toInt() and 0xFF) == 0x5A &&
                    (frame[1].toInt() and 0xFF) == 0xA5
                ) {
                    val subtype = frame[6].toInt() and 0xFF
                    if ((subtype == 1 || subtype == 2) && replyControl) {
                        val handled = session.onNotificationForGeneration(
                            v21ControlReply(subtype),
                            session.connectionId,
                        )
                        if (!session.autoFallbackActive()) assertTrue(handled)
                    }
                }
                true
            }
        }
    }

    private fun sendStandardTailAckAfterCallback(
        session: NiuBleMixedWriteSession,
        module: NiuWindPhotoChannel,
        protocol: Int,
        file: ByteArray,
        mtu: Int,
        onWrite: (Int, NiuBleNavigationWrite, MutableList<Record>) -> Boolean,
    ): (Int, NiuBleNavigationWrite, MutableList<Record>) -> Boolean {
        val chunks = chunkCount(file, protocol, mtu)
        return { index, write, records ->
            val ok = onWrite(index, write, records)
            val frame = write.frame
            if (protocol == 20) {
                if ((frame[0].toInt() and 0xFF) == 0x04) {
                    val chunk = ((frame[1].toInt() and 0xFF) shl 24) or
                        ((frame[2].toInt() and 0xFF) shl 16) or
                        ((frame[3].toInt() and 0xFF) shl 8) or
                        (frame[4].toInt() and 0xFF)
                    if (chunk == chunks - 1) {
                        assertTrue(
                            session.onNotificationForGeneration(
                                niuBleEncodeLegacyChunkAck(chunk),
                                session.connectionId,
                            ),
                        )
                    }
                }
            } else if (frame.size >= 7 && (frame[0].toInt() and 0xFF) == 0x5A &&
                (frame[1].toInt() and 0xFF) == 0xA5 && (frame[6].toInt() and 0xFF) == 3
            ) {
                val chunk = niuBleBeU32(frame, 7).toInt()
                if (chunk == chunks - 1) {
                    assertTrue(
                        session.onNotificationForGeneration(
                            v21ChunkAckReply(chunk),
                            session.connectionId,
                        ),
                    )
                }
            }
            ok
        }
    }

    private fun isOverlayFrame(frame: ByteArray): Boolean =
        frame.size >= 7 && (frame[0].toInt() and 0xFF) == 0x5A &&
            (frame[1].toInt() and 0xFF) == 0xA5 && (frame[4].toInt() and 0xFF) == 0x02 &&
            frame[5].toInt() and 0xFF != 0

    private fun isEntryOrOverlayField(frame: ByteArray): Boolean =
        frame.size >= 5 && (frame[0].toInt() and 0xFF) == 0x5A &&
            (frame[1].toInt() and 0xFF) == 0xA5 && (frame[4].toInt() and 0xFF) == 0x02

    private fun fieldPayload(frame: ByteArray): ByteArray =
        ByteArray(frame.size - 7) { index ->
            ((frame[5 + index].toInt() - 0x33) and 0xFF).toByte()
        }

    private fun hex(bytes: ByteArray): String =
        bytes.joinToString("") { "%02x".format(it.toInt() and 0xFF) }

    @Test fun customVehicleStrategyIsAppliedPerNegotiatedProtocolInLiveSession() {
        val (provider, _) = provider(21)
        val live = session(provider, AtomicLong())
        val base = niuBleDefaultTransferConfig(NiuPhotoModel.NXT2_CITI_2026, 21)
        val custom20Only = NiuBleCustomPreset(
            baseModel = NiuPhotoModel.NXT2_CITI_2026,
            version = 20,
            mode20 = NiuBleTransferMode.STANDARD,
        )
        val policy20Only = niuBleApplyCustomPresetStrategy(
            base, NiuPhotoModel.NXT2_CITI_2026, custom20Only, provider.protocolVersion,
        )
        assertEquals(base, policy20Only)
        live.configureTransferPolicy(NiuPhotoModel.NXT2_CITI_2026, policy20Only)
        assertEquals(NiuBleTransferStrategy.STANDARD, live.currentTransferDecision().strategy)
        assertFalse(live.currentTransferDecision().manual)
        assertEquals(21, live.protocolVersion)

        val custom21 = custom20Only.withMode(21, NiuBleTransferMode.COMPATIBLE)
        val policy21 = niuBleApplyCustomPresetStrategy(
            base, NiuPhotoModel.NXT2_CITI_2026, custom21, provider.protocolVersion,
        )
        live.configureTransferPolicy(NiuPhotoModel.NXT2_CITI_2026, policy21)
        val decision = live.currentTransferDecision()
        assertEquals(NiuBleTransferStrategy.COMPATIBLE, decision.strategy)
        assertTrue(decision.manual)
        assertEquals(21, live.protocolVersion)
    }

    @Test fun newPlusModelsUsePlay08DefaultsButOnlyPlayUsesDedicatedInit() {
        for (model in listOf(NiuPhotoModel.NX_WIND_PLUS, NiuPhotoModel.FX_WIND_PLUS)) {
            val options = NiuPhotoOptions(model)
            assertEquals(345, options[NiuPhotoField.WIDTH])
            assertEquals(255, options[NiuPhotoField.HEIGHT])
            assertEquals(50, options[NiuPhotoField.FIRST])
            assertEquals(30, options[NiuPhotoField.NEXT])
            assertEquals(3_500, options[NiuPhotoField.LIMIT])
            assertEquals(300, options[NiuPhotoField.INTERVAL])
            assertEquals(501, options[NiuPhotoField.PAYLOAD])
            assertEquals(30, options[NiuPhotoField.GROUP])
            assertFalse(options.skipSame)
            assertEquals(1_300, niuBleDefaultTransferConfig(model, 20).firstImageWaitMs)
            assertEquals(450, niuBleDefaultTransferConfig(model, 20).refreshIntervalMs)
            assertEquals(150, niuBleDefaultTransferConfig(model, 20).infoOffsetMs)
            assertEquals(240, niuBleDefaultTransferConfig(model, 20).firstChunkOffsetMs)
            assertEquals(16, niuBleDefaultTransferConfig(model, 20).chunkIntervalMs)
            assertTrue(model.showsVerificationBadge)
            assertEquals("未验证", model.listVerificationText)
        }
        assertEquals("小牛 NX 风速 Plus 2026 4.3 寸", NiuPhotoModel.NX_WIND_PLUS.title)
        assertEquals("小牛 FX 风速 Plus 2026 4.3 寸", NiuPhotoModel.FX_WIND_PLUS.title)
        assertFalse(NiuBlePlayCompat.supports(NiuPhotoModel.NX_WIND_PLUS, 20))
        assertFalse(NiuBlePlayCompat.supports(NiuPhotoModel.FX_WIND_PLUS, 20))
    }

    @Test fun plusModelsLive20AutoDispatchGenericCompatWithoutPlayInit() {
        for (model in listOf(NiuPhotoModel.NX_WIND_PLUS, NiuPhotoModel.FX_WIND_PLUS)) {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(model, 20)
            val settings = settings(model, 20, config = config)
            val file = jpeg(entropy = ByteArray(1_000) { 1 })
            val (result, records) = driveTransfer(s, clock, settings, file)
            assertTrue("${model.name}: ${result.reason}", result.success)
            assertTrue(result.compatibility)
            assertFalse(result.businessConfirmed)
            assertNull(result.lastAckThrough)
            assertFalse("missing receipts must not trigger fallback", result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
            assertEquals(0, p.aborts)
            val chunks = chunkCount(file, 20)
            assertEquals(chunks, result.chunks)
            // Generic 20 compatibility has no Play-specific initialization or overlay frames.
            assertTrue(records.all {
                (it.frame[0].toInt() and 0xFF) == 0x04 ||
                    ((it.frame[0].toInt() and 0xFF) == 0x01 &&
                        (it.frame[1].toInt() and 0xFF) == 0x0D)
            })
            val start = records.first()
            assertTrue("start=${start.at}", start.at >= 1_300L)
            assertEquals(0x01, start.frame[0].toInt() and 0xFF)
            assertEquals(0x0D, start.frame[1].toInt() and 0xFF)
            val info = records[1]
            assertEquals(start.at + 150L, info.at)
            val firstChunk = records[2]
            assertEquals(start.at + 240L, firstChunk.at)
            assertEquals(0x04, firstChunk.frame[0].toInt() and 0xFF)
            val chunkRecords = records.filter { (it.frame[0].toInt() and 0xFF) == 0x04 }
            assertEquals(chunks, chunkRecords.size)
            assertTrue(chunkRecords.zipWithNext().all { (a, b) -> b.at - a.at >= 16L })
            assertTrue(records.all { it.mode == NiuBleWriteMode.NO_RESPONSE })
            assertEquals(501, chunkRecords.first().frame.size - 8)
            assertTrue(records.none { isEntryOrOverlayField(it.frame) })
            assertNotNull(module)
        }
    }

    @Test fun plusModelsManualStandardOverridesDefaultAndLive21StaysStandard() {
        val file = jpeg(entropy = ByteArray(1_000) { 1 })
        // Manual standard on live 20.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.NX_WIND_PLUS, 20).copy(
                mode = NiuBleTransferMode.STANDARD,
            )
            val settings = settings(NiuPhotoModel.NX_WIND_PLUS, 20, config = config)
            val base = standardHandler(s, module, 20, file)
            val (result, records) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = true,
                realTime = true,
                onWrite = sendStandardTailAckAfterCallback(s, module, 20, file, 517, base),
            )
            assertTrue(result.reason ?: "success", result.success)
            assertFalse(result.compatibility)
            assertTrue(result.ackGroups >= 1)
            val chunkRecords = records.filter { (it.frame[0].toInt() and 0xFF) == 0x04 }
            assertEquals(chunkCount(file, 20), chunkRecords.size)
            assertEquals(NiuBleWriteMode.NO_RESPONSE, chunkRecords.dropLast(1).first().mode)
            assertEquals(NiuBleWriteMode.ACKNOWLEDGED, chunkRecords.last().mode)
        }
        // Live 21 on the new model resolves to standard v21 slow-path, not compatibility.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(21)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.FX_WIND_PLUS, 21)
            val settings = settings(NiuPhotoModel.FX_WIND_PLUS, 21, config = config)
            val base = standardHandler(s, module, 21, file)
            val (result, records) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = true,
                realTime = true,
                onWrite = sendStandardTailAckAfterCallback(s, module, 21, file, 517, base),
            )
            assertTrue(result.reason ?: "success", result.success)
            assertFalse(result.compatibility)
            assertTrue(result.ackGroups >= 1)
            val v21Chunks = records.filter {
                it.frame.size >= 7 && (it.frame[0].toInt() and 0xFF) == 0x5A &&
                    (it.frame[1].toInt() and 0xFF) == 0xA5 && (it.frame[6].toInt() and 0xFF) == 3
            }
            assertEquals(chunkCount(file, 21), v21Chunks.size)
            assertEquals(NiuBleWriteMode.NO_RESPONSE, v21Chunks.dropLast(1).first().mode)
            assertEquals(NiuBleWriteMode.ACKNOWLEDGED, v21Chunks.last().mode)
        }
    }

    @Test fun protocol21CompatibilityEntryOverlayFramesAndCancelCleanup() {
        val clock = AtomicLong(0L)
        val (p, _) = provider(21, canBus = false)
        val s = session(p, clock)
        val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 21).copy(
            mode = NiuBleTransferMode.COMPATIBLE,
            autoNavigationEntryExit = true,
            overlayCleanupEnabled = true,
            overlayCleanupIntervalMs = 5_000,
        )
        val settings = settings(NiuPhotoModel.WIND, 21, config = config)
        val file = jpeg(entropy = ByteArray(1_000) { 1 })
        var entryWrites = 0
        val (result, records) = driveTransfer(s, clock, settings, file, persistent = true) { _, write, _ ->
            val frame = write.frame
            if (isEntryOrOverlayField(frame) && entryWrites == 0) {
                entryWrites++
                val decoded = NiuPhotoEntryReplyReader().accept(
                    // entry start is the first 0x02 field frame; reply accepted
                    NiuPhotoEntryFrame.bigFrame(0x82, byteArrayOf(0)),
                )
                assertEquals(NiuPhotoEntryReply.Accepted, decoded)
                assertTrue(
                    s.onNotificationForGeneration(
                        NiuPhotoEntryFrame.bigFrame(0x82, byteArrayOf(0)),
                        s.connectionId,
                    ),
                )
            }
            true
        }
        assertTrue(result.reason ?: "success", result.success)
        assertTrue(result.compatibility)
        assertEquals(1, entryWrites)
        val fields = records.filter { isEntryOrOverlayField(it.frame) }
        // 1 entry + 6 overlay cleanup field frames before the first photo.
        assertTrue("fields=${fields.size}", fields.size >= 7)
        val start = records.first { record ->
            record.frame.size >= 7 && (record.frame[0].toInt() and 0xFF) == 0x5A &&
                (record.frame[4].toInt() and 0xFF) == 0x0D && (record.frame[6].toInt() and 0xFF) == 1
        }
        val startAt = start.at
        assertTrue("start=$startAt", startAt >= 1_000L)
        val overlay = fields.drop(1).take(6)
        assertEquals(6, overlay.size)
        assertEquals(startAt - 100L, overlay.first().at)
        assertTrue(overlay.all { it.at == overlay.first().at })
        assertTrue(overlay.all { it.frame[0].toInt() and 0xFF == 0x5A && it.frame[4].toInt() and 0xFF == 0x02 })
        // Verify reversible 21 field payload contains the expected hour/minute field.
        val joinedPayload = overlay.map { record ->
            ByteArray(record.frame.size - 7) { index ->
                ((record.frame[5 + index].toInt() - 0x33) and 0xFF).toByte()
            }
        }
        assertTrue(joinedPayload.any { field ->
            field.size >= 5 && (field[0].toInt() and 0xFF) == 0x10 &&
                (field[1].toInt() and 0xFF) == 0x00 && (field[2].toInt() and 0xFF) == 0x28 &&
                (field[3].toInt() and 0xFF) == 9 && (field[4].toInt() and 0xFF) == 41
        })
        val info = records.first { record ->
            record.frame.size >= 7 && (record.frame[0].toInt() and 0xFF) == 0x5A &&
                (record.frame[4].toInt() and 0xFF) == 0x0D && (record.frame[6].toInt() and 0xFF) == 2
        }
        assertEquals(startAt + 160L, info.at)
        val chunks = records.filter { record ->
            record.frame.size >= 7 && (record.frame[0].toInt() and 0xFF) == 0x5A &&
                (record.frame[4].toInt() and 0xFF) == 0x0D && (record.frame[6].toInt() and 0xFF) == 3
        }
        assertEquals(chunkCount(file, 21), chunks.size)
        assertEquals(startAt + 260L, chunks.first().at)
        assertTrue(chunks.zipWithNext().all { (a, b) -> b.at - a.at >= 18L })
        assertEquals(NiuBleWriteMode.ACKNOWLEDGED, records.first().mode)
        assertTrue(records.drop(1).all { it.mode == NiuBleWriteMode.NO_RESPONSE })
        assertFalse(result.businessConfirmed)

        // Persistent timeline emits the periodic overlay cleanup after 5000 ms.
        clock.set(startAt + 4_900L)
        val periodic = mutableListOf<Record>()
        repeat(6) {
            val write = s.nextWrite() ?: error("missing periodic overlay frame")
            periodic += Record(clock.get(), write.frame.copyOf(), write.mode)
            s.onWriteCompleted(write.mode, true)
        }
        assertEquals(6, periodic.size)
        assertTrue(periodic.all { it.at == startAt + 4_900L && isEntryOrOverlayField(it.frame) })
        // Cancel clears all timers/queued overlay work; no further writes occur.
        s.cancel("用户停止")
        clock.set(20_000L)
        assertNull(s.nextWrite())
        assertFalse(s.playCompatHasPendingWork())
    }

    @Test fun protocol21EntryUnknownBusRejectsAndTimeoutFallbacksNeverSendOverlay() {
        val file = jpeg(entropy = ByteArray(500) { 1 })
        // Unknown bus: no entry write, manual hint, compatibility photo still sent.
        run {
            val clock = AtomicLong(0L)
            val (p, _) = provider(21, canBus = null)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 21).copy(
                mode = NiuBleTransferMode.COMPATIBLE,
                autoNavigationEntryExit = true,
                overlayCleanupEnabled = true,
            )
            val settings = settings(NiuPhotoModel.WIND, 21, config = config)
            val (result, records) = driveTransfer(s, clock, settings, file)
            assertTrue(result.reason ?: "success", result.success)
            assertTrue(s.navigationEntryHint!!.contains("总线"))
            assertTrue(records.none { isEntryOrOverlayField(it.frame) })
        }
        // Explicit rejection stops before any image frame.
        run {
            val clock = AtomicLong(0L)
            val (p, _) = provider(21, canBus = false)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 21).copy(
                mode = NiuBleTransferMode.COMPATIBLE,
                autoNavigationEntryExit = true,
            )
            val settings = settings(NiuPhotoModel.WIND, 21, config = config)
            var sentReject = false
            val (result, records) = driveTransfer(s, clock, settings, file, persistent = true) { _, write, _ ->
                if (!sentReject && isEntryOrOverlayField(write.frame)) {
                    sentReject = true
                    assertFalse(
                        s.onNotificationForGeneration(
                            NiuPhotoEntryFrame.bigFrame(0x82, byteArrayOf(3)),
                            s.connectionId,
                        ),
                    )
                }
                true
            }
            assertFalse(result.success)
            assertTrue(sentReject)
            assertTrue(records.size <= 2)
            assertTrue(p.aborts >= 1)
        }
        // Write success without reply falls back to manual after 1500 ms; no overlay cleanup.
        run {
            val clock = AtomicLong(0L)
            val (p, _) = provider(21, canBus = false)
            val s = session(p, clock, entryTimeout = 150L)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 21).copy(
                mode = NiuBleTransferMode.COMPATIBLE,
                autoNavigationEntryExit = true,
                overlayCleanupEnabled = true,
            )
            val settings = settings(NiuPhotoModel.WIND, 21, config = config)
            val (result, records) = driveTransfer(s, clock, settings, file, realTime = true)
            assertTrue(result.reason ?: "success", result.success)
            assertTrue(s.navigationEntryHint!!.contains("手动"))
            val start = records.first {
                it.frame.size >= 7 && (it.frame[0].toInt() and 0xFF) == 0x5A &&
                    (it.frame[4].toInt() and 0xFF) == 0x0D && (it.frame[6].toInt() and 0xFF) == 1
            }
            assertTrue("entry timeout must delay photo until fallback", start.at >= 150L)
            assertEquals(1, records.count { isEntryOrOverlayField(it.frame) })
        }
    }

    @Test fun protocol21CompatibilityPayloadShrinkBusinessAckAndExplicitRejection() {
        val file = jpeg(entropy = ByteArray(1_000) { 1 })
        for (mtu in listOf(517, 247)) {
            val clock = AtomicLong(0L)
            val (p, _) = provider(21, mtu = mtu)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 21).copy(
                mode = NiuBleTransferMode.COMPATIBLE,
                firstImageWaitMs = 0,
                infoOffsetMs = 10,
                firstChunkOffsetMs = 20,
                chunkIntervalMs = 1,
            )
            val settings = settings(NiuPhotoModel.WIND, 21, mtu = mtu, config = config)
            val expectedPayload = if (mtu == 517) 494 else 229
            val chunks = chunkCount(file, 21, mtu)
            val (result, records) = driveTransfer(s, clock, settings, file, persistent = false) { _, write, _ ->
                val frame = write.frame
                if (frame.size >= 7 && (frame[0].toInt() and 0xFF) == 0x5A &&
                    (frame[1].toInt() and 0xFF) == 0xA5 && (frame[4].toInt() and 0xFF) == 0x0D &&
                    (frame[6].toInt() and 0xFF) == 3
                ) {
                    val index = niuBleBeU32(frame, 7).toInt()
                    if (index == chunks - 1) {
                        assertTrue(s.onNotificationForGeneration(v21ChunkAckReply(index), s.connectionId))
                    }
                }
                true
            }
            assertTrue(result.reason ?: "success", result.success)
            assertTrue(result.businessConfirmed)
            assertEquals(chunks - 1, result.lastAckThrough)
            val chunkRecords = records.filter {
                it.frame.size >= 7 && (it.frame[0].toInt() and 0xFF) == 0x5A &&
                    (it.frame[1].toInt() and 0xFF) == 0xA5 && (it.frame[4].toInt() and 0xFF) == 0x0D &&
                    (it.frame[6].toInt() and 0xFF) == 3
            }
            assertEquals(chunks, chunkRecords.size)
            assertTrue(chunkRecords.all { (it.frame.size - 15) <= expectedPayload })
            assertTrue(chunkRecords.all { it.frame.size <= mtu - 3 })
            assertTrue(records.all { it.mode == NiuBleWriteMode.NO_RESPONSE })
            assertTrue(records.none { isEntryOrOverlayField(it.frame) })
        }
        // Explicit CD rejection at start stops immediately.
        run {
            val clock = AtomicLong(0L)
            val (p, _) = provider(21)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 21).copy(
                mode = NiuBleTransferMode.COMPATIBLE,
                firstImageWaitMs = 0,
            )
            val settings = settings(NiuPhotoModel.WIND, 21, config = config)
            var rejected = false
            val (result, _) = driveTransfer(s, clock, settings, file, persistent = false) { _, write, _ ->
                val frame = write.frame
                if (!rejected && frame.size >= 7 && (frame[0].toInt() and 0xFF) == 0x5A &&
                    (frame[4].toInt() and 0xFF) == 0x0D && (frame[6].toInt() and 0xFF) == 1
                ) {
                    rejected = true
                    assertTrue(s.onNotificationForGeneration(v21ControlFailure(1), s.connectionId))
                }
                true
            }
            assertTrue(rejected)
            assertFalse(result.success)
            assertTrue(result.failureStage.orEmpty().contains("开始传输"))
            assertTrue(p.aborts >= 1)
        }
    }

    @Test fun generic20CompatibilityLimitRejectionWriteFailureAndConfirmedAck() {
        val small = jpeg(entropy = ByteArray(500) { 1 })
        val tooLarge = jpeg(entropy = ByteArray(4_000) { 1 })
        // Config limit 3500 rejects larger image in the real compat path.
        run {
            val clock = AtomicLong(0L)
            val (p, _) = provider(20)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(
                mode = NiuBleTransferMode.COMPATIBLE,
            )
            val settings = settings(NiuPhotoModel.WIND, 20, config = config)
            val result = NiuBleFileTransfer.transfer(tooLarge, settings, s, persistentCompatibilitySession = false)
            assertFalse(result.success)
            assertTrue(result.reason.orEmpty().contains("兼容 JPEG 上限"))
            assertTrue(p.aborts == 0)
        }
        // Editable 4096 limit allows a 4000-byte image.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(
                mode = NiuBleTransferMode.COMPATIBLE,
                compatImageLimitBytes = 4_096,
                firstImageWaitMs = 0,
            )
            val settings = settings(NiuPhotoModel.WIND, 20, config = config)
            val (result, records) = driveTransfer(s, clock, settings, tooLarge, persistent = false)
            assertTrue(result.reason ?: "success", result.success)
            assertTrue(records.first().frame.size == 20)
        }
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(
                mode = NiuBleTransferMode.COMPATIBLE,
                firstImageWaitMs = 0,
            )
            val settings = settings(NiuPhotoModel.WIND, 20, config = config)
            var rejected = false
            val (result, _) = driveTransfer(s, clock, settings, small, persistent = false) { _, write, _ ->
                if (!rejected && (write.frame[1].toInt() and 0xFF) == 0x0D) {
                    val body = module.unprotect(write.frame.copyOfRange(3, 19))!!
                    val child = body[1].toInt() and 0xFF
                    rejected = true
                    assertTrue(
                        s.onNotificationForGeneration(
                            legacyControlReply(module, child, command = 0xCD),
                            s.connectionId,
                        ),
                    )
                }
                true
            }
            assertTrue(rejected)
            assertFalse(result.success)
            assertTrue(result.failureStage.orEmpty().contains("开始传输"))
            assertTrue(p.aborts >= 1)
        }
        // System write failure on a chunk stops and never becomes confirmed.
        run {
            val clock = AtomicLong(0L)
            val (p, _) = provider(20)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(
                mode = NiuBleTransferMode.COMPATIBLE,
                firstImageWaitMs = 0,
            )
            val settings = settings(NiuPhotoModel.WIND, 20, config = config)
            var failed = false
            val (result, _) = driveTransfer(s, clock, settings, small, persistent = true) { _, write, _ ->
                if (!failed && (write.frame[0].toInt() and 0xFF) == 0x04) {
                    failed = true
                    false
                } else true
            }
            assertTrue(failed)
            assertFalse(result.success)
            assertFalse(result.businessConfirmed)
            assertTrue(p.aborts >= 1)
            assertFalse(s.playCompatHasPendingWork())
        }
        // Valid legacy chunk ACK confirms; missing list does not confirm but continues.
        run {
            val clock = AtomicLong(0L)
            val (p, _) = provider(20)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(
                mode = NiuBleTransferMode.COMPATIBLE,
                firstImageWaitMs = 0,
            )
            val settings = settings(NiuPhotoModel.WIND, 20, config = config)
            val chunks = chunkCount(small, 20)
            var sent = false
            val (result, _) = driveTransfer(s, clock, settings, small, persistent = false) { _, write, _ ->
                if (!sent && (write.frame[0].toInt() and 0xFF) == 0x04) {
                    val index = niuBleBeU32(write.frame, 1).toInt()
                    if (index == chunks - 1) {
                        sent = true
                        assertTrue(
                            s.onNotificationForGeneration(
                                niuBleEncodeLegacyChunkAck(index),
                                s.connectionId,
                            ),
                        )
                    }
                }
                true
            }
            assertTrue(result.success)
            assertTrue(result.businessConfirmed)
            assertEquals(chunks - 1, result.lastAckThrough)
        }
    }

    @Test fun autoFallbackSwitchesOnceAfterTailReceiptTimeoutAndReencodesForSmallerLimit() {
        val largeFile = jpeg(entropy = ByteArray(4_000) { 1 })
        val reencoded = jpeg(entropy = ByteArray(500) { 1 })
        val clock = AtomicLong(0L)
        val (p, module) = provider(20)
        val s = session(p, clock)
        val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(
            autoFallbackOnAckTimeout = true,
            receiptTimeoutMs = 200,
            firstImageWaitMs = 0,
            infoOffsetMs = 0,
            firstChunkOffsetMs = 1,
            chunkIntervalMs = 1,
            refreshIntervalMs = 100,
        )
        val settings = settings(
            NiuPhotoModel.WIND,
            20,
            config = config,
            values = mapOf(NiuPhotoField.LIMIT to 9_216),
        )
        val base = standardHandler(s, module, 20, largeFile)
        var reencodeLimit = -1
        val (result, records) = driveTransfer(
            s,
            clock,
            settings,
            largeFile,
            persistent = true,
            realTime = true,
            reencode = { limit ->
                reencodeLimit = limit
                reencoded
            },
            onWrite = base,
        )
        assertTrue("reason=${result.reason}", result.success)
        assertTrue(result.autoSwitched)
        assertTrue(result.compatibility)
        assertTrue(result.autoSwitchReason.orEmpty().contains("业务回执超时"))
        assertEquals(3_500, reencodeLimit)
        assertEquals(1, s.autoSwitchCount())
        assertTrue(p.aborts == 0)
        assertTrue(result.bytes == reencoded.size)
        assertFalse(result.businessConfirmed)
        val standardChunkCount = chunkCount(largeFile, 20)
        val compatChunkCount = chunkCount(reencoded, 20)
        val legacyChunks = records.filter { (it.frame[0].toInt() and 0xFF) == 0x04 }
        assertEquals(standardChunkCount + compatChunkCount, legacyChunks.size)
        // Standard mode was not pre-compressed to 3500; the fallback compat job sends the re-encoded image.
        val controlFrames = records.filter {
            it.frame.size == 20 && (it.frame[0].toInt() and 0xFF) == 0x01 &&
                (it.frame[1].toInt() and 0xFF) == 0x0D
        }
        val compatStart = controlFrames[2]
        val compatStartIndex = records.indexOfFirst { it === compatStart }
        assertTrue(compatStart.at >= legacyChunks.first().at)
        assertEquals(standardChunkCount, records.take(compatStartIndex).count { it.frame[0].toInt() and 0xFF == 0x04 })
        assertTrue(records.drop(compatStartIndex).any { it.frame[0].toInt() and 0xFF == 0x04 })
        // A second transfer in the same start stays compatible and never switches again.
        clock.set(clock.get() + 10_000L)
        val (second, secondRecords) = driveTransfer(
            s,
            clock,
            settings,
            reencoded,
            persistent = true,
        )
        assertTrue(second.reason ?: "success", second.success)
        assertTrue(second.compatibility)
        assertFalse(second.autoSwitched)
        assertEquals(1, s.autoSwitchCount())
        assertTrue(secondRecords.isNotEmpty())
    }

    @Test fun autoFallbackNegativeCasesNeverSwitchOrSendCompat() {
        val file = jpeg(entropy = ByteArray(1_000) { 1 })
        fun baseConfig() = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(
            autoFallbackOnAckTimeout = true,
            receiptTimeoutMs = 200,
            firstImageWaitMs = 0,
            infoOffsetMs = 0,
            firstChunkOffsetMs = 1,
            chunkIntervalMs = 1,
        )
        // 1. Preparation child-3 timeout must not be treated as an image business timeout.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock, writeTimeout = 300L)
            val settings = settings(NiuPhotoModel.WIND, 20, config = baseConfig())
            val handler = standardHandler(s, module, 20, file, replyPrepare = false, replyControl = false)
            val (result, records) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = true,
                realTime = true,
                onWrite = handler,
            )
            assertFalse(result.success)
            assertFalse(result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
            assertTrue(p.aborts >= 1)
            assertTrue(result.autoSwitchSkipReason != null)
            // No compat start frame after failure.
            assertTrue(records.none { it.frame.size == 20 && (it.frame[0].toInt() and 0xFF) == 0x01 &&
                (it.frame[1].toInt() and 0xFF) == 0x0D && it.at >= 1_300L })
        }
        // 2. Malformed/mismatched image control reply must not switch.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock, writeTimeout = 300L)
            val settings = settings(NiuPhotoModel.WIND, 20, config = baseConfig())
            val base = standardHandler(s, module, 20, file, replyPrepare = true, replyControl = false)
            var malformed = false
            val (result, _) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = true,
                realTime = true,
            ) { index, write, records ->
                val frame = write.frame
                if (!malformed && frame.size == 20 && (frame[0].toInt() and 0xFF) == 0x01 &&
                    (frame[1].toInt() and 0xFF) == 0x0D
                ) {
                    malformed = true
                    val body = module.unprotect(frame.copyOfRange(3, 19))!!
                    val child = body[1].toInt() and 0xFF
                    val bad = legacyControlReply(module, child).also { it[19] = (it[19] + 1).toByte() }
                    assertFalse(s.onNotificationForGeneration(bad, s.connectionId))
                }
                base(index, write, records)
            }
            assertTrue(malformed)
            assertFalse(result.success)
            assertFalse(result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
            assertTrue(result.autoSwitchSkipReason != null)
        }
        // 3. Explicit rejection must not switch.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock)
            val settings = settings(NiuPhotoModel.WIND, 20, config = baseConfig())
            var rejected = false
            val base = standardHandler(s, module, 20, file, replyPrepare = true, replyControl = false)
            val (result, _) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = true,
                realTime = true,
            ) { index, write, records ->
                val frame = write.frame
                if (!rejected && frame.size == 20 && (frame[0].toInt() and 0xFF) == 0x01 &&
                    (frame[1].toInt() and 0xFF) == 0x0D
                ) {
                    val body = module.unprotect(frame.copyOfRange(3, 19))!!
                    val child = body[1].toInt() and 0xFF
                    rejected = true
                    assertFalse(
                        s.onNotificationForGeneration(
                            legacyControlReply(module, child, command = 0xCD),
                            s.connectionId,
                        ),
                    )
                }
                base(index, write, records)
            }
            assertTrue(rejected)
            assertFalse(result.success)
            assertFalse(result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
            assertTrue(result.autoSwitchSkipReason != null)
        }
        // 4. System write failure must not switch.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock)
            val settings = settings(NiuPhotoModel.WIND, 20, config = baseConfig())
            val base = standardHandler(s, module, 20, file) { _, write ->
                val frame = write.frame
                frame[0].toInt() and 0xFF == 0x04 &&
                    niuBleBeU32(frame, 1).toInt() == chunkCount(file, 20) - 1
            }
            val (result, _) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = true,
                realTime = true,
                onWrite = base,
            )
            assertFalse(result.success)
            assertFalse(result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
        }
        // 5. Single test (persistent=false) must not switch.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock)
            val settings = settings(NiuPhotoModel.WIND, 20, config = baseConfig())
            val base = standardHandler(s, module, 20, file)
            val (result, _) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = false,
                realTime = true,
                onWrite = base,
            )
            assertFalse(result.success)
            assertFalse(result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
            assertTrue(result.autoSwitchSkipReason.orEmpty().contains("单张"))
        }
        // 6. Manual standard mode never auto-switches even if the experimental flag is on.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock)
            val config = baseConfig().copy(mode = NiuBleTransferMode.STANDARD)
            val settings = settings(NiuPhotoModel.WIND, 20, config = config)
            val base = standardHandler(s, module, 20, file)
            val (result, _) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = true,
                realTime = true,
                onWrite = base,
            )
            assertFalse(result.success)
            assertFalse(result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
            assertTrue(result.autoSwitchSkipReason.orEmpty().contains("自动模式"))
        }
        // 7. Connection loss during receipt wait prevents switching.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock)
            val settings = settings(NiuPhotoModel.WIND, 20, config = baseConfig())
            val chunks = chunkCount(file, 20)
            val base = standardHandler(s, module, 20, file)
            var dropped = false
            val (result, _) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = true,
                realTime = true,
            ) { index, write, records ->
                val ok = base(index, write, records)
                val frame = write.frame
                if (!dropped && frame[0].toInt() and 0xFF == 0x04 &&
                    niuBleBeU32(frame, 1).toInt() == chunks - 1
                ) {
                    dropped = true
                    p.ready = false
                }
                ok
            }
            assertTrue(dropped)
            assertFalse(result.success)
            assertFalse(result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
            assertTrue(result.autoSwitchSkipReason != null)
        }
    }

    @Test fun autoFallbackDoesNotFireOnRetransmitTimeoutOrMalformedTail() {
        val file = jpeg(entropy = ByteArray(1_000) { 1 })
        // Missing chunk requests a targeted retry; the retry reply timeout must not trigger fallback.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(
                autoFallbackOnAckTimeout = true,
                receiptTimeoutMs = 200,
                firstImageWaitMs = 0,
            )
            val settings = settings(NiuPhotoModel.WIND, 20, config = config)
            val chunks = chunkCount(file, 20)
            val base = standardHandler(s, module, 20, file)
            var retried = false
            val (result, _) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = true,
                realTime = true,
            ) { index, write, records ->
                val ok = base(index, write, records)
                val frame = write.frame
                if (!retried && frame[0].toInt() and 0xFF == 0x04 &&
                    niuBleBeU32(frame, 1).toInt() == chunks - 1
                ) {
                    retried = true
                    assertTrue(
                        s.onNotificationForGeneration(
                            niuBleEncodeLegacyChunkAck(chunks - 1, listOf(0)),
                            s.connectionId,
                        ),
                    )
                }
                ok
            }
            assertTrue(retried)
            assertFalse(result.success)
            assertFalse(result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
        }
        // Malformed tail ACK must not be downgraded as a receipt timeout.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(
                autoFallbackOnAckTimeout = true,
                receiptTimeoutMs = 200,
                firstImageWaitMs = 0,
            )
            val settings = settings(NiuPhotoModel.WIND, 20, config = config)
            val chunks = chunkCount(file, 20)
            val base = standardHandler(s, module, 20, file)
            var malformed = false
            val (result, _) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = true,
                realTime = true,
            ) { index, write, records ->
                val ok = base(index, write, records)
                val frame = write.frame
                if (!malformed && frame[0].toInt() and 0xFF == 0x04 &&
                    niuBleBeU32(frame, 1).toInt() == chunks - 1
                ) {
                    malformed = true
                    assertFalse(
                        s.onNotificationForGeneration(
                            niuBleEncodeLegacyChunkAck(chunks - 1).copyOf(19),
                            s.connectionId,
                        ),
                    )
                }
                ok
            }
            assertTrue(malformed)
            assertFalse(result.success)
            assertFalse(result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
        }
    }

    @Test fun protocol21EntryExitUsesBusFieldsAndOnlyConfirmedEntryAllowsExit() {
        val file = jpeg(entropy = ByteArray(500) { 1 })
        // CAN bus: entry field 0100830000000c; confirmed entry then normal stop sends 05000b0000000e.
        run {
            val clock = AtomicLong(0L)
            val (p, _) = provider(21, canBus = true)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 21).copy(
                mode = NiuBleTransferMode.COMPATIBLE,
                autoNavigationEntryExit = true,
                firstImageWaitMs = 0,
            )
            val settings = settings(NiuPhotoModel.WIND, 21, config = config)
            var entryField = ""
            val (result, _) = driveTransfer(s, clock, settings, file, persistent = true) { _, write, _ ->
                if (isEntryOrOverlayField(write.frame)) {
                    entryField = hex(fieldPayload(write.frame))
                    assertTrue(
                        s.onNotificationForGeneration(
                            NiuPhotoEntryFrame.bigFrame(0x82, byteArrayOf(0)),
                            s.connectionId,
                        ),
                    )
                }
                true
            }
            assertTrue(result.reason ?: "success", result.success)
            assertEquals("0100830000000c", entryField)
            s.cancelForNormalExit("用户停止")
            val exit = s.nextWrite() ?: error("missing navigation exit frame")
            assertEquals(NiuBleWriteMode.ACKNOWLEDGED, exit.mode)
            assertEquals("05000b0000000e", hex(fieldPayload(exit.frame)))
            assertTrue(
                s.onNotificationForGeneration(
                    NiuPhotoEntryFrame.bigFrame(0x82, byteArrayOf(0)),
                    s.connectionId,
                ),
            )
            s.onWriteCompleted(exit.mode, true)
            assertFalse(s.ready)
            assertNull(s.nextWrite())
        }
        // Unknown bus never confirms entry, so a normal stop must not send an exit field write.
        run {
            val clock = AtomicLong(0L)
            val (p, _) = provider(21, canBus = null)
            val s = session(p, clock)
            val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 21).copy(
                mode = NiuBleTransferMode.COMPATIBLE,
                autoNavigationEntryExit = true,
                firstImageWaitMs = 0,
            )
            val settings = settings(NiuPhotoModel.WIND, 21, config = config)
            val (result, _) = driveTransfer(s, clock, settings, file, persistent = true)
            assertTrue(result.reason ?: "success", result.success)
            s.cancelForNormalExit("用户停止")
            assertNull(s.nextWrite())
            assertFalse(s.ready)
        }
    }

    @Test fun autoFallbackAlsoSwitchesOnceAfterImageStartReceiptTimeout() {
        val file = jpeg(entropy = ByteArray(500) { 1 })
        val clock = AtomicLong(0L)
        val (p, module) = provider(20)
        val s = session(p, clock, writeTimeout = 300L)
        val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 20).copy(
            autoFallbackOnAckTimeout = true,
            receiptTimeoutMs = 200,
            firstImageWaitMs = 0,
            infoOffsetMs = 0,
            firstChunkOffsetMs = 1,
            chunkIntervalMs = 1,
        )
        val settings = settings(NiuPhotoModel.WIND, 20, config = config)
        val base = standardHandler(s, module, 20, file, replyPrepare = true, replyControl = false)
        val (result, records) = driveTransfer(
            s,
            clock,
            settings,
            file,
            persistent = true,
            realTime = true,
            onWrite = base,
        )
        assertTrue("reason=${result.reason}", result.success)
        assertTrue(result.autoSwitched)
        assertTrue(result.compatibility)
        assertTrue(result.autoSwitchReason.orEmpty().contains("开始传输"))
        assertEquals(1, s.autoSwitchCount())
        assertTrue(records.drop(2).any { (it.frame[0].toInt() and 0xFF) == 0x04 })
    }

    @Test fun protocol21AutoFallbackSwitchesOnceAndMalformedTailDoesNotSwitch() {
        val file = jpeg(entropy = ByteArray(1_000) { 1 })
        fun config() = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 21).copy(
            autoFallbackOnAckTimeout = true,
            receiptTimeoutMs = 200,
            firstImageWaitMs = 0,
            infoOffsetMs = 0,
            firstChunkOffsetMs = 1,
            chunkIntervalMs = 1,
            refreshIntervalMs = 100,
        )
        // Positive: v21 standard tail receipt timeout switches once to 21 compatibility.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(21)
            val s = session(p, clock)
            val settings = settings(NiuPhotoModel.WIND, 21, config = config())
            val base = standardHandler(s, module, 21, file)
            val (result, records) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = true,
                realTime = true,
                onWrite = base,
            )
            assertTrue("reason=${result.reason}", result.success)
            assertTrue(result.autoSwitched)
            assertTrue(result.compatibility)
            assertEquals(1, s.autoSwitchCount())
            assertTrue(records.any { it.frame.size >= 7 && (it.frame[0].toInt() and 0xFF) == 0x5A &&
                (it.frame[4].toInt() and 0xFF) == 0x0D && (it.frame[6].toInt() and 0xFF) == 3 })
            assertTrue(records.none { isEntryOrOverlayField(it.frame) })
        }
        // Negative: malformed v21 tail ACK is never treated as a clean receipt timeout.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(21)
            val s = session(p, clock)
            val settings = settings(NiuPhotoModel.WIND, 21, config = config())
            val chunks = chunkCount(file, 21)
            val base = standardHandler(s, module, 21, file)
            var malformed = false
            val (result, _) = driveTransfer(
                s,
                clock,
                settings,
                file,
                persistent = true,
                realTime = true,
            ) { index, write, records ->
                val ok = base(index, write, records)
                val frame = write.frame
                if (!malformed && frame.size >= 7 && (frame[0].toInt() and 0xFF) == 0x5A &&
                    (frame[4].toInt() and 0xFF) == 0x0D && (frame[6].toInt() and 0xFF) == 3 &&
                    niuBleBeU32(frame, 7).toInt() == chunks - 1
                ) {
                    malformed = true
                    val valid = v21ChunkAckReply(chunks - 1)
                    assertFalse(
                        s.onNotificationForGeneration(
                            valid.copyOf(valid.size - 1),
                            s.connectionId,
                        ),
                    )
                }
                ok
            }
            assertTrue(malformed)
            assertFalse(result.success)
            assertFalse(result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
            assertTrue(result.autoSwitchSkipReason != null)
        }
    }

    @Test fun compatibilityRefreshNeverSpeedsUpExistingSlowerUserInterval() {
        val file = jpeg(entropy = ByteArray(500) { 1 })
        val clock = AtomicLong(0L)
        val (p, _) = provider(21)
        val s = session(p, clock)
        val config = niuBleDefaultTransferConfig(NiuPhotoModel.WIND, 21).copy(
            mode = NiuBleTransferMode.COMPATIBLE,
            firstImageWaitMs = 0,
            infoOffsetMs = 0,
            firstChunkOffsetMs = 1,
            chunkIntervalMs = 1,
            refreshIntervalMs = 100,
        )
        val settings = settings(
            NiuPhotoModel.WIND,
            21,
            config = config,
            values = mapOf(NiuPhotoField.INTERVAL to 2_000),
        )
        val (first, firstRecords) = driveTransfer(s, clock, settings, file, persistent = true)
        assertTrue(first.reason ?: "success", first.success)
        val firstStart = firstRecords.first {
            it.frame.size >= 7 && (it.frame[0].toInt() and 0xFF) == 0x5A &&
                (it.frame[4].toInt() and 0xFF) == 0x0D && (it.frame[6].toInt() and 0xFF) == 1
        }.at
        val (second, secondRecords) = driveTransfer(s, clock, settings, file, persistent = true)
        assertTrue(second.reason ?: "success", second.success)
        val secondStart = secondRecords.first {
            it.frame.size >= 7 && (it.frame[0].toInt() and 0xFF) == 0x5A &&
                (it.frame[4].toInt() and 0xFF) == 0x0D && (it.frame[6].toInt() and 0xFF) == 1
        }.at
        assertTrue("first=$firstStart second=$secondStart", secondStart - firstStart >= 2_000L)
    }

    @Test fun compatibleFirstSwitchesOnceToStandardAfterReliableWriteFailure() {
        val file = jpeg(entropy = ByteArray(1_000) { 1 })
        val clock = AtomicLong(0L)
        val (p, module) = provider(20)
        val s = session(p, clock)
        val model = NiuPhotoModel.NX_WIND_PLUS
        val config = niuBleDefaultTransferConfig(model, 20)
        val settings = settings(model, 20, config = config)
        val standardBase = standardHandler(s, module, 20, file)
        val standardAcking = sendStandardTailAckAfterCallback(s, module, 20, file, 517, standardBase)
        var failedCompat = false
        val (result, records) = driveTransfer(
            s,
            clock,
            settings,
            file,
            persistent = true,
            realTime = true,
            breakOnWriteFailure = false,
        ) { index, write, records ->
            if (!failedCompat && write.mode == NiuBleWriteMode.NO_RESPONSE) {
                failedCompat = true
                false
            } else {
                standardAcking(index, write, records)
            }
        }
        assertTrue(failedCompat)
        assertTrue(
            "reason=${result.reason} switched=${result.autoSwitched} skip=${result.autoSwitchSkipReason} " +
                "count=${s.autoSwitchCount()} aborts=${p.aborts}",
            result.success,
        )
        assertTrue(result.autoSwitched)
        assertEquals(NiuBleTransferStrategy.STANDARD, result.autoSwitchStrategy)
        assertFalse(result.compatibility)
        assertEquals(1, s.autoSwitchCount())
        assertEquals(NiuBleTransferStrategy.STANDARD, s.autoSwitchedStrategy())
        assertEquals(0, p.aborts)
        assertTrue(records.any { it.mode == NiuBleWriteMode.NO_RESPONSE })

        // Later frames in the same continuous start stay on standard and never switch again.
        val (second, secondRecords) = driveTransfer(
            s,
            clock,
            settings,
            file,
            persistent = true,
            realTime = true,
            onWrite = standardAcking,
        )
        assertTrue("second=${second.reason}", second.success)
        assertFalse(second.compatibility)
        assertFalse(second.autoSwitched)
        assertEquals(1, s.autoSwitchCount())
        assertEquals(NiuBleTransferStrategy.STANDARD, s.autoSwitchedStrategy())
        assertTrue(secondRecords.any { it.mode == NiuBleWriteMode.ACKNOWLEDGED })
    }

    @Test fun compatibleFirstExplicitRejectionSwitchesToStandardButSingleAndDisconnectDoNot() {
        val file = jpeg(entropy = ByteArray(1_000) { 1 })
        // Explicit dashboard rejection during a real continuous compatibility send is reliable.
        run {
            val clock = AtomicLong(0L)
            val (p, module) = provider(20)
            val s = session(p, clock)
            val model = NiuPhotoModel.FX_WIND_PLUS
            val settings = settings(model, 20, config = niuBleDefaultTransferConfig(model, 20))
            val standardBase = standardHandler(s, module, 20, file)
            val standardAcking = sendStandardTailAckAfterCallback(s, module, 20, file, 517, standardBase)
            var rejected = false
            val (result, _) = driveTransfer(
                s, clock, settings, file, persistent = true, realTime = true,
            ) { index, write, records ->
                if (!rejected && write.mode == NiuBleWriteMode.NO_RESPONSE) {
                    rejected = true
                    s.onNotificationForGeneration(
                        legacyControlReply(module, 1, command = 0xCD),
                        s.connectionId,
                    )
                    true
                } else {
                    standardAcking(index, write, records)
                }
            }
            assertTrue(rejected)
            assertTrue("reason=${result.reason}", result.success)
            assertTrue(result.autoSwitched)
            assertEquals(NiuBleTransferStrategy.STANDARD, result.autoSwitchStrategy)
            assertEquals(1, s.autoSwitchCount())
            assertEquals(0, p.aborts)
        }
        // Single-image tests never auto-fallback even on the same write failure.
        run {
            val clock = AtomicLong(0L)
            val (p, _) = provider(20)
            val s = session(p, clock)
            val model = NiuPhotoModel.NX_WIND_PLUS
            val settings = settings(model, 20, config = niuBleDefaultTransferConfig(model, 20))
            var failed = false
            val (result, _) = driveTransfer(
                s, clock, settings, file, persistent = false, realTime = true,
                breakOnWriteFailure = false,
            ) { _, write, _ ->
                if (!failed && write.mode == NiuBleWriteMode.NO_RESPONSE) {
                    failed = true
                    false
                } else true
            }
            assertTrue(failed)
            assertFalse(result.success)
            assertFalse(result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
            assertTrue(result.autoSwitchSkipReason.orEmpty().contains("单张"))
        }
        // A disconnected/unauthorized provider must not switch or save a fallback.
        run {
            val clock = AtomicLong(0L)
            val (p, _) = provider(20)
            val s = session(p, clock)
            val model = NiuPhotoModel.NX_WIND_PLUS
            val settings = settings(model, 20, config = niuBleDefaultTransferConfig(model, 20))
            var failed = false
            val (result, _) = driveTransfer(
                s, clock, settings, file, persistent = true, realTime = true,
                breakOnWriteFailure = false,
            ) { _, write, _ ->
                if (!failed && write.mode == NiuBleWriteMode.NO_RESPONSE) {
                    failed = true
                    p.ready = false
                    false
                } else true
            }
            assertTrue(failed)
            assertFalse(result.success)
            assertFalse(result.autoSwitched)
            assertEquals(0, s.autoSwitchCount())
            assertTrue(p.aborts >= 1)
        }
    }

    @Test fun keepAliveTrackerUsesActualRuntimeClockAndLatestFrameRequirement() {
        var now = 1_000L
        val tracker = NiuBleKeepAliveTracker { now }
        tracker.reset()
        assertFalse(tracker.shouldRepeat(true, true, true, 2_000))
        now = 2_999L
        assertFalse(tracker.shouldRepeat(true, true, true, 2_000))
        now = 3_000L
        assertTrue(tracker.shouldRepeat(true, true, true, 2_000))
        assertFalse(tracker.shouldRepeat(false, true, true, 2_000))
        assertFalse(tracker.shouldRepeat(true, false, true, 2_000))
        assertFalse(tracker.shouldRepeat(true, true, false, 2_000))
        tracker.recordSent()
        now = 4_999L
        assertFalse(tracker.shouldRepeat(true, true, true, 2_000))
        now = 5_000L
        assertTrue(tracker.shouldRepeat(true, true, true, 2_000))
        // Interval is safely clamped to the minimum 500 ms.
        tracker.recordSent()
        now = 5_499L
        assertFalse(tracker.shouldRepeat(true, true, true, 1))
        now = 5_500L
        assertTrue(tracker.shouldRepeat(true, true, true, 1))
    }
}
