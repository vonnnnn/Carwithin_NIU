import UIKit
import CoreGraphics
import CryptoKit
import Foundation

/// Owns read-only battery telemetry and settings independently of CarPlay connection configuration.
/// CoreBluetooth callbacks and all UI work stay on the main queue.
final class ANTBMSController: NSObject {
    var liveActivityRows: (() -> [SettingsRow])?
    var isReadingEnabled: Bool { bmsEnabledSwitch.isOn }
    var onLiveReading: ((ANTBMSReading?) -> Void)?
    var onImage: ((CGImage?, ANTBMSCardConfiguration) -> Void)?
    var onLog: ((String) -> Void)?
    var aspectRatio: CGFloat = 848 / 480 { didSet { if aspectRatio != oldValue { refreshBMS() } } }
    private var receiving = false
    var recordingVehicleName: String = CWL("电池记录")
    var recordingVehicleID: UUID?
    private let bmsRecordStore = BMSRideRecordStore()
    private let bmsSessionStatus = StatusLabel()
    private let bmsTrend = BMSVoltageTrendView()
    private var bmsSession = ANTBMSSessionStatistics()
    private var bmsSessionStartedAt: Date?
    private var bmsSessionVehicle = ""
    private var bmsSessionVehicleID: UUID?
    private var bmsSessionDevice: UUID?
    private var bmsSessionDeviceName: String?
    private var bmsRecordFilter = BMSRecordFilter()
    private weak var liveBMSRecordSummary: StatusLabel?
    private weak var liveBMSRecordTrend: BMSVoltageTrendView?
    private var liveBMSRecordID: UUID?
    private var bmsSessionMinimumUptime = 0.0
    private var bmsSessionRecordID = UUID()
    private var lastBMSSaveUptime = 0.0
    private weak var rootPage: SettingsPageController?
    private var bmsSessionFamily: BMSFamily?
    private var bmsStructureKey = ""
    private let bmsClient = ANTBMSClient()
    private let bmsOverlay = BMSOverlayPresenter()
    private let bmsEnabledSwitch = UISwitch()
    private let bmsOverlaySwitch = UISwitch()
    private let bmsPosition = ChoiceMenu(items: ANTBMSCardConfiguration.Position.allCases.map(\.title))
    private let bmsCardSize = ChoiceMenu(items: ANTBMSCardConfiguration.Size.allCases.map(\.title))
    private let bmsCardBackground = ChoiceMenu(items: ANTBMSCardConfiguration.Background.allCases.map(\.title))
    private var bmsCardConfiguration = ANTBMSCardConfiguration()
    private let bmsCardStyleControl = ChoiceMenu(items: ANTBMSCardConfiguration.Style.allCases.map(\.title))
    private let bmsLossControl = ChoiceMenu(items: ANTBMSCardConfiguration.LossDisplay.allCases.map(\.title))
    private let bmsPositionStatus = StatusLabel()
    private var bmsFieldSwitches: [ANTBMSCardConfiguration.Field: UISwitch] = [:]
    private let bmsCardPreview = BMSCardPreviewView()
    private let bmsCardPreviewStatus = StatusLabel()
    private let bmsStatus = StatusLabel()
    private let bmsDetails = StatusLabel()
    private let bmsLiveSummary = BMSLiveSummaryView()
    private weak var bmsDevicePage: SettingsPageController?
    private var bmsDeviceList: [BMSScanResults.Device] = []

