package com.example.carwithin

/**
 * Semantic file events. No raw radio framing, credentials or vehicle commands are
 * defined here; an authorized transport would map these to its own verified protocol.
 */
internal sealed interface NiuBleFileEvent {
    data class TransferStart(
        val metadata: ByteArray,
        val totalBytes: Int,
        val chunkCount: Int,
        val payloadBudget: Int,
        val groupSize: Int,
        val writeMode: NiuBleWriteMode = NiuBleWriteMode.ACKNOWLEDGED,
        /** Whole-JPEG checksum from an explicitly authorized V3/V4 capability. */
        val fileChecksum: NiuNavigationFileChecksum? = null,
    ) : NiuBleFileEvent

    data class DataChunk(
        val index: Int,
        val payload: ByteArray,
        val writeMode: NiuBleWriteMode = NiuBleWriteMode.ACKNOWLEDGED,
    ) : NiuBleFileEvent

    /** Legacy/older adapters request a separate semantic confirmation write. */
    data class ConfirmRequest(
        val throughIndex: Int,
        val writeMode: NiuBleWriteMode = NiuBleWriteMode.ACKNOWLEDGED,
    ) : NiuBleFileEvent
}

internal data class NiuBleFileAck(
    val connectionId: Long,
    val throughIndex: Int,
    val missing: List<Int>,
)

internal const val NiuBleNavigationFileInfoPrefix = 0x01
internal const val NiuBleNavigationFileInfoLength = 13

/** Canonical 13-byte navigation file info: the 0x01 version prefix plus the 12-byte BE metadata. */
internal fun niuBleNavigationFileInfo(width: Int, height: Int, length: Int): ByteArray =
    byteArrayOf(NiuBleNavigationFileInfoPrefix.toByte()) +
        niuBleMetadata(width = width, height = height, length = length)

/**
 * Validates the current 12-byte big-endian metadata and returns the 13-byte file info.
 * Anything inconsistent (size, zero dimensions, length versus payload) fails closed.
 */
internal fun niuBleNavigationFileInfo(metadata: ByteArray, totalBytes: Int): ByteArray? {
    if (metadata.size != 12 || totalBytes <= 0) return null
    val width = niuBleBeU16(metadata, 0)
    val height = niuBleBeU16(metadata, 2)
    val length = niuBleBeU32(metadata, 4)
    if (width <= 0 || height <= 0) return null
    if (length != totalBytes.toLong()) return null
    return byteArrayOf(NiuBleNavigationFileInfoPrefix.toByte()) + metadata.copyOf()
}

private fun niuBleBeU16(bytes: ByteArray, offset: Int): Int =
    ((bytes[offset].toInt() and 0xFF) shl 8) or (bytes[offset + 1].toInt() and 0xFF)

internal fun niuBleBeU32(bytes: ByteArray, offset: Int): Long =
    ((bytes[offset].toLong() and 0xFF) shl 24) or
        ((bytes[offset + 1].toLong() and 0xFF) shl 16) or
        ((bytes[offset + 2].toLong() and 0xFF) shl 8) or
        (bytes[offset + 3].toLong() and 0xFF)

/** Fixed six-slot selective ACK record, status 00 success or 01 up to six missing indexes. */
internal const val NiuBleInnerAckLength = 14
internal const val NiuBleInnerAckEchoedLength = 18
internal const val NiuBleAckStatusSuccess = 0
internal const val NiuBleAckStatusMissing = 1
internal const val NiuBleAckStatusCrc = 2
internal const val NiuBleAckStatusUnstable = 3
internal const val NiuBleAckStatusSequence = 4

internal sealed interface NiuBleInnerAckResult {
    data class Accepted(val ack: NiuBleFileAck, val status: Int) : NiuBleInnerAckResult
    data class Rejected(val reason: String) : NiuBleInnerAckResult
}

/**
 * Decodes only the verified INNER ACK data field, never a raw GATT notification. The
 * canonical group record is 14 bytes: status, count, six big-endian UInt16 indexes.
 * An 18-byte variant prepends a big-endian UInt32 echo of the confirmed-through index;
 * a stale or mismatched echo is rejected. All other lengths, statuses, counts and
 * windows fail closed.
 */
