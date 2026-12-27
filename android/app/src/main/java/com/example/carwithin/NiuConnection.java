package com.example.carwithin;

import java.io.ByteArrayOutputStream;
import java.io.EOFException;
import java.io.FileDescriptor;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;

/**
 * TCP 11119 client for the NIU Wi-Fi dashboard. The socket is bound to the route's
 * Network first so Android keeps the traffic on the manually joined dashboard AP and
 * never falls back to a P2P group or mobile data.
 *
 * <p>Strict mode sends {@code 05 07} directly and waits for a valid {@code 06 07}
 * status 0 acknowledgement. Lenient mode keeps the captured handshake followed by
 * {@code 05 07}. Both modes use blocking exact framing reads: heartbeat-timeout checks
 * happen on the caller's periodic {@link #checkHealth()} path, so a timeout never splits
 * a partially received TCP frame. Unknown frame types are ignored and only a valid
 * heartbeat, handshake echo or first success acknowledgement refreshes liveness.
 */
final class NiuConnection implements AutoCloseable {
    private static final int CONNECT_TIMEOUT_MS = 4_000;
    private static final long HANDSHAKE_GAP_MS = 350;
    private static final long PHONE_HANDSHAKE_MS = 1_000;
    private static final long PHONE_REPEAT_MS = 410;
    /** NX Hyper official phone-hotspot PCAP: 05/09 at 07.370, first 05/07 at 09.821. */
    private static final long PHONE_CAPTURE_HANDSHAKE_MS = 2_450L;
    /** NX Hyper official phone-hotspot PCAP: second 05/07 at 10.248, about 427 ms after the first. */
    private static final long PHONE_CAPTURE_REPEAT_MS = 427L;
    /** NXT Hyper v20 official phone-hotspot PCAP: two 05/07 starts ~236 ms apart, no 05/09. */
    private static final long PHONE_CAPTURE_V20_REPEAT_MS = 236L;
    private static final long PHONE_DECODER_MS = 1_240;
    private static final long STOP_WAIT_MS = 250;
    private static final long STOP_ACK_MS = 30_000L;
    private static final long STOP_HEARTBEAT_MS = 4_000L;
    private static final long STOP_LINGER_MS = 1_500L;
    static final long ACK_TIMEOUT_MS = 10_000;

    /** The route fixes the handshake for the entire session, including retries. */
    static final class Session implements AutoCloseable {
        private final NiuStreamOptions options;
        private volatile NiuConnection current;
        private volatile boolean stopped;

        Session(P2pController.Route route, int format, NiuStreamOptions options, boolean dashboardWifi) {
            this(route, format, options, dashboardWifi, NiuProtocol.PORT, ACK_TIMEOUT_MS);
        }

        Session(P2pController.Route route, int format, NiuStreamOptions options, boolean dashboardWifi,
                int port, long ackTimeoutMillis) {
            this.options = options;
            // Native Wi-Fi Direct routes carry a peer target and must stay on their own path.
            boolean instrument = dashboardWifi && route != null && route.target() == null
                && (options == null || (!options.phoneHotspot() && !options.wifiDirect()));
            current = new NiuConnection(route, format, options, port, ackTimeoutMillis, -1, instrument);
        }

        private NiuDashboardRouteRecovery dashboardRecovery;
        private NiuDashboardRecovery policy = new NiuDashboardRecovery();
        private boolean waitingForIdr;
        private int reconnects;
        private long recoveryDeadline;

        void setDashboardRecovery(NiuDashboardRouteRecovery recovery) {
            if (options != null && options.dashboardAP()) dashboardRecovery = recovery;
        }

        boolean handlesDashboardRecovery() { return dashboardRecovery != null; }

        // Called only on the encoder worker. Do not replay a stale delta frame after reconnect.
        private void recover(IOException failure) throws IOException {
            NiuConnection first = current;
            if (dashboardRecovery == null || stopped || first.startRejected) throw failure;
            if (reconnects == 0) recoveryDeadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(75);
            first.close();
            while (!stopped && ++reconnects <= 5 && System.nanoTime() < recoveryDeadline) {
                if (first.replyLogger != null) first.replyLogger.accept("兼容 Wi-Fi · 断线复查 " + reconnects + "/5");
                try {
                    Thread.sleep(1500);
                } catch (InterruptedException ex) {
                    Thread.currentThread().interrupt();
                    throw new IOException("重连已取消", ex);
                }
                if (stopped) throw failure;
                policy.recordFailure(current.dashboardAckTimedOut);
                if (!current.ackReceived) policy.requireStartupCheck();
                P2pController.Route route = dashboardRecovery.restore(policy,
                    () -> stopped || System.nanoTime() >= recoveryDeadline);
                if (route == null || stopped || System.nanoTime() >= recoveryDeadline)
                    throw new IOException("兼容 Wi-Fi 未能复核仪表状态或绑定网络，已停止重连", failure);
                NiuConnection next = new NiuConnection(route, first.format, options, first.port, first.ackTimeoutMillis);
                next.setReplyLogger(first.replyLogger);
                next.setLinkObserver(first.linkObserver);
                current = next;
                if (stopped) { next.close(); throw failure; }
                try {
                    next.start();
                    waitingForIdr = true;
                    return;
                } catch (IOException ex) {
                    next.close();
                    if (next.startRejected) throw ex;
                    failure = ex;
                }
            }
            throw new IOException("兼容 Wi-Fi 重连已停止或超时", failure);
        }

        void checkHealth() throws IOException {
            try { current.checkHealth(); } catch (IOException e) { recover(e); }
        }

        void heartbeat() throws IOException {
            if (waitingForIdr) return;
            try { current.heartbeat(); } catch (IOException e) { recover(e); }
        }

        void send(byte[] data) throws IOException {
            if (waitingForIdr && !isFirstPicture(data)) return;
            try {
                current.send(data);
                if (waitingForIdr) {
                    waitingForIdr = false;
                    reconnects = 0;
                    policy = new NiuDashboardRecovery();
                }
            } catch (IOException e) { recover(e); }
        }

        private NiuPhonePeers phonePeers;
        void setPhonePeers(NiuPhonePeers peers) { phonePeers = peers; }
        java.net.Inet4Address connectedPhoneHost() {
            NiuConnection link = current;
            return link.phoneHotspot && link.ackReceived ? link.route.remote() : null;
        }
        NiuConnection current() { return current; }

        void prepareNetwork() throws IOException {
            NiuConnection first = current;
            if (stopped) throw new IOException("投屏已停止");
            if (first.navigationRequested()) return;
            if (first.phoneHotspot) startPhoneHotspot(first);
            else if (first.hotspotCompatibility) {
                try { first.start(); } catch (IOException e) { recover(e); }
            }
        }

        boolean startWithFirstFrame(byte[] frame) throws IOException {
            if (!isFirstPicture(frame)) return false;
            prepareNetwork();
            try {
                boolean sent = current.startWithFirstFrame(frame);
                if (sent && waitingForIdr) {
                    waitingForIdr = false;
                    reconnects = 0;
                    policy = new NiuDashboardRecovery();
                }
                return sent;
            } catch (IOException e) {
                recover(e);
                return false;
            }
        }

        // Each missed 06/07 needs a fresh socket, reader and ACK latch. All share
        // the original TCP deadline. BLE setup is never repeated.
        private void startPhoneHotspot(NiuConnection first) throws IOException {
            long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(NiuPhoneHotspotTcpWait.BUDGET_MS);
            boolean fallback = phonePeers != null && phonePeers.getDiscoveryDeadline() != 0L;
            if (fallback) deadline = phonePeers.getDiscoveryDeadline();
            P2pController.Route primary = first.route;
            for (int attempt = 1; ; attempt++) {
                NiuConnection link = current;
                link.phoneStartDeadlineNanos = deadline;
                link.phoneAttemptOffset = attempt - 1;
                link.singlePhoneAttempt = phonePeers != null;
                try {
                    link.start();
                    return;
                } catch (IOException error) {
                    link.close();
                    if (stopped || Thread.currentThread().isInterrupted()) throw new IOException("投屏已停止");
                    if (link.ackReceived || link.startRejected || link.startupConnectFailed) throw error;
                    if (!link.startSent && !link.singlePhoneAttempt) throw error;
                    long now = System.nanoTime();
                    long gapMs = NiuPhoneHotspotTcpWait.INSTANCE.gapAfterFailure(attempt - 1);
                    long retryAt = Math.min(deadline, now + TimeUnit.MILLISECONDS.toNanos(gapMs));
                    boolean recheck = phonePeers != null &&
                        NiuPhoneHotspotTcpWait.INSTANCE.shouldRecheckAddress(attempt, (deadline - now) / 1_000_000L);
                    if (recheck) {
                        java.net.Inet4Address fresh = phonePeers.recheck(retryAt, () -> stopped);
                        if (fresh != null && !fresh.equals(primary.remote())) {
                            primary = new P2pController.Route(null, first.route.iface(), first.route.local(), fresh, first.route.network());
                            if (first.replyLogger != null) first.replyLogger.accept("手机热点：仪表地址已更新，使用新地址重连 TCP 11119");
                        } else if (first.replyLogger != null) {
                            first.replyLogger.accept(fresh == null ? "手机热点：未获取新的有效蓝牙地址，保留当前仪表地址" :
                                "手机热点：蓝牙复查地址未变，继续重连");
                        }
                    }
                    P2pController.Route nextRoute = primary;
                    if (!recheck && (fallback || attempt >= 4)) {
                        if (phonePeers == null) throw error;
                        // An alternate never replaces the most recent validated primary.
                        long until = Math.min(retryAt, NiuPhoneHotspotTcpWait.INSTANCE.discoveryUntil(now, deadline));
                        if (until > now && primary.remote().equals(link.route.remote())) {
                            java.net.Inet4Address host = phonePeers.next(link.route.remote(), until, () -> stopped);
                            if (host != null) {
                                nextRoute = new P2pController.Route(null, first.route.iface(), first.route.local(), host, first.route.network());
                                if (first.replyLogger != null) first.replyLogger.accept("手机热点：尝试候选地址，等待 06/07 确认");
                            }
                        }
                    }
                    if (nextRoute == primary) {
                        if (!recheck && first.replyLogger != null) first.replyLogger.accept("手机热点：保留当前仪表地址，继续等待 TCP 或启动确认");
                        while (!stopped && System.nanoTime() < retryAt) {
                            try { Thread.sleep(50); }
                            catch (InterruptedException interrupted) {
                                Thread.currentThread().interrupt();
                                throw new IOException("投屏已停止");
                            }
                        }
                    }
                    if (stopped || Thread.currentThread().isInterrupted()) throw new IOException("投屏已停止");
                    if (System.nanoTime() >= deadline) {
                        if (link.startSent) throw error;
                        link.startupConnectFailed = true;
                        throw new IOException(NiuPhoneHotspotTcpWait.INSTANCE.timeoutMessage(), error);
                    }
                    NiuConnection next = new NiuConnection(nextRoute, first.format, options, first.port, first.ackTimeoutMillis);
                    next.setReplyLogger(first.replyLogger);
                    next.setLinkObserver(first.linkObserver);
                    current = next;
                    if (stopped) {
                        next.close();
                        throw error;
                    }
                }
            }
        }

