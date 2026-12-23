package com.example.carwithin

/**
 * Pure NIU navigation-JPEG protocol framing for protocol versions 10, 20 and 21.
 *
 * This object is deliberately transport-neutral. It only builds image-transfer command
 * envelopes and decodes the matching replies. It never opens a radio, authenticates,
 * derives keys or sends vehicle control. Callers must supply an authorized one-byte
 * target id and an externally computed unsigned 32-bit file checksum.
 *
 * Versions 10 and 20 use the legacy JPEG data-chunk frame and its reply. Their start/info
 * control blocks are session-protected, so [start] and [info] return null for those
 * versions and callers must use [legacyStart], [legacyInfo], and [legacyControlReply] with
 * their own authorized session block provider.
 */
internal object NiuBleImageFrame {
    /**
     * Decoded reply. The 14-byte field of a normal chunk acknowledgement is kept opaque;
     * missing-index interpretation belongs to the existing caller logic.
     */
    internal sealed interface Reply {
        data object Accepted : Reply
        data class Chunk(val index: Int, val field: ByteArray) : Reply
        data class Retransmit(val index: Int) : Reply
    }

    internal const val MAX_FRAME_BYTES = 512
    internal const val MAX_INDEX = 65_534
    /** Vendor reference: at most 30 chunks per confirmation group; not yet hit by a live capture. */
    internal const val MAX_CHUNKS_PER_GROUP = 30

    private const val REQUEST_COMMAND = 0x0D
    private const val REPLY_COMMAND = 0x8D
    private const val TAIL_BYTE = 0x96
    /**
     * Control frames use `01 0D 00`; callers may pass another 3-byte header.
     */
    internal val LEGACY_CONTROL_HEADER = byteArrayOf(0x01, 0x0D, 0x00)

    // MARK: - Encoders

    fun start(version: Int, target: Int, chunkCount: Int, fileChecksum: Long): ByteArray? {
        if (version != 21) return null
        if (target !in 0..0xFF) return null
        if (chunkCount !in 1..0xFFFF) return null
        if (fileChecksum !in 0L..0xFFFF_FFFFL) return null
        val body = ByteArray(8)
        body[0] = 0x01
        body[1] = 0x01
        putUInt16(body, 2, chunkCount)
        putUInt32(body, 4, fileChecksum)
        return envelope(target, 0x01, body)
    }

    fun info(version: Int, target: Int, width: Int, height: Int, jpegLength: Int): ByteArray? {
        if (version != 21) return null
        if (target !in 0..0xFF) return null
        if (width !in 1..0xFFFF || height !in 1..0xFFFF) return null
        if (jpegLength <= 0) return null
        val body = ByteArray(14)
        body[0] = 0x01
        body[1] = 0x01
        putUInt16(body, 2, width)
        putUInt16(body, 4, height)
        putUInt32(body, 6, jpegLength.toLong())
        putUInt16(body, 10, 1)
        putUInt16(body, 12, 0)
        return envelope(target, 0x02, body)
    }

    /**
     * Legacy versions 10/20 start control block. The 16-byte navigation payload must be
     * protected by the caller's authorized session block provider; this object never
     * supplies a passthrough or production crypto.
     */
    fun legacyStart(
        version: Int,
        target: Int,
        chunkCount: Int,
        checksum: Int,
        md5Low32: Long = 0,
        controlHeader: ByteArray = LEGACY_CONTROL_HEADER,
        protect: (ByteArray) -> ByteArray?,
    ): ByteArray? {
        if (version != 10 && version != 20) return null
        if (target !in 0..0xFF) return null
        if (chunkCount !in 1..0xFFFF) return null
        if (checksum !in 0..0xFFFF) return null
        val payload = ByteArray(16)
        payload[0] = target.toByte()
        payload[1] = 0x01
        payload[2] = 0x01
        payload[3] = 0x01
        putUInt16(payload, 4, chunkCount)
        putUInt16(payload, 6, checksum)
        putUInt32(payload, 8, md5Low32 and 0xFFFFFFFFL)
        return protectedLegacyFrame(payload, controlHeader, protect)
    }