    override init() {
        super.init()
        configureBMS()
        NotificationCenter.default.addObserver(self, selector: #selector(appWillEnterForeground),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func appWillEnterForeground() {
        refreshBMS(forceSettingsUI: true)
    }

    /// Called for all receiver modes, including sending local CarPlay to an iPad.
    func setReceiving(_ active: Bool) {
        receiving = active
        if active { beginBMSSessionIfNeeded() } else { finishBMSSession() }
    }

    func attach(to surface: UIView) {
        bmsOverlay.attach(to: surface)
        refreshBMS()
    }

    private func page(_ title: String, _ build: @escaping () -> [SettingsSection]) -> SettingsPageController {
        SettingsPageController(title: title, build: build)
    }
    private func reloadVisibleSettings() {
        (rootPage?.navigationController?.topViewController as? SettingsPageController)?.reload()
    }
    private func alert(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        let presenter: UIViewController? = rootPage?.navigationController ?? rootPage
        presenter?.present(alert, animated: true)
    }

    private func configureBMS() {
        bmsEnabledSwitch.isOn = UserDefaults.standard.bool(forKey: "antBMSEnabled")
        bmsEnabledSwitch.addTarget(self, action: #selector(bmsSettingsChanged), for: .valueChanged)
        bmsOverlaySwitch.isOn = UserDefaults.standard.object(forKey: "bmsOverlayOutput") as? Bool ?? true
        bmsOverlaySwitch.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UserDefaults.standard.set(self.bmsOverlaySwitch.isOn, forKey: "bmsOverlayOutput")
            self.refreshBMS()
        }, for: .valueChanged)
        bmsPosition.reappliesSelection = true
        bmsPosition.addTarget(self, action: #selector(bmsCardPositionChanged), for: .valueChanged)
        bmsCardBackground.addTarget(self, action: #selector(bmsCardAppearanceChanged), for: .valueChanged)
        bmsCardConfiguration = ANTBMSCardConfiguration(
            savedFields: UserDefaults.standard.stringArray(forKey: "antBMSCardFields"),
            sizeRawValue: UserDefaults.standard.object(forKey: "antBMSCardSize") as? Int,
            positionRawValue: UserDefaults.standard.object(forKey: "antBMSPosition") as? Int,
            backgroundRawValue: UserDefaults.standard.object(forKey: "antBMSCardBackground") as? Int,
            styleRawValue: UserDefaults.standard.object(forKey: "antBMSCardStyle") as? Int,
            lossDisplayRawValue: UserDefaults.standard.object(forKey: "antBMSCardLoss") as? Int,
            anchorX: UserDefaults.standard.object(forKey: "antBMSCardAnchorX") as? Double,
            anchorY: UserDefaults.standard.object(forKey: "antBMSCardAnchorY") as? Double)
        bmsCardStyleControl.selectedSegmentIndex = bmsCardConfiguration.style.rawValue
        bmsLossControl.selectedSegmentIndex = bmsCardConfiguration.lossDisplay.rawValue
        bmsCardStyleControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.bmsCardConfiguration.style = ANTBMSCardConfiguration.Style(rawValue: self.bmsCardStyleControl.selectedSegmentIndex) ?? .classic
            self.saveBMSCardConfiguration()
        }, for: .valueChanged)
        bmsLossControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.bmsCardConfiguration.lossDisplay = ANTBMSCardConfiguration.LossDisplay(rawValue: self.bmsLossControl.selectedSegmentIndex) ?? .legacy
            self.saveBMSCardConfiguration()
        }, for: .valueChanged)
        bmsCardPreview.onMove = { [weak self] anchor in
            guard let self else { return }
            self.bmsCardConfiguration.customAnchor = anchor
            self.saveBMSCardConfiguration()
        }
        bmsCardSize.selectedSegmentIndex = bmsCardConfiguration.size.rawValue
        bmsPosition.selectedSegmentIndex = bmsCardConfiguration.position.rawValue
        bmsCardBackground.selectedSegmentIndex = bmsCardConfiguration.background.rawValue
        bmsCardSize.addTarget(self, action: #selector(bmsCardSizeChanged), for: .valueChanged)
        for field in ANTBMSCardConfiguration.Field.allCases {
            let control = UISwitch()
            control.isOn = bmsCardConfiguration.fields.contains(field)
            control.addAction(UIAction { [weak self, weak control] _ in
                guard let self, let control else { return }
                guard self.bmsCardConfiguration.set(field, visible: control.isOn) else {
                    control.setOn(true, animated: true)
                    self.alert(CWL("至少显示一项"), CWL("如需隐藏整张卡片，请关闭「读取并显示 BMS」。"))
                    return
                }
                self.saveBMSCardConfiguration()
            }, for: .valueChanged)
            bmsFieldSwitches[field] = control
        }
        bmsDetails.numberOfLines = 0
        bmsDetails.font = .monospacedDigitSystemFont(ofSize: 14, weight: .regular)
        bmsOverlay.onImage = { [weak self] image, configuration in
            self?.onImage?(image, configuration)
        }
        bmsClient.onLog = { [weak self] message in self?.onLog?("BMS：" + message) }
        bmsClient.onChange = { [weak self] in self?.refreshBMS() }
        if bmsEnabledSwitch.isOn { bmsClient.start() }
        refreshBMS()
    }

    @objc private func bmsSettingsChanged() {
        UserDefaults.standard.set(bmsEnabledSwitch.isOn, forKey: "antBMSEnabled")
        if bmsEnabledSwitch.isOn {
            bmsClient.start()
            if receiving { beginBMSSessionIfNeeded() }
        } else { finishBMSSession(); bmsClient.stop() }
        refreshBMS()
        reloadVisibleSettings()
    }

    @objc private func bmsCardSizeChanged() {
        bmsCardConfiguration.size = ANTBMSCardConfiguration.Size(rawValue: bmsCardSize.selectedSegmentIndex) ?? .medium
        saveBMSCardConfiguration()
    }

    @objc private func bmsCardPositionChanged() {
        bmsCardConfiguration.snap(to: ANTBMSCardConfiguration.Position(rawValue: bmsPosition.selectedSegmentIndex) ?? .topRight)
        saveBMSCardConfiguration()
    }
    @objc private func bmsCardAppearanceChanged() {
        bmsCardConfiguration.background = ANTBMSCardConfiguration.Background(rawValue: bmsCardBackground.selectedSegmentIndex) ?? .standard
        saveBMSCardConfiguration()
    }

    private func saveBMSCardConfiguration() {
        UserDefaults.standard.set(bmsCardConfiguration.fields.map(\.rawValue), forKey: "antBMSCardFields")
        UserDefaults.standard.set(bmsCardConfiguration.size.rawValue, forKey: "antBMSCardSize")
        UserDefaults.standard.set(bmsCardConfiguration.position.rawValue, forKey: "antBMSPosition")
        UserDefaults.standard.set(bmsCardConfiguration.background.rawValue, forKey: "antBMSCardBackground")
        UserDefaults.standard.set(bmsCardConfiguration.style.rawValue, forKey: "antBMSCardStyle")
        UserDefaults.standard.set(bmsCardConfiguration.lossDisplay.rawValue, forKey: "antBMSCardLoss")
        UserDefaults.standard.set(bmsCardConfiguration.customAnchor?.x, forKey: "antBMSCardAnchorX")
        UserDefaults.standard.set(bmsCardConfiguration.customAnchor?.y, forKey: "antBMSCardAnchorY")
        bmsCardStyleControl.selectedSegmentIndex = bmsCardConfiguration.style.rawValue
        bmsLossControl.selectedSegmentIndex = bmsCardConfiguration.lossDisplay.rawValue
        bmsPosition.selectedSegmentIndex = bmsCardConfiguration.position.rawValue
        bmsCardSize.selectedSegmentIndex = bmsCardConfiguration.size.rawValue
        bmsCardBackground.selectedSegmentIndex = bmsCardConfiguration.background.rawValue
        for (field, control) in bmsFieldSwitches { control.isOn = bmsCardConfiguration.fields.contains(field) }
        refreshBMS()
        reloadVisibleSettings()
    }

    private func applyBMSCardPreset(_ fields: [ANTBMSCardConfiguration.Field]) {
        var updated = bmsCardConfiguration
        // Replace content only; appearance and custom placement stay intact.
        for field in fields { _ = updated.set(field, visible: true) }
        for field in ANTBMSCardConfiguration.Field.allCases where !fields.contains(field) { _ = updated.set(field, visible: false) }
        for (index, field) in fields.enumerated() { updated.move(field, to: index) }
        bmsCardConfiguration = updated
        for (field, control) in bmsFieldSwitches { control.isOn = bmsCardConfiguration.fields.contains(field) }
        saveBMSCardConfiguration()
    }

    private func refreshBMS(forceSettingsUI: Bool = false) {
        let reading = bmsClient.freshReading
        let feedDashboard = bmsEnabledSwitch.isOn && !bmsClient.isConfirmingSelection
        NiuDashData.feedBMS(reading: feedDashboard ? reading : nil,
                            selectedID: feedDashboard ? bmsClient.selectedID : nil,
                            sampleUptime: feedDashboard ? bmsClient.sample?.uptime : nil)
        onLiveReading?(bmsEnabledSwitch.isOn ? reading : nil)
        if bmsSessionStartedAt != nil, bmsSessionDevice != bmsClient.selectedID || bmsSessionFamily != bmsClient.selectedFamily || bmsClient.isConfirmingSelection {
            finishBMSSession()
            if receiving, bmsEnabledSwitch.isOn { beginBMSSessionIfNeeded() }
        }
        let settingsVisible = forceSettingsUI || (rootPage != nil && UIApplication.shared.applicationState != .background)
        if bmsSessionStartedAt != nil { bmsSession.advanceRecording(to: ProcessInfo.processInfo.systemUptime) }
        if bmsSessionStartedAt != nil, !bmsClient.isConfirmingSelection, let sample = bmsClient.sample, sample.uptime >= bmsSessionMinimumUptime,
           bmsSession.append(sample, now: ProcessInfo.processInfo.systemUptime) {
            if sample.uptime - lastBMSSaveUptime >= 15 {
                checkpointBMSSession(completed: false)
                lastBMSSaveUptime = sample.uptime
                if settingsVisible, let visible = rootPage?.navigationController?.topViewController,
                   visible !== bmsDevicePage {
                    reloadVisibleSettings()
                }
            }
        }
        bmsOverlay.update(enabled: bmsEnabledSwitch.isOn && bmsOverlaySwitch.isOn, reading: reading, status: bmsClient.status,
                          configuration: bmsCardConfiguration)
        guard settingsVisible else { return }
        bmsPositionStatus.text = bmsCardConfiguration.customAnchor.map {
            String(format: CWL("自定义位置 · 横向 %.0f%% · 纵向 %.0f%%"), $0.x * 100, $0.y * 100)
        } ?? bmsCardConfiguration.position.title
        bmsTrend.points = bmsSession.points
        bmsSessionStatus.text = bmsStatisticsText(bmsSession)
        refreshLiveBMSRecord()
        bmsStatus.text = bmsEnabledSwitch.isOn ? bmsClient.status : CWL("BMS 读取已关闭")
        bmsLiveSummary.update(reading, visibleFields: bmsClient.selectedFamily == .xiaoha ? [.charge] : nil)
        if let reading {
            let card = ANTBMSCardConfiguration().fields.map { $0.title + " " + $0.text(reading) }.joined(separator: " · ")
            let temperature = reading.maximumTemperature.map { String(format: "%.0f°C", $0) } ?? "--"
            let mos = reading.mosTemperature.map { String(format: "%.0f°C", $0) } ?? "--"
            let capacity = reading.available.contains("capacity") ? String(format: "%.2f Ah", reading.capacityAh) : "--"
            let remaining = reading.available.contains("remaining") ? String(format: "%.2f Ah", reading.remainingAh) : "--"
            let states = [0: CWL("无状态"), 1: CWL("静止"), 2: CWL("充电"), 3: CWL("待机"), 4: CWL("放电"), 5: CWL("异常")]
            let state = reading.available.contains("state") ? states[reading.stateCode] ?? CWL("未知") : CWL("未提供")
            let protection = reading.available.contains("protection") ? String(format: "0x%llX", reading.protectionBits) : CWL("未提供")
            let warnings = reading.available.contains("warnings") ? String(format: "0x%llX", reading.alarmBits) : CWL("未提供")
            let cells = reading.cells.isEmpty ? CWL("未提供逐串数据") : CWL("电芯槽位 {1} 串", [String(describing: (reading.cells.count))])
            let extra = reading.extraDetails.sorted { $0.key < $1.key }.map { CWL($0.key) + CWL("：") + $0.value }.joined(separator: "\n")
            bmsDetails.text = card + CWL("\n剩余 ") + remaining + CWL(" / 容量 ") + capacity +
                CWL("\n最高温度 ") + temperature + " · MOS " + mos + "\n" + cells +
                CWL("\n状态：") + state + CWL("\n保护位：") + protection + CWL(" · 告警位：") + warnings +
                (extra.isEmpty ? "" : "\n" + extra)
        } else {
            bmsDetails.text = CWL("电量 -- · 电压 -- · 电流 -- · 功率 --\n等待所选板型的有效实时数据。")
        }
        if forceSettingsUI || bmsCardPreview.window != nil {
            bmsCardPreview.update(reading: reading, configuration: bmsCardConfiguration,
                                 aspectRatio: aspectRatio, family: bmsClient.selectedFamily)
        }
        bmsCardPreviewStatus.text = reading == nil ? CWL("示例数据 · 当前没有实时读数") : CWL("实时数据 · ") + bmsClient.selectedFamily.title
        let key = "\(bmsClient.selectedID?.uuidString ?? "")|\(bmsClient.selectedFamily.rawValue)|\(bmsClient.isConfirmingSelection)|\(reading != nil)|\(bmsClient.isScanning)"
        if let picker = bmsDevicePage, picker.navigationController?.topViewController === picker {
            guard !picker.tableView.isTracking, !picker.tableView.isDragging,
                  !picker.tableView.isDecelerating else { return }
            let devices = bmsClient.found.devices
            if key != bmsStructureKey || devices != bmsDeviceList {
                bmsDeviceList = devices
                picker.reload()
            } else {
                picker.refreshDetails()
            }
        } else if key != bmsStructureKey {
            reloadVisibleSettings()
        }
        bmsStructureKey = key
    }
    func settingsPage() -> SettingsPageController {
        let root = page(CWL("电池与 BMS")) { [unowned self] in
            [SettingsSection(CWL("电池与保护板"), [
                .control(CWL("读取 BMS 数据"), self.bmsEnabledSwitch),
                .note(self.bmsStatus),
                .page(CWL("连接设备"), icon: ("antenna.radiowaves.left.and.right", .systemBlue), detail: { [unowned self] in
                    self.bmsClient.selectedName
                }) { [unowned self] in self.bmsDevicesPage() }
            ]),
            SettingsSection(CWL("数据显示"), [
                .control(CWL("在悬浮窗显示 BMS"), icon: ("rectangle.topthird.inset.filled", .systemBlue), self.bmsOverlaySwitch)
            ] + (self.liveActivityRows?() ?? [])),
            SettingsSection(CWL("实时电池"), footer: self.bmsClient.selectedFamily == .xiaoha
                ? CWL("小哈仅从 HBB 名称广播读取电量，不建立 GATT 连接。后台更新受 iOS 广播限制，超过 5 秒没有有效广播会清空旧值。")
                : CWL("只显示最近 5 秒内的有效数据，断开后自动清空旧值。总容量为设备报告的额定或配置容量，不代表实测健康容量；陆行剩余容量按 SOC × 额定容量计算。未提供的容量显示 --。"), [.view(self.bmsLiveSummary)]),
            SettingsSection(CWL("显示与记录"), [
                .page(CWL("板型与支持范围"), icon: ("cpu", .systemBlue), detail: { [unowned self] in
                    self.bmsClient.selectedFamily.title
                }) { [unowned self] in self.bmsFamilyPage() },
                .page(CWL("卡片显示"), icon: ("rectangle.topthird.inset.filled", .systemBlue), detail: { [unowned self] in
                    CWL("{1} 项 · {2}号", [String(describing: (self.bmsCardConfiguration.fields.count)), String(describing: (self.bmsCardConfiguration.size.title))])
                }) { [unowned self] in self.bmsCardPage() },
                .page(CWL("本次统计与记录"), icon: ("chart.xyaxis.line", .systemGreen)) { [unowned self] in self.bmsStatisticsPage() },
                .page(CWL("电池详情"), icon: ("list.bullet.rectangle", .systemGray)) { [unowned self] in
                    self.page(CWL("电池详情")) { [unowned self] in
                        [SettingsSection(CWL("实时参数"), footer: self.bmsClient.selectedFamily.requiresTrial
                            ? CWL("实验档保留设备上报的电流符号，请与原厂 App 核对充放电方向。")
                            : CWL("仅显示所选协议已返回的字段。蚂蚁、蓝宝和陆行保留原厂电流符号；其他适配器以放电为正。"), [.note(self.bmsDetails)])]
                    }
                }
            ])]
        }
        root.onLeave = { [weak self, weak root] in
            guard let self, let root, root.navigationController?.presentingViewController == nil,
                  self.bmsClient.isConfirmingSelection else { return }
            self.bmsClient.cancelSelection()
            if self.receiving { self.beginBMSSessionIfNeeded() }
        }
        rootPage = root
        refreshBMS(forceSettingsUI: true)
        return root
    }

    private func bmsDevicesPage() -> SettingsPageController {
        let picker = page(CWL("BMS 连接设备")) { [unowned self] in
            var sections = [SettingsSection(CWL("当前设备"), [
                .info(CWL("已记住的设备"), self.bmsClient.selectedName),
                .note(self.bmsStatus)
            ])]
            guard self.bmsEnabledSwitch.isOn else {
                sections.append(SettingsSection(footer: CWL("开启读取后搜索并选择自己的保护板或电量计。"), [
                    .action(CWL("开启读取并查找设备"), icon: ("antenna.radiowaves.left.and.right", .systemBlue)) { [unowned self] in
                        self.bmsEnabledSwitch.setOn(true, animated: false)
                        self.bmsSettingsChanged()
                    }
                ]))
                return sections
            }
            if self.bmsClient.isConfirmingSelection {
                sections.append(SettingsSection([.page(CWL("继续核对并保存电池")) { [unowned self] in self.bmsSetupPage() }]))
            }
            sections.append(SettingsSection(footer: CWL("选择后先核对板型与实时读数，确认后记住并自动重连。连接不上时，先断开其他 BMS App。"), [
                .action(CWL("扫描附近 BMS"), icon: ("antenna.radiowaves.left.and.right", .systemBlue)) { [unowned self] in self.bmsClient.scan() },
                .action(CWL("忘记当前 BMS"), destructive: true) { [unowned self] in
                    self.bmsClient.forget()
                    self.reloadVisibleSettings()
                }
            ]))
            let devices = self.bmsClient.found.devices.map { device in
                let family = self.bmsClient.suggestedFamily(for: device.id)?.title ?? CWL("通用蓝牙串口 · 请选择实际板型")
                var row = SettingsRow.action(device.name ?? CWL("未命名设备")) { [unowned self] in
                    self.chooseBMSFamily(for: device.id)
                }
                row.subtitle = { [weak self] in
                    guard let rssi = self?.bmsClient.found.signalStrength[device.id] else { return family }
                    return "\(family) · \(rssi) dBm"
                }
                row.checked = { [weak self] in self?.bmsClient.savedID == device.id }
                return row
            }
            sections.append(SettingsSection(CWL("附近设备"), footer: CWL("名称和服务仅提供板型提示。通用 FFE0 不代表协议兼容，收到所选协议有效实时数据后才确认连接。"),
                devices.isEmpty ? [.info(CWL("暂无设备"), CWL("点击上方扫描"))] : devices))
            return sections
        }
        bmsDevicePage = picker
        return picker
    }

    private func bmsFamilyPage() -> SettingsPageController {
        page(CWL("板型与支持范围")) { [unowned self] in
            var sections = [SettingsSection(CWL("当前设备"), footer: self.bmsClient.selectedFamily.supportDescription, [
                .info(CWL("设备"), self.bmsClient.selectedName),
                .info(CWL("协议型号"), self.bmsClient.freshReading?.extraDetails["协议"] ?? self.bmsClient.selectedFamily.protocolDescription),
                .note(self.bmsStatus)
            ])]
            if self.bmsClient.selectedID != nil {
                if [.jbd, .lanbao].contains(self.bmsClient.selectedFamily) {
                    sections.append(SettingsSection(footer: CWL("只使用你已有的模块密码或匹配码，保存在本机 Keychain，不进入日志或导出。"), [
                        .action(CWL("设置模块登录信息"), icon: ("key", .systemBlue)) { [unowned self] in self.configureBMSAccess() }
                    ]))
                }
                for category in BMSFamily.Category.allCases {
                    let rows = category.families.map { family -> SettingsRow in
                        var row = SettingsRow.action(family.title) { [unowned self] in
                            let verify = family.requiresTrial && !self.bmsClient.isConfirmingSelection
                            self.bmsClient.setFamily(family)
                            self.reloadVisibleSettings()
                            if verify, let navigation = self.rootPage?.navigationController {
                                navigation.setViewControllers(Array(navigation.viewControllers.dropLast()) + [self.bmsSetupPage()], animated: true)
                            }
                        }
                        row.checked = { [unowned self] in self.bmsClient.selectedFamily == family }
                        row.subtitle = { family.supportDescription }
                        return row
                    }
                    sections.append(SettingsSection(category.title, footer: CWL("更改后按所选协议重新连接。仅接入实时读取，不提供改参数、校准或 MOS 开关。"), rows))
                }
            } else {
                for category in BMSFamily.Category.allCases {
                    sections.append(SettingsSection(category.title, category.families.map {
                        .info($0.title, $0.supportDescription)
                    }))
                }
            }
            return sections
        }
    }

    private func chooseBMSFamily(for id: UUID) {
        let suggested = bmsClient.suggestedFamily(for: id)
        let controller = page(CWL("选择电池设备类型")) { [unowned self] in
            var sections: [SettingsSection] = []
            for category in BMSFamily.Category.allCases {
                let rows = category.families.map { family -> SettingsRow in
                    var row = SettingsRow.action(family.title) { [unowned self] in
                        guard self.bmsClient.select(id, family: family, requiresConfirmation: true) else {
                            self.alert(CWL("设备列表已更新"), CWL("请重新扫描并选择设备。")); return
                        }
                        guard let navigation = self.rootPage?.navigationController else { return }
                        // Replace the type chooser, so setup confirmation/cancellation returns to the device list.
                        navigation.setViewControllers(Array(navigation.viewControllers.dropLast()) + [self.bmsSetupPage()], animated: true)
                    }
                    row.subtitle = { (family == suggested ? CWL("设备提示 · ") : "") + family.protocolDescription }
                    return row
                }
                sections.append(SettingsSection(category.title, footer: CWL("名称和服务仅提供提示，请按实际设备选择。连接后核对读数，再保存。"), rows))
            }
            return sections
        }
        rootPage?.navigationController?.pushViewController(controller, animated: true)
    }

    private func configureBMSAccess() {
        let jbd = bmsClient.selectedFamily == .jbd
        let prompt = UIAlertController(title: jbd ? CWL("JBD 模块登录") : CWL("蓝宝匹配码"),
            message: jbd ? CWL("先尝试普通读取；需登录时使用你已有的六位密码。真实 MAC 仅旧挑战模块需要，可留空。留空密码可清除本机凭据。") :
                CWL("填写已有的六位数字或十二位十六进制匹配码。留空使用协议默认匹配码；不会修改电量计。"), preferredStyle: .alert)
        prompt.addTextField { $0.placeholder = jbd ? CWL("已有的六位密码") : CWL("已有匹配码"); $0.isSecureTextEntry = true; $0.autocapitalizationType = .none }
        if jbd { prompt.addTextField { $0.placeholder = CWL("真实 MAC（可留空）"); $0.autocapitalizationType = .allCharacters } }
        prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        prompt.addAction(UIAlertAction(title: CWL("保存并重连"), style: .default) { [weak self, weak prompt] _ in
            do {
                try self?.bmsClient.saveAccess(password: prompt?.textFields?.first?.text ?? "", mac: jbd ? prompt?.textFields?.last?.text ?? "" : "")
                self?.reloadVisibleSettings()
            } catch { self?.alert(CWL("未保存"), error.localizedDescription) }
        })
        guard let rootPage else { return }
        (rootPage.navigationController ?? rootPage).present(prompt, animated: true)
    }

    private func bmsSetupPage() -> SettingsPageController {
        let controller = page(CWL("核对并保存电池")) { [unowned self] in
            var rows: [SettingsRow] = [.note(self.bmsStatus), .view(self.bmsLiveSummary),
                .page(CWL("调整板型")) { [unowned self] in self.bmsFamilyPage() }]
            if [.jbd, .lanbao].contains(self.bmsClient.selectedFamily) {
                rows.append(.action(CWL("模块登录信息"), icon: ("key", .systemBlue)) { [unowned self] in self.configureBMSAccess() })
            }
            if self.bmsClient.freshReading != nil {
                rows.append(.action(CWL("读数正确，保存此设备"), icon: ("checkmark.circle", .systemGreen)) { [unowned self] in
                    guard self.bmsClient.confirmSelection() else { return }
                    if self.receiving { self.beginBMSSessionIfNeeded() }
                    self.rootPage?.navigationController?.popViewController(animated: true)
                })
            }
            rows.append(.action(CWL("取消添加"), destructive: true) { [unowned self] in
                self.bmsClient.cancelSelection()
                if self.receiving { self.beginBMSSessionIfNeeded() }
                self.rootPage?.navigationController?.popViewController(animated: true)
            })
            return [SettingsSection(CWL("核对首批实时读数"), footer: CWL("确认总压、电量等与实际电池一致。只有收到有效实时数据才能保存；核对中的数据不写入记录。"), rows)]
        }
        controller.onLeave = { [weak self, weak controller] in
            guard let self, let controller, self.bmsClient.isConfirmingSelection else { return }
            let navigation = self.rootPage?.navigationController
            let inStack = navigation?.viewControllers.contains { $0 === controller } ?? false
            if !inStack || navigation?.presentingViewController == nil {
                self.bmsClient.cancelSelection()
                if self.receiving { self.beginBMSSessionIfNeeded() }
            }
        }
        return controller
    }

    private func bmsCardPage() -> SettingsPageController {
        bmsCardPreview.update(reading: bmsClient.freshReading, configuration: bmsCardConfiguration,
                             aspectRatio: aspectRatio, family: bmsClient.selectedFamily)
        return page(CWL("BMS 卡片显示")) { [unowned self] in
            var sections = [SettingsSection(CWL("布局"), footer: CWL("修改后自动保存并同步到投屏。九号右下角使用中号竖版，保留已选字段和顺序。仪表简条单行显示字段顺序中的前三项，不显示设备名。可在预览中拖动微调。"), [
                .action(CWL("九号右下角"), icon: ("rectangle.bottomthird.inset.filled", .systemBlue)) { [unowned self] in
                    self.bmsCardConfiguration.useNinebotCorner()
                    self.saveBMSCardConfiguration()
                },
                .control(CWL("卡片样式"), self.bmsCardStyleControl),
                .control(CWL("卡片大小"), self.bmsCardSize),
                .control(CWL("无实时数据时"), self.bmsLossControl),
                .control(CWL("吸附到角落"), self.bmsPosition),
                .note(self.bmsPositionStatus),
                .control(CWL("背景"), self.bmsCardBackground),
                .page(CWL("字段顺序"), icon: ("arrow.up.arrow.down", .systemBlue)) { [unowned self] in
                    BMSCardOrderViewController(fields: self.bmsCardConfiguration.fields) { [weak self] field, destination in
                        guard let self else { return }
                        self.bmsCardConfiguration.move(field, to: destination)
                        self.saveBMSCardConfiguration()
                    }
                }
            ])]
            sections.append(SettingsSection(CWL("布局预览"), footer: CWL("拖动虚线框内的卡片调整位置，松手保存；也可用位置菜单与微调。背景为布局示意，比例随所选仪表变化。没有实时读数时使用示例数据，示例不会写入电池记录或投屏画面。"), [
                .note(self.bmsCardPreviewStatus), .view(self.bmsCardPreview)
            ]))
            sections.append(SettingsSection(CWL("场景预设"), footer: CWL("手动选择后保持固定，不随充放电自动切换。第一项为大字主值，可在字段顺序中调整。未提供的字段显示 --。"), ANTBMSCardConfiguration.Scene.allCases.map { scene in
                var row = SettingsRow.action(scene.title, icon: (scene == .riding ? "bicycle" : scene == .monitoring ? "waveform.path.ecg" : "bolt", .systemBlue)) { [unowned self] in
                    self.bmsCardConfiguration.apply(scene); self.saveBMSCardConfiguration()
                }
                row.subtitle = { scene.fields.map(\.title).joined(separator: "、") }
                return row
            }))
            sections.append(SettingsSection(CWL("位置微调"), [
                .action(CWL("向左移动"), icon: ("arrow.left", .systemBlue)) { [unowned self] in self.bmsCardPreview.nudge(dx: -0.05, dy: 0) },
                .action(CWL("向右移动"), icon: ("arrow.right", .systemBlue)) { [unowned self] in self.bmsCardPreview.nudge(dx: 0.05, dy: 0) },
                .action(CWL("向上移动"), icon: ("arrow.up", .systemBlue)) { [unowned self] in self.bmsCardPreview.nudge(dx: 0, dy: -0.05) },
                .action(CWL("向下移动"), icon: ("arrow.down", .systemBlue)) { [unowned self] in self.bmsCardPreview.nudge(dx: 0, dy: 0.05) }
            ]))
            sections.append(SettingsSection(CWL("快捷布局"), [
                .action(CWL("精简：电量、总压、压差"), icon: ("minus.circle", .systemBlue)) { [unowned self] in
                    self.applyBMSCardPreset(ANTBMSCardConfiguration.compactFields)
                },
                .action(CWL("常用：显示全部六项"), icon: ("square.grid.2x2", .systemBlue)) { [unowned self] in
                    self.applyBMSCardPreset(ANTBMSCardConfiguration().fields)
                }
            ]))
            let fields = ANTBMSCardConfiguration.Field.allCases.compactMap { field -> SettingsRow? in
                guard let control = self.bmsFieldSwitches[field] else { return nil }
                var row = SettingsRow.control(field.title, control)
                if self.bmsClient.selectedFamily == .xiaoha {
                    row.subtitle = { field == .charge ? CWL("名称广播提供电量") : CWL("小哈广播未提供此项，卡片中显示 --") }
                }
                return row
            }
            sections.append(SettingsSection(CWL("显示内容"), footer: CWL("至少保留一项。单体压差以 mV 显示，容量以 Ah 显示；未知读数显示 --，有效零值正常显示。BMS 告警会保留提示。"), fields))
            return sections
        }
    }

    private func reportPreviewPage(title: String, name: String, format: String = "JSON",
                                   footer: String = CWL("以下为本次导出的完整内容。"), data: () throws -> Data) -> SettingsPageController {
        do {
            let snapshot = try data()
            let text = UITextView(); text.isEditable = false; text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            text.text = String(data: snapshot, encoding: .utf8)
            text.heightAnchor.constraint(equalToConstant: 360).isActive = true
            return page(title) { [weak self] in
                [SettingsSection(footer: footer, [.view(text)]), SettingsSection([
                    .action(CWL("复制内容"), icon: ("doc.on.doc", .systemBlue)) { UIPasteboard.general.string = text.text },
                    .action(CWL("分享 {1} 文件", [String(describing: (format))]), icon: ("square.and.arrow.up", .systemBlue)) {
                        self?.shareReport(snapshot, name: name)
                    }
                ])]
            }
        } catch {
            return page(title) { [SettingsSection([.info(CWL("报告生成失败"), error.localizedDescription)])] }
        }
    }

    private func shareReport(_ data: Data, name: String) {
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CarWithinReports", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent(name)
            try data.write(to: file, options: .atomic)
            let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
            guard let rootPage else { return }
            let presenter: UIViewController = rootPage.navigationController ?? rootPage
            sheet.popoverPresentationController?.sourceView = presenter.view
            sheet.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
            presenter.present(sheet, animated: true)
        } catch { alert(CWL("无法导出"), error.localizedDescription) }
    }

    private func beginBMSSessionIfNeeded() {
        guard bmsEnabledSwitch.isOn, !bmsClient.isConfirmingSelection, bmsSessionStartedAt == nil else { return }
        bmsSession = ANTBMSSessionStatistics(); bmsTrend.points = []
        bmsSessionMinimumUptime = ProcessInfo.processInfo.systemUptime
        bmsSession.startRecording(at: bmsSessionMinimumUptime)
        bmsSessionFamily = bmsClient.selectedFamily
        lastBMSSaveUptime = bmsSessionMinimumUptime
        bmsSessionRecordID = UUID()
        bmsSessionStartedAt = Date(); bmsSessionVehicle = recordingVehicleName
        bmsSessionVehicleID = recordingVehicleID; bmsSessionDevice = bmsClient.selectedID
        bmsSessionDeviceName = bmsSessionDevice == nil ? nil : bmsClient.selectedName
        bmsSessionStatus.text = CWL("等待新的 BMS 实时数据")
    }

    private func finishBMSSession() {
        guard bmsSessionStartedAt != nil else { return }
        bmsSession.finishRecording(at: ProcessInfo.processInfo.systemUptime)
        checkpointBMSSession(completed: true)
        bmsSessionStartedAt = nil
        reloadVisibleSettings()
    }

    private func checkpointBMSSession(completed: Bool) {
        guard var record = currentBMSRecord else { return }
        record = BMSRideRecord(id: record.id, startedAt: record.startedAt, endedAt: record.endedAt,
            vehicleName: record.vehicleName, statistics: record.statistics, completed: completed,
            vehicleID: record.vehicleID, bmsID: record.bmsID, bmsName: record.bmsName)
        do { try bmsRecordStore.save(record) }
        catch { onLog?("BMS 记录保存失败，本次统计仍可导出：\(error.localizedDescription)") }
    }

    private var currentBMSRecord: BMSRideRecord? {
        guard let startedAt = bmsSessionStartedAt, bmsSession.sampleCount > 0 else { return nil }
        return BMSRideRecord(id: bmsSessionRecordID, startedAt: startedAt, endedAt: Date(),
            vehicleName: bmsSessionVehicle, statistics: bmsSession, completed: false,
            vehicleID: bmsSessionVehicleID, bmsID: bmsSessionDevice, bmsName: bmsSessionDeviceName)
    }

    private func bmsHistoryRecords() -> [BMSRideRecord] {
        var records = bmsRecordStore.records()
        if let current = currentBMSRecord {
            records.removeAll { $0.id == current.id }; records.insert(current, at: 0)
        }
        return records
    }

    private func resolvedBMSRecord(_ fallback: BMSRideRecord) -> BMSRideRecord {
        bmsHistoryRecords().first { $0.id == fallback.id } ?? fallback
    }

    private func refreshLiveBMSRecord() {
        guard liveBMSRecordID == bmsSessionRecordID else { return }
        liveBMSRecordSummary?.text = bmsStatisticsText(bmsSession)
        liveBMSRecordTrend?.points = bmsSession.points
    }

    private func bmsRecordSubtitle(_ record: BMSRideRecord, active: Bool) -> String {
        let state = active ? CWL("记录中") : record.completed ? CWL("已结束") : CWL("已保存片段")
        let statistics = record.statistics
        let charge = statistics.firstCharge.flatMap { first in statistics.lastCharge.map { " · \(first)% → \($0)%" } } ?? ""
        let voltage = statistics.minimumVoltage.flatMap { low in statistics.maximumVoltage.map {
            String(format: CWL("\n全程 %.2f–%.2f V"), low, $0)
        } } ?? ""
        let seconds = Int(statistics.sampledSeconds)
        let device = record.bmsName.map { " · " + $0 } ?? ""
        return CWL("{1} · 有效 {2} 分 {3} 秒{4}{5}{6}", [String(describing: (state)), String(describing: (seconds / 60)), String(describing: (seconds % 60)), String(describing: (charge)), String(describing: (device)), String(describing: (voltage))])
    }

    private func bmsCoverageText(_ statistics: ANTBMSSessionStatistics) -> String {
        guard let coverage = statistics.coverage else { return CWL("旧记录未保存数据完整度") }
        let duration = max(0, Int(coverage.recordingSeconds))
        let ratio = statistics.coverageRatio.map { String(format: "%.0f%%", $0 * 100) } ?? "--"
        let longest = coverage.longestInterruption > 0 ? Int(ceil(coverage.longestInterruption)) : 0
        return CWL("记录时长 {1} 分 {2} 秒 · 有效覆盖 {3}", [String(describing: (duration / 60)), String(describing: (duration % 60)), String(describing: (ratio))]) +
            CWL("\n数据中断 {1} 次 · 最长 {2} 秒", [String(describing: (coverage.interruptionCount)), String(describing: (longest))])
    }

    private func bmsStatisticsText(_ statistics: ANTBMSSessionStatistics) -> String {
        guard statistics.sampleCount > 0 else {
            return (statistics.coverage == nil ? "" : bmsCoverageText(statistics) + "\n") + CWL("暂无有效样本。开启 BMS 并连接电池后等待数据，也可手动开始记录。")
        }
        let charge = statistics.firstCharge.flatMap { first in statistics.lastCharge.map { "\(first)% → \($0)%" } } ?? "--"
        let voltage = statistics.minimumVoltage.flatMap { low in statistics.maximumVoltage.map {
            String(format: "%.2f–%.2f V", low, $0)
        } } ?? CWL("未提供")
        let current = statistics.peakAbsoluteCurrent.map { String(format: "%.1f A", $0) } ?? CWL("未提供")
        let power = statistics.peakAbsolutePower.map { "\($0) W" } ?? CWL("未提供")
        let temperature = statistics.maximumTemperature.map { String(format: "%.0f°C", $0) } ?? "--"
        let delta = statistics.maximumCellDelta.map { String(format: "%.0f mV", $0 * 1000) } ?? "--"
        return bmsCoverageText(statistics) + "\n" + String(format: CWL("有效采样 %.0f 秒 · %d 帧"), statistics.sampledSeconds, statistics.sampleCount) +
            CWL("\n电量 ") + charge + CWL("\n全程电压 ") + voltage + CWL("\n峰值电流 |I| ") + current +
            CWL(" · 峰值功率 |P| ") + power + CWL("\n最高温度 ") + temperature + CWL(" · 最大压差 ") + delta
    }

    private func bmsStatisticsPage() -> SettingsPageController {
        let period = ChoiceMenu(items: BMSRecordFilter.Period.allCases.map(\.title))
        period.selectedSegmentIndex = bmsRecordFilter.period.rawValue
        period.addAction(UIAction { [weak self, weak period] _ in
            guard let self, let period else { return }
            self.bmsRecordFilter.period = BMSRecordFilter.Period(rawValue: period.selectedSegmentIndex) ?? .all
            self.reloadVisibleSettings()
        }, for: .valueChanged)
        let completion = ChoiceMenu(items: BMSRecordFilter.Completion.allCases.map(\.title))
        completion.selectedSegmentIndex = bmsRecordFilter.completion.rawValue
        completion.addAction(UIAction { [weak self, weak completion] _ in
            guard let self, let completion else { return }
            self.bmsRecordFilter.completion = BMSRecordFilter.Completion(rawValue: completion.selectedSegmentIndex) ?? .all
            self.reloadVisibleSettings()
        }, for: .valueChanged)
        return page(CWL("BMS 统计与记录")) { [unowned self] in
            var sections = [SettingsSection(self.bmsSessionStartedAt == nil ? CWL("本次统计") : CWL("正在记录"), footer:
                CWL("有效采样时长不计入断线间隔；峰值取绝对值。记录电池读数，不计算里程或预计续航。"), [.note(self.bmsSessionStatus), .view(self.bmsTrend)])]
            var controls: [SettingsRow] = []
            if self.bmsSessionStartedAt != nil {
                controls.append(.action(CWL("结束并保存本次记录"), icon: ("stop.circle", .systemBlue)) { [unowned self] in
                    self.finishBMSSession(); self.reloadVisibleSettings()
                })
            } else {
                controls.append(.action(CWL("开始新记录"), icon: ("record.circle", .systemBlue)) { [unowned self] in
                    guard self.bmsEnabledSwitch.isOn else { self.alert(CWL("先开启 BMS"), CWL("在电池与 BMS 页面开启读取并连接自己的设备。")); return }
                    self.beginBMSSessionIfNeeded(); self.reloadVisibleSettings()
                })
            }
            controls.append(.page(CWL("预览并导出本次统计"), icon: ("square.and.arrow.up", .systemBlue)) { [unowned self] in
                self.reportPreviewPage(title: CWL("BMS 统计预览"), name: "CarWithin-bms-statistics.json", data: {
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    return try encoder.encode(self.bmsSession)
                })
            })
            if !self.bmsSession.points.isEmpty { controls.append(self.bmsCSVRow { [unowned self] in self.bmsSession }) }
            sections.append(SettingsSection(controls))
            sections.append(SettingsSection(CWL("筛选历史"), [
                .page(CWL("车辆"), detail: { [unowned self] in self.bmsRecordFilter.vehicleName ?? CWL("全部车辆") }) { [unowned self] in self.bmsRecordVehiclePage() },
                .page(CWL("电池设备"), detail: { [unowned self] in
                    guard let id = self.bmsRecordFilter.bmsID else { return CWL("全部设备") }
                    return self.bmsHistoryRecords().first { $0.bmsID == id }?.bmsName ?? CWL("已保存设备")
                }) { [unowned self] in self.bmsRecordDevicePage() },
                .control(CWL("时间"), period), .control(CWL("状态"), completion)
            ]))
            let all = self.bmsHistoryRecords()
            let activeID = self.bmsSessionStartedAt == nil ? nil : self.bmsSessionRecordID
            let now = Date()
            let records = all.filter { self.bmsRecordFilter.matches($0, now: now, activeRecordID: activeID) }
            var history = records.map { record -> SettingsRow in
                let date = DateFormatter.localizedString(from: record.startedAt, dateStyle: .short, timeStyle: .short)
                let active = record.id == activeID
                var row = SettingsRow.page("\(record.vehicleName) · \(date)") { [unowned self] in self.bmsRecordPage(record) }
                row.subtitle = { [unowned self] in self.bmsRecordSubtitle(record, active: active) }
                if !active {
                    row.onDelete = { [unowned self] in
                        do { try bmsRecordStore.remove(record.id) } catch { self.alert(CWL("删除失败"), error.localizedDescription) }
                    }
                }
                return row
            }
            if history.isEmpty {
                history.append(.info(all.isEmpty ? CWL("还没有电池记录") : CWL("没有符合条件的记录"),
                    all.isEmpty ? CWL("连接 BMS 后开始记录") : CWL("可调整上方筛选条件")))
            }
            sections.append(SettingsSection(CWL("最近记录 · {1}/{2}", [String(describing: (records.count)), String(describing: (all.count))]), footer:
                CWL("本机最多保存 20 次，每 15 秒保存片段。趋势保留最近 120 个五秒区间，全程范围包含全部有效帧。停止 CarPlay 或关闭 BMS 时完成记录。"), history))
            return sections
        }
    }

    private func bmsRecordVehiclePage() -> SettingsPageController {
        page(CWL("按车辆筛选")) { [unowned self] in
            var choices: [(id: UUID?, name: String)] = []
            choices.append(contentsOf: self.bmsHistoryRecords().map { ($0.vehicleID, $0.vehicleName) })
            var unique: [(id: UUID?, name: String)] = []
            for choice in choices where !unique.contains(where: { $0.id != nil ? $0.id == choice.id : $0.id == choice.id && $0.name == choice.name }) {
                unique.append(choice)
            }
            var all = SettingsRow.action(CWL("全部车辆")) { [unowned self] in
                self.bmsRecordFilter.vehicleID = nil; self.bmsRecordFilter.vehicleName = nil
                self.rootPage?.navigationController?.popViewController(animated: true)
            }
            all.checked = { [unowned self] in self.bmsRecordFilter.vehicleName == nil }
            let rows = unique.map { choice -> SettingsRow in
                var row = SettingsRow.action(choice.name) { [unowned self] in
                    self.bmsRecordFilter.vehicleID = choice.id; self.bmsRecordFilter.vehicleName = choice.name
                    self.rootPage?.navigationController?.popViewController(animated: true)
                }
                row.checked = { [unowned self] in
                    self.bmsRecordFilter.vehicleID == choice.id && self.bmsRecordFilter.vehicleName == choice.name
                }
                if choice.id == nil { row.subtitle = { CWL("旧记录按保存时的车辆名称匹配") } }
                return row
            }
            return [SettingsSection(footer: CWL("记录按启动时的仪表名称归类；有车辆标识时优先按标识匹配。BMS 设备筛选可进一步区分同名车辆，旧记录仍按保存时的名称匹配。"), [all] + rows)]
        }
    }

    private func bmsRecordDevicePage() -> SettingsPageController {
        page(CWL("按电池设备筛选")) { [unowned self] in
            var seen = Set<UUID>()
            var all = SettingsRow.action(CWL("全部设备")) { [unowned self] in
                self.bmsRecordFilter.bmsID = nil
                self.rootPage?.navigationController?.popViewController(animated: true)
            }
            all.checked = { [unowned self] in self.bmsRecordFilter.bmsID == nil }
            let rows = self.bmsHistoryRecords().compactMap { record -> SettingsRow? in
                guard let id = record.bmsID, seen.insert(id).inserted else { return nil }
                var row = SettingsRow.action(record.bmsName ?? CWL("已保存设备 · {1}", [String(describing: (id.uuidString.prefix(8)))])) { [unowned self] in
                    self.bmsRecordFilter.bmsID = id
                    self.rootPage?.navigationController?.popViewController(animated: true)
                }
                row.checked = { [unowned self] in self.bmsRecordFilter.bmsID == id }
                return row
            }
            return [SettingsSection(footer: CWL("按已记录的 BMS 设备区分同名车辆。没有设备标识的旧记录仅在全部设备中显示。"), [all] + rows)]
        }
    }

    private func bmsCSVRow(_ statistics: @escaping () -> ANTBMSSessionStatistics) -> SettingsRow {
        .page(CWL("预览并导出电压 CSV"), icon: ("tablecells", .systemGreen)) { [unowned self] in
            self.reportPreviewPage(title: CWL("电压 CSV 预览"), name: "CarWithin-bms-voltage-\(UUID().uuidString).csv",
                format: "CSV", footer: CWL("仅导出曲线保留的最近 120 个区间，含最低、最高与最新电压，并非全程逐帧数据。旧版缺少的极值留空；时间单位为秒，电压单位为伏。")) {
                    Data(statistics().voltageCSV.utf8)
                }
        }
    }

    private func bmsRecordPage(_ record: BMSRideRecord) -> SettingsPageController {
        let summary = StatusLabel(), trend = BMSVoltageTrendView()
        if record.id == bmsSessionRecordID {
            liveBMSRecordID = record.id; liveBMSRecordSummary = summary; liveBMSRecordTrend = trend
        }
        return page(record.vehicleName) { [unowned self] in
            let current = self.resolvedBMSRecord(record)
            summary.text = self.bmsStatisticsText(current.statistics); trend.points = current.statistics.points
            let active = self.bmsSessionStartedAt != nil && record.id == self.bmsSessionRecordID
            let date = DateFormatter.localizedString(from: current.startedAt, dateStyle: .medium, timeStyle: .short)
            return [SettingsSection(CWL("电池记录 · {1}", [String(describing: (date))]), footer: active ? CWL("正在记录，读数与曲线持续更新。") : current.completed ? CWL("已结束并保存。") : CWL("这是最近保存的片段，可能尚未正常结束。"), [.note(summary), .view(trend)]),
             SettingsSection([
                .page(CWL("预览并导出完整统计 JSON"), icon: ("square.and.arrow.up", .systemBlue)) { [unowned self] in
                    self.reportPreviewPage(title: CWL("记录预览"), name: "CarWithin-bms-\(record.id.uuidString).json", data: {
                        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
                        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                        return try encoder.encode(self.resolvedBMSRecord(record))
                    })
                },
                self.bmsCSVRow { [unowned self] in self.resolvedBMSRecord(record).statistics }
             ])]
        }
    }


}

