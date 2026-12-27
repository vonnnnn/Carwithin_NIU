package com.example.carwithin

import java.util.Locale

/**
 * Pure GATT role/eligibility bookkeeping for the standalone NIU BLE screen. Nothing in
 * this file opens a radio, subscribes to a characteristic or writes a packet; the Android
 * controller consumes these decisions and the JVM tests drive them directly.
 */

internal const val NiuBleCccdUuid = "00002902-0000-1000-8000-00805f9b34fb"
internal const val NiuBlePreferredMtu = 247
internal const val NiuBleV21PreferredMtu = 512
internal const val NiuBleLegacyPreferredMtu = 517
internal const val NiuBleMtuTimeoutMs = 3_000L
internal const val NiuBleNotifyTimeoutMs = 4_000L
internal const val NiuBleTxTimeoutMs = 4_000L

/**
 * Legacy 10/20 JPEG chunks benefit from the largest usable ATT MTU; unknown
 * protocols keep the 247 request. Real NST Citi v21 captures requested 512 and
 * received 517, keeping the full 494-byte JPEG payload budget per chunk.
 */
internal fun niuBlePreferredMtu(protocolVersion: Int?): Int = when (protocolVersion) {
    10, 20 -> NiuBleLegacyPreferredMtu
    21 -> NiuBleV21PreferredMtu
    else -> NiuBlePreferredMtu
}

/** Real payload limit only after an observed MTU; an offline estimate is never used. */
internal fun niuBleMaxWritePayload(mtu: Int?): Int =
    if (mtu != null && mtu in 23..517) mtu - 3 else 0

internal const val NiuBleMaxAcknowledgedWrite = 512

/** A single acknowledged write is capped at 512 bytes and never exceeds the observed MTU. */
internal fun niuBleAcknowledgedWriteLimit(mtu: Int?): Int =
    minOf(NiuBleMaxAcknowledgedWrite, niuBleMaxWritePayload(mtu))

internal enum class NiuBleGattRoleFailure(val text: String) {
    NO_SERVICE("未发现主协议服务"),
    DUPLICATE_SERVICE("主协议服务不唯一，无法确定角色"),
    UNCHECKED("服务特征还未检查"),
    NOTIFY_MISSING("缺少接收特征（…8ec94e31）"),
    NOTIFY_DUPLICATE("接收特征不唯一"),
    NOTIFY_PROPERTY_MISSING("接收特征不支持通知"),
    TX_MISSING("缺少发送特征（…8ec94e32）"),
    TX_DUPLICATE("发送特征不唯一"),
    TX_PROPERTY_MISSING("发送特征不支持写入"),
}

/**
 * Resolved roles inside the single primary (priority 10/20/21) NIU service. A role is only
 * produced when the exact service and both characteristics are present once with the
 * supported properties; otherwise [NiuBleGattRoleResult.failure] explains why it is off.
 */
internal data class NiuBleGattRoles(
    val serviceUuid: String,
    val protocolVersion: Int,
    val notifyUuid: String,
    val txUuid: String,
    val txAcknowledgedWrite: Boolean,
    val txWriteNoResponse: Boolean,
)

internal data class NiuBleGattRoleResult(
    val roles: NiuBleGattRoles? = null,
    val failure: NiuBleGattRoleFailure? = null,
) {
    val ready: Boolean get() = roles != null
}

internal fun niuBleTxSupportText(roles: NiuBleGattRoles): String = when {
    roles.txAcknowledgedWrite -> "支持有响应写入（本页不发送）"
    roles.txWriteNoResponse -> "仅支持无响应写入（本页不发送）"
    else -> "不可用"
}

/** Replaces the 8ec94e30 service node while keeping the device-specific suffix. */
private fun niuBleRoleUuid(serviceUuid: String, node: String): String =
    node + serviceUuid.lowercase(Locale.US).substring(8)

/**
 * Phone hotspot only. A complete v21 service still wins, but devices such as NXT Hyper only
 * expose a complete v20 service; that link uses the v20 setup/query frames instead of the v21
 * FX compatibility frames. A v21 account ticket never downgrades to v20.
 */