    /**
     * Legacy versions 10/20 navigation-info control block. The 16-byte payload must be
     * protected by the caller's authorized session block provider.
     */
    fun legacyInfo(
        version: Int,
        target: Int,
        width: Int,
        height: Int,
        jpegLength: Int,
        controlHeader: ByteArray = LEGACY_CONTROL_HEADER,
        protect: (ByteArray) -> ByteArray?,
    ): ByteArray? {
        if (version != 10 && version != 20) return null
        if (target !in 0..0xFF) return null
        if (width !in 1..0xFFFF || height !in 1..0xFFFF) return null
        if (jpegLength <= 0) return null
        val payload = ByteArray(16)
        payload[0] = target.toByte()
        payload[1] = 0x02
        payload[2] = 0x01
        payload[3] = 0x01
        putUInt16(payload, 4, width)
        putUInt16(payload, 6, height)
        putUInt32(payload, 8, jpegLength.toLong())
        payload[12] = 0x00
        payload[13] = 0x01
        payload[14] = 0x00
        payload[15] = 0x00
        return protectedLegacyFrame(payload, controlHeader, protect)
    }

    /**
     * Decodes a legacy 10/20 control reply. The 16-byte protected area is handed only to
     * the caller's authorized session unprotect provider, then the decoded target and
     * expected child (01 start or 02 info) are verified.
     */
    fun legacyControlReply(
        version: Int, target: Int, expectedChild: Int, frame: ByteArray,
        unprotect: (ByteArray) -> ByteArray?,
    ): Reply? = if (legacyControlBody(version, target, expectedChild, frame, 0x8D, unprotect) != null)
        Reply.Accepted else null

    fun legacyControlBody(
        version: Int,
        target: Int,
        expectedChild: Int,
        frame: ByteArray,
        responseCommand: Int,
        unprotect: (ByteArray) -> ByteArray?,
    ): ByteArray? {
        if (version != 10 && version != 20) return null
        if (target !in 0..0xFF) return null
        if (expectedChild != 0x01 && expectedChild != 0x02) return null
        if (frame.size != 20) return null
        if ((frame[0].toInt() and 0xFF) != 0x01) return null
        if (responseCommand != 0x8D && responseCommand != 0xCD) return null
        if ((frame[1].toInt() and 0xFF) != responseCommand) return null
        if ((frame[2].toInt() and 0xFF) != 0x00) return null
        val actualChecksum = checksum(frame, 19).toInt() and 0xFF
        if (actualChecksum != (frame[19].toInt() and 0xFF)) return null
        val decoded = try {
            unprotect(frame.copyOfRange(3, 19))
        } catch (_: Exception) {
            null
        } ?: return null
        if (decoded.size != 16) return null
        if ((decoded[0].toInt() and 0xFF) != target) return null
        if ((decoded[1].toInt() and 0xFF) != expectedChild) return null
        return decoded
    }

    fun chunk(
        version: Int,
        target: Int,
        index: Int,
        retransmit: Boolean,
        payload: ByteArray,
    ): ByteArray? {
        if (version != 21 && version != 10 && version != 20) return null
        if (target !in 0..0xFF) return null
        if (index !in 0..MAX_INDEX) return null
        if (payload.isEmpty() || payload.size > 0xFFFF) return null
        if (version == 21) {
            // Generic encoder keeps its original 512-byte frame capability; the v21 send
            // layer enforces the tighter 494-byte JPEG payload cap.
            if (15 + payload.size > MAX_FRAME_BYTES) return null
            val body = ByteArray(6 + payload.size)
            putUInt32(body, 0, index.toLong())
            putUInt16(body, 4, payload.size)
            payload.copyInto(body, 6)
            return envelope(target, if (retransmit) 0x04 else 0x03, body)
        }
        if (8 + payload.size > MAX_FRAME_BYTES) return null
        val frame = ByteArray(8 + payload.size)
        frame[0] = (if (retransmit) 0x05 else 0x04).toByte()
        putUInt32(frame, 1, index.toLong())
        putUInt16(frame, 5, payload.size)
        payload.copyInto(frame, 7)
        frame[frame.size - 1] = checksum(frame, frame.size - 1)
        return frame
    }

    // MARK: - Reply decoder

    fun reply(
        version: Int,
        target: Int,
        frame: ByteArray,
        expectedSubtype: Int,
        expectedIndex: Int?,
    ): Reply? {
        if (version != 21 && version != 10 && version != 20) return null
        if (target !in 0..0xFF) return null
        return if (version == 21) {
            reply21(target, frame, expectedSubtype, expectedIndex)
        } else {
            replyLegacy(frame, expectedSubtype, expectedIndex)
        }
    }

    // MARK: - Private framing

