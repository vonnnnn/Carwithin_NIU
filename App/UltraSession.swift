import Foundation
import CryptoKit

/// All transport state belongs to the receiver's serial queue. Neither the
/// listener nor the per-lane cipher is reused after the connection closes.
final class UltraSession {
    private enum Kind: String {
        case iap = "E9459FD0-BCAD-4C45-820F-1E72447EF2F2"
        case high = "FF4A6720-F2BE-4F56-A3E1-DB3B4E37D634"
        case normal = "3E2F3C61-AAD0-42CB-A8AA-BF22186DA62E"
        case ui = "07D9F906-8D64-4B54-A808-A20BCA2C51C2"

        var feature: String {
            switch self {
            case .iap: return "iAPChannel"
            case .ui: return "uiSync"
            case .high, .normal: return "vehicleStateProtocol"
            }
        }

        var label: String {
            switch self {
            case .ui, .iap: return feature
            case .normal: return "vehicleStateProtocol/normal"
            case .high: return "vehicleStateProtocol/high"
            }
        }
    }

    private final class Lane {
        let id: Int
        let listener: MediaTCPListener
        let cipher: ControlCipher
        var connection: MediaTCPConnection?
        var frames = UltraFrames()
        var stage = "TCP"
        init(id: Int, listener: MediaTCPListener, secret: SymmetricKey, seed: String) {
            self.id = id
            self.listener = listener
            let salt = "DataStream-Salt" + seed
            cipher = ControlCipher(
                readKey: PairVerify.derive(secret, salt: salt, info: "DataStream-Output-Encryption-Key"),
                writeKey: PairVerify.derive(secret, salt: salt, info: "DataStream-Input-Encryption-Key"))
        }
        func send(_ data: Data) throws {
            guard let connection else { return }
            try connection.send(cipher.encrypt(data))
        }
        func stop() {
            listener.stop()
            connection?.stop()
            connection = nil
        }
    }

    private let queue: DispatchQueue
    private let peer: String
    private let secret: SymmetricKey
    private let dashboard: UltraDashboard
    private let vehicle: UltraVehicle
    private var sync: UltraSync?
    private var clusterTraceCount = 0
    private var ignoredUIFrames = 0
    private var centerSync: UltraSync?
    private var features = Set<String>()
    private var lanes = [Kind: Lane]()
    private var seeds = Set<UInt64>()
    private var timer: DispatchSourceTimer?
    private var loggedVehicle = false
    private var iap = UltraIAPLink()
    private var iapReady = false
    private var iapOpened = false
    private var iapFailed = false
    private var iapMessages = 0
    var sendIAP: ((Data) -> Bool)?
    var onGuidance: ((IAP2Message) -> Void)?
    var log: ((String) -> Void)?

    init(queue: DispatchQueue, peer: String, secret: SymmetricKey, dashboard: UltraDashboard) {
        self.queue = queue
        self.peer = peer
        self.secret = secret
        self.dashboard = dashboard
        vehicle = UltraVehicle(labels: [CWL("电量"), CWL("续航里程"), CWL("前轮胎压"), CWL("后轮胎压")],
                               sample: dashboard.readings, speedScale: dashboard.speedScale)
    }

    var managesPanels: Bool { features.contains("uiSync") }
    var onUIConnected: (() -> Void)?
    private(set) var uiRequested = false

    func negotiate(_ proposed: [String], canDecodeHEVC: Bool) -> [String] {
        if dashboard.attempt == .local {
            log?(CWL("本地仪表使用普通 CarPlay 视频，不请求原厂 uiSync。"))
            return []
        }
        let enabled = UltraProfile.enabled(proposed, installed: dashboard.selection != nil,
                                           canDecodeHEVC: canDecodeHEVC, attempt: dashboard.attempt)
        features = Set(enabled)
        log?(CWL("Ultra 协商结果：{1}", [enabled.isEmpty ? "—" : enabled.joined(separator: ", ")]))
        if !managesPanels {
            log?(CWL("Ultra 使用兼容视频：主题可用 {1}，手机支持 uiSync {2}、HEVC {3}。",
                     [flag(dashboard.selection != nil), flag(proposed.contains("uiSync")), flag(proposed.contains("hevc"))]))
        }
        return enabled
    }