// MARK: - 骑行仪表数据层

let NiuDashCloudLoginNote = CWL("请先在「小牛账号」中登录并选择车辆（已保存的 BLE 凭据不能读取云端数据）")

/// Dashboard values selected from fresh BMS data and verified cloud data.
/// Every nullable field stays nil when its source is absent, stale or unsupported.
struct NiuDashValues {
    var soc: Int?
    var socIsLastKnown: Bool
    var rangeKm: Int?
    var whKm: Double?
    var amps: Double?
    var resistanceMOhm: Double?
    var deltaMV: Double?
    var frontPressureBar: Double?
    var backPressureBar: Double?
    var frontTemperatureC: Double?
    var backTemperatureC: Double?
    var frontWheelHistorical: Bool
    var backWheelHistorical: Bool
    var bmsFresh: Bool
    var ultraPowerWatts: Double?
    var ultraBatteryC: Double?
    var ultraMosC: Double?
    var ultraPreviousFrontC: Double?
    var ultraPreviousRearC: Double?
    var cloudNote: String
    var wheelNote: String

    init(soc: Int? = nil,
         rangeKm: Int? = nil,
         whKm: Double? = nil,
         amps: Double? = nil,
         resistanceMOhm: Double? = nil,
         deltaMV: Double? = nil,
         bmsFresh: Bool = false,
         cloudNote: String = "",
         socIsLastKnown: Bool = false,
         frontPressureBar: Double? = nil,
         backPressureBar: Double? = nil,
         frontTemperatureC: Double? = nil,
         backTemperatureC: Double? = nil,
         frontWheelHistorical: Bool = false,
         backWheelHistorical: Bool = false,
         wheelNote: String = "") {
        self.soc = soc
        self.socIsLastKnown = socIsLastKnown
        self.rangeKm = rangeKm
        self.whKm = whKm
        self.amps = amps
        self.resistanceMOhm = resistanceMOhm
        self.deltaMV = deltaMV
        self.frontPressureBar = frontPressureBar
        self.backPressureBar = backPressureBar
        self.frontTemperatureC = frontTemperatureC
        self.backTemperatureC = backTemperatureC
        self.frontWheelHistorical = frontWheelHistorical
        self.backWheelHistorical = backWheelHistorical
        self.bmsFresh = bmsFresh
        self.cloudNote = cloudNote
        self.wheelNote = wheelNote
    }
}

