import UIKit
import CryptoKit
enum NiuLaunchTriggerKind: String, Codable, CaseIterable {
    case bluetooth
    case instrumentWiFi
    case either
}

/// Local, non-secret snapshot used to start one vehicle after checking the current bindings.
/// Fingerprints are one-way SHA-256 values; no credentials, passwords, digests or SSIDs-as-secrets
/// are exposed to Shortcuts or written to logs.
struct NiuLaunchProfile: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    var vehicleLabel: String
    var vehicleFingerprint: String
    var modelLabel: String
    var modelFingerprint: String
    var bleLabel: String?
    var bleFingerprint: String?
    var ssid: String?
    var linkModeRaw: Int
    var dashboardAP: Bool
    var outputIsBLE: Bool
    var sourceRaw: String
    var trigger: NiuLaunchTriggerKind
    var updatedAt: Date
}

enum NiuLaunchFingerprint {
    static func make(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

enum NiuLaunchProfileStore {
    static let listKey = "niu.launch.profiles.v1"

    static func validName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.utf16.count <= 64 &&
            !trimmed.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    static func load(defaults: UserDefaults = .standard) -> [NiuLaunchProfile] {
        guard let data = defaults.data(forKey: listKey),
              let decoded = try? JSONDecoder().decode([NiuLaunchProfile].self, from: data) else { return [] }
        var seen = Set<UUID>()
        return decoded.filter { profile in
            seen.insert(profile.id).inserted && validName(profile.name)
        }
    }

    static func save(_ profiles: [NiuLaunchProfile], defaults: UserDefaults = .standard) {
        if profiles.isEmpty {
            defaults.removeObject(forKey: listKey)
        } else if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: listKey)
        }
    }

    static func upsert(_ profile: NiuLaunchProfile, defaults: UserDefaults = .standard) {
        var values = load(defaults: defaults)
        if let index = values.firstIndex(where: { $0.id == profile.id }) {
            values[index] = profile
        } else {
            values.append(profile)
        }
        save(values, defaults: defaults)
    }

    static func remove(id: UUID, defaults: UserDefaults = .standard) {
        save(load(defaults: defaults).filter { $0.id != id }, defaults: defaults)
    }

    static func profile(id: UUID, defaults: UserDefaults = .standard) -> NiuLaunchProfile? {
        load(defaults: defaults).first { $0.id == id }
    }

    /// Keeps user-entered names readable while never using a name as an identifier.
    static func uniqueName(base: String, excluding id: UUID? = nil, defaults: UserDefaults = .standard) -> String? {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validName(trimmed) else { return nil }
        let used = Set(load(defaults: defaults).filter { $0.id != id }
            .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        if !used.contains(trimmed.lowercased()) { return trimmed }
        var index = 2
        while true {
            let suffix = " \(index)"
            var stem = trimmed
            while stem.utf16.count + suffix.utf16.count > 64, !stem.isEmpty { stem.removeLast() }
            let candidate = stem.trimmingCharacters(in: .whitespacesAndNewlines) + suffix
            if !used.contains(candidate.lowercased()) { return candidate }
            index += 1
        }
    }
}

#if !targetEnvironment(macCatalyst)
import AppIntents

@available(iOS 16.0, *)
struct StartLocalCarPlayIntent: AppIntent {
    static let title: LocalizedStringResource = "启动本机 CarPlay"
    static let openAppWhenRun = true
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }

    @MainActor
    func perform() async throws -> some IntentResult {
        try CarPlayControlAction.start.route()
        return .result()
    }
}

@available(iOS 16.0, *)
struct StopCarPlayIntent: AppIntent {
    static let title: LocalizedStringResource = "停止 CarPlay"
    static let openAppWhenRun = true
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }

    @MainActor
    func perform() async throws -> some IntentResult {
        try CarPlayControlAction.stop.route()
        return .result()
    }
}

@available(iOS 16.0, *)
struct NiuLaunchProfileEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "启动配置"
    static var defaultQuery = NiuLaunchProfileQuery()

    let id: UUID
    let name: String
    let vehicleLabel: String
    let modelLabel: String

    init(_ profile: NiuLaunchProfile) {
        id = profile.id
        name = profile.name
        vehicleLabel = profile.vehicleLabel
        modelLabel = profile.modelLabel
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(vehicleLabel) · \(modelLabel)",
                              image: .init(named: "niu_nxt_hyper", isTemplate: true))
    }
}

@available(iOS 16.0, *)
struct NiuLaunchProfileQuery: EntityQuery {
    func entities(for identifiers: [UUID]) async throws -> [NiuLaunchProfileEntity] {
        let wanted = Set(identifiers)
        return NiuLaunchProfileStore.load()
            .filter { wanted.contains($0.id) }
            .map(NiuLaunchProfileEntity.init)
    }

    func suggestedEntities() async throws -> [NiuLaunchProfileEntity] {
        NiuLaunchProfileStore.load().map(NiuLaunchProfileEntity.init)
    }

    func defaultResult() async -> NiuLaunchProfileEntity? { nil }
}

