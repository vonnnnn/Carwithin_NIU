import CoreFoundation
import CoreGraphics
import CoreText
import CoreVideo
import CryptoKit
import Darwin
import Foundation

/// Shared localization for code compiled into both the app and the broadcast extension.
/// The extension has no localization resources of its own, so it reads the host app bundle.
private let niuCoreLocalizationBundle: Bundle = {
    let own = Bundle.main
    if own.bundleURL.pathExtension == "appex" {
        let parentURL = own.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        if let app = Bundle(url: parentURL) { return app }
    }
    return own
}()

private let niuCoreArgumentPattern = try! NSRegularExpression(pattern: #"\{([0-9]+)\}"#)

func NiuCL(_ key: String, _ arguments: [String] = []) -> String {
    let format = niuCoreLocalizationBundle.localizedString(forKey: key, value: key, table: nil)
    guard !arguments.isEmpty else { return format }
    var result = format
    for match in niuCoreArgumentPattern.matches(in: format, range: NSRange(format.startIndex..., in: format)).reversed() {
        guard let range = Range(match.range(at: 1), in: format),
              let index = Int(format[range]), arguments.indices.contains(index - 1),
              let whole = Range(match.range, in: result) else { continue }
        result.replaceSubrange(whole, with: arguments[index - 1])
    }
    return result
}

/// Static raster pixels (AMap and day street basemap tiles). Invert neutral tones, keeping near-white streets
/// brighter than the warm land fill. Preserve hue cues for water, parks and roads.
enum NiuAmapNightPalette {
    static func rgb(_ r: Int, _ g: Int, _ b: Int) -> Int {
        let y = (54 * r + 183 * g + 19 * b) >> 8
        let spread = max(r, g, b) - min(r, g, b)
        if spread >= 18 {
            if b > r && b >= g { return 0x103B59 }
            if g > r && g > b { return 0x163C3B }
            if r > b && r >= g { return 0xA3855F }
        }
        // Keep fractional coverage of pale road edges. Map the warm land
        // floor (242) through white to the same 0...128 night contrast.
        let street = (max(0, min(r, g, b) - 242) * 128 + 6) / 13
        // Lift antialiased label edges before scaling, keeping the land and black endpoints.
        let light = max(street, min(192, max(0, 232 - y) * 2))
        return ((23 + light) << 16) | ((35 + light) << 8) | (50 + light)
    }
}

/// One pass over an opaque RGBX static map, before rotating and drawing overlays.
/// Blend only pixels at a stair step, where both horizontal and vertical
/// neighbours change. Preserve flat fills, straight lines and thin stroke centres.
enum NiuAmapRoadEdges {
    static func smooth(_ pixels: UnsafeMutableBufferPointer<UInt8>, width: Int, height: Int,
                       rowBytes: Int, night: Bool) {
        guard width >= 3, height >= 3, rowBytes / 4 >= width,
              pixels.count / rowBytes >= height, let base = pixels.baseAddress else { return }
        let threshold = night ? 18 : 4
        let lower = night ? 30 : 202
        let upper = night ? 170 : 255
        // Keep two original scanlines so no output pixel becomes an input.
        var above = Array(pixels.prefix(rowBytes))
        var row = above
        for y in 1..<(height - 1) {
            let output = base.advanced(by: y * rowBytes)
            row.withUnsafeMutableBufferPointer {
                $0.baseAddress!.update(from: output, count: rowBytes)
            }
            for i in stride(from: 4, to: (width - 1) * 4, by: 4) {
                let center = Int(row[i + 1])
                guard center >= lower, center <= upper else { continue }
                let left = Int(row[i - 3]), right = Int(row[i + 5])
                guard abs(right - left) >= threshold else { continue }
                let top = Int(above[i + 1]), bottom = Int(output[rowBytes + i + 1])
                guard abs(bottom - top) >= threshold,
                      min(left, right, top, bottom) >= lower,
                      max(left, right, top, bottom) <= upper else { continue }
                for j in i..<(i + 3) {
                    let sum = Int(row[j - 4]) + Int(row[j + 4]) + Int(above[j]) + Int(output[rowBytes + j])
                    output[j] = UInt8((4 * Int(row[j]) + sum + 4) / 8)
                }
            }
            swap(&above, &row)
        }
    }
}

// MARK: - 来源选择（CarPlay 默认 + 地图与骑行仪表）

/// 小牛 Wi-Fi / 蓝牙投屏共用的画面来源。`.carPlay` 保持原有行为不变。
enum NiuProjectionSourceMode: String, CaseIterable, Sendable {
    case carPlay
    case liveMap
    case rideDashboard

    var title: String { shortTitle }

    var shortTitle: String {
        switch self {
        case .carPlay: return "CarPlay"
        case .liveMap: return NiuCL("地图")
        case .rideDashboard: return NiuCL("仪表")
        }
    }

    var startButtonTitle: String {
        switch self {
        case .carPlay: return NiuCL("启动本机 CarPlay")
        case .liveMap: return NiuCL("启动地图")
        case .rideDashboard: return NiuCL("启动仪表")
        }
    }

    var detail: String {
        switch self {
        case .carPlay:
            return NiuCL("沿用现有 CarPlay 画面与连接流程。")
        case .liveMap:
            return NiuCL("使用真实定位与可选骑行路线，支持备选路线、简单步骤、可选语音和偏航自动重算（可关闭）；不提供车道级指引，可选 Apple 或高德 Web 服务路线。")
        case .rideDashboard:
            return NiuCL("真实 GPS 骑行仪表：速度、时长、里程与定位状态，可选 BMS 或云端电量/续航及 Open-Meteo 本地天气，不虚构数据。")
        }
    }

    var symbolName: String {
        switch self {
        case .carPlay: return "car.fill"
        case .liveMap: return "map.fill"
        case .rideDashboard: return "speedometer"
        }
    }

    var isIndependent: Bool { self != .carPlay }
}

/// Read the persisted source only on the first eligible activation. A skipped launch
/// is final too: returning from an authorization sheet must not trigger a second start.
struct NiuColdStart {
    static let preferenceKey = "niu.launchAutoStart"
    private(set) var pending = true

    mutating func cancel() { pending = false }

    mutating func consume(niuOutput: Bool, localMode: Bool, ready: Bool,
                          defaults: UserDefaults = .standard) -> NiuProjectionSourceMode? {
        guard pending else { return nil }
        pending = false
        guard defaults.bool(forKey: Self.preferenceKey), niuOutput, localMode, ready else { return nil }
        return NiuIndependentSettings.sourceMode(defaults: defaults)
    }
}

enum NiuIndependentSettings {
    static let sourceModeKey = "niu.projection.sourceMode.v1"
    static let appGroupID = "group.com.luojuly.SameDeviceCarPlayPoC"
    static let appGroupInfoKey = "NiuAppGroupIdentifier"

    // Re-signers may update ALTAppGroups and the profiles but leave NiuAppGroupIdentifier intact.
    // These are hints only. Both processes still have to open their own entitled container.
    static func groupCandidates(declared: String, appID: String, alternatives: [String],
                                appGroups: [String], extensionGroups: [String]) -> [String] {
        let base = "group." + appID
        let known = [declared, base]
        let both = Set(appGroups).intersection(extensionGroups)
        let matching = both.filter { group in
            !group.contains(".projection.") && !group.hasSuffix(".projection") &&
                known.contains { !$0.isEmpty && $0 != "group." && group.hasPrefix($0 + ".") }
        }
        let allowed = [appGroups, extensionGroups].map { Set($0.filter { !$0.contains("*") }) }
        var result = [String]()
        for name in known + alternatives.sorted() + matching.sorted() {
            guard name.hasPrefix("group."), name.count > 6, !name.contains(".."),
                  name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || $0 == 45 || $0 == 46 }),
                  allowed.allSatisfy({ $0.isEmpty || $0.contains(name) }),
                  !result.contains(name) else { continue }
            result.append(name)
        }
        return result
    }

    private static func profileGroups(_ bundle: Bundle) -> [String] {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let bytes = try? Data(contentsOf: url, options: .mappedIfSafe), bytes.count < 4_000_000,
              let start = bytes.range(of: Data("<plist".utf8))?.lowerBound,
              let end = bytes.range(of: Data("</plist>".utf8), in: start..<bytes.endIndex)?.upperBound,
              let profile = try? PropertyListSerialization.propertyList(from: bytes.subdata(in: start..<end),
                  options: [], format: nil) as? [String: Any],
              let entitlements = profile["Entitlements"] as? [String: Any] else { return [] }
        return entitlements["com.apple.security.application-groups"] as? [String] ?? []
    }

    private static let resolvedGroup: String? = {
        let own = Bundle.main
        let isExtension = own.bundleURL.pathExtension == "appex"
        let parentURL = own.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let app = isExtension ? (Bundle(url: parentURL) ?? own) : own
        let ext: Bundle?
        if isExtension {
            ext = own
        } else if let plugins = app.builtInPlugInsURL,
                  let urls = try? FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) {
            ext = urls.compactMap { Bundle(url: $0) }.first { bundle in
                let info = bundle.infoDictionary?["NSExtension"] as? [String: Any]
                return info?["NSExtensionPointIdentifier"] as? String == "com.apple.broadcast-services-upload"
            }
        } else { ext = nil }
        let declared = (app.infoDictionary?[appGroupInfoKey] as? String)?.nonEmpty ?? appGroupID
        let appAliases = app.infoDictionary?["ALTAppGroups"] as? [String] ?? []
        let extAliases = ext?.infoDictionary?["ALTAppGroups"] as? [String] ?? []
        let aliases = Set(appAliases + extAliases).filter { value in
            value.hasPrefix(declared + ".") ||
                (appAliases.count == 1 && extAliases == appAliases && value != "group." + (app.bundleIdentifier ?? "") + ".projection")
        }
        let candidates = groupCandidates(declared: declared, appID: app.bundleIdentifier ?? "",
            alternatives: Array(aliases), appGroups: profileGroups(app), extensionGroups: ext.map(profileGroups) ?? [])
        return candidates.first { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil }
    }()

    static func appGroupIdentifier(bundle: Bundle = .main) -> String {
        if bundle == Bundle.main { return resolvedGroup ?? "" }
        return (bundle.object(forInfoDictionaryKey: appGroupInfoKey) as? String)?.nonEmpty ?? appGroupID
    }

    static func sourceMode(defaults: UserDefaults = .standard) -> NiuProjectionSourceMode {
        guard let raw = defaults.string(forKey: sourceModeKey),
              let mode = NiuProjectionSourceMode(rawValue: raw) else { return .carPlay }
        return mode
    }

    static func setSourceMode(_ mode: NiuProjectionSourceMode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: sourceModeKey)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: - 独立投屏预览比例（纯几何）

enum NiuPreviewGeometry {
    /// ReplayKit fits the oriented screen into the encoder. Round inward to omit padding only.
    static func screenContent(source: CGSize, output: CGSize) -> CGRect {
        let full = CGRect(origin: .zero, size: output)
        guard aspectRatio(for: source) != nil, aspectRatio(for: output) != nil else { return full }
        let fit = min(output.width / source.width, output.height / source.height)
        let x = max(0, ceil((output.width - source.width * fit) / 2 - 0.0001))
        let y = max(0, ceil((output.height - source.height * fit) / 2 - 0.0001))
        let visible = full.insetBy(dx: x, dy: y)
        return visible.isEmpty ? full : visible
    }

    /// The inline viewport shows just the unit crop. Touch coordinates use this same full frame.
    static func sourceFrame(in bounds: CGRect, unitCrop: CGRect?) -> CGRect {
        guard let crop = unitCrop, !bounds.isEmpty, crop.width > 0, crop.height > 0 else { return bounds }
        let width = bounds.width / crop.width
        let height = bounds.height / crop.height
        return CGRect(x: bounds.minX - crop.minX * width, y: bounds.minY - crop.minY * height,
                      width: width, height: height)
    }

    static func aspectRatio(width: CGFloat, height: CGFloat) -> CGFloat? {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let ratio = width / height
        guard ratio.isFinite, ratio > 0 else { return nil }
        return ratio
    }

    static func aspectRatio(for size: CGSize) -> CGFloat? {
        aspectRatio(width: size.width, height: size.height)
    }

    static func height(forWidth width: CGFloat, aspectRatio ratio: CGFloat) -> CGFloat? {
        guard width.isFinite, width >= 0, ratio.isFinite, ratio > 0 else { return nil }
        return width / ratio
    }
}

// MARK: - 实时骑行数据（纯逻辑，无持久化）

struct NiuLocationFix: Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    var timestamp: TimeInterval
    var speedMetersPerSecond: Double?
    var horizontalAccuracy: Double?

    init(latitude: Double, longitude: Double, timestamp: TimeInterval,
         speedMetersPerSecond: Double? = nil, horizontalAccuracy: Double? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.timestamp = timestamp
        self.speedMetersPerSecond = speedMetersPerSecond
        self.horizontalAccuracy = horizontalAccuracy
    }
}

struct NiuRideSnapshot: Equatable, Sendable {
    let speedKmh: Double?
    let elapsed: TimeInterval
    let distanceMeters: Double
    let accuracyMeters: Double?
    let hasFix: Bool
    let signalLost: Bool
    let lastFixAge: TimeInterval?

    var displaySpeed: String {
        guard let speedKmh, speedKmh.isFinite, speedKmh >= 0 else { return "--" }
        return String(format: "%.0f", speedKmh)
    }

    var displayElapsed: String {
        let total = max(0, Int(elapsed.rounded(.down)))
        let minutes = total / 60
        let seconds = total % 60
        if minutes >= 60 {
            return String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    var displayDistanceKm: String {
        guard distanceMeters.isFinite, distanceMeters >= 0 else { return "0.00" }
        return String(format: "%.2f", distanceMeters / 1000)
    }

    var displayAccuracy: String {
        guard let accuracyMeters, accuracyMeters.isFinite, accuracyMeters >= 0 else { return "—" }
        return String(format: "±%.0f m", accuracyMeters)
    }
}

/// Cached coordinates are for drawing only. They must not enter tracking or navigation.
enum NiuMapLocationPolicy {
    static let maximumCacheAge: TimeInterval = 24 * 60 * 60

    static func usable(age: TimeInterval, accuracy: Double, cached: Bool) -> Bool {
        age.isFinite && age >= -1 && age <= (cached ? maximumCacheAge : NiuRideTracker.signalTimeout) &&
            accuracy.isFinite && accuracy >= 0 && accuracy <= NiuRideTracker.distanceAccuracyLimitMeters
    }

    static func plausibleMovement(distance: Double, elapsed: TimeInterval,
                                  accuracy: Double, previousAccuracy: Double) -> Bool {
        guard elapsed > 0, distance.isFinite, distance >= 0 else { return false }
        return elapsed > 15 || distance <= 40 * elapsed + accuracy + previousAccuracy
    }
}

/// 只使用真实 CoreLocation 样本；超时无更新明确标记信号丢失，不保留历史到磁盘。
final class NiuRideTracker {
    static let maximumAccuracyMeters = 100.0
    static let distanceAccuracyLimitMeters = 50.0
    static let maximumSpeedMetersPerSecond = 83.0
    static let signalTimeout: TimeInterval = 8.0
    static let staleSpeedTimeout: TimeInterval = 3.0

    private var startedAt: TimeInterval?
    private var lastAccepted: NiuLocationFix?
    private var distanceMeters = 0.0
    private var lastSpeedMetersPerSecond: Double?
    private var validFixCount = 0

    func start(at now: TimeInterval = Date().timeIntervalSince1970) {
        startedAt = now
        lastAccepted = nil
        distanceMeters = 0
        lastSpeedMetersPerSecond = nil
        validFixCount = 0
    }

    func reset() {
        startedAt = nil
        lastAccepted = nil
        distanceMeters = 0
        lastSpeedMetersPerSecond = nil
        validFixCount = 0
    }

    @discardableResult
    func update(_ fix: NiuLocationFix) -> NiuRideSnapshot {
        let now = max(fix.timestamp, startedAt ?? fix.timestamp)
        guard startedAt != nil else { return snapshot(at: now) }
        guard isFiniteCoordinate(fix.latitude, fix.longitude) else { return snapshot(at: now) }
        if let accuracy = fix.horizontalAccuracy,
           (!accuracy.isFinite || accuracy < 0 || accuracy > Self.maximumAccuracyMeters) {
            return snapshot(at: now)
        }
        if let previous = lastAccepted, fix.timestamp <= previous.timestamp { return snapshot(at: now) }
        if fix.timestamp - (startedAt ?? fix.timestamp) < -1 { return snapshot(at: now) }

        let previous = lastAccepted
        var movedMeters: Double?
        if let previous, let accuracy = fix.horizontalAccuracy, accuracy <= Self.distanceAccuracyLimitMeters {
            let dt = fix.timestamp - previous.timestamp
            if dt >= 0.2, dt <= 12 {
                let meters = Self.distanceMeters(from: previous, to: fix)
                if meters.isFinite, meters >= 0, meters <= Self.maximumSpeedMetersPerSecond * dt * 1.5 {
                    distanceMeters += meters
                    movedMeters = meters
                }
            }
        }

        let rawSpeed = fix.speedMetersPerSecond
        let validRawSpeed = rawSpeed.flatMap { value -> Double? in
            guard value.isFinite, value >= 0, value <= Self.maximumSpeedMetersPerSecond else { return nil }
            return value
        }
        let derivedSpeed: Double? = {
            guard validRawSpeed == nil, let movedMeters, let previous else { return nil }
            let dt = fix.timestamp - previous.timestamp
            guard dt >= 0.2, dt <= 12 else { return nil }
            let value = movedMeters / dt
            return value.isFinite && value >= 0 && value <= Self.maximumSpeedMetersPerSecond ? value : nil
        }()

        lastAccepted = fix
        lastSpeedMetersPerSecond = validRawSpeed ?? derivedSpeed
        validFixCount += 1
        return snapshot(at: fix.timestamp)
    }

    func snapshot(at now: TimeInterval = Date().timeIntervalSince1970) -> NiuRideSnapshot {
        guard let startedAt else {
            return NiuRideSnapshot(speedKmh: nil, elapsed: 0, distanceMeters: 0, accuracyMeters: nil,
                                   hasFix: false, signalLost: false, lastFixAge: nil)
        }
        let elapsed = max(0, now - startedAt)
        guard let lastAccepted else {
            return NiuRideSnapshot(speedKmh: nil, elapsed: elapsed, distanceMeters: distanceMeters,
                                   accuracyMeters: nil, hasFix: false, signalLost: false, lastFixAge: nil)
        }
        let age = max(0, now - lastAccepted.timestamp)
        let signalLost = age > Self.signalTimeout
        let speedFresh = age <= Self.staleSpeedTimeout
        let speedKmh = speedFresh ? lastSpeedMetersPerSecond.map { $0 * 3.6 } : nil
        return NiuRideSnapshot(speedKmh: speedKmh,
                               elapsed: elapsed,
                               distanceMeters: distanceMeters,
                               accuracyMeters: signalLost ? nil : lastAccepted.horizontalAccuracy,
                               hasFix: validFixCount > 0,
                               signalLost: signalLost,
                               lastFixAge: age)
    }

    private func isFiniteCoordinate(_ latitude: Double, _ longitude: Double) -> Bool {
        latitude.isFinite && longitude.isFinite && abs(latitude) <= 90 && abs(longitude) <= 180
    }

    private static func distanceMeters(from a: NiuLocationFix, to b: NiuLocationFix) -> Double {
        let earthRadius = 6_371_000.0
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLat = (b.latitude - a.latitude) * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let sinLat = sin(dLat / 2)
        let sinLon = sin(dLon / 2)
        let h = sinLat * sinLat + cos(lat1) * cos(lat2) * sinLon * sinLon
        return 2 * earthRadius * atan2(sqrt(max(0, h)), sqrt(max(0, 1 - h)))
    }
}

// MARK: - 地图范围（真实坐标，无默认地点）

struct NiuGeoPoint: Equatable, Sendable {
    let latitude: Double
    let longitude: Double
}

struct NiuFittedMapRegion: Equatable, Sendable {
    let center: NiuGeoPoint
    let latitudeDelta: Double
    let longitudeDelta: Double
}

enum NiuMapBounds {
    /// 至少包含当前点与终点/路线；单点时显示真实位置附近的小范围，而不是虚构地址。
    static func fitted(points: [NiuGeoPoint], aspectRatio: Double, padding: Double = 1.35) -> NiuFittedMapRegion? {
        let valid = points.filter {
            $0.latitude.isFinite && $0.longitude.isFinite &&
                abs($0.latitude) <= 90 && abs($0.longitude) <= 180
        }
        guard !valid.isEmpty else { return nil }
        let minLat = valid.map(\.latitude).min()!
        let maxLat = valid.map(\.latitude).max()!
        let minLon = valid.map(\.longitude).min()!
        let maxLon = valid.map(\.longitude).max()!
        let center = NiuGeoPoint(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2)
        let safeAspect = max(0.25, min(4, aspectRatio.isFinite ? aspectRatio : 1.5))
        let midLatRad = center.latitude * .pi / 180
        let lonScale = max(0.2, cos(midLatRad))
        var latDelta = max(0.006, (maxLat - minLat) * padding)
        var lonDelta = max(0.006 / lonScale, (maxLon - minLon) * padding)
        // 保证经纬范围匹配仪表目标宽高比（经度按纬度余弦折算）。
        let currentAspect = (lonDelta * lonScale) / latDelta
        if currentAspect < safeAspect {
            lonDelta = latDelta * safeAspect / lonScale
        } else if currentAspect > safeAspect {
            latDelta = lonDelta * lonScale / safeAspect
        }
        return NiuFittedMapRegion(center: center, latitudeDelta: latDelta, longitudeDelta: lonDelta)
    }
}

/// 独立地图刷新判定（纯逻辑）。显式刷新（新终点、路线成功、清除）在已授权且保留
/// 上次有效定位时，即使 GPS 已过期也允许请求完整快照，并按现有退避重试；
/// 普通跟随仍要求新鲜定位，过期后不伪造实时状态。
struct NiuMapRefreshInput: Equatable, Sendable {
    let hasAcceptedLocation: Bool
    let hasFix: Bool
    let signalLost: Bool
    let locationAuthorized: Bool
    let explicitRefreshPending: Bool
    let allowsStaleLocationRetry: Bool
    let snapshotInFlight: Bool
    let hasReusableSnapshot: Bool
    let throttleReady: Bool
    let backoffReady: Bool
}

enum NiuMapRefreshDecision: Equatable, Sendable {
    case idle
    case waitForBackoff
    case reuseCachedSnapshot
    case requestSnapshot
}

enum NiuMapRefreshPolicy {
    static func decide(_ input: NiuMapRefreshInput) -> NiuMapRefreshDecision {
        guard input.hasAcceptedLocation, input.locationAuthorized, !input.snapshotInFlight else {
            return .idle
        }
        let freshFix = input.hasFix && !input.signalLost
        guard freshFix || input.explicitRefreshPending || input.allowsStaleLocationRetry else { return .idle }
        guard input.backoffReady else { return .waitForBackoff }
        if input.explicitRefreshPending {
            return .requestSnapshot
        }
        if input.hasReusableSnapshot {
            return .reuseCachedSnapshot
        }
        guard input.throttleReady else { return .idle }
        return .requestSnapshot
    }
}

// MARK: - Apple 导航跟随快照策略与本地路线示意（纯逻辑）

enum NiuAppleSchematicReason: String, Equatable, Sendable {
    case background
    case waitingForSnapshot
    case snapshotUnavailable
}

enum NiuAppleMapPolicy {
    static let snapshotTimeout: TimeInterval = 2.0
    static let foregroundFollowingInitialTimeout: TimeInterval = 10.0
    static let foregroundFollowingRefreshTimeout: TimeInterval = 6.0
    static let initialSnapshotBackoff: TimeInterval = 2.0
    static let maximumSnapshotBackoff: TimeInterval = 15.0
    static let followingReuseDistanceMeters = 1.5
    static let overviewReuseDistanceMeters = 8.0
    static let maximumSnapshotMarkerDriftMeters = 35.0
    static let schematicVisibleMeters = 300.0

    static func reuseDistanceMeters(following: Bool) -> Double {
        following ? followingReuseDistanceMeters : overviewReuseDistanceMeters
    }

    static func followingSnapshotTimeout(hasDisplayedBasemap: Bool) -> TimeInterval {
        hasDisplayedBasemap ? foregroundFollowingRefreshTimeout : foregroundFollowingInitialTimeout
    }

    static func nextBackoff(current: TimeInterval) -> TimeInterval {
        let base = current.isFinite && current > 0 ? current : 0
        return min(maximumSnapshotBackoff, base == 0 ? initialSnapshotBackoff : base * 2)
    }

    static func isSnapshotStalled(startedAt: TimeInterval?, now: TimeInterval,
                                  timeout: TimeInterval = snapshotTimeout) -> Bool {
        guard let startedAt, startedAt.isFinite, now.isFinite,
              timeout.isFinite, timeout > 0 else { return false }
        return now - startedAt > timeout
    }

    static func isSnapshotCompletionStale(startedAt: TimeInterval?, now: TimeInterval,
                                          requestToLatestDistanceMeters: Double?,
                                          timeout: TimeInterval = snapshotTimeout) -> Bool {
        if isSnapshotStalled(startedAt: startedAt, now: now, timeout: timeout) { return true }
        if let distance = requestToLatestDistanceMeters {
            guard distance.isFinite, distance >= 0,
                  distance <= maximumSnapshotMarkerDriftMeters else { return true }
        }
        return false
    }
}

/// Bounded reuse policy for the last real Apple MapKit snapshot (never schematic/AMap):
/// only the same route/style/size/provider while foreground and authorized, within age/drift.
struct NiuAppleSnapshotCacheInput: Equatable, Sendable {
    let configMatches: Bool
    let locationAuthorized: Bool
    let isForeground: Bool
    let allowsBackgroundReuse: Bool
    let ageSeconds: TimeInterval
    let distanceMeters: Double

    init(configMatches: Bool, locationAuthorized: Bool, isForeground: Bool,
         allowsBackgroundReuse: Bool = false,
         ageSeconds: TimeInterval, distanceMeters: Double) {
        self.configMatches = configMatches
        self.locationAuthorized = locationAuthorized
        self.isForeground = isForeground
        self.allowsBackgroundReuse = allowsBackgroundReuse
        self.ageSeconds = ageSeconds
        self.distanceMeters = distanceMeters
    }
}

enum NiuAppleSnapshotCachePolicy {
    static let maximumAgeSeconds: TimeInterval = 180.0
    static let maximumReuseDistanceMeters: Double = 150.0

    static func canReuse(_ input: NiuAppleSnapshotCacheInput) -> Bool {
        guard input.configMatches, input.locationAuthorized,
              input.isForeground || input.allowsBackgroundReuse else { return false }
        guard input.ageSeconds.isFinite, input.ageSeconds >= 0,
              input.ageSeconds <= maximumAgeSeconds else { return false }
        guard input.distanceMeters.isFinite, input.distanceMeters >= 0,
              input.distanceMeters <= maximumReuseDistanceMeters else { return false }
        return true
    }
}

/// One foreground MapKit snapshot reused as a cropped basemap. The basemap, routes
/// and marker all share the snapshot's own `point(for:)` coordinates plus one
/// crop offset, so moving or turning cannot desynchronize the layers.
enum NiuAppleSnapshotGeometry {
    static let followingOverscan: CGFloat = 1.8
    static let overviewAlignedOverscan: CGFloat = 1.6

    static func cropOrigin(rider: CGPoint, imageSize: CGSize, outputSize: CGSize,
                           anchor: CGPoint) -> CGPoint? {
        guard rider.x.isFinite, rider.y.isFinite,
              anchor.x.isFinite, anchor.y.isFinite,
              imageSize.width.isFinite, imageSize.height.isFinite,
              outputSize.width.isFinite, outputSize.height.isFinite,
              imageSize.width > 0, imageSize.height > 0,
              outputSize.width > 0, outputSize.height > 0 else { return nil }
        let origin = CGPoint(x: anchor.x - rider.x, y: anchor.y - rider.y)
        guard origin.x <= 0, origin.y <= 0,
              origin.x + imageSize.width >= outputSize.width,
              origin.y + imageSize.height >= outputSize.height else { return nil }
        return origin
    }

    static func coverageMargin(rider: CGPoint, imageSize: CGSize, outputSize: CGSize,
                               anchor: CGPoint) -> CGFloat? {
        guard rider.x.isFinite, rider.y.isFinite,
              anchor.x.isFinite, anchor.y.isFinite,
              imageSize.width.isFinite, imageSize.height.isFinite,
              outputSize.width.isFinite, outputSize.height.isFinite,
              imageSize.width > 0, imageSize.height > 0,
              outputSize.width > 0, outputSize.height > 0 else { return nil }
        let origin = CGPoint(x: anchor.x - rider.x, y: anchor.y - rider.y)
        let left = -origin.x
        let top = -origin.y
        let right = origin.x + imageSize.width - outputSize.width
        let bottom = origin.y + imageSize.height - outputSize.height
        return min(left, top, right, bottom)
    }

    static func prefetchMarginPixels(outputSize: CGSize) -> CGFloat {
        let width = outputSize.width.isFinite && outputSize.width > 0 ? outputSize.width : 345
        let height = outputSize.height.isFinite && outputSize.height > 0 ? outputSize.height : 255
        return max(8, min(44, min(width, height) * 0.16))
    }

    static func needsPrefetch(cacheReusable: Bool, coverageMarginPixels: CGFloat?,
                              outputSize: CGSize) -> Bool {
        guard cacheReusable, let margin = coverageMarginPixels, margin.isFinite else { return true }
        return margin <= prefetchMarginPixels(outputSize: outputSize)
    }
}

/// Refresh ahead of the hard 180s/150m cache limits with the existing throttle,
/// so a geometrically valid snapshot never drops straight to schematic at the cap.
enum NiuAppleSnapshotPrefetchPolicy {
    static let ageHeadroomSeconds: TimeInterval = 15.0
    static let distanceHeadroomMeters: Double = 30.0
    static var refreshAgeSeconds: TimeInterval {
        NiuAppleSnapshotCachePolicy.maximumAgeSeconds - ageHeadroomSeconds
    }
    static var refreshDistanceMeters: Double {
        NiuAppleSnapshotCachePolicy.maximumReuseDistanceMeters - distanceHeadroomMeters
    }

    static func needsPrefetch(cacheReusable: Bool, coverageMarginPixels: CGFloat?, outputSize: CGSize,
                              ageSeconds: TimeInterval, distanceMeters: Double) -> Bool {
        if NiuAppleSnapshotGeometry.needsPrefetch(
            cacheReusable: cacheReusable, coverageMarginPixels: coverageMarginPixels, outputSize: outputSize) {
            return true
        }
        if ageSeconds.isFinite, ageSeconds >= refreshAgeSeconds { return true }
        if distanceMeters.isFinite, distanceMeters >= refreshDistanceMeters { return true }
        return false
    }
}

struct NiuAppleFollowingFallbackInput: Equatable, Sendable {
    let isFollowing: Bool
    let hasRoute: Bool
    let hasLocation: Bool
    let isBackgrounded: Bool
    let isApplicationActive: Bool
    let hasDisplayedBasemap: Bool
    let foregroundFreshSnapshotPending: Bool
    let snapshotInFlight: Bool
    let snapshotBackoffPending: Bool
}

enum NiuAppleFollowingMapMode: Equatable, Sendable {
    case idle
    case basemap
    case schematic(NiuAppleSchematicReason)
}

enum NiuAppleFollowingFallbackPolicy {
    static func decide(_ input: NiuAppleFollowingFallbackInput) -> NiuAppleFollowingMapMode {
        guard input.isFollowing, input.hasRoute, input.hasLocation else { return .idle }
        if input.hasDisplayedBasemap { return .basemap }
        if input.isBackgrounded { return .schematic(.background) }
        if input.foregroundFreshSnapshotPending { return .schematic(.waitingForSnapshot) }
        if input.snapshotInFlight || !input.isApplicationActive { return .schematic(.waitingForSnapshot) }
        if input.snapshotBackoffPending { return .schematic(.snapshotUnavailable) }
        return .schematic(.waitingForSnapshot)
    }
}

/// Apple 跟随本地路线示意投影：只把真实 WGS84 路线点按骑行者局部米坐标旋转到屏幕，
/// 不做任何 GCJ/高德转换或服务请求。
enum NiuAppleRouteSchematic {
    static func localOffsetMeters(from rider: NiuGeoPoint, to point: NiuGeoPoint) -> NiuMapProjectedPoint {
        let metersPerDegLat = NiuNavigationGeometry.metersPerDegreeLatitude
        let latRad = rider.latitude * .pi / 180
        let metersPerDegLon = metersPerDegLat * max(0.2, cos(latRad))
        let east = (point.longitude - rider.longitude) * metersPerDegLon
        let north = (point.latitude - rider.latitude) * metersPerDegLat
        return NiuMapProjectedPoint(x: east, y: -north)
    }

    static func followingAffine(rider: NiuGeoPoint, headingDegrees: Double, width: Double, height: Double,
                                visibleMeters: Double = NiuAppleMapPolicy.schematicVisibleMeters) -> NiuMapAffineTransform {
        let safeWidth = width.isFinite && width > 0 ? width : 345
        let safeHeight = height.isFinite && height > 0 ? height : 255
        let span = visibleMeters.isFinite && visibleMeters > 0
            ? max(64, visibleMeters) : NiuAppleMapPolicy.schematicVisibleMeters
        let anchor = NiuAmapStaticMapProjection.followingAnchor(width: safeWidth, height: safeHeight)
        let scale = safeHeight / span
        return NiuAmapStaticMapProjection.followingAffine(
            riderWorld: NiuMapProjectedPoint(x: 0, y: 0),
            headingDegrees: headingDegrees,
            anchor: anchor,
            scale: scale
        )
    }

    static func screenPoint(for point: NiuGeoPoint, rider: NiuGeoPoint, headingDegrees: Double,
                            width: Double, height: Double,
                            visibleMeters: Double = NiuAppleMapPolicy.schematicVisibleMeters) -> NiuMapProjectedPoint {
        followingAffine(rider: rider, headingDegrees: headingDegrees, width: width, height: height,
                        visibleMeters: visibleMeters)
            .apply(localOffsetMeters(from: rider, to: point))
    }
}

// MARK: - 街道底图投影与视口（WGS84 WebMercator XYZ，纯逻辑）

enum NiuOSMTilePolicy {
    static let tileSize = 256.0
    static let minimumZoom = 0
    static let maximumZoom = 19
    static let maximumSourceZoom = 14
    static let maximumCachedParentTiles = 6
    static let maximumLatitude = 85.05112878
    static let maximumOverviewFitZoom = 17
    static let host = "tiles.openfreemap.org"
    static let attribution = "© OpenStreetMap contributors"
    static let copyrightURLString = "https://www.openstreetmap.org/copyright"
    static let maximumTilesPerViewport = 25
    static let maximumConcurrentRequests = 2
    static let minimumRequestIntervalSeconds: TimeInterval = 0.25
    static let maximumDecodedTiles = 64
    static let maximumTileBytes = 8_000_000
    static let requestTimeoutSeconds: TimeInterval = 12.0
    static let failureBackoffSeconds: TimeInterval = 2.0
    static let throttleBackoffSeconds: TimeInterval = 30.0
    static let forbiddenBackoffSeconds: TimeInterval = 60.0
    static let maximumBackoffSeconds: TimeInterval = 300.0
    static let maximumRetryAfterSeconds: TimeInterval = 3600.0

    static func userAgent(version: String?) -> String {
        let trimmed = version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "CarWithin/\(trimmed.isEmpty ? "1.0" : trimmed) (+https://github.com/LuoJuly/Carwithin_NIU)"
    }
}

struct NiuOSMTileCoordinate: Hashable, Sendable {
    let z: Int
    let x: Int
    let y: Int
}

enum NiuOSMProjection {
    static func normalizedLongitude(_ longitude: Double) -> Double {
        guard longitude.isFinite else { return 0 }
        var value = longitude.truncatingRemainder(dividingBy: 360)
        if value < -180 { value += 360 }
        if value >= 180 { value -= 360 }
        return value
    }

    static func tileCount(zoom: Int) -> Int? {
        guard (NiuOSMTilePolicy.minimumZoom...NiuOSMTilePolicy.maximumZoom).contains(zoom) else { return nil }
        return 1 << zoom
    }

    static func worldSize(zoom: Int) -> Double? {
        guard let count = tileCount(zoom: zoom) else { return nil }
        return Double(count) * NiuOSMTilePolicy.tileSize
    }

    static func clampedLatitude(_ latitude: Double) -> Double {
        guard latitude.isFinite else { return 0 }
        return min(NiuOSMTilePolicy.maximumLatitude, max(-NiuOSMTilePolicy.maximumLatitude, latitude))
    }

    /// Pure WGS84 WebMercator (EPSG:3857), never applying GCJ-02 offsets.
    /// `referenceLongitude` unwraps antimeridian crossings for continuous drawing.
    static func worldPoint(forWGS84 coordinate: NiuGeoPoint, zoom: Int,
                           referenceLongitude: Double? = nil) -> NiuMapProjectedPoint? {
        guard coordinate.latitude.isFinite, coordinate.longitude.isFinite,
              abs(coordinate.latitude) <= 90, abs(coordinate.longitude) <= 180,
              let world = worldSize(zoom: zoom) else { return nil }
        let reference: Double
        if let rawReference = referenceLongitude, rawReference.isFinite {
            reference = normalizedLongitude(rawReference)
        } else {
            reference = normalizedLongitude(coordinate.longitude)
        }
        var longitude = normalizedLongitude(coordinate.longitude)
        var delta = longitude - reference
        if delta >= 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        longitude = reference + delta
        let latitude = clampedLatitude(coordinate.latitude) * .pi / 180
        let rawX = (longitude + 180.0) / 360.0 * world
        let rawY = (1.0 - log(tan(latitude) + 1.0 / cos(latitude)) / .pi) / 2.0 * world
        guard rawX.isFinite, rawY.isFinite else { return nil }
        return NiuMapProjectedPoint(x: rawX, y: min(world, max(0, rawY)))
    }

    static func coordinate(forWorld point: NiuMapProjectedPoint, zoom: Int) -> NiuGeoPoint? {
        guard point.x.isFinite, point.y.isFinite, let world = worldSize(zoom: zoom) else { return nil }
        let wrappedX = point.x.truncatingRemainder(dividingBy: world)
        let x = wrappedX < 0 ? wrappedX + world : wrappedX
        let y = min(world, max(0, point.y))
        let longitude = x / world * 360.0 - 180.0
        let mercatorY = .pi - 2.0 * .pi * y / world
        let latitude = atan(sinh(mercatorY)) * 180.0 / .pi
        guard latitude.isFinite, longitude.isFinite else { return nil }
        return NiuGeoPoint(latitude: min(90, max(-90, latitude)),
                           longitude: normalizedLongitude(longitude))
    }

    static func tileCoordinate(forWGS84 coordinate: NiuGeoPoint, zoom: Int) -> NiuOSMTileCoordinate? {
        guard let count = tileCount(zoom: zoom),
              let world = worldPoint(forWGS84: coordinate, zoom: zoom) else { return nil }
        let x = min(count - 1, max(0, Int(floor(world.x / NiuOSMTilePolicy.tileSize))))
        let y = min(count - 1, max(0, Int(floor(world.y / NiuOSMTilePolicy.tileSize))))
        return NiuOSMTileCoordinate(z: zoom, x: x, y: y)
    }
}

struct NiuOSMTilePlacement: Equatable, Sendable {
    let tile: NiuOSMTileCoordinate
    let column: Int
    let row: Int
}

struct NiuOSMViewportPlan: Equatable, Sendable {
    let following: Bool
    let zoom: Int
    let headingDegrees: Double
    let referenceLongitude: Double
    let width: Double
    let height: Double
    let transform: NiuMapAffineTransform
    let placements: [NiuOSMTilePlacement]
    let tiles: [NiuOSMTileCoordinate]

    func screenPoint(forWGS84 coordinate: NiuGeoPoint) -> NiuMapProjectedPoint? {
        guard let world = NiuOSMProjection.worldPoint(
            forWGS84: coordinate, zoom: zoom, referenceLongitude: referenceLongitude
        ) else { return nil }
        return transform.apply(world)
    }
}

enum NiuOSMViewportPlanner {
    static func following(location: NiuGeoPoint, headingDegrees: Double, speedKmh: Double?,
                          targetWidth: Double, targetHeight: Double, zoomStep: Int) -> NiuOSMViewportPlan? {
        guard targetWidth.isFinite, targetHeight.isFinite, targetWidth > 0, targetHeight > 0,
              location.latitude.isFinite, location.longitude.isFinite,
              abs(location.latitude) <= 90, abs(location.longitude) <= 180 else { return nil }
        let baseZoom = NiuAmapStaticMapProjection.followingZoom(
            latitude: location.latitude, targetHeightPixels: targetHeight, speedKmh: speedKmh)
        let zoom = min(NiuOSMTilePolicy.maximumZoom, max(NiuOSMTilePolicy.minimumZoom, baseZoom + zoomStep))
        let scale = NiuAmapStaticMapProjection.followingPixelsPerWorldPixel(
            latitude: location.latitude, zoom: baseZoom,
            targetWidth: targetWidth, targetHeight: targetHeight, speedKmh: speedKmh)
        let referenceLongitude = NiuOSMProjection.normalizedLongitude(location.longitude)
        guard let riderWorld = NiuOSMProjection.worldPoint(
            forWGS84: location, zoom: zoom, referenceLongitude: referenceLongitude
        ) else { return nil }
        let anchor = NiuAmapStaticMapProjection.followingAnchor(width: targetWidth, height: targetHeight)
        let heading = NiuNavigationGeometry.normalizedHeading(headingDegrees)
        let transform = NiuAmapStaticMapProjection.followingAffine(
            riderWorld: riderWorld, headingDegrees: heading, anchor: anchor, scale: scale)
        return makePlan(following: true, zoom: zoom, headingDegrees: heading,
                        referenceLongitude: referenceLongitude,
                        width: targetWidth, height: targetHeight, transform: transform)
    }

    static func overview(pointsWGS84: [NiuGeoPoint], targetWidth: Double, targetHeight: Double,
                         zoomStep: Int, padding: Double = 24) -> NiuOSMViewportPlan? {
        guard targetWidth.isFinite, targetHeight.isFinite, targetWidth > 0, targetHeight > 0 else { return nil }
        let valid = pointsWGS84.filter {
            $0.latitude.isFinite && $0.longitude.isFinite &&
                abs($0.latitude) <= 90 && abs($0.longitude) <= 180
        }
        guard let first = valid.first else { return nil }
        let referenceLongitude = NiuOSMProjection.normalizedLongitude(first.longitude)
        let fitZoom = NiuOSMTilePolicy.maximumOverviewFitZoom
        let projected = valid.compactMap {
            NiuOSMProjection.worldPoint(forWGS84: $0, zoom: fitZoom, referenceLongitude: referenceLongitude)
        }
        guard projected.count == valid.count, !projected.isEmpty else { return nil }
        let xs = projected.map(\.x)
        let ys = projected.map(\.y)
        let minX = xs.min() ?? 0, maxX = xs.max() ?? 0
        let minY = ys.min() ?? 0, maxY = ys.max() ?? 0
        let safePadding = max(0, min(min(targetWidth, targetHeight) * 0.4, padding.isFinite ? padding : 24))
        let availableWidth = max(1, targetWidth - safePadding * 2)
        let availableHeight = max(1, targetHeight - safePadding * 2)
        var baseFitZoom = NiuOSMTilePolicy.minimumZoom
        for zoom in stride(from: fitZoom, through: NiuOSMTilePolicy.minimumZoom, by: -1) {
            let factor = pow(2.0, Double(zoom - fitZoom))
            if (maxX - minX) * factor <= availableWidth && (maxY - minY) * factor <= availableHeight {
                baseFitZoom = zoom
                break
            }
        }
        let zoom = min(NiuOSMTilePolicy.maximumZoom,
                       max(NiuOSMTilePolicy.minimumZoom, baseFitZoom + zoomStep))
        let factor = pow(2.0, Double(zoom - fitZoom))
        let centerX = ((minX + maxX) / 2) * factor
        let centerY = ((minY + maxY) / 2) * factor
        let transform = NiuMapAffineTransform(
            a: 1, b: 0, c: 0, d: 1,
            tx: targetWidth / 2 - centerX,
            ty: targetHeight / 2 - centerY)
        return makePlan(following: false, zoom: zoom, headingDegrees: 0,
                        referenceLongitude: referenceLongitude,
                        width: targetWidth, height: targetHeight, transform: transform)
    }

    private static func makePlan(following: Bool, zoom: Int, headingDegrees: Double,
                                 referenceLongitude: Double, width: Double, height: Double,
                                 transform: NiuMapAffineTransform) -> NiuOSMViewportPlan? {
        guard let count = NiuOSMProjection.tileCount(zoom: zoom),
              let inverse = transform.inverted() else { return nil }
        let tileSize = NiuOSMTilePolicy.tileSize
        let corners = [
            NiuMapProjectedPoint(x: 0, y: 0),
            NiuMapProjectedPoint(x: width, y: 0),
            NiuMapProjectedPoint(x: 0, y: height),
            NiuMapProjectedPoint(x: width, y: height)
        ].map { inverse.apply($0) }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(),
              let minY = ys.min(), let maxY = ys.max(),
              minX.isFinite, maxX.isFinite, minY.isFinite, maxY.isFinite else { return nil }
        let colStartRaw = Int(floor(minX / tileSize))
        let colEndRaw = Int(ceil(maxX / tileSize) - 1)
        let rowStartRaw = Int(floor(minY / tileSize))
        let rowEndRaw = Int(ceil(maxY / tileSize) - 1)
        let rowStart = max(0, rowStartRaw)
        let rowEnd = min(count - 1, rowEndRaw)
        guard colEndRaw >= colStartRaw, rowStart <= rowEnd else {
            return NiuOSMViewportPlan(following: following, zoom: zoom, headingDegrees: headingDegrees,
                                      referenceLongitude: referenceLongitude, width: width, height: height,
                                      transform: transform, placements: [], tiles: [])
        }
        let centerWorld = inverse.apply(NiuMapProjectedPoint(x: width / 2, y: height / 2))
        var columnsStart = colStartRaw
        var columnCount = colEndRaw - colStartRaw + 1
        if columnCount > count {
            let centerColumn = Int(floor(centerWorld.x / tileSize))
            columnsStart = centerColumn - count / 2
            columnCount = count
        }
        var candidateColumns = Array(columnsStart..<(columnsStart + columnCount))
        var candidateRows = Array(rowStart...rowEnd)
        let total = candidateColumns.count * candidateRows.count
        if total > 1024 {
            let centerColumn = Int(floor(centerWorld.x / tileSize))
            let centerRow = Int(floor(centerWorld.y / tileSize))
            let span = Int(ceil(sqrt(Double(NiuOSMTilePolicy.maximumTilesPerViewport * 4))))
            let half = max(1, span / 2)
            let columnLow = max(columnsStart, min(centerColumn - half, columnsStart + columnCount - span))
            let columnHigh = min(columnsStart + columnCount, columnLow + span)
            if columnLow < columnHigh {
                candidateColumns = Array(columnLow..<columnHigh)
            } else {
                candidateColumns = Array(columnsStart..<min(columnsStart + columnCount, columnsStart + 1))
            }
            let clampedStart = max(rowStart, min(centerRow - half, rowEnd - span + 1))
            candidateRows = Array(clampedStart...min(rowEnd, clampedStart + span - 1))
        }
        var ranked: [(NiuOSMTilePlacement, Double, Int, Int)] = []
        ranked.reserveCapacity(candidateColumns.count * candidateRows.count)
        for row in candidateRows {
            for column in candidateColumns {
                let normalizedX = ((column % count) + count) % count
                let tile = NiuOSMTileCoordinate(z: zoom, x: normalizedX, y: row)
                let placement = NiuOSMTilePlacement(tile: tile, column: column, row: row)
                guard tileIntersectsViewport(placement, transform: transform, width: width, height: height) else {
                    continue
                }
                let centerX = (Double(column) + 0.5) * tileSize
                let centerY = (Double(row) + 0.5) * tileSize
                let dx = centerX - centerWorld.x
                let dy = centerY - centerWorld.y
                ranked.append((placement, dx * dx + dy * dy, column, row))
            }
        }
        ranked.sort {
            if $0.1 != $1.1 { return $0.1 < $1.1 }
            if $0.2 != $1.2 { return $0.2 < $1.2 }
            return $0.3 < $1.3
        }
        var placements: [NiuOSMTilePlacement] = []
        var tiles: [NiuOSMTileCoordinate] = []
        var seen = Set<NiuOSMTileCoordinate>()
        for entry in ranked.prefix(NiuOSMTilePolicy.maximumTilesPerViewport) {
            placements.append(entry.0)
            if seen.insert(entry.0.tile).inserted { tiles.append(entry.0.tile) }
        }
        return NiuOSMViewportPlan(
            following: following, zoom: zoom, headingDegrees: headingDegrees,
            referenceLongitude: referenceLongitude, width: width, height: height,
            transform: transform, placements: placements, tiles: tiles)
    }

    private static func tileIntersectsViewport(_ placement: NiuOSMTilePlacement,
                                               transform: NiuMapAffineTransform,
                                               width: Double, height: Double) -> Bool {
        let tileSize = NiuOSMTilePolicy.tileSize
        let left = Double(placement.column) * tileSize
        let top = Double(placement.row) * tileSize
        let quad = [
            NiuMapProjectedPoint(x: left, y: top),
            NiuMapProjectedPoint(x: left + tileSize, y: top),
            NiuMapProjectedPoint(x: left + tileSize, y: top + tileSize),
            NiuMapProjectedPoint(x: left, y: top + tileSize)
        ].map { transform.apply($0) }
        guard quad.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return false }
        let viewport = [
            NiuMapProjectedPoint(x: 0, y: 0),
            NiuMapProjectedPoint(x: width, y: 0),
            NiuMapProjectedPoint(x: width, y: height),
            NiuMapProjectedPoint(x: 0, y: height)
        ]
        var axes: [(Double, Double)] = [(1, 0), (0, 1)]
        for index in 0..<quad.count {
            let a = quad[index]
            let b = quad[(index + 1) % quad.count]
            axes.append((-(b.y - a.y), b.x - a.x))
        }
        for axis in axes {
            let lengthSquared = axis.0 * axis.0 + axis.1 * axis.1
            guard lengthSquared > 1e-12 else { continue }
            let qa = quad.map { $0.x * axis.0 + $0.y * axis.1 }
            let va = viewport.map { $0.x * axis.0 + $0.y * axis.1 }
            if let qMin = qa.min(), let qMax = qa.max(),
               let vMin = va.min(), let vMax = va.max(),
               qMax < vMin || vMax < qMin {
                return false
            }
        }
        return true
    }
}

enum NiuOSMRequestPolicy {
    static func canStart(inFlight: Int, now: TimeInterval,
                         nextRequestAt: TimeInterval, blockedUntil: TimeInterval) -> Bool {
        guard inFlight >= 0, inFlight < NiuOSMTilePolicy.maximumConcurrentRequests,
              now.isFinite, nextRequestAt.isFinite, blockedUntil.isFinite else { return false }
        return now >= nextRequestAt && now >= blockedUntil
    }