/// Dashboard read entry point. Reads return synchronous in-memory snapshots.
/// Feeding is driven by the existing ANTBMSController refresh; no new timer or BLE link.
@MainActor
enum NiuDashData {
    static func ultraSnapshot(_ options: NiuDashOptions) -> NiuDashValues {
        NiuDashRuntime.shared.ultraSnapshot(options)
    }

    static func read(_ stats: NiuRideSnapshot, _ options: NiuDashOptions) -> NiuDashValues {
        NiuDashRuntime.shared.read(stats, options)
    }

    /// Explicit user refresh (tap 云端 / refresh button): works while only previewing and
    /// bypasses the automatic interval while coalescing in-flight and bounded debounce.
    nonisolated static func requestCloudRefresh() {
        NiuDashRuntime.shared.requestCloudRefresh()
    }

    fileprivate nonisolated static func feedBMS(reading: ANTBMSReading?, selectedID: UUID?, sampleUptime: TimeInterval?) {
        NiuDashRuntime.shared.feedBMS(reading: reading, selectedID: selectedID, sampleUptime: sampleUptime)
    }
}

private final class NiuDashRuntime: @unchecked Sendable {
    static let shared = NiuDashRuntime()

    private struct RideWindow {
        static let maximumKm = 200
        static let metersPerKm = 1000.0

