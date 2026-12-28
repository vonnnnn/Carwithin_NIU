import Foundation
import UIKit

/// Main-queue session for the direct accessory transport.
final class SameDeviceProbe {
    private let transport = DirectAccessoryTransport()
    private var parser = IAP2Parser()
    private var generation = UUID()
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var guidanceStarted = false
    private var musicStarted = false
    private var receivedMusic = false
    private var artworkSession: UInt8?
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var session: UInt8 = 1
    private var identity: AccessoryIdentity?
    private var configuration: ReceiverConfiguration?
    private var messageBytes = Data()
    private var requested = false
    private var milestone: CarPlayMediaSession.StartupMilestone?
    private var controlVerified = false
    private var receivedVideo = false
    private var expectsLocalControl = true
    private var awaitingListener = false
    private var startupDeadline = DispatchTime.now()
    private var sawStartupTCP = false
    private var restartedAfterHandoff = false
    var onControlTimeout: ((NiuCarPlayControlRoute) -> Void)?
    var startupDiagnostic: String? {
        guard active, expectsLocalControl else { return nil }
        if receivedVideo { return CWL("视频已到达") }
        if !authenticated { return CWL("等待配件认证") }
        if !identified { return CWL("认证通过，等待配件识别") }
        if !requested { return CWL("识别完成，等待启动请求") }
        if !controlVerified {
            return sawStartupTCP ? CWL("控制 TCP 已到达，等待验证") : CWL("认证通过，已请求启动，尚无控制 TCP 回连")
        }
        switch milestone {
        case .videoTCP: return CWL("视频 TCP 已连接，等待首帧")
        case .screenSetup: return CWL("视频已请求，等待视频 TCP")
        case .record: return CWL("会话已启动，等待视频请求")
        default: return CWL("控制验证通过，等待建立视频会话")
        }
    }