internal fun niuBleDecodeInnerAck(
    data: ByteArray,
    connectionId: Long,
    expectedThroughIndex: Long,
    groupStart: Int,
    groupEnd: Int,
): NiuBleInnerAckResult {
    if (groupStart < 0 || groupEnd < groupStart || expectedThroughIndex != groupEnd.toLong()) {
        return NiuBleInnerAckResult.Rejected("确认窗口无效")
    }
    val group: ByteArray
    when (data.size) {
        NiuBleInnerAckLength -> group = data
        NiuBleInnerAckEchoedLength -> {
            val echoed = niuBleBeU32(data, 0)
            if (echoed != expectedThroughIndex) {
                return NiuBleInnerAckResult.Rejected("确认索引不匹配（过期或错误）")
            }
            group = data.copyOfRange(4, NiuBleInnerAckEchoedLength)
        }
        else -> return NiuBleInnerAckResult.Rejected("确认数据长度无效")
    }
    val status = group[0].toInt() and 0xFF
    val count = group[1].toInt() and 0xFF
    when (status) {
        NiuBleAckStatusSuccess -> {
            if (count != 0) return NiuBleInnerAckResult.Rejected("成功状态缺片计数非零")
            return NiuBleInnerAckResult.Accepted(
                NiuBleFileAck(connectionId, expectedThroughIndex.toInt(), emptyList()),
                status,
            )
        }
        NiuBleAckStatusMissing -> Unit
        NiuBleAckStatusCrc -> return NiuBleInnerAckResult.Rejected("CRC 校验失败")
        NiuBleAckStatusUnstable -> return NiuBleInnerAckResult.Rejected("接收状态不稳定")
        NiuBleAckStatusSequence -> return NiuBleInnerAckResult.Rejected("确认序号不符")
        else -> return NiuBleInnerAckResult.Rejected("未知确认状态")
    }
    if (count !in 1..NiuBleFileTransfer.MAX_MISSING) {
        return NiuBleInnerAckResult.Rejected("缺片数量无效")
    }
    val missing = (0 until count).map { slot -> niuBleBeU16(group, 2 + slot * 2) }
    if (missing.distinct().size != missing.size) {
        return NiuBleInnerAckResult.Rejected("缺片索引重复")
    }
    if (missing.any { it !in groupStart..groupEnd }) {
        return NiuBleInnerAckResult.Rejected("缺片索引越界")
    }
    return NiuBleInnerAckResult.Accepted(
        NiuBleFileAck(connectionId, expectedThroughIndex.toInt(), missing),
        status,
    )
}

/** Canonical 14-byte inner ACK record; the receiver contract allows at most six misses. */
internal fun niuBleEncodeInnerAck(throughIndex: Long, missing: List<Int>): ByteArray {
    val safe = missing.take(NiuBleFileTransfer.MAX_MISSING)
    val out = ByteArray(NiuBleInnerAckLength)
    out[0] = (if (safe.isEmpty()) NiuBleAckStatusSuccess else NiuBleAckStatusMissing).toByte()
    out[1] = safe.size.toByte()
    for (slot in safe.indices) {
        val value = safe[slot].coerceIn(0, 0xFFFF)
        out[2 + slot * 2] = (value ushr 8).toByte()
        out[3 + slot * 2] = value.toByte()
    }
    return out
}

internal const val NiuBleLegacyChunkAckCommand = 0x04
internal const val NiuBleLegacyChunkAckLength = 20

/**
 * Canonical 20-byte legacy 10/20 chunk ACK: command 04, big-endian UInt32 confirmed index,
 * 14-byte inner group record and an additive low-8-bit checksum. This never constructs a
 * vehicle control frame; it only mirrors the verified notification layout for tests and
 * injected providers.
 */
internal fun niuBleEncodeLegacyChunkAck(
    throughIndex: Int,
    missing: List<Int> = emptyList(),
): ByteArray {
    require(throughIndex in 0..NiuBleImageFrame.MAX_INDEX)
    val frame = ByteArray(NiuBleLegacyChunkAckLength)
    frame[0] = NiuBleLegacyChunkAckCommand.toByte()
    frame[1] = (throughIndex ushr 24).toByte()
    frame[2] = (throughIndex ushr 16).toByte()
    frame[3] = (throughIndex ushr 8).toByte()
    frame[4] = throughIndex.toByte()
    niuBleEncodeInnerAck(throughIndex.toLong(), missing).copyInto(frame, 5)
    frame[NiuBleLegacyChunkAckLength - 1] = niuBleAdditiveChecksum(
        frame,
        NiuBleLegacyChunkAckLength - 1,
    )
    return frame
}

internal const val NiuBleLegacyRetransmitAckCommand = 0x05

/**
 * Canonical 20-byte legacy 10/20 retransmit reply: command 05, big-endian UInt32 echoed
 * index, 14 zero bytes and an additive checksum. Test/injected-provider helper only.
 */
internal fun niuBleEncodeLegacyRetransmitAck(index: Int): ByteArray {
    require(index in 0..NiuBleImageFrame.MAX_INDEX)
    val frame = ByteArray(NiuBleLegacyChunkAckLength)
    frame[0] = NiuBleLegacyRetransmitAckCommand.toByte()
    frame[1] = (index ushr 24).toByte()
    frame[2] = (index ushr 16).toByte()
    frame[3] = (index ushr 8).toByte()
    frame[4] = index.toByte()
    frame[NiuBleLegacyChunkAckLength - 1] = niuBleAdditiveChecksum(
        frame,
        NiuBleLegacyChunkAckLength - 1,
    )
    return frame
}

