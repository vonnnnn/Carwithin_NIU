#if os(iOS) && !targetEnvironment(macCatalyst)
import ActivityKit
import WidgetKit
import CoreImage
#endif
import UIKit
import MediaPlayer
import SwiftUI
import Combine
import AVKit
import AVFoundation
#if !targetEnvironment(macCatalyst)
import VisionKit
#endif
import Network
import NetworkExtension
import CoreLocation
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import Security

final class ReceiverViewController: UIViewController, CLLocationManagerDelegate {
    private let receiver = NativeReceiver()
    private let antBMS = ANTBMSController()
    private let bluetooth = BLEBootstrap()
    private let sameDevice = SameDeviceProbe()
    private let transportProbe = DirectAccessoryTransport()
    private let controlBrowser = CarPlayControlBrowser()
    private let receiverBrowser = TDSCarKitReceiverBrowser()
    private let receiverPicker = UIButton(type: .system)
    private var remoteTarget: TDSCarKitReceiverBrowser.Target?
    private let modeControl = UISegmentedControl(items: [CWL("接收其他设备"), CWL("本机 CarPlay"), CWL("投送到 iPad")])
    private let nameField = UITextField()
    private let ipField = UITextField()
    private let ssidField = UITextField()
    private let passwordField = UITextField()
    private var passwordLoadedForSSID: String?
    private let channelField = UITextField()
    private let openNetworkSwitch = UISwitch()
    private enum SoundOutput: Int, CaseIterable {
        // Retain the persisted values so the existing Wi-Fi preference survives this change.
        case carWithin = 0, phone = 1, browser = 2

        var title: String { [CWL("在接收设备上播放"), CWL("由 iPhone 输出"), CWL("随画面传输（Wi-Fi）")][rawValue] }

        var explanation: String {
            switch self {
            case .carWithin: return CWL("声音由当前接收设备播放，例如 iPad 的扬声器。")
            case .phone: return CWL("用 iPhone 当前的声音输出。想让车机出声，请先配对并选中车机蓝牙。")
            case .browser: return CWL("由接收画面的设备播放。画面自动播放后，若网页提示「开启声音」，点一下即可。")
            }
        }
    }
    private var selectedSoundOutput: SoundOutput = {
        let defaults = UserDefaults.standard
        let receivesOnPad = UIDevice.current.userInterfaceIdiom == .pad
        let legacy: SoundOutput = receivesOnPad && (defaults.object(forKey: "speakerAudio") as? Bool ?? true)
            ? .carWithin : .phone
        let saved = (defaults.object(forKey: "soundOutput") as? Int).flatMap(SoundOutput.init(rawValue:)) ?? legacy
        if saved == .carWithin && !receivesOnPad {
            defaults.set(SoundOutput.phone.rawValue, forKey: "soundOutput")
            return .phone
        }
        return saved
    }()
    private var receivesAudioFromAnotherDevice: Bool { modeControl.selectedSegmentIndex == 0 }
    private var soundOutput: SoundOutput {
        if outputMode == .carLife || outputMode == .carLinkDirect || outputMode == .airPlay || outputMode.usesInstrumentWiFi { return .phone }
        if selectedSoundOutput == .carWithin && !receivesAudioFromAnotherDevice { return .phone }
        if selectedSoundOutput == .browser && !videoOutputSwitch.isOn { return .phone }
        return selectedSoundOutput
    }
    private let videoOutputSwitch = UISwitch()
    private let browserMapSwitch = UISwitch()
    private let videoOutputPortField = UITextField()
    private let secureVideoOutputPortField = UITextField()
    private let httpsMode = ChoiceMenu(items: [CWL("本地 IP"), "sslip.io", "DuckDNS"])
    private let httpsDomainField = UITextField()
    private let httpsTokenField = UITextField()
    private let httpsStatus = StatusLabel()
    private let portStatus = StatusLabel()
    private let pictureInPictureButton = UIButton(type: .system)
    private let hondaMirrorButton = UIButton(type: .system)
    private let driveControl = ChoiceMenu(items: [CWL("左舵"), CWL("右舵")])
    private let networkSummary = UILabel()
    private let locationManager = CLLocationManager()
    private var awaitingNetworkPermission = false
    private let niuExampleSSID = NiuNetworkProfile.exampleSSID
    private let niuSSIDHiddenKey = "niu.dashboardSSID.exampleHidden"
    private var activeWiFiForm: UUID?
    /// Wi-Fi form that asked to open this App's Settings; consumed once on the next activation.
    private var settingsReturnWiFiForm: UUID?
    private var fetchingNetwork = false
    private var canDetectWiFiName: Bool { (Bundle.main.object(forInfoDictionaryKey: "TDSWiFiNameDetection") as? String) == "YES" }
    /// The settings sheet while it is shown.
    private weak var settingsNavigation: UINavigationController?
    private let transportProbeButton = UIButton(type: .system)
    private let orientationControl = ChoiceMenu(items: [CWL("横屏"), CWL("竖屏")])
    private let wifiPathMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var networkStartupTask: Task<Void, Never>?
    private var waitingForNetwork = false
    private var niuJoinRequest: UUID?
    private var niuDashboardJoinRequest: UUID?
    private var niuDashboardJoinTask: Task<Void, Never>?
    private var niuSetup: NiuNetworkSetupAttempt?
    private var niuSetupDiagnostic: NiuWiFiSetupDiagnostic?
    private var niuOutputSessionID: UUID?
    private var niuOutputDiagnosticToken: UUID?
    private var niuProvisioningStartToken: UUID?
    private struct ProvisioningStartTarget {
        let address: String
        let mode: NiuWifiLinkMode
        let generation: UInt32
        let sourceIdentity: ObjectIdentifier
        let vehicle: String
        let revision: UInt64
        let binding: String?
    }
    private var niuProvisioningStartTarget: ProvisioningStartTarget?
    private struct NiuProvisioningConfirmedAction {
        let profile: NiuNetworkProfile?
        let autoJoinPreset: Bool
        let joinSSID: String?
        let startAfterProvisioning: Bool
        let targetName: String
        let targetDigest: String
        let targetIsAutomatic: Bool
    }
    private struct NiuProvisioningEnvironmentSnapshot {
        let mode: NiuWifiLinkMode
        let modelSnapshot: String
        let importedVehicleSnapshot: String?
        let bindingSnapshot: String?
        let startAfterProvisioning: Bool
    }
    private struct PendingNiuProvisioning {
        let gate: NiuProvisioningAssistGate
        let action: NiuProvisioningConfirmedAction
        let environment: NiuProvisioningEnvironmentSnapshot
        let token: UUID
    }
    private var pendingNiuProvisioning: PendingNiuProvisioning?
    private var niuProvisioningDispatchSnapshot: NiuProvisioningDispatchSnapshot?
    private var continuingNiuJoin = false
    private var networkRestartCount = 0
    private var localStartupID: UUID?
    private let aspectRatioControl = ChoiceMenu(items: [CWL("预设比例")] + ReceiverConfiguration.aspectRatios.map(\.title))
    private let resolutionControl = ChoiceMenu(items: ReceiverConfiguration.resolutions.map { "\($0.label)（\($0.width)×\($0.height)）" })
    private let frameRateControl = ChoiceMenu(items: [CWL("自动"), "30 FPS", "60 FPS"])
    private let codecControl = ChoiceMenu(items: [CWL("自动"), "H.264", "H.265"])
    /// 0 = follow the head unit's screen, 1 = the fixed resolution.
    private let sizeModeControl = ChoiceMenu(items: [CWL("跟随车机"), CWL("固定尺寸")])
    private let iconSizeControl = ChoiceMenu(items: ReceiverConfiguration.iconSizes.map { "\($0.title)（\($0.widthMM) mm）" })
    private let autoRestartSwitch = UISwitch()
    private let performanceControl = ChoiceMenu(items: BrowserPerformance.allCases.map(\.title))
    private let showTouchesSwitch = UISwitch()
    private let carButtonSwitch = UISwitch()
    private static let customVehicleIconKey = "customVehicleButtonPNG"
    private var customVehicleIcon: Data? { UserDefaults.standard.data(forKey: Self.customVehicleIconKey) }
    private var importingVehicleIcon = false
    /// 0 = off, 1 = when leaving the app, 2 = as soon as CarPlay shows.
    private let pictureInPictureTiming = ChoiceMenu(items: [CWL("关闭"), CWL("离开 App 时"), CWL("出画面后立即")])
    private var didRequestImmediatePiP = false
    /// What the running session was started with; compared against what the head unit reports.
    private var liveDisplay: DisplayPlan?
    /// Screen reported by a browser in this run; it wins over the saved default.
    private var reportedScreen: CarScreen?
    private var primaryViewer: UUID?
    private var screenAdaptation: DispatchWorkItem?
    /// Automatic restarts for lighter settings in this connection; at most two.
    private var autoRestarts = 0
    /// 0 = normal, 1 = 30 FPS, 2 = also at most 720p. Raised by CWL("自动重启") when a browser keeps hitching.
    private var lightLevel = 0
    private var restartingAutomatically = false
    private var pendingRestartReason: String?
    private enum BrowserBackgroundRecovery { case ready, awaitingVideo, timedOut }
    private var instrumentSourceRecovery: NativeReceiver.ReconnectingInstrument?
    private var instrumentRecoveryDeferred = false
    private var browserBackgroundRecovery: BrowserBackgroundRecovery = .ready
    private let appearanceControl = ChoiceMenu(items: ReceiverConfiguration.Appearance.allCases.map(\.title))
    /// CarPlay keys under the inline video.
    private let controlBar = UIStackView()
    private let secureBrowserURLLabel = UILabel()
    private let secureBrowserCopyButton = UIButton(type: .system)
    private let secureBrowserRow = UIStackView()
    private let secureBrowserDisclosure = UIButton(type: .system)
    private let httpsExpandedKey = "browserHTTPSExpanded"
    private var httpsExpanded: Bool { UserDefaults.standard.bool(forKey: httpsExpandedKey) }
    private let browserCard = UIStackView()
    private let zeehoCard = UIStackView()
    private let zeehoCardStatus = UILabel()
    private let zeehoStatus = StatusLabel()
    private let zeehoAddressField = UITextField()
    private let zeehoSEPlusAddressField = UITextField()
    private let qjZeehoAddressField = UITextField()
    private let zeehoSEPlusAutomaticSwitch = UISwitch()
    private let zeeho62AutomaticSwitch = UISwitch()
    private let zeehoSEPlusFrameRateControl = ChoiceMenu(items: ZeehoFrameRate.allCases.map(\.title))
    private let zeehoSEPlusCanvasControl = ChoiceMenu(items: ZeehoCanvas.allCases.map(\.title))
    private let zeehoSEPlusVideoModeControl = ChoiceMenu(items: ZeehoVideoMode.allCases.map(\.title))
    /// AE4i Pro+ 单独可调：帧率、码率、H.264 档位。
    private let zeehoAE4iFrameRateControl = ChoiceMenu(items: ZeehoFrameRate.allCases.map(\.title))
    private let zeehoAE4iBitrateControl = ChoiceMenu(items: ZeehoBitrate.allCases.map(\.title))
    private let zeehoAE4iEncodeProfileControl = ChoiceMenu(items: ZeehoEncodeProfile.allCases.map(\.title))
    private let audioRoutePicker: AVRoutePickerView = {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.widthAnchor.constraint(equalToConstant: 44).isActive = true
        picker.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return picker
    }()
    private var selectedZeehoCanvas: ZeehoCanvas {
        ZeehoCanvas(rawValue: zeehoSEPlusCanvasControl.selectedSegmentIndex) ?? .wide
    }
    private var selectedZeehoVideoMode: ZeehoVideoMode {
        guard outputMode == .zeehoSEPlus else { return .transcode }
        let mode = ZeehoVideoMode(rawValue: zeehoSEPlusVideoModeControl.selectedSegmentIndex) ?? .transcode
        return mode.effective(for: selectedZeehoFrameRate)
    }
    private var audioRouteDescription: String {
        AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portName)（\($0.portType.rawValue)）" }.joined(separator: "、")
    }
    private var selectedZeehoFrameRate: ZeehoFrameRate {
        if outputMode == .zeehoAE4i || outputMode == .zeehoAE6 || outputMode == .zeehoAE3 { return selectedZeehoAE4iFrameRate }
        guard outputMode == .zeehoSEPlus else { return .fps25 }
        let rates = ZeehoFrameRate.allCases
        let index = max(0, min(zeehoSEPlusFrameRateControl.selectedSegmentIndex, rates.count - 1))
        return rates[index]
    }
    private var selectedZeehoAE4iFrameRate: ZeehoFrameRate {
        let rates = ZeehoFrameRate.allCases
        let index = max(0, min(zeehoAE4iFrameRateControl.selectedSegmentIndex, rates.count - 1))
        return rates[index]
    }
    private var selectedZeehoAE4iBitrate: ZeehoBitrate {
        let options = ZeehoBitrate.allCases
        let index = max(0, min(zeehoAE4iBitrateControl.selectedSegmentIndex, options.count - 1))
        return options[index]
    }
    private var selectedZeehoAE4iEncodeProfile: ZeehoEncodeProfile {
        let options = ZeehoEncodeProfile.allCases
        let index = max(0, min(zeehoAE4iEncodeProfileControl.selectedSegmentIndex, options.count - 1))
        return options[index]
    }
    private var usesAutomaticZeehoAddress: Bool {
        if outputMode == .zeehoSEPlus { return zeehoSEPlusAutomaticSwitch.isOn }
        if outputMode == .zeehoAE5i { return true }
        return (outputMode == .zeeho || outputMode == .zeehoAE4i || outputMode == .zeehoAE6 || outputMode == .zeehoAE3) && zeeho62AutomaticSwitch.isOn
    }
    private var activeZeehoAddressField: UITextField {
        if outputMode == .qjSaisai450 { return qjZeehoAddressField }
        return outputMode == .zeehoSEPlus ? zeehoSEPlusAddressField : zeehoAddressField
    }
    private func updateZeehoStatus(_ message: String) {
        zeehoStatus.text = message
        zeehoCardStatus.text = message
    }
    private let motorcycleCard = UIStackView()
    private var motorcycleCardInstructions: UILabel?
    private let motorcycleCardStatus = UILabel()
    private let motorcycleStatus = StatusLabel()
    private let motorcycleAddressField = UITextField()
    private let vogeTestPatternButton = UIButton(type: .system)
    private let vogeTestOutput = CfmotoOutput(name: "voge250rr-test-pattern")
    private var vogeTestSessionID: UUID?
    private let eryaVideoPortField = UITextField()
    private let eryaControlPortField = UITextField()
    private var motorcycleLoadedAddressKey: String?
    private var motorcycleScanner: ThinkerRideBLE?
    private var motorcycleScanGeneration = 0
    private var motorcycleBluetoothKey: String { "motorcycleBLE-" + (outputMode.motorcycleProfile?.rawValue ?? "") }
    private var motorcycleAddressKey: String { "motorcycleIP-" + (outputMode.motorcycleProfile?.rawValue ?? "") }
    private func updateMotorcycleStatus(_ message: String) { motorcycleStatus.text = message; motorcycleCardStatus.text = message }

    private let cfmotoCard = UIStackView()
    private let cfmotoCardStatus = UILabel()
    private let cfmotoStatus = StatusLabel()
    private let cfmotoAddressField = UITextField()
    private let instrumentAutoStartSwitch = UISwitch()
    private let connectionAutoStartSwitch = UISwitch()
    private var instrumentAutoStartTimer: Timer?
    private var instrumentAutoStartProbing = false
    private var instrumentAutoStartSuppressed: String?
    private var instrumentAutoStartGeneration = UUID()

    /// 春风 5 寸 / 6.2 寸共用地址与端口，只有画面规格不同。
    private var cfmotoProfile: CfmotoProfile? {
        switch outputMode {
        case .cfmoto5: return .fiveInch
        case .cfmoto62: return .sixInch
        default: return nil
        }
    }
    private func updateCfmotoStatus(_ message: String) {
        cfmotoStatus.text = message
        cfmotoCardStatus.text = message
    }
    private let eylinkCard = UIStackView()
    private let eylinkCardStatus = UILabel()
    private let eylinkStatus = StatusLabel()
    private let eylinkAddressField = UITextField()
    /// EYLink 输出只保留 820R（500RR 改用 ZxMoto 预设）。仪表 OK 实测镜像窗口 800×368；
    /// CarPlay 画布按同比例 2 倍声明 1600×736，再由 EYLink 输出精确缩小 0.5。
    private var eylinkProfile: EylinkProfile? {
        outputMode == .zxmoto820r ? .zxmoto820r : nil
    }
    private func updateEylinkStatus(_ message: String) {
        eylinkStatus.text = message
        eylinkCardStatus.text = message
    }
    private let ninebotCard = UIStackView()
    private static let ninebotVehicleInstructions = CWL("让 iPhone 加入仪表 Wi-Fi。配对并选择车辆后，CarWithin 会在启动投屏时自动开启仪表导航。")
    private var ninebotInstructions: String {
        return outputMode == .ninebot
            ? CWL("连接仪表 Wi-Fi，先启动本机 CarPlay。没有画面时，再到九号出行开启投屏导航。")
            : CWL("加入仪表 Wi-Fi 后，先在这里启动 CarPlay，再到九号出行开启投屏导航，并让九号出行留在后台。")
    }
    private let ninebotCardStatus = UILabel()
    private let ninebotStatus = StatusLabel()
    private let ninebotAddressField = UITextField()
    private let ninebot43AddressField = UITextField()
    private var ninebotVehicle: NinebotVehicleConnection?
    private var ninebotCardInstructions: UILabel?
    private let ninebotVehicleAutoWakeSwitch = UISwitch()
    private static let ninebotVehicleAutoWakeKey = "ninebot43VehiclePairingExperiment"
    private let ninebotVehicleButton = UIButton(type: .system)
    private let ninebotQuickRePairButton = UIButton(type: .system)
    private let ninebotVehicleStatus = UILabel()
    private var ninebotVehicleObservation: AnyCancellable?
    private var requestedVehicleProjection = false
    private var activeNinebotAddressField: UITextField { outputMode == .ninebot43 ? ninebot43AddressField : ninebotAddressField }
    private var offersNinebotVehicleAutoWake: Bool {
        modeControl.selectedSegmentIndex != 2 && outputMode.ninebotMode != nil
    }

    private var ninebotVehicleProfileSuffix: String {
        switch outputMode.ninebotMode {
        case .fiveInch: return ".5inch"
        case .sevenInch: return ".7inch"
        default: return ""
        }
    }
    private var ninebotVehicleProfileEnabledKey: String {
        Self.ninebotVehicleAutoWakeKey + ninebotVehicleProfileSuffix
    }

    private var supportsNinebotVehicle: Bool {
        offersNinebotVehicleAutoWake && ninebotVehicleAutoWakeSwitch.isOn
    }

    private var retriesNinebotNavigation: Bool {
        supportsNinebotVehicle && (outputMode == .ninebot43 || outputMode == .ninebotSeven)
    }

    private func updateNinebotStatus(_ message: String) {
        ninebotStatus.text = message
        ninebotCardStatus.text = message
    }
    private func refreshNinebotQuickRePairButton() {
        guard supportsNinebotVehicle, let ninebotVehicle else {
            ninebotQuickRePairButton.isHidden = true
            return
        }
        let hasSelected = ninebotVehicle.garage.selected != nil
        ninebotQuickRePairButton.isHidden = !hasSelected
        guard hasSelected else { return }
        if ninebotVehicle.isPairing {
            ninebotQuickRePairButton.configuration?.title = CWL("取消配对")
            ninebotQuickRePairButton.isEnabled = !running && !waitingForNetwork
        } else {
            ninebotQuickRePairButton.configuration?.title = CWL("一键重新配对（按 P 键）")
            ninebotQuickRePairButton.isEnabled = !running && !waitingForNetwork && ninebotVehicle.canQuickRePair
        }
    }
    private let tailingCard = UIStackView()
    private let tailingCardTitle = UILabel()
    private var tailingCardHelp: UILabel?
    private let tailingCardStatus = UILabel()
    private let tailingAddressField = UITextField()
    private let tailingSevenAddressField = UITextField()
    private let tailingStatus = StatusLabel()
    private func updateTailingStatus(_ message: String) {
        tailingStatus.text = message; tailingCardStatus.text = message
    }
    private let niuCard = UIStackView()
    private let niuBLECard = UIStackView()
    private let niuBLECardStatus = UILabel()
    private let bleRefreshButton = UIButton(type: .system)
    private let bleOutputPreview = UIImageView()
    private let blePreviewCaption = UILabel()
    private let bleStatsLabel = UILabel()
    private var bleStatsTimer: Timer?
    private var blePreviewRatio: NSLayoutConstraint?
    private let blePresetButton = UIButton(type: .system)
    private weak var projectionBluetooth: NiuBluetoothViewController?
    // 小牛独立投屏（手机整屏/独立地图/骑行仪表）与 CarPlay 互斥；默认来源保持 CarPlay。
    private let independentCoordinator = NiuIndependentCoordinator()
    private let independentPanel = NiuIndependentPanelView()
    private var independentWifiSessionID: UUID?
    // The user returns from Bluetooth diagnostics to Wi-Fi setup on the same link.
    private var networkBluetooth: NiuBluetoothViewController?
    private var niuRuntimeStatus: NiuOutputRuntimeStatus?
    private var lastNiuRuntimeUIReloadAt: TimeInterval = 0
    private var activeNiuLocalAddress: String?
    private let niuCardStatus = UILabel()
    private let niuAddressField = UITextField()
    private let niuLinkModeControl = UISegmentedControl(items: NiuWifiLinkMode.allCases.map { $0.shortTitle })
    private let niuLinkGuidanceLabel = UILabel()
    /// Address learned from an authorized vehicle snapshot. It is never written
    /// to the manual field or saved; it is revalidated against the source
    /// identity, generation, selected mode and local network on every use.
    private struct TransientNiuTarget {
        let address: String
        let mode: NiuWifiLinkMode
        let generation: UInt32
        let sourceIdentity: ObjectIdentifier
    }
    private var dashboardSearch: NiuDashboardDiscovery?
    private var localDashboard: (ip: String, mode: NiuWifiLinkMode, link: NiuLocalLinkCandidate, epoch: UUID?)?
    private var transientNiuTarget: TransientNiuTarget?
    private weak var transientNiuSource: NiuWiFiProjectionInfoSource?
    private let niuMotionRefreshSwitch = UISwitch()
    private let niuStatus = StatusLabel()
    private func updateNiuStatus(_ message: String) {
        niuStatus.text = message; niuCardStatus.text = message
    }
    private func refreshNiuIdleStatus() {
        guard !running else { return }
        let settings = NiuVideoSettings.load()
        let link = NiuWifiLinkSettings.load()
        let manual = link.target(for: link.mode)
        let transient = manual.isEmpty ? transientNiuAddress(for: link.mode) : nil
        let resolved = link.resolution(for: link.mode, transient: transient)
        let autoDiscover = manual.isEmpty && transient == nil &&
            (link.mode == .phoneHotspot || link.mode == .joinedNetwork)
        let targetText: String
        if let resolved {
            targetText = resolved.usesP2PFallback
                ? resolved.value + CWL("（直连默认）")
                : resolved.value + (transient == nil ? "" : CWL("（仅本次读取）"))
        } else {
            targetText = autoDiscover ? CWL("启动时自动发现") : CWL("未填写仪表 IP")
        }
        var status = CWL("等待启动 CarPlay · {1} · {2} · {3} kbps · 源 {4} · {5} · 仪表 IP：{6}", [
            niuSendSummary(settings), settings.frameRate.summary, String(settings.bitrate / 1000),
            settings.sourceFrameRateSummary, link.mode.title, targetText
        ])
        if !autoDiscover, let problem = link.validation(for: link.mode, transient: transient).message {
            status += " · " + problem
        }
        updateNiuStatus(status)
    }
    /// 小屏仪表的 CarPlay 源画布会比发送尺寸大，状态与设置里需要同时给出两者。
    private func niuSendSummary(_ settings: NiuVideoSettings) -> String {
        let geometry = settings.aspectGeometry
        let base: String
        if geometry.sourceWidth == settings.resolution.width && geometry.sourceHeight == settings.resolution.height {
            base = settings.resolution.title
        } else {
            base = CWL("{1}（CarPlay 源 {2}×{3}）", [settings.resolution.title,
                String(geometry.sourceWidth), String(geometry.sourceHeight)])
        }
        guard geometry.usesCompensation else { return base }
        return base + " · " + geometry.compensationLabel
    }
    /// NIU 预设按画面尺寸分组保存边距，默认全屏。
    private var niuViewAreaVariant: String? {
        let settings = NiuVideoSettings.load()
        return settings.preset.viewAreaVariant(resolution: settings.resolution)
    }
    /// NIU 使用画面尺寸分组；上游仪表沿用 motoplay 的 SSID / 仪表 key。
    private var viewAreaInstrumentKey: String? {
        outputMode == .niu ? niuViewAreaVariant : motoplaySettingsKey
    }
    private func loadViewArea(output: Int) -> DisplayViewArea {
        DisplayViewArea.load(output: output, instrument: viewAreaInstrumentKey)
    }
    private let zxmotoAddressField = UITextField()
    private let zxmotoPortField = UITextField()
    private let zxmotoStatus = StatusLabel()
    private func updateZxMotoStatus(_ message: String) { zxmotoStatus.text = message }
    private let carLinkCard = UIStackView()
    private let carLinkCardStatus = UILabel()
    private let carLifeCard = UIStackView()
    private let airPlayCard = UIStackView()
    private let carLifeCardStatus = UILabel()
    private let airPlayCardStatus = UILabel()
    private let airPlayRoutePicker = AVRoutePickerView()
    private let airPlayRetryButton = UIButton(type: .system)
    private let browserURLLabel = UILabel()
    private let browserViewersLabel = UILabel()
    private let browserCopyButton = UIButton(type: .system)
    private let bluetoothSetupSwitch = UISwitch()
    private var needsNetworkDetails: Bool { modeControl.selectedSegmentIndex != 0 || bluetoothSetupSwitch.isOn }
    private let startButton = UIButton(type: .system)
    private let heading = UILabel()
    private let explanation = UILabel()
    private let statusLabel = UILabel()
    private let startupHint = UILabel()
    private var startupHintTask: DispatchWorkItem?
    private var startupHintGeneration = UUID()
    private let connectionHelp = UILabel()
    private let logView = UITextView()
    private let debugModeSwitch = UISwitch()
    private let videoSurface = H264Surface()
    private let inlineVideoContainer = UIView()
    private var inlineVideoConstraints: [NSLayoutConstraint] = []
    private lazy var pictureInPicture = CarPlayPictureInPicture(surface: videoSurface)
    private let keepAlive = BackgroundKeepAlive()
    private let keepAliveSwitch = UISwitch()
    private func choosePhotoModel() {
        let alert = UIAlertController(title: CWL("蓝牙车型预设"), message: nil, preferredStyle: .alert)
        for model in NiuPhotoModel.allCases {
            let name = model.title + (model == .play ? CWL(" · 待验证") : "")
            alert.addAction(UIAlertAction(title: name, style: .default) { [weak self] _ in
                NiuPhotoModel.current = model
                self?.reloadVisibleSettings()
            })
        }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        (settingsNavigation?.topViewController ?? self).present(alert, animated: true)
    }

    private func editPhotoField(_ field: NiuPhotoField) {
        let spec = field.spec
        let message = "\(spec.range.lowerBound)–\(spec.range.upperBound) \(spec.unit) · 默认 \(NiuPhotoModel.current.initial(field)) \(spec.unit)"
        let alert = UIAlertController(title: CWL(spec.title), message: message, preferredStyle: .alert)
        let save = UIAlertAction(title: CWL("保存"), style: .default) { [weak self, weak alert] _ in
            guard let n = Int(alert?.textFields?.first?.text ?? ""), spec.range.contains(n) else { return }
            UserDefaults.standard.set(n, forKey: field.key)
            self?.reloadVisibleSettings()
        }
        alert.addTextField { input in
            input.keyboardType = .numberPad
            input.text = String(field.read())
            input.addAction(UIAction { [weak input, weak save] _ in
                save?.isEnabled = spec.range.contains(Int(input?.text ?? "") ?? -1)
            }, for: .editingChanged)
        }
        if field == .limit {
            alert.message = message + "\n" + CWL("这是每张 JPEG 的上限，超限会自动降低质量。")
            let defaultBytes = NiuPhotoModel.current.initial(field)
            let key = field.key
            let choices = NiuPhotoField.sizePresets
            for bytes in choices + (choices.contains(defaultBytes) ? [] : [defaultBytes]) {
                let title = NiuPhotoField.sizeLabel(bytes) + (bytes == defaultBytes ? CWL("（默认）") : "")
                alert.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                    UserDefaults.standard.set(bytes, forKey: key)
                    self?.reloadVisibleSettings()
                })
            }
        }
        if field == .interval {
            alert.addAction(UIAlertAction(title: CWL("0 ms · 收到回执后继续"), style: .default) { [weak self] _ in
                UserDefaults.standard.set(0, forKey: field.key)
                self?.reloadVisibleSettings()
            })
        }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(save)
        (settingsNavigation?.topViewController ?? self).present(alert, animated: true)
    }

    // MARK: - 实测参数快照（按车型/模式隔离，仅本机；不含网络与身份）

    private func confirmNiuSnapshot(title: String, message: String, action: String,
                                    destructive: Bool = false, run: @escaping () -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: action, style: destructive ? .destructive : .default) { _ in run() })
        (settingsNavigation?.topViewController ?? self).present(alert, animated: true)
    }

    /// Wi-Fi 实测快照必须绑定当前车辆/设备范围，不跨车型、连接方式或设备。
    private func niuWifiMeasuredDeviceScope() -> String? {
        let bound = NiuKqiCredentialVault.shared.boundPeerDigest()?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let imported = importedVehicle?.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundText = (bound?.isEmpty == false) ? bound! : ""
        let importedText = (imported?.isEmpty == false) ? imported! : "native"
        guard !boundText.isEmpty || importedText != "native" else { return nil }
        return "wifi|b:" + boundText + "|v:" + importedText
    }

    /// 蓝牙图片实测快照绑定当前车辆/所选仪表摘要，不跨车型或设备。
    private func niuBleMeasuredDeviceScope() -> String? {
        let bound = NiuKqiCredentialVault.shared.boundPeerDigest()?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preset = NiuBLEPreset.selected?.digest.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundText = (bound?.isEmpty == false) ? bound! : ""
        let presetText = (preset?.isEmpty == false) ? preset! : ""
        if !boundText.isEmpty { return "ble|b:" + boundText }
        guard !presetText.isEmpty else { return nil }
        return "ble|p:" + presetText
    }

    private func niuWifiSnapshotRows(settings: NiuVideoSettings, mode: NiuWifiLinkMode) -> [SettingsRow] {
        let modelKey = settings.model?.rawValue ?? settings.preset.rawValue
        let modeKey = String(mode.rawValue)
        let scope = niuWifiMeasuredDeviceScope()
        let saved = scope != nil && (try? NiuSnapshotCodec.loadWifi(model: modelKey, mode: modeKey,
                                                                   deviceScope: scope)) != nil
        return [
            .action(CWL("保存实测参数"), icon: ("square.and.arrow.down", .systemBlue), detail: { [unowned self] in
                if self.running { return CWL("运行中不可修改") }
                if self.niuWifiMeasuredDeviceScope() == nil { return CWL("需先绑定当前仪表或导入车辆") }
                return saved ? CWL("已保存 · 当前车型、连接方式与设备") : CWL("确认实车正常出图后保存")
            }) { [weak self] in self?.saveNiuWifiMeasuredSnapshot() },
            .action(CWL("恢复实测参数"), icon: ("square.and.arrow.up.on.square", .systemBlue), detail: { [unowned self] in
                if self.running { return CWL("运行中不可修改") }
                if self.niuWifiMeasuredDeviceScope() == nil { return CWL("需先绑定当前仪表或导入车辆") }
                return saved ? CWL("保留当前网络与车辆身份") : CWL("当前车型/设备无快照")
            }) { [weak self] in self?.restoreNiuWifiMeasuredSnapshot() },
            .action(CWL("清除实测参数"), icon: ("trash", .systemRed), destructive: true, detail: {
                saved ? CWL("删除当前设备的本机快照") : CWL("当前车型/设备无快照")
            }) { [weak self] in self?.clearNiuWifiMeasuredSnapshot() }
        ]
    }

    /// 运行诊断状态更新：结构字段变化立即刷新；仅时间/有效回包秒数变化时节流到 1 秒，
    /// 避免高频回包反复重建设置页。
    private func applyNiuRuntimeStatus(_ status: NiuOutputRuntimeStatus) {
        let previous = niuRuntimeStatus
        let structuralChange = previous?.tcpConnected != status.tcpConnected ||
            previous?.firstFrameWritten != status.firstFrameWritten ||
            previous?.recoveryAvailable != status.recoveryAvailable ||
            previous?.recoveryMessage != status.recoveryMessage ||
            previous?.recoveryLastFailure != status.recoveryLastFailure ||
            previous?.heartbeatSummary != status.heartbeatSummary
        let changed = previous != status
        niuRuntimeStatus = status
        guard changed,
              let page = settingsNavigation?.topViewController as? SettingsPageController,
              page.viewIfLoaded?.window != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if structuralChange || now - lastNiuRuntimeUIReloadAt >= 1.0 {
            lastNiuRuntimeUIReloadAt = now
            page.reload()
        }
    }

    private func niuRuntimeStatusRows() -> [SettingsRow] {
        let statusDetail: () -> String = { [weak self] in
            guard let self else { return CWL("投屏未运行") }
            guard self.running else { return CWL("投屏未运行；启动后显示 TCP、首帧、有效回包与心跳状态") }
            return self.niuRuntimeStatus?.summary(at: ProcessInfo.processInfo.systemUptime)
                ?? CWL("等待通道状态…")
        }
        return [
            .info(CWL("运行诊断"), statusDetail(), icon: ("waveform.path.ecg", .systemTeal))
        ]
    }

    private static func niuTransportSummary(_ settings: NiuVideoSettings) -> String {
        let start = settings.strictStart ? CWL("严格启动确认") : CWL("旧握手")
        let heartbeat: String
        if !settings.periodicHeartbeat {
            heartbeat = CWL("心跳 关（空闲兼容不生效；原读超时 {1}）", [settings.heartbeatTimeout.title])
        } else if settings.idleHeartbeatCompat {
            heartbeat = CWL("心跳 空闲兼容（写空闲>3秒 / 读空闲>10秒；不并行周期）")
        } else {
            heartbeat = CWL("心跳 {1} 秒 · 超时 {2}",
                            [String(settings.heartbeatInterval.rawValue), settings.heartbeatTimeout.title])
        }
        return "\(start) · \(heartbeat) · 回包日志 \(settings.responseLogging ? CWL("开") : CWL("关"))"
    }

    private func niuFXRecoveryRows(settings: NiuVideoSettings) -> [SettingsRow] {
        guard settings.model == .fxPro2025 else { return [] }
        let recoveryDetail: () -> String? = { [weak self] in
            guard let self, self.running else { return CWL("投屏未运行，无法执行") }
            guard let status = self.niuRuntimeStatus else {
                return CWL("先补关键帧带 SPS/PPS；仍黑屏再点有界深度重连")
            }
            return status.recoveryMessage
        }
        return [
            .action(CWL("黑屏恢复（FX Pro）"), icon: ("exclamationmark.triangle", .systemRed), detail: recoveryDetail) { [unowned self] in
                guard self.running else { self.log("小牛投屏：黑屏恢复未执行，投屏未运行"); return }
                switch self.receiver.recoverNiuBlackScreen() {
                case .softKeyframe:
                    self.log("小牛投屏：FX Pro 黑屏恢复 1/2，已请求补关键帧带 SPS/PPS（已写入不代表已显示）")
                case .deepReconnect:
                    self.log("小牛投屏：FX Pro 黑屏恢复 2/2，开始有界深度重连，不自动续传")
                case .rejected(let message):
                    self.log("小牛投屏：黑屏恢复未执行：\(message)")
                }
                self.reloadVisibleSettings()
            }
        ]
    }

    private func niuWifiSnapshot(from s: NiuVideoSettings) -> NiuWifiSnapshot {
        NiuWifiSnapshot(width: s.resolution.width, height: s.resolution.height,
                        frameRate: s.frameRate.rawValue, quality: s.quality.rawValue,
                        bitrateLimit: s.bitrateLimit.rawValue, sourceFrameRate: s.sourceFrameRate.rawValue,
                        fragmentedWrite: s.fragmentedWrite, fragmentDelayMs: s.fragmentDelayMs,
                        autoRefresh: s.autoRefresh.rawValue, refreshAfterMotion: s.refreshAfterMotion,
                        keyframeInterval: s.keyframeInterval.rawValue, spsLevel: s.spsLevel.rawValue,
                        format: s.format.rawValue, checksum: s.checksum.rawValue,
                        strictStart: s.strictStart, periodicHeartbeat: s.periodicHeartbeat,
                        heartbeatInterval: s.heartbeatInterval.rawValue,
                        heartbeatTimeout: s.heartbeatTimeout.rawValue,
                        responseLogging: s.responseLogging,
                        idleHeartbeatCompat: s.idleHeartbeatCompat)
    }

    private func applyNiuWifiSnapshot(_ snap: NiuWifiSnapshot, to current: NiuVideoSettings) -> NiuVideoSettings? {
        guard let frameRate = NiuFrameRate(rawValue: snap.frameRate),
              let quality = NiuQuality(rawValue: snap.quality),
              let bitrate = NiuBitrate(rawValue: snap.bitrateLimit),
              let source = NiuSourceFrameRate(rawValue: snap.sourceFrameRate),
              let refresh = NiuAutoRefresh(rawValue: snap.autoRefresh),
              let keyframe = NiuKeyframeInterval(rawValue: snap.keyframeInterval),
              let sps = NiuSPSLevel(rawValue: snap.spsLevel),
              let format = NiuFragmentFormat(rawValue: snap.format),
              let checksum = NiuFragmentChecksum(rawValue: snap.checksum),
              let interval = NiuHeartbeatInterval(rawValue: snap.heartbeatInterval),
              let timeout = NiuHeartbeatTimeout(rawValue: snap.heartbeatTimeout),
              NiuResolution.valid(width: snap.width, height: snap.height) else { return nil }
        var next = current // 保留当前 model 身份与连接方式/IP（IP 不在视频设置中）
        let restoredResolution = NiuResolution(width: snap.width, height: snap.height)
        let keepsHyperScope = current.preset == .nxtHyper260 && restoredResolution == .w260
        next.preset = keepsHyperScope ? .nxtHyper260 : .custom // 避免固定预设尺寸覆盖恢复后的尺寸
        next.resolution = restoredResolution
        next.aspectCompensation = NiuAspectCompensationStore.load(
            preset: next.preset, model: next.model, resolution: next.resolution)
        next.frameRate = frameRate
        next.quality = quality
        next.bitrateLimit = bitrate
        next.sourceFrameRate = source
        next.fragmentedWrite = snap.fragmentedWrite
        next.fragmentDelayMs = snap.fragmentDelayMs
        next.autoRefresh = refresh
        next.refreshAfterMotion = snap.refreshAfterMotion
        next.keyframeInterval = keyframe
        next.spsLevel = sps
        next.format = format
        next.checksum = checksum
        next.strictStart = snap.strictStart
        next.periodicHeartbeat = snap.periodicHeartbeat
        next.heartbeatInterval = interval
        next.heartbeatTimeout = timeout
        next.responseLogging = snap.responseLogging
        next.idleHeartbeatCompat = snap.idleHeartbeatCompat
        return next
    }

    private func saveNiuWifiMeasuredSnapshot() {
        guard !running else { log("小牛投屏：投屏运行中不可修改实测参数"); return }
        let settings = NiuVideoSettings.load()
        let mode = NiuWifiLinkSettings.load().mode
        let modelKey = settings.model?.rawValue ?? settings.preset.rawValue
        guard let scope = niuWifiMeasuredDeviceScope() else {
            log("小牛投屏：无法保存实测参数（未绑定当前仪表或导入车辆身份，避免跨设备覆盖）")
            return
        }
        confirmNiuSnapshot(title: CWL("保存实测参数"),
                           message: CWL("仅确认当前车型与当前设备已在实车正常出图后再保存本机实测参数快照。不包含 IP、SSID、密码或设备标识，也不会跨车型、连接方式或设备覆盖。"),
                           action: CWL("确认保存")) { [weak self] in
            guard let self, !self.running,
                  let scope = self.niuWifiMeasuredDeviceScope(),
                  let data = NiuSnapshotCodec.encodeWifi(self.niuWifiSnapshot(from: settings),
                                                         model: modelKey, mode: String(mode.rawValue),
                                                         deviceScope: scope) else { return }
            NiuSnapshotCodec.saveWifi(data, model: modelKey, mode: String(mode.rawValue),
                                      deviceScope: scope)
            self.log("小牛投屏：已保存当前车型、连接方式与设备的实测参数快照")
            self.reloadVisibleSettings()
        }
    }

    private func restoreNiuWifiMeasuredSnapshot() {
        guard !running else { log("小牛投屏：投屏运行中不可修改实测参数"); return }
        let settings = NiuVideoSettings.load()
        let mode = NiuWifiLinkSettings.load().mode
        let modelKey = settings.model?.rawValue ?? settings.preset.rawValue
        guard let scope = niuWifiMeasuredDeviceScope() else {
            log("小牛投屏：无法恢复实测参数（未绑定当前仪表或导入车辆身份）")
            return
        }
        guard let snap = try? NiuSnapshotCodec.loadWifi(model: modelKey, mode: String(mode.rawValue),
                                                        deviceScope: scope) else {
            log("小牛投屏：无法恢复实测参数（无快照、损坏、版本不符或不属于当前车型/连接方式/设备）")
            return
        }
        confirmNiuSnapshot(title: CWL("恢复实测参数"),
                           message: CWL("将用本机保存的实测参数替换当前发送参数，保留当前网络与车辆身份。"),
                           action: CWL("确认恢复")) { [weak self] in
            guard let self, !self.running, let next = self.applyNiuWifiSnapshot(snap, to: NiuVideoSettings.load()) else {
                self?.log("小牛投屏：实测参数恢复失败，数据超出边界")
                return
            }
            next.save()
            self.log("小牛投屏：已恢复当前车型、连接方式与设备的实测参数")
            self.reloadVisibleSettings()
        }
    }

    private func clearNiuWifiMeasuredSnapshot() {
        guard !running else { log("小牛投屏：投屏运行中不可修改实测参数"); return }
        let settings = NiuVideoSettings.load()
        let mode = NiuWifiLinkSettings.load().mode
        let modelKey = settings.model?.rawValue ?? settings.preset.rawValue
        guard let scope = niuWifiMeasuredDeviceScope() else {
            log("小牛投屏：未绑定当前设备，未清除其他设备的实测参数")
            return
        }
        confirmNiuSnapshot(title: CWL("清除实测参数"),
                           message: CWL("仅删除当前车型、连接方式与设备的本机快照，不影响当前设置与恢复默认。"),
                           action: CWL("确认清除"), destructive: true) { [weak self] in
            NiuSnapshotCodec.clearWifi(model: modelKey, mode: String(mode.rawValue), deviceScope: scope)
            self?.log("小牛投屏：已清除当前车型、连接方式与设备的实测参数快照")
            self?.reloadVisibleSettings()
        }
    }

    private func niuBleSnapshotRows(model: NiuPhotoModel) -> [SettingsRow] {
        let scope = niuBleMeasuredDeviceScope()
        let saved = scope != nil && (try? NiuSnapshotCodec.loadBle(model: model.rawValue,
                                                                  deviceScope: scope)) != nil
        return [
            .action(CWL("保存实测参数"), icon: ("square.and.arrow.down", .systemBlue), detail: { [unowned self] in
                if self.running { return CWL("运行中不可修改") }
                if self.niuBleMeasuredDeviceScope() == nil { return CWL("需先绑定当前仪表或选择蓝牙预设") }
                return saved ? CWL("已保存 · 当前车型与设备") : CWL("确认实车正常出图后保存")
            }) { [weak self] in self?.saveNiuBleMeasuredSnapshot(model) },
            .action(CWL("恢复实测参数"), icon: ("square.and.arrow.up.on.square", .systemBlue), detail: { [unowned self] in
                if self.running { return CWL("运行中不可修改") }
                if self.niuBleMeasuredDeviceScope() == nil { return CWL("需先绑定当前仪表或选择蓝牙预设") }
                return saved ? CWL("仅替换图片与自适应参数") : CWL("当前车型/设备无快照")
            }) { [weak self] in self?.restoreNiuBleMeasuredSnapshot(model) },
            .action(CWL("清除实测参数"), icon: ("trash", .systemRed), destructive: true, detail: {
                saved ? CWL("删除当前设备的本机快照") : CWL("当前车型/设备无快照")
            }) { [weak self] in self?.clearNiuBleMeasuredSnapshot(model) }
        ]
    }

    private func niuBleSnapshot(model: NiuPhotoModel) -> NiuBleSnapshot {
        let defaults = UserDefaults.standard
        let prefix = "niu.photo." + model.rawValue + "."
        var fields: [String: Int] = [:]
        for field in NiuPhotoField.allCases { fields[field.rawValue] = field.read(for: model, defaults: defaults) }
        let adaptive = (defaults.object(forKey: prefix + "adaptive") as? Bool) ?? false
        let adaptiveTransfer = (defaults.object(forKey: prefix + "adaptiveTransfer") as? Bool) ?? false
        let autoReconnect = (defaults.object(forKey: prefix + "autoReconnect") as? Bool) ?? false
        let skipSame = !((defaults.object(forKey: prefix + "repeat") as? Bool) ?? (model == .play))
        return NiuBleSnapshot(fields: fields, adaptive: adaptive, adaptiveTransfer: adaptiveTransfer,
                              autoReconnect: autoReconnect, skipSame: skipSame)
    }

    private func saveNiuBleMeasuredSnapshot(_ model: NiuPhotoModel) {
        guard !running else { log("小牛投屏：投屏运行中不可修改实测参数"); return }
        guard let scope = niuBleMeasuredDeviceScope() else {
            log("小牛投屏：无法保存蓝牙实测参数（未绑定当前仪表或选择蓝牙预设，避免跨设备覆盖）")
            return
        }
        confirmNiuSnapshot(title: CWL("保存实测参数"),
                           message: CWL("仅确认当前车型与当前设备已在实车正常出图后再保存本机蓝牙图片发送与自适应参数快照。不包含设备标识或凭据，也不会跨车型或设备覆盖。"),
                           action: CWL("确认保存")) { [weak self] in
            guard let self, !self.running,
                  let scope = self.niuBleMeasuredDeviceScope(),
                  let data = NiuSnapshotCodec.encodeBle(self.niuBleSnapshot(model: model),
                                                        model: model.rawValue,
                                                        deviceScope: scope) else { return }
            NiuSnapshotCodec.saveBle(data, model: model.rawValue, deviceScope: scope)
            self.log("小牛投屏：已保存当前车型与设备的蓝牙实测参数快照")
            self.reloadVisibleSettings()
        }
    }

    private func restoreNiuBleMeasuredSnapshot(_ model: NiuPhotoModel) {
        guard !running else { log("小牛投屏：投屏运行中不可修改实测参数"); return }
        guard let scope = niuBleMeasuredDeviceScope() else {
            log("小牛投屏：无法恢复蓝牙实测参数（未绑定当前仪表或选择蓝牙预设）")
            return
        }
        guard let snap = try? NiuSnapshotCodec.loadBle(model: model.rawValue, deviceScope: scope) else {
            log("小牛投屏：无法恢复蓝牙实测参数（无快照、损坏、版本不符或不属于当前车型/设备）")
            return
        }
        confirmNiuSnapshot(title: CWL("恢复实测参数"),
                           message: CWL("将用本机保存的实测值替换当前车型的蓝牙图片发送与自适应参数，保留当前连接与设备。"),
                           action: CWL("确认恢复")) { [weak self] in
            guard let self, !self.running else { return }
            let defaults = UserDefaults.standard
            let prefix = "niu.photo." + model.rawValue + "."
            // 先完整校验键集合、字段存在与范围，全部通过后再写入，避免只写一半。
            let expectedKeys = Set(NiuPhotoField.allCases.map(\.rawValue))
            guard Set(snap.fields.keys) == expectedKeys else {
                self.log("小牛投屏：蓝牙实测参数恢复失败，快照字段不完整或含未知字段")
                return
            }
            var validated: [(String, Int)] = []
            for field in NiuPhotoField.allCases {
                guard let value = snap.fields[field.rawValue], field.spec.range.contains(value) else {
                    self.log("小牛投屏：蓝牙实测参数恢复失败，数据超出边界或缺少字段")
                    return
                }
                validated.append((field.rawValue, value))
            }
            for (name, value) in validated {
                defaults.set(value, forKey: "niu.photo." + model.rawValue + "." + name)
            }
            defaults.set(snap.adaptive, forKey: prefix + "adaptive")
            defaults.set(snap.adaptiveTransfer, forKey: prefix + "adaptiveTransfer")
            defaults.set(snap.autoReconnect, forKey: prefix + "autoReconnect")
            defaults.set(!snap.skipSame, forKey: prefix + "repeat")
            self.log("小牛投屏：已恢复当前车型与设备的蓝牙实测参数")
            self.reloadVisibleSettings()
        }
    }

    private func clearNiuBleMeasuredSnapshot(_ model: NiuPhotoModel) {
        guard !running else { log("小牛投屏：投屏运行中不可修改实测参数"); return }
        guard let scope = niuBleMeasuredDeviceScope() else {
            log("小牛投屏：未绑定当前蓝牙设备，未清除其他设备的实测参数")
            return
        }
        confirmNiuSnapshot(title: CWL("清除实测参数"),
                           message: CWL("仅删除当前车型与设备的本机蓝牙实测参数快照，不影响当前设置与恢复默认。"),
                           action: CWL("确认清除"), destructive: true) { [weak self] in
            NiuSnapshotCodec.clearBle(model: model.rawValue, deviceScope: scope)
            self?.log("小牛投屏：已清除当前车型与设备的蓝牙实测参数快照")
            self?.reloadVisibleSettings()
        }
    }

    private let headUnitOutput = ChoiceMenu(items: HeadUnitOutput.menuOrder.map(\.title), wrapsTitle: true)
    private enum HeadUnitOutput: Int {
        // Persisted in headUnitOutputV2. Append new modes after existing values.
        case browser, carLife, airPlay, tailing, ninebot, zeeho, ninebotSeven, ninebot43, zeehoSEPlus, zeehoAE2, cfmoto5, cfmoto62, cfmoto700MT, cfmoto800MT, cfmoto675SRR, benelliTRK, vogeDS800X, zontes368E, zontes368G, zontes703RR, qjSRT550, kove625X, moriniXCape1200, kove450Rally, kove800X, shouqu, zeehoAE4i, koveInstrument, zxmoto25, zxmoto26, ns150la, sundiroNS125LA, ns150gx25, zongshenRT150E, zeehoAE5i
        case kove650, qjSaisai450, qjSaisai600RS, cfmoto500SR, vogeSR150C, kove800XEasyConn, kove800XTravel24, kove450R, kove450RR, kove450RRHighPerf
        case kove450RRManIsland2 = 45
        case kove800XHard = 46
        case shouqu5 = 47, shouqu62 = 48
        case shouqu5JPEG = 49
        // 极核 AE6 系列（Pro/Max/Ultra）：仪表上报 2048×968，参数沿用 AE4i Pro+ 档。
        case zxmoto820r = 50
        case zeehoAE6 = 51
        case wuyangNWG150 = 52
        case ufr150vvl = 53
        case tailingSeven = 54
        case benelli552X2024 = 55, benelli552X2024Test2 = 56, benelli552X2025 = 57, benelli552X2026 = 58
        case zeehoAE3 = 59
        case zontes150D = 60
        case cfmoto800MTX = 61
        case voge250RR = 62
        /// 小牛 NX 风速 Pro 5 寸：TCP 11119 推流。
        case niu = 63, niuBLE = 203
        case cfmoto450MT = 64, cfmoto450NK = 65, cfmoto675NK = 66, cfmoto800NKAdvanced = 67
        case nwt150Pro2025 = 68
        case storr500 = 69, vogeDS625X = 70
        case wuyangNWF150 = 71
        case carLinkDirect = 201
        case declaredProtocol = 202
        // Display order is independent of the persisted raw values above.
        static let menuOrder: [Self] = [.browser, .carLife, .carLinkDirect, .airPlay, .niu, .niuBLE, .ninebot43, .ninebot, .ninebotSeven, .tailing, .tailingSeven, .zeeho, .zeehoAE5i, .zeehoSEPlus, .zeehoAE2, .zeehoAE4i, .zeehoAE6, .zeehoAE3, .cfmoto5, .cfmoto62, .cfmoto700MT, .cfmoto800MT, .cfmoto800MTX, .cfmoto450MT, .cfmoto450NK, .cfmoto675NK, .cfmoto800NKAdvanced, .cfmoto675SRR, .shouqu, .shouqu5, .shouqu5JPEG, .shouqu62, .ns150la, .sundiroNS125LA, .ns150gx25, .wuyangNWG150, .nwt150Pro2025, .wuyangNWF150, .storr500, .zongshenRT150E, .ufr150vvl, .zxmoto820r, .zxmoto25, .zxmoto26, .benelli552X2024, .benelli552X2024Test2, .benelli552X2025, .benelli552X2026, .benelliTRK, .vogeDS625X, .vogeDS800X, .zontes150D, .zontes368E, .zontes368G, .zontes703RR, .qjSRT550, .kove625X, .moriniXCape1200, .kove450Rally, .kove800X, .kove650, .qjSaisai450, .qjSaisai600RS, .cfmoto500SR, .vogeSR150C, .voge250RR, .kove800XEasyConn, .kove800XTravel24, .kove450R, .kove450RR, .kove450RRHighPerf, .kove450RRManIsland2, .kove800XHard]
        var menuIndex: Int { Self.menuOrder.firstIndex(of: self)! }
        var isZXMoto: Bool { self == .zxmoto25 || self == .zxmoto26 }
        var zxmotoPresetAddress: String? {
            switch self {
            case .zxmoto25: return "192.168.13.1"
            case .zxmoto26: return "192.168.21.1"
            default: return nil
            }
        }
        var title: String {
            switch self {
            case .browser: return CWL("浏览器")
            case .carLife: return "CarLife"
            case .carLinkDirect: return CWL("CarLink（实验）")
            case .airPlay: return "AirPlay"
            case .ninebot43: return CWL("九号 4.3 寸")
            case .ninebot: return CWL("九号 5 寸")
            case .ninebotSeven: return CWL("九号 7 寸")
            case .niu: return CWL("小牛 Wi-Fi 投屏")
            case .niuBLE: return CWL("小牛蓝牙投屏（实验）")
            case .tailing: return CWL("台铃 4.3 寸")
            case .declaredProtocol: return CWL("协议预设仪表")
            case .tailingSeven: return CWL("台铃 7 寸") + CWL("（实验）")
            case .zxmoto25: return CWL("张雪 500RR（25）") + CWL("（实验）")
            case .zxmoto26: return CWL("张雪 500RR（26）") + CWL("（实验）")
            case .zeehoAE4i: return CWL("极核 AE4i Pro+ 6.2 寸")
            case .zeehoAE6: return CWL("极核 AE6 Pro 6.2 寸")
            case .zeehoAE5i: return "极核 AE5i/AE5i Pro 6.2 寸"
            case .zeehoAE3: return CWL("极核 AE3 / AE3i 5 寸") + CWL("（实验）")
            case .zeeho: return CWL("极核 AE4 MAX2+ 6.2 寸")
            case .zeehoSEPlus: return CWL("极核 SE+ 5/5.5 寸")
            case .qjSaisai450: return CWL("钱江 赛 450 / 骁 650") + CWL("（实验）")
            case .zeehoAE2: return CWL("极核 AE2 Pro 5 寸")
            case .cfmoto5: return CWL("春风 5 寸")
            case .cfmoto62: return CWL("春风 6.2 寸")
            case .zxmoto820r: return CWL("张雪 820R")
            default: return motorcycleProfile?.menuTitle ?? ""
            }
        }
        var ninebotMode: NinebotOutput.Mode? {
            switch self {
            case .ninebot: .fiveInch
            case .ninebotSeven: .sevenInch
            case .ninebot43: .fourThreeInch
            default: nil
            }
        }
        var zeehoProfile: TailingDisplayProfile? {
            switch self {
            case .zeeho: return .zeeho62
            case .zeehoAE4i: return .zeehoAE4i
            case .zeehoAE6: return .zeehoAE4i
            case .zeehoAE3: return .zeehoAE3
            case .zeehoAE5i: return .zeehoAE5i
            case .zeehoAE2: return .zeehoAE2
            case .zeehoSEPlus, .qjSaisai450: return .zeehoSEPlus
            default: return nil
            }
        }
        var motorcycleProfile: MotorcycleProfile? {
            switch self {
            case .cfmoto700MT: return .cfmoto700MT
            case .cfmoto800MT: return .cfmoto800MT
            case .cfmoto800MTX: return .cfmoto800MTX
            case .wuyangNWF150: return .wuyangNWF150
            case .storr500: return .storr500
            case .vogeDS625X: return .vogeDS625X
            case .cfmoto450MT: return .cfmoto450MT
            case .cfmoto450NK: return .cfmoto450NK
            case .cfmoto675NK: return .cfmoto675NK
            case .cfmoto800NKAdvanced: return .cfmoto800NKAdvanced
            case .cfmoto675SRR: return .cfmoto675SRR
            case .benelli552X2024: return .benelli552X2024
            case .benelli552X2024Test2: return .benelli552X2024Test2
            case .benelli552X2025: return .benelli552X2025
            case .benelli552X2026: return .benelli552X2026
            case .benelliTRK: return .benelliTRK
            case .vogeDS800X: return .vogeDS800X
            case .zontes150D: return .zontes150D
            case .voge250RR: return .voge250RR
            case .zontes368E: return .zontes368E
            case .zontes368G: return .zontes368G
            case .zontes703RR: return .zontes703RR
            case .qjSRT550: return .qjSRT550
            case .kove625X: return .kove625X
            case .moriniXCape1200: return .moriniXCape1200
            case .kove450Rally: return .kove450Rally
            case .kove800X: return .kove800X
            case .koveInstrument: return .koveInstrument
            case .kove450RRManIsland2: return .kove450RRManIsland2
            case .shouqu: return .shouqu
            case .shouqu5: return .shouqu5
            case .shouqu5JPEG: return .shouqu5JPEG
            case .shouqu62: return .shouqu62
            case .ns150la: return .ns150la
            case .sundiroNS125LA: return .sundiroNS125LA
            case .ns150gx25: return .ns150gx25
            case .wuyangNWG150: return .wuyangNWG150
            case .nwt150Pro2025: return .nwt150Pro2025
            case .zongshenRT150E: return .zongshenRT150E
            case .kove650: return .kove650
            case .qjSaisai600RS: return .qjSaisai600RS
            case .cfmoto500SR: return .cfmoto500SR
            case .vogeSR150C: return .vogeSR150C
            case .kove800XEasyConn: return .kove800XEasyConn
            case .kove800XHard: return .kove800XHard
            case .kove800XTravel24: return .kove800XTravel24
            case .kove450R: return .kove450R
            case .kove450RR: return .kove450RR
            case .kove450RRHighPerf: return .kove450RRHighPerf
            case .ufr150vvl: return .ufr150vvl
            default: return nil
            }
        }
        var cfmoto: Bool { self == .cfmoto5 || self == .cfmoto62 }
        var eylink: Bool { self == .zxmoto820r }
        var isTailing: Bool { self == .tailing || self == .tailingSeven || self == .declaredProtocol }
        var usesInstrumentWiFi: Bool { motorcycleProfile != nil || cfmoto || eylink || isTailing || isZXMoto || zeehoProfile != nil || ninebotMode != nil || self == .niu }
    }
    private var airPlayStreamID: UUID?
    private var airPlayStreamURL: URL?
    private var airPlayPlayer: AVPlayer?
    private var airPlayRouteObservation: NSKeyValueObservation?
    private var airPlayItemObservation: NSKeyValueObservation?
    private var airPlayHealthTimer: Timer?
    private var airPlayLastVideoAt: TimeInterval?
    private var airPlayWaitingSince: TimeInterval?
    private var airPlaySourceWasStale = false
    private var airPlayTimeObservation: NSKeyValueObservation?
    #if DEBUG
    private var airPlayDiagnostic = ""
    #endif
    private static let lastAirPlayDeviceKey = "lastAirPlayDeviceName"
    private var airPlayReady = false
    private let airPlayStatus = StatusLabel()
    private func updateAirPlayStatus(_ message: String) {
        airPlayStatus.text = message
        airPlayCardStatus.text = message
        airPlayRoutePicker.isUserInteractionEnabled = airPlayReady
        airPlayRoutePicker.alpha = airPlayReady ? 1 : 0.45
        if airPlayReady {
            airPlayRoutePicker.accessibilityTraits.remove(.notEnabled)
        } else {
            airPlayRoutePicker.accessibilityTraits.insert(.notEnabled)
        }
    }
    private let vehiclePresetStore = VehiclePresetStore()
    private let automaticVehiclePresetUpdate = UISwitch()
    private var vehiclePresetUpdateTask: Task<Void, Never>?
    private static let vehiclePresetAutoUpdateKey = "vehiclePresetAutomaticUpdate"
    private static let vehiclePresetCheckDatesKey = "vehiclePresetCheckDates"
    private var vehiclePresets: [VehiclePresetStore.Entry] = []
    private var vehiclePresetPicker: UIDocumentPickerViewController?
    private var identityPicker: UIDocumentPickerViewController?
    private var importedVehicle: VehiclePreset? {
        let index = headUnitOutput.selectedSegmentIndex - HeadUnitOutput.menuOrder.count
        return vehiclePresets.indices.contains(index) ? vehiclePresets[index].preset : nil
    }

    private var outputMode: HeadUnitOutput {
        if let importedVehicle {
            switch importedVehicle.engine {
            case .ninebotFiveV1: return .ninebot
            case .ninebotSevenV1: return .ninebotSeven
            case .declaredJPEGV1: return .declaredProtocol
            }
        }
        let index = headUnitOutput.selectedSegmentIndex
        return HeadUnitOutput.menuOrder.indices.contains(index) ? HeadUnitOutput.menuOrder[index] : .browser
    }
    /// 仪表自己出画面时，本机预览只是额外负担：离开 App 后暂停解码，也不再开画中画。
    private var pausesLocalPreviewWhenInactive: Bool { outputMode == .zeehoSEPlus || outputMode == .zeehoAE4i || outputMode == .zeehoAE5i || outputMode == .zeehoAE6 || outputMode == .zeehoAE3 }
    /// NS125LA 实车上，关闭音频能力时 iPhone 没有请求视频流。
    private var audioRequiredForInstrument: Bool { outputMode == .sundiroNS125LA || outputMode == .zongshenRT150E || outputMode == .ufr150vvl || outputMode.motorcycleProfile?.pxcProfile.pxcVariant == .easyConnLegacy }
    private let carLinkHeadUnitAddressField = UITextField()
    private weak var carLinkPairingAlert: UIAlertController?
    private var manualCarLinkAddress: String {
        (carLinkHeadUnitAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var carLinkAddress: String {
        let manual = manualCarLinkAddress
        if !manual.isEmpty { return manual }
        let path = wifiPathMonitor.currentPath
        guard path.status == .satisfied, path.usesInterfaceType(.wifi) else { return "" }
        for endpoint in path.gateways {
            if case .hostPort(host: .ipv4(let address), port: _) = endpoint {
                let candidate = String(describing: address)
                if ReceiverConfiguration.validCarLinkAddress(candidate) { return candidate }
            }
        }
        return ""
    }
    private let carLinkStatus = StatusLabel()
    private func updateCarLinkStatus(_ message: String) {
        carLinkStatus.text = message
        carLinkCardStatus.text = message
    }
    private let carLifeAddressField = UITextField()
    private let carLifeStatus = StatusLabel()
    private func updateCarLifeStatus(_ message: String) {
        carLifeStatus.text = message
        carLifeCardStatus.text = message
    }
    struct DisplayPlan: Equatable {
        var width: Int; var height: Int; var fps: Int; var codec: VideoCodec; var iconWidthMM: Int
    }
    /// Local frames were dropped in the background; the display needs a new keyframe on return.
    private var skippedLocalVideo = false
    /// The session survives backgrounding through PiP or the silent keep-alive audio.
    private var canRunInBackground: Bool { keepAlive.isRunning || pictureInPicture.canKeepSessionInBackground }
    private let fullscreenButton = UIButton(type: .system)
    private let videoActions = UIStackView()
    private let passwordStatus = StatusLabel()
    private var videoHeight: NSLayoutConstraint!
    private var fullscreenContainer: UIView?
    private var fullscreenConstraints: [NSLayoutConstraint] = []
    private var sessionHasVehicleButton = false
    private weak var fullscreenExitButton: UIButton?
    private var fullscreenFadeTimer: Timer?
    override var prefersStatusBarHidden: Bool { fullscreenContainer != nil }
    override var prefersHomeIndicatorAutoHidden: Bool { fullscreenContainer != nil }
    private var displayedVideo = false
    private var identity: AccessoryIdentity?
    private var running = false
    private var checkingForUpdates = false
    private var updateCheckTask: Task<Void, Never>?
    private var updateTimer: Timer?
    private var ae6MemoryTimer: Timer?
    private var ae6Pressure = AE6CachePressure()
    private weak var updateSheet: UIViewController?
    private var updateSheetAutomatic = false
    private static let projectURL = URL(string: "https://github.com/LuoJuly/Carwithin_NIU")!
    private static let releasesURL = projectURL.appendingPathComponent("releases")
    private static let authorURL = URL(string: "https://github.com/LuoJuly")!
    private var lines: [String] = []
    private let logClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
    private var launchedTransportTest = false
    enum ProjectionCommand { case start, stop, widget }
    private var widgetSession = false
    private var widgetPiPOnExit = false
    private var widgetPreviewExpiry: DispatchWorkItem?

    private var pendingProjectionCommand: ProjectionCommand?
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private var projectionActivity: (any Sendable)?
    private var projectionActivityTask: Task<Void, Never>?
    private var projectionLastPhase: String?
    private var projectionLastBattery: [String] = []
    private var projectionLastShowsBattery = false
    private var projectionLastBatteryAt: Date?
    private var projectionBatteryWork: DispatchWorkItem?
    #endif
    private var latestProjectionReading: ANTBMSReading?
    private var projectionPhase: String?
    private let handlebarBluetooth = HandlebarBluetoothControl()
    private let projectionActivityEnabledKey = "projectionActivityEnabled"
    private let projectionActivityDefaultEnabled = false
    private let projectionBatteryOutputKey = "projectionActivityBMSOutput"
    private let projectionBatteryFields: [ANTBMSCardConfiguration.Field] = [.charge, .voltage, .power]

    private var projectsBatteryToActivity: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: projectionBatteryOutputKey) as? Bool
            ?? projectionBatteryFields.contains { defaults.bool(forKey: "projectionActivityBMS." + $0.rawValue) }
    }

    func handleProjectionURL(_ url: URL) {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if url.absoluteString == ProjectionPreviewStore.launchURL.absoluteString {
            handleProjectionCommand(.widget)
            return
        }
        #endif
        guard url.scheme?.lowercased() == "carwithin",
              url.path.isEmpty, url.query == nil, url.fragment == nil,
              url.user == nil, url.password == nil, url.port == nil else { return }
        switch url.host?.lowercased() {
        case "start": handleProjectionCommand(.start)
        case "stop": handleProjectionCommand(.stop)
        default: break
        }
    }

    func handleProjectionCommand(_ command: ProjectionCommand) {
        pendingProjectionCommand = command
        runPendingProjectionCommand()
    }

    private func runPendingProjectionCommand() {
        guard isViewLoaded, view.window != nil,
              view.window?.windowScene?.activationState == .foregroundActive,
              let command = pendingProjectionCommand else { return }
        pendingProjectionCommand = nil
        switch command {
        case .widget, .start:
            if command == .widget {
                widgetSession = true
                widgetPiPOnExit = true
                if presentedViewController != nil { dismiss(animated: false) }
                if running {
                    restoreWidgetProjection()
                    return
                }
            }
            guard !running, !waitingForNetwork else { return }
            if command != .widget, presentedViewController != nil { dismiss(animated: false) }
            instrumentAutoStartSuppressed = nil
            modeControl.selectedSegmentIndex = 1
            modeChanged()
            toggleReceiver()
            if !running, !waitingForNetwork {
                endWidgetSession()
                endProjectionActivity()
            }
        case .stop:
            pendingRestartReason = nil
            stop()
        }
    }

    private func restoreWidgetProjection() {
        guard widgetSession, running, displayedVideo else { return }
        if pictureInPicture.isActive || pictureInPicture.isStarting {
            pictureInPicture.stop { [weak self] in
                guard let self, self.widgetSession, self.running, self.displayedVideo else { return }
                self.showFullscreen()
                self.updatePictureInPicturePolicy()
            }
        } else {
            showFullscreen()
            updatePictureInPicturePolicy()
        }
    }

    // Take one downscaled still when leaving a widget-launched session. No
    // continuous capture, network access, or work on the video callback.
    private func saveWidgetPreview() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard #available(iOS 17.4, *), widgetSession, running, displayedVideo,
              ProjectionPreviewStore.available,
              let buffer = videoSurface.pictureInPictureLayer.sampleBufferRenderer.displayedPixelBuffer()
        else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        let size = image.extent.size
        guard size.width > 0, size.height > 0 else { return }
        let scale = min(1, 720 / max(size.width, size.height))
        let thumbnail = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let frame = CIContext().createCGImage(thumbnail, from: thumbnail.extent.integral),
              let jpeg = UIImage(cgImage: frame).jpegData(compressionQuality: 0.78),
              ProjectionPreviewStore.save(jpeg) else { return }
        WidgetCenter.shared.reloadTimelines(ofKind: ProjectionPreviewStore.kind)
        widgetPreviewExpiry?.cancel()
        let cleanup = DispatchWorkItem { [weak self] in self?.clearWidgetPreview() }
        widgetPreviewExpiry = cleanup
        DispatchQueue.main.asyncAfter(deadline: .now() + ProjectionPreviewStore.lifetime, execute: cleanup)
        #endif
    }

    private func clearWidgetPreview() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        widgetPreviewExpiry?.cancel()
        widgetPreviewExpiry = nil
        guard ProjectionPreviewStore.available else { return }
        ProjectionPreviewStore.clear()
        WidgetCenter.shared.reloadTimelines(ofKind: ProjectionPreviewStore.kind)
        #endif
    }

    private func endWidgetSession() {
        guard widgetSession else { return }
        widgetSession = false
        widgetPiPOnExit = false
        clearWidgetPreview()
    }

    private func updateProjectionActivity(_ phase: String, force: Bool = false) {
        projectionPhase = phase
        refreshProjectionActivity(force: force)
    }

    private func refreshProjectionActivity(force: Bool = false) {
        guard UserDefaults.standard.object(forKey: projectionActivityEnabledKey) as? Bool ?? projectionActivityDefaultEnabled else { return }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard #available(iOS 16.2, *) else { return }
        let showsBattery = projectsBatteryToActivity && antBMS.isReadingEnabled
        guard let phase = projectionPhase ?? (showsBattery ? "battery" : nil),
              let newPhase = ProjectionActivity.Phase(rawValue: phase) else {
            if projectionLastPhase != nil { endProjectionActivity(clearPhase: false) }
            return
        }
        if let previous = projectionLastPhase, (previous == "battery") != (phase == "battery") {
            endProjectionActivity(clearPhase: false)
        }
        let selected = projectionBatteryFields.filter { UserDefaults.standard.bool(forKey: "projectionActivityBMS." + $0.rawValue) }
        let fields = selected.isEmpty ? [ANTBMSCardConfiguration.Field.charge] : selected
        let battery = fields.compactMap { field -> String? in
            guard showsBattery, let reading = latestProjectionReading,
                  reading.available.contains(field.rawValue) else { return nil }
            return field.text(reading)
        }
        let now = Date()
        if !force, projectionLastPhase == phase, !battery.isEmpty, let last = projectionLastBatteryAt,
           now.timeIntervalSince(last) < 5 {
            if projectionBatteryWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.projectionBatteryWork = nil
                    self.refreshProjectionActivity()
                }
                projectionBatteryWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 5 - now.timeIntervalSince(last), execute: work)
            }
            return
        }
        if !force, projectionLastPhase == phase, battery.isEmpty, projectionLastBattery.isEmpty,
           projectionLastShowsBattery == showsBattery { return }
        projectionBatteryWork?.cancel()
        projectionBatteryWork = nil
        projectionLastBattery = battery
        projectionLastShowsBattery = showsBattery
        projectionLastBatteryAt = battery.isEmpty ? nil : now
        let state = ProjectionActivity.ContentState(phase: newPhase, battery: battery, showsBattery: showsBattery)
        let content = ActivityContent(state: state, staleDate: battery.isEmpty ? nil : now.addingTimeInterval(15))
        if let activity = projectionActivity as? Activity<ProjectionActivity> {
            projectionLastPhase = phase
            projectionActivityTask?.cancel()
            projectionActivityTask = Task {
                guard !Task.isCancelled else { return }
                await activity.update(content)
            }
        } else if UIApplication.shared.applicationState == .active, ActivityAuthorizationInfo().areActivitiesEnabled {
            let attributes = ProjectionActivity(output: headUnitOutput.selectedTitle, startedAt: .now)
            do {
                projectionActivity = try Activity.request(attributes: attributes, content: content)
                projectionLastPhase = phase
            } catch {
                log("CarWithin Live Activity: " + error.localizedDescription)
                projectionLastPhase = phase
            }
        }
        #endif
    }

    private func endProjectionActivity(clearPhase: Bool = true) {
        if clearPhase { projectionPhase = nil }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        projectionLastPhase = nil
        projectionLastBattery = []
        projectionLastShowsBattery = false
        projectionLastBatteryAt = nil
        projectionBatteryWork?.cancel()
        projectionBatteryWork = nil
        projectionActivityTask?.cancel()
        projectionActivityTask = nil
        if #available(iOS 16.2, *), let activity = projectionActivity as? Activity<ProjectionActivity> {
            projectionActivity = nil
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
        #endif
        if clearPhase { refreshProjectionActivity() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !running { modeChanged() }
        runPendingProjectionCommand()
        requestInitialWiFiPermission()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.checkForUpdates(manual: false)
            self?.checkForVehiclePresetUpdates()
        }
        #if DEBUG
        if !launchedTransportTest, ProcessInfo.processInfo.arguments.contains("--test-same-device-transport") {
            launchedTransportTest = true
            revealSettings()
            testSameDeviceTransport()
        } else if !launchedTransportTest, ProcessInfo.processInfo.arguments.contains("--test-local-transport") {
            launchedTransportTest = true
            modeControl.selectedSegmentIndex = 1; modeChanged(); toggleReceiver()
        } else if !launchedTransportTest, let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--open-settings") {
            // Screenshots: --open-settings [display|screens|wifi|presets|vehicle|sound|output|web|log|lab|about|usage]
            launchedTransportTest = true
            revealSettings()
            let arguments = ProcessInfo.processInfo.arguments
            let pages: [String: () -> UIViewController] = [
                "display": displayPage, "screens": screensPage, "wifi": wifiPage, "presets": presetsPage,
                "vehicle": vehiclePage, "sound": soundPage, "output": headUnitPage,
                "tailing": { [unowned self] in self.headUnitOutput.selectedSegmentIndex = HeadUnitOutput.tailing.menuIndex; self.refreshVideoOutputSummary(); return self.headUnitPage() },
                "web": headUnitPage, "log": logPage, "debug": debugModePage, "lab": diagnosticsPage, "about": aboutPage,
                "usage": usagePage, "updates": aboutPage, "https": httpsSettingsPage,
                "thanks": { ContributionsViewController() }, "support": { DeveloperSupportViewController(openAlipayOnEntry: false) }, "support-auto": { DeveloperSupportViewController() },
                "support-info": { SupportInformationViewController() }]
            if arguments.indices.contains(index + 1), let make = pages[arguments[index + 1]] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.settingsNavigation?.pushViewController(make(), animated: false)
                    if arguments[index + 1] == "updates" { self?.checkForUpdates() }
                }
            } else if arguments.indices.contains(index + 1), arguments[index + 1] == "history" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.showVersionHistory()
                }
            }
        }
        #endif
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "CarWithin"
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "gearshape.fill"), style: .plain, target: self, action: #selector(toggleSettings))
        navigationItem.rightBarButtonItem?.accessibilityLabel = CWL("设置")
        locationManager.delegate = self
        heading.font = .systemFont(ofSize: 32, weight: .bold)
        heading.numberOfLines = 0

        explanation.font = .preferredFont(forTextStyle: .body); explanation.textColor = .secondaryLabel; explanation.numberOfLines = 0
        [heading, explanation, statusLabel, connectionHelp, networkSummary].forEach { $0.adjustsFontForContentSizeCategory = true; $0.lineBreakMode = .byWordWrapping }
        statusLabel.font = .preferredFont(forTextStyle: .headline); statusLabel.numberOfLines = 0
        statusLabel.textColor = .systemBlue
        let savedName = UserDefaults.standard.string(forKey: "receiverName")
        // Earlier default names follow the rename; a name the user typed is kept.
        let legacyDefaults: Set<String> = ["TDS Car Kit", "CarPlays"]
        nameField.text = savedName.map { legacyDefaults.contains($0) ? "CarWithin" : $0 } ?? "CarWithin"
        ipField.text = ReceiverConfiguration.localIPv4Addresses().first
        let selectedPreset = WiFiPresetStore.selected()
        ssidField.text = selectedPreset?.ssid ?? UserDefaults.standard.string(forKey: "wifiSSID")
        ssidField.addTarget(self, action: #selector(networkNameChanged), for: .editingChanged)
        ssidField.addTarget(self, action: #selector(loadWiFiPassword), for: .editingDidEnd)
        UserDefaults.standard.removeObject(forKey: "hotspotModeEnabled")
        channelField.text = String(Int(selectedPreset?.channel ?? UInt8(UserDefaults.standard.object(forKey: "wifiChannel") as? Int ?? 36)))
        openNetworkSwitch.isOn = selectedPreset?.isOpen ?? false
        channelField.keyboardType = .numberPad
        channelField.placeholder = CWL("默认 36，一般无需修改")
        bluetoothSetupSwitch.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        modeControl.selectedSegmentIndex = UIDevice.current.userInterfaceIdiom == .phone ? 1 : 0
        modeControl.isHidden = UIDevice.current.userInterfaceIdiom == .phone
        modeControl.setEnabled(UIDevice.current.userInterfaceIdiom == .phone, forSegmentAt: 1)
        modeControl.setEnabled(UIDevice.current.userInterfaceIdiom == .phone, forSegmentAt: 2)
        modeControl.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        connectionHelp.font = .preferredFont(forTextStyle: .body)
        connectionHelp.textColor = .secondaryLabel; connectionHelp.numberOfLines = 0
        receiverPicker.configuration = .bordered(); receiverPicker.showsMenuAsPrimaryAction = true
        let heroIcon = UIImageView(image: UIImage(systemName: "car.side.fill"))
        heroIcon.tintColor = .systemBlue
        heroIcon.contentMode = .scaleAspectFit
        heroIcon.widthAnchor.constraint(equalToConstant: 48).isActive = true
        heroIcon.heightAnchor.constraint(equalToConstant: 48).isActive = true
        let titleStack = UIStackView(arrangedSubviews: [heroIcon, heading])
        titleStack.axis = .horizontal; titleStack.alignment = .center; titleStack.spacing = 14
        let statusIcon = UIImageView(image: UIImage(systemName: "circle.fill"))
        statusIcon.tintColor = .systemBlue
        statusIcon.contentMode = .scaleAspectFit
        statusIcon.widthAnchor.constraint(equalToConstant: 9).isActive = true
        statusIcon.heightAnchor.constraint(equalToConstant: 9).isActive = true
        let statusRow = UIStackView(arrangedSubviews: [statusIcon, statusLabel])
        statusRow.axis = .horizontal; statusRow.alignment = .center; statusRow.spacing = 8
        statusRow.isLayoutMarginsRelativeArrangement = true
        statusRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
        statusRow.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.1)
        statusRow.layer.cornerRadius = 12; statusRow.layer.cornerCurve = .continuous
        startupHint.font = .preferredFont(forTextStyle: .footnote)
        startupHint.textColor = .secondaryLabel
        startupHint.numberOfLines = 0
        startupHint.adjustsFontForContentSizeCategory = true
        startupHint.isHidden = true
        let heroStack = UIStackView(arrangedSubviews: [titleStack, explanation, statusRow, startupHint, connectionHelp, receiverPicker, networkSummary])
        heroStack.axis = .vertical; heroStack.spacing = 14
        heroStack.isLayoutMarginsRelativeArrangement = true
        heroStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 22, leading: 20, bottom: 22, trailing: 20)
        heroStack.backgroundColor = .secondarySystemGroupedBackground
        heroStack.layer.cornerRadius = 24; heroStack.layer.cornerCurve = .continuous
        let stack = UIStackView(arrangedSubviews: [heroStack])
        configureSettingsControls()
        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in self.applyAppearance() }
        }
        applyAppearance()
        refreshVideoOutputSummary()

        startButton.configuration = .filled(); startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
        startButton.addTarget(self, action: #selector(toggleReceiver), for: .touchUpInside)
        startButton.configuration?.cornerStyle = .large
        startButton.configuration?.image = UIImage(systemName: "play.fill")
        startButton.configuration?.imagePadding = 8
        startButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 18, leading: 24, bottom: 18, trailing: 24)
        blePresetButton.contentHorizontalAlignment = .leading
        blePresetButton.titleLabel?.numberOfLines = 0
        blePresetButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        blePresetButton.titleLabel?.adjustsFontForContentSizeCategory = true
        blePresetButton.addAction(UIAction { [weak self] _ in self?.openNiuBluetooth(.presets) }, for: .touchUpInside)
        heroStack.addArrangedSubview(blePresetButton)
        heroStack.addArrangedSubview(startButton)

        let browserIcon = UIImageView(image: UIImage(systemName: "globe"))
        browserIcon.tintColor = .systemGreen; browserIcon.contentMode = .scaleAspectFit
        browserIcon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        let browserTitle = UILabel(); browserTitle.text = CWL("局域网浏览器访问")
        browserTitle.font = .preferredFont(forTextStyle: .headline); browserTitle.adjustsFontForContentSizeCategory = true
        let browserHeader = UIStackView(arrangedSubviews: [browserIcon, browserTitle])
        browserHeader.spacing = 8; browserHeader.alignment = .center
        browserURLLabel.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
        browserURLLabel.adjustsFontSizeToFitWidth = true; browserURLLabel.minimumScaleFactor = 0.65
        browserURLLabel.textColor = .label
        browserViewersLabel.font = .preferredFont(forTextStyle: .footnote); browserViewersLabel.textColor = .secondaryLabel
        browserViewersLabel.numberOfLines = 0
        browserCopyButton.configuration = .tinted()
        browserCopyButton.configuration?.image = UIImage(systemName: "doc.on.doc")
        browserCopyButton.configuration?.imagePadding = 6
        browserCopyButton.setTitle(CWL("复制"), for: .normal)
        browserCopyButton.addTarget(self, action: #selector(copyVideoURL), for: .touchUpInside)
        browserCopyButton.setContentHuggingPriority(.required, for: .horizontal)
        browserCopyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let urlRow = UIStackView(arrangedSubviews: [browserURLLabel, browserCopyButton])
        urlRow.spacing = 10; urlRow.alignment = .center
        secureBrowserURLLabel.font = browserURLLabel.font
        secureBrowserURLLabel.adjustsFontSizeToFitWidth = true; secureBrowserURLLabel.minimumScaleFactor = 0.65
        secureBrowserCopyButton.configuration = .tinted()
        secureBrowserCopyButton.configuration?.image = UIImage(systemName: "doc.on.doc")
        secureBrowserCopyButton.configuration?.imagePadding = 6
        secureBrowserCopyButton.setTitle(CWL("复制"), for: .normal)
        secureBrowserCopyButton.addTarget(self, action: #selector(copySecureVideoURL), for: .touchUpInside)
        secureBrowserCopyButton.setContentHuggingPriority(.required, for: .horizontal)
        secureBrowserCopyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        secureBrowserRow.addArrangedSubview(secureBrowserURLLabel)
        secureBrowserRow.addArrangedSubview(secureBrowserCopyButton)
        secureBrowserRow.spacing = 10; secureBrowserRow.alignment = .center
        var disclosure = UIButton.Configuration.plain()
        disclosure.title = CWL("HTTPS（低延迟）")
        disclosure.imagePlacement = .trailing
        disclosure.imagePadding = 6
        disclosure.contentInsets = .zero
        secureBrowserDisclosure.configuration = disclosure
        secureBrowserDisclosure.contentHorizontalAlignment = .leading
        secureBrowserDisclosure.addTarget(self, action: #selector(toggleHTTPSAddress), for: .touchUpInside)
        func caption(_ text: String) -> UILabel {
            let label = UILabel(); label.text = text
            label.font = .preferredFont(forTextStyle: .caption1); label.textColor = .secondaryLabel
            return label
        }
        browserCard.addArrangedSubview(browserHeader)
        browserCard.addArrangedSubview(caption(CWL("兼容模式（HTTP）")))
        browserCard.addArrangedSubview(urlRow)
        browserCard.addArrangedSubview(secureBrowserDisclosure)
        browserCard.addArrangedSubview(secureBrowserRow)
        browserCard.addArrangedSubview(browserViewersLabel)
        configureOutputCard(browserCard)
        stack.addArrangedSubview(browserCard)
        configureConnectionCard(carLifeCard, title: CWL("CarLife 连接"), symbol: "car.rear.fill", color: .systemGreen,
            instructions: CWL("让车机和 iPhone 连同一个 Wi-Fi。打开车机上的 CarLife，再启动本机 CarPlay。"),
            status: carLifeCardStatus)
        let carLifeSettings = UIButton(type: .system)
        carLifeSettings.configuration = .tinted()
        carLifeSettings.configuration?.title = CWL("连接设置")
        carLifeSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        carLifeCard.addArrangedSubview(carLifeSettings)
        stack.addArrangedSubview(carLifeCard)
        configureConnectionCard(carLinkCard, title: "CarLink", symbol: "car.rear.fill", color: .systemIndigo,
            instructions: CWL("加入车机可访问的 Wi-Fi，打开车机上的 ICCOA CarLink，再启动 CarPlay。"), status: carLinkCardStatus)
        let carLinkSettings = UIButton(type: .system)
        carLinkSettings.configuration = .tinted()
        carLinkSettings.configuration?.title = CWL("连接设置")
        carLinkSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        carLinkCard.addArrangedSubview(carLinkSettings)
        stack.addArrangedSubview(carLinkCard)

        configureConnectionCard(zeehoCard, title: "极核仪表连接", symbol: "scooter", color: .systemBlue,
            instructions: CWL("先在 CarWithin 点“启动本机 CarPlay”。若仪表没出画，保持 CarWithin 运行，再去极核 APP 打开仪表投屏导航。仪表出画后立刻切回或划掉极核 APP。"), status: zeehoCardStatus)
        let zeehoSettings = UIButton(type: .system)
        zeehoSettings.configuration = .tinted()
        zeehoSettings.configuration?.title = CWL("连接设置")
        zeehoSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        zeehoCard.addArrangedSubview(zeehoSettings)
        stack.addArrangedSubview(zeehoCard)

        configureConnectionCard(cfmotoCard, title: "春风仪表连接", symbol: "scooter", color: .systemBlue,
            instructions: "让 iPhone 加入春风仪表 Wi-Fi，打开仪表投屏后启动 CarPlay。春风使用独立 PXC 会话（TCP 10920/10921/10922 + 10930 通知），由仪表回连后再逐帧拉画面。", status: cfmotoCardStatus)
        let cfmotoSettings = UIButton(type: .system)
        cfmotoSettings.configuration = .tinted()
        cfmotoSettings.configuration?.title = CWL("连接设置")
        cfmotoSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        cfmotoCard.addArrangedSubview(cfmotoSettings)
        stack.addArrangedSubview(cfmotoCard)
        motorcycleCardInstructions = configureConnectionCard(motorcycleCard, title: CWL("摩托车仪表连接"), symbol: "scooter", color: .systemTeal,
            instructions: CWL("加入仪表 Wi-Fi 后启动 CarPlay。车型说明和连接参数可在输出设置中查看。"), status: motorcycleCardStatus)
        let motorcycleSettings = UIButton(type: .system)
        motorcycleSettings.configuration = .tinted(); motorcycleSettings.configuration?.title = CWL("连接设置")
        motorcycleSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        motorcycleCard.addArrangedSubview(motorcycleSettings)
        vogeTestPatternButton.configuration = .tinted()
        vogeTestPatternButton.configuration?.title = CWL("发送测试图案")
        vogeTestPatternButton.isHidden = true
        vogeTestPatternButton.addTarget(self, action: #selector(toggleVogeTestPattern), for: .touchUpInside)
        motorcycleCard.addArrangedSubview(vogeTestPatternButton)
        stack.addArrangedSubview(motorcycleCard)

        configureConnectionCard(eylinkCard, title: "ZXMOTO 仪表连接", symbol: "scooter", color: .systemBlue,
            instructions: "让 iPhone 加入 ZXMOTO 仪表 Wi-Fi（热点名一般是 iteAP 或 ZXMOTO-…），在仪表上打开投屏导航，再启动 CarPlay。820R 走 EYLink：镜像走 TCP 11111（BSD socket 直连，失败会打印 errno），控制 TCP 11113。", status: eylinkCardStatus)
        let eylinkSettings = UIButton(type: .system)
        eylinkSettings.configuration = .tinted()
        eylinkSettings.configuration?.title = CWL("连接设置")
        eylinkSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        eylinkCard.addArrangedSubview(eylinkSettings)
        stack.addArrangedSubview(eylinkCard)

        ninebotCardInstructions = configureConnectionCard(ninebotCard, title: CWL("九号仪表连接"), symbol: "scooter", color: .systemBlue,
            instructions: ninebotInstructions, status: ninebotCardStatus)
        ninebotVehicleStatus.font = .preferredFont(forTextStyle: .footnote)
        ninebotVehicleStatus.adjustsFontForContentSizeCategory = true
        ninebotVehicleStatus.textColor = .secondaryLabel
        ninebotVehicleStatus.numberOfLines = 0
        ninebotCard.addArrangedSubview(ninebotVehicleStatus)
        let ninebotSettings = UIButton(type: .system)
        ninebotSettings.configuration = .tinted()
        ninebotSettings.configuration?.title = CWL("连接设置")
        ninebotSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        ninebotCard.addArrangedSubview(ninebotSettings)
        ninebotVehicleButton.configuration = .tinted()
        ninebotVehicleButton.configuration?.title = CWL("车辆配对")
        ninebotVehicleButton.addAction(UIAction { [weak self] _ in self?.revealSettings(vehicle: true) }, for: .touchUpInside)
        ninebotCard.addArrangedSubview(ninebotVehicleButton)
        ninebotQuickRePairButton.configuration = .tinted()
        ninebotQuickRePairButton.configuration?.title = CWL("一键重新配对（按 P 键）")
        ninebotQuickRePairButton.addAction(UIAction { [weak self] _ in
            guard let self, self.supportsNinebotVehicle, !self.running, !self.waitingForNetwork,
                  let connection = self.ninebotVehicle else { return }
            if connection.isPairing { connection.cancelPairing() }
            else { connection.rePairSelectedVehicle() }
        }, for: .touchUpInside)
        ninebotCard.addArrangedSubview(ninebotQuickRePairButton)
        ninebotVehicleButton.isHidden = true
        ninebotQuickRePairButton.isHidden = true
        ninebotVehicleStatus.isHidden = true
        stack.addArrangedSubview(ninebotCard)
        tailingCardHelp = configureConnectionCard(tailingCard, title: CWL("台铃 4.3 寸连接"), symbol: "scooter", color: .systemOrange,
            instructions: CWL("iPhone 加入仪表的 Wi-Fi，打开仪表投屏，再启动本机 CarPlay。画面在仪表上显示，操作在 iPhone 上完成。"),
            status: tailingCardStatus, cardTitle: tailingCardTitle)
        let tailingSettings = UIButton(type: .system)
        tailingSettings.configuration = .tinted()
        tailingSettings.configuration?.title = CWL("连接设置")
        tailingSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        tailingCard.addArrangedSubview(tailingSettings)
        stack.addArrangedSubview(tailingCard)

        configureConnectionCard(niuCard, title: CWL("小牛 Wi-Fi 投屏"), symbol: "niu_nxt_hyper", color: .label,
            instructions: CWL("iPhone 加入仪表热点（如 NIU Link+）或与仪表同一局域网，再启动本机 CarPlay。仪表 IP 填仪表地址；留空则尝试当前网关。此输出只推送画面、不转发触控，请在 iPhone 上操作；NX 风速 Pro 5 寸 800×480 是已验证尺寸。"),
            status: niuCardStatus)
        let niuSettings = UIButton(type: .system)
        niuSettings.configuration = .tinted()
        niuSettings.configuration?.title = CWL("连接设置")
        niuSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        niuCard.addArrangedSubview(niuSettings)
        let niuRefresh = UIButton(type: .system)
        niuRefresh.configuration = .tinted()
        niuRefresh.configuration?.title = CWL("刷新画面")
        niuRefresh.addAction(UIAction { [weak self] _ in
            guard let self, self.running else { return }
            self.receiver.refreshNiuVideo()
            self.log("小牛投屏：手动刷新仪表画面")
        }, for: .touchUpInside)
        niuCard.addArrangedSubview(niuRefresh)
        stack.addArrangedSubview(niuCard)

        configureConnectionCard(niuBLECard, title: HeadUnitOutput.niuBLE.title, symbol: "niu_nxt_hyper", color: .label,
            instructions: CWL("停车后连接仪表，开启通知并授权。刷新发送一张当前画面。没有 Wi-Fi 时尝试个人热点地址或本机回环（实验）。"),
            status: niuBLECardStatus)
        let connectBLE = UIButton(type: .system)
        connectBLE.configuration = .tinted()
        connectBLE.configuration?.title = CWL("连接仪表")
        connectBLE.addAction(UIAction { [weak self] _ in
            if let controller = self?.projectionBluetooth {
                controller.view.isHidden.toggle()
            } else {
                self?.openNiuBluetooth(.projectionExperiment)
            }
        }, for: .touchUpInside)
        bleRefreshButton.configuration = .tinted()
        bleRefreshButton.configuration?.title = CWL("刷新画面")
        bleRefreshButton.addAction(UIAction { [weak self] _ in
            self?.projectionBluetooth?.refreshOutput()
        }, for: .touchUpInside)
        let bleSettings = UIButton(type: .system)
        bleSettings.configuration = .tinted()
        bleSettings.configuration?.title = CWL("连接设置")
        bleSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        let actions = UIStackView(arrangedSubviews: [bleSettings, connectBLE])
        actions.distribution = .fillEqually
        actions.spacing = 10
        for button in [bleSettings, connectBLE, bleRefreshButton] {
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        }
        niuBLECard.addArrangedSubview(actions)
        niuBLECard.addArrangedSubview(bleRefreshButton)
        bleStatsLabel.font = .preferredFont(forTextStyle: .caption1)
        bleStatsLabel.textColor = .secondaryLabel
        bleStatsLabel.numberOfLines = 0
        bleStatsLabel.text = bleTransferStatsText(nil)
        niuBLECard.addArrangedSubview(bleStatsLabel)
        blePreviewCaption.font = .preferredFont(forTextStyle: .footnote)
        blePreviewCaption.textColor = .secondaryLabel
        blePreviewCaption.numberOfLines = 0
        bleOutputPreview.contentMode = .scaleAspectFit
        bleOutputPreview.backgroundColor = .black
        bleOutputPreview.layer.cornerRadius = 10
        bleOutputPreview.clipsToBounds = true
        bleOutputPreview.accessibilityLabel = CWL("最近获仪表回执的蓝牙图片")
        niuBLECard.addArrangedSubview(blePreviewCaption)
        niuBLECard.addArrangedSubview(bleOutputPreview)
        showBLEOutput(nil)
        stack.addArrangedSubview(niuBLECard)
        configureIndependentPanel()
        independentPanel.isHidden = true
        stack.addArrangedSubview(independentPanel)

        configureConnectionCard(airPlayCard, title: CWL("AirPlay 连接"), symbol: "airplayvideo", color: .systemBlue,
            instructions: CWL("接收设备与 iPhone 连同一 Wi-Fi。启动 CarPlay 后，可在这里选择设备。"),
            status: airPlayCardStatus)
        let routeTitle = UILabel()
        routeTitle.text = CWL("选择 AirPlay 设备")
        routeTitle.font = .preferredFont(forTextStyle: .body)
        routeTitle.adjustsFontForContentSizeCategory = true
        routeTitle.numberOfLines = 0
        airPlayRoutePicker.prioritizesVideoDevices = true
        airPlayRoutePicker.tintColor = .systemBlue
        airPlayRoutePicker.activeTintColor = .systemGreen
        airPlayRoutePicker.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.1)
        airPlayRoutePicker.layer.cornerRadius = 14
        airPlayRoutePicker.accessibilityLabel = routeTitle.text
        routeTitle.isAccessibilityElement = false
        NSLayoutConstraint.activate([
            airPlayRoutePicker.widthAnchor.constraint(equalToConstant: 44),
            airPlayRoutePicker.heightAnchor.constraint(equalToConstant: 44)
        ])
        let routeRow = UIStackView(arrangedSubviews: [routeTitle, airPlayRoutePicker])
        routeRow.alignment = .center
        routeRow.spacing = 8
        airPlayCard.addArrangedSubview(routeRow)
        airPlayRetryButton.configuration = .tinted()
        airPlayRetryButton.configuration?.title = CWL("重试 AirPlay")
        airPlayRetryButton.addAction(UIAction { [weak self] _ in self?.retryAirPlayTransport() }, for: .touchUpInside)
        airPlayRetryButton.isHidden = true
        airPlayCard.addArrangedSubview(airPlayRetryButton)
        stack.addArrangedSubview(airPlayCard)

        inlineVideoContainer.isHidden = true
        inlineVideoContainer.clipsToBounds = true
        inlineVideoContainer.layer.cornerRadius = 20
        inlineVideoContainer.layer.cornerCurve = .continuous
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        restoreInlineVideoSurface()
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                                    multiplier: displayAspectHeight)
        videoHeight.priority = .defaultLow
        videoHeight.isActive = true
        stack.addArrangedSubview(inlineVideoContainer)
        videoActions.addArrangedSubview(fullscreenButton)
        videoActions.addArrangedSubview(pictureInPictureButton)
        videoActions.axis = .horizontal; videoActions.distribution = .fillEqually; videoActions.spacing = 10
        fullscreenButton.configuration = .borderedProminent()
        fullscreenButton.setTitle(CWL("全屏显示"), for: .normal)
        fullscreenButton.setImage(UIImage(systemName: "arrow.up.left.and.arrow.down.right"), for: .normal)
        fullscreenButton.addTarget(self, action: #selector(showFullscreen), for: .touchUpInside)
        pictureInPictureButton.configuration = .bordered()
        pictureInPictureButton.setTitle(CWL("画中画"), for: .normal)
        pictureInPictureButton.setImage(UIImage(systemName: "pip.enter"), for: .normal)
        pictureInPictureButton.addTarget(self, action: #selector(startPictureInPicture), for: .touchUpInside)
        videoActions.isHidden = true
        fullscreenButton.isHidden = false; pictureInPictureButton.isHidden = false
        videoActions.tag = 8801
        stack.addArrangedSubview(videoActions)
        hondaMirrorButton.configuration = .bordered()
        hondaMirrorButton.setTitle(CWL("恢复仪表投屏页"), for: .normal)
        hondaMirrorButton.addTarget(self, action: #selector(restoreHondaMirror), for: .touchUpInside)
        hondaMirrorButton.isHidden = true
        stack.addArrangedSubview(hondaMirrorButton)
        Self.barControls.forEach { controlBar.addArrangedSubview(makeControlButton($0)) }
        controlBar.axis = .horizontal; controlBar.distribution = .fillEqually; controlBar.spacing = 8
        controlBar.isHidden = true
        stack.addArrangedSubview(controlBar)
        logView.isEditable = false; logView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        logView.backgroundColor = .secondarySystemBackground; logView.layer.cornerRadius = 12
        logView.heightAnchor.constraint(equalToConstant: 220).isActive = true
        transportProbeButton.addTarget(self, action: #selector(testSameDeviceTransport), for: .touchUpInside)
        stack.axis = .vertical; stack.spacing = 16; stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .interactive
        scroll.panGestureRecognizer.require(toFail: videoSurface.touchOwnershipGestureRecognizer)
        view.addSubview(scroll); scroll.addSubview(stack)
        let preferredWidth = stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -48)
        preferredWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.centerXAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerXAnchor),
            preferredWidth, stack.widthAnchor.constraint(lessThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -48),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 720)
        ])
        receiver.onLog = { [weak self] in self?.log($0) }; bluetooth.onLog = { [weak self] in self?.log($0) }
        receiver.onStartupMilestone = { [weak self] in self?.sameDevice.noteStartupMilestone($0) }
        receiver.onControlVerified = { [weak self] in self?.sameDevice.didVerifyControl() }
        receiver.onFirstBrowserVideo = { [weak self] in
            guard let self, self.running, self.outputMode == .browser, self.browserBackgroundRecovery != .ready else { return }
            self.browserBackgroundRecovery = .ready
            self.log(CWL("浏览器回连后已恢复 CarPlay 视频源"))
        }
        receiver.onFirstInstrumentVideo = { [weak self] in
            guard let self, self.running, let instrument = self.instrumentSourceRecovery else { return }
            self.instrumentSourceRecovery = nil
            self.instrumentRecoveryDeferred = false
            if instrument == .ninebot {
                self.log(CWL("九号回连后已恢复 CarPlay 视频源"))
            } else {
                self.log("\(instrument.name)回连后已恢复 CarPlay 视频源")
            }
        }
        receiver.onStaleInstrumentSource = { [weak self] instrument in
            guard let self, self.running, self.instrumentSourceRecovery == nil else { return }
            switch instrument {
            case .ninebot:
                guard self.outputMode.ninebotMode != nil else { return }
            case .zeeho62:
                guard self.outputMode == .zeeho else { return }
            case .cfmoto:
                guard self.outputMode.cfmoto || self.outputMode == .cfmoto800MTX else { return }
            }
            let reason = instrument == .ninebot
                ? CWL("九号仪表已回连，正在恢复 CarPlay 视频源")
                : "\(instrument.name)仪表已回连，正在恢复 CarPlay 视频源"
            if UIApplication.shared.applicationState == .active || self.keepAlive.isRunning {
                self.instrumentSourceRecovery = instrument
                self.restartCarPlay(reason: reason, preservingBackgroundAudio: self.keepAlive.isRunning, recoveringInstrument: instrument)
            } else if instrument == .ninebot {
                self.requestRestart(reason: reason)
            } else {
                self.instrumentSourceRecovery = instrument
                self.instrumentRecoveryDeferred = true
                self.log("\(instrument.name)回连后等待 App 回到前台恢复画面")
            }
        }
        receiver.onVideo = { [weak self] data, codec in
            guard let self, self.running else { return }
            if self.outputMode == .airPlay { self.airPlayLastVideoAt = ProcessInfo.processInfo.systemUptime }
            // Nothing local is visible in the background without PiP: save the decoding work.
            // The browser output is fed before this callback and keeps running.
            if (self.pausesLocalPreviewWhenInactive && UIApplication.shared.applicationState != .active)
                || (UIApplication.shared.applicationState == .background && !self.pictureInPicture.canKeepSessionInBackground) {
                self.skippedLocalVideo = true; return
            }
            do {
                try self.videoSurface.enqueue(accessUnit: data, codec: codec)
                if !self.displayedVideo {
                    self.inlineVideoContainer.isHidden = false
                    self.displayedVideo = true; self.statusLabel.text = CWL("正在显示 CarPlay")
                    self.clearStartupHint()
                    self.networkStartupTask?.cancel()
                    self.networkStartupTask = nil
                    self.videoActions.isHidden = false; self.controlBar.isHidden = false
                    self.hondaMirrorButton.isHidden = self.outputMode != .sundiroNS125LA
                    self.pictureInPictureButton.isHidden = self.pausesLocalPreviewWhenInactive
                    self.log(CWL("视频已送入本机显示层"))
                self.refreshNiuBLECard()
                    if self.widgetSession || UIDevice.current.userInterfaceIdiom == .pad { self.showFullscreen() }
                    self.updatePictureInPicturePolicy()
                }
                self.pictureInPicture.sourceMayBeReady()
            } catch {
                self.statusLabel.text = CWL("视频显示异常")
                self.log(CWL("视频显示失败：{1}", [String(describing: error.localizedDescription)]))
            }
        }
        handlebarBluetooth.onLog = { [weak self] message in self?.log(message) }
        handlebarBluetooth.onControl = { [weak self] control in
            guard let self, self.running, self.outputMode != .zeehoAE6 else { return }
            self.log(CWL("蓝牙车把按键") + " → " + control.title)
            if control == .siri { self.handlebarBluetooth.siriRequested() }
            self.receiver.press(control)
        }
        antBMS.liveActivityRows = { [weak self] in self?.projectionActivitySettingsRow() ?? [] }
        antBMS.onLiveReading = { [weak self] reading in
            guard let self else { return }
            self.latestProjectionReading = reading
            self.refreshProjectionActivity()
        }
        antBMS.onLog = { [weak self] in self?.log($0) }
        antBMS.onImage = { [weak self] image, configuration in
            self?.receiver.setBMSOverlay(image, configuration: configuration)
        }
        antBMS.attach(to: videoSurface)
        videoSurface.onLog = { [weak self] in self?.log($0) }
        videoSurface.onKeyframeNeeded = { [weak self] reason in
            guard let self else { return }
            if self.pausesLocalPreviewWhenInactive, UIApplication.shared.applicationState != .active { return }
            // In the background without PiP nothing is drawn locally; asking for keyframes then
            // would only bloat the browser stream with repeated IDRs.
            guard UIApplication.shared.applicationState != .background || self.pictureInPicture.canKeepSessionInBackground else { return }
            self.receiver.requestKeyFrame(reason: reason)
        }
        videoSurface.onTouches = { [weak self] points in
            self?.receiver.touches(source: "local", points)
            self?.refreshFullscreenExitButton()
        }
        receiver.onZeehoState = { [weak self] message in
            guard let self, self.running, self.outputMode.zeehoProfile != nil else { return }
            self.updateZeehoStatus(message)
        }
        receiver.onMotorcycleState = { [weak self] message in
            guard let self, self.running, self.outputMode.motorcycleProfile != nil else { return }
            self.updateMotorcycleStatus(message)
        }
        receiver.onCfmotoState = { [weak self] message in
            guard let self, self.running, self.outputMode.cfmoto else { return }
            self.updateCfmotoStatus(message)
        }
        receiver.onEylinkState = { [weak self] message in
            guard let self, self.running, self.outputMode.eylink else { return }
            self.updateEylinkStatus(message)
        }
        receiver.onNinebotState = { [weak self] message in
            guard let self, self.running, self.outputMode.ninebotMode != nil else { return }
            self.updateNinebotStatus(message)
        }
        receiver.onTailingState = { [weak self] message in
            guard let self, self.running, self.outputMode.isTailing else { return }
            self.updateTailingStatus(message)
        }
        receiver.onNiuState = { [weak self] message in
            guard let self, self.running, self.outputMode == .niu else { return }
            self.updateNiuStatus(message)
        }
        receiver.onNiuRuntimeStatus = { [weak self] status in
            guard let self, self.running, self.outputMode == .niu else { return }
            self.applyNiuRuntimeStatus(status)
        }
        receiver.onZxMotoState = { [weak self] message in
            guard let self, self.running, self.outputMode.isZXMoto else { return }
            self.updateZxMotoStatus(message)
        }
        receiver.onCarLinkState = { [weak self] message in
            guard let self, self.running, self.outputMode == .carLinkDirect else { return }
            self.updateCarLinkStatus(message)
        }
        receiver.onCarLinkPairing = { [weak self] request, id in self?.presentCarLinkPairing(request, id: id) }
        receiver.onCarLinkPairingEnded = { [weak self] in self?.carLinkPairingAlert?.dismiss(animated: true) }
        receiver.onCarLifeState = { [weak self] message in
            guard let self, self.running, self.outputMode == .carLife else { return }
            self.updateCarLifeStatus(message)
        }
        receiver.onBrowserDisplay = { [weak self] display, viewerID in self?.browserReportedDisplay(display, viewerID: viewerID) }
        receiver.onStaleBrowserSource = { [weak self] in
            guard let self, self.running, self.outputMode == .browser else { return }
            let reason = CWL("浏览器已重连，CarPlay 视频源停止更新")
            if UIApplication.shared.applicationState == .background,
               self.keepAlive.isRunning, self.browserAddress != nil, self.browserBackgroundRecovery == .ready {
                self.browserBackgroundRecovery = .awaitingVideo
                self.restartCarPlay(reason: reason, preservingBackgroundAudio: true)
            } else {
                self.requestRestart(reason: reason)
            }
        }
        receiver.onBrowserStruggling = { [weak self] peer, reason in self?.browserStruggling(peer: peer, reason: reason) }
        receiver.onCarUIRequested = { [weak self] in
            guard let self else { return }
            self.log(CWL("在 CarPlay 中点按了 CarWithin 车辆按钮"))
            self.hideFullscreen(); self.revealSettings()
        }
        receiver.onAirPlayReady = { [weak self] id in
            guard let self, self.airPlayStreamID == id else { return }
            self.airPlayReady = true
            self.startAirPlayTransport()
        }
        receiver.onVideoOutputState = { [weak self] message in
            self?.portStatus.text = message
            self?.browserViewersLabel.text = message
            if let self, self.outputMode == .airPlay, self.running, !self.airPlayReady { self.updateAirPlayStatus(message) }
        }
        pictureInPicture.onLog = { [weak self] in self?.log($0) }
        pictureInPicture.onFailure = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                if !self.keepAlive.isRunning { self.stop() }
            } else {
                self.statusLabel.text = CWL("画中画未开启，可点「画中画」重试")
            }
        }
        pictureInPicture.onStopped = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                if !self.keepAlive.isRunning { self.stop() }
            } else {
                self.resumeLocalVideo()
            }
        }
        keepAlive.onLog = { [weak self] in self?.log($0) }
        pictureInPicture.onRestore = { [weak self] in
            self?.hideFullscreen()
        }
        receiver.onFailure = { [weak self] in self?.stop() }
        receiver.onInstrumentRecoveryExpired = { [weak self] instrument in
            guard let self, self.running,
                  (instrument == .cfmoto && self.outputMode.cfmoto) ||
                  (instrument == .zeeho62 && self.outputMode == .zeeho) else { return }
            self.stop(allowInstrumentAutoRestart: true)
        }
        bluetooth.onFailure = { [weak self] message in
            self?.stop()
            self?.statusLabel.text = message
        }
        bluetooth.onAdvertising = { [weak self] in
            guard let self, self.running else { return }
            self.statusLabel.text = CWL("蓝牙广播已开启，正在等待 iPhone")
        }
        controlBrowser.onLog = { [weak self] in self?.log($0) }
        receiverBrowser.onLog = { [weak self] in self?.log($0) }
        receiverBrowser.onTargets = { [weak self] targets in
            guard let self, !self.running, self.modeControl.selectedSegmentIndex == 2 else { return }
            if let selected = self.remoteTarget, !targets.contains(selected) { self.remoteTarget = nil }
            self.receiverPicker.isEnabled = !targets.isEmpty
            self.receiverPicker.setTitle(self.remoteTarget.map { "\($0.name) · \($0.address)" }
                ?? (targets.isEmpty ? CWL("正在搜索 iPad 接收端…") : CWL("选择 iPad 接收端")), for: .normal)
            self.receiverPicker.menu = UIMenu(children: targets.map { target in
                UIAction(title: target.name, subtitle: "\(target.address):\(target.port)") { [weak self] _ in
                    self?.remoteTarget = target
                    self?.receiverPicker.setTitle("\(target.name) · \(target.address)", for: .normal)
                }
            })
        }
        sameDevice.onStage = { [weak self] message in
            guard let self, self.running, !self.displayedVideo else { return }
            self.log("CarPlay 连接阶段：\(message)")
            if self.modeControl.selectedSegmentIndex == 2 {
                self.statusLabel.text = CWL("正在连接 iPad…")
            } else {
                self.statusLabel.text = CWL("正在连接 CarPlay…")
                self.scheduleStartupHint()
            }
        }
        sameDevice.onLog = { [weak self] in self?.log($0) }
        sameDevice.onFinished = { [weak self] message in
            self?.stop()
            self?.statusLabel.text = message
        }
        #if DEBUG
        // Clears screens recorded by automated tests with a simulated browser.
        if ProcessInfo.processInfo.arguments.contains("--reset-car-screens") {
            CarScreenStore.screens().forEach { CarScreenStore.remove($0.key) }
            refreshScreenMenu()
        }
        #endif
        wifiPathMonitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.refreshNetworkAddresses() }
        }
        wifiPathMonitor.start(queue: DispatchQueue(label: "CarWithin.wifiPath"))
        loadIdentity()
        loadWiFiPassword()
        modeChanged()
        #if targetEnvironment(macCatalyst)
        log(CWL("正在 Mac Catalyst 上运行原生 UIKit 接收端"))
        #elseif targetEnvironment(simulator)
        log(CWL("模拟器无法验证蓝牙和 CoreAccessories 真机能力"))
        #else
        log(CWL("正在 iPhone/iPad 真机上运行"))
        #endif
        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foregrounded), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(airPlayAudioRouteChanged),
            name: AVAudioSession.routeChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(niuOutputDiagnosticEvent(_:)),
            name: NiuOutput.diagnosticNotification, object: nil)
        updateTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.logInstrumentFootprint()
            self?.checkForUpdates(manual: false)
            self?.checkForVehiclePresetUpdates()
        }
    }
    deinit {
        independentCoordinator.stop(reason: nil)
        ae6MemoryTimer?.invalidate()
        updateTimer?.invalidate()
        instrumentAutoStartTimer?.invalidate()
        bleStatsTimer?.invalidate()
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
    }

    /// Presets are listed on their own settings page; refresh it if it is open.
    private func refreshWiFiPresetMenu() { reloadVisibleSettings() }
    private func applyWiFiPreset(_ preset: WiFiPreset) {
        WiFiPresetStore.select(preset.ssid)
        ssidField.text = preset.ssid
        channelField.text = String(preset.channel)
        openNetworkSwitch.isOn = preset.isOpen
        passwordField.text = ""
        passwordLoadedForSSID = nil
        loadWiFiPassword()
        refreshWiFiPresetMenu(); refreshNetworkSummary()
    }
    private func saveCurrentWiFiPreset() -> Bool {
        let ssid = ssidField.text ?? ""
        let channelText = channelField.text ?? ""
        let channel = channelText.isEmpty ? UInt8(36) : UInt8(channelText)
        guard ssid != niuExampleSSID, !ssid.isEmpty, ssid.utf8.count <= 32, let channel, (1...196).contains(channel) else {
            passwordStatus.text = CWL("请输入有效的 Wi-Fi 名称和 1–196 的兼容信道。"); return false
        }
        let password = openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        guard openNetworkSwitch.isOn || (8...63).contains(password.utf8.count) else {
            passwordStatus.text = CWL("Wi-Fi 密码需要 8–63 字节。"); return false
        }
        do {
            try WiFiCredentials.save(password, for: ssid)
            WiFiPresetStore.upsert(ssid: ssid, channel: channel, isOpen: openNetworkSwitch.isOn)
            NiuWLANHistory.invalidateConfirmed(ssid: ssid)
            passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                ? WiFiCredentials.temporaryNotice : CWL("已保存 Wi-Fi 预设“{1}”", [String(describing: ssid)])
            refreshWiFiPresetMenu()
            return true
        } catch { passwordStatus.text = CWL("保存 Wi-Fi 预设失败：{1}", [String(describing: error.localizedDescription)]); return false }
    }
    @objc private func displaySettingChanged() {
        guard !running else { return }
        saveDisplaySettings()
        updateVideoAspect()
        reloadVisibleSettings()
    }
    private func saveDisplaySettings() {
        let defaults = UserDefaults.standard
        defaults.set(resolutionControl.selectedSegmentIndex, forKey: "displayResolutionIndex")
        defaults.set(aspectRatioControl.selectedTitle, forKey: "displayAspectRatio")
        defaults.set([0, 30, 60][max(0, frameRateControl.selectedSegmentIndex)], forKey: "displayMaxFPS")
        defaults.set(["auto", "h264", "h265"][max(0, codecControl.selectedSegmentIndex)], forKey: "videoCodec")
        defaults.set(sizeModeControl.selectedSegmentIndex, forKey: "displaySizeMode")
        defaults.set(ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM, forKey: "widthPhysicalMM")
        defaults.set(selectedPerformance.rawValue, forKey: "browserPerformance")
        defaults.set(autoRestartSwitch.isOn, forKey: "autoRestart")
        defaults.set(showTouchesSwitch.isOn, forKey: "showTouches")
        defaults.set(carButtonSwitch.isOn, forKey: "carButton")
    }
    private var selectedPerformance: BrowserPerformance { BrowserPerformance.allCases[max(0, performanceControl.selectedSegmentIndex)] }
    private var followsCarScreen: Bool { sizeModeControl.selectedSegmentIndex == 0 }
    /// The screen CWL("跟随车机") sizes for: reported in this run, else the ticked or latest saved one.
    private var targetScreen: CarScreen? { outputMode == .browser ? reportedScreen ?? CarScreenStore.preferred() : nil }

    /// Size, frame rate and codec for the next session from the settings, the known head-unit
    /// screen and any lighter level chosen by CWL("自动重启").
    private func zeehoSourceSize(for profile: TailingDisplayProfile) -> InstrumentFrameSize {
        if outputMode == .qjSaisai450 { return .init(width: 800, height: 400) }
        return profile == .zeehoSEPlus ? selectedZeehoCanvas.size : profile.preferredSize
    }

    private func planDisplay(for screen: CarScreen?) -> DisplayPlan {
        if let importedVehicle, importedVehicle.engine.usesDeclaredProtocol {
            let canvas = importedVehicle.declaredSourceCanvas
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            // CarPlay requires at least 30 FPS; the instrument sender paces output separately.
            return DisplayPlan(width: canvas.width, height: canvas.height, fps: 30, codec: .h264, iconWidthMM: icon)
        }
        if let eylink = eylinkProfile {
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            return DisplayPlan(width: eylink.encodeWidth, height: eylink.encodeHeight,
                               fps: eylink.fps, codec: .h264, iconWidthMM: icon)
        }
        if outputMode.isZXMoto {
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            return DisplayPlan(width: 800, height: 400, fps: 30, codec: .h264, iconWidthMM: icon)
        }
        if outputMode == .niu {
            // 发送尺寸由仪表设置决定；CarPlay 源画布每边至少 320 像素，小屏按整数倍放大，
            // NiuOutput 再缩到仪表尺寸编码。源 60 FPS 时每帧运动量减半，P 帧更小。
            let settings = NiuVideoSettings.load()
            let geometry = settings.aspectGeometry
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            return DisplayPlan(width: geometry.sourceWidth, height: geometry.sourceHeight,
                               fps: settings.resolvedSourceFPS, codec: .h264, iconWidthMM: icon)
        }
        if let profile = outputMode.motorcycleProfile {
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            let learned = profile.motoplaySourceCanvas(ssid: ssidField.text ?? "")
            return DisplayPlan(width: learned?.width ?? profile.width, height: learned?.height ?? profile.height,
                               fps: 30, codec: .h264, iconWidthMM: icon)
        }
        if let cfmoto = cfmotoProfile {
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            // 按偶数对齐：H.264 4:2:0 不接受 515 这样的奇数高度。
            return DisplayPlan(width: cfmoto.encodeWidth, height: cfmoto.encodeHeight,
                               fps: cfmoto.sourceFPS, codec: .h264, iconWidthMM: icon)
        }
        if let profile = outputMode.zeehoProfile {
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            let size = zeehoSourceSize(for: profile)
            return DisplayPlan(width: size.width, height: size.height, fps: selectedZeehoFrameRate.sourceFPS,
                               codec: .h264, iconWidthMM: icon)
        }
        if let mode = outputMode.ninebotMode {
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            let dimensions: (Int, Int)
            switch mode {
            case .fiveInch: dimensions = (NinebotOutput.width, NinebotOutput.height)
            case .sevenInch: dimensions = (NinebotOutput.sevenInchFormat.width, NinebotOutput.sevenInchFormat.height)
            case .fourThreeInch: dimensions = (NinebotOutput.fourThreeFormat.width * 2, NinebotOutput.fourThreeFormat.height * 2)
            }
            // CarPlay advertises at least 30 FPS. NinebotOutput limits the instrument independently.
            return DisplayPlan(width: dimensions.0, height: dimensions.1, fps: 30, codec: .h264, iconWidthMM: icon)
        }
        if outputMode == .tailingSeven {
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            return DisplayPlan(width: TailingSevenOutput.width, height: TailingSevenOutput.height,
                               fps: 30, codec: .h264, iconWidthMM: icon)
        }
        if outputMode == .tailing {
            // CarPlay requires at least 320 per side; render 2× the instrument then downsample.
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            return DisplayPlan(width: 960, height: 544, fps: 30, codec: .h264, iconWidthMM: icon)
        }
        let cap = selectedResolution()
        let portrait = UIDevice.current.userInterfaceIdiom == .pad && orientationControl.selectedSegmentIndex == 1
        var width = portrait ? cap.height : cap.width, height = portrait ? cap.width : cap.height
        var capArea = cap.width * cap.height
        if lightLevel >= 2 { capArea = min(capArea, 1280 * 720) }
        // CarLife head units decode H.264 up to 1080p and usually ask for 30 FPS.
        if outputMode != .browser { capArea = min(capArea, 1920 * 1080) }
        if followsCarScreen, let screen {
            width = screen.width; height = screen.height
        }
        // Scale down, keeping the aspect ratio, to the chosen maximum area and 3840 per side.
        var scale = min(1, (Double(capArea) / Double(width * height)).squareRoot(), 3840 / Double(max(width, height)))
        if outputMode != .browser {
            scale = min(scale, 1920 / Double(width), 1080 / Double(height))
        }
        width = max(320, Int(Double(width) * scale) / 2 * 2); height = max(320, Int(Double(height) * scale) / 2 * 2)
        if !followsCarScreen, let ratio = selectedAspectRatio {
            (width, height) = ReceiverConfiguration.fixedDisplaySize(area: capArea, ratio: ratio,
                maxWidth: outputMode == .browser ? 3840 : 1920,
                maxHeight: outputMode == .browser ? 3840 : 1080)
        }
        var fps: Int
        switch frameRateControl.selectedSegmentIndex {
        case 1: fps = 30
        case 2: fps = 60
        default: fps = screen.map { (1..<45).contains($0.refreshHz) ? 30 : 60 } ?? 60
        }
        if lightLevel >= 1 { fps = min(fps, 30) }
        if outputMode != .browser { fps = min(fps, 30) }
        var codec: VideoCodec
        switch codecControl.selectedSegmentIndex {
        case 1: codec = .h264
        case 2: codec = .h265
        default: codec = screen?.supportsH265 == true ? .h265 : .h264
        }
        if outputMode != .browser { codec = .h264 }
        let defaultIconWidth = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
        let iconWidth = followsCarScreen ? screen?.iconWidthMM ?? defaultIconWidth : defaultIconWidth
        return DisplayPlan(width: width, height: height, fps: fps, codec: codec, iconWidthMM: iconWidth)
    }
    private func refreshScreenMenu() { reloadVisibleSettings() }
    private var selectedAspectRatio: ReceiverConfiguration.AspectRatio? {
        ReceiverConfiguration.aspectRatios.first { $0.title == aspectRatioControl.selectedTitle }
    }
    private func selectedResolution() -> (width: Int, height: Int) {
        let options = ReceiverConfiguration.resolutions
        let index = resolutionControl.selectedSegmentIndex
        let option = options.indices.contains(index) ? options[index] : options[ReceiverConfiguration.defaultResolutionIndex]
        return (option.width, option.height)
    }
    private func reloadVisibleSettings() {
        (settingsNavigation?.topViewController as? SettingsPageController)?.reload()
    }
    private func updateVideoAspect() {
        antBMS.recordingVehicleName = headUnitOutput.selectedTitle
        if let profile = outputMode.zeehoProfile {
            let size = zeehoSourceSize(for: profile)
            antBMS.aspectRatio = CGFloat(size.width) / CGFloat(size.height)
        } else {
            antBMS.aspectRatio = outputMode == .ninebotSeven ? 1024 / 600 : outputMode == .ninebot43 ? 480 / 272 : 848 / 480
        }
        guard videoHeight != nil else { return }
        let plan = running ? (liveDisplay ?? planDisplay(for: targetScreen)) : planDisplay(for: targetScreen)
        let width = plan.width, height = plan.height
        videoHeight.isActive = false
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                           multiplier: CGFloat(height) / CGFloat(width))
        videoHeight.priority = .defaultLow
        videoHeight.isActive = true
    }
    @objc private func keepAliveChanged() {
        UserDefaults.standard.set(keepAliveSwitch.isOn, forKey: "backgroundKeepAlive")
        if !keepAliveSwitch.isOn { keepAlive.stop() }
        else if running, UIApplication.shared.applicationState == .active { keepAlive.start() }
    }
    @objc private func appearanceChanged() {
        UserDefaults.standard.set(appearanceControl.selectedSegmentIndex, forKey: "carPlayAppearance")
        applyAppearance()
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17.0) { applyAppearance() }
    }
    /// Sends the wanted day/night state; the receiver keeps it for the next session too.
    private func applyAppearance() {
        // iOS flips light/dark while taking the app-switcher snapshot; ignore changes off screen.
        guard UIApplication.shared.applicationState != .background else { return }
        let choice = ReceiverConfiguration.Appearance(rawValue: appearanceControl.selectedSegmentIndex) ?? .system
        let night: Bool
        switch choice {
        case .system: night = traitCollection.userInterfaceStyle == .dark
        case .light: night = false
        case .dark: night = true
        }
        receiver.setNightMode(night)
    }
    private func makeControlButton(_ control: CarPlayControl) -> UIButton {
        var configuration = UIButton.Configuration.tinted()
        configuration.image = UIImage(systemName: control.symbol)
        configuration.cornerStyle = .capsule
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if control == .siri { self?.handlebarBluetooth.siriRequested() }
            self?.receiver.press(control)
        })
        button.accessibilityLabel = control.title
        button.showsLargeContentViewer = true; button.largeContentTitle = control.title
        return button
    }
    /// The keys worth a button on a touch screen; knob up/down/select stay on keyboards.
    private static let barControls: [CarPlayControl] = [.home, .back, .siri, .previous, .playPause, .next, .hookSwitch]
    @objc private func videoOutputSettingChanged() {
        guard !running else { return }
        refreshVideoOutputSummary()
        (settingsNavigation?.topViewController as? SettingsPageController)?.refreshDetails()
    }
    @objc private func saveBrowserPorts() {
        guard !running, let browserPort else { return }
        let defaults = UserDefaults.standard
        if outputMode == .airPlay {
            defaults.set(Int(browserPort), forKey: "videoOutputPort")
            return
        }
        guard browserPortError == nil else { return }
        defaults.set(Int(browserPort), forKey: "videoOutputPort")
        if secureVideoOutputPortField.text?.isEmpty == false, let secureBrowserPort {
            defaults.set(Int(secureBrowserPort), forKey: "secureVideoOutputPort")
        } else {
            defaults.removeObject(forKey: "secureVideoOutputPort")
        }
    }
    @objc private func videoOutputToggled() {
        guard !running else { return }
        UserDefaults.standard.set(videoOutputSwitch.isOn, forKey: "videoOutputEnabled")
        refreshNetworkSummary()
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    private var browserAddress: String? {
        return ReceiverConfiguration.wifiIPv4Address()
            ?? (UIDevice.current.userInterfaceIdiom == .phone ? nil : ReceiverConfiguration.localIPv4Addresses().first)
    }
    private func portNumber(_ text: String?) -> UInt16? {
        guard let text, let port = UInt16(text), port > 0 else { return nil }
        return port
    }
    private var browserPort: UInt16? { portNumber(videoOutputPortField.text) }
    private var defaultSecurePort: UInt16 {
        guard let browserPort, browserPort < UInt16.max else { return 9889 }
        return browserPort + 1
    }
    private var secureBrowserPort: UInt16? {
        if secureVideoOutputPortField.text?.isEmpty != false { return defaultSecurePort }
        return portNumber(secureVideoOutputPortField.text)
    }
    private var browserPortError: String? {
        guard let browserPort else { return CWL("HTTP 端口请输入 1–65535。") }
        guard let secureBrowserPort else { return CWL("HTTPS 端口请输入 1–65535，或留空使用默认值。") }
        guard browserPort != secureBrowserPort else { return CWL("HTTP 和 HTTPS 端口不能相同。") }
        return nil
    }
    private var browserURL: String? {
        guard let address = browserAddress, let browserPort else { return nil }
        return "http://\(address):\(browserPort)"
    }
    private var localBrowserURL: URL? {
        browserPort.flatMap { URL(string: "http://127.0.0.1:\($0)/") }
    }
    private var secureBrowserURL: String? {
        guard let address = browserAddress, let port = secureBrowserPort, port != browserPort else { return nil }
        guard let host = HTTPSConfiguration.host(address: address) else { return nil }
        return "https://\(host):\(port)"
    }
    private func configureOutputCard(_ card: UIStackView) {
        card.axis = .vertical
        card.spacing = 10
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 18, bottom: 16, trailing: 18)
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 20
        card.layer.cornerCurve = .continuous
    }

    @discardableResult
    private func configureConnectionCard(_ card: UIStackView, title: String, symbol: String, color: UIColor,
                                         instructions: String, status: UILabel, cardTitle: UILabel? = nil) -> UILabel {
        configureOutputCard(card)
        let vehicle = symbol.hasPrefix("niu_") ? UIImage(named: symbol) : nil
        let icon = UIImageView(image: vehicle ?? UIImage(systemName: symbol))
        icon.tintColor = color
        icon.contentMode = .scaleAspectFit
        icon.widthAnchor.constraint(equalToConstant: vehicle == nil ? 22 : 30).isActive = true
        if vehicle != nil { icon.heightAnchor.constraint(equalToConstant: 20).isActive = true }
        let titleLabel = cardTitle ?? UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        let header = UIStackView(arrangedSubviews: [icon, titleLabel])
        header.spacing = 8; header.alignment = .center
        let help = UILabel()
        help.text = instructions
        help.font = .preferredFont(forTextStyle: .subheadline)
        status.font = .preferredFont(forTextStyle: .footnote)
        status.textColor = .secondaryLabel
        for label in [help, status] {
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
        }
        card.addArrangedSubview(header)
        card.addArrangedSubview(help)
        card.addArrangedSubview(status)
        return help
    }

    private func refreshBrowserAddressLabels() {
        let unavailable = CWL("未连接 Wi-Fi")
        browserURLLabel.text = browserURL ?? (browserPort == nil ? CWL("HTTP 端口无效") : unavailable)
        browserCopyButton.isEnabled = browserURL != nil
        secureBrowserURLLabel.text = secureBrowserURL ?? (browserPortError == nil ? unavailable : CWL("请检查 HTTPS 端口"))
        secureBrowserCopyButton.isEnabled = secureBrowserURL != nil
    }

    private func refreshVideoOutputSummary() {
        videoOutputSwitch.isEnabled = !running && outputMode == .browser
        browserMapSwitch.isEnabled = !running
        videoOutputPortField.isEnabled = !running && outputMode == .browser && videoOutputSwitch.isOn
        secureVideoOutputPortField.isEnabled = videoOutputPortField.isEnabled
        if outputMode == .airPlay {
            videoOutputPortField.isEnabled = !running
            if !running {
                updateAirPlayStatus(browserPort == nil ? CWL("播放端口请输入 1–65535。") : CWL("等待启动 CarPlay。"))
            }
        }
        secureVideoOutputPortField.placeholder = String(defaultSecurePort)
        portStatus.text = browserPortError ?? (running ? CWL("停止 CarPlay 后可修改端口。") : CWL("启动 CarPlay 后即可打开上方地址。"))
        let showsLocalOutput = modeControl.selectedSegmentIndex != 2
        zeehoCard.isHidden = !showsLocalOutput || outputMode.zeehoProfile == nil
        if !running {
            let address = usesAutomaticZeehoAddress ? "自动查找仪表 IP" : "仪表 IP：\(activeZeehoAddressField.text ?? "192.168.0.1")"
            updateZeehoStatus("等待启动 CarPlay · \(address)")
        }
        ninebotCard.isHidden = !showsLocalOutput || outputMode.ninebotMode == nil
        refreshNinebotVehicleAutoWake()
        if !running { updateNinebotStatus("等待启动 CarPlay · 仪表 IP：\(importedVehicle?.address ?? activeNinebotAddressField.text ?? "")") }
        if outputMode == .voge250RR {
            motorcycleCardInstructions?.text = MotorcycleProfile.voge250RR.instructions
        } else {
            motorcycleCardInstructions?.text = CWL("加入仪表 Wi-Fi 后启动 CarPlay。车型说明和连接参数可在输出设置中查看。")
        }
        motorcycleCard.isHidden = !showsLocalOutput || outputMode.motorcycleProfile == nil
        vogeTestPatternButton.isHidden = outputMode != .voge250RR || modeControl.selectedSegmentIndex != 1
        cfmotoCard.isHidden = !showsLocalOutput || !outputMode.cfmoto
        if !running {
            updateCfmotoStatus("等待启动 CarPlay · 仪表 IP：\(cfmotoAddressField.text?.isEmpty == false ? cfmotoAddressField.text! : "自动取网关")")
        }
        eylinkCard.isHidden = !showsLocalOutput || !outputMode.eylink
        if !running {
            updateEylinkStatus("等待启动 CarPlay · 仪表 IP：\(eylinkAddressField.text?.isEmpty == false ? eylinkAddressField.text! : "192.168.43.1")")
        }
        tailingCard.isHidden = !showsLocalOutput || !outputMode.isTailing
        if outputMode == .declaredProtocol {
            tailingCardTitle.text = importedVehicle?.displayName
            tailingCardHelp?.text = CWL("加入仪表 Wi-Fi 后启动 CarPlay。")
            if !running { updateTailingStatus(CWL("等待启动 CarPlay")) }
        } else if outputMode == .tailingSeven {
            tailingCardTitle.text = outputMode.title
            tailingCardHelp?.text = CWL("iPhone 加入仪表 Wi-Fi，启动 CarPlay，再从仪表手动进入投屏页面。")
            if !running { updateTailingStatus(CWL("等待启动 CarPlay")) }
        } else {
            tailingCardTitle.text = CWL("台铃 4.3 寸连接")
            tailingCardHelp?.text = CWL("iPhone 加入仪表的 Wi-Fi，打开仪表投屏，再启动本机 CarPlay。画面在仪表上显示，操作在 iPhone 上完成。")
            if !running { updateTailingStatus(CWL("等待启动 CarPlay · 仪表 IP：{1}", [tailingAddressField.text ?? "192.168.1.1"])) }
        }
        if !running {
            refreshNiuIdleStatus()
        }
        niuCard.isHidden = !showsLocalOutput || outputMode != .niu
        refreshNiuBLECard()
        carLinkCard.isHidden = !showsLocalOutput || outputMode != .carLinkDirect
        carLifeCard.isHidden = !showsLocalOutput || outputMode != .carLife
        airPlayCard.isHidden = !showsLocalOutput || outputMode != .airPlay
        browserCard.isHidden = outputMode != .browser || !videoOutputSwitch.isOn
        guard outputMode == .browser, videoOutputSwitch.isOn else { return }
        refreshBrowserAddressLabels()
        secureBrowserDisclosure.configuration?.image = UIImage(systemName: httpsExpanded ? "chevron.up" : "chevron.down")
        secureBrowserDisclosure.accessibilityValue = httpsExpanded ? CWL("已展开") : CWL("已折叠")
        secureBrowserRow.isHidden = !httpsExpanded
        if !running {
            browserViewersLabel.text = CWL("启动后最多 {1} 台同时观看。", [String(describing: VideoOutputServer.maximumViewers)])
        }
    }
    @objc private func toggleHTTPSAddress() {
        UserDefaults.standard.set(!httpsExpanded, forKey: httpsExpandedKey)
        refreshVideoOutputSummary()
    }
    @objc private func copyVideoURL() { copy(browserURL, button: browserCopyButton) }
    @objc private func copySecureVideoURL() { copy(secureBrowserURL, button: secureBrowserCopyButton) }
    private func copy(_ url: String?, button: UIButton) {
        guard let url else { return }
        UIPasteboard.general.string = url
        button.setTitle(CWL("已复制"), for: .normal)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { button.setTitle(CWL("复制"), for: .normal) }
    }
    @objc private func restoreHondaMirror() {
        guard running, outputMode == .sundiroNS125LA, hondaMirrorButton.isEnabled else { return }
        let run = localStartupID
        hondaMirrorButton.isEnabled = false
        receiver.requestHondaMirrorPage { [weak self] sent in
            guard let self, self.running, self.localStartupID == run, self.outputMode == .sundiroNS125LA else { return }
            let message = sent ? CWL("请求已发送，请查看仪表") : CWL("未能发送，请检查仪表连接")
            self.hondaMirrorButton.setTitle(message, for: .normal)
            self.log("NS125LA · " + message)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.localStartupID == run else { return }
                self.hondaMirrorButton.setTitle(CWL("恢复仪表投屏页"), for: .normal)
                self.hondaMirrorButton.isEnabled = true
            }
        }
    }

    @objc private func startPictureInPicture() {
        if !pictureInPicture.start() { statusLabel.text = CWL("暂时无法开启画中画") }
    }
    private var displayAspectHeight: CGFloat {
        let plan = planDisplay(for: targetScreen)
        return CGFloat(plan.height) / CGFloat(plan.width)
    }
    private func configureDisplay(_ config: inout ReceiverConfiguration) {
        let screen = targetScreen
        let plan = planDisplay(for: screen)
        config.rightHandDrive = driveControl.selectedSegmentIndex == 1
        config.width = plan.width; config.height = plan.height
        config.maxFPS = plan.fps; config.videoCodec = plan.codec
        config.widthPhysicalMM = plan.iconWidthMM
        config.viewArea = loadViewArea(output: outputMode.rawValue)
        config.browserPerformance = selectedPerformance
        config.showTouches = showTouchesSwitch.isOn
        if carButtonSwitch.isOn {
            config.oemIconPNG = customVehicleIcon ?? Self.carButtonIcon
            config.oemIconLabel = String((nameField.text ?? "").prefix(12)).isEmpty ? "CarWithin" : String((nameField.text ?? "").prefix(12))
        }
        let source = outputMode != .browser ? headUnitOutput.selectedTitle
            : followsCarScreen ? (screen.map { CWL("车机屏幕 {1}", [String(describing: $0.title)]) } ?? CWL("尚无车机屏幕，用固定分辨率")) : CWL("固定尺寸")
        log(CWL("画面计划：{1}×{2} @ {3} FPS {4}（{5}{6}）", [String(describing: plan.width), String(describing: plan.height), String(describing: plan.fps), String(describing: plan.codec.displayName), String(describing: source), String(describing: lightLevel > 0 ? CWL("，减轻档 {1}", [String(describing: lightLevel)]) : "")]))
        if outputMode == .niu {
            // plan.fps 是 CarPlay 源帧率（NX Pro 预设为 30），仪表发送帧率另行节拍
            // （NX Pro 为 20 FPS / 2 Mbps）；分开记，避免把源帧率误读成发送帧率。
            let niu = NiuVideoSettings.load()
            log("小牛发送参数：\(niu.effectiveFrameRate) FPS · \(niu.bitrate / 1000) kbps（画面计划的 \(plan.fps) FPS 是 CarPlay 源帧率）")
        }
        config.externalMapEnabled = browserMapSwitch.isOn && (outputMode != .browser || config.videoOutputPort != nil)
        config.browserAudio = soundOutput == .browser && config.videoOutputPort != nil && outputMode == .browser
        if outputMode == .airPlay, config.videoOutputPort != nil { config.airPlayStreamID = UUID() }
        if let profile = outputMode.zeehoProfile {
            config.zeehoHandlebarInput = outputMode == .zeehoAE6
            config.zeehoProfile = profile
            config.zeehoQianjiang = outputMode == .qjSaisai450
            config.zeehoFrameRate = selectedZeehoFrameRate
            config.zeehoVideoMode = selectedZeehoVideoMode
            config.zeehoBitrate = (outputMode == .zeehoAE4i || outputMode == .zeehoAE6 || outputMode == .zeehoAE3) ? selectedZeehoAE4iBitrate : .auto
            config.zeehoEncodeProfile = (outputMode == .zeehoAE4i || outputMode == .zeehoAE6 || outputMode == .zeehoAE3) ? selectedZeehoAE4iEncodeProfile : .baseline
            config.zeehoAutomaticAddress = usesAutomaticZeehoAddress
            config.zeehoAddress = outputMode == .zeehoAE5i ? "" : (activeZeehoAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let profile = outputMode.motorcycleProfile {
            config.motorcycleProfile = profile
            if profile.usesEryaPorts {
                config.eryaVideoPort = UInt16(eryaVideoPortField.text ?? "") ?? 0
                config.eryaControlPort = UInt16(eryaControlPortField.text ?? "") ?? 0
            }
            config.motorcycleAddress = (motorcycleAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            config.motorcycleBluetoothID = UserDefaults.standard.string(forKey: motorcycleBluetoothKey).flatMap(UUID.init(uuidString:))
        }
        if let profile = cfmotoProfile {
            config.cfmotoAddress = (cfmotoAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            config.cfmotoProfile = profile
        }
        if let profile = eylinkProfile {
            config.eylinkAddress = (eylinkAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            config.eylinkProfile = profile
        }
        if let mode = outputMode.ninebotMode {
            config.ninebotAddress = importedVehicle?.address ?? (activeNinebotAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            config.ninebotMode = mode
        }
        if outputMode.usesInstrumentWiFi {
            let screen = view.window?.screen ?? UIScreen.main
            let orientation = view.window?.windowScene?.interfaceOrientation
            let rotation: Int
            switch orientation {
            case .landscapeLeft: rotation = 1
            case .portraitUpsideDown: rotation = 2
            case .landscapeRight: rotation = 3
            default: rotation = 0
            }
            config.tailingPhoneInfo = TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
                versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                model: UIDevice.current.model, systemVersion: UIDevice.current.systemVersion,
                width: Int(screen.bounds.width * screen.scale), height: Int(screen.bounds.height * screen.scale), rotation: rotation)
        }
        if let importedVehicle, importedVehicle.engine.usesDeclaredProtocol {
            config.declaredProtocolOutput = importedVehicle
        } else if outputMode == .tailingSeven {
            let target = (tailingSevenAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            config.tailingSevenAddress = target.isEmpty ? PxcConnection.gateway(for: config.address) ?? "192.168.10.1" : target
        }
        if outputMode == .tailing {
            config.tailingAddress = (tailingAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        }
        if outputMode == .niu {
            var link = NiuWifiLinkSettings.load()
            let manual = (niuAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            link.setTarget(manual, for: link.mode)
            config.niuLinkMode = link.mode
            // Manual input is the explicit override; otherwise a transiently
            // learned address may be used after full revalidation. P2P falls
            // back to 192.168.1.1 only when neither is present. Never saved.
            // A one-shot post-provisioning start uses this session's fresh
            // verified address without rewriting or saving the manual field.
            let oneShot = niuProvisioningTarget(for: link.mode)
            config.niuLinkTarget = oneShot ?? link.resolution(for: link.mode,
                                                   transient: transientNiuAddress(for: link.mode))?.value ?? ""
            // Kept for compatibility; the original dashboard target is never
            // overwritten by another mode.
            config.niuAddress = link.target(for: .instrumentWiFi)
        }
        if outputMode.isZXMoto {
            let address = (zxmotoAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            config.zxmotoAddress = address.isEmpty ? outputMode.zxmotoPresetAddress : address
            config.zxmotoPort = UInt16(zxmotoPortField.text ?? "") ?? 11111
        }
        if outputMode == .carLinkDirect { config.carLinkHeadUnitAddress = carLinkAddress }
        config.carLifeEnabled = outputMode == .carLife
        let carLifeAddress = (carLifeAddressField.text ?? "").trimmingCharacters(in: .whitespaces)
        config.carLifeAddress = !config.carLifeEnabled || carLifeAddress.isEmpty ? nil : carLifeAddress
    }
    @objc private func toggleSettings() { revealSettings() }
    @objc private func driveChanged() {
        UserDefaults.standard.set(driveControl.selectedSegmentIndex == 1, forKey: "rightHandDrive")
    }
    @objc private func orientationChanged() {
        guard !running else { return }
        UserDefaults.standard.set(orientationControl.selectedSegmentIndex == 1, forKey: "portraitDisplay")
        updateVideoAspect()
        reloadVisibleSettings()
    }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        guard fullscreenContainer != nil, UIDevice.current.userInterfaceIdiom == .pad else { return .all }
        return orientationControl.selectedSegmentIndex == 1 ? .portrait : .landscape
    }
    @objc private func showFullscreen() {
        guard displayedVideo, fullscreenContainer == nil else { return }
        view.endEditing(true)
        NSLayoutConstraint.deactivate(inlineVideoConstraints)
        videoSurface.removeFromSuperview()
        let container = UIView(); container.backgroundColor = .black; container.translatesAutoresizingMaskIntoConstraints = false
        fullscreenContainer = container; view.addSubview(container); container.addSubview(videoSurface)
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        fullscreenConstraints = [container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor), container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor), videoSurface.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: container.trailingAnchor), videoSurface.topAnchor.constraint(equalTo: container.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: container.bottomAnchor)]
        NSLayoutConstraint.activate(fullscreenConstraints)
        if !sessionHasVehicleButton { addFullscreenExitButton(to: container) }
        navigationController?.setNavigationBarHidden(true, animated: false)
        setNeedsStatusBarAppearanceUpdate(); setNeedsUpdateOfHomeIndicatorAutoHidden()
        if UIDevice.current.userInterfaceIdiom == .pad {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: supportedInterfaceOrientations)) { [weak self] _ in
                self?.log(CWL("请把 iPad 旋转到所选方向以获得全屏画面"))
            }
        }
    }

    private func addFullscreenExitButton(to container: UIView) {
        let exit = UIButton(type: .system)
        let icon = UIImage(systemName: "arrow.down.right.and.arrow.up.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        exit.setImage(icon, for: .normal)
        exit.tintColor = .white
        exit.backgroundColor = .clear
        exit.layer.cornerRadius = 22
        exit.layer.borderWidth = 1
        exit.layer.borderColor = UIColor.white.withAlphaComponent(0.35).cgColor
        exit.layer.shadowColor = UIColor.black.cgColor
        exit.layer.shadowOpacity = 0.8
        exit.layer.shadowRadius = 2
        exit.layer.shadowOffset = .zero
        exit.accessibilityLabel = CWL("退出全屏")
        exit.addTarget(self, action: #selector(hideFullscreen), for: .touchUpInside)
        exit.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(exit)
        fullscreenExitButton = exit

        let constraints = [
            exit.widthAnchor.constraint(equalToConstant: 44), exit.heightAnchor.constraint(equalToConstant: 44),
            exit.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 8),
            exit.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 8)]
        NSLayoutConstraint.activate(constraints)
        fullscreenConstraints += constraints
        refreshFullscreenExitButton()
    }
    private func refreshFullscreenExitButton() {
        guard let exit = fullscreenExitButton else { return }
        if exit.alpha < 1 {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit.alpha = 1
            }
        }
        if let fullscreenFadeTimer {
            fullscreenFadeTimer.fireDate = Date(timeIntervalSinceNow: 5)
            return
        }
        let timer = Timer(timeInterval: 5, repeats: false) { [weak self, weak exit] _ in
            self?.fullscreenFadeTimer = nil
            UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit?.alpha = 0.3
            }
        }
        fullscreenFadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func hideFullscreen() {
        guard let container = fullscreenContainer else { return }
        fullscreenFadeTimer?.invalidate()
        fullscreenFadeTimer = nil
        fullscreenExitButton = nil
        UIView.performWithoutAnimation {
            NSLayoutConstraint.deactivate(fullscreenConstraints)
            fullscreenConstraints = []
            videoSurface.removeFromSuperview()
            container.removeFromSuperview()
            fullscreenContainer = nil
            restoreInlineVideoSurface()
            navigationController?.setNavigationBarHidden(false, animated: false)
            setNeedsUpdateOfSupportedInterfaceOrientations()
            setNeedsStatusBarAppearanceUpdate()
            setNeedsUpdateOfHomeIndicatorAutoHidden()
            view.layoutIfNeeded()
        }
        pictureInPicture.sourceMayBeReady()
    }

    private func restoreInlineVideoSurface() {
        inlineVideoContainer.addSubview(videoSurface)
        inlineVideoConstraints = [
            videoSurface.leadingAnchor.constraint(equalTo: inlineVideoContainer.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: inlineVideoContainer.trailingAnchor),
            videoSurface.topAnchor.constraint(equalTo: inlineVideoContainer.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: inlineVideoContainer.bottomAnchor)
        ]
        NSLayoutConstraint.activate(inlineVideoConstraints)
    }

    @objc private func networkNameChanged() {
        passwordLoadedForSSID = nil
        passwordField.text = ""; openNetworkSwitch.isOn = false; passwordStatus.text = ""
        // No table rebuild while the user is typing an SSID or composing Chinese text.
        refreshNetworkSummary()
    }
    @objc private func loadWiFiPassword() {
        let ssid = ssidField.text ?? ""
        // Merely revisiting the name field must not overwrite an edited password with Keychain.
        guard passwordLoadedForSSID != ssid else { return }
        passwordLoadedForSSID = ssid
        do {
            if let saved = try WiFiCredentials.password(for: ssid) {
                passwordField.text = saved; openNetworkSwitch.isOn = saved.isEmpty
                passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                    ? WiFiCredentials.temporaryNotice : CWL("已读取保存的 Wi-Fi 配置")
            }
        } catch {
            if (error as NSError).domain == NSOSStatusErrorDomain,
               (error as NSError).code == Int(errSecMissingEntitlement) {
                passwordStatus.text = CWL("当前签名无法读取钥匙串（-34018）。请手动输入 Wi-Fi 密码，密码仅在本次 App 运行期间保留。")
            } else { passwordStatus.text = CWL("无法读取已保存的密码，请重新输入。") }
        }
    }
    private func showBLEOutput(_ jpeg: Data?) {
        blePreviewRatio?.isActive = false
        blePreviewRatio = nil
        guard let jpeg, let image = UIImage(data: jpeg), let pixels = image.cgImage else {
            bleOutputPreview.image = nil
            bleOutputPreview.isHidden = true
            blePreviewCaption.text = CWL("蓝牙输出预览 · 等待仪表确认首图")
            return
        }
        bleOutputPreview.image = image
        bleOutputPreview.isHidden = false
        let ratio = CGFloat(pixels.height) / CGFloat(pixels.width)
        blePreviewRatio = bleOutputPreview.heightAnchor.constraint(equalTo: bleOutputPreview.widthAnchor, multiplier: ratio)
        blePreviewRatio?.isActive = true
        blePreviewCaption.text = CWL("蓝牙输出预览 · 最近已确认 JPEG") + " · \(pixels.width)×\(pixels.height) · \(jpeg.count) " + CWL("字节")
    }

    private func removeBLEConnection() {
        stopBLEStatsTimer()
        bleStatsLabel.text = bleTransferStatsText(nil)
        if independentCoordinator.isRunningIndependent && independentCoordinator.channel == .ble {
            independentCoordinator.stop(reason: nil)
        }
        guard let controller = projectionBluetooth else { return }
        projectionBluetooth = nil
        controller.onProjectionChange = nil
        controller.onConfirmedJPEG = nil
        controller.willMove(toParent: nil)
        controller.closeProjection()
        controller.view.removeFromSuperview()
        controller.removeFromParent()
        showBLEOutput(nil)
        bleRefreshButton.isEnabled = false
    }

    private func bleTransferStatsText(_ snapshot: NiuBLETransferStatsSnapshot?) -> String {
        guard let snapshot else { return CWL("传输统计 · 等待确认真实回执") }
        return CWL("确认帧 {1} FPS · 回执均值 {2} ms · 有效吞吐 {3} KiB/s（3 秒窗口）· 重传率 {4}%（含补片/整组重发）· 当前单图目标 {5} KiB", [
            String(format: "%.1f", snapshot.fps),
            String(format: "%.0f", snapshot.confirmMilliseconds),
            String(format: "%.1f", snapshot.effectiveKiBPerSecond),
            String(format: "%.1f", snapshot.retransmitPercent),
            String(format: "%.1f", Double(snapshot.targetBytes) / 1024.0),
        ])
    }

    private func refreshBLEStats() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refreshBLEStats() }
            return
        }
        guard modeControl.selectedSegmentIndex == 1, outputMode == .niuBLE,
              let controller = projectionBluetooth else {
            bleStatsLabel.text = bleTransferStatsText(nil)
            return
        }
        let now = Int(ProcessInfo.processInfo.systemUptime * 1000)
        bleStatsLabel.text = bleTransferStatsText(controller.transferStatsSnapshot(nowMilliseconds: now))
    }

    private func startBLEStatsTimer() {
        guard bleStatsTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.refreshBLEStats() }
        }
        RunLoop.main.add(timer, forMode: .common)
        bleStatsTimer = timer
    }

    private func stopBLEStatsTimer() {
        bleStatsTimer?.invalidate()
        bleStatsTimer = nil
    }

    private func refreshNiuBLECard() {
        let visible = modeControl.selectedSegmentIndex == 1 && outputMode == .niuBLE
        niuBLECard.isHidden = !visible
        let selection = NiuBLEPreset.selected.map { $0.name + (visible ? CWL(" · 自动连接") : "") } ?? CWL("未选择")
        blePresetButton.setTitle(CWL("蓝牙预设：") + selection + "  ›", for: .normal)
        guard visible else { removeBLEConnection(); return }
        startBLEStatsTimer()
        refreshBLEStats()
        let independentBLE = independentCoordinator.isRunningIndependent && independentCoordinator.channel == .ble
        bleRefreshButton.isEnabled = running && (displayedVideo || independentBLE) && projectionBluetooth?.canRefreshOutput == true
        let source: String
        if independentBLE {
            source = CWL("独立来源已就绪：") + independentCoordinator.activeMode.title
        } else if running && NiuIndependentSettings.sourceMode().isIndependent && outputMode == .niuBLE {
            source = CWL("等待独立来源画面")
        } else {
            source = !running ? CWL("等待启动 CarPlay") : displayedVideo ? CWL("CarPlay 画面已就绪") : CWL("等待 CarPlay 首帧")
        }
        let size = "\(NiuPhotoField.width.read())×\(NiuPhotoField.height.read())"
        niuBLECardStatus.text = [NiuPhotoModel.current.title,
            "\(size) · JPEG ≤ \(NiuPhotoField.limit.read()) 字节 · 最短间隔 \(NiuPhotoField.interval.read()) ms",
            source + " · " + (projectionBluetooth?.projectionStatus ?? CWL("蓝牙未连接"))].joined(separator: "\n")
    }

    private func refreshNetworkSummary() {
        refreshNiuBLECard()
        let name = ssidField.text ?? ""
        let hideWiFi = modeControl.selectedSegmentIndex == 1 && outputMode == .niuBLE
        connectionHelp.isHidden = hideWiFi
        networkSummary.isHidden = hideWiFi
        if hideWiFi {
            networkSummary.text = nil
            return
        }
        if needsNetworkDetails, !name.isEmpty {
            networkSummary.text = CWL("CarPlay Wi-Fi 预设：{1}", [String(describing: name)])
        } else if needsNetworkDetails {
            networkSummary.text = CWL("请在设置中添加或选择 Wi-Fi 预设。")
        } else {
            networkSummary.text = CWL("让两台设备连接同一个 Wi-Fi。")
        }
    }
    @objc private func detectNetwork() {
        settingsNavigation?.view.endEditing(true)
        view.endEditing(true)
        refreshCurrentNetwork(requestPermission: true, manualRequest: true)
    }
    private func openWiFiFormSettings(for form: UUID) {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        settingsReturnWiFiForm = form
        UIApplication.shared.open(url) { [weak self] opened in
            guard let self, !opened, self.settingsReturnWiFiForm == form else { return }
            self.settingsReturnWiFiForm = nil
            self.alert(CWL("无法打开系统设置"), CWL("请在 iPhone「设置」→「无线局域网」中手动连接，并在这里填写 Wi-Fi 名称和密码。"))
        }
    }
    /// One-shot: a form left blank before opening Settings reads the current name after returning.
    private func readWiFiNameAfterSettingsReturn(for form: UUID) {
        guard activeWiFiForm == form, !running, !waitingForNetwork,
              ((ssidField.text ?? "").isEmpty || ssidField.text == niuExampleSSID), (passwordField.text ?? "").isEmpty,
              !ssidField.isFirstResponder, !passwordField.isFirstResponder else { return }
        refreshCurrentNetwork(requestPermission: true, manualRequest: true)
    }
    private func showWiFiPasswordHelp() {
        settingsNavigation?.view.endEditing(true)
        alert(CWL("如何查看 Wi-Fi 密码"), CWL("App 无法读取系统保存的 Wi-Fi 密码。请在 iPhone「设置」→「无线局域网」中点当前网络右侧的 ⓘ，点「密码」，通过 Face ID 或 Touch ID 验证后复制密码，再回到这里粘贴到密码栏。iOS 18 及以上还可在「密码」App 的「无线局域网」中查看。"))
    }
    private func requestInitialWiFiPermission() {
        let key = "niu.foregroundLocationPrompt.v1"
        guard !UserDefaults.standard.bool(forKey: key), !running, !waitingForNetwork,
              presentedViewController == nil else { return }
        #if DEBUG
        guard !ProcessInfo.processInfo.arguments.contains(where: {
            $0.hasPrefix("--test-") || $0 == "--open-settings"
        }) else { return }
        #endif
        UserDefaults.standard.set(true, forKey: key)
        guard locationManager.authorizationStatus == .notDetermined else { return }
        locationManager.requestWhenInUseAuthorization()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard awaitingNetworkPermission, manager.authorizationStatus != .notDetermined else { return }
        awaitingNetworkPermission = false
        guard activeWiFiForm != nil else { return }
        refreshCurrentNetwork(requestPermission: true, manualRequest: true)
    }
    private func refreshCurrentNetwork(requestPermission: Bool, manualRequest: Bool = false) {
        guard (canDetectWiFiName || manualRequest), !running, !waitingForNetwork, !fetchingNetwork,
              needsNetworkDetails || manualRequest,
              requestPermission || (activeWiFiForm == nil && (ssidField.text ?? "").isEmpty) else { return }
        let authorization = locationManager.authorizationStatus
        if authorization == .notDetermined, requestPermission {
            awaitingNetworkPermission = true; locationManager.requestWhenInUseAuthorization(); return
        }
        guard (authorization == .authorizedWhenInUse || authorization == .authorizedAlways),
              locationManager.accuracyAuthorization == .fullAccuracy else {
            if requestPermission {
                passwordStatus.text = manualRequest
                    ? CWL("读取当前 Wi-Fi 名称需要允许定位并开启精确位置；也可以手动填写名称和密码。")
                    : CWL("可以手动填写 Wi-Fi 名称，也可允许定位后自动读取。")
                reloadVisibleSettings()
            }
            return
        }
        fetchingNetwork = true
        let previousSSID = ssidField.text
        let form = activeWiFiForm
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }; self.fetchingNetwork = false
                guard !self.running, !self.ssidField.isFirstResponder, !self.passwordField.isFirstResponder,
                      self.ssidField.text == previousSSID, self.activeWiFiForm == form, !self.waitingForNetwork else { return }
                guard let network else {
                    if requestPermission {
                        self.passwordStatus.text = manualRequest
                            ? CWL("无法读取 Wi-Fi 名称。当前签名可能没有 wifi-info 权限，或未允许定位/精确位置；请手动填写名称和密码。")
                            : CWL("无法读取 Wi-Fi 名称，请手动填写。")
                        self.reloadVisibleSettings()
                    }
                    return
                }
                if self.ssidField.text != network.ssid {
                    self.ssidField.text = network.ssid; self.networkNameChanged(); self.loadWiFiPassword()
                }
                self.refreshNetworkSummary()
                if requestPermission { self.reloadVisibleSettings() }
            }
        }
    }
    @objc private func forgetWiFiPassword() {
        let ssid = ssidField.text ?? ""
        guard !ssid.isEmpty else { return }
        do {
            try WiFiCredentials.forget(ssid)
            WiFiPresetStore.remove(ssid)
            NiuWLANHistory.forget(ssid: ssid)
            if let next = WiFiPresetStore.selected() { applyWiFiPreset(next) }
            else {
                ssidField.text = ""; passwordField.text = ""; channelField.text = "36"; openNetworkSwitch.isOn = false
                passwordLoadedForSSID = nil
                refreshWiFiPresetMenu(); refreshNetworkSummary()
            }
            passwordStatus.text = CWL("已删除 Wi-Fi 预设“{1}”", [String(describing: ssid)])
        } catch { passwordStatus.text = CWL("无法删除 Wi-Fi 预设：{1}", [String(describing: error.localizedDescription)]) }
    }
    private func saveSettings(_ config: ReceiverConfiguration) -> Bool {
        let saveWiFi = needsNetworkDetails && !config.usesBLELocalSession
        do { if saveWiFi { try WiFiCredentials.save(config.password, for: config.ssid) } }
        catch { statusLabel.text = CWL("无法安全保存 Wi-Fi 密码，请重试。"); return false }
        if saveWiFi {
            passwordStatus.text = WiFiCredentials.savedMessage(for: config.ssid)
            UserDefaults.standard.set(config.ssid, forKey: "wifiSSID")
            UserDefaults.standard.set(Int(config.wifiChannel), forKey: "wifiChannel")
            WiFiPresetStore.upsert(ssid: config.ssid, channel: config.wifiChannel, isOpen: openNetworkSwitch.isOn)
            NiuWLANHistory.invalidateConfirmed(ssid: config.ssid)
            refreshWiFiPresetMenu()
        }
        audioSettingChanged()
        UserDefaults.standard.set(resolutionControl.selectedSegmentIndex, forKey: "displayResolutionIndex")
        saveDisplaySettings()
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        UserDefaults.standard.set(videoOutputSwitch.isOn, forKey: "videoOutputEnabled")
        saveHeadUnitOutput()
        if config.videoOutputPort != nil { saveBrowserPorts() }
        if modeControl.selectedSegmentIndex != 2 { UserDefaults.standard.set(config.name, forKey: "receiverName") }
        return true
    }
    @objc private func testSameDeviceTransport() {
        guard !running else {
            statusLabel.text = CWL("请先停止 CarPlay，再测试本机传输。")
            saveTransportProbeResult(CWL("blocked: CarPlay 正在运行"))
            return
        }
        transportProbeButton.isEnabled = false
        transportProbe.stop()
        do {
            let identifier = "CarWithin-Transport-Probe-\(UUID().uuidString)"
            try transportProbe.start(withIdentifier: identifier, transportType: 2)
            statusLabel.text = CWL("本机传输能力可用")
            log(CWL("CoreAccessories 已创建并发布 protocol-4 iAP2 endpoint"))
            saveTransportProbeResult(CWL("success: CoreAccessories 已发布 protocol-4 iAP2 endpoint"))
        } catch {
            statusLabel.text = CWL("本机传输能力不可用")
            log(CWL("CoreAccessories 传输测试失败：{1}", [String(describing: error.localizedDescription)]))
            saveTransportProbeResult("failure: \(error.localizedDescription)")
        }
        transportProbe.stop()
        transportProbeButton.isEnabled = true
    }
    private func saveTransportProbeResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("transport-probe.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存传输测试结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }
    private func loadIdentity() {
        let importing = ProcessInfo.processInfo.arguments.contains("--import-mfi-identity")
        do {
            if importing {
                identity = try AccessoryIdentityStore.importFromDocuments()
                log(CWL("MFi 身份验证通过并已保存到本机 Keychain"))
                saveIdentityImportResult(CWL("success: MFi 身份已验证并保存到 Keychain"))
            } else if let keychainIdentity = try? AccessoryIdentityStore.load() {
                identity = keychainIdentity
                log(CWL("已从 Keychain 载入 MFi 身份，ECDSA 自检通过"))
            } else {
                identity = try AccessoryIdentityStore.loadFromBundle()
                log(CWL("已从内置资源载入 MFi 身份，ECDSA 自检通过"))
            }
            startButton.isEnabled = true
            statusLabel.text = CWL("可以开始连接")
        } catch {
            identity = nil
            statusLabel.text = CWL("尚未导入有效的 MFi 身份"); startButton.isEnabled = false
            log(CWL("尚未导入有效的 MFi 身份。请在 设置 › MFi 身份 中导入 certificate.p7b、leaf.cer 和 private.x963。错误：{1}", [String(describing: error.localizedDescription)]))
            if importing { saveIdentityImportResult("failure: \(error.localizedDescription)") }
        }
    }
    private func saveIdentityImportResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("identity-import-result.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存身份导入结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }
    private func instrumentPhoneInfo() -> TailingPhoneInfo {
        let screen = view.window?.screen ?? UIScreen.main
        let rotation: Int
        switch view.window?.windowScene?.interfaceOrientation {
        case .landscapeLeft: rotation = 1
        case .portraitUpsideDown: rotation = 2
        case .landscapeRight: rotation = 3
        default: rotation = 0
        }
        return TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
            versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
            model: UIDevice.current.model, systemVersion: UIDevice.current.systemVersion,
            width: Int(screen.bounds.width * screen.scale), height: Int(screen.bounds.height * screen.scale), rotation: rotation)
    }

    @objc private func toggleVogeTestPattern() {
        if vogeTestSessionID != nil { stopVogeTestPattern(); return }
        guard outputMode == .voge250RR, modeControl.selectedSegmentIndex == 1, !running, !waitingForNetwork else { return }
        guard let address = ReceiverConfiguration.wifiIPv4Address() else {
            updateMotorcycleStatus(CWL("请先加入仪表 Wi-Fi，再发送测试图案。"))
            return
        }
        let addressOverride = (motorcycleAddressField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let id = UUID()
        vogeTestSessionID = id
        vogeTestPatternButton.configuration?.title = CWL("停止测试图案")
        UIApplication.shared.isIdleTimerDisabled = true
        log("无极 250RR · 开始 PXC 测试图案 · Wi-Fi IP \(address)")
        vogeTestOutput.start(localAddress: address, targetAddress: addressOverride,
            phone: instrumentPhoneInfo(), profile: MotorcycleProfile.voge250RR.pxcProfile,
            onState: { [weak self] message in
                guard let self, self.vogeTestSessionID == id else { return }
                self.updateMotorcycleStatus(message)
            }, onLog: { [weak self] message in
                DispatchQueue.main.async {
                    guard let self, self.vogeTestSessionID == id else { return }
                    self.log(message)
                }
            }, requestKeyframe: {}, testPattern: true)
    }

    private func stopVogeTestPattern() {
        guard vogeTestSessionID != nil else { return }
        vogeTestSessionID = nil
        vogeTestOutput.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        vogeTestPatternButton.configuration?.title = CWL("发送测试图案")
        updateMotorcycleStatus(CWL("已停止测试图案。"))
        log("无极 250RR · 已停止测试图案")
    }

    @objc private func toggleReceiver() {
        if running || waitingForNetwork { stop(); return }
        if modeControl.selectedSegmentIndex == 1,
           (outputMode == .niu || outputMode == .niuBLE),
           NiuIndependentSettings.sourceMode().isIndependent {
            startIndependentProjection(mode: NiuIndependentSettings.sourceMode())
            return
        }
        stopVogeTestPattern()
        let startupAt = ProcessInfo.processInfo.systemUptime
        if modeControl.selectedSegmentIndex == 1 {
            log("本机 CarPlay 启动计时：开始")
        }
        if !restartingAutomatically { networkRestartCount = 0 }
        clearStartupHint()
        updateCheckTask?.cancel()
        view.endEditing(true)
        refreshNetworkAddresses()
        if outputMode == .carLinkDirect, modeControl.selectedSegmentIndex != 2 {
            let message: String?
            if !CarLinkDirect.isAvailable {
                message = CWL("当前构建未包含 CarLink 直连组件。")
            } else if ReceiverConfiguration.wifiIPv4Address() == nil {
                message = CWL("请先加入 CarLink 车机可访问的 Wi-Fi。")
            } else if carLinkAddress.isEmpty {
                message = CWL("未找到当前 Wi-Fi 的 IPv4 网关，请手动填写车机 IP。")
            } else if !ReceiverConfiguration.validCarLinkAddress(carLinkAddress) ||
                        ReceiverConfiguration.localIPv4Addresses().contains(carLinkAddress) {
                message = CWL("请输入 CarLink 车机的 IPv4 地址。")
            } else {
                message = nil
            }
            if let message {
                statusLabel.text = message
                updateCarLinkStatus(message)
                revealSettings(output: true)
                return
            }
        }
        let localBLE = modeControl.selectedSegmentIndex == 1 && outputMode == .niuBLE
        let bleAddress = localBLE ? ReceiverConfiguration.bluetoothCarPlayAddress() : nil
        let omitWiFi = localBLE && (bleAddress == nil || bleAddress != ReceiverConfiguration.wifiIPv4Address()
            || (ssidField.text ?? "").isEmpty || (!openNetworkSwitch.isOn && (passwordField.text ?? "").isEmpty))
        let channel: UInt8 = omitWiFi ? 36 : (UInt8(channelField.text ?? "") ?? 36)
        guard (1...196).contains(channel) else {
            revealSettings(); statusLabel.text = CWL("兼容信道请输入 1–196，或留空使用默认值 36。"); return
        }
        let outputPort: UInt16?
        let httpsPort: UInt16?
        if outputMode == .browser && videoOutputSwitch.isOn {
            if let error = browserPortError {
                statusLabel.text = error
                revealSettings(output: true)
                return
            }
            outputPort = browserPort
            httpsPort = secureBrowserPort
        } else if outputMode == .airPlay {
            guard let browserPort else {
                revealSettings(output: true)
                return
            }
            outputPort = browserPort
            httpsPort = nil
        } else {
            outputPort = nil
            httpsPort = nil
        }
        if outputMode == .niu, modeControl.selectedSegmentIndex == 1, identity != nil, !continuingNiuJoin,
           beginNiuNetworkJoinIfNeeded() { return }
        if outputMode == .niu, modeControl.selectedSegmentIndex == 1,
           let token = activeNiuSetupDiagnosticToken() {
            updateNiuSetupDiagnostic(token: token) { diagnostic in
                diagnostic.pending(.networkJoin, detail: "等待本机地址", at: ProcessInfo.processInfo.systemUptime)
            }
        }
        let requiresWiFiCredentials = needsNetworkDetails && !omitWiFi
        guard !requiresWiFiCredentials || openNetworkSwitch.isOn || !(passwordField.text ?? "").isEmpty else {
            stopVehicleProjection()
            statusLabel.text = CWL("请输入 Wi-Fi 密码；开放网络请选择“无密码”。")
            revealSettings(wifi: true); return
        }
        let password = !requiresWiFiCredentials || openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        if modeControl.selectedSegmentIndex == 2 {
            guard let identity, let target = remoteTarget else {
                statusLabel.text = CWL("请先选择 iPad 接收端，并确保两台设备位于同一 Wi-Fi。"); return
            }
            let config = ReceiverConfiguration(name: target.name, address: target.address,
                ssid: ssidField.text ?? "", password: password, port: target.port,
                wifiChannel: channel, audioEnabled: false, videoOutputPort: nil, deviceID: target.deviceID)
            do { try config.validate(requiresLocalAddress: false) } catch {
                revealSettings(); statusLabel.text = error.localizedDescription; return
            }
            guard saveSettings(config) else { return }
            if keepAliveSwitch.isOn { keepAlive.start() }
            view.endEditing(true); running = true; modeControl.isEnabled = false; setEditing(false)
            antBMS.recordingVehicleName = headUnitOutput.selectedTitle
            antBMS.setReceiving(true)
            receiverPicker.isEnabled = false; receiverBrowser.stop()
            UIApplication.shared.isIdleTimerDisabled = true
            startButton.setTitle(CWL("停止 iPad 连接"), for: .normal)
            log(CWL("正在请求把本机 CarPlay 投送到 {1}（{2}:{3}）", [String(describing: target.name), String(describing: target.address), String(describing: target.port)]))
            sameDevice.start(configuration: config, identity: identity, expectsLocalControl: false)
            return
        }
        if modeControl.selectedSegmentIndex == 1 {
            guard let identity else { return }
            if outputMode == .niu {
                let link = NiuWifiLinkSettings.load()
                if (link.mode == .phoneHotspot || link.mode == .joinedNetwork),
                   link.target(for: link.mode).isEmpty, transientNiuAddress(for: link.mode) == nil {
                    if let source = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource {
                        if waitForNiuProjectionInfo(source, link: link) { return }
                        readNiuVehicleAddressFromSession(startingMode: link.mode)
                    } else {
                        discoverNiuDashboard(start: true)
                        return
                    }
                }
            }
            guard let address = (localBLE ? bleAddress : localCarPlayAddress) else {
                if outputMode == .niu, let problem = niuPreflightTargetProblem {
                    log(CWL("无法启动小牛投屏：") + problem)
                    statusLabel.text = problem
                    stopVehicleProjection()
                    return
                }
                let waitingForVehicle = beginVehicleProjection()
                waitForLocalNetwork(waitingForVehicle: waitingForVehicle)
                return
            }
            var config = ReceiverConfiguration(name: nameField.text ?? "CarWithin", address: address,
                ssid: omitWiFi ? "" : (ssidField.text ?? ""), password: password, wifiChannel: channel, audioEnabled: soundOutput != .phone || audioRequiredForInstrument,
                videoOutputPort: outputPort, secureVideoOutputPort: httpsPort,
                deviceID: ReceiverConfiguration.persistentDeviceID())
            config.usesBLELocalSession = omitWiFi
            if omitWiFi {
                let route = address == "127.0.0.1" ? "本机回环" :
                    (address == ReceiverConfiguration.wifiIPv4Address() ? "本机 Wi-Fi 地址" : "热点桥接地址")
                log("蓝牙投屏：尝试使用" + route + "启动本机 CarPlay（实验），不发送 Wi-Fi 配置")
            }
            if !restartingAutomatically {
                autoRestarts = 0; lightLevel = 0; reportedScreen = nil; primaryViewer = nil
                browserBackgroundRecovery = .ready
                instrumentSourceRecovery = nil
            }
            configureDisplay(&config)
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if #unavailable(iOS 17.0) { config.usesLocalIOS16Compatibility = true }
            #endif
            do { try config.validate(requiresWiFiCredentials: requiresWiFiCredentials) } catch {
                stopVehicleProjection()
                log(CWL("无法启动本机 CarPlay：{1}", [String(describing: error.localizedDescription)]))
                revealSettings(); statusLabel.text = error.localizedDescription; return
            }
            liveDisplay = DisplayPlan(width: config.width, height: config.height, fps: config.maxFPS,
                                      codec: config.videoCodec, iconWidthMM: config.widthPhysicalMM)
            updateVideoAspect()
            guard saveSettings(config) else { stopVehicleProjection(); return }
            sessionHasVehicleButton = CarPlayInfo.vehicleButtonSize(in: config) != nil
            // Activate while foregrounded, before the virtual CarPlay route is selected.
            // Waiting until willResignActive can fail to acquire an audio session on CarAudio.
            if keepAliveSwitch.isOn { keepAlive.start() }
            view.endEditing(true)
            running = true; modeControl.isEnabled = false; setEditing(false)
            if outputMode == .niu { activeNiuLocalAddress = localCarPlayAddress }
            startAE6MemoryMonitorIfNeeded()
            antBMS.recordingVehicleName = headUnitOutput.selectedTitle
            antBMS.setReceiving(true)
            startButton.setTitle(CWL("停止 CarPlay"), for: .normal)
            startButton.configuration?.image = UIImage(systemName: "stop.fill")
            statusLabel.text = CWL("正在启动本机 CarPlay…")
            refreshNiuBLECard()
            updateProjectionActivity(restartingAutomatically ? "reconnecting" : "connecting")
            refreshHandlebarBluetooth()
            UIApplication.shared.isIdleTimerDisabled = true
            let startupID = UUID()
            localStartupID = startupID
            receiver.onProjectionVideoReady = { [weak self] in
                guard let self, self.running, self.localStartupID == startupID else { return }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - startupAt) * 1000)
                self.log("本机 CarPlay 启动计时：收到首个视频关键帧，累计 \(elapsed) ms")
                self.sameDevice.didReceiveVideo()
                self.updateProjectionActivity("video")
            }
            receiver.onListening = { [weak self] port in
                guard let self, self.running, self.localStartupID == startupID else { return }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - startupAt) * 1000)
                self.log("本机 CarPlay 启动计时：控制监听就绪，累计 \(elapsed) ms")
                var live = config; live.port = port
                self.controlBrowser.start()
                self.sameDevice.start(configuration: live, identity: identity)
            }
            prepareExternalOutput(configuration: config)
            let requestNinebotNavigation: (() -> Void)? = retriesNinebotNavigation && ninebotVehicle?.garage.selected != nil
                ? { [weak self] in
                    guard let self, self.running, self.localStartupID == startupID,
                          self.retriesNinebotNavigation else { return }
                    self.ninebotVehicle?.retryNavigationForWiFiRecovery()
                } : nil
            let area = config.viewArea.rect(width: config.width, height: config.height)
            log("本机 CarPlay 启动参数：本机 \(address) · 输出 \(outputMode.title) · 画面 \(config.width)×\(config.height) · CarPlay 区域 \(area.width)×\(area.height) @ (\(area.x),\(area.y))")
            if outputMode == .niu {
                niuOutputSessionID = nil
                niuOutputDiagnosticToken = nil
            }
            receiver.start(configuration: config, identity: identity, preferredViewer: primaryViewer,
                           requestNinebotNavigation: requestNinebotNavigation)
            beginVehicleProjection()
            if outputMode == .niuBLE {
                if NiuBLEPreset.selected != nil, presentedViewController == nil,
                   UIApplication.shared.applicationState == .active {
                    openNiuBluetooth(.projectionExperiment)
                } else {
                    log("蓝牙投屏：未自动连接，请在首页点按连接仪表")
                }
            }
            watchStartupAddress(address)
            return
        }
        guard let identity else { return }
        let addresses = ReceiverConfiguration.localIPv4Addresses()
        if !addresses.contains(ipField.text ?? "") { ipField.text = browserAddress ?? addresses.first }
        var config = ReceiverConfiguration(name: nameField.text ?? "CarWithin", address: ipField.text ?? "",
            ssid: ssidField.text ?? "", password: password, wifiChannel: channel, audioEnabled: soundOutput != .phone || audioRequiredForInstrument,
            videoOutputPort: outputPort, secureVideoOutputPort: httpsPort,
            deviceID: ReceiverConfiguration.persistentDeviceID())
        configureDisplay(&config)
        do { try config.validate(requiresWiFiCredentials: needsNetworkDetails) } catch {
            statusLabel.text = error.localizedDescription
            log(CWL("无法启动：{1}", [String(describing: error.localizedDescription)]))
            revealSettings(wifi: config.ssid.isEmpty)
            return
        }
        guard saveSettings(config) else { return }
        sessionHasVehicleButton = CarPlayInfo.vehicleButtonSize(in: config) != nil
        if keepAliveSwitch.isOn { keepAlive.start() }
        view.endEditing(true)
        running = true; modeControl.isEnabled = false; setEditing(false)
        antBMS.recordingVehicleName = headUnitOutput.selectedTitle
        antBMS.setReceiving(true)
        startButton.setTitle(CWL("停止接收"), for: .normal)
        startButton.configuration?.image = UIImage(systemName: "stop.fill")
        UIApplication.shared.isIdleTimerDisabled = true; statusLabel.text = CWL("正在启动接收服务…")
        receiver.onListening = { [weak self] port in
            guard let self, self.running else { return }
            var live = config; live.port = port
            self.statusLabel.text = CWL("正在等待 iPhone 连接")
            if self.bluetoothSetupSwitch.isOn { self.bluetooth.start(configuration: live) }
        }
        prepareExternalOutput(configuration: config)
        receiver.start(configuration: config, identity: identity)
        beginVehicleProjection()
    }

    private func refreshNinebotVehicleAutoWake() {
        let suffix = ninebotVehicleProfileSuffix
        if let current = ninebotVehicle, current.profileSuffix != suffix {
            stopVehicleProjection()
            if current.isPairing { current.cancelPairing() }
            ninebotVehicleObservation = nil
            ninebotVehicle = nil
        }
        ninebotVehicleAutoWakeSwitch.isOn = UserDefaults.standard.object(forKey: ninebotVehicleProfileEnabledKey) as? Bool ?? true
        ninebotVehicleButton.configuration?.subtitle = ninebotVehicle?.garage.selected?.name
        ninebotVehicleButton.isHidden = !supportsNinebotVehicle
        ninebotCardInstructions?.text = supportsNinebotVehicle ? Self.ninebotVehicleInstructions : ninebotInstructions
        if supportsNinebotVehicle {
            if ninebotVehicle == nil { setUpNinebotVehicle() }
            ninebotVehicleStatus.isHidden = ninebotVehicle?.garage.selected == nil && ninebotVehicle?.isPairing != true
        } else {
            ninebotVehicleStatus.isHidden = true
            stopVehicleProjection()
            if ninebotVehicle?.isPairing == true { ninebotVehicle?.cancelPairing() }
            ninebotVehicleObservation = nil
            ninebotVehicle = nil
        }
        refreshNinebotQuickRePairButton()
    }

    private func setUpNinebotVehicle() {
        let ninebotVehicle = NinebotVehicleConnection(profileSuffix: ninebotVehicleProfileSuffix)
        self.ninebotVehicle = ninebotVehicle
        ninebotVehicle.onLog = { [weak self] in self?.log($0) }
        ninebotVehicle.onNavigationConfirmed = { [weak self, weak ninebotVehicle] in
            guard let self, let ninebotVehicle, self.ninebotVehicle === ninebotVehicle,
                  self.running, self.retriesNinebotNavigation else { return }
            self.receiver.ninebotNavigationConfirmed()
        }
        ninebotVehicleObservation = ninebotVehicle.$status
            .combineLatest(ninebotVehicle.$garage, ninebotVehicle.$phase, ninebotVehicle.$readyForButtonPress)
            .sink { [weak self] status, garage, _, readyForButton in
                guard let self else { return }
                self.ninebotVehicleButton.configuration?.subtitle = garage.selected?.name
                self.ninebotVehicleStatus.isHidden = garage.selected == nil && self.ninebotVehicle?.isPairing != true
                self.ninebotVehicleStatus.text = status
                self.ninebotVehicleStatus.textColor = readyForButton ? .systemGreen : .secondaryLabel
                self.ninebotVehicleStatus.font = readyForButton
                    ? .preferredFont(forTextStyle: .headline)
                    : .preferredFont(forTextStyle: .footnote)
                self.refreshNinebotQuickRePairButton()
            }
    }

    @objc private func ninebotVehicleAutoWakeChanged() {
        UserDefaults.standard.set(ninebotVehicleAutoWakeSwitch.isOn, forKey: ninebotVehicleProfileEnabledKey)
        refreshNinebotVehicleAutoWake()
        reloadVisibleSettings()
    }

    @discardableResult
    private func beginVehicleProjection() -> Bool {
        guard supportsNinebotVehicle, let ninebotVehicle, ninebotVehicle.garage.selected != nil else { return false }
        if !requestedVehicleProjection {
            requestedVehicleProjection = true
            ninebotVehicle.startProjection()
        }
        return true
    }

    private func stopVehicleProjection() {
        guard requestedVehicleProjection else { return }
        requestedVehicleProjection = false
        ninebotVehicle?.stopProjection()
    }

    private var localCarPlayAddress: String? {
        if outputMode == .niuBLE { return ReceiverConfiguration.bluetoothCarPlayAddress() }
        if outputMode == .niu {
            // NIU 热点/已配置网络必须按保存方式选择真实接口；手机热点下不能用 en0 代替。
            guard let address = niuPreflight.address else { return nil }
            return ReceiverConfiguration.isBindable(address) ? address : nil
        }
        let address = outputMode.usesInstrumentWiFi ? ReceiverConfiguration.wifiIPv4Address() : browserAddress
        guard let address else { return nil }
        return ReceiverConfiguration.isBindable(address) ? address : nil
    }

    private var niuPreflight: NiuLinkPreflight.Result {
        let link = NiuWifiLinkSettings.load()
        let target = niuProvisioningTarget(for: link.mode) ??
            link.resolution(for: link.mode,
                            transient: transientNiuAddress(for: link.mode))?.value ?? ""
        let candidates = ReceiverConfiguration.localIPv4Interfaces().map {
            NiuLocalLinkCandidate(interface: $0.name,
                                  address: $0.address,
                                  prefixLength: $0.prefixLength)
        }
        return NiuLinkPreflight.evaluate(mode: link.mode, target: target, candidates: candidates)
    }

    private var niuPreflightTargetProblem: String? {
        let link = NiuWifiLinkSettings.load()
        let target = niuProvisioningTarget(for: link.mode) ??
            link.resolution(for: link.mode,
                            transient: transientNiuAddress(for: link.mode))?.value ?? ""
        return NiuWifiLinkStartup.targetProblem(mode: link.mode, target: target)
    }

    private func niuLocalCandidates(for mode: NiuWifiLinkMode) -> [NiuLocalLinkCandidate] {
        let candidates = ReceiverConfiguration.localIPv4Interfaces().map {
            NiuLocalLinkCandidate(interface: $0.name, address: $0.address, prefixLength: $0.prefixLength)
        }
        return NiuLocalLinkPolicy.eligibleCandidates(candidates).filter {
            NiuLocalLinkPolicy.role(forInterface: $0.interface) == mode.localLinkRole
        }
    }

    /// Only an explicitly stored dashboard IP (manual field saved by the user)
    /// may serve as a fallback target; never derive a .1 gateway from the local IP.
    private func niuExplicitDashboardManualTarget() -> String? {
        guard let stored = UserDefaults.standard.object(forKey: NiuWifiLinkSettings.dashboardTargetKey) as? String else {
            return nil
        }
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func niuProvisioningTarget(for mode: NiuWifiLinkMode) -> String? {
        guard let target = niuProvisioningStartTarget, target.mode == mode,
              let source = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource,
              ObjectIdentifier(source as AnyObject) == target.sourceIdentity,
              source.projectionConnectionGeneration == target.generation,
              let setup = (source as? NiuProjectionSessionCoordinator)?.networkSetup ?? (source as? NiuAuthorizedNetworkSetup),
              setup.setupVehicleName == target.vehicle,
              setup.networkStatusRevision == target.revision,
              setup.supportsSetup(mode),
              NiuWiFiJoin.name(mode) == target.binding else { return nil }
        if mode == .instrumentWiFi {
            guard let adapter = setup as? NiuHotspotAdapter, adapter.dashboardTCPReady else { return nil }
            if adapter.dashboardServerIPv4 != target.address {
                // Only an explicitly saved manual target may replace a missing
                // vehicle-reported IP, and it must still pass the fresh local route check.
                guard adapter.dashboardServerIPv4 == nil,
                      let manual = niuExplicitDashboardManualTarget(),
                      manual == target.address,
                      NiuIPv4.isValid(manual),
                      let local = ReceiverConfiguration.wifiIPv4Address(),
                      local != manual,
                      NiuIPv4.sameSubnet(local, manual) else { return nil }
            }
        } else {
            let locals = niuLocalCandidates(for: mode).map(\.address)
            guard case .usable(let server) = NiuWiFiProjectionGate.validate(
                info: source.currentWiFiProjectionInfo(),
                providerReady: source.projectionInfoReady,
                generation: source.projectionConnectionGeneration,
                expectedGeneration: target.generation,
                mode: mode,
                localAddresses: locals), server == target.address else { return nil }
        }
        return target.address
    }

    private func isNiuProvisioningUIActive(_ presenter: UIViewController?) -> Bool {
        guard UIApplication.shared.applicationState == .active,
              let presenter, presenter.viewIfLoaded?.window != nil,
              settingsNavigation?.topViewController === presenter else { return false }
        return true
    }

    private func niuLocalNetworkMessage(timedOut: Bool) -> String {
        switch NiuWifiLinkSettings.load().mode {
        case .phoneHotspot:
            return timedOut
                ? CWL("未获得手机热点地址。iOS 不能自动创建本机热点；请在系统设置手动开启「个人热点」并让仪表加入后重试。")
                : CWL("正在等待手机热点分配地址。iOS 不能自动创建本机热点；请先在系统设置手动开启「个人热点」并让仪表加入。")
        case .joinedNetwork:
            return timedOut
                ? CWL("未获得已配置网络地址。请确认 iPhone 已加入该网络后重试。")
                : CWL("正在等待已配置网络分配地址。")
        case .wifiDirectP2P:
            return timedOut
                ? CWL("未获得直连网络地址。请先在系统设置连接仪表的直连网络后重试。")
                : CWL("正在等待已连接的直连网络分配地址。")
        case .instrumentWiFi:
            return timedOut
                ? CWL("未获得 Wi-Fi 地址。请连接正确的 Wi-Fi 后重试。")
                : CWL("正在等待仪表 Wi-Fi 分配 IP 地址…")
        }
    }

    private func refreshNetworkAddresses() {
        refreshBrowserAddressLabels()
    }

    /// 返回前台（例如从系统设置手动开/关个人热点回来）后重新校验路由，
    /// 旧的车端地址/临时地址/发现结果失效；保留手动个人热点，不创建热点。
    private func revalidateNiuRouteAfterForeground() {
        guard outputMode == .niu else { return }
        refreshNetworkAddresses()
        let link = NiuWifiLinkSettings.load()
        if transientNiuTarget != nil, transientNiuAddress(for: link.mode) == nil {
            transientNiuTarget = nil
            transientNiuSource = nil
            log(CWL("小牛投屏：回到前台后旧的车端地址已失效，请重新读取或手填。"))
        }
        if let local = localDashboard, dashboardLink(local.ip, local.mode) == nil {
            localDashboard = nil
            dashboardSearch?.stop()
            dashboardSearch = nil
        }
        if let target = niuProvisioningStartTarget,
           niuProvisioningTarget(for: target.mode) == nil {
            niuProvisioningStartTarget = nil
        }
        refreshNiuIdleStatus()
        guard running, link.mode == .phoneHotspot else { return }
        let current = localCarPlayAddress
        guard let previous = activeNiuLocalAddress else {
            activeNiuLocalAddress = current
            return
        }
        guard previous != current else { return }
        activeNiuLocalAddress = current
        if networkRestartCount < 2 {
            networkRestartCount += 1
            log(CWL("小牛投屏：回到前台后个人热点路由已变化，旧状态失效并重新连接（{1}/2）",
                    [String(networkRestartCount)]))
            restartCarPlay(reason: CWL("个人热点路由变化后重新校验本机地址"))
        } else {
            stop(keepVehicleNavigation: true)
            statusLabel.text = CWL("个人热点路由已变化，已停止投屏；请在系统设置重新开启个人热点后手动启动。")
            log(CWL("小牛投屏：个人热点路由仍变化或不可用，已停止自动重试，请手动启动。"))
            refreshNiuIdleStatus()
        }
    }

    private func niuSetupNote(_ message: String, title: String = CWL("车辆 Wi-Fi 配网")) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        (settingsNavigation?.topViewController ?? self).present(alert, animated: true)
    }

    private var niuWLANModelKey: String {
        let settings = NiuVideoSettings.load()
        let modelKey = settings.model?.rawValue ?? settings.preset.rawValue
        return modelKey + "\u{1F}" + (importedVehicle?.id ?? "native")
    }

    private func niuWLANScope(for mode: NiuWifiLinkMode) -> String? {
        guard let digest = NiuKqiCredentialVault.shared.boundPeerDigest(), !digest.isEmpty else { return nil }
        return NiuWLANHistory.scope(boundPeerDigest: digest, model: niuWLANModelKey, mode: mode)
    }

    private func recordNiuWLANSaved(ssid: String, mode: NiuWifiLinkMode) {
        let digest = NiuKqiCredentialVault.shared.boundPeerDigest()
        guard let scope = niuWLANScope(for: mode),
              let preset = WiFiPresetStore.presets().first(where: { $0.ssid == ssid }),
              NiuWLANHistory.canRecordSaved(mode: mode, boundPeerDigest: digest, ssid: ssid,
                                            presetExists: true,
                                            isTemporary: WiFiCredentials.isTemporary(for: ssid)) else { return }
        NiuWLANHistory.recordSaved(ssid: ssid, isOpen: preset.isOpen, scope: scope)
    }

    /// Mark confirmed only for a currently bound, explicitly saved preset that
    /// is installed for this bound vehicle/model/mode and on the current Wi-Fi.
    private func recordNiuWLANConfirmed(ssid: String?, mode: NiuWifiLinkMode,
                                        verifiedCurrentNetwork: Bool = false,
                                        submittedPassword: String? = nil) {
        guard let ssid, !ssid.isEmpty, mode == .instrumentWiFi || mode == .joinedNetwork,
              let scope = niuWLANScope(for: mode),
              let preset = WiFiPresetStore.presets().first(where: { $0.ssid == ssid }) else { return }
        if let submittedPassword {
            if preset.isOpen {
                guard submittedPassword.isEmpty else { return }
            } else {
                guard let saved = try? WiFiCredentials.password(for: ssid), saved == submittedPassword else { return }
            }
        }
        let digest = NiuKqiCredentialVault.shared.boundPeerDigest()
        let isOpen = preset.isOpen
        let temporary = WiFiCredentials.isTemporary(for: ssid)
        let boundSSID = NiuWiFiJoin.name(mode)
        let historyContains = NiuWLANHistory.entries(scope: scope).contains { $0.ssid == ssid }
        func allowed(_ currentNetworkSSID: String?) -> Bool {
            NiuWLANHistory.canRecordSuccess(mode: mode, boundPeerDigest: digest, ssid: ssid,
                                            presetExists: true, isTemporary: temporary,
                                            boundSSID: boundSSID,
                                            scopedHistoryContains: historyContains,
                                            currentNetworkSSID: currentNetworkSSID)
        }
        if verifiedCurrentNetwork {
            guard allowed(ssid) else { return }
            NiuWLANHistory.recordConfirmedSuccess(ssid: ssid, isOpen: isOpen, scope: scope)
            return
        }
        Task { @MainActor [weak self] in
            let current = await NEHotspotNetwork.fetchCurrent()
            guard let self, NiuWifiLinkSettings.load().mode == mode,
                  NiuWiFiJoin.name(mode) == ssid,
                  self.niuScopedJoinName(for: mode) == ssid,
                  let scopeNow = self.niuWLANScope(for: mode),
                  let presetNow = WiFiPresetStore.presets().first(where: { $0.ssid == ssid }),
                  NiuWLANHistory.canCommitConfirmedSuccess(scopeNow: scopeNow,
                                                           expectedScope: scope,
                                                           presetNowIsOpen: presetNow.isOpen,
                                                           expectedIsOpen: isOpen) else { return }
            if let submittedPassword {
                if presetNow.isOpen {
                    guard submittedPassword.isEmpty else { return }
                } else {
                    guard let saved = try? WiFiCredentials.password(for: ssid),
                          saved == submittedPassword else { return }
                }
            }
            guard NiuWLANHistory.canRecordSuccess(
                    mode: mode, boundPeerDigest: NiuKqiCredentialVault.shared.boundPeerDigest(),
                    ssid: ssid, presetExists: true,
                    isTemporary: WiFiCredentials.isTemporary(for: ssid),
                    boundSSID: NiuWiFiJoin.name(mode),
                    scopedHistoryContains: NiuWLANHistory.entries(scope: scopeNow).contains { $0.ssid == ssid },
                    currentNetworkSSID: current?.ssid) else { return }
            NiuWLANHistory.recordConfirmedSuccess(ssid: ssid, isOpen: presetNow.isOpen, scope: scopeNow)
        }
    }

    private func niuWLANHistoryEntries(for mode: NiuWifiLinkMode) -> [NiuWLANHistoryEntry] {
        guard let scope = niuWLANScope(for: mode) else { return [] }
        return NiuWLANHistory.entries(scope: scope)
    }

    /// A saved join choice is usable only for the current vehicle/model/mode
    /// scope; a legacy or foreign-vehicle binding is not silently reused.
    private func niuScopedJoinName(for mode: NiuWifiLinkMode) -> String? {
        guard let stored = NiuWiFiJoin.name(mode), !stored.isEmpty else { return nil }
        return niuWLANHistoryEntries(for: mode).contains { $0.ssid == stored } ? stored : nil
    }

    private func niuDashboardHistoryMatch(for mode: NiuWifiLinkMode) -> NiuDashboardHotspotMatch {
        guard mode == .instrumentWiFi else { return .none }
        var encrypted: [String] = []
        for preset in WiFiPresetStore.presets() where !preset.isOpen {
            if let password = try? WiFiCredentials.password(for: preset.ssid),
               (8...63).contains(password.utf8.count) {
                encrypted.append(preset.ssid)
            }
        }
        return NiuWLANHistory.matchDashboardHotspot(entries: niuWLANHistoryEntries(for: mode),
                                                     encryptedPresetSSIDs: encrypted)
    }

    private func clearNiuTransientAddress(cancelAutoJoin: Bool = false) {
        cancelDashboardSearch()
        transientNiuTarget = nil
        transientNiuSource = nil
        niuProvisioningStartTarget = nil
        if cancelAutoJoin { cancelNiuDashboardAutoJoin() }
    }

    private func logNiuBlocked(_ reason: NiuProvisioningBlockReason, mode: NiuWifiLinkMode? = nil) {
        let suffix = mode.map { " · " + $0.shortTitle } ?? ""
        ReceiverViewController.logNiuNetworkSetup("蓝牙配网：受阻（\(reason.logLabel)）\(suffix)")
    }

    private func niuBlockReason(for state: NiuProvisioningHelpState) -> NiuProvisioningBlockReason? {
        switch state {
        case .connecting, .enablingNotifications, .authorizing, .waitingForNetwork:
            return nil
        case .ready:
            return nil
        case .notSignedIn:
            return .notAuthorized
        case .noBluetoothSelected:
            return .vehicleMismatch
        case .bluetoothUnavailable:
            return .notConnected
        case .unsupportedVehicle:
            return .capabilityUnknown
        case .busy:
            return .navigationBusy
        case .cancelled:
            return .cancelled
        case .timedOut:
            return .timedOut
        case .failed:
            return .failed
        }
    }

    private func applyNiuWLANFallback(failedSSID: String, mode: NiuWifiLinkMode, reason: String) -> Bool {
        guard mode == .instrumentWiFi || mode == .joinedNetwork else { return false }
        let entries = niuWLANHistoryEntries(for: mode)
        let fallback = NiuWLANHistory.fallback(entries: entries, failedSSID: failedSSID) { entry in
            guard let preset = WiFiPresetStore.presets().first(where: { $0.ssid == entry.ssid }),
                  preset.isOpen == entry.isOpen, !preset.isOpen,
                  let password = try? WiFiCredentials.password(for: preset.ssid) else { return false }
            return (8...63).contains(password.utf8.count)
        }
        switch fallback {
        case .restored(let ssid):
            NiuWiFiJoin.bind(ssid, to: mode)
            clearNiuTransientAddress(cancelAutoJoin: true)
            reloadVisibleSettings()
            statusLabel.text = reason + CWL("已恢复有效的本地选择，未静默重新下发；请核对后手动再次启动。")
            log(CWL("小牛投屏：") + reason + CWL("已恢复本地选择，未静默重发。"))
        case .manualRetry:
            statusLabel.text = reason + CWL("没有可回退的有效本地选择，请手动重试或重新选择网络。")
            log(CWL("小牛投屏：") + reason + CWL("需要手动重试。"))
        }
        return true
    }

    private func manageNiuWLANHistory() {
        guard !running, !waitingForNetwork else { return }
        let mode = NiuWifiLinkMode.joinedNetwork
        let host = settingsNavigation?.topViewController ?? self
        guard let scope = niuWLANScope(for: mode) else {
            niuSetupNote(CWL("当前未绑定车辆凭据，无法读取本车已配置网络历史；不会修改车端。"), title: CWL("本车 WLAN 历史"))
            return
        }
        let entries = NiuWLANHistory.entries(scope: scope)
        guard !entries.isEmpty else {
            niuSetupNote(CWL("本车/本型号暂无已配置网络历史。仅本机记录，不修改车端。"), title: CWL("本车 WLAN 历史"))
            return
        }
        let alert = UIAlertController(title: CWL("本车 WLAN 历史"),
            message: CWL("仅删除或清空本机当前车辆/型号/模式的历史与本地绑定，不删除 Wi-Fi 预设或密码，也不修改车端。"),
            preferredStyle: .actionSheet)
        for entry in entries {
            let suffix = entry.confirmedSuccess ? CWL(" · 已确认成功") : CWL(" · 已保存")
            alert.addAction(UIAlertAction(title: CWL("删除：") + entry.ssid + suffix, style: .destructive) { [weak self] _ in
                self?.removeNiuWLANHistory(ssid: entry.ssid, mode: mode)
            })
        }
        alert.addAction(UIAlertAction(title: CWL("清空本车已配置网络历史"), style: .destructive) { [weak self] _ in
            self?.clearNiuWLANHistory(mode: mode)
        })
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        if let popover = alert.popoverPresentationController {
            popover.sourceView = host.view
            popover.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        host.present(alert, animated: true)
    }

    private func removeNiuWLANHistory(ssid: String, mode: NiuWifiLinkMode) {
        guard mode == .joinedNetwork, let scope = niuWLANScope(for: mode) else { return }
        NiuWLANHistory.remove(ssid: ssid, scope: scope)
        if NiuWiFiJoin.name(mode) == ssid {
            NiuWiFiJoin.bind(nil, to: mode)
            clearNiuTransientAddress(cancelAutoJoin: true)
        }
        reloadVisibleSettings()
        log(CWL("小牛投屏：已删除本车已配置网络本地历史（仅本机，未修改车端）。"))
    }

    private func clearNiuWLANHistory(mode: NiuWifiLinkMode) {
        guard mode == .joinedNetwork, let scope = niuWLANScope(for: mode) else { return }
        let entries = NiuWLANHistory.entries(scope: scope)
        NiuWLANHistory.clear(scope: scope)
        if let bound = NiuWiFiJoin.name(mode), entries.contains(where: { $0.ssid == bound }) {
            NiuWiFiJoin.bind(nil, to: mode)
            clearNiuTransientAddress(cancelAutoJoin: true)
        }
        reloadVisibleSettings()
        log(CWL("小牛投屏：已清空本车已配置网络本地历史（仅本机，未修改车端）。"))
    }

    private func niuDashboardPresetSnapshot(for mode: NiuWifiLinkMode) -> (NiuWiFiJoin.DashboardJoinAvailability, String?) {
        guard mode == .instrumentWiFi, let ssid = niuScopedJoinName(for: mode) else { return (.unbound, nil) }
        let preset = WiFiPresetStore.presets().first(where: { $0.ssid.utf8.elementsEqual(ssid.utf8) })
        let password = preset.flatMap { item -> String? in
            guard !item.isOpen, let value = try? WiFiCredentials.password(for: item.ssid),
                  (8...63).contains(value.utf8.count) else { return nil }
            return value
        }
        return (NiuWiFiJoin.dashboardJoinAvailability(
            ssid: ssid, exists: preset != nil, isOpen: preset?.isOpen == true, password: password
        ), password)
    }

    private func cancelNiuDashboardAutoJoin() {
        niuDashboardJoinRequest = nil
        niuDashboardJoinTask?.cancel()
        niuDashboardJoinTask = nil
    }

    /// Fixed, redacted labels for the shared Bluetooth diagnostic log.
    private static func niuNetworkReplyLogLabel(_ reply: NiuNetworkReply) -> String {
        switch reply {
        case .dashboardReady: return "DashboardReady"
        case .dashboardRequested: return "DashboardRequested"
        case .observing: return "Observing"
        case .reusing: return "Reusing"
        case .channelOccupied: return "ChannelOccupied"
        case .bluetoothOccupied: return "BluetoothOccupied"
        case .statusCode(let code): return "StatusCode=\(code)"
        case .abnormal(let code): return "Abnormal=\(code)"
        case .accepted: return "Accepted"
        case .rejected: return "Rejected"
        }
    }

    private static func logNiuNetworkSetup(_ text: String) {
        NiuBluetoothViewController.recordDiagnosticEvent(.photoStage(text))
    }

    /// Starts a fresh diagnostic session. Any previous unfinished report stays
    /// untouched in the log and can never be extended by the new callbacks.
    private func startNiuSetupDiagnostic(mode: NiuWifiLinkMode,
                                         at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> UUID {
        let diagnostic = NiuWiFiSetupDiagnostic(mode: mode, startedAt: now)
        niuSetupDiagnostic = diagnostic
        return diagnostic.token
    }

    private func activeNiuSetupDiagnosticToken(for mode: NiuWifiLinkMode? = nil) -> UUID? {
        guard let diagnostic = niuSetupDiagnostic, !diagnostic.isFinished else { return nil }
        if let mode, diagnostic.mode != mode { return nil }
        return diagnostic.token
    }

    private func beginOrReuseNiuSubmissionDiagnostic(mode: NiuWifiLinkMode,
                                                     at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> UUID {
        if let current = niuSetupDiagnostic, !current.isFinished, current.mode == mode {
            let token = current.token
            updateNiuSetupDiagnostic(token: token, at: now) { diagnostic in
                diagnostic.begin(.configurationSubmission, at: now)
            }
            return token
        }
        let token = startNiuSetupDiagnostic(mode: mode, at: now)
        updateNiuSetupDiagnostic(token: token, at: now) { diagnostic in
            // Already-authorized submission skips Bluetooth prep and authorization.
            diagnostic.skip(.bluetoothPreparation)
            diagnostic.skip(.authorization)
            diagnostic.begin(.configurationSubmission, at: now)
        }
        return token
    }

    @discardableResult
    private func updateNiuSetupDiagnostic(token: UUID,
                                          at now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                                          _ body: (inout NiuWiFiSetupDiagnostic) -> Void) -> Bool {
        guard var diagnostic = niuSetupDiagnostic, diagnostic.token == token else { return false }
        let before = diagnostic
        body(&diagnostic)
        guard diagnostic != before else { return false }
        niuSetupDiagnostic = diagnostic
        let line = diagnostic.summary(at: now)
        ReceiverViewController.logNiuNetworkSetup(line)
        log(line)
        return true
    }

    private func failActiveNiuSetupDiagnostic(token: UUID?,
                                              stage: NiuWiFiSetupDiagnosticStage? = nil,
                                              detail: String,
                                              at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard var diagnostic = niuSetupDiagnostic, !diagnostic.isFinished else { return }
        if let token, diagnostic.token != token { return }
        let target = stage ?? diagnostic.entries.last(where: { $0.endedAt == nil })?.stage ?? .bluetoothPreparation
        diagnostic.fail(target, detail: detail, at: now)
        niuSetupDiagnostic = diagnostic
        let line = diagnostic.summary(at: now)
        ReceiverViewController.logNiuNetworkSetup(line)
        log(line)
    }

    private func cancelActiveNiuSetupDiagnostic(token: UUID? = nil,
                                                stage: NiuWiFiSetupDiagnosticStage? = nil,
                                                detail: String,
                                                at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard var diagnostic = niuSetupDiagnostic, !diagnostic.isFinished else { return }
        if let token, diagnostic.token != token { return }
        diagnostic.cancel(at: now, stage: stage, detail: detail)
        niuSetupDiagnostic = diagnostic
        let line = diagnostic.summary(at: now)
        ReceiverViewController.logNiuNetworkSetup(line)
        log(line)
    }

    /// Responds only to dedicated redacted events from the actual NIU TCP
    /// output session. The Wi-Fi diagnostic token is captured when that session
    /// starts, and every later event must match that same local session UUID.
    @objc private func niuOutputDiagnosticEvent(_ notification: Notification) {
        guard let info = notification.userInfo,
              let rawKind = info[NiuOutput.diagnosticKindKey] as? String,
              let kind = NiuOutputDiagnosticKind(rawValue: rawKind),
              let rawSession = info[NiuOutput.diagnosticSessionKey] as? String,
              let sessionID = UUID(uuidString: rawSession) else { return }
        switch kind {
        case .sessionStarted:
            guard running, outputMode == .niu else { return }
            niuOutputSessionID = sessionID
            let mode = NiuWifiLinkSettings.load().mode
            niuOutputDiagnosticToken = activeNiuSetupDiagnosticToken(for: mode)
        case .tcpConnected:
            guard sessionID == niuOutputSessionID,
                  let token = niuOutputDiagnosticToken else { return }
            let now = ProcessInfo.processInfo.systemUptime
            updateNiuSetupDiagnostic(token: token, at: now) { diagnostic in
                diagnostic.complete(.networkJoin, at: now)
                diagnostic.complete(.tcp, at: now)
                diagnostic.begin(.firstFrame, at: now)
                diagnostic.pending(.firstFrame, detail: "等待首帧写入", at: now)
            }
        case .firstFrameWritten:
            guard sessionID == niuOutputSessionID,
                  let token = niuOutputDiagnosticToken else { return }
            let now = ProcessInfo.processInfo.systemUptime
            updateNiuSetupDiagnostic(token: token, at: now) { diagnostic in
                diagnostic.complete(.networkJoin, at: now)
                diagnostic.complete(.tcp, at: now)
                diagnostic.noteFirstFrameWritten(at: now)
            }
            if running, outputMode == .niu {
                updateNiuStatus(CWL("小牛 TCP 首帧已写入，实车画面待确认"))
            }
        case .firstFrameFailed:
            guard sessionID == niuOutputSessionID,
                  let token = niuOutputDiagnosticToken else { return }
            failActiveNiuSetupDiagnostic(token: token,
                                         stage: .firstFrame,
                                         detail: "启动或首帧未确认")
        case .stoppedWithoutRecovery:
            guard sessionID == niuOutputSessionID,
                  let token = niuOutputDiagnosticToken else { return }
            let tcpDone: Bool
            if let diagnostic = niuSetupDiagnostic {
                tcpDone = diagnostic.entries.contains {
                    $0.stage == .tcp && $0.status == .confirmed
                }
            } else {
                tcpDone = false
            }
            failActiveNiuSetupDiagnostic(token: token,
                                         stage: tcpDone ? .firstFrame : .tcp,
                                         detail: "网络或仪表未恢复")
        }
    }

    private func startNiuDashboardAutoJoin(
        ssid: String,
        password: String,
        live: @escaping @MainActor () -> Bool,
        onStatus: @escaping @MainActor (String) -> Void,
        completion: @escaping @MainActor (Bool, String) -> Void
    ) {
        cancelNiuDashboardAutoJoin()
        let diagnosticToken = activeNiuSetupDiagnosticToken()
        if let diagnosticToken {
            updateNiuSetupDiagnostic(token: diagnosticToken,
                                     at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                let now = ProcessInfo.processInfo.systemUptime
                diagnostic.begin(.networkJoin, at: now)
                diagnostic.pending(.networkJoin, detail: "正在加入绑定热点", at: now)
            }
        }
        let request = UUID()
        niuDashboardJoinRequest = request
        let config = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        config.joinOnce = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 40) { [weak self] in
            guard let self, self.niuDashboardJoinRequest == request else { return }
            self.cancelNiuDashboardAutoJoin()
            ReceiverViewController.logNiuNetworkSetup("蓝牙配网：超时（自动加入）")
            if let diagnosticToken {
                self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                  stage: .networkJoin,
                                                  detail: "自动加入热点超时")
            }
            completion(false, CWL("自动加入超时，未确认已加入目标 Wi-Fi。"))
        }
        niuDashboardJoinTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.niuDashboardJoinRequest == request else { return }
            do {
                let current = await NEHotspotNetwork.fetchCurrent()
                guard !Task.isCancelled, self.niuDashboardJoinRequest == request, live() else {
                    if self.niuDashboardJoinRequest == request {
                        self.cancelNiuDashboardAutoJoin()
                        ReceiverViewController.logNiuNetworkSetup("蓝牙配网：取消（会话或预设已变化）")
                        if let diagnosticToken {
                            self.cancelActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                stage: .networkJoin,
                                                                detail: "会话或绑定变化")
                        }
                        completion(false, CWL("车辆会话、连接方式或预设绑定已变化，已取消自动入网。"))
                    }
                    return
                }
                if current?.ssid.utf8.elementsEqual(ssid.utf8) != true {
                    try await NEHotspotConfigurationManager.shared.apply(config)
                }
            } catch {
                guard !Task.isCancelled, self.niuDashboardJoinRequest == request else { return }
                if (error as NSError).code != NEHotspotConfigurationError.alreadyAssociated.rawValue {
                    self.cancelNiuDashboardAutoJoin()
                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：失败（系统未加入热点）")
                    if let diagnosticToken {
                        self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                          stage: .networkJoin,
                                                          detail: "系统未加入目标热点")
                    }
                    completion(false, CWL("系统未加入绑定的仪表热点，请核对预设、系统确认和热点权限。"))
                    return
                }
            }
            guard !Task.isCancelled, self.niuDashboardJoinRequest == request, live() else {
                if self.niuDashboardJoinRequest == request {
                    self.cancelNiuDashboardAutoJoin()
                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：取消（会话或预设已变化）")
                    if let diagnosticToken {
                        self.cancelActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                            stage: .networkJoin,
                                                            detail: "会话或绑定变化")
                    }
                    completion(false, CWL("车辆会话、连接方式或预设绑定已变化，已取消自动入网。"))
                }
                return
            }
            onStatus(CWL("正在核对目标 Wi-Fi 和本机地址…"))
            var confirmation = NiuWiFiJoin.Confirmation(ssid: ssid)
            for _ in 0..<80 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, self.niuDashboardJoinRequest == request else { return }
                guard live() else {
                    self.cancelNiuDashboardAutoJoin()
                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：取消（会话或预设已变化）")
                    if let diagnosticToken {
                        self.cancelActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                            stage: .address,
                                                            detail: "会话或绑定变化")
                    }
                    completion(false, CWL("车辆会话、连接方式或预设绑定已变化，已取消自动入网。"))
                    return
                }
                let network = await NEHotspotNetwork.fetchCurrent()
                guard !Task.isCancelled, self.niuDashboardJoinRequest == request else { return }
                guard live() else {
                    self.cancelNiuDashboardAutoJoin()
                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：取消（会话或预设已变化）")
                    if let diagnosticToken {
                        self.cancelActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                            stage: .address,
                                                            detail: "会话或绑定变化")
                    }
                    completion(false, CWL("车辆会话、连接方式或预设绑定已变化，已取消自动入网。"))
                    return
                }
                let local = ReceiverConfiguration.wifiIPv4Address()
                guard confirmation.observe(network: network?.ssid, local: local),
                      UIApplication.shared.applicationState == .active else { continue }
                self.niuDashboardJoinRequest = nil
                self.niuDashboardJoinTask = nil
                ReceiverViewController.logNiuNetworkSetup("蓝牙配网：成功（已确认加入仪表热点预设）")
                if let diagnosticToken {
                    self.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                  at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                        let now = ProcessInfo.processInfo.systemUptime
                        diagnostic.complete(.networkJoin, at: now)
                        diagnostic.complete(.address, at: now)
                    }
                }
                completion(true, CWL("已确认加入仪表热点「{1}」，未自动启动 CarPlay。", [ssid]))
                return
            }
            guard !Task.isCancelled, self.niuDashboardJoinRequest == request else { return }
            self.cancelNiuDashboardAutoJoin()
            ReceiverViewController.logNiuNetworkSetup("蓝牙配网：失败（未确认热点或本机 IPv4）")
            if let diagnosticToken {
                self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                  stage: .address,
                                                  detail: "未确认热点或本机 IPv4")
            }
            completion(false, CWL("未能确认目标 Wi-Fi 或有效本机 IPv4，未自动启动 CarPlay。"))
        }
    }

    private func configureNiuNetwork(scanned: NiuNetworkProfile? = nil,
                                     confirmedAction: NiuProvisioningConfirmedAction? = nil) {
        guard !running, !waitingForNetwork else { return }
        niuProvisioningDispatchSnapshot = nil
        let mode = selectedNiuLinkMode
        guard mode != .wifiDirectP2P else {
            logNiuBlocked(.capabilityUnknown, mode: mode)
            niuSetupNote(CWL("直连模式不向车辆发送密码。请先连接仪表开放的兼容网络。"))
            return
        }
        let targetResolution = niuResolveProvisioningTarget()
        if case .conflict(let selectedName, _, let currentName, _) = targetResolution {
            logNiuBlocked(.vehicleMismatch, mode: mode)
            niuSetupNote(CWL("当前车辆「{1}」已精确绑定其他蓝牙预设，与已选「{2}」不一致。请先在「蓝牙预设」切换到当前车辆；未发起配网或发送密码。", [currentName, selectedName]))
            return
        }
        niuProvisioningStartToken = nil
        niuProvisioningStartTarget = nil
        let source = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource
        let setup = (source as? NiuProjectionSessionCoordinator)?.networkSetup ?? (source as? NiuAuthorizedNetworkSetup)
        if let adapter = setup as? NiuHotspotAdapter, adapter.isNavigationBusy {
            logNiuBlocked(.navigationBusy, mode: mode)
            niuSetupNote(NiuProvisioningHelpState.busy.message)
            return
        }
        let hasAuthorizedSession: Bool = {
            guard let source, let setup, source.projectionConnectionGeneration > 0,
                  setup.supportsSetup(mode), !setup.setupVehicleName.isEmpty else { return false }
            return true
        }()
        if confirmedAction != nil && !hasAuthorizedSession {
            logNiuBlocked(.notAuthorized, mode: mode)
            niuSetupNote(NiuProvisioningHelpState.unsupportedVehicle.message)
            return
        }
        let attempt: NiuNetworkSetupAttempt? = hasAuthorizedSession && source != nil && setup != nil
            ? NiuNetworkSetupAttempt(mode: mode, generation: source!.projectionConnectionGeneration) : nil
        let dashboard = mode == .instrumentWiFi
        let prefill: NiuProvisioningDraft = {
            guard !dashboard else {
                return NiuProvisioningDraft.prefill(mode: mode, boundSSID: nil, boundPassword: nil)
            }
            let bound = niuScopedJoinName(for: mode)
            let boundPassword = bound.flatMap { try? WiFiCredentials.password(for: $0) }
            return NiuProvisioningDraft.prefill(mode: mode, boundSSID: bound, boundPassword: boundPassword)
        }()
        let vehicle = setup?.setupVehicleName ?? NiuKqiCredentialVault.shared.selectedVehicle() ?? CWL("未登录小牛车辆")
        let instruction = mode == .phoneHotspot ? CWL("停车后开启手机热点，核对车辆与热点名称。")
            : CWL("请先让手机加入目标 Wi-Fi，并核对车辆与网络名称。")
        let dashboardBound = dashboard ? niuDashboardPresetSnapshot(for: mode)
            : (NiuWiFiJoin.DashboardJoinAvailability.unbound, nil)
        let dashboardAvailability = dashboardBound.0
        let startOptionNotice = CWL("「配网后启动投屏」仅本次生效且默认关闭：只有配网被明确接受、新状态/TCP/地址/本机路由均就绪且界面与会话未变化时，才沿用正常入口启动一次；不会接管已有投屏。")
        let dashboardNotice: String
        if dashboard {
            switch dashboardAvailability {
            case .ready(let ssid):
                dashboardNotice = CWL("已绑定预设「{1}」。选择「请求并加入」后，仅在该请求被确认并收到新 TCP 就绪状态时自动加入，不发送密码。", [ssid]) + "\n" + startOptionNotice
            case .missingPassword(let ssid):
                dashboardNotice = CWL("已绑定预设「{1}」，但缺少可用密码，无法自动加入。请先配置或重新保存预设，或仅请求热点。", [ssid]) + "\n" + startOptionNotice
            case .deleted:
                dashboardNotice = CWL("绑定的仪表热点预设已删除，无法自动加入。请先扫码或手填绑定/配置 Wi-Fi 预设，或仅请求热点。") + "\n" + startOptionNotice
            case .unbound:
                let historyHint: String
                switch niuDashboardHistoryMatch(for: mode) {
                case .unique:
                    historyHint = CWL("本车/本型号有已保存的仪表热点候选，但尚未明确绑定；请在「启动时加入 Wi-Fi」选择、扫码或手填，不会自动选择或加入。")
                case .multiple(let candidates):
                    historyHint = CWL("本车/本型号有 {1} 个已保存的候选，无法确定目标；请明确选择其一、扫码或手填。", [String(candidates.count)])
                case .none:
                    historyHint = CWL("尚未绑定此车型的仪表热点预设。首次使用可先扫码或手填绑定/配置 Wi-Fi 预设，或仅请求热点。")
                }
                dashboardNotice = historyHint + "\n" + startOptionNotice
            }
        } else {
            let prefillNote = prefill.prefilledFromSavedPreset
                ? CWL("已从本机保存的 Wi-Fi 预设预填名称和密码；仅在本次界面临时使用，不新建或改写预设、不写日志。")
                : CWL("可直接手填、扫码或从本机预设填入；表单内容仅本次界面临时使用，不写入预设、不写日志。")
            dashboardNotice = instruction + "\n" + prefillNote + "\n" +
                CWL("确认后仅提交一次，不保存密码。配网数据未做应用层加密，建议使用临时密码。") + "\n" + startOptionNotice
        }
        let helpNote: String
        if hasAuthorizedSession {
            if case .target(let name, let digest, _, let matched) = targetResolution,
               let summary = niuPresetVehicleIdentity()?.summary {
                let evidence = networkBluetooth?.networkProvisioningEvidence(matches: setup)
                let capability = evidence.map {
                    NiuProvisioningCapabilityPolicy.modeSupported(
                        mode: mode, flags: summary.flags,
                        sessionProtocolVersion: $0.protocolVersion,
                        credentialProtocolVersion: summary.protocolVersion)
                } ?? false
                let sameDevice = evidence?.peerDigest == digest
                let display = NiuProvisioningCapabilityPolicy.display(
                    flags: summary.flags, mode: mode,
                    verifiedAuthorized: evidence != nil,
                    sameDeviceBound: matched && summary.boundPeerDigest == digest && sameDevice,
                    modeSupported: capability)
                helpNote = CWL("当前车辆已授权（{1}）。确认后仍会核验当前设备、账户车辆、模式能力与会话；沿用现有配网路径或改用「查找已联网仪表 IP」。", [display.tags]) +
                    " " + name
            } else {
                helpNote = NiuProvisioningHelpState.noBluetoothSelected.message
            }
        } else if source != nil && source?.projectionConnectionGeneration ?? 0 > 0 {
            helpNote = NiuProvisioningHelpState.unsupportedVehicle.message
        } else if (NiuKqiCredentialVault.shared.selectedVehicle() ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            helpNote = NiuProvisioningHelpState.notSignedIn.message
        } else if case .target(let name, let digest, let targetSource, _) = targetResolution {
            if targetSource == .boundCurrentVehicle {
                helpNote = CWL("未选择蓝牙预设，本次将仅自动使用当前车辆精确绑定的蓝牙「{1}」（…\(digest.suffix(6))）；不会更改图片投屏默认预设，也不会连接其他设备。", [name])
            } else {
                helpNote = CWL("确认后只连接已选择的蓝牙仪表「{1}」，完成服务匹配、开启通知和车辆授权后继续本次配网；不会连接附近其他设备。", [name])
            }
        } else {
            helpNote = NiuProvisioningHelpState.noBluetoothSelected.message
        }
        let fullNotice = helpNote + "\n" + dashboardNotice
        let dialog = UIAlertController(title: mode.shortTitle + " · " + vehicle, message: fullNotice, preferredStyle: .alert)
        if !dashboard {
            dialog.addTextField { field in
                field.placeholder = CWL("网络名称")
                field.autocorrectionType = .no
                field.autocapitalizationType = .none
                field.text = scanned?.ssid ?? prefill.ssid
            }
            dialog.addTextField { field in
                field.placeholder = CWL("WPA2 密码")
                field.isSecureTextEntry = true
                field.text = scanned?.password ?? prefill.password
            }
            let initialSSID = scanned?.ssid ?? prefill.ssid
            if let ssidField = dialog.textFields?.first, let passwordField = dialog.textFields?.last {
                ssidField.addAction(UIAction { [weak ssidField, weak passwordField] _ in
                    guard (ssidField?.text ?? "") != initialSSID else { return }
                    passwordField?.text = ""
                }, for: .editingChanged)
            }
            #if !targetEnvironment(macCatalyst)
            if DataScannerViewController.isSupported {
                dialog.addAction(UIAlertAction(title: CWL("从 Wi-Fi 二维码填入"), style: .default) { [weak self] _ in
                    self?.scanNiuNetwork(mode) { [weak self] profile in
                        guard let self, self.selectedNiuLinkMode == mode else { return }
                        if let source, let setup, let attempt {
                            guard NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === source,
                                  source.projectionConnectionGeneration == attempt.generation,
                                  setup.setupVehicleName == vehicle, setup.supportsSetup(mode) else { return }
                        }
                        self.configureNiuNetwork(scanned: profile)
                    }
                })
            }
            #endif
            if mode == .joinedNetwork || mode == .phoneHotspot {
                if !WiFiPresetStore.presets().filter({ !$0.isOpen }).isEmpty {
                    dialog.addAction(UIAlertAction(title: CWL("从本机预设填入…"), style: .default) { [weak self] _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                            self?.chooseNiuLocalPresetFill(mode)
                        }
                    })
                }
            }
            if mode == .joinedNetwork {
                dialog.addAction(UIAlertAction(title: CWL("读取当前 Wi-Fi 名称"), style: .default) { [weak self] _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                        self?.fillCurrentNiuWiFiName(mode)
                    }
                })
            }
        }
        dialog.addAction(UIAlertAction(title: CWL("取消"), style: .cancel) { _ in
            ReceiverViewController.logNiuNetworkSetup("蓝牙配网：取消（未发起）")
        })
        func submit(profileOverride: NiuNetworkProfile? = nil, autoJoinPreset: Bool, joinSsid: String?,
                    startAfterProvisioning: Bool = false, dialog: UIAlertController) {
            let profile = dashboard ? nil : (profileOverride ?? NiuNetworkProfile(ssid: dialog.textFields?.first?.text ?? "",
                                                                                  password: dialog.textFields?.last?.text ?? ""))
            dialog.textFields?.last?.text = ""
            let submitResolution = niuResolveProvisioningTarget()
            if case .conflict(let selectedName, _, let currentName, _) = submitResolution {
                logNiuBlocked(.vehicleMismatch, mode: mode)
                niuSetupNote(CWL("当前车辆「{1}」已精确绑定其他蓝牙预设，与已选「{2}」不一致。请先在「蓝牙预设」切换到当前车辆；未发起配网或发送密码。", [currentName, selectedName]))
                return
            }
            let submitTarget: (name: String, digest: String, automatic: Bool)?
            switch submitResolution {
            case .target(let name, let digest, let targetSource, _):
                submitTarget = (name, digest, targetSource == .boundCurrentVehicle)
            default:
                submitTarget = nil
            }
            let presenter = settingsNavigation?.topViewController ?? self
            let bindingSnapshot = NiuWiFiJoin.name(mode)
            let modelSnapshot = headUnitOutput.selectedTitle
            let importedVehicleSnapshot = importedVehicle?.id
            guard let source, let setup, let attempt else {
                guard confirmedAction == nil else {
                    niuSetupNote(NiuProvisioningHelpState.unsupportedVehicle.message)
                    return
                }
                if !dashboard, profile?.valid != true {
                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：未发起（参数无效）")
                    self.niuSetupNote(CWL("名称需 1–32 字节，WPA2 密码需 8–63 个可打印 ASCII 字符。"))
                    return
                }
                if dashboard, autoJoinPreset, let joinSsid {
                    let current = niuDashboardPresetSnapshot(for: mode)
                    if case .ready(let bound) = current.0, bound.utf8.elementsEqual(joinSsid.utf8),
                       current.1 != nil,
                       NiuWiFiJoin.automaticJoinAllowed(
                        requested: true, requestedSSID: joinSsid,
                        currentBinding: NiuWiFiJoin.name(mode), boundSSID: bound,
                        presetExists: true, isOpen: false, passwordValid: true,
                        requestConfirmed: true, tcpReady: true, live: true
                       ) {
                        // valid dashboard preset for later request-and-join
                    } else {
                        self.niuSetupNote(CWL("绑定的仪表热点预设已变更或缺少可用密码，未请求加入。"))
                        return
                    }
                }
                let action = NiuProvisioningConfirmedAction(profile: profile,
                                                           autoJoinPreset: autoJoinPreset,
                                                           joinSSID: joinSsid,
                                                           startAfterProvisioning: startAfterProvisioning,
                                                           targetName: submitTarget?.name ?? "",
                                                           targetDigest: submitTarget?.digest ?? "",
                                                           targetIsAutomatic: submitTarget?.automatic ?? false)
                self.runAfterNiuAlertDismiss(attempts: 24) { [weak self] in
                    self?.beginNiuProvisioningAutoAuth(action: action, mode: mode,
                                                       bindingSnapshot: bindingSnapshot,
                                                       modelSnapshot: modelSnapshot,
                                                       importedVehicleSnapshot: importedVehicleSnapshot)
                }
                return
            }
            @MainActor func live(_ owner: ReceiverViewController) -> Bool {
                let current = (source as? NiuProjectionSessionCoordinator)?.networkSetup ?? (source as? NiuAuthorizedNetworkSetup)
                return owner.outputMode == .niu && !owner.running && !owner.waitingForNetwork &&
                    owner.selectedNiuLinkMode == mode &&
                    (!startAfterProvisioning || owner.modeControl.selectedSegmentIndex == 1) &&
                    owner.headUnitOutput.selectedTitle == modelSnapshot &&
                    owner.importedVehicle?.id == importedVehicleSnapshot &&
                    owner.settingsNavigation != nil &&
                    NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === source &&
                    source.projectionConnectionGeneration == attempt.generation &&
                    current === setup && setup.setupVehicleName == vehicle &&
                    NiuWiFiJoin.name(mode) == bindingSnapshot
            }
            guard live(self), setup.supportsSetup(mode) else {
                logNiuBlocked(.sessionChanged, mode: mode)
                ReceiverViewController.logNiuNetworkSetup("蓝牙配网：未发起（会话或模式已变化）")
                self.niuSetupNote(CWL("车辆或连接方式已变化，请重新选择。"))
                return
            }
            guard let target = submitTarget, let summary = niuPresetVehicleIdentity()?.summary,
                  summary.label == vehicle, setup.setupVehicleName == summary.label else {
                logNiuBlocked(submitTarget == nil ? .notAuthorized : .vehicleMismatch, mode: mode)
                self.niuSetupNote(submitTarget == nil
                    ? NiuProvisioningHelpState.noBluetoothSelected.message
                    : NiuProvisioningSendBlock.accountChanged.message)
                return
            }
            let snapshot = NiuProvisioningDispatchSnapshot(
                mode: mode, accountVehicle: summary.label,
                targetName: target.name, targetDigest: target.digest,
                targetIsAutomatic: target.automatic,
                sessionGeneration: attempt.generation, userConfirmed: true)
            self.niuProvisioningDispatchSnapshot = snapshot
            if let block = self.niuProvisioningSendBlock(mode: mode,
                                                         expectedGeneration: attempt.generation,
                                                         gate: nil) {
                self.niuProvisioningDispatchSnapshot = nil
                ReceiverViewController.logNiuNetworkSetup("蓝牙配网：未发起（发送前核验未通过）")
                self.niuSetupNote(block.message)
                return
            }
            guard let request = attempt.request(profile, active: source.projectionConnectionGeneration) else {
                ReceiverViewController.logNiuNetworkSetup("蓝牙配网：未发起（参数无效或会话已变化）")
                self.niuSetupNote(CWL("名称需 1–32 字节，WPA2 密码需 8–63 个可打印 ASCII 字符。"))
                return
            }
            var joinPasswordSnapshot: String?
            if dashboard, autoJoinPreset, let joinSsid {
                let current = niuDashboardPresetSnapshot(for: mode)
                if case .ready(let bound) = current.0, bound.utf8.elementsEqual(joinSsid.utf8),
                   let password = current.1,
                   NiuWiFiJoin.automaticJoinAllowed(
                    requested: true, requestedSSID: joinSsid,
                    currentBinding: NiuWiFiJoin.name(mode), boundSSID: bound,
                    presetExists: true, isOpen: false, passwordValid: true,
                    requestConfirmed: true, tcpReady: true, live: true
                   ) {
                    joinPasswordSnapshot = password
                } else {
                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：未发起（预设不可用）")
                    self.niuSetupNote(CWL("绑定的仪表热点预设已变更或缺少可用密码，未请求加入。"))
                    return
                }
            }
            let joinLabel = (dashboard ? (autoJoinPreset ? "请求并加入" : "仅请求") : "提交")
                + (startAfterProvisioning ? "并配网后启动投屏" : "")
            ReceiverViewController.logNiuNetworkSetup("蓝牙配网：发起（\(joinLabel)）")
            let diagnosticToken = beginOrReuseNiuSubmissionDiagnostic(mode: mode)
            let progress = UIAlertController(title: CWL("车辆 Wi-Fi 配网"),
                message: startAfterProvisioning ? CWL("等待车辆确认…配网成功且就绪后将仅本次启动投屏") : CWL("等待车辆确认…"),
                preferredStyle: .alert)
            self.niuSetup = attempt
            progress.addAction(UIAlertAction(title: CWL("停止等待"), style: .cancel) { [weak self] _ in
                guard let self else { return }
                if self.niuSetup === attempt || self.niuProvisioningStartToken != nil {
                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：取消（用户停止等待）")
                    self.cancelActiveNiuSetupDiagnostic(token: diagnosticToken, detail: "用户停止等待")
                    self.niuProvisioningStartToken = nil
                    self.niuProvisioningStartTarget = nil
                    if self.niuSetup === attempt {
                        self.niuSetup = nil
                        self.niuProvisioningDispatchSnapshot = nil
                    }
                    self.cancelNiuDashboardAutoJoin()
                }
            })
            presenter.present(progress, animated: true)
            @MainActor func finish(_ owner: ReceiverViewController, _ message: String) {
                owner.niuSetup = nil
                owner.niuProvisioningDispatchSnapshot = nil
                owner.niuProvisioningStartToken = nil
                owner.niuProvisioningStartTarget = nil
                if progress.presentingViewController != nil {
                    progress.dismiss(animated: true) { [weak owner] in owner?.niuSetupNote(message) }
                } else {
                    owner.niuSetupNote(message)
                }
            }
            @MainActor func startOnce(_ owner: ReceiverViewController, address: String,
                                      revision: UInt64, binding: String?) {
                guard owner.niuSetup === attempt, owner.isNiuProvisioningUIActive(presenter),
                      !owner.running, !owner.waitingForNetwork, owner.identity != nil,
                      live(owner), let source = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource else {
                    owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                       stage: .firstFrame,
                                                       detail: "配网完成但界面或会话不满足启动条件")
                    finish(owner, NiuProvisioningStartBlock.inactiveUI.message)
                    return
                }
                guard attempt.claimStart() else {
                    finish(owner, NiuProvisioningStartBlock.alreadyStarted.message)
                    return
                }
                let target = ProvisioningStartTarget(
                    address: address, mode: mode, generation: attempt.generation,
                    sourceIdentity: ObjectIdentifier(source as AnyObject), vehicle: vehicle,
                    revision: revision, binding: binding)
                let token = UUID()
                owner.niuProvisioningStartToken = token
                owner.niuSetup = nil
                owner.niuProvisioningDispatchSnapshot = nil
                owner.niuProvisioningStartTarget = nil
                @MainActor func begin() {
                    guard owner.niuProvisioningStartToken == token else { return }
                    owner.niuProvisioningStartToken = nil
                    guard owner.isNiuProvisioningUIActive(presenter), !owner.running,
                          !owner.waitingForNetwork, owner.identity != nil,
                          owner.modeControl.selectedSegmentIndex == 1,
                          owner.headUnitOutput.selectedTitle == modelSnapshot,
                          owner.importedVehicle?.id == importedVehicleSnapshot,
                          presenter.presentedViewController == nil, live(owner) else {
                        owner.niuProvisioningStartTarget = nil
                        owner.niuSetupNote(NiuProvisioningStartBlock.inactiveUI.message)
                        return
                    }
                    owner.niuProvisioningStartTarget = target
                    guard owner.niuProvisioningTarget(for: mode) == address else {
                        owner.niuProvisioningStartTarget = nil
                        owner.niuSetupNote(CWL("本次配网地址、预设或本机网络已变化，未自动启动投屏，也不会回退到旧手动 IP；请核对后手动启动。"))
                        return
                    }
                    owner.waitingForNetwork = false
                    owner.modeControl.isEnabled = true
                    owner.setEditing(true)
                    owner.startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
                    owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                   at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                        let now = ProcessInfo.processInfo.systemUptime
                        diagnostic.complete(.networkJoin, at: now)
                        diagnostic.complete(.address, at: now)
                        diagnostic.complete(.tcp, at: now)
                        diagnostic.begin(.firstFrame, at: now)
                        diagnostic.pending(.firstFrame, detail: "等待首帧写入", at: now)
                    }
                    owner.continuingNiuJoin = true
                    owner.toggleReceiver()
                    owner.continuingNiuJoin = false
                    owner.niuProvisioningStartTarget = nil
                    if !owner.running {
                        owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                          stage: .firstFrame,
                                                          detail: "未能启动投屏",
                                                          at: ProcessInfo.processInfo.systemUptime)
                        owner.niuSetupNote(CWL("未能自动启动投屏，请检查车辆会话、仪表地址和本机网络后手动启动。"))
                    }
                }
                if progress.presentingViewController != nil {
                    progress.dismiss(animated: true) { begin() }
                } else {
                    begin()
                }
            }
            self.transientNiuSource = nil
            self.transientNiuTarget = nil
            let acknowledgementTimeout: TimeInterval = setup is NiuHotspotAdapter ? 5 : 20
            DispatchQueue.main.asyncAfter(deadline: .now() + acknowledgementTimeout) { [weak self] in
                guard let self, self.niuSetup === attempt, !attempt.acknowledged else { return }
                ReceiverViewController.logNiuNetworkSetup("蓝牙配网：超时（等待车辆确认）")
                if let diagnostic = self.niuSetupDiagnostic, !diagnostic.isFinished {
                    let stage = diagnostic.entries.last(where: { $0.endedAt == nil })?.stage ?? .configurationSubmission
                    self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                     stage: stage == .firstFrame ? .configurationSubmission : stage,
                                                     detail: "等待车辆确认超时")
                }
                finish(self, startAfterProvisioning ? NiuProvisioningStartBlock.timeout.message
                    : CWL("车辆未在时限内确认配网，未自动重发。"))
            }
            setup.submitNetwork(request, generation: attempt.generation) { [weak self] reply in
                DispatchQueue.main.async {
                    guard let self, self.niuSetup === attempt, !attempt.acknowledged else { return }
                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网回执：" + ReceiverViewController.niuNetworkReplyLogLabel(reply))
                    if mode == .instrumentWiFi {
                        switch reply {
                        case .observing:
                            ReceiverViewController.logNiuNetworkSetup("蓝牙配网：仪表 Wi-Fi 正在加入，未重复请求，仅只读核实")
                        case .reusing:
                            ReceiverViewController.logNiuNetworkSetup("蓝牙配网：仪表 Wi-Fi 已有 TCP 服务响应，未重复请求，仅只读核实")
                        default:
                            break
                        }
                    }
                    let decision = reply.decision(for: mode)
                    if let reason = NiuProvisioningBlockReason.from(reply: reply, mode: mode) {
                        ReceiverViewController.logNiuNetworkSetup("蓝牙配网：回执分类（\(reason.logLabel)）")
                    }
                    let replyNow = ProcessInfo.processInfo.systemUptime
                    self.updateNiuSetupDiagnostic(token: diagnosticToken, at: replyNow) { diagnostic in
                        switch reply {
                        case .reusing:
                            diagnostic.skip(.configurationSubmission)
                            if mode == .instrumentWiFi {
                                diagnostic.begin(.configurationReuse, at: replyNow)
                                diagnostic.pending(.configurationReuse,
                                                   detail: "未重复请求，正在核实仪表 Wi-Fi",
                                                   at: replyNow)
                                diagnostic.begin(.tcp, at: replyNow)
                                diagnostic.pending(.tcp, detail: "只读复核现有服务", at: replyNow)
                            } else {
                                diagnostic.begin(.configurationReuse, at: replyNow)
                                diagnostic.complete(.configurationReuse, at: replyNow)
                                diagnostic.begin(.networkJoin, at: replyNow)
                                diagnostic.pending(.networkJoin, detail: "已复用配置，待入网确认", at: replyNow)
                            }
                        case .observing:
                            if mode == .instrumentWiFi {
                                diagnostic.skip(.configurationSubmission)
                                diagnostic.begin(.configurationReuse, at: replyNow)
                                diagnostic.pending(.configurationReuse,
                                                   detail: "未重复请求，正在核实仪表 Wi-Fi",
                                                   at: replyNow)
                                diagnostic.begin(.tcp, at: replyNow)
                                diagnostic.pending(.tcp, detail: "只读复核连接状态", at: replyNow)
                            } else {
                                diagnostic.complete(.configurationSubmission, at: replyNow)
                                diagnostic.begin(.networkJoin, at: replyNow)
                                diagnostic.pending(.networkJoin, detail: "仅复查入网状态", at: replyNow)
                            }
                        case .dashboardReady:
                            diagnostic.complete(.configurationSubmission, at: replyNow)
                            diagnostic.begin(.networkJoin, at: replyNow)
                            diagnostic.pending(.networkJoin, detail: "等待入网与 TCP", at: replyNow)
                        case .dashboardRequested, .accepted:
                            diagnostic.complete(.configurationSubmission, at: replyNow)
                            diagnostic.begin(.networkJoin, at: replyNow)
                            diagnostic.pending(.networkJoin, detail: "等待车辆入网", at: replyNow)
                        default:
                            diagnostic.complete(.configurationSubmission, at: replyNow)
                        }
                    }
                    guard live(self), attempt.accept(reply, active: source.projectionConnectionGeneration) else {
                        ReceiverViewController.logNiuNetworkSetup("蓝牙配网：失败（回执未确认或会话已变化）")
                        let failureDetail: String
                        switch decision {
                        case .busy(_): failureDetail = "车辆忙碌或通道占用"
                        case .rejected: failureDetail = "车辆拒绝"
                        case .abnormal(_): failureDetail = "仪表异常回执"
                        case .incompatible: failureDetail = "能力或会话不匹配"
                        case .unknownStatus(_): failureDetail = "状态码未知"
                        default: failureDetail = "回执未确认或会话变化"
                        }
                        self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                         detail: failureDetail,
                                                         at: ProcessInfo.processInfo.systemUptime)
                        guard live(self) else {
                            finish(self, CWL("车辆会话、连接方式或授权代次已变化，未获配网确认，未自动重发。"))
                            return
                        }
                        switch decision {
                        case .busy(.wifiChannel):
                            finish(self, CWL("车辆报告 Wi-Fi 通道被占用，未自动重发。请先结束其他投屏，再手动重试。"))
                        case .busy(.bluetooth):
                            finish(self, CWL("车辆报告蓝牙通道被占用，未自动重发。请先结束其他蓝牙连接，再手动重试。"))
                        case .busy(.vehicle):
                            finish(self, CWL("车辆导航或投屏正忙，未获配网确认，未自动重发。请先结束其他投屏或导航后手动重试。"))
                        case .abnormal(let code):
                            finish(self, CWL("仪表返回") + NiuBleAbnormalReply.description(for: code) +
                                CWL("，未获配网确认，未自动重发。请检查车辆状态后手动重试。"))
                        case .rejected:
                            finish(self, CWL("车辆拒绝配网请求，未自动重发。请核对网络名称、密码和车辆状态后手动重试。"))
                        case .incompatible:
                            finish(self, CWL("当前车辆会话或连接方式不支持此配网请求，未发送。请检查能力与授权后手动重试。"))
                        case .unknownStatus(_):
                            finish(self, CWL("仪表返回未知状态且未获确认，已停止等待，未自动重发。请确认仪表网络状态后手动重试。"))
                        default:
                            finish(self, CWL("车辆未接受配网，未自动重发。请检查车辆状态后手动重试。"))
                        }
                        return
                    }
                    var confirmedJoinSSID: String?
                    var dashboardRequested = false
                    if case .dashboardRequested = reply { dashboardRequested = true }
                    if dashboard, joinPasswordSnapshot != nil,
                       dashboardRequested || (startAfterProvisioning && decision.mayAutoStartAfterReady) {
                        confirmedJoinSSID = joinSsid
                    }
                    var autoJoinStarted = false
                    if case .dashboardReady(let ap) = reply, !startAfterProvisioning {
                        ReceiverViewController.logNiuNetworkSetup("蓝牙配网：成功（仪表热点已返回）")
                        self.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                      at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                            let now = ProcessInfo.processInfo.systemUptime
                            diagnostic.complete(.networkJoin, at: now)
                            diagnostic.begin(.tcp, at: now)
                            diagnostic.pending(.tcp, detail: "等待新的 TCP 状态", at: now)
                            diagnostic.begin(.firstFrame, at: now)
                            diagnostic.pending(.firstFrame, detail: "等待手动启动", at: now)
                        }
                        self.niuSetup = nil
                        self.niuProvisioningDispatchSnapshot = nil
                        self.niuProvisioningStartTarget = nil
                        progress.dismiss(animated: true) { [weak self] in
                            guard let self, live(self) else { return }
                            let save = UIAlertController(title: CWL("保存仪表热点？"), message: ap.ssid + "\n" +
                                CWL("保存后将绑定到仪表 Wi-Fi，启动时请求加入。不会覆盖同名预设。"), preferredStyle: .alert)
                            save.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
                            save.addAction(UIAlertAction(title: CWL("保存并绑定"), style: .default) { [weak self] _ in
                                guard let self, live(self) else { return }
                                guard !WiFiPresetStore.presets().contains(where: { $0.ssid == ap.ssid }) else {
                                    self.niuSetupNote(CWL("同名预设已存在，请在 Wi-Fi 预设中核对后选择。"))
                                    return
                                }
                                do {
                                    try WiFiCredentials.save(ap.password, for: ap.ssid)
                                    WiFiPresetStore.upsert(ssid: ap.ssid, channel: 36, isOpen: false)
                                    NiuWLANHistory.invalidateConfirmed(ssid: ap.ssid)
                                    NiuWiFiJoin.bind(ap.ssid, to: mode)
                                    self.recordNiuWLANSaved(ssid: ap.ssid, mode: mode)
                                    self.clearNiuTransientAddress(cancelAutoJoin: true)
                                    self.reloadVisibleSettings()
                                    if WiFiCredentials.isTemporary(for: ap.ssid) { self.niuSetupNote(WiFiCredentials.temporaryNotice) }
                                } catch { self.niuSetupNote(CWL("未能保存仪表热点。")) }
                            })
                            (self.settingsNavigation?.topViewController ?? self).present(save, animated: true)
                        }
                        return
                    }
                    let submitted: Bool
                    let waiting: String
                    switch reply {
                    case .observing:
                        submitted = false
                        waiting = mode == .instrumentWiFi
                            ? CWL("未重复请求，正在只读核实仪表 Wi-Fi 状态…")
                            : CWL("车辆正在入网（观察中），仅复查状态，未重复发送密码…")
                    case .reusing:
                        submitted = false
                        waiting = mode == .instrumentWiFi
                            ? CWL("仪表 Wi-Fi 已有服务响应，未重复请求，正在只读核实；不会仅凭 TCP 状态自动切网或投屏…")
                            : CWL("仪表报告已有连接（已复用），正在复核新状态、IP 和本机路由…")
                    case .statusCode(let code):
                        submitted = false
                        waiting = CWL("仪表返回未知状态码 \(code)，仅复查状态，不会自动转为成功或启动…")
                    default:
                        submitted = true
                        waiting = CWL("车辆已确认，等待连接网络和 TCP 服务…")
                    }
                    progress.message = waiting
                    let coordinator = source as? NiuProjectionSessionCoordinator
                    let previousRevision = setup.networkStatusRevision
                    coordinator?.invalidateNetworkSnapshot()
                    let route: NiuNetworkWaitRoute = dashboard ? .tcp : setup.networkWaitRoute
                    if dashboard {
                        switch reply {
                        case .statusCode:
                            progress.message = waiting
                        case .dashboardReady:
                            progress.message = CWL("仪表热点已返回，等待新的 TCP 就绪状态…")
                        case .dashboardRequested, .accepted:
                            progress.message = CWL("仪表已接受热点请求，正在等待新的 TCP 服务状态…")
                        case .observing, .reusing:
                            // Never claim the vehicle accepted opening the AP; only read-only verification.
                            progress.message = waiting
                        default:
                            progress.message = waiting
                        }
                    }
                    let settled = DispatchTime.now() + (submitted ? 1.0 : 0.0)
                    let deadline = settled + route.budget
                    DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
                        guard let self, self.niuSetup === attempt, !autoJoinStarted else { return }
                        if dashboard, decision == .observing {
                            ReceiverViewController.logNiuNetworkSetup("蓝牙配网：超时（只读核实仪表 Wi-Fi）")
                            self.logNiuBlocked(.timedOut, mode: mode)
                            self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                             detail: "只读核实仪表 Wi-Fi 超时",
                                                             at: ProcessInfo.processInfo.systemUptime)
                            finish(self, startAfterProvisioning ? NiuProvisioningStartBlock.timeout.message
                                : CWL("未在时限内复查到仪表 Wi-Fi 状态；未重复请求，不会自动切网或投屏。请手动检查。"))
                            return
                        }
                        ReceiverViewController.logNiuNetworkSetup("蓝牙配网：超时（等待 TCP 状态）")
                        self.logNiuBlocked(.timedOut, mode: mode)
                        self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                         detail: "等待网络或 TCP 状态超时",
                                                         at: ProcessInfo.processInfo.systemUptime)
                        finish(self, startAfterProvisioning ? NiuProvisioningStartBlock.timeout.message
                            : CWL("车辆未在时限内确认网络和 TCP 状态，未自动重发。请检查仪表或手填地址。"))
                    }
                    @MainActor func poll(_ owner: ReceiverViewController, requestAt: DispatchTime) {
                        guard owner.niuSetup === attempt else { return }
                        // Observe asynchronous replies between reads, including the last
                        // response before the deadline. Never resubmit the Wi-Fi profile.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak owner] in
                            guard let owner, owner.niuSetup === attempt, DispatchTime.now() < deadline else { return }
                            guard live(owner) else {
                                ReceiverViewController.logNiuNetworkSetup("蓝牙配网：取消（会话已变化）")
                                owner.cancelActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                    detail: "会话、界面或模式变化")
                                finish(owner, CWL("车辆会话已变化，停止等待。"))
                                return
                            }
                            if dashboard {
                                let adapter = setup as? NiuHotspotAdapter
                                let freshStatus = setup.networkStatusRevision != previousRevision
                                if freshStatus, adapter?.dashboardTCPReady == true {
                                    if decision == .observing {
                                        // Pre-read saw an existing joining/TCP service only. Do not
                                        // treat TCP=2 as accepted, auto-switch Wi-Fi or auto-start.
                                        progress.message = CWL("已复查到仪表 Wi-Fi 服务响应；未重复请求，不会仅凭该状态自动切网或启动投屏。")
                                        if startAfterProvisioning {
                                            owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                               stage: .tcp,
                                                                               detail: "仅只读复核，未获明确接受",
                                                                               at: ProcessInfo.processInfo.systemUptime)
                                            finish(owner, NiuProvisioningStartBlock.notAccepted.message)
                                            return
                                        }
                                        ReceiverViewController.logNiuNetworkSetup("蓝牙配网：状态已复查（未重复请求，仅只读核实仪表 Wi-Fi）")
                                        owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                                       at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                                            let now = ProcessInfo.processInfo.systemUptime
                                            diagnostic.pending(.configurationReuse,
                                                               detail: "未重复请求，已只读复查仪表 Wi-Fi 服务",
                                                               at: now)
                                            diagnostic.pending(.tcp, detail: "只读复核完成；未自动切网或投屏", at: now)
                                        }
                                        finish(owner, CWL("仪表 Wi-Fi 服务已有响应，但本次未重复提交请求；仅完成只读核实，不会自动切换网络或启动投屏。请手动继续。"))
                                        return
                                    }
                                    owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                                   at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                                        let now = ProcessInfo.processInfo.systemUptime
                                        diagnostic.complete(.networkJoin, at: now)
                                        diagnostic.complete(.tcp, at: now)
                                        diagnostic.begin(.address, at: now)
                                        diagnostic.pending(.address, detail: "等待本机加入绑定热点", at: now)
                                    }
                                    if let joinSSID = confirmedJoinSSID, let passwordSnapshot = joinPasswordSnapshot {
                                        let current = owner.niuDashboardPresetSnapshot(for: mode)
                                        var allowed = false
                                        if case .ready(let bound) = current.0, let currentPassword = current.1,
                                           NiuWiFiJoin.automaticJoinAllowed(
                                            requested: true, requestedSSID: joinSSID,
                                            currentBinding: NiuWiFiJoin.name(mode), boundSSID: bound,
                                            presetExists: true, isOpen: false,
                                            passwordValid: currentPassword == passwordSnapshot,
                                            requestConfirmed: true, tcpReady: true, live: live(owner)
                                           ) {
                                            allowed = true
                                        }
                                        guard allowed else {
                                            ReceiverViewController.logNiuNetworkSetup("蓝牙配网：取消（自动入网条件已变化）")
                                            owner.cancelActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                                stage: .address,
                                                                                detail: "绑定预设或会话变化")
                                            finish(owner, CWL("绑定的仪表热点预设或车辆会话已变化，已取消自动入网。"))
                                            return
                                        }
                                        progress.message = CWL("仪表报告 TCP 已就绪，正在加入绑定的仪表热点预设…")
                                        autoJoinStarted = true
                                        let serverSnapshot = adapter?.dashboardServerIPv4
                                        owner.startNiuDashboardAutoJoin(
                                            ssid: joinSSID, password: passwordSnapshot,
                                            live: { [weak owner] in
                                                guard let owner, owner.niuSetup === attempt,
                                                      setup.supportsSetup(mode), live(owner) else { return false }
                                                let current = owner.niuDashboardPresetSnapshot(for: mode)
                                                guard case .ready(let bound) = current.0,
                                                      bound.utf8.elementsEqual(joinSSID.utf8),
                                                      NiuWiFiJoin.name(mode)?.utf8.elementsEqual(joinSSID.utf8) == true,
                                                      let currentPassword = current.1,
                                                      currentPassword == passwordSnapshot else { return false }
                                                return NiuWiFiJoin.automaticJoinAllowed(
                                                    requested: true, requestedSSID: joinSSID,
                                                    currentBinding: NiuWiFiJoin.name(mode), boundSSID: bound,
                                                    presetExists: true, isOpen: false, passwordValid: true,
                                                    requestConfirmed: true, tcpReady: true, live: true
                                                )
                                            },
                                            onStatus: { [weak progress] message in progress?.message = message },
                                            completion: { [weak owner] joined, message in
                                                guard let owner, owner.niuSetup === attempt else { return }
                                                if joined {
                                                    owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                                                   at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                                                        let now = ProcessInfo.processInfo.systemUptime
                                                        diagnostic.complete(.networkJoin, at: now)
                                                        diagnostic.complete(.address, at: now)
                                                        diagnostic.complete(.tcp, at: now)
                                                        diagnostic.begin(.firstFrame, at: now)
                                                        diagnostic.pending(.firstFrame, detail: "等待启动投屏", at: now)
                                                    }
                                                } else {
                                                    owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                                      stage: .address,
                                                                                      detail: "本机未加入绑定热点",
                                                                                      at: ProcessInfo.processInfo.systemUptime)
                                                }
                                                guard joined else { finish(owner, message); return }
                                                guard startAfterProvisioning else { finish(owner, message); return }
                                                guard decision.mayAutoStartAfterReady else {
                                                    let block: NiuProvisioningStartBlock
                                                    switch decision {
                                                    case .unknownStatus(_): block = .unknownStatus
                                                    case .busy(_): block = .busy
                                                    case .rejected: block = .rejected
                                                    case .abnormal(_): block = .abnormal
                                                    default: block = .notAccepted
                                                    }
                                                    finish(owner, block.message)
                                                    return
                                                }
                                                let candidates = ReceiverConfiguration.localIPv4Interfaces().map {
                                                    NiuLocalLinkCandidate(interface: $0.name, address: $0.address,
                                                                          prefixLength: $0.prefixLength)
                                                }
                                                @MainActor func evaluateStart(server: String?) {
                                                    let freshTCP = adapter?.dashboardTCPReady == true &&
                                                        setup.networkStatusRevision != previousRevision
                                                    let confirmedLocal = ReceiverConfiguration.wifiIPv4Address()
                                                    let currentBinding = NiuWiFiJoin.name(mode)
                                                    let result = NiuProvisioningStartGate.dashboardTarget(
                                                        decision: decision, freshTCP: freshTCP,
                                                        providerReady: true,
                                                        generation: source.projectionConnectionGeneration,
                                                        expectedGeneration: attempt.generation,
                                                        serverIPv4: server, candidates: candidates,
                                                        joinedSSID: joinSSID, boundSSID: currentBinding,
                                                        confirmedLocal: confirmedLocal,
                                                        active: owner.isNiuProvisioningUIActive(presenter),
                                                        sessionMatches: live(owner))
                                                    switch result {
                                                    case .success(let address):
                                                        owner.recordNiuWLANConfirmed(
                                                            ssid: joinSSID, mode: mode,
                                                            verifiedCurrentNetwork: true,
                                                            submittedPassword: joinPasswordSnapshot)
                                                        let eligible = NiuLocalLinkPolicy.eligibleCandidates(candidates).filter {
                                                            NiuLocalLinkPolicy.role(forInterface: $0.interface) == .wifi
                                                        }
                                                        guard let selected = NiuLocalLinkPolicy.select(
                                                            eligible, for: .instrumentWiFi, target: address).address,
                                                            ReceiverConfiguration.isBindable(selected) else {
                                                            finish(owner, NiuProvisioningStartBlock.routeMismatch.message)
                                                            return
                                                        }
                                                        startOnce(owner, address: address,
                                                                  revision: setup.networkStatusRevision,
                                                                  binding: currentBinding)
                                                    case .failure(let block):
                                                        finish(owner, block.message)
                                                    }
                                                }
                                                let reportedServer = adapter?.dashboardServerIPv4 ?? serverSnapshot
                                                if let reportedServer {
                                                    evaluateStart(server: reportedServer)
                                                } else if let adapter {
                                                    // Missing IP must never fall back to a generic .1 gateway guess.
                                                    // Re-read the authorized status once after joining the AP and
                                                    // only use a reported/saved legal target through the route gate.
                                                    progress.message = CWL("已加入仪表热点，正在复查授权状态与仪表地址…")
                                                    let revisionBeforeRefresh = setup.networkStatusRevision
                                                    adapter.refreshNetworkStatus(generation: attempt.generation) { fresh in
                                                        DispatchQueue.main.async {
                                                            guard owner.niuSetup === attempt, live(owner) else { return }
                                                            let refreshed = fresh && setup.networkStatusRevision > revisionBeforeRefresh
                                                                ? adapter.dashboardServerIPv4 : nil
                                                            if let target = refreshed ?? owner.niuExplicitDashboardManualTarget() {
                                                                evaluateStart(server: target)
                                                            } else {
                                                                owner.failActiveNiuSetupDiagnostic(
                                                                    token: diagnosticToken, stage: .address,
                                                                    detail: "未读到仪表地址",
                                                                    at: ProcessInfo.processInfo.systemUptime)
                                                                finish(owner, NiuProvisioningStartBlock.missingAddress.message)
                                                            }
                                                        }
                                                    }
                                                } else {
                                                    finish(owner, NiuProvisioningStartBlock.missingAddress.message)
                                                }
                                            }
                                        )
                                        return
                                    }
                                    if startAfterProvisioning {
                                        let block: NiuProvisioningStartBlock
                                        if case .unknownStatus(_) = decision { block = .unknownStatus } else { block = .notJoined }
                                        owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                          stage: .networkJoin,
                                                                          detail: "入网或业务回执未确认",
                                                                          at: ProcessInfo.processInfo.systemUptime)
                                        finish(owner, block.message)
                                        return
                                    }
                                    if case .unknownStatus(_) = decision {
                                        ReceiverViewController.logNiuNetworkSetup("蓝牙配网：状态已复查（业务状态码未知）")
                                        owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                          stage: .tcp,
                                                                          detail: "状态码未知",
                                                                          at: ProcessInfo.processInfo.systemUptime)
                                        finish(owner, CWL("已复查到新的 TCP 状态，但业务回执未明确接受，未显示为配网成功，也未自动启动投屏。请手动启动。"))
                                        return
                                    }
                                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：成功（TCP 已就绪）")
                                    owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                                   at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                                        let now = ProcessInfo.processInfo.systemUptime
                                        diagnostic.complete(.networkJoin, at: now)
                                        diagnostic.complete(.tcp, at: now)
                                        diagnostic.begin(.firstFrame, at: now)
                                        diagnostic.pending(.firstFrame, detail: "等待手动启动", at: now)
                                    }
                                    finish(owner, CWL("仪表报告 TCP 已就绪。请用「启动时加入 Wi-Fi」扫码或选择仪表热点，再启动投屏。"))
                                    return
                                }
                                if freshStatus {
                                    progress.message = decision == .observing
                                        ? CWL("未重复请求，正在只读复核仪表 Wi-Fi 状态…")
                                        : CWL("仪表已有回执，正在等待新的 TCP 就绪状态…")
                                }
                                if DispatchTime.now() >= requestAt {
                                    setup.refreshNetworkStatus(generation: attempt.generation)
                                    poll(owner, requestAt: .now() + route.delay(first: false))
                                } else { poll(owner, requestAt: requestAt) }
                                return
                            }
                            coordinator?.updateContext(mode: mode, localAddresses: owner.niuLocalCandidates(for: mode).map(\.address))
                            if setup.networkStatusRevision != previousRevision, let coordinator {
                                switch coordinator.state {
                                case .networkFailed:
                                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：失败（车辆网络失败）")
                                    owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                      stage: .networkJoin,
                                                                      detail: "车辆网络失败",
                                                                      at: ProcessInfo.processInfo.systemUptime)
                                    finish(owner, CWL("仪表入网失败，请检查热点名称与密码。"))
                                    return
                                case .busy:
                                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：失败（车辆忙碌）")
                                    owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                      stage: .networkJoin,
                                                                      detail: "车辆忙碌",
                                                                      at: ProcessInfo.processInfo.systemUptime)
                                    finish(owner, CWL("车辆导航或投屏忙，已停止等待。"))
                                    return
                                case .waitingForNetwork:
                                    progress.message = CWL("等待仪表加入网络（仅复查状态，未重发配置）…")
                                    owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                                   at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                                        let now = ProcessInfo.processInfo.systemUptime
                                        diagnostic.pending(.networkJoin, detail: "仪表正在入网，仅复查", at: now)
                                    }
                                case .waitingForTCP:
                                    progress.message = CWL("仪表已入网，等待 TCP 服务就绪…")
                                    owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                                   at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                                        let now = ProcessInfo.processInfo.systemUptime
                                        diagnostic.complete(.networkJoin, at: now)
                                        diagnostic.begin(.tcp, at: now)
                                        diagnostic.pending(.tcp, detail: "等待 TCP 就绪", at: now)
                                    }
                                case .usable:
                                    progress.message = CWL("正在核对本次仪表 IP、本机网段和路由…")
                                    owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                                   at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                                        let now = ProcessInfo.processInfo.systemUptime
                                        diagnostic.complete(.networkJoin, at: now)
                                        diagnostic.begin(.address, at: now)
                                        diagnostic.pending(.address, detail: "正在核对地址与路由", at: now)
                                    }
                                default:
                                    progress.message = waiting
                                }
                            }
                            if setup.networkStatusRevision != previousRevision, source.projectionInfoReady {
                                owner.readNiuVehicleAddressFromSession()
                                if owner.transientNiuAddress(for: mode) != nil {
                                    if startAfterProvisioning {
                                        guard decision.mayAutoStartAfterReady else {
                                            let block: NiuProvisioningStartBlock
                                            switch decision {
                                            case .unknownStatus(_): block = .unknownStatus
                                            case .busy(_): block = .busy
                                            case .rejected: block = .rejected
                                            case .abnormal(_): block = .abnormal
                                            default: block = .notAccepted
                                            }
                                            owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                              stage: .tcp,
                                                                              detail: "业务回执不足以自动启动",
                                                                              at: ProcessInfo.processInfo.systemUptime)
                                            finish(owner, block.message)
                                            return
                                        }
                                        let candidates = ReceiverConfiguration.localIPv4Interfaces().map {
                                            NiuLocalLinkCandidate(interface: $0.name, address: $0.address,
                                                                  prefixLength: $0.prefixLength)
                                        }
                                        let result = NiuProvisioningStartGate.nonDashboardTarget(
                                            mode: mode, decision: decision,
                                            providerReady: source.projectionInfoReady,
                                            generation: source.projectionConnectionGeneration,
                                            expectedGeneration: attempt.generation,
                                            info: source.currentWiFiProjectionInfo(),
                                            candidates: candidates,
                                            active: owner.isNiuProvisioningUIActive(presenter),
                                            sessionMatches: live(owner))
                                        switch result {
                                        case .success(let address):
                                            owner.recordNiuWLANConfirmed(ssid: profile?.ssid, mode: mode, submittedPassword: profile?.password)
                                            let eligible = NiuLocalLinkPolicy.eligibleCandidates(candidates).filter {
                                                NiuLocalLinkPolicy.role(forInterface: $0.interface) == mode.localLinkRole
                                            }
                                            guard let selected = NiuLocalLinkPolicy.select(
                                                eligible, for: mode, target: address).address,
                                                ReceiverConfiguration.isBindable(selected) else {
                                                owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                                  stage: .address,
                                                                                  detail: "本机路由不匹配",
                                                                                  at: ProcessInfo.processInfo.systemUptime)
                                                finish(owner, NiuProvisioningStartBlock.routeMismatch.message)
                                                return
                                            }
                                            startOnce(owner, address: address,
                                                      revision: setup.networkStatusRevision,
                                                      binding: NiuWiFiJoin.name(mode))
                                        case .failure(let block):
                                            owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                              stage: .tcp,
                                                                              detail: "目标就绪校验未通过",
                                                                              at: ProcessInfo.processInfo.systemUptime)
                                            finish(owner, block.message)
                                        }
                                        return
                                    }
                                    if case .unknownStatus(_) = decision {
                                        ReceiverViewController.logNiuNetworkSetup("蓝牙配网：状态已复查（业务状态码未知）")
                                        owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                          stage: .tcp,
                                                                          detail: "状态码未知",
                                                                          at: ProcessInfo.processInfo.systemUptime)
                                        finish(owner, CWL("已复查到网络状态，但业务回执未明确接受，未显示为配网成功，也未自动启动投屏。请手动启动。"))
                                        return
                                    }
                                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：成功（TCP 已确认）")
                                    owner.recordNiuWLANConfirmed(ssid: profile?.ssid, mode: mode, submittedPassword: profile?.password)
                                    owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                                   at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                                        let now = ProcessInfo.processInfo.systemUptime
                                        diagnostic.complete(.networkJoin, at: now)
                                        diagnostic.complete(.address, at: now)
                                        diagnostic.complete(.tcp, at: now)
                                        diagnostic.begin(.firstFrame, at: now)
                                        diagnostic.pending(.firstFrame, detail: "等待手动启动", at: now)
                                    }
                                    finish(owner, CWL("仪表已入网，TCP 服务就绪。请启动投屏，手填 IP 仍优先。"))
                                    return
                                } else {
                                    let locals = owner.niuLocalCandidates(for: mode).map(\.address)
                                    if case .rejected(let rejection) = NiuWiFiProjectionGate.validate(
                                        info: source.currentWiFiProjectionInfo(),
                                        providerReady: source.projectionInfoReady,
                                        generation: source.projectionConnectionGeneration,
                                        expectedGeneration: attempt.generation,
                                        mode: mode, localAddresses: locals) {
                                        let blockReason = NiuProvisioningBlockReason.from(rejection: rejection)
                                        owner.logNiuBlocked(blockReason, mode: mode)
                                        progress.message = blockReason.title + "：" + blockReason.message
                                    }
                                }
                            }
                            if DispatchTime.now() >= requestAt {
                                setup.refreshNetworkStatus(generation: attempt.generation)
                                poll(owner, requestAt: .now() + route.delay(first: false))
                            } else {
                                poll(owner, requestAt: requestAt)
                            }
                        }
                    }
                    poll(self, requestAt: settled + route.delay(first: submitted))
                }
            }
        }
        if let confirmedAction {
            submit(profileOverride: confirmedAction.profile,
                   autoJoinPreset: confirmedAction.autoJoinPreset,
                   joinSsid: confirmedAction.joinSSID,
                   startAfterProvisioning: confirmedAction.startAfterProvisioning,
                   dialog: dialog)
            return
        }
        if !dashboard {
            let lookupTitle = hasAuthorizedSession
                ? CWL("查询车辆当前网络状态 / 查找仪表 IP")
                : CWL("已配网，查找仪表 IP")
            dialog.addAction(UIAlertAction(title: lookupTitle, style: .default) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.discoverNiuDashboard(start: false)
                }
            })
        }
        if dashboard {
            switch dashboardAvailability {
            case .ready(let ssid):
                dialog.addAction(UIAlertAction(title: CWL("仅请求"), style: .default) { [weak self, weak dialog] _ in
                    guard let self, let dialog else { return }
                    submit(autoJoinPreset: false, joinSsid: nil, dialog: dialog)
                })
                dialog.addAction(UIAlertAction(title: CWL("请求并加入"), style: .default) { [weak self, weak dialog] _ in
                    guard let self, let dialog else { return }
                    submit(autoJoinPreset: true, joinSsid: ssid, dialog: dialog)
                })
                if modeControl.selectedSegmentIndex == 1 {
                    dialog.addAction(UIAlertAction(title: CWL("请求并加入，配网后启动投屏（仅本次）"), style: .default) { [weak self, weak dialog] _ in
                        guard let self, let dialog else { return }
                        submit(autoJoinPreset: true, joinSsid: ssid, startAfterProvisioning: true, dialog: dialog)
                    })
                }
            case .unbound, .deleted, .missingPassword(_):
                dialog.addAction(UIAlertAction(title: CWL("请求热点"), style: .default) { [weak self, weak dialog] _ in
                    guard let self, let dialog else { return }
                    submit(autoJoinPreset: false, joinSsid: nil, dialog: dialog)
                })
                #if !targetEnvironment(macCatalyst)
                if DataScannerViewController.isSupported {
                    dialog.addAction(UIAlertAction(title: CWL("扫码绑定预设"), style: .default) { [weak self] _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                            self?.scanNiuNetwork(.instrumentWiFi)
                        }
                    })
                }
                #endif
                dialog.addAction(UIAlertAction(title: CWL("配置/手填 Wi-Fi 预设"), style: .default) { [weak self] _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.chooseNiuNetwork() }
                })
            }
        } else {
            dialog.addAction(UIAlertAction(title: CWL("确认发送"), style: .default) { [weak self, weak dialog] _ in
                guard let self, let dialog else { return }
                submit(autoJoinPreset: false, joinSsid: nil, dialog: dialog)
            })
            if modeControl.selectedSegmentIndex == 1 {
                dialog.addAction(UIAlertAction(title: CWL("确认发送，配网后启动投屏（仅本次）"), style: .default) { [weak self, weak dialog] _ in
                    guard let self, let dialog else { return }
                    submit(autoJoinPreset: false, joinSsid: nil, startAfterProvisioning: true, dialog: dialog)
                })
            }
        }
        (settingsNavigation?.topViewController ?? self).present(dialog, animated: true)
    }

    private func runAfterNiuAlertDismiss(attempts: Int = 24,
                                         _ action: @escaping () -> Void) {
        let host = settingsNavigation?.topViewController ?? self
        if host.presentedViewController == nil && settingsNavigation?.presentedViewController == nil {
            DispatchQueue.main.async { action() }
            return
        }
        guard attempts > 0 else { action(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.runAfterNiuAlertDismiss(attempts: attempts - 1, action)
        }
    }

    private func niuPresetVehicleIdentity() -> (summary: NiuKqiCredentialVault.ProjectionSummary,
                                                identity: NiuPresetVehicleIdentity)? {
        guard let summary = NiuKqiCredentialVault.shared.projectionSummary() else { return nil }
        return (summary, NiuPresetVehicleIdentity(label: summary.label,
                                                   bleName: summary.bleName,
                                                   flags: summary.flags,
                                                   boundPeerDigest: summary.boundPeerDigest,
                                                   protocolVersion: summary.protocolVersion))
    }

    private func niuResolveProvisioningTarget() -> NiuPresetTargetResolution {
        let selected = NiuBLEPreset.selected.map {
            NiuPresetSummary(name: $0.name, digest: $0.digest)
        }
        let saved = NiuBLEPreset.all.map { NiuPresetSummary(name: $0.name, digest: $0.digest) }
        guard let vehicle = niuPresetVehicleIdentity() else {
            if let selected {
                return .target(name: selected.name, digest: selected.digest,
                               source: .explicitSelection, matchedCurrentVehicle: false)
            }
            return .noSelection
        }
        return NiuPresetTargetPolicy.resolve(selected: selected, saved: saved, vehicle: vehicle.identity)
    }

    private func niuProvisioningEnvironmentMatches(gate: NiuProvisioningAssistGate,
                                                   environment: NiuProvisioningEnvironmentSnapshot,
                                                   token: UUID) -> Bool {
        guard self.pendingNiuProvisioning?.gate === gate,
              self.pendingNiuProvisioning?.token == token else { return false }
        let currentBinding = NiuWiFiJoin.name(environment.mode)
        let currentModel = headUnitOutput.selectedTitle
        let currentImported = importedVehicle?.id
        return outputMode == .niu && !running && !waitingForNetwork &&
            selectedNiuLinkMode == environment.mode &&
            (!environment.startAfterProvisioning || modeControl.selectedSegmentIndex == 1) &&
            settingsNavigation != nil &&
            currentModel == environment.modelSnapshot &&
            currentImported == environment.importedVehicleSnapshot &&
            currentBinding == environment.bindingSnapshot &&
            gate.environmentMatches(
                mode: selectedNiuLinkMode,
                accountVehicle: NiuKqiCredentialVault.shared.selectedVehicle() ?? "",
                selectedPresetDigest: NiuBLEPreset.selected?.digest,
                vehicleTitle: currentModel,
                importedVehicleID: currentImported,
                wifiBinding: currentBinding,
                boundPeerDigest: NiuKqiCredentialVault.shared.boundPeerDigest())
    }

    private func niuProvisioningSendBlock(mode: NiuWifiLinkMode,
                                          expectedGeneration: UInt32,
                                          gate: NiuProvisioningAssistGate?) -> NiuProvisioningSendBlock? {
        guard let snapshot = niuProvisioningDispatchSnapshot else { return .notConfirmed }
        guard outputMode == .niu, !running, !waitingForNetwork,
              settingsNavigation != nil, selectedNiuLinkMode == mode else { return .busy }
        guard let summary = niuPresetVehicleIdentity()?.summary else { return .accountChanged }
        let source = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource
        let setup = (source as? NiuProjectionSessionCoordinator)?.networkSetup ?? (source as? NiuAuthorizedNetworkSetup)
        let generation = source?.projectionConnectionGeneration ?? 0
        let authorized = source != nil && setup != nil && generation > 0 &&
            generation == expectedGeneration && setup?.setupVehicleName == summary.label
        let gateUnavailable = gate.map {
            !$0.isActive || !$0.canSubmit || $0.mode != snapshot.mode ||
                $0.accountVehicle != snapshot.accountVehicle ||
                $0.presetDigest != snapshot.targetDigest
        } ?? false
        guard let evidence = networkBluetooth?.networkProvisioningEvidence(matches: setup) else {
            return .authorizationLost
        }
        let adapter = setup as? NiuHotspotAdapter
        let context = NiuProvisioningDispatchContext(
            mode: mode,
            expectedAccountVehicle: snapshot.accountVehicle,
            currentAccountVehicle: summary.label,
            expectedTargetDigest: snapshot.targetDigest,
            currentSelectedPresetDigest: NiuBLEPreset.selected?.digest,
            boundPeerDigest: summary.boundPeerDigest,
            connectedPeerDigest: evidence.peerDigest,
            authorizedSessionReady: authorized && !gateUnavailable,
            credentialMatchesCurrentDevice: authorized &&
                setup?.setupVehicleName == summary.label &&
                NiuKqiCredentialVault.shared.selectedVehicle() == summary.label,
            setupVehicleName: setup?.setupVehicleName ?? "",
            setupSupportsMode: setup?.supportsSetup(mode) ?? false,
            flags: summary.flags,
            sessionProtocolVersion: evidence.protocolVersion,
            credentialProtocolVersion: summary.protocolVersion,
            sessionGeneration: generation,
            expectedGeneration: expectedGeneration,
            cancelled: gateUnavailable,
            userConfirmed: snapshot.userConfirmed,
            busy: false,
            navigationIdle: adapter?.isNavigationBusy != true)
        return NiuProvisioningDispatchPolicy.apply(snapshot, context: context)
    }

    private func beginNiuProvisioningAutoAuth(action: NiuProvisioningConfirmedAction,
                                              mode: NiuWifiLinkMode,
                                              bindingSnapshot: String?,
                                              modelSnapshot: String,
                                              importedVehicleSnapshot: String?) {
        guard !running, !waitingForNetwork, outputMode == .niu,
              UIApplication.shared.applicationState == .active,
              selectedNiuLinkMode == mode, settingsNavigation != nil else { return }
        if let source = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource,
           source.projectionConnectionGeneration > 0 {
            niuSetupNote(NiuProvisioningHelpState.unsupportedVehicle.message)
            return
        }
        let existingConnection: Bool
        if let existing = networkBluetooth {
            if existing.ownsNetworkSession {
                existingConnection = true
            } else {
                self.networkBluetooth = nil
                existing.releaseNetworkSession()
                existingConnection = false
            }
        } else {
            existingConnection = false
        }
        let summary = NiuKqiCredentialVault.shared.projectionSummary()
        let account = summary?.label ?? ""
        let gate = NiuProvisioningAssistGate(
            mode: mode, vehicleTitle: modelSnapshot,
            importedVehicleID: importedVehicleSnapshot,
            accountVehicle: account,
            presetDigest: action.targetDigest,
            presetName: action.targetName,
            wifiBinding: bindingSnapshot,
            boundPeerDigest: summary?.boundPeerDigest,
            targetIsAutomatic: action.targetIsAutomatic)
        let decision = gate.start(hasExistingAuthorizedSession: false, busy: false,
                                  hasExistingConnection: existingConnection,
                                  selectedPresetDigest: NiuBLEPreset.selected?.digest)
        switch decision {
        case .connectSelectedDevice(_, _):
            break
        case .useExistingAuthorization:
            return
        case .stop(let state):
            presentNiuProvisioningStop(state, mode: mode)
            return
        }
        let environment = NiuProvisioningEnvironmentSnapshot(
            mode: mode, modelSnapshot: modelSnapshot,
            importedVehicleSnapshot: importedVehicleSnapshot,
            bindingSnapshot: bindingSnapshot,
            startAfterProvisioning: action.startAfterProvisioning)
        let pendingToken = UUID()
        let diagnosticToken = startNiuSetupDiagnostic(mode: mode)
        updateNiuSetupDiagnostic(token: diagnosticToken) { diagnostic in
            diagnostic.skip(.configurationSubmission)
            diagnostic.skip(.configurationReuse)
            diagnostic.begin(.bluetoothPreparation,
                             at: ProcessInfo.processInfo.systemUptime)
        }
        let pending = PendingNiuProvisioning(
            gate: gate, action: action, environment: environment, token: pendingToken)
        self.pendingNiuProvisioning = pending
        let controller = makeNiuBluetoothController(.networkProvisioning)
        controller.provisioningGate = gate
        controller.provisioningEnvironmentCurrent = { [weak self, weak gate] in
            guard let self, let gate else { return false }
            return self.niuProvisioningEnvironmentMatches(
                gate: gate, environment: environment, token: pendingToken)
        }
        let gateID = gate.id
        controller.onProvisioningState = { [weak self, weak controller] state in
            guard let self, let controller else { return }
            let blockReason = controller.provisioningGate?.blockReason ?? self.niuBlockReason(for: state)
            if let blockReason {
                self.logNiuBlocked(blockReason, mode: mode)
            }
            if state.isTerminalFailure {
                if case .cancelled = state {
                    self.cancelActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                         detail: "配网准备已取消")
                } else {
                    self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                       detail: blockReason?.title ?? "蓝牙连接、授权或能力未确认")
                }
            }
            self.handleNiuProvisioningState(state, controller: controller, gateID: gateID)
        }
        controller.onProvisioningAuthorized = { [weak self, weak gate] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                self.updateNiuSetupDiagnostic(token: diagnosticToken, at: now) { diagnostic in
                    diagnostic.complete(.bluetoothPreparation, at: now)
                    diagnostic.begin(.authorization, at: now)
                    diagnostic.complete(.authorization, at: now)
                }
                self.completeNiuProvisioningAutoAuth(gateID: gate?.id)
            }
        }
        self.networkBluetooth = controller
        settingsNavigation?.pushViewController(controller, animated: true)
    }

    private func handleNiuProvisioningState(_ state: NiuProvisioningHelpState,
                                            controller: NiuBluetoothViewController,
                                            gateID: UUID) {
        guard let pending = pendingNiuProvisioning, pending.gate.id == gateID else { return }
        guard state.isTerminalFailure else { return }
        if self.pendingNiuProvisioning?.token == pending.token {
            self.pendingNiuProvisioning = nil
        }
        self.niuProvisioningDispatchSnapshot = nil
        controller.provisioningEnvironmentCurrent = nil
        controller.onProvisioningAuthorized = nil
        controller.onProvisioningState = nil
        controller.provisioningGate = nil
        if self.networkBluetooth === controller {
            self.networkBluetooth = nil
        }
    }

    private func abortPendingNiuProvisioning(gateID: UUID, message: String?, releaseSession: Bool) {
        guard let pending = pendingNiuProvisioning, pending.gate.id == gateID else { return }
        cancelActiveNiuSetupDiagnostic(detail: "会话、权限或界面已变化")
        let controller = networkBluetooth
        let ownedController: NiuBluetoothViewController?
        if let controller, controller.presentationMode == .networkProvisioning,
           controller.provisioningGate?.id == gateID {
            ownedController = controller
        } else {
            ownedController = nil
        }
        pending.gate.cancel()
        self.pendingNiuProvisioning = nil
        self.niuProvisioningDispatchSnapshot = nil
        if let ownedController {
            ownedController.provisioningEnvironmentCurrent = nil
            ownedController.onProvisioningAuthorized = nil
            ownedController.onProvisioningState = nil
            ownedController.provisioningGate = nil
            if self.networkBluetooth === ownedController {
                self.networkBluetooth = nil
            }
        }
        if releaseSession {
            ownedController?.releaseNetworkSession()
        }
        if let message {
            niuSetupNote(message)
        }
    }

    private func completeNiuProvisioningAutoAuth(gateID: UUID?) {
        guard let gateID, let pending = pendingNiuProvisioning,
              pending.gate.id == gateID else { return }
        guard pending.environment.mode == selectedNiuLinkMode else {
            abortPendingNiuProvisioning(
                gateID: gateID,
                message: CWL("连接方式已变化，未发送配网信息，也不会自动重试。"),
                releaseSession: true)
            return
        }
        guard niuProvisioningEnvironmentMatches(gate: pending.gate,
                                                environment: pending.environment,
                                                token: pending.token) else {
            abortPendingNiuProvisioning(
                gateID: gateID,
                message: CWL("账户、车辆、连接方式或蓝牙预设已变化，未发送配网信息。"),
                releaseSession: true)
            return
        }
        guard pending.gate.consumeContinuation(environmentCurrent: true) else { return }
        let source = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource
        let setup = (source as? NiuProjectionSessionCoordinator)?.networkSetup ?? (source as? NiuAuthorizedNetworkSetup)
        guard let source, let setup, source.projectionConnectionGeneration > 0,
              setup.supportsSetup(pending.environment.mode), !setup.setupVehicleName.isEmpty else {
            abortPendingNiuProvisioning(
                gateID: gateID,
                message: NiuProvisioningHelpState.unsupportedVehicle.message,
                releaseSession: true)
            return
        }
        guard UIApplication.shared.applicationState == .active,
              let nav = settingsNavigation,
              let controller = networkBluetooth,
              controller.presentationMode == .networkProvisioning,
              controller.parent === nav,
              nav.topViewController === controller,
              controller.isViewLoaded,
              controller.view.window != nil,
              !controller.isMovingFromParent,
              !controller.isBeingDismissed,
              controller.ownsNetworkSession else {
            abortPendingNiuProvisioning(
                gateID: gateID,
                message: CWL("已离开配网自动授权页或应用不在前台，未发送配网信息，也不会自动重试。"),
                releaseSession: true)
            return
        }
        let confirmedAction = pending.action
        self.networkBluetooth = controller
        nav.popViewController(animated: false)
        let presenter: UIViewController = nav.topViewController ?? (self as UIViewController)
        guard nav.topViewController !== controller,
              nav.topViewController === presenter,
              presenter.isViewLoaded,
              presenter.view.window != nil,
              UIApplication.shared.applicationState == .active else {
            abortPendingNiuProvisioning(
                gateID: gateID,
                message: CWL("未返回可用的配网页面，未发送配网信息，也不会自动重试。"),
                releaseSession: true)
            return
        }
        pending.gate.markWaitingForNetwork()
        self.pendingNiuProvisioning = nil
        controller.provisioningEnvironmentCurrent = nil
        controller.onProvisioningAuthorized = nil
        controller.onProvisioningState = nil
        self.configureNiuNetwork(scanned: confirmedAction.profile, confirmedAction: confirmedAction)
    }

    private func presentNiuProvisioningStop(_ state: NiuProvisioningHelpState, mode: NiuWifiLinkMode) {
        let host = settingsNavigation?.topViewController ?? self
        let alert = UIAlertController(title: CWL("车辆 Wi-Fi 配网"), message: state.message, preferredStyle: .alert)
        switch state {
        case .notSignedIn:
            alert.addAction(UIAlertAction(title: CWL("打开小牛账户登录"), style: .default) { [weak self] _ in
                guard let self else { return }
                let page = NiuAccountController()
                page.applyRecommendation = { [weak self] in self?.applyNiuRecommendation($0) == true }
                page.onChange = { [weak self] in self?.reloadVisibleSettings() }
                self.settingsNavigation?.pushViewController(page, animated: true)
            })
        case .noBluetoothSelected:
            alert.addAction(UIAlertAction(title: CWL("选择蓝牙预设"), style: .default) { [weak self] _ in
                guard let self else { return }
                let controller = self.makeNiuBluetoothController(.presets)
                self.settingsNavigation?.pushViewController(controller, animated: true)
            })
        case .bluetoothUnavailable:
            alert.addAction(UIAlertAction(title: CWL("打开系统设置"), style: .default) { _ in
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            })
        default:
            break
        }
        if mode == .phoneHotspot || mode == .joinedNetwork {
            alert.addAction(UIAlertAction(title: CWL("查找已联网仪表 IP"), style: .default) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.discoverNiuDashboard(start: false)
                }
            })
        }
        alert.addAction(UIAlertAction(title: CWL("关闭"), style: .cancel))
        DispatchQueue.main.async { host.present(alert, animated: true) }
    }

    /// Explicit opt-in local preset fill for vehicle provisioning. It never
    /// sends or persists anything; the user still edits/confirms the form.
    private func chooseNiuLocalPresetFill(_ mode: NiuWifiLinkMode) {
        guard mode == .joinedNetwork || mode == .phoneHotspot, !running, !waitingForNetwork, outputMode == .niu,
              selectedNiuLinkMode == mode else { return }
        let host = settingsNavigation?.topViewController ?? self
        let presets = WiFiPresetStore.presets().filter { !$0.isOpen }
        guard !presets.isEmpty else {
            niuSetupNote(CWL("本机暂无可用 Wi-Fi 预设。请扫码或手动填写网络信息。"))
            return
        }
        let alert = UIAlertController(title: CWL("从本机预设填入"),
            message: CWL("仅填入本机已保存的网络信息，名称标明本机；仍需在配网表单核对并点「确认发送」，不会自动发送或覆盖车端当前连接。"),
            preferredStyle: .alert)
        for preset in presets {
            alert.addAction(UIAlertAction(title: CWL("本机预设：{1}", [preset.ssid]), style: .default) { [weak self] _ in
                guard let self, self.outputMode == .niu, self.selectedNiuLinkMode == mode,
                      !self.running, !self.waitingForNetwork else { return }
                guard let password = try? WiFiCredentials.password(for: preset.ssid),
                      NiuNetworkProfile(ssid: preset.ssid, password: password).valid else {
                    self.niuSetupNote(CWL("该本机预设缺少可用密码，请手动填写或重新保存预设。"))
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.configureNiuNetwork(scanned: NiuNetworkProfile(ssid: preset.ssid, password: password))
                }
            })
        }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        host.present(alert, animated: true)
    }

    /// Explicit one-shot read of the current Wi-Fi name for joined-network form.
    /// It only fills the editable name field with an empty password; no scan,
    /// no background polling, no send.
    private func fillCurrentNiuWiFiName(_ mode: NiuWifiLinkMode) {
        guard mode == .joinedNetwork, !running, !waitingForNetwork, outputMode == .niu,
              selectedNiuLinkMode == mode else { return }
        let host = settingsNavigation?.topViewController ?? self
        Task { @MainActor [weak self, weak host] in
            let current = await NEHotspotNetwork.fetchCurrent()
            guard let self, let host, host.viewIfLoaded?.window != nil,
                  host.presentedViewController == nil, self.outputMode == .niu,
                  self.selectedNiuLinkMode == mode, !self.running, !self.waitingForNetwork else { return }
            guard let ssid = current?.ssid, !ssid.isEmpty,
                  ssid != NiuNetworkProfile.exampleSSID else {
                self.niuSetupNote(CWL("未读取到当前 Wi-Fi 名称，请允许定位与 Wi-Fi 信息权限，或手动填写/扫码。"))
                return
            }
            self.configureNiuNetwork(scanned: NiuNetworkProfile(ssid: ssid, password: ""))
        }
    }

    #if !targetEnvironment(macCatalyst)
    private func scanNiuNetwork(_ mode: NiuWifiLinkMode, fill: ((NiuNetworkProfile) -> Void)? = nil) {
        let presenter = settingsNavigation?.topViewController ?? self
        Task { @MainActor [weak self, weak presenter] in
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard let self, let presenter, presenter.viewIfLoaded?.window != nil,
                  self.outputMode == .niu, self.selectedNiuLinkMode == mode else { return }
            guard granted, DataScannerViewController.isSupported, DataScannerViewController.isAvailable else {
                self.niuSetupNote(CWL("无法使用相机，请在 Wi-Fi 预设中填写网络信息。"))
                return
            }
            let scanner = InstrumentQRScannerViewController(onRead: { [weak self] qr in
                guard let self, self.outputMode == .niu, self.selectedNiuLinkMode == mode,
                      !self.running, !self.waitingForNetwork else { return }
                guard let password = qr.password,
                      NiuNetworkProfile(ssid: qr.ssid, password: password).valid else {
                    self.niuSetupNote(CWL("二维码缺少可用的 WPA2 密码。开放网络请手动添加预设。"))
                    return
                }
                if let fill {
                    fill(NiuNetworkProfile(ssid: qr.ssid, password: password))
                    return
                }
                self.confirmNiuJoin(ssid: qr.ssid, password: password, mode: mode)
            }, onUnavailable: { [weak self] in self?.niuSetupNote(CWL("相机不可用，请手动添加预设。")) })
            let nav = UINavigationController(rootViewController: scanner)
            nav.modalPresentationStyle = .fullScreen
            presenter.present(nav, animated: true)
        }
    }
    #endif

    private func confirmNiuJoin(ssid: String, password: String, mode: NiuWifiLinkMode) {
        guard outputMode == .niu, selectedNiuLinkMode == mode, !running, !waitingForNetwork,
              NiuNetworkProfile(ssid: ssid, password: password).valid else {
            niuSetupNote(CWL("请核对网络名称和 WPA2 密码。"))
            return
        }
        let existing = WiFiPresetStore.presets().first { $0.ssid == ssid }
        if let existing {
            guard existing.ssid.utf8.elementsEqual(ssid.utf8), !existing.isOpen,
                  (try? WiFiCredentials.password(for: ssid)) == password else {
                self.niuSetupNote(CWL("已有同名预设且信息不同，请在 Wi-Fi 预设中核对后修改。"))
                return
            }
        }
        let save = UIAlertController(title: CWL("启动时加入此网络？"),
            message: ssid + "\n" + mode.shortTitle + CWL(" · 仅绑定手机 Wi-Fi，不向车辆发送密码。"),
            preferredStyle: .alert)
        save.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        save.addAction(UIAlertAction(title: CWL("保存并绑定"), style: .default) { [weak self] _ in
            guard let self, self.outputMode == .niu, self.selectedNiuLinkMode == mode,
                  !self.running, !self.waitingForNetwork else { return }
            if existing == nil {
                guard !WiFiPresetStore.presets().contains(where: { $0.ssid == ssid }) else { return }
                do {
                    try WiFiCredentials.save(password, for: ssid)
                    WiFiPresetStore.upsert(ssid: ssid, channel: 36, isOpen: false)
                    NiuWLANHistory.invalidateConfirmed(ssid: ssid)
                } catch { self.niuSetupNote(CWL("未能保存此网络。")); return }
            }
            NiuWiFiJoin.bind(ssid, to: mode)
            recordNiuWLANSaved(ssid: ssid, mode: mode)
            clearNiuTransientAddress(cancelAutoJoin: true)
            self.reloadVisibleSettings()
            if WiFiCredentials.isTemporary(for: ssid) { self.niuSetupNote(WiFiCredentials.temporaryNotice) }
        })
        (self.settingsNavigation?.topViewController ?? self).present(save, animated: true)
    }

    private func useCurrentNiuDashboard() {
        let host = settingsNavigation?.topViewController ?? self
        Task { @MainActor [weak self, weak host] in
            let current = await NEHotspotNetwork.fetchCurrent()
            guard let self, let host, host.viewIfLoaded?.window != nil, host.presentedViewController == nil,
                  self.outputMode == .niu, self.selectedNiuLinkMode == .instrumentWiFi,
                  !self.running, !self.waitingForNetwork else { return }
            guard let ssid = current?.ssid, ssid.hasPrefix("NIU Link+ "),
                  !ssid.dropFirst("NIU Link+ ".count).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ssid != NiuNetworkProfile.exampleSSID else {
                self.niuSetupNote(CWL("未读取到当前 NIU Link+ 热点，请确认 Wi-Fi 和定位权限，或使用二维码。"))
                return
            }
            if let saved = try? WiFiCredentials.password(for: ssid), !saved.isEmpty {
                self.confirmNiuJoin(ssid: ssid, password: saved, mode: .instrumentWiFi)
                return
            }
            let prompt = UIAlertController(title: ssid, message: CWL("请输入仪表热点密码，或取消后扫描仪表二维码。"),
                                           preferredStyle: .alert)
            prompt.addTextField { field in
                field.isSecureTextEntry = true
                field.placeholder = CWL("WPA2 密码")
            }
            prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
            prompt.addAction(UIAlertAction(title: CWL("下一步"), style: .default) { [weak self, weak prompt] _ in
                guard let self, let password = prompt?.textFields?.first?.text else { return }
                prompt?.textFields?.first?.text = ""
                self.confirmNiuJoin(ssid: ssid, password: password, mode: .instrumentWiFi)
            })
            host.present(prompt, animated: true)
        }
    }

    private func chooseNiuNetwork() {
        guard !running, !waitingForNetwork else { return }
        let mode = selectedNiuLinkMode
        let host = settingsNavigation?.topViewController ?? self
        let hotspot = mode == .phoneHotspot
        let alert = UIAlertController(title: CWL("启动时加入 Wi-Fi"),
            message: hotspot
                ? CWL("iOS 不能创建本机热点。请在系统设置中手动开启个人热点，让仪表连接手机；手机不能加入自己的热点。")
                : CWL("选择已保存的 Wi-Fi 预设。启动本机 CarPlay 时会先请求加入该网络，并使用该预设的网络信息。系统可能要求确认。重签需包含热点配置和 Wi-Fi 信息权限。"),
            preferredStyle: .alert)
        if !hotspot {
            if mode == .instrumentWiFi {
                alert.addAction(UIAlertAction(title: CWL("读取当前 NIU Link+ 热点"), style: .default) { [weak self] _ in
                    self?.useCurrentNiuDashboard()
                })
            }
            #if !targetEnvironment(macCatalyst)
            if DataScannerViewController.isSupported {
                alert.addAction(UIAlertAction(title: CWL("扫描 Wi-Fi 二维码"), style: .default) { [weak self] _ in
                    self?.scanNiuNetwork(mode)
                })
            }
            #endif
            for entry in niuWLANHistoryEntries(for: mode) {
                let presetStillExists = WiFiPresetStore.presets().contains { $0.ssid == entry.ssid }
                guard presetStillExists else { continue }
                let suffix = entry.confirmedSuccess ? CWL(" · 已确认成功") : CWL(" · 已保存")
                alert.addAction(UIAlertAction(title: CWL("本车记录：") + entry.ssid + suffix, style: .default) { [weak self] _ in
                    guard let self, self.selectedNiuLinkMode == mode, !self.running, !self.waitingForNetwork else { return }
                    NiuWiFiJoin.bind(entry.ssid, to: mode)
                    self.recordNiuWLANSaved(ssid: entry.ssid, mode: mode)
                    self.clearNiuTransientAddress(cancelAutoJoin: true)
                    self.reloadVisibleSettings()
                })
            }
            for preset in WiFiPresetStore.presets() {
                alert.addAction(UIAlertAction(title: preset.ssid, style: .default) { [weak self] _ in
                    guard let self, self.selectedNiuLinkMode == mode, !self.running, !self.waitingForNetwork else { return }
                    NiuWiFiJoin.bind(preset.ssid, to: mode)
                    self.recordNiuWLANSaved(ssid: preset.ssid, mode: mode)
                    self.clearNiuTransientAddress(cancelAutoJoin: true)
                    self.reloadVisibleSettings()
                })
            }
            alert.addAction(UIAlertAction(title: CWL("管理 Wi-Fi 预设"), style: .default) { [weak self] _ in
                guard let self else { return }
                self.settingsNavigation?.pushViewController(self.presetsPage(), animated: true)
            })
            alert.addAction(UIAlertAction(title: CWL("仅使用当前网络"), style: .default) { [weak self] _ in
                NiuWiFiJoin.bind(nil, to: mode)
                self?.clearNiuTransientAddress(cancelAutoJoin: true)
                self?.reloadVisibleSettings()
            })
        }
        alert.addAction(UIAlertAction(title: CWL("关闭"), style: .cancel))
        host.present(alert, animated: true)
    }

    /// Return true when this attempt owns startup, including an explicit failure.
    private func beginNiuNetworkJoinIfNeeded() -> Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        let mode = NiuWifiLinkSettings.load().mode
        guard let ssid = niuScopedJoinName(for: mode) else {
            if NiuWiFiJoin.name(mode) != nil, mode == .instrumentWiFi || mode == .joinedNetwork {
                log(CWL("小牛投屏：") + CWL("已保存的 Wi-Fi 选择不属于当前车辆或型号，已停止自动加入。请重新选择、扫码或手填。"))
                statusLabel.text = CWL("已保存的 Wi-Fi 选择不属于当前车辆/型号，请重新选择、扫码或手填。")
                logNiuBlocked(.vehicleMismatch, mode: mode)
                return true
            }
            return false
        }
        guard let preset = WiFiPresetStore.presets().first(where: { $0.ssid.utf8.elementsEqual(ssid.utf8) }) else {
            if applyNiuWLANFallback(failedSSID: ssid, mode: mode,
                                    reason: CWL("绑定的网络已删除。")) { return true }
            statusLabel.text = CWL("绑定的网络已删除，请重新选择 Wi-Fi 预设。")
            return true
        }
        let config: NEHotspotConfiguration
        if preset.isOpen {
            config = NEHotspotConfiguration(ssid: ssid)
        } else {
            guard let password = try? WiFiCredentials.password(for: ssid),
                  (8...63).contains(password.utf8.count) else {
                if applyNiuWLANFallback(failedSSID: ssid, mode: mode,
                                        reason: CWL("绑定的网络缺少可用密码。")) { return true }
                statusLabel.text = CWL("请在 Wi-Fi 预设中重新保存该网络密码。")
                return true
            }
            config = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        }
        config.joinOnce = true
        let diagnosticToken = startNiuSetupDiagnostic(mode: mode)
        updateNiuSetupDiagnostic(token: diagnosticToken) { diagnostic in
            let now = ProcessInfo.processInfo.systemUptime
            diagnostic.skip(.bluetoothPreparation)
            diagnostic.skip(.authorization)
            diagnostic.skip(.configurationSubmission)
            diagnostic.skip(.configurationReuse)
            diagnostic.begin(.networkJoin, at: now)
            diagnostic.pending(.networkJoin, detail: "等待系统加入绑定网络", at: now)
        }
        let request = UUID()
        niuJoinRequest = request
        waitingForNetwork = true
        modeControl.isEnabled = false
        setEditing(false)
        startButton.setTitle(CWL("取消连接"), for: .normal)
        statusLabel.text = CWL("正在请求加入小牛投屏网络，请留意系统确认…")
        networkStartupTask?.cancel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 40) { [weak self] in
            guard let self, self.niuJoinRequest == request else { return }
            self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                              stage: .networkJoin,
                                              detail: "系统入网超时")
            self.failNiuJoin(CWL("入网超时，请确认仪表网络已开启，或切换到「仅使用当前网络」。"))
            _ = self.applyNiuWLANFallback(failedSSID: ssid, mode: mode, reason: NiuProvisioningBlockReason.timedOut.message)
        }
        networkStartupTask = Task { [weak self] in
            let current = await NEHotspotNetwork.fetchCurrent()
            guard self?.niuJoinRequest == request, !Task.isCancelled else { return }
            if current?.ssid.utf8.elementsEqual(ssid.utf8) != true {
                do {
                    try await NEHotspotConfigurationManager.shared.apply(config)
                } catch {
                    guard let self, self.niuJoinRequest == request, !Task.isCancelled else { return }
                    if (error as NSError).code != NEHotspotConfigurationError.alreadyAssociated.rawValue {
                        self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                          stage: .networkJoin,
                                                          detail: "系统未加入网络")
                        self.failNiuJoin(CWL("系统未加入网络。请核对预设、系统确认和热点配置签名权限，或改为手动连接。"))
                        _ = self.applyNiuWLANFallback(failedSSID: ssid, mode: mode, reason: NiuProvisioningBlockReason.notConnected.message)
                        return
                    }
                }
            }
            guard self?.niuJoinRequest == request, !Task.isCancelled else { return }
            self?.statusLabel.text = CWL("正在核对 Wi-Fi 名称和本机地址…")
            self?.updateNiuSetupDiagnostic(token: diagnosticToken) { diagnostic in
                diagnostic.pending(.address, detail: "正在核对网络名称与本机地址",
                                   at: ProcessInfo.processInfo.systemUptime)
            }
            var confirmation = NiuWiFiJoin.Confirmation(ssid: ssid)
            for _ in 0..<24 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, self?.niuJoinRequest == request else { return }
                let network = await NEHotspotNetwork.fetchCurrent()
                guard let self, !Task.isCancelled, self.niuJoinRequest == request else { return }
                guard self.outputMode == .niu, NiuWifiLinkSettings.load().mode == mode,
                      NiuWiFiJoin.name(mode) == ssid, self.modeControl.selectedSegmentIndex == 1 else {
                    self.cancelActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                        stage: .networkJoin,
                                                        detail: "连接方式或绑定变化")
                    self.failNiuJoin(CWL("连接方式已更改，已取消入网。"))
                    return
                }
                let local = ReceiverConfiguration.wifiIPv4Address()
                guard confirmation.observe(network: network?.ssid, local: local),
                      UIApplication.shared.applicationState == .active else { continue }
                self.niuJoinRequest = nil
                self.waitingForNetwork = false
                self.modeControl.isEnabled = true
                self.setEditing(true)
                self.startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
                self.applyWiFiPreset(preset)
                self.updateNiuSetupDiagnostic(token: diagnosticToken) { diagnostic in
                    let now = ProcessInfo.processInfo.systemUptime
                    diagnostic.complete(.networkJoin, at: now)
                    diagnostic.complete(.address, at: now)
                    diagnostic.begin(.firstFrame, at: now)
                    diagnostic.pending(.firstFrame, detail: "等待启动投屏", at: now)
                }
                self.log(CWL("小牛投屏：已核对目标 Wi-Fi 和本机地址，继续检查仪表路由。"))
                self.continuingNiuJoin = true
                self.toggleReceiver()
                self.continuingNiuJoin = false
                return
            }
            guard !Task.isCancelled, self?.niuJoinRequest == request else { return }
            self?.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                               stage: .address,
                                               detail: "未确认目标网络或本机 IPv4")
            self?.failNiuJoin(CWL("未能确认目标 Wi-Fi 或 IPv4。请检查 Wi-Fi 信息权限，或改为「仅使用当前网络」。"))
            if let self {
                _ = self.applyNiuWLANFallback(failedSSID: ssid, mode: mode, reason: NiuProvisioningBlockReason.timedOut.message)
            }
        }
        return true
        #endif
    }

    private func failNiuJoin(_ reason: String) {
        stop()
        statusLabel.text = reason
        log(CWL("小牛投屏：") + reason)
    }

    private func waitForLocalNetwork(waitingForVehicle: Bool) {
        updateProjectionActivity("connecting")
        waitingForNetwork = true
        modeControl.isEnabled = false
        setEditing(false)
        startButton.setTitle(CWL("取消连接"), for: .normal)
        statusLabel.text = waitingForVehicle
            ? CWL("正在连接车辆。请在系统设置加入仪表 Wi-Fi。")
            : (outputMode == .niu ? niuLocalNetworkMessage(timedOut: false)
                                  : CWL("正在等待 Wi-Fi 分配 IP 地址…"))
        networkStartupTask?.cancel()
        if outputMode == .niu, let token = activeNiuSetupDiagnosticToken() {
            updateNiuSetupDiagnostic(token: token) { diagnostic in
                let now = ProcessInfo.processInfo.systemUptime
                diagnostic.begin(.address, at: now)
                diagnostic.pending(.address, detail: "等待本机地址", at: now)
            }
        }
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            for _ in 0..<(waitingForVehicle ? 120 : 20) {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                let address = self.localCarPlayAddress
                if let address, address == candidate, UIApplication.shared.applicationState == .active {
                    self.waitingForNetwork = false
                    self.modeControl.isEnabled = true
                    self.setEditing(true)
                    if self.outputMode == .niu, let token = self.activeNiuSetupDiagnosticToken() {
                        self.updateNiuSetupDiagnostic(token: token) { diagnostic in
                            let now = ProcessInfo.processInfo.systemUptime
                            diagnostic.complete(.address, at: now)
                            diagnostic.begin(.firstFrame, at: now)
                            diagnostic.pending(.firstFrame, detail: "等待启动投屏", at: now)
                        }
                    }
                    self.restartingAutomatically = self.networkRestartCount > 0
                    self.toggleReceiver()
                    self.restartingAutomatically = false
                    if !self.running, !self.waitingForNetwork { self.endProjectionActivity() }
                    return
                }
                candidate = address
            }
            guard let self else { return }
            if self.outputMode == .niu {
                self.failActiveNiuSetupDiagnostic(token: self.activeNiuSetupDiagnosticToken(),
                                                  stage: .address,
                                                  detail: "未获得本机网络地址")
            }
            self.stop()
            self.statusLabel.text = self.outputMode == .niu
                ? self.niuLocalNetworkMessage(timedOut: true)
                : CWL("未获得 Wi-Fi 地址。请连接正确的 Wi-Fi 后重试。")
        }
    }

    private func watchStartupAddress(_ initialAddress: String) {
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            var stableSamples = 0
            var lostAddress = false
            var elapsedSamples = 0
            for _ in 0..<90 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self, self.running, !self.displayedVideo else { return }
                elapsedSamples += 1
                let address = self.localCarPlayAddress
                self.refreshNetworkAddresses()
                if address == nil { lostAddress = true }
                if address != candidate { candidate = address; stableSamples = 0 }
                stableSamples += 1
                // 地址没变但 iOS 一直不来连控制连接时（实车日志：0x4301 反复发、
                // 无「收到控制连接」、15 秒首帧超时），等下去不会自愈：6 秒无画面
                // 就整会话重启，最多 2 次，与地址切换共用同一计数。
                let stalled = self.outputMode == .niu && elapsedSamples >= 12
                guard let address, address != initialAddress || lostAddress || stalled,
                      stableSamples >= 3,
                      self.networkRestartCount < 2, UIApplication.shared.applicationState == .active else { continue }
                self.networkRestartCount += 1
                self.log(stalled && address == initialAddress && !lostAddress
                    ? CWL("启动 6 秒仍无 CarPlay 画面，自动重新连接（{1}/2）", [String(self.networkRestartCount)])
                    : CWL("启动期间 Wi-Fi 已切换或恢复，使用当前地址重新连接 CarPlay"))
                self.stop(keepVehicleNavigation: true)
                self.restartingAutomatically = true
                self.toggleReceiver()
                self.restartingAutomatically = false
                return
            }
        }
    }

    private func stop(keepVehicleNavigation: Bool = false, preservingBackgroundAudio: Bool = false,
                      preservingProjectionActivity: Bool = false, allowInstrumentAutoRestart: Bool = false) {
        if outputMode == .niu {
            niuOutputSessionID = nil
            niuOutputDiagnosticToken = nil
            niuRuntimeStatus = nil
            activeNiuLocalAddress = nil
        }
        cancelActiveNiuSetupDiagnostic(detail: "已停止或重连")
        removeBLEConnection()
        if !preservingProjectionActivity && !allowInstrumentAutoRestart {
            networkBluetooth?.releaseNetworkSession()
            networkBluetooth = nil
        }
        cancelDashboardSearch()
        transientNiuTarget = nil
        transientNiuSource = nil
        niuJoinRequest = nil
        cancelNiuDashboardAutoJoin()
        if !preservingProjectionActivity {
            endWidgetSession()
            endProjectionActivity()
        }
        handlebarBluetooth.stop()
        if !keepVehicleNavigation { stopVehicleProjection() }
        instrumentAutoStartGeneration = UUID()
        instrumentAutoStartSuppressed = allowInstrumentAutoRestart ? nil : instrumentAutoStartEndpoint()?.key
        if !keepVehicleNavigation {
            antBMS.setReceiving(false)
        }
        localStartupID = nil
        receiver.onProjectionVideoReady = nil
        networkStartupTask?.cancel()
        networkStartupTask = nil
        waitingForNetwork = false
        clearStartupHint()
        airPlayReady = false
        airPlayItemObservation = nil
        airPlayRouteObservation = nil
        airPlayTimeObservation = nil
        airPlayHealthTimer?.invalidate(); airPlayHealthTimer = nil
        airPlayLastVideoAt = nil; airPlayWaitingSince = nil
        airPlaySourceWasStale = false
        airPlayPlayer?.pause()
        airPlayPlayer?.replaceCurrentItem(with: nil)
        airPlayPlayer?.allowsExternalPlayback = false
        airPlayPlayer = nil
        airPlayStreamID = nil; airPlayStreamURL = nil
        airPlayRetryButton.isHidden = true
        updateAirPlayStatus(CWL("等待启动 CarPlay。"))
        updateCarLifeStatus(CWL("等待启动 CarPlay。"))
        updateCarLinkStatus(CWL("等待启动 CarPlay。"))
        carLinkPairingAlert?.dismiss(animated: true)
        running = false
        ae6MemoryTimer?.invalidate(); ae6MemoryTimer = nil
        sessionHasVehicleButton = false
        screenAdaptation?.cancel(); screenAdaptation = nil
        reportedScreen = nil; primaryViewer = nil; pendingRestartReason = nil
        instrumentRecoveryDeferred = false
        pictureInPicture.stop { [weak self] in
            guard let self, !self.running else { return }
            if !preservingBackgroundAudio { self.keepAlive.stop() }
            self.hideFullscreen()
            self.videoSurface.reset()
            self.inlineVideoContainer.isHidden = true
        }
        skippedLocalVideo = false
        videoActions.isHidden = true; controlBar.isHidden = true
        hondaMirrorButton.isHidden = true
        hondaMirrorButton.isEnabled = true
        hondaMirrorButton.setTitle(CWL("恢复仪表投屏页"), for: .normal)
        displayedVideo = false; didRequestImmediatePiP = false
        independentCoordinator.stop(reason: nil)
        independentWifiSessionID = nil
        independentPanel.updatePreview(nil)
        receiver.onListening = nil; bluetooth.stop(); sameDevice.stop(); controlBrowser.stop(); receiver.stop()
        receiverBrowser.stop()
        modeControl.isEnabled = true
        UIApplication.shared.isIdleTimerDisabled = false; setEditing(true)
        modeChanged()
        updateIndependentPanelState()
        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("已停止")
        log(CWL("CarPlay 接收已停止"))
    }

    private func clearStartupHint() {
        startupHintTask?.cancel()
        startupHintTask = nil
        startupHintGeneration = UUID()
        startupHint.text = nil
        startupHint.isHidden = true
    }

    private func scheduleStartupHint() {
        guard modeControl.selectedSegmentIndex == 1, startupHintTask == nil else { return }
        let generation = startupHintGeneration
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.startupHintGeneration == generation, self.running,
                  !self.displayedVideo, self.modeControl.selectedSegmentIndex == 1 else { return }
            self.startupHint.text = CWL("连接较久时，可尝试在系统设置中关闭再打开 Wi-Fi。当前仍在继续连接。")
            self.startupHint.isHidden = false
        }
        startupHintTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: task)
    }
    private var isZeehoAutoStartOutput: Bool {
        outputMode.zeehoProfile != nil && outputMode != .qjSaisai450
    }
    private var supportsInstrumentAutoStart: Bool {
        outputMode.cfmoto || isZeehoAutoStartOutput || outputMode == .tailing ||
            outputMode.ninebotMode != nil || outputMode == .shouqu || outputMode.motorcycleProfile?.autoStartPxcProfile != nil
    }
    private func instrumentAutoStartEndpoint() -> (local: String, targets: [String], key: String, phoneType: PxcAutoStartProbe.PhoneType, ninebot: NinebotOutput.Mode?, shouqu: Bool, easyConn: CfmotoProfile?)? {
        let ninebot = outputMode.ninebotMode
        let shouqu = outputMode == .shouqu
        let easyConn = outputMode.motorcycleProfile?.autoStartPxcProfile
        guard supportsInstrumentAutoStart,
              let local = ReceiverConfiguration.wifiIPv4Address() else { return nil }
        let field: UITextField
        switch outputMode {
        case .tailing: field = tailingAddressField
        case .ninebot, .ninebotSeven, .ninebot43: field = activeNinebotAddressField
        case .shouqu: field = motorcycleAddressField
        case _ where easyConn != nil: field = motorcycleAddressField
        default: field = outputMode.cfmoto ? cfmotoAddressField : activeZeehoAddressField
        }
        let typed = importedVehicle?.address ?? field.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targets: [String]
        if isZeehoAutoStartOutput && usesAutomaticZeehoAddress {
            targets = TailingDiscovery.autoStartCandidates(localIP: local)
        } else if let target = typed.isEmpty ? PxcConnection.gateway(for: local) : typed {
            targets = [target]
        } else {
            return nil
        }
        guard !targets.isEmpty else { return nil }
        if outputMode == .nwt150Pro2025,
           !targets.allSatisfy({ $0 != local && TailingDiscovery.isOnSameSubnet(localIP: local, peerIP: $0) }) { return nil }
        return (local, targets, "\(outputMode.rawValue):\(local):\(targets.joined(separator: ","))",
                outputMode.cfmoto ? .android : .iOS, ninebot, shouqu, easyConn)
    }
    @objc private func instrumentAutoStartChanged(_ sender: UISwitch) {
        let enabled = sender.isOn
        instrumentAutoStartSwitch.setOn(enabled, animated: false)
        connectionAutoStartSwitch.setOn(enabled, animated: false)
        UserDefaults.standard.set(enabled, forKey: "experimentalInstrumentAutoStart")
        instrumentAutoStartGeneration = UUID()
        instrumentAutoStartSuppressed = nil
        ensureInstrumentAutoStartTimer()
    }
    private func ensureInstrumentAutoStartTimer() {
        guard instrumentAutoStartSwitch.isOn, UIApplication.shared.applicationState == .active else {
            instrumentAutoStartTimer?.invalidate(); instrumentAutoStartTimer = nil
            return
        }
        guard instrumentAutoStartTimer == nil else { return }
        instrumentAutoStartTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.probeInstrumentAutoStart()
        }
    }
    private func probeInstrumentAutoStart() {
        if !outputMode.cfmoto, ReceiverConfiguration.wifiIPv4Address() == nil {
            instrumentAutoStartSuppressed = nil
        }
        guard instrumentAutoStartSwitch.isOn, !instrumentAutoStartProbing, !running, !waitingForNetwork,
              modeControl.selectedSegmentIndex == 1, identity != nil,
              UIApplication.shared.applicationState == .active, presentedViewController == nil,
              let endpoint = instrumentAutoStartEndpoint(), endpoint.key != instrumentAutoStartSuppressed else { return }
        // Validate all normal start requirements before sending an experimental discovery request.
        if needsNetworkDetails {
            guard !(ssidField.text ?? "").isEmpty, openNetworkSwitch.isOn || !(passwordField.text ?? "").isEmpty else { return }
        }
        guard (1...196).contains(Int(channelField.text ?? "") ?? 36) else { return }
        instrumentAutoStartProbing = true
        let generation = instrumentAutoStartGeneration
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let verified = endpoint.targets.contains {
                if let mode = endpoint.ninebot {
                    return NinebotOutput.verifyInstrument(localIP: endpoint.local, targetIP: $0, mode: mode)
                }
                if let profile = endpoint.easyConn {
                    let variant = profile.pxcVariant
                    let advertised = variant.skipsEasyConnDiscovery ? nil :
                        EasyConnDiscovery.find(expected: $0, timeout: 1.5, decodesVogeTXT: variant == .voge250RR)
                    return PxcAutoStartProbe.verify(localIP: endpoint.local, targetIP: $0,
                        port: advertised?.port ?? 10930, phoneType: variant == .zontes150D ? .iOS : .android,
                        package: profile.packageOverride ?? variant.packageName ?? advertised?.package)
                }
                let hello = endpoint.shouqu ? (try? ShouquProtocol.hello) : nil
                return PxcAutoStartProbe.verify(localIP: endpoint.local, targetIP: $0,
                                                phoneType: endpoint.phoneType, hello: hello)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.instrumentAutoStartProbing = false
                guard verified, generation == self.instrumentAutoStartGeneration,
                      self.instrumentAutoStartSwitch.isOn, !self.running, !self.waitingForNetwork,
                      self.modeControl.selectedSegmentIndex == 1,
                      UIApplication.shared.applicationState == .active, self.presentedViewController == nil,
                      self.instrumentAutoStartEndpoint()?.key == endpoint.key else { return }
                self.instrumentAutoStartSuppressed = endpoint.key
                self.log("实验自动启动：已收到当前档位的仪表探测应答，启动本机 CarPlay")
                self.toggleReceiver()
            }
        }
    }
    @objc private func modeChanged() {
        stopVogeTestPattern()
        ensureInstrumentAutoStartTimer()
        if UIDevice.current.userInterfaceIdiom == .phone { modeControl.selectedSegmentIndex = 1 }
        UserDefaults.standard.set(modeControl.selectedSegmentIndex, forKey: "connectionMode")
        let local = modeControl.selectedSegmentIndex == 1
        let remote = modeControl.selectedSegmentIndex == 2
        receiverBrowser.stop(); remoteTarget = nil
        receiverPicker.isHidden = !remote
        if remote {
            receiverPicker.menu = nil; receiverPicker.isEnabled = false
            receiverPicker.setTitle(CWL("正在搜索 iPad 接收端…"), for: .normal)
            receiverBrowser.start()
        }
        let title = remote ? CWL("连接到 iPad") : local ? CWL("本机 CarPlay") : CWL("CarPlay 接收屏")
        let headingText = NSMutableAttributedString(string: title)
        if local, let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            headingText.append(NSAttributedString(string: "（\(version)）", attributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold),
                .foregroundColor: UIColor.secondaryLabel
            ]))
        }
        heading.attributedText = headingText
        explanation.text = remote ? CWL("选择一台 iPad，把这台 iPhone 的 CarPlay 投送到它的屏幕。")
            : local ? CWL("无需外接盒子，直接在这台 iPhone 上启动并显示 CarPlay。") : CWL("接收另一台 iPhone 的导航、音乐和触控画面。")
        connectionHelp.text = remote
            ? CWL("让 iPhone 和 iPad 连接同一个 Wi-Fi。")
            : local ? CWL("先在系统设置连接 Wi-Fi，再在 CarWithin 选择对应预设。")
            : CWL("先启动此接收屏，再从另一台 iPhone 发起连接。")
        refreshNetworkSummary()
        refreshVideoOutputSummary()
        startButton.isEnabled = identity != nil
        startButton.configuration?.image = UIImage(systemName: "play.fill")
        startButton.setTitle(remote ? CWL("连接到 iPad") : local ? CWL("启动本机 CarPlay") : CWL("启动 CarPlay 接收屏"), for: .normal)
        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : remote ? CWL("请选择接收端") : CWL("准备就绪")
        updateIndependentPanelState()
        refreshCurrentNetwork(requestPermission: false)
    }
    private func setEditing(_ value: Bool) {
        [nameField, ipField, ssidField, passwordField, channelField, videoOutputPortField, secureVideoOutputPortField].forEach { $0.isEnabled = value }
        openNetworkSwitch.isEnabled = value
        videoOutputSwitch.isEnabled = value && outputMode == .browser
        orientationControl.isEnabled = value
        resolutionControl.isEnabled = value
        aspectRatioControl.isEnabled = value
        frameRateControl.isEnabled = value
        codecControl.isEnabled = value
        [sizeModeControl, iconSizeControl, performanceControl].forEach { $0.isEnabled = value }
        [autoRestartSwitch, showTouchesSwitch, carButtonSwitch].forEach { $0.isEnabled = value }
        driveControl.isEnabled = value
        bluetoothSetupSwitch.isEnabled = value
        transportProbeButton.isEnabled = value
        headUnitOutput.isEnabled = value
        vogeTestPatternButton.isEnabled = value
        zeehoAddressField.isEnabled = value
        zeehoSEPlusAddressField.isEnabled = value
        qjZeehoAddressField.isEnabled = value
        zeehoSEPlusAutomaticSwitch.isEnabled = value
        zeeho62AutomaticSwitch.isEnabled = value
        zeehoSEPlusFrameRateControl.isEnabled = value
        zeehoSEPlusCanvasControl.isEnabled = value
        zeehoSEPlusVideoModeControl.isEnabled = value
        motorcycleAddressField.isEnabled = value
        eryaVideoPortField.isEnabled = value; eryaControlPortField.isEnabled = value
        zeehoAE4iFrameRateControl.isEnabled = value
        zeehoAE4iBitrateControl.isEnabled = value
        zeehoAE4iEncodeProfileControl.isEnabled = value
        cfmotoAddressField.isEnabled = value
        eylinkAddressField.isEnabled = value
        ninebotAddressField.isEnabled = value
        ninebot43AddressField.isEnabled = value
        refreshNinebotQuickRePairButton()
        tailingAddressField.isEnabled = value
        tailingSevenAddressField.isEnabled = value
        niuAddressField.isEnabled = value
        niuMotionRefreshSwitch.isEnabled = value
        niuLinkModeControl.isEnabled = value
        ninebotVehicleAutoWakeSwitch.isEnabled = value
        zxmotoAddressField.isEnabled = value
        zxmotoPortField.isEnabled = value
        carLifeAddressField.isEnabled = value
        carLinkHeadUnitAddressField.isEnabled = value
    }
    @objc private func willResignActive() {
        guard running else { return }
        if independentCoordinator.isRunningIndependent {
            // 独立来源不使用 CarPlay 音频/画中画保活；手机整屏由直播扩展继续 Wi-Fi 输出。
            return
        }
        if widgetSession { saveWidgetPreview() }
        // Normally already running; retry if foreground activation failed.
        if keepAliveSwitch.isOn { keepAlive.start() }
        if pausesLocalPreviewWhenInactive {
            receiver.setLocalVideoEnabled(false)
            skippedLocalVideo = true
            pictureInPicture.stop { [weak self] in
                guard let self, self.running, self.skippedLocalVideo else { return }
                self.videoSurface.suspendForExternalOutput()
            }
            log("极核仪表继续输出，手机预览已暂停；启用 BMS 卡片时使用兼容转码")
            return
        }
        pictureInPicture.awaitAutomaticStart()
    }
    @objc private func becameActive() {
        if let form = settingsReturnWiFiForm {
            settingsReturnWiFiForm = nil
            readWiFiNameAfterSettingsReturn(for: form)
        }
        if running, independentCoordinator.isRunningIndependent {
            refreshNetworkAddresses()
            updateIndependentPanelState()
            return
        }
        refreshNetworkAddresses()
        refreshProjectionActivity()
        runPendingProjectionCommand()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.checkForUpdates(manual: false)
            self?.checkForVehiclePresetUpdates()
        }
        pictureInPicture.returnedToForeground()
        receiver.setLocalVideoEnabled(true)
        if running { UIApplication.shared.isIdleTimerDisabled = true }
        resumeLocalVideo()
        pictureInPicture.contentDidChange()
        pictureInPicture.sourceMayBeReady()
        if running, keepAliveSwitch.isOn { keepAlive.start() }
        if instrumentRecoveryDeferred, let instrument = instrumentSourceRecovery {
            instrumentRecoveryDeferred = false
            restartCarPlay(reason: "\(instrument.name)仪表已回连，正在恢复 CarPlay 视频源", recoveringInstrument: instrument)
        } else if let reason = pendingRestartReason {
            pendingRestartReason = nil
            restartCarPlay(reason: reason, forPerformance: true)
        } else {
            scheduleScreenAdaptation()
        }
        revalidateNiuRouteAfterForeground()
    }
    @objc private func pictureInPictureTimingChanged() {
        widgetPiPOnExit = false
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        didRequestImmediatePiP = false
        pictureInPicture.cancelPendingStart()
        updatePictureInPicturePolicy()
    }

    private func updatePictureInPicturePolicy() {
        if outputMode == .zeehoSEPlus {
            pictureInPicture.setAutomatic(false)
            return
        }
        // A widget launch requests PiP on Home only for this session.
        let timing = widgetPiPOnExit ? 1 : pictureInPictureTiming.selectedSegmentIndex
        pictureInPicture.setAutomatic(running && displayedVideo && timing != 0)
        guard running, displayedVideo, timing == 2, !didRequestImmediatePiP,
              presentedViewController == nil else { return }
        didRequestImmediatePiP = true
        _ = pictureInPicture.start()
    }

    // MARK: Follow the head unit

    private func browserReportedDisplay(_ display: BrowserDisplay?, viewerID: UUID?) {
        guard running else { return }
        reportedScreen = display.map(CarScreenStore.record)
        primaryViewer = viewerID
        refreshScreenMenu()
        scheduleScreenAdaptation()
    }

    private func scheduleScreenAdaptation() {
        screenAdaptation?.cancel(); screenAdaptation = nil
        guard running, reportedScreen != nil, modeControl.selectedSegmentIndex == 1 else { return }
        // Refresh rate and viewport reports can arrive separately. Apply the settled plan once.
        let work = DispatchWorkItem { [weak self] in self?.adaptToPrimaryScreen() }
        screenAdaptation = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func adaptToPrimaryScreen() {
        guard running, UIApplication.shared.applicationState == .active,
              let screen = reportedScreen, let live = liveDisplay else { return }
        let wanted = planDisplay(for: screen)
        // Ignore differences under 4 %: rounding, or a browser bar appearing.
        func near(_ a: Int, _ b: Int) -> Bool { abs(a - b) * 25 <= max(a, b) }
        let sizeChanged = !(near(wanted.width, live.width) && near(wanted.height, live.height))
        var changes: [String] = []
        if sizeChanged { changes.append("\(live.width)×\(live.height) → \(wanted.width)×\(wanted.height)") }
        if wanted.fps != live.fps { changes.append("\(live.fps) → \(wanted.fps) FPS") }
        if wanted.codec != live.codec { changes.append("\(live.codec.displayName) → \(wanted.codec.displayName)") }
        if wanted.iconWidthMM != live.iconWidthMM { changes.append(CWL("图标大小")) }
        guard !changes.isEmpty else { return }
        restartCarPlay(reason: CWL("跟随主接收屏幕（{1}）", [String(describing: changes.joined(separator: "，"))]))
    }
    private func browserStruggling(peer: String, reason: String) {
        log(CWL("浏览器 {1} 持续卡顿（{2}）", [String(describing: peer), String(describing: reason)]))
        guard autoRestartSwitch.isOn, running, lightLevel < 2 else { return }
        lightLevel += 1
        requestRestart(reason: lightLevel == 1 ? CWL("画面卡顿，改用 30 FPS") : CWL("画面卡顿，改用 720P"))
    }
    private func requestRestart(reason: String) {
        guard autoRestarts < 2 else { log(CWL("本次连接已自动重启 2 次，不再重启：{1}", [String(describing: reason)])); return }
        // Restarting off screen would drop the background keep-alive; wait until the app is back.
        guard UIApplication.shared.applicationState == .active else {
            pendingRestartReason = reason; log(CWL("回到 CarWithin 后重启：{1}", [String(describing: reason)])); return
        }
        restartCarPlay(reason: reason, forPerformance: true)
    }
    private func restartCarPlay(reason: String, forPerformance: Bool = false, preservingBackgroundAudio: Bool = false, recoveringInstrument: NativeReceiver.ReconnectingInstrument? = nil) {
        guard running, modeControl.selectedSegmentIndex == 1 else { return }
        if forPerformance {
            guard autoRestarts < 2 else { return }
            autoRestarts += 1
        }
        log(CWL("自动重启 CarPlay：{1}", [String(describing: reason)]))
        let keepScreen = reportedScreen, keepViewer = primaryViewer, level = lightLevel, count = autoRestarts
        let recoveryOutput = outputMode
        let recoveringNinebot = recoveringInstrument == .ninebot
        updateProjectionActivity("reconnecting")
        stop(keepVehicleNavigation: recoveringNinebot, preservingBackgroundAudio: preservingBackgroundAudio,
             preservingProjectionActivity: true)
        let restartID = UUID()
        localStartupID = restartID
        if preservingBackgroundAudio && recoveringInstrument == nil { log(CWL("浏览器已连回，保留后台保持并尝试恢复 CarPlay")) }
        statusLabel.text = CWL("正在按新的画面设置重启 CarPlay…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, !self.running, !self.waitingForNetwork, self.localStartupID == restartID else { return }
            if (preservingBackgroundAudio || recoveringInstrument != nil), self.outputMode != recoveryOutput {
                if recoveringNinebot { self.stopVehicleProjection() }
                self.keepAlive.stop()
                self.endProjectionActivity()
                return
            }
            self.reportedScreen = keepScreen; self.primaryViewer = keepViewer
            self.lightLevel = level; self.autoRestarts = count
            self.restartingAutomatically = true
            self.toggleReceiver()
            self.restartingAutomatically = false
            if !self.running, !self.waitingForNetwork { self.endProjectionActivity() }
            guard preservingBackgroundAudio || recoveringInstrument != nil else { return }
            guard self.running, let attemptID = self.localStartupID, attemptID != restartID else {
                if !self.waitingForNetwork { self.keepAlive.stop() }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                guard let self, self.running, self.localStartupID == attemptID else { return }
                if let recoveringInstrument {
                    guard self.instrumentSourceRecovery == recoveringInstrument else { return }
                    if recoveringNinebot {
                        self.requestRestart(reason: CWL("九号回连后仍未收到 CarPlay 新画面"))
                    } else {
                        self.log("\(recoveringInstrument.name)回连重启后仍未收到 CarPlay 新画面")
                    }
                    return
                }
                guard self.browserBackgroundRecovery == .awaitingVideo else { return }
                self.browserBackgroundRecovery = .timedOut
                self.requestRestart(reason: CWL("浏览器后台恢复未收到画面"))
            }
        }
    }

    /// The car button on the CarPlay home screen: 120 px, a white car on the app's blue.
    private static let carButtonIcon: Data? = {
        let size = CGSize(width: 120, height: 120)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let colors = [UIColor(red: 0.18, green: 0.55, blue: 1, alpha: 1).cgColor, UIColor(red: 0.04, green: 0.32, blue: 0.86, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            let symbol = UIImage(systemName: "car.side.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 58, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            if let symbol {
                symbol.draw(in: CGRect(x: (size.width - symbol.size.width) / 2, y: (size.height - symbol.size.height) / 2,
                                       width: symbol.size.width, height: symbol.size.height))
            }
        }
        return image.pngData()
    }()
    private func resumeLocalVideo() {
        guard running else { return }
        videoSurface.resumeAfterBackground(skippedFrames: skippedLocalVideo)
        skippedLocalVideo = false
    }
    @objc private func foregrounded() {
        ensureInstrumentAutoStartTimer()
        refreshNetworkAddresses()
        guard running else {
            if !waitingForNetwork { modeChanged() }
            return
        }
        // Light/dark changes were ignored while off screen; send the current state once.
        DispatchQueue.main.async { [weak self] in self?.applyAppearance() }
    }
    @objc private func backgrounded() {
        stopVogeTestPattern()
        instrumentAutoStartGeneration = UUID()
        instrumentAutoStartTimer?.invalidate(); instrumentAutoStartTimer = nil
        updateCheckTask?.cancel()
        receiverBrowser.stop()
        guard running else { return }
        if independentCoordinator.isRunningIndependent {
            if independentCoordinator.activeMode == .phoneScreen && independentCoordinator.channel == .wifi {
                log(CWL("手机整屏由直播扩展继续经 Wi-Fi 输出；主 App 可能被挂起，返回后恢复预览。"))
                return
            }
            let message = CWL("独立投屏需要保持 CarWithin 在前台；已进入后台并停止。")
            log(message)
            stop()
            statusLabel.text = message
            return
        }
        // willResignActive may have failed to start it (e.g. the session was busy); try once more
        // before deciding the session cannot survive in the background.
        if keepAliveSwitch.isOn, !keepAlive.isRunning, keepAlive.start() { log(CWL("后台保持在进入后台时重试成功")) }
        if canRunInBackground {
            log(keepAlive.isRunning ? CWL("App 已进入后台，CarPlay 继续运行") : CWL("App 已进入后台，由画中画保持运行"))
        } else {
            log(CWL("App 已进入后台且没有画中画或后台保持，iOS 会挂起 App，已停止 CarPlay"))
            stop()
        }
    }
    private func startAE6MemoryMonitorIfNeeded() {
        guard outputMode == .zeehoAE6 else { return }
        ae6MemoryTimer?.invalidate()
        ae6Pressure = AE6CachePressure()
        ae6MemoryTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] timer in
            guard let self, self.running, self.outputMode == .zeehoAE6 else { timer.invalidate(); return }
            let footprint = ProjectionMemory.footprintMiB()
            if self.ae6Pressure.shouldTrim(footprintMiB: footprint, now: ProcessInfo.processInfo.systemUptime) {
                self.log("极核 AE6 Pro 物理内存持续偏高（\(footprint ?? 0) MiB），请求清理画布缓存")
                self.receiver.discardZeehoRenderCaches()
            }
        }
    }

    private func logInstrumentFootprint() {
        guard running, isZeehoAutoStartOutput, let mib = ProjectionMemory.footprintMiB() else { return }
        log("\(outputMode.title) · 进程物理内存 \(mib) MiB · 前台=\(UIApplication.shared.applicationState == .active)")
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        guard running else { return }
        let state = UIApplication.shared.applicationState
        logInstrumentFootprint()
        if outputMode == .zeehoAE6 { ae6Pressure.recordTrim(at: ProcessInfo.processInfo.systemUptime) }
        if isZeehoAutoStartOutput { receiver.discardZeehoRenderCaches() }
        log("iOS 内存警告 · 投屏运行中 · 前台=\(state == .active)")
    }

    @objc private func copyLog() { UIPasteboard.general.string = lines.joined(separator: "\n") }
    private func log(_ message: String) {
        log(message, completion: nil)
    }
    private func log(_ message: String, completion: (() -> Void)?) {
        let timestamp = logClock.string(from: Date())
        lines.append("\(timestamp)  \(message)"); if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        if logView.window != nil {
            logView.text = lines.joined(separator: "\n")
            if !logView.text.isEmpty { logView.scrollRangeToVisible(NSRange(location: logView.text.utf16.count - 1, length: 1)) }
        }
        LocalDiagnosticLog.append("\(timestamp)  \(message)", completion: completion)
        NSLog("[CarWithin] %@", message)
    }
}

// MARK: - Settings pages

extension ReceiverViewController {
    /// Initial values and change handlers for every setting control. The controls live on the
    /// settings pages; the rest of this controller reads them directly.
    fileprivate func configureSettingsControls() {
        let brands: [(String, [HeadUnitOutput])] = [
            (CWL("九号"), [.ninebot43, .ninebot, .ninebotSeven]),
            (CWL("台铃"), [.tailing, .tailingSeven]),
            (CWL("极核"), [.zeeho, .zeehoAE5i, .zeehoSEPlus, .zeehoAE2, .zeehoAE4i, .zeehoAE6, .zeehoAE3]),
            (CWL("春风"), [.cfmoto5, .cfmoto62, .cfmoto700MT, .cfmoto800MT, .cfmoto800MTX, .cfmoto450MT, .cfmoto450NK, .cfmoto675NK, .cfmoto800NKAdvanced, .cfmoto675SRR, .cfmoto500SR]),
            (CWL("首驱"), [.shouqu, .shouqu5, .shouqu5JPEG, .shouqu62]),
            (CWL("本田"), [.ns150la, .sundiroNS125LA, .ns150gx25, .wuyangNWG150, .nwt150Pro2025, .wuyangNWF150]),
            (CWL("高金"), [.storr500]),
            (CWL("赛科龙"), [.zongshenRT150E]),
            (CWL("豪爵"), [.ufr150vvl]),
            (CWL("张雪"), [.zxmoto820r, .zxmoto25, .zxmoto26]),
            (CWL("贝纳利"), [.benelli552X2024, .benelli552X2024Test2, .benelli552X2025, .benelli552X2026, .benelliTRK]), (CWL("无极"), [.vogeDS625X, .vogeDS800X, .vogeSR150C, .voge250RR]),
            (CWL("升仕"), [.zontes150D, .zontes368E, .zontes368G, .zontes703RR]),
            (CWL("钱江"), [.qjSRT550, .qjSaisai450, .qjSaisai600RS]),
            (CWL("凯越"), [.kove625X, .kove650, .kove450Rally, .kove450R, .kove450RR, .kove450RRManIsland2, .kove450RRHighPerf, .kove800X, .kove800XEasyConn, .kove800XTravel24, .kove800XHard]),
            (CWL("摩托莫里尼"), [.moriniXCape1200])
        ]
        var groups = brands.map { ChoiceMenu.Group(title: $0.0, indices: $0.1.map(\.menuIndex)) }
        groups.insert(ChoiceMenu.Group(title: CWL("小牛"), indices: [HeadUnitOutput.niu.menuIndex, HeadUnitOutput.niuBLE.menuIndex]), at: 0)
        headUnitOutput.groups = groups
        // The menu lists the WiFi output as 投屏; the selected title stays 小牛 Wi-Fi 投屏.
        headUnitOutput.setMenuTitle(CWL("蓝牙投屏（实验）"), forSegmentAt: HeadUnitOutput.niuBLE.menuIndex)
        headUnitOutput.setMenuTitle(CWL("Wi-Fi 投屏"), forSegmentAt: HeadUnitOutput.niu.menuIndex)

        let automaticStartEnabled = UserDefaults.standard.bool(forKey: "experimentalInstrumentAutoStart")
        for control in [instrumentAutoStartSwitch, connectionAutoStartSwitch] {
            control.isOn = automaticStartEnabled
            control.addTarget(self, action: #selector(instrumentAutoStartChanged(_:)), for: .valueChanged)
        }
        debugModeSwitch.isOn = LocalDiagnosticLog.isDebugModeEnabled
        debugModeSwitch.addTarget(self, action: #selector(debugModeChanged), for: .valueChanged)
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "didApplyLeftHandDefaultV2") {
            defaults.set(false, forKey: "rightHandDrive"); defaults.set(true, forKey: "didApplyLeftHandDefaultV2")
        }
        if !defaults.bool(forKey: "didApplyBrowserDefaultV3") {
            defaults.set(true, forKey: "videoOutputEnabled"); defaults.set(60, forKey: "displayMaxFPS")
            defaults.set(true, forKey: "didApplyBrowserDefaultV3")
        }
        driveControl.selectedSegmentIndex = defaults.bool(forKey: "rightHandDrive") ? 1 : 0
        driveControl.addTarget(self, action: #selector(driveChanged), for: .valueChanged)
        orientationControl.selectedSegmentIndex = defaults.bool(forKey: "portraitDisplay") ? 1 : 0
        orientationControl.addTarget(self, action: #selector(orientationChanged), for: .valueChanged)
        resolutionControl.selectedSegmentIndex = min(ReceiverConfiguration.resolutions.count - 1, max(0,
            defaults.object(forKey: "displayResolutionIndex") as? Int ?? ReceiverConfiguration.defaultResolutionIndex))
        aspectRatioControl.selectedSegmentIndex = ReceiverConfiguration.aspectRatios.firstIndex {
            $0.title == defaults.string(forKey: "displayAspectRatio")
        }.map { $0 + 1 } ?? 0
        sizeModeControl.selectedSegmentIndex = defaults.object(forKey: "displaySizeMode") as? Int ?? 0
        frameRateControl.selectedSegmentIndex = [0: 0, 30: 1, 60: 2][defaults.object(forKey: "displayMaxFPS") as? Int ?? 60] ?? 2
        codecControl.selectedSegmentIndex = ["auto": 0, "h264": 1, "h265": 2][defaults.string(forKey: "videoCodec") ?? "h264"] ?? 1
        let savedWidth = defaults.object(forKey: "widthPhysicalMM") as? Int ?? CarPlayInfo.defaultWidthPhysicalMM
        iconSizeControl.selectedSegmentIndex = ReceiverConfiguration.iconSizes.firstIndex { $0.widthMM == savedWidth } ?? 1
        performanceControl.selectedSegmentIndex = BrowserPerformance.allCases.firstIndex(of:
            BrowserPerformance(rawValue: defaults.string(forKey: "browserPerformance") ?? "") ?? .auto) ?? 0
        autoRestartSwitch.isOn = defaults.object(forKey: "autoRestart") as? Bool ?? false
        showTouchesSwitch.isOn = defaults.bool(forKey: "showTouches")
        carButtonSwitch.isOn = defaults.object(forKey: "carButton") as? Bool ?? true
        let displayControls: [UIControl] = [resolutionControl, aspectRatioControl, sizeModeControl, frameRateControl, codecControl, iconSizeControl,
                                            performanceControl, autoRestartSwitch, showTouchesSwitch, carButtonSwitch]
        displayControls.forEach { $0.addTarget(self, action: #selector(displaySettingChanged), for: .valueChanged) }
        appearanceControl.selectedSegmentIndex = defaults.integer(forKey: "carPlayAppearance")
        appearanceControl.addTarget(self, action: #selector(appearanceChanged), for: .valueChanged)
        passwordField.isSecureTextEntry = true
        httpsMode.selectedSegmentIndex = HTTPSConfiguration.mode.rawValue
        httpsMode.addTarget(self, action: #selector(httpsModeChanged), for: .valueChanged)
        httpsDomainField.text = HTTPSConfiguration.domain
        httpsDomainField.keyboardType = .URL
        httpsTokenField.isSecureTextEntry = true
        httpsStatus.text = CWL("修改地址或证书后，重新启动 CarPlay 生效。")
        httpsTokenField.text = (try? HTTPSConfiguration.secret("duckToken")).flatMap { String(data: $0, encoding: .utf8) }
        httpsDomainField.addTarget(self, action: #selector(saveHTTPSFields), for: .editingDidEnd)
        httpsTokenField.addTarget(self, action: #selector(saveHTTPSFields), for: .editingDidEnd)
        passwordField.textContentType = .password
        ipField.keyboardType = .decimalPad
        let legacyPiPEnabled = defaults.object(forKey: "pictureInPictureEnabled") as? Bool ?? true
        pictureInPictureTiming.selectedSegmentIndex = defaults.object(forKey: "pictureInPictureTiming") as? Int ?? (legacyPiPEnabled ? 1 : 0)
        pictureInPictureTiming.addTarget(self, action: #selector(pictureInPictureTimingChanged), for: .valueChanged)
        keepAliveSwitch.isOn = defaults.object(forKey: "backgroundKeepAlive") as? Bool ?? true
        keepAliveSwitch.addTarget(self, action: #selector(keepAliveChanged), for: .valueChanged)
        automaticVehiclePresetUpdate.isOn = defaults.object(forKey: Self.vehiclePresetAutoUpdateKey) as? Bool ?? true
        automaticVehiclePresetUpdate.addTarget(self, action: #selector(vehiclePresetUpdateSwitchChanged), for: .valueChanged)
        reloadVehiclePresets()
        let savedOutput = defaults.object(forKey: "headUnitOutputV2") as? Int
        let previousOutput = defaults.object(forKey: "headUnitOutput") as? Int
        let hasSavedOutput = defaults.object(forKey: "headUnitOutputV2") != nil
        let hasPreviousOutput = defaults.object(forKey: "headUnitOutput") != nil
        let hasCarLifePreference = defaults.object(forKey: "carLifeEnabled") != nil
        let legacyOutput: HeadUnitOutput = defaults.bool(forKey: "carLifeEnabled") ? .carLife : .browser
        let migratedOutput = previousOutput.map { $0 == 1 ? HeadUnitOutput.carLife : .browser } ?? legacyOutput
        // 仅当三个旧输出键都不存在（全新安装）时才默认小牛；显式 false 和旧选择保持不变。
        let restoredOutput: HeadUnitOutput
        if !hasSavedOutput, !hasPreviousOutput, !hasCarLifePreference {
            restoredOutput = .niu
        } else {
            restoredOutput = savedOutput.flatMap(HeadUnitOutput.init(rawValue:)) ?? migratedOutput
        }
        // Retired output IDs stay reserved so existing preferences cannot select a different vehicle.
        headUnitOutput.selectedSegmentIndex = HeadUnitOutput.menuOrder.firstIndex(of: restoredOutput) ?? HeadUnitOutput.browser.menuIndex
        if let id = defaults.string(forKey: "importedVehiclePresetID"),
           let index = vehiclePresets.firstIndex(where: { $0.id == id }) {
            headUnitOutput.selectedSegmentIndex = HeadUnitOutput.menuOrder.count + index
        }
        headUnitOutput.addTarget(self, action: #selector(headUnitOutputChanged), for: .valueChanged)
        for (field, key) in [(zeehoAddressField, "zeehoAddress"), (zeehoSEPlusAddressField, "zeehoSEPlusAddress"), (qjZeehoAddressField, "qjZeehoAddress")] {
            field.text = defaults.string(forKey: key) ?? "192.168.0.1"
            field.keyboardType = .decimalPad
            field.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        }
        zeehoSEPlusAutomaticSwitch.isOn = defaults.object(forKey: "zeehoSEPlusAutomaticAddress") as? Bool ?? true
        zeehoSEPlusAutomaticSwitch.addTarget(self, action: #selector(zeehoAutomaticAddressChanged), for: .valueChanged)
        zeeho62AutomaticSwitch.isOn = defaults.object(forKey: "zeeho62AutomaticAddress") as? Bool ?? true
        zeeho62AutomaticSwitch.addTarget(self, action: #selector(zeehoAutomaticAddressChanged), for: .valueChanged)
        let savedZeehoFrameRate = ZeehoFrameRate(rawValue: defaults.integer(forKey: "zeehoSEPlusFrameRate")) ?? .fps30
        zeehoSEPlusFrameRateControl.selectedSegmentIndex = ZeehoFrameRate.allCases.firstIndex(of: savedZeehoFrameRate) ?? 1
        zeehoSEPlusFrameRateControl.addTarget(self, action: #selector(zeehoFrameRateChanged), for: .valueChanged)
        zeehoSEPlusCanvasControl.selectedSegmentIndex = (ZeehoCanvas(rawValue: defaults.integer(forKey: "zeehoSEPlusCanvas")) ?? .wide).rawValue
        zeehoSEPlusCanvasControl.addTarget(self, action: #selector(zeehoVideoSettingsChanged), for: .valueChanged)
        zeehoSEPlusVideoModeControl.selectedSegmentIndex = (ZeehoVideoMode(rawValue: defaults.integer(forKey: "zeehoSEPlusVideoMode")) ?? .transcode).rawValue
        let savedAE4iFrameRate = ZeehoFrameRate(rawValue: defaults.integer(forKey: "zeehoAE4iFrameRate")) ?? .fps25
        zeehoAE4iFrameRateControl.selectedSegmentIndex = ZeehoFrameRate.allCases.firstIndex(of: savedAE4iFrameRate) ?? 0
        zeehoAE4iFrameRateControl.addTarget(self, action: #selector(zeehoAE4iSettingsChanged), for: .valueChanged)
        let savedAE4iBitrate = ZeehoBitrate(rawValue: defaults.integer(forKey: "zeehoAE4iBitrate")) ?? .auto
        zeehoAE4iBitrateControl.selectedSegmentIndex = ZeehoBitrate.allCases.firstIndex(of: savedAE4iBitrate) ?? 0
        zeehoAE4iBitrateControl.addTarget(self, action: #selector(zeehoAE4iSettingsChanged), for: .valueChanged)
        let savedAE4iProfile = ZeehoEncodeProfile(rawValue: defaults.integer(forKey: "zeehoAE4iEncodeProfile")) ?? .baseline
        zeehoAE4iEncodeProfileControl.selectedSegmentIndex = ZeehoEncodeProfile.allCases.firstIndex(of: savedAE4iProfile) ?? 0
        zeehoAE4iEncodeProfileControl.addTarget(self, action: #selector(zeehoAE4iSettingsChanged), for: .valueChanged)
        zeehoSEPlusVideoModeControl.addTarget(self, action: #selector(zeehoVideoSettingsChanged), for: .valueChanged)
        for field in [eryaVideoPortField, eryaControlPortField] {
            field.keyboardType = .numberPad
            field.addTarget(self, action: #selector(saveMotorcycleAddress), for: .editingDidEnd)
        }
        motorcycleAddressField.keyboardType = .decimalPad
        motorcycleAddressField.addTarget(self, action: #selector(saveMotorcycleAddress), for: .editingDidEnd)
        loadMotorcycleAddress()
        eylinkAddressField.text = defaults.string(forKey: "eylinkAddress") ?? "192.168.43.1"
        eylinkAddressField.keyboardType = .decimalPad
        eylinkAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        cfmotoAddressField.text = defaults.string(forKey: "cfmotoAddress") ?? "192.168.0.1"
        cfmotoAddressField.keyboardType = .decimalPad
        cfmotoAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        ninebotAddressField.text = defaults.string(forKey: "ninebotAddress") ?? "192.168.1.1"
        ninebotAddressField.keyboardType = .decimalPad
        ninebotAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        ninebot43AddressField.text = defaults.string(forKey: "ninebot43Address") ?? "192.168.169.1"
        ninebot43AddressField.keyboardType = .decimalPad
        ninebot43AddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        tailingAddressField.text = defaults.string(forKey: "tailingAddress") ?? "192.168.1.1"
        tailingSevenAddressField.text = defaults.string(forKey: "tailingSevenAddress") ?? ""
        tailingSevenAddressField.keyboardType = .decimalPad
        tailingSevenAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        tailingAddressField.keyboardType = .decimalPad
        tailingAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        let savedNiuLink = NiuWifiLinkSettings.load()
        niuAddressField.text = savedNiuLink.target(for: savedNiuLink.mode)
        niuAddressField.keyboardType = .decimalPad
        niuAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        niuLinkModeControl.selectedSegmentIndex = NiuWifiLinkMode.allCases.firstIndex(
            of: savedNiuLink.mode) ?? 0
        niuLinkModeControl.addTarget(self, action: #selector(niuLinkModeChanged), for: .valueChanged)
        niuLinkGuidanceLabel.font = .preferredFont(forTextStyle: .caption1)
        niuLinkGuidanceLabel.textColor = .secondaryLabel
        niuLinkGuidanceLabel.numberOfLines = 0
        updateNiuLinkGuidance()
        niuMotionRefreshSwitch.isOn = NiuVideoSettings.load().refreshAfterMotion
        niuMotionRefreshSwitch.addTarget(self, action: #selector(niuMotionRefreshChanged), for: .valueChanged)
        defaults.register(defaults: [Self.ninebotVehicleAutoWakeKey: true])
        ninebotVehicleAutoWakeSwitch.isOn = defaults.bool(forKey: Self.ninebotVehicleAutoWakeKey)
        ninebotVehicleAutoWakeSwitch.addTarget(self, action: #selector(ninebotVehicleAutoWakeChanged), for: .valueChanged)
        loadZXMotoSettings()
        zxmotoAddressField.keyboardType = .decimalPad
        zxmotoAddressField.addTarget(self, action: #selector(saveZXMotoSettings), for: .editingDidEnd)
        zxmotoPortField.keyboardType = .numberPad
        zxmotoPortField.addTarget(self, action: #selector(saveZXMotoSettings), for: .editingDidEnd)
        updateZxMotoStatus(CWL("等待启动 CarPlay。"))
        carLinkHeadUnitAddressField.text = defaults.string(forKey: "carLinkHeadUnitAddress")
        carLinkHeadUnitAddressField.keyboardType = .decimalPad
        carLinkHeadUnitAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        updateCarLinkStatus(CWL("等待启动 CarPlay。"))
        carLifeAddressField.text = defaults.string(forKey: "carLifeAddress")
        carLifeAddressField.keyboardType = .decimalPad
        carLifeAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        updateCarLifeStatus(CWL("等待启动 CarPlay。"))
        updateAirPlayStatus(CWL("等待启动 CarPlay。"))
        browserMapSwitch.isOn = defaults.bool(forKey: "browserInstrumentMap")
        browserMapSwitch.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UserDefaults.standard.set(self.browserMapSwitch.isOn, forKey: "browserInstrumentMap")
        }, for: .valueChanged)
        videoOutputSwitch.isOn = defaults.object(forKey: "videoOutputEnabled") as? Bool ?? true
        videoOutputSwitch.addTarget(self, action: #selector(videoOutputToggled), for: .valueChanged)
        videoOutputPortField.text = String(defaults.object(forKey: "videoOutputPort") as? Int ?? 9888)
        secureVideoOutputPortField.text = (defaults.object(forKey: "secureVideoOutputPort") as? Int).map { String($0) }
        for (field, label) in [(videoOutputPortField, CWL("HTTP 端口")), (secureVideoOutputPortField, CWL("HTTPS 端口"))] {
            field.keyboardType = .numberPad
            field.accessibilityLabel = label
            field.addTarget(self, action: #selector(videoOutputSettingChanged), for: .editingChanged)
            field.addTarget(self, action: #selector(saveBrowserPorts), for: .editingDidEnd)
            let toolbar = UIToolbar()
            toolbar.items = [.flexibleSpace(), UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak field] _ in
                field?.resignFirstResponder()
            })]
            toolbar.sizeToFit()
            field.inputAccessoryView = toolbar
        }
        nameField.addTarget(self, action: #selector(receiverNameChanged), for: .editingDidEnd)
        channelField.keyboardType = .numberPad
        [nameField, ipField, ssidField, passwordField, channelField, carLifeAddressField, carLinkHeadUnitAddressField, tailingAddressField, tailingSevenAddressField, niuAddressField, zxmotoAddressField, zxmotoPortField, ninebotAddressField, ninebot43AddressField, zeehoAddressField, zeehoSEPlusAddressField, qjZeehoAddressField, cfmotoAddressField, motorcycleAddressField, eryaVideoPortField, eryaControlPortField, eylinkAddressField, videoOutputPortField, secureVideoOutputPortField, httpsDomainField, httpsTokenField].forEach {
            $0.returnKeyType = .done
            $0.addTarget($0, action: #selector(UIResponder.resignFirstResponder), for: .editingDidEndOnExit)
            if $0.inputAccessoryView == nil {
                let field = $0
                let toolbar = UIToolbar()
                toolbar.items = [.flexibleSpace(), UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak field] _ in
                    field?.resignFirstResponder()
                })]
                toolbar.sizeToFit()
                field.inputAccessoryView = toolbar
            }
        }
    }

    @objc private func niuMotionRefreshChanged() {
        guard !running else { return }
        var settings = NiuVideoSettings.load()
        settings.refreshAfterMotion = niuMotionRefreshSwitch.isOn
        settings.save()
        refreshNiuIdleStatus()
    }

    private var selectedNiuLinkMode: NiuWifiLinkMode {
        let modes = NiuWifiLinkMode.allCases
        let index = max(0, min(niuLinkModeControl.selectedSegmentIndex, modes.count - 1))
        return modes[index]
    }

    private func updateNiuLinkGuidance() {
        let mode = selectedNiuLinkMode
        niuLinkGuidanceLabel.text = mode.guidance
        niuAddressField.placeholder = mode == .instrumentWiFi
            ? CWL("留空使用网关")
            : (mode == .wifiDirectP2P ? CWL("留空使用 192.168.1.1") : CWL("留空自动发现"))
        niuAddressField.accessibilityLabel = CWL("仪表 IP 地址") + " · " + mode.title
    }

    @objc private func niuLinkModeChanged() {
        guard !running else { return }
        // 用户手动改连接方式后，不再按 NX 车型自动恢复此前的模式。
        UserDefaults.standard.removeObject(forKey: NiuModelStore.autoP2PKey)
        UserDefaults.standard.removeObject(forKey: NiuModelStore.previousLinkModeKey)
        var link = NiuWifiLinkSettings.load()
        let previous = link.mode
        // 保存离开的方式自己的地址，再切换到新方式，另一方式的键保持原值。
        link.setTarget(niuAddressField.text ?? "", for: previous)
        link.saveTarget(for: previous)
        let selected = selectedNiuLinkMode
        link.select(mode: selected)
        link.saveMode()
        // 车辆读取的地址只属于原方式/原会话；切换后立即失效。
        clearNiuTransientAddress(cancelAutoJoin: true)
        niuAddressField.text = link.target(for: selected)
        updateNiuLinkGuidance()
        refreshNiuIdleStatus()
        log(CWL("小牛投屏：连接方式改为 ") + selected.title)
        reloadVisibleSettings()
    }

    /// 车型选择改变连接方式后同步控件；不调用 `niuLinkModeChanged`，
    /// 避免把刚切换到的模式地址当成旧模式地址写回。
    private func syncNiuLinkControls(with link: NiuWifiLinkSettings) {
        niuLinkModeControl.selectedSegmentIndex = NiuWifiLinkMode.allCases.firstIndex(of: link.mode) ?? 0
        niuAddressField.text = link.target(for: link.mode)
        updateNiuLinkGuidance()
    }

    /// NX 车型显式选择时自动切到直连 P2P；切到其他车型时只在 P2P 是自动选择的情况下恢复旧方式。
    /// 每个方式的目标地址各自保存，手动选择过的连接方式不会被覆盖。
    private func applyNiuModelLinkSelection(_ model: NiuModelIdentity?, preferredMode: NiuWifiLinkMode? = nil) {
        clearNiuTransientAddress(cancelAutoJoin: true)
        var link = NiuWifiLinkSettings.load()
        let previous = link.mode
        link.setTarget(niuAddressField.text ?? "", for: previous)
        link.saveTarget(for: previous)
        if model == .nxPro2025 || model == .fxPro2025 || preferredMode != nil {
            link.select(mode: preferredMode ?? (model == .fxPro2025 ? .phoneHotspot : .instrumentWiFi))
            link.saveMode()
            UserDefaults.standard.removeObject(forKey: NiuModelStore.autoP2PKey)
            UserDefaults.standard.removeObject(forKey: NiuModelStore.previousLinkModeKey)
        } else if model?.requiresDirectP2P == true {
            if link.mode != .wifiDirectP2P {
                UserDefaults.standard.set(previous.rawValue, forKey: NiuModelStore.previousLinkModeKey)
                link.select(mode: .wifiDirectP2P)
                link.saveMode()
                UserDefaults.standard.set(true, forKey: NiuModelStore.autoP2PKey)
            }
        } else if UserDefaults.standard.bool(forKey: NiuModelStore.autoP2PKey) {
            let raw = UserDefaults.standard.object(forKey: NiuModelStore.previousLinkModeKey) as? NSNumber
            let restore = raw.flatMap { NiuWifiLinkMode(rawValue: $0.intValue) } ?? .instrumentWiFi
            link.select(mode: restore)
            link.saveMode()
            UserDefaults.standard.removeObject(forKey: NiuModelStore.autoP2PKey)
            UserDefaults.standard.removeObject(forKey: NiuModelStore.previousLinkModeKey)
        }
        syncNiuLinkControls(with: link)
    }

    /// 明确的手动动作：从已授权的车辆会话读取 `db_wifi_projection_info`。
    /// 这是缓存快照，不做人工超时；读取值只保留为本次临时目标，不写入手动字段、
    /// 不保存，并在每次启动/使用时按来源、代次、方式和本机网络重新校验。
    /// Give an authorized status stream time to report a DHCP address after a network change.
    private func waitForNiuProjectionInfo(_ source: NiuWiFiProjectionInfoSource, link: NiuWifiLinkSettings) -> Bool {
        func refresh(_ source: NiuWiFiProjectionInfoSource) {
            (source as? NiuProjectionSessionCoordinator)?.updateContext(
                mode: link.mode, localAddresses: niuLocalCandidates(for: link.mode).map(\.address))
        }
        refresh(source)
        guard !source.projectionInfoReady else { return false }
        let diagnosticToken = startNiuSetupDiagnostic(mode: link.mode)
        updateNiuSetupDiagnostic(token: diagnosticToken) { diagnostic in
            let now = ProcessInfo.processInfo.systemUptime
            diagnostic.skip(.bluetoothPreparation)
            diagnostic.skip(.authorization)
            diagnostic.skip(.configurationSubmission)
            diagnostic.skip(.configurationReuse)
            diagnostic.begin(.networkJoin, at: now)
            diagnostic.pending(.networkJoin, detail: "等待车辆入网与地址", at: now)
        }
        let generation = source.projectionConnectionGeneration
        let request = UUID()
        niuJoinRequest = request
        waitingForNetwork = true
        modeControl.isEnabled = false
        setEditing(false)
        startButton.setTitle(CWL("取消连接"), for: .normal)
        statusLabel.text = CWL("等待仪表加入网络并报告 TCP 地址…")
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self, weak source] in
            for tick in 0..<20 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self, self.niuJoinRequest == request else { return }
                guard let source, NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === source,
                      source.projectionConnectionGeneration == generation, self.outputMode == .niu,
                      NiuWifiLinkSettings.load() == link else {
                    self.cancelActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                        detail: "车辆会话、网络设置或连接方式变化")
                    self.failNiuJoin(CWL("车辆或网络设置已变化，已取消读取。"))
                    return
                }
                if generation > 0, tick % 4 == 0, !source.projectionInfoReady,
                   let setup = (source as? NiuProjectionSessionCoordinator)?.networkSetup ?? (source as? NiuAuthorizedNetworkSetup),
                   setup.supportsSetup(link.mode) {
                    setup.refreshNetworkStatus(generation: generation)
                }
                refresh(source)
                if let coordinator = source as? NiuProjectionSessionCoordinator,
                   coordinator.state == .networkFailed {
                    self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                      stage: .networkJoin,
                                                      detail: "车辆网络失败")
                    self.failNiuJoin(CWL("仪表入网失败，请检查热点名称与密码。"))
                    _ = self.applyNiuWLANFallback(failedSSID: NiuWiFiJoin.name(link.mode) ?? "", mode: link.mode, reason: NiuProvisioningBlockReason.failed.message)
                    return
                }
                guard source.projectionInfoReady, UIApplication.shared.applicationState == .active else { continue }
                self.readNiuVehicleAddressFromSession(startingMode: link.mode)
                guard self.transientNiuAddress(for: link.mode) != nil, self.localCarPlayAddress != nil else { continue }
                self.niuJoinRequest = nil
                self.waitingForNetwork = false
                self.modeControl.isEnabled = true
                self.setEditing(true)
                self.startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
                self.updateNiuSetupDiagnostic(token: diagnosticToken) { diagnostic in
                    let now = ProcessInfo.processInfo.systemUptime
                    diagnostic.complete(.networkJoin, at: now)
                    diagnostic.complete(.address, at: now)
                    diagnostic.begin(.firstFrame, at: now)
                    diagnostic.pending(.firstFrame, detail: "等待启动投屏", at: now)
                }
                self.continuingNiuJoin = true
                self.toggleReceiver()
                self.continuingNiuJoin = false
                return
            }
            guard !Task.isCancelled, self?.niuJoinRequest == request else { return }
            self?.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                               stage: .networkJoin,
                                               detail: "未收到车辆地址或入网状态")
            self?.failNiuJoin(CWL("未收到可用的仪表地址，请检查网络或手动填写 IPv4。"))
            if let self {
                _ = self.applyNiuWLANFallback(failedSSID: NiuWiFiJoin.name(link.mode) ?? "", mode: link.mode, reason: NiuProvisioningBlockReason.timedOut.message)
            }
        }
        return true
    }

    private func readNiuVehicleAddressFromSession(startingMode: NiuWifiLinkMode? = nil) {
        guard !running else {
            log(CWL("小牛投屏：停止 CarPlay 后再从车辆读取地址。"))
            return
        }
        let mode = startingMode ?? selectedNiuLinkMode
        guard mode == .phoneHotspot || mode == .joinedNetwork else {
            log(CWL("小牛投屏：只有手机热点或已配置网络可从车辆读取地址。"))
            return
        }
        guard let source = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource,
              source.projectionInfoReady else {
            log(CWL("小牛投屏：未接入已授权车辆适配器，无法读取仪表地址；请手动填写。"))
            updateNiuStatus(CWL("未接入已授权车辆适配器：请手动填写仪表 IP；不会自动使用网关。"))
            return
        }
        let generation = source.projectionConnectionGeneration
        let info = source.currentWiFiProjectionInfo()
        let locals = niuLocalCandidates(for: mode).map(\.address)
        let result = NiuWiFiProjectionGate.validate(
            info: info,
            providerReady: source.projectionInfoReady,
            generation: source.projectionConnectionGeneration,
            expectedGeneration: generation,
            mode: mode,
            localAddresses: locals)
        switch result {
        case .usable(let server):
            guard (startingMode == nil ? selectedNiuLinkMode : NiuWifiLinkSettings.load().mode) == mode,
                  NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === source,
                  source.projectionConnectionGeneration == generation,
                  source.projectionInfoReady else {
                log(CWL("小牛投屏：读取期间连接方式或车辆会话已变化，已丢弃本次地址。"))
                return
            }
            transientNiuSource = source
            transientNiuTarget = TransientNiuTarget(address: server,
                                                    mode: mode,
                                                    generation: generation,
                                                    sourceIdentity: ObjectIdentifier(source as AnyObject))
            if mode == .joinedNetwork, let bound = niuScopedJoinName(for: mode) {
                recordNiuWLANConfirmed(ssid: bound, mode: mode)
            }
            if let token = activeNiuSetupDiagnosticToken(for: mode) {
                updateNiuSetupDiagnostic(token: token) { diagnostic in
                    let now = ProcessInfo.processInfo.systemUptime
                    diagnostic.complete(.networkJoin, at: now)
                    diagnostic.complete(.address, at: now)
                }
            }
            updateNiuLinkGuidance()
            refreshNiuIdleStatus()
            log(CWL("小牛投屏：已读取车辆地址 ") + server + CWL("（仅本次，未写入手动 IP，不会保存）"))
            updateNiuStatus(CWL("已读取车辆地址 \(server)（仅本次）。留空手动 IP 时，本次启动会重新校验后再使用；不会保存。"))
        case .rejected(let rejection):
            transientNiuTarget = nil
            transientNiuSource = nil
            if let token = activeNiuSetupDiagnosticToken(for: mode) {
                failActiveNiuSetupDiagnostic(token: token,
                                             stage: .address,
                                             detail: "车辆地址或网络校验未通过")
            }
            log(CWL("小牛投屏：车辆地址未采用 · ") + rejection.message)
            updateNiuStatus(rejection.message)
        }
    }

    /// Revalidates the transient vehicle snapshot before a start or status read.
    private func transientNiuAddress(for mode: NiuWifiLinkMode) -> String? {
        if let target = localDashboard, target.mode == mode,
           NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource == nil,
           dashboardLink(target.ip, mode) == target.link {
            if let epoch = target.epoch {
                guard let hint = NiuBluetoothViewController.liveDashboardHint(),
                      hint.epoch == epoch, hint.ip == target.ip, hint.ready else { return nil }
            }
            return target.ip
        }
        guard let snapshot = transientNiuTarget,
              snapshot.mode == mode,
              let source = transientNiuSource,
              NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === source,
              ObjectIdentifier(source as AnyObject) == snapshot.sourceIdentity,
              source.projectionInfoReady,
              source.projectionConnectionGeneration == snapshot.generation else {
            return nil
        }
        let locals = niuLocalCandidates(for: mode).map(\.address)
        let result = NiuWiFiProjectionGate.validate(
            info: source.currentWiFiProjectionInfo(),
            providerReady: source.projectionInfoReady,
            generation: source.projectionConnectionGeneration,
            expectedGeneration: snapshot.generation,
            mode: mode,
            localAddresses: locals)
        guard case .usable(let server) = result, server == snapshot.address else { return nil }
        return server
    }

    private func cancelDashboardSearch() {
        dashboardSearch?.stop()
        dashboardSearch = nil
        localDashboard = nil
    }

    private func dashboardLink(_ ip: String, _ mode: NiuWifiLinkMode) -> NiuLocalLinkCandidate? {
        NiuDiscoveredDashboard.link(for: ip, mode: mode, candidates: dashboardLinks())
    }

    private func dashboardLinks() -> [NiuLocalLinkCandidate] {
        ReceiverConfiguration.localIPv4Interfaces().map {
            NiuLocalLinkCandidate(interface: $0.name, address: $0.address, prefixLength: $0.prefixLength)
        }
    }

    private func discoverNiuDashboard(start: Bool) {
        guard !running, !waitingForNetwork, dashboardSearch == nil else { return }
        niuAddressField.resignFirstResponder()
        let link = NiuWifiLinkSettings.load()
        let mode = link.mode
        guard mode == .phoneHotspot || mode == .joinedNetwork else {
            niuSetupNote(CWL("仅手机热点和已配置网络需要查找仪表 IP。"), title: CWL("查找仪表 IP"))
            return
        }
        guard link.target(for: mode).isEmpty else {
            if !start { niuSetupNote(CWL("手填地址优先。清空仪表 IP 后再查找。"), title: CWL("查找仪表 IP")) }
            return
        }
        if !start, let coordinator = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource as? NiuProjectionSessionCoordinator,
           let adapter = coordinator.networkSetup as? NiuHotspotAdapter, adapter.supportsSetup(mode) {
            transientNiuTarget = nil
            transientNiuSource = nil
            coordinator.invalidateNetworkSnapshot()
            coordinator.updateContext(mode: mode, localAddresses: niuLocalCandidates(for: mode).map(\.address))
            adapter.refreshNetworkStatus(generation: coordinator.projectionConnectionGeneration) { [weak self, weak coordinator] fresh in
                guard let self, let coordinator, !self.running, NiuWifiLinkSettings.load() == link,
                      NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === coordinator else { return }
                if fresh && coordinator.projectionInfoReady {
                    self.readNiuVehicleAddressFromSession()
                    self.niuSetupNote(self.niuStatus.text ?? CWL("已读取仪表状态。"), title: CWL("查找仪表 IP"))
                } else {
                    self.niuSetupNote(CWL("尚未确认仪表已入网、TCP 就绪且地址有效。"), title: CWL("查找仪表 IP"))
                }
            }
            return
        }
        if !start, NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource != nil {
            readNiuVehicleAddressFromSession()
            niuSetupNote(niuStatus.text ?? CWL("当前车辆没有上报地址。"), title: CWL("查找仪表 IP"))
            return
        }
        let links = dashboardLinks()
        let initialEpoch = NiuBluetoothViewController.liveDashboardEpoch
        let browser = NiuDashboardDiscovery()
        localDashboard = nil
        dashboardSearch = browser
        let message = CWL("正在查找仪表 IP…")
        if start {
            waitingForNetwork = true
            modeControl.isEnabled = false
            setEditing(false)
            statusLabel.text = message
            startButton.setTitle(CWL("取消连接"), for: .normal)
        }
        updateNiuStatus(message)
        reloadVisibleSettings()
        browser.start(waitForNetwork: { [weak self] in
            guard let self, self.outputMode == .niu, NiuWifiLinkSettings.load() == link,
                  UIApplication.shared.applicationState == .active,
                  initialEpoch == NiuBluetoothViewController.liveDashboardEpoch else { return false }
            let hint = NiuBluetoothViewController.liveDashboardHint()
            let progress = NiuBluetoothViewController.liveDashboardProgress
            if progress == .failed { return false }
            if progress == .connecting || (progress == .connected && hint == nil) {
                self.updateNiuStatus(progress == .connecting ? CWL("仪表正在加入网络…") : CWL("仪表已入网，等待 TCP 地址…"))
                return true
            }
            if let hint, !hint.ready, self.dashboardLink(hint.ip, mode) != nil {
                self.updateNiuStatus(CWL("仪表已入网，等待 TCP 服务就绪…"))
                return true
            }
            return mode == .phoneHotspot && !self.dashboardLinks().contains {
                NiuLocalLinkPolicy.role(forInterface: $0.interface) == .tethering
            }
        }) { [weak self, weak browser] addresses in
            guard let self, let browser, self.dashboardSearch === browser else { return }
            func finish(_ message: String) {
                self.dashboardSearch = nil
                self.updateNiuStatus(message)
                if start { self.failNiuJoin(message) }
                else { self.reloadVisibleSettings(); self.niuSetupNote(message, title: CWL("查找仪表 IP")) }
            }
            guard self.outputMode == .niu, NiuWifiLinkSettings.load() == link,
                  UIApplication.shared.applicationState == .active else {
                finish(CWL("网络设置或应用状态已变化，请重试。"))
                return
            }
            let hint = NiuBluetoothViewController.liveDashboardHint()
            let progress = NiuBluetoothViewController.liveDashboardProgress
            if progress == .failed || progress == .connecting {
                finish(progress == .failed ? CWL("仪表入网失败，请核对热点设置。") : CWL("仪表仍在入网，请稍后重试。"))
                return
            }
            if progress == .connected && hint == nil {
                finish(CWL("仪表已入网，尚未上报 TCP 地址。请稍后重试。"))
                return
            }
            if NiuBluetoothViewController.liveDashboardEpoch != initialEpoch {
                finish(CWL("车辆会话或地址已变化，请重新查找。"))
                return
            }
            let available = mode == .phoneHotspot && !links.contains(where: {
                NiuLocalLinkPolicy.role(forInterface: $0.interface) == mode.localLinkRole
            }) ? self.dashboardLinks() : links
            if let hint, !hint.ready, self.dashboardLink(hint.ip, mode) != nil {
                finish(CWL("仪表已入网，TCP 服务还未确认就绪。请稍后重试。"))
                return
            }
            var found = addresses
            if let hint { found.insert(hint.ip) }
            let choices = found.sorted().compactMap { ip -> (String, NiuLocalLinkCandidate)? in
                guard let local = NiuDiscoveredDashboard.link(for: ip, mode: mode, candidates: available),
                      self.dashboardLink(ip, mode) == local else { return nil }
                return (ip, local)
            }
            guard !choices.isEmpty else {
                finish(CWL("未发现仪表。请确认仪表已入网并允许本地网络访问，或手动填写仪表 IPv4。"))
                return
            }
            let alert = UIAlertController(title: CWL("确认仪表 IP"),
                message: CWL("请核对仪表地址。局域网服务名称不能证明设备身份，地址只用于本次连接。"), preferredStyle: .alert)
            for (ip, local) in choices {
                let epoch = hint?.ip == ip ? hint?.epoch : nil
                let choose: () -> Void = {
                    guard self.dashboardSearch === browser else { return }
                    self.localDashboard = (ip, mode, local, epoch)
                    guard self.outputMode == .niu, NiuWifiLinkSettings.load() == link,
                          initialEpoch == NiuBluetoothViewController.liveDashboardEpoch,
                          progress == NiuBluetoothViewController.liveDashboardProgress,
                          self.transientNiuAddress(for: mode) == ip else {
                        self.localDashboard = nil
                        finish(CWL("网络或车辆状态已变化，请重新查找。"))
                        return
                    }
                    self.dashboardSearch = nil
                    self.refreshNiuIdleStatus()
                    self.reloadVisibleSettings()
                    if start {
                        self.waitingForNetwork = false
                        self.modeControl.isEnabled = true
                        self.setEditing(true)
                        self.startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
                        self.continuingNiuJoin = true
                        self.toggleReceiver()
                        self.continuingNiuJoin = false
                    }
                }
                if start, initialEpoch != nil, hint?.ready == true, choices.count == 1,
                   NiuDiscoveredDashboard.agrees(hint?.ip, services: addresses) {
                    choose()
                    return
                }
                alert.addAction(UIAlertAction(title: ip, style: .default) { _ in choose() })
            }
            alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel) { _ in
                if self.dashboardSearch === browser { finish(CWL("已取消查找仪表。")) }
            })
            (self.settingsNavigation?.topViewController ?? self).present(alert, animated: true)
        }
    }

    private func showNiuLocalInterfaces() {
        let candidates = ReceiverConfiguration.localIPv4Interfaces().map {
            NiuLocalLinkCandidate(interface: $0.name,
                                  address: $0.address,
                                  prefixLength: $0.prefixLength)
        }
        let mode = selectedNiuLinkMode
        let selection = NiuLocalLinkPolicy.select(candidates, for: mode,
                                                  target: niuAddressField.text ?? "")
        var text: String
        if candidates.isEmpty {
            text = CWL("本机没有可用 IPv4（蜂窝、VPN、回环不会被使用）。")
        } else {
            text = CWL("本机地址：") + candidates.map { "\($0.interface)=\($0.address)" }.joined(separator: "、")
        }
        text += "\n" + selection.message
        log(CWL("小牛投屏：") + text)
        updateNiuStatus(text)
    }

    @objc private func saveHeadUnitOutput() {
        UserDefaults.standard.set(importedVehicle?.id, forKey: "importedVehiclePresetID")
        UserDefaults.standard.set(importedVehicle == nil ? outputMode.rawValue : HeadUnitOutput.browser.rawValue, forKey: "headUnitOutputV2")
        UserDefaults.standard.set(carLinkHeadUnitAddressField.text ?? "", forKey: "carLinkHeadUnitAddress")
        UserDefaults.standard.set(carLifeAddressField.text ?? "", forKey: "carLifeAddress")
        UserDefaults.standard.set(zeehoAddressField.text ?? "", forKey: "zeehoAddress")
        UserDefaults.standard.set(zeehoSEPlusAddressField.text ?? "", forKey: "zeehoSEPlusAddress")
        UserDefaults.standard.set(qjZeehoAddressField.text ?? "", forKey: "qjZeehoAddress")
        UserDefaults.standard.set(cfmotoAddressField.text ?? "", forKey: "cfmotoAddress")
        UserDefaults.standard.set(eylinkAddressField.text ?? "", forKey: "eylinkAddress")
        UserDefaults.standard.set(ninebotAddressField.text ?? "", forKey: "ninebotAddress")
        UserDefaults.standard.set(ninebot43AddressField.text ?? "", forKey: "ninebot43Address")
        UserDefaults.standard.set(tailingAddressField.text ?? "", forKey: "tailingAddress")
        UserDefaults.standard.set(tailingSevenAddressField.text ?? "", forKey: "tailingSevenAddress")
        // 只写当前连接方式自己的键；原有仪表 Wi-Fi 的 niuAddress 不会被其他方式覆盖。
        var niuLink = NiuWifiLinkSettings.load()
        let previousTarget = niuLink.target(for: niuLink.mode)
        niuLink.setTarget(niuAddressField.text ?? "", for: niuLink.mode)
        if previousTarget != niuLink.target(for: niuLink.mode) {
            clearNiuTransientAddress(cancelAutoJoin: true)
        }
        niuLink.saveTarget(for: niuLink.mode)
        refreshVideoOutputSummary()
    }
    @objc private func zeehoFrameRateChanged() {
        guard !running else { return }
        UserDefaults.standard.set(selectedZeehoFrameRate.rawValue, forKey: "zeehoSEPlusFrameRate")
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    @objc private func zeehoVideoSettingsChanged() {
        guard !running else { return }
        UserDefaults.standard.set(selectedZeehoCanvas.rawValue, forKey: "zeehoSEPlusCanvas")
        UserDefaults.standard.set(zeehoSEPlusVideoModeControl.selectedSegmentIndex, forKey: "zeehoSEPlusVideoMode")
        updateVideoAspect()
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    @objc private func zeehoAE4iSettingsChanged() {
        guard !running else { return }
        let defaults = UserDefaults.standard
        defaults.set(selectedZeehoAE4iFrameRate.rawValue, forKey: "zeehoAE4iFrameRate")
        defaults.set(selectedZeehoAE4iBitrate.rawValue, forKey: "zeehoAE4iBitrate")
        defaults.set(selectedZeehoAE4iEncodeProfile.rawValue, forKey: "zeehoAE4iEncodeProfile")
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    @objc private func zeehoAutomaticAddressChanged() {
        UserDefaults.standard.set(zeehoSEPlusAutomaticSwitch.isOn, forKey: "zeehoSEPlusAutomaticAddress")
        UserDefaults.standard.set(zeeho62AutomaticSwitch.isOn, forKey: "zeeho62AutomaticAddress")
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    private func loadMotorcycleAddress() {
        motorcycleLoadedAddressKey = motorcycleAddressKey
        eryaVideoPortField.text = UserDefaults.standard.string(forKey: motorcycleAddressKey + "-videoPort") ?? "11111"
        eryaControlPortField.text = UserDefaults.standard.string(forKey: motorcycleAddressKey + "-controlPort") ?? "11113"
        motorcycleAddressField.text = UserDefaults.standard.string(forKey: motorcycleAddressKey) ?? outputMode.motorcycleProfile?.defaultAddress ?? ""
        switch outputMode.motorcycleProfile {
        case .kove450RRManIsland2: updateMotorcycleStatus(CWL("已通过原厂仪表实车投屏验证。"))
        case .kove625X: updateMotorcycleStatus(CWL("已收到凯越 625X 实车出画反馈。"))
        case let profile? where !profile.isExperimental:
            updateMotorcycleStatus(CWL("已有仪表实车出画记录。"))
        default: updateMotorcycleStatus(CWL("此档位仍待稳定出画验收。"))
        }
    }
    @objc private func saveMotorcycleAddress() {
        guard let key = motorcycleLoadedAddressKey else { return }
        UserDefaults.standard.set(motorcycleAddressField.text ?? "", forKey: key)
        UserDefaults.standard.set(eryaVideoPortField.text ?? "", forKey: key + "-videoPort")
        UserDefaults.standard.set(eryaControlPortField.text ?? "", forKey: key + "-controlPort")
    }
    private var offersInstrumentQRImport: Bool {
        !running && !waitingForNetwork &&
            (outputMode.cfmoto || outputMode.motorcycleProfile?.transport == .easyConn)
    }

    private func instrumentQRRows() -> [SettingsRow] {
        guard offersInstrumentQRImport else { return [] }
        var rows: [SettingsRow] = []
        #if !targetEnvironment(macCatalyst)
        if DataScannerViewController.isSupported {
            rows.append(.action(CWL("扫码仪表二维码（实验）"), icon: ("qrcode.viewfinder", .systemBlue)) { [unowned self] in
                self.scanInstrumentQR()
            })
        }
        #endif
        rows.append(.action(CWL("粘贴仪表二维码原文"), icon: ("doc.on.clipboard", .systemBlue)) { [unowned self] in
            self.pasteInstrumentQR()
        })
        return rows
    }

    #if !targetEnvironment(macCatalyst)
    private func scanInstrumentQR() {
        guard offersInstrumentQRImport else { return }
        let output = outputMode
        let presenter = settingsNavigation?.topViewController ?? self
        Task { @MainActor [weak self, weak presenter] in
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard let self, let presenter, self.offersInstrumentQRImport, self.outputMode == output,
                  presenter.viewIfLoaded?.window != nil, presenter.presentedViewController == nil else { return }
            guard granted, DataScannerViewController.isAvailable else {
                self.alert(CWL("相机不可用"), CWL("可在系统设置允许 CarWithin 使用相机，或粘贴二维码原文。"))
                return
            }
            let scanner = InstrumentQRScannerViewController(onRead: { [weak self] qr in
                self?.applyInstrumentQR(qr, for: output)
            }, onUnavailable: { [weak self] in
                self?.alert(CWL("相机不可用"), CWL("可在系统设置允许 CarWithin 使用相机，或粘贴二维码原文。"))
            })
            let navigation = UINavigationController(rootViewController: scanner)
            navigation.modalPresentationStyle = .fullScreen
            presenter.present(navigation, animated: true)
        }
    }
    #endif

    private func pasteInstrumentQR() {
        guard offersInstrumentQRImport else { return }
        let output = outputMode
        let alert = UIAlertController(title: CWL("粘贴仪表二维码原文"),
            message: CWL("粘贴仪表互联页面的二维码原文，可填入 Wi-Fi 名称、密码和二维码提供的仪表 IP。"),
            preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = CWL("二维码原文")
            field.isSecureTextEntry = true
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("导入"), style: .default) { [weak self, weak alert] _ in
            guard let self, self.offersInstrumentQRImport, self.outputMode == output else { return }
            guard let text = alert?.textFields?.first?.text, let qr = EasyConnInstrumentQR(text: text) else {
                self.updateInstrumentQRStatus(CWL("无法读取二维码。请确认使用了当前仪表互联页面的二维码。"))
                return
            }
            self.applyInstrumentQR(qr, for: output)
        })
        (settingsNavigation?.topViewController ?? self).present(alert, animated: true)
    }

    private func applyInstrumentQR(_ qr: EasyConnInstrumentQR, for output: HeadUnitOutput) {
        guard offersInstrumentQRImport, outputMode == output else { return }
        if let address = qr.address {
            if outputMode.cfmoto {
                cfmotoAddressField.text = address
                UserDefaults.standard.set(address, forKey: "cfmotoAddress")
            } else {
                motorcycleAddressField.text = address
                if let key = motorcycleLoadedAddressKey { UserDefaults.standard.set(address, forKey: key) }
            }
        }
        fillInstrumentWiFi(ssid: qr.ssid, password: qr.password)
        updateInstrumentQRStatus(qr.usesWiFiDirect
            ? CWL("已填入 Wi-Fi 参数。仪表二维码指向 WLAN 直连，请在 iPhone 设置中确认仪表是否提供可加入的热点。")
            : CWL("已填入 Wi-Fi 参数。请在 iPhone 设置中加入仪表热点。"))
    }

    private func fillInstrumentWiFi(ssid: String, password: String?) {
        if ssidField.text != ssid {
            ssidField.text = ssid
            networkNameChanged()
        }
        if let password {
            passwordLoadedForSSID = ssid
            passwordField.text = password
            openNetworkSwitch.isOn = password.isEmpty
            passwordStatus.text = CWL("已从仪表二维码填入 Wi-Fi 设置")
        } else {
            loadWiFiPassword()
        }
        refreshNetworkSummary()
    }

    private func updateInstrumentQRStatus(_ status: String) {
        if outputMode.cfmoto { updateCfmotoStatus(status) }
        else { updateMotorcycleStatus(status) }
        reloadVisibleSettings()
    }

    private func scanMotorcycleBluetooth() {
        guard !running, outputMode.motorcycleProfile?.transport == .thinkerRide else { return }
        motorcycleScanner?.stop(); motorcycleScanGeneration += 1
        let token = motorcycleScanGeneration, key = motorcycleBluetoothKey
        let scanner = ThinkerRideBLE(); motorcycleScanner = scanner
        var devices: [UUID: ThinkerRideBLE.Device] = [:]
        updateMotorcycleStatus(CWL("正在扫描仪表蓝牙，请等待 6 秒…"))
        scanner.scan(found: { device in devices[device.id] = device }, failure: { [weak self] message in
            guard let self, self.motorcycleScanGeneration == token else { return }
            self.updateMotorcycleStatus(message)
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.motorcycleScanGeneration == token, !self.running else { scanner.stop(); return }
            scanner.stop(); self.motorcycleScanner = nil
            guard !devices.isEmpty else { self.updateMotorcycleStatus(CWL("未找到仪表蓝牙，请打开仪表互联页面后重试。")); return }
            let alert = UIAlertController(title: CWL("选择自己的仪表"), message: CWL("启动 CarPlay 时将连接并配对此仪表。"), preferredStyle: .alert)
            for item in devices.values.sorted(by: { $0.name == $1.name ? $0.id.uuidString < $1.id.uuidString : $0.name < $1.name }) {
                alert.addAction(UIAlertAction(title: item.name + " · " + item.id.uuidString.suffix(6), style: .default) { [weak self] _ in
                    guard let self, !self.running, self.motorcycleScanGeneration == token else { return }
                    UserDefaults.standard.set(item.id.uuidString, forKey: key)
                    UserDefaults.standard.set(item.name, forKey: key + "-name")
                    self.updateMotorcycleStatus(CWL("已选择仪表：{1}", [item.name])); self.reloadVisibleSettings()
                })
            }
            alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
            var presenter: UIViewController = self
            while let presented = presenter.presentedViewController { presenter = presented }
            presenter.present(alert, animated: true)
        }
    }
    private func loadZXMotoSettings() {
        guard let address = outputMode.zxmotoPresetAddress else { return }
        let defaults = UserDefaults.standard
        let key = "zxmoto.\(outputMode.rawValue)"
        zxmotoAddressField.text = defaults.string(forKey: key + ".address") ?? address
        zxmotoPortField.text = defaults.string(forKey: key + ".port") ?? "11111"
    }

    @objc private func saveZXMotoSettings() {
        guard outputMode.isZXMoto else { return }
        let key = "zxmoto.\(outputMode.rawValue)"
        UserDefaults.standard.set(zxmotoAddressField.text ?? "", forKey: key + ".address")
        UserDefaults.standard.set(zxmotoPortField.text ?? "", forKey: key + ".port")
    }

    @objc private func headUnitOutputChanged() {
        stopVogeTestPattern()
        saveMotorcycleAddress()
        motorcycleScanGeneration += 1; motorcycleScanner?.stop(); motorcycleScanner = nil
        loadMotorcycleAddress()
        if outputMode.isZXMoto {
            loadZXMotoSettings()
            updateZxMotoStatus(CWL("已选择 {1}", [outputMode.title]))
        }
        saveHeadUnitOutput()
        refreshNetworkSummary()
        refreshVideoOutputSummary()
        updateVideoAspect()
        updateIndependentPanelState()
        reloadVisibleSettings()
    }
    @objc private func audioSettingChanged() {
        UserDefaults.standard.set(selectedSoundOutput.rawValue, forKey: "soundOutput")
    }
    @objc private func receiverNameChanged() {
        guard !running else { return }
        UserDefaults.standard.set(nameField.text ?? "CarWithin", forKey: "receiverName")
    }

    /// Shows settings and, when needed, takes the user to the relevant connection settings.
    func revealSettings(wifi: Bool = false, output: Bool = false, vehicle: Bool = false) {
        view.endEditing(true)
        if let navigation = settingsNavigation {
            if wifi, activeWiFiForm == nil {
                navigation.popToRootViewController(animated: false)
                navigation.pushViewController(wifiPage(), animated: true)
            }
            return
        }
        let root = rootSettingsPage()
        let navigation = UINavigationController(rootViewController: root)
        navigation.navigationBar.prefersLargeTitles = false
        root.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.settingsNavigation?.view.endEditing(true)
            self?.settingsNavigation?.dismiss(animated: true) { self?.settingsDismissed() }
        })
        navigation.presentationController?.delegate = self
        if wifi { navigation.pushViewController(wifiPage(), animated: false) }
        if output { navigation.pushViewController(headUnitPage(), animated: false) }
        if vehicle, supportsNinebotVehicle { navigation.pushViewController(ninebotVehiclePage(), animated: false) }
        settingsNavigation = navigation
        present(navigation, animated: true)
    }

    fileprivate func settingsDismissed() {
        view.endEditing(true)
        UserDefaults.standard.set(nameField.text ?? "CarWithin", forKey: "receiverName")
        saveHeadUnitOutput()
        refreshNetworkSummary(); refreshVideoOutputSummary(); updateVideoAspect()
        updatePictureInPicturePolicy()
    }

    private var editingLockedFooter: String? { running ? CWL("CarPlay 运行中，停止后才能修改这些设置。") : nil }
    private func onOff(_ toggle: UISwitch) -> () -> String? { { toggle.isOn ? CWL("开") : CWL("关") } }
    private func page(_ title: String, _ build: @escaping () -> [SettingsSection]) -> SettingsPageController {
        SettingsPageController(title: title, build: build)
    }
    private func ninebotVehiclePage() -> UIViewController {
        guard let ninebotVehicle else { return headUnitPage() }
        let controller = UIHostingController(rootView: NinebotVehiclePairingView(
            connection: ninebotVehicle, locked: running || waitingForNetwork
        ))
        controller.title = CWL("车辆配对")
        controller.navigationItem.largeTitleDisplayMode = .never
        return controller
    }
    private func ninebotVehicleLogPage() -> UIViewController {
        guard let ninebotVehicle else { return logPage() }
        let controller = UIHostingController(rootView: NinebotVehicleDiagnosticsLogView(
            connection: ninebotVehicle
        ))
        controller.title = CWL("九号蓝牙日志")
        controller.navigationItem.largeTitleDisplayMode = .never
        return controller
    }

    private func scanZeehoDashes() {
        guard !running, !waitingForNetwork, let presenter = settingsNavigation?.topViewController else { return }
        guard let local = ReceiverConfiguration.wifiIPv4Address() else {
            alert(CWL("未连接 Wi-Fi"), CWL("请先连接仪表 Wi-Fi。"))
            return
        }
        let mode = outputMode
        updateZeehoStatus(CWL("正在通过 Bonjour 扫描仪表…"))
        ZeehoDiscovery.shared.start(timeout: 4) { [weak self, weak presenter] results in
            guard let self, let presenter, self.settingsNavigation?.topViewController === presenter,
                  presenter.presentedViewController == nil, presenter.viewIfLoaded?.window != nil,
                  !self.running, !self.waitingForNetwork, self.outputMode == mode else { return }
            guard ReceiverConfiguration.wifiIPv4Address() == local else {
                self.updateZeehoStatus(CWL("网络已变化，请重新扫描。"))
                return
            }
            let dashes = TailingDiscovery.localDashes(results, localIP: local, port: TailingPorts.ios.announcement)
            self.updateZeehoStatus(dashes.isEmpty ? CWL("未发现仪表，请确认已连接仪表 Wi-Fi。") : CWL("扫描完成"))
            guard !dashes.isEmpty else { return }
            let sheet = UIAlertController(title: CWL("选择仪表"), message: CWL("选择后将使用固定地址。"), preferredStyle: .actionSheet)
            for dash in dashes {
                sheet.addAction(UIAlertAction(title: "\(dash.serviceName)  \(dash.summary)", style: .default) { [weak self] _ in
                    guard let self, !self.running, !self.waitingForNetwork, self.outputMode == mode,
                          ReceiverConfiguration.wifiIPv4Address() == local else { return }
                    self.activeZeehoAddressField.text = dash.host
                    self.saveHeadUnitOutput()
                    let toggle = mode == .zeehoSEPlus ? self.zeehoSEPlusAutomaticSwitch : self.zeeho62AutomaticSwitch
                    toggle.setOn(false, animated: true)
                    self.updateZeehoStatus(CWL("已选择仪表 ") + dash.host)
                    self.zeehoAutomaticAddressChanged()
                })
            }
            sheet.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
            }
            presenter.present(sheet, animated: true)
        }
    }

    private func alert(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    private func aboutLinks() -> [SettingsRow] {
        [
            .externalLink(CWL("GitHub 项目"), icon: ("chevron.left.forwardslash.chevron.right", .systemIndigo)) {
                UIApplication.shared.open(Self.projectURL)
            },
            .action(CWL("检查更新"), icon: ("arrow.clockwise.circle.fill", .systemBlue), detail: { [unowned self] in
                self.checkingForUpdates ? CWL("检查中…") : nil
            }) { [unowned self] in self.checkForUpdates() },
            .action(CWL("版本记录"), icon: ("clock.arrow.circlepath", .systemPurple)) { [unowned self] in
                self.showVersionHistory()
            },
            .page(CWL("赞赏与支持"), icon: ("hands.sparkles.fill", .systemOrange)) { ContributionsViewController() }
        ]
    }

    private func usagePage() -> SettingsPageController {
        page(CWL("使用说明")) {
            [
                SettingsSection(CWL("1. 先连 Wi-Fi"), [
                    .guide(CWL("让 iPhone 加入 Wi-Fi"), icon: ("wifi", .systemBlue),
                           CWL("路由器、车机 Wi-Fi 或另一台手机的热点都可以。有网、没网都能投屏。运行 CarWithin 的 iPhone 需要实际加入 Wi-Fi，自己开热点不能代替这一步。")),
                    .guide(CWL("选择同名预设"), icon: ("list.bullet", .systemBlue),
                           CWL("回到 CarWithin，在「Wi-Fi 预设」选择刚连的网络。第一次用，在「Wi-Fi 与网络」添加。"))
                ]),
                SettingsSection(CWL("2. 选一种输出"), [
                    .guide(CWL("浏览器"), icon: ("globe", .systemTeal),
                           CWL("车机连同一个 Wi-Fi。在「当前输出」选浏览器，启动 CarPlay，再用车机打开首页显示的 HTTP 地址。")),
                    .guide(CWL("车机或仪表"), icon: ("car.fill", .systemIndigo),
                           CWL("使用仪表时先加入仪表 Wi-Fi，再按首页连接卡的顺序操作。CarLife 先打开车机上的 CarLife；AirPlay 在首页选接收设备。"))
                ]),
                SettingsSection(CWL("3. 常见问题"), [
                    .guide(CWL("卡在正在连接"), icon: ("arrow.clockwise", .systemOrange),
                           CWL("核对 iPhone 连的 Wi-Fi 和预设是否同名。仍连不上，关开一次 Wi-Fi，回到 App 重新启动。")),
                    .guide(CWL("网页打不开或没有画面"), icon: ("exclamationmark.circle", .systemOrange),
                           CWL("先核对两台设备的 Wi-Fi 和首页地址。能打开但没画面时，先试 HTTP，再把画面设为 H.264、720P、30 帧。")),
                    .guide(CWL("仪表没有画面"), icon: ("display", .systemPurple),
                           CWL("确认选对仪表型号、仪表已打开投屏，并在「输出设置」核对仪表 IP。先结束其他投屏。"))
                ])
            ]
        }
    }

    private func httpsHelpPage() -> SettingsPageController {
        page(CWL("HTTPS 低延迟")) {
            [
                SettingsSection(CWL("从 HTTP 接收页开始"), footer: CWL("在接收设备上打开 HTTP 接收页，点「配置 HTTPS」，再按页面步骤为该设备安装证书。"), []),
                SettingsSection(CWL("iPhone 和 iPad"), footer: CWL("下载描述文件后，在系统设置安装，再前往「通用 › 关于本机 › 证书信任设置」开启完全信任，最后打开 HTTPS 地址。"), []),
                SettingsSection("Android", footer: CWL("下载 Android 证书，按接收页指引在系统设置中安装为 CA 证书，再打开 HTTPS 地址。系统菜单名称随品牌而异。"), [])
            ]
        }
    }

    private var installedAppVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private var canAutomaticallyCheckUpdates: Bool {
        UIApplication.shared.applicationState == .active && !running
            && viewIfLoaded?.window != nil && presentedViewController == nil
    }

    private func checkForUpdates(manual: Bool = true) {
        guard UIApplication.shared.applicationState == .active, !checkingForUpdates else { return }
        if !manual {
            guard canAutomaticallyCheckUpdates, AppUpdatePolicy().shouldCheck() else { return }
        }
        checkingForUpdates = true
        reloadVisibleSettings()
        updateCheckTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.checkingForUpdates = false
                self.updateCheckTask = nil
                self.reloadVisibleSettings()
            }
            do {
                let release = try await AppReleaseService().latest()
                try Task.checkCancellation()
                guard UIApplication.shared.applicationState == .active else { return }
                if manual {
                    guard self.settingsNavigation?.viewIfLoaded?.window != nil else { return }
                    AppUpdatePolicy().succeeded()
                    self.showVersionDetails(release, automatic: false)
                } else {
                    guard self.canAutomaticallyCheckUpdates else { return }
                    AppUpdatePolicy().succeeded()
                    if AppUpdatePolicy().shouldOffer(release, installedBuild: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0) {
                        self.showVersionDetails(release, automatic: true)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                AppUpdatePolicy().failed()
                if manual, self.settingsNavigation?.viewIfLoaded?.window != nil {
                    self.alert(CWL("检查更新失败"), error.localizedDescription)
                }
            }
        }
    }

    private func showVersionHistory() {
        let history = ReleaseHistoryView(installed: installedAppVersion, canDownload: { [weak self] in
            self?.running == false && UIApplication.shared.applicationState == .active
        })
        let controller = UIHostingController(rootView: NavigationStack {
            history.toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(CWL("完成")) { [weak self] in self?.updateSheet?.dismiss(animated: true) }
                }
            }
        })
        presentReleaseController(controller, automatic: false)
    }

    private func showVersionDetails(_ release: AppRelease, automatic: Bool) {
        let details = ReleaseDetailView(
            release: release, installed: installedAppVersion, latestTag: release.tag_name,
            canDownload: { [weak self] in
                self?.running == false && UIApplication.shared.applicationState == .active
            }, automatic: automatic, close: { [weak self] in
                self?.updateSheet?.dismiss(animated: true)
            })
        presentReleaseController(UIHostingController(rootView: NavigationStack { details }), automatic: automatic)
    }

    private func presentReleaseController(_ controller: UIViewController, automatic: Bool) {
        let presenter = settingsNavigation ?? self
        guard presenter.presentedViewController == nil else { return }
        controller.modalPresentationStyle = .pageSheet
        controller.sheetPresentationController?.detents = [.large()]
        updateSheet = controller
        updateSheetAutomatic = automatic
        controller.presentationController?.delegate = self
        presenter.present(controller, animated: true)
    }

    // MARK: Root

    fileprivate func rootSettingsPage() -> SettingsPageController {
        page(CWL("设置")) { [unowned self] in
            var connection: [SettingsRow] = [
                .page(CWL("使用说明"), icon: ("book.fill", .systemOrange)) { [unowned self] in self.usagePage() }
            ]
            connection.append(.page(CWL("小牛账户登录（实验）"), icon: ("person.crop.circle.fill", .systemIndigo), detail: {
                NiuKqiCredentialVault.shared.selectedVehicle() ?? CWL("小牛账号")
            }) { [weak self] in
                let page = NiuAccountController()
                page.applyRecommendation = { [weak self] in self?.applyNiuRecommendation($0) == true }
                page.onChange = { [weak self] in self?.reloadVisibleSettings() }
                return page
            })
            if needsNetworkDetails {
                connection.append(.page(CWL("Wi-Fi 与网络"), icon: ("wifi", .systemBlue), detail: { [unowned self] in
                    self.running || self.waitingForNetwork ? nil : CWL("添加")
                }) { [unowned self] in self.wifiForm(adding: true) })
            }
            connection.append(.page(CWL("Wi-Fi 预设"), icon: ("list.bullet", .systemBlue), detail: { WiFiPresetStore.selected()?.ssid ?? CWL("未选择") }) { [unowned self] in self.presetsPage() })
            connection.append(.page(CWL("蓝牙预设"), icon: ("antenna.radiowaves.left.and.right", .systemBlue),
                detail: { NiuBLEPreset.selected?.name ?? CWL("未选择") }) { [unowned self] in
                self.makeNiuBluetoothController(.presets)
            })
            connection.append(.control(CWL("当前输出"), icon: ("point.3.connected.trianglepath.dotted", .systemIndigo), headUnitOutput))
            if supportsNinebotVehicle {
                connection.append(.page(CWL("车辆配对"), icon: ("scooter", .systemBlue), detail: { [unowned self] in
                    self.ninebotVehicle?.garage.selected?.name ?? CWL("未选车辆")
                }) { [unowned self] in self.ninebotVehiclePage() })
            }
            connection.append(.page(CWL("车型预设"), icon: ("shippingbox", .systemBlue)) { [unowned self] in self.vehiclePresetsPage() })
            connection.append(.page(outputSettingsTitle, icon: ("slider.horizontal.3", .systemGray)) { [unowned self] in self.headUnitPage() })
            connection.append(.page(CWL("MFi 身份"), icon: ("key.horizontal.fill", .systemIndigo), detail: { [unowned self] in
                self.identityStatusShort()
            }) { [unowned self] in self.identityPage() })
            if outputMode == .browser {
                connection.append(.page(CWL("HTTPS 设置"), icon: ("lock.shield", .systemBlue)) { [unowned self] in self.httpsSettingsPage() })
            }
            return [
                SettingsSection(CWL("连接与输出"), connection),
                SettingsSection("CarPlay", footer: CWL("停止投屏后可切换。纯地图只影响外接画面，请在手机上操作。等待副屏或副屏断开时显示主屏。"), [
                    .page(CWL("画面"), icon: ("rectangle.on.rectangle", .systemGreen), detail: { [unowned self] in
                        if self.outputMode.isZXMoto { return "800×400 · H.264 · 30 FPS" }
                        if self.outputMode.zeehoProfile.map({ $0 != .zeeho62 }) == true || (self.outputMode.motorcycleProfile != nil && self.outputMode.motorcycleProfile?.transport != .thinkerRide) { return "跟随仪表上报尺寸" }
                        return self.outputMode.usesInstrumentWiFi ? CWL("仪表固定尺寸") : self.followsCarScreen ? CWL("跟随车机") : self.resolutionControl.selectedTitle.components(separatedBy: "（").first
                    }) { [unowned self] in self.displayPage() },
                    .control(CWL("副屏纯地图"), icon: ("map", .systemGreen), browserMapSwitch),
                    .control(CWL("CarPlay 外观"), icon: ("circle.lefthalf.filled", .systemBlue), appearanceControl),
                    .page(CWL("声音"), icon: ("speaker.wave.2.fill", .systemOrange), detail: { [unowned self] in
                        switch self.soundOutput {
                        case .carWithin: return CWL("接收设备播放")
                        case .phone: return CWL("iPhone 输出")
                        case .browser: return CWL("Wi-Fi 伴音")
                        }
                    }) { [unowned self] in self.soundPage() },
                    .control(CWL("驾驶位"), icon: ("steeringwheel", .systemTeal), driveControl),
                    .page(CWL("车辆名称与按钮"), icon: ("car.fill", .systemTeal)) { [unowned self] in self.vehiclePage() },
                    .page(CWL("车把按键（实验）"), icon: ("gamecontroller", .systemBlue)) { [unowned self] in self.handlebarPage() }
                ]),
                SettingsSection("电池", [
                    .page("电池与 BMS", icon: ("battery.100", .systemGreen)) { [unowned self] in self.antBMS.settingsPage() }
                ]),
                SettingsSection(CWL("后台与画中画"), footer: CWL("锁屏前，请在 iPhone「设置 › 通用 › CarPlay › CarWithin」中打开「锁定时允许 CarPlay」。后台运行会增加耗电。画中画仅显示实时画面。离开 App 时自动开启需打开 iPhone「设置 › 通用 › 画中画」中的自动选项。"), [
                    .control(CWL("锁屏与后台继续运行"), icon: ("lock.fill", .systemPurple), keepAliveSwitch),
                    .control(CWL("画中画开启时机"), icon: ("pip.fill", .systemIndigo), pictureInPictureTiming)
                ]),
                SettingsSection(CWL("支持"), [
                    .externalLink(CWL("关注作者"), icon: ("heart.fill", .systemRed), detail: CWL("GitHub")) {
                        UIApplication.shared.open(Self.authorURL)
                    },
                    .page(CWL("请我喝杯咖啡"), icon: ("cup.and.saucer.fill", .systemOrange)) {
                        DeveloperSupportViewController(openAlipayOnEntry: false)
                    },
                    .page(CWL("诊断与实验"), icon: ("stethoscope", .systemTeal), detail: {
                        LocalDiagnosticLog.isDebugModeEnabled ? CWL("调试模式已开启") : nil
                    }) { [unowned self] in self.diagnosticsPage() },
                    .externalLink(CWL("反馈与建议"), icon: ("bubble.left.and.bubble.right.fill", .systemBlue)) {
                        UIApplication.shared.open(Self.projectURL.appendingPathComponent("issues"))
                    },
                    .page(CWL("关于"), icon: ("info.circle.fill", .systemGray)) { [unowned self] in self.aboutPage() }
                ])
            ]
        }
    }

    // MARK: MFi 身份

    private func identityStatusShort() -> String {
        if AccessoryIdentityStore.hasStoredIdentity() {
            return AccessoryIdentityStore.storedIdentityIsUsable() ? CWL("已导入") : CWL("需重新导入")
        }
        return AccessoryIdentityStore.hasBundledIdentity() ? CWL("App 内置") : CWL("未导入")
    }

    private func identityStatusText(stored: Bool, bundled: Bool) -> String {
        if stored {
            return AccessoryIdentityStore.storedIdentityIsUsable()
                ? CWL("已导入到本机钥匙串，重启后保留")
                : CWL("本机钥匙串已有身份，但本地自检未通过")
        }
        if bundled {
            return identity == nil ? CWL("未导入；App 内置身份未通过本地自检")
                                   : CWL("未导入；正在使用 App 内置身份")
        }
        return CWL("未导入，也没有 App 内置身份")
    }

    private func identityPage() -> SettingsPageController {
        page(CWL("MFi 身份")) { [unowned self] in
            let stored = AccessoryIdentityStore.hasStoredIdentity()
            let bundled = AccessoryIdentityStore.hasBundledIdentity()
            var rows: [SettingsRow] = [
                .info(CWL("当前状态"), identityStatusText(stored: stored, bundled: bundled),
                      icon: ("info.circle.fill", .systemBlue)),
                .info(CWL("保存位置"), stored ? CWL("本机钥匙串 · 仅本机 · 解锁后可用")
                                            : bundled ? CWL("App 内置资源 · 只读") : CWL("无"),
                      icon: ("externaldrive.fill", .systemIndigo)),
                .action(stored ? CWL("替换已导入身份") : CWL("导入 MFi 文件"),
                        icon: ("square.and.arrow.down", .systemBlue),
                        detail: { [unowned self] in
                            self.running || self.waitingForNetwork ? CWL("运行中不可更改") : nil
                        }) { [weak self] in self?.chooseIdentityFiles() }
            ]
            if stored {
                rows.append(.action(CWL("移除已导入身份"), icon: ("trash", .systemRed), destructive: true) { [weak self] in
                    self?.confirmRemoveImportedIdentity()
                })
            }
            let guidance = stored
                ? CWL("导入新文件会替换本机 Keychain 中的身份；校验或写入失败时保留原有身份。移除只会删除本机导入的身份，App 内置资源不会被删除。")
                : CWL("一次选中三个配套文件。通过本地检查后，身份会自动保存到本机钥匙串。")
            return [
                SettingsSection(CWL("本机 MFi 身份"), footer: guidance + CWL("运行 CarPlay 时不能更换或移除身份。"), rows),
                SettingsSection(CWL("需要的文件"), [
                    .info("certificate.p7b", CWL("证书链（PKCS#7）")),
                    .info("leaf.cer", CWL("叶证书（DER）")),
                    .info("private.x963", CWL("P-256 私钥（X9.63）"))
                ]),
                SettingsSection(footer: CWL("文件名匹配不区分顺序，但必须恰好三个、无重复；单个文件不超过 64 KB。文件只读取一次并保存到本机 Keychain（锁定设备不可用），不会复制到文件系统、不会上传，也不写入 App 的偏好设置。App 只做本机私钥与叶证书签名自检，并检查 certificate.p7b 结构与叶证书；不能确认 Apple MFi 授权或服务器是否接受该身份。"), [])
            ]
        }
    }

    private func chooseIdentityFiles() {
        guard !running, !waitingForNetwork else {
            alert(CWL("暂时不能更换身份"), CWL("请先停止 CarPlay 或等待当前连接结束后再试。"))
            return
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: false)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        identityPicker = picker
        (settingsNavigation?.topViewController ?? self).present(picker, animated: true)
    }

    private func finishIdentityImport(_ urls: [URL]) {
        guard !running, !waitingForNetwork else {
            alert(CWL("暂时不能更换身份"), CWL("请先停止 CarPlay 或等待当前连接结束后再试。"))
            reloadVisibleSettings()
            return
        }
        do {
            identity = try AccessoryIdentityStore.importIdentity(from: urls)
            startButton.isEnabled = true
            statusLabel.text = CWL("可以开始连接")
            log(CWL("已导入本机 MFi 身份，ECDSA 自检和 certificate.p7b 检查通过"))
        } catch {
            alert(CWL("无法导入 MFi 身份"), error.localizedDescription)
            log(CWL("MFi 身份导入失败，请在 设置 › MFi 身份 查看说明后重试。"))
        }
        reloadVisibleSettings()
    }

    private func confirmRemoveImportedIdentity() {
        guard !running, !waitingForNetwork else {
            alert(CWL("暂时不能移除身份"), CWL("请先停止 CarPlay 或等待当前连接结束后再试。"))
            return
        }
        let confirmation = UIAlertController(
            title: CWL("移除已导入身份？"),
            message: CWL("只会删除本机 Keychain 中导入的身份；App 内置身份（如有）不会被删除。"),
            preferredStyle: .alert
        )
        confirmation.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        confirmation.addAction(UIAlertAction(title: CWL("移除"), style: .destructive) { [weak self] _ in
            guard let self else { return }
            guard !self.running, !self.waitingForNetwork else {
                self.alert(CWL("暂时不能移除身份"), CWL("请先停止 CarPlay 或等待当前连接结束后再试。"))
                self.reloadVisibleSettings()
                return
            }
            do {
                try AccessoryIdentityStore.removeImportedIdentity()
                self.loadIdentity()
                self.log(CWL("已移除本机导入的 MFi 身份"))
            } catch {
                self.loadIdentity()
                self.alert(CWL("无法移除 MFi 身份"), error.localizedDescription)
                self.log(CWL("MFi 身份移除失败，请在 设置 › MFi 身份 重试。"))
            }
            self.reloadVisibleSettings()
        })
        (settingsNavigation?.topViewController ?? self).present(confirmation, animated: true)
    }

    // MARK: CarPlay 画面

    fileprivate func displayPage() -> SettingsPageController {
        page(CWL("画面")) { [unowned self] in
            if let profile = outputMode.motorcycleProfile {
                return [SettingsSection(profile.title, footer: profile.instructions, [.info(CWL("仪表画面"), profile.detail)]),
                    viewAreaSection(),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])]
            }
            if let cfmoto = cfmotoProfile {
                let name = outputMode == .cfmoto5 ? CWL("春风 5 寸") : CWL("春风 6.2 寸")
                return [
                    SettingsSection(name, [.info(CWL("仪表画面"), "\(cfmoto.width)×\(cfmoto.height) · H.264 · PXC(TCP) · \(cfmoto.fps) FPS")]),
                    viewAreaSection(),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])
                ]
            }
            if let profile = outputMode.zeehoProfile {
                let size = profile != .zeeho62 ? "跟随仪表上报尺寸" : profile.preferredSize.description
                return [
                    SettingsSection(headUnitOutput.selectedTitle, [.info(CWL("仪表画面"), "\(size) · H.264 · 目标 \(selectedZeehoFrameRate.rawValue) FPS")]),
                    viewAreaSection(),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])
                ]
            }
            if let mode = outputMode.ninebotMode {
                let format: String
                switch mode {
                case .fiveInch: format = CWL("848×480 · H.264 · 最高 30 FPS")
                case .sevenInch: format = CWL("1024×600 · H.264 · 最高 25 FPS")
                case .fourThreeInch: format = CWL("480×272 · JPEG · 最高 10 FPS")
                }
                return [
                    SettingsSection(headUnitOutput.selectedTitle, [
                        .info(CWL("仪表画面"), format)
                    ]),
                    viewAreaSection(),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])
                ]
            }
            if outputMode == .tailingSeven {
                return [SettingsSection(outputMode.title, [.info(CWL("仪表画面"), "1024×600 · H.264 · 30 FPS")]), viewAreaSection()]
            }
            if outputMode == .tailing {
                return [
                    SettingsSection(CWL("台铃 4.3 寸"), footer: CWL("选择台铃输出时自动使用匹配的画面参数；切回其他输出后恢复原设置。"), [
                        .info(CWL("仪表画面"), CWL("480×272 · JPEG · 最高 20 FPS")),
                        .info(CWL("本机 CarPlay"), "960×544 · H.264 · 30 FPS")
                    ]),
                    viewAreaSection(),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])
                ]
            }
            if outputMode.isZXMoto {
                return [
                    SettingsSection(outputMode.title, [.info(CWL("仪表画面"), "800×400 · H.264 · 30 FPS")]),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])
                ]
            }
            if outputMode == .niu {
                let settings = NiuVideoSettings.load()
                return [
                    SettingsSection(outputMode.title, [.info(CWL("发送规格"), "\(niuSendSummary(settings)) · H.264 · \(settings.frameRate.summary) · \(settings.bitrate / 1000) kbps · 源 \(settings.sourceFrameRateSummary)")]),
                    viewAreaSection(),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])
                ]
            }
            var size: [SettingsRow] = [.control(CWL("画面尺寸"), icon: ("aspectratio.fill", .systemGreen), sizeModeControl)]
            if followsCarScreen {
                size.append(.page(CWL("车机屏幕"), icon: ("display", .systemGreen), detail: { [unowned self] in
                    self.targetScreen?.title ?? CWL("尚未记录")
                }) { [unowned self] in self.screensPage() })
            }
            size.append(.control(followsCarScreen ? CWL("最高分辨率") : CWL("分辨率"), icon: ("arrow.up.left.and.arrow.down.right", .systemGreen), resolutionControl))
            if !followsCarScreen {
                size.append(.control(CWL("画面比例"), icon: ("aspectratio", .systemGreen), aspectRatioControl))
            }
            if UIDevice.current.userInterfaceIdiom == .pad, modeControl.selectedSegmentIndex != 2 {
                size.append(.control(CWL("CarPlay 方向"), icon: ("rotate.right.fill", .systemGreen), orientationControl))
            }
            let plan = planDisplay(for: targetScreen)
            return [
                SettingsSection(footer: (followsCarScreen
                    ? CWL("启动时先用勾选的屏幕或最近一次设置。第一个网页接管后，窗口尺寸变化会在 CarWithin 回到前台时应用。更大的窗口按最高分辨率等比缩小。")
                    : CWL("选择比例后按分辨率档位计算尺寸，短边至少 320 像素，实际值见下方。2K/4K 会增加发热和带宽。"))
                    + (!followsCarScreen && outputMode != .browser ? CWL("\n此输出受 1920×1080 限制，较长的竖屏比例以实际尺寸为准。") : "")
                    + CWL("\n下次启动：{1}×{2} · {3} FPS · {4}", [String(describing: plan.width), String(describing: plan.height), String(describing: plan.fps), String(describing: plan.codec.displayName)]), size),
                SettingsSection(footer: CWL("自动帧率根据主网页选择 30 或 60 FPS。支持 H.265 的主网页会优先使用 H.265。"), [
                    .control(CWL("视频编码"), icon: ("film.fill", .systemGreen), codecControl),
                    .control(CWL("帧率"), icon: ("gauge.with.dots.needle.67percent", .systemGreen), frameRateControl)
                ]),
                SettingsSection(footer: CWL("浏览器画面持续卡顿时，自动以更轻的画面重启 CarPlay（先降到 30 FPS，再降到 720P），每次连接最多两次。"), [
                    .control(CWL("自动重启"), icon: ("arrow.clockwise", .systemGreen), autoRestartSwitch)
                ]),
                viewAreaSection(),
                SettingsSection(CWL("图标"), footer: CWL("图标越小，一页放下的越多。可以在「车机屏幕」为不同屏幕保存图标大小。"), [
                    .control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)
                ]),
                SettingsSection(footer: editingLockedFooter, [])
            ].filter { !$0.rows.isEmpty || $0.footer != nil }
        }
    }

    /// Row on the display page that opens the CarPlay area editor for the current output.
    private var motoplaySettingsKey: String? {
        outputMode.motorcycleProfile?.motoplaySettingsKey(ssid: ssidField.text ?? "")
    }

    private func viewAreaSection() -> SettingsSection {
        SettingsSection(footer: CWL("只让 CarPlay 画在输出画面的一部分，其余留黑。用于只显示画面一部分的仪表或自定义仪表布局。"), [
            .page(CWL("CarPlay 显示区域"), icon: ("rectangle.inset.filled", .systemGreen), detail: { [unowned self] in
                let plan = self.planDisplay(for: self.targetScreen)
                let area = self.loadViewArea(output: self.outputMode.rawValue)
                guard !area.isFull else { return CWL("全屏") }
                let rect = area.rect(width: plan.width, height: plan.height)
                return "\(rect.width)×\(rect.height)"
            }) { [unowned self] in self.viewAreaPage() }
        ])
    }

    /// Margins of the CarPlay area inside the output frame, saved per output (and NIU sending size).
    fileprivate func viewAreaPage() -> SettingsPageController {
        let output = outputMode.rawValue
        let instrument = viewAreaInstrumentKey
        let preview = ViewAreaPreview()
        let summary = StatusLabel()
        summary.numberOfLines = 0
        summary.font = .preferredFont(forTextStyle: .footnote)
        summary.textColor = .secondaryLabel
        return page(CWL("CarPlay 显示区域")) { [unowned self] in
            let plan = self.planDisplay(for: self.targetScreen)
            func refresh() {
                let rect = DisplayViewArea.load(output: output, instrument: instrument).rect(width: plan.width, height: plan.height)
                preview.update(width: plan.width, height: plan.height, area: rect)
                summary.text = CWL("输出画面 {1}×{2}；CarPlay 区域 {3}×{4}，起点 ({5}, {6})。", [
                    String(plan.width), String(plan.height), String(rect.width), String(rect.height),
                    String(rect.x), String(rect.y)])
            }
            refresh()
            let current = DisplayViewArea.load(output: output, instrument: instrument)
            func margin(_ title: String, _ side: WritableKeyPath<DisplayViewArea, Int>, limit: Int) -> SettingsRow {
                let stepper = MarginStepper(maximum: limit)
                stepper.value = current[keyPath: side]
                stepper.isEnabled = !self.running
                stepper.addAction(UIAction { _ in
                    var area = DisplayViewArea.load(output: output, instrument: instrument)
                    area[keyPath: side] = stepper.value
                    area.save(output: output, instrument: instrument)
                    refresh()
                }, for: .valueChanged)
                return .control(title, stepper)
            }
            var headerRows: [SettingsRow] = [.view(preview), .view(summary)]
            if output == HeadUnitOutput.niu.rawValue {
                headerRows.insert(.info(CWL("仪表与源画面"), niuSendSummary(NiuVideoSettings.load())), at: 0)
            }
            let marginFooter = output == HeadUnitOutput.niu.rawValue
                ? CWL("按 CarPlay 源画面的像素计算（小屏会自动放大源画布）。NIU 各预设和尺寸按画面尺寸分别保存，默认全屏；顶部留白可在这里调整。下次启动 CarPlay 时生效。区域每边至少保留 320 像素。")
                : CWL("按输出画面的像素计算，每种输出分别保存，下次启动 CarPlay 时生效。区域每边至少保留 320 像素。")
            return [
                SettingsSection(self.headUnitOutput.selectedTitle, headerRows),
                SettingsSection(CWL("边距"), footer: (self.editingLockedFooter.map { $0 + "\n" } ?? "") + marginFooter, [
                    margin(CWL("左"), \.left, limit: plan.width),
                    margin(CWL("右"), \.right, limit: plan.width),
                    margin(CWL("上"), \.top, limit: plan.height),
                    margin(CWL("下"), \.bottom, limit: plan.height)
                ]),
                SettingsSection([.action(CWL("恢复全屏"), icon: ("arrow.up.left.and.arrow.down.right", .systemGray)) { [unowned self] in
                    guard !self.running else { return }
                    DisplayViewArea.full.save(output: output, instrument: instrument)
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }])
            ]
        }
    }

    private func applyNiuRecommendation(_ advice: NiuProjectionRecommendation) -> Bool {
        guard let preset = advice.preset else { return false }
        let mode: NiuWifiLinkMode? = preset.modelIdentity?.requiresDirectP2P == true ? nil :
            (advice.preferredMode ?? (preset == .fxPro2025 ? .phoneHotspot : .instrumentWiFi))
        return applyNiuPreset(preset, selectingOutput: true, modelSelection: true, preferredMode: mode)
    }

    /// 选择小牛预设的唯一入口：尺寸、默认视频参数、分片格式和存档保持一致。
    /// 标准档使用 60 FPS / 6 Mbps，试配车型按各自的 modelTransportDefaults 应用。
    /// `selectingOutput` 用于车型预设页，直接切到小牛 Wi-Fi 投屏。
    /// `modelSelection` 只在显式点选车型时传入：旧车型会复位试配互通开关；
    /// 官方尺寸/自定义尺寸只是改尺寸，保留严格启动、心跳、超时、日志等手动选择。
    @discardableResult
    private func applyNiuPreset(_ preset: NiuPreset, resolution: NiuResolution? = nil,
                                selectingOutput: Bool = false,
                                modelSelection: Bool = false,
                                preferredMode: NiuWifiLinkMode? = nil) -> Bool {
        guard !running, !waitingForNetwork else { return false }
        var settings = NiuVideoSettings.load()
        let previousPreset = settings.preset
        settings.preset = preset
        if modelSelection {
            let previousModel = settings.model
            settings.model = preset.modelIdentity
            if settings.model == .nxPro2025 || settings.model == .fxPro2025 {
                settings.fragmentedWrite = true
                settings.fragmentDelayMs = 1
                settings.spsLevel = settings.model == .nxPro2025 ? .level31 : .auto
                settings.checksum = .crc16
            } else if previousModel == .nxPro2025 || previousModel == .fxPro2025 {
                settings.loadPacketPreferences()
                if settings.sourceFrameRate == .fps30 { settings.sourceFrameRate = .fps60 }
            }
        }
        settings.resolution = preset.resolution ?? resolution ?? settings.resolution
        if !modelSelection, let model = settings.model, model == .nxPro2025 || model == .fxPro2025 {
            // A size change must not reset this model's packet layout.
            settings.preset = model.preset
        } else if let modelDefaults = preset.modelTransportDefaults {
            settings.frameRate = NiuFrameRate(rawValue: modelDefaults.frameRate) ?? settings.frameRate
            settings.sourceFrameRate = NiuSourceFrameRate(rawValue: modelDefaults.sourceFrameRate) ?? settings.sourceFrameRate
            settings.bitrateLimit = NiuBitrate(rawValue: modelDefaults.bitrateMbps) ?? settings.bitrateLimit
            settings.keyframeInterval = NiuKeyframeInterval(rawValue: modelDefaults.keyframeIntervalSeconds) ?? settings.keyframeInterval
            settings.format = modelDefaults.format
            settings.strictStart = modelDefaults.strictStart
            settings.periodicHeartbeat = modelDefaults.periodicHeartbeat
            settings.heartbeatInterval = NiuHeartbeatInterval(rawValue: modelDefaults.heartbeatIntervalSeconds) ?? settings.heartbeatInterval
            settings.heartbeatTimeout = NiuHeartbeatTimeout(rawValue: modelDefaults.heartbeatTimeoutSeconds) ?? settings.heartbeatTimeout
            settings.responseLogging = modelDefaults.responseLogging
        } else if modelSelection {
            // 显式点选旧车型时复位互通开关，避免旧仪表还在等 06/07 ACK 而黑屏。
            // NX 风速 Pro 的直连配置在下面单独套用，不重置回包超时和日志。
            if preset.modelIdentity == nil {
                settings.strictStart = false
                settings.periodicHeartbeat = false
                settings.heartbeatTimeout = .off
                settings.responseLogging = false
                settings.idleHeartbeatCompat = false
            }
            // 试配车型把源帧率设成 30；切回旧车型时恢复 60，避免输出被意外限制在 30 FPS。
            if previousPreset.isExperimentalModel, settings.sourceFrameRate == .fps30 {
                settings.sourceFrameRate = .fps60
            }
        }
        if let presetDefaults = settings.preset.standardVideoDefaults {
            // 显式点选标准/车型预设：H.264、默认 60 FPS、固定 6,000,000 bit/s；
            // 用户已经选择「动态（10–60 FPS）」时保留动态帧率，其他独立设置同样保持不变。
            if settings.frameRate != .automatic {
                settings.frameRate = NiuFrameRate(rawValue: presetDefaults.frameRate) ?? settings.frameRate
            }
            settings.bitrateLimit = NiuBitrate(rawValue: presetDefaults.bitrateMbps) ?? settings.bitrateLimit
        }
        if settings.preset.standardVideoDefaults != nil {
            // 预设选择允许把分片格式重置为默认倒计数；其他设置页不会改动格式。
            settings.format = .countdown
        }
        if modelSelection, preset.modelIdentity?.requiresDirectP2P == true {
            // NX 风速 Pro 车型：直连会话固定时间戳＋倒计数＋CRC16、严格启动、关闭主动心跳。
            settings.format = .timestampCountdown
            settings.strictStart = true
            settings.periodicHeartbeat = false
            settings.idleHeartbeatCompat = false
            // 车型默认保留原始 SPS；用户之后仍可在 SPS 设置里手动选择等级。
            settings.spsLevel = .auto
        }
        // 车型/尺寸切换后读取目标车型自己的画面比例补偿，避免旧车型设置泄漏或覆盖目标设置。
        settings.aspectCompensation = NiuAspectCompensationStore.load(
            preset: settings.preset, model: settings.model, resolution: settings.resolution)
        if modelSelection, preset.modelIdentity == .fxPro2025 {
            // Re-selecting the FX Pro preset restores its experimental defaults (merge off).
            settings.mergeKeyframeParameterSets = false
            NiuKeyframeSendPolicy.reset()
        }
        settings.save()
        if modelSelection {
            applyNiuModelLinkSelection(settings.model, preferredMode: preferredMode)
        }
        if selectingOutput {
            headUnitOutput.selectedSegmentIndex = HeadUnitOutput.niu.menuIndex
            headUnitOutputChanged()
        }
        refreshNiuIdleStatus()
        reloadVisibleSettings()
        return true
    }

    private func niuPresetSections() -> [SettingsSection] {
        let wifiRows: [SettingsRow] = NiuPreset.niuModelCases.map { preset in
            var row = SettingsRow.action(preset.modelName ?? preset.title,
                                         icon: Self.niuModelIcon(preset)) { [weak self] in
                self?.applyNiuPreset(preset, selectingOutput: true, modelSelection: true)
            }
            row.subtitle = {
                let settings = NiuVideoSettings.load()
                let selected = preset.modelIdentity.map { settings.model == $0 }
                    ?? (settings.model == nil && settings.preset == preset)
                return "Wi-Fi · " + Self.niuModelSubtitle(preset, current: selected ? settings : nil)
            }
            row.checked = { [weak self] in
                guard let self, self.outputMode == .niu else { return false }
                let settings = NiuVideoSettings.load()
                return preset.modelIdentity.map { settings.model == $0 }
                    ?? (settings.model == nil && settings.preset == preset)
            }
            return row
        }
        let bluetoothRows: [SettingsRow] = NiuPhotoModel.allCases.map { model in
            let icon = model == .wind ? "niu_nx_wind" : "niu_nxt_play"
            var row = SettingsRow.action(model.title, icon: (icon, .label)) { [weak self] in
                guard let self, !self.running, !self.waitingForNetwork else { return }
                NiuPhotoModel.current = model
                self.headUnitOutput.selectedSegmentIndex = HeadUnitOutput.niuBLE.menuIndex
                self.headUnitOutputChanged()
            }
            row.subtitle = {
                let width = NiuPhotoField.width.read(for: model)
                let height = NiuPhotoField.height.read(for: model)
                let interval = NiuPhotoField.interval.read(for: model)
                return CWL("蓝牙") + " · JPEG \(width)×\(height) · \(interval) ms" +
                    (model == .play ? CWL(" · 待验证") : "")
            }
            row.checked = { [weak self] in
                self?.outputMode == .niuBLE && NiuPhotoModel.current == model
            }
            return row
        }
        return [
            SettingsSection(CWL("小牛 Wi-Fi 投屏"), headerImage: "niu_nxt_hyper", wifiRows),
            SettingsSection(CWL("小牛蓝牙投屏"), headerImage: "niu_nx_wind", bluetoothRows)
        ]
    }

    fileprivate func niuModelPresetsPage() -> SettingsPageController {
        page(CWL("车型预设")) { [unowned self] in
            guard !running, !waitingForNetwork else { return [SettingsSection(footer: editingLockedFooter, [])] }
            let selected = NiuVideoSettings.load()
            var sections = niuPresetSections()
            if outputMode == .niu && selected.preset.isExperimentalModel {
                var edit = SettingsRow.action(CWL("修改当前车型尺寸…"), icon: ("aspectratio", .systemTeal)) { [unowned self] in
                    self.presentNiuCustomResolution(preservingModel: true)
                }
                edit.subtitle = {
                    CWL("当前 {1}；只改尺寸，保留车型和试配参数", [NiuVideoSettings.load().resolution.title])
                }
                sections.append(SettingsSection(footer: CWL("建议尺寸不是硬限制；修改后仍是同一车型预设，可用于校正实际仪表画面。"), [edit]))
            }
            return sections
        }
    }

    private static func niuModelSubtitle(_ preset: NiuPreset, current: NiuVideoSettings?) -> String {
        if let current {
            let rate = current.bitrateLimit == .auto ? CWL("自动") : "\(current.bitrateLimit.rawValue) Mbps"
            return "\(current.resolution.title) · \(current.frameRate.summary) · \(rate)"
        }
        let video = preset.standardVideoDefaults
        let transport = preset.modelTransportDefaults
        let fps = transport?.frameRate ?? video?.frameRate ?? 60
        let mbps = transport?.bitrateMbps ?? video?.bitrateMbps ?? 6
        return "\(preset.resolution?.title ?? "") · \(fps) FPS · \(mbps) Mbps"
    }

    private static func niuModelIcon(_ preset: NiuPreset) -> (String, UIColor) {
        switch preset {
        case .nxtHyper260: return ("niu_nxt_hyper", .label)
        case .niuOS800x480: return ("niu_nx_wind_pro", .label)
        case .nxPro2025: return ("niu_nx_pro", .label)
        case .fxPro2025: return ("niu_fx_pro", .label)
        case .nxtMaster2025: return ("niu_nxt_ultra", .label)
        case .u3All2026: return ("niu_u3_pro", .label)
        default: return ("scooter", .systemGray)
        }
    }

    /// 仅小牛 FX Pro 2025 的 Wi-Fi 输出显示：关键帧合并发送（实验，默认关，下次投屏生效）。
    private func niuFXProKeyframeSection(_ settings: NiuVideoSettings) -> SettingsSection? {
        guard settings.model == .fxPro2025 else { return nil }
        let strategyDetail: () -> String = {
            let current = NiuVideoSettings.load()
            guard current.model == .fxPro2025 else { return CWL("仅小牛 FX Pro 2025 可用") }
            return current.mergeKeyframeParameterSets
                ? CWL("已开启（实验）：每个 IDR 合并 SPS/PPS+IDR，下次投屏生效")
                : CWL("已关闭（默认）：分离 SPS/PPS 并会话内去重，下次投屏生效")
        }
        return SettingsSection(CWL("FX Pro 关键帧策略（实验）"), footer: CWL("仅小牛 FX Pro 2025 的 Wi-Fi 输出显示，默认关闭并单独保存。关闭时保持原有行为：主发送路径将每个 IDR 的 SPS/PPS 作为独立配置帧发送并在会话内去重，屏幕共享扩展保持原前置方式；开启后主发送路径每个 H.264 IDR 以 SPS/PPS+IDR 同一访问单元发送（仍按当前分片格式正常分片），跳过拆分和会话内去重，屏幕共享扩展同样确保关键帧带 SPS/PPS 且避免重复前置。不改变编码器档位、分辨率、帧率、SPS 等级、GOP、心跳或其他协议默认。切换只在下次启动 CarPlay 或独立投屏生效，不会热改当前会话；日志会标明本次会话策略，首帧写入不代表仪表已显示。"), [
            niuToggleRow(CWL("关键帧合并发送（实验）"), icon: ("rectangle.compress.vertical", .systemIndigo),
                         value: settings.mergeKeyframeParameterSets) { [unowned self] value in
                self.saveNiuFXProKeyframeMerge(value)
            },
            .info(CWL("当前关键帧策略"), strategyDetail(), icon: ("info.circle", .systemGray))
        ])
    }

    private func saveNiuFXProKeyframeMerge(_ enabled: Bool) {
        guard !running, !waitingForNetwork else { return }
        var settings = NiuVideoSettings.load()
        guard settings.model == .fxPro2025 else { return }
        settings.mergeKeyframeParameterSets = enabled
        settings.save()
        log("小牛投屏：FX Pro 关键帧合并发送（实验）\(enabled ? "已开启" : "已关闭")，下次启动 CarPlay/独立投屏生效；本次会话策略不变，写入不代表仪表已显示")
        refreshNiuIdleStatus()
    }

    /// 仪表互通开关：严格启动确认、周期心跳、心跳超时和回包日志互相独立。
    private func niuTransportSection() -> SettingsSection {
        let settings = NiuVideoSettings.load()
        return SettingsSection(CWL("仪表互通（实验）"), footer: CWL("严格启动：直接发送 05/07，收到有效 06/07（序号 0、状态 0）后才发送画面，10 秒未确认则重连；关闭时保持旧 05/09 握手，行为不变。周期心跳：总开关关闭时不发送任何 05/09，也不改变原有独立读超时。开启总开关并勾选“空闲心跳兼容”后改为空闲策略：仅当前连接成功写入（视频/控制/心跳）空闲严格超过 3 秒才发一次 05/09，不再并行周期心跳；读空闲严格超过 10 秒未收到有效回包才重连。关闭空闲兼容即恢复上面的心跳间隔与超时设置，NX 风速 Pro 直连会话的临时关闭不写回存档。心跳只在两帧之间发送，不会插入整帧写入中间。超时检测：在设定秒数内没有有效心跳或启动 ACK 就重连。回包日志复用现有可导出日志，只记录类型/状态/长度/CRC/距连接时间，不含画面内容或凭据。所有开关各自保存；从试配车型切回旧车型会自动关闭这些实验项。小牛 NX 风速 Pro + 直连模式会在启动会话时临时强制严格启动并使用时间戳＋倒计数＋CRC16、关闭主动心跳，不写回这里的存档值。修改后下次启动 CarPlay/投屏生效。"), [
            niuToggleRow(CWL("导航启动确认"), icon: ("checkmark.shield.fill", .systemGreen),
                         value: settings.strictStart) { [unowned self] value in
                self.saveNiuTransport { $0.strictStart = value }
            },
            niuToggleRow(CWL("周期心跳"), icon: ("waveform.path.ecg", .systemTeal),
                         value: settings.periodicHeartbeat) { [unowned self] value in
                self.saveNiuTransport { $0.periodicHeartbeat = value }
            },
            niuToggleRow(CWL("空闲心跳兼容（写>3s/读>10s）"), icon: ("waveform.path.ecg.rectangle", .systemTeal),
                         value: settings.idleHeartbeatCompat) { [unowned self] value in
                self.saveNiuTransport { $0.idleHeartbeatCompat = value }
            },
            SettingsRow.page(CWL("心跳发送间隔"), icon: ("clock", .systemBlue),
                             detail: { "\(NiuVideoSettings.load().heartbeatInterval.rawValue) 秒" }) { [unowned self] in
                self.niuHeartbeatIntervalPage()
            },
            SettingsRow.page(CWL("心跳超时检测"), icon: ("timer", .systemOrange),
                             detail: { NiuVideoSettings.load().heartbeatTimeout.title }) { [unowned self] in
                self.niuHeartbeatTimeoutPage()
            },
            niuToggleRow(CWL("仪表回包日志"), icon: ("doc.text", .systemGray),
                         value: settings.responseLogging) { [unowned self] value in
                self.saveNiuTransport { $0.responseLogging = value }
            }
        ])
    }

    private func niuToggleRow(_ title: String, icon: (String, UIColor), value: Bool,
                              onChange: @escaping (Bool) -> Void) -> SettingsRow {
        let toggle = UISwitch()
        toggle.isOn = value
        toggle.isEnabled = !running
        toggle.addAction(UIAction { [weak self, weak toggle] _ in
            guard let self, let toggle, !self.running else { return }
            onChange(toggle.isOn)
            self.refreshNiuIdleStatus()
            (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
        }, for: .valueChanged)
        return .control(title, icon: icon, toggle)
    }

    private func saveNiuTransport(_ change: (inout NiuVideoSettings) -> Void) {
        guard !running else { return }
        var settings = NiuVideoSettings.load()
        change(&settings)
        settings.save()
        refreshNiuIdleStatus()
    }

    /// 小牛 Wi-Fi 画面比例补偿：按车型独立保存，修改后下次启动 CarPlay 生效。
    private func niuAspectSection() -> SettingsSection {
        let settings = NiuVideoSettings.load()
        let compensation = settings.aspectCompensation
        let geometry = settings.aspectGeometry
        return SettingsSection(CWL("画面比例补偿"), footer: geometry.effectiveSummary + "\n" + CWL("仅用于小牛 Wi-Fi。水平与垂直可调 50%–150%（5% 步进）。关闭或两轴相等时画面不变，按车型保存，下次启动 CarPlay 生效。"), [
            niuToggleRow(CWL("画面比例补偿"), icon: ("aspectratio", .systemGreen),
                         value: compensation.isEnabled) { [unowned self] value in
                self.saveNiuAspect { $0.isEnabled = value }
            },
            SettingsRow.page(CWL("水平比例"), icon: ("arrow.left.and.right", .systemBlue),
                             detail: { "\(NiuVideoSettings.load().aspectCompensation.horizontalPercent)%" }) { [unowned self] in
                self.niuAspectPercentPage(horizontal: true)
            },
            SettingsRow.page(CWL("垂直比例"), icon: ("arrow.up.and.down", .systemBlue),
                             detail: { "\(NiuVideoSettings.load().aspectCompensation.verticalPercent)%" }) { [unowned self] in
                self.niuAspectPercentPage(horizontal: false)
            }
        ])
    }

    private func saveNiuAspect(_ change: (inout NiuAspectCompensation) -> Void) {
        guard !running else { return }
        var settings = NiuVideoSettings.load()
        change(&settings.aspectCompensation)
        settings.save()
        refreshNiuIdleStatus()
    }

    fileprivate func niuAspectPercentPage(horizontal: Bool) -> SettingsPageController {
        let title = horizontal ? CWL("水平比例") : CWL("垂直比例")
        return page(title) { [unowned self] in
            let rows = NiuAspectCompensation.percentages.map { value in
                var row = SettingsRow.action("\(value)%") { [unowned self] in
                    guard !self.running else { return }
                    self.saveNiuAspect { compensation in
                        if horizontal {
                            compensation.horizontalPercent = value
                        } else {
                            compensation.verticalPercent = value
                        }
                    }
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = {
                    let compensation = NiuVideoSettings.load().aspectCompensation
                    return (horizontal ? compensation.horizontalPercent : compensation.verticalPercent) == value
                }
                return row
            }
            return [SettingsSection(footer: CWL("可选 50%–150%，5% 步进。关闭或两轴相等时画面不变，下次启动 CarPlay 生效。"), rows)]
        }
    }

    fileprivate func niuHeartbeatIntervalPage() -> SettingsPageController {
        page(CWL("心跳发送间隔")) { [unowned self] in
            let rows = NiuHeartbeatInterval.allCases.map { interval in
                var row = SettingsRow.action(interval.title, icon: ("clock", .systemBlue)) { [unowned self] in
                    guard !self.running else { return }
                    self.saveNiuTransport { $0.heartbeatInterval = interval }
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().heartbeatInterval == interval }
                return row
            }
            return [SettingsSection(footer: CWL("仅在「周期心跳」开启时生效，默认 3 秒。心跳是现有的 05/09 帧，只在两帧之间或空闲/暂停时发送；关闭周期心跳不会改变旧握手。修改后下次启动 CarPlay 生效。"), rows)]
        }
    }

    fileprivate func niuHeartbeatTimeoutPage() -> SettingsPageController {
        page(CWL("心跳超时检测")) { [unowned self] in
            let rows = NiuHeartbeatTimeout.allCases.map { timeout in
                var row = SettingsRow.action(timeout.title, icon: ("timer", .systemOrange)) { [unowned self] in
                    guard !self.running else { return }
                    self.saveNiuTransport { $0.heartbeatTimeout = timeout }
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().heartbeatTimeout == timeout }
                return row
            }
            return [SettingsSection(footer: CWL("默认关闭。开启后从连接建立或最近一次有效心跳/启动 ACK 起计时；即使没有视频帧，超时也会走现有连接失败路径重连。只有有效心跳或成功 06/07 会刷新计时，未知回包不会。修改后下次启动 CarPlay 生效。"), rows)]
        }
    }

    /// 试配车型可编辑尺寸，摘要必须显示实际尺寸而不是固定的建议值。
    /// 显式车型身份优先，NX 即使改成自定义尺寸也保留车型名。
    private static func niuPresetSummary(_ settings: NiuVideoSettings) -> String {
        if let model = settings.model {
            return "\(model.displayName) · \(settings.resolution.title)"
        }
        guard let name = settings.preset.modelName else { return settings.preset.title }
        guard settings.preset.isExperimentalModel else { return settings.preset.title }
        return "\(name) · \(settings.resolution.title)"
    }

    /// 试配车型的尺寸只是建议值：只改尺寸，保留当前车型、严格启动、心跳、超时等设置。
    private func updateNiuModelResolution(_ resolution: NiuResolution) {
        guard !running, !waitingForNetwork else { return }
        var settings = NiuVideoSettings.load()
        guard settings.preset.isExperimentalModel else { return }
        settings.resolution = resolution
        settings.save()
        refreshNiuIdleStatus()
        reloadVisibleSettings()
    }

    /// Third level: NIU instrument/sending resolution, including custom sizes.
    fileprivate func niuResolutionPage() -> SettingsPageController {
        page(CWL("仪表与分辨率")) { [unowned self] in
            func presetRow(_ preset: NiuPreset) -> SettingsRow {
                var row = SettingsRow.action(preset.title) { [unowned self] in
                    self.applyNiuPreset(preset)
                }
                row.subtitle = { preset.detail }
                row.checked = {
                    let current = NiuVideoSettings.load()
                    if current.model == .nxPro2025 || current.model == .fxPro2025 { return current.resolution == preset.resolution }
                    return current.preset == preset
                }
                return row
            }
            var custom = SettingsRow.action(CWL("自定义宽度 × 高度…")) { [unowned self] in
                self.presentNiuCustomResolution()
            }
            custom.subtitle = { CWL("当前 {1}；未知屏幕可自行填写", [NiuVideoSettings.load().resolution.title]) }
            custom.checked = {
                let current = NiuVideoSettings.load()
                return current.preset == .custom || ((current.model == .nxPro2025 || current.model == .fxPro2025) &&
                    !NiuResolution.androidPresets.contains(current.resolution))
            }
            return [
                SettingsSection(CWL("标准预设"), footer: CWL("NX Pro 2025 只调整尺寸，保留发送参数。其他车型选中后自动保存分辨率，套用默认 60 FPS、6 Mbps 和倒计数分片（已选「动态」时保留动态）；严格启动、心跳、超时和回包日志保持不变。关键帧、SPS 等级和校验保持原设置。车型预设请在上方「车型预设」里选择，这里不再重复列出。800×480 同时也是小牛 NX 风速 Pro 车型尺寸：这里只改尺寸，不会激活车型直连配置；已选车型后改尺寸也会保留车型身份。"), NiuPreset.androidCases.map(presetRow)),
                SettingsSection(footer: CWL("自定义尺寸需为偶数，范围 240–1920（480×192 例外），面积不超过 1920×1080。CarPlay 每边至少 320 像素，小屏会自动放大源画布再缩到仪表尺寸。自定义尺寸不会改动四个官方尺寸或车型预设。"), [custom])
            ]
        }
    }

    private func presentNiuCustomResolution(preservingModel: Bool = false) {
        guard !running else { return }
        let current = NiuVideoSettings.load().resolution
        let alert = UIAlertController(title: preservingModel ? CWL("修改车型尺寸") : CWL("自定义分辨率"),
            message: preservingModel
                ? CWL("该尺寸只是试配建议值；输入新的偶数宽高后会保留当前车型及其试配参数。范围 240–1920（480×192 例外），面积不超过 1920×1080。未验证尺寸只保证协议能发送。")
                : CWL("输入仪表画面宽度和高度：偶数、240–1920（官方 480×192 例外）、面积不超过 1920×1080。「保存」会在输入有效后可用。未验证尺寸只保证协议能发送。"),
            preferredStyle: .alert)
        let confirm = UIAlertAction(title: CWL("保存"), style: .default) { [weak self, weak alert] _ in
            guard let self, !self.running else { return }
            let width = Int(alert?.textFields?.first?.text ?? "") ?? 0
            let height = Int(alert?.textFields?.last?.text ?? "") ?? 0
            guard NiuResolution.valid(width: width, height: height) else { return }
            let resolution = NiuResolution(width: width, height: height)
            if preservingModel {
                self.updateNiuModelResolution(resolution)
            } else {
                self.applyNiuPreset(.custom, resolution: resolution)
            }
        }
        confirm.isEnabled = false
        var validate: (() -> Void)?
        validate = { [weak alert, weak confirm] in
            let width = Int(alert?.textFields?.first?.text ?? "") ?? 0
            let height = Int(alert?.textFields?.last?.text ?? "") ?? 0
            confirm?.isEnabled = NiuResolution.valid(width: width, height: height)
        }
        alert.addTextField { field in
            field.placeholder = CWL("宽度")
            field.keyboardType = .numberPad
            field.text = String(current.width)
            field.addAction(UIAction { _ in validate?() }, for: .editingChanged)
        }
        alert.addTextField { field in
            field.placeholder = CWL("高度")
            field.keyboardType = .numberPad
            field.text = String(current.height)
            field.addAction(UIAction { _ in validate?() }, for: .editingChanged)
        }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(confirm)
        validate?()
        (settingsNavigation?.topViewController ?? self).present(alert, animated: true)
    }

    /// Third level: NIU sending frame rate. Automatic dynamic pacing plus fixed 10–60 FPS
    /// for the instrument acceptance test.
    fileprivate func niuFrameRatePage() -> SettingsPageController {
        page(CWL("帧率")) { [unowned self] in
            let rows = NiuFrameRate.allCases.map { rate in
                var row = SettingsRow.action(rate.title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.frameRate = rate
                    settings.save()
                    self.refreshNiuIdleStatus()
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().frameRate == rate }
                return row
            }
            return [SettingsSection(footer: CWL("地图节拍（2–6 FPS）仅在前台使用已获授权的定位速度，间隔 170–500 ms。无权限、后台或速度无效时为 500 ms，不保存位置。\n动态（10–60 FPS）：静止时约 10 FPS 抽样检测并跳过重复画面，画面变化时 30 FPS，连续变化（如拖动地图）最高 60 FPS，且受解析后的「CarPlay 源帧率」上限约束；静止时仍按关键帧间隔补帧。动态只调整发送节奏，不会触发「自动刷新画面」或「大变化后刷新画面」。标准预设默认 60 FPS；小牛 APP 原版为 15 FPS，13 FPS 仅作低码率参考。30 FPS 以上是实验档：仪表可能逐渐积压或花屏，仅用于测试仪表接受的帧率上限。帧率越高，同样画质下码率越高；10 FPS 时每帧运动量更大，更容易出现块状马赛克。修改后下次启动 CarPlay 生效。"), rows)]
        }
    }

    fileprivate func niuFragmentDelayPage() -> SettingsPageController {
        let values = [0, 1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30, 40, 50, 75, 100]
        return page(CWL("逐片发送间隔")) { [unowned self] in
            let current = NiuVideoSettings.load().fragmentDelayMs
            let rows = values.map { value in
                var row = SettingsRow.action(value == 0 ? CWL("0 ms（最快）") : "\(value) ms") { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.fragmentDelayMs = value
                    settings.save()
                    self.refreshNiuIdleStatus()
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().fragmentDelayMs == value }
                return row
            }
            return [SettingsSection(footer: CWL("只在「逐片发送」开启时生效。间隔越大，仪表越有时间处理每个 4096 字节分片，拖移花屏通常越少，但实际帧率会下降；0 ms 最快，100 ms 最保守。建议从 1 ms 开始，逐档加大找到画质和流畅度的平衡点。修改后下次启动 CarPlay 生效。"), rows)]
        }
    }

    fileprivate func niuAutoRefreshPage() -> SettingsPageController {
        page(CWL("自动刷新画面")) { [unowned self] in
            let rows = NiuAutoRefresh.allCases.map { refresh in
                var row = SettingsRow.action(refresh.title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.autoRefresh = refresh
                    settings.save()
                    self.refreshNiuIdleStatus()
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().autoRefresh == refresh }
                return row
            }
            return [SettingsSection(footer: CWL("每隔设定时间自动请求新的 CarPlay 关键帧、重建发送编码器并强制新 IDR，不重连 TCP；自动计时刷新不暂停画面。手动「刷新画面（不重连）」仍会短暂停顿。用于缓解长时间停放后的“越放越糊”。"), rows)]
        }
    }

    fileprivate func niuQualityPage() -> SettingsPageController {
        page(CWL("画质")) { [unowned self] in
            let rows = NiuQuality.allCases.map { quality in
                var row = SettingsRow.action(quality.title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.quality = quality
                    settings.save()
                    self.refreshNiuIdleStatus()
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().quality == quality }
                return row
            }
            return [SettingsSection(footer: CWL("仅在「码率 = 自动」时生效：每像素每帧比特数，省流 0.10、标准 0.16、清晰 0.24、超清 0.32、极清 0.40。拖动地图出现彩色噪点时优先试「超清/极清」，或直接指定更高码率。修改后下次启动 CarPlay 生效。"), rows)]
        }
    }

    fileprivate func niuBitratePage() -> SettingsPageController {
        page(CWL("码率")) { [unowned self] in
            let rows = NiuBitrate.allCases.map { bitrate in
                var row = SettingsRow.action(bitrate.title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.bitrateLimit = bitrate
                    settings.save()
                    self.refreshNiuIdleStatus()
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().bitrateLimit == bitrate }
                if bitrate == .auto {
                    row.subtitle = { "约 \(NiuVideoSettings.load().bitrate / 1000) kbps" }
                }
                return row
            }
            return [SettingsSection(footer: CWL("标准预设固定 6 Mbps；小牛 Android 原始参考为 1 Mbps。自动档按 宽×高×帧率×画质 计算，最高 6 Mbps。仪表端持续花屏时，先固定 2–4 Mbps 测试是画质不足还是解码器扛不住；固定码率下「画质」不再生效。修改后下次启动 CarPlay 生效。"), rows)]
        }
    }

    fileprivate func niuKeyframePage() -> SettingsPageController {
        page(CWL("关键帧间隔")) { [unowned self] in
            let rows = NiuKeyframeInterval.allCases.map { interval in
                var row = SettingsRow.action(interval.title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.keyframeInterval = interval
                    settings.save()
                    self.refreshNiuIdleStatus()
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().keyframeInterval == interval }
                return row
            }
            return [SettingsSection(footer: CWL("关键帧（IDR）和静止画面补帧都按此间隔发送，默认 1 秒。1 秒更抗丢帧，2 秒更省码率；与帧率、码率、校验、SPS 声明互不影响。修改后下次启动 CarPlay 生效。"), rows)]
        }
    }

    fileprivate func niuSPSLevelPage() -> SettingsPageController {
        page(CWL("H.264 等级（SPS 声明）")) { [unowned self] in
            let rows = NiuSPSLevel.allCases.map { level in
                var row = SettingsRow.action(level.title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.spsLevel = level
                    settings.save()
                    self.refreshNiuIdleStatus()
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().spsLevel == level }
                return row
            }
            return [SettingsSection(footer: CWL("只改写输出码流 SPS 的 level_idc，用于兼容性排查；不会改变编码器或仪表硬件的实际能力。声明低于实际码流可能花屏或拒解，高于仪表支持也可能被拒绝。自动（0）保留 VideoToolbox 原始 SPS。修改后下次启动 CarPlay 生效。"), rows)]
        }
    }

    fileprivate func niuFragmentFormatPage() -> SettingsPageController {
        page(CWL("分片格式")) { [unowned self] in
            let rows = NiuFragmentFormat.allCases.map { format in
                var row = SettingsRow.action(format.title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.format = format
                    settings.save()
                    self.refreshNiuIdleStatus()
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().format == format }
                return row
            }
            return [SettingsSection(footer: CWL("倒计数是标准分片格式；时间戳＋字节偏移由发送端自动填写时间戳、整帧长度和偏移，该格式没有校验字段；时间戳＋倒计数把 32 位 Unix 秒和剩余分片数一起发送，固定 CRC16。分片格式与分辨率、帧率、码率、关键帧、SPS 声明和校验互不影响。修改后下次启动 CarPlay 生效。"), rows)]
        }
    }

    fileprivate func niuChecksumPage() -> SettingsPageController {
        page(CWL("分片校验")) { [unowned self] in
            let format = NiuVideoSettings.load().format
            if format == .timestampOffset {
                return [SettingsSection(footer: CWL("时间戳＋字节偏移分片格式没有校验字段，因此固定无校验；只有倒计数格式可以选择 CRC16 或 00 00，时间戳＋倒计数固定 CRC16。"), [
                    .info(CWL("分片校验"), CWL("不适用（时间戳格式无校验字段）"))
                ])]
            }
            if format.usesFixedChecksum {
                return [SettingsSection(footer: CWL("时间戳＋倒计数按 2026 U3 参考固定写 CRC16，不能改成 00 00。需要旧写法时请切回倒计数格式。"), [
                    .info(CWL("分片校验"), CWL("CRC16（固定）"))
                ])]
            }
            let rows = NiuFragmentChecksum.allCases.map { checksum in
                var row = SettingsRow.action(checksum.title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.checksum = checksum
                    settings.save()
                    self.refreshNiuIdleStatus()
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().checksum == checksum }
                return row
            }
            return [SettingsSection(footer: CWL("仅对倒计数格式生效：CRC16 为默认，00 00 用于兼容旧写法。时间戳＋字节偏移固定无校验，时间戳＋倒计数固定 CRC16；与帧率、关键帧、SPS 声明互不影响。修改后下次启动 CarPlay 生效。"), rows)]
        }
    }

    fileprivate func niuSourceFrameRatePage() -> SettingsPageController {
        page(CWL("CarPlay 源帧率")) { [unowned self] in
            let rows = NiuSourceFrameRate.allCases.map { rate in
                var row = SettingsRow.action(rate.title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.sourceFrameRate = rate
                    settings.save()
                    self.refreshNiuIdleStatus()
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                if rate.isAutomatic {
                    row.subtitle = {
                        var settings = NiuVideoSettings.load()
                        settings.sourceFrameRate = .automatic
                        return CWL("选择自动后，下次启动将请求 {1} FPS", [String(settings.resolvedSourceFPS)])
                    }
                }
                row.checked = { NiuVideoSettings.load().sourceFrameRate == rate }
                return row
            }
            return [SettingsSection(footer: CWL("自动：启动 CarPlay 时按输出帧率解析，固定 10–30 FPS 请求 30 FPS，固定 40–60 FPS 或「动态（10–60 FPS）」请求 60 FPS；手动 30 / 60 FPS 优先。源只有 30 FPS 时，输出设 60 FPS 也不会产生更多新画面，主要靠码率提升清晰度；源 60 FPS 时每帧运动量减半，P 帧更小、仪表解码压力更低，但手机解码/编码负载更高。修改后需重新启动 CarPlay。"), rows)]
        }
    }

    /// Third level: screens CWL("跟随车机") has recorded. Tap to tick, swipe to delete.
    fileprivate func screensPage() -> SettingsPageController {
        page(CWL("车机屏幕")) { [unowned self] in
            let screens = CarScreenStore.screens()
            guard !screens.isEmpty else {
                return [SettingsSection(footer: CWL("启动 CarPlay 后，在车机浏览器打开接收页，屏幕会自动记录在这里。"), [])]
            }
            var rows: [SettingsRow] = screens.map { screen in
                var row = SettingsRow.action(screen.title) { CarScreenStore.setDefault(screen.key) }
                row.subtitle = { screen.subtitle }
                row.checked = { CarScreenStore.defaultKeyValue == screen.key }
                row.onDelete = { [unowned self] in
                    CarScreenStore.remove(screen.key)
                    if self.reportedScreen?.key == screen.key { self.reportedScreen = nil }
                }
                return row
            }
            var latest = SettingsRow.action(CWL("不勾选，使用最近一次")) { CarScreenStore.setDefault(nil) }
            latest.checked = { CarScreenStore.defaultKeyValue == nil }
            rows.append(latest)
            let iconRows = screens.map { screen in
                SettingsRow.page(screen.title, detail: {
                    ReceiverConfiguration.iconSizes.first { $0.widthMM == screen.iconWidthMM }?.title ?? CWL("跟随默认")
                }) { [unowned self] in
                    self.screenIconSizePage(key: screen.key, title: screen.title)
                }
            }
            return [
                SettingsSection(footer: CWL("启动时使用勾选的屏幕。左滑可删除。"), rows),
                SettingsSection(CWL("按屏幕设置图标大小"), iconRows)
            ]
        }
    }

    private func screenIconSizePage(key: String, title: String) -> SettingsPageController {
        page(title) {
            guard let screen = CarScreenStore.screens().first(where: { $0.key == key }) else { return [] }
            let choices: [(title: String, width: Int?)] =
                [(CWL("跟随默认"), nil)] + ReceiverConfiguration.iconSizes.map { ($0.title, Optional($0.widthMM)) }
            let rows = choices.map { choice in
                var row = SettingsRow.action(choice.title) { CarScreenStore.setIconWidth(choice.width, for: key) }
                row.checked = { screen.iconWidthMM == choice.width }
                return row
            }
            return [SettingsSection(footer: CWL("设置会在下次使用这块屏幕时应用。"), rows)]
        }
    }

    // MARK: 声音 / 车辆

    fileprivate func soundPage() -> SettingsPageController {
        page(CWL("声音")) { [unowned self] in
            guard outputMode == .browser else {
                let phone = SoundOutput.phone
                return [SettingsSection(footer: phone.explanation + " 停止 CarPlay 后普通音乐仍无声时，先在这里或控制中心选中耳机，并检查媒体音量。", [
                    .info(CWL("声音输出"), CWL("由 iPhone 输出")),
                    .info("当前声音路由", audioRouteDescription),
                    .control("选择耳机或扬声器", icon: ("headphones", .systemOrange), audioRoutePicker)
                ])]
            }
            let choices = SoundOutput.allCases.filter { output in
                switch output {
                case .carWithin: return receivesAudioFromAnotherDevice
                case .phone: return true
                case .browser: return videoOutputSwitch.isOn
                }
            }
            let rows = choices.map { output in
                let icons = ["speaker.wave.2.fill", "iphone", "wifi"]
                var row = SettingsRow.action(output.title, icon: (icons[output.rawValue], .systemOrange)) { [unowned self] in
                    guard !self.running else {
                        self.alert(CWL("请先停止 CarPlay"), CWL("停止后即可修改声音输出。"))
                        return
                    }
                    self.selectedSoundOutput = output
                    self.audioSettingChanged()
                }
                row.subtitle = { output.explanation }
                row.checked = { [unowned self] in self.soundOutput == output }
                return row
            }
            let footer = videoOutputSwitch.isOn
                ? CWL("更改在下次启动 CarPlay 时生效。使用 Wi-Fi 伴音时，通话和 Siri 留在 iPhone。")
                : CWL("打开局域网接收页后可使用 Wi-Fi 伴音。更改在下次启动 CarPlay 时生效。")
            return [SettingsSection(footer: footer, rows)]
        }
    }

    private func savedSwitch(_ key: String, defaultValue: Bool = false, changed: @escaping (Bool) -> Void) -> UISwitch {
        let control = UISwitch()
        control.isOn = UserDefaults.standard.object(forKey: key) as? Bool ?? defaultValue
        control.addAction(UIAction { [weak control] _ in
            guard let control else { return }
            UserDefaults.standard.set(control.isOn, forKey: key)
            changed(control.isOn)
        }, for: .valueChanged)
        return control
    }

    private func projectionActivitySettingsRow() -> [SettingsRow] {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if #available(iOS 16.2, *) {
            return [.page(CWL("灵动岛与实时活动"), icon: ("capsule.fill", .systemIndigo)) { [unowned self] in
                self.projectionActivitySettingsPage()
            }]
        }
        #endif
        return []
    }

    private func projectionActivitySettingsPage() -> SettingsPageController {
        page(CWL("灵动岛与实时活动")) { [unowned self] in
            let enabled = savedSwitch(projectionActivityEnabledKey, defaultValue: projectionActivityDefaultEnabled) { [weak self] active in
                guard let self else { return }
                if active { self.refreshProjectionActivity(force: true) }
                else { self.endProjectionActivity(clearPhase: false) }
            }
            let batteryOutput = savedSwitch(projectionBatteryOutputKey, defaultValue: projectsBatteryToActivity) { [weak self] _ in
                self?.refreshProjectionActivity(force: true)
            }
            let rows = projectionBatteryFields.map { field in
                SettingsRow.control(field.title, icon: ("battery.100", .systemGreen),
                    savedSwitch("projectionActivityBMS." + field.rawValue) { [weak self] _ in
                        self?.refreshProjectionActivity(force: true)
                    })
            }
            return [
                SettingsSection([
                    .control(CWL("显示实时活动"), icon: ("capsule.fill", .systemIndigo), enabled),
                    .control(CWL("在实时活动显示 BMS"), icon: ("battery.100", .systemGreen), batteryOutput)
                ]),
                SettingsSection(CWL("BMS 显示内容"), footer: CWL("未选项目时默认显示电量。开启 BMS 读取后，没有有效读数时会显示等待电池数据。"), rows)
            ]
        }
    }

    private func handlebarPreference(_ field: String) -> String {
        "handlebarBluetooth.\(outputMode.rawValue).\(field)"
    }

    private var hasLegacySingleTapMapping: Bool {
        let defaults = UserDefaults.standard
        if let raw = defaults.object(forKey: handlebarPreference("mapping")) as? Int {
            return raw == 1
        }
        return defaults.bool(forKey: handlebarPreference("singleTapActions"))
    }

    private var handlebarMapping: HandlebarBluetoothControl.Mapping {
        let defaults = UserDefaults.standard
        if let raw = defaults.object(forKey: handlebarPreference("mapping")) as? Int,
           let mapping = HandlebarBluetoothControl.Mapping(rawValue: raw) { return mapping }
        return hasLegacySingleTapMapping ? .custom : .navigation
    }

    private func customHandlebarActions() -> HandlebarBluetoothControl.Actions {
        let defaults = UserDefaults.standard
        var actions: HandlebarBluetoothControl.Actions = hasLegacySingleTapMapping ? .confirmBack : .navigation
        for gesture in HandlebarBluetoothControl.Gesture.allCases {
            if let raw = defaults.string(forKey: handlebarPreference("action." + gesture.rawValue)) {
                actions.values[gesture] = CarPlayControl(rawValue: raw)
            }
        }
        return actions
    }

    private var handlebarActions: HandlebarBluetoothControl.Actions {
        switch handlebarMapping {
        case .navigation: .navigation
        case .siriHome: .siriHome
        case .custom: customHandlebarActions()
        }
    }

    private func refreshHandlebarBluetooth() {
        guard running, modeControl.selectedSegmentIndex == 1, outputMode != .zeehoAE6 else {
            handlebarBluetooth.stop(); return
        }
        handlebarBluetooth.update(
            volume: UserDefaults.standard.bool(forKey: handlebarPreference("volume")),
            actions: handlebarActions,
            restoreVolume: UserDefaults.standard.object(forKey: handlebarPreference("restoreVolume")) as? Bool ?? true,
            host: view)
    }

    private func handlebarPage() -> SettingsPageController {
        page(CWL("车把按键（实验）")) { [unowned self] in
            if outputMode == .zeehoAE6 {
                return [SettingsSection(footer: CWL("当前档位使用极核仪表按键。上下键移动焦点，确认键选择，长按确认唤出 Siri。"), [])]
            }
            let volume = savedSwitch(handlebarPreference("volume")) { [weak self] _ in self?.refreshHandlebarBluetooth() }
            let wheel = savedSwitch(NiuWheelSettings.enabledKey(output: outputMode.rawValue)) { [weak self] _ in
                self?.reloadVisibleSettings()
            }
            let wheelInvert = savedSwitch(NiuWheelSettings.invertKey(output: outputMode.rawValue)) { [weak self] _ in
                self?.reloadVisibleSettings()
            }
            let restore = savedSwitch(handlebarPreference("restoreVolume"), defaultValue: true) { [weak self] _ in
                self?.refreshHandlebarBluetooth()
            }
            let choices = HandlebarBluetoothControl.Mapping.allCases
            let mappingKey = handlebarPreference("mapping")
            let mapping = ChoiceMenu(items: choices.map(\.title), wrapsTitle: true)
            mapping.selectedSegmentIndex = choices.firstIndex(of: handlebarMapping) ?? 0
            mapping.addAction(UIAction { [weak self, weak mapping] _ in
                guard let mapping, choices.indices.contains(mapping.selectedSegmentIndex) else { return }
                let defaults = UserDefaults.standard
                if let self, self.hasLegacySingleTapMapping {
                    for gesture in HandlebarBluetoothControl.Gesture.allCases {
                        let key = self.handlebarPreference("action." + gesture.rawValue)
                        if defaults.object(forKey: key) == nil {
                            let action = HandlebarBluetoothControl.Actions.confirmBack.values[gesture]
                            defaults.set(action?.rawValue ?? "", forKey: key)
                        }
                    }
                }
                defaults.set(choices[mapping.selectedSegmentIndex].rawValue, forKey: mappingKey)
                self?.refreshHandlebarBluetooth()
                self?.reloadVisibleSettings()
            }, for: .valueChanged)
            let slider = MPVolumeView()
            slider.showsRouteButton = false
            slider.heightAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
            var wheelRows: [SettingsRow] = []
            if outputMode == .niu {
                wheelRows = [
                    .control(CWL("旋钮控制（小牛魔术轮）"), icon: ("dial.high", .systemPurple), wheel),
                    .control(CWL("旋钮方向反转"), icon: ("arrow.left.arrow.right", .systemPurple), wheelInvert)
                ]
            }
            var sections = [SettingsSection(headUnitOutput.selectedTitle, footer: outputMode == .niu
                ? CWL("设置按档位保存。旋钮控制独立于音量键：默认关闭，只处理旋转（放大/缩小），忽略按下/长按；双击仍只由音量键处理。两种开关都关闭时不会读取音频路由或监听音量。")
                : CWL("设置按档位保存。经典模式单击上下移动，双击确认或返回。Siri＋主页模式下，单击音量＋唤出 Siri，单击音量－回主页。"), wheelRows + [
                .control(CWL("音量键控制"), icon: ("speaker.wave.2", .systemBlue), volume),
                .control(CWL("按键映射"), icon: ("checkmark.circle", .systemBlue), mapping),
                .control(CWL("音量自动拨回"), icon: ("arrow.uturn.backward.circle", .systemBlue), restore)
            ])]
            if handlebarMapping == .custom {
                let available: [CarPlayControl?] = [nil] + CarPlayControl.allCases.map(Optional.some)
                let actions = customHandlebarActions()
                let wheelEnabled = outputMode == .niu && UserDefaults.standard.bool(
                    forKey: NiuWheelSettings.enabledKey(output: outputMode.rawValue))
                let wheelInverted = UserDefaults.standard.bool(
                    forKey: NiuWheelSettings.invertKey(output: outputMode.rawValue))
                let rows = HandlebarBluetoothControl.Gesture.allCases.map { gesture in
                    let menu = ChoiceMenu(items: available.map { $0?.title ?? CWL("不映射") }, wrapsTitle: true)
                    menu.selectedSegmentIndex = available.firstIndex(of: actions.values[gesture]) ?? 0
                    let key = handlebarPreference("action." + gesture.rawValue)
                    menu.addAction(UIAction { [weak self, weak menu] _ in
                        guard let menu, available.indices.contains(menu.selectedSegmentIndex) else { return }
                        UserDefaults.standard.set(available[menu.selectedSegmentIndex]?.rawValue ?? "", forKey: key)
                        self?.refreshHandlebarBluetooth()
                    }, for: .valueChanged)
                    let title: String
                    switch gesture {
                    case .up:
                        title = wheelEnabled
                            ? NiuWheelSettings.upActionTitle(inverted: wheelInverted)
                            : gesture.title
                    case .down:
                        title = wheelEnabled
                            ? NiuWheelSettings.downActionTitle(inverted: wheelInverted)
                            : gesture.title
                    default: title = gesture.title
                    }
                    return SettingsRow.control(title, menu)
                }
                let footer = wheelEnabled
                    ? CWL("上/下键同时服务音量键与旋钮，只有一组动作；双击设为不映射时，对应的单击立即执行。")
                    : CWL("双击设为不映射时，对应的单击立即执行。")
                sections.append(SettingsSection(CWL("自定义按键"), footer: footer, rows))
            }
            sections.append(SettingsSection(CWL("系统音量"), footer: CWL("启用自动拨回时沿用当前音量。若已到 0% 或 100%，向内调约两档，按键后回到该音量。需要手动调音量时，先关闭自动拨回。"), [.view(slider)]))
            return sections
        }
    }

    fileprivate func vehiclePage() -> SettingsPageController {
        page(CWL("车辆名称与按钮")) { [unowned self] in
            var sections: [SettingsSection] = []
            if modeControl.selectedSegmentIndex != 2 {
                sections.append(SettingsSection(footer: CWL("车辆名称显示在 iPhone 的 CarPlay 车辆列表中。"), [
                    .field(CWL("车辆名称"), nameField, placeholder: "CarWithin")
                ]))
            }
            var button: [SettingsRow] = [.control(CWL("显示车辆按钮"), icon: ("car.side.fill", .systemTeal), carButtonSwitch)]
            if let data = customVehicleIcon ?? Self.carButtonIcon, let image = UIImage(data: data) {
                let thumbnail = UIImageView(image: image)
                thumbnail.layer.cornerRadius = 8
                thumbnail.clipsToBounds = true
                thumbnail.widthAnchor.constraint(equalToConstant: 36).isActive = true
                thumbnail.heightAnchor.constraint(equalToConstant: 36).isActive = true
                let preview = UILabel()
                preview.text = customVehicleIcon == nil ? CWL("当前图标 · 默认") : CWL("当前图标 · 自选图片")
                preview.font = .preferredFont(forTextStyle: .body)
                let row = UIStackView(arrangedSubviews: [thumbnail, preview])
                row.spacing = 12; row.alignment = .center
                button.append(.view(row))
            }
            if importingVehicleIcon {
                button.append(.info(CWL("正在读取照片…"), ""))
            } else if !running {
                button.append(.action(CWL("从照片选择图标"), icon: ("photo", .systemBlue)) { [unowned self] in
                    self.pickVehicleIcon()
                })
                if customVehicleIcon != nil {
                    button.append(.action(CWL("恢复默认图标")) { [unowned self] in
                        UserDefaults.standard.removeObject(forKey: Self.customVehicleIconKey)
                        self.reloadVisibleSettings()
                    })
                }
            }
            let footer = running ? CWL("停止 CarPlay 后可更换图标。") : CWL("图片会居中裁成正方形，下次启动 CarPlay 时生效。")
            sections.append(SettingsSection(CWL("CarPlay 车辆按钮"), footer: footer, button))
            return sections
        }
    }

    private func pickVehicleIcon() {
        guard !running, !importingVehicleIcon else { return }
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private static func vehicleIconPNG(at url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let size = CGSize(width: 120, height: 120)
        let image = UIImage(cgImage: thumbnail)
        let scale = max(size.width / image.size.width, size.height / image.size.height)
        let width = image.size.width * scale
        let height = image.size.height * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            image.draw(in: CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height))
        }
    }

    // MARK: Wi-Fi

    fileprivate func wifiPage() -> SettingsPageController { wifiForm(adding: false) }

    private func wifiForm(adding: Bool) -> SettingsPageController {
        let editable = !running && !waitingForNetwork
        let form = UUID()
        let previous = (ssidField.text, passwordField.text, channelField.text,
                        openNetworkSwitch.isOn, passwordLoadedForSSID, passwordStatus.text)
        let isAdding = adding && editable
        let suggestName = isAdding && outputMode == .niu && selectedNiuLinkMode == .instrumentWiFi
            && !UserDefaults.standard.bool(forKey: niuSSIDHiddenKey)
        if isAdding {
            ssidField.text = suggestName ? niuExampleSSID : ""
            passwordField.text = ""; channelField.text = "36"
            openNetworkSwitch.isOn = false; passwordLoadedForSSID = nil; passwordStatus.text = nil
        }
        ssidField.clearButtonMode = .whileEditing
        activeWiFiForm = form
        let title = isAdding ? CWL("添加 Wi-Fi") : editable ? CWL("编辑 Wi-Fi") : CWL("Wi-Fi 与网络")
        let controller = page(title) { [unowned self] in
            var current: [SettingsRow] = []
            if editable {
                current.append(.action(CWL("读取当前 Wi-Fi 名称"), icon: ("antenna.radiowaves.left.and.right", .systemBlue)) { [unowned self] in
                    guard !self.running else { return }
                    self.detectNetwork()
                })
                current.append(.action(CWL("打开系统设置"), icon: ("gear", .systemGray)) { [unowned self] in
                    guard !self.running else { return }
                    self.settingsNavigation?.view.endEditing(true)
                    self.view.endEditing(true)
                    self.openWiFiFormSettings(for: form)
                })
                current.append(.action(CWL("如何查看 Wi-Fi 密码"), icon: ("questionmark.circle", .systemGray)) { [unowned self] in
                    self.showWiFiPasswordHelp()
                })
            }
            var fields: [SettingsRow] = []
            if modeControl.selectedSegmentIndex == 0 {
                fields.append(.field(CWL("本机 IP 地址"), ipField))
            }
            fields += [
                .field(CWL("Wi-Fi 名称"), ssidField),
                .field(CWL("密码"), passwordField, placeholder: CWL("开放网络留空")),
                .control(CWL("开放网络（无密码）"), openNetworkSwitch),
                .field(CWL("兼容信道"), channelField, placeholder: "36")
            ]
            var sections: [SettingsSection] = []
            if !current.isEmpty { sections.append(SettingsSection(current)) }
            let footer = editingLockedFooter ?? (editable
                ? CWL("打开系统设置只会进入本 App 的设置页；WLAN 请在系统「设置」→「无线局域网」中手动连接。返回时若名称和密码仍为空，会自动读取当前 Wi-Fi 名称并复用本 App 已保存的密码；iOS 不向 App 提供系统 Wi-Fi 密码。返回自动保存，同名网络会更新原预设，兼容信道通常保持 36。")
                : CWL("返回自动保存。同名网络会更新原预设，兼容信道通常保持 36。"))
            let hint = suggestName ? CWL("请将 XXXXXX 换成仪表实际后缀，或清空后输入完整名称。") + "\n" : ""
            sections.append(SettingsSection(footer: hint + footer, fields))
            if editable, passwordStatus.text?.isEmpty == false { sections.append(SettingsSection([.note(passwordStatus)])) }
            return sections
        }
        controller.onLeave = { [weak self] in
            guard let self, self.activeWiFiForm == form else { return }
            self.activeWiFiForm = nil
            self.settingsReturnWiFiForm = nil
            self.awaitingNetworkPermission = false
            guard editable, !self.running, !self.waitingForNetwork else { return }
            if suggestName && (self.ssidField.text ?? "").isEmpty {
                UserDefaults.standard.set(true, forKey: self.niuSSIDHiddenKey)
            }
            let hasName = !(self.ssidField.text ?? "").isEmpty && self.ssidField.text != self.niuExampleSSID
            if hasName, self.saveCurrentWiFiPreset() {
                self.refreshNetworkSummary()
                if WiFiCredentials.isTemporary(for: self.ssidField.text ?? "") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        self?.alert(CWL("Wi-Fi 密码仅本次使用"), WiFiCredentials.temporaryNotice)
                    }
                }
                return
            }
            let reason = hasName ? self.passwordStatus.text : nil
            (self.ssidField.text, self.passwordField.text, self.channelField.text,
             self.openNetworkSwitch.isOn, self.passwordLoadedForSSID, self.passwordStatus.text) = previous
            self.refreshNetworkSummary()
            if let reason {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.alert(CWL("Wi-Fi 未保存"), reason)
                }
            }
        }
        return controller
    }

    /// Select, edit or remove a saved Wi-Fi preset.
    fileprivate func presetsPage() -> SettingsPageController {
        page(CWL("Wi-Fi 预设")) { [unowned self] in
            let presets = WiFiPresetStore.presets()
            let editable = !running && !waitingForNetwork
            guard !presets.isEmpty else {
                return [SettingsSection(footer: editable ? CWL("添加预设后，切换网络时可直接选用。") : editingLockedFooter, editable ? [
                    .page(CWL("添加 Wi-Fi"), icon: ("plus", .systemBlue)) { [unowned self] in self.wifiForm(adding: true) }
                ] : [])]
            }
            let rows = presets.map { preset in
                var row = SettingsRow.action(preset.ssid) { [unowned self] in if editable { self.applyWiFiPreset(preset) } }
                if preset.isOpen { row.subtitle = { CWL("开放网络") } }
                row.checked = { WiFiPresetStore.selected()?.ssid == preset.ssid }
                row.onDelete = { [unowned self] in
                    guard !self.running else { return }
                    do { try WiFiCredentials.forget(preset.ssid) }
                    catch { self.alert(CWL("删除失败"), CWL("无法删除保存的密码，请重试。")); return }
                    NiuWLANHistory.forget(ssid: preset.ssid)
                    WiFiPresetStore.remove(preset.ssid)
                    if self.ssidField.text == preset.ssid {
                        if let next = WiFiPresetStore.selected() { self.applyWiFiPreset(next) }
                        else {
                            self.ssidField.text = ""; self.passwordField.text = ""
                            self.passwordLoadedForSSID = nil; self.openNetworkSwitch.isOn = false
                            self.refreshNetworkSummary()
                        }
                    }
                }
                if !editable { row.onDelete = nil }
                return row
            }
            var sections = [SettingsSection(footer: editable ? CWL("轻点选用，左滑后确认删除。") : editingLockedFooter, rows)]
            if editable {
                sections.append(SettingsSection([.page(CWL("编辑当前预设"), icon: ("pencil", .systemBlue)) { [unowned self] in self.wifiPage() }]))
            }
            return sections
        }
    }

    // MARK: 输出方式

    private var outputSettingsTitle: String {
        switch outputMode {
        case .niu: return CWL("Wi-Fi 输出设置")
        case .niuBLE: return CWL("蓝牙输出设置")
        default: return CWL("输出设置")
        }
    }

    fileprivate func headUnitPage() -> SettingsPageController {
        page(outputSettingsTitle) { [unowned self] in
            var sections = headUnitConnectionSections()
            if outputMode != .niuBLE && supportsInstrumentAutoStart {
                sections.append(instrumentAutoStartSection(control: connectionAutoStartSwitch))
            }
            return sections
        }
    }

    /// Opens the shared NIU Bluetooth page without touching the saved output or presets, so the
    /// Bluetooth shortcuts in 当前输出 can never switch away from WiFi projection by accident.
    private func openNiuBluetooth(_ mode: NiuBluetoothViewController.PresentationMode) {
        if mode == .projectionExperiment {
            guard projectionBluetooth == nil else { return }
            let controller = makeNiuBluetoothController(mode)
            projectionBluetooth = controller
            addChild(controller)
            niuBLECard.addArrangedSubview(controller.view)
            controller.didMove(toParent: self)
            controller.startHomeScan()
            refreshNiuBLECard()
            return
        }
        removeBLEConnection()
        let controller = makeNiuBluetoothController(mode)
        if let navigation = settingsNavigation {
            navigation.pushViewController(controller, animated: true)
        } else {
            guard presentedViewController == nil else { return }
            controller.navigationItem.rightBarButtonItem = UIBarButtonItem(
                title: CWL("完成"),
                primaryAction: UIAction { [weak controller] _ in controller?.closeProjection() })
            let navigation = UINavigationController(rootViewController: controller)
            present(navigation, animated: true)
        }
    }

    /// 小牛魔术轮：与音量键共用同一组上下动作，按最新保存的映射即时读取。
    /// 旋转只发一个方向，不合成双击；没有映射时忽略。
    private func dispatchNiuWheel(_ direction: NiuWheelDirection) {
        guard running, outputMode == .niu, !waitingForNetwork else { return }
        let actions = handlebarActions
        let control: CarPlayControl?
        switch direction {
        case .next: control = actions.values[.up]
        case .previous: control = actions.values[.down]
        }
        guard let control else { return }
        log(CWL("小牛魔术轮 → ") + control.title)
        receiver.press(control)
    }

    // MARK: - 小牛独立投屏（手机整屏 / 独立地图 / 骑行仪表）

    private func configureIndependentPanel() {
        independentCoordinator.onPreview = { [weak self] image, status in
            self?.independentPanel.updatePreview(image, status: status)
        }
        independentPanel.onModeChange = { [weak self] mode in
            guard let self, !self.running, !self.waitingForNetwork else { return }
            NiuIndependentSettings.setSourceMode(mode)
            if mode.isIndependent {
                self.independentCoordinator.stop(reason: nil)
            }
            self.updateIndependentPanelState()
            self.reloadVisibleSettings()
        }
        independentPanel.onOpenDetails = { [weak self] in self?.openIndependentProjectionDetails() }
        independentPanel.onToggleOutput = { [weak self] in
            guard let self, !self.waitingForNetwork else { return }
            if self.independentCoordinator.isRunningIndependent {
                self.stop()
            } else if !self.running {
                self.startIndependentProjection(mode: NiuIndependentSettings.sourceMode())
            }
        }
    }

    private func updateIndependentPanelState(status: String? = nil) {
        guard isViewLoaded else { return }
        let mode = NiuIndependentSettings.sourceMode()
        let visible = modeControl.selectedSegmentIndex == 1 && (outputMode == .niu || outputMode == .niuBLE)
        independentPanel.isHidden = !visible
        guard visible else { return }
        let runningIndependent = independentCoordinator.isRunningIndependent
        independentPanel.setMode(mode)
        independentPanel.refresh(mode: mode, running: runningIndependent,
                                 status: status ?? (runningIndependent ? independentCoordinator.currentStatus : nil))
        if let controller = projectionBluetooth {
            bindNiuBLEProjectionFrameProvider(controller)
        }
        if !running {
            startButton.isEnabled = !waitingForNetwork
            if mode.isIndependent {
                startButton.isEnabled = !waitingForNetwork
                startButton.setTitle(outputMode == .niu ? CWL("启动小牛独立投屏") : CWL("启动小牛蓝牙独立投屏"), for: .normal)
                startButton.configuration?.image = UIImage(systemName: "play.fill")
                if status == nil {
                    statusLabel.text = identity == nil
                        ? CWL("独立来源无需 MFi 身份：") + mode.title + CWL("，点击开始即可。")
                        : CWL("独立来源已选择：") + mode.title
                }
                if mode == .phoneScreen, let problem = NiuIndependentSettings.phoneScreenSigningProblem() {
                    startButton.isEnabled = false
                    statusLabel.text = problem
                    independentPanel.refresh(mode: mode, running: false, status: problem)
                }
            } else {
                startButton.isEnabled = identity != nil
                startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
                startButton.configuration?.image = UIImage(systemName: "play.fill")
                if status == nil {
                    statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("准备就绪")
                }
            }
        }
    }

    private func openIndependentProjectionDetails() {
        guard modeControl.selectedSegmentIndex == 1, outputMode == .niu || outputMode == .niuBLE,
              presentedViewController == nil else { return }
        let mode = NiuIndependentSettings.sourceMode()
        guard mode.isIndependent else {
            statusLabel.text = CWL("当前为 CarPlay 默认来源；选择独立来源后再打开独立控制页。")
            return
        }
        let targetSize = independentTargetSize(for: outputMode)
        let controller = NiuIndependentProjectionViewController(coordinator: independentCoordinator, mode: mode, initialTargetSize: targetSize)
        controller.onModeChange = { [weak self] mode in
            guard let self, !self.running else { return }
            NiuIndependentSettings.setSourceMode(mode)
            self.independentPanel.setMode(mode)
            self.updateIndependentPanelState()
        }
        controller.onRequestStart = { [weak self] in
            guard let self, !self.running, !self.waitingForNetwork else { return }
            let selected = NiuIndependentSettings.sourceMode()
            guard selected.isIndependent else { return }
            self.startIndependentProjection(mode: selected)
        }
        controller.onRequestStop = { [weak self] in
            guard let self, self.independentCoordinator.isRunningIndependent else { return }
            self.stop()
        }
        let navigation = UINavigationController(rootViewController: controller)
        present(navigation, animated: true)
    }

    private func independentTargetSize(for mode: HeadUnitOutput) -> CGSize {
        if mode == .niuBLE {
            return CGSize(width: max(64, NiuPhotoField.width.read()),
                          height: max(64, NiuPhotoField.height.read()))
        }
        let resolution = NiuVideoSettings.load().resolution
        return CGSize(width: resolution.width, height: resolution.height)
    }

    private func startIndependentProjection(mode: NiuProjectionSourceMode) {
        guard !running, !waitingForNetwork, mode.isIndependent else { return }
        let output = outputMode
        guard output == .niu || output == .niuBLE, modeControl.selectedSegmentIndex == 1 else { return }
        view.endEditing(true)
        let targetSize = independentTargetSize(for: output)
        switch output {
        case .niu:
            let link = NiuWifiLinkSettings.load()
            let target = niuProvisioningTarget(for: link.mode) ??
                link.resolution(for: link.mode, transient: transientNiuAddress(for: link.mode))?.value ?? ""
            if let problem = NiuWifiLinkStartup.targetProblem(mode: link.mode, target: target) {
                let message = CWL("无法启动小牛独立投屏：") + problem
                statusLabel.text = message
                updateNiuStatus(message)
                updateIndependentPanelState(status: message)
                log(message)
                return
            }
            let local = localCarPlayAddress ?? ReceiverConfiguration.wifiIPv4Address() ??
                ReceiverConfiguration.localIPv4Addresses().first ?? ""
            var wifiConfiguration: NiuBroadcastWifiConfiguration?
            if mode == .phoneScreen {
                guard NiuBroadcastSharedStore.ensureSharedDefaults() != nil else {
                    let message = CWL("手机整屏需要主 App 与直播扩展共享 App Group 容器；当前签名未包含该授权或不可用。独立地图与骑行仪表不需要此授权，可直接使用。")
                    statusLabel.text = message
                    updateNiuStatus(message)
                    updateIndependentPanelState(status: message)
                    log(message)
                    return
                }
                guard NiuIndependentSettings.availableBroadcastExtensionIdentifier() != nil else {
                    let message = CWL("当前安装包未包含 ReplayKit 屏幕直播扩展（可能被侧载工具剥离）；手机整屏不可用。独立地图与骑行仪表不受影响。")
                    statusLabel.text = message
                    updateNiuStatus(message)
                    updateIndependentPanelState(status: message)
                    log(message)
                    return
                }
                let settings = NiuVideoSettings.load()
                let adapted = settings.adapted(for: link.mode)
                let keyframePolicy = NiuKeyframeSendPolicy.plan(model: settings.model,
                                                                format: adapted.format,
                                                                mergeEnabled: settings.mergeKeyframeParameterSets)
                wifiConfiguration = NiuBroadcastWifiConfiguration(
                    targetAddress: target, localAddress: local, linkModeRaw: link.mode.rawValue,
                    width: settings.resolution.width, height: settings.resolution.height,
                    bitrate: settings.bitrate,
                    frameRate: min(15, max(4, settings.effectiveFrameRate)),
                    useTimestampCountdown: adapted.format == .timestampCountdown,
                    strictStart: adapted.strictStart,
                    fragmentDelayMilliseconds: min(3, max(0, adapted.fragmentDelayMs)),
                    fragmentFormat: adapted.format.rawValue,
                    useChecksum: adapted.checksum == .crc16,
                    mergeKeyframeParameterSets: keyframePolicy.mergesParameterSets
                )
            }
            let token = UUID()
            localStartupID = token
            independentWifiSessionID = token
            let started = independentCoordinator.start(mode: mode, channel: .wifi, targetSize: targetSize,
                                                       wifiConfiguration: wifiConfiguration)
            guard started else {
                localStartupID = nil
                independentWifiSessionID = nil
                let message = independentCoordinator.currentStatus
                statusLabel.text = message
                updateNiuStatus(message)
                updateIndependentPanelState(status: message)
                return
            }
            if mode != .phoneScreen {
                independentCoordinator.onFrame = { [weak self] buffer in
                    guard let self, self.running, self.localStartupID == token,
                          self.independentCoordinator.isRunningIndependent else { return }
                    self.receiver.appendNiuIndependentFrame(buffer)
                }
            } else {
                // 手机整屏 Wi-Fi 由 ReplayKit 扩展独占 TCP 发送，主 App 只读取回环帧用于预览，避免双发送者。
                independentCoordinator.onFrame = nil
            }
            independentCoordinator.onStatus = { [weak self] message in
                guard let self, self.localStartupID == token, self.outputMode == .niu else { return }
                self.updateNiuStatus(message)
                self.statusLabel.text = message
                self.independentPanel.refresh(mode: mode, running: true, status: message)
            }
            independentCoordinator.onPreview = { [weak self] image, message in
                guard let self, self.localStartupID == token else { return }
                self.independentPanel.updatePreview(image, status: message)
            }
            running = true
            modeControl.isEnabled = false
            setEditing(false)
            UIApplication.shared.isIdleTimerDisabled = true
            displayedVideo = false
            startButton.setTitle(CWL("停止小牛独立投屏"), for: .normal)
            startButton.configuration?.image = UIImage(systemName: "stop.fill")
            startButton.isEnabled = true
            statusLabel.text = independentCoordinator.currentStatus
            updateNiuStatus(independentCoordinator.currentStatus)
            independentPanel.refresh(mode: mode, running: true, status: independentCoordinator.currentStatus)
            refreshNiuBLECard()
            log(CWL("小牛 Wi-Fi 独立投屏已启动：") + mode.title + " → \(target):\(NiuProtocol.port)")
            if mode == .phoneScreen, NiuVideoSettings.load().model == .fxPro2025 {
                let current = NiuVideoSettings.load()
                let policy = NiuKeyframeSendPolicy.plan(model: current.model,
                                                        format: current.adapted(for: link.mode).format,
                                                        mergeEnabled: current.mergeKeyframeParameterSets)
                log(policy.mergesParameterSets
                    ? "小牛投屏：FX Pro 关键帧合并发送（实验）已开启；屏幕共享扩展本次确保 SPS/PPS+IDR 且避免重复前置（写入不代表仪表已显示）"
                    : "小牛投屏：FX Pro 关键帧合并发送（实验）未开启；屏幕共享扩展保持原行为（写入不代表仪表已显示）")
            }
            if mode != .phoneScreen {
                receiver.startNiuIndependent(localAddress: local, targetAddress: target, linkMode: link.mode,
                    onState: { [weak self] message in
                        guard let self, self.running, self.localStartupID == token, self.outputMode == .niu else { return }
                        // 独立来源时 NiuOutput 的连接状态只作为传输状态，不覆盖更具体的画面来源错误。
                        if message.contains("TCP") || message.contains("投屏") || message.contains("仪表") {
                            self.updateNiuStatus(message)
                            if !self.independentCoordinator.currentStatus.contains("权限") {
                                self.statusLabel.text = message
                            }
                        }
                    },
                    onLog: { [weak self] message in
                        DispatchQueue.main.async {
                            guard let self, self.localStartupID == token else { return }
                            self.log(message)
                        }
                    },
                    onStatus: { [weak self] status in
                        guard let self, self.running, self.localStartupID == token, self.outputMode == .niu else { return }
                        self.applyNiuRuntimeStatus(status)
                    },
                    requestKeyframe: {})
            } else {
                log(CWL("手机整屏：请点击独立投屏页中的系统屏幕直播按钮并选择 CarWithin 屏幕直播开始；扩展将独占 Wi-Fi 发送。"))
            }
        case .niuBLE:
            let token = UUID()
            localStartupID = token
            let started = independentCoordinator.start(mode: mode, channel: .ble, targetSize: targetSize,
                                                       wifiConfiguration: nil)
            guard started else {
                localStartupID = nil
                let message = independentCoordinator.currentStatus
                statusLabel.text = message
                updateIndependentPanelState(status: message)
                return
            }
            independentCoordinator.onFrame = nil
            independentCoordinator.onStatus = { [weak self] message in
                guard let self, self.localStartupID == token else { return }
                self.statusLabel.text = message
                self.independentPanel.refresh(mode: mode, running: true, status: message)
                self.refreshNiuBLECard()
            }
            independentCoordinator.onPreview = { [weak self] image, message in
                guard let self, self.localStartupID == token else { return }
                self.independentPanel.updatePreview(image, status: message)
            }
            running = true
            modeControl.isEnabled = false
            setEditing(false)
            UIApplication.shared.isIdleTimerDisabled = true
            displayedVideo = false
            startButton.setTitle(CWL("停止小牛蓝牙独立投屏"), for: .normal)
            startButton.configuration?.image = UIImage(systemName: "stop.fill")
            startButton.isEnabled = true
            statusLabel.text = independentCoordinator.currentStatus
            independentPanel.refresh(mode: mode, running: true, status: independentCoordinator.currentStatus)
            refreshNiuBLECard()
            log(CWL("小牛蓝牙独立投屏已启动：") + mode.title + CWL("（无需 CarPlay，车辆授权仍由蓝牙页执行）"))
            if NiuBLEPreset.selected != nil, presentedViewController == nil,
               UIApplication.shared.applicationState == .active {
                openNiuBluetooth(.projectionExperiment)
            } else {
                log(CWL("蓝牙投屏：请在首页打开“连接仪表”，连接并授权后连续发送当前来源画面"))
            }
        default:
            break
        }
    }

    private func makeNiuBluetoothController(_ mode: NiuBluetoothViewController.PresentationMode) -> NiuBluetoothViewController {
        if mode == .diagnostics, outputMode == .niu, let owner = networkBluetooth,
           owner.ownsNetworkSession, owner.parent == nil {
            return owner
        }
        let controller = NiuBluetoothViewController()
        controller.presentationMode = mode
        controller.currentLinkModeProvider = { [weak self] in
            guard let self, self.outputMode == .niu else { return nil }
            return self.selectedNiuLinkMode
        }
        if (mode == .diagnostics || mode == .networkProvisioning) && outputMode == .niu {
            let sendBlock: (NiuBluetoothViewController) -> NiuProvisioningSendBlock? = { [weak self, weak controller] owner in
                guard let self, let controller, self.networkBluetooth === controller else { return .sessionChanged }
                if owner.presentationMode == .networkProvisioning {
                    guard let gate = owner.provisioningGate, gate.canSubmit else { return .cancelled }
                }
                guard let attempt = self.niuSetup, !attempt.acknowledged else { return .notConfirmed }
                guard attempt.mode == .phoneHotspot || attempt.mode == .joinedNetwork || attempt.mode == .instrumentWiFi else {
                    return .capabilityUnsupported
                }
                let gate = owner.presentationMode == .networkProvisioning ? owner.provisioningGate : nil
                return self.niuProvisioningSendBlock(mode: attempt.mode,
                                                     expectedGeneration: attempt.generation,
                                                     gate: gate)
            }
            controller.allowNetworkSubmission = { [weak self, weak controller] in
                guard let self, let controller, self.networkBluetooth === controller else { return false }
                guard UIApplication.shared.applicationState == .active else { return false }
                guard self.outputMode == .niu && !self.running && !self.waitingForNetwork &&
                    self.settingsNavigation != nil, let attempt = self.niuSetup, !attempt.acknowledged,
                    self.selectedNiuLinkMode == attempt.mode else { return false }
                return sendBlock(controller) == nil
            }
            controller.networkSubmissionBlockReason = { [weak controller] in
                guard let controller else { return NiuProvisioningSendBlock.notConfirmed.message }
                return sendBlock(controller)?.message
            }
            controller.onNetworkSubmissionBlocked = { [weak self] message in
                self?.niuSetupNote(message)
            }
            controller.retainNetworkOwner = { [weak self] owner in
                guard let self else { owner.releaseNetworkSession(); return }
                if self.networkBluetooth !== owner {
                    self.networkBluetooth?.releaseNetworkSession()
                    self.networkBluetooth = owner
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self, weak owner] in
                    guard let self, let owner, self.networkBluetooth === owner, owner.parent == nil,
                          !self.running, !self.waitingForNetwork else { return }
                    self.networkBluetooth = nil
                    owner.releaseNetworkSession()
                }
            }
        }
        controller.onPresetChange = { [weak self] in self?.refreshNiuBLECard() }
        if mode == .projectionExperiment {
            controller.onProjectionChange = { [weak self] in self?.refreshNiuBLECard() }
            controller.onConfirmedJPEG = { [weak self] jpeg in self?.showBLEOutput(jpeg) }
        }
        controller.windPhotoEnabled = outputMode == .niuBLE
        controller.applyRecommendation = { [weak self] in self?.applyNiuRecommendation($0) == true }
        controller.onWheelDirection = { [weak self] direction in
            self?.dispatchNiuWheel(direction)
        }
        bindNiuBLEProjectionFrameProvider(controller)
        return controller
    }

    /// 蓝牙实验页可能先于来源选择/独立投屏启动而挂载；每次来源变化都重新绑定，避免缓存旧 provider。
    private func bindNiuBLEProjectionFrameProvider(_ controller: NiuBluetoothViewController) {
        let independent = outputMode == .niuBLE && NiuIndependentSettings.sourceMode().isIndependent
        controller.usesIndependentProjectionSource = independent
        if independent {
            controller.currentProjectionFrameProvider = { [weak self] in
                guard let self, NiuIndependentSettings.sourceMode().isIndependent,
                      self.independentCoordinator.channel == .ble else { return nil }
                return self.independentCoordinator.freshFrameForBLE()
            }
            controller.currentProjectionAvailabilityNote = CWL("独立来源未运行或暂无新帧：请在首页开始独立投屏并等待预览出现。")
        } else if #available(iOS 17.4, macCatalyst 17.4, *) {
            controller.currentProjectionFrameProvider = { [weak self] in
                guard let self, self.running, self.displayedVideo else { return nil }
                return self.videoSurface.pictureInPictureLayer.sampleBufferRenderer.displayedPixelBuffer()
            }
            controller.currentProjectionAvailabilityNote = nil
        } else {
            controller.currentProjectionFrameProvider = nil
            controller.currentProjectionAvailabilityNote = CWL("当前系统低于 iOS 17.4，无法读取投屏画面；可用“动态样图”测试本地链路。")
        }
        controller.reloadProjectionSourceBinding()
    }

    private func reloadVehiclePresets() {
        let selected = importedVehicle?.id
        do {
            vehiclePresets = try vehiclePresetStore.load()
        } catch {
            log("车型预设读取失败：\(error.localizedDescription)")
        }
        let builtInCount = HeadUnitOutput.menuOrder.count
        headUnitOutput.replaceItems(HeadUnitOutput.menuOrder.map(\.title) + vehiclePresets.map(\.preset.displayName))
        var groups: [ChoiceMenu.Group] = []
        var packageIndexes: [String: Int] = [:]
        for (index, entry) in vehiclePresets.enumerated() {
            let menuIndex = builtInCount + index
            if let title = entry.groupName {
                let groupKey = (entry.source?.lowercased() ?? "") + "#" + entry.assetID
                if let groupIndex = packageIndexes[groupKey] {
                    let group = groups[groupIndex]
                    groups[groupIndex] = .init(title: group.title, indices: group.indices + [menuIndex])
                } else {
                    packageIndexes[groupKey] = groups.count
                    groups.append(.init(title: title, indices: [menuIndex]))
                }
            } else {
                groups.append(.init(title: "", indices: [menuIndex]))
            }
        }
        headUnitOutput.leadingGroups = groups
        if let selected {
            headUnitOutput.selectedSegmentIndex = vehiclePresets.firstIndex(where: { $0.id == selected })
                .map { HeadUnitOutput.menuOrder.count + $0 } ?? HeadUnitOutput.browser.menuIndex
        }
    }

    private func vehiclePresetsPage() -> SettingsPageController {
        page(CWL("车型预设")) { [unowned self] in
            guard !running, !waitingForNetwork else { return [SettingsSection(footer: editingLockedFooter, [])] }
            var actions: [SettingsRow] = [
                .control(CWL("自动更新车型预设"), automaticVehiclePresetUpdate),
                .action(CWL("从文件导入"), icon: ("folder", .systemBlue)) { [weak self] in
                    guard let self else { return }
                    let type = UTType(exportedAs: "com.luojuly.carwithin.vehicle-preset", conformingTo: .json)
                    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [type], asCopy: true)
                    picker.delegate = self
                    self.vehiclePresetPicker = picker
                    (self.settingsNavigation?.topViewController ?? self).present(picker, animated: true)
                },
                .action(CWL("输入 GitHub 链接"), icon: ("link", .systemBlue)) { [weak self] in
                    self?.promptForVehiclePresetLink()
                }
            ]
            #if !targetEnvironment(macCatalyst)
            if DataScannerViewController.isSupported {
                actions.append(.action(CWL("扫描预设二维码"), icon: ("qrcode.viewfinder", .systemBlue)) { [weak self] in
                    self?.scanVehiclePresetLink()
                })
            }
            #endif
            let rows: [SettingsRow] = vehiclePresets.map { entry in
                var row = SettingsRow.action(entry.preset.displayName) { [weak self] in
                    self?.manageVehiclePreset(entry)
                }
                row.subtitle = {
                    [entry.groupName, "v\(entry.preset.revision)", entry.source ?? CWL("本地文件")]
                        .compactMap { $0 }.joined(separator: " · ")
                }
                row.onDelete = { [weak self] in self?.deleteVehiclePreset(entry.id) }
                return row
            }
            var sections = [SettingsSection(actions)]
            sections.append(contentsOf: niuPresetSections())
            sections.append(SettingsSection(CWL("已导入车型"), rows))
            return sections
        }
    }

    private func manageVehiclePreset(_ entry: VehiclePresetStore.Entry) {
        let prompt = UIAlertController(title: entry.preset.displayName,
                                       message: entry.source ?? CWL("本地文件"), preferredStyle: .alert)
        if let source = entry.source {
            prompt.addAction(UIAlertAction(title: CWL("检查预设更新"), style: .default) { [weak self] _ in
                self?.downloadVehiclePreset(source, updating: entry)
            })
        }
        prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        (settingsNavigation?.topViewController ?? self).present(prompt, animated: true)
    }

    private func deleteVehiclePreset(_ id: String) {
        guard !running, !waitingForNetwork else { return }
        do {
            try vehiclePresetStore.remove(id)
            reloadVehiclePresets()
            headUnitOutputChanged()
        } catch { alert(CWL("删除失败"), error.localizedDescription) }
    }

    private func importVehiclePresetFile(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            guard url.pathExtension.lowercased() == "cwprofile" else { throw VehiclePreset.Failure.invalid }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: VehiclePreset.maximumBytes + 1) ?? Data()
            confirmVehiclePreset(try VehiclePresetPackage.decode(data), source: nil)
        } catch { alert(CWL("无法导入"), error.localizedDescription) }
    }

    private func promptForVehiclePresetLink() {
        let prompt = UIAlertController(title: CWL("输入 GitHub 链接"), message: nil, preferredStyle: .alert)
        prompt.addTextField { $0.placeholder = "github.com/owner/repo"; $0.keyboardType = .URL; $0.autocapitalizationType = .none }
        prompt.addAction(UIAlertAction(title: CWL("继续"), style: .default) { [weak self, weak prompt] _ in
            if let link = prompt?.textFields?.first?.text { self?.downloadVehiclePreset(link) }
        })
        prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        (settingsNavigation?.topViewController ?? self).present(prompt, animated: true)
    }

    #if !targetEnvironment(macCatalyst)
    private func scanVehiclePresetLink() {
        Task { @MainActor [weak self] in
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard let self, !self.running, !self.waitingForNetwork else { return }
            guard granted, DataScannerViewController.isAvailable else {
                self.alert(CWL("相机不可用"), CWL("可以直接输入 GitHub 链接。"))
                return
            }
            let scanner = InstrumentQRScannerViewController(onLink: { [weak self] in
                self?.downloadVehiclePreset($0)
            }, onUnavailable: { [weak self] in
                self?.alert(CWL("相机不可用"), CWL("可以直接输入 GitHub 链接。"))
            })
            (self.settingsNavigation?.topViewController ?? self).present(UINavigationController(rootViewController: scanner), animated: true)
        }
    }
    #endif

    private func downloadVehiclePreset(_ link: String, updating entry: VehiclePresetStore.Entry? = nil) {
        Task { @MainActor [weak self] in
            do {
                let candidates = try await VehiclePresetDownload.candidates(link, matching: entry?.assetID)
                guard let self, !self.running, !self.waitingForNetwork else { return }
                guard let first = candidates.first else {
                    self.alert(CWL("无法下载预设"), CWL("该仓库的正式发布中没有可用的车型预设。"))
                    return
                }
                if candidates.count == 1 {
                    self.downloadVehiclePreset(first, updating: entry)
                } else {
                    let picker = UIAlertController(title: CWL("选择车型预设"), message: nil, preferredStyle: .alert)
                    for candidate in candidates {
                        picker.addAction(UIAlertAction(title: candidate.asset.name, style: .default) { [weak self] _ in
                            self?.downloadVehiclePreset(candidate)
                        })
                    }
                    picker.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
                    (self.settingsNavigation?.topViewController ?? self).present(picker, animated: true)
                }
            } catch { self?.alert(CWL("无法下载预设"), error.localizedDescription) }
        }
    }

    private func downloadVehiclePreset(_ candidate: VehiclePresetDownload.Candidate, updating entry: VehiclePresetStore.Entry? = nil) {
        Task { @MainActor [weak self] in
            do {
                let package = try await VehiclePresetDownload.download(candidate)
                guard let self, !self.running, !self.waitingForNetwork else { return }
                if let entry {
                    guard let next = package.profiles.first(where: { $0.id == entry.id }) else {
                        throw VehiclePreset.Failure.incompatible
                    }
                    if next.revision <= entry.preset.revision {
                        self.alert(CWL("车型预设"), CWL("当前预设已是最新版本。"))
                        return
                    }
                }
                self.confirmVehiclePreset(package, source: candidate.source, updating: entry.map { [$0.id] })
            } catch { self?.alert(CWL("无法下载预设"), error.localizedDescription) }
        }
    }

    private func confirmVehiclePreset(_ package: VehiclePresetPackage, source: String?, updating ids: Set<String>? = nil) {
        guard !running, !waitingForNetwork else { return }
        let profiles = package.profiles.filter { ids?.contains($0.id) ?? true }
        let sources = Set(profiles.compactMap { source ?? $0.updateRepository })
        let lines = profiles.map { preset in
            let controlProtocol = preset.protocolRules?.udpControl == true ? "UDP" : "TCP"
            let address = [preset.address, preset.controlPort.map { "\(controlProtocol) \($0)" }, preset.videoPort.map { "UDP \($0)" }]
                .compactMap { $0 }.joined(separator: " · ")
            return "\(preset.displayName) · v\(preset.revision)\n\(preset.engine.rawValue) · \(address)"
        }
        let details = lines + (sources.isEmpty ? [CWL("本地文件")] : sources.sorted())
        let prompt = UIAlertController(title: package.title, message: details.joined(separator: "\n"), preferredStyle: .alert)
        prompt.addAction(UIAlertAction(title: ids == nil ? CWL("导入") : CWL("更新"), style: .default) { [weak self] _ in
            guard let self, !self.running, !self.waitingForNetwork else { return }
            do {
                try self.vehiclePresetStore.install(package, source: source, updating: ids)
                self.reloadVehiclePresets()
                self.headUnitOutputChanged()
            } catch { self.alert(CWL("无法导入"), error.localizedDescription) }
        })
        prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        (settingsNavigation?.topViewController ?? self).present(prompt, animated: true)
    }

    @objc private func vehiclePresetUpdateSwitchChanged() {
        UserDefaults.standard.set(automaticVehiclePresetUpdate.isOn, forKey: Self.vehiclePresetAutoUpdateKey)
        if automaticVehiclePresetUpdate.isOn {
            checkForVehiclePresetUpdates()
        } else {
            vehiclePresetUpdateTask?.cancel()
        }
    }

    private func checkForVehiclePresetUpdates() {
        guard automaticVehiclePresetUpdate.isOn, !running, !waitingForNetwork,
              UIApplication.shared.applicationState == .active, vehiclePresetUpdateTask == nil else { return }
        let defaults = UserDefaults.standard
        let dates = defaults.dictionary(forKey: Self.vehiclePresetCheckDatesKey) as? [String: Date] ?? [:]
        let entries = vehiclePresets.filter { $0.source != nil }
        guard !entries.isEmpty else { return }
        vehiclePresetUpdateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.vehiclePresetUpdateTask = nil }
            var checked = dates
            var changed = false
            for entry in entries {
                guard !Task.isCancelled, self.automaticVehiclePresetUpdate.isOn,
                      !self.running, !self.waitingForNetwork,
                      UIApplication.shared.applicationState == .active else { break }
                guard let source = entry.source else { continue }
                let key = source.lowercased() + "#" + entry.assetID
                guard checked[key].map({ Date().timeIntervalSince($0) >= 86_400 }) ?? true else { continue }
                do {
                    let candidates = try await VehiclePresetDownload.candidates(source, matching: entry.assetID)
                    if let candidate = candidates.first {
                        let package = try await VehiclePresetDownload.download(candidate)
                        guard !Task.isCancelled, self.automaticVehiclePresetUpdate.isOn,
                              !self.running, !self.waitingForNetwork,
                              UIApplication.shared.applicationState == .active else { break }
                        let ids = Set(self.vehiclePresets.filter {
                            $0.assetID == entry.assetID && $0.source?.lowercased() == source.lowercased()
                        }.map(\.id))
                        changed = try self.vehiclePresetStore.install(package, source: candidate.source, updating: ids, automatically: true) || changed
                    }
                    checked[key] = Date()
                } catch {
                    if !Task.isCancelled {
                        checked[key] = Date().addingTimeInterval(-82_800)
                        self.log("车型预设自动更新失败：\(error.localizedDescription)")
                    }
                }
            }
            defaults.set(checked, forKey: Self.vehiclePresetCheckDatesKey)
            if changed {
                self.reloadVehiclePresets()
                if !self.running && !self.waitingForNetwork { self.headUnitOutputChanged() }
            }
        }
    }

    private func headUnitConnectionSections() -> [SettingsSection] {
        if let importedVehicle {
            return [SettingsSection(importedVehicle.displayName, [
                .info(CWL("仪表 IP 地址"), importedVehicle.address),
                .note(importedVehicle.engine.usesDeclaredProtocol ? tailingStatus : ninebotStatus)
            ])]
        }
        switch outputMode {
        case .declaredProtocol: return []
        case .browser: return browserOutputSections()
        case .carLife: return carLifeOutputSections()
        case .carLinkDirect: return carLinkDirectSections()
        case .airPlay: return airPlayOutputSections()
        case .tailing: return tailingOutputSections()
        case .niuBLE:
            let fields = NiuPhotoField.allCases
            let model = NiuPhotoModel.current
            let rows = fields.map { field in
                SettingsRow.action(CWL(field.spec.title), icon: (field.spec.icon, .systemBlue), detail: {
                    field == .limit ? NiuPhotoField.sizeLabel(field.read()) : "\(field.read()) \(field.spec.unit)"
                }) { [weak self] in self?.editPhotoField(field) }
            }
            return [
                SettingsSection(outputMode.title, headerImage: "niu_nxt_hyper",
                    footer: (model == .play ? CWL("参数待实车验证。") : CWL("普通版，非 Pro 版。")) + CWL("连接并授权仪表后可测试单张图片，无需启动 CarPlay。仅限停车测试。"), [
                    .action(CWL("车型预设"), icon: ("scooter", .systemBlue), detail: { model.title }) { [weak self] in
                        self?.choosePhotoModel()
                    },
                    .action(CWL("按片数调整间隔"), icon: ("speedometer", .systemGreen), detail: {
                        NiuPhotoField.adaptive ? CWL("开") : CWL("关")
                    }) { [weak self] in
                        NiuPhotoField.adaptive.toggle()
                        self?.reloadVisibleSettings()
                    },
                    .action(CWL("自适应传输"), icon: ("speedometer", .systemGreen), detail: {
                        NiuPhotoField.adaptiveTransfer ? CWL("开") : CWL("关")
                    }) { [weak self] in
                        NiuPhotoField.adaptiveTransfer.toggle()
                        self?.reloadVisibleSettings()
                    },
                    .action(CWL("有限自动重连"), icon: ("arrow.clockwise", .systemGreen), detail: {
                        NiuPhotoField.autoReconnect ? CWL("开") : CWL("关")
                    }) { [weak self] in
                        NiuPhotoField.autoReconnect.toggle()
                        self?.reloadVisibleSettings()
                    },
                    .info(CWL("发送规格"), "JPEG · Sum16 · ACK", icon: ("photo", .systemTeal)),
                    .action(CWL("跳过相同画面"), icon: ("forward.end", .systemGreen), detail: {
                        NiuPhotoField.skipSame ? CWL("开") : CWL("关")
                    }) { [weak self] in
                        NiuPhotoField.skipSame.toggle()
                        self?.reloadVisibleSettings()
                    }
                ]),
                SettingsSection(CWL("图片与发送参数"),
                    footer: CWL("JPEG 质量越低压缩越强，单图最多 9 KiB。超限自动降质。分片受 MTU 限制。按片数调节时，7–8 片增加 100 ms，超过 8 片增加 200 ms。自适应传输按确认耗时与补发动态调整后续质量和间隔，连续健康后逐步恢复；首图、单图和强制刷新保持原质量，不低于最短间隔。有限自动重连仅在连续投屏意外断连时重连原绑定仪表并重新授权，不自动续开屏幕录制；无可靠路径请手动重试。收到完整回执后才发送下一张。"), rows + [
                    .action(CWL("恢复当前车型默认值"), icon: ("arrow.counterclockwise", .systemBlue)) { [weak self] in
                        NiuPhotoField.reset()
                        self?.reloadVisibleSettings()
                    }
                ] + niuBleSnapshotRows(model: model)),
                SettingsSection(footer: CWL("使用 NXT Hyper 侧面图和当前首图参数，确认后仅发送一次。"), [
                    .action(CWL("测试发送一张图片"), icon: ("photo", .systemBlue)) { [weak self] in
                        self?.openNiuBluetooth(.singleImageTest)
                    }
                ])
            ]
        case .niu:
            let niuSettings = NiuVideoSettings.load()
            let niuLink = NiuWifiLinkSettings.load()
            let niuEffective = niuSettings.adapted(for: niuLink.mode)
            let niuSessionNote = niuSettings.usesNXDirectP2PProfile(for: niuLink.mode)
                ? CWL("（NX 直连临时覆盖：时间戳＋倒计数＋CRC16、严格启动、关闭主动心跳；不改保存设置）")
                : ""
            var sections = [
                SettingsSection(outputMode.title, headerImage: "niu_nxt_hyper", footer: CWL("先选择保存的连接方式，再填写该方式自己的仪表 IPv4。默认仍是原有「仪表 Wi-Fi」，已保存的仪表地址不会被其他方式覆盖。手机热点和已配置网络需先让仪表入网。IP 留空时尝试自动发现，手填优先。iOS 不创建 P2P 群组，仪表已开放兼容网络时可绑定预设请求加入，仪表地址可留空（默认 192.168.1.1）。仅仪表 Wi-Fi 留空时使用网关。此输出只推送画面、不转发触控，请在 iPhone 上操作。全新安装默认小牛 NXT Hyper 2024 5 寸的 800×260；尺寸只是建议值，可改。修改尺寸 / 帧率 / 画质 / 源帧率 / 关键帧 / SPS 等级 / 分片格式 / 校验 / 互通开关后需重新启动 CarPlay 生效。"), [
                    .control(CWL("连接方式"), icon: ("wifi.router", .systemGreen), niuLinkModeControl),
                    .note(niuLinkGuidanceLabel, icon: ("info.circle", .systemGray)),
                    .action(CWL("启动时加入 Wi-Fi"), icon: ("wifi.circle", .systemGreen), detail: { [unowned self] in
                        let mode = self.selectedNiuLinkMode
                        return mode == .phoneHotspot ? CWL("手机提供热点") : self.niuScopedJoinName(for: mode) ?? CWL("仅使用当前网络")
                    }) { [unowned self] in self.chooseNiuNetwork() },
                    .action(CWL("本车已配置网络历史"), icon: ("clock.arrow.circlepath", .systemGray), detail: { [unowned self] in
                        let entries = self.niuWLANHistoryEntries(for: .joinedNetwork)
                        return entries.isEmpty ? CWL("无记录 · 仅本机") : CWL("{1} 条 · 仅本机", [String(entries.count)])
                    }) { [unowned self] in self.manageNiuWLANHistory() },
                    .field(CWL("仪表 IP 地址"), niuAddressField, placeholder: selectedNiuLinkMode == .instrumentWiFi
                        ? CWL("留空使用网关")
                        : (selectedNiuLinkMode == .wifiDirectP2P ? CWL("留空使用 192.168.1.1")
                            : CWL("留空自动发现")), icon: ("network", .systemBlue)),
                    .action(CWL("车辆 Wi-Fi 配网"), icon: ("wifi.router", .systemTeal), detail: { [unowned self] in
                        self.selectedNiuLinkMode == .instrumentWiFi ? CWL("预填/扫码，确认后自动连接授权") : CWL("可预填，确认后自动连接所选蓝牙并授权")
                    }) { [unowned self] in
                        self.configureNiuNetwork()
                    },
                    .action(CWL("查找仪表 IP"), icon: ("magnifyingglass", .systemBlue), detail: { [unowned self] in
                        if self.dashboardSearch != nil { return CWL("正在查找…") }
                        return self.transientNiuAddress(for: self.selectedNiuLinkMode) ?? CWL("手机热点和已配置网络 · 仅本次")
                    }) { [unowned self] in self.discoverNiuDashboard(start: false) },
                    .action(CWL("查看本机可用地址"), icon: ("network.badge.shield.half.filled", .systemTeal)) { [unowned self] in
                        self.showNiuLocalInterfaces()
                    },
                    .page(CWL("旋钮与车把按键（实验）"), icon: ("gamecontroller", .systemPurple), detail: { [unowned self] in
                        let wheel = NiuWheelSettings.load(output: self.outputMode.rawValue)
                        guard wheel.enabled else { return CWL("旋钮关") }
                        return wheel.invert ? CWL("旋钮开 · 反转") : CWL("旋钮开")
                    }) { [unowned self] in
                        self.handlebarPage()
                    },
                    .info(CWL("当前预设"), Self.niuPresetSummary(niuSettings), icon: ("slider.horizontal.3", .systemIndigo)),
                    .page(CWL("车型预设"), icon: ("shippingbox", .systemBlue), detail: { Self.niuPresetSummary(NiuVideoSettings.load()) }) { [unowned self] in self.niuModelPresetsPage() },
                    .info(CWL("发送规格"), "\(niuSendSummary(niuEffective)) · H.264 · \(niuEffective.frameRate.summary) · \(niuEffective.bitrate / 1000) kbps · 源 \(niuEffective.sourceFrameRateSummary) · \(niuEffective.format.title)", icon: ("paperplane.fill", .systemGreen)),
                    .info(CWL("独立设置"), "分片 \(niuEffective.format.title) · 关键帧 \(niuEffective.keyframeInterval.title) · SPS \(niuEffective.spsLevel.title) · \(niuEffective.format.checksumSummary(niuEffective.checksum))\(niuSessionNote)", icon: ("gearshape.fill", .systemGray)),
                    .info(CWL("仪表互通"), Self.niuTransportSummary(niuEffective), icon: ("antenna.radiowaves.left.and.right", .systemOrange)),
                    .page(CWL("帧率"), icon: ("speedometer", .systemGreen), detail: { NiuVideoSettings.load().frameRate.summary }) { [unowned self] in self.niuFrameRatePage() },
                    .page(CWL("仪表与分辨率"), icon: ("display", .systemTeal), detail: { NiuVideoSettings.load().resolution.title }) { [unowned self] in self.niuResolutionPage() },
                    .page(CWL("画质"), icon: ("photo.fill", .systemPurple), detail: { NiuVideoSettings.load().quality.title }) { [unowned self] in self.niuQualityPage() },
                    .page(CWL("码率"), icon: ("chart.bar.fill", .systemOrange), detail: { NiuVideoSettings.load().bitrateLimit.title }) { [unowned self] in self.niuBitratePage() },
                    .page(CWL("关键帧间隔"), icon: ("timer", .systemBlue), detail: { NiuVideoSettings.load().keyframeInterval.title }) { [unowned self] in self.niuKeyframePage() },
                    .page(CWL("H.264 等级（SPS 声明）"), icon: ("checkmark.shield.fill", .systemIndigo), detail: { NiuVideoSettings.load().spsLevel.title }) { [unowned self] in self.niuSPSLevelPage() },
                    .page(CWL("分片格式"), icon: ("film.fill", .systemPurple), detail: { NiuVideoSettings.load().format.title }) { [unowned self] in self.niuFragmentFormatPage() },
                    .page(CWL("分片校验"), icon: ("checkmark.seal.fill", .systemGreen), detail: {
                        let settings = NiuVideoSettings.load()
                        return settings.format.checksumSummary(settings.checksum)
                    }) { [unowned self] in self.niuChecksumPage() },
                    .page(CWL("CarPlay 源帧率"), icon: ("car.fill", .systemBlue), detail: { NiuVideoSettings.load().sourceFrameRateSummary }) { [unowned self] in self.niuSourceFrameRatePage() },
                    .action(CWL("逐片发送（兼容模式）"), icon: ("square.stack.3d.up", .systemBlue), detail: { NiuVideoSettings.load().fragmentedWrite ? CWL("开") : CWL("关") }) { [unowned self] in
                        guard !self.running else { return }
                        var settings = NiuVideoSettings.load()
                        settings.fragmentedWrite.toggle()
                        settings.save()
                        (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                    },
                    .page(CWL("逐片发送间隔"), icon: ("clock.fill", .systemTeal), detail: { "\(NiuVideoSettings.load().fragmentDelayMs) ms" }) { [unowned self] in self.niuFragmentDelayPage() },
                    .page(CWL("自动刷新画面"), icon: ("arrow.triangle.2.circlepath", .systemIndigo), detail: { NiuVideoSettings.load().autoRefresh.title }) { [unowned self] in self.niuAutoRefreshPage() },
                    .control(CWL("大变化后刷新画面"), icon: ("waveform.path.ecg", .systemTeal), niuMotionRefreshSwitch),
                    .action(CWL("刷新画面（不重连）"), icon: ("arrow.clockwise", .systemGreen), detail: { CWL("暂停 1 秒并重建，画面短暂停顿") }) { [unowned self] in
                        self.receiver.refreshNiuVideo()
                        self.log("小牛投屏：手动内部刷新画面")
                    },
                    .action(CWL("重连仪表（深度刷新）"), icon: ("bolt.horizontal.circle", .systemOrange), detail: { CWL("重连 TCP，约 1.5 秒黑屏") }) { [unowned self] in
                        self.receiver.reconnectNiuVideo()
                        self.log("小牛投屏：手动重连仪表")
                    },
                    .action(CWL("小牛蓝牙连接"), icon: ("antenna.radiowaves.left.and.right", .systemBlue), detail: { CWL("连接、开启通知并授权，再返回配网") }) { [unowned self] in
                        let controller = self.makeNiuBluetoothController(.diagnostics)
                        self.settingsNavigation?.pushViewController(controller, animated: true)
                    }
                ] + niuWifiSnapshotRows(settings: niuSettings, mode: niuLink.mode)
                  + niuRuntimeStatusRows()
                  + niuFXRecoveryRows(settings: niuSettings) + [
                    .info(CWL("传输"), "TCP 11119 · 4096 字节分片", icon: ("wifi", .systemBlue)),
                    .note(niuStatus, icon: ("info.circle.fill", .systemGray))
                ]),
                niuTransportSection(),
                niuAspectSection(),
                viewAreaSection()
            ]
            if let fxKeyframe = niuFXProKeyframeSection(niuSettings) {
                sections.insert(fxKeyframe, at: min(1, sections.count))
            }
            return sections
        case .tailingSeven:
            return [SettingsSection(outputMode.title, footer: CWL("先加入仪表 Wi-Fi，启动 CarPlay，再从仪表手动进入投屏页面。留空时尝试当前网段的 .1；需要时填写仪表实际地址。"), [
                .field(CWL("仪表 IP 地址"), tailingSevenAddressField, placeholder: CWL("留空自动发现")),
                .note(tailingStatus)
            ])]
        case .zxmoto820r:
            return [SettingsSection(outputMode.title, footer: "iPhone 加入 ZXMOTO 仪表 Wi-Fi（热点名一般是 iteAP 或 ZXMOTO-…），在仪表打开投屏导航后启动 CarPlay。820R 走 EYLink 协议：镜像走 TCP 11111（BSD socket 直连，失败会打印 errno），控制 TCP 11113；网关默认取手机 IP 网段的 .1（常见 192.168.21.1 或 192.168.43.1）。仪表 OK 实测镜像窗口 800×368 @ 30 FPS；CarPlay 画布按 1600×736 声明后精确缩小 0.5，画面铺满无黑边。500RR 请改用「张雪 500RR（25）/（26）」预设（ZxMoto 实现）。BLE 扫码握手暂未实现，若手动连接无画面请提交日志。锁屏续投需在 iOS 打开「CarPlay 锁定时允许」和「自动开启画中画」，并保持下方后台开关开启。", [
                .field(CWL("仪表 IP 地址"), eylinkAddressField, placeholder: "192.168.43.1"),
                .action(CWL("重置 EYLink 连接"), icon: ("arrow.clockwise", .systemOrange)) { [unowned self] in
                    self.receiver.reconnectEylinkLink()
                    self.updateEylinkStatus(CWL("已手动重置 EYLink 链路，正在重连…"))
                },
                .note(eylinkStatus)
            ])]
        case .zxmoto25, .zxmoto26:
            return [SettingsSection(outputMode.title,
                footer: CWL("25款500RR 预设 192.168.13.1，26款500RR 预设 192.168.21.1，可手动修改。"), [
                .field(CWL("仪表 IP 地址"), zxmotoAddressField, placeholder: "192.168.21.1"),
                .field(CWL("镜像端口"), zxmotoPortField, placeholder: "11111"),
                .note(zxmotoStatus)
            ])]
        case .zeeho, .zeehoAE4i, .zeehoAE6, .zeehoAE5i, .zeehoSEPlus, .zeehoAE2, .zeehoAE3, .qjSaisai450:
            let name: String
            switch outputMode {
            case .zeehoAE2: name = "极核 AE2 Pro 5 寸"
            case .zeehoSEPlus: name = "极核 AE4 SE+ 升级版 5/5.5 寸"
            case .qjSaisai450: name = outputMode.title
            case .zeehoAE4i: name = CWL("极核 AE4i Pro+ 6.2 寸（2048×968）")
            case .zeehoAE6: name = CWL("极核 AE6 Pro 6.2 寸（2048×968）")
            case .zeehoAE5i: name = "极核 AE5i/AE5i Pro 6.2 寸（1024×600）"
            case .zeehoAE3: name = CWL("极核 AE3 / AE3i 5 寸（1600×770）")
            default: name = "极核 AE4 MAX2+ 6.2 寸"
            }
            var rows: [SettingsRow] = []
            if outputMode == .zeehoAE5i {
                rows.append(.info(CWL("画面规格"), "1024×600 · H.264"))
            } else if outputMode == .qjSaisai450 {
                rows.append(.info(CWL("仪表画面"), "800×400 · H.264"))
            } else {
                rows.append(.control("自动查找仪表 IP", icon: ("network", .systemBlue), outputMode == .zeehoSEPlus ? zeehoSEPlusAutomaticSwitch : zeeho62AutomaticSwitch))
            }
            if outputMode == .zeehoAE4i || outputMode == .zeehoAE6 || outputMode == .zeehoAE3 {
                rows.append(.info(CWL("画面规格"), outputMode == .zeehoAE3 ? "1600×770 · H.264" : CWL("跟随仪表上报尺寸 · 最高 2048×968 · H.264")))
                rows.append(.control(CWL("仪表目标帧率"), icon: ("gauge.with.dots.needle.67percent", .systemGreen), zeehoAE4iFrameRateControl))
                rows.append(.control(CWL("编码码率"), icon: ("speedometer", .systemOrange), zeehoAE4iBitrateControl))
                rows.append(.control(CWL("编码档位"), icon: ("film", .systemIndigo), zeehoAE4iEncodeProfileControl))
                rows.append(.info(CWL("当前参数"), "\(selectedZeehoAE4iFrameRate.rawValue) FPS · \(selectedZeehoAE4iBitrate.title) · \(selectedZeehoAE4iEncodeProfile.title)"))
            }
            if outputMode == .zeehoSEPlus {
                rows.append(.control(CWL("仪表目标帧率"), icon: ("gauge.with.dots.needle.67percent", .systemGreen), zeehoSEPlusFrameRateControl))
                rows.append(.control("CarPlay 画面", icon: ("aspectratio", .systemGreen), zeehoSEPlusCanvasControl))
                rows.append(.control("视频发送方式", icon: ("film", .systemIndigo), zeehoSEPlusVideoModeControl))
                rows.append(.info("当前发送方式", selectedZeehoVideoMode.title))
                rows.append(.info(CWL("使用说明"), "全宽适合本机 1600×770 仪表。直传兼容性待实测，黑屏时改回兼容转码。25 FPS 或启用 BMS 卡片时自动使用转码。锁屏时暂停手机预览，后台保持需开启。"))
            }
            if outputMode != .qjSaisai450 {
                if outputMode != .zeehoAE5i && !running && !waitingForNetwork {
                    rows.append(.action(CWL("扫描仪表（Bonjour）"), icon: ("dot.radiowaves.left.and.right", .systemBlue)) { [unowned self] in
                        self.scanZeehoDashes()
                    })
                }
                if let caps = UserDefaults.standard.string(forKey: ZeehoCapabilities.defaultsKey), !caps.isEmpty {
                    rows.append(.info(CWL("上次极核仪表能力"), caps))
                }
            }
            if usesAutomaticZeehoAddress {
                rows.append(.info("仪表 IP", "连接时自动匹配，结果见日志"))
            } else {
                rows.append(.field(CWL("仪表 IP 地址"), activeZeehoAddressField, placeholder: "192.168.0.1"))
            }
            rows.append(.note(zeehoStatus))
            if outputMode == .qjSaisai450 {
                return [SettingsSection(name, footer: CWL("先打开仪表互联页面，让 iPhone 加入仪表 Wi-Fi，再启动 CarPlay。"), rows)]
            }
            return [SettingsSection(name, footer: CWL("先在 CarWithin 点“启动本机 CarPlay”。若仪表没出画，保持 CarWithin 运行，再去极核 APP 打开仪表投屏导航。仪表出画后立刻切回或划掉极核 APP。声音由 iPhone 或蓝牙输出。"), rows)]
        case .cfmoto5, .cfmoto62:
            return [SettingsSection(headUnitOutput.selectedTitle, footer: "iPhone 加入春风仪表 Wi-Fi 并开启仪表投屏，TCP 10920/10921/10922，探测 10930。留空 IP 时尝试同网段 .1，失败请填写实际仪表 IP。", [
                .field(CWL("仪表 IP 地址"), cfmotoAddressField, placeholder: "留空尝试 .1"),
                .note(cfmotoStatus)
            ] + instrumentQRRows())]
        case .ninebot, .ninebotSeven, .ninebot43:
            let fiveInch = outputMode == .ninebot
            let startup = ninebotInstructions
            let keepOfficialApp = fiveInch
                ? CWL("没有画面时，保持 CarWithin 运行，再到九号出行开启投屏导航。仪表出画后，可尝试从多任务界面划掉九号出行；若仪表随之退出投屏，则该型号需要保留官方会话。")
                : CWL("九号出行必须保留在后台，不能从多任务界面划掉。切换 App 前请打开「锁屏与后台继续运行」。")
            var instructions: [SettingsRow] = []
            if UIDevice.current.userInterfaceIdiom == .phone {
                instructions.append(.page(CWL("连接车辆蓝牙时打开 App"), icon: ("bolt.circle", .systemBlue)) { [unowned self] in
                    self.bikeLaunchAutomationPage()
                })
            }
            if offersNinebotVehicleAutoWake {
                instructions.append(.control(CWL("九号蓝牙自动唤醒"), icon: ("antenna.radiowaves.left.and.right", .systemBlue), ninebotVehicleAutoWakeSwitch))
                if supportsNinebotVehicle {
                    instructions.append(.guide(CWL("车辆配对"), icon: ("scooter", .systemBlue),
                        Self.ninebotVehicleInstructions + "\n" + CWL("切回九号出行可能覆盖活动密钥，届时可按提示重新配对。")))
                }
            }
            if !supportsNinebotVehicle || ninebotVehicle?.garage.selected == nil {
                instructions.append(.guide(CWL("启动顺序"), icon: ("play.circle", .systemBlue), startup))
                instructions.append(.guide(fiveInch ? CWL("没有画面时") : CWL("九号出行需保留后台"),
                                           icon: ("info.circle", .systemBlue), keepOfficialApp))
            }
            if fiveInch {
                instructions.append(.guide(CWL("端口被占用"), icon: ("exclamationmark.triangle", .systemOrange),
                    CWL("若提示 UDP 5012 被占用，先停止 CarWithin，退出九号出行投屏导航及其他投屏 App，再按上面的顺序重试。")))
            }
            if outputMode == .ninebot43, let report = NinebotOutput.lastProjectionReport {
                instructions.append(.guide(CWL("最近一次 4.3 寸投屏记录"), icon: ("doc.text", .systemGray), report))
            }
            return [
                SettingsSection(headUnitOutput.selectedTitle, [
                    .field(CWL("仪表 IP 地址"), activeNinebotAddressField, placeholder: outputMode == .ninebot43 ? "192.168.169.1" : "192.168.1.1"),
                    .note(ninebotStatus)
                ]),
                SettingsSection(CWL("使用说明"), instructions)
            ]
        default:
            guard let profile = outputMode.motorcycleProfile else { return [] }
            var rows: [SettingsRow] = [.info(CWL("仪表画面"), profile.detail),
                .field(CWL("仪表 IP 地址"), motorcycleAddressField, placeholder: profile.defaultAddress.isEmpty ? CWL("留空自动查找") : profile.defaultAddress), .note(motorcycleStatus)]
            if profile.usesEryaPorts {
                rows.append(.field(CWL("画面 TCP 端口"), eryaVideoPortField, placeholder: "11111"))
                rows.append(.field(CWL("控制 TCP 端口"), eryaControlPortField, placeholder: "11113"))
            }
            rows += instrumentQRRows()
            if profile.transport == .thinkerRide {
                let name = UserDefaults.standard.string(forKey: motorcycleBluetoothKey + "-name") ?? CWL("尚未选择")
                rows.append(.info(CWL("仪表蓝牙"), name))
                rows.append(.action(CWL("扫描并选择仪表蓝牙"), icon: ("antenna.radiowaves.left.and.right", .systemBlue)) { [unowned self] in
                    self.scanMotorcycleBluetooth()
                })
            }
            return [SettingsSection(profile.title, footer: profile.instructions, rows)]
        }
    }

    private func bikeLaunchAutomationPage() -> SettingsPageController {
        page(CWL("连接车辆蓝牙时打开 App")) { [unowned self] in
            [SettingsSection(footer: CWL("iPhone 锁定时，系统可能要求先解锁。需要自动投屏时，请在输出设置中启用「检测到仪表后自动启动」。"), [
                .guide(CWL("选择车辆蓝牙"), icon: ("antenna.radiowaves.left.and.right", .systemBlue),
                       CWL("在「快捷指令」的「自动化」中轻点 +，选择「蓝牙」，再选择自己的车辆和连接时触发。")),
                .guide(CWL("添加打开 App 的操作"), icon: ("app", .systemIndigo),
                       CWL("在 iOS 17 或更高版本上选择「立即运行」。添加「打开 CarWithin」操作并保存。在 iOS 16 上，连接后轻点通知确认运行。")),
                .guide(CWL("找不到车辆蓝牙时"), icon: ("wifi", .systemBlue),
                       CWL("可将触发条件改为「无线局域网」，选定车辆 Wi-Fi，再添加 CarWithin 的「启动本机 CarPlay」。动作会沿用 App 当前选中的输出档位。")),
                .externalLink(CWL("打开快捷指令"), icon: ("arrow.up.forward.app", .systemIndigo)) { [weak self] in
                    self?.openShortcutsForBikeLaunch()
                }
            ])]
        }
    }

    private func openShortcutsForBikeLaunch() {
        guard let navigation = settingsNavigation else { return }
        UIApplication.shared.open(URL(string: "shortcuts://")!) { [weak self, weak navigation] opened in
            guard let self, let navigation, self.settingsNavigation === navigation else { return }
            if opened {
                // A subsequent foreground launch can now run the usual dashboard detection.
                navigation.dismiss(animated: false) { self.settingsDismissed() }
            } else {
                self.alert(CWL("无法打开快捷指令"), CWL("请在 iPhone 上安装或打开 Apple 的「快捷指令」，然后在「自动化」中添加车辆。"))
            }
        }
    }

    private func airPlayOutputSections() -> [SettingsSection] {
        [
            SettingsSection(CWL("AirPlay（实验）"), footer: CWL("在主界面的 AirPlay 连接卡选择设备。画面有缓冲，触控在 iPhone 上操作，声音沿用 iPhone 或车机蓝牙。"), [
                .field(CWL("播放端口"), videoOutputPortField),
                .note(airPlayStatus)
            ])
        ]
    }

    private func prepareExternalOutput(configuration: ReceiverConfiguration) {
        if configuration.zeehoAddress != nil { updateZeehoStatus(CWL("正在连接极核仪表…")) }
        if configuration.motorcycleProfile != nil { updateMotorcycleStatus(CWL("正在连接摩托车仪表…")) }
        if configuration.cfmotoProfile != nil { updateCfmotoStatus("正在推流到春风仪表…") }
        if configuration.ninebotAddress != nil { updateNinebotStatus(CWL("正在连接九号仪表…")) }
        if configuration.tailingAddress != nil || configuration.tailingSevenAddress != nil { updateTailingStatus(CWL("正在连接台铃仪表…")) }
        if configuration.niuAddress != nil { updateNiuStatus(CWL("正在连接小牛仪表…")) }
        if configuration.declaredProtocolOutput != nil { updateTailingStatus(CWL("正在连接仪表…")) }
        if configuration.zxmotoAddress != nil { updateZxMotoStatus(CWL("正在连接 ZxMoto 仪表…")) }
        if configuration.carLinkHeadUnitAddress != nil { updateCarLinkStatus(CWL("正在连接 CarLink 车机…")) }
        if configuration.carLifeEnabled {
            updateCarLifeStatus(CWL("正在等待车机连接…"))
        }
        guard let id = configuration.airPlayStreamID, let port = configuration.videoOutputPort else { return }
        airPlayStreamID = id
        airPlayStreamURL = URL(string: "http://\(configuration.address):\(port)/airplay/\(id.uuidString)/master.m3u8")
        updateAirPlayStatus(CWL("正在准备直播画面…"))
    }

    private var airPlaySourceIsStale: Bool {
        guard let last = airPlayLastVideoAt else { return false }
        return ProcessInfo.processInfo.systemUptime - last >= 10
    }

    private func retryAirPlayTransport() {
        guard running, outputMode == .airPlay else { return }
        if airPlaySourceIsStale {
            // Reloading old HLS segments cannot restore the CarPlay producer.
            restartCarPlay(reason: CWL("AirPlay 长时间未收到新画面，重新建立 CarPlay 会话"))
        } else {
            startAirPlayTransport()
        }
    }

    private func startAirPlayTransport() {
        guard airPlayReady, let url = airPlayStreamURL else { return }
        let player: AVPlayer
        if let existing = airPlayPlayer {
            player = existing
        } else {
            // Local video stays on the CarPlay surface. Each session owns its player.
            player = AVPlayer()
            player.allowsExternalPlayback = true
            player.usesExternalPlaybackWhileExternalScreenIsActive = true
            airPlayRouteObservation = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.refreshAirPlayPlaybackStatus() }
            }
            airPlayPlayer = player
        }
        // Replacing an item must also discard observations of that item's wait state.
        airPlayItemObservation = nil
        airPlayTimeObservation = nil
        airPlayWaitingSince = nil
        let item = AVPlayerItem(url: url)
        if airPlayHealthTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refreshAirPlayPlaybackStatus() }
            RunLoop.main.add(timer, forMode: .common)
            airPlayHealthTimer = timer
        }
        #if DEBUG
        airPlayDiagnostic = ""
        log(CWL("AirPlay HLS 已就绪：{1}", [String(describing: url.absoluteString)]))
        #endif
        airPlayTimeObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.refreshAirPlayPlaybackStatus() }
        }
        airPlayItemObservation = item.observe(\.status, options: [.new]) { [weak self, weak item] _, _ in
            DispatchQueue.main.async { [weak self, weak item] in
                guard let self, let item, self.airPlayPlayer?.currentItem === item else { return }
                self.refreshAirPlayPlaybackStatus()
            }
        }
        player.replaceCurrentItem(with: item)
        player.play()
        refreshAirPlayPlaybackStatus()
    }

    @objc private func airPlayAudioRouteChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshAirPlayPlaybackStatus()
            self.refreshHandlebarBluetooth()
            self.log("当前声音路由：\(self.audioRouteDescription)")
            self.reloadVisibleSettings()
        }
    }

    private func refreshAirPlayPlaybackStatus() {
        guard running, outputMode == .airPlay, airPlayReady, let player = airPlayPlayer,
              let item = player.currentItem else { return }
        #if DEBUG
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portType.rawValue)/\($0.portName)" }.joined(separator: ", ")
        let error = item.error as NSError?
        let errorDetail = error.map { "\($0.domain)(\($0.code)) \($0.localizedDescription)" } ?? "–"
        let diagnostic = CWL("AirPlay 播放器：item={1} time={2} 外部视频={3} 路由={4} 等待={5} 错误={6}", [String(describing: item.status.rawValue), String(describing: player.timeControlStatus.rawValue), String(describing: player.isExternalPlaybackActive), String(describing: outputs), String(describing: player.reasonForWaitingToPlay?.rawValue ?? "–"), String(describing: errorDetail)])
        if diagnostic != airPlayDiagnostic { airPlayDiagnostic = diagnostic; log(diagnostic) }
        #endif
        let now = ProcessInfo.processInfo.systemUptime
        if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            if airPlayWaitingSince == nil { airPlayWaitingSince = now }
        } else { airPlayWaitingSince = nil }
        let prolongedWait = airPlayWaitingSince.map { now - $0 >= 10 } ?? false
        let sourceStale = airPlaySourceIsStale
        if sourceStale != airPlaySourceWasStale {
            airPlaySourceWasStale = sourceStale
            log(sourceStale ? CWL("已超过 10 秒未收到新画面，可重试连接 CarPlay。") : CWL("AirPlay 已恢复接收新画面。"))
        }
        let paused = item.status == .readyToPlay && player.timeControlStatus == .paused
        airPlayRetryButton.isHidden = item.status != .failed && !sourceStale && !prolongedWait && !paused
        if sourceStale {
            updateAirPlayStatus(CWL("已超过 10 秒未收到新画面，可重试连接 CarPlay。"))
            return
        }
        if item.status == .failed {
            updateAirPlayStatus(CWL("AirPlay 画面加载失败，可以重试。"))
            return
        }
        if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            updateAirPlayStatus(prolongedWait ? CWL("AirPlay 缓冲时间较长，可以重试。") : CWL("AirPlay 正在缓冲画面…"))
            return
        }
        if paused {
            updateAirPlayStatus(CWL("AirPlay 已暂停，可以重试。"))
            return
        }
        let defaults = UserDefaults.standard
        if player.isExternalPlaybackActive {
            let route = AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }
            if let name = route?.portName, !name.isEmpty {
                defaults.set(name, forKey: Self.lastAirPlayDeviceKey)
                updateAirPlayStatus(CWL("正在投放到 {1}", [String(describing: name)]))
            } else {
                updateAirPlayStatus(CWL("正在通过 AirPlay 投放"))
            }
        } else if let previous = defaults.string(forKey: Self.lastAirPlayDeviceKey) {
            updateAirPlayStatus(CWL("上次设备：{1}", [String(describing: previous)]))
        } else {
            updateAirPlayStatus(CWL("画面已就绪，可选择设备。"))
        }
    }

    private func tailingOutputSections() -> [SettingsSection] {
        [
            SettingsSection(CWL("台铃 4.3 寸"), footer: CWL("适用于 TL-DASH-V2 仪表。iPhone 加入仪表 Wi-Fi，在「Wi-Fi 与网络」填写该网络信息；开启仪表投屏后启动 CarPlay。请先退出其他投屏 App。"), [
                .field(CWL("仪表 IP 地址"), tailingAddressField, placeholder: "192.168.1.1")
            ]),
            SettingsSection(footer: CWL("仪表输出固定为 480×272、JPEG，最高 20 FPS。本机 CarPlay 使用 H.264、960×544、30 FPS。声音由 iPhone／蓝牙输出；仪表不回传触控。"), [.note(tailingStatus)])
        ]
    }

    private func carLifeOutputSections() -> [SettingsSection] {
        [
            SettingsSection("CarLife", footer: CWL("车机与 iPhone 连同一个 Wi-Fi，打开车机上的 CarLife 后启动 CarPlay。使用 H.264，最高 1080p、30 FPS。"), [
                .field(CWL("车机 IP 地址"), carLifeAddressField, placeholder: CWL("留空自动发现"))
            ]),
            SettingsSection(CWL("连接状态"), footer: CWL("CarLife 传输画面和触控，声音走 iPhone 与车机的蓝牙。"), [.note(carLifeStatus)])
        ]
    }

    private func carLinkDirectSections() -> [SettingsSection] {
        [
            SettingsSection(HeadUnitOutput.carLinkDirect.title, footer: CWL("使用车机热点时可以留空。共用路由器时请填写车机 IP。自动取得的网关地址仅用于尝试连接。"), [
                .field(CWL("车机 IP 地址"), carLinkHeadUnitAddressField, placeholder: CWL("留空使用 Wi-Fi 网关")),
                .info(manualCarLinkAddress.isEmpty ? CWL("Wi-Fi 网关（自动）") : CWL("连接地址"),
                       carLinkAddress.isEmpty ? CWL("未取得 IPv4 地址") : carLinkAddress)
            ]),
            SettingsSection(CWL("连接状态"), footer: CWL("画面和触控通过 CarLink 传输。声音由 iPhone 或车机蓝牙播放。") + "\n\nPowered by OpenXPlay.", [.note(carLinkStatus)])
        ]
    }

    private func presentCarLinkPairing(_ request: CarLinkDirect.PairingRequest, id: UUID) {
        guard running, outputMode == .carLinkDirect else { return }
        let title = request == .pin ? CWL("输入 CarLink 配对码") : CWL("替换 CarLink 配对")
        let message = request == .pin ? CWL("输入车机屏幕上显示的六位数字。") : CWL("车机请求替换此前保存的配对。请核对车机后再确认。")
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        let confirm = UIAlertAction(title: CWL("确认"), style: .default) { [weak self, weak alert] _ in
            let value = request == .pin ? (alert?.textFields?.first?.text ?? "") : "approve"
            self?.receiver.replyToCarLinkPairing(value, request: id)
        }
        if request == .pin {
            confirm.isEnabled = false
            alert.addTextField { field in
                field.keyboardType = .numberPad
                field.isSecureTextEntry = true
                field.addAction(UIAction { [weak field, weak confirm] _ in
                    let bytes = field?.text?.utf8 ?? "".utf8
                    confirm?.isEnabled = bytes.count == 6 && bytes.allSatisfy { (48...57).contains($0) }
                }, for: .editingChanged)
            }
        }
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel) { [weak self] _ in
            self?.receiver.replyToCarLinkPairing("", request: id)
        })
        alert.addAction(confirm)
        var presenter: UIViewController = settingsNavigation ?? self
        while let presented = presenter.presentedViewController { presenter = presented }
        carLinkPairingAlert = alert
        presenter.present(alert, animated: true)
    }

    private func browserOutputSections() -> [SettingsSection] {
        let controls: [SettingsRow] = [
            .control(CWL("局域网接收页"), icon: ("globe", .systemTeal), videoOutputSwitch)
        ]
        let footer = videoOutputSwitch.isOn ? nil : CWL("开启后，同一局域网的浏览器可以查看并触控 CarPlay。")
        let browser = SettingsSection(footer: footer, controls)
        guard videoOutputSwitch.isOn else { return [browser] }
        var httpRows: [SettingsRow] = [.field(CWL("HTTP 端口"), videoOutputPortField), browserAddressRow(secure: false)]
        httpRows.append(.action(CWL("刷新地址"), icon: ("arrow.clockwise", .systemBlue)) { [unowned self] in
                self.refreshNetworkAddresses()
                self.reloadVisibleSettings()
            })
        httpRows.append(.action(CWL("在本机浏览器打开")) { [unowned self] in
            guard self.running, let url = self.localBrowserURL else {
                self.alert(CWL("请先启动 CarPlay"), CWL("启动后就可以在本机浏览器查看画面。"))
                return
            }
            UIApplication.shared.open(url)
        })
        return [
            browser,
            SettingsSection(CWL("HTTP · 兼容模式"), httpRows),
            SettingsSection(CWL("高级"), footer: CWL("浏览器性能默认自动。低延迟频繁跳帧时会回到兼容模式。"), [
                .control(CWL("浏览器性能"), icon: ("speedometer", .systemBlue), performanceControl),
                .control(CWL("显示触摸点"), icon: ("hand.tap.fill", .systemOrange), showTouchesSwitch)
            ])
        ]
    }

    @objc private func httpsModeChanged() {
        guard !running else { httpsMode.selectedSegmentIndex = HTTPSConfiguration.mode.rawValue; return }
        HTTPSConfiguration.mode = HTTPSConfiguration.Mode(rawValue: httpsMode.selectedSegmentIndex) ?? .local
        refreshVideoOutputSummary(); reloadVisibleSettings()
    }

    @objc private func saveHTTPSFields() {
        guard !running else { return }
        let input = httpsDomainField.text ?? ""
        if let domain = HTTPSConfiguration.normalizedDomain(input) {
            HTTPSConfiguration.domain = domain
        } else if input.isEmpty { HTTPSConfiguration.domain = "" }
        else { httpsStatus.text = CWL("域名格式应为 name.duckdns.org，不包含协议或端口。"); return }
        do {
            try HTTPSConfiguration.saveSecret(Data((httpsTokenField.text ?? "").utf8), name: "duckToken")
            httpsStatus.text = CWL("配置已保存，停止并重新启动 CarPlay 后使用新证书或地址。")
        } catch { httpsStatus.text = CWL("无法安全保存 Token，请重试。") }
        refreshVideoOutputSummary()
    }

    fileprivate func httpsSettingsPage() -> SettingsPageController {
        let controller = page(CWL("HTTPS 设置")) { [unowned self] in
            self.httpsMode.isEnabled = !self.running
            self.httpsDomainField.isEnabled = !self.running
            self.httpsTokenField.isEnabled = !self.running
            var sections = [SettingsSection(CWL("地址与证书"), footer: self.editingLockedFooter ?? CWL("本地 IP 和 sslip.io 使用这台设备的本地根证书。DuckDNS 可使用自行申请的公开 CA 证书。"), [
                .control(CWL("地址方案"), icon: ("globe", .systemTeal), self.httpsMode),
                .field(CWL("HTTPS 端口"), self.secureVideoOutputPortField), self.browserAddressRow(secure: true)
            ])]
            switch HTTPSConfiguration.mode {
            case .local:
                sections.append(SettingsSection(footer: CWL("在接收设备的 HTTP 页面点「配置 HTTPS」，安装并信任本机根证书。"), [
                    .page(CWL("证书安装说明"), icon: ("doc.text", .systemBlue)) { [unowned self] in self.httpsHelpPage() }
                ]))
            case .sslip:
                sections.append(SettingsSection(footer: CWL("地址根据手机当前 IP 自动生成，无需账号；DNS 解析需要网络。仍需在接收设备信任本机根证书。只改变域名，不保证绕过特斯拉的私网限制。"), [
                    .page(CWL("证书安装说明"), icon: ("doc.text", .systemBlue)) { [unowned self] in self.httpsHelpPage() }
                ]))
            case .duckDNS:
                sections.append(SettingsSection("DuckDNS", footer: CWL("先在 duckdns.org 注册自己的域名。Token 可修改账号中的域名，请像密码一样保管；仅保存在本机 Keychain。此处将域名指向当前局域网地址，不开放公网端口。"), [
                    .externalLink(CWL("注册或管理域名"), icon: ("link", .systemBlue)) { UIApplication.shared.open(URL(string: "https://www.duckdns.org")!) },
                    .field(CWL("域名"), self.httpsDomainField, placeholder: "name.duckdns.org"),
                    .field("Token", self.httpsTokenField),
                    .action(CWL("更新到当前 IP")) { [unowned self] in self.updateDuckDNS() }
                ]))
                sections.append(SettingsSection(CWL("受信任证书"), footer: CWL("使用 ACME DNS-01 等方式在外部申请该域名的公开证书，导出包含私钥与完整证书链的 P12 后导入。当前不自动签发或续期；到期后需重新导入。仅在本机受信任不能保证车机信任；域名和证书也不能保证绕过车机的私网限制。"), [
                    .action(CWL("导入 P12 证书")) { [unowned self] in self.chooseHTTPSCertificate() },
                    .info(CWL("证书文件"), (try? HTTPSConfiguration.secret("certificate")) == nil ? CWL("尚未导入") : CWL("已保存，启动时校验"))
                ]))
            }
            sections.append(SettingsSection([.note(self.httpsStatus), .note(self.portStatus)]))
            return sections
        }
        controller.onLeave = { [weak self] in self?.saveHTTPSFields() }
        return controller
    }

    private func updateDuckDNS() {
        guard !running, let address = browserAddress else { httpsStatus.text = CWL("请先停止 CarPlay，并连接 Wi-Fi。"); return }
        saveHTTPSFields()
        guard HTTPSConfiguration.normalizedDomain(httpsDomainField.text ?? "") != nil else { return }
        httpsStatus.text = CWL("正在更新解析…")
        Task { [weak self] in
            do { try await HTTPSConfiguration.updateDNS(address: address); self?.httpsStatus.text = CWL("解析已更新到 {1}，DNS 缓存生效可能需要稍等。", [String(describing: address)]) }
            catch { self?.httpsStatus.text = error.localizedDescription }
        }
    }

    private func chooseHTTPSCertificate() {
        guard !running else { return }
        saveHTTPSFields()
        guard HTTPSConfiguration.normalizedDomain(httpsDomainField.text ?? "") != nil else { httpsStatus.text = CWL("请先填写有效域名。"); return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType(filenameExtension: "p12") ?? .data, UTType(filenameExtension: "pfx") ?? .data], asCopy: true)
        picker.delegate = self
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private func browserAddressRow(secure: Bool) -> SettingsRow {
        let address = { [unowned self] in secure ? self.secureBrowserURL : self.browserURL }
        var row = SettingsRow.action(secure ? CWL("复制 HTTPS 地址") : CWL("复制 HTTP 地址")) { [unowned self] in
            self.copySettingsAddress(address())
        }
        row.subtitle = { address() ?? CWL("地址暂不可用") }
        return row
    }

    private func copySettingsAddress(_ url: String?) {
        guard let url else {
            alert(CWL("无法复制地址"), browserPortError ?? CWL("请先连接 Wi-Fi。"))
            return
        }
        UIPasteboard.general.string = url
        alert(CWL("已复制"), url)
    }

    // MARK: 日志 / 实验 / 关于

    fileprivate func logPage() -> SettingsPageController {
        let controller = page(CWL("日志")) { [unowned self] in
            let debugEnabled = LocalDiagnosticLog.isDebugModeEnabled
            let footer = debugEnabled
                ? CWL("最近 200 条。完整导出包含已存储日志和本次运行保留的小牛蓝牙日志。")
                : CWL("最近 200 条。完整导出包含本次运行保留的小牛蓝牙日志。")
            return [
                SettingsSection(footer: footer, [.view(logView)]),
                SettingsSection([
                    .action(CWL("复制日志"), icon: ("doc.on.doc.fill", .systemBlue)) { [unowned self] in
                        self.copyLog(); self.alert(CWL("已复制"), CWL("日志已复制到剪贴板。"))
                    },
                    .action(CWL("导出完整日志"), icon: ("square.and.arrow.up", .systemBlue)) { [unowned self] in
                        self.exportOrShareSessionLogs()
                    },
                    .page(CWL("调试模式"), icon: ("ant.fill", .systemOrange), detail: {
                        LocalDiagnosticLog.isDebugModeEnabled ? CWL("已开启") : CWL("已关闭")
                    }) { [unowned self] in
                        self.debugModePage()
                    }
                ])
            ]
        }
        logView.constraints.filter { $0.firstAttribute == .height }.forEach { $0.constant = 380 }
        controller.onAppear = { [unowned self] in
            self.logView.text = self.lines.joined(separator: "\n")
            if !self.logView.text.isEmpty { self.logView.scrollRangeToVisible(NSRange(location: self.logView.text.utf16.count - 1, length: 1)) }
        }
        return controller
    }

    fileprivate func debugModePage() -> SettingsPageController {
        page(CWL("调试模式")) { [unowned self] in
            let sizeDetail: () -> String? = {
                DiagnosticLogStore.formatByteCount(LocalDiagnosticLog.storageSummary().totalBytes)
            }
            let fileDetail: () -> String? = {
                let count = LocalDiagnosticLog.storageSummary().fileCount
                return count > 0 ? CWL("{1} 个文件", [String(count)]) : CWL("暂无文件")
            }
            return [
                SettingsSection(
                    footer: CWL("开启后最多保留 4 天的日志，每天最多 4 MB，达到上限时保留较新的记录。关闭后继续保留简短的诊断日志。"),
                    [
                        .control(CWL("调试模式"), icon: ("ant.fill", .systemOrange), self.debugModeSwitch)
                    ]
                ),
                SettingsSection(
                    CWL("日志存储"),
                    footer: CWL("清理将删除已保留在存储中的全部日志文件。"),
                    [
                        SettingsRow(title: CWL("日志存储占用"), detail: sizeDetail, kind: .info),
                        .page(CWL("查看日志"), icon: ("doc.text.magnifyingglass", .systemBlue), detail: fileDetail) {
                            DebugLogViewerController()
                        },
                        .action(CWL("分享日志"), icon: ("square.and.arrow.up", .systemBlue)) { [unowned self] in
                            self.shareStoredLogs()
                        },
                        .action(CWL("一键清理日志"), icon: ("trash.fill", .systemRed), destructive: true) { [unowned self] in
                            self.clearStoredLogs()
                        }
                    ]
                )
            ]
        }
    }

    @objc private func debugModeChanged() {
        let enabled = debugModeSwitch.isOn
        LocalDiagnosticLog.isDebugModeEnabled = enabled
        if enabled {
            log(CWL("调试模式已开启，正在保留更多诊断日志")) { [weak self] in
                (self?.settingsNavigation?.topViewController as? SettingsPageController)?.refreshDetails()
            }
        } else {
            log(CWL("调试模式已关闭，继续保留简短的诊断日志"))
            (settingsNavigation?.topViewController as? SettingsPageController)?.refreshDetails()
        }
    }

    private func shareStoredLogs() {
        LocalDiagnosticLog.export { [weak self] url in
            guard let self else { return }
            guard let url else {
                self.alert(CWL("暂无已存储的日志"), CWL("请先开启「调试模式」并运行后再分享，或在「日志」页面复制当前会话日志。"))
                return
            }
            self.presentShareSheet(for: url)
        }
    }

    private func exportOrShareSessionLogs() {
        if outputMode.motorcycleProfile?.motoplayInitialCanvas != nil {
            let plan = (running ? liveDisplay : nil) ?? planDisplay(for: targetScreen)
            log("\(outputMode.title) · 诊断摘要 · 源画布 \(plan.width)×\(plan.height) · \(motorcycleStatus.text ?? "")") {
                self.shareExportedSessionLogs()
            }
        } else {
            shareExportedSessionLogs()
        }
    }

    private func shareExportedSessionLogs() {
        LocalDiagnosticLog.export { [weak self] url in
            guard let self else { return }
            if let url {
                self.presentShareSheet(for: url)
                return
            }
            LocalDiagnosticLog.exportTransientLines(self.lines) { [weak self] transientURL in
                guard let self else { return }
                guard let transientURL else {
                    self.alert(CWL("暂无日志"), CWL("当前没有可导出的日志。"))
                    return
                }
                self.presentShareSheet(for: transientURL)
            }
        }
    }

    private func presentShareSheet(for url: URL) {
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        var presenter: UIViewController = self
        while let next = presenter.presentedViewController { presenter = next }
        sheet.popoverPresentationController?.sourceView = presenter.view
        sheet.popoverPresentationController?.sourceRect = CGRect(
            x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1
        )
        presenter.present(sheet, animated: true)
    }

    private func clearStoredLogs() {
        LocalDiagnosticLog.clear { [weak self] in
            guard let self else { return }
            self.reloadVisibleSettings()
            self.alert(CWL("已清理"), CWL("已清空全部存储日志。"))
        }
    }

    private func instrumentAutoStartSection(control: UISwitch) -> SettingsSection {
        SettingsSection(CWL("仪表自动启动（实验）"), footer: CWL("默认关闭。支持的档位会在输出设置显示此开关。加入仪表 Wi-Fi 后，退出设置并保持 App 在前台。收到仪表应答后会自动启动。手动停止后，可重新打开开关以在同一网络重试。"), [
            .control(CWL("检测到仪表后自动启动"), icon: ("bolt.car.fill", .systemOrange), control)
        ])
    }

    private func experimentSections() -> [SettingsSection] {
        var sections = [instrumentAutoStartSection(control: instrumentAutoStartSwitch), SettingsSection(CWL("实验性功能"), footer: CWL("检查这台 iPhone 是否允许 App 发布本机 iAP2 配件端点（本机 CarPlay 的前提）。CarPlay 运行中不能测试。"), [
            .action(CWL("测试本机传输能力"), icon: ("checkmark.shield.fill", .systemPink), detail: { [unowned self] in self.statusLabel.text }) { [unowned self] in
                self.testSameDeviceTransport()
            }
        ])]
        if UIDevice.current.userInterfaceIdiom == .pad {
            sections.append(SettingsSection(CWL("iPad 模式"), footer: CWL("接收其他 iPhone 的 CarPlay，或把这台设备的 CarPlay 投送到另一台 iPad。"), [.view(modeControl)]))
            if modeControl.selectedSegmentIndex == 0 {
                sections.append(SettingsSection(footer: CWL("用蓝牙通知 iPhone 连接这块接收屏。"), [
                    .control(CWL("蓝牙引导"), icon: ("dot.radiowaves.right", .systemBlue), bluetoothSetupSwitch)
                ]))
            }
        }
        return sections
    }

    private func diagnosticsSection() -> SettingsSection {
        var system = utsname(); uname(&system)
        let model = withUnsafeBytes(of: &system.machine) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        var rows: [SettingsRow] = [
            .page(CWL("调试模式"), icon: ("ant.fill", .systemOrange), detail: {
                let summary = LocalDiagnosticLog.storageSummary()
                let state = LocalDiagnosticLog.isDebugModeEnabled ? CWL("已开启") : CWL("已关闭")
                if summary.totalBytes > 0 {
                    return "\(state) · \(DiagnosticLogStore.formatByteCount(summary.totalBytes))"
                }
                return state
            }) { [unowned self] in self.debugModePage() },
            .page(CWL("日志"), icon: ("doc.text.fill", .systemGray)) { [unowned self] in self.logPage() }
        ]
        if supportsNinebotVehicle {
            rows.append(.page(CWL("九号蓝牙日志"), icon: ("antenna.radiowaves.left.and.right", .systemBlue), detail: { [unowned self] in
                guard let logs = self.ninebotVehicle?.debugLogs, !logs.isEmpty else { return nil }
                return "\(logs.count)"
            }) { [unowned self] in self.ninebotVehicleLogPage() })
        }
        rows += [
            .info(CWL("浏览器页面"), BrowserReceiverPage.version),
            .info(CWL("设备"), "\(model) · iOS \(UIDevice.current.systemVersion)"),
        ]
        return SettingsSection(CWL("诊断信息"), rows)
    }

    private func diagnosticsPage() -> SettingsPageController {
        page(CWL("诊断与实验")) { [unowned self] in
            [
                SettingsSection([
                    .action(CWL("蓝牙连接与调试"), icon: ("antenna.radiowaves.left.and.right", .systemBlue)) { [weak self] in
                        self?.openNiuBluetooth(.diagnostics)
                    }
                ])
            ] + experimentSections() + [diagnosticsSection()]
        }
    }

    fileprivate func aboutPage() -> SettingsPageController {
        page(CWL("关于")) { [unowned self] in
            [
                SettingsSection([.view(self.aboutIdentityCard())]),
                SettingsSection(footer: "Copyright © 2026 xmz28", self.aboutLinks())
            ]
        }
    }

    private func aboutIdentityCard() -> UIView {
        let info = Bundle.main.infoDictionary ?? [:]
        let primaryIcon = (info["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
        let iconName = (primaryIcon?["CFBundleIconFiles"] as? [String])?.first
        let image = iconName.flatMap { UIImage(named: $0) } ?? Self.carButtonIcon.flatMap { UIImage(data: $0) }
        let icon = UIImageView(image: image)
        icon.contentMode = .scaleAspectFit
        icon.layer.cornerRadius = 17
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        icon.isAccessibilityElement = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 76),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor)
        ])
        let name = UILabel()
        name.text = "CarWithin"
        name.font = .preferredFont(forTextStyle: .title2)
        name.adjustsFontForContentSizeCategory = true
        name.accessibilityTraits.insert(.header)
        let version = UILabel()
        version.text = CWL("版本 {1}（{2}）", [String(describing: info["CFBundleShortVersionString"] as? String ?? "-"), String(describing: info["CFBundleVersion"] as? String ?? "-")])
        version.font = .preferredFont(forTextStyle: .subheadline)
        version.textColor = .secondaryLabel
        version.adjustsFontForContentSizeCategory = true
        let introduction = UILabel()
        introduction.text = CWL("在 iPhone 上启动 CarPlay，通过浏览器或兼容的 CarLife 车机查看和操控。")
        introduction.font = .preferredFont(forTextStyle: .subheadline)
        introduction.textColor = .secondaryLabel
        introduction.adjustsFontForContentSizeCategory = true
        introduction.textAlignment = .center
        introduction.numberOfLines = 0

        let card = UIStackView(arrangedSubviews: [icon, name, version, introduction])
        card.axis = .vertical
        card.alignment = .center
        card.spacing = 4
        card.setCustomSpacing(12, after: icon)
        card.setCustomSpacing(12, after: version)
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 8, bottom: 16, trailing: 8)
        return card
    }

}

extension ReceiverViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if controller === identityPicker {
            identityPicker = nil
            let finish: () -> Void = { [weak self] in self?.finishIdentityImport(urls) }
            if controller.presentingViewController != nil {
                controller.dismiss(animated: true, completion: finish)
            } else {
                DispatchQueue.main.async(execute: finish)
            }
            return
        }
        if controller === vehiclePresetPicker {
            vehiclePresetPicker = nil
            guard let url = urls.first else { return }
            let presentImport: () -> Void = { [weak self] in self?.importVehiclePresetFile(url) }
            if controller.presentingViewController != nil {
                controller.dismiss(animated: true, completion: presentImport)
            } else {
                DispatchQueue.main.async(execute: presentImport)
            }
            return
        }
        guard let url = urls.first, !running else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 512 * 1024,
              let data = try? Data(contentsOf: url) else { alert(CWL("无法导入"), CWL("请选择不超过 512 KB 的 P12 证书。")); return }
        let prompt = UIAlertController(title: CWL("证书密码"), message: CWL("密码与证书仅保存在本机 Keychain。"), preferredStyle: .alert)
        prompt.addTextField { $0.isSecureTextEntry = true; $0.placeholder = CWL("P12 密码，可为空") }
        prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        prompt.addAction(UIAlertAction(title: CWL("导入"), style: .default) { [weak self, weak prompt] _ in
            do {
                try HTTPSConfiguration.importCertificate(data, password: prompt?.textFields?.first?.text ?? "")
                self?.httpsStatus.text = CWL("证书通过本机域名、有效期和信任校验，重新启动 CarPlay 后生效。")
                self?.reloadVisibleSettings()
            } catch { self?.httpsStatus.text = error.localizedDescription }
        })
        let presentPrompt = { [weak self] in
            guard let self else { return }
            (self.settingsNavigation ?? self).present(prompt, animated: true)
        }
        if controller.presentingViewController != nil {
            controller.dismiss(animated: true, completion: presentPrompt)
        } else {
            DispatchQueue.main.async(execute: presentPrompt)
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        if controller === identityPicker { identityPicker = nil }
        if controller === vehiclePresetPicker { vehiclePresetPicker = nil }
        reloadVisibleSettings()
    }
}

extension ReceiverViewController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        if presentationController.presentedViewController === updateSheet {
            if updateSheetAutomatic { AppUpdatePolicy().snooze() }
            updateSheetAutomatic = false
        } else {
            settingsDismissed()
        }
    }
}

extension ReceiverViewController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard let provider = results.first?.itemProvider else {
            picker.dismiss(animated: true)
            return
        }
        let identifier = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
            ?? UTType.image.identifier
        picker.dismiss(animated: true) { [weak self] in
            self?.importVehicleIcon(from: provider, typeIdentifier: identifier)
        }
    }

    private func importVehicleIcon(from provider: NSItemProvider, typeIdentifier: String) {
        importingVehicleIcon = true
        reloadVisibleSettings()
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, _ in
            let png = url.flatMap(Self.vehicleIconPNG(at:))
            DispatchQueue.main.async {
                guard let self else { return }
                self.importingVehicleIcon = false
                defer { self.reloadVisibleSettings() }
                guard let png else {
                    self.alert(CWL("无法读取图片"), CWL("请选择另一张照片再试。"))
                    return
                }
                UserDefaults.standard.set(png, forKey: Self.customVehicleIconKey)
            }
        }
    }
}

#if !targetEnvironment(macCatalyst)
private final class InstrumentQRScannerViewController: UIViewController, DataScannerViewControllerDelegate {
    private let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                    isGuidanceEnabled: true)
    private let handler: (String) -> (() -> Void)?
    private let scannerTitle: String
    private let onUnavailable: () -> Void
    private var finished = false

    init(onRead: @escaping (EasyConnInstrumentQR) -> Void, onUnavailable: @escaping () -> Void) {
        self.handler = { text in
            guard let qr = EasyConnInstrumentQR(text: text) else { return nil }
            return { onRead(qr) }
        }
        self.scannerTitle = CWL("扫码仪表二维码（实验）")
        self.onUnavailable = onUnavailable
        super.init(nibName: nil, bundle: nil)
    }

    init(onLink: @escaping (String) -> Void, onUnavailable: @escaping () -> Void) {
        self.handler = { text in
            guard URL(string: text)?.host?.lowercased() == "github.com" || text.lowercased().hasPrefix("github.com/") else { return nil }
            return { onLink(text) }
        }
        self.scannerTitle = CWL("扫描预设二维码")
        self.onUnavailable = onUnavailable
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = scannerTitle
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancel))
        scanner.delegate = self
        addChild(scanner)
        view.addSubview(scanner.view)
        scanner.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scanner.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scanner.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scanner.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scanner.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        scanner.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !finished else { return }
        do { try scanner.startScanning() }
        catch { finish(onUnavailable) }
    }

    override func viewWillDisappear(_ animated: Bool) {
        scanner.stopScanning()
        super.viewWillDisappear(animated)
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        for item in addedItems {
            guard case .barcode(let barcode) = item, let text = barcode.payloadStringValue,
                  let action = handler(text) else { continue }
            finish(action)
            return
        }
    }

    func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
        finish(onUnavailable)
    }

    @objc private func cancel() { finish() }

    private func finish(_ completion: (() -> Void)? = nil) {
        guard !finished else { return }
        finished = true
        scanner.stopScanning()
        dismiss(animated: true, completion: completion)
    }
}
#endif
