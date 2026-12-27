package com.example.carwithin

import java.util.Locale

/**
 * Local-only navigation semantics for the NIU Bluetooth tester.
 *
 * These are semantic field names, not wire commands. No packet layout, encryption or
 * vehicle authorization is defined here. An authorized adapter derives its own family and
 * compact/full capability; the local picker never changes a real session.
 */
internal enum class NiuNavigationFamily(val title: String) {
    DB_PNG_V3("DB_PNG_V3"),
    DB_K_PNG_V3("DB_K_PNG_V3"),
    ECU_PNG_V4("ECU_PNG_V4"),
    ;
}

internal data class NiuNavigationFieldNames(
    val turn: String,
    val distance: String,
    val rate: String,
    val remainMileage: String,
    val remainMin: String,
    val name: String,
)

internal fun niuNavigationFields(family: NiuNavigationFamily): NiuNavigationFieldNames = when (family) {
    NiuNavigationFamily.DB_PNG_V3 -> NiuNavigationFieldNames(
        turn = "db_navigation_text_turn_information",
        distance = "db_navigation_distance",
        rate = "db_navigation_rate",
        remainMileage = "db_navigation_remain_mileage",
        remainMin = "db_navigation_remain_min",
        name = "db_navigation_name",
    )
    NiuNavigationFamily.DB_K_PNG_V3 -> NiuNavigationFieldNames(
        turn = "db_k_navigation_turn",
        distance = "db_k_navigation_distance",
        rate = "db_navigation_rate",
        remainMileage = "db_k_navigation_remain_mileage",
        remainMin = "db_k_navigation_remain_min",
        name = "db_navigation_name",
    )
    NiuNavigationFamily.ECU_PNG_V4 -> NiuNavigationFieldNames(
        turn = "ecu_db_navigation_turn",
        distance = "ecu_db_navigation_distance",
        rate = "ecu_db_navigation_rate",
        remainMileage = "ecu_db_navigation_remain_mileage",
        remainMin = "ecu_db_navigation_remain_min",
        name = "db_navigation_name",
    )
}

internal enum class NiuNavigationTurn(val code: Int, val label: String) {
    ARRIVED(0, "已到达"),
    STRAIGHT(1, "直行"),
    LEFT(2, "左转"),
    RIGHT(3, "右转"),
    SLIGHT_LEFT(4, "左前方"),
    SLIGHT_RIGHT(5, "右前方"),
    LEFT_BACK(6, "左后方"),
    RIGHT_BACK(7, "右后方"),
    UTURN(8, "掉头"),
    WAYPOINT(10, "到达途经点"),
    ENTER_ROUNDABOUT(11, "进入环岛"),
    EXIT_ROUNDABOUT(12, "驶出环岛"),
    SERVICE_AREA(13, "到达服务区"),
    TOLLGATE(14, "到达收费站"),
    ARRIVE(15, "到达目的地"),
    TUNNEL(16, "进入隧道"),
    CROSSWALK(17, "通过人行横道"),
    CONTINUE_STRAIGHT(19, "继续直行"),
    ROUNDABOUT_LEFT(20, "环岛左转"),
    ROUNDABOUT_RIGHT(21, "环岛右转"),
    ROUNDABOUT_STRAIGHT(22, "环岛直行"),
    ROUNDABOUT_UTURN(23, "环岛掉头"),
    ENTER_ROUNDABOUT_LEFT(24, "进入环岛"),
    EXIT_ROUNDABOUT_LEFT(25, "驶出环岛"),
    RIGHT_UTURN(26, "右转掉头"),
    ROUNDABOUT_LEFT_V2(27, "环岛左转"),
    ROUNDABOUT_RIGHT_V2(28, "环岛右转"),
    ROUNDABOUT_STRAIGHT_V2(29, "环岛直行"),
    ROUNDABOUT_UTURN_V2(30, "环岛掉头"),
    UNKNOWN(99, "未知"),
    ;
    companion object {
        fun fromCode(code: Int): NiuNavigationTurn? = entries.firstOrNull { it.code == code }
    }
}

