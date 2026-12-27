package com.example.carwithin

/**
 * First-launch system battery-policy request.
 *
 * The prompt is shown at most once per installation and only when this app is not
 * already exempt from battery optimizations. Declining keeps the existing manual
 * settings entry available.
 */
internal object BatteryOptimizationPrompt {
    const val PREF_KEY = "niu.requestIgnoreBatteryOptimizations.v1"

    data class FirstLaunchDecision(val markHandled: Boolean, val request: Boolean)

    fun firstLaunch(unrestricted: Boolean, alreadyHandled: Boolean): FirstLaunchDecision =
        if (alreadyHandled) FirstLaunchDecision(markHandled = false, request = false)
        else FirstLaunchDecision(markHandled = true, request = !unrestricted)
}
