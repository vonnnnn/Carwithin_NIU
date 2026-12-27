package com.example.carwithin

/**
 * Shared NIU phone-hotspot compatibility flow.
 *
 * The negotiated BLE session stays v20/v21 as-is; only this explicitly selected phone
 * setup uses the confirmed v21 5A A5 network frames. Frames and challenge payloads contain
 * recoverable material, so none of them are logged or persisted.
 */
internal const val NIU_FX_HOTSPOT_PREP_SPACING_MS = 200L
internal const val NIU_FX_HOTSPOT_POLL_INTERVAL_MS = 1_000L
internal const val NIU_FX_HOTSPOT_POLL_BUDGET_MS = 18_000L
/** One initial 01 25 challenge plus at most one additional distinct challenge per attempt. */
internal const val NIU_FX_HOTSPOT_MAX_CHALLENGES = 2

/** Fresh-selection/recommendation default set: only these models default to phone hotspot. */
internal fun niuPhoneHotspotCompatibilityModel(model: InstrumentModel): Boolean =
    model == InstrumentModel.NIU_NX_PRO_2025 ||
        model == InstrumentModel.NIU_FX_PRO_2025 ||
        model in niuNewSessionModels

/**
 * NXT Hyper / NX Hyper (2024, same generation) Android official App profile: phone hotspot with
 * 800×336 High@2.2 H.264, timestamp+countdown CRC16 framing, SPS/PPS sent once at session start.
 * NXT Hyper v20 sends two 05/07 starts (~236 ms apart, no 05/09); NX Hyper v21 sends a 05/09
 * handshake and then two 05/07 starts (~427 ms apart).
 */
internal fun niuPhoneHotspotCaptureModel(model: InstrumentModel): Boolean =
    model == InstrumentModel.NIU_NXT_HYPER || model == InstrumentModel.NIU_NX_HYPER

/** Every NIU Wi-Fi model actively selecting phone hotspot uses the dedicated compatibility chain. */
internal fun niuPhoneHotspotCompatibility(model: InstrumentModel, mode: NiuConnectionMode): Boolean =
    model.usesNiu && mode == NiuConnectionMode.PHONE_HOTSPOT

/** What currently occupies the controller's single hotspot transaction slot. */
internal enum class NiuHotspotPendingKind { NONE, FX_SETUP, FX_POLL, OTHER }

/**
 * Live/authorized check for the owning FX compatibility chain. Only the same live owner and
 * authorization generation may proceed. An active FX setup or an authenticated, unexpired
 * FX tcpHost poll owned by that same attempt is allowed so a late 01 25 can be queued during
 * a poll; legacy polls, other owners, cancelled/expired work and mismatched generations fail.
 */
internal fun niuFxHotspotSetupLiveAllowed(
    ownerMatches: Boolean,
    generationMatches: Boolean,
    pendingKind: NiuHotspotPendingKind,
    pendingOwnedByOwner: Boolean,
    pendingActiveUnexpiredAuthorized: Boolean,
): Boolean {
    if (!ownerMatches || !generationMatches) return false
    return when (pendingKind) {
        NiuHotspotPendingKind.NONE -> true
        NiuHotspotPendingKind.FX_SETUP,
        NiuHotspotPendingKind.FX_POLL -> pendingOwnedByOwner && pendingActiveUnexpiredAuthorized
        NiuHotspotPendingKind.OTHER -> false
    }
}

internal sealed interface NiuFxHotspotOutcome {
    data object Acked : NiuFxHotspotOutcome
    /** The setup GATT write completed but no 0x93 acknowledgement arrived. Read-only verification only. */
    data object AckAbsentAfterWrite : NiuFxHotspotOutcome
    data class StatusCode(val code: Int) : NiuFxHotspotOutcome
    data object WifiOccupied : NiuFxHotspotOutcome
    data object BluetoothOccupied : NiuFxHotspotOutcome
    data class Abnormal(val code: Int) : NiuFxHotspotOutcome
    data object Rejected : NiuFxHotspotOutcome
}