internal data class NiuNavigationInput(
    val turnCode: Int,
    val remainingMetres: Int,
    val totalMetres: Int = 0,
    val etaHour: Int = 0,
    val etaMinute: Int = 0,
    val nextRoad: String = "",
)

internal data class NiuNavigationPreview(
    val family: NiuNavigationFamily,
    val compact: Boolean,
    val turn: NiuNavigationTurn,
    val remainingMetres: Int,
    val progressPercent: Int,
    val remainDecametres: Int,
    val etaEncoded: Int,
    val etaLabel: String,
    val nextRoad: String,
    val nextRoadBytes: Int,
    val fields: NiuNavigationFieldNames,
) {
    val fieldCount: Int get() = if (compact) 2 else 6

    fun summary(): String = buildString {
        append(fields.turn).append("=${turn.code}（${NiuLoc.tr(turn.label)}）")
        append(" · ").append(fields.distance).append("=$remainingMetres m")
        if (!compact) {
            append(" · ").append(fields.rate).append("=$progressPercent%")
            append(" · ").append(fields.remainMileage).append("=$remainDecametres dam")
            append(" · ").append(fields.remainMin).append("=0x")
                .append(etaEncoded.toString(16).uppercase(Locale.ROOT).padStart(4, '0'))
                .append("（$etaLabel）")
            append(" · ").append(fields.name).append("=\"$nextRoad\"（$nextRoadBytes/32 B）")
        }
    }
}

internal sealed interface NiuNavigationAssembly {
    data class Success(val preview: NiuNavigationPreview) : NiuNavigationAssembly
    data class Failure(val reason: String) : NiuNavigationAssembly
}

/** Truncates on a UTF-8 boundary so a multi-byte code point is never split. */
internal fun niuNavigationTruncateUtf8(text: String, maxBytes: Int = 32): String {
    if (maxBytes <= 0 || text.isEmpty()) return ""
    val builder = StringBuilder()
    var used = 0
    var index = 0
    while (index < text.length) {
        val codePoint = text.codePointAt(index)
        val chars = Character.charCount(codePoint)
        val bytes = String(Character.toChars(codePoint)).toByteArray(Charsets.UTF_8).size
        if (used + bytes > maxBytes) break
        builder.appendCodePoint(codePoint)
        used += bytes
        index += chars
    }
    return builder.toString()
}

internal fun niuNavigationAssemble(
    family: NiuNavigationFamily,
    input: NiuNavigationInput,
    compact: Boolean,
): NiuNavigationAssembly {
    val turn = NiuNavigationTurn.fromCode(input.turnCode)
        ?: return NiuNavigationAssembly.Failure("转向码无效：支持官方转向码 0–8、10–17、19–30 和 99（1 直行、2 左转、3 右转等）。")
    if (input.remainingMetres < 0 || input.remainingMetres > 9_999_999) {
        return NiuNavigationAssembly.Failure("剩余距离需在 0–9999999 米之间。")
    }
    if (!compact) {
        if (input.totalMetres < 0 || input.totalMetres > 9_999_999) {
            return NiuNavigationAssembly.Failure("全程距离需在 0–9999999 米之间。")
        }
        if (input.totalMetres in 1..input.remainingMetres - 1) {
            return NiuNavigationAssembly.Failure("剩余距离不能大于全程距离。")
        }
        if (input.etaHour !in 0..23 || input.etaMinute !in 0..59) {
            return NiuNavigationAssembly.Failure("ETA 需为 0–23 时、0–59 分。")
        }
    }
    val road = niuNavigationTruncateUtf8(input.nextRoad, 32)
    val roadBytes = road.toByteArray(Charsets.UTF_8).size
    val progress = if (input.totalMetres <= 0) 0 else {
        ((input.totalMetres - input.remainingMetres).toLong() * 100L / input.totalMetres)
            .toInt().coerceIn(0, 100)
    }
    val eta = (input.etaHour shl 8) or input.etaMinute
    return NiuNavigationAssembly.Success(
        NiuNavigationPreview(
            family = family,
            compact = compact,
            turn = turn,
            remainingMetres = input.remainingMetres,
            progressPercent = progress,
            remainDecametres = input.remainingMetres / 10,
            etaEncoded = eta,
            etaLabel = String.format(Locale.ROOT, "%02d:%02d", input.etaHour, input.etaMinute),
            nextRoad = road,
            nextRoadBytes = roadBytes,
            fields = niuNavigationFields(family),
        ),
    )
}

