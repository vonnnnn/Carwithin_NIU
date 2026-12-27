import CoreImage
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import Foundation
import VideoToolbox
import CoreLocation
import NetworkExtension
import Darwin
import UIKit

/// Read only speed from an existing foreground grant. No coordinate history or permission prompt.
final class NiuMapSpeed: NSObject, CLLocationManagerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var sample: (Date, Double)?
    private var manager: CLLocationManager?

    var kmh: Double? {
        lock.withLock {
            guard let (date, value) = sample, (0...5).contains(-date.timeIntervalSinceNow) else { return nil }
            return value
        }
    }

    func interval() -> TimeInterval {
        return Double(NiuMapCadence.milliseconds(speedKmh: kmh)) / 1000
    }

    @MainActor func start() {
        guard manager == nil else { return }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(resume), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(pause), name: UIApplication.willResignActiveNotification, object: nil)
        manager = CLLocationManager()
        manager?.delegate = self
        resume()
    }

    @MainActor @objc private func resume() {
        guard let manager, UIApplication.shared.applicationState == .active else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: manager.startUpdatingLocation()
        default: pause()
        }
    }

    @objc private func pause() {
        manager?.stopUpdatingLocation()
        lock.withLock { sample = nil }
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        manager?.delegate = nil
        pause()
        manager = nil
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === self.manager, let fix = locations.last else { return }
        lock.withLock { sample = fix.speed >= 0 ? (fix.timestamp, fix.speed * 3.6) : nil }
    }
}

/// 小牛 Wi-Fi 投屏：TCP 11119 的 H.264 仪表推流。
///
/// 目前只有 800×480 完成实车验证；其余尺寸只说明该协议能发送，
/// 不代表某个机型一定支持。手机加入仪表热点或与仪表同一局域网后，作为 TCP 客户端连接：
/// - 控制：`05 09` 握手、`05 07` 开始、`05 08` 结束（仪表回 `06 xx`）
/// - 标准视频：`5A A5` + u16BE 长度 + 13 字节头（`03 05` + 6B 保留 + u24BE 整帧长度
///   + u16BE 倒计数分片号）+ H.264 Annex-B + 2B 校验 + `0x96`
/// - 时间戳＋字节偏移：`5A A5` + u16BE 长度 + `03 05` + u32BE 时间戳 + `4C` + u32BE 整帧长度
///   + u32BE 偏移 + H.264 Annex-B + `0x96`（无 CRC、无倒计数）
/// - 时间戳＋倒计数：`5A A5` + u16BE(chunk+16) + `03 05` + u8(分片号%255) + u32BE Unix 秒
///   + u32BE 整帧长度 + u16BE 剩余分片 + H.264 Annex-B + CRC16 + `0x96`（固定 CRC16）
/// - 每片数据 ≤ 4096 字节；时间戳＋倒计数的单个访问单元 ≤ 2 MiB
/// - 倒计数格式可用 CRC16（默认）或 `00 00`
///
/// 手机热点先握手并发送两次 05/07，其他严格模式直接发一次。收到有效 06/07 后才
/// 发送视频；可选周期心跳（`05/09`）与心跳超时检测，均按连接重置。
///
/// 编码要求：H.264 High、无 B 帧、无 AUD、默认 1 秒 IDR 并重复 SPS/PPS。
/// VideoToolbox 的等级由预设和尺寸/帧率预算决定：Android 标准预设在 High 3.0
/// （≤1620 MB/帧、≤40500 MB/秒）或 High 3.1（≤3600 MB/帧、≤108000 MB/秒）内使用对应等级，
/// 超出预算时回落到 High AutoLevel；iOS 车型预设和自定义尺寸使用 High AutoLevel。
///
/// 小牛 iOS 车型预设默认 800×260（NXT Hyper 2024 5 寸）；四个 Android 标准预设
/// （800×336 / 800×480 / 480×192 / 1024×600）默认 60 FPS、固定 6 Mbps。
/// 帧率还可选「动态（10–60 FPS）」：静止约 10 FPS、画面变化 30 FPS、连续变化最高 60 FPS，
/// 并受解析后的 CarPlay 源帧率上限约束；固定档不受影响。
/// 关键帧间隔、SPS 等级声明、分片格式和分片校验都是独立设置；
/// 预设选择只会重置帧率（已选动态时保留）、码率和分片格式。
///
/// 实车反馈长时间/拖动地图后出现马赛克，官方码流只按需发送（平均约 4 FPS，
/// 动画时约 13 FPS）。这里做了三件事：
/// 1. 静止画面去重，不再按固定帧率重复编码/发送同一张图（按关键帧间隔补关键帧）；
/// 2. 解码队列积压时整条解码链复位并等待 IDR，避免丢帧后参考帧错位造成的花屏；
/// 3. 帧率、分辨率、码率、关键帧、SPS 声明和校验可在输出设置里独立调整。
/// 启动前检查保存的连接方式与仪表地址；只给出提示，不猜测设备、不回退到其他方式。
enum NiuWifiLinkStartup {
    static func targetProblem(mode: NiuWifiLinkMode, target: String) -> String? {
        guard let resolved = NiuLinkTargetResolver.resolve(mode: mode, manual: target, transient: nil) else {
            return mode.requiresExplicitTarget
                ? NiuLocalAddressSelection.missingTarget(mode).message
                : nil
        }
        if let issue = NiuIPv4.issue(resolved.value, allowEmpty: false) {
            return NiuLocalAddressSelection.invalidTarget(mode, issue).message
        }
        return nil
    }
}

/// 每条 TCP 连接独立的写通道：整帧视频、心跳与结束通知共用同一把写锁。
/// 停止时先禁止新写，再有限等待已开始的整帧收尾；超时只强制关闭这一条旧连接。
/// 这样 STOP 不会夹在视频分片中间，也不会在结束包之后继续写视频或重复写 STOP。
private final class NiuOutboundLink: @unchecked Sendable {
    private static let stopWait: TimeInterval = 0.5

    enum StopWriteOutcome: Equatable {
        case sent
        case skipped
        case abortedBeforeSend
    }

    let socket: TailingSocket
    let generation: Int

    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private var acceptingWrites = true
    private var writeFailed = false
    private var hardClosed = false
    private var finishing = false
    private var stopAttempted = false

    init(socket: TailingSocket, generation: Int) {
        self.socket = socket
        self.generation = generation
    }

    /// 从会话摘除连接时调用：只切换状态，不执行 IO；不打断已经开始的整帧。
    func beginClosing() {
        stateLock.withLock { acceptingWrites = false }
    }

    private func ensureAccepting() throws {
        let allowed = stateLock.withLock { acceptingWrites && !hardClosed }
        guard allowed else { throw TailingError.closed }
    }

    private func markWriteFailed() {
        stateLock.withLock { writeFailed = true }
    }

    /// 一次完整视频帧（所有分片）在同一把写锁内写完；停止只禁止下一帧，不截断当前帧。
    /// `adaptivePacing` 仅由仪表热点兼容模式开启：按整帧体积自适应间隔，用户 ms 为下限。
    func writeFrame(_ packets: [Data], fragmented: Bool, delayMs: Int,
                    timeout: TimeInterval, adaptivePacing: Bool = false,
                    frameBytes: Int? = nil) throws {
        guard !packets.isEmpty else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        try ensureAccepting()
        do {
            if fragmented {
                // 逐片 write 并留间隔：部分仪表固件对整帧大突发会丢尾部，
                // 表现为彩色噪点/半帧花屏。整帧都在同一把写锁内，STOP 不会插进中间。
                let delay: TimeInterval
                if adaptivePacing {
                    let bytes = frameBytes ?? packets.reduce(0) { $0 + $1.count }
                    delay = NiuCompatibilityFragmentPacing.seconds(frameBytes: bytes,
                                                                   userDelayMilliseconds: delayMs)
                } else {
                    delay = Double(delayMs) / 1000
                }
                for packet in packets {
                    try socket.write(packet, timeout: timeout)
                    if delay > 0 {
                        Thread.sleep(forTimeInterval: delay)
                    }
                }
            } else {
                var buffer = Data()
                for packet in packets { buffer.append(packet) }
                try socket.write(buffer, timeout: timeout)
            }
        } catch {
            markWriteFailed()
            throw error
        }
    }

    /// 补发启动和心跳同样串行在整帧之间，不会插进一帧视频中间。
    func writeControl(_ data: Data, timeout: TimeInterval) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try ensureAccepting()
        do {
            try socket.write(data, timeout: timeout)
        } catch {
            markWriteFailed()
            throw error
        }
    }

    /// 停止原连接：先禁止新写，有限等待已开始的整帧；拿到写锁并确认可发后才 arm 确认窗口，
    /// 随即最多写一次 STOP。返回 sent 表示 STOP 已写出，由调用方在限定时间内等待 06/08
    /// 确认并负责关闭 socket；断连、写过失败或等待写锁超时时不向可能损坏的流补发 STOP。
    func writeStopOnce(canSend: Bool, onLog: (String) -> Void,
                       prepareStop: (() -> Bool)? = nil) -> StopWriteOutcome {
        let owner = stateLock.withLock { () -> Bool in
            guard !finishing else { return false }
            finishing = true
            acceptingWrites = false
            return true
        }
        guard owner else { return .skipped }

        guard writeLock.lock(before: Date(timeIntervalSinceNow: Self.stopWait)) else {
            stateLock.withLock {
                hardClosed = true
                acceptingWrites = false
            }
            socket.close()
            onLog("小牛投屏：结束通知等待旧写入超时，已强制关闭原连接，未发送结束通知，仪表画面恢复未知")
            return .skipped
        }
        defer { writeLock.unlock() }
        let state = stateLock.withLock { () -> (writeFailed: Bool, hardClosed: Bool, stopAttempted: Bool) in
            (writeFailed, hardClosed, stopAttempted)
        }
        if state.stopAttempted || state.hardClosed { return .skipped }
        guard canSend else {
            onLog("小牛投屏：连接已断开，未发送结束通知，仪表恢复状态未知")
            return .skipped
        }
        if state.writeFailed {
            onLog("小牛投屏：视频写入已失败，未再发送结束通知，仪表恢复状态未知")
            return .skipped
        }
        if let prepareStop, !prepareStop() { return .abortedBeforeSend }
        stateLock.withLock { stopAttempted = true }
        do {
            try socket.write(NiuProtocol.end, timeout: 0.5)
            return .sent
        } catch {
            markWriteFailed()
            if let failure = error as? TailingError, case .timeout = failure {
                onLog("小牛投屏：结束通知写入超时，仪表恢复状态未知")
            } else {
                onLog("小牛投屏：结束通知写入失败，仪表恢复状态未知")
            }
            return .skipped
        }
    }

    /// 结束确认等待期间仅允许补发心跳，不恢复视频写入，也不会重复发送 STOP。
    func writeStopHeartbeat(timeout: TimeInterval) throws {
        guard writeLock.lock(before: Date(timeIntervalSinceNow: timeout)) else {
            throw TailingError.timeout(CWL("等待结束确认心跳写入"))
        }
        defer { writeLock.unlock() }
        let allowed = stateLock.withLock { stopAttempted && !hardClosed && !writeFailed }
        guard allowed else { throw TailingError.closed }
        do {
            try socket.write(NiuProtocol.handshake, timeout: timeout)
        } catch {
            markWriteFailed()
            throw error
        }
    }

    func close() {
        stateLock.withLock {
            hardClosed = true
            acceptingWrites = false
        }
        socket.close()
    }
}

/// The address reply is scoped to one retry gap. Late replies cannot change a later attempt.
final class NiuPhoneAddressRecheck: @unchecked Sendable {
    private let lock = NSLock()
    private var address: String?
    func publish(_ ip: String) { lock.withLock { address = ip } }
    func result() -> String? { lock.withLock { address } }
}

/// One request from the serial video worker to the main-thread BLE owner.
/// Timeout, user stop and asynchronous join callbacks race to finish only once.
final class NiuDashboardRecoveryRequest: @unchecked Sendable {
    enum Outcome { case retry(String), stop }
    let previousTarget: String
    private let lock = NSLock()
    private var outcome: Outcome?
    let requireFreshStatus: Bool
    let rejoin: Bool
    init(previousTarget: String, requireFreshStatus: Bool, rejoin: Bool) {
        self.rejoin = rejoin
        self.previousTarget = previousTarget
        self.requireFreshStatus = requireFreshStatus
    }
    var result: Outcome? { lock.withLock { outcome } }
    func finish(_ value: Outcome) {
        lock.withLock { if outcome == nil { outcome = value } }
    }
}

enum NiuOutputDiagnosticKind: String, Sendable {
    case dashboardRecovery
    case sessionStarted
    case phoneAddressRecheck
    case tcpConnected
    case firstFrameWritten
    case firstFrameFailed
    case stoppedWithoutRecovery
}

final class NiuOutput: @unchecked Sendable {
    static let diagnosticNotification = Notification.Name("CarWithin.NiuOutputDiagnostic")
    static let diagnosticKindKey = "kind"
    static let diagnosticSessionKey = "session"
    /// 解码队列上限；超过后丢弃到下一个关键帧并重连解码器，保证不破坏参考链。
    static let maximumQueuedFrames = 10
    private let queue = DispatchQueue(label: "CarWithin.niu", qos: .userInitiated)
    private let overlayLock = NSLock()
    private var storedBMSOverlay: CGImage?
    private var storedBMSConfiguration = ANTBMSCardConfiguration()
    private var session: Session?

    deinit { stop() }

