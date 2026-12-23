package com.example.carwithin

/**
 * Protocol 2.1 generic field-write frames used only for the authorized image
 * navigation session lifecycle. The frames use the existing reversible 0x02
 * database-write layout; payloads are intentionally limited to the two
 * explicit start fields (value 12) and two explicit stop fields (value 14).
 */
internal enum class NiuPhotoEntryAction(val label: String) {
    START("导航入场"),
    STOP("导航退出"),
}

internal sealed interface NiuPhotoEntryReply {
    data object NeedMore : NiuPhotoEntryReply
    data object Unrelated : NiuPhotoEntryReply
    data object Accepted : NiuPhotoEntryReply
    data class BusinessRejected(val status: Int) : NiuPhotoEntryReply
    data class Abnormal(val code: Int) : NiuPhotoEntryReply
    data class Malformed(val reason: String) : NiuPhotoEntryReply
}

internal object NiuPhotoEntryFrame {
    const val COMMAND = 0x02
    const val REPLY_COMMAND = 0x82
    const val ABNORMAL_COMMAND = 0xC2
    const val ENTRY_REPLY_TIMEOUT_MILLIS = 1_500L
    const val EXIT_REPLY_TIMEOUT_MILLIS = 1_500L
    const val UNKNOWN_BUS_HINT =
        "车辆总线信息未知，未自动进入图片导航；请确认仪表已手动进入图片导航"

    fun busLabel(canBus: Boolean): String = if (canBus) "CAN" else "普通"

    fun field(canBus: Boolean, action: NiuPhotoEntryAction): ByteArray = when (action) {
        NiuPhotoEntryAction.START -> if (canBus) {
            // ecu_ble_cmd = 010083, U32 big-endian 12.
            byteArrayOf(0x01, 0x00, 0x83.toByte(), 0x00, 0x00, 0x00, 0x0C)
        } else {
            // ecu_bt_cmd = 440004, U32 big-endian 12.
            byteArrayOf(0x44, 0x00, 0x04, 0x00, 0x00, 0x00, 0x0C)
        }
        NiuPhotoEntryAction.STOP -> if (canBus) {
            // db_cmd = 05000B, U32 big-endian 14. Never write 12 here.
            byteArrayOf(0x05, 0x00, 0x0B, 0x00, 0x00, 0x00, 0x0E)
        } else {
            // db_dbcmd = 100052, U16 big-endian 14. Never write 12 here.
            byteArrayOf(0x10, 0x00, 0x52, 0x00, 0x0E)
        }
    }

    fun frame(canBus: Boolean, action: NiuPhotoEntryAction): ByteArray =
        bigFrame(COMMAND, field(canBus, action))

    /** Same 5A A5 generic reversible-field framing used by the existing reference. */
    fun bigFrame(command: Int, payload: ByteArray): ByteArray {
        val length = payload.size + 3
        val frame = ByteArray(length + 4)
        frame[0] = 0x5A
        frame[1] = 0xA5.toByte()
        frame[2] = (length ushr 8).toByte()
        frame[3] = length.toByte()
        frame[4] = command.toByte()
        for (index in payload.indices) {
            frame[5 + index] = (payload[index].toInt() + 0x33).toByte()
        }
        var sum = 0
        for (index in 0 until frame.size - 2) sum += frame[index].toInt() and 0xFF
        frame[frame.size - 2] = sum.toByte()
        frame[frame.size - 1] = 0x96.toByte()
        return frame
    }

    fun rejectionMessage(action: NiuPhotoEntryAction, status: Int): String =
        "${action.label} · 仪表返回异常（状态 $status）"

    fun abnormalMessage(action: NiuPhotoEntryAction, code: Int): String =
        "${action.label} · 仪表异常回执 0xC2（代码 $code）"

    fun malformedMessage(action: NiuPhotoEntryAction, reason: String): String =
        "${action.label} · 回执校验失败（$reason）"
}

/**
 * Accumulates a single short 5A A5 reply that may be split across notifications.
 * Other protocol frames (for example image ACKs) are discarded as unrelated and
 * never promote an entry or exit confirmation.
 */
internal class NiuPhotoEntryReplyReader {
    private var pending = ByteArray(0)

    fun reset() {
        pending = ByteArray(0)
    }

    fun accept(bytes: ByteArray): NiuPhotoEntryReply {
        val buffer: ByteArray
        if (pending.isEmpty()) {
            if (bytes.isEmpty()) return NiuPhotoEntryReply.NeedMore
            if ((bytes[0].toInt() and 0xFF) != 0x5A) return NiuPhotoEntryReply.Unrelated
            if (bytes.size > MAX_REPLY_BYTES) return NiuPhotoEntryReply.Unrelated
            buffer = bytes.copyOf()
        } else {
            if (bytes.isEmpty()) return NiuPhotoEntryReply.NeedMore
            if (pending.size + bytes.size > MAX_REPLY_BYTES) {
                pending = ByteArray(0)
                return NiuPhotoEntryReply.Unrelated
            }
            buffer = pending + bytes
        }
        pending = ByteArray(0)
        if ((buffer[0].toInt() and 0xFF) != 0x5A) return NiuPhotoEntryReply.Unrelated
        if (buffer.size >= 2 && (buffer[1].toInt() and 0xFF) != 0xA5) return NiuPhotoEntryReply.Unrelated
        if (buffer.size >= 3 && (buffer[2].toInt() and 0xFF) != 0) return NiuPhotoEntryReply.Unrelated
        if (buffer.size < 5) {
            pending = buffer
            return NiuPhotoEntryReply.NeedMore
        }
        val code = buffer[4].toInt() and 0xFF
        if (code != NiuPhotoEntryFrame.REPLY_COMMAND && code != NiuPhotoEntryFrame.ABNORMAL_COMMAND) {
            return NiuPhotoEntryReply.Unrelated
        }
        if ((buffer[3].toInt() and 0xFF) != 4) {
            return NiuPhotoEntryReply.Malformed("长度无效")
        }
        if (buffer.size < MAX_REPLY_BYTES) {
            pending = buffer
            return NiuPhotoEntryReply.NeedMore
        }
        if ((buffer[7].toInt() and 0xFF) != 0x96) {
            return NiuPhotoEntryReply.Malformed("尾字节无效")
        }
        var sum = 0
        for (index in 0 until MAX_REPLY_BYTES - 2) sum += buffer[index].toInt() and 0xFF
        if (sum.toByte() != buffer[MAX_REPLY_BYTES - 2]) {
            return NiuPhotoEntryReply.Malformed("校验和无效")
        }
        val value = ((buffer[5].toInt() and 0xFF) - 0x33) and 0xFF
        return if (code == NiuPhotoEntryFrame.REPLY_COMMAND) {
            if (value == 0) NiuPhotoEntryReply.Accepted
            else NiuPhotoEntryReply.BusinessRejected(value)
        } else {
            NiuPhotoEntryReply.Abnormal(value)
        }
    }

    private companion object {
        const val MAX_REPLY_BYTES = 8
    }
}