/** Local diagnostics deliberately exercise the real assembly and validation path. */
internal enum class NiuNavigationFixture { SUCCESS, FAILURE, TIMEOUT }

internal sealed interface NiuNavigationDiagnostic {
    data class Success(val preview: NiuNavigationPreview) : NiuNavigationDiagnostic
    data class Failure(val reason: String) : NiuNavigationDiagnostic
    data object Timeout : NiuNavigationDiagnostic
}

internal fun niuNavigationDiagnostic(
    family: NiuNavigationFamily,
    input: NiuNavigationInput,
    compact: Boolean,
    fixture: NiuNavigationFixture,
): NiuNavigationDiagnostic = when (fixture) {
    NiuNavigationFixture.TIMEOUT -> NiuNavigationDiagnostic.Timeout
    NiuNavigationFixture.FAILURE -> NiuNavigationDiagnostic.Failure(
        (niuNavigationAssemble(family, input.copy(turnCode = 9), compact)
            as? NiuNavigationAssembly.Failure)?.reason ?: "本地失败夹具",
    )
    NiuNavigationFixture.SUCCESS -> when (val result = niuNavigationAssemble(family, input, compact)) {
        is NiuNavigationAssembly.Success -> NiuNavigationDiagnostic.Success(result.preview)
        is NiuNavigationAssembly.Failure -> NiuNavigationDiagnostic.Failure(result.reason)
    }
}

// MARK: - Vehicle projection info (decoded db_wifi_projection_info)

internal enum class NiuVehicleHotspotState(val title: String) {
    UNKNOWN("未知"),
    DISCONNECTED("未连接"),
    CONNECTING("连接中"),
    FAILED("连接失败"),
    CONNECTED("已连接"),
}

internal fun niuVehicleHotspotState(raw: Int): NiuVehicleHotspotState = when (raw) {
    0 -> NiuVehicleHotspotState.DISCONNECTED
    1 -> NiuVehicleHotspotState.CONNECTING
    2 -> NiuVehicleHotspotState.FAILED
    3 -> NiuVehicleHotspotState.CONNECTED
    else -> NiuVehicleHotspotState.UNKNOWN
}

/** Already-authorized provider reply for one projection read; no authorization is inferred. */
internal enum class NiuProjectionNavigationReply {
    ALLOWED_IDLE,
    BUSY,
    /** Explicit, structurally valid vehicle refusal or abnormal business reply. */
    REJECTED,
    UNKNOWN,
}

internal data class NiuAuthorizedProjectionStatusReply(
    val generation: Long,
    val navigation: NiuProjectionNavigationReply,
    val data: ByteArray,
    /** Fixed status code only when the vehicle explicitly reported one (e.g. BLE 09 occupancy). */
    val statusCode: Int? = null,
)

/**
 * Read-only upstream event source supplied by an independently authorized integration.
 * The coordinator never pairs, authenticates or reads raw Bluetooth traffic itself.
 */
internal interface NiuAuthorizedProjectionEventSource {
    fun isAuthorized(): Boolean
    fun activeGeneration(): Long
    fun requestProjectionStatus(timeoutMillis: Long): NiuAuthorizedProjectionStatusReply?

    /** The provider interprets its own raw TCP status value; the decoder does not guess. */
    fun isTcpReady(rawStatus: Int): Boolean
    fun stop()
}

internal data class NiuProjectionStatusSnapshot(
    val serverAddress: NiuIpv4,
    val tcpRawStatus: Int?,
    val hotspotRawState: Int,
) {
    val hotspotState: NiuVehicleHotspotState get() = niuVehicleHotspotState(hotspotRawState)
    val reportsTcpReady: Boolean get() = hotspotState == NiuVehicleHotspotState.CONNECTED && tcpRawStatus == 2
}

internal sealed interface NiuProjectionStatusDecode {
    data class Decoded(val snapshot: NiuProjectionStatusSnapshot) : NiuProjectionStatusDecode
    data class Invalid(val reason: String) : NiuProjectionStatusDecode
}