    /// 把 BMS 悬浮窗合成进真正发给仪表的编码流；暂停/后台/独立来源均复用同一张真实卡片。
    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        overlayLock.withLock {
            storedBMSOverlay = image
            storedBMSConfiguration = configuration
        }
        session?.setBMSOverlay(image, configuration: configuration)
    }

    func start(localAddress: String, targetAddress: String, linkMode: NiuWifiLinkMode = .instrumentWiFi, phoneStartup: NiuPhoneStartup? = nil,
               cluster: CarPlayClusterSession? = nil,
               onState: @escaping (String) -> Void,
               onLog: @escaping (String) -> Void,
               onStatus: ((NiuOutputRuntimeStatus) -> Void)? = nil,
               requestKeyframe: @escaping () -> Void) {
        start(localAddress: localAddress, targetAddress: targetAddress, linkMode: linkMode, phoneStartup: phoneStartup,
              independent: false, cluster: cluster, onState: onState, onLog: onLog, onStatus: onStatus,
              requestKeyframe: requestKeyframe)
    }

    /// 独立来源（地图/仪表）：不依赖本机 CarPlay 解码，直接向编码队列送入原始 CVPixelBuffer。
    func startIndependent(localAddress: String, targetAddress: String, linkMode: NiuWifiLinkMode = .instrumentWiFi, phoneStartup: NiuPhoneStartup? = nil,
                          onState: @escaping (String) -> Void,
                          onLog: @escaping (String) -> Void,
                          onStatus: ((NiuOutputRuntimeStatus) -> Void)? = nil,
                          requestKeyframe: @escaping () -> Void) {
        start(localAddress: localAddress, targetAddress: targetAddress, linkMode: linkMode, phoneStartup: phoneStartup,
              independent: true, onState: onState, onLog: onLog, onStatus: onStatus,
              requestKeyframe: requestKeyframe)
    }

    private func start(localAddress: String, targetAddress: String, linkMode: NiuWifiLinkMode, phoneStartup: NiuPhoneStartup?,
                       independent: Bool, cluster: CarPlayClusterSession? = nil, onState: @escaping (String) -> Void,
                       onLog: @escaping (String) -> Void,
                       onStatus: ((NiuOutputRuntimeStatus) -> Void)?,
                       requestKeyframe: @escaping () -> Void) {
        stop()
        let trimmedTarget = targetAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTarget = linkMode == .instrumentWiFi && trimmedTarget.isEmpty
            ? (ReceiverConfiguration.gatewayIPv4(for: localAddress)
                ?? NiuWifiLinkSettings.defaultDashboardTarget)
            : targetAddress
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: effectiveTarget,
                           linkMode: linkMode, independent: independent,
                           settings: NiuVideoSettings.load(), onState: onState, onLog: onLog,
                           onStatus: onStatus, requestKeyframe: requestKeyframe)
        next.cluster = cluster
        next.phoneStartup = phoneStartup
        session = next
        let overlay = overlayLock.withLock { (storedBMSOverlay, storedBMSConfiguration) }
        next.setBMSOverlay(overlay.0, configuration: overlay.1)
        next.start()
    }

    /// 独立来源的最新原始帧入口；会话内部只保留最新一帧并在编码队列合并积压，不排队历史帧。
    func append(_ pixelBuffer: CVPixelBuffer) {
        session?.ingest(pixelBuffer)
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    /// 内部刷新：暂停发送一瞬间、请求 CarPlay 关键帧并重建编解码器，不重连 NIU TCP。
    /// 对应“开相机再回来 / 锁屏再解锁”后画面恢复的现象。
    func requestRefresh() {
        session?.requestSoftRefresh()
    }

    /// 深度刷新：额外重连 NIU TCP，让仪表解码器彻底复位。
    func requestDeepRefresh() {
        session?.requestDeepRefresh()
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let localAddress: String
        private var targetAddress: String
        private var primaryPhoneTarget: String
        var phoneStartup: NiuPhoneStartup?
        private var phonePeers = NiuPhoneHotspotPeers()

        private func recheckPhoneTarget(local: String, gap: TimeInterval) {
            let request = NiuPhoneAddressRecheck()
            emitDiagnostic(.phoneAddressRecheck, recheck: request)
            waitOnActive(gap)
            guard active else { return }
            if let fresh = request.result(), sameSubnet(local, fresh), fresh != local {
                onLog(fresh == primaryPhoneTarget ? "手机热点：蓝牙复查地址未变，继续重连" :
                      "手机热点：仪表地址已更新，使用新地址重连 TCP 11119")
                primaryPhoneTarget = fresh
            } else {
                onLog("手机热点：未获取新的有效蓝牙地址，保留当前仪表地址")
            }
            targetAddress = primaryPhoneTarget
        }

        // Use the retry gap for discovery. A failed alternate always yields
        // the next attempt to the original address, within one shared budget.
        private func retryPhoneTarget(local: String, deadline: TimeInterval, gap: TimeInterval) {
            let now = ProcessInfo.processInfo.systemUptime
            let retryAt = min(deadline, now + gap)
            let next = phonePeers.retry(local: local, history: phoneStartup?.history,
                                        primary: primaryPhoneTarget, current: targetAddress,
                                        deadline: deadline, retryAt: retryAt, active: { self.active })
            guard active else { return }
            targetAddress = next
            if targetAddress == primaryPhoneTarget {
                onLog("手机热点：保留原仪表地址，继续等待 TCP 11119")
                waitOnActive(retryAt - ProcessInfo.processInfo.systemUptime)
            } else {
                onLog("手机热点：尝试历史或同网段仪表地址，等待 06/07 确认")
            }
        }
        /// 保存的连接方式；每次重连都按它重新选择本机地址，不会回退到其他方式。
        let linkMode: NiuWifiLinkMode
        private let dashboardAP: Bool
        private let dashboardSSID: String?
        private var doubleStart: Bool { linkMode == .phoneHotspot || dashboardAP }
        private var startupLabel: String { dashboardAP ? NiuDashboardAP.title : CWL("手机热点") }
        let settings: NiuVideoSettings
        let geometry: NiuAspectGeometry
        let independentArea: DisplayViewArea
        let independentSource: Bool
        let adaptivePacingActive: Bool
        let linkWatchdogActive: Bool
        let advanceDelayActive: Bool
        let advanced: NiuAdvancedProjectionSettings
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let onStatus: ((NiuOutputRuntimeStatus) -> Void)?
        let requestKeyframe: () -> Void

        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var firstFrameWritten = false
        private var queued = 0
        /// 输入积压后暂停接收非关键帧，直到下一个 IDR。
        private var resyncPending = false
        private var lastKeyframeRequest = -Double.infinity
        private var keyframeRequests = 0
        private var refreshing = false
        private var pausedUntil = 0.0
        private var lastAutoRefresh = ProcessInfo.processInfo.systemUptime
        private let latency: NiuLatencyOptions?
        private var writeFeedback: NiuWriteFeedback?
        private var newestOnly: Bool { latency?.latest == true && !advanceDelayActive }
        private var adaptivePolicy: NiuPhoneHotspotAdaptivePolicy
        private var motionActive = false
        private var lastMotionAt = 0.0
        private var lastMotionRefreshAt = -Double.infinity
        private var previousSample: [UInt8]?
        /// 动态帧率调度状态；只在编码队列（`queue`）上访问，避免锁竞争和额外同步。
        private var autoSchedule = NiuAutoFrameRateSchedule()
        /// BMS 悬浮窗：只在编码队列上合成，避免手机预览层重复绘制。
        private var bmsOverlay: CIImage?
        private var bmsConfiguration = ANTBMSCardConfiguration()
        /// 兼容模式链路看门狗：仅当前连接、首帧成功后武装，随会话/连接复位。
        private var watchdog = NiuCompatibilityWatchdog()
        private var lastBacklogProbe = -Double.infinity

        private var link: NiuOutboundLink?
        private var connectingSocket: TailingSocket?
        private var socketGeneration = 0
        private var closedGeneration = -1
        private var readerFailure: String?
        /// 手机热点优雅停止按连接代次保留 draining/armed 状态，旧连接不影响新连接。
        private var pendingStops: [Int: NiuStopWaitState] = [:]
        /// 当前 socket 的读取线程是否已启动；只有 reader 存活才期待 06/08 确认。
        private var readerGeneration: Int?
        private var telemetry = NiuLiveResponseTelemetry()
        /// 当前连接的严格启动确认与心跳状态；只在新连接安装时重置。
        private struct DashboardAckTimeout: LocalizedError {
            let message: String
            var errorDescription: String? { message }
        }
        private var dashboardReplies = NiuDashboardAP.StartupReplies()
        private var startGate = NiuStartAcknowledgementGate()
        private var phoneStart: NiuPhoneHotspotStartSequence?
        private var heartbeat = NiuHeartbeatState()
        private var connectionStartedAt = 0.0
        private let diagnosticSessionID = UUID().uuidString
        private var responseLog = NiuResponseLogTracker()
        private var didLogRuntimeHeartbeat = false

        private func emitDiagnostic(_ kind: NiuOutputDiagnosticKind,
                                    recheck: NiuPhoneAddressRecheck? = nil,
                                    dashboardFailure: String? = nil,
                                    recovery: NiuDashboardRecoveryRequest? = nil) {
            let session = diagnosticSessionID
            let phoneTarget = linkMode == .phoneHotspot ? targetAddress : ""
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                var info: [String: Any] = [NiuOutput.diagnosticKindKey: kind.rawValue,
                                           NiuOutput.diagnosticSessionKey: session, "phoneTarget": phoneTarget]
                info["dashboardAP"] = self.dashboardAP
                info["dashboardRecovery"] = recovery
                info["recheck"] = recheck
                info["dashboardFailure"] = dashboardFailure
                if self.linkMode == .phoneHotspot && (kind == .firstFrameFailed || kind == .stoppedWithoutRecovery) {
                    info["phoneFailure"] = self.lock.withLock { self.status }
                }
                NotificationCenter.default.post(
                    name: NiuOutput.diagnosticNotification,
                    object: nil,
                    userInfo: info
                )
            }
        }

        /// FX Pro 每条 TCP 连接只发送一次相同解码配置；新连接与刷新时在锁内清空。
        private var sentConfiguration = NiuSentConfigurationTracker()
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var scene = NiuSceneBudget()
        private var sceneRejected = false
        private lazy var peak: NiuPeakController? = {
            let frame = advanced.frames.bounded
            guard frame.enabled || latency?.adaptive == true || advanced.efficientVideo else { return nil }
            return NiuPeakController(cap: adaptivePolicy.bitrate, trigger: frame.trigger,
                                     target: frame.target, retries: frame.retries)
        }()
        private lazy var sticker = NiuLocalSticker.load()
        private var stickerStart = 0.0
        private var lastSticker = -Double.infinity
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        var cluster: CarPlayClusterSession?
        private var latest: CVPixelBuffer?
        private var incomingPixelBuffer: CVPixelBuffer?
        private var ingestScheduled = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?

        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var lastReport = -Double.infinity
        private var lastReportAt = ProcessInfo.processInfo.systemUptime
        private var lastReportFrames = 0
        private var peakWriteMilliseconds = 0
        private var inputResyncCount = 0
        private var decodeFailureCount = 0
        private var lastSentHash: UInt64?
        private var lastSentAt = -Double.infinity
        private var lastSentWasKeyframe = false
        private var maxFrameBytes = 0
        private var largeFrameWarning = NiuLargeFrameWarning()
        private var framesSent = 0
        private var skippedStatic = 0
        private var bytesSent = 0
        private var status = ""
        private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])

        init(queue: DispatchQueue, localAddress: String, targetAddress: String,
             linkMode: NiuWifiLinkMode,
             independent: Bool,
             settings: NiuVideoSettings, onState: @escaping (String) -> Void,
             onLog: @escaping (String) -> Void,
             onStatus: ((NiuOutputRuntimeStatus) -> Void)?,
             requestKeyframe: @escaping () -> Void) {
            self.queue = queue
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.primaryPhoneTarget = targetAddress
            self.linkMode = linkMode
            self.independentSource = independent
            let useAP = linkMode == .instrumentWiFi && NiuDashboardAP.selected()
            self.dashboardAP = useAP
            self.dashboardSSID = useAP ? NiuWiFiJoin.name(.instrumentWiFi) : nil
            let adaptedSettings = settings.adapted(for: linkMode, dashboardAP: useAP)
            self.settings = adaptedSettings
            self.adaptivePolicy = NiuPhoneHotspotAdaptivePolicy(
                enabled: linkMode == .phoneHotspot && adaptedSettings.phoneHotspotLowBitrateAdaptive,
                userFps: adaptedSettings.effectiveFrameRate,
                userBitrate: adaptedSettings.bitrate)
            let tuning = useAP ? adaptedSettings.advanced.frames.bounded.latency : nil
            self.latency = tuning
            self.writeFeedback = tuning?.adaptive == true
                ? NiuWriteFeedback(maxFps: adaptedSettings.effectiveFrameRate, maxRate: adaptedSettings.bitrate) : nil
            var advancedOptions = adaptedSettings.advanced
            advancedOptions.frames = advancedOptions.frames.resolved(forDashboardAP: useAP)
            if advancedOptions.frames.sticker {
                advancedOptions.staticRefreshEffect = .breathe
                advancedOptions.showBreathingRing = false
            }
            self.advanced = advancedOptions
            self.adaptivePacingActive = adaptedSettings.advanced.adaptiveFragmentPacing
            self.linkWatchdogActive = adaptedSettings.advanced.linkWatchdogReconnect
            self.advanceDelayActive = adaptedSettings.advanced.activeDelayEnabled
            // CarPlay already applies its own view area in the source. Only inset raw independent frames.
            self.independentArea = independent
                ? DisplayViewArea.loadNIU(model: settings.model, resolution: settings.resolution)
                : .full
            self.geometry = NiuAspectGeometry(resolution: adaptedSettings.resolution,
                                              compensation: adaptedSettings.aspectCompensation,
                                              sourceCanvasScale: independent ? .automatic : adaptedSettings.sourceCanvasScale)
            self.onState = onState
            self.onLog = onLog
            self.onStatus = onStatus
            self.requestKeyframe = requestKeyframe
        }

        func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
            queue.async { [self] in
                bmsOverlay = image.map { CIImage(cgImage: $0) }
                bmsConfiguration = configuration
            }
        }

        private func emitRuntimeStatus() {
            guard let onStatus else { return }
            let status = lock.withLock { () -> NiuOutputRuntimeStatus in
                let linked = link != nil && !cancelled
                let heartbeatSummary: String
                if settings.periodicHeartbeat {
                    if linkMode == .phoneHotspot && settings.heartbeatTimeout.seconds > 0 {
                        heartbeatSummary = CWL("手机热点心跳（写空闲>3s / 读空闲8s）")
                    } else if settings.idleHeartbeatCompat {
                        heartbeatSummary = CWL("心跳：空闲兼容（写空闲>{1}s / 读空闲>10s）",
                            [String(Int(settings.transport.idleHeartbeatWriteInterval))])
                    } else {
                        heartbeatSummary = CWL("心跳：周期 {1}s / 超时 {2}",
                            [String(Int(settings.heartbeatInterval.seconds)),
                             String(Int(settings.heartbeatTimeout.seconds))])
                    }
                } else {
                    heartbeatSummary = CWL("心跳：总开关关闭（不发心跳；原超时 {1}）",
                                           [String(Int(settings.heartbeatTimeout.seconds))])
                }
                return NiuOutputRuntimeStatus(
                    connectedAt: linked ? connectionStartedAt : nil,
                    tcpConnected: linked,
                    firstFrameWritten: linked && firstFrameWritten,
                    lastValidResponseAt: linked ? heartbeat.lastValidResponseAt : nil,
                    heartbeatSummary: heartbeatSummary)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                onStatus(status)
            }
        }

        func start() {
            emitDiagnostic(.sessionStarted)
            // 纯日志：打印本会话实际生效（已按连接方式适配）的 transport 设置，
            // 便于实车日志核对迁移是否生效；不改变任何行为。
            onLog("小牛投屏会话设置：link=\(linkMode) strict=\(settings.strictStart) heartbeat=\(settings.periodicHeartbeat) heartbeatInterval=\(settings.heartbeatInterval.rawValue)s responseLogging=\(settings.responseLogging) format=\(settings.format) checksum=\(settings.checksum) autoRefresh=\(settings.autoRefresh.rawValue)ms")
            if let tuning = latency {
                onLog("兼容 Wi-Fi · 大帧保护 \(tuning.enabled) \(tuning.trigger)/\(tuning.target) KiB ×\(tuning.retries) · 动态码率和帧率 \(tuning.adaptive) · 合并关键帧 \(tuning.coalesce) · 优先最新 \(newestOnly) · 连接保活 \(tuning.keepAlive)")
            }
            // 缺少或非法仪表地址时直接给出可执行提示，不启动连接、不猜测设备。
            if let problem = NiuWifiLinkStartup.targetProblem(mode: linkMode, target: targetAddress) {
                report(problem)
                onLog("小牛投屏：\(problem)")
                emitDiagnostic(.firstFrameFailed)
                return
            }
            if settings.frameRate == .map {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.active else { return }
                    self.mapSpeed.start()
                }
            }
            if doubleStart {
                onLog("\(startupLabel)：时间戳倒计数分片 · CRC16 · 预握手 → 两次启动 → 确认后等待解码器就绪，独立参数包不足 30 B 时补齐")
            } else if settings.model == .fxPro2025 || settings.model == .nxPro2025 {
                let policy = NiuKeyframeSendPolicy.plan(model: settings.model,
                                                        format: settings.format,
                                                        mergeEnabled: settings.mergeKeyframeParameterSets, phoneHotspot: linkMode == .phoneHotspot, dashboardAP: dashboardAP)
                onLog(policy.mergesParameterSets
                    ? CWL("小牛投屏：FX Pro 关键帧合并发送（实验）已用于本次会话：每个 H.264 IDR 以 SPS/PPS+IDR 同一访问单元发送（仍正常分片）；写入不代表仪表已显示")
                    : policy.separateParameterSets
                        ? CWL("小牛投屏：2025 Pro 关键帧默认策略：分离 SPS/PPS 并会话内去重；写入不代表仪表已显示")
                        : CWL("小牛投屏：普通仪表分片，参数集随关键帧发送"))
            }
            report(CWL("正在连接小牛仪表…"))
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var retry = 0
                var lastProblem: String?
                var phoneConnectDeadline = phoneStartup?.discoveryDeadline
                if phoneConnectDeadline != nil { phonePeers.attempts = 4 }
                var dashboardFailures = 0
                var startFailures = NiuDashboardAP.StartFailures()
                var rejoin = false
                var requireFreshStatus = false
                while active {
                    if dashboardFailures > 0 {
                        waitRetryDelay(1.5)
                        if !recoverDashboard(attempt: dashboardFailures, requireFreshStatus: requireFreshStatus,
                                             rejoin: rejoin) {
                            // v23: 掉线后恢复失败不许直接停会话（2026-12-23 实车
                            // 1/5 后 0.1 秒自动恢复已停止）。升级为强制重加入
                            // （删旧热点配置再加入）继续下一轮，最多 5 轮。
                            guard active, framesSent > 0, dashboardFailures < 5 else { return }
                            dashboardFailures += 1
                            rejoin = true
                            requireFreshStatus = false
                            onLog("兼容 Wi-Fi：自动恢复第\(dashboardFailures - 1)轮未成，升级强制重加入继续（\(dashboardFailures)/5）")
                            continue
                        }
                        rejoin = false
                    }
                    // 每次重试都按保存的连接方式取当前地址：热点接口、仪表 Wi-Fi 或已配置网络，
                    // 蜂窝 / VPN / 回环地址永远不会被选中。
                    let local: String
                    switch resolveLocalAddress() {
                    case .address(let address):
                        local = address
                    case .failure(let message):
                        report(message)
                        if lastProblem != message { onLog("小牛投屏：\(message)"); lastProblem = message }
                        if dashboardAP && framesSent > 0 { dashboardFailures += 1; continue }
                        if linkMode == .instrumentWiFi { waitRetryDelay(1.5); continue }
                        guard let delay = nextRetryDelay(&retry) else {
                            let reason = CWL("小牛仪表重连 5 次未恢复，未确认仪表出画，请检查网络并手动重新启动投屏。")
                            report(reason)
                            onLog("小牛投屏：已停止自动重连")
                            emitDiagnostic(.stoppedWithoutRecovery)
                            return
                        }
                        onLog("小牛投屏：本机地址暂不可用，\(delay) 秒后重试")
                        waitRetryDelay(delay)
                        continue
                    }
                    guard sameSubnet(local, targetAddress) else {
                        let message = mismatchMessage(local: local)
                        report(message)
                        if lastProblem != message { onLog("小牛投屏：\(message)；仪表 \(targetAddress):\(NiuProtocol.port)"); lastProblem = message }
                        if dashboardAP && framesSent > 0 { dashboardFailures += 1; continue }
                        waitRetryDelay(2)
                        continue
                    }
                // Start the selected route before encoding so an ACK timeout never waits on the source.
                    guard active else { return }
                    guard case .address(let verified) = resolveLocalAddress(), verified == local else { continue }
                    let began = ProcessInfo.processInfo.systemUptime
                    let previousFrames = framesSent
                    var navigationRequested = false
                    do {
                        guard let socket = try openNiuSocket(local: local, deadline: &phoneConnectDeadline) else { return }
                        guard active else { socket.close(); return }
                        guard case .address(let connectedLocal) = resolveLocalAddress(), connectedLocal == local else {
                            socket.close()
                            throw NSError(domain: "NiuOutput", code: 1, userInfo: [
                                NSLocalizedDescriptionKey: CWL("TCP 连接期间本机网络已变化，请重新连接")
                            ])
                        }
                        report(CWL("TCP 已连接，等待导航启动与首帧写入…"))
                        emitDiagnostic(.tcpConnected)
                        if doubleStart {
                            try socket.write(NiuProtocol.handshake, timeout: 2)
                            onLog("\(startupLabel)：已发送预握手 05/09，1 秒后启动")
                            waitRetryDelay(NiuPhoneHotspotStartSequence.handshakeDelay)
                            guard active else { socket.close(); return }
                            try socket.write(NiuProtocol.start, timeout: 2)
                            onLog("\(startupLabel)：已发送启动包 05/07（1/2），等待有效 06/07")
                        } else if settings.strictStart {
                            try socket.write(NiuProtocol.start)
                            if settings.responseLogging {
                                onLog("小牛启动阶段：已发送启动包 05/07（严格确认，等待有效 06/07 后才放行首帧）")
                            }
                        } else {
                            // 仪表 Wi-Fi 启动保持原样：05/09 → 350 ms → 05/07。
                            try socket.write(NiuProtocol.handshake)
                            if settings.responseLogging {
                                onLog("小牛启动阶段：已发送 05/09，350 ms 后发送 05/07")
                            }
                            Thread.sleep(forTimeInterval: 0.35)
                            guard active else { socket.close(); return }
                            try socket.write(NiuProtocol.start)
                            if settings.responseLogging {
                                onLog("小牛启动阶段：已发送 05/07，准备发送画面")
                            }
                        }
                        navigationRequested = true
                        let activeLink = install(socket)
                        guard active else {
                            finishNavigation()
                            break
                        }
                        lastProblem = nil
                        lock.withLock { refreshing = false }
                        onLog("小牛投屏：已连接 \(local) → \(targetAddress):\(NiuProtocol.port)")
                        startReader(socket, generation: activeLink.generation)
                        report(settings.strictStart ? CWL("TCP 已连接，等待仪表确认导航启动…") : CWL("TCP 已连接，正在发送首帧…"))
                        guard let first = try prepareFirstPicture(on: activeLink) else {
                            finishNavigation()
                            if active { emitDiagnostic(.firstFrameFailed) }
                            return
                        }
                        try pump(activeLink, first: first)
                        break
                    } catch let phoneError as NiuPhoneHotspotConnectError {
                        finishNavigation()
                        guard active else { return }
                        let message: String
                        switch phoneError {
                        case .timeout:
                            message = NiuPhoneHotspotTcpWait.timeoutMessage
                        case .nonTransient(let underlying):
                            message = NiuPhoneHotspotTcpWait.nonTransientMessage(underlying)
                        case .cancelled:
                            return
                        case .transientLocalChanged:
                            message = CWL("个人热点接口已变化，请确认仪表连接后重试。")
                        }
                        report(message)
                        onLog("小牛手机热点启动失败（未报告出画）：\(message)")
                        emitDiagnostic(.firstFrameFailed)
                        return
                    } catch {
                        let (isRefreshing, refused) = lock.withLock { (refreshing, startGate.refusedStatus) }
                        if dashboardAP, active, !isRefreshing, refused == nil {
                            let ackTimedOut = error is DashboardAckTimeout
                            rejoin = startFailures.shouldRejoin(ackTimeout: ackTimedOut, sentVideo: framesSent > previousFrames)
                            requireFreshStatus = ackTimedOut
                            if !navigationRequested, framesSent == 0, dashboardSSID != nil,
                               let transport = error as? TailingError {
                                switch transport {
                                case .timeout, .system: requireFreshStatus = true
                                default: break
                                }
                            }
                            if navigationRequested {
                                let summary = lock.withLock { dashboardReplies.summary }
                                onLog("兼容 Wi-Fi：启动阶段 · " + summary)
                            }
                            if requireFreshStatus {
                                // The dashboard may shut down its AP on 05/08. Never send
                                // a stop for an unconfirmed start or reuse this ACK gate.
                                detachForFinish(graceful: false)?.link.close()
                                emitRuntimeStatus()
                                dashboardFailures = framesSent > previousFrames ? 1 : dashboardFailures + 1
                                onLog(ackTimedOut
                                    ? "兼容 Wi-Fi：未收到有效 06/07，先复查蓝牙服务再重连"
                                    : "兼容 Wi-Fi：连接 TCP 11119 失败，先复查蓝牙服务再重连 · " + error.localizedDescription)
                                continue
                            }
                        }
                        if dashboardAP, active, !isRefreshing, refused == nil,
                           let transportError = error as? TailingError {
                            if navigationRequested, case .timeout = transportError {
                                checkDashboardWiFiAfterTimeout(local: local)
                            }
                            // Hand off to the owning UI once. Do not race its BLE/AP
                            // recheck with the ordinary instrument TCP reconnect loop.
                            switch transportError {
                            case .closed, .timeout:
                                if framesSent == 0, dashboardSSID != nil {
                                    finishNavigation()
                                    let message = CWL("仪表首帧前连接中断：") + error.localizedDescription
                                    onLog(message)
                                    report(message)
                                    emitDiagnostic(.firstFrameFailed, dashboardFailure: message)
                                    return
                                }
                            default: break
                            }
                        }
                        if dashboardAP, active, !isRefreshing, refused == nil, framesSent > 0 {
                            // A broken video link is not a user stop. 05/08 can shut down the AP.
                            detachForFinish(graceful: false)?.link.close()
                            emitRuntimeStatus()
                            dashboardFailures = framesSent > previousFrames ? 1 : dashboardFailures + 1
                            onLog("兼容 Wi-Fi：视频连接中断，" + error.localizedDescription)
                            continue
                        }
                        if linkMode == .phoneHotspot, navigationRequested, active, !isRefreshing,
                           refused == nil, framesSent == previousFrames,
                           !lock.withLock({ startGate.acknowledged }),
                           let deadline = phoneConnectDeadline, ProcessInfo.processInfo.systemUptime + 2 < deadline {
                            if NiuPhoneHotspotTcpWait.shouldRecheckAddress(failures: phonePeers.attempts,
                                                                         remaining: deadline - ProcessInfo.processInfo.systemUptime) {
                                finishNavigation()
                                report(CWL("未收到启动确认，正在复查仪表地址…"))
                                recheckPhoneTarget(local: local, gap: 2)
                                continue
                            }
                            if phonePeers.attempts >= 4 {
                                finishNavigation()
                                report(CWL("未收到启动确认，继续核对手机热点内的仪表地址…"))
                                retryPhoneTarget(local: local, deadline: deadline, gap: 2)
                                continue
                            }
                            finishNavigation()
                            report(CWL("未收到启动确认，2 秒后重新连接仪表（{1}/4）", [String(describing: (phonePeers.attempts + 1))]))
                            let retryAt = ProcessInfo.processInfo.systemUptime + 2
                            while active && ProcessInfo.processInfo.systemUptime < retryAt {
                                Thread.sleep(forTimeInterval: 0.05)
                            }
                            continue
                        }
                        if framesSent > previousFrames {
                            phoneConnectDeadline = nil
                            primaryPhoneTarget = targetAddress
                            phonePeers = NiuPhoneHotspotPeers()
                        }
                        if (linkMode != .instrumentWiFi || refused != nil),
                           NiuOutputRetryPolicy.shouldStop(active: active, refreshing: isRefreshing,
                                                           navigationRequested: navigationRequested,
                                                           sentAnyFrame: framesSent > previousFrames,
                                                           refused: refused != nil) {
                            finishNavigation()
                            let detail = refused.map { NiuDashboardRefusal.message(status: $0) }
                                ?? error.localizedDescription
                            let reason = CWL("启动确认或首帧写入失败，已停止自动重试，未确认仪表出画：") + detail
                            report(reason)
                            onLog(reason)
                            emitDiagnostic(.firstFrameFailed)
                            return
                        }
                        // A manual deep refresh only ignores the close it caused itself.
                        // The next connection attempt is treated as a fresh attempt, so a
                        // START refusal/timeout/first-frame failure there still stops retries.
                        if isRefreshing { lock.withLock { refreshing = false } }
                        if active, !isRefreshing {
                            let message = error.localizedDescription
                            if lastProblem != message {
                                onLog("小牛投屏连接失败：\(message)")
                                lastProblem = message
                            }
                            report(CWL("小牛投屏连接失败：{1}，未确认仪表出画", [String(describing: (message))]))
                        }
                    }
                    finishNavigation()
                    if linkMode == .instrumentWiFi && active {
                        waitRetryDelay(1.5)
                        continue
                    }
                    if framesSent > previousFrames && ProcessInfo.processInfo.systemUptime - began > 15 { retry = 0 }
                    if active {
                        guard retry < 5 else {
                            report(CWL("小牛仪表重连 5 次未恢复，未确认仪表出画，请检查网络并手动重新启动投屏。"))
                            onLog("小牛投屏：已停止自动重连")
                            emitDiagnostic(.stoppedWithoutRecovery)
                            return
                        }
                        let delay = NiuMapCadence.retryDelay(attempt: retry)
                        retry = min(5, retry + 1)
                        onLog("小牛 TCP 已断开，\(delay) 秒后重新检查网络并连接")
                        let until = ProcessInfo.processInfo.systemUptime + delay
                        while active && ProcessInfo.processInfo.systemUptime < until {
                            Thread.sleep(forTimeInterval: 0.1)
                        }
                    }
                }
            }
        }

        private enum NiuPhoneHotspotConnectError: Error {
            case timeout
            case nonTransient(Error)
            case cancelled
            case transientLocalChanged
        }

        private func phoneConnectCode(_ error: Error) -> String {
            if let socketError = error as? TailingError {
                switch socketError {
                case .timeout: return CWL("CONNECT_TIMEOUT（本机等待到期）")
                case .system(_, let code): return "errno=\(code)（\(String(cString: strerror(code)))）"
                case .closed: return "SOCKET_CLOSED"
                default: break
                }
            }
            if case NiuPhoneHotspotConnectError.transientLocalChanged = error { return "LOCAL_ROUTE_CHANGED" }
            let ns = error as NSError
            return ns.domain == NSPOSIXErrorDomain ? "errno=\(ns.code)" : "code=\(ns.code)"
        }

        private func isTransientConnectError(_ error: Error) -> Bool {
            if case NiuPhoneHotspotConnectError.transientLocalChanged = error { return true }
            if let t = error as? TailingError {
                switch t {
                case .timeout: return true
                case .system(_, let code): return NiuPhoneHotspotTcpWait.isTransientErrno(code)
                case .closed, .protocolFailure, .channel: return false
                }
            }
            let ns = error as NSError
            if ns.domain == NSPOSIXErrorDomain {
                return NiuPhoneHotspotTcpWait.isTransientErrno(Int32(ns.code))
            }
            return false
        }

        private func waitOnActive(_ seconds: TimeInterval) {
            let until = ProcessInfo.processInfo.systemUptime + max(0, seconds)
            while active && ProcessInfo.processInfo.systemUptime < until {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }

        /// Phone-hotspot first TCP stage: 90 s monotonic budget, remaining-time-limited
        /// connect, 2/2/2/5 s retry gaps, transient-only retry and timely cancellation.
        private func openNiuSocket(local: String, deadline: inout TimeInterval?) throws -> TailingSocket? {
            if linkMode != .phoneHotspot {
                let socket = try TailingSocket.create()
                if latency?.keepAlive != false {
                    do { try socket.enableKeepAlive() }
                    catch { onLog("小牛 TCP 系统保活不可用，继续使用当前心跳设置") }
                }
                try socket.connect(localIP: local, remoteIP: targetAddress,
                                   port: NiuProtocol.port, timeout: 4)
                return socket
            }
            let startedAt = ProcessInfo.processInfo.systemUptime
            if deadline == nil { deadline = startedAt + NiuPhoneHotspotTcpWait.budget }
            guard let budgetDeadline = deadline else { return nil }
            let budgetStart = budgetDeadline - NiuPhoneHotspotTcpWait.budget
            var attempt = 0
            var failedAttempts = 0
            while active {
                let now = ProcessInfo.processInfo.systemUptime
                let remaining = budgetDeadline - now
                if remaining <= 0 { throw NiuPhoneHotspotConnectError.timeout }
                guard case .address(let bound) = resolveLocalAddress(), bound == local,
                      sameSubnet(local, targetAddress) else {
                    throw NiuPhoneHotspotConnectError.transientLocalChanged
                }
                attempt += 1
                phonePeers.attempts += 1
                let elapsed = now - budgetStart
                report(NiuPhoneHotspotTcpWait.status(attempt: attempt, elapsed: elapsed,
                                                     remaining: remaining, retrying: false,
                                                     gap: 0, address: targetAddress))
                onLog(NiuPhoneHotspotTcpWait.diagnostic(attempt: attempt, elapsed: elapsed,
                                                        remaining: remaining, retrying: false, gap: 0))
                let socket = try TailingSocket.create()
                let reserved: Bool = lock.withLock {
                    // Already holding lock. The active getter would acquire the same NSLock again.
                    guard !cancelled else { return false }
                    connectingSocket = socket
                    return true
                }
                guard reserved else { socket.close(); throw NiuPhoneHotspotConnectError.cancelled }
                do {
                    do { try socket.enableKeepAlive() }
                    catch { onLog("小牛 TCP 系统保活不可用，继续使用当前心跳设置") }
                    try socket.connect(localIP: local, remoteIP: targetAddress,
                                       port: NiuProtocol.port,
                                       timeout: NiuPhoneHotspotTcpWait.connectTimeout(remaining: remaining,
                                                                                     attempt: phonePeers.attempts))
                    lock.withLock { if connectingSocket === socket { connectingSocket = nil } }
                    guard active else { socket.close(); throw NiuPhoneHotspotConnectError.cancelled }
                    let localMatches: Bool
                    if case .address(let connectedLocal) = resolveLocalAddress() {
                        localMatches = connectedLocal == local
                    } else {
                        localMatches = false
                    }
                    if !localMatches {
                        socket.close()
                        throw NiuPhoneHotspotConnectError.transientLocalChanged
                    }
                    return socket
                } catch {
                    lock.withLock { if connectingSocket === socket { connectingSocket = nil } }
                    socket.close()
                    guard active else { throw NiuPhoneHotspotConnectError.cancelled }
                    let transient: Bool
                    if let connectError = error as? NiuPhoneHotspotConnectError {
                        switch connectError {
                        case .cancelled, .timeout:
                            throw connectError
                        case .nonTransient:
                            throw connectError
                        case .transientLocalChanged:
                            transient = true
                        }
                    } else {
                        transient = isTransientConnectError(error)
                    }
                    let kind = targetAddress == primaryPhoneTarget ? CWL("原地址") : CWL("候选地址")
                    onLog("小牛手机热点：TCP 11119 第 \(phonePeers.attempts) 次失败 · \(kind) · \(phoneConnectCode(error))")
                    if !transient {
                        throw NiuPhoneHotspotConnectError.nonTransient(error)
                    }
                    let after = ProcessInfo.processInfo.systemUptime
                    let left = budgetDeadline - after
                    if left <= 0 { throw NiuPhoneHotspotConnectError.timeout }
                    let gap = min(NiuPhoneHotspotTcpWait.gap(afterFailure: failedAttempts), left)
                    failedAttempts += 1
                    report(NiuPhoneHotspotTcpWait.status(attempt: attempt, elapsed: after - budgetStart,
                                                         remaining: left, retrying: true,
                                                         gap: gap, address: targetAddress))
                    onLog(NiuPhoneHotspotTcpWait.diagnostic(attempt: attempt, elapsed: after - budgetStart,
                                                            remaining: left, retrying: true, gap: gap))
                    if NiuPhoneHotspotTcpWait.shouldRecheckAddress(failures: phonePeers.attempts, remaining: left) {
                        recheckPhoneTarget(local: local, gap: gap)
                    } else if phonePeers.attempts >= 4 {
                        retryPhoneTarget(local: local, deadline: budgetDeadline, gap: gap)
                    } else {
                        waitOnActive(gap)
                    }
                }
            }
            throw NiuPhoneHotspotConnectError.cancelled
        }

        /// 按保存的连接方式取本机地址；Wi-Fi、系统暴露的热点接口之外一律不用。
        private enum LocalAddressResolution {
            case address(String)
            case failure(String)
        }

        private func manualLocalAddress() -> String? {
            let link = NiuWifiLinkSettings.load()
            guard link.networkValidationDisabled else { return nil }
            let trimmed = link.localAddressOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            return NiuIPv4.isValid(trimmed) ? trimmed : nil
        }

        private func resolveLocalAddress() -> LocalAddressResolution {
            if let manual = manualLocalAddress() { return .address(manual) }
            let candidates = ReceiverConfiguration.localIPv4Interfaces().map {
                NiuLocalLinkCandidate(interface: $0.name,
                                      address: $0.address,
                                      prefixLength: $0.prefixLength)
            }
            let mode = linkMode
            let selection = NiuLocalLinkPolicy.select(candidates, for: mode, target: targetAddress)
            if let address = selection.address {
                if ReceiverConfiguration.isBindable(address) { return .address(address) }
                return .failure(CWL("本机地址 {1} 当前不可用（网络正在切换），请稍后重试。", [address]))
            }
            // 原有仪表 Wi-Fi 模式保留旧回退：配置过且仍可用的地址。
            if mode == .instrumentWiFi, ReceiverConfiguration.isBindable(localAddress) {
                return .address(localAddress)
            }
            return .failure(selection.message)
        }

        /// 原有模式只对 192.168.x 做网段检查；其他方式已在选择本机接口时按实际前缀匹配。
        private func sameSubnet(_ local: String, _ target: String) -> Bool {
            if manualLocalAddress() != nil { return true }
            guard linkMode == .instrumentWiFi else { return true }
            let localParts = local.split(separator: ".")
            let targetParts = target.split(separator: ".")
            guard local.hasPrefix("192.168."), target.hasPrefix("192.168."),
                  localParts.count == 4, targetParts.count == 4 else { return true }
            return localParts[0] == targetParts[0] && localParts[1] == targetParts[1] && localParts[2] == targetParts[2]
        }

        // Never treat an unavailable SSID (e.g. after re-signing) as a disconnect.
        private func checkDashboardWiFiAfterTimeout(local: String) {
            NEHotspotNetwork.fetchCurrent { [weak self] network in
                guard let self, self.active else { return }
                let message: String
                if let expected = self.dashboardSSID, let actual = network?.ssid,
                   !actual.utf8.elementsEqual(expected.utf8) {
                    message = CWL("当前 Wi-Fi 与仪表预设不符")
                } else if ReceiverConfiguration.wifiIPv4Address() != local {
                    message = CWL("本机 Wi-Fi 地址已变化或不可用")
                } else if self.dashboardSSID != nil && network != nil {
                    message = CWL("仪表 Wi-Fi 和本机地址仍匹配，视频写入超时")
                } else {
                    message = CWL("本机地址未变化，无法确认 Wi-Fi 名称")
                }
                self.onLog("兼容 Wi-Fi 超时复查：" + message)
            }
        }

        private func mismatchMessage(local: String) -> String {
            switch linkMode {
            case .phoneHotspot:
                return CWL("手机热点（{1}）与仪表 {2} 不在同一网段；请确认仪表已加入手机热点。", [local, targetAddress])
            case .joinedNetwork:
                return CWL("已配置网络（{1}）与仪表 {2} 不在同一网段；请确认 iPhone 已加入该网络。", [local, targetAddress])
            case .instrumentWiFi:
                return CWL("当前 Wi-Fi（{1}）不在仪表网段，请连接小牛仪表热点或同一局域网。", [local])
            case .wifiDirectP2P:
                return NiuLocalAddressSelection.subnetMismatch(linkMode, target: targetAddress,
                                                               local: [local]).message
            }
        }

        private struct PendingNiuFrame {
            var body: H264EncodedFrame
            let isFirstFrame: Bool
        }
        /// 活跃延迟队列：只缓冲压缩后的访问单元，容量有界，满时由发送循环等待。
        private var delayQueue = NiuActiveDelayQueue<PendingNiuFrame>(
            maximumFrames: NiuActiveDelayQueue<PendingNiuFrame>.capacity(frameRate: 60))
        private var activeDelayTimeoutAllowance: TimeInterval {
            advanceDelayActive ? advanced.activeDelaySeconds : 0
        }
        private var staticRefreshState = NiuStaticRefreshState()
        private var pendingForcedRecoveryKeyframe = false
        /// 兼容会话配置了静止间隔（含等待静止期间）时抑制周期软刷新，避免 3 秒计时重置静止检测。
        private var staticRefreshConfigured: Bool {
            NiuStaticRefreshPolicy.suppressesPeriodicSoftRefresh(
                staticEnabled: advanced.staticRefreshInterval != .off, interval: advanced.staticRefreshInterval)
        }

        private let mapSpeed = NiuMapSpeed()
        private var active: Bool { lock.withLock { !cancelled } }

        /// Shared finite retry budget for address/route failures and connection failures.
        private func nextRetryDelay(_ retry: inout Int) -> TimeInterval? {
            guard retry < 5 else { return nil }
            let delay = NiuMapCadence.retryDelay(attempt: retry)
            retry = min(5, retry + 1)
            return delay
        }

        /// Sleep in short slices so a user stop cancels a pending retry promptly.
        private func waitRetryDelay(_ delay: TimeInterval) {
            let until = ProcessInfo.processInfo.systemUptime + delay
            while active && ProcessInfo.processInfo.systemUptime < until {
                Thread.sleep(forTimeInterval: 0.1)
            }
        }

        // Runs only on the output worker. The receiver and its local CarPlay
        // session continue to run while the main actor checks BLE and Wi-Fi.
        private func recoverDashboard(attempt: Int, requireFreshStatus: Bool, rejoin: Bool) -> Bool {
            if attempt <= 5 {
                let request = NiuDashboardRecoveryRequest(previousTarget: targetAddress, requireFreshStatus: requireFreshStatus, rejoin: rejoin)
                report(CWL("正在复查仪表热点并恢复投屏…"))
                onLog("兼容 Wi-Fi：保留本机会话，复查仪表连接（\(attempt)/5）")
                emitDiagnostic(.dashboardRecovery, recovery: request)
                let deadline = ProcessInfo.processInfo.systemUptime + 75
                while active && request.result == nil && ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.1)
                }
                request.finish(.stop)
                guard active else { return false }
                if case .retry(let server)? = request.result {
                    targetAddress = server
                    return true
                }
            }
            report(CWL("未能恢复仪表连接，请检查仪表 Wi-Fi 和蓝牙预设后重新投屏。"))
            if requireFreshStatus && framesSent == 0 {
                let message = CWL("仪表投屏服务未确认启动。请检查仪表热点、蓝牙和本地网络权限后重试。")
                onLog(message)
                emitDiagnostic(.stoppedWithoutRecovery, dashboardFailure: message)
            } else {
                onLog("兼容 Wi-Fi：自动恢复已停止，保留本机会话")
                emitDiagnostic(.stoppedWithoutRecovery)
            }
            return false
        }

        private func install(_ socket: TailingSocket) -> NiuOutboundLink {
            let now = ProcessInfo.processInfo.systemUptime
            let installed = lock.withLock { () -> NiuOutboundLink in
                socketGeneration &+= 1
                let installed = NiuOutboundLink(socket: socket, generation: socketGeneration)
                link = installed
                closedGeneration = -1
                readerFailure = nil
                connectionStartedAt = now
                let settings = self.settings
                startGate.begin(at: now, enabled: settings.strictStart)
                phoneStart = doubleStart ? NiuPhoneHotspotStartSequence(firstStartAt: now) : nil
                heartbeat = NiuHeartbeatState(isEnabled: settings.periodicHeartbeat,
                                              interval: settings.heartbeatInterval.seconds,
                                              timeout: linkMode == .phoneHotspot && settings.heartbeatTimeout.seconds > 0 ? 8 : settings.heartbeatTimeout.seconds,
                                              idleHeartbeatCompat: settings.idleHeartbeatCompat,
                                              idleWriteInterval: settings.transport.idleHeartbeatWriteInterval,
                                              idleReadTimeout: NiuHeartbeatState.idleReadTimeout,
                                              idleReadUsesConfiguredTimeout: settings.transport.phoneHotspotIdleHeartbeat)
                if linkMode != .wifiDirectP2P { heartbeat.restart(at: now) }
                telemetry.reset()
                responseLog = NiuResponseLogTracker()
                dashboardReplies = NiuDashboardAP.StartupReplies()
                didLogRuntimeHeartbeat = false
                firstFrameWritten = false
                watchdog.reset()
                return installed
            }
            emitRuntimeStatus()
            return installed
        }

        /// 仅当前连接的成功写入（视频/控制/心跳）可以推迟空闲兼容心跳；
        /// 旧连接或已停止会话的写入不更新时间。
        private func recordSuccessfulWrite(generation: Int, at now: TimeInterval, videoFrame: Bool) {
            lock.withLock {
                guard generation == socketGeneration, !cancelled else { return }
                heartbeat.recordSuccessfulWrite(at: now)
                if videoFrame { watchdog.successfulVideoWrite(at: now) }
            }
        }

        private func noteSourceFrame(at now: TimeInterval) {
            lock.withLock {
                guard !cancelled, socketGeneration != 0 else { return }
                watchdog.sourceArrived(at: now)
            }
        }

        private func markClosed(_ generation: Int, at now: TimeInterval) {
            var diagnostic: String?
            lock.withLock {
                guard generation == socketGeneration else { return }
                let wasLive = !cancelled && link != nil
                closedGeneration = generation
                if wasLive, linkMode == .phoneHotspot {
                    telemetry.noteDisconnect(at: now)
                    diagnostic = telemetry.diagnostic(.disconnected, at: now)
                }
            }
            if let diagnostic { onLog(diagnostic) }
        }

        private func isClosed(_ generation: Int) -> Bool {
            lock.withLock { closedGeneration == generation }
        }

        /// 必须在 Session 锁内调用：摘除当前连接并禁止新写；仅手机热点且 reader 仍存活时
        /// 登记 draining 状态，让原 socket 的唯一读取线程在等待旧帧写完期间保持存活。
        private func detachLinkLocked(graceful: Bool)
            -> (link: NiuOutboundLink, canSend: Bool, expectsConfirmation: Bool)? {
            guard let current = link else { return nil }
            current.beginClosing()
            startGate.cancel()
            link = nil
            let canSend = closedGeneration != socketGeneration
            let readerAlive = readerGeneration == current.generation
            let expectsConfirmation = graceful &&
                NiuStopWaitState.shouldConfirmGracefully(
                    linkMode: linkMode, canSend: canSend, readerAlive: readerAlive)
            if expectsConfirmation {
                pendingStops[current.generation] = NiuStopWaitState(
                    generation: current.generation)
            }
            socketGeneration &+= 1
            return (current, canSend, expectsConfirmation)
        }

        private func detachForFinish(graceful: Bool)
            -> (link: NiuOutboundLink, canSend: Bool, expectsConfirmation: Bool)? {
            lock.withLock { detachLinkLocked(graceful: graceful) }
        }

        private func armPendingStop(generation: Int) -> Bool {
            lock.withLock {
                guard var pending = pendingStops[generation] else { return false }
                let armed = pending.arm(generation: generation,
                                        at: ProcessInfo.processInfo.systemUptime)
                pendingStops[generation] = pending
                return armed
            }
        }

        private func clearPendingStop(_ generation: Int) {
            lock.withLock { _ = pendingStops.removeValue(forKey: generation) }
        }

        private func takePendingStopOutcome(_ generation: Int) -> NiuStopWaitState.Result? {
            lock.withLock { pendingStops.removeValue(forKey: generation)?.result }
        }

        private func failPendingStop(generation: Int, at now: TimeInterval) -> Bool {
            lock.withLock {
                guard var pending = pendingStops[generation] else { return false }
                pending.noteDisconnect(generation: generation, at: now)
                pendingStops[generation] = pending
                return true
            }
        }

        private func recordReaderFailure(_ category: NiuResponseLogCategory, generation: Int, bytes: Int) {
            guard dashboardAP || settings.responseLogging else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let line = lock.withLock { () -> String? in
                guard generation == socketGeneration, !cancelled else { return nil }
                if dashboardAP && !startGate.acknowledged { dashboardReplies.recordPartial(bytes) }
                return settings.responseLogging ? responseLog.record(category, at: now) : nil
            }
            if let line { onLog(line) }
        }

        private func startReader(_ socket: TailingSocket, generation: Int) {
            // Even in compatibility mode an explicit, validated refusal ends this attempt.
            DispatchQueue.global(qos: .utility).async { [self] in
                let started = lock.withLock { () -> Bool in
                    guard !cancelled, socketGeneration == generation,
                          closedGeneration != generation, link != nil else { return false }
                    readerGeneration = generation
                    return true
                }
                guard started else { return }
                defer {
                    lock.withLock { if readerGeneration == generation { readerGeneration = nil } }
                }
                // 仅当前连接代次仍有效，或该代次处于 draining/armed 停止等待时继续读取；
                // 锁只用于判断，不能在持锁期间读取 socket。
                while lock.withLock({ () -> Bool in
                    if let pending = pendingStops[generation] { return pending.isPending }
                    return !cancelled && socketGeneration == generation &&
                        closedGeneration != generation && link != nil
                }) {
                    var frameBytes = 0
                    var failureCategory: NiuResponseLogCategory?
                    do {
                        let header = try socket.readExactly(4, timeout: nil, waitForFirstByte: true,
                                                             progress: { frameBytes = $0 })
                        guard header[0] == 0x5A, header[1] == 0xA5 else {
                            failureCategory = .lengthMismatch
                            throw TailingError.protocolFailure(CWL("小牛回包帧头错误"))
                        }
                        let length = Int(header[2]) << 8 | Int(header[3])
                        guard length <= 4096 else {
                            failureCategory = .lengthMismatch
                            throw TailingError.protocolFailure(CWL("小牛回包长度异常"))
                        }
                        let body = length > 0 ? try socket.readExactly(length, timeout: 5,
                            progress: { frameBytes = 4 + $0 }) : Data()
                        var frame = Data(capacity: 4 + length)
                        frame.append(header)
                        frame.append(body)
                        handleResponse(frame, generation: generation)
                    } catch TailingError.protocolFailure(let message) {
                        let now = ProcessInfo.processInfo.systemUptime
                        if failPendingStop(generation: generation, at: now) { return }
                        recordReaderFailure(failureCategory ?? .lengthMismatch, generation: generation, bytes: frameBytes)
                        // A malformed response does not imply that the write side is closed.
                        let diagnostic = lock.withLock { () -> String? in
                            guard generation == socketGeneration, !cancelled else { return nil }
                            readerFailure = message
                            guard linkMode == .phoneHotspot else { return nil }
                            return telemetry.diagnostic(.readerFailure, at: now)
                        }
                        if let diagnostic { onLog(diagnostic) }
                        return
                    } catch TailingError.timeout(let operation) {
                        let now = ProcessInfo.processInfo.systemUptime
                        if failPendingStop(generation: generation, at: now) { return }
                        recordReaderFailure(
                            NiuResponseFrameLogClassifier.classifyReadFailure(bytesReceived: frameBytes),
                            generation: generation, bytes: frameBytes)
                        let diagnostic = lock.withLock { () -> String? in
                            guard generation == socketGeneration, !cancelled else { return nil }
                            readerFailure = operation
                            guard linkMode == .phoneHotspot else { return nil }
                            return telemetry.diagnostic(.readerFailure, at: now)
                        }
                        if let diagnostic { onLog(diagnostic) }
                        return
                    } catch {
                        // EOF/错误意味着当前 socket 已永久关闭；停止等待中的旧代次只结束自身的确认等待。
                        let now = ProcessInfo.processInfo.systemUptime
                        if failPendingStop(generation: generation, at: now) { return }
                        if frameBytes > 0 {
                            recordReaderFailure(.incompleteFrame(receivedBytes: frameBytes),
                                                generation: generation, bytes: frameBytes)
                        }
                        markClosed(generation, at: now)
                        return
                    }
                }
            }
        }

        /// 解析一帧仪表回包并按连接代次更新状态；旧连接的迟到回包不会影响新连接。
        private var startAckWindow: TimeInterval {
            doubleStart ? NiuPhoneHotspotStartSequence.ackTimeout : NiuResponseFrameDecoder.acknowledgementDeadline
        }

        private func handleResponse(_ frame: Data, generation: Int) {
            let kind = NiuResponseFrameDecoder.decode(frame, phoneHotspot: linkMode == .phoneHotspot)
            let category = NiuResponseFrameLogClassifier.classify(kind, frame: frame)
            let now = ProcessInfo.processInfo.systemUptime
            var logLine: String?
            var validResponseRecorded = false
            var handledByPendingStop = false
            lock.withLock {
                if var pending = pendingStops[generation] {
                    // 结束等待只接受该代次自己的严格 06/08；心跳、06/07、畸形帧不改变状态。
                    pending.record(kind, generation: generation, at: now)
                    pendingStops[generation] = pending
                    handledByPendingStop = true
                    return
                }
                guard generation == socketGeneration, !cancelled else { return }
                if dashboardAP && !startGate.acknowledged {
                    dashboardReplies.record(frame, category: category)
                }
                watchdog.responseReceived(at: now)
                if linkMode == .phoneHotspot {
                    telemetry.record(kind, at: now)
                }
                startGate.record(kind, at: now,
                                 deadline: linkMode == .instrumentWiFi && !settings.strictStart ? .infinity
                                     : startAckWindow,
                                 honorRepeatRefusal: phoneStart != nil && !firstFrameWritten)
                if kind.isStartAcknowledged && startGate.acknowledged {
                    phoneStart?.confirm(at: now)
                }
                if startGate.refusedStatus != nil {
                    // Explicit valid refusal: immediately forbid further frame/heartbeat writes.
                    link?.beginClosing()
                }
                if kind.isLiveResponse && (linkMode != .phoneHotspot || kind.isHeartbeat ||
                    (kind.isStartAcknowledged && heartbeat.lastValidResponseAt == nil)) {
                    heartbeat.recordValidResponse(at: now)
                    validResponseRecorded = true
                }
                if settings.responseLogging {
                    // 这是从连接建立到收到回包的时间，不是请求往返延迟；元数据已脱敏。
                    let elapsed = Int(max(0, now - connectionStartedAt) * 1000)
                    let detail = NiuResponseFrameDecoder.metadata(frame)
                        .map { CWL("{1} · 连接后 {2} ms", [String(describing: ($0.summary)), String(describing: (elapsed))]) }
                    logLine = responseLog.record(category, detail: detail, at: now)
                }
            }
            if handledByPendingStop { return }
            if dashboardAP && validResponseRecorded && kind.isHeartbeat {
                onLog("兼容 Wi-Fi：收到仪表心跳 06/09")
            }
            if let logLine { onLog(logLine) }
            if validResponseRecorded { emitRuntimeStatus() }
        }

        /// 每个 pump 周期最前面调用：严格 ACK 门禁、心跳发送、心跳超时。
        /// 心跳只在两帧之间（含空闲/暂停）发送，不会插进一次整帧写入中间。
        /// 返回 false 表示严格模式还在等 06/07，视频必须继续阻塞。
        private func serviceTransport(_ link: NiuOutboundLink, at now: TimeInterval) throws -> Bool {
            let generation = link.generation
            var allowed = true
            var sendBeat = false
            var repeatStart = false
            var failure: String?
            var closeConnection = false
            var dashboardAckTimeout = false
            var strictPending = false
            var timeoutDescription: String?
            var telemetryDiagnostic: String?
            var logFirstRuntimeBeat = false
            lock.withLock {
                guard generation == socketGeneration else {
                    // 旧连接代次的 pump 不能再发视频或心跳。
                    closeConnection = true
                    allowed = false
                    return
                }
                if let readerFailure, startGate.refusedStatus == nil {
                    failure = readerFailure
                    allowed = false
                    return
                }
                let settings = self.settings
                if settings.strictStart || startGate.refusedStatus != nil {
                    let outcome = startGate.outcome(at: now, deadline: startAckWindow)
                    switch outcome {
                    case .refused(let status):
                        failure = NiuDashboardRefusal.message(status: status)
                    case .timedOut:
                        dashboardAckTimeout = dashboardAP
                        failure = CWL("仪表未在 {1} 秒内确认导航启动",
                                      [String(Int(startAckWindow))])
                        timeoutDescription = CWL("启动等待超时（严格确认未收到有效 06/07）")
                        if linkMode == .phoneHotspot {
                            telemetryDiagnostic = telemetry.diagnostic(
                                .timeout(seconds: startAckWindow), at: now)
                        }
                    case .cancelled:
                        // 深度刷新/停止主动取消：走 closed 路径，由现有重连逻辑处理。
                        closeConnection = true
                    case .inactive, .waiting, .acknowledged:
                        break
                    }
                    // 严格确认未完成时完全不评估心跳，避免覆盖 ACK 超时/拒绝原因。
                    strictPending = outcome == .waiting || outcome == .inactive
                    allowed = !strictPending && startGate.allowsVideo(at: now, deadline: startAckWindow)
                }
                if phoneStart != nil, !firstFrameWritten, failure == nil, !closeConnection {
                    repeatStart = phoneStart?.takeSecondStart(at: now) == true
                    if phoneStart?.allowsVideo(at: now) != true {
                        allowed = false
                        strictPending = true
                    }
                }
                if !strictPending, failure == nil, heartbeat.isTimedOut(at: now) {
                    let timeoutSeconds = settings.periodicHeartbeat && settings.idleHeartbeatCompat &&
                        !settings.transport.phoneHotspotIdleHeartbeat
                        ? NiuHeartbeatState.idleReadTimeout : (linkMode == .phoneHotspot ? 8 : settings.heartbeatTimeout.seconds)
                    failure = CWL("仪表心跳超时（{1} 秒未收到有效回包）",
                                  [String(Int(timeoutSeconds))])
                    timeoutDescription = CWL("{1} 秒未收到有效回包", [String(Int(timeoutSeconds))])
                    if linkMode == .phoneHotspot {
                        telemetryDiagnostic = telemetry.diagnostic(
                            .timeout(seconds: timeoutSeconds), at: now)
                    }
                }
                if !strictPending, allowed, heartbeat.takeBeatIfDue(at: now) {
                    sendBeat = true
                    if settings.responseLogging, !didLogRuntimeHeartbeat {
                        didLogRuntimeHeartbeat = true
                        logFirstRuntimeBeat = true
                    }
                }
            }
            if closeConnection { throw TailingError.closed }
            if let failure {
                if let timeoutDescription, settings.responseLogging {
                    let summary = lock.withLock { responseLog.flush(at: now) }
                    let suffix = summary.map { " · \($0)" } ?? ""
                    onLog("小牛超时阶段：\(timeoutDescription) · \(failure)\(suffix)")
                }
                if let telemetryDiagnostic { onLog(telemetryDiagnostic) }
                if dashboardAckTimeout { throw DashboardAckTimeout(message: failure) }
                throw TailingError.protocolFailure(failure)
            }
            if repeatStart {
                try link.writeControl(NiuProtocol.start, timeout: 2)
                recordSuccessfulWrite(generation: generation, at: ProcessInfo.processInfo.systemUptime, videoFrame: false)
                onLog("\(startupLabel)：已发送启动包 05/07（2/2），确认后预留 1.24 秒再发送画面")
                return false
            }
            if sendBeat {
                try link.writeControl(NiuProtocol.handshake, timeout: 2)
                recordSuccessfulWrite(generation: generation, at: ProcessInfo.processInfo.systemUptime, videoFrame: false)
                if dashboardAP {
                    onLog("兼容 Wi-Fi：周期心跳 05/09 已写入（3 秒）")
                } else if logFirstRuntimeBeat {
                    onLog("小牛投屏：已发送周期心跳 05/09")
                }
            }
            return allowed
        }

        /// Wi-Fi的链路看门狗：只读查询内核发送队列，
        /// 不写入、不插入整帧；停止/拒绝/换会话自动失效，关闭后不评估。
        private func serviceCompatibilityWatchdog(_ link: NiuOutboundLink, at now: TimeInterval,
                                                  timeoutAllowance: TimeInterval) throws {
            guard linkWatchdogActive else { return }
            let generation = link.generation
            var pendingBytes: Int?
            var unavailable = false
            if now - lastBacklogProbe >= 0.2 {
                lastBacklogProbe = now
                do {
                    pendingBytes = try link.socket.pendingOutputBytes()
                } catch {
                    unavailable = true
                }
            }
            let trigger = lock.withLock { () -> NiuCompatibilityWatchdog.Trigger? in
                let current = !cancelled && generation == socketGeneration &&
                    self.link != nil && closedGeneration != generation
                let refused = startGate.refusedStatus != nil
                if unavailable { watchdog.clearBacklog() }
                return watchdog.evaluate(at: now, sessionCurrent: current, refused: refused,
                                         pendingOutputBytes: pendingBytes,
                                         timeoutAllowance: timeoutAllowance,
                                         checkResponseIdle: linkMode != .wifiDirectP2P)
            }
            guard let trigger else { return }
            switch trigger {
            case .noResponse:
                onLog("小牛投屏：Wi-Fi 20 秒未收到仪表数据，准备安全重连")
            case .sourceWriteStall:
                onLog("小牛投屏：Wi-Fi近 2 秒有新画面源但超过 4 秒未成功写入，准备安全重连")
            case .outputBacklog(let bytes):
                onLog("小牛投屏：Wi-Fi TCP 积压 \(bytes / 1024) KiB，持续超过 96 KiB 且超过 3 秒无视频写入或队列消退，准备安全重连")
            }
            report(CWL("Wi-Fi链路卡顿，正在重连仪表…"))
            throw TailingError.timeout(CWL("Wi-Fi链路重连"))
        }

        private func finishNavigation(asynchronously: Bool = false) {
            guard let current = detachForFinish(graceful: false) else { return }
            emitRuntimeStatus()
            dispatchFinish(current, asynchronously: asynchronously)
        }

        private func dispatchFinish(_ detached: (link: NiuOutboundLink, canSend: Bool, expectsConfirmation: Bool),
                                    asynchronously: Bool) {
            let link = detached.link
            let canSend = detached.canSend
            let expectsConfirmation = detached.expectsConfirmation
            let finish: @Sendable () -> Void = { [self] in
                finishLink(link, canSend: canSend, expectsConfirmation: expectsConfirmation)
            }
            if asynchronously { DispatchQueue.global(qos: .userInitiated).async(execute: finish) }
            else { finish() }
        }

        /// 结束当前连接：05/08 最多写一次；仅手机热点在 reader 存活时后台有限等待有效 06/08，
        /// 且必须等 STOP 真正写出（arm）后才开始计时/补心跳；其他模式保持原来的快速关闭。
        private func finishLink(_ link: NiuOutboundLink, canSend: Bool, expectsConfirmation: Bool) {
            let generation = link.generation
            let prepareStop: (() -> Bool)? = expectsConfirmation
                ? { [self] in armPendingStop(generation: generation) }
                : nil
            let outcome = link.writeStopOnce(canSend: canSend, onLog: onLog,
                                             prepareStop: prepareStop)
            guard outcome == .sent else {
                let pendingResult = takePendingStopOutcome(generation)
                if outcome == .abortedBeforeSend {
                    if pendingResult == .disconnected {
                        onLog("小牛投屏：等待结束确认时连接断开，仪表恢复状态未知")
                    } else {
                        onLog("小牛投屏：结束通知未发送，仪表恢复状态未知")
                    }
                }
                link.close()
                return
            }
            guard expectsConfirmation else {
                clearPendingStop(generation)
                onLog("小牛投屏：结束通知已写出，未确认仪表画面")
                link.close()
                return
            }
            var finalState: NiuStopWaitState?
            while true {
                let now = ProcessInfo.processInfo.systemUptime
                var sendHeartbeat = false
                let outcome: NiuStopWaitState? = lock.withLock {
                    guard var state = pendingStops[generation] else { return nil }
                    state.evaluate(at: now)
                    if state.isArmed, state.takeHeartbeatIfDue(at: now) {
                        sendHeartbeat = true
                    }
                    if !state.isPending {
                        pendingStops.removeValue(forKey: generation)
                        return state
                    }
                    pendingStops[generation] = state
                    return state
                }
                guard let state = outcome else { break }
                if !state.isPending {
                    finalState = state
                    break
                }
                if sendHeartbeat {
                    do {
                        try link.writeStopHeartbeat(timeout: 2)
                    } catch {
                        let failedAt = ProcessInfo.processInfo.systemUptime
                        lock.withLock {
                            guard var pending = pendingStops[generation] else { return }
                            pending.noteWriteFailed(generation: generation, at: failedAt)
                            pendingStops[generation] = pending
                        }
                    }
                    continue
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            clearPendingStop(generation)
            let result: NiuStopWaitState.Result = finalState?.result ?? .disconnected
            switch result {
            case .confirmed:
                onLog("小牛投屏：结束确认已收到（有效 06/08 状态 0），未确认仪表画面已恢复")
                if let state = finalState {
                    let linger = state.lingerRemaining(at: ProcessInfo.processInfo.systemUptime)
                    if linger > 0 { Thread.sleep(forTimeInterval: linger) }
                }
            case .refused(let status):
                onLog("小牛投屏：仪表拒绝结束通知（06/08 状态 \(status)），仪表恢复状态未知")
            case .timedOut:
                let seconds = Int(NiuStopWaitState.waitTimeout)
                onLog("小牛投屏：结束通知已写出，但 \(seconds) 秒内未收到有效 06/08 确认，仪表恢复状态未知")
            case .disconnected:
                onLog("小牛投屏：等待结束确认时连接断开，仪表恢复状态未知")
            case .writeFailed:
                onLog("小牛投屏：等待结束确认时心跳写入失败，仪表恢复状态未知")
            case .pending:
                onLog("小牛投屏：结束确认状态未知")
            }
            link.close()
        }

        private func prepareFirstPicture(on link: NiuOutboundLink) throws -> H264EncodedFrame? {
            report(CWL("正在准备小牛投屏首帧…"))
            let startedAt = ProcessInfo.processInfo.systemUptime
            queue.sync { [self] in
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentAt = -.infinity
                lastSentWasKeyframe = false
                scene = NiuSceneBudget()
                _ = peak?.setSceneLimit(.max, apply: { _ in true })
                staticRefreshState.reset()
                pendingForcedRecoveryKeyframe = false
                previousSample = nil
                lock.withLock { skippedStatic = 0; motionActive = false }
            }
            var waitingReported = false
            while NiuFirstPicturePolicy.isWaiting(active: active,
                                                  now: ProcessInfo.processInfo.systemUptime,
                                                  startedAt: startedAt,
                                                  independentSource: independentSource) {
                if isClosed(link.generation) { throw TailingError.closed }
                guard try serviceTransport(link, at: ProcessInfo.processInfo.systemUptime) else {
                    Thread.sleep(forTimeInterval: 0.02)
                    continue
                }
                let first: H264EncodedFrame? = queue.sync { [self] in
                    guard active, !waitingForIDR, latest != nil,
                          let frame = encode(at: ProcessInfo.processInfo.systemUptime),
                          NiuFirstPicturePolicy.isUsableFirstFrame(
                              isKeyframe: frame.isKeyframe,
                              containsIDR: H264AnnexB.containsNAL(type: 5, in: frame.data)) else { return nil }
                    return frame
                }
                if let first { return first }
                if independentSource {
                    if !waitingReported {
                        waitingReported = true
                        report(CWL("TCP 已连接，等待独立来源首帧（地图/仪表）…"))
                    }
                } else {
                    requestKeyframeThrottled()
                }
                Thread.sleep(forTimeInterval: 0.08)
            }
            if active && !independentSource {
                let reason = NiuFirstPicturePolicy.carPlayTimeoutMessage
                report(reason)
                onLog(reason)
            }
            return nil
        }

        private func pump(_ link: NiuOutboundLink, first: H264EncodedFrame) throws {
            let generation = link.generation
            // 每条新 TCP 连接必须重新发送 SPS/PPS，不能沿用旧连接的配置去重状态。
            lock.withLock { sentConfiguration.reset() }
            lastBacklogProbe = -.infinity
            let keyframePolicy = NiuKeyframeSendPolicy.plan(model: settings.model,
                                                             format: settings.format,
                                                             mergeEnabled: settings.mergeKeyframeParameterSets, phoneHotspot: linkMode == .phoneHotspot, dashboardAP: dashboardAP)
            var pending: H264EncodedFrame? = first
            var firstFrameQueued = false
            var next = ProcessInfo.processInfo.systemUptime
            let automatic = settings.frameRate == .automatic
            let delayEnabled = advanceDelayActive
            let deliveryDelay = delayEnabled ? advanced.activeDelaySeconds : 0
            // 断连/切换/停止时清空延迟队列与动效状态，绝不把旧帧送入新连接。
            delayQueue.clear()
            defer {
                delayQueue.clear()
                // 与接收源图、编码共用串行队列，断线时不与下一张图竞争。
                queue.sync {
                    staticRefreshState.reset()
                    previousSample = nil
                    lock.withLock { motionActive = false }
                }
            }
            pumpLoop: while active {
                if isClosed(generation) { throw TailingError.closed }
                let now = ProcessInfo.processInfo.systemUptime
                // 先服务严格 ACK/心跳，再做暂停和无画面提前返回：
                // 超时检测即使没有视频帧也必须继续运行。
                guard try serviceTransport(link, at: now) else {
                    Thread.sleep(forTimeInterval: 0.02)
                    continue
                }
                try serviceCompatibilityWatchdog(link, at: now, timeoutAllowance: activeDelayTimeoutAllowance)
                let pausedUntil = lock.withLock { self.pausedUntil }
                if now < pausedUntil {
                    Thread.sleep(forTimeInterval: min(pausedUntil - now, 0.02))
                    continue
                }
                if delayEnabled, let firstPending = pending, !firstFrameQueued {
                    if delayQueue.enqueue(PendingNiuFrame(body: firstPending, isFirstFrame: true),
                                          bytes: firstPending.data.count, now: now,
                                          delay: deliveryDelay) {
                        firstFrameQueued = true
                        pending = nil
                    }
                }
                // 主动延迟开启时暂停周期/大变化刷新与静止动效；
                // 静止动效开启时（含等待达到静止秒数期间）抑制周期软刷新，防止 3 秒计时打断静止检测。
                // 手动刷新（外部 requestSoftRefresh）和断开/切换清理仍按原逻辑执行。
                if !delayEnabled {
                    let autoDue = NiuAutoRefreshSchedule.isDue(rawMilliseconds: settings.autoRefresh.rawValue,
                                                                elapsed: now - lastAutoRefresh)
                    if NiuStaticRefreshPolicy.allowsPeriodicSoftRefresh(
                        staticEnabled: advanced.staticRefreshInterval != .off,
                        interval: advanced.staticRefreshInterval,
                        activeDelayEnabled: delayEnabled, due: autoDue) {
                        lastAutoRefresh = now
                        // 自动计时刷新不主动停顿；手动刷新仍按原有 pause 行为。
                        if requestAutomaticRefresh(at: now, pause: 0) { continue }
                    }
                    if settings.refreshAfterMotion {
                        let (active, lastAt) = lock.withLock { (motionActive, lastMotionAt) }
                        if active, now - lastAt >= 0.3, now - lastMotionRefreshAt >= 0.8 {
                            lock.withLock { motionActive = false }
                            lastMotionRefreshAt = now
                            if requestAutomaticRefresh(at: now, pause: 0.15) { continue }
                        }
                    }
                }
                if delayEnabled {
                    // 先发送已到期的队首压缩帧；严格 FIFO，后续帧不能越过队首。
                    if let delayed = delayQueue.dequeueReady(at: now) {
                        do {
                            _ = try writeEncodedFrame(delayed.body, isFirstFrame: delayed.isFirstFrame,
                                                      link: link, keyframePolicy: keyframePolicy)
                        } catch {
                            delayQueue.clear()
                            throw error
                        }
                        if now - lastReport >= 5 {
                            reportProgress(at: now, automatic: automatic,
                                           target: queue.sync { scheduledFrameRate(at: now) })
                        }
                        continue pumpLoop
                    }
                    if delayQueue.isFull {
                        let until = min(now + 0.02, delayQueue.nextDueAt ?? now + 0.02)
                        Thread.sleep(forTimeInterval: max(0.004, until - now))
                        continue pumpLoop
                    }
                    if now < next {
                        let headDue = delayQueue.nextDueAt ?? now + 0.02
                        let until = min(min(next, headDue), now + 0.02)
                        Thread.sleep(forTimeInterval: max(0.004, until - now))
                        continue pumpLoop
                    }
                } else if now < next {
                    Thread.sleep(forTimeInterval: min(next - now, 0.02))
                    continue
                }
                if settings.frameRate == .map {
                    next = now + (adaptivePolicy.enabled
                        ? max(mapSpeed.interval(), 1.0 / Double(max(1, adaptivePolicy.targetFps)))
                        : mapSpeed.interval())
                } else if !automatic {
                    if adaptivePolicy.enabled {
                        let target = adaptivePolicy.effectiveFps(base: settings.frameRate.rawValue)
                        next = now + 1.0 / Double(max(1, target))
                    } else {
                        // 固定档保持原有累计节拍，行为与之前完全一致。
                        next += 1.0 / Double(settings.frameRate.rawValue)
                        if next < now { next = now }
                    }
                }
                guard queue.sync(execute: { latest != nil }) else {
                    Thread.sleep(forTimeInterval: 0.02)
                    continue
                }
                // 同一次编码队列访问同时取回本帧和动态目标，状态/日志复用，避免多次 queue.sync。
                let (frame, target, sceneLimit) = queue.sync { () -> (H264EncodedFrame?, Int, Int) in
                    autoreleasepool {
                        let frame = pending ?? encode(at: now, pausedByDelay: delayEnabled)
                        return (frame, scheduledFrameRate(at: now), scene.frameLimit)
                    }
                }
                if let frame {
                    if delayEnabled {
                        let item = PendingNiuFrame(body: frame, isFirstFrame: pending != nil)
                        var queued = delayQueue.enqueue(item, bytes: frame.data.count, now: now,
                                                        delay: deliveryDelay)
                        while !queued && active {
                            // 队列满时只阻塞本发送线程的短睡眠；不阻塞源/停止线程，
                            // 不丢压缩帧，保持参考帧依赖，到期后立即按序发送。
                            Thread.sleep(forTimeInterval: 0.01)
                            queued = delayQueue.enqueue(item, bytes: frame.data.count,
                                                        now: ProcessInfo.processInfo.systemUptime,
                                                        delay: deliveryDelay)
                        }
                        pending = nil
                    } else {
                        let isFirst = pending != nil
                        let sent = try writeEncodedFrame(frame, isFirstFrame: isFirst,
                                                         link: link, keyframePolicy: keyframePolicy)
                        if isFirst, sent { pending = nil }
                    }
                }
                let updated = ProcessInfo.processInfo.systemUptime
                if adaptivePolicy.enabled {
                    let base: Int
                    if settings.frameRate == .map {
                        base = 60
                    } else if automatic {
                        base = target
                    } else {
                        base = settings.frameRate.rawValue
                    }
                    let effective = adaptivePolicy.effectiveFps(base: base)
                    let interval: TimeInterval
                    if settings.frameRate == .map {
                        interval = max(mapSpeed.interval(), 1.0 / Double(max(1, adaptivePolicy.targetFps)))
                    } else {
                        interval = 1.0 / Double(max(1, effective))
                    }
                    next = max(updated, now + interval)
                } else if automatic {
                    // 以本周期起点 now 计节拍，同时容纳编码与写 socket 的实际耗时；
                    // 若本周期已超时则从 updated 继续，不累积过期节拍或突发。
                    next = max(updated, now + 1.0 / Double(target))
                }
                if sceneLimit != .max {
                    next = max(next, now + 1.0 / Double(sceneLimit))
                }
                if let feedback = writeFeedback, feedback.level > 0 {
                    next = max(next, now + 1.0 / Double(feedback.fps))
                }
                if newestOnly && !automatic && settings.frameRate != .map {
                    // Skip missed ticks instead of submitting a burst after a blocked write.
                    next = max(next, now + 1.0 / Double(max(1, settings.frameRate.rawValue)))
                }
                if now - lastReport >= 5 {
                    reportProgress(at: now, automatic: automatic,
                                   target: adaptivePolicy.enabled
                                     ? adaptivePolicy.effectiveFps(base: automatic ? target : settings.frameRate.rawValue)
                                     : min(target, writeFeedback?.fps ?? target))
                }
            }
            delayQueue.clear()
        }

        @discardableResult
        private func writeEncodedFrame(_ frame: H264EncodedFrame, isFirstFrame: Bool,
                                       link: NiuOutboundLink,
                                       keyframePolicy: NiuKeyframeSendPolicy.Plan) throws -> Bool {
            let generation = link.generation
            let levelIDC = effectiveSPSLevelIDC
            var units = NiuSPSLevelEditor.prepare(frame.data, level: levelIDC,
                                                   separateParameterSets: keyframePolicy.separateParameterSets)
            if doubleStart, units.count == 2 {
                let original = units[0].count
                units[0] = NiuPhoneHotspotStartSequence.parameterPacket(units[0])
                if isFirstFrame {
                    onLog("\(startupLabel) SPS/PPS 原始 \(original) B，发送 \(units[0].count) B")
                }
            }
            // FX default: send each distinct decoder configuration once per TCP session.
            // Experimental merged mode skips both splitting and in-session dedupe.
            if keyframePolicy.deduplicateParameterSets, units.count == 2 {
                let skip = lock.withLock { sentConfiguration.shouldSkip(units[0]) }
                if skip { units.removeFirst() }
            }
            if frame.isKeyframe, keyframePolicy.mergesParameterSets {
                // H264Encoder already guarantees SPS/PPS on keyframes; check
                // the merged access unit order/completeness before writing.
                guard let merged = units.first,
                      H264AnnexB.containsNAL(type: 7, in: merged),
                      H264AnnexB.containsNAL(type: 8, in: merged),
                      H264AnnexB.containsNAL(type: 5, in: merged) else {
                    if isFirstFrame {
                        throw TailingError.protocolFailure(CWL("首帧合并关键帧缺少 SPS/PPS/IDR"))
                    }
                    onLog("小牛投屏：合并关键帧缺少 SPS/PPS/IDR，已跳过该帧等待下一个 IDR")
                    return false
                }
            }
            let packets: [Data]
            switch settings.format {
            case .timestampOffset:
                let timestamp = UInt64(Date().timeIntervalSince1970 * 1000)
                packets = NiuPacketBuilder.timestampOffsetPackets(for: units[0],
                                                                   timestampMilliseconds: timestamp)
            case .timestampCountdown:
                // The configuration and picture share a clock sample but each has its own countdown.
                let timestamp = UInt64(Date().timeIntervalSince1970)
                packets = units.flatMap {
                    NiuPacketBuilder.timestampCountdownPackets(for: $0, timestampSeconds: timestamp)
                }
            case .countdown:
                packets = NiuPacketBuilder.standardPackets(for: units[0], checksum: settings.checksum == .crc16)
            }
            if isFirstFrame && packets.isEmpty { throw TailingError.protocolFailure(CWL("首帧分片为空")) }
            guard !packets.isEmpty else { return false }
            if let status = lock.withLock({ startGate.refusedStatus }) {
                throw TailingError.protocolFailure(NiuDashboardRefusal.message(status: status))
            }
            // 整帧（含所有分片）在同一条连接的写锁内一次串行写完；
            // 停止只禁止下一帧，已开始的整帧要么写完，要么等待超时后随原 socket 一起关闭。
            let writeStarted = ProcessInfo.processInfo.systemUptime
            try link.writeFrame(packets,
                                fragmented: settings.fragmentedWrite,
                                delayMs: settings.fragmentDelayMs,
                                timeout: 2,
                                adaptivePacing: adaptivePacingActive,
                                frameBytes: frame.data.count)
            let writeFinished = ProcessInfo.processInfo.systemUptime
            if dashboardAP {
                peakWriteMilliseconds = max(peakWriteMilliseconds, Int((writeFinished - writeStarted) * 1000))
            }
            if !isFirstFrame, writeFeedback?.record(ms: (writeFinished - writeStarted) * 1000,
                                                    now: writeFinished) == true, let feedback = writeFeedback {
                queue.sync { peak?.setCeiling(feedback.rate) }
                onLog("小牛写入调节 · \(Int((writeFinished - writeStarted) * 1000)) ms · 上限 \(feedback.fps) FPS / \(feedback.rate / 1000) kbps")
            }
            if adaptivePolicy.enabled {
                adaptivePolicy.recordWrite(writeMillis: max(0, writeFinished - writeStarted) * 1000,
                                           pendingBytes: 0, now: writeFinished)
            }
            if let status = lock.withLock({ startGate.refusedStatus }) {
                // 拒绝在写入期间到达：不记录成功首帧、不发成功日志，交由上层停止重试。
                throw TailingError.protocolFailure(NiuDashboardRefusal.message(status: status))
            }
            let wroteAt = ProcessInfo.processInfo.systemUptime
            recordSuccessfulWrite(generation: generation, at: wroteAt, videoFrame: true)
            bytesSent += packets.reduce(0) { $0 + $1.count }
            if isFirstFrame {
                lock.withLock {
                    guard generation == socketGeneration, !cancelled else { return }
                    if linkMode == .wifiDirectP2P { heartbeat.restart(at: wroteAt) }
                    firstFrameWritten = true
                    watchdog.arm(at: wroteAt)
                }
                if settings.responseLogging {
                    let policySummary = keyframePolicy.mergesParameterSets
                        ? CWL("合并 SPS/PPS+IDR 同一访问单元")
                        : (units.count == 2
                            ? CWL("独立参数组 {1} B", [String(units[0].count)])
                            : CWL("单访问单元"))
                    onLog("小牛首帧 · 分片 \(packets.count) · \(policySummary)")
                }
                onLog("小牛 TCP 首帧已写入，共 \(frame.data.count) 字节；已写入不代表仪表已显示，需实车确认")
                emitDiagnostic(.firstFrameWritten)
                emitRuntimeStatus()
            }
            framesSent += 1
            maxFrameBytes = max(maxFrameBytes, frame.data.count)
            if largeFrameWarning.shouldLog(bytes: frame.data.count, at: wroteAt) {
                onLog("小牛 H.264 大帧：\(frame.data.count) 字节，超过 32 KiB，可能增加仪表缓冲压力")
            }
            return true
        }

        private func reportProgress(at now: TimeInterval, automatic: Bool, target: Int) {
            lastReport = now
            let resolution = settings.resolution
            let sourceHint = geometry.sourceHint
            let compensationLog = geometry.usesCompensation ? geometry.sourceHint : ""
            let elapsed = now - lastReportAt
            let deltaFrames = framesSent - lastReportFrames
            let actualFPS = elapsed > 0 ? Double(deltaFrames) / elapsed : 0
            let actualText = elapsed >= 1 ? String(format: "%.1f", actualFPS) : "—"
            lastReportAt = now
            lastReportFrames = framesSent
            if automatic {
                report(CWL("正在投屏 · {1}{2} · H.264 · 动态 · 目标 {3} FPS · 实际 {4} FPS · 源上限 {5} FPS", [String(describing: (resolution.title)), String(describing: (sourceHint)), String(describing: (target)), String(describing: (actualText)), String(describing: (settings.effectiveFrameRate))]))
            } else {
                report(CWL("正在投屏 · {1}{2} · H.264 · {3}", [String(describing: (resolution.title)), String(describing: (sourceHint)), String(describing: (settings.frameRate.summary))]))
            }
            let (skipped, requests, resyncs, failures) = lock.withLock {
                (skippedStatic, keyframeRequests, inputResyncCount, decodeFailureCount)
            }
            let kbps = framesSent > 0 ? (bytesSent * 8 / 1000) / max(1, Int(now - startTime)) : 0
            var sentSummary = CWL("小牛 H.264：已发送 {1} 帧、跳过 {2} 张静止画面，平均 {3} 字节/帧，最大 {4} KB，约 {5} kbps，关键帧请求 {6} 次", [String(describing: (framesSent)), String(describing: (skipped)), String(describing: (bytesSent / max(framesSent, 1))), String(describing: (maxFrameBytes / 1024)), String(describing: (kbps)), String(describing: (requests))])
            if dashboardAP {
                sentSummary += CWL("，本段写入峰值 {1} ms，累计输入积压 {2} 次、解码失败 {3} 次，主动延迟 {4} 秒", [String(describing: (peakWriteMilliseconds)), String(describing: (resyncs)), String(describing: (failures)), String(describing: (activeDelayTimeoutAllowance))])
                peakWriteMilliseconds = 0
            }
            if automatic {
                onLog("\(sentSummary)\(compensationLog)，动态目标 \(target) FPS、实际 \(actualText) FPS（源上限 \(settings.effectiveFrameRate) FPS）")
            } else {
                onLog("\(sentSummary)\(compensationLog)")
            }
        }

        /// 1.5.44 编码策略开启时按分辨率宏块数和帧率匹配 SPS level 22/30；否则保留用户设置。
        private var effectiveSPSLevelIDC: UInt8? {
            guard advanced.encodingStrategy1_5_44 else {
                return settings.spsLevel.levelIDC
            }
            return NiuEncodingStrategyPolicy.levelIDC(width: settings.resolution.width,
                                                      height: settings.resolution.height,
                                                      frameRate: settings.effectiveFrameRate)
        }

        /// 只在编码队列上调用：返回下一次发送间隔对应的目标帧率。
        /// 动态档受解析后的 CarPlay 源帧率上限约束；固定档原样返回，不改变既有行为。
        private func scheduledFrameRate(at now: Double) -> Int {
            guard settings.frameRate == .automatic else { return settings.frameRate.rawValue }
            let target = autoSchedule.target(at: now)
            return NiuAutoFrameRateSchedule.capped(target, sourceFrameRate: settings.resolvedSourceFPS)
        }

        private var startTime = ProcessInfo.processInfo.systemUptime

        /// 关键帧和静止画面补帧都由独立设置决定，默认 1 秒。
        private var keyframeInterval: TimeInterval { TimeInterval(settings.keyframeInterval.rawValue) }
        private var keepAlive: TimeInterval { keyframeInterval }
        /// Android 标准预设按尺寸/帧率预算选择 High 3.0 或 3.1，超出预算用 AutoLevel。
        /// 2.2 只能通过 `NiuSPSLevel` 覆盖输出 SPS 的 level_idc，不在这里强制。
        private var encoderProfileLevel: CFString {
            if settings.model == .nxPro2025, settings.spsLevel == .level22,
               settings.resolution == .w800, settings.effectiveFrameRate <= 30 {
                // VideoToolbox 无 High 2.2 常量：编码器用 High 3.0，输出 SPS level_idc 改写为 22。
                return kVTProfileLevel_H264_High_3_0
            }
            guard settings.preset.isAndroidOfficial else { return kVTProfileLevel_H264_High_AutoLevel }
            switch NiuEncoderProfilePolicy.choice(width: settings.resolution.width,
                                                 height: settings.resolution.height,
                                                 frameRate: settings.effectiveFrameRate) {
            case .high30: return kVTProfileLevel_H264_High_3_0
            case .high31: return kVTProfileLevel_H264_High_3_1
            case .automatic: return kVTProfileLevel_H264_High_AutoLevel
            }
        }

        /// 只在编码队列上调用；raw CVPixelBuffer 入口合并且只保留最新帧，避免排队旧帧。
        func ingest(_ image: CVPixelBuffer) {
            guard independentSource || cluster?.ultra != nil else { return }
            noteSourceFrame(at: ProcessInfo.processInfo.systemUptime)
            let shouldSchedule: Bool = lock.withLock {
                guard !cancelled, acceptingFrames else { return false }
                incomingPixelBuffer = image
                if ingestScheduled { return false }
                ingestScheduled = true
                return true
            }
            guard shouldSchedule else { return }
            queue.async { [self] in
                while true {
                    let next: CVPixelBuffer? = lock.withLock {
                        guard !cancelled, acceptingFrames, let value = incomingPixelBuffer else {
                            ingestScheduled = false
                            incomingPixelBuffer = nil
                            return nil
                        }
                        incomingPixelBuffer = nil
                        return value
                    }
                    guard let next else { break }
                    autoreleasepool {
                        acceptSourceImage(next)
                        waitingForIDR = false
                        lock.withLock { decoded = nil; decodeError = nil }
                    }
                }
            }
        }

        func append(_ data: Data, keyframe: Bool) {
            guard !independentSource else { return }
            if !data.isEmpty { noteSourceFrame(at: ProcessInfo.processInfo.systemUptime) }
            var resetDecoder = false
            var accepted = false
            lock.lock()
            if !cancelled, acceptingFrames {
                if resyncPending {
                    if keyframe {
                        resyncPending = false
                        resetDecoder = true
                        accepted = true
                    }
                } else if queued >= NiuOutput.maximumQueuedFrames {
                    inputResyncCount += 1
                    resyncPending = true
                    if keyframe {
                        resyncPending = false
                        resetDecoder = true
                        accepted = true
                    }
                } else {
                    accepted = true
                }
                if accepted { queued += 1 }
            }
            lock.unlock()

            if accepted, resetDecoder {
                queue.async { [self] in
                    guard active else { return }
                    decoder?.invalidate()
                    decoder = nil
                    waitingForIDR = true
                    lock.withLock { decoded = nil; decodeError = nil }
                    requestKeyframeThrottled()
                }
            } else if !accepted, data.count > 0 {
                requestKeyframeThrottled()
            }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                autoreleasepool { decode(data, keyframe: keyframe) }
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            do {
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit), !waitingForIDR { waitingForIDR = true }
                    } else {
                        picture.append(unit)
                    }
                }
                if waitingForIDR {
                    guard parameters.isComplete, keyframe, !picture.isEmpty else {
                        requestKeyframeThrottled()
                        return
                    }
                    guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                        requestKeyframeThrottled()
                        return
                    }
                    decoder?.invalidate()
                    previousSample = nil
                    decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                        output: { [weak self] image in
                            guard let self else { return }
                            self.lock.withLock { self.decoded = image }
                        }, failure: { [weak self] error in
                            guard let self else { return }
                            self.lock.withLock { self.decodeError = error }
                        })
                    waitingForIDR = false
                }
                guard let decoder, !picture.isEmpty else { return }
                lock.withLock { decoded = nil; decodeError = nil }
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000),
                    isKeyframe: keyframe)
                decoder.waitForFrames()
                let (image, error) = lock.withLock {
                    defer { decoded = nil; decodeError = nil }
                    return (decoded, decodeError)
                }
                if let error { throw error }
                if let image {
                    acceptSourceImage(image)
                }
            } catch {
                decoder?.invalidate()
                decoder = nil
                previousSample = nil
                lock.withLock { decoded = nil; decodeError = nil }
                waitingForIDR = true
                lock.withLock { decodeFailureCount += 1 }
                logCodecFailure("解码", error)
                requestKeyframeThrottled()
            }
        }

        private func encode(at now: Double, pausedByDelay: Bool = false) -> H264EncodedFrame? {
            guard let image = latest else { return nil }
            let card = cluster?.ultra == nil ? cluster?.layer() : nil
            // Refresh a changed or expired turn even when the map pixels have not moved.
            let hash = Self.fingerprint(image) ^ (card?.revision ?? 0)
            let staticInterval: NiuStaticRefreshInterval = advanced.staticRefreshInterval
            let staticEnabled = staticInterval != .off
            let strategy = advanced.encodingStrategy1_5_44
            if settings.frameRate == .automatic {
                // 动态帧率只复用现有指纹判断画面是否变化；在编码队列上记录，避免额外拷贝和竞争。
                let changed = lastSentHash.map { hash != $0 } ?? false
                _ = autoSchedule.record(changed: changed, at: now)
            }
            // 运动在源帧到达时检测。重复编码和局部变化不重置静止计时。
            if staticEnabled { _ = staticRefreshState.notePicture(changed: false, at: now) }
            let action: NiuStaticRefreshAction = staticEnabled
                ? staticRefreshState.nextAction(
                    interval: staticInterval,
                    transient: advanced.staticRefreshEffect.isTransientDark,
                    paused: NiuStaticRefreshPolicy.pausesStaticEffects(activeDelayEnabled: pausedByDelay,
                                                                       paused: !active),
                    at: now)
                : .none
            let effectForFrame: NiuStaticRefreshEffect? = action == .effect ? advanced.staticRefreshEffect : nil
            let forceRestore = action == .restore || pendingForcedRecoveryKeyframe
            // 同一 10 Hz 相位不重复绘制/编码；关闭静止动效时不产生任何额外工作。
            if action == .none, !forceRestore, staticEnabled, hash == lastSentHash,
               staticRefreshState.active || staticRefreshState.restoreScheduled {
                lock.withLock { skippedStatic += 1 }
                return nil
            }
            // 同一张画面不重复编码/发送；但拖动结束刚静止时先补一个 IDR，
            // 尽快清掉上一帧残留的块效应/马赛克，之后按关键帧间隔补一个 IDR。
            if action == .none, !forceRestore, hash == lastSentHash, now - lastSentAt < keepAlive {
                if now - lastSentAt < 0.6 || lastSentWasKeyframe || (latency?.coalesce == true && now - lastKeyframe < 0.8) {
                    lock.withLock { skippedStatic += 1 }
                    return nil
                }
            }
            do {
                func makeEncoder(_ bitrate: Int) throws -> H264Encoder {
                    let resolution = settings.resolution
                    // 编码策略开启且配置静止动效时使用 60 秒长 GOP，由显式 forceKeyframe
                    // 决定普通关键帧；不影响其它输出或关闭策略时的请求。
                    let encoderGOP = strategy && staticEnabled
                        ? NiuEncodingStrategyPolicy.longAnimationGOPSeconds
                        : settings.keyframeInterval.rawValue
                    return try H264Encoder(width: resolution.width, height: resolution.height,
                                              fps: adaptivePolicy.enabled
                                                ? min(settings.effectiveFrameRate, adaptivePolicy.maxFpsAllowed)
                                                : settings.effectiveFrameRate,
                                              bitrate: bitrate,
                                              profileLevel: encoderProfileLevel,
                                              keyframeInterval: encoderGOP) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                }
                if encoder == nil {
                    guard now - lastCodecFailure >= 0.5 else { return nil }
                    encoder = try makeEncoder(peak?.rate ?? adaptivePolicy.bitrate)
                    lastKeyframe = -.infinity
                }
                guard let current = encoder else { return nil }
                func updateRate(_ value: Int) -> Bool {
                    do { try current.updateVideoRate(value); return true }
                    catch { return false }
                }
                if advanced.efficientVideo, !sceneRejected, let peak,
                   !peak.setSceneLimit(scene.rateLimit, apply: updateRate) {
                    // VideoToolbox may have accepted only one of the two rate properties.
                    _ = updateRate(peak.rate)
                    sceneRejected = true
                    scene = NiuSceneBudget()
                }
                peak?.restore(at: now, apply: updateRate, log: onLog)
                var forceKeyframe = forceRestore || now - lastKeyframe >= keyframeInterval
                if action == .effect {
                    // 动画帧仅在长 GOP 策略开启时按 60 秒抑制大 IDR；恢复运动/恢复原图强制关键帧。
                    forceKeyframe = now - lastKeyframe >= (strategy && staticEnabled
                        ? TimeInterval(NiuEncodingStrategyPolicy.longAnimationGOPSeconds)
                        : keyframeInterval)
                } else if action == .none, !forceRestore {
                    forceKeyframe = hash == lastSentHash || now - lastKeyframe >= keyframeInterval
                }
                let staticPhaseTime = effectForFrame == nil ? 0 : NiuStaticAnimationTiming.phaseTime(at: now)
                let supportsGlow = effectForFrame == .breathe || effectForFrame == .water
                let frameImage = try fittedImage(image, card: card, effect: effectForFrame,
                                                 phaseTime: staticPhaseTime,
                                                 showRing: supportsGlow && advanced.showBreathingRing)
                func encodeOnce(_ codec: H264Encoder, force: Bool) throws -> H264EncodedFrame {
                    lock.withLock { encoded = nil }
                    try codec.encode(frameImage,
                        presentationTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                        forceKeyframe: force)
                    codec.complete()
                    let result = lock.withLock {
                        defer { encoded = nil }
                        return encoded
                    }
                    guard let value = try result?.get() else { throw H264EncoderError.frameDropped }
                    return value
                }
                var frame = try encodeOnce(current, force: forceKeyframe)
                if advanced.frames.enabled, let peak {
                    // Keep a valid reference chain until the replacement IDR is complete.
                    var lastGood = frame
                    do {
                        frame = try peak.protect(frame, at: now, bytes: { $0.data.count }, log: onLog) { rate in
                            let replacement = try makeEncoder(rate)
                            let value = try encodeOnce(replacement, force: true)
                            guard value.isKeyframe else { throw H264EncoderError.frameDropped }
                            self.encoder?.invalidate()
                            self.encoder = replacement
                            lastGood = value
                            return value
                        }
                    } catch { frame = lastGood }
                }
                if frame.isKeyframe { lastKeyframe = now }
                lastSentHash = hash
                lastSentAt = now
                lastSentWasKeyframe = frame.isKeyframe
                if forceRestore { pendingForcedRecoveryKeyframe = false }
                return frame
            } catch H264EncoderError.frameDropped {
                // 编码器丢帧会让仪表少一个参考帧；下一帧强制 IDR 立即恢复。
                if action != .none { staticRefreshState.effectFailed() }
                pendingForcedRecoveryKeyframe = true
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentWasKeyframe = false
                return nil
            } catch {
                encoder?.invalidate()
                encoder = nil
                if action != .none { staticRefreshState.effectFailed() }
                pendingForcedRecoveryKeyframe = true
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentWasKeyframe = false
                lock.withLock { encoded = nil }
                logCodecFailure("编码", error)
                return nil
            }
        }

        /// 独立地图、仪表和 CarPlay 共用同一次源帧采样，排除本机叠加的动效与 BMS。
        private func acceptSourceImage(_ image: CVPixelBuffer) {
            latest = image
            // Decode every reference frame, but skip stale motion analysis when a newer input is queued.
            if newestOnly && lock.withLock({ queued > 1 || incomingPixelBuffer != nil }) { return }
            let checksStillness = advanced.staticRefreshInterval != .off
            let efficient = advanced.efficientVideo && !sceneRejected
            guard efficient || (!advanceDelayActive && (settings.refreshAfterMotion || checksStillness)),
                  let motion = detectMotion(image) else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if efficient {
                scene.sample(ratio: motion.changedRatio, at: now, width: settings.resolution.width,
                             height: settings.resolution.height, fps: settings.effectiveFrameRate)
            }
            guard !advanceDelayActive else { return }
            if settings.refreshAfterMotion && motion.needsSettledRefresh {
                lock.withLock {
                    motionActive = true
                    lastMotionAt = now
                }
            }
            if checksStillness && motion.resetsStillTimer &&
                staticRefreshState.notePicture(changed: true, at: now) {
                pendingForcedRecoveryKeyframe = true
                requestKeyframeThrottled(force: true)
            }
        }

        private func detectMotion(_ image: CVPixelBuffer) -> NiuMotionSample? {
            guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let planar = CVPixelBufferIsPlanar(image)
            guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(image, 0) : CVPixelBufferGetBaseAddress(image) else { return nil }
            let width = CVPixelBufferGetWidth(image)
            let height = CVPixelBufferGetHeight(image)
            let bytesPerRow = planar ? CVPixelBufferGetBytesPerRowOfPlane(image, 0) : CVPixelBufferGetBytesPerRow(image)
            guard width > 0, height > 0, bytesPerRow > 0 else { return nil }
            let bgra = CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA
            let bytesPerPixel = planar ? 1 : (bgra ? 4 : max(1, bytesPerRow / width))
            let columns = 40, rows = 30
            let columnStep = max(1, width / columns)
            let rowStep = max(1, height / rows)
            let pointer = base.assumingMemoryBound(to: UInt8.self)
            var sample: [UInt8] = []
            sample.reserveCapacity(columns * rows)
            for row in stride(from: 0, to: height, by: rowStep) {
                let line = pointer + row * bytesPerRow
                for column in stride(from: 0, to: width, by: columnStep) {
                    let offset = column * bytesPerPixel
                    if bgra {
                        let b = Int(line[offset]), g = Int(line[offset + 1]), r = Int(line[offset + 2])
                        sample.append(UInt8((66 * r + 129 * g + 25 * b + 128) >> 8))
                    } else {
                        sample.append(line[offset])
                    }
                }
            }
            let previous = previousSample
            previousSample = sample
            guard let previous, previous.count == sample.count else { return nil }
            var changed = 0
            for index in 0..<sample.count where abs(Int(sample[index]) - Int(previous[index])) > 12 {
                changed += 1
            }
            return NiuMotionSample(changedRatio: Double(changed) / Double(sample.count))
        }

        private func fittedImage(_ image: CVPixelBuffer, card: ClusterCardLayer?, effect: NiuStaticRefreshEffect? = nil,
                                 phaseTime: Double = 0, showRing: Bool = false) throws -> CVPixelBuffer {
            let width = geometry.outputWidth, height = geometry.outputHeight
            let sourceWidth = CVPixelBufferGetWidth(image)
            let sourceHeight = CVPixelBufferGetHeight(image)
            let overlay = bmsOverlay
            if independentArea.isFull, geometry.canReuseSource(actualWidth: sourceWidth, actualHeight: sourceHeight),
               overlay == nil, effect == nil, card == nil {
                return image
            }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                             [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw ConfigurationError(CWL("无法分配小牛仪表缩放画面（{1}）", [String(describing: status)]))
            }
            let source = CIImage(cvPixelBuffer: image)
            let rect = geometry.renderRect(actualWidth: sourceWidth, actualHeight: sourceHeight,
                                           area: independentArea)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: CGFloat(rect.scaleX),
                                                                  y: CGFloat(rect.scaleY)))
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: CGFloat(rect.x) - scaled.extent.minX,
                y: CGFloat(rect.y) - scaled.extent.minY))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            var canvas = positioned.composited(over: CIImage(color: .black)).cropped(to: bounds)
            // 动效只改亮度/水波光影，按原图方向与比例绘制在已适配画面上；
            // BMS 悬浮窗在动效之后合成，始终保持可见。
            if let effect {
                if advanced.frames.sticker, let sticker {
                    if phaseTime - lastSticker > 0.8 { stickerStart = phaseTime }
                    lastSticker = phaseTime
                    let inset = independentArea.rect(width: width, height: height)
                    let region = CGRect(x: inset.x, y: height - inset.y - inset.height,
                                        width: inset.width, height: inset.height)
                    canvas = sticker.layer(in: region, elapsed: max(0, phaseTime - stickerStart),
                                           options: advanced.frames).composited(over: canvas)
                } else {
                    canvas = Self.applyingStaticRefreshEffect(effect, to: canvas, phaseTime: phaseTime, bounds: bounds)
                }
                if showRing, effect == .breathe || effect == .water {
                    canvas = Self.addingBreathingRing(to: canvas, bounds: bounds, phaseTime: phaseTime)
                }
            }
            if let card {
                canvas = card.composite(over: canvas, in: positioned.extent.intersection(bounds))
            }
            if let overlay {
                canvas = BMSVideoCompositor.composite(overlay, configuration: bmsConfiguration,
                                                      over: canvas, in: bounds)
            }
            if !independentArea.isFull {
                let inner = independentArea.rect(width: width, height: height)
                let visible = CGRect(x: inner.x, y: height - inner.y - inner.height,
                                     width: inner.width, height: inner.height)
                canvas = canvas.cropped(to: visible).composited(over: CIImage(color: .black)).cropped(to: bounds)
            }
            compositor.render(canvas, to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        private static func scaledColor(_ image: CIImage, scale: CGFloat, bias: CGFloat = 0) -> CIImage {
            guard let filter = CIFilter(name: "CIColorMatrix") else { return image }
            filter.setValue(image, forKey: "inputImage")
            let s = max(0, scale)
            filter.setValue(CIVector(x: s, y: 0, z: 0, w: 0), forKey: "inputRVector")
            filter.setValue(CIVector(x: 0, y: s, z: 0, w: 0), forKey: "inputGVector")
            filter.setValue(CIVector(x: 0, y: 0, z: s, w: 0), forKey: "inputBVector")
            filter.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
            filter.setValue(CIVector(x: bias, y: bias, z: bias, w: 0), forKey: "inputBiasVector")
            return (filter.outputImage ?? image).cropped(to: image.extent)
        }

        private static func applyingStaticRefreshEffect(_ effect: NiuStaticRefreshEffect, to image: CIImage,
                                                        phaseTime: Double, bounds: CGRect) -> CIImage {
            switch effect {
            case .black:
                return CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: bounds)
            case .dim:
                let overlay = CIImage(color: CIColor(red: 0, green: 0, blue: 0,
                                                     alpha: CGFloat(NiuStaticAnimationTiming.dimOverlayAlpha)))
                return overlay.composited(over: image).cropped(to: bounds)
            case .breathe:
                let brightness = CGFloat(NiuStaticAnimationTiming.brightnessScale(at: phaseTime))
                return scaledColor(image, scale: brightness).cropped(to: bounds)
            case .water:
                let brightness = CGFloat(NiuStaticAnimationTiming.brightnessScale(at: phaseTime))
                let base = scaledColor(image, scale: brightness)
                let orbit = NiuStaticAnimationTiming.orbitVector(at: phaseTime)
                let minSide = min(bounds.width, bounds.height)
                let waterCenter = CIVector(
                    x: bounds.midX + CGFloat(orbit.x) * bounds.width * 0.28,
                    y: bounds.midY + CGFloat(orbit.y) * bounds.height * 0.22)
                let waterParams: [String: Any] = [
                    kCIInputCenterKey: waterCenter,
                    kCIInputRadiusKey: minSide * 0.42,
                    kCIInputScaleKey: 0.018
                ]
                return base.applyingFilter("CIBumpDistortion", parameters: waterParams).cropped(to: bounds)
            }
        }

        /// 独立白圈：沿与水波相反的 8 秒轨迹移动的淡白色径向柔光（0.06→0，半径短边 0.55），
        /// 不再绘制固定描边；仅呼吸/水波动效调用，暗场/黑场不画光圈。
        private static func addingBreathingRing(to image: CIImage, bounds: CGRect,
                                                phaseTime: Double) -> CIImage {
            let minSide = min(bounds.width, bounds.height)
            guard minSide >= 2 else { return image }
            let orbit = NiuStaticAnimationTiming.orbitVector(at: phaseTime)
            let center = CIVector(
                x: bounds.midX - CGFloat(orbit.x) * bounds.width * 0.32,
                y: bounds.midY - CGFloat(orbit.y) * bounds.height * 0.25)
            let glowParams: [String: Any] = [
                kCIInputCenterKey: center,
                "inputRadius0": 0,
                "inputRadius1": minSide * CGFloat(NiuStaticAnimationTiming.glowRadiusFactor),
                "inputColor0": CIColor(red: 1, green: 1, blue: 1,
                                       alpha: CGFloat(NiuStaticAnimationTiming.glowMaximumAlpha)),
                "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0)
            ]
            guard let glow = CIFilter(name: "CIRadialGradient", parameters: glowParams)?.outputImage?
                .cropped(to: bounds) else { return image }
            return glow.composited(over: image).cropped(to: bounds)
        }

        /// 低成本的画面指纹：在亮度平面上等距采样。用于识别“CarPlay 没有更新画面”，
        /// 避免按固定帧率重复编码同一帧。
        private static func fingerprint(_ image: CVPixelBuffer) -> UInt64 {
            guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return 0 }
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(image) else { return 0 }
            let width = CVPixelBufferGetWidth(image)
            let height = CVPixelBufferGetHeight(image)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(image)
            guard width > 0, height > 0, bytesPerRow > 0 else { return 0 }
            let bytesPerPixel = max(1, bytesPerRow / width)
            let pointer = base.assumingMemoryBound(to: UInt8.self)
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            let rowStep = max(1, height / 60)
            let columnStep = max(1, width / 100)
            for row in stride(from: 0, to: height, by: rowStep) {
                let line = pointer + row * bytesPerRow
                for column in stride(from: 0, to: width, by: columnStep) {
                    hash = (hash ^ UInt64(line[column * bytesPerPixel])) &* 0x100_0000_01b3
                }
            }
            return hash
        }

        /// 关键帧请求做 1 秒节流：CarPlay 侧本身还有 250 毫秒合并，这里避免每帧都发。
        /// 手动/自动刷新用 force 绕过节流，确保真的向 CarPlay 要一个新 IDR。
        private func requestKeyframeThrottled(force: Bool = false) {
            let now = ProcessInfo.processInfo.systemUptime
            let allowed = lock.withLock { () -> Bool in
                guard force || now - lastKeyframeRequest >= 1 else { return false }
                lastKeyframeRequest = now
                keyframeRequests += 1
                return true
            }
            guard allowed else { return }
            requestKeyframe()
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastCodecFailure > 4 else { return }
            lastCodecFailure = now
            onLog("小牛\(stage)恢复：\(error.localizedDescription)")
        }

        private func report(_ message: String) {
            let shouldReport = lock.withLock { () -> Bool in
                guard !cancelled, message != status else { return false }
                status = message
                return true
            }
            guard shouldReport else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        private func requestAutomaticRefresh(at now: TimeInterval, pause: TimeInterval) -> Bool {
            if latency?.coalesce == true {
                // Only replace an automatic refresh. Preserve decoder recovery and explicit user requests.
                let recent = lock.withLock { now - lastKeyframeRequest < 0.8 }
                if recent || queue.sync(execute: { now - lastKeyframe < 0.8 || pendingForcedRecoveryKeyframe }) {
                    return false
                }
            }
            if advanced.efficientVideo, latency?.coalesce != false,
               queue.sync(execute: { scene.frameLimit == 12 && now - lastKeyframe < min(2, keyframeInterval) }) {
                return false
            }
            requestSoftRefresh(pause: pause, resetSource: false, quiet: true)
            return true
        }

        /// 内部刷新：暂停发送 0.45 秒 + 重建源解码器/编码器 + 请求 CarPlay 关键帧。
        /// 不关闭 TCP，对应相机/锁屏恢复时“CarPlay 没断，但画面被新 IDR 刷新”的路径。
        func requestSoftRefresh(pause: TimeInterval = 1.0, resetSource: Bool = true, quiet: Bool = false) {
            if !quiet { report(CWL("正在刷新画面…")) }
            let now = ProcessInfo.processInfo.systemUptime
            lock.withLock { pausedUntil = max(pausedUntil, now + pause); sentConfiguration.reset() }
            // 自动刷新最高 5 次/秒，向 CarPlay 请求关键帧保持 1 秒节流，避免请求风暴和日志刷屏。
            requestKeyframeThrottled(force: !quiet)
            queue.async { [self] in
                guard active else { return }
                encoder?.invalidate()
                encoder = nil
                if resetSource, !independentSource {
                    decoder?.invalidate()
                    decoder = nil
                    waitingForIDR = true
                    lock.withLock { decoded = nil; decodeError = nil }
                }
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentWasKeyframe = false
                // 自动刷新只重建编码器，保留静止计时和待恢复画面。
                if !quiet || resetSource {
                    previousSample = nil
                    lock.withLock { motionActive = false }
                    staticRefreshState.reset()
                    pendingForcedRecoveryKeyframe = false
                }
            }
            if !quiet {
                onLog(pause > 0
                    ? "小牛投屏：内部刷新画面（暂停 \(String(format: "%.1f", pause)) 秒，不重连 TCP）"
                    : "小牛投屏：内部刷新画面（不暂停，仅重建编码器并强制新 IDR）")
            }
        }

        /// 深度刷新：内部刷新 + 重连 NIU TCP。
        func requestDeepRefresh() {
            report(CWL("正在重连仪表…"))
            lock.withLock { refreshing = true; sentConfiguration.reset() }
            requestKeyframeThrottled(force: true)
            queue.async { [self] in
                guard active else { return }
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentWasKeyframe = false
                staticRefreshState.reset()
                previousSample = nil
                lock.withLock { motionActive = false }
                pendingForcedRecoveryKeyframe = false
                decoder?.invalidate()
                decoder = nil
                waitingForIDR = !independentSource
                lock.withLock { decoded = nil; decodeError = nil }
            }
            finishNavigation(asynchronously: true)
            onLog("小牛投屏：重连仪表（深度刷新）")
        }

        func cancel() {
            DispatchQueue.main.async { [mapSpeed] in mapSpeed.stop() }
            // 在同一 Session 锁内完成取消标记与连接摘除/停止状态登记，避免 reader 提前退出或 pump 抢到旧连接。
            let (detached, connecting) = lock.withLock { () -> ((link: NiuOutboundLink, canSend: Bool, expectsConfirmation: Bool)?, TailingSocket?) in
                cancelled = true
                acceptingFrames = false
                let activeConnecting = connectingSocket
                connectingSocket = nil
                return (detachLinkLocked(graceful: linkMode == .phoneHotspot), activeConnecting)
            }
            connecting?.close()
            guard let detached else { return }
            emitRuntimeStatus()
            // 锁外后台执行：有限等待旧整帧、一次 STOP、确认等待和超时关闭都不阻塞 UI，也不持锁做 IO。
            dispatchFinish(detached, asynchronously: true)
        }

        func close() {
            let (detached, connecting) = lock.withLock { () -> ((link: NiuOutboundLink, canSend: Bool, expectsConfirmation: Bool)?, TailingSocket?) in
                cancelled = true
                acceptingFrames = false
                startGate.cancel()
                let activeConnecting = connectingSocket
                connectingSocket = nil
                return (detachLinkLocked(graceful: linkMode == .phoneHotspot), activeConnecting)
            }
            connecting?.close()
            if let detached {
                emitRuntimeStatus()
                // 结束旧连接不占用编码队列：超时关闭与 STOP 只在后台线程等待旧写。
                dispatchFinish(detached, asynchronously: true)
            }
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
            lock.withLock { incomingPixelBuffer = nil; ingestScheduled = false }
        }
    }
}

