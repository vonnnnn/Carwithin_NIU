import CoreImage
import Foundation
import VideoToolbox
import CoreLocation
import UIKit

/// Read only speed from an existing foreground grant. No coordinate history or permission prompt.
private final class NiuMapSpeed: NSObject, CLLocationManagerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var sample: (Date, Double)?
    private var manager: CLLocationManager?

    func interval() -> TimeInterval {
        let speed: Double? = lock.withLock {
            guard let (date, value) = sample, (0...5).contains(-date.timeIntervalSinceNow) else { return nil }
            return value
        }
        return Double(NiuMapCadence.milliseconds(speedKmh: speed)) / 1000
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
/// 严格导航启动确认（默认关闭）直接发 `05/07`，收到有效 `06/07`（序号 0、状态 0）后才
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
    func writeFrame(_ packets: [Data], fragmented: Bool, delayMs: Int, timeout: TimeInterval) throws {
        guard !packets.isEmpty else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        try ensureAccepting()
        do {
            if fragmented {
                // 逐片 write 并留间隔：部分仪表固件对整帧大突发会丢尾部，
                // 表现为彩色噪点/半帧花屏。整帧都在同一把写锁内，STOP 不会插进中间。
                for packet in packets {
                    try socket.write(packet, timeout: timeout)
                    if delayMs > 0 {
                        Thread.sleep(forTimeInterval: Double(delayMs) / 1000)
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

    /// 心跳同样串行在整帧之间，不会插进一帧视频中间。
    func writeHeartbeat(timeout: TimeInterval) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try ensureAccepting()
        do {
            try socket.write(NiuProtocol.handshake, timeout: timeout)
        } catch {
            markWriteFailed()
            throw error
        }
    }

    /// 停止原连接：先禁止新写，有限等待已开始的整帧；成功则只写一次 STOP，超时强制关闭原 socket。
    /// 断连、START 未完成或写过失败时不向可能损坏的流补发 STOP，也不声称仪表画面已恢复。
    func finish(canSend: Bool, onLog: (String) -> Void) {
        let owner = stateLock.withLock { () -> Bool in
            guard !finishing else { return false }
            finishing = true
            acceptingWrites = false
            return true
        }
        guard owner else { return }

        guard writeLock.lock(before: Date(timeIntervalSinceNow: Self.stopWait)) else {
            stateLock.withLock {
                hardClosed = true
                acceptingWrites = false
            }
            socket.close()
            onLog("小牛投屏：结束通知等待旧写入超时，已强制关闭原连接，未发送结束通知，仪表画面恢复未知")
            return
        }
        defer {
            writeLock.unlock()
            socket.close()
        }
        let state = stateLock.withLock { () -> (writeFailed: Bool, hardClosed: Bool, stopAttempted: Bool) in
            (writeFailed, hardClosed, stopAttempted)
        }
        if state.stopAttempted || state.hardClosed { return }
        guard canSend else {
            onLog("小牛投屏：连接已断开，未发送结束通知，仪表恢复状态未知")
            return
        }
        if state.writeFailed {
            onLog("小牛投屏：视频写入已失败，未再发送结束通知，仪表恢复状态未知")
            return
        }
        stateLock.withLock { stopAttempted = true }
        do {
            try socket.write(NiuProtocol.end, timeout: 0.5)
            onLog("小牛投屏：结束通知已写出，未确认仪表画面")
        } catch {
            markWriteFailed()
            if let failure = error as? TailingError, case .timeout = failure {
                onLog("小牛投屏：结束通知写入超时，仪表恢复状态未知")
            } else {
                onLog("小牛投屏：结束通知写入失败，仪表恢复状态未知")
            }
        }
    }
}

/// Dedicated redacted stage events from the real NIU TCP output session.
/// They carry only a local session UUID and a fixed kind; no address, SSID,
/// error description or frame data is included.
enum NiuOutputDiagnosticKind: String, Sendable {
    case sessionStarted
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
    private var session: Session?

    deinit { stop() }

    func start(localAddress: String, targetAddress: String, linkMode: NiuWifiLinkMode = .instrumentWiFi,
               onState: @escaping (String) -> Void,
               onLog: @escaping (String) -> Void,
               onStatus: ((NiuOutputRuntimeStatus) -> Void)? = nil,
               requestKeyframe: @escaping () -> Void) {
        start(localAddress: localAddress, targetAddress: targetAddress, linkMode: linkMode,
              independent: false, onState: onState, onLog: onLog, onStatus: onStatus,
              requestKeyframe: requestKeyframe)
    }

    /// 独立来源（手机整屏/地图/仪表）：不依赖本机 CarPlay 解码，直接向编码队列送入原始 CVPixelBuffer。
    func startIndependent(localAddress: String, targetAddress: String, linkMode: NiuWifiLinkMode = .instrumentWiFi,
                          onState: @escaping (String) -> Void,
                          onLog: @escaping (String) -> Void,
                          onStatus: ((NiuOutputRuntimeStatus) -> Void)? = nil,
                          requestKeyframe: @escaping () -> Void) {
        start(localAddress: localAddress, targetAddress: targetAddress, linkMode: linkMode,
              independent: true, onState: onState, onLog: onLog, onStatus: onStatus,
              requestKeyframe: requestKeyframe)
    }

    private func start(localAddress: String, targetAddress: String, linkMode: NiuWifiLinkMode,
                       independent: Bool, onState: @escaping (String) -> Void,
                       onLog: @escaping (String) -> Void,
                       onStatus: ((NiuOutputRuntimeStatus) -> Void)?,
                       requestKeyframe: @escaping () -> Void) {
        stop()
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           linkMode: linkMode, independent: independent,
                           settings: NiuVideoSettings.load(), onState: onState, onLog: onLog,
                           onStatus: onStatus, requestKeyframe: requestKeyframe)
        session = next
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

    /// FX Pro 黑屏恢复：仅由用户点击推进，有界（补关键帧带 SPS/PPS → 深度重连 → 停止建议）。
    @discardableResult
    func requestBlackScreenRecovery(isFXPro: Bool) -> NiuBlackScreenRecoveryDecision {
        guard let session else { return .rejected("投屏未运行，无法执行黑屏恢复。") }
        return session.requestBlackScreenRecovery(isFXPro: isFXPro)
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
        let targetAddress: String
        /// 保存的连接方式；每次重连都按它重新选择本机地址，不会回退到其他方式。
        let linkMode: NiuWifiLinkMode
        let settings: NiuVideoSettings
        let geometry: NiuAspectGeometry
        let independentSource: Bool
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
        private var motionActive = false
        private var lastMotionAt = 0.0
        private var lastMotionRefreshAt = -Double.infinity
        private var previousSample: [UInt8]?
        /// 动态帧率调度状态；只在编码队列（`queue`）上访问，避免锁竞争和额外同步。
        private var autoSchedule = NiuAutoFrameRateSchedule()

        private var link: NiuOutboundLink?
        private var socketGeneration = 0
        private var closedGeneration = -1
        private var readerFailure: String?
        /// 当前连接的严格启动确认与心跳状态；只在新连接安装时重置。
        private var startGate = NiuStartAcknowledgementGate()
        private var heartbeat = NiuHeartbeatState()
        private var connectionStartedAt = 0.0
        private let diagnosticSessionID = UUID().uuidString

        private func emitDiagnostic(_ kind: NiuOutputDiagnosticKind) {
            let session = diagnosticSessionID
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: NiuOutput.diagnosticNotification,
                    object: nil,
                    userInfo: [NiuOutput.diagnosticKindKey: kind.rawValue,
                               NiuOutput.diagnosticSessionKey: session]
                )
            }
        }

        private var blackScreenRecovery = NiuBlackScreenRecoveryState()
        /// FX Pro 每条 TCP 连接只发送一次相同解码配置；新连接与刷新时在锁内清空。
        private var sentConfiguration = NiuSentConfigurationTracker()
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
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
        private var lastSentHash: UInt64?
        private var lastSentAt = -Double.infinity
        private var lastSentWasKeyframe = false
        private var maxFrameBytes = 0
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
            self.linkMode = linkMode
            self.independentSource = independent
            let adaptedSettings = settings.adapted(for: linkMode)
            self.settings = adaptedSettings
            self.geometry = NiuAspectGeometry(resolution: adaptedSettings.resolution,
                                              compensation: adaptedSettings.aspectCompensation)
            self.onState = onState
            self.onLog = onLog
            self.onStatus = onStatus
            self.requestKeyframe = requestKeyframe
        }

        private func emitRuntimeStatus() {
            guard let onStatus else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let status = lock.withLock { () -> NiuOutputRuntimeStatus in
                let linked = link != nil && !cancelled
                let recoveryRunning = !cancelled && link != nil && startGate.refusedStatus == nil
                let recovery = blackScreenRecovery.status(at: now, running: recoveryRunning,
                                                          isFXPro: settings.model == .fxPro2025)
                let heartbeatSummary: String
                if settings.periodicHeartbeat {
                    if settings.idleHeartbeatCompat {
                        heartbeatSummary = CWL("心跳：空闲兼容（写空闲>3s / 读空闲>10s）")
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
                    recoveryAvailable: recovery.available,
                    recoveryMessage: recovery.message,
                    recoveryLastFailure: recovery.lastFailure,
                    heartbeatSummary: heartbeatSummary)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                onStatus(status)
            }
        }

        func start() {
            emitDiagnostic(.sessionStarted)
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
            if settings.model == .fxPro2025 {
                let policy = NiuKeyframeSendPolicy.plan(model: settings.model,
                                                        format: settings.format,
                                                        mergeEnabled: settings.mergeKeyframeParameterSets)
                onLog(policy.mergesParameterSets
                    ? CWL("小牛投屏：FX Pro 关键帧合并发送（实验）已用于本次会话：每个 H.264 IDR 以 SPS/PPS+IDR 同一访问单元发送（仍正常分片）；写入不代表仪表已显示")
                    : CWL("小牛投屏：FX Pro 关键帧默认策略：分离 SPS/PPS 并会话内去重；写入不代表仪表已显示"))
            }
            report("正在连接小牛仪表…")
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var retry = 0
                var lastProblem: String?
                while active {
                    // 每次重试都按保存的连接方式取当前地址：热点接口、仪表 Wi-Fi 或已配置网络，
                    // 蜂窝 / VPN / 回环地址永远不会被选中。
                    let local: String
                    switch resolveLocalAddress() {
                    case .address(let address):
                        local = address
                    case .failure(let message):
                        report(message)
                        if lastProblem != message { onLog("小牛投屏：\(message)"); lastProblem = message }
                        guard let delay = nextRetryDelay(&retry) else {
                            let reason = "小牛仪表重连 5 次未恢复，未确认仪表出画，请检查网络并手动重新启动投屏。"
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
                        guard let delay = nextRetryDelay(&retry) else {
                            let reason = "小牛仪表重连 5 次未恢复，未确认仪表出画，请检查网络并手动重新启动投屏。"
                            report(reason)
                            onLog("小牛投屏：已停止自动重连")
                            emitDiagnostic(.stoppedWithoutRecovery)
                            return
                        }
                        onLog("小牛投屏：当前网络与仪表不在同一网段，\(delay) 秒后重试")
                        waitRetryDelay(delay)
                        continue
                    }
                    // Never switch the dashboard to an empty source. Keep the exact
                    // prepared IDR through the optional START acknowledgement.
                    guard let first = prepareFirstPicture() else {
                        if active { emitDiagnostic(.firstFrameFailed) }
                        return
                    }
                    guard active else { return }
                    guard case .address(let verified) = resolveLocalAddress(), verified == local else { continue }
                    let began = ProcessInfo.processInfo.systemUptime
                    let previousFrames = framesSent
                    var navigationRequested = false
                    do {
                        let socket = try TailingSocket.create()
                        do { try socket.enableKeepAlive() }
                        catch { onLog("小牛 TCP 系统保活不可用，继续使用当前心跳设置") }
                        try socket.connect(localIP: local, remoteIP: targetAddress,
                                           port: NiuProtocol.port, timeout: 4)
                        guard active else { socket.close(); return }
                        guard case .address(let connectedLocal) = resolveLocalAddress(), connectedLocal == local else {
                            socket.close()
                            throw NSError(domain: "NiuOutput", code: 1, userInfo: [
                                NSLocalizedDescriptionKey: "TCP 连接期间本机网络已变化，请重新连接"
                            ])
                        }
                        report("TCP 已连接，等待导航启动与首帧写入…")
                        emitDiagnostic(.tcpConnected)
                        if settings.strictStart {
                            // 严格模式：不发 05/09 预握手，直接发正常导航启动 05/07。
                            try socket.write(NiuProtocol.start)
                        } else {
                            // 旧握手保持原样：05/09 → 350 ms → 05/07。
                            try socket.write(NiuProtocol.handshake)
                            Thread.sleep(forTimeInterval: 0.35)
                            guard active else { socket.close(); return }
                            try socket.write(NiuProtocol.start)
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
                        report(settings.strictStart ? "TCP 已连接，等待仪表确认导航启动…" : "TCP 已连接，正在发送首帧…")
                        try pump(activeLink, first: first)
                        break
                    } catch {
                        let isRefreshing = lock.withLock { refreshing }
                        let refused = lock.withLock { startGate.refusedStatus }
                        if NiuOutputRetryPolicy.shouldStop(active: active, refreshing: isRefreshing,
                                                           navigationRequested: navigationRequested,
                                                           sentAnyFrame: framesSent > previousFrames,
                                                           refused: refused != nil) {
                            finishNavigation()
                            let detail = refused.map { NiuDashboardRefusal.message(status: $0) }
                                ?? error.localizedDescription
                            let reason = "导航启动或首帧写入失败，已停止自动重试，未确认仪表出画：" + detail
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
                            report("小牛投屏连接失败：\(message)，未确认仪表出画")
                        }
                    }
                    finishNavigation()
                    if framesSent > previousFrames && ProcessInfo.processInfo.systemUptime - began > 15 { retry = 0 }
                    if active {
                        guard retry < 5 else {
                            report("小牛仪表重连 5 次未恢复，未确认仪表出画，请检查网络并手动重新启动投屏。")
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

        /// 按保存的连接方式取本机地址；Wi-Fi、系统暴露的热点接口之外一律不用。
        private enum LocalAddressResolution {
            case address(String)
            case failure(String)
        }

        private func resolveLocalAddress() -> LocalAddressResolution {
            let candidates = ReceiverConfiguration.localIPv4Interfaces().map {
                NiuLocalLinkCandidate(interface: $0.name,
                                      address: $0.address,
                                      prefixLength: $0.prefixLength)
            }
            let selection = NiuLocalLinkPolicy.select(candidates, for: linkMode, target: targetAddress)
            if let address = selection.address {
                if ReceiverConfiguration.isBindable(address) { return .address(address) }
                return .failure(CWL("本机地址 {1} 当前不可用（网络正在切换），请稍后重试。", [address]))
            }
            // 原有仪表 Wi-Fi 模式保留旧回退：配置过且仍可用的地址。
            if linkMode == .instrumentWiFi, ReceiverConfiguration.isBindable(localAddress) {
                return .address(localAddress)
            }
            return .failure(selection.message)
        }

        /// 原有模式只对 192.168.x 做网段检查；其他方式已在选择本机接口时按实际前缀匹配。
        private func sameSubnet(_ local: String, _ target: String) -> Bool {
            guard linkMode == .instrumentWiFi else { return true }
            let localParts = local.split(separator: ".")
            let targetParts = target.split(separator: ".")
            guard local.hasPrefix("192.168."), target.hasPrefix("192.168."),
                  localParts.count == 4, targetParts.count == 4 else { return true }
            return localParts[0] == targetParts[0] && localParts[1] == targetParts[1] && localParts[2] == targetParts[2]
        }

        private func mismatchMessage(local: String) -> String {
            if linkMode == .wifiDirectP2P {
                return NiuLocalAddressSelection.subnetMismatch(linkMode, target: targetAddress,
                                                               local: [local]).message
            }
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

        private func install(_ socket: TailingSocket) -> NiuOutboundLink {
            let now = ProcessInfo.processInfo.systemUptime
            let installed = lock.withLock { () -> NiuOutboundLink in
                socketGeneration &+= 1
                let installed = NiuOutboundLink(socket: socket, generation: socketGeneration)
                link = installed
                closedGeneration = -1
                readerFailure = nil
                connectionStartedAt = now
                startGate.begin(at: now, enabled: settings.strictStart)
                heartbeat = NiuHeartbeatState(isEnabled: settings.periodicHeartbeat,
                                              interval: settings.heartbeatInterval.seconds,
                                              timeout: settings.heartbeatTimeout.seconds,
                                              idleHeartbeatCompat: settings.idleHeartbeatCompat)
                heartbeat.restart(at: now)
                firstFrameWritten = false
                return installed
            }
            emitRuntimeStatus()
            return installed
        }

        /// 仅当前连接的成功写入（视频/控制/心跳）可以推迟空闲兼容心跳；
        /// 旧连接或已停止会话的写入不更新时间。
        private func recordSuccessfulWrite(generation: Int, at now: TimeInterval) {
            lock.withLock {
                guard generation == socketGeneration, !cancelled else { return }
                heartbeat.recordSuccessfulWrite(at: now)
            }
        }

        private func markClosed(_ generation: Int) {
            lock.withLock { if generation == socketGeneration { closedGeneration = generation } }
        }

        private func isClosed(_ generation: Int) -> Bool {
            lock.withLock { closedGeneration == generation }
        }

        /// 摘除当前连接并立即禁止它再开始新的整帧/心跳；返回的旧连接由调用方负责有限等待与结束。
        private func takeLink() -> (link: NiuOutboundLink, canSend: Bool)? {
            lock.withLock {
                guard let current = link else { return nil }
                current.beginClosing()
                startGate.cancel()
                link = nil
                let canSend = closedGeneration != socketGeneration
                socketGeneration &+= 1
                return (current, canSend)
            }
        }

        private func startReader(_ socket: TailingSocket, generation: Int) {
            // Even in compatibility mode an explicit, validated refusal ends this attempt.
            DispatchQueue.global(qos: .utility).async { [self] in
                do {
                    while active {
                        let header = try socket.readExactly(4, timeout: nil, waitForFirstByte: true)
                        guard header[0] == 0x5A, header[1] == 0xA5 else {
                            throw TailingError.protocolFailure(CWL("小牛回包帧头错误"))
                        }
                        let length = Int(header[2]) << 8 | Int(header[3])
                        guard length <= 4096 else {
                            throw TailingError.protocolFailure(CWL("小牛回包长度异常"))
                        }
                        let body = length > 0 ? try socket.readExactly(length, timeout: 5) : Data()
                        var frame = Data(capacity: 4 + length)
                        frame.append(header)
                        frame.append(body)
                        handleResponse(frame, generation: generation)
                    }
                } catch TailingError.protocolFailure(let message) {
                    // A malformed response does not imply that the write side is closed.
                    lock.withLock { if generation == socketGeneration { readerFailure = message } }
                } catch TailingError.timeout(let operation) {
                    lock.withLock { if generation == socketGeneration { readerFailure = operation } }
                } catch {
                    markClosed(generation)
                }
            }
        }

        /// 解析一帧仪表回包并按连接代次更新状态；旧连接的迟到回包不会影响新连接。
        private func handleResponse(_ frame: Data, generation: Int) {
            let kind = NiuResponseFrameDecoder.decode(frame)
            let metadata = settings.responseLogging ? NiuResponseFrameDecoder.metadata(frame) : nil
            let now = ProcessInfo.processInfo.systemUptime
            var logLine: String?
            var validResponseRecorded = false
            lock.withLock {
                guard generation == socketGeneration, !cancelled else { return }
                startGate.record(kind, at: now)
                if kind.isLiveResponse {
                    heartbeat.recordValidResponse(at: now)
                    validResponseRecorded = true
                }
                if let metadata {
                    // 这是从连接建立到收到回包的时间，不是请求往返延迟。
                    let elapsed = Int(max(0, now - connectionStartedAt) * 1000)
                    logLine = "小牛\(metadata.summary) · 连接后 \(elapsed) ms"
                }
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
            var failure: String?
            var closeConnection = false
            var strictPending = false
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
                if settings.strictStart || startGate.refusedStatus != nil {
                    let outcome = startGate.outcome(at: now)
                    switch outcome {
                    case .refused(let status):
                        failure = NiuDashboardRefusal.message(status: status)
                    case .timedOut:
                        failure = CWL("仪表未在 {1} 秒内确认导航启动",
                                      [String(Int(NiuResponseFrameDecoder.acknowledgementDeadline))])
                    case .cancelled:
                        // 深度刷新/停止主动取消：走 closed 路径，由现有重连逻辑处理。
                        closeConnection = true
                    case .inactive, .waiting, .acknowledged:
                        break
                    }
                    // 严格确认未完成时完全不评估心跳，避免覆盖 ACK 超时/拒绝原因。
                    strictPending = outcome == .waiting || outcome == .inactive
                    allowed = !strictPending && startGate.allowsVideo(at: now)
                }
                if !strictPending, failure == nil, heartbeat.isTimedOut(at: now) {
                    let timeoutSeconds = settings.periodicHeartbeat && settings.idleHeartbeatCompat
                        ? NiuHeartbeatState.idleReadTimeout : settings.heartbeatTimeout.seconds
                    failure = CWL("仪表心跳超时（{1} 秒未收到有效回包）",
                                  [String(Int(timeoutSeconds))])
                }
                if !strictPending, allowed, heartbeat.takeBeatIfDue(at: now) { sendBeat = true }
            }
            if closeConnection { throw TailingError.closed }
            if let failure { throw TailingError.protocolFailure(failure) }
            if sendBeat {
                try link.writeHeartbeat(timeout: 2)
                recordSuccessfulWrite(generation: generation, at: ProcessInfo.processInfo.systemUptime)
                if settings.responseLogging { onLog("小牛投屏：已发送周期心跳 05/09") }
            }
            return allowed
        }

        private func finishNavigation(asynchronously: Bool = false) {
            guard let current = takeLink() else { return }
            emitRuntimeStatus()
            let finish: @Sendable () -> Void = { [self] in
                current.link.finish(canSend: current.canSend, onLog: onLog)
            }
            if asynchronously { DispatchQueue.global(qos: .userInitiated).async(execute: finish) }
            else { finish() }
        }

        private func prepareFirstPicture() -> H264EncodedFrame? {
            report("正在准备小牛投屏首帧，尚未启动仪表投屏…")
            queue.sync { [self] in
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentAt = -.infinity
                lastSentWasKeyframe = false
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 15
            var waitingReported = false
            while active && (independentSource || ProcessInfo.processInfo.systemUptime < deadline) {
                let first: H264EncodedFrame? = queue.sync { [self] in
                    guard active, !waitingForIDR, latest != nil,
                          let frame = encode(at: ProcessInfo.processInfo.systemUptime),
                          frame.isKeyframe, H264AnnexB.containsNAL(type: 5, in: frame.data) else { return nil }
                    return frame
                }
                if let first { return first }
                if independentSource {
                    if !waitingReported {
                        waitingReported = true
                        report("TCP 已连接，等待独立来源首帧（手机整屏/地图/仪表）…")
                    }
                } else {
                    requestKeyframeThrottled()
                }
                Thread.sleep(forTimeInterval: 0.08)
            }
            if active && !independentSource {
                let reason = "15 秒内未生成可独立解码的首帧，未启动仪表投屏，请检查画面来源并重新启动。"
                report(reason)
                onLog(reason)
            }
            return nil
        }

        private func pump(_ link: NiuOutboundLink, first: H264EncodedFrame) throws {
            let generation = link.generation
            // 每条新 TCP 连接必须重新发送 SPS/PPS，不能沿用旧连接的配置去重状态。
            lock.withLock { sentConfiguration.reset() }
            let keyframePolicy = NiuKeyframeSendPolicy.plan(model: settings.model,
                                                             format: settings.format,
                                                             mergeEnabled: settings.mergeKeyframeParameterSets)
            var pending: H264EncodedFrame? = first
            var next = ProcessInfo.processInfo.systemUptime
            let automatic = settings.frameRate == .automatic
            pumpLoop: while active {
                if isClosed(generation) { throw TailingError.closed }
                let now = ProcessInfo.processInfo.systemUptime
                // 先服务严格 ACK/心跳，再做暂停和无画面提前返回：
                // 超时检测即使没有视频帧也必须继续运行。
                guard try serviceTransport(link, at: now) else {
                    Thread.sleep(forTimeInterval: 0.02)
                    continue
                }
                let pausedUntil = lock.withLock { self.pausedUntil }
                if now < pausedUntil {
                    Thread.sleep(forTimeInterval: min(pausedUntil - now, 0.02))
                    continue
                }
                if NiuAutoRefreshSchedule.isDue(rawMilliseconds: settings.autoRefresh.rawValue,
                                                elapsed: now - lastAutoRefresh) {
                    lastAutoRefresh = now
                    // 自动计时刷新不主动停顿；手动刷新仍按原有 pause 行为。
                    requestSoftRefresh(pause: 0, resetSource: false, quiet: true)
                    continue
                }
                if settings.refreshAfterMotion {
                    let (active, lastAt) = lock.withLock { (motionActive, lastMotionAt) }
                    if active, now - lastAt >= 0.3, now - lastMotionRefreshAt >= 0.8 {
                        lock.withLock { motionActive = false }
                        lastMotionRefreshAt = now
                        requestSoftRefresh(pause: 0.15, resetSource: false, quiet: true)
                        continue
                    }
                }
                if now < next {
                    Thread.sleep(forTimeInterval: min(next - now, 0.02))
                    continue
                }
                if settings.frameRate == .map {
                    next = now + mapSpeed.interval()
                } else if !automatic {
                    // 固定档保持原有累计节拍，行为与之前完全一致。
                    next += 1.0 / Double(settings.frameRate.rawValue)
                    if next < now { next = now }
                }
                guard queue.sync(execute: { latest != nil }) else {
                    Thread.sleep(forTimeInterval: 0.02)
                    continue
                }
                // 同一次编码队列访问同时取回本帧和动态目标，状态/日志复用，避免多次 queue.sync。
                let (frame, target) = queue.sync { () -> (H264EncodedFrame?, Int) in
                    autoreleasepool {
                        let frame = pending ?? encode(at: now)
                        return (frame, scheduledFrameRate(at: now))
                    }
                }
                if let frame {
                    var units = NiuSPSLevelEditor.prepare(frame.data, level: settings.spsLevel.levelIDC,
                                                           separateParameterSets: keyframePolicy.separateParameterSets)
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
                            if pending != nil {
                                throw TailingError.protocolFailure("首帧合并关键帧缺少 SPS/PPS/IDR")
                            }
                            onLog("小牛投屏：合并关键帧缺少 SPS/PPS/IDR，已跳过该帧等待下一个 IDR")
                            continue pumpLoop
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
                    if pending != nil && packets.isEmpty { throw TailingError.protocolFailure("首帧分片为空") }
                    if !packets.isEmpty {
                        // 整帧（含所有分片）在同一条连接的写锁内一次串行写完；
                        // 停止只禁止下一帧，已开始的整帧要么写完，要么等待超时后随原 socket 一起关闭。
                        try link.writeFrame(packets,
                                            fragmented: settings.fragmentedWrite,
                                            delayMs: settings.fragmentDelayMs,
                                            timeout: 2)
                        recordSuccessfulWrite(generation: generation,
                                              at: ProcessInfo.processInfo.systemUptime)
                        bytesSent += packets.reduce(0) { $0 + $1.count }
                        if pending != nil {
                            pending = nil
                            lock.withLock { firstFrameWritten = true }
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
                    }
                }
                if automatic {
                    // 以本周期起点 now 计节拍，同时容纳编码与写 socket 的实际耗时；
                    // 若本周期已超时则从 updated 继续，不累积过期节拍或突发。
                    let updated = ProcessInfo.processInfo.systemUptime
                    next = max(updated, now + 1.0 / Double(target))
                }
                if now - lastReport >= 5 {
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
                        report("正在投屏 · \(resolution.title)\(sourceHint) · H.264 · 动态 · 目标 \(target) FPS · 实际 \(actualText) FPS · 源上限 \(settings.effectiveFrameRate) FPS")
                    } else {
                        report("正在投屏 · \(resolution.title)\(sourceHint) · H.264 · \(settings.frameRate.summary)")
                    }
                    let (skipped, requests) = lock.withLock { (skippedStatic, keyframeRequests) }
                    let kbps = framesSent > 0 ? (bytesSent * 8 / 1000) / max(1, Int(now - startTime)) : 0
                    let sentSummary = "小牛 H.264：已发送 \(framesSent) 帧、跳过 \(skipped) 张静止画面，平均 \(bytesSent / max(framesSent, 1)) 字节/帧，最大 \(maxFrameBytes / 1024) KB，约 \(kbps) kbps，关键帧请求 \(requests) 次"
                    if automatic {
                        onLog("\(sentSummary)\(compensationLog)，动态目标 \(target) FPS、实际 \(actualText) FPS（源上限 \(settings.effectiveFrameRate) FPS）")
                    } else {
                        onLog("\(sentSummary)\(compensationLog)")
                    }
                }
            }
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
            guard independentSource else { return }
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
                        latest = next
                        waitingForIDR = false
                        lock.withLock { decoded = nil; decodeError = nil }
                    }
                }
            }
        }

        func append(_ data: Data, keyframe: Bool) {
            guard !independentSource else { return }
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
                    latest = image
                    if detectMotion(image) {
                        lock.withLock {
                            motionActive = true
                            lastMotionAt = ProcessInfo.processInfo.systemUptime
                        }
                    }
                }
            } catch {
                decoder?.invalidate()
                decoder = nil
                previousSample = nil
                lock.withLock { decoded = nil; decodeError = nil }
                waitingForIDR = true
                logCodecFailure("解码", error)
                requestKeyframeThrottled()
            }
        }

        private func encode(at now: Double) -> H264EncodedFrame? {
            guard let image = latest else { return nil }
            let hash = Self.fingerprint(image)
            if settings.frameRate == .automatic {
                // 动态帧率只复用现有指纹判断画面是否变化；在编码队列上记录，避免额外拷贝和竞争。
                // 刷新/重连后还没有基准帧（lastSentHash == nil）时不算变化，避免把每次刷新当成运动。
                // 即使本帧因静止被跳过也要记录，目标才会随时间回落到静止帧率。
                let changed = lastSentHash.map { hash != $0 } ?? false
                _ = autoSchedule.record(changed: changed, at: now)
            }
            // 同一张画面不重复编码/发送；但拖动结束刚静止时先补一个 IDR，
            // 尽快清掉上一帧残留的块效应/马赛克，之后按关键帧间隔补一个 IDR。
            if hash == lastSentHash, now - lastSentAt < keepAlive {
                if now - lastSentAt < 0.6 || lastSentWasKeyframe {
                    lock.withLock { skippedStatic += 1 }
                    return nil
                }
            }
            do {
                if encoder == nil {
                    guard now - lastCodecFailure >= 0.5 else { return nil }
                    let resolution = settings.resolution
                    encoder = try H264Encoder(width: resolution.width, height: resolution.height,
                                              fps: settings.effectiveFrameRate, bitrate: settings.bitrate,
                                              profileLevel: encoderProfileLevel,
                                              keyframeInterval: settings.keyframeInterval.rawValue) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                    lastKeyframe = -.infinity
                }
                guard let encoder else { return nil }
                lock.withLock { encoded = nil }
                try encoder.encode(try fittedImage(image),
                    presentationTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                    forceKeyframe: hash == lastSentHash || now - lastKeyframe >= keyframeInterval)
                encoder.complete()
                let result = lock.withLock {
                    defer { encoded = nil }
                    return encoded
                }
                guard let frame = try result?.get() else { return nil }
                if frame.isKeyframe { lastKeyframe = now }
                lastSentHash = hash
                lastSentAt = now
                lastSentWasKeyframe = frame.isKeyframe
                return frame
            } catch H264EncoderError.frameDropped {
                // 编码器丢帧会让仪表少一个参考帧；下一帧强制 IDR 立即恢复。
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentWasKeyframe = false
                return nil
            } catch {
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentWasKeyframe = false
                lock.withLock { encoded = nil }
                logCodecFailure("编码", error)
                return nil
            }
        }

        /// 采样亮度平面，统计相邻帧变化比例；拖动/大范围重绘会明显高于阈值。
        private func detectMotion(_ image: CVPixelBuffer) -> Bool {
            guard settings.refreshAfterMotion else {
                previousSample = nil
                return false
            }
            guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return false }
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(image) else { return false }
            let width = CVPixelBufferGetWidth(image)
            let height = CVPixelBufferGetHeight(image)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(image)
            guard width > 0, height > 0, bytesPerRow > 0 else { return false }
            let bytesPerPixel = max(1, bytesPerRow / width)
            let columns = 40, rows = 30
            let columnStep = max(1, width / columns)
            let rowStep = max(1, height / rows)
            let pointer = base.assumingMemoryBound(to: UInt8.self)
            var sample: [UInt8] = []
            sample.reserveCapacity(columns * rows)
            for row in stride(from: 0, to: height, by: rowStep) {
                let line = pointer + row * bytesPerRow
                for column in stride(from: 0, to: width, by: columnStep) {
                    sample.append(line[column * bytesPerPixel])
                }
            }
            let previous = previousSample
            previousSample = sample
            guard let previous, previous.count == sample.count else { return false }
            var changed = 0
            for index in 0..<sample.count where abs(Int(sample[index]) - Int(previous[index])) > 12 {
                changed += 1
            }
            return Double(changed) / Double(sample.count) > 0.08
        }

        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = geometry.outputWidth, height = geometry.outputHeight
            let sourceWidth = CVPixelBufferGetWidth(image)
            let sourceHeight = CVPixelBufferGetHeight(image)
            if geometry.canReuseSource(actualWidth: sourceWidth, actualHeight: sourceHeight) { return image }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                             [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw ConfigurationError(CWL("无法分配小牛仪表缩放画面（{1}）", [String(describing: status)]))
            }
            let source = CIImage(cvPixelBuffer: image)
            let scaled: CIImage
            let positioned: CIImage
            if geometry.usesCompensation {
                let rect = geometry.renderRect(actualWidth: sourceWidth, actualHeight: sourceHeight)
                scaled = source.transformed(by: CGAffineTransform(scaleX: CGFloat(rect.scaleX),
                                                                  y: CGFloat(rect.scaleY)))
                positioned = scaled.transformed(by: CGAffineTransform(
                    translationX: CGFloat(rect.x) - scaled.extent.minX,
                    y: CGFloat(rect.y) - scaled.extent.minY))
            } else {
                let scale = min(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
                scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                positioned = scaled.transformed(by: CGAffineTransform(
                    translationX: (CGFloat(width) - scaled.extent.width) / 2,
                    y: (CGFloat(height) - scaled.extent.height) / 2))
            }
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            compositor.render(positioned.composited(over: CIImage(color: .black)).cropped(to: bounds),
                              to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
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

        /// 内部刷新：暂停发送 0.45 秒 + 重建源解码器/编码器 + 请求 CarPlay 关键帧。
        /// 不关闭 TCP，对应相机/锁屏恢复时“CarPlay 没断，但画面被新 IDR 刷新”的路径。
        func requestSoftRefresh(pause: TimeInterval = 1.0, resetSource: Bool = true, quiet: Bool = false) {
            if !quiet { report("正在刷新画面…") }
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
                    previousSample = nil
                    waitingForIDR = true
                    lock.withLock { decoded = nil; decodeError = nil }
                }
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentWasKeyframe = false
            }
            if !quiet {
                onLog(pause > 0
                    ? "小牛投屏：内部刷新画面（暂停 \(String(format: "%.1f", pause)) 秒，不重连 TCP）"
                    : "小牛投屏：内部刷新画面（不暂停，仅重建编码器并强制新 IDR）")
            }
        }

        func requestBlackScreenRecovery(isFXPro: Bool) -> NiuBlackScreenRecoveryDecision {
            let decision = lock.withLock { () -> NiuBlackScreenRecoveryDecision in
                if cancelled {
                    let message = CWL("投屏已停止，无法执行黑屏恢复。")
                    blackScreenRecovery.noteFailure(message)
                    return .rejected(message)
                }
                if link == nil {
                    let message = CWL("当前未连接仪表或正在重连，无法执行黑屏恢复。")
                    blackScreenRecovery.noteFailure(message)
                    return .rejected(message)
                }
                if let status = startGate.refusedStatus {
                    let message = NiuDashboardRefusal.message(status: status)
                    blackScreenRecovery.noteFailure(message)
                    return .rejected(message)
                }
                return blackScreenRecovery.request(at: ProcessInfo.processInfo.systemUptime,
                                                   running: true, isFXPro: isFXPro)
            }
            emitRuntimeStatus()
            switch decision {
            case .softKeyframe:
                report("黑屏恢复 1/2：补发关键帧与 SPS/PPS…")
                requestSoftRefresh(pause: 0.2, resetSource: true, quiet: true)
                requestKeyframeThrottled(force: true)
                onLog("小牛投屏：FX Pro 黑屏恢复 1/2（补关键帧带 SPS/PPS，不重连 TCP；已写入不代表已显示）")
            case .deepReconnect:
                report("黑屏恢复 2/2：有界深度重连仪表…")
                requestDeepRefresh()
                onLog("小牛投屏：FX Pro 黑屏恢复 2/2（有界深度重连，不自动续传）")
            case .rejected(let message):
                report(message)
            }
            return decision
        }

        /// 深度刷新：内部刷新 + 重连 NIU TCP。
        func requestDeepRefresh() {
            report("正在重连仪表…")
            lock.withLock { refreshing = true; sentConfiguration.reset() }
            requestKeyframeThrottled(force: true)
            queue.async { [self] in
                guard active else { return }
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lastSentHash = nil
                lastSentWasKeyframe = false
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
            lock.withLock {
                cancelled = true
                acceptingFrames = false
            }
            // 立即摘除原连接并禁止新写；有限等待旧整帧、一次 STOP 和超时强制关闭都在后台线程完成，
            // 调用方（包括主线程）不等待 IO。
            finishNavigation(asynchronously: true)
        }

        func close() {
            lock.withLock {
                cancelled = true
                acceptingFrames = false
                startGate.cancel()
                blackScreenRecovery.reset()
            }
            // 结束旧连接不占用编码队列：超时关闭与 STOP 只在后台线程等待旧写。
            finishNavigation(asynchronously: true)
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
        return String(format: "%g 秒", Double(rawValue) / 1000)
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
    var refreshAfterMotion = true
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
    /// 分片线上格式；与分辨率、预设、校验设置相互独立。
    var format: NiuFragmentFormat = .countdown
    /// 标准分片尾部 2 字节；时间戳＋字节偏移格式没有校验字段。
    var checksum: NiuFragmentChecksum = .crc16
    /// 画面比例补偿按车型独立保存；全新安装默认对齐 NXT Hyper 800×260。
    var aspectCompensation = NiuAspectCompensation.nxtHyperDefault
    /// 仪表互通开关统一存档；默认严格/心跳/超时/回包日志全部关闭，心跳间隔保存 3 秒。
    var transport = NiuTransportSettings()

    /// NX 风速 Pro 2026 5 寸 + Wi-Fi 直连（P2P）的会话固定项：
    /// - 只发 `05 07` 启动包，收到有效 `06/07` 后才发视频；
    /// - 分片用时间戳＋倒计数＋CRC16（该格式固定 CRC16）；
    /// - 不发主动 `05/09` 心跳，仍保留用户设置的回包超时检测和日志；
    /// - SPS 等级保持用户选择（默认自动），不再按帧率强制 2.2/3.0。
    ///
    /// 其他车型和连接方式保持用户设置，避免影响已经实车出图的仪表 Wi-Fi / 热点 / U3 配置。
    func adapted(for linkMode: NiuWifiLinkMode) -> NiuVideoSettings {
        guard usesNXDirectP2PProfile(for: linkMode) else { return self }
        var copy = self
        copy.transport = transport.adapted(for: linkMode, model: model)
        copy.format = .timestampCountdown
        copy.checksum = .crc16
        return copy
    }

    /// 设置摘要用它判断当前会话是否被 NX 直连临时覆盖（不写回存档）。
    func usesNXDirectP2PProfile(for linkMode: NiuWifiLinkMode) -> Bool {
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
    private static let spsLevelKey = "niuVideo.spsLevel"
    private static let checksumKey = "niuVideo.fragmentChecksum"
    private static let independentDefaultsKey = "niuVideo.independentDefaults.1_5_32"
    private static let knownKeys = [
        NiuPresetStore.key, NiuModelStore.key, NiuModelStore.migrationKey,
        "niuVideo.width", "niuVideo.height", frameRateKey, qualityKey,
        bitrateKey, sourceFrameRateKey, fragmentedWriteKey, fragmentDelayKey,
        autoRefreshMillisecondsKey, legacyAutoRefreshKey, refreshAfterMotionKey, recommendedDefaultsKey,
        keyframeIntervalKey, spsLevelKey, NiuKeyframeSendPolicy.mergeDefaultsKey,
        NiuFragmentFormatStore.key, checksumKey, independentDefaultsKey
    ] + NiuTransportSettings.keys + [NiuTransportSettings.nxProDefaultsMigrationKey, NiuTransportSettings.nxProFormatMigrationKey, NiuTransportSettings.nxProV8MigrationKey]

    static func load(defaults: UserDefaults = .standard) -> NiuVideoSettings {
        // 只有完全没有 NIU 设置键的全新安装才写入新默认值；已有 width/frameRate 等一律保留。
        guard knownKeys.contains(where: { defaults.object(forKey: $0) != nil })
                || NiuAspectCompensationStore.hasAnyStoredValue(defaults: defaults) else {
            let settings = NiuVideoSettings()
            settings.save(defaults: defaults)
            return settings
        }
        var settings = NiuVideoSettings()
        let storedResolution = NiuResolution.load(defaults: defaults)
        let hasStoredResolution = defaults.object(forKey: "niuVideo.width") != nil
        let presetLoad = NiuPresetStore.loadResult(defaults: defaults, resolution: storedResolution)
        settings.preset = presetLoad.preset
        if presetLoad.migratedFromTimestampExperimental {
            settings.resolution = .w800
        } else if settings.preset.isExperimentalModel, hasStoredResolution {
            // 试配车型的建议尺寸可编辑：已保存的尺寸优先，缺失时才用建议值。
            settings.resolution = storedResolution
        } else {
            settings.resolution = settings.preset.resolution ?? storedResolution
        }
        // 显式车型身份与分辨率分开；旧 800×480 + P2P 存档在缺失身份时迁移为 NX。
        settings.model = NiuModelStore.resolve(defaults: defaults, preset: settings.preset,
                                               linkMode: NiuWifiLinkSettings.load(defaults: defaults).mode)
        settings.mergeKeyframeParameterSets = NiuKeyframeSendPolicy.loadMergeEnabled(
            model: settings.model, defaults: defaults)
        settings.aspectCompensation = NiuAspectCompensationStore.load(
            preset: settings.preset, model: settings.model,
            resolution: settings.resolution, defaults: defaults)
        // 缺失键回退：标准四尺寸 60 FPS / 6 Mbps，试配车型用 U3 参考，自定义沿用 60 FPS / 6 Mbps。
        // 已保存的显式选择随后覆盖。
        if let modelDefaults = settings.preset.modelTransportDefaults {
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
        settings.loadPacketPreferences(defaults: defaults)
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
        // 格式缺失时：试配车型默认时间戳＋倒计数，其余保持倒计数；显式存档优先。
        if defaults.object(forKey: NiuFragmentFormatStore.key) == nil,
           let modelDefaults = settings.preset.modelTransportDefaults {
            settings.format = modelDefaults.format
        } else {
            settings.format = NiuFragmentFormatStore.load(defaults: defaults)
        }
        // 互通开关各自独立；缺失时保持旧默认（严格/心跳/超时/回包日志全部关闭）。
        settings.transport = NiuTransportSettings.load(defaults: defaults)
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
        if needsNXProMigration || needsNXProFormatMigration || needsNXProV8Migration || isFirstIndependentLoad || presetLoad.migratedFromLegacyNX || presetLoad.migratedFromTimestampExperimental {
            settings.save(defaults: defaults)
        }
        return settings
    }

    // Keep the NX 2025 pacing and SPS choices separate from previously saved manual settings.
    private func packetKey(_ key: String) -> String {
        if model == .fxPro2025 { return key + ".fxPro2025" }
        return model == .nxPro2025 ? key + ".nxPro2025" : key
    }

    mutating func loadPacketPreferences(defaults: UserDefaults = .standard) {
        fragmentedWrite = defaults.object(forKey: packetKey(Self.fragmentedWriteKey)) as? Bool ?? true
        fragmentDelayMs = max(0, defaults.object(forKey: packetKey(Self.fragmentDelayKey)) as? Int ?? 1)
        let level = defaults.object(forKey: packetKey(Self.spsLevelKey)) as? Int
        spsLevel = level.flatMap(NiuSPSLevel.init(rawValue:)) ?? (model == .nxPro2025 ? .level22 : .auto)
        let savedChecksum = defaults.object(forKey: packetKey(Self.checksumKey)) as? Int
        checksum = savedChecksum.flatMap(NiuFragmentChecksum.init(rawValue:)) ?? .crc16
    }

    func save(defaults: UserDefaults = .standard) {
        NiuPresetStore.save(preset, defaults: defaults)
        NiuModelStore.save(model, defaults: defaults)
        NiuModelStore.markMigrationComplete(defaults: defaults)
        defaults.set(frameRate.rawValue, forKey: Self.frameRateKey)
        // 试配车型允许编辑建议尺寸，保存实际尺寸；固定预设仍以预设尺寸为准。
        let storedResolution = preset.isExperimentalModel ? resolution : (preset.resolution ?? resolution)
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
        NiuFragmentFormatStore.save(format, defaults: defaults)
        defaults.set(checksum.rawValue, forKey: packetKey(Self.checksumKey))
        NiuAspectCompensationStore.save(aspectCompensation, preset: preset, model: model,
                                        resolution: resolution, defaults: defaults)
        transport.save(defaults: defaults)
        // 在 NX Pro 上保存即视为已套用现预设默认（含一次性迁移），之后不再迁移覆盖手动改动。
        if preset == .nxPro2025 || model == .nxPro2025 {
            defaults.set(true, forKey: NiuTransportSettings.nxProDefaultsMigrationKey)
            defaults.set(true, forKey: NiuTransportSettings.nxProFormatMigrationKey)
            defaults.set(true, forKey: NiuTransportSettings.nxProV8MigrationKey)
        }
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
        NiuAspectGeometry(resolution: resolution, compensation: aspectCompensation)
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