// Normalize decoded SDK fields into our local status representation. Never
// join a partial notification to a previous address, even on the same link.
private fun niuNamedNetworkStatus(fields: org.json.JSONObject): ByteArray {
    val bytes = ByteArray(40)
    bytes[0] = 0x4e
    bytes[1] = 0x57
    var index = 3
    val names = listOf("tcpServreIP", "tcpServerIP").filter { fields.has(it) }
    if (names.size > 1) return byteArrayOf()
    if (names.isNotEmpty()) {
        val text = fields.opt(names.single()) as? String ?: return byteArrayOf()
        val ip = NiuIpv4.parse(text)?.takeIf { it.toString() == text } ?: return byteArrayOf()
        bytes[index++] = 1
        for (shift in 24 downTo 0 step 8) bytes[index++] = (ip.value ushr shift).toByte()
    }
    for ((name, tag) in listOf("tcpServerStatus" to 2, "hotspotConnectionStatus" to 3)) {
        if (!fields.has(name)) continue
        val raw = fields.opt(name) as? Int ?: return byteArrayOf()
        if (raw !in 0..255) return byteArrayOf()
        bytes[index++] = tag.toByte()
        bytes[index++] = raw.toByte()
    }
    return if (index > 3) bytes else byteArrayOf()
}

/** Accept only a complete field or an explicit field returned by the current authorized session.
 * Null means unrelated traffic. A recognized but invalid field invalidates the previous hint. */
internal fun niuStatusField(input: ByteArray): ByteArray? {
    if (input.size >= 2 && input[0] == 0x4e.toByte() && input[1] == 0x57.toByte()) return input
    if (input.size !in 1..4096) return null
    val raw = input.decodeToString().trim()
    val value = if (raw.startsWith("{")) {
        val envelope = runCatching { org.json.JSONObject(raw) }.getOrNull() ?: return null
        if (!envelope.has("db_wifi_projection_info")) return null
        val field = envelope.opt("db_wifi_projection_info")
        if (field is org.json.JSONObject) return niuNamedNetworkStatus(field)
        field as? String ?: return byteArrayOf()
    } else if (raw.startsWith("4e57", ignoreCase = true)) raw else return null
    if (value.length != 80 || !value.matches(Regex("[0-9a-fA-F]{80}"))) return byteArrayOf()
    return ByteArray(40) { i -> value.substring(i * 2, i * 2 + 2).toInt(16).toByte() }
}

/**
 * Decodes only the verified projection STATUS FIELD already delivered by an authorized
 * provider. Format: 40 bytes, ASCII "NW", one opaque prefix byte, then unordered tag/value
 * pairs from index 3 and zero padding. Tag 1 is four IPv4 octets in display order; tags
 * 2 and 3 are one-byte status values; tags 4/5/6 are one ignored byte. Unknown tags,
 * duplicates, truncation, missing required fields and nonzero padding fail closed.
 * The byte at index 2 is ignored like the official d5.g parser: NXT Hyper v20 reports
 * 0x05 there while other generations report 0x00.
 */
