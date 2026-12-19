package com.example.carwithin;

/**
 * Per-session static-picture refresh state. Disabled by default; only the compatibility
 * sessions of NX Hyper / U3 Pro configure it when the user enables an interval. Animation
 * styles run continuously at 10 Hz while static; dim/black emit one flash frame followed by
 * a forced restore keyframe so the dashboard never stays dark.
 */
final class NiuStaticRefresh {
    static final int STYLE_BREATHE = 0;
    static final int STYLE_WATER = 1;
    static final int STYLE_DIM = 2;
    static final int STYLE_BLACK = 3;

    enum Effect {
        NONE,
        BREATHE,
        WATER,
        DIM,
        BLACK,
        RESTORE,
    }

    private boolean enabled;
    private int style = STYLE_BREATHE;
    private boolean glow;
    private long intervalMs;
    private boolean activeDelay;
    private long lastActivityMs;
    private long lastFlashMs;
    private boolean sawPicture;
    private boolean animationActive;
    private boolean pendingFlash;
    private boolean pendingRestore;
    private boolean keyframeRequest;
    private long lastAnimationPhase = Long.MIN_VALUE;

    void configure(long nowMs, int intervalSeconds, int styleOrdinal, boolean glowEnabled, int activeDelayMs) {
        this.intervalMs = Math.max(0, intervalSeconds) * 1000L;
        this.style = styleOrdinal == STYLE_WATER || styleOrdinal == STYLE_DIM || styleOrdinal == STYLE_BLACK
            ? styleOrdinal : STYLE_BREATHE;
        this.glow = glowEnabled;
        this.activeDelay = activeDelayMs > 0;
        this.enabled = intervalMs > 0L && !activeDelay;
        this.lastActivityMs = nowMs;
        this.lastFlashMs = nowMs;
        this.sawPicture = false;
        this.animationActive = false;
        this.pendingFlash = false;
        this.pendingRestore = false;
        this.keyframeRequest = false;
        this.lastAnimationPhase = Long.MIN_VALUE;
    }

    boolean enabled() {
        return enabled;
    }

    boolean isAnimationStyle() {
        return style == STYLE_BREATHE || style == STYLE_WATER;
    }

    boolean glowEnabled() {
        return glow && isAnimationStyle();
    }

    /**
     * Animation styles own the still-picture cadence, so the legacy periodic soft refresh
     * must stay quiet for the whole animation session, including the wait before the
     * configured still interval is reached. Dim/black keep their normal one-shot flash path.
     */
    boolean suppressesPeriodicAutoRefresh() {
        return enabled && isAnimationStyle();
    }

    /** 100 ms animation phase, matching the overlay's 10 Hz phase time. */
    static long animationPhase(long nowMs) {
        return Math.floorDiv(nowMs, 100L);
    }

    /** True only when continuous animation is active and this 100 ms phase has not been drawn. */
    boolean animationPhaseDue(long nowMs) {
        return animationActive && isAnimationStyle() && animationPhase(nowMs) != lastAnimationPhase;
    }

    void noteFirstPicture(long nowMs) {
        if (!sawPicture) {
            sawPicture = true;
            lastActivityMs = nowMs;
            lastFlashMs = nowMs;
        }
    }

    /** Real source motion or an explicit refresh immediately exits any animation/flash. */
    void noteActivity(long nowMs) {
        boolean wasActive = animationActive || pendingFlash || pendingRestore;
        lastActivityMs = nowMs;
        animationActive = false;
        pendingFlash = false;
        pendingRestore = false;
        lastAnimationPhase = Long.MIN_VALUE;
        if (wasActive) keyframeRequest = true;
    }

    boolean hasPendingFrame() {
        return pendingFlash || pendingRestore;
    }

    void noteImportantFrame() {
        keyframeRequest = true;
    }

    boolean isKeyframeRequested() {
        return keyframeRequest;
    }

    boolean consumeKeyframeRequest() {
        boolean value = keyframeRequest;
        keyframeRequest = false;
        return value;
    }

    /** Updates timers and returns whether continuous animation is active at this instant. */
    boolean update(long nowMs, boolean hasPicture) {
        if (!enabled || !hasPicture || !sawPicture) {
            if (animationActive || pendingFlash || pendingRestore) keyframeRequest = true;
            animationActive = false;
            pendingFlash = false;
            pendingRestore = false;
            lastAnimationPhase = Long.MIN_VALUE;
            return false;
        }
        if (isAnimationStyle()) {
            boolean next = nowMs - lastActivityMs >= intervalMs;
            if (next != animationActive) {
                animationActive = next;
                lastAnimationPhase = Long.MIN_VALUE;
                if (!next) keyframeRequest = true;
            }
            return animationActive;
        }
        animationActive = false;
        if (!pendingFlash && !pendingRestore && nowMs - lastActivityMs >= intervalMs
            && nowMs - lastFlashMs >= intervalMs) {
            pendingFlash = true;
            lastFlashMs = nowMs;
        }
        return false;
    }

    boolean hasPendingFlash() {
        return pendingFlash;
    }

    boolean hasPendingRestore() {
        return pendingRestore;
    }

    /**
     * Consumes the effect for a frame that is actually reaching the encoder. Dim/black returns
     * the flash once and then RESTORE once, each with a keyframe request.
     */
    Effect beginFrame(long nowMs, boolean animationActiveNow) {
        if (pendingFlash) {
            pendingFlash = false;
            pendingRestore = true;
            keyframeRequest = true;
            return switch (style) {
                case STYLE_DIM -> Effect.DIM;
                case STYLE_BLACK -> Effect.BLACK;
                default -> Effect.NONE;
            };
        }
        if (pendingRestore) {
            pendingRestore = false;
            keyframeRequest = true;
            return Effect.RESTORE;
        }
        if (animationActiveNow && isAnimationStyle()) {
            long phase = animationPhase(nowMs);
            if (phase == lastAnimationPhase) return Effect.NONE;
            lastAnimationPhase = phase;
            return style == STYLE_WATER ? Effect.WATER : Effect.BREATHE;
        }
        return Effect.NONE;
    }
}
