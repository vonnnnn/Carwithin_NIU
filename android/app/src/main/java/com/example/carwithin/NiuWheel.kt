package com.example.carwithin

/**
 * DB_PNG adapters and v2.1 dashboard notifications share the same rotation codes.
 * Press/hold and every other value are ignored.
 */
internal enum class NiuWheelDirection(val dbAppCmd: Int, val label: String) {
    ZOOM_OUT(1, "缩小"),
    ZOOM_IN(2, "放大"),
    ;

    fun zoomDelta(inverted: Boolean): Int = if ((this == ZOOM_IN) != inverted) 1 else -1

    fun mapZoomStep(current: Int, inverted: Boolean, enabled: Boolean): Int =
        if (enabled) (current + zoomDelta(inverted)).coerceIn(-2, 2) else current

    companion object {
        fun fromDbAppCmd(raw: Int): NiuWheelDirection? =
            entries.firstOrNull { it.dbAppCmd == raw }
    }
}

private val wheelHeader = byteArrayOf(0x5a, 0xa5.toByte(), 0, 8, 2, 0x43, 0x33, 0xb2.toByte(), 0x33)

/** Complete v2.1 ATT notification for field 10 00 7f. Leave other fields to the active transaction. */
internal fun niuWheelNotification(value: ByteArray): NiuWheelDirection? {
    if (value.size != 12 || value[11] != 0x96.toByte()) return null
    if (wheelHeader.indices.any { value[it] != wheelHeader[it] }) return null
    if ((0..9).sumOf { value[it].toInt() }.toByte() != value[10]) return null
    return NiuWheelDirection.fromDbAppCmd(value[9].toInt() - 0x33)
}

/** The dashboard resolves the double click itself. One HID key press is one action. */
internal enum class NiuWheelMediaKey(val title: String, val code: Int) {
    NEXT("下一曲", android.view.KeyEvent.KEYCODE_MEDIA_NEXT),
    PREVIOUS("上一曲", android.view.KeyEvent.KEYCODE_MEDIA_PREVIOUS),
}

internal fun niuWheelDeviceMatches(name: String, selectedName: String?): Boolean {
    val input = name.trim()
    if (input.isEmpty()) return false
    val selected = selectedName?.trim().orEmpty()
    if (selected.isNotEmpty() && input.equals(selected, ignoreCase = true)) return true
    if (!input.startsWith("NIU Link", ignoreCase = true)) return false
    val suffix = Regex("(?i)[0-9a-f]{4}$")
    val expected = suffix.find(selected)?.value
    return expected == null || input.endsWith(expected, ignoreCase = true)
}

internal class NiuWheelMediaPress {
    private var held: Pair<Int, Int>? = null

    fun reset() { held = null }

    fun handle(device: Int, key: Int, down: Boolean, repeat: Int, deliver: () -> Boolean): Boolean {
        val id = device to key
        if (!down) {
            if (held != id) return false
            reset()
            return true
        }
        if (repeat != 0) return held == id
        if (!deliver()) return false
        held = id
        return true
    }
}

internal enum class NiuWheelOutcome {
    APPLIED,
    IGNORED_COMMAND,
    DISABLED,
    NOT_BOUND,
    NOT_READY,
}

internal data class NiuWheelResult(
    val outcome: NiuWheelOutcome,
    val direction: NiuWheelDirection? = null,
    val message: String = "",
)

/** Supplied by an authorized in-process adapter; there is no default implementation. */
internal interface NiuAuthorizedWheelSession {
    fun isReady(): Boolean
    fun stop()
}

/** Borrow the existing BLE grant for one synchronous event. Never own or stop the link. */
internal class NiuLiveWheelSession(private val current: () -> Boolean) : NiuAuthorizedWheelSession {
    override fun isReady() = current()
    override fun stop() = Unit
}

/** Sink installed by the projection service so an adapter can deliver typed events. */
internal interface NiuWheelCommandSink {
    fun bindSession(session: NiuAuthorizedWheelSession)
    fun unbindSession()
    fun submit(rawDbAppCmd: Int): NiuWheelResult
}

/** Only the CarLife control channel consumes these actions. Map zoom is handled separately. */
internal class NiuWheelIntegration(
    enabled: Boolean,
    inverted: Boolean,
    private val send: (BarGesture) -> Boolean,
) : NiuWheelCommandSink {
    @Volatile var enabled = enabled
        private set
    @Volatile private var inverted = inverted

    fun update(enabled: Boolean, inverted: Boolean) {
        this.inverted = inverted
        this.enabled = enabled
    }

    private var session: NiuAuthorizedWheelSession? = null
    private var stopped = false

    override fun bindSession(session: NiuAuthorizedWheelSession) {
        if (!stopped) this.session = session
    }

    override fun unbindSession() {
        session = null
    }

    override fun submit(rawDbAppCmd: Int) = submit(rawDbAppCmd, session)

    fun submit(rawDbAppCmd: Int, active: NiuAuthorizedWheelSession?): NiuWheelResult {
        val direction = NiuWheelDirection.fromDbAppCmd(rawDbAppCmd)
            ?: return NiuWheelResult(NiuWheelOutcome.IGNORED_COMMAND)
        if (!enabled) return NiuWheelResult(NiuWheelOutcome.DISABLED, direction)
        if (stopped || active == null) return NiuWheelResult(NiuWheelOutcome.NOT_BOUND, direction)
        if (!runCatching { active.isReady() }.getOrDefault(false)) {
            return NiuWheelResult(NiuWheelOutcome.NOT_READY, direction)
        }
        val gesture = if (direction.zoomDelta(inverted) > 0) BarGesture.PLUS else BarGesture.MINUS
        return NiuWheelResult(if (send(gesture)) NiuWheelOutcome.APPLIED else NiuWheelOutcome.NOT_READY, direction)
    }

    fun stop() {
        stopped = true
        session?.let { runCatching { it.stop() } }
        session = null
    }
}