internal fun niuDecodeProjectionStatus(
    data: ByteArray,
    onIdle: () -> Unit = {},
    onJoining: () -> Unit = {},
    onTcpStatus: (Int) -> Unit = {},
    onFieldsValid: (NiuVehicleHotspotState, Int?) -> Unit = { _, _ -> },
    onRawStatus: (Int?, Int?) -> Unit = { _, _ -> },
    allowMissingPhoneTcp: Boolean = false,
    onProgress: (NiuVehicleHotspotState) -> Unit = {},
): NiuProjectionStatusDecode {
    if (data.size != 40) return NiuProjectionStatusDecode.Invalid("投影状态长度必须为 40 字节")
    if (data[0] != 'N'.code.toByte() || data[1] != 'W'.code.toByte()) {
        return NiuProjectionStatusDecode.Invalid("投影状态标识无效")
    }
    var index = 3
    var address: NiuIpv4? = null
    var tcpStatus: Int? = null
    var hotspot: Int? = null
    val seen = mutableSetOf<Int>()
    while (index < data.size) {
        val tag = data[index].toInt() and 0xFF
        // Some phone-hotspot firmware appends vendor fields after the IP.
        // Keep only the complete prefix for a route-checked TCP attempt.
        if (allowMissingPhoneTcp && address != null && tag !in 1..6) break
        if (tag == 0) {
            for (rest in index until data.size) {
                if (data[rest] != 0.toByte()) {
                    return NiuProjectionStatusDecode.Invalid("填充区含非零字节")
                }
            }
            index = data.size
            break
        }
        if (tag !in 1..6) return NiuProjectionStatusDecode.Invalid("未知投影标签 $tag")
        if (!seen.add(tag)) return NiuProjectionStatusDecode.Invalid("投影标签 $tag 重复")
        val length = if (tag == 1) 4 else 1
        if (index + 1 + length > data.size) {
            return NiuProjectionStatusDecode.Invalid("投影标签 $tag 截断")
        }
        val start = index + 1
        when (tag) {
            1 -> {
                val a = data[start].toInt() and 0xFF
                val b = data[start + 1].toInt() and 0xFF
                val c = data[start + 2].toInt() and 0xFF
                val d = data[start + 3].toInt() and 0xFF
                address = NiuIpv4((a shl 24) or (b shl 16) or (c shl 8) or d)
            }
            2 -> tcpStatus = data[start].toInt() and 0xFF
            3 -> hotspot = data[start].toInt() and 0xFF
            else -> Unit
        }
        index = start + length
    }
    if (index < data.size && !allowMissingPhoneTcp) {
        for (rest in index until data.size) {
            if (data[rest] != 0.toByte()) {
                return NiuProjectionStatusDecode.Invalid("填充区含非零字节")
            }
        }
    }
    // Callbacks are emitted only after the complete structural check (including zero padding)
    // above. Only an authorized phone setup may probe an IP when TCP status is absent. An
    // explicit idle is exactly TCP=0 with hotspot=0, never the FAILED hotspot state 2.
    val reportedHotspot = hotspot?.let(::niuVehicleHotspotState) ?: NiuVehicleHotspotState.UNKNOWN
    onRawStatus(hotspot, tcpStatus)
    onFieldsValid(reportedHotspot, tcpStatus)
    tcpStatus?.let(onTcpStatus)
    if (tcpStatus == 0 && hotspot == 0) onIdle()
    if ((hotspot == 1 || hotspot == 3) && (tcpStatus == null || tcpStatus in 0..2)) onJoining()
    hotspot?.let { onProgress(niuVehicleHotspotState(it)) }
    val parsedAddress = address
        ?: return NiuProjectionStatusDecode.Invalid("缺少 TCP 服务 IPv4")
    if (tcpStatus == null && (!allowMissingPhoneTcp || reportedHotspot == NiuVehicleHotspotState.FAILED))
        return NiuProjectionStatusDecode.Invalid("缺少 TCP 状态")
    val parsedHotspot = hotspot ?: if (allowMissingPhoneTcp) -1 else null
    if (parsedHotspot == null) return NiuProjectionStatusDecode.Invalid("缺少热点状态")
    return NiuProjectionStatusDecode.Decoded(
        NiuProjectionStatusSnapshot(parsedAddress, tcpStatus, parsedHotspot),
    )
}

/**
 * Complete preflight verdict for the single authorized projection status read before any
 * Wi-Fi AP/hotspot write. It is decided only after the full structure check inside
 * [niuDecodeProjectionStatus], so malformed frames can never fall through as idle.
 */
internal enum class NiuProjectionPreflightVerdict {
    /** Structure valid and explicit TCP=0 + hotspot=0; no address is required. */
    EXPLICIT_IDLE,
    /** Connected hotspot with TCP ready and a usable unicast IPv4. */
    REUSABLE,
    /** Existing service or in-progress join: read-only verification only, never write. */
    OBSERVING,
    /** Failure, conflict, unknown or missing status: never write. */
    REJECTED,
}

/** Usable unicast IPv4 for an actual instrument target; 0.0.0.0 is never usable. */
internal fun niuInstrumentIpv4Usable(ip: Int): Boolean {
    val first = ip ushr 24
    return first in 1..223 && first != 127 && (ip ushr 16) != 0xa9fe
}