    private func flag(_ value: Bool) -> String { value ? "1" : "0" }

    func decorate(_ info: inout [String: Any]) {
        if features.contains("vehicleStateProtocol") { info["vehicleStateProtocolInfo"] = vehicle.info }
        guard managesPanels, let theme = dashboard.negotiated,
              var displays = info["displays"] as? [[String: Any]],
              let alt = displays.firstIndex(where: { $0["type"] as? Int == 111 }) else { return }
        let panels = UltraProfile.panels(displays, center: theme.center, cluster: theme.cluster,
                                         attempt: dashboard.attempt, mainBar: dashboard.mainBar)
        guard panels.count == 2 else { return }
        info["modes"] = UltraProfile.modes(info["modes"] as? [String: Any] ?? [:],
                                           attempt: dashboard.attempt, mainBar: dashboard.mainBar)
        if dashboard.mainBar == .sidebar {
            log?(CWL("Ultra 已请求传统侧栏，110 使用普通主屏，111 保留原厂仪表同步。栏位由 iOS 决定。"))
        }
        displays[alt]["primaryInputDevice"] = 3
        displays[alt]["features"] = 10
        // DPManaged controls the initial cluster scene. A standard map URL
        // here would ask the phone to start a different UI on that stream.
        displays[alt].removeValue(forKey: "initialURL")
        info["displays"] = displays
        info["hidDevices"] = (info["hidDevices"] as? [[String: Any]] ?? []) + [CarPlayInfo.clusterNavigationDevice()]
        info["uiSyncInfo"] = [String: Any]()
        info["hevcInfo"] = [String: Any]()
        info["displayPanels"] = panels
        log?(CWL("Ultra 原厂 Luau 数据模块：{1}/3，速度字形：{2}。", [String(theme.modules ?? 0), flag(theme.digits != nil)]))
        log?(CWL("Ultra 屏幕声明：{1}，110 → {2}，111 → {3}，已声明 hevcInfo 和 uiSyncInfo。",
                 [dashboard.mainBar == .sidebar ? "110 CarPlay / 111 DPManaged" : "DPManaged", theme.center, theme.cluster]))
    }

    var uiStatus: String {
        guard managesPanels else { return "off" }
        guard let lane = lanes[.ui] else { return "no-SETUP" }
        guard lane.connection != nil else { return "no-TCP" }
        let center = dashboard.mainBar == .sidebar ? "standard" : flag(centerSync?.ready == true)
        return "center=" + center + ",cluster=" + flag(sync?.ready == true)
    }

    // Request the independent link only after RECORD and the event socket
    // are both ready. Never feed accessory data to the vehicle or UI decoders.
    func startIAP() {
        guard features.contains("iAPChannel") else { return }
        iapReady = true
        guard !iapOpened, !iapFailed,
              let packet = try? iap.opening(), let sendIAP else { return }
        iapOpened = sendIAP(packet)
        log?(CWL("Ultra iAPChannel：已发送链路探测和 SYN {1}。", [flag(iapOpened)]))
    }

    func receiveIAP(_ data: Data) {
        guard features.contains("iAPChannel"), !iapFailed, !data.isEmpty else { return }
        do {
            let linked = iap.linked
            let result = try iap.receive(data)
            for reply in result.replies {
                guard sendIAP?(reply) == true else { throw ProtocolError.malformed("iAPChannel ACK") }
            }
            if iap.linked && !linked {
                log?(CWL("Ultra iAPChannel：iAP2 链路协商完成。"))
            }
            for message in result.messages {
                iapMessages += 1
                if iapMessages <= 6 {
                    log?(CWL("Ultra iAPChannel 收到控制消息 {1}。", [String(format: "0x%04X", message.id)]))
                }
                if message.id == 0x5201 || message.id == 0x5202 { onGuidance?(message) }
            }
        } catch {
            if let lane = lanes[.iap] { close(lane.id) }
            iapFailed = true
            log?(CWL("Ultra iAPChannel 链路异常，暂停此通道，保留视频和布局同步。"))
        }
    }