    static func nextBackoff(current: TimeInterval, statusCode: Int? = nil) -> TimeInterval {
        let prior = current.isFinite && current > 0 ? current : 0
        let base: TimeInterval
        switch statusCode {
        case .some(429):
            base = max(NiuOSMTilePolicy.throttleBackoffSeconds, prior > 0 ? prior * 2 : 0)
        case .some(403):
            base = max(NiuOSMTilePolicy.forbiddenBackoffSeconds, prior > 0 ? prior * 2 : 0)
        default:
            base = prior > 0 ? prior * 2 : NiuOSMTilePolicy.failureBackoffSeconds
        }
        return min(NiuOSMTilePolicy.maximumBackoffSeconds, base)
    }

    static func retryAfterDelay(header: String?, now: TimeInterval) -> TimeInterval? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, now.isFinite else { return nil }
        if let seconds = Double(raw), seconds.isFinite {
            return min(NiuOSMTilePolicy.maximumRetryAfterSeconds, max(0, seconds))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: raw) else { return nil }
        let delay = date.timeIntervalSince1970 - now
        return min(NiuOSMTilePolicy.maximumRetryAfterSeconds, max(0, delay))
    }
}

/// OpenFreeMap 路线前瞻：沿当前导航所选路线，从已行进投影距离开始截取剩余不超过 2000 米，
/// 规划有序、去重、有上限的父瓦片（min(当前视野缩放, 14)）。纯逻辑，可离线测试。
enum NiuOSMPrefetchPlanner {
    static let lookaheadMeters = 2000.0
    static let maximumSourceTiles = NiuOSMTilePolicy.maximumCachedParentTiles
    static let sampleSpacingMeters = 32.0

    static func sourceZoom(for viewZoom: Int) -> Int {
        min(max(viewZoom, NiuOSMTilePolicy.minimumZoom), NiuOSMTilePolicy.maximumSourceZoom)
    }

    /// 仅在真实导航跟随、所选路线、有效定位、OpenFreeMap 底图且开启现有缓存/预加载开关时启用。
    /// 预览与仅定位对齐不算活动导航；后台沿用现有地图 ticks，不启动额外服务。
    static func isEligible(openFreeMapSelected: Bool, preloadEnabled: Bool, running: Bool,
                           previewSuspended: Bool, mode: NiuProjectionSourceMode,
                           navigationFollowing: Bool, hasSelectedRoute: Bool,
                           locationAuthorized: Bool, locationValid: Bool) -> Bool {
        openFreeMapSelected && preloadEnabled && running && !previewSuspended &&
            mode == .liveMap && navigationFollowing && hasSelectedRoute &&
            locationAuthorized && locationValid
    }

    /// 先满足当前可见视野且在途请求空闲，才允许一次只预取一个前方父瓦片。
    static func canWarmVisibleFirst(plannedVisibleTiles: [NiuOSMTileCoordinate],
                                    decodedVisibleTiles: Set<NiuOSMTileCoordinate>,
                                    visibleInFlight: Int,
                                    prefetchInFlight: Bool,
                                    now: TimeInterval,
                                    nextRequestAt: TimeInterval,
                                    blockedUntil: TimeInterval,
                                    prefetchBlockedUntil: TimeInterval) -> Bool {
        guard !plannedVisibleTiles.isEmpty, visibleInFlight == 0, !prefetchInFlight,
              now.isFinite, nextRequestAt.isFinite, blockedUntil.isFinite, prefetchBlockedUntil.isFinite,
              now >= nextRequestAt, now >= blockedUntil, now >= prefetchBlockedUntil else { return false }
        return plannedVisibleTiles.allSatisfy { decodedVisibleTiles.contains($0) }
    }

    /// 从有序前瞻父瓦片中选择首个尚未缓存/解码、未在途且不在失败冷却中的瓦片。
    static func nextMissingSourceTile(in orderedTiles: [NiuOSMTileCoordinate],
                                      isCachedOrDecoded: (NiuOSMTileCoordinate) -> Bool,
                                      isPending: (NiuOSMTileCoordinate) -> Bool,
                                      retryAt: (NiuOSMTileCoordinate) -> TimeInterval?,
                                      now: TimeInterval) -> NiuOSMTileCoordinate? {
        guard now.isFinite else { return nil }
        for tile in orderedTiles {
            if isCachedOrDecoded(tile) || isPending(tile) { continue }
            if let retry = retryAt(tile), !retry.isFinite || now < retry { continue }
            return tile
        }
        return nil
    }

    /// 返回沿实际 WGS84 几何从 `progress.traveledMeters` 起、限制在剩余 2000 米内的有序唯一父瓦片。
    /// 使用累计距离二分定位起点，仅遍历前方 2 公里内的路段；稀疏路段按距离插值，
    /// 起点、转折顶点与终点均采样，并处理重复点、越界/无效坐标与跨日期变更线的最短经度插值。
    static func tiles(geometry: NiuRouteGeometry,
                      progress: NiuRouteProgress?,
                      viewZoom: Int,
                      distanceAhead: Double = NiuOSMPrefetchPlanner.lookaheadMeters,
                      maximumTiles: Int = NiuOSMPrefetchPlanner.maximumSourceTiles) -> [NiuOSMTileCoordinate] {
        guard let progress, !progress.isDegenerate,
              distanceAhead.isFinite, distanceAhead > 0,
              maximumTiles > 0, progress.traveledMeters.isFinite else { return [] }
        let points = geometry.points
        let cumulative = geometry.cumulativeMeters
        guard points.count >= 2, cumulative.count == points.count else { return [] }
        let total = max(0, cumulative.last ?? geometry.totalMeters)
        guard total.isFinite, total > 0 else { return [] }
        let start = min(max(0, progress.traveledMeters), total)
        let end = min(total, start + distanceAhead)
        guard end.isFinite, end > start + 1e-6 else { return [] }
        let zoom = min(max(viewZoom, NiuOSMTilePolicy.minimumZoom), NiuOSMTilePolicy.maximumZoom)

        var ordered: [NiuOSMTileCoordinate] = []
        ordered.reserveCapacity(min(maximumTiles, 8))
        var seen = Set<NiuOSMTileCoordinate>()

        func appendTile(at distance: Double, segment index: Int) {
            guard ordered.count < maximumTiles,
                  points.indices.contains(index), points.indices.contains(index + 1) else { return }
            let a = points[index], b = points[index + 1]
            let span = cumulative[index + 1] - cumulative[index]
            guard span.isFinite, span > 0 else { return }
            let rawT = (distance - cumulative[index]) / span
            guard rawT.isFinite else { return }
            let t = min(1, max(0, rawT))
            let latitude = a.latitude + (b.latitude - a.latitude) * t
            let longitudeDelta = NiuOSMProjection.normalizedLongitude(b.longitude - a.longitude)
            let longitude = NiuOSMProjection.normalizedLongitude(a.longitude + longitudeDelta * t)
            guard latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180 else { return }
            let point = NiuGeoPoint(latitude: latitude, longitude: longitude)
            guard let displayTile = NiuOSMProjection.tileCoordinate(forWGS84: point, zoom: zoom) else { return }
            let source = NiuOpenFreeMap.sourceTile(for: displayTile)
            if seen.insert(source).inserted { ordered.append(source) }
        }

        var index = max(0, upperBound(cumulative, start) - 1)
        if index >= points.count - 1 { return [] }
        while index < points.count - 1 && cumulative[index + 1] <= start {
            index += 1
        }
        while index < points.count - 1 {
            let segmentStart = cumulative[index]
            let segmentEnd = cumulative[index + 1]
            if segmentEnd <= start { index += 1; continue }
            if segmentStart >= end { break }
            guard segmentStart.isFinite, segmentEnd.isFinite, segmentEnd > segmentStart else {
                index += 1
                continue
            }
            let low = max(segmentStart, start)
            let high = min(segmentEnd, end)
            guard high >= low else { index += 1; continue }
            appendTile(at: low, segment: index)
            if ordered.count >= maximumTiles { return ordered }
            var distance = low + sampleSpacingMeters
            while distance < high {
                appendTile(at: distance, segment: index)
                if ordered.count >= maximumTiles { return ordered }
                distance += sampleSpacingMeters
            }
            if high >= end {
                appendTile(at: high, segment: index)
                break
            }
            index += 1
        }
        return ordered
    }

    private static func upperBound(_ values: [Double], _ target: Double) -> Int {
        var low = 0, high = values.count
        while low < high {
            let mid = low + (high - low) / 2
            if values[mid] <= target { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

enum NiuOSMBasemapDisplayPhase: String, Equatable, Sendable {
    case inactive
    case loading
    case ready
    case partial
    case unavailable
}

enum NiuOSMBasemapStatePolicy {
    static func phase(active: Bool, displayedTiles: Int, plannedTiles: Int,
                      inFlight: Int, blocked: Bool, hasFailed: Bool) -> NiuOSMBasemapDisplayPhase {
        guard active else { return .inactive }
        let displayed = max(0, displayedTiles)
        let planned = max(0, plannedTiles)
        if planned > 0, displayed >= planned { return .ready }
        if displayed > 0 { return .partial }
        if inFlight > 0 { return .loading }
        if blocked || hasFailed { return .unavailable }
        return planned > 0 ? .loading : .unavailable
    }
}

// MARK: - OpenFreeMap 矢量街道底图（TileJSON 模板、z14 父瓦片复用与纯 CPU MVT 渲染）

/// OpenFreeMap Planet 矢量街道底图。
/// 调用方传入的是 viewport display tile（保留 0…19 级）；请求和渲染统一使用
/// `min(displayZ, 14)` 父瓦片，z14 以上按子块裁剪放大，输出 256×256 正向日间图。
/// `render` 不依赖 UIKit/MapKit/GPU，可在后台串行队列中调用；夜间反色由 UI 复用。
enum NiuOpenFreeMap {
    static let catalogURL = URL(string: "https://tiles.openfreemap.org/planet")!

    private static let maximumSourceZoom = NiuOSMTilePolicy.maximumSourceZoom
    private static let maximumInputBytes = 16 * 1024 * 1024
    private static let maximumTemplateBytes = 1_048_576

    static func sourceTile(for tile: NiuOSMTileCoordinate) -> NiuOSMTileCoordinate {
        guard tile.z > maximumSourceZoom else { return tile }
        let shift = min(30, tile.z - maximumSourceZoom)
        let limit = (1 << maximumSourceZoom) - 1
        let x = min(limit, max(0, tile.x >> shift))
        let y = min(limit, max(0, tile.y >> shift))
        return NiuOSMTileCoordinate(z: maximumSourceZoom, x: x, y: y)
    }

    static func template(from data: Data) -> String? {
        guard !data.isEmpty, data.count <= maximumTemplateBytes,
              let object = try? JSONSerialization.jsonObject(with: data, options: []),
              let root = object as? [String: Any],
              let tiles = root["tiles"] as? [String] else { return nil }
        for raw in tiles {
            if let template = validatedTemplate(raw) { return template }
        }
        return nil
    }

    static func tileURL(template: String, tile: NiuOSMTileCoordinate) -> URL? {
        guard let template = validatedTemplate(template), isValidDisplayTile(tile) else { return nil }
        let source = sourceTile(for: tile)
        let urlString = template
            .replacingOccurrences(of: "{z}", with: String(source.z))
            .replacingOccurrences(of: "{x}", with: String(source.x))
            .replacingOccurrences(of: "{y}", with: String(source.y))
        guard let url = URL(string: urlString),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == NiuOSMTilePolicy.host,
              url.port == nil,
              url.query == nil,
              url.fragment == nil else { return nil }
        return url
    }

    static func render(_ data: Data, tile: NiuOSMTileCoordinate) -> CGImage? {
        guard isValidDisplayTile(tile), !data.isEmpty, data.count <= maximumInputBytes else { return nil }
        guard let layers = NiuMVTParser.parse(data), hasUsableFeature(in: layers) else { return nil }
        let source = sourceTile(for: tile)
        return NiuMVTRenderer.render(layers: layers, displayTile: tile, sourceTile: source)
    }

    private static func hasUsableFeature(in layers: [NiuMVTLayer]) -> Bool {
        for layer in layers {
            for feature in layer.features {
                switch layer.name {
                case "water":
                    switch feature.geometry.kind {
                    case .polygons, .lines:
                        return true
                    case .points:
                        continue
                    }
                case "waterway", "transportation":
                    if case .lines = feature.geometry.kind { return true }
                case "landcover", "landuse", "park", "building":
                    if case .polygons = feature.geometry.kind { return true }
                case "transportation_name":
                    if case .lines = feature.geometry.kind,
                       feature.props.nameZh != nil || feature.props.name != nil {
                        return true
                    }
                case "place":
                    if case .points = feature.geometry.kind,
                       feature.props.nameZh != nil || feature.props.name != nil {
                        return true
                    }
                default:
                    continue
                }
            }
        }
        return false
    }

    private static func isValidDisplayTile(_ tile: NiuOSMTileCoordinate) -> Bool {
        guard let count = NiuOSMProjection.tileCount(zoom: tile.z) else { return false }
        return tile.x >= 0 && tile.y >= 0 && tile.x < count && tile.y < count
    }

    /// 只接受 https://tiles.openfreemap.org/planet/<安全版本目录>/{z}/{x}/{y}.pbf。
    private static func validatedTemplate(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 256,
              !trimmed.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 }),
              !trimmed.contains("%"), !trimmed.contains("\\") else { return nil }
        let prefix = "https://\(NiuOSMTilePolicy.host)/planet/"
        let suffix = "/{z}/{x}/{y}.pbf"
        guard trimmed.hasPrefix(prefix), trimmed.hasSuffix(suffix) else { return nil }
        let versionStart = trimmed.index(trimmed.startIndex, offsetBy: prefix.count)
        let versionEnd = trimmed.index(trimmed.endIndex, offsetBy: -suffix.count)
        guard versionStart < versionEnd else { return nil }
        let version = String(trimmed[versionStart..<versionEnd])
        guard isSafeVersionDirectory(version) else { return nil }
        let concrete = trimmed
            .replacingOccurrences(of: "{z}", with: "0")
            .replacingOccurrences(of: "{x}", with: "0")
            .replacingOccurrences(of: "{y}", with: "0")
        guard let components = URLComponents(string: concrete),
              components.url != nil,
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              components.host?.lowercased() == NiuOSMTilePolicy.host,
              components.port == nil,
              components.query == nil, components.fragment == nil else { return nil }
        return trimmed
    }

    private static func isSafeVersionDirectory(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 64, value != ".", value != "..",
              !value.contains(".."), let first = value.unicodeScalars.first else { return false }
        guard isASCIIAlphaNumeric(first) else { return false }
        for scalar in value.unicodeScalars {
            let v = scalar.value
            let allowed = isASCIIAlphaNumeric(scalar) || v == 95 || v == 45 || v == 46
            guard allowed else { return false }
        }
        return true
    }

    private static func isASCIIAlphaNumeric(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
    }
}

private struct NiuMVTPoint {
    let x: Int64
    let y: Int64
}

private enum NiuMVTGeometryKind {
    case points
    case lines
    case polygons
}

private struct NiuMVTGeometry {
    let kind: NiuMVTGeometryKind
    let paths: [[NiuMVTPoint]]
}

private enum NiuMVTValue {
    case string(String)
    case number(Double)
    case bool(Bool)
    case none
}

private struct NiuMVTProperties {
    var name: String? = nil
    var nameZh: String? = nil
    var klass: String? = nil
    var subclass: String? = nil
    var brunnel: String? = nil
    var bridge = false
    var tunnel = false
}

private struct NiuMVTFeature {
    let geometry: NiuMVTGeometry
    let props: NiuMVTProperties
}

private struct NiuMVTLayer {
    let name: String
    let extent: Int
    let features: [NiuMVTFeature]
}

private struct NiuMVTRawFeature {
    var type: UInt64 = 0
    var tags: [UInt32] = []
    var geometry: [UInt32] = []
}

private struct NiuMVTRawLayer {
    var name: String? = nil
    var extent: UInt64 = 4096
    var keys: [String] = []
    var values: [NiuMVTValue] = []
    var features: [NiuMVTRawFeature] = []
}

/// 有界 protobuf 读取器：严格校验 wire type、长度和截断，避免恶意长度造成越界或死循环。
private struct NiuMVTReader {
    let bytes: [UInt8]
    var index: Int
    let end: Int

    init(bytes: [UInt8], range: Range<Int>? = nil) {
        self.bytes = bytes
        if let range = range {
            self.index = range.lowerBound
            self.end = range.upperBound
        } else {
            self.index = 0
            self.end = bytes.count
        }
    }

    var isAtEnd: Bool { index >= end }
    var remaining: Int { end - index }

    mutating func readVarint() -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var count = 0
        while index < end && count < 10 {
            let byte = bytes[index]
            index += 1
            if shift == 63, byte > 1 { return nil }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            count += 1
        }
        return nil
    }

    mutating func readKey() -> (field: Int, wire: Int)? {
        guard let key = readVarint(), key != 0 else { return nil }
        let field = key >> 3
        let wire = key & 7
        guard field >= 1, field <= 0x1FFF_FFFF else { return nil }
        return (Int(field), Int(wire))
    }

    mutating func readLengthDelimited(maxLength: Int = Int.max) -> Range<Int>? {
        guard let raw = readVarint(), raw <= UInt64(remaining) else { return nil }
        let length = Int(raw)
        guard length >= 0, length <= maxLength else { return nil }
        let start = index
        index += length
        return start..<index
    }

    mutating func skipField(wire: Int) -> Bool {
        switch wire {
        case 0:
            return readVarint() != nil
        case 1:
            guard remaining >= 8 else { return false }
            index += 8
            return true
        case 2:
            return readLengthDelimited() != nil
        case 5:
            guard remaining >= 4 else { return false }
            index += 4
            return true
        default:
            return false
        }
    }

    mutating func readFixed32() -> UInt32? {
        guard remaining >= 4 else { return nil }
        let b0 = UInt32(bytes[index])
        let b1 = UInt32(bytes[index + 1])
        let b2 = UInt32(bytes[index + 2])
        let b3 = UInt32(bytes[index + 3])
        index += 4
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    mutating func readFixed64() -> UInt64? {
        guard remaining >= 8 else { return nil }
        var value: UInt64 = 0
        for offset in 0..<8 {
            value |= UInt64(bytes[index + offset]) << UInt64(offset * 8)
        }
        index += 8
        return value
    }
}

private enum NiuMVTParser {
    static let maxLayers = 128
    static let maxFeaturesPerLayer = 32768
    static let maxTotalFeatures = 65536
    static let maxKeysPerLayer = 4096
    static let maxValuesPerLayer = 65536
    static let maxTagsPerFeature = 4096
    static let maxGeometryPerFeature = 131_072
    static let maxGeometryPerTile = 1_500_000
    static let maxTotalTags = 262_144
    static let maxPointsPerFeature = 131_072
    static let maxStringBytes = 1024
    static let maxLayerNameBytes = 128
    static let maxKeyBytes = 512
    static let maxValueMessageBytes = 2048
    static let maxLayerBytes = 8 * 1024 * 1024
    static let maxFeatureBytes = 4 * 1024 * 1024
    static let usableLayers: Set<String> = [
        "water", "waterway", "landcover", "landuse", "park", "building",
        "transportation", "transportation_name", "place"
    ]

    static func parse(_ data: Data) -> [NiuMVTLayer]? {
        let bytes = [UInt8](data)
        var reader = NiuMVTReader(bytes: bytes)
        var layers: [NiuMVTLayer] = []
        var layerMessages = 0
        var totalFeatures = 0
        var totalGeometry = 0
        var totalTags = 0
        while !reader.isAtEnd {
            guard let key = reader.readKey() else { return nil }
            guard key.field == 3 else {
                guard reader.skipField(wire: key.wire) else { return nil }
                continue
            }
            guard key.wire == 2 else { return nil }
            layerMessages += 1
            guard layerMessages <= maxLayers else { return nil }
            guard let range = reader.readLengthDelimited(maxLength: maxLayerBytes),
                  let raw = parseRawLayer(bytes: bytes, range: range) else { return nil }
            totalFeatures += raw.features.count
            guard totalFeatures <= maxTotalFeatures else { return nil }
            for feature in raw.features {
                totalGeometry += feature.geometry.count
                totalTags += feature.tags.count
                guard totalGeometry <= maxGeometryPerTile, totalTags <= maxTotalTags else { return nil }
            }
            guard let name = raw.name, usableLayers.contains(name) else { continue }
            let extent = Int(raw.extent)
            var features: [NiuMVTFeature] = []
            features.reserveCapacity(min(raw.features.count, 256))
            for rawFeature in raw.features {
                if let feature = decodeFeature(rawFeature, keys: raw.keys, values: raw.values, extent: extent) {
                    features.append(feature)
                }
            }
            layers.append(NiuMVTLayer(name: name, extent: extent, features: features))
        }
        if layers.isEmpty { return nil }
        return layers
    }

    private static func parseRawLayer(bytes: [UInt8], range: Range<Int>) -> NiuMVTRawLayer? {
        var reader = NiuMVTReader(bytes: bytes, range: range)
        var raw = NiuMVTRawLayer()
        var rawGeometryCount = 0
        var rawTagCount = 0
        while !reader.isAtEnd {
            guard let key = reader.readKey() else { return nil }
            switch key.field {
            case 1:
                guard key.wire == 2,
                      let textRange = reader.readLengthDelimited(maxLength: maxLayerNameBytes) else { return nil }
                raw.name = String(decoding: bytes[textRange], as: UTF8.self)
            case 2:
                guard key.wire == 2, raw.features.count < maxFeaturesPerLayer,
                      let featureRange = reader.readLengthDelimited(maxLength: maxFeatureBytes),
                      let feature = parseRawFeature(bytes: bytes, range: featureRange) else { return nil }
                rawGeometryCount += feature.geometry.count
                rawTagCount += feature.tags.count
                guard rawGeometryCount <= maxGeometryPerTile, rawTagCount <= maxTotalTags else { return nil }
                raw.features.append(feature)
            case 3:
                guard key.wire == 2, raw.keys.count < maxKeysPerLayer,
                      let textRange = reader.readLengthDelimited(maxLength: maxKeyBytes) else { return nil }
                raw.keys.append(String(decoding: bytes[textRange], as: UTF8.self))
            case 4:
                guard key.wire == 2, raw.values.count < maxValuesPerLayer,
                      let valueRange = reader.readLengthDelimited(maxLength: maxValueMessageBytes),
                      let value = parseValue(bytes: bytes, range: valueRange) else { return nil }
                raw.values.append(value)
            case 5:
                guard key.wire == 0, let value = reader.readVarint(), value <= UInt64(UInt32.max) else { return nil }
                raw.extent = value
            case 15:
                guard key.wire == 0, reader.readVarint() != nil else { return nil }
            default:
                guard reader.skipField(wire: key.wire) else { return nil }
            }
        }
        guard let name = raw.name, !name.isEmpty,
              raw.extent >= 1, raw.extent <= 65_536 else { return nil }
        return raw
    }

    private static func parseRawFeature(bytes: [UInt8], range: Range<Int>) -> NiuMVTRawFeature? {
        var reader = NiuMVTReader(bytes: bytes, range: range)
        var feature = NiuMVTRawFeature()
        while !reader.isAtEnd {
            guard let key = reader.readKey() else { return nil }
            switch key.field {
            case 1:
                guard key.wire == 0, reader.readVarint() != nil else { return nil }
            case 2:
                guard readPackedUInt32(reader: &reader, wire: key.wire, into: &feature.tags,
                                       limit: maxTagsPerFeature) else { return nil }
            case 3:
                guard key.wire == 0, let value = reader.readVarint(), value <= UInt64(UInt32.max) else { return nil }
                feature.type = value
            case 4:
                guard readPackedUInt32(reader: &reader, wire: key.wire, into: &feature.geometry,
                                       limit: maxGeometryPerFeature) else { return nil }
            default:
                guard reader.skipField(wire: key.wire) else { return nil }
            }
        }
        return feature
    }

    private static func readPackedUInt32(reader: inout NiuMVTReader, wire: Int,
                                         into values: inout [UInt32], limit: Int) -> Bool {
        switch wire {
        case 0:
            guard values.count < limit, let raw = reader.readVarint(), raw <= UInt64(UInt32.max) else { return false }
            values.append(UInt32(raw))
            return true
        case 2:
            guard let packedRange = reader.readLengthDelimited(maxLength: limit * 10) else { return false }
            var packed = NiuMVTReader(bytes: reader.bytes, range: packedRange)
            while !packed.isAtEnd {
                guard values.count < limit, let raw = packed.readVarint(), raw <= UInt64(UInt32.max) else { return false }
                values.append(UInt32(raw))
            }
            return true
        default:
            return false
        }
    }

    private static func parseValue(bytes: [UInt8], range: Range<Int>) -> NiuMVTValue? {
        var reader = NiuMVTReader(bytes: bytes, range: range)
        var result = NiuMVTValue.none
        while !reader.isAtEnd {
            guard let key = reader.readKey() else { return nil }
            switch (key.field, key.wire) {
            case (1, 2):
                guard let textRange = reader.readLengthDelimited(maxLength: maxStringBytes) else { return nil }
                result = .string(String(decoding: bytes[textRange], as: UTF8.self))
            case (2, 5):
                guard let bits = reader.readFixed32() else { return nil }
                result = .number(Double(Float(bitPattern: bits)))
            case (3, 1):
                guard let bits = reader.readFixed64() else { return nil }
                result = .number(Double(bitPattern: bits))
            case (4, 0):
                guard let raw = reader.readVarint() else { return nil }
                result = .number(Double(Int64(bitPattern: raw)))
            case (5, 0):
                guard let raw = reader.readVarint() else { return nil }
                result = .number(Double(raw))
            case (6, 0):
                guard let raw = reader.readVarint() else { return nil }
                let signed = Int64(bitPattern: raw >> 1) ^ -Int64(bitPattern: raw & 1)
                result = .number(Double(signed))
            case (7, 0):
                guard let raw = reader.readVarint() else { return nil }
                result = .bool(raw != 0)
            default:
                if key.field >= 1 && key.field <= 7 { return nil }
                guard reader.skipField(wire: key.wire) else { return nil }
            }
        }
        return result
    }

    private static func decodeFeature(_ raw: NiuMVTRawFeature, keys: [String],
                                      values: [NiuMVTValue], extent: Int) -> NiuMVTFeature? {
        guard raw.tags.count % 2 == 0 else { return nil }
        var props = NiuMVTProperties()
        var index = 0
        while index + 1 < raw.tags.count {
            let keyIndex = Int(raw.tags[index])
            let valueIndex = Int(raw.tags[index + 1])
            if keyIndex < keys.count, valueIndex < values.count {
                apply(key: keys[keyIndex], value: values[valueIndex], to: &props)
            }
            index += 2
        }
        guard let geometry = decodeGeometry(type: raw.type, values: raw.geometry, extent: extent) else { return nil }
        return NiuMVTFeature(geometry: geometry, props: props)
    }

    private static func apply(key: String, value: NiuMVTValue, to props: inout NiuMVTProperties) {
        switch key {
        case "name":
            if case .string(let text) = value, let cleaned = cleanedLabel(text) { props.name = cleaned }
        case "name:zh":
            if case .string(let text) = value, let cleaned = cleanedLabel(text) { props.nameZh = cleaned }
        case "class":
            if case .string(let text) = value { props.klass = text.lowercased() }
        case "subclass":
            if case .string(let text) = value { props.subclass = text.lowercased() }
        case "brunnel":
            if case .string(let text) = value { props.brunnel = text.lowercased() }
        case "bridge":
            props.bridge = flagValue(value)
        case "tunnel":
            props.tunnel = flagValue(value)
        default:
            if key.hasPrefix("name:zh"), props.nameZh == nil,
               case .string(let text) = value, let cleaned = cleanedLabel(text) {
                props.nameZh = cleaned
            }
        }
    }

    private static func cleanedLabel(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(24))
    }

    private static func flagValue(_ value: NiuMVTValue) -> Bool {
        switch value {
        case .bool(let flag):
            return flag
        case .number(let number):
            return number.isFinite && number != 0
        case .string(let text):
            let lower = text.lowercased()
            return lower == "yes" || lower == "true" || lower == "1"
        case .none:
            return false
        }
    }

    private static func decodeGeometry(type: UInt64, values: [UInt32], extent: Int) -> NiuMVTGeometry? {
        guard !values.isEmpty, extent >= 1, extent <= 65_536 else { return nil }
        let limit = max(Int64(65_536), Int64(extent) * 16)
        var index = 0
        var cursorX: Int64 = 0
        var cursorY: Int64 = 0
        var pointCount = 0

        if type == 1 {
            var paths: [[NiuMVTPoint]] = []
            while index < values.count {
                let command = values[index]
                index += 1
                let id = command & 0x7
                let count = Int(command >> 3)
                guard id == 1, count > 0, count <= (values.count - index) / 2,
                      pointCount + count <= maxPointsPerFeature else { return nil }
                var group: [NiuMVTPoint] = []
                group.reserveCapacity(count)
                for _ in 0..<count {
                    guard let point = readGeometryPoint(values: values, index: &index, cursorX: &cursorX,
                                                        cursorY: &cursorY, limit: limit) else { return nil }
                    group.append(point)
                }
                pointCount += count
                paths.append(group)
            }
            guard !paths.isEmpty else { return nil }
            return NiuMVTGeometry(kind: .points, paths: paths)
        }

        if type == 2 {
            var paths: [[NiuMVTPoint]] = []
            var current: [NiuMVTPoint] = []
            while index < values.count {
                let command = values[index]
                index += 1
                let id = command & 0x7
                let count = Int(command >> 3)
                switch id {
                case 1:
                    guard count == 1, count <= (values.count - index) / 2 else { return nil }
                    guard let point = readGeometryPoint(values: values, index: &index, cursorX: &cursorX,
                                                        cursorY: &cursorY, limit: limit) else { return nil }
                    pointCount += 1
                    guard pointCount <= maxPointsPerFeature else { return nil }
                    if current.count >= 2 { paths.append(current) }
                    current = [point]
                case 2:
                    guard !current.isEmpty, count > 0, count <= (values.count - index) / 2,
                          pointCount + count <= maxPointsPerFeature else { return nil }
                    for _ in 0..<count {
                        guard let point = readGeometryPoint(values: values, index: &index, cursorX: &cursorX,
                                                            cursorY: &cursorY, limit: limit) else { return nil }
                        current.append(point)
                    }
                    pointCount += count
                default:
                    return nil
                }
            }
            if current.count >= 2 { paths.append(current) }
            guard !paths.isEmpty else { return nil }
            return NiuMVTGeometry(kind: .lines, paths: paths)
        }

        if type == 3 {
            var paths: [[NiuMVTPoint]] = []
            var current: [NiuMVTPoint] = []
            while index < values.count {
                let command = values[index]
                index += 1
                let id = command & 0x7
                let count = Int(command >> 3)
                switch id {
                case 1:
                    guard count == 1, count <= (values.count - index) / 2 else { return nil }
                    guard let point = readGeometryPoint(values: values, index: &index, cursorX: &cursorX,
                                                        cursorY: &cursorY, limit: limit) else { return nil }
                    pointCount += 1
                    guard pointCount <= maxPointsPerFeature else { return nil }
                    if current.count >= 3 { paths.append(current) }
                    current = [point]
                case 2:
                    guard !current.isEmpty, count > 0, count <= (values.count - index) / 2,
                          pointCount + count <= maxPointsPerFeature else { return nil }
                    for _ in 0..<count {
                        guard let point = readGeometryPoint(values: values, index: &index, cursorX: &cursorX,
                                                            cursorY: &cursorY, limit: limit) else { return nil }
                        current.append(point)
                    }
                    pointCount += count
                case 7:
                    guard count == 1, !current.isEmpty else { return nil }
                    if current.count >= 3 { paths.append(current) }
                    current = []
                default:
                    return nil
                }
            }
            if current.count >= 3 { paths.append(current) }
            guard !paths.isEmpty else { return nil }
            return NiuMVTGeometry(kind: .polygons, paths: paths)
        }
        return nil
    }

    private static func readGeometryPoint(values: [UInt32], index: inout Int,
                                          cursorX: inout Int64, cursorY: inout Int64,
                                          limit: Int64) -> NiuMVTPoint? {
        guard index + 1 < values.count else { return nil }
        let dx = decodeZigzag32(values[index])
        let dy = decodeZigzag32(values[index + 1])
        index += 2
        let nextX = cursorX + dx
        let nextY = cursorY + dy
        guard nextX >= -limit, nextX <= limit, nextY >= -limit, nextY <= limit else { return nil }
        cursorX = nextX
        cursorY = nextY
        return NiuMVTPoint(x: nextX, y: nextY)
    }

    private static func decodeZigzag32(_ value: UInt32) -> Int64 {
        Int64(value >> 1) ^ -Int64(value & 1)
    }
}

private struct NiuMVTRenderLayout {
    let subdiv: Int
    let childX: Int
    let childY: Int
    let outputSize: CGFloat

