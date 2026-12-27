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

    /** Existing CarLife mapping uses PLUS/MINUS with the same direction inversion. */
    fun carLifeGesture(inverted: Boolean): BarGesture =
        if (zoomDelta(inverted) > 0) BarGesture.PLUS else BarGesture.MINUS

    companion object {
        fun fromDbAppCmd(raw: Int): NiuWheelDirection? =
            entries.firstOrNull { it.dbAppCmd == raw }
    }
}

internal sealed interface NiuWheelRotationOutput {
    data class Single(val gesture: BarGesture) : NiuWheelRotationOutput
    data class Double(val gesture: BarGesture) : NiuWheelRotationOutput
}

/**
 * Distinguishes a deliberate two-step rotation in one direction from continuous
 * spinning, long pauses and mixed directions. Callers schedule [deadlineMs] and
 * feed [tick] when it fires.
 */
internal class NiuWheelDoubleRotationRecognizer(
    private val stepWindowMs: Long = 450L,
    private val confirmWindowMs: Long = 450L,
    private val burstWindowMs: Long = 450L,
) {
    private sealed interface State {
        data object Idle : State
        data class First(val gesture: BarGesture, val at: Long) : State
        data class Second(val gesture: BarGesture, val at: Long) : State
        data class Multi(val gesture: BarGesture, val at: Long) : State
    }
    private var state: State = State.Idle

    val deadlineMs: Long?
        get() = when (val current = state) {
            is State.First -> current.at + stepWindowMs
            is State.Second -> current.at + confirmWindowMs
            else -> null
        }

    fun reset() { state = State.Idle }

    fun input(gesture: BarGesture, nowMs: Long): List<NiuWheelRotationOutput> {
        require(gesture == BarGesture.PLUS || gesture == BarGesture.MINUS)
        return when (val current = state) {
            State.Idle -> {
                state = State.First(gesture, nowMs)
                emptyList()
            }
            is State.First -> {
                if (gesture == current.gesture && nowMs >= current.at && nowMs - current.at <= stepWindowMs) {
                    state = State.Second(gesture, nowMs)
                    emptyList()
                } else {
                    state = State.First(gesture, nowMs)
                    listOf(NiuWheelRotationOutput.Single(current.gesture))
                }
            }
            is State.Second -> {
                if (nowMs >= current.at && nowMs - current.at <= confirmWindowMs) {
                    state = if (gesture == current.gesture) {
                        State.Multi(gesture, nowMs)
                    } else {
                        State.First(gesture, nowMs)
                    }
                    listOf(
                        NiuWheelRotationOutput.Single(current.gesture),
                        NiuWheelRotationOutput.Single(current.gesture),
                    )
                } else {
                    state = State.Idle
                    listOf(NiuWheelRotationOutput.Double(current.gesture)) + input(gesture, nowMs)
                }
            }
            is State.Multi -> {
                if (nowMs >= current.at && nowMs - current.at <= burstWindowMs) {
                    state = State.Multi(gesture, nowMs)
                    listOf(NiuWheelRotationOutput.Single(gesture))
                } else {
                    state = State.First(gesture, nowMs)
                    emptyList()
                }
            }
        }
    }

    fun tick(nowMs: Long): List<NiuWheelRotationOutput> = when (val current = state) {
        is State.First -> {
            if (nowMs - current.at >= stepWindowMs) {
                state = State.Idle
                listOf(NiuWheelRotationOutput.Single(current.gesture))
            } else emptyList()
        }
        is State.Second -> {
            if (nowMs - current.at >= confirmWindowMs) {
                state = State.Idle
                listOf(NiuWheelRotationOutput.Double(current.gesture))
            } else emptyList()
        }
        State.Idle, is State.Multi -> emptyList()
    }
}

internal enum class NiuWheelField(val title: String, val bytes: String) {
    ORDINARY("普通 U16 10 00 7F", "10 00 7F"),
    CAN("CAN U16 05 00 38", "05 00 38"),
    NXT_HYPER_COMPAT("NXT Hyper v20 兼容帧", ""),
}

internal enum class NiuWheelConnectionDisplay { CONNECTED, DISCONNECTED, CONNECTING, UNKNOWN }

internal enum class NiuWheelNotificationDisplay {
    LISTENING, OFF, SUBSCRIBING, STOPPING, ERROR, TIMEOUT, NOT_CONNECTED, UNKNOWN,
}

internal enum class NiuWheelBusDisplay { CAN, ORDINARY, UNKNOWN }