        void cancel() {
            stopped = true;
            current.cancel();
        }

        @Override public void close() {
            stopped = true;
            current.close();
        }
    }

    private volatile Socket socket = new Socket();
    private volatile Socket connectingSocket;
    private final Object socketLock = new Object();
    private final P2pController.Route route;
    private final int format;
    private final boolean strict;
    private final boolean phoneHotspot;
    private final boolean phoneHotspotCaptureStartup;
    private final boolean phoneHotspotCaptureHandshake;
    private final boolean doubleStart;
    private final boolean connectionKeepAlive;
    private volatile boolean startupConnectFailed;
    private final boolean checksum;
    private final int spsLevel;
    private final boolean separateParameterSets;
    private final boolean sendParameterSetsOnChange;
    private final boolean keyframeMergeEnabled;
    // Owned by the video writer for this socket only. A reconnect must send fresh SPS/PPS.
    private byte[] lastConfiguration;
    /** 恢复触发同步帧时允许下一份相同参数集再发送一次；仅对启用去重的车型生效。 */
    private final java.util.concurrent.atomic.AtomicBoolean resendParameterSetsOnNextIdr =
        new java.util.concurrent.atomic.AtomicBoolean();
    private final boolean fragmentedWrite;
    /** Test-only override so loopback tests can force packet-by-packet writes. */
    private volatile Boolean fragmentedWriteForTest;
    /** Test-only wrapper around the connected socket stream (synchronization or failure injection). */
    private volatile OutputStreamWrapper outputStreamWrapperForTest;
    private final int fragmentDelayMs;
    private final boolean replyLogging;
    private final boolean idleHeartbeatEnabled;
    private final boolean nxCompatibleStartup;
    private final boolean wifiDirect;
    private final boolean hotspotCompatibility;
    private final boolean dashboardHeartbeat;
    private final boolean adaptiveFragmentPacing;
    private final boolean autoReconnectOnStall;
    private final int activeDelayMs;
    private final long heartbeatTimeoutMillis;
    private final int port;
    private final long ackTimeoutMillis;
    private final NiuLinkWatchdog watchdog = new NiuLinkWatchdog();
    private final Object watchdogLock = new Object();
    private volatile Thread watchdogThread;
    private volatile PendingOutputBytesProvider pendingOutputBytesProviderForTest;
    private volatile boolean pendingOutputUnsupported;
    private long lastPendingQueryNanos;
    private long cachedPendingOutputBytes = -1L;
    private static volatile boolean kernelProbeResolved;
    private static Method kernelIoctlMethod;
    private static java.lang.reflect.Constructor<?> kernelMutableIntCtor;
    private static Field kernelMutableIntValueField;
    private static Method kernelSocketFdMethod;
    private final Object writeLock = new Object();
    private final Object idleHeartbeatLock = new Object();
    private final Object logLock = new Object();
    private final java.util.concurrent.atomic.AtomicBoolean closing = new java.util.concurrent.atomic.AtomicBoolean();
    private final CountDownLatch ack = new CountDownLatch(1);
    private final CountDownLatch stopReply = new CountDownLatch(1);
    private volatile int stopStatus = -1;
    private volatile boolean stopWritten;
    private volatile OutputStream out;
    private volatile InputStream input;
    private volatile CountingInputStream countedInput;
    private volatile boolean closed;
    private volatile boolean cancelled;
    private volatile boolean startSent;
    /** True only after the complete START control frame has been written; gates STOP. */
    private volatile boolean startCompleted;
    /** True only after a real video frame has been written; excludes startup wait from runtime idle checks. */
    private volatile boolean runtimeStarted;
    private volatile boolean awaitingAck;
    private volatile boolean ackReceived;
    private boolean dashboardAckTimedOut;
    private volatile long phoneSecondStartNanos;
    private volatile long phoneSecondAckNanos;
    private volatile boolean startRejected;
    private volatile IOException failure;
    /** A write to the socket threw; the stream may hold a partial frame, so STOP must not be inserted. */
    private volatile boolean writeFailed;
    private volatile boolean stopAttempted;
    private volatile boolean stopCompleted;
    private volatile boolean stopTimedOut;
    private volatile int replies;
    private volatile int validReplies;
    private volatile int validAcks;
    private volatile int validHeartbeats;
    private volatile int refusedReplies;
    private volatile int invalidReplies;
    private volatile String startupSamples = "";
    private volatile int lengthMismatches;
    private volatile int checksumMismatches;
    private volatile int sequenceMismatches;
    private volatile long lastValidActivityNanos;
    private volatile long lastSuccessfulWriteNanos;
    private volatile long lastValidReplyNanos;
    private volatile long lastValidReplyLatencyMillis = -1;
    private volatile long lastHeartbeatSentNanos;
    private volatile long lastStartSentNanos;
    private boolean singlePhoneAttempt;
    private long phoneStartDeadlineNanos;
    private int phoneAttemptOffset;
    private volatile long ackDeadlineNanos;
    private volatile boolean firstOutboundHeartbeatLogged;
    private volatile int runtimeHeartbeatsSent;
    private volatile boolean timeoutLogged;
    private volatile String lastReplyLogKey = "";
    private volatile long lastReplyLogNanos;
    private volatile int suppressedReplyLogs;
    private volatile Consumer<String> replyLogger;
    private final LargeFrameWarning largeFrameWarning = new LargeFrameWarning();

    static final class LargeFrameWarning {
        private boolean warned;
        private long lastWarningNanos;

        boolean shouldLog(int bytes, long nowNanos) {
            if (bytes <= 32 * 1024 ||
                (warned && nowNanos - lastWarningNanos < TimeUnit.SECONDS.toNanos(10))) return false;
            warned = true;
            lastWarningNanos = nowNanos;
            return true;
        }
    }
    private volatile LinkObserver linkObserver;
    private Thread reader;

    NiuConnection(P2pController.Route route, boolean nx2025) {
        this(route, nx2025, null);
    }

    NiuConnection(P2pController.Route route, boolean nx2025, NiuStreamOptions options) {
        this(route, nx2025 ? NiuProtocol.FORMAT_TIMESTAMP_OFFSET : NiuProtocol.FORMAT_COUNTDOWN, options);
    }

    NiuConnection(P2pController.Route route, int format, NiuStreamOptions options) {
        this(route, format, options, NiuProtocol.PORT, ACK_TIMEOUT_MS, -1);
    }

    /** Package-private test seam: allows an ephemeral port and a short ACK deadline. */
    NiuConnection(P2pController.Route route, int format, NiuStreamOptions options,
                  int port, long ackTimeoutMillis) {
        this(route, format, options, port, ackTimeoutMillis, -1);
    }

    /** Package-private test seam: override heartbeat-timeout detection in milliseconds. */
    NiuConnection(P2pController.Route route, int format, NiuStreamOptions options,
                  int port, long ackTimeoutMillis, long heartbeatTimeoutOverrideMillis) {
        this(route, format, options, port, ackTimeoutMillis, heartbeatTimeoutOverrideMillis, false);
    }