// MARK: - 可调发送参数

enum NiuFrameRate: Int, CaseIterable, Sendable {
    /// 动态（10–60 FPS）：静止约 10 FPS、变化 30 FPS、连续变化最高 60 FPS，并受源帧率上限约束。
    case automatic = 0
    case map = 6
    case fps10 = 10
    case fps13 = 13
    case fps15 = 15
    case fps20 = 20
    case fps30 = 30
    case fps40 = 40
    case fps50 = 50
    case fps60 = 60

    var title: String {
        switch self {
        case .map: CWL("地图节拍（2–6 FPS）")
        case .automatic: CWL("动态（10–60 FPS）")
        case .fps13: "13 FPS"
        case .fps15: CWL("15 FPS（小牛 APP 原版）")
        default: "\(rawValue) FPS"
        }
    }
    /// 状态栏/规格摘要：动态档显示范围和名称，任何地方都不出现 0 FPS。
    var summary: String {
        switch self {
        case .map: CWL("地图节拍（2–6 FPS）")
        case .automatic: CWL("动态（10–60 FPS）")
        default: "\(rawValue) FPS"
        }
    }
    var isAutomatic: Bool { self == .automatic }
    /// 30 FPS 以上是实车实验档：仪表可能积压，仅用于排查。
    var isExperimental: Bool { !isAutomatic && rawValue >= 30 }
    /// 动态档取解析后的 CarPlay 源帧率上限（最高 60，至少 1）；固定档保持原值。
    /// 码率、SPS 等级和编码器配置都必须使用这个有效值。
    func effectiveFrameRate(resolvedSourceFPS: Int) -> Int {
        isAutomatic ? max(1, min(60, resolvedSourceFPS)) : rawValue
    }
}