internal fun niuHotspotGattRoles(services: List<NiuBleService>, credential: Int?): NiuBleGattRoleResult {
    if (credential != null && credential !in 20..21) return NiuBleGattRoleResult(failure = NiuBleGattRoleFailure.NO_SERVICE)
    val v21 = niuBleProtocolServices.single { it.protocolVersion == 21 }
    val v21Result = niuBleResolveGattRoles(services.filter { it.uuid.trim().equals(v21.serviceUuid, ignoreCase = true) })
    if (v21Result.ready || credential == 21) return v21Result
    val primary = niuBleResolveGattRoles(services)
    if (primary.ready) return primary
    return if (primary.failure != NiuBleGattRoleFailure.NO_SERVICE) primary else v21Result
}

internal fun niuHotspotGattSummary(services: List<NiuBleService>, credential: Int?): String {
    val details = niuBleProtocolServices.filter { it.protocolVersion in 20..21 }.joinToString(" · ") { protocol ->
        val matching = services.filter { it.uuid.trim().equals(protocol.serviceUuid, ignoreCase = true) }
        val result = niuBleResolveGattRoles(matching)
        "v${protocol.protocolVersion} ${result.failure?.text ?: "通知/写入可用"}"
    }
    return "热点 GATT 凭据 v${credential ?: "未知"} · $details"
}

internal fun niuBleResolveGattRoles(services: List<NiuBleService>): NiuBleGattRoleResult {
    for (definition in niuBleProtocolServices) {
        val matches = services.filter {
            it.uuid.trim().equals(definition.serviceUuid, ignoreCase = true)
        }
        if (matches.isEmpty()) continue
        if (matches.size > 1) {
            return NiuBleGattRoleResult(failure = NiuBleGattRoleFailure.DUPLICATE_SERVICE)
        }
        val service = matches.single()
        if (!service.characteristicsChecked) {
            return NiuBleGattRoleResult(failure = NiuBleGattRoleFailure.UNCHECKED)
        }
        val notifyUuid = niuBleRoleUuid(definition.serviceUuid, "8ec94e31")
        val txUuid = niuBleRoleUuid(definition.serviceUuid, "8ec94e32")
        val notifyCharacteristics = service.characteristics.filter {
            it.uuid.trim().equals(notifyUuid, ignoreCase = true)
        }
        val txCharacteristics = service.characteristics.filter {
            it.uuid.trim().equals(txUuid, ignoreCase = true)
        }
        if (notifyCharacteristics.isEmpty()) {
            return NiuBleGattRoleResult(failure = NiuBleGattRoleFailure.NOTIFY_MISSING)
        }
        if (notifyCharacteristics.size > 1) {
            return NiuBleGattRoleResult(failure = NiuBleGattRoleFailure.NOTIFY_DUPLICATE)
        }
        if (notifyCharacteristics.single().properties and NiuBlePropertyNotify == 0) {
            return NiuBleGattRoleResult(failure = NiuBleGattRoleFailure.NOTIFY_PROPERTY_MISSING)
        }
        if (txCharacteristics.isEmpty()) {
            return NiuBleGattRoleResult(failure = NiuBleGattRoleFailure.TX_MISSING)
        }
        if (txCharacteristics.size > 1) {
            return NiuBleGattRoleResult(failure = NiuBleGattRoleFailure.TX_DUPLICATE)
        }
        val txProperties = txCharacteristics.single().properties
        val acknowledged = txProperties and NiuBlePropertyWrite != 0
        val noResponse = txProperties and NiuBlePropertyWriteNoResponse != 0
        if (!acknowledged && !noResponse) {
            return NiuBleGattRoleResult(failure = NiuBleGattRoleFailure.TX_PROPERTY_MISSING)
        }
        return NiuBleGattRoleResult(
            roles = NiuBleGattRoles(
                serviceUuid = definition.serviceUuid,
                protocolVersion = definition.protocolVersion,
                notifyUuid = notifyUuid,
                txUuid = txUuid,
                txAcknowledgedWrite = acknowledged,
                txWriteNoResponse = noResponse,
            ),
        )
    }
    return NiuBleGattRoleResult(failure = NiuBleGattRoleFailure.NO_SERVICE)
}

internal enum class NiuBleNotifyPhase(val text: String) {
    OFF("未开启"),
    ENABLING("正在开启…"),
    LISTENING("正在监听"),
    STOPPING("正在停止…"),
    ERROR("错误，已停止"),
    TIMEOUT("超时，已停止"),
}

