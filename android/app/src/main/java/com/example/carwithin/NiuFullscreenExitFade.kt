package com.example.carwithin

/**
 * Fullscreen exit button idle fade policy. The button stays enabled and clickable at
 * IDLE_ALPHA; any touch on the video picture restores full opacity and restarts the timer.
 */
internal object NiuFullscreenExitFadePolicy {
    const val IDLE_DELAY_MS = 5_000L
    const val FADE_OUT_DURATION_MS = 300
    const val FADE_IN_DURATION_MS = 180
    const val IDLE_ALPHA = 0.3f
    const val VISIBLE_ALPHA = 1f
}
