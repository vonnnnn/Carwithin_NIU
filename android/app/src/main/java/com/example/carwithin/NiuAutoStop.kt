package com.example.carwithin

import android.content.Context

/**
 * Single shared NIU auto-stop preference. Independent from the launch auto-start key;
 * stored in a dedicated named file so Service and Activity agree regardless of applicationId.
 */
internal object NiuAutoStopSettings {
    const val PREFERENCE_KEY = "niu.autoStopOnDisconnect"
    const val GRACE_MS = 3_000L
    private const val PREFERENCES_FILE = "niu_auto_stop"

    private fun preferences(context: Context) =
        context.applicationContext.getSharedPreferences(PREFERENCES_FILE, Context.MODE_PRIVATE)

    fun enabled(context: Context): Boolean =
        preferences(context).getBoolean(PREFERENCE_KEY, false)

    fun setEnabled(context: Context, enabled: Boolean) {
        preferences(context).edit().putBoolean(PREFERENCE_KEY, enabled).apply()
    }
}

internal enum class NiuAutoStopLink { WIFI, BLE }

/**
 * Pure debounced auto-stop state machine for one NIU projection session.
 *
 * The caller feeds authoritative live link state. Only links belonging to the selected
 * vehicle/session and actually connected when projection is armed are relevant; a
 * never-connected auxiliary BLE link is never awaited. All relevant links must stay down
 * for the full grace period before [update] reports due. The caller rechecks current state
 * and calls [confirmAndFire] before invoking the normal stop flow.
 */
internal class NiuAutoStopPolicy(private val graceMs: Long = NiuAutoStopSettings.GRACE_MS) {
    private var session: String? = null
    private var armed = false
    private var deadline: Long? = null
    private var firedSession: String? = null

    val isArmed: Boolean get() = armed

    fun reset() {
        session = null
        armed = false
        deadline = null
        firedSession = null
    }

    fun disarm() {
        armed = false
        deadline = null
    }

    /**
     * Feed the current authoritative state. Returns true when the grace deadline has been
     * reached; the caller must recheck the current session and setting and call
     * [confirmAndFire] before stopping.
     */
    fun update(
        enabled: Boolean,
        session: String?,
        primary: NiuAutoStopLink?,
        sessionActive: Boolean,
        primaryConnected: Boolean,
        connected: Set<NiuAutoStopLink>,
        now: Long,
    ): Boolean {
        if (!enabled || session == null || primary == null || !sessionActive) {
            disarm()
            this.session = null
            firedSession = null
            return false
        }
        if (session != this.session) {
            disarm()
            this.session = session
            firedSession = null
        }
        if (firedSession == session) return false
        val relevant = when (primary) {
            NiuAutoStopLink.WIFI -> setOf(NiuAutoStopLink.WIFI, NiuAutoStopLink.BLE)
            NiuAutoStopLink.BLE -> setOf(NiuAutoStopLink.BLE)
        }
        val live = connected.any { it in relevant }
        if (!armed) {
            if (!primaryConnected) {
                deadline = null
                return false
            }
            armed = true
            deadline = null
            return false
        }
        if (live) {
            deadline = null
            return false
        }
        val due = deadline ?: (now + graceMs).also { deadline = it }
        return now >= due
    }

    /** Final recheck immediately before the manual stop flow. Returns true once per session. */
    fun confirmAndFire(currentSession: String?, currentEnabled: Boolean): Boolean {
        if (!armed || !currentEnabled || currentSession == null || currentSession != session) return false
        if (deadline == null || firedSession == currentSession) return false
        firedSession = currentSession
        disarm()
        return true
    }
}