        private(set) var kmWh: [Double]
        private(set) var partialMeters: Double
        private(set) var partialWh: Double

        init(kmWh: [Double] = [], partialMeters: Double = 0, partialWh: Double = 0) {
            self.kmWh = Array(kmWh.suffix(Self.maximumKm))
            self.partialMeters = partialMeters
            self.partialWh = partialWh
        }

        /// Adds one validated movement leg. Returns true when a full kilometre closed.
        mutating func add(meters: Double, wattHours: Double) -> Bool {
            guard meters.isFinite, meters > 0, wattHours.isFinite else { return false }
            let perMeter = wattHours / meters
            guard perMeter.isFinite else { return false }
            var left = meters
            var closed = false
            while left > 0 {
                let room = Self.metersPerKm - partialMeters
                if room <= 0 {
                    push(max(0, partialWh))
                    partialMeters = 0
                    partialWh = 0
                    continue
                }
                if left < room {
                    partialMeters += left
                    partialWh += perMeter * left
                    break
                }
                partialWh += perMeter * room
                push(max(0, partialWh))
                partialMeters = 0
                partialWh = 0
                left -= room
                closed = true
            }
            return closed
        }

        func wattHoursPerKm() -> Double? {
            guard kmWh.count >= Self.maximumKm else { return nil }
            let sum = kmWh.reduce(0, +)
            guard sum.isFinite, sum > 0 else { return nil }
            return sum / Double(Self.maximumKm)
        }

        func encoded() -> String {
            "\(partialMeters);\(partialWh);" + kmWh.map { String($0) }.joined(separator: ",")
        }

        static func decode(_ raw: String?) -> RideWindow {
            guard let raw, !raw.isEmpty else { return RideWindow() }
            let parts = raw.split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3,
                  let meters = Double(parts[0]), meters.isFinite,
                  let wattHours = Double(parts[1]), wattHours.isFinite else { return RideWindow() }
            var stored: [Double] = []
            let list = parts[2]
            if !list.isEmpty {
                let items = list.split(separator: ",", omittingEmptySubsequences: false)
                let start = max(0, items.count - Self.maximumKm)
                for item in items[start..<items.count] {
                    guard let value = Double(item), value.isFinite else { return RideWindow() }
                    stored.append(max(0, value))
                }
            }
            return RideWindow(kmWh: stored,
                              partialMeters: min(max(0, meters), Self.metersPerKm),
                              partialWh: wattHours)
        }

        private mutating func push(_ wattHours: Double) {
            if kmWh.count >= Self.maximumKm { kmWh.removeFirst() }
            kmWh.append(wattHours)
        }
    }

    private struct BMSState {
        let reading: ANTBMSReading
        let boardKey: String
        let sampleUptime: TimeInterval
    }