/**
 * Strict decoder for the verified legacy 10/20 command-05 retransmit reply. It requires
 * exact length, command, echoed index, checksum and all 14 trailing bytes zero.
 */
internal fun niuBleDecodeLegacyRetransmitAck(
    frame: ByteArray,
    connectionId: Long,
    expectedIndex: Int,
): NiuBleInnerAckResult {
    if (expectedIndex !in 0..NiuBleImageFrame.MAX_INDEX) {
        return NiuBleInnerAckResult.Rejected("确认索引无效")
    }
    if (frame.size != NiuBleLegacyChunkAckLength) {
        return NiuBleInnerAckResult.Rejected("确认数据长度无效")
    }
    if ((frame[0].toInt() and 0xFF) != NiuBleLegacyRetransmitAckCommand) {
        return NiuBleInnerAckResult.Rejected("确认命令无效")
    }
    if (niuBleBeU32(frame, 1) != expectedIndex.toLong()) {
        return NiuBleInnerAckResult.Rejected("确认索引不匹配（过期或错误）")
    }
    val actual = niuBleAdditiveChecksum(frame, NiuBleLegacyChunkAckLength - 1)
    if (actual != frame[NiuBleLegacyChunkAckLength - 1]) {
        return NiuBleInnerAckResult.Rejected("确认校验和无效")
    }
    for (offset in 5 until NiuBleLegacyChunkAckLength - 1) {
        if (frame[offset].toInt() != 0) {
            return NiuBleInnerAckResult.Rejected("重传确认保留字段无效")
        }
    }
    return NiuBleInnerAckResult.Accepted(
        NiuBleFileAck(connectionId, expectedIndex, emptyList()),
        NiuBleAckStatusSuccess,
    )
}

/**
 * Decodes only the 20-byte legacy business ACK named by [expectedThroughIndex]. A wrong
 * index, command, checksum or missing window fails closed; the caller still checks the
 * live connection generation. A write completion alone is never accepted as an image ACK.
 */
internal fun niuBleDecodeLegacyChunkAck(
    frame: ByteArray,
    connectionId: Long,
    expectedThroughIndex: Int,
    groupStart: Int,
): NiuBleInnerAckResult {
    if (expectedThroughIndex !in 0..NiuBleImageFrame.MAX_INDEX) {
        return NiuBleInnerAckResult.Rejected("确认索引无效")
    }
    if (frame.size != NiuBleLegacyChunkAckLength) {
        return NiuBleInnerAckResult.Rejected("确认数据长度无效")
    }
    if ((frame[0].toInt() and 0xFF) != NiuBleLegacyChunkAckCommand) {
        return NiuBleInnerAckResult.Rejected("确认命令无效")
    }
    val echoed = niuBleBeU32(frame, 1)
    if (echoed != expectedThroughIndex.toLong()) {
        return NiuBleInnerAckResult.Rejected("确认索引不匹配（过期或错误）")
    }
    val actual = niuBleAdditiveChecksum(frame, NiuBleLegacyChunkAckLength - 1)
    if (actual != frame[NiuBleLegacyChunkAckLength - 1]) {
        return NiuBleInnerAckResult.Rejected("确认校验和无效")
    }
    return niuBleDecodeInnerAck(
        data = frame.copyOfRange(5, 19),
        connectionId = connectionId,
        expectedThroughIndex = expectedThroughIndex.toLong(),
        groupStart = groupStart,
        groupEnd = expectedThroughIndex,
    )
}

internal fun niuBleAdditiveChecksum(bytes: ByteArray, count: Int): Byte {
    var sum = 0
    for (index in 0 until count) sum = (sum + (bytes[index].toInt() and 0xFF)) and 0xFF
    return sum.toByte()
}

/**
 * Optional explicitly supplied ready session. The engine only accepts semantic events;
 * this repository has no physical implementation of this interface.
 */
internal interface NiuBleFileSession {
    val connectionId: Long
    val ready: Boolean
    val mtu: Int
    val protocolVersion: Int

    /**
     * True only for a legacy 10/20 session that can write interior JPEG chunks with
     * `WRITE_TYPE_NO_RESPONSE` while keeping control, group-tail and retransmitted chunks
     * acknowledged. The default preserves the existing acknowledged-only behavior.
     */
    val supportsMixedLegacyWrites: Boolean get() = false

