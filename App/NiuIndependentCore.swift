import CoreFoundation
import CoreGraphics
import CoreVideo
import CryptoKit
import Darwin
import Foundation

/// Static AMap pixels only. Invert neutral tones, keeping near-white streets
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
        case .liveMap: return "地图"
        case .rideDashboard: return "仪表"
        }
    }

    var startButtonTitle: String {
        switch self {
        case .carPlay: return "启动本机 CarPlay"
        case .liveMap: return "启动地图"
        case .rideDashboard: return "启动仪表"
        }
    }

    var detail: String {
        switch self {
        case .carPlay:
            return "沿用现有 CarPlay 画面与连接流程。"
        case .liveMap:
            return "使用真实定位与可选骑行路线，支持备选路线、简单步骤、可选语音和偏航自动重算（可关闭）；不提供车道级指引，可选 Apple 或高德 Web 服务路线。"
        case .rideDashboard:
            return "真实 GPS 骑行仪表：速度、时长、里程与定位状态，可选 BMS 或云端电量/续航及 Open-Meteo 本地天气，不虚构数据。"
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
    let ageSeconds: TimeInterval
    let distanceMeters: Double

    init(configMatches: Bool, locationAuthorized: Bool, isForeground: Bool,
         ageSeconds: TimeInterval, distanceMeters: Double) {
        self.configMatches = configMatches
        self.locationAuthorized = locationAuthorized
        self.isForeground = isForeground
        self.ageSeconds = ageSeconds
        self.distanceMeters = distanceMeters
    }
}

enum NiuAppleSnapshotCachePolicy {
    static let maximumAgeSeconds: TimeInterval = 180.0
    static let maximumReuseDistanceMeters: Double = 150.0

    static func canReuse(_ input: NiuAppleSnapshotCacheInput) -> Bool {
        guard input.configMatches, input.locationAuthorized, input.isForeground else { return false }
        guard input.ageSeconds.isFinite, input.ageSeconds >= 0,
              input.ageSeconds <= maximumAgeSeconds else { return false }
        guard input.distanceMeters.isFinite, input.distanceMeters >= 0,
              input.distanceMeters <= maximumReuseDistanceMeters else { return false }
        return true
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

// MARK: - 独立地图导航几何与 HUD 布局（纯逻辑）

struct NiuRouteStepInput: Equatable, Sendable {
    let distanceMeters: Double
    let instruction: String
}

struct NiuRouteStepGeometry: Equatable, Sendable {
    let startDistanceMeters: Double
    let distanceMeters: Double
    let instruction: String
    let cue: NiuStepCue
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
    case straight
    case uTurn
    case destination
    case unknown
}

struct NiuUpcomingManeuver: Equatable, Sendable {
    let instruction: String
    let distanceMeters: Double
    let direction: NiuManeuverDirection
    let stepIndex: Int
    let startDistanceMeters: Double
    var approach: String = ""

    var distanceText: String {
        if distanceMeters >= 1000 { return String(format: "%.1f 公里", distanceMeters / 1000) }
        return String(format: "%.0f 米", distanceMeters.rounded())
    }
    var guidanceText: String {
        (approach.isEmpty ? "" : approach + "，") + "\(distanceText)后\(instruction)"
    }
}

struct NiuRecentDestination: Codable, Equatable, Sendable, Identifiable {
    let name: String
    let area: String?
    let latitude: Double
    let longitude: Double

    var id: String { "\(latitude)|\(longitude)|\(name)" }
    var coordinate: NiuGeoPoint { NiuGeoPoint(latitude: latitude, longitude: longitude) }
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

    @discardableResult
    static func record(_ destination: NiuRecentDestination, defaults: UserDefaults = .standard) -> [NiuRecentDestination] {
        guard destination.latitude.isFinite, destination.longitude.isFinite,
              abs(destination.latitude) <= 90, abs(destination.longitude) <= 180 else { return load(defaults: defaults) }
        let loaded = load(defaults: defaults)
        let trimmedName = destination.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArea = destination.area?.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingArea = loaded.first {
            NiuNavigationGeometry.distanceMeters(from: destination.coordinate, to: $0.coordinate) <= coordinateToleranceMeters
        }?.area
        let area = trimmedArea?.isEmpty == false ? trimmedArea : existingArea
        let item = NiuRecentDestination(
            name: trimmedName.isEmpty ? "已选终点" : trimmedName,
            area: area,
            latitude: destination.latitude,
            longitude: destination.longitude
        )
        var items = loaded.filter {
            NiuNavigationGeometry.distanceMeters(from: item.coordinate, to: $0.coordinate) > coordinateToleranceMeters
        }
        items.insert(item, at: 0)
        if items.count > maximumCount { items.removeSubrange(maximumCount..<items.count) }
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
            return NiuVoiceDecision(token: "arrival", text: "即将到达目的地",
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
            text = "前方\(meters)米，\(maneuver.instruction)"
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
                                                      instruction: step.instruction, cue: NiuStepCue(step.instruction)))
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
                                       approach: step.cue.approach)
        }
        return nil
    }

    static func direction(for instruction: String) -> NiuManeuverDirection {
        let text = instruction.lowercased()
        let englishDestinationCue = text.contains("destination") && (
            text.contains("your destination") || text.contains("arrive") ||
            text.contains("destination is") || text.contains("destination on") ||
            text.contains("destination will") || text.contains("destination ahead")
        )
        if text.contains("目的地在") || text.contains("目的地就在") || text.contains("到达目的地") ||
            text.contains("抵达目的地") || text.contains("终点在") || englishDestinationCue ||
            text.contains("on your left") || text.contains("on your right") {
            return .destination
        }
        if text.contains("掉头") || text.contains("调头") || text.contains("uturn") || text.contains("u-turn") { return .uTurn }
        if text.contains("左前方") || text.contains("靠左") || text.contains("keep left") ||
            text.contains("slight left") || text.contains("bear left") {
            return .slightLeft
        }
        if text.contains("右前方") || text.contains("靠右") || text.contains("keep right") ||
            text.contains("slight right") || text.contains("bear right") {
            return .slightRight
        }
        if text.contains("左转") || text.contains("向左") || text.contains("turn left") ||
            text.contains("left turn") {
            return .left
        }
        if text.contains("右转") || text.contains("向右") || text.contains("turn right") ||
            text.contains("right turn") {
            return .right
        }
        if text.contains("直行") || text.contains("直走") || text.contains("继续直行") ||
            text.contains("保持直行") || text.contains("continue") || text.contains("straight") ||
            text.contains("head ") {
            return .straight
        }
        return .unknown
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

    var title: String { self == .apple ? "Apple 地图" : "高德地图" }
    var detail: String {
        switch self {
        case .apple: return "使用系统 MapKit 底图、搜索与路线，均来自 Apple 地图。"
        case .amap: return "使用高德静态底图、搜索与路线（Web 服务）；Key 保存在本机钥匙串（仅本设备、不同步），清空即可删除，不写日志。失败时显示路线示意。"
        }
    }
}

enum NiuMapAppearanceMode: String, CaseIterable, Sendable {
    case auto
    case day
    case night

    var title: String {
        switch self {
        case .auto: return "自动"
        case .day: return "日间"
        case .night: return "夜间"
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

    static func useBLEWhiteDot(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: bleWhiteDotKey) as? Bool ?? true
    }

    static func setUseBLEWhiteDot(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: bleWhiteDotKey)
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
        case .bicycle: return "自行车"
        case .electrobike: return "电动自行车/电摩"
        case .motor: return "摩托车"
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
    case meters30 = "30"
    case meters50 = "50"
    case meters100 = "100"

    static let key = "niu.map.autoReplan.v1"

    var distanceMeters: Double? {
        switch self {
        case .off: return nil
        case .meters30: return 30
        case .meters50: return 50
        case .meters100: return 100
        }
    }
    var title: String {
        switch self {
        case .off: return "关闭"
        case .meters30: return "30m"
        case .meters50: return "50m"
        case .meters100: return "100m"
        }
    }
    static func load(defaults: UserDefaults = .standard) -> NiuOffRouteReplanThreshold {
        defaults.string(forKey: key).flatMap(NiuOffRouteReplanThreshold.init(rawValue:)) ?? .meters50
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
    static let cooldownSeconds: TimeInterval = 30
    static let maximumFixAge: TimeInterval = 5
    static let maximumSampleGap: TimeInterval = 10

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
        guard input.fixTimestamp.isFinite, input.now.isFinite, fixAge >= -1, fixAge <= maximumFixAge,
              input.horizontalAccuracy.isFinite, input.horizontalAccuracy >= 0,
              input.horizontalAccuracy <= maximumAccuracyMeters else {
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
        let origin = CGPoint(x: CGFloat(anchor.x) - rider.x, y: CGFloat(anchor.y) - rider.y)
        guard origin.x <= 0, origin.y <= 0,
              origin.x + image.width >= output.width, origin.y + image.height >= output.height else { return nil }
        return origin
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

    static func followingBasemapCovers(riderWGS84: NiuGeoPoint, headingDegrees: Double,
                                       targetWidth: Double, targetHeight: Double,
                                       basemapZoom: Int, basemapOriginX: Double, basemapOriginY: Double,
                                       basemapWidth: Double, basemapHeight: Double,
                                       scale: Double = 1.0, margin: Double = 8) -> Bool {
        guard targetWidth > 0, targetHeight > 0, basemapWidth > 0, basemapHeight > 0,
              let riderWorld = worldPoint(forWGS84: riderWGS84, zoom: basemapZoom) else { return false }
        let safeScale = scale.isFinite && scale > 0 ? scale : 1.0
        let worldMargin = max(0, margin) / safeScale
        let anchor = followingAnchor(width: targetWidth, height: targetHeight)
        let corners = [
            NiuMapProjectedPoint(x: 0, y: 0),
            NiuMapProjectedPoint(x: targetWidth, y: 0),
            NiuMapProjectedPoint(x: 0, y: targetHeight),
            NiuMapProjectedPoint(x: targetWidth, y: targetHeight)
        ]
        for corner in corners {
            let world = followingWorldPoint(forScreen: corner, riderWorld: riderWorld,
                                            headingDegrees: headingDegrees, anchor: anchor,
                                            scale: safeScale)
            guard world.x >= basemapOriginX + worldMargin,
                  world.x <= basemapOriginX + basemapWidth - worldMargin,
                  world.y >= basemapOriginY + worldMargin,
                  world.y <= basemapOriginY + basemapHeight - worldMargin else { return false }
        }
        return true
    }
}

enum NiuAmapWeb {
    static let host = "restapi.amap.com"
    static let maximumResponseBytes = 1_048_576
    static let maximumStaticMapBytes = 4_000_000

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
            result.append(NiuAmapPoi(name: name.isEmpty ? "未命名地点" : name, area: area, coordinate: coordinate))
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
                                        provider: .amap)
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
            stepInputs.append(NiuRouteStepInput(distanceMeters: max(0, accumulated - stepStartDistance),
                                                instruction: instruction))
            if roadName == nil {
                let roadPrimary = (step["road"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let roadAlternate = (step["road_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let road = roadPrimary?.isEmpty == false ? roadPrimary : roadAlternate
                if let road, !road.isEmpty { roadName = road }
            }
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
            ? "连接暂未就绪，\(max(1, Int(gap.rounded(.up)))) 秒后重试"
            : "正在尝试连接"
        return "已获取仪表地址\(addressPart)，正在等待仪表投屏服务（TCP 11119）… 第 \(attempt) 次尝试 · 已用 \(elapsedSec) 秒 / 剩余 \(remainingSec) 秒 · \(retryNote)"
    }

    static func diagnostic(attempt: Int, elapsed: TimeInterval, remaining: TimeInterval,
                           retrying: Bool, gap: TimeInterval) -> String {
        let elapsedSec = max(0, Int(elapsed.rounded(.down)))
        let remainingSec = max(0, Int(remaining.rounded(.up)))
        let retryNote = retrying
            ? "连接暂未就绪，\(max(1, Int(gap.rounded(.up)))) 秒后重试"
            : "正在尝试连接"
        return "小牛手机热点：已获取有效仪表地址（已脱敏） · 等待仪表投屏服务 TCP 11119 · 第 \(attempt) 次尝试 · 已用 \(elapsedSec) 秒 / 剩余 \(remainingSec) 秒 · \(retryNote) · 若持续超时，请确认仪表投屏服务已开启后手动重试 · 未报告出画"
    }

    static let timeoutMessage = "等待仪表投屏服务超时（90 秒）。自动重试后仍未连上 TCP 11119，请确认仪表已加入本机热点或与手机连接同一个允许设备互访的外部热点，并开启仪表投屏，再点启动重试。"

    static func nonTransientMessage(_ error: Error) -> String {
        "手机热点启动配置失败，已停止自动重试：\(error.localizedDescription)。未放宽凭据或会话检查，未报告已出画。"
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
        self.cap = cap
        self.rate = cap
        self.trigger = min(256, max(32, trigger)) * 1024
        self.target = min(self.trigger, min(256, max(24, target)) * 1024)
        self.retries = min(2, max(1, retries))
    }

    func setCeiling(_ value: Int) { cap = value }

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
                let result = failed ? "重编失败" : "\(bytes(frame)) B"
                log("小牛大帧保护 #\(events) · \(before) → \(result) · 重编 \(attempts) 次 · \(ms) ms · \(rate / 1000) kbps · 累计重编 \(retriesTotal)，未达标 \(misses)")
            }
        }
        while attempts < retries && bytes(frame) > target {
            let next = max(200_000, rate * target / (2 * bytes(frame)))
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

enum NiuDashFormatting {
    static let missing = "—"
    static let maximumGaugeSpeedKmh = 120.0
    static let maximumFreshFixAge: TimeInterval = 5
    /// 手机端控制项沿用「内阻差」；投屏读数使用更准确的「电阻差」。
    static let metricLabels = ["电量", "预计续航", "平均能耗", "电流", "内阻差", "压差"]
    static let projectedMetricLabels = ["电量", "预计续航", "平均能耗", "电流", "电阻差", "压差"]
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

    static func speedText(_ snapshot: NiuRideSnapshot) -> String {
        guard let speed = speedValue(snapshot) else { return missing }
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

    static let dashWeekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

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
        case .invalidResponse: return "Open-Meteo 天气数据格式无效"
        case .missingCurrent: return "Open-Meteo 天气数据缺少当前天气"
        case .missingTemperature: return "Open-Meteo 天气数据缺少气温"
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
            city: "当前位置",
            condition: condition,
            temperature: String(temperatureC),
            dayTemp: dayMaxC.map(String.init),
            nightTemp: dayMinC.map(String.init)
        )
    }

    /// WMO weather code mapping matching the BMS_app_WearOS Weather.kt table.
    static func phrase(for code: Int) -> String {
        switch code {
        case 0: return "晴"
        case 1: return "大部晴"
        case 2: return "多云"
        case 3: return "阴"
        case 45, 48: return "雾"
        case 51, 53, 55, 56, 57: return "毛毛雨"
        case 61, 80: return "小雨"
        case 63, 81: return "中雨"
        case 65, 82: return "大雨"
        case 66, 67: return "冻雨"
        case 71, 85: return "小雪"
        case 73: return "中雪"
        case 75, 86: return "大雪"
        case 77: return "雪粒"
        case 95: return "雷暴"
        case 96, 99: return "雷暴冰雹"
        default: return "未知"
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