    func logIAPStatus() {
        guard features.contains("iAPChannel") else { return }
        log?(CWL("Ultra iAPChannel：130 请求 {1}，TCP {2}，链路 {3}，控制消息 {4}。",
                 [flag(lanes[.iap] != nil), flag(lanes[.iap]?.connection != nil),
                  flag(iap.linked && !iapFailed), String(iapMessages)]))
    }

    var usesConsole: Bool {
        dashboard.mainBar == .factory && dashboard.attempt == .managed &&
            managesPanels && dashboard.negotiated?.consoleProfile != nil
    }
    var onConsoleRetry: ((Bool) -> Void)?
    private var centerFrames = 0
    private var lastSample: UltraCenterSample?
    private var centerLogs = 0
    private var confirmedLogged = false
    private var retryCount = 0
    private var probeID = 0

    // VT delivers on its own callback thread. Keep only the timestamp and
    // aggregate luma, and route all protocol work to the owning media queue.
    func decodedCenter(_ seconds: Double?, sample: UltraCenterSample?) {
        queue.async { [weak self] in
            guard let self, self.centerSync?.console != nil else { return }
            self.centerFrames += 1
            self.centerSync?.consoleFrame(seconds)
            if let sample {
                let changed = self.lastSample?.blank != sample.blank
                self.lastSample = sample
                if changed {
                    self.reportConsole(sample.blank ? "flat" : "content", pts: seconds != nil)
                }
            }
            self.checkConfirmation()
        }
    }

    private func checkConfirmation() {
        guard let console = centerSync?.console else { return }
        if console.confirmed && !confirmedLogged { reportConsole("confirmed") }
        confirmedLogged = console.confirmed
    }

    private func reportConsole(_ event: String, pts: Bool? = nil) {
        guard let console = centerSync?.console else { return }
        let sample = lastSample.map { "\($0.minimum)–\($0.maximum)" } ?? "—"
        let time = pts.map { " pts=" + flag($0) } ?? ""
        let detail = console.status + " frames=\(centerFrames) Y=\(sample)" + time
        guard centerLogs < 32 || event == "confirmed" || event == "retry" else { return }
        centerLogs += 1
        log?(CWL("Ultra 主屏 110 诊断（{1}） {2}", [event, detail]))
    }