    private fun protectedLegacyFrame(
        payload: ByteArray,
        header: ByteArray,
        protect: (ByteArray) -> ByteArray?,
    ): ByteArray? {
        if (payload.size != 16 || header.size != 3) return null
        val protected = try {
            protect(payload.copyOf())
        } catch (_: Exception) {
            null
        } ?: return null
        if (protected.size != 16) return null
        val frame = ByteArray(20)
        header.copyInto(frame, 0)
        protected.copyInto(frame, 3)
        frame[19] = checksum(frame, 19)
        return frame
    }

    private fun envelope(target: Int, subtype: Int, body: ByteArray): ByteArray? {
        val total = 9 + body.size
        if (total > MAX_FRAME_BYTES) return null
        val frame = ByteArray(total)
        frame[0] = 0x5A
        frame[1] = 0xA5.toByte()
        putUInt16(frame, 2, total - 4)
        frame[4] = REQUEST_COMMAND.toByte()
        frame[5] = target.toByte()
        frame[6] = subtype.toByte()
        body.copyInto(frame, 7)
        frame[total - 2] = checksum(frame, total - 2)
        frame[total - 1] = TAIL_BYTE.toByte()
        return frame
    }

    fun controlFailure21(frame: ByteArray, target: Int, child: Int): String? {
        fun byte(i: Int) = frame[i].toInt() and 255
        val size = frame.size
        if (child !in 1..2 || size !in 9..10 || byte(0) != 0x5A || byte(1) != 0xA5 ||
            byte(2) != 0 || byte(3) != size - 4 || byte(5) != target || byte(6) != child ||
            byte(size - 1) != TAIL_BYTE || checksum(frame, size - 2) != frame[size - 2]) return null
        val stage = if (child == 1) "开始传输" else "图片信息"
        if (byte(4) == 0xCD) {
            val detail = if (size == 10) " 0x%02X".format(java.util.Locale.ROOT, byte(7)) else ""
            return "$stage · 仪表异常回执 CD$detail"
        }
        if (byte(4) != REPLY_COMMAND || size != 10 || byte(7) == 0) return null
        return "$stage · 仪表返回异常（状态 ${byte(7)}）"
    }

    /**
     * Strict protocol 21 explicit chunk error reply: 14-byte envelope with echoed index,
     * target, subtype, checksum and tail. Recognizes only a matching 0xCD abnormal reply
     * or a matching 0x8D nonzero retransmit status; short/unmatched frames return null
     * so they can never be promoted to a confirmation or a fabricated error.
     */
    fun chunkFailure21(
        frame: ByteArray,
        target: Int,
        expectedSubtype: Int,
        expectedIndex: Int,
    ): String? {
        if (expectedSubtype != 0x03 && expectedSubtype != 0x04) return null
        if (target !in 0..0xFF || expectedIndex !in 0..MAX_INDEX) return null
        val size = frame.size
        if (size != 13 && size != 14) return null
        fun byte(at: Int) = frame[at].toInt() and 0xFF
        if (byte(0) != 0x5A || byte(1) != 0xA5 || byte(2) != 0 || byte(3) != size - 4) return null
        if (byte(5) != target || byte(6) != expectedSubtype) return null
        if (readUInt32(frame, 7) != expectedIndex) return null
        if (byte(size - 1) != TAIL_BYTE) return null
        if ((checksum(frame, size - 2).toInt() and 0xFF) != byte(size - 2)) return null
        val command = byte(4)
        val stage = if (expectedSubtype == 0x03) "组尾" else "补发"
        if (command == 0xCD) {
            val status = if (size == 14) byte(11) else 0
            val detail = if (status != 0) " 0x%02X".format(java.util.Locale.ROOT, status) else ""
            return "$stage · 仪表异常回执 CD$detail"
        }
        if (command == REPLY_COMMAND && expectedSubtype == 0x04 && size == 14) {
            val status = byte(11)
            if (status != 0) return "$stage · 仪表返回异常（状态 $status）"
        }
        return null
    }