/** Structured, locale-independent live status for UI rendering; raw text stays diagnostic-only. */
internal data class NiuWheelLiveStatusDisplay(
    val connection: NiuWheelConnectionDisplay = NiuWheelConnectionDisplay.UNKNOWN,
    val notification: NiuWheelNotificationDisplay = NiuWheelNotificationDisplay.UNKNOWN,
    val protocolVersion: Int? = null,
    val bus: NiuWheelBusDisplay = NiuWheelBusDisplay.UNKNOWN,
) {
    internal fun displayText(): String {
        val connectionText = NiuLoc.pick(
            when (connection) {
                NiuWheelConnectionDisplay.CONNECTED -> "已连接"
                NiuWheelConnectionDisplay.DISCONNECTED -> "未连接"
                NiuWheelConnectionDisplay.CONNECTING -> "连接中"
                NiuWheelConnectionDisplay.UNKNOWN -> "未知"
            },
            when (connection) {
                NiuWheelConnectionDisplay.CONNECTED -> "Connected"
                NiuWheelConnectionDisplay.DISCONNECTED -> "Not connected"
                NiuWheelConnectionDisplay.CONNECTING -> "Connecting"
                NiuWheelConnectionDisplay.UNKNOWN -> "Unknown"
            },
        )
        val notificationText = when (notification) {
            NiuWheelNotificationDisplay.LISTENING -> NiuLoc.pick("监听中", "Listening")
            NiuWheelNotificationDisplay.OFF -> NiuLoc.pick("未开启", "Not enabled")
            NiuWheelNotificationDisplay.SUBSCRIBING -> NiuLoc.pick("订阅中", "Subscribing")
            NiuWheelNotificationDisplay.STOPPING -> NiuLoc.pick("停止中", "Stopping")
            NiuWheelNotificationDisplay.ERROR -> NiuLoc.pick("错误", "Error")
            NiuWheelNotificationDisplay.TIMEOUT -> NiuLoc.pick("超时", "Timed out")
            NiuWheelNotificationDisplay.NOT_CONNECTED -> NiuLoc.pick("未连接", "Not connected")
            NiuWheelNotificationDisplay.UNKNOWN -> NiuLoc.pick("未知", "Unknown")
        }
        val gatt = protocolVersion?.let { "v$it" } ?: NiuLoc.pick("未知", "Unknown")
        val busText = when (bus) {
            NiuWheelBusDisplay.CAN -> "CAN"
            NiuWheelBusDisplay.ORDINARY -> NiuLoc.pick("普通", "Normal")
            NiuWheelBusDisplay.UNKNOWN -> NiuLoc.pick("未知", "Unknown")
        }
        val notificationLabel = NiuLoc.pick("通知", "Notification")
        val busLabel = NiuLoc.pick("总线", "Bus")
        return "$connectionText · $notificationLabel $notificationText · GATT $gatt · $busLabel $busText"
    }
}

internal data class NiuWheelFrame(
    val field: NiuWheelField,
    val direction: NiuWheelDirection,
)

private val wheelHeader = byteArrayOf(0x5a, 0xa5.toByte(), 0, 8, 2)
private val ordinaryPrefix = byteArrayOf(0x43, 0x33, 0xb2.toByte(), 0x33)
private val canPrefix = byteArrayOf(0x38, 0x33, 0x6b, 0x33)
private val nxtHyperClockwiseCompatFrame = byteArrayOf(
    0x01, 0x22, 0x00, 0x7C, 0xE7.toByte(), 0xA9.toByte(), 0x55, 0xAF.toByte(), 0x0F, 0xBE.toByte(),
    0x37, 0xB4.toByte(), 0x0F, 0xA3.toByte(), 0x40, 0x0D, 0x3C, 0x81.toByte(), 0xB3.toByte(), 0x5A,
)
private val nxtHyperCounterClockwiseCompatFrame = byteArrayOf(
    0x01, 0x22, 0x00, 0x50, 0xC2.toByte(), 0x7C, 0x41, 0x27, 0xD3.toByte(), 0xA8.toByte(),
    0x39, 0xC0.toByte(), 0xC2.toByte(), 0x86.toByte(), 0x10, 0x7D, 0x8E.toByte(), 0x55, 0x37, 0x7C,
)

