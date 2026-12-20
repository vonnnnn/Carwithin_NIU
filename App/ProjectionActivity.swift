#if os(iOS) && !targetEnvironment(macCatalyst)
import ActivityKit
import AppIntents
import Foundation

// Both targets need the same OpenIntent metadata. Only the foreground app
// installs the receiver route, without relying on a shared App Group.
@available(iOS 18.0, *)
enum CarPlayControlAction: String, AppEnum {
    case start, stop

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "CarPlay"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .start: "启动 CarPlay", .stop: "停止 CarPlay"
    ]
}

@available(iOS 18.0, *)
struct CarPlayControlIntent: OpenIntent {
    static let title: LocalizedStringResource = "控制本机 CarPlay"
    static let openAppWhenRun = true
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresAuthentication }
    @Parameter(title: "操作") var target: CarPlayControlAction
    @MainActor static var handle: ((CarPlayControlAction) -> Void)?

    init() {}
    init(_ action: CarPlayControlAction) { target = action }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let handle = Self.handle else { throw CocoaError(.executableNotLoadable) }
        handle(target)
        return .result()
    }
}

@available(iOS 16.2, *)
struct ProjectionActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var phase: Phase
        var battery: [String] = []
        var showsBattery = false
    }

    enum Phase: String, Codable, Hashable {
        case connecting, video, reconnecting, battery

        var symbol: String {
            switch self {
            case .battery: "battery.50"
            case .connecting: "wifi"
            case .video: "car.side.fill"
            case .reconnecting: "arrow.clockwise"
            }
        }
    }

    let output: String
    let startedAt: Date
}
/// The app and its extension may share one short-lived still via a signed
/// App Group. The launcher itself never requires access to shared storage.
enum ProjectionPreviewStore {
    static let kind = "CarWithinLocalProjection"
    static let launchURL = URL(string: "carwithin-niu://projection")!
    static let lifetime: TimeInterval = 300

    struct Snapshot: Codable {
        let date: Date
        let jpeg: Data
    }

    private static var file: URL? {
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        let suffix = ".ProjectionWidget"
        let base = id.hasSuffix(suffix) ? String(id.dropLast(suffix.count)) : id
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.\(base).projection")?
            .appendingPathComponent("carplay-preview.plist")
    }

    static var available: Bool { file != nil }

    static func read(now: Date) -> Snapshot? {
        guard let file, let data = try? Data(contentsOf: file),
              let shot = try? PropertyListDecoder().decode(Snapshot.self, from: data) else { return nil }
        let age = now.timeIntervalSince(shot.date)
        guard age >= 0, age < lifetime else { return nil }
        return shot
    }

    @discardableResult static func save(_ jpeg: Data) -> Bool {
        guard var file, !jpeg.isEmpty, jpeg.count <= 512 * 1024 else { return false }
        do {
            let data = try PropertyListEncoder().encode(Snapshot(date: Date(), jpeg: jpeg))
            try data.write(to: file, options: [.atomic, .completeFileProtection])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try file.setResourceValues(values)
            return true
        } catch {
            try? FileManager.default.removeItem(at: file)
            return false
        }
    }

    static func clear() {
        if let file { try? FileManager.default.removeItem(at: file) }
    }
}
#endif