    func transform(extent: Int) -> NiuMVTRenderTransform {
        NiuMVTRenderTransform(extent: extent, subdiv: subdiv, childX: childX,
                              childY: childY, outputSize: outputSize)
    }
}

/// MVT 坐标（地理 Y 向下）到 CoreGraphics 位图坐标（Y 向上、图像顶部在北）的精确映射。
private struct NiuMVTRenderTransform {
    let scale: CGFloat
    let offsetX: CGFloat
    let offsetY: CGFloat
    let outputSize: CGFloat

    init(extent: Int, subdiv: Int, childX: Int, childY: Int, outputSize: CGFloat) {
        let safeExtent = CGFloat(max(1, extent))
        let safeSubdiv = CGFloat(max(1, subdiv))
        self.outputSize = outputSize
        self.scale = outputSize * safeSubdiv / safeExtent
        self.offsetX = safeExtent * CGFloat(childX) / safeSubdiv
        self.offsetY = safeExtent * CGFloat(childY) / safeSubdiv
    }

    func point(_ value: NiuMVTPoint) -> CGPoint {
        let x = (CGFloat(value.x) - offsetX) * scale
        let y = outputSize - (CGFloat(value.y) - offsetY) * scale
        return CGPoint(x: x, y: y)
    }

    func path(for geometry: NiuMVTGeometry, closed: Bool) -> CGMutablePath {
        let path = CGMutablePath()
        for points in geometry.paths where !points.isEmpty {
            path.move(to: point(points[0]))
            if points.count > 1 {
                for index in 1..<points.count {
                    path.addLine(to: point(points[index]))
                }
            }
            if closed { path.closeSubpath() }
        }
        return path
    }
}

private enum NiuRoadGroup: Equatable {
    case runway
    case ferry
    case path
    case track
    case rail
    case service
    case minor
    case tertiary
    case secondary
    case primary
    case trunk
    case motorway
}

private struct NiuRoadStyle {
    let casing: CGColor?
    let core: CGColor
    let casingWidth: CGFloat
    let coreWidth: CGFloat
    let coreDashed: Bool
}

private struct NiuRoadItem {
    let geometry: NiuMVTGeometry
    let transform: NiuMVTRenderTransform
    let group: NiuRoadGroup
    let isBridge: Bool
    let isTunnel: Bool
}

private struct NiuLabelCandidate {
    let text: String
    let fontName: String
    let fontSize: CGFloat
    let color: CGColor
    let anchor: CGPoint
    let priority: Int
    let order: Int
}

private enum NiuMVTRenderer {
    /// Bitmap and stroke/fill colors share one explicit sRGB space so rendered bytes match
    /// the fixed daytime palette without implicit GenericRGB/DeviceRGB conversion.
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    static func render(layers: [NiuMVTLayer], displayTile: NiuOSMTileCoordinate,
                       sourceTile: NiuOSMTileCoordinate) -> CGImage? {
        let delta = displayTile.z - sourceTile.z
        guard delta >= 0, delta <= 5 else { return nil }
        let subdiv = 1 << delta
        let childX = displayTile.x - sourceTile.x * subdiv
        let childY = displayTile.y - sourceTile.y * subdiv
        guard childX >= 0, childX < subdiv, childY >= 0, childY < subdiv else { return nil }

        let dimension = 256
        let outputSize = CGFloat(dimension)
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(data: nil, width: dimension, height: dimension,
                                      bitsPerComponent: 8, bytesPerRow: dimension * 4,
                                      space: sRGBColorSpace, bitmapInfo: bitmapInfo) else { return nil }
        context.setShouldAntialias(true)
        context.setAllowsAntialiasing(true)
        context.setFillColor(color(0xF3F0EA))
        context.fill(CGRect(x: 0, y: 0, width: outputSize, height: outputSize))

        let layout = NiuMVTRenderLayout(subdiv: subdiv, childX: childX, childY: childY, outputSize: outputSize)
        drawLandcover(layers: layers, context: context, layout: layout)
        drawLanduse(layers: layers, context: context, layout: layout)
        drawParks(layers: layers, context: context, layout: layout)
        drawWater(layers: layers, context: context, layout: layout)
        drawBuildings(layers: layers, context: context, layout: layout)
        drawRoads(layers: layers, context: context, layout: layout, displayZoom: displayTile.z)
        drawLabels(layers: layers, context: context, layout: layout, displayZoom: displayTile.z)
        return context.makeImage()
    }

    private static func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        let red = CGFloat((hex >> 16) & 0xFF) / 255
        let green = CGFloat((hex >> 8) & 0xFF) / 255
        let blue = CGFloat(hex & 0xFF) / 255
        if let color = CGColor(colorSpace: sRGBColorSpace, components: [red, green, blue, alpha]) {
            return color
        }
        return CGColor(red: red, green: green, blue: blue, alpha: alpha)
    }

    private static func landcoverColor(_ raw: String?) -> CGColor {
        switch (raw ?? "").lowercased() {
        case "wood", "forest":
            return color(0xC9E5BD)
        case "grass", "meadow", "village_green", "recreation_ground":
            return color(0xD9EDCF)
        case "farmland", "farmyard", "orchard", "vineyard", "allotments":
            return color(0xE6EED3)
        case "sand", "beach":
            return color(0xF1E4C2)
        case "wetland", "marsh":
            return color(0xCFE5DD)
        case "ice", "snow", "glacier":
            return color(0xF7F9FA)
        case "rock", "bare_rock", "scree":
            return color(0xE8E5DF)
        default:
            return color(0xD9EDCF)
        }
    }

    private static func landuseColor(_ raw: String?) -> CGColor? {
        switch (raw ?? "").lowercased() {
        case "park", "garden", "grass", "recreation_ground", "pitch", "playground", "stadium", "golf_course":
            return color(0xD2EBC8)
        case "forest", "wood":
            return color(0xC9E5BD)
        case "cemetery":
            return color(0xD5E6D0)
        case "hospital":
            return color(0xF3E6DD)
        case "school", "university", "college", "kindergarten":
            return color(0xF0E9D8)
        case "industrial", "railway", "port", "quarry", "military":
            return color(0xE8E4DF)
        case "commercial", "retail":
            return color(0xF0E7E1)
        case "residential", "neighbourhood":
            return color(0xEFEBE4)
        default:
            return nil
        }
    }

    private static func drawLandcover(layers: [NiuMVTLayer], context: CGContext, layout: NiuMVTRenderLayout) {
        for layer in layers where layer.name == "landcover" {
            let transform = layout.transform(extent: layer.extent)
            for feature in layer.features {
                guard case .polygons = feature.geometry.kind else { continue }
                let path = transform.path(for: feature.geometry, closed: true)
                context.addPath(path)
                context.setFillColor(landcoverColor(feature.props.klass ?? feature.props.subclass))
                context.fillPath(using: .evenOdd)
            }
        }
    }

    private static func drawLanduse(layers: [NiuMVTLayer], context: CGContext, layout: NiuMVTRenderLayout) {
        for layer in layers where layer.name == "landuse" {
            let transform = layout.transform(extent: layer.extent)
            for feature in layer.features {
                guard case .polygons = feature.geometry.kind else { continue }
                guard let fill = landuseColor(feature.props.klass ?? feature.props.subclass) else { continue }
                let path = transform.path(for: feature.geometry, closed: true)
                context.addPath(path)
                context.setFillColor(fill)
                context.fillPath(using: .evenOdd)
            }
        }
    }

    private static func drawParks(layers: [NiuMVTLayer], context: CGContext, layout: NiuMVTRenderLayout) {
        for layer in layers where layer.name == "park" {
            let transform = layout.transform(extent: layer.extent)
            for feature in layer.features {
                guard case .polygons = feature.geometry.kind else { continue }
                let path = transform.path(for: feature.geometry, closed: true)
                context.addPath(path)
                let klass = (feature.props.klass ?? "").lowercased()
                let fill = (klass == "national_park" || klass == "nature_reserve")
                    ? color(0xC4E2B7) : color(0xCDE9C1)
                context.setFillColor(fill)
                context.fillPath(using: .evenOdd)
            }
        }
    }

    private static func drawWater(layers: [NiuMVTLayer], context: CGContext, layout: NiuMVTRenderLayout) {
        let waterFill = color(0xA9D4EF)
        for layer in layers where layer.name == "water" {
            let transform = layout.transform(extent: layer.extent)
            for feature in layer.features {
                switch feature.geometry.kind {
                case .polygons:
                    let path = transform.path(for: feature.geometry, closed: true)
                    context.addPath(path)
                    context.setFillColor(waterFill)
                    context.fillPath(using: .evenOdd)
                case .lines:
                    let path = transform.path(for: feature.geometry, closed: false)
                    context.addPath(path)
                    context.setStrokeColor(color(0x9AC8E8))
                    context.setLineWidth(2)
                    context.setLineJoin(.round)
                    context.setLineCap(.round)
                    context.setLineDash(phase: 0, lengths: [])
                    context.strokePath()
                case .points:
                    break
                }
            }
        }
        for layer in layers where layer.name == "waterway" {
            let transform = layout.transform(extent: layer.extent)
            for feature in layer.features {
                guard case .lines = feature.geometry.kind else { continue }
                let width: CGFloat
                switch (feature.props.klass ?? "").lowercased() {
                case "river":
                    width = 3.0
                case "canal":
                    width = 2.6
                case "stream":
                    width = 1.5
                case "drain", "ditch":
                    width = 1.2
                default:
                    width = 1.5
                }
                let path = transform.path(for: feature.geometry, closed: false)
                context.addPath(path)
                context.setStrokeColor(color(0x94C5E7))
                context.setLineWidth(width)
                context.setLineJoin(.round)
                context.setLineCap(.round)
                context.setLineDash(phase: 0, lengths: [])
                context.strokePath()
            }
        }
    }

    private static func drawBuildings(layers: [NiuMVTLayer], context: CGContext, layout: NiuMVTRenderLayout) {
        let fill = color(0xE2DAD0)
        let stroke = color(0xD2C7BB)
        for layer in layers where layer.name == "building" {
            let transform = layout.transform(extent: layer.extent)
            for feature in layer.features {
                guard case .polygons = feature.geometry.kind else { continue }
                let path = transform.path(for: feature.geometry, closed: true)
                context.addPath(path)
                context.setFillColor(fill)
                context.fillPath(using: .evenOdd)
                context.addPath(path)
                context.setStrokeColor(stroke)
                context.setLineWidth(0.5)
                context.setLineJoin(.round)
                context.setLineDash(phase: 0, lengths: [])
                context.strokePath()
            }
        }
    }

    private static func roadGroup(for rawClass: String) -> NiuRoadGroup {
        switch rawClass.lowercased() {
        case "motorway":
            return .motorway
        case "trunk":
            return .trunk
        case "primary":
            return .primary
        case "secondary":
            return .secondary
        case "tertiary":
            return .tertiary
        case "minor", "residential", "unclassified", "living_street", "road":
            return .minor
        case "service", "busway":
            return .service
        case "track":
            return .track
        case "path", "footway", "cycleway", "pedestrian", "steps", "bridleway", "corridor":
            return .path
        case "rail", "transit", "railway":
            return .rail
        case "ferry":
            return .ferry
        case "runway", "taxiway", "apron":
            return .runway
        default:
            return .minor
        }
    }

    private static func roadStyle(for group: NiuRoadGroup, scale: CGFloat) -> NiuRoadStyle {
        switch group {
        case .motorway:
            return NiuRoadStyle(casing: color(0xC38A40), core: color(0xF2B25E),
                                casingWidth: 8.0 * scale, coreWidth: 5.0 * scale, coreDashed: false)
        case .trunk:
            return NiuRoadStyle(casing: color(0xC99A4E), core: color(0xF6C36B),
                                casingWidth: 7.4 * scale, coreWidth: 4.6 * scale, coreDashed: false)
        case .primary:
            return NiuRoadStyle(casing: color(0xC69A50), core: color(0xFAD98C),
                                casingWidth: 6.8 * scale, coreWidth: 4.0 * scale, coreDashed: false)
        case .secondary:
            return NiuRoadStyle(casing: color(0xC7AD70), core: color(0xFFEFB5),
                                casingWidth: 6.0 * scale, coreWidth: 3.4 * scale, coreDashed: false)
        case .tertiary:
            return NiuRoadStyle(casing: color(0xB8AE9D), core: color(0xFFFFFF),
                                casingWidth: 5.2 * scale, coreWidth: 2.8 * scale, coreDashed: false)
        case .minor:
            return NiuRoadStyle(casing: color(0xC5BDB0), core: color(0xFFFFFF),
                                casingWidth: 4.2 * scale, coreWidth: 2.2 * scale, coreDashed: false)
        case .service:
            return NiuRoadStyle(casing: color(0xCDC6BA), core: color(0xFFFFFF),
                                casingWidth: 3.2 * scale, coreWidth: 1.6 * scale, coreDashed: false)
        case .track:
            return NiuRoadStyle(casing: color(0xBDA37B), core: color(0xEAD9BC),
                                casingWidth: 2.8 * scale, coreWidth: 1.4 * scale, coreDashed: false)
        case .path:
            return NiuRoadStyle(casing: nil, core: color(0xAD8C61),
                                casingWidth: 0, coreWidth: 1.35 * scale, coreDashed: true)
        case .rail:
            return NiuRoadStyle(casing: color(0xFFFFFF), core: color(0x999999),
                                casingWidth: 2.8 * scale, coreWidth: 1.3 * scale, coreDashed: true)
        case .ferry:
            return NiuRoadStyle(casing: nil, core: color(0x7FAED2),
                                casingWidth: 0, coreWidth: 1.2 * scale, coreDashed: true)
        case .runway:
            return NiuRoadStyle(casing: color(0xBEB8AE), core: color(0xE8E4DD),
                                casingWidth: 5.6 * scale, coreWidth: 3.4 * scale, coreDashed: false)
        }
    }

    private static func drawRoads(layers: [NiuMVTLayer], context: CGContext, layout: NiuMVTRenderLayout,
                                  displayZoom: Int) {
        var items: [NiuRoadItem] = []
        for layer in layers where layer.name == "transportation" {
            let transform = layout.transform(extent: layer.extent)
            for feature in layer.features {
                guard case .lines = feature.geometry.kind else { continue }
                let klass = feature.props.klass ?? feature.props.subclass ?? "minor"
                let group = roadGroup(for: klass)
                let brunnel = feature.props.brunnel
                let bridge = brunnel == "bridge" || feature.props.bridge
                let tunnel = !bridge && (brunnel == "tunnel" || feature.props.tunnel)
                items.append(NiuRoadItem(geometry: feature.geometry, transform: transform,
                                         group: group, isBridge: bridge, isTunnel: tunnel))
            }
        }
        guard !items.isEmpty else { return }
        let scale: CGFloat = displayZoom >= 14 ? 1.0 : (displayZoom >= 11 ? 0.85 : 0.7)

        for item in items where item.isTunnel {
            let style = roadStyle(for: item.group, scale: scale)
            let path = item.transform.path(for: item.geometry, closed: false)
            context.addPath(path)
            context.setStrokeColor(color(0xC7BEB0))
            context.setLineWidth(max(1.1, style.coreWidth * 0.8))
            context.setLineJoin(.round)
            context.setLineCap(.round)
            context.setLineDash(phase: 0, lengths: [2.4, 2.4])
            context.strokePath()
        }
        context.setLineDash(phase: 0, lengths: [])

        let groups: [NiuRoadGroup] = [.runway, .ferry, .path, .track, .rail, .service,
                                      .minor, .tertiary, .secondary, .primary, .trunk, .motorway]
        for group in groups {
            let normal = items.filter { $0.group == group && !$0.isBridge && !$0.isTunnel }
            if normal.isEmpty { continue }
            drawRoadPass(normal, group: group, casing: true, scale: scale, shadow: false, context: context)
            drawRoadPass(normal, group: group, casing: false, scale: scale, shadow: false, context: context)
        }
        for group in groups {
            let bridges = items.filter { $0.group == group && $0.isBridge }
            if bridges.isEmpty { continue }
            drawRoadPass(bridges, group: group, casing: true, scale: scale, shadow: true, context: context)
            drawRoadPass(bridges, group: group, casing: false, scale: scale, shadow: false, context: context)
        }
    }

    private static func drawRoadPass(_ items: [NiuRoadItem], group: NiuRoadGroup, casing: Bool,
                                     scale: CGFloat, shadow: Bool, context: CGContext) {
        guard !items.isEmpty else { return }
        let style = roadStyle(for: group, scale: scale)
        let strokeColor: CGColor
        let lineWidth: CGFloat
        let dashed: Bool
        if casing {
            guard let casingColor = style.casing, style.casingWidth > 0 else { return }
            strokeColor = casingColor
            lineWidth = style.casingWidth
            dashed = false
        } else {
            guard style.coreWidth > 0 else { return }
            strokeColor = style.core
            lineWidth = style.coreWidth
            dashed = style.coreDashed
        }
        context.saveGState()
        if shadow {
            context.setShadow(offset: CGSize(width: 0, height: -1.2), blur: 1.4,
                              color: color(0x000000, alpha: 0.28))
        }
        context.setStrokeColor(strokeColor)
        context.setLineWidth(lineWidth)
        context.setLineJoin(.round)
        context.setLineCap(.round)
        let dashPattern: [CGFloat] = dashed ? [3.2, 2.4] : []
        context.setLineDash(phase: 0, lengths: dashPattern)
        for item in items {
            let path = item.transform.path(for: item.geometry, closed: false)
            context.addPath(path)
        }
        context.strokePath()
        context.restoreGState()
    }

    private static func preferredName(_ props: NiuMVTProperties) -> String? {
        if let zh = props.nameZh, !zh.isEmpty { return zh }
        if let name = props.name, !name.isEmpty { return name }
        return nil
    }

    private static func placeLabelStyle(_ klass: String) -> (fontName: String, fontSize: CGFloat, priority: Int) {
        switch klass {
        case "continent":
            return ("PingFangSC-Semibold", 14, 0)
        case "country":
            return ("PingFangSC-Semibold", 13, 1)
        case "state", "province":
            return ("PingFangSC-Medium", 12.5, 2)
        case "city":
            return ("PingFangSC-Semibold", 13, 3)
        case "town":
            return ("PingFangSC-Semibold", 12, 4)
        case "village":
            return ("PingFangSC-Medium", 11, 5)
        case "suburb", "quarter", "borough":
            return ("PingFangSC-Medium", 10.5, 6)
        case "neighbourhood", "hamlet", "isolated_dwelling", "locality":
            return ("PingFangSC-Regular", 9.5, 7)
        default:
            return ("PingFangSC-Regular", 10, 8)
        }
    }

    private static func roadLabelPriority(_ klass: String, displayZoom: Int) -> Int? {
        switch klass {
        case "motorway":
            return 0
        case "trunk":
            return 1
        case "primary":
            return 2
        case "secondary":
            return 3
        case "tertiary":
            return 4
        case "minor", "residential", "unclassified", "living_street":
            return displayZoom >= 16 ? 5 : nil
        default:
            return nil
        }
    }

    private static func lineLabelAnchor(_ geometry: NiuMVTGeometry,
                                        transform: NiuMVTRenderTransform) -> CGPoint? {
        guard case .lines = geometry.kind else { return nil }
        var best: [CGPoint] = []
        var bestLength: CGFloat = 0
        for points in geometry.paths where points.count >= 2 {
            var pixelPoints: [CGPoint] = []
            pixelPoints.reserveCapacity(points.count)
            for point in points { pixelPoints.append(transform.point(point)) }
            var length: CGFloat = 0
            for index in 1..<pixelPoints.count {
                let a = pixelPoints[index - 1]
                let b = pixelPoints[index]
                length += hypot(b.x - a.x, b.y - a.y)
            }
            if length > bestLength {
                bestLength = length
                best = pixelPoints
            }
        }
        guard bestLength >= 32, best.count >= 2 else { return nil }
        let target = bestLength / 2
        var traveled: CGFloat = 0
        for index in 1..<best.count {
            let a = best[index - 1]
            let b = best[index]
            let segment = hypot(b.x - a.x, b.y - a.y)
            if segment > 0, traveled + segment >= target {
                let t = (target - traveled) / segment
                return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
            traveled += segment
        }
        return best[best.count / 2]
    }

    private static func drawLabels(layers: [NiuMVTLayer], context: CGContext, layout: NiuMVTRenderLayout,
                                   displayZoom: Int) {
        var candidates: [NiuLabelCandidate] = []
        var order = 0
        let placeColor = color(0x453F38)
        for layer in layers where layer.name == "place" {
            let transform = layout.transform(extent: layer.extent)
            for feature in layer.features {
                guard case .points = feature.geometry.kind else { continue }
                guard let name = preferredName(feature.props) else { continue }
                let klass = (feature.props.klass ?? "").lowercased()
                let style = placeLabelStyle(klass)
                for path in feature.geometry.paths {
                    for point in path {
                        let anchor = transform.point(point)
                        candidates.append(NiuLabelCandidate(text: name, fontName: style.fontName,
                                                            fontSize: style.fontSize, color: placeColor,
                                                            anchor: anchor, priority: style.priority, order: order))
                        order += 1
                    }
                }
            }
        }
        for layer in layers where layer.name == "transportation_name" {
            let transform = layout.transform(extent: layer.extent)
            for feature in layer.features {
                guard case .lines = feature.geometry.kind else { continue }
                let klass = (feature.props.klass ?? feature.props.subclass ?? "").lowercased()
                guard let roadPriority = roadLabelPriority(klass, displayZoom: displayZoom) else { continue }
                guard let name = preferredName(feature.props) else { continue }
                guard let anchor = lineLabelAnchor(feature.geometry, transform: transform) else { continue }
                let fontSize: CGFloat
                switch roadPriority {
                case 0, 1:
                    fontSize = 10.5
                case 2, 3:
                    fontSize = 10.0
                case 4:
                    fontSize = 9.0
                default:
                    fontSize = 8.5
                }
                candidates.append(NiuLabelCandidate(text: name, fontName: "PingFangSC-Medium",
                                                    fontSize: fontSize, color: color(0x5A5148),
                                                    anchor: anchor, priority: 10 + roadPriority, order: order))
                order += 1
            }
        }
        guard !candidates.isEmpty else { return }
        candidates.sort {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.order < $1.order
        }
        let safeBounds = CGRect(x: 2, y: 2, width: layout.outputSize - 4, height: layout.outputSize - 4)
        var occupied: [CGRect] = []
        var drawn = 0
        for candidate in candidates {
            if drawn >= 18 { break }
            let font = CTFontCreateWithName(candidate.fontName as CFString, candidate.fontSize, nil)
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font,
                NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): candidate.color
            ]
            let attributed = NSAttributedString(string: candidate.text, attributes: attributes)
            let line = CTLineCreateWithAttributedString(attributed as CFAttributedString)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            guard width.isFinite, width > 0, width <= layout.outputSize - 10 else { continue }
            let baseline = CGPoint(x: candidate.anchor.x - width / 2,
                                   y: candidate.anchor.y - (ascent - descent) / 2)
            let rect = CGRect(x: baseline.x - 3, y: baseline.y - descent - 2,
                              width: width + 6, height: ascent + descent + 4)
            guard safeBounds.contains(rect) else { continue }
            if occupied.contains(where: { $0.intersects(rect) }) { continue }
            occupied.append(rect)
            context.saveGState()
            context.textMatrix = .identity
            context.textPosition = baseline
            context.setShadow(offset: CGSize(width: 0, height: 0), blur: 1.6,
                              color: color(0xFFFFFF, alpha: 0.95))
            CTLineDraw(line, context)
            context.restoreGState()
            drawn += 1
        }
    }
}

// MARK: - 独立地图导航几何与 HUD 布局（纯逻辑）

struct NiuRouteStepInput: Equatable, Sendable {
    let distanceMeters: Double
    let instruction: String
    let roadName: String

    init(distanceMeters: Double, instruction: String, roadName: String = "") {
        self.distanceMeters = distanceMeters
        self.instruction = instruction
        self.roadName = roadName
    }
}

struct NiuRouteStepGeometry: Equatable, Sendable {
    let startDistanceMeters: Double
    let distanceMeters: Double
    let instruction: String
    let cue: NiuStepCue
    var roadName: String = ""
    var maneuverMeters: Double { startDistanceMeters + (cue.atEnd ? distanceMeters : 0) }
}