/**
 * Idle snapshots may carry no address at all, an unassigned all-zero address, or an
 * already-valid unicast address. Loopback, multicast, link-local, broadcast and other
 * malformed non-zero addresses are never accepted for a first write.
 */
internal fun niuIdleIpv4Acceptable(ip: Int): Boolean = ip == 0 || niuInstrumentIpv4Usable(ip)

/**
 * Phone-hotspot write preflight. Structural validation stays strict (NW header, reserved
 * byte, known unique tags, zero padding), but a non-active status such as hotspot FAILED
 * (raw 2), disconnected (0), missing state fields or TCP not ready must not block writing
 * new credentials: NXT Hyper keeps the failed state after a lost hotspot and still expects
 * an explicit 01 33 config. Active/joining states remain read-only.
 */
internal fun niuPhoneHotspotPreflight(data: ByteArray): NiuProjectionPreflightVerdict {
    if (data.size != 40) return NiuProjectionPreflightVerdict.REJECTED
    if (data[0] != 'N'.code.toByte() || data[1] != 'W'.code.toByte()) {
        return NiuProjectionPreflightVerdict.REJECTED
    }
    var index = 3
    var address: NiuIpv4? = null
    var tcp: Int? = null
    var hotspot: Int? = null
    val seen = mutableSetOf<Int>()
    while (index < data.size) {
        val tag = data[index].toInt() and 0xFF
        if (tag == 0) {
            for (rest in index until data.size) {
                if (data[rest] != 0.toByte()) return NiuProjectionPreflightVerdict.REJECTED
            }
            break
        }
        if (tag !in 1..6 || !seen.add(tag)) return NiuProjectionPreflightVerdict.REJECTED
        val length = if (tag == 1) 4 else 1
        if (index + 1 + length > data.size) return NiuProjectionPreflightVerdict.REJECTED
        val start = index + 1
        when (tag) {
            1 -> address = NiuIpv4(
                ((data[start].toInt() and 0xFF) shl 24) or
                    ((data[start + 1].toInt() and 0xFF) shl 16) or
                    ((data[start + 2].toInt() and 0xFF) shl 8) or
                    (data[start + 3].toInt() and 0xFF),
            )
            2 -> tcp = data[start].toInt() and 0xFF
            3 -> hotspot = data[start].toInt() and 0xFF
        }
        index = start + length
    }
    if (tcp != null && tcp !in 0..2) return NiuProjectionPreflightVerdict.REJECTED
    if (hotspot != null && hotspot !in 0..3) return NiuProjectionPreflightVerdict.REJECTED
    if (tcp == 2) {
        val parsed = address
        if (hotspot == 3 && parsed != null && niuInstrumentIpv4Usable(parsed.value)) {
            return NiuProjectionPreflightVerdict.REUSABLE
        }
        return NiuProjectionPreflightVerdict.OBSERVING
    }
    if (hotspot == 1 || hotspot == 3) return NiuProjectionPreflightVerdict.OBSERVING
    val parsed = address
    if (parsed != null && !niuIdleIpv4Acceptable(parsed.value)) {
        return NiuProjectionPreflightVerdict.REJECTED
    }
    return NiuProjectionPreflightVerdict.EXPLICIT_IDLE
}

