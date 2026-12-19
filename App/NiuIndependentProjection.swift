import AVFoundation
import CoreImage
import CoreLocation
import MapKit
import ReplayKit
import Security
import UIKit

// MARK: - 骑行仪表选项（UI 侧契约；本地持久化，实时生效）

/// Integration contract: UI team owns this top-level options model. `mask` is the
/// effective visible bitmask: 1 SOC, 2 range, 4 energy, 8 current, 16 resistance,
/// 32 voltage delta; 0 means the battery/BMS master switch is off. Individual
/// choices are preserved separately in `NiuDashPreferences` while master is off.
struct NiuDashOptions: Equatable, Sendable {
    static let allVisibleMask = 63

    var mode: Int = 0        // 0 auto follow system, 1 day, 2 night
    var scene: Int = 0       // 0 snowy mountains, 1 sunset, 2 pure black
    var cloudSoc: Bool = false
    var cloudRange: Bool = false
    var mask: Int = 63

    init(mode: Int = 0, scene: Int = 0, cloudSoc: Bool = false, cloudRange: Bool = false, mask: Int = 63) {
        self.mode = max(0, min(2, mode))
        self.scene = NiuDashAppearance.clampedScene(scene)
        self.cloudSoc = cloudSoc
        self.cloudRange = cloudRange
        self.mask = max(0, min(Self.allVisibleMask, mask))
    }

    var isMasterOn: Bool { mask != 0 }

    /// Effective display/data mask: cloud battery uses only SOC + selected range (bits 3)
    /// while the original `mask` stays untouched for persistence and restoring BMS choices.
    var effectiveMask: Int {
        NiuDashSourceMask.effective(storedMask: mask, cloudSoc: cloudSoc)
    }

    func shows(_ bit: Int) -> Bool { mask & (1 << bit) != 0 }

    static func load(defaults: UserDefaults = .standard) -> NiuDashOptions {
        let state = NiuDashPreferences.loadState(defaults: defaults)
        return state.options
    }
}

enum NiuDashPreferences {
    static let modeKey = "niu.dash.mode.v1"
    static let sceneKey = "niu.dash.scene.v1"
    static let cloudSocKey = "niu.dash.cloudSoc.v1"
    static let cloudRangeKey = "niu.dash.cloudRange.v1"
    static let bitsKey = "niu.dash.bits.v1"
    static let masterKey = "niu.dash.master.v1"

    struct State: Equatable {
        var options: NiuDashOptions
        var storedBits: Int
    }

    static func loadState(defaults: UserDefaults = .standard) -> State {
        let mode = defaults.object(forKey: modeKey) as? Int ?? 0
        let scene = defaults.object(forKey: sceneKey) as? Int ?? 0
        let cloudSoc = defaults.bool(forKey: cloudSocKey)
        let cloudRange = defaults.bool(forKey: cloudRangeKey)
        let storedBits = max(0, min(63, defaults.object(forKey: bitsKey) as? Int ?? 63))
        let masterOn = defaults.object(forKey: masterKey) as? Bool ?? true
        let options = NiuDashOptions(mode: mode, scene: scene, cloudSoc: cloudSoc,
                                     cloudRange: cloudRange, mask: masterOn ? storedBits : 0)
        return State(options: options, storedBits: storedBits)
    }

    static func save(_ options: NiuDashOptions, storedBits: Int, defaults: UserDefaults = .standard) {
        let bits = max(0, min(63, storedBits))
        let masterOn = options.mask != 0 && bits != 0
        defaults.set(options.mode, forKey: modeKey)
        defaults.set(options.scene, forKey: sceneKey)
        defaults.set(options.cloudSoc, forKey: cloudSocKey)
        defaults.set(options.cloudRange, forKey: cloudRangeKey)
        defaults.set(bits, forKey: bitsKey)
        defaults.set(masterOn, forKey: masterKey)
    }
}

/// Device-local Keychain storage for the user's own AMap Web service key.
/// Generic password, after-first-unlock, this-device-only, never synchronized.
enum NiuAmapKeyStore {
    static let service = "com.luojuly.carwithin.amap.webService"
    static let account = "amapWebServiceKey"

    static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let plateAccount = "amapMotorPlate"

    private static func baseQuery(_ slot: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: slot,
         kSecAttrSynchronizable as String: kCFBooleanFalse]
    }

    static func load(slot: String = account) -> String? {
        var query = baseQuery(slot)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = normalized(text)
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    static func save(_ raw: String, slot: String = account) -> Bool {
        let trimmed = normalized(raw)
        guard !trimmed.isEmpty else { return delete(slot: slot) }
        let value = [kSecValueData as String: Data(trimmed.utf8)]
        let query = baseQuery(slot)
        let updateStatus = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }
        var add = query
        add[kSecValueData as String] = Data(trimmed.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrSynchronizable as String] = kCFBooleanFalse
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func delete(slot: String = account) -> Bool {
        let status = SecItemDelete(baseQuery(slot) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

// MARK: - 帧缓冲工具

enum NiuPixelBufferRenderer {
    static func render(width: Int, height: Int, draw: (CGContext) -> Void) -> CVPixelBuffer? {
        guard width > 0, height > 0 else { return nil }
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: base,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            return nil
        }
        context.setFillColor(UIColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(context)
        return buffer
    }

    static func render(image: CGImage, width: Int, height: Int, aspectFit: Bool = true) -> CVPixelBuffer? {
        render(width: width, height: height) { context in
            let target = CGRect(x: 0, y: 0, width: width, height: height)
            let sourceWidth = CGFloat(image.width), sourceHeight = CGFloat(image.height)
            guard sourceWidth > 0, sourceHeight > 0 else { return }
            let scale = aspectFit ? min(target.width / sourceWidth, target.height / sourceHeight)
                : max(target.width / sourceWidth, target.height / sourceHeight)
            let drawWidth = sourceWidth * scale, drawHeight = sourceHeight * scale
            let rect = CGRect(x: (target.width - drawWidth) / 2, y: (target.height - drawHeight) / 2,
                              width: drawWidth, height: drawHeight)
            context.interpolationQuality = .high
            context.draw(image, in: rect)
        }
    }
}

// MARK: - 骑行仪表原生渲染器（UIKit / CoreGraphics，无 WebView）

private func niuDashColor(_ hex: String, alpha: CGFloat = 1) -> UIColor {
    var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.hasPrefix("#") { text.removeFirst() }
    var value: UInt64 = 0
    guard Scanner(string: text).scanHexInt64(&value) else { return UIColor.black.withAlphaComponent(alpha) }
    return UIColor(red: CGFloat((value >> 16) & 0xFF) / 255,
                   green: CGFloat((value >> 8) & 0xFF) / 255,
                   blue: CGFloat(value & 0xFF) / 255,
                   alpha: alpha)
}

/// 仪表天气符号：仅仪表在夜间把晴天太阳换成月亮，导航 HUD 规则保持不变。
private func niuDashboardWeatherSymbolName(for condition: String, night: Bool) -> String {
    let symbol = niuWeatherSymbolName(for: condition)
    if night, symbol == "sun.max.fill" { return "moon.stars.fill" }
    return symbol
}

private struct NiuDashRNG {
    private var seed: Int64 = 397

    mutating func next() -> CGFloat {
        seed = (seed * 16807) % 2147483647
        return CGFloat(seed) / 2147483647.0
    }
}

/// 场景与仪表的确定性矢量生成器。背景按 (scene, night, size) 缓存，避免逐帧重算山脊。
final class NiuDashRenderer {
    static let shared = NiuDashRenderer()

    private let cacheLock = NSLock()
    private var backgroundCache: [String: UIImage] = [:]
    private var thumbnailCache: [String: UIImage] = [:]

    private static let peaks: [CGPoint] = [
        CGPoint(x: 0, y: 107), CGPoint(x: 47, y: 127), CGPoint(x: 99, y: 95), CGPoint(x: 154, y: 128),
        CGPoint(x: 206, y: 82), CGPoint(x: 226, y: 98), CGPoint(x: 240, y: 93), CGPoint(x: 287, y: 138),
        CGPoint(x: 308, y: 131), CGPoint(x: 363, y: 167), CGPoint(x: 429, y: 170), CGPoint(x: 494, y: 133),
        CGPoint(x: 520, y: 138), CGPoint(x: 568, y: 95), CGPoint(x: 594, y: 111), CGPoint(x: 637, y: 75),
        CGPoint(x: 695, y: 121), CGPoint(x: 732, y: 106), CGPoint(x: 800, y: 134)
    ]
    private static let iceRidgePoints: [CGPoint] = [
        CGPoint(x: 0, y: 103), CGPoint(x: 89, y: 85), CGPoint(x: 143, y: 103), CGPoint(x: 175, y: 96),
        CGPoint(x: 229, y: 120), CGPoint(x: 274, y: 99), CGPoint(x: 355, y: 142), CGPoint(x: 421, y: 148),
        CGPoint(x: 507, y: 114), CGPoint(x: 530, y: 102), CGPoint(x: 619, y: 112), CGPoint(x: 687, y: 82),
        CGPoint(x: 800, y: 93)
    ]
    private static let midRidgePoints: [CGPoint] = [
        CGPoint(x: 0, y: 134), CGPoint(x: 110, y: 112), CGPoint(x: 195, y: 161), CGPoint(x: 250, y: 124),
        CGPoint(x: 315, y: 161), CGPoint(x: 375, y: 181), CGPoint(x: 452, y: 174), CGPoint(x: 555, y: 139),
        CGPoint(x: 590, y: 148), CGPoint(x: 677, y: 111), CGPoint(x: 800, y: 154)
    ]
    private static let nearRidgePoints: [CGPoint] = [
        CGPoint(x: 0, y: 127), CGPoint(x: 93, y: 157), CGPoint(x: 156, y: 145), CGPoint(x: 212, y: 169),
        CGPoint(x: 262, y: 162), CGPoint(x: 366, y: 188), CGPoint(x: 449, y: 186), CGPoint(x: 541, y: 160),
        CGPoint(x: 636, y: 148), CGPoint(x: 680, y: 156), CGPoint(x: 800, y: 115)
    ]

    private static func ridge(_ points: [CGPoint], rough: CGFloat, rng: inout NiuDashRNG) -> [CGPoint] {
        guard let first = points.first else { return [] }
        var output: [CGPoint] = [first]
        func segment(_ a: CGPoint, _ b: CGPoint, _ h: CGFloat) {
            if b.x - a.x < 3 {
                output.append(b)
                return
            }
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 + (rng.next() - 0.5) * h)
            segment(a, mid, h * 0.62)
            segment(mid, b, h * 0.62)
        }
        if points.count > 1 {
            for index in 1..<points.count {
                segment(points[index - 1], points[index], rough)
            }
        }
        return output
    }

    private static func drawSky(in ctx: CGContext, size: CGSize, scene: Int, night: Bool) {
        let palette = NiuDashAppearance.palette(night: night, scene: scene).map { niuDashColor($0) }
        guard palette.count >= 7 else { return }
        let a = palette[0], b = palette[1], c = palette[2], ice = palette[3]
        let far = palette[4], mid = palette[5], near = palette[6]
        if scene == 2 {
            ctx.setFillColor(UIColor.black.cgColor)
            ctx.fill(CGRect(origin: .zero, size: size))
            return
        }
        let fit = max(size.width / 800, size.height / 260)
        ctx.saveGState()
        ctx.translateBy(x: (size.width - 800 * fit) / 2, y: (size.height - 260 * fit) / 2)
        ctx.scaleBy(x: fit, y: fit)
        // 天空渐变
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [a.cgColor, b.cgColor, c.cgColor, near.cgColor] as CFArray,
                                     locations: [0, 0.36, 0.65, 1]) {
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: 260), options: [])
        }
        var rng = NiuDashRNG()
        let crest = ridge(peaks, rough: 19, rng: &rng)
        var stars: [(CGPoint, CGFloat, CGFloat)] = []
        for _ in 0..<112 {
            let x = (rng.next() * 800).rounded()
            let y = (rng.next() * 103).rounded()
            let radius: CGFloat = rng.next() > 0.93 ? 1 : 0.55
            let opacity = 0.14 + rng.next() * 0.6
            stars.append((CGPoint(x: x, y: y), radius, opacity))
        }
        var snow: [(CGPoint, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = []
        for peak in peaks {
            let direction: CGFloat = peak.x < 400 ? 1 : -1
            for _ in 0..<14 {
                let length = 8 + rng.next() * 49
                let dx = direction * (rng.next() * 22 - 6)
                let opacity = rng.next() * 0.5
                let dx2 = (direction * rng.next() * 13).rounded()
                let dx3 = (-direction * rng.next() * 12).rounded()
                snow.append((peak, length, dx, opacity, dx2, dx3, direction))
            }
        }
        if night {
            for (point, radius, opacity) in stars {
                ctx.setFillColor(UIColor.white.withAlphaComponent(opacity).cgColor)
                ctx.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
            }
        }
        if scene == 1 {
            ctx.setFillColor(niuDashColor("#ffe4a8").cgColor)
            ctx.fillEllipse(in: CGRect(x: 488, y: 102, width: 44, height: 44))
        }
        // 远冰脊
        let iceRidge = ridge(Self.iceRidgePoints, rough: 23, rng: &rng)
        ctx.beginPath()
        ctx.move(to: iceRidge[0])
        for point in iceRidge.dropFirst() { ctx.addLine(to: point) }
        ctx.addLine(to: CGPoint(x: 800, y: 260))
        ctx.addLine(to: CGPoint(x: 0, y: 260))
        ctx.closePath()
        ctx.setFillColor(ice.withAlphaComponent(0.45).cgColor)
        ctx.fillPath()
        // 主山脊 + 雪面
        func ridgePath(_ points: [CGPoint]) -> CGPath {
            let path = CGMutablePath()
            guard let first = points.first else { return path }
            path.move(to: first)
            for point in points.dropFirst() { path.addLine(to: point) }
            path.addLine(to: CGPoint(x: 800, y: 260))
            path.addLine(to: CGPoint(x: 0, y: 260))
            path.closeSubpath()
            return path
        }
        let crestPath = ridgePath(crest)
        ctx.addPath(crestPath)
        ctx.setFillColor(far.cgColor)
        ctx.fillPath()
        ctx.saveGState()
        ctx.addPath(crestPath)
        ctx.clip()
        for (peak, length, dx, opacity, dx2, dx3, _) in snow {
            let dy1 = (length * 0.53).rounded()
            let dy2 = (length * 0.4).rounded()
            ctx.beginPath()
            ctx.move(to: peak)
            ctx.addLine(to: CGPoint(x: peak.x + dx, y: peak.y + dy1))
            ctx.addLine(to: CGPoint(x: peak.x + dx + dx2, y: peak.y + dy1 + dy2))
            ctx.addLine(to: CGPoint(x: peak.x + dx + dx2 + dx3, y: peak.y + dy1 + dy2 - 6))
            ctx.closePath()
            ctx.setFillColor(ice.withAlphaComponent(opacity).cgColor)
            ctx.fillPath()
        }
        ctx.restoreGState()
        ctx.beginPath()
        ctx.move(to: crest[0])
        for point in crest.dropFirst() { ctx.addLine(to: point) }
        ctx.setStrokeColor(ice.withAlphaComponent(0.7).cgColor)
        ctx.setLineWidth(1.3)
        ctx.strokePath()
        let midRidge = ridge(Self.midRidgePoints, rough: 12, rng: &rng)
        ctx.addPath(ridgePath(midRidge))
        ctx.setFillColor(mid.cgColor)
        ctx.fillPath()
        let nearRidge = ridge(Self.nearRidgePoints, rough: 9, rng: &rng)
        ctx.addPath(ridgePath(nearRidge))
        ctx.setFillColor(near.cgColor)
        ctx.fillPath()
        // 大气薄雾叠层
        let mistStops: [CGFloat] = [0, 0.23, 0.36, 0.5, 0.64, 0.77, 1]
        let mistAlphas: [CGFloat] = [0.8, 0.66, 0.03, 0.62, 0.03, 0.69, 0.85]
        let mistColors = mistAlphas.map { a.withAlphaComponent($0).cgColor } as CFArray
        if let mist = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: mistColors, locations: mistStops) {
            ctx.drawLinearGradient(mist, start: .zero, end: CGPoint(x: 0, y: 260), options: [])
        }
        // 山腰雪线
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 385, y: 184))
        ctx.addQuadCurve(to: CGPoint(x: 106, y: 228), control: CGPoint(x: 346, y: 191))
        ctx.addLine(to: CGPoint(x: 194, y: 219))
        ctx.closePath()
        ctx.move(to: CGPoint(x: 415, y: 184))
        ctx.addQuadCurve(to: CGPoint(x: 693, y: 228), control: CGPoint(x: 471, y: 198))
        ctx.addLine(to: CGPoint(x: 568, y: 213))
        ctx.closePath()
        ctx.setFillColor(ice.withAlphaComponent(0.36).cgColor)
        ctx.fillPath()
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 388, y: 184))
        ctx.addLine(to: CGPoint(x: 211, y: 218))
        ctx.addLine(to: CGPoint(x: 239, y: 216))
        ctx.closePath()
        ctx.move(to: CGPoint(x: 412, y: 184))
        ctx.addLine(to: CGPoint(x: 589, y: 218))
        ctx.addLine(to: CGPoint(x: 561, y: 216))
        ctx.closePath()
        ctx.setFillColor(c.withAlphaComponent(0.65).cgColor)
        ctx.fillPath()
        // 底部地面压暗
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 160, width: 800, height: 100))
        if let ground = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                   colors: [near.withAlphaComponent(0).cgColor, a.cgColor] as CFArray,
                                   locations: [0, 1]) {
            ctx.drawLinearGradient(ground, start: CGPoint(x: 0, y: 160), end: CGPoint(x: 0, y: 260), options: [])
        }
        ctx.restoreGState()
        ctx.restoreGState()
    }

    func backgroundImage(scene: Int, night: Bool, size: CGSize) -> UIImage {
        let key = "\(scene)|\(night ? 1 : 0)|\(Int(size.width))x\(Int(size.height))"
        cacheLock.lock()
        if let cached = backgroundCache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { rendererContext in
            let ctx = rendererContext.cgContext
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            Self.drawSky(in: ctx, size: size, scene: scene, night: night)
        }
        cacheLock.lock()
        backgroundCache[key] = image
        cacheLock.unlock()
        return image
    }

    func sceneThumbnail(scene: Int, night: Bool, size: CGSize = CGSize(width: 150, height: 49)) -> UIImage {
        let key = "\(scene)|\(night ? 1 : 0)|\(Int(size.width))x\(Int(size.height))"
        cacheLock.lock()
        if let cached = thumbnailCache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { rendererContext in
            let ctx = rendererContext.cgContext
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            Self.drawSky(in: ctx, size: size, scene: scene, night: night)
        }
        cacheLock.lock()
        thumbnailCache[key] = image
        cacheLock.unlock()
        return image
    }

    func renderImage(snapshot: NiuRideSnapshot, values: NiuDashValues, options: NiuDashOptions,
                     weather: NiuWeatherDisplay?, systemDark: Bool, width: Int, height: Int,
                     now: Date = Date()) -> UIImage? {
        guard width > 0, height > 0, let layout = NiuDashLayout.make(width: width, height: height) else { return nil }
        let night = NiuDashAppearance.isNight(mode: options.mode, systemDark: systemDark)
        let scene = NiuDashAppearance.clampedScene(options.scene)
        let size = CGSize(width: width, height: height)
        let background = backgroundImage(scene: scene, night: night, size: size)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { rendererContext in
            let ctx = rendererContext.cgContext
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            background.draw(in: CGRect(origin: .zero, size: size))
            ctx.saveGState()
            ctx.scaleBy(x: layout.scale, y: layout.scale)
            let canvas = NiuDashCanvas(context: ctx, layout: layout, snapshot: snapshot, values: values,
                                       options: options, weather: weather, night: night, scene: scene,
                                       clockText: NiuDashClockCache.shared.text(at: now))
            canvas.draw()
            ctx.restoreGState()
        }
    }
}

private final class NiuDashCanvas {
    enum TextAnchor { case start, middle, end }

    let ctx: CGContext
    let layout: NiuDashLayout
    let snapshot: NiuRideSnapshot
    let values: NiuDashValues
    let options: NiuDashOptions
    let weather: NiuWeatherDisplay?
    let night: Bool
    let scene: Int
    let clockText: String

    let accent: UIColor
    let startColor: UIColor
    let ink: UIColor
    let dim: UIColor
    let green: UIColor
    let paper: UIColor
    let pale: Bool
    let speedColor: UIColor
    let dialTrack: UIColor
    let dialPlate: UIColor
    let greenBarBack: UIColor

    let mask: Int
    let speedText: String
    let progress: Double?
    let valueTexts: [String]
    let socText: String
    let rangeText: String

    init(context: CGContext, layout: NiuDashLayout, snapshot: NiuRideSnapshot, values: NiuDashValues,
         options: NiuDashOptions, weather: NiuWeatherDisplay?, night: Bool, scene: Int,
         clockText: String) {
        self.ctx = context
        self.layout = layout
        self.snapshot = snapshot
        self.values = values
        self.options = options
        self.weather = weather
        self.night = night
        self.scene = scene
        self.clockText = clockText
        let palette = NiuDashAppearance.palette(night: night, scene: scene).map { niuDashColor($0) }
        let isPale = !night && scene != 2
        let socValue = values.soc.map { values.socIsLastKnown ? "↺\($0)" : String($0) } ?? NiuDashFormatting.missing
        let rangeValue = values.rangeKm.map { String($0) } ?? NiuDashFormatting.missing
        accent = palette.count > 7 ? palette[7] : niuDashColor("#54d0ef")
        startColor = palette.count > 8 ? palette[8] : niuDashColor("#237caf")
        pale = isPale
        ink = niuDashColor(isPale ? "#071b32" : (night ? "#c5d6e7" : "#f8fcff"))
        dim = niuDashColor(isPale ? "#233c53" : (night ? "#a1b6c9" : "#c6d6e4"))
        green = niuDashColor(isPale ? "#006342" : (night ? "#58d7ab" : "#58efb7"))
        paper = niuDashColor(isPale ? (scene == 1 ? "#fff4e9" : "#f1faff") : "#020916")
        speedColor = niuDashColor(isPale ? "#061b33" : (night ? "#dde9f4" : "#ffffff"))
        dialTrack = niuDashColor(isPale ? "#385577" : "#b4dfff")
        dialPlate = niuDashColor(isPale ? (scene == 0 ? "#f5fbff" : "#fff8ef") : "#030711")
        greenBarBack = niuDashColor(isPale ? "#a4bbbe" : "#415261")
        mask = options.effectiveMask
        speedText = NiuDashFormatting.speedText(snapshot)
        progress = NiuDashFormatting.gaugeProgress(snapshot)
        socText = socValue
        rangeText = rangeValue
        valueTexts = [socValue, rangeValue,
                      NiuDashFormatting.decimal(values.whKm, digits: 1),
                      NiuDashFormatting.decimal(values.amps, digits: 1),
                      NiuDashFormatting.decimal(values.resistanceMOhm, digits: 1),
                      NiuDashFormatting.deltaMV(values.deltaMV)]
    }

    private func shows(_ bit: Int) -> Bool { mask & (1 << bit) != 0 }

    private func iconName(_ index: Int) -> String {
        switch index {
        case 0: return "battery.75"
        case 1: return "road.lanes"
        case 2: return "leaf.fill"
        case 3: return "bolt.fill"
        case 4: return "waveform"
        case 5: return "waveform.path.ecg"
        case 6: return "location.fill"
        default: return "clock.fill"
        }
    }

    private func font(size: CGFloat, weight: UIFont.Weight, italic: Bool = false) -> UIFont {
        let base = UIFont.monospacedDigitSystemFont(ofSize: max(2, size), weight: weight)
        guard italic, let descriptor = base.fontDescriptor.withSymbolicTraits(.traitItalic) else { return base }
        return UIFont(descriptor: descriptor, size: max(2, size))
    }

    private func measure(_ string: String, font: UIFont, kern: CGFloat = 0) -> CGSize {
        (string as NSString).size(withAttributes: [.font: font, .kern: kern])
    }

    private func fittedFont(_ string: String, size: CGFloat, weight: UIFont.Weight, italic: Bool = false,
                            maxWidth: CGFloat? = nil, maxHeight: CGFloat? = nil, kern: CGFloat = 0) -> UIFont {
        var pointSize = max(2, size)
        if let maxHeight {
            let probe = font(size: pointSize, weight: weight, italic: italic)
            if probe.lineHeight > maxHeight, probe.lineHeight > 0 {
                pointSize = max(2, pointSize * maxHeight / probe.lineHeight)
            }
        }
        var result = font(size: pointSize, weight: weight, italic: italic)
        if let maxWidth, maxWidth > 0 {
            let width = measure(string, font: result, kern: kern).width
            if width > maxWidth, width > 0 {
                pointSize = max(2, pointSize * maxWidth / width)
                result = font(size: pointSize, weight: weight, italic: italic)
                let second = measure(string, font: result, kern: kern).width
                if second > maxWidth, second > 0 {
                    pointSize = max(2, pointSize * maxWidth / second * 0.98)
                    result = font(size: pointSize, weight: weight, italic: italic)
                }
            }
        }
        return result
    }

    @discardableResult
    private func drawText(_ string: String, x: CGFloat, baseline: CGFloat, size: CGFloat,
                          weight: UIFont.Weight = .semibold, color: UIColor,
                          anchor: TextAnchor = .start, italic: Bool = false,
                          maxWidth: CGFloat? = nil, maxHeight: CGFloat? = nil,
                          kern: CGFloat = 0, centerY: CGFloat? = nil) -> CGSize {
        let f = fittedFont(string, size: size, weight: weight, italic: italic,
                           maxWidth: maxWidth, maxHeight: maxHeight, kern: kern)
        let attributes: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: color, .kern: kern]
        let textSize = (string as NSString).size(withAttributes: attributes)
        let originX: CGFloat
        switch anchor {
        case .start: originX = x
        case .middle: originX = x - textSize.width / 2
        case .end: originX = x - textSize.width
        }
        let rowBaseline = centerY.map { $0 + f.capHeight / 2 } ?? baseline
        (string as NSString).draw(at: CGPoint(x: originX, y: rowBaseline - f.ascender), withAttributes: attributes)
        return textSize
    }

    private func drawSymbol(_ name: String, in rect: CGRect, color: UIColor,
                            weight: UIImage.SymbolWeight = .semibold) {
        let side = min(rect.width, rect.height)
        guard side > 0 else { return }
        let configuration = UIImage.SymbolConfiguration(pointSize: side * 0.86, weight: weight)
        guard let image = UIImage(systemName: name, withConfiguration: configuration)?
            .withTintColor(color, renderingMode: .alwaysOriginal) else {
            // 极端旧系统缺少符号时退回方形占位，不虚构文字或数值。
            color.setFill()
            ctx.fillEllipse(in: CGRect(x: rect.midX - side * 0.25, y: rect.midY - side * 0.25,
                                       width: side * 0.5, height: side * 0.5))
            return
        }
        let natural = image.size
        guard natural.width > 0, natural.height > 0 else { return }
        let scale = min(rect.width / natural.width, rect.height / natural.height)
        let drawSize = CGSize(width: natural.width * scale, height: natural.height * scale)
        image.draw(in: CGRect(x: rect.midX - drawSize.width / 2, y: rect.midY - drawSize.height / 2,
                              width: drawSize.width, height: drawSize.height))
    }

    private func drawPercentCentered(value: String, centerX: CGFloat, baseline: CGFloat,
                                     valueSize: CGFloat, unitSize: CGFloat, color: UIColor,
                                     maxWidth: CGFloat? = nil) {
        var vs = valueSize, us = unitSize
        if let maxWidth {
            let vw = measure(value, font: font(size: vs, weight: .heavy)).width
            let uw = measure("%", font: font(size: us, weight: .bold)).width
            if vw + uw > maxWidth, vw + uw > 0 {
                let scale = maxWidth / (vw + uw)
                vs *= scale
                us *= scale
            }
        }
        let vf = font(size: vs, weight: .heavy)
        let uf = font(size: us, weight: .bold)
        let vw = measure(value, font: vf).width
        let uw = measure("%", font: uf).width
        let startX = centerX - (vw + uw) / 2
        drawText(value, x: startX, baseline: baseline, size: vs, weight: .heavy, color: color)
        drawText("%", x: startX + vw, baseline: baseline, size: us, weight: .bold, color: color)
    }

    private func drawValueUnitCentered(value: String, unit: String, centerX: CGFloat, baseline: CGFloat,
                                       valueSize: CGFloat, unitSize: CGFloat,
                                       valueColor: UIColor = .white, unitColor: UIColor,
                                       maxWidth: CGFloat, spacing: CGFloat = 3) {
        var vs = valueSize, us = unitSize
        let vw0 = measure(value, font: font(size: vs, weight: .bold)).width
        let uw0 = measure(unit, font: font(size: us, weight: .medium)).width
        let total = vw0 + spacing + uw0
        if total > maxWidth, total > 0 {
            let scale = maxWidth / total
            vs *= scale
            us *= scale
        }
        let vf = font(size: vs, weight: .bold)
        let uf = font(size: us, weight: .medium)
        let vw = measure(value, font: vf).width
        let uw = measure(unit, font: uf).width
        let startX = centerX - (vw + spacing + uw) / 2
        drawText(value, x: startX, baseline: baseline, size: vs, weight: .bold, color: valueColor)
        drawText(unit, x: startX + vw + spacing, baseline: baseline, size: us, weight: .medium, color: unitColor)
    }

    private func drawChargeBar(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        let segments = 20
        let filled = NiuDashFormatting.chargingSegments(values.soc)
        let barWidth = width / CGFloat(segments)
        let radius = min(1.2, height / 2)
        for index in 0..<segments {
            let isOn = filled.map { index < $0 } ?? false
            let rect = CGRect(x: x + CGFloat(index) * barWidth, y: y,
                              width: max(0.5, barWidth - 1.65), height: height)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: radius)
            ctx.addPath(path.cgPath)
            ctx.setFillColor((isOn ? green : greenBarBack).cgColor)
            ctx.fillPath()
        }
    }

    private func drawDial(cx: CGFloat, cy: CGFloat, radius: CGFloat) {
        guard radius > 0 else { return }
        ctx.saveGState()
        ctx.translateBy(x: cx, y: cy)
        let scale = radius / 126
        ctx.scaleBy(x: scale, y: scale)
        // 表盘底光
        let plateColors = [dialPlate.withAlphaComponent(0.98).cgColor,
                           dialPlate.withAlphaComponent(0.84).cgColor,
                           dialPlate.withAlphaComponent(0).cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: plateColors,
                                     locations: [0, 0.65, 1]) {
            ctx.saveGState()
            ctx.addEllipse(in: CGRect(x: -130, y: -137, width: 260, height: 210))
            ctx.clip()
            ctx.translateBy(x: 0, y: -32)
            ctx.scaleBy(x: 1, y: 105.0 / 130.0)
            ctx.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0,
                                   endCenter: .zero, endRadius: 130, options: [])
            ctx.restoreGState()
        }
        let startAngle = -104 * CGFloat.pi / 180
        let endAngle = 104 * CGFloat.pi / 180
        func arcPath(from a0: CGFloat, to a1: CGFloat, arcRadius: CGFloat) -> CGPath {
            let path = CGMutablePath()
            let steps = max(2, Int(abs(a1 - a0) / CGFloat.pi * 180 / 2))
            for index in 0...steps {
                let angle = a0 + (a1 - a0) * CGFloat(index) / CGFloat(steps)
                let point = CGPoint(x: sin(angle) * arcRadius, y: -cos(angle) * arcRadius)
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            return path
        }
        // 轨道
        ctx.setStrokeColor(dialTrack.withAlphaComponent(0.21).cgColor)
        ctx.setLineWidth(5)
        ctx.setLineCap(.round)
        ctx.addPath(arcPath(from: startAngle, to: endAngle, arcRadius: 126))
        ctx.strokePath()
        // 随实际速度推进的蓝青色弧线与标记
        if let progress {
            let clamped = max(0, min(1, progress))
            let pAngle = startAngle + (endAngle - startAngle) * CGFloat(clamped)
            let highlight = arcPath(from: startAngle, to: max(startAngle + 0.001, pAngle), arcRadius: 126)
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                         colors: [startColor.cgColor, accent.cgColor] as CFArray,
                                         locations: [0, 0.8]) {
                ctx.saveGState()
                ctx.addPath(highlight)
                ctx.setLineWidth(6)
                ctx.setLineCap(.round)
                ctx.replacePathWithStrokedPath()
                ctx.clip()
                let p0 = CGPoint(x: sin(startAngle) * 126, y: -cos(startAngle) * 126)
                let p1 = CGPoint(x: sin(pAngle) * 126, y: -cos(pAngle) * 126)
                ctx.drawLinearGradient(gradient, start: p0, end: p1,
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                ctx.restoreGState()
            }
            ctx.setStrokeColor(accent.withAlphaComponent(0.09).cgColor)
            ctx.setLineWidth(14)
            ctx.setLineCap(.round)
            ctx.addPath(highlight)
            ctx.strokePath()
        }
        // 60 格刻度
        for index in 0...60 {
            let angle = startAngle + (endAngle - startAngle) * CGFloat(index) / 60
            let major = index % 5 == 0
            let length: CGFloat = major ? 11 : 5
            let active = progress.map { Double(index) / 60.0 <= $0 + 0.001 } ?? false
            let tickColor = active ? accent : dialTrack
            ctx.setStrokeColor(tickColor.withAlphaComponent(major ? 0.95 : 0.56).cgColor)
            ctx.setLineWidth(major ? 2.5 : 1.25)
            ctx.setLineCap(.butt)
            let direction = CGPoint(x: sin(angle), y: -cos(angle))
            ctx.move(to: CGPoint(x: direction.x * (117 - length), y: direction.y * (117 - length)))
            ctx.addLine(to: CGPoint(x: direction.x * 117, y: direction.y * 117))
            ctx.strokePath()
        }
        if let progress {
            let clamped = max(0, min(1, progress))
            let pAngle = startAngle + (endAngle - startAngle) * CGFloat(clamped)
            let marker = CGPoint(x: sin(pAngle) * 126, y: -cos(pAngle) * 126)
            ctx.setFillColor(accent.cgColor)
            ctx.fillEllipse(in: CGRect(x: marker.x - 8, y: marker.y - 8, width: 16, height: 16))
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fillEllipse(in: CGRect(x: marker.x - 4.5, y: marker.y - 4.5, width: 9, height: 9))
        }
        // 巨大加粗斜体 GPS 速度
        drawText(speedText, x: 0, baseline: 20, size: 92, weight: .black, color: speedColor,
                 anchor: .middle, italic: true, maxWidth: 176, maxHeight: 94)
        drawText("km/h", x: 0, baseline: 55, size: 21, weight: .semibold, color: accent,
                 anchor: .middle, maxWidth: 120, kern: 1)
        ctx.restoreGState()
    }

    private func drawHeader(W: CGFloat, px: CGFloat, top: CGFloat, small: Bool, needBMS: Bool) {
        let iconSide: CGFloat = small ? 23 : 32
        let centerY = top - (small ? 6 : 8)
        let iconY = centerY - iconSide / 2
        let weatherRect = CGRect(x: px, y: iconY, width: iconSide, height: iconSide)
        if let weather {
            let symbol = niuDashboardWeatherSymbolName(for: weather.condition, night: night)
            let iconColor = pale ? niuDashColor("#35658a") : (night ? niuDashColor("#edc98c") : niuDashColor("#ffae15"))
            drawSymbol(symbol, in: weatherRect, color: iconColor)
        } else {
            drawSymbol("cloud.sun", in: weatherRect, color: dim.withAlphaComponent(0.5))
        }
        let tempText = NiuDashFormatting.temperatureText(weather?.temperature) ?? NiuDashFormatting.missing
        let tempSize: CGFloat = small ? 16 : 22
        let tempX = px + iconSide + (small ? 7 : 10)
        let tempDrawn = drawText(tempText, x: tempX, baseline: top, size: tempSize, weight: .bold,
                                 color: ink, maxWidth: small ? 46 : 78, centerY: centerY)
        let end = W - px
        let parts = clockText.split(separator: " ", maxSplits: 1).map(String.init)
        let weekText = parts.first ?? ""
        let timeText = parts.count > 1 ? parts[1] : clockText
        let timeSize: CGFloat = small ? 16 : 20
        let weekSize: CGFloat = small ? 10.5 : 12.5
        let timeFont = font(size: timeSize, weight: .bold)
        let weekFont = font(size: weekSize, weight: .medium)
        let timeWidth = measure(timeText, font: timeFont).width
        let weekWidth = measure(weekText, font: weekFont).width
        let clockGap: CGFloat = small ? 3 : 5
        let clockWidth = weekWidth + clockGap + timeWidth
        let clockLeft = end - clockWidth
        let dividerX = clockLeft - (small ? 7 : 10)
        ctx.setStrokeColor(dim.withAlphaComponent(0.32).cgColor)
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: dividerX, y: centerY - timeSize * 0.65))
        ctx.addLine(to: CGPoint(x: dividerX, y: centerY + timeSize * 0.65))
        ctx.strokePath()
        drawText(weekText, x: clockLeft, baseline: top, size: weekSize, weight: .medium,
                 color: dim, anchor: .start, centerY: centerY)
        drawText(timeText, x: end, baseline: top, size: timeSize, weight: .bold,
                 color: ink, anchor: .end, centerY: centerY)
        let bmsRight = dividerX - (small ? 7 : 10)
        let bmsSize: CGFloat = small ? 12 : 17
        let bmsWidth = needBMS ? measure("BMS", font: font(size: bmsSize, weight: .bold)).width : 0
        let bmsBlock = needBMS ? bmsWidth + (small ? 11 : 15) : 0
        let arrowSide: CGFloat = small ? 17 : 24
        let arrowRight = bmsRight - bmsBlock - (needBMS ? (small ? 4 : 6) : 0)
        let arrowRect = CGRect(x: arrowRight - arrowSide, y: centerY - arrowSide / 2,
                               width: arrowSide, height: arrowSide)
        let validFix = NiuDashFormatting.hasValidFix(snapshot)
        drawSymbol("location.north.fill", in: arrowRect,
                   color: validFix ? accent : dim.withAlphaComponent(0.4))
        if needBMS {
            let dotRadius: CGFloat = small ? 3.2 : 4.2
            let dotGap: CGFloat = small ? 5 : 7
            let dotCenter = CGPoint(x: bmsRight - bmsWidth - dotGap - dotRadius, y: centerY)
            ctx.setFillColor(green.cgColor)
            ctx.fillEllipse(in: CGRect(x: dotCenter.x - dotRadius, y: dotCenter.y - dotRadius,
                                       width: dotRadius * 2, height: dotRadius * 2))
            drawText("BMS", x: bmsRight, baseline: top, size: bmsSize, weight: .bold,
                     color: ink, anchor: .end, centerY: centerY)
        }
        let condition = weather?.condition.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !condition.isEmpty {
            let condX = tempX + tempDrawn.width + (small ? 6 : 8)
            let rightLimit = arrowRight - arrowSide - 8
            let maxWidth = rightLimit - condX
            if maxWidth > 12 {
                drawText(condition, x: condX, baseline: top - 1, size: small ? 13 : 17,
                         weight: .medium, color: dim, maxWidth: maxWidth, centerY: centerY)
            }
        }
    }

    private func drawWideSideFooter(side: CGFloat, compact: Bool) {
        let offset: CGFloat = compact ? 0 : 29
        if !compact {
            drawSymbol(iconName(6), in: CGRect(x: side, y: 91, width: 21, height: 21), color: accent)
            drawSymbol(iconName(7), in: CGRect(x: side, y: 146, width: 21, height: 21), color: accent)
        }
        let x = side + offset
        let trip = NiuDashFormatting.tripKm(snapshot.distanceMeters)
        let elapsedText = NiuDashFormatting.elapsed(snapshot.elapsed)
        drawText("本次里程", x: x, baseline: 108, size: 17, weight: .medium, color: dim)
        let tripDrawn = drawText(trip, x: x + 87, baseline: 109, size: 23, weight: .bold,
                                 color: ink, maxWidth: compact ? 46 : 60)
        drawText("km", x: x + 87 + tripDrawn.width + 4, baseline: 109, size: 17, weight: .medium, color: dim)
        drawText("骑行用时", x: x, baseline: 163, size: 17, weight: .medium, color: dim)
        drawText(elapsedText, x: x + 81, baseline: 164, size: 22, weight: .semibold, color: ink,
                 maxWidth: compact ? 88 : 110)
    }

    private func drawWideHiddenFooter(W: CGFloat, px: CGFloat, compact: Bool) {
        let end = W - px
        let right = W - (compact ? 190 : 215)
        let trip = NiuDashFormatting.tripKm(snapshot.distanceMeters)
        let elapsedText = NiuDashFormatting.elapsed(snapshot.elapsed)
        drawSymbol(iconName(6), in: CGRect(x: px, y: 84, width: 21, height: 21), color: accent)
        drawText("本次里程", x: px + 30, baseline: 101, size: 18, weight: .medium, color: dim)
        let tripDrawn = drawText(trip, x: px, baseline: 162, size: 49, weight: .bold, color: ink,
                                 maxWidth: max(30, right - px - 42))
        drawText("km", x: px + tripDrawn.width + 5, baseline: 161, size: 20, weight: .medium, color: dim)
        drawSymbol(iconName(7), in: CGRect(x: right, y: 84, width: 21, height: 21), color: accent)
        drawText("骑行用时", x: right + 31, baseline: 101, size: 18, weight: .medium, color: dim)
        drawText(elapsedText, x: right, baseline: 160, size: compact ? 38 : 43, weight: .bold,
                 color: ink, maxWidth: max(30, end - right))
    }

    private func drawFooterAtBottom(W: CGFloat, H: CGFloat, px: CGFloat, small: Bool, standard: Bool) {
        let y = H - (small ? 14 : (standard ? 24 : 15))
        let lineY = H - (small ? 39 : (standard ? 65 : 47))
        let centerY = (lineY + H) / 2
        ctx.setStrokeColor(ink.withAlphaComponent(0.22).cgColor)
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: px, y: lineY))
        ctx.addLine(to: CGPoint(x: W - px, y: lineY))
        ctx.strokePath()
        let end = W - px
        let iconSide: CGFloat = small ? 15 : 21
        let labelSize: CGFloat = small ? 12 : 17
        let valueSize: CGFloat = small ? 16 : 22
        let unitSize: CGFloat = small ? 12 : 16
        let elapsedText = NiuDashFormatting.elapsed(snapshot.elapsed)
        let trip = NiuDashFormatting.tripKm(snapshot.distanceMeters)
        let elapsedMax: CGFloat = small ? 86 : 118
        let elapsedFont = fittedFont(elapsedText, size: valueSize, weight: .semibold, maxWidth: elapsedMax)
        let elapsedWidth = measure(elapsedText, font: elapsedFont).width
        let elapsedValueX = end - elapsedWidth
        let elapsedLabel = drawText("骑行用时", x: elapsedValueX - 6, baseline: y, size: labelSize,
                                    weight: .medium, color: dim, anchor: .end, centerY: centerY)
        let elapsedLabelX = elapsedValueX - 6 - elapsedLabel.width
        let elapsedIconX = elapsedLabelX - 6 - iconSide
        drawText(elapsedText, x: end, baseline: y, size: valueSize, weight: .semibold, color: ink,
                 anchor: .end, maxWidth: elapsedMax, centerY: centerY)
        drawSymbol(iconName(7), in: CGRect(x: elapsedIconX, y: centerY - iconSide / 2,
                                           width: iconSide, height: iconSide), color: accent)
        drawSymbol(iconName(6), in: CGRect(x: px, y: centerY - iconSide / 2,
                                           width: iconSide, height: iconSide), color: accent)
        let tripLabelX = px + iconSide + (small ? 6 : 9)
        let tripLabel = drawText("本次里程", x: tripLabelX, baseline: y, size: labelSize,
                                 weight: .medium, color: dim, centerY: centerY)
        let tripValueX = tripLabelX + tripLabel.width + 6
        let kmText = "km"
        let kmFont = font(size: unitSize, weight: .medium)
        let kmWidth = measure(kmText, font: kmFont).width
        let available = max(18, elapsedIconX - 10 - tripValueX - kmWidth - 4)
        let tripDrawn = drawText(trip, x: tripValueX, baseline: y, size: valueSize, weight: .semibold,
                                 color: ink, maxWidth: available, centerY: centerY)
        drawText(kmText, x: tripValueX + tripDrawn.width + 4, baseline: y, size: unitSize,
                 weight: .medium, color: dim, centerY: centerY)
    }

    private func drawDimOverlay(W: CGFloat, H: CGFloat, wide: Bool) {
        guard scene != 2 else { return }
        let topAlpha: CGFloat = pale ? (wide ? 0.24 : 0.5) : (wide ? 0.14 : 0.37)
        let bottomAlpha: CGFloat = pale ? 0.4 : 0.18
        let colors = [paper.withAlphaComponent(0).cgColor,
                      paper.withAlphaComponent(topAlpha).cgColor,
                      paper.withAlphaComponent(bottomAlpha).cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors,
                                     locations: [0, 0.48, 1]) {
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: H), options: [])
        }
    }

    func draw() {
        let W = layout.virtualWidth
        let H = layout.virtualHeight
        let wide = layout.isWide
        let small = layout.isSmall
        let square = layout.isSquare
        let standard = layout.isStandard
        let compact = wide && (layout.height < 220 || W < 715)
        drawDimOverlay(W: W, H: H, wide: wide)
        let px: CGFloat = small ? 14 : (compact ? 18 : 30)
        let top: CGFloat = small ? 24 : 37
        let rows = [2, 3, 4, 5].filter { shows($0) }
        let hasLeft = (mask & 3) != 0
        let needBMS = shows(0) && !options.cloudSoc && values.bmsFresh
        drawHeader(W: W, px: px, top: top, small: small, needBMS: needBMS)

        // On wide instruments the two cloud readings flank the dial. Keep trip
        // and elapsed time in the footer instead of filling the range column.
        if wide && options.cloudSoc {
            drawDial(cx: W / 2, cy: 149, radius: min(127, W * 0.18))
            let side = W * 0.16
            let span = min(176, side * 1.55)
            let valueSize: CGFloat = compact ? 50 : 57
            drawSymbol(iconName(0), in: CGRect(x: side - 36, y: 67, width: 25, height: 25), color: green)
            drawText(values.socIsLastKnown ? "上次" : "电量", x: side - 6, baseline: 86, size: 18, weight: .medium, color: dim)
            drawPercentCentered(value: socText, centerX: side, baseline: 150,
                                valueSize: valueSize, unitSize: 25, color: green, maxWidth: span)
            drawChargeBar(x: side - span / 2, y: 166, width: span, height: 8)
            let right = W - side
            drawSymbol(iconName(1), in: CGRect(x: right - 51, y: 67, width: 25, height: 25), color: accent)
            drawText("预计续航", x: right - 21, baseline: 86, size: 18, weight: .medium, color: dim)
            drawValueUnitCentered(value: rangeText, unit: "km", centerX: right, baseline: 150,
                                  valueSize: valueSize, unitSize: 22, valueColor: ink, unitColor: dim,
                                  maxWidth: span)
            drawFooterAtBottom(W: W, H: H, px: px, small: false, standard: false)
            return
        }

        if wide {
            let radius = mask != 0 ? min(127, W * 0.18) : min(145, W * 0.19)
            drawDial(cx: W / 2, cy: mask != 0 ? 149 : 162, radius: radius)
            let left = px
            let barWidth: CGFloat = compact ? 161 : 184
            if shows(0) {
                let y: CGFloat = shows(1) ? 110 : 128
                drawSymbol(iconName(0), in: CGRect(x: left, y: y - 35, width: 38, height: 38), color: green)
                let socX = left + 49
                let valueMax = max(36, barWidth - 49 - 26)
                let socSize: CGFloat = 57
                let socFont = fittedFont(socText, size: socSize, weight: .heavy, maxWidth: valueMax)
                let socWidth = measure(socText, font: socFont).width
                drawText(socText, x: socX, baseline: y, size: socSize, weight: .heavy,
                         color: green, maxWidth: valueMax)
                drawText("%", x: socX + socWidth + 2, baseline: y - 1, size: 29, weight: .bold, color: green)
                drawChargeBar(x: left, y: y + 12, width: barWidth, height: 9)
            }
            if shows(1) {
                let y: CGFloat = shows(0) ? 188 : 147
                drawText("预计续航", x: left, baseline: y - 4, size: 18, weight: .medium, color: dim)
                let valueX = left + (compact ? 133 : 152)
                let labelWidth = measure("预计续航", font: font(size: 18, weight: .medium)).width
                let maxWidth = max(30, valueX - (left + labelWidth + 5))
                drawText(rangeText, x: valueX, baseline: y, size: compact ? 32 : 37,
                         weight: .bold, color: ink, anchor: .end, maxWidth: maxWidth)
                drawText("km", x: valueX + (compact ? 6 : 7), baseline: y, size: 18,
                         weight: .semibold, color: dim, maxWidth: max(16, W / 2 - radius - valueX - 8))
            }
            if !rows.isEmpty {
                let count = rows.count
                for (position, bit) in rows.enumerated() {
                    let y = 137 + (CGFloat(position) - CGFloat(count - 1) / 2) * (count == 4 ? 39 : 47)
                    if !compact {
                        drawSymbol(iconName(bit), in: CGRect(x: W - 252, y: y - 17, width: 21, height: 21),
                                   color: accent)
                    }
                    let labelX = W - (compact ? 196 : 224)
                    let valueRightX = W - (compact ? 73 : 89)
                    let unitX = W - (compact ? 67 : 80)
                    let label = NiuDashFormatting.projectedMetricLabels[bit]
                    let labelSize: CGFloat = compact ? 16 : 17
                    let labelWidth = measure(label, font: font(size: labelSize, weight: .medium)).width
                    drawText(label, x: labelX, baseline: y, size: labelSize, weight: .medium, color: dim)
                    let valueMax = max(20, valueRightX - (labelX + labelWidth + 5))
                    drawText(valueTexts[bit], x: valueRightX, baseline: y, size: compact ? 24 : 27,
                             weight: .bold, color: ink, anchor: .end, maxWidth: valueMax)
                    drawText(NiuDashFormatting.metricUnits[bit], x: unitX, baseline: y, size: 16,
                             weight: .medium, color: dim, maxWidth: max(18, W - left - unitX))
                }
            }
            if mask != 0 && (rows.isEmpty || !hasLeft) {
                let side = hasLeft ? W - (compact ? 194 : 246) : left
                drawWideSideFooter(side: side, compact: compact)
            } else if mask == 0 {
                drawWideHiddenFooter(W: W, px: px, compact: compact)
            } else {
                drawFooterAtBottom(W: W, H: H, px: px, small: false, standard: false)
            }
            return
        }

        if standard || square {
            let count = rows.count
            let split = shows(0) && shows(1)
            let mid = W / 2
            let radius: CGFloat
            if square {
                radius = count > 0 ? (hasLeft ? 89 : 119) : (hasLeft ? 116 : 145)
            } else if options.cloudSoc {
                radius = min(172, W * 0.20)
            } else {
                radius = count > 0 ? (hasLeft ? W * 0.203 : 154) : (hasLeft ? W * 0.22 : 202)
            }
            let cy: CGFloat
            if square {
                cy = hasLeft ? (count > 0 ? 134 : 164) : (count > 0 ? 161 : 186)
            } else {
                cy = count > 0 ? 178 : 220
            }
            drawDial(cx: mid, cy: cy, radius: radius)
            if square {
                let y: CGFloat = count > 0 ? 215 : 267
                if shows(0) {
                    let x: CGFloat = split ? 20 : mid - 64
                    drawSymbol(iconName(0), in: CGRect(x: x, y: y - 24, width: 27, height: 27), color: green)
                    let socX = x + 35
                    let valueMax: CGFloat = split ? 44 : 62
                    let socSize: CGFloat = 35
                    let socFont = fittedFont(socText, size: socSize, weight: .heavy, maxWidth: valueMax)
                    let socWidth = measure(socText, font: socFont).width
                    drawText(socText, x: socX, baseline: y, size: socSize, weight: .heavy,
                             color: green, maxWidth: valueMax)
                    drawText("%", x: socX + socWidth + 2, baseline: y, size: 20, weight: .bold, color: green)
                    drawChargeBar(x: x, y: y + 7, width: 125, height: 6)
                }
                if shows(1) {
                    let x: CGFloat = split ? 190 : mid - 69
                    drawText("预计续航", x: x, baseline: y, size: 13, weight: .medium, color: dim)
                    let labelWidth = measure("预计续航", font: font(size: 13, weight: .medium)).width
                    let valueRight = x + 112
                    drawText(rangeText, x: valueRight, baseline: y + 2, size: 28, weight: .bold,
                             color: ink, anchor: .end, maxWidth: max(20, valueRight - (x + labelWidth + 4)))
                    drawText("km", x: x + 117, baseline: y + 1, size: 15, weight: .medium, color: dim,
                             maxWidth: max(16, W - px - (x + 117)))
                }
            } else {
                let side = W * 0.15
                let cySide: CGFloat = count > 0 ? 154 : 202
                if shows(0) {
                    drawSymbol(iconName(0), in: CGRect(x: side - 38, y: cySide - 71, width: 24, height: 24),
                               color: green)
                    drawText(values.socIsLastKnown ? "上次" : "电量", x: side - 6, baseline: cySide - 52, size: 20, weight: .medium, color: dim)
                    drawPercentCentered(value: socText, centerX: side, baseline: cySide + 33,
                                        valueSize: 63, unitSize: 30, color: green, maxWidth: side * 1.42)
                    drawChargeBar(x: side - 72, y: cySide + 52, width: 144, height: 9)
                }
                if shows(1) {
                    let x = W - side
                    drawSymbol(iconName(1), in: CGRect(x: x - 53, y: cySide - 71, width: 25, height: 25),
                               color: accent)
                    drawText("预计续航", x: x - 23, baseline: cySide - 52, size: 20,
                             weight: .medium, color: dim)
                    drawText(rangeText, x: x, baseline: cySide + 33, size: 58, weight: .bold,
                             color: ink, anchor: .middle, maxWidth: max(40, side * 1.5))
                    drawText("km", x: x, baseline: cySide + 78, size: 21, weight: .semibold,
                             color: dim, anchor: .middle)
                }
            }
            if count > 0 {
                let padding: CGFloat = square ? 8 : 18
                let area = W - 2 * padding
                let extra: CGFloat = (count > 1 && rows[0] == 2) ? (square ? 15 : 23) : 0
                let step = (area - extra) / CGFloat(count)
                let y: CGFloat = square ? H - 87 : 288
                let bandTop = y - (square ? 18 : 25)
                let bandHeight: CGFloat = square ? 64 : 92
                if scene != 2 {
                    ctx.setFillColor(paper.withAlphaComponent(0.63).cgColor)
                    ctx.fill(CGRect(x: 0, y: bandTop, width: W, height: bandHeight))
                }
                for (position, bit) in rows.enumerated() {
                    let x = padding + CGFloat(position) * step + (position > 0 ? extra : 0)
                    let center = x + (step + (position == 0 ? extra : 0)) / 2
                    if position > 0 {
                        ctx.setStrokeColor(ink.withAlphaComponent(0.2).cgColor)
                        ctx.setLineWidth(1)
                        ctx.move(to: CGPoint(x: x, y: y - 10))
                        ctx.addLine(to: CGPoint(x: x, y: y - 10 + (square ? 40 : 62)))
                        ctx.strokePath()
                    }
                    let labelSize: CGFloat = square ? 13 : 18
                    drawText(NiuDashFormatting.projectedMetricLabels[bit], x: center, baseline: y,
                             size: labelSize, weight: .medium, color: dim, anchor: .middle,
                             maxWidth: max(20, step - 6))
                    drawValueUnitCentered(value: valueTexts[bit], unit: NiuDashFormatting.metricUnits[bit],
                                          centerX: center, baseline: y + (square ? 26 : 41),
                                          valueSize: square ? 19 : 32, unitSize: square ? 11.5 : 17,
                                          valueColor: ink, unitColor: dim, maxWidth: max(24, step - 8))
                }
            }
            drawFooterAtBottom(W: W, H: H, px: px, small: small, standard: standard)
            return
        }

        // 小屏非方形（如蓝牙 345×255）：左侧速度表，右侧电量/续航，下方横向诊断
        let count = rows.count
        let tight = small && count > 0
        let dialCX: CGFloat = hasLeft ? 86 : 172.5
        let dialCY: CGFloat = tight ? 120 : 146
        let dialRadius: CGFloat = tight ? 76 : (hasLeft ? 81 : 103)
        drawDial(cx: dialCX, cy: dialCY, radius: dialRadius)
        let left: CGFloat = 180
        let barWidth: CGFloat = 147
        if shows(0) {
            let y: CGFloat = shows(1) ? (tight ? 82 : 102) : (tight ? 109 : 130)
            drawSymbol(iconName(0), in: CGRect(x: left, y: y - 27, width: 29, height: 29), color: green)
            let socX = left + 37
            let socSize: CGFloat = 40
            let valueMax: CGFloat = 42
            let socFont = fittedFont(socText, size: socSize, weight: .heavy, maxWidth: valueMax)
            let socWidth = measure(socText, font: socFont).width
            drawText(socText, x: socX, baseline: y, size: socSize, weight: .heavy,
                     color: green, maxWidth: valueMax)
            drawText("%", x: socX + socWidth + 2, baseline: y - 1, size: 21, weight: .bold, color: green)
            drawChargeBar(x: left, y: y + 9, width: barWidth, height: 7)
        }
        if shows(1) {
            let y: CGFloat = shows(0) ? (tight ? 146 : 176) : (tight ? 112 : 142)
            drawText("预计续航", x: left, baseline: y - 3, size: 13, weight: .medium, color: dim)
            let labelWidth = measure("预计续航", font: font(size: 13, weight: .medium)).width
            let valueRight = left + 114
            drawText(rangeText, x: valueRight, baseline: y, size: 27, weight: .bold,
                     color: ink, anchor: .end, maxWidth: max(20, valueRight - (left + labelWidth + 4)))
            drawText("km", x: left + 119, baseline: y, size: 14, weight: .semibold, color: dim,
                     maxWidth: max(16, W - px - (left + 119)))
        }
        if count > 0 {
            let spread: [CGFloat]? = count == 4 ? [54, 142, 220, 297] : nil
            var centers: [CGFloat] = []
            for index in 0..<count {
                centers.append(spread.map { $0[index] } ?? (9 + (CGFloat(index) + 0.5) * 327 / CGFloat(count)))
            }
            for (position, bit) in rows.enumerated() {
                let x = centers[position]
                drawText(NiuDashFormatting.projectedMetricLabels[bit], x: x, baseline: 181, size: 12,
                         weight: .medium, color: dim, anchor: .middle, maxWidth: 76)
                var cellWidth: CGFloat = 327 / CGFloat(count) - 6
                if spread != nil {
                    if position == 0 { cellWidth = 78 }
                    else if position == 1 { cellWidth = 68 }
                    else { cellWidth = 68 }
                }
                drawValueUnitCentered(value: valueTexts[bit], unit: NiuDashFormatting.metricUnits[bit],
                                      centerX: x, baseline: 205, valueSize: 19, unitSize: 11.5,
                                      valueColor: ink, unitColor: dim, maxWidth: cellWidth)
                if position > 0 {
                    let dividerX: CGFloat
                    if let spread {
                        dividerX = [0, 101, 180, 260][position]
                    } else {
                        dividerX = x - 163.5 / CGFloat(count)
                    }
                    ctx.setStrokeColor(ink.withAlphaComponent(0.22).cgColor)
                    ctx.setLineWidth(1)
                    ctx.move(to: CGPoint(x: dividerX, y: 174))
                    ctx.addLine(to: CGPoint(x: dividerX, y: 205))
                    ctx.strokePath()
                }
            }
        }
        drawFooterAtBottom(W: W, H: H, px: px, small: true, standard: false)
    }
}

// MARK: - 独立来源协调器

final class NiuIndependentCoordinator: NSObject, CLLocationManagerDelegate {
    enum OutputChannel: Equatable {
        case wifi
        case ble
        case preview
    }

    let producer: NiuIndependentSourceProducer
    private(set) var activeMode: NiuProjectionSourceMode = .carPlay
    private(set) var channel: OutputChannel = .preview
    private var generation = UUID()
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onStatus: ((String) -> Void)?
    var onPreview: ((UIImage?, String) -> Void)?
    private(set) var latestPreviewImage: UIImage?
    var clock: () -> TimeInterval = { Date().timeIntervalSince1970 }

    override init() {
        producer = NiuIndependentSourceProducer()
        super.init()
        producer.onFrame = { [weak self] buffer in self?.handleFrame(buffer) }
        producer.onPreviewImage = { [weak self] image, status in self?.handlePreview(image, status) }
        producer.onStatus = { [weak self] status in self?.handleStatus(status) }
    }

    var isRunningIndependent: Bool { activeMode.isIndependent && producer.isRunning }
    var isCastingIndependent: Bool {
        isRunningIndependent && (channel == .wifi || channel == .ble)
    }
    var isPreviewOnly: Bool { isRunningIndependent && channel == .preview }
    var currentStatus: String { producer.statusText }

    func latestFrame() -> CVPixelBuffer? { producer.latestFrame() }

    /// Local-only preview for the visible map/dashboard detail page. It never
    /// arranges transport, vehicle setup, TCP output, background location or audio.
    @discardableResult
    func startPreview(mode: NiuProjectionSourceMode, targetSize: CGSize) -> Bool {
        guard NiuPreviewPolicy.supportsLocalPreview(mode) else { return false }
        if isCastingIndependent { return activeMode == mode }
        if isPreviewOnly, activeMode == mode {
            if producer.isPreviewSuspended { producer.resumePreview() }
            return true
        }
        stop()
        activeMode = mode
        channel = .preview
        generation = UUID()
        producer.start(mode: mode, targetSize: targetSize)
        producer.setProjectionBackgroundEnabled(false)
        return true
    }

    func stopPreviewIfActive() {
        guard isPreviewOnly else { return }
        stop()
    }

    @discardableResult
    func suspendPreviewForBackground() -> Bool {
        guard isPreviewOnly else { return false }
        producer.suspendPreview()
        return true
    }

    @discardableResult
    func resumePreviewForForeground() -> Bool {
        guard isPreviewOnly, producer.isPreviewSuspended else { return false }
        producer.resumePreview()
        return true
    }

    /// Detach WiFi/BLE output on stop/failure/disconnect. While the detail page
    /// stays visible, the same producer keeps running as local preview with its
    /// route/weather/tracker/navigation intact.
    @discardableResult
    func detachOutput(keepPreview: Bool) -> Bool {
        guard activeMode == .liveMap || activeMode == .rideDashboard, producer.isRunning else {
            stop()
            return false
        }
        guard keepPreview else { stop(); return false }
        if channel == .wifi || channel == .ble {
            channel = .preview
            generation = UUID()
            producer.setProjectionBackgroundEnabled(false)
            onFrame = nil
        }
        return isPreviewOnly
    }

    /// 只启动来源并推送真实帧；不会自行开启 CarPlay 或 BLE 授权。
    @discardableResult
    func start(mode: NiuProjectionSourceMode, channel: OutputChannel, targetSize: CGSize,
               wifiConfiguration: NiuBroadcastWifiConfiguration? = nil) -> Bool {
        guard mode.isIndependent else {
            stop()
            return false
        }
        if channel != .preview, isPreviewOnly, activeMode == mode, producer.isRunning {
            // Promote the same live preview producer without losing route,
            // weather, tracker or navigation state.
            self.channel = channel
            generation = UUID()
            if producer.isPreviewSuspended { producer.resumePreview() }
            producer.updateTargetSize(targetSize)
            producer.setProjectionBackgroundEnabled(false)
            return true
        }
        stop()
        activeMode = mode
        self.channel = channel
        let token = UUID()
        generation = token
        if mode == .phoneScreen {
            guard let defaults = NiuBroadcastSharedStore.ensureSharedDefaults() else {
                handleStatus("无法访问 App Group 共享容器：请使用包含 App Groups 授权的签名安装，并先打开一次 App。")
                handlePreview(nil, "无法访问 App Group 共享容器：请使用包含 App Groups 授权的签名安装，并先打开一次 App。")
                return false
            }
            _ = NiuBroadcastSharedStore.rotateSession(defaults: defaults)
            if let wifiConfiguration {
                NiuBroadcastSharedStore.save(configuration: wifiConfiguration, defaults: defaults)
            } else {
                defaults.removeObject(forKey: NiuBroadcastSharedStore.configKey)
            }
            NiuBroadcastSharedStore.save(status: NiuBroadcastStatus(state: "waiting",
                message: "等待在系统屏幕直播中选择 CarWithin", updatedAt: clock(), frames: 0), defaults: defaults)
        }
        producer.start(mode: mode, targetSize: targetSize)
        return true
    }

    func stop(reason: String? = nil) {
        generation = UUID()
        let wasPhoneScreen = activeMode == .phoneScreen && producer.isRunning
        let wasIndependent = activeMode.isIndependent
        activeMode = .carPlay
        channel = .preview
        if wasPhoneScreen, let defaults = NiuBroadcastSharedStore.sharedDefaults() {
            // 显式停止：通知扩展结束并撤销旧配置/端口，返回后不自动恢复旧直播。
            NiuBroadcastSharedStore.requestStop(defaults: defaults)
            defaults.removeObject(forKey: NiuBroadcastSharedStore.statusKey)
        }
        producer.setProjectionBackgroundEnabled(false)
        producer.stop()
        if let reason, wasIndependent {
            handleStatus(reason)
            handlePreview(nil, reason)
        } else if wasIndependent {
            handleStatus("独立投屏已停止")
            handlePreview(nil, "独立投屏已停止")
        }
    }

    /// BLE 画面请求由控制器按需调用；只在独立来源运行且帧仍新鲜时返回真实帧。
    func freshFrameForBLE(maxAge: TimeInterval = 3.0) -> CVPixelBuffer? {
        guard isRunningIndependent, producer.hasFreshFrame(now: clock(), maxAge: maxAge) else { return nil }
        return producer.latestFrame()
    }

    private func handleFrame(_ buffer: CVPixelBuffer) {
        let token = generation
        guard activeMode.isIndependent, producer.isRunning,
              channel == .wifi || channel == .ble else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == token, self.activeMode.isIndependent else { return }
            self.onFrame?(buffer)
        }
    }

    private func handlePreview(_ image: UIImage?, _ status: String) {
        let token = generation
        latestPreviewImage = image
        DispatchQueue.main.async { [weak self] in
            // Old-session callbacks must not overwrite a stopped/new session's preview.
            guard let self, self.generation == token else { return }
            self.onPreview?(image, status)
        }
    }

    private func handleStatus(_ status: String) {
        let token = generation
        DispatchQueue.main.async { [weak self] in
            // Include stop()/stop(reason:) messages: they capture the new token.
            guard let self, self.generation == token else { return }
            self.onStatus?(status)
        }
    }
}

// MARK: - 来源帧生产者（定位、地图、仪表、整屏回环）

private struct NiuNavigationHUDModel: Equatable {
    let speedText: String
    let symbolName: String
    let distanceText: String?
    let instructionText: String
    let isWarning: Bool
    let progressFraction: Double
    let pillText: String
    let isDark: Bool
    let etaArrivalText: String?
    let etaMinutesText: String?
    let etaDistanceText: String?
    let weatherSymbolName: String?
    let weatherTemperature: String?
}

private struct NiuNavigationModelSignature: Equatable {
    let latitude: Double
    let longitude: Double
    let fixTimestamp: TimeInterval
    let displaySpeed: String
    let hasFix: Bool
    let signalLost: Bool
    let minute: Int
    let isDark: Bool
    let routeRevision: Int
    let replanMessage: String?
    let offRouteLimit: Double
    let weatherSymbolName: String?
    let weatherTemperature: String?
    let etaMinutes: Int?
    let etaDeadline: TimeInterval?
    let etaRemainingMeters: Double?
}

private enum NiuAppleDisplayedMapKind: Equatable {
    case none
    case basemap
    case cachedBasemap
    case schematic
}

/// Raw MapKit cartography only. Routes and markers are drawn separately.
/// Never populated from schematics or AMap; reused via the snapshot's own `point(for:)`.
private struct NiuAppleRawSnapshotCache {
    let snapshot: MKMapSnapshotter.Snapshot
    let capturedAt: TimeInterval
    let requestLatitude: Double
    let requestLongitude: Double
    let routeRevision: Int
    let selectedRouteIndex: Int
    let provider: NiuRouteProvider
    let isDark: Bool
    let size: CGSize
    let isFollowing: Bool
    let zoomStep: Int
    let heading: Double
}

private func niuWeatherSymbolName(for condition: String) -> String {
    let text = condition.lowercased()
    if text.contains("雷") || text.contains("thunder") || text.contains("storm") { return "cloud.bolt.rain.fill" }
    if text.contains("雨") || text.contains("rain") || text.contains("shower") { return "cloud.rain.fill" }
    if text.contains("雪") || text.contains("snow") || text.contains("sleet") { return "cloud.snow.fill" }
    if text.contains("雾") || text.contains("霾") || text.contains("fog") || text.contains("haze") ||
        text.contains("沙") || text.contains("尘") || text.contains("dust") { return "cloud.fog.fill" }
    if text.contains("风") || text.contains("wind") { return "wind" }
    if text.contains("云") || text.contains("阴") || text.contains("cloud") || text.contains("overcast") {
        return "cloud.fill"
    }
    if text.contains("晴") || text.contains("sun") || text.contains("clear") { return "sun.max.fill" }
    return "thermometer"
}

private func niuWeatherTemperatureText(_ raw: String) -> String? {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return nil }
    if value.contains("°") || value.contains("℃") || value.uppercased().hasSuffix("C") { return value }
    return "\(value)°C"
}

private struct NiuNavigationProgressKey: Equatable {
    let latitude: Double
    let longitude: Double
    let routeRevision: Int
}

private struct NiuAmapBasemap {
    let image: UIImage
    let zoom: Int
    let originWorldX: Double
    let originWorldY: Double
    let width: Double
    let height: Double
    let scaleX: Double
    let scaleY: Double
    let following: Bool
}

private struct NiuAmapBasemapRequestPlan {
    let following: Bool
    let zoom: Int
    let centerGcj02: NiuGeoPoint
    let requestWidth: Int
    let requestHeight: Int
    let originWorldX: Double
    let originWorldY: Double
    let scaleX: Double
    let scaleY: Double
}

struct NiuIndependentRouteSummary: Equatable {
    let destinationName: String?
    let remainingKm: String
    let remainingMinutes: String
    let arrivalTime: String
    let warning: String?
}

struct NiuRouteOptionCard: Equatable {
    let index: Int
    let title: String
    let durationText: String
    let distanceText: String
    let arrivalText: String
    let viaText: String
    let badgeText: String?
    let notes: String?
    let isSelected: Bool
}

private struct NiuWeatherRequestSlot {
    var report: NiuOpenMeteoWeather?
    var fetchedAt: TimeInterval = -.infinity
    var fetchedLatitude: Double = .nan
    var fetchedLongitude: Double = .nan
    var nextAttemptAt: TimeInterval = 0
    var failures = 0
    var inFlight = false
    var generation = 0
    var task: URLSessionDataTask?
    var status: String?
}

private struct NiuOpenMeteoClientError: Error {
    let message: String
}

private final class NiuOpenMeteoHTTPClient: NSObject, URLSessionDataDelegate {
    func fetch(_ url: URL, timeout: TimeInterval = 8,
               maximumBytes: Int = NiuOpenMeteoWeather.maximumResponseBytes,
               completion: @escaping (Result<Data, NiuOpenMeteoClientError>) -> Void) -> URLSessionDataTask? {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == NiuOpenMeteoWeather.host,
              (url.port == nil || url.port == 443) else {
            completion(.failure(NiuOpenMeteoClientError(message: "Open-Meteo 地址无效")))
            return nil
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 3
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let task = session.dataTask(with: request) { data, response, error in
            session.finishTasksAndInvalidate()
            DispatchQueue.main.async {
                if let error {
                    let message: String
                    if (error as NSError).code == NSURLErrorCancelled {
                        message = "Open-Meteo 请求已取消"
                    } else if (error as NSError).code == NSURLErrorTimedOut {
                        message = "Open-Meteo 请求超时，请检查网络后重试"
                    } else {
                        message = "Open-Meteo 天气请求失败，请检查网络后重试"
                    }
                    completion(.failure(NiuOpenMeteoClientError(message: message)))
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    completion(.failure(NiuOpenMeteoClientError(message: "Open-Meteo 未返回 HTTP 响应")))
                    return
                }
                if (300..<400).contains(http.statusCode) {
                    completion(.failure(NiuOpenMeteoClientError(message: "Open-Meteo 返回重定向，已拒绝")))
                    return
                }
                guard (200..<300).contains(http.statusCode) else {
                    completion(.failure(NiuOpenMeteoClientError(message: "Open-Meteo 天气服务暂不可用（HTTP \(http.statusCode)）")))
                    return
                }
                guard let data, !data.isEmpty, data.count <= maximumBytes else {
                    completion(.failure(NiuOpenMeteoClientError(message: "Open-Meteo 天气响应无效")))
                    return
                }
                completion(.success(data))
            }
        }
        task.resume()
        return task
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class NiuAmapHTTPClient: NSObject, URLSessionDataDelegate {
    private var session: URLSession?

    override init() {
        super.init()
    }

    func fetch(_ url: URL, timeout: TimeInterval = 12,
               maximumBytes: Int = NiuAmapWeb.maximumResponseBytes,
               completion: @escaping (Result<Data, NiuAmapWebError>) -> Void) -> URLSessionDataTask {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 3
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        let activeSession = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        session = activeSession
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        let task = activeSession.dataTask(with: request) { data, response, error in
            activeSession.finishTasksAndInvalidate()
            DispatchQueue.main.async {
                _ = activeSession
                if let error, (error as NSError).code == NSURLErrorCancelled {
                    completion(.failure(.requestFailed))
                    return
                }
                guard error == nil,
                      let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      let data, !data.isEmpty, data.count <= maximumBytes else {
                    completion(.failure(.requestFailed))
                    return
                }
                completion(.success(data))
            }
        }
        task.resume()
        return task
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class NiuIndependentSourceProducer: NSObject, CLLocationManagerDelegate {
    private let lock = NSLock()
    private let renderQueue = DispatchQueue(label: "CarWithin.niu.independent.render", qos: .userInitiated)
    private lazy var foregroundCIContext = CIContext(options: [.cacheIntermediates: false])
    private lazy var backgroundCIContext = CIContext(options: [.useSoftwareRenderer: true,
                                                             .cacheIntermediates: false])
    private var latestBuffer: CVPixelBuffer?
    private var latestBufferAt: TimeInterval = 0
    private var generation = UUID()
    private var mode: NiuProjectionSourceMode = .carPlay
    private var targetSize = CGSize(width: 345, height: 255)
    private var running = false

    private let locationManager = CLLocationManager()
    private let rideTracker = NiuRideTracker()
    private var latestLocation: CLLocation?
    // In-memory only. Do not feed a cached point into route planning, voice, ETA, or mileage.
    private var lastMapLocation: CLLocation?
    private var showingLastMapPosition = false
    private var mapDisplayLocation: CLLocation? {
        guard locationAuthorized else { return nil }
        if let latestLocation, NiuMapLocationPolicy.usable(
            age: clock() - latestLocation.timestamp.timeIntervalSince1970,
            accuracy: latestLocation.horizontalAccuracy, cached: true) { return latestLocation }
        guard let cached = lastMapLocation, NiuMapLocationPolicy.usable(
            age: clock() - cached.timestamp.timeIntervalSince1970,
            accuracy: cached.horizontalAccuracy, cached: true) else { return nil }
        return cached
    }

    private func prepareMapLocation() {
        locationManager.distanceFilter = mode == .liveMap ? kCLDistanceFilterNone : 2
        guard mode == .liveMap, mapDisplayLocation == nil, let cached = locationManager.location,
              CLLocationCoordinate2DIsValid(cached.coordinate),
              NiuMapLocationPolicy.usable(age: clock() - cached.timestamp.timeIntervalSince1970,
                                          accuracy: cached.horizontalAccuracy, cached: true) else { return }
        lastMapLocation = cached
    }
    private var locationAuthorized = false
    private var mapTimer: DispatchSourceTimer?
    private var dashboardTimer: DispatchSourceTimer?
    private var dashboardRefreshScheduled = false
    private var lastDashValues: NiuDashValues?
    private var snapshotInFlight = false
    private var activeSnapshotter: MKMapSnapshotter?
    private var mapRequestGeneration = 0
    private var mapBackoff: TimeInterval = 0
    private var nextMapAttemptAt: TimeInterval = 0
    private var lastSnapshotLocation: CLLocation?
    private var lastSnapshotWasRoute = false
    private var lastSnapshotBuffer: CVPixelBuffer?
    private var appleSnapshotStartedAt: TimeInterval?
    private var appleSnapshotRequestLocation: CLLocation?
    private var appleSnapshotActiveTimeout: TimeInterval?
    private var appleForegroundFreshSnapshotPending = false
    private var appleDisplayedKind: NiuAppleDisplayedMapKind = .none
    private var appleSchematicReason: NiuAppleSchematicReason?
    private var lastAppleSchematicSignature: NiuNavigationModelSignature?
    private var lastAppleSchematicRenderAt: TimeInterval = 0
    private var appleCachedRawSnapshot: NiuAppleRawSnapshotCache?
    var onAppleMapDiagnostic: ((String) -> Void)?
    private var lastCachedBasemapRenderLocation: CLLocation?
    private var appInBackground = false
    private var pendingExplicitMapRefresh = false
    private var routeOptions: [NiuRouteOption] = []
    private var selectedRouteIndex = 0
    private var routeNavigationGeometry: NiuRouteGeometry?
    private var routeGeometryRevision = 0
    private var routeServiceProvider = NiuRouteProviderSettings.provider()
    private var authorizedMotorPlate: String?
    var hasAuthorizedMotorPlate: Bool { authorizedMotorPlate != nil }

    func authorizeMotorPlate(_ raw: String?, consent: Bool) {
        let next = NiuAmapWeb.motorPlate(raw, mode: amapVehicleMode,
            consent: consent && routeServiceProvider == .amap && amapConsent)
        guard next != authorizedMotorPlate else { return }
        authorizedMotorPlate = next
        routingConfigGeneration += 1
        if destination != nil || routeInFlight {
            clearDestination()
            publishStatus("号牌授权已更改，请重新选择目的地。")
        } else {
            _ = cancelDestinationRequests()
        }
    }

    private var amapVehicleMode = NiuRouteProviderSettings.amapVehicle()
    private var amapConsent = NiuRouteProviderSettings.amapConsent()
    private var mapWeatherEnabled = NiuRouteProviderSettings.mapWeatherEnabled()
    private var dashboardWeatherEnabled = false
    private var mapAppearanceMode = NiuMapAppearanceSettings.mode()
    private var amapKey = ""
    private var routingConfigGeneration = 0
    private var etaEstimator = NiuRouteEtaEstimator()
    private var navigationEtaAnchor: NiuNavigationEtaAnchor?
    private var projectionBackgroundRequested = false
    private var previewSuspended = false
    private var destinationArea: String?
    private var activeAmapSearchTask: URLSessionDataTask?
    private var activeAmapDirectionsTask: URLSessionDataTask?
    private let amapClient = NiuAmapHTTPClient()
    private var rerouteInFlight = false
    private var rerouteGeneration = 0
    private var activeRerouteDirections: MKDirections?
    private var activeRerouteAmapTask: URLSessionDataTask?
    private var offRouteReplanThreshold = NiuOffRouteReplanThreshold.load()
    private var offRouteReplanState = NiuOffRouteReplanState()
    private var replanStatusMessage: String?
    private let openMeteoClient = NiuOpenMeteoHTTPClient()
    private var mapWeatherSlot = NiuWeatherRequestSlot()
    private var dashboardWeatherSlot = NiuWeatherRequestSlot()
    private var weatherGPSFix: NiuWeatherFix?
    private var weatherNetworkFix: NiuWeatherFix?
    private var amapBasemap: NiuAmapBasemap?
    private var amapBasemapNightImage: UIImage?
    private var amapStandardUntil: TimeInterval = 0
    private var amapBasemapTask: URLSessionDataTask?
    private var amapBasemapInFlight = false
    private var amapBasemapGeneration = 0
    private var amapBasemapLastAttemptAt: TimeInterval = -.infinity
    private var amapBasemapRetryAfter: TimeInterval = 0
    private var amapBasemapBackoff: TimeInterval = 0
    private var amapBasemapFallbackActive = false
    private let amapBasemapMinimumInterval: TimeInterval = 5
    private var lastAmapRenderHeading: Double?
    private var lastAmapRenderUsedBasemap = false
    private var cachedNavigationProgressKey: NiuNavigationProgressKey?
    private var cachedNavigationProgress: NiuRouteProgress?
    private let speechSynthesizer = AVSpeechSynthesizer()
    private var lastVoiceAnnouncementToken: String?
    private(set) var isVoiceGuidanceEnabled = NiuVoiceGuidanceSettings.isEnabled()
    private(set) var recentsRevision = 0
    private(set) var isNavigationFollowing = false
    private var lastNavigationHeadingDegrees: Double?
    private var lastNavigationBaseImage: UIImage?
    private var lastInfoBoxBaseImage: UIImage?
    private var lastNavigationHUDModel: NiuNavigationHUDModel?
    private var lastNavigationModelSignature: NiuNavigationModelSignature?
    private var lastReuseStatusKey: String?
    private var mapInfoBoxTransparencyPercent = NiuMapInfoBoxSettings.transparencyPercent()
    private(set) var showMapSpeed = NiuMapInfoBoxSettings.showSpeed()

    func setShowMapSpeed(_ enabled: Bool) {
        guard showMapSpeed != enabled else { return }
        showMapSpeed = enabled
        NiuMapInfoBoxSettings.setShowSpeed(enabled)
        redrawCurrentMapInfoBoxes()
    }

    private(set) var mapZoomStep = 0
    private var mapZoomFactor: Double { pow(2.0, Double(mapZoomStep)) }

    func setMapZoom(_ step: Int) {
        let value = min(2, max(-2, step))
        guard mapZoomStep != value else { return }
        mapZoomStep = value
        guard isRunning, mode == .liveMap else { return }
        let lastAttempt = amapBasemapLastAttemptAt
        let retryAfter = amapBasemapRetryAfter
        let backoff = amapBasemapBackoff
        invalidateMapSnapshotForExplicitRefresh()
        amapBasemapLastAttemptAt = lastAttempt
        amapBasemapRetryAfter = retryAfter
        amapBasemapBackoff = backoff
        requestImmediateMapRefresh()
    }

    private var mapWeatherOffsetKey = "niu.map.weatherLeft.default"
    private(set) var weatherLeftPx = 0
    private(set) var weatherDownPx = 0
    static let maxWeatherLeftPx = 240

    func configureWeatherOffset(scope: String, initial: Int) {
        mapWeatherOffsetKey = "niu.map.weatherLeft." + scope
        let value = UserDefaults.standard.object(forKey: mapWeatherOffsetKey) as? Int ?? 0
        let down = UserDefaults.standard.object(forKey: mapWeatherOffsetKey + ".down") as? Int ?? initial
        weatherDownPx = min(240, max(-240, down))
        weatherLeftPx = min(Self.maxWeatherLeftPx, max(0, value))
    }

    func setWeatherDownPx(_ value: Int) {
        let px = min(240, max(-240, value))
        guard px != weatherDownPx else { return }
        weatherDownPx = px
        UserDefaults.standard.set(px, forKey: mapWeatherOffsetKey + ".down")
        redrawCurrentMapInfoBoxes()
    }

    func setWeatherLeftPx(_ value: Int) {
        let px = min(Self.maxWeatherLeftPx, max(0, value))
        guard px != weatherLeftPx else { return }
        weatherLeftPx = px
        UserDefaults.standard.set(px, forKey: mapWeatherOffsetKey)
        redrawCurrentMapInfoBoxes()
    }
    private var mapInterfaceStyle: UIUserInterfaceStyle = .light
    private var destination: MKMapItem?
    private(set) var destinationRequestGeneration = 0
    struct DestinationChoice {
        let title: String
        let detail: String
        let select: () -> Void
    }
    private var routeAttempted = false
    private var routeInFlight = false
    private var activeSearch: MKLocalSearch?
    private var activeDirections: MKDirections?
    private var lastRouteStatus: String?
    private var routeFailureMessage: String?
    private var screenClient: NiuScreenLoopbackClient?
    private var screenSession: UUID?
    private var screenTimer: DispatchSourceTimer?
    private var screenInFlight = false
    private var screenHadFrame = false
    private var screenLastFrameAt: TimeInterval = 0
    private var screenStatusMessage = ""
    private var screenLastSequence: UInt32?
    private var lastBroadcastProblem: String?
    private var lastBroadcastProblemAt: TimeInterval = -.infinity
    private var lastScreenNotifiedStatus = ""
    private var latestAcceptedLocationTimestamp: TimeInterval = 0

    var onFrame: ((CVPixelBuffer) -> Void)?
    var onPreviewImage: ((UIImage?, String) -> Void)?
    var onStatus: ((String) -> Void)?
    private(set) var statusText = "等待启动独立来源"
    var clock: () -> TimeInterval = { Date().timeIntervalSince1970 }

    override init() {
        super.init()
        amapKey = NiuAmapKeyStore.load() ?? ""
        mapWeatherEnabled = NiuRouteProviderSettings.mapWeatherEnabled()
        dashboardWeatherEnabled = NiuDashWeatherSettings.isEnabled()
        mapAppearanceMode = NiuMapAppearanceSettings.mode()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest
        locationManager.distanceFilter = 2
        locationManager.activityType = .automotiveNavigation
        NotificationCenter.default.addObserver(self, selector: #selector(handleApplicationDidEnterBackground(_:)),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleApplicationWillEnterForeground(_:)),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleApplicationDidBecomeActive(_:)),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        activeSnapshotter?.cancel()
    }

    private var isBackgroundExecution: Bool {
        appInBackground
    }

    private func activeCIContext() -> CIContext {
        isBackgroundExecution ? backgroundCIContext : foregroundCIContext
    }

    private func resetAppleFollowingState() {
        appleSnapshotStartedAt = nil
        appleSnapshotRequestLocation = nil
        appleSnapshotActiveTimeout = nil
        appleForegroundFreshSnapshotPending = false
        appleDisplayedKind = .none
        appleSchematicReason = nil
        lastAppleSchematicSignature = nil
        lastAppleSchematicRenderAt = 0
        lastCachedBasemapRenderLocation = nil
    }

    private func clearAppleRawSnapshotCache() {
        appleCachedRawSnapshot = nil
        lastCachedBasemapRenderLocation = nil
    }

    @objc private func handleApplicationDidEnterBackground(_ notification: Notification) {
        appInBackground = true
        appleForegroundFreshSnapshotPending = false
        cancelMapSnapshot()
        // Keep the rendered map during transitions. Never start a MapKit request in background.
        guard isRunning, !previewSuspended, mode == .liveMap,
              routeServiceProvider == .apple, isNavigationFollowing, hasSelectedRoute else { return }
        DispatchQueue.main.async { [weak self] in self?.requestImmediateMapRefresh() }
    }

    @objc private func handleApplicationWillEnterForeground(_ notification: Notification) {
        appInBackground = false
        if routeServiceProvider == .apple {
            cancelMapSnapshot()
            appleForegroundFreshSnapshotPending = true
            pendingExplicitMapRefresh = true
            nextMapAttemptAt = 0
            mapBackoff = 0
        }
        DispatchQueue.main.async { [weak self] in self?.requestImmediateMapRefresh() }
    }

    @objc private func handleApplicationDidBecomeActive(_ notification: Notification) {
        appInBackground = false
        restorePreviewOnForeground()
    }

    private func restorePreviewOnForeground() {
        guard isRunning, !previewSuspended, mode != .carPlay else { return }
        guard let image = latestImageFromBuffer() else { return }
        onPreviewImage?(image, statusText)
    }

    var mapDiagnosticSummary: String {
        let snapshot = currentSnapshot
        let fix: String
        if !snapshot.hasFix {
            fix = "无"
        } else if snapshot.signalLost {
            fix = "丢失"
        } else if let age = snapshot.lastFixAge, age.isFinite, age >= 0 {
            fix = String(format: "%.1fs", age)
        } else {
            fix = "新鲜"
        }
        let snapshotState: String
        if routeServiceProvider == .apple {
            if snapshotInFlight, let startedAt = appleSnapshotStartedAt {
                snapshotState = String(format: "inFlight(%.1fs)", max(0, clock() - startedAt))
            } else if let reason = appleSchematicReason {
                snapshotState = "schematic(\(reason.rawValue))"
            } else if appleDisplayedKind == .basemap {
                snapshotState = "basemap"
            } else if appleDisplayedKind == .cachedBasemap {
                snapshotState = "cachedBasemap"
            } else {
                snapshotState = "idle"
            }
        } else if amapBasemapInFlight {
            snapshotState = "basemapInFlight"
        } else if amapBasemapFallbackActive {
            snapshotState = "fallback"
        } else if amapBasemap != nil {
            snapshotState = "basemap"
        } else {
            snapshotState = "idle"
        }
        return "provider=\(routeServiceProvider.rawValue) mode=\(mode.rawValue) follow=\(isNavigationFollowing ? 1 : 0) fix=\(fix) cachedPosition=\(showingLastMapPosition ? 1 : 0) snapshot=\(snapshotState) background=\(isBackgroundExecution ? 1 : 0)"
    }

    var isRunning: Bool { lock.withLock { running } }
    private var hasSelectedRoute: Bool {
        !routeOptions.isEmpty && routeNavigationGeometry != nil
            && routeOptions.indices.contains(selectedRouteIndex)
    }
    private var selectedRouteOption: NiuRouteOption? {
        NiuRouteOptionSelection.selected(in: routeOptions, index: selectedRouteIndex)
    }
    private var offRouteDistanceLimit: Double {
        offRouteReplanThreshold.distanceMeters ?? 40.0
    }
    var hasReadyNavigationRoute: Bool {
        isRunning && mode == .liveMap && hasSelectedRoute
    }
    var hasPendingOrActiveDestination: Bool { destination != nil && (routeInFlight || !routeOptions.isEmpty) }
    var currentRouteProvider: NiuRouteProvider { routeServiceProvider }
    var currentAmapVehicleMode: NiuAmapVehicleMode { amapVehicleMode }
    var isAmapConsentEnabled: Bool { amapConsent }
    var currentAmapKey: String { amapKey }
    var currentMapAppearanceMode: NiuMapAppearanceMode { mapAppearanceMode }
    var currentMapInfoBoxTransparencyPercent: Double { mapInfoBoxTransparencyPercent }
    var isMapWeatherEnabled: Bool { mapWeatherEnabled }
    var currentMapWeather: NiuWeatherDisplay? { mapWeatherSlot.report?.display }
    var isDashboardWeatherEnabled: Bool { dashboardWeatherEnabled }
    var mapWeatherStatusText: String {
        if !mapWeatherEnabled {
            return "已关闭；开启后仅将当前位置（WGS84 坐标）发送至 Open-Meteo 获取本地天气，不发送路线、目的地或搜索词。"
        }
        if let status = mapWeatherSlot.status, !status.isEmpty {
            return status.hasPrefix("正在") ? status : "Open-Meteo 天气获取失败：\(status)"
        }
        if let report = mapWeatherSlot.report {
            return "当前天气（Open-Meteo）：\(report.condition) \(report.temperatureC)°C（20 分钟或移动 3 km 后更新；仅发送当前位置）"
        }
        return "已开启：等待有效定位（GPS 10 分钟内 / 网络 30 分钟内）后获取 Open-Meteo 天气。"
    }
    var dashboardWeatherStatusText: String {
        if !dashboardWeatherEnabled {
            return "已关闭；开启后仅将当前位置（WGS84 坐标）发送至 Open-Meteo 获取本地天气，不发送路线、目的地或搜索词。"
        }
        if let status = dashboardWeatherSlot.status, !status.isEmpty {
            return status.hasPrefix("正在") ? status : "Open-Meteo 天气获取失败：\(status)"
        }
        if let report = dashboardWeatherSlot.report {
            return "当前天气（Open-Meteo）：\(report.condition) \(report.temperatureC)°C（20 分钟或移动 3 km 后更新；仅发送当前位置）"
        }
        return "已开启：等待有效定位（GPS 10 分钟内 / 网络 30 分钟内）后获取 Open-Meteo 天气。"
    }
    var latestDashValues: NiuDashValues? { lastDashValues }
    var currentSystemIsDark: Bool { currentSystemInterfaceStyle() == .dark }
    var isProjectionBackgroundActive: Bool {
        projectionBackgroundRequested && locationManager.allowsBackgroundLocationUpdates
    }
    var isPreviewSuspended: Bool { previewSuspended }

    /// Receiver-owned: only actual liveMap/rideDashboard output may ask iOS for
    /// background location. Preview, screen relay, stop and revocation keep false.
    func setProjectionBackgroundEnabled(_ enabled: Bool) {
        projectionBackgroundRequested = enabled
        applyProjectionBackgroundState()
    }

    private func applyProjectionBackgroundState() {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        let active = NiuPreviewPolicy.allowsBackgroundLocation(
            requested: projectionBackgroundRequested, running: isRunning, mode: mode,
            authorized: locationAuthorized, backgroundModeDeclared: modes.contains("location"))
        locationManager.allowsBackgroundLocationUpdates = active
        locationManager.showsBackgroundLocationIndicator = active
        locationManager.pausesLocationUpdatesAutomatically = !active
    }
    var currentOffRouteReplanThreshold: NiuOffRouteReplanThreshold { offRouteReplanThreshold }
    var targetResolutionText: String {
        "\(Int(targetSize.width))×\(Int(targetSize.height))"
    }

    func latestFrame() -> CVPixelBuffer? {
        lock.withLock { latestBuffer }
    }

    func hasFreshFrame(now: TimeInterval, maxAge: TimeInterval) -> Bool {
        lock.withLock { latestBuffer != nil && now - latestBufferAt <= maxAge }
    }

    func updateTargetSize(_ size: CGSize) {
        let clamped = CGSize(width: max(64, size.width.rounded()),
                             height: max(64, size.height.rounded()))
        guard clamped != targetSize else { return }
        targetSize = clamped
        guard isRunning, mode == .liveMap || mode == .rideDashboard else { return }
        clearAppleRawSnapshotCache()
        resetAppleFollowingState()
        lastNavigationBaseImage = nil
        lastInfoBoxBaseImage = nil
        lastNavigationHUDModel = nil
        lastNavigationModelSignature = nil
        lastReuseStatusKey = nil
        lastSnapshotBuffer = nil
        lastSnapshotLocation = nil
        lock.withLock { latestBuffer = nil; latestBufferAt = 0 }
        if mode == .liveMap {
            invalidateMapSnapshotForExplicitRefresh()
            requestImmediateMapRefresh()
        } else {
            scheduleDashboardTick(token: generation)
        }
    }

    /// Release local GPS, timers and network tasks while the preview-only detail
    /// page is backgrounded; route/weather/tracker state stays for foreground resume.
    func suspendPreview() {
        guard isRunning, mode == .liveMap || mode == .rideDashboard, !previewSuspended else { return }
        previewSuspended = true
        mapTimer?.cancel(); mapTimer = nil
        dashboardTimer?.cancel(); dashboardTimer = nil
        locationManager.stopUpdatingLocation()
        snapshotInFlight = false
        activeSnapshotter?.cancel(); activeSnapshotter = nil
        mapRequestGeneration += 1
        let routeWasInFlight = routeInFlight
        routeInFlight = false
        if routeWasInFlight { routeAttempted = false }
        destinationRequestGeneration += 1
        activeSearch?.cancel(); activeSearch = nil
        activeDirections?.cancel(); activeDirections = nil
        activeAmapSearchTask?.cancel(); activeAmapSearchTask = nil
        activeAmapDirectionsTask?.cancel(); activeAmapDirectionsTask = nil
        let rerouteWasInFlight = rerouteInFlight
        cancelAutomaticReroute()
        if rerouteWasInFlight {
            replanStatusMessage = nil
            NiuOffRouteReplanPolicy.finishRequest(success: false, state: &offRouteReplanState)
        }
        amapBasemapGeneration += 1
        amapBasemapTask?.cancel(); amapBasemapTask = nil
        amapBasemapInFlight = false
        invalidateWeather(clearData: false)
        stopVoiceGuidance(clearMarker: false)
        latestLocation = nil
        lastSnapshotLocation = nil
        lastSnapshotWasRoute = false
        lastSnapshotBuffer = nil
        // Keep only the unannotated tile; age, bounds and authorization are checked on resume.
        resetAppleFollowingState()
        lastNavigationBaseImage = nil
        lastInfoBoxBaseImage = nil
        lastNavigationHUDModel = nil
        lastNavigationModelSignature = nil
        lastReuseStatusKey = nil
        lastDashValues = nil
        lock.withLock { latestBuffer = nil; latestBufferAt = 0 }
        statusText = mode == .liveMap
            ? "本机预览已暂停（后台不读取定位）；返回后继续。"
            : "骑行仪表预览已暂停（后台不读取定位）；返回后继续。"
    }

    func resumePreview() {
        guard previewSuspended, isRunning, mode == .liveMap || mode == .rideDashboard else { return }
        previewSuspended = false
        statusText = mode == .liveMap ? "正在恢复本机预览…" : "正在恢复骑行仪表预览…"
        onStatus?(statusText)
        startLocationUpdates()
        if mode == .liveMap {
            startMapTimer(token: generation)
            pendingExplicitMapRefresh = true
            if routeServiceProvider == .apple {
                mapBackoff = 0
                nextMapAttemptAt = 0
                lastSnapshotLocation = nil
                lastSnapshotBuffer = nil
                lastInfoBoxBaseImage = nil
                appleForegroundFreshSnapshotPending = true
                appleDisplayedKind = .none
                appleSchematicReason = nil
                lastAppleSchematicSignature = nil
            }
            requestWeatherIfNeeded()
            requestImmediateMapRefresh()
        } else {
            startDashboardTimer(token: generation)
            requestWeatherIfNeeded()
            scheduleDashboardTick(token: generation)
        }
    }

    func start(mode: NiuProjectionSourceMode, targetSize: CGSize) {
        stopInternal(notify: false)
        guard mode.isIndependent else { return }
        let token = UUID()
        generation = token
        self.mode = mode
        self.targetSize = CGSize(width: max(64, targetSize.width.rounded()),
                                 height: max(64, targetSize.height.rounded()))
        lock.withLock {
            running = true
            latestBuffer = nil
            latestBufferAt = 0
        }
        switch mode {
        case .phoneScreen:
            startScreenRelay(token: token)
        case .liveMap:
            mapInterfaceStyle = effectiveMapInterfaceStyle()
            rideTracker.start(at: clock())
            startLocationUpdates()
            startMapTimer(token: token)
            publishStatus("正在等待真实 GPS 定位与地图快照…")
        case .rideDashboard:
            rideTracker.start(at: clock())
            startLocationUpdates()
            startDashboardTimer(token: token)
            publishStatus("正在等待真实 GPS 定位…")
        case .carPlay:
            break
        }
    }

    func stop() {
        stopInternal(notify: true)
    }

    private func stopInternal(notify: Bool) {
        let wasRunning: Bool = lock.withLock {
            let was = running
            running = false
            latestBuffer = nil
            latestBufferAt = 0
            return was
        }
        generation = UUID()
        mapTimer?.cancel(); mapTimer = nil
        dashboardTimer?.cancel(); dashboardTimer = nil
        screenTimer?.cancel(); screenTimer = nil
        projectionBackgroundRequested = false
        locationManager.allowsBackgroundLocationUpdates = false
        locationManager.showsBackgroundLocationIndicator = false
        locationManager.pausesLocationUpdatesAutomatically = true
        previewSuspended = false
        locationManager.stopUpdatingLocation()
        etaEstimator.reset()
        navigationEtaAnchor = nil
        snapshotInFlight = false
        activeSnapshotter?.cancel(); activeSnapshotter = nil
        mapRequestGeneration += 1
        invalidateAmapBasemap()
        activeSearch?.cancel(); activeSearch = nil
        activeDirections?.cancel(); activeDirections = nil
        activeAmapSearchTask?.cancel(); activeAmapSearchTask = nil
        activeAmapDirectionsTask?.cancel(); activeAmapDirectionsTask = nil
        cancelAutomaticReroute()
        weatherGPSFix = nil
        weatherNetworkFix = nil
        invalidateWeather(clearData: true)
        destinationRequestGeneration += 1
        routeInFlight = false
        routeAttempted = false
        screenInFlight = false
        screenClient = nil
        screenSession = nil
        screenHadFrame = false
        screenLastSequence = nil
        lastBroadcastProblem = nil
        lastBroadcastProblemAt = -.infinity
        lastScreenNotifiedStatus = ""
        latestAcceptedLocationTimestamp = 0
        showingLastMapPosition = false
        routeOptions = []
        selectedRouteIndex = 0
        routeNavigationGeometry = nil
        routeGeometryRevision += 1
        isNavigationFollowing = false
        lastNavigationHeadingDegrees = nil
        clearAppleRawSnapshotCache()
        resetAppleFollowingState()
        lastNavigationBaseImage = nil
        lastInfoBoxBaseImage = nil
        lastNavigationHUDModel = nil
        lastNavigationModelSignature = nil
        lastReuseStatusKey = nil
        cachedNavigationProgressKey = nil
        cachedNavigationProgress = nil
        replanStatusMessage = nil
        NiuOffRouteReplanPolicy.reset(&offRouteReplanState)
        stopVoiceGuidance(clearMarker: true)
        destination = nil
        destinationArea = nil
        routeSummaryText = nil
        routeFailureMessage = nil
        pendingExplicitMapRefresh = false
        lastSnapshotLocation = nil
        lastSnapshotWasRoute = false
        lastSnapshotBuffer = nil
        lastMapRenderAt = 0
        nextMapAttemptAt = 0
        mapBackoff = 0
        lastRouteStatus = nil
        latestLocation = nil
        lastDashValues = nil
        dashboardRefreshScheduled = false
        rideTracker.reset()
        mode = .carPlay
        if notify && wasRunning {
            publishStatus("独立投屏已停止")
            emitPreview(nil, "独立投屏已停止")
        }
    }

    // MARK: 状态与预览

    private func publishStatus(_ text: String) {
        statusText = text
        onStatus?(text)
        guard !isBackgroundExecution else { return }
        let image = latestImageFromBuffer()
        onPreviewImage?(image, text)
    }

    private func emitPreview(_ image: UIImage?, _ text: String) {
        if isBackgroundExecution, image != nil { return }
        onPreviewImage?(image, text)
    }

    private func latestImageFromBuffer() -> UIImage? {
        guard let buffer = latestFrame() else { return nil }
        let ciImage = CIImage(cvPixelBuffer: buffer)
        guard let cgImage = activeCIContext().createCGImage(ciImage, from: ciImage.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private func deliver(_ buffer: CVPixelBuffer) {
        guard isRunning else { return }
        lock.withLock {
            latestBuffer = buffer
            latestBufferAt = clock()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.onFrame?(buffer)
            guard !self.isBackgroundExecution else { return }
            let image = self.latestImageFromBuffer()
            self.onPreviewImage?(image, self.statusText)
        }
    }

    // MARK: 手机整屏（ReplayKit 扩展帧，经认证的本机回环读取）

    private func startScreenRelay(token: UUID) {
        guard let defaults = NiuBroadcastSharedStore.sharedDefaults(),
              let current = NiuBroadcastSharedStore.currentSession(defaults: defaults) else {
            publishStatus("无法读取手机整屏会话：请确认签名包含 App Groups 授权。")
            return
        }
        screenSession = current.session
        screenClient = NiuScreenLoopbackClient(secret: current.secret, sessionID: current.session)
        screenLastFrameAt = clock()
        screenLastSequence = nil
        lastBroadcastProblem = nil
        lastBroadcastProblemAt = -.infinity
        lastScreenNotifiedStatus = ""
        publishStatus("等待 iPhone 屏幕直播帧…请在系统「屏幕录制」中选择 CarWithin 直播。")
        emitPreview(nil, statusText)
        let timer = DispatchSource.makeTimerSource(queue: renderQueue)
        timer.schedule(deadline: .now() + 0.1, repeating: .milliseconds(90), leeway: .milliseconds(15))
        timer.setEventHandler { [weak self] in self?.pollScreen(token: token) }
        timer.resume()
        screenTimer = timer
    }

    private func notifyScreenStatusIfChanged(_ status: String, token: UUID) {
        guard status != lastScreenNotifiedStatus else { return }
        lastScreenNotifiedStatus = status
        statusText = status
        DispatchQueue.main.async { [weak self] in
            guard let self, token == self.generation, self.isRunning, self.mode == .phoneScreen else { return }
            self.onStatus?(status)
        }
    }

    private func pollScreen(token: UUID) {
        guard token == generation, isRunning, mode == .phoneScreen else { return }
        guard !screenInFlight else { return }
        screenInFlight = true
        defer { screenInFlight = false }
        guard let defaults = NiuBroadcastSharedStore.sharedDefaults() else { return }
        let now = clock()
        // 读取扩展报告的传输/签名状态；Wi-Fi 失败不能被后续回环预览覆盖。
        if let broadcastStatus = NiuBroadcastSharedStore.loadStatus(defaults: defaults) {
            let age = now - broadcastStatus.updatedAt
            if age >= 0, age < 30 {
                if broadcastStatus.isFailure, !broadcastStatus.message.isEmpty {
                    lastBroadcastProblem = broadcastStatus.message
                    lastBroadcastProblemAt = now
                } else if broadcastStatus.state == "live" || broadcastStatus.state == "waiting" || broadcastStatus.state == "stopped" {
                    lastBroadcastProblem = nil
                }
            }
        }
        let extensionProblem: String? = lastBroadcastProblem.flatMap { now - lastBroadcastProblemAt < 30 ? $0 : nil }
        guard let port = NiuBroadcastSharedStore.loadPort(defaults: defaults),
              let client = screenClient else {
            if screenHadFrame || now - screenLastFrameAt > 2.5 {
                screenHadFrame = false
                screenLastSequence = nil
                lock.withLock { latestBuffer = nil; latestBufferAt = 0 }
                let base = "手机整屏直播未运行：请打开系统屏幕录制选择 CarWithin 直播（不保持后台时请停留本页）。"
                let status = extensionProblem.map { "\($0)（直播已停止或不可用）" } ?? base
                notifyScreenStatusIfChanged(status, token: token)
                emitPreview(nil, status)
            }
            return
        }
        guard let decoded = client.fetch(port: port) else {
            if let extensionProblem {
                notifyScreenStatusIfChanged("手机整屏：\(extensionProblem)", token: token)
            }
            if screenHadFrame && now - screenLastFrameAt > 2.5 {
                screenHadFrame = false
                screenLastSequence = nil
                lock.withLock { latestBuffer = nil; latestBufferAt = 0 }
                let status = extensionProblem.map { "手机整屏：\($0)" } ?? "手机整屏直播画面中断，等待新的屏幕帧…"
                notifyScreenStatusIfChanged(status, token: token)
                emitPreview(nil, status)
            }
            return
        }
        // 取消/停止/切换来源后丢弃迟到结果。
        guard token == generation, isRunning, mode == .phoneScreen else { return }
        // 拒绝超过 3 秒的旧帧、时间戳缺失/异常的帧与重复序号，避免旧图重新冒充实时画面。
        let header = decoded.header
        guard header.timestampMilliseconds > 0 else {
            notifyScreenStatusIfChanged("手机整屏帧缺少有效时间戳，已丢弃。", token: token)
            return
        }
        let frameEpoch = Double(header.timestampMilliseconds) / 1000
        let frameAge = now - frameEpoch
        guard frameAge >= -2, frameAge <= 3 else {
            let status = "手机整屏帧已过期（\(String(format: "%.1f", max(0, frameAge))) 秒前），已丢弃并等待新帧。"
            if screenHadFrame && now - screenLastFrameAt > 2.5 {
                screenHadFrame = false
                screenLastSequence = nil
                lock.withLock { latestBuffer = nil; latestBufferAt = 0 }
                emitPreview(nil, status)
            }
            notifyScreenStatusIfChanged(status, token: token)
            return
        }
        if let last = screenLastSequence, last == header.sequence { return }
        guard let cgImage = UIImage(data: decoded.jpegData)?.cgImage else { return }
        let width = Int(targetSize.width), height = Int(targetSize.height)
        guard let buffer = NiuPixelBufferRenderer.render(image: cgImage, width: width, height: height) else {
            notifyScreenStatusIfChanged("无法转换手机整屏画面（内存不足）。", token: token)
            return
        }
        screenLastSequence = header.sequence
        screenHadFrame = true
        screenLastFrameAt = now
        let baseStatus = "手机整屏直播中 · \(width)×\(height) · 帧 \(header.sequence)"
        let status = extensionProblem.map { "\(baseStatus) · Wi-Fi 输出异常：\($0)" } ?? baseStatus
        notifyScreenStatusIfChanged(status, token: token)
        lock.withLock {
            latestBuffer = buffer
            latestBufferAt = now
        }
        let image = UIImage(cgImage: cgImage)
        DispatchQueue.main.async { [weak self] in
            guard let self, token == self.generation, self.isRunning, self.mode == .phoneScreen else { return }
            self.onFrame?(buffer)
            guard !self.isBackgroundExecution else { return }
            self.onPreviewImage?(image, status)
        }
    }

    // MARK: 定位

    private func startLocationUpdates() {
        guard !previewSuspended else { return }
        let status = locationManager.authorizationStatus
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            locationAuthorized = true
            applyProjectionBackgroundState()
            prepareMapLocation()
            locationManager.startUpdatingLocation()
        case .notDetermined:
            locationAuthorized = false
            locationManager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            handleLocationPermissionRevoked()
            publishStatus("定位权限被拒绝：请在系统「设置 › CarWithin › 位置」中允许使用期间访问，无法在不获取定位时生成地图/仪表。")
        @unknown default:
            handleLocationPermissionRevoked()
            publishStatus("当前定位授权不可用。")
        }
    }

    private func handleLocationPermissionRevoked() {
        locationAuthorized = false
        latestLocation = nil
        lastMapLocation = nil
        showingLastMapPosition = false
        lastSnapshotLocation = nil
        lastSnapshotBuffer = nil
        if mode == .liveMap {
            lock.withLock { latestBuffer = nil; latestBufferAt = 0 }
            onPreviewImage?(nil, "定位权限已关闭")
        }
        projectionBackgroundRequested = false
        locationManager.allowsBackgroundLocationUpdates = false
        locationManager.showsBackgroundLocationIndicator = false
        locationManager.pausesLocationUpdatesAutomatically = true
        cancelMapSnapshot()
        invalidateAmapBasemap()
        cancelAutomaticReroute()
        weatherGPSFix = nil
        weatherNetworkFix = nil
        invalidateWeather(clearData: true)
        NiuOffRouteReplanPolicy.reset(&offRouteReplanState)
        replanStatusMessage = nil
        pendingExplicitMapRefresh = false
        cachedNavigationProgressKey = nil
        cachedNavigationProgress = nil
        clearAppleRawSnapshotCache()
        resetAppleFollowingState()
        lastNavigationBaseImage = nil
        lastInfoBoxBaseImage = nil
        lastNavigationHUDModel = nil
        lastNavigationModelSignature = nil
        lastReuseStatusKey = nil
        stopVoiceGuidance(clearMarker: true)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted {
            lastMapLocation = nil
        }
        guard isRunning, mode == .liveMap || mode == .rideDashboard else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            locationAuthorized = true
            applyProjectionBackgroundState()
            guard !previewSuspended else { return }
            prepareMapLocation()
            manager.startUpdatingLocation()
            publishStatus("已获得定位权限，等待真实 GPS 信号…")
        case .denied, .restricted:
            manager.stopUpdatingLocation()
            handleLocationPermissionRevoked()
            guard !previewSuspended else { return }
            publishStatus("定位权限被拒绝：请在系统「设置 › CarWithin › 位置」中允许使用期间访问。")
        case .notDetermined:
            break
        @unknown default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard isRunning, !previewSuspended, locationAuthorized,
              mode == .liveMap || mode == .rideDashboard,
              let location = locations.last else { return }
        recordWeatherLocation(location)
        let accuracy = location.horizontalAccuracy
        guard CLLocationCoordinate2DIsValid(location.coordinate),
              accuracy >= 0, accuracy <= NiuRideTracker.maximumAccuracyMeters else {
            if mode == .rideDashboard {
                publishStatus("GPS 精度不足（\(String(format: "%.0f", accuracy)) m），已忽略该样本。")
            }
            return
        }
        let fix = NiuLocationFix(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            timestamp: location.timestamp.timeIntervalSince1970,
            speedMetersPerSecond: location.speed >= 0 ? location.speed : nil,
            horizontalAccuracy: accuracy
        )
        let fixTimestamp = location.timestamp.timeIntervalSince1970
        guard fixTimestamp > latestAcceptedLocationTimestamp else { return }
        if mode == .liveMap {
            guard NiuMapLocationPolicy.usable(age: clock() - fixTimestamp, accuracy: accuracy, cached: false) else { return }
            if let previous = latestLocation,
               !NiuMapLocationPolicy.plausibleMovement(distance: location.distance(from: previous),
                   elapsed: location.timestamp.timeIntervalSince(previous.timestamp),
                   accuracy: accuracy, previousAccuracy: previous.horizontalAccuracy) { return }
        }
        let before = rideTracker.snapshot(at: clock())
        let after = rideTracker.update(fix)
        guard after.hasFix, fixTimestamp >= latestAcceptedLocationTimestamp else { return }
        latestAcceptedLocationTimestamp = fixTimestamp
        if mode == .liveMap {
            if latestLocation == nil, let cached = lastMapLocation,
               location.distance(from: cached) > NiuAppleMapPolicy.maximumSnapshotMarkerDriftMeters {
                invalidateMapSnapshotForExplicitRefresh()
            }
            lastMapLocation = location
        }
        latestLocation = location
        if mode == .liveMap, isNavigationFollowing, !after.signalLost {
            etaEstimator.record(fix)
            if let geometry = routeNavigationGeometry,
               let progress = currentRouteProgress(for: location),
               !progress.isDegenerate,
               progress.distanceFromRouteMeters <= offRouteDistanceLimit,
               let anchor = NiuRouteEtaPresentation.navigationAnchor(
                    option: selectedRouteOption,
                    geometry: geometry,
                    remainingMeters: progress.remainingMeters,
                    speedKmh: etaEstimator.effectiveSpeedKmh,
                    now: clock()) {
                navigationEtaAnchor = anchor
            }
        }
        if mode == .rideDashboard {
            if after.hasFix {
                statusText = after.signalLost ? "GPS 信号丢失（超过 8 秒未更新）" : "骑行仪表实时显示"
            }
            requestWeatherIfNeeded()
            _ = before
        } else if mode == .liveMap {
            if after.signalLost {
                stopVoiceGuidance(clearMarker: false)
                publishStatus("GPS 信号丢失（超过 8 秒未更新），正在等待新的定位样本。")
            } else {
                if destination != nil, !hasSelectedRoute, !routeAttempted, !routeInFlight {
                    calculateRoute()
                }
                if !before.hasFix {
                    publishStatus("已定位，正在生成实时地图…")
                }
                if isNavigationFollowing {
                    let progress = currentRouteProgress(for: location)
                    let distance = progress?.distanceFromRouteMeters ?? .greatestFiniteMagnitude
                    let input = NiuOffRouteReplanInput(
                        now: clock(),
                        fixTimestamp: fixTimestamp,
                        horizontalAccuracy: accuracy,
                        distanceFromRouteMeters: distance,
                        thresholdMeters: offRouteReplanThreshold.distanceMeters ?? 0,
                        isFollowing: true,
                        isStale: after.signalLost
                    )
                    let shouldReroute = NiuOffRouteReplanPolicy.evaluate(input, state: &offRouteReplanState)
                    if let progress, !progress.isDegenerate,
                       progress.distanceFromRouteMeters <= offRouteDistanceLimit, !rerouteInFlight {
                        replanStatusMessage = nil
                    }
                    if shouldReroute {
                        startAutomaticReroute()
                    }
                    announceVoiceGuidanceIfNeeded(at: location)
                }
                requestWeatherIfNeeded()
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard isRunning, !previewSuspended, mode == .liveMap || mode == .rideDashboard else { return }
        let ns = error as NSError
        if ns.domain == kCLErrorDomain, ns.code == CLError.denied.rawValue {
            manager.stopUpdatingLocation()
            handleLocationPermissionRevoked()
            publishStatus("定位权限被拒绝：请在系统设置允许 CarWithin 访问位置。")
        } else {
            publishStatus("定位暂时不可用：\(error.localizedDescription)。等待真实 GPS 信号。")
        }
    }

    private var currentSnapshot: NiuRideSnapshot { rideTracker.snapshot(at: clock()) }

    // MARK: 独立地图（真实定位 + 多路线 + 可选语音 + 可配置偏航重算，无车道级指引）

    private var lastMapRenderAt: TimeInterval = 0

    private func startMapTimer(token: UUID) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + 0.15, repeating: .milliseconds(150), leeway: .milliseconds(30))
        timer.setEventHandler { [weak self] in
            autoreleasepool {
                if let self { self.mapTick(token: token) }
            }
        }
        timer.resume()
        mapTimer = timer
    }

    private func cancelMapSnapshot() {
        mapRequestGeneration += 1
        snapshotInFlight = false
        activeSnapshotter?.cancel()
        activeSnapshotter = nil
        appleSnapshotStartedAt = nil
        appleSnapshotRequestLocation = nil
        appleSnapshotActiveTimeout = nil
    }

    /// 新终点、路线成功或清除时统一失效：取消在途快照，丢弃缓存位置/画面与节流/退避状态，
    /// 并标记需要一次显式刷新。迟到的旧完成回调会因 mapRequestGeneration 不匹配被丢弃。
    private func invalidateAmapBasemap() {
        amapBasemapGeneration += 1
        amapBasemapTask?.cancel()
        amapBasemapTask = nil
        amapBasemapInFlight = false
        amapBasemap = nil
        amapBasemapNightImage = nil
        amapBasemapLastAttemptAt = -.infinity
        amapBasemapRetryAfter = 0
        amapBasemapBackoff = 0
        amapBasemapFallbackActive = false
        lastAmapRenderHeading = nil
        lastAmapRenderUsedBasemap = false
    }

    private func invalidateMapSnapshotForExplicitRefresh() {
        cancelMapSnapshot()
        invalidateAmapBasemap()
        lastSnapshotLocation = nil
        lastSnapshotWasRoute = false
        lastSnapshotBuffer = nil
        lastMapRenderAt = 0
        nextMapAttemptAt = 0
        mapBackoff = 0
        pendingExplicitMapRefresh = true
        resetAppleFollowingState()
        lastNavigationBaseImage = nil
        lastInfoBoxBaseImage = nil
        lastNavigationHUDModel = nil
        lastNavigationModelSignature = nil
        lastReuseStatusKey = nil
    }

    private func requestImmediateMapRefresh() {
        guard isRunning, !previewSuspended, mode == .liveMap else { return }
        let token = generation
        if Thread.isMainThread {
            autoreleasepool { mapTick(token: token) }
        } else {
            DispatchQueue.main.async { [weak self] in
                autoreleasepool {
                    if let self { self.mapTick(token: token) }
                }
            }
        }
    }

    func startNavigationFollowing() {
        guard isRunning, mode == .liveMap, hasSelectedRoute else { return }
        cancelAutomaticReroute()
        NiuOffRouteReplanPolicy.reset(&offRouteReplanState)
        replanStatusMessage = nil
        stopVoiceGuidance(clearMarker: true)
        etaEstimator.reset()
        isNavigationFollowing = true
        seedPlannedNavigationEtaAnchor()
        lastNavigationHeadingDegrees = nil
        invalidateMapSnapshotForExplicitRefresh()
        publishStatus("正在进入导航视角…")
        requestImmediateMapRefresh()
    }

    func endNavigationFollowing() {
        guard isRunning, mode == .liveMap, hasSelectedRoute else { return }
        cancelAutomaticReroute()
        NiuOffRouteReplanPolicy.reset(&offRouteReplanState)
        replanStatusMessage = nil
        stopVoiceGuidance(clearMarker: true)
        etaEstimator.reset()
        navigationEtaAnchor = nil
        isNavigationFollowing = false
        lastNavigationHeadingDegrees = nil
        invalidateMapSnapshotForExplicitRefresh()
        publishStatus("正在返回路线全览…")
        requestImmediateMapRefresh()
    }

    private func recordRouteGeometry(_ geometry: NiuRouteGeometry?) {
        routeNavigationGeometry = geometry
        routeGeometryRevision += 1
        navigationEtaAnchor = nil
        cachedNavigationProgressKey = nil
        cachedNavigationProgress = nil
        lastNavigationHeadingDegrees = nil
        // A fresh route can be reprojected onto an unannotated local Apple tile.
        if geometry == nil { clearAppleRawSnapshotCache() }
        lastNavigationBaseImage = nil
        lastInfoBoxBaseImage = nil
        lastNavigationHUDModel = nil
        lastNavigationModelSignature = nil
        lastReuseStatusKey = nil
    }

    /// Seed the fixed planned deadline only for an active navigation route; never called on redraws.
    private func seedPlannedNavigationEtaAnchor() {
        guard isNavigationFollowing, let geometry = routeNavigationGeometry else {
            navigationEtaAnchor = nil
            return
        }
        navigationEtaAnchor = NiuRouteEtaPresentation.plannedNavigationAnchor(
            option: selectedRouteOption, geometry: geometry, now: clock())
    }

    private func makeAppleRouteOptions(from routes: [MKRoute]) -> [NiuRouteOption] {
        var options: [NiuRouteOption] = []
        for route in routes {
            let count = route.polyline.pointCount
            guard count > 0 else { continue }
            var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: count)
            route.polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
            let points = coords.map { NiuGeoPoint(latitude: $0.latitude, longitude: $0.longitude) }
            let steps = route.steps.map {
                NiuRouteStepInput(distanceMeters: $0.distance, instruction: $0.instructions)
            }
            guard let geometry = NiuRouteGeometry(points: points, steps: steps,
                                                  expectedTravelTime: route.expectedTravelTime) else { continue }
            let rawName: String? = route.name
            let name = rawName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedName = name?.isEmpty == false ? name : nil
            let duration = route.expectedTravelTime.isFinite && route.expectedTravelTime > 0
                ? route.expectedTravelTime : nil
            options.append(NiuRouteOption(geometry: geometry, name: trimmedName,
                                          durationSeconds: duration,
                                          notes: nil, provider: .apple))
        }
        return NiuRouteOption.distinct(options)
    }

    private func applyPlannedRouteOptions(_ options: [NiuRouteOption], recordRecent: Bool) {
        let unique = NiuRouteOption.distinct(options)
        guard let first = unique.first else { return }
        routeOptions = unique
        selectedRouteIndex = 0
        NiuOffRouteReplanPolicy.reset(&offRouteReplanState)
        replanStatusMessage = nil
        stopVoiceGuidance(clearMarker: true)
        recordRouteGeometry(first.geometry)
        routeFailureMessage = nil
        isNavigationFollowing = false
        if recordRecent, let destination {
            let recent = recentDestination(from: destination)
            if recent.latitude.isFinite, recent.longitude.isFinite,
               abs(recent.latitude) <= 90, abs(recent.longitude) <= 180 {
                _ = NiuRecentDestinationsStore.record(recent)
                recentsRevision += 1
            }
        }
        invalidateMapSnapshotForExplicitRefresh()
        publishStatus("正在绘制完整骑行路线…")
        requestImmediateMapRefresh()
    }

    func selectRouteOption(_ index: Int) {
        guard !isNavigationFollowing, routeOptions.indices.contains(index), index != selectedRouteIndex else { return }
        cancelAutomaticReroute()
        NiuOffRouteReplanPolicy.reset(&offRouteReplanState)
        replanStatusMessage = nil
        stopVoiceGuidance(clearMarker: true)
        selectedRouteIndex = index
        recordRouteGeometry(routeOptions[index].geometry)
        invalidateMapSnapshotForExplicitRefresh()
        publishStatus("正在切换路线…")
        requestImmediateMapRefresh()
    }

    func setOffRouteReplanThreshold(_ threshold: NiuOffRouteReplanThreshold) {
        guard threshold != offRouteReplanThreshold else { return }
        offRouteReplanThreshold = threshold
        NiuOffRouteReplanThreshold.save(threshold)
        cancelAutomaticReroute()
        NiuOffRouteReplanPolicy.reset(&offRouteReplanState)
        replanStatusMessage = nil
    }

    private enum WeatherChannel {
        case map
        case dashboard
    }

    private func weatherSlot(_ channel: WeatherChannel) -> NiuWeatherRequestSlot {
        channel == .map ? mapWeatherSlot : dashboardWeatherSlot
    }

    private func setWeatherSlot(_ channel: WeatherChannel, _ slot: NiuWeatherRequestSlot) {
        if channel == .map { mapWeatherSlot = slot } else { dashboardWeatherSlot = slot }
    }

    private func resetWeatherSlot(_ slot: inout NiuWeatherRequestSlot, clearData: Bool) {
        slot.generation += 1
        slot.task?.cancel()
        slot.task = nil
        slot.inFlight = false
        slot.nextAttemptAt = 0
        if clearData {
            slot.report = nil
            slot.fetchedAt = -.infinity
            slot.fetchedLatitude = .nan
            slot.fetchedLongitude = .nan
            slot.failures = 0
            slot.status = nil
        }
    }

    private func invalidateWeather(clearData: Bool) {
        resetWeatherSlot(&mapWeatherSlot, clearData: clearData)
        resetWeatherSlot(&dashboardWeatherSlot, clearData: clearData)
    }

    private func invalidateWeather(_ channel: WeatherChannel, clearData: Bool) {
        if channel == .map {
            resetWeatherSlot(&mapWeatherSlot, clearData: clearData)
        } else {
            resetWeatherSlot(&dashboardWeatherSlot, clearData: clearData)
        }
    }

    private func isCurrentWeatherRequest(token: Int, channel: WeatherChannel,
                                         sessionGeneration: UUID) -> Bool {
        let allowed: Bool
        switch channel {
        case .map:
            allowed = mapWeatherEnabled && mode == .liveMap && locationAuthorized
        case .dashboard:
            allowed = dashboardWeatherEnabled && mode == .rideDashboard && locationAuthorized
        }
        let slot = weatherSlot(channel)
        return token == slot.generation &&
            sessionGeneration == generation &&
            isRunning && !previewSuspended && allowed
    }

    private func recordWeatherLocation(_ location: CLLocation) {
        let accuracy = location.horizontalAccuracy
        let timestamp = location.timestamp.timeIntervalSince1970
        let latitude = location.coordinate.latitude
        let longitude = location.coordinate.longitude
        guard latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180,
              timestamp.isFinite, accuracy.isFinite, accuracy >= 0, accuracy <= 5_000 else { return }
        let source: NiuWeatherFixSource = accuracy <= NiuRideTracker.maximumAccuracyMeters ? .gps : .network
        let fix = NiuWeatherFix(latitude: latitude, longitude: longitude, timestamp: timestamp, source: source)
        switch source {
        case .gps:
            if weatherGPSFix == nil || timestamp >= (weatherGPSFix?.timestamp ?? -Double.infinity) {
                weatherGPSFix = fix
            }
        case .network:
            if weatherNetworkFix == nil || timestamp >= (weatherNetworkFix?.timestamp ?? -Double.infinity) {
                weatherNetworkFix = fix
            }
        }
    }

    private func requestWeatherIfNeeded(force: Bool = false) {
        guard isRunning, !previewSuspended, locationAuthorized else { return }
        let channel: WeatherChannel
        switch mode {
        case .liveMap:
            guard mapWeatherEnabled else { return }
            channel = .map
        case .rideDashboard:
            guard dashboardWeatherEnabled else { return }
            channel = .dashboard
        default:
            return
        }
        let now = clock()
        guard let fix = NiuOpenMeteoWeather.chooseFix(gps: weatherGPSFix, network: weatherNetworkFix, now: now) else {
            return
        }
        var slot = weatherSlot(channel)
        guard !slot.inFlight else { return }
        if !force {
            guard NiuOpenMeteoWeather.shouldRefresh(
                haveReport: slot.report != nil,
                fetchedAt: slot.fetchedAt,
                fetchedLatitude: slot.fetchedLatitude,
                fetchedLongitude: slot.fetchedLongitude,
                fix: fix,
                now: now
            ) else { return }
            guard now >= slot.nextAttemptAt else { return }
        }
        guard let url = NiuOpenMeteoWeather.url(latitude: fix.latitude, longitude: fix.longitude) else { return }
        slot.inFlight = true
        slot.generation += 1
        let token = slot.generation
        slot.task = nil
        slot.status = slot.report == nil ? "正在获取 Open-Meteo 天气…" : "正在刷新 Open-Meteo 天气…"
        setWeatherSlot(channel, slot)
        let sessionGeneration = generation
        let task = openMeteoClient.fetch(url, timeout: 8) { [weak self] result in
            guard let self else { return }
            let doneNow = self.clock()
            guard self.isCurrentWeatherRequest(token: token, channel: channel,
                                               sessionGeneration: sessionGeneration) else { return }
            var current = self.weatherSlot(channel)
            switch result {
            case .success(let data):
                do {
                    let report = try NiuOpenMeteoWeather.parse(data: data)
                    current.report = report
                    current.fetchedAt = doneNow
                    current.fetchedLatitude = fix.latitude
                    current.fetchedLongitude = fix.longitude
                    current.failures = 0
                    current.nextAttemptAt = 0
                    current.status = nil
                    current.inFlight = false
                    current.task = nil
                    self.setWeatherSlot(channel, current)
                    self.finishWeatherSuccess(channel)
                } catch let error as NiuOpenMeteoWeatherError {
                    self.finishWeatherFailure(channel, token: token, reason: error.message)
                } catch {
                    self.finishWeatherFailure(channel, token: token, reason: "Open-Meteo 天气数据格式无效")
                }
            case .failure(let error):
                self.finishWeatherFailure(channel, token: token, reason: error.message)
            }
        }
        var latest = weatherSlot(channel)
        if latest.generation == token && latest.inFlight {
            latest.task = task
            setWeatherSlot(channel, latest)
        } else {
            task?.cancel()
        }
    }

    private func finishWeatherSuccess(_ channel: WeatherChannel) {
        guard isRunning, !previewSuspended else { return }
        if channel == .map, mode == .liveMap {
            pendingExplicitMapRefresh = true
            lastReuseStatusKey = nil
            requestImmediateMapRefresh()
        } else if channel == .dashboard, mode == .rideDashboard {
            scheduleDashboardTick(token: generation)
        }
    }

    private func finishWeatherFailure(_ channel: WeatherChannel, token: Int, reason: String) {
        var slot = weatherSlot(channel)
        guard token == slot.generation else { return }
        slot.inFlight = false
        slot.task = nil
        slot.failures = min(slot.failures + 1, 10)
        slot.nextAttemptAt = clock() + NiuOpenMeteoWeather.failureBackoff(consecutiveFailures: slot.failures)
        slot.status = reason.isEmpty ? "Open-Meteo 天气获取失败" : reason
        setWeatherSlot(channel, slot)
    }

    func setAmapKey(_ key: String) {
        let trimmed = NiuAmapKeyStore.normalized(key)
        guard trimmed != amapKey else { return }
        amapKey = trimmed
        routingConfigGeneration += 1
        guard isRunning, !previewSuspended else { return }
        if mode == .liveMap {
            invalidateMapSnapshotForExplicitRefresh()
            requestImmediateMapRefresh()
        } else if mode == .rideDashboard {
            scheduleDashboardTick(token: generation)
        }
    }

    /// 仪表天气显式开关（Open-Meteo，默认开启，可关闭并记住）：关闭/撤销时立即取消在途请求并清空该范围缓存。
    func setDashboardWeatherEnabled(_ enabled: Bool) {
        guard enabled != dashboardWeatherEnabled else { return }
        dashboardWeatherEnabled = enabled
        NiuDashWeatherSettings.setEnabled(enabled)
        if !enabled {
            invalidateWeather(.dashboard, clearData: true)
        } else {
            var slot = dashboardWeatherSlot
            slot.failures = 0
            slot.nextAttemptAt = 0
            slot.status = nil
            dashboardWeatherSlot = slot
        }
        guard isRunning, !previewSuspended, mode == .rideDashboard else { return }
        if enabled { requestWeatherIfNeeded(force: true) }
        scheduleDashboardTick(token: generation)
    }

    /// 手机端选项/外观变化后立即刷新预览或投屏帧（不启动额外数据请求）。
    func refreshDashboardNow() {
        guard isRunning, !previewSuspended, mode == .rideDashboard else { return }
        scheduleDashboardTick(token: generation)
    }

    /// 独立地图天气显式开关（Open-Meteo，默认开启，可关闭并记住）：与路线服务独立。
    func setMapWeatherEnabled(_ enabled: Bool) {
        guard enabled != mapWeatherEnabled else { return }
        mapWeatherEnabled = enabled
        NiuRouteProviderSettings.setMapWeatherEnabled(enabled)
        if !enabled {
            invalidateWeather(.map, clearData: true)
        } else {
            var slot = mapWeatherSlot
            slot.failures = 0
            slot.nextAttemptAt = 0
            slot.status = nil
            mapWeatherSlot = slot
        }
        guard isRunning, !previewSuspended, mode == .liveMap else { return }
        if enabled { requestWeatherIfNeeded(force: true) }
        invalidateMapSnapshotForExplicitRefresh()
        requestImmediateMapRefresh()
    }

    /// Info-box transparency only changes local drawing alpha (Apple/AMap preview + navigation);
    /// it never invalidates basemap caches, cancels snapshots, restarts routes or sends requests.
    func setMapInfoBoxTransparencyPercent(_ percent: Double) {
        let normalized = NiuMapInfoBoxSettings.normalizedTransparencyPercent(percent)
        guard normalized != mapInfoBoxTransparencyPercent else { return }
        mapInfoBoxTransparencyPercent = normalized
        NiuMapInfoBoxSettings.setTransparencyPercent(normalized)
        redrawCurrentMapInfoBoxes()
    }

    func setMapConsent(_ enabled: Bool) {
        NiuRouteProviderSettings.markAmapPromptHandled()
        guard enabled != amapConsent else { return }
        if routeServiceProvider == .amap {
            configureRouteProvider(.amap, vehicle: amapVehicleMode, amapKey: amapKey, consent: enabled)
        } else {
            // 只更新高德授权，保留 Apple 地图当前的目的地和导航会话。
            amapConsent = enabled
            NiuRouteProviderSettings.setAmapConsent(enabled)
        }
    }

    func configureRouteProvider(_ provider: NiuRouteProvider, vehicle: NiuAmapVehicleMode,
                                amapKey key: String, consent: Bool) {
        let trimmedKey = NiuAmapKeyStore.normalized(key)
        let providerChanged = provider != routeServiceProvider
        let vehicleChanged = vehicle != amapVehicleMode
        let consentChanged = consent != amapConsent
        let keyChanged = trimmedKey != amapKey
        guard providerChanged || vehicleChanged || consentChanged || keyChanged else { return }
        if vehicleChanged || consentChanged || providerChanged { authorizedMotorPlate = nil }
        routeServiceProvider = provider
        NiuRouteProviderSettings.setProvider(provider)
        amapVehicleMode = vehicle
        NiuRouteProviderSettings.setAmapVehicle(vehicle)
        amapConsent = consent
        NiuRouteProviderSettings.setAmapConsent(consent)
        amapKey = trimmedKey
        routingConfigGeneration += 1
        if !providerChanged && !vehicleChanged && !consentChanged {
            // Key-only changes preserve the selected route/destination and independent weather.
            if isRunning, !previewSuspended, mode == .liveMap {
                invalidateMapSnapshotForExplicitRefresh()
                requestImmediateMapRefresh()
            } else if isRunning, !previewSuspended, mode == .rideDashboard {
                scheduleDashboardTick(token: generation)
            }
            publishStatus(trimmedKey.isEmpty
                ? "已清空高德 Web 服务 Key（本机钥匙串已删除）；现有路线保留。"
                : "已更新高德 Web 服务 Key（保存在本机钥匙串）；现有路线保留。")
            return
        }
        stopVoiceGuidance(clearMarker: true)
        cancelAutomaticReroute()
        NiuOffRouteReplanPolicy.reset(&offRouteReplanState)
        replanStatusMessage = nil
        _ = cancelDestinationRequests()
        routeAttempted = false
        routeInFlight = false
        routeOptions = []
        selectedRouteIndex = 0
        destination = nil
        destinationArea = nil
        routeSummaryText = nil
        routeFailureMessage = nil
        lastRouteStatus = nil
        isNavigationFollowing = false
        etaEstimator.reset()
        recordRouteGeometry(nil)
        invalidateMapSnapshotForExplicitRefresh()
        if provider == .amap {
            if !amapConsent {
                publishStatus("已切换至高德地图：请勾选同意发送搜索词、位置和目的地后再搜索目的地。")
            } else if amapKey.isEmpty {
                publishStatus("已切换至高德地图：请填写高德 Web 服务 Key 后再搜索目的地。")
            } else {
                publishStatus("已切换至高德地图，请重新选择目的地。\(vehicle.title)路线需自行确认通行权限。")
            }
        } else {
            publishStatus("已切换至 Apple 地图，请重新选择目的地。")
        }
        requestImmediateMapRefresh()
    }

    func routeOptionCards() -> [NiuRouteOptionCard] {
        guard !routeOptions.isEmpty else { return [] }
        let now = clock()
        let speedKmh = isNavigationFollowing ? etaEstimator.effectiveSpeedKmh
            : NiuRouteEtaEstimator.defaultSpeedKmh
        let durationValues: [(Int, TimeInterval)] = routeOptions.enumerated().compactMap { index, option in
            guard let duration = NiuRouteEtaPresentation.optionDurationSeconds(option, speedKmh: speedKmh),
                  duration.isFinite, duration > 0 else { return nil }
            return (index, duration)
        }
        var fastestIndex: Int?
        if durationValues.count == routeOptions.count, durationValues.count >= 2,
           let minDuration = durationValues.map({ $0.1 }).min() {
            let minIndices = durationValues.filter { abs($0.1 - minDuration) < 0.5 }.map { $0.0 }
            if minIndices.count == 1 { fastestIndex = minIndices[0] }
        }
        let distances = routeOptions.map { $0.geometry.totalMeters }
        var shortestIndex: Int?
        if routeOptions.count >= 2, distances.allSatisfy({ $0.isFinite && $0 > 0 }),
           let minDistance = distances.min() {
            let minIndices = distances.enumerated().filter { abs($0.element - minDistance) < 0.5 }.map { $0.offset }
            if minIndices.count == 1 { shortestIndex = minIndices[0] }
        }
        return routeOptions.enumerated().map { index, option in
            let durationText: String
            let arrivalText: String
            let estimated = NiuRouteEtaPresentation.usesDistanceEstimate(option)
            if let duration = NiuRouteEtaPresentation.optionDurationSeconds(option, speedKmh: speedKmh),
               duration.isFinite, duration > 0 {
                let minutes = max(1, Int((duration / 60).rounded()))
                durationText = estimated ? "约 \(minutes) 分钟" : "\(minutes) 分钟"
                let arrivalDate = Date(timeIntervalSince1970: now + duration)
                let components = Calendar.current.dateComponents([.hour, .minute], from: arrivalDate)
                arrivalText = String(format: estimated ? "约 %02d:%02d 到达" : "%02d:%02d 到达",
                                     components.hour ?? 0, components.minute ?? 0)
            } else {
                durationText = "--"
                arrivalText = "到达时间 --"
            }
            let distanceKm = String(format: "%.1f km", max(0, option.geometry.totalMeters) / 1000)
            let trimmedName = option.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let viaText: String
            if !trimmedName.isEmpty {
                viaText = "途经 \(trimmedName)"
            } else if let firstInstruction = option.geometry.steps
                .map({ $0.instruction.trimmingCharacters(in: .whitespacesAndNewlines) })
                .first(where: { !$0.isEmpty }) {
                viaText = firstInstruction
            } else if !option.geometry.steps.isEmpty {
                viaText = "共 \(option.geometry.steps.count) 步"
            } else {
                viaText = option.provider.title
            }
            var badges: [String] = []
            if index == 0 && routeOptions.count > 1 { badges.append("建议") }
            if fastestIndex == index { badges.append("最快") }
            if shortestIndex == index { badges.append("最短") }
            return NiuRouteOptionCard(
                index: index,
                title: "路线 \(index + 1)",
                durationText: durationText,
                distanceText: distanceKm,
                arrivalText: arrivalText,
                viaText: viaText,
                badgeText: badges.isEmpty ? nil : badges.joined(separator: " · "),
                notes: option.notes,
                isSelected: index == selectedRouteIndex
            )
        }
    }

    func setVoiceGuidanceEnabled(_ enabled: Bool) {
        guard enabled != isVoiceGuidanceEnabled else { return }
        isVoiceGuidanceEnabled = enabled
        NiuVoiceGuidanceSettings.setEnabled(enabled)
        if !enabled { stopVoiceGuidance(clearMarker: false) }
    }

    private func stopVoiceGuidance(clearMarker: Bool) {
        if clearMarker { lastVoiceAnnouncementToken = nil }
        _ = speechSynthesizer.stopSpeaking(at: .immediate)
    }

    private func announceVoiceGuidanceIfNeeded(at location: CLLocation) {
        guard isRunning, mode == .liveMap, isNavigationFollowing, isVoiceGuidanceEnabled,
              locationAuthorized, hasSelectedRoute, let geometry = routeNavigationGeometry,
              let progress = currentRouteProgress(for: location) else { return }
        let snapshot = currentSnapshot
        guard snapshot.hasFix, !snapshot.signalLost else {
            stopVoiceGuidance(clearMarker: false)
            return
        }
        let offRoute = !progress.isDegenerate && progress.distanceFromRouteMeters > offRouteDistanceLimit
        guard !offRoute else {
            stopVoiceGuidance(clearMarker: false)
            return
        }
        let endpointDistance = routeEndpointDistance(from: location, geometry: geometry) ?? progress.remainingMeters
        let maneuver = geometry.upcomingManeuver(traveledMeters: progress.traveledMeters)
        guard let decision = NiuVoiceGuidancePolicy.decision(
            maneuver: maneuver,
            distanceToDestinationMeters: endpointDistance,
            isStale: false,
            isOffRoute: false
        ), decision.token != lastVoiceAnnouncementToken else { return }
        lastVoiceAnnouncementToken = decision.token
        _ = speechSynthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: decision.text)
        utterance.voice = AVSpeechSynthesisVoice(language: decision.languageCode)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        speechSynthesizer.speak(utterance)
    }

    private func refreshStaleStatusIfNeeded() {
        guard mode == .liveMap, let location = mapDisplayLocation else { return }
        let snapshot = currentSnapshot
        guard !snapshot.hasFix || snapshot.signalLost else { return }
        if statusText.hasPrefix("地图暂时不可用") || statusText.hasPrefix("地图快照") { return }
        let status = routeStatusText(at: location)
        guard status != statusText else { return }
        statusText = status
        onStatus?(status)
    }

    private func stopVoiceIfStaleOrInactive() {
        guard speechSynthesizer.isSpeaking || speechSynthesizer.isPaused else { return }
        guard isNavigationFollowing, isVoiceGuidanceEnabled, locationAuthorized,
              let location = latestLocation, routeNavigationGeometry != nil,
              let progress = currentRouteProgress(for: location) else {
            stopVoiceGuidance(clearMarker: false)
            return
        }
        let snapshot = currentSnapshot
        let stale = !snapshot.hasFix || snapshot.signalLost
        let offRoute = !progress.isDegenerate && progress.distanceFromRouteMeters > offRouteDistanceLimit
        if stale || offRoute {
            stopVoiceGuidance(clearMarker: false)
        }
    }

    private func currentSystemInterfaceStyle() -> UIUserInterfaceStyle {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        if let window = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first {
            let style = window.traitCollection.userInterfaceStyle
            if style != .unspecified { return style }
            if let screenStyle = window.windowScene?.screen.traitCollection.userInterfaceStyle,
               screenStyle != .unspecified {
                return screenStyle
            }
        }
        let fallback = UIScreen.main.traitCollection.userInterfaceStyle
        return fallback == .dark ? .dark : .light
    }

    private func effectiveMapInterfaceStyle() -> UIUserInterfaceStyle {
        let systemDark = currentSystemInterfaceStyle() == .dark
        return mapAppearanceMode.isNight(systemDark: systemDark) ? .dark : .light
    }

    private func invalidateMapAppearanceForExplicitRefresh() {
        cancelMapSnapshot()
        clearAppleRawSnapshotCache()
        lastSnapshotLocation = nil
        lastSnapshotWasRoute = false
        lastSnapshotBuffer = nil
        lastMapRenderAt = 0
        nextMapAttemptAt = 0
        mapBackoff = 0
        pendingExplicitMapRefresh = true
        resetAppleFollowingState()
        lastNavigationBaseImage = nil
        lastInfoBoxBaseImage = nil
        lastNavigationHUDModel = nil
        lastNavigationModelSignature = nil
        lastReuseStatusKey = nil
    }

    /// Independent map display mode (auto/day/night): persists separately and refreshes the
    /// current preview/projection immediately without restarting route, projection or other modes.
    func setMapAppearanceMode(_ appearance: NiuMapAppearanceMode) {
        guard appearance != mapAppearanceMode else { return }
        mapAppearanceMode = appearance
        NiuMapAppearanceSettings.setMode(appearance)
        let effective = effectiveMapInterfaceStyle()
        let changed = effective != mapInterfaceStyle
        mapInterfaceStyle = effective
        guard isRunning, !previewSuspended, mode == .liveMap else {
            if changed { invalidateMapAppearanceForExplicitRefresh() }
            return
        }
        if changed { invalidateMapAppearanceForExplicitRefresh() }
        requestImmediateMapRefresh()
    }

    private func overviewWGS84Points(for location: CLLocation) -> [NiuGeoPoint] {
        var points: [NiuGeoPoint] = [NiuGeoPoint(latitude: location.coordinate.latitude,
                                                longitude: location.coordinate.longitude)]
        if let destination {
            points.append(NiuGeoPoint(latitude: destination.placemark.coordinate.latitude,
                                      longitude: destination.placemark.coordinate.longitude))
        }
        for option in routeOptions {
            points.append(contentsOf: option.geometry.points)
        }
        return points
    }

    private func overviewBasemapCovers(_ basemap: NiuAmapBasemap, current: NiuGeoPoint,
                                       destination: NiuGeoPoint?) -> Bool {
        guard !basemap.following else { return false }
        var points = [current]
        if let destination { points.append(destination) }
        let margin = 8.0
        let outputWidth = Double(targetSize.width)
        let outputHeight = Double(targetSize.height)
        for point in points {
            guard let world = NiuAmapStaticMapProjection.worldPoint(forWGS84: point, zoom: basemap.zoom) else {
                return false
            }
            let screenX = (world.x - basemap.originWorldX) * basemap.scaleX
            let screenY = (world.y - basemap.originWorldY) * basemap.scaleY
            guard screenX >= margin, screenX <= outputWidth - margin,
                  screenY >= margin, screenY <= outputHeight - margin else { return false }
        }
        return true
    }

    private func makeAmapBasemapPlan(following: Bool, location: CLLocation, heading: Double,
                                    snapshot: NiuRideSnapshot, now: TimeInterval) -> NiuAmapBasemapRequestPlan? {
        let currentPoint = NiuGeoPoint(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        if following {
            let requestWidth = 1024
            let requestHeight = 1024
            let zoom = max(1, min(0, mapZoomStep) + NiuAmapStaticMapProjection.followingZoom(
                latitude: currentPoint.latitude,
                targetHeightPixels: Double(targetSize.height),
                speedKmh: snapshot.speedKmh
            ))
            let scale = NiuAmapStaticMapProjection.followingPixelsPerWorldPixel(
                latitude: currentPoint.latitude, zoom: zoom,
                targetWidth: Double(targetSize.width), targetHeight: Double(targetSize.height),
                speedKmh: snapshot.speedKmh
            ) * max(1, mapZoomFactor)
            let rawCenterGcj = NiuAmapCoordinate.wgs84ToGcj02(currentPoint)
            let centerGcj = NiuAmapWeb.roundedGcj02Coordinate(rawCenterGcj)
            guard let centerWorld = NiuAmapStaticMapProjection.worldPoint(forGcj02: centerGcj, zoom: zoom) else {
                return nil
            }
            return NiuAmapBasemapRequestPlan(
                following: true, zoom: zoom, centerGcj02: centerGcj,
                requestWidth: requestWidth, requestHeight: requestHeight,
                originWorldX: centerWorld.x - Double(requestWidth) / 2,
                originWorldY: centerWorld.y - Double(requestHeight) / 2,
                scaleX: scale, scaleY: scale
            )
        }
        let outputWidth = Double(max(1, targetSize.width))
        let outputHeight = Double(max(1, targetSize.height))
        guard let requestSize = NiuAmapStaticMapProjection.requestDimensions(outputWidth: outputWidth,
                                                                              outputHeight: outputHeight) else {
            return nil
        }
        let requestWidth = requestSize.width
        let requestHeight = requestSize.height
        let scaleX = requestSize.scaleX
        let scaleY = requestSize.scaleY
        let requestPadding = max(2, 24 / max(scaleX, scaleY))
        let points = overviewWGS84Points(for: location)
        guard let viewport = NiuAmapStaticMapProjection.fittedViewport(
            pointsWGS84: points, width: Double(requestWidth), height: Double(requestHeight), padding: requestPadding
        ) else { return nil }
        let centerGcj = NiuAmapWeb.roundedGcj02Coordinate(viewport.centerGcj02)
        let overviewZoom = max(1, viewport.zoom + min(0, mapZoomStep))
        guard let centerWorld = NiuAmapStaticMapProjection.worldPoint(forGcj02: centerGcj, zoom: overviewZoom) else {
            return nil
        }
        return NiuAmapBasemapRequestPlan(
            following: false, zoom: overviewZoom, centerGcj02: centerGcj,
            requestWidth: requestWidth, requestHeight: requestHeight,
            originWorldX: centerWorld.x - Double(requestWidth) / 2,
            originWorldY: centerWorld.y - Double(requestHeight) / 2,
            scaleX: scaleX, scaleY: scaleY
        )
    }

    private func isValidAmapStaticMapImageData(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(8))
        if bytes.count >= 8, Array(bytes.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
            return true
        }
        if bytes.count >= 3, Array(bytes.prefix(3)) == [0xFF, 0xD8, 0xFF] {
            return true
        }
        return false
    }

    private func requestAmapBasemapIfNeeded(plan: NiuAmapBasemapRequestPlan, now: TimeInterval) {
        guard isRunning, !previewSuspended, mode == .liveMap,
              routeServiceProvider == .amap, amapConsent, !amapKey.isEmpty,
              !amapBasemapInFlight,
              now - amapBasemapLastAttemptAt >= amapBasemapMinimumInterval,
              now >= amapBasemapRetryAfter else { return }
        let key = amapKey
        let highDensity = plan.zoom < 17 && now >= amapStandardUntil
        guard let url = NiuAmapWeb.staticMapURL(centerGcj02: plan.centerGcj02, zoom: plan.zoom,
                                                width: plan.requestWidth, height: plan.requestHeight,
                                                key: key, highDensity: highDensity) else { return }
        let token = amapBasemapGeneration
        let configGeneration = routingConfigGeneration
        let sessionGeneration = generation
        let routeGeneration = destinationRequestGeneration
        amapBasemapInFlight = true
        amapBasemapLastAttemptAt = now
        amapBasemapTask = amapClient.fetch(url, timeout: 8,
                                           maximumBytes: NiuAmapWeb.maximumStaticMapBytes) { [weak self] result in
            guard let self,
                  token == self.amapBasemapGeneration,
                  configGeneration == self.routingConfigGeneration,
                  sessionGeneration == self.generation,
                  routeGeneration == self.destinationRequestGeneration,
                  self.isRunning, !self.previewSuspended, self.mode == .liveMap,
                  self.routeServiceProvider == .amap, self.amapConsent,
                  self.amapKey == key else { return }
            self.amapBasemapInFlight = false
            self.amapBasemapTask = nil
            func failed() {
                // Retain normal backoff and consent checks. Retry at 1x for the next five minutes.
                if highDensity { self.amapStandardUntil = self.clock() + 300 }
                self.handleAmapBasemapFailure()
            }
            switch result {
            case .failure:
                failed()
            case .success(let data):
                guard self.isValidAmapStaticMapImageData(data),
                      let image = UIImage(data: data),
                      let cgImage = image.cgImage,
                      (cgImage.width == plan.requestWidth && cgImage.height == plan.requestHeight) ||
                        (highDensity && cgImage.width == 2 * plan.requestWidth &&
                         cgImage.height == 2 * plan.requestHeight) else {
                    failed()
                    return
                }
                self.amapBasemap = NiuAmapBasemap(
                    image: image, zoom: plan.zoom,
                    originWorldX: plan.originWorldX, originWorldY: plan.originWorldY,
                    width: Double(plan.requestWidth), height: Double(plan.requestHeight),
                    scaleX: plan.scaleX, scaleY: plan.scaleY,
                    following: plan.following
                )
                self.amapBasemapNightImage = nil
                self.amapBasemapBackoff = 0
                self.amapBasemapRetryAfter = 0
                self.amapBasemapFallbackActive = false
                self.lastReuseStatusKey = nil
                self.pendingExplicitMapRefresh = true
                self.requestImmediateMapRefresh()
            }
        }
    }

    private func handleAmapBasemapFailure() {
        amapBasemapInFlight = false
        amapBasemapTask = nil
        amapBasemapBackoff = min(60, amapBasemapBackoff == 0 ? 4 : amapBasemapBackoff * 2)
        amapBasemapRetryAfter = clock() + amapBasemapBackoff
        amapBasemapFallbackActive = true
        lastReuseStatusKey = nil
        pendingExplicitMapRefresh = true
        requestImmediateMapRefresh()
    }

    private func handleAmapMapTick(token: UUID, location: CLLocation, now: TimeInterval) {
        let snapshot = currentSnapshot
        let following = isNavigationFollowing && hasSelectedRoute
        let currentWGS = NiuGeoPoint(latitude: location.coordinate.latitude,
                                     longitude: location.coordinate.longitude)
        let destinationWGS = destination.map {
            NiuGeoPoint(latitude: $0.placemark.coordinate.latitude,
                        longitude: $0.placemark.coordinate.longitude)
        }
        let routeActive = hasSelectedRoute
        let progress = following ? currentRouteProgress(for: location) : nil
        let heading = following ? navigationHeading(for: location, progress: progress) : 0
        let basemapUsable: Bool
        var needsBasemapPrefetch = false
        if let basemap = amapBasemap, basemap.following == following {
            if following {
                let usable = NiuAmapStaticMapProjection.followingBasemapCovers(
                    riderWGS84: currentWGS, headingDegrees: heading,
                    targetWidth: Double(targetSize.width), targetHeight: Double(targetSize.height),
                    basemapZoom: basemap.zoom,
                    basemapOriginX: basemap.originWorldX, basemapOriginY: basemap.originWorldY,
                    basemapWidth: basemap.width, basemapHeight: basemap.height,
                    scale: basemap.scaleX, margin: 2
                )
                let prefetchCovered = NiuAmapStaticMapProjection.followingBasemapCovers(
                    riderWGS84: currentWGS, headingDegrees: heading,
                    targetWidth: Double(targetSize.width), targetHeight: Double(targetSize.height),
                    basemapZoom: basemap.zoom,
                    basemapOriginX: basemap.originWorldX, basemapOriginY: basemap.originWorldY,
                    basemapWidth: basemap.width, basemapHeight: basemap.height,
                    scale: basemap.scaleX, margin: 55
                )
                basemapUsable = usable
                needsBasemapPrefetch = !prefetchCovered
            } else {
                let usable = overviewBasemapCovers(basemap, current: currentWGS, destination: destinationWGS)
                basemapUsable = usable
                needsBasemapPrefetch = !usable
            }
        } else {
            basemapUsable = false
            needsBasemapPrefetch = true
        }
        if needsBasemapPrefetch, amapConsent, !amapKey.isEmpty, !amapBasemapInFlight,
           now - amapBasemapLastAttemptAt >= amapBasemapMinimumInterval,
           now >= amapBasemapRetryAfter,
           let plan = makeAmapBasemapPlan(following: following, location: location,
                                          heading: heading, snapshot: snapshot, now: now) {
            requestAmapBasemapIfNeeded(plan: plan, now: now)
        }
        let cachedLocation = lastSnapshotLocation
        let headingClose = !following || lastAmapRenderHeading.map {
            abs(NiuNavigationGeometry.angularDelta(from: $0, to: heading)) < 2
        } ?? false
        let reuseDistance: Double = following ? 1.5 : 8
        let canReuseFrame = !pendingExplicitMapRefresh &&
            lastSnapshotBuffer != nil &&
            lastSnapshotWasRoute == routeActive &&
            lastAmapRenderUsedBasemap == basemapUsable &&
            cachedLocation.map { location.distance(from: $0) < reuseDistance } == true &&
            headingClose
        if canReuseFrame, let existing = lastSnapshotBuffer {
            let statusKey = mapStatusCacheKey(location: location, snapshot: snapshot)
            if statusKey != lastReuseStatusKey {
                lastReuseStatusKey = statusKey
                let status = routeStatusText(at: location)
                let changed = statusText != status
                statusText = status
                lock.withLock {
                    latestBuffer = existing
                    latestBufferAt = now
                }
                if changed {
                    onStatus?(status)
                    if !isBackgroundExecution {
                        let image = latestImageFromBuffer()
                        onPreviewImage?(image, status)
                    }
                }
            } else {
                lock.withLock {
                    latestBuffer = existing
                    latestBufferAt = now
                }
            }
            return
        }
        let cadence: TimeInterval
        if following && basemapUsable {
            cadence = max(0.17, min(0.5, Double(NiuMapCadence.milliseconds(speedKmh: snapshot.speedKmh)) / 1000))
        } else {
            cadence = max(1.5, Double(NiuMapCadence.milliseconds(speedKmh: snapshot.speedKmh)) / 1000 * 3)
        }
        guard pendingExplicitMapRefresh || now - lastMapRenderAt >= cadence else { return }
        renderAmapMapFrame(token: token, location: location, snapshot: snapshot, now: now,
                           following: following, heading: heading,
                           currentWGS: currentWGS, destinationWGS: destinationWGS,
                           routeActive: routeActive, basemapUsable: basemapUsable)
    }

    private func renderAmapMapFrame(token: UUID, location: CLLocation, snapshot: NiuRideSnapshot, now: TimeInterval,
                                    following: Bool, heading: Double,
                                    currentWGS: NiuGeoPoint, destinationWGS: NiuGeoPoint?,
                                    routeActive: Bool, basemapUsable: Bool) {
        let usedBasemap = basemapUsable ? amapBasemap : nil
        amapBasemapFallbackActive = usedBasemap == nil
        let isDark = mapInterfaceStyle == .dark
        let fallbackColor: UIColor = isDark
            ? UIColor(red: 0.07, green: 0.075, blue: 0.09, alpha: 1)
            : UIColor(red: 0.93, green: 0.94, blue: 0.95, alpha: 1)
        var baseImageForScene: UIImage?
        var drawBase: ((CGContext, UIImage) -> Void)?
        let project: (NiuGeoPoint) -> CGPoint
        if let basemap = usedBasemap {
            baseImageForScene = isDark ? nightBasemapImage(for: basemap.image) : basemap.image
            if following {
                let riderWorld = NiuAmapStaticMapProjection.worldPoint(forWGS84: currentWGS, zoom: basemap.zoom)
                    ?? NiuMapProjectedPoint(x: basemap.originWorldX + basemap.width / 2,
                                            y: basemap.originWorldY + basemap.height / 2)
                let anchor = NiuAmapStaticMapProjection.followingAnchor(width: Double(targetSize.width),
                                                                       height: Double(targetSize.height))
                let scale = basemap.scaleX
                let affine = NiuAmapStaticMapProjection.followingAffine(riderWorld: riderWorld,
                                                                       headingDegrees: heading,
                                                                       anchor: anchor, scale: scale)
                let cgAffine = CGAffineTransform(a: CGFloat(affine.a), b: CGFloat(affine.b),
                                                 c: CGFloat(affine.c), d: CGFloat(affine.d),
                                                 tx: CGFloat(affine.tx), ty: CGFloat(affine.ty))
                project = { point in
                    guard let world = NiuAmapStaticMapProjection.worldPoint(forWGS84: point, zoom: basemap.zoom) else {
                        return CGPoint(x: -10000, y: -10000)
                    }
                    let mapped = affine.apply(world)
                    return CGPoint(x: mapped.x, y: mapped.y)
                }
                drawBase = { cg, image in
                    cg.saveGState()
                    cg.interpolationQuality = .high
                    cg.concatenate(cgAffine)
                    image.draw(in: CGRect(x: basemap.originWorldX, y: basemap.originWorldY,
                                          width: basemap.width, height: basemap.height))
                    cg.restoreGState()
                }
            } else {
                let scale = CGFloat(max(1, mapZoomFactor))
                let frame = CGRect(origin: .zero, size: targetSize)
                let bounds = frame.insetBy(dx: frame.width * (1 - scale) / 2, dy: frame.height * (1 - scale) / 2)
                project = { point in
                    guard let world = NiuAmapStaticMapProjection.worldPoint(forWGS84: point, zoom: basemap.zoom) else {
                        return CGPoint(x: -10000, y: -10000)
                    }
                    return CGPoint(x: bounds.minX + CGFloat((world.x - basemap.originWorldX) * basemap.scaleX) * scale,
                                   y: bounds.minY + CGFloat((world.y - basemap.originWorldY) * basemap.scaleY) * scale)
                }
                drawBase = { cg, image in cg.interpolationQuality = .high; image.draw(in: bounds) }
            }
        } else if following {
            let zoom = max(1, min(0, mapZoomStep) + NiuAmapStaticMapProjection.followingZoom(
                latitude: currentWGS.latitude,
                targetHeightPixels: Double(targetSize.height),
                speedKmh: snapshot.speedKmh
            ))
            let riderWorld = NiuAmapStaticMapProjection.worldPoint(forWGS84: currentWGS, zoom: zoom)
                ?? NiuMapProjectedPoint(x: 0, y: 0)
            let anchor = NiuAmapStaticMapProjection.followingAnchor(width: Double(targetSize.width),
                                                                   height: Double(targetSize.height))
            let scale = NiuAmapStaticMapProjection.followingPixelsPerWorldPixel(
                latitude: currentWGS.latitude, zoom: zoom,
                targetWidth: Double(targetSize.width), targetHeight: Double(targetSize.height),
                speedKmh: snapshot.speedKmh
            ) * max(1, mapZoomFactor)
            let affine = NiuAmapStaticMapProjection.followingAffine(riderWorld: riderWorld,
                                                                   headingDegrees: heading,
                                                                   anchor: anchor, scale: scale)
            project = { point in
                guard let world = NiuAmapStaticMapProjection.worldPoint(forWGS84: point, zoom: zoom) else {
                    return CGPoint(x: -10000, y: -10000)
                }
                let mapped = affine.apply(world)
                return CGPoint(x: mapped.x, y: mapped.y)
            }
        } else {
            let points = overviewWGS84Points(for: location)
            let viewport = NiuAmapStaticMapProjection.fittedViewport(
                pointsWGS84: points, width: Double(targetSize.width),
                height: Double(targetSize.height), padding: 24
            )
            let cx = Double(targetSize.width) / 2
            let cy = Double(targetSize.height) / 2
            let scale = mapZoomFactor
            project = { point in
                guard let viewport, let mapped = viewport.screenPoint(forWGS84: point) else {
                    return CGPoint(x: -10000, y: -10000)
                }
                return CGPoint(x: cx + (mapped.x - cx) * scale, y: cy + (mapped.y - cy) * scale)
            }
        }
        let mapImage = renderMapImage(
            baseImage: baseImageForScene,
            drawBaseImage: drawBase,
            backgroundFill: usedBasemap == nil ? fallbackColor : nil,
            options: routeOptions, selectedIndex: selectedRouteIndex,
            current: currentWGS, destination: destinationWGS,
            following: following, provider: .amap, project: project
        )
        let hudModel: NiuNavigationHUDModel?
        let hudSignature: NiuNavigationModelSignature?
        let finalImage: UIImage
        if following, let geometry = routeNavigationGeometry {
            let model = makeNavigationHUDModel(snapshot: snapshot, location: location,
                                                geometry: geometry, now: now)
            hudModel = model
            hudSignature = navigationModelSignature(snapshot: snapshot, location: location, now: now)
            finalImage = model.map { drawNavigationHUD(on: mapImage, model: $0) } ?? mapImage
        } else {
            hudModel = nil
            hudSignature = nil
            finalImage = drawOverviewInfoBoxes(on: mapImage, size: targetSize)
        }
        guard let cgImage = finalImage.cgImage,
              let buffer = NiuPixelBufferRenderer.render(
                image: cgImage, width: Int(targetSize.width), height: Int(targetSize.height)) else { return }
        lastMapRenderAt = now
        lastSnapshotLocation = location
        lastSnapshotWasRoute = routeActive
        lastSnapshotBuffer = buffer
        lastNavigationBaseImage = following ? mapImage : nil
        lastInfoBoxBaseImage = following ? nil : mapImage
        lastNavigationHUDModel = hudModel
        lastNavigationModelSignature = hudSignature
        lastAmapRenderHeading = following ? heading : nil
        lastAmapRenderUsedBasemap = usedBasemap != nil
        pendingExplicitMapRefresh = false
        let status = routeStatusText(at: location)
        statusText = status
        lock.withLock { latestBuffer = buffer; latestBufferAt = now }
        onStatus?(status)
        onFrame?(buffer)
        if !isBackgroundExecution { onPreviewImage?(finalImage, status) }
    }

    /// Convert the source tile once, before rotation, route, markers and HUD.
    private func nightBasemapImage(for image: UIImage) -> UIImage {
        if let cached = amapBasemapNightImage { return cached }
        guard let source = image.cgImage,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: source.width, height: source.height,
                                  bitsPerComponent: 8, bytesPerRow: source.width * 4, space: space,
                                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { return image }
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        for i in stride(from: 0, to: ctx.bytesPerRow * source.height, by: 4) {
            let rgb = NiuAmapNightPalette.rgb(Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
            bytes[i] = UInt8(truncatingIfNeeded: rgb >> 16)
            bytes[i + 1] = UInt8(truncatingIfNeeded: rgb >> 8)
            bytes[i + 2] = UInt8(truncatingIfNeeded: rgb)
        }
        guard let cg = ctx.makeImage() else { return image }
        let result = UIImage(cgImage: cg, scale: image.scale, orientation: image.imageOrientation)
        amapBasemapNightImage = result
        return result
    }

    private func mapTick(token: UUID) {
        guard token == generation, isRunning, !previewSuspended, mode == .liveMap else { return }
        requestWeatherIfNeeded()
        let effectiveStyle = effectiveMapInterfaceStyle()
        if effectiveStyle != mapInterfaceStyle {
            mapInterfaceStyle = effectiveStyle
            invalidateMapAppearanceForExplicitRefresh()
        }
        if routeServiceProvider == .amap {
            refreshNavigationHUDIfNeeded()
        }
        stopVoiceIfStaleOrInactive()
        refreshStaleStatusIfNeeded()
        guard locationAuthorized else { return }
        guard let location = mapDisplayLocation else { return }
        let stale = latestLocation == nil || !currentSnapshot.hasFix || currentSnapshot.signalLost
        if showingLastMapPosition != stale {
            showingLastMapPosition = stale
            redrawCurrentMapInfoBoxes()
        }
        let now = clock()
        if routeServiceProvider == .amap {
            guard !snapshotInFlight else { return }
            handleAmapMapTick(token: token, location: location, now: now)
            return
        }
        let snapshot = currentSnapshot
        let routeActive = hasSelectedRoute
        if isNavigationFollowing, routeActive, let geometry = routeNavigationGeometry {
            handleAppleFollowingTick(token: token, location: location, snapshot: snapshot,
                                     geometry: geometry, now: now)
            return
        }
        if appleSchematicReason != nil || appleForegroundFreshSnapshotPending {
            appleSchematicReason = nil
            appleForegroundFreshSnapshotPending = false
            lastReuseStatusKey = nil
        }
        if isBackgroundExecution {
            if snapshotInFlight { cancelMapSnapshot() }
            return
        }
        if snapshotInFlight {
            if NiuAppleMapPolicy.isSnapshotStalled(startedAt: appleSnapshotStartedAt, now: now,
                                                     timeout: NiuAppleMapPolicy.foregroundFollowingRefreshTimeout) {
                onAppleMapDiagnostic?("总览快照超时")
                cancelMapSnapshot()
                mapBackoff = NiuAppleMapPolicy.nextBackoff(current: mapBackoff)
                nextMapAttemptAt = now + mapBackoff
                appleDisplayedKind = .none
                publishStatus("地图快照超时，将在 \(Int(mapBackoff)) 秒后重试。")
            }
            return
        }
        let cachedLocation = lastSnapshotLocation
        let reuseDistance = NiuAppleMapPolicy.reuseDistanceMeters(following: false)
        let hasReusableSnapshot = cachedLocation.map {
            lastSnapshotWasRoute == routeActive && location.distance(from: $0) < reuseDistance && lastSnapshotBuffer != nil
        } ?? false
        // 地图快照有网络开销：普通跟随至少间隔 1.5 秒；显式刷新绕过缓存与节流，但仍遵守退避。
        let cadence = max(1.5, Double(NiuMapCadence.milliseconds(speedKmh: snapshot.speedKmh)) / 1000 * 3)
        let decision = NiuMapRefreshPolicy.decide(NiuMapRefreshInput(
            hasAcceptedLocation: true,
            hasFix: snapshot.hasFix,
            signalLost: snapshot.signalLost,
            locationAuthorized: locationAuthorized,
            explicitRefreshPending: pendingExplicitMapRefresh,
            allowsStaleLocationRetry: true,
            snapshotInFlight: snapshotInFlight,
            hasReusableSnapshot: hasReusableSnapshot,
            throttleReady: now - lastMapRenderAt >= cadence,
            backoffReady: now >= nextMapAttemptAt
        ))
        switch decision {
        case .idle, .waitForBackoff:
            return
        case .reuseCachedSnapshot:
            // 静止或小幅移动时复用最近快照，不重复请求地图瓦片；只刷新帧新鲜度。
            guard let existing = lastSnapshotBuffer else { return }
            let statusKey = mapStatusCacheKey(location: location, snapshot: snapshot)
            if statusKey != lastReuseStatusKey {
                lastReuseStatusKey = statusKey
                let status = routeStatusText(at: location)
                let changed = statusText != status
                statusText = status
                lock.withLock {
                    latestBuffer = existing
                    latestBufferAt = now
                }
                if changed {
                    onStatus?(status)
                    if !isBackgroundExecution {
                        let image = latestImageFromBuffer()
                        onPreviewImage?(image, status)
                    }
                }
            } else {
                lock.withLock {
                    latestBuffer = existing
                    latestBufferAt = now
                }
            }
            return
        case .requestSnapshot:
            break
        }
        guard UIApplication.shared.applicationState == .active else { return }
        let request = MKMapSnapshotter.Options()
        let points = mapPoints(for: location)
        let aspect = targetSize.width / max(1, targetSize.height)
        guard let fitted = NiuMapBounds.fitted(points: points, aspectRatio: Double(aspect)) else { return }
        request.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: fitted.center.latitude, longitude: fitted.center.longitude),
            span: MKCoordinateSpan(latitudeDelta: min(180, fitted.latitudeDelta / mapZoomFactor),
                                       longitudeDelta: min(360, fitted.longitudeDelta / mapZoomFactor))
        )
        lastMapRenderAt = now
        mapRequestGeneration += 1
        let requestID = mapRequestGeneration
        snapshotInFlight = true
        appleSnapshotStartedAt = now
        appleSnapshotRequestLocation = location
        appleSnapshotActiveTimeout = nil
        request.size = targetSize
        request.scale = 1
        request.showsBuildings = false
        request.mapType = .standard
        request.traitCollection = UITraitCollection(userInterfaceStyle: mapInterfaceStyle)
        let snapshotter = MKMapSnapshotter(options: request)
        activeSnapshotter = snapshotter
        snapshotter.start(with: renderQueue) { [weak self] snap, error in
            DispatchQueue.main.async { [weak self] in
                autoreleasepool {
                    guard let self, requestID == self.mapRequestGeneration, token == self.generation,
                          self.isRunning, self.mode == .liveMap else { return }
                    self.snapshotInFlight = false
                    self.activeSnapshotter = nil
                    self.appleSnapshotStartedAt = nil
                    self.appleSnapshotRequestLocation = nil
                    self.appleSnapshotActiveTimeout = nil
                    if let error {
                        self.mapBackoff = NiuAppleMapPolicy.nextBackoff(current: self.mapBackoff)
                        self.nextMapAttemptAt = self.clock() + self.mapBackoff
                        self.publishStatus("地图暂时不可用（可能离线或网络受限）：\(error.localizedDescription)。将在 \(Int(self.mapBackoff)) 秒后重试。")
                        return
                    }
                    guard let snap else {
                        self.mapBackoff = NiuAppleMapPolicy.nextBackoff(current: self.mapBackoff)
                        self.nextMapAttemptAt = self.clock() + self.mapBackoff
                        self.publishStatus("地图快照未返回结果，稍后重试。")
                        return
                    }
                    // 完成时用最新定位画标记，但缓存按请求时的位置记录，避免移动中错配。
                    let markerLocation = self.latestLocation ?? location
                    let markerPoint = NiuGeoPoint(latitude: markerLocation.coordinate.latitude,
                                                  longitude: markerLocation.coordinate.longitude)
                    let destinationPoint = self.destination.map {
                        NiuGeoPoint(latitude: $0.placemark.coordinate.latitude,
                                    longitude: $0.placemark.coordinate.longitude)
                    }
                    let selectedProvider = self.routeOptions.indices.contains(self.selectedRouteIndex)
                        ? self.routeOptions[self.selectedRouteIndex].provider
                        : self.routeOptions.first?.provider
                    let renderSize = self.targetSize
                    let baseImage = self.renderMapImage(
                        baseImage: snap.image,
                        drawBaseImage: { _, image in image.draw(in: CGRect(origin: .zero, size: renderSize)) },
                        backgroundFill: nil,
                        options: self.routeOptions,
                        selectedIndex: self.selectedRouteIndex,
                        current: markerPoint,
                        destination: destinationPoint,
                        following: false,
                        provider: selectedProvider,
                        project: { point in
                            snap.point(for: CLLocationCoordinate2D(latitude: point.latitude,
                                                                   longitude: point.longitude))
                        }
                    )
                    let finalImage = self.drawOverviewInfoBoxes(on: baseImage, size: self.targetSize)
                    guard let cgImage = finalImage.cgImage,
                          let buffer = NiuPixelBufferRenderer.render(
                            image: cgImage, width: Int(self.targetSize.width), height: Int(self.targetSize.height))
                    else {
                        self.mapBackoff = NiuAppleMapPolicy.nextBackoff(current: self.mapBackoff)
                        self.nextMapAttemptAt = self.clock() + self.mapBackoff
                        self.publishStatus("地图快照渲染失败。将在 \(Int(self.mapBackoff)) 秒后重试。")
                        return
                    }
                    self.storeAppleRawSnapshot(snap, requestLocation: location,
                                               capturedAt: self.clock(), following: false)
                    self.mapBackoff = 0
                    self.nextMapAttemptAt = 0
                    self.lastMapRenderAt = self.clock()
                    self.lastSnapshotLocation = location
                    self.lastSnapshotWasRoute = self.hasSelectedRoute
                    self.lastSnapshotBuffer = buffer
                    self.lastNavigationBaseImage = nil
                    self.lastInfoBoxBaseImage = baseImage
                    self.lastNavigationHUDModel = nil
                    self.lastNavigationModelSignature = nil
                    self.appleDisplayedKind = .none
                    self.lastCachedBasemapRenderLocation = nil
                    self.pendingExplicitMapRefresh = false
                    let status = self.routeStatusText(at: markerLocation)
                    self.statusText = status
                    self.lock.withLock { self.latestBuffer = buffer; self.latestBufferAt = self.clock() }
                    self.onStatus?(status)
                    self.onFrame?(buffer)
                    if !self.isBackgroundExecution { self.onPreviewImage?(finalImage, status) }
                }
            }
        }
    }

    private func handleAppleFollowingTick(token: UUID, location: CLLocation, snapshot: NiuRideSnapshot,
                                          geometry: NiuRouteGeometry, now: TimeInterval) {
        let backgrounded = isBackgroundExecution
        let applicationActive = !backgrounded && UIApplication.shared.applicationState == .active

        if backgrounded {
            if snapshotInFlight { cancelMapSnapshot() }
            appleForegroundFreshSnapshotPending = false
            // Reuse the already rendered image only while the marker is still nearby.
            // Never request or project MapKit snapshots from the background.
            if let cache = appleCachedRawSnapshot, cache.isFollowing,
               cache.routeRevision == routeGeometryRevision, cache.selectedRouteIndex == selectedRouteIndex,
               appleSnapshotCacheMatchesCurrentConfiguration(cache),
               now >= cache.capturedAt, now - cache.capturedAt <= NiuAppleSnapshotCachePolicy.maximumAgeSeconds,
               let marker = lastCachedBasemapRenderLocation ?? lastSnapshotLocation,
               location.distance(from: marker) <= NiuAppleMapPolicy.overviewReuseDistanceMeters,
               appleDisplayedKind == .basemap || appleDisplayedKind == .cachedBasemap,
               lastNavigationBaseImage != nil, lastSnapshotBuffer != nil {
                appleDisplayedKind = .cachedBasemap
                refreshNavigationHUDIfNeeded()
                if let existing = lastSnapshotBuffer {
                    lock.withLock { latestBuffer = existing; latestBufferAt = now }
                }
                return
            }
            renderAppleSchematicIfNeeded(token: token, location: location, snapshot: snapshot,
                                         geometry: geometry, now: now, reason: .background)
            return
        }

        guard applicationActive else { return }
        let activeTimeout = appleSnapshotActiveTimeout ?? NiuAppleMapPolicy.followingSnapshotTimeout(
            hasDisplayedBasemap: appleDisplayedKind == .basemap)
        if snapshotInFlight, NiuAppleMapPolicy.isSnapshotStalled(startedAt: appleSnapshotStartedAt,
                                                                 now: now, timeout: activeTimeout) {
            cancelMapSnapshot()
            applyAppleFollowingSnapshotFailureBackoff(now: now, reason: "跟随快照超时")
        }

        let cachedReusable = isAppleRawSnapshotCacheReusable(at: location, now: now)
        if (appleDisplayedKind == .basemap || appleDisplayedKind == .cachedBasemap), !cachedReusable {
            // Bounded cache expired or no longer matches route/style/size/permission/foreground.
            appleDisplayedKind = .none
            appleSchematicReason = nil
            lastNavigationBaseImage = nil
            lastNavigationHUDModel = nil
            lastNavigationModelSignature = nil
            lastCachedBasemapRenderLocation = nil
            lastSnapshotBuffer = nil
            lastReuseStatusKey = nil
        }

        var hasDisplayedBasemap = (appleDisplayedKind == .basemap || appleDisplayedKind == .cachedBasemap) &&
            lastSnapshotBuffer != nil && lastNavigationBaseImage != nil
        if !hasDisplayedBasemap, applicationActive, cachedReusable {
            if renderAppleFollowingFromCachedSnapshot(token: token, location: location, snapshot: snapshot,
                                                      geometry: geometry, now: now) {
                hasDisplayedBasemap = true
            }
        }

        let backoffPending = now < nextMapAttemptAt
        let mode = NiuAppleFollowingFallbackPolicy.decide(NiuAppleFollowingFallbackInput(
            isFollowing: isNavigationFollowing,
            hasRoute: hasSelectedRoute && routeNavigationGeometry != nil,
            hasLocation: true,
            isBackgrounded: false,
            isApplicationActive: applicationActive,
            hasDisplayedBasemap: hasDisplayedBasemap,
            foregroundFreshSnapshotPending: appleForegroundFreshSnapshotPending,
            snapshotInFlight: snapshotInFlight,
            snapshotBackoffPending: backoffPending
        ))

        switch mode {
        case .idle:
            return
        case .basemap:
            if cachedReusable {
                let moved = (lastCachedBasemapRenderLocation ?? lastSnapshotLocation).map {
                    $0.distance(from: location) >= NiuAppleMapPolicy.reuseDistanceMeters(following: true)
                } ?? true
                if moved, renderAppleFollowingFromCachedSnapshot(token: token, location: location, snapshot: snapshot,
                                                                 geometry: geometry, now: now) {
                    hasDisplayedBasemap = true
                } else {
                    refreshNavigationHUDIfNeeded()
                }
            } else {
                refreshNavigationHUDIfNeeded()
            }
            let statusKey = mapStatusCacheKey(location: location, snapshot: snapshot)
            if statusKey != lastReuseStatusKey {
                lastReuseStatusKey = statusKey
                let status = routeStatusText(at: location)
                let changed = statusText != status
                statusText = status
                if changed {
                    onStatus?(status)
                    if !backgrounded {
                        let image = latestImageFromBuffer()
                        onPreviewImage?(image, status)
                    }
                }
            }
        case .schematic(let reason):
            renderAppleSchematicIfNeeded(token: token, location: location, snapshot: snapshot,
                                         geometry: geometry, now: now, reason: reason)
        }

        let cadence = max(1.5, Double(NiuMapCadence.milliseconds(speedKmh: snapshot.speedKmh)) / 1000 * 3)
        let reuseDistance = NiuAppleMapPolicy.reuseDistanceMeters(following: true)
        let cachedLocation = lastSnapshotLocation
        let hasReusableSnapshot = mode == .basemap && appleDisplayedKind == .basemap && hasDisplayedBasemap &&
            cachedLocation.map {
                lastSnapshotWasRoute && location.distance(from: $0) < reuseDistance && lastSnapshotBuffer != nil
            } == true
        let explicitRefresh = pendingExplicitMapRefresh || appleForegroundFreshSnapshotPending
        let decision = NiuMapRefreshPolicy.decide(NiuMapRefreshInput(
            hasAcceptedLocation: true,
            hasFix: snapshot.hasFix,
            signalLost: snapshot.signalLost,
            locationAuthorized: locationAuthorized,
            explicitRefreshPending: explicitRefresh,
            allowsStaleLocationRetry: applicationActive,
            snapshotInFlight: snapshotInFlight,
            hasReusableSnapshot: hasReusableSnapshot,
            throttleReady: now - lastMapRenderAt >= cadence,
            backoffReady: !backoffPending
        ))
        switch decision {
        case .requestSnapshot:
            guard applicationActive else { return }
            if startAppleFollowingSnapshot(token: token, location: location, now: now) {
                appleForegroundFreshSnapshotPending = false
            }
        case .reuseCachedSnapshot:
            guard let existing = lastSnapshotBuffer else { return }
            let statusKey = mapStatusCacheKey(location: location, snapshot: snapshot)
            if statusKey != lastReuseStatusKey {
                lastReuseStatusKey = statusKey
                let status = routeStatusText(at: location)
                let changed = statusText != status
                statusText = status
                lock.withLock { latestBuffer = existing; latestBufferAt = now }
                if changed {
                    onStatus?(status)
                    if !backgrounded {
                        let image = latestImageFromBuffer()
                        onPreviewImage?(image, status)
                    }
                }
            } else {
                lock.withLock { latestBuffer = existing; latestBufferAt = now }
            }
        case .idle, .waitForBackoff:
            break
        }
    }

    private func appleSnapshotCacheMatchesCurrentConfiguration(_ cache: NiuAppleRawSnapshotCache) -> Bool {
        routeServiceProvider == .apple &&
            cache.provider == .apple &&
            cache.zoomStep == mapZoomStep &&
            cache.size == targetSize &&
            cache.isDark == (mapInterfaceStyle == .dark)
    }

    private func isAppleRawSnapshotCacheReusable(at location: CLLocation, now: TimeInterval) -> Bool {
        guard let cache = appleCachedRawSnapshot else { return false }
        let foreground = !isBackgroundExecution && UIApplication.shared.applicationState == .active
        guard foreground, locationAuthorized, appleSnapshotCacheMatchesCurrentConfiguration(cache) else { return false }
        let point = cache.snapshot.point(for: location.coordinate)
        guard CGRect(origin: .zero, size: targetSize).insetBy(dx: 10, dy: 10).contains(point) else { return false }
        let cachedLocation = CLLocation(latitude: cache.requestLatitude, longitude: cache.requestLongitude)
        return NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
            configMatches: appleSnapshotCacheMatchesCurrentConfiguration(cache),
            locationAuthorized: locationAuthorized,
            isForeground: foreground,
            ageSeconds: now - cache.capturedAt,
            distanceMeters: location.distance(from: cachedLocation)
        ))
    }

    private func storeAppleRawSnapshot(_ snapshot: MKMapSnapshotter.Snapshot,
                                       requestLocation: CLLocation,
                                       capturedAt: TimeInterval,
                                       following: Bool, heading: Double = 0) {
        guard routeServiceProvider == .apple else { return }
        appleCachedRawSnapshot = NiuAppleRawSnapshotCache(
            snapshot: snapshot,
            capturedAt: capturedAt,
            requestLatitude: requestLocation.coordinate.latitude,
            requestLongitude: requestLocation.coordinate.longitude,
            routeRevision: routeGeometryRevision,
            selectedRouteIndex: selectedRouteIndex,
            provider: .apple,
            isDark: mapInterfaceStyle == .dark,
            size: targetSize,
            isFollowing: following,
            zoomStep: mapZoomStep,
            heading: heading
        )
    }

    @discardableResult
    private func renderAppleFollowingFromCachedSnapshot(token: UUID, location: CLLocation, snapshot: NiuRideSnapshot,
                                                        geometry: NiuRouteGeometry, now: TimeInterval) -> Bool {
        guard token == generation, isRunning, !previewSuspended, mode == .liveMap,
              routeServiceProvider == .apple, isNavigationFollowing, hasSelectedRoute,
              !isBackgroundExecution,
              let cache = appleCachedRawSnapshot,
              isAppleRawSnapshotCacheReusable(at: location, now: now) else { return false }
        let currentWGS = NiuGeoPoint(latitude: location.coordinate.latitude,
                                     longitude: location.coordinate.longitude)
        let destinationWGS = destination.map {
            NiuGeoPoint(latitude: $0.placemark.coordinate.latitude,
                        longitude: $0.placemark.coordinate.longitude)
        }
        let renderSize = targetSize
        let baseImage = renderMapImage(
            baseImage: cache.snapshot.image,
            drawBaseImage: { _, image in image.draw(in: CGRect(origin: .zero, size: renderSize)) },
            backgroundFill: nil,
            options: routeOptions,
            selectedIndex: selectedRouteIndex,
            current: currentWGS,
            destination: destinationWGS,
            following: true,
            provider: .apple,
            markerRotation: navigationHeading(for: location, progress: currentRouteProgress(for: location)) - cache.heading,
            project: { point in
                cache.snapshot.point(for: CLLocationCoordinate2D(latitude: point.latitude,
                                                                 longitude: point.longitude))
            }
        )
        let model = makeNavigationHUDModel(snapshot: snapshot, location: location, geometry: geometry, now: now)
        let finalImage = model.map { drawNavigationHUD(on: baseImage, model: $0) } ?? baseImage
        guard let cgImage = finalImage.cgImage,
              let buffer = NiuPixelBufferRenderer.render(
                image: cgImage, width: Int(renderSize.width), height: Int(renderSize.height)) else { return false }
        lastNavigationBaseImage = baseImage
        lastInfoBoxBaseImage = nil
        lastNavigationHUDModel = model
        lastNavigationModelSignature = navigationModelSignature(snapshot: snapshot, location: location, now: now)
        lastCachedBasemapRenderLocation = location
        appleDisplayedKind = .cachedBasemap
        appleSchematicReason = nil
        lastAppleSchematicSignature = nil
        lastSnapshotBuffer = buffer
        let renderedStatus = routeStatusText(at: location)
        statusText = renderedStatus
        lastReuseStatusKey = mapStatusCacheKey(location: location, snapshot: snapshot)
        lock.withLock { latestBuffer = buffer; latestBufferAt = now }
        onStatus?(renderedStatus)
        onFrame?(buffer)
        if !isBackgroundExecution { onPreviewImage?(finalImage, renderedStatus) }
        return true
    }

    @discardableResult
    private func startAppleFollowingSnapshot(token: UUID, location: CLLocation, now: TimeInterval) -> Bool {
        guard isRunning, !previewSuspended, mode == .liveMap, routeServiceProvider == .apple,
              isNavigationFollowing, hasSelectedRoute, !isBackgroundExecution,
              UIApplication.shared.applicationState == .active,
              location.coordinate.latitude.isFinite, location.coordinate.longitude.isFinite else { return false }
        let request = MKMapSnapshotter.Options()
        let point = NiuGeoPoint(latitude: location.coordinate.latitude,
                                longitude: location.coordinate.longitude)
        let progress = currentRouteProgress(for: location)
        let heading = navigationHeading(for: location, progress: progress)
        let centerPoint = NiuNavigationGeometry.offsetCoordinate(from: point, headingDegrees: heading,
                                                                distanceMeters: 55 / mapZoomFactor)
        // A plain region avoids a second identical camera request on a cold/failed map.
        let useRegion = mapBackoff > 0
        let center = CLLocationCoordinate2D(latitude: centerPoint.latitude, longitude: centerPoint.longitude)
        if useRegion {
            let height = NiuAppleMapPolicy.schematicVisibleMeters / mapZoomFactor
            request.region = MKCoordinateRegion(center: center, latitudinalMeters: height,
                                                longitudinalMeters: height * Double(targetSize.width / max(1, targetSize.height)))
        } else {
            request.camera = MKMapCamera(lookingAtCenter: center, fromDistance: 480 / mapZoomFactor,
                                         pitch: 0, heading: heading)
        }
        let mapHeading = useRegion ? 0 : heading
        if appleDisplayedKind != .basemap {
            onAppleMapDiagnostic?(useRegion ? "重试区域快照" : "加载跟随快照")
        }
        let liveBasemapDisplayed = appleDisplayedKind == .basemap &&
            lastSnapshotBuffer != nil && lastNavigationBaseImage != nil
        let timeout = NiuAppleMapPolicy.followingSnapshotTimeout(hasDisplayedBasemap: liveBasemapDisplayed)
        lastMapRenderAt = now
        mapRequestGeneration += 1
        let requestID = mapRequestGeneration
        snapshotInFlight = true
        appleSnapshotStartedAt = now
        appleSnapshotRequestLocation = location
        appleSnapshotActiveTimeout = timeout
        pendingExplicitMapRefresh = false
        request.size = targetSize
        request.scale = 1
        request.showsBuildings = false
        request.mapType = .standard
        request.traitCollection = UITraitCollection(userInterfaceStyle: mapInterfaceStyle)
        let snapshotter = MKMapSnapshotter(options: request)
        activeSnapshotter = snapshotter
        snapshotter.start(with: renderQueue) { [weak self] snap, error in
            DispatchQueue.main.async { [weak self] in
                autoreleasepool {
                    guard let self, requestID == self.mapRequestGeneration, token == self.generation,
                          self.isRunning, !self.previewSuspended, self.mode == .liveMap,
                          self.routeServiceProvider == .apple, self.isNavigationFollowing,
                          self.hasSelectedRoute else { return }
                    if self.isBackgroundExecution {
                        self.cancelMapSnapshot()
                        self.appleDisplayedKind = .none
                        self.appleSchematicReason = nil
                        self.requestImmediateMapRefresh()
                        return
                    }
                    self.snapshotInFlight = false
                    self.activeSnapshotter = nil
                    let finishedAt = self.clock()
                    let startedAt = self.appleSnapshotStartedAt
                    let requestLocation = self.appleSnapshotRequestLocation
                    let activeTimeout = self.appleSnapshotActiveTimeout
                    let markerLocation = self.latestLocation ?? location
                    let drift = requestLocation?.distance(from: markerLocation)
                    self.appleSnapshotStartedAt = nil
                    self.appleSnapshotRequestLocation = nil
                    self.appleSnapshotActiveTimeout = nil
                    if NiuAppleMapPolicy.isSnapshotCompletionStale(
                        startedAt: startedAt, now: finishedAt,
                        requestToLatestDistanceMeters: drift,
                        timeout: activeTimeout ?? NiuAppleMapPolicy.foregroundFollowingInitialTimeout) {
                        self.applyAppleFollowingSnapshotFailureBackoff(now: finishedAt, reason: "快照过期或位置偏移")
                        self.requestImmediateMapRefresh()
                        return
                    }
                    guard error == nil, let snap else {
                        let code = error.map { "code=\(($0 as NSError).code)" } ?? "无结果"
                        self.applyAppleFollowingSnapshotFailureBackoff(now: finishedAt, reason: "快照失败 \(code)")
                        self.requestImmediateMapRefresh()
                        return
                    }
                    let markerPoint = NiuGeoPoint(latitude: markerLocation.coordinate.latitude,
                                                  longitude: markerLocation.coordinate.longitude)
                    let destinationPoint = self.destination.map {
                        NiuGeoPoint(latitude: $0.placemark.coordinate.latitude,
                                    longitude: $0.placemark.coordinate.longitude)
                    }
                    let renderSize = self.targetSize
                    let baseImage = self.renderMapImage(
                        baseImage: snap.image,
                        drawBaseImage: { _, image in image.draw(in: CGRect(origin: .zero, size: renderSize)) },
                        backgroundFill: nil,
                        options: self.routeOptions,
                        selectedIndex: self.selectedRouteIndex,
                        current: markerPoint,
                        destination: destinationPoint,
                        following: true,
                        provider: .apple,
                        markerRotation: heading - mapHeading,
                        project: { point in
                            snap.point(for: CLLocationCoordinate2D(latitude: point.latitude,
                                                                   longitude: point.longitude))
                        }
                    )
                    let hudModel: NiuNavigationHUDModel?
                    let hudSignature: NiuNavigationModelSignature?
                    let finalImage: UIImage
                    if let geometry = self.routeNavigationGeometry {
                        let now = self.clock()
                        let snapshot = self.currentSnapshot
                        let model = self.makeNavigationHUDModel(snapshot: snapshot, location: markerLocation,
                                                                geometry: geometry, now: now)
                        hudModel = model
                        hudSignature = self.navigationModelSignature(snapshot: snapshot,
                                                                     location: markerLocation, now: now)
                        finalImage = model.map { self.drawNavigationHUD(on: baseImage, model: $0) } ?? baseImage
                    } else {
                        hudModel = nil
                        hudSignature = nil
                        finalImage = baseImage
                    }
                    guard let cgImage = finalImage.cgImage,
                          let buffer = NiuPixelBufferRenderer.render(
                            image: cgImage, width: Int(self.targetSize.width), height: Int(self.targetSize.height))
                    else {
                        self.applyAppleFollowingSnapshotFailureBackoff(now: finishedAt, reason: "快照渲染失败")
                        self.requestImmediateMapRefresh()
                        return
                    }
                    self.storeAppleRawSnapshot(snap, requestLocation: location,
                                               capturedAt: finishedAt, following: true, heading: mapHeading)
                    if self.appleDisplayedKind != .basemap {
                        self.onAppleMapDiagnostic?(useRegion ? "区域快照已恢复" : "跟随快照已就绪")
                    }
                    self.mapBackoff = 0
                    self.nextMapAttemptAt = 0
                    self.lastMapRenderAt = self.clock()
                    self.lastSnapshotLocation = location
                    self.lastSnapshotWasRoute = self.hasSelectedRoute
                    self.lastSnapshotBuffer = buffer
                    self.lastNavigationBaseImage = baseImage
                    self.lastInfoBoxBaseImage = nil
                    self.lastCachedBasemapRenderLocation = markerLocation
                    self.lastNavigationHUDModel = hudModel
                    self.lastNavigationModelSignature = hudSignature
                    self.appleDisplayedKind = .basemap
                    self.appleSchematicReason = nil
                    self.appleForegroundFreshSnapshotPending = false
                    self.lastAppleSchematicSignature = nil
                    self.lastReuseStatusKey = nil
                    self.pendingExplicitMapRefresh = false
                    let status = self.routeStatusText(at: markerLocation)
                    self.statusText = status
                    self.lock.withLock { self.latestBuffer = buffer; self.latestBufferAt = self.clock() }
                    self.onStatus?(status)
                    self.onFrame?(buffer)
                    if !self.isBackgroundExecution { self.onPreviewImage?(finalImage, status) }
                }
            }
        }
        return true
    }

    private func applyAppleFollowingSnapshotFailureBackoff(now: TimeInterval, reason: String) {
        onAppleMapDiagnostic?(reason)
        snapshotInFlight = false
        activeSnapshotter = nil
        appleSnapshotStartedAt = nil
        appleSnapshotRequestLocation = nil
        appleSnapshotActiveTimeout = nil
        mapBackoff = NiuAppleMapPolicy.nextBackoff(current: mapBackoff)
        nextMapAttemptAt = now + mapBackoff
        if appleDisplayedKind == .basemap {
            if appleCachedRawSnapshot != nil {
                appleDisplayedKind = .cachedBasemap
                lastCachedBasemapRenderLocation = nil
            } else {
                appleDisplayedKind = .none
                lastNavigationBaseImage = nil
                lastNavigationHUDModel = nil
                lastNavigationModelSignature = nil
            }
        } else if appleDisplayedKind == .cachedBasemap, appleCachedRawSnapshot == nil {
            appleDisplayedKind = .none
            lastNavigationBaseImage = nil
            lastNavigationHUDModel = nil
            lastNavigationModelSignature = nil
        }
        appleForegroundFreshSnapshotPending = false
        lastAppleSchematicSignature = nil
        lastReuseStatusKey = nil
    }

    private func renderAppleSchematicIfNeeded(token: UUID, location: CLLocation, snapshot: NiuRideSnapshot,
                                              geometry: NiuRouteGeometry, now: TimeInterval,
                                              reason: NiuAppleSchematicReason) {
        guard token == generation, isRunning, !previewSuspended, mode == .liveMap,
              routeServiceProvider == .apple, isNavigationFollowing, hasSelectedRoute else { return }
        let reasonChanged = appleSchematicReason != reason
        if reasonChanged { appleSchematicReason = reason }
        let signature = navigationModelSignature(snapshot: snapshot, location: location, now: now)
        let status = routeStatusText(at: location)
        let sameState = !reasonChanged &&
            appleDisplayedKind == .schematic &&
            appleSchematicReason == reason &&
            lastNavigationBaseImage != nil &&
            lastAppleSchematicSignature == signature
        if sameState {
            lock.withLock { latestBufferAt = now }
            if statusText != status {
                statusText = status
                onStatus?(status)
                if !isBackgroundExecution {
                    let image = latestImageFromBuffer()
                    onPreviewImage?(image, status)
                }
            }
            return
        }
        let localCadence = max(0.15, min(0.5, Double(NiuMapCadence.milliseconds(speedKmh: snapshot.speedKmh)) / 1000))
        let stateChanged = reasonChanged ||
            appleDisplayedKind != .schematic ||
            lastNavigationBaseImage == nil ||
            lastAppleSchematicSignature == nil
        if !stateChanged, now - lastAppleSchematicRenderAt < localCadence {
            return
        }
        let currentWGS = NiuGeoPoint(latitude: location.coordinate.latitude,
                                     longitude: location.coordinate.longitude)
        let destinationWGS = destination.map {
            NiuGeoPoint(latitude: $0.placemark.coordinate.latitude,
                        longitude: $0.placemark.coordinate.longitude)
        }
        let progress = currentRouteProgress(for: location)
        let heading = navigationHeading(for: location, progress: progress)
        let affine = NiuAppleRouteSchematic.followingAffine(
            rider: currentWGS, headingDegrees: heading,
            width: Double(targetSize.width), height: Double(targetSize.height),
            visibleMeters: NiuAppleMapPolicy.schematicVisibleMeters / mapZoomFactor
        )
        let project: (NiuGeoPoint) -> CGPoint = { point in
            let mapped = affine.apply(NiuAppleRouteSchematic.localOffsetMeters(from: currentWGS, to: point))
            return CGPoint(x: mapped.x, y: mapped.y)
        }
        let isDark = mapInterfaceStyle == .dark
        let fallbackColor: UIColor = isDark
            ? niuDashColor("#20354B")
            : UIColor(red: 0.93, green: 0.94, blue: 0.95, alpha: 1)
        let mapImage = renderMapImage(
            baseImage: nil,
            drawBaseImage: nil,
            backgroundFill: fallbackColor,
            options: routeOptions,
            selectedIndex: selectedRouteIndex,
            current: currentWGS,
            destination: destinationWGS,
            following: true,
            provider: .apple,
            project: project
        )
        let model = makeNavigationHUDModel(snapshot: snapshot, location: location, geometry: geometry, now: now)
        let finalImage = model.map { drawNavigationHUD(on: mapImage, model: $0) } ?? mapImage
        guard let cgImage = finalImage.cgImage,
              let buffer = NiuPixelBufferRenderer.render(
                image: cgImage, width: Int(targetSize.width), height: Int(targetSize.height)) else { return }
        lastAppleSchematicSignature = signature
        lastAppleSchematicRenderAt = now
        appleDisplayedKind = .schematic
        lastNavigationBaseImage = mapImage
        lastInfoBoxBaseImage = nil
        lastCachedBasemapRenderLocation = nil
        lastNavigationHUDModel = model
        lastNavigationModelSignature = signature
        let renderedStatus = routeStatusText(at: location)
        statusText = renderedStatus
        lock.withLock { latestBuffer = buffer; latestBufferAt = now }
        onStatus?(renderedStatus)
        onFrame?(buffer)
        if !isBackgroundExecution { onPreviewImage?(finalImage, renderedStatus) }
    }

    private func mapStatusCacheKey(location: CLLocation, snapshot: NiuRideSnapshot) -> String {
        "\(location.coordinate.latitude)|\(location.coordinate.longitude)|\(location.timestamp.timeIntervalSince1970)|\(snapshot.hasFix)|\(snapshot.signalLost)|\(hasSelectedRoute)|\(routeInFlight)|\(rerouteInFlight)|\(routeGeometryRevision)|\(isNavigationFollowing)|\(offRouteReplanThreshold.rawValue)|\(routeServiceProvider.rawValue)|\(amapBasemapFallbackActive)|\(appleSchematicReason?.rawValue ?? "-")|\(appleDisplayedKind == .cachedBasemap)|\(routeFailureMessage ?? "")|\(replanStatusMessage ?? "")|\(destination?.name ?? "")"
    }

    private func navigationHeading(for location: CLLocation, progress: NiuRouteProgress?) -> Double {
        let snapshot = currentSnapshot
        let fresh = snapshot.hasFix && !snapshot.signalLost
        let moving = (snapshot.speedKmh ?? 0) >= 2.0
        let courseAccuracy = location.courseAccuracy
        let candidate: Double?
        if fresh, moving, location.course.isFinite, location.course >= 0, location.course <= 360,
           courseAccuracy.isFinite, courseAccuracy >= 0, courseAccuracy <= 30 {
            candidate = location.course
        } else if let bearing = progress?.segmentBearingDegrees, bearing.isFinite {
            candidate = bearing
        } else {
            candidate = lastNavigationHeadingDegrees
        }
        guard let candidate else {
            lastNavigationHeadingDegrees = 0
            return 0
        }
        let resolved = NiuNavigationGeometry.resolvedHeading(previous: lastNavigationHeadingDegrees,
                                                             candidate: candidate)
        lastNavigationHeadingDegrees = resolved
        return resolved
    }

    private func navigationModelSignature(snapshot: NiuRideSnapshot, location: CLLocation, now: TimeInterval) -> NiuNavigationModelSignature {
        NiuNavigationModelSignature(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            fixTimestamp: location.timestamp.timeIntervalSince1970,
            displaySpeed: snapshot.displaySpeed,
            hasFix: snapshot.hasFix,
            signalLost: snapshot.signalLost,
            minute: Int(now / 60),
            isDark: mapInterfaceStyle == .dark,
            routeRevision: routeGeometryRevision,
            replanMessage: replanStatusMessage,
            offRouteLimit: offRouteDistanceLimit,
            weatherSymbolName: mapWeatherSlot.report.map { niuWeatherSymbolName(for: $0.condition) },
            weatherTemperature: mapWeatherSlot.report.flatMap { niuWeatherTemperatureText($0.display.temperature) },
            etaMinutes: navigationEtaAnchor.map { NiuRouteEtaPresentation.display(anchor: $0, now: now).minutes },
            etaDeadline: navigationEtaAnchor?.deadlineEpochSeconds,
            etaRemainingMeters: navigationEtaAnchor?.remainingMeters
        )
    }

    private func refreshNavigationHUDIfNeeded(force: Bool = false) {
        guard isNavigationFollowing, let baseImage = lastNavigationBaseImage,
              let location = mapDisplayLocation, let geometry = routeNavigationGeometry else { return }
        let snapshot = currentSnapshot
        let now = clock()
        let signature = navigationModelSignature(snapshot: snapshot, location: location, now: now)
        if !force && signature == lastNavigationModelSignature { return }
        guard let model = makeNavigationHUDModel(snapshot: snapshot, location: location, geometry: geometry, now: now) else {
            return
        }
        lastNavigationModelSignature = signature
        if !force, let lastNavigationHUDModel, lastNavigationHUDModel == model { return }
        self.lastNavigationHUDModel = model
        let image = drawNavigationHUD(on: baseImage, model: model)
        guard let cgImage = image.cgImage,
              let buffer = NiuPixelBufferRenderer.render(
                image: cgImage, width: Int(targetSize.width), height: Int(targetSize.height)) else { return }
        lastSnapshotBuffer = buffer
        lock.withLock { latestBuffer = buffer; latestBufferAt = now }
        onFrame?(buffer)
        if !isBackgroundExecution { onPreviewImage?(image, statusText) }
    }

    private var mapInfoBoxColors: NiuMapInfoBoxColors {
        .palette(night: mapInterfaceStyle == .dark)
    }

    private func drawInfoBox(_ path: UIBezierPath, in cg: CGContext, colors: NiuMapInfoBoxColors) {
        let alpha = CGFloat(NiuMapInfoBoxSettings.backgroundAlpha(forTransparencyPercent: mapInfoBoxTransparencyPercent))
        guard alpha > 0 else { return }
        cg.saveGState()
        niuDashColor(colors.background, alpha: alpha).setFill()
        path.fill()
        niuDashColor(colors.text, alpha: min(0.22, alpha)).setStroke()
        path.lineWidth = 1
        path.stroke()
        cg.restoreGState()
    }

    /// Instant local redraw on transparency changes: no snapshot requests, backoff reset, navigation stop or cache loss.
    private func redrawCurrentMapInfoBoxes() {
        guard isRunning, !previewSuspended, mode == .liveMap else { return }
        if isNavigationFollowing {
            guard routeNavigationGeometry != nil else { return }
            refreshNavigationHUDIfNeeded(force: true)
            return
        }
        guard let baseImage = lastInfoBoxBaseImage else { return }
        let image = drawOverviewInfoBoxes(on: baseImage, size: targetSize)
        guard let cgImage = image.cgImage,
              let buffer = NiuPixelBufferRenderer.render(
                image: cgImage, width: Int(targetSize.width), height: Int(targetSize.height)) else { return }
        lastSnapshotBuffer = buffer
        let now = clock()
        lock.withLock { latestBuffer = buffer; latestBufferAt = now }
        onFrame?(buffer)
        if !isBackgroundExecution { onPreviewImage?(image, statusText) }
    }

    private func makeNavigationHUDModel(snapshot: NiuRideSnapshot, location: CLLocation,
                                        geometry: NiuRouteGeometry, now: TimeInterval) -> NiuNavigationHUDModel? {
        let point = NiuGeoPoint(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        guard point.latitude.isFinite, point.longitude.isFinite, abs(point.latitude) <= 90, abs(point.longitude) <= 180 else {
            return nil
        }
        let progress = currentRouteProgress(for: location)
        let stale = !snapshot.hasFix || snapshot.signalLost
        let offRoute = progress.map { !$0.isDegenerate && $0.distanceFromRouteMeters > offRouteDistanceLimit } ?? false
        let fraction = progress?.fraction ?? 0
        let speedText = snapshot.displaySpeed
        let isDark = mapInterfaceStyle == .dark
        let mapWeather = mapWeatherSlot.report?.display
        let weatherSymbol = mapWeather.map { niuWeatherSymbolName(for: $0.condition) }
        let weatherTemperature = mapWeather.flatMap { niuWeatherTemperatureText($0.temperature) }
        let display = routeRemainingDisplay(progress: progress, geometry: geometry, now: now)
        let etaArrival: String?
        let etaMinutes: String?
        let etaDistance: String?
        if let minutes = display.minutes, display.arrival != "--" {
            etaArrival = display.estimated ? "约\(display.arrival)" : display.arrival
            etaMinutes = display.estimated ? "约\(minutes)" : "\(minutes)"
            etaDistance = display.km
        } else {
            etaArrival = nil
            etaMinutes = nil
            etaDistance = nil
        }
        if stale {
            return NiuNavigationHUDModel(speedText: speedText, symbolName: "exclamationmark.triangle.fill",
                                         distanceText: nil, instructionText: "GPS 信号弱 · 显示上次定位",
                                         isWarning: true, progressFraction: fraction,
                                         pillText: "等待定位", isDark: isDark,
                                         etaArrivalText: etaArrival, etaMinutesText: etaMinutes,
                                         etaDistanceText: etaDistance,
                                         weatherSymbolName: weatherSymbol, weatherTemperature: weatherTemperature)
        }
        if offRoute {
            let warning = replanStatusMessage ?? "已偏离路线，请沿路线骑行"
            let pill = rerouteInFlight ? "重新规划中" : (replanStatusMessage != nil ? "请沿原路线" : "已偏离路线")
            return NiuNavigationHUDModel(speedText: speedText, symbolName: "exclamationmark.triangle.fill",
                                         distanceText: nil, instructionText: warning,
                                         isWarning: true, progressFraction: fraction,
                                         pillText: pill, isDark: isDark,
                                         etaArrivalText: etaArrival, etaMinutesText: etaMinutes,
                                         etaDistanceText: etaDistance,
                                         weatherSymbolName: weatherSymbol, weatherTemperature: weatherTemperature)
        }
        let pillText = etaArrival != nil && etaMinutes != nil && etaDistance != nil
            ? "" : "用时未知 · \(display.km) km"
        if let traveled = progress?.traveledMeters,
           let maneuver = geometry.upcomingManeuver(traveledMeters: traveled) {
            return NiuNavigationHUDModel(speedText: speedText,
                                         symbolName: navigationSymbolName(for: maneuver.direction),
                                         distanceText: formatNavigationDistance(maneuver.distanceMeters),
                                         instructionText: maneuver.instruction, isWarning: false,
                                         progressFraction: fraction, pillText: pillText, isDark: isDark,
                                         etaArrivalText: etaArrival, etaMinutesText: etaMinutes,
                                         etaDistanceText: etaDistance,
                                         weatherSymbolName: weatherSymbol, weatherTemperature: weatherTemperature)
        }
        return NiuNavigationHUDModel(speedText: speedText,
                                     symbolName: navigationSymbolName(for: .destination),
                                     distanceText: formatNavigationDistance(display.remainingMeters),
                                     instructionText: "到达目的地", isWarning: false,
                                     progressFraction: fraction, pillText: pillText, isDark: isDark,
                                     etaArrivalText: etaArrival, etaMinutesText: etaMinutes,
                                     etaDistanceText: etaDistance,
                                     weatherSymbolName: weatherSymbol, weatherTemperature: weatherTemperature)
    }

    private func navigationSymbolName(for direction: NiuManeuverDirection) -> String {
        switch direction {
        case .left: return "arrow.turn.up.left"
        case .right: return "arrow.turn.up.right"
        case .slightLeft: return "arrow.up.left"
        case .slightRight: return "arrow.up.right"
        case .straight: return "arrow.up"
        case .uTurn: return "arrow.uturn.backward"
        case .destination: return "flag.fill"
        case .unknown: return "location.circle"
        }
    }

    private func formatNavigationDistance(_ meters: Double) -> String {
        let value = max(0, meters.isFinite ? meters : 0)
        if value >= 1000 {
            return String(format: "%.1f 公里", value / 1000)
        }
        return String(format: "%.0f 米", value.rounded())
    }

    private func mapPoints(for location: CLLocation) -> [NiuGeoPoint] {
        var points: [NiuGeoPoint] = []
        for option in routeOptions {
            points.append(contentsOf: option.geometry.points)
        }
        points.append(NiuGeoPoint(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude))
        if let destination {
            points.append(NiuGeoPoint(latitude: destination.placemark.coordinate.latitude,
                                      longitude: destination.placemark.coordinate.longitude))
        }
        return points
    }

    private func currentRouteProgress(for location: CLLocation) -> NiuRouteProgress? {
        guard let geometry = routeNavigationGeometry else { return nil }
        let key = NiuNavigationProgressKey(latitude: location.coordinate.latitude,
                                           longitude: location.coordinate.longitude,
                                           routeRevision: routeGeometryRevision)
        if key == cachedNavigationProgressKey { return cachedNavigationProgress }
        let progress = geometry.progress(at: NiuGeoPoint(latitude: key.latitude, longitude: key.longitude))
        cachedNavigationProgressKey = key
        cachedNavigationProgress = progress
        return progress
    }

    private func routeRemainingDisplay(progress: NiuRouteProgress?, geometry: NiuRouteGeometry,
                                       now: TimeInterval) -> (remainingMeters: Double, km: String, minutes: Int?, arrival: String, estimated: Bool) {
        let option = selectedRouteOption
        let estimated = option.map(NiuRouteEtaPresentation.usesDistanceEstimate) ?? true
        if isNavigationFollowing {
            if let anchor = navigationEtaAnchor {
                let display = NiuRouteEtaPresentation.display(anchor: anchor, now: now)
                return (display.remainingMeters, display.km, display.minutes, display.arrival, display.estimated)
            }
            let fallbackMeters = progress?.remainingMeters ?? geometry.totalMeters
            let meters = fallbackMeters.isFinite ? max(0, fallbackMeters) : 0
            return (meters, String(format: "%.1f", meters / 1000), nil, "--", estimated)
        }
        let remainingMeters = progress?.remainingMeters ?? geometry.totalMeters
        let km = String(format: "%.1f", remainingMeters / 1000)
        guard let remainingSeconds = NiuRouteEtaPresentation.remainingDurationSeconds(
            option: option, geometry: geometry, remainingMeters: remainingMeters,
            speedKmh: NiuRouteEtaEstimator.defaultSpeedKmh),
              remainingSeconds.isFinite, remainingSeconds >= 0 else {
            return (remainingMeters, km, nil, "--", estimated)
        }
        let minutes = max(1, Int((remainingSeconds / 60).rounded()))
        let arrivalDate = Date(timeIntervalSince1970: now + remainingSeconds)
        let components = Calendar.current.dateComponents([.hour, .minute], from: arrivalDate)
        let arrival = String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
        return (remainingMeters, km, minutes, arrival, estimated)
    }

    private func routeEndpointDistance(from location: CLLocation, geometry: NiuRouteGeometry) -> Double? {
        guard let endpoint = geometry.points.last else { return nil }
        return NiuNavigationGeometry.distanceMeters(
            from: NiuGeoPoint(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude),
            to: endpoint
        )
    }

    func routeDisplaySummary() -> NiuIndependentRouteSummary? {
        guard isRunning, mode == .liveMap, hasSelectedRoute else { return nil }
        let rawName = destination?.name ?? destination?.placemark.name
        let trimmedName = rawName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let destinationName = trimmedName?.isEmpty == false ? trimmedName : nil
        let snapshot = currentSnapshot
        let stale = !snapshot.hasFix || snapshot.signalLost
        let plannedSummary: (String?) -> NiuIndependentRouteSummary = { [self] warning in
            guard let geometry = self.routeNavigationGeometry else {
                return NiuIndependentRouteSummary(destinationName: destinationName,
                                                  remainingKm: "--", remainingMinutes: "--", arrivalTime: "--",
                                                  warning: warning)
            }
            let totalMeters = geometry.totalMeters
            let speed = NiuRouteEtaEstimator.defaultSpeedKmh
            let duration: TimeInterval?
            if let option = self.selectedRouteOption {
                duration = NiuRouteEtaPresentation.optionDurationSeconds(option, speedKmh: speed)
            } else {
                duration = NiuRouteEtaEstimator.estimatedDurationSeconds(distanceMeters: totalMeters, speedKmh: speed)
            }
            let km = String(format: "%.1f km", max(0, totalMeters) / 1000)
            guard let duration, duration.isFinite, duration > 0 else {
                return NiuIndependentRouteSummary(destinationName: destinationName,
                                                  remainingKm: km, remainingMinutes: "--",
                                                  arrivalTime: "--", warning: warning)
            }
            let estimated = self.selectedRouteOption.map(NiuRouteEtaPresentation.usesDistanceEstimate) ?? true
            let minutes = max(1, Int((duration / 60).rounded()))
            let arrivalDate = Date(timeIntervalSince1970: self.clock() + duration)
            let components = Calendar.current.dateComponents([.hour, .minute], from: arrivalDate)
            let arrival = String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
            return NiuIndependentRouteSummary(destinationName: destinationName,
                                              remainingKm: km,
                                              remainingMinutes: estimated ? "约 \(minutes) 分钟" : "\(minutes) 分钟",
                                              arrivalTime: estimated ? "约 \(arrival) 到达" : "\(arrival) 到达",
                                              warning: warning)
        }
        func summary(display: (remainingMeters: Double, km: String, minutes: Int?, arrival: String, estimated: Bool),
                     warning: String?) -> NiuIndependentRouteSummary {
            let minutesText = display.minutes.map { display.estimated ? "约 \($0) 分钟" : "\($0) 分钟" } ?? "--"
            let arrivalText = display.minutes.map { _ in
                display.estimated ? "约 \(display.arrival) 到达" : "\(display.arrival) 到达"
            } ?? "--"
            return NiuIndependentRouteSummary(destinationName: destinationName,
                                              remainingKm: "\(display.km) km",
                                              remainingMinutes: minutesText,
                                              arrivalTime: arrivalText,
                                              warning: warning)
        }
        guard let location = latestLocation, let geometry = routeNavigationGeometry,
              let progress = currentRouteProgress(for: location) else {
            if !isNavigationFollowing, !stale { return plannedSummary("路线更新中") }
            return stale ? plannedSummary("等待定位 · 全程估算")
                : NiuIndependentRouteSummary(destinationName: destinationName,
                                             remainingKm: "--", remainingMinutes: "--", arrivalTime: "--",
                                             warning: "路线更新中")
        }
        if stale {
            if !isNavigationFollowing { return plannedSummary("等待定位 · 全程估算") }
            let display = routeRemainingDisplay(progress: progress, geometry: geometry, now: clock())
            return summary(display: display, warning: "等待定位")
        }
        let offRoute = !progress.isDegenerate && progress.distanceFromRouteMeters > offRouteDistanceLimit
        if offRoute {
            let display = routeRemainingDisplay(progress: progress, geometry: geometry, now: clock())
            return summary(display: display, warning: replanStatusMessage ?? "已偏离路线")
        }
        let display = routeRemainingDisplay(progress: progress, geometry: geometry, now: clock())
        return summary(display: display, warning: nil)
    }

    private func mapFallbackStatusPrefix() -> String {
        if routeServiceProvider == .amap {
            return amapBasemapFallbackActive ? "路线示意（高德底图不可用） · " : ""
        }
        guard routeServiceProvider == .apple else { return "" }
        if let reason = appleSchematicReason {
            switch reason {
            case .background:
                return "路线示意（后台仅显示实时路线） · "
            case .waitingForSnapshot:
                return "路线示意（Apple 底图加载中） · "
            case .snapshotUnavailable:
                return "路线示意（Apple 底图暂不可用） · "
            }
        }
        return appleDisplayedKind == .cachedBasemap ? "上次底图 · " : ""
    }

    private func routeStatusText(at location: CLLocation) -> String {
        let snapshot = currentSnapshot
        let stale = !snapshot.hasFix || snapshot.signalLost
        if let routeFailureMessage {
            return routeFailureMessage
        }
        let fallbackPrefix = mapFallbackStatusPrefix()
        guard hasSelectedRoute else {
            if let destination {
                if stale {
                    return routeInFlight ? "上次定位 · 已选终点：\(destination.name ?? "终点") · 正在规划骑行路线…"
                        : "上次定位 · 已选终点：\(destination.name ?? "终点") · 等待骑行路线"
                }
                return routeInFlight ? "已选终点：\(destination.name ?? "终点") · 正在规划骑行路线…"
                    : "已选终点：\(destination.name ?? "终点") · 等待骑行路线"
            }
            return stale ? "\(fallbackPrefix)上次定位 · 等待 GPS 更新"
                : "\(fallbackPrefix)实时地图 · 跟随当前 GPS 位置"
        }
        let modeLabel = isNavigationFollowing ? "导航中" : "骑行路线"
        guard let geometry = routeNavigationGeometry,
              let progress = currentRouteProgress(for: location) else {
            return stale ? "上次定位 · \(modeLabel) · 等待定位更新"
                : "\(modeLabel) · 正在准备路线指引…"
        }
        if stale {
            if !isNavigationFollowing, let summary = routeDisplaySummary() {
                return "\(modeLabel) · \(summary.warning ?? "等待定位 · 全程估算") · \(summary.remainingKm) · \(summary.remainingMinutes) · \(summary.arrivalTime)"
            }
            return "\(fallbackPrefix)上次定位 · \(modeLabel) · 等待定位更新（不提供实时引导）"
        }
        let offRoute = !progress.isDegenerate && progress.distanceFromRouteMeters > offRouteDistanceLimit
        if offRoute {
            return "\(fallbackPrefix)\(modeLabel) · \(replanStatusMessage ?? "已偏离路线，请沿路线骑行")"
        }
        if let maneuver = geometry.upcomingManeuver(traveledMeters: progress.traveledMeters) {
            return "\(fallbackPrefix)\(modeLabel) · 下一步：\(maneuver.instruction)"
        }
        return "\(fallbackPrefix)\(modeLabel) · 即将到达目的地"
    }

    private func drawRouteArrows(_ line: [CGPoint], size: CGSize, scale: CGFloat) {
        let path = UIBezierPath()
        let spacing = 54 * scale
        let bounds = CGRect(origin: .zero, size: size).insetBy(dx: -6, dy: -6)
        var offset = spacing / 2
        for (a, b) in zip(line, line.dropFirst()) {
            let length = hypot(b.x - a.x, b.y - a.y)
            guard length > 0, length.isFinite else { continue }
            let dx = (b.x - a.x) / length, dy = (b.y - a.y) / length
            // Skip samples outside the viewport even when a segment spans many kilometres.
            let center = (bounds.midX - a.x) * dx + (bounds.midY - a.y) * dy
            let radius = hypot(bounds.width, bounds.height) / 2
            var d = offset + max(0, ceil((center - radius - offset) / spacing)) * spacing
            while d < min(length, center + radius) {
                let x = a.x + d * dx, y = a.y + d * dy
                let tip = CGPoint(x: x + 2 * scale * dx, y: y + 2 * scale * dy)
                let bx = x - 2 * scale * dx, by = y - 2 * scale * dy
                path.move(to: CGPoint(x: bx - 3 * scale * dy, y: by + 3 * scale * dx))
                path.addLine(to: tip)
                path.addLine(to: CGPoint(x: bx + 3 * scale * dy, y: by - 3 * scale * dx))
                d += spacing
            }
            offset = (offset - length).truncatingRemainder(dividingBy: spacing)
            if offset < 0 { offset += spacing }
        }
        path.lineWidth = 2.3 * scale
        path.lineJoinStyle = .round
        UIColor.white.setStroke()
        path.stroke()
    }

    private func drawRouteLabels(_ paths: [Int: [CGPoint]], selected: Int, avoid: [CGPoint],
                                 size: CGSize, night: Bool) {
        let cards = routeOptionCards()
        let s = min(2, max(0.62, size.width / 800))
        let hud = NiuNavigationHUDLayout.renderScale(for: size)
        let safe = CGRect(x: 6*s, y: 74*hud, width: size.width - 12*s, height: size.height - 80*hud)
        var blocked = avoid.map { CGRect(x: $0.x - 19*s, y: $0.y - 19*s, width: 38*s, height: 38*s) }
        for index in [selected] + cards.indices.filter({ $0 != selected }) {
            guard let line = paths[index], cards.indices.contains(index) else { continue }
            let card = cards[index]
            guard card.durationText != "--" else { continue }
            let title = card.durationText.replacingOccurrences(of: " ", with: "") as NSString
            let parts = card.badgeText?.components(separatedBy: " · ") ?? []
            let badge = parts.prefix(size.width < 600 ? 1 : 2).joined(separator: " · ") as NSString
            let main = index == selected
            let ink = main ? UIColor.white : niuDashColor(night ? "#8BB8FF" : "#2363CF")
            let bg = niuDashColor(main ? "#3478F6" : (night ? "#2B323D" : "#FFFFFF"))
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 19*s), .foregroundColor: ink]
            let small: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 14*s), .foregroundColor: ink]
            let tw = title.size(withAttributes: attrs).width, bw = badge.size(withAttributes: small).width
            let w = max(tw, bw) + (size.width < 600 ? 14 : 22) * s
            let h: CGFloat = (badge.length == 0 ? 32 : 50) * s
            let segments: [CGFloat] = zip(line, line.dropFirst()).map { a, b in hypot(b.x - a.x, b.y - a.y) }
            let total = segments.reduce(CGFloat.zero, +)
            place: for fraction in [CGFloat(0.5), 0.32, 0.68, 0.2, 0.8, 0.42, 0.58] {
                var distance = total * fraction
                for (j, length) in segments.enumerated() where length > 0 {
                    if distance > length { distance -= length; continue }
                    let a = line[j], b = line[j + 1]
                    let x = a.x + (b.x - a.x) * distance / length
                    let y = a.y + (b.y - a.y) * distance / length
                    let tip = CGPoint(x: x, y: y)
                    guard CGRect(origin: .zero, size: size).contains(tip) else { break }
                    let dx: CGFloat = x < size.width / 2 ? -1 : 1
                    let dy: CGFloat = y < size.height / 2 ? 1 : -1
                    let candidates: [(CGFloat, CGFloat)] = [(dx, 0), (-dx, 0), (0, dy), (0, -dy), (dx, 1), (-dx, 1)]
                    for (sx, sy) in candidates {
                        let cx = sx == 0 ? x - dx*w*0.35 : x + sx * (w / 2 + (14 + sy*21)*s)
                        let cy = sx != 0 ? y : y + sy * (h / 2 + 14*s)
                        let box = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
                        guard safe.contains(box), !blocked.contains(where: { $0.intersects(box) }) else { continue }
                        let padded = box.insetBy(dx: -6*s, dy: -6*s)
                        guard !paths.values.contains(where: { route in
                            zip(route, route.dropFirst()).contains { start, end in
                                CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                       width: abs(end.x - start.x) + 1, height: abs(end.y - start.y) + 1).intersects(padded)
                            }
                        }) else { continue }
                        blocked.append(padded)
                        let tail = UIBezierPath()
                        tail.move(to: tip)
                        tail.addLine(to: CGPoint(x: cx - 9*s, y: cy - 9*s))
                        tail.addLine(to: CGPoint(x: cx + 9*s, y: cy + 9*s))
                        tail.close()
                        bg.setFill()
                        tail.fill()
                        UIBezierPath(roundedRect: box, cornerRadius: 12*s).fill()
                        title.draw(at: CGPoint(x: cx - tw/2, y: box.minY + 4*s), withAttributes: attrs)
                        badge.draw(at: CGPoint(x: cx - bw/2, y: box.minY + 28*s), withAttributes: small)
                        break place
                    }
                    break
                }
            }
        }
    }

    private func renderMapImage(baseImage: UIImage?,
                                drawBaseImage: ((CGContext, UIImage) -> Void)?,
                                backgroundFill: UIColor?,
                                options: [NiuRouteOption], selectedIndex: Int,
                                current: NiuGeoPoint, destination: NiuGeoPoint?,
                                following: Bool,
                                provider: NiuRouteProvider?,
                                markerRotation: Double = 0,
                                project: (NiuGeoPoint) -> CGPoint) -> UIImage {
        let size = targetSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let cg = context.cgContext
            if let baseImage, let drawBaseImage {
                drawBaseImage(cg, baseImage)
            } else if let backgroundFill {
                cg.setFillColor(backgroundFill.cgColor)
                cg.fill(CGRect(origin: .zero, size: size))
            }
            let night = self.mapInterfaceStyle == .dark
            let style = NiuRouteLineStyle(night: night, viewportWidth: Double(size.width))
            let selected = options.indices.contains(selectedIndex) ? selectedIndex : 0
            var order = options.indices.filter { $0 != selected }
            if !options.isEmpty { order.append(selected) }
            var paths: [Int: [CGPoint]] = [:]
            for index in order where !following || index == selected {
                let geometry = options[index].geometry
                let points = following ? geometry.remainingPolyline(at: current, maxDistance: self.offRouteDistanceLimit)
                                       : geometry.points
                let line = points.map(project)
                guard line.count > 1, line.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { continue }
                if !following { paths[index] = line }
                let path = UIBezierPath()
                path.move(to: line[0])
                for point in line.dropFirst() { path.addLine(to: point) }
                path.lineJoinStyle = .round
                path.lineCapStyle = .round
                let main = index == selected
                niuDashColor(main ? style.mainEdge : style.edge).setStroke()
                path.lineWidth = CGFloat(main ? style.mainOuterWidth : style.outerWidth)
                path.stroke()
                niuDashColor(main ? style.mainCore : style.core).setStroke()
                path.lineWidth = CGFloat(main ? style.mainWidth : style.width)
                path.stroke()
                if main { self.drawRouteArrows(line, size: size, scale: CGFloat(style.scale)) }
            }
            let routeEndPoint = options.indices.contains(selected) ? options[selected].geometry.points.last : nil
            if !following && !paths.isEmpty {
                var avoid = [project(current)]
                if let end = destination ?? routeEndPoint { avoid.append(project(end)) }
                self.drawRouteLabels(paths, selected: selected, avoid: avoid, size: size, night: night)
            }
            if !following, let endPoint = destination ?? routeEndPoint {
                let point = project(endPoint)
                let radius = max(6, size.width / 80)
                cg.setFillColor(UIColor.systemRed.cgColor)
                cg.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
                cg.setStrokeColor(UIColor.white.cgColor)
                cg.setLineWidth(max(2, radius / 3))
                cg.strokeEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
            }
            let currentPoint = project(current)
            if following {
                cg.saveGState()
                defer { cg.restoreGState() }
                cg.translateBy(x: currentPoint.x, y: currentPoint.y)
                cg.rotate(by: CGFloat(markerRotation) * .pi / 180)
                cg.translateBy(x: -currentPoint.x, y: -currentPoint.y)
                let radius = max(10, size.width / 50)
                let circle = CGRect(x: currentPoint.x - radius, y: currentPoint.y - radius,
                                    width: radius * 2, height: radius * 2)
                cg.setFillColor(UIColor.white.cgColor)
                cg.fillEllipse(in: circle)
                cg.setFillColor(niuDashColor("#387DFA").cgColor)
                cg.fillEllipse(in: circle.insetBy(dx: radius * 0.1, dy: radius * 0.1))
                cg.move(to: currentPoint)
                cg.addArc(center: currentPoint, radius: radius * 0.9, startAngle: .pi * 0.31,
                          endAngle: .pi * 0.69, clockwise: false)
                cg.setFillColor(niuDashColor("#D1E1FF", alpha: 0.4).cgColor)
                cg.fillPath()
                let arrow = UIBezierPath()
                arrow.move(to: CGPoint(x: currentPoint.x, y: currentPoint.y - radius * 0.68))
                arrow.addLine(to: CGPoint(x: currentPoint.x + radius * 0.54, y: currentPoint.y + radius * 0.52))
                arrow.addLine(to: CGPoint(x: currentPoint.x, y: currentPoint.y + radius * 0.30))
                arrow.addLine(to: CGPoint(x: currentPoint.x - radius * 0.54, y: currentPoint.y + radius * 0.52))
                arrow.close()
                arrow.lineJoinStyle = .round
                arrow.lineWidth = radius * 0.1
                UIColor.white.set()
                arrow.fill()
                arrow.stroke()
            } else {
                let radius = max(6, size.width / 70)
                cg.setFillColor(UIColor.systemBlue.cgColor)
                cg.fillEllipse(in: CGRect(x: currentPoint.x - radius, y: currentPoint.y - radius, width: radius * 2, height: radius * 2))
                cg.setStrokeColor(UIColor.white.cgColor)
                cg.setLineWidth(max(2, radius / 3))
                cg.strokeEllipse(in: CGRect(x: currentPoint.x - radius, y: currentPoint.y - radius, width: radius * 2, height: radius * 2))
            }
            // Native basemap attribution (Apple) / static base image (AMap) is left untouched;
            // no app-added provider pill is drawn over the bottom-left corner.
        }
    }

    /// Draws overview info boxes separately from the cached basemap so opacity changes can
    /// redraw instantly without requesting a new Apple/AMap basemap.
    private func drawOverviewInfoBoxes(on baseImage: UIImage, size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            baseImage.draw(in: CGRect(origin: .zero, size: size))
            let cg = context.cgContext
            let scale = NiuNavigationHUDLayout.renderScale(for: size)
            cg.scaleBy(x: scale, y: scale)
            let logical = CGSize(width: size.width / scale, height: size.height / scale)
            let routeInfo = drawOverviewRouteInfo(in: cg, size: logical)
            if let weather = mapWeatherSlot.report?.display,
               let temperature = niuWeatherTemperatureText(weather.temperature) {
                _ = drawMapWeather(in: cg, size: logical, layout: .make(in: logical), hudScale: scale,
                                   occupiedUntil: routeInfo?.maxX ?? 0,
                                   symbol: niuWeatherSymbolName(for: weather.condition), temperature: temperature)
            }
            if showingLastMapPosition {
                let text = "上次定位" as NSString
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: UIColor.white
                ]
                let box = text.size(withAttributes: attributes)
                let rect = CGRect(x: logical.width - box.width - 20, y: logical.height - box.height - 14,
                                  width: box.width + 12, height: box.height + 6)
                UIColor.black.withAlphaComponent(0.72).setFill()
                UIBezierPath(roundedRect: rect, cornerRadius: 6).fill()
                text.draw(at: CGPoint(x: rect.minX + 6, y: rect.minY + 3), withAttributes: attributes)
            }
        }
    }

    /// Compact planned distance/time/arrival shown only on the overview map
    /// (HUD already owns those values during navigation following).
    @discardableResult
    private func drawOverviewRouteInfo(in cg: CGContext, size: CGSize) -> CGRect? {
        guard let option = selectedRouteOption, let geometry = routeNavigationGeometry else { return nil }
        let totalMeters = geometry.totalMeters
        guard totalMeters.isFinite, totalMeters >= 0 else { return nil }
        let duration = NiuRouteEtaPresentation.optionDurationSeconds(
            option, speedKmh: NiuRouteEtaEstimator.defaultSpeedKmh)
        let km = String(format: "%.1f km", max(0, totalMeters) / 1000)
        let snapshot = currentSnapshot
        let stale = !snapshot.hasFix || snapshot.signalLost
        let firstLine: String
        let secondLine: String
        if let duration, duration.isFinite, duration > 0 {
            let minutes = max(1, Int((duration / 60).rounded()))
            let estimated = NiuRouteEtaPresentation.usesDistanceEstimate(option)
            let arrivalDate = Date(timeIntervalSince1970: clock() + duration)
            let components = Calendar.current.dateComponents([.hour, .minute], from: arrivalDate)
            let arrival = String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
            if stale {
                firstLine = "等待定位 · 全程估算"
                let prefix = estimated ? "约 " : ""
                secondLine = "\(km) · \(prefix)\(minutes) 分钟 · \(prefix)\(arrival)"
            } else {
                firstLine = estimated ? "\(km) · 约 \(minutes) 分钟" : "\(km) · \(minutes) 分钟"
                secondLine = estimated ? "约 \(arrival) 到达" : "\(arrival) 到达"
            }
        } else if stale {
            firstLine = "等待定位 · 全程估算"
            secondLine = km
        } else {
            firstLine = km
            secondLine = option.provider.title
        }
        let compact = size.height < 320
        let titleFont = UIFont.systemFont(ofSize: compact ? 10.5 : 12, weight: .semibold)
        let detailFont = UIFont.systemFont(ofSize: compact ? 11 : 13, weight: .bold)
        let padding: CGFloat = compact ? 8 : 10
        let spacing: CGFloat = 1
        let lineHeight = titleFont.lineHeight + spacing + detailFont.lineHeight
        let maxWidth = max(80, size.width * 0.62)
        let detailWidth = (secondLine as NSString).size(withAttributes: [.font: detailFont]).width
        let titleWidth = (firstLine as NSString).size(withAttributes: [.font: titleFont]).width
        let cardWidth = min(maxWidth, max(titleWidth, detailWidth) + padding * 2)
        let cardRect = CGRect(x: 10, y: 10, width: cardWidth, height: lineHeight + padding * 2)
        let path = UIBezierPath(roundedRect: cardRect, cornerRadius: compact ? 8 : 10)
        drawInfoBox(path, in: cg, colors: mapInfoBoxColors)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        (firstLine as NSString).draw(in: CGRect(x: cardRect.minX + padding, y: cardRect.minY + padding,
                                                width: cardRect.width - padding * 2, height: titleFont.lineHeight),
                                     withAttributes: [.font: titleFont,
                                                      .foregroundColor: niuDashColor(mapInfoBoxColors.text, alpha: 0.94),
                                                      .paragraphStyle: paragraph])
        (secondLine as NSString).draw(in: CGRect(x: cardRect.minX + padding,
                                                 y: cardRect.minY + padding + titleFont.lineHeight + spacing,
                                                 width: cardRect.width - padding * 2, height: detailFont.lineHeight),
                                      withAttributes: [.font: detailFont, .foregroundColor: niuDashColor(mapInfoBoxColors.text),
                                                       .paragraphStyle: paragraph])
        return cardRect
    }

    private func drawMapWeather(in cg: CGContext, size: CGSize, layout: NiuNavigationHUDLayout, hudScale: CGFloat,
                                occupiedUntil: CGFloat, symbol: String, temperature: String) -> CGRect? {
        guard !symbol.isEmpty, !temperature.isEmpty else { return nil }
        let compact = layout.compact
        let font = UIFont.monospacedDigitSystemFont(ofSize: compact ? 23 : 26, weight: .bold)
        let tempSize = (temperature as NSString).size(withAttributes: [.font: font])
        let config = UIImage.SymbolConfiguration(pointSize: compact ? 18 : 20, weight: .semibold)
        let icon = UIImage(systemName: symbol, withConfiguration: config)?
            .withTintColor(niuDashColor(mapInfoBoxColors.text), renderingMode: .alwaysOriginal)
        let iconSize = icon?.size ?? CGSize(width: compact ? 18 : 20, height: compact ? 18 : 20)
        let padding: CGFloat = compact ? 16 : 20
        let spacing: CGFloat = 8
        let rawWidth = ceil(tempSize.width + iconSize.width + spacing + padding * 2)
        let frame = layout.weatherFrame(in: size, measuredWidth: rawWidth, occupiedUntil: occupiedUntil,
                                        leftShift: CGFloat(weatherLeftPx) / hudScale, vertical: CGFloat(weatherDownPx) / hudScale)
        drawInfoBox(UIBezierPath(roundedRect: frame, cornerRadius: frame.height / 2), in: cg, colors: mapInfoBoxColors)
        cg.saveGState()
        defer { cg.restoreGState() }
        let scale = min(1, frame.width / rawWidth)
        cg.translateBy(x: frame.minX, y: frame.midY)
        cg.scaleBy(x: scale, y: scale)
        let rect = CGRect(x: 0, y: -frame.height / 2, width: rawWidth, height: frame.height)
        if let icon {
            icon.draw(in: CGRect(x: rect.minX + padding, y: rect.midY - icon.size.height / 2,
                                 width: icon.size.width, height: icon.size.height))
        }
        let tempX = rect.minX + padding + iconSize.width + spacing
        (temperature as NSString).draw(in: CGRect(x: tempX,
                                                  y: rect.midY - tempSize.height / 2,
                                                  width: max(0, rect.maxX - padding - tempX),
                                                  height: tempSize.height),
                                       withAttributes: [.font: font, .foregroundColor: niuDashColor(mapInfoBoxColors.text)])
        return frame
    }

    private func drawNavigationHUD(on baseImage: UIImage, model: NiuNavigationHUDModel) -> UIImage {
        let output = targetSize
        let hudScale = NiuNavigationHUDLayout.renderScale(for: output)
        let size = CGSize(width: output.width / hudScale, height: output.height / hudScale)
        let layout = NiuNavigationHUDLayout.make(in: size, showSpeed: showMapSpeed)
        let colors = mapInfoBoxColors
        let primaryText = niuDashColor(colors.text)
        let secondaryText = primaryText.withAlphaComponent(0.94)
        let accent = niuDashColor(colors.accent)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: output, format: format).image { context in
            baseImage.draw(in: CGRect(origin: .zero, size: output))
            let cg = context.cgContext
            cg.scaleBy(x: hudScale, y: hudScale)
            func fillInfoBox(_ path: UIBezierPath) {
                self.drawInfoBox(path, in: cg, colors: colors)
            }
            func drawLine(_ text: String, in rect: CGRect, font: UIFont, color: UIColor,
                          alignment: NSTextAlignment, lineBreak: NSLineBreakMode) {
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = alignment
                paragraph.lineBreakMode = lineBreak
                (text as NSString).draw(in: rect, withAttributes: [
                    .font: font, .foregroundColor: color, .paragraphStyle: paragraph
                ])
            }

            if self.showMapSpeed {
                let badgeRect = layout.speedBadgeRect
                fillInfoBox(UIBezierPath(ovalIn: badgeRect))
                var speedFontSize = layout.speedFontSize
                var speedFont = UIFont.monospacedDigitSystemFont(ofSize: speedFontSize, weight: .bold)
                let speedMaxWidth = badgeRect.width - (layout.compact ? 10 : 12)
                let measuredSpeedWidth = (model.speedText as NSString)
                    .size(withAttributes: [NSAttributedString.Key.font: speedFont]).width
                if measuredSpeedWidth > speedMaxWidth, measuredSpeedWidth > 0 {
                    speedFontSize = max(13, speedFontSize * speedMaxWidth / measuredSpeedWidth)
                    speedFont = UIFont.monospacedDigitSystemFont(ofSize: speedFontSize, weight: .bold)
                }
                let unitFont = UIFont.systemFont(ofSize: layout.speedUnitFontSize, weight: .semibold)
                let customSpacing: CGFloat = layout.compact ? 0 : 1
                let totalHeight = speedFont.lineHeight + customSpacing + unitFont.lineHeight
                let startY = badgeRect.midY - totalHeight / 2
                drawLine(model.speedText, in: CGRect(x: badgeRect.minX, y: startY,
                                                     width: badgeRect.width, height: speedFont.lineHeight),
                         font: speedFont, color: primaryText, alignment: .center, lineBreak: .byClipping)
                drawLine("km/h", in: CGRect(x: badgeRect.minX, y: startY + speedFont.lineHeight + customSpacing,
                                            width: badgeRect.width, height: unitFont.lineHeight),
                         font: unitFont, color: secondaryText, alignment: .center, lineBreak: .byClipping)
            }

            // 左上转向/距离/指令短卡片。
            let cardRect = layout.navigationCardRect
            fillInfoBox(UIBezierPath(roundedRect: cardRect, cornerRadius: layout.cardCornerRadius))
            let alert = niuDashColor(colors.warning)
            let symbolConfig = UIImage.SymbolConfiguration(pointSize: layout.cardIconPointSize, weight: .bold)
            let symbol = UIImage(systemName: model.symbolName, withConfiguration: symbolConfig)
                ?? UIImage(systemName: "arrow.up", withConfiguration: symbolConfig)
            let iconColor = model.isWarning ? alert : accent
            if let symbol = symbol?.withTintColor(iconColor, renderingMode: .alwaysOriginal) {
                let symbolSize = symbol.size
                let availableIconWidth = max(4, layout.cardTextLeftInset - layout.cardIconLeftPadding - 2)
                let iconWidth = min(symbolSize.width, availableIconWidth)
                let iconRect = CGRect(x: cardRect.minX + layout.cardIconLeftPadding,
                                      y: cardRect.midY - symbolSize.height / 2,
                                      width: iconWidth, height: symbolSize.height)
                symbol.draw(in: iconRect)
            }
            let textX = cardRect.minX + layout.cardTextLeftInset
            let textWidth = max(0, cardRect.maxX - layout.cardTextRightInset - textX)
            if let distanceText = model.distanceText {
                let distanceFont = UIFont.systemFont(ofSize: layout.distanceFontSize, weight: .bold)
                let instructionFont = UIFont.systemFont(ofSize: layout.instructionFontSize, weight: .bold)
                let rowSpacing: CGFloat = layout.compact ? 1 : 2
                let contentHeight = distanceFont.lineHeight + rowSpacing + instructionFont.lineHeight
                let top = cardRect.midY - contentHeight / 2
                drawLine(distanceText, in: CGRect(x: textX, y: top, width: textWidth,
                                                  height: distanceFont.lineHeight),
                         font: distanceFont, color: primaryText, alignment: .left, lineBreak: .byTruncatingTail)
                drawLine(model.instructionText, in: CGRect(x: textX,
                                                           y: top + distanceFont.lineHeight + rowSpacing,
                                                           width: textWidth, height: instructionFont.lineHeight),
                         font: instructionFont,
                         color: model.isWarning ? alert : secondaryText,
                         alignment: .left, lineBreak: .byTruncatingTail)
            } else {
                let warningFont = UIFont.systemFont(ofSize: layout.instructionFontSize + 2, weight: .bold)
                drawLine(model.instructionText, in: CGRect(x: textX, y: cardRect.midY - warningFont.lineHeight / 2,
                                                           width: textWidth, height: warningFont.lineHeight),
                         font: warningFont, color: alert, alignment: .left, lineBreak: .byTruncatingTail)
            }

            let weather = drawMapWeather(in: cg, size: size, layout: layout, hudScale: hudScale,
                                         occupiedUntil: cardRect.maxX, symbol: model.weatherSymbolName ?? "",
                                         temperature: model.weatherTemperature ?? "")
            let trackX = layout.progressTrackX
            let trackTop = layout.progressTrackTopY
            let trackBottom = layout.trackEnd(above: weather)
            if trackBottom > trackTop + 4 {
                let fraction = CGFloat(min(1, max(0, model.progressFraction.isFinite ? model.progressFraction : 0)))
                let positionY = trackBottom - fraction * (trackBottom - trackTop)
                // Night mode can still have a light static map. Keep both edges opaque.
                let rail = niuDashColor("#14212C")
                cg.saveGState()
                cg.setLineCap(.round)
                func strokeTrack(to endY: CGFloat, width: CGFloat, color: UIColor) {
                    cg.setLineWidth(width)
                    cg.setStrokeColor(color.cgColor)
                    cg.move(to: CGPoint(x: trackX, y: trackBottom))
                    cg.addLine(to: CGPoint(x: trackX, y: endY))
                    cg.strokePath()
                }
                strokeTrack(to: trackTop, width: 10, color: .white)
                strokeTrack(to: trackTop, width: 7, color: rail)
                if positionY < trackBottom - 0.5 {
                    strokeTrack(to: positionY, width: 4, color: niuDashColor("#40EBC5"))
                }
                cg.translateBy(x: trackX, y: positionY)
                cg.setFillColor(rail.cgColor)
                cg.fillEllipse(in: CGRect(x: -10, y: -10, width: 20, height: 20))
                cg.setFillColor(UIColor.white.cgColor)
                cg.fillEllipse(in: CGRect(x: -8, y: -8, width: 16, height: 16))
                cg.setFillColor(rail.cgColor)
                cg.move(to: CGPoint(x: 0, y: -5.8))
                cg.addLine(to: CGPoint(x: 5.5, y: 4.5))
                cg.addLine(to: CGPoint(x: 0, y: 2))
                cg.addLine(to: CGPoint(x: -5.5, y: 4.5))
                cg.closePath()
                cg.fillPath()
                cg.restoreGState()
            }

            if let arrival = model.etaArrivalText, let minutes = model.etaMinutesText,
               let distance = model.etaDistanceText {
                let valueFont = UIFont.monospacedDigitSystemFont(ofSize: layout.compact ? 15 : 19, weight: .bold)
                let captionFont = UIFont.systemFont(ofSize: layout.compact ? 10 : 12, weight: .bold)
                let values = [arrival, minutes, distance]
                let captions = ["预计到达", "分钟", "公里"]
                let valueHeight = valueFont.lineHeight
                let captionHeight = captionFont.lineHeight
                let columnGap: CGFloat = layout.compact ? 8 : 10
                let horizontalPadding: CGFloat = layout.compact ? 9 : 11
                let widths: [CGFloat] = values.enumerated().map { index, value in
                    let valueWidth = (value as NSString).size(withAttributes: [.font: valueFont]).width
                    let captionWidth = (captions[index] as NSString).size(withAttributes: [.font: captionFont]).width
                    return max(valueWidth, captionWidth).rounded(.up)
                }
                let rawContentWidth = widths.reduce(0, +) + columnGap * CGFloat(max(0, widths.count - 1))
                let pillRect = layout.arrivalFrame(in: size, measuredWidth: rawContentWidth + horizontalPadding * 2,
                                                   weather: weather)
                fillInfoBox(UIBezierPath(roundedRect: pillRect, cornerRadius: layout.cardCornerRadius))
                let availableInner = pillRect.width - horizontalPadding * 2
                let scale = min(1, availableInner / max(1, rawContentWidth))
                cg.saveGState()
                defer { cg.restoreGState() }
                cg.translateBy(x: pillRect.midX, y: pillRect.midY)
                cg.scaleBy(x: scale, y: scale)
                cg.translateBy(x: -pillRect.midX, y: -pillRect.midY)
                let contentHeight = valueHeight + 1 + captionHeight
                let contentTop = pillRect.midY - contentHeight / 2
                var cursorX = pillRect.midX - rawContentWidth / 2
                for index in 0..<values.count {
                    let columnWidth = widths[index]
                    drawLine(values[index],
                             in: CGRect(x: cursorX, y: contentTop, width: columnWidth, height: valueHeight),
                             font: valueFont, color: primaryText, alignment: .center, lineBreak: .byClipping)
                    drawLine(captions[index],
                             in: CGRect(x: cursorX, y: contentTop + valueHeight + 1,
                                        width: columnWidth, height: captionHeight),
                             font: captionFont, color: secondaryText, alignment: .center, lineBreak: .byClipping)
                    cursorX += columnWidth + columnGap
                }
            } else {
                let pillFont = UIFont.monospacedDigitSystemFont(ofSize: layout.arrivalFontSize, weight: .semibold)
                let text = model.pillText.isEmpty ? "用时未知" : model.pillText
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                paragraph.lineBreakMode = .byTruncatingTail
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: pillFont, .foregroundColor: primaryText, .paragraphStyle: paragraph
                ]
                let measured = (text as NSString).size(withAttributes: attributes)
                let pillRect = layout.arrivalFrame(in: size,
                    measuredWidth: measured.width.rounded(.up) + layout.arrivalPillPaddingHorizontal * 2,
                    weather: weather)
                fillInfoBox(UIBezierPath(roundedRect: pillRect, cornerRadius: layout.cardCornerRadius))
                drawLine(text,
                         in: CGRect(x: pillRect.minX + layout.arrivalPillPaddingHorizontal,
                                    y: pillRect.midY - pillFont.lineHeight / 2,
                                    width: pillRect.width - layout.arrivalPillPaddingHorizontal * 2,
                                    height: pillFont.lineHeight),
                         font: pillFont, color: primaryText, alignment: .center, lineBreak: .byTruncatingTail)
            }
        }
    }

    private(set) var routeSummaryText: String?

    @discardableResult
    private func cancelDestinationRequests() -> Int {
        activeSearch?.cancel()
        activeSearch = nil
        activeDirections?.cancel()
        activeDirections = nil
        activeAmapSearchTask?.cancel()
        activeAmapSearchTask = nil
        activeAmapDirectionsTask?.cancel()
        activeAmapDirectionsTask = nil
        routeInFlight = false
        cancelMapSnapshot()
        pendingExplicitMapRefresh = false
        destinationRequestGeneration += 1
        mapBackoff = 0
        nextMapAttemptAt = 0
        return destinationRequestGeneration
    }

    private func cancelAutomaticReroute() {
        rerouteGeneration += 1
        rerouteInFlight = false
        activeRerouteDirections?.cancel()
        activeRerouteDirections = nil
        activeRerouteAmapTask?.cancel()
        activeRerouteAmapTask = nil
    }

    private func recentDestination(from item: MKMapItem) -> NiuRecentDestination {
        let placemark = item.placemark
        let name = (item.name ?? placemark.name)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let candidateArea = destinationArea?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackArea = [placemark.subLocality, placemark.locality, placemark.thoroughfare, placemark.name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let area = candidateArea?.isEmpty == false ? candidateArea : fallbackArea
        return NiuRecentDestination(
            name: name.isEmpty ? "已选终点" : name,
            area: area,
            latitude: placemark.coordinate.latitude,
            longitude: placemark.coordinate.longitude
        )
    }

    private func applyAcceptedDestination(_ item: MKMapItem, completion: (() -> Void)? = nil) {
        guard isRunning, !previewSuspended, mode == .liveMap else { return }
        destination = item
        cancelAutomaticReroute()
        NiuOffRouteReplanPolicy.reset(&offRouteReplanState)
        replanStatusMessage = nil
        routeOptions = []
        selectedRouteIndex = 0
        routeAttempted = false
        routeSummaryText = nil
        routeFailureMessage = nil
        lastRouteStatus = nil
        isNavigationFollowing = false
        etaEstimator.reset()
        cachedNavigationProgressKey = nil
        cachedNavigationProgress = nil
        stopVoiceGuidance(clearMarker: true)
        recordRouteGeometry(nil)
        invalidateMapSnapshotForExplicitRefresh()
        completion?()
        if latestLocation != nil {
            calculateRoute()
        } else {
            publishStatus("已选择终点：\(item.name ?? "终点")。等待 GPS 定位后规划骑行路线。")
        }
        requestImmediateMapRefresh()
    }

    func planRecentDestination(_ recent: NiuRecentDestination) {
        guard isRunning, !previewSuspended, mode == .liveMap,
              recent.latitude.isFinite, recent.longitude.isFinite,
              abs(recent.latitude) <= 90, abs(recent.longitude) <= 180 else { return }
        _ = cancelDestinationRequests()
        destinationArea = recent.area
        let placemark = MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: recent.latitude,
                                                                       longitude: recent.longitude))
        let item = MKMapItem(placemark: placemark)
        item.name = recent.name
        applyAcceptedDestination(item)
    }

    func cancelPlaceSearch() {
        guard activeSearch != nil || activeAmapSearchTask != nil else { return }
        _ = cancelDestinationRequests()
    }

    func searchDestination(query: String, choose: @escaping ([DestinationChoice]) -> Void,
                           completion: @escaping (Result<String, Error>) -> Void) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRunning, !previewSuspended, mode == .liveMap else {
            completion(.failure(NSError(domain: "NiuMap", code: 16,
                userInfo: [NSLocalizedDescriptionKey: "本机预览已暂停"])))
            return
        }
        guard !text.isEmpty else {
            completion(.failure(NSError(domain: "NiuMap", code: 1, userInfo: [NSLocalizedDescriptionKey: "请输入终点名称或地址"])))
            return
        }
        let requestID = cancelDestinationRequests()
        let provider = routeServiceProvider
        let configGeneration = routingConfigGeneration
        let offer: ([(MKMapItem, String?)]) -> Void = { [weak self] items in
            guard let self, !items.isEmpty else { return }
            let choices = items.map { item, area -> DestinationChoice in
                let point = item.placemark.coordinate
                let location = CLLocation(latitude: point.latitude, longitude: point.longitude)
                let distance = self.latestLocation.map { $0.distance(from: location) }
                var details: [String] = []
                if let meters = distance, meters.isFinite {
                    details.append(meters < 1000 ? String(format: "直线 %.0f 米", meters)
                                                : String(format: "直线 %.1f 公里", meters / 1000))
                }
                if let area, !area.isEmpty { details.append(area) }
                else { details.append(String(format: "%.5f, %.5f", point.latitude, point.longitude)) }
                let title = item.name ?? "未命名地点"
                return DestinationChoice(title: title, detail: details.joined(separator: " · ")) { [weak self] in
                    guard let self, self.destinationRequestGeneration == requestID,
                          self.routingConfigGeneration == configGeneration,
                          self.isRunning, !self.previewSuspended, self.mode == .liveMap else { return }
                    self.destinationArea = area
                    self.applyAcceptedDestination(item) { completion(.success(title)) }
                }
            }
            if choices.count == 1 { choices[0].select() }
            else {
                self.publishStatus("找到 \(choices.count) 个地点，请选择目的地。")
                choose(choices)
            }
        }
        publishStatus("正在使用\(provider.title)搜索终点…")
        switch provider {
        case .apple:
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = text
            if let location = latestLocation {
                request.region = MKCoordinateRegion(center: location.coordinate,
                                                    latitudinalMeters: 30_000, longitudinalMeters: 30_000)
            }
            let search = MKLocalSearch(request: request)
            activeSearch = search
            search.start { [weak self] response, error in
                DispatchQueue.main.async {
                    guard let self, requestID == self.destinationRequestGeneration,
                          configGeneration == self.routingConfigGeneration,
                          self.isRunning, !self.previewSuspended, self.mode == .liveMap else { return }
                    self.activeSearch = nil
                    if let error {
                        completion(.failure(error))
                        self.publishStatus("地点搜索失败（可能离线）：\(error.localizedDescription)")
                        return
                    }
                    guard let items = response?.mapItems, !items.isEmpty else {
                        completion(.failure(NSError(domain: "NiuMap", code: 2, userInfo: [NSLocalizedDescriptionKey: "未找到匹配地点"])))
                        self.publishStatus("未找到匹配地点，请换关键词重试。")
                        return
                    }
                    offer(items.prefix(10).map { item in
                        let place = item.placemark
                        return (item, place.title ?? place.locality ?? place.subLocality)
                    })
                }
            }
        case .amap:
            guard amapConsent else {
                let error = NSError(domain: "NiuMap", code: 11,
                                    userInfo: [NSLocalizedDescriptionKey: "请先勾选同意将关键词、位置和目的地发送至高德。"])
                completion(.failure(error))
                publishStatus("高德搜索未启用：请勾选同意发送关键词、位置和目的地。")
                return
            }
            guard !amapKey.isEmpty else {
                let error = NSError(domain: "NiuMap", code: 12,
                                    userInfo: [NSLocalizedDescriptionKey: "请填写高德 Web 服务 Key。"])
                completion(.failure(error))
                publishStatus("请先填写并保存高德 Web 服务 Key 到本机钥匙串。")
                return
            }
            guard let url = NiuAmapWeb.poiSearchURL(keywords: text, key: amapKey) else {
                let error = NSError(domain: "NiuMap", code: 13,
                                    userInfo: [NSLocalizedDescriptionKey: "高德搜索参数无效。"])
                completion(.failure(error))
                publishStatus("高德搜索参数无效，请检查关键词与 Key。")
                return
            }
            let task = amapClient.fetch(url) { [weak self] result in
                guard let self, requestID == self.destinationRequestGeneration,
                      configGeneration == self.routingConfigGeneration,
                      self.isRunning, !self.previewSuspended, self.mode == .liveMap else { return }
                self.activeAmapSearchTask = nil
                switch result {
                case .failure:
                    let error = NSError(domain: "NiuMap", code: 14,
                                        userInfo: [NSLocalizedDescriptionKey: "高德地点搜索失败，请检查网络、Key 或配额。"])
                    completion(.failure(error))
                    self.publishStatus("高德地点搜索失败，请检查网络、Key 或配额后重试。")
                case .success(let data):
                    do {
                        let pois = try NiuAmapWeb.parsePois(data: data)
                        offer(pois.prefix(10).map { poi in
                            let point = CLLocationCoordinate2D(latitude: poi.coordinate.latitude, longitude: poi.coordinate.longitude)
                            let item = MKMapItem(placemark: MKPlacemark(coordinate: point))
                            item.name = poi.name
                            return (item, poi.area)
                        })
                    } catch {
                        let error = NSError(domain: "NiuMap", code: 15,
                                            userInfo: [NSLocalizedDescriptionKey: "高德未找到匹配地点或响应无效。"])
                        completion(.failure(error))
                        self.publishStatus("高德地点搜索未返回可用结果，请更换关键词后重试。")
                    }
                }
            }
            activeAmapSearchTask = task
        }
    }

    func clearDestination() {
        _ = cancelDestinationRequests()
        cancelAutomaticReroute()
        NiuOffRouteReplanPolicy.reset(&offRouteReplanState)
        replanStatusMessage = nil
        routeAttempted = false
        destination = nil
        destinationArea = nil
        routeOptions = []
        selectedRouteIndex = 0
        routeSummaryText = nil
        routeFailureMessage = nil
        lastRouteStatus = nil
        isNavigationFollowing = false
        etaEstimator.reset()
        cachedNavigationProgressKey = nil
        cachedNavigationProgress = nil
        stopVoiceGuidance(clearMarker: true)
        recordRouteGeometry(nil)
        invalidateMapSnapshotForExplicitRefresh()
        if latestLocation != nil && locationAuthorized {
            publishStatus("已清除终点与路线，正在绘制当前位置地图…")
        } else {
            publishStatus("已清除终点与路线。")
        }
        requestImmediateMapRefresh()
    }

    private func failInitialRoutePlanning(_ message: String) {
        routeInFlight = false
        activeDirections = nil
        activeAmapDirectionsTask = nil
        routeOptions = []
        selectedRouteIndex = 0
        routeSummaryText = nil
        lastRouteStatus = nil
        isNavigationFollowing = false
        etaEstimator.reset()
        cachedNavigationProgressKey = nil
        cachedNavigationProgress = nil
        cancelAutomaticReroute()
        NiuOffRouteReplanPolicy.reset(&offRouteReplanState)
        replanStatusMessage = nil
        stopVoiceGuidance(clearMarker: true)
        recordRouteGeometry(nil)
        routeFailureMessage = message
        publishStatus(message)
    }

    private func calculateRoute() {
        guard isRunning, !previewSuspended, mode == .liveMap,
              let location = latestLocation, let destination, !routeInFlight, !routeAttempted else { return }
        routeAttempted = true
        routeInFlight = true
        let requestID = destinationRequestGeneration
        let configGeneration = routingConfigGeneration
        let provider = routeServiceProvider
        activeDirections?.cancel()
        activeDirections = nil
        activeAmapDirectionsTask?.cancel()
        activeAmapDirectionsTask = nil
        publishStatus("正在使用\(provider.title)计算路线…")
        switch provider {
        case .apple:
            let request = MKDirections.Request()
            request.source = MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate))
            request.destination = destination
            // 电动两轮优先请求骑行路线；旧编译器仅在 SDK 没有 .cycling 时使用已文档化的兼容值。
            #if compiler(>=6.4)
            request.transportType = .cycling
            #else
            request.transportType = MKDirectionsTransportType(rawValue: 8)
            #endif
            request.requestsAlternateRoutes = true
            let directions = MKDirections(request: request)
            activeDirections = directions
            directions.calculate { [weak self] response, error in
                DispatchQueue.main.async {
                    guard let self, requestID == self.destinationRequestGeneration,
                          configGeneration == self.routingConfigGeneration,
                          self.isRunning, !self.previewSuspended, self.mode == .liveMap else { return }
                    self.routeInFlight = false
                    self.activeDirections = nil
                    if let error {
                        self.failInitialRoutePlanning("Apple 骑行路线计算失败（可能离线、缺少骑行道路或地区不支持）：\(error.localizedDescription)。可更换终点后重试。")
                        return
                    }
                    guard let routes = response?.routes, !routes.isEmpty else {
                        self.failInitialRoutePlanning("未找到可用的 Apple 骑行路线，请更换终点后重试。")
                        return
                    }
                    let options = self.makeAppleRouteOptions(from: routes)
                    guard !options.isEmpty else {
                        self.failInitialRoutePlanning("未找到可用的 Apple 骑行路线，请更换终点后重试。")
                        return
                    }
                    self.routeSummaryText = "Apple 地图路线 · \(options.count) 条备选"
                    self.lastRouteStatus = self.routeSummaryText
                    self.routeFailureMessage = nil
                    self.applyPlannedRouteOptions(options, recordRecent: true)
                }
            }
        case .amap:
            guard amapConsent else {
                failInitialRoutePlanning("高德路线未启用：请勾选同意发送起点、终点与搜索关键词。")
                return
            }
            guard !amapKey.isEmpty else {
                failInitialRoutePlanning("请先填写高德 Web 服务 Key 后再规划路线。")
                return
            }
            let destinationPoint = NiuGeoPoint(latitude: destination.placemark.coordinate.latitude,
                                               longitude: destination.placemark.coordinate.longitude)
            let originPoint = NiuGeoPoint(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
            guard let url = NiuAmapWeb.directionURL(mode: amapVehicleMode, key: amapKey,
                                                    originWgs84: originPoint, destinationWgs84: destinationPoint,
                                                    plate: authorizedMotorPlate, plateConsent: hasAuthorizedMotorPlate) else {
                failInitialRoutePlanning("高德路线规划参数无效，请检查位置、终点与 Key。")
                return
            }
            let mode = amapVehicleMode
            let task = amapClient.fetch(url) { [weak self] result in
                guard let self, requestID == self.destinationRequestGeneration,
                      configGeneration == self.routingConfigGeneration,
                      self.isRunning, !self.previewSuspended, self.mode == .liveMap else { return }
                self.routeInFlight = false
                self.activeAmapDirectionsTask = nil
                switch result {
                case .failure:
                    self.failInitialRoutePlanning("高德路线规划失败，请检查网络、Key、配额或服务状态后重试。")
                case .success(let data):
                    do {
                        let options = try NiuAmapWeb.parseRoutes(data: data, mode: mode, plateSubmitted: self.hasAuthorizedMotorPlate)
                        self.routeSummaryText = "高德地图路线 · \(options.count) 条备选"
                        self.lastRouteStatus = self.routeSummaryText
                        self.routeFailureMessage = nil
                        self.applyPlannedRouteOptions(options, recordRecent: true)
                    } catch NiuAmapWebError.restrictedRoute {
                        self.failInitialRoutePlanning("高德路线规划失败：找到的摩托车路线均受限行约束，无法导航。")
                    } catch NiuAmapWebError.noUsableRoute {
                        self.failInitialRoutePlanning("高德路线规划失败：未找到可用的\(mode.title)路线，请更换终点或出行方式。")
                    } catch {
                        self.failInitialRoutePlanning("高德路线规划失败：响应无效，请检查 Key、配额或服务状态后重试。")
                    }
                }
            }
            activeAmapDirectionsTask = task
        }
    }

    private func startAutomaticReroute() {
        guard isRunning, !previewSuspended, mode == .liveMap, isNavigationFollowing, hasSelectedRoute,
              let location = latestLocation, let destination, !rerouteInFlight else {
            NiuOffRouteReplanPolicy.finishRequest(success: false, state: &offRouteReplanState)
            return
        }
        let provider = routeServiceProvider
        let destinationPoint = NiuGeoPoint(latitude: destination.placemark.coordinate.latitude,
                                           longitude: destination.placemark.coordinate.longitude)
        let originPoint = NiuGeoPoint(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        let destinationGeneration = destinationRequestGeneration
        let configGeneration = routingConfigGeneration
        let sessionGeneration = generation
        rerouteGeneration += 1
        let token = rerouteGeneration
        rerouteInFlight = true
        stopVoiceGuidance(clearMarker: false)
        replanStatusMessage = "已偏离路线，正在重新规划路线…"
        publishStatus(replanStatusMessage ?? "已偏离路线，正在重新规划路线…")
        switch provider {
        case .apple:
            let request = MKDirections.Request()
            request.source = MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate))
            request.destination = destination
            #if compiler(>=6.4)
            request.transportType = .cycling
            #else
            request.transportType = MKDirectionsTransportType(rawValue: 8)
            #endif
            request.requestsAlternateRoutes = true
            let directions = MKDirections(request: request)
            activeRerouteDirections = directions
            directions.calculate { [weak self] response, error in
                DispatchQueue.main.async {
                    guard let self,
                          token == self.rerouteGeneration,
                          sessionGeneration == self.generation,
                          destinationGeneration == self.destinationRequestGeneration,
                          configGeneration == self.routingConfigGeneration,
                          self.isRunning, !self.previewSuspended, self.mode == .liveMap,
                          self.isNavigationFollowing else { return }
                    self.rerouteInFlight = false
                    self.activeRerouteDirections = nil
                    if let error {
                        self.handleRerouteFailure("Apple 路线服务不可用：\(error.localizedDescription)")
                        return
                    }
                    let routes = response?.routes ?? []
                    let options = self.makeAppleRouteOptions(from: routes)
                    guard !options.isEmpty else {
                        self.handleRerouteFailure("未找到可用路线")
                        return
                    }
                    self.applyRerouteSuccess(options)
                }
            }
        case .amap:
            guard amapConsent, !amapKey.isEmpty,
                  let url = NiuAmapWeb.directionURL(mode: amapVehicleMode, key: amapKey,
                                                    originWgs84: originPoint, destinationWgs84: destinationPoint,
                                                    plate: authorizedMotorPlate, plateConsent: hasAuthorizedMotorPlate) else {
                handleRerouteFailure("高德设置未就绪，请检查 Key 与同意选项")
                return
            }
            let mode = amapVehicleMode
            let task = amapClient.fetch(url) { [weak self] result in
                guard let self,
                      token == self.rerouteGeneration,
                      sessionGeneration == self.generation,
                      destinationGeneration == self.destinationRequestGeneration,
                      configGeneration == self.routingConfigGeneration,
                      self.isRunning, !self.previewSuspended, self.mode == .liveMap,
                      self.isNavigationFollowing else { return }
                self.rerouteInFlight = false
                self.activeRerouteAmapTask = nil
                switch result {
                case .failure:
                    self.handleRerouteFailure("高德路线服务不可用")
                case .success(let data):
                    do {
                        let options = try NiuAmapWeb.parseRoutes(data: data, mode: mode, plateSubmitted: self.hasAuthorizedMotorPlate)
                        guard !options.isEmpty else {
                            self.handleRerouteFailure("未找到可用路线")
                            return
                        }
                        self.applyRerouteSuccess(options)
                    } catch NiuAmapWebError.restrictedRoute {
                        self.handleRerouteFailure("摩托车路线均受限行约束")
                    } catch NiuAmapWebError.noUsableRoute {
                        self.handleRerouteFailure("未找到可用\(mode.title)路线")
                    } catch {
                        self.handleRerouteFailure("响应无效")
                    }
                }
            }
            activeRerouteAmapTask = task
        }
    }

    private func applyRerouteSuccess(_ options: [NiuRouteOption]) {
        let unique = NiuRouteOption.distinct(options)
        guard let first = unique.first else {
            handleRerouteFailure("未找到可用路线")
            return
        }
        cancelAutomaticReroute()
        rerouteInFlight = false
        NiuOffRouteReplanPolicy.finishRequest(success: true, state: &offRouteReplanState)
        routeOptions = unique
        selectedRouteIndex = 0
        replanStatusMessage = nil
        stopVoiceGuidance(clearMarker: true)
        recordRouteGeometry(first.geometry)
        seedPlannedNavigationEtaAnchor()
        routeFailureMessage = nil
        invalidateMapSnapshotForExplicitRefresh()
        publishStatus("已重新规划路线，继续导航…")
        requestImmediateMapRefresh()
    }

    private func handleRerouteFailure(_ reason: String) {
        rerouteInFlight = false
        activeRerouteDirections = nil
        activeRerouteAmapTask = nil
        NiuOffRouteReplanPolicy.finishRequest(success: false, state: &offRouteReplanState)
        let message = "偏航重算失败，保留原路线：\(reason)"
        replanStatusMessage = message
        publishStatus(message)
    }

    // MARK: 骑行仪表（真实 GPS + 可选 BMS/云端 + 可选天气，原生绘制）

    private func scheduleDashboardTick(token: UUID) {
        guard !dashboardRefreshScheduled else { return }
        dashboardRefreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.dashboardRefreshScheduled = false
            self.dashboardTick(token: token)
        }
    }

    private func startDashboardTimer(token: UUID) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + 0.1, repeating: .milliseconds(250), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.scheduleDashboardTick(token: token) }
        timer.resume()
        dashboardTimer = timer
    }

    @MainActor
    private func dashboardTick(token: UUID) {
        guard token == generation, isRunning, !previewSuspended, mode == .rideDashboard else { return }
        let snapshot = currentSnapshot
        let options = NiuDashOptions.load()
        // 仅在此处按节流/同意策略异步发起天气请求；渲染函数本身从不访问网络。
        requestWeatherIfNeeded()
        let values = NiuDashData.read(snapshot, options)
        lastDashValues = values
        let status: String
        if snapshot.signalLost {
            status = "GPS 信号丢失（超过 8 秒未更新）"
        } else if snapshot.hasFix {
            status = "实时 GPS 数据"
        } else if !locationAuthorized && locationManager.authorizationStatus != .notDetermined {
            status = "定位权限被拒绝"
        } else {
            status = "等待真实 GPS 定位…"
        }
        statusText = status
        let weather: NiuWeatherDisplay? = dashboardWeatherSlot.report?.display
        let systemDark = currentSystemInterfaceStyle() == .dark
        let width = Int(targetSize.width), height = Int(targetSize.height)
        guard let buffer = renderDashboard(snapshot: snapshot, values: values, options: options,
                                           weather: weather, systemDark: systemDark,
                                           width: width, height: height) else { return }
        lock.withLock { latestBuffer = buffer; latestBufferAt = clock() }
        let image = isBackgroundExecution ? nil : latestImageFromBuffer()
        onFrame?(buffer)
        if !isBackgroundExecution { onPreviewImage?(image, status) }
    }

    @MainActor
    private func renderDashboard(snapshot: NiuRideSnapshot, values: NiuDashValues, options: NiuDashOptions,
                                 weather: NiuWeatherDisplay?, systemDark: Bool,
                                 width: Int, height: Int) -> CVPixelBuffer? {
        guard let image = NiuDashRenderer.shared.renderImage(snapshot: snapshot, values: values,
                                                             options: options, weather: weather,
                                                             systemDark: systemDark,
                                                             width: width, height: height),
              let cgImage = image.cgImage else { return nil }
        return NiuPixelBufferRenderer.render(image: cgImage, width: width, height: height, aspectFit: false)
    }
}

// MARK: - App 内独立投屏面板（仅小牛输出显示）

final class NiuAspectPreviewView: UIImageView {
    private let collapsesWhenEmpty: Bool
    private var aspectConstraint: NSLayoutConstraint?
    private var zeroHeightConstraint: NSLayoutConstraint?
    private var aspectRatio: CGFloat?

    init(collapsesWhenEmpty: Bool) {
        self.collapsesWhenEmpty = collapsesWhenEmpty
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        contentMode = .scaleAspectFit
        backgroundColor = .black
        if collapsesWhenEmpty {
            let constraint = heightAnchor.constraint(equalToConstant: 0)
            constraint.priority = UILayoutPriority(999)
            constraint.isActive = true
            zeroHeightConstraint = constraint
            isHidden = true
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @discardableResult
    func setAspectRatio(width: CGFloat, height: CGFloat) -> Bool {
        guard let ratio = NiuPreviewGeometry.aspectRatio(width: width, height: height) else { return false }
        apply(ratio: ratio)
        return true
    }

    func updateImage(_ image: UIImage?) {
        guard let image, let ratio = NiuPreviewGeometry.aspectRatio(for: image.size) else {
            self.image = nil
            if collapsesWhenEmpty { collapse() }
            return
        }
        apply(ratio: ratio)
        self.image = image
        isHidden = false
    }

    private func apply(ratio: CGFloat) {
        guard aspectRatio.map({ abs($0 - ratio) >= 0.0001 }) ?? true else { return }
        aspectRatio = ratio
        aspectConstraint?.isActive = false
        zeroHeightConstraint?.isActive = false
        let constraint = heightAnchor.constraint(equalTo: widthAnchor, multiplier: 1 / ratio)
        constraint.priority = UILayoutPriority(999)
        constraint.isActive = true
        aspectConstraint = constraint
    }

    private func collapse() {
        aspectConstraint?.isActive = false
        aspectConstraint = nil
        aspectRatio = nil
        zeroHeightConstraint?.isActive = true
        isHidden = true
    }
}

final class NiuIndependentPanelView: UIView {
    var onModeChange: ((NiuProjectionSourceMode) -> Void)?
    var onOpenDetails: (() -> Void)?
    private let titleLabel = UILabel()
    private let modeControl: UISegmentedControl
    private let detailLabel = UILabel()
    private let statusLabel = UILabel()
    private let previewView = NiuAspectPreviewView(collapsesWhenEmpty: true)
    private let detailsButton = UIButton(type: .system)
    private(set) var selectedMode: NiuProjectionSourceMode = .carPlay

    override init(frame: CGRect) {
        modeControl = UISegmentedControl(items: NiuProjectionSourceMode.allCases.map(\.shortTitle))
        super.init(frame: frame)
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 18
        layer.cornerCurve = .continuous
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14)
        ])
        titleLabel.text = "小牛独立投屏来源"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.numberOfLines = 0
        titleLabel.adjustsFontForContentSizeCategory = true
        stack.addArrangedSubview(titleLabel)
        modeControl.selectedSegmentIndex = 0
        for (index, mode) in NiuProjectionSourceMode.allCases.enumerated() {
            modeControl.setTitle(mode.shortTitle, forSegmentAt: index)
        }
        modeControl.accessibilityLabel = "小牛画面来源"
        modeControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let mode = self.modeForSelectedIndex()
            self.selectedMode = mode
            self.refresh(mode: mode)
            self.onModeChange?(mode)
        }, for: .valueChanged)
        stack.addArrangedSubview(modeControl)
        detailLabel.font = .preferredFont(forTextStyle: .footnote)
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 0
        detailLabel.adjustsFontForContentSizeCategory = true
        stack.addArrangedSubview(detailLabel)
        previewView.layer.cornerRadius = 8
        previewView.clipsToBounds = true
        stack.addArrangedSubview(previewView)
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        statusLabel.adjustsFontForContentSizeCategory = true
        stack.addArrangedSubview(statusLabel)
        detailsButton.configuration = .tinted()
        detailsButton.configuration?.title = "打开设置"
        detailsButton.addAction(UIAction { [weak self] _ in self?.onOpenDetails?() }, for: .touchUpInside)
        stack.addArrangedSubview(detailsButton)
        refresh(mode: .carPlay)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func modeForSelectedIndex() -> NiuProjectionSourceMode {
        let modes = NiuProjectionSourceMode.allCases
        return modes.indices.contains(modeControl.selectedSegmentIndex) ? modes[modeControl.selectedSegmentIndex] : .carPlay
    }

    func setMode(_ mode: NiuProjectionSourceMode) {
        selectedMode = mode
        if let index = NiuProjectionSourceMode.allCases.firstIndex(of: mode) {
            modeControl.selectedSegmentIndex = index
        }
        refresh(mode: mode)
    }

    func refresh(mode: NiuProjectionSourceMode? = nil, running: Bool = false, status: String? = nil) {
        let current = mode ?? selectedMode
        detailLabel.text = current.detail
        modeControl.isEnabled = !running
        detailsButton.isEnabled = current.isIndependent
        if let status {
            statusLabel.text = status
        } else if !current.isIndependent {
            statusLabel.text = "当前保持 CarPlay 默认来源；选择其他来源后才能使用独立投屏。"
        } else if statusLabel.text?.isEmpty ?? true {
            statusLabel.text = "独立来源不需要 CarPlay 身份、监听服务或凭据。"
        }
    }

    func updatePreview(_ image: UIImage?, status: String? = nil) {
        previewView.updateImage(image)
        if let status, statusLabel.text != status { statusLabel.text = status }
    }
}

// MARK: - 独立投屏详情页（预览、地图控制、系统屏幕直播）

final class NiuIndependentProjectionViewController: UIViewController, MKMapViewDelegate, UITextFieldDelegate, UIGestureRecognizerDelegate {
    let coordinator: NiuIndependentCoordinator
    var onModeChange: ((NiuProjectionSourceMode) -> Void)?
    var onRequestStart: (() -> Void)?
    var onRequestStop: (() -> Void)?
    var onRequestTargetSize: ((NiuProjectionSourceMode) -> CGSize)?

    private let initialTargetSize: CGSize
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let sourceHeadingLabel = UILabel()
    private let modeControl = UISegmentedControl(items: NiuProjectionSourceMode.allCases.map(\.title))
    private let detailLabel = UILabel()
    private let warningLabel = UILabel()
    private let statusLabel = UILabel()
    private let previewView = NiuAspectPreviewView(collapsesWhenEmpty: false)
    private weak var mapWaitingLabel: UILabel?
    private let startButton = UIButton(type: .system)
    private let liveMapStatusContainer = UIStackView()
    private let liveMapRunningRow = UIStackView()
    private let liveMapStatusLabel = UILabel()
    private let stopProjectionButton = UIButton(type: .system)
    private let liveMapStartButton = UIButton(type: .system)
    private let mapControls = UIView()
    private let destinationStack = UIStackView()
    private let destinationMyLocationRow = UIStackView()
    private let destinationInputRow = UIStackView()
    private let destinationChoices = UIStackView()
    private var choiceGeneration: Int?
    private let destinationReadyRow = UIStackView()
    private let destinationNameLabel = UILabel()
    private let changeDestinationButton = UIButton(type: .system)
    private let searchField = UITextField()
    private let searchButton = UIButton(type: .system)
    private let clearRouteButton = UIButton(type: .system)
    private let navigationButton = UIButton(type: .system)
    private let recentsSection = UIStackView()
    private let recentsList = UIStackView()
    private let viewAllRecentsButton = UIButton(type: .system)
    private let routeSummaryContainer = UIStackView()
    private let routeWarningLabel = UILabel()
    private let routeActionsRow = UIStackView()
    private let voiceCard = UIView()
    private let voiceSwitch = UISwitch()
    private let routeOptionsScroll = UIScrollView()
    private let routeOptionsStack = UIStackView()
    private let routingSettingsCard = UIView()
    private let routingSettingsStack = UIStackView()
    private let providerControl = UISegmentedControl(items: NiuRouteProvider.allCases.map(\.title))
    private let mapModeControl = UISegmentedControl(items: NiuMapAppearanceMode.allCases.map(\.title))
    private let amapSettingsStack = UIStackView()
    private let amapKeyField = UITextField()
    private let amapVehicleControl = UISegmentedControl(items: NiuAmapVehicleMode.allCases.map(\.title))
    private let amapConsentSwitch = UISwitch()
    private let motorPlateStack = UIStackView()
    private let motorPlateField = UITextField()
    private let motorPlateConsentRow = UIStackView()
    private let motorPlateConsent = UISwitch()
    private let motorPlateStorageStatus = UILabel()
    private let amapHowToButton = UIButton(type: .system)
    private let mapZoomRow = UIStackView()
    private let zoomButtons = (0..<3).map { _ in UIButton(type: .system) }
    private let weatherOffsetRow = UIStackView()
    private let weatherOffsetSlider = UISlider()
    private let weatherOffsetValue = UILabel()
    private let weatherVerticalRow = UIStackView()
    private let weatherVerticalSlider = UISlider()
    private let weatherVerticalValue = UILabel()
    private let mapWeatherSwitch = UISwitch()
    private let mapWeatherRow = UIStackView()
    private let mapWeatherStatusLabel = UILabel()
    private let mapSpeedSwitch = UISwitch()
    private let mapInfoBoxTransparencyRow = UIStackView()
    private let mapInfoBoxTransparencySlider = UISlider()
    private let mapInfoBoxTransparencyValueLabel = UILabel()
    private let amapVehicleLabel = UILabel()
    private let amapConsentRow = UIStackView()
    private let replanCard = UIView()
    private let replanControl = UISegmentedControl(items: NiuOffRouteReplanThreshold.allCases.map(\.title))
    private let routeInfoButton = UIButton(type: .system)
    private let broadcastContainer = UIStackView()
    private let broadcastNote = UILabel()
    private let broadcastPicker = RPSystemBroadcastPickerView()
    private weak var pickerHost: UIView?
    private let usableBroadcastExtensionID: String?
    private var selectedMode: NiuProjectionSourceMode
    private var previewImage: UIImage?
    private var pendingSearchReveal = false
    private var lastSearchViewportSize: CGSize = .zero
    private var lastSearchFieldFrame: CGRect = .zero
    private var lastNavigationButtonFollowing: Bool?
    private var lastProjectionButtonPrimary: Bool?
    private var currentRecents: [NiuRecentDestination] = []
    private var lastRecentsRevisionSeen = -1
    private var lastLiveMapRunning: Bool?
    private var lastRouteReady: Bool?
    private var lastDestinationEditing = false
    private var isEditingDestination = false
    private var lastStatusRowText: String?
    private var lastDestNameText: String?
    private var lastRouteWarningText: String?
    private var lastRouteOptionsSignature: String?
    private var lastRoutingProvider: NiuRouteProvider?
    private var lastAmapVehicle: NiuAmapVehicleMode?
    private var lastAmapConsent: Bool?
    private var lastMapWeather: Bool?
    private var lastMapAppearanceMode: NiuMapAppearanceMode?
    private var lastMapInfoBoxTransparency: Double?
    private var lastReplanThreshold: NiuOffRouteReplanThreshold?
    private var keyPersistenceWorkItem: DispatchWorkItem?
    private var pendingKeyPersistenceText: String?

    // 骑行仪表手机端设置（仅在选中骑行仪表时显示；持久化并即时刷新预览/投屏）
    private let dashboardControls = UIView()
    private let dashboardStack = UIStackView()
    private let dashModeControl = UISegmentedControl(items: ["自动", "日间", "夜间"])
    private let dashModeStatusLabel = UILabel()
    private let dashSceneButtons = (0..<3).map { _ in UIButton(type: .custom) }
    private let dashSceneImages = (0..<3).map { _ in UIImageView() }
    private let dashSceneCaptions = (0..<3).map { _ in UILabel() }
    private let dashSocControl = UISegmentedControl(items: ["BMS", "云端"])
    private let dashRangeControl = UISegmentedControl(items: ["实时", "云端"])
    private let dashBMSControls = UIStackView()
    private let dashMasterSwitch = UISwitch()
    private let dashFieldSwitches: [UISwitch] = (0..<6).map { _ in UISwitch() }
    private let dashNoteLabel = UILabel()
    private let dashWeatherSwitch = UISwitch()
    private let dashWeatherStatusLabel = UILabel()
    private let dashCloudRow = UIStackView()
    private let dashCloudStatusLabel = UILabel()
    private let dashCloudRefreshButton = UIButton(type: .system)
    private var dashOptions = NiuDashOptions()
    private var dashStoredBits = 63
    private let dashFieldLabels = NiuDashFormatting.metricLabels
    private var lastDashSceneNight: Bool?

    init(coordinator: NiuIndependentCoordinator, mode: NiuProjectionSourceMode, initialTargetSize: CGSize) {
        self.coordinator = coordinator
        self.selectedMode = mode
        self.initialTargetSize = initialTargetSize
        self.usableBroadcastExtensionID = NiuIndependentSettings.availableBroadcastExtensionIdentifier()
        let stored = NiuDashPreferences.loadState()
        self.dashOptions = stored.options
        self.dashStoredBits = stored.storedBits
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "小牛独立投屏"
        view.backgroundColor = .systemGroupedBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.flushAmapKeyPersistence(applyToProducer: true)
            self?.endSearchEditing()
            self?.dismiss(animated: true)
        })
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .interactive
        scroll.alwaysBounceVertical = true
        view.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        ])
        let backgroundTap = UITapGestureRecognizer(target: self, action: #selector(handleBackgroundTap(_:)))
        backgroundTap.cancelsTouchesInView = false
        backgroundTap.delegate = self
        view.addGestureRecognizer(backgroundTap)
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24)
        ])
        sourceHeadingLabel.text = "画面来源"
        sourceHeadingLabel.font = .preferredFont(forTextStyle: .headline)
        sourceHeadingLabel.numberOfLines = 0
        stack.addArrangedSubview(sourceHeadingLabel)
        modeControl.selectedSegmentIndex = NiuProjectionSourceMode.allCases.firstIndex(of: selectedMode) ?? 0
        modeControl.addAction(UIAction { [weak self] _ in self?.modeChanged() }, for: .valueChanged)
        stack.addArrangedSubview(modeControl)
        detailLabel.font = .preferredFont(forTextStyle: .footnote)
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 0
        stack.addArrangedSubview(detailLabel)
        warningLabel.text = "独立来源只在你主动点击开始后运行，不启动 CarPlay、不需要 MFi 身份，也不会解除蓝牙车辆授权。"
        warningLabel.font = .preferredFont(forTextStyle: .footnote)
        warningLabel.textColor = .secondaryLabel
        warningLabel.numberOfLines = 0
        stack.addArrangedSubview(warningLabel)
        configureLiveMapStatusViews()
        stack.addArrangedSubview(liveMapStatusContainer)
        if !previewView.setAspectRatio(width: initialTargetSize.width, height: initialTargetSize.height) {
            previewView.setAspectRatio(width: 16, height: 9)
        }
        previewView.layer.cornerRadius = 12
        previewView.clipsToBounds = true
        stack.addArrangedSubview(previewView)
        let waiting = UILabel()
        waiting.text = "正在获取定位和地图…"
        waiting.textColor = .lightGray
        waiting.isHidden = selectedMode != .liveMap
        waiting.font = .preferredFont(forTextStyle: .subheadline)
        waiting.textAlignment = .center
        waiting.numberOfLines = 0
        waiting.translatesAutoresizingMaskIntoConstraints = false
        previewView.addSubview(waiting)
        NSLayoutConstraint.activate([
            waiting.centerXAnchor.constraint(equalTo: previewView.centerXAnchor),
            waiting.centerYAnchor.constraint(equalTo: previewView.centerYAnchor),
            waiting.widthAnchor.constraint(lessThanOrEqualTo: previewView.widthAnchor, multiplier: 0.9)
        ])
        mapWaitingLabel = waiting
        let zoomTitle = UILabel()
        zoomTitle.text = "地图缩放"
        mapZoomRow.alignment = .center
        mapZoomRow.addArrangedSubview(zoomTitle)
        for (index, button) in zoomButtons.enumerated() {
            button.accessibilityLabel = ["缩小地图", "恢复自动缩放", "放大地图"][index]
            button.widthAnchor.constraint(equalToConstant: 64).isActive = true
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
            button.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                let producer = self.coordinator.producer
                producer.setMapZoom(index == 1 ? 0 : producer.mapZoomStep + index - 1)
                self.refreshLiveMapSection()
            }, for: .touchUpInside)
            mapZoomRow.addArrangedSubview(button)
        }
        zoomButtons[0].setTitle("−", for: .normal)
        zoomButtons[2].setTitle("＋", for: .normal)
        stack.addArrangedSubview(mapZoomRow)
        statusLabel.font = .preferredFont(forTextStyle: .callout)
        statusLabel.textColor = .systemBlue
        statusLabel.numberOfLines = 0
        stack.addArrangedSubview(statusLabel)
        configureDashboardControls()
        stack.addArrangedSubview(dashboardControls)
        configureRouteOptionsRow()
        stack.addArrangedSubview(routeOptionsScroll)
        configureDestinationCard()
        stack.addArrangedSubview(mapControls)
        configureRecentsSection()
        stack.addArrangedSubview(recentsSection)
        configureRouteSummaryViews()
        stack.addArrangedSubview(routeSummaryContainer)
        configureRoutingSettingsCard()
        stack.addArrangedSubview(routingSettingsCard)
        configureReplanCard()
        stack.addArrangedSubview(replanCard)
        configureVoiceCard()
        stack.addArrangedSubview(voiceCard)
        startButton.configuration = .borderedProminent()
        startButton.configuration?.title = "开始独立投屏"
        startButton.addAction(UIAction { [weak self] _ in self?.toggleStart() }, for: .touchUpInside)
        stack.addArrangedSubview(startButton)
        configureRouteInfoButton()
        stack.addArrangedSubview(routeInfoButton)

        broadcastNote.font = .preferredFont(forTextStyle: .footnote)
        broadcastNote.textColor = .secondaryLabel
        broadcastNote.numberOfLines = 0
        broadcastNote.text = "手机整屏需要系统 ReplayKit 直播：点击下方系统按钮，在「屏幕录制」选择 CarWithin 并手动开始。不采集麦克风/音频；系统允许时扩展会保持 Wi-Fi 输出，离开 App 后受系统后台策略影响，详见文档。"
        broadcastContainer.axis = .vertical
        broadcastContainer.spacing = 8
        addScreenVideoControls()
        broadcastContainer.addArrangedSubview(broadcastNote)
        let host = UIView()
        host.translatesAutoresizingMaskIntoConstraints = false
        host.heightAnchor.constraint(equalToConstant: 48).isActive = true
        broadcastPicker.translatesAutoresizingMaskIntoConstraints = false
        broadcastPicker.preferredExtension = usableBroadcastExtensionID ??
            NiuIndependentSettings.broadcastExtensionBundleIdentifier()
        broadcastPicker.showsMicrophoneButton = false
        host.addSubview(broadcastPicker)
        NSLayoutConstraint.activate([
            broadcastPicker.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            broadcastPicker.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            broadcastPicker.widthAnchor.constraint(equalToConstant: 44),
            broadcastPicker.heightAnchor.constraint(equalToConstant: 44)
        ])
        pickerHost = host
        broadcastContainer.addArrangedSubview(host)
        stack.addArrangedSubview(broadcastContainer)

        // 预览与状态通过 coordinator 的当前值轮询，避免覆盖首页面板的回调。
        refreshUI()
    }

    private func addScreenVideoControls() {
        guard let shared = NiuBroadcastSharedStore.sharedDefaults() else { return }
        var choice = NiuScreenVideoChoice.load(shared)
        let title = UILabel()
        title.font = .preferredFont(forTextStyle: .headline)
        title.text = "智能视频投屏"
        let modes = UISegmentedControl(items: ["原始画面", "智能识别视频区域", "手动框选区域"])
        modes.selectedSegmentIndex = choice.mode.rawValue
        modes.apportionsSegmentWidthsByContent = true
        let help = UILabel()
        help.font = .preferredFont(forTextStyle: .footnote)
        help.textColor = .secondaryLabel
        help.numberOfLines = 0
        let editor = NiuScreenBoxEditor()
        editor.box = choice.box
        let reset = UIButton(type: .system)
        reset.setTitle("重置 16:9", for: .normal)
        let row = UIStackView(arrangedSubviews: [editor, reset])
        row.alignment = .center
        row.spacing = 20
        row.distribution = .equalSpacing
        let screen = view.window?.windowScene?.screen.bounds.size ?? UIScreen.main.bounds.size
        let ratio = min(screen.width, screen.height) / max(1, max(screen.width, screen.height))
        let height = editor.heightAnchor.constraint(equalToConstant: 268)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([height, editor.widthAnchor.constraint(equalTo: editor.heightAnchor, multiplier: ratio)])
        func update() {
            row.isHidden = choice.mode != .manual
            switch choice.mode {
            case .original: help.text = "按原比例显示完整画面。"
            case .smart: help.text = "自动识别竖屏上方的横向视频。未识别或转为横屏时显示完整画面，可能包含通知。"
            case .manual: help.text = "竖屏示意图 · 拖动选框移动，拖动边角调整大小。横屏时显示完整画面。"
            }
        }
        modes.addAction(UIAction { [weak modes] _ in
            guard let modes, let mode = NiuScreenVideoMode(rawValue: modes.selectedSegmentIndex) else { return }
            choice.mode = mode
            choice.save(shared)
            update()
        }, for: .valueChanged)
        editor.onCommit = { rect in
            choice.box = rect
            choice.save(shared)
        }
        reset.addAction(UIAction { [weak editor] _ in
            choice.box = CGRect(x: 0, y: 0.04, width: 1, height: ratio * 9 / 16)
            editor?.box = choice.box
            choice.save(shared)
        }, for: .touchUpInside)
        for item in [title, modes, help, row] as [UIView] { broadcastContainer.addArrangedSubview(item) }
        update()
    }

    private func makeIconView(_ name: String, color: UIColor, pointSize: CGFloat = 15) -> UIImageView {
        let view = UIImageView(image: UIImage(systemName: name,
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)))
        view.tintColor = color
        view.contentMode = .scaleAspectFit
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: 20).isActive = true
        view.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return view
    }

    private func makeSpacer() -> UIView {
        let view = UIView()
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    private func makeHairline() -> UIView {
        let view = UIView()
        view.backgroundColor = .separator
        view.translatesAutoresizingMaskIntoConstraints = false
        view.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
        return view
    }

    private func configureLiveMapStatusViews() {
        liveMapStatusContainer.axis = .vertical
        liveMapStatusContainer.spacing = 8
        liveMapRunningRow.axis = .horizontal
        liveMapRunningRow.spacing = 8
        liveMapRunningRow.alignment = .center
        let dot = UIImageView(image: UIImage(systemName: "circle.fill"))
        dot.tintColor = .systemGreen
        dot.contentMode = .scaleAspectFit
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 8).isActive = true
        liveMapStatusLabel.font = .preferredFont(forTextStyle: .subheadline)
        liveMapStatusLabel.textColor = .label
        liveMapStatusLabel.text = "投屏中"
        liveMapStatusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        stopProjectionButton.configuration = .plain()
        stopProjectionButton.configuration?.title = "停止投屏"
        stopProjectionButton.configuration?.baseForegroundColor = .systemRed
        stopProjectionButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 0)
        stopProjectionButton.addAction(UIAction { [weak self] _ in self?.toggleStart() }, for: .touchUpInside)
        liveMapRunningRow.addArrangedSubview(dot)
        liveMapRunningRow.addArrangedSubview(liveMapStatusLabel)
        liveMapRunningRow.addArrangedSubview(makeSpacer())
        liveMapRunningRow.addArrangedSubview(stopProjectionButton)
        liveMapStartButton.configuration = .borderedProminent()
        liveMapStartButton.configuration?.title = "开始独立投屏"
        liveMapStartButton.addAction(UIAction { [weak self] _ in self?.toggleStart() }, for: .touchUpInside)
        liveMapStatusContainer.addArrangedSubview(liveMapRunningRow)
        liveMapStatusContainer.addArrangedSubview(liveMapStartButton)
    }

    private func makeDashboardTitleLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .label
        label.adjustsFontForContentSizeCategory = true
        return label
    }

    private func configureDashboardControls() {
        dashboardControls.backgroundColor = .secondarySystemGroupedBackground
        dashboardControls.layer.cornerRadius = 14
        dashboardControls.clipsToBounds = true
        dashboardStack.axis = .vertical
        dashboardStack.spacing = 10
        dashboardStack.isLayoutMarginsRelativeArrangement = true
        dashboardStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
        dashboardStack.translatesAutoresizingMaskIntoConstraints = false
        dashboardControls.addSubview(dashboardStack)
        NSLayoutConstraint.activate([
            dashboardStack.topAnchor.constraint(equalTo: dashboardControls.topAnchor),
            dashboardStack.leadingAnchor.constraint(equalTo: dashboardControls.leadingAnchor),
            dashboardStack.trailingAnchor.constraint(equalTo: dashboardControls.trailingAnchor),
            dashboardStack.bottomAnchor.constraint(equalTo: dashboardControls.bottomAnchor)
        ])

        let heading = UILabel()
        heading.text = "骑行仪表设置"
        heading.font = .preferredFont(forTextStyle: .subheadline)
        heading.textColor = .secondaryLabel
        heading.adjustsFontForContentSizeCategory = true
        dashboardStack.addArrangedSubview(heading)

        // 显示模式
        let modeHeader = UIStackView(arrangedSubviews: [makeDashboardTitleLabel("显示模式"), makeSpacer(), dashModeStatusLabel])
        modeHeader.axis = .horizontal
        modeHeader.spacing = 8
        modeHeader.alignment = .firstBaseline
        dashModeStatusLabel.font = .preferredFont(forTextStyle: .caption1)
        dashModeStatusLabel.textColor = .secondaryLabel
        dashModeStatusLabel.adjustsFontForContentSizeCategory = true
        dashModeStatusLabel.textAlignment = .right
        dashModeStatusLabel.numberOfLines = 0
        dashboardStack.addArrangedSubview(modeHeader)
        dashModeControl.selectedSegmentIndex = dashOptions.mode
        dashModeControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.dashOptions.mode = max(0, min(2, self.dashModeControl.selectedSegmentIndex))
            self.saveAndApplyDashboardOptions()
        }, for: .valueChanged)
        dashboardStack.addArrangedSubview(dashModeControl)

        // 背景设置（原生三张场景缩略预览）
        dashboardStack.addArrangedSubview(makeDashboardTitleLabel("背景设置"))
        let sceneRow = UIStackView(arrangedSubviews: dashSceneButtons)
        sceneRow.axis = .horizontal
        sceneRow.spacing = 8
        sceneRow.distribution = .fillEqually
        let sceneTitles = ["雪山", "日落余晖", "纯黑"]
        for (index, button) in dashSceneButtons.enumerated() {
            let image = dashSceneImages[index]
            image.contentMode = .scaleAspectFill
            image.clipsToBounds = true
            image.layer.cornerRadius = 9
            image.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            image.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            let caption = dashSceneCaptions[index]
            caption.text = sceneTitles[index]
            caption.font = .preferredFont(forTextStyle: .caption1)
            caption.adjustsFontForContentSizeCategory = true
            caption.numberOfLines = 0
            caption.textAlignment = .center
            let content = UIStackView(arrangedSubviews: [image, caption])
            content.axis = .vertical
            content.spacing = 4
            content.isUserInteractionEnabled = false
            content.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(content)
            NSLayoutConstraint.activate([
                content.topAnchor.constraint(equalTo: button.topAnchor),
                content.leadingAnchor.constraint(equalTo: button.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: button.trailingAnchor),
                content.bottomAnchor.constraint(equalTo: button.bottomAnchor),
                image.heightAnchor.constraint(equalTo: image.widthAnchor, multiplier: 0.45),
                button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
            ])
            button.accessibilityLabel = "背景：\(sceneTitles[index])"
            button.addAction(UIAction { [weak self] _ in self?.selectDashboardScene(index) }, for: .touchUpInside)
        }
        dashboardStack.addArrangedSubview(sceneRow)

        // 电量来源 / 预计续航
        let socGroup = UIStackView()
        socGroup.axis = .vertical
        socGroup.spacing = 6
        socGroup.addArrangedSubview(makeDashboardTitleLabel("电量来源"))
        dashSocControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let cloud = self.dashSocControl.selectedSegmentIndex == 1
            self.dashOptions.cloudSoc = cloud
            self.saveAndApplyDashboardOptions()
            if cloud { self.refreshCloudFromSelector() }
        }, for: .valueChanged)
        let socRetap = UITapGestureRecognizer(target: self, action: #selector(dashboardSocRetapped))
        socRetap.cancelsTouchesInView = false
        dashSocControl.addGestureRecognizer(socRetap)
        socGroup.addArrangedSubview(dashSocControl)
        let rangeGroup = UIStackView()
        rangeGroup.axis = .vertical
        rangeGroup.spacing = 6
        rangeGroup.addArrangedSubview(makeDashboardTitleLabel("预计续航"))
        dashRangeControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let cloud = self.dashRangeControl.selectedSegmentIndex == 1
            self.dashOptions.cloudRange = cloud
            self.saveAndApplyDashboardOptions()
            if cloud { self.refreshCloudFromSelector() }
        }, for: .valueChanged)
        let rangeRetap = UITapGestureRecognizer(target: self, action: #selector(dashboardRangeRetapped))
        rangeRetap.cancelsTouchesInView = false
        dashRangeControl.addGestureRecognizer(rangeRetap)
        rangeGroup.addArrangedSubview(dashRangeControl)
        let selectRow = UIStackView(arrangedSubviews: [socGroup, rangeGroup])
        selectRow.axis = .horizontal
        selectRow.spacing = 12
        selectRow.distribution = .fillEqually
        selectRow.alignment = .top
        dashboardStack.addArrangedSubview(selectRow)

        dashCloudStatusLabel.font = .preferredFont(forTextStyle: .caption1)
        dashCloudStatusLabel.textColor = .secondaryLabel
        dashCloudStatusLabel.adjustsFontForContentSizeCategory = true
        dashCloudStatusLabel.numberOfLines = 0
        dashCloudStatusLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        dashCloudRefreshButton.configuration = .plain()
        dashCloudRefreshButton.configuration?.title = "刷新云端数据"
        dashCloudRefreshButton.configuration?.baseForegroundColor = .systemBlue
        dashCloudRefreshButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 0)
        dashCloudRefreshButton.contentHorizontalAlignment = .trailing
        dashCloudRefreshButton.setContentHuggingPriority(.required, for: .horizontal)
        dashCloudRefreshButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        dashCloudRefreshButton.addAction(UIAction { [weak self] _ in self?.refreshCloudFromSelector() }, for: .touchUpInside)
        dashCloudRow.axis = .horizontal
        dashCloudRow.spacing = 8
        dashCloudRow.alignment = .center
        dashCloudRow.addArrangedSubview(dashCloudStatusLabel)
        dashCloudRow.addArrangedSubview(makeSpacer())
        dashCloudRow.addArrangedSubview(dashCloudRefreshButton)
        dashCloudRow.isHidden = true
        dashboardStack.addArrangedSubview(dashCloudRow)

        // 电池与 BMS 总开关 + 六项独立开关
        let batteryHeader = UIStackView(arrangedSubviews: [makeDashboardTitleLabel("电池与 BMS"), makeSpacer(), dashMasterSwitch])
        batteryHeader.axis = .horizontal
        batteryHeader.spacing = 8
        batteryHeader.alignment = .center
        dashMasterSwitch.accessibilityLabel = "显示电池与 BMS"
        dashMasterSwitch.addAction(UIAction { [weak self] _ in self?.dashboardMasterChanged() }, for: .valueChanged)
        dashBMSControls.axis = .vertical
        dashBMSControls.spacing = dashboardStack.spacing
        dashBMSControls.addArrangedSubview(batteryHeader)

        let fieldsGrid = UIStackView()
        fieldsGrid.axis = .vertical
        fieldsGrid.spacing = 4
        for row in 0..<3 {
            let rowStack = UIStackView()
            rowStack.axis = .horizontal
            rowStack.spacing = 8
            rowStack.distribution = .fillEqually
            rowStack.alignment = .center
            for column in 0..<2 {
                let index = row * 2 + column
                let label = UILabel()
                label.text = dashFieldLabels[index]
                label.font = .preferredFont(forTextStyle: .footnote)
                label.textColor = .label
                label.adjustsFontForContentSizeCategory = true
                let toggle = dashFieldSwitches[index]
                toggle.accessibilityLabel = dashFieldLabels[index]
                toggle.addAction(UIAction { [weak self] _ in self?.dashboardFieldChanged(index) }, for: .valueChanged)
                let cell = UIStackView(arrangedSubviews: [label, makeSpacer(), toggle])
                cell.axis = .horizontal
                cell.spacing = 4
                cell.alignment = .center
                rowStack.addArrangedSubview(cell)
            }
            fieldsGrid.addArrangedSubview(rowStack)
        }
        dashBMSControls.addArrangedSubview(fieldsGrid)

        dashNoteLabel.font = .preferredFont(forTextStyle: .caption1)
        dashNoteLabel.textColor = .secondaryLabel
        dashNoteLabel.adjustsFontForContentSizeCategory = true
        dashNoteLabel.numberOfLines = 0
        dashBMSControls.addArrangedSubview(dashNoteLabel)
        dashboardStack.addArrangedSubview(dashBMSControls)

        let separator = makeHairline()
        dashboardStack.addArrangedSubview(separator)

        // 可选 Open-Meteo 天气（默认开启，可关闭并记住；仅发送当前 WGS84 坐标）
        let weatherLabel = UILabel()
        weatherLabel.text = "仪表天气"
        weatherLabel.font = .preferredFont(forTextStyle: .footnote)
        weatherLabel.textColor = .label
        weatherLabel.adjustsFontForContentSizeCategory = true
        weatherLabel.numberOfLines = 1
        let weatherRow = UIStackView(arrangedSubviews: [weatherLabel, makeSpacer(), dashWeatherSwitch])
        weatherRow.axis = .horizontal
        weatherRow.spacing = 8
        weatherRow.alignment = .center
        dashWeatherSwitch.accessibilityLabel = "在骑行仪表显示 Open-Meteo 天气"
        dashWeatherSwitch.addAction(UIAction { [weak self] _ in self?.dashboardWeatherChanged() }, for: .valueChanged)
        dashboardStack.addArrangedSubview(weatherRow)

        dashWeatherStatusLabel.font = .preferredFont(forTextStyle: .caption1)
        dashWeatherStatusLabel.textColor = .secondaryLabel
        dashWeatherStatusLabel.adjustsFontForContentSizeCategory = true
        dashWeatherStatusLabel.numberOfLines = 0
        dashboardStack.addArrangedSubview(dashWeatherStatusLabel)

        refreshDashboardControls()
    }

    private func selectDashboardScene(_ index: Int) {
        dashOptions.scene = NiuDashAppearance.clampedScene(index)
        saveAndApplyDashboardOptions()
    }

    private func saveAndApplyDashboardOptions() {
        NiuDashPreferences.save(dashOptions, storedBits: dashStoredBits)
        refreshDashboardControls()
        coordinator.producer.refreshDashboardNow()
    }

    private func dashboardMasterChanged() {
        if dashMasterSwitch.isOn {
            let restored = dashStoredBits == 0 ? NiuDashOptions.allVisibleMask : dashStoredBits
            dashStoredBits = restored
            dashOptions.mask = restored
            dashStoredBits = restored
        } else {
            if dashOptions.mask != 0 { dashStoredBits = dashOptions.mask }
            dashOptions.mask = 0
        }
        saveAndApplyDashboardOptions()
    }

    private func dashboardFieldChanged(_ index: Int) {
        guard dashFieldSwitches.indices.contains(index) else { return }
        let bit = 1 << index
        var bits = dashOptions.mask
        if bits == 0 {
            bits = dashStoredBits == 0 ? NiuDashOptions.allVisibleMask : dashStoredBits
        }
        if dashFieldSwitches[index].isOn {
            bits |= bit
        } else {
            bits &= ~bit
        }
        bits &= NiuDashOptions.allVisibleMask
        dashStoredBits = bits
        dashOptions.mask = bits
        saveAndApplyDashboardOptions()
    }

    private func refreshCloudFromSelector() {
        NiuDashData.requestCloudRefresh()
        coordinator.producer.refreshDashboardNow()
        refreshDashboardControls()
    }

    @objc private func dashboardSocRetapped() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.dashSocControl.selectedSegmentIndex == 1, self.dashOptions.cloudSoc else { return }
            self.refreshCloudFromSelector()
        }
    }

    @objc private func dashboardRangeRetapped() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.dashRangeControl.selectedSegmentIndex == 1, self.dashOptions.cloudRange else { return }
            self.refreshCloudFromSelector()
        }
    }

    private func dashboardWeatherChanged() {
        let enabled = dashWeatherSwitch.isOn
        coordinator.producer.setDashboardWeatherEnabled(enabled)
        statusLabel.text = coordinator.currentStatus
        refreshDashboardControls()
        refreshLiveMapSection()
        coordinator.producer.refreshDashboardNow()
    }

    private func dashboardNoteText() -> String {
        let mask = dashOptions.mask & NiuDashOptions.allVisibleMask
        if mask == 0 { return "电池信息已隐藏，重新开启可恢复之前的选择。" }
        var parts: [String] = []
        let localRangeVisible = (mask & 2) != 0 && !dashOptions.cloudRange
        let energyVisible = (mask & 4) != 0
        if localRangeVisible {
            parts.append("实时续航按 BMS 剩余电量和近 200 km 平均能耗估算。")
        } else if energyVisible {
            parts.append("平均能耗按近 200 km 计算。")
        }
        if localRangeVisible || energyVisible {
            parts.append("实时续航和平均能耗需同一块电池累计 200 km 有效骑行数据。")
        }
        if (mask & 16) != 0 {
            parts.append("内阻差取自 JK 保护板各通道电阻读数，可能包含采样线电阻，不等同于电芯实测内阻。")
        }
        return parts.joined(separator: " ")
    }

    private func refreshDashboardControls() {
        guard isViewLoaded else { return }
        let systemDark = coordinator.producer.currentSystemIsDark
        let night = NiuDashAppearance.isNight(mode: dashOptions.mode, systemDark: systemDark)
        if dashModeControl.selectedSegmentIndex != dashOptions.mode {
            dashModeControl.selectedSegmentIndex = dashOptions.mode
        }
        let display = night ? "夜间" : "日间"
        let modeText = dashOptions.mode == 0 ? "跟随系统 · 当前\(display)" : "固定\(display)模式"
        if dashModeStatusLabel.text != modeText { dashModeStatusLabel.text = modeText }

        let sceneAppearanceChanged = lastDashSceneNight != night
        lastDashSceneNight = night
        let titles = ["雪山", "日落余晖", "纯黑"]
        for (index, button) in dashSceneButtons.enumerated() {
            let thumbnail = dashSceneImages[index]
            if sceneAppearanceChanged || thumbnail.image == nil {
                thumbnail.image = NiuDashRenderer.shared.sceneThumbnail(
                    scene: index, night: night, size: CGSize(width: 540, height: 243))
            }
            let selected = dashOptions.scene == index
            thumbnail.layer.borderWidth = selected ? 2 : 1
            thumbnail.layer.borderColor = (selected ? UIColor.systemBlue : UIColor.separator).cgColor
            dashSceneCaptions[index].textColor = selected ? .systemBlue : .secondaryLabel
            button.accessibilityLabel = "背景：\(titles[index])\(selected ? "，已选择" : "")"
            button.accessibilityTraits = selected ? [.button, .selected] : [.button]
        }

        let socIndex = dashOptions.cloudSoc ? 1 : 0
        if dashSocControl.selectedSegmentIndex != socIndex { dashSocControl.selectedSegmentIndex = socIndex }
        let rangeIndex = dashOptions.cloudRange ? 1 : 0
        if dashRangeControl.selectedSegmentIndex != rangeIndex { dashRangeControl.selectedSegmentIndex = rangeIndex }

        // Hiding the entire arranged stack also collapses the grid and help text.
        // The stored BMS switches are left untouched when changing sources.
        if dashBMSControls.isHidden != dashOptions.cloudSoc {
            dashBMSControls.isHidden = dashOptions.cloudSoc
        }
        let masterOn = !dashOptions.cloudSoc && dashOptions.mask != 0
        if dashMasterSwitch.isOn != masterOn { dashMasterSwitch.setOn(masterOn, animated: false) }
        let bits = masterOn ? dashOptions.mask : dashStoredBits
        for (index, toggle) in dashFieldSwitches.enumerated() {
            let isOn = (bits & (1 << index)) != 0
            if toggle.isOn != isOn { toggle.setOn(isOn, animated: false) }
            if toggle.isEnabled != masterOn { toggle.isEnabled = masterOn }
            toggle.alpha = masterOn ? 1 : 0.45
        }

        let note = dashboardNoteText()
        if dashNoteLabel.text != note { dashNoteLabel.text = note }

        let cloudVisible = ((dashOptions.effectiveMask & 1) != 0 && dashOptions.cloudSoc) ||
            ((dashOptions.effectiveMask & 2) != 0 && dashOptions.cloudRange)
        if dashCloudRow.isHidden == cloudVisible { dashCloudRow.isHidden = !cloudVisible }
        if cloudVisible {
            let latestNote = coordinator.producer.latestDashValues?.cloudNote
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cloudStatus: String
            if !latestNote.isEmpty {
                cloudStatus = latestNote
            } else if NiuKqiCloudMemorySession.current() == nil {
                cloudStatus = NiuDashCloudLoginNote
            } else {
                cloudStatus = "正在获取云端数据…"
            }
            if dashCloudStatusLabel.text != cloudStatus { dashCloudStatusLabel.text = cloudStatus }
        }

        let weatherEnabled = coordinator.producer.isDashboardWeatherEnabled
        if dashWeatherSwitch.isOn != weatherEnabled { dashWeatherSwitch.setOn(weatherEnabled, animated: false) }
        let weatherStatus = coordinator.producer.dashboardWeatherStatusText
        if dashWeatherStatusLabel.text != weatherStatus { dashWeatherStatusLabel.text = weatherStatus }
    }

    private func configureDestinationCard() {
        mapControls.backgroundColor = .secondarySystemGroupedBackground
        mapControls.layer.cornerRadius = 14
        mapControls.clipsToBounds = true
        destinationStack.axis = .vertical
        destinationStack.spacing = 0
        destinationStack.translatesAutoresizingMaskIntoConstraints = false
        mapControls.addSubview(destinationStack)
        NSLayoutConstraint.activate([
            destinationStack.topAnchor.constraint(equalTo: mapControls.topAnchor),
            destinationStack.leadingAnchor.constraint(equalTo: mapControls.leadingAnchor),
            destinationStack.trailingAnchor.constraint(equalTo: mapControls.trailingAnchor),
            destinationStack.bottomAnchor.constraint(equalTo: mapControls.bottomAnchor)
        ])
        destinationMyLocationRow.axis = .horizontal
        destinationMyLocationRow.spacing = 10
        destinationMyLocationRow.alignment = .center
        destinationMyLocationRow.isLayoutMarginsRelativeArrangement = true
        destinationMyLocationRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
        destinationMyLocationRow.addArrangedSubview(makeIconView("location.fill", color: .systemBlue))
        let myLocationLabel = UILabel()
        myLocationLabel.text = "我的位置"
        myLocationLabel.font = .preferredFont(forTextStyle: .body)
        myLocationLabel.textColor = .label
        destinationMyLocationRow.addArrangedSubview(myLocationLabel)
        destinationMyLocationRow.addArrangedSubview(makeSpacer())

        destinationInputRow.axis = .horizontal
        destinationInputRow.spacing = 8
        destinationInputRow.alignment = .center
        destinationInputRow.isLayoutMarginsRelativeArrangement = true
        destinationInputRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 8)
        destinationInputRow.addArrangedSubview(makeIconView("mappin.circle.fill", color: .systemRed))
        searchField.placeholder = "输入目的地"
        searchField.borderStyle = .none
        searchField.backgroundColor = .clear
        searchField.font = .preferredFont(forTextStyle: .body)
        searchField.returnKeyType = .search
        searchField.clearButtonMode = .whileEditing
        searchField.delegate = self
        searchField.inputAccessoryView = makeKeyboardToolbar()
        searchField.addAction(UIAction { [weak self] _ in self?.beginSearchEditing() }, for: .editingDidBegin)
        searchField.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.pendingSearchReveal = false
            let text = (self.searchField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty, self.coordinator.producer.hasReadyNavigationRoute, self.isEditingDestination {
                self.isEditingDestination = false
                self.refreshLiveMapSection()
            }
        }, for: .editingDidEnd)
        searchField.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        destinationInputRow.addArrangedSubview(searchField)
        var searchConfig = UIButton.Configuration.plain()
        searchConfig.image = UIImage(systemName: "magnifyingglass",
                                     withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
        searchConfig.baseForegroundColor = .systemBlue
        searchConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 2)
        searchButton.configuration = searchConfig
        searchButton.accessibilityLabel = "搜索终点"
        searchButton.setContentHuggingPriority(.required, for: .horizontal)
        searchButton.addAction(UIAction { [weak self] _ in self?.searchDestination() }, for: .touchUpInside)
        destinationInputRow.addArrangedSubview(searchButton)

        destinationReadyRow.axis = .horizontal
        destinationReadyRow.spacing = 10
        destinationReadyRow.alignment = .center
        destinationReadyRow.isLayoutMarginsRelativeArrangement = true
        destinationReadyRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 8)
        destinationReadyRow.addArrangedSubview(makeIconView("mappin.circle.fill", color: .systemRed))
        destinationNameLabel.font = .preferredFont(forTextStyle: .body)
        destinationNameLabel.textColor = .label
        destinationNameLabel.lineBreakMode = .byTruncatingTail
        destinationNameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        destinationReadyRow.addArrangedSubview(destinationNameLabel)
        changeDestinationButton.configuration = .plain()
        changeDestinationButton.configuration?.title = "更换"
        changeDestinationButton.configuration?.baseForegroundColor = .systemBlue
        changeDestinationButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 0)
        changeDestinationButton.setContentHuggingPriority(.required, for: .horizontal)
        changeDestinationButton.addAction(UIAction { [weak self] _ in self?.beginChangingDestination() }, for: .touchUpInside)
        destinationReadyRow.addArrangedSubview(changeDestinationButton)

        destinationReadyRow.isHidden = true
        destinationStack.addArrangedSubview(destinationMyLocationRow)
        destinationStack.addArrangedSubview(makeHairline())
        destinationStack.addArrangedSubview(destinationInputRow)
        destinationChoices.axis = .vertical
        destinationChoices.isHidden = true
        destinationStack.addArrangedSubview(destinationChoices)
        searchField.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.clearDestinationChoices()
            self.coordinator.producer.cancelPlaceSearch()
        }, for: .editingChanged)
        destinationStack.addArrangedSubview(destinationReadyRow)
    }

    private func configureRecentsSection() {
        recentsSection.axis = .vertical
        recentsSection.spacing = 6
        let header = UIStackView()
        header.axis = .horizontal
        header.spacing = 8
        header.alignment = .center
        let title = UILabel()
        title.text = "最近目的地"
        title.font = .preferredFont(forTextStyle: .subheadline)
        title.textColor = .secondaryLabel
        viewAllRecentsButton.configuration = .plain()
        viewAllRecentsButton.configuration?.title = "查看全部"
        viewAllRecentsButton.configuration?.baseForegroundColor = .systemBlue
        viewAllRecentsButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 0)
        viewAllRecentsButton.addAction(UIAction { [weak self] _ in self?.openAllRecents() }, for: .touchUpInside)
        header.addArrangedSubview(title)
        header.addArrangedSubview(makeSpacer())
        header.addArrangedSubview(viewAllRecentsButton)
        recentsList.axis = .vertical
        recentsList.spacing = 6
        recentsSection.addArrangedSubview(header)
        recentsSection.addArrangedSubview(recentsList)
        currentRecents = NiuRecentDestinationsStore.load()
        lastRecentsRevisionSeen = coordinator.producer.recentsRevision
        rebuildRecentsRows()
    }

    private func configureRouteSummaryViews() {
        routeSummaryContainer.axis = .vertical
        routeSummaryContainer.spacing = 8
        routeWarningLabel.font = .preferredFont(forTextStyle: .footnote)
        routeWarningLabel.textColor = .systemOrange
        routeWarningLabel.numberOfLines = 0
        routeWarningLabel.isHidden = true
        routeActionsRow.axis = .horizontal
        routeActionsRow.spacing = 8
        routeActionsRow.distribution = .fillEqually
        navigationButton.configuration = .borderedProminent()
        navigationButton.configuration?.title = "开始导航"
        navigationButton.configuration?.image = UIImage(systemName: "location.north.fill")
        navigationButton.configuration?.imagePadding = 6
        navigationButton.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        navigationButton.accessibilityLabel = "开始导航"
        navigationButton.isHidden = true
        navigationButton.addAction(UIAction { [weak self] _ in self?.toggleNavigationFollowing() }, for: .touchUpInside)
        clearRouteButton.configuration = .bordered()
        clearRouteButton.configuration?.title = "清除路线"
        clearRouteButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.flushAmapKeyPersistence(applyToProducer: true)
            self.endSearchEditing()
            self.isEditingDestination = false
            self.coordinator.producer.clearDestination()
            self.statusLabel.text = self.coordinator.currentStatus
            self.refreshNavigationControls()
            self.refreshLiveMapSection()
        }, for: .touchUpInside)
        routeActionsRow.addArrangedSubview(navigationButton)
        routeActionsRow.addArrangedSubview(clearRouteButton)
        routeSummaryContainer.addArrangedSubview(routeWarningLabel)
        routeSummaryContainer.addArrangedSubview(routeActionsRow)
    }

    private func configureVoiceCard() {
        voiceCard.backgroundColor = .secondarySystemGroupedBackground
        voiceCard.layer.cornerRadius = 14
        voiceCard.clipsToBounds = true
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 10
        row.alignment = .center
        row.isLayoutMarginsRelativeArrangement = true
        row.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        voiceCard.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: voiceCard.topAnchor),
            row.leadingAnchor.constraint(equalTo: voiceCard.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: voiceCard.trailingAnchor),
            row.bottomAnchor.constraint(equalTo: voiceCard.bottomAnchor)
        ])
        row.addArrangedSubview(makeIconView("speaker.wave.2.fill", color: .secondaryLabel))
        let label = UILabel()
        label.text = "语音播报"
        label.font = .preferredFont(forTextStyle: .body)
        label.textColor = .label
        row.addArrangedSubview(label)
        row.addArrangedSubview(makeSpacer())
        voiceSwitch.isOn = coordinator.producer.isVoiceGuidanceEnabled
        voiceSwitch.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.coordinator.producer.setVoiceGuidanceEnabled(self.voiceSwitch.isOn)
        }, for: .valueChanged)
        row.addArrangedSubview(voiceSwitch)
    }

    private func configureRouteOptionsRow() {
        routeOptionsScroll.showsHorizontalScrollIndicator = false
        routeOptionsScroll.alwaysBounceHorizontal = true
        routeOptionsScroll.clipsToBounds = false
        routeOptionsScroll.isHidden = true
        routeOptionsStack.axis = .horizontal
        routeOptionsStack.spacing = 10
        routeOptionsStack.alignment = .center
        routeOptionsStack.translatesAutoresizingMaskIntoConstraints = false
        routeOptionsScroll.addSubview(routeOptionsStack)
        NSLayoutConstraint.activate([
            routeOptionsStack.topAnchor.constraint(equalTo: routeOptionsScroll.contentLayoutGuide.topAnchor),
            routeOptionsStack.bottomAnchor.constraint(equalTo: routeOptionsScroll.contentLayoutGuide.bottomAnchor),
            routeOptionsStack.leadingAnchor.constraint(equalTo: routeOptionsScroll.contentLayoutGuide.leadingAnchor),
            routeOptionsStack.trailingAnchor.constraint(equalTo: routeOptionsScroll.contentLayoutGuide.trailingAnchor),
            routeOptionsStack.heightAnchor.constraint(equalTo: routeOptionsScroll.frameLayoutGuide.heightAnchor),
            routeOptionsScroll.heightAnchor.constraint(equalToConstant: 118)
        ])
    }

    private func configureRoutingSettingsCard() {
        routingSettingsCard.backgroundColor = .secondarySystemGroupedBackground
        routingSettingsCard.layer.cornerRadius = 14
        routingSettingsCard.clipsToBounds = true
        routingSettingsStack.axis = .vertical
        routingSettingsStack.spacing = 8
        routingSettingsStack.isLayoutMarginsRelativeArrangement = true
        routingSettingsStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
        routingSettingsStack.translatesAutoresizingMaskIntoConstraints = false
        routingSettingsCard.addSubview(routingSettingsStack)
        NSLayoutConstraint.activate([
            routingSettingsStack.topAnchor.constraint(equalTo: routingSettingsCard.topAnchor),
            routingSettingsStack.leadingAnchor.constraint(equalTo: routingSettingsCard.leadingAnchor),
            routingSettingsStack.trailingAnchor.constraint(equalTo: routingSettingsCard.trailingAnchor),
            routingSettingsStack.bottomAnchor.constraint(equalTo: routingSettingsCard.bottomAnchor)
        ])
        let title = UILabel()
        title.text = "路线服务"
        title.font = .preferredFont(forTextStyle: .subheadline)
        title.textColor = .secondaryLabel
        routingSettingsStack.addArrangedSubview(title)
        providerControl.selectedSegmentIndex = NiuRouteProvider.allCases.firstIndex(of: coordinator.producer.currentRouteProvider) ?? 0
        providerControl.addAction(UIAction { [weak self] _ in self?.syncRoutingSettingsFromUI() }, for: .valueChanged)
        routingSettingsStack.addArrangedSubview(providerControl)
        let mapModeLabel = UILabel()
        mapModeLabel.text = "地图显示模式"
        mapModeLabel.font = .preferredFont(forTextStyle: .footnote)
        mapModeLabel.textColor = .secondaryLabel
        mapModeLabel.adjustsFontForContentSizeCategory = true
        routingSettingsStack.addArrangedSubview(mapModeLabel)
        mapModeControl.selectedSegmentIndex = NiuMapAppearanceMode.allCases.firstIndex(of: coordinator.producer.currentMapAppearanceMode) ?? 0
        mapModeControl.accessibilityLabel = "独立地图显示模式"
        mapModeControl.addAction(UIAction { [weak self] _ in self?.mapAppearanceChanged() }, for: .valueChanged)
        routingSettingsStack.addArrangedSubview(mapModeControl)

        let speedTitle = UILabel()
        speedTitle.text = "显示速度"
        speedTitle.font = .preferredFont(forTextStyle: .footnote)
        speedTitle.adjustsFontForContentSizeCategory = true
        mapSpeedSwitch.accessibilityLabel = speedTitle.text
        mapSpeedSwitch.isOn = coordinator.producer.showMapSpeed
        mapSpeedSwitch.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.coordinator.producer.setShowMapSpeed(self.mapSpeedSwitch.isOn)
        }, for: .valueChanged)
        let speedRow = UIStackView(arrangedSubviews: [speedTitle, mapSpeedSwitch])
        speedRow.alignment = .center
        speedRow.spacing = 8
        routingSettingsStack.addArrangedSubview(speedRow)

        // 信息框透明度：仅影响独立地图预览/导航（Apple 与高德）的信息框底色透明度，默认 34% 透明。
        mapInfoBoxTransparencyRow.axis = .horizontal
        mapInfoBoxTransparencyRow.spacing = 8
        mapInfoBoxTransparencyRow.alignment = .center
        let transparencyTitleLabel = UILabel()
        transparencyTitleLabel.text = "信息框透明度"
        transparencyTitleLabel.font = .preferredFont(forTextStyle: .footnote)
        transparencyTitleLabel.textColor = .label
        transparencyTitleLabel.adjustsFontForContentSizeCategory = true
        transparencyTitleLabel.setContentHuggingPriority(.required, for: .horizontal)
        transparencyTitleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let initialTransparency = coordinator.producer.currentMapInfoBoxTransparencyPercent
        let initialTransparencyText = "\(Int(initialTransparency.rounded()))%"
        mapInfoBoxTransparencySlider.minimumValue = 0
        mapInfoBoxTransparencySlider.maximumValue = 100
        mapInfoBoxTransparencySlider.value = Float(initialTransparency)
        mapInfoBoxTransparencySlider.isContinuous = true
        mapInfoBoxTransparencySlider.accessibilityLabel = "信息框透明度百分比"
        mapInfoBoxTransparencySlider.accessibilityValue = initialTransparencyText
        mapInfoBoxTransparencySlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        mapInfoBoxTransparencySlider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        mapInfoBoxTransparencySlider.addAction(UIAction { [weak self] _ in self?.mapInfoBoxTransparencyChanged() },
                                                for: .valueChanged)
        mapInfoBoxTransparencyValueLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        mapInfoBoxTransparencyValueLabel.textColor = .label
        mapInfoBoxTransparencyValueLabel.textAlignment = .right
        mapInfoBoxTransparencyValueLabel.text = initialTransparencyText
        mapInfoBoxTransparencyValueLabel.accessibilityLabel = "当前信息框透明度"
        mapInfoBoxTransparencyValueLabel.setContentHuggingPriority(.required, for: .horizontal)
        mapInfoBoxTransparencyValueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        mapInfoBoxTransparencyValueLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 38).isActive = true
        mapInfoBoxTransparencyRow.addArrangedSubview(transparencyTitleLabel)
        mapInfoBoxTransparencyRow.addArrangedSubview(mapInfoBoxTransparencySlider)
        mapInfoBoxTransparencyRow.addArrangedSubview(mapInfoBoxTransparencyValueLabel)
        routingSettingsStack.addArrangedSubview(mapInfoBoxTransparencyRow)

        // 可选 Open-Meteo 地图天气（独立于骑行仪表开关，默认开启，可关闭并记住；仅发送当前 WGS84 坐标）
        mapWeatherRow.axis = .horizontal
        mapWeatherRow.spacing = 8
        mapWeatherRow.alignment = .center
        let mapWeatherLabel = UILabel()
        mapWeatherLabel.text = "地图天气"
        mapWeatherLabel.font = .preferredFont(forTextStyle: .footnote)
        mapWeatherLabel.textColor = .label
        mapWeatherLabel.numberOfLines = 0
        mapWeatherLabel.lineBreakMode = .byWordWrapping
        mapWeatherLabel.adjustsFontForContentSizeCategory = true
        mapWeatherLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        mapWeatherLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        mapWeatherLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        mapWeatherSwitch.isOn = coordinator.producer.isMapWeatherEnabled
        mapWeatherSwitch.accessibilityLabel = "在独立地图显示 Open-Meteo 天气"
        mapWeatherSwitch.addAction(UIAction { [weak self] _ in self?.mapWeatherChanged() }, for: .valueChanged)
        mapWeatherSwitch.setContentHuggingPriority(.required, for: .horizontal)
        mapWeatherSwitch.setContentCompressionResistancePriority(.required, for: .horizontal)
        mapWeatherSwitch.setContentCompressionResistancePriority(.required, for: .vertical)
        mapWeatherRow.addArrangedSubview(mapWeatherLabel)
        mapWeatherRow.addArrangedSubview(mapWeatherSwitch)
        routingSettingsStack.addArrangedSubview(mapWeatherRow)
        let offsetTitle = UILabel()
        offsetTitle.text = "天气左移"
        weatherOffsetRow.spacing = 12
        weatherOffsetRow.alignment = .center
        weatherOffsetSlider.accessibilityLabel = offsetTitle.text
        weatherOffsetSlider.maximumValue = Float(NiuIndependentSourceProducer.maxWeatherLeftPx)
        weatherOffsetSlider.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let px = Int(self.weatherOffsetSlider.value.rounded())
            self.weatherOffsetValue.text = "\(px) px"
            self.coordinator.producer.setWeatherLeftPx(px)
        }, for: .valueChanged)
        weatherOffsetValue.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        weatherOffsetValue.textAlignment = .right
        weatherOffsetValue.widthAnchor.constraint(equalToConstant: 62).isActive = true
        weatherOffsetSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        weatherOffsetRow.addArrangedSubview(offsetTitle)
        weatherOffsetRow.addArrangedSubview(weatherOffsetSlider)
        weatherOffsetRow.addArrangedSubview(weatherOffsetValue)
        routingSettingsStack.addArrangedSubview(weatherOffsetRow)
        let verticalTitle = UILabel()
        verticalTitle.text = "上下偏移"
        weatherVerticalRow.spacing = 12
        weatherVerticalRow.alignment = .center
        weatherVerticalSlider.accessibilityLabel = verticalTitle.text
        weatherVerticalSlider.minimumValue = -240
        weatherVerticalSlider.maximumValue = Float(NiuIndependentSourceProducer.maxWeatherLeftPx)
        weatherVerticalSlider.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let px = Int(self.weatherVerticalSlider.value.rounded())
            self.weatherVerticalValue.text = "\(px) px"
            self.coordinator.producer.setWeatherDownPx(px)
        }, for: .valueChanged)
        weatherVerticalValue.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        weatherVerticalValue.textAlignment = .right
        weatherVerticalValue.widthAnchor.constraint(equalToConstant: 62).isActive = true
        weatherVerticalSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        weatherVerticalRow.addArrangedSubview(verticalTitle)
        weatherVerticalRow.addArrangedSubview(weatherVerticalSlider)
        weatherVerticalRow.addArrangedSubview(weatherVerticalValue)
        routingSettingsStack.addArrangedSubview(weatherVerticalRow)
        mapWeatherStatusLabel.font = .preferredFont(forTextStyle: .caption1)
        mapWeatherStatusLabel.textColor = .secondaryLabel
        mapWeatherStatusLabel.numberOfLines = 0
        mapWeatherStatusLabel.adjustsFontForContentSizeCategory = true
        mapWeatherStatusLabel.isHidden = true
        mapWeatherSwitch.accessibilityHint = coordinator.producer.mapWeatherStatusText
        routingSettingsStack.addArrangedSubview(mapWeatherStatusLabel)

        amapSettingsStack.axis = .vertical
        amapSettingsStack.spacing = 8
        amapKeyField.placeholder = "高德 Web 服务 Key（保存在本机钥匙串，清空即删除）"
        amapKeyField.borderStyle = .roundedRect
        amapKeyField.isSecureTextEntry = true
        amapKeyField.autocapitalizationType = .none
        amapKeyField.autocorrectionType = .no
        amapKeyField.spellCheckingType = .no
        amapKeyField.clearButtonMode = .whileEditing
        amapKeyField.returnKeyType = .done
        amapKeyField.textContentType = .none
        amapKeyField.text = coordinator.producer.currentAmapKey
        amapKeyField.addAction(UIAction { [weak self] _ in
            self?.scheduleAmapKeyPersistence()
        }, for: .editingChanged)
        amapKeyField.addAction(UIAction { [weak self] _ in
            self?.flushAmapKeyPersistence(applyToProducer: true)
            self?.syncRoutingSettingsFromUI()
        }, for: .editingDidEnd)
        amapKeyField.addAction(UIAction { [weak self] _ in
            self?.flushAmapKeyPersistence(applyToProducer: true)
            self?.amapKeyField.resignFirstResponder()
            self?.syncRoutingSettingsFromUI()
        }, for: .editingDidEndOnExit)
        amapSettingsStack.addArrangedSubview(amapKeyField)
        amapVehicleLabel.text = "高德出行方式"
        amapVehicleLabel.font = .preferredFont(forTextStyle: .footnote)
        amapVehicleLabel.textColor = .secondaryLabel
        amapSettingsStack.addArrangedSubview(amapVehicleLabel)
        amapVehicleControl.selectedSegmentIndex = NiuAmapVehicleMode.allCases.firstIndex(of: coordinator.producer.currentAmapVehicleMode) ?? 1
        amapVehicleControl.addAction(UIAction { [weak self] _ in self?.syncRoutingSettingsFromUI() }, for: .valueChanged)
        amapSettingsStack.addArrangedSubview(amapVehicleControl)
        motorPlateStack.axis = .vertical
        motorPlateStack.spacing = 4
        let plateLabel = UILabel()
        plateLabel.text = "号牌"
        plateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let plateRow = UIStackView(arrangedSubviews: [plateLabel, motorPlateField])
        plateRow.spacing = 12
        plateRow.alignment = .center
        motorPlateField.placeholder = "可选，本机加密保存"
        motorPlateField.accessibilityLabel = "摩托车号牌"
        motorPlateField.textAlignment = .right
        motorPlateField.clearButtonMode = .always
        motorPlateField.autocapitalizationType = .allCharacters
        motorPlateField.autocorrectionType = .no
        motorPlateField.spellCheckingType = .no
        motorPlateField.inputAccessoryView = makeKeyboardToolbar()
        motorPlateField.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        motorPlateField.text = NiuAmapKeyStore.load(slot: NiuAmapKeyStore.plateAccount)
        motorPlateField.addAction(UIAction { [weak self] _ in self?.motorPlateEdited() }, for: .editingChanged)
        motorPlateField.addAction(UIAction { [weak self] _ in self?.persistMotorPlate() }, for: .editingDidEnd)
        motorPlateStack.addArrangedSubview(plateRow)
        motorPlateStorageStatus.font = .preferredFont(forTextStyle: .caption1)
        motorPlateStorageStatus.numberOfLines = 0
        motorPlateStorageStatus.textColor = .systemOrange
        motorPlateStorageStatus.isHidden = true
        motorPlateStack.addArrangedSubview(motorPlateStorageStatus)
        let plateConsentLabel = UILabel()
        plateConsentLabel.text = "同意在摩托车算路和偏航重算时向高德发送号牌，用于限行判断。"
        plateConsentLabel.numberOfLines = 0
        plateConsentLabel.font = .preferredFont(forTextStyle: .footnote)
        plateConsentLabel.textColor = .secondaryLabel
        motorPlateConsentRow.spacing = 10
        motorPlateConsentRow.alignment = .center
        motorPlateConsentRow.addArrangedSubview(plateConsentLabel)
        motorPlateConsent.accessibilityLabel = plateConsentLabel.text
        motorPlateConsent.setContentCompressionResistancePriority(.required, for: .horizontal)
        motorPlateConsent.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.motorPlateField.resignFirstResponder()
            self.coordinator.producer.authorizeMotorPlate(self.motorPlateField.text, consent: self.motorPlateConsent.isOn)
            self.updateRoutingSettingsUI()
        }, for: .valueChanged)
        motorPlateConsentRow.addArrangedSubview(motorPlateConsent)
        motorPlateStack.addArrangedSubview(motorPlateConsentRow)
        amapSettingsStack.addArrangedSubview(motorPlateStack)
        amapConsentRow.axis = .horizontal
        amapConsentRow.spacing = 8
        amapConsentRow.alignment = .center
        let consentLabel = UILabel()
        consentLabel.text = "同意将搜索词、当前位置（含底图中心）和目的地发送至高德，用于搜索、路线规划、偏航重算与底图加载"
        consentLabel.font = .preferredFont(forTextStyle: .footnote)
        consentLabel.textColor = .label
        consentLabel.numberOfLines = 0
        consentLabel.lineBreakMode = .byWordWrapping
        consentLabel.adjustsFontForContentSizeCategory = true
        consentLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        consentLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        consentLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        amapConsentSwitch.isOn = coordinator.producer.isAmapConsentEnabled
        amapConsentSwitch.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.applyAmapConsent(self.amapConsentSwitch.isOn)
        }, for: .valueChanged)
        amapConsentSwitch.setContentHuggingPriority(.required, for: .horizontal)
        amapConsentSwitch.setContentCompressionResistancePriority(.required, for: .horizontal)
        amapConsentSwitch.setContentCompressionResistancePriority(.required, for: .vertical)
        amapConsentRow.addArrangedSubview(consentLabel)
        amapConsentRow.addArrangedSubview(amapConsentSwitch)
        amapSettingsStack.addArrangedSubview(amapConsentRow)
        amapHowToButton.configuration = .plain()
        amapHowToButton.configuration?.title = "如何获取高德 Web 服务 Key"
        amapHowToButton.configuration?.baseForegroundColor = .systemBlue
        amapHowToButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)
        amapHowToButton.contentHorizontalAlignment = .leading
        amapHowToButton.addAction(UIAction { [weak self] _ in self?.showAmapHelp() }, for: .touchUpInside)
        amapSettingsStack.addArrangedSubview(amapHowToButton)
        let note = UILabel()
        note.text = "高德模式使用高德 Web 服务提供静态底图、搜索与路线；Apple 模式使用 MapKit 底图与路线。Key 仅保存在本机钥匙串（仅本设备、不同步、不写日志），清空输入框即可删除；底图不可用时显示路线示意。号牌在本机加密保存，可点输入框的清除按钮删除。开启高德在线服务授权后可单独授权发送号牌，请自行核对限行规定。"
        note.font = .preferredFont(forTextStyle: .caption1)
        note.textColor = .secondaryLabel
        note.numberOfLines = 0
        amapSettingsStack.addArrangedSubview(note)
        amapSettingsStack.isHidden = coordinator.producer.currentRouteProvider != .amap
        routingSettingsStack.addArrangedSubview(amapSettingsStack)
    }

    private func scheduleAmapKeyPersistence() {
        keyPersistenceWorkItem?.cancel()
        let text = amapKeyField.text ?? ""
        pendingKeyPersistenceText = text
        // Clearing the field should apply promptly without waiting for end editing.
        if NiuAmapKeyStore.normalized(text).isEmpty {
            coordinator.producer.setAmapKey("")
        }
        let work = DispatchWorkItem { [weak self] in
            self?.persistAmapKeyValue(applyToProducer: false, showFailure: true)
        }
        keyPersistenceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func flushAmapKeyPersistence(applyToProducer: Bool) {
        keyPersistenceWorkItem?.cancel()
        keyPersistenceWorkItem = nil
        guard pendingKeyPersistenceText != nil else { return }
        persistAmapKeyValue(applyToProducer: applyToProducer, showFailure: true)
    }

    private func persistAmapKeyValue(applyToProducer: Bool, showFailure: Bool) {
        let raw = NiuAmapKeyStore.normalized(amapKeyField.text ?? pendingKeyPersistenceText ?? "")
        pendingKeyPersistenceText = nil
        if applyToProducer {
            coordinator.producer.setAmapKey(raw)
        }
        let saved = NiuAmapKeyStore.save(raw)
        if !saved, showFailure {
            statusLabel.text = "无法保存高德 Web 服务 Key 到本机钥匙串，请稍后重试。"
        }
    }

    private func mapWeatherChanged() {
        let enabled = mapWeatherSwitch.isOn
        coordinator.producer.setMapWeatherEnabled(enabled)
        statusLabel.text = coordinator.currentStatus
        updateRoutingSettingsUI()
        refreshLiveMapSection()
    }

    private func mapAppearanceChanged() {
        let modes = NiuMapAppearanceMode.allCases
        guard modes.indices.contains(mapModeControl.selectedSegmentIndex) else { return }
        coordinator.producer.setMapAppearanceMode(modes[mapModeControl.selectedSegmentIndex])
        updateRoutingSettingsUI()
        refreshLiveMapSection()
    }

    private func mapInfoBoxTransparencyChanged() {
        let percent = Double(Int(mapInfoBoxTransparencySlider.value.rounded()))
        if abs(mapInfoBoxTransparencySlider.value - Float(percent)) > 0.001 {
            mapInfoBoxTransparencySlider.setValue(Float(percent), animated: false)
        }
        let text = "\(Int(percent))%"
        if mapInfoBoxTransparencyValueLabel.text != text {
            mapInfoBoxTransparencyValueLabel.text = text
        }
        mapInfoBoxTransparencySlider.accessibilityValue = text
        coordinator.producer.setMapInfoBoxTransparencyPercent(percent)
        lastMapInfoBoxTransparency = coordinator.producer.currentMapInfoBoxTransparencyPercent
    }

    private func configureReplanCard() {
        replanCard.backgroundColor = .secondarySystemGroupedBackground
        replanCard.layer.cornerRadius = 14
        replanCard.clipsToBounds = true
        let content = UIStackView()
        content.axis = .vertical
        content.spacing = 6
        content.isLayoutMarginsRelativeArrangement = true
        content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        replanCard.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: replanCard.topAnchor),
            content.leadingAnchor.constraint(equalTo: replanCard.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: replanCard.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: replanCard.bottomAnchor)
        ])
        let title = UILabel()
        title.text = "偏航自动重算"
        title.font = .preferredFont(forTextStyle: .subheadline)
        title.textColor = .label
        content.addArrangedSubview(title)
        let note = UILabel()
        note.text = "导航中连续 5 秒偏离所选路线且定位精度 ≤25m 后自动重算；30 秒冷却，失败保留原路线。"
        note.font = .preferredFont(forTextStyle: .caption1)
        note.textColor = .secondaryLabel
        note.numberOfLines = 0
        content.addArrangedSubview(note)
        replanControl.selectedSegmentIndex = NiuOffRouteReplanThreshold.allCases.firstIndex(of: coordinator.producer.currentOffRouteReplanThreshold) ?? 2
        replanControl.addAction(UIAction { [weak self] _ in self?.syncReplanFromUI() }, for: .valueChanged)
        content.addArrangedSubview(replanControl)
    }

    private func motorPlateEdited() {
        motorPlateConsent.isOn = false
        coordinator.producer.authorizeMotorPlate(nil, consent: false)
        motorPlateConsentRow.isHidden = (motorPlateField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if motorPlateField.markedTextRange == nil { persistMotorPlate() }
    }

    private func persistMotorPlate() {
        let value = (motorPlateField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = value.count <= 32 && NiuAmapKeyStore.save(value, slot: NiuAmapKeyStore.plateAccount)
        motorPlateStorageStatus.text = value.count > 32 ? "号牌过长，请检查。" : "无法更新钥匙串中的号牌，请重试。"
        motorPlateStorageStatus.isHidden = ok
    }

    private func applyAmapConsent(_ enabled: Bool) {
        coordinator.producer.setMapConsent(enabled)
        updateRoutingSettingsUI()
        statusLabel.text = coordinator.currentStatus
        refreshNavigationControls()
        refreshLiveMapSection()
    }

    private func promptForAmapIfNeeded() {
        guard isDetailVisibleForPreview, !isBeingDismissed, presentedViewController == nil,
              navigationController?.topViewController === self,
              NiuRouteProviderSettings.shouldPromptForAmap(mode: selectedMode) else { return }
        let alert = UIAlertController(title: "允许向高德地图发送位置和搜索信息吗？",
            message: "使用高德地图时，CarWithin 会将搜索词、当前位置（含底图中心）和目的地发送给高德，用于搜索、路线规划、偏航重算和加载底图。你可以随时在高德地图设置中关闭。",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "暂不", style: .cancel) { [weak self] _ in
            self?.applyAmapConsent(false)
        })
        alert.addAction(UIAlertAction(title: "同意", style: .default) { [weak self] _ in
            self?.applyAmapConsent(true)
        })
        present(alert, animated: true)
    }

    private func syncRoutingSettingsFromUI() {
        keyPersistenceWorkItem?.cancel()
        keyPersistenceWorkItem = nil
        pendingKeyPersistenceText = nil
        let rawKey = NiuAmapKeyStore.normalized(amapKeyField.text ?? "")
        coordinator.producer.setAmapKey(rawKey)
        if !NiuAmapKeyStore.save(rawKey) {
            statusLabel.text = "无法保存高德 Web 服务 Key 到本机钥匙串，请稍后重试。"
        }
        let providers = NiuRouteProvider.allCases
        let provider = providers.indices.contains(providerControl.selectedSegmentIndex)
            ? providers[providerControl.selectedSegmentIndex] : .apple
        let vehicles = NiuAmapVehicleMode.allCases
        let vehicle = vehicles.indices.contains(amapVehicleControl.selectedSegmentIndex)
            ? vehicles[amapVehicleControl.selectedSegmentIndex] : .electrobike
        coordinator.producer.configureRouteProvider(provider, vehicle: vehicle,
                                                    amapKey: rawKey,
                                                    consent: amapConsentSwitch.isOn)
        updateRoutingSettingsUI()
        statusLabel.text = coordinator.currentStatus
        refreshNavigationControls()
        refreshLiveMapSection()
    }

    private func updateRoutingSettingsUI() {
        let producer = coordinator.producer
        let provider = producer.currentRouteProvider
        if let index = NiuRouteProvider.allCases.firstIndex(of: provider),
           providerControl.selectedSegmentIndex != index {
            providerControl.selectedSegmentIndex = index
        }
        if let index = NiuAmapVehicleMode.allCases.firstIndex(of: producer.currentAmapVehicleMode),
           amapVehicleControl.selectedSegmentIndex != index {
            amapVehicleControl.selectedSegmentIndex = index
        }
        if amapConsentSwitch.isOn != producer.isAmapConsentEnabled {
            amapConsentSwitch.setOn(producer.isAmapConsentEnabled, animated: false)
        }
        if let mapIndex = NiuMapAppearanceMode.allCases.firstIndex(of: producer.currentMapAppearanceMode),
           mapModeControl.selectedSegmentIndex != mapIndex {
            mapModeControl.selectedSegmentIndex = mapIndex
        }
        if mapWeatherSwitch.isOn != producer.isMapWeatherEnabled {
            mapWeatherSwitch.setOn(producer.isMapWeatherEnabled, animated: false)
        }
        weatherOffsetRow.isHidden = !producer.isMapWeatherEnabled
        if !weatherOffsetSlider.isTracking {
            weatherOffsetSlider.value = Float(producer.weatherLeftPx)
            weatherOffsetValue.text = "\(producer.weatherLeftPx) px"
        }
        weatherVerticalRow.isHidden = !producer.isMapWeatherEnabled
        if !weatherVerticalSlider.isTracking {
            weatherVerticalSlider.value = Float(producer.weatherDownPx)
            weatherVerticalValue.text = "\(producer.weatherDownPx) px"
        }
        mapSpeedSwitch.isOn = producer.showMapSpeed
        let transparencyPercent = producer.currentMapInfoBoxTransparencyPercent
        if abs(mapInfoBoxTransparencySlider.value - Float(transparencyPercent)) > 0.01 {
            mapInfoBoxTransparencySlider.setValue(Float(transparencyPercent), animated: false)
        }
        let transparencyText = "\(Int(transparencyPercent.rounded()))%"
        if mapInfoBoxTransparencyValueLabel.text != transparencyText {
            mapInfoBoxTransparencyValueLabel.text = transparencyText
        }
        mapInfoBoxTransparencySlider.accessibilityValue = transparencyText
        if let index = NiuOffRouteReplanThreshold.allCases.firstIndex(of: producer.currentOffRouteReplanThreshold),
           replanControl.selectedSegmentIndex != index {
            replanControl.selectedSegmentIndex = index
        }
        let routeControlsHidden = provider != .amap
        motorPlateStack.isHidden = routeControlsHidden || producer.currentAmapVehicleMode != .motor
        let plate = (motorPlateField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        motorPlateConsentRow.isHidden = plate.isEmpty || plate.count > 32
        motorPlateConsent.isEnabled = producer.isAmapConsentEnabled
        motorPlateConsent.isOn = producer.hasAuthorizedMotorPlate
        if amapVehicleLabel.isHidden != routeControlsHidden {
            amapVehicleLabel.isHidden = routeControlsHidden
        }
        if amapVehicleControl.isHidden != routeControlsHidden {
            amapVehicleControl.isHidden = routeControlsHidden
        }
        if amapConsentRow.isHidden != routeControlsHidden {
            amapConsentRow.isHidden = routeControlsHidden
        }
        // Map weather is independent of the selected route provider.
        if mapWeatherRow.isHidden { mapWeatherRow.isHidden = false }
        let weatherStatus = producer.mapWeatherStatusText
        mapWeatherStatusLabel.isHidden = !weatherStatus.contains("失败")
        mapWeatherSwitch.accessibilityHint = weatherStatus
        if mapWeatherStatusLabel.text != weatherStatus { mapWeatherStatusLabel.text = weatherStatus }
        if amapSettingsStack.isHidden != routeControlsHidden {
            amapSettingsStack.isHidden = routeControlsHidden
        }
        lastRoutingProvider = producer.currentRouteProvider
        lastAmapVehicle = producer.currentAmapVehicleMode
        lastAmapConsent = producer.isAmapConsentEnabled
        lastMapWeather = producer.isMapWeatherEnabled
        lastMapAppearanceMode = producer.currentMapAppearanceMode
        lastMapInfoBoxTransparency = producer.currentMapInfoBoxTransparencyPercent
        lastReplanThreshold = producer.currentOffRouteReplanThreshold
    }

    private func syncReplanFromUI() {
        let thresholds = NiuOffRouteReplanThreshold.allCases
        guard thresholds.indices.contains(replanControl.selectedSegmentIndex) else { return }
        coordinator.producer.setOffRouteReplanThreshold(thresholds[replanControl.selectedSegmentIndex])
        statusLabel.text = coordinator.currentStatus
        refreshLiveMapSection()
    }

    private func showAmapHelp() {
        let bundleID = Bundle.main.bundleIdentifier ?? "未知"
        let message = """
        1. 打开高德开放平台控制台：https://console.amap.com/dev/key/app
        2. 创建应用并添加 Key，服务平台选择「Web 服务」（不要选 Web 端 JS 或 SDK）。
        3. 当前 Web 服务 Key 不要求绑定 Bundle ID；当前 Bundle ID：\(bundleID)（仅供 SDK 类型信息参考，可复制）。
        4. 将 Key 粘贴到本页输入框。Key 自动保存在本机钥匙串（仅本设备、不同步、不写日志），清空输入框即可删除。
        5. 搜索会发送关键词与当前位置，路线规划与偏航重算会发送起点和终点，底图加载会发送底图中心；高德路线需先勾选同意。
        6. 高德模式由高德 Web 服务提供静态底图、搜索与路线；Apple 模式保留 MapKit 底图与路线。摩托车可选填号牌，单独授权后仅用于高德算路和偏航重算。
        """
        let alert = UIAlertController(title: "如何获取高德 Web 服务 Key", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "复制 Bundle ID", style: .default) { _ in
            UIPasteboard.general.string = bundleID
        })
        alert.addAction(UIAlertAction(title: "知道了", style: .cancel))
        present(alert, animated: true)
    }

    private func rebuildRouteOptionCards(_ cards: [NiuRouteOptionCard]) {
        routeOptionsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for card in cards {
            routeOptionsStack.addArrangedSubview(makeRouteOptionCard(card))
        }
    }

    private func makeRouteOptionCard(_ card: NiuRouteOptionCard) -> UIControl {
        let control = UIControl()
        control.translatesAutoresizingMaskIntoConstraints = false
        control.layer.cornerRadius = 14
        control.layer.borderWidth = card.isSelected ? 2 : 1
        control.layer.borderColor = (card.isSelected ? UIColor.systemBlue : UIColor.separator).cgColor
        control.backgroundColor = card.isSelected
            ? UIColor.systemBlue.withAlphaComponent(0.12)
            : UIColor.secondarySystemGroupedBackground
        control.widthAnchor.constraint(equalToConstant: 190).isActive = true
        control.heightAnchor.constraint(equalToConstant: 112).isActive = true
        control.addAction(UIAction { [weak self] _ in self?.selectRouteOptionFromCard(card.index) }, for: .touchUpInside)
        let titleLabel = UILabel()
        titleLabel.text = card.title
        titleLabel.font = .preferredFont(forTextStyle: .subheadline)
        titleLabel.textColor = .label
        let badgeLabel = UILabel()
        badgeLabel.text = card.badgeText
        badgeLabel.font = .preferredFont(forTextStyle: .caption1)
        badgeLabel.textColor = .systemBlue
        badgeLabel.isHidden = card.badgeText == nil
        let header = UIStackView(arrangedSubviews: [titleLabel, makeSpacer(), badgeLabel])
        header.axis = .horizontal
        header.spacing = 6
        header.alignment = .center
        let timeLabel = UILabel()
        timeLabel.text = card.durationText
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 20, weight: .bold)
        timeLabel.textColor = .label
        let detailLabel = UILabel()
        detailLabel.text = "\(card.distanceText) · \(card.arrivalText)"
        detailLabel.font = .preferredFont(forTextStyle: .caption1)
        detailLabel.textColor = .secondaryLabel
        detailLabel.lineBreakMode = .byTruncatingTail
        let viaLabel = UILabel()
        viaLabel.text = card.viaText
        viaLabel.font = .preferredFont(forTextStyle: .caption1)
        viaLabel.textColor = .label
        viaLabel.lineBreakMode = .byTruncatingTail
        let stack = UIStackView(arrangedSubviews: [header, timeLabel, detailLabel, viaLabel])
        stack.axis = .vertical
        stack.spacing = 2
        stack.alignment = .fill
        if let notes = card.notes, !notes.isEmpty {
            let notesLabel = UILabel()
            notesLabel.text = notes
            notesLabel.font = .preferredFont(forTextStyle: .caption2)
            notesLabel.textColor = .systemOrange
            notesLabel.lineBreakMode = .byTruncatingTail
            stack.addArrangedSubview(notesLabel)
        }
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        control.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: control.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: control.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: control.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: control.trailingAnchor, constant: -10)
        ])
        return control
    }

    private func selectRouteOptionFromCard(_ index: Int) {
        guard selectedMode == .liveMap, coordinator.isRunningIndependent, coordinator.activeMode == .liveMap,
              !coordinator.producer.isNavigationFollowing else { return }
        flushAmapKeyPersistence(applyToProducer: true)
        endSearchEditing()
        coordinator.producer.selectRouteOption(index)
        statusLabel.text = coordinator.currentStatus
        refreshNavigationControls()
        refreshLiveMapSection()
    }

    private func configureRouteInfoButton() {
        routeInfoButton.configuration = .plain()
        routeInfoButton.configuration?.title = "骑行路线说明"
        routeInfoButton.configuration?.image = UIImage(systemName: "info.circle")
        routeInfoButton.configuration?.imagePadding = 4
        routeInfoButton.configuration?.baseForegroundColor = .secondaryLabel
        routeInfoButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 4)
        routeInfoButton.contentHorizontalAlignment = .leading
        routeInfoButton.addAction(UIAction { [weak self] _ in self?.showRouteInfo() }, for: .touchUpInside)
    }

    private func rebuildRecentsRows() {
        recentsList.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for recent in currentRecents.prefix(3) {
            recentsList.addArrangedSubview(makeRecentRow(for: recent))
        }
        viewAllRecentsButton.isHidden = currentRecents.isEmpty
    }

    private func makeRecentRow(for recent: NiuRecentDestination) -> UIControl {
        let control = UIControl()
        control.backgroundColor = .secondarySystemGroupedBackground
        control.layer.cornerRadius = 12
        control.clipsToBounds = true
        control.addAction(UIAction { [weak self] _ in self?.selectRecentDestination(recent) }, for: .touchUpInside)
        let clock = makeIconView("clock.arrow.circlepath", color: .secondaryLabel, pointSize: 14)
        let nameLabel = UILabel()
        nameLabel.text = recent.name
        nameLabel.font = .preferredFont(forTextStyle: .subheadline)
        nameLabel.textColor = .label
        nameLabel.lineBreakMode = .byTruncatingTail
        var labels: [UIView] = [nameLabel]
        if let area = recent.area, !area.isEmpty {
            let areaLabel = UILabel()
            areaLabel.text = area
            areaLabel.font = .preferredFont(forTextStyle: .caption1)
            areaLabel.textColor = .secondaryLabel
            areaLabel.lineBreakMode = .byTruncatingTail
            labels.append(areaLabel)
        }
        let textStack = UIStackView(arrangedSubviews: labels)
        textStack.axis = .vertical
        textStack.spacing = 1
        textStack.alignment = .leading
        let trailing = makeIconView("location", color: .tertiaryLabel, pointSize: 13)
        let row = UIStackView(arrangedSubviews: [clock, textStack, makeSpacer(), trailing])
        row.axis = .horizontal
        row.spacing = 10
        row.alignment = .center
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        control.addSubview(row)
        NSLayoutConstraint.activate([
            row.centerYAnchor.constraint(equalTo: control.centerYAnchor),
            row.leadingAnchor.constraint(equalTo: control.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: control.trailingAnchor, constant: -12),
            control.heightAnchor.constraint(equalToConstant: 52)
        ])
        return control
    }

    private func selectRecentDestination(_ recent: NiuRecentDestination) {
        flushAmapKeyPersistence(applyToProducer: true)
        endSearchEditing()
        isEditingDestination = false
        coordinator.producer.planRecentDestination(recent)
        statusLabel.text = coordinator.currentStatus
        refreshNavigationControls()
        refreshLiveMapSection()
    }

    private func beginChangingDestination() {
        flushAmapKeyPersistence(applyToProducer: true)
        endSearchEditing()
        isEditingDestination = true
        searchField.text = ""
        refreshLiveMapSection()
        searchField.becomeFirstResponder()
        beginSearchEditing()
    }

    private func openAllRecents() {
        endSearchEditing()
        let recentsController = NiuRecentDestinationsViewController(recents: currentRecents)
        recentsController.onSelect = { [weak self] recent in
            self?.selectRecentDestination(recent)
        }
        recentsController.onChange = { [weak self] updated in
            guard let self else { return }
            self.currentRecents = updated
            self.rebuildRecentsRows()
            self.refreshLiveMapSection()
        }
        let navigation = UINavigationController(rootViewController: recentsController)
        present(navigation, animated: true)
    }

    private func showRouteInfo() {
        let fallbackNote: String
        if coordinator.producer.currentRouteProvider == .amap {
            fallbackNote = "高德 Key 保存在本机钥匙串（仅本设备、不同步、不写日志），清空即删除；底图不可用或离线时显示路线示意并保留导航与语音。"
        } else {
            fallbackNote = "Apple 底图不可用、离线或后台无法加载时显示实时路线示意并保留导航与语音。"
        }
        let message = "路线服务可选 Apple 地图（MapKit 底图/搜索/MKDirections 路线）或高德 Web 服务（高德静态底图、搜索与路线）。独立地图与骑行仪表各有一个独立的 Open-Meteo 天气开关（默认开启，可分别关闭并保存），开启时仅发送当前位置获取天气，不发送路线或目的地。规划可返回多条备选路线，选中路线与已返回备选可随时切换；Apple 路线按约 25 km/h 距离估算，开始骑行后按本次实际移动均速更新（高德有效时长保持原值，缺失时同样估算并标注“约”）；基于真实定位与所选路线折线计算进度、下一动作距离和预计时间。支持可选语音播报与偏航自动重算（关闭/30m/50m/100m；连续 5 秒、精度≤25m、30 秒冷却；失败保留原路线并显示重试状态），不提供车道级指引。\(fallbackNote)最近目的地仅保存在本机，可在「查看全部」中删除或清空。"
        let alert = UIAlertController(title: "骑行路线说明", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "知道了", style: .default))
        present(alert, animated: true)
    }

    private func refreshLiveMapSection() {
        let producer = coordinator.producer
        let isLiveMap = selectedMode == .liveMap
        let running = isLiveMap && coordinator.isRunningIndependent && coordinator.activeMode == .liveMap
        let routeReady = running && producer.hasReadyNavigationRoute
        let summary = running ? producer.routeDisplaySummary() : nil
        let isDashboard = selectedMode == .rideDashboard
        let topControl = isLiveMap || isDashboard
        let projectionActive = topControl && coordinator.isRunningIndependent && coordinator.activeMode == selectedMode
        let casting = projectionActive && coordinator.isCastingIndependent
        sourceHeadingLabel.isHidden = topControl
        detailLabel.isHidden = topControl
        warningLabel.isHidden = topControl
        liveMapStatusContainer.isHidden = !topControl
        dashboardControls.isHidden = !isDashboard
        if isDashboard { refreshDashboardControls() }
        mapZoomRow.isHidden = !isLiveMap
        let step = producer.mapZoomStep
        zoomButtons[0].isEnabled = step > -2
        zoomButtons[1].setTitle(["0.25×", "0.5×", "自动", "2×", "4×"][step + 2], for: .normal)
        zoomButtons[2].isEnabled = step < 2
        mapControls.isHidden = !running
        routeSummaryContainer.isHidden = !(running && routeReady && summary != nil)
        routingSettingsCard.isHidden = !isLiveMap
        replanCard.isHidden = !isLiveMap
        voiceCard.isHidden = !isLiveMap
        routeInfoButton.isHidden = !isLiveMap
        startButton.isHidden = topControl || !selectedMode.isIndependent
        statusLabel.isHidden = isLiveMap && !running

        liveMapStartButton.isEnabled = selectedMode.isIndependent
        stopProjectionButton.isEnabled = true
        if projectionActive {
            let status = casting
                ? "投屏中 · \(producer.targetResolutionText)"
                : "本机预览中（未投屏） · \(producer.targetResolutionText)"
            if liveMapStatusLabel.text != status { liveMapStatusLabel.text = status }
            liveMapRunningRow.isHidden = false
            liveMapStartButton.isHidden = casting
            if !casting { liveMapStartButton.configuration?.title = "开始投屏" }
            stopProjectionButton.isHidden = !casting
        } else {
            liveMapRunningRow.isHidden = true
            liveMapStartButton.isHidden = false
            liveMapStartButton.configuration?.title = "开始独立投屏"
            stopProjectionButton.isHidden = false
        }
        let mapWeatherStatus = producer.mapWeatherStatusText
        mapWeatherStatusLabel.isHidden = !mapWeatherStatus.contains("失败")
        mapWeatherSwitch.accessibilityHint = mapWeatherStatus
        if mapWeatherStatusLabel.text != mapWeatherStatus { mapWeatherStatusLabel.text = mapWeatherStatus }

        if lastRouteReady != routeReady || lastDestinationEditing != isEditingDestination {
            lastRouteReady = routeReady
            lastDestinationEditing = isEditingDestination
            let showReady = routeReady && !isEditingDestination
            destinationReadyRow.isHidden = !showReady
            destinationInputRow.isHidden = showReady
        }
        if let summary {
            let name = summary.destinationName ?? "已选目的地"
            if lastDestNameText != name {
                lastDestNameText = name
                destinationNameLabel.text = name
            }
            if lastRouteWarningText != summary.warning {
                lastRouteWarningText = summary.warning
                routeWarningLabel.text = summary.warning
                routeWarningLabel.isHidden = summary.warning == nil
            }
        }
        if voiceSwitch.isOn != producer.isVoiceGuidanceEnabled {
            voiceSwitch.setOn(producer.isVoiceGuidanceEnabled, animated: false)
        }
        if producer.recentsRevision != lastRecentsRevisionSeen {
            lastRecentsRevisionSeen = producer.recentsRevision
            currentRecents = NiuRecentDestinationsStore.load()
            rebuildRecentsRows()
        }
        if let generation = choiceGeneration, generation != producer.destinationRequestGeneration || !running {
            clearDestinationChoices()
        }
        let showRecents = destinationChoices.isHidden && running && !routeReady && !producer.hasPendingOrActiveDestination && !currentRecents.isEmpty
        recentsSection.isHidden = !showRecents
        let following = running && producer.isNavigationFollowing
        let cards = (running && !following && routeReady) ? producer.routeOptionCards() : []
        let cardsSignature = cards.map {
            "\($0.index)|\($0.durationText)|\($0.distanceText)|\($0.arrivalText)|\($0.viaText)|\($0.badgeText ?? "")|\($0.notes ?? "")|\($0.isSelected)"
        }.joined(separator: "||")
        if cardsSignature != lastRouteOptionsSignature {
            lastRouteOptionsSignature = cardsSignature
            rebuildRouteOptionCards(cards)
        }
        routeOptionsScroll.isHidden = cards.isEmpty
        if lastRoutingProvider != producer.currentRouteProvider ||
            lastAmapVehicle != producer.currentAmapVehicleMode ||
            lastAmapConsent != producer.isAmapConsentEnabled ||
            lastMapWeather != producer.isMapWeatherEnabled ||
            lastMapAppearanceMode != producer.currentMapAppearanceMode ||
            lastMapInfoBoxTransparency != producer.currentMapInfoBoxTransparencyPercent ||
            lastReplanThreshold != producer.currentOffRouteReplanThreshold {
            updateRoutingSettingsUI()
        }
        if lastLiveMapRunning != running {
            lastLiveMapRunning = running
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if let previousTraitCollection,
           traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            lastRouteOptionsSignature = nil
            refreshLiveMapSection()
            if selectedMode == .rideDashboard {
                refreshDashboardControls()
                coordinator.producer.refreshDashboardNow()
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard searchField.isFirstResponder, !mapControls.isHidden else {
            lastSearchViewportSize = .zero
            lastSearchFieldFrame = .zero
            return
        }
        let viewport = scroll.bounds.size
        let fieldFrame = searchField.convert(searchField.bounds, to: scroll)
        guard pendingSearchReveal || viewport != lastSearchViewportSize || fieldFrame != lastSearchFieldFrame else { return }
        pendingSearchReveal = false
        lastSearchViewportSize = viewport
        lastSearchFieldFrame = fieldFrame
        guard !scroll.isDragging, !scroll.isTracking, !scroll.isDecelerating else { return }
        let buttonFrame = searchButton.isHidden ? nil : searchButton.convert(searchButton.bounds, to: scroll)
        revealActiveSearchField(fieldFrame: fieldFrame, buttonFrame: buttonFrame)
    }

    private var previewTimer: Timer?

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        previewTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            let image = self.coordinator.latestPreviewImage
            if self.previewView.image !== image { self.previewView.updateImage(image) }
            self.mapWaitingLabel?.isHidden = image != nil || self.selectedMode != .liveMap
            let active = self.coordinator.activeMode == self.selectedMode
            let casting = active && self.coordinator.isCastingIndependent
            if active && self.coordinator.isRunningIndependent {
                let status = self.coordinator.currentStatus
                if self.statusLabel.text != status { self.statusLabel.text = status }
            }
            let title = casting ? "停止独立投屏"
                : ((self.coordinator.isPreviewOnly && active) ? "开始投屏" : "开始独立投屏")
            if self.startButton.configuration?.title != title {
                self.startButton.configuration?.title = title
            }
            let enabled = !(self.coordinator.isCastingIndependent)
            if self.modeControl.isEnabled != enabled { self.modeControl.isEnabled = enabled }
            self.refreshNavigationControls()
            self.refreshLiveMapSection()
        }
        RunLoop.main.add(timer, forMode: .common)
        previewTimer = timer
        NotificationCenter.default.removeObserver(self, name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(projectionAppBackgrounded),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        refreshUI()
        updatePreviewLifecycle()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updatePreviewLifecycle()
        promptForAmapIfNeeded()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        flushAmapKeyPersistence(applyToProducer: true)
        previewTimer?.invalidate()
        previewTimer = nil
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        let dismissed = navigationController?.isBeingDismissed == true || isMovingFromParent ||
            navigationController?.viewIfLoaded?.window == nil
        if dismissed {
            coordinator.producer.authorizeMotorPlate(nil, consent: false)
            persistAmapKeyValue(applyToProducer: true, showFailure: false)
            coordinator.stopPreviewIfActive()
        }
    }

    @objc private func projectionAppBackgrounded(_ notification: Notification) {
        flushAmapKeyPersistence(applyToProducer: false)
    }

    deinit {
        previewTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    private var isDetailVisibleForPreview: Bool {
        isViewLoaded && viewIfLoaded?.window != nil &&
            UIApplication.shared.applicationState == .active
    }

    func resumePreviewOnForeground() {
        updatePreviewLifecycle()
        promptForAmapIfNeeded()
    }

    private func updatePreviewLifecycle() {
        guard isDetailVisibleForPreview else { return }
        guard selectedMode == .liveMap || selectedMode == .rideDashboard else {
            if coordinator.isPreviewOnly { coordinator.stopPreviewIfActive() }
            return
        }
        guard !coordinator.isCastingIndependent else { return }
        if coordinator.isPreviewOnly, coordinator.activeMode == selectedMode {
            if coordinator.producer.isPreviewSuspended {
                _ = coordinator.resumePreviewForForeground()
            }
            return
        }
        if coordinator.startPreview(mode: selectedMode, targetSize: resolvedTargetSize(for: selectedMode)) {
            refreshUI()
        }
    }

    private func modeChanged() {
        let modes = NiuProjectionSourceMode.allCases
        guard modes.indices.contains(modeControl.selectedSegmentIndex) else { return }
        flushAmapKeyPersistence(applyToProducer: true)
        if coordinator.isPreviewOnly { coordinator.stopPreviewIfActive() }
        endSearchEditing()
        isEditingDestination = false
        selectedMode = modes[modeControl.selectedSegmentIndex]
        NiuIndependentSettings.setSourceMode(selectedMode)
        let target = resolvedTargetSize(for: selectedMode)
        if target != initialTargetSize {
            _ = previewView.setAspectRatio(width: target.width, height: target.height)
        }
        onModeChange?(selectedMode)
        refreshUI()
        updatePreviewLifecycle()
        promptForAmapIfNeeded()
    }

    private func resolvedTargetSize(for mode: NiuProjectionSourceMode) -> CGSize {
        onRequestTargetSize?(mode) ?? initialTargetSize
    }

    private func refreshUI() {
        detailLabel.text = selectedMode.detail
        let isIndependent = selectedMode.isIndependent
        let active = coordinator.isRunningIndependent && coordinator.activeMode == selectedMode
        let casting = active && coordinator.isCastingIndependent
        let previewing = active && coordinator.isPreviewOnly
        startButton.isEnabled = isIndependent
        startButton.configuration?.title = casting ? "停止独立投屏"
            : (previewing ? "开始投屏" : "开始独立投屏")
        modeControl.isEnabled = !coordinator.isCastingIndependent
        broadcastContainer.isHidden = selectedMode != .phoneScreen
        broadcastPicker.isHidden = usableBroadcastExtensionID == nil
        if selectedMode == .rideDashboard { refreshDashboardControls() }
        refreshNavigationControls()
        refreshLiveMapSection()
        if selectedMode == .phoneScreen, !casting {
            if let problem = NiuIndependentSettings.phoneScreenSigningProblem() {
                pickerHost?.isHidden = true
                broadcastNote.text = usableBroadcastExtensionID == nil
                    ? "请安装包含 CarWithin 屏幕直播扩展的完整安装包。"
                    : "请为主 App 和直播扩展签入同一个 App Group，保留直播扩展后重新安装。地图和骑行仪表可直接使用。"
                statusLabel.text = problem
                startButton.isEnabled = false
            } else {
                pickerHost?.isHidden = false
                broadcastNote.text = "先点「开始独立投屏」，再点下方系统录屏按钮，选择 CarWithin 并开始直播。不采集音频。请在停车时设置和观看。"
                if ((statusLabel.text?.isEmpty) ?? true) {
                    statusLabel.text = "点击「开始独立投屏」准备会话，再点系统直播按钮手动开始屏幕直播。"
                }
            }
            return
        }
        if !isIndependent {
            statusLabel.text = "CarPlay 默认来源不需要独立投屏；请在首页直接启动 CarPlay。"
        } else if !active && ((statusLabel.text?.isEmpty) ?? true) {
            statusLabel.text = "点击「开始独立投屏」后才会读取或生成画面；当前未运行。"
        } else if active {
            statusLabel.text = coordinator.currentStatus
        }
        startButton.setNeedsLayout()
    }

    private func refreshNavigationControls() {
        let producer = coordinator.producer
        let liveRunning = selectedMode == .liveMap && coordinator.isRunningIndependent && coordinator.activeMode == .liveMap
        let canNavigate = liveRunning && producer.hasReadyNavigationRoute
        let following = canNavigate && producer.isNavigationFollowing
        if navigationButton.isHidden != !canNavigate {
            navigationButton.isHidden = !canNavigate
        }
        if canNavigate {
            if lastNavigationButtonFollowing != following {
                lastNavigationButtonFollowing = following
                var config = UIButton.Configuration.borderedProminent()
                config.title = following ? "结束导航" : "开始导航"
                config.image = UIImage(systemName: "location.north.fill")
                config.imagePadding = 6
                config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
                navigationButton.configuration = config
                navigationButton.accessibilityLabel = following ? "结束导航" : "开始导航"
            }
        } else {
            lastNavigationButtonFollowing = nil
        }
        let projectionPrimary = !canNavigate
        if lastProjectionButtonPrimary != projectionPrimary {
            lastProjectionButtonPrimary = projectionPrimary
            let casting = coordinator.isCastingIndependent && coordinator.activeMode == selectedMode
            let previewing = coordinator.isPreviewOnly && coordinator.activeMode == selectedMode
            let currentTitle = startButton.configuration?.title ??
                (casting ? "停止独立投屏" : (previewing ? "开始投屏" : "开始独立投屏"))
            var config: UIButton.Configuration = projectionPrimary ? .borderedProminent() : .bordered()
            config.title = currentTitle
            startButton.configuration = config
        }
    }

    private func toggleNavigationFollowing() {
        flushAmapKeyPersistence(applyToProducer: true)
        endSearchEditing()
        let producer = coordinator.producer
        guard selectedMode == .liveMap, coordinator.isRunningIndependent, coordinator.activeMode == .liveMap,
              producer.hasReadyNavigationRoute else { return }
        if producer.isNavigationFollowing {
            producer.endNavigationFollowing()
        } else {
            producer.startNavigationFollowing()
        }
        statusLabel.text = coordinator.currentStatus
        refreshNavigationControls()
    }

    private func toggleStart() {
        flushAmapKeyPersistence(applyToProducer: true)
        endSearchEditing()
        if coordinator.isCastingIndependent {
            onRequestStop?()
        } else if selectedMode.isIndependent {
            onRequestStart?()
        }
        refreshUI()
        updatePreviewLifecycle()
    }

    private func makeKeyboardToolbar() -> UIToolbar {
        let toolbar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 0, height: 44))
        let symbolConfiguration = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        let symbol = UIImage(systemName: "keyboard.chevron.compact.down", withConfiguration: symbolConfiguration)
            ?? UIImage(systemName: "chevron.down", withConfiguration: symbolConfiguration)
        let dismissItem = UIBarButtonItem(image: symbol, style: .plain,
                                          target: self, action: #selector(dismissSearchKeyboard))
        dismissItem.accessibilityLabel = "收起键盘"
        toolbar.items = [
            UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
            dismissItem
        ]
        toolbar.sizeToFit()
        return toolbar
    }

    @objc private func dismissSearchKeyboard() {
        endSearchEditing()
    }

    @objc private func handleBackgroundTap(_ gesture: UITapGestureRecognizer) {
        guard searchField.isFirstResponder else { return }
        endSearchEditing()
    }

    private func endSearchEditing() {
        if searchField.markedTextRange != nil { searchField.unmarkText() }
        view.endEditing(true)
    }

    private func beginSearchEditing() {
        guard searchField.isFirstResponder else { return }
        pendingSearchReveal = true
        lastSearchViewportSize = .zero
        lastSearchFieldFrame = .zero
        view.setNeedsLayout()
        view.layoutIfNeeded()
        guard pendingSearchReveal, !scroll.isDragging, !scroll.isTracking, !scroll.isDecelerating else { return }
        pendingSearchReveal = false
        let fieldFrame = searchField.convert(searchField.bounds, to: scroll)
        let buttonFrame = searchButton.isHidden ? nil : searchButton.convert(searchButton.bounds, to: scroll)
        lastSearchViewportSize = scroll.bounds.size
        lastSearchFieldFrame = fieldFrame
        revealActiveSearchField(fieldFrame: fieldFrame, buttonFrame: buttonFrame)
    }

    private func revealActiveSearchField(fieldFrame: CGRect, buttonFrame: CGRect?) {
        guard searchField.isFirstResponder, fieldFrame.width > 0, fieldFrame.height > 0 else { return }
        let visible = scroll.bounds.inset(by: scroll.adjustedContentInset)
        guard visible.height > 0 else { return }
        let padding = min(12, visible.height / 4)
        let minY = visible.minY + padding
        let maxY = visible.maxY - padding
        var target = fieldFrame
        if let buttonFrame {
            let combined = fieldFrame.union(buttonFrame)
            if combined.height <= maxY - minY { target = combined }
        }
        let currentOffsetY = scroll.contentOffset.y
        let offsetY: CGFloat
        if target.height > maxY - minY {
            offsetY = fieldFrame.minY - padding - scroll.adjustedContentInset.top
        } else if target.maxY > maxY {
            offsetY = currentOffsetY + (target.maxY - maxY)
        } else if target.minY < minY {
            offsetY = currentOffsetY - (minY - target.minY)
        } else {
            return
        }
        let minOffsetY = -scroll.adjustedContentInset.top
        let maxOffsetY = max(minOffsetY, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        let clamped = min(max(offsetY, minOffsetY), maxOffsetY)
        guard abs(clamped - currentOffsetY) > 0.5 else { return }
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: clamped), animated: true)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        guard textField.markedTextRange == nil else { return false }
        if (textField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            textField.resignFirstResponder()
        } else {
            searchDestination()
        }
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var current = touch.view
        while let view = current {
            if view is UIControl || view is UITextView { return false }
            current = view.superview
        }
        return true
    }

    private func clearDestinationChoices() {
        destinationChoices.arrangedSubviews.forEach { $0.removeFromSuperview() }
        destinationChoices.isHidden = true
        choiceGeneration = nil
    }

    private func showDestinationChoices(_ choices: [NiuIndependentSourceProducer.DestinationChoice]) {
        clearDestinationChoices()
        choiceGeneration = coordinator.producer.destinationRequestGeneration
        for choice in choices {
            destinationChoices.addArrangedSubview(makeHairline())
            var config = UIButton.Configuration.plain()
            config.title = choice.title
            config.subtitle = choice.detail
            config.titleAlignment = .leading
            config.subtitleLineBreakMode = .byWordWrapping
            config.image = UIImage(systemName: "mappin.circle")
            config.imagePadding = 10
            config.titlePadding = 3
            config.baseForegroundColor = .label
            config.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var result = attributes
                result.foregroundColor = .secondaryLabel
                return result
            }
            let row = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in
                self?.clearDestinationChoices()
                choice.select()
            })
            row.contentHorizontalAlignment = .leading
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true
            destinationChoices.addArrangedSubview(row)
        }
        destinationChoices.isHidden = false
        recentsSection.isHidden = true
    }

    private func searchDestination() {
        clearDestinationChoices()
        flushAmapKeyPersistence(applyToProducer: true)
        searchField.resignFirstResponder()
        statusLabel.text = "正在搜索终点…"
        coordinator.producer.searchDestination(query: searchField.text ?? "", choose: { [weak self] choices in
            self?.showDestinationChoices(choices)
        }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let name):
                self.isEditingDestination = false
                self.searchField.text = ""
                self.statusLabel.text = "已选择终点：\(name)，正在规划路线…"
                self.refreshLiveMapSection()
                self.refreshNavigationControls()
            case .failure(let error):
                self.statusLabel.text = "搜索失败：\(error.localizedDescription)"
            }
        }
    }
}

final class NiuRecentDestinationsViewController: UITableViewController {
    private var recents: [NiuRecentDestination]
    var onSelect: ((NiuRecentDestination) -> Void)?
    var onChange: (([NiuRecentDestination]) -> Void)?

    init(recents: [NiuRecentDestination]) {
        self.recents = recents
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "最近目的地"
        tableView.backgroundColor = .systemGroupedBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        updateClearButton()
    }

    private func updateClearButton() {
        let clear = UIBarButtonItem(title: "清空", style: .plain, target: self, action: #selector(confirmClear))
        clear.isEnabled = !recents.isEmpty
        navigationItem.leftBarButtonItem = clear
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        recents.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "RecentDestinationCell")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "RecentDestinationCell")
        let recent = recents[indexPath.row]
        var config = cell.defaultContentConfiguration()
        config.text = recent.name
        config.secondaryText = recent.area
        config.image = UIImage(systemName: "clock.arrow.circlepath")
        config.imageToTextPadding = 10
        config.textProperties.color = .label
        config.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = config
        let locationView = UIImageView(image: UIImage(systemName: "location"))
        locationView.tintColor = .tertiaryLabel
        cell.accessoryView = locationView
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let recent = recents[indexPath.row]
        let callback = onSelect
        dismiss(animated: true) {
            callback?(recent)
        }
    }

    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle,
                            forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete, recents.indices.contains(indexPath.row) else { return }
        let updated = NiuRecentDestinationsStore.remove(recents[indexPath.row])
        recents = updated
        tableView.reloadData()
        updateClearButton()
        onChange?(updated)
    }

    @objc private func confirmClear() {
        let alert = UIAlertController(title: "清空最近目的地？", message: "仅清除本机保存的最近目的地，不会清除当前路线。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "清空", style: .destructive) { [weak self] _ in
            guard let self else { return }
            let updated = NiuRecentDestinationsStore.clear()
            self.recents = updated
            self.tableView.reloadData()
            self.updateClearButton()
            self.onChange?(updated)
        })
        present(alert, animated: true)
    }
}

// Portrait schematic only. Never feed the screen capture back into its own selector.
private final class NiuScreenBoxEditor: UIView {
    var box = NiuScreenVideoChoice().box { didSet { setNeedsDisplay() } }
    var onCommit: ((CGRect) -> Void)?
    private var initial = CGRect.zero
    private var start = CGPoint.zero

    init() {
        super.init(frame: .zero)
        backgroundColor = .tertiarySystemFill
        layer.cornerRadius = 12
        clipsToBounds = true
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        let frame = CGRect(x: bounds.width * box.minX, y: bounds.height * box.minY,
                           width: bounds.width * box.width, height: bounds.height * box.height)
        UIColor.systemBlue.withAlphaComponent(0.18).setFill()
        let path = UIBezierPath(rect: frame)
        path.fill()
        UIColor.systemBlue.setStroke()
        path.lineWidth = 3
        path.stroke()
        UIColor.systemBlue.setFill()
        for x in [frame.minX, frame.maxX] {
            for y in [frame.minY, frame.maxY] {
                UIBezierPath(ovalIn: CGRect(x: x - 6, y: y - 6, width: 12, height: 12)).fill()
            }
        }
    }

    @objc private func drag(_ pan: UIPanGestureRecognizer) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let delta = pan.translation(in: self)
        if pan.state == .began {
            initial = box
            let p = pan.location(in: self)
            start = CGPoint(x: (p.x - delta.x) / bounds.width, y: (p.y - delta.y) / bounds.height)
        }
        if pan.state == .cancelled || pan.state == .failed { box = initial; return }
        let dx = delta.x / bounds.width, dy = delta.y / bounds.height
        var l = initial.minX, t = initial.minY, r = initial.maxX, b = initial.maxY
        var resize = false
        if abs(start.x - l) < 0.12 && start.x < initial.midX {
            l = max(0, min(l + dx, r - 0.25)); resize = true
        } else if abs(start.x - r) < 0.12 {
            r = min(1, max(r + dx, l + 0.25)); resize = true
        }
        if abs(start.y - t) < 0.055 && start.y < initial.midY {
            t = max(0, min(t + dy, b - 0.12)); resize = true
        } else if abs(start.y - b) < 0.055 {
            b = min(1, max(b + dy, t + 0.12)); resize = true
        }
        if resize {
            box = CGRect(x: l, y: t, width: r - l, height: b - t)
        } else {
            box = initial.offsetBy(dx: min(1 - r, max(-l, dx)), dy: min(1 - b, max(-t, dy)))
        }
        if pan.state == .ended { onCommit?(box) }
    }
}