/// AMap can describe a turn *after* riding the step. Keep the provider text for
/// route details, but derive the live cue once, before processing GPS samples.
struct NiuStepCue: Equatable, Sendable {
    let text: String
    let atEnd: Bool
    let approach: String

    init(_ raw: String) {
        let original = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let distance = #"(?:约\s*)?[0-9]+(?:\.[0-9]+)?\s*(?:公里|千米|米|km|m)\s*(?:后)?[\s，,、]*(?=左转|右转|向左|向右|靠左|靠右|左前方|右前方|掉头|调头|直行|到达|抵达|进入|$)"#
        guard let range = original.range(of: distance, options: .regularExpression) else {
            text = original
            atEnd = false
            approach = ""
            return
        }
        let lead = String(original[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        let action = String(original[range.upperBound...])
        atEnd = !action.isEmpty && (lead.isEmpty || ["骑行", "行驶", "步行", "直行", "前行", "行进", "前方"].contains { lead.hasSuffix($0) })
        approach = atEnd && lead.hasPrefix("沿") ? lead : ""
        text = atEnd ? action : (lead + action).trimmingCharacters(in: CharacterSet(charactersIn: " ，,、"))
    }
}

enum NiuManeuverDirection: Equatable, Sendable {
    case left
    case right
    case slightLeft
    case slightRight
    case leftBack
    case rightBack
    case straight
    case uTurn
    case rightUTurn
    case roundaboutEntry
    case roundaboutExit
    case roundaboutLeft
    case roundaboutRight
    case roundaboutStraight
    case roundaboutUTurn
    case tunnel
    case crosswalk
    case destination
    case unknown
}

/// Official NIU instrument naviType values (protocol field 100026), covering the full
/// AMap iconType -> naviType table used by the official app.
enum NiuInstrumentTurnCode {
    static let arrived = 0
    static let straight = 1
    static let left = 2
    static let right = 3
    static let slightLeft = 4
    static let slightRight = 5
    static let leftBack = 6
    static let rightBack = 7
    static let uTurn = 8
    static let waypoint = 10
    static let enterRoundabout = 11
    static let exitRoundabout = 12
    static let serviceArea = 13
    static let tollgate = 14
    static let arrive = 15
    static let tunnel = 16
    static let crosswalk = 17
    static let continueStraight = 19
    static let roundaboutLeft = 20
    static let roundaboutRight = 21
    static let roundaboutStraight = 22
    static let roundaboutUTurn = 23
    static let enterRoundaboutLeft = 24
    static let exitRoundaboutLeft = 25
    static let rightUTurn = 26
    static let roundaboutLeftV2 = 27
    static let roundaboutRightV2 = 28
    static let roundaboutStraightV2 = 29
    static let roundaboutUTurnV2 = 30
    static let unknown = 99

    static let supportedCodes: Set<Int> = [
        0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 11, 12, 13, 14, 15, 16, 17,
        19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 99
    ]

    /// Derives the instrument turn code from route instruction text (AMap, Apple Maps,
    /// or English). Returns nil when no explicit maneuver is present.
    static func forInstruction(_ instruction: String?) -> Int? {
        let raw = instruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        func has(_ keys: String...) -> Bool {
            for key in keys {
                if key.unicodeScalars.contains(where: { $0.value > 0x7F }) {
                    if raw.contains(key) { return true }
                } else if lower.contains(key) {
                    return true
                }
            }
            return false
        }
        if has("环岛", "roundabout", "traffic circle", "rotary") {
            if has("掉头", "调头", "u-turn", "uturn", "turn around") { return roundaboutUTurn }
            if has("驶出", "出口", "离开", "exit", "leave") {
                if has("左侧", "左") { return exitRoundaboutLeft }
                return exitRoundabout
            }
            if has("进入", "enter") {
                if has("左侧", "左") { return enterRoundaboutLeft }
                return enterRoundabout
            }
            if has("左转", "向左", "左侧", "left") { return roundaboutLeft }
            if has("右转", "向右", "右侧", "right") { return roundaboutRight }
            if has("直行", "直走", "straight") { return roundaboutStraight }
            return enterRoundabout
        }
        if has("途经点", "halfway point", "waypoint") { return waypoint }
        if has("服务区", "service area", "rest area") { return serviceArea }
        if has("收费站", "toll") { return tollgate }
        if has("人行横道", "斑马线", "crosswalk") { return crosswalk }
        if has("隧道", "tunnel") { return tunnel }
        // A street name after a turn can include “终点” or “Destination”.
        let ontoRoad = has("转进入", "转入", "驶入", "转至", " onto ")
        if has("到达", "抵达", "目的地就在", "arrive", "arrival", "on your left", "on your right") ||
            (!ontoRoad && has("目的地", "终点", "destination")) { return arrive }
        if has("右转掉头", "向右掉头", "右后掉头", "right and turn round", "turn right and turn round") {
            return rightUTurn
        }
        if has("掉头", "调头", "u-turn", "uturn", "turn around") { return uTurn }
        if has("左后方", "向左后方", "向左后", "左后", "left rear", "rear left", "back left") {
            return leftBack
        }
        if has("右后方", "向右后方", "向右后", "右后", "right rear", "rear right", "back right") {
            return rightBack
        }
        if has("左前方", "向左前方", "左前", "靠左", "偏左", "keep left", "slight left", "bear left",
               "left front", "left lane", "left ramp", "ramp on the left", "exit on the left") {
            return slightLeft
        }
        if has("右前方", "向右前方", "右前", "靠右", "偏右", "keep right", "slight right", "bear right",
               "right front", "right lane", "right ramp", "ramp on the right", "exit on the right") {
            return slightRight
        }
        if has("左转", "向左", "左侧", "turn left", "left turn", "take the left") { return left }
        if has("右转", "向右", "右侧", "turn right", "right turn", "take the right") { return right }
        if has("继续直行", "保持直行", "沿当前道路直行", "continue straight", "keep straight", "stay straight") {
            return continueStraight
        }
        if has("直行", "直走", "向前", "straight", "continue", "head ", "go forward") { return straight }
        return nil
    }
}

struct NiuUpcomingManeuver: Equatable, Sendable {
    let instruction: String
    let distanceMeters: Double
    let direction: NiuManeuverDirection
    let stepIndex: Int
    let startDistanceMeters: Double
    var approach: String = ""
    var roadName: String = ""

    var distanceText: String {
        if distanceMeters >= 1000 { return String(format: NiuCL("%.1f 公里"), distanceMeters / 1000) }
        return String(format: NiuCL("%.0f 米"), distanceMeters.rounded())
    }
    var guidanceText: String {
        (approach.isEmpty ? "" : approach + "，") + NiuCL("{1}后{2}", [String(describing: (distanceText)), String(describing: (instruction))])
    }
}

struct NiuRecentDestination: Codable, Equatable, Sendable, Identifiable {
    let name: String
    let area: String?
    let latitude: Double
    let longitude: Double
    /// Explicitly marked canonical WGS84 entries may be reused with AMap/display.
    /// Missing values on old history are left untouched.
    let isCanonicalWGS84: Bool?
    /// Original Apple placemark coordinates, kept only when an Apple endpoint proved a GCJ-02 shift.
    let appleNativeLatitude: Double?
    let appleNativeLongitude: Double?
    let isAppleShifted: Bool?

    init(name: String, area: String?, latitude: Double, longitude: Double,
         isCanonicalWGS84: Bool? = nil,
         appleNativeLatitude: Double? = nil,
         appleNativeLongitude: Double? = nil,
         isAppleShifted: Bool? = nil) {
        self.name = name
        self.area = area
        self.latitude = latitude
        self.longitude = longitude
        self.isCanonicalWGS84 = isCanonicalWGS84
        self.appleNativeLatitude = appleNativeLatitude
        self.appleNativeLongitude = appleNativeLongitude
        self.isAppleShifted = isAppleShifted
    }

    static let appleNativeConsistencyToleranceMeters = 50.0
    static let maximumUnshiftedNativeOffsetMeters = 50.0

    var id: String { "\(latitude)|\(longitude)|\(name)" }
    var coordinate: NiuGeoPoint { NiuGeoPoint(latitude: latitude, longitude: longitude) }
    var appleNativeCoordinate: NiuGeoPoint? {
        guard let appleNativeLatitude, let appleNativeLongitude,
              appleNativeLatitude.isFinite, appleNativeLongitude.isFinite,
              abs(appleNativeLatitude) <= 90, abs(appleNativeLongitude) <= 180,
              latitude.isFinite, longitude.isFinite,
              abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
        let native = NiuGeoPoint(latitude: appleNativeLatitude, longitude: appleNativeLongitude)
        let offset = NiuNavigationGeometry.distanceMeters(from: coordinate, to: native)
        guard offset.isFinite else { return nil }
        if isAppleShifted == true {
            guard offset >= NiuAppleRouteCoordinatePolicy.minimumPlausibleOffsetMeters,
                  offset <= NiuAppleRouteCoordinatePolicy.maximumPlausibleOffsetMeters else { return nil }
            let expected = NiuAmapCoordinate.wgs84ToGcj02(coordinate)
            let consistency = NiuNavigationGeometry.distanceMeters(from: expected, to: native)
            guard consistency.isFinite, consistency <= Self.appleNativeConsistencyToleranceMeters else { return nil }
        } else {
            guard offset <= Self.maximumUnshiftedNativeOffsetMeters else { return nil }
        }
        return native
    }
}

enum NiuRecentDestinationCoordinates {
    /// Apple requests reuse retained native coordinates; only explicitly proven Apple-shifted
    /// entries without native coordinates are restored to GCJ-02. Legacy/AMap entries stay as stored.
    static func appleRequestCoordinate(for recent: NiuRecentDestination) -> NiuGeoPoint {
        if let native = recent.appleNativeCoordinate { return native }
        if recent.isCanonicalWGS84 == true, recent.isAppleShifted == true {
            return NiuAmapCoordinate.wgs84ToGcj02(recent.coordinate)
        }
        return recent.coordinate
    }

    static func canonicalWGS84(for recent: NiuRecentDestination) -> NiuGeoPoint? {
        recent.isCanonicalWGS84 == true ? recent.coordinate : nil
    }

    /// Legacy entries without a frame marker keep their previous behavior. New entries explicitly
    /// marked non-canonical must not be silently passed to AMap as WGS84.
    static func amapWGS84Coordinate(for recent: NiuRecentDestination) -> NiuGeoPoint? {
        if recent.isCanonicalWGS84 == false { return nil }
        return recent.coordinate
    }
}

enum NiuRecentDestinationsStore {
    static let key = "niu.map.recentDestinations.v1"
    static let maximumCount = 10
    static let coordinateToleranceMeters = 10.0

    static func load(defaults: UserDefaults = .standard) -> [NiuRecentDestination] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([NiuRecentDestination].self, from: data) else { return [] }
        return Array(decoded.filter {
            $0.latitude.isFinite && $0.longitude.isFinite &&
                abs($0.latitude) <= 90 && abs($0.longitude) <= 180 &&
                !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.prefix(maximumCount))
    }

    private static func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func mergedAppleMetadata(destination: NiuRecentDestination,
                                            existing: NiuRecentDestination?) -> (canonical: Bool?, native: NiuGeoPoint?, shifted: Bool?) {
        let newProvenShifted = destination.isCanonicalWGS84 == true && destination.isAppleShifted == true
        let canonical: Bool? = {
            if destination.isCanonicalWGS84 == true { return true }
            if existing?.isCanonicalWGS84 == true { return true }
            return destination.isCanonicalWGS84
        }()
        let native: NiuGeoPoint? = {
            if newProvenShifted, let native = destination.appleNativeCoordinate { return native }
            if let existingNative = existing?.appleNativeCoordinate { return existingNative }
            return destination.appleNativeCoordinate
        }()
        let shifted: Bool? = {
            if newProvenShifted { return true }
            if existing?.isAppleShifted == true, existing?.appleNativeCoordinate != nil || native != nil { return true }
            if destination.isAppleShifted == true, native != nil { return true }
            return destination.isAppleShifted ?? existing?.isAppleShifted
        }()
        return (canonical, native, shifted)
    }

    @discardableResult
    static func record(_ destination: NiuRecentDestination, defaults: UserDefaults = .standard) -> [NiuRecentDestination] {
        guard destination.latitude.isFinite, destination.longitude.isFinite,
              abs(destination.latitude) <= 90, abs(destination.longitude) <= 180 else { return load(defaults: defaults) }
        let loaded = load(defaults: defaults)
        let trimmedName = normalizedName(destination.name)
        let finalName = trimmedName.isEmpty ? NiuCL("已选终点") : trimmedName
        let trimmedArea = destination.area?.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalMatch = loaded.first {
            NiuNavigationGeometry.distanceMeters(from: destination.coordinate, to: $0.coordinate) <= coordinateToleranceMeters
        }
        let legacyNativeMatch: NiuRecentDestination? = {
            guard destination.isCanonicalWGS84 == true,
                  destination.isAppleShifted == true,
                  let native = destination.appleNativeCoordinate else { return nil }
            return loaded.first {
                normalizedName($0.name) == finalName &&
                    $0.isCanonicalWGS84 != true &&
                    NiuNavigationGeometry.distanceMeters(from: $0.coordinate, to: native) <= coordinateToleranceMeters
            }
        }()
        let existingArea = canonicalMatch?.area ?? legacyNativeMatch?.area
        let area = trimmedArea?.isEmpty == false ? trimmedArea : existingArea
        let metadata = mergedAppleMetadata(destination: destination, existing: canonicalMatch)
        let item = NiuRecentDestination(
            name: finalName,
            area: area,
            latitude: destination.latitude,
            longitude: destination.longitude,
            isCanonicalWGS84: metadata.canonical,
            appleNativeLatitude: metadata.native?.latitude,
            appleNativeLongitude: metadata.native?.longitude,
            isAppleShifted: metadata.shifted
        )
        let provenNative = item.isCanonicalWGS84 == true && item.isAppleShifted == true
            ? item.appleNativeCoordinate : nil
        var items = loaded.filter { existing in
            if NiuNavigationGeometry.distanceMeters(from: item.coordinate, to: existing.coordinate) <= coordinateToleranceMeters {
                return false
            }
            if let provenNative,
               normalizedName(existing.name) == finalName,
               existing.isCanonicalWGS84 != true,
               NiuNavigationGeometry.distanceMeters(from: existing.coordinate, to: provenNative) <= coordinateToleranceMeters {
                return false
            }
            return true
        }
        items.insert(item, at: 0)
        if items.count > maximumCount { items.removeSubrange(maximumCount..<items.count) }
        save(items, defaults: defaults)
        return items
    }

    /// Update an existing recent in place when a reroute later proves its coordinate frame.
    /// Never inserts or resurrects a destination the user already deleted.
    @discardableResult
    static func updateExisting(_ destination: NiuRecentDestination, defaults: UserDefaults = .standard) -> [NiuRecentDestination] {
        guard destination.latitude.isFinite, destination.longitude.isFinite,
              abs(destination.latitude) <= 90, abs(destination.longitude) <= 180 else { return load(defaults: defaults) }
        let loaded = load(defaults: defaults)
        let finalName = normalizedName(destination.name)
        let canonicalIndex = loaded.firstIndex {
            NiuNavigationGeometry.distanceMeters(from: destination.coordinate, to: $0.coordinate) <= coordinateToleranceMeters
        }
        let nativeIndex: Int? = {
            guard destination.isCanonicalWGS84 == true,
                  destination.isAppleShifted == true,
                  let native = destination.appleNativeCoordinate else { return nil }
            return loaded.firstIndex {
                normalizedName($0.name) == finalName &&
                    $0.isCanonicalWGS84 != true &&
                    NiuNavigationGeometry.distanceMeters(from: $0.coordinate, to: native) <= coordinateToleranceMeters
            }
        }()
        guard let index = canonicalIndex ?? nativeIndex else { return loaded }
        let existing = loaded[index]
        let trimmedArea = destination.area?.trimmingCharacters(in: .whitespacesAndNewlines)
        let area = trimmedArea?.isEmpty == false ? trimmedArea : existing.area
        let metadata = mergedAppleMetadata(destination: destination, existing: existing)
        let name = normalizedName(existing.name).isEmpty
            ? (finalName.isEmpty ? NiuCL("已选终点") : finalName)
            : existing.name
        let updated = NiuRecentDestination(
            name: name,
            area: area,
            latitude: destination.latitude,
            longitude: destination.longitude,
            isCanonicalWGS84: metadata.canonical,
            appleNativeLatitude: metadata.native?.latitude,
            appleNativeLongitude: metadata.native?.longitude,
            isAppleShifted: metadata.shifted
        )
        var items: [NiuRecentDestination] = []
        items.reserveCapacity(loaded.count)
        for (entryIndex, entry) in loaded.enumerated() {
            if entryIndex == index {
                items.append(updated)
            } else if let nativeIndex, entryIndex == nativeIndex,
                      normalizedName(entry.name) == normalizedName(updated.name),
                      entry.isCanonicalWGS84 != true {
                continue
            } else {
                items.append(entry)
            }
        }
        save(items, defaults: defaults)
        return items
    }

    @discardableResult
    static func remove(_ destination: NiuRecentDestination, defaults: UserDefaults = .standard) -> [NiuRecentDestination] {
        let items = load(defaults: defaults).filter { $0.id != destination.id }
        save(items, defaults: defaults)
        return items
    }

    @discardableResult
    static func clear(defaults: UserDefaults = .standard) -> [NiuRecentDestination] {
        defaults.removeObject(forKey: key)
        return []
    }

    private static func save(_ items: [NiuRecentDestination], defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: key)
    }
}

enum NiuVoiceGuidanceSettings {
    static let enabledKey = "niu.map.voiceGuidance.enabled.v1"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
    }
}

enum NiuVoiceApproachStage: Int, Equatable, Sendable {
    case far = 0
    case near = 1
    case arrival = 2
}

struct NiuVoiceDecision: Equatable, Sendable {
    let token: String
    let text: String
    let languageCode: String
    let stage: NiuVoiceApproachStage
}

enum NiuVoiceGuidancePolicy {
    static let farThresholdMeters = 200.0
    static let nearThresholdMeters = 40.0
    static let destinationThresholdMeters = 15.0

    static func decision(maneuver: NiuUpcomingManeuver?, distanceToDestinationMeters: Double,
                         isStale: Bool, isOffRoute: Bool) -> NiuVoiceDecision? {
        guard !isStale, !isOffRoute else { return nil }
        if distanceToDestinationMeters.isFinite, distanceToDestinationMeters >= 0,
           distanceToDestinationMeters < destinationThresholdMeters {
            return NiuVoiceDecision(token: "arrival", text: NiuCL("即将到达目的地"),
                                    languageCode: "zh-CN", stage: .arrival)
        }
        guard let maneuver, maneuver.distanceMeters.isFinite, maneuver.distanceMeters >= 0 else { return nil }
        let stage: NiuVoiceApproachStage
        if maneuver.distanceMeters <= nearThresholdMeters {
            stage = .near
        } else if maneuver.distanceMeters <= farThresholdMeters {
            stage = .far
        } else {
            return nil
        }
        let meters = max(0, Int(maneuver.distanceMeters.rounded()))
        let language = languageCode(for: maneuver.instruction)
        let text: String
        if language == "zh-CN" {
            text = NiuCL("前方{1}米，{2}", [String(describing: (meters)), String(describing: (maneuver.instruction))])
        } else {
            text = "In \(meters) meters, \(maneuver.instruction)"
        }
        let stepDistance = Int((maneuver.startDistanceMeters * 10).rounded())
        return NiuVoiceDecision(token: "\(maneuver.stepIndex)|\(stepDistance)|\(stage.rawValue)",
                                text: text, languageCode: language, stage: stage)
    }

    static func languageCode(for instruction: String) -> String {
        if instruction.unicodeScalars.contains(where: { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) ||
                (0x3400...0x4DBF).contains(scalar.value) ||
                (0x3000...0x303F).contains(scalar.value)
        }) { return "zh-CN" }
        return "en-US"
    }
}

struct NiuRouteProgress: Equatable, Sendable {
    let traveledMeters: Double
    let totalMeters: Double
    let remainingMeters: Double
    let fraction: Double
    let distanceFromRouteMeters: Double
    let segmentBearingDegrees: Double?
    let isDegenerate: Bool
}

enum NiuRouteWarningPolicy {
    static func isOffRoute(following: Bool, progress: NiuRouteProgress, threshold: Double) -> Bool {
        following && !progress.isDegenerate && progress.distanceFromRouteMeters > threshold
    }
}

struct NiuRouteGeometry: Equatable, Sendable {
    let points: [NiuGeoPoint]
    let cumulativeMeters: [Double]
    let steps: [NiuRouteStepGeometry]
    let totalMeters: Double
    let expectedTravelTime: TimeInterval

    init?(points: [NiuGeoPoint], steps: [NiuRouteStepInput], expectedTravelTime: TimeInterval) {
        let valid = points.filter {
            $0.latitude.isFinite && $0.longitude.isFinite &&
                abs($0.latitude) <= 90 && abs($0.longitude) <= 180
        }
        guard !valid.isEmpty else { return nil }
        var cumulative = [Double](repeating: 0, count: valid.count)
        if valid.count > 1 {
            for index in 1..<valid.count {
                cumulative[index] = cumulative[index - 1] +
                    NiuNavigationGeometry.distanceMeters(from: valid[index - 1], to: valid[index])
            }
        }
        self.points = valid
        self.cumulativeMeters = cumulative
        self.totalMeters = cumulative.last ?? 0
        var accumulated = 0.0
        var stepGeometry: [NiuRouteStepGeometry] = []
        for step in steps {
            let distance = step.distanceMeters.isFinite ? max(0, step.distanceMeters) : 0
            stepGeometry.append(NiuRouteStepGeometry(startDistanceMeters: accumulated,
                                                      distanceMeters: distance,
                                                      instruction: step.instruction,
                                                      cue: NiuStepCue(step.instruction),
                                                      roadName: step.roadName))
            accumulated += distance
        }
        self.steps = stepGeometry
        self.expectedTravelTime = expectedTravelTime.isFinite ? max(0, expectedTravelTime) : 0
    }

    func progress(at coordinate: NiuGeoPoint) -> NiuRouteProgress? {
        NiuNavigationGeometry.progress(of: coordinate, in: self)
    }

    func remainingPolyline(at coordinate: NiuGeoPoint, maxDistance: Double) -> [NiuGeoPoint] {
        guard let p = progress(at: coordinate), !p.isDegenerate, p.traveledMeters > 0,
              p.distanceFromRouteMeters <= maxDistance else { return points }
        guard let next = cumulativeMeters.firstIndex(where: { $0 > p.traveledMeters }) else {
            return Array(points.suffix(1))
        }
        let t = (p.traveledMeters - cumulativeMeters[next - 1]) /
            (cumulativeMeters[next] - cumulativeMeters[next - 1])
        let a = points[next - 1], b = points[next]
        let match = NiuGeoPoint(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                longitude: a.longitude + (b.longitude - a.longitude) * t)
        return [match] + Array(points[next...])
    }

    func upcomingManeuver(traveledMeters: Double) -> NiuUpcomingManeuver? {
        NiuNavigationGeometry.upcomingManeuver(in: self, traveledMeters: traveledMeters)
    }
}

enum NiuNavigationGeometry {
    static let metersPerDegreeLatitude = 111_320.0

    static func distanceMeters(from a: NiuGeoPoint, to b: NiuGeoPoint) -> Double {
        let earthRadius = 6_371_000.0
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLat = (b.latitude - a.latitude) * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let sinLat = sin(dLat / 2)
        let sinLon = sin(dLon / 2)
        let h = sinLat * sinLat + cos(lat1) * cos(lat2) * sinLon * sinLon
        return 2 * earthRadius * atan2(sqrt(max(0, h)), sqrt(max(0, 1 - h)))
    }

    static func normalizedHeading(_ heading: Double) -> Double {
        guard heading.isFinite else { return 0 }
        let value = heading.truncatingRemainder(dividingBy: 360)
        return value < 0 ? value + 360 : value
    }

    static func angularDelta(from: Double, to: Double) -> Double {
        let start = normalizedHeading(from)
        let end = normalizedHeading(to)
        var delta = end - start
        if delta > 180 { delta -= 360 } else if delta < -180 { delta += 360 }
        return delta
    }

    static func resolvedHeading(previous: Double?, candidate: Double, jitterThreshold: Double = 6) -> Double {
        let normalized = normalizedHeading(candidate)
        guard let previous, previous.isFinite else { return normalized }
        let prior = normalizedHeading(previous)
        let delta = angularDelta(from: prior, to: normalized)
        if abs(delta) < jitterThreshold { return prior }
        return normalizedHeading(prior + delta)
    }

    static func bearingDegrees(from a: NiuGeoPoint, to b: NiuGeoPoint) -> Double? {
        guard a.latitude.isFinite, a.longitude.isFinite, b.latitude.isFinite, b.longitude.isFinite else { return nil }
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        guard x.isFinite, y.isFinite, abs(x) > 1e-12 || abs(y) > 1e-12 else { return nil }
        return normalizedHeading(atan2(y, x) * 180 / .pi)
    }

    static func offsetCoordinate(from coordinate: NiuGeoPoint, headingDegrees: Double, distanceMeters: Double) -> NiuGeoPoint {
        let heading = normalizedHeading(headingDegrees) * .pi / 180
        let latRad = coordinate.latitude * .pi / 180
        let north = cos(heading) * distanceMeters
        let east = sin(heading) * distanceMeters
        let dLat = north / metersPerDegreeLatitude
        let dLon = east / (metersPerDegreeLatitude * max(0.2, cos(latRad)))
        return NiuGeoPoint(latitude: coordinate.latitude + dLat, longitude: coordinate.longitude + dLon)
    }

    static func progress(of coordinate: NiuGeoPoint, in geometry: NiuRouteGeometry) -> NiuRouteProgress? {
        let points = geometry.points
        guard !points.isEmpty else { return nil }
        let total = max(0, geometry.totalMeters)
        let cumulative = geometry.cumulativeMeters
        if points.count < 2 || total <= 0.001 {
            let nearest = points.map { distanceMeters(from: $0, to: coordinate) }.min() ?? 0
            return NiuRouteProgress(traveledMeters: 0, totalMeters: total, remainingMeters: total,
                                    fraction: 0, distanceFromRouteMeters: nearest,
                                    segmentBearingDegrees: nil, isDegenerate: true)
        }
        let metersPerDegLon = max(1.0, metersPerDegreeLatitude * cos(coordinate.latitude * .pi / 180))
        var bestDistanceSq = Double.greatestFiniteMagnitude
        var bestTraveled = 0.0
        var bestBearing: Double?
        var bestPointDistance = Double.greatestFiniteMagnitude
        var foundSegment = false
        for index in 0..<(points.count - 1) {
            let a = points[index]
            let b = points[index + 1]
            let segmentLength = cumulative[index + 1] - cumulative[index]
            if !(segmentLength > 0.001) { continue }
            let ax = (a.longitude - coordinate.longitude) * metersPerDegLon
            let ay = (a.latitude - coordinate.latitude) * metersPerDegreeLatitude
            let bx = (b.longitude - coordinate.longitude) * metersPerDegLon
            let by = (b.latitude - coordinate.latitude) * metersPerDegreeLatitude
            let dx = bx - ax
            let dy = by - ay
            let lengthSq = dx * dx + dy * dy
            if !(lengthSq > 0) { continue }
            let rawT = -(ax * dx + ay * dy) / lengthSq
            let t = min(1, max(0, rawT))
            let qx = ax + dx * t
            let qy = ay + dy * t
            let distSq = qx * qx + qy * qy
            if distSq < bestDistanceSq {
                bestDistanceSq = distSq
                bestTraveled = cumulative[index] + segmentLength * t
                bestBearing = bearingDegrees(from: a, to: b)
                bestPointDistance = sqrt(max(0, distSq))
                foundSegment = true
            }
        }
        guard foundSegment else {
            let nearest = points.map { distanceMeters(from: $0, to: coordinate) }.min() ?? 0
            return NiuRouteProgress(traveledMeters: 0, totalMeters: total, remainingMeters: total,
                                    fraction: 0, distanceFromRouteMeters: nearest,
                                    segmentBearingDegrees: nil, isDegenerate: true)
        }
        let traveled = min(max(0, bestTraveled), total)
        let fraction = total > 0 ? min(1, max(0, traveled / total)) : 0
        return NiuRouteProgress(traveledMeters: traveled, totalMeters: total,
                                remainingMeters: max(0, total - traveled), fraction: fraction,
                                distanceFromRouteMeters: bestPointDistance,
                                segmentBearingDegrees: bestBearing, isDegenerate: false)
    }

    static func upcomingManeuver(in geometry: NiuRouteGeometry, traveledMeters: Double) -> NiuUpcomingManeuver? {
        let traveled = max(0, traveledMeters)
        for (index, step) in geometry.steps.enumerated() {
            let instruction = step.cue.text
            guard !instruction.isEmpty else { continue }
            guard step.maneuverMeters > traveled + 0.001 else { continue }
            return NiuUpcomingManeuver(instruction: instruction,
                                       distanceMeters: step.maneuverMeters - traveled,
                                       direction: direction(for: instruction),
                                       stepIndex: index,
                                       startDistanceMeters: step.startDistanceMeters,
                                       approach: step.cue.approach,
                                       roadName: step.roadName)
        }
        return nil
    }

    static func direction(for instruction: String) -> NiuManeuverDirection {
        guard let code = NiuInstrumentTurnCode.forInstruction(instruction) else { return .unknown }
        switch code {
        case NiuInstrumentTurnCode.slightLeft:
            return .slightLeft
        case NiuInstrumentTurnCode.slightRight:
            return .slightRight
        case NiuInstrumentTurnCode.left:
            return .left
        case NiuInstrumentTurnCode.right:
            return .right
        case NiuInstrumentTurnCode.leftBack:
            return .leftBack
        case NiuInstrumentTurnCode.rightBack:
            return .rightBack
        case NiuInstrumentTurnCode.uTurn:
            return .uTurn
        case NiuInstrumentTurnCode.rightUTurn:
            return .rightUTurn
        case NiuInstrumentTurnCode.enterRoundabout, NiuInstrumentTurnCode.enterRoundaboutLeft:
            return .roundaboutEntry
        case NiuInstrumentTurnCode.exitRoundabout, NiuInstrumentTurnCode.exitRoundaboutLeft:
            return .roundaboutExit
        case NiuInstrumentTurnCode.roundaboutLeft, NiuInstrumentTurnCode.roundaboutLeftV2:
            return .roundaboutLeft
        case NiuInstrumentTurnCode.roundaboutRight, NiuInstrumentTurnCode.roundaboutRightV2:
            return .roundaboutRight
        case NiuInstrumentTurnCode.roundaboutStraight, NiuInstrumentTurnCode.roundaboutStraightV2:
            return .roundaboutStraight
        case NiuInstrumentTurnCode.roundaboutUTurn, NiuInstrumentTurnCode.roundaboutUTurnV2:
            return .roundaboutUTurn
        case NiuInstrumentTurnCode.tunnel:
            return .tunnel
        case NiuInstrumentTurnCode.crosswalk:
            return .crosswalk
        case NiuInstrumentTurnCode.arrive, NiuInstrumentTurnCode.arrived,
             NiuInstrumentTurnCode.waypoint, NiuInstrumentTurnCode.serviceArea,
             NiuInstrumentTurnCode.tollgate:
            return .destination
        case NiuInstrumentTurnCode.straight, NiuInstrumentTurnCode.continueStraight:
            return .straight
        default:
            return .unknown
        }
    }
}

struct NiuNavigationHUDLayout: Equatable {
    let compact: Bool
    let inset: CGFloat
    let speedBadgeRect: CGRect
    let navigationCardRect: CGRect
    let progressTrackX: CGFloat
    let progressTrackTopY: CGFloat
    let progressTrackBottomY: CGFloat
    let speedFontSize: CGFloat
    let speedUnitFontSize: CGFloat
    let distanceFontSize: CGFloat
    let instructionFontSize: CGFloat
    let cardCornerRadius: CGFloat
    let cardIconLeftPadding: CGFloat
    let cardTextLeftInset: CGFloat
    let cardTextRightInset: CGFloat
    let cardIconPointSize: CGFloat
    let arrivalFontSize: CGFloat
    let arrivalPillPaddingHorizontal: CGFloat
    let arrivalPillHeight: CGFloat

    // Scale the overlay independently of the map. Very short or narrow
    // outputs retain at least a 345 × 192 logical canvas.
    static func renderScale(for size: CGSize) -> CGFloat {
        let limit = min(size.width / 345, size.height / 192)
        return min(limit, max(1, min(size.width / 560, size.height / 236)))
    }

    func weatherFrame(in size: CGSize, measuredWidth: CGFloat, occupiedUntil: CGFloat,
                      leftShift: CGFloat = 0, vertical: CGFloat = 0) -> CGRect {
        let right = size.width - inset
        let gap: CGFloat = compact ? 8 : 10
        let height = navigationCardRect.height
        if right - measuredWidth >= occupiedUntil + gap {
            let left = max(inset, occupiedUntil + gap, right - measuredWidth - max(0, leftShift))
            let top = min(max(0, size.height - 2 * height - inset - gap), max(0, navigationCardRect.minY + vertical))
            return CGRect(x: left, y: top,
                          width: measuredWidth, height: height)
        }
        // Keep the centre clear for the vehicle and leave the map credits visible.
        return CGRect(x: inset, y: size.height - 30 - height,
                      width: min(measuredWidth, size.width / 2 - inset - 18), height: height)
    }

    func arrivalFrame(in size: CGSize, measuredWidth: CGFloat, weather: CGRect?) -> CGRect {
        let lowerLeft = weather?.minX == inset
        let available = size.width / 2 - inset - 18
        let width = min(available, measuredWidth)
        return CGRect(x: size.width - inset - width,
                      y: size.height - (lowerLeft ? 30 : inset) - navigationCardRect.height,
                      width: width, height: navigationCardRect.height)
    }

    func trackEnd(above weather: CGRect?) -> CGFloat {
        guard let weather, weather.minX == inset else { return progressTrackBottomY }
        return min(progressTrackBottomY, weather.minY - 14)
    }

    static func make(in size: CGSize, showSpeed: Bool = true) -> NiuNavigationHUDLayout {
        let width: CGFloat = max(120, size.width.isFinite ? size.width : 345)
        let height: CGFloat = max(100, size.height.isFinite ? size.height : 255)
        let compact: Bool = width < 550
        let inset: CGFloat = compact ? 10 : 12
        let badgeSize: CGFloat = compact ? 48 : 58
        let gap: CGFloat = compact ? 8 : 10
        let cardHeight = badgeSize
        let availableCardWidth: CGFloat = width - inset * 2 - badgeSize - gap
        let cardWidth: CGFloat = compact ? max(96, min(176, availableCardWidth)) : 198
        let badgeRect = CGRect(x: inset, y: inset, width: badgeSize, height: badgeSize)
        let cardRect = CGRect(x: showSpeed ? badgeRect.maxX + gap : badgeRect.minX,
                              y: inset,
                              width: cardWidth, height: cardHeight)
        let trackTop: CGFloat = badgeRect.maxY + (compact ? 10 : 12)
        let trackBottom: CGFloat = max(trackTop + 24, height - inset - (compact ? 34 : 38))
        return NiuNavigationHUDLayout(
            compact: compact,
            inset: inset,
            speedBadgeRect: badgeRect,
            navigationCardRect: cardRect,
            progressTrackX: badgeRect.midX,
            progressTrackTopY: trackTop,
            progressTrackBottomY: trackBottom,
            speedFontSize: compact ? 25 : 30,
            speedUnitFontSize: compact ? 10 : 11,
            distanceFontSize: compact ? 20 : 25,
            instructionFontSize: compact ? 12 : 14,
            cardCornerRadius: compact ? 12 : 14,
            cardIconLeftPadding: compact ? 7 : 10,
            cardTextLeftInset: compact ? 34 : 42,
            cardTextRightInset: compact ? 7 : 9,
            cardIconPointSize: compact ? 20 : 24,
            arrivalFontSize: compact ? 10 : 11.5,
            arrivalPillPaddingHorizontal: compact ? 8 : 10,
            arrivalPillHeight: compact ? 22 : 24
        )
    }
}

