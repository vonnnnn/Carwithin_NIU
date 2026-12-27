package com.example.carwithin

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BatteryOptimizationPromptTest {
    @Test fun firstLaunchRequestsWhenUnrestrictedIsMissing() {
        val decision = BatteryOptimizationPrompt.firstLaunch(unrestricted = false, alreadyHandled = false)
        assertTrue(decision.markHandled)
        assertTrue(decision.request)
    }

    @Test fun firstLaunchMarksHandledWhenAlreadyUnrestricted() {
        val decision = BatteryOptimizationPrompt.firstLaunch(unrestricted = true, alreadyHandled = false)
        assertTrue(decision.markHandled)
        assertFalse(decision.request)
    }

    @Test fun laterLaunchesDoNotPromptAgain() {
        val decision = BatteryOptimizationPrompt.firstLaunch(unrestricted = false, alreadyHandled = true)
        assertFalse(decision.markHandled)
        assertFalse(decision.request)
    }
}
