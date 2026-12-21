package com.example.carwithin

/** Only the manual repair dialog creates this. Never rearm on a timeout or try a second bus. */
internal class NiuDashboardRestartAttempt {
    private var consumed = false

    @Synchronized
    fun claim(protocolVersion: Int, canBus: Boolean?): NiuHotspot20? {
        if (consumed || protocolVersion != 21) return null
        val op = NiuHotspot20.restartDashboard(canBus) ?: return null
        consumed = true
        return op
    }
}
