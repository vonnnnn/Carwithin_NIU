package com.example.carwithin;

/**
 * Compatibility-mode adaptive fragment pacing. The whole access-unit size chooses one of
 * the fixed tiers (&lt;8 / &lt;16 / &lt;24 / &lt;32 / other KiB =&gt; 0.5 / 1 / 2 / 4 / 6 ms);
 * the user's fragment delay (in milliseconds) is always a lower bound.
 */
final class NiuAdaptiveFragmentPacing {
    private static final long HALF_MILLI_NANOS = 500_000L;

    private NiuAdaptiveFragmentPacing() {}

    static long delayNanos(int frameBytes, int userDelayMs) {
        long tierMicros;
        if (frameBytes < 8 * 1024) tierMicros = 500L;
        else if (frameBytes < 16 * 1024) tierMicros = 1_000L;
        else if (frameBytes < 24 * 1024) tierMicros = 2_000L;
        else if (frameBytes < 32 * 1024) tierMicros = 4_000L;
        else tierMicros = 6_000L;
        long userNanos = Math.max(0, Math.min(100, userDelayMs)) * 1_000_000L;
        return Math.max(tierMicros * 1_000L, userNanos);
    }

    static double delayMillis(int frameBytes, int userDelayMs) {
        return delayNanos(frameBytes, userDelayMs) / 1_000_000.0;
    }
}