internal fun NiuFxHotspotOutcome.toNetworkReply(): NiuNetworkReply = when (this) {
    NiuFxHotspotOutcome.Acked -> NiuNetworkReply.Accepted
    NiuFxHotspotOutcome.AckAbsentAfterWrite -> NiuNetworkReply.WriteUnacknowledged
    is NiuFxHotspotOutcome.StatusCode -> NiuNetworkReply.StatusCode(code)
    NiuFxHotspotOutcome.WifiOccupied -> NiuNetworkReply.ChannelOccupied
    NiuFxHotspotOutcome.BluetoothOccupied -> NiuNetworkReply.BluetoothOccupied
    is NiuFxHotspotOutcome.Abnormal -> NiuNetworkReply.Abnormal(code)
    NiuFxHotspotOutcome.Rejected -> NiuNetworkReply.Rejected
}

internal class NiuFxHotspotPlan internal constructor(
    val prepFrames: List<ByteArray>,
    val setup: NiuHotspot20,
) {
    val setupFrame: ByteArray get() = setup.frame

    fun wipe() {
        prepFrames.forEach { it.fill(0) }
        setup.frame.fill(0)
    }
}

internal object NiuFxHotspotProtocol {
    private const val CHALLENGE_TYPE = 0x25
    private const val CHALLENGE_REPLY_TYPE = 0xa5

    fun plan(
        profile: NiuJoinProfile,
        sessionKey: String,
        nowSeconds: Long = System.currentTimeMillis() / 1_000L,
    ): NiuFxHotspotPlan {
        require(profile.valid() && profile.password.isNotEmpty())
        require(nowSeconds in 0L..(0xffff_ffffL - 60L))
        require((sessionKey.length == 16 && sessionKey.all { it.code < 128 }) ||
            (sessionKey.length == 32 && sessionKey.all { it in "0123456789abcdefABCDEF" }))

        // Match iOS fxPro2025PreparationFrames. Both status requests and the clock
        // sync must use the same unsigned 32-bit timestamp, in network byte order.
        val seconds = nowSeconds.toInt()
        fun statusFrame(code: Int): ByteArray {
            val plain = java.nio.ByteBuffer.allocate(16)
                .putInt(code).putInt(seconds).putInt((nowSeconds + 60L).toInt()).putInt(code).array()
            val body = "010500" + NiuKqiCrypto.aesEncryptHex(NiuKqiCrypto.bytesToHex(plain), sessionKey)
            return NiuKqiCrypto.hexToBytes(body + NiuKqiCrypto.checksum(body))
        }
        val timestamp = java.nio.ByteBuffer.allocate(7)
            .put(byteArrayOf(0x40, 0, 0x4f)).putInt(seconds).array()
        val prep = listOf(
            statusFrame(0x0000000f), // HID status
            NiuHotspot20.bigFrameBytes(2, timestamp),
            statusFrame(0x00167224), // Multimedia status
            NiuHotspot20.bigFrameBytes(1, NiuKqiCrypto.hexToBytes("44000541001d")),
            NiuHotspot20.bigFrameBytes(1, NiuKqiCrypto.hexToBytes("40004d40010941000810000010000610000710000c")),
            NiuHotspot20.bigFrameBytes(1, NiuKqiCrypto.hexToBytes("40004d40010941000810000010000610000710000c")),
        )
        return NiuFxHotspotPlan(prep, NiuHotspot20.configure(profile, 21, vehicleNetwork = false))
    }

    /** Ordinary projection query; callers may explicitly retry the CAN status table after a short reply. */
    fun query(sessionKey: String, canBus: Boolean = false): NiuHotspot20 =
        NiuHotspot20.query(sessionKey, 21, canBus = canBus, phone = true)

    fun isChallengeFrame(frame: ByteArray): Boolean =
        frame.size >= 2 && frame[0] == 1.toByte() && (frame[1].toInt() and 0xFF) == CHALLENGE_TYPE