/** Complete v2/v2.1 ATT notification for field 10 00 7F (ordinary) or 05 00 38 (CAN). */
internal fun niuWheelFrame(value: ByteArray): NiuWheelFrame? {
    if (value.size != 12 || value[11] != 0x96.toByte()) return null
    if (wheelHeader.indices.any { value[it] != wheelHeader[it] }) return null
    val field = when {
        ordinaryPrefix.indices.all { value[5 + it] == ordinaryPrefix[it] } -> NiuWheelField.ORDINARY
        canPrefix.indices.all { value[5 + it] == canPrefix[it] } -> NiuWheelField.CAN
        else -> return null
    }
    if ((0..9).sumOf { value[it].toInt() }.toByte() != value[10]) return null
    val direction = NiuWheelDirection.fromDbAppCmd(value[9].toInt() - 0x33) ?: return null
    return NiuWheelFrame(field, direction)
}

/**
 * Optional NXT Hyper v20 compatibility recognizer: two exact 20-byte frames only.
 * Shared headers, truncation, extra bytes and any single-byte change (even with a
 * recomputed-looking trailing byte) never match. Callers must also pass the opt-in
 * scope/session gate before consuming a match.
 */
internal fun niuWheelCompatibilityFrame(value: ByteArray): NiuWheelFrame? {
    if (value.size != 20) return null
    val direction = when {
        value.contentEquals(nxtHyperClockwiseCompatFrame) -> NiuWheelDirection.ZOOM_IN
        value.contentEquals(nxtHyperCounterClockwiseCompatFrame) -> NiuWheelDirection.ZOOM_OUT
        else -> return null
    }
    return NiuWheelFrame(NiuWheelField.NXT_HYPER_COMPAT, direction)
}

/** Pure scope gate for the experimental compatibility recognizer. */
internal fun niuWheelCompatibilityAllowed(
    model: InstrumentModel,
    settings: NiuSettings,
    protocolVersion: Int?,
    authorizedAuxiliary: Boolean,
): Boolean = model == InstrumentModel.NIU_NXT_HYPER &&
    protocolVersion == 20 &&
    authorizedAuxiliary &&
    ((settings.phoneHotspotCapture && settings.connectionMode == NiuConnectionMode.PHONE_HOTSPOT) ||
        (settings.connectionMode == NiuConnectionMode.DASHBOARD_WIFI && !settings.dashboardCompatibility)) &&
    settings.wheelZoomEnabled &&
    settings.wheelCompatibilityEnabled

/** Result of routing one already-decoded wheel rotation for NIU Bluetooth image projection. */
internal sealed interface NiuBleWheelDispatch {
    data object Ignored : NiuBleWheelDispatch
    data class MapZoom(val nextStep: Int) : NiuBleWheelDispatch
    data class CarLife(val gesture: BarGesture) : NiuBleWheelDispatch
}

internal fun niuBleDispatchWheel(
    direction: NiuWheelDirection,
    settings: NiuBleWheelSettings,
    sessionReady: Boolean,
    mapActive: Boolean,
    mapZoomEnabled: Boolean,
    mapStep: Int,
    carLifeActive: Boolean,
): NiuBleWheelDispatch {
    if (!settings.wheelZoomEnabled || !sessionReady) return NiuBleWheelDispatch.Ignored
    if (mapActive) {
        val next = direction.mapZoomStep(mapStep, settings.wheelInvert, mapZoomEnabled)
        return if (next == mapStep) NiuBleWheelDispatch.Ignored else NiuBleWheelDispatch.MapZoom(next)
    }
    if (carLifeActive) return NiuBleWheelDispatch.CarLife(direction.carLifeGesture(settings.wheelInvert))
    return NiuBleWheelDispatch.Ignored
}

/** Leave other fields to the active transaction. */
internal fun niuWheelNotification(value: ByteArray): NiuWheelDirection? = niuWheelFrame(value)?.direction

/** Ephemeral capture of real notifications. UI preview is bounded; manual export keeps the full session. Local tests never call this. */
internal object NiuWheelCapture {
    private const val PREVIEW_CAPACITY = 200
    private data class SessionRecord(val line: String, val payload: ByteArray?)
    @Volatile private var capturing = false
    val isCapturing: Boolean get() = capturing
    private var zoomIn = 0
    private var zoomOut = 0
    private var unknown = 0
    private var connected: Boolean? = null
    private var connectionLabel: String? = null
    private var notificationState = "未知"
    private var protocolVersion: Int? = null
    private var canBus: Boolean? = null
    private var statusSourceId = 0
    private val entries = ArrayDeque<String>()
    private val sessionRecords = ArrayList<SessionRecord>()
    private val hexTable = Array(256) { String.format(java.util.Locale.ROOT, "%02X", it) }
    private val time = java.text.SimpleDateFormat("HH:mm:ss.SSS", java.util.Locale.ROOT)
    @Volatile var version = 0L
        private set