    /**
     * True only for the legacy 10/20 mixed path that confirms each receiver-reported
     * missing JPEG chunk with its own acknowledged command-05 rewrite and matching
     * 20-byte command-05 reply before sending the next. The default preserves the prior
     * loopback/retransmission semantics.
     */
    val supportsMixedLegacyRetransmitAcks: Boolean get() = false

    /**
     * True only for the restricted V21 session whose group-end JPEG frame itself requests
     * the business ACK. No synthetic confirmation command is sent for this session.
     */
    val supportsGroupTailBusinessAcks: Boolean get() = false

    /** Explicit V3/V4 checksum capability; null keeps an adapter on its existing path. */
    val navigationTaskMtu: Int? get() = null
    val checksumCapability: NiuNavigationChecksumCapability? get() = null

    fun send(event: NiuBleFileEvent): Boolean

    /**
     * Must return null after a bounded wait of at most [timeoutMillis]; implementations
     * must never block indefinitely. Tests may return immediately. For a mixed legacy
     * session the wait starts only after the acknowledged group tail write has completed;
     * any early matching notification must be buffered by the session.
     */
    fun receiveAck(timeoutMillis: Long): NiuBleFileAck?
}

internal data class NiuBleTransferResult(
    val success: Boolean,
    val bytes: Int,
    val chunks: Int,
    val ackGroups: Int,
    val retransmits: Int,
    val integrity: Boolean,
    val reason: String? = null,
    val skipped: Boolean = false,
    val durationMillis: Long = 0L,
    val stage: String? = null,
    val lastAckThrough: Int? = null,
    val checksumKind: NiuNavigationChecksumKind? = null,
    val checksumValue: Long? = null,
    val checksumTarget: Int? = null,
)

/**
 * Bounded semantic sender. It checks readiness/identity before every step, validates
 * every ACK, resends only the receiver-reported missing list (up to six indices), and
 * requires an independent reassembly check before success.
 */
internal object NiuBleFileTransfer {
    const val MAX_CHUNKS = 0xFFFF
    const val MAX_MISSING = 6
    const val MAX_RETRANSMIT_ROUNDS = 3
    const val ACK_ATTEMPTS = 3
    const val ACK_TIMEOUT_MILLIS = 1_000L

    fun transfer(
        file: ByteArray,
        settings: NiuBleSettings,
        session: NiuBleFileSession,
        isCancelled: () -> Boolean = { false },
        diagnostics: NiuBleDiagnosticLog? = null,
        verifyReassembled: (() -> Boolean)? = null,
    ): NiuBleTransferResult {
        if (session !is NiuBleMixedWriteSession || !session.hasControlModule) {
            return runTransfer(file, settings, session, isCancelled, verifyReassembled, diagnostics)
        }
        val snapshot = if (session.usesWindChannel) file.copyOf() else file
        if (session.usesWindChannel && !niuWindPhotoValid(snapshot, settings)) {
            return failure("图片与蓝牙预设不一致或 JPEG 不完整，未发送")
        }
        if (!session.reservePhoto(diagnostics)) {
            val refusal = session.photoRefusal()
            diagnostics?.record(refusal)
            return failure(refusal)
        }
        var success = false
        return try {
            val result = runTransfer(snapshot, settings, session, isCancelled, verifyReassembled, diagnostics)
            success = result.success
            result
        } finally {
            session.finishPhoto(success)
        }
    }