enum NiuQuality: Int, CaseIterable, Sendable {
    case saver = 0
    case standard = 1
    case sharp = 2
    case ultra = 3
    case extreme = 4

    var title: String {
        switch self {
        case .saver: CWL("省流")
        case .standard: CWL("标准")
        case .sharp: CWL("清晰")
        case .ultra: CWL("超清")
        case .extreme: CWL("极清")
        }
    }

    /// 每像素每帧分配的比特数。官方约 800 kbps（800×480@13）对应 0.16。
    var bitsPerPixel: Double {
        switch self {
        case .saver: 0.10
        case .standard: 0.16
        case .sharp: 0.24
        case .ultra: 0.32
        case .extreme: 0.40
        }
    }
}

/// CarPlay 源帧率。源只有 30 FPS 时，输出设 60 FPS 也只是重复帧；改成 60
/// 才能让每一帧的运动量减半，P 帧更小，仪表解码压力更低。
/// 自动档在启动 CarPlay 时按输出帧率解析为 30 或 60，手动选择优先。
enum NiuSourceFrameRate: Int, CaseIterable, Sendable {
    case automatic = 0
    case fps30 = 30
    case fps60 = 60

    var title: String {
        switch self {
        case .automatic: CWL("自动")
        default: "\(rawValue) FPS"
        }
    }
    var isAutomatic: Bool { self == .automatic }
}