/** Redacted, credential-free description of a 40-byte projection status field for logs. */
internal fun niuProjectionStatusSummary(data: ByteArray): String {
    if (data.size != 40) return "长度=${data.size}"
    if (data[0] != 'N'.code.toByte() || data[1] != 'W'.code.toByte()) {
        return "标识=${if (data[0] == 'N'.code.toByte() && data[1] == 'W'.code.toByte()) "NW" else "非NW"}，长度=40"
    }
    var index = 3
    var tcp: Int? = null
    var hotspot: Int? = null
    var ip = "未分配"
    var valid = true
    val tags = mutableListOf<Int>()
    while (index < data.size) {
        val tag = data[index].toInt() and 0xFF
        if (tag == 0) {
            if ((index + 1 until data.size).any { data[it] != 0.toByte() }) valid = false
            break
        }
        if (tag !in 1..6 || tag in tags) {
            valid = false
            break
        }
        val length = if (tag == 1) 4 else 1
        if (index + 1 + length > data.size) {
            valid = false
            break
        }
        tags += tag
        val start = index + 1
        when (tag) {
            1 -> {
                val value = ((data[start].toInt() and 0xFF) shl 24) or
                    ((data[start + 1].toInt() and 0xFF) shl 16) or
                    ((data[start + 2].toInt() and 0xFF) shl 8) or
                    (data[start + 3].toInt() and 0xFF)
                ip = when {
                    value == 0 -> "未分配"
                    niuInstrumentIpv4Usable(value) -> "已返回"
                    else -> "无效"
                }
            }
            2 -> tcp = data[start].toInt() and 0xFF
            3 -> hotspot = data[start].toInt() and 0xFF
        }
        index = start + length
    }
    return "标识=NW，保留=0x%02X，标签=${tags.joinToString("/")}，TCP=${tcp ?: "缺失"}，热点=${hotspot ?: "缺失"}，IPv4=$ip，结构=${if (valid) "有效" else "无效"}"
        .format(java.util.Locale.US, data[2].toInt() and 0xFF)
}

internal fun niuProjectionPreflight(data: ByteArray): NiuProjectionPreflightVerdict {
    var structureValid = false
    var hotspotRaw: Int? = null
    var tcpRaw: Int? = null
    val decoded = niuDecodeProjectionStatus(
        data,
        onRawStatus = { hotspot, tcp ->
            structureValid = true
            hotspotRaw = hotspot
            tcpRaw = tcp
        },
    )
    if (!structureValid) return NiuProjectionPreflightVerdict.REJECTED
    val tcp = tcpRaw
    val hotspot = hotspotRaw
    if (tcp != null && tcp !in 0..2) return NiuProjectionPreflightVerdict.REJECTED
    if (hotspot != null && hotspot !in 0..3) return NiuProjectionPreflightVerdict.REJECTED
    // Explicit hotspot failure is never idle and never reusable, even with TCP raw 2.
    if (hotspot == 2) return NiuProjectionPreflightVerdict.REJECTED
    if (decoded is NiuProjectionStatusDecode.Decoded) {
        val snapshot = decoded.snapshot
        if (snapshot.tcpRawStatus == 2) {
            if (snapshot.hotspotState == NiuVehicleHotspotState.CONNECTED) {
                return if (niuInstrumentIpv4Usable(snapshot.serverAddress.value))
                    NiuProjectionPreflightVerdict.REUSABLE
                else NiuProjectionPreflightVerdict.OBSERVING
            }
            // AP-only or disconnected TCP=2 without failure is at most further read-only
            // verification; never a reason to switch networks or launch projection from it.
            return NiuProjectionPreflightVerdict.OBSERVING
        }
        if (snapshot.tcpRawStatus == 0 && snapshot.hotspotState == NiuVehicleHotspotState.DISCONNECTED) {
            return if (niuIdleIpv4Acceptable(snapshot.serverAddress.value))
                NiuProjectionPreflightVerdict.EXPLICIT_IDLE
            else NiuProjectionPreflightVerdict.REJECTED
        }
        if (snapshot.hotspotState == NiuVehicleHotspotState.CONNECTING ||
            snapshot.hotspotState == NiuVehicleHotspotState.CONNECTED) {
            return NiuProjectionPreflightVerdict.OBSERVING
        }
        return NiuProjectionPreflightVerdict.REJECTED
    }
    // Structurally valid partial snapshot (for example no IPv4 yet): explicit idle still
    // allows the first submission; missing/unknown/conflicting fields never do.
    if (tcp == 0 && hotspot == 0) return NiuProjectionPreflightVerdict.EXPLICIT_IDLE
    if (tcp == 2) return NiuProjectionPreflightVerdict.OBSERVING
    if ((hotspot == 1 || hotspot == 3) && (tcp == null || tcp in 0..1)) {
        return NiuProjectionPreflightVerdict.OBSERVING
    }
    return NiuProjectionPreflightVerdict.REJECTED
}