    private fun liveStatusLocked(): String {
        val connection = connectionLabel ?: when (connected) {
            true -> "已连接"
            false -> "未连接"
            null -> "未知"
        }
        val gatt = protocolVersion?.let { "v$it" } ?: "未知"
        val bus = canBus?.let { if (it) "CAN" else "普通" } ?: "未知"
        return "$connection · 通知 $notificationState · GATT $gatt · 总线 $bus"
    }

    private fun liveStatusDisplayLocked(): NiuWheelLiveStatusDisplay {
        val connectionDisplay = when (connectionLabel) {
            "已连接" -> NiuWheelConnectionDisplay.CONNECTED
            "未连接" -> NiuWheelConnectionDisplay.DISCONNECTED
            "连接中" -> NiuWheelConnectionDisplay.CONNECTING
            "未知" -> NiuWheelConnectionDisplay.UNKNOWN
            null -> when (connected) {
                true -> NiuWheelConnectionDisplay.CONNECTED
                false -> NiuWheelConnectionDisplay.DISCONNECTED
                null -> NiuWheelConnectionDisplay.UNKNOWN
            }
            else -> NiuWheelConnectionDisplay.UNKNOWN
        }
        val notificationDisplay = when (notificationState) {
            "监听中", "LISTENING" -> NiuWheelNotificationDisplay.LISTENING
            "未开启", "OFF" -> NiuWheelNotificationDisplay.OFF
            "订阅中", "SUBSCRIBING" -> NiuWheelNotificationDisplay.SUBSCRIBING
            "停止中", "STOPPING" -> NiuWheelNotificationDisplay.STOPPING
            "错误", "ERROR" -> NiuWheelNotificationDisplay.ERROR
            "超时", "TIMEOUT" -> NiuWheelNotificationDisplay.TIMEOUT
            "未连接" -> NiuWheelNotificationDisplay.NOT_CONNECTED
            else -> NiuWheelNotificationDisplay.UNKNOWN
        }
        return NiuWheelLiveStatusDisplay(
            connection = connectionDisplay,
            notification = notificationDisplay,
            protocolVersion = protocolVersion,
            bus = canBus?.let { if (it) NiuWheelBusDisplay.CAN else NiuWheelBusDisplay.ORDINARY }
                ?: NiuWheelBusDisplay.UNKNOWN,
        )
    }

    @Synchronized fun liveStatusText(): String = liveStatusLocked()

    /** Live status updates even while capture is stopped; connected owner wins over idle pages. */
    @Synchronized fun updateStatus(
        connected: Boolean?,
        notificationState: String,
        protocolVersion: Int?,
        canBus: Boolean?,
        sourceId: Int = 0,
        connectionLabel: String? = null,
    ) {
        if (sourceId != 0) {
            if (statusSourceId != 0 && statusSourceId != sourceId && connected != true &&
                this.connected == true) return
            statusSourceId = sourceId
        }
        val previous = liveStatusLocked()
        this.connected = connected
        this.connectionLabel = connectionLabel
        this.notificationState = notificationState
        this.protocolVersion = protocolVersion
        this.canBus = canBus
        val updated = liveStatusLocked()
        if (updated == previous) return
        if (capturing) append("${time.format(java.util.Date())} 状态：$updated")
        version++
    }

    @Synchronized fun start() {
        capturing = true
        zoomIn = 0
        zoomOut = 0
        unknown = 0
        entries.clear()
        sessionRecords.clear()
        append("${time.format(java.util.Date())} 开始抓取 · 当前状态：${liveStatusLocked()}")
        version++
    }

    @Synchronized fun stop() {
        if (!capturing) return
        append("${time.format(java.util.Date())} 停止抓取 · 当前状态：${liveStatusLocked()}")
        capturing = false
        version++
    }