    private func armConsole(_ lane: Lane) {
        guard centerSync?.console != nil else { return }
        probeID &+= 1
        let run = probeID
        centerLogs = 0
        retryCount = 0
        confirmedLogged = false
        reportConsole("REQUEST_LAYOUT+ALLOW_LAYOUT_CHANGE")
        // A static placeholder may be the only frame the phone ever sends.
        // Recheck on a timer independent of packet arrivals, without restarting
        // either stream, releasing resources, or resetting the cluster.
        for delay in [1, 3, 6, 10] {
            queue.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self, weak lane] in
                guard let self, let lane, self.lanes[.ui] === lane, self.probeID == run,
                      self.centerSync?.ready == true, let console = self.centerSync?.console,
                      let display = self.dashboard.negotiated?.center else { return }
                let blank = self.lastSample?.blank == true || self.centerFrames == 0
                let retry = delay >= 3 && delay < 10 && self.retryCount < 2 &&
                    (blank || (!console.confirmed && self.retryCount == 0))
                do {
                    if delay == 1 || retry {
                        let packets = try self.centerSync?.refreshConsole(display: display, layout: retry) ?? []
                        for packet in packets { try lane.send(UltraFrames.pack(packet)) }
                    }
                    if retry {
                        self.retryCount += 1
                        self.onConsoleRetry?(blank && self.dashboard.view != .cluster && delay >= 6)
                    }
                    self.reportConsole(retry ? "retry" : "check")
                } catch {
                    self.reportConsole("send-failed")
                }
            }
        }
    }

    private func beginUI(_ lane: Lane, attempt: Int) {
        guard lanes[.ui] === lane, let theme = dashboard.negotiated else { return }
        if sync?.ready == true && (dashboard.mainBar == .sidebar || centerSync?.ready == true) { return }
        guard attempt <= 4 else {
            log?(CWL("Ultra 130 布局握手超时：{1}，继续等待手机响应。", [uiStatus]))
            if let current = sync, let packet = current.pendingClusterHandshake {
                // A phone can start the instrument plugin late after backgrounding.
                // Replay only this unanswered packet, never restart the center.
                let session = current.sessionNumber
                for seconds in [10, 40] {
                    queue.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self, weak lane] in
                        guard let self, let lane, self.lanes[.ui] === lane, self.dashboard.view != .main,
                              self.sync?.sessionNumber == session, self.sync?.pendingClusterHandshake == packet else { return }
                        do {
                            try lane.send(UltraFrames.pack(packet))
                            self.log?(CWL("Ultra 130 仪表仍未同步，按原会话序号 {1} 补发握手。", [String(session)]))
                        } catch { self.log?(CWL("Ultra 130 布局握手发送失败，保留视频会话。")) }
                    }
                }
            }
            if sync?.ready != true && clusterTraceCount == 0 {
                log?(CWL("Ultra 130 仪表未应答，未发送地图请求。主题 {1}，版本 {2}，忽略帧数 {3}。",
                         [theme.identifier, String(theme.version), String(ignoredUIFrames)]))
            }
            return
        }
        do {
            if let reset = try sync?.bootstrapCluster(display: theme.cluster, attempt: attempt) {
                try lane.send(UltraFrames.pack(reset))
            }
            // Start the instrument panel first. Allow a phone-initiated center
            // RESET before proactively starting the independent center session.
            if attempt == 1, dashboard.mainBar == .factory {
                let display = theme.center
                queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self, weak lane] in
                    guard let self, let lane, self.lanes[.ui] === lane,
                          self.centerSync?.sessionNumber == 0 else { return }
                    do {
                        if let reset = try self.centerSync?.begin(display: display) {
                            try lane.send(UltraFrames.pack(reset))
                        }
                    } catch { self.reportConsole("reset-failed") }
                }
            } else if dashboard.mainBar == .factory, centerSync?.ready != true,
                      let reset = try centerSync?.begin(display: theme.center) {
                try lane.send(UltraFrames.pack(reset))
            }
            if let state = sync, !state.ready {
                log?(CWL("Ultra 130 仪表等待确认，序号 {1}，布局 {2}，尚未发送地图布局请求。",
                         [String(state.sessionNumber), state.selected.layout.name]))
            }
            if sync?.awaitingPeerConfirmation == true {
                log?(CWL("Ultra 130 重发仪表 RESET_COMPLETE，等待手机确认。"))
            } else {
                log?(CWL("Ultra 130 已发送 RESET，第 {1} 次，{2}。", [String(attempt), uiStatus]))
            }
            queue.asyncAfter(deadline: .now() + .seconds(attempt)) { [weak self, weak lane] in
                guard let lane else { return }
                self?.beginUI(lane, attempt: attempt + 1)
            }
        } catch {
            log?(CWL("Ultra 130 布局握手发送失败，保留视频会话。"))
            close(lane.id)
        }
    }

    private func receiveUI(_ frame: UltraFrames.Frame, lane: Lane) throws {
        guard let theme = dashboard.negotiated else { return }
        guard frame.isUICommand else {
            ignoredUIFrames += 1
            if ignoredUIFrames <= 2 {
                log?(CWL("Ultra 130 忽略非标准布局帧，comm={1}，sync={2}，长度 {3}。",
                         [flag(frame.isCommunication), flag(frame.receipt != nil), String(frame.message.count)]))
            }
            return
        }
        let panel = try UltraPack.decode(frame.message)
        guard let id = panel["displayUUID"] as? String, id == theme.center || id == theme.cluster else {
            log?(CWL("Ultra 130 忽略未知的物理屏幕。"))
            return
        }
        let center = id == theme.center
        // Standard main video has no Wallpaper session. In particular an
        // unsolicited center RESET must not start a competing factory layout.
        if center && dashboard.mainBar == .sidebar { return }
        let wasReady = center ? centerSync?.ready == true : sync?.ready == true
        let previous = sync?.selected
        let previousRequest = sync?.mapRequestID
        let mapWasConfirmed = sync?.mapConfirmed == true
        let replies: [Data]
        if center {
            do { replies = try centerSync?.receive(panel: panel) ?? [] }
            catch { reportConsole("invalid-message"); return }
        } else {
            let pending = sync?.awaitingPeerConfirmation == true
            replies = try sync?.receive(panel: panel) ?? []
            if !pending && sync?.awaitingPeerConfirmation == true {
                log?(CWL("Ultra 130 已响应手机发起的仪表 RESET，保留手机会话序号。"))
            }
        }
        for reply in replies { try lane.send(UltraFrames.pack(reply)) }
        let ready = center ? centerSync?.ready == true : sync?.ready == true
        if ready != wasReady {
            log?(CWL("Ultra 130 屏幕同步：{1}，{2}。", [id, uiStatus]))
        }
        if center {
            if ready && !wasReady { armConsole(lane) }
            if !ready && wasReady { probeID &+= 1 }
            if let code = centerSync?.lastConsoleCommand, code != 2 && code != 9 {
                reportConsole("RX " + String(code))
            }
            checkConfirmation()
        } else {
            if let trace = sync?.clusterTrace, clusterTraceCount < 24 {
                clusterTraceCount += 1
                log?(CWL("Ultra 130 仪表接收 {1}，应答 {2}，同步 {3}。",
                         [trace, String(replies.count), flag(ready)]))
            }
            if ready, let state = sync, state.mapRequestID != previousRequest {
                let request = state.mapRequestID
                let choice = state.selected
                let layout = choice.layout
                queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self, weak lane] in
                    guard let self, let lane, self.lanes[.ui] === lane,
                          let packet = self.sync?.retryMapIfNeeded(request) else { return }
                    do {
                        try lane.send(UltraFrames.pack(packet))
                        self.log?(CWL("Ultra 130 地图请求未收到确认，已按原序号重发一次。"))
                    } catch {
                        self.log?(CWL("Ultra 130 地图请求重发失败，保留视频会话。"))
                    }
                }
                log?(CWL("Ultra 130 已发送布局请求（命令 5），布局 {1}，配色 {2}，深色 {3}，组件数 {4}，DCA_Map 区域 {5}。",
                         [layout.name, choice.palette.id, flag(choice.dark), String(layout.remoteComponents.count),
                          flag(layout.zones?["DCA_Map"] != nil)]))
            }
            dashboard.sync(sync?.selected, ready: ready)
            if ready, let choice = sync?.selected, !wasReady || previous != choice {
                log?(CWL("Ultra 130 仪表握手就绪，当前布局 {1} · {2}。地图视频请查看 111 采样。",
                         [choice.layout.name, choice.palette.id]))
            }
            if !mapWasConfirmed, sync?.mapConfirmed == true {
                log?(CWL("Ultra 130 手机已确认仪表地图组件，等待 111 视频。"))
            }
        }
    }

    func open(_ request: [String: Any], verified: CarPlayMediaSession.VerifiedMediaStreams?) throws -> [String: Any]? {
        guard let uuid = request["clientTypeUUID"] as? String, let kind = Kind(rawValue: uuid.uppercased()),
              features.contains(kind.feature), lanes[kind] == nil, seeds.count < 64 else { return nil }
        guard let seed = UltraFrames.streamID(request["seed"]), !seeds.contains(seed) else { return nil }
        try verified?.checkScreenID(seed)
        let listener = try MediaTCPListener(queue: queue, peerAddress: peer)
        verified?.rememberScreenID(seed)
        seeds.insert(seed)
        // LIVI reserves streamID 1 for iAP even if another service opens first.
        let id = UltraProfile.streamID(isIAP: kind == .iap, reserved: features.contains("iAPChannel"),
                                       ordinal: seeds.count)
        let lane = Lane(id: id, listener: listener, secret: secret, seed: String(seed))
        lanes[kind] = lane
        if kind == .iap && iapFailed {
            iap = UltraIAPLink()
            iapFailed = false
            iapOpened = false
        }
        if kind == .ui { uiRequested = true }
        log?(CWL("Ultra 已接受 130 请求：{1}", [kind.label]))
        listener.onConnection = { [weak self, weak lane] client in
            guard let self, let lane, self.lanes[kind] === lane, lane.connection == nil else { client.stop(); return }
            lane.listener.stop()
            lane.connection = client
            self.log?(CWL("Ultra 通道 130 已连接：{1}", [kind.label]))
            client.reportsTerminalState = true
            client.onClose = { [weak self, weak lane] end in
                guard let self, let lane, self.lanes[kind] === lane else { return }
                self.close(lane.id)
                let reason: String
                switch end {
                case .eof: reason = "EOF"
                case .ioError(let code): reason = "IO " + String(code)
                case .rejectedInput: reason = "rejectedInput"
                }
                self.log?(CWL("Ultra 130 断开：{1}，原因 {2}，阶段 {3}。", [kind.label, reason, lane.stage]))
            }
            client.onBytes = { [weak self, weak lane] bytes in
                guard let self, let lane, self.lanes[kind] === lane else { return }
                lane.stage = "transport"
                let plain = try lane.cipher.receive(bytes)
                lane.stage = "framing"
                for frame in try lane.frames.receive(plain) {
                    lane.stage = "ack"
                    if let receipt = frame.receipt { try lane.send(receipt) }
                    guard !frame.message.isEmpty else { continue }
                    if kind == .iap {
                        lane.stage = "iAPChannel"
                        if frame.isCommunication { self.receiveIAP(frame.message) }
                        guard self.lanes[kind] === lane else { return }
                        continue
                    }
                    lane.stage = kind == .ui ? "uiSync" : "vehicle"
                    if kind == .ui {
                        do { try self.receiveUI(frame, lane: lane) }
                        catch {
                            self.log?(CWL("Ultra 130 布局消息处理失败，已停止本次布局同步。"))
                            throw error
                        }
                    } else if let reply = try self.vehicle.receive(frame.message) {
                        lane.stage = "reply"
                        try lane.send(UltraFrames.pack(reply))
                        if !self.loggedVehicle {
                            self.loggedVehicle = true
                            self.log?(CWL("Ultra 已响应车辆状态请求（只读）。"))
                        }
                    }
                }
            }
            if kind == .ui, let selection = self.dashboard.selection, let theme = self.dashboard.negotiated {
                self.sync = UltraSync(layouts: theme.layouts, selection: selection,
                                      acceptPeerReset: self.dashboard.attempt == .managed,
                                      requiresDark: theme.requiresDarkCluster)
                var center = selection
                center.dark = self.dashboard.consoleDark
                if self.dashboard.mainBar == .sidebar {
                    self.centerSync = nil
                } else if self.usesConsole, let profile = theme.consoleProfile {
                    self.centerSync = UltraSync(console: profile, selection: center)
                } else {
                    self.centerSync = UltraSync(layouts: [], selection: center, drivesCluster: false)
                }
            } else if kind == .normal || kind == .high { self.startNotifications() }
            client.start()
            if kind == .iap && self.iapReady { self.startIAP() }
            if kind == .ui {
                self.beginUI(lane, attempt: 1)
                self.onUIConnected?()
            }
        }
        return ["type": 130, "streamID": lane.id, "dataPort": listener.port]
    }

    private func startNotifications() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: .milliseconds(500))
        source.setEventHandler { [weak self] in
            guard let self, let lane = self.lanes[.normal]?.connection != nil ? self.lanes[.normal] : self.lanes[.high],
                  lane.connection != nil else { return }
            do {
                if let update = try self.vehicle.update(self.dashboard.readings) {
                    try lane.send(UltraFrames.pack(update))
                }
            } catch { self.close(lane.id) }
        }
        timer = source
        source.resume()
    }

    func close(_ id: Int) {
        guard let kind = lanes.first(where: { $0.value.id == id })?.key else { return }
        lanes.removeValue(forKey: kind)?.stop()
        if kind == .iap {
            iap = UltraIAPLink()
            iapOpened = false
            iapFailed = false
            iapMessages = 0
        }
        if kind == .ui {
            probeID &+= 1
            centerFrames = 0
            lastSample = nil
            sync = nil
            clusterTraceCount = 0
            ignoredUIFrames = 0
            centerSync = nil
            dashboard.sync(nil, ready: false)
        }
        if lanes[.high] == nil && lanes[.normal] == nil {
            timer?.cancel(); timer = nil
            vehicle.resetSubscriptions()
        }
    }

    func stop() {
        iapReady = false
        for lane in Array(lanes.values) { close(lane.id) }
    }
}
