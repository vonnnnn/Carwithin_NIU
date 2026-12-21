package com.example.carwithin

/** The AP reply uses 0x28 as length. Never relax the ordinary WLAN decoder for it. */
internal data class NiuDashboardStatus(val tcp: Int, val server: NiuIpv4?) {
    val ready get() = tcp == 2 && server != null

    companion object {
        fun parse(bytes: ByteArray): NiuDashboardStatus? {
            if (bytes.size != 40 || bytes[0] != 0x4e.toByte() || bytes[1] != 0x57.toByte() ||
                bytes[2] != 40.toByte() || bytes[3] != 1.toByte() || bytes[8] != 2.toByte() ||
                bytes[9].toInt() !in 0..2 || (10..39).any { bytes[it].toInt() != 0 }) return null
            val ip = NiuIpv4((4..7).fold(0) { v, i -> (v shl 8) or (bytes[i].toInt() and 255) })
            val tcp = bytes[9].toInt()
            if (ip.value == 0) return if (tcp == 2) null else NiuDashboardStatus(tcp, null)
            val address = ip.toInet4Address()
            if (address.isLoopbackAddress || address.isLinkLocalAddress ||
                (ip.value ushr 24) !in 1..223 || ip.value and 255 == 255) return null
            return NiuDashboardStatus(tcp, ip)
        }
    }
}

/** An explicit refusal or an invalid session must never count as a missing answer. */
internal data class NiuDashboardRead(val status: NiuDashboardStatus?, val blocked: Boolean = false)

/** Runtime recovery still requires two explicit "closed, no IP" reports. */
internal class NiuDashboardRecovery {
    companion object {
        const val RESTART_CHECKS = 4
        const val RESTART_INTERVAL_MS = 1000L
    }
    enum class Step { POLL, REOPEN, READY, STOP, COLD_START }
    private var unknownReads = 0

    // Only the foreground start dialog can request a fresh AP after four unknown reads.
    fun launchStep(read: NiuDashboardRead, check: Int, userStart: Boolean): Step {
        if (read.blocked) return Step.STOP
        if (userStart && read.status == null && check == unknownReads + 1) {
            unknownReads++
            if (unknownReads == RESTART_CHECKS && !reopened) {
                reopened = true
                return Step.COLD_START
            }
        }
        return restartStep(read.status, check)
    }

    // Only use while the same authorized dashboard session is live.
    fun restartStep(status: NiuDashboardStatus?, check: Int): Step {
        val step = observe(status)
        if (step == Step.READY || step == Step.REOPEN) return step
        return if (check < RESTART_CHECKS) Step.POLL else Step.STOP
    }

    // Only a previously streaming session may reuse the locked-screen route.
    var requireFreshStatus = false
        private set
    fun requireStartupCheck() { requireFreshStatus = true }

    // One escalation per outage. The caller resets the policy after the new IDR.
    private var missingAcks = 0
    private var escalated = false
    var rejoinRequired = false
        private set
    fun recordFailure(ackTimeout: Boolean) {
        missingAcks = if (ackTimeout) missingAcks + 1 else 0
        rejoinRequired = missingAcks == 2 && !escalated
        if (rejoinRequired) escalated = true
    }

    private var closedSamples = 0
    private var reopened = false
    fun observe(status: NiuDashboardStatus?): Step {
        if (status?.tcp == 0 && status.server == null && !reopened) {
            if (++closedSamples >= 2) {
                reopened = true
                return Step.REOPEN
            }
        } else closedSamples = 0
        return when {
            status == null -> Step.STOP
            status.ready -> Step.READY
            else -> Step.POLL
        }
    }
}

// Per output. A static CarLife image alone never tears down a working source.
internal class NiuDashboardSourceWatch {
    private var lastReply: Long? = null
    private var lastProbe: Long? = null
    private var lastRestart: Long? = null
    private var attempts = 0
    private var failedFrame: Long? = null

    fun probeOnReply(now: Long, frame: Long): Boolean {
        lastReply = now
        if (frame <= 0 || now - frame < 6000 || attempts >= 2) return false
        if (lastProbe?.let { now - it < 3000 } == true) return false
        lastProbe = now
        return true
    }

    fun probeResult(now: Long, frame: Long, sent: Boolean): Boolean {
        val failedAgain = !sent && failedFrame == frame
        failedFrame = if (sent) null else frame
        return failedAgain && restart(now)
    }

    fun restart(now: Long): Boolean {
        val reply = lastReply ?: return false
        if (now - reply >= 6000 || attempts >= 2 || lastRestart?.let { now - it < 30000 } == true) return false
        lastRestart = now
        failedFrame = null
        attempts++
        return true
    }
}

internal fun interface NiuDashboardRouteRecovery {
    fun restore(policy: NiuDashboardRecovery, stopped: java.util.function.BooleanSupplier): P2pController.Route?
}

internal fun niuDashboardRetryJoin(outcome: NiuDashboardJoinOutcome): Boolean =
    outcome is NiuDashboardJoinOutcome.Failed && (outcome.message.startsWith("目标 Wi-Fi 未分配有效 IPv4") ||
        outcome.message.startsWith("入网超时") || outcome.message.startsWith("已失去指定 Wi-Fi"))
