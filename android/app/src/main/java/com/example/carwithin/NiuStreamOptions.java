package com.example.carwithin;

/**
 * Optional NIU Wi-Fi tuning shared by the settings UI and the encoder/transport core.
 *
 * <p>The UI constructs this record positionally and passes it as the final
 * {@code InstrumentOutput} constructor argument. Every field is independent: the
 * checksum, fragment pacing, refresh policy, declared SPS level, strict navigation
 * confirmation, heartbeats, reply logging and dynamic cadence never imply one another.
 *
 * <p>The seven-argument constructor is retained for older callers and keeps the legacy
 * behavior: CRC16, single write, no injected refresh, 1 s GOP, auto SPS, lenient start,
 * a 2 s heartbeat and no reply logging.
 */
public record NiuStreamOptions(
    boolean checksum,
    boolean fragmentedWrite,
    int fragmentDelayMs,
    int autoRefreshMs,
    boolean refreshAfterMotion,
    int keyframeSeconds,
    int spsLevel,
    boolean strictNavigation,
    boolean heartbeatEnabled,
    int heartbeatIntervalSeconds,
    int heartbeatTimeoutSeconds,
    boolean replyLogging,
    boolean dynamicFps,
    int sourceFps,
    boolean separateParameterSets,
    boolean sendParameterSetsOnChange,
    boolean idleHeartbeatEnabled,
    boolean keyframeMergeEnabled,
    /** NX direct compatible launch: 05/09 then 05/07 without waiting 06/07, 2s periodic heartbeat, 30s reply timeout. */
    boolean nxCompatibleStartup,
    /** NX Hyper / U3 Pro dashboard-hotspot compatibility chain. */
    boolean dashboardHotspotCompat,
    /** Adaptive fragment pacing: frame-size tiers with the user delay as a lower bound. */
    boolean adaptiveFragmentPacing,
    /** Compatibility link watchdog: 20 s reply / 4 s write stall / 96 KiB backlog 3 s. */
    boolean autoReconnectOnStall,
    /** Active delivery delay in milliseconds; 0 disables the bounded frame queue. */
    int activeDelayMs,
    /** Static refresh interval in seconds; 0 (default) keeps the legacy static path only. */
    int staticFlashSeconds,
    /** 0 breathe / 1 water / 2 dim / 3 black. */
    int staticFlashStyle,
    /** Optional moving white glow ring; only effective with breathe/water animation. */
    boolean staticFlashGlow,
    /** Optional 1.5.44 SPS level strategy and long-GOP suppression while animating. */
    boolean encodingStrategy,
    /** Active phone-hotspot runtime: bounded TCP wait, strict ACK and idle heartbeat. */
    boolean phoneHotspot,
    /** Optional phone-hotspot-only low-bitrate adaptive encoding/send cadence. */
    boolean phoneHotspotLowBitrateAdaptive,
    boolean wifiDirect,
    NiuFrameOptions frames,
    boolean dashboardAP,
    /** NXT Hyper / NX Hyper Android official phone-hotspot capture: two 05/07 starts, SPS/PPS once. */
    boolean phoneHotspotCaptureStartup,
    /** NX Hyper v21 capture: 05/09 pre-handshake, then two 05/07 ~427 ms apart. NXT Hyper v20 keeps two 05/07 only. */
    boolean phoneHotspotCaptureHandshake
) {
    /** H.264 levels offered by the settings UI; 0 keeps the encoder's original SPS. */
    public static final int SPS_AUTO = 0;

    public NiuStreamOptions {
        // Older callers can still supply the old idle-only settings for NX direct.
        wifiDirect |= nxCompatibleStartup;
        dashboardAP = dashboardAP && dashboardHotspotCompat && !wifiDirect && !phoneHotspot;
        phoneHotspotCaptureStartup &= phoneHotspot;
        phoneHotspotCaptureHandshake &= phoneHotspotCaptureStartup;
        if (wifiDirect) {
            heartbeatEnabled = true;
            idleHeartbeatEnabled = false;
            heartbeatIntervalSeconds = NiuIdleHeartbeatPolicy.P2P_HEARTBEAT_SECONDS;
            heartbeatTimeoutSeconds = NiuIdleHeartbeatPolicy.P2P_REPLY_TIMEOUT_SECONDS;
        }
        fragmentDelayMs = Math.max(0, Math.min(100, fragmentDelayMs));
        autoRefreshMs = Math.max(0, autoRefreshMs);
        // Supported keyframe intervals are 1/2/3/5 s; keep the legacy 1..2 fallback for
        // other values so old callers remain safely bounded.
        if (keyframeSeconds != 3 && keyframeSeconds != 5) {
            keyframeSeconds = Math.max(1, Math.min(2, keyframeSeconds));
        }
        if (spsLevel != 22 && spsLevel != 30 && spsLevel != 31 && spsLevel != 32
            && spsLevel != 40 && spsLevel != 42) spsLevel = SPS_AUTO;
        if (heartbeatIntervalSeconds != 1 && heartbeatIntervalSeconds != 2
            && heartbeatIntervalSeconds != 3 && heartbeatIntervalSeconds != 5) {
            heartbeatIntervalSeconds = 2;
        }
        if (heartbeatTimeoutSeconds != 10 && heartbeatTimeoutSeconds != 15
            && heartbeatTimeoutSeconds != 30) {
            heartbeatTimeoutSeconds = 0;
        }
        sourceFps = sourceFps > 0 ? Math.min(60, sourceFps) : 0;
        activeDelayMs = Math.max(0, Math.min(2000, activeDelayMs));
        if (staticFlashSeconds != 5 && staticFlashSeconds != 8 && staticFlashSeconds != 10
            && staticFlashSeconds != 15 && staticFlashSeconds != 20 && staticFlashSeconds != 25
            && staticFlashSeconds != 30) staticFlashSeconds = 0;
        staticFlashStyle = staticFlashStyle >= 0 && staticFlashStyle <= 3 ? staticFlashStyle : 0;
    }

    /** Previous 33-argument canonical constructor retained; capture handshake defaults off (NXT Hyper v20). */
    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel, boolean strictNavigation, boolean heartbeatEnabled,
                            int heartbeatIntervalSeconds, int heartbeatTimeoutSeconds,
                            boolean replyLogging, boolean dynamicFps, int sourceFps,
                            boolean separateParameterSets, boolean sendParameterSetsOnChange,
                            boolean idleHeartbeatEnabled, boolean keyframeMergeEnabled,
                            boolean nxCompatibleStartup, boolean dashboardHotspotCompat,
                            boolean adaptiveFragmentPacing, boolean autoReconnectOnStall,
                            int activeDelayMs, int staticFlashSeconds, int staticFlashStyle,
                            boolean staticFlashGlow, boolean encodingStrategy,
                            boolean phoneHotspot, boolean phoneHotspotLowBitrateAdaptive, boolean wifiDirect,
                            NiuFrameOptions frames, boolean dashboardAP,
                            boolean phoneHotspotCaptureStartup) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, strictNavigation, heartbeatEnabled, heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds, replyLogging, dynamicFps, sourceFps, separateParameterSets,
            sendParameterSetsOnChange, idleHeartbeatEnabled, keyframeMergeEnabled,
            nxCompatibleStartup, dashboardHotspotCompat, adaptiveFragmentPacing, autoReconnectOnStall,
            activeDelayMs, staticFlashSeconds, staticFlashStyle, staticFlashGlow, encodingStrategy,
            phoneHotspot, phoneHotspotLowBitrateAdaptive, wifiDirect, frames, dashboardAP,
            phoneHotspotCaptureStartup, false);
    }

    /** Previous 32-argument canonical constructor retained; capture phone-hotspot startup defaults off. */
    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel, boolean strictNavigation, boolean heartbeatEnabled,
                            int heartbeatIntervalSeconds, int heartbeatTimeoutSeconds,
                            boolean replyLogging, boolean dynamicFps, int sourceFps,
                            boolean separateParameterSets, boolean sendParameterSetsOnChange,
                            boolean idleHeartbeatEnabled, boolean keyframeMergeEnabled,
                            boolean nxCompatibleStartup, boolean dashboardHotspotCompat,
                            boolean adaptiveFragmentPacing, boolean autoReconnectOnStall,
                            int activeDelayMs, int staticFlashSeconds, int staticFlashStyle,
                            boolean staticFlashGlow, boolean encodingStrategy,
                            boolean phoneHotspot, boolean phoneHotspotLowBitrateAdaptive, boolean wifiDirect,
                            NiuFrameOptions frames, boolean dashboardAP) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, strictNavigation, heartbeatEnabled, heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds, replyLogging, dynamicFps, sourceFps, separateParameterSets,
            sendParameterSetsOnChange, idleHeartbeatEnabled, keyframeMergeEnabled,
            nxCompatibleStartup, dashboardHotspotCompat, adaptiveFragmentPacing, autoReconnectOnStall,
            activeDelayMs, staticFlashSeconds, staticFlashStyle, staticFlashGlow, encodingStrategy,
            phoneHotspot, phoneHotspotLowBitrateAdaptive, wifiDirect, frames, dashboardAP, false);
    }

    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel, boolean strictNavigation, boolean heartbeatEnabled,
                            int heartbeatIntervalSeconds, int heartbeatTimeoutSeconds,
                            boolean replyLogging, boolean dynamicFps, int sourceFps,
                            boolean separateParameterSets, boolean sendParameterSetsOnChange,
                            boolean idleHeartbeatEnabled, boolean keyframeMergeEnabled,
                            boolean nxCompatibleStartup, boolean dashboardHotspotCompat,
                            boolean adaptiveFragmentPacing, boolean autoReconnectOnStall,
                            int activeDelayMs, int staticFlashSeconds, int staticFlashStyle,
                            boolean staticFlashGlow, boolean encodingStrategy,
                            boolean phoneHotspot, boolean phoneHotspotLowBitrateAdaptive, boolean wifiDirect) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, strictNavigation, heartbeatEnabled, heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds, replyLogging, dynamicFps, sourceFps, separateParameterSets,
            sendParameterSetsOnChange, idleHeartbeatEnabled, keyframeMergeEnabled,
            nxCompatibleStartup, dashboardHotspotCompat, adaptiveFragmentPacing, autoReconnectOnStall,
            activeDelayMs, staticFlashSeconds, staticFlashStyle,
            staticFlashGlow, encodingStrategy, phoneHotspot, phoneHotspotLowBitrateAdaptive, wifiDirect, new NiuFrameOptions(), false);
    }

    /** Older callers identify only the legacy NX direct path. */
    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel, boolean strictNavigation, boolean heartbeatEnabled,
                            int heartbeatIntervalSeconds, int heartbeatTimeoutSeconds,
                            boolean replyLogging, boolean dynamicFps, int sourceFps,
                            boolean separateParameterSets, boolean sendParameterSetsOnChange,
                            boolean idleHeartbeatEnabled, boolean keyframeMergeEnabled,
                            boolean nxCompatibleStartup, boolean dashboardHotspotCompat,
                            boolean adaptiveFragmentPacing, boolean autoReconnectOnStall,
                            int activeDelayMs, int staticFlashSeconds, int staticFlashStyle,
                            boolean staticFlashGlow, boolean encodingStrategy,
                            boolean phoneHotspot, boolean phoneHotspotLowBitrateAdaptive) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, strictNavigation, heartbeatEnabled, heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds, replyLogging, dynamicFps, sourceFps, separateParameterSets,
            sendParameterSetsOnChange, idleHeartbeatEnabled, keyframeMergeEnabled,
            nxCompatibleStartup, dashboardHotspotCompat, adaptiveFragmentPacing, autoReconnectOnStall,
            activeDelayMs, staticFlashSeconds, staticFlashStyle,
            staticFlashGlow, encodingStrategy, phoneHotspot, phoneHotspotLowBitrateAdaptive, nxCompatibleStartup);
    }

    /** Previous 27-argument canonical constructor retained; phone-hotspot options default off. */
    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel, boolean strictNavigation, boolean heartbeatEnabled,
                            int heartbeatIntervalSeconds, int heartbeatTimeoutSeconds,
                            boolean replyLogging, boolean dynamicFps, int sourceFps,
                            boolean separateParameterSets, boolean sendParameterSetsOnChange,
                            boolean idleHeartbeatEnabled, boolean keyframeMergeEnabled,
                            boolean nxCompatibleStartup, boolean dashboardHotspotCompat,
                            boolean adaptiveFragmentPacing, boolean autoReconnectOnStall,
                            int activeDelayMs, int staticFlashSeconds, int staticFlashStyle,
                            boolean staticFlashGlow, boolean encodingStrategy) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, strictNavigation, heartbeatEnabled, heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds, replyLogging, dynamicFps, sourceFps, separateParameterSets,
            sendParameterSetsOnChange, idleHeartbeatEnabled, keyframeMergeEnabled,
            nxCompatibleStartup, dashboardHotspotCompat, adaptiveFragmentPacing, autoReconnectOnStall,
            activeDelayMs, staticFlashSeconds, staticFlashStyle,
            staticFlashGlow, encodingStrategy, false, false);
    }

    /** Previous 22-argument canonical constructor retained; advanced options default off. */
    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel, boolean strictNavigation, boolean heartbeatEnabled,
                            int heartbeatIntervalSeconds, int heartbeatTimeoutSeconds,
                            boolean replyLogging, boolean dynamicFps, int sourceFps,
                            boolean separateParameterSets, boolean sendParameterSetsOnChange,
                            boolean idleHeartbeatEnabled, boolean keyframeMergeEnabled,
                            boolean nxCompatibleStartup, boolean dashboardHotspotCompat,
                            boolean adaptiveFragmentPacing, boolean autoReconnectOnStall) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, strictNavigation, heartbeatEnabled, heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds, replyLogging, dynamicFps, sourceFps, separateParameterSets,
            sendParameterSetsOnChange, idleHeartbeatEnabled, keyframeMergeEnabled,
            nxCompatibleStartup, dashboardHotspotCompat, adaptiveFragmentPacing, autoReconnectOnStall,
            0, 0, 0, false, false, false, false);
    }

    /** Previous 19-argument canonical constructor retained; new compatibility fields default off. */
    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel, boolean strictNavigation, boolean heartbeatEnabled,
                            int heartbeatIntervalSeconds, int heartbeatTimeoutSeconds,
                            boolean replyLogging, boolean dynamicFps, int sourceFps,
                            boolean separateParameterSets, boolean sendParameterSetsOnChange,
                            boolean idleHeartbeatEnabled, boolean keyframeMergeEnabled,
                            boolean nxCompatibleStartup) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, strictNavigation, heartbeatEnabled, heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds, replyLogging, dynamicFps, sourceFps, separateParameterSets,
            sendParameterSetsOnChange, idleHeartbeatEnabled, keyframeMergeEnabled,
            nxCompatibleStartup, false, false, false);
    }

    /** Previous 18-argument canonical constructor retained; NX compatible launch defaults off. */
    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel, boolean strictNavigation, boolean heartbeatEnabled,
                            int heartbeatIntervalSeconds, int heartbeatTimeoutSeconds,
                            boolean replyLogging, boolean dynamicFps, int sourceFps,
                            boolean separateParameterSets, boolean sendParameterSetsOnChange,
                            boolean idleHeartbeatEnabled, boolean keyframeMergeEnabled) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, strictNavigation, heartbeatEnabled, heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds, replyLogging, dynamicFps, sourceFps, separateParameterSets,
            sendParameterSetsOnChange, idleHeartbeatEnabled, keyframeMergeEnabled, false);
    }

    /** Previous 17-argument canonical constructor retained; experimental keyframe merge defaults off. */
    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel, boolean strictNavigation, boolean heartbeatEnabled,
                            int heartbeatIntervalSeconds, int heartbeatTimeoutSeconds,
                            boolean replyLogging, boolean dynamicFps, int sourceFps,
                            boolean separateParameterSets, boolean sendParameterSetsOnChange,
                            boolean idleHeartbeatEnabled) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, strictNavigation, heartbeatEnabled, heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds, replyLogging, dynamicFps, sourceFps, separateParameterSets,
            sendParameterSetsOnChange, idleHeartbeatEnabled, false);
    }

    /** Old canonical constructor retained for existing callers; idle compatibility defaults off. */
    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel, boolean strictNavigation, boolean heartbeatEnabled,
                            int heartbeatIntervalSeconds, int heartbeatTimeoutSeconds,
                            boolean replyLogging, boolean dynamicFps, int sourceFps,
                            boolean separateParameterSets, boolean sendParameterSetsOnChange) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, strictNavigation, heartbeatEnabled, heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds, replyLogging, dynamicFps, sourceFps, separateParameterSets,
            sendParameterSetsOnChange, false);
    }

    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel, boolean strictNavigation, boolean heartbeatEnabled,
                            int heartbeatIntervalSeconds, int heartbeatTimeoutSeconds,
                            boolean replyLogging, boolean dynamicFps, int sourceFps) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, strictNavigation, heartbeatEnabled, heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds, replyLogging, dynamicFps, sourceFps, false);
    }

    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel, boolean strictNavigation, boolean heartbeatEnabled,
                            int heartbeatIntervalSeconds, int heartbeatTimeoutSeconds,
                            boolean replyLogging, boolean dynamicFps, int sourceFps,
                            boolean separateParameterSets) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, strictNavigation, heartbeatEnabled, heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds, replyLogging, dynamicFps, sourceFps, separateParameterSets, false);
    }

    /** Retained positional contract for older callers and tests. */
    public NiuStreamOptions(boolean checksum, boolean fragmentedWrite, int fragmentDelayMs,
                            int autoRefreshMs, boolean refreshAfterMotion, int keyframeSeconds,
                            int spsLevel) {
        this(checksum, fragmentedWrite, fragmentDelayMs, autoRefreshMs, refreshAfterMotion,
            keyframeSeconds, spsLevel, false, true, 2, 0, false, false, 0);
    }

    /** Existing NIU behavior: CRC16, one batch write, no injected refresh, 1 s GOP, auto SPS. */
    public static NiuStreamOptions defaults() {
        return new NiuStreamOptions(true, false, 0, 0, false, 1, SPS_AUTO);
    }

    public long keyframeMillis() {
        return keyframeSeconds * 1000L;
    }

    /** Static pictures still receive an IDR keepalive at the configured GOP. */
    public long keepAliveMillis() {
        return keyframeMillis();
    }

    public long heartbeatIntervalMillis() {
        return heartbeatIntervalSeconds * 1000L;
    }

    /** Zero disables configured heartbeat-timeout detection (idle compatibility has its own 10 s rule). */
    public long heartbeatTimeoutMillis() {
        return heartbeatTimeoutSeconds * 1000L;
    }

    public static final long IDLE_HEARTBEAT_WRITE_MS = 3_000L;
    public static final long IDLE_HEARTBEAT_READ_MS = 10_000L;
    public static final long NX_COMPATIBLE_WRITE_IDLE_MS = 2_000L;
    public static final long NX_COMPATIBLE_READ_IDLE_MS = 10_000L;
}
