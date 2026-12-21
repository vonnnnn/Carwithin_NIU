package com.example.carwithin

/** Per phone-hotspot or compatible Wi-Fi output. Accessed only by the main-thread error handler. */
internal class NiuDecoderRecovery {
    private val restarts = ArrayDeque<Long>()

    fun tryRestart(nowMs: Long): Boolean {
        while (restarts.isNotEmpty() && nowMs - restarts.first() >= 30_000L) restarts.removeFirst()
        if (restarts.size >= 2) return false
        restarts.addLast(nowMs)
        return true
    }
}