/// Starts exactly one saved vehicle profile. The receiver re-checks active-scene bindings;
/// missing or changed profiles never fall back to another vehicle or to the ordinary start toggle.
@available(iOS 16.0, *)
struct StartNiuProjectionByProfileIntent: AppIntent {
    static let title: LocalizedStringResource = "按车辆启动投屏"
    static let description = IntentDescription("按已保存的启动配置启动指定小牛车辆的投屏；启动前校验当前车辆、车型、蓝牙、Wi-Fi 与画面来源。")
    static let openAppWhenRun = true
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }
    @Parameter(title: "启动配置") var profile: NiuLaunchProfileEntity

    static var parameterSummary: some ParameterSummary {
        Summary("按车辆启动投屏 \(\.$profile)")
    }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        SceneDelegate.routeProjection(.niuLaunch(profile.id))
        return .result()
    }
}

@available(iOS 16.0, *)
enum CarPlayControlAction: String, AppEnum {
    case start, stop
    @MainActor static var handle: ((CarPlayControlAction) -> Void)?

    @MainActor func route() throws {
        guard let handle = Self.handle else {
            NSLog("[CarWithin] CarPlay foreground route unavailable")
            throw CocoaError(.executableNotLoadable)
        }
        handle(self)
    }

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "CarPlay"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .start: .init(title: "启动 CarPlay", image: .init(systemName: "play.circle.fill")),
        .stop: .init(title: "停止 CarPlay", image: .init(systemName: "stop.circle.fill"))
    ]
}

// Keep previously saved parameterized Shortcuts working.
@available(iOS 18.0, *)
struct CarPlayControlIntent: OpenIntent {
    static let title: LocalizedStringResource = "控制本机 CarPlay"
    static let openAppWhenRun = true
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }
    @Parameter(title: "操作") var target: CarPlayControlAction

    init() {}
    init(_ action: CarPlayControlAction) { target = action }

    @MainActor
    func perform() async throws -> some IntentResult {
        try target.route()
        return .result()
    }
}

@available(iOS 16.0, *)
struct OpenCarWithinIntent: AppIntent {
    static let title: LocalizedStringResource = "打开 CarWithin"
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        // Shortcuts brings the app forward. Projection follows its own settings.
        .result()
    }
}

@available(iOS 16.0, *)
struct GetNiuPowerStateIntent: AppIntent {
    static let title: LocalizedStringResource = "获取小牛上电状态"
    static let description = IntentDescription("只读查询当前已登录并选择的小牛车辆最新上电状态，返回已上电、已断电或未知；不会启动投屏或操作车辆。")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let state = await NiuKqiCloud.fetchCurrentPowerState()
        let value: String
        switch state {
        case .poweredOn:
            value = String(localized: "已上电")
        case .poweredOff:
            value = String(localized: "已断电")
        case .unknown:
            value = String(localized: "未知")
        }
        return .result(value: value)
    }
}

@available(iOS 16.0, *)
struct CarWithinShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartLocalCarPlayIntent(), phrases: [
            "\(.applicationName) 启动本机 CarPlay"
        ], shortTitle: "启动本机 CarPlay", systemImageName: "play.fill")
        AppShortcut(intent: StopCarPlayIntent(), phrases: [
            "\(.applicationName) 停止 CarPlay"
        ], shortTitle: "停止 CarPlay", systemImageName: "stop.fill")
        AppShortcut(intent: StartNiuProjectionByProfileIntent(), phrases: [
            "\(.applicationName) 按车辆启动投屏"
        ], shortTitle: "按车辆启动投屏", systemImageName: "scooter")
        AppShortcut(intent: GetNiuPowerStateIntent(), phrases: [
            "\(.applicationName) 获取小牛上电状态"
        ], shortTitle: "获取小牛上电状态", systemImageName: "bolt.car.fill")
    }
}
#endif

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    override init() {
        super.init()
        #if os(iOS) && !targetEnvironment(macCatalyst)
        // Install before scene creation. SceneDelegate queues cold-launch requests.
        CarPlayControlAction.handle = { action in
            LocalDiagnosticLog.append("\(Date()) [快捷指令] 主 App 收到 \(action.rawValue)")
            switch action {
            case .start: SceneDelegate.routeProjection(.start)
            case .stop: SceneDelegate.routeProjection(.stop)
            }
        }
        #endif
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Receiver", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private weak var receiverController: ReceiverViewController?
    private static var pendingProjection: ReceiverViewController.ProjectionCommand?

    static func routeProjection(_ command: ReceiverViewController.ProjectionCommand) {
        // An intent can execute while Shortcuts is bringing the single main scene forward.
        let receiver = UIApplication.shared.connectedScenes.compactMap {
            ($0.delegate as? SceneDelegate)?.receiverController
        }.first
        if let receiver {
            receiver.handleProjectionCommand(command)
        } else {
            pendingProjection = command
        }
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let controller = ReceiverViewController()
        receiverController = controller
        let navigation = UINavigationController(rootViewController: controller)
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.titleTextAttributes = [.foregroundColor: UIColor.label]
        navigation.navigationBar.standardAppearance = appearance
        navigation.navigationBar.scrollEdgeAppearance = appearance
        navigation.navigationBar.tintColor = .systemBlue
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        self.window = window
        if let command = Self.pendingProjection {
            Self.pendingProjection = nil
            controller.handleProjectionCommand(command)
        }
        if let url = connectionOptions.urlContexts.first?.url { controller.handleProjectionURL(url) }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        receiverController?.runPendingProjectionCommand()
        receiverController?.startNiuOnFirstActivation()
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url { receiverController?.handleProjectionURL(url) }
    }
}