    private NiuConnection(P2pController.Route route, int format, NiuStreamOptions options,
                          int port, long ackTimeoutMillis, long heartbeatTimeoutOverrideMillis,
                          boolean instrumentWifi) {
        NiuStreamOptions settings = options != null ? options : NiuStreamOptions.defaults();
        this.route = route;
        this.hotspotCompatibility = instrumentWifi || settings.dashboardHotspotCompat();
        this.phoneHotspot = settings.phoneHotspot();
        this.phoneHotspotCaptureStartup = settings.phoneHotspotCaptureStartup();
        this.phoneHotspotCaptureHandshake = settings.phoneHotspotCaptureHandshake();
        // Share the capture-based video protocol, keeping socket routing independent.
        this.doubleStart = phoneHotspot || settings.dashboardAP();
        NiuLatencyOptions tuning = settings.frames().latency(settings.dashboardAP(), phoneHotspot);
        this.connectionKeepAlive = tuning == null || tuning.getKeepAlive();
        this.format = settings.dashboardAP() ? NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN
            : hotspotCompatibility ? NiuProtocol.FORMAT_COUNTDOWN : format;
        // Older session callers may pass unrelated options with only the route flag.
        boolean useInterop = !hotspotCompatibility || settings.dashboardHotspotCompat();
        this.dashboardHeartbeat = useInterop && settings.heartbeatEnabled();
        this.strict = doubleStart || (useInterop && settings.strictNavigation());
        this.checksum = this.format == NiuProtocol.FORMAT_COUNTDOWN && settings.checksum()
            && useInterop;
        this.spsLevel = settings.spsLevel();
        this.separateParameterSets = doubleStart || settings.separateParameterSets();
        this.sendParameterSetsOnChange = (!doubleStart || phoneHotspotCaptureStartup)
            && settings.sendParameterSetsOnChange();
        this.keyframeMergeEnabled = !settings.dashboardAP() && settings.keyframeMergeEnabled();
        this.fragmentedWrite = settings.fragmentedWrite();
        this.fragmentDelayMs = settings.fragmentDelayMs();
        this.replyLogging = settings.replyLogging();
        this.nxCompatibleStartup = settings.nxCompatibleStartup();
        this.wifiDirect = settings.wifiDirect();
        this.adaptiveFragmentPacing = settings.adaptiveFragmentPacing();
        this.autoReconnectOnStall = settings.autoReconnectOnStall();
        this.activeDelayMs = Math.max(0, Math.min(2000, settings.activeDelayMs()));
        this.watchdog.setWriteStallMarginNanos(this.activeDelayMs * 1_000_000L);
        this.idleHeartbeatEnabled = useInterop && NiuIdleHeartbeatPolicy.idleModeActive(
            settings.heartbeatEnabled(), phoneHotspot ? true : settings.idleHeartbeatEnabled());
        this.heartbeatTimeoutMillis = !useInterop ? 0L : heartbeatTimeoutOverrideMillis > 0
            ? heartbeatTimeoutOverrideMillis : phoneHotspot && settings.heartbeatTimeoutMillis() > 0
                ? 8_000L : settings.heartbeatTimeoutMillis();
        this.port = port;
        this.ackTimeoutMillis = Math.max(1, doubleStart ? Math.min(5_000L, ackTimeoutMillis) : ackTimeoutMillis);
    }

    void setReplyLogger(Consumer<String> logger) {
        replyLogger = logger;
    }

    void setLinkObserver(LinkObserver observer) {
        linkObserver = observer;
    }

    /** Test-only seam: force fragmented packet writes independently of option defaults. */
    void setFragmentedWriteForTest(boolean fragmented) {
        fragmentedWriteForTest = fragmented;
    }

    /** Test-only seam: wrap the connected socket output stream for synchronization or failure injection. */
    void setOutputStreamWrapperForTest(OutputStreamWrapper wrapper) {
        outputStreamWrapperForTest = wrapper;
    }

    interface OutputStreamWrapper {
        OutputStream wrap(OutputStream raw) throws IOException;
    }

    /** Kernel send-queue probe; returning a negative value means unsupported and disables only backlog checks. */
    interface PendingOutputBytesProvider {
        long pendingOutputBytes() throws IOException;
    }

    /** Test-only seam for deterministic kernel send-queue readings. */
    void setPendingOutputBytesProviderForTest(PendingOutputBytesProvider provider) {
        pendingOutputBytesProviderForTest = provider;
    }

    NiuLinkWatchdog watchdogForTest() {
        return watchdog;
    }

    long pendingOutputBytesForAdaptive() {
        try {
            return queryPendingOutputBytes();
        } catch (Throwable ignored) {
            return -1L;
        }
    }

    boolean dashboardHotspotCompatConfigured() {
        return hotspotCompatibility;
    }

    boolean phoneHotspotCaptureConfiguredForTest() {
        return phoneHotspotCaptureStartup;
    }

    boolean adaptiveFragmentPacingConfigured() {
        return adaptiveFragmentPacing;
    }

    boolean autoReconnectOnStallConfigured() {
        return autoReconnectOnStall;
    }

    boolean checksumConfiguredForTest() {
        return checksum;
    }

    void noteSourceActivity() {
        watchdog.noteSourceActivity(System.nanoTime());
    }

    void noteSourceActivity(long nowNanos) {
        watchdog.noteSourceActivity(nowNanos);
    }

    void checkWatchdogForTest(long nowNanos) {
        evaluateWatchdog(nowNanos);
    }

    /** Structured, non-payload observations for the active session UI. */
    interface LinkObserver {
        default void tcpConnected() {}
        default void validReply(long latencyMillis) {}
        /** Phone-hotspot bounded TCP wait progress; diagnostic text is already redacted. */
        default void tcpConnectProgress(String status, String diagnostic) {}
    }

    boolean startupConnectFailed() {
        return startupConnectFailed;
    }

    /** Test-only visibility that the compatibility option reached this connection. */
    boolean idleHeartbeatConfigured() {
        return idleHeartbeatEnabled;
    }

    /** Test-only visibility that NX direct compatible startup reached this connection. */
    boolean nxCompatibleStartupConfigured() {
        return nxCompatibleStartup;
    }

    /** Test-only visibility of runtime gating (startup wait is not runtime). */
    boolean runtimeStartedForTest() {
        return runtimeStarted;
    }

    /** Test-only visibility that the FX Pro 2025 merge strategy reached this connection. */
    boolean keyframeMergeConfigured() {
        return keyframeMergeEnabled;
    }

    private static boolean isFirstPicture(byte[] frame) {
        return Avc.hasNal(frame, 5) && Avc.hasNal(frame, 7) && Avc.hasNal(frame, 8);
    }

    boolean startWithFirstFrame(byte[] frame) throws IOException {
        checkHealth();
        if (!isFirstPicture(frame)) return false;
        if (!startSent) start();
        send(frame);
        if (replyLogger != null && replyLogging) {
            replyLogger.accept("小牛关键阶段：首帧成功写入（" + frame.length + " 字节） · 启动确认=" + ackReceived
                + " · 启动策略=" + startupStrategyLabel() + " · 策略="
                + (keyframeMergeEnabled ? "关键帧合并开启" : "关键帧合并关闭") + " · SPS/PPS "
                + (lastConfiguration == null ? "随帧/合并" : "独立 " + lastConfiguration.length + " B")
                + " · 写入不等于画面，仪表显示待核实");
        }
        return true;
    }

    boolean navigationRequested() { return startSent; }
    boolean startRejected() { return startRejected; }

    void start() throws IOException {
        try {
            if (route == null) throw new IOException("小牛仪表路由不可用");
            if (phoneHotspot) {
                connectPhoneHotspot();
            } else {
                if (route.network() != null) route.network().bindSocket(socket);
                socket.bind(new InetSocketAddress(route.local(), 0));
                socket.connect(new InetSocketAddress(route.remote(), port), CONNECT_TIMEOUT_MS);
                socket.setTcpNoDelay(true);
                socket.setKeepAlive(connectionKeepAlive);
                // Blocking exact reads: timeout checks must never interrupt a partial frame.
                socket.setSoTimeout(0);
                socket.setSendBufferSize(256 * 1024);
            }
            OutputStream rawOut = socket.getOutputStream();
            OutputStreamWrapper wrapper = outputStreamWrapperForTest;
            out = wrapper == null ? rawOut : wrapper.wrap(rawOut);
            CountingInputStream counted = new CountingInputStream(socket.getInputStream());
            countedInput = counted;
            input = counted;
            Consumer<String> logger = replyLogger;
            if (logger != null) {
                if (replyLogging) logger.accept("小牛 TCP 已连接，等待导航启动与首帧写入");
                // The session strategy is visible in logs; frames written never prove a picture.
                logger.accept("小牛发送策略：启动=" + startupStrategyLabel()
                    + "；关键帧合并发送="
                    + (keyframeMergeEnabled ? "开启（SPS/PPS+IDR 同一访问单元，不拆分/不去重）" : "关闭（原参数集处理）")
                    + "；写入不等于仪表画面已显示");
            }
            long started = System.nanoTime();
            lastValidActivityNanos = started;
            lastSuccessfulWriteNanos = started;
            lastValidReplyNanos = 0;
            lastValidReplyLatencyMillis = -1;
            validReplies = 0;
            validAcks = 0;
            validHeartbeats = 0;
            refusedReplies = 0;
            invalidReplies = 0;
            startupSamples = "";
            lengthMismatches = 0;
            checksumMismatches = 0;
            sequenceMismatches = 0;
            runtimeStarted = false;
            firstOutboundHeartbeatLogged = false;
            runtimeHeartbeatsSent = 0;
            timeoutLogged = false;
            watchdog.reset(started, autoReconnectOnStall);
            watchdog.setWriteStallMarginNanos(activeDelayMs * 1_000_000L);
            synchronized (watchdogLock) {
                lastPendingQueryNanos = 0L;
                cachedPendingOutputBytes = -1L;
            }
            synchronized (logLock) {
                lastReplyLogKey = "";
                lastReplyLogNanos = 0;
                suppressedReplyLogs = 0;
            }
            LinkObserver observer = linkObserver;
            if (observer != null) observer.tcpConnected();
            if (strict) {
                boolean captureStart = doubleStart && phoneHotspot && phoneHotspotCaptureStartup;
                boolean captureHandshake = captureStart && phoneHotspotCaptureHandshake;
                if (doubleStart && (!captureStart || captureHandshake)) {
                    write(NiuProtocol.handshake());
                    logStage(captureHandshake
                        ? "预握手 05/09 已写入（手机热点抓包序列）"
                        : "预握手 05/09 已写入");
                    pause(captureHandshake ? PHONE_CAPTURE_HANDSHAKE_MS : PHONE_HANDSHAKE_MS);
                }
                drainBeforeStart();
                awaitingAck = true;
                lastStartSentNanos = System.nanoTime();
                ackDeadlineNanos = lastStartSentNanos + ackTimeoutMillis * 1_000_000L;
                if (phoneStartDeadlineNanos != 0)
                    ackDeadlineNanos = Math.min(ackDeadlineNanos, phoneStartDeadlineNanos);
                writeStart();
                logStage(doubleStart ? (captureStart
                    ? "启动包 05/07 已写入（1/2，手机热点抓包序列）"
                    : "启动包 05/07 已写入（1/2）")
                    : "启动包 05/07 已写入（严格确认，等待 06/07）");
                startReader();
                if (doubleStart) {
                    pause(captureStart
                        ? (captureHandshake ? PHONE_CAPTURE_REPEAT_MS : PHONE_CAPTURE_V20_REPEAT_MS)
                        : PHONE_REPEAT_MS);
                    if (failure != null) throw failure;
                    if (!ackReceived && System.nanoTime() >= ackDeadlineNanos) {
                        dashboardAckTimedOut = !phoneHotspot;
                        throw new IOException("启动确认超时");
                    }
                    phoneSecondStartNanos = System.nanoTime();
                    writeStart();
                    logStage(captureStart
                        ? "启动包 05/07 已写入（2/2，手机热点抓包序列），确认后预留 1.24 秒再发送画面"
                        : "启动包 05/07 已写入（2/2），确认后预留 1.24 秒再发送画面");
                }
                awaitNavigationAck();
                if (doubleStart) {
                    // Some dashboards coalesce both ACKs. Never release video without at
                    // least one valid ACK, and allow a second refusal to abort preparation.
                    long readyAt = System.nanoTime() + PHONE_DECODER_MS * 1_000_000L;
                    while (System.nanoTime() < Math.max(readyAt, phoneSecondAckNanos + PHONE_DECODER_MS * 1_000_000L)) {
                        pause(20);
                    }
                    checkHealth();
                }
            } else {
                write(NiuProtocol.handshake());
                firstOutboundHeartbeatLogged = true;
                logStage(hotspotCompatibility
                    ? "首次握手 05/09 已写入（仪表热点兼容，不等待回包）"
                    : nxCompatibleStartup
                        ? "首次心跳 05/09 已写入（兼容启动握手，不等待回包）"
                        : "首次心跳 05/09 已写入（旧版非严格启动握手，不等待回包）");
                pause(HANDSHAKE_GAP_MS);
                lastStartSentNanos = System.nanoTime();
                ackDeadlineNanos = lastStartSentNanos + ackTimeoutMillis * 1_000_000L;
                writeStart();
                logStage(hotspotCompatibility
                    ? "启动包 05/07 已写入（仪表热点兼容，不等待 06/07，允许首帧）"
                    : nxCompatibleStartup
                        ? "启动包 05/07 已写入（兼容启动，不等待 06/07，允许首帧）"
                        : "启动包 05/07 已写入（旧版非严格启动）");
                startReader();
            }
            startWatchdog();
        } catch (IOException | RuntimeException error) {
            watchdog.stop();
            Consumer<String> diagnostic = replyLogger;
            if (doubleStart && !phoneHotspot && diagnostic != null && (!cancelled || failure != null)) {
                diagnostic.accept("兼容 Wi-Fi · 启动失败 · " + replySummary());
            }
            if (startSent && !closed) stopAndClose();
            else closeSocket();
            throw error;
        }
    }