    /**
     * Secondary 01 25 challenge after setup: echo the first four decrypted plaintext bytes,
     * pad the remaining twelve with zero, encrypt with the verified session key and append
     * the normal additive checksum. Returns null (never a fallback key) on any violation.
     */
    fun challengeResponse(frame: ByteArray, sessionKey: String?): ByteArray? {
        if (sessionKey == null || frame.size != 20) return null
        if (frame[0] != 1.toByte() || (frame[1].toInt() and 0xFF) != CHALLENGE_TYPE) return null
        val key = runCatching { NiuKqiCrypto.keyBytes(sessionKey) }.getOrNull() ?: return null
        if (key.size != 16) {
            key.fill(0)
            return null
        }
        key.fill(0)
        val frameHex = NiuKqiCrypto.bytesToHex(frame)
        if (!NiuKqiCrypto.checksumOk(frameHex)) return null
        val plainHex = runCatching {
            NiuKqiCrypto.aesDecryptHex(NiuKqiCrypto.bytesToHex(frame.copyOfRange(3, 19)), sessionKey)
        }.getOrNull() ?: return null
        val plain = runCatching { NiuKqiCrypto.hexToBytes(plainHex) }.getOrNull() ?: return null
        val replyPlain = ByteArray(16)
        try {
            if (plain.size != 16) return null
            System.arraycopy(plain, 0, replyPlain, 0, 4)
            val cipher = runCatching {
                NiuKqiCrypto.aesEncryptHex(NiuKqiCrypto.bytesToHex(replyPlain), sessionKey)
            }.getOrNull() ?: return null
            val body = byteArrayOf(1, CHALLENGE_REPLY_TYPE.toByte(), 0) + NiuKqiCrypto.hexToBytes(cipher)
            return body + NiuKqiCrypto.hexToBytes(NiuKqiCrypto.checksum(NiuKqiCrypto.bytesToHex(body)))
        } finally {
            plain.fill(0)
            replyPlain.fill(0)
        }
    }
}

/**
 * Attempt-scoped challenge budget shared by the setup transaction and the following
 * read-only poll phase. It answers at most [NIU_FX_HOTSPOT_MAX_CHALLENGES] valid, distinct
 * 01 25 frames using the existing session-bound protocol; malformed, duplicate or replayed
 * traffic never produces a response. Frames are wiped by [clear].
 */
internal class NiuFxHotspotChallengeGuard(
    private val maxResponses: Int = NIU_FX_HOTSPOT_MAX_CHALLENGES,
) {
    private val answeredFrames = ArrayList<ByteArray>()
    private val sentResponses = ArrayList<ByteArray>()

    val answered: Int get() = sentResponses.size

    fun answer(frame: ByteArray, sessionKey: String?): ByteArray? {
        if (answered >= maxResponses) return null
        if (answeredFrames.any { it.contentEquals(frame) }) return null
        val response = NiuFxHotspotProtocol.challengeResponse(frame, sessionKey) ?: return null
        if (sentResponses.any { it.contentEquals(response) }) {
            response.fill(0)
            return null
        }
        answeredFrames += frame.copyOf()
        sentResponses += response.copyOf()
        return response
    }

    fun clear() {
        answeredFrames.forEach { it.fill(0) }
        answeredFrames.clear()
        sentResponses.forEach { it.fill(0) }
        sentResponses.clear()
    }
}

internal enum class NiuFxHotspotWriteKind { PREPARATION, SETUP, CHALLENGE }

internal sealed interface NiuFxHotspotAction {
    data class Write(val kind: NiuFxHotspotWriteKind, val frame: ByteArray) : NiuFxHotspotAction
    data class DelayedWrite(
        val kind: NiuFxHotspotWriteKind,
        val frame: ByteArray,
        val delayMs: Long,
    ) : NiuFxHotspotAction
    data class Finish(val outcome: NiuFxHotspotOutcome) : NiuFxHotspotAction
}

/**
 * Pure, main-confined state machine for one FX setup attempt. It allows exactly one
 * credential write and at most one 01 25 secondary challenge response. Preparation
 * responses are ignored; only a matching setup acknowledgement/rejection is terminal.
 */