/// 直接指定发送码率；自动档按分辨率/帧率/画质计算。
enum NiuBitrate: Int, CaseIterable, Sendable {
    case auto = 0
    case mbps1 = 1
    case mbps2 = 2
    case mbps3 = 3
    case mbps4 = 4
    case mbps5 = 5
    case mbps6 = 6

    var title: String {
        switch self {
        case .auto: CWL("自动")
        case .mbps1: CWL("1 Mbps（小牛 Android 原始参考）")
        default: "\(rawValue) Mbps"
        }
    }
    var bitsPerSecond: Int? { self == .auto ? nil : rawValue * 1_000_000 }
}

/// 可选：每隔一段时间自动做一次“内部刷新”（新 IDR + 编码器重建，不重连 TCP）。
enum NiuAutoRefresh: Int, CaseIterable, Sendable {
    case off = 0
    case ms200 = 200
    case ms300 = 300
    case ms500 = 500
    case ms750 = 750
    case ms1000 = 1_000
    case ms1500 = 1_500
    case ms2000 = 2_000
    case ms3000 = 3_000
    case ms5000 = 5_000
    case ms8000 = 8_000
    case ms10000 = 10_000
    case ms15000 = 15_000
    case ms20000 = 20_000
    case ms30000 = 30_000
    case ms60000 = 60_000
    case ms120000 = 120_000
    case ms300000 = 300_000