// MARK: - 路线服务、共享路线 DTO 与偏航重算策略

enum NiuRouteProvider: String, CaseIterable, Sendable {
    case apple
    case amap

    var title: String { self == .apple ? NiuCL("Apple 地图") : NiuCL("高德地图") }
    var detail: String {
        switch self {
        case .apple: return NiuCL("使用 Apple 地图搜索与路线；底图独立于路线，可在 OpenFreeMap（该路线默认）与高德地图之间切换，底图偏好按路线服务分别保存。")
        case .amap: return NiuCL("使用高德地图搜索与路线（Web 服务）；该路线下底图默认高德底图，可切换为 OpenFreeMap，底图偏好按路线服务分别保存。Key 保存在本机钥匙串（仅本设备、不同步），清空即可删除，不写日志。失败时显示路线示意。")
        }
    }
}

enum NiuMapAppearanceMode: String, CaseIterable, Sendable {
    case auto
    case day
    case night

    var title: String {
        switch self {
        case .auto: return NiuCL("自动")
        case .day: return NiuCL("日间")
        case .night: return NiuCL("夜间")
        }
    }

    /// Unknown or corrupted persisted values safely fall back to follow-system.
    static func stored(_ raw: String?) -> NiuMapAppearanceMode {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.isEmpty else { return .auto }
        return NiuMapAppearanceMode(rawValue: value) ?? .auto
    }

    func isNight(systemDark: Bool) -> Bool {
        switch self {
        case .auto: return systemDark
        case .day: return false
        case .night: return true
        }
    }
}

/// Separate persisted display mode for the independent map only; never changes other modes.
enum NiuMapAppearanceSettings {
    static let key = "niu.map.appearance.v1"

    static func mode(defaults: UserDefaults = .standard) -> NiuMapAppearanceMode {
        NiuMapAppearanceMode.stored(defaults.string(forKey: key))
    }

    static func setMode(_ mode: NiuMapAppearanceMode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: key)
    }
}

/// Independent map temporary basemap cache/preload switch. Default on; an explicit
/// stored false persists. AMap keeps its existing bounded static basemap reuse;
/// OpenFreeMap uses this switch for viewport-first visible tiles and bounded
/// forward parent-tile prefetch during live navigation. Never promises offline maps.
enum NiuMapBasemapCacheSettings {
    static let key = "niu.map.basemapCachePreload.v1"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: key)
    }
}

/// 旧的 OpenStreetMap 街道底图开关，仅保留用于读取旧偏好键；不再决定底图选择。
/// 缺失、损坏或明确关闭均迁移为 OpenFreeMap，不再回落到 Apple 底图。
enum NiuMapOSMBasemapSettings {
    static let key = "niu.map.osmBasemap.v1"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: key)
    }
}

/// 独立地图街道底图偏好，按路线服务（Apple 地图 / 高德地图）分别保存。
/// 仅保留 OpenFreeMap 与高德地图两种底图；Apple 仅作为路线服务保留。
enum NiuStreetBasemap: String, CaseIterable {
    case openFreeMap
    case amap
}

enum NiuStreetBasemapSettings {
    /// Apple 地图路线下的底图偏好（沿用旧版全局键，保留已有设置）。
    static let key = "niu.map.streetBasemap.v1"
    /// 高德地图路线下单独保存的底图偏好。
    static let amapKey = "niu.map.streetBasemap.amap.v1"

    static func storageKey(for provider: NiuRouteProvider) -> String {
        provider == .amap ? amapKey : key
    }

    static func defaultBasemap(for provider: NiuRouteProvider) -> NiuStreetBasemap {
        provider == .amap ? .amap : .openFreeMap
    }

    /// 按路线服务分别读取底图偏好：Apple 地图默认 OpenFreeMap，高德地图默认高德底图。
    /// 仅接受仍受支持的 OpenFreeMap / 高德；旧的 Apple、旧 OSM 关闭、缺失或损坏值均回落各自默认值。
    static func load(for provider: NiuRouteProvider, defaults: UserDefaults = .standard) -> NiuStreetBasemap {
        if let raw = defaults.string(forKey: storageKey(for: provider)),
           let saved = NiuStreetBasemap(rawValue: raw) {
            return saved
        }
        return defaultBasemap(for: provider)
    }

    static func save(_ value: NiuStreetBasemap, for provider: NiuRouteProvider,
                     defaults: UserDefaults = .standard) {
        defaults.set(value.rawValue, forKey: storageKey(for: provider))
    }
}

struct NiuRouteLineStyle {
    let core: String
    let edge: String
    let mainCore: String
    let mainEdge: String
    let scale: Double
    var width: Double { 7 * scale }
    var outerWidth: Double { width + max(2, 3 * scale) }
    var mainWidth: Double { 10 * scale }
    var mainOuterWidth: Double { 14 * scale }

    init(night: Bool, viewportWidth: Double) {
        scale = min(2, max(0.6, viewportWidth / 800))
        core = night ? "#A9CEFF" : "#BDD6FF"
        edge = night ? "#153056" : "#29477B"
        mainCore = night ? "#54D694" : "#86D780"
        mainEdge = night ? "#679FFC" : "#2458CC"
    }
}

struct NiuMapInfoBoxColors {
    let background: String
    let text: String
    let accent: String
    let warning: String

    static func palette(night: Bool) -> Self {
        night ? Self(background: "#091321", text: "#FFFFFF", accent: "#76FFDE", warning: "#FFD166")
              : Self(background: "#FFFFFF", text: "#091321", accent: "#004C50", warning: "#702400")
    }
}

/// 0...100 percent transparent; default 34% transparent => background alpha 0.66.
enum NiuMapInfoBoxSettings {
    private static let showSpeedKey = "niu.map.showSpeed"
    private static let bleWhiteDotKey = "niu.map.ble.useInstrumentDot"
    private static let bleNiuNavigationPromptKey = "niu.map.ble.useNiuNavigationPrompt"
    // Keep in sync with NiuBLENavigationPromptSettings.enabledKey.

    static func useBLEWhiteDot(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: bleWhiteDotKey) as? Bool ?? true
    }

    static func setUseBLEWhiteDot(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: bleWhiteDotKey)
    }

    static func useBLENiuNavigationPrompt(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: bleNiuNavigationPromptKey) as? Bool ?? true
    }

    static func setUseBLENiuNavigationPrompt(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: bleNiuNavigationPromptKey)
    }

    static func showSpeed(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: showSpeedKey) as? Bool ?? true
    }

    static func setShowSpeed(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: showSpeedKey)
    }

    static let key = "niu.map.infoBoxTransparency.v1"
    static let defaultTransparencyPercent: Double = 34.0
    static let minimumTransparencyPercent: Double = 0.0
    static let maximumTransparencyPercent: Double = 100.0

    static func normalizedTransparencyPercent(_ raw: Double) -> Double {
        guard raw.isFinite else { return defaultTransparencyPercent }
        return min(maximumTransparencyPercent, max(minimumTransparencyPercent, raw))
    }

    static func transparencyPercent(defaults: UserDefaults = .standard) -> Double {
        guard let number = defaults.object(forKey: key) as? NSNumber else {
            return defaultTransparencyPercent
        }
        let raw = number.doubleValue
        guard raw.isFinite else { return defaultTransparencyPercent }
        return normalizedTransparencyPercent(raw)
    }

    static func setTransparencyPercent(_ percent: Double, defaults: UserDefaults = .standard) {
        defaults.set(normalizedTransparencyPercent(percent), forKey: key)
    }

    static func backgroundAlpha(forTransparencyPercent percent: Double) -> Double {
        1.0 - normalizedTransparencyPercent(percent) / 100.0
    }
}

enum NiuAmapVehicleMode: String, CaseIterable, Sendable {
    case bicycle
    case electrobike
    case motor

    var title: String {
        switch self {
        case .bicycle: return NiuCL("自行车")
        case .electrobike: return NiuCL("电动自行车/电摩")
        case .motor: return NiuCL("摩托车")
        }
    }
    var apiPath: String {
        switch self {
        case .bicycle: return "bicycling"
        case .electrobike: return "electrobike"
        case .motor: return "motor"
        }
    }
    var alternativeRouteValue: Int? {
        switch self {
        case .bicycle: return 3
        case .electrobike: return 3
        case .motor: return 1
        }
    }
}

struct NiuRouteOption: Equatable, Sendable {
    let geometry: NiuRouteGeometry
    let name: String?
    let durationSeconds: TimeInterval?
    let notes: String?
    let provider: NiuRouteProvider
    /// True when Apple route geometry was converted from GCJ-02 to WGS-84.
    let coordinateNormalized: Bool
    /// True when the geometry is known to be in WGS-84 (normalized or already aligned).
    let coordinateUsesWGS84: Bool

    init(geometry: NiuRouteGeometry, name: String?, durationSeconds: TimeInterval?,
         notes: String?, provider: NiuRouteProvider,
         coordinateNormalized: Bool = false, coordinateUsesWGS84: Bool = false) {
        self.geometry = geometry
        self.name = name
        self.durationSeconds = durationSeconds
        self.notes = notes
        self.provider = provider
        self.coordinateNormalized = coordinateNormalized
        self.coordinateUsesWGS84 = coordinateUsesWGS84
    }
}

enum NiuRouteProviderSettings {
    static let providerKey = "niu.map.routeProvider.v1"
    static let amapVehicleKey = "niu.map.amapVehicle.v1"
    static let amapConsentKey = "niu.map.amapConsent.v1"
    private static let amapPromptHandledKey = "niu.map.amapPromptHandled.v1"
    static let openMeteoWeatherKey = "niu.map.openMeteoWeather.v1"

    static func provider(defaults: UserDefaults = .standard) -> NiuRouteProvider {
        defaults.string(forKey: providerKey).flatMap(NiuRouteProvider.init(rawValue:)) ?? .apple
    }
    static func setProvider(_ provider: NiuRouteProvider, defaults: UserDefaults = .standard) {
        defaults.set(provider.rawValue, forKey: providerKey)
    }
    static func amapVehicle(defaults: UserDefaults = .standard) -> NiuAmapVehicleMode {
        defaults.string(forKey: amapVehicleKey).flatMap(NiuAmapVehicleMode.init(rawValue:)) ?? .electrobike
    }
    static func setAmapVehicle(_ mode: NiuAmapVehicleMode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: amapVehicleKey)
    }
    static func amapConsent(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: amapConsentKey)
    }
    static func setAmapConsent(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: amapConsentKey)
    }

    static func shouldPromptForAmap(mode: NiuProjectionSourceMode, defaults: UserDefaults = .standard) -> Bool {
        mode == .liveMap && !amapConsent(defaults: defaults) && !defaults.bool(forKey: amapPromptHandledKey)
    }

    static func markAmapPromptHandled(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: amapPromptHandledKey)
    }
    /// Defaults on only when this Open-Meteo key is absent; an explicit stored false sticks.
    static func mapWeatherEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: openMeteoWeatherKey) == nil ? true : defaults.bool(forKey: openMeteoWeatherKey)
    }
    static func setMapWeatherEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: openMeteoWeatherKey)
    }
}

/// A BLE preview shares the instrument's card visibility, but still needs
/// the phone's location marker until the physical display takes over.
enum NiuMapDestination {
    case standard, bluetoothPreview, bluetoothOutput

    func hidesNavigationCards(useNiuPrompts: Bool) -> Bool {
        self != .standard && useNiuPrompts
    }
}

/// Explicit, per-purpose consent policy: AMap routing/search requires AMap
/// consent and its own key; independent map/dashboard weather uses separate
/// Open-Meteo opt-ins and never sends location without its own consent.
enum NiuPreviewPolicy {
    static func supportsLocalPreview(_ mode: NiuProjectionSourceMode) -> Bool {
        mode == .liveMap || mode == .rideDashboard
    }

    static func allowsBackgroundLocation(requested: Bool, running: Bool,
                                         mode: NiuProjectionSourceMode, authorized: Bool,
                                         backgroundModeDeclared: Bool) -> Bool {
        requested && running && supportsLocalPreview(mode) && authorized && backgroundModeDeclared
    }

    static func allowsBackgroundKeepAlive(casting: Bool, mode: NiuProjectionSourceMode,
                                          settingOn: Bool) -> Bool {
        casting && supportsLocalPreview(mode) && settingOn
    }
}

enum NiuAmapConsentPolicy {
    static func amapRouteAllowed(provider: NiuRouteProvider, amapConsent: Bool, hasKey: Bool) -> Bool {
        provider == .amap && amapConsent && hasKey
    }
}

/// Open-Meteo weather consent is independent of AMap consent and keys; it never
/// enables routing, and routing consent never enables weather.
enum NiuOpenMeteoWeatherPolicy {
    static func requestAllowed(weatherEnabled: Bool, hasFix: Bool, locationAuthorized: Bool) -> Bool {
        weatherEnabled && hasFix && locationAuthorized
    }
}

enum NiuOffRouteReplanThreshold: String, CaseIterable, Sendable {
    case off = "off"
    case meters15 = "15"
    case meters30 = "30"
    case meters50 = "50"
    case meters100 = "100"

    static let key = "niu.map.autoReplan.v1"
    static let defaultThreshold: NiuOffRouteReplanThreshold = .meters50

    var distanceMeters: Double? {
        switch self {
        case .off: return nil
        case .meters15: return 15
        case .meters30: return 30
        case .meters50: return 50
        case .meters100: return 100
        }
    }
    var title: String {
        switch self {
        case .off: return NiuCL("关闭")
        case .meters15: return "15m"
        case .meters30: return "30m"
        case .meters50: return "50m"
        case .meters100: return "100m"
        }
    }
    static func load(defaults: UserDefaults = .standard) -> NiuOffRouteReplanThreshold {
        defaults.string(forKey: key).flatMap(NiuOffRouteReplanThreshold.init(rawValue:)) ?? defaultThreshold
    }
    static func save(_ threshold: NiuOffRouteReplanThreshold, defaults: UserDefaults = .standard) {
        defaults.set(threshold.rawValue, forKey: key)
    }
}

struct NiuOffRouteReplanState: Equatable, Sendable {
    var outsideSince: TimeInterval?
    var lastFixTimestamp: TimeInterval?
    var lastAcceptedAt: TimeInterval?
    var cooldownUntil: TimeInterval = -.infinity
    var inFlight = false
}

struct NiuOffRouteReplanInput: Equatable, Sendable {
    let now: TimeInterval
    let fixTimestamp: TimeInterval
    let horizontalAccuracy: Double
    let distanceFromRouteMeters: Double
    let thresholdMeters: Double
    let isFollowing: Bool
    let isStale: Bool
}

enum NiuOffRouteReplanPolicy {
    static let minimumOutsideDuration: TimeInterval = 5
    static let maximumAccuracyMeters = 25.0
    static let lowThresholdMeters = 15.0
    static let lowThresholdMaximumAccuracyMeters = 15.0
    static let cooldownSeconds: TimeInterval = 30
    static let maximumFixAge: TimeInterval = 5
    static let maximumSampleGap: TimeInterval = 10

    static func maximumAccuracyMeters(forThresholdMeters thresholdMeters: Double) -> Double {
        thresholdMeters <= lowThresholdMeters ? lowThresholdMaximumAccuracyMeters : maximumAccuracyMeters
    }

    static func reset(_ state: inout NiuOffRouteReplanState) {
        state = NiuOffRouteReplanState()
    }

    static func finishRequest(success: Bool, state: inout NiuOffRouteReplanState) {
        state.inFlight = false
        state.outsideSince = nil
    }

    @discardableResult
    static func evaluate(_ input: NiuOffRouteReplanInput, state: inout NiuOffRouteReplanState) -> Bool {
        guard input.isFollowing, !input.isStale, input.thresholdMeters.isFinite, input.thresholdMeters > 0 else {
            state.outsideSince = nil
            state.lastFixTimestamp = nil
            state.lastAcceptedAt = nil
            return false
        }
        guard !state.inFlight else { return false }
        let fixAge = input.now - input.fixTimestamp
        let accuracyLimit = maximumAccuracyMeters(forThresholdMeters: input.thresholdMeters)
        guard input.fixTimestamp.isFinite, input.now.isFinite, fixAge >= -1, fixAge <= maximumFixAge,
              input.horizontalAccuracy.isFinite, input.horizontalAccuracy >= 0,
              input.horizontalAccuracy <= accuracyLimit else {
            state.outsideSince = nil
            state.lastFixTimestamp = nil
            state.lastAcceptedAt = nil
            return false
        }
        if let lastFix = state.lastFixTimestamp, input.fixTimestamp <= lastFix { return false }
        if let lastAccepted = state.lastAcceptedAt, input.now - lastAccepted > maximumSampleGap {
            state.outsideSince = nil
        }
        state.lastFixTimestamp = input.fixTimestamp
        state.lastAcceptedAt = input.now
        guard input.distanceFromRouteMeters.isFinite, input.distanceFromRouteMeters > input.thresholdMeters else {
            state.outsideSince = nil
            return false
        }
        if state.outsideSince == nil { state.outsideSince = input.now }
        let continuous = input.now - (state.outsideSince ?? input.now)
        guard continuous >= minimumOutsideDuration, input.now >= state.cooldownUntil else { return false }
        state.inFlight = true
        state.cooldownUntil = input.now + cooldownSeconds
        state.outsideSince = nil
        return true
    }
}

// MARK: - 高德 Web 服务（纯 URL/解析，无网络/日志）

struct NiuAmapPoi: Equatable, Sendable {
    let name: String
    let area: String?
    let coordinate: NiuGeoPoint
}

/// Renderer-facing weather value adapted from Open-Meteo; no AMap weather dependency.
struct NiuWeatherDisplay: Equatable, Sendable {
    var city: String
    var condition: String
    var temperature: String
    var dayTemp: String?
    var nightTemp: String?
}

enum NiuAmapWebError: Error, Equatable {
    case invalidConfiguration
    case requestFailed
    case invalidResponse
    case noResult
    case restrictedRoute
    case noUsableRoute
}

enum NiuAmapCoordinate {
    private static let a = 6378245.0
    private static let ee = 0.00669342162296594323

    private static func outOfChina(_ p: NiuGeoPoint) -> Bool {
        p.longitude < 72.004 || p.longitude > 137.8347 || p.latitude < 0.8293 || p.latitude > 55.8271
    }
    private static func transformLat(_ x: Double, _ y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * .pi) + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return ret
    }
    private static func transformLon(_ x: Double, _ y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return ret
    }
    static func wgs84ToGcj02(_ p: NiuGeoPoint) -> NiuGeoPoint {
        if outOfChina(p) { return p }
        let dLat0 = transformLat(p.longitude - 105.0, p.latitude - 35.0)
        let dLon0 = transformLon(p.longitude - 105.0, p.latitude - 35.0)
        let radLat = p.latitude / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1.0 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        let dLat = (dLat0 * 180.0) / ((a * (1.0 - ee)) / (magic * sqrtMagic) * .pi)
        let dLon = (dLon0 * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return NiuGeoPoint(latitude: p.latitude + dLat, longitude: p.longitude + dLon)
    }
    static func gcj02ToWgs84(_ p: NiuGeoPoint) -> NiuGeoPoint {
        if outOfChina(p) { return p }
        var guess = p
        for _ in 0..<6 {
            let forward = wgs84ToGcj02(guess)
            guess = NiuGeoPoint(latitude: guess.latitude + (p.latitude - forward.latitude),
                                longitude: guess.longitude + (p.longitude - forward.longitude))
        }
        return guess
    }
}

// MARK: - Apple 路线坐标策略（纯逻辑，无网络/持久猜测）

struct NiuAppleRouteCoordinateFix: Equatable, Sendable {
    let latitude: Double
    let longitude: Double
    let fixTimestamp: TimeInterval
    let requestTimestamp: TimeInterval
    let horizontalAccuracy: Double
}

enum NiuAppleRouteCoordinateDecision: String, Equatable, Sendable {
    case preserveRaw = "raw"
    case convertGcj02ToWgs84 = "corrected"
}

enum NiuAppleRouteCoordinateReason: String, Equatable, Sendable {
    case converted = "shifted-mainland"
    case startNotShifted = "start-not-shifted"
    case staleFix = "stale-fix"
    case poorAccuracy = "poor-accuracy"
    case invalidFix = "invalid-fix"
    case noRoutes = "no-routes"
    case invalidStart = "invalid-start"
    case implausibleOffset = "implausible-offset"
    case alternativeContradicts = "alternative-contradicts"
}

struct NiuAppleRouteCoordinateEvaluation: Equatable, Sendable {
    let decision: NiuAppleRouteCoordinateDecision
    let reason: NiuAppleRouteCoordinateReason
    let routes: [[NiuGeoPoint]]
    let rawStartDistanceMeters: Double?
    let correctedStartDistanceMeters: Double?
    let improvementMeters: Double?
    let horizontalAccuracyMeters: Double?
    let fixAgeSeconds: Double?
    let routeCount: Int
    let normalizedRouteIndices: [Int]
    let wgs84RouteIndices: [Int]
    let usableRouteIndices: [Int]
    let unsafeRouteIndices: [Int]
    let usedFallbackEvidence: Bool
    let usedResponseFix: Bool

    var diagnosticText: String {
        func roundedMeters(_ value: Double?) -> String {
            guard let value, value.isFinite, value >= 0 else { return "na" }
            return String(format: "%.0f", value.rounded())
        }
        func roundedSignedMeters(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "na" }
            return String(format: "%.0f", value.rounded())
        }
        func roundedTenths(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "na" }
            return String(format: "%.1f", value)
        }
        return "apple-route-coordinate decision=\(decision.rawValue) reason=\(reason.rawValue) routes=\(routeCount) normalized=\(normalizedRouteIndices.count)/\(routeCount) usable=\(usableRouteIndices.count)/\(routeCount) unsafe=\(unsafeRouteIndices.count) rawStartM=\(roundedMeters(rawStartDistanceMeters)) correctedStartM=\(roundedMeters(correctedStartDistanceMeters)) improvementM=\(roundedSignedMeters(improvementMeters)) accuracyM=\(roundedTenths(horizontalAccuracyMeters)) fixAgeS=\(roundedTenths(fixAgeSeconds)) evidence=\(usedFallbackEvidence ? "fallback" : "strict") fix=\(usedResponseFix ? "response" : "request")"
    }
}

enum NiuAppleRouteCoordinatePolicy {
    static let maximumFixAgeSeconds: TimeInterval = 8
    static let maximumHorizontalAccuracyMeters = 25.0
    static let fallbackMaximumHorizontalAccuracyMeters = 65.0
    static let minimumRawStartDistanceMeters = 120.0
    static let maximumCorrectedStartDistanceMeters = 45.0
    static let minimumImprovementMeters = 100.0
    static let fallbackMinimumRawStartDistanceMeters = 200.0
    static let fallbackMaximumCorrectedStartDistanceMeters = 65.0
    static let fallbackMinimumImprovementMeters = 200.0
    static let minimumPlausibleOffsetMeters = 50.0
    static let maximumPlausibleOffsetMeters = 1_500.0

    private struct ValidatedFix {
        let point: NiuGeoPoint
        let accuracy: Double
        let age: Double
        let usedResponseFix: Bool
    }

    private static func isValid(_ point: NiuGeoPoint) -> Bool {
        point.latitude.isFinite && point.longitude.isFinite &&
            abs(point.latitude) <= 90 && abs(point.longitude) <= 180
    }

    private static func validate(_ fix: NiuAppleRouteCoordinateFix) -> (fix: ValidatedFix?, reason: NiuAppleRouteCoordinateReason?) {
        let point = NiuGeoPoint(latitude: fix.latitude, longitude: fix.longitude)
        guard isValid(point), fix.requestTimestamp.isFinite, fix.fixTimestamp.isFinite else {
            return (nil, .invalidFix)
        }
        let age = fix.requestTimestamp - fix.fixTimestamp
        guard age.isFinite, age >= -1 else { return (nil, .invalidFix) }
        guard age <= maximumFixAgeSeconds else { return (nil, .staleFix) }
        guard fix.horizontalAccuracy.isFinite, fix.horizontalAccuracy >= 0 else { return (nil, .poorAccuracy) }
        guard fix.horizontalAccuracy <= fallbackMaximumHorizontalAccuracyMeters else { return (nil, .poorAccuracy) }
        return (ValidatedFix(point: point, accuracy: fix.horizontalAccuracy, age: age, usedResponseFix: false), nil)
    }

    static func evaluate(routes rawRoutes: [[NiuGeoPoint]],
                         requestFix: NiuAppleRouteCoordinateFix,
                         responseFix: NiuAppleRouteCoordinateFix? = nil) -> NiuAppleRouteCoordinateEvaluation {
        let requestValidation = validate(requestFix)
        let responseValidation = responseFix.map(validate)
        let chosen: ValidatedFix?
        if let request = requestValidation.fix {
            if request.accuracy <= maximumHorizontalAccuracyMeters {
                chosen = request
            } else if let response = responseValidation?.fix, response.accuracy < request.accuracy {
                chosen = ValidatedFix(point: response.point, accuracy: response.accuracy,
                                      age: response.age, usedResponseFix: true)
            } else {
                chosen = request
            }
        } else if let response = responseValidation?.fix {
            chosen = ValidatedFix(point: response.point, accuracy: response.accuracy,
                                  age: response.age, usedResponseFix: true)
        } else {
            chosen = nil
        }
        let failureReason: NiuAppleRouteCoordinateReason
        if let reason = requestValidation.reason {
            failureReason = reason
        } else if let reason = responseValidation?.reason {
            failureReason = reason
        } else {
            failureReason = .invalidFix
        }

        let diagnosticPoint: NiuGeoPoint? = {
            if let chosen { return chosen.point }
            let requestPoint = NiuGeoPoint(latitude: requestFix.latitude, longitude: requestFix.longitude)
            return isValid(requestPoint) ? requestPoint : nil
        }()
        let accuracy: Double? = {
            if let chosen { return chosen.accuracy }
            return requestFix.horizontalAccuracy.isFinite ? requestFix.horizontalAccuracy : nil
        }()
        let fixAge: Double? = chosen?.age ?? (requestFix.requestTimestamp.isFinite && requestFix.fixTimestamp.isFinite
            ? requestFix.requestTimestamp - requestFix.fixTimestamp : nil)
        let primaryRaw = rawRoutes.first?.first
        let primaryCorrected: NiuGeoPoint? = primaryRaw.flatMap {
            isValid($0) ? NiuAmapCoordinate.gcj02ToWgs84($0) : nil
        }
        let rawDistance: Double? = {
            guard let diagnosticPoint, let primaryRaw, isValid(primaryRaw) else { return nil }
            return NiuNavigationGeometry.distanceMeters(from: diagnosticPoint, to: primaryRaw)
        }()
        let correctedDistance: Double? = {
            guard let diagnosticPoint, let primaryCorrected, isValid(primaryCorrected) else { return nil }
            return NiuNavigationGeometry.distanceMeters(from: diagnosticPoint, to: primaryCorrected)
        }()
        let improvement: Double? = {
            guard let rawDistance, let correctedDistance,
                  rawDistance.isFinite, correctedDistance.isFinite else { return nil }
            return rawDistance - correctedDistance
        }()

        func result(_ decision: NiuAppleRouteCoordinateDecision,
                    _ reason: NiuAppleRouteCoordinateReason,
                    routes: [[NiuGeoPoint]],
                    normalizedIndices: [Int] = [],
                    wgs84Indices: [Int] = [],
                    usableIndices: [Int] = [],
                    unsafeIndices: [Int] = [],
                    usedFallback: Bool = false) -> NiuAppleRouteCoordinateEvaluation {
            NiuAppleRouteCoordinateEvaluation(
                decision: decision, reason: reason, routes: routes,
                rawStartDistanceMeters: rawDistance,
                correctedStartDistanceMeters: correctedDistance,
                improvementMeters: improvement,
                horizontalAccuracyMeters: accuracy,
                fixAgeSeconds: fixAge,
                routeCount: rawRoutes.count,
                normalizedRouteIndices: normalizedIndices,
                wgs84RouteIndices: wgs84Indices,
                usableRouteIndices: usableIndices,
                unsafeRouteIndices: unsafeIndices,
                usedFallbackEvidence: usedFallback,
                usedResponseFix: chosen?.usedResponseFix ?? false)
        }

        guard !rawRoutes.isEmpty else {
            return result(.preserveRaw, .noRoutes, routes: rawRoutes)
        }

        guard let chosen else {
            var usableIndices: [Int] = []
            var unsafeIndices: [Int] = []
            for (index, rawPoints) in rawRoutes.enumerated() {
                guard let rawStart = rawPoints.first, isValid(rawStart) else {
                    unsafeIndices.append(index)
                    continue
                }
                let correctedStart = NiuAmapCoordinate.gcj02ToWgs84(rawStart)
                guard isValid(correctedStart) else {
                    unsafeIndices.append(index)
                    continue
                }
                let offsetDistance = NiuNavigationGeometry.distanceMeters(from: rawStart, to: correctedStart)
                guard offsetDistance.isFinite else {
                    unsafeIndices.append(index)
                    continue
                }
                if offsetDistance >= minimumPlausibleOffsetMeters,
                   offsetDistance <= maximumPlausibleOffsetMeters {
                    unsafeIndices.append(index)
                } else if offsetDistance > maximumPlausibleOffsetMeters {
                    unsafeIndices.append(index)
                } else {
                    usableIndices.append(index)
                }
            }
            return result(.preserveRaw, failureReason, routes: rawRoutes,
                          wgs84Indices: usableIndices,
                          usableIndices: usableIndices,
                          unsafeIndices: unsafeIndices)
        }

        let primaryStartInvalid: Bool = {
            guard let primaryPoints = rawRoutes.first, let primaryStart = primaryPoints.first else { return true }
            return !isValid(primaryStart)
        }()
        var normalizedRoutes: [[NiuGeoPoint]] = []
        normalizedRoutes.reserveCapacity(rawRoutes.count)
        var normalizedIndices: [Int] = []
        var wgs84Indices: [Int] = []
        var usableIndices: [Int] = []
        var unsafeIndices: [Int] = []
        var usedFallback = false
        var primaryFailureReason: NiuAppleRouteCoordinateReason = primaryStartInvalid ? .invalidStart : .startNotShifted

        for (index, rawPoints) in rawRoutes.enumerated() {
            guard let rawStart = rawPoints.first, isValid(rawStart) else {
                normalizedRoutes.append(rawPoints)
                unsafeIndices.append(index)
                continue
            }
            let correctedStart = NiuAmapCoordinate.gcj02ToWgs84(rawStart)
            guard isValid(correctedStart) else {
                normalizedRoutes.append(rawPoints)
                unsafeIndices.append(index)
                if index == 0 { primaryFailureReason = .implausibleOffset }
                continue
            }
            let rawStartDistance = NiuNavigationGeometry.distanceMeters(from: chosen.point, to: rawStart)
            let correctedStartDistance = NiuNavigationGeometry.distanceMeters(from: chosen.point, to: correctedStart)
            let offsetDistance = NiuNavigationGeometry.distanceMeters(from: rawStart, to: correctedStart)
            guard rawStartDistance.isFinite, correctedStartDistance.isFinite, offsetDistance.isFinite else {
                normalizedRoutes.append(rawPoints)
                unsafeIndices.append(index)
                if index == 0 { primaryFailureReason = .implausibleOffset }
                continue
            }
            guard offsetDistance >= minimumPlausibleOffsetMeters,
                  offsetDistance <= maximumPlausibleOffsetMeters else {
                normalizedRoutes.append(rawPoints)
                if offsetDistance > maximumPlausibleOffsetMeters {
                    unsafeIndices.append(index)
                } else {
                    usableIndices.append(index)
                    wgs84Indices.append(index)
                }
                if index == 0 { primaryFailureReason = .implausibleOffset }
                continue
            }
            let improvement = rawStartDistance - correctedStartDistance
            let strict = chosen.accuracy <= maximumHorizontalAccuracyMeters &&
                rawStartDistance >= minimumRawStartDistanceMeters &&
                correctedStartDistance <= maximumCorrectedStartDistanceMeters &&
                improvement >= minimumImprovementMeters
            let fallback = chosen.accuracy > maximumHorizontalAccuracyMeters &&
                chosen.accuracy <= fallbackMaximumHorizontalAccuracyMeters &&
                rawStartDistance >= fallbackMinimumRawStartDistanceMeters &&
                correctedStartDistance <= fallbackMaximumCorrectedStartDistanceMeters &&
                improvement >= fallbackMinimumImprovementMeters
            if strict || fallback {
                let normalized = rawPoints.map { point -> NiuGeoPoint in
                    guard isValid(point) else { return point }
                    let converted = NiuAmapCoordinate.gcj02ToWgs84(point)
                    return isValid(converted) ? converted : point
                }
                normalizedRoutes.append(normalized)
                normalizedIndices.append(index)
                wgs84Indices.append(index)
                usableIndices.append(index)
                if !strict && fallback { usedFallback = true }
            } else {
                normalizedRoutes.append(rawPoints)
                if rawStartDistance <= maximumCorrectedStartDistanceMeters {
                    wgs84Indices.append(index)
                    usableIndices.append(index)
                } else if rawStartDistance >= minimumRawStartDistanceMeters &&
                            improvement >= minimumImprovementMeters {
                    unsafeIndices.append(index)
                } else {
                    usableIndices.append(index)
                }
                if index == 0 { primaryFailureReason = .startNotShifted }
            }
        }

        if normalizedIndices.isEmpty {
            return result(.preserveRaw, primaryFailureReason, routes: rawRoutes,
                          wgs84Indices: wgs84Indices,
                          usableIndices: usableIndices,
                          unsafeIndices: unsafeIndices)
        }
        return result(.convertGcj02ToWgs84, .converted, routes: normalizedRoutes,
                      normalizedIndices: normalizedIndices, wgs84Indices: wgs84Indices,
                      usableIndices: usableIndices, unsafeIndices: unsafeIndices,
                      usedFallback: usedFallback)
    }
}

// MARK: - Apple 目的地坐标策略（仅由已归一化端点证明，不改写原始 Apple 请求项）

enum NiuAppleDestinationCoordinateDecision: String, Equatable, Sendable {
    case converted = "shifted-mainland"
    case alreadyWGS84 = "already-wgs84"
    case ambiguous = "ambiguous"
    case noProof = "no-proof"
}

struct NiuAppleDestinationCoordinateResult: Equatable, Sendable {
    let decision: NiuAppleDestinationCoordinateDecision
    let canonicalWGS84: NiuGeoPoint?
    let appleNative: NiuGeoPoint?
    let distanceToRawEndpointMeters: Double?
    let distanceToNormalizedEndpointMeters: Double?

    var diagnosticText: String {
        func roundedMeters(_ value: Double?) -> String {
            guard let value, value.isFinite, value >= 0 else { return "na" }
            return String(format: "%.0f", value.rounded())
        }
        return "apple-destination-coordinate decision=\(decision.rawValue) rawEndpointM=\(roundedMeters(distanceToRawEndpointMeters)) correctedEndpointM=\(roundedMeters(distanceToNormalizedEndpointMeters))"
    }
}

enum NiuAppleDestinationCoordinatePolicy {
    static let maximumEndpointDistanceMeters = 250.0
    static let minimumFrameSeparationMeters = 100.0

    private static func isValid(_ point: NiuGeoPoint) -> Bool {
        point.latitude.isFinite && point.longitude.isFinite &&
            abs(point.latitude) <= 90 && abs(point.longitude) <= 180
    }