    private struct EnergyAnchor {
        let monotonic: TimeInterval
        let boardKey: String
        let powerWatts: Double
    }

    private struct MotionAnchor {
        let monotonic: TimeInterval
        let boardKey: String
        let distanceMeters: Double
        let elapsed: TimeInterval
    }

    private struct CloudCache {
        let info: NiuKqiCloudBatteryInfo
        let updatedAt: TimeInterval
    }

    private struct WheelCloudCache {
        let info: NiuKqiCloudWheelInfo
        let updatedAt: TimeInterval
    }

    private struct CloudFetchPlan: Sendable {
        let generation: UInt64
        let session: NiuKqiCloudSession
        let sn: String
        let batteryRequested: Bool
        let wheelRequested: Bool
    }

    private let lock = NSLock()
    private let defaults = UserDefaults.standard
    private let persistenceQueue = DispatchQueue(label: "carkit.niu.dash.persistence", qos: .utility)
    private let bmsMaximumAge: TimeInterval = 5
    private let maximumIntegrationGap: TimeInterval = 5
    private let cloudMinimumInterval: TimeInterval = 30
    private let cloudMaximumAge: TimeInterval = 180
    private let cloudExplicitDebounce: TimeInterval = 0.8
    private static let bmsSOCKeySuffix = ".soc.v1"

    private var activeBoardKey: String?
    private var bmsSOCBoardKey: String?
    private var bmsLastKnownSOC: Int?
    private var window = RideWindow()
    private var bmsState: BMSState?
    private var energyAnchor: EnergyAnchor?
    private var pendingEnergyWh = 0.0
    private var motionAnchor: MotionAnchor?
    private var lastProcessedSignature: String?
    private var lastStatsDistance: Double?
    private var lastStatsElapsed: TimeInterval?

    private var pendingSaveKey: String?
    private var pendingSaveRaw: String?
    private var pendingSaveWork: DispatchWorkItem?

    private var cloudGenerationSeen: UInt64?
    private var cloudCache: CloudCache?
    private var cloudLastAttempt: TimeInterval?
    private var cloudLastExplicitAttempt: TimeInterval?
    private var cloudLastFailure = false
    private var cloudLastFailureAt: TimeInterval?
    private var cloudInFlightGeneration: UInt64?
    private var wheelCloudCache: WheelCloudCache?
    private var wheelCloudLastFailure = false
    private var wheelCloudLastFailureAt: TimeInterval?

    // MARK: BMS feed

