import UIKit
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
struct CarWithinShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartLocalCarPlayIntent(), phrases: [
            "\(.applicationName) 启动本机 CarPlay"
        ], shortTitle: "启动本机 CarPlay", systemImageName: "play.fill")
        AppShortcut(intent: StopCarPlayIntent(), phrases: [
            "\(.applicationName) 停止 CarPlay"
        ], shortTitle: "停止 CarPlay", systemImageName: "stop.fill")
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