    /**
     * Phone-hotspot first TCP connection phase: monotonic 90 s total budget including
     * connect time, transient-only retries at 2 s gaps for the first three retries, then 5 s gaps, timely cancel/socket close.
     */
    private void connectPhoneHotspot() throws IOException {
        long startedNanos = System.nanoTime();
        long deadlineNanos = phoneStartDeadlineNanos != 0 ? phoneStartDeadlineNanos :
            startedNanos + NiuPhoneHotspotTcpWait.BUDGET_MS * 1_000_000L;
        int attempt = 0;
        int failedAttempts = 0;
        while (true) {
            if (closed || cancelled) throw new IOException("小牛投屏会话已停止");
            long now = System.nanoTime();
            long remainingMs = (deadlineNanos - now) / 1_000_000L;
            if (remainingMs <= 0L) {
                startupConnectFailed = true;
                throw new IOException(NiuPhoneHotspotTcpWait.INSTANCE.timeoutMessage());
            }
            attempt++;
            long elapsedMs = Math.max(0L, NiuPhoneHotspotTcpWait.BUDGET_MS - remainingMs);
            notifyConnectProgress(phoneAttemptOffset + attempt, elapsedMs, remainingMs, false, 0L);
            int timeoutMs = (int) NiuPhoneHotspotTcpWait.INSTANCE.connectTimeoutMs(remainingMs, phoneAttemptOffset + attempt);
            Socket candidate = new Socket();
            synchronized (socketLock) {
                if (closed || cancelled) {
                    closeQuietly(candidate);
                    throw new IOException("小牛投屏会话已停止");
                }
                connectingSocket = candidate;
            }
            try {
                if (route.network() != null) route.network().bindSocket(candidate);
                candidate.bind(new InetSocketAddress(route.local(), 0));
                candidate.connect(new InetSocketAddress(route.remote(), port), timeoutMs);
                candidate.setTcpNoDelay(true);
                candidate.setKeepAlive(connectionKeepAlive);
                // Blocking exact reads: timeout checks must never interrupt a partial frame.
                candidate.setSoTimeout(0);
                candidate.setSendBufferSize(256 * 1024);
                synchronized (socketLock) {
                    if (closed || cancelled) {
                        closeQuietly(candidate);
                        if (connectingSocket == candidate) connectingSocket = null;
                        throw new IOException("小牛投屏会话已停止");
                    }
                    if (connectingSocket == candidate) connectingSocket = null;
                    Socket old = socket;
                    socket = candidate;
                    if (old != null && old != candidate) closeQuietly(old);
                }
                return;
            } catch (IOException error) {
                closeQuietly(candidate);
                synchronized (socketLock) {
                    if (connectingSocket == candidate) connectingSocket = null;
                }
                if (closed || cancelled) throw new IOException("小牛投屏会话已停止", error);
                LinkObserver observer = linkObserver;
                if (observer != null) {
                    try {
                        observer.tcpConnectProgress("正在等待仪表投屏服务…", "手机热点：TCP 11119 第 " +
                            (phoneAttemptOffset + attempt) + " 次失败 · " + NiuPhoneHotspotTcpWait.INSTANCE.connectCode(error));
                    } catch (RuntimeException ignored) { }
                }
                if (!NiuPhoneHotspotTcpWait.INSTANCE.isTransientConnectError(error)) {
                    startupConnectFailed = true;
                    throw new IOException(NiuPhoneHotspotTcpWait.INSTANCE.nonTransientMessage(error), error);
                }
                if (singlePhoneAttempt) throw error;
                long after = System.nanoTime();
                long leftMs = (deadlineNanos - after) / 1_000_000L;
                if (leftMs <= 0L) {
                    startupConnectFailed = true;
                    throw new IOException(NiuPhoneHotspotTcpWait.INSTANCE.timeoutMessage(), error);
                }
                long gapMs = NiuPhoneHotspotTcpWait.INSTANCE.gapAfterFailure(failedAttempts);
                failedAttempts++;
                long waitMs = Math.min(gapMs, leftMs);
                notifyConnectProgress(attempt, (after - startedNanos) / 1_000_000L, leftMs, true, waitMs);
                sleepConnectWait(waitMs);
            } catch (RuntimeException error) {
                closeQuietly(candidate);
                synchronized (socketLock) {
                    if (connectingSocket == candidate) connectingSocket = null;
                }
                startupConnectFailed = true;
                throw error;
            }
        }
    }

    private void notifyConnectProgress(int attempt, long elapsedMs, long remainingMs,
                                       boolean retrying, long gapMs) {
        LinkObserver observer = linkObserver;
        if (observer == null) return;
        String address = route != null && route.remote() != null ? route.remote().getHostAddress() : null;
        NiuPhoneHotspotTcpWait.Progress progress = NiuPhoneHotspotTcpWait.INSTANCE.progress(
            attempt, elapsedMs, remainingMs, retrying, gapMs, address);
        try {
            observer.tcpConnectProgress(progress.getUiTitle(), progress.getDiagnostic());
        } catch (RuntimeException ignored) {
            // Diagnostic listeners never break the connection state machine.
        }
    }

    private void sleepConnectWait(long millis) throws IOException {
        long until = System.nanoTime() + Math.max(0L, millis) * 1_000_000L;
        while (true) {
            if (closed || cancelled) throw new IOException("小牛投屏会话已停止");
            long remaining = until - System.nanoTime();
            if (remaining <= 0L) return;
            try {
                Thread.sleep(Math.min(50L, Math.max(1L, remaining / 1_000_000L)));
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                throw new IOException("小牛投屏启动被中断", interrupted);
            }
        }
    }

    private static void closeQuietly(Socket target) {
        if (target == null) return;
        try { target.close(); } catch (IOException ignored) { }
    }

    void heartbeat() throws IOException {
        if (hotspotCompatibility && !dashboardHeartbeat) return;
        checkHealth();
        write(NiuProtocol.heartbeat());
        lastHeartbeatSentNanos = System.nanoTime();
        if (wifiDirect && runtimeStarted) {
            int sent = ++runtimeHeartbeatsSent;
            if (sent == 1 || sent % 5 == 0) logDirectHeartbeatStats("运行中");
        }
        if (!firstOutboundHeartbeatLogged) {
            firstOutboundHeartbeatLogged = true;
            logStage("首次心跳 05/09 已发送");
        }
    }

    // Only ordinary idle compatibility uses this gate. NX direct uses periodic sending.
    boolean heartbeatIfIdleDue() throws IOException {
        synchronized (idleHeartbeatLock) {
            if (closed || cancelled || awaitingAck) return false;
            if (!idleHeartbeatEnabled || !startCompleted) return false;
            if (!NiuIdleHeartbeatPolicy.writeIdleDue(true, lastSuccessfulWriteNanos, System.nanoTime())) return false;
            heartbeat();
            return true;
        }
    }

    /** 下一次带 IDR 的帧允许重发相同的独立参数集一次，随后恢复去重。 */
    void resendParameterSetsOnNextIdr() {
        resendParameterSetsOnNextIdr.set(true);
    }