    func feedBMS(reading: ANTBMSReading?, selectedID: UUID?, sampleUptime: TimeInterval?) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock(); defer { lock.unlock() }
        guard let selectedID else {
            // Disabled, confirming or unbound: never restore another board's SOC.
            bmsSOCBoardKey = nil
            bmsLastKnownSOC = nil
            clearBMSReadingLocked()
            return
        }
        let key = Self.hashedBoardKey(selectedID)
        if bmsSOCBoardKey != key {
            bmsSOCBoardKey = key
            bmsLastKnownSOC = Self.readStoredSOC(defaults: defaults, key: key + Self.bmsSOCKeySuffix)
        }
        if activeBoardKey != key {
            flushPendingSaveLocked()
            activeBoardKey = key
            window = RideWindow.decode(defaults.string(forKey: key))
            bmsState = nil
            resetIntegrationLocked()
            lastProcessedSignature = nil
            lastStatsDistance = nil
            lastStatsElapsed = nil
        }
        guard let reading,
              let sampleUptime,
              sampleUptime.isFinite,
              now >= sampleUptime,
              now - sampleUptime <= bmsMaximumAge else {
            clearBMSReadingLocked()
            return
        }
        if let existing = bmsState,
           existing.boardKey == key,
           existing.sampleUptime == sampleUptime,
           existing.reading == reading {
            return
        }
        if let soc = Self.validBMSCharge(reading), bmsLastKnownSOC != soc {
            bmsLastKnownSOC = soc
            Self.writeStoredSOC(soc, defaults: defaults, key: key + Self.bmsSOCKeySuffix)
        }
        let newPower = Self.dischargePowerWatts(reading)
        if let previous = bmsState, previous.boardKey == key, let newPower {
            let previousPower = Self.dischargePowerWatts(previous.reading)
            integrateEnergyLocked(to: sampleUptime, newPower: newPower,
                                  initial: previousPower.map { (previous.sampleUptime, $0) })
        } else if let newPower {
            pendingEnergyWh = 0
            energyAnchor = EnergyAnchor(monotonic: sampleUptime, boardKey: key, powerWatts: newPower)
        } else {
            pendingEnergyWh = 0
            energyAnchor = nil
        }
        bmsState = BMSState(reading: reading, boardKey: key, sampleUptime: sampleUptime)
    }

    // MARK: Read snapshot

    func read(_ stats: NiuRideSnapshot, _ options: NiuDashOptions) -> NiuDashValues {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let result = readLocked(stats, options, now: now)
        lock.unlock()
        if let plan = result.plan { launchCloudFetch(plan) }
        return result.values
    }

    // Projection must not advance or reset the independent ride computer.
    func ultraSnapshot(_ options: NiuDashOptions) -> NiuDashValues {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        var values = baseValuesLocked(options, now: now)
        // Use the selected board and the same signed power as the ride computer.
        // This does not depend on whether its separate current tile is visible.
        if let reading = freshBMSLocked(now: now)?.reading {
            values.ultraPowerWatts = Self.dischargePowerWatts(reading)
            values.ultraBatteryC = reading.maximumTemperature
            values.ultraMosC = reading.mosTemperature
        }
        let plan = updateCloudLocked(&values, options: options, now: now, ultra: true)
        lock.unlock()
        if let plan { launchCloudFetch(plan) }
        return values
    }

    private func readLocked(_ stats: NiuRideSnapshot, _ options: NiuDashOptions,
                            now: TimeInterval) -> (values: NiuDashValues, plan: CloudFetchPlan?) {
        updateLocalLocked(stats, now: now)
        var values = baseValuesLocked(options, now: now)
        let plan = updateCloudLocked(&values, options: options, now: now)
        return (values, plan)
    }

    private func updateLocalLocked(_ stats: NiuRideSnapshot, now: TimeInterval) {
        let freshState = freshBMSLocked(now: now)
        let staleGPS = !stats.hasFix || stats.signalLost ||
            (stats.lastFixAge ?? .infinity) > 5.0 ||
            !stats.distanceMeters.isFinite || stats.distanceMeters < 0 ||
            !stats.elapsed.isFinite
        var tripReset = false
        if let lastDistance = lastStatsDistance, let lastElapsed = lastStatsElapsed,
           stats.distanceMeters.isFinite, stats.elapsed.isFinite,
           stats.distanceMeters + 0.5 < lastDistance || stats.elapsed + 0.5 < lastElapsed {
            tripReset = true
        }
        let signature = "\(stats.distanceMeters)|\(staleGPS ? 1 : 0)|\(freshState?.sampleUptime ?? -1)|\(activeBoardKey ?? "")|\(tripReset ? 1 : 0)"
        if signature == lastProcessedSignature && !tripReset { return }
        lastProcessedSignature = signature
        if stats.distanceMeters.isFinite && stats.elapsed.isFinite {
            lastStatsDistance = stats.distanceMeters
            lastStatsElapsed = stats.elapsed
        }
        let currentPower = freshState.flatMap { Self.dischargePowerWatts($0.reading) }
        guard let state = freshState, let power = currentPower, !staleGPS else {
            motionAnchor = nil
            pendingEnergyWh = 0
            if let state = freshState, let power = currentPower {
                energyAnchor = EnergyAnchor(monotonic: now, boardKey: state.boardKey, powerWatts: power)
            } else {
                energyAnchor = nil
            }
            return
        }
        if tripReset {
            pendingEnergyWh = 0
            energyAnchor = EnergyAnchor(monotonic: now, boardKey: state.boardKey, powerWatts: power)
            motionAnchor = MotionAnchor(monotonic: now, boardKey: state.boardKey,
                                        distanceMeters: stats.distanceMeters, elapsed: stats.elapsed)
            return
        }
        integrateEnergyLocked(to: now, newPower: power, initial: nil)
        guard let motion = motionAnchor, motion.boardKey == state.boardKey else {
            pendingEnergyWh = 0
            motionAnchor = MotionAnchor(monotonic: now, boardKey: state.boardKey,
                                        distanceMeters: stats.distanceMeters, elapsed: stats.elapsed)
            return
        }
        let dt = now - motion.monotonic
        let meters = stats.distanceMeters - motion.distanceMeters
        let continuous = dt >= 0 && dt <= maximumIntegrationGap && meters >= 0
        guard continuous else {
            pendingEnergyWh = 0
            motionAnchor = MotionAnchor(monotonic: now, boardKey: state.boardKey,
                                        distanceMeters: stats.distanceMeters, elapsed: stats.elapsed)
            return
        }
        if let speed = stats.speedKmh, speed.isFinite, speed < 0.5, meters <= 0 {
            pendingEnergyWh = 0
            motionAnchor = MotionAnchor(monotonic: now, boardKey: state.boardKey,
                                        distanceMeters: stats.distanceMeters, elapsed: stats.elapsed)
            return
        }
        if meters > 0, dt > 0, meters / dt <= 125.0 {
            let legWh = pendingEnergyWh.isFinite ? pendingEnergyWh : 0
            pendingEnergyWh = 0
            let closed = window.add(meters: meters, wattHours: legWh)
            scheduleSaveLocked(immediate: closed)
            motionAnchor = MotionAnchor(monotonic: now, boardKey: state.boardKey,
                                        distanceMeters: stats.distanceMeters, elapsed: stats.elapsed)
        } else if meters == 0 {
            // Keep pending energy aligned with the next validated GPS distance increment.
            // The motion anchor stays at the last accepted distance/time so both cover the same leg.
        } else {
            pendingEnergyWh = 0
            motionAnchor = MotionAnchor(monotonic: now, boardKey: state.boardKey,
                                        distanceMeters: stats.distanceMeters, elapsed: stats.elapsed)
        }
    }

    private func baseValuesLocked(_ options: NiuDashOptions, now: TimeInterval) -> NiuDashValues {
        var values = NiuDashValues()
        let freshState = freshBMSLocked(now: now)
        values.bmsFresh = freshState != nil
        let mask = options.effectiveMask
        let socVisible = mask & 1 != 0 && !options.cloudSoc
        let whKm = freshState != nil ? window.wattHoursPerKm() : nil
        if mask & 4 != 0, let whKm { values.whKm = whKm }
        if let state = freshState {
            let reading = state.reading
            if mask & 8 != 0, let amps = Self.dischargeCurrentAmps(reading) {
                values.amps = amps
            }
            if mask & 16 != 0, let spread = reading.cellResistanceSpreadMilliohms,
               spread.isFinite, spread >= 0 {
                values.resistanceMOhm = spread
            }
            if mask & 32 != 0, let delta = reading.cellDelta,
               delta.isFinite, delta >= 0 {
                values.deltaMV = delta * 1000.0
            }
            if socVisible {
                if let soc = Self.validBMSCharge(reading) {
                    values.soc = soc
                } else if let last = bmsLastKnownSOC, bmsSOCBoardKey == activeBoardKey {
                    values.soc = last
                    values.socIsLastKnown = true
                }
            }
            if mask & 2 != 0, !options.cloudRange, let whKm,
               let range = Self.localRangeKm(reading, whKm: whKm) {
                values.rangeKm = range
            }
        } else if socVisible, let last = bmsLastKnownSOC, bmsSOCBoardKey == activeBoardKey {
            values.soc = last
            values.socIsLastKnown = true
        }
        return values
    }

    // MARK: Cloud snapshot and throttled fetch

    private func updateCloudLocked(_ values: inout NiuDashValues, options: NiuDashOptions,
                                   now: TimeInterval, ultra: Bool = false) -> CloudFetchPlan? {
        let batteryRequested = NiuDashSourceMask.cloudRequested(storedMask: options.mask,
                                                                 cloudSoc: options.cloudSoc,
                                                                 cloudRange: options.cloudRange)
        let pressureVisible = options.wheelPressure
        let temperatureVisible = options.wheelTemperature
        let wheelRequested = NiuDashSourceMask.wheelRequested(wheelPressure: pressureVisible,
                                                               wheelTemperature: temperatureVisible)
        guard batteryRequested || wheelRequested else {
            values.cloudNote = ""
            values.wheelNote = ""
            return nil
        }
        let mask = options.effectiveMask
        let socVisible = batteryRequested && options.cloudSoc && (mask & 1) != 0
        let rangeVisible = batteryRequested && options.cloudRange && (mask & 2) != 0
        guard let memory = NiuKqiCloudMemorySession.current() else {
            resetCloudLocked(generation: nil)
            if batteryRequested {
                if socVisible, let last = NiuKqiCloudMemorySession.savedVehicleLastValidSOC() {
                    values.soc = last
                    values.socIsLastKnown = true
                }
                values.cloudNote = NiuDashCloudLoginNote
            }
            if wheelRequested {
                values.wheelNote = NiuDashCloudLoginNote
            }
            return nil
        }
        if cloudGenerationSeen != memory.generation {
            resetCloudLocked(generation: memory.generation)
        }
        let freshCache: CloudCache? = cloudCache.flatMap { cache in
            let age = now - cache.updatedAt
            return age.isFinite && age >= 0 && age <= cloudMaximumAge ? cache : nil
        }
        let freshWheelCache: WheelCloudCache? = wheelCloudCache.flatMap { cache in
            let age = now - cache.updatedAt
            return age.isFinite && age >= 0 && age <= cloudMaximumAge ? cache : nil
        }
        if batteryRequested {
            if socVisible {
                let freshSOC = freshCache.flatMap { $0.info.socPercent }.flatMap { Self.roundedSOCPercent($0) }
                if let freshSOC, !cloudLastFailure {
                    values.soc = freshSOC
                } else if let last = NiuKqiCloudMemorySession.lastValidSOC(for: memory.generation) {
                    values.soc = last
                    values.socIsLastKnown = true
                } else if let freshSOC {
                    // A prior successful fetch proves this value existed even if its slot write was unavailable.
                    values.soc = freshSOC
                    values.socIsLastKnown = true
                }
            }
            if rangeVisible, let freshCache, let mileage = freshCache.info.estimatedMileageKm,
               let range = Self.roundedRangeKm(mileage) {
                values.rangeKm = range
            }
        } else {
            values.cloudNote = ""
        }
        if wheelRequested {
            let nowMs = NiuKqiCloud.currentMilliseconds()
            if let info = freshWheelCache?.info, !wheelCloudLastFailure {
                let state = NiuKqiCloud.wheelDisplayState(
                    info, pressureRequested: pressureVisible,
                    temperatureRequested: temperatureVisible, nowMilliseconds: nowMs
                )
                values.frontPressureBar = state.frontPressureBar
                values.backPressureBar = state.backPressureBar
                values.frontTemperatureC = state.frontTemperatureC
                values.backTemperatureC = state.backTemperatureC
                values.frontWheelHistorical = state.frontHistorical
                values.backWheelHistorical = state.backHistorical
                if ultra {
                    // Never classify pressure using a different sensor's timestamp.
                    let p = NiuKqiCloud.wheelDisplayState(info, pressureRequested: pressureVisible,
                                                         temperatureRequested: false, nowMilliseconds: nowMs)
                    let t = NiuKqiCloud.wheelDisplayState(info, pressureRequested: false,
                                                         temperatureRequested: temperatureVisible, nowMilliseconds: nowMs)
                    values.frontWheelHistorical = p.frontHistorical
                    values.backWheelHistorical = p.backHistorical
                    // Preserve only readings admitted by the per-wheel cloud age policy.
                    // Do not reuse a historical temperature as a live vehicle value.
                    if t.frontHistorical {
                        values.ultraPreviousFrontC = t.frontTemperatureC
                        values.frontTemperatureC = nil
                    }
                    if t.backHistorical {
                        values.ultraPreviousRearC = t.backTemperatureC
                        values.backTemperatureC = nil
                    }
                }
            }
        } else {
            values.wheelNote = ""
        }
        var plan: CloudFetchPlan?
        let ready = cloudInFlightGeneration == nil &&
            (cloudLastAttempt == nil || now < cloudLastAttempt! || now - cloudLastAttempt! >= cloudMinimumInterval)
        if ready {
            cloudLastAttempt = now
            cloudInFlightGeneration = memory.generation
            plan = CloudFetchPlan(generation: memory.generation, session: memory.session, sn: memory.sn,
                                  batteryRequested: batteryRequested, wheelRequested: wheelRequested)
        }
        if batteryRequested {
            if let freshCache {
                let age = max(0, now - freshCache.updatedAt)
                if cloudLastFailure, let failedAt = cloudLastFailureAt, failedAt >= freshCache.updatedAt {
                    values.cloudNote = CWL("云端暂不可用")
                } else if let missingNote = Self.missingCloudNote(socVisible: socVisible,
                                                                   rangeVisible: rangeVisible,
                                                                   info: freshCache.info) {
                    values.cloudNote = missingNote
                } else {
                    values.cloudNote = CWL("云端更新于 ") + Self.cloudAgeText(age)
                }
            } else if cloudLastFailure {
                values.cloudNote = CWL("云端暂不可用")
            } else if cloudInFlightGeneration == memory.generation {
                values.cloudNote = cloudCache == nil ? CWL("正在获取云端数据") : CWL("云端数据已过期，正在刷新")
            } else if cloudCache != nil {
                values.cloudNote = CWL("云端数据已过期")
            } else {
                values.cloudNote = CWL("正在获取云端数据")
            }
        }
        if wheelRequested {
            let nowMs = NiuKqiCloud.currentMilliseconds()
            if let freshWheelCache {
                if wheelCloudLastFailure, let failedAt = wheelCloudLastFailureAt, failedAt >= freshWheelCache.updatedAt {
                    values.wheelNote = CWL("胎压胎温云端数据暂不可用")
                } else if Self.missingWheelNote(pressureVisible: pressureVisible,
                                                temperatureVisible: temperatureVisible,
                                                info: freshWheelCache.info, nowMilliseconds: nowMs) {
                    let state = NiuKqiCloud.wheelDisplayState(
                        freshWheelCache.info, pressureRequested: pressureVisible,
                        temperatureRequested: temperatureVisible, nowMilliseconds: nowMs
                    )
                    values.wheelNote = (state.frontHistorical || state.backHistorical)
                        ? CWL("当前为最近一次传感器读数，所选胎压胎温数据不完整")
                        : CWL("云端缺少所选胎压胎温数据")
                } else {
                    values.wheelNote = Self.wheelSensorNote(
                        pressureVisible: pressureVisible, temperatureVisible: temperatureVisible,
                        info: freshWheelCache.info, nowMilliseconds: nowMs
                    )
                }
            } else if wheelCloudLastFailure {
                values.wheelNote = CWL("胎压胎温云端数据暂不可用")
            } else if cloudInFlightGeneration == memory.generation {
                values.wheelNote = wheelCloudCache == nil ? CWL("正在获取胎压胎温数据…")
                    : CWL("胎压胎温云端数据已过期，正在刷新")
            } else if wheelCloudCache != nil {
                values.wheelNote = CWL("胎压胎温云端数据已过期")
            } else {
                values.wheelNote = CWL("正在获取胎压胎温数据…")
            }
        }
        return plan
    }

    private static func missingWheelNote(pressureVisible: Bool, temperatureVisible: Bool,
                                         info: NiuKqiCloudWheelInfo, nowMilliseconds: Int64) -> Bool {
        func selected(_ reading: NiuKqiCloudWheelReading?) -> Bool {
            guard let reading else { return false }
            return NiuKqiCloud.isDisplayableWheelReading(reading, nowMilliseconds: nowMilliseconds)
        }
        if pressureVisible,
           !selected(info.frontPressureBar) || !selected(info.backPressureBar) {
            return true
        }
        if temperatureVisible,
           !selected(info.frontTemperatureC) || !selected(info.backTemperatureC) {
            return true
        }
        return false
    }

    private static func wheelUpdatedAgePhrase(_ ageMs: Int64) -> String {
        let seconds = max(0, ageMs) / 1000
        if seconds < 60 {
            return CWL("更新于 {1} 秒前", [String(describing: (seconds))])
        }
        if seconds < 3600 {
            return CWL("更新于 {1} 分钟前", [String(describing: (seconds / 60))])
        }
        if seconds < 86400 {
            return CWL("更新于 {1} 小时前", [String(describing: (seconds / 3600))])
        }
        return CWL("更新于 {1} 天前", [String(describing: (seconds / 86400))])
    }

    private static func wheelSensorNote(pressureVisible: Bool, temperatureVisible: Bool,
                                        info: NiuKqiCloudWheelInfo, nowMilliseconds: Int64) -> String {
        func selected(front: Bool) -> [NiuKqiCloudWheelReading] {
            var readings: [NiuKqiCloudWheelReading] = []
            if pressureVisible {
                let reading = front ? info.frontPressureBar : info.backPressureBar
                if let reading { readings.append(reading) }
            }
            if temperatureVisible {
                let reading = front ? info.frontTemperatureC : info.backTemperatureC
                if let reading { readings.append(reading) }
            }
            return readings.filter {
                NiuKqiCloud.isDisplayableWheelReading($0, nowMilliseconds: nowMilliseconds)
            }
        }
        let front = selected(front: true)
        let back = selected(front: false)
        let all = front + back
        guard !all.isEmpty else { return CWL("云端缺少所选胎压胎温数据") }
        let historical = all.contains {
            NiuKqiCloud.isHistoricalWheelReading($0, nowMilliseconds: nowMilliseconds)
        }
        if historical, !front.isEmpty, !back.isEmpty {
            let frontAge = front.compactMap {
                NiuKqiCloud.wheelReadingAgeMilliseconds($0, nowMilliseconds: nowMilliseconds)
            }.max() ?? 0
            let backAge = back.compactMap {
                NiuKqiCloud.wheelReadingAgeMilliseconds($0, nowMilliseconds: nowMilliseconds)
            }.max() ?? 0
            return CWL("当前为最近一次传感器读数，前轮{1}，后轮{2}", [
                wheelUpdatedAgePhrase(frontAge), wheelUpdatedAgePhrase(backAge),
            ])
        }
        let age = all.compactMap {
            NiuKqiCloud.wheelReadingAgeMilliseconds($0, nowMilliseconds: nowMilliseconds)
        }.max() ?? 0
        let seconds = max(0, age) / 1000
        if seconds < 60 {
            return CWL("云端胎压胎温更新于 {1} 秒前", [String(describing: (seconds))])
        }
        if seconds < 3600 {
            return CWL("云端胎压胎温更新于 {1} 分钟前", [String(describing: (seconds / 60))])
        }
        if seconds < 86400 {
            return CWL("云端胎压胎温更新于 {1} 小时前", [String(describing: (seconds / 3600))])
        }
        return CWL("云端胎压胎温更新于 {1} 天前", [String(describing: (seconds / 86400))])
    }

    /// Explicit refresh: no GPS/BMS/TCP/preview/cache-interval dependency; coalesces in-flight
    /// and bounds rapid repeat taps. A different vehicle/session generation invalidates late replies.
    func requestCloudRefresh() {
        let options = NiuDashOptions.load()
        let batteryRequested = NiuDashSourceMask.cloudRequested(storedMask: options.mask,
                                                                 cloudSoc: options.cloudSoc,
                                                                 cloudRange: options.cloudRange)
        let wheelRequested = NiuDashSourceMask.wheelRequested(wheelPressure: options.wheelPressure,
                                                               wheelTemperature: options.wheelTemperature)
        guard batteryRequested || wheelRequested else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard let memory = NiuKqiCloudMemorySession.current() else {
            resetCloudLocked(generation: nil)
            lock.unlock()
            return
        }
        if cloudGenerationSeen != memory.generation {
            resetCloudLocked(generation: memory.generation)
        }
        if cloudInFlightGeneration != nil {
            lock.unlock()
            return
        }
        if let last = cloudLastExplicitAttempt, now >= last, now - last < cloudExplicitDebounce {
            lock.unlock()
            return
        }
        cloudLastExplicitAttempt = now
        cloudLastAttempt = now
        cloudInFlightGeneration = memory.generation
        let plan = CloudFetchPlan(generation: memory.generation, session: memory.session, sn: memory.sn,
                                  batteryRequested: batteryRequested, wheelRequested: wheelRequested)
        lock.unlock()
        launchCloudFetch(plan)
    }

    private func launchCloudFetch(_ plan: CloudFetchPlan) {
        Task.detached(priority: .utility) {
            async let fetchedBattery: NiuKqiCloudBatteryInfo? = {
                guard plan.batteryRequested else { return nil }
                return try? await NiuKqiCloud.fetchBatteryInfo(plan.session, sn: plan.sn)
            }()
            async let fetchedWheels: NiuKqiCloudWheelInfo? = {
                guard plan.wheelRequested else { return nil }
                return await NiuKqiCloud.fetchWheelInfo(plan.session, sn: plan.sn)
            }()
            let result = await (fetchedBattery, fetchedWheels)
            NiuDashRuntime.shared.completeCloudFetch(generation: plan.generation,
                                                     batteryRequested: plan.batteryRequested,
                                                     info: result.0,
                                                     wheelRequested: plan.wheelRequested,
                                                     wheels: result.1)
        }
    }

    private func completeCloudFetch(generation: UInt64, batteryRequested: Bool,
                                    info: NiuKqiCloudBatteryInfo?,
                                    wheelRequested: Bool,
                                    wheels: NiuKqiCloudWheelInfo?) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock(); defer { lock.unlock() }
        guard cloudInFlightGeneration == generation, cloudGenerationSeen == generation else { return }
        guard let memory = NiuKqiCloudMemorySession.current(), memory.generation == generation else {
            resetCloudLocked(generation: nil)
            return
        }
        cloudInFlightGeneration = nil
        if batteryRequested {
            if let info {
                cloudCache = CloudCache(info: info, updatedAt: now)
                cloudLastFailure = false
                cloudLastFailureAt = nil
                if let soc = info.socPercent, let rounded = Self.roundedSOCPercent(soc) {
                    _ = NiuKqiCloudMemorySession.recordValidSOC(rounded, generation: generation)
                }
            } else {
                cloudLastFailure = true
                cloudLastFailureAt = now
            }
        }
        if wheelRequested {
            if let wheels {
                wheelCloudCache = WheelCloudCache(info: wheels, updatedAt: now)
                wheelCloudLastFailure = false
                wheelCloudLastFailureAt = nil
            } else {
                wheelCloudLastFailure = true
                wheelCloudLastFailureAt = now
            }
        }
    }

    private func resetCloudLocked(generation: UInt64?) {
        cloudGenerationSeen = generation
        cloudCache = nil
        cloudLastAttempt = nil
        cloudLastExplicitAttempt = nil
        cloudLastFailure = false
        cloudLastFailureAt = nil
        cloudInFlightGeneration = nil
        wheelCloudCache = nil
        wheelCloudLastFailure = false
        wheelCloudLastFailureAt = nil
    }

    // MARK: Integration and persistence helpers

    private func integrateEnergyLocked(to time: TimeInterval, newPower: Double,
                                       initial: (TimeInterval, Double)?) {
        guard time.isFinite, newPower.isFinite, let boardKey = activeBoardKey else {
            pendingEnergyWh = 0
            energyAnchor = nil
            return
        }
        if energyAnchor == nil, let initial, initial.0.isFinite, initial.1.isFinite {
            energyAnchor = EnergyAnchor(monotonic: initial.0, boardKey: boardKey, powerWatts: initial.1)
        }
        guard let anchor = energyAnchor, anchor.boardKey == boardKey else {
            pendingEnergyWh = 0
            energyAnchor = EnergyAnchor(monotonic: time, boardKey: boardKey, powerWatts: newPower)
            return
        }
        let dt = time - anchor.monotonic
        guard dt >= 0, dt <= maximumIntegrationGap else {
            pendingEnergyWh = 0
            energyAnchor = EnergyAnchor(monotonic: time, boardKey: boardKey, powerWatts: newPower)
            return
        }
        if dt > 0 {
            let energy = ((anchor.powerWatts + newPower) / 2.0) * dt / 3600.0
            if energy.isFinite {
                let next = pendingEnergyWh + energy
                pendingEnergyWh = next.isFinite ? next : 0
            }
        }
        energyAnchor = EnergyAnchor(monotonic: time, boardKey: boardKey, powerWatts: newPower)
    }

    private func resetIntegrationLocked() {
        energyAnchor = nil
        pendingEnergyWh = 0
        motionAnchor = nil
    }

    private func clearBMSReadingLocked() {
        bmsState = nil
        resetIntegrationLocked()
        lastProcessedSignature = nil
    }

    private func freshBMSLocked(now: TimeInterval) -> BMSState? {
        guard let state = bmsState, state.boardKey == activeBoardKey,
              now >= state.sampleUptime, now - state.sampleUptime <= bmsMaximumAge else { return nil }
        return state
    }

    private func scheduleSaveLocked(immediate: Bool) {
        guard let key = activeBoardKey else { return }
        let raw = window.encoded()
        if let oldKey = pendingSaveKey, oldKey != key {
            // Never cancel a previous board's pending window; flush its payload now and leave
            // the old work item detached so the new board's coalescing cannot cancel it.
            if let oldRaw = pendingSaveRaw {
                let payload = oldRaw
                let oldKeyCopy = oldKey
                persistenceQueue.async { NiuDashRuntime.writeWindow(payload, key: oldKeyCopy) }
            }
            pendingSaveWork = nil
            pendingSaveKey = nil
            pendingSaveRaw = nil
        } else {
            pendingSaveWork?.cancel()
            pendingSaveWork = nil
        }
        pendingSaveKey = key
        pendingSaveRaw = raw
        let work = DispatchWorkItem { NiuDashRuntime.writeWindow(raw, key: key) }
        pendingSaveWork = work
        if immediate {
            persistenceQueue.async(execute: work)
        } else {
            persistenceQueue.asyncAfter(deadline: .now() + 1.0, execute: work)
        }
    }

    private func flushPendingSaveLocked() {
        guard pendingSaveWork != nil else { return }
        pendingSaveWork = nil
        guard let key = pendingSaveKey, let raw = pendingSaveRaw else {
            pendingSaveKey = nil
            pendingSaveRaw = nil
            return
        }
        pendingSaveKey = nil
        pendingSaveRaw = nil
        persistenceQueue.async { NiuDashRuntime.writeWindow(raw, key: key) }
    }

    private static func writeWindow(_ raw: String, key: String) {
        UserDefaults.standard.set(raw, forKey: key)
    }

    private static func hashedBoardKey(_ id: UUID) -> String {
        let digest = SHA256.hash(data: Data("carkit.niu.dash.ride.v1:\(id.uuidString.uppercased())".utf8))
        let suffix = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "niu.dash.ride.v1." + suffix
    }

    private static func validBMSCharge(_ reading: ANTBMSReading) -> Int? {
        guard reading.available.contains("charge") else { return nil }
        let raw: Int? = reading.stateOfCharge
        guard let value = raw, (0...100).contains(value) else { return nil }
        return value
    }

    private static func readStoredSOC(defaults: UserDefaults, key: String) -> Int? {
        guard let value = defaults.object(forKey: key) as? Int, (0...100).contains(value) else { return nil }
        return value
    }

    private static func writeStoredSOC(_ value: Int, defaults: UserDefaults, key: String) {
        guard (0...100).contains(value) else { return }
        defaults.set(value, forKey: key)
    }

    // MARK: Protocol-signed value helpers

    private static func dischargeCurrentAmps(_ reading: ANTBMSReading) -> Double? {
        guard reading.available.contains("current"), reading.current.isFinite else { return nil }
        let raw = reading.current
        if abs(raw) < 1e-9 { return 0 }
        if reading.available.contains("state") {
            switch reading.stateCode {
            case 2: return -abs(raw) // charging => negative discharge current
            case 4: return abs(raw)  // discharging => positive discharge current
            default: break
            }
        }
        switch reading.family {
        case .ant:
            // Fallback without a charge/discharge state code: keep raw sign for discharge-positive.
            return raw
        case .lanbao, .luxing:
            // These meters preserve their original sign, already discharge positive.
            return raw
        default:
            // Remaining decoders normalize discharge positive.
            return raw
        }
    }

    private static func dischargePowerWatts(_ reading: ANTBMSReading) -> Double? {
        guard reading.available.contains("voltage"), reading.available.contains("current"),
              reading.voltage.isFinite, reading.voltage > 0,
              let current = dischargeCurrentAmps(reading) else { return nil }
        let power = reading.voltage * current
        return power.isFinite ? power : nil
    }

    private static func localRangeKm(_ reading: ANTBMSReading, whKm: Double) -> Int? {
        guard reading.available.contains("remaining"), reading.available.contains("voltage"),
              whKm.isFinite, whKm > 0,
              reading.remainingAh.isFinite, reading.voltage.isFinite,
              reading.remainingAh >= 0, reading.voltage > 0 else { return nil }
        let remainingWh = reading.remainingAh * reading.voltage
        guard remainingWh.isFinite else { return nil }
        if remainingWh <= 0 { return 0 }
        let km = (remainingWh / whKm).rounded()
        guard km.isFinite, km >= 0, km <= 9999 else { return nil }
        return Int(km)
    }

    private static func roundedSOCPercent(_ value: Double) -> Int? {
        guard value.isFinite, value >= 0, value <= 100 else { return nil }
        let rounded = value.rounded()
        guard rounded.isFinite, rounded >= 0, rounded <= 100 else { return nil }
        return Int(rounded)
    }

    private static func roundedRangeKm(_ value: Double) -> Int? {
        guard value.isFinite, value >= 0, value <= 9999 else { return nil }
        let rounded = value.rounded()
        guard rounded.isFinite, rounded >= 0, rounded <= 9999 else { return nil }
        return Int(rounded)
    }

    private static func missingCloudNote(socVisible: Bool, rangeVisible: Bool,
                                         info: NiuKqiCloudBatteryInfo) -> String? {
        let missingSOC = socVisible && info.socPercent == nil
        let missingRange = rangeVisible && info.estimatedMileageKm == nil
        if missingSOC && missingRange { return CWL("云端缺少所选数据") }
        if missingSOC { return CWL("云端缺少电量数据") }
        if missingRange { return CWL("云端缺少续航数据") }
        return nil
    }

    private static func cloudAgeText(_ age: TimeInterval) -> String {
        let seconds = max(0, Int(age.rounded(.down)))
        if seconds < 60 { return CWL("{1} 秒前", [String(describing: (seconds))]) }
        if seconds < 3600 { return CWL("{1} 分钟前", [String(describing: (seconds / 60))]) }
        return CWL("{1} 小时前", [String(describing: (seconds / 3600))])
    }
}