    var title: String {
        guard self != .off else { return CWL("关闭") }
        return String(format: CWL("%g 秒"), Double(rawValue) / 1000)
    }
}

struct NiuVideoSettings: Equatable {
    // 全新安装对齐小牛 iOS 车型预设：NXT Hyper 2024 5 寸 800×260 / 60 FPS / 固定 6 Mbps。
    var frameRate: NiuFrameRate = .fps60
    var resolution: NiuResolution = .w260
    var quality: NiuQuality = .extreme
    var bitrateLimit: NiuBitrate = .mbps6
    var sourceFrameRate: NiuSourceFrameRate = .fps60
    /// true = 每个 4096 字节分片单独 write 并间隔；false = 整帧一次 write。
    var fragmentedWrite = true
    /// 逐片发送时每个分片后的间隔（毫秒）。
    var fragmentDelayMs = 1
    var autoRefresh: NiuAutoRefresh = .ms3000
    /// 拖动/大幅变化结束后立即做一次内部刷新。
    var refreshAfterMotion = false
    /// 小牛 iOS 车型预设与四个 Android 尺寸分开保存；只决定尺寸和编码器等级，不联动其他设置。
    var preset: NiuPreset = .nxtHyper260
    /// 显式车型身份：与分辨率分开保存，单纯改尺寸（包括自定义尺寸）不会丢失。
    var model: NiuModelIdentity?
    /// 全部预设默认 1 秒；与帧率、码率、校验、SPS 声明互不影响。
    var keyframeInterval: NiuKeyframeInterval = .second1
    /// 兼容性声明：只改写输出 SPS 的 level_idc；`auto` 保留原始 SPS。
    var spsLevel: NiuSPSLevel = .auto
    /// 仅小牛 FX Pro 2025：每个 H.264 IDR 以 SPS/PPS+IDR 同一访问单元发送（实验，默认关）。
    var mergeKeyframeParameterSets = false
    /// 手机热点专用低码率自适应；默认关，其他模式和其他输出不受影响。
    var phoneHotspotLowBitrateAdaptive = false
    /// 分片线上格式；与分辨率、预设、校验设置相互独立。
    var format: NiuFragmentFormat = .countdown
    /// 标准分片尾部 2 字节；时间戳＋字节偏移格式没有校验字段。
    var checksum: NiuFragmentChecksum = .crc16
    /// 画面比例补偿按车型独立保存；全新安装默认对齐 NXT Hyper 800×260。
    var aspectCompensation = NiuAspectCompensation.nxtHyperDefault
    /// CarPlay 源画布手动倍率：按车型（缺失身份时按预设）和发送分辨率独立保存，默认自动。
    /// 仅用于小牛 Wi-Fi 的 CarPlay 源画布，不改变发送尺寸，也不进入自定义配置结构。
    var sourceCanvasScale = NiuSourceCanvasScale.automatic
    /// 仪表互通开关统一存档；默认严格/心跳/超时/回包日志全部关闭，心跳间隔保存 3 秒。
    var transport = NiuTransportSettings()
    // A local route preference. Do not rewrite the shared NX/FX preset or imported profiles.
    static let fxDashboardStrictKey = "niuVideo.fxPro2025.dashboardStrict"
    var fxDashboardStrict = false
    /// Wi-Fi开关：按车型独立保存；旧存档缺键默认关闭，显式点选支持默认兼容的车型后生效。
    var p2pCompatibility = false
    /// 各小牛 Wi-Fi 模式共用的按车型高级投屏选项。
    var advanced = NiuAdvancedProjectionSettings()

    func niuFxProVideo() -> Self {
        var copy = self
        if !preset.isExperimentalModel && model?.usesCompatibilityVideoDefaults != true &&
            preset.resolution != .w336 { copy.preset = .custom }
        copy.resolution = .w336
        copy.frameRate = .fps15
        copy.sourceFrameRate = .fps30
        copy.bitrateLimit = .mbps1
        copy.keyframeInterval = .second2
        copy.spsLevel = .level22
        copy.format = .timestampCountdown
        copy.checksum = .crc16
        copy.fragmentedWrite = true
        copy.fragmentDelayMs = 0
        copy.phoneHotspotLowBitrateAdaptive = false
        copy.advanced.encodingStrategy1_5_44 = false
        copy.advanced.adaptiveFragmentPacing = false
        copy.mergeKeyframeParameterSets = false
        return copy
    }

    /// 将当前有效设置写为跨端白名单 JSON 字段（不包含网络/凭据/私有权限/全局选项）。
    func customPresetFile(name: String, mode: NiuWifiLinkMode) -> NiuCustomPresetFile {
        NiuCustomPresetFile(
            format: NiuCustomPresetFileCodec.formatName,
            version: NiuCustomPresetFileCodec.version,
            name: name,
            model: NiuCustomPresetModelMapping.modelKey(for: model, preset: preset),
            mode: NiuCustomPresetModelMapping.modeKey(for: mode),
            width: resolution.width, height: resolution.height,
            fps: frameRate.rawValue, sourceFps: sourceFrameRate.rawValue,
            quality: quality.rawValue, mbps: bitrateLimit.rawValue,
            gop: keyframeInterval.rawValue,
            fragmented: fragmentedWrite, fragmentDelayMs: fragmentDelayMs,
            autoRefreshMs: autoRefresh.rawValue, afterMotion: refreshAfterMotion,
            sps: spsLevel.rawValue, packet: format.rawValue,
            crc16: checksum == .crc16,
            strict: strictStart, heartbeat: periodicHeartbeat,
            heartbeatInterval: heartbeatInterval.rawValue,
            heartbeatTimeout: heartbeatTimeout.rawValue,
            idleHeartbeat: idleHeartbeatCompat, mergeKeyframe: mergeKeyframeParameterSets,
            compatibility: p2pCompatibility,
            adaptive: advanced.adaptiveFragmentPacing,
            watchdog: advanced.linkWatchdogReconnect,
            staticSeconds: advanced.staticRefreshInterval.rawValue,
            style: NiuCustomPresetModelMapping.styleKey(for: advanced.staticRefreshEffect),
            glow: advanced.showBreathingRing,
            encoding: advanced.encodingStrategy1_5_44,
            delayEnabled: advanced.activeDelayEnabled,
            delayTenths: NiuActiveDelayPolicy.clampedTenths(advanced.activeDelayTenths))
    }

    func customPresetRecord(id: String, name: String, mode: NiuWifiLinkMode) -> NiuCustomPresetRecord {
        NiuCustomPresetRecord(
            id: id,
            payload: customPresetFile(name: name, mode: mode),
            basePresetRaw: preset.rawValue,
            aspectEnabled: aspectCompensation.isEnabled,
            aspectHorizontalPercent: aspectCompensation.horizontalPercent,
            aspectVerticalPercent: aspectCompensation.verticalPercent,
            responseLogging: responseLogging,
            nxDirectStartupPolicyRaw: transport.nxDirectStartupPolicy.rawValue,
            dashboardInterop: transport.dashboard, frameOptions: advanced.frames,
            dashboardAP: mode == .instrumentWiFi && NiuDashboardAP.selected())
    }

    /// 应用本机自定义配置：保留本机私有权限/绑定选项（背景定位保活、按车自动 Wi-Fi 等）。
    mutating func applyCustomPreset(_ record: NiuCustomPresetRecord,
                                    defaults: UserDefaults = .standard) {
        let payload = record.payload
        guard NiuCustomPresetFileCodec.isValid(payload) else { return }
        advanced.frames = record.frameOptions?.bounded ?? NiuFrameOptions()
        model = NiuCustomPresetModelMapping.modelIdentity(for: payload.model)
        preset = NiuCustomPresetModelMapping.preset(
            for: payload.model, width: payload.width, height: payload.height,
            basePresetRaw: record.basePresetRaw.isEmpty ? nil : record.basePresetRaw)
        let restoredResolution = NiuResolution(width: payload.width, height: payload.height)
        resolution = restoredResolution
        frameRate = NiuFrameRate(rawValue: payload.fps) ?? .fps60
        quality = NiuQuality(rawValue: payload.quality) ?? .extreme
        bitrateLimit = NiuBitrate(rawValue: payload.mbps) ?? .mbps6
        sourceFrameRate = NiuSourceFrameRate(rawValue: payload.sourceFps) ?? .fps60
        fragmentedWrite = payload.fragmented
        fragmentDelayMs = payload.fragmentDelayMs
        autoRefresh = NiuAutoRefresh(rawValue: payload.autoRefreshMs) ?? .ms3000
        refreshAfterMotion = payload.afterMotion
        keyframeInterval = NiuKeyframeInterval(rawValue: payload.gop) ?? .second1
        spsLevel = NiuSPSLevel(rawValue: payload.sps) ?? .auto
        format = NiuFragmentFormat(rawValue: payload.packet) ?? .countdown
        checksum = payload.crc16 ? .crc16 : .zero
        mergeKeyframeParameterSets = payload.mergeKeyframe
        p2pCompatibility = payload.compatibility
        strictStart = payload.strict
        periodicHeartbeat = payload.heartbeat
        heartbeatInterval = NiuHeartbeatInterval(rawValue: payload.heartbeatInterval) ?? .second3
        heartbeatTimeout = NiuHeartbeatTimeout(rawValue: payload.heartbeatTimeout) ?? .off
        idleHeartbeatCompat = payload.idleHeartbeat
        responseLogging = record.responseLogging
        transport.dashboard = record.dashboardInterop ?? NiuDashboardInterop()
        transport.idleHeartbeatWriteIntervalOverride = nil
        transport.nxDirectStartupPolicy = NiuNXDirectStartupPolicy(rawValue: record.nxDirectStartupPolicyRaw) ?? .compatible
        advanced.adaptiveFragmentPacing = payload.adaptive
        advanced.linkWatchdogReconnect = payload.watchdog
        advanced.staticRefreshInterval = NiuStaticRefreshInterval(rawValue: payload.staticSeconds) ?? .off
        advanced.staticRefreshEffect = NiuCustomPresetModelMapping.effect(for: payload.style)
        advanced.showBreathingRing = payload.glow
        advanced.encodingStrategy1_5_44 = payload.encoding
        advanced.activeDelayEnabled = payload.delayEnabled
        advanced.activeDelayTenths = NiuActiveDelayPolicy.clampedTenths(payload.delayTenths)
        // `backgroundLocationKeepAlive` / `autoUseCurrentWiFi` 属于本机私有设置，不从配置文件覆盖。
        aspectCompensation = NiuAspectCompensation(
            isEnabled: record.aspectEnabled,
            horizontalPercent: record.aspectHorizontalPercent,
            verticalPercent: record.aspectVerticalPercent)
        // 源画布倍率不进入自定义配置结构，按应用后的最终车型/预设与分辨率读取本机偏好。
        sourceCanvasScale = NiuSourceCanvasScaleStore.load(
            preset: preset, model: model, resolution: resolution, defaults: defaults)
    }