    void send(byte[] accessUnit) throws IOException {
        checkHealth();
        byte[] configuration = null;
        byte[] framed = NiuProtocol.patchSpsLevel(accessUnit, spsLevel);
        boolean idrFrame = Avc.hasNal(framed, 5);
        boolean mergedIdr = keyframeMergeEnabled && idrFrame;
        if (mergedIdr && (!Avc.hasNal(framed, 7) || !Avc.hasNal(framed, 8))) {
            // Merged IDR must be self-contained; never write picture data without SPS/PPS.
            throw new IOException("关键帧合并发送缺少 SPS/PPS");
        }
        List<byte[]> packets;
        if (format == NiuProtocol.FORMAT_TIMESTAMP_COUNTDOWN) {
            long timestamp = System.currentTimeMillis() / 1000L;
            if (separateParameterSets && !mergedIdr) {
                packets = new java.util.ArrayList<>();
                List<byte[]> units = NiuProtocol.separateParameterSets(framed);
                if (units.size() == 2) {
                    configuration = units.get(0);
                    if (doubleStart) {
                        int original = configuration.length;
                        // Annex B trailing_zero_8bits only. Never truncate encoder output.
                        if (original < 30) configuration = java.util.Arrays.copyOf(configuration, 30);
                        if (!runtimeStarted) logStage("SPS/PPS 原始 " + original + " B，发送 " + configuration.length + " B");
                        units = java.util.Arrays.asList(configuration, units.get(1));
                    }
                }
                boolean idr = configuration != null && Avc.hasNal(framed, 5);
                for (byte[] unit : units) {
                    if (unit == configuration && sendParameterSetsOnChange) {
                        boolean skip;
                        synchronized (writeLock) {
                            skip = java.util.Arrays.equals(configuration, lastConfiguration);
                            if (idr) {
                                if (!skip) {
                                    // 配置已变化并会随帧发出，本次一次性重发机会清除。
                                    resendParameterSetsOnNextIdr.set(false);
                                } else if (resendParameterSetsOnNextIdr.getAndSet(false)) {
                                    skip = false;
                                }
                            }
                        }
                        if (skip) continue;
                    }
                    packets.addAll(NiuProtocol.timestampCountdownPackets(unit, timestamp));
                }
            } else {
                packets = NiuProtocol.timestampCountdownPackets(framed, timestamp);
            }
        } else if (format == NiuProtocol.FORMAT_TIMESTAMP_OFFSET) {
            packets = NiuProtocol.nx2025Packets(framed, System.currentTimeMillis());
        } else {
            packets = NiuProtocol.videoPackets(framed, checksum);
        }
        if (packets.isEmpty()) throw new IOException("视频分片为空，未写入仪表");
        boolean warn;
        Boolean fragmentedOverride = fragmentedWriteForTest;
        boolean fragmented = fragmentedOverride != null ? fragmentedOverride : fragmentedWrite;
        synchronized (writeLock) {
            // Once cancellation is visible, no new frame may start. A frame already started
            // below finishes as a whole; only a hard socket close can abort it.
            if (closed || cancelled) throw new IOException("小牛投屏会话已停止");
            if (out == null) throw new IOException("小牛仪表连接尚未建立");
            if (!startCompleted) throw new IOException("小牛投屏尚未启动");
            try {
                if (adaptiveFragmentPacing) {
                    long delayNanos = NiuAdaptiveFragmentPacing.delayNanos(framed.length, fragmentDelayMs);
                    NiuPacketWriter.writeNanos(out, packets, fragmented, delayNanos, () -> closed);
                } else {
                    NiuPacketWriter.write(out, packets, fragmented, fragmentDelayMs, () -> closed);
                }
                for (byte[] packet : packets) NiuPacketTrace.netTx(packet);
            } catch (IOException error) {
                // A failed or interrupted write may have left a partial fragment on the wire.
                // STOP must never be appended to that damaged stream.
                writeFailed = true;
                throw error;
            }
            if (configuration != null) lastConfiguration = configuration;
            lastSuccessfulWriteNanos = System.nanoTime();
            watchdog.noteSuccessfulWrite(lastSuccessfulWriteNanos);
            if (!runtimeStarted) {
                runtimeStarted = true;
                // P2P startup wait is excluded: runtime read protection starts at the first frame.
                if (wifiDirect) lastValidActivityNanos = lastSuccessfulWriteNanos;
                watchdog.markRuntimeStarted(lastSuccessfulWriteNanos);
            }
            warn = largeFrameWarning.shouldLog(framed.length, lastSuccessfulWriteNanos);
        }
        Consumer<String> logger = replyLogger;
        if (warn && logger != null) {
            logger.accept("小牛 H.264 大帧：" + framed.length + " 字节，超过 32 KiB，可能增加仪表缓冲压力");
        }
    }

    int replies() {
        return replies;
    }

    int validReplies() {
        return validReplies;
    }

    long lastValidReplyLatencyMillis() {
        return lastValidReplyLatencyMillis;
    }

    long lastValidReplyAgeMillis() {
        long at = lastValidReplyNanos;
        return at > 0 ? Math.max(0, (System.nanoTime() - at) / 1_000_000L) : -1;
    }

    private void markValidReply(long now, long referenceNanos) {
        lastValidReplyNanos = now;
        validReplies++;
        lastValidReplyLatencyMillis = referenceNanos > 0
            ? Math.max(0, (now - referenceNanos) / 1_000_000L) : -1;
        LinkObserver observer = linkObserver;
        if (observer != null) observer.validReply(lastValidReplyLatencyMillis);
    }

    /** Test-only state probe; no production caller uses these hooks. */
    boolean ackReceivedForTest() {
        return ackReceived;
    }

    /** Test-only reply injection for the pre-start ACK state machine. */
    void handleReplyForTest(NiuProtocol.Reply reply) {
        handleReply(reply);
    }

    /** Test-only strict ACK injection with an explicit absolute deadline. */
    void handleStrictAckForTest(NiuProtocol.Reply reply, long deadlineNanos) {
        lastStartSentNanos = System.nanoTime();
        startSent = true;
        awaitingAck = true;
        ackDeadlineNanos = deadlineNanos;
        handleReply(reply);
    }

    /**
     * Periodic liveness check used by the sender loop even when no video frames flow.
     * An expired heartbeat timeout closes the socket, which also aborts a blocking read.
     */
    void checkHealth() throws IOException {
        if (failure != null) throw failure;
        if (closed || cancelled) throw new IOException("小牛投屏会话已停止");
        if (autoReconnectOnStall) evaluateWatchdog(System.nanoTime());
        if (failure != null) throw failure;
        if (heartbeatTimeoutExpired()) {
            // Silence is not EOF. Give the existing, bounded stop writer one
            // opportunity before closing a transport that may still work.
            if (wifiDirect) logDirectHeartbeatStats("超时");
            logTimeout(wifiDirect
                ? "P2P 直连 " + heartbeatTimeoutMillis + " ms 无有效接收保护"
                : "小牛仪表心跳超时");
            failure = new IOException("小牛仪表连接中断：小牛仪表心跳超时");
            stopAndClose();
            throw failure;
        }
    }

    private boolean heartbeatTimeoutExpired() {
        if (awaitingAck) return false;
        long now = System.nanoTime();
        if (phoneHotspot) {
            if (heartbeatTimeoutMillis <= 0) return false;
            long last = lastValidActivityNanos;
            return last > 0 && now - last >= heartbeatTimeoutMillis * 1_000_000L;
        }
        if (wifiDirect) {
            // Startup wait is not runtime: only a real video write starts the reply timeout.
            return runtimeStarted && NiuIdleHeartbeatPolicy.readIdleExpired(
                true, lastValidActivityNanos, now, heartbeatTimeoutMillis * 1_000_000L);
        }
        if (idleHeartbeatEnabled) {
            // Compatibility read idle uses only valid replies; own writes and invalid frames never refresh it.
            return NiuIdleHeartbeatPolicy.readIdleExpired(true, lastValidActivityNanos, now);
        }
        if (heartbeatTimeoutMillis <= 0) return false;
        long last = lastValidActivityNanos;
        return last > 0 && now - last >= heartbeatTimeoutMillis * 1_000_000L;
    }

    private void awaitNavigationAck() throws IOException {
        while (!cancelled && !closed) {
            if (failure != null) throw failure;
            long remainingNanos = ackDeadlineNanos - System.nanoTime();
            if (remainingNanos <= 0) {
                awaitingAck = false;
                dashboardAckTimedOut = doubleStart && !phoneHotspot && !ackReceived;
                logTimeout("等待 06/07 确认超时（" + (ackTimeoutMillis / 1000) + " 秒）");
                throw new IOException("小牛仪表导航确认超时（" + (ackTimeoutMillis / 1000) + " 秒）");
            }
            try {
                if (ack.await(Math.min(50, Math.max(1, remainingNanos / 1_000_000L)), TimeUnit.MILLISECONDS)) {
                    if (failure != null) throw failure;
                    if (ackReceived) {
                        awaitingAck = false;
                        return;
                    }
                }
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                throw new IOException("小牛投屏启动被中断", interrupted);
            }
        }
        if (failure != null) throw failure;
        throw new IOException("小牛投屏会话已停止");
    }

    private void write(byte[] frame) throws IOException {
        synchronized (writeLock) {
            if (closed || cancelled) throw new IOException("小牛投屏会话已停止");
            if (out == null) throw new IOException("小牛仪表连接尚未建立");
            try {
                out.write(frame);
                NiuPacketTrace.netTx(frame);
            } catch (IOException error) {
                writeFailed = true;
                throw error;
            }
            lastSuccessfulWriteNanos = System.nanoTime();
            watchdog.noteSuccessfulWrite(lastSuccessfulWriteNanos);
        }
    }