    private fun runTransfer(
        file: ByteArray,
        settings: NiuBleSettings,
        session: NiuBleFileSession,
        isCancelled: () -> Boolean,
        verifyReassembled: (() -> Boolean)?,
        diagnostics: NiuBleDiagnosticLog?,
    ): NiuBleTransferResult {
        val startedAt = System.nanoTime()
        fun elapsedMillis(): Long = (System.nanoTime() - startedAt) / 1_000_000L
        var ackGroups = 0
        var retransmits = 0
        var diagnosticStage = "参数校验"
        fun failure(reason: String, skipped: Boolean = false): NiuBleTransferResult {
            if (!skipped) {
                diagnostics?.record(
                    "发送停止 · 位置：$diagnosticStage · 原因：$reason · 已耗时 ${elapsedMillis()} ms · 已补发 $retransmits 次",
                )
            }
            return this@NiuBleFileTransfer.failure(reason, skipped)
        }
        if (file.isEmpty()) return failure("图片为空")
        if (isCancelled()) return failure("传输已取消")
        settings.validationMessage()?.let { return failure("设置无效：$it") }
        val sessionMtu = session.mtu
        val sessionVersion = session.protocolVersion
        if (sessionMtu !in 23..517) return failure("会话 MTU 无效")
        if (sessionVersion !in setOf(10, 20, 21)) return failure("会话协议版本无效")
        val minImageBytes = settings.effectiveMinImageBytes()
        if (file.size < minImageBytes) {
            return failure("低于最小图片长度 $minImageBytes 字节，已跳过", skipped = true)
        }
        if (!session.ready) return failure("文件会话未就绪")
        val connectionId = session.connectionId
        val mtu = sessionMtu
        val version = sessionVersion
        // Built-in/mixed sessions always report the observed Android ATT MTU. An external
        // session carrying an explicit navigationTaskMtu also reports ATT MTU as its write
        // limit, so never apply the task-size 16/20 formula to that ATT value. Only sessions
        // without a task-MTU capability keep the legacy settings task-budget calculation.
        val calculated = when {
            session is NiuBleMixedWriteSession -> niuBlePayloadBudget(mtu, version)
            session.navigationTaskMtu != null -> niuBlePayloadBudget(mtu, version)
            else -> settings.payloadBudgetFor(mtu, version)
        }
        val taskMtu = session.navigationTaskMtu
        val budget = if (taskMtu != null) {
            when (val limits = niuBleNavigationBudget(taskMtu, version, mtu - 3, settings.payloadLimit)) {
                is NiuBleNavigationBudgetResult.Usable -> minOf(calculated, limits.budget)
                is NiuBleNavigationBudgetResult.Rejected -> return failure(limits.reason)
            }
        } else if (settings.payloadLimit > 0) {
            minOf(settings.payloadLimit, calculated)
        } else {
            calculated
        }
        if (budget <= 0) return failure("有效载荷预算无效")
        if (settings.ackGroupSize <= 0) return failure("确认组大小无效")
        val chunks = niuBleChunkCount(file.size, budget)
        if (chunks <= 0 || chunks > MAX_CHUNKS) return failure("分片数超出上限")
        val checksumCapability = session.checksumCapability
        val fileChecksum = checksumCapability?.resolve(version, file)
        if (checksumCapability != null && fileChecksum == null) {
            return failure("缺少明确的 V3/V4 整图校验能力，已拒绝发送")
        }
        var prepNanos = 0L
        var controlNanos = 0L
        var chunksNanos = 0L
        var ackNanos = 0L
        var retryNanos = 0L

        fun valid() = session.ready &&
            session.connectionId == connectionId &&
            session.mtu == mtu &&
            session.navigationTaskMtu == taskMtu &&
            session.checksumCapability == checksumCapability &&
            session.protocolVersion == version

        fun payload(index: Int): ByteArray {
            val start = index * budget
            val end = minOf(start + budget, file.size)
            return file.copyOfRange(start, end)
        }

        fun requestAck(through: Int): NiuBleFileAck? {
            repeat(ACK_ATTEMPTS) {
                if (isCancelled()) return null
                if (!valid()) return null
                if (!session.send(
                        NiuBleFileEvent.ConfirmRequest(
                            throughIndex = through,
                            writeMode = NiuBleWriteMode.ACKNOWLEDGED,
                        ),
                    )
                ) {
                    return null
                }
                val ack = session.receiveAck(ACK_TIMEOUT_MILLIS) ?: return@repeat
                return ack
            }
            return null
        }

        /**
         * Legacy JPEG only: interior normal chunks may skip the link response, but the
         * last chunk of every group is an acknowledged write. The acknowledged tail write
         * must complete before the caller starts the business-ACK timeout, so this never
         * polls a write that is still enqueued. No synthetic confirmation write is sent.
         */
        val mixedLegacy = version in setOf(10, 20) &&
            session.supportsMixedLegacyWrites &&
            budget + 8 <= NiuBleImageFrame.MAX_FRAME_BYTES &&
            budget + 8 <= mtu - 3
        val v21Tails = version == 21 && session.supportsGroupTailBusinessAcks
        val targetedRetransmit = v21Tails || (mixedLegacy && session.supportsMixedLegacyRetransmitAcks)

        fun chunkMode(part: Int, groupEnd: Int): NiuBleWriteMode =
            if (mixedLegacy && part != groupEnd) {
                NiuBleWriteMode.NO_RESPONSE
            } else {
                NiuBleWriteMode.ACKNOWLEDGED
            }

        fun awaitBusinessAck(through: Int): NiuBleFileAck? {
            if (isCancelled()) return null
            if (!valid()) return null
            return session.receiveAck(ACK_TIMEOUT_MILLIS)
        }

        val metadata = niuBleMetadata(
            width = settings.imageWidth,
            height = settings.imageHeight,
            length = file.size,
        )
        diagnosticStage = "图片准备"
        if (session is NiuBleMixedWriteSession && session.hasControlModule) {
            val prepStarted = System.nanoTime()
            val reason = session.awaitPhotoPreparation(isCancelled) { diagnostics?.record(it) }
            prepNanos = System.nanoTime() - prepStarted
            if (reason != null) {
                diagnostics?.record(reason)
                return failure(reason)
            }
            if (isCancelled() || !valid()) return failure("图片准备已取消或会话失效")
        }
        diagnostics?.record("首图控制 · 协议 $version · MTU $mtu · JPEG ${file.size} 字节 · $chunks 片 · 载荷上限 $budget 字节 · 每组 ${settings.ackGroupSize} 片")
        if (version == 21) {
            diagnostics?.record(
                "v2.1 图片说明 · 仅发送无旧版 AES 的图片帧与严格回执，不发送旧版进入/状态指令；请先确认仪表已进入图片导航",
            )
        }
        diagnosticStage = "开始传输与图片信息"
        val controlStarted = System.nanoTime()
        val started = session.send(
            NiuBleFileEvent.TransferStart(
                metadata = metadata,
                totalBytes = file.size,
                chunkCount = chunks,
                payloadBudget = budget,
                groupSize = settings.ackGroupSize,
                fileChecksum = fileChecksum,
                writeMode = NiuBleWriteMode.ACKNOWLEDGED,
            ),
        )
        controlNanos = System.nanoTime() - controlStarted
        if (!started) {
            return failure((session as? NiuBleMixedWriteSession)?.lastAckError ?: "发送传输开始失败")
        }

        diagnostics?.record("开始发送图片分片")
        var index = 0
        while (index < chunks) {
            if (isCancelled()) return failure("传输已取消")
            if (!valid()) return failure("文件会话已断开或身份变化")
            val groupStart = index
            val groupEnd = minOf(index + settings.ackGroupSize - 1, chunks - 1)
            diagnosticStage = "分片发送"
            val chunksStarted = System.nanoTime()
            for (part in groupStart..groupEnd) {
                if (isCancelled()) return failure("传输已取消")
                if (!valid()) return failure("文件会话已断开或身份变化")
                if (!session.send(
                        NiuBleFileEvent.DataChunk(
                            index = part,
                            payload = payload(part),
                            writeMode = chunkMode(part, groupEnd),
                        ),
                    )
                ) {
                    return failure("发送分片失败")
                }
            }
            chunksNanos += System.nanoTime() - chunksStarted

            if (isCancelled()) return failure("传输已取消")
            if (!valid()) return failure("文件会话已断开或身份变化")
            diagnosticStage = "业务确认"
            val ackStarted = System.nanoTime()
            val ackResult = if (mixedLegacy || v21Tails) {
                awaitBusinessAck(groupEnd)
            } else {
                requestAck(groupEnd)
            }
            ackNanos += System.nanoTime() - ackStarted
            var ack = ackResult ?: return failure("等待确认超时")
            if (!valid()) return failure("文件会话已断开或身份变化")
            ackGroups++
            ackError(ack, connectionId, groupEnd, groupStart, groupEnd)?.let { return failure(it) }
            diagnostics?.acknowledged(groupEnd, ack.missing.size, retry = false)
            var missing = ack.missing
            var rounds = 0
            if (missing.isNotEmpty() && targetedRetransmit) {
                // Verified legacy 05 recovery: confirm each requested missing index in the
                // listed order, waiting for its own write completion and matching reply
                // before sending the next. The original group completes once all are
                // confirmed; no synthetic tail or final 04 is sent.
                diagnosticStage = "缺片补发"
                for (part in missing) {
                    val retryStarted = System.nanoTime()
                    if (isCancelled()) return failure("传输已取消")
                    if (!valid()) return failure("文件会话已断开或身份变化")
                    if (!session.send(
                            NiuBleFileEvent.DataChunk(
                                index = part,
                                payload = payload(part),
                                writeMode = NiuBleWriteMode.ACKNOWLEDGED,
                            ),
                        )
                    ) {
                        return failure("重传分片失败")
                    }
                    retransmits++
                    diagnostics?.record("已提交补发 · 片号 $part · 定向确认")
                    if (isCancelled()) return failure("传输已取消")
                    if (!valid()) return failure("文件会话已断开或身份变化")
                    val retryAck = awaitBusinessAck(part) ?: return failure("重传确认超时")
                    if (isCancelled()) return failure("传输已取消")
                    if (!valid()) return failure("文件会话已断开或身份变化")
                    ackError(retryAck, connectionId, part, part, part)
                        ?.let { return failure(it) }
                    val retryMillis = (System.nanoTime() - retryStarted) / 1_000_000L
                    retryNanos += System.nanoTime() - retryStarted
                    diagnostics?.record("补发确认 · 片号 $part · 耗时 $retryMillis ms")
                    diagnostics?.acknowledged(part, retryAck.missing.size, retry = true)
                }
                missing = emptyList()
            }
            while (missing.isNotEmpty()) {
                if (rounds++ >= MAX_RETRANSMIT_ROUNDS) return failure("重传后仍有缺片")
                diagnosticStage = "缺片补发"
                val roundStarted = System.nanoTime()
                for (part in missing) {
                    if (isCancelled()) return failure("传输已取消")
                    if (!valid()) return failure("文件会话已断开或身份变化")
                    if (!session.send(
                            NiuBleFileEvent.DataChunk(
                                index = part,
                                payload = payload(part),
                                writeMode = NiuBleWriteMode.ACKNOWLEDGED,
                            ),
                        )
                    ) {
                        return failure("重传分片失败")
                    }
                    retransmits++
                    diagnostics?.record("已提交补发 · 片号 $part · 第 $rounds 轮")
                }
                if (isCancelled()) return failure("传输已取消")
                if (!valid()) return failure("文件会话已断开或身份变化")
                val nextAck = if (mixedLegacy) {
                    // A retransmitted tail already asked for the link response; otherwise
                    // re-send the tail acknowledged to request the next group ACK.
                    if (groupEnd !in missing) {
                        if (!session.send(
                                NiuBleFileEvent.DataChunk(
                                    index = groupEnd,
                                    payload = payload(groupEnd),
                                    writeMode = NiuBleWriteMode.ACKNOWLEDGED,
                                ),
                            )
                        ) {
                            return failure("重传确认失败")
                        }
                    }
                    awaitBusinessAck(groupEnd)
                } else {
                    requestAck(groupEnd)
                }
                ack = nextAck ?: return failure("重传确认超时")
                if (!valid()) return failure("文件会话已断开或身份变化")
                ackError(ack, connectionId, groupEnd, groupStart, groupEnd)?.let { return failure(it) }
                retryNanos += System.nanoTime() - roundStarted
                diagnostics?.record(
                    "补发轮次 · 第 $rounds 轮完成 · 耗时 ${(System.nanoTime() - roundStarted) / 1_000_000L} ms",
                )
                diagnostics?.acknowledged(groupEnd, ack.missing.size, retry = true)
                missing = ack.missing
            }
            if (!valid()) return failure("文件会话已断开或身份变化")
            index = groupEnd + 1
        }

        if (isCancelled()) return failure("传输已取消")
        if (!valid()) return failure("文件会话已断开或身份变化")
        diagnosticStage = "独立重组校验"
        val checkedIntegrity = verifyReassembled?.invoke()
        if (checkedIntegrity == false) return failure("独立重组与原始 JPEG 不一致")
        if (!valid()) return failure("文件会话已断开或身份变化")
        val integrity = checkedIntegrity == true
        val durationMs = elapsedMillis()
        diagnostics?.record(
            "发送完成 · 阶段耗时：图片准备 ${prepNanos / 1_000_000L} ms · " +
                "启动与图片信息 ${controlNanos / 1_000_000L} ms · " +
                "分片 ${chunksNanos / 1_000_000L} ms · 业务确认 ${ackNanos / 1_000_000L} ms · " +
                "补发 $retransmits 次 ${retryNanos / 1_000_000L} ms · 总计 $durationMs ms",
        )
        return NiuBleTransferResult(
            success = true,
            bytes = file.size,
            chunks = chunks,
            ackGroups = ackGroups,
            retransmits = retransmits,
            integrity = integrity,
            durationMillis = elapsedMillis(),
            stage = "分组已确认",
            lastAckThrough = chunks - 1,
            checksumKind = fileChecksum?.kind,
            checksumValue = fileChecksum?.valueFor(version),
            checksumTarget = fileChecksum?.target,
        )
    }

