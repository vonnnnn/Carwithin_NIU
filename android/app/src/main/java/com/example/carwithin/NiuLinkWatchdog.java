package com.example.carwithin;

/**
 * Per-session link watchdog for the NX Hyper / U3 Pro dashboard-hotspot compatibility chain.
 * Pure time/base state so boundary behavior stays deterministic and testable.
 *
 * <p>All checks are disabled until the first video write succeeds (startup wait excluded),
 * and stop permanently on active cancellation, explicit refusal or a terminal failure.
 */
final class NiuLinkWatchdog {
    enum Trigger {
        NONE,
        REPLY_IDLE,
        WRITE_STALL,
        BACKLOG,
    }

    static final long REPLY_IDLE_NANOS = 20_000_000_000L;
    static final long SOURCE_RECENT_NANOS = 2_000_000_000L;
    static final long WRITE_STALL_NANOS = 4_000_000_000L;
    static final long BACKLOG_DURATION_NANOS = 3_000_000_000L;
    static final long BACKLOG_LIMIT_BYTES = 96L * 1024L;

    private boolean enabled;
    private boolean stopped;
    private boolean runtimeStarted;
    private long lastInboundDataNanos;
    private long lastSuccessfulWriteNanos;
    private long lastSourceActivityNanos;
    private long backlogSinceNanos;
    private long extraWriteStallNanos;

    synchronized void setWriteStallMarginNanos(long marginNanos) {
        extraWriteStallNanos = Math.max(0L, marginNanos);
    }

    synchronized void reset(long nowNanos, boolean enabled) {
        this.enabled = enabled;
        stopped = false;
        runtimeStarted = false;
        lastInboundDataNanos = nowNanos;
        lastSuccessfulWriteNanos = 0L;
        lastSourceActivityNanos = 0L;
        backlogSinceNanos = 0L;
    }

    synchronized boolean enabled() {
        return enabled;
    }

    synchronized boolean runtimeStarted() {
        return runtimeStarted;
    }

    synchronized void noteInboundData(long nowNanos) {
        lastInboundDataNanos = nowNanos;
    }

    synchronized void noteSuccessfulWrite(long nowNanos) {
        lastSuccessfulWriteNanos = nowNanos;
    }

    synchronized void markRuntimeStarted(long nowNanos) {
        runtimeStarted = true;
        if (lastSuccessfulWriteNanos <= 0L) lastSuccessfulWriteNanos = nowNanos;
    }

    synchronized void noteSourceActivity(long nowNanos) {
        lastSourceActivityNanos = nowNanos;
    }

    synchronized void stop() {
        stopped = true;
    }

    Trigger evaluate(long nowNanos, long pendingOutputBytes) {
        return evaluate(nowNanos, pendingOutputBytes, true);
    }

    synchronized Trigger evaluate(long nowNanos, long pendingOutputBytes, boolean checkReplyIdle) {
        if (!enabled || stopped || !runtimeStarted) return Trigger.NONE;
        if (checkReplyIdle && lastInboundDataNanos >= 0L && nowNanos - lastInboundDataNanos >= REPLY_IDLE_NANOS) {
            return Trigger.REPLY_IDLE;
        }
        if (lastSourceActivityNanos > 0L
            && nowNanos >= lastSourceActivityNanos
            && nowNanos - lastSourceActivityNanos <= SOURCE_RECENT_NANOS
            && lastSuccessfulWriteNanos > 0L
            && nowNanos - lastSuccessfulWriteNanos > WRITE_STALL_NANOS + extraWriteStallNanos) {
            return Trigger.WRITE_STALL;
        }
        if (pendingOutputBytes > BACKLOG_LIMIT_BYTES) {
            if (backlogSinceNanos == 0L) backlogSinceNanos = nowNanos;
            else if (nowNanos - backlogSinceNanos > BACKLOG_DURATION_NANOS) return Trigger.BACKLOG;
        } else {
            // Includes the unsupported sentinel (-1): never keep a stale backlog timer.
            backlogSinceNanos = 0L;
        }
        return Trigger.NONE;
    }

    static String message(Trigger trigger) {
        return switch (trigger) {
            case REPLY_IDLE -> "仪表回包 20 秒无数据，链路卡顿自动重连";
            case WRITE_STALL -> "有新源但超过 4 秒无成功写入，链路卡顿自动重连";
            case BACKLOG -> "TCP 待发送持续超过 96 KiB 3 秒，链路积压自动重连";
            default -> "";
        };
    }
}