    /**
     * Writes START and only then marks the session eligible for STOP, all under writeLock.
     * A concurrent stop therefore either observes an incomplete START (no STOP) or waits
     * until this complete START is on the wire (STOP allowed once).
     */
    private void writeStart() throws IOException {
        synchronized (writeLock) {
            if (failure != null) throw failure;
            if (closed || cancelled) throw new IOException("小牛投屏会话已停止");
            if (out == null) throw new IOException("小牛仪表连接尚未建立");
            try {
                byte[] start = NiuProtocol.start();
                out.write(start);
                NiuPacketTrace.netTx(start);
            } catch (IOException error) {
                writeFailed = true;
                throw error;
            }
            lastSuccessfulWriteNanos = System.nanoTime();
            watchdog.noteSuccessfulWrite(lastSuccessfulWriteNanos);
            startSent = true;
            startCompleted = true;
        }
    }

    private void pause(long milliseconds) throws IOException {
        long deadline = System.nanoTime() + milliseconds * 1_000_000L;
        while (!cancelled && !closed) {
            if (failure != null) throw failure;
            long remaining = deadline - System.nanoTime();
            if (remaining <= 0) return;
            try {
                Thread.sleep(Math.min(20, Math.max(1, remaining / 1_000_000L)));
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                throw new IOException("小牛投屏启动被中断", interrupted);
            }
        }
        if (failure != null) throw failure;
        throw new IOException("小牛投屏会话已停止");
    }

    /**
     * Discards anything the dashboard sent before the start command (for example a stale
     * readiness ACK), so only an acknowledgement caused by this session can complete the
     * strict start. The read poll is short and bounded; a quiet socket exits immediately.
     */
    private void drainBeforeStart() {
        try {
            socket.setSoTimeout(50);
            InputStream in = input != null ? input : socket.getInputStream();
            byte[] scratch = new byte[512];
            long deadline = System.nanoTime() + 150_000_000L;
            while (!cancelled && !closed && System.nanoTime() < deadline) {
                try {
                    int read = in.read(scratch);
                    if (read < 0) return;
                    if (read > 0) NiuPacketTrace.netRx(scratch, 0, read);
                } catch (SocketTimeoutException quiet) {
                    return;
                }
            }
        } catch (IOException ignored) {
            // A failing drain is handled by the normal connection failure path below.
        } finally {
            try { socket.setSoTimeout(0); } catch (IOException ignored) { }
        }
    }

    private void startReader() {
        reader = new Thread(this::readLoop, "NIU dashboard replies");
        reader.setDaemon(true);
        reader.start();
    }

    private void readLoop() {
        // closeSocket owns both streams. Closing the reader on cancellation
        // would race the final stop write on the same socket.
        try {
            InputStream in = input != null ? input : socket.getInputStream();
            while (!closed && (!cancelled || (phoneHotspot && ackReceived && !writeFailed))) {
                long before = countedInput != null ? countedInput.bytes() : 0L;
                try {
                    if (countedInput != null) countedInput.beginFrameCapture();
                    NiuProtocol.Reply reply = strict
                        ? NiuProtocol.readFrame(in, phoneHotspot)
                        : NiuProtocol.parseReply(NiuProtocol.readReply(in));
                    if (countedInput != null) {
                        byte[] raw = countedInput.endFrameCapture();
                        if (raw.length > 0) NiuPacketTrace.netRx(raw);
                    }
                    if (cancelled) {
                        if (stopAttempted && reply.isStopReply()) {
                            stopStatus = reply.payload[0] & 0xff;
                            return;
                        }
                        continue;
                    }
                    watchdog.noteInboundData(System.nanoTime());
                    replies++;
                    if (doubleStart && !phoneHotspot && !ackReceived && replies <= 5) {
                        startupSamples += String.format(Locale.US, " %02X/%02X %dB",
                                reply.type, reply.subtype, reply.totalLength);
                    }
                    handleReply(reply);
                } catch (NiuProtocol.IncompleteFrameException incomplete) {
                    invalidReplies++;
                    long frameBytes = countedInput != null
                        ? countedInput.bytes() - before
                        : incomplete.received;
                    logReplyFailure("收到字节但帧不完整（本帧已读 " + frameBytes
                        + " 字节，预期 " + incomplete.expected + " 字节载荷）");
                    fail(incomplete);
                    return;
                } catch (NiuProtocol.InvalidLengthException length) {
                    invalidReplies++;
                    lengthMismatches++;
                    logReplyFailure("长度不符（声明长度 " + length.length + " 字节）");
                    fail(length);
                    return;
                } catch (NiuProtocol.InvalidTailException tail) {
                    invalidReplies++;
                    lengthMismatches++;
                    logReplyFailure("长度/尾部不符（帧尾校验字节异常）");
                    fail(tail);
                    return;
                } catch (NiuProtocol.InvalidHeaderException header) {
                    invalidReplies++;
                    logReplyFailure("长度/帧头不符（首部不是 5A A5）");
                    fail(header);
                    return;
                } catch (EOFException closedByPeer) {
                    if (cancelled || closed || closing.get()) return;
                    long frameBytes = countedInput != null ? countedInput.bytes() - before : 0L;
                    if (frameBytes > 0) {
                        invalidReplies++;
                        logReplyFailure("收到字节但帧不完整（关闭前仅读到 " + frameBytes + " 字节）");
                    } else if (replies == 0 && (countedInput == null || countedInput.bytes() == 0)) {
                        logReplyFailure("无数据（对端关闭连接，未收到任何字节）");
                    } else {
                        logReplyFailure("对端关闭连接（完整回包 " + replies + "）");
                    }
                    fail(closedByPeer);
                    return;
                } catch (IOException error) {
                    if (cancelled || closed || closing.get()) return;
                    long frameBytes = countedInput != null ? countedInput.bytes() - before : 0L;
                    invalidReplies++;
                    if (frameBytes > 0) {
                        logReplyFailure("收到字节但帧不完整（本帧已读 " + frameBytes + " 字节）");
                    } else {
                        logReplyFailure("回包解析失败：" + fixedErrorCategory(error));
                    }
                    fail(error);
                    return;
                }
            }
        } catch (IOException error) {
            if (!closed && !cancelled) {
                if (replyLogging) {
                    logReplyFailure("回包解析失败：" + fixedErrorCategory(error));
                }
                fail(error);
            }
        } finally {
            stopReply.countDown();
        }
    }

    private void handleReply(NiuProtocol.Reply reply) {
        if (closed || cancelled) return;
        long now = System.nanoTime();
        if (reply.type == 0x06 && (reply.subtype == 0x07 || reply.subtype == 0x09)
            && reply.sequence != 0 && !phoneHotspot) {
            sequenceMismatches++;
            invalidReplies++;
            logReply(reply, "序号不符（预期 seq=0），已忽略", 0);
            return;
        }
        if (reply.isAck() || (phoneHotspot && reply.type == 0x06 && reply.subtype == 0x07)) {
            if (!startSent) {
                logReply(reply, "确认早于启动，已忽略", 0);
                return;
            }
            boolean phonePreparing = doubleStart && !runtimeStarted && !startRejected;
            if (ackReceived && !phonePreparing) {
                logReply(reply, "重复有效确认，已忽略", lastStartSentNanos);
                return;
            }
            // Strict/normal sessions keep their deadline window; NX compatible does not wait for ACK
            // but still treats a structurally valid refusal as terminal.
            if ((strict && !awaitingAck && !phonePreparing)
                || ((!nxCompatibleStartup && (!hotspotCompatibility || strict)) && now - ackDeadlineNanos >= 0)) {
                logReply(reply, awaitingAck ? "确认已过截止时间，已忽略" : "确认不在等待窗口，已忽略", lastStartSentNanos);
                return;
            }
            if (reply.payload.length != 1 && !(phoneHotspot && reply.payload.length == 0)) {
                lengthMismatches++;
                invalidReplies++;
                logReply(reply, "长度不符（确认载荷 " + reply.payload.length + " 字节，预期 1），已忽略", lastStartSentNanos);
                if (awaitingAck) rejectStrict("小牛仪表导航确认载荷无效");
                return;
            }
            if (!reply.tailValid) {
                lengthMismatches++;
                invalidReplies++;
                logReply(reply, "长度/尾部不符（确认帧尾异常），已忽略", lastStartSentNanos);
                if (awaitingAck) rejectStrict("小牛仪表导航确认尾部异常");
                return;
            }
            if (!reply.checksumValid) {
                checksumMismatches++;
                invalidReplies++;
                logReply(reply, "校验不符（确认 CRC 异常），已忽略", lastStartSentNanos);
                if (awaitingAck) rejectStrict("小牛仪表导航确认 CRC 校验失败");
                return;
            }
            int status = reply.payload.length == 0 ? 0 : reply.payload[0] & 0xff;
            if (status != 0) {
                refusedReplies++;
                logReply(reply, "明确拒绝/占用（状态 " + status + "）", lastStartSentNanos);
                startRejected = true;
                failure = new IOException(NiuOccupancyMessages.refusalMessage(status));
                ack.countDown();
                stopAndClose();
                return;
            }
            if (phonePreparing && phoneSecondStartNanos != 0 && now >= phoneSecondStartNanos && phoneSecondAckNanos == 0)
                phoneSecondAckNanos = now;
            if (ackReceived) return;
            validAcks++;
            lastValidActivityNanos = now;
            ackReceived = true;
            markValidReply(now, lastStartSentNanos);
            if (awaitingAck) {
                awaitingAck = false;
                ack.countDown();
            }
            logReply(reply, "有效确认（状态 0）", lastStartSentNanos);
            return;
        }
        if (reply.isHeartbeat() || (phoneHotspot && reply.type == 0x06 && reply.subtype == 0x09)) {
            if (reply.tailValid && ((reply.checksumValid && (phoneHotspot || reply.totalLength == 14))
                    || reply.isVendorHeartbeatException())) {
                validHeartbeats++;
                lastValidActivityNanos = now;
                markValidReply(now, lastHeartbeatSentNanos);
                logReply(reply, "有效心跳（仅心跳刷新）" + (reply.checksumValid ? "" : "（厂商校验例外）"), lastHeartbeatSentNanos);
            } else {
                invalidReplies++;
                logReply(reply, "心跳等长校验不符（CRC/尾部/长度异常），已忽略", lastHeartbeatSentNanos);
            }
            return;
        }
        if (reply.isHandshakeEcho()) {
            if (reply.tailValid && reply.checksumValid) {
                if (!phoneHotspot) lastValidActivityNanos = now;
                markValidReply(now, lastStartSentNanos);
                logReply(reply, "握手回显（有效）", lastStartSentNanos);
            } else {
                invalidReplies++;
                logReply(reply, "握手回显校验不符（CRC/尾部异常），已忽略", lastStartSentNanos);
            }
            return;
        }
        // Unknown payloads are intentionally ignored by the lenient and strict readers.
        if (doubleStart && !phoneHotspot) invalidReplies++;
        if (replyLogging) logReply(reply, "未知载荷，已忽略", 0);
    }