    static func evaluate(rawDestination: NiuGeoPoint,
                         rawRouteEndpoint: NiuGeoPoint?,
                         normalizedRouteEndpoint: NiuGeoPoint?,
                         routeWasNormalized: Bool) -> NiuAppleDestinationCoordinateResult {
        func noProof(_ decision: NiuAppleDestinationCoordinateDecision) -> NiuAppleDestinationCoordinateResult {
            NiuAppleDestinationCoordinateResult(decision: decision, canonicalWGS84: nil, appleNative: nil,
                                                distanceToRawEndpointMeters: nil,
                                                distanceToNormalizedEndpointMeters: nil)
        }
        guard routeWasNormalized,
              isValid(rawDestination),
              let rawRouteEndpoint, isValid(rawRouteEndpoint),
              let normalizedRouteEndpoint, isValid(normalizedRouteEndpoint) else {
            return noProof(.noProof)
        }
        let offset = NiuNavigationGeometry.distanceMeters(from: rawRouteEndpoint, to: normalizedRouteEndpoint)
        guard offset.isFinite, offset >= NiuAppleRouteCoordinatePolicy.minimumPlausibleOffsetMeters else {
            return noProof(.noProof)
        }
        let rawDistance = NiuNavigationGeometry.distanceMeters(from: rawDestination, to: rawRouteEndpoint)
        let normalizedDistance = NiuNavigationGeometry.distanceMeters(from: rawDestination, to: normalizedRouteEndpoint)
        guard rawDistance.isFinite, normalizedDistance.isFinite else { return noProof(.ambiguous) }
        if rawDistance <= maximumEndpointDistanceMeters,
           rawDistance + minimumFrameSeparationMeters <= normalizedDistance {
            let converted = NiuAmapCoordinate.gcj02ToWgs84(rawDestination)
            guard isValid(converted) else { return noProof(.ambiguous) }
            return NiuAppleDestinationCoordinateResult(decision: .converted,
                                                       canonicalWGS84: converted,
                                                       appleNative: rawDestination,
                                                       distanceToRawEndpointMeters: rawDistance,
                                                       distanceToNormalizedEndpointMeters: normalizedDistance)
        }
        if normalizedDistance <= maximumEndpointDistanceMeters,
           normalizedDistance + minimumFrameSeparationMeters <= rawDistance {
            return NiuAppleDestinationCoordinateResult(decision: .alreadyWGS84,
                                                       canonicalWGS84: rawDestination,
                                                       appleNative: rawDestination,
                                                       distanceToRawEndpointMeters: rawDistance,
                                                       distanceToNormalizedEndpointMeters: normalizedDistance)
        }
        return NiuAppleDestinationCoordinateResult(decision: .ambiguous, canonicalWGS84: nil, appleNative: nil,
                                                   distanceToRawEndpointMeters: rawDistance,
                                                   distanceToNormalizedEndpointMeters: normalizedDistance)
    }

    /// A retained, proven-aligned Apple route may establish a nearby native POI as WGS84
    /// without converting coordinates. Far or ambiguous POIs are left unverified.
    static func evaluateAligned(rawDestination: NiuGeoPoint,
                                alignedRouteEndpoint: NiuGeoPoint?) -> NiuAppleDestinationCoordinateResult {
        func noProof(_ decision: NiuAppleDestinationCoordinateDecision,
                     distance: Double? = nil) -> NiuAppleDestinationCoordinateResult {
            NiuAppleDestinationCoordinateResult(decision: decision, canonicalWGS84: nil, appleNative: nil,
                                                distanceToRawEndpointMeters: distance,
                                                distanceToNormalizedEndpointMeters: nil)
        }
        guard isValid(rawDestination), let alignedRouteEndpoint, isValid(alignedRouteEndpoint) else {
            return noProof(.noProof)
        }
        let distance = NiuNavigationGeometry.distanceMeters(from: rawDestination, to: alignedRouteEndpoint)
        guard distance.isFinite else { return noProof(.ambiguous) }
        guard distance <= maximumEndpointDistanceMeters else {
            return noProof(.ambiguous, distance: distance)
        }
        return NiuAppleDestinationCoordinateResult(decision: .alreadyWGS84,
                                                   canonicalWGS84: rawDestination,
                                                   appleNative: nil,
                                                   distanceToRawEndpointMeters: distance,
                                                   distanceToNormalizedEndpointMeters: nil)
    }
}

struct NiuMapProjectedPoint: Equatable, Sendable {
    let x: Double
    let y: Double
}

struct NiuMapAffineTransform: Equatable, Sendable {
    let a: Double
    let b: Double
    let c: Double
    let d: Double
    let tx: Double
    let ty: Double

    func apply(_ point: NiuMapProjectedPoint) -> NiuMapProjectedPoint {
        NiuMapProjectedPoint(x: a * point.x + c * point.y + tx,
                             y: b * point.x + d * point.y + ty)
    }

    func inverted() -> NiuMapAffineTransform? {
        let determinant = a * d - b * c
        guard determinant.isFinite, abs(determinant) > 1e-12 else { return nil }
        let ia = d / determinant
        let ib = -b / determinant
        let ic = -c / determinant
        let id = a / determinant
        let itx = -(ia * tx + ic * ty)
        let ity = -(ib * tx + id * ty)
        guard ia.isFinite, ib.isFinite, ic.isFinite, id.isFinite,
              itx.isFinite, ity.isFinite else { return nil }
        return NiuMapAffineTransform(a: ia, b: ib, c: ic, d: id, tx: itx, ty: ity)
    }
}

struct NiuMapRequestSize: Equatable, Sendable {
    let width: Int
    let height: Int
    let scaleX: Double
    let scaleY: Double
}

struct NiuMapViewport: Equatable, Sendable {
    let zoom: Int
    let width: Double
    let height: Double
    let originWorldX: Double
    let originWorldY: Double
    let centerGcj02: NiuGeoPoint

    func screenPoint(forWorld point: NiuMapProjectedPoint) -> NiuMapProjectedPoint {
        NiuMapProjectedPoint(x: point.x - originWorldX, y: point.y - originWorldY)
    }

    func screenPoint(forWGS84 coordinate: NiuGeoPoint) -> NiuMapProjectedPoint? {
        guard let world = NiuAmapStaticMapProjection.worldPoint(forWGS84: coordinate, zoom: zoom) else { return nil }
        return screenPoint(forWorld: world)
    }
}

enum NiuAmapStaticMapProjection {
    static let tileSize = 256.0
    static let minimumZoom = 1
    static let maximumZoom = 17
    static let maximumLatitude = 85.05112878

    static func clampedLatitude(_ latitude: Double) -> Double {
        min(maximumLatitude, max(-maximumLatitude, latitude))
    }

    static func worldPoint(forGcj02 coordinate: NiuGeoPoint, zoom: Int) -> NiuMapProjectedPoint? {
        guard coordinate.latitude.isFinite, coordinate.longitude.isFinite,
              abs(coordinate.latitude) <= 90, abs(coordinate.longitude) <= 180 else { return nil }
        let safeZoom = min(maximumZoom, max(minimumZoom, zoom))
        let worldSize = tileSize * pow(2.0, Double(safeZoom))
        let latitude = clampedLatitude(coordinate.latitude) * .pi / 180
        let rawX = (coordinate.longitude + 180.0) / 360.0 * worldSize
        let rawY = (1.0 - log(tan(latitude) + 1.0 / cos(latitude)) / .pi) / 2.0 * worldSize
        guard rawX.isFinite, rawY.isFinite else { return nil }
        return NiuMapProjectedPoint(x: min(worldSize, max(0, rawX)), y: min(worldSize, max(0, rawY)))
    }

    static func worldPoint(forWGS84 coordinate: NiuGeoPoint, zoom: Int) -> NiuMapProjectedPoint? {
        guard coordinate.latitude.isFinite, coordinate.longitude.isFinite,
              abs(coordinate.latitude) <= 90, abs(coordinate.longitude) <= 180 else { return nil }
        return worldPoint(forGcj02: NiuAmapCoordinate.wgs84ToGcj02(coordinate), zoom: zoom)
    }

    static func gcj02Coordinate(forWorldPoint point: NiuMapProjectedPoint, zoom: Int) -> NiuGeoPoint? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        let safeZoom = min(maximumZoom, max(minimumZoom, zoom))
        let worldSize = tileSize * pow(2.0, Double(safeZoom))
        let longitude = point.x / worldSize * 360.0 - 180.0
        let mercatorY = .pi - 2.0 * .pi * point.y / worldSize
        let latitude = atan(sinh(mercatorY)) * 180.0 / .pi
        guard latitude.isFinite, longitude.isFinite else { return nil }
        return NiuGeoPoint(latitude: clampedLatitude(latitude), longitude: min(180, max(-180, longitude)))
    }

    static func requestDimensions(outputWidth: Double, outputHeight: Double,
                                  maximumDimension: Int = 1024) -> NiuMapRequestSize? {
        guard outputWidth.isFinite, outputHeight.isFinite, outputWidth > 0, outputHeight > 0,
              maximumDimension >= 1 else { return nil }
        let maxOutput = max(outputWidth, outputHeight)
        let downscale = maxOutput > Double(maximumDimension)
            ? Double(maximumDimension) / maxOutput : 1
        let requestWidth = max(1, min(maximumDimension, Int((outputWidth * downscale).rounded(.down))))
        let requestHeight = max(1, min(maximumDimension, Int((outputHeight * downscale).rounded(.down))))
        return NiuMapRequestSize(width: requestWidth, height: requestHeight,
                                 scaleX: outputWidth / Double(requestWidth),
                                 scaleY: outputHeight / Double(requestHeight))
    }

    static func fittedViewport(pointsWGS84: [NiuGeoPoint], width: Double, height: Double,
                               padding: Double = 24) -> NiuMapViewport? {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let validPoints = pointsWGS84.filter {
            $0.latitude.isFinite && $0.longitude.isFinite && abs($0.latitude) <= 90 && abs($0.longitude) <= 180
        }
        guard !validPoints.isEmpty else { return nil }
        let safePadding = max(0, min(min(width, height) * 0.4, padding))
        let availableWidth = max(1, width - safePadding * 2)
        let availableHeight = max(1, height - safePadding * 2)
        let projectedMax = validPoints.compactMap { worldPoint(forWGS84: $0, zoom: maximumZoom) }
        guard projectedMax.count == validPoints.count, !projectedMax.isEmpty else { return nil }
        let xs = projectedMax.map(\.x)
        let ys = projectedMax.map(\.y)
        let minXMax = xs.min() ?? 0, maxXMax = xs.max() ?? 0
        let minYMax = ys.min() ?? 0, maxYMax = ys.max() ?? 0
        let centerXMax = (minXMax + maxXMax) / 2
        let centerYMax = (minYMax + maxYMax) / 2
        for zoom in stride(from: maximumZoom, through: minimumZoom, by: -1) {
            let factor = pow(2.0, Double(zoom - maximumZoom))
            let spanX = (maxXMax - minXMax) * factor
            let spanY = (maxYMax - minYMax) * factor
            guard spanX <= availableWidth, spanY <= availableHeight else { continue }
            let centerX = centerXMax * factor
            let centerY = centerYMax * factor
            guard let centerGcj = gcj02Coordinate(forWorldPoint: NiuMapProjectedPoint(x: centerX, y: centerY),
                                                  zoom: zoom) else { continue }
            return NiuMapViewport(zoom: zoom, width: width, height: height,
                                  originWorldX: centerX - width / 2,
                                  originWorldY: centerY - height / 2,
                                  centerGcj02: centerGcj)
        }
        let fallbackZoom = minimumZoom
        let factor = pow(2.0, Double(fallbackZoom - maximumZoom))
        let centerX = centerXMax * factor
        let centerY = centerYMax * factor
        guard let centerGcj = gcj02Coordinate(forWorldPoint: NiuMapProjectedPoint(x: centerX, y: centerY),
                                              zoom: fallbackZoom) else { return nil }
        return NiuMapViewport(zoom: fallbackZoom, width: width, height: height,
                              originWorldX: centerX - width / 2,
                              originWorldY: centerY - height / 2,
                              centerGcj02: centerGcj)
    }

    static func metersPerPixel(latitude: Double, zoom: Int) -> Double {
        let safeZoom = min(maximumZoom, max(minimumZoom, zoom))
        let lat = clampedLatitude(latitude) * .pi / 180
        return cos(lat) * 2.0 * .pi * 6_378_137.0 / (tileSize * pow(2.0, Double(safeZoom)))
    }

    static func followingZoom(latitude: Double, targetHeightPixels: Double, speedKmh: Double?) -> Int {
        let height = max(64, targetHeightPixels.isFinite ? targetHeightPixels : 255)
        let speed = max(0, min(80, speedKmh?.isFinite == true ? (speedKmh ?? 0) : 0))
        let desiredSpan = 220 + 200 * min(1, speed / 60)
        let lowSpan = 220.0
        let highSpan = 420.0
        var bestZoom = 17
        var bestScore = Double.greatestFiniteMagnitude
        for zoom in minimumZoom...maximumZoom {
            let span = metersPerPixel(latitude: latitude, zoom: zoom) * height
            let intervalPenalty = span < lowSpan ? lowSpan - span : (span > highSpan ? span - highSpan : 0)
            let score = intervalPenalty * 2 + abs(span - desiredSpan)
            if score < bestScore {
                bestScore = score
                bestZoom = zoom
            }
        }
        return bestZoom
    }

    static func followingAnchor(width: Double, height: Double) -> NiuMapProjectedPoint {
        NiuMapProjectedPoint(x: width * 0.5, y: height * 0.68)
    }

    // The instrument draws its own fixed dot in the BLE JPEG viewport.
    // Move map pixels and route geometry together, never the GPS coordinate.
    static func bleSnapshotOrigin(rider: CGPoint, image: CGSize, output: CGSize) -> CGPoint? {
        let anchor = followingAnchor(width: Double(output.width), height: Double(output.height))
        return NiuAppleSnapshotGeometry.cropOrigin(
            rider: rider, imageSize: image, outputSize: output,
            anchor: CGPoint(x: CGFloat(anchor.x), y: CGFloat(anchor.y)))
    }

    static func followingPixelsPerWorldPixel(latitude: Double, zoom: Int,
                                             targetWidth: Double, targetHeight: Double,
                                             speedKmh: Double?) -> Double {
        let width = max(1, targetWidth.isFinite ? targetWidth : 345)
        let height = max(1, targetHeight.isFinite ? targetHeight : 255)
        let speed = max(0, min(80, speedKmh?.isFinite == true ? (speedKmh ?? 0) : 0))
        let desiredSpan = 220 + 200 * min(1, speed / 60)
        let verticalTerm = height * metersPerPixel(latitude: latitude, zoom: zoom) / desiredSpan
        let coverageTerm = hypot(0.5 * width, 0.68 * height) / 410
        let scale = max(verticalTerm, coverageTerm)
        guard scale.isFinite, scale > 0 else { return 1 }
        return scale
    }

    static func followingAffine(riderWorld: NiuMapProjectedPoint, headingDegrees: Double,
                                anchor: NiuMapProjectedPoint, scale: Double = 1.0) -> NiuMapAffineTransform {
        let safeScale = scale.isFinite && scale > 0 ? scale : 1.0
        let radians = NiuNavigationGeometry.normalizedHeading(headingDegrees) * .pi / 180
        let cosValue = cos(radians)
        let sinValue = sin(radians)
        let a = safeScale * cosValue
        let b = -safeScale * sinValue
        let c = safeScale * sinValue
        let d = safeScale * cosValue
        return NiuMapAffineTransform(
            a: a, b: b, c: c, d: d,
            tx: anchor.x - a * riderWorld.x - c * riderWorld.y,
            ty: anchor.y - b * riderWorld.x - d * riderWorld.y
        )
    }

    static func followingWorldPoint(forScreen point: NiuMapProjectedPoint, riderWorld: NiuMapProjectedPoint,
                                    headingDegrees: Double, anchor: NiuMapProjectedPoint,
                                    scale: Double = 1.0) -> NiuMapProjectedPoint {
        let safeScale = scale.isFinite && scale > 0 ? scale : 1.0
        let radians = NiuNavigationGeometry.normalizedHeading(headingDegrees) * .pi / 180
        let cosValue = cos(radians)
        let sinValue = sin(radians)
        let screenX = (point.x - anchor.x) / safeScale
        let screenY = (point.y - anchor.y) / safeScale
        return NiuMapProjectedPoint(
            x: riderWorld.x + cosValue * screenX - sinValue * screenY,
            y: riderWorld.y + sinValue * screenX + cosValue * screenY
        )
    }

    static func followingBasemapMetrics(riderWGS84: NiuGeoPoint, headingDegrees: Double,
                                        targetWidth: Double, targetHeight: Double,
                                        basemapZoom: Int, basemapOriginX: Double, basemapOriginY: Double,
                                        basemapWidth: Double, basemapHeight: Double,
                                        scale: Double = 1.0) -> NiuAmapBasemapViewportMetrics? {
        guard targetWidth.isFinite, targetHeight.isFinite, targetWidth > 0, targetHeight > 0,
              basemapWidth.isFinite, basemapHeight.isFinite, basemapWidth > 0, basemapHeight > 0,
              basemapOriginX.isFinite, basemapOriginY.isFinite,
              let riderWorld = worldPoint(forWGS84: riderWGS84, zoom: basemapZoom) else { return nil }
        let safeScale = scale.isFinite && scale > 0 ? scale : 1.0
        let anchor = followingAnchor(width: targetWidth, height: targetHeight)
        func margin(for world: NiuMapProjectedPoint) -> Double? {
            let x = (world.x - basemapOriginX) * safeScale
            let y = (world.y - basemapOriginY) * safeScale
            let width = basemapWidth * safeScale
            let height = basemapHeight * safeScale
            let values = [x, width - x, y, height - y]
            guard values.allSatisfy({ $0.isFinite }) else { return nil }
            return values.min() ?? 0
        }
        let corners = [
            NiuMapProjectedPoint(x: 0, y: 0),
            NiuMapProjectedPoint(x: targetWidth, y: 0),
            NiuMapProjectedPoint(x: 0, y: targetHeight),
            NiuMapProjectedPoint(x: targetWidth, y: targetHeight)
        ]
        var margins: [Double] = []
        for corner in corners {
            let world = followingWorldPoint(forScreen: corner, riderWorld: riderWorld,
                                            headingDegrees: headingDegrees, anchor: anchor,
                                            scale: safeScale)
            guard let value = margin(for: world) else { return nil }
            margins.append(value)
        }
        guard let riderMargin = margin(for: riderWorld) else { return nil }
        return NiuAmapBasemapViewportMetrics(
            minimumCornerMarginPixels: margins.min() ?? 0,
            riderMarginPixels: riderMargin
        )
    }

    static func followingBasemapCovers(riderWGS84: NiuGeoPoint, headingDegrees: Double,
                                       targetWidth: Double, targetHeight: Double,
                                       basemapZoom: Int, basemapOriginX: Double, basemapOriginY: Double,
                                       basemapWidth: Double, basemapHeight: Double,
                                       scale: Double = 1.0, margin: Double = 8) -> Bool {
        guard let metrics = followingBasemapMetrics(
            riderWGS84: riderWGS84, headingDegrees: headingDegrees,
            targetWidth: targetWidth, targetHeight: targetHeight,
            basemapZoom: basemapZoom, basemapOriginX: basemapOriginX, basemapOriginY: basemapOriginY,
            basemapWidth: basemapWidth, basemapHeight: basemapHeight, scale: scale
        ) else { return false }
        return metrics.minimumCornerMarginPixels >= max(0, margin)
    }
}

/// Signed target-pixel margins of the basemap rectangle for the current viewport.
/// `minimumCornerMarginPixels` covers all four rotated screen corners; the rider
/// margin keeps the marker safely inside a partially rendered basemap.
struct NiuAmapBasemapViewportMetrics: Equatable, Sendable {
    let minimumCornerMarginPixels: Double
    let riderMarginPixels: Double
}

enum NiuAmapBasemapContinuityPolicy {
    static let fullCoverageMarginPixels: Double = 2.0

    static func riderSafetyMarginPixels(targetWidth: Double, targetHeight: Double) -> Double {
        let width = targetWidth.isFinite && targetWidth > 0 ? targetWidth : 345
        let height = targetHeight.isFinite && targetHeight > 0 ? targetHeight : 255
        return max(6, min(24, min(width, height) * 0.08))
    }

    static func fullyCovers(_ metrics: NiuAmapBasemapViewportMetrics) -> Bool {
        metrics.minimumCornerMarginPixels >= fullCoverageMarginPixels
    }

    static func canRender(_ metrics: NiuAmapBasemapViewportMetrics?, preloadEnabled: Bool,
                          targetWidth: Double, targetHeight: Double) -> Bool {
        guard let metrics else { return false }
        if fullyCovers(metrics) { return true }
        guard preloadEnabled else { return false }
        return metrics.riderMarginPixels >= riderSafetyMarginPixels(
            targetWidth: targetWidth, targetHeight: targetHeight)
    }

    static func usesPartial(_ metrics: NiuAmapBasemapViewportMetrics?, preloadEnabled: Bool,
                            targetWidth: Double, targetHeight: Double) -> Bool {
        guard canRender(metrics, preloadEnabled: preloadEnabled,
                        targetWidth: targetWidth, targetHeight: targetHeight),
              let metrics else { return false }
        return !fullyCovers(metrics)
    }
}

/// Speed-aware prefetch threshold for one existing static basemap. It is capped
/// below the worst-case fresh-snapshot margin so a static heading cannot create
/// a request loop under the existing minimum request interval.
enum NiuAmapBasemapPrefetchPolicy {
    static let minimumRequestIntervalSeconds: TimeInterval = 5.0
    static let baseMarginPixels: Double = 10.0
    static let leadSeconds: Double = 6.0
    static let maximumMarginFraction: Double = 0.18

    static func requiredMarginPixels(speedKmh: Double?, latitude: Double, zoom: Int,
                                     scale: Double, targetWidth: Double, targetHeight: Double) -> Double {
        let width = targetWidth.isFinite && targetWidth > 0 ? targetWidth : 345
        let height = targetHeight.isFinite && targetHeight > 0 ? targetHeight : 255
        let viewportRadius = hypot(0.5 * width, 0.68 * height)
        let maxMargin = max(6, viewportRadius * maximumMarginFraction)
        let safeScale = scale.isFinite && scale > 0 ? scale : 1
        let metersPerPixel = NiuAmapStaticMapProjection.metersPerPixel(latitude: latitude, zoom: zoom)
        let pixelsPerMeter = metersPerPixel.isFinite && metersPerPixel > 0
            ? safeScale / metersPerPixel : 0
        let speed = max(0, min(80, speedKmh?.isFinite == true ? (speedKmh ?? 0) : 0)) / 3.6
        let motionMargin = speed * leadSeconds * pixelsPerMeter
        let required = baseMarginPixels + (motionMargin.isFinite ? motionMargin : 0)
        return min(maxMargin, max(6, required))
    }

    static func needsPrefetch(metrics: NiuAmapBasemapViewportMetrics?, preloadEnabled: Bool,
                              speedKmh: Double?, latitude: Double, zoom: Int, scale: Double,
                              targetWidth: Double, targetHeight: Double) -> Bool {
        guard let metrics else { return true }
        guard preloadEnabled else { return !NiuAmapBasemapContinuityPolicy.fullyCovers(metrics) }
        let required = requiredMarginPixels(
            speedKmh: speedKmh, latitude: latitude, zoom: zoom, scale: scale,
            targetWidth: targetWidth, targetHeight: targetHeight)
        return metrics.minimumCornerMarginPixels <= required
    }
}

/// Pure monotonic gate for AMap routing requests. Reserving a slot guarantees
/// adjacent starts are at least `minimumInterval` apart even when unrelated
/// planning/reroute call sites try to issue at the same time.
struct NiuAmapRouteRateLimiter {
    let minimumInterval: TimeInterval
    private(set) var nextAllowedStart: TimeInterval = -.infinity

    init(minimumInterval: TimeInterval = NiuAmapWeb.routeMinimumIntervalSeconds) {
        self.minimumInterval = max(0, minimumInterval)
    }

    mutating func delayBeforeStart(now: TimeInterval) -> TimeInterval {
        let start = max(now, nextAllowedStart)
        nextAllowedStart = start + minimumInterval
        return max(0, start - now)
    }

    mutating func deferNextStart(until time: TimeInterval) {
        nextAllowedStart = max(nextAllowedStart, time)
    }
}

enum NiuAmapWeb {
    static let host = "restapi.amap.com"
    static let maximumResponseBytes = 1_048_576
    static let maximumStaticMapBytes = 4_000_000
    /// AMap Web Service routing quota is one request per second; leave a small
    /// scheduling margin so adjacent requests never share a one-second bucket.
    static let routeMinimumIntervalSeconds: TimeInterval = 1.15
    static let routeQPSRetryDelaySeconds: TimeInterval = 1.3
    static let routeQPSMaximumRetries = 1

    /// Only QPS/concurrency rejection is retried. Daily quota, key or permission
    /// failures are surfaced unchanged and must never be retried automatically.
    static func isQpsRateLimitResponse(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              stringValue(object["status"]) != "1" else { return false }
        let infocode = stringValue(object["infocode"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let info = stringValue(object["info"])?.uppercased() ?? ""
        return infocode == "10004" || info.contains("CUQPS") || info.contains("QPS") ||
            info.contains("TOO_FREQUENT")
    }

    static func poiSearchURL(keywords: String, key: String) -> URL? {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKeywords = keywords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, !trimmedKeywords.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/v3/place/text"
        components.queryItems = [
            URLQueryItem(name: "key", value: trimmedKey),
            URLQueryItem(name: "keywords", value: trimmedKeywords),
            URLQueryItem(name: "offset", value: "10"),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "extensions", value: "base")
        ]
        return components.url
    }

    static func formattingGcj02(_ p: NiuGeoPoint) -> String {
        let gcj = NiuAmapCoordinate.wgs84ToGcj02(p)
        return String(format: "%.6f,%.6f", gcj.longitude, gcj.latitude)
    }

    static func roundedGcj02Coordinate(_ gcj: NiuGeoPoint) -> NiuGeoPoint {
        NiuGeoPoint(latitude: (gcj.latitude * 1_000_000).rounded() / 1_000_000,
                    longitude: (gcj.longitude * 1_000_000).rounded() / 1_000_000)
    }

    static func formattingGcj02Coordinate(_ gcj: NiuGeoPoint) -> String {
        let rounded = roundedGcj02Coordinate(gcj)
        return String(format: "%.6f,%.6f", rounded.longitude, rounded.latitude)
    }

    static func staticMapURL(centerGcj02: NiuGeoPoint, zoom: Int, width: Int, height: Int, key: String, highDensity: Bool = true) -> URL? {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty,
              (1...17).contains(zoom),
              (1...1024).contains(width), (1...1024).contains(height),
              centerGcj02.latitude.isFinite, centerGcj02.longitude.isFinite,
              abs(centerGcj02.latitude) <= 90, abs(centerGcj02.longitude) <= 180 else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/v3/staticmap"
        components.queryItems = [
            URLQueryItem(name: "location", value: formattingGcj02Coordinate(centerGcj02)),
            URLQueryItem(name: "zoom", value: String(zoom)),
            URLQueryItem(name: "size", value: "\(width)*\(height)"),
            URLQueryItem(name: "scale", value: highDensity && zoom < 17 ? "2" : "1"),
            URLQueryItem(name: "key", value: trimmedKey)
        ]
        return components.url
    }

    static func motorPlate(_ raw: String?, mode: NiuAmapVehicleMode, consent: Bool) -> String? {
        guard mode == .motor, consent, let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.count <= 32 else { return nil }
        return value
    }

    static func directionURL(mode: NiuAmapVehicleMode, key: String,
                             originWgs84: NiuGeoPoint, destinationWgs84: NiuGeoPoint,
                             plate: String? = nil, plateConsent: Bool = false) -> URL? {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return nil }
        guard originWgs84.latitude.isFinite, originWgs84.longitude.isFinite,
              destinationWgs84.latitude.isFinite, destinationWgs84.longitude.isFinite,
              abs(originWgs84.latitude) <= 90, abs(originWgs84.longitude) <= 180,
              abs(destinationWgs84.latitude) <= 90, abs(destinationWgs84.longitude) <= 180 else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/v5/direction/\(mode.apiPath)"
        var items = [
            URLQueryItem(name: "key", value: trimmedKey),
            URLQueryItem(name: "origin", value: formattingGcj02(originWgs84)),
            URLQueryItem(name: "destination", value: formattingGcj02(destinationWgs84)),
            URLQueryItem(name: "show_fields", value: "polyline,cost,navi")
        ]
        if mode == .bicycle { items.append(URLQueryItem(name: "strategy", value: "0")) }
        if let value = motorPlate(plate, mode: mode, consent: plateConsent) {
            items.append(URLQueryItem(name: "plate", value: value))
        }
        if let alternative = mode.alternativeRouteValue {
            items.append(URLQueryItem(name: "alternative_route", value: String(alternative)))
        }
        components.queryItems = items
        return components.url
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func parseLonLat(_ text: String) -> NiuGeoPoint? {
        let parts = text.split(separator: ",")
        guard parts.count == 2,
              let lon = Double(parts[0].trimmingCharacters(in: .whitespacesAndNewlines)),
              let lat = Double(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)),
              lon.isFinite, lat.isFinite, abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        return NiuAmapCoordinate.gcj02ToWgs84(NiuGeoPoint(latitude: lat, longitude: lon))
    }