    /**
     * Parses one strict 27-byte protocol 21 normal-chunk acknowledgement envelope without
     * requiring the caller to know the echoed index first. Used only by the compatibility
     * scheduler, which still validates the inner group ACK separately.
     */
    fun parseV21ChunkAck(frame: ByteArray, target: Int): Pair<Int, ByteArray>? {
        if (target !in 0..0xFF || frame.size != 27) return null
        fun byte(at: Int) = frame[at].toInt() and 0xFF
        if (byte(0) != 0x5A || byte(1) != 0xA5 || byte(2) != 0 || byte(3) != 23) return null
        if (byte(4) != REPLY_COMMAND || byte(5) != target || byte(6) != 0x03) return null
        if (byte(26) != TAIL_BYTE) return null
        if ((checksum(frame, 25).toInt() and 0xFF) != byte(25)) return null
        val index = readUInt32(frame, 7)
        if (index !in 0..MAX_INDEX) return null
        return index to frame.copyOfRange(11, 25)
    }

    private fun reply21(
        target: Int,
        frame: ByteArray,
        expectedSubtype: Int,
        expectedIndex: Int?,
    ): Reply? {
        if (expectedSubtype !in setOf(0x01, 0x02, 0x03, 0x04)) return null
        val wantsIndex = expectedSubtype == 0x03 || expectedSubtype == 0x04
        if (wantsIndex) {
            if (expectedIndex == null || expectedIndex !in 0..MAX_INDEX) return null
        } else if (expectedIndex != null) {
            return null
        }

        val size = frame.size
        if (size < 9) return null
        fun byte(at: Int): Int = frame[at].toInt() and 0xFF
        if (byte(0) != 0x5A || byte(1) != 0xA5) return null
        if (byte(4) != REPLY_COMMAND || byte(5) != target || byte(6) != expectedSubtype) return null
        if (byte(size - 1) != TAIL_BYTE) return null
        val declaredLength = (byte(2) shl 8) or byte(3)
        if (declaredLength != size - 4) return null
        val actualChecksum = checksum(frame, size - 2).toInt() and 0xFF
        if (actualChecksum != byte(size - 2)) return null

        return when (expectedSubtype) {
            0x01, 0x02 -> if (size == 9 || (size == 10 && byte(7) == 0)) Reply.Accepted else null
            0x03 -> {
                if (size != 27) return null
                val echoed = readUInt32(frame, 7)
                if (echoed != expectedIndex) return null
                Reply.Chunk(echoed, frame.copyOfRange(11, 25))
            }

            0x04 -> {
                if (size != 14) return null
                val echoed = readUInt32(frame, 7)
                if (echoed != expectedIndex || byte(11) != 0) return null
                Reply.Retransmit(echoed)
            }

            else -> null
        }
    }

    private fun replyLegacy(frame: ByteArray, expectedSubtype: Int, expectedIndex: Int?): Reply? {
        if (expectedSubtype != 0x04 && expectedSubtype != 0x05) return null
        if (expectedIndex == null || expectedIndex !in 0..MAX_INDEX) return null
        if (frame.size != 20) return null
        if ((frame[0].toInt() and 0xFF) != expectedSubtype) return null
        val actualChecksum = checksum(frame, 19).toInt() and 0xFF
        if (actualChecksum != (frame[19].toInt() and 0xFF)) return null
        val echoed = readUInt32(frame, 1)
        if (echoed != expectedIndex) return null
        if (expectedSubtype == 0x04) {
            return Reply.Chunk(echoed, frame.copyOfRange(5, 19))
        }
        if ((frame[5].toInt() and 0xFF) != 0x00) return null
        return Reply.Retransmit(echoed)
    }

    private fun checksum(bytes: ByteArray, count: Int): Byte {
        var sum = 0
        for (index in 0 until count) {
            sum = (sum + (bytes[index].toInt() and 0xFF)) and 0xFF
        }
        return sum.toByte()
    }

    private fun readUInt32(bytes: ByteArray, offset: Int): Int =
        ((bytes[offset].toInt() and 0xFF) shl 24) or
            ((bytes[offset + 1].toInt() and 0xFF) shl 16) or
            ((bytes[offset + 2].toInt() and 0xFF) shl 8) or
            (bytes[offset + 3].toInt() and 0xFF)

    private fun putUInt16(bytes: ByteArray, offset: Int, value: Int) {
        bytes[offset] = (value ushr 8).toByte()
        bytes[offset + 1] = value.toByte()
    }

    private fun putUInt32(bytes: ByteArray, offset: Int, value: Long) {
        bytes[offset] = (value ushr 24).toByte()
        bytes[offset + 1] = (value ushr 16).toByte()
        bytes[offset + 2] = (value ushr 8).toByte()
        bytes[offset + 3] = value.toByte()
    }
}
