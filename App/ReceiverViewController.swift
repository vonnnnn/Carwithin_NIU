#if os(iOS) && !targetEnvironment(macCatalyst)
import ActivityKit
#endif
import UIKit
import MediaPlayer
import SwiftUI
import Combine
import AVKit
import AVFoundation
#if !targetEnvironment(macCatalyst)
import VisionKit
import Vision
#endif
import Network
import NetworkExtension
import CoreBluetooth
import CoreLocation
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import Security

/// Vehicle/model-scoped manual phone hotspot profile. The password stays in Keychain;
/// a missing Keychain entitlement falls back to this process's memory only.
enum NiuPhoneHotspotStore {
    enum SaveResult: Equatable {
        case saved
        case memoryOnly
        case cleared
        case invalid
        case failed
    }

    private static let lock = NSLock()
    private static var memory: [String: Data] = [:]
    private static var memoryOnlyScopes = Set<String>()

    static let temporaryNotice = CWL("当前签名无法访问钥匙串，热点密码仅在本次 App 运行期间保留，重新启动后需重新输入。")

    private static func query(_ scope: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.carwithin.niu-phone-hotspot",
         kSecAttrAccount as String: scope]
    }

    private static func encode(_ profile: NiuPhoneHotspotProfile) -> Data? {
        try? JSONEncoder().encode(["name": profile.name, "password": profile.password])
    }

    private static func decode(_ data: Data) -> NiuPhoneHotspotProfile? {
        guard let values = try? JSONDecoder().decode([String: String].self, from: data),
              let name = values["name"], let password = values["password"] else { return nil }
        let profile = NiuPhoneHotspotProfile(name: name, password: password)
        return profile.valid ? profile : nil
    }

    static func isTemporary(scope: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return memoryOnlyScopes.contains(scope)
    }

    static func load(scope: String) -> NiuPhoneHotspotProfile? {
        lock.lock()
        let cached = memory[scope]
        lock.unlock()
        if let cached { return decode(cached) }
        var lookup = query(scope)
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return decode(data)
    }

    /// All known scopes (Keychain plus current memory temporary entries); never logs secrets.
    private static func storedScopes() -> [(scope: String, profile: NiuPhoneHotspotProfile, temporary: Bool)] {
        var result: [(String, NiuPhoneHotspotProfile, Bool)] = []
        lock.lock()
        let memoryCopy = memory
        let temporaryScopes = memoryOnlyScopes
        lock.unlock()
        for (scope, data) in memoryCopy {
            if let profile = decode(data) {
                result.append((scope, profile, temporaryScopes.contains(scope)))
            }
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.carwithin.niu-phone-hotspot",
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var raw: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &raw) == errSecSuccess,
           let items = raw as? [[String: Any]] {
            for item in items {
                guard let scope = item[kSecAttrAccount as String] as? String,
                      let data = item[kSecValueData as String] as? Data,
                      let profile = decode(data),
                      !result.contains(where: { $0.0 == scope }) else { continue }
                result.append((scope, profile, false))
            }
        }
        return result
    }

    static func migrateAllToShared() {
        for entry in storedScopes() where entry.profile.valid && !entry.profile.password.isEmpty {
            let ssid = entry.profile.name
            if !WiFiPresetStore.contains(ssid) {
                WiFiPresetStore.upsert(ssid: ssid, channel: 36, isOpen: false, selectAfterSave: false)
            }
            if (try? WiFiCredentials.password(for: ssid)) == nil {
                try? WiFiCredentials.save(entry.profile.password, for: ssid)
            }
        }
    }

    static func syncNamed(_ oldName: String, to profile: NiuPhoneHotspotProfile?, isOpen: Bool) {
        for entry in storedScopes() where entry.profile.name == oldName {
            if isOpen || profile == nil {
                _ = save(scope: entry.scope, profile: nil)
            } else if let profile {
                _ = save(scope: entry.scope, profile: profile)
            }
        }
    }

    static func deleteNamed(_ ssid: String) {
        for entry in storedScopes() where entry.profile.name == ssid {
            _ = save(scope: entry.scope, profile: nil)
        }
    }

    static func save(scope: String, profile: NiuPhoneHotspotProfile?) -> SaveResult {
        guard !scope.isEmpty else { return .failed }
        guard let profile else {
            let status = SecItemDelete(query(scope) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound || status == errSecMissingEntitlement else {
                return .failed
            }
            lock.lock()
            memory.removeValue(forKey: scope)
            memoryOnlyScopes.remove(scope)
            lock.unlock()
            return .cleared
        }
        guard profile.valid, let data = encode(profile) else { return .invalid }
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query(scope) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(scope).merging(attributes) { _, value in value } as CFDictionary, nil)
        }
        if status == errSecSuccess {
            lock.lock()
            memory.removeValue(forKey: scope)
            memoryOnlyScopes.remove(scope)
            lock.unlock()
            return .saved
        }
        if status == errSecMissingEntitlement {
            lock.lock()
            memory[scope] = data
            memoryOnlyScopes.insert(scope)
            lock.unlock()
            return .memoryOnly
        }
        return .failed
    }
}

/// Phone hotspot password field that stays masked by default and offers an inline eye toggle.
/// Reveal state is never persisted and clears when leaving the page, backgrounding, locking or
/// switching vehicle/mode scope.
private final class NiuPhoneHotspotPasswordField: UITextField {
    private static let revealButtonSize = CGSize(width: 32, height: 32)
    private let revealButton = UIButton(type: .system)
    private var isPasswordRevealed = false
    private var backgroundObservers: [NSObjectProtocol] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isSecureTextEntry = true
        revealButton.frame = CGRect(origin: .zero, size: Self.revealButtonSize)
        revealButton.tintColor = .secondaryLabel
        revealButton.addTarget(self, action: #selector(togglePasswordVisibility), for: .touchUpInside)
        rightView = revealButton
        rightViewMode = .always
        updateRevealButton()
        let center = NotificationCenter.default
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            backgroundObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.remaskPassword()
            })
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        backgroundObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    override var isEnabled: Bool {
        didSet {
            if !isEnabled { remaskPassword() }
            updateRevealButton()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { remaskPassword() }
    }

    override func rightViewRect(forBounds bounds: CGRect) -> CGRect {
        let size = Self.revealButtonSize
        let height = min(size.height, bounds.height)
        return CGRect(x: bounds.maxX - size.width - 2, y: bounds.midY - height / 2, width: size.width, height: height)
    }

    override func clearButtonRect(forBounds bounds: CGRect) -> CGRect {
        let defaultRect = super.clearButtonRect(forBounds: bounds)
        guard clearButtonMode != .never else { return defaultRect }
        let eyeRect = rightViewRect(forBounds: bounds)
        let width = max(defaultRect.width, 19)
        let height = min(max(defaultRect.height, 19), bounds.height)
        return CGRect(x: eyeRect.minX - width - 4, y: bounds.midY - height / 2, width: width, height: height)
    }

    func remaskPassword() {
        setPasswordRevealed(false)
    }

    @objc private func togglePasswordVisibility() {
        setPasswordRevealed(!isPasswordRevealed)
    }

    private func setPasswordRevealed(_ revealed: Bool) {
        let shouldReveal = revealed && isEnabled
        guard shouldReveal != isPasswordRevealed else { return }
        isPasswordRevealed = shouldReveal
        applySecureEntry(!shouldReveal)
        updateRevealButton()
    }

    private func applySecureEntry(_ secure: Bool) {
        guard isSecureTextEntry != secure else { return }
        let currentText = text ?? ""
        let wasFirstResponder = isFirstResponder
        let selection = wasFirstResponder ? selectedTextRange : nil
        let startOffset = selection.map { offset(from: beginningOfDocument, to: $0.start) }
        let endOffset = selection.map { offset(from: beginningOfDocument, to: $0.end) }
        isSecureTextEntry = secure
        // Reassigning the unchanged text resets UIKit's secure-entry state without sending
        // editingChanged, then the original selection is restored when editing.
        text = currentText
        guard wasFirstResponder else { return }
        if let startOffset, let endOffset,
           let start = position(from: beginningOfDocument, offset: startOffset),
           let end = position(from: beginningOfDocument, offset: endOffset) {
            selectedTextRange = textRange(from: start, to: end)
        }
    }

    private func updateRevealButton() {
        let symbol = UIImage(systemName: isPasswordRevealed ? "eye.slash" : "eye",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular))
        revealButton.setImage(symbol, for: .normal)
        revealButton.accessibilityLabel = CWL(isPasswordRevealed ? "隐藏热点密码" : "显示热点密码")
        revealButton.accessibilityTraits = .button
        revealButton.isEnabled = isEnabled
        revealButton.tintColor = isEnabled ? .secondaryLabel : .tertiaryLabel
    }
}

private final class NiuSavedWiFiEditDraft {
    let originalSSID: String
    let ssidField = UITextField()
    let passwordField = NiuPhoneHotspotPasswordField()
    let channelField = UITextField()
    let openSwitch = UISwitch()

    init(preset: WiFiPreset) {
        originalSSID = preset.ssid
        ssidField.text = preset.ssid
        ssidField.placeholder = CWL("Wi-Fi 名称")
        ssidField.clearButtonMode = .whileEditing
        passwordField.text = (try? WiFiCredentials.password(for: preset.ssid)) ?? ""
        passwordField.placeholder = preset.isOpen ? CWL("开放网络留空") : CWL("密码")
        passwordField.isSecureTextEntry = true
        passwordField.textContentType = .password
        channelField.text = String(preset.channel)
        channelField.placeholder = "36"
        openSwitch.isOn = preset.isOpen
    }
}


/// v18: 车启动自动投屏。后台扫描小牛蓝牙服务，匹配已选蓝牙预设；
/// 仅在车辆“新出现”（上一扫描周期未见）时触发一次，手动停止后
/// 须车辆消失一个完整周期再出现才重触发，避免停止后立刻自启循环。
/// iOS 限制：App 被用户划掉杀掉后不会被唤醒；后台时加入热点仍可能
/// 需要解锁后点系统确认。
final class NiuCarAutoStartWatcher: NSObject, CBCentralManagerDelegate {
    var onCarAppeared: (() -> Bool)?
    var onLog: ((String) -> Void)?
    private var central: CBCentralManager?
    private var restartTimer: Timer?
    private var seenThisCycle = false
    private var absent = true
    private var paused = false
    private var lastTrigger: Date?
    private var retryTimer: Timer?
    private var retryCount = 0

    func start() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "carwithin.niu.autostart"])
    }
    func setPaused(_ value: Bool) {
        paused = value
        if value { retryTimer?.invalidate(); retryTimer = nil; central?.stopScan() } else { beginScan() }
    }
    /// 手动停止后调用：车辆仍在附近时不重触发。
    func suppressUntilAbsent() {
        absent = false; seenThisCycle = true; retryCount = 0
        retryTimer?.invalidate(); retryTimer = nil
    }
    private func beginScan() {
        guard !paused, let central, central.state == .poweredOn else { return }
        seenThisCycle = false
        let services = NiuBluetoothServiceIdentifier.serviceUUIDs.map { CBUUID(string: $0.uuid) }
        central.scanForPeripherals(withServices: services,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        restartTimer?.invalidate()
        restartTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: false) { [weak self] _ in
            guard let self else { return }
            if !self.seenThisCycle { self.absent = true }
            self.central?.stopScan()
            self.beginScan()
        }
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { beginScan() }
    }
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        onLog?("车启动自动投屏：蓝牙状态已恢复，继续监听车辆")
    }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard let selected = NiuBLEPreset.selected,
              NiuLocalDashboardProfile.hashIdentifier(peripheral.identifier.uuidString) == selected.digest
        else { return }
        seenThisCycle = true
        guard absent, !paused else { return }
        if let lastTrigger, Date().timeIntervalSince(lastTrigger) < 300 { return }
        absent = false
        lastTrigger = Date()
        retryCount = 0
        onLog?("车启动自动投屏：检测到车辆蓝牙，自动启动投屏")
        attemptStart()
    }
    /// v22: 启动没真正开始时 8 秒后直接重试（最多 4 次），不再等 45 秒
    /// 扫描周期——17:04 触发未开始、von 等不及手动启动就是这个空档。
    private func attemptStart() {
        if onCarAppeared?() == true { retryCount = 0; return }
        lastTrigger = nil
        // toggleReceiver 本身会 setPaused(true)，重试不能被这个暂停挡住；
        // 手动停止走 suppressUntilAbsent 取消重试，手动已启动时回调 guard 会拒绝。
        guard retryCount < 4 else {
            absent = true
            onLog?("车启动自动投屏：多次未开始启动，等待车辆再次出现重试")
            return
        }
        retryCount += 1
        onLog?("车启动自动投屏：本次未开始启动，8 秒后自动重试（\(retryCount)/4）")
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            self?.attemptStart()
        }
    }
}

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
    private var activeWiFiForm: UUID?
    /// Wi-Fi form that asked to open this App's Settings; consumed once on the next activation.
    private var settingsReturnWiFiForm: UUID?
    private var fetchingNetwork = false
    /// 全局“自动匹配当前 Wi-Fi”异步令牌；每次触发/取消都使旧回调失效。
    private var globalAutoWiFiRequestToken: UUID?
    private var skipGlobalAutoMatchOnce = false
    private var globalAutoMatchContinuing = false
    /// 手动“使用当前 Wi-Fi”异步令牌；只更新全局选择/显示或预填编辑页，不自动连接或保存密码。
    private var manualCurrentWiFiRequestToken: UUID?
    private let globalLocationKeepAliveSwitch = UISwitch()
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
    private var niuManualJoinRequest: UUID?
    private var niuDashboardJoinTask: Task<Void, Never>?
    private var phoneSearch: Task<String?, Never>?
    private var niuSetup: NiuNetworkSetupAttempt? {
        didSet {
            if niuSetup !== oldValue {
                phoneSearch?.cancel()
                phoneSearch = nil
            }
            if niuSetup == nil {
                niuSetupModel = nil
                niuSetupPreset = nil
            }
        }
    }
    private var niuSetupModel: NiuModelIdentity?
    private var niuSetupPreset: NiuPreset?
    private var niuSetupDiagnostic: NiuWiFiSetupDiagnostic?
    private var niuOutputSessionID: UUID?
    private weak var phoneRetrySource: NiuProjectionSessionCoordinator?
    private var phoneRetryGeneration: UInt32?
    private var pendingPhoneRoute: (scope: String, ip: String, local: String)?
    private let phoneRouteCacheKey = "niu.phone.lastRoute.v1"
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
        var discoveredLocal: String? = nil
        var discoveryDeadline: TimeInterval? = nil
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
        let phoneProfileSnapshot: NiuNetworkProfile?
        let startAfterProvisioning: Bool
        let videoModelIdentity: NiuModelIdentity?
        let videoPreset: NiuPreset
    }
    private enum NiuAutoStartKind {
        case carPlay
        case independent(NiuProjectionSourceMode)
    }
    private struct NiuAutoProvisionContext {
        let token: UUID
        let kind: NiuAutoStartKind
        let fromHome: Bool
        let profile: NiuNetworkProfile?
        let profileScope: String
        var dashboard: NiuDashboardStartSnapshot? = nil
        var recheckDashboard = false
        var recoveringDashboard = false
    }
    private struct NiuDashboardStartSnapshot: Equatable {
        let ssid: String?
        let availability: NiuWiFiJoin.DashboardJoinAvailability
        let password: String?
        let digest: String?
        let vehicle: String?
        let preset: NiuPreset
    }
    private var dashboardPreflightID: UUID?
    private var dashboardRun: NiuAutoProvisionContext?
    @MainActor private final class DashboardRuntime {
        let session: UUID
        let scope: String
        let ssid: String?
        let peer: String?
        let owner: NiuBluetoothViewController?
        let adapter: NiuHotspotAdapter?
        var recovery = NiuDashboardAP.Recovery()
        var pending: NiuDashboardRecoveryRequest?
        var monitor: Task<Void, Never>?
        var sourceWatch: Task<Void, Never>?
        var check: Task<Void, Never>?

        init(session: UUID, scope: String, ssid: String?, peer: String?, owner: NiuBluetoothViewController?) {
            self.session = session
            self.scope = scope
            self.ssid = ssid
            self.peer = peer
            self.owner = owner
            self.adapter = peer.flatMap { owner?.dashboardAdapter(for: $0) }
        }

        var authorizedAdapter: NiuHotspotAdapter? {
            guard let peer, let adapter, owner?.dashboardAdapter(for: peer) === adapter else { return nil }
            return adapter
        }
    }
    private var dashboardRuntime: DashboardRuntime?
    private var dashboardRestart: (scope: String, peer: String, until: TimeInterval)?
    private var dashboardHoldID: UUID?
    private var activeNiuAutoProvisioning: NiuAutoProvisionContext?
    private weak var autoNiuProvisioningPresenter: UIViewController?
    private var autoProvisioningCreatedNavigation = false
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
    private var pendingCarPlayBLEStart: UUID?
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
    private var suppressNiuPhoneAutoProvisioning = false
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
    private static var niuColdStart = NiuColdStart()
    private static let probeAutoStartKey = "experimentalInstrumentAutoStart"
    private var isNiuProjection: Bool { outputMode == .niu || outputMode == .niuBLE }
    private var probeAutoStartEnabled: Bool {
        supportsInstrumentAutoStart && UserDefaults.standard.bool(forKey: Self.probeAutoStartKey)
    }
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
    private let wifiPresetButton = UIButton(type: .system)
    private let blePresetButton = UIButton(type: .system)
    private weak var projectionBluetooth: NiuBluetoothViewController?
    // 小牛独立投屏（独立地图/骑行仪表）与 CarPlay 互斥；默认来源保持 CarPlay。
    private let independentCoordinator = NiuIndependentCoordinator()
    private let independentPanel = NiuIndependentPanelView()
    private weak var independentDetailsController: NiuIndependentProjectionViewController?
    private var independentWifiSessionID: UUID?
    // The user returns from Bluetooth diagnostics to Wi-Fi setup on the same link.
    private var networkBluetooth: NiuBluetoothViewController?
    private var niuRuntimeStatus: NiuOutputRuntimeStatus?
    private var lastNiuRuntimeUIReloadAt: TimeInterval = 0
    private var activeNiuLocalAddress: String?
    private let niuCardStatus = UILabel()
    private var niuCardHelp: UILabel?
    private let niuAddressField = UITextField()
    private let niuPhoneHotspotNameField = UITextField()
    private let niuPhoneHotspotPasswordField = NiuPhoneHotspotPasswordField()
    private let niuPhoneHotspotHintLabel = UILabel()
    private let niuPhoneHotspotStatusLabel = UILabel()
    private var niuPhoneHotspotEditingScope: String?
    private var niuPhoneHotspotPersistedProfile: NiuPhoneHotspotProfile?
    private var niuExpandedPresetMode: NiuWifiLinkMode?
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
    private lazy var niuLocationKeepAlive: NiuBackgroundLocationKeepAlive = {
        let manager = NiuBackgroundLocationKeepAlive()
        manager.onDenied = { [weak self] message in
            DispatchQueue.main.async { self?.handleNiuLocationDenied(message) }
        }
        manager.onAuthorizedAlways = { [weak self] in
            DispatchQueue.main.async { self?.syncNiuLocationKeepAlive() }
        }
        return manager
    }()
    private weak var logFolderPicker: UIDocumentPickerViewController?
    private var autoCurrentWiFiRequestToken: UUID?
    private static let logExportFolderBookmarkKey = "logExportFolderBookmark"
    private static let logExportFolderNameKey = "logExportFolderName"
    private let niuStatus = StatusLabel()
    private func updateNiuStatus(_ message: String) {
        niuStatus.text = message; niuCardStatus.text = message
    }
    private func refreshNiuIdleStatus() {
        guard !running else { return }
        let settings = NiuVideoSettings.load()
        if needsNiuModelSelection {
            updateNiuStatus(CWL("车型未选择，请先选择与仪表匹配的车型预设。"))
            return
        }
        let link = NiuWifiLinkSettings.load()
        let manual = link.target(for: link.mode)
        let transient = manual.isEmpty ? transientNiuAddress(for: link.mode) : nil
        let resolved = link.resolution(for: link.mode, transient: transient)
        let autoDiscover = manual.isEmpty && transient == nil &&
            (link.mode == .phoneHotspot || link.mode == .joinedNetwork)
        let targetText: String
        if let resolved {
            targetText = resolved.value + (transient == nil ? "" : CWL("（仅本次读取）"))
        } else {
            targetText = autoDiscover ? CWL("启动时自动发现") : CWL("未填写仪表 IP")
        }
        var status = CWL("等待启动 CarPlay · {1} · {2} · {3} kbps · 源 {4} · {5} · 仪表 IP：{6}", [
            niuSendSummary(settings), settings.frameRate.summary, String(settings.bitrate / 1000),
            settings.sourceFrameRateSummary, link.mode.title, targetText
        ])
        if let activeCustom = NiuCustomPresetStore.activeRecord() {
            status = activeCustom.payload.name + " · " + status
        }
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
    /// 小牛顶部边距默认 48 px 且仅在原版 320 最小可用区域能容纳时生效（NX 5 寸）；
    /// U3 Pro 默认全屏、原 320 规则自动限制顶部留白为 0；旧尺寸键与其它车型规则不动。
    private var viewAreaInstrumentKey: String? {
        outputMode == .niu ? niuViewAreaVariant : motoplaySettingsKey
    }
    private func loadViewArea(output: Int) -> DisplayViewArea {
        if output == HeadUnitOutput.niu.rawValue {
            let settings = NiuVideoSettings.load()
            return DisplayViewArea.loadNIU(model: settings.model,
                                           resolution: settings.resolution)
        }
        return DisplayViewArea.load(output: output, instrument: viewAreaInstrumentKey)
    }
    private func saveViewArea(_ area: DisplayViewArea, output: Int) {
        if output == HeadUnitOutput.niu.rawValue {
            let settings = NiuVideoSettings.load()
            DisplayViewArea.saveNIU(area, model: settings.model,
                                    resolution: settings.resolution)
        } else {
            area.save(output: output, instrument: viewAreaInstrumentKey)
        }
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
    private var inlineVideoCrop: CGRect?
    private lazy var pictureInPicture = CarPlayPictureInPicture(surface: videoSurface)
    private let keepAlive = BackgroundKeepAlive()
    private let keepAliveSwitch = UISwitch()
    private func choosePhotoModel() {
        let alert = UIAlertController(title: CWL("蓝牙车型预设"), message: nil, preferredStyle: .alert)
        for model in NiuPhotoModel.allCases {
            let name = model.title + (model.needsVerification ? CWL(" · 待验证") : "")
            alert.addAction(UIAlertAction(title: name, style: .default) { [weak self] _ in
                self?.confirmNiuPhotoModel(model) { [weak self] in
                    NiuPhotoModel.current = model
                    NiuProjectionRecommendation.selectedWiFiPreset = false
                    self?.reloadVisibleSettings()
                    self?.warnIfWifiOnly()
                }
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

    private func niuWifiSnapshotModelKey(_ settings: NiuVideoSettings) -> String {
        settings.model?.rawValue ?? settings.preset.rawValue
    }

    /// 老 U3 Pro 快照曾用预设原始键保存（车型身份新增前）；仅 U3 模型回退读取。
    private func niuWifiLegacySnapshotModelKey(_ settings: NiuVideoSettings) -> String? {
        settings.model == .u3Pro2026 ? NiuPreset.u3All2026.rawValue : nil
    }

    private func loadNiuWifiMeasuredSnapshot(settings: NiuVideoSettings, mode: NiuWifiLinkMode,
                                             scope: String) -> NiuWifiSnapshot? {
        if let snap = try? NiuSnapshotCodec.loadWifi(model: niuWifiSnapshotModelKey(settings),
                                                       mode: String(mode.rawValue),
                                                       deviceScope: scope) {
            return snap
        }
        guard let legacy = niuWifiLegacySnapshotModelKey(settings) else { return nil }
        return try? NiuSnapshotCodec.loadWifi(model: legacy, mode: String(mode.rawValue),
                                               deviceScope: scope)
    }

    private func niuWifiSnapshotRows(settings: NiuVideoSettings, mode: NiuWifiLinkMode) -> [SettingsRow] {
        let scope = niuWifiMeasuredDeviceScope()
        let saved = scope.map { loadNiuWifiMeasuredSnapshot(settings: settings, mode: mode,
                                                              scope: $0) != nil } ?? false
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

    private func updateCarPlayHomeStatus() {
        guard running, displayedVideo else { return }
        guard outputMode == .niu else {
            statusLabel.text = CWL("正在显示 CarPlay")
            return
        }
        let link = niuRuntimeStatus?.homeLinkStatus ?? CWL("等待仪表连接")
        statusLabel.text = CWL("本机 CarPlay 已显示 · {1}", [link])
    }

    /// 结构字段变化立即刷新，仅时间变化时节流到 1 秒。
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
        if independentWifiSessionID == nil, previous?.homeLinkStatus != status.homeLinkStatus {
            updateCarPlayHomeStatus()
        }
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
        let start: String
        if settings.transport.nxDirectStartupPolicy == .compatible,
           settings.transport.idleHeartbeatWriteIntervalOverride == 2,
           !settings.strictStart {
            start = CWL("NX 兼容启动")
        } else {
            start = settings.strictStart ? CWL("严格启动确认") : CWL("旧握手")
        }
        let heartbeat: String
        if settings.transport.idleHeartbeatWriteIntervalOverride == 3 {
            let tx = settings.periodicHeartbeat ? CWL("空闲补发开") : CWL("主动心跳关")
            let rx = settings.heartbeatTimeout == .off ? CWL("超时关") : CWL("06/09 超时 8 秒")
            heartbeat = tx + " · " + rx
        } else if !settings.periodicHeartbeat {
            heartbeat = CWL("心跳 关（空闲兼容不生效；原读超时 {1}）", [settings.heartbeatTimeout.title])
        } else if settings.idleHeartbeatCompat {
            let seconds = Int(settings.transport.idleHeartbeatWriteInterval)
            heartbeat = CWL("心跳 空闲兼容（写空闲>{1}秒 / 读空闲>10秒；不并行周期）",
                            [String(seconds)])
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

    private func niuDirectWiFiRepairRows() -> [SettingsRow] {
        [
            .action(NiuDashboardWiFiRepair.title, icon: ("wrench.and.screwdriver", .systemOrange),
                    detail: { [unowned self] in
                        if let reason = NiuDashboardWiFiRepair.blockReason(
                            running: self.running,
                            waitingForNetwork: self.waitingForNetwork,
                            independentCasting: self.independentCoordinator.isCastingIndependent) {
                            return reason
                        }
                        return NiuDashboardWiFiRepair.entryDetail
                    }) { [unowned self] in
                self.showNiuWiFiRepairGuide()
            }
        ]
    }

    private func niuWiFiRepairBlockReason() -> String? {
        NiuDashboardWiFiRepair.blockReason(running: running, waitingForNetwork: waitingForNetwork,
                                           independentCasting: independentCoordinator.isCastingIndependent)
    }

    private func showNiuWiFiRepairGuide() {
        if let reason = niuWiFiRepairBlockReason() {
            statusLabel.text = reason
            updateNiuStatus(reason)
            log("小牛投屏：修复仪表 Wi-Fi 未执行：\(reason)")
            return
        }
        let mode = NiuWifiLinkSettings.load().mode
        let alert = UIAlertController(title: NiuDashboardWiFiRepair.title,
                                      message: NiuDashboardWiFiRepair.firstConfirmationMessage(mode: mode),
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("已停车并停止投屏，继续"), style: .default) { [weak self] _ in
            self?.runAfterNiuAlertDismiss { [weak self] in self?.presentNiuWiFiRepairSteps(mode: mode) }
        })
        (settingsNavigation?.topViewController ?? self).present(alert, animated: true)
    }

    private func beginDashboardRepair(mode: NiuWifiLinkMode) {
        let title = CWL("蓝牙重启仪表（实验）")
        guard canSwitchAccountVehicle, dashboardPreflightID == nil, outputMode == .niu,
              UIApplication.shared.applicationState == .active, selectedNiuLinkMode == mode,
              let navigation = settingsNavigation, navigation.presentedViewController == nil else {
            alert(title, CWL("请先停止投屏和连接，并保持修复页面在前台。"))
            return
        }
        guard let summary = NiuKqiCredentialVault.shared.projectionSummary(),
              let digest = summary.boundPeerDigest, !digest.isEmpty,
              summary.flags["can_bus"] != nil else {
            alert(title, CWL("请先登录并绑定当前车辆蓝牙，刷新车辆总线资料。也可使用官方 App 手动修复。"))
            return
        }
        let selected = NiuBLEPreset.selected
        let model = NiuModelStore.load()
        let gate = NiuProvisioningAssistGate(
            mode: mode, vehicleTitle: niuWLANModelKey, importedVehicleID: nil,
            accountVehicle: summary.label, presetDigest: digest,
            presetName: selected?.name ?? summary.label, wifiBinding: nil,
            boundPeerDigest: digest, targetIsAutomatic: selected == nil)
        // A repair must own a fresh, isolated link. Never reuse a pending AP write.
        if let held = networkBluetooth, held.parent == nil,
           held.presentationMode == .networkProvisioning {
            dashboardHoldID = nil
            networkBluetooth = nil
            held.releaseNetworkSession()
        }
        let occupied = networkBluetooth?.ownsNetworkSession == true ||
            (NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource?.projectionConnectionGeneration ?? 0) > 0
        guard case .connectSelectedDevice = gate.start(
            hasExistingAuthorizedSession: false, busy: occupied, selectedPresetDigest: selected?.digest) else {
            alert(title, gate.state.message)
            return
        }
        let controller = makeNiuBluetoothController(.networkProvisioning)
        controller.retainNetworkOwner = nil
        controller.provisioningGate = gate
        controller.provisioningEnvironmentCurrent = { [weak self, weak controller] in
            guard let self, let controller else { return false }
            return self.settingsNavigation?.topViewController === controller &&
                UIApplication.shared.applicationState == .active && self.canSwitchAccountVehicle &&
                self.dashboardPreflightID == nil && self.outputMode == .niu &&
                self.selectedNiuLinkMode == mode && NiuModelStore.load() == model &&
                NiuBLEPreset.selected?.digest == selected?.digest &&
                NiuKqiCredentialVault.shared.projectionSummary() == summary
        }
        controller.prepareDashboardRepair()
        navigation.pushViewController(controller, animated: true)
    }

    private func niuWiFiRepairSavedNetwork(mode: NiuWifiLinkMode)
        -> (model: NiuModelIdentity?, mode: NiuWifiLinkMode, ssid: String, isOpen: Bool)? {
        guard outputMode == .niu, NiuWifiLinkSettings.load().mode == mode else { return nil }
        let model = NiuVideoSettings.load().model
        let selection = niuAutoJoinSelection(for: mode)
        var candidate: String?
        if case .valid(let ssid) = selection { candidate = ssid }
        guard let candidate,
              let preset = WiFiPresetStore.presets().first(where: { $0.ssid.utf8.elementsEqual(candidate.utf8) })
        else { return nil }
        let passwordValid: Bool
        if preset.isOpen {
            passwordValid = true
        } else if let password = try? WiFiCredentials.password(for: candidate) {
            passwordValid = (8...63).contains(password.utf8.count)
        } else {
            passwordValid = false
        }
        guard let ssid = NiuWiFiRepairReconnect.validSavedSSID(
            mode: mode, selection: selection, presetExists: true,
            isOpen: preset.isOpen, passwordValid: passwordValid) else { return nil }
        return (model: model, mode: mode, ssid: ssid, isOpen: preset.isOpen)
    }

    private func presentNiuWiFiRepairSteps(mode: NiuWifiLinkMode) {
        if let reason = niuWiFiRepairBlockReason() {
            statusLabel.text = reason
            updateNiuStatus(reason)
            log("小牛投屏：修复仪表 Wi-Fi 未执行：\(reason)")
            return
        }
        let text = NiuDashboardWiFiRepair.steps(mode: mode).joined(separator: "\n")
        let alert = UIAlertController(title: CWL("修复仪表 Wi-Fi"), message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("蓝牙重启仪表（实验）"), style: .default) { [weak self] _ in
            self?.runAfterNiuAlertDismiss { [weak self] in self?.beginDashboardRepair(mode: mode) }
        })
        if let saved = niuWiFiRepairSavedNetwork(mode: mode) {
            alert.addAction(UIAlertAction(title: CWL("系统重连已保存网络"), style: .default) { [weak self] _ in
                self?.performNiuWiFiRepairReconnect(expected: saved)
            })
        } else {
            alert.addAction(UIAlertAction(title: CWL("打开 Wi-Fi 预设"), style: .default) { [weak self] _ in
                self?.openNiuWiFiPresetsForRepair()
            })
        }
        alert.addAction(UIAlertAction(title: CWL("重新检查本机地址"), style: .default) { [weak self] _ in
            DispatchQueue.main.async { self?.showNiuLocalInterfaces() }
        })
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        (settingsNavigation?.topViewController ?? self).present(alert, animated: true)
        log("小牛投屏：已显示修复仪表 Wi-Fi 选项，尚未发送重启请求")
    }

    private func openNiuWiFiPresetsForRepair() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.outputMode == .niu, !self.running, !self.waitingForNetwork,
                  niuWiFiRepairBlockReason() == nil else { return }
            if let navigation = self.settingsNavigation {
                navigation.pushViewController(self.presetsPage(), animated: true)
            } else {
                self.revealSettings(wifi: true)
            }
        }
    }

    private func performNiuWiFiRepairReconnect(
        expected: (model: NiuModelIdentity?, mode: NiuWifiLinkMode, ssid: String, isOpen: Bool)
    ) {
        guard niuWiFiRepairBlockReason() == nil,
              outputMode == .niu,
              NiuWifiLinkSettings.load().mode == expected.mode,
              NiuVideoSettings.load().model == expected.model,
              let current = niuWiFiRepairSavedNetwork(mode: expected.mode),
              current.ssid.utf8.elementsEqual(expected.ssid.utf8),
              current.isOpen == expected.isOpen else {
            log("小牛投屏：修复系统重连已取消（车辆、模式、预设或投屏状态变化），未修改凭据")
            DispatchQueue.main.async { [weak self] in
                self?.alert(CWL("系统重连已取消"),
                            CWL("当前车辆、模式、预设或投屏状态已变化，未修改或清除密码与预设。"))
            }
            return
        }
        let config: NEHotspotConfiguration
        if expected.isOpen {
            config = NEHotspotConfiguration(ssid: expected.ssid)
        } else {
            guard let password = try? WiFiCredentials.password(for: expected.ssid),
                  (8...63).contains(password.utf8.count) else {
                log("小牛投屏：修复系统重连未执行（已保存网络缺少可用密码），未修改凭据")
                DispatchQueue.main.async { [weak self] in
                    self?.alert(CWL("无法重连已保存网络"),
                                CWL("当前预设缺少可用密码，请打开 Wi-Fi 预设核对；不会清除密码或预设。"))
                }
                return
            }
            config = NEHotspotConfiguration(ssid: expected.ssid, passphrase: password, isWEP: false)
        }
        // A saved, secured dashboard network must also survive a manual repair.
        config.joinOnce = expected.mode != .instrumentWiFi || expected.isOpen
        statusLabel.text = CWL("正在请求系统重新加入已保存仪表 Wi-Fi（不会自动开始投屏）…")
        log("小牛投屏：已请求系统重新加入当前车型/模式保存的 Wi-Fi 网络；不自动开启投屏、不发送车端指令")
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await NEHotspotConfigurationManager.shared.apply(config)
                guard self.outputMode == .niu, !self.running, !self.waitingForNetwork,
                      NiuWifiLinkSettings.load().mode == expected.mode,
                      NiuVideoSettings.load().model == expected.model else {
                    self.log("小牛投屏：系统重连返回时车辆/模式或投屏状态已变化；未自动开启投屏")
                    return
                }
                self.log("小牛投屏：系统重连请求已提交；未自动开启投屏，未修改或清除密码/预设")
                self.alert(CWL("系统重连已提交"),
                           CWL("请确认 iPhone 当前 Wi-Fi；本应用不会自动开始投屏，可重新检查本机地址后手动启动。"))
            } catch {
                let code = (error as NSError).code
                if code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
                    self.log("小牛投屏：系统报告已关联该网络；未自动开启投屏")
                    self.alert(CWL("系统已关联该网络"),
                               CWL("请核对 iPhone 当前 Wi-Fi 后手动启动；不会自动开始投屏或清除密码与预设。"))
                } else {
                    self.log("小牛投屏：系统重连未完成或已取消（错误码 \(code)），未自动开启投屏")
                    self.alert(CWL("系统重连未完成或已取消"),
                               CWL("可手动加入网络或打开 Wi-Fi 预设核对；未修改或清除密码与预设。"))
                }
            }
        }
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
                        idleHeartbeatCompat: s.idleHeartbeatCompat,
                        p2pCompatibility: s.p2pCompatibility)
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
        if current.model == .u3Pro2026 {
            // U3 Pro 兼容 480×192 与自定义尺寸都保留车型身份和兼容链。
            next.preset = .u3All2026
        } else if current.model == .nxHyper2026 {
            next.preset = .nxHyper2026
        } else if current.model == .nxWindPro2026 {
            next.preset = .niuOS800x480
        } else {
            next.preset = keepsHyperScope ? .nxtHyper260 : .custom // 避免固定预设尺寸覆盖恢复后的尺寸
        }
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
        let mode = NiuWifiLinkSettings.load().mode
        if mode != .instrumentWiFi { next.format = format }
        next.updateInterop(for: mode) {
            $0.checksum = checksum
            $0.strictStart = snap.strictStart
            $0.periodicHeartbeat = snap.periodicHeartbeat
            $0.heartbeatInterval = interval
            $0.heartbeatTimeout = timeout
            $0.responseLogging = snap.responseLogging
            $0.idleHeartbeatCompat = snap.idleHeartbeatCompat
        }
        if let p2pCompatibility = snap.p2pCompatibility {
            next.p2pCompatibility = p2pCompatibility
        }
        // 快照只恢复发送参数；高级投屏选项保持当前车型独立保存，不被覆盖。
        return next
    }

    private func saveNiuWifiMeasuredSnapshot() {
        guard !running else { log("小牛投屏：投屏运行中不可修改实测参数"); return }
        let settings = NiuVideoSettings.load()
        let mode = NiuWifiLinkSettings.load().mode
        let modelKey = niuWifiSnapshotModelKey(settings)
        guard let scope = niuWifiMeasuredDeviceScope() else {
            log("小牛投屏：无法保存实测参数（未绑定当前仪表或导入车辆身份，避免跨设备覆盖）")
            return
        }
        confirmNiuSnapshot(title: CWL("保存实测参数"),
                           message: CWL("仅确认当前车型与当前设备已在实车正常出图后再保存本机实测参数快照。不包含 IP、SSID、密码或设备标识，也不会跨车型、连接方式或设备覆盖。"),
                           action: CWL("确认保存")) { [weak self] in
            guard let self, !self.running,
                  let scope = self.niuWifiMeasuredDeviceScope(),
                  let data = NiuSnapshotCodec.encodeWifi(self.niuWifiSnapshot(from: mode == .instrumentWiFi ? settings.adapted(for: mode) : settings),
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
        guard let scope = niuWifiMeasuredDeviceScope() else {
            log("小牛投屏：无法恢复实测参数（未绑定当前仪表或导入车辆身份）")
            return
        }
        guard let snap = loadNiuWifiMeasuredSnapshot(settings: settings, mode: mode, scope: scope) else {
            log("小牛投屏：无法恢复实测参数（无快照、损坏、版本不符或不属于当前车型/连接方式/设备）")
            return
        }
        confirmNiuSnapshot(title: CWL("恢复实测参数"),
                           message: CWL("将用本机保存的实测参数替换当前发送参数，保留当前网络与车辆身份。"),
                           action: CWL("确认恢复")) { [weak self] in
            guard let self, !self.running, var next = self.applyNiuWifiSnapshot(snap, to: NiuVideoSettings.load()) else {
                self?.log("小牛投屏：实测参数恢复失败，数据超出边界")
                return
            }
            _ = self.commitNiuManualSettings(&next)
            self.log("小牛投屏：已恢复当前车型、连接方式与设备的实测参数")
            self.reloadVisibleSettings()
        }
    }

    private func clearNiuWifiMeasuredSnapshot() {
        guard !running else { log("小牛投屏：投屏运行中不可修改实测参数"); return }
        let settings = NiuVideoSettings.load()
        let mode = NiuWifiLinkSettings.load().mode
        let modelKey = niuWifiSnapshotModelKey(settings)
        guard let scope = niuWifiMeasuredDeviceScope() else {
            log("小牛投屏：未绑定当前设备，未清除其他设备的实测参数")
            return
        }
        confirmNiuSnapshot(title: CWL("清除实测参数"),
                           message: CWL("仅删除当前车型、连接方式与设备的本机快照，不影响当前设置与恢复默认。"),
                           action: CWL("确认清除"), destructive: true) { [weak self] in
            NiuSnapshotCodec.clearWifi(model: modelKey, mode: String(mode.rawValue), deviceScope: scope)
            if let legacy = self?.niuWifiLegacySnapshotModelKey(settings) {
                NiuSnapshotCodec.clearWifi(model: legacy, mode: String(mode.rawValue), deviceScope: scope)
            }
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
        let skipSame = !((defaults.object(forKey: prefix + "repeat") as? Bool) ?? model.repeatsByDefault)
        return NiuBleSnapshot(fields: fields, adaptive: adaptive, adaptiveTransfer: adaptiveTransfer,
                              autoReconnect: autoReconnect, skipSame: skipSame,
                              stretchVideo: (defaults.object(forKey: prefix + "stretchVideo") as? Bool) ?? true,
                              aspectEnabled: defaults.object(forKey: prefix + "aspectEnabled") as? Bool ?? true,
                              aspectX: defaults.object(forKey: prefix + "aspectX") as? Int ?? 100,
                              aspectY: defaults.object(forKey: prefix + "aspectY") as? Int ?? 100)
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
            defaults.set(snap.stretchVideo, forKey: prefix + "stretchVideo")
            defaults.set(snap.aspectEnabled, forKey: prefix + "aspectEnabled")
            defaults.set(snap.aspectX, forKey: prefix + "aspectX")
            defaults.set(snap.aspectY, forKey: prefix + "aspectY")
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
            case .niuBLE: return CWL("小牛蓝牙投屏")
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
    private var stickerPicker: UIDocumentPickerViewController?
    private var processingSticker = false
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
    private var fullscreenExitButton: UIButton?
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
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()
    private var launchedTransportTest = false
    enum ProjectionCommand { case start, stop, widget }
    private var widgetSession = false
    private var widgetPiPOnExit = false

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
    private let carAutoStartWatcher = NiuCarAutoStartWatcher()
    /// v20: 后台车启动自动投屏进行中。配网全链多处前台/UI 门
    /// (applicationState==.active、view.window、present) 在后台会静默
    /// 吞掉启动；此标志为真时只保留车辆/预设/会话安全核验，放行 UI 门。
    private var carBackgroundAutoStart = false
    /// v22: 投屏中途掉线自动恢复进行中。恢复重加入与后台自动启动同理
    /// 放行前台门——17:19 后台掉线时恢复链要求前台、只能等 von 手动。
    private var dashboardRecoveryJoinOK = false
    private var carAutoStartBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var carAutoStartForegroundOK: Bool {
        UIApplication.shared.applicationState == .active || carBackgroundAutoStart || dashboardRecoveryJoinOK
    }
    private func beginCarAutoStartBackgroundTask() {
        guard carAutoStartBackgroundTask == .invalid else { return }
        carAutoStartBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "carwithin.niu.autostart") { [weak self] in
            self?.endCarAutoStartBackgroundTask()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) { [weak self] in
            self?.endCarAutoStartBackgroundTask()
        }
    }
    private func endCarAutoStartBackgroundTask() {
        guard carAutoStartBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(carAutoStartBackgroundTask)
        carAutoStartBackgroundTask = .invalid
    }
    private var wheelMediaTarget: (command: MPRemoteCommand, token: Any, enabled: Bool, id: UUID)?
    private var wheelMediaGate = NiuWheelMediaGate()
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
        Self.niuColdStart.cancel()
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if url.absoluteString == CarPlayLauncher.launchURL.absoluteString {
            log("[桌面小组件] 收到启动或返回请求")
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
        Self.niuColdStart.cancel()
        log("[投屏入口] 收到 \(command)，窗口就绪=\(isViewLoaded && view.window != nil)")
        pendingProjectionCommand = command
        runPendingProjectionCommand()
    }

    func runPendingProjectionCommand() {
        guard isViewLoaded, view.window != nil,
              view.window?.windowScene?.activationState == .foregroundActive,
              let command = pendingProjectionCommand else { return }
        pendingProjectionCommand = nil
        log("[投屏入口] 执行 \(command)，运行中=\(running)，等待网络=\(waitingForNetwork)")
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

    private func endWidgetSession() {
        guard widgetSession else { return }
        widgetSession = false
        widgetPiPOnExit = false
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
        if clearPhase {
            projectionPhase = nil
        }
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
        if !running && !waitingForNetwork { carAutoStartWatcher.setPaused(false) }
        if !running { modeChanged() }
        else { syncNiuLocationKeepAlive() }
        runPendingProjectionCommand()
        requestInitialLocationPermission()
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
                "web": headUnitPage, "log": logPage, "debug": diagnosticsPage, "lab": diagnosticsPage, "about": aboutPage,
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
        carAutoStartWatcher.onLog = { [weak self] in self?.log($0) }
        carAutoStartWatcher.onCarAppeared = { [weak self] in
            guard let self else { return false }
            // v22: 重试期间已手动启动视为达成，不再空重试。
            if self.running || self.waitingForNetwork { return true }
            guard self.outputMode == .niu else {
                self.log("车启动自动投屏：未开始，当前输出模式不是小牛（\(self.outputMode)）")
                return false
            }
            self.instrumentAutoStartSuppressed = nil
            self.modeControl.selectedSegmentIndex = 1
            self.modeChanged()
            // v20: 后台触发也要完整走启动流程，不等回前台手动点开始。
            self.carBackgroundAutoStart = true
            self.beginCarAutoStartBackgroundTask()
            self.log("车启动自动投屏：后台完整启动（前台=\(UIApplication.shared.applicationState == .active)），加入热点系统确认弹窗仍可能需点「加入」")
            self.toggleReceiver()
            let started = self.running || self.waitingForNetwork ||
                self.activeNiuAutoProvisioning != nil || self.dashboardPreflightID != nil ||
                self.pendingNiuProvisioning != nil || self.niuSetup != nil ||
                self.independentCoordinator.isCastingIndependent ||
                self.independentCoordinator.isPreviewOnly ||
                self.globalAutoWiFiRequestToken != nil
            if !started {
                // v22: 把未开始时的状态打进日志，下次能直接看出卡在哪道门。
                self.log("车启动自动投屏：未开始状态 running=\(self.running) waiting=\(self.waitingForNetwork) output=\(self.outputMode) source=\(NiuIndependentSettings.sourceMode()) independent=\(self.independentCoordinator.isCastingIndependent) locked=\(self.homePresetShortcutsLocked) modelSelection=\(self.needsNiuModelSelection) identity=\(self.identity != nil)")
                self.carBackgroundAutoStart = false
                self.endCarAutoStartBackgroundTask()
            }
            return started
        }
        carAutoStartWatcher.start()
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
        WiFiPresetStore.restoreAfterReinstall()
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
        let heroIcon = UIImageView(image: UIImage(named: "ride_cast"))
        heroIcon.layer.cornerRadius = 11
        heroIcon.layer.cornerCurve = .continuous
        heroIcon.clipsToBounds = true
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
        blePresetButton.addAction(UIAction { [weak self] _ in
            guard let self, !self.homePresetShortcutsLocked else { return }
            self.openNiuBluetooth(.presets)
        }, for: .touchUpInside)
        wifiPresetButton.contentHorizontalAlignment = .leading
        wifiPresetButton.titleLabel?.numberOfLines = 0
        wifiPresetButton.titleLabel?.lineBreakMode = .byWordWrapping
        wifiPresetButton.titleLabel?.font = .preferredFont(forTextStyle: .body)
        wifiPresetButton.titleLabel?.adjustsFontForContentSizeCategory = true
        wifiPresetButton.accessibilityHint = CWL("打开 Wi-Fi 预设")
        wifiPresetButton.isHidden = true
        wifiPresetButton.addAction(UIAction { [weak self] _ in
            guard let self, !self.homePresetShortcutsLocked else { return }
            self.openHomeWiFiPresets()
        }, for: .touchUpInside)
        heroStack.addArrangedSubview(wifiPresetButton)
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

        niuCardHelp = configureConnectionCard(niuCard, title: CWL("小牛 Wi-Fi 投屏"), symbol: "niu_nxt_hyper", color: .label,
            instructions: niuConnectionInstructions(NiuWifiLinkSettings.load().mode),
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
            instructions: CWL("停车后在「蓝牙预设」选择仪表。启动投屏时自动连接，授权成功且画面就绪后自动连续发送。可在首页刷新画面或停止发送。"),
            status: niuBLECardStatus)
        bleRefreshButton.configuration = .tinted()
        bleRefreshButton.configuration?.title = CWL("刷新画面")
        bleRefreshButton.addAction(UIAction { [weak self] _ in
            self?.projectionBluetooth?.refreshOutput()
        }, for: .touchUpInside)
        let bleSettings = UIButton(type: .system)
        bleSettings.configuration = .tinted()
        bleSettings.configuration?.title = CWL("连接设置")
        bleSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        niuBLECard.addArrangedSubview(bleSettings)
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
        receiver.onControlVerified = { [weak self] in
            guard let self else { return }
            self.sameDevice.didVerifyControl()
            if self.pendingCarPlayBLEStart != nil { self.clearStartupHint() }
        }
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
                    self.displayedVideo = true
                    self.refreshWheelMediaCommand()
                    self.updateCarPlayHomeStatus()
                    self.clearStartupHint()
                    self.networkStartupTask?.cancel()
                    self.networkStartupTask = nil
                    self.videoActions.isHidden = false; self.controlBar.isHidden = false
                    self.hondaMirrorButton.isHidden = self.outputMode != .sundiroNS125LA
                    self.pictureInPictureButton.isHidden = self.pausesLocalPreviewWhenInactive
                    self.log(CWL("视频已送入本机显示层"))
                    self.startCarPlayBLEIfReady()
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
        log("Git " + (Bundle.main.object(forInfoDictionaryKey: "CarWithinGitCommit") as? String ?? "local"))
        #endif
        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        refreshBoundVehicle()
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foregrounded), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(airPlayAudioRouteChanged),
            name: AVAudioSession.routeChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(niuOutputDiagnosticEvent(_:)),
            name: NiuOutput.diagnosticNotification, object: nil)
        updateTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.logInstrumentFootprint()
            self?.logIndependentMapDiagnosticIfNeeded()
            self?.checkForUpdates(manual: false)
            self?.checkForVehiclePresetUpdates()
        }
    }
    deinit {
        if let target = wheelMediaTarget {
            target.command.removeTarget(target.token)
            target.command.isEnabled = target.enabled
        }
        independentCoordinator.stop(reason: nil)
        fullscreenFadeTimer?.invalidate()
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
    private func saveCurrentWiFiPreset(selectAfterSave: Bool = true) -> Bool {
        let ssid = (ssidField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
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
            WiFiPresetStore.upsert(ssid: ssid, channel: channel, isOpen: openNetworkSwitch.isOn,
                                   selectAfterSave: selectAfterSave)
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
        if outputMode == .niuBLE {
            let source = NiuPhotoCanvas.sourceSize(for: NiuPhotoModel.current)
            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
            return DisplayPlan(width: source.width, height: source.height, fps: 30, codec: .h264, iconWidthMM: icon)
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
        let width = CGFloat(plan.width) * (inlineVideoCrop?.width ?? 1)
        let height = CGFloat(plan.height) * (inlineVideoCrop?.height ?? 1)
        videoHeight.isActive = false
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                           multiplier: height / width)
        videoHeight.priority = .defaultLow
        videoHeight.isActive = true
    }
    @objc private func keepAliveChanged() {
        UserDefaults.standard.set(keepAliveSwitch.isOn, forKey: "backgroundKeepAlive")
        if independentCoordinator.isCastingIndependent {
            syncIndependentBackgroundPolicy()
            if !keepAliveSwitch.isOn { keepAlive.stop() }
            return
        }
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
        ensureInstrumentAutoStartTimer()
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
            config.niuPhoneStartup = phoneStartup(for: link.mode)
            config.niuLinkTarget = oneShot ?? link.resolution(
                for: link.mode, transient: transientNiuAddress(for: link.mode))?.value ?? ""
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

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.view.setNeedsLayout()
            self?.view.layoutIfNeeded()
            self?.videoSurface.setNeedsLayout()
        }, completion: nil)
    }

    override func accessibilityPerformEscape() -> Bool {
        if fullscreenContainer != nil {
            hideFullscreen()
            return true
        }
        return super.accessibilityPerformEscape()
    }
    @objc private func showFullscreen() {
        guard displayedVideo, fullscreenContainer == nil else { return }
        view.endEditing(true)
        videoSurface.previewCrop = nil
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
        addFullscreenExitButton(to: container)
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
        var configuration = UIButton.Configuration.filled()
        configuration.title = CWL("退出全屏")
        configuration.image = UIImage(systemName: "arrow.down.right.and.arrow.up.left",
                                      withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
        configuration.imagePadding = 6
        configuration.baseForegroundColor = .white
        configuration.background.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        configuration.background.cornerRadius = 22
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12)
        exit.configuration = configuration
        exit.tintColor = .white
        exit.layer.shadowColor = UIColor.black.cgColor
        exit.layer.shadowOpacity = 0.65
        exit.layer.shadowRadius = 3
        exit.layer.shadowOffset = .zero
        exit.accessibilityLabel = CWL("退出全屏")
        exit.accessibilityHint = CWL("返回普通投屏界面")
        exit.addTarget(self, action: #selector(hideFullscreen), for: .touchUpInside)
        exit.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(exit)

        let constraints = [
            exit.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            exit.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            exit.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 8),
            exit.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            exit.trailingAnchor.constraint(lessThanOrEqualTo: container.safeAreaLayoutGuide.trailingAnchor, constant: -8)]
        NSLayoutConstraint.activate(constraints)
        fullscreenConstraints += constraints
        fullscreenExitButton = exit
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
            guard let self else { return }
            self.fullscreenFadeTimer = nil
            guard let exit, exit.superview != nil else { return }
            UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit.alpha = 0.3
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
        videoSurface.previewCrop = inlineVideoCrop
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
        guard activeWiFiForm == nil else { return }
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
        if independentCoordinator.isCastingIndependent && independentCoordinator.channel == .ble {
            if detachIndependentOutputIfPreviewVisible() {
                updateIndependentPanelState()
            } else {
                independentCoordinator.stop(reason: nil)
            }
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

    private func startCarPlayBLEIfReady() {
        guard let pending = pendingCarPlayBLEStart, pending == localStartupID,
              running, outputMode == .niuBLE, displayedVideo,
              UIApplication.shared.applicationState == .active, presentedViewController == nil else { return }
        pendingCarPlayBLEStart = nil
        guard NiuBLEPreset.selected != nil else {
            log(CWL("蓝牙投屏：CarPlay 画面已就绪，请先选择蓝牙预设"))
            return
        }
        log(CWL("蓝牙投屏：CarPlay 首帧已就绪，开始匹配预设仪表"))
        openNiuBluetooth(.projectionExperiment)
    }

    private func startBLEStatsTimer() {
        guard bleStatsTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                self?.startCarPlayBLEIfReady()
                self?.refreshBLEStats()
            }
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
        let independentBLE = independentCoordinator.isCastingIndependent && independentCoordinator.channel == .ble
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

    private var homePresetShortcutsLocked: Bool {
        // Local map/dashboard previews are read-only and must not block Wi-Fi settings or start.
        running || waitingForNetwork || independentCoordinator.isCastingIndependent
    }

    private func updateHomePresetShortcutLock() {
        let locked = homePresetShortcutsLocked
        wifiPresetButton.isEnabled = !locked
        blePresetButton.isEnabled = !locked
        niuPhoneHotspotPasswordField.isEnabled = !locked
    }

    private var niuPhoneHotspotScope: String {
        let settings = NiuVideoSettings.load()
        let modelKey = settings.model?.rawValue ?? settings.preset.rawValue
        return modelKey + "\u{1F}" + (importedVehicle?.id ?? "native")
    }

    private func currentNiuPhoneHotspotProfile() -> NiuPhoneHotspotProfile? {
        let profile = NiuPhoneHotspotStore.load(scope: niuPhoneHotspotScope)
        return profile?.valid == true ? profile : nil
    }

    private func currentNiuPhoneNetworkProfile() -> NiuNetworkProfile? {
        currentNiuPhoneHotspotProfile()?.networkProfile
    }

    private func configureNiuPhoneHotspotControls() {
        for field in [niuPhoneHotspotNameField, niuPhoneHotspotPasswordField] {
            field.borderStyle = .none
            field.textAlignment = .right
            field.clearButtonMode = .whileEditing
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
            field.smartQuotesType = .no
            field.smartDashesType = .no
            field.spellCheckingType = .no
            field.textColor = .secondaryLabel
            field.addTarget(self, action: #selector(niuPhoneHotspotFieldsChanged), for: .editingChanged)
        }
        niuPhoneHotspotNameField.accessibilityLabel = CWL("热点名称")
        niuPhoneHotspotNameField.placeholder = CWL("例如另一部手机的热点")
        niuPhoneHotspotPasswordField.accessibilityLabel = CWL("热点密码")
        niuPhoneHotspotPasswordField.placeholder = CWL("8–63 位 WPA2 密码")
        niuPhoneHotspotPasswordField.isSecureTextEntry = true
        niuPhoneHotspotPasswordField.textContentType = .password
        for label in [niuPhoneHotspotHintLabel, niuPhoneHotspotStatusLabel] {
            label.font = .preferredFont(forTextStyle: .footnote)
            label.textColor = .secondaryLabel
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
        }
        niuPhoneHotspotHintLabel.text = CWL("先让 iPhone 连接外部 Wi-Fi，再填写同一热点的名称和密码。")
        niuPhoneHotspotStatusLabel.isHidden = true
    }

    private func syncNiuPhoneHotspotFieldsIfNeeded() {
        let scope = niuPhoneHotspotScope
        guard niuPhoneHotspotEditingScope != scope else { return }
        niuPhoneHotspotEditingScope = scope
        niuPhoneHotspotPasswordField.remaskPassword()
        let loaded = NiuPhoneHotspotStore.load(scope: scope)
        niuPhoneHotspotPersistedProfile = loaded
        niuPhoneHotspotNameField.text = loaded?.name ?? ""
        niuPhoneHotspotPasswordField.text = loaded?.password ?? ""
        updateNiuPhoneHotspotStatus(loaded == nil ? "" : (NiuPhoneHotspotStore.isTemporary(scope: scope) ? NiuPhoneHotspotStore.temporaryNotice : ""))
    }

    private func updateNiuPhoneHotspotStatus(_ message: String) {
        niuPhoneHotspotStatusLabel.text = message
        niuPhoneHotspotStatusLabel.isHidden = message.isEmpty
        niuPhoneHotspotStatusLabel.textColor = NiuPhoneHotspotStore.isTemporary(scope: niuPhoneHotspotScope)
            ? .systemOrange : .secondaryLabel
    }

    @objc private func niuPhoneHotspotFieldsChanged() {
        guard !homePresetShortcutsLocked, niuPhoneHotspotEditingScope == niuPhoneHotspotScope else { return }
        let name = niuPhoneHotspotNameField.text ?? ""
        let password = niuPhoneHotspotPasswordField.text ?? ""
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && password.isEmpty {
            let cleared = NiuPhoneHotspotStore.save(scope: niuPhoneHotspotScope, profile: nil)
            if cleared == .failed {
                updateNiuPhoneHotspotStatus(CWL("无法清除已保存的热点信息，请重试。"))
            } else {
                niuPhoneHotspotPersistedProfile = nil
                updateNiuPhoneHotspotStatus("")
            }
            refreshNetworkSummary()
            return
        }
        let profile = NiuPhoneHotspotProfile(name: name, password: password)
        guard profile.valid else {
            // Never keep a stale valid profile hidden behind currently invalid input.
            let cleared = NiuPhoneHotspotStore.save(scope: niuPhoneHotspotScope, profile: nil)
            niuPhoneHotspotPersistedProfile = nil
            updateNiuPhoneHotspotStatus(cleared == .failed
                ? CWL("无法清除已保存的热点信息，请重试。")
                : CWL("名称需 1–32 字节，WPA2 密码需 8–63 个可打印 ASCII 字符；未保存。"))
            refreshNetworkSummary()
            return
        }
        switch NiuPhoneHotspotStore.save(scope: niuPhoneHotspotScope, profile: profile) {
        case .saved:
            niuPhoneHotspotPersistedProfile = profile
            updateNiuPhoneHotspotStatus("")
        case .memoryOnly:
            niuPhoneHotspotPersistedProfile = profile
            updateNiuPhoneHotspotStatus(NiuPhoneHotspotStore.temporaryNotice)
        case .invalid:
            updateNiuPhoneHotspotStatus(CWL("名称或密码不符合要求；未保存。"))
        case .failed, .cleared:
            updateNiuPhoneHotspotStatus(CWL("无法保存热点信息，密码未写入本机存储。"))
        }
        refreshNetworkSummary()
    }

    private func homeWiFiPresetSelection() -> String {
        if outputMode == .niu {
            let mode = NiuWifiLinkSettings.load().mode
            let scopedSSID: String?
            if mode == .phoneHotspot {
                scopedSSID = currentNiuPhoneHotspotProfile()?.name
            } else if case .valid(let ssid) = niuAutoJoinSelection(for: mode) {
                scopedSSID = ssid
            } else {
                scopedSSID = nil
            }
            return NiuHomeWiFiPresetSummary.selection(mode: mode, scopedSSID: scopedSSID,
                                                       selectedPresetSSID: nil)
        }
        return NiuHomeWiFiPresetSummary.genericSelection(savedSSID: WiFiPresetStore.selected()?.ssid)
    }

    private func openHomeWiFiPresets() {
        guard !homePresetShortcutsLocked else { return }
        if settingsNavigation == nil { revealSettings() }
        guard let navigation = settingsNavigation else { return }
        let controller = presetsPage()
        controller.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            self.settingsNavigation?.view.endEditing(true)
            self.settingsNavigation?.dismiss(animated: true) { [weak self] in self?.settingsDismissed() }
        })
        navigation.pushViewController(controller, animated: true)
    }

    private func niuConnectionInstructions(_ mode: NiuWifiLinkMode) -> String {
        switch mode {
        case .phoneHotspot:
            return CWL("让 iPhone 和仪表连接同一个外部 Wi-Fi。获取仪表地址后将连接 TCP 11119。")
        case .instrumentWiFi:
            if NiuDashboardAP.selected() {
                return CWL("启动投屏时自动请求仪表开启热点，并连接已绑定的仪表 Wi-Fi。")
            }
            return CWL("请连接仪表 Wi-Fi。仪表 IP 手填优先，留空使用 192.168.1.1。TCP 11119。")
        case .joinedNetwork:
            return CWL("请让 iPhone 和仪表加入同一网络，再连接仪表 TCP 11119。")
        case .wifiDirectP2P:
            return CWL("请先确认仪表和手机支持直连，并在连接设置中核对当前网络。")
        }
    }

    private func refreshNetworkSummary() {
        niuCardHelp?.text = niuConnectionInstructions(NiuWifiLinkSettings.load().mode)
        refreshNiuBLECard()
        let local = modeControl.selectedSegmentIndex == 1
        let remote = modeControl.selectedSegmentIndex == 2
        let bluetoothCarPlay = local && outputMode == .niuBLE && NiuIndependentSettings.sourceMode() == .carPlay
        let hideWiFi = local && outputMode == .niuBLE && !bluetoothCarPlay
        let showPresetShortcut = !hideWiFi && (outputMode == .niu || needsNetworkDetails)
        connectionHelp.isHidden = hideWiFi
        wifiPresetButton.isHidden = !showPresetShortcut
        blePresetButton.isHidden = outputMode == .niu && NiuWifiLinkSettings.load().mode == .instrumentWiFi && !NiuDashboardAP.selected()
        networkSummary.isHidden = hideWiFi || showPresetShortcut
        updateHomePresetShortcutLock()
        if bluetoothCarPlay {
            connectionHelp.text = CWL("请先让 iPhone 连接外部 Wi-Fi，再选择同名预设。仪表通过蓝牙接收画面，无需连接 Wi-Fi。")
        } else if outputMode == .niu {
            switch NiuWifiLinkSettings.load().mode {
            case .phoneHotspot:
                connectionHelp.text = CWL("先让 iPhone 连接外部 Wi-Fi，在「Wi-Fi 预设」选择同名网络。启动时通过蓝牙让仪表加入该热点。")
            case .instrumentWiFi:
                connectionHelp.text = NiuDashboardAP.selected()
                    ? Self.dashboardJoinHint
                    : CWL("先在系统设置加入仪表 Wi-Fi，再在 CarWithin 选择对应预设。")
            case .joinedNetwork:
                connectionHelp.text = CWL("请先让手机加入目标 Wi-Fi，再在 CarWithin 选择对应预设。")
            case .wifiDirectP2P: connectionHelp.text = CWL("请先连接仪表 Wi-Fi。")
            }
        } else if !hideWiFi {
            connectionHelp.text = remote
                ? CWL("让 iPhone 和 iPad 连接同一个 Wi-Fi。")
                : local ? CWL("先在系统设置连接 Wi-Fi，再在 CarWithin 选择对应预设。")
                : CWL("先启动此接收屏，再从另一台 iPhone 发起连接。")
        }
        if hideWiFi {
            networkSummary.text = nil
            wifiPresetButton.setTitle(nil, for: .normal)
            wifiPresetButton.accessibilityLabel = nil
            wifiPresetButton.accessibilityValue = nil
            return
        }
        if showPresetShortcut {
            let selection = outputMode == .niu && NiuDashboardAP.selected()
                ? NiuDashboardAP.title + " · " + niuJoinSelectionDetail(for: .instrumentWiFi)
                : homeWiFiPresetSelection()
            let shortcut = NiuHomeWiFiPresetSummary.shortcut(selection: selection, bluetoothCarPlay: bluetoothCarPlay)
            wifiPresetButton.setTitle(shortcut, for: .normal)
            wifiPresetButton.accessibilityLabel = bluetoothCarPlay ? CWL("外部 Wi-Fi") : CWL("Wi-Fi 预设")
            wifiPresetButton.accessibilityHint = CWL("打开 Wi-Fi 预设")
            wifiPresetButton.accessibilityValue = selection
            networkSummary.text = nil
        } else {
            wifiPresetButton.setTitle(nil, for: .normal)
            wifiPresetButton.accessibilityLabel = nil
            wifiPresetButton.accessibilityValue = nil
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
    private func requestInitialLocationPermission() {
        guard viewIfLoaded?.window != nil, UIApplication.shared.applicationState == .active,
              presentedViewController == nil, !awaitingNetworkPermission else { return }
        #if DEBUG
        guard !ProcessInfo.processInfo.arguments.contains(where: {
            $0.hasPrefix("--test-") || $0 == "--open-settings"
        }) else { return }
        #endif
        if NiuGlobalBackgroundLocationPolicy.isEnabled() {
            niuLocationKeepAlive.requestIfNeeded()
        } else if locationManager.authorizationStatus == .notDetermined {
            // SSID lookup needs foreground access only.
            locationManager.requestWhenInUseAuthorization()
        }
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
        guard Self.dashboardProfile?.info != false else {
            if requestPermission {
                passwordStatus.text = Self.manualSSIDHint
                reloadVisibleSettings()
                if manualRequest { alert(CWL("请手动填写 Wi-Fi 名称"), Self.manualSSIDHint) }
            }
            return
        }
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
    private func saveSettings(_ config: ReceiverConfiguration, persistWiFi: Bool = true) -> Bool {
        // Personal Hotspot is scoped to the vehicle. Never copy it into the ordinary WLAN store.
        let saveWiFi = persistWiFi && needsNetworkDetails && !config.usesBLELocalSession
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

    /// Read the same saved vehicle flags as 小牛账号. This never blocks BLE Wi-Fi setup.
    @discardableResult
    private func warnIfWifiOnly() -> Bool {
        let flags = NiuKqiCredentialVault.shared.projectionSummary()?.flags ?? [:]
        guard let message = NiuProjectionRecommendation.bluetoothImageWarning(
            flags, wifiPreset: NiuProjectionRecommendation.selectedWiFiPreset) else { return false }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.viewIfLoaded?.window != nil else { return }
            var presenter: UIViewController = self
            while let child = presenter.presentedViewController, !child.isBeingDismissed { presenter = child }
            guard !(presenter is UIAlertController) else { return }
            let notice = UIAlertController(title: CWL("小牛蓝牙投屏"), message: message, preferredStyle: .alert)
            notice.addAction(UIAlertAction(title: CWL("知道了"), style: .default))
            if let transition = presenter.transitionCoordinator {
                transition.animate(alongsideTransition: nil) { _ in presenter.present(notice, animated: true) }
            } else {
                presenter.present(notice, animated: true)
            }
        }
        return true
    }

    private var needsNiuModelSelection: Bool {
        outputMode == .niu && NiuPresetStore.needsFirstSelection() && NiuCustomPresetStore.activeRecord() == nil
    }

    private func openNiuModelSelectionIfNeeded() -> Bool {
        guard modeControl.selectedSegmentIndex == 1, needsNiuModelSelection else { return false }
        if let navigation = settingsNavigation {
            navigation.pushViewController(niuModelPresetsPage(), animated: true)
        } else if presentedViewController == nil {
            revealSettings(niuModels: true)
        }
        return true
    }

    private var hasExternalCarPlayWiFi: Bool {
        guard let address = ReceiverConfiguration.wifiIPv4Address() else { return false }
        return ReceiverConfiguration.isBindable(address)
    }

    private func showExternalWiFiRequired() {
        let presenter: UIViewController = settingsNavigation ?? self
        guard presenter.presentedViewController == nil else { return }
        let notice = UIAlertController(title: CWL("启动本机 CarPlay"),
            message: CWL("由于 CarPlay 本身的限制，CarPlay 启动必须依赖外部 Wi-Fi（不支持本机热点），请在 Wi-Fi 预设中连接外部 Wi-Fi。"),
            preferredStyle: .alert)
        notice.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        notice.addAction(UIAlertAction(title: CWL("去 Wi-Fi 预设"), style: .default) { [weak self] _ in
            self?.openHomeWiFiPresets()
        })
        presenter.present(notice, animated: true)
    }

    func startNiuOnFirstActivation() {
        // Let pending URL, widget and App Intent commands take precedence over a plain launch.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isViewLoaded else { return }
            guard Self.niuColdStart.pending else { return }
            let blocked: String?
            if self.view.window?.windowScene?.activationState != .foregroundActive {
                blocked = "窗口未激活"
            } else if self.presentedViewController != nil || self.pendingProjectionCommand != nil {
                blocked = "有弹窗或待执行的投屏操作"
            } else if self.needsNiuModelSelection {
                blocked = "尚未选择车型预设"
            } else if self.homePresetShortcutsLocked || self.activeNiuAutoProvisioning != nil ||
                        self.dashboardPreflightID != nil || self.niuSetup != nil ||
                        self.pendingNiuProvisioning != nil || self.globalAutoMatchContinuing {
                blocked = "投屏或配网正在进行"
            } else {
                blocked = nil
            }
            let localMode = self.modeControl.selectedSegmentIndex == 1
            guard let source = Self.niuColdStart.consume(
                niuOutput: self.isNiuProjection, localMode: localMode, ready: blocked == nil
            ) else {
                if self.isNiuProjection && UserDefaults.standard.bool(forKey: NiuColdStart.preferenceKey) {
                    self.log("自动启动已跳过：" + (blocked ?? "未选择本机模式"))
                }
                return
            }
            guard source.isIndependent || self.identity != nil else {
                self.log("自动启动已跳过：尚未导入有效的 MFi 身份")
                return
            }
            let needsBluetooth = self.outputMode == .niuBLE || NiuDashboardAP.selected() ||
                NiuWifiLinkSettings.load().mode == .phoneHotspot
            if needsBluetooth && NiuBLEPreset.selected == nil {
                self.statusLabel.text = CWL("请先选择蓝牙预设")
                self.log("自动启动已跳过：请先选择蓝牙预设")
                return
            }
            self.log("自动启动：按已选小牛预设\(source.startButtonTitle)")
            if source.isIndependent {
                self.startIndependentProjection(mode: source)
            } else {
                self.toggleReceiver()
            }
        }
    }

    @objc private func toggleReceiver() {
        Self.niuColdStart.cancel()
        if running || waitingForNetwork { stop(holdDashboard: true); return }
        carAutoStartWatcher.setPaused(true)
        if openNiuModelSelectionIfNeeded() { return }
        if modeControl.selectedSegmentIndex == 1, outputMode == .niuBLE, warnIfWifiOnly() { return }
        if beginGlobalAutoMatchCurrentWiFiIfNeeded(onReady: { [weak self] in self?.toggleReceiver() }) { return }
        if modeControl.selectedSegmentIndex == 1,
           (outputMode == .niu || outputMode == .niuBLE),
           NiuIndependentSettings.sourceMode().isIndependent {
            startIndependentProjection(mode: NiuIndependentSettings.sourceMode(), allowGlobalAutoMatch: false)
            return
        }
        if beginDashboardStartIfNeeded(kind: .carPlay) { return }
        // Independent sources have already returned. Check before starting BLE or provisioning the dashboard.
        if modeControl.selectedSegmentIndex == 1,
           outputMode == .niuBLE || (outputMode == .niu && NiuWifiLinkSettings.load().mode == .phoneHotspot),
           !hasExternalCarPlayWiFi {
            showExternalWiFiRequired()
            return
        }
        if modeControl.selectedSegmentIndex == 1, outputMode == .niu,
           NiuWifiLinkSettings.load().mode == .phoneHotspot,
           beginNiuPhoneHotspotAutoProvisioningIfNeeded(kind: .carPlay) {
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
        // BLE models share the local CarPlay preset. Never provision the instrument with this network.
        let blePreset = localBLE ? WiFiPresetStore.selected() : nil
        if let blePreset, let bleAddress, bleAddress == ReceiverConfiguration.wifiIPv4Address() {
            applyWiFiPreset(blePreset)
        }
        let omitWiFi = localBLE && (blePreset == nil || bleAddress == nil || bleAddress != ReceiverConfiguration.wifiIPv4Address()
            || (ssidField.text ?? "").isEmpty || (!openNetworkSwitch.isOn && (passwordField.text ?? "").isEmpty))
        let localHotspot = modeControl.selectedSegmentIndex == 1 && outputMode == .niu &&
            NiuWifiLinkSettings.load().mode == .phoneHotspot
        let phoneProfile = localHotspot ? currentNiuPhoneHotspotProfile() : nil
        if localHotspot && phoneProfile == nil {
            failActiveNiuSetupDiagnostic(token: activeNiuSetupDiagnosticToken(), stage: .firstFrame,
                                         detail: "未载入当前车辆的手机热点资料")
            stopVehicleProjection()
            statusLabel.text = CWL("请先在 Wi-Fi 预设的「外部 Wi-Fi（手机连外部热点）」填写热点名称和密码；开始投屏时会自动配网。")
            return
        }
        let channel: UInt8 = omitWiFi || localHotspot ? 36 : (UInt8(channelField.text ?? "") ?? 36)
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
        // The preset is only local CarPlay configuration. The phone stays on its current network.
        if outputMode == .niu, modeControl.selectedSegmentIndex == 1, identity != nil,
           NiuWifiLinkSettings.load().mode == .instrumentWiFi,
           case .valid(let ssid) = niuAutoJoinSelection(for: .instrumentWiFi),
           let preset = WiFiPresetStore.preset(matchingSSID: ssid) {
            applyWiFiPreset(preset)
        }
        if outputMode == .niu, modeControl.selectedSegmentIndex == 1,
           let token = activeNiuSetupDiagnosticToken() {
            updateNiuSetupDiagnostic(token: token) { diagnostic in
                diagnostic.awaitingLocalAddress(at: ProcessInfo.processInfo.systemUptime)
            }
        }
        let requiresWiFiCredentials = needsNetworkDetails && !omitWiFi
        let ssid = phoneProfile?.name ?? (omitWiFi ? "" : (ssidField.text ?? ""))
        let password = phoneProfile?.password ??
            (!requiresWiFiCredentials || openNetworkSwitch.isOn ? "" : (passwordField.text ?? ""))
        guard !requiresWiFiCredentials || !password.isEmpty || openNetworkSwitch.isOn else {
            if outputMode == .niu {
                failActiveNiuSetupDiagnostic(token: activeNiuSetupDiagnosticToken(), stage: .firstFrame,
                                            detail: "启动前未载入 Wi-Fi 密码")
                log("小牛投屏：启动中止，未载入 Wi-Fi 密码，请在 Wi-Fi 管理中重新保存。")
            }
            stopVehicleProjection()
            statusLabel.text = CWL("请输入 Wi-Fi 密码；开放网络请选择“无密码”。")
            revealSettings(wifi: true); return
        }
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
            syncNiuLocationKeepAlive()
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
                   niuProvisioningTarget(for: link.mode) == nil,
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
            // Select the local address and control route from the same interface snapshot.
            let hotspotLink = localHotspot ? niuPreflight : nil
            let startupAddress: String?
            if let hotspotLink {
                startupAddress = hotspotLink.address.flatMap { ReceiverConfiguration.isBindable($0) ? $0 : nil }
            } else {
                startupAddress = localBLE ? bleAddress : localCarPlayAddress
            }
            guard let address = startupAddress else {
                if outputMode == .niu {
                    if let phoneProblem = niuPhoneHotspotStartupProblem() {
                        log(CWL("无法启动小牛投屏：") + phoneProblem.message)
                        statusLabel.text = phoneProblem.message
                        updateNiuStatus(phoneProblem.message)
                        stopVehicleProjection()
                        return
                    }
                    if let problem = niuPreflightTargetProblem {
                        log(CWL("无法启动小牛投屏：") + problem)
                        statusLabel.text = problem
                        updateNiuStatus(problem)
                        stopVehicleProjection()
                        return
                    }
                }
                let waitingForVehicle = beginVehicleProjection()
                waitForLocalNetwork(waitingForVehicle: waitingForVehicle)
                return
            }
            var config = ReceiverConfiguration(name: nameField.text ?? "CarWithin", address: address,
                ssid: ssid, password: password, wifiChannel: channel, audioEnabled: soundOutput != .phone || audioRequiredForInstrument,
                videoOutputPort: outputPort, secureVideoOutputPort: httpsPort,
                deviceID: ReceiverConfiguration.persistentDeviceID())
            config.usesBLELocalSession = omitWiFi
            if let hotspotLink {
                if !hotspotLink.usesPersonalHotspot {
                    log(CWL("外部 Wi-Fi：使用当前 Wi-Fi 地址启动 CarPlay，跳过回环"))
                } else if ReceiverConfiguration.isBindable(NiuCarPlayControlRoute.localAddress) {
                    config.niuControlRoute = .hotspotLoopback
                    log(CWL("iPhone 个人热点：优先使用本机回环启动 CarPlay"))
                } else {
                    config.niuControlRoute = .hotspotBridge
                    log(CWL("个人热点：本机回环地址不可用，使用热点地址启动 CarPlay"))
                }
            } else if localBLE {
                config.niuControlRoute = address == NiuCarPlayControlRoute.localAddress ? .bluetoothLoopback : .bluetoothNetwork
            }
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
                if outputMode == .niu {
                    failActiveNiuSetupDiagnostic(token: activeNiuSetupDiagnosticToken(), stage: .firstFrame,
                                                detail: "本机 CarPlay 参数校验失败")
                }
                stopVehicleProjection()
                log(CWL("无法启动本机 CarPlay：{1}", [String(describing: error.localizedDescription)]))
                revealSettings(); statusLabel.text = error.localizedDescription; return
            }
            // Only the phone's inline preview crops the explicit NIU margins. No pixel scanning.
            if outputMode == .niu, !config.viewArea.isFull {
                let visible = config.viewArea.rect(width: config.width, height: config.height)
                let w = CGFloat(config.width), h = CGFloat(config.height)
                inlineVideoCrop = CGRect(x: CGFloat(visible.x) / w, y: CGFloat(visible.y) / h,
                                         width: CGFloat(visible.width) / w, height: CGFloat(visible.height) / h)
            } else {
                inlineVideoCrop = nil
            }
            videoSurface.previewCrop = fullscreenContainer == nil ? inlineVideoCrop : nil
            liveDisplay = DisplayPlan(width: config.width, height: config.height, fps: config.maxFPS,
                                      codec: config.videoCodec, iconWidthMM: config.widthPhysicalMM)
            updateVideoAspect()
            guard saveSettings(config, persistWiFi: !localHotspot) else {
                if outputMode == .niu {
                    failActiveNiuSetupDiagnostic(token: activeNiuSetupDiagnosticToken(), stage: .firstFrame,
                                                detail: "Wi-Fi 配置保存失败")
                    log("小牛投屏：启动中止，无法保存 Wi-Fi 配置。")
                }
                stopVehicleProjection()
                return
            }
            // Activate while foregrounded, before the virtual CarPlay route is selected.
            // Waiting until willResignActive can fail to acquire an audio session on CarAudio.
            if keepAliveSwitch.isOn { keepAlive.start() }
            view.endEditing(true)
            running = true; modeControl.isEnabled = false; setEditing(false)
            syncNiuLocationKeepAlive()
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
            pendingCarPlayBLEStart = localBLE ? startupID : nil
            receiver.onProjectionVideoReady = { [weak self] in
                guard let self, self.running, self.localStartupID == startupID else { return }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - startupAt) * 1000)
                self.log("本机 CarPlay 启动计时：收到首个视频关键帧，累计 \(elapsed) ms")
                self.sameDevice.didReceiveVideo()
                self.updateProjectionActivity("video")
            }
            sameDevice.onControlTimeout = { [weak self] route in
                guard let self, self.running, self.localStartupID == startupID, !self.displayedVideo else { return }
                self.receiver.retryControl(from: route)
            }
            var probeStarted = false
            receiver.onListening = { [weak self] live in
                guard let self, self.running, self.localStartupID == startupID else { return }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - startupAt) * 1000)
                self.log("本机 CarPlay 启动计时：控制监听就绪，累计 \(elapsed) ms")
                if live.niuControlRoute.loopback { self.controlBrowser.stop() }
                else { self.controlBrowser.start() }
                if probeStarted {
                    self.sameDevice.resumeControl(on: live)
                } else {
                    probeStarted = true
                    self.sameDevice.start(configuration: live, identity: identity)
                }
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
                           dashboardSourceID: outputMode == .niu && NiuDashboardAP.selected() ? startupID : nil,
                           requestNinebotNavigation: requestNinebotNavigation)
            beginVehicleProjection()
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
        if keepAliveSwitch.isOn { keepAlive.start() }
        view.endEditing(true)
        running = true; modeControl.isEnabled = false; setEditing(false)
        syncNiuLocationKeepAlive()
        antBMS.recordingVehicleName = headUnitOutput.selectedTitle
        antBMS.setReceiving(true)
        startButton.setTitle(CWL("停止接收"), for: .normal)
        startButton.configuration?.image = UIImage(systemName: "stop.fill")
        UIApplication.shared.isIdleTimerDisabled = true; statusLabel.text = CWL("正在启动接收服务…")
        receiver.onListening = { [weak self] live in
            guard let self, self.running else { return }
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
            if NiuWifiLinkSettings.load().mode == .instrumentWiFi {
                guard let address = ReceiverConfiguration.wifiIPv4Address(),
                      ReceiverConfiguration.isBindable(address) else { return nil }
                return address
            }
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
        return NiuLocalLinkPolicy.routes(candidates, for: mode)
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
            if let local = target.discoveredLocal {
                guard adapter.dashboardServerIPv4 == target.address,
                      ReceiverConfiguration.wifiIPv4Address() == local, ReceiverConfiguration.isBindable(local),
                      NiuDashboardAP.link(target.address, candidates: dashboardLinks())?.address == local
                else { return nil }
            }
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
        } else if mode == .phoneHotspot, let local = target.discoveredLocal {
            guard dashboardLink(target.address, mode)?.address == local,
                  ReceiverConfiguration.isBindable(local) else { return nil }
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
        if carBackgroundAutoStart, activeNiuAutoProvisioning != nil { return true }
        guard UIApplication.shared.applicationState == .active,
              let presenter, presenter.viewIfLoaded?.window != nil else { return false }
        if settingsNavigation?.topViewController === presenter { return true }
        return activeNiuAutoProvisioning != nil && autoNiuProvisioningPresenter === presenter
    }

    private func niuPhoneHotspotVehicleReadiness(source: NiuWiFiProjectionInfoSource?) -> NiuHotspotVehicleReadiness {
        if let coordinator = source as? NiuProjectionSessionCoordinator {
            switch coordinator.state {
            case .networkFailed: return .networkFailed
            case .waitingForTCP: return .tcpNotReady
            default: break
            }
        }
        let progress = NiuBluetoothViewController.liveDashboardProgress
        if progress == .failed { return .networkFailed }
        if progress == .connected, NiuBluetoothViewController.liveDashboardHint()?.ready != true {
            return .tcpNotReady
        }
        if source != nil || NiuBluetoothViewController.liveDashboardEpoch != nil {
            return .missingAddressOrPairing
        }
        return .unknown
    }

    /// Specific phone-hotspot startup diagnosis. Valid manual/fresh targets with a
    /// matching local hotspot route return nil so existing paths are never rejected.
    private func niuPhoneHotspotStartupProblem() -> NiuHotspotStartupProblem? {
        let link = NiuWifiLinkSettings.load()
        guard link.mode == .phoneHotspot else { return nil }
        let manual = link.target(for: .phoneHotspot).trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty, NiuIPv4.issue(manual, allowEmpty: false) != nil { return nil }
        let transient = transientNiuAddress(for: .phoneHotspot)
        let target = niuProvisioningTarget(for: .phoneHotspot) ??
            link.resolution(for: .phoneHotspot, transient: transient)?.value ?? ""
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let validTarget = NiuIPv4.isValid(trimmed)
        if !trimmed.isEmpty, !validTarget { return nil }
        let candidates = dashboardLinks()
        let hasMatchingHotspotInterface: Bool
        if validTarget {
            hasMatchingHotspotInterface = NiuLocalLinkPolicy.select(
                candidates, for: .phoneHotspot, target: trimmed).address != nil
        } else {
            let eligible = NiuLocalLinkPolicy.routes(candidates, for: .phoneHotspot)
            hasMatchingHotspotInterface = !eligible.isEmpty
        }
        let source = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource
        let bluetooth: NiuBluetoothConnectionPresence?
        if source != nil || NiuBluetoothViewController.liveDashboardEpoch != nil {
            bluetooth = .authorized
        } else {
            bluetooth = NiuBluetoothViewController.connectionPresence
        }
        if validTarget && hasMatchingHotspotInterface {
            let current = networkBluetooth?.networkProvisioningSessionCurrent == true &&
                networkBluetooth?.networkProvisioningProtocolVersion == 21
            if !current && !NiuBluetoothViewController.liveDashboardUsesV21 {
                return bluetooth == .disconnected ? .bluetoothDisconnected : .missingAuthorizedBluetooth
            }
        }
        return NiuPhoneHotspotStartupDiagnosis.diagnose(
            hasTarget: validTarget,
            hasMatchingHotspotInterface: hasMatchingHotspotInterface,
            bluetooth: bluetooth,
            vehicle: niuPhoneHotspotVehicleReadiness(source: source))
    }

    private func niuPhoneHotspotFailureMessage(_ fallback: String) -> String {
        NiuWifiLinkSettings.load().mode == .phoneHotspot
            ? (niuPhoneHotspotStartupProblem()?.message ?? fallback)
            : fallback
    }

    private func niuLocalNetworkMessage(timedOut: Bool) -> String {
        let mode = NiuWifiLinkSettings.load().mode
        if mode == .phoneHotspot, timedOut, let problem = niuPhoneHotspotStartupProblem() {
            return problem.message
        }
        switch mode {
        case .phoneHotspot:
            return timedOut
                ? CWL("未获得仪表地址。请检查热点名称和密码，确认仪表与 iPhone 连接同一外部 Wi-Fi。")
                : CWL("正在等待仪表获取地址。请让仪表与 iPhone 连接同一外部 Wi-Fi。")
        case .joinedNetwork:
            return timedOut
                ? CWL("未获得已配置网络地址。请确认 iPhone 已加入该网络后重试。")
                : CWL("正在等待已配置网络分配地址。")
        case .instrumentWiFi, .wifiDirectP2P:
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

    private var niuAutoStartIdentityAvailable: Bool {
        if modeControl.selectedSegmentIndex == 1,
           (outputMode == .niu || outputMode == .niuBLE),
           NiuIndependentSettings.sourceMode().isIndependent {
            return true
        }
        return identity != nil
    }

    private var niuStartPresenter: UIViewController {
        if independentDetailsVisible, let details = independentDetailsController { return details }
        return self
    }

    private func dashboardStartSnapshot() -> NiuDashboardStartSnapshot {
        let (availability, password) = niuDashboardPresetSnapshot(for: .instrumentWiFi)
        return NiuDashboardStartSnapshot(
            ssid: niuScopedJoinName(for: .instrumentWiFi), availability: availability, password: password,
            digest: NiuBLEPreset.selected?.digest, vehicle: NiuKqiCredentialVault.shared.selectedVehicle(),
            preset: NiuVideoSettings.load().preset)
    }

    private func holdDashboardSession(_ controller: NiuBluetoothViewController) {
        let id = UUID()
        dashboardHoldID = id
        log("兼容 Wi-Fi：投屏已停止，保留本车已授权蓝牙连接 30 秒")
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self, weak controller] in
            guard let self, self.dashboardHoldID == id else { return }
            self.dashboardHoldID = nil
            guard let controller, self.networkBluetooth === controller,
                  self.niuSetup == nil, self.pendingNiuProvisioning == nil,
                  self.activeNiuAutoProvisioning == nil, !self.running, !self.waitingForNetwork else { return }
            self.networkBluetooth = nil
            controller.releaseNetworkSession()
        }
    }

    private func beginDashboardStartIfNeeded(kind: NiuAutoStartKind, recovering: Bool = false) -> Bool {
        guard outputMode == .niu, modeControl.selectedSegmentIndex == 1, NiuDashboardAP.selected(),
              !continuingNiuJoin, !restartingAutomatically, niuAutoStartIdentityAvailable else { return false }
        guard activeNiuAutoProvisioning == nil, dashboardPreflightID == nil, niuSetup == nil,
              pendingNiuProvisioning == nil, !homePresetShortcutsLocked else { return true }
        let presenter = niuStartPresenter
        let snapshot = dashboardStartSnapshot()
        let context = NiuAutoProvisionContext(token: UUID(), kind: kind, fromHome: true,
            profile: nil, profileScope: niuWLANModelKey, dashboard: snapshot,
            recheckDashboard: recovering || dashboardRestart.map {
                $0.scope == niuWLANModelKey && $0.peer == snapshot.digest &&
                    ProcessInfo.processInfo.systemUptime < $0.until
            } == true,
            recoveringDashboard: recovering)
        dashboardPreflightID = context.token
        let resolve: (String?) -> Void = { [weak self, weak presenter] currentSSID in
            guard let self, self.dashboardPreflightID == context.token else { return }
            self.dashboardPreflightID = nil
            guard let presenter, presenter === self.niuStartPresenter,
                  self.carAutoStartForegroundOK,
                  self.carBackgroundAutoStart || (presenter.viewIfLoaded?.window != nil && presenter.presentedViewController == nil),
                  !self.homePresetShortcutsLocked,
                  self.activeNiuAutoProvisioning == nil, self.niuSetup == nil, self.pendingNiuProvisioning == nil,
                  self.niuStartSelectionMatches(context) else {
                self.log("兼容 Wi-Fi：启动预检未通过（前台=\(UIApplication.shared.applicationState == .active) 后台自动=\(self.carBackgroundAutoStart)），未开始配网")
                if self.carBackgroundAutoStart { self.carBackgroundAutoStart = false; self.endCarAutoStartBackgroundTask() }
                return
            }
            let local = ReceiverConfiguration.wifiIPv4Address()
            // A saved Wi-Fi association can outlive the vehicle grant. In
            // that case reacquire the selected peer and read status first.
            var launch = context
            if let ssid = snapshot.ssid, currentSSID?.utf8.elementsEqual(ssid.utf8) == true,
               let peer = snapshot.digest, snapshot.vehicle != nil, snapshot.password != nil,
               self.networkBluetooth?.dashboardAdapter(for: peer) == nil,
               NiuBluetoothViewController.dashboardOwner(for: peer) == nil {
                launch.recheckDashboard = true
            }
            let plan = NiuDashboardAP.startPlan(boundSSID: snapshot.ssid, currentSSID: currentSSID,
                localReady: local.map { NiuIPv4.isValid($0) && ReceiverConfiguration.isBindable($0) } ?? false,
                availability: snapshot.availability,
                recheck: launch.recheckDashboard && snapshot.password != nil &&
                    snapshot.vehicle != nil && snapshot.digest != nil)
            if plan == .connected {
                self.dashboardRun = context
                self.log("兼容 Wi-Fi：已连接绑定仪表网络，跳过开热点请求")
                self.continuingNiuJoin = true
                defer { self.continuingNiuJoin = false }
                self.toggleReceiver()
                return
            }
            guard snapshot.vehicle != nil else {
                self.niuSetupNote(CWL("请先登录小牛账号并选择本车。"))
                return
            }
            guard case .target(let name, let digest, let source, _) = self.niuResolveProvisioningTarget(),
                  snapshot.digest == digest else {
                self.niuSetupNote(CWL("请在「蓝牙预设」选择与当前车辆匹配的仪表。"))
                return
            }
            let joinSSID: String?
            if case .openAndJoin(let ssid) = plan { joinSSID = ssid } else { joinSSID = nil }
            let action = NiuProvisioningConfirmedAction(profile: nil, autoJoinPreset: joinSSID != nil,
                joinSSID: joinSSID, startAfterProvisioning: joinSSID != nil,
                targetName: name, targetDigest: digest, targetIsAutomatic: source == .boundCurrentVehicle)
            self.startNiuAutoProvisioning(action: action, mode: .instrumentWiFi, context: launch)
        }
        if snapshot.ssid == nil || ReceiverConfiguration.wifiIPv4Address() == nil {
            resolve(nil)
        } else {
            Task { @MainActor in
                let network = await Self.dashboardNetwork()
                resolve(network?.ssid)
            }
            // Never let a delayed SSID lookup start another provisioning attempt.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { resolve(nil) }
        }
        return true
    }

    private func beginNiuPhoneHotspotAutoProvisioningIfNeeded(kind: NiuAutoStartKind) -> Bool {
        guard outputMode == .niu, modeControl.selectedSegmentIndex == 1,
              NiuWifiLinkSettings.load().mode == .phoneHotspot,
              !homePresetShortcutsLocked, !continuingNiuJoin,
              !restartingAutomatically, !suppressNiuPhoneAutoProvisioning else { return false }
        log("手机热点配网预检 · \(NiuVideoSettings.load().preset.title)")
        switch kind {
        case .carPlay:
            guard NiuIndependentSettings.sourceMode().rawValue == NiuProjectionSourceMode.carPlay.rawValue else { return false }
            guard identity != nil else { return false }
        case .independent(let sourceMode):
            guard NiuIndependentSettings.sourceMode().rawValue == sourceMode.rawValue else { return false }
        }
        if activeNiuAutoProvisioning != nil { return true }
        // Only a live v21 session and matching route can skip provisioning.
        guard niuPhoneHotspotStartupProblem() != nil else { return false }
        let scope = niuPhoneHotspotScope
        guard let profile = currentNiuPhoneHotspotProfile(), profile.valid else {
            let message = CWL("请先在 Wi-Fi 预设的「外部 Wi-Fi（手机连外部热点）」填写热点名称和密码；开始投屏时会自动配网。")
            statusLabel.text = message
            updateNiuStatus(message)
            if case .independent(_) = kind { updateIndependentPanelState(status: message) }
            log(CWL("无法自动配网：手机热点名称或密码未设置。"))
            let alert = UIAlertController(title: CWL("外部 Wi-Fi 未设置"), message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
            alert.addAction(UIAlertAction(title: CWL("打开 Wi-Fi 预设"), style: .default) { [weak self] _ in
                self?.openHomeWiFiPresets()
            })
            (settingsNavigation?.topViewController ?? self).present(alert, animated: true)
            return true
        }
        let resolution = niuResolveProvisioningTarget()
        if case .conflict(let selectedName, _, let currentName, _) = resolution {
            let message = CWL("当前车辆「{1}」已精确绑定其他蓝牙预设，与已选「{2}」不一致。请先在「蓝牙预设」切换到当前车辆；未发起自动配网或发送密码。", [currentName, selectedName])
            statusLabel.text = message
            updateNiuStatus(message)
            if case .independent(_) = kind { updateIndependentPanelState(status: message) }
            niuSetupNote(message, title: CWL("无法自动配网"))
            return true
        }
        let target: (name: String, digest: String, automatic: Bool)?
        switch resolution {
        case .target(let name, let digest, let targetSource, _):
            target = (name, digest, targetSource == .boundCurrentVehicle)
        default:
            target = nil
        }
        let action = NiuProvisioningConfirmedAction(
            profile: profile.networkProfile,
            autoJoinPreset: false,
            joinSSID: nil,
            startAfterProvisioning: true,
            targetName: target?.name ?? "",
            targetDigest: target?.digest ?? "",
            targetIsAutomatic: target?.automatic ?? false)
        let context = NiuAutoProvisionContext(
            token: UUID(), kind: kind, fromHome: true,
            profile: profile.networkProfile, profileScope: scope)
        startNiuAutoProvisioning(action: action, mode: .phoneHotspot, context: context)
        return true
    }

    private func startNiuAutoProvisioning(action: NiuProvisioningConfirmedAction,
                                           mode: NiuWifiLinkMode, context: NiuAutoProvisionContext) {
        // Reuse only the current authorized peer during a stop/start handoff.
        // Submission still requires the new attempt, dispatch snapshot and live gate.
        let held = dashboardHoldID != nil && context.recheckDashboard &&
            context.dashboard?.digest == action.targetDigest
        dashboardHoldID = nil
        if settingsNavigation == nil, niuSetup == nil, pendingNiuProvisioning == nil,
           let previous = networkBluetooth, previous.presentationMode == .networkProvisioning,
           let gate = previous.provisioningGate,
           !(held && gate.canSubmit && gate.mode == .instrumentWiFi &&
             gate.presetDigest == action.targetDigest && previous.ownsNetworkSession &&
             previous.networkProvisioningPeerDigest == action.targetDigest &&
             previous.networkProvisioningSessionCurrent) {
            networkBluetooth = nil
            previous.releaseNetworkSession()
            log("Wi-Fi：上次配网页已关闭，本次启动重新授权所选仪表")
        }
        activeNiuAutoProvisioning = context
        autoProvisioningCreatedNavigation = false
        autoNiuProvisioningPresenter = nil
        let source = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource
        let setup = (source as? NiuProjectionSessionCoordinator)?.networkSetup ?? (source as? NiuAuthorizedNetworkSetup)
        let hasAuthorizedSession: Bool = {
            guard let source, let setup, source.projectionConnectionGeneration > 0,
                  setup.supportsSetup(mode), !setup.setupVehicleName.isEmpty else { return false }
            return true
        }()
        if hasAuthorizedSession {
            configureNiuNetwork(scanned: action.profile, confirmedAction: action, autoContext: context)
        } else {
            beginNiuProvisioningAutoAuth(
                action: action, mode: mode,
                bindingSnapshot: NiuWiFiJoin.name(mode),
                modelSnapshot: headUnitOutput.selectedTitle,
                importedVehicleSnapshot: importedVehicle?.id,
                autoContext: context)
        }
    }

    private func releaseFailedDashboardSession() {
        guard activeNiuAutoProvisioning?.recheckDashboard == true, !running, !waitingForNetwork,
              let owner = networkBluetooth, owner.presentationMode == .networkProvisioning else { return }
        dashboardHoldID = nil
        networkBluetooth = nil
        owner.releaseNetworkSession()
    }

    private func finishNiuAutoProvisioning(message: String?, title: String = CWL("Wi-Fi 自动配网")) {
        if !running { carBackgroundAutoStart = false; endCarAutoStartBackgroundTask() }
        guard let context = activeNiuAutoProvisioning else {
            if let message { niuSetupNote(message, title: title) }
            return
        }
        releaseFailedDashboardSession()
        activeNiuAutoProvisioning = nil
        autoNiuProvisioningPresenter = nil
        let dismissCreatedNavigation = context.fromHome && autoProvisioningCreatedNavigation
        autoProvisioningCreatedNavigation = false
        if dismissCreatedNavigation, let nav = settingsNavigation {
            settingsNavigation = nil
            nav.dismiss(animated: false) { [weak self] in
                self?.settingsDismissed()
                if let message { self?.niuSetupNote(message, title: title) }
            }
        } else if let message {
            niuSetupNote(message, title: title)
        }
    }

    private func cancelNiuAutoProvisioning(message: String?) {
        if !running { carBackgroundAutoStart = false; endCarAutoStartBackgroundTask() }
        releaseFailedDashboardSession()
        let hadAuto = activeNiuAutoProvisioning != nil
        let dismissCreatedNavigation = hadAuto && autoProvisioningCreatedNavigation
        activeNiuAutoProvisioning = nil
        autoNiuProvisioningPresenter = nil
        autoProvisioningCreatedNavigation = false
        if dismissCreatedNavigation, let nav = settingsNavigation {
            settingsNavigation = nil
            nav.dismiss(animated: false) { [weak self] in self?.settingsDismissed() }
        }
        if let message {
            statusLabel.text = message
            if outputMode == .niu { updateNiuStatus(message) }
            if modeControl.selectedSegmentIndex == 1, NiuIndependentSettings.sourceMode().isIndependent {
                updateIndependentPanelState(status: message)
            }
            log(message)
        }
    }

    private func prepareNiuAutoProvisioningForStart(completion: @escaping () -> Void) {
        guard let context = activeNiuAutoProvisioning else { completion(); return }
        activeNiuAutoProvisioning = nil
        autoNiuProvisioningPresenter = nil
        let dismissCreatedNavigation = context.fromHome && autoProvisioningCreatedNavigation
        autoProvisioningCreatedNavigation = false
        if dismissCreatedNavigation, let nav = settingsNavigation {
            settingsNavigation = nil
            nav.dismiss(animated: false) { [weak self] in
                self?.settingsDismissed()
                completion()
            }
        } else {
            completion()
        }
    }

    private func cancelNiuAutoProvisioningFromUI() {
        if let pending = pendingNiuProvisioning {
            abortPendingNiuProvisioning(gateID: pending.gate.id, message: nil, releaseSession: true)
        }
        niuProvisioningStartToken = nil
        niuProvisioningStartTarget = nil
        cancelNiuDashboardAutoJoin()
        cancelNiuAutoProvisioning(message: CWL("已取消Wi-Fi 自动配网。"))
    }

    private func makeNiuAutoProvisioningRoot() -> UIViewController {
        let controller = UIViewController()
        controller.title = CWL("Wi-Fi 自动配网")
        controller.view.backgroundColor = .systemGroupedBackground
        let label = UILabel()
        label.text = CWL("正在通过已授权蓝牙连接仪表并自动配网…")
        label.font = .preferredFont(forTextStyle: .body)
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: controller.view.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 28),
            label.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -28)
        ])
        controller.navigationItem.rightBarButtonItem = UIBarButtonItem(
            systemItem: .cancel,
            primaryAction: UIAction { [weak self] _ in self?.cancelNiuAutoProvisioningFromUI() })
        return controller
    }

    private func niuAutoProvisioningContextMatches(_ owner: ReceiverViewController,
                                                   context: NiuAutoProvisionContext) -> Bool {
        owner.activeNiuAutoProvisioning?.token == context.token && owner.niuStartSelectionMatches(context)
    }

    private func niuStartSelectionMatches(_ context: NiuAutoProvisionContext) -> Bool {
        guard outputMode == .niu, modeControl.selectedSegmentIndex == 1 else { return false }
        if let dashboard = context.dashboard {
            guard selectedNiuLinkMode == .instrumentWiFi, NiuDashboardAP.selected(),
                  niuWLANModelKey == context.profileScope,
                  dashboardStartSnapshot() == dashboard else { return false }
        } else {
            guard selectedNiuLinkMode == .phoneHotspot, niuPhoneHotspotScope == context.profileScope,
                  let expected = context.profile, let current = currentNiuPhoneNetworkProfile(),
                  current.ssid == expected.ssid, current.password == expected.password else { return false }
        }
        switch context.kind {
        case .carPlay:
            return NiuIndependentSettings.sourceMode().rawValue == NiuProjectionSourceMode.carPlay.rawValue &&
                identity != nil
        case .independent(let sourceMode):
            return NiuIndependentSettings.sourceMode().rawValue == sourceMode.rawValue
        }
    }

    private func niuSetupNote(_ message: String, title: String = CWL("车辆 Wi-Fi 配网")) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        (settingsNavigation?.topViewController ?? niuStartPresenter).present(alert, animated: true)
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
    private func bindExplicitWiFi(_ preset: WiFiPreset, mode: NiuWifiLinkMode) {
        let scope = niuWLANScope(for: mode)
        NiuWiFiJoin.bind(preset.ssid, to: mode, localModel: scope == nil ? niuWLANModelKey : nil)
        if let scope {
            NiuWLANHistory.recordSaved(ssid: preset.ssid, isOpen: preset.isOpen, scope: scope)
        }
    }

    private func niuAutoJoinSelection(for mode: NiuWifiLinkMode) -> NiuWiFiJoin.AutoJoinSelectionState {
        if (mode == .instrumentWiFi || mode == .joinedNetwork), niuWLANScope(for: mode) == nil,
           NiuWiFiJoin.localModel(for: mode) == niuWLANModelKey, let ssid = NiuWiFiJoin.name(mode),
           WiFiPresetStore.preset(matchingSSID: ssid) != nil {
            return .valid(ssid)
        }
        return NiuWiFiJoin.autoJoinSelection(
            storedSSID: NiuWiFiJoin.name(mode),
            scopedEntrySSIDs: niuWLANHistoryEntries(for: mode).map(\.ssid),
            mode: mode)
    }

    private func niuScopedJoinName(for mode: NiuWifiLinkMode) -> String? {
        if case .valid(let ssid) = niuAutoJoinSelection(for: mode) { return ssid }
        return nil
    }

    private func niuJoinSelectionDetail(for mode: NiuWifiLinkMode) -> String {
        if mode == .phoneHotspot { return CWL("手机提供热点") }
        switch niuAutoJoinSelection(for: mode) {
        case .valid(let ssid): return ssid
        case .invalid(let ssid): return CWL("已失效：{1} · 请重新选择", [ssid])
        case .unbound, .unsupported: return CWL("仅使用当前网络")
        }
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
        niuManualJoinRequest = nil
        niuDashboardJoinRequest = nil
        niuDashboardJoinTask?.cancel()
        niuDashboardJoinTask = nil
    }

    /// Fixed, redacted labels for the shared Bluetooth diagnostic log.
    private static func niuNetworkReplyLogLabel(_ reply: NiuNetworkReply) -> String {
        switch reply {
        case .dashboardReady: return "DashboardReady"
        case .dashboardRequested: return "DashboardRequested"
        case .dashboardResumed: return "DashboardResumed"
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

    /// Keep both sides of the asynchronous read bound to the same vehicle and hotspot.
    private func recheckPhoneAddress(_ request: NiuPhoneAddressRecheck, sessionID: UUID) {
        guard running, outputMode == .niu, niuOutputSessionID == sessionID,
              let route = pendingPhoneRoute, route.scope == phoneRouteScope(),
              let source = phoneRetrySource, let generation = phoneRetryGeneration,
              NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === source,
              source.projectionConnectionGeneration == generation,
              let adapter = source.networkSetup as? NiuHotspotAdapter,
              adapter.supportsSetup(.phoneHotspot), !adapter.phoneStatusReadPending else { return }
        let link = NiuWifiLinkSettings.load()
        guard link.mode == .phoneHotspot, link.target(for: .phoneHotspot).isEmpty else { return }
        adapter.refreshNetworkStatus(generation: generation) { [weak self, weak source] fresh in
            guard fresh, let self, let source, self.running, self.outputMode == .niu,
                  self.niuOutputSessionID == sessionID, self.phoneRetrySource === source,
                  self.phoneRouteScope() == route.scope, NiuWifiLinkSettings.load() == link,
                  NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === source,
                  source.projectionConnectionGeneration == generation,
                  case .usable(let ip) = NiuWiFiProjectionGate.validate(
                    info: source.currentWiFiProjectionInfo(), providerReady: source.projectionInfoReady,
                    generation: source.projectionConnectionGeneration, expectedGeneration: generation,
                    mode: .phoneHotspot, localAddresses: self.niuLocalCandidates(for: .phoneHotspot).map(\.address)),
                  self.dashboardLink(ip, .phoneHotspot)?.address == route.local else { return }
            request.publish(ip)
        }
    }

    private func beginDashboardRuntime(_ id: UUID) {
        let peer = NiuBLEPreset.selected?.digest
        let owner = peer.flatMap { peer in
            networkBluetooth?.dashboardAdapter(for: peer) != nil
                ? networkBluetooth : NiuBluetoothViewController.dashboardOwner(for: peer)
        }
        let runtime = DashboardRuntime(session: id, scope: niuWLANModelKey,
                                       ssid: niuScopedJoinName(for: .instrumentWiFi), peer: peer, owner: owner)
        dashboardRuntime = runtime
        owner?.retainingDashboardSession = { [weak self, weak runtime] in
            guard let self, let runtime else { return false }
            return self.dashboardRuntime === runtime && self.running && self.niuOutputSessionID == id
        }
        let keepAlive = NiuVideoSettings.load().advanced.frames.latency.keepAlive
        log((keepAlive ? "兼容 Wi-Fi：周期心跳 3 秒，" : "兼容 Wi-Fi：连接保活关闭，") + (owner == nil ? "无可用的已授权蓝牙，仅保留 TCP 重试" : "保留已授权仪表蓝牙"))
    }

    private func endDashboardRuntime() {
        guard let runtime = dashboardRuntime else { return }
        dashboardRuntime = nil
        runtime.owner?.retainingDashboardSession = nil
        runtime.monitor?.cancel()
        runtime.sourceWatch?.cancel()
        runtime.check?.cancel()
        if let pending = runtime.pending {
            pending.finish(.stop)
            cancelNiuDashboardAutoJoin()
        }
    }

    private func dashboardCurrent(_ runtime: DashboardRuntime) -> Bool {
        dashboardRuntime === runtime && running && outputMode == .niu && niuOutputSessionID == runtime.session &&
            NiuDashboardAP.selected() && niuWLANModelKey == runtime.scope &&
            NiuBLEPreset.selected?.digest == runtime.peer && niuScopedJoinName(for: .instrumentWiFi) == runtime.ssid
    }

    private func dashboardSourceReady(_ runtime: DashboardRuntime, startup: UUID) -> Bool {
        guard dashboardCurrent(runtime), runtime.pending == nil, localStartupID == startup,
              independentWifiSessionID == nil, modeControl.selectedSegmentIndex == 1,
              UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable,
              let status = niuRuntimeStatus, status.tcpConnected, let reply = status.lastValidResponseAt
        else { return false }
        return ProcessInfo.processInfo.systemUptime - reply < 6
    }

    private func watchDashboardSource(_ runtime: DashboardRuntime) {
        guard runtime.sourceWatch == nil, independentWifiSessionID == nil,
              let startup = localStartupID, modeControl.selectedSegmentIndex == 1 else { return }
        runtime.sourceWatch = Task { @MainActor [weak self, weak runtime] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, let self, let runtime, self.dashboardRuntime === runtime else { return }
                guard self.dashboardSourceReady(runtime, startup: startup) else { continue }
                self.receiver.checkDashboardSource(startup) { [weak self, weak runtime] in
                    guard let self, let runtime, self.dashboardSourceReady(runtime, startup: startup),
                          let address = ReceiverConfiguration.wifiIPv4Address(), ReceiverConfiguration.isBindable(address),
                          self.sameDevice.rebuildDashboardSource(address: address) else { return }
                    self.receiver.retireDashboardControl(startup)
                    self.activeNiuLocalAddress = address
                    self.log("兼容 Wi-Fi：仪表仍有回包，重建本机 CarPlay，保留蓝牙、热点和仪表 TCP")
                    self.updateProjectionActivity("reconnecting")
                }
            }
        }
    }

    private func monitorDashboard(_ runtime: DashboardRuntime) {
        runtime.monitor?.cancel()
        runtime.monitor = Task { @MainActor [weak self, weak runtime] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 16_000_000_000)
                guard !Task.isCancelled, let self, let runtime, self.dashboardRuntime === runtime else { return }
                guard runtime.pending == nil, UIApplication.shared.isProtectedDataAvailable,
                      self.dashboardCurrent(runtime) else { continue }
                guard let adapter = runtime.authorizedAdapter else {
                    self.log("兼容 Wi-Fi：未检测到本车已授权蓝牙，保持视频发送")
                    continue
                }
                // Sample only. A missed or stale BLE reply never interrupts a healthy video stream.
                adapter.readDashboardForRestart(generation: adapter.projectionSessionGeneration) { [weak self, weak runtime] action in
                    guard let self, let runtime, self.dashboardRuntime === runtime, runtime.pending == nil else { return }
                    self.logDashboardStatus(action, adapter: adapter)
                }
            }
        }
    }

    private func logDashboardStatus(_ action: NiuDashboardAP.RestartAction, adapter: NiuHotspotAdapter) {
        let state: String
        switch action {
        case .open: state = "TCP=0"
        case .wait: state = "TCP=1，等待就绪"
        case .resume: state = "TCP=2，服务就绪"
        case .stop: state = "服务状态未知"
        case .blocked: state = "复查受阻，未请求开启热点"
        }
        let local = ReceiverConfiguration.wifiIPv4Address().map { ReceiverConfiguration.isBindable($0) } == true
        log("兼容 Wi-Fi：蓝牙复查 \(state)，仪表 IP \(adapter.dashboardServerIPv4 == nil ? "不可用" : "有效")，本机 IP \(local ? "可用" : "不可用")")
    }

    private func recoverDashboard(_ request: NiuDashboardRecoveryRequest, session: UUID) {
        guard let runtime = dashboardRuntime, runtime.session == session, runtime.pending == nil,
              request.result == nil else {
            // v22: 17:16 恢复 1/5 后立刻停止且无原因日志，补齐。
            log("兼容 Wi-Fi：自动恢复未开始 runtime=\(dashboardRuntime != nil) sessionMatch=\(dashboardRuntime?.session == session) pending=\(dashboardRuntime?.pending != nil)")
            request.finish(.stop); return
        }
        if let stage = sameDevice.startupDiagnostic {
            log("兼容 Wi-Fi：本机 CarPlay · " + stage)
        }
        runtime.pending = request
        runtime.monitor?.cancel()
        dashboardRecoveryJoinOK = true
        beginCarAutoStartBackgroundTask()
        runtime.check = Task { @MainActor [weak self, weak runtime] in
            guard let self, let runtime else { request.finish(.stop); return }
            defer {
                request.finish(.stop)
                if runtime.pending === request { runtime.pending = nil }
                runtime.check = nil
                self.dashboardRecoveryJoinOK = false
                if !self.carBackgroundAutoStart { self.endCarAutoStartBackgroundTask() }
            }
            @MainActor func current() -> Bool {
                !Task.isCancelled && request.result == nil && runtime.pending === request && self.dashboardCurrent(runtime)
            }
            // No BLE command or system join while locked. Wait for foreground
            // when the route is down, otherwise allow a TCP-only recovery.
            // Re-read Wi-Fi after BLE I/O. A transiently valid route can disappear during DHCP.
            @MainActor func stable(_ server: String, local: String?) async -> Bool {
                guard let local else { return false }
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard current() else { return false }
                let network = await Self.dashboardNetwork()
                guard current(), ReceiverConfiguration.wifiIPv4Address() == local,
                      ReceiverConfiguration.isBindable(local),
                      NiuDashboardAP.link(server, candidates: self.dashboardLinks())?.address == local else { return false }
                if let expected = runtime.ssid, let actual = network?.ssid {
                    return expected.utf8.elementsEqual(actual.utf8)
                }
                return true
            }
            var missingReplies = 0
            for index in 0..<12 {
                if index > 0 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                guard current() else {
                    self.log("兼容 Wi-Fi：自动恢复会话已失效 running=\(self.running) output=\(self.outputMode) sessionMatch=\(self.niuOutputSessionID == runtime.session) dashboardCurrent=\(self.dashboardCurrent(runtime))")
                    return
                }
                let network = await Self.dashboardNetwork()
                guard current() else {
                    self.log("兼容 Wi-Fi：自动恢复会话已失效（查网络后）running=\(self.running) dashboardCurrent=\(self.dashboardCurrent(runtime))")
                    return
                }
                let sameSSID = runtime.ssid.flatMap { network?.ssid.utf8.elementsEqual($0.utf8) }
                let local = ReceiverConfiguration.wifiIPv4Address()
                @MainActor func routed(_ server: String) -> Bool {
                    guard let local, ReceiverConfiguration.isBindable(local) else { return false }
                    return NiuDashboardAP.link(server, candidates: self.dashboardLinks())?.address == local
                }
                let oldRoute = sameSSID != false && routed(request.previousTarget)
                if index == 0 {
                    let wifi = sameSSID.map { $0 ? "匹配" : "已变化" } ?? "未知"
                    let stage = request.requireFreshStatus ? "启动未完成" : "视频中断"
                    self.log("兼容 Wi-Fi：\(stage)，SSID \(wifi)，原路由\(oldRoute ? "有效" : "不可用")，蓝牙\(runtime.authorizedAdapter == nil ? "未授权或断开" : "已授权")")
                }
                // v22: 后台掉线也尝试蓝牙复查+重加入（投屏保活中），
                // 不再只等回前台；系统若拒绝 apply 会在日志留回执码。
                guard self.carAutoStartForegroundOK else {
                    if oldRoute, !request.requireFreshStatus, await stable(request.previousTarget, local: local) {
                        request.finish(.retry(request.previousTarget))
                        return
                    }
                    continue
                }
                guard current() else { return }
                guard let adapter = runtime.authorizedAdapter, let owner = runtime.owner, let peer = runtime.peer else {
                    if oldRoute, !request.requireFreshStatus, await stable(request.previousTarget, local: local) {
                        request.finish(.retry(request.previousTarget))
                        return
                    }
                    continue
                }
                let generation = adapter.projectionSessionGeneration
                let action = await withCheckedContinuation { continuation in
                    adapter.readDashboardForRestart(generation: generation) { continuation.resume(returning: $0) }
                }
                guard current(), runtime.authorizedAdapter === adapter else { return }
                self.logDashboardStatus(action, adapter: adapter)
                let server = adapter.dashboardServerIPv4
                let step = runtime.recovery.observe(action, hasServer: server != nil)
                if step == .unavailable {
                    guard adapter.supportsSetup(.instrumentWiFi) else { return }
                    missingReplies += 1
                    self.log("兼容 Wi-Fi：恢复时状态未确认 \(missingReplies)/\(NiuDashboardAP.restartChecks)")
                    if missingReplies < NiuDashboardAP.restartChecks { continue }
                    if request.requireFreshStatus {
                        self.log("兼容 Wi-Fi：未取得新的授权仪表状态，停止启动重试")
                        return
                    }
                    if oldRoute, await stable(request.previousTarget, local: local) { request.finish(.retry(request.previousTarget)) }
                    return
                }
                missingReplies = 0
                if step == .poll { continue }
                let forceJoin = request.rejoin && runtime.ssid != nil &&
                    self.niuDashboardPresetSnapshot(for: .instrumentWiFi).1 != nil &&
                    Self.dashboardProfile?.join != false && Self.dashboardProfile?.info != false
                if step == .ready, let server, sameSSID != false, routed(server), !forceJoin {
                    guard await stable(server, local: local) else {
                        self.log("兼容 Wi-Fi：地址或路由仍在变化，等待稳定")
                        continue
                    }
                    self.log("兼容 Wi-Fi：热点路由稳定，重新连接仪表 TCP")
                    request.finish(.retry(server))
                    return
                }
                guard let ssid = runtime.ssid, let password = self.niuDashboardPresetSnapshot(for: .instrumentWiFi).1,
                      self.carAutoStartForegroundOK else {
                    self.log("兼容 Wi-Fi：自动恢复重加入未开始 ssid=\(runtime.ssid != nil) password=\(self.niuDashboardPresetSnapshot(for: .instrumentWiFi).1 != nil) foregroundOK=\(self.carAutoStartForegroundOK)")
                    return
                }
                if step == .reopen {
                    self.log("兼容 Wi-Fi：连续两次确认服务关闭且无仪表 IP，向原仪表请求开启热点")
                    let accepted = await withCheckedContinuation { continuation in
                        owner.reopenDashboard(for: peer, adapter: adapter) { continuation.resume(returning: $0) }
                    }
                    guard current() else { return }
                    self.log(accepted ? "兼容 Wi-Fi：仪表确认开启请求，等待服务就绪" : "兼容 Wi-Fi：开启请求未确认，仅复查状态")
                    continue
                }
                guard let server else { return }
                self.log(forceJoin ? "兼容 Wi-Fi：连续两次未收到 06/07，重新申请加入绑定热点"
                                   : "兼容 Wi-Fi：热点服务已就绪，重新加入绑定网络")
                var joined = false
                self.startNiuDashboardAutoJoin(ssid: ssid, password: password, adapter: adapter, generation: generation,
                        forceRequest: forceJoin,
                        live: { current() && runtime.authorizedAdapter === adapter &&
                            self.niuDashboardPresetSnapshot(for: .instrumentWiFi).1 == password },
                        onStatus: { self.log("兼容 Wi-Fi：" + $0) },
                    completion: { evidence, _ in joined = evidence != nil })
                await self.niuDashboardJoinTask?.value
                guard current(), joined, runtime.authorizedAdapter === adapter else { return }
                let target = adapter.dashboardServerIPv4 ?? server
                guard let address = ReceiverConfiguration.wifiIPv4Address(), ReceiverConfiguration.isBindable(address),
                      NiuDashboardAP.link(target, candidates: self.dashboardLinks())?.address == address else { continue }
                self.log("兼容 Wi-Fi：已重新加入并核实路由，恢复仪表视频")
                request.finish(.retry(target))
                return
            }
        }
    }

    @objc private func niuOutputDiagnosticEvent(_ notification: Notification) {
        guard let info = notification.userInfo,
              let rawKind = info[NiuOutput.diagnosticKindKey] as? String,
              let kind = NiuOutputDiagnosticKind(rawValue: rawKind),
              let rawSession = info[NiuOutput.diagnosticSessionKey] as? String,
              let sessionID = UUID(uuidString: rawSession) else { return }
        switch kind {
        case .sessionStarted:
            guard running, outputMode == .niu else { return }
            endDashboardRuntime()
            niuOutputSessionID = sessionID
            if info["dashboardAP"] as? Bool == true { beginDashboardRuntime(sessionID) }
            let mode = NiuWifiLinkSettings.load().mode
            pendingPhoneRoute = nil
            phoneRetrySource = nil
            phoneRetryGeneration = nil
            if mode == .phoneHotspot, let scope = phoneRouteScope(),
               let ip = info["phoneTarget"] as? String, let local = dashboardLink(ip, mode) {
                pendingPhoneRoute = (scope, ip, local.address)
                phoneRetrySource = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource as? NiuProjectionSessionCoordinator
                phoneRetryGeneration = phoneRetrySource?.projectionConnectionGeneration
            }
            niuOutputDiagnosticToken = activeNiuSetupDiagnosticToken(for: mode)
        case .dashboardRecovery:
            if let request = info["dashboardRecovery"] as? NiuDashboardRecoveryRequest {
                recoverDashboard(request, session: sessionID)
            }
        case .phoneAddressRecheck:
            if let request = info["recheck"] as? NiuPhoneAddressRecheck {
                recheckPhoneAddress(request, sessionID: sessionID)
            }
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
            if sessionID == niuOutputSessionID {
                dashboardRun = nil
                if let runtime = dashboardRuntime, runtime.session == sessionID {
                    networkStartupTask?.cancel()
                    if runtime.monitor != nil { log("兼容 Wi-Fi：重连后首帧已写入，继续投屏") }
                    runtime.recovery = NiuDashboardAP.Recovery()
                    monitorDashboard(runtime)
                    watchDashboardSource(runtime)
                }
            }
            if sessionID == niuOutputSessionID, let route = pendingPhoneRoute,
               route.scope == phoneRouteScope(), NiuWifiLinkSettings.load().mode == .phoneHotspot,
               let actual = info["phoneTarget"] as? String,
               dashboardLink(actual, .phoneHotspot)?.address == route.local {
                UserDefaults.standard.set(["scope": route.scope, "ip": actual, "local": route.local,
                                           "time": Date().timeIntervalSince1970] as [String: Any],
                                          forKey: phoneRouteCacheKey)
                pendingPhoneRoute = nil
            }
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
        case .firstFrameFailed, .stoppedWithoutRecovery:
            guard sessionID == niuOutputSessionID else { return }
            if dashboardRuntime != nil, let stage = sameDevice.startupDiagnostic {
                log("兼容 Wi-Fi：仪表连接结束时本机 CarPlay · " + stage)
            }
            endDashboardRuntime()
            // A manual startup may have no setup diagnostic. Clean up the actual
            // output independently of the diagnostic token, only for its own session.
            defer {
                if let message = info["dashboardFailure"] as? String, running, outputMode == .niu,
                   sessionID == niuOutputSessionID {
                    let context = dashboardRun
                    let retry = kind == .firstFrameFailed && context?.recoveringDashboard == false && context?.dashboard?.password != nil &&
                        context?.dashboard?.digest != nil && context?.dashboard?.vehicle != nil &&
                        UIApplication.shared.applicationState == .active &&
                        context.map { niuStartSelectionMatches($0) } == true
                    stop(holdDashboard: retry)
                    updateNiuStatus(message)
                    updateIndependentPanelState(status: message)
                    statusLabel.text = message
                    if retry, let context, niuStartSelectionMatches(context) {
                        log("兼容 Wi-Fi：首帧前连接中断，重新核实仪表热点并恢复一次")
                        _ = beginDashboardStartIfNeeded(kind: context.kind, recovering: true)
                    }
                } else if let message = info["phoneFailure"] as? String, running, outputMode == .niu,
                   sessionID == niuOutputSessionID {
                    stop()
                    updateNiuStatus(message)
                    updateIndependentPanelState(status: message)
                    statusLabel.text = message
                }
            }
            guard let token = niuOutputDiagnosticToken else { return }
            let tcpDone: Bool
            if let diagnostic = niuSetupDiagnostic {
                tcpDone = diagnostic.entries.contains {
                    $0.stage == .tcp && $0.status == .confirmed
                }
            } else {
                tcpDone = false
            }
            let detail: String
            if case .firstFrameFailed = kind {
                detail = tcpDone ? "启动或首帧未确认" : "仪表 TCP 连接未建立"
            } else {
                detail = "网络或仪表未恢复"
            }
            failActiveNiuSetupDiagnostic(token: token,
                                         stage: tcpDone ? .firstFrame : .tcp,
                                         detail: detail)
        }
    }

    // The embedded profile indicates what the signer was allowed to request, not
    // which entitlements were actually signed. Only report these two flags.
    private static let dashboardProfile: NiuDashboardAP.Profile? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let begin = data.range(of: Data("<plist".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: begin.upperBound..<data.endIndex),
              let root = try? PropertyListSerialization.propertyList(
                from: data.subdata(in: begin.lowerBound..<end.upperBound), format: nil) as? [String: Any],
              let flags = root["Entitlements"] as? [String: Any] else { return nil }
        return NiuDashboardAP.Profile(flags: flags)
    }()

    private static func dashboardNetwork() async -> NEHotspotNetwork? {
        guard dashboardProfile?.info != false else { return nil }
        return await NEHotspotNetwork.fetchCurrent()
    }

    private static func dashboardProfileHint() -> String {
        guard let profile = dashboardProfile else { return "描述文件未知" }
        return "描述文件 HotspotConfiguration=\(profile.join) wifi-info=\(profile.info)（仅供参考）"
    }

    private static var manualSSIDHint: String {
        CWL("当前签名不允许读取 Wi-Fi 名称。请在系统「设置 → 无线局域网」查看已连接的名称，手动填写或扫码导入。")
    }

    private static var dashboardJoinHint: String {
        if dashboardProfile?.join == false {
            return CWL("启动后按提示到系统「设置 → 无线局域网」手动加入仪表热点，看到蓝勾后返回 App，系统会自动复查连接。")
        }
        if dashboardProfile?.info == false {
            return CWL("启动后按系统提示加入仪表热点。当前签名无法读取网络名称，返回 App 后会自动复查仪表连接。")
        }
        return CWL("点击启动后自动开启仪表热点并连接。首次使用请按提示加入仪表 Wi-Fi。")
    }

    private func checkManualDashboardJoin(
        ssid: String, adapter: NiuHotspotAdapter, generation: UInt32,
        willStartProjection: Bool, recheck: NiuDashboardAP.JoinRecheck,
        current: @MainActor () -> Bool
    ) async -> (NiuDashboardAP.JoinEvidence?, String) {
        let changed = CWL("会话或网络已变化，请回到前台重新检测。")
        let wrong = CWL("当前连接的 Wi-Fi 与绑定的仪表热点不一致。")
        let noIP = CWL("尚未取得稳定的无线局域网 IPv4 地址，请稍后再试。")
        let noService = CWL("仪表尚未确认投屏服务已就绪，请检查仪表连接。")
        let noRoute = CWL("当前 Wi-Fi 无法到达已授权仪表，请核对连接的热点。")
        let first = await Self.dashboardNetwork()
        guard current() else { return (nil, changed) }
        if let name = first?.ssid, !name.utf8.elementsEqual(ssid.utf8) { return (nil, wrong) }
        // A manual join can finish before DHCP. Wait briefly for en0, never use
        // a cellular address or the saved dashboard IP as proof of association.
        var address = ReceiverConfiguration.wifiIPv4Address()
        for _ in 0..<10 {
            if let ip = address, NiuIPv4.isValid(ip), ReceiverConfiguration.isBindable(ip) { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard current() else { return (nil, changed) }
            address = ReceiverConfiguration.wifiIPv4Address()
        }
        guard let local = address, NiuIPv4.isValid(local),
              ReceiverConfiguration.isBindable(local) else { return (nil, noIP) }
        if first == nil, !recheck.canVerifyHiddenSSID(local: local) {
            return (nil, CWL("无法读取网络名称，且 Wi-Fi 地址未变化。已连接仪表热点时可点「立即检测」。"))
        }
        let previous = adapter.networkStatusRevision
        adapter.refreshNetworkStatus(generation: generation)
        for _ in 0..<20 {
            if adapter.networkStatusRevision != previous { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard current() else { return (nil, changed) }
        }
        let revision = adapter.networkStatusRevision
        guard revision != previous, adapter.dashboardTCPReady else { return (nil, noService) }
        try? await Task.sleep(nanoseconds: 500_000_000)
        let second = await Self.dashboardNetwork()
        guard current(), adapter.networkStatusRevision == revision, adapter.dashboardTCPReady
        else { return (nil, changed) }
        if let name = second?.ssid, !name.utf8.elementsEqual(ssid.utf8) { return (nil, wrong) }
        let secondLocal = ReceiverConfiguration.wifiIPv4Address()
        guard secondLocal == local, ReceiverConfiguration.isBindable(local) else { return (nil, noIP) }
        if first != nil, let name = second?.ssid {
            guard let server = adapter.dashboardServerIPv4 ?? niuExplicitDashboardManualTarget(),
                  NiuDashboardAP.link(server, candidates: dashboardLinks())?.address == local
            else { return (nil, noRoute) }
            return (.observed(name), "")
        }
        // With no readable name, also require a changed network or an explicit
        // tap, a fresh BLE endpoint, and a route via the stable Wi-Fi interface.
        guard recheck.canVerifyHiddenSSID(local: local) else { return (nil, changed) }
        guard let route = NiuDashboardAP.ManualRoute.verified(
            firstLocal: local, secondLocal: secondLocal, server: adapter.dashboardServerIPv4,
            revision: revision, previousRevision: previous, ready: adapter.dashboardTCPReady,
            candidates: dashboardLinks()) else { return (nil, noRoute) }
        // Some dashboards accept just one client. For immediate startup the
        // bound projection socket itself verifies the port, never a disposable probe.
        if !willStartProjection {
            let reachable = await Task.detached(priority: .userInitiated) {
                NiuProjectionPort.available(local: route.local, host: route.server, milliseconds: 1200)
            }.value
            guard current(), reachable else { return (nil, noRoute) }
        }
        let last = await Self.dashboardNetwork()
        guard current(), adapter.networkStatusRevision == revision, adapter.dashboardTCPReady,
              adapter.dashboardServerIPv4 == route.server,
              ReceiverConfiguration.wifiIPv4Address() == route.local,
              NiuDashboardAP.link(route.server, candidates: dashboardLinks())?.address == route.local,
              ReceiverConfiguration.isBindable(route.local) else { return (nil, changed) }
        if let name = last?.ssid, !name.utf8.elementsEqual(ssid.utf8) { return (nil, wrong) }
        return (.manual(route), "")
    }

    private func startNiuDashboardAutoJoin(
        ssid: String,
        password: String,
        adapter: NiuHotspotAdapter,
        generation: UInt32,
        progress: NiuSetupProgressController? = nil,
        willStartProjection: Bool = false,
        forceRequest: Bool = false,
        live: @escaping @MainActor () -> Bool,
        onStatus: @escaping @MainActor (String) -> Void,
        completion: @escaping @MainActor (NiuDashboardAP.JoinEvidence?, String) -> Void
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
        // Temporary joins expire on sleep or after 15 seconds in the background.
        // This path only uses the user's saved, bound WPA2 dashboard preset.
        config.joinOnce = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 75) { [weak self] in
            guard let self, self.niuDashboardJoinRequest == request, self.niuManualJoinRequest != request else { return }
            self.cancelNiuDashboardAutoJoin()
            ReceiverViewController.logNiuNetworkSetup("蓝牙配网：超时（自动加入）")
            if let diagnosticToken {
                self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                  stage: .networkJoin,
                                                  detail: "自动加入热点超时")
            }
            completion(nil, CWL("自动加入超时，未确认已加入目标 Wi-Fi。"))
        }
        niuDashboardJoinTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.niuDashboardJoinRequest == request else { return }
            @MainActor func currentAttempt() -> Bool {
                guard !Task.isCancelled, self.niuDashboardJoinRequest == request else { return false }
                guard live() else {
                    self.cancelNiuDashboardAutoJoin()
                    completion(nil, CWL("车辆会话、连接方式或预设绑定已变化，已取消自动入网。"))
                    return false
                }
                return true
            }
            var recheck = NiuDashboardAP.JoinRecheck(initialLocal: ReceiverConfiguration.wifiIPv4Address())
            var reason = CWL("暂时无法确认仪表 Wi-Fi 或本机地址。")
            let attempts = NiuDashboardAP.joinAttempts // v17: 有进度页也自动重试加入，不再试 1 次就转手动干等
            for index in 0..<attempts {
                if index > 0 {
                    onStatus(CWL("正在复查仪表热点，稍后重新加入…"))
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard currentAttempt() else { return }
                    guard self.carAutoStartForegroundOK else { break }
                    let previous = adapter.networkStatusRevision
                    adapter.refreshNetworkStatus(generation: generation)
                    for _ in 0..<16 {
                        if adapter.networkStatusRevision != previous { break }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        guard currentAttempt() else { return }
                    }
                    if adapter.networkStatusRevision == previous || !adapter.dashboardTCPReady {
                        // v17: 蓝牙状态可能滞后/残留，服务未就绪也继续申请加入，
                        // 热点刚拉起时系统加入本身就是验证，不再提前放弃。
                        self.log("兼容 Wi-Fi：蓝牙复查未就绪，仍重新申请加入（\(index)/2）")
                    } else {
                        self.log("兼容 Wi-Fi：复查服务就绪，重新核对入网（\(index)/2）")
                    }
                }
                let current = await Self.dashboardNetwork()
                guard currentAttempt() else { return }
                if (forceRequest && index == 0) || current?.ssid.utf8.elementsEqual(ssid.utf8) != true {
                    // v20: 后台车启动自动投屏放行前台门（手动路径仍须前台）。
                    guard self.carAutoStartForegroundOK else { break }
                    if Self.dashboardProfile?.join == false {
                        self.log("兼容 Wi-Fi：跳过自动加入，" + Self.dashboardProfileHint())
                        reason = CWL("当前签名不允许 App 自动加入热点，请手动连接。")
                        break
                    }
                    onStatus(CWL("正在请求系统加入仪表 Wi-Fi。如有系统提示，请点「加入」。"))
                    self.log("兼容 Wi-Fi：申请加入绑定热点（第\(index + 1)/\(attempts)轮），" + Self.dashboardProfileHint())
                    if index > 0 {
                        // v22: 上一轮 apply 成功却拿不到 IP/名称（17:17、17:19、
                        // 12:01 均如此），疑似系统残留旧关联使 apply 变空操作。
                        // 先删旧配置再重新 apply，强制重新关联+DHCP。
                        self.log("兼容 Wi-Fi：上一轮未拿到 IP，删除旧热点配置后重新申请加入")
                        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        guard currentAttempt() else { return }
                    }
                    let started = ProcessInfo.processInfo.systemUptime
                    do {
                        try await NEHotspotConfigurationManager.shared.apply(config)
                        let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                        self.log("兼容 Wi-Fi：系统入网 apply 成功 · \(elapsed)ms，等待本机 IP")
                    } catch {
                        guard currentAttempt() else { return }
                        let failure = error as NSError
                        let action = NiuDashboardAP.joinAction(hotspotError:
                            failure.domain == NEHotspotConfigurationErrorDomain ? failure.code : nil)
                        let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                        self.log("兼容 Wi-Fi：系统入网回执域 \(failure.domain) 码 \(failure.code) · \(elapsed)ms")
                        if action == .cancel {
                            self.cancelNiuDashboardAutoJoin()
                            self.cancelActiveNiuSetupDiagnostic(token: diagnosticToken, stage: .networkJoin, detail: "用户取消系统入网")
                            completion(nil, CWL("已取消加入仪表热点。"))
                            return
                        }
                        if action == .manual {
                            reason = CWL("系统未能自动加入热点（错误 {1}）。", [String(failure.code)])
                            // v17: 热点可能还没开始广播，系统回内部错误时
                            // 等下一轮重新申请，不再一次失败就转手动。
                            if index < attempts - 1 { continue }
                            break
                        }
                    }
                }
                guard currentAttempt() else { return }
                if Self.dashboardProfile?.info == false && current == nil {
                    // v17: 名称不可读不直接放弃，下面用仪表网段 IP 兜底确认。
                    self.log("兼容 Wi-Fi：Wi-Fi 名称不可读，改用本机 IP 核对入网")
                }
                onStatus(CWL("正在核对目标 Wi-Fi 和本机地址…"))
                var confirmation = NiuWiFiJoin.Confirmation(ssid: ssid)
                var fallbackCandidate: String? // v17: SSID 读不到时的 IP 兜底确认
                // The 75-second watchdog bounds all three attempts together.
                // v22: 前两轮缩短到约 8 秒采样，apply 成功却无 IP 时尽快
                // 升级到删配置重加，不让用户干等到手动取消；末轮仍等久。
                let samples = index == attempts - 1 ? 60 : 16
                if index < attempts - 1 {
                    onStatus(CWL("正在核对入网，未拿到 IP 会自动删旧配置重试，请勿取消…"))
                }
                for index in 0..<samples {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard currentAttempt() else { return }
                    let network = await Self.dashboardNetwork()
                    guard currentAttempt() else { return }
                    let local = ReceiverConfiguration.wifiIPv4Address()
                    if index == samples - 1 {
                        if let network {
                            reason = network.ssid.utf8.elementsEqual(ssid.utf8)
                                ? CWL("已识别仪表热点，尚未确认稳定的本机 IPv4 地址。")
                                : CWL("当前 Wi-Fi 与绑定的仪表热点不一致。")
                        } else {
                            reason = CWL("系统未提供当前 Wi-Fi 名称，请手动确认连接。")
                        }
                    }
                    // v17: 获取不到 Wi-Fi IP/名称时分开判断。名称读不到但本机已拿到
                    // 仪表网段 IPv4 且稳定两次，也算加入成功，不再干等到取消。
                    let server = adapter.dashboardServerIPv4 ?? "192.168.1.1"
                    let ipFallback = network == nil && local != nil &&
                        NiuIPv4.sameSubnet(local!, server, prefixLength: 24) &&
                        fallbackCandidate == local
                    if network == nil, let local,
                       NiuIPv4.sameSubnet(local, server, prefixLength: 24) {
                        fallbackCandidate = local
                    } else if network != nil {
                        fallbackCandidate = nil
                    }
                    if index % 8 == 7 {
                        self.log("兼容 Wi-Fi：入网核对 名称\(network == nil ? "不可读" : (network!.ssid.utf8.elementsEqual(ssid.utf8) ? "匹配" : "不一致")) 本机IP\(local == nil ? "无" : "有")")
                    }
                    guard confirmation.observe(network: network?.ssid, local: local) || ipFallback,
                          let local, ReceiverConfiguration.isBindable(local),
                          self.carAutoStartForegroundOK else { continue }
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
                    completion(.observed(ssid), CWL("已确认加入仪表热点「{1}」。", [ssid]))
                    return
                }
            }
            guard currentAttempt() else { return }
            guard let progress else {
                self.cancelNiuDashboardAutoJoin()
                completion(nil, reason)
                return
            }
            self.niuManualJoinRequest = request
            self.log("兼容 Wi-Fi：转手动确认 · " + reason)
            DispatchQueue.main.asyncAfter(deadline: .now() + 180) { [weak self] in
                guard let self, self.niuManualJoinRequest == request else { return }
                self.cancelNiuDashboardAutoJoin()
                completion(nil, CWL("等待手动连接超时，请重新启动投屏。"))
            }
            var lastProblem: String?
            while let tapped = await progress.waitForManualCheck(ssid: ssid, reason: reason) {
                guard self.niuManualJoinRequest == request, !Task.isCancelled else { return }
                guard self.carAutoStartForegroundOK,
                      UIApplication.shared.isProtectedDataAvailable || self.carBackgroundAutoStart else { continue }
                guard currentAttempt() else { return }
                let local = ReceiverConfiguration.wifiIPv4Address()
                recheck.observe(local: local, tapped: tapped)
                if local == nil && !tapped { continue }
                if tapped { onStatus(CWL("正在核对仪表服务和本机 Wi-Fi 地址…")) }
                let check = await self.checkManualDashboardJoin(
                    ssid: ssid, adapter: adapter, generation: generation,
                    willStartProjection: willStartProjection, recheck: recheck
                ) {
                    !Task.isCancelled && self.niuDashboardJoinRequest == request &&
                    // v20: 后台自动启动时锁屏 protectedData 不可用不作废手动复查。
                    self.carAutoStartForegroundOK &&
                    (UIApplication.shared.isProtectedDataAvailable || self.carBackgroundAutoStart) && live()
                }
                guard self.niuManualJoinRequest == request, !Task.isCancelled else { return }
                guard self.carAutoStartForegroundOK,
                      UIApplication.shared.isProtectedDataAvailable || self.carBackgroundAutoStart else { continue }
                guard currentAttempt() else { return }
                guard let evidence = check.0 else {
                    reason = check.1
                    if lastProblem != reason || tapped {
                        self.log("兼容 Wi-Fi：等待入网，继续自动复查 · " + reason)
                        lastProblem = reason
                    }
                    continue
                }
                if !tapped { self.log("兼容 Wi-Fi：自动复查通过，继续本次配网") }
                self.niuDashboardJoinTask = nil
                self.niuManualJoinRequest = nil
                self.niuDashboardJoinRequest = nil
                switch evidence {
                case .observed: self.log("兼容 Wi-Fi：手动复核通过，网络名匹配，本机地址和路由有效")
                case .manual:
                    self.log(willStartProjection
                        ? "兼容 Wi-Fi：已复查蓝牙和路由，使用正式连接验证 TCP 11119"
                        : "兼容 Wi-Fi：手动复核通过，网络名不可用，已核对蓝牙、路由和 TCP 服务")
                }
                completion(evidence, CWL("已核对仪表热点和本机地址。"))
                return
            }
        }
    }

    private func configureNiuNetwork(scanned: NiuNetworkProfile? = nil,
                                     confirmedAction: NiuProvisioningConfirmedAction? = nil,
                                     autoContext: NiuAutoProvisionContext? = nil) {
        guard !homePresetShortcutsLocked else {
            if autoContext != nil { finishNiuAutoProvisioning(message: CWL("当前正在投屏或等待入网，未自动配网。")) }
            return
        }
        niuProvisioningDispatchSnapshot = nil
        let mode = selectedNiuLinkMode
        if let autoContext {
            guard activeNiuAutoProvisioning?.token == autoContext.token else { return }
            guard niuStartSelectionMatches(autoContext) else {
                finishNiuAutoProvisioning(message: CWL("车辆或网络选择已变化，请重新启动投屏。"))
                return
            }
        }
        guard mode == .phoneHotspot || (mode == .instrumentWiFi && NiuDashboardAP.selected() &&
            autoContext?.dashboard != nil && confirmedAction != nil && scanned == nil &&
            NiuVideoSettings.load().model == NiuModelStore.load()) else {
            logNiuBlocked(.capabilityUnknown, mode: mode)
            let message = CWL("请先选择「外部 Wi-Fi」或「兼容 Wi-Fi」。")
            if autoContext != nil { finishNiuAutoProvisioning(message: message) } else { niuSetupNote(message) }
            return
        }
        let dashboardPreset = mode == .instrumentWiFi ? NiuBLEPreset.selected : nil
        if mode == .instrumentWiFi && dashboardPreset == nil {
            finishNiuAutoProvisioning(message: CWL("请在「蓝牙预设」选择本车仪表。"))
            return
        }
        let targetResolution = niuResolveProvisioningTarget()
        if case .conflict(let selectedName, _, let currentName, _) = targetResolution {
            logNiuBlocked(.vehicleMismatch, mode: mode)
            let message = CWL("当前车辆「{1}」已精确绑定其他蓝牙预设，与已选「{2}」不一致。请先在「蓝牙预设」切换到当前车辆；未发起配网或发送密码。", [currentName, selectedName])
            if autoContext != nil { finishNiuAutoProvisioning(message: message) } else { niuSetupNote(message) }
            return
        }
        niuProvisioningStartToken = nil
        niuProvisioningStartTarget = nil
        let source = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource
        let setup = (source as? NiuProjectionSessionCoordinator)?.networkSetup ?? (source as? NiuAuthorizedNetworkSetup)
        if let adapter = setup as? NiuHotspotAdapter, adapter.isNavigationBusy {
            logNiuBlocked(.navigationBusy, mode: mode)
            let message = NiuProvisioningHelpState.busy.message
            if autoContext != nil { finishNiuAutoProvisioning(message: message) } else { niuSetupNote(message) }
            return
        }
        let hasAuthorizedSession: Bool = {
            guard let source, let setup, source.projectionConnectionGeneration > 0,
                  setup.supportsSetup(mode), !setup.setupVehicleName.isEmpty else { return false }
            return true
        }()
        if confirmedAction != nil && !hasAuthorizedSession {
            logNiuBlocked(.notAuthorized, mode: mode)
            let message = NiuProvisioningHelpState.unsupportedVehicle.message
            if autoContext != nil { finishNiuAutoProvisioning(message: message) } else { niuSetupNote(message) }
            return
        }
        let attempt: NiuNetworkSetupAttempt? = hasAuthorizedSession && source != nil && setup != nil
            ? NiuNetworkSetupAttempt(mode: mode, generation: source!.projectionConnectionGeneration) : nil
        let dashboard = mode == .instrumentWiFi
        let modelIdentitySnapshot = NiuVideoSettings.load().model
        let hotspotCompatibility = NiuPhoneHotspotCompatibility.applies(model: modelIdentitySnapshot,
                                                                        mode: mode)
        let vehicle = setup?.setupVehicleName ?? NiuKqiCredentialVault.shared.selectedVehicle() ?? CWL("未登录小牛车辆")
        func submit(profileOverride: NiuNetworkProfile? = nil, autoJoinPreset: Bool, joinSsid: String?,
                    startAfterProvisioning: Bool = false, dialog: UIAlertController? = nil) {
            let profile = dashboard ? nil : (profileOverride ?? NiuNetworkProfile(ssid: dialog?.textFields?.first?.text ?? "",
                                                                                  password: dialog?.textFields?.last?.text ?? ""))
            dialog?.textFields?.last?.text = ""
            @MainActor func noteOrFinish(_ owner: ReceiverViewController, _ message: String) {
                if autoContext != nil || owner.activeNiuAutoProvisioning != nil {
                    owner.finishNiuAutoProvisioning(message: message)
                } else {
                    owner.niuSetupNote(message)
                }
            }
            if dashboard && (NiuBLEPreset.selected?.digest != dashboardPreset?.digest || !NiuDashboardAP.selected()) {
                noteOrFinish(self, CWL("蓝牙预设或连接方式已变化，请重新确认。"))
                return
            }
            let submitResolution = niuResolveProvisioningTarget()
            if case .conflict(let selectedName, _, let currentName, _) = submitResolution {
                logNiuBlocked(.vehicleMismatch, mode: mode)
                noteOrFinish(self, CWL("当前车辆「{1}」已精确绑定其他蓝牙预设，与已选「{2}」不一致。请先在「蓝牙预设」切换到当前车辆；未发起配网或发送密码。", [currentName, selectedName]))
                return
            }
            let submitTarget: (name: String, digest: String, automatic: Bool)?
            switch submitResolution {
            case .target(let name, let digest, let targetSource, _):
                submitTarget = (name, digest, targetSource == .boundCurrentVehicle)
            default:
                submitTarget = nil
            }
            let presenter = settingsNavigation?.topViewController ?? niuStartPresenter
            let bindingSnapshot = NiuWiFiJoin.name(mode)
            let modelSnapshot = headUnitOutput.selectedTitle
            let modelIdentityAtSubmit = modelIdentitySnapshot
            let presetIdentityAtSubmit = NiuVideoSettings.load().preset
            let importedVehicleSnapshot = importedVehicle?.id
            guard let initialSource = source, let initialSetup = setup, let attempt = attempt else {
                guard confirmedAction == nil else {
                    noteOrFinish(self, NiuProvisioningHelpState.unsupportedVehicle.message)
                    return
                }
                if !dashboard, profile?.valid != true {
                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：未发起（参数无效）")
                    noteOrFinish(self, CWL("名称需 1–32 字节，WPA2 密码需 8–63 个可打印 ASCII 字符。"))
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
                        noteOrFinish(self, CWL("绑定的仪表热点预设已变更或缺少可用密码，未请求加入。"))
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
                                                       importedVehicleSnapshot: importedVehicleSnapshot,
                                                       autoContext: autoContext)
                }
                return
            }
            var source = initialSource
            var setup = initialSetup
            var previousRevision = initialSetup.networkStatusRevision
            var observedPhoneHotspotRecovery = false
            @MainActor func protocolMatches(_ session: Int?, _ credential: Int?) -> Bool {
                guard let session, let credential else { return false }
                return NiuProvisioningCapabilityPolicy.protocolMatches(
                    mode: mode, model: modelIdentityAtSubmit, session: session, credential: credential)
            }
            @MainActor func contextMatches(_ owner: ReceiverViewController) -> Bool {
                let autoLive = autoContext == nil ||
                    (owner.activeNiuAutoProvisioning?.token == autoContext!.token &&
                     owner.niuAutoProvisioningContextMatches(owner, context: autoContext!))
                let settings = NiuVideoSettings.load()
                return owner.outputMode == .niu && !owner.running && !owner.waitingForNetwork &&
                    owner.selectedNiuLinkMode == mode &&
                    (!dashboard || (NiuDashboardAP.selected() && NiuBLEPreset.selected?.digest == dashboardPreset?.digest)) &&
                    (!startAfterProvisioning || owner.modeControl.selectedSegmentIndex == 1) &&
                    owner.headUnitOutput.selectedTitle == modelSnapshot &&
                    settings.model == modelIdentityAtSubmit &&
                    settings.preset == presetIdentityAtSubmit &&
                    owner.importedVehicle?.id == importedVehicleSnapshot &&
                    (owner.settingsNavigation != nil || autoContext != nil) && autoLive &&
                    NiuWiFiJoin.name(mode) == bindingSnapshot
            }
            @MainActor func live(_ owner: ReceiverViewController) -> Bool {
                guard contextMatches(owner) else { return false }
                let current = (source as? NiuProjectionSessionCoordinator)?.networkSetup ?? (source as? NiuAuthorizedNetworkSetup)
                let authenticated = owner.networkBluetooth?.networkProvisioningEvidence(matches: setup)
                return NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === source &&
                    source.projectionConnectionGeneration == attempt.generation &&
                    current === setup && setup.setupVehicleName == vehicle &&
                    authenticated?.peerDigest == submitTarget?.digest &&
                    protocolMatches(authenticated?.protocolVersion,
                                    NiuKqiCredentialVault.shared.projectionSummary()?.protocolVersion)
            }
            guard live(self) else {
                logNiuBlocked(.sessionChanged, mode: mode)
                ReceiverViewController.logNiuNetworkSetup("蓝牙配网：未发起（会话或模式已变化）")
                noteOrFinish(self, CWL("车辆、连接方式或手机热点资料已变化，请重新选择后再试。"))
                return
            }
            if !setup.supportsSetup(mode) {
                let summary = niuPresetVehicleIdentity()?.summary
                let evidence = networkBluetooth?.networkProvisioningEvidence(matches: setup)
                let verifiedFXProTicket = networkBluetooth?
                    .networkProvisioningVerifiedFXProTicket(matches: setup) ?? false
                let reason = NiuProvisioningCapabilityPolicy.failureReason(
                    mode: mode, flags: summary?.flags ?? [:],
                    sessionProtocolVersion: evidence?.protocolVersion ?? 0,
                    credentialProtocolVersion: summary?.protocolVersion ?? 0,
                    verifiedFXProTicket: verifiedFXProTicket,
                    model: NiuModelStore.load()) ?? .capabilityFlagMissing
                logNiuBlocked(reason, mode: mode)
                ReceiverViewController.logNiuNetworkSetup(
                    "蓝牙配网：未发起（车辆能力标记/协议/状态源核验未通过：\(reason.logLabel)）")
                noteOrFinish(self, reason.message)
                return
            }
            guard let target = submitTarget, let summary = niuPresetVehicleIdentity()?.summary,
                  summary.label == vehicle, setup.setupVehicleName == summary.label else {
                logNiuBlocked(submitTarget == nil ? .notAuthorized : .vehicleMismatch, mode: mode)
                noteOrFinish(self, submitTarget == nil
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
                if block == .capabilityUnsupported {
                    let evidence = networkBluetooth?.networkProvisioningEvidence(matches: setup)
                    let verifiedFXProTicket = networkBluetooth?
                        .networkProvisioningVerifiedFXProTicket(matches: setup) ?? false
                    let reason = NiuProvisioningCapabilityPolicy.failureReason(
                        mode: mode, flags: summary.flags,
                        sessionProtocolVersion: evidence?.protocolVersion ?? 0,
                        credentialProtocolVersion: summary.protocolVersion,
                        verifiedFXProTicket: verifiedFXProTicket,
                        model: NiuModelStore.load()) ?? .capabilityUnknown
                    logNiuBlocked(reason, mode: mode)
                    ReceiverViewController.logNiuNetworkSetup(
                        "蓝牙配网：未发起（发送前能力核验未通过：\(reason.logLabel)）")
                    noteOrFinish(self, reason.message)
                    return
                }
                ReceiverViewController.logNiuNetworkSetup("蓝牙配网：未发起（发送前核验未通过）")
                noteOrFinish(self, block.message)
                return
            }
            guard let request = attempt.request(profile, active: source.projectionConnectionGeneration) else {
                ReceiverViewController.logNiuNetworkSetup("蓝牙配网：未发起（参数无效或会话已变化）")
                noteOrFinish(self, CWL("名称需 1–32 字节，WPA2 密码需 8–63 个可打印 ASCII 字符。"))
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
                    noteOrFinish(self, CWL("绑定的仪表热点预设已变更或缺少可用密码，未请求加入。"))
                    return
                }
            }
            let joinLabel = (dashboard ? (autoJoinPreset ? "请求并加入" : "仅请求") : "提交")
                + (startAfterProvisioning ? "并配网后启动投屏" : "")
            ReceiverViewController.logNiuNetworkSetup("蓝牙配网：发起（\(joinLabel)）")
            let diagnosticToken = beginOrReuseNiuSubmissionDiagnostic(mode: mode)
            if autoContext != nil, self.activeNiuAutoProvisioning != nil {
                self.autoNiuProvisioningPresenter = presenter
            }
            let progress = NiuSetupProgressController()
            progress.modalPresentationStyle = .overFullScreen
            progress.modalTransitionStyle = .crossDissolve
            progress.message = startAfterProvisioning ? CWL("正在等待仪表确认，连接就绪后将自动开始投屏。") : CWL("正在等待仪表确认。")
            self.niuSetup = attempt
            self.niuSetupModel = modelIdentityAtSubmit
            self.niuSetupPreset = presetIdentityAtSubmit
            progress.onStop = { [weak self] in
                guard let self else { return }
                if self.niuSetup === attempt || self.niuProvisioningStartToken != nil {
                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：取消（用户停止等待）")
                    self.cancelActiveNiuSetupDiagnostic(token: diagnosticToken, detail: "用户停止等待")
                    self.networkBluetooth?.onPhoneHotspotPollingRecovered = nil
                    self.networkBluetooth?.cancelPhoneHotspotPollingRecovery("用户停止等待")
                    self.niuProvisioningStartToken = nil
                    self.niuProvisioningStartTarget = nil
                    if self.niuSetup === attempt {
                        self.niuSetup = nil
                        self.niuProvisioningDispatchSnapshot = nil
                    }
                    self.cancelNiuDashboardAutoJoin()
                    if autoContext != nil || self.activeNiuAutoProvisioning != nil {
                        self.cancelNiuAutoProvisioning(message: CWL("已取消Wi-Fi 自动配网。"))
                    }
                }
            }
            self.networkBluetooth?.onPhoneHotspotPollingRecovered = { [weak self] recoveredSource, recoveredAdapter in
                guard let self, self.niuSetup === attempt, mode == .phoneHotspot,
                      hotspotCompatibility,
                      let coordinator = recoveredSource as? NiuProjectionSessionCoordinator,
                      let recoveredSetup = coordinator.networkSetup,
                      (recoveredSetup as AnyObject) === (recoveredAdapter as AnyObject),
                      recoveredSetup.setupVehicleName == vehicle,
                      recoveredSetup.supportsSetup(mode),
                      NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === coordinator,
                      coordinator.projectionConnectionGeneration > 0,
                      let evidence = self.networkBluetooth?.networkProvisioningEvidence(matches: recoveredSetup),
                      evidence.peerDigest == snapshot.targetDigest,
                      protocolMatches(evidence.protocolVersion, summary.protocolVersion) else {
                    return false
                }
                let settings = NiuVideoSettings.load()
                let autoLive = autoContext == nil ||
                    (self.activeNiuAutoProvisioning?.token == autoContext!.token &&
                     self.niuAutoProvisioningContextMatches(self, context: autoContext!))
                guard self.outputMode == .niu, !self.running, !self.waitingForNetwork,
                      self.selectedNiuLinkMode == mode,
                      (!startAfterProvisioning || self.modeControl.selectedSegmentIndex == 1),
                      self.headUnitOutput.selectedTitle == modelSnapshot,
                      settings.model == modelIdentityAtSubmit,
                      settings.preset == presetIdentityAtSubmit,
                      self.importedVehicle?.id == importedVehicleSnapshot,
                      (self.settingsNavigation != nil || autoContext != nil), autoLive,
                      NiuWiFiJoin.name(mode) == bindingSnapshot,
                      attempt.rebindSameDevice(to: coordinator.projectionConnectionGeneration,
                                               activeGeneration: attempt.generation) else {
                    return false
                }
                source = coordinator
                setup = recoveredSetup
                previousRevision = recoveredSetup.networkStatusRevision
                recoveredAdapter.allowMissingPhoneTCP = startAfterProvisioning
                observedPhoneHotspotRecovery = false
                coordinator.invalidateNetworkSnapshot()
                ReceiverViewController.logNiuNetworkSetup(
                    "蓝牙配网：同设备重连并重新授权完成，代次已重绑为 \(coordinator.projectionConnectionGeneration)，继续只读轮询且不重发密码")
                return true
            }
            if !carBackgroundAutoStart || UIApplication.shared.applicationState == .active {
                presenter.present(progress, animated: true)
            } else {
                log("车启动自动投屏：后台配网中，不弹进度页")
            }
            @MainActor func finish(_ owner: ReceiverViewController, _ message: String) {
                owner.networkBluetooth?.onPhoneHotspotPollingRecovered = nil
                owner.networkBluetooth?.cancelPhoneHotspotPollingRecovery("配网等待结束")
                owner.niuSetup = nil
                owner.niuProvisioningDispatchSnapshot = nil
                owner.niuProvisioningStartToken = nil
                owner.niuProvisioningStartTarget = nil
                let finishMessage = { [weak owner] in
                    guard let owner else { return }
                    if autoContext != nil || owner.activeNiuAutoProvisioning != nil {
                        owner.finishNiuAutoProvisioning(message: message)
                    } else {
                        owner.niuSetupNote(message)
                    }
                }
                if progress.presentingViewController != nil {
                    progress.dismiss(animated: true) { finishMessage() }
                } else {
                    finishMessage()
                }
            }
            @MainActor func startOnce(_ owner: ReceiverViewController, address: String,
                                      revision: UInt64, binding: String?, discoveredLocal: String? = nil,
                                      discoveryDeadline: TimeInterval? = nil) {
                guard owner.niuSetup === attempt, owner.isNiuProvisioningUIActive(presenter),
                      !owner.running, !owner.waitingForNetwork, owner.niuAutoStartIdentityAvailable,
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
                owner.networkBluetooth?.onPhoneHotspotPollingRecovered = nil
                owner.networkBluetooth?.cancelPhoneHotspotPollingRecovery(nil)
                let target = ProvisioningStartTarget(
                    address: address, mode: mode, generation: attempt.generation,
                    sourceIdentity: ObjectIdentifier(source as AnyObject), vehicle: vehicle,
                    revision: revision, binding: binding, discoveredLocal: discoveredLocal,
                    discoveryDeadline: discoveryDeadline)
                let token = UUID()
                owner.niuProvisioningStartToken = token
                owner.niuSetup = nil
                owner.niuProvisioningDispatchSnapshot = nil
                owner.niuProvisioningStartTarget = nil
                @MainActor func begin() {
                    guard owner.niuProvisioningStartToken == token else { return }
                    owner.niuProvisioningStartToken = nil
                    guard owner.isNiuProvisioningUIActive(presenter), !owner.running,
                          !owner.waitingForNetwork, owner.niuAutoStartIdentityAvailable,
                          owner.modeControl.selectedSegmentIndex == 1,
                          owner.headUnitOutput.selectedTitle == modelSnapshot,
                          owner.importedVehicle?.id == importedVehicleSnapshot,
                          owner.carBackgroundAutoStart || presenter.presentedViewController == nil, live(owner) else {
                        owner.niuProvisioningStartTarget = nil
                        finish(owner, NiuProvisioningStartBlock.inactiveUI.message)
                        return
                    }
                    owner.niuProvisioningStartTarget = target
                    guard owner.niuProvisioningTarget(for: mode) == address else {
                        owner.niuProvisioningStartTarget = nil
                        finish(owner, CWL("本次配网地址、预设或本机网络已变化，未自动启动投屏，也不会回退到旧手动 IP；请核对后手动启动。"))
                        return
                    }
                    owner.waitingForNetwork = false
                    owner.modeControl.isEnabled = true
                    owner.setEditing(true)
                    owner.startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
                    owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                   at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                        let now = ProcessInfo.processInfo.systemUptime
                        diagnostic.complete(.address, at: now)
                        if mode == .phoneHotspot || dashboard {
                            if dashboard || discoveredLocal == nil { diagnostic.complete(.networkJoin, at: now) }
                            // A BLE address or a discovery probe is not the projection socket.
                            diagnostic.pending(.tcp, detail: "等待实连 TCP 11119", at: now)
                        } else {
                            diagnostic.complete(.networkJoin, at: now)
                            diagnostic.complete(.tcp, at: now)
                            diagnostic.begin(.firstFrame, at: now)
                            diagnostic.pending(.firstFrame, detail: "等待首帧写入", at: now)
                        }
                    }
                    @MainActor func launchStart() {
                        guard !owner.running, !owner.waitingForNetwork else { return }
                        if dashboard { owner.dashboardRun = autoContext }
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
                    if autoContext != nil {
                        owner.prepareNiuAutoProvisioningForStart {
                            if let autoContext, autoContext.dashboard != nil {
                                guard owner.carAutoStartForegroundOK,
                                      owner.niuStartSelectionMatches(autoContext),
                                      owner.niuProvisioningTarget(for: mode) == address else {
                                    owner.niuProvisioningStartTarget = nil
                                    owner.updateNiuStatus(CWL("车辆或网络状态已变化，请重新启动投屏。"))
                                    return
                                }
                            }
                            launchStart()
                        }
                    } else {
                        launchStart()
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
            let phoneCompatibilityTimeout = mode == .phoneHotspot && hotspotCompatibility &&
                setup is NiuHotspotAdapter
            let restart = dashboard && autoContext?.recheckDashboard == true && joinPasswordSnapshot != nil
            // Rechecks use a separate, finite budget. The original open request is sent at most once.
            let acknowledgementTimeout: TimeInterval = setup is NiuHotspotAdapter
                ? (phoneCompatibilityTimeout ? NiuHotspotAdapter.fxPhoneHotspotCompatibilityAcknowledgementTimeout : (restart ? NiuDashboardAP.restartTimeout : 5))
                : 20
            DispatchQueue.main.asyncAfter(deadline: .now() + acknowledgementTimeout) { [weak self] in
                guard let self, self.niuSetup === attempt, !attempt.acknowledged else { return }
                self.networkBluetooth?.cancelPhoneHotspotPollingRecovery("等待车辆确认超时")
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
            let receiveReply: (NiuNetworkReply) -> Void = { [weak self] reply in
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
                    (setup as? NiuHotspotAdapter)?.allowMissingPhoneTCP =
                        mode == .phoneHotspot && startAfterProvisioning &&
                        (decision == .accepted || decision == .observing)
                    if let reason = NiuProvisioningBlockReason.from(reply: reply, mode: mode) {
                        ReceiverViewController.logNiuNetworkSetup("蓝牙配网：回执分类（\(reason.logLabel)）")
                    }
                    let replyNow = ProcessInfo.processInfo.systemUptime
                    self.updateNiuSetupDiagnostic(token: diagnosticToken, at: replyNow) { diagnostic in
                        switch reply {
                        case .dashboardResumed:
                            diagnostic.skip(.configurationSubmission)
                            diagnostic.begin(.configurationReuse, at: replyNow)
                            diagnostic.complete(.configurationReuse, at: replyNow)
                            diagnostic.begin(.tcp, at: replyNow)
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
                        case .rejected: failureDetail = mode == .phoneHotspot ? "配网提交未获确认或已被拒绝" : "车辆拒绝"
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
                    let extraWait = NiuPhoneHotspotCompatibility.followUpBudget(
                        mode: mode, decision: decision, startRequested: startAfterProvisioning,
                        discoveryBudget: NiuPhoneHotspotTcpWait.budget)
                    if mode == .phoneHotspot, hotspotCompatibility,
                       decision == .accepted || decision == .observing {
                        let captured = self.networkBluetooth?
                            .capturePhoneHotspotPollingRecoveryBinding(matches: setup, extraWait: extraWait) ?? false
                        if !captured {
                            ReceiverViewController.logNiuNetworkSetup(
                                "蓝牙配网：手机热点兼容只读轮询未建立同设备恢复快照")
                        }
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
                            : (hotspotCompatibility
                                ? CWL("未收到配网确认，正在读取仪表状态，不会重发密码…")
                                : CWL("车辆正在入网（观察中），仅复查状态，未重复发送密码…"))
                    case .dashboardResumed:
                        submitted = false
                        waiting = CWL("仪表热点已开启，正在复查 TCP 服务和仪表地址…")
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
                        waiting = hotspotCompatibility
                            ? CWL("仪表已收到热点资料，请保持 App 在前台。")
                            : CWL("车辆已确认，等待连接网络和 TCP 服务…")
                    }
                    progress.readingAddress = submitted
                    progress.message = waiting
                    (source as? NiuProjectionSessionCoordinator)?.invalidateNetworkSnapshot()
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
                    let settled = DispatchTime.now() + (submitted && !hotspotCompatibility && !dashboard ? 1.0 : 0.0)
                    let deadline = settled + route.budget
                    var followUpMessage: String?
                    var discoveredPeer: (address: String, local: String, expires: TimeInterval)?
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
                        if extraWait > 0, live(self),
                           self.niuPhoneHotspotVehicleReadiness(source: source) != .networkFailed {
                            let routes = self.niuLocalCandidates(for: .phoneHotspot)
                            guard routes.count == 1, let route = routes.first else {
                                let message = routes.isEmpty
                                    ? CWL("未找到可用的热点连接。请让 iPhone 和仪表连接同一个外部 Wi-Fi。")
                                    : CWL("检测到多个热点接口，无法确定仪表所在网络，请检查后重试。")
                                self.failActiveNiuSetupDiagnostic(token: diagnosticToken, stage: .networkJoin,
                                                                 detail: message)
                                finish(self, message)
                                return
                            }
                            let local = route.address
                            let sharedWiFi = NiuLocalLinkPolicy.role(forInterface: route.interface) == .wifi
                            let accepted = decision == .accepted
                            let message = sharedWiFi
                                ? CWL("已连接 Wi-Fi，正在通过蓝牙读取仪表 IP。请确认仪表与 iPhone 使用同一个热点。")
                                : (accepted
                                    ? CWL("正在继续读取仪表 IP，同时查找手机热点内的仪表。请保持 App 在前台。")
                                    : CWL("未收到配网确认，正在继续读取仪表 IP。请保持 App 在前台，不会重发密码。"))
                            followUpMessage = message
                            progress.readingAddress = accepted
                            progress.message = message
                            self.log(message)
                            let expires = ProcessInfo.processInfo.systemUptime + extraWait
                            DispatchQueue.main.asyncAfter(deadline: .now() + extraWait) { [weak self] in
                                guard let self, self.niuSetup === attempt else { return }
                                let reason = sharedWiFi
                                    ? CWL("未取得同网段的仪表 IP。请核对 Wi-Fi 预设，确认 iPhone 和仪表都已连接同一热点，或在连接设置中填写仪表 IP。")
                                    : (accepted
                                        ? CWL("未取得可用的仪表 IP 或 TCP 11119 未响应，请检查仪表连接后重试。")
                                        : CWL("仪表未确认热点配置，也未返回可用 IP。请核对个人热点名称和密码后重试。"))
                                self.failActiveNiuSetupDiagnostic(token: diagnosticToken, stage: .address, detail: reason)
                                finish(self, reason)
                            }
                            // Without a setup ACK only the authorized vehicle's fresh status can start projection.
                            // External hotspots may contain unrelated clients. Only poll the authorized vehicle.
                            guard accepted, !sharedWiFi else { return }
                            let history = self.phoneHistoryCandidate()
                            let search = Task.detached(priority: .userInitiated) { () -> String? in
                                var peers = NiuPhoneHotspotPeers()
                                return peers.next(local: local, history: history, previous: nil,
                                                  deadline: expires, active: { !Task.isCancelled })
                            }
                            self.phoneSearch = search
                            Task { @MainActor [weak self] in
                                let candidate = await search.value
                                guard let self, self.niuSetup === attempt, let candidate else { return }
                                discoveredPeer = (candidate, local, expires)
                            }
                            return
                        }
                        if hotspotCompatibility {
                            ReceiverViewController.logNiuNetworkSetup("蓝牙配网：超时（手机热点兼容模式等待网络和 TCP）")
                            self.logNiuBlocked(.timedOut, mode: mode)
                            self.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                             detail: "手机热点兼容模式等待网络/TCP/地址超时",
                                                             at: ProcessInfo.processInfo.systemUptime)
                            finish(self, startAfterProvisioning ? NiuProvisioningStartBlock.timeout.message
                                : CWL("18 秒内未能确认仪表地址和投屏服务，未自动重发密码。请确认两台设备连接了同一个允许设备互访的外部 Wi-Fi，再重试。"))
                            return
                        }
                        if dashboard {
                            self.failActiveNiuSetupDiagnostic(token: diagnosticToken, stage: .tcp,
                                detail: "等待仪表热点或投屏服务就绪超时")
                            finish(self, CWL("仪表未在时限内确认热点和投屏服务已就绪。请检查仪表投屏状态后重试。"))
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
                    var interruptionStartedAt: TimeInterval?
                    var loggedCompatibilityPoll = false
                    var lastPhoneStatus: String?
                    @MainActor func poll(_ owner: ReceiverViewController, requestAt: DispatchTime) {
                        guard owner.niuSetup === attempt else { return }
                        // Observe asynchronous replies between reads, including the last
                        // response before the deadline. Never resubmit the Wi-Fi profile.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak owner] in
                            // The main-queue timeout either ends this attempt or starts the
                            // bounded follow-up. Keep a single poll loop across that boundary.
                            guard let owner, owner.niuSetup === attempt, !autoJoinStarted else { return }
                            if extraWait > 0, UIApplication.shared.applicationState == .background {
                                owner.cancelActiveNiuSetupDiagnostic(token: diagnosticToken, detail: "配网期间切到后台")
                                finish(owner, CWL("配网期间切到后台，已停止等待。请保持 App 在前台并重试。"))
                                return
                            }
                            if !live(owner) {
                                let recoveryActive = mode == .phoneHotspot && hotspotCompatibility &&
                                    (owner.networkBluetooth?.phoneHotspotPollingRecoveryIsActive(
                                        expectedPeerDigest: snapshot.targetDigest,
                                        accountVehicle: snapshot.accountVehicle,
                                        mode: mode,
                                        model: modelIdentityAtSubmit,
                                        preset: presetIdentityAtSubmit) == true)
                                let sameContext = contextMatches(owner)
                                if recoveryActive && sameContext {
                                    observedPhoneHotspotRecovery = true
                                    interruptionStartedAt = nil
                                    progress.message = CWL("蓝牙连接中断，正在有限自动重连同一已选仪表并重新授权（最多 4 次）；不会重发密码…")
                                    poll(owner, requestAt: requestAt)
                                    return
                                }
                                var reason = sameContext ? "车辆授权或连接代次变化" : "界面、车型或网络预设变化"
                                if sameContext, mode == .phoneHotspot, hotspotCompatibility,
                                   decision == .accepted || decision == .observing,
                                   NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === source,
                                   let interruption = owner.networkBluetooth?.phoneHotspotPollInterruption(
                                       matches: setup, digest: snapshot.targetDigest, generation: attempt.generation) {
                                    let now = ProcessInfo.processInfo.systemUptime
                                    let began = interruptionStartedAt ?? now
                                    if interruption.mayWait(elapsed: now - began) {
                                        if interruptionStartedAt == nil {
                                            owner.log(interruption == .partialResponse
                                                ? "手机热点配网：等待完整蓝牙回执" : "手机热点配网：等待同设备蓝牙断开回调")
                                        }
                                        interruptionStartedAt = began
                                        // No queries, credentials, address consumption or start until live() passes.
                                        poll(owner, requestAt: requestAt)
                                        return
                                    }
                                    switch interruption {
                                    case .partialResponse: reason = "蓝牙回执不完整，等待超时"
                                    case .disconnectPending: reason = "蓝牙已断开，未进入同设备恢复"
                                    case .invalidResponse: reason = "仪表回执拒绝、忙碌或无效"
                                    case .sessionChanged: break
                                    }
                                }
                                let failure = owner.networkBluetooth?.phoneHotspotPollingRecoveryFailure
                                owner.networkBluetooth?.cancelPhoneHotspotPollingRecovery(reason)
                                owner.cancelActiveNiuSetupDiagnostic(token: diagnosticToken, detail: reason)
                                finish(owner, observedPhoneHotspotRecovery
                                    ? (failure ?? CWL("蓝牙同设备自动重连未成功，已停止等待；不会重发密码，请手动重试。"))
                                    : CWL("{1}，停止等待。", [reason]))
                                return
                            }
                            interruptionStartedAt = nil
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
                                        guard let adapter else {
                                            finish(owner, NiuProvisioningStartBlock.notAccepted.message)
                                            return
                                        }
                                        owner.startNiuDashboardAutoJoin(
                                            ssid: joinSSID, password: passwordSnapshot,
                                            adapter: adapter, generation: attempt.generation,
                                            progress: progress, willStartProjection: startAfterProvisioning,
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
                                            completion: { [weak owner] evidence, message in
                                                guard let owner, owner.niuSetup === attempt else { return }
                                                guard let evidence else {
                                                    owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                        stage: .networkJoin, detail: "未完成仪表热点入网")
                                                    finish(owner, message)
                                                    return
                                                }
                                                let observedSSID: String?
                                                let manualRoute: NiuDashboardAP.ManualRoute?
                                                switch evidence {
                                                case .observed(let name):
                                                    observedSSID = name
                                                    manualRoute = nil
                                                case .manual(let route):
                                                    observedSSID = nil
                                                    manualRoute = route
                                                }
                                                owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                    at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                                                    let now = ProcessInfo.processInfo.systemUptime
                                                    diagnostic.complete(.networkJoin, at: now)
                                                    diagnostic.complete(.address, at: now)
                                                    if startAfterProvisioning {
                                                        diagnostic.begin(.tcp, at: now)
                                                        diagnostic.pending(.tcp, detail: "等待正式连接仪表 TCP", at: now)
                                                    } else {
                                                        diagnostic.complete(.tcp, at: now)
                                                    }
                                                }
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
                                                @MainActor func evaluateStart(server: String?) {
                                                    let candidates = owner.dashboardLinks()
                                                    let freshTCP = adapter.dashboardTCPReady == true &&
                                                        setup.networkStatusRevision != previousRevision
                                                    let confirmedLocal = ReceiverConfiguration.wifiIPv4Address()
                                                    let currentBinding = NiuWiFiJoin.name(mode)
                                                    let result = NiuProvisioningStartGate.dashboardTarget(
                                                        decision: decision, freshTCP: freshTCP,
                                                        providerReady: true,
                                                        generation: source.projectionConnectionGeneration,
                                                        expectedGeneration: attempt.generation,
                                                        serverIPv4: server, candidates: candidates,
                                                        joinedSSID: observedSSID, boundSSID: currentBinding,
                                                        confirmedLocal: confirmedLocal,
                                                        active: owner.isNiuProvisioningUIActive(presenter),
                                                        sessionMatches: live(owner), manualRoute: manualRoute,
                                                        currentRevision: adapter.networkStatusRevision)
                                                    switch result {
                                                    case .success(let address):
                                                        if let observedSSID {
                                                            owner.recordNiuWLANConfirmed(
                                                                ssid: observedSSID, mode: mode,
                                                                verifiedCurrentNetwork: true,
                                                                submittedPassword: joinPasswordSnapshot)
                                                        }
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
                                                                  binding: currentBinding, discoveredLocal: manualRoute?.local)
                                                    case .failure(let block):
                                                        finish(owner, block.message)
                                                    }
                                                }
                                                if manualRoute != nil {
                                                    evaluateStart(server: adapter.dashboardServerIPv4)
                                                } else if !restart, let reportedServer = adapter.dashboardServerIPv4 {
                                                    evaluateStart(server: reportedServer)
                                                } else {
                                                    // Missing IP must never fall back to a generic .1 gateway guess.
                                                    // Re-read the authorized status once after joining the AP and
                                                    // only use a reported/saved legal target through the route gate.
                                                    progress.message = CWL("已加入仪表热点，正在复查授权状态与仪表地址…")
                                                    // v17: 加入后蓝牙状态/地址可能滞后，复查重试而不是一次失败就放弃。
                                                    @MainActor func refreshAfterJoin(_ remaining: Int) {
                                                        let revisionBeforeRefresh = setup.networkStatusRevision
                                                        adapter.refreshNetworkStatus(generation: attempt.generation) { fresh in
                                                            DispatchQueue.main.async {
                                                                guard owner.niuSetup === attempt else { return }
                                                                guard live(owner) else {
                                                                    finish(owner, CWL("车辆或网络选择已变化，请重新启动投屏。"))
                                                                    return
                                                                }
                                                                let ready = fresh && setup.networkStatusRevision != revisionBeforeRefresh &&
                                                                    adapter.dashboardTCPReady
                                                                if ready, let target = adapter.dashboardServerIPv4 ??
                                                                    owner.niuExplicitDashboardManualTarget() {
                                                                    evaluateStart(server: target)
                                                                    return
                                                                }
                                                                if remaining > 1 {
                                                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                                                                        guard owner.niuSetup === attempt else { return }
                                                                        refreshAfterJoin(remaining - 1)
                                                                    }
                                                                    return
                                                                }
                                                                if ready {
                                                                    owner.failActiveNiuSetupDiagnostic(
                                                                        token: diagnosticToken, stage: .address,
                                                                        detail: "未读到仪表地址",
                                                                        at: ProcessInfo.processInfo.systemUptime)
                                                                    finish(owner, NiuProvisioningStartBlock.missingAddress.message)
                                                                } else {
                                                                    finish(owner, CWL("仪表热点状态已变化，请重新启动投屏。"))
                                                                }
                                                            }
                                                        }
                                                    }
                                                    refreshAfterJoin(6)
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
                                    finish(owner, CWL("仪表热点已就绪。请在 iPhone「设置 → Wi-Fi」加入仪表网络，再到「Wi-Fi 预设 → 兼容 Wi-Fi → 编辑网络」保存并绑定，之后点击启动即可自动连接。"))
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
                            let coordinator = source as? NiuProjectionSessionCoordinator
                            coordinator?.updateContext(mode: mode, localAddresses: owner.niuLocalCandidates(for: mode).map(\.address))
                            if setup.networkStatusRevision != previousRevision, let coordinator {
                                if mode == .phoneHotspot, let summary = coordinator.phoneStatusSummary,
                                   summary != lastPhoneStatus {
                                    owner.log("手机热点状态 · \(summary)")
                                    lastPhoneStatus = summary
                                }
                                switch coordinator.state {
                                case .networkFailed:
                                    ReceiverViewController.logNiuNetworkSetup("蓝牙配网：失败（车辆网络失败）")
                                    owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                      stage: .networkJoin,
                                                                      detail: "车辆网络失败",
                                                                      at: ProcessInfo.processInfo.systemUptime)
                                    finish(owner, hotspotCompatibility
                                        ? CWL("车辆加入外部 Wi-Fi 失败，请核对所用热点的名称与密码，未自动重发。")
                                        : CWL("仪表入网失败，请检查热点名称与密码。"))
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
                                    progress.message = followUpMessage ?? waiting
                                    owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                                   at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                                        let now = ProcessInfo.processInfo.systemUptime
                                        diagnostic.pending(.networkJoin,
                                                           detail: hotspotCompatibility ? "车辆正在加入手机热点，仅复查" : "仪表正在入网，仅复查",
                                                           at: now)
                                    }
                                case .waitingForTCP:
                                    progress.message = hotspotCompatibility
                                        ? CWL("车辆已加入外部 Wi-Fi，等待 TCP 11119 就绪并上报当前 IPv4…")
                                        : CWL("仪表已入网，等待 TCP 服务就绪…")
                                    owner.updateNiuSetupDiagnostic(token: diagnosticToken,
                                                                   at: ProcessInfo.processInfo.systemUptime) { diagnostic in
                                        let now = ProcessInfo.processInfo.systemUptime
                                        diagnostic.complete(.networkJoin, at: now)
                                        diagnostic.begin(.tcp, at: now)
                                        diagnostic.pending(.tcp, detail: hotspotCompatibility ? "等待 TCP 11119 就绪与当前 IPv4" : "等待 TCP 就绪", at: now)
                                    }
                                case .usable:
                                    progress.message = hotspotCompatibility
                                        ? CWL("正在核对车辆上报的当前 IPv4、热点网段和路由…")
                                        : CWL("正在核对本次仪表 IP、本机网段和路由…")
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
                                        let candidates = ReceiverConfiguration.localIPv4Interfaces().map {
                                            NiuLocalLinkCandidate(interface: $0.name, address: $0.address,
                                                                  prefixLength: $0.prefixLength)
                                        }
                                        let currentInfo = source.currentWiFiProjectionInfo()
                                        let authenticated = owner.networkBluetooth?
                                            .networkProvisioningEvidence(matches: setup)
                                        let sameAuthenticatedVehicleAndSession = live(owner) &&
                                            authenticated != nil &&
                                            authenticated?.peerDigest == snapshot.targetDigest &&
                                            protocolMatches(authenticated?.protocolVersion, summary.protocolVersion) &&
                                            source.projectionConnectionGeneration == attempt.generation
                                        let activeCompatibilityRequest = mode == .phoneHotspot &&
                                            hotspotCompatibility && attempt.mode == .phoneHotspot &&
                                            (setup as? NiuHotspotAdapter)?.isPhoneHotspotCompatibilityAttempt == true
                                        let earlyEvidence = NiuPhoneHotspotEarlyStartPolicy.evidence(
                                            userConfirmed: snapshot.userConfirmed &&
                                                owner.niuProvisioningDispatchSnapshot == snapshot,
                                            mode: mode,
                                            activeCompatibilityRequest: activeCompatibilityRequest,
                                            freshFullyParsedVehicleState: setup.networkStatusRevision != previousRevision &&
                                                source.projectionInfoReady && currentInfo != nil,
                                            sameAuthenticatedVehicleAndSession: sameAuthenticatedVehicleAndSession,
                                            info: currentInfo,
                                            candidates: candidates)
                                        let earlyAllowed = decision == .observing &&
                                            mode == .phoneHotspot &&
                                            NiuPhoneHotspotEarlyStartPolicy.permits(earlyEvidence)
                                        guard decision.mayAutoStartAfterReady || earlyAllowed else {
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
                                        let result = NiuProvisioningStartGate.nonDashboardTarget(
                                            mode: mode, decision: decision,
                                            providerReady: source.projectionInfoReady,
                                            generation: source.projectionConnectionGeneration,
                                            expectedGeneration: attempt.generation,
                                            info: currentInfo,
                                            candidates: candidates,
                                            active: owner.isNiuProvisioningUIActive(presenter),
                                            sessionMatches: live(owner),
                                            earlyPhoneHotspotObserving: decision == .observing && earlyAllowed
                                                ? earlyEvidence : nil)
                                        switch result {
                                        case .success(let address):
                                            if decision == .observing {
                                                guard earlyAllowed,
                                                      attempt.authorizePhoneHotspotObservingStart(earlyEvidence) else {
                                                    owner.failActiveNiuSetupDiagnostic(token: diagnosticToken,
                                                                                      stage: .tcp,
                                                                                      detail: "提前观察结果未满足自动启动条件",
                                                                                      at: ProcessInfo.processInfo.systemUptime)
                                                    finish(owner, NiuProvisioningStartBlock.notAccepted.message)
                                                    return
                                                }
                                            }
                                            if currentInfo?.tcpReady == true {
                                                owner.recordNiuWLANConfirmed(ssid: profile?.ssid, mode: mode, submittedPassword: profile?.password)
                                            } else {
                                                ReceiverViewController.logNiuNetworkSetup("已获得仪表地址，待实连 TCP 11119")
                                            }
                                            let eligible = NiuLocalLinkPolicy.routes(candidates, for: mode)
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
                                    finish(owner, hotspotCompatibility
                                        ? CWL("手机热点兼容模式完成：车辆已入网，TCP 11119 就绪，已记录本次上报 IPv4（仅本次，不缓存、不使用默认网关）。请启动投屏；手填 IP 仍优先。")
                                        : CWL("仪表已入网，TCP 服务就绪。请启动投屏，手填 IP 仍优先。"))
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
                            // Prefer a fresh BLE address. Drain any in-flight status read before
                            // snapshotting the revision for a discovery result and dismissing the page.
                            if let peer = discoveredPeer {
                                if (setup as? NiuHotspotAdapter)?.phoneStatusReadPending == true {
                                    poll(owner, requestAt: requestAt)
                                    return
                                }
                                discoveredPeer = nil
                                if ProcessInfo.processInfo.systemUptime < peer.expires,
                                   owner.niuPhoneHotspotVehicleReadiness(source: source) != .networkFailed,
                                   owner.dashboardLink(peer.address, mode)?.address == peer.local {
                                    startOnce(owner, address: peer.address, revision: setup.networkStatusRevision,
                                              binding: bindingSnapshot, discoveredLocal: peer.local,
                                              discoveryDeadline: peer.expires)
                                    return
                                }
                            }
                            if DispatchTime.now() >= requestAt {
                                if hotspotCompatibility, !loggedCompatibilityPoll {
                                    loggedCompatibilityPoll = true
                                    ReceiverViewController.logNiuNetworkSetup(
                                        "蓝牙配网：手机热点兼容只读轮询（1 秒间隔，首轮 18 秒，不重发密码）")
                                }
                                setup.refreshNetworkStatus(generation: attempt.generation)
                                poll(owner, requestAt: .now() + route.delay(first: false))
                            } else {
                                poll(owner, requestAt: requestAt)
                            }
                        }
                    }
                    poll(self, requestAt: dashboard ? settled : settled + route.delay(first: submitted))
                }
            }
            guard restart, let adapter = setup as? NiuHotspotAdapter else {
                setup.submitNetwork(request, generation: attempt.generation, completion: receiveReply)
                return
            }
            progress.message = CWL("正在复查仪表热点和 TCP 服务…")
            @MainActor func recheck(_ check: Int, _ previous: NiuDashboardAP.Recovery) {
                guard self.niuSetup === attempt, !attempt.acknowledged else { return }
                guard live(self), self.isNiuProvisioningUIActive(presenter) else {
                    finish(self, NiuProvisioningStartBlock.inactiveUI.message)
                    return
                }
                guard UIApplication.shared.isProtectedDataAvailable || self.carBackgroundAutoStart, adapter.supportsSetup(.instrumentWiFi) else {
                    finish(self, CWL("请解锁手机并确认仪表蓝牙已授权后重试。"))
                    return
                }
                adapter.readDashboardForRestart(generation: attempt.generation) { result in
                    DispatchQueue.main.async {
                        guard self.niuSetup === attempt, !attempt.acknowledged else { return }
                        guard live(self), self.isNiuProvisioningUIActive(presenter) else {
                            finish(self, NiuProvisioningStartBlock.inactiveUI.message)
                            return
                        }
                        guard UIApplication.shared.isProtectedDataAvailable || self.carBackgroundAutoStart, adapter.supportsSetup(.instrumentWiFi) else {
                            finish(self, CWL("请解锁手机并确认仪表蓝牙已授权后重试。"))
                            return
                        }
                        previousRevision = adapter.networkStatusRevision
                        var policy = previous
                        let step = policy.restartStep(result, hasServer: adapter.dashboardServerIPv4 != nil,
                            check: check, userStart: autoContext?.recoveringDashboard == false &&
                                startAfterProvisioning && autoJoinPreset)
                        self.logDashboardStatus(result, adapter: adapter)
                        self.log("兼容 Wi-Fi：重启复查 \(check)/\(NiuDashboardAP.restartChecks) · \(step)")
                        switch step {
                        case .coldStart, .reopen:
                            self.log(step == .coldStart
                                ? "兼容 Wi-Fi：连续\(NiuDashboardAP.restartChecks)次未取得仪表状态或地址，按本次启动请求开启一次热点"
                                : "兼容 Wi-Fi：连续两次确认仪表服务关闭且无 IP，请求开启一次")
                            setup.submitNetwork(request, generation: attempt.generation, completion: receiveReply)
                        case .ready:
                            self.log("兼容 Wi-Fi：仪表仍报告服务就绪，复核新状态后再入网")
                            receiveReply(.dashboardResumed)
                        case .poll:
                            progress.message = CWL("正在复查仪表热点和 TCP 服务…")
                            let next = policy
                            DispatchQueue.main.asyncAfter(deadline: .now() + NiuDashboardAP.restartInterval) {
                                recheck(check + 1, next)
                            }
                        case .unavailable where result == .wait || result == .stop || result == .open:
                            // v17/v16: 复查耗尽仍是启动中（TCP=1）、状态未知或服务关闭，
                            // 不直接失败，重新请求开启热点走正常配网回执流程。实车官方
                            // App 能拉起、本 App 卡在未确认，旧逻辑等几次就放弃是主嫌疑。
                            self.log("兼容 Wi-Fi：仪表热点复查耗尽（\(result)），重新请求开启热点")
                            setup.submitNetwork(request, generation: attempt.generation, completion: receiveReply)
                        case .unavailable:
                            self.failActiveNiuSetupDiagnostic(token: diagnosticToken, detail: "多次复查未确认仪表热点状态")
                            finish(self, CWL("未能确认仪表热点状态。请等仪表 Wi-Fi 图标消失后再启动投屏。"))
                        }
                    }
                }
            }
            // Allow the previous STOP to settle before sampling the AP.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { recheck(1, NiuDashboardAP.Recovery()) }
        }
        if let confirmedAction {
            submit(profileOverride: confirmedAction.profile,
                   autoJoinPreset: confirmedAction.autoJoinPreset,
                   joinSsid: confirmedAction.joinSSID,
                   startAfterProvisioning: confirmedAction.startAfterProvisioning)
            return
        }
        // Only manual external Wi-Fi provisioning uses a confirmation dialog.
        guard !dashboard else { return }
        let prefill: NiuProvisioningDraft = {
            let bound = niuScopedJoinName(for: mode)
            let boundPassword = bound.flatMap { try? WiFiCredentials.password(for: $0) }
            return NiuProvisioningDraft.prefill(mode: mode, boundSSID: bound, boundPassword: boundPassword)
        }()
        let instruction = mode == .phoneHotspot
            ? (hotspotCompatibility ? NiuPhoneHotspotCompatibility.setupInstruction
                : CWL("停车后连接外部 Wi-Fi，核对车辆与网络名称。"))
            : CWL("请先让手机加入目标 Wi-Fi，并核对车辆与网络名称。")
        let startOptionNotice = CWL("「配网后启动投屏」仅本次生效且默认关闭：只有配网被明确接受、新状态/TCP/地址/本机路由均就绪且界面与会话未变化时，才沿用正常入口启动一次；不会接管已有投屏。")
        let prefillNote = prefill.prefilledFromSavedPreset
            ? CWL("已从本机保存的 Wi-Fi 预设预填名称和密码；仅在本次界面临时使用，不新建或改写预设、不写日志。")
            : CWL("可直接手填、扫码或从本机预设填入；表单内容仅本次界面临时使用，不写入预设、不写日志。")
        let compatibilityNotice = hotspotCompatibility
            ? "\n" + NiuPhoneHotspotCompatibility.pollNotice : ""
        let networkNotice = instruction + "\n" + prefillNote + "\n" +
            CWL("确认后仅提交一次，不保存密码。配网数据未做应用层加密，建议使用临时密码。") + "\n" + startOptionNotice +
            compatibilityNotice
        let helpNote: String
        if hasAuthorizedSession {
            if case .target(let name, let digest, _, let matched) = targetResolution,
               let summary = niuPresetVehicleIdentity()?.summary {
                let evidence = networkBluetooth?.networkProvisioningEvidence(matches: setup)
                let verifiedFXProTicket = networkBluetooth?
                    .networkProvisioningVerifiedFXProTicket(matches: setup) ?? false
                let capability = evidence.map {
                    NiuProvisioningCapabilityPolicy.modeSupported(
                        mode: mode, flags: summary.flags,
                        sessionProtocolVersion: $0.protocolVersion,
                        credentialProtocolVersion: summary.protocolVersion,
                        verifiedFXProTicket: verifiedFXProTicket,
                        model: modelIdentitySnapshot)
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
        let fullNotice = helpNote + "\n" + networkNotice
        let dialog = UIAlertController(title: mode.shortTitle + " · " + vehicle, message: fullNotice, preferredStyle: .alert)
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
        dialog.addAction(UIAlertAction(title: CWL("取消"), style: .cancel) { _ in
            ReceiverViewController.logNiuNetworkSetup("蓝牙配网：取消（未发起）")
        })
        let lookupTitle = hasAuthorizedSession
            ? CWL("查询车辆当前网络状态 / 查找仪表 IP")
            : CWL("已配网，查找仪表 IP")
        dialog.addAction(UIAlertAction(title: lookupTitle, style: .default) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.discoverNiuDashboard(start: false)
            }
        })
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
        if let auto = activeNiuAutoProvisioning, !niuStartSelectionMatches(auto) { return false }
        let currentBinding = NiuWiFiJoin.name(environment.mode)
        let currentModel = headUnitOutput.selectedTitle
        let currentImported = importedVehicle?.id
        let phoneProfileUnchanged: Bool = {
            guard let expected = environment.phoneProfileSnapshot else { return true }
            guard let current = currentNiuPhoneNetworkProfile() else { return false }
            return current.ssid == expected.ssid && current.password == expected.password
        }()
        let videoSettings = NiuVideoSettings.load()
        return outputMode == .niu && !running && !waitingForNetwork &&
            selectedNiuLinkMode == environment.mode &&
            (!environment.startAfterProvisioning || modeControl.selectedSegmentIndex == 1) &&
            settingsNavigation != nil && phoneProfileUnchanged &&
            currentModel == environment.modelSnapshot &&
            videoSettings.model == environment.videoModelIdentity &&
            videoSettings.preset == environment.videoPreset &&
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
        if mode == .instrumentWiFi && !NiuDashboardAP.selected() { return .cancelled }
        guard outputMode == .niu, !running, !waitingForNetwork,
              (settingsNavigation != nil || activeNiuAutoProvisioning != nil),
              selectedNiuLinkMode == mode else { return .busy }
        if let auto = activeNiuAutoProvisioning {
            guard niuAutoProvisioningContextMatches(self, context: auto) else {
                return .cancelled
            }
        }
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
        let verifiedFXProTicket = networkBluetooth?
            .networkProvisioningVerifiedFXProTicket(matches: setup) ?? false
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
            navigationIdle: adapter?.isNavigationBusy != true,
            verifiedFXProTicket: verifiedFXProTicket,
            model: NiuModelStore.load())
        return NiuProvisioningDispatchPolicy.apply(snapshot, context: context)
    }

    private func beginNiuProvisioningAutoAuth(action: NiuProvisioningConfirmedAction,
                                              mode: NiuWifiLinkMode,
                                              bindingSnapshot: String?,
                                              modelSnapshot: String,
                                              importedVehicleSnapshot: String?,
                                              autoContext: NiuAutoProvisionContext? = nil) {
        guard !running, !waitingForNetwork, outputMode == .niu,
              carAutoStartForegroundOK,
              selectedNiuLinkMode == mode,
              settingsNavigation != nil || autoContext != nil else {
            if autoContext != nil || activeNiuAutoProvisioning != nil {
                cancelNiuAutoProvisioning(message: CWL("当前不在前台或连接方式已变化，未自动配网。"))
            }
            return
        }
        if let source = NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource,
           source.projectionConnectionGeneration > 0 {
            let message = NiuProvisioningHelpState.unsupportedVehicle.message
            if autoContext != nil { finishNiuAutoProvisioning(message: message) } else { niuSetupNote(message) }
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
            if autoContext != nil {
                finishNiuAutoProvisioning(message: CWL("当前车辆授权状态已变化，未自动配网。"))
            }
            return
        case .stop(let state):
            if autoContext != nil {
                cancelNiuAutoProvisioning(message: nil)
            }
            presentNiuProvisioningStop(state, mode: mode)
            return
        }
        let navigation: UINavigationController
        let createSheet = settingsNavigation == nil
        if let existing = settingsNavigation {
            navigation = existing
        } else if let autoContext, autoContext.fromHome {
            let root = makeNiuAutoProvisioningRoot()
            let nav = UINavigationController(rootViewController: root)
            nav.navigationBar.prefersLargeTitles = false
            nav.presentationController?.delegate = self
            settingsNavigation = nav
            autoProvisioningCreatedNavigation = true
            navigation = nav
        } else {
            if autoContext != nil || activeNiuAutoProvisioning != nil {
                cancelNiuAutoProvisioning(message: CWL("未找到可用的配网界面，未自动配网。"))
            }
            return
        }
        let videoSettingsAtStart = NiuVideoSettings.load()
        let environment = NiuProvisioningEnvironmentSnapshot(
            mode: mode, modelSnapshot: modelSnapshot,
            importedVehicleSnapshot: importedVehicleSnapshot,
            bindingSnapshot: bindingSnapshot,
            phoneProfileSnapshot: autoContext?.profile,
            startAfterProvisioning: action.startAfterProvisioning,
            videoModelIdentity: videoSettingsAtStart.model,
            videoPreset: videoSettingsAtStart.preset)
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
        autoNiuProvisioningPresenter = navigation.topViewController
        if carBackgroundAutoStart, UIApplication.shared.applicationState != .active {
            // v20: 后台不 present 配网页；手动 loadView + startHomeScan
            // 驱动蓝牙连接/授权（原靠 viewDidAppear，后台永远不会来）。
            if controller.parent == nil { navigation.pushViewController(controller, animated: false) }
            controller.loadViewIfNeeded()
            log("车启动自动投屏：后台启动蓝牙配网（不弹配网页）")
            controller.startHomeScan()
        } else if createSheet {
            // Present a complete stack instead of pushing during the sheet animation.
            navigation.pushViewController(controller, animated: false)
            niuStartPresenter.present(navigation, animated: true)
        } else {
            navigation.pushViewController(controller, animated: true)
        }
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
        if activeNiuAutoProvisioning != nil {
            finishNiuAutoProvisioning(message: state.message)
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
            if activeNiuAutoProvisioning != nil {
                finishNiuAutoProvisioning(message: message)
            } else {
                niuSetupNote(message)
            }
        } else if activeNiuAutoProvisioning != nil {
            finishNiuAutoProvisioning(message: nil)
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
            if let setup {
                let summary = niuPresetVehicleIdentity()?.summary
                let evidence = networkBluetooth?.networkProvisioningEvidence(matches: setup)
                let verifiedFXProTicket = networkBluetooth?
                    .networkProvisioningVerifiedFXProTicket(matches: setup) ?? false
                let reason = NiuProvisioningCapabilityPolicy.failureReason(
                    mode: pending.environment.mode, flags: summary?.flags ?? [:],
                    sessionProtocolVersion: evidence?.protocolVersion ?? 0,
                    credentialProtocolVersion: summary?.protocolVersion ?? 0,
                    verifiedFXProTicket: verifiedFXProTicket,
                    model: NiuModelStore.load()) ?? .capabilityFlagMissing
                logNiuBlocked(reason, mode: pending.environment.mode)
                ReceiverViewController.logNiuNetworkSetup(
                    "蓝牙配网：自动授权后核验未通过（\(reason.logLabel)），未发送配网信息")
            }
            abortPendingNiuProvisioning(
                gateID: gateID,
                message: NiuProvisioningHelpState.unsupportedVehicle.message,
                releaseSession: true)
            return
        }
        guard carAutoStartForegroundOK,
              let nav = settingsNavigation,
              let controller = networkBluetooth,
              controller.presentationMode == .networkProvisioning,
              controller.parent === nav,
              nav.topViewController === controller,
              controller.isViewLoaded,
              carBackgroundAutoStart || controller.view.window != nil,
              !controller.isMovingFromParent,
              !controller.isBeingDismissed,
              controller.ownsNetworkSession else {
            abortPendingNiuProvisioning(
                gateID: gateID,
                message: CWL("已离开配网自动授权页或应用不在前台，未发送配网信息，也不会自动重试。"),
                releaseSession: true)
            return
        }
        // Keep the authorized controller visible for automatic hotspot setup.
        // Popping it first used to make submission depend on an unrelated page transition.
        if activeNiuAutoProvisioning != nil {
            autoNiuProvisioningPresenter = controller
            resumeAuthorizedNiuProvisioning(gateID: gateID, generation: source.projectionConnectionGeneration,
                                             navigation: nav, presenter: controller, remainingChecks: 30)
            return
        }
        guard let presenter = autoNiuProvisioningPresenter,
              nav.viewControllers.dropLast().last === presenter,
              nav.popViewController(animated: false) === controller else {
            abortPendingNiuProvisioning(
                gateID: gateID,
                message: CWL("配网页面已变化，未发送配网信息。"),
                releaseSession: true)
            return
        }
        resumeAuthorizedNiuProvisioning(gateID: gateID, generation: source.projectionConnectionGeneration,
                                         navigation: nav, presenter: presenter, remainingChecks: 30)
    }

    private func resumeAuthorizedNiuProvisioning(gateID: UUID, generation: UInt32,
                                                  navigation: UINavigationController, presenter: UIViewController,
                                                  remainingChecks: Int) {
        guard let pending = pendingNiuProvisioning, pending.gate.id == gateID else { return }
        guard let controller = networkBluetooth, controller.provisioningGate === pending.gate,
              settingsNavigation === navigation, navigation.topViewController === presenter,
              autoNiuProvisioningPresenter === presenter, !navigation.isBeingDismissed,
              !presenter.isMovingFromParent, !presenter.isBeingDismissed,
              carAutoStartForegroundOK else {
            abortPendingNiuProvisioning(gateID: gateID, message: CWL("已离开配网页面，未发送配网信息。"),
                                         releaseSession: true)
            return
        }
        let visible = presenter.viewIfLoaded?.window != nil && navigation.transitionCoordinator == nil &&
            navigation.presentedViewController == nil && presenter.presentedViewController == nil
        let sessionCurrent = controller.ownsNetworkSession &&
            NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource?.projectionConnectionGeneration == generation &&
            niuProvisioningEnvironmentMatches(gate: pending.gate, environment: pending.environment, token: pending.token)
        switch pending.gate.pageReturn(sessionCurrent: sessionCurrent, pageVisible: visible, remainingChecks: remainingChecks) {
        case .wait:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.resumeAuthorizedNiuProvisioning(gateID: gateID, generation: generation,
                    navigation: navigation, presenter: presenter, remainingChecks: remainingChecks - 1)
            }
            return
        case .cancel:
            let reason = sessionCurrent && remainingChecks == 0
                ? CWL("等待配网页面显示超时，未发送配网信息。")
                : CWL("车辆授权会话或配网设置已变化，未发送配网信息。")
            log(reason)
            abortPendingNiuProvisioning(gateID: gateID, message: reason, releaseSession: true)
            return
        case .proceed:
            break
        }
        let confirmedAction = pending.action
        pending.gate.markWaitingForNetwork()
        self.pendingNiuProvisioning = nil
        let waitingGate = pending.gate
        let waitingEnvironment = pending.environment
        controller.provisioningEnvironmentCurrent = { [weak self, weak controller, weak waitingGate] in
            guard let self, let controller, let waitingGate else { return false }
            return self.niuProvisioningWaitingEnvironmentMatches(
                gate: waitingGate, environment: waitingEnvironment, controller: controller)
        }
        controller.onProvisioningAuthorized = nil
        controller.onProvisioningState = nil
        self.configureNiuNetwork(scanned: confirmedAction.profile, confirmedAction: confirmedAction,
                                 autoContext: self.activeNiuAutoProvisioning)
    }

    /// Post-handoff waiting environment used only while the same provisioning
    /// attempt is still active. Cancellation, mode/vehicle/model/preset switches
    /// or leaving the UI make it false and stop BLE recovery/polling.
    private func niuProvisioningWaitingEnvironmentMatches(
        gate: NiuProvisioningAssistGate,
        environment: NiuProvisioningEnvironmentSnapshot,
        controller: NiuBluetoothViewController
    ) -> Bool {
        let settings = NiuVideoSettings.load()
        let currentBinding = NiuWiFiJoin.name(environment.mode)
        let currentModel = headUnitOutput.selectedTitle
        let currentImported = importedVehicle?.id
        let phoneProfileUnchanged: Bool = {
            guard let expected = environment.phoneProfileSnapshot else { return true }
            guard let current = currentNiuPhoneNetworkProfile() else { return false }
            return current.ssid == expected.ssid && current.password == expected.password
        }()
        let autoLive: Bool = {
            guard let auto = activeNiuAutoProvisioning else { return true }
            return niuAutoProvisioningContextMatches(self, context: auto)
        }()
        return self.networkBluetooth === controller &&
            controller.presentationMode == .networkProvisioning &&
            controller.provisioningGate === gate &&
            gate.isActive &&
            self.niuSetup != nil &&
            carAutoStartForegroundOK &&
            outputMode == .niu && !running && !waitingForNetwork &&
            selectedNiuLinkMode == environment.mode &&
            (!environment.startAfterProvisioning || modeControl.selectedSegmentIndex == 1) &&
            (settingsNavigation != nil || activeNiuAutoProvisioning != nil) &&
            autoLive && phoneProfileUnchanged &&
            currentModel == environment.modelSnapshot &&
            settings.model == environment.videoModelIdentity &&
            settings.preset == environment.videoPreset &&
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

    private func presentNiuProvisioningStop(_ state: NiuProvisioningHelpState, mode: NiuWifiLinkMode) {
        let host = settingsNavigation?.topViewController ?? niuStartPresenter
        let alert = UIAlertController(title: CWL("车辆 Wi-Fi 配网"), message: state.message, preferredStyle: .alert)
        switch state {
        case .notSignedIn:
            alert.addAction(UIAlertAction(title: CWL("打开小牛账号"), style: .default) { [weak self] _ in
                guard let self else { return }
                let page = NiuAccountController()
                page.canSwitchVehicle = { [weak self] in self?.canSwitchAccountVehicle == true }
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
        guard Self.dashboardProfile?.info != false else {
            niuSetupNote(Self.manualSSIDHint)
            return
        }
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
    private func scanNiuNetwork(_ mode: NiuWifiLinkMode?, fill: ((NiuNetworkProfile) -> Void)? = nil) {
        let presenter = settingsNavigation?.topViewController ?? self
        Task { @MainActor [weak self, weak presenter] in
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard let self, let presenter, presenter.viewIfLoaded?.window != nil,
                  self.canUseScannedWiFi(mode) else { return }
            let camera = granted && DataScannerViewController.isSupported && DataScannerViewController.isAvailable
            let scanner = InstrumentQRScannerViewController(wifiOnly: true, camera: camera, onRead: { [weak self] qr in
                guard let self, self.canUseScannedWiFi(mode),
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
            if let nav = presenter.navigationController, nav.topViewController === presenter {
                nav.pushViewController(scanner, animated: true)
            } else {
                presenter.present(UINavigationController(rootViewController: scanner), animated: true)
            }
        }
    }
    #endif

    private func canUseScannedWiFi(_ mode: NiuWifiLinkMode?) -> Bool {
        guard !homePresetShortcutsLocked else { return false }
        if let mode { return outputMode == .niu && selectedNiuLinkMode == mode }
        return outputMode != .niu && activeWiFiForm != nil
    }

    private func confirmNiuJoin(ssid: String, password: String, mode: NiuWifiLinkMode?) {
        guard canUseScannedWiFi(mode), !running, !waitingForNetwork,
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
        let save = UIAlertController(title: CWL("保存并选用此网络？"),
            message: ssid + "\n" + (mode?.shortTitle ?? CWL("Wi-Fi")) + CWL(" · 仅保存选择，不立即连接或发送密码。"),
            preferredStyle: .alert)
        save.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        save.addAction(UIAlertAction(title: CWL("保存并选用"), style: .default) { [weak self] _ in
            guard let self, self.canUseScannedWiFi(mode),
                  !self.running, !self.waitingForNetwork else { return }
            if existing == nil {
                guard !WiFiPresetStore.contains(ssid) else { return }
                do {
                    try WiFiCredentials.save(password, for: ssid)
                    WiFiPresetStore.upsert(ssid: ssid, channel: 36, isOpen: false, selectAfterSave: false,
                                           createdAsHotspot: mode == .phoneHotspot)
                    NiuWLANHistory.invalidateConfirmed(ssid: ssid)
                } catch { self.niuSetupNote(CWL("未能保存此网络。")); return }
            }
            guard let preset = WiFiPresetStore.preset(matchingSSID: ssid),
                  (try? WiFiCredentials.password(for: ssid)) == password,
                  self.useSharedWiFi(preset, password: password, mode: mode) else { return }
            if WiFiCredentials.isTemporary(for: ssid) { self.niuSetupNote(WiFiCredentials.temporaryNotice) }
        })
        (self.settingsNavigation?.topViewController ?? self).present(save, animated: true)
    }

    /// 正在编辑 Wi-Fi 名称/密码/信道或表单时，自动匹配必须保留原选择。
    private var isEditingAnyWiFiField: Bool {
        activeWiFiForm != nil || settingsReturnWiFiForm != nil ||
            ssidField.isFirstResponder || passwordField.isFirstResponder || channelField.isFirstResponder
    }

    /// 全局“自动匹配当前 Wi-Fi”（Wi-Fi 预设页底部）：只匹配已有预设并更新全局选择/显示，
    /// 不自动连接或创建网络、不改连接方式，也不覆盖手机热点或按车绑定。
    private func autoMatchGlobalWiFiIfNeeded() {
        let authorized = locationManager.authorizationStatus == .authorizedWhenInUse ||
            locationManager.authorizationStatus == .authorizedAlways
        guard NiuGlobalWiFiAutoMatch.canAutoSelect(
            enabled: WiFiPresetStore.autoMatchCurrentWiFi,
            canDetectWiFiName: canDetectWiFiName,
            authorized: authorized,
            fullAccuracy: locationManager.accuracyAuthorization == .fullAccuracy,
            running: running,
            waitingForNetwork: waitingForNetwork,
            fetchingNetwork: fetchingNetwork,
            editing: isEditingAnyWiFiField) else { return }
        if outputMode == .niu, NiuWifiLinkSettings.load().mode == .phoneHotspot { return }
        let outputSnapshot = outputMode
        let modeSnapshot = outputSnapshot == .niu ? NiuWifiLinkSettings.load().mode : nil
        let settingsSnapshot = NiuVideoSettings.load()
        let customSnapshot = NiuCustomPresetStore.selectedID()
        let token = UUID()
        globalAutoWiFiRequestToken = token
        Task { @MainActor [weak self] in
            let network = await NEHotspotNetwork.fetchCurrent()
            guard let self, self.globalAutoWiFiRequestToken == token else { return }
            self.globalAutoWiFiRequestToken = nil
            guard self.outputMode == outputSnapshot,
                  self.outputMode != .niu || NiuWifiLinkSettings.load().mode == modeSnapshot,
                  NiuVideoSettings.load() == settingsSnapshot,
                  NiuCustomPresetStore.selectedID() == customSnapshot else { return }
            let authorizedNow = self.locationManager.authorizationStatus == .authorizedWhenInUse ||
                self.locationManager.authorizationStatus == .authorizedAlways
            guard NiuGlobalWiFiAutoMatch.canAutoSelect(
                enabled: WiFiPresetStore.autoMatchCurrentWiFi,
                canDetectWiFiName: self.canDetectWiFiName,
                authorized: authorizedNow,
                fullAccuracy: self.locationManager.accuracyAuthorization == .fullAccuracy,
                running: self.running,
                waitingForNetwork: self.waitingForNetwork,
                fetchingNetwork: self.fetchingNetwork,
                editing: self.isEditingAnyWiFiField) else { return }
            if self.outputMode == .niu, NiuWifiLinkSettings.load().mode == .phoneHotspot { return }
            guard let matched = NiuGlobalWiFiAutoMatch.matchedPresetSSID(
                    currentSSID: network?.ssid, presetSSIDs: WiFiPresetStore.presets().map(\.ssid)),
                  let preset = WiFiPresetStore.preset(matchingSSID: matched),
                  WiFiPresetStore.selected()?.ssid != matched else { return }
            self.applyWiFiPreset(preset)
            self.log(CWL("Wi-Fi 预设：已按当前网络自动匹配全局预设（不读取系统密码，不改连接方式或按车绑定）"))
        }
    }

    private func setGlobalAutoMatchCurrentWiFi(_ enabled: Bool) {
        WiFiPresetStore.autoMatchCurrentWiFi = enabled
        if !enabled {
            globalAutoWiFiRequestToken = nil
        } else {
            autoMatchGlobalWiFiIfNeeded()
        }
        log(CWL("Wi-Fi 预设：自动匹配当前 Wi-Fi {1}（只更新全局选择与显示，不改连接方式或按车绑定）",
                [enabled ? CWL("已开启") : CWL("已关闭")]))
    }

    /// 启动前全局匹配：返回 true 表示正在异步读取当前 Wi-Fi，完成后调用 onReady 继续原启动流程；
    /// 匹配不到/无权限/编辑中不改变原选择并继续启动。skipGlobalAutoMatchOnce 防递归。
    private func beginGlobalAutoMatchCurrentWiFiIfNeeded(onReady: @escaping () -> Void) -> Bool {
        if skipGlobalAutoMatchOnce {
            skipGlobalAutoMatchOnce = false
            return false
        }
        if outputMode == .niu, NiuWifiLinkSettings.load().mode == .instrumentWiFi { return false }
        guard WiFiPresetStore.autoMatchCurrentWiFi,
              !continuingNiuJoin, !globalAutoMatchContinuing else { return false }
        let authorized = locationManager.authorizationStatus == .authorizedWhenInUse ||
            locationManager.authorizationStatus == .authorizedAlways
        guard NiuGlobalWiFiAutoMatch.canAutoSelect(
            enabled: true,
            canDetectWiFiName: canDetectWiFiName,
            authorized: authorized,
            fullAccuracy: locationManager.accuracyAuthorization == .fullAccuracy,
            running: running,
            waitingForNetwork: waitingForNetwork,
            fetchingNetwork: fetchingNetwork,
            editing: isEditingAnyWiFiField) else { return false }
        if outputMode == .niu, NiuWifiLinkSettings.load().mode == .phoneHotspot { return false }
        let token = UUID()
        globalAutoWiFiRequestToken = token
        let outputSnapshot = outputMode
        let modeSnapshot = outputSnapshot == .niu ? NiuWifiLinkSettings.load().mode : nil
        let settingsSnapshot = NiuVideoSettings.load()
        let customSnapshot = NiuCustomPresetStore.selectedID()
        let instrumentBindingSnapshot = NiuWiFiJoin.name(.instrumentWiFi)
        let joinedBindingSnapshot = NiuWiFiJoin.name(.joinedNetwork)
        let independentSourceSnapshot = NiuIndependentSettings.sourceMode()
        let modeControlSnapshot = modeControl.selectedSegmentIndex
        Task { @MainActor [weak self] in
            let network = await NEHotspotNetwork.fetchCurrent()
            guard let self, self.globalAutoWiFiRequestToken == token else { return }
            self.globalAutoWiFiRequestToken = nil
            // 异步查询期间任一车型、预设、连接方式、绑定、独立来源或界面模式变化，
            // 以及停止/开始/进入连接或编辑状态，都必须取消本次自动匹配并禁止误启动。
            guard !self.running, !self.waitingForNetwork,
                  self.outputMode == outputSnapshot,
                  self.modeControl.selectedSegmentIndex == modeControlSnapshot,
                  self.outputMode != .niu || NiuWifiLinkSettings.load().mode == modeSnapshot,
                  NiuVideoSettings.load() == settingsSnapshot,
                  NiuCustomPresetStore.selectedID() == customSnapshot,
                  NiuWiFiJoin.name(.instrumentWiFi) == instrumentBindingSnapshot,
                  NiuWiFiJoin.name(.joinedNetwork) == joinedBindingSnapshot,
                  NiuIndependentSettings.sourceMode() == independentSourceSnapshot,
                  !self.isEditingAnyWiFiField else { return }
            let authorizedNow = self.locationManager.authorizationStatus == .authorizedWhenInUse ||
                self.locationManager.authorizationStatus == .authorizedAlways
            if NiuGlobalWiFiAutoMatch.canAutoSelect(
                enabled: WiFiPresetStore.autoMatchCurrentWiFi,
                canDetectWiFiName: self.canDetectWiFiName,
                authorized: authorizedNow,
                fullAccuracy: self.locationManager.accuracyAuthorization == .fullAccuracy,
                running: self.running,
                waitingForNetwork: self.waitingForNetwork,
                fetchingNetwork: self.fetchingNetwork,
                editing: self.isEditingAnyWiFiField),
               self.outputMode != .niu || NiuWifiLinkSettings.load().mode != .phoneHotspot,
               let matched = NiuGlobalWiFiAutoMatch.matchedPresetSSID(
                    currentSSID: network?.ssid, presetSSIDs: WiFiPresetStore.presets().map(\.ssid)),
               let preset = WiFiPresetStore.preset(matchingSSID: matched),
               WiFiPresetStore.selected()?.ssid != matched {
                self.applyWiFiPreset(preset)
                self.log(CWL("Wi-Fi 预设：启动前已按当前网络匹配全局预设（不读取系统密码，不改连接方式或按车绑定）"))
            }
            self.skipGlobalAutoMatchOnce = true
            self.globalAutoMatchContinuing = true
            defer { self.globalAutoMatchContinuing = false }
            onReady()
        }
        return true
    }

    /// 手动“使用当前 Wi-Fi”：当前 SSID 已存则选中全局预设并从本应用钥匙串加载密码；
    /// 未存则预填名称进入编辑页，绝不自动保存或读取系统密码。
    private func useCurrentWiFiPresetManually() {
        guard Self.dashboardProfile?.info != false else {
            alert(CWL("请手动填写 Wi-Fi 名称"), Self.manualSSIDHint)
            return
        }
        guard canDetectWiFiName else {
            alert(CWL("无法读取 Wi-Fi 名称"), CWL("当前构建未开启 Wi-Fi 名称读取；请直接手动填写 Wi-Fi 名称和密码。"))
            return
        }
        guard !running, !waitingForNetwork, !fetchingNetwork, !homePresetShortcutsLocked,
              !isEditingAnyWiFiField else { return }
        let auth = locationManager.authorizationStatus
        guard auth == .authorizedWhenInUse || auth == .authorizedAlways else {
            if auth == .notDetermined { locationManager.requestWhenInUseAuthorization() }
            let host = settingsNavigation?.topViewController ?? self
            guard host.presentedViewController == nil else { return }
            let message = auth == .notDetermined
                ? CWL("读取当前 Wi-Fi 名称需要定位权限与精确位置。允许后可再次点「使用当前 Wi-Fi」，或直接手动填写名称和密码。")
                : CWL("请在系统设置允许 CarWithin 使用定位并开启精确位置以读取当前 Wi-Fi 名称；也可直接手动填写。")
            let prompt = UIAlertController(title: CWL("需要定位权限"), message: message, preferredStyle: .alert)
            prompt.addAction(UIAlertAction(title: CWL("好"), style: .default))
            host.present(prompt, animated: true)
            return
        }
        guard locationManager.accuracyAuthorization == .fullAccuracy else {
            alert(CWL("需要精确位置"), CWL("请在系统设置中为 CarWithin 开启精确位置以读取当前 Wi-Fi 名称；也可直接手动填写名称和密码。"))
            return
        }
        let host: UIViewController = settingsNavigation?.topViewController ?? self
        guard host.viewIfLoaded?.window != nil, host.presentedViewController == nil else { return }
        let token = UUID()
        manualCurrentWiFiRequestToken = token
        let outputSnapshot = outputMode
        fetchingNetwork = true
        Task { @MainActor [weak self] in
            let network = await NEHotspotNetwork.fetchCurrent()
            guard let self, self.manualCurrentWiFiRequestToken == token else { return }
            self.manualCurrentWiFiRequestToken = nil
            self.fetchingNetwork = false
            guard !self.running, !self.waitingForNetwork, self.outputMode == outputSnapshot,
                  !self.isEditingAnyWiFiField else { return }
            guard let ssid = network?.ssid, !ssid.isEmpty else {
                self.alert(CWL("未读取到 Wi-Fi"), CWL("请确认 iPhone 已加入 Wi-Fi 且已允许定位与精确位置，然后重试；也可直接手动填写名称和密码。"))
                return
            }
            let host = self.settingsNavigation?.topViewController ?? self
            guard host.viewIfLoaded?.window != nil, host.presentedViewController == nil else { return }
            if let preset = WiFiPresetStore.preset(matchingSSID: ssid) {
                self.applyWiFiPreset(preset)
                self.alert(CWL("已选择当前 Wi-Fi"),
                           CWL("已选用「{1}」；密码仅从本应用已保存的钥匙串读取（如有），未读取系统密码。", [ssid]))
                return
            }
            let form = self.wifiForm(adding: true, initialSSID: ssid)
            if let navigation = host.navigationController {
                navigation.pushViewController(form, animated: true)
            } else {
                host.present(UINavigationController(rootViewController: form), animated: true)
            }
        }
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
        let startupID = localStartupID
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            var stableSamples = 0
            var lostAddress = false
            var elapsedSamples = 0
            for _ in 0..<90 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self, self.running, self.localStartupID == startupID,
                      !self.displayedVideo else { return }
                if self.outputMode == .niuBLE && self.sameDevice.hasControlOrVideo { return }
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
                      preservingProjectionActivity: Bool = false, allowInstrumentAutoRestart: Bool = false,
                      preserveIndependentPreview: Bool = true, holdDashboard: Bool = false) {
        Self.niuColdStart.cancel()
        let stoppingDashboard = running && outputMode == .niu && NiuDashboardAP.selected()
        if stoppingDashboard, let peer = NiuBLEPreset.selected?.digest {
            dashboardRestart = (niuWLANModelKey, peer, ProcessInfo.processInfo.systemUptime + 90)
        }
        endDashboardRuntime()
        dashboardRun = nil
        dashboardPreflightID = nil
        if outputMode == .niu {
            phoneRetrySource = nil
            phoneRetryGeneration = nil
            pendingPhoneRoute = nil
            niuOutputSessionID = nil
            niuOutputDiagnosticToken = nil
            niuRuntimeStatus = nil
            activeNiuLocalAddress = nil
        }
        cancelActiveNiuSetupDiagnostic(detail: "已停止或重连")
        carBackgroundAutoStart = false
        endCarAutoStartBackgroundTask()
        carAutoStartWatcher.suppressUntilAbsent()
        carAutoStartWatcher.setPaused(false)
        removeBLEConnection()
        if !preservingProjectionActivity && !allowInstrumentAutoRestart {
            if holdDashboard, stoppingDashboard, let controller = networkBluetooth,
               controller.presentationMode == .networkProvisioning, controller.ownsNetworkSession,
               controller.networkProvisioningSessionCurrent, controller.provisioningGate?.canSubmit == true,
               controller.networkProvisioningPeerDigest == NiuBLEPreset.selected?.digest {
                holdDashboardSession(controller)
            } else {
                dashboardHoldID = nil
                networkBluetooth?.releaseNetworkSession()
                networkBluetooth = nil
            }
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
        stopWheelMediaCommand()
        if !keepVehicleNavigation { stopVehicleProjection() }
        instrumentAutoStartGeneration = UUID()
        instrumentAutoStartSuppressed = allowInstrumentAutoRestart ? nil : instrumentAutoStartEndpoint()?.key
        if !keepVehicleNavigation {
            antBMS.setReceiving(false)
        }
        localStartupID = nil
        pendingCarPlayBLEStart = nil
        sameDevice.onControlTimeout = nil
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
        syncNiuLocationKeepAlive()
        autoCurrentWiFiRequestToken = nil
        skipGlobalAutoMatchOnce = false
        globalAutoWiFiRequestToken = nil
        if manualCurrentWiFiRequestToken != nil { fetchingNetwork = false }
        manualCurrentWiFiRequestToken = nil
        ae6MemoryTimer?.invalidate(); ae6MemoryTimer = nil
        screenAdaptation?.cancel(); screenAdaptation = nil
        reportedScreen = nil; primaryViewer = nil; pendingRestartReason = nil
        instrumentRecoveryDeferred = false
        pictureInPicture.stop { [weak self] in
            guard let self, !self.running else { return }
            if !preservingBackgroundAudio { self.keepAlive.stop() }
            self.hideFullscreen()
            self.inlineVideoCrop = nil
            self.videoSurface.previewCrop = nil
            self.videoSurface.reset()
            self.inlineVideoContainer.isHidden = true
        }
        skippedLocalVideo = false
        videoActions.isHidden = true; controlBar.isHidden = true
        hondaMirrorButton.isHidden = true
        hondaMirrorButton.isEnabled = true
        hondaMirrorButton.setTitle(CWL("恢复仪表投屏页"), for: .normal)
        displayedVideo = false; didRequestImmediatePiP = false
        var keptIndependentPreview = false
        if independentCoordinator.isCastingIndependent || independentCoordinator.isPreviewOnly {
            independentCoordinator.producer.setProjectionBackgroundEnabled(false)
            if independentCoordinator.isCastingIndependent {
                if !preservingBackgroundAudio { keepAlive.stop() }
                let previewable = preserveIndependentPreview && independentDetailsVisible &&
                    (independentCoordinator.activeMode == .liveMap || independentCoordinator.activeMode == .rideDashboard)
                if previewable {
                    keptIndependentPreview = independentCoordinator.detachOutput(keepPreview: true)
                    if keptIndependentPreview {
                        independentCoordinator.onStatus = nil
                        bindIndependentPanelPreviewCallback()
                        localStartupID = nil
                        if UIApplication.shared.applicationState != .active {
                            _ = independentCoordinator.suspendPreviewForBackground()
                        }
                    }
                } else {
                    independentCoordinator.stop(reason: nil)
                }
            } else if independentCoordinator.isPreviewOnly {
                let previewable = preserveIndependentPreview && independentDetailsVisible
                if previewable {
                    keptIndependentPreview = true
                    independentCoordinator.onStatus = nil
                    bindIndependentPanelPreviewCallback()
                    if UIApplication.shared.applicationState != .active {
                        _ = independentCoordinator.suspendPreviewForBackground()
                    }
                } else {
                    independentCoordinator.stop(reason: nil)
                }
            } else {
                independentCoordinator.stop(reason: nil)
            }
        } else {
            independentCoordinator.stop(reason: nil)
        }
        independentWifiSessionID = nil
        if !keptIndependentPreview {
            independentPanel.updatePreview(nil)
        }
        receiver.onListening = nil; bluetooth.stop(); sameDevice.stop(); controlBrowser.stop(); receiver.stop()
        receiverBrowser.stop()
        modeControl.isEnabled = true
        UIApplication.shared.isIdleTimerDisabled = false; setEditing(true)
        modeChanged()
        updateIndependentPanelState()
        statusLabel.text = keptIndependentPreview ? independentCoordinator.currentStatus
            : (identity == nil ? CWL("需要导入 MFi 身份") : CWL("已停止"))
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
            if self.pendingCarPlayBLEStart != nil {
                guard !self.sameDevice.hasControlOrVideo else { return }
                self.startupHint.text = CWL("正在等待本机 CarPlay 回连。请让 iPhone 连接可用 Wi-Fi，仪表仍使用蓝牙。")
            } else if self.outputMode == .niu && NiuWifiLinkSettings.load().mode == .phoneHotspot {
                self.startupHint.text = CWL("正在等待本机 CarPlay 回连，请保持当前热点连接。")
            } else {
                self.startupHint.text = CWL("连接较久时，可尝试在系统设置中关闭再打开 Wi-Fi。当前仍在继续连接。")
            }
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
    private var autoStartHelp: String {
        if isNiuProjection {
            return CWL("完全退出后打开 App，按上次选择的 CarPlay、地图或仪表模式启动。从后台返回时不会重复启动。")
        }
        return supportsInstrumentAutoStart ? CWL("在首页收到仪表应答后启动本机 CarPlay。") : CWL("当前输出不支持自动启动。")
    }

    private func autoStartRow() -> SettingsRow {
        let niu = isNiuProjection
        let key = niu ? NiuColdStart.preferenceKey : Self.probeAutoStartKey
        let toggle = UISwitch()
        toggle.isEnabled = niu || supportsInstrumentAutoStart
        toggle.isOn = toggle.isEnabled && UserDefaults.standard.bool(forKey: key)
        toggle.addAction(UIAction { [weak self, weak toggle] _ in
            guard let self, let toggle, self.isNiuProjection == niu else { return }
            UserDefaults.standard.set(toggle.isOn, forKey: key)
            self.instrumentAutoStartGeneration = UUID()
            self.instrumentAutoStartSuppressed = nil
            self.ensureInstrumentAutoStartTimer()
        }, for: .valueChanged)
        return .control(CWL("自动启动"), icon: ("play.fill", .systemGreen), toggle)
    }
    private func ensureInstrumentAutoStartTimer() {
        guard probeAutoStartEnabled, UIApplication.shared.applicationState == .active else {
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
        guard probeAutoStartEnabled, !instrumentAutoStartProbing, !running, !waitingForNetwork,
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
                      self.probeAutoStartEnabled, !self.running, !self.waitingForNetwork,
                      self.modeControl.selectedSegmentIndex == 1,
                      UIApplication.shared.applicationState == .active, self.presentedViewController == nil,
                      self.instrumentAutoStartEndpoint()?.key == endpoint.key else { return }
                self.instrumentAutoStartSuppressed = endpoint.key
                self.log("实验自动启动：已收到当前档位的仪表探测应答，启动本机 CarPlay")
                self.suppressNiuPhoneAutoProvisioning = true
                self.toggleReceiver()
                self.suppressNiuPhoneAutoProvisioning = false
            }
        }
    }
    @objc private func modeChanged() {
        niuPhoneHotspotPasswordField.remaskPassword()
        stopVogeTestPattern()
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
        updateHomePresetShortcutLock()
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
        Self.niuColdStart.cancel()
        dashboardPreflightID = nil
        if independentCoordinator.isCastingIndependent {
            if independentCanBackgroundKeepAlive {
                let usesLocation = independentCoordinator.activeMode == .liveMap || independentCoordinator.activeMode == .rideDashboard
                independentCoordinator.producer.setProjectionBackgroundEnabled(keepAliveSwitch.isOn && usesLocation)
                if keepAliveSwitch.isOn { _ = keepAlive.start() }
            }
            return
        }
        guard running else { return }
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
    private var autoTicketRefresh: Task<Void, Never>?

    private func refreshBoundVehicle() {
        guard autoTicketRefresh == nil,
              let target = NiuKqiCredentialVault.shared.refreshTarget() else { return }
        if NiuKqiCloudMemorySession.current() == nil {
            NiuKqiCloudKeepLogin.restore(mac: target.normalizedMac)
        }
        guard let bound = NiuKqiCloudMemorySession.current() else { return }
        guard bound.isUsable() else {
            NiuKqiCloudMemorySession.invalidate(ifGeneration: bound.generation)
            return
        }
        if NiuDashOptions.load().cloudSoc { NiuDashData.requestCloudRefresh() }
        autoTicketRefresh = Task { @MainActor [weak self] in
            defer { self?.autoTicketRefresh = nil }
            do {
                let fresh = try await NiuKqiCloud.fetchBySerial(bound.session, sn: bound.sn)
                guard !Task.isCancelled, bound.isUsable(),
                      NiuKqiCloudMemorySession.currentGeneration() == bound.generation,
                      target == NiuKqiCredentialVault.shared.refreshTarget(),
                      fresh.normalizedMac == target.normalizedMac else { return }
                let result = NiuKqiCredentialVault.shared.updateSameVehicle(fresh, target: target, preserveLogin: true)
                if case .updated = result { self?.log("已自动更新当前车辆票据") }
            } catch {
                self?.log("暂时无法更新车辆票据，沿用已保存票据")
            }
        }
    }

    @objc private func becameActive() {
        requestInitialLocationPermission()
        niuLocationKeepAlive.resumeAuthorizationIfNeeded()
        if running { syncNiuLocationKeepAlive() }
        if settingsNavigation != nil { reloadVisibleSettings() }
        refreshNetworkSummary()
        if let form = settingsReturnWiFiForm {
            settingsReturnWiFiForm = nil
            readWiFiNameAfterSettingsReturn(for: form)
        }
        autoMatchGlobalWiFiIfNeeded()
        if independentCoordinator.isCastingIndependent {
            refreshNetworkAddresses()
            updateIndependentPanelState()
            syncIndependentBackgroundPolicy()
            logIndependentMapDiagnostic("回到前台")
            return
        }
        if independentCoordinator.isPreviewOnly || independentCoordinator.producer.isPreviewSuspended || independentDetailsVisible {
            if independentDetailsVisible {
                _ = independentCoordinator.resumePreviewForForeground()
                independentDetailsController?.resumePreviewOnForeground()
            } else {
                independentCoordinator.stopPreviewIfActive()
            }
            refreshNetworkAddresses()
            updateIndependentPanelState()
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
        log("应用回到前台")
        refreshBoundVehicle()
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
        log("应用进入后台")
        stopVogeTestPattern()
        instrumentAutoStartGeneration = UUID()
        instrumentAutoStartTimer?.invalidate(); instrumentAutoStartTimer = nil
        updateCheckTask?.cancel()
        receiverBrowser.stop()
        if independentCoordinator.isPreviewOnly {
            _ = independentCoordinator.suspendPreviewForBackground()
            statusLabel.text = independentCoordinator.currentStatus
            updateIndependentPanelState()
        } else if independentCoordinator.isCastingIndependent {
            logIndependentMapDiagnostic("进入后台")
            if independentCanBackgroundKeepAlive {
                let keep = keepAliveSwitch.isOn
                let usesLocation = independentCoordinator.activeMode == .liveMap || independentCoordinator.activeMode == .rideDashboard
                independentCoordinator.producer.setProjectionBackgroundEnabled(keep && usesLocation)
                if keep {
                    let audioStarted = keepAlive.isRunning || keepAlive.start()
                    if audioStarted {
                        log(CWL("独立投屏在后台继续运行（后台保持）"))
                    }
                    if independentCoordinator.producer.isProjectionBackgroundActive {
                        log(CWL("独立投屏在后台继续运行（后台定位）"))
                        return
                    }
                    if audioStarted { return }
                }
                let message = keep
                    ? CWL("独立投屏无法在后台保持（缺少后台定位或音频不可用），已停止。")
                    : CWL("独立投屏未开启「锁屏与后台继续运行」，已进入后台并停止。")
                log(message)
                stop(preserveIndependentPreview: false)
                statusLabel.text = message
                return
            }
            let message = CWL("独立投屏需要保持 CarWithin 在前台；已进入后台并停止。")
            log(message)
            stop(preserveIndependentPreview: false)
            statusLabel.text = message
            return
        }
        guard running else { return }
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

    private func logIndependentMapDiagnosticIfNeeded() {
        guard independentCoordinator.isCastingIndependent,
              independentCoordinator.activeMode == .liveMap,
              UIApplication.shared.applicationState == .background else { return }
        logIndependentMapDiagnostic("后台周期")
    }

    private func logIndependentMapDiagnostic(_ event: String) {
        guard independentCoordinator.isCastingIndependent,
              independentCoordinator.activeMode == .liveMap else { return }
        let footprint = ProjectionMemory.footprintMiB().map { "\($0)MiB" } ?? "--"
        log("独立地图诊断[\(event)] · \(independentCoordinator.producer.mapDiagnosticSummary) · 内存=\(footprint)")
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        guard running else { return }
        let state = UIApplication.shared.applicationState
        logInstrumentFootprint()
        if outputMode == .zeehoAE6 { ae6Pressure.recordTrim(at: ProcessInfo.processInfo.systemUptime) }
        if isZeehoAutoStartOutput { receiver.discardZeehoRenderCaches() }
        log("iOS 内存警告 · 投屏运行中 · 前台=\(state == .active)")
        logIndependentMapDiagnostic("内存警告")
    }

    @objc private func copyLog() { UIPasteboard.general.string = lines.joined(separator: "\n") }
    private func log(_ message: String) {
        log(message, completion: nil)
    }
    private func log(_ message: String, completion: (() -> Void)?) {
        let message = DiagnosticLogStore.redactCredentials(in: message)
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
        configureNiuPhoneHotspotControls()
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
        headUnitOutput.setMenuTitle(CWL("蓝牙投屏"), forSegmentAt: HeadUnitOutput.niuBLE.menuIndex)
        headUnitOutput.setMenuTitle(CWL("Wi-Fi 投屏"), forSegmentAt: HeadUnitOutput.niu.menuIndex)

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
        globalLocationKeepAliveSwitch.isOn = NiuGlobalBackgroundLocationPolicy.isEnabled()
        globalLocationKeepAliveSwitch.addTarget(self, action: #selector(globalLocationKeepAliveChanged), for: .valueChanged)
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
        _ = commitNiuManualSettings(&settings)
        refreshNiuIdleStatus()
    }

    private var selectedNiuLinkMode: NiuWifiLinkMode {
        let modes = NiuWifiLinkMode.allCases
        let index = max(0, min(niuLinkModeControl.selectedSegmentIndex, modes.count - 1))
        return modes[index]
    }

    private func updateNiuLinkGuidance() {
        let mode = selectedNiuLinkMode
        niuCardHelp?.text = niuConnectionInstructions(mode)
        let settings = NiuVideoSettings.load()
        let model = settings.model
        let compatibility = NiuPhoneHotspotCompatibility.applies(model: model, mode: mode)
        niuLinkGuidanceLabel.text = mode.guidance(for: model, p2pCompatibility: false)
        niuAddressField.placeholder = mode == .instrumentWiFi
            ? CWL("留空使用 192.168.1.1")
            : (compatibility ? CWL("留空读取车辆上报地址") : CWL("留空自动发现"))
        niuAddressField.accessibilityLabel = CWL("仪表 IP 地址") + " · " + mode.title
    }

    @objc private func niuLinkModeChanged() {
        guard !running, !waitingForNetwork, !independentCoordinator.isRunningIndependent else { return }
        autoCurrentWiFiRequestToken = nil
        niuPhoneHotspotPasswordField.remaskPassword()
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
        var currentSettings = NiuVideoSettings.load()
        _ = commitNiuManualSettings(&currentSettings, modeOverride: selected,
                                    previousModeOverride: previous)
        // 车辆读取的地址只属于原方式/原会话；切换后立即失效。
        clearNiuTransientAddress(cancelAutoJoin: true)
        niuAddressField.text = link.target(for: selected)
        updateNiuLinkGuidance()
        refreshNiuIdleStatus()
        refreshNetworkSummary()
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

    /// 选择车型时应用默认连接方式，保留各模式独立的目标地址。
    /// 每个方式的目标地址各自保存，手动选择过的连接方式不会被覆盖。
    private func applyNiuModelLinkSelection(_ model: NiuModelIdentity?, preferredMode: NiuWifiLinkMode? = nil) {
        autoCurrentWiFiRequestToken = nil
        niuPhoneHotspotPasswordField.remaskPassword()
        clearNiuTransientAddress(cancelAutoJoin: true)
        var link = NiuWifiLinkSettings.load()
        let previous = link.mode
        link.setTarget(niuAddressField.text ?? "", for: previous)
        link.saveTarget(for: previous)
        if let selectedMode = preferredMode ?? NiuWifiLinkMode.modelSelectionDefault(for: model) {
            // Only a model selection applies the new default. Loading a saved mode never does.
            NiuDashboardAP.setSelected(selectedMode == .instrumentWiFi && model?.usesPhoneHotspotCompatibility == true)
            link.select(mode: selectedMode)
            link.saveMode()
            UserDefaults.standard.removeObject(forKey: NiuModelStore.autoP2PKey)
            UserDefaults.standard.removeObject(forKey: NiuModelStore.previousLinkModeKey)
        }
        syncNiuLinkControls(with: link)
        refreshNetworkSummary()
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
        let compatibility = NiuPhoneHotspotCompatibility.applies(model: NiuVideoSettings.load().model,
                                                                 mode: link.mode)
        let request = UUID()
        niuJoinRequest = request
        waitingForNetwork = true
        modeControl.isEnabled = false
        setEditing(false)
        startButton.setTitle(CWL("取消连接"), for: .normal)
        statusLabel.text = compatibility
            ? CWL("等待车辆加入外部 Wi-Fi 并上报当前 IPv4 与 TCP 11119 就绪（每 1 秒读取，共 18 秒）…")
            : CWL("等待仪表加入网络并报告 TCP 地址…")
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self, weak source] in
            let totalTicks = compatibility
                ? Int(NiuPhoneHotspotCompatibility.pollBudget / 0.5) : 20
            let refreshEvery = compatibility ? 2 : 4
            for tick in 0..<totalTicks {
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
                if generation > 0, tick % refreshEvery == 0, !source.projectionInfoReady,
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
                    let fallback = compatibility
                        ? CWL("车辆加入外部 Wi-Fi 失败，请核对所用热点的名称与密码，未自动重发。")
                        : CWL("仪表入网失败，请检查热点名称与密码。")
                    self.failNiuJoin(link.mode == .phoneHotspot
                        ? (self.niuPhoneHotspotStartupProblem()?.message ?? fallback) : fallback)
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
                                               detail: compatibility ? "兼容模式等待网络/TCP/地址超时" : "未收到车辆地址或入网状态")
            let fallback = compatibility
                ? CWL("未收到仪表地址。请确认两台设备已连接同一个外部 Wi-Fi，再重试。")
                : CWL("未收到可用的仪表地址，请检查网络或手动填写 IPv4。")
            self?.failNiuJoin(link.mode == .phoneHotspot
                ? (self?.niuPhoneHotspotStartupProblem()?.message ?? fallback) : fallback)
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
            let compatibility = NiuPhoneHotspotCompatibility.applies(model: NiuVideoSettings.load().model,
                                                                     mode: mode)
            log(CWL("小牛投屏：已读取车辆地址 ") + server + CWL("（仅本次，未写入手动 IP，不会保存）"))
            updateNiuStatus(compatibility
                ? CWL("已读取车辆当前上报 IPv4 \(server)（仅本次，不缓存、不使用默认网关）。启动时会重新校验热点路由，手填 IP 仍优先。")
                : CWL("已读取车辆地址 \(server)（仅本次）。留空手动 IP 时，本次启动会重新校验后再使用；不会保存。"))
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

    private func phoneRouteScope() -> String? {
        guard let digest = NiuKqiCredentialVault.shared.boundPeerDigest(),
              let name = currentNiuPhoneHotspotProfile()?.name else { return nil }
        if let selected = NiuBLEPreset.selected?.digest, selected != digest { return nil }
        return NiuWLANHistory.scope(boundPeerDigest: digest, model: niuWLANModelKey + "|" + name,
                                    mode: .phoneHotspot)
    }

    private func cachedPhoneCandidate() -> String? {
        guard niuProvisioningStartTarget == nil, activeNiuAutoProvisioning == nil,
              NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource == nil else { return nil }
        return phoneHistoryCandidate(maxAge: 86_400)
    }

    private func phoneStartup(for mode: NiuWifiLinkMode) -> NiuPhoneStartup? {
        guard mode == .phoneHotspot else { return nil }
        return NiuPhoneStartup(history: phoneHistoryCandidate(),
                               discoveryDeadline: niuProvisioningStartTarget?.discoveryDeadline)
    }

    private func phoneHistoryCandidate(maxAge: TimeInterval = .infinity) -> String? {
        guard let scope = phoneRouteScope(),
              let cache = UserDefaults.standard.dictionary(forKey: phoneRouteCacheKey),
              cache["scope"] as? String == scope, let time = cache["time"] as? Double,
              (0...maxAge).contains(Date().timeIntervalSince1970 - time),
              let ip = cache["ip"] as? String, let local = cache["local"] as? String,
              dashboardLink(ip, .phoneHotspot)?.address == local else { return nil }
        return ip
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
        if mode == .phoneHotspot, transientNiuTarget == nil, let candidate = cachedPhoneCandidate() {
            return candidate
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
        let compatibility = NiuPhoneHotspotCompatibility.applies(model: NiuVideoSettings.load().model,
                                                                 mode: mode)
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
        if compatibility {
            let message = niuPhoneHotspotStartupProblem()?.message
                ?? CWL("请先完成车辆授权与手机热点配网。仪表接受配网后，启动时会尝试历史地址和当前热点内的仪表。")
            if start {
                updateNiuStatus(message)
                statusLabel.text = message
            } else {
                niuSetupNote(message, title: CWL("查找仪表 IP"))
            }
            return
        }
        let links = dashboardLinks()
        let initialEpoch = NiuBluetoothViewController.liveDashboardEpoch
        let browser = NiuDashboardDiscovery()
        localDashboard = nil
        dashboardSearch = browser
        let message = niuPhoneHotspotFailureMessage(CWL("正在查找仪表 IP…"))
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
            return mode == .phoneHotspot && self.niuLocalCandidates(for: mode).isEmpty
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
                finish(progress == .failed ? self.niuPhoneHotspotFailureMessage(CWL("仪表入网失败，请核对热点设置。"))
                                           : CWL("仪表仍在入网，请稍后重试。"))
                return
            }
            if progress == .connected && hint == nil {
                finish(self.niuPhoneHotspotFailureMessage(CWL("仪表已入网，尚未上报 TCP 地址。请稍后重试。")))
                return
            }
            if NiuBluetoothViewController.liveDashboardEpoch != initialEpoch {
                finish(CWL("车辆会话或地址已变化，请重新查找。"))
                return
            }
            let available = mode == .phoneHotspot ? self.dashboardLinks() : links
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
                finish(self.niuPhoneHotspotFailureMessage(CWL("未发现仪表。请确认仪表已入网并允许本地网络访问，或手动填写仪表 IPv4。")))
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
        if outputMode == .niuBLE { warnIfWifiOnly() }
    }
    @objc private func audioSettingChanged() {
        UserDefaults.standard.set(selectedSoundOutput.rawValue, forKey: "soundOutput")
    }
    @objc private func receiverNameChanged() {
        guard !running else { return }
        UserDefaults.standard.set(nameField.text ?? "CarWithin", forKey: "receiverName")
    }

    /// Shows settings and, when needed, takes the user to the relevant connection settings.
    func revealSettings(wifi: Bool = false, output: Bool = false, vehicle: Bool = false, niuModels: Bool = false) {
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
        if niuModels { navigation.pushViewController(niuModelPresetsPage(), animated: false) }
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
        if outputMode == .niu || outputMode == .niuBLE {
            return page(CWL("使用说明")) { [unowned self] in self.niuUsageSections() }
        }
        return page(CWL("使用说明")) {
            [
                SettingsSection(CWL("1. 先连 Wi-Fi"), [
                    .guide(CWL("让 iPhone 加入 Wi-Fi"), icon: ("wifi", .systemBlue),
                           CWL("路由器、车机 Wi-Fi 或另一台手机的热点都可以。有网、没网都能投屏。运行 CarWithin 的 iPhone 需要实际加入 Wi-Fi，自己开热点不能代替这一步。")),
                    .guide(CWL("选择同名预设"), icon: ("list.bullet", .systemBlue),
                           CWL("回到 CarWithin，在「Wi-Fi 预设」选择刚连的网络。首次使用时，请在「Wi-Fi 管理」点「新建」。"))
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

    private func niuUsageSections() -> [SettingsSection] {
        let ble = outputMode == .niuBLE
        let firstUse = needsNiuModelSelection
        let hotspot = !ble && NiuWifiLinkSettings.load().mode.currentMode == .phoneHotspot
        let dashboardAP = !ble && NiuDashboardAP.selected()
        let mode = dashboardAP ? NiuDashboardAP.title : (ble ? CWL("蓝牙投屏") : (hotspot ? CWL("外部 Wi-Fi") : CWL("仪表 Wi-Fi")))
        let model = SettingsSection(CWL("1. 确认车型"),
            footer: CWL("请停车操作。按年款和屏幕尺寸选择车型，改装车以实际安装的仪表为准。"), [
                .page(CWL("车型预设"), icon: ("shippingbox", .systemBlue),
                      detail: { [unowned self] in self.vehiclePresetDetailTitle() }) { [unowned self] in
                    self.vehiclePresetsPage()
                }
            ])
        let pairing: [SettingsRow] = [
            SettingsRow(title: CWL("登录小牛账号"), icon: ("person.crop.circle.fill", .systemIndigo),
                kind: .page({ [unowned self] in self.niuAccountPage() }),
                subtitle: { CWL("选择账号区域，输入账号和密码，点「登录并获取车辆」。有多辆车时，选中本次投屏的车辆。") }),
            SettingsRow(title: CWL("连接蓝牙"), icon: ("antenna.radiowaves.left.and.right", .systemBlue),
                kind: .page({ [unowned self] in self.makeNiuBluetoothController(.presets) }),
                subtitle: { CWL("打开仪表和手机蓝牙，在「蓝牙预设」点「扫描附近仪表」。选中自己的仪表，点「保存并自动连接」。") })
        ]
        let showPairing = firstUse || hotspot || ble || dashboardAP
        var steps: [SettingsRow] = showPairing ? pairing : []
        if ble {
            steps.append(SettingsRow(title: CWL("外部 Wi-Fi（手机连外部热点）"), icon: ("wifi", .systemTeal),
                kind: .page({ [unowned self] in self.presetsPage() }),
                subtitle: { CWL("启动本机 CarPlay 前，在系统设置连接另一部手机的热点或路由器，再到「Wi-Fi 预设」选择同名网络。本机热点不可用。仪表只连蓝牙，选「地图」或「仪表」时无需外部 Wi-Fi。") }))
            steps.append(.guide(CWL("启动时自动授权"), icon: ("checkmark.shield.fill", .systemTeal),
                CWL("回首页开始投屏，App 会连接并授权所选仪表。蓝牙传图无需开启个人热点。")))
        } else if firstUse {
            steps.append(.guide(CWL("按车型选择连接方式"), icon: ("wifi", .systemTeal),
                CWL("普通仪表 Wi-Fi 可跳过账号和蓝牙步骤。使用蓝牙投屏或外部 Wi-Fi 启动本机 CarPlay 时，请让 iPhone 连接另一部手机的热点或路由器。选好车型后，回这里查看对应步骤。")))
        } else if dashboardAP {
            steps.append(SettingsRow(title: CWL("兼容 Wi-Fi 一键启动"), icon: ("wifi.router.fill", .systemTeal),
                kind: .page({ [unowned self] in self.presetsPage() }),
                subtitle: { CWL("在「Wi-Fi 预设 → 兼容 Wi-Fi」绑定仪表网络，回首页点「启动本机 CarPlay」。App 会通过蓝牙开启热点并请求加入，按系统提示确认即可。首次未绑定时，请按提示加入并保存网络。") }))
        } else if hotspot {
            steps.append(SettingsRow(title: CWL("外部 Wi-Fi（手机连外部热点）"), icon: ("personalhotspot", .systemTeal),
                kind: .page({ [unowned self] in self.presetsPage() }),
                subtitle: { CWL("在系统设置连接另一部手机的热点或路由器，再到「Wi-Fi 预设」选同名网络并核对密码。启动时通过蓝牙让仪表加入同一网络。本机 CarPlay 不支持 iPhone 自开的热点。") }))
        } else {
            steps.append(SettingsRow(title: CWL("加入仪表 Wi-Fi"), icon: ("wifi", .systemBlue),
                kind: .page({ [unowned self] in self.presetsPage() }),
                subtitle: { CWL("打开仪表热点，在 iPhone「设置」中加入该网络。回到「Wi-Fi 预设」选择同名网络，无需登录小牛账号或连接蓝牙。") }))
        }
        let connection = SettingsSection(firstUse ? CWL("2. 连接仪表") : CWL("2. 连接仪表 · {1}", [mode]),
            footer: firstUse ? CWL("兼容 Wi-Fi、外部 Wi-Fi 配网和蓝牙投屏需要完成账号授权。") : nil, steps)
        let sources = SettingsSection(CWL("3. 回首页选择画面"), [
            .guide(CWL("本机 CarPlay"), icon: ("car.fill", .systemBlue),
                   CWL("在「小牛独立投屏来源」选 CarPlay，点「启动本机 CarPlay」。首次使用请先检查「MFi 身份」。")),
            .guide(CWL("地图与仪表"), icon: ("location.fill", .systemGreen),
                   CWL("选「地图」或「仪表」，打开设置预览画面，再点「开始投屏」。这两种来源无需启动 CarPlay。"))
        ])
        let issues = SettingsSection(CWL("常见问题"), [
            .guide(CWL("找不到仪表"), icon: ("antenna.radiowaves.left.and.right", .systemOrange),
                   ble || hotspot || firstUse
                    ? CWL("核对账号里的车辆和蓝牙预设，允许蓝牙访问。断开其他手机与仪表的连接，再重新扫描。")
                    : CWL("确认 iPhone 仍连着仪表热点，允许 CarWithin 访问本地网络，再核对仪表 IP。")),
            .guide(CWL("已连接但没有画面"), icon: ("arrow.clockwise", .systemOrange),
                   CWL("先点「刷新画面」。若只有 CarPlay 卡住，请核对「MFi 身份」和 Wi-Fi 预设。使用蓝牙投屏或外部 Wi-Fi 时，请检查 iPhone 已加入外部网络。")),
            .guide(CWL("导出日志"), icon: ("doc.text", .systemGray),
                   CWL("在「设置 → 诊断与实验」打开调试模式。重现问题后，进入「日志」点「导出完整日志」。"))
        ])
        var sections = [model, connection, sources]
        if !showPairing { sections.append(SettingsSection(CWL("账号与蓝牙（可选）"), pairing)) }
        return sections + [issues]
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

    private func niuAccountPage() -> NiuAccountController {
        let page = NiuAccountController()
        page.canSwitchVehicle = { [weak self] in self?.canSwitchAccountVehicle == true }
        page.applyRecommendation = { [weak self] in self?.applyNiuRecommendation($0) == true }
        page.onChange = { [weak self] in
            guard let self else { return }
            self.reloadVisibleSettings()
            if self.outputMode == .niuBLE, self.running || self.waitingForNetwork, self.warnIfWifiOnly() {
                self.stop()
            }
        }
        return page
    }

    fileprivate func rootSettingsPage() -> SettingsPageController {
        page(CWL("设置")) { [unowned self] in
            var connection: [SettingsRow] = [
                .page(CWL("使用说明"), icon: ("book.fill", .systemOrange)) { [unowned self] in self.usagePage() }
            ]
            connection.append(.page(CWL("小牛账号"), icon: ("person.crop.circle.fill", .systemIndigo), detail: {
                NiuKqiCredentialVault.shared.selectedVehicle()
            }) { [unowned self] in self.niuAccountPage() })
            if needsNetworkDetails {
                connection.append(.page(CWL("Wi-Fi 管理"), icon: ("wifi", .systemBlue), detail: { [unowned self] in
                    self.selectedSharedWiFiSSID(for: self.outputMode == .niu ? self.selectedNiuLinkMode : nil)
                        ?? CWL("未选择")
                }) { [unowned self] in self.wifiForm(adding: true) })
            }
            connection.append(.page(CWL("Wi-Fi 预设"), icon: ("list.bullet", .systemBlue), detail: { [unowned self] in
                self.outputMode == .niu ? (NiuDashboardAP.selected() ? NiuDashboardAP.title : NiuWifiLinkSettings.load().mode.shortTitle)
                    : (WiFiPresetStore.selected()?.ssid ?? CWL("未选择"))
            }) { [unowned self] in self.presetsPage() })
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
            connection.append(.page(CWL("车型预设"), icon: ("shippingbox", .systemBlue), detail: { [unowned self] in
                self.vehiclePresetDetailTitle()
            }) { [unowned self] in self.vehiclePresetsPage() })
            connection.append(.page(outputSettingsTitle, icon: ("slider.horizontal.3", .systemGray)) { [unowned self] in self.headUnitPage() })
            if outputMode == .niu {
                connection.append(.page(CWL("高级投屏选项"), icon: ("slider.horizontal.3", .systemIndigo), detail: { [unowned self] in
                    self.niuAdvancedSummary()
                }) { [unowned self] in self.niuAdvancedProjectionPage() })
            }
            connection.append(.page(CWL("MFi 身份"), icon: ("key.horizontal.fill", .systemIndigo), detail: { [unowned self] in
                self.identityStatusShort()
            }) { [unowned self] in self.identityPage() })
            if outputMode == .browser {
                connection.append(.page(CWL("HTTPS 设置"), icon: ("lock.shield", .systemBlue)) { [unowned self] in self.httpsSettingsPage() })
            }
            return [
                SettingsSection(CWL("连接与输出"), connection),
                SettingsSection("CarPlay", footer: autoStartHelp + "\n" + CWL("停止投屏后可切换。纯地图只影响外接画面，请在手机上操作。等待副屏或副屏断开时显示主屏。"), [
                    .page(CWL("画面"), icon: ("rectangle.on.rectangle", .systemGreen), detail: { [unowned self] in
                        if self.outputMode.isZXMoto { return "800×400 · H.264 · 30 FPS" }
                        if self.outputMode.zeehoProfile.map({ $0 != .zeeho62 }) == true || (self.outputMode.motorcycleProfile != nil && self.outputMode.motorcycleProfile?.transport != .thinkerRide) { return "跟随仪表上报尺寸" }
                        return self.outputMode.usesInstrumentWiFi ? CWL("仪表固定尺寸") : self.followsCarScreen ? CWL("跟随车机") : self.resolutionControl.selectedTitle.components(separatedBy: "（").first
                    }) { [unowned self] in self.displayPage() },
                    autoStartRow(),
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
                    .page(CWL("车把按键"), icon: ("gamecontroller", .systemBlue)) { [unowned self] in self.handlebarPage() }
                ]),
                SettingsSection("电池", [
                    .page("电池与 BMS", icon: ("battery.100", .systemGreen)) { [unowned self] in self.antBMS.settingsPage() }
                ]),
                SettingsSection(CWL("后台与画中画"), footer: CWL("锁屏前，请在 iPhone「设置 › 通用 › CarPlay › CarWithin」中打开「锁定时允许 CarPlay」。后台运行会增加耗电。画中画仅显示实时画面。离开 App 时自动开启需打开 iPhone「设置 › 通用 › 画中画」中的自动选项。\n所有车型默认开启后台定位保活，启动 App 时分步申请“始终”权限。仅在投屏运行且已获“始终”定位权限时生效。停止/关闭/失权立即释放。只用于维持后台运行，不保存、不记录、不上传坐标，不改变后台音频、画中画或地图定位。iOS 可能回收后台定位或挂起 App，开启不保证一定不断连。"), [
                    .control(CWL("锁屏与后台继续运行"), icon: ("lock.fill", .systemPurple), keepAliveSwitch),
                    .control(CWL("后台定位保活"), icon: ("location.fill", .systemGreen), globalLocationKeepAliveSwitch),
                    .action(CWL("定位权限"), icon: ("location.circle", .systemGray), detail: { [unowned self] in
                        Self.niuLocationAuthorizationSummary(self.niuLocationKeepAlive.authorizationStatus)
                    }) { [unowned self] in
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    },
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
                    .page(CWL("反馈和建议"), icon: ("bubble.left.and.bubble.right.fill", .systemBlue)) { [unowned self] in
                        self.feedbackPage()
                    },
                    .page(CWL("关于"), icon: ("info.circle.fill", .systemGray)) { [unowned self] in self.aboutPage() }
                ])
            ]
        }
    }

    /// Short "车型预设" detail for the settings root; full titles stay in the preset page.
    private func vehiclePresetDetailTitle() -> String? {
        if let importedVehicle { return Self.vehiclePresetName(importedVehicle.displayName) }
        if outputMode == .niu {
            if needsNiuModelSelection { return CWL("未选择") }
            if let activeCustom = NiuCustomPresetStore.activeRecord() { return activeCustom.payload.name }
            let settings = NiuVideoSettings.load()
            if let model = settings.model { return Self.vehiclePresetName(model.displayName) }
            if let presetName = settings.preset.modelName { return Self.vehiclePresetName(presetName) }
            return settings.preset == .custom ? CWL("自定义") : CWL("未选择")
        }
        if outputMode == .niuBLE {
            return Self.vehiclePresetName(NiuPhotoModel.current.title)
        }
        return nil
    }

    /// Drops only a trailing screen-size suffix such as " 4.3 寸" or " 5 inch".
    private static func vehiclePresetName(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.replacingOccurrences(
            of: #"\s+[0-9]+(?:\.[0-9]+)?\s*(?:英寸|寸|inches|inch|in|″|")$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        return stripped.isEmpty ? title : stripped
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
        SettingsSection(footer: CWL("设置仪表可见区域，边距留黑，避免状态栏遮挡画面。"), [
            .page(outputMode == .niu ? CWL("显示区域") : CWL("CarPlay 显示区域"), icon: ("rectangle.inset.filled", .systemGreen), detail: { [unowned self] in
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
        let preview = ViewAreaPreview()
        let summary = StatusLabel()
        summary.numberOfLines = 0
        summary.font = .preferredFont(forTextStyle: .footnote)
        summary.textColor = .secondaryLabel
        return page(outputMode == .niu ? CWL("显示区域") : CWL("CarPlay 显示区域")) { [unowned self] in
            let plan = self.planDisplay(for: self.targetScreen)
            func refresh() {
                let rect = self.loadViewArea(output: output).rect(width: plan.width, height: plan.height)
                preview.update(width: plan.width, height: plan.height, area: rect)
                summary.text = CWL("输出画面 {1}×{2}；CarPlay 区域 {3}×{4}，起点 ({5}, {6})。", [
                    String(plan.width), String(plan.height), String(rect.width), String(rect.height),
                    String(rect.x), String(rect.y)])
            }
            refresh()
            let current = self.loadViewArea(output: output)
            func margin(_ title: String, _ side: WritableKeyPath<DisplayViewArea, Int>, limit: Int) -> SettingsRow {
                let stepper = MarginStepper(maximum: limit)
                stepper.value = current[keyPath: side]
                stepper.isEnabled = !self.running
                stepper.addAction(UIAction { _ in
                    var area = self.loadViewArea(output: output)
                    area[keyPath: side] = stepper.value
                    self.saveViewArea(area, output: output)
                    refresh()
                }, for: .valueChanged)
                return .control(title, stepper)
            }
            var headerRows: [SettingsRow] = [.view(preview), .view(summary)]
            if output == HeadUnitOutput.niu.rawValue {
                headerRows.insert(.info(CWL("仪表与源画面"), niuSendSummary(NiuVideoSettings.load())), at: 0)
            }
            let marginFooter = output == HeadUnitOutput.niu.rawValue
                ? CWL("按 CarPlay 源画面的像素计算（小屏会自动放大源画布）。小牛 NX 风速 Pro 默认上边距 32 像素，NX Hyper 为 48 像素，仅在原版 320 最小可用区域能容纳时生效；U3 Pro 与其它车型默认全屏。边距按车型与尺寸独立保存，尊重已有用户保存值且不跨车型污染；下次启动 CarPlay、独立地图或骑行仪表时生效。独立地图和骑行仪表按发送分辨率计算。")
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
                    self.saveViewArea(.full, output: output)
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }])
            ]
        }
    }

    // MARK: 小牛投屏自定义配置

    private var niuCustomPresetsEditable: Bool {
        !running && !waitingForNetwork && !homePresetShortcutsLocked
    }

    private func niuCustomBaseName(for settings: NiuVideoSettings) -> String {
        if let model = settings.model { return model.displayName + CWL(" 自定义") }
        if let name = settings.preset.modelName { return name + CWL(" 自定义") }
        if settings.preset == .custom { return CWL("自定义") }
        let short = settings.preset.title.components(separatedBy: " · ").first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return short.isEmpty ? CWL("自定义") : short + CWL(" 自定义")
    }

    private func persistNiuCustomActiveIdentity(_ settings: NiuVideoSettings) {
        NiuPresetStore.save(settings.preset)
        NiuModelStore.save(settings.model)
        NiuModelStore.markMigrationComplete()
    }

    /// 所有手动参数保存的唯一入口：
    /// - 已选自定义：只更新同一条记录，不写基础内置存档；
    /// - 已选内置：首次实际变化才新建一条“原车型名 + 自定义”，并移入选中；
    /// - 同值/未变化：不新建也不改写。
    @discardableResult
    private func commitNiuManualSettings(_ settings: inout NiuVideoSettings,
                                         modeOverride: NiuWifiLinkMode? = nil,
                                         previousModeOverride: NiuWifiLinkMode? = nil,
                                         dashboardSelectionChanged: Bool = false) -> Bool {
        let previous = NiuVideoSettings.load()
        let previousMode = previousModeOverride ?? NiuWifiLinkSettings.load().mode
        let targetMode = modeOverride ?? previousMode
        guard settings != previous || targetMode != previousMode || dashboardSelectionChanged else { return false }
        if let selectedID = NiuCustomPresetStore.selectedID(),
           let record = NiuCustomPresetStore.record(id: selectedID) {
            var updated = record
            var payload = settings.customPresetFile(name: record.payload.name, mode: targetMode)
            payload.name = record.payload.name
            updated.payload = payload
            updated.basePresetRaw = settings.preset.rawValue
            updated.aspectEnabled = settings.aspectCompensation.isEnabled
            updated.aspectHorizontalPercent = settings.aspectCompensation.horizontalPercent
            updated.aspectVerticalPercent = settings.aspectCompensation.verticalPercent
            updated.responseLogging = settings.responseLogging
            updated.nxDirectStartupPolicyRaw = settings.transport.nxDirectStartupPolicy.rawValue
            updated.dashboardInterop = settings.transport.dashboard
            updated.dashboardAP = targetMode == .instrumentWiFi && NiuDashboardAP.selected()
            updated.frameOptions = settings.advanced.frames
            NiuCustomPresetStore.upsert(updated)
            persistNiuCustomActiveIdentity(settings)
            return true
        }
        let records = NiuCustomPresetStore.load()
        guard let uniqueName = NiuCustomPresetStore.uniqueName(
            baseName: niuCustomBaseName(for: previous),
            existingNames: records.map(\.name)) else { return false }
        let id = UUID().uuidString
        let record = settings.customPresetRecord(id: id, name: uniqueName, mode: targetMode)
        NiuCustomPresetStore.upsert(record)
        NiuCustomPresetStore.setSelectedID(id)
        persistNiuCustomActiveIdentity(settings)
        log(CWL("小牛投屏：已自动新建并选中自定义投屏配置"))
        return true
    }

    private func applyNiuCustomLinkMode(_ mode: NiuWifiLinkMode, dashboardAP: Bool?) {
        autoCurrentWiFiRequestToken = nil
        niuPhoneHotspotPasswordField.remaskPassword()
        var link = NiuWifiLinkSettings.load()
        let previous = link.mode
        let previousAP = NiuDashboardAP.selected()
        if let dashboardAP {
            NiuDashboardAP.setSelected(mode == .instrumentWiFi && dashboardAP)
        }
        if previous != mode || previousAP != NiuDashboardAP.selected() {
            link.setTarget(niuAddressField.text ?? "", for: previous)
            link.saveTarget(for: previous)
            UserDefaults.standard.removeObject(forKey: NiuModelStore.autoP2PKey)
            UserDefaults.standard.removeObject(forKey: NiuModelStore.previousLinkModeKey)
            clearNiuTransientAddress(cancelAutoJoin: true)
        }
        link.select(mode: mode)
        link.saveMode()
        syncNiuLinkControls(with: link)
        updateNiuLinkGuidance()
        log(CWL("小牛投屏：自定义配置已恢复连接方式（不自动发起连接）"))
    }

    private func selectNiuCustomPreset(id: String) {
        guard niuCustomPresetsEditable else { return }
        guard let record = NiuCustomPresetStore.record(id: id) else {
            if NiuCustomPresetStore.selectedID() == id { NiuCustomPresetStore.setSelectedID(nil) }
            reloadVisibleSettings()
            return
        }
        NiuCustomPresetStore.setSelectedID(record.id)
        NiuProjectionRecommendation.selectedWiFiPreset = true
        var settings = NiuVideoSettings.loadBase()
        settings.applyCustomPreset(record)
        persistNiuCustomActiveIdentity(settings)
        applyNiuCustomLinkMode(NiuCustomPresetModelMapping.mode(for: record.payload.mode), dashboardAP: record.dashboardAP)
        if outputMode != .niu {
            headUnitOutput.selectedSegmentIndex = HeadUnitOutput.niu.menuIndex
            headUnitOutputChanged()
        }
        refreshNiuIdleStatus()
        refreshNetworkSummary()
        reloadVisibleSettings()
        log(CWL("小牛投屏：已切换到选中的自定义投屏配置"))
    }

    private func addNiuCustomPresetFromCurrent(name: String) {
        guard niuCustomPresetsEditable else { return }
        let records = NiuCustomPresetStore.load()
        guard let uniqueName = NiuCustomPresetStore.uniqueName(baseName: name, existingNames: records.map(\.name)) else {
            alert(CWL("无法新建自定义配置"), CWL("配置名称需为 1–64 个字符，不能包含控制字符。"))
            return
        }
        let settings = NiuVideoSettings.load()
        let id = UUID().uuidString
        let record = settings.customPresetRecord(id: id, name: uniqueName,
                                                 mode: NiuWifiLinkSettings.load().mode)
        NiuCustomPresetStore.upsert(record)
        selectNiuCustomPreset(id: id)
        refreshNiuIdleStatus()
        refreshNetworkSummary()
        reloadVisibleSettings()
        log(CWL("小牛投屏：已新建并选中自定义投屏配置"))
    }

    private func promptAddNiuCustomPreset() {
        guard niuCustomPresetsEditable else { return }
        let settings = NiuVideoSettings.load()
        let existing = NiuCustomPresetStore.load().map(\.name)
        let suggested = NiuCustomPresetStore.uniqueName(baseName: niuCustomBaseName(for: settings),
                                                        existingNames: existing) ?? CWL("自定义")
        let host = settingsNavigation?.topViewController ?? self
        guard host.presentedViewController == nil else { return }
        let prompt = UIAlertController(
            title: CWL("新建自定义投屏"),
            message: CWL("复制当前有效的小牛 Wi-Fi 投屏设置并命名；创建后立即选中，后续修改会写回这条自定义，不影响原车型内置配置。"),
            preferredStyle: .alert)
        prompt.addTextField { field in
            field.placeholder = CWL("配置名称")
            field.text = suggested
            field.clearButtonMode = .whileEditing
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        let create = UIAlertAction(title: CWL("创建"), style: .default) { [weak self, weak prompt] _ in
            guard let self else { return }
            let name = (prompt?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                self.alert(CWL("无法新建自定义配置"), CWL("配置名称需为 1–64 个字符，不能包含控制字符。"))
                return
            }
            self.addNiuCustomPresetFromCurrent(name: name)
        }
        create.isEnabled = !suggested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        prompt.textFields?.first?.addAction(UIAction { [weak prompt, weak create] _ in
            let trimmed = (prompt?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            create?.isEnabled = !trimmed.isEmpty
        }, for: .editingChanged)
        prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        prompt.addAction(create)
        host.present(prompt, animated: true)
    }

    private func renameNiuCustomPreset(id: String) {
        guard niuCustomPresetsEditable, let record = NiuCustomPresetStore.record(id: id) else { return }
        let host = settingsNavigation?.topViewController ?? self
        guard host.presentedViewController == nil else { return }
        let prompt = UIAlertController(title: CWL("编辑名称"), message: nil, preferredStyle: .alert)
        prompt.addTextField { field in
            field.placeholder = CWL("配置名称")
            field.text = record.payload.name
            field.clearButtonMode = .whileEditing
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        let save = UIAlertAction(title: CWL("保存"), style: .default) { [weak self, weak prompt] _ in
            guard let self else { return }
            let raw = (prompt?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else {
                self.alert(CWL("无法保存名称"), CWL("配置名称需为 1–64 个字符，不能包含控制字符。"))
                return
            }
            let existingOtherNames = NiuCustomPresetStore.load()
                .filter { $0.id != id }.map(\.name)
            guard let uniqueName = NiuCustomPresetStore.uniqueName(baseName: raw,
                                                                    existingNames: existingOtherNames) else { return }
            guard var latest = NiuCustomPresetStore.record(id: id) else { return }
            latest.payload.name = uniqueName
            NiuCustomPresetStore.upsert(latest)
            self.reloadVisibleSettings()
            self.log(CWL("小牛投屏：已修改自定义投屏配置名称"))
        }
        save.isEnabled = !record.payload.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        prompt.textFields?.first?.addAction(UIAction { [weak prompt, weak save] _ in
            let trimmed = (prompt?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            save?.isEnabled = !trimmed.isEmpty
        }, for: .editingChanged)
        prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        prompt.addAction(save)
        host.present(prompt, animated: true)
    }

    private func deleteNiuCustomPreset(id: String) {
        guard niuCustomPresetsEditable else { return }
        guard let record = NiuCustomPresetStore.record(id: id) else {
            reloadVisibleSettings()
            return
        }
        let wasSelected = NiuCustomPresetStore.selectedID() == id
        NiuCustomPresetStore.remove(id: id)
        if wasSelected {
            let preset = NiuCustomPresetModelMapping.preset(
                for: record.payload.model, width: record.payload.width, height: record.payload.height,
                basePresetRaw: record.basePresetRaw.isEmpty ? nil : record.basePresetRaw)
            let resolution = preset == .custom
                ? NiuResolution(width: record.payload.width, height: record.payload.height)
                : nil
            _ = applyNiuPreset(preset, resolution: resolution, selectingOutput: false,
                               modelSelection: true)
        } else {
            reloadVisibleSettings()
        }
        log(CWL("小牛投屏：已删除自定义投屏配置"))
    }

    private func shareNiuCustomPreset(id: String) {
        guard niuCustomPresetsEditable, let record = NiuCustomPresetStore.record(id: id) else { return }
        do {
            let data = try NiuCustomPresetFileCodec.encode(record.payload)
            let filename = "CarWithin-NIUPreset-\(UUID().uuidString).cwprofile"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
            try data.write(to: url, options: [.atomic])
            presentShareSheet(for: url)
        } catch let error as NiuCustomPresetFileError {
            alert(CWL("无法分享配置"), error.message)
        } catch {
            alert(CWL("无法分享配置"), CWL("未能生成配置文件。"))
        }
    }

    private func confirmImportNiuCustomPreset(_ file: NiuCustomPresetFile) {
        guard niuCustomPresetsEditable else { return }
        let host = settingsNavigation?.topViewController ?? self
        guard host.presentedViewController == nil else { return }
        let fpsText = NiuFrameRate(rawValue: file.fps)?.summary ?? "\(file.fps) FPS"
        let mbpsText = file.mbps == 0 ? CWL("自动") : "\(file.mbps) Mbps"
        let modelText = NiuCustomPresetModelMapping.displayName(for: file.model)
        let modeText = NiuCustomPresetModelMapping.mode(for: file.mode).title
        let styleText = NiuCustomPresetModelMapping.effect(for: file.style).title
        let preview = CWL("车型：{1}\n连接方式：{2}\n画面：{3}×{4} · {5} · {6} · GOP {7} 秒\n协议：{8} · 兼容：{9}\n静止动效：{10} 秒 · {11}",
                          [modelText, modeText, String(file.width), String(file.height),
                           fpsText, mbpsText, String(file.gop),
                           NiuFragmentFormat(rawValue: file.packet)?.title ?? "\(file.packet)",
                           file.compatibility ? CWL("兼容连接开") : CWL("兼容连接关"),
                           String(file.staticSeconds), styleText])
        let alert = UIAlertController(
            title: CWL("导入自定义配置"),
            message: CWL("确认名称与参数后新增并选中本地配置；不会覆盖同名或已有配置，不会改动网络绑定、凭据或私有权限设置，也不会自动发起连接。\n\n") + preview,
            preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = CWL("配置名称")
            field.text = file.name
            field.clearButtonMode = .whileEditing
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        let confirm = UIAlertAction(title: CWL("导入并选中"), style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let raw = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else {
                self.alert(CWL("无法导入配置"), CWL("配置名称需为 1–64 个字符，不能包含控制字符。"))
                return
            }
            self.addImportedNiuCustomPreset(file, requestedName: raw)
        }
        confirm.isEnabled = !file.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        alert.textFields?.first?.addAction(UIAction { [weak alert, weak confirm] _ in
            let trimmed = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            confirm?.isEnabled = !trimmed.isEmpty
        }, for: .editingChanged)
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(confirm)
        host.present(alert, animated: true)
    }

    private func addImportedNiuCustomPreset(_ file: NiuCustomPresetFile, requestedName: String) {
        guard niuCustomPresetsEditable else { return }
        let existing = NiuCustomPresetStore.load()
        guard let uniqueName = NiuCustomPresetStore.uniqueName(baseName: requestedName,
                                                               existingNames: existing.map(\.name)) else {
            alert(CWL("无法导入配置"), CWL("配置名称需为 1–64 个字符，不能包含控制字符。"))
            return
        }
        var payload = file
        payload.name = uniqueName
        payload.format = NiuCustomPresetFileCodec.formatName
        payload.version = NiuCustomPresetFileCodec.version
        guard NiuCustomPresetFileCodec.isValid(payload) else {
            alert(CWL("无法导入配置"), NiuCustomPresetFileError.invalidValue("payload").message)
            return
        }
        let basePreset = NiuCustomPresetModelMapping.preset(
            for: payload.model, width: payload.width, height: payload.height)
        let record = NiuCustomPresetRecord(
            id: UUID().uuidString,
            payload: payload,
            basePresetRaw: basePreset.rawValue,
            aspectEnabled: false,
            aspectHorizontalPercent: 100,
            aspectVerticalPercent: 100,
            responseLogging: false,
            nxDirectStartupPolicyRaw: NiuNXDirectStartupPolicy.compatible.rawValue)
        NiuCustomPresetStore.upsert(record)
        selectNiuCustomPreset(id: record.id)
        alert(CWL("已导入自定义配置"), CWL("已新增并选中本地自定义配置；不会覆盖同名配置或改动本机网络绑定与私有权限。"))
    }

    private var canSwitchAccountVehicle: Bool {
        !running && !waitingForNetwork && !independentCoordinator.isCastingIndependent &&
            activeNiuAutoProvisioning == nil && pendingNiuProvisioning == nil && niuSetup == nil
    }

    private func applyNiuRecommendation(_ advice: NiuProjectionRecommendation) -> Bool {
        guard let preset = advice.preset else { return false }
        let mode = advice.preferredMode ?? NiuWifiLinkMode.modelSelectionDefault(for: preset.modelIdentity)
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
        autoCurrentWiFiRequestToken = nil
        if modelSelection {
            // 选择车型预设/账户建议属于内置预设切换：不自动创建自定义，并恢复内置配置。
            NiuCustomPresetStore.setSelectedID(nil)
        }
        var settings = NiuVideoSettings.load()
        let previousModel = settings.model
        let previousPreset = settings.preset
        settings.preset = preset
        if modelSelection {
            settings.model = preset.modelIdentity
            settings.refreshAfterMotion = false
            if settings.model == .nxPro2025 || settings.model == .fxPro2025 {
                settings.fragmentedWrite = true
                settings.fragmentDelayMs = 1
                // v15 上游已验证整套：NX/FX Pro 2025 均 SPS auto（2.2 已证零回包）。
                settings.spsLevel = .auto
                settings.checksum = .crc16
            } else if previousModel?.usesPhoneHotspotCompatibility == true {
                if settings.model == .nxtMaster2025 || settings.model == .fxtUltra2025 {
                    settings.fragmentedWrite = true
                    settings.fragmentDelayMs = 1
                    settings.spsLevel = .auto
                    settings.checksum = .crc16
                } else {
                    settings.loadPacketPreferences()
                }
            }
        }
        settings.resolution = resolution ?? preset.resolution ?? settings.resolution
        let effectiveModelDefaults = settings.model?.modelTransportDefaults ?? preset.modelTransportDefaults
        if !modelSelection, let model = settings.model,
           model.usesPhoneHotspotCompatibility || model == .u3Pro2026 || preset == .nxtHyper260 {
            // Keep the vehicle scope so 800×260 alone never enables NXT Hyper's 125% compensation.
            settings.preset = model.preset
        } else if let modelDefaults = effectiveModelDefaults {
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
            // 选择内置车型时恢复 60 FPS。手动调整分辨率或加载自定义预设保留原源帧率。
            settings.sourceFrameRate = .fps60
        }
        if let presetDefaults = settings.preset.videoDefaults(selecting: preset) {
            // 显式点选标准/车型预设：H.264、默认 60 FPS、固定 6,000,000 bit/s；
            // 用户已经选择「动态（10–60 FPS）」时保留动态帧率，其他独立设置同样保持不变。
            if settings.frameRate != .automatic {
                settings.frameRate = NiuFrameRate(rawValue: presetDefaults.frameRate) ?? settings.frameRate
            }
            settings.bitrateLimit = NiuBitrate(rawValue: presetDefaults.bitrateMbps) ?? settings.bitrateLimit
            // 预设选择允许把分片格式重置为默认倒计数；其他设置页不会改动格式。
            settings.format = .countdown
        }
        if modelSelection, settings.model?.usesCompatibilityVideoDefaults == true {
            // 三款兼容车型显式新选/重选：统一恢复 1.5.44 发送默认；
            // 连接方式单独按车型选择，U3 Pro 使用仪表 Wi-Fi。
            settings.quality = .extreme
            settings.frameRate = .fps60
            settings.bitrateLimit = .mbps6
            settings.sourceFrameRate = .fps60
            settings.keyframeInterval = settings.model == .nxWindPro2026 ? .second1 : .second2
            settings.fragmentedWrite = true
            settings.fragmentDelayMs = 1
            settings.autoRefresh = .ms3000
            settings.format = .countdown
            settings.checksum = .crc16
            settings.spsLevel = .auto
            settings.mergeKeyframeParameterSets = false
            settings.strictStart = false
            settings.periodicHeartbeat = false
            settings.heartbeatInterval = .second3
            settings.heartbeatTimeout = .off
            settings.responseLogging = false
            settings.idleHeartbeatCompat = false
        }
        if modelSelection {
            settings.transport.dashboard = NiuDashboardInterop()
            // v12: NX Pro 重选预设不能把仪表 Wi-Fi 心跳/回包清回关
            // （adapted() 读 dashboard）；其余车型保持清空复位。
            if settings.model == .nxPro2025 {
                settings.transport.applyNXProDefaults()
            }
        }
        let scopeChanged = settings.model != previousModel || settings.preset != previousPreset
        if scopeChanged {
            settings.advanced = NiuAdvancedProjectionStore.load(
                model: settings.model, preset: settings.preset)
        }
        // 车型/尺寸切换后读取目标车型自己的画面比例补偿，避免旧车型设置泄漏或覆盖目标设置。
        settings.aspectCompensation = NiuAspectCompensationStore.load(
            preset: settings.preset, model: settings.model, resolution: settings.resolution)
        if modelSelection, preset.modelIdentity == .fxPro2025 {
            // Re-selecting the FX Pro preset restores its experimental defaults (merge off).
            settings.mergeKeyframeParameterSets = false
            NiuKeyframeSendPolicy.reset()
        } else if modelSelection, preset.modelIdentity == .nxPro2025 {
            // NX uses the same default keyframe/dedup strategy but never enables FX-only merge.
            settings.mergeKeyframeParameterSets = false
        }
        if modelSelection {
            NiuProjectionRecommendation.selectedWiFiPreset = true
            settings.save()
            applyNiuModelLinkSelection(settings.model, preferredMode: preferredMode ?? preset.defaultLinkMode)
        } else {
            _ = commitNiuManualSettings(&settings)
        }
        if selectingOutput {
            headUnitOutput.selectedSegmentIndex = HeadUnitOutput.niu.menuIndex
            headUnitOutputChanged()
        }
        refreshNiuIdleStatus()
        refreshNetworkSummary()
        reloadVisibleSettings()
        return true
    }

    private func niuCustomPresetSubtitle(_ record: NiuCustomPresetRecord) -> String {
        let payload = record.payload
        let fps = NiuFrameRate(rawValue: payload.fps)?.summary ?? "\(payload.fps) FPS"
        let rate = payload.mbps == 0 ? CWL("自动") : "\(payload.mbps) Mbps"
        let link = NiuCustomPresetModelMapping.mode(for: payload.mode)
        let usesAP = record.dashboardAP ?? (NiuCustomPresetStore.selectedID() == record.id && NiuDashboardAP.selected())
        let mode = link == .instrumentWiFi && usesAP ? NiuDashboardAP.title : link.shortTitle
        return "\(payload.width)×\(payload.height) · \(fps) · \(rate) · \(mode)"
    }

    private func confirmNiuModel(_ name: String, detail: String, apply: @escaping () -> Void) {
        guard !running, !waitingForNetwork else { return }
        let prompt = UIAlertController(title: CWL("确认车型"), message: "\(name)\n\(detail)\n\n" + CWL("请核对车型、年份和仪表尺寸，确认与车辆一致。"), preferredStyle: .alert)
        prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        prompt.addAction(UIAlertAction(title: CWL("确认使用"), style: .default) { [weak self] _ in
            guard let self, !self.running, !self.waitingForNetwork else { return }
            apply()
        })
        (settingsNavigation?.topViewController ?? self).present(prompt, animated: true)
    }

    private func confirmNiuPhotoModel(_ model: NiuPhotoModel, apply: @escaping () -> Void) {
        let size = "\(NiuPhotoField.width.read(for: model))×\(NiuPhotoField.height.read(for: model))"
        confirmNiuModel(model.title, detail: CWL("蓝牙 · 外部 Wi-Fi") + " · JPEG " + size, apply: apply)
    }

    private func niuPresetSections() -> [SettingsSection] {
        let customEditable = niuCustomPresetsEditable
        let customRecords = NiuCustomPresetStore.load()
        let activeCustomID = NiuCustomPresetStore.activeRecord()?.id
        var customRows: [SettingsRow] = [
            SettingsRow.action(CWL("自定义"), icon: ("niu_nxt_hyper", .label),
                               detail: { CWL("新建并命名，复制当前有效设置") }) { [weak self] in
                self?.promptAddNiuCustomPreset()
            },
        ]
        customRows.append(contentsOf: customRecords.map { record in
            var row = SettingsRow.action(record.payload.name, icon: ("niu_nxt_hyper", .label)) { [weak self] in
                guard let self else { return }
                self.confirmNiuModel(record.payload.name, detail: "Wi-Fi · " + self.niuCustomPresetSubtitle(record)) { [weak self] in
                    self?.selectNiuCustomPreset(id: record.id)
                }
            }
            row.subtitle = { [weak self] in self?.niuCustomPresetSubtitle(record) ?? "" }
            row.checked = {
                self.outputMode == .niu && NiuCustomPresetStore.activeRecord()?.id == record.id &&
                    activeCustomID == record.id
            }
            if customEditable {
                row.onShare = { [weak self] in self?.shareNiuCustomPreset(id: record.id) }
                row.onRename = { [weak self] in self?.renameNiuCustomPreset(id: record.id) }
                row.onDelete = { [weak self] in self?.deleteNiuCustomPreset(id: record.id) }
            }
            return row
        })
        let customSection = SettingsSection(
            CWL("小牛投屏"),
            headerImage: "niu_nxt_hyper",
            footer: CWL("左滑或长按可分享、编辑名称、删除；分享导出 .cwprofile 文件，不包含 Wi-Fi/密码/IP/蓝牙/车辆/账户/定位或私有权限；导入不会覆盖同名配置，也不会改动本机网络绑定或私有权限。切换配置不会自动启动或发起连接。"),
            customRows)
        let wifiRows: [SettingsRow] = NiuPreset.niuModelCases.map { preset in
            let selectionMode = preset.defaultLinkMode ?? .instrumentWiFi
            let defaultTitle = preset.modelIdentity?.usesPhoneHotspotCompatibility == true
                ? NiuDashboardAP.title : selectionMode.shortTitle
            var row = SettingsRow.action(preset.modelName ?? preset.title,
                                         icon: Self.niuModelIcon(preset)) { [weak self] in
                self?.confirmNiuModel(preset.modelName ?? preset.title,
                                      detail: defaultTitle + " · " + Self.niuModelSubtitle(preset, current: nil)) { [weak self] in
                    self?.applyNiuPreset(preset, selectingOutput: true, modelSelection: true)
                }
            }
            row.subtitle = {
                let settings = NiuVideoSettings.load()
                let builtInSelected = NiuCustomPresetStore.activeRecord() == nil &&
                    (preset.modelIdentity.map { settings.model == $0 }
                        ?? (settings.model == nil && settings.preset == preset))
                let currentTitle = NiuDashboardAP.selected() ? NiuDashboardAP.title : NiuWifiLinkSettings.load().mode.currentMode.shortTitle
                return (builtInSelected ? currentTitle : defaultTitle) + " · " + Self.niuModelSubtitle(preset, current: builtInSelected ? settings : nil)
            }
            row.checked = { [weak self] in
                guard let self, self.outputMode == .niu,
                      NiuCustomPresetStore.activeRecord() == nil else { return false }
                let settings = NiuVideoSettings.load()
                return preset.modelIdentity.map { settings.model == $0 }
                    ?? (settings.model == nil && settings.preset == preset)
            }
            return row
        }
        let bluetoothRows: [SettingsRow] = NiuPhotoModel.allCases.map { model in
            let icon: String
            switch model {
            case .wind: icon = "niu_nx_wind"
            case .fxWind: icon = "niu_fx_wind"
            case .play: icon = "niu_nxt_play"
            case .mtSport2026: icon = "niu_mt_sport"
            case .fxtSport: icon = "niu_fxt_sport"
            case .nxtSport: icon = "niu_nxt_sport"
            }
            var row = SettingsRow.action(model.title, icon: (icon, .label)) { [weak self] in
                guard let self, !self.running, !self.waitingForNetwork else { return }
                self.confirmNiuPhotoModel(model) { [weak self] in
                    guard let self else { return }
                    NiuPhotoModel.current = model
                    NiuProjectionRecommendation.selectedWiFiPreset = false
                    self.headUnitOutput.selectedSegmentIndex = HeadUnitOutput.niuBLE.menuIndex
                    self.headUnitOutputChanged()
                }
            }
            row.subtitle = {
                let width = NiuPhotoField.width.read(for: model)
                let height = NiuPhotoField.height.read(for: model)
                let interval = NiuPhotoField.interval.read(for: model)
                return CWL("蓝牙 · 外部 Wi-Fi") + " · JPEG \(width)×\(height) · \(interval) ms" +
                    (model.needsVerification ? CWL(" · 待验证") : "")
            }
            row.checked = { [weak self] in
                self?.outputMode == .niuBLE && NiuPhotoModel.current == model
            }
            return row
        }
        return [
            customSection,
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
        case .nxHyper2026: return ("niu_nx_hyper", .label)
        case .nxPro2025: return ("niu_nx_pro", .label)
        case .fxPro2025: return ("niu_fx_pro", .label)
        case .nxtMaster2025: return ("niu_nxt_ultra", .label)
        case .fxtUltra2025: return ("niu_fxt_ultra", .label)
        case .u3All2026: return ("niu_u3_pro", .label)
        default: return ("scooter", .systemGray)
        }
    }

    /// 仅小牛 FX Pro 2025 的 Wi-Fi 输出显示：关键帧合并发送（实验，默认关，下次投屏生效）。
    private func niuFXProKeyframeSection(_ settings: NiuVideoSettings) -> SettingsSection? {
        guard settings.model == .fxPro2025, !NiuDashboardAP.selected() else { return nil }
        if NiuWifiLinkSettings.load().mode == .phoneHotspot {
            return SettingsSection(CWL("FX Pro 关键帧策略"), footer: nil, [
                .info(CWL("手机热点"), CWL("自动合并 SPS/PPS 与 IDR"), icon: ("rectangle.compress.vertical", .systemIndigo))
            ])
        }
        let strategyDetail: () -> String = {
            let current = NiuVideoSettings.load()
            guard current.model == .fxPro2025 else { return CWL("仅小牛 FX Pro 2025 可用") }
            return current.mergeKeyframeParameterSets
                ? CWL("已开启（实验）：每个 IDR 合并 SPS/PPS+IDR，下次投屏生效")
                : CWL("已关闭（默认）：分离 SPS/PPS 并会话内去重，下次投屏生效")
        }
        return SettingsSection(CWL("FX Pro 关键帧策略（实验）"), footer: CWL("仅小牛 FX Pro 2025 的 Wi-Fi 输出显示，默认关闭并单独保存。关闭时保持原有行为：主发送路径将每个 IDR 的 SPS/PPS 作为独立配置帧发送并在会话内去重；开启后主发送路径每个 H.264 IDR 以 SPS/PPS+IDR 同一访问单元发送（仍按当前分片格式正常分片），跳过拆分和会话内去重。不改变编码器档位、分辨率、帧率、SPS 等级、GOP、心跳或其他协议默认。切换只在下次启动 CarPlay 或独立投屏生效，不会热改当前会话；日志会标明本次会话策略，首帧写入不代表仪表已显示。"), [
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
        _ = commitNiuManualSettings(&settings)
        log("小牛投屏：FX Pro 关键帧合并发送（实验）\(enabled ? "已开启" : "已关闭")，下次启动 CarPlay/独立投屏生效；本次会话策略不变，写入不代表仪表已显示")
        refreshNiuIdleStatus()
    }

    /// 仪表互通开关：严格启动确认、周期心跳、心跳超时和回包日志互相独立。
    private func niuTransportSection() -> SettingsSection {
        let link = NiuWifiLinkSettings.load()
        let settings = NiuVideoSettings.load().adapted(for: link.mode)
        let dashboardAP = NiuDashboardAP.selected()
        let detail = dashboardAP
            ? CWL("先发送 05/09，再发送两次 05/07。收到有效 06/07 确认并等待仪表就绪后，分开发送 SPS/PPS 和关键帧。投屏期间保留本车已授权蓝牙连接。开启「连接保活」后每 3 秒发送一次 05/09。")
            : link.mode == .instrumentWiFi
            ? CWL("兼容模式临时使用旧握手、零校验并关闭心跳和超时。关闭可恢复原设置，手动调参会退出兼容模式。开启导航启动确认后，收到仪表确认才发送画面。空闲心跳需同时开启周期心跳。")
            : CWL("手机热点先发送 05/09 握手，再发送两次 05/07。收到有效 06/07 确认并等待仪表就绪后发送画面。开启空闲心跳后，写入空闲超过 3 秒时补发 05/09。")
        var rows: [SettingsRow] = []
        if link.mode == .instrumentWiFi && !dashboardAP {
            rows.append(niuToggleRow(CWL("仪表热点兼容模式"), icon: ("wifi", .systemBlue),
                                     value: settings.transport.dashboard.compatibility) { [unowned self] value in
                guard !self.waitingForNetwork else { return }
                var saved = NiuVideoSettings.load()
                saved.transport.dashboard.compatibility = value
                _ = self.commitNiuManualSettings(&saved)
            })
        }
        rows += [
            niuToggleRow(CWL("导航启动确认"), icon: ("checkmark.shield.fill", .systemGreen),
                         value: settings.strictStart,
                         enabled: !dashboardAP && link.mode != .phoneHotspot) { [unowned self] value in
                self.saveNiuTransport { $0.strictStart = value }
            }
        ]
        if link.mode == .phoneHotspot {
            rows.append(niuToggleRow(CWL("空闲心跳"), icon: ("waveform.path.ecg", .systemTeal),
                                     value: settings.periodicHeartbeat) { [unowned self] value in
                self.saveNiuTransport { $0.periodicHeartbeat = value }
            })
            rows.append(niuToggleRow(CWL("仪表心跳超时检测（8 秒）"), icon: ("timer", .systemOrange),
                                     value: settings.heartbeatTimeout != .off) { [unowned self] value in
                self.saveNiuTransport { $0.heartbeatTimeout = value ? .second10 : .off }
            })
        } else {
            if dashboardAP {
                rows.append(niuToggleRow(CWL("周期心跳（3 秒）"), icon: ("waveform.path.ecg", .systemTeal),
                                         value: true, enabled: false) { _ in })
            } else {
                rows += [
                    niuToggleRow(CWL("周期心跳"), icon: ("waveform.path.ecg", .systemTeal),
                                 value: settings.periodicHeartbeat) { [unowned self] value in
                        self.saveNiuTransport { $0.periodicHeartbeat = value }
                    },
                    niuToggleRow(CWL("空闲心跳兼容（写>3s/读>10s）"), icon: ("waveform.path.ecg.rectangle", .systemTeal),
                                 value: settings.idleHeartbeatCompat) { [unowned self] value in
                        self.saveNiuTransport { $0.idleHeartbeatCompat = value }
                    },
                    SettingsRow.page(CWL("心跳发送间隔"), icon: ("clock", .systemBlue),
                                     detail: { "\(settings.heartbeatInterval.rawValue) 秒" }) { [unowned self] in
                        self.niuHeartbeatIntervalPage()
                    }
                ]
            }
            rows += [
                SettingsRow.page(CWL("心跳超时检测"), icon: ("timer", .systemOrange),
                                 detail: { settings.heartbeatTimeout.title }) { [unowned self] in
                    self.niuHeartbeatTimeoutPage()
                }
            ]
        }
        rows += [
            niuToggleRow(CWL("仪表回包日志"), icon: ("doc.text", .systemGray),
                         value: settings.responseLogging) { [unowned self] value in
                var saved = NiuVideoSettings.load()
                if link.mode == .instrumentWiFi { saved.transport.dashboard.responseLogging = value }
                else { saved.responseLogging = value }
                _ = self.commitNiuManualSettings(&saved)
            }
        ]
        return SettingsSection(CWL("仪表互通"), footer: detail, rows)
    }

    private func niuNXDirectStartupPolicyPage() -> SettingsPageController {
        page(CWL("直连启动策略")) { [unowned self] in
            let settings = NiuVideoSettings.load()
            guard !self.running, !self.waitingForNetwork else {
                return [SettingsSection(footer: CWL("投屏运行或等待连接期间不可修改启动策略。"), [])]
            }
            let rows: [SettingsRow] = NiuNXDirectStartupPolicy.allCases.map { policy in
                var row = SettingsRow.action(policy.title,
                                             icon: (policy == .compatible ? "bolt.horizontal.fill" : "checkmark.shield.fill",
                                                    policy == .compatible ? .systemGreen : .systemOrange)) { [unowned self] in
                    guard !self.running, !self.waitingForNetwork else { return }
                    self.saveNiuTransport { $0.transport.nxDirectStartupPolicy = policy }
                    self.log("小牛投屏：NX 风速 Pro 2026 直连启动策略已设为" + policy.title + "，下次启动生效；仅该车型直连会话使用，不改其他车型或普通模式")
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.subtitle = { policy.summary }
                row.checked = { NiuVideoSettings.load().transport.nxDirectStartupPolicy == policy }
                return row
            }
            return [SettingsSection(footer: CWL("仅适用于小牛 NX 风速 Pro 2026 的 Wi-Fi 直连会话，独立保存且默认兼容启动；不改变其他车型、普通仪表 Wi-Fi/热点/已配置网络的通用互通设置。运行中不可变更；明确有效拒绝仍停止发送且不会自动重试或误报出画。"),
                                     rows)]
        }
    }

    private func niuToggleRow(_ title: String, icon: (String, UIColor), value: Bool,
                              enabled: Bool? = nil,
                              onChange: @escaping (Bool) -> Void) -> SettingsRow {
        let toggle = UISwitch()
        toggle.isOn = value
        toggle.isEnabled = !running && (enabled ?? true)
        toggle.addAction(UIAction { [weak self, weak toggle] _ in
            guard let self, let toggle, !self.running, enabled ?? true else { return }
            onChange(toggle.isOn)
            self.refreshNiuIdleStatus()
            (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
        }, for: .valueChanged)
        return .control(title, icon: icon, toggle)
    }

    private func saveNiuTransport(_ change: (inout NiuVideoSettings) -> Void) {
        guard !running, !waitingForNetwork else { return }
        var settings = NiuVideoSettings.load()
        settings.updateInterop(for: NiuWifiLinkSettings.load().mode, change)
        _ = commitNiuManualSettings(&settings)
        refreshNiuIdleStatus()
    }

    private func saveNiuPhoneHotspotLowBitrate(_ enabled: Bool) {
        guard !running else { return }
        NiuVideoSettings.setPhoneLowBitrate(enabled)
        log("小牛投屏：手机热点低码率自适应\(enabled ? "已开启" : "已关闭")，仅手机热点运行期生效，下次启动生效")
        refreshNiuIdleStatus()
    }

    /// 高级投屏选项摘要（设置根页/输出页入口显示）。
    private func niuAdvancedSummary() -> String {
        let settings = NiuVideoSettings.load()
        var parts: [String] = []
        if settings.advanced.adaptiveFragmentPacing { parts.append(CWL("自适应分片")) }
        if settings.advanced.linkWatchdogReconnect { parts.append(CWL("卡顿重连")) }
        if settings.advanced.activeDelayEnabled {
            parts.append(CWL("延迟 ") + NiuActiveDelayPolicy.title(tenths: settings.advanced.activeDelayTenths))
        }
        if settings.advanced.staticRefreshInterval != .off {
            parts.append(CWL("静止刷新 ") + settings.advanced.staticRefreshInterval.title)
        }
        if settings.advanced.encodingStrategy1_5_44 { parts.append(CWL("编码策略")) }
        return parts.isEmpty ? CWL("新功能默认关闭") : parts.joined(separator: " · ")
    }

    /// 收拢的高级投屏选项页：适用于全部小牛 Wi-Fi 连接方式；按车型独立持久化；运行中禁改。
    fileprivate func niuAdvancedProjectionPage() -> SettingsPageController {
        page(CWL("高级投屏选项")) { [unowned self] in
            let settings = NiuVideoSettings.load()
            let mode = NiuWifiLinkSettings.load().mode
            let editable = !self.running && !self.waitingForNetwork && !self.homePresetShortcutsLocked
            let ap = mode == .instrumentWiFi && NiuDashboardAP.selected()
            let scopeText = CWL("当前连接方式：{1}", [ap ? NiuDashboardAP.title : mode.title])
            var linkRows: [SettingsRow] = [
                niuToggleRow(CWL("自适应分片"), icon: ("square.stack.3d.up", .systemBlue),
                             value: settings.advanced.adaptiveFragmentPacing, enabled: editable) { [unowned self] value in
                    self.saveNiuAdvanced { $0.adaptiveFragmentPacing = value }
                    self.log("小牛投屏：自适应分片\(value ? "已开启" : "已关闭（使用保存的固定分片间隔）")，下次启动生效")
                },
                niuToggleRow(CWL("链路卡顿重连"), icon: ("arrow.clockwise", .systemGreen),
                             value: settings.advanced.linkWatchdogReconnect, enabled: editable) { [unowned self] value in
                    self.saveNiuAdvanced { $0.linkWatchdogReconnect = value }
                    self.log("小牛投屏：链路看门狗\(value ? "已开启" : "已关闭")，下次启动生效")
                },
                .info(CWL("BMS 悬浮窗"), CWL("保留合成，不提供关闭"), icon: ("battery.100", .systemGreen))
            ]
            if ap {
                let tuning = settings.advanced.frames.bounded.latency
                func option(_ title: String, _ icon: String, _ key: WritableKeyPath<NiuLatencyOptions, Bool>) -> SettingsRow {
                    self.niuToggleRow(title, icon: (icon, .systemTeal), value: tuning[keyPath: key],
                                      enabled: editable) { [unowned self] value in
                        self.saveNiuAdvanced { advanced in
                            var options = advanced.frames.latency
                            options[keyPath: key] = value
                            advanced.frames.compatible = options
                        }
                    }
                }
                linkRows.append(option(CWL("动态码率和帧率"), "speedometer", \.adaptive))
                linkRows.append(option(CWL("减少重复关键帧"), "rectangle.on.rectangle", \.coalesce))
                linkRows.append(option(CWL("优先最新画面"), "bolt.fill", \.latest))
                linkRows.append(option(CWL("连接保活"), "heart.fill", \.keepAlive))
            }
            let frame = settings.advanced.frames.resolved(forDashboardAP: ap)
            var compression = [niuToggleRow(CWL("大帧动态压缩"), icon: ("arrow.down.right.and.arrow.up.left", .systemTeal),
                value: frame.enabled, enabled: editable) { [unowned self] value in
                    self.saveNiuAdvanced { $0.frames.editProtection(forDashboardAP: ap) { $0.enabled = value } }
                }]
            if frame.enabled {
                compression.append(self.frameChoice(CWL("触发阈值"), \.trigger, NiuFrameOptions.triggers, " KiB", ap: ap))
                compression.append(self.frameChoice(CWL("压缩后目标"), \.target,
                    NiuFrameOptions.targets.filter { $0 <= frame.trigger }, " KiB", ap: ap))
                compression.append(self.frameChoice(CWL("最大重编码次数"), \.retries, [1, 2], " 次", ap: ap))
            }
            var stickers = [niuToggleRow(CWL("自定义弹跳图案"), icon: ("photo", .systemPurple),
                value: frame.sticker, enabled: editable) { [unowned self] value in
                    self.saveNiuAdvanced {
                        $0.frames.sticker = value
                        if value && $0.staticRefreshInterval == .off { $0.staticRefreshInterval = .seconds5 }
                    }
                }]
            if frame.sticker {
                if self.processingSticker {
                    stickers.append(.info(CWL("图案"), CWL("正在处理…"), icon: ("photo", .systemGray)))
                } else if editable {
                    stickers.append(.action(NiuLocalSticker.available ? CWL("更换图案") : CWL("导入 PNG 或 5 秒内绿幕视频"),
                        icon: ("folder", .systemBlue)) { [unowned self] in
                        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.png, .movie], asCopy: true)
                        self.stickerPicker = picker
                        picker.delegate = self
                        (self.settingsNavigation?.topViewController ?? self).present(picker, animated: true)
                    })
                    if NiuLocalSticker.available {
                        stickers.append(.action(CWL("删除本机图案"), icon: ("trash", .systemRed), destructive: true) { [unowned self] in
                            do { try NiuLocalSticker.remove() }
                            catch { self.alert(CWL("删除失败"), error.localizedDescription) }
                            self.reloadVisibleSettings()
                        })
                    }
                }
                stickers.append(self.frameChoice(CWL("图案大小"), \.size, NiuFrameOptions.sizes, "%"))
                stickers.append(self.frameChoice(CWL("反弹速度"), \.speed, NiuFrameOptions.speeds, " 像素/秒"))
            }
            var staticRows: [SettingsRow] = [
                .page(CWL("静止刷新间隔"), icon: ("timer", .systemTeal), detail: {
                    NiuVideoSettings.load().advanced.staticRefreshInterval.title
                }) { [unowned self] in self.niuStaticRefreshIntervalPage() },
                .page(CWL("刷新方式"), icon: ("sparkles", .systemIndigo), detail: {
                    NiuVideoSettings.load().advanced.staticRefreshEffect.title
                }) { [unowned self] in self.niuStaticRefreshEffectPage() },
                niuToggleRow(CWL("显示独立白圈（柔光）"), icon: ("circle.circle", .systemOrange),
                             value: settings.advanced.showBreathingRing, enabled: editable) { [unowned self] value in
                    self.saveNiuAdvanced { $0.showBreathingRing = value }
                }
            ]
            var delayRows: [SettingsRow] = [
                niuToggleRow(CWL("主动延迟"), icon: ("clock.arrow.circlepath", .systemBlue),
                             value: settings.advanced.activeDelayEnabled, enabled: editable) { [unowned self] value in
                    self.saveNiuAdvanced { $0.activeDelayEnabled = value }
                    self.log("小牛投屏：主动延迟\(value ? "已开启" : "已关闭")，下次启动生效")
                },
                .page(CWL("延迟时间"), icon: ("clock", .systemBlue), detail: {
                    NiuActiveDelayPolicy.title(tenths: NiuVideoSettings.load().advanced.activeDelayTenths)
                }) { [unowned self] in self.niuActiveDelayPage() }
            ]
            var codingRows: [SettingsRow] = [
                niuToggleRow(CWL("1.5.44 编码策略"), icon: ("film.fill", .systemPurple),
                             value: settings.advanced.encodingStrategy1_5_44, enabled: editable) { [unowned self] value in
                    self.saveNiuAdvanced { $0.encodingStrategy1_5_44 = value }
                    self.log("小牛投屏：1.5.44 编码策略\(value ? "已开启" : "已关闭")，下次启动生效")
                }
            ]
            return [
                SettingsSection(CWL("适用范围"), footer: CWL("链路、刷新和编码参数适用于全部小牛 Wi-Fi 连接方式，并按车型独立保存；修改后下次启动生效。"), [
                    .info(CWL("当前车型"), Self.niuPresetSummary(settings), icon: ("car.fill", .systemIndigo)),
                    .info(CWL("当前会话"), scopeText, icon: ("info.circle", .systemGray))
                ]),
                SettingsSection(CWL("投屏链路"), footer: ap ? CWL("连续写入过慢时下调码率和帧率，稳定后逐步恢复。合并重复自动刷新，保留手动刷新。开启主动延迟时暂停最新画面优先。连接保活启用 TCP 保活和 3 秒周期心跳，关闭后仪表热点可能休眠。修改后下次投屏生效。") : CWL("自适应分片与链路卡顿重连默认开启，可分别关闭。关闭后仍保留明确拒绝/占用停发等安全行为。"), linkRows),
                SettingsSection(CWL("大帧保护"), footer: CWL("适用于所有小牛 Wi-Fi 模式。超限时临时降码率重编当前画面，稳定 6 秒后逐步恢复。目标为尽力压缩，重编可能增加延迟。"), compression),
                SettingsSection(CWL("弹跳图案"), footer: CWL("素材在本机共用，开启时替代静止刷新方式，未导入时使用呼吸光影。关闭静止刷新或启用主动延迟时暂停。"), stickers),
                SettingsSection(CWL("静止动态刷新"), footer: CWL("关闭（默认）时不产生额外帧或内存负担。画面变化超过 18% 时重新计时，局部倒计时等小变化不会中断静止刷新。达到设定秒数后，呼吸和水波按 10 Hz 连续刷新（不重复绘制同一相位）：亮度 5 秒周期 ±3%，水波沿 8 秒环形轨迹，独立白圈为相反轨迹的淡白色径向柔光（0.06→0，半径短边 0.55），仅呼吸/水波绘制；暗场为 0.12 遮罩、黑场单帧后立即恢复原图并强制关键帧，二者不画光圈。开启静止动效时抑制周期软刷新（含等待静止期间），恢复运动立即退出并请求关键帧；主动延迟开启时暂停动效与自动刷新。保留 BMS 与原图方向比例。"), staticRows),
                SettingsSection(CWL("编码与主动延迟"), footer: CWL("编码策略默认关：开启后按分辨率宏块数与帧率匹配 SPS level 2.2/3.0，动效期间按 60 秒长 GOP 抑制大 IDR，恢复运动/恢复原图强制关键帧；不影响其它输出。主动延迟默认关，0.1–2.0 秒步进 0.1（默认 0.5 秒），会缓冲压缩帧并严格保序，导航/操作反馈相应滞后；暂停周期/大变化刷新与静止动效，适用于 CarPlay 与独立地图/骑行仪表。"), codingRows + delayRows)
            ]
        }
    }

    private static func niuLocationAuthorizationSummary(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return CWL("尚未请求")
        case .authorizedWhenInUse: return CWL("仅使用期间允许；开启保活时需允许“始终”")
        case .authorizedAlways: return CWL("已允许“始终”")
        case .denied: return CWL("已拒绝；请在系统设置允许“始终”")
        case .restricted: return CWL("受限")
        @unknown default: return CWL("未知")
        }
    }

    private func frameChoice(_ title: String, _ field: WritableKeyPath<NiuFrameOptions, Int>,
                             _ values: [Int], _ unit: String, ap: Bool = false) -> SettingsRow {
        .page(title, icon: ("slider.horizontal.3", .systemBlue), detail: {
            "\(NiuVideoSettings.load().advanced.frames.resolved(forDashboardAP: ap)[keyPath: field])\(unit)"
        }) { [unowned self] in
            self.page(title) { [unowned self] in
                let rows = values.map { value -> SettingsRow in
                    var row = SettingsRow.action("\(value)\(unit)", icon: ("slider.horizontal.3", .systemBlue)) { [unowned self] in
                        self.saveNiuAdvanced {
                            $0.frames.editProtection(forDashboardAP: ap) { $0[keyPath: field] = value }
                        }
                    }
                    row.checked = { NiuVideoSettings.load().advanced.frames.resolved(forDashboardAP: ap)[keyPath: field] == value }
                    return row
                }
                return [SettingsSection(footer: CWL("按车型保存，下次启动生效。"), rows)]
            }
        }
    }

    private func saveNiuAdvanced(_ change: (inout NiuAdvancedProjectionSettings) -> Void) {
        guard !running, !waitingForNetwork, !homePresetShortcutsLocked else { return }
        var settings = NiuVideoSettings.load()
        change(&settings.advanced)
        _ = commitNiuManualSettings(&settings)
        refreshNiuIdleStatus()
        reloadVisibleSettings()
    }

    fileprivate func niuStaticRefreshIntervalPage() -> SettingsPageController {
        page(CWL("静止刷新间隔")) { [unowned self] in
            let editable = !self.running && !self.waitingForNetwork && !self.homePresetShortcutsLocked
            let rows = NiuStaticRefreshInterval.allCases.map { interval in
                var row = SettingsRow.action(interval.title, icon: ("timer", .systemTeal)) { [unowned self] in
                    guard editable else { return }
                    self.saveNiuAdvanced { $0.staticRefreshInterval = interval }
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().advanced.staticRefreshInterval == interval }
                return row
            }
            return [SettingsSection(footer: CWL("关闭时不产生额外静止帧。开启后，画面变化超过 18% 时重新计时。达到所选间隔后开始重绘。呼吸/水波按 10 Hz 相位连续刷新，暗场/黑场仅单帧后恢复；开启期间抑制周期软刷新（含等待静止期间），主动延迟开启时暂停。" ), rows)]
        }
    }

    fileprivate func niuStaticRefreshEffectPage() -> SettingsPageController {
        page(CWL("刷新方式")) { [unowned self] in
            let editable = !self.running && !self.waitingForNetwork && !self.homePresetShortcutsLocked
            let rows = NiuStaticRefreshEffect.allCases.map { effect in
                var row = SettingsRow.action(effect.title, icon: ("sparkles", .systemIndigo)) { [unowned self] in
                    guard editable else { return }
                    self.saveNiuAdvanced { $0.staticRefreshEffect = effect }
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.subtitle = { effect.isTransientDark ? CWL("单帧后及时恢复原图并强制关键帧，避免卡黑，不画光圈") : CWL("按 10 Hz 相位刷新，仅改变亮度/水波光影，保留 BMS 与比例") }
                row.checked = { NiuVideoSettings.load().advanced.staticRefreshEffect == effect }
                return row
            }
            return [SettingsSection(footer: CWL("呼吸/水波按 10 Hz 时间相位刷新：亮度 5 秒周期 ±3%，水波沿 8 秒环形轨迹；只有开启独立白圈才在呼吸/水波上叠加相反轨迹的淡白色径向柔光（0.06→0，半径短边 0.55），不再绘制固定描边。暗场为 0.12 遮罩，黑场单帧后立即恢复原图并强制关键帧；暗场/黑场不画光圈。"), rows)]
        }
    }

    fileprivate func niuActiveDelayPage() -> SettingsPageController {
        page(CWL("延迟时间")) { [unowned self] in
            let editable = !self.running && !self.waitingForNetwork && !self.homePresetShortcutsLocked
            let rows = (NiuActiveDelayPolicy.minimumTenths...NiuActiveDelayPolicy.maximumTenths).map { tenths in
                let title = NiuActiveDelayPolicy.title(tenths: tenths) + (tenths == NiuActiveDelayPolicy.defaultTenths ? CWL("（默认）") : "")
                var row = SettingsRow.action(title, icon: ("clock", .systemBlue)) { [unowned self] in
                    guard editable else { return }
                    self.saveNiuAdvanced { $0.activeDelayTenths = tenths }
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().advanced.activeDelayTenths == tenths }
                return row
            }
            return [SettingsSection(footer: CWL("范围 0.1–2.0 秒，步进 0.1。主动延迟默认关闭，适用于各小牛 Wi-Fi 连接方式。延迟真实投屏帧，导航/操作反馈相应滞后。仅影响小牛 Wi-Fi 投屏发送，不改其它输出。"), rows)]
        }
    }

    @objc private func globalLocationKeepAliveChanged() {
        let enabled = globalLocationKeepAliveSwitch.isOn
        NiuGlobalBackgroundLocationPolicy.setEnabled(enabled)
        if enabled {
            switch niuLocationKeepAlive.authorizationStatus {
            case .authorizedAlways:
                syncNiuLocationKeepAlive()
            case .notDetermined, .authorizedWhenInUse:
                niuLocationKeepAlive.requestAuthorization()
            case .denied, .restricted:
                handleNiuLocationDenied(CWL("系统定位权限已被拒绝或受限，请在系统设置允许“始终”定位，或保持此选项关闭。"))
            @unknown default:
                handleNiuLocationDenied(CWL("当前系统不允许后台定位保活。"))
            }
        } else {
            niuLocationKeepAlive.cancelAuthorizationEscalation()
        }
        syncNiuLocationKeepAlive()
        reloadVisibleSettings()
    }

    private func handleNiuLocationDenied(_ message: String) {
        guard NiuGlobalBackgroundLocationPolicy.isEnabled() else { return }
        NiuGlobalBackgroundLocationPolicy.setEnabled(false)
        globalLocationKeepAliveSwitch.isOn = false
        niuLocationKeepAlive.stop()
        alert(CWL("后台定位保活未开启"), message)
        reloadVisibleSettings()
    }

    /// 仅在会话运行且已获“始终”定位权限时启动；停止/关闭/失权立即释放。
    private func syncNiuLocationKeepAlive() {
        let enabled = NiuGlobalBackgroundLocationPolicy.isEnabled()
        if running, enabled, !awaitingNetworkPermission, viewIfLoaded?.window != nil,
           !(presentedViewController is UIAlertController), UIApplication.shared.applicationState == .active {
            niuLocationKeepAlive.requestIfNeeded()
        }
        let desired = NiuGlobalBackgroundLocationPolicy.shouldKeepAlive(
            globalEnabled: enabled,
            running: running,
            hasAlwaysAuthorization: niuLocationKeepAlive.hasAlwaysAuthorization)
        if desired {
            if !niuLocationKeepAlive.active { niuLocationKeepAlive.start() }
        } else {
            niuLocationKeepAlive.stop()
        }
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
        _ = commitNiuManualSettings(&settings)
        refreshNiuIdleStatus()
    }

    fileprivate func niuAspectPercentPage(horizontal: Bool, bluetooth: Bool = false) -> SettingsPageController {
        let title = horizontal ? CWL("水平比例") : CWL("垂直比例")
        return page(title) { [unowned self] in
            let rows = NiuAspectCompensation.percentages.map { value in
                var row = SettingsRow.action("\(value)%") { [unowned self] in
                    guard !self.running else { return }
                    if bluetooth {
                        let key = NiuPhotoField.prefix + (horizontal ? "aspectX" : "aspectY")
                        UserDefaults.standard.set(value, forKey: key)
                    } else {
                        self.saveNiuAspect { compensation in
                            if horizontal {
                                compensation.horizontalPercent = value
                            } else {
                                compensation.verticalPercent = value
                            }
                        }
                    }
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = {
                    if bluetooth { return NiuPhotoField.aspectPercent(horizontal: horizontal) == value }
                    let compensation = NiuVideoSettings.load().aspectCompensation
                    return (horizontal ? compensation.horizontalPercent : compensation.verticalPercent) == value
                }
                return row
            }
            return [SettingsSection(footer: bluetooth ? CWL("在自动校正结果上微调，100% 表示不额外调整。") : CWL("可选 50%–150%，5% 步进。关闭或两轴相等时画面不变，下次启动 CarPlay 生效。"), rows)]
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
                row.checked = { NiuVideoSettings.load().adapted(for: NiuWifiLinkSettings.load().mode).heartbeatInterval == interval }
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
                row.checked = { NiuVideoSettings.load().adapted(for: NiuWifiLinkSettings.load().mode).heartbeatTimeout == timeout }
                return row
            }
            return [SettingsSection(footer: CWL("默认关闭。开启后从连接建立或最近一次有效心跳/启动 ACK 起计时；即使没有视频帧，超时也会走现有连接失败路径重连。只有有效心跳或成功 06/07 会刷新计时，未知回包不会。修改后下次启动 CarPlay 生效。"), rows)]
        }
    }

    /// 试配车型可编辑尺寸，摘要必须显示实际尺寸而不是固定的建议值。
    /// 显式车型身份优先，NX 即使改成自定义尺寸也保留车型名。
    private static func niuPresetSummary(_ settings: NiuVideoSettings) -> String {
        if let activeCustom = NiuCustomPresetStore.activeRecord() {
            return "\(activeCustom.payload.name) · \(settings.resolution.title)"
        }
        if NiuPresetStore.needsFirstSelection() { return CWL("未选择") }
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
        _ = commitNiuManualSettings(&settings)
        refreshNiuIdleStatus()
        reloadVisibleSettings()
    }

    /// Third level: NIU instrument/sending resolution, including custom sizes.
    fileprivate func niuResolutionPage() -> SettingsPageController {
        page(CWL("仪表与分辨率")) { [unowned self] in
            var fxVideo = SettingsRow.action(CWL("NiuFxPro 原版视频参数")) { [unowned self] in
                guard !self.running, !self.waitingForNetwork else { return }
                NiuVideoSettings.load().niuFxProVideo().save()
                self.refreshNiuIdleStatus()
            }
            fxVideo.subtitle = { CWL("800×336 · 15 FPS · 1 Mbps · 2 秒关键帧 · H.264 2.2 · 时间戳＋倒计数") }
            fxVideo.checked = {
                let current = NiuVideoSettings.load()
                return current == current.niuFxProVideo()
            }
            func presetRow(_ preset: NiuPreset) -> SettingsRow {
                let title = preset == .nxtHyper260 ? CWL("800×260 · 宽屏仪表") : preset.title
                var row = SettingsRow.action(title) { [unowned self] in
                    self.applyNiuPreset(preset)
                }
                row.subtitle = { preset.detail }
                row.checked = {
                    let current = NiuVideoSettings.load()
                    if current == current.niuFxProVideo() { return false }
                    return NiuPreset.standardSizeRow(for: current.resolution) == preset
                }
                return row
            }
            var custom = SettingsRow.action(CWL("自定义宽度 × 高度…")) { [unowned self] in
                self.presentNiuCustomResolution()
            }
            custom.subtitle = { CWL("当前 {1}；未知屏幕可自行填写", [NiuVideoSettings.load().resolution.title]) }
            custom.checked = {
                let current = NiuVideoSettings.load()
                if current == current.niuFxProVideo() { return false }
                return NiuPreset.standardSizeRow(for: current.resolution) == nil
            }
            let sections = [
                SettingsSection(CWL("视频参数"), [fxVideo]),
                SettingsSection(CWL("标准预设"), footer: CWL("选择标准尺寸会自动保存，默认使用 60 FPS、6 Mbps 和倒计数分片，已选动态帧率时保留动态。NX Pro 2025 和 FX Pro 2025 同样适用。U3 Pro、NXT Ultra 和 FXT Ultra 保留原发送参数。更改尺寸不会切换车型或连接方式。"), NiuPreset.standardSizeRows.map(presetRow)),
                SettingsSection(footer: CWL("自定义尺寸需为偶数，范围 240–1920（480×192 例外），面积不超过 1920×1080。CarPlay 每边至少 320 像素，小屏会自动放大源画布再缩到仪表尺寸。自定义尺寸不会改动四个官方尺寸或车型预设。"), [custom])
            ]
            return sections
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
                    _ = self.commitNiuManualSettings(&settings)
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
        let values = NiuCustomPresetFileCodec.fragmentDelays
        return page(CWL("逐片发送间隔")) { [unowned self] in
            let current = NiuVideoSettings.load().fragmentDelayMs
            let rows = values.map { value in
                var row = SettingsRow.action(value == 0 ? CWL("0 ms（最快）") : "\(value) ms") { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.fragmentDelayMs = value
                    _ = self.commitNiuManualSettings(&settings)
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
                    _ = self.commitNiuManualSettings(&settings)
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
                    _ = self.commitNiuManualSettings(&settings)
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
                    _ = self.commitNiuManualSettings(&settings)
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
                    _ = self.commitNiuManualSettings(&settings)
                    self.refreshNiuIdleStatus()
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().keyframeInterval == interval }
                return row
            }
            return [SettingsSection(footer: CWL("关键帧（IDR）和静止画面补帧都按此间隔发送，可选 1/2/3/5 秒，默认仍为 1 秒（兼容车型默认 2 秒不变）。1 秒更抗丢帧，3/5 秒更省码率；与帧率、码率、校验、SPS 声明互不影响。修改后下次启动 CarPlay 生效。"), rows)]
        }
    }

    fileprivate func niuSPSLevelPage() -> SettingsPageController {
        page(CWL("H.264 等级（SPS 声明）")) { [unowned self] in
            let rows = NiuSPSLevel.allCases.map { level in
                var row = SettingsRow.action(level.title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.spsLevel = level
                    _ = self.commitNiuManualSettings(&settings)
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
            if NiuDashboardAP.selected() {
                return [SettingsSection(footer: CWL("兼容 Wi-Fi 固定使用时间戳＋倒计数和 CRC16。"), [
                    .info(CWL("分片格式"), NiuFragmentFormat.timestampCountdown.title)
                ])]
            }
            if NiuWifiLinkSettings.load().mode == .instrumentWiFi {
                return [SettingsSection(footer: CWL("仪表 Wi-Fi 使用倒计数，可在分片校验中选择 CRC16 或 00 00。"), [
                    .info(CWL("分片格式"), NiuFragmentFormat.countdown.title)
                ])]
            }
            let rows = NiuFragmentFormat.allCases.map { format in
                var row = SettingsRow.action(format.title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.format = format
                    _ = self.commitNiuManualSettings(&settings)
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
            let mode = NiuWifiLinkSettings.load().mode
            let format = NiuVideoSettings.load().adapted(for: mode).format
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
                let title = mode == .instrumentWiFi
                    ? (checksum == .zero ? CWL("00 00（默认）") : "CRC16") : checksum.title
                var row = SettingsRow.action(title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.updateInterop(for: mode) { $0.checksum = checksum }
                    _ = self.commitNiuManualSettings(&settings)
                    self.refreshNiuIdleStatus()
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }
                row.checked = { NiuVideoSettings.load().adapted(for: mode).checksum == checksum }
                return row
            }
            let footer = mode == .instrumentWiFi
                ? CWL("仪表 Wi-Fi 默认使用 00 00 零校验，可选择 CRC16。下次投屏生效。")
                : CWL("倒计数分片可选 CRC16 或 00 00。时间戳＋字节偏移无校验，时间戳＋倒计数固定 CRC16。")
            return [SettingsSection(footer: footer, rows)]
        }
    }

    fileprivate func niuSourceFrameRatePage() -> SettingsPageController {
        page(CWL("CarPlay 源帧率")) { [unowned self] in
            let rows = NiuSourceFrameRate.allCases.map { rate in
                var row = SettingsRow.action(rate.title) { [unowned self] in
                    guard !self.running else { return }
                    var settings = NiuVideoSettings.load()
                    settings.sourceFrameRate = rate
                    _ = self.commitNiuManualSettings(&settings)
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
        if defaults.object(forKey: handlebarPreference("mapping")) == nil,
           let legacy = defaults.object(forKey: handlebarPreference("singleTapActions")) as? Bool {
            return legacy ? .custom : .navigation
        }
        return .custom
    }

    private func customHandlebarActions(rotary: Bool = false) -> HandlebarBluetoothControl.Actions {
        let defaults = UserDefaults.standard
        var actions: HandlebarBluetoothControl.Actions = hasLegacySingleTapMapping ? .confirmBack : .navigation
        for gesture in HandlebarBluetoothControl.Gesture.allCases {
            let wheelValue = rotary ? defaults.string(forKey: handlebarPreference("wheelAction." + gesture.rawValue)) : nil
            if let raw = wheelValue ?? defaults.string(forKey: handlebarPreference("action." + gesture.rawValue)) {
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

    private var wheelDoubleAction: CarPlayControl? {
        guard outputMode == .niu, NiuWheelSettings.load().enabled,
              let raw = UserDefaults.standard.string(forKey: handlebarPreference("wheelDoubleAction")) else { return nil }
        return CarPlayControl(rawValue: raw)
    }

    private func stopWheelMediaCommand() {
        guard let target = wheelMediaTarget else { return }
        wheelMediaTarget = nil
        target.command.removeTarget(target.token)
        target.command.isEnabled = target.enabled
        wheelMediaGate = NiuWheelMediaGate()
    }

    // One media command represents a complete gesture. Never infer it from rotation timing.
    // Do not start audio or claim Now Playing from another player to capture buttons.
    private func refreshWheelMediaCommand() {
        stopWheelMediaCommand()
        guard running, displayedVideo, !waitingForNetwork, modeControl.selectedSegmentIndex == 1,
              !independentCoordinator.isCastingIndependent, wheelDoubleAction != nil,
              let startup = localStartupID else { return }
        let previous = UserDefaults.standard.bool(forKey: handlebarPreference("wheelDoublePrevious"))
        let center = MPRemoteCommandCenter.shared()
        let command = previous ? center.previousTrackCommand : center.nextTrackCommand
        let id = UUID()
        let enabled = command.isEnabled
        let token = command.addTarget { [weak self] event in
            let time = event.timestamp
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wheelMediaTarget?.id == id, self.localStartupID == startup,
                      self.running, self.displayedVideo, !self.waitingForNetwork,
                      self.modeControl.selectedSegmentIndex == 1, !self.independentCoordinator.isCastingIndependent,
                      let action = self.wheelDoubleAction, self.wheelMediaGate.accept(time) else { return }
                self.log("魔术轮双击（媒体键）→ " + action.title)
                self.receiver.press(action)
            }
            return .success
        }
        wheelMediaTarget = (command, token, enabled, id)
        command.isEnabled = true
    }

    private func refreshHandlebarBluetooth() {
        refreshWheelMediaCommand()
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
        page(CWL("车把按键")) { [unowned self] in
            if outputMode == .zeehoAE6 {
                return [SettingsSection(footer: CWL("当前档位使用极核仪表按键。上下键移动焦点，确认键选择，长按确认唤出 Siri。"), [])]
            }
            let volume = savedSwitch(handlebarPreference("volume"), defaultValue: false) { [weak self] _ in
                self?.refreshHandlebarBluetooth()
                self?.reloadVisibleSettings()
            }
            let wheel = savedSwitch(NiuWheelSettings.enabledKey(output: outputMode.rawValue), defaultValue: NiuWheelSettings().enabled) { [weak self] _ in
                self?.refreshWheelMediaCommand()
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
            var wheelDoubleRows: [SettingsRow] = []
            let wheelEnabled = outputMode == .niu && wheel.isOn
            if outputMode == .niu {
                let available: [CarPlayControl?] = [nil] + CarPlayControl.allCases.map(Optional.some)
                let actionKey = handlebarPreference("wheelDoubleAction")
                let signalKey = handlebarPreference("wheelDoublePrevious")
                let saved = UserDefaults.standard.string(forKey: actionKey).flatMap { CarPlayControl(rawValue: $0) }
                let action = ChoiceMenu(items: available.map { $0?.title ?? CWL("不映射") }, wrapsTitle: true)
                action.selectedSegmentIndex = available.firstIndex(of: saved) ?? 0
                action.isEnabled = wheel.isOn
                action.addAction(UIAction { [weak self, weak action] _ in
                    guard let action, available.indices.contains(action.selectedSegmentIndex) else { return }
                    UserDefaults.standard.set(available[action.selectedSegmentIndex]?.rawValue ?? "", forKey: actionKey)
                    self?.refreshWheelMediaCommand()
                    self?.reloadVisibleSettings()
                }, for: .valueChanged)
                wheelRows = [
                    .control(CWL("小牛魔术轮"), icon: ("dial.high", .systemPurple), wheel),
                    .control(CWL("旋钮方向反转"), icon: ("arrow.left.arrow.right", .systemPurple), wheelInvert)
                ]
                if wheelEnabled {
                    wheelDoubleRows.append(.control(CWL("旋钮双击"), icon: ("hand.tap", .systemPurple), action))
                }
                if wheelEnabled && saved != nil {
                    let signal = ChoiceMenu(items: [CWL("下一曲"), CWL("上一曲")], wrapsTitle: true)
                    signal.selectedSegmentIndex = UserDefaults.standard.bool(forKey: signalKey) ? 1 : 0
                    signal.isEnabled = wheel.isOn
                    signal.addAction(UIAction { [weak self, weak signal] _ in
                        guard let signal else { return }
                        UserDefaults.standard.set(signal.selectedSegmentIndex == 1, forKey: signalKey)
                        self?.refreshWheelMediaCommand()
                    }, for: .valueChanged)
                    wheelDoubleRows.append(.control(CWL("双击触发键"), icon: ("music.note", .systemPurple), signal))
                }
                if handlebarMapping != .custom { wheelRows += wheelDoubleRows }
            }
            wheelRows += [
                .control(CWL("音量键控制"), icon: ("speaker.wave.2", .systemBlue), volume),
                .control(CWL("按键映射"), icon: ("checkmark.circle", .systemBlue), mapping),
                .control(CWL("音量自动拨回"), icon: ("arrow.uturn.backward.circle", .systemBlue), restore)
            ]
            if wheelEnabled {
                let mapZoom = savedSwitch(NiuWheelSettings.mapZoomKey(output: outputMode.rawValue),
                                          defaultValue: NiuWheelSettings().mapZoomEnabled) { _ in }
                wheelRows.append(.control(CWL("独立地图缩放控制"), icon: ("map", .systemPurple), mapZoom))
            }
            var sections = [SettingsSection(headUnitOutput.selectedTitle, footer: outputMode == .niu
                ? (wheelEnabled
                    ? CWL("关闭独立地图缩放控制后，仍可用屏幕按钮缩放地图。旋钮双击默认不映射，仅在 CarPlay 运行且系统将媒体键交给本应用时生效。耳机、锁屏等相同媒体键也会触发所选动作。")
                    : CWL("开启小牛魔术轮后，可设置旋转、双击和独立地图缩放。"))
                : CWL("设置按档位保存。经典模式单击上下移动，双击确认或返回。Siri＋主页模式下，单击音量＋唤出 Siri，单击音量－回主页。"), wheelRows)]
            if handlebarMapping == .custom && (wheelEnabled || volume.isOn) {
                let available: [CarPlayControl?] = [nil] + CarPlayControl.allCases.map(Optional.some)
                let volumeActions = customHandlebarActions()
                let rotaryActions = customHandlebarActions(rotary: true)
                let niuOutput = outputMode == .niu
                func actionRow(_ gesture: HandlebarBluetoothControl.Gesture, rotary: Bool) -> SettingsRow {
                    let menu = ChoiceMenu(items: available.map { $0?.title ?? CWL("不映射") }, wrapsTitle: true)
                    let actions = rotary ? rotaryActions : volumeActions
                    menu.selectedSegmentIndex = available.firstIndex(of: actions.values[gesture]) ?? 0
                    let wheelKey = self.handlebarPreference("wheelAction." + gesture.rawValue)
                    let key = rotary ? wheelKey : self.handlebarPreference("action." + gesture.rawValue)
                    let previous = volumeActions.values[gesture]?.rawValue ?? ""
                    menu.addAction(UIAction { [weak self, weak menu] _ in
                        guard let menu, available.indices.contains(menu.selectedSegmentIndex) else { return }
                        let defaults = UserDefaults.standard
                        // Freeze the shared legacy action before the first volume-only change.
                        if niuOutput && !rotary && (gesture == .up || gesture == .down),
                           defaults.object(forKey: wheelKey) == nil {
                            defaults.set(previous, forKey: wheelKey)
                        }
                        defaults.set(available[menu.selectedSegmentIndex]?.rawValue ?? "", forKey: key)
                        if !rotary { self?.refreshHandlebarBluetooth() }
                    }, for: .valueChanged)
                    if rotary {
                        let clockwise = (gesture == .up) != wheelInvert.isOn
                        let symbol = clockwise ? "arrow.clockwise" : "arrow.counterclockwise"
                        return .control(CWL(NiuWheelSettings.rotationTitle(clockwise: clockwise)),
                                        icon: (symbol, .systemPurple), menu)
                    }
                    let symbol: String
                    switch gesture {
                    case .up: symbol = "speaker.wave.3"
                    case .down: symbol = "speaker.wave.1"
                    case .doubleUp: symbol = "plus.circle"
                    case .doubleDown: symbol = "minus.circle"
                    }
                    return .control(gesture.title, icon: (symbol, .systemBlue), menu)
                }
                if wheelEnabled {
                    let rotationRows = [actionRow(.up, rotary: true), actionRow(.down, rotary: true)]
                    sections.append(SettingsSection(CWL("自定义旋钮"),
                        footer: CWL("旋钮方向反转只交换旋转动作，不影响双击。"), rotationRows + wheelDoubleRows))
                }
                if volume.isOn {
                    let volumeRows = HandlebarBluetoothControl.Gesture.allCases.map { actionRow($0, rotary: false) }
                    sections.append(SettingsSection(CWL("自定义音量键"),
                        footer: CWL("双击设为不映射时，对应的单击立即执行。"), volumeRows))
                }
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

    private func latestSharedWiFiProfiles() -> [WiFiPreset] {
        NiuPhoneHotspotStore.migrateAllToShared()
        return WiFiPresetStore.presets()
    }

    private func sharedWiFiMaskedText(_ preset: WiFiPreset) -> String {
        if preset.isOpen { return CWL("开放网络") }
        let password = (try? WiFiCredentials.password(for: preset.ssid)) ?? nil
        if password == nil || password?.isEmpty == true { return CWL("密码未载入") }
        return WiFiCredentials.isTemporary(for: preset.ssid)
            ? CWL("•••••••• · 密码仅本次有效")
            : CWL("•••••••• · WPA2")
    }

    private func selectedSharedWiFiSSID(for mode: NiuWifiLinkMode?) -> String? {
        guard let mode else { return WiFiPresetStore.selected()?.ssid }
        return mode == .phoneHotspot ? currentNiuPhoneHotspotProfile()?.name : niuScopedJoinName(for: mode)
    }

    private func sharedWiFiRows(mode: NiuWifiLinkMode?, editable: Bool) -> [SettingsRow] {
        let selected = selectedSharedWiFiSSID(for: mode)
        return latestSharedWiFiProfiles().map { preset in
            let icon = preset.createdAsHotspot == true ? "niu.phone-hotspot" : "wifi"
            var row = SettingsRow.action(preset.ssid, icon: (icon, .systemBlue), detail: { [weak self] in
                self?.sharedWiFiMaskedText(preset)
            }) { [weak self] in
                guard let self, editable, !self.homePresetShortcutsLocked,
                      let current = WiFiPresetStore.preset(matchingSSID: preset.ssid) else { return }
                let password = (try? WiFiCredentials.password(for: current.ssid)) ?? ""
                guard self.useSharedWiFi(current, password: password, mode: mode) else { return }
                if self.activeWiFiForm != nil {
                    self.settingsNavigation?.popViewController(animated: true)
                }
            }
            row.checked = { selected?.utf8.elementsEqual(preset.ssid.utf8) == true }
            if editable {
                row.editOnHold = { [weak self] in
                    guard let self, !self.homePresetShortcutsLocked,
                          let current = WiFiPresetStore.preset(matchingSSID: preset.ssid) else { return }
                    self.settingsNavigation?.pushViewController(
                        self.niuSavedWiFiEditPage(preset: current, contextMode: mode), animated: true)
                }
                row.onDelete = { [weak self] in self?.deleteSharedWiFi(preset) }
            }
            return row
        }
    }

    private func confirmDeleteSharedWiFi(_ preset: WiFiPreset, fromEditor: Bool = false) {
        guard !homePresetShortcutsLocked else { return }
        let alert = UIAlertController(
            title: CWL("删除已保存网络？"),
            message: CWL("确认删除「\(preset.ssid)」？仅删除该共用记录及对应模式绑定，不影响其他网络。"),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: CWL("删除"), style: .destructive) { [weak self] _ in
            guard let self, !self.homePresetShortcutsLocked else { return }
            self.deleteSharedWiFi(preset)
            if fromEditor { self.settingsNavigation?.popViewController(animated: true) }
        })
        (settingsNavigation?.topViewController ?? self).present(alert, animated: true)
    }

    private func deleteSharedWiFi(_ preset: WiFiPreset) {
        guard !homePresetShortcutsLocked else { return }
        try? WiFiCredentials.forget(preset.ssid)
        NiuPhoneHotspotStore.deleteNamed(preset.ssid)
        NiuWLANHistory.forget(ssid: preset.ssid)
        WiFiPresetStore.remove(preset.ssid)
        if activeWiFiForm == nil && self.ssidField.text == preset.ssid {
            self.ssidField.text = ""; self.passwordField.text = ""
            self.passwordLoadedForSSID = nil; self.openNetworkSwitch.isOn = false
        }
        refreshWiFiPresetMenu()
        refreshNetworkSummary()
        reloadVisibleSettings()
        log("已删除共用网络及对应模式绑定；未影响其他网络。")
    }

    private func useSharedWiFi(_ preset: WiFiPreset, password: String, mode: NiuWifiLinkMode?) -> Bool {
        guard !homePresetShortcutsLocked else { return false }
        guard preset.isOpen || !password.isEmpty else {
            alert(CWL("密码未载入"), CWL("请长按该网络编辑并重新保存密码。"))
            return false
        }
        if let mode {
            switch mode {
            case .phoneHotspot:
                guard !preset.isOpen, (8...63).contains(password.utf8.count) else {
                    alert(CWL("无法用于外部 Wi-Fi"), CWL("外部 Wi-Fi 配网需要 WPA2 密码；开放网络或缺少有效密码的记录不能使用，请先编辑该记录。"))
                    return false
                }
                let profile = NiuPhoneHotspotProfile(name: preset.ssid, password: password)
                guard profile.valid else {
                    alert(CWL("无法用于外部 Wi-Fi"), CWL("热点名称需 1–32 字节，WPA2 密码需 8–63 个可打印 ASCII 字符。"))
                    return false
                }
                let result = NiuPhoneHotspotStore.save(scope: niuPhoneHotspotScope, profile: profile)
                guard result == .saved || result == .memoryOnly else {
                    alert(CWL("保存失败"), CWL("无法保存外部 Wi-Fi 配置，未更改当前选择。"))
                    return false
                }
                NiuPhoneHotspotStore.syncNamed(preset.ssid, to: profile, isOpen: false)
                log(result == .memoryOnly
                    ? CWL("已选用保存的外部 Wi-Fi；密码仅本次有效（当前签名无钥匙串权限），未发送配网信息。")
                    : CWL("已选用保存的外部 Wi-Fi；仅保存选择，未发送配网信息。"))
            case .instrumentWiFi, .joinedNetwork, .wifiDirectP2P:
                bindExplicitWiFi(preset, mode: .instrumentWiFi)
                log(CWL("已选用保存的网络，未发送配网信息。"))
            }
            clearNiuTransientAddress(cancelAutoJoin: true)
        } else {
            WiFiPresetStore.select(preset.ssid)
        }
        refreshWiFiPresetMenu()
        refreshNetworkSummary()
        reloadVisibleSettings()
        return true
    }

    private func niuSavedWiFiEditPage(preset: WiFiPreset, contextMode: NiuWifiLinkMode?) -> SettingsPageController {
        let editable = !homePresetShortcutsLocked
        let draft = NiuSavedWiFiEditDraft(preset: preset)
        draft.ssidField.isEnabled = editable
        draft.passwordField.isEnabled = editable
        draft.channelField.isEnabled = editable
        draft.openSwitch.isEnabled = editable
        let controller = page(CWL("编辑 Wi-Fi")) { [unowned self] in
            guard editable else {
                return [SettingsSection(footer: self.editingLockedFooter ?? CWL("运行或等待期间不可编辑。"), [
                    .info(CWL("SSID"), preset.ssid, icon: ("lock.fill", .systemGray)),
                    .info(CWL("安全类型"), self.sharedWiFiMaskedText(preset), icon: ("lock.shield", .systemGray))
                ])]
            }
            var rows: [SettingsRow] = [
                .field(CWL("Wi-Fi 名称"), draft.ssidField),
                .field(CWL("密码"), draft.passwordField, placeholder: CWL("开放网络留空")),
                .control(CWL("开放网络（无密码）"), draft.openSwitch),
                .field(CWL("兼容信道"), draft.channelField, placeholder: "36"),
                .action(CWL("保存修改"), icon: ("checkmark.circle.fill", .systemGreen)) { [unowned self] in
                    self.saveEditedSharedWiFi(original: preset, draft: draft)
                }
            ]
            do {
                rows.append(.action(CWL("使用到当前模式"), icon: ("checkmark.seal.fill", .systemBlue)) { [unowned self] in
                    let current = WiFiPresetStore.presets().first { $0.ssid == draft.originalSSID }
                    guard let current else {
                        self.alert(CWL("无法使用"), CWL("该已保存网络已被删除，请返回清单重新选择。")); return
                    }
                    let password = (try? WiFiCredentials.password(for: current.ssid)) ?? ""
                    guard self.useSharedWiFi(current, password: password, mode: contextMode) else { return }
                    self.settingsNavigation?.popViewController(animated: true)
                })
            }
            rows.append(.action(CWL("取消编辑"), icon: ("xmark.circle", .systemGray)) { [unowned self] in
                draft.passwordField.text = ""
                self.settingsNavigation?.popViewController(animated: true)
            })
            rows.append(.action(CWL("删除"), icon: ("trash", .systemRed)) { [unowned self] in
                self.confirmDeleteSharedWiFi(preset, fromEditor: true)
            })
            return [SettingsSection(footer: CWL("编辑页使用独立草稿；未点保存离开不会改写已保存记录或上方新建表单。保存修改仅更新此共用记录，其它模式读取最新密码。"),
                                    rows)]
        }
        controller.onLeave = { [weak draft] in draft?.passwordField.text = "" }
        return controller
    }

    private func saveEditedSharedWiFi(original: WiFiPreset, draft: NiuSavedWiFiEditDraft) {
        guard !homePresetShortcutsLocked else { return }
        let ssid = (draft.ssidField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let channelText = draft.channelField.text ?? ""
        let channel = channelText.isEmpty ? UInt8(36) : UInt8(channelText)
        let isOpen = draft.openSwitch.isOn
        let password = isOpen ? "" : (draft.passwordField.text ?? "")
        guard !ssid.isEmpty, ssid != niuExampleSSID, ssid.utf8.count <= 32,
              let channel, (1...196).contains(channel) else {
            alert(CWL("无法保存"), CWL("请输入有效的 Wi-Fi 名称和 1–196 的兼容信道。"))
            return
        }
        guard isOpen || (8...63).contains(password.utf8.count) else {
            alert(CWL("无法保存"), CWL("Wi-Fi 密码需要 8–63 字节。"))
            return
        }
        if ssid != original.ssid && WiFiPresetStore.contains(ssid) {
            alert(CWL("同名网络已存在"), CWL("已保存清单中已有「\(ssid)」，未覆盖原密码；请更换名称或编辑原记录。"))
            return
        }
        do {
            try WiFiCredentials.save(password, for: ssid)
            if ssid != original.ssid {
                guard WiFiPresetStore.rename(original.ssid, to: ssid, channel: channel, isOpen: isOpen) else {
                    alert(CWL("无法保存"), CWL("同名网络已存在或原记录已删除，未覆盖密码。"))
                    return
                }
                NiuWLANHistory.rename(original.ssid, to: ssid, isOpen: isOpen)
                try? WiFiCredentials.forget(original.ssid)
            } else {
                WiFiPresetStore.upsert(ssid: ssid, channel: channel, isOpen: isOpen, selectAfterSave: false)
            }
            let profile = isOpen || password.isEmpty ? nil : NiuPhoneHotspotProfile(name: ssid, password: password)
            NiuPhoneHotspotStore.syncNamed(original.ssid, to: profile, isOpen: isOpen)
            if original.ssid != ssid { NiuPhoneHotspotStore.syncNamed(ssid, to: profile, isOpen: isOpen) }
            NiuWLANHistory.invalidateConfirmed(ssid: ssid)
            refreshWiFiPresetMenu()
            refreshNetworkSummary()
            reloadVisibleSettings()
            log("已保存共用网络修改；其它引用模式读取最新密码，未发送配网信息。")
            if WiFiCredentials.isTemporary(for: ssid) { alert(CWL("密码仅本次有效"), WiFiCredentials.temporaryNotice) }
            draft.passwordField.text = ""
            settingsNavigation?.popViewController(animated: true)
        } catch {
            alert(CWL("无法保存"), CWL("保存失败：\(error.localizedDescription)。原记录未改写。"))
        }
    }

    private func createNewSharedWiFi(name: String, password: String, isOpen: Bool, channel: UInt8, requireWPA2: Bool) -> Bool {
        let ssid = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ssid != niuExampleSSID else {
            alert(CWL("无法新建"), CWL("请将 XXXXXX 换成仪表实际后缀，或清空后输入完整名称。"))
            return false
        }
        guard !ssid.isEmpty, ssid.utf8.count <= 32 else {
            alert(CWL("无法新建"), CWL("请输入 1–32 字节的 Wi-Fi 名称。"))
            return false
        }
        if requireWPA2 && isOpen {
            alert(CWL("无法新建"), CWL("外部 Wi-Fi 配网需要 WPA2 密码，开放网络不能用于仪表配网。"))
            return false
        }
        guard isOpen || (8...63).contains(password.utf8.count) else {
            alert(CWL("无法新建"), CWL("受保护网络密码需要 8–63 个可打印 ASCII 字符。"))
            return false
        }
        if WiFiPresetStore.contains(ssid) {
            alert(CWL("同名网络已存在"), CWL("已保存清单中已有「\(ssid)」，未覆盖原密码；请在下方已保存记录中编辑。"))
            return false
        }
        do {
            try WiFiCredentials.save(password, for: ssid)
            WiFiPresetStore.upsert(ssid: ssid, channel: channel, isOpen: isOpen, selectAfterSave: false,
                                   createdAsHotspot: requireWPA2)
            NiuWLANHistory.invalidateConfirmed(ssid: ssid)
            refreshWiFiPresetMenu()
            refreshNetworkSummary()
            log("已新建共用网络；未自动绑定或发送配网信息。")
            if WiFiCredentials.isTemporary(for: ssid) { alert(CWL("密码仅本次有效"), WiFiCredentials.temporaryNotice) }
            return true
        } catch {
            alert(CWL("无法新建"), CWL("保存失败：\(error.localizedDescription)"))
            return false
        }
    }

    private func wifiForm(adding: Bool, initialSSID: String? = nil, mode: NiuWifiLinkMode? = nil) -> SettingsPageController {
        let editable = !homePresetShortcutsLocked
        let form = UUID()
        let selectedAtEntry = WiFiPresetStore.selected()?.ssid
        let previous = (ssidField.text, passwordField.text, channelField.text, openNetworkSwitch.isOn, passwordLoadedForSSID, passwordStatus.text)
        let contextMode: NiuWifiLinkMode? = mode ?? (outputMode == .niu ? selectedNiuLinkMode : nil)
        ssidField.text = NiuNetworkProfile.newSSID(mode: contextMode, initial: initialSSID)
        passwordField.text = ""
        channelField.text = "36"
        openNetworkSwitch.isOn = false
        passwordLoadedForSSID = nil
        passwordStatus.text = nil
        ssidField.placeholder = CWL("Wi-Fi 名称")
        ssidField.clearButtonMode = .whileEditing
        activeWiFiForm = form
        let title = CWL("Wi-Fi 管理")
        let hotspot = contextMode == .phoneHotspot
        let controller = page(title) { [unowned self] in
            var current: [SettingsRow] = []
            if editable {
                #if !targetEnvironment(macCatalyst)
                current.append(.action(CWL("扫描 Wi-Fi 二维码"), icon: ("qrcode.viewfinder", .systemBlue)) { [weak self] in
                    self?.scanNiuNetwork(contextMode)
                })
                #endif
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
            if !hotspot && modeControl.selectedSegmentIndex == 0 {
                fields.append(.field(CWL("本机 IP 地址"), ipField))
            }
            fields += [
                .field(CWL("Wi-Fi 名称"), ssidField),
                .field(CWL("密码"), passwordField, placeholder: hotspot ? CWL("外部 Wi-Fi 密码") : CWL("开放网络留空"))
            ]
            if !hotspot { fields += [
                .control(CWL("开放网络（无密码）"), openNetworkSwitch),
                .field(CWL("兼容信道"), channelField, placeholder: "36")
            ] }
            if editable {
                fields.append(.action(CWL("新建"), icon: ("plus.circle.fill", .systemGreen)) { [unowned self] in
                    guard !self.homePresetShortcutsLocked else { return }
                    let ssid = (self.ssidField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let channelText = self.channelField.text ?? ""
                    let channel = channelText.isEmpty ? UInt8(36) : UInt8(channelText)
                    guard let channel, (1...196).contains(channel) else {
                        self.alert(CWL("无法新建"), CWL("请输入 1–196 的兼容信道。")); return
                    }
                    let password = self.openNetworkSwitch.isOn ? "" : (self.passwordField.text ?? "")
                    if self.createNewSharedWiFi(name: ssid, password: password, isOpen: self.openNetworkSwitch.isOn,
                                                channel: channel, requireWPA2: hotspot) {
                        self.ssidField.text = NiuNetworkProfile.newSSID(mode: contextMode)
                        self.passwordField.text = ""
                        self.passwordLoadedForSSID = nil
                        self.passwordStatus.text = nil
                        self.reloadVisibleSettings()
                    }
                })
            }
            var sections: [SettingsSection] = []
            if !current.isEmpty { sections.append(SettingsSection(current)) }
            let footer: String
            if hotspot {
                footer = CWL("请填写 iPhone 所连外部 Wi-Fi 的名称和密码。新建后，点已保存的网络即可选用。")
            } else {
                footer = editingLockedFooter ?? (editable
                    ? CWL("打开系统设置只会进入本 App 的设置页；WLAN 请在系统「设置」→「无线局域网」中手动连接。iOS 不向 App 提供系统 Wi-Fi 密码。顶部为独立新建表单，必须点“新建”；轻点已保存的网络即可选用。")
                    : CWL("运行或等待期间不可编辑。"))
            }
            let hint = contextMode == .instrumentWiFi ? CWL("请将 XXXXXX 换成仪表实际后缀，或清空后输入完整名称。") + "\n" : ""
            sections.append(SettingsSection(footer: hint + footer, fields))
            if editable, passwordStatus.text?.isEmpty == false { sections.append(SettingsSection([.note(passwordStatus)])) }
            let saved = self.sharedWiFiRows(mode: contextMode, editable: editable)
            sections.append(SettingsSection(CWL("已保存"),
                footer: editable ? CWL("轻点选中，长按编辑，左滑可编辑或删除。") : nil,
                saved.isEmpty ? [.note(CWL("暂无已保存网络"))] : saved))
            return sections
        }
        controller.onLeave = { [weak self, weak controller] in
            guard let self, self.activeWiFiForm == form else { return }
            self.passwordField.isSecureTextEntry = true
            if let controller, controller.navigationController?.viewControllers.contains(controller) == true, controller.navigationController?.presentingViewController != nil { return }
            self.activeWiFiForm = nil
            self.settingsReturnWiFiForm = nil
            self.awaitingNetworkPermission = false
            // Restore the active configuration only after leaving the new-network form.
            if let selected = WiFiPresetStore.selected() {
                self.applyWiFiPreset(selected)
                return
            }
            if selectedAtEntry != nil {
                self.ssidField.text = ""
                self.passwordField.text = ""
                self.channelField.text = "36"
                self.openNetworkSwitch.isOn = false
                self.passwordLoadedForSSID = nil
                self.passwordStatus.text = nil
                self.refreshNetworkSummary()
                return
            }
            self.ssidField.text = previous.0
            self.passwordField.text = previous.1
            self.channelField.text = previous.2
            self.openNetworkSwitch.isOn = previous.3
            self.passwordLoadedForSSID = previous.4
            self.passwordStatus.text = previous.5
        }
        return controller
    }

    private func globalWiFiAutoMatchSection() -> SettingsSection {
        let editable = !running && !waitingForNetwork && !homePresetShortcutsLocked
        let manualRow = SettingsRow.action(CWL("使用当前 Wi-Fi"),
                                           icon: ("antenna.radiowaves.left.and.right", .systemBlue),
                                           detail: { CWL("已存则选中，未存则预填名称进入编辑") }) { [weak self] in
            self?.useCurrentWiFiPresetManually()
        }
        let autoRow = niuToggleRow(CWL("自动匹配当前 Wi-Fi"), icon: ("wifi.circle", .systemBlue),
                                   value: WiFiPresetStore.autoMatchCurrentWiFi, enabled: editable) { [unowned self] value in
            self.setGlobalAutoMatchCurrentWiFi(value)
        }
        return SettingsSection(
            CWL("当前 Wi-Fi"),
            footer: CWL("全局设置，适用于所有车型。开启后在进入 Wi-Fi 预设、回到前台或启动投屏前，按当前 Wi-Fi 名称匹配已保存的预设。需允许精确定位。未匹配时保留原选择，不覆盖已指定的仪表网络、外部 Wi-Fi 或直连绑定。"),
            [manualRow, autoRow])
    }

    /// Select, edit or remove a saved Wi-Fi preset. For NIU output the NIU
    /// connection groups appear first, above the generic CarPlay Wi-Fi list.
    fileprivate func presetsPage() -> SettingsPageController {
        niuExpandedPresetMode = NiuWifiLinkSettings.load().mode
        NiuPhoneHotspotStore.migrateAllToShared()
        let controller = page(CWL("Wi-Fi 预设")) { [unowned self] in
            let presets = WiFiPresetStore.presets()
            let editable = !self.homePresetShortcutsLocked
            let selectedPreset = presets.first { $0.ssid == self.niuScopedJoinName(for: .instrumentWiFi) }
            let deletePreset: (WiFiPreset) -> Void = { [unowned self] preset in
                self.confirmDeleteSharedWiFi(preset)
            }
            var sections = self.outputMode == .niu
                ? self.niuWifiPresetSections(selectedPreset: selectedPreset, onDelete: deletePreset)
                : []
            if self.outputMode != .niu {
                let ble = self.outputMode == .niuBLE
                let hint = ble
                    ? CWL("仅启动本机 CarPlay 时需要。请先在系统设置连接外部 Wi-Fi，再选择同名网络。仪表仍通过蓝牙接收画面。")
                    : CWL("轻点选中，长按编辑，左滑可编辑或删除。")
                let saved = self.sharedWiFiRows(mode: nil, editable: editable)
                sections.append(SettingsSection(ble ? CWL("外部 Wi-Fi（手机连外部热点）") : CWL("已保存"),
                    footer: editable ? hint : nil,
                    ble && saved.isEmpty ? [.note(CWL("暂无已保存网络，请在「Wi-Fi 管理」中添加。"))] : saved))
            }
            if editable && self.outputMode != .niu {
                sections.append(SettingsSection([.page(CWL("Wi-Fi 管理"), icon: ("wifi", .systemBlue), detail: {
                    WiFiPresetStore.selected()?.ssid ?? CWL("未选择")
                }) { [unowned self] in self.wifiPage() }]))
            }
            sections.append(self.globalWiFiAutoMatchSection())
            return sections
        }
        controller.onAppear = { [weak self] in self?.autoMatchGlobalWiFiIfNeeded() }
        controller.onLeave = { [weak self] in
            guard let self else { return }
            self.globalAutoWiFiRequestToken = nil
            if self.manualCurrentWiFiRequestToken != nil {
                self.manualCurrentWiFiRequestToken = nil
                self.fetchingNetwork = false
            }
        }
        return controller
    }

    private func selectNiuLinkModeFromPresets(_ mode: NiuWifiLinkMode, dashboardAP: Bool) {
        guard !homePresetShortcutsLocked,
              let index = NiuWifiLinkMode.allCases.firstIndex(of: mode) else { return }
        let modeChanged = NiuWifiLinkSettings.load().mode != mode
        let apChanged = NiuDashboardAP.selected() != dashboardAP
        guard modeChanged || apChanged else { return }
        NiuDashboardAP.setSelected(dashboardAP)
        niuLinkModeControl.selectedSegmentIndex = index
        if modeChanged {
            niuLinkModeChanged()
        } else {
            // Both dashboard options use instrumentWiFi, but only one requests BLE activation.
            clearNiuTransientAddress(cancelAutoJoin: true)
            var settings = NiuVideoSettings.load()
            if NiuProjectionRecommendation.selectedWiFiPreset || NiuCustomPresetStore.activeRecord() != nil {
                _ = commitNiuManualSettings(&settings, dashboardSelectionChanged: true)
            }
            updateNiuLinkGuidance()
            refreshNiuIdleStatus()
        }
    }

    private func niuWifiPresetSections(selectedPreset: WiFiPreset?,
                                       onDelete: @escaping (WiFiPreset) -> Void) -> [SettingsSection] {
        let link = NiuWifiLinkSettings.load()
        let current = link.mode
        if let index = NiuWifiLinkMode.allCases.firstIndex(of: current),
           niuLinkModeControl.selectedSegmentIndex != index {
            niuLinkModeControl.selectedSegmentIndex = index
        }
        syncNiuPhoneHotspotFieldsIfNeeded()
        let editable = !homePresetShortcutsLocked
        let lockFooter = CWL("CarPlay 运行或等待入网/路由期间不能切换连接方式。")
        let apSelected = NiuDashboardAP.selected()
        func modeRow(_ mode: NiuWifiLinkMode, title: String? = nil, icon: String, ap: Bool = false,
                     subtitle: @escaping () -> String?) -> SettingsRow {
            var row = SettingsRow.action(title ?? mode.title, icon: (icon, .systemBlue)) { [weak self] in
                guard let self, !self.homePresetShortcutsLocked, self.niuSetup == nil,
                      self.pendingNiuProvisioning == nil else { return }
                let collapsing = self.niuExpandedPresetMode == mode && apSelected == ap
                self.niuExpandedPresetMode = collapsing ? nil : mode
                if !collapsing { self.selectNiuLinkModeFromPresets(mode, dashboardAP: ap) }
                self.refreshNetworkSummary()
                self.reloadVisibleSettings()
            }
            if niuExpandedPresetMode == mode && apSelected == ap { row.subtitle = subtitle }
            row.checked = { NiuWifiLinkSettings.load().mode == mode && apSelected == ap }
            return row
        }
        var wifiRows: [SettingsRow] = [
            modeRow(.instrumentWiFi, icon: "wifi") { [weak self] in
                guard let self else { return nil }
                if let ssid = self.niuScopedJoinName(for: .instrumentWiFi) {
                    return CWL("当前预设：") + ssid
                }
                return CWL("请在系统设置加入仪表 Wi-Fi 热点，或绑定本车热点预设。")
            }
        ]
        let instrumentExpanded = niuExpandedPresetMode == .instrumentWiFi
        var networkRows: [SettingsRow] = []
        if instrumentExpanded {
            if editable {
                var row = SettingsRow.page(selectedPreset?.ssid ?? CWL("未设置"), icon: ("wifi", .systemBlue), detail: { CWL("编辑网络") }) { [unowned self] in
                    self.wifiForm(adding: true, mode: .instrumentWiFi)
                }
                if let selectedPreset { row.onDelete = { onDelete(selectedPreset) } }
                networkRows.append(row)
            } else if let selectedPreset {
                networkRows.append(.info(CWL("当前预设"), selectedPreset.ssid, icon: ("lock.fill", .systemGray)))
            }
        }
        if !apSelected { wifiRows += networkRows }
        let wifiSection = SettingsSection(
            CWL("仪表 Wi-Fi（手机连仪表）"),
            footer: editable ? nil : lockFooter,
            wifiRows)
        var sections = [wifiSection]
        var apRows = [
            modeRow(.instrumentWiFi, title: NiuDashboardAP.title, icon: "wifi.router.fill", ap: true) {
                CWL("启动投屏时通过蓝牙开启仪表热点，自动连接已绑定的仪表 Wi-Fi。无需开启个人热点。")
            }
        ]
        if apSelected && instrumentExpanded { apRows += networkRows }
        sections.append(SettingsSection(CWL("兼容 Wi-Fi（蓝牙开启仪表热点）"),
            footer: editable ? (apSelected && instrumentExpanded
                ? CWL("使用上一级已选的蓝牙预设。iOS 会记住已加入的加密仪表网络。首次未绑定时，点击启动可先开启热点，再按提示保存网络。") : nil) : lockFooter,
            apRows))
        var phoneRows: [SettingsRow] = [
            modeRow(.phoneHotspot, icon: "wifi.router") {
                CWL("先让 iPhone 连接另一部手机的热点或路由器，再选择同名网络。")
            }
        ]
        if niuExpandedPresetMode == .phoneHotspot {
            let currentName = currentNiuPhoneHotspotProfile()?.name ?? CWL("未设置")
            if editable {
                phoneRows.append(SettingsRow.page(CWL("网络"), icon: ("wifi.router", .systemBlue), detail: { currentName }) { [unowned self] in
                    self.wifiForm(adding: true, mode: .phoneHotspot)
                })
            } else {
                phoneRows.append(.info(CWL("网络"), currentName, icon: ("lock.fill", .systemGray)))
            }
            phoneRows.append(.note(CWL("开始投屏时通过已授权蓝牙自动配网。")))
        }
        let phoneSection = SettingsSection(
            CWL("外部 Wi-Fi（手机连外部热点）"),
            footer: editable ? nil : lockFooter,
            phoneRows)
        return sections + [phoneSection]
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
            if outputMode == .niu {
                sections.append(SettingsSection(footer: CWL("适用于全部小牛 Wi-Fi 连接方式，按车型独立保存，修改后下次启动生效。"), [
                    .page(CWL("高级投屏选项"), icon: ("slider.horizontal.3", .systemIndigo), detail: { [unowned self] in
                        self.niuAdvancedSummary()
                    }) { [unowned self] in self.niuAdvancedProjectionPage() }
                ]))
            }
            return sections
        }
    }

    /// Opens the shared NIU Bluetooth page without touching the saved output or presets, so the
    /// Bluetooth shortcuts in 当前输出 can never switch away from WiFi projection by accident.
    private func openNiuBluetooth(_ mode: NiuBluetoothViewController.PresentationMode) {
        if mode == .singleImageTest || mode == .projectionExperiment, warnIfWifiOnly() {
            if mode == .projectionExperiment && running { stop() }
            return
        }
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

    /// 自定义模式下单独读取旋钮动作，旧配置沿用拆分前的动作。
    /// 旋转只发一个方向，不合成双击；没有映射时忽略。
    private func dispatchNiuWheel(_ direction: NiuWheelDirection) {
        if independentCoordinator.isCastingIndependent {
            guard outputMode == .niu, independentCoordinator.activeMode == .liveMap,
                  NiuWheelSettings.load(output: outputMode.rawValue).mapZoomEnabled else { return }
            let producer = independentCoordinator.producer
            producer.setMapZoom(producer.mapZoomStep + (direction == .next ? 1 : -1))
            log("小牛魔术轮 → 地图缩放档位 \(producer.mapZoomStep)")
            return
        }
        guard running, outputMode == .niu, !waitingForNetwork else { return }
        let actions = handlebarMapping == .custom ? customHandlebarActions(rotary: true) : handlebarActions
        let control: CarPlayControl?
        switch direction {
        case .next: control = actions.values[.up]
        case .previous: control = actions.values[.down]
        }
        guard let control else { return }
        log(CWL("小牛魔术轮 → ") + control.title)
        receiver.press(control)
    }

    // MARK: - 小牛独立投屏（独立地图 / 骑行仪表）

    private func bindIndependentPanelPreviewCallback() {
        independentCoordinator.onPreview = { [weak self] image, status in
            self?.independentPanel.updatePreview(image, status: status)
        }
    }

    private func configureIndependentPanel() {
        independentCoordinator.producer.onAppleMapDiagnostic = { [weak self] event in
            guard let self else { return }
            self.log("Apple 地图 · \(event) · \(self.independentCoordinator.producer.mapDiagnosticSummary)")
        }
        bindIndependentPanelPreviewCallback()
        independentPanel.onModeChange = { [weak self] mode in
            guard let self, !self.running, !self.waitingForNetwork else { return }
            if mode == .rideDashboard { self.refreshBoundVehicle() }
            NiuIndependentSettings.setSourceMode(mode)
            if self.outputMode == .niuBLE { self.refreshNetworkSummary() }
            if mode.isIndependent {
                self.independentCoordinator.stop(reason: nil)
            }
            self.updateIndependentPanelState()
            self.reloadVisibleSettings()
        }
        independentPanel.onOpenDetails = { [weak self] in
            if NiuIndependentSettings.sourceMode() == .rideDashboard { self?.refreshBoundVehicle() }
            self?.openIndependentProjectionDetails()
        }
    }

    private func updateIndependentPanelState(status: String? = nil) {
        guard isViewLoaded else { return }
        updateHomePresetShortcutLock()
        let mode = NiuIndependentSettings.sourceMode()
        let visible = modeControl.selectedSegmentIndex == 1 && (outputMode == .niu || outputMode == .niuBLE)
        independentPanel.isHidden = !visible
        guard visible else { return }
        let castingIndependent = independentCoordinator.isCastingIndependent
        let previewingIndependent = independentCoordinator.isPreviewOnly
        let runningIndependent = castingIndependent
        independentPanel.setMode(mode)
        independentPanel.refresh(mode: mode, running: runningIndependent,
                                 status: status ?? (previewingIndependent
                                    ? "本机预览中（未投屏）：点按「" + mode.startButtonTitle + "」才会输出到仪表。"
                                    : (runningIndependent ? independentCoordinator.currentStatus : nil)))
        if let controller = projectionBluetooth {
            bindNiuBLEProjectionFrameProvider(controller)
        }
        if !running {
            startButton.isEnabled = !waitingForNetwork
            if needsNiuModelSelection {
                startButton.setTitle(CWL("选择车型预设"), for: .normal)
                startButton.configuration?.image = UIImage(systemName: "list.bullet")
                statusLabel.text = CWL("车型未选择")
                return
            }
            if mode.isIndependent {
                startButton.isEnabled = !waitingForNetwork
                startButton.setTitle(CWL(mode.startButtonTitle), for: .normal)
                startButton.configuration?.image = UIImage(systemName: "play.fill")
                if status == nil {
                    statusLabel.text = identity == nil
                        ? CWL("独立来源无需 MFi 身份：") + mode.title + CWL("，点击开始即可。")
                        : CWL("独立来源已选择：") + mode.title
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

    private var independentDetailsVisible: Bool {
        independentDetailsController?.viewIfLoaded?.window != nil
    }

    private var independentUsesBackgroundLocation: Bool {
        independentCoordinator.isCastingIndependent &&
            (independentCoordinator.activeMode == .liveMap || independentCoordinator.activeMode == .rideDashboard)
    }

    private var independentCanBackgroundKeepAlive: Bool {
        guard independentCoordinator.isCastingIndependent else { return false }
        switch independentCoordinator.activeMode {
        case .liveMap, .rideDashboard: return true
        case .carPlay: return false
        }
    }

    private func syncIndependentBackgroundPolicy() {
        guard independentCanBackgroundKeepAlive else {
            independentCoordinator.producer.setProjectionBackgroundEnabled(false)
            return
        }
        let enabled = keepAliveSwitch.isOn
        independentCoordinator.producer.setProjectionBackgroundEnabled(enabled && independentUsesBackgroundLocation)
        if enabled {
            if !keepAlive.isRunning { _ = keepAlive.start() }
        } else {
            keepAlive.stop()
        }
    }

    @discardableResult
    private func detachIndependentOutputIfPreviewVisible() -> Bool {
        guard independentCoordinator.isCastingIndependent else {
            return independentCoordinator.isPreviewOnly
        }
        let mode = independentCoordinator.activeMode
        let previewable = independentDetailsVisible && (mode == .liveMap || mode == .rideDashboard)
        independentCoordinator.producer.setProjectionBackgroundEnabled(false)
        keepAlive.stop()
        guard previewable else {
            independentCoordinator.stop(reason: nil)
            return false
        }
        let kept = independentCoordinator.detachOutput(keepPreview: true)
        if kept {
            independentCoordinator.onStatus = nil
            bindIndependentPanelPreviewCallback()
            localStartupID = nil
            independentWifiSessionID = nil
            if UIApplication.shared.applicationState != .active {
                _ = independentCoordinator.suspendPreviewForBackground()
            }
        }
        return kept
    }

    private func openIndependentProjectionDetails() {
        guard modeControl.selectedSegmentIndex == 1, outputMode == .niu || outputMode == .niuBLE,
              presentedViewController == nil else { return }
        let mode = NiuIndependentSettings.sourceMode()
        guard mode.isIndependent else {
            statusLabel.text = CWL("当前为 CarPlay 默认来源；选择独立来源后再打开独立控制页。")
            return
        }
        let targetSize = independentTargetSize(for: outputMode, sourceMode: mode)
        let controller = NiuIndependentProjectionViewController(coordinator: independentCoordinator, mode: mode,
                                                               initialTargetSize: targetSize, isBLEOutput: outputMode == .niuBLE)
        independentDetailsController = controller
        controller.onRequestTargetSize = { [weak self] source in
            guard let self else { return targetSize }
            return self.independentTargetSize(for: self.outputMode, sourceMode: source)
        }
        controller.onModeChange = { [weak self] mode in
            guard let self, !self.running else { return }
            if mode == .rideDashboard { self.refreshBoundVehicle() }
            NiuIndependentSettings.setSourceMode(mode)
            if self.outputMode == .niuBLE { self.refreshNetworkSummary() }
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
            guard let self, self.independentCoordinator.isCastingIndependent else { return }
            self.stop(holdDashboard: true)
        }
        let navigation = UINavigationController(rootViewController: controller)
        present(navigation, animated: true)
    }

    private func independentTargetSize(for mode: HeadUnitOutput, sourceMode: NiuProjectionSourceMode) -> CGSize {
        if mode == .niuBLE {
            independentCoordinator.producer.configureWeatherOffset(scope: "ble." + NiuPhotoModel.current.rawValue, initial: 0)
            return CGSize(width: max(64, NiuPhotoField.width.read()),
                          height: max(64, NiuPhotoField.height.read()))
        }
        let settings = NiuVideoSettings.load()
        independentCoordinator.producer.configureWeatherOffset(scope: settings.model?.rawValue ?? "default",
                                                                initial: settings.model == .nxWindPro2026 ? 96 : 0)
        let resolution = settings.resolution
        guard mode == .niu, sourceMode == .liveMap || sourceMode == .rideDashboard else {
            return CGSize(width: resolution.width, height: resolution.height)
        }
        let area = DisplayViewArea.loadNIU(model: settings.model, resolution: resolution)
        let inner = area.rect(width: resolution.width, height: resolution.height)
        // 地图和骑行仪表都按补偿前的逻辑比例绘制，输出层再缩放到实际显示区。
        // 例如 800×260 水平补偿 125% 时使用 640×260，避免二次补偿造成上下黑边。
        let compensation = settings.aspectCompensation
        let logical = NiuDashGeometry.logicalSize(
            outputWidth: inner.width, outputHeight: inner.height,
            compensationEnabled: compensation.isEffective,
            horizontalPercent: compensation.horizontalPercent,
            verticalPercent: compensation.verticalPercent)
        return CGSize(width: max(64, logical.width), height: max(64, logical.height))
    }

    private func startIndependentProjection(mode: NiuProjectionSourceMode,
                                            allowGlobalAutoMatch: Bool = true) {
        guard !running, !waitingForNetwork, mode.isIndependent else { return }
        if openNiuModelSelectionIfNeeded() { return }
        let output = outputMode
        guard output == .niu || output == .niuBLE, modeControl.selectedSegmentIndex == 1 else { return }
        if output == .niuBLE, warnIfWifiOnly() { return }
        if allowGlobalAutoMatch,
           beginGlobalAutoMatchCurrentWiFiIfNeeded(onReady: { [weak self] in
               guard let self, !self.running, self.outputMode == .niu || self.outputMode == .niuBLE,
                     modeControl.selectedSegmentIndex == 1,
                     NiuIndependentSettings.sourceMode() == mode else { return }
               self.startIndependentProjection(mode: mode, allowGlobalAutoMatch: false)
           }) { return }
        if output == .niu {
            log("启动独立投屏 · \(NiuVideoSettings.load().preset.title) · \(NiuWifiLinkSettings.load().mode.title)")
        }
        if output == .niu, beginDashboardStartIfNeeded(kind: .independent(mode)) { return }
        if output == .niu,
           beginNiuPhoneHotspotAutoProvisioningIfNeeded(kind: .independent(mode)) { return }
        view.endEditing(true)
        let targetSize = independentTargetSize(for: output, sourceMode: mode)
        switch output {
        case .niu:
            let link = NiuWifiLinkSettings.load()
            if link.mode == .phoneHotspot, let phoneProblem = niuPhoneHotspotStartupProblem() {
                let message = CWL("无法启动小牛独立投屏：") + phoneProblem.message
                statusLabel.text = message
                updateNiuStatus(message)
                updateIndependentPanelState(status: message)
                log(message)
                return
            }
            let resolvedTarget = niuProvisioningTarget(for: link.mode) ??
                link.resolution(for: link.mode, transient: transientNiuAddress(for: link.mode))?.value ?? ""
            let target = link.mode == .instrumentWiFi && resolvedTarget.isEmpty
                ? NiuWifiLinkSettings.defaultDashboardTarget
                : resolvedTarget
            if let problem = NiuWifiLinkStartup.targetProblem(mode: link.mode, target: target) {
                let message = CWL("无法启动小牛独立投屏：") + problem
                statusLabel.text = message
                updateNiuStatus(message)
                updateIndependentPanelState(status: message)
                log(message)
                return
            }
            let hotspotCompatibility = NiuPhoneHotspotCompatibility.applies(
                model: NiuVideoSettings.load().model, mode: link.mode)
            let local: String
            if hotspotCompatibility {
                guard let address = localCarPlayAddress else {
                    let message = CWL("无法启动小牛独立投屏：") +
                        (niuPhoneHotspotStartupProblem()?.message
                         ?? CWL("请确认仪表已加入外部 Wi-Fi，并检查当前仪表地址。"))
                    statusLabel.text = message
                    updateNiuStatus(message)
                    updateIndependentPanelState(status: message)
                    log(message)
                    return
                }
                local = address
            } else {
                local = localCarPlayAddress ?? ReceiverConfiguration.wifiIPv4Address() ??
                    ReceiverConfiguration.localIPv4Addresses().first ?? ""
            }
            let token = UUID()
            localStartupID = token
            independentWifiSessionID = token
            let started = independentCoordinator.start(mode: mode, channel: .wifi, targetSize: targetSize)
            guard started else {
                localStartupID = nil
                independentWifiSessionID = nil
                let message = independentCoordinator.currentStatus
                statusLabel.text = message
                updateNiuStatus(message)
                updateIndependentPanelState(status: message)
                return
            }
            independentCoordinator.onFrame = { [weak self] buffer in
                guard let self, self.running, self.localStartupID == token,
                      self.independentCoordinator.isCastingIndependent else { return }
                self.receiver.appendNiuIndependentFrame(buffer)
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
            syncNiuLocationKeepAlive()
            UIApplication.shared.isIdleTimerDisabled = true
            displayedVideo = false
            startButton.setTitle(CWL("停止小牛独立投屏"), for: .normal)
            startButton.configuration?.image = UIImage(systemName: "stop.fill")
            startButton.isEnabled = true
            statusLabel.text = independentCoordinator.currentStatus
            updateNiuStatus(independentCoordinator.currentStatus)
            independentPanel.refresh(mode: mode, running: true, status: independentCoordinator.currentStatus)
            syncIndependentBackgroundPolicy()
            refreshNiuBLECard()
            log(CWL("小牛 Wi-Fi 独立投屏已启动：") + mode.title + " → \(target):\(NiuProtocol.port)")
            receiver.startNiuIndependent(localAddress: local, targetAddress: target, linkMode: link.mode,
                                     phoneStartup: phoneStartup(for: link.mode),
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
        case .niuBLE:
            let token = UUID()
            localStartupID = token
            let started = independentCoordinator.start(mode: mode, channel: .ble, targetSize: targetSize)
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
            syncNiuLocationKeepAlive()
            UIApplication.shared.isIdleTimerDisabled = true
            displayedVideo = false
            startButton.setTitle(CWL("停止小牛蓝牙独立投屏"), for: .normal)
            startButton.configuration?.image = UIImage(systemName: "stop.fill")
            startButton.isEnabled = true
            statusLabel.text = independentCoordinator.currentStatus
            independentPanel.refresh(mode: mode, running: true, status: independentCoordinator.currentStatus)
            syncIndependentBackgroundPolicy()
            refreshNiuBLECard()
            log(CWL("小牛蓝牙独立投屏已启动：") + mode.title + CWL("（无需 CarPlay，车辆授权仍由蓝牙页执行）"))
            if NiuBLEPreset.selected != nil, presentedViewController == nil,
               UIApplication.shared.applicationState == .active {
                openNiuBluetooth(.projectionExperiment)
            } else {
                log(CWL("蓝牙投屏：未自动连接，请停止投屏，确认上方「蓝牙预设」后在前台重新启动。"))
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
                let settings = NiuVideoSettings.load()
                guard settings.model == self.niuSetupModel, settings.preset == self.niuSetupPreset else {
                    return .notConfirmed
                }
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
                    (self.settingsNavigation != nil || self.activeNiuAutoProvisioning?.dashboard != nil),
                    let attempt = self.niuSetup, !attempt.acknowledged,
                    self.selectedNiuLinkMode == attempt.mode else { return false }
                let settings = NiuVideoSettings.load()
                guard settings.model == self.niuSetupModel, settings.preset == self.niuSetupPreset else {
                    return false
                }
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
                          self.dashboardHoldID == nil, self.niuSetup == nil, self.activeNiuAutoProvisioning == nil,
                          !self.running, !self.waitingForNetwork else { return }
                    self.networkBluetooth = nil
                    owner.releaseNetworkSession()
                }
            }
        }
        controller.onPresetChange = { [weak self] in self?.refreshNiuBLECard() }
        if mode == .projectionExperiment {
            controller.canContinueProjectionInBackground = { [weak self, weak controller] in
                guard let self, let controller, self.projectionBluetooth === controller,
                      self.outputMode == .niuBLE, self.running else { return false }
                return self.canRunInBackground || self.independentCoordinator.producer.isProjectionBackgroundActive
            }
            controller.onProjectionChange = { [weak self] in self?.refreshNiuBLECard() }
            controller.onConfirmedJPEG = { [weak self] jpeg in self?.showBLEOutput(jpeg) }
        }
        controller.windPhotoEnabled = outputMode == .niuBLE
        controller.applyRecommendation = { [weak self] in self?.applyNiuRecommendation($0) == true }
        controller.onWheelDirection = { [weak self, weak controller] direction in
            guard let self, let controller else { return }
            if let owner = self.dashboardRuntime?.owner ?? self.networkBluetooth,
               owner !== controller { return }
            self.dispatchNiuWheel(direction)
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
            let data = try handle.read(upToCount: max(VehiclePreset.maximumBytes, NiuCustomPresetFileCodec.maximumBytes) + 1) ?? Data()
            if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["format"] as? String == NiuCustomPresetFileCodec.formatName {
                guard niuCustomPresetsEditable else {
                    alert(CWL("无法导入配置"), CWL("请先停止投屏再导入。"))
                    return
                }
                confirmImportNiuCustomPreset(try NiuCustomPresetFileCodec.decode(data))
                return
            }
            confirmVehiclePreset(try VehiclePresetPackage.decode(data), source: nil)
        } catch let error as NiuCustomPresetFileError {
            alert(CWL("无法导入配置"), error.message)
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
            let stretch = UISwitch()
            stretch.isOn = NiuPhotoField.stretchVideo
            stretch.addAction(UIAction { [weak stretch] _ in
                guard let stretch else { return }
                NiuPhotoField.stretchVideo = stretch.isOn
            }, for: .valueChanged)
            let aspectRows: [SettingsRow] = NiuPhotoField.aspectEnabled ? [
                .page(CWL("水平微调"), icon: ("arrow.left.and.right", .systemBlue),
                      detail: { "\(NiuPhotoField.aspectPercent(horizontal: true))%" }) { [unowned self] in
                    self.niuAspectPercentPage(horizontal: true, bluetooth: true)
                },
                .page(CWL("垂直微调"), icon: ("arrow.up.and.down", .systemBlue),
                      detail: { "\(NiuPhotoField.aspectPercent(horizontal: false))%" }) { [unowned self] in
                    self.niuAspectPercentPage(horizontal: false, bluetooth: true)
                }
            ] : [.control(CWL("拉伸铺满"), icon: ("arrow.up.left.and.arrow.down.right", .systemBlue), stretch)]
            let rows = fields.map { field in
                SettingsRow.action(CWL(field.spec.title), icon: (field.spec.icon, .systemBlue), detail: {
                    field == .limit ? NiuPhotoField.sizeLabel(field.read()) : "\(field.read()) \(field.spec.unit)"
                }) { [weak self] in self?.editPhotoField(field) }
            }
            let modelNote: String
            switch model {
            case .wind, .fxWind: modelNote = CWL("普通版，非 Pro 版。")
            case .mtSport2026: modelNote = CWL("已验证。")
            case .fxtSport: modelNote = ""
            case .nxtSport, .play: modelNote = CWL("参数待实车验证。")
            }
            return [
                SettingsSection(outputMode.title, headerImage: "niu_nxt_hyper",
                    footer: modelNote + CWL("连接并授权仪表后可测试单张图片，无需启动 CarPlay。仅限停车测试。") + CWL("CarPlay 按实际视频比例自动校正，保留四角并模糊填边。微调 100% 表示保持自动校正结果。关闭补偿后可选择拉伸铺满。"), [
                    .action(CWL("车型预设"), icon: ("scooter", .systemBlue), detail: { model.title }) { [weak self] in
                        self?.choosePhotoModel()
                    },
                    niuToggleRow(CWL("画面比例补偿"), icon: ("aspectratio", .systemGreen),
                                 value: NiuPhotoField.aspectEnabled) { NiuPhotoField.aspectEnabled = $0 }
                ] + aspectRows + [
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
                    footer: CWL("JPEG 质量越低压缩越强，单图最多 9 KiB。超限自动降质。分片受 MTU 限制。按片数调节时，7–8 片增加 100 ms，超过 8 片增加 200 ms。自适应传输按确认耗时与补发动态调整后续质量和间隔，连续健康后逐步恢复；首图、单图和强制刷新保持原质量，不低于最短间隔。有限自动重连仅在连续投屏意外断连时重连原绑定仪表并重新授权；无可靠路径请手动重试。收到完整回执后才发送下一张。"), rows + [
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
            niuMotionRefreshSwitch.isOn = niuSettings.refreshAfterMotion
            let niuLink = NiuWifiLinkSettings.load()
            let niuEffective = niuSettings.adapted(for: niuLink.mode)
            let niuSessionNote = niuLink.mode == .instrumentWiFi ? CWL("（仪表 Wi-Fi 固定使用倒计数）") : ""
            var sections = [
                SettingsSection(outputMode.title, headerImage: "niu_nxt_hyper", footer: CWL("仪表 Wi-Fi 使用当前网络，IP 留空时使用 192.168.1.1。外部 Wi-Fi 需 iPhone 和仪表加入同一网络。切换方式不覆盖其他方式的地址。"), [
                    .page(CWL("Wi-Fi 预设"), icon: ("wifi.router", .systemGreen), detail: { [unowned self] in
                        let mode = self.selectedNiuLinkMode
                        if mode == .phoneHotspot {
                            return self.currentNiuPhoneHotspotProfile()?.name ?? CWL("外部 Wi-Fi · 未设置")
                        }
                        return "\(mode.title) · \(self.niuJoinSelectionDetail(for: mode))"
                    }) { [unowned self] in self.presetsPage() },
                    .note(niuLinkGuidanceLabel, icon: ("info.circle", .systemGray)),
                    .field(CWL("仪表 IP 地址"), niuAddressField, placeholder: selectedNiuLinkMode == .instrumentWiFi
                        ? CWL("留空使用 192.168.1.1")
                        : CWL("留空自动发现"), icon: ("network", .systemBlue)),
                    .action(CWL("查找仪表 IP"), icon: ("magnifyingglass", .systemBlue), detail: { [unowned self] in
                        if self.dashboardSearch != nil { return CWL("正在查找…") }
                        return self.transientNiuAddress(for: self.selectedNiuLinkMode) ?? CWL("仅本次使用")
                    }) { [unowned self] in self.discoverNiuDashboard(start: false) },
                    .action(CWL("查看本机可用地址"), icon: ("network.badge.shield.half.filled", .systemTeal)) { [unowned self] in
                        self.showNiuLocalInterfaces()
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
                    .page(CWL("分片格式"), icon: ("film.fill", .systemPurple), detail: { NiuVideoSettings.load().adapted(for: niuLink.mode).format.title }) { [unowned self] in self.niuFragmentFormatPage() },
                    .page(CWL("分片校验"), icon: ("checkmark.seal.fill", .systemGreen), detail: {
                        let settings = NiuVideoSettings.load().adapted(for: niuLink.mode)
                        return settings.format.checksumSummary(settings.checksum)
                    }) { [unowned self] in self.niuChecksumPage() },
                    .page(CWL("CarPlay 源帧率"), icon: ("car.fill", .systemBlue), detail: { NiuVideoSettings.load().sourceFrameRateSummary }) { [unowned self] in self.niuSourceFrameRatePage() },
                    .action(CWL("逐片发送（兼容模式）"), icon: ("square.stack.3d.up", .systemBlue), detail: { NiuVideoSettings.load().fragmentedWrite ? CWL("开") : CWL("关") }) { [unowned self] in
                        guard !self.running else { return }
                        var settings = NiuVideoSettings.load()
                        settings.fragmentedWrite.toggle()
                        _ = self.commitNiuManualSettings(&settings)
                        (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                    },
                    .page(CWL("逐片发送间隔"), icon: ("clock.fill", .systemTeal), detail: { "\(NiuVideoSettings.load().fragmentDelayMs) ms" }) { [unowned self] in self.niuFragmentDelayPage() },
                    .page(CWL("自动刷新画面"), icon: ("arrow.triangle.2.circlepath", .systemIndigo), detail: { NiuVideoSettings.load().autoRefresh.title }) { [unowned self] in self.niuAutoRefreshPage() },
                    .control(CWL("大变化后刷新画面"), icon: ("waveform.path.ecg", .systemTeal), niuMotionRefreshSwitch),
                    niuToggleRow(CWL("低码率自适应"), icon: ("speedometer", .systemOrange),
                                 value: niuSettings.phoneHotspotLowBitrateAdaptive) { [unowned self] value in
                        self.saveNiuPhoneHotspotLowBitrate(value)
                    },
                    .note(CWL("低码率自适应（手机热点）：默认关；仅手机热点运行期生效：实际编码最高 1 Mbps、发送最高 15 FPS，依据近期写帧耗时/背压逐步降至约 5 FPS，稳定后缓慢恢复；不改用户保存参数或其他输出。"), icon: ("info.circle", .systemGray)),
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
                  + niuDirectWiFiRepairRows()
                  + niuFXRecoveryRows(settings: niuSettings) + [
                    .info(CWL("传输"), "TCP 11119 · 4096 字节分片", icon: ("wifi", .systemBlue)),
                    .note(niuStatus, icon: ("info.circle.fill", .systemGray))
                ]),
                niuTransportSection(),
                niuAspectSection(),
                viewAreaSection()
            ]
            if niuLink.mode == .instrumentWiFi {
                let fixedRows: Set<String> = [CWL("查找仪表 IP"), CWL("分片格式"), CWL("分片校验")]
                sections = sections.map { section in
                    var filtered = section
                    filtered.rows = section.rows.filter { !fixedRows.contains($0.title) }
                    return filtered
                }
            }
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
            SettingsSection(CWL("台铃 4.3 寸"), footer: CWL("适用于 TL-DASH-V2 仪表。iPhone 加入仪表 Wi-Fi，在「Wi-Fi 管理」填写该网络信息；开启仪表投屏后启动 CarPlay。请先退出其他投屏 App。"), [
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
            let footer = CWL("最近 200 条。完整导出包含已存储日志和本次运行保留的小牛蓝牙日志。")
            let rows: [SettingsRow] = [
                .action(CWL("复制日志"), icon: ("doc.on.doc.fill", .systemBlue)) { [unowned self] in
                    self.copyLog(); self.alert(CWL("已复制"), CWL("日志已复制到剪贴板。"))
                },
                .action(CWL("导出完整日志"), icon: ("square.and.arrow.up", .systemBlue)) { [unowned self] in
                    self.exportOrShareSessionLogs()
                },
            ]
            var folderRows: [SettingsRow] = [
                .action(CWL("选择导出目录"), icon: ("folder.badge.plus", .systemBlue), detail: { [unowned self] in
                    self.currentLogExportFolderName() ?? CWL("未启用（系统分享）")
                }) { [unowned self] in self.chooseLogExportFolder() }
            ]
            if self.currentLogExportFolderName() != nil {
                folderRows.append(.action(CWL("停用默认目录"), icon: ("folder.badge.minus", .systemOrange), destructive: true) { [unowned self] in
                    UserDefaults.standard.removeObject(forKey: Self.logExportFolderBookmarkKey)
                    UserDefaults.standard.removeObject(forKey: Self.logExportFolderNameKey)
                    self.reloadVisibleSettings()
                })
            }
            let sizeDetail: () -> String? = {
                DiagnosticLogStore.formatByteCount(LocalDiagnosticLog.storageSummary().totalBytes)
            }
            let fileDetail: () -> String? = {
                let count = LocalDiagnosticLog.storageSummary().fileCount
                return count > 0 ? CWL("{1} 个文件", [String(count)]) : CWL("暂无文件")
            }
            return [
                SettingsSection(footer: footer, [.view(logView)]),
                SettingsSection(rows),
                SettingsSection(
                    CWL("日志存储"),
                    footer: CWL("清理将删除已保留在存储中的全部日志文件。"),
                    [
                        SettingsRow(title: CWL("日志存储占用"), detail: sizeDetail, kind: .info),
                        .page(CWL("查看日志"), icon: ("doc.text.magnifyingglass", .systemBlue), detail: fileDetail) {
                            DebugLogViewerController()
                        },
                        .action(CWL("一键清理日志"), icon: ("trash.fill", .systemRed), destructive: true) { [unowned self] in
                            self.clearStoredLogs()
                        }
                    ]
                ),
                SettingsSection(CWL("默认导出目录"),
                                footer: CWL("默认不启用。仅手动导出脱敏日志时保存到所选文件夹；目录失效或写入失败会自动回退系统分享，不自动上传或后台导出。"),
                                folderRows)
            ]
        }
        logView.constraints.filter { $0.firstAttribute == .height }.forEach { $0.constant = 380 }
        controller.onAppear = { [unowned self] in
            self.logView.text = self.lines.joined(separator: "\n")
            if !self.logView.text.isEmpty { self.logView.scrollRangeToVisible(NSRange(location: self.logView.text.utf16.count - 1, length: 1)) }
        }
        return controller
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
                self.deliverExportedLog(url, transient: false)
                return
            }
            LocalDiagnosticLog.exportTransientLines(self.lines) { [weak self] transientURL in
                guard let self else { return }
                guard let transientURL else {
                    self.alert(CWL("暂无日志"), CWL("当前没有可导出的日志。"))
                    return
                }
                self.deliverExportedLog(transientURL, transient: true)
            }
        }
    }

    private func currentLogExportFolderName() -> String? {
        guard UserDefaults.standard.data(forKey: Self.logExportFolderBookmarkKey) != nil else { return nil }
        let name = UserDefaults.standard.string(forKey: Self.logExportFolderNameKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? CWL("已选择文件夹") : name
    }

    private func chooseLogExportFolder() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        logFolderPicker = picker
        (settingsNavigation?.topViewController ?? self).present(picker, animated: true)
    }

    /// 手动导出：优先写入用户选择的默认目录；目录失效或写入失败时自动回退系统分享。
    private func deliverExportedLog(_ sourceURL: URL, transient: Bool) {
        let fallback: () -> Void = { [weak self] in self?.presentShareSheet(for: sourceURL) }
        guard let bookmark = UserDefaults.standard.data(forKey: Self.logExportFolderBookmarkKey) else {
            fallback()
            return
        }
        var stale = false
        guard let folder = try? URL(resolvingBookmarkData: bookmark, options: [],
                                    relativeTo: nil, bookmarkDataIsStale: &stale), !stale else {
            log("日志导出：所选默认导出目录已失效，回退系统分享")
            fallback()
            return
        }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        guard access || FileManager.default.isWritableFile(atPath: folder.path) else {
            log("日志导出：无法访问所选默认导出目录，回退系统分享")
            fallback()
            return
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let ext = sourceURL.pathExtension.isEmpty ? "txt" : sourceURL.pathExtension
        let destination = folder.appendingPathComponent("CarWithin-log-\(formatter.string(from: Date())).\(ext)")
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: sourceURL, to: destination)
            alert(CWL("日志已导出"), destination.lastPathComponent + CWL(" 已保存到默认导出目录。"))
        } catch {
            log("日志导出：写入默认导出目录失败，回退系统分享")
            fallback()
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
        lines.removeAll()
        logView.text = ""
        LocalDiagnosticLog.clear { [weak self] in
            guard let self else { return }
            self.reloadVisibleSettings()
            self.alert(CWL("已清理"), CWL("已清空全部存储日志。"))
        }
    }

    private func experimentSections() -> [SettingsSection] {
        var sections = [SettingsSection(CWL("实验性功能"), footer: CWL("检查这台 iPhone 是否允许 App 发布本机 iAP2 配件端点（本机 CarPlay 的前提）。CarPlay 运行中不能测试。"), [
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

    private func feedbackPage() -> SettingsPageController {
        page(CWL("反馈和建议")) { [unowned self] in
            [SettingsSection(CWL("无法连接、断连、黑屏或卡顿"), [
                SettingsRow(title: CWL("1. 开启调试模式"), icon: ("stethoscope", .systemOrange),
                    kind: .page({ [unowned self] in self.diagnosticsPage() }),
                    subtitle: { CWL("在「设置 → 诊断与实验」打开「调试模式」。问题刚发生时，先按第 3 步保存现有日志。") }),
                .guide(CWL("2. 重现问题"), icon: ("clock.fill", .systemBlue),
                       CWL("停车后重新连接并开始投屏，记下出问题的时间、操作步骤和屏幕提示。")),
                SettingsRow(title: CWL("3. 导出完整日志"), icon: ("doc.text.fill", .systemTeal),
                    kind: .page({ [unowned self] in self.logPage() }),
                    subtitle: { CWL("进入「诊断与实验 → 日志」，点「导出完整日志」保存文件。导出后可关闭调试模式。") })
            ]),
            SettingsSection(CWL("申请车型适配"), [
                .guide(CWL("提供仪表信息"), icon: ("car.fill", .systemIndigo),
                       CWL("写明车型、年款、仪表尺寸、固件版本和官方 App 能否投屏。普通故障无需抓包。")),
                SettingsRow(title: CWL("蓝牙 HCI 抓包"), icon: ("antenna.radiowaves.left.and.right", .systemBlue),
                    kind: .page({ [unowned self] in self.bluetoothCapturePage() }),
                    subtitle: { CWL("安卓步骤 · 蓝牙连接、配网和图片投屏") }),
                SettingsRow(title: CWL("Wi-Fi 抓包"), icon: ("wifi", .systemGreen),
                    kind: .page({ [unowned self] in self.wifiCapturePage() }),
                    subtitle: { CWL("安卓步骤 · 仪表入网后的投屏通信") })
            ]),
            SettingsSection(CWL("通过 GitHub Issues 反馈"), [
                .guide(CWL("描述问题或建议"), icon: ("iphone", .systemBlue),
                       CWL("附上手机型号、系统版本、App 版本和提交号、投屏方式、预期和实际表现。功能建议可直接提交。")),
                .guide(CWL("公开前检查隐私"), icon: ("lock.shield.fill", .systemOrange),
                       CWL("只附脱敏日志和截图，遮住账号、车架号、SN、设备地址、位置、热点名称、密码和令牌。原始抓包和系统报告请勿公开。")),
                .externalLink(CWL("查看已有 Issue"), icon: ("text.magnifyingglass", .systemGray)) {
                    UIApplication.shared.open(Self.projectURL.appendingPathComponent("issues"))
                },
                .externalLink(CWL("新建 Issue"), icon: ("paperplane.fill", .systemBlue)) {
                    UIApplication.shared.open(Self.projectURL.appendingPathComponent("issues").appendingPathComponent("new"))
                }
            ])]
        }
    }

    private func bluetoothCapturePage() -> SettingsPageController {
        page(CWL("蓝牙 HCI 抓包")) {
            [SettingsSection(CWL("安卓 · 申请车型适配"), [
                .guide(CWL("1. 打开开发者选项"), icon: ("iphone", .systemIndigo),
                       CWL("在「设置 → 关于手机」连续点击「版本号」7 次。部分手机的版本号在「软件信息」里。")),
                .guide(CWL("2. 开启蓝牙 HCI 日志"), icon: ("antenna.radiowaves.left.and.right", .systemBlue),
                       CWL("在「开发者选项」搜索并开启「蓝牙 HCI 信息收集日志」，再关闭并重新打开蓝牙。")),
                .guide(CWL("3. 记录一次投屏"), icon: ("car.fill", .systemGreen),
                       CWL("停车后只连接自己的仪表。用官方 App 从连接到开始投屏，出画后停止，记下各步时间。失败时记录卡在哪一步。")),
                .guide(CWL("4. 保存错误报告"), icon: ("doc.text.fill", .systemTeal),
                       CWL("在「开发者选项」点「提交错误报告」，如可选则选「完整报告」。等通知提示完成，将 ZIP 保存到本机。")),
                .guide(CWL("5. 关闭日志并查找文件"), icon: ("slider.horizontal.3", .systemOrange),
                       CWL("关闭蓝牙 HCI 日志，重启蓝牙。解压 ZIP 搜索 btsnoop_hci.log。部分系统不提供该文件，反馈时说明即可。"))
            ]),
            SettingsSection(CWL("提交前"), [
                .guide(CWL("原始文件仅保存在本机"), icon: ("lock.shield.fill", .systemOrange),
                       CWL("在 Issue 中说明已抓包，和维护者确认安全的传递方式。请勿公开上传抓包、完整报告或分享链接。"))
            ])]
        }
    }

    private func wifiCapturePage() -> SettingsPageController {
        page(CWL("Wi-Fi 抓包")) {
            [SettingsSection(CWL("安卓 · 申请车型适配"), [
                .externalLink(CWL("获取 PCAPdroid"), icon: ("arrow.down.app.fill", .systemBlue)) {
                    UIApplication.shared.open(URL(string: "https://github.com/emanuele-f/PCAPdroid/releases/latest")!)
                },
                .guide(CWL("1. 仅选择投屏应用"), icon: ("slider.horizontal.3", .systemIndigo),
                       CWL("打开 PCAPdroid，在「应用过滤器」中只选用于投屏的官方 App，导出方式选「PCAP 文件」。")),
                .guide(CWL("2. 开始抓包"), icon: ("wifi", .systemTeal),
                       CWL("连接仪表前点开始，允许本地 VPN。无需安装证书或解密流量。")),
                .guide(CWL("3. 记录一次投屏"), icon: ("display", .systemGreen),
                       CWL("停车后用官方 App 连接自己的仪表，开始投屏。出画几秒后停止投屏，记下连接方式和各步时间。")),
                .guide(CWL("4. 停止并保存"), icon: ("doc.text.fill", .systemBlue),
                       CWL("回到 PCAPdroid 停止抓包，在保存位置查找 .pcap 文件，通常在「下载 → PCAPdroid」。")),
                .guide(CWL("未抓到仪表流量"), icon: ("wifi.exclamationmark", .systemOrange),
                       CWL("本地 VPN 可能影响连接，部分局域网流量也可能绕过 VPN。停止抓包后复测，在 Issue 中说明差异。"))
            ]),
            SettingsSection(CWL("提交前"), [
                .guide(CWL("原始文件仅保存在本机"), icon: ("lock.shield.fill", .systemOrange),
                       CWL("在 Issue 中说明已抓包，和维护者确认安全的传递方式。请勿公开上传抓包、完整报告或分享链接。"))
            ])]
        }
    }

    private func diagnosticsSection() -> SettingsSection {
        var system = utsname(); uname(&system)
        let model = withUnsafeBytes(of: &system.machine) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        var rows: [SettingsRow] = [
            .control(CWL("调试模式"), icon: ("ant.fill", .systemOrange), debugModeSwitch),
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
        return SettingsSection(CWL("诊断信息"),
                               footer: CWL("开启后最多保留 4 天的日志，每天最多 4 MB，达到上限时保留较新的记录。关闭后继续保留简短的诊断日志。"),
                               rows)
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
        if let commit = info["CarWithinGitCommit"] as? String, commit.count >= 7,
           commit.allSatisfy({ $0.isHexDigit && $0.isASCII }) {
            version.text = (version.text ?? "") + " · " + String(commit.prefix(7))
        }
        version.numberOfLines = 0
        version.textAlignment = .center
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
        if controller === stickerPicker {
            stickerPicker = nil
            guard let file = urls.first, !running, !waitingForNetwork, !processingSticker else { return }
            processingSticker = true
            reloadVisibleSettings()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let success = (try? NiuLocalSticker.importFile(file)) != nil
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.processingSticker = false
                    self.reloadVisibleSettings()
                    if !success { self.alert(CWL("图案导入失败"), CWL("请选择透明 PNG 或不超过 5 秒的绿幕视频。")) }
                }
            }
            return
        }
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
        if controller === logFolderPicker {
            logFolderPicker = nil
            guard let folder = urls.first else { return }
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            do {
                let bookmark = try folder.bookmarkData(options: [.minimalBookmark],
                                                       includingResourceValuesForKeys: nil, relativeTo: nil)
                UserDefaults.standard.set(bookmark, forKey: Self.logExportFolderBookmarkKey)
                UserDefaults.standard.set(folder.lastPathComponent, forKey: Self.logExportFolderNameKey)
                alert(CWL("已选择导出目录"), folder.lastPathComponent + CWL("；仅手动导出时保存脱敏日志，失效会回退系统分享。"))
            } catch {
                alert(CWL("无法保存导出目录"), error.localizedDescription)
            }
            reloadVisibleSettings()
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
        if controller === stickerPicker { stickerPicker = nil }
        if controller === identityPicker { identityPicker = nil }
        if controller === vehiclePresetPicker { vehiclePresetPicker = nil }
        if controller === logFolderPicker { logFolderPicker = nil }
        reloadVisibleSettings()
    }
}

extension ReceiverViewController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        if presentationController.presentedViewController === updateSheet {
            if updateSheetAutomatic { AppUpdatePolicy().snooze() }
            updateSheetAutomatic = false
        } else {
            if activeNiuAutoProvisioning != nil {
                cancelNiuAutoProvisioningFromUI()
            }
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
private final class InstrumentQRScannerViewController: UIViewController, DataScannerViewControllerDelegate, PHPickerViewControllerDelegate {
    private lazy var scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                    isGuidanceEnabled: true)
    private var wifiOnly = false
    private var cameraEnabled = true
    private var importing = false
    private let importButton = UIButton(type: .system)
    private let hint = UILabel()
    private let handler: (String) -> (() -> Void)?
    private let scannerTitle: String
    private let onUnavailable: () -> Void
    private var finished = false

    init(wifiOnly: Bool = false, camera: Bool = true, onRead: @escaping (EasyConnInstrumentQR) -> Void, onUnavailable: @escaping () -> Void) {
        self.wifiOnly = wifiOnly
        self.cameraEnabled = camera
        self.handler = { text in
            guard let qr = EasyConnInstrumentQR(text: text) else { return nil }
            return { onRead(qr) }
        }
        self.scannerTitle = wifiOnly ? CWL("扫描 Wi-Fi 二维码") : CWL("扫码仪表二维码（实验）")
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
        if wifiOnly {
            navigationItem.largeTitleDisplayMode = .never
            navigationItem.hidesBackButton = true
        }
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: wifiOnly ? .close : .cancel,
                                                            target: self, action: #selector(cancel))
        view.backgroundColor = .systemBackground
        if wifiOnly {
            var config = UIButton.Configuration.tinted()
            config.title = CWL("从相册导入")
            config.image = UIImage(systemName: "photo.on.rectangle")
            config.imagePadding = 8
            config.cornerStyle = .large
            importButton.configuration = config
            importButton.addTarget(self, action: #selector(pickPhoto), for: .touchUpInside)
            hint.font = .preferredFont(forTextStyle: .footnote)
            hint.textColor = .secondaryLabel
            hint.textAlignment = .center
            hint.numberOfLines = 0
            hint.text = cameraEnabled ? CWL("扫描或选择 Wi-Fi 分享二维码截图") : CWL("相机不可用，请选择 Wi-Fi 二维码截图")
            let footer = UIStackView(arrangedSubviews: [hint, importButton])
            footer.axis = .vertical
            footer.spacing = 10
            footer.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(footer)
            NSLayoutConstraint.activate([
                footer.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
                footer.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
                footer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
                importButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48)
            ])
        }
        guard cameraEnabled else { return }
        scanner.delegate = self
        addChild(scanner)
        view.addSubview(scanner.view)
        scanner.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scanner.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scanner.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scanner.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scanner.view.bottomAnchor.constraint(equalTo: wifiOnly ? hint.topAnchor : view.bottomAnchor,
                                                constant: wifiOnly ? -12 : 0)
        ])
        scanner.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        resumeCamera()
    }

    private func resumeCamera() {
        guard !finished, !importing, cameraEnabled, !scanner.isScanning else { return }
        do { try scanner.startScanning() }
        catch { cameraUnavailable() }
    }

    private func cameraUnavailable() {
        guard wifiOnly else { finish(onUnavailable); return }
        if cameraEnabled { scanner.stopScanning() }
        cameraEnabled = false
        hint.text = CWL("相机不可用，请选择 Wi-Fi 二维码截图")
    }

    @objc private func pickPhoto() {
        guard !finished, !importing else { return }
        importing = true
        if cameraEnabled { scanner.stopScanning() }
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true) { [weak self] in
            guard let self, !self.finished else { return }
            guard let provider = results.first?.itemProvider else {
                self.importing = false
                self.resumeCamera()
                return
            }
            self.importButton.isEnabled = false
            self.hint.text = CWL("正在识别…")
            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] url, _ in
                let texts = url.map { Self.decodeQRImage($0) } ?? []
                DispatchQueue.main.async {
                    guard let self, !self.finished, self.viewIfLoaded?.window != nil else { return }
                    self.importing = false
                    self.importButton.isEnabled = true
                    let actions = texts.compactMap(self.handler)
                    if actions.count == 1 { self.finish(actions[0]); return }
                    self.hint.text = actions.isEmpty ? CWL("未识别到 Wi-Fi 二维码，请换一张图片或裁剪后重试。")
                        : CWL("图片包含多个 Wi-Fi 二维码，请裁剪后重试。")
                    self.resumeCamera()
                }
            }
        }
    }

    nonisolated private static func decodeQRImage(_ url: URL) -> [String] {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 2560]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return [] }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) }
        catch { return [] }
        return (request.results ?? []).compactMap(\.payloadStringValue)
    }

    override func viewWillDisappear(_ animated: Bool) {
        if cameraEnabled { scanner.stopScanning() }
        super.viewWillDisappear(animated)
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        guard !importing, cameraEnabled else { return }
        for item in addedItems {
            guard case .barcode(let barcode) = item, let text = barcode.payloadStringValue,
                  let action = handler(text) else { continue }
            finish(action)
            return
        }
    }

    func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
        cameraUnavailable()
    }

    @objc private func cancel() { finish() }

    private func finish(_ completion: (() -> Void)? = nil) {
        guard !finished else { return }
        finished = true
        if cameraEnabled { scanner.stopScanning() }
        if wifiOnly, let nav = navigationController, nav.viewControllers.first !== self {
            guard nav.topViewController === self else { return }
            nav.popViewController(animated: true)
            if let transition = nav.transitionCoordinator {
                transition.animate(alongsideTransition: nil) { context in
                    if !context.isCancelled { completion?() }
                }
            } else {
                completion?()
            }
            return
        }
        dismiss(animated: true, completion: completion)
    }
}
#endif

private final class NiuSetupProgressController: UIViewController {
    var onStop: (() -> Void)?
    var message = "" { didSet { detail.text = message } }
    var readingAddress = false { didSet { refreshSteps() } }
    private let detail = UILabel()
    private let steps = UIStackView()
    private let heading = UILabel()
    private let recheck = UIButton(type: .system)
    private let stop = UIButton(type: .system)
    private var onRecheck: (() -> Void)?

    // Both the button and the timer wake the same serial join task. Only its
    // owner can validate the route and start projection; neither starts a new join.
    func waitForManualCheck(ssid: String, reason: String) async -> Bool? {
        loadViewIfNeeded()
        heading.text = CWL("手动连接仪表 Wi-Fi")
        steps.isHidden = true
        message = reason + "\n\n" + CWL("在「设置 → 无线局域网」中加入「{1}」。看到蓝勾后返回 App，将自动检测并继续。显示「无互联网连接」也可以。", [ssid])
        stop.configuration?.title = CWL("取消")
        recheck.isHidden = false
        recheck.isEnabled = true
        let events = AsyncStream<Bool> { continuation in
            self.onRecheck = {
                continuation.yield(true)
                continuation.finish()
            }
            let timer = Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                continuation.yield(false)
                continuation.finish()
            }
            continuation.onTermination = { _ in timer.cancel() }
        }
        defer { onRecheck = nil; recheck.isEnabled = false }
        for await tapped in events { return Task.isCancelled ? nil : tapped }
        return nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.52)
        let card = UIStackView()
        card.axis = .vertical
        card.spacing = 16
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 26
        card.layer.cornerCurve = .continuous
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = .init(top: 24, leading: 22, bottom: 20, trailing: 22)
        let icon = UIImageView(image: UIImage(systemName: "wifi", withConfiguration:
            UIImage.SymbolConfiguration(pointSize: 21, weight: .semibold)))
        icon.contentMode = .center
        icon.tintColor = .systemBlue
        icon.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.14)
        icon.layer.cornerRadius = 14
        icon.widthAnchor.constraint(equalToConstant: 46).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 46).isActive = true
        let title = heading
        title.font = .preferredFont(forTextStyle: .headline)
        title.adjustsFontForContentSizeCategory = true
        title.text = CWL("车辆 Wi-Fi 配网")
        title.numberOfLines = 0
        let header = UIStackView(arrangedSubviews: [icon, title])
        header.alignment = .center
        header.spacing = 14
        card.addArrangedSubview(header)
        steps.axis = .vertical
        steps.spacing = 12
        card.addArrangedSubview(steps)
        refreshSteps()
        detail.textColor = .secondaryLabel
        detail.font = .preferredFont(forTextStyle: .subheadline)
        detail.adjustsFontForContentSizeCategory = true
        detail.numberOfLines = 0
        card.addArrangedSubview(detail)
        var primary = UIButton.Configuration.filled()
        primary.title = CWL("立即检测")
        primary.cornerStyle = .large
        recheck.configuration = primary
        recheck.isHidden = true
        let tapHeight = recheck.heightAnchor.constraint(greaterThanOrEqualToConstant: 48)
        tapHeight.priority = .defaultHigh
        tapHeight.isActive = true
        recheck.addAction(UIAction { [weak self] _ in
            self?.recheck.isEnabled = false
            self?.onRecheck?()
        }, for: .touchUpInside)
        card.addArrangedSubview(recheck)
        var config = UIButton.Configuration.tinted()
        config.title = CWL("停止等待")
        config.cornerStyle = .large
        config.baseForegroundColor = .label
        config.baseBackgroundColor = .systemGray
        stop.configuration = config
        stop.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        stop.addAction(UIAction { [weak self] _ in self?.cancelWaiting() }, for: .touchUpInside)
        card.addArrangedSubview(stop)

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        card.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(card)
        let guide = scroll.contentLayoutGuide
        let safe = view.safeAreaLayoutGuide
        let fit = scroll.heightAnchor.constraint(equalTo: card.heightAnchor)
        fit.priority = .defaultHigh
        let width = scroll.widthAnchor.constraint(equalToConstant: 344)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            scroll.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
            scroll.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -40), width,
            scroll.heightAnchor.constraint(lessThanOrEqualTo: safe.heightAnchor, constant: -24), fit,
            card.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            card.topAnchor.constraint(equalTo: guide.topAnchor), card.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            card.leadingAnchor.constraint(equalTo: guide.leadingAnchor), card.trailingAnchor.constraint(equalTo: guide.trailingAnchor)
        ])
    }

    private func refreshSteps() {
        steps.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let active = readingAddress ? 2 : 1
        let labels = [CWL("车辆已授权"), readingAddress ? CWL("已提交配网请求") : CWL("正在确认配网请求"),
                      readingAddress ? CWL("正在获取仪表 IP") : CWL("获取仪表 IP")]
        for (index, text) in labels.enumerated() {
            let indicator: UIView
            if index == active {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.color = .systemBlue
                spinner.startAnimating()
                indicator = spinner
            } else {
                let mark = UIImageView(image: UIImage(systemName: index < active ? "checkmark.circle.fill" : "circle",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 18)))
                mark.tintColor = index < active ? .systemGreen : .tertiaryLabel
                mark.contentMode = .center
                indicator = mark
            }
            indicator.widthAnchor.constraint(equalToConstant: 24).isActive = true
            let label = UILabel()
            label.font = .preferredFont(forTextStyle: index == active ? .headline : .subheadline)
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            label.textColor = index == active ? .systemBlue : .secondaryLabel
            label.text = text
            let row = UIStackView(arrangedSubviews: [indicator, label])
            row.alignment = .center
            row.spacing = 10
            steps.addArrangedSubview(row)
        }
    }

    private func cancelWaiting() {
        guard let stop = onStop else { return }
        onStop = nil
        dismiss(animated: false)
        stop()
    }

    override func accessibilityPerformEscape() -> Bool {
        cancelWaiting()
        return true
    }
}
