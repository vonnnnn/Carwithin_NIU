package com.example.carwithin;

/**
 * Optional Android NIO compatibility idle policy. When explicitly enabled, a successful write
 * idle over 3 seconds triggers a heartbeat and a read idle over 10 seconds (based only on
 * valid replies) is treated as a timeout. Disabled keeps the existing periodic heartbeat and
 * configured timeout behavior unchanged.
 */
final class NiuIdleHeartbeatPolicy {
    static final long WRITE_IDLE_NANOS = 3_000_000_000L;
    static final long READ_IDLE_NANOS = 10_000_000_000L;
    static final int P2P_HEARTBEAT_SECONDS = 2;
    static final int P2P_REPLY_TIMEOUT_SECONDS = 30;

    private NiuIdleHeartbeatPolicy() {}

    /** Main heartbeat off disables every heartbeat and the idle policy as well. */
    static boolean idleModeActive(boolean heartbeatEnabled, boolean idleEnabled) {
        return heartbeatEnabled && idleEnabled;
    }

    /** Compatibility idle mode replaces periodic sending; the two modes never overlap. */
    static boolean periodicModeActive(boolean heartbeatEnabled, boolean idleEnabled) {
        return heartbeatEnabled && !idleEnabled;
    }

    static boolean writeIdleDue(boolean enabled, long lastSuccessfulWriteNanos, long nowNanos) {
        return writeIdleDue(enabled, lastSuccessfulWriteNanos, nowNanos, WRITE_IDLE_NANOS);
    }

    static boolean writeIdleDue(boolean enabled, long lastSuccessfulWriteNanos, long nowNanos,
                                long idleWindowNanos) {
        return enabled && lastSuccessfulWriteNanos > 0 && nowNanos > lastSuccessfulWriteNanos
            && nowNanos - lastSuccessfulWriteNanos > idleWindowNanos;
    }

    static boolean readIdleExpired(boolean enabled, long lastValidReplyNanos, long nowNanos) {
        return readIdleExpired(enabled, lastValidReplyNanos, nowNanos, READ_IDLE_NANOS);
    }

    static boolean readIdleExpired(boolean enabled, long lastValidReplyNanos, long nowNanos,
                                   long idleWindowNanos) {
        return enabled && lastValidReplyNanos > 0 && nowNanos > lastValidReplyNanos
            && nowNanos - lastValidReplyNanos > idleWindowNanos;
    }

    /** Periodic heartbeat is never sent before the first frame has actually started the session. */
    static boolean periodicHeartbeatDue(
        boolean firstFrameSent,
        boolean heartbeatEnabled,
        boolean idleEnabled,
        long nextBeatElapsedMs,
        long nowElapsedMs
    ) {
        return firstFrameSent && periodicModeActive(heartbeatEnabled, idleEnabled)
            && nowElapsedMs >= nextBeatElapsedMs;
    }

    /** Idle compatibility checks the connection's own >3s write-idle gate; never before first frame. */
    static boolean idleHeartbeatEligible(
        boolean firstFrameSent,
        boolean heartbeatEnabled,
        boolean idleEnabled
    ) {
        return firstFrameSent && idleModeActive(heartbeatEnabled, idleEnabled);
    }
}
