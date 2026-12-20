package com.example.carwithin

/**
 * Thin state wrapper around [NiuKqiHandshake] for one BLE connection.
 *
 * It owns no I/O: the controller writes [NiuKqiAuthStep.Write] frames to the
 * vehicle's writable characteristic, forwards notifications to [accept], and
 * applies its own timeout. Frame filtering keeps unrelated business
 * notifications from being consumed by the handshake.
 */
internal sealed interface NiuKqiAuthStep {
    /** Write this lowercase hex frame and wait for the next notification. */
    data class Write(val frameHex: String) : NiuKqiAuthStep

    /** Terminal. The caller must clear its session and never reuse it. */
    data class Done(val result: NiuKqiAuthResult) : NiuKqiAuthStep
}

internal sealed interface NiuKqiAuthResult {
    /** Both verifies passed. [sessionKeyHex] is the protocol-20 session key. */
    data class Authorized(val sessionKeyHex: String) : NiuKqiAuthResult

    /** The vehicle rejected the credential; retrying with the same secret is pointless. */
    data class Rejected(val step: Int, val detail: String) : NiuKqiAuthResult

    /** Timeout, malformed reply, disconnect or cancelled. */
    data class Failed(val reason: String) : NiuKqiAuthResult
}

internal class NiuKqiAuthSession(
    private val credentials: NiuKqiCredentials,
    nowSeconds: Long = System.currentTimeMillis() / 1000L,
    randomSource: (Int) -> String = NiuKqiCrypto::randomHex,
) {
    private val handshake = NiuKqiHandshake(
        password = credentials.blePassword,
        mac = credentials.bleMac,
        protocolVersion = credentials.protocolVersion,
        nowSeconds = nowSeconds,
        randomSource = randomSource,
    )

    var result: NiuKqiAuthResult? = null
        private set

    val isFinished: Boolean get() = result != null

    fun start(): NiuKqiAuthStep = map(handshake.start())

    fun accept(value: ByteArray): NiuKqiAuthStep? {
        if (isFinished) return null
        val hex = NiuKqiCrypto.bytesToHex(value)
        if (!isHandshakeReply(hex)) return null
        return map(handshake.accept(hex))
    }

    fun fail(reason: String): NiuKqiAuthStep.Done {
        val done = NiuKqiAuthResult.Failed(reason)
        result = done
        return NiuKqiAuthStep.Done(done)
    }

    private fun map(outcome: NiuKqiHandshakeOutcome): NiuKqiAuthStep {
        return when (outcome) {
            is NiuKqiHandshakeOutcome.Send -> NiuKqiAuthStep.Write(outcome.frameHex)
            is NiuKqiHandshakeOutcome.Authorized -> {
                val done = NiuKqiAuthResult.Authorized(outcome.sessionKeyHex)
                result = done
                NiuKqiAuthStep.Done(done)
            }
            is NiuKqiHandshakeOutcome.Rejected -> {
                val done = NiuKqiAuthResult.Rejected(outcome.step, outcome.detail)
                result = done
                NiuKqiAuthStep.Done(done)
            }
            is NiuKqiHandshakeOutcome.ProtocolError -> {
                val done = NiuKqiAuthResult.Failed(outcome.detail)
                result = done
                NiuKqiAuthStep.Done(done)
            }
        }
    }

    private fun isHandshakeReply(hex: String): Boolean {
        if (hex.length != 38 && hex.length != 40) return false
        return when (hex.take(4)) {
            "01a3", "01c3", "0183", "01b4", "01d4", "01f4", "0194" -> true
            else -> false
        }
    }
}

/**
 * The official handshake is a fixed two-step exchange; anything else arriving
 * on the same characteristic during that window is not a verify reply.
 */
internal fun NiuKqiAuthStep.isTerminal(): Boolean = this is NiuKqiAuthStep.Done

/** Main thread only. A reply may advance the handshake only after its write succeeded. */
internal class NiuAuthWriteOrder {
    private var pending: NiuKqiAuthStep? = null
    val waiting get() = pending != null
    fun deferUntilWritten(step: NiuKqiAuthStep, writing: Boolean): Boolean {
        if (!writing) return false
        if (!waiting) pending = step
        return true
    }
    fun take(): NiuKqiAuthStep? = pending.also { clear() }
    fun clear() { pending = null }
}