    var hasControlOrVideo: Bool { controlVerified || receivedVideo }
    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true,
               restartedAfterHandoff: Bool = false) {
        startupDeadline = .now() + 45
        sawStartupTCP = false
        self.restartedAfterHandoff = restartedAfterHandoff
        beginSession(configuration: configuration, identity: identity, expectsLocalControl: expectsLocalControl, restarting: false)
    }

    private func beginSession(configuration: ReceiverConfiguration, identity: AccessoryIdentity,
                              expectsLocalControl: Bool, restarting: Bool) {
        stop()
        active = true
        self.identity = identity
        self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        let run = generation
        if restarting {
            stage(CWL("正在重建本机 iAP2 会话（{1}），保留仪表连接", [configuration.niuControlRoute.label]))
            // Let iOS retire the previous endpoint. A stop or another rebind invalidates this job.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                self.openTransport(configuration: configuration)
            }
        } else {
            openTransport(configuration: configuration)
        }
    }

    private func openTransport(configuration: ReceiverConfiguration) {
        guard DispatchTime.now() < startupDeadline else {
            finish(CWL("本机 CarPlay 启动超时，请重试。"))
            return
        }
        if configuration.niuControlRoute.loopback {
            onLog?(CWL("本机 CarPlay 仅监听回环，不发布网络服务，不下发 Wi-Fi 配置"))
        }
        let run = generation
        transport.onData = { [weak self] data in
            guard let self, self.active, self.generation == run else { return }
            self.receive(data)
        }
        do {
            // Use transport type 2 for a Wi-Fi accessory connection.
            try transport.start(withIdentifier: configuration.deviceID, transportType: 2)
            stage(CWL("已创建本机配件端点（传输类型 2），正在建立 iAP2"))
            try transport.send(IAP2Packet.presence)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    var offer = Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1])
                    // Session 12, File Transfer (type 1), version 2. Optional.
                    if configuration.cluster?.ultra != nil { offer.append(contentsOf: [12, 1, 2]) }
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                        payload: offer)
                    try self.transport.send(syn.encoded())
                } catch { self.finish(CWL("本机传输写入失败：{1}", [String(describing: error.localizedDescription)])) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.active, self.generation == run, !self.requested, !self.controlVerified else { return }
                // Older iPhones may finish identification before announcing CarPlay availability.
                // Keep the existing outer deadline and wait for the real availability notification.
                if self.linked && self.authenticated && self.identified { return }
                self.finish(CWL("会话启动超时（链路={1}，认证={2}，识别={3}）", [String(describing: self.linked), String(describing: self.authenticated), String(describing: self.identified)]))
            }
            DispatchQueue.main.asyncAfter(deadline: startupDeadline) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                if self.receivedVideo { return }
                if !self.identified && !self.controlVerified {
                    self.finish(CWL("本机 CarPlay 启动超时，配件识别尚未完成。"))
                } else if !self.requested && !self.controlVerified {
                    self.finish(CWL("配件识别已完成，iPhone 尚未允许启动 CarPlay。"))
                } else if self.expectsLocalControl && !self.controlVerified {
                    if configuration.niuControlRoute.isBluetooth || configuration.usesBLELocalSession {
                        self.finish(CWL("本机 CarPlay 在 45 秒内未通过控制验证。请让 iPhone 连接可用 Wi-Fi 后重试，仪表仍使用蓝牙。"))
                    } else if configuration.niuControlRoute != .network {
                        self.finish(!self.sawStartupTCP
                            ? CWL("仪表已连接，但未收到本机 CarPlay 回连。可让 iPhone 和仪表加入同一外部热点后重试。")
                            : CWL("已收到本机 CarPlay 回连，但控制验证未完成。请重试或导出日志。"))
                    } else if configuration.usesLocalIOS16Compatibility && self.milestone == nil {
                        self.finish(CWL("已请求启动 CarPlay，45 秒内未收到控制连接。请检查 Wi-Fi 后重试。"))
                    } else {
                        self.finish(CWL("CarPlay 控制连接尚未通过验证，请检查 Wi-Fi 后重试。"))
                    }
                } else if self.expectsLocalControl {
                    if #available(iOS 17, *) { return }
                    switch self.milestone {
                    case .record:
                        self.finish(CWL("CarPlay 已开始会话，但 45 秒内未请求视频流。"))
                    case .screenSetup:
                        self.finish(CWL("CarPlay 已请求视频流，但 45 秒内未连接视频通道。"))
                    case .videoTCP:
                        self.finish(CWL("CarPlay 视频通道已连接，但 45 秒内未收到首个关键帧。"))
                    default:
                        self.finish(CWL("CarPlay 控制连接已通过验证，但 45 秒内未收到首帧。"))
                    }
                }
            }
        } catch { finish(CWL("本机传输失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    func stop() {
        awaitingListener = false
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        configuration?.cluster?.clearRoute()
        guidanceStarted = false
        musicStarted = false
        receivedMusic = false
        artworkSession = nil
        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; controlVerified = false; receivedVideo = false
        milestone = nil
    }
    func noteStartupMilestone(_ next: CarPlayMediaSession.StartupMilestone) {
        guard active, expectsLocalControl, !receivedVideo,
              next.rawValue > (milestone?.rawValue ?? -1) else { return }
        milestone = next
        if next == .controlTCP { sawStartupTCP = true }
    }
    func didVerifyControl() {
        guard active, !controlVerified else { return }
        controlVerified = true
        stage(CWL("CarPlay 控制连接已验证，等待视频"))
    }
    func didReceiveVideo() {
        guard active else { return }
        receivedVideo = true
        startGuidanceIfNeeded()
    }

    private func updateMusicSubscription() {
        guard active, authenticated, identified, receivedVideo, let cluster = configuration?.cluster,
              cluster.ultra != nil else { return }
        if UltraCenterContent.load() == .map {
            if musicStarted { try? send(IAP2Message(id: 0x5002)) }
            musicStarted = false
            receivedMusic = false
            cluster.clearMusic()
            return
        }
        guard !musicStarted else { return }
        do {
            try send(AccessoryMessages.startNowPlaying(artwork: artworkSession != nil))
            musicStarted = true
            let run = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.active, self.generation == run, self.musicStarted, !self.receivedMusic else { return }
                self.onLog?(CWL("Ultra 尚未收到歌曲信息，重试一次，继续显示地图。"))
                try? self.send(AccessoryMessages.startNowPlaying(artwork: self.artworkSession != nil))
            }
        } catch {
            onLog?(CWL("Ultra 未能订阅歌曲信息，继续显示地图。"))
        }
    }

    func startGuidanceIfNeeded() {
        updateMusicSubscription()
        guard active, authenticated, identified, receivedVideo, !guidanceStarted,
              let cluster = configuration?.cluster, cluster.supportsGuidance, cluster.mode == .custom || cluster.ultra != nil else { return }
        do {
            try send(AccessoryMessages.startRouteGuidance())
            guidanceStarted = true
        } catch {
            onLog?(CWL("未能订阅转向提示，继续显示地图。"))
        }
    }
    // The normal network listener remains bound to the same port. DHCP may have
    // changed the address to advertise to the new local CarPlay endpoint. This is
    // also used before any video stream arrives, so do not require receivedVideo.
    func rebuildDashboardSource(address: String) -> Bool {
        guard active, expectsLocalControl, var live = configuration,
              live.niuControlRoute == .network, let identity else { return false }
        live.address = address
        startupDeadline = .now() + 45
        sawStartupTCP = false
        beginSession(configuration: live, identity: identity, expectsLocalControl: true, restarting: true)
        return true
    }

    /// The listener has changed. Start a fresh endpoint, including identification
    /// and authentication; never carry a prior session's 0x4300 into this attempt.
    func resumeControl(on live: ReceiverConfiguration) {
        guard active, expectsLocalControl, !hasControlOrVideo, let previous = configuration, let identity,
              previous.niuControlRoute.canResume(on: live.niuControlRoute) else { return }
        beginSession(configuration: live, identity: identity, expectsLocalControl: true, restarting: true)
    }

    private func scheduleControlRetries(_ live: ReceiverConfiguration) {
        let run = generation
        let route = live.niuControlRoute
        for delay in route.retryDelays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.active, self.generation == run, !self.hasControlOrVideo,
                      !self.awaitingListener, self.configuration?.niuControlRoute == route else { return }
                if route.shouldRebind(after: delay, verified: self.controlVerified, video: self.receivedVideo),
                   let recover = self.onControlTimeout {
                    self.awaitingListener = true
                    self.stage(CWL("{1} 6 秒内未通过控制验证，正在切换监听方式", [route.label]))
                    recover(route)
                    return
                }
                do { try self.requestSession(live) }
                catch { self.finish(CWL("会话重试失败：{1}", [error.localizedDescription])) }
            }
        }
    }

    private func requestSession(_ configuration: ReceiverConfiguration, includeWiFi: Bool = true) throws {
        let wifi: AccessoryMessages.WiFi?
        let route = configuration.niuControlRoute
        if !includeWiFi || !route.sendsWiFi(localBLE: expectsLocalControl && configuration.usesBLELocalSession) {
            wifi = nil
        } else {
            wifi = try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        }
        if route != .network {
            onLog?(CWL("本机 CarPlay 请求 · {1} · 端口 {2} · {3}",
                       [route.label, String(configuration.port), wifi == nil ? CWL("不发送 Wi-Fi 配置") : CWL("附带 Wi-Fi 配置")]))
        }
        // 记录 0x4301 实际携带的地址类型/接口/端口/公钥长度，不输出完整地址或公钥。
        let interface = ReceiverConfiguration.localIPv4Interfaces().first {
            $0.address == configuration.controlAddress
        }?.name ?? (configuration.niuControlRoute.loopback ? "lo0" : "-")
        onLog?(CWL("0x4301 字段 · {1} · 地址 {2} · 接口 {3} · 端口 {4} · 公钥 {5} 字节 · {6}",
                   [route.label, NiuLocalAddressDiagnostic.maskedIPv4(configuration.controlAddress),
                    interface, String(configuration.port), String(configuration.controlPublicKey?.count ?? 0),
                    wifi == nil ? CWL("不发送 Wi-Fi 配置") : CWL("附带 Wi-Fi 配置")]))
        let installed = configuration.carPlayMode == .ultra ? configuration.cluster?.ultra?.negotiated : nil
        try send(AccessoryMessages.startSession(address: configuration.controlAddress, port: configuration.port,
            deviceID: configuration.deviceID, wifi: wifi, airPlayPublicKey: configuration.controlPublicKey,
            theme: installed.map { ($0.identifier, $0.version, $0.minimumSDKVersion) }))
        if let installed {
            onLog?(CWL("Ultra 0x4301 已发送：传输组 {1}，SDK {2}，主题 {3}，版本 {4}。",
                       [wifi == nil ? "0" : "1", installed.minimumSDKVersion, installed.identifier, String(installed.version)]))
        } else if configuration.carPlayMode == .ultra {
            onLog?(CWL("Ultra 0x4301 已发送，未附带主题或 SDK。"))
        }
    }
    private func retryAfterNetworkHandoff(_ configuration: ReceiverConfiguration, includeWiFi: Bool) {
        let run = generation
        let alreadyRestarted = restartedAfterHandoff
        for delay in (alreadyRestarted ? [2.0, 5.0, 9.0] : [2.0, 5.0]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.active, self.generation == run, self.milestone == nil,
                      !self.controlVerified, !self.receivedVideo,
                      ReceiverConfiguration.wifiIPv4Address() == configuration.address else { return }
                do { try self.requestSession(configuration, includeWiFi: includeWiFi) }
                catch { self.finish(CWL("会话重试失败：{1}", [String(describing: error.localizedDescription)])) }
            }
        }
        guard !alreadyRestarted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.active, self.generation == run, self.milestone == nil,
                  !self.controlVerified, !self.receivedVideo, let identity = self.identity,
                  ReceiverConfiguration.wifiIPv4Address() == configuration.address else { return }
            self.onLog?(CWL("Wi-Fi 切换后仍未收到本机控制连接，保留接收端，重建本机 CarPlay 配件端点。"))
            self.start(configuration: configuration, identity: identity, restartedAfterHandoff: true)
        }
    }
    private func stage(_ message: String) { onLog?(message); onStage?(message) }
    private func finish(_ message: String) { onLog?(message); stop(); onFinished?(message) }
    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }
    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
            session: session, payload: message.encoded()).encoded())
        onLog?(String(format: CWL("发送 iAP2 消息 0x%04X"), message.id))
    }
    private func receive(_ data: Data) {
        guard active else { return }
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence: onLog?(CWL("本机 iOS 服务已响应 iAP2 在线探测"))
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 { throw ProtocolError.malformed(CWL("iOS 重置了 iAP2 链路")) }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw ProtocolError.malformed(CWL("iAP2 SYN 长度不足")) }
                        session = packet.payload[packet.payload.startIndex + 10]
                        if configuration?.cluster?.ultra != nil {
                            let offer = Array(packet.payload)
                            artworkSession = nil
                            for i in stride(from: 10, through: offer.count - 3, by: 3) {
                                if offer[i + 1] == 0 { session = offer[i] }
                                if offer[i] == 12, offer[i + 1] == 1, offer[i + 2] == 2 { artworkSession = 12 }
                            }
                            if session == artworkSession { artworkSession = nil }
                        }
                        linked = true; try ack(); stage(CWL("本机 iAP2 链路已连接，正在等待配件认证"))
                        continue
                    }
                    guard linked, packet.session == session || packet.session == artworkSession, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    if packet.session == artworkSession {
                        if musicStarted, let reply = configuration?.cluster?.receiveCover(packet.payload) {
                            sequence &+= 1
                            let response = IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
                                                      session: packet.session, payload: reply)
                            try? transport.send(response.encoded())
                        }
                        continue
                    }
                    guard messageBytes.count + packet.payload.count <= 65535 else { throw ProtocolError.limitExceeded(CWL("iAP2 控制消息重组")) }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256 + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw ProtocolError.malformed(CWL("控制消息长度")) }
                        guard messageBytes.count >= count else { break }
                        let bytes = Data(messageBytes.prefix(count))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        if bytes[4] == 0x50, bytes[5] == 1 {
                            if musicStarted, let update = try? IAP2Message.parse(bytes) {
                                configuration?.cluster?.receive(update)
                                if !receivedMusic {
                                    receivedMusic = true
                                    onLog?(CWL("Ultra 已收到歌曲信息，封面通道 {1}。", [artworkSession == nil ? "0" : "1"]))
                                }
                            }
                            continue
                        }
                        // A malformed optional guidance TLV must not end CarPlay.
                        if bytes[4] == 0x52, bytes[5] == 1 || bytes[5] == 2 {
                            if guidanceStarted, let update = try? IAP2Message.parse(bytes) {
                                configuration?.cluster?.receive(update)
                            }
                            continue
                        }
                        try handle(IAP2Message.parse(bytes))
                        if !active { return }
                    }
                }
            }
        } catch { finish(CWL("本机配件会话失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    private func handle(_ message: IAP2Message) throws {
        guard let identity, let configuration else { return }
        onLog?(String(format: CWL("收到 iAP2 消息 0x%04X"), message.id))
        switch message.id {
        case 0xaa00:
            try send(IAP2Message(id: 0xaa01, parameters: [IAP2Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else { throw ProtocolError.malformed(CWL("缺少认证挑战")) }
            try send(IAP2Message(id: 0xaa03, parameters: [IAP2Parameter(id: 0, value: identity.sign(challenge: challenge))]))
        case 0xaa04: finish(CWL("iOS 拒绝了配件认证（0xAA04）"))
        case 0xaa05: authenticated = true; stage(CWL("iOS 已接受配件认证"))
        case 0x1d00:
            let ultra = configuration.carPlayMode == .ultra
            try send(AccessoryMessages.identification(name: configuration.name, deviceID: configuration.deviceID,
                routeGuidance: configuration.cluster?.supportsGuidance == true, requestUltra: ultra,
                nowPlaying: configuration.cluster?.ultra != nil))
            if ultra {
                onLog?(CWL("Ultra 无线主题识别字段：{1}。", ["24/5"]))
            }
        case 0x1d02: identified = true; stage(CWL("iOS 已接受配件识别，正在等待 CarPlay 可用通知"))
        case 0x1d03:
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish(CWL("iOS 拒绝了配件识别（0x1D03）：{1}", [String(describing: rejected)]))
        case 0x4300:
            guard authenticated, identified else { throw ProtocolError.malformed(CWL("认证或识别完成前收到 CarPlay 可用通知")) }
            let ultra = configuration.carPlayMode == .ultra
            if ultra {
                let status = AccessoryMessages.themeStatus(message)
                if !hasControlOrVideo, !requested, let dashboard = configuration.cluster?.ultra {
                    dashboard.setAvailable(status.allowsTheme(for: dashboard.attempt))
                }
                switch status {
                case .available: onLog?(CWL("CarPlay Ultra：iPhone 报告主题可用（themeAssets=1）。"))
                case .unavailable: onLog?(CWL("CarPlay Ultra：iPhone 报告主题不可用（themeAssets=0）。"))
                case .omitted: onLog?(CWL("Ultra 0x4300 未提供 themeAssets，使用兼容视频。"))
                case .invalid: onLog?(CWL("Ultra 0x4300 的主题状态格式无效。"))
                }
            }
            for group in message.parameters {
                if ultra && group.id == 2 { continue }
                let nested = try IAP2Parameter.parse(group.value)
                if let value = nested.first(where: { $0.id == 0 })?.value.first {
                    onLog?(CWL("CarPlay 可用传输 {1}：{2}", [String(describing: group.id), String(describing: value)]))
                }
            }
            if hasControlOrVideo || awaitingListener || (!expectsLocalControl && requested) { return }
            if configuration.carLinkVehiclePort != nil {
                // BLE handoff already joined this network. Keep the current association.
                guard !requested, ReceiverConfiguration.wifiIPv4Address() == configuration.address else { return }
                try requestSession(configuration, includeWiFi: false)
                requested = true
                stage(CWL("已沿用当前车机 Wi-Fi 请求启动本机 CarPlay，正在等待控制连接。"))
                retryAfterNetworkHandoff(configuration, includeWiFi: false)
                return
            }
            if configuration.retriesLocalSourceAfterWiFiChange, requested { return }
            // v26 NX Pro: phone already joined the instrument hotspot before
            // CarPlay starts. A first 4301 carrying the Wi-Fi group can make
            // iOS try to re-join Wi-Fi instead of connecting back to the
            // control listener (2026-12-25 log: auth/identification/4300 all
            // passed, no control TCP). Refresh the advertised address from
            // the current Wi-Fi interface and send the first request without
            // the Wi-Fi group; scheduled retries still carry the group.
            var liveConfiguration = configuration
            if configuration.niuControlRoute == .network, expectsLocalControl,
               let current = ReceiverConfiguration.wifiIPv4Address(), current != configuration.address {
                onLog?("兼容 Wi-Fi：启动前本机地址已变化 \(configuration.address) -> \(current)，按当前地址请求")
                liveConfiguration.address = current
                self.configuration = liveConfiguration
            }
            let alreadyOnInstrumentWiFi = configuration.niuControlRoute == .network && expectsLocalControl
                && ReceiverConfiguration.wifiIPv4Address() == liveConfiguration.address
            try requestSession(liveConfiguration, includeWiFi: !alreadyOnInstrumentWiFi)
            if alreadyOnInstrumentWiFi {
                onLog?("兼容 Wi-Fi：已在仪表热点上，首发启动请求不带 Wi-Fi 组，后续重试带组")
            }
            onLog?("启动请求 Wi-Fi 组：SSID=\(configuration.ssid) 信道=\(configuration.wifiChannel) 加密=\(configuration.password.isEmpty ? "开放" : "WPA")")
            if !requested && expectsLocalControl && configuration.retriesLocalSourceAfterWiFiChange {
                retryAfterNetworkHandoff(liveConfiguration, includeWiFi: true)
            } else if !requested && expectsLocalControl {
                scheduleControlRetries(liveConfiguration)
                // v24 build marker. (2026-12-24 实车): 4301 重发 3/6/9 秒仍无控制连接时，
                // 只重发请求无效，疑似 iOS 忽略了旧端点的启动请求。12 秒仍
                // 无控制/视频则重建整个 iAP2 端点会话（新 4300→4301），
                // 而不是等首帧超时放弃。只重建一次，避免循环。
                if !restartedAfterHandoff {
                    let rebuildRun = generation
                    DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                        guard let self, self.active, self.generation == rebuildRun,
                              !self.controlVerified, !self.receivedVideo, self.milestone == nil,
                              let identity = self.identity else { return }
                        self.onLog?("兼容 Wi-Fi：12 秒无 CarPlay 控制连接，重建本机配件端点整会话重试")
                        self.start(configuration: liveConfiguration, identity: identity,
                                   restartedAfterHandoff: true)
                    }
                }
                // Fork NX Pro 实车：2 秒无控制连接先发不带 Wi-Fi 组的请求。
                let run = generation
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self, self.active, self.generation == run, !self.controlVerified else { return }
                    do {
                        self.onLog?("无控制连接，重试启动请求（不带 Wi-Fi 组）")
                        try self.requestSession(liveConfiguration, includeWiFi: false)
                    } catch { self.finish(CWL("会话重试失败：{1}", [String(describing: error)])) }
                }
            }
            requested = true
            stage(expectsLocalControl
                ? CWL("已请求在 {1}:{2} 启动 CarPlay，会话正在等待 TCP 连接", [configuration.niuControlRoute == .network ? configuration.address : configuration.niuControlRoute.label, String(describing: configuration.port)])
                : CWL("已向 {1}（{2}:{3}）请求 CarPlay。请保持此 App 运行并查看 iPad 画面。", [String(describing: configuration.name), String(describing: configuration.address), String(describing: configuration.port)]))
        default: onLog?(String(format: CWL("未处理的配件消息 0x%04X"), message.id))
        }
    }
}