    @Synchronized fun record(
        value: ByteArray,
        protocolVersion: Int?,
        canBus: Boolean?,
        notificationState: String,
        compatibilityEligible: Boolean = false,
        at: Long = System.currentTimeMillis(),
    ) {
        if (!capturing) return
        val stamp = time.format(java.util.Date(at))
        if (protocolVersion != null) this.protocolVersion = protocolVersion
        if (canBus != null) this.canBus = canBus
        val protocol = protocolVersion?.let { "v$it" } ?: "未知"
        val bus = canBus?.let { if (it) "CAN" else "普通" } ?: "未知"
        val frame = niuWheelFrame(value) ?: if (compatibilityEligible) {
            niuWheelCompatibilityFrame(value)
        } else null
        if (frame != null) {
            when (frame.direction) {
                NiuWheelDirection.ZOOM_IN -> zoomIn++
                NiuWheelDirection.ZOOM_OUT -> zoomOut++
            }
            append("$stamp ${frame.direction.label} · 字段 ${frame.field.title} · 值 ${frame.direction.dbAppCmd} · 协议 GATT $protocol · 总线 $bus · 通知 $notificationState · ${value.size} 字节", value)
        } else {
            unknown++
            val candidate = value.size >= 5 && wheelHeader.indices.all { value[it] == wheelHeader[it] }
            val type = if (candidate) "魔术轮候选帧（校验失败或未知值）" else "未知通知"
            append("$stamp 未知通知 · 类型 $type · 长度 ${value.size} 字节 · 协议 GATT $protocol · 总线 $bus · 通知 $notificationState", value)
        }
        version++
    }

    @Synchronized fun snapshot(): NiuWheelCaptureSnapshot = NiuWheelCaptureSnapshot(
        capturing = capturing,
        zoomIn = zoomIn,
        zoomOut = zoomOut,
        unknown = unknown,
        entries = entries.toList(),
        capacity = PREVIEW_CAPACITY,
        version = version,
        liveStatus = liveStatusLocked(),
        liveStatusDisplay = liveStatusDisplayLocked(),
    )

    @Synchronized fun exportText(): String {
        val snapshotCapturing = capturing
        val lines = mutableListOf(
            NiuLoc.tr("CarWithin 魔术轮抓取"),
            NiuLoc.tr("说明：仅在手动抓取期间记录真实蓝牙通知。本机测试按钮不计入。导出包含本次手动抓取的全部通知及完整原始字节（HEX），可能含敏感信息，请仅在私密环境查看和分享。"),
            NiuLoc.tr("状态：") + NiuLoc.tr(if (snapshotCapturing) "抓取中（截至点击导出的快照）" else "已停止"),
            NiuLoc.template("连接状态：{1}", liveStatusLocked()),
            NiuLoc.template("计数：放大 {1} · 缩小 {2} · 未知通知 {3}", zoomIn, zoomOut, unknown),
            NiuLoc.tr("条目（完整会话导出）："),
        )
        var notificationCount = 0
        var totalBytes = 0
        if (sessionRecords.isEmpty()) {
            lines.add(NiuLoc.tr("（暂无）"))
        } else {
            for (record in sessionRecords) {
                val payload = record.payload
                if (payload != null) {
                    notificationCount++
                    totalBytes += payload.size
                    lines.add(record.line + " · HEX: " + hexText(payload))
                } else {
                    lines.add(record.line)
                }
            }
        }
        lines.add(NiuLoc.template("EOF · 通知 {1} 条 · 原始字节 {2} 字节", notificationCount, totalBytes))
        return lines.joinToString("\n")
    }

    private fun hexText(value: ByteArray): String {
        if (value.isEmpty()) return ""
        val out = StringBuilder(value.size * 3 - 1)
        for (index in value.indices) {
            if (index > 0) out.append(' ')
            out.append(hexTable[value[index].toInt() and 0xFF])
        }
        return out.toString()
    }

    @Synchronized internal fun resetForTest() {
        capturing = false
        zoomIn = 0
        zoomOut = 0
        unknown = 0
        connected = null
        connectionLabel = null
        notificationState = "未知"
        protocolVersion = null
        canBus = null
        statusSourceId = 0
        entries.clear()
        sessionRecords.clear()
        version++
    }

    private fun append(line: String, payload: ByteArray? = null) {
        if (entries.size >= PREVIEW_CAPACITY) entries.removeFirst()
        entries.addLast(line)
        sessionRecords.add(SessionRecord(line, payload?.copyOf()))
    }
}

internal data class NiuWheelCaptureSnapshot(
    val capturing: Boolean,
    val zoomIn: Int,
    val zoomOut: Int,
    val unknown: Int,
    val entries: List<String>,
    val capacity: Int,
    val version: Long,
    val liveStatus: String = "未知 · 通知 未知 · GATT 未知 · 总线 未知",
    val liveStatusDisplay: NiuWheelLiveStatusDisplay = NiuWheelLiveStatusDisplay(),
)