internal data class NiuBleNotifyState(
    val phase: NiuBleNotifyPhase = NiuBleNotifyPhase.OFF,
    val packets: Int = 0,
    val bytes: Long = 0L,
) {
    val listening: Boolean get() = phase == NiuBleNotifyPhase.LISTENING
    val busy: Boolean get() = phase == NiuBleNotifyPhase.ENABLING || phase == NiuBleNotifyPhase.STOPPING
}

/**
 * Tracks one opt-in notification attempt. Only a matching live connection generation and
 * the expected phase may change counters, so stale callbacks are ignored instead of
 * resurrecting an old subscription. Contents are never retained, only size/count.
 */
internal class NiuBleNotifyTracker {
    var state = NiuBleNotifyState()
        private set
    private var connectionId = 0L

    fun reset() {
        connectionId = 0L
        state = NiuBleNotifyState()
    }

    fun begin(connectionId: Long): Boolean {
        if (connectionId <= 0L) return false
        if (state.phase != NiuBleNotifyPhase.OFF && state.phase != NiuBleNotifyPhase.ERROR &&
            state.phase != NiuBleNotifyPhase.TIMEOUT
        ) {
            return false
        }
        this.connectionId = connectionId
        state = NiuBleNotifyState(phase = NiuBleNotifyPhase.ENABLING)
        return true
    }

    fun subscribed(connectionId: Long): Boolean {
        if (!matches(connectionId) || state.phase != NiuBleNotifyPhase.ENABLING) return false
        state = state.copy(phase = NiuBleNotifyPhase.LISTENING)
        return true
    }

    fun notification(connectionId: Long, byteCount: Int): Boolean {
        if (!matches(connectionId) || state.phase != NiuBleNotifyPhase.LISTENING) return false
        if (byteCount <= 0) return false
        state = state.copy(
            packets = state.packets + 1,
            bytes = state.bytes + byteCount.toLong(),
        )
        return true
    }

    fun beginStop(connectionId: Long): Boolean {
        if (!matches(connectionId)) return false
        if (state.phase == NiuBleNotifyPhase.STOPPING) return true
        if (state.phase != NiuBleNotifyPhase.LISTENING &&
            state.phase != NiuBleNotifyPhase.ENABLING
        ) {
            return false
        }
        state = state.copy(phase = NiuBleNotifyPhase.STOPPING)
        return true
    }

    fun stopped(connectionId: Long): Boolean {
        if (!matches(connectionId) || state.phase != NiuBleNotifyPhase.STOPPING) return false
        state = state.copy(phase = NiuBleNotifyPhase.OFF)
        return true
    }

    fun fail(phase: NiuBleNotifyPhase = NiuBleNotifyPhase.ERROR): Boolean {
        if (state.phase == NiuBleNotifyPhase.OFF) return false
        state = state.copy(phase = phase)
        return true
    }

    private fun matches(connectionId: Long): Boolean =
        connectionId > 0L && this.connectionId == connectionId
}

internal enum class NiuBleTxDecision {
    ALLOWED,
    NOT_BOUND,
    NOT_READY,
    EMPTY,
    TOO_LARGE,
    BUSY,
}

/**
 * Serialized single-flight gate for the future authorized navigation adapter. It is only
 * bound after an observed MTU and a successful notification subscription, and it is
 * invalidated on every disconnect. Nothing binds it in this build.
 */
internal class NiuBleTxGate {
    private var connectionId = 0L
    private var maxPayload = 0
    private var acknowledged = false
    private var busy = false

    val isBound: Boolean get() = connectionId > 0L && acknowledged && maxPayload > 0

    fun bind(connectionId: Long, acknowledgedWrite: Boolean, maxPayload: Int) {
        // An in-flight write owns the gate; rebinding would break single-flight.
        if (busy) return
        this.connectionId = connectionId
        this.acknowledged = acknowledgedWrite
        this.maxPayload = maxPayload
    }

    fun unbind() {
        connectionId = 0L
        acknowledged = false
        maxPayload = 0
        busy = false
    }