    private void rejectStrict(String message) {
        startRejected = true;
        if (strict) {
            fail(new IOException(message));
        }
    }

    private String startupStrategyLabel() {
        if (phoneHotspot && phoneHotspotCaptureStartup) {
            return phoneHotspotCaptureHandshake
                ? "手机热点抓包序列：先握手 05/09，再两次 05/07（间隔 427 ms），等待有效 06/07 后预留 1.24 秒，时间戳倒计数 CRC16，SPS/PPS 仅首帧"
                : "手机热点抓包序列：两次 05/07（间隔 236 ms，无 05/09），等待有效 06/07 后预留 1.24 秒，时间戳倒计数 CRC16，SPS/PPS 仅首帧";
        }
        if (phoneHotspot) {
            return "手机热点预握手 05/09 → 两次 05/07，等待有效 06/07 后预留 1.24 秒，启用心跳时写空闲>3秒补发05/09";
        }
        if (doubleStart) return "Wi-Fi 兼容模式 05/09 → 两次 05/07，等待有效 06/07 后预留 1.24 秒，时间戳倒计数 CRC16";
        if (hotspotCompatibility) {
            return "仪表热点兼容（" + (strict ? "严格确认" : "旧握手") + "，标准倒计数 00 00，心跳"
                + (dashboardHeartbeat ? "开" : "关") + "）";
        }
        if (nxCompatibleStartup) {
            return "兼容启动（05/09→05/07，不等待 06/07；首帧后每2秒主动心跳，30秒无有效回包断开）";
        }
        if (wifiDirect) return (strict ? "严格确认（等待06/07）" : "兼容启动（05/09→05/07）")
            + "，首帧后每2秒主动心跳，30秒无有效回包断开";
        if (strict) return "严格确认（仅05/07，等待06/07 seq0 状态0）";
        if (idleHeartbeatEnabled) return "旧版非严格启动（空闲心跳兼容写空闲>3秒/读空闲>10秒）";
        return "旧版非严格启动（05/09→05/07，不等待06/07）";
    }

    private void logStage(String line) {
        Consumer<String> logger = replyLogger;
        if (!replyLogging || logger == null) return;
        logger.accept("小牛关键阶段：" + line);
    }

    // Aggregate counters only. Keep individual frame details behind the reply log switch.
    private void logDirectHeartbeatStats(String phase) {
        Consumer<String> logger = replyLogger;
        if (logger == null) return;
        long age = lastValidReplyAgeMillis();
        logger.accept("P2P 直连心跳 · " + phase + " · 首帧后主动发送 " + runtimeHeartbeatsSent
            + " · 有效心跳 " + validHeartbeats + " · 有效回包 " + validReplies
            + " · 无效帧 " + invalidReplies + " · 最近有效回包 "
            + (age < 0 ? "从未收到" : age + " ms 前"));
    }

    private void logTimeout(String reason) {
        Consumer<String> logger = replyLogger;
        if (!replyLogging || logger == null) return;
        synchronized (logLock) {
            if (timeoutLogged) return;
            timeoutLogged = true;
        }
        logger.accept("小牛关键阶段：超时 · " + reason + " · " + replySummary());
    }

    private void logReplyFailure(String category) {
        Consumer<String> logger = replyLogger;
        if (!replyLogging || logger == null) return;
        logger.accept("小牛回包异常 · " + category + " · " + replySummary());
    }

    private String fixedErrorCategory(IOException error) {
        if (error instanceof java.net.SocketTimeoutException) return "读取等待超时";
        if (error instanceof java.net.SocketException) return "连接异常（未输出原始信息）";
        return "读取失败（未输出原始信息）";
    }

    private String replySummary() {
        long bytes = countedInput != null ? countedInput.bytes() : 0L;
        if (bytes == 0 && replies == 0) return "无数据（未收到任何字节）";
        StringBuilder summary = new StringBuilder()
            .append("收到字节 ").append(bytes)
            .append(" · 完整回包 ").append(replies)
            .append(" · 有效确认 ").append(validAcks)
            .append(" · 明确拒绝/占用 ").append(refusedReplies)
            .append(" · 仅心跳 ").append(validHeartbeats)
            .append(" · 无效帧 ").append(invalidReplies);
        if (doubleStart && !phoneHotspot) {
            summary.append(" · 长度异常 ").append(lengthMismatches)
                .append(" · 校验异常 ").append(checksumMismatches)
                .append(" · 序号异常 ").append(sequenceMismatches);
            if (!startupSamples.isEmpty()) summary.append(" · 启动采样").append(startupSamples);
        }
        if (validAcks == 0 && refusedReplies == 0 && validHeartbeats > 0) {
            summary.append("（仅收到心跳，未收到有效确认）");
        } else if (bytes > 0 && replies == 0) {
            summary.append("（收到字节但没有完整有效回包）");
        }
        return summary.toString();
    }

    private void logReply(NiuProtocol.Reply reply, String status, long referenceNanos) {
        Consumer<String> logger = replyLogger;
        if (!replyLogging || logger == null) return;
        String checksum = reply.checksumValid ? "CRC正常"
            : reply.isVendorHeartbeatException() ? "CRC例外" : "CRC异常";
        String tail = reply.tailValid ? "" : "尾部异常 · ";
        String latency = referenceNanos > 0
            ? " · " + Math.max(0, (System.nanoTime() - referenceNanos) / 1_000_000L) + " ms"
            : "";
        String line = String.format(Locale.US, "小牛回包 %02X/%02X seq=%d · %d B · %s · %s%s%s",
            reply.type, reply.subtype, reply.sequence, reply.totalLength, checksum, tail, status, latency);
        // Repeated identical replies (for example ~2s heartbeats) are merged to avoid log spam.
        synchronized (logLock) {
            long now = System.nanoTime();
            String key = reply.type + "/" + reply.subtype + "/" + reply.sequence + "/" + status;
            if (key.equals(lastReplyLogKey) && lastReplyLogNanos > 0
                && now - lastReplyLogNanos < 5_000_000_000L) {
                suppressedReplyLogs++;
                return;
            }
            int suppressed = suppressedReplyLogs;
            suppressedReplyLogs = 0;
            lastReplyLogKey = key;
            lastReplyLogNanos = now;
            if (suppressed > 0) line = line + "（合并省略 " + suppressed + " 条同类）";
            try {
                logger.accept(line);
            } catch (RuntimeException ignored) {
                // A failing diagnostic listener must never break the projection session.
            }
        }
    }

    private static final class CountingInputStream extends InputStream {
        private final InputStream delegate;
        private final ByteArrayOutputStream capture = new ByteArrayOutputStream();
        private volatile long count;
        private boolean capturing;

        CountingInputStream(InputStream delegate) {
            this.delegate = delegate;
        }

        long bytes() {
            return count;
        }

        void beginFrameCapture() {
            capture.reset();
            capturing = true;
        }

        byte[] endFrameCapture() {
            capturing = false;
            byte[] result = capture.toByteArray();
            capture.reset();
            return result;
        }

        @Override
        public int read() throws IOException {
            int value = delegate.read();
            if (value >= 0) {
                count++;
                if (capturing) capture.write(value);
            }
            return value;
        }

        @Override
        public int read(byte[] buffer, int offset, int length) throws IOException {
            int read = delegate.read(buffer, offset, length);
            if (read > 0) {
                count += read;
                if (capturing) capture.write(buffer, offset, read);
            }
            return read;
        }

        @Override
        public void close() throws IOException {
            delegate.close();
        }
    }

    private void fail(IOException error) {
        if (cancelled || closed) return;
        if (failure == null) failure = new IOException("小牛仪表连接中断：" + message(error), error);
        ack.countDown();
        // A protocol/parser error can leave the write side usable. Never reconnect
        // just to issue STOP, and never send it on a different session.
        if (startSent && !(error instanceof java.io.EOFException) && !(error instanceof java.net.SocketException))
            stopAndClose();
        else closeSocket();
    }

    private static String message(IOException error) {
        String text = error.getMessage();
        return text == null || text.isEmpty() ? error.getClass().getSimpleName() : text;
    }

    /** Immediate stop path: never blocks the caller while a STOP frame is attempted. */
    void cancel() {
        // A requested dashboard stop owns the original socket before publishing
        // cancellation. The worker's finally/close must not win the race and drop STOP.
        boolean dashboardStop = doubleStart && !phoneHotspot;
        if (dashboardStop && (closed || !closing.compareAndSet(false, true))) return;
        // Publish cancellation first so no new video frame can start, then let a helper
        // wait (bounded) for the frame already inside writeLock to finish.
        cancelled = true;
        watchdog.stop();
        ack.countDown();
        synchronized (socketLock) {
            if (connectingSocket != null) {
                closeQuietly(connectingSocket);
                connectingSocket = null;
            }
        }
        if (closed || (!dashboardStop && closing.get())) return;
        Thread end = new Thread(() -> {
            if (dashboardStop) finishStop(true);
            else stopAndClose();
        }, "NIU dashboard stop");
        end.setDaemon(true);
        end.start();
    }