    private fun ackError(
        ack: NiuBleFileAck,
        connectionId: Long,
        through: Int,
        groupStart: Int,
        groupEnd: Int,
    ): String? {
        if (ack.connectionId != connectionId) return "确认来自其他连接"
        if (ack.throughIndex != through) return "确认索引越界"
        if (ack.missing.size > MAX_MISSING) return "缺片列表超过 $MAX_MISSING 片"
        if (ack.missing.distinct().size != ack.missing.size) return "缺片列表重复"
        if (ack.missing.any { it !in groupStart..groupEnd }) return "缺片索引越界"
        return null
    }

    private fun failure(reason: String, skipped: Boolean = false) = NiuBleTransferResult(
        success = false,
        bytes = 0,
        chunks = 0,
        ackGroups = 0,
        retransmits = 0,
        integrity = false,
        reason = reason,
        skipped = skipped,
    )
}

/**
 * Independent in-process receiver used only for the offline test button. It consolidates
 * fragments separately from the sender and can drop exactly one chunk once to exercise
 * bounded selective retransmission. It never touches Bluetooth or the network.
 */
internal class NiuBleLocalLoopbackSession(
    override val mtu: Int,
    override val protocolVersion: Int,
    override val connectionId: Long = 1L,
    private val dropOneChunk: Boolean = false,
    private val mixedLegacy: Boolean = false,
    private val dropTwoChunks: Boolean = false,
) : NiuBleFileSession {
    override var ready: Boolean = true
        private set
    override val supportsMixedLegacyWrites: Boolean get() = mixedLegacy
    private var totalBytes = 0
    private var chunkCount = 0
    private var payloadBudget = 0
    private var groupSize = 0
    private var metadata: ByteArray? = null
    private var fileInfo: ByteArray? = null
    private var pendingAck: NiuBleFileAck? = null
    private val dropped = mutableSetOf<Int>()
    private val chunks = linkedMapOf<Int, ByteArray>()

    /** Ordered write modes and payload sizes requested by the sender, for offline tests. */
    val writeModes = mutableListOf<NiuBleWriteMode>()
    val writePayloadSizes = mutableListOf<Int>()
    var confirmRequests: Int = 0
        private set
    var simulatedLosses: Int = 0
        private set

    /** Last inner-ACK decode error, kept for tests; the local peer always fails closed. */
    var lastAckError: String? = null
        private set

    val transferMetadata: ByteArray? get() = metadata?.copyOf()
    val transferFileInfo: ByteArray? get() = fileInfo?.copyOf()

    override fun send(event: NiuBleFileEvent): Boolean {
        if (!ready) return false
        when (event) {
            is NiuBleFileEvent.TransferStart -> {
                val info = niuBleNavigationFileInfo(event.metadata, event.totalBytes)
                if (info == null || event.chunkCount <= 0 || event.payloadBudget <= 0 ||
                    event.groupSize <= 0
                ) {
                    ready = false
                    return false
                }
                metadata = event.metadata.copyOf()
                fileInfo = info
                totalBytes = event.totalBytes
                chunkCount = event.chunkCount
                payloadBudget = event.payloadBudget
                groupSize = event.groupSize
                chunks.clear()
                dropped.clear()
                simulatedLosses = 0
                pendingAck = null
                lastAckError = null
            }
            is NiuBleFileEvent.DataChunk -> {
                writeModes += event.writeMode
                writePayloadSizes += event.payload.size
                val simulated = if (dropTwoChunks) 2 else if (dropOneChunk) 1 else 0
                if (event.index in 0 until simulated && dropped.add(event.index)) {
                    simulatedLosses++
                } else if (event.index in 0 until chunkCount &&
                    event.payload.isNotEmpty() &&
                    event.payload.size <= payloadBudget
                ) {
                    chunks[event.index] = event.payload.copyOf()
                }
                if (mixedLegacy && event.writeMode == NiuBleWriteMode.ACKNOWLEDGED &&
                    event.index in 0 until chunkCount
                ) {
                    val groupStart = (event.index / groupSize) * groupSize
                    val groupEnd = minOf(groupStart + groupSize - 1, chunkCount - 1)
                    if (event.index == groupEnd) queueAck(event.index)
                }
            }
            is NiuBleFileEvent.ConfirmRequest -> {
                confirmRequests++
                queueAck(event.throughIndex)
            }
        }
        return ready
    }

    private fun queueAck(throughIndex: Int) {
        pendingAck = null
        if (groupSize <= 0) return
        if (throughIndex !in 0 until chunkCount) return
        val groupStart = (throughIndex / groupSize) * groupSize
        val missing = (groupStart..throughIndex).filter { !chunks.containsKey(it) }
        if (missing.size > NiuBleFileTransfer.MAX_MISSING) {
            ready = false
            return
        }
        val decoded = niuBleDecodeInnerAck(
            data = niuBleEncodeInnerAck(throughIndex.toLong(), missing),
            connectionId = connectionId,
            expectedThroughIndex = throughIndex.toLong(),
            groupStart = groupStart,
            groupEnd = throughIndex,
        )
        when (decoded) {
            is NiuBleInnerAckResult.Accepted -> pendingAck = decoded.ack
            is NiuBleInnerAckResult.Rejected -> lastAckError = decoded.reason
        }
    }

    override fun receiveAck(timeoutMillis: Long): NiuBleFileAck? =
        pendingAck.also { pendingAck = null }

    fun disconnect() {
        ready = false
    }

    /** Reassembles independently from the stored fragments, or returns null if incomplete. */
    fun assembledBytes(): ByteArray? {
        if (totalBytes <= 0 || chunkCount <= 0 || groupSize <= 0) return null
        if (chunks.size != chunkCount) return null
        val output = ByteArray(totalBytes)
        var offset = 0
        for (index in 0 until chunkCount) {
            val part = chunks[index] ?: return null
            if (offset + part.size > output.size) return null
            part.copyInto(output, offset)
            offset += part.size
        }
        return if (offset == totalBytes) output else null
    }
}