    mutating func updateInterop(for mode: NiuWifiLinkMode, _ change: (inout NiuVideoSettings) -> Void) {
        guard mode == .instrumentWiFi else { change(&self); return }
        var effective = adapted(for: mode, dashboardAP: false)
        change(&effective)
        transport.dashboard = NiuDashboardInterop(
            strictStart: effective.strictStart, periodicHeartbeat: effective.periodicHeartbeat,
            heartbeatInterval: effective.heartbeatInterval, heartbeatTimeout: effective.heartbeatTimeout,
            idleHeartbeatCompat: effective.idleHeartbeatCompat, responseLogging: effective.responseLogging,
            crc16: effective.checksum == .crc16)
    }

    func adapted(for linkMode: NiuWifiLinkMode, dashboardAP: Bool = NiuDashboardAP.selected()) -> NiuVideoSettings {
        var copy = self
        copy.transport = transport.adapted(for: linkMode, model: model, dashboardAP: dashboardAP)
        if linkMode == .instrumentWiFi && dashboardAP && !advanced.frames.latency.keepAlive {
            copy.periodicHeartbeat = false
            copy.heartbeatTimeout = .off
        }
        if linkMode == .instrumentWiFi {
            copy.format = dashboardAP ? .timestampCountdown : .countdown
            copy.checksum = (dashboardAP || transport.dashboard.effective.crc16) ? .crc16 : .zero
        }
        return copy
    }

    /// 当前会话是否启用 Wi-Fi（仅 Wi-Fi 直连 P2P 且该车型范围显式开启）。
    func usesP2PCompatibility(for linkMode: NiuWifiLinkMode) -> Bool {
        p2pCompatibility &&
            NiuP2PCompatibility.applies(model: model, linkMode: linkMode)
    }

    /// 设置摘要用它判断当前会话是否被 NX 旧直连策略覆盖（不写回存档）；
    /// Wi-Fi优先，不能再被 NX 时间戳/CRC 或旧策略覆盖。
    func usesNXDirectP2PProfile(for linkMode: NiuWifiLinkMode) -> Bool {
        !usesP2PCompatibility(for: linkMode) &&
            NiuTransportSettings.usesNXDirectP2PProfile(for: linkMode, model: model)
    }

    var strictStart: Bool {
        get { transport.strictStart }
        set { transport.strictStart = newValue }
    }
    var periodicHeartbeat: Bool {
        get { transport.periodicHeartbeat }
        set { transport.periodicHeartbeat = newValue }
    }
    var heartbeatInterval: NiuHeartbeatInterval {
        get { transport.heartbeatInterval }
        set { transport.heartbeatInterval = newValue }
    }
    var heartbeatTimeout: NiuHeartbeatTimeout {
        get { transport.heartbeatTimeout }
        set { transport.heartbeatTimeout = newValue }
    }
    var responseLogging: Bool {
        get { transport.responseLogging }
        set { transport.responseLogging = newValue }
    }
    var idleHeartbeatCompat: Bool {
        get { transport.idleHeartbeatCompat }
        set { transport.idleHeartbeatCompat = newValue }
    }

    private static let frameRateKey = "niuVideo.frameRate"
    private static let qualityKey = "niuVideo.quality"
    private static let bitrateKey = "niuVideo.bitrate"
    private static let sourceFrameRateKey = "niuVideo.sourceFrameRate"
    private static let fragmentedWriteKey = "niuVideo.fragmentedWrite"
    private static let fragmentDelayKey = "niuVideo.fragmentDelay"
    private static let autoRefreshMillisecondsKey = "niuVideo.autoRefreshMs"
    private static let legacyAutoRefreshKey = "niuVideo.autoRefresh"
    private static let refreshAfterMotionKey = "niuVideo.refreshAfterMotion"
    private static let recommendedDefaultsKey = "niuVideo.recommendedDefaults.1_5_31"
    private static let keyframeIntervalKey = "niuVideo.keyframeInterval"
    static func setPhoneLowBitrate(_ enabled: Bool) { UserDefaults.standard.set(enabled, forKey: phoneLowBitrateKey) }
    private static let phoneLowBitrateKey = "niuVideo.phoneHotspotLowBitrateAdaptive"
    private static let spsLevelKey = "niuVideo.spsLevel"
    private static let checksumKey = "niuVideo.fragmentChecksum"
    private static let independentDefaultsKey = "niuVideo.independentDefaults.1_5_32"
    private static let nx2025TransportMigrationKey = "niuVideo.nx2025TransportDefaults.1_5_44"
    private static let knownKeys = [
        NiuPresetStore.key, NiuModelStore.key, NiuModelStore.migrationKey,
        "niuVideo.width", "niuVideo.height", frameRateKey, qualityKey,
        bitrateKey, sourceFrameRateKey, fragmentedWriteKey, fragmentDelayKey,
        autoRefreshMillisecondsKey, legacyAutoRefreshKey, refreshAfterMotionKey, recommendedDefaultsKey,
        keyframeIntervalKey, phoneLowBitrateKey, spsLevelKey, NiuKeyframeSendPolicy.mergeDefaultsKey,
        NiuFragmentFormatStore.key, checksumKey, independentDefaultsKey,
        nx2025TransportMigrationKey
    ] + NiuTransportSettings.keys + [NiuTransportSettings.nxProDefaultsMigrationKey, NiuTransportSettings.nxProFormatMigrationKey, NiuTransportSettings.nxProV8MigrationKey, NiuTransportSettings.nxProV9MigrationKey, NiuTransportSettings.nxProV10MigrationKey, NiuTransportSettings.nxProV11MigrationKey, NiuTransportSettings.nxProV12MigrationKey, NiuTransportSettings.nxProV13MigrationKey, NiuTransportSettings.nxProV15MigrationKey]

    /// 当前有效设置：基础存档之上叠加本机选中的自定义配置（不写回/污染基础内置存档）。
    static func load(defaults: UserDefaults = .standard) -> NiuVideoSettings {
        // v12 标记须在 loadBase 写标记前判断：自定义预设叠加在 loadBase 之后，
        // 其旧 dashboard 存档（心跳/回包关）会再次覆盖迁移结果。
        let needsNXProV12Migration = defaults.object(
            forKey: NiuTransportSettings.nxProV12MigrationKey) == nil
        let needsNXProV13Migration = defaults.object(
            forKey: NiuTransportSettings.nxProV13MigrationKey) == nil
        let needsNXProV15Migration = defaults.object(
            forKey: NiuTransportSettings.nxProV15MigrationKey) == nil
        let needsNXProV16Migration = defaults.object(
            forKey: NiuTransportSettings.nxProV16MigrationKey) == nil
        var settings = loadBase(defaults: defaults)
        if let record = NiuCustomPresetStore.activeRecord(defaults: defaults) {
            settings.applyCustomPreset(record, defaults: defaults)
        }
        if needsNXProV12Migration || needsNXProV13Migration {
            // 与 loadBase 内 v12/v13 迁移同一套参数，叠加后再强制一次；
            // 取消选中自定义预设（记录保留），防下次加载旧值覆盖回来。
            settings.preset = .nxPro2025
            settings.model = .nxPro2025
            settings.resolution = .w800
            settings.frameRate = .fps20
            settings.sourceFrameRate = .fps30
            settings.bitrateLimit = .mbps1
            settings.keyframeInterval = .second1
            settings.format = .countdown
            settings.checksum = .crc16
            settings.spsLevel = .auto
            settings.autoRefresh = .off
            settings.aspectCompensation = .disabled
            settings.transport.applyNXProDefaults()
            NiuCustomPresetStore.setSelectedID(nil, defaults: defaults)
            var link = NiuWifiLinkSettings.load(defaults: defaults)
            link.select(mode: .instrumentWiFi)
            link.saveMode(defaults: defaults)
            defaults.set(true, forKey: NiuTransportSettings.nxProV12MigrationKey)
            defaults.set(true, forKey: NiuTransportSettings.nxProV13MigrationKey)
            settings.save(defaults: defaults)
        }
        if needsNXProV15Migration {
            // v15 上游已验证整套，自定义预设叠加后再强制一次并取消选中。
            settings.preset = .nxPro2025
            settings.model = .nxPro2025
            settings.resolution = .w336
            settings.frameRate = .fps60
            settings.sourceFrameRate = .fps60
            settings.bitrateLimit = .mbps6
            settings.quality = .extreme
            settings.keyframeInterval = .second1
            settings.format = .timestampCountdown
            settings.checksum = .crc16
            settings.spsLevel = .auto
            settings.autoRefresh = .ms3000
            settings.refreshAfterMotion = false
            settings.fragmentedWrite = true
            settings.fragmentDelayMs = 1
            settings.mergeKeyframeParameterSets = false
            settings.aspectCompensation = .disabled
            settings.transport.applyNXProDefaults()
            NiuCustomPresetStore.setSelectedID(nil, defaults: defaults)
            var link = NiuWifiLinkSettings.load(defaults: defaults)
            link.select(mode: .instrumentWiFi)
            link.saveMode(defaults: defaults)
            NiuDashboardAP.setSelected(true, defaults: defaults)
            defaults.set(true, forKey: NiuTransportSettings.nxProV15MigrationKey)
            settings.save(defaults: defaults)
        }
        if needsNXProV16Migration {
            // v16 稳定版：协议整套不变（兼容 Wi-Fi/800×336/时间戳倒计数/
            // CRC16/严格 06/07），只降负载——v15 实车出画后 30–90 秒仪表
            // 停收写超时、热点掉线。30 FPS/源 30/2 Mbps、关自动刷新、GOP 2 秒。
            settings.preset = .nxPro2025
            settings.model = .nxPro2025
            settings.resolution = .w336
            settings.frameRate = .fps30
            settings.sourceFrameRate = .fps30
            settings.bitrateLimit = .mbps2
            settings.keyframeInterval = .second2
            settings.format = .timestampCountdown
            settings.checksum = .crc16
            settings.spsLevel = .auto
            settings.autoRefresh = .off
            settings.refreshAfterMotion = false
            settings.fragmentedWrite = true
            settings.fragmentDelayMs = 1
            settings.mergeKeyframeParameterSets = false
            settings.aspectCompensation = .disabled
            settings.transport.applyNXProDefaults()
            NiuCustomPresetStore.setSelectedID(nil, defaults: defaults)
            var link = NiuWifiLinkSettings.load(defaults: defaults)
            link.select(mode: .instrumentWiFi)
            link.saveMode(defaults: defaults)
            NiuDashboardAP.setSelected(true, defaults: defaults)
            defaults.set(true, forKey: NiuTransportSettings.nxProV16MigrationKey)
            settings.save(defaults: defaults)
        }
        settings.fxDashboardStrict = defaults.bool(forKey: fxDashboardStrictKey)
        return settings
    }

    /// 基础（内置/手动）存档读取；不叠加自定义配置。供初始化、内置选择、私有设置迁移使用。
    static func loadBase(defaults: UserDefaults = .standard) -> NiuVideoSettings {
        // 只有完全没有 NIU 设置键的全新安装才写入新默认值；已有 width/frameRate 等一律保留。
        guard knownKeys.contains(where: { defaults.object(forKey: $0) != nil })
                || NiuAspectCompensationStore.hasAnyStoredValue(defaults: defaults)
                || NiuP2PCompatibilityStore.hasAnyStoredValue(defaults: defaults)
                || NiuAdvancedProjectionStore.hasAnyStoredValue(defaults: defaults) else {
            var settings = NiuVideoSettings()
            settings.preset = .custom
            NiuPresetStore.beginFirstSelection(defaults: defaults)
            settings.save(defaults: defaults)
            return settings
        }
        var settings = NiuVideoSettings()
        let storedResolution = NiuResolution.load(defaults: defaults)
        let hasStoredResolution = defaults.object(forKey: "niuVideo.width") != nil
        let presetLoad = NiuPresetStore.loadResult(defaults: defaults, resolution: storedResolution)
        settings.preset = presetLoad.preset
        // 显式车型身份与分辨率分开；旧 800×480 + P2P 存档在缺失身份时迁移为 NX。
        settings.model = NiuModelStore.resolve(defaults: defaults, preset: settings.preset,
                                               linkMode: NiuWifiLinkSettings.load(defaults: defaults).mode)
        let keepsCustomResolution = settings.preset.isExperimentalModel ||
            settings.model?.usesCompatibilityVideoDefaults == true
        if presetLoad.migratedFromTimestampExperimental {
            settings.resolution = .w800
        } else if keepsCustomResolution, hasStoredResolution {
            // 试配车型及兼容车型（NX 风速 Pro / NX Hyper / U3 Pro）可手调尺寸：
            // 已保存的尺寸优先，不被预设尺寸覆盖；缺失时才用建议值。
            settings.resolution = storedResolution
        } else {
            settings.resolution = settings.preset.resolution ?? storedResolution
        }
        settings.mergeKeyframeParameterSets = NiuKeyframeSendPolicy.loadMergeEnabled(
            model: settings.model, defaults: defaults)
        settings.phoneHotspotLowBitrateAdaptive = defaults.bool(forKey: Self.phoneLowBitrateKey)
        settings.aspectCompensation = NiuAspectCompensationStore.load(
            preset: settings.preset, model: settings.model,
            resolution: settings.resolution, defaults: defaults)
        settings.sourceCanvasScale = NiuSourceCanvasScaleStore.load(
            preset: settings.preset, model: settings.model,
            resolution: settings.resolution, defaults: defaults)
        settings.p2pCompatibility = NiuP2PCompatibilityStore.load(
            model: settings.model, preset: settings.preset, defaults: defaults)
        settings.advanced = NiuAdvancedProjectionStore.load(
            model: settings.model, preset: settings.preset, defaults: defaults)
        // 缺失键回退：标准四尺寸 60 FPS / 6 Mbps，试配车型按各自 modelTransportDefaults，
        // NX 风速 Pro 默认 GOP 1 秒，NX Hyper 和 U3 Pro 为 2 秒，均为 60 / 源 60 / 6 Mbps；
        // 已保存的显式选择随后覆盖。
        let effectiveModelDefaults = settings.model?.modelTransportDefaults
            ?? settings.preset.modelTransportDefaults
        if let modelDefaults = effectiveModelDefaults {
            settings.frameRate = NiuFrameRate(rawValue: modelDefaults.frameRate) ?? settings.frameRate
            settings.bitrateLimit = NiuBitrate(rawValue: modelDefaults.bitrateMbps) ?? settings.bitrateLimit
            settings.sourceFrameRate = NiuSourceFrameRate(rawValue: modelDefaults.sourceFrameRate) ?? settings.sourceFrameRate
            settings.keyframeInterval = NiuKeyframeInterval(rawValue: modelDefaults.keyframeIntervalSeconds)
                ?? settings.keyframeInterval
        } else if let presetDefaults = settings.preset.standardVideoDefaults {
            settings.frameRate = NiuFrameRate(rawValue: presetDefaults.frameRate) ?? settings.frameRate
            settings.bitrateLimit = NiuBitrate(rawValue: presetDefaults.bitrateMbps) ?? settings.bitrateLimit
        } else {
            settings.frameRate = .fps60
            settings.bitrateLimit = .mbps6
        }
        if defaults.object(forKey: frameRateKey) != nil,
           let rate = NiuFrameRate(rawValue: defaults.integer(forKey: frameRateKey)) { settings.frameRate = rate }
        if defaults.object(forKey: qualityKey) != nil,
           let quality = NiuQuality(rawValue: defaults.integer(forKey: qualityKey)) { settings.quality = quality }
        if defaults.object(forKey: bitrateKey) != nil,
           let bitrate = NiuBitrate(rawValue: defaults.integer(forKey: bitrateKey)) { settings.bitrateLimit = bitrate }
        // 旧 2025 实验档迁移到自定义 800×480：缺少帧率/码率时沿用该档的 15 FPS / 1 Mbps。
        if presetLoad.migratedFromTimestampExperimental {
            if defaults.object(forKey: frameRateKey) == nil { settings.frameRate = .fps15 }
            if defaults.object(forKey: bitrateKey) == nil { settings.bitrateLimit = .mbps1 }
        }
        if defaults.object(forKey: sourceFrameRateKey) != nil,
           let source = NiuSourceFrameRate(rawValue: defaults.integer(forKey: sourceFrameRateKey)) { settings.sourceFrameRate = source }
        let defaultChecksum: NiuFragmentChecksum = .crc16
        settings.loadPacketPreferences(defaults: defaults, defaultChecksum: defaultChecksum)
        if defaults.object(forKey: refreshAfterMotionKey) != nil {
            settings.refreshAfterMotion = defaults.bool(forKey: refreshAfterMotionKey)
        }
        if defaults.object(forKey: autoRefreshMillisecondsKey) != nil,
           let refresh = NiuAutoRefresh(rawValue: defaults.integer(forKey: autoRefreshMillisecondsKey)) {
            settings.autoRefresh = refresh
        } else if defaults.object(forKey: legacyAutoRefreshKey) != nil {
            // 1.5.1 存的是秒；迁移到毫秒档。
            let seconds = defaults.integer(forKey: legacyAutoRefreshKey)
            if seconds > 0, let refresh = NiuAutoRefresh(rawValue: seconds * 1000) { settings.autoRefresh = refresh }
        }
        // 独立设置：显式存档优先，缺失时用默认值（1 秒 / 自动 / CRC16 / 倒计数）。
        if defaults.object(forKey: keyframeIntervalKey) != nil,
           let interval = NiuKeyframeInterval(rawValue: defaults.integer(forKey: keyframeIntervalKey)) {
            settings.keyframeInterval = interval
        }
        // 格式缺失时：试配车型默认时间戳＋倒计数，兼容车型默认倒计数，其余保持倒计数；
        // 显式存档优先。
        if defaults.object(forKey: NiuFragmentFormatStore.key) == nil,
           let modelDefaults = effectiveModelDefaults {
            settings.format = modelDefaults.format
        } else {
            settings.format = NiuFragmentFormatStore.load(defaults: defaults)
        }
        // Shared 2025 profile: NX Pro 2025 and FX Pro 2025 keep separate packet
        // preference keys for user customizations, with the same auto SPS default.
        settings.transport = NiuTransportSettings.load(defaults: defaults)
        // Migrate only the former built-in defaults. Keep custom transport settings.
        if !defaults.bool(forKey: "niuVideo.phoneDefaultsV2"),
           let model = settings.model, model.usesPhoneHotspotCompatibility, settings.preset == model.preset,
           let profile = effectiveModelDefaults {
            let oldStock = settings.periodicHeartbeat && !settings.idleHeartbeatCompat &&
                settings.heartbeatInterval == .second3 &&
                settings.heartbeatTimeout.rawValue == profile.heartbeatTimeoutSeconds &&
                settings.responseLogging == (model == .nxPro2025 || model == .fxPro2025)
            if oldStock || defaults.object(forKey: NiuTransportSettings.responseLoggingKey) == nil {
                if oldStock { settings.periodicHeartbeat = false }
                settings.responseLogging = profile.responseLogging
                settings.transport.save(defaults: defaults)
            }
            defaults.set(true, forKey: "niuVideo.phoneDefaultsV2")
        }
        if defaults.object(forKey: Self.nx2025TransportMigrationKey) == nil {
            let migrated = Self.migrateUnmodifiedNx2025OldStock(&settings, defaults: defaults)
            defaults.set(true, forKey: Self.nx2025TransportMigrationKey)
            if migrated {
                settings.save(defaults: defaults)
            }
        }
        // NX Pro 旧存档一次性迁移：旧预设默认存下了严格确认开/心跳关/回包关/
        // 时间戳＋倒计数，与现预设默认（关严格/开 3 秒心跳/开回包/倒计数）相反，
        // 且运行中开关不可改。只迁移一次并立即存档，之后手动改动保留。
        let needsNXProMigration = (settings.preset == .nxPro2025 || settings.model == .nxPro2025)
            && defaults.object(forKey: NiuTransportSettings.nxProDefaultsMigrationKey) == nil
        if needsNXProMigration {
            settings.transport.applyNXProDefaults()
            settings.format = .timestampCountdown
        }
        // v7 一次性迁移：NX Pro 改回时间戳＋倒计数，SPS/PPS 独立发送；
        // v6 用 countdown 标准格式帧已发出但仪表黑屏。之后手动改动保留。
        let needsNXProFormatMigration = (settings.preset == .nxPro2025 || settings.model == .nxPro2025)
            && defaults.object(forKey: NiuTransportSettings.nxProFormatMigrationKey) == nil
        if needsNXProFormatMigration {
            settings.format = .timestampCountdown
        }
        // v8 一次性迁移（无条件）：v7 实车日志存档是 1280×520/60FPS/6Mbps，
        // 不是 NX Pro 预设，v7 迁移被预设门控挡住没触发，仪表 TCP 发送超时黑屏。
        // 强制切 NX Pro 预设全套参数 + SPS 2.2，之后手动改动保留。分片保持标准倒计数：
        // v7 时间戳格式仪表零回包、TCP 写入阻塞、不切投屏界面；v6 倒计数仪表回包并收帧。
        let needsNXProV8Migration = defaults.object(forKey: NiuTransportSettings.nxProV8MigrationKey) == nil
        if needsNXProV8Migration {
            settings.preset = .nxPro2025
            settings.model = .nxPro2025
            settings.resolution = .w800
            settings.frameRate = .fps20
            settings.sourceFrameRate = .fps30
            settings.bitrateLimit = .mbps2
            settings.keyframeInterval = .second1
            settings.format = .countdown
            settings.spsLevel = .level22
            settings.aspectCompensation = .disabled
            settings.transport.applyNXProDefaults()
        }
        // v9 一次性迁移（无条件，合并上游 1.2.1 后）：上游把 NX Pro 2025 改为手机热点
        // 800×336/60 FPS/6 Mbps/时间戳＋倒计数/严格开/回包关，且带旧存档迁移；本 fork
        // 实车调校相反（仪表 Wi-Fi 800×480/20 FPS/2 Mbps/countdown/SPS 2.2/关严格/
        // 3 秒心跳/回包开）。无论 v8 是否已触发，首次加载上游合并版都强制恢复全套参数
        // 并把连接方式切回仪表 Wi-Fi，之后手动改动保留。
        let needsNXProV9Migration = defaults.object(forKey: NiuTransportSettings.nxProV9MigrationKey) == nil
        if needsNXProV9Migration {
            settings.preset = .nxPro2025
            settings.model = .nxPro2025
            settings.resolution = .w800
            settings.frameRate = .fps20
            settings.sourceFrameRate = .fps30
            settings.bitrateLimit = .mbps2
            settings.keyframeInterval = .second1
            settings.format = .countdown
            settings.spsLevel = .level22
            settings.aspectCompensation = .disabled
            settings.transport.applyNXProDefaults()
            var link = NiuWifiLinkSettings.load(defaults: defaults)
            link.select(mode: .instrumentWiFi)
            link.saveMode(defaults: defaults)
            defaults.set(true, forKey: NiuTransportSettings.nxProV9MigrationKey)
        }
        // v10 一次性迁移（无条件）：v8 日志 9a243804 仪表零回包、TCP 发送超时，
        // SPS 2.2 改写使仪表不消费；恢复 v6 的 SPS 自动，码率 2→1 Mbps。
        let needsNXProV10Migration = defaults.object(forKey: NiuTransportSettings.nxProV10MigrationKey) == nil
        if needsNXProV10Migration {
            settings.preset = .nxPro2025
            settings.model = .nxPro2025
            settings.resolution = .w800
            settings.frameRate = .fps20
            settings.sourceFrameRate = .fps30
            settings.bitrateLimit = .mbps1
            settings.keyframeInterval = .second1
            settings.format = .countdown
            settings.spsLevel = .auto
            settings.aspectCompensation = .disabled
            settings.transport.applyNXProDefaults()
            var link = NiuWifiLinkSettings.load(defaults: defaults)
            link.select(mode: .instrumentWiFi)
            link.saveMode(defaults: defaults)
            defaults.set(true, forKey: NiuTransportSettings.nxProV10MigrationKey)
        }
        // v11 一次性迁移（无条件）：v10 实车 11:53 会话发 5496 帧约 6.5 分钟仪表
        // 不出画、全文零回包，自动刷新每约 3 秒请求关键帧并重建编码器（135 次、
        // IDR 最大 104KB）。单变量关自动刷新，其余强制恢复 v10 全套（仪表 Wi-Fi
        // 800×480/20 FPS/1 Mbps/countdown/SPS 自动/关严格/3 秒心跳/回包开），
        // 之后手动改动保留。
        let needsNXProV11Migration = defaults.object(forKey: NiuTransportSettings.nxProV11MigrationKey) == nil
        if needsNXProV11Migration {
            settings.preset = .nxPro2025
            settings.model = .nxPro2025
            settings.resolution = .w800
            settings.frameRate = .fps20
            settings.sourceFrameRate = .fps30
            settings.bitrateLimit = .mbps1
            settings.keyframeInterval = .second1
            settings.format = .countdown
            settings.spsLevel = .auto
            settings.autoRefresh = .off
            settings.aspectCompensation = .disabled
            settings.transport.applyNXProDefaults()
            var link = NiuWifiLinkSettings.load(defaults: defaults)
            link.select(mode: .instrumentWiFi)
            link.saveMode(defaults: defaults)
            defaults.set(true, forKey: NiuTransportSettings.nxProV11MigrationKey)
        }
        // v12 一次性迁移（无条件）：v11 实车 12:58 会话设置 heartbeat=false
        // responseLogging=false，iOS 未连控制连接、无首帧（心跳关未必是该次
        // 失败根因，不作断言）。根因是 applyNXProDefaults 旧版只写顶层，
        // 仪表 Wi-Fi adapted() 读 dashboard 旧存档覆盖。现 applyNXProDefaults
        // 同步写 dashboard；本迁移强制恢复 v11 全套参数（仪表 Wi-Fi 800×480/
        // 20 FPS/源30/1 Mbps/countdown/SPS 自动/关严格/3 秒心跳/回包开/
        // autoRefresh 关），之后手动改动保留。load() 叠加自定义预设后还会
        // 再强制一次并取消选中，防旧预设覆盖。
        let needsNXProV12Migration = defaults.object(forKey: NiuTransportSettings.nxProV12MigrationKey) == nil
        if needsNXProV12Migration {
            settings.preset = .nxPro2025
            settings.model = .nxPro2025
            settings.resolution = .w800
            settings.frameRate = .fps20
            settings.sourceFrameRate = .fps30
            settings.bitrateLimit = .mbps1
            settings.keyframeInterval = .second1
            settings.format = .countdown
            settings.spsLevel = .auto
            settings.autoRefresh = .off
            settings.aspectCompensation = .disabled
            settings.transport.applyNXProDefaults()
            var link = NiuWifiLinkSettings.load(defaults: defaults)
            link.select(mode: .instrumentWiFi)
            link.saveMode(defaults: defaults)
            defaults.set(true, forKey: NiuTransportSettings.nxProV12MigrationKey)
        }
        // v13 一次性迁移（无条件）：v12 实车 17:06 会话 heartbeat=true
        // responseLogging=true、仪表回 06/07+06/09、发送 1172 帧仍黑屏；
        // 15:02 设置截图分片校验 0000，dashboard.crc16 旧存档 false 未被
        // 任何迁移强制。单变量改 CRC16（倒计数默认校验），其余 v12 全套
        // 参数不变，之后手动改动保留。
        let needsNXProV13Migration = defaults.object(forKey: NiuTransportSettings.nxProV13MigrationKey) == nil
        if needsNXProV13Migration {
            settings.preset = .nxPro2025
            settings.model = .nxPro2025
            settings.resolution = .w800
            settings.frameRate = .fps20
            settings.sourceFrameRate = .fps30
            settings.bitrateLimit = .mbps1
            settings.keyframeInterval = .second1
            settings.format = .countdown
            settings.checksum = .crc16
            settings.spsLevel = .auto
            settings.autoRefresh = .off
            settings.aspectCompensation = .disabled
            settings.transport.applyNXProDefaults()
            var link = NiuWifiLinkSettings.load(defaults: defaults)
            link.select(mode: .instrumentWiFi)
            link.saveMode(defaults: defaults)
            defaults.set(true, forKey: NiuTransportSettings.nxProV13MigrationKey)
        }
        // v15 一次性迁移（无条件）：改走上游已验证整套——兼容 Wi-Fi
        // （dashboardAP）、800×336、60 FPS/源 60/6 Mbps、时间戳＋倒计数、
        // CRC16、SPS auto、严格等 06/07 后分发 SPS/PPS。之后手动改动保留。
        let needsNXProV15Migration = defaults.object(forKey: NiuTransportSettings.nxProV15MigrationKey) == nil
        if needsNXProV15Migration {
            settings.preset = .nxPro2025
            settings.model = .nxPro2025
            settings.resolution = .w336
            settings.frameRate = .fps60
            settings.sourceFrameRate = .fps60
            settings.bitrateLimit = .mbps6
            settings.quality = .extreme
            settings.keyframeInterval = .second1
            settings.format = .timestampCountdown
            settings.checksum = .crc16
            settings.spsLevel = .auto
            settings.autoRefresh = .ms3000
            settings.refreshAfterMotion = false
            settings.fragmentedWrite = true
            settings.fragmentDelayMs = 1
            settings.mergeKeyframeParameterSets = false
            settings.aspectCompensation = .disabled
            settings.transport.applyNXProDefaults()
            NiuCustomPresetStore.setSelectedID(nil, defaults: defaults)
            var link = NiuWifiLinkSettings.load(defaults: defaults)
            link.select(mode: .instrumentWiFi)
            link.saveMode(defaults: defaults)
            NiuDashboardAP.setSelected(true, defaults: defaults)
            defaults.set(true, forKey: NiuTransportSettings.nxProV15MigrationKey)
        }
        // v16 一次性迁移（无条件）：v15 兼容整套已出画但 30–90 秒后仪表
        // 停收、热点掉线、重启未确认热点。协议不变，降负载 30 FPS/源30/
        // 2 Mbps、关自动刷新、GOP 2 秒，强制兼容 Wi-Fi。
        let needsNXProV16Migration = defaults.object(forKey: NiuTransportSettings.nxProV16MigrationKey) == nil
        if needsNXProV16Migration {
            settings.preset = .nxPro2025
            settings.model = .nxPro2025
            settings.resolution = .w336
            settings.frameRate = .fps30
            settings.sourceFrameRate = .fps30
            settings.bitrateLimit = .mbps2
            settings.keyframeInterval = .second2
            settings.format = .timestampCountdown
            settings.checksum = .crc16
            settings.spsLevel = .auto
            settings.autoRefresh = .off
            settings.refreshAfterMotion = false
            settings.fragmentedWrite = true
            settings.fragmentDelayMs = 1
            settings.mergeKeyframeParameterSets = false
            settings.aspectCompensation = .disabled
            settings.transport.applyNXProDefaults()
            NiuCustomPresetStore.setSelectedID(nil, defaults: defaults)
            var link = NiuWifiLinkSettings.load(defaults: defaults)
            link.select(mode: .instrumentWiFi)
            link.saveMode(defaults: defaults)
            NiuDashboardAP.setSelected(true, defaults: defaults)
            defaults.set(true, forKey: NiuTransportSettings.nxProV16MigrationKey)
        }
        // 1.5.32 首次加载旧存档：保留旧 NX 的自定义尺寸、校验和 SPS 声明作为独立初始值。
        let isFirstIndependentLoad = defaults.object(forKey: independentDefaultsKey) == nil
        if presetLoad.migratedFromLegacyNX {
            if defaults.object(forKey: checksumKey) == nil { settings.checksum = .zero }
            if defaults.object(forKey: spsLevelKey) == nil {
                if settings.resolution.isLegacyNXPreset {
                    settings.spsLevel = NiuSPSLevel.legacyInitialLevel(width: settings.resolution.width,
                                                                       height: settings.resolution.height,
                                                                       frameRate: settings.effectiveFrameRate)
                } else {
                    settings.spsLevel = .auto
                }
            }
            DisplayViewArea.migrateLegacyNIUMargins(to: settings.resolution, defaults: defaults)
        } else if isFirstIndependentLoad, settings.preset == .custom,
                  !presetLoad.migratedFromTimestampExperimental,
                  defaults.object(forKey: checksumKey) == nil {
            // 1.5.31 的自定义尺寸一直写 00 00 校验；升级时保留该行为作为初始值。
            // 时间戳实验档迁移不适用：首次切回倒计数应保持默认 CRC16。
            settings.checksum = .zero
        }
        // 旧 2025 实验档迁移：固定 800×480、时间戳＋字节偏移格式，并复制实验档边距。
        if presetLoad.migratedFromTimestampExperimental {
            if defaults.object(forKey: NiuFragmentFormatStore.key) == nil {
                settings.format = .timestampOffset
            }
            DisplayViewArea.migrateTimestampExperimentalMargins(to: settings.resolution, defaults: defaults)
        }
        if needsNXProMigration || needsNXProFormatMigration || needsNXProV8Migration || needsNXProV9Migration || needsNXProV10Migration || needsNXProV11Migration || needsNXProV12Migration || needsNXProV13Migration || needsNXProV15Migration || needsNXProV16Migration || isFirstIndependentLoad || presetLoad.migratedFromLegacyNX || presetLoad.migratedFromTimestampExperimental {
            settings.save(defaults: defaults)
        }
        return settings
    }