private fun niuWheelAuxiliaryBaseEligible(
    usesNiu: Boolean,
    outputRunning: Boolean,
    connectionMode: NiuConnectionMode?,
    dashboardCompatibility: Boolean,
    wheelEnabled: Boolean,
    otherBleSessionActive: Boolean,
    setupBleActive: Boolean,
    independentNavigationActive: Boolean = false,
    testPattern: Boolean = false,
): Boolean = usesNiu && !testPattern && (outputRunning || independentNavigationActive) &&
    connectionMode == NiuConnectionMode.DASHBOARD_WIFI &&
    !dashboardCompatibility && wheelEnabled &&
    !otherBleSessionActive && !setupBleActive

/** Plain instrument Wi-Fi only: optional BLE wheel link must never conflict or write config. */
internal fun niuWheelAuxiliaryEligible(
    usesNiu: Boolean,
    outputRunning: Boolean,
    connectionMode: NiuConnectionMode?,
    dashboardCompatibility: Boolean,
    wheelEnabled: Boolean,
    selectedPresetDigest: String?,
    currentVehicleDigest: String?,
    otherBleSessionActive: Boolean,
    setupBleActive: Boolean,
    independentNavigationActive: Boolean = false,
    testPattern: Boolean = false,
): Boolean = niuWheelAuxiliaryBaseEligible(
    usesNiu = usesNiu,
    outputRunning = outputRunning,
    connectionMode = connectionMode,
    dashboardCompatibility = dashboardCompatibility,
    wheelEnabled = wheelEnabled,
    otherBleSessionActive = otherBleSessionActive,
    setupBleActive = setupBleActive,
    independentNavigationActive = independentNavigationActive,
    testPattern = testPattern,
) && selectedPresetDigest != null && currentVehicleDigest != null &&
    selectedPresetDigest == currentVehicleDigest

internal enum class NiuWheelAuxiliaryBlocker(val message: String) {
    NO_CREDENTIALS("魔术轮蓝牙：缺少已保存的车辆凭据，跳过辅助连接；Wi-Fi 投屏继续"),
    NO_PRESET("魔术轮蓝牙：未选择蓝牙预设，跳过辅助连接；Wi-Fi 投屏继续"),
    PRESET_MISMATCH("魔术轮蓝牙：所选蓝牙预设与当前车辆不匹配，跳过辅助连接；Wi-Fi 投屏继续"),
}

/** Explains why an otherwise eligible wheel link cannot auto-connect. */
internal fun niuWheelAuxiliaryBlockReason(
    usesNiu: Boolean,
    outputRunning: Boolean,
    connectionMode: NiuConnectionMode?,
    dashboardCompatibility: Boolean,
    wheelEnabled: Boolean,
    selectedPresetDigest: String?,
    currentVehicleDigest: String?,
    otherBleSessionActive: Boolean,
    setupBleActive: Boolean,
    independentNavigationActive: Boolean = false,
    testPattern: Boolean = false,
): NiuWheelAuxiliaryBlocker? {
    if (!niuWheelAuxiliaryBaseEligible(
            usesNiu = usesNiu,
            outputRunning = outputRunning,
            connectionMode = connectionMode,
            dashboardCompatibility = dashboardCompatibility,
            wheelEnabled = wheelEnabled,
            otherBleSessionActive = otherBleSessionActive,
            setupBleActive = setupBleActive,
            independentNavigationActive = independentNavigationActive,
            testPattern = testPattern,
        )
    ) return null
    return when {
        currentVehicleDigest == null -> NiuWheelAuxiliaryBlocker.NO_CREDENTIALS
        selectedPresetDigest == null -> NiuWheelAuxiliaryBlocker.NO_PRESET
        selectedPresetDigest != currentVehicleDigest -> NiuWheelAuxiliaryBlocker.PRESET_MISMATCH
        else -> null
    }
}

/** Emits one message per changed cause; null means ineligible for other reasons or ready. */
internal class NiuWheelAuxiliaryDiagnosticGate {
    private var last: NiuWheelAuxiliaryBlocker? = null

    @Synchronized
    fun update(blocker: NiuWheelAuxiliaryBlocker?): String? {
        if (blocker == null) {
            last = null
            return null
        }
        if (last == blocker) return null
        last = blocker
        return blocker.message
    }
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
        val gesture = direction.carLifeGesture(inverted)
        return NiuWheelResult(if (send(gesture)) NiuWheelOutcome.APPLIED else NiuWheelOutcome.NOT_READY, direction)
    }

    fun stop() {
        stopped = true
        session?.let { runCatching { it.stop() } }
        session = null
    }
}