internal class NiuFxHotspotSetupSession(
    private val plan: NiuFxHotspotPlan,
    private val sessionKey: () -> String?,
    private val permitted: () -> Boolean,
    private val prepSpacingMs: Long = NIU_FX_HOTSPOT_PREP_SPACING_MS,
    private val challengeGuard: NiuFxHotspotChallengeGuard = NiuFxHotspotChallengeGuard(),
) {
    private enum class Phase { PREPARATION, SETUP, FINISHED }

    private var phase = Phase.PREPARATION
    private var outstanding: NiuFxHotspotWriteKind? = null
    private var setupFrameSent = false
    private var setupWriteSucceeded = false
    private val queuedChallenges = ArrayDeque<ByteArray>()
    private var pendingOutcome: NiuFxHotspotOutcome? = null
    private var outcome: NiuFxHotspotOutcome? = null

    val finished: Boolean get() = outcome != null
    val result: NiuFxHotspotOutcome? get() = outcome
    val hasOutstandingWrite: Boolean get() = outstanding != null
    val didSetupWriteSucceed: Boolean get() = setupWriteSucceeded
    val challenged: Boolean get() = challengeGuard.answered > 0

    private fun wipeQueuedChallenges() {
        while (queuedChallenges.isNotEmpty()) queuedChallenges.removeFirst().fill(0)
    }

    private fun finish(value: NiuFxHotspotOutcome): List<NiuFxHotspotAction> {
        if (outcome != null) return emptyList()
        outcome = value
        phase = Phase.FINISHED
        outstanding = null
        wipeQueuedChallenges()
        return listOf(NiuFxHotspotAction.Finish(value))
    }

    private fun fail(): List<NiuFxHotspotAction> = finish(NiuFxHotspotOutcome.Rejected)

    private fun canProceed(): Boolean = permitted() && sessionKey()?.isNotBlank() == true

    fun start(): List<NiuFxHotspotAction> {
        if (finished) return emptyList()
        if (!canProceed()) return fail()
        if (plan.prepFrames.isEmpty()) return emitSetupWrite()
        outstanding = NiuFxHotspotWriteKind.PREPARATION
        return listOf(NiuFxHotspotAction.Write(NiuFxHotspotWriteKind.PREPARATION, plan.prepFrames[0]))
    }

    private fun emitSetupWrite(): List<NiuFxHotspotAction> {
        if (!canProceed()) return fail()
        phase = Phase.SETUP
        setupFrameSent = true
        outstanding = NiuFxHotspotWriteKind.SETUP
        return listOf(NiuFxHotspotAction.Write(NiuFxHotspotWriteKind.SETUP, plan.setupFrame))
    }

    /** Called only for a delayed action when its timer expires and the write is about to start. */
    fun markWriteStarted(kind: NiuFxHotspotWriteKind): Boolean {
        if (finished || outstanding != null) return false
        if (!canProceed()) {
            finish(NiuFxHotspotOutcome.Rejected)
            return false
        }
        return when (kind) {
            NiuFxHotspotWriteKind.PREPARATION -> {
                if (phase != Phase.PREPARATION) return false
                outstanding = NiuFxHotspotWriteKind.PREPARATION
                true
            }
            NiuFxHotspotWriteKind.SETUP -> {
                if (phase != Phase.PREPARATION) return false
                phase = Phase.SETUP
                setupFrameSent = true
                outstanding = NiuFxHotspotWriteKind.SETUP
                true
            }
            NiuFxHotspotWriteKind.CHALLENGE -> {
                if (phase != Phase.SETUP) return false
                outstanding = NiuFxHotspotWriteKind.CHALLENGE
                true
            }
        }
    }

    fun onWriteCompleted(success: Boolean): List<NiuFxHotspotAction> {
        if (finished) return emptyList()
        val kind = outstanding ?: return emptyList()
        outstanding = null
        if (!success || !permitted()) {
            wipeQueuedChallenges()
            return fail()
        }
        return when (kind) {
            NiuFxHotspotWriteKind.PREPARATION -> {
                if (!canProceed()) return fail()
                currentPrepIndex++
                if (currentPrepIndex < plan.prepFrames.size) {
                    listOf(NiuFxHotspotAction.DelayedWrite(
                        NiuFxHotspotWriteKind.PREPARATION,
                        plan.prepFrames[currentPrepIndex],
                        prepSpacingMs,
                    ))
                } else {
                    listOf(NiuFxHotspotAction.DelayedWrite(
                        NiuFxHotspotWriteKind.SETUP,
                        plan.setupFrame,
                        prepSpacingMs,
                    ))
                }
            }
            NiuFxHotspotWriteKind.SETUP -> {
                setupWriteSucceeded = true
                val queued = queuedChallenges.removeFirstOrNull()
                if (queued != null) {
                    if (!canProceed()) {
                        queued.fill(0)
                        wipeQueuedChallenges()
                        return fail()
                    }
                    outstanding = NiuFxHotspotWriteKind.CHALLENGE
                    listOf(NiuFxHotspotAction.Write(NiuFxHotspotWriteKind.CHALLENGE, queued))
                } else {
                    pendingOutcome?.let { return finish(it) }
                    emptyList()
                }
            }
            NiuFxHotspotWriteKind.CHALLENGE -> {
                if (pendingOutcome != null) return finish(pendingOutcome!!)
                val queued = queuedChallenges.removeFirstOrNull()
                if (queued != null) {
                    if (!canProceed()) {
                        queued.fill(0)
                        wipeQueuedChallenges()
                        return fail()
                    }
                    outstanding = NiuFxHotspotWriteKind.CHALLENGE
                    return listOf(NiuFxHotspotAction.Write(NiuFxHotspotWriteKind.CHALLENGE, queued))
                }
                emptyList()
            }
        }
    }

    private var currentPrepIndex = 0

    fun onNotification(bytes: ByteArray): List<NiuFxHotspotAction> {
        if (finished || phase != Phase.SETUP) return emptyList()
        if (!permitted()) return fail()
        if (pendingOutcome != null) return emptyList()
        if (NiuFxHotspotProtocol.isChallengeFrame(bytes)) {
            val key = sessionKey() ?: return fail()
            val response = challengeGuard.answer(bytes, key) ?: return fail()
            if (outstanding != null) {
                if (queuedChallenges.size >= NIU_FX_HOTSPOT_MAX_CHALLENGES) {
                    response.fill(0)
                    return fail()
                }
                queuedChallenges.addLast(response)
                return emptyList()
            }
            outstanding = NiuFxHotspotWriteKind.CHALLENGE
            return listOf(NiuFxHotspotAction.Write(NiuFxHotspotWriteKind.CHALLENGE, response))
        }
        val reply = runCatching { plan.setup.receive(bytes) }.getOrElse { return fail() }
        val mapped = when (val setupResult = plan.setup.result) {
            NiuHotspotResult.Pending -> return emptyList()
            NiuHotspotResult.Success ->
                if (reply?.singleOrNull() == 1.toByte()) NiuFxHotspotOutcome.Acked
                else NiuFxHotspotOutcome.Rejected
            is NiuHotspotResult.StatusCode -> NiuFxHotspotOutcome.StatusCode(setupResult.code)
            NiuHotspotResult.WifiOccupied -> NiuFxHotspotOutcome.WifiOccupied
            NiuHotspotResult.BluetoothOccupied -> NiuFxHotspotOutcome.BluetoothOccupied
            is NiuHotspotResult.AbnormalCode -> NiuFxHotspotOutcome.Abnormal(setupResult.code)
            NiuHotspotResult.Rejected -> NiuFxHotspotOutcome.Rejected
        }
        pendingOutcome = mapped
        if (outstanding != null) return emptyList()
        return finish(mapped)
    }

    fun onTimeout(): List<NiuFxHotspotAction> {
        if (finished) return emptyList()
        if (!permitted()) return fail()
        val pending = pendingOutcome
        if (pending != null) {
            if (pending == NiuFxHotspotOutcome.Acked) return fail()
            return finish(pending)
        }
        if (setupFrameSent && setupWriteSucceeded && outstanding == null && !plan.setup.hasPartialReply) {
            return finish(NiuFxHotspotOutcome.AckAbsentAfterWrite)
        }
        return fail()
    }

    fun discard() {
        wipeQueuedChallenges()
    }
}