    @Override
    public void close() {
        if (closed) return;
        stopAndClose();
    }

    private void stopAndClose() {
        cancelled = true;
        watchdog.stop();
        ack.countDown();
        if (!closing.compareAndSet(false, true)) return;
        finishStop(false);
    }

    private void finishStop(boolean requested) {
        // Automatic recovery and failed starts only release the old dashboard
        // connection. Never issue STOP on a replacement socket or after refusal.
        if (doubleStart && !phoneHotspot && (!requested || failure != null || startRejected)) {
            closeSocket();
            return;
        }
        Thread end = new Thread(this::writeStop, "NIU dashboard stop");
        end.setDaemon(true);
        end.start();
        boolean finished = false;
        try {
            end.join(STOP_WAIT_MS);
            finished = !end.isAlive();
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
        }
        if (!finished) {
            stopTimedOut = true;
            if (!stopCompleted && startCompleted) {
                logStop("小牛 TCP 停止请求等待旧写入超时，已强制关闭仪表连接，未插入结束请求，未确认仪表恢复");
            }
        }
        if (finished && stopWritten && phoneHotspot && ackReceived && reader != Thread.currentThread()) {
            Thread wait = new Thread(this::waitForStopReply, "NIU stop confirmation");
            wait.setDaemon(true);
            wait.start();
            return;
        }
        closeSocket();
    }

    private void waitForStopReply() {
        try {
            long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(STOP_ACK_MS);
            long interval = TimeUnit.MILLISECONDS.toNanos(STOP_HEARTBEAT_MS);
            while (stopReply.getCount() > 0 && !closed) {
                long remaining = deadline - System.nanoTime();
                if (remaining <= 0 || stopReply.await(Math.min(remaining, interval), TimeUnit.NANOSECONDS)) break;
                synchronized (writeLock) {
                    if (closed || stopReply.getCount() == 0 || System.nanoTime() >= deadline) break;
                    byte[] heartbeat = NiuProtocol.heartbeat();
                    out.write(heartbeat);
                    NiuPacketTrace.netTx(heartbeat);
                    out.flush();
                }
            }
            if (stopReply.getCount() != 0) {
                logStop("小牛 TCP 结束确认超时，未收到有效 06/08");
            } else if (stopStatus == 0) {
                logStop("小牛 TCP 已收到 06/08 结束确认，仪表画面恢复待核实");
                Thread.sleep(STOP_LINGER_MS);
            } else if (stopStatus > 0) {
                logStop("小牛 TCP 结束请求被拒绝，状态 " + stopStatus);
            } else {
                logStop("小牛 TCP 在 06/08 结束确认前断开");
            }
        } catch (IOException error) {
            logStop("小牛 TCP 等待退出时心跳写入失败，仪表恢复状态未知");
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
        } finally {
            closeSocket();
        }
    }

    private void writeStop() {
        try {
            writeStopLocked();
        } finally {
            stopCompleted = true;
        }
    }

    /**
     * Runs while holding writeLock, so an already-started video frame either finishes
     * ahead of STOP or the socket is force-closed by stopAndClose. STOP is attempted at
     * most once and is never appended after a failed/partial write or an unfinished START.
     */
    private void writeStopLocked() {
        synchronized (writeLock) {
            if (!startCompleted || stopAttempted) return;
            if (stopTimedOut || closed) return;
            if (writeFailed) {
                logStop("小牛 TCP 视频写入已失败，未发送结束请求，仪表恢复状态未知");
                return;
            }
            Socket current = socket;
            if (current == null || out == null || !current.isConnected() || current.isClosed() ||
                current.isOutputShutdown()) return;
            stopAttempted = true;
            try {
                byte[] stop = NiuProtocol.stop();
                out.write(stop);
                NiuPacketTrace.netTx(stop);
                out.flush();
                stopWritten = true;
                logStop("小牛 TCP 停止请求已写入，仪表恢复待核实");
            } catch (IOException error) {
                writeFailed = true;
                logStop("小牛 TCP 停止请求写入失败，仪表恢复状态未知");
            }
        }
    }

    private void logStop(String line) {
        if (!replyLogging) return;
        Consumer<String> logger = replyLogger;
        if (logger != null) logger.accept(line);
    }

    private void closeSocket() {
        closed = true;
        watchdog.stop();
        awaitingAck = false;
        ack.countDown();
        Thread monitor = watchdogThread;
        watchdogThread = null;
        if (monitor != null && monitor != Thread.currentThread()) monitor.interrupt();
        synchronized (socketLock) {
            closeQuietly(connectingSocket);
            connectingSocket = null;
            closeQuietly(socket);
        }
        Thread active = reader;
        if (active != null && active != Thread.currentThread()) {
            try { active.join(250); } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
            }
        }
    }

    private void startWatchdog() {
        if (!autoReconnectOnStall) return;
        Thread monitor = new Thread(this::watchdogLoop, "NIU hotspot watchdog");
        monitor.setDaemon(true);
        watchdogThread = monitor;
        monitor.start();
    }

    private void watchdogLoop() {
        while (!closed && !cancelled && failure == null) {
            try {
                evaluateWatchdog(System.nanoTime());
                Thread.sleep(100L);
            } catch (InterruptedException interrupted) {
                if (closed || cancelled) return;
            } catch (Throwable ignored) {
                // Watchdog failures must never crash the sender thread; unsupported probes degrade.
            }
        }
    }

    private void evaluateWatchdog(long nowNanos) {
        if (!autoReconnectOnStall) return;
        if (closed || cancelled || startRejected || failure != null || !runtimeStarted) return;
        NiuLinkWatchdog.Trigger trigger = watchdog.evaluate(nowNanos, cachedPendingOutputBytes(nowNanos), !wifiDirect);
        if (trigger != NiuLinkWatchdog.Trigger.NONE) triggerWatchdog(trigger);
    }

    /** Query the kernel queue at most four times per second; never reflect on every video frame. */
    private long cachedPendingOutputBytes(long nowNanos) {
        synchronized (watchdogLock) {
            if (lastPendingQueryNanos != 0L && nowNanos >= lastPendingQueryNanos
                && nowNanos - lastPendingQueryNanos < 250_000_000L) {
                return cachedPendingOutputBytes;
            }
            lastPendingQueryNanos = nowNanos;
            cachedPendingOutputBytes = queryPendingOutputBytes();
            return cachedPendingOutputBytes;
        }
    }

    private void triggerWatchdog(NiuLinkWatchdog.Trigger trigger) {
        if (trigger == NiuLinkWatchdog.Trigger.NONE) return;
        synchronized (watchdogLock) {
            if (closed || cancelled || startRejected || failure != null || !runtimeStarted) return;
            String text = NiuLinkWatchdog.message(trigger);
            failure = new IOException("小牛仪表连接中断：" + text);
            logTimeout(text);
        }
        // Force-close only. Never write STOP or another frame here, so a stalled writer
        // unblocks with EOF and the existing transport-lost recovery reconnects cleanly.
        watchdog.stop();
        closeSocket();
    }

    /**
     * Reads the kernel TCP send queue via the hidden Os.ioctlInt(TIOCOUTQ) when available.
     * A negative result means unsupported: backlog checks are skipped, never fabricated.
     */
    private long queryPendingOutputBytes() {
        PendingOutputBytesProvider provider = pendingOutputBytesProviderForTest;
        if (provider != null) {
            try {
                return provider.pendingOutputBytes();
            } catch (Throwable unsupported) {
                return -1L;
            }
        }
        if (pendingOutputUnsupported) return -1L;
        try {
            if (!resolveKernelProbe()) {
                pendingOutputUnsupported = true;
                return -1L;
            }
            Socket current = socket;
            if (current == null) return -1L;
            FileDescriptor descriptor = socketFileDescriptor(current);
            if (descriptor == null || !descriptor.valid()) return -1L;
            Object value = kernelMutableIntCtor.newInstance(0);
            kernelIoctlMethod.invoke(null, descriptor, 0x5411, value); // TIOCOUTQ on Linux/Android.
            int pending = kernelMutableIntValueField.getInt(value);
            return pending >= 0 ? pending : -1L;
        } catch (Throwable unsupported) {
            pendingOutputUnsupported = true;
            return -1L;
        }
    }

    private static synchronized boolean resolveKernelProbe() {
        if (kernelProbeResolved) return kernelIoctlMethod != null;
        kernelProbeResolved = true;
        try {
            Class<?> mutableIntClass = Class.forName("android.util.MutableInt");
            Class<?> osClass = Class.forName("android.system.Os");
            kernelMutableIntCtor = mutableIntClass.getConstructor(int.class);
            kernelMutableIntValueField = mutableIntClass.getField("value");
            kernelIoctlMethod = osClass.getMethod("ioctlInt", FileDescriptor.class, int.class, mutableIntClass);
            kernelSocketFdMethod = Socket.class.getMethod("getFileDescriptor$");
            return true;
        } catch (Throwable unsupported) {
            kernelIoctlMethod = null;
            kernelMutableIntCtor = null;
            kernelMutableIntValueField = null;
            kernelSocketFdMethod = null;
            return false;
        }
    }

    private static FileDescriptor socketFileDescriptor(Socket socket) {
        if (!resolveKernelProbe() || kernelSocketFdMethod == null) return null;
        try {
            Object fd = kernelSocketFdMethod.invoke(socket);
            return fd instanceof FileDescriptor ? (FileDescriptor) fd : null;
        } catch (Throwable unsupported) {
            return null;
        }
    }
}