    fun tryBegin(connectionId: Long, ready: Boolean, byteCount: Int): NiuBleTxDecision {
        if (!isBound || connectionId != this.connectionId) return NiuBleTxDecision.NOT_BOUND
        if (!ready) return NiuBleTxDecision.NOT_READY
        if (byteCount <= 0) return NiuBleTxDecision.EMPTY
        if (byteCount > maxPayload) return NiuBleTxDecision.TOO_LARGE
        if (busy) return NiuBleTxDecision.BUSY
        busy = true
        return NiuBleTxDecision.ALLOWED
    }

    fun complete() {
        busy = false
    }
}

/**
 * Link write mode for one already-encoded authorized frame. Both modes still occupy the
 * single-flight gate until Android's `onCharacteristicWrite` or the bounded timeout;
 * [NO_RESPONSE] only removes the peer ATT acknowledgement, not the local callback.
 */
internal enum class NiuBleWriteMode {
    ACKNOWLEDGED,
    NO_RESPONSE,
}

/**
 * Resolves the effective GATT write mode for the real authorized path. No-response is only
 * allowed for a structurally validated normal JPEG chunk of protocol 10/20 (command 04) or
 * protocol 21 (plain 5A A5 envelope, subtype 03) when the TX characteristic advertises
 * `PROPERTY_WRITE_NO_RESPONSE`; protected control frames and retransmit chunks always fall
 * back to an acknowledged write.
 */
internal fun niuBleAuthorizedWriteMode(
    requested: NiuBleWriteMode,
    protocolVersion: Int,
    supportsNoResponse: Boolean,
    frame: ByteArray,
): NiuBleWriteMode =
    if (requested == NiuBleWriteMode.NO_RESPONSE &&
        supportsNoResponse &&
        ((protocolVersion in setOf(10, 20) && niuBleIsValidatedLegacyJpegChunk(frame)) ||
            (protocolVersion == 21 && niuBleIsValidatedV21JpegChunk(frame)))
    ) {
        NiuBleWriteMode.NO_RESPONSE
    } else {
        NiuBleWriteMode.ACKNOWLEDGED
    }

/**
 * One authorized frame plus the write mode its provider wants. The provider still owns all
 * payload construction and protection; the controller only chooses the GATT write type.
 */
internal data class NiuBleNavigationWrite(
    val frame: ByteArray,
    val mode: NiuBleWriteMode = NiuBleWriteMode.ACKNOWLEDGED,
)

/**
 * Explicitly injected, vehicle-authorized navigation adapter. There is deliberately no
 * implementation and no default provider in this build, so TX stays disabled and the UI
 * can never manufacture packets. Payloads are provided by the adapter and validated
 * against the observed MTU before any single-flight write. Control frames and any legacy
 * group tail must stay [NiuBleWriteMode.ACKNOWLEDGED]; only interior JPEG chunks may ask
 * for [NiuBleWriteMode.NO_RESPONSE].
 */
internal interface NiuBleAuthorizedNavigationSession {
    /** Must be true only for the live BLE connection generation captured at injection. */
    fun isBoundTo(connectionGeneration: Long): Boolean
    fun isReady(): Boolean

    /** Legacy single-frame accessor kept for providers that only produce acknowledged writes. */
    fun nextEncodedFrame(): ByteArray?

    /**
     * Mode-aware accessor. The default keeps existing providers acknowledged-only.
     */
    fun nextWrite(): NiuBleNavigationWrite? =
        nextEncodedFrame()?.let { NiuBleNavigationWrite(it, NiuBleWriteMode.ACKNOWLEDGED) }

    fun onNotification(payload: ByteArray)

    /**
     * Called once after a single-flight write completes (or fails/falls back). It reports
     * link-level completion only and is never treated as an image ACK.
     */
    fun onWriteCompleted(mode: NiuBleWriteMode, success: Boolean) = Unit
}

/**
 * Optional combined provider seam. One injected instance can be returned by
 * [NiuAuthorizedImageTransport.session] for [NiuBleFileTransfer] and attached to the
 * controller as the authorized navigation frame source. The provider supplies its own
 * protected control frames and readiness; the controller supplies the serialized GATT
 * write path and mode handling.
 */
internal interface NiuBleAuthorizedFileSession :
    NiuBleFileSession,
    NiuBleAuthorizedNavigationSession {
    /** One instance is both the semantic file session and the authorized frame source. */
}