/**
 * Request-time FX wrapper around the existing authorized hotspot business. Non-FX modes
 * keep delegating to the legacy implementation unchanged.
 */
internal class NiuFxPhoneHotspot(
    private val legacy: NiuHotspotBusiness,
    private val exchangeSetup: (NiuFxHotspotPlan, Long, () -> Boolean) -> NiuFxHotspotOutcome,
    private val readFxStatus: (NiuHotspot20, Long) -> ByteArray?,
    private val sessionKey: () -> String?,
    private val negotiatedProtocolVersion: Int,
    val hotspotV21Upgrade: Boolean = false,
    /** Live/authorized context check allowing this owner's own FX task, not other transactions. */
    private val operationAllowed: () -> Boolean = { legacy.authorized() && legacy.navigationIdle() },
    /** Releases any attempt-scoped late-challenge responder when polling ends. */
    private val endAttempt: () -> Unit = {},
    /**
     * Latest validated v21 command-0x02 status notification for this live attempt. Used only
     * when the short query reply does not carry the 40-byte status field.
     */
    private val readStatusNotice: () -> ByteArray? = { null },
) : NiuHotspotBusiness by legacy {
    /** The v21 FX frames are only valid on a negotiated v21 link; v20 keeps the legacy v20 frames. */
    override val supportsFxPhoneHotspot: Boolean
        get() = negotiatedProtocolVersion == 21 && legacy.authorized()

    override fun navigationIdle(): Boolean = legacy.navigationIdle() || operationAllowed()

    private fun current(generation: Long) =
        negotiatedProtocolVersion in setOf(20, 21) &&
            legacy.generation == generation && legacy.authorized() && operationAllowed()

    override fun startFxPhoneHotspotGuarded(
        profile: NiuJoinProfile,
        generation: Long,
        timeoutMs: Long,
        stillValid: () -> Boolean,
    ): NiuNetworkReply {
        val rejected = NiuNetworkReply.Rejected
        if (timeoutMs <= 0 || negotiatedProtocolVersion != 21 || !profile.valid() || profile.password.isEmpty()) return rejected
        if (!current(generation) || !stillValid()) return rejected
        val key = sessionKey() ?: return rejected
        val plan = runCatching { NiuFxHotspotProtocol.plan(profile, key) }.getOrNull() ?: return rejected
        val outcome = try {
            exchangeSetup(plan, timeoutMs) { stillValid() && current(generation) && sessionKey() == key }
        } catch (_: Exception) {
            NiuFxHotspotOutcome.Rejected
        } finally {
            plan.wipe()
        }
        if (!current(generation) || !stillValid() || sessionKey() != key) return rejected
        return outcome.toNetworkReply()
    }

    override fun readFxHotspotStatus(
        generation: Long,
        timeoutMs: Long,
    ): NiuAuthorizedProjectionStatusReply? {
        if (timeoutMs <= 0 || negotiatedProtocolVersion != 21 || !current(generation)) return null
        val key = sessionKey() ?: return null
        val query = runCatching { NiuFxHotspotProtocol.query(key) }.getOrNull() ?: return null
        val reply = try {
            readFxStatus(query, timeoutMs)
        } catch (_: Exception) {
            null
        } finally {
            query.frame.fill(0)
        }
        var data: ByteArray? = reply?.takeIf { it.size == 40 }
        if (data == null && reply != null) {
            // Some v21 dashboards answer the ordinary table with a short 0x81 reply and expose
            // the 40-byte status only through the CAN table (or proactive 0x02 notifications).
            // Try that table once per poll; a complete ordinary reply never reaches this branch.
            val can = runCatching { NiuFxHotspotProtocol.query(key, canBus = true) }.getOrNull()
            if (can != null) {
                try {
                    data = try {
                        readFxStatus(can, minOf(timeoutMs, 1_200L))
                    } catch (_: Exception) {
                        null
                    }?.takeIf { it.size == 40 }
                } finally {
                    can.frame.fill(0)
                }
            }
        }
        if (data == null) {
            data = runCatching { readStatusNotice() }.getOrNull()?.takeIf { it.size == 40 }
        }
        if (!current(generation) || data == null || data.size != 40) return null
        return NiuAuthorizedProjectionStatusReply(
            generation,
            NiuProjectionNavigationReply.ALLOWED_IDLE,
            data.copyOf(),
        )
    }

    override fun endFxHotspotAttempt(generation: Long) {
        if (negotiatedProtocolVersion !in setOf(20, 21) || legacy.generation != generation) return
        runCatching { endAttempt() }
    }
}