    private static func polylinePoints(_ value: Any?) -> [NiuGeoPoint] {
        var texts: [String] = []
        if let text = value as? String {
            texts.append(text)
        } else if let array = value as? [Any] {
            for item in array {
                if let text = item as? String {
                    texts.append(text)
                } else if let pair = item as? [Any], pair.count >= 2,
                          let lon = doubleValue(pair[0]), let lat = doubleValue(pair[1]),
                          lon.isFinite, lat.isFinite, abs(lat) <= 90, abs(lon) <= 180 {
                    texts.append("\(lon),\(lat)")
                }
            }
        }
        var points: [NiuGeoPoint] = []
        for text in texts {
            for segment in text.split(separator: ";") {
                let cleaned = String(segment).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }
                guard let point = parseLonLat(cleaned) else { continue }
                if points.last != point { points.append(point) }
            }
        }
        return points
    }

    private static func parseRestriction(_ path: [String: Any]) -> Int? {
        guard let raw = path["restriction"] else { return nil }
        let value: Int?
        if let number = raw as? NSNumber {
            let double = number.doubleValue
            value = double.isFinite && double == Double(Int(double)) ? Int(double) : nil
        } else if let text = raw as? String {
            value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            value = nil
        }
        switch value {
        case 0: return 0
        case 1: return 1
        default: return nil
        }
    }

    static func parsePois(data: Data) throws -> [NiuAmapPoi] {
        guard data.count <= maximumResponseBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NiuAmapWebError.invalidResponse
        }
        guard stringValue(object["status"]) == "1" else { throw NiuAmapWebError.requestFailed }
        guard let pois = object["pois"] as? [[String: Any]] else { throw NiuAmapWebError.noResult }
        var result: [NiuAmapPoi] = []
        for item in pois {
            guard let locationText = item["location"] as? String,
                  let coordinate = parseLonLat(locationText) else { continue }
            let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var parts: [String] = []
            for key in ["pname", "cityname", "adname", "address"] {
                guard let value = (item[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !value.isEmpty, value != "[]", !parts.contains(value) else { continue }
                parts.append(value)
            }
            let area = parts.isEmpty ? nil : parts.joined(separator: " ")
            result.append(NiuAmapPoi(name: name.isEmpty ? NiuCL("未命名地点") : name, area: area, coordinate: coordinate))
        }
        guard !result.isEmpty else { throw NiuAmapWebError.noResult }
        return result
    }

    static let maximumRouteDurationSeconds: TimeInterval = 7 * 24 * 60 * 60

    static func parseRouteDuration(_ value: Any?) -> TimeInterval? {
        guard let raw = doubleValue(value), raw.isFinite, raw > 0,
              raw <= maximumRouteDurationSeconds else { return nil }
        return TimeInterval(raw.rounded())
    }

    static func parseRoutes(data: Data, mode: NiuAmapVehicleMode, plateSubmitted: Bool = false) throws -> [NiuRouteOption] {
        guard data.count <= maximumResponseBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NiuAmapWebError.invalidResponse
        }
        guard stringValue(object["status"]) == "1" else { throw NiuAmapWebError.requestFailed }
        guard let routeObject = object["route"] as? [String: Any],
              let paths = routeObject["paths"] as? [[String: Any]], !paths.isEmpty else {
            throw NiuAmapWebError.noUsableRoute
        }
        var options: [NiuRouteOption] = []
        var sawRestricted = false
        for path in paths {
            let restriction = parseRestriction(path)
            if mode == .motor && restriction == 1 {
                sawRestricted = true
                continue
            }
            guard let parsed = parsePathGeometry(path) else { continue }
            var duration: TimeInterval?
            if let cost = path["cost"] as? [String: Any],
               let parsedCostDuration = parseRouteDuration(cost["duration"]) {
                duration = parsedCostDuration
            } else if let parsedPathDuration = parseRouteDuration(path["duration"]) {
                duration = parsedPathDuration
            }
            var notes: [String] = []
            if mode == .motor {
                notes.append(plateSubmitted ? "已提交号牌，请核对实际限行和通行规定" : "未提交号牌，未校验限行/通行权限")
                if restriction == nil { notes.append("限行信息未知，请自行确认") }
            } else if restriction == 1 {
                notes.append("路线含受限路段，请自行确认")
            }
            let geometry = NiuRouteGeometry(points: parsed.points, steps: parsed.steps,
                                            expectedTravelTime: duration ?? 0)
            guard let geometry else { continue }
            let option = NiuRouteOption(geometry: geometry, name: parsed.roadName,
                                        durationSeconds: duration,
                                        notes: notes.isEmpty ? nil : notes.joined(separator: "；"),
                                        provider: .amap,
                                        coordinateUsesWGS84: true)
            options.append(option)
        }
        guard !options.isEmpty else {
            throw sawRestricted ? NiuAmapWebError.restrictedRoute : NiuAmapWebError.noUsableRoute
        }
        return NiuRouteOption.distinct(options)
    }

    private struct ParsedPath {
        let points: [NiuGeoPoint]
        let steps: [NiuRouteStepInput]
        let roadName: String?
    }

    private static func parsePathGeometry(_ path: [String: Any]) -> ParsedPath? {
        guard let stepsJson = path["steps"] as? [[String: Any]] else { return nil }
        var allPoints: [NiuGeoPoint] = []
        var stepInputs: [NiuRouteStepInput] = []
        var roadName: String?
        var accumulated = 0.0
        for step in stepsJson {
            let stepPoints = polylinePoints(step["polyline"])
            if stepPoints.isEmpty { continue }
            let stepStartDistance = accumulated
            for point in stepPoints {
                guard let last = allPoints.last else {
                    allPoints.append(point)
                    continue
                }
                if last != point {
                    accumulated += NiuNavigationGeometry.distanceMeters(from: last, to: point)
                    allPoints.append(point)
                }
            }
            let instructionRaw = (step["instruction"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let navi = step["navi"] as? [String: Any]
            let assistant = (navi?["assistant_action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let action = (navi?["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let instruction = !instructionRaw.isEmpty ? instructionRaw : (!assistant.isEmpty ? assistant : action)
            let roadPrimary = (step["road"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let roadAlternate = (step["road_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let stepRoad = roadPrimary?.isEmpty == false ? roadPrimary : roadAlternate
            stepInputs.append(NiuRouteStepInput(distanceMeters: max(0, accumulated - stepStartDistance),
                                                instruction: instruction,
                                                roadName: stepRoad ?? ""))
            if roadName == nil, let stepRoad, !stepRoad.isEmpty { roadName = stepRoad }
        }
        guard allPoints.count >= 2 else { return nil }
        return ParsedPath(points: allPoints, steps: stepInputs, roadName: roadName)
    }
}

extension NiuRouteOption {
    static func distinct(_ options: [NiuRouteOption]) -> [NiuRouteOption] {
        var result: [NiuRouteOption] = []
        for option in options where !result.contains(where: { $0.geometry.points == option.geometry.points }) {
            result.append(option)
        }
        return result
    }
}

enum NiuRouteOptionSelection {
    static func normalizedIndex(_ index: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(0, index), count - 1)
    }

    static func selected(in options: [NiuRouteOption], index: Int) -> NiuRouteOption? {
        guard options.indices.contains(index) else { return nil }
        return options[index]
    }
}

/// Foundation-only cycling ETA estimator. Pre-ride uses 25 km/h; while
/// following it adapts to this ride's time-weighted actual moving average
/// (distance over valid moving time, never instantaneous speed). No persistence.
struct NiuRouteEtaEstimator: Equatable, Sendable {
    static let defaultSpeedKmh = 25.0
    static let minimumAverageSpeedKmh = 3.0
    static let maximumAverageSpeedKmh = 80.0
    static let minimumMovingSpeedKmh = 1.0
    static let maximumInstantSpeedKmh = 80.0
    static let maximumAccuracyMeters = 50.0
    static let maximumGapSeconds = 8.0
    static let minimumMovingSeconds = 10.0
    static let minimumPairDistanceMeters = 0.5

    private struct Sample: Equatable, Sendable {
        let point: NiuGeoPoint
        let timestamp: TimeInterval
        let speedKmh: Double?
    }

    private var last: Sample?
    private var movingMeters = 0.0
    private var movingSeconds = 0.0

    var hasLiveEstimate: Bool { averageSpeedKmh != nil }

    var averageSpeedKmh: Double? {
        guard movingSeconds >= Self.minimumMovingSeconds, movingMeters.isFinite,
              movingMeters > 0 else { return nil }
        let average = movingMeters / movingSeconds * 3.6
        guard average.isFinite, average >= Self.minimumAverageSpeedKmh,
              average <= Self.maximumAverageSpeedKmh else { return nil }
        return average
    }

    var effectiveSpeedKmh: Double { averageSpeedKmh ?? Self.defaultSpeedKmh }

    mutating func reset() {
        last = nil
        movingMeters = 0
        movingSeconds = 0
    }

    mutating func record(_ fix: NiuLocationFix) {
        record(latitude: fix.latitude, longitude: fix.longitude, timestamp: fix.timestamp,
               speedMetersPerSecond: fix.speedMetersPerSecond,
               horizontalAccuracy: fix.horizontalAccuracy)
    }

    mutating func record(latitude: Double, longitude: Double, timestamp: TimeInterval,
                         speedMetersPerSecond: Double? = nil,
                         horizontalAccuracy: Double? = nil) {
        guard latitude.isFinite, longitude.isFinite,
              abs(latitude) <= 90, abs(longitude) <= 180, timestamp.isFinite else { return }
        if let horizontalAccuracy {
            guard horizontalAccuracy.isFinite, horizontalAccuracy >= 0,
                  horizontalAccuracy <= Self.maximumAccuracyMeters else { return }
        }
        var measuredKmh: Double?
        if let speedMetersPerSecond {
            guard speedMetersPerSecond.isFinite, speedMetersPerSecond >= 0 else { return }
            let kmh = speedMetersPerSecond * 3.6
            guard kmh <= Self.maximumInstantSpeedKmh else { return }
            measuredKmh = kmh
        }
        let current = Sample(point: NiuGeoPoint(latitude: latitude, longitude: longitude),
                             timestamp: timestamp, speedKmh: measuredKmh)
        guard let previous = last else {
            last = current
            return
        }
        let dt = timestamp - previous.timestamp
        guard dt > 0 else { return }
        last = current
        guard dt <= Self.maximumGapSeconds else { return }
        let distance = NiuNavigationGeometry.distanceMeters(from: previous.point, to: current.point)
        guard distance.isFinite, distance >= Self.minimumPairDistanceMeters else { return }
        let geometryKmh = distance / dt * 3.6
        guard geometryKmh.isFinite, geometryKmh <= Self.maximumInstantSpeedKmh else { return }
        // Prefer trusted measured speed for moving/stop classification; the ETA
        // itself still comes from accumulated geometry distance over moving time.
        let judgedKmh = measuredKmh ?? previous.speedKmh ?? geometryKmh
        guard judgedKmh.isFinite, judgedKmh >= Self.minimumMovingSpeedKmh,
              judgedKmh <= Self.maximumInstantSpeedKmh else { return }
        movingMeters += distance
        movingSeconds += dt
    }

    static func estimatedDurationSeconds(distanceMeters: Double,
                                         speedKmh: Double = NiuRouteEtaEstimator.defaultSpeedKmh) -> TimeInterval? {
        guard distanceMeters.isFinite, distanceMeters >= 0,
              speedKmh.isFinite, speedKmh > 0 else { return nil }
        return distanceMeters * 3.6 / speedKmh
    }

    func estimatedDurationSeconds(distanceMeters: Double) -> TimeInterval? {
        Self.estimatedDurationSeconds(distanceMeters: distanceMeters, speedKmh: effectiveSpeedKmh)
    }
}

/// Display-only navigation progress anchor retained across successful automatic reroutes.
/// Pure mapping keeps the displayed fraction continuous while remapping the remaining leg.
struct NiuNavigationProgressAnchor: Equatable, Sendable {
    let baseFraction: Double
    let startFraction: Double
}

struct NiuNavigationProgressState: Equatable, Sendable {
    private(set) var anchor: NiuNavigationProgressAnchor?
    private(set) var lastDisplayedFraction: Double?

    init(anchor: NiuNavigationProgressAnchor? = nil, lastDisplayedFraction: Double? = nil) {
        self.anchor = anchor
        self.lastDisplayedFraction = lastDisplayedFraction
    }

    private static func clamp(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }

    private var previous: Double {
        guard let lastDisplayedFraction else { return 0 }
        return Self.clamp(lastDisplayedFraction)
    }

    private static func mapped(_ rawFraction: Double, anchor: NiuNavigationProgressAnchor?) -> Double {
        let raw = clamp(rawFraction)
        guard let anchor else { return raw }
        let base = clamp(anchor.baseFraction)
        let start = clamp(anchor.startFraction)
        let span = 1 - start
        guard span > 0.000_000_1 else { return raw >= 1 ? 1 : base }
        let normalized = min(1, max(0, (raw - start) / span))
        return clamp(base + normalized * (1 - base))
    }

    /// Pure display lookup: invalid, off-route or regressing samples keep the last displayed value.
    func displayedFraction(rawFraction: Double?, onRoute: Bool) -> Double {
        let previous = previous
        guard onRoute, let rawFraction, rawFraction.isFinite else { return previous }
        return max(previous, Self.mapped(rawFraction, anchor: anchor))
    }

    @discardableResult
    mutating func accept(rawFraction: Double?, onRoute: Bool) -> Double {
        let next = displayedFraction(rawFraction: rawFraction, onRoute: onRoute)
        lastDisplayedFraction = next
        return next
    }

    /// Installs a new leg anchor at a successful automatic reroute, pinning the displayed
    /// fraction and normalizing any advance already made along the replacement route.
    @discardableResult
    mutating func installAutoReplanAnchor(previousDisplayedFraction: Double? = nil,
                                          replacementStartFraction: Double? = nil) -> Double {
        let requested = previousDisplayedFraction.flatMap { $0.isFinite ? $0 : nil }
        let base = max(previous, requested.map(Self.clamp) ?? previous)
        let start = replacementStartFraction.flatMap { $0.isFinite ? $0 : nil } ?? 0
        anchor = NiuNavigationProgressAnchor(baseFraction: base, startFraction: Self.clamp(start))
        lastDisplayedFraction = base
        return base
    }

    mutating func reset() {
        anchor = nil
        lastDisplayedFraction = nil
    }
}

/// Session-scoped navigation ETA anchor: a fixed absolute arrival deadline and the last valid
/// remaining distance. It advances only when fresh on-route progress is accepted, never on redraws.
struct NiuNavigationEtaAnchor: Equatable, Sendable {
    let deadlineEpochSeconds: TimeInterval
    let remainingMeters: Double
    let estimated: Bool
}

struct NiuNavigationEtaDisplay: Equatable, Sendable {
    let arrival: String
    let minutes: Int
    let remainingMeters: Double
    let estimated: Bool
    let remainingSeconds: TimeInterval

    var km: String {
        let meters = remainingMeters.isFinite ? max(0, remainingMeters) : 0
        return String(format: "%.1f", meters / 1000)
    }
}

enum NiuRouteEtaPresentation {
    static func usesDistanceEstimate(_ option: NiuRouteOption) -> Bool {
        if option.provider == .amap, let duration = option.durationSeconds,
           duration.isFinite, duration > 0 { return false }
        return true
    }

    static func optionDurationSeconds(_ option: NiuRouteOption,
                                      speedKmh: Double = NiuRouteEtaEstimator.defaultSpeedKmh) -> TimeInterval? {
        if option.provider == .amap, let duration = option.durationSeconds,
           duration.isFinite, duration > 0 { return duration }
        return NiuRouteEtaEstimator.estimatedDurationSeconds(distanceMeters: option.geometry.totalMeters,
                                                             speedKmh: speedKmh)
    }

    static func remainingDurationSeconds(option: NiuRouteOption?, geometry: NiuRouteGeometry,
                                         remainingMeters: Double,
                                         speedKmh: Double = NiuRouteEtaEstimator.defaultSpeedKmh) -> TimeInterval? {
        let remaining = remainingMeters.isFinite ? max(0, remainingMeters) : 0
        if let option, option.provider == .amap, let duration = option.durationSeconds,
           duration.isFinite, duration > 0 {
            guard geometry.totalMeters.isFinite, geometry.totalMeters > 0 else { return 0 }
            let fraction = min(1, max(0, remaining / geometry.totalMeters))
            return duration * fraction
        }
        return NiuRouteEtaEstimator.estimatedDurationSeconds(distanceMeters: remaining, speedKmh: speedKmh)
    }

    /// Initial fixed deadline from the planned full route (used until fresh on-route progress exists).
    static func plannedNavigationAnchor(option: NiuRouteOption?, geometry: NiuRouteGeometry,
                                        now: TimeInterval) -> NiuNavigationEtaAnchor? {
        guard let option, now.isFinite,
              geometry.totalMeters.isFinite, geometry.totalMeters >= 0 else { return nil }
        guard let duration = optionDurationSeconds(option, speedKmh: NiuRouteEtaEstimator.defaultSpeedKmh),
              duration.isFinite, duration >= 0 else { return nil }
        return NiuNavigationEtaAnchor(deadlineEpochSeconds: now + duration,
                                      remainingMeters: geometry.totalMeters,
                                      estimated: usesDistanceEstimate(option))
    }

    /// Updated deadline/remaining distance derived once from an accepted fresh on-route fix.
    static func navigationAnchor(option: NiuRouteOption?, geometry: NiuRouteGeometry,
                                 remainingMeters: Double, speedKmh: Double,
                                 now: TimeInterval) -> NiuNavigationEtaAnchor? {
        guard let option, now.isFinite,
              remainingMeters.isFinite, remainingMeters >= 0 else { return nil }
        guard let remainingSeconds = remainingDurationSeconds(
            option: option, geometry: geometry, remainingMeters: remainingMeters, speedKmh: speedKmh),
              remainingSeconds.isFinite, remainingSeconds >= 0 else { return nil }
        return NiuNavigationEtaAnchor(deadlineEpochSeconds: now + remainingSeconds,
                                      remainingMeters: remainingMeters,
                                      estimated: usesDistanceEstimate(option))
    }

    /// Pure display projection: fixed arrival clock, minutes counted down from the deadline
    /// (clamped at zero), and the retained remaining distance.
    static func display(anchor: NiuNavigationEtaAnchor, now: TimeInterval,
                        calendar: Calendar = .current) -> NiuNavigationEtaDisplay {
        let rawRemaining = anchor.deadlineEpochSeconds - now
        let remainingSeconds = rawRemaining.isFinite ? max(0, rawRemaining) : 0
        let roundedMinutes = max(0, (remainingSeconds / 60).rounded(.up))
        let minutes = roundedMinutes >= Double(Int.max) ? Int.max : Int(roundedMinutes)
        let deadline = anchor.deadlineEpochSeconds.isFinite ? anchor.deadlineEpochSeconds : now
        let components = calendar.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: deadline))
        let arrival = String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
        let meters = anchor.remainingMeters.isFinite ? max(0, anchor.remainingMeters) : 0
        return NiuNavigationEtaDisplay(arrival: arrival, minutes: minutes, remainingMeters: meters,
                                       estimated: anchor.estimated, remainingSeconds: remainingSeconds)
    }
}

// MARK: - ReplayKit 帧传输：仅本机回环 + App Group 密钥认证

enum NiuScreenIPCError: Error, Equatable {
    case invalidPacket
    case invalidSecret
    case oversizedFrame
    case sessionMismatch
    case unavailable
}

struct NiuScreenFrameHeader: Equatable, Sendable {
    let sessionID: UUID
    let sequence: UInt32
    let timestampMilliseconds: UInt64
    let width: UInt32
    let height: UInt32
}

struct NiuDecodedScreenFrame: Equatable {
    let header: NiuScreenFrameHeader
    let jpegData: Data
}

enum NiuScreenIPC {
    static let magic: [UInt8] = [0x4E, 0x53, 0x46, 0x32] // NSF2（AES-GCM 封装）
    static let plaintextMagic: [UInt8] = [0x4E, 0x53, 0x49, 0x32] // NSI2
    static let prefixLength = 4
    static let maximumSealedBytes = 1_400_000
    static let maximumPayloadBytes = 1_200_000

    /// 外层为 4 字节长度 + AES-GCM 密文（nonce 12 + 密文 + tag 16），不含明文 JPEG。
    static func encode(jpegData: Data, header: NiuScreenFrameHeader, secret: Data) throws -> Data {
        guard jpegData.count > 0, jpegData.count <= maximumPayloadBytes else {
            throw NiuScreenIPCError.oversizedFrame
        }
        guard secret.count >= 16 else { throw NiuScreenIPCError.invalidSecret }
        var plaintext = Data(capacity: 44 + jpegData.count)
        plaintext.append(contentsOf: plaintextMagic)
        plaintext.append(contentsOf: withUnsafeBytes(of: header.sessionID.uuid) { Array($0) })
        appendUInt32(header.sequence, to: &plaintext)
        appendUInt64(header.timestampMilliseconds, to: &plaintext)
        appendUInt32(header.width, to: &plaintext)
        appendUInt32(header.height, to: &plaintext)
        appendUInt32(UInt32(jpegData.count), to: &plaintext)
        plaintext.append(jpegData)
        let key = SymmetricKey(data: secret)
        // 不显式传 nonce，由 CryptoKit 为每次封装生成随机 96-bit nonce。
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined, combined.count <= maximumSealedBytes else {
            throw NiuScreenIPCError.oversizedFrame
        }
        var wire = Data(capacity: prefixLength + combined.count)
        appendUInt32(UInt32(combined.count), to: &wire)
        wire.append(combined)
        return wire
    }

    static func decode(_ packet: Data, secret: Data, expectedSession: UUID? = nil) throws -> NiuDecodedScreenFrame {
        guard secret.count >= 16 else { throw NiuScreenIPCError.invalidSecret }
        guard packet.count >= prefixLength + 12 + 16 else { throw NiuScreenIPCError.invalidPacket }
        let bytes = [UInt8](packet)
        let sealedLength = Int(readUInt32(bytes, 0))
        guard sealedLength > 0, sealedLength <= maximumSealedBytes,
              prefixLength + sealedLength == packet.count else { throw NiuScreenIPCError.invalidPacket }
        let combined = Data(bytes[prefixLength..<(prefixLength + sealedLength)])
        let key = SymmetricKey(data: secret)
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            plaintext = try AES.GCM.open(box, using: key)
        } catch {
            throw NiuScreenIPCError.invalidPacket
        }
        guard plaintext.count >= 44 else { throw NiuScreenIPCError.invalidPacket }
        let inner = [UInt8](plaintext)
        guard Array(inner[0..<4]) == plaintextMagic else { throw NiuScreenIPCError.invalidPacket }
        let sessionBytes = Array(inner[4..<20])
        let sessionID = UUID(uuid: (sessionBytes[0], sessionBytes[1], sessionBytes[2], sessionBytes[3],
                                    sessionBytes[4], sessionBytes[5], sessionBytes[6], sessionBytes[7],
                                    sessionBytes[8], sessionBytes[9], sessionBytes[10], sessionBytes[11],
                                    sessionBytes[12], sessionBytes[13], sessionBytes[14], sessionBytes[15]))
        if let expectedSession, expectedSession != sessionID {
            throw NiuScreenIPCError.sessionMismatch
        }
        let sequence = readUInt32(inner, 20)
        let timestamp = readUInt64(inner, 24)
        let width = readUInt32(inner, 32)
        let height = readUInt32(inner, 36)
        let payloadLength = Int(readUInt32(inner, 40))
        guard payloadLength > 0, payloadLength <= maximumPayloadBytes,
              inner.count == 44 + payloadLength else { throw NiuScreenIPCError.invalidPacket }
        let payload = Data(inner[44..<inner.count])
        return NiuDecodedScreenFrame(
            header: NiuScreenFrameHeader(sessionID: sessionID, sequence: sequence,
                                         timestampMilliseconds: timestamp,
                                         width: width, height: height),
            jpegData: payload
        )
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    private static func appendUInt64(_ value: UInt64, to data: inout Data) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((value >> UInt64(shift)) & 0xff))
        }
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16) |
            (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
    }

    private static func readUInt64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 { value = (value << 8) | UInt64(bytes[offset + index]) }
        return value
    }
}

// MARK: - 共享配置（App Group）与回环服务

struct NiuPhoneStartup: Codable, Equatable, Sendable {
    let history: String?
    let discoveryDeadline: TimeInterval?
}

/// One phone-hotspot startup. Only the navigation handshake can confirm a candidate.
struct NiuPhoneHotspotPeers {
    var attempts = 0
    private var tried = Set<String>()
    private var cursor = 0

    static func addresses(local: String, prefix: Int) -> [String] {
        var ip = in_addr()
        guard (8...30).contains(prefix), inet_pton(AF_INET, local, &ip) == 1 else { return [] }
        let source = UInt32(bigEndian: ip.s_addr)
        guard source >> 24 == 10 || source >> 16 == 0xc0a8 || source >> 20 == 0xac1 else { return [] }
        let mask = UInt32.max << (32 - max(24, prefix))
        let base = source & mask
        return (1..<(~mask)).compactMap { offset -> String? in
            let host = base | offset
            guard host != source else { return nil }
            return [24, 16, 8, 0].map { String((host >> $0) & 255) }.joined(separator: ".")
        }
    }

    private static func hotspotPrefix(_ local: String) -> Int? {
        var head: UnsafeMutablePointer<ifaddrs>?
        var ip = in_addr()
        guard inet_pton(AF_INET, local, &ip) == 1, getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(first) }
        for node in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = node.pointee
            guard String(cString: item.ifa_name).hasPrefix("bridge"),
                  let address = item.ifa_addr, address.pointee.sa_family == AF_INET,
                  let mask = item.ifa_netmask else { continue }
            let value = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            guard value == ip.s_addr else { continue }
            return mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr.nonzeroBitCount
            }
        }
        return nil
    }

    mutating func retry(local: String, history: String?, primary: String, current: String,
                        deadline: TimeInterval, retryAt: TimeInterval, active: () -> Bool) -> String {
        let now = ProcessInfo.processInfo.systemUptime
        let until = min(retryAt, NiuPhoneHotspotTcpWait.searchUntil(now: now, deadline: deadline))
        var alternate: String?
        if current == primary, until > now {
            alternate = next(local: local, history: history, previous: current, deadline: until, active: active)
        }
        return NiuPhoneHotspotTcpWait.retryTarget(primary: primary, current: current, alternate: alternate)
    }

    mutating func next(local: String, history: String?, previous: String?, deadline: TimeInterval,
                       active: () -> Bool) -> String? {
        if let previous { tried.insert(previous) }
        guard active(), ProcessInfo.processInfo.systemUptime < deadline,
              let prefix = Self.hotspotPrefix(local) else { return nil }
        let hosts = Self.addresses(local: local, prefix: prefix)
        if let history, hosts.contains(history), tried.insert(history).inserted { return history }
        guard !hosts.isEmpty else { return nil }
        while active(), ProcessInfo.processInfo.systemUptime < deadline {
            for _ in hosts {
                let left = deadline - ProcessInfo.processInfo.systemUptime
                guard active(), left > 0 else { return nil }
                let host = hosts[cursor % hosts.count]
                cursor = (cursor + 1) % hosts.count
                if tried.contains(host) { continue }
                guard Self.hotspotPrefix(local) == prefix else { return nil }
                if NiuProjectionPort.available(local: local, host: host, milliseconds: Int32(min(0.2, left) * 1000)) {
                    tried.insert(host)
                    return host
                }
            }
            for _ in 0..<8 {
                guard active(), ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        return nil
    }
}

enum NiuProjectionPort {
    // Only test the projection port on the bound Wi-Fi interface, without sending any data.
    static func available(local: String, host: String, milliseconds: Int32) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              inet_pton(AF_INET, local, &addr.sin_addr) == 1 else { return false }
        let bound = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, size) }
        }
        addr.sin_port = UInt16(11119).bigEndian
        guard bound == 0, inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return false }
        let result = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return Darwin.poll(&event, 1, milliseconds) > 0 && event.revents & Int16(POLLOUT) != 0
            && getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0
    }
}

/// One sequence per phone-hotspot TCP connection, shared with ReplayKit.
/// Times use system uptime. A single valid ACK is sufficient when firmware
/// coalesces both starts. A second ACK can extend the decoder warm-up once.
struct NiuPhoneHotspotStartSequence: Sendable {
    static let handshakeDelay: TimeInterval = 1
    static let repeatDelay: TimeInterval = 0.410
    static let decoderDelay: TimeInterval = 1.240
    static let ackTimeout: TimeInterval = 5

    let firstStartAt: TimeInterval
    private(set) var secondStartAt: TimeInterval?
    private var confirmedAt: TimeInterval?
    private var secondConfirmed = false

    init(firstStartAt: TimeInterval) { self.firstStartAt = firstStartAt }

    mutating func takeSecondStart(at now: TimeInterval) -> Bool {
        guard secondStartAt == nil, now >= firstStartAt + Self.repeatDelay,
              confirmedAt != nil || now < firstStartAt + Self.ackTimeout else { return false }
        secondStartAt = now
        return true
    }

    mutating func confirm(at now: TimeInterval) {
        guard now >= firstStartAt, now < firstStartAt + Self.ackTimeout else { return }
        if let secondStartAt, now >= secondStartAt {
            guard !secondConfirmed else { return }
            secondConfirmed = true
        } else if confirmedAt != nil { return }
        confirmedAt = now
    }

    func allowsVideo(at now: TimeInterval) -> Bool {
        guard let secondStartAt, let confirmedAt else { return false }
        return now >= max(secondStartAt, confirmedAt) + Self.decoderDelay
    }

    /// Pad the standalone Annex-B configuration only, before computing length and CRC.
    /// Preserve every SPS/PPS byte, including larger configurations.
    static func parameterPacket(_ original: Data) -> Data {
        guard !original.isEmpty, original.count < 30 else { return original }
        return original + Data(repeating: 0, count: 30 - original.count)
    }
}

/// Shared phone-hotspot first TCP connection phase and redacted status/diagnostic text.
enum NiuPhoneHotspotTcpWait {
    static let budget: TimeInterval = 90
    static let connectTimeout: TimeInterval = 1.5
    static let phaseGaps: [TimeInterval] = [2, 2, 2, 5]

    static func searchUntil(now: TimeInterval, deadline: TimeInterval) -> TimeInterval {
        min(now + 3, deadline - connectTimeout)
    }

    static func retryTarget(primary: String, current: String, alternate: String?) -> String {
        current == primary ? (alternate ?? primary) : primary
    }

    static func gap(afterFailure failureIndex: Int) -> TimeInterval {
        phaseGaps[min(max(0, failureIndex), phaseGaps.count - 1)]
    }

    // Keep initial attempts quick, then allow a slow hotspot more time for each handshake.
    static func connectTimeout(remaining: TimeInterval, attempt: Int = 1) -> TimeInterval {
        max(0.001, min(attempt >= 4 ? 4 : connectTimeout, remaining))
    }

    static func shouldRecheckAddress(failures: Int, remaining: TimeInterval) -> Bool {
        failures >= 2 && (failures - 2) % 3 == 0 && remaining >= 3
    }

    static func isTransientErrno(_ code: Int32) -> Bool {
        switch code {
        case ECONNREFUSED, ETIMEDOUT, EHOSTUNREACH, ENETUNREACH, ENETDOWN,
             EADDRNOTAVAIL, EAGAIN, EINTR, ECONNRESET:
            return true
        default:
            return false
        }
    }

    static func status(attempt: Int, elapsed: TimeInterval, remaining: TimeInterval,
                       retrying: Bool, gap: TimeInterval, address: String?) -> String {
        let elapsedSec = max(0, Int(elapsed.rounded(.down)))
        let remainingSec = max(0, Int(remaining.rounded(.up)))
        let shown = address?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let addressPart = shown.isEmpty ? "" : " \(shown)"
        let retryNote = retrying
            ? NiuCL("连接暂未就绪，{1} 秒后重试", [String(describing: (max(1, Int(gap.rounded(.up)))))])
            : NiuCL("正在尝试连接")
        return NiuCL("已获取仪表地址{1}，正在等待仪表投屏服务（TCP 11119）… 第 {2} 次尝试 · 已用 {3} 秒 / 剩余 {4} 秒 · {5}", [String(describing: (addressPart)), String(describing: (attempt)), String(describing: (elapsedSec)), String(describing: (remainingSec)), String(describing: (retryNote))])
    }

    static func diagnostic(attempt: Int, elapsed: TimeInterval, remaining: TimeInterval,
                           retrying: Bool, gap: TimeInterval) -> String {
        let elapsedSec = max(0, Int(elapsed.rounded(.down)))
        let remainingSec = max(0, Int(remaining.rounded(.up)))
        let retryNote = retrying
            ? NiuCL("连接暂未就绪，{1} 秒后重试", [String(describing: (max(1, Int(gap.rounded(.up)))))])
            : NiuCL("正在尝试连接")
        return NiuCL("小牛手机热点：已获取有效仪表地址（已脱敏） · 等待仪表投屏服务 TCP 11119 · 第 {1} 次尝试 · 已用 {2} 秒 / 剩余 {3} 秒 · {4} · 若持续超时，请确认仪表投屏服务已开启后手动重试 · 未报告出画", [String(describing: (attempt)), String(describing: (elapsedSec)), String(describing: (remainingSec)), String(describing: (retryNote))])
    }

    static let timeoutMessage = NiuCL("等待仪表投屏服务超时（90 秒）。自动重试后仍未连上 TCP 11119，请确认仪表已加入本机热点或与手机连接同一个允许设备互访的外部热点，并开启仪表投屏，再点启动重试。")

    static func nonTransientMessage(_ error: Error) -> String {
        NiuCL("手机热点启动配置失败，已停止自动重试：{1}。未放宽凭据或会话检查，未报告已出画。", [String(describing: (error.localizedDescription))])
    }
}

/// Phone-hotspot-only low-bitrate adaptation. Pure policy used by the main NiuOutput
/// and the independent ReplayKit sender. Caps at 1 Mbps / 15 FPS, lowers before encoding
/// toward ~5 FPS on slow writes/backpressure, and slowly recovers after stability.
struct NiuPhoneHotspotAdaptivePolicy: Equatable, Sendable {
    static let maxFps = 15
    static let minFps = 5
    static let maxBitrate = 1_000_000
    static let slowWriteMs = 120.0
    static let backpressureBytes = 32 * 1024
    static let adjustInterval: TimeInterval = 0.5
    static let recoveryStable: TimeInterval = 4

    let enabled: Bool
    let userFps: Int
    let userBitrate: Int
    let maxFpsAllowed: Int
    let floorFps: Int
    let bitrate: Int
    private(set) var targetFps: Int
    private var emaWriteMs = -1.0
    private var pressure = 0
    private var lastAdjustAt = -1.0
    private var stableSince = -1.0

    init(enabled: Bool, userFps: Int, userBitrate: Int) {
        self.enabled = enabled
        self.userFps = max(1, userFps)
        self.userBitrate = max(1, userBitrate)
        maxFpsAllowed = enabled ? min(max(1, userFps), Self.maxFps) : max(1, userFps)
        floorFps = min(maxFpsAllowed, Self.minFps)
        bitrate = enabled ? min(max(1, userBitrate), Self.maxBitrate) : max(1, userBitrate)
        targetFps = maxFpsAllowed
    }

    func effectiveFps(base: Int) -> Int {
        enabled ? min(max(1, base), targetFps) : max(1, base)
    }

    mutating func recordWrite(writeMillis: Double, pendingBytes: Int, now: TimeInterval) {
        guard enabled else { return }
        let sample = writeMillis.isFinite ? max(0, writeMillis) : Self.slowWriteMs
        emaWriteMs = emaWriteMs < 0 ? sample : emaWriteMs * 0.75 + sample * 0.25
        if lastAdjustAt < 0 { lastAdjustAt = now }
        guard now - lastAdjustAt >= Self.adjustInterval else { return }
        lastAdjustAt = now
        let pressured = emaWriteMs > Self.slowWriteMs || pendingBytes >= Self.backpressureBytes
        if pressured {
            pressure = min(4, pressure + 2)
            stableSince = -1
            if targetFps > floorFps { targetFps -= 1 }
            return
        }
        pressure = max(0, pressure - 1)
        if pressure == 0 && targetFps < maxFpsAllowed {
            if stableSince < 0 {
                stableSince = now
            } else if now - stableSince >= Self.recoveryStable {
                targetFps += 1
                stableSince = now
            }
        } else if targetFps >= maxFpsAllowed {
            stableSince = -1
        }
    }
}

/// Send-thread controller. Only complete video writes count, never startup or heartbeats.
struct NiuWriteFeedback {
    let maxFps: Int
    let maxRate: Int
    private(set) var level = 0
    private var slow = 0
    private var stableSince: TimeInterval?
    private var changedAt = -Double.infinity

    init(maxFps: Int, maxRate: Int) {
        self.maxFps = max(1, maxFps)
        self.maxRate = max(1, maxRate)
    }
    var fps: Int { min(maxFps, max(5, maxFps * (4 - level) / 4)) }
    var rate: Int { min(maxRate, max(200_000, maxRate * (4 - level) / 4)) }

    mutating func record(ms: Double, now: TimeInterval) -> Bool {
        if ms > max(40, 1500 / Double(fps)) {
            stableSince = nil
            slow += 1
            guard slow >= 2, level < 3, now - changedAt >= 0.5 else { return false }
            level += 1
        } else {
            slow = 0
            if stableSince == nil { stableSince = now }
            guard level > 0, now - (stableSince ?? now) >= 4 else { return false }
            level -= 1
            stableSince = now
        }
        slow = 0
        changedAt = now
        return true
    }
}

/// Mirrors Android NiuSceneBudget. Source sampling and updates run on the encoder queue.
struct NiuSceneBudget {
    private var previous = -Double.infinity
    private var busy = 0.0
    private var moving = 0.0
    private(set) var frameLimit = Int.max
    private(set) var rateLimit = Int.max

    mutating func sample(ratio: Double, at now: Double, width: Int, height: Int, fps: Int) {
        let restart = now - previous > 0.75
        previous = now
        if restart || ratio > 0.08 { busy = now }
        if restart || ratio > 0.005 { moving = now }
        frameLimit = now - busy < 1.5 ? .max : (now - moving < 2 ? 30 : 12)
        rateLimit = frameLimit == .max ? .max : max(1_000_000, width * height * min(fps, frameLimit) * 26 / 100)
    }
}

/// One controller per encoder session. Never persist the temporary rate to the preset.
final class NiuPeakController {
    private(set) var rate: Int
    private(set) var cap: Int
    private let trigger: Int
    private let target: Int
    private let retries: Int
    private var lastPeak = -Double.infinity
    private var lastRaise = -Double.infinity
    private var lastLog = -Double.infinity
    private var events = 0
    private var retriesTotal = 0
    private var misses = 0

    init(cap: Int, trigger: Int, target: Int, retries: Int) {
        self.networkCap = cap
        self.cap = cap
        self.rate = cap
        self.trigger = min(256, max(32, trigger)) * 1024
        self.target = min(self.trigger, min(256, max(24, target)) * 1024)
        self.retries = min(2, max(1, retries))
    }

    private var sceneCap = Int.max
    private var networkCap: Int
    func setCeiling(_ value: Int) {
        networkCap = value
        cap = min(value, sceneCap)
    }

    // A scene transition may undo its own cap, never a lower congestion or peak budget.
    func setSceneLimit(_ value: Int, apply: (Int) -> Bool) -> Bool {
        guard sceneCap != value else { return true }
        let old = cap
        let limit = networkCap
        sceneCap = value
        cap = min(limit, value)
        if rate > cap || (rate == old && old < limit && cap > old) {
            guard apply(cap) else {
                sceneCap = .max
                cap = limit
                return false
            }
            rate = cap
        }
        return true
    }

    func restore(at now: Double, apply: (Int) -> Bool, log: (String) -> Void) {
        if rate > cap {
            if apply(cap) { rate = cap }
            return
        }
        guard rate < cap, now - lastPeak >= 6, now - lastRaise >= 2 else { return }
        lastRaise = now
        let candidate = min(cap, rate + max(250_000, (cap - rate + 1) / 2))
        if apply(candidate) {
            rate = candidate
            log("小牛大帧保护 · 码率恢复至 \(rate / 1000) kbps")
        } else {
            log("小牛大帧保护 · 编码器拒绝恢复码率，稍后重试")
        }
    }

    func protect<Frame>(_ original: Frame, at now: Double, bytes: (Frame) -> Int,
                        log: (String) -> Void, encodeIDR: (Int) throws -> Frame) rethrows -> Frame {
        let before = bytes(original)
        guard before > trigger, now - lastPeak >= 0.5 else { return original }
        lastPeak = now
        events += 1
        let start = ProcessInfo.processInfo.systemUptime
        var frame = original
        var attempts = 0
        var failed = false
        defer {
            if failed || bytes(frame) > target { misses += 1 }
            if now - lastLog >= 1.5 || failed {
                lastLog = now
                let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                let result = failed ? NiuCL("重编失败") : "\(bytes(frame)) B"
                log("小牛大帧保护 #\(events) · \(before) → \(result) · 重编 \(attempts) 次 · \(ms) ms · \(rate / 1000) kbps · 累计重编 \(retriesTotal)，未达标 \(misses)")
            }
        }
        while attempts < retries && bytes(frame) > target {
            // Compute the first retry from the independent network budget.
            // If already below half of that budget, use the measured overshoot alone.
            let base = rate == sceneCap ? min(networkCap, 2 * rate) : rate
            let next = max(200_000, base * target / (2 * bytes(frame)))
            guard next <= rate - 25_000 else { break }
            attempts += 1
            retriesTotal += 1
            failed = true
            frame = try encodeIDR(next)
            rate = next
            failed = false
        }
        return frame
    }
}

struct NiuBroadcastWifiConfiguration: Codable, Equatable, Sendable {
    var targetAddress: String
    var localAddress: String
    var linkModeRaw: Int
    var width: Int
    var height: Int
    var bitrate: Int
    var frameRate: Int
    var useTimestampCountdown: Bool
    var strictStart: Bool
    var fragmentDelayMilliseconds: Int
    /// 0 = 标准倒计数，1 = 时间戳＋字节偏移，2 = 时间戳＋倒计数；缺省按 useTimestampCountdown 兼容旧存档。
    var fragmentFormat: Int? = nil
    /// 仅标准倒计数使用；false 时写 00 00 兼容校验。
    var useChecksum: Bool? = nil
    /// 仅小牛 FX Pro 2025 实验开启时传入 true：避免重复前置已有的 SPS/PPS；
    /// 缺省 false 保持屏幕共享扩展原有编码/前置行为不变。
    var mergeKeyframeParameterSets: Bool? = nil
    /// 仅手机热点可选低码率自适应；缺省 false 保持旧存档行为不变。
    var lowBitrateAdaptive: Bool? = nil
    /// 仅手机热点运行期的严格确认/空闲心跳/有界 TCP 策略；缺省 false 保持旧存档行为。
    var phoneHotspotRuntime: Bool? = nil
    var dashboardAP: Bool? = nil
    /// 两种 Wi-Fi 输出均按当前会话配置运行。旧扩展配置不主动开启心跳。
    var heartbeatEnabled: Bool? = nil
    var heartbeatTimeoutSeconds: Int? = nil
    var heartbeatIntervalSeconds: Int? = nil
    var idleHeartbeat: Bool? = nil
    var responseLogging: Bool? = nil
    var phoneStartup: NiuPhoneStartup? = nil
    var frameGuardEnabled: Bool? = nil
    var frameTrigger: Int? = nil
    var frameTarget: Int? = nil
    var frameRetries: Int? = nil