/** Read-only snapshot decoded by an authorized adapter from db_wifi_projection_info. */
internal data class NiuVehicleProjectionInfo(
    val serverAddress: NiuIpv4?,
    val hotspotState: NiuVehicleHotspotState,
    val tcpReady: Boolean,
    val phoneTcpCandidate: Boolean = false,
) {
    fun canTryTcp(mode: NiuConnectionMode) =
        (hotspotState == NiuVehicleHotspotState.CONNECTED && tcpReady) ||
            (mode == NiuConnectionMode.PHONE_HOTSPOT && phoneTcpCandidate &&
                hotspotState != NiuVehicleHotspotState.FAILED)
}

internal sealed interface NiuVehicleAddressResult {
    data class Valid(val address: NiuIpv4) : NiuVehicleAddressResult
    data class Rejected(val reason: String) : NiuVehicleAddressResult
}

internal data class NiuVehicleAddressUiState(
    val busy: Boolean = false,
    val message: String = "尚未从车辆读取地址。",
)

/**
 * Validates a decoded projection address against a live generation, the chosen mode and
 * the local interfaces. Stale, self, invalid and non-local addresses are rejected instead
 * of silently falling back to a gateway or another network.
 */
internal fun niuValidateVehicleProjection(
    info: NiuVehicleProjectionInfo?,
    mode: NiuConnectionMode,
    responseGeneration: Long,
    activeGeneration: Long,
    localInterfaces: List<NiuSubnetInterface>,
): NiuVehicleAddressResult {
    if (mode != NiuConnectionMode.PHONE_HOTSPOT && mode != NiuConnectionMode.CONFIGURED_NETWORK) {
        return NiuVehicleAddressResult.Rejected("仪表地址读取仅适用于手机热点或已配置网络模式。")
    }
    if (responseGeneration != activeGeneration) {
        return NiuVehicleAddressResult.Rejected("车辆会话已变化，读取结果已过期。")
    }
    if (info == null) {
        return NiuVehicleAddressResult.Rejected("车辆未返回投影信息。")
    }
    if (info.hotspotState != NiuVehicleHotspotState.CONNECTED && !info.canTryTcp(mode)) {
        return NiuVehicleAddressResult.Rejected("车辆热点状态：${info.hotspotState.title}。")
    }
    if (!info.canTryTcp(mode)) {
        return NiuVehicleAddressResult.Rejected("车辆 TCP 投影尚未就绪。")
    }
    val address = info.serverAddress
        ?: return NiuVehicleAddressResult.Rejected("车辆未提供有效的 TCP 服务 IPv4。")
    if (localInterfaces.isEmpty()) {
        return NiuVehicleAddressResult.Rejected("本机没有可用于校验的局域网/热点接口。")
    }
    if (localInterfaces.any { it.local == address }) {
        return NiuVehicleAddressResult.Rejected("仪表 IP 不能与本机地址相同。")
    }
    return when (val choice = niuChooseSubnetInterface(localInterfaces, address)) {
        is NiuSubnetChoice.Selected -> {
            val problem = niuAddressProblem(choice.candidate.local, address, choice.candidate.prefixLength)
            if (problem != null) NiuVehicleAddressResult.Rejected(problem)
            else NiuVehicleAddressResult.Valid(address)
        }
        NiuSubnetChoice.NoMatch -> NiuVehicleAddressResult.Rejected(
            "车辆地址 $address 与本机当前网络不在同一网段；不会连接其他网络。",
        )
        NiuSubnetChoice.Ambiguous -> NiuVehicleAddressResult.Rejected(
            "多个本机接口匹配车辆地址 $address，无法确定网络。",
        )
    }
}

/**
 * A learned address is reusable only for the same model/mode, the same provider identity,
 * a ready provider and an unchanged generation. It is never persisted and never replaces
 * a manual target.
 */
internal fun niuLearnedAddressReusable(
    model: InstrumentModel,
    mode: NiuConnectionMode,
    learnedModel: InstrumentModel?,
    learnedMode: NiuConnectionMode?,
    sameProvider: Boolean,
    providerReady: Boolean,
    generation: Long,
    learnedGeneration: Long,
): Boolean = learnedModel == model &&
    learnedMode == mode &&
    sameProvider &&
    providerReady &&
    generation > 0L &&
    generation == learnedGeneration