    // Keep the 2025 model packet choices separate from previously saved manual settings.
    private func packetKey(_ key: String) -> String {
        if model == .fxPro2025 { return key + ".fxPro2025" }
        return model == .nxPro2025 ? key + ".nxPro2025" : key
    }

    mutating func loadPacketPreferences(defaults: UserDefaults = .standard,
                                        defaultChecksum: NiuFragmentChecksum = .crc16) {
        fragmentedWrite = defaults.object(forKey: packetKey(Self.fragmentedWriteKey)) as? Bool ?? true
        fragmentDelayMs = max(0, defaults.object(forKey: packetKey(Self.fragmentDelayKey)) as? Int ?? 1)
        let level = defaults.object(forKey: packetKey(Self.spsLevelKey)) as? Int
        spsLevel = level.flatMap(NiuSPSLevel.init(rawValue:)) ?? .auto
        let savedChecksum = defaults.object(forKey: packetKey(Self.checksumKey)) as? Int
        checksum = savedChecksum.flatMap(NiuFragmentChecksum.init(rawValue:)) ?? defaultChecksum
    }

    /// Migrates only an exact unmodified stock NX Pro 2025 standard profile from
    /// the previous restore (800×480 / 20 FPS / 2 Mbps / manual dashboard Wi-Fi)
    /// or the earlier 2025 experimental stock (800×336 / 15 FPS / 1 Mbps), to
    /// the shared NX/FX 2025 defaults. Any custom value or snapshot is preserved.
    private static func migrateUnmodifiedNx2025OldStock(_ settings: inout NiuVideoSettings,
                                                        defaults: UserDefaults) -> Bool {
        guard settings.model == .nxPro2025, settings.preset == .nxPro2025,
              settings.quality == .extreme, settings.keyframeInterval == .second1,
              settings.autoRefresh == .ms3000, settings.refreshAfterMotion,
              settings.fragmentedWrite, settings.fragmentDelayMs == 1,
              settings.checksum == .crc16, settings.format == .timestampCountdown,
              settings.sourceFrameRate == .fps30, settings.spsLevel == .level31,
              !settings.mergeKeyframeParameterSets,
              settings.aspectCompensation == .disabled,
              settings.transport == NiuTransportSettings(
                strictStart: true, periodicHeartbeat: false,
                heartbeatInterval: .second3, heartbeatTimeout: .off,
                responseLogging: false, idleHeartbeatCompat: false)
        else { return false }
        let previousRestoreStock = settings.resolution == .w800 &&
            settings.frameRate == .fps20 && settings.bitrateLimit == .mbps2
        let originalExperimentalStock = settings.resolution == .w336 &&
            settings.frameRate == .fps15 && settings.bitrateLimit == .mbps1
        guard previousRestoreStock || originalExperimentalStock else { return false }
        settings.resolution = .w336
        settings.frameRate = .fps60
        settings.bitrateLimit = .mbps6
        settings.sourceFrameRate = .fps60
        settings.keyframeInterval = .second1
        settings.spsLevel = .auto
        settings.format = .timestampCountdown
        settings.checksum = .crc16
        settings.fragmentedWrite = true
        settings.fragmentDelayMs = 1
        settings.autoRefresh = .ms3000
        settings.refreshAfterMotion = false
        settings.quality = .extreme
        settings.mergeKeyframeParameterSets = false
        settings.strictStart = true
        settings.periodicHeartbeat = false
        settings.heartbeatInterval = .second3
        settings.heartbeatTimeout = .second15
        settings.responseLogging = NiuPreset.shared2025ModelTransportDefaults.responseLogging
        settings.idleHeartbeatCompat = false
        settings.aspectCompensation = .disabled
        // Keep manual routes when updating an old video preset.
        let link = NiuWifiLinkSettings.load(defaults: defaults)
        if link.mode == .instrumentWiFi, defaults.object(forKey: NiuWifiLinkSettings.modeKey) == nil {
            NiuDashboardAP.setSelected(true, defaults: defaults)
        }
        return true
    }

    func save(defaults: UserDefaults = .standard) {
        NiuPresetStore.save(preset, defaults: defaults)
        NiuModelStore.save(model, defaults: defaults)
        NiuModelStore.markMigrationComplete(defaults: defaults)
        defaults.set(frameRate.rawValue, forKey: Self.frameRateKey)
        // 试配车型与兼容车型允许编辑尺寸，保存实际尺寸；固定预设仍以预设尺寸为准。
        let keepsEditableResolution = preset.isExperimentalModel ||
            model?.usesCompatibilityVideoDefaults == true
        let storedResolution = keepsEditableResolution ? resolution : (preset.resolution ?? resolution)
        storedResolution.save(defaults: defaults)
        defaults.set(quality.rawValue, forKey: Self.qualityKey)
        defaults.set(bitrateLimit.rawValue, forKey: Self.bitrateKey)
        defaults.set(sourceFrameRate.rawValue, forKey: Self.sourceFrameRateKey)
        defaults.set(fragmentedWrite, forKey: packetKey(Self.fragmentedWriteKey))
        defaults.set(fragmentDelayMs, forKey: packetKey(Self.fragmentDelayKey))
        defaults.set(autoRefresh.rawValue, forKey: Self.autoRefreshMillisecondsKey)
        defaults.set(refreshAfterMotion, forKey: Self.refreshAfterMotionKey)
        defaults.set(keyframeInterval.rawValue, forKey: Self.keyframeIntervalKey)
        defaults.set(spsLevel.rawValue, forKey: packetKey(Self.spsLevelKey))
        NiuKeyframeSendPolicy.saveMergeEnabled(mergeKeyframeParameterSets, model: model, defaults: defaults)
        defaults.set(phoneHotspotLowBitrateAdaptive, forKey: Self.phoneLowBitrateKey)
        NiuFragmentFormatStore.save(format, defaults: defaults)
        defaults.set(checksum.rawValue, forKey: packetKey(Self.checksumKey))
        NiuAspectCompensationStore.save(aspectCompensation, preset: preset, model: model,
                                        resolution: resolution, defaults: defaults)
        transport.save(defaults: defaults)
        // 在 NX Pro 上保存即视为已套用现预设默认（含一次性迁移），之后不再迁移覆盖手动改动。
        // v9/v10/v11/v12/v13 标记不在此自动写：只由各自迁移本身写，避免上游旧存档迁移的 save() 抢先标记。
        if preset == .nxPro2025 || model == .nxPro2025 {
            defaults.set(true, forKey: NiuTransportSettings.nxProDefaultsMigrationKey)
            defaults.set(true, forKey: NiuTransportSettings.nxProFormatMigrationKey)
            defaults.set(true, forKey: NiuTransportSettings.nxProV8MigrationKey)
        }
        defaults.set(true, forKey: "niuVideo.phoneDefaultsV2")
        NiuP2PCompatibilityStore.save(p2pCompatibility, model: model, preset: preset, defaults: defaults)
        NiuAdvancedProjectionStore.save(advanced, model: model, preset: preset, defaults: defaults)
        defaults.set(true, forKey: Self.independentDefaultsKey)
        defaults.removeObject(forKey: Self.legacyAutoRefreshKey)
    }

    /// 启动 CarPlay 时解析出的源帧率；源自动档不会把 0 传给编码器、DisplayPlan 或界面。
    var resolvedSourceFPS: Int {
        NiuSourceFrameRateResolver.resolvedSourceFPS(sourceRaw: sourceFrameRate.rawValue,
                                                      outputRaw: frameRate.rawValue)
    }

    /// 源帧率摘要：自动档显示启动时解析出的结果，手动档原样显示。
    var sourceFrameRateSummary: String {
        sourceFrameRate.isAutomatic
            ? CWL("自动（{1} FPS）", [String(resolvedSourceFPS)])
            : "\(resolvedSourceFPS) FPS"
    }

    /// 动态档的有效发送帧率：min(60, 解析后的源帧率)，至少 1；固定档保持原值。
    /// 码率、SPS 等级和编码器配置统一使用它，动态档不会出现 0 FPS 或除零。
    var effectiveFrameRate: Int { frameRate.effectiveFrameRate(resolvedSourceFPS: resolvedSourceFPS) }

    /// 供 planDisplay、摘要、日志与 fittedImage 共用的源布局/缩放协议。
    var aspectGeometry: NiuAspectGeometry {
        NiuAspectGeometry(resolution: resolution, compensation: aspectCompensation,
                          sourceCanvasScale: sourceCanvasScale)
    }

    var bitrate: Int {
        if let explicit = bitrateLimit.bitsPerSecond { return explicit }
        let bits = Double(resolution.width * resolution.height * effectiveFrameRate) * quality.bitsPerPixel
        return max(400_000, min(6_000_000, Int(bits.rounded())))
    }
}

enum NiuProtocol {
    static let port: UInt16 = 11119

    /// 控制帧（含固定校验字节）。
    static let handshake = Data([0x5a, 0xa5, 0x00, 0x0a, 0x05, 0x09, 0x00, 0x00, 0x00, 0x00, 0x01, 0x1c, 0xd3, 0x96])
    static let start = Data([0x5a, 0xa5, 0x00, 0x06, 0x05, 0x07, 0x00, 0x34, 0x68, 0x96])
    static let end = Data([0x5a, 0xa5, 0x00, 0x06, 0x05, 0x08, 0x00, 0x60, 0xb2, 0x96])
}

/// Private device asset shared by local profiles, never attached to exported presets.
struct NiuLocalSticker {
    private let images: [CGImage]
    private static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("niu-bounce.plist")
    }

    static var available: Bool { FileManager.default.fileExists(atPath: url.path) }
    static func remove() throws { try FileManager.default.removeItem(at: url) }

    static func load() -> Self? {
        guard let data = try? Data(contentsOf: url),
              let raw = try? PropertyListDecoder().decode([Data].self, from: data),
              (1...50).contains(raw.count) else { return nil }
        let frames = raw.compactMap { UIImage(data: $0)?.cgImage }
        guard frames.count == raw.count else { return nil }
        return Self(images: frames)
    }

    enum ImportFailure: Error { case invalid }

    static func importFile(_ file: URL) throws {
        let frames: [CGImage]
        if let source = CGImageSourceCreateWithURL(file as CFURL, nil),
           CGImageSourceGetType(source) as String? == UTType.png.identifier {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 320, kCGImageSourceCreateThumbnailWithTransform: true]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw ImportFailure.invalid
            }
            frames = [image]
        } else {
            let asset = AVURLAsset(url: file)
            let duration = asset.duration.seconds
            guard duration.isFinite, duration > 0, duration <= 5 else { throw ImportFailure.invalid }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 320)
            generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 10)
            generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
            frames = try (0..<min(50, Int(ceil(duration * 10)))).map { index in
                try generator.copyCGImage(at: CMTime(value: Int64(index), timescale: 10), actualTime: nil)
            }
        }
        var crop = CGRect.null
        let clean: [CGImage] = try frames.map { image in
            let w = image.width, h = image.height
            guard w > 0, h > 0, w <= 320, h <= 320,
                  let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                  let raw = bitmap.data else { throw ImportFailure.invalid }
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let bytes = raw.assumingMemoryBound(to: UInt8.self)
            let keyGreen = frames.count > 1 || !stride(from: 3, to: 4*w*h, by: 4).contains { bytes[$0] < 250 }
            var left = w, right = -1, top = h, bottom = -1
            for pixel in 0..<(w*h) {
                let i = pixel * 4
                if keyGreen {
                    let r = Int(bytes[i]), g = Int(bytes[i+1]), b = Int(bytes[i+2])
                    let excess = g - max(r, b)
                    if excess > 24 {
                        let alpha = max(0, 255 - (excess - 24) * 5)
                        bytes[i] = UInt8(r * alpha / 255)
                        bytes[i+1] = UInt8(max(r, b) * alpha / 255)
                        bytes[i+2] = UInt8(b * alpha / 255)
                        bytes[i+3] = UInt8(alpha)
                    }
                }
                if bytes[i+3] > 12 {
                    left = min(left, pixel % w)
                    right = max(right, pixel % w)
                    top = min(top, pixel / w)
                    bottom = max(bottom, pixel / w)
                }
            }
            if right >= left {
                crop = crop.union(CGRect(x: left, y: top, width: right-left+1, height: bottom-top+1))
            }
            guard let result = bitmap.makeImage() else { throw ImportFailure.invalid }
            return result
        }
        guard !crop.isNull else { throw ImportFailure.invalid }
        let pngs = try clean.map { image -> Data in
            guard let part = image.cropping(to: crop),
                  let data = UIImage(cgImage: part).pngData() else { throw ImportFailure.invalid }
            return data
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListEncoder().encode(pngs).write(to: url, options: .atomic)
    }

    func layer(in bounds: CGRect, elapsed: Double, options: NiuFrameOptions) -> CIImage {
        let image = images[Int(elapsed * 10) % images.count]
        let scale = min(bounds.width, bounds.height) * CGFloat(options.size) /
            (100 * CGFloat(max(image.width, image.height)))
        let distance = CGFloat(elapsed) * CGFloat(options.speed) * bounds.height / 480
        func bounce(_ span: CGFloat, _ velocity: CGFloat) -> CGFloat {
            guard span > 0 else { return 0 }
            let position = (distance * velocity + span * 0.2).truncatingRemainder(dividingBy: span * 2)
            return span - abs(span - position)
        }
        let dx = bounds.minX + bounce(bounds.width - CGFloat(image.width)*scale, 0.829)
        let dy = bounds.minY + bounce(bounds.height - CGFloat(image.height)*scale, 0.559)
        return CIImage(cgImage: image).transformed(by:
            CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: dx, ty: dy))
    }
}