    func heartbeatDue(phone: Bool, elapsedSinceWrite: TimeInterval, elapsedSinceBeat: TimeInterval) -> Bool {
        guard heartbeatEnabled == true else { return false }
        if phone || idleHeartbeat == true { return elapsedSinceWrite > 3 }
        return elapsedSinceBeat >= TimeInterval(max(1, heartbeatIntervalSeconds ?? 3))
    }
}

struct NiuBroadcastStatus: Codable, Equatable, Sendable {
    var state: String
    var message: String
    var updatedAt: TimeInterval
    var frames: Int

    var isFailure: Bool { state == "error" || state == "stopped" || state == "paused" }
}

enum NiuBroadcastSharedStore {
    static let sessionKey = "niu.broadcast.session.v1"
    static let secretKey = "niu.broadcast.secret.v1"
    static let configKey = "niu.broadcast.wifiConfig.v1"
    static let portKey = "niu.broadcast.loopbackPort.v1"
    static let statusKey = "niu.broadcast.status.v1"
    static let preferredExtensionKey = "niu.broadcast.extensionID.v1"

    static func sharedDefaults(groupID: String = NiuIndependentSettings.appGroupIdentifier()) -> UserDefaults? {
        // suiteName 本身不验证授权，必须确认 App Group 容器真实可用。
        guard !groupID.isEmpty, FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) != nil else { return nil }
        return UserDefaults(suiteName: groupID)
    }

    static func ensureSharedDefaults() -> UserDefaults? {
        guard let defaults = sharedDefaults() else { return nil }
        if defaults.data(forKey: secretKey)?.count ?? 0 < 32 {
            let key = SymmetricKey(size: .bits256)
            let bytes = key.withUnsafeBytes { Data($0) }
            defaults.set(bytes, forKey: secretKey)
        }
        if defaults.string(forKey: sessionKey).flatMap(UUID.init(uuidString:)) == nil {
            let session = UUID()
            defaults.set(session.uuidString, forKey: sessionKey)
        }
        return defaults
    }

    static let stopRequestKey = "niu.broadcast.stopRequest.v1"

    static func rotateSession(defaults: UserDefaults) -> UUID {
        let session = UUID()
        // 每次直播会话都轮换 256 位密钥，旧扩展/旧会话不能解封或续用新会话。
        let key = SymmetricKey(size: .bits256)
        let bytes = key.withUnsafeBytes { Data($0) }
        defaults.set(bytes, forKey: secretKey)
        defaults.set(session.uuidString, forKey: sessionKey)
        defaults.removeObject(forKey: portKey)
        defaults.removeObject(forKey: statusKey)
        defaults.removeObject(forKey: stopRequestKey)
        defaults.removeObject(forKey: configKey)
        return session
    }

    /// 主 App 显式停止独立整屏时通知仍在运行的直播扩展自行结束，不保留旧共享配置。
    static func requestStop(defaults: UserDefaults) {
        if let raw = defaults.string(forKey: sessionKey), let session = UUID(uuidString: raw) {
            defaults.set(session.uuidString, forKey: stopRequestKey)
        }
        defaults.removeObject(forKey: portKey)
        defaults.removeObject(forKey: configKey)
    }

    static func isStopRequested(sessionID: UUID, defaults: UserDefaults) -> Bool {
        guard let raw = defaults.string(forKey: stopRequestKey), let requested = UUID(uuidString: raw) else {
            return false
        }
        return requested == sessionID
    }

    static func currentSession(defaults: UserDefaults) -> (session: UUID, secret: Data)? {
        guard let raw = defaults.string(forKey: sessionKey), let session = UUID(uuidString: raw),
              let secret = defaults.data(forKey: secretKey), secret.count >= 16 else { return nil }
        return (session, secret)
    }

    static func save(configuration: NiuBroadcastWifiConfiguration, defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(configuration) {
            defaults.set(data, forKey: configKey)
        }
    }

    static func loadConfiguration(defaults: UserDefaults) -> NiuBroadcastWifiConfiguration? {
        guard let data = defaults.data(forKey: configKey) else { return nil }
        return try? JSONDecoder().decode(NiuBroadcastWifiConfiguration.self, from: data)
    }

    static func save(status: NiuBroadcastStatus, defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(status) {
            defaults.set(data, forKey: statusKey)
        }
    }

    static func loadStatus(defaults: UserDefaults) -> NiuBroadcastStatus? {
        guard let data = defaults.data(forKey: statusKey) else { return nil }
        return try? JSONDecoder().decode(NiuBroadcastStatus.self, from: data)
    }

    static func save(port: UInt16, defaults: UserDefaults) {
        defaults.set(Int(port), forKey: portKey)
    }

    static func loadPort(defaults: UserDefaults) -> UInt16? {
        let value = defaults.integer(forKey: portKey)
        guard (1...65535).contains(value) else { return nil }
        return UInt16(value)
    }
}

/// 只监听 127.0.0.1 的临时端口；任何回环客户端只会收到带 App Group 密钥 HMAC 签名的帧。
/// 不写磁盘、不监听对外接口；停止/结束直播时关闭并清除端口。
final class NiuScreenLoopbackServer: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "CarWithin.niu.screen.loopback", qos: .utility)
    private let secret: Data
    private let sessionID: UUID
    private var listenFD: Int32 = -1
    private var port: UInt16 = 0
    private var running = false
    private var sequence: UInt32 = 0
    private var latestJpeg: Data?
    private var latestWidth = 0
    private var latestHeight = 0
    private var latestTimestampMilliseconds: UInt64 = 0

    init(secret: Data, sessionID: UUID) {
        self.secret = secret
        self.sessionID = sessionID
    }

    deinit { stop() }

    func start() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NiuScreenIPCError.unavailable }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 4) == 0 else {
            Darwin.close(fd)
            throw NiuScreenIPCError.unavailable
        }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard nameResult == 0 else {
            Darwin.close(fd)
            throw NiuScreenIPCError.unavailable
        }
        let boundPort = UInt16(bigEndian: bound.sin_port)
        lock.lock()
        listenFD = fd
        port = boundPort
        running = true
        lock.unlock()
        queue.async { [weak self] in self?.acceptLoop() }
        return boundPort
    }

    func update(jpegData: Data, width: Int, height: Int, timestampMilliseconds: UInt64) {
        lock.lock()
        latestJpeg = jpegData
        latestWidth = width
        latestHeight = height
        latestTimestampMilliseconds = timestampMilliseconds
        lock.unlock()
    }

    func clearFrame() {
        lock.lock()
        latestJpeg = nil
        lock.unlock()
    }

    func stop() {
        lock.lock()
        running = false
        let fd = listenFD
        listenFD = -1
        port = 0
        latestJpeg = nil
        lock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    private func acceptLoop() {
        while true {
            lock.lock()
            let alive = running
            let fd = listenFD
            lock.unlock()
            guard alive, fd >= 0 else { break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let polled = poll(&descriptor, 1, 200)
            guard polled > 0, (descriptor.revents & Int16(POLLIN)) != 0 else { continue }
            var client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else { continue }
            sendLatest(to: &client)
            Darwin.close(client)
            client = -1
        }
    }

    private func sendLatest(to client: inout Int32) {
        var timeout = timeval(tv_sec: 0, tv_usec: 400_000)
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        lock.lock()
        guard running, let jpeg = latestJpeg else {
            lock.unlock()
            return
        }
        sequence &+= 1
        let header = NiuScreenFrameHeader(
            sessionID: sessionID, sequence: sequence,
            timestampMilliseconds: latestTimestampMilliseconds,
            width: UInt32(max(0, latestWidth)), height: UInt32(max(0, latestHeight))
        )
        lock.unlock()
        guard let packet = try? NiuScreenIPC.encode(jpegData: jpeg, header: header, secret: secret) else { return }
        packet.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < packet.count {
                let result = Darwin.send(client, base.advanced(by: sent), packet.count - sent, 0)
                if result <= 0 { break }
                sent += result
            }
        }
    }
}

final class NiuScreenLoopbackClient: @unchecked Sendable {
    private let secret: Data
    private let sessionID: UUID

    init(secret: Data, sessionID: UUID) {
        self.secret = secret
        self.sessionID = sessionID
    }

    func fetch(port: UInt16, timeoutMilliseconds: Int32 = 400) -> NiuDecodedScreenFrame? {
        guard port > 0, secret.count >= 16 else { return nil }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var timeout = timeval(tv_sec: 0, tv_usec: timeoutMilliseconds * 1000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { return nil }
        // 先收外层长度前缀，再按密文长度精确读取，避免无界内存/阻塞；数据本身为 AES-GCM 密文。
        guard let prefix = Self.readExactly(fd: fd, count: NiuScreenIPC.prefixLength) else { return nil }
        let bytes = [UInt8](prefix)
        let sealedLength = (Int(bytes[0]) << 24) | (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
        guard sealedLength > 0, sealedLength <= NiuScreenIPC.maximumSealedBytes,
              let body = Self.readExactly(fd: fd, count: sealedLength) else { return nil }
        var packet = prefix
        packet.append(body)
        return try? NiuScreenIPC.decode(packet, secret: secret, expectedSession: sessionID)
    }

    private static func readExactly(fd: Int32, count: Int) -> Data? {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        var received = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while received < count {
                let result = Darwin.recv(fd, base.advanced(by: received), count - received, 0)
                if result <= 0 { return false }
                received += result
            }
            return true
        }
        return ok ? data : nil
    }
}

// MARK: - 骑行仪表纯逻辑（几何 / 外观 / 格式化 / 天气策略，无 UI 依赖）

/// 仪表逻辑画布：与 `NiuAspectGeometry` 使用同一套补偿规则；补偿仅由主机输出层
/// 应用到最终固定分辨率，仪表只按逻辑宽高排版，保证补偿只发生一次。
enum NiuDashGeometry {
    static func logicalSize(outputWidth: Int, outputHeight: Int,
                            compensationEnabled: Bool, horizontalPercent: Int, verticalPercent: Int) -> (width: Int, height: Int) {
        let width = max(0, outputWidth)
        let height = max(0, outputHeight)
        guard width > 0, height > 0 else { return (width, height) }
        guard compensationEnabled, horizontalPercent != verticalPercent, horizontalPercent > 0 else {
            return (width, height)
        }
        let logicalWidth = Double(width) * Double(verticalPercent) / Double(horizontalPercent)
        guard logicalWidth.isFinite, logicalWidth > 0 else { return (width, height) }
        let half = max(1, Int((logicalWidth / 2).rounded()))
        return (half * 2, height)
    }
}

enum NiuDashLayoutMode: Equatable, Sendable {
    case wide
    case standard
    case small
    case square
}

struct NiuDashLayout: Equatable, Sendable {
    let width: CGFloat
    let height: CGFloat
    let ratio: CGFloat
    let mode: NiuDashLayoutMode
    /// 与 approved.html 一致的虚拟坐标：宽屏 H=260，标准 H=420，小屏 W=345。
    let virtualWidth: CGFloat
    let virtualHeight: CGFloat
    let scale: CGFloat

    var isWide: Bool { mode == .wide }
    var isStandard: Bool { mode == .standard }
    var isSmall: Bool { mode == .small || mode == .square }
    var isSquare: Bool { mode == .square }

    static func make(width: Int, height: Int) -> NiuDashLayout? {
        guard width > 0, height > 0 else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        let ratio = w / h
        guard ratio.isFinite, ratio > 0 else { return nil }
        if ratio >= 2.25 {
            let scale = h / 260
            return NiuDashLayout(width: w, height: h, ratio: ratio, mode: .wide,
                                 virtualWidth: w / scale, virtualHeight: 260, scale: scale)
        }
        if ratio < 1.2 {
            let scale = w / 345
            return NiuDashLayout(width: w, height: h, ratio: ratio, mode: .square,
                                 virtualWidth: 345, virtualHeight: h / scale, scale: scale)
        }
        if ratio < 1.5 {
            let scale = w / 345
            return NiuDashLayout(width: w, height: h, ratio: ratio, mode: .small,
                                 virtualWidth: 345, virtualHeight: h / scale, scale: scale)
        }
        let scale = h / 420
        return NiuDashLayout(width: w, height: h, ratio: ratio, mode: .standard,
                             virtualWidth: w / scale, virtualHeight: 420, scale: scale)
    }
}

enum NiuDashAppearance {
    static func isNight(mode: Int, systemDark: Bool) -> Bool {
        switch mode {
        case 1: return false
        case 2: return true
        default: return systemDark
        }
    }

    // Fork: scene 3 是玛奇玛（v19 已存档选择），上游三张本地照片顺延为 4...6。
    static let customScenes = 4...6

    static func clampedScene(_ scene: Int) -> Int {
        customScenes.contains(scene) ? scene : max(0, min(3, scene))
    }

    static func availableScene(_ scene: Int, hasPhoto: (Int) -> Bool) -> Int {
        if customScenes.contains(scene) && !hasPhoto(scene) { return 0 }
        return clampedScene(scene)
    }

    static func cloudSource(_ saved: Bool?) -> Bool { saved ?? true }

    static let paletteNight: [[String]] = [
        ["#01040b", "#081b37", "#337fab", "#4d8dbb", "#102a48", "#071528", "#030912", "#54d0ef", "#237caf"],
        ["#0f0817", "#38203a", "#bf6146", "#c9836c", "#522539", "#2e172b", "#130a19", "#ffbb72", "#dd6140"],
        ["#000000", "#000000", "#000000", "#000000", "#000000", "#000000", "#000000", "#58c8e3", "#2476b3"],
        ["#0a0205", "#1a050a", "#3d0a12", "#ff8a7a", "#2a060d", "#180409", "#050102", "#ff3b47", "#ff7a3c"]
    ]

    static let paletteDay: [[String]] = [
        ["#eff9ff", "#96cdf4", "#c9f2ff", "#ffffff", "#6396bd", "#90b9d3", "#d4e9f6", "#0459ae", "#009fd5"],
        ["#fff7ed", "#ffcdab", "#ffe1a8", "#fff6e5", "#ba785e", "#e3a882", "#ffdfc1", "#a53c14", "#ee761b"],
        ["#000000", "#000000", "#000000", "#000000", "#000000", "#000000", "#000000", "#65e6ff", "#3283ff"],
        ["#0a0205", "#1a050a", "#3d0a12", "#ff8a7a", "#2a060d", "#180409", "#050102", "#ff3b47", "#ff7a3c"]
    ]

    static func palette(night: Bool, scene: Int) -> [String] {
        let scene = customScenes.contains(scene) ? 0 : clampedScene(scene)
        return night ? paletteNight[scene] : paletteDay[scene]
    }
}

/// Shared custom-photo overlay rules: 0–100% in 1% steps, separate day/night values, 20% default.
enum NiuDashPhotoOverlay {
    static let defaultPercent = 20
    static let minimumPercent = 0
    static let maximumPercent = 100

    static func clamped(_ percent: Int) -> Int {
        max(minimumPercent, min(maximumPercent, percent))
    }

    static func percent(day: Int, night: Int, isNight: Bool) -> Int {
        clamped(isNight ? night : day)
    }

    static func alphaByte(for percent: Int) -> Int {
        (clamped(percent) * 255 + 50) / 100
    }

    static func alpha(for percent: Int) -> CGFloat {
        CGFloat(alphaByte(for: percent)) / 255
    }
}

/// Persists daylight and night full-image overlay percentages separately across all custom photos.
enum NiuDashPhotoOverlayPreferences {
    static let dayKey = "niu.dash.photoOverlayDayPercent.v1"
    static let nightKey = "niu.dash.photoOverlayNightPercent.v1"

    static func load(defaults: UserDefaults = .standard) -> (day: Int, night: Int) {
        let day = defaults.object(forKey: dayKey) as? Int ?? NiuDashPhotoOverlay.defaultPercent
        let night = defaults.object(forKey: nightKey) as? Int ?? NiuDashPhotoOverlay.defaultPercent
        return (NiuDashPhotoOverlay.clamped(day), NiuDashPhotoOverlay.clamped(night))
    }

    static func save(day: Int, night: Int, defaults: UserDefaults = .standard) {
        defaults.set(NiuDashPhotoOverlay.clamped(day), forKey: dayKey)
        defaults.set(NiuDashPhotoOverlay.clamped(night), forKey: nightKey)
    }
}

enum NiuDashFormatting {
    static let missing = "—"
    static let maximumGaugeSpeedKmh = 120.0
    static let maximumFreshFixAge: TimeInterval = 5
    /// 手机端控制项沿用「内阻差」；投屏读数使用更准确的「电阻差」。
    static let metricLabels = [NiuCL("电量"), NiuCL("预计续航"), NiuCL("平均能耗"), NiuCL("电流"), NiuCL("内阻差"), NiuCL("压差")]
    static let projectedMetricLabels = [NiuCL("电量"), NiuCL("预计续航"), NiuCL("平均能耗"), NiuCL("电流"), NiuCL("电阻差"), NiuCL("压差")]
    static let metricUnits = ["%", "km", "Wh/km", "A", "mΩ", "mV"]

    static func isFreshFixAge(_ age: TimeInterval?) -> Bool {
        guard let age, age.isFinite else { return false }
        return age >= 0 && age <= maximumFreshFixAge
    }

    static func hasValidFix(_ snapshot: NiuRideSnapshot) -> Bool {
        guard snapshot.hasFix, !snapshot.signalLost else { return false }
        return isFreshFixAge(snapshot.lastFixAge)
    }

    static func speedValue(_ snapshot: NiuRideSnapshot) -> Double? {
        guard hasValidFix(snapshot), let speed = snapshot.speedKmh,
              speed.isFinite, speed >= 0 else { return nil }
        return speed
    }

    /// 骑行仪表盘速度读数：缺失、无效、过期或信号丢失时显示 "0"；
    /// 速度有效性与表针仍由 `speedValue` / `hasValidFix` / `gaugeProgress` 独立判断。
    static func speedText(_ snapshot: NiuRideSnapshot) -> String {
        guard let speed = speedValue(snapshot) else { return "0" }
        return String(format: "%.0f", speed)
    }

    static func gaugeProgress(_ snapshot: NiuRideSnapshot) -> Double? {
        guard let speed = speedValue(snapshot) else { return nil }
        return max(0, min(1, speed / maximumGaugeSpeedKmh))
    }

    static func tripKm(_ distanceMeters: Double) -> String {
        guard distanceMeters.isFinite, distanceMeters >= 0 else { return "0.0" }
        return String(format: "%.1f", distanceMeters / 1000)
    }

    static func elapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.isFinite ? seconds.rounded(.down) : 0))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, secs)
    }

    static func decimal(_ value: Double?, digits: Int) -> String {
        guard let value, value.isFinite else { return missing }
        let rounded = String(format: "%.\(max(0, digits))f", value)
        if rounded == "-0" || rounded == "-0.0" || rounded == "-0.00" { return "0" }
        return rounded
    }

    /// 胎压统一显示一位小数（bar），胎温显示整数摄氏度；缺失使用占位符。
    static func pressureBar(_ value: Double?) -> String { decimal(value, digits: 1) }
    static func wheelTemperatureC(_ value: Double?) -> String {
        guard let value, value.isFinite else { return missing }
        return decimal(value.rounded(), digits: 0)
    }

    static func deltaMV(_ value: Double?) -> String {
        guard let value, value.isFinite else { return missing }
        let digits = abs(value - value.rounded()) < 0.05 ? 0 : 1
        return decimal(value, digits: digits)
    }

    static func chargingSegments(_ soc: Int?) -> Int? {
        guard let soc else { return nil }
        return max(0, min(20, Int((Double(max(0, min(100, soc))) / 5).rounded())))
    }

    static func temperatureText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.contains("°") || value.contains("℃") { return value }
        if value.uppercased().hasSuffix("C") { return String(value.dropLast()) + "°C" }
        return value + "°C"
    }

    static let dashWeekdays = [NiuCL("周日"), NiuCL("周一"), NiuCL("周二"), NiuCL("周三"), NiuCL("周四"), NiuCL("周五"), NiuCL("周六")]

    /// Local weekday + 24-hour two-digit clock, e.g. 周五 21:32.
    static func dashClockText(_ date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        let weekday = dashWeekdays[max(0, min(6, (components.weekday ?? 1) - 1))]
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        return weekday + " " + String(format: "%02d:%02d", hour, minute)
    }
}

/// Updates at most once per local minute; never constructs a DateFormatter per frame.
final class NiuDashClockCache {
    static let shared = NiuDashClockCache()
    private let lock = NSLock()
    private var minuteKey = Int.min
    private var cached = ""

    func text(at date: Date) -> String {
        let offset = TimeZone.current.secondsFromGMT(for: date)
        let key = Int(floor((date.timeIntervalSince1970 + Double(offset)) / 60))
        lock.lock()
        defer { lock.unlock() }
        if key != minuteKey {
            minuteKey = key
            cached = NiuDashFormatting.dashClockText(date)
        }
        return cached
    }
}

enum NiuDashSourceMask {
    /// Cloud battery source shows only SOC and selected range; other BMS-only fields are hidden.
    static let cloudEffectiveMask = 3

    /// Original stored mask is preserved for persistence/restoration. Cloud SOC ignores the BMS
    /// master switch so cloud values and explicit refresh still work when it was previously off.
    static func effective(storedMask: Int, cloudSoc: Bool) -> Int {
        let sanitized = max(0, min(63, storedMask))
        return cloudSoc ? cloudEffectiveMask : sanitized
    }

    static func cloudRequested(storedMask: Int, cloudSoc: Bool, cloudRange: Bool) -> Bool {
        let mask = effective(storedMask: storedMask, cloudSoc: cloudSoc)
        return (cloudSoc && (mask & 1) != 0) || (cloudRange && (mask & 2) != 0)
    }

    /// Tire pressure and temperature share one read-only cloud request, independent of BMS/cloud battery switches.
    static func wheelRequested(wheelPressure: Bool, wheelTemperature: Bool) -> Bool {
        wheelPressure || wheelTemperature
    }
}

/// 骑行仪表胎压/胎温选项的本地持久化，默认均关闭且互不影响。
enum NiuDashWheelPreferences {
    static let pressureKey = "niu.dash.wheelPressure.v1"
    static let temperatureKey = "niu.dash.wheelTemperature.v1"

    static func load(defaults: UserDefaults = .standard) -> (pressure: Bool, temperature: Bool) {
        let pressure = defaults.object(forKey: pressureKey) as? Bool ?? false
        let temperature = defaults.object(forKey: temperatureKey) as? Bool ?? false
        return (pressure, temperature)
    }

    static func save(pressure: Bool, temperature: Bool, defaults: UserDefaults = .standard) {
        defaults.set(pressure, forKey: pressureKey)
        defaults.set(temperature, forKey: temperatureKey)
    }
}

/// 非宽屏侧栏模式下为胎压/胎温保留的底部条带；关闭时返回 nil，不产生额外留白。
struct NiuDashWheelStripLayout: Equatable, Sendable {
    let rect: CGRect
    let footerInset: CGFloat
    let rowShift: CGFloat
    let sideShift: CGFloat
    let pressureVisible: Bool
    let temperatureVisible: Bool

    static func make(layout: NiuDashLayout, pressure: Bool, temperature: Bool, compact: Bool) -> NiuDashWheelStripLayout? {
        guard pressure || temperature else { return nil }
        let W = layout.virtualWidth
        let H = layout.virtualHeight
        let px: CGFloat = layout.isSmall ? 14 : (compact ? 18 : 30)
        let height: CGFloat
        let bottomGap: CGFloat
        let footerInset: CGFloat
        let rowShift: CGFloat
        let sideShift: CGFloat
        switch layout.mode {
        case .wide:
            height = 30
            bottomGap = 6
            footerInset = 32
            rowShift = 24
            sideShift = 0
        case .standard:
            height = 34
            bottomGap = 6
            footerInset = 42
            rowShift = 42
            sideShift = 0
        case .square:
            height = 30
            bottomGap = 5
            footerInset = 36
            rowShift = 36
            sideShift = 36
        case .small:
            height = 28
            bottomGap = 4
            footerInset = 30
            rowShift = 30
            sideShift = 0
        }
        let rect = CGRect(x: px, y: H - bottomGap - height, width: max(1, W - 2 * px), height: height)
        return NiuDashWheelStripLayout(rect: rect, footerInset: footerInset, rowShift: rowShift,
                                       sideShift: sideShift, pressureVisible: pressure,
                                       temperatureVisible: temperature)
    }
}

enum NiuDashWeatherSettings {
    /// New Open-Meteo dashboard opt-in key; the previous AMap weather opt-in is never reused.
    /// Defaults on only when this key is absent; an explicit stored false sticks.
    static let key = "niu.dash.openMeteoWeather.v1"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) == nil ? true : defaults.bool(forKey: key)
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: key)
    }
}

// MARK: - Open-Meteo 独立天气（纯 URL/解析/刷新策略，无 UI/网络依赖）

enum NiuWeatherFixSource: Equatable, Sendable {
    case gps
    case network
}

struct NiuWeatherFix: Equatable, Sendable {
    let latitude: Double
    let longitude: Double
    let timestamp: TimeInterval
    let source: NiuWeatherFixSource

    init(latitude: Double, longitude: Double, timestamp: TimeInterval,
         source: NiuWeatherFixSource = .gps) {
        self.latitude = latitude
        self.longitude = longitude
        self.timestamp = timestamp
        self.source = source
    }
}

enum NiuOpenMeteoWeatherError: Error, Equatable {
    case invalidResponse
    case missingCurrent
    case missingTemperature

    var message: String {
        switch self {
        case .invalidResponse: return NiuCL("Open-Meteo 天气数据格式无效")
        case .missingCurrent: return NiuCL("Open-Meteo 天气数据缺少当前天气")
        case .missingTemperature: return NiuCL("Open-Meteo 天气数据缺少气温")
        }
    }
}

struct NiuOpenMeteoWeather: Equatable, Sendable {
    static let endpoint = "https://api.open-meteo.com/v1/forecast"
    static let host = "api.open-meteo.com"
    static let refreshInterval: TimeInterval = 20 * 60
    static let movementThresholdMeters = 3_000.0
    static let gpsFreshAge: TimeInterval = 10 * 60
    static let networkFreshAge: TimeInterval = 30 * 60
    static let maximumFixAge: TimeInterval = 6 * 60 * 60
    static let failureBackoffBase: TimeInterval = 60
    static let failureBackoffMaximum: TimeInterval = 15 * 60
    static let maximumResponseBytes = 131_072

    let temperatureC: Int
    let weatherCode: Int
    let condition: String
    let dayMaxC: Int?
    let dayMinC: Int?

    var display: NiuWeatherDisplay {
        NiuWeatherDisplay(
            city: NiuCL("当前位置"),
            condition: condition,
            temperature: String(temperatureC),
            dayTemp: dayMaxC.map(String.init),
            nightTemp: dayMinC.map(String.init)
        )
    }

    /// WMO weather code mapping matching the BMS_app_WearOS Weather.kt table.
    static func phrase(for code: Int) -> String {
        switch code {
        case 0: return NiuCL("晴")
        case 1: return NiuCL("大部晴")
        case 2: return NiuCL("多云")
        case 3: return NiuCL("阴")
        case 45, 48: return NiuCL("雾")
        case 51, 53, 55, 56, 57: return NiuCL("毛毛雨")
        case 61, 80: return NiuCL("小雨")
        case 63, 81: return NiuCL("中雨")
        case 65, 82: return NiuCL("大雨")
        case 66, 67: return NiuCL("冻雨")
        case 71, 85: return NiuCL("小雪")
        case 73: return NiuCL("中雪")
        case 75, 86: return NiuCL("大雪")
        case 77: return NiuCL("雪粒")
        case 95: return NiuCL("雷暴")
        case 96, 99: return NiuCL("雷暴冰雹")
        default: return NiuCL("未知")
        }
    }

    static func url(latitude: Double, longitude: Double) -> URL? {
        guard latitude.isFinite, longitude.isFinite,
              abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
        let posix = Locale(identifier: "en_US_POSIX")
        let lat = String(format: "%.4f", locale: posix, latitude)
        let lon = String(format: "%.4f", locale: posix, longitude)
        let text = "\(endpoint)?latitude=\(lat)&longitude=\(lon)" +
            "&current=temperature_2m,weather_code" +
            "&daily=temperature_2m_max,temperature_2m_min" +
            "&timezone=auto&forecast_days=1"
        return URL(string: text)
    }

    private static func number(_ raw: Any?) -> Double? {
        guard let raw else { return nil }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            let value = number.doubleValue
            return value.isFinite ? value : nil
        }
        if let value = raw as? Double { return value.isFinite ? value : nil }
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
            return value
        }
        return nil
    }

    /// Bounded conversion to avoid trapping on NaN/infinite/out-of-range JSON numbers.
    private static func roundedInt(_ value: Double, minimum: Int, maximum: Int) -> Int? {
        guard minimum <= maximum, value.isFinite else { return nil }
        let rounded = value.rounded()
        guard rounded.isFinite, rounded >= Double(minimum), rounded <= Double(maximum),
              let converted = Int(exactly: rounded) else { return nil }
        return converted
    }

    static func parse(data: Data) throws -> NiuOpenMeteoWeather {
        guard !data.isEmpty, data.count <= maximumResponseBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NiuOpenMeteoWeatherError.invalidResponse
        }
        guard let current = object["current"] as? [String: Any] else {
            throw NiuOpenMeteoWeatherError.missingCurrent
        }
        guard let rawTemperature = current["temperature_2m"], !(rawTemperature is NSNull) else {
            throw NiuOpenMeteoWeatherError.missingTemperature
        }
        guard let temperature = number(rawTemperature),
              let temperatureC = roundedInt(temperature, minimum: -150, maximum: 150) else {
            throw NiuOpenMeteoWeatherError.invalidResponse
        }
        let code = number(current["weather_code"])
            .flatMap { roundedInt($0, minimum: -1_000, maximum: 1_000) } ?? -1
        let daily = object["daily"] as? [String: Any]
        func firstRounded(_ key: String) -> Int? {
            guard let list = daily?[key] as? [Any],
                  let value = number(list.first) else { return nil }
            return roundedInt(value, minimum: -150, maximum: 150)
        }
        return NiuOpenMeteoWeather(
            temperatureC: temperatureC,
            weatherCode: code,
            condition: phrase(for: code),
            dayMaxC: firstRounded("temperature_2m_max"),
            dayMinC: firstRounded("temperature_2m_min")
        )
    }

    /// Fresh GPS <=10 min is preferred; otherwise network <=30 min; otherwise the
    /// most recent GPS/network fix within 6 h. Weather only: navigation/speed keep 5s.
    static func chooseFix(gps: NiuWeatherFix?, network: NiuWeatherFix?, now: TimeInterval) -> NiuWeatherFix? {
        guard now.isFinite else { return nil }
        func valid(_ fix: NiuWeatherFix?) -> NiuWeatherFix? {
            guard let fix, fix.latitude.isFinite, fix.longitude.isFinite,
                  abs(fix.latitude) <= 90, abs(fix.longitude) <= 180,
                  fix.timestamp.isFinite else { return nil }
            return fix
        }
        func fresh(_ fix: NiuWeatherFix?, maxAge: TimeInterval) -> Bool {
            guard let fix = valid(fix) else { return false }
            let age = now - fix.timestamp
            return age.isFinite && age >= 0 && age <= maxAge
        }
        if fresh(gps, maxAge: gpsFreshAge) { return gps }
        if fresh(network, maxAge: networkFreshAge) { return network }
        let recent = [valid(gps), valid(network)].compactMap { $0 }.filter { fresh($0, maxAge: maximumFixAge) }
        return recent.max { $0.timestamp < $1.timestamp }
    }

    static func shouldRefresh(haveReport: Bool, fetchedAt: TimeInterval,
                              fetchedLatitude: Double, fetchedLongitude: Double,
                              fix: NiuWeatherFix, now: TimeInterval) -> Bool {
        guard haveReport else { return true }
        guard fetchedAt.isFinite, now.isFinite else { return true }
        if now - fetchedAt >= refreshInterval { return true }
        guard fix.latitude.isFinite, fix.longitude.isFinite,
              fetchedLatitude.isFinite, fetchedLongitude.isFinite else { return true }
        let moved = NiuNavigationGeometry.distanceMeters(
            from: NiuGeoPoint(latitude: fetchedLatitude, longitude: fetchedLongitude),
            to: NiuGeoPoint(latitude: fix.latitude, longitude: fix.longitude)
        )
        return moved.isFinite && moved >= movementThresholdMeters
    }

    static func failureBackoff(consecutiveFailures: Int) -> TimeInterval {
        guard consecutiveFailures > 0 else { return 0 }
        let exponent = min(consecutiveFailures - 1, 10)
        return min(failureBackoffMaximum, failureBackoffBase * pow(2, Double(exponent)))
    }
}

enum NiuScreenVideoMode: Int, Codable, CaseIterable {
    case original, smart, manual
}

struct NiuScreenVideoChoice: Codable, Equatable {
    var mode: NiuScreenVideoMode = .original
    // Upright portrait coordinates, measured from the top left. No screenshot is stored.
    var box = CGRect(x: 0, y: 0.04, width: 1, height: 0.26)
    private static let key = "niu.screen.video.selection.v1"

    static func load(_ defaults: UserDefaults?) -> Self {
        guard let data = defaults?.data(forKey: key),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.box.size.width >= 0.24, value.box.size.height >= 0.11,
              CGRect(x: 0, y: 0, width: 1, height: 1).contains(value.box) else { return Self() }
        return value
    }

    func save(_ defaults: UserDefaults?) {
        if let data = try? JSONEncoder().encode(self) { defaults?.set(data, forKey: Self.key) }
    }

    func crop(in extent: CGRect, detected: CGRect?) -> CGRect {
        guard extent.height > extent.width, mode != .original,
              let area = (mode == .manual ? box : detected) else { return extent }
        let rect = CGRect(x: extent.minX + area.minX * extent.width,
                          y: extent.maxY - area.maxY * extent.height,
                          width: area.width * extent.width, height: area.height * extent.height)
            .integral.intersection(extent)
        return rect.isEmpty ? extent : rect
    }
}

/// Strong, coherent horizontal borders around a textured, wide player. Coordinates are
/// top down at 64 samples across, matching the Android portrait detector.
struct NiuScreenPlayerDetector {
    private var candidate: Range<Int>?
    private var confirmed: Range<Int>?
    private var misses = 0

    mutating func sample(_ pixels: [Int], rows: Int) -> Range<Int>? {
        let found = detect(pixels, rows: rows)
        if let found, let prior = candidate, near(prior, found) {
            if confirmed.map({ near($0, found) }) != true { confirmed = found }

            misses = 0
        } else {
            misses += 1
            if misses >= 3 { confirmed = nil }
        }
        candidate = found
        return confirmed
    }

    private func near(_ a: Range<Int>, _ b: Range<Int>) -> Bool {
        abs(a.lowerBound - b.lowerBound) <= 2 && abs(a.upperBound - b.upperBound) <= 2
    }

    private func detect(_ p: [Int], rows: Int) -> Range<Int>? {
        guard (65...72).contains(rows), p.count >= rows * 64 else { return nil }
        var edges = [Int](repeating: 0, count: rows)
        for y in 1..<rows {
            var count = 0, rising = 0, strength = 0
            for x in 2...61 {
                let i = y * 64 + x
                let d = p[i] - p[i - 64]
                if abs(d) >= 18 {
                    count += 1
                    if d > 0 { rising += 1 }
                }
                strength += min(abs(d), 80)
            }
            if count >= 34 && max(rising, count - rising) * 10 >= count * 7 {
                edges[y] = count + strength / 60
            }
        }
        var best = 0
        var region: Range<Int>?
        for top in 0...22 where top == 0 || edges[top] > 0 {
            for h in 26...48 {
                let bottom = top + h
                guard bottom < rows, edges[bottom] > 0 else { continue }
                if top == 0 && (!(34...38).contains(h) || edges[bottom] < 90) { continue }
                let score = edges[top] + edges[bottom] - 3 * abs(h - 36) - top / 2
                if score <= best { continue }
                var detail = 0
                for y in (top + 2)..<(bottom - 2) {
                    for x in 3...60 {
                        let i = y * 64 + x
                        if abs(p[i] - p[i - 1]) >= 8 { detail += 1 }
                    }
                }
                if detail >= h * 3 {
                    best = score
                    region = top..<bottom
                }
            }
        }
        return region
    }
}
