import Foundation
import CoreFoundation
#if canImport(Network)
import Network
#endif

/// Part of the output frame where CarPlay draws its interface, given as margins in output pixels.
/// The rest of the frame stays black. Useful when an instrument shows only part of the stream,
/// e.g. a custom dashboard layout that crops the middle of a wider frame.
struct DisplayViewArea: Equatable {
    var left = 0
    var right = 0
    var top = 0
    var bottom = 0

    static let full = DisplayViewArea()
    /// CarPlay needs at least 320 points on each side (see the Tailing output); keep that much.
    static let minimumSide = 320

    var isFull: Bool { self == .full }

    struct Rect: Equatable {
        let x: Int, y: Int, width: Int, height: Int
    }

    /// The drawable area inside a `width`×`height` frame. Margins are clamped so the area keeps
    /// at least `minimumSide` (or the whole frame when it is smaller) and even dimensions.
    func rect(width: Int, height: Int) -> Rect {
        if isFull { return Rect(x: 0, y: 0, width: width, height: height) }
        func fit(_ start: Int, _ end: Int, _ total: Int) -> (Int, Int) {
            let room = max(0, total - min(Self.minimumSide, total))
            let start = min(max(0, start), room) & ~1
            let end = min(max(0, end), room - start)
            return (start, (total - start - end) & ~1)
        }
        let (x, w) = fit(left, right, width)
        let (y, h) = fit(top, bottom, height)
        return Rect(x: x, y: y, width: w, height: h)
    }

    // Persisted output ID for the 800X Hard instrument, whose own bar covers the bottom 30 pixels.
    private static let kove800XHardOutputID = 46
    // 春风 800NK Advanced 的仪表顶部栏约盖住 22 px。
    private static let cfmoto800NKAdvancedOutputID = 67
    // 小牛 Wi-Fi 投屏（63）。旧版曾按输出保存默认 48 px 边距，迁移时按尺寸复制。
    static let niuOutputID = 63
    static let niuDefaultTopMargin = 48
    static let niuModelScopePrefix = "niu.v2."

    /// `instrument` 区分同一输出的不同仪表/画面尺寸，留空表示沿用按输出保存的边距。
    private static func key(_ output: Int, instrument: String?) -> String {
        "carPlayViewArea.\(output)" + (instrument.map { "." + $0 } ?? "")
    }

    /// 出厂默认显示区域；用户保存过的值优先。NIU 各尺寸默认全屏。
    private static func defaultArea(output: Int, instrument: String? = nil) -> DisplayViewArea {
        switch output {
        case kove800XHardOutputID: return DisplayViewArea(bottom: 30)
        case cfmoto800NKAdvancedOutputID: return DisplayViewArea(top: 22)
        default: return .full
        }
    }

    static func load(output: Int, instrument: String? = nil, defaults: UserDefaults = .standard) -> DisplayViewArea {
        guard let values = defaults.array(forKey: key(output, instrument: instrument)) as? [Int], values.count == 4 else {
            return defaultArea(output: output, instrument: instrument)
        }
        return DisplayViewArea(left: values[0], right: values[1], top: values[2], bottom: values[3])
    }

    func save(output: Int, instrument: String? = nil, defaults: UserDefaults = .standard) {
        if self == Self.defaultArea(output: output, instrument: instrument) {
            defaults.removeObject(forKey: Self.key(output, instrument: instrument))
        } else {
            defaults.set([left, right, top, bottom], forKey: Self.key(output, instrument: instrument))
        }
    }

    /// 小牛 NX 风速 Pro 默认上边距 32 px，NX Hyper 为 48 px（须保留
    /// 原版 320 最小可用区域；高度不足时由 `rect` 原规则自动限制为 0，不裁剪内容）。
    /// U3 Pro 默认全屏，不因源画布放大额外扣 48 px；
    /// 其它车型/尺寸继续沿用原有全屏默认，不互相污染。
    static func niuDefaultArea(model: NiuModelIdentity?) -> DisplayViewArea {
        switch model {
        case .nxPro2025: return DisplayViewArea(bottom: 16)
        case .nxWindPro2026: return DisplayViewArea(top: 32)
        case .nxHyper2026: return DisplayViewArea(top: niuDefaultTopMargin)
        default: return .full
        }
    }

    static func niuScopedKey(model: NiuModelIdentity, resolution: NiuResolution) -> String {
        key(niuOutputID, instrument: "\(niuModelScopePrefix)\(model.rawValue).\(resolution.width)x\(resolution.height)")
    }

    static func niuLegacySizeKey(resolution: NiuResolution) -> String {
        key(niuOutputID, instrument: "\(resolution.width)x\(resolution.height)")
    }

    private static func area(from values: [Int]) -> DisplayViewArea? {
        guard values.count == 4 else { return nil }
        return DisplayViewArea(left: values[0], right: values[1], top: values[2], bottom: values[3])
    }

    /// 读取小牛当前车型与尺寸的边距。支持兼容模式的新车型使用车型独立键：
    /// - 已有本车型新键直接生效（尊重用户改动，包括显式全屏 [0,0,0,0]）；
    /// - NX 风速 Pro / U3 Pro / NX Pro 的旧版按尺寸键只迁移给对应老车型，保留已有边距；
    /// - NX Hyper 不继承 NX 风速 Pro 的旧键，避免跨车型污染；无存档时默认上边距 48 px。
    static func loadNIU(model: NiuModelIdentity?, resolution: NiuResolution,
                        defaults: UserDefaults = .standard) -> DisplayViewArea {
        guard let model, model == .nxPro2025 || model.usesCompatibilityVideoDefaults else {
            return load(output: niuOutputID, instrument: "\(resolution.width)x\(resolution.height)",
                        defaults: defaults)
        }
        let scoped = niuScopedKey(model: model, resolution: resolution)
        if let values = defaults.array(forKey: scoped) as? [Int], let area = area(from: values) {
            return area
        }
        if model == .nxWindPro2026 || model == .u3Pro2026 || model == .nxPro2025 {
            let legacy = niuLegacySizeKey(resolution: resolution)
            if let values = defaults.array(forKey: legacy) as? [Int], let area = area(from: values) {
                defaults.set(values, forKey: scoped)
                return area
            }
        }
        return niuDefaultArea(model: model)
    }

    static func saveNIU(_ area: DisplayViewArea, model: NiuModelIdentity?, resolution: NiuResolution,
                        defaults: UserDefaults = .standard) {
        guard let model, model == .nxPro2025 || model.usesCompatibilityVideoDefaults else {
            area.save(output: niuOutputID, instrument: "\(resolution.width)x\(resolution.height)",
                      defaults: defaults)
            return
        }
        defaults.set([area.left, area.right, area.top, area.bottom],
                     forKey: niuScopedKey(model: model, resolution: resolution))
    }

    /// 旧 NX 存档只有按输出保存的边距（默认上 48 px），迁移到自定义尺寸时复制到尺寸键；
    /// 旧键保持不动，已存在的尺寸键优先。
    static func migrateLegacyNIUMargins(to resolution: NiuResolution, defaults: UserDefaults = .standard) {
        let legacyKey = key(niuOutputID, instrument: nil)
        let targetKey = key(niuOutputID, instrument: "\(resolution.width)x\(resolution.height)")
        guard defaults.object(forKey: targetKey) == nil else { return }
        if let values = defaults.array(forKey: legacyKey) as? [Int], values.count == 4 {
            defaults.set(values, forKey: targetKey)
        } else {
            defaults.set([0, 0, 48, 0], forKey: targetKey)
        }
    }

    /// 旧 2025 实验档使用独立边距键；迁移为自定义 800×480 时复制到尺寸键。
    /// 旧键保持不动，已存在的尺寸键优先。
    static func migrateTimestampExperimentalMargins(to resolution: NiuResolution, defaults: UserDefaults = .standard) {
        let sourceKey = key(niuOutputID, instrument: "experimental.nx2025.\(resolution.width)x\(resolution.height)")
        let targetKey = key(niuOutputID, instrument: "\(resolution.width)x\(resolution.height)")
        guard defaults.object(forKey: targetKey) == nil,
              let values = defaults.array(forKey: sourceKey) as? [Int], values.count == 4 else { return }
        defaults.set(values, forKey: targetKey)
    }
}

/// 小牛 Wi-Fi 投屏（TCP 11119）的画面尺寸。
///
/// 800×260 是小牛 NXT Hyper 2024 5 寸的 iOS 车型预设；800×336 / 800×480 / 480×192 /
/// 1024×600 是本 App 的 Wi-Fi 投屏标准预设，四个 Android 标准预设
/// 默认 60 FPS / 固定 6 Mbps；800×336 和 480×192 也分别作为 NXT Ultra 2025 / U3 2026
/// 试配车型的建议尺寸（可改）。800×480 与 U MAX 换装 NXT Hyper 的 800×260 有实车记录，
/// 其他尺寸和机型仍未实车验证。
struct NiuResolution: Equatable, Sendable {
    let width: Int
    let height: Int

    /// 小牛 NXT Hyper 2024 5 寸：iOS 车型预设的默认发送尺寸。
    static let w260 = NiuResolution(width: 800, height: 260)
    /// 旧版 NXT Hyper 5 寸备选尺寸，已保存的选择继续有效。
    static let w336 = NiuResolution(width: 800, height: 336)
    static let w800 = NiuResolution(width: 800, height: 480)
    static let w720 = NiuResolution(width: 720, height: 432)
    static let w640 = NiuResolution(width: 640, height: 384)
    static let w1024 = NiuResolution(width: 1024, height: 600)
    static let w480 = NiuResolution(width: 480, height: 272)
    static let w192 = NiuResolution(width: 480, height: 192)
    static let w360 = NiuResolution(width: 360, height: 360)
    static let w320 = NiuResolution(width: 320, height: 240)

    /// 800×480 是项目早期实车记录的尺寸。
    static let verified = w800
    /// 四个标准 Wi-Fi 投屏尺寸，设置里按此顺序一键套用本 App 的 60 FPS / 6 Mbps。
    static let androidPresets: [NiuResolution] = [w336, w800, w192, w1024]
    /// 早期只保存宽度时存在的三个尺寸；仅用于旧存档迁移和旧宽度解析。
    static let legacy: [NiuResolution] = [w800, w720, w640]
    static let presets: [NiuResolution] = androidPresets

    var title: String { "\(width)×\(height)" }
    /// 早期旧 NX 的三个尺寸；仅用于旧存档迁移。
    var isLegacyNXPreset: Bool { Self.legacy.contains(self) }

    static let minimumSide = 240
    static let maximumSide = 1920
    static let maximumArea = 1920 * 1080

    /// 返回 nil 表示可用；否则是设置弹窗里的简短中文原因。
    static func validationMessage(width: Int, height: Int) -> String? {
        guard width % 2 == 0, height % 2 == 0 else { return CWL("宽度和高度需为偶数。") }
        // 480×192 是 Android 官方档：短边低于 240，但 CarPlay 源画布会放大到 960×384。
        if width == 480, height == 192 { return nil }
        guard (minimumSide...maximumSide).contains(width), (minimumSide...maximumSide).contains(height) else {
            return CWL("宽度和高度需在 240–1920 之间（480×192 除外）。")
        }
        guard width * height <= maximumArea else { return CWL("画面面积不能超过 1920×1080。") }
        return nil
    }

    static func valid(width: Int, height: Int) -> Bool {
        validationMessage(width: width, height: height) == nil
    }

    /// CarPlay 要求每边至少 320 像素；小屏仪表取能达标的最小整数倍作为源画布，
    /// NiuOutput 再缩放到 `width`×`height` 后编码。
    var sourceCanvas: (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (width, height) }
        let shortest = min(width, height)
        let factor = max(1, (DisplayViewArea.minimumSide + shortest - 1) / shortest)
        return (width * factor, height * factor)
    }

    // 旧版本只保存宽度（按 5:3 推算高度）。保留同一个键，让已保存的选择在升级后仍然生效。
    private static let widthKey = "niuVideo.width"
    private static let heightKey = "niuVideo.height"

    static func load(defaults: UserDefaults = .standard) -> NiuResolution {
        guard defaults.object(forKey: widthKey) != nil else { return .w800 }
        let width = defaults.integer(forKey: widthKey)
        guard defaults.object(forKey: heightKey) != nil else {
            // 旧版只写宽度：只接受当时存在的三个 NX 档，其余当作损坏数据回落到默认值。
            return legacy.first { $0.width == width } ?? .w800
        }
        let height = defaults.integer(forKey: heightKey)
        return valid(width: width, height: height) ? NiuResolution(width: width, height: height) : .w800
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(width, forKey: Self.widthKey)
        defaults.set(height, forKey: Self.heightKey)
    }
}

/// 小牛 Wi-Fi 投屏的画面比例补偿。两轴独立可调 50%–150%；关闭、两轴均为 100%
/// 或两轴数值相等时画面与未启用补偿完全相同。仅影响小牛 Wi-Fi 输出，不改变发送尺寸。
struct NiuAspectCompensation: Equatable, Sendable {
    static let minimumPercent = 50
    static let maximumPercent = 150
    static let stepPercent = 5
    static let percentages: [Int] = Array(stride(from: minimumPercent, through: maximumPercent, by: stepPercent))
    static let disabled = NiuAspectCompensation()
    static let nxtHyperDefault = NiuAspectCompensation(isEnabled: true, horizontalPercent: 125, verticalPercent: 100)

    var isEnabled: Bool
    var horizontalPercent: Int {
        didSet { horizontalPercent = Self.clamp(horizontalPercent) }
    }
    var verticalPercent: Int {
        didSet { verticalPercent = Self.clamp(verticalPercent) }
    }

    init(isEnabled: Bool = false, horizontalPercent: Int = 100, verticalPercent: Int = 100) {
        self.isEnabled = isEnabled
        self.horizontalPercent = Self.clamp(horizontalPercent)
        self.verticalPercent = Self.clamp(verticalPercent)
    }

    static func clamp(_ percent: Int) -> Int {
        max(minimumPercent, min(maximumPercent, percent))
    }

    /// 只有开启且两轴比例不同才改变像素比例；相等或均为 100% 都退回普通渲染路径。
    var isEffective: Bool {
        isEnabled && horizontalPercent != verticalPercent
    }

    var horizontalScale: Double { Double(horizontalPercent) / 100 }
    var verticalScale: Double { Double(verticalPercent) / 100 }

    var label: String {
        CWL("水平 {1}% / 垂直 {2}%", [String(horizontalPercent), String(verticalPercent)])
    }
}

/// 小牛 Wi-Fi CarPlay 源画布的手动缩放倍率。只放大自动源画布，不改变发送尺寸、
/// 输出比例或独立地图/骑行仪表与蓝牙输出；缺失或无效的存档值一律回落到自动。
enum NiuSourceCanvasScale: Int, CaseIterable, Equatable, Sendable {
    case automatic = 0
    case x125 = 125
    case x150 = 150
    case x200 = 200

    var title: String {
        switch self {
        case .automatic: return CWL("自动")
        case .x125: return "1.25×"
        case .x150: return "1.5×"
        case .x200: return "2×"
        }
    }

    /// 自动档返回 nil，几何计算保持原有自动路径不变。
    var factor: Double? {
        switch self {
        case .automatic: return nil
        case .x125: return 1.25
        case .x150: return 1.5
        case .x200: return 2
        }
    }
}

/// 小牛 Wi-Fi 源布局与输出 FIT 的纯几何。`planDisplay`、摘要、日志和 `fittedImage`
/// 共用同一份计算结果，避免源画布与缩放规则不一致。
struct NiuAspectGeometry: Equatable, Sendable {
    struct Size: Equatable, Sendable {
        let width: Int
        let height: Int
    }

    struct RenderRect: Equatable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
        let scaleX: Double
        let scaleY: Double
    }

    /// 小牛 Wi-Fi CarPlay 源画布上限：单边不超过 4K 宽，面积不超过 1920×1080，
    /// 避免极端补偿比例产生失控的源尺寸；短边仍尽量放大到 320。
    static let maximumSourceSide = 3840
    static let maximumSourceArea = NiuResolution.maximumArea

    let outputWidth: Int
    let outputHeight: Int
    let compensation: NiuAspectCompensation
    /// 补偿要求 CarPlay 使用的逻辑布局（W×Y/X 与 H），尚未按最短边放大。
    let layoutSize: Size
    /// 实际请求的 CarPlay 源画布尺寸（偶数，按现有最短边 320 规则放大，并受上限约束）。
    let sourceSize: Size

    init(resolution: NiuResolution, compensation: NiuAspectCompensation,
         sourceCanvasScale: NiuSourceCanvasScale = .automatic) {
        let width = max(0, resolution.width)
        let height = max(0, resolution.height)
        self.outputWidth = width
        self.outputHeight = height
        self.compensation = compensation
        let automaticSource: Size
        if width <= 0 || height <= 0 {
            self.layoutSize = Size(width: width, height: height)
            automaticSource = Size(width: width, height: height)
        } else if !compensation.isEffective {
            self.layoutSize = Size(width: width, height: height)
            let canvas = resolution.sourceCanvas
            automaticSource = Size(width: canvas.width, height: canvas.height)
        } else {
            let x = Double(compensation.horizontalPercent)
            let y = Double(compensation.verticalPercent)
            let baseWidth = Self.evenRounded(Double(width) * y / x)
            let baseHeight = Self.evenRounded(Double(height))
            self.layoutSize = Size(width: baseWidth, height: baseHeight)
            automaticSource = Self.boundedSourceSize(baseWidth: baseWidth, baseHeight: baseHeight)
        }
        if let factor = sourceCanvasScale.factor {
            self.sourceSize = Self.scaledSourceSize(automaticSource, factor: factor)
        } else {
            self.sourceSize = automaticSource
        }
    }

    var usesCompensation: Bool { compensation.isEffective }
    var sourceWidth: Int { sourceSize.width }
    var sourceHeight: Int { sourceSize.height }

    /// 源尺寸等于输出尺寸且无需补偿时才允许直接复用输入缓冲（保持原快速路径）。
    func canReuseSource(actualWidth: Int, actualHeight: Int) -> Bool {
        !usesCompensation && actualWidth == outputWidth && actualHeight == outputHeight
    }

    /// 无补偿时保持原有居中 FIT；有补偿时先按 X:Y 相对缩放，再居中 FIT 到固定输出。
    /// 实际源与请求不同也走同一 FIT，不会裁剪或二次拉伸/放大。
    func renderRect(actualWidth: Int, actualHeight: Int, area: DisplayViewArea = .full) -> RenderRect {
        let inner = area.rect(width: outputWidth, height: outputHeight)
        let outWidth = Double(inner.width), outHeight = Double(inner.height)
        let sourceWidth = Double(max(0, actualWidth)), sourceHeight = Double(max(0, actualHeight))
        guard outWidth > 0, outHeight > 0, sourceWidth > 0, sourceHeight > 0 else {
            return RenderRect(x: 0, y: 0, width: 0, height: 0, scaleX: 0, scaleY: 0)
        }
        let relativeX = usesCompensation ? compensation.horizontalScale : 1
        let relativeY = usesCompensation ? compensation.verticalScale : 1
        let virtualWidth = sourceWidth * relativeX
        let virtualHeight = sourceHeight * relativeY
        let fit = min(outWidth / virtualWidth, outHeight / virtualHeight)
        let scaleX = relativeX * fit
        let scaleY = relativeY * fit
        let drawnWidth = sourceWidth * scaleX
        let drawnHeight = sourceHeight * scaleY
        // Core Image uses a bottom-left origin. The settings use a top-left origin.
        return RenderRect(x: Double(inner.x) + (outWidth - drawnWidth) / 2,
                          y: Double(outputHeight - inner.y - inner.height) + (outHeight - drawnHeight) / 2,
                          width: drawnWidth, height: drawnHeight,
                          scaleX: scaleX, scaleY: scaleY)
    }

    var compensationLabel: String {
        CWL("画面比例补偿 水平 {1}% / 垂直 {2}%", [
            String(compensation.horizontalPercent), String(compensation.verticalPercent)
        ])
    }

    /// 状态栏/日志里的源尺寸提示；未启用或等比时与旧文案保持完全一致。
    var sourceHint: String {
        let base = sourceWidth == outputWidth && sourceHeight == outputHeight
            ? "" : CWL(" · 源 {1}×{2}", [String(describing: (sourceWidth)), String(describing: (sourceHeight))])
        return usesCompensation ? base + " · " + compensationLabel : base
    }

    /// 设置页使用的有效摘要，明确当前是否生效以及源/输出尺寸。
    var effectiveSummary: String {
        let state: String
        if !compensation.isEnabled {
            state = CWL("关（水平 {1}% / 垂直 {2}% 未生效）", [
                String(compensation.horizontalPercent), String(compensation.verticalPercent)
            ])
        } else if !usesCompensation {
            state = CWL("开（水平 {1}% / 垂直 {2}%，画面不变）", [
                String(compensation.horizontalPercent), String(compensation.verticalPercent)
            ])
        } else {
            state = CWL("开（水平 {1}% / 垂直 {2}%）", [
                String(compensation.horizontalPercent), String(compensation.verticalPercent)
            ])
        }
        return CWL("画面比例补偿：{1} · 源 {2}×{3} → 输出 {4}×{5}", [
            state, String(sourceWidth), String(sourceHeight),
            String(outputWidth), String(outputHeight)
        ])
    }

    private static func evenRounded(_ value: Double) -> Int {
        guard value.isFinite, value > 0 else { return 2 }
        let half = max(1, Int((value / 2).rounded()))
        return half * 2
    }

    private static func evenFloor(_ value: Double) -> Int {
        guard value.isFinite, value > 0 else { return 2 }
        return max(2, Int(value.rounded(.down)) & ~1)
    }

    private static func boundedSourceSize(baseWidth: Int, baseHeight: Int) -> Size {
        let minimumSide = DisplayViewArea.minimumSide
        let shortest = max(1, min(baseWidth, baseHeight))
        let minimumScale = max(1, (minimumSide + shortest - 1) / shortest)
        let clamped = clampedToMaximum(width: baseWidth * minimumScale,
                                       height: baseHeight * minimumScale)
        return Size(width: max(minimumSide, clamped.width),
                    height: max(minimumSide, clamped.height))
    }

    /// 复用单边/面积上限裁剪；缩放前后保持偶数，结果不越过既有限制。
    private static func clampedToMaximum(width initialWidth: Int, height initialHeight: Int) -> Size {
        var width = initialWidth
        var height = initialHeight
        var scale = 1.0
        if width > maximumSourceSide { scale = min(scale, Double(maximumSourceSide) / Double(width)) }
        if height > maximumSourceSide { scale = min(scale, Double(maximumSourceSide) / Double(height)) }
        if width * height > maximumSourceArea {
            scale = min(scale, (Double(maximumSourceArea) / Double(width * height)).squareRoot())
        }
        if scale < 1 {
            width = evenFloor(Double(width) * scale)
            height = evenFloor(Double(height) * scale)
            while width > maximumSourceSide { width = max(2, width - 2) }
            while height > maximumSourceSide { height = max(2, height - 2) }
            while width * height > maximumSourceArea {
                if width >= height, width > 2 { width -= 2 }
                else if height > 2 { height -= 2 }
                else { break }
            }
        }
        return Size(width: width, height: height)
    }

    /// 在已经完成比例补偿和最小边放大的自动源画布上按倍率放大；
    /// 同比例裁剪到既有单边/面积上限，回退结果不会小于或改变自动源画布。
    private static func scaledSourceSize(_ automatic: Size, factor: Double) -> Size {
        guard factor > 1, automatic.width > 0, automatic.height > 0 else { return automatic }
        let clamped = clampedToMaximum(width: evenRounded(Double(automatic.width) * factor),
                                       height: evenRounded(Double(automatic.height) * factor))
        guard clamped.width >= automatic.width, clamped.height >= automatic.height,
              clamped.width <= maximumSourceSide, clamped.height <= maximumSourceSide,
              clamped.width * clamped.height <= maximumSourceArea else { return automatic }
        return clamped
    }
}

/// NIU 发送模式。Android 标准尺寸、iOS 车型预设与自定义分开保存。
enum NiuPreset: String, CaseIterable, Sendable {
    case nxtHyper336 = "android.800x336"
    case niuOS800x480 = "android.800x480"
    case niuOS480x192 = "android.480x192"
    case niuOS1024x600 = "android.1024x600"
    /// 小牛 iOS 车型预设的稳定原始值；不是 Android 官方尺寸，旧存档不受影响。
    case nxtHyper260 = "ios.800x260"
    /// 试配车型：尺寸只是建议值，可在自定义尺寸里改，未实车验证。
    case nxPro2025 = "ios.nx-pro-2025"
    case fxPro2025 = "ios.fx-pro-2025"
    case nxtMaster2025 = "ios.nxt-master-2025"
    case fxtUltra2025 = "ios.fxt-ultra-2025"
    case u3All2026 = "ios.u3-2026"
    /// 小牛 NX Hyper 2024 5 寸的独立车型预设。
    case nxHyper2026 = "ios.nx-hyper-2026"
    case custom = "custom"

    static let androidCases: [NiuPreset] = [.nxtHyper336, .niuOS800x480, .niuOS480x192, .niuOS1024x600]
    /// 仪表尺寸快捷入口。800×260 不是 Android 官方尺寸，不改变编码器的官方尺寸判定。
    static let standardSizeRows: [NiuPreset] = [.nxtHyper260] + androidCases

    static func standardSizeRow(for resolution: NiuResolution) -> NiuPreset? {
        standardSizeRows.first { $0.resolution == resolution }
    }

    /// 车型预设页直接列出的小牛车型；尺寸与四个 Android 官方尺寸分开保存。
    static let niuModelCases: [NiuPreset] = [.nxtHyper260, .nxHyper2026, .niuOS800x480, .u3All2026,
                                              .nxPro2025, .fxPro2025, .nxtMaster2025, .fxtUltra2025]

    var isAndroidOfficial: Bool { Self.androidCases.contains(self) }

    /// 试配车型允许修改尺寸，共用严格启动确认，按车型决定是否发送心跳。
    var isExperimentalModel: Bool { self == .nxPro2025 || self == .fxPro2025 || self == .nxtMaster2025 || self == .fxtUltra2025 || self == .u3All2026 }

    /// 车型预设页显示的机型名；纯尺寸档返回 nil。
    var modelName: String? {
        switch self {
        case .nxtHyper260, .nxtHyper336: return CWL("小牛 NXT Hyper 2024 5 寸")
        case .niuOS800x480: return CWL("小牛 NX 风速 Pro 2026 5 寸")
        case .nxHyper2026: return CWL("小牛 NX Hyper 2024 5 寸")
        case .fxPro2025: return CWL("小牛 FX Pro 2025 5 寸")
        case .nxPro2025: return CWL("小牛 NX Pro 2025 5 寸")
        case .nxtMaster2025: return CWL("小牛 NXT Ultra 2025 5 寸")
        case .fxtUltra2025: return CWL("小牛 FXT Ultra 2025 5 寸")
        case .u3All2026: return CWL("小牛 U3 Pro 2026 4.3 寸")
        default: return nil
        }
    }

    var resolution: NiuResolution? {
        switch self {
        case .nxtHyper260: return .w260
        case .nxtHyper336, .nxPro2025, .fxPro2025, .nxtMaster2025, .fxtUltra2025: return .w336
        case .niuOS800x480, .nxHyper2026: return .w800
        case .niuOS480x192, .u3All2026: return .w192
        case .niuOS1024x600: return .w1024
        case .custom: return nil
        }
    }

    var title: String {
        switch self {
        case .nxtHyper260: return CWL("800×260 · 小牛 NXT Hyper 2024 5 寸（默认）")
        case .nxtHyper336: return CWL("800×336 · 常规仪表")
        case .niuOS800x480: return CWL("800×480 · 小牛 NX 风速 Pro 2026 5 寸（NIU OS 兼容）")
        case .niuOS480x192: return CWL("480×192 · 480×272 仪表")
        case .niuOS1024x600: return CWL("1024×600 · 大屏仪表")
        case .fxPro2025: return CWL("800×336 · 小牛 FX Pro 2025 5 寸（试配）")
        case .nxPro2025: return CWL("800×336 · 小牛 NX Pro 2025 5 寸")
        case .nxtMaster2025: return CWL("800×336 · 小牛 NXT Ultra 2025 5 寸（试配）")
        case .fxtUltra2025: return CWL("800×336 · 小牛 FXT Ultra 2025 5 寸（试配）")
        case .u3All2026: return CWL("480×192 · 小牛 U3 Pro 2026 4.3 寸（仪表 Wi-Fi）")
        case .nxHyper2026: return CWL("800×480 · 小牛 NX Hyper 2024 5 寸（仪表 Wi-Fi）")
        case .custom: return CWL("自定义尺寸…")
        }
    }

    var detail: String {
        switch self {
        case .nxtHyper260: return CWL("小牛 iOS 默认尺寸 · 默认 60 FPS / 6 Mbps（已选动态时保留）")
        case .nxtHyper336: return CWL("官方 Wi-Fi 默认尺寸 · 默认 60 FPS / 6 Mbps（已选动态时保留）")
        case .niuOS800x480: return CWL("小牛 NX 风速 Pro 2026 5 寸 · 仪表 Wi-Fi · 60 FPS / 6 Mbps / 源 60 / GOP 1 秒")
        case .niuOS480x192: return CWL("480×272 仪表的视频尺寸 · CarPlay 源 960×384 · 默认 60 FPS / 6 Mbps（已选动态时保留）")
        case .niuOS1024x600: return CWL("大屏仪表 · 默认 60 FPS / 6 Mbps（已选动态时保留）")
        case .fxPro2025: return CWL("兼容 Wi-Fi · 800×336 · 60 FPS / 源 60 / 6 Mbps · 独立发送 SPS/PPS · 未实车验证")
        case .nxPro2025: return CWL("兼容 Wi-Fi · 800×336 · 60 FPS / 源 60 / 6 Mbps · 时间戳＋倒计数 · CRC16 · 独立发送 SPS/PPS · iOS 已验证")
        case .nxtMaster2025, .fxtUltra2025: return CWL("建议 800×336（可改） · 60 FPS / 源 60 / 6 Mbps / 时间戳＋倒计数 / 严格启动 / 主动心跳关 / 回包日志关 · 未实车验证")
        case .u3All2026: return CWL("小牛 U3 Pro 2026 4.3 寸 · 默认 480×192 · 仪表 Wi-Fi（手机连仪表热点） · 60 FPS / 6 Mbps / 源 60 / GOP 2 秒 · 未实车验证")
        case .nxHyper2026: return CWL("小牛 NX Hyper 2024 5 寸 · 新选默认仪表 Wi-Fi · 60 FPS / 6 Mbps / 源 60 / GOP 2 秒 · 未实车验证")
        case .custom: return CWL("自定义尺寸；边距、关键帧、SPS 等级、分片格式和校验可单独调整")
        }
    }

    /// 按画面尺寸分别保存边距。
    func viewAreaVariant(resolution: NiuResolution) -> String? {
        "\(resolution.width)x\(resolution.height)"
    }

    /// NXT Hyper has no NiuModelIdentity case. Require both an explicitly absent
    /// model identity and an NXT Hyper preset so NX Hyper or other layouts never match.
    static func isNxtHyperScope(model: NiuModelIdentity?, preset: NiuPreset) -> Bool {
        model == nil && (preset == .nxtHyper260 || preset == .nxtHyper336)
    }
}

/// 标准分片的线上格式；与分辨率、预设和校验设置相互独立。
enum NiuFragmentFormat: Int, CaseIterable, Sendable {
    case countdown = 0
    case timestampOffset = 1
    /// 2026 U3 参考格式：时间戳＋倒计数，固定 CRC16。
    case timestampCountdown = 2

    var title: String {
        switch self {
        case .countdown: return CWL("倒计数（标准）")
        case .timestampOffset: return CWL("时间戳＋字节偏移")
        case .timestampCountdown: return CWL("时间戳＋倒计数")
        }
    }

    /// 时间戳＋字节偏移没有校验字段；时间戳＋倒计数固定 CRC16；倒计数可选。
    var supportsChecksumOption: Bool { self == .countdown }
    var usesFixedChecksum: Bool { self == .timestampCountdown }
    var isTimestampFormat: Bool { self != .countdown }

    /// 设置页/摘要里的校验文案；`checksum` 只对可选格式有意义。
    func checksumSummary(_ checksum: NiuFragmentChecksum) -> String {
        switch self {
        case .countdown: return checksum.title
        case .timestampOffset: return CWL("不适用")
        case .timestampCountdown: return CWL("CRC16（固定）")
        }
    }
}

/// 分片格式的独立存档键；新用户默认时间戳＋倒计数（NX 风速 Pro 直连会话使用该格式）。
enum NiuFragmentFormatStore {
    static let key = "niuVideo.fragmentFormat"

    static func load(defaults: UserDefaults = .standard) -> NiuFragmentFormat {
        guard defaults.object(forKey: key) != nil else { return .timestampCountdown }
        return NiuFragmentFormat(rawValue: defaults.integer(forKey: key)) ?? .timestampCountdown
    }

    static func save(_ format: NiuFragmentFormat, defaults: UserDefaults = .standard) {
        defaults.set(format.rawValue, forKey: key)
    }
}

/// 通过精确服务 UUID 推断协议版本。
struct NiuBluetoothServiceMatch: Equatable, Sendable {
    let serviceUUID: String
    let protocolVersion: Int
    let characteristicUUIDs: [String]
}

enum NiuBluetoothCharacteristicPairStatus: Equatable, Sendable {
    case notChecked
    case complete
    case missing
}

/// 只做本地 UUID 识别；不连接、不读写特征、不推断车辆授权或投屏能力。
enum NiuBluetoothServiceIdentifier {
    static let serviceUUIDs: [(uuid: String, protocolVersion: Int)] = [
        ("8ec94e30-f315-4f60-9fb8-838830daea50", 10),
        ("8ec94e30-f315-4f60-9fb8-838830daea51", 20),
        ("8ec94e30-f315-4f60-9fb8-838830daea52", 21)
    ]

    /// 精确、大小写不敏感；按 10 → 20 → 21 的优先级返回第一个匹配服务。
    static func match(serviceUUIDs: [String]) -> NiuBluetoothServiceMatch? {
        let found = Set(serviceUUIDs.map { $0.lowercased() })
        guard let service = NiuBluetoothServiceIdentifier.serviceUUIDs.first(where: {
            found.contains($0.uuid.lowercased())
        }) else { return nil }
        let suffix = String(service.uuid.suffix(4))
        return NiuBluetoothServiceMatch(
            serviceUUID: service.uuid,
            protocolVersion: service.protocolVersion,
            characteristicUUIDs: [
                "8ec94e31-f315-4f60-9fb8-838830da\(suffix)",
                "8ec94e32-f315-4f60-9fb8-838830da\(suffix)"
            ]
        )
    }

    /// Only public NIU UUIDs from the allowlist, never a peripheral identifier or arbitrary data.
    static func photoDiagnostic(service: String, characteristics: [(String, UInt)]?) -> String? {
        guard let match = match(serviceUUIDs: [service]) else { return nil }
        func short(_ uuid: String) -> String {
            String(uuid.prefix(8)).uppercased() + "…" + String(uuid.suffix(4)).uppercased()
        }
        let prefix = CWL("GATT v{1} · 服务 ", [String(describing: (match.protocolVersion))]) + short(match.serviceUUID)
        guard let characteristics else { return prefix }
        let found = characteristics.filter { match.characteristicUUIDs.contains($0.0.lowercased()) }
            .prefix(4).map { short($0.0) + "/0x" + String($0.1, radix: 16) }
        return prefix + CWL(" · 特征/属性 ") + (found.isEmpty ? CWL("未发现") : found.joined(separator: ", "))
    }

    /// `nil` 表示尚未检查；两者都存在才算 complete。
    static func pairStatus(for match: NiuBluetoothServiceMatch,
                          characteristicUUIDs: [String]?) -> NiuBluetoothCharacteristicPairStatus {
        guard let characteristicUUIDs else { return .notChecked }
        let found = Set(characteristicUUIDs.map { $0.lowercased() })
        return match.characteristicUUIDs.allSatisfy { found.contains($0.lowercased()) } ? .complete : .missing
    }
}

/// ASCII ticket parser/verifier for the scoped FX Pro 2025 phone-hotspot path.
/// The APK accepts any `key=value` pairs separated by `&`; only `did` (12 hex)
/// is required. Optional `sver` presence is diagnostic only; unrelated fields,
/// empty values, trailing `&` and field-name/hex case variants are accepted.
struct NiuFXProTicket: Equatable, Sendable {
    let normalizedDID: String
    let versionPresent: Bool
}

enum NiuFXProTicketFailure: String, Error, Equatable, Sendable {
    case empty
    case tooLong
    case nonASCII
    case malformed
    case missingDID
    case duplicateDID
    case invalidDID
    case deviceMismatch
    case credentialUnavailable
    case missingTicket
    case readFailed
    case timedOut

    var logLabel: String {
        switch self {
        case .empty: return "TicketEmpty"
        case .tooLong: return "TicketTooLong"
        case .nonASCII: return "TicketNonASCII"
        case .malformed: return "TicketMalformed"
        case .missingDID: return "TicketMissingDID"
        case .duplicateDID: return "TicketDuplicateDID"
        case .invalidDID: return "TicketInvalidDID"
        case .deviceMismatch: return "TicketDIDMismatch"
        case .credentialUnavailable: return "TicketCredentialUnavailable"
        case .missingTicket: return "TicketMissing"
        case .readFailed: return "TicketReadFailed"
        case .timedOut: return "TicketReadTimedOut"
        }
    }

    var guidance: String {
        switch self {
        case .empty:
            return CWL("票据内容为空。")
        case .tooLong:
            return CWL("票据超出有界长度。")
        case .nonASCII:
            return CWL("票据不是安全的可打印 ASCII。")
        case .malformed:
            return CWL("票据不是有效的 key=value 结构。")
        case .missingDID:
            return CWL("票据缺少 did 字段。")
        case .duplicateDID:
            return CWL("票据包含重复的 did 字段。")
        case .invalidDID:
            return CWL("票据 did 不是 12 位十六进制。")
        case .deviceMismatch:
            return CWL("票据 did 与当前账户车辆凭据不一致。")
        case .credentialUnavailable:
            return CWL("当前账户车辆凭据不可用，无法核对票据。")
        case .missingTicket:
            return CWL("设备未提供票据特征，无法验证车辆身份。")
        case .readFailed:
            return CWL("CoreBluetooth 读取票据失败。")
        case .timedOut:
            return CWL("读取票据超时。")
        }
    }
}

enum NiuFXProTicketVerdict: Equatable, Sendable {
    case verified(normalizedDID: String, versionPresent: Bool)
    case invalid(NiuFXProTicketFailure)
}

enum NiuFXProTicketParser {
    static let maximumLength = 256

    static func parse(_ data: Data) -> Result<NiuFXProTicket, NiuFXProTicketFailure> {
        guard !data.isEmpty else { return .failure(.empty) }
        guard data.count <= maximumLength else { return .failure(.tooLong) }
        var bytes = [UInt8](data)
        while let first = bytes.first, [0x20, 0x09, 0x0A, 0x0D].contains(first) {
            bytes.removeFirst()
        }
        while let last = bytes.last, [0x20, 0x09, 0x0A, 0x0D].contains(last) {
            bytes.removeLast()
        }
        guard !bytes.isEmpty else { return .failure(.empty) }
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else {
            return .failure(.nonASCII)
        }
        let text = String(decoding: bytes, as: UTF8.self)
        let parts = text.split(separator: "&", omittingEmptySubsequences: true)
        guard !parts.isEmpty, parts.count <= 16 else { return .failure(.malformed) }
        let safeKey = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-")
        var didRaw: String?
        var versionPresent = false
        for part in parts {
            guard let equals = part.firstIndex(of: "=") else { return .failure(.malformed) }
            let rawKey = String(part[..<equals])
            let value = String(part[part.index(after: equals)...])
            let key = rawKey.lowercased()
            guard !key.isEmpty, key.count <= 32,
                  key.unicodeScalars.allSatisfy({ safeKey.contains($0) }) else {
                return .failure(.malformed)
            }
            guard value.utf8.count <= 128 else { return .failure(.malformed) }
            if key == "did" {
                guard didRaw == nil else { return .failure(.duplicateDID) }
                didRaw = value
            } else if key == "sver", !value.isEmpty {
                versionPresent = true
            }
        }
        guard let rawDID = didRaw else { return .failure(.missingDID) }
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        guard rawDID.utf8.count == 12,
              rawDID.unicodeScalars.allSatisfy({ hex.contains($0) }) else {
            return .failure(.invalidDID)
        }
        return .success(NiuFXProTicket(normalizedDID: rawDID.lowercased(),
                                       versionPresent: versionPresent))
    }

    static func normalizedCredentialMAC(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = raw.replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        guard normalized.utf8.count == 12,
              normalized.unicodeScalars.allSatisfy({ hex.contains($0) }) else { return nil }
        return normalized
    }

    static func verify(_ data: Data,
                       activeAccountCredentialMac: String?) -> NiuFXProTicketVerdict {
        let parsed: NiuFXProTicket
        switch parse(data) {
        case .failure(let failure):
            return .invalid(failure)
        case .success(let ticket):
            parsed = ticket
        }
        guard let credential = normalizedCredentialMAC(activeAccountCredentialMac) else {
            return .invalid(.credentialUnavailable)
        }
        guard parsed.normalizedDID == credential else {
            return .invalid(.deviceMismatch)
        }
        return .verified(normalizedDID: parsed.normalizedDID,
                         versionPresent: parsed.versionPresent)
    }
}

/// One connection/notification/gate-scoped ticket read transaction. It prevents
/// duplicate reads, accepts only current-epoch callbacks while the environment is
/// still current, and drops stale completions/timeouts after stop/reconnect.
struct NiuFXProTicketReadContext: Equatable, Sendable {
    let connectionEpoch: Int
    let notificationEpoch: Int
    let gateID: UUID?
}

enum NiuFXProTicketReadPhase: Equatable, Sendable {
    case idle
    case legacyNoTicket
    case awaitingRead
    case verified(versionPresent: Bool)
    case blocked(NiuFXProTicketFailure)
}

struct NiuFXProTicketReadTracker: Equatable, Sendable {
    private(set) var phase: NiuFXProTicketReadPhase = .idle
    private(set) var token: UInt64 = 0
    private(set) var activeToken: UInt64?
    private(set) var context: NiuFXProTicketReadContext?
    private(set) var verifiedCredentialDID: String?

    mutating func reset() {
        token &+= 1
        activeToken = nil
        context = nil
        verifiedCredentialDID = nil
        phase = .idle
    }

    /// Returns a new token only from idle; nil prevents a duplicate subscribe/read.
    mutating func begin(hasTicket: Bool, context: NiuFXProTicketReadContext) -> UInt64? {
        guard phase == .idle else { return nil }
        token &+= 1
        let next = token
        self.context = context
        phase = hasTicket ? .awaitingRead : .legacyNoTicket
        activeToken = next
        return next
    }

    func accepts(token: UInt64, context: NiuFXProTicketReadContext, environmentCurrent: Bool) -> Bool {
        guard environmentCurrent, activeToken == token, self.context == context,
              phase == .awaitingRead else { return false }
        return true
    }

    mutating func complete(token: UInt64,
                           context: NiuFXProTicketReadContext,
                           environmentCurrent: Bool,
                           verdict: NiuFXProTicketVerdict) -> Bool {
        guard accepts(token: token, context: context, environmentCurrent: environmentCurrent) else {
            return false
        }
        activeToken = nil
        switch verdict {
        case .verified(let normalizedDID, let versionPresent):
            phase = .verified(versionPresent: versionPresent)
            verifiedCredentialDID = normalizedDID
        case .invalid(let failure):
            phase = .blocked(failure)
            verifiedCredentialDID = nil
        }
        return true
    }

    mutating func fail(token: UInt64,
                       context: NiuFXProTicketReadContext,
                       environmentCurrent: Bool,
                       failure: NiuFXProTicketFailure) -> Bool {
        guard accepts(token: token, context: context, environmentCurrent: environmentCurrent) else {
            return false
        }
        activeToken = nil
        verifiedCredentialDID = nil
        phase = .blocked(failure)
        return true
    }

    mutating func timeOut(token: UInt64,
                          context: NiuFXProTicketReadContext,
                          environmentCurrent: Bool) -> Bool {
        fail(token: token, context: context, environmentCurrent: environmentCurrent, failure: .timedOut)
    }
}

/// 预设对应的发送参数原始值。用 Int 而不是 `NiuFrameRate` / `NiuBitrate`，
/// 这样纯设置测试不必编译 VideoToolbox 相关文件。
struct NiuPresetVideoDefaults: Equatable, Sendable {
    let frameRate: Int
    let bitrateMbps: Int
}

extension NiuPreset {
    /// 四个 Android 标准尺寸和新 iOS 默认车型预设在全新安装或显式点选时默认套用 60 FPS / 固定 6 Mbps；
    /// 已选「动态（10–60 FPS）」时保留动态。自定义与两个 2025/2026 试配车型返回 nil，
    /// 不覆盖已保存的帧率/码率（试配车型走 `modelTransportDefaults`）。
    var standardVideoDefaults: NiuPresetVideoDefaults? {
        switch self {
        case .nxtHyper260, .nxtHyper336, .niuOS800x480, .nxHyper2026,
             .niuOS480x192, .niuOS1024x600:
            return NiuPresetVideoDefaults(frameRate: 60, bitrateMbps: 6)
        case .nxPro2025, .fxPro2025, .nxtMaster2025, .fxtUltra2025, .u3All2026, .custom:
            return nil
        }
    }

    /// NX/FX 2025 保留车型存档键，但标准尺寸的发送参数取自用户点选的行。
    func videoDefaults(selecting row: NiuPreset) -> NiuPresetVideoDefaults? {
        switch self {
        case .nxPro2025:
            // Fork NX Pro 实车调校（v16 起 30 FPS / 2 Mbps）：点标准尺寸行（含上游恢复的
            // 800×260 行）只改尺寸，不套 60 FPS / 6 Mbps。
            return nil
        case .fxPro2025:
            return Self.standardSizeRows.contains(row) ? row.standardVideoDefaults : nil
        default:
            return standardVideoDefaults
        }
    }
}

/// 试配车型显式点选时套用的发送参数。全部是原始 Int，方便纯设置测试不编译编码器。
/// 尺寸只是建议值：点选后仍可在「自定义尺寸」里改成偶数范围内的其他大小。
struct NiuModelTransportDefaults: Equatable, Sendable {
    let frameRate: Int
    let sourceFrameRate: Int
    let bitrateMbps: Int
    let keyframeIntervalSeconds: Int
    let format: NiuFragmentFormat
    let strictStart: Bool
    let periodicHeartbeat: Bool
    let heartbeatIntervalSeconds: Int
    let heartbeatTimeoutSeconds: Int
    let responseLogging: Bool
}

extension NiuPreset {
    /// NX Pro 2025 and FX Pro 2025 share one transport/default profile while keeping
    /// distinct model identities. 新选/重选默认发送 60 FPS / 6 Mbps，源 60、严格确认、
    /// 主动心跳与回包日志默认关闭，保留对仪表 06/09 的监测。
    static let shared2025ModelTransportDefaults = NiuModelTransportDefaults(
        frameRate: 60, sourceFrameRate: 60, bitrateMbps: 6,
        keyframeIntervalSeconds: 1, format: .timestampCountdown,
        strictStart: true, periodicHeartbeat: false,
        heartbeatIntervalSeconds: 3, heartbeatTimeoutSeconds: 15,
        responseLogging: false)

    /// Fork NX Pro 2025 实车调校（与上游 1.2.1 手机热点 800×336/60 FPS 默认不同，勿合并回共享档）：
    /// 仪表 Wi-Fi、800×480、20 FPS / 源 30 / 2 Mbps、标准倒计数分片（时间戳格式仪表零回包）、
    /// 关严格启动确认、开 3 秒周期心跳、关超时、开回包日志（实车诊断需要）。
    static let nxPro2025ModelTransportDefaults = NiuModelTransportDefaults(
        frameRate: 20, sourceFrameRate: 30, bitrateMbps: 2,
        keyframeIntervalSeconds: 1, format: .countdown,
        strictStart: false, periodicHeartbeat: true,
        heartbeatIntervalSeconds: 3, heartbeatTimeoutSeconds: 0,
        responseLogging: true)

    /// 新选兼容车型（NX 风速 Pro / NX Hyper / U3 Pro）的仪表 Wi-Fi 默认发送参数。
    /// 只作为默认值；已有用户显式保存的键保持，重选车型时由选择入口恢复。
    static let compatibilityModelTransportDefaults = NiuModelTransportDefaults(
        frameRate: 60, sourceFrameRate: 60, bitrateMbps: 6,
        keyframeIntervalSeconds: 2, format: .countdown,
        strictStart: false, periodicHeartbeat: false,
        heartbeatIntervalSeconds: 3, heartbeatTimeoutSeconds: 0,
        responseLogging: false)

    /// NXT Ultra 与 FXT Ultra 共用 800×336、源 60、时间戳＋倒计数、严格确认和被动监测，
    /// 新选/重选默认发送 60 FPS / 6 Mbps；与 NX/FX Pro 2025 共享同一发送帧率/码率默认。
    static let nxtUltraTrialTransportDefaults = NiuModelTransportDefaults(
        frameRate: 60, sourceFrameRate: 60, bitrateMbps: 6,
        keyframeIntervalSeconds: 1, format: .timestampCountdown,
        strictStart: true, periodicHeartbeat: false,
        heartbeatIntervalSeconds: 3, heartbeatTimeoutSeconds: 10,
        responseLogging: false)

    var modelTransportDefaults: NiuModelTransportDefaults? {
        switch self {
        case .nxPro2025, .fxPro2025:
            return Self.shared2025ModelTransportDefaults
        case .nxtMaster2025, .fxtUltra2025:
            return Self.nxtUltraTrialTransportDefaults
        case .u3All2026, .nxHyper2026:
            return Self.compatibilityModelTransportDefaults
        default:
            return nil
        }
    }

    /// 旧车型、官方尺寸和自定义尺寸的保守互通默认：保留旧握手，不启用心跳/超时/回包日志。
    /// 从试配车型切回时用它复位，避免旧仪表在严格模式下一直等不到 ACK。
    static let legacyTransportDefaults = NiuModelTransportDefaults(
        frameRate: 60, sourceFrameRate: 60, bitrateMbps: 6, keyframeIntervalSeconds: 1,
        format: .countdown, strictStart: false, periodicHeartbeat: false,
        heartbeatIntervalSeconds: 3, heartbeatTimeoutSeconds: 0, responseLogging: false)
}

/// Pure factory defaults for a built-in Wi-Fi model source. Independent from the
/// live settings and persisted per-model overrides; used when creating a custom preset.
struct NiuWiFiFactoryPreset: Equatable, Sendable {
    let preset: NiuPreset
    let model: NiuModelIdentity?
    let linkMode: NiuWifiLinkMode
    let dashboardAP: Bool
    let resolution: NiuResolution
    let frameRate: Int
    let sourceFrameRate: Int
    let bitrateMbps: Int
    let keyframeIntervalSeconds: Int
    let quality: Int
    let spsLevel: Int
    let fragmentedWrite: Bool
    let fragmentDelayMs: Int
    let autoRefreshMs: Int
    let refreshAfterMotion: Bool
    let format: NiuFragmentFormat
    let checksum: NiuFragmentChecksum
    let strictStart: Bool
    let periodicHeartbeat: Bool
    let heartbeatIntervalSeconds: Int
    let heartbeatTimeoutSeconds: Int
    let responseLogging: Bool
    let idleHeartbeat: Bool
    let mergeKeyframe: Bool
    let aspectCompensation: NiuAspectCompensation

    static func make(for preset: NiuPreset) -> NiuWiFiFactoryPreset? {
        guard NiuPreset.niuModelCases.contains(preset),
              let resolution = preset.resolution else { return nil }
        let model = preset.modelIdentity
        let linkMode = preset.defaultLinkMode ?? .instrumentWiFi
        let dashboardAP = linkMode == .instrumentWiFi && model?.usesPhoneHotspotCompatibility == true
        var frameRate = 60
        var sourceFrameRate = 60
        var bitrateMbps = 6
        var keyframeIntervalSeconds = 1
        var quality = 4
        var spsLevel = 0
        var fragmentedWrite = true
        var fragmentDelayMs = 1
        var autoRefreshMs = 3000
        var refreshAfterMotion = false
        var format: NiuFragmentFormat = .countdown
        var checksum: NiuFragmentChecksum = .crc16
        var strictStart = false
        var periodicHeartbeat = false
        var heartbeatIntervalSeconds = 3
        var heartbeatTimeoutSeconds = 0
        var responseLogging = false
        var idleHeartbeat = false
        var mergeKeyframe = false
        if let modelDefaults = model?.modelTransportDefaults ?? preset.modelTransportDefaults {
            frameRate = modelDefaults.frameRate
            sourceFrameRate = modelDefaults.sourceFrameRate
            bitrateMbps = modelDefaults.bitrateMbps
            keyframeIntervalSeconds = modelDefaults.keyframeIntervalSeconds
            format = modelDefaults.format
            strictStart = modelDefaults.strictStart
            periodicHeartbeat = modelDefaults.periodicHeartbeat
            heartbeatIntervalSeconds = modelDefaults.heartbeatIntervalSeconds
            heartbeatTimeoutSeconds = modelDefaults.heartbeatTimeoutSeconds
            responseLogging = modelDefaults.responseLogging
        } else if preset.videoDefaults(selecting: preset) != nil {
            frameRate = 60
            bitrateMbps = 6
            format = .countdown
        }
        if model?.usesCompatibilityVideoDefaults == true {
            quality = 4
            frameRate = 60
            bitrateMbps = 6
            sourceFrameRate = 60
            keyframeIntervalSeconds = model == .nxWindPro2026 ? 1 : 2
            fragmentedWrite = true
            fragmentDelayMs = 1
            autoRefreshMs = 3000
            format = .countdown
            checksum = .crc16
            spsLevel = 0
            mergeKeyframe = false
            strictStart = false
            periodicHeartbeat = false
            heartbeatIntervalSeconds = 3
            heartbeatTimeoutSeconds = 0
            responseLogging = false
            idleHeartbeat = false
        }
        return NiuWiFiFactoryPreset(
            preset: preset,
            model: model,
            linkMode: linkMode,
            dashboardAP: dashboardAP,
            resolution: resolution,
            frameRate: frameRate,
            sourceFrameRate: sourceFrameRate,
            bitrateMbps: bitrateMbps,
            keyframeIntervalSeconds: keyframeIntervalSeconds,
            quality: quality,
            spsLevel: spsLevel,
            fragmentedWrite: fragmentedWrite,
            fragmentDelayMs: fragmentDelayMs,
            autoRefreshMs: autoRefreshMs,
            refreshAfterMotion: refreshAfterMotion,
            format: format,
            checksum: checksum,
            strictStart: strictStart,
            periodicHeartbeat: periodicHeartbeat,
            heartbeatIntervalSeconds: heartbeatIntervalSeconds,
            heartbeatTimeoutSeconds: heartbeatTimeoutSeconds,
            responseLogging: responseLogging,
            idleHeartbeat: idleHeartbeat,
            mergeKeyframe: mergeKeyframe,
            aspectCompensation: NiuAspectCompensationStore.defaultCompensation(
                preset: preset, resolution: resolution))
    }
}

/// 关键帧（IDR）与静止画面补帧间隔。NX Hyper 和 U3 Pro 默认 2 秒，其他车型默认 1 秒。
enum NiuKeyframeInterval: Int, CaseIterable, Sendable {
    case second1 = 1
    case second2 = 2
    case second3 = 3
    case second5 = 5

    var title: String {
        switch self {
        case .second1: return CWL("1 秒（默认）")
        case .second2: return CWL("2 秒（更省码率）")
        case .second3: return CWL("3 秒")
        case .second5: return CWL("5 秒（最省码率）")
        }
    }
}

/// 手写 SPS 的 level_idc；`auto` 保留 VideoToolbox 原始 SPS。
enum NiuSPSLevel: Int, CaseIterable, Sendable {
    case auto = 0
    case level22 = 22
    case level30 = 30
    case level31 = 31
    case level32 = 32
    case level40 = 40
    case level42 = 42

    var title: String {
        switch self {
        case .auto: return CWL("自动（0，保留原始 SPS）")
        case .level22: return "2.2（22）"
        case .level30: return "3.0（30）"
        case .level31: return "3.1（31）"
        case .level32: return "3.2（32）"
        case .level40: return "4.0（40）"
        case .level42: return "4.2（42）"
        }
    }

    var levelIDC: UInt8? { self == .auto ? nil : UInt8(rawValue) }

    /// 旧 NX 存档迁移时按原规则推算初始声明：≤27 FPS 用 2.2，更高用 3.0。
    /// 只用于早期 800×480 / 720×432 / 640×384 占位尺寸。
    static func legacyInitialLevel(width: Int, height: Int, frameRate: Int) -> NiuSPSLevel {
        let macroblocks = ((width + 15) / 16) * ((height + 15) / 16)
        guard macroblocks > 0 else { return .auto }
        let maxFPSForLevel22 = 40_500 / macroblocks
        return frameRate <= maxFPSForLevel22 ? .level22 : .level30
    }
}

/// Android 标准预设使用的 H.264 High 等级预算。这里只做纯尺寸/帧率判断，
/// 由 NiuOutput 映射到 VideoToolbox 常量，设置页不必编译编码器。
enum NiuEncoderProfileChoice: Equatable, Sendable {
    case high30
    case high31
    /// 非标准尺寸或超出两个预算时保留 High AutoLevel。
    case automatic
}

enum NiuEncoderProfilePolicy {
    static let high30MaximumFrameMacroblocks = 1_620
    static let high30MaximumMacroblocksPerSecond = 40_500
    static let high31MaximumFrameMacroblocks = 3_600
    static let high31MaximumMacroblocksPerSecond = 108_000

    static func choice(width: Int, height: Int, frameRate: Int) -> NiuEncoderProfileChoice {
        guard width > 0, height > 0, frameRate > 0 else { return .automatic }
        let macroblocks = ((width + 15) / 16) * ((height + 15) / 16)
        let macroblocksPerSecond = macroblocks * frameRate
        if macroblocks <= high30MaximumFrameMacroblocks,
           macroblocksPerSecond <= high30MaximumMacroblocksPerSecond {
            return .high30
        }
        if macroblocks <= high31MaximumFrameMacroblocks,
           macroblocksPerSecond <= high31MaximumMacroblocksPerSecond {
            return .high31
        }
        return .automatic
    }
}

/// 标准分片尾部的 2 字节校验。时间戳＋字节偏移格式没有校验字段，始终不适用。
enum NiuFragmentChecksum: Int, CaseIterable, Sendable {
    case crc16 = 1
    case zero = 0

    var title: String {
        switch self {
        case .crc16: return CWL("CRC16（默认）")
        case .zero: return CWL("00 00（兼容旧写法）")
        }
    }
}

/// 自动刷新计时。`NiuAutoRefresh` 保存的是毫秒，而发送循环用 systemUptime 秒计时，
/// 必须先把毫秒换算成秒再比较，否则 3 秒档会变成约 50 分钟一次。
enum NiuAutoRefreshSchedule {
    /// `rawMilliseconds <= 0`（关闭）永不触发。
    static func isDue(rawMilliseconds: Int, elapsed: TimeInterval) -> Bool {
        guard rawMilliseconds > 0 else { return false }
        return elapsed >= Double(rawMilliseconds) / 1000
    }
}

/// 动态（10–60 FPS）的发送节奏。纯逻辑：只根据“画面是否变化”和调用方给的单调时间
/// 决定目标 FPS，不读系统时间、不持有画面。NiuOutput 在编码队列上用现有指纹
/// （`hash != lastSentHash`）喂入，因此不需要额外采样、定时器或像素拷贝。
/// 它与「自动刷新画面」「大变化后刷新画面」完全独立，不会触发刷新。
struct NiuAutoFrameRateSchedule: Equatable, Sendable {
    /// 静止时仍以较低频率抽样检测变化，避免 0 FPS 和除零。
    static let idleFPS = 10
    /// 刚检测到变化、尚未持续时的目标。
    static let changedFPS = 30
    /// 连续变化（如拖动地图）时的目标；实际发送还会受源帧率上限约束。
    static let sustainedFPS = 60
    /// 持续变化停止后保持 60 FPS 的时间，之后先回落到 30 FPS。
    static let highHold: TimeInterval = 0.2
    /// 最后一次变化后的宽限时间；超过后回落到静止帧率。
    static let quietHysteresis: TimeInterval = 0.6
    /// 两次变化间隔不超过该值才算同一段连续变化。
    static let changeGap: TimeInterval = 0.12
    /// 连续变化样本数达到该值才升到 60 FPS；孤立变化最高 30 FPS。
    static let sustainedChanges = 4
    /// 动态档允许的最高目标帧率。
    static let maximumFPS = 60

    private(set) var lastChangeAt: TimeInterval?
    private(set) var changes = 0

    init() {}

    /// 记录一帧是否与上一张已编码画面不同，并返回此刻的目标帧率。
    /// 未变化时也必须调用，目标会随时间自然回落；返回值始终为正。
    mutating func record(changed: Bool, at now: TimeInterval) -> Int {
        if changed {
            let continuesBurst = lastChangeAt.map { now - $0 <= Self.changeGap } ?? false
            if !continuesBurst { changes = 0 }
            changes += 1
            lastChangeAt = now
        }
        return target(at: now)
    }

    /// 纯查询，不改变状态；发送循环用它决定下一次发送间隔。
    /// 只有连续、重复的变化才升到 60；变化停止后先回落到 30，再回落到 10。
    func target(at now: TimeInterval) -> Int {
        guard let last = lastChangeAt else { return Self.idleFPS }
        let quiet = now - last
        guard quiet < Self.quietHysteresis else { return Self.idleFPS }
        if quiet < Self.highHold, changes >= Self.sustainedChanges {
            return Self.sustainedFPS
        }
        return Self.changedFPS
    }

    /// 动态档的硬上限：最高 60 FPS，且不超过解析后的 CarPlay 源帧率；始终为正数。
    static func capped(_ fps: Int, sourceFrameRate: Int) -> Int {
        let source = max(1, min(maximumFPS, sourceFrameRate))
        return max(1, min(fps, source))
    }
}

/// CarPlay 源帧率自动档的纯解析：启动 CarPlay 时按当时的输出帧率选择 30 或 60。
/// 手动 30 / 60 优先；未知存档值按自动处理，返回值始终为正。
enum NiuMapCadence {
    static func milliseconds(speedKmh: Double?) -> Int {
        guard let speedKmh, speedKmh.isFinite, speedKmh > 0, speedKmh <= 30 else { return 500 }
        if speedKmh <= 10 { return 170 }
        if speedKmh <= 20 { return 200 }
        if speedKmh <= 25 { return 250 }
        return 320
    }

    static func retryDelay(attempt: Int) -> TimeInterval {
        Double(500 << min(4, max(0, attempt))) / 1000
    }
}

enum NiuSourceFrameRateResolver {
    static func resolvedSourceFPS(sourceRaw: Int, outputRaw: Int) -> Int {
        switch sourceRaw {
        case 30: return 30
        case 60: return 60
        default: return outputRaw > 0 && outputRaw <= 30 ? 30 : 60
        }
    }
}

/// 只改写输出码流 SPS 的 level_idc（兼容性声明），不改变编码器或仪表硬件能力。
/// `level == nil` 时原样返回，保留 VideoToolbox 的原始 SPS。
enum NiuSPSLevelEditor {
    static func patchingLevel(_ accessUnit: Data, level: UInt8?) -> Data {
        prepare(accessUnit, level: level, separateParameterSets: false)[0]
    }

    /// Preserve Annex-B prefixes and all non-parameter NAL units, including SEI and extra slices.
    static func prepare(_ accessUnit: Data, level: UInt8?, separateParameterSets: Bool) -> [Data] {
        guard level != nil || separateParameterSets else { return [accessUnit] }
        var bytes = [UInt8](accessUnit)
        var starts: [(offset: Int, length: Int)] = []
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0 {
                if bytes[index + 2] == 1 {
                    starts.append((index, 3)); index += 3; continue
                }
                if index + 3 < bytes.count, bytes[index + 2] == 0, bytes[index + 3] == 1 {
                    starts.append((index, 4)); index += 4; continue
                }
            }
            index += 1
        }
        guard let first = starts.first, bytes.prefix(first.offset).allSatisfy({ $0 == 0 }) else {
            return [accessUnit]
        }
        var changed = false
        var hasSPS = false, hasPPS = false, hasIDR = false
        for (unitIndex, start) in starts.enumerated() {
            let begin = start.offset + start.length
            let end = unitIndex + 1 < starts.count ? starts[unitIndex + 1].offset : bytes.count
            guard end > begin else { return [accessUnit] }
            let type = bytes[begin] & 0x1f
            hasSPS = hasSPS || type == 7
            hasPPS = hasPPS || type == 8
            hasIDR = hasIDR || type == 5
            guard let level, end - begin >= 4, type == 7 else { continue }
            let levelIndex = begin + 3
            if bytes[levelIndex] != level {
                bytes[levelIndex] = level
                changed = true
            }
        }
        guard separateParameterSets, hasSPS, hasPPS, hasIDR else {
            return [changed ? Data(bytes) : accessUnit]
        }
        var config = Data(), picture = Data()
        for (index, start) in starts.enumerated() {
            let type = bytes[start.offset + start.length] & 0x1f
            let end = index + 1 < starts.count ? starts[index + 1].offset : bytes.count
            let range = (index == 0 ? 0 : start.offset)..<end
            if type == 7 || type == 8 { config.append(contentsOf: bytes[range]) }
            else { picture.append(contentsOf: bytes[range]) }
        }
        return [config, picture]
    }
}

enum NiuPacketBuilder {
    static let maximumFragment = 4096
    /// 时间戳＋倒计数格式的单个 H.264 访问单元上限（2 MiB）。
    static let maximumAccessUnit = 2 * 1024 * 1024
    /// 时间戳＋倒计时的分片序号按 255 循环（零基）。
    static let chunkIndexModulus = 255

    /// 标准分片：`5A A5 | u16BE(13+fragment+3) | 03 05 | 6B 保留 |
    /// u24BE(整帧长度) | u16BE(倒计数分片号) | chunk | u16BE 校验 | 96`。
    /// `checksum` 为 true 时写 CRC16，否则写兼容的 `00 00`。
    static func standardPackets(for accessUnit: Data, checksum: Bool) -> [Data] {
        guard !accessUnit.isEmpty, accessUnit.count <= 0xFF_FFFF else { return [] }
        let count = (accessUnit.count + maximumFragment - 1) / maximumFragment
        let base = accessUnit.startIndex
        var result: [Data] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let start = base + index * maximumFragment
            let end = min(start + maximumFragment, accessUnit.endIndex)
            let fragmentLength = end - start
            let wireLength = 13 + fragmentLength + 3
            var packet = Data(capacity: 4 + wireLength)
            packet.append(contentsOf: [0x5a, 0xa5])
            appendUInt16(wireLength, to: &packet)
            packet.append(contentsOf: [0x03, 0x05])
            packet.append(contentsOf: [0, 0, 0, 0, 0, 0])
            appendUInt24(accessUnit.count, to: &packet)
            appendUInt16(count - 1 - index, to: &packet)
            packet.append(accessUnit[start..<end])
            let sum = checksum ? crc16(packet) : 0
            appendUInt16(Int(sum), to: &packet)
            packet.append(0x96)
            result.append(packet)
        }
        return result
    }

    /// 时间戳＋字节偏移分片：`5A A5 | u16BE(chunk+16) | 03 05 | u32BE(毫秒时间戳) |
    /// 4C | u32BE(整帧长度) | u32BE(偏移) | chunk | 96`，无 CRC、无倒计数。
    static func timestampOffsetPackets(for accessUnit: Data, timestampMilliseconds: UInt64) -> [Data] {
        guard !accessUnit.isEmpty, accessUnit.count <= Int(UInt32.max) else { return [] }
        let count = (accessUnit.count + maximumFragment - 1) / maximumFragment
        let base = accessUnit.startIndex
        let timestamp = UInt32(truncatingIfNeeded: timestampMilliseconds)
        let fullLength = UInt32(truncatingIfNeeded: accessUnit.count)
        var result: [Data] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let offset = index * maximumFragment
            let start = base + offset
            let end = min(start + maximumFragment, accessUnit.endIndex)
            let chunkLength = end - start
            let wireLength = 16 + chunkLength
            var packet = Data(capacity: 4 + wireLength)
            packet.append(contentsOf: [0x5a, 0xa5])
            appendUInt16(wireLength, to: &packet)
            packet.append(contentsOf: [0x03, 0x05])
            appendUInt32(timestamp, to: &packet)
            packet.append(0x4c)
            appendUInt32(fullLength, to: &packet)
            appendUInt32(UInt32(truncatingIfNeeded: offset), to: &packet)
            packet.append(accessUnit[start..<end])
            packet.append(0x96)
            result.append(packet)
        }
        return result
    }

    /// 时间戳＋倒计数分片（2026 U3 参考格式）：
    /// `5A A5 | u16BE(chunk+16) | 03 05 | u8(分片号 % 255) | u32BE(Unix 秒) |
    /// u32BE(整帧长度) | u16BE(剩余分片数) | chunk | u16BE(CRC16) | 96`。
    /// 同一访问单元的所有分片共用同一个 32 位 Unix 秒时间戳；CRC16 始终存在。
    static func timestampCountdownPackets(for accessUnit: Data, timestampSeconds: UInt64) -> [Data] {
        guard !accessUnit.isEmpty, accessUnit.count <= maximumAccessUnit else { return [] }
        let count = (accessUnit.count + maximumFragment - 1) / maximumFragment
        let base = accessUnit.startIndex
        let timestamp = UInt32(truncatingIfNeeded: timestampSeconds)
        let fullLength = UInt32(accessUnit.count)
        var result: [Data] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let start = base + index * maximumFragment
            let end = min(start + maximumFragment, accessUnit.endIndex)
            let chunkLength = end - start
            let wireLength = 16 + chunkLength
            var packet = Data(capacity: 4 + wireLength)
            packet.append(contentsOf: [0x5a, 0xa5])
            appendUInt16(wireLength, to: &packet)
            packet.append(contentsOf: [0x03, 0x05])
            packet.append(UInt8(index % chunkIndexModulus))
            appendUInt32(timestamp, to: &packet)
            appendUInt32(fullLength, to: &packet)
            appendUInt16(count - 1 - index, to: &packet)
            packet.append(accessUnit[start..<end])
            appendUInt16(Int(crc16(packet)), to: &packet)
            packet.append(0x96)
            result.append(packet)
        }
        return result
    }

    /// CRC16：初值 0xFFFF，低位优先，多项式 0xE32A，无最终异或。
    static func crc16(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xE32A : crc >> 1
            }
        }
        return crc
    }

    private static func appendUInt16(_ value: Int, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    private static func appendUInt24(_ value: Int, to data: inout Data) {
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }
}

/// 周期心跳发送间隔（秒）。iOS 默认关闭心跳，但保存的间隔默认 3 秒。
enum NiuHeartbeatInterval: Int, CaseIterable, Sendable, Codable {
    case second1 = 1
    case second2 = 2
    case second3 = 3
    case second5 = 5

    var title: String {
        self == .second3 ? CWL("3 秒（默认）") : CWL("{1} 秒", [String(describing: (rawValue))])
    }
    var seconds: TimeInterval { TimeInterval(rawValue) }
}

/// 心跳超时检测；关闭时不做超时断开。10 秒是 2026 U3 试配默认。
enum NiuHeartbeatTimeout: Int, CaseIterable, Sendable, Codable {
    case off = 0
    case second10 = 10
    case second15 = 15
    case second30 = 30

    var title: String {
        self == .off ? CWL("关闭（默认）") : CWL("{1} 秒", [String(describing: (rawValue))])
    }
    var seconds: TimeInterval { TimeInterval(rawValue) }
}

/// NX 风速 Pro 2026 直连会话的启动策略。独立保存；旧存档缺失时按兼容启动处理。
enum NiuNXDirectStartupPolicy: String, CaseIterable, Equatable, Sendable {
    case compatible = "compatible"
    case strict = "strict"

    var title: String {
        self == .compatible ? CWL("兼容启动（默认）") : CWL("严格确认")
    }

    var summary: String {
        switch self {
        case .compatible:
            return CWL("兼容启动：05/09 → 350 ms → 05/07，不等 06/07 即放行首帧；明确有效拒绝仍停发；首帧后每 2 秒发送心跳，30 秒无有效回包断开")
        case .strict:
            return CWL("严格确认：只发 05/07，收到有效 06/07 后才放行首帧；首帧后每 2 秒发送心跳，30 秒无有效回包断开")
        }
    }
}

/// 仪表互通的五个独立存档项。与分辨率、帧率、分片格式等互不影响；
/// 旧用户默认全部关闭（心跳间隔仍保存默认 3 秒）。
/// Instrument Wi-Fi preferences never inherit hotspot or P2P defaults.
struct NiuDashboardInterop: Codable, Sendable, Equatable {
    var strictStart = false
    var periodicHeartbeat = false
    var heartbeatInterval: NiuHeartbeatInterval = .second3
    var heartbeatTimeout: NiuHeartbeatTimeout = .off
    var idleHeartbeatCompat = false
    var responseLogging = false
    var crc16 = false
    var compatibility = false

    var effective: Self {
        compatibility ? Self(responseLogging: responseLogging) : self
    }
}

struct NiuTransportSettings: Equatable, Sendable {
    var dashboard = NiuDashboardInterop()
    var strictStart = false
    var periodicHeartbeat = false
    var heartbeatInterval: NiuHeartbeatInterval = .second3
    var heartbeatTimeout: NiuHeartbeatTimeout = .off
    var responseLogging = false
    /// 独立兼容策略：默认关闭，不改变周期心跳/间隔/超时；开启后覆盖为写空闲 3 秒心跳 + 读空闲 10 秒有效回应超时。
    var idleHeartbeatCompat = false
    /// 仅 NX 风速 Pro 2026 直连会话使用的启动策略；默认兼容启动，不影响其他车型或普通模式的保存项。
    var nxDirectStartupPolicy: NiuNXDirectStartupPolicy = .compatible
    /// 仅会话适配副本使用的空闲写阈值覆盖（NX 兼容启动为 2 秒），不写入存档。
    var idleHeartbeatWriteIntervalOverride: TimeInterval?
    /// 仅手机热点会话副本：心跳改为写空闲 ~3 秒补发，读端看门狗仍用配置超时。
    var phoneHotspotIdleHeartbeat = false

    static let strictStartKey = "niuVideo.strictStart"
    static let periodicHeartbeatKey = "niuVideo.periodicHeartbeat"
    static let heartbeatIntervalKey = "niuVideo.heartbeatInterval"
    static let heartbeatTimeoutKey = "niuVideo.heartbeatTimeout"
    static let responseLoggingKey = "niuVideo.responseLogging"
    static let idleHeartbeatCompatKey = "niuVideo.idleHeartbeatCompat"
    static let nxDirectStartupPolicyKey = "niuVideo.nxDirectStartupPolicy"
    static let keys = [strictStartKey, periodicHeartbeatKey, heartbeatIntervalKey,
                       heartbeatTimeoutKey, responseLoggingKey, idleHeartbeatCompatKey,
                       nxDirectStartupPolicyKey, dashboardKey]
    static let dashboardKey = "niuVideo.dashboardInterop"
    /// NX Pro 旧存档一次性迁移标记；不属于互通开关本身，单独存档。
    static let nxProDefaultsMigrationKey = "niuVideo.nxProTransportDefaults.v5"
    /// v7: NX Pro 恢复时间戳＋倒计数（独立 SPS/PPS），countdown 标准格式实车黑屏。
    static let nxProFormatMigrationKey = "niuVideo.nxProFormatDefaults.v7"
    /// v8: 无条件一次性迁移到 NX Pro 预设 + SPS 2.2（v7 日志存档是 1280×520/60FPS，迁移未触发）。
    static let nxProV8MigrationKey = "niuVideo.nxProDefaults.v8"
    /// v9: 合并上游 1.2.1 后无条件一次性恢复 NX Pro 实车调校（上游把 NX Pro 改为
    /// 手机热点 800×336/60 FPS/严格开/回包关，本 fork 不采用）；只由迁移本身写标记，
    /// save() 不自动写，避免上游旧存档迁移的 save() 抢先标记导致 v9 不触发。
    static let nxProV9MigrationKey = "niuVideo.nxProDefaults.v9upstream121"
    /// v10: v8 实车（SPS 2.2 改写）仪表零回包、TCP 写入 3 秒超时不消费，比 v6
    /// （SPS 自动/3.1，仪表回包收 1019 帧仅黑屏）退步。恢复 SPS 自动 + 码率降
    /// 1 Mbps（官方抓包约 0.8 Mbps）；只由迁移本身写标记。
    static let nxProV10MigrationKey = "niuVideo.nxProDefaults.v10"
    /// v11: v10 实车自动刷新每约 3 秒请求关键帧并重建编码器（135 次、IDR 最大
    /// 104KB），仪表零回包不出画。单变量关自动刷新，其余 v10 参数不动；
    /// 只由迁移本身写标记，之后手动改动保留。
    static let nxProV11MigrationKey = "niuVideo.nxProDefaults.v11"
    /// v12: v11 实车日志会话设置 heartbeat=false responseLogging=false。根因是
    /// applyNXProDefaults 只写顶层互通项，仪表 Wi-Fi 会话 adapted() 实际读
    /// dashboard 旧存档（false）覆盖。无条件一次性迁移强制顶层+dashboard
    /// 心跳/回包开，只由迁移本身写标记，之后手动改动保留。
    static let nxProV12MigrationKey = "niuVideo.nxProDefaults.v12"
    /// v13: v12 实车心跳/回包已开、仪表回包收帧仍黑屏；设置截图分片校验
    /// 为 0000（旧兼容写法），dashboard.crc16 旧存档 false 从未被迁移强制，
    /// CRC16 是倒计数默认校验且 NX Pro 从未实测。单变量强制 CRC16。
    static let nxProV13MigrationKey = "niuVideo.nxProDefaults.v13"
    /// v15: 改走上游已验证整套（兼容 Wi-Fi/800×336/60 FPS/6 Mbps/
    /// 时间戳＋倒计数/CRC16/严格等 06/07 后分发 SPS/PPS），无条件一次性迁移。
    static let nxProV15MigrationKey = "niuVideo.nxProDefaults.v15upstream"
    /// v16: v15 实车兼容模式已出画，但约 30–90 秒后仪表停收（写超时）、热点掉线，
    /// 重启又报未确认热点状态。降负载（30 FPS/源30/2 Mbps、关自动刷新、GOP 2 秒）
    /// 并强制兼容路径，协议整套（800×336/时间戳倒计数/CRC16/严格 06/07）不变。
    static let nxProV16MigrationKey = "niuVideo.nxProDefaults.v16stable"

    /// NX Pro 2025 预设互通默认：关严格启动确认、开 3 秒周期心跳、关超时、开回包日志。
    /// 旧版预设默认（严格开/心跳关/回包关）已存档的用户靠一次性迁移套用；
    /// 迁移后用户再手动改动不会被覆盖。
    mutating func applyNXProDefaults() {
        // v15 上游已验证整套：严格等 06/07、主动心跳关（被动监测）、
        // 超时 15 秒、回包日志开（仅日志不影响线上协议，实车诊断需要）。
        strictStart = true
        periodicHeartbeat = false
        heartbeatInterval = .second3
        heartbeatTimeout = .second15
        responseLogging = true
        idleHeartbeatCompat = false
        // 仪表 Wi-Fi 会话 adapted() 读 dashboard，同步写防旧存档覆盖。
        dashboard.strictStart = true
        dashboard.periodicHeartbeat = false
        dashboard.heartbeatInterval = .second3
        dashboard.heartbeatTimeout = .second15
        dashboard.idleHeartbeatCompat = false
        dashboard.responseLogging = true
        dashboard.crc16 = true
        dashboard.compatibility = false
    }

    /// 实际空闲写阈值：NX 兼容启动覆盖为 2 秒，普通空闲兼容保持 3 秒。
    var idleHeartbeatWriteInterval: TimeInterval {
        idleHeartbeatWriteIntervalOverride ?? NiuHeartbeatState.idleWriteInterval
    }

    static func load(defaults: UserDefaults = .standard) -> NiuTransportSettings {
        var settings = NiuTransportSettings()
        if let data = defaults.data(forKey: dashboardKey),
           let saved = try? JSONDecoder().decode(NiuDashboardInterop.self, from: data) {
            settings.dashboard = saved
        }
        if defaults.object(forKey: strictStartKey) != nil {
            settings.strictStart = defaults.bool(forKey: strictStartKey)
        }
        if defaults.object(forKey: periodicHeartbeatKey) != nil {
            settings.periodicHeartbeat = defaults.bool(forKey: periodicHeartbeatKey)
        }
        if defaults.object(forKey: heartbeatIntervalKey) != nil,
           let interval = NiuHeartbeatInterval(rawValue: defaults.integer(forKey: heartbeatIntervalKey)) {
            settings.heartbeatInterval = interval
        }
        if defaults.object(forKey: heartbeatTimeoutKey) != nil,
           let timeout = NiuHeartbeatTimeout(rawValue: defaults.integer(forKey: heartbeatTimeoutKey)) {
            settings.heartbeatTimeout = timeout
        }
        if defaults.object(forKey: responseLoggingKey) != nil {
            settings.responseLogging = defaults.bool(forKey: responseLoggingKey)
        }
        if defaults.object(forKey: idleHeartbeatCompatKey) != nil {
            settings.idleHeartbeatCompat = defaults.bool(forKey: idleHeartbeatCompatKey)
        }
        if let raw = defaults.string(forKey: nxDirectStartupPolicyKey),
           let policy = NiuNXDirectStartupPolicy(rawValue: raw) {
            settings.nxDirectStartupPolicy = policy
        }
        return settings
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(dashboard), forKey: Self.dashboardKey)
        defaults.set(strictStart, forKey: Self.strictStartKey)
        defaults.set(periodicHeartbeat, forKey: Self.periodicHeartbeatKey)
        defaults.set(heartbeatInterval.rawValue, forKey: Self.heartbeatIntervalKey)
        defaults.set(heartbeatTimeout.rawValue, forKey: Self.heartbeatTimeoutKey)
        defaults.set(responseLogging, forKey: Self.responseLoggingKey)
        defaults.set(idleHeartbeatCompat, forKey: Self.idleHeartbeatCompatKey)
        defaults.set(nxDirectStartupPolicy.rawValue, forKey: Self.nxDirectStartupPolicyKey)
    }

    /// 只有要求直连 P2P 的车型（如 NX 风速 Pro 2026）在直连会话中套用 NX 直连策略；
    /// 普通车型的直连会话及其他连接方式保持用户设置。
    static func usesNXDirectP2PProfile(for linkMode: NiuWifiLinkMode,
                                       model: NiuModelIdentity?) -> Bool {
        linkMode == .wifiDirectP2P && model?.requiresDirectP2P == true
    }

    /// 纯值适配：返回会话临时副本，不修改调用者保存的原始设置。
    /// 手机热点保持严格确认。
    /// P2P 兼容连接（NX 风速 Pro / NX Hyper 新预设默认，其它车型可显式开启）
    /// 所有直连会话首帧后每 2 秒发心跳。兼容连接沿用旧 05/09→350ms→05/07 不等 ACK 的兼容链；
    /// 关闭兼容后恢复原 P2P 策略（含 NX 直连时间戳＋倒计数＋CRC16）。
    func adapted(for linkMode: NiuWifiLinkMode,
                 model: NiuModelIdentity?,
                 p2pCompatibility: Bool = false, fxDashboardStrict: Bool = false,
                 dashboardAP: Bool = false) -> NiuTransportSettings {
        if linkMode == .instrumentWiFi {
            var copy = self
            let dashboard = self.dashboard.effective
            copy.strictStart = dashboardAP || dashboard.strictStart
            // Active dashboard AP sessions need beats even during continuous video.
            // Never persist these overrides into ordinary dashboard Wi-Fi.
            copy.periodicHeartbeat = dashboardAP || dashboard.periodicHeartbeat
            copy.heartbeatInterval = dashboardAP ? .second3 : dashboard.heartbeatInterval
            copy.idleHeartbeatCompat = !dashboardAP && dashboard.idleHeartbeatCompat
            copy.responseLogging = dashboard.responseLogging
            copy.phoneHotspotIdleHeartbeat = false
            copy.idleHeartbeatWriteIntervalOverride = nil
            copy.heartbeatTimeout = dashboard.heartbeatTimeout
            return copy
        }
        if linkMode == .phoneHotspot {
            // 手机热点必须先收到有效 06/07 再发视频；只覆盖本会话副本，
            // 不改保存的 strictStart，也不改动用户的心跳超时/日志设置。
            var copy = self
            copy.strictStart = true
            copy.phoneHotspotIdleHeartbeat = copy.periodicHeartbeat
            copy.idleHeartbeatCompat = copy.periodicHeartbeat
            copy.idleHeartbeatWriteIntervalOverride = 3
            return copy
        }
        guard linkMode == .wifiDirectP2P else { return self }
        var copy = self
        if p2pCompatibility {
            copy.strictStart = false
        } else if Self.usesNXDirectP2PProfile(for: linkMode, model: model) {
            copy.strictStart = nxDirectStartupPolicy == .strict
        }
        copy.periodicHeartbeat = true
        copy.idleHeartbeatCompat = false
        copy.idleHeartbeatWriteIntervalOverride = nil
        copy.heartbeatInterval = .second2
        copy.heartbeatTimeout = .second30
        return copy
    }
}

/// 仪表回包的纯解码结果。只描述帧本身；不读写 socket、不读系统时间。
enum NiuResponseFrameKind: Equatable, Sendable {
    /// 06 07、序号 0、有效 CRC、payload 恰好 1 字节且为 0：导航启动成功。
    case startAcknowledged
    /// 06 07、序号 0、payload 恰好 1 字节但状态非 0：仪表拒绝。
    case refusal(status: UInt8)
    /// 06 08、序号 0、有效 CRC、payload 恰好 1 字节且为 0：结束通知已确认。
    case stopAcknowledged
    /// 06 08、序号 0、有效 CRC、payload 恰好 1 字节但状态非 0：结束被拒绝。
    case stopRefusal(status: UInt8)
    /// 06 09 心跳；只接受总长 14 字节、序号 0 的简化回包（校验可能沿用请求值）。
    case heartbeat
    /// 05 09、序号 0、payload 00 00 00 01：仪表回显握手（只用于存活性，不是 ACK）。
    case handshakeEcho
    case ignored(type: UInt8, subtype: UInt8)
    case malformedShape
    case invalidChecksum(type: UInt8, subtype: UInt8)

    var isStartAcknowledged: Bool { self == .startAcknowledged }
    var isStopAcknowledged: Bool { self == .stopAcknowledged }
    var isRefusal: Bool { if case .refusal = self { return true }; return false }
    var isHeartbeat: Bool { self == .heartbeat }
    /// 有效心跳、成功 ACK，以及 05/09 握手回显都说明仪表仍在线；回显只用于存活性，
    /// 绝不作为导航启动 ACK。
    var isLiveResponse: Bool { isStartAcknowledged || isHeartbeat || self == .handshakeEcho }
}

/// 回包日志用元数据：只有类型/序号/长度/CRC/状态，绝不包含 payload 内容或凭据。
struct NiuResponseFrameMetadata: Equatable, Sendable {
    let type: UInt8
    let subtype: UInt8
    let sequence: UInt8
    let payloadLength: Int
    let totalLength: Int
    let checksumValid: Bool
    let status: UInt8?

    /// 例如 `回包 06/07 seq 0 · 7 B · CRC 有效 · 状态 0`。
    var summary: String {
        var parts = [String(format: CWL("回包 %02X/%02X seq %02X"), Int(type), Int(subtype), Int(sequence)),
                     CWL("{1} B", [String(totalLength)]),
                     checksumValid ? CWL("CRC 有效") : CWL("CRC 无效")]
        if let status { parts.append(CWL("状态 {1}", [String(status)])) }
        return parts.joined(separator: " · ")
    }
}

/// 仪表回包解码。完整帧（含 `5A A5` 与长度字段）作为输入，先校验形状和尾部，
/// 再校验 CRC；唯一例外是 14 字节的 06/09 序号 0 厂商心跳（校验可能是请求值）。
enum NiuResponseFrameDecoder {
    static let vendorHeartbeatTotalLength = 14
    /// 06/07 导航启动 ACK 的等待上限（单调时钟秒）。
    static let acknowledgementDeadline: TimeInterval = 10

    static func decode(_ frame: Data, phoneHotspot: Bool = false) -> NiuResponseFrameKind {
        let bytes = [UInt8](frame)
        guard bytes.count >= (phoneHotspot ? 9 : 10), bytes[0] == 0x5a, bytes[1] == 0xa5 else { return .malformedShape }
        let declared = Int(bytes[2]) << 8 | Int(bytes[3])
        guard declared == bytes.count - 4, declared >= 6 || (phoneHotspot && bytes[4] == 6 && (bytes[5] == 7 || bytes[5] == 9)) else { return .malformedShape }
        guard bytes[bytes.count - 1] == 0x96 else { return .malformedShape }
        let type = bytes[4], subtype = bytes[5], sequence: UInt8 = declared == 5 ? 0 : bytes[6]
        let payloadEnd = bytes.count - 3
        let checksumOffset = payloadEnd
        let checksum = UInt16(bytes[checksumOffset]) << 8 | UInt16(bytes[checksumOffset + 1])
        let computed = NiuPacketBuilder.crc16(frame.prefix(checksumOffset))
        let checksumValid = checksum == computed
        // 厂商心跳只允许这一种窄形状例外：总长 14、06/09、序号 0。
        if bytes.count == vendorHeartbeatTotalLength, type == 0x06, subtype == 0x09, sequence == 0 {
            return .heartbeat
        }
        guard checksumValid else { return .invalidChecksum(type: type, subtype: subtype) }
        switch (type, subtype) {
        case (0x06, 0x07) where sequence == 0 || phoneHotspot:
            if phoneHotspot && declared <= 6 { return .startAcknowledged }
            guard payloadEnd - 7 == 1 else { return .malformedShape }
            let status = bytes[7]
            return status == 0 ? .startAcknowledged : .refusal(status: status)
        case (0x06, 0x08) where sequence == 0:
            guard payloadEnd - 7 == 1 else { return .malformedShape }
            let status = bytes[7]
            return status == 0 ? .stopAcknowledged : .stopRefusal(status: status)
        case (0x06, 0x09):
            if phoneHotspot { return .heartbeat }
            return .ignored(type: type, subtype: subtype)
        case (0x05, 0x09) where sequence == 0:
            let payload = bytes[7..<payloadEnd]
            guard payload.count == 4, payload.elementsEqual([0x00, 0x00, 0x00, 0x01]) else {
                return .ignored(type: type, subtype: subtype)
            }
            return .handshakeEcho
        default:
            return .ignored(type: type, subtype: subtype)
        }
    }

    static func metadata(_ frame: Data) -> NiuResponseFrameMetadata? {
        let bytes = [UInt8](frame)
        guard bytes.count >= 10, bytes[0] == 0x5a, bytes[1] == 0xa5 else { return nil }
        let declared = Int(bytes[2]) << 8 | Int(bytes[3])
        guard declared == bytes.count - 4, declared >= 6 else { return nil }
        let checksumOffset = bytes.count - 3
        let checksum = UInt16(bytes[checksumOffset]) << 8 | UInt16(bytes[checksumOffset + 1])
        let status: UInt8? = bytes[4] == 0x06 && (bytes[5] == 0x07 || bytes[5] == 0x08)
            && bytes.count - 3 - 7 == 1 ? bytes[7] : nil
        return NiuResponseFrameMetadata(type: bytes[4], subtype: bytes[5], sequence: bytes[6],
                                        payloadLength: bytes.count - 3 - 7,
                                        totalLength: bytes.count,
                                        checksumValid: checksum == NiuPacketBuilder.crc16(frame.prefix(checksumOffset)),
                                        status: status)
    }
}

/// 脱敏回包分类：只含类别、类型/子类型、序号、长度、状态和已收字节数，
/// 绝不携带 SSID、SN、密钥、原包或 payload 内容。
enum NiuResponseLogCategory: Equatable, Hashable, Sendable {
    case noData
    case incompleteFrame(receivedBytes: Int)
    case lengthMismatch
    case checksumMismatch(type: UInt8, subtype: UInt8)
    case sequenceMismatch(type: UInt8, subtype: UInt8)
    case heartbeatOnly
    case explicitRefusal(status: UInt8)
    case validConfirmation
    case stopConfirmed
    case stopRefusal(status: UInt8)
    case handshakeEcho
    case ignored(type: UInt8, subtype: UInt8)

    var label: String {
        switch self {
        case .noData:
            return CWL("无数据")
        case .incompleteFrame(let received):
            return CWL("帧不完整（已收 {1} 字节）", [String(received)])
        case .lengthMismatch:
            return CWL("长度/帧形不符")
        case .checksumMismatch(let type, let subtype):
            return String(format: CWL("校验不符 %02X/%02X"), Int(type), Int(subtype))
        case .sequenceMismatch(let type, let subtype):
            return String(format: CWL("序号不符 %02X/%02X"), Int(type), Int(subtype))
        case .heartbeatOnly:
            return CWL("仅心跳 06/09")
        case .explicitRefusal(let status):
            return status == 9
                ? CWL("明确拒绝/占用（状态 9，非 TCP 05/09 心跳）")
                : CWL("明确拒绝（状态 {1}）", [String(status)])
        case .validConfirmation:
            return CWL("有效确认 06/07 状态 0")
        case .stopConfirmed:
            return CWL("有效结束确认 06/08 状态 0")
        case .stopRefusal(let status):
            return CWL("结束被拒绝 06/08 状态 {1}", [String(status)])
        case .handshakeEcho:
            return CWL("05/09 握手回显")
        case .ignored(let type, let subtype):
            return String(format: CWL("未识别回包 %02X/%02X"), Int(type), Int(subtype))
        }
    }
}

enum NiuResponseFrameLogClassifier {
    static func classify(_ kind: NiuResponseFrameKind, frame: Data) -> NiuResponseLogCategory {
        let bytes = [UInt8](frame)
        switch kind {
        case .startAcknowledged: return .validConfirmation
        case .refusal(let status): return .explicitRefusal(status: status)
        case .stopAcknowledged: return .stopConfirmed
        case .stopRefusal(let status): return .stopRefusal(status: status)
        case .heartbeat: return .heartbeatOnly
        case .handshakeEcho: return .handshakeEcho
        case .malformedShape: return .lengthMismatch
        case .invalidChecksum(let type, let subtype):
            return .checksumMismatch(type: type, subtype: subtype)
        case .ignored(let type, let subtype):
            let sequence = bytes.count >= 7 ? bytes[6] : nil
            if let sequence, sequence != 0,
               (type == 0x06 && (subtype == 0x07 || subtype == 0x08 || subtype == 0x09)) {
                return .sequenceMismatch(type: type, subtype: subtype)
            }
            return .ignored(type: type, subtype: subtype)
        }
    }

    static func classifyReadFailure(bytesReceived: Int) -> NiuResponseLogCategory {
        bytesReceived == 0 ? .noData : .incompleteFrame(receivedBytes: bytesReceived)
    }
}

/// 回包日志聚合：首次出现重要分类立即记录，其余按间隔汇总，避免逐包刷屏。
struct NiuResponseLogTracker: Equatable, Sendable {
    static let summaryInterval: TimeInterval = 5

    private(set) var counts: [NiuResponseLogCategory: Int] = [:]
    private var pendingCount = 0
    private var lastSummaryAt: TimeInterval?

    var totalCount: Int { counts.values.reduce(0, +) }
    var hasOnlyHeartbeat: Bool {
        !counts.isEmpty && counts.keys.allSatisfy {
            if case .heartbeatOnly = $0 { return true }
            return false
        }
    }

    mutating func record(_ category: NiuResponseLogCategory, detail: String? = nil,
                         at now: TimeInterval) -> String? {
        counts[category, default: 0] += 1
        pendingCount += 1
        let first = counts[category] == 1
        let significant: Bool
        switch category {
        case .validConfirmation, .stopConfirmed, .stopRefusal, .explicitRefusal,
             .lengthMismatch, .checksumMismatch, .sequenceMismatch, .incompleteFrame, .noData:
            significant = true
        default:
            significant = false
        }
        if first && significant {
            pendingCount = 0
            lastSummaryAt = now
            let suffix = detail.map { " · \($0)" } ?? ""
            return CWL("小牛回包分类：{1}{2} · {3}", [String(describing: (category.label)), String(describing: (suffix)), String(describing: (summary(at: now)))])
        }
        if lastSummaryAt == nil { lastSummaryAt = now }
        if let last = lastSummaryAt, now >= last, now - last >= Self.summaryInterval {
            pendingCount = 0
            lastSummaryAt = now
            return CWL("小牛回包统计（每 {1} 秒汇总）：{2}", [String(describing: (Int(Self.summaryInterval))), String(describing: (summary(at: now)))])
        }
        return nil
    }

    mutating func flush(at now: TimeInterval) -> String? {
        guard pendingCount > 0 || counts.isEmpty else { return nil }
        pendingCount = 0
        lastSummaryAt = now
        return CWL("小牛回包汇总：{1}", [String(describing: (summary(at: now)))])
    }

    func summary(at now: TimeInterval) -> String {
        guard !counts.isEmpty else { return NiuResponseLogCategory.noData.label }
        let parts = counts.map { (key, value) in "\(key.label) ×\(value)" }.sorted()
        return parts.joined(separator: " · ")
    }
}

/// 严格导航启动确认的纯状态机。调用方注入单调时间，测试完全确定。
struct NiuStartAcknowledgementGate: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case inactive
        case waiting
        case acknowledged
        case refused(UInt8)
        case timedOut
        case cancelled
    }

    private(set) var isEnabled = false
    private(set) var begunAt: TimeInterval?
    private(set) var acknowledged = false
    private(set) var refusedStatus: UInt8?
    private(set) var cancelled = false

    init(isEnabled: Bool = false) { self.isEnabled = isEnabled }

    /// 每个新 TCP 连接调用一次；strict 关闭时立即视为可发送。
    mutating func begin(at now: TimeInterval, enabled: Bool) {
        isEnabled = enabled
        begunAt = now
        acknowledged = false
        refusedStatus = nil
        cancelled = false
    }

    /// 手机热点双启动期间，第二次明确拒绝仍须阻止首帧。其他模式沿用首次结果。
    /// 其他回包、CRC 错误、迟到的 ACK 和未知负载都不改变状态。
    mutating func record(_ response: NiuResponseFrameKind, at now: TimeInterval,
                         deadline: TimeInterval = NiuResponseFrameDecoder.acknowledgementDeadline,
                         honorRepeatRefusal: Bool = false) {
        guard !cancelled, !acknowledged || honorRepeatRefusal, refusedStatus == nil else { return }
        guard let begunAt, now >= begunAt, now - begunAt < deadline else { return }
        switch response {
        case .startAcknowledged: acknowledged = true
        case .refusal(let status):
            acknowledged = false
            refusedStatus = status
        default: break
        }
    }

    /// 停止/深度刷新时调用；之后旧回包不能再改变状态。
    mutating func cancel() {
        cancelled = true
        acknowledged = false
        refusedStatus = nil
    }

    func outcome(at now: TimeInterval,
                 deadline: TimeInterval = NiuResponseFrameDecoder.acknowledgementDeadline) -> Outcome {
        if let status = refusedStatus { return .refused(status) }
        guard isEnabled else { return .inactive }
        if cancelled { return .cancelled }
        if acknowledged { return .acknowledged }
        guard let begunAt else { return .waiting }
        return now - begunAt >= deadline ? .timedOut : .waiting
    }

    /// 严格模式只有成功 ACK 后才允许发送视频；strict 关闭保持旧行为。
    func allowsVideo(at now: TimeInterval,
                     deadline: TimeInterval = NiuResponseFrameDecoder.acknowledgementDeadline) -> Bool {
        switch outcome(at: now, deadline: deadline) {
        case .inactive, .acknowledged: return true
        case .waiting, .refused, .timedOut, .cancelled: return false
        }
    }
}

/// 仪表拒绝导航启动：可能是通道被占用。明确拒绝即停止自动重试并提示先停止其它投屏；
/// 未知回包、心跳缺失或 TCP 成功都不属于占用或已显示。
enum NiuDashboardRefusal {
    static func message(status: UInt8) -> String {
        if status == 9 {
            return CWL("仪表明确拒绝导航启动（状态 9，占用/通道忙；不是 TCP 05/09 心跳），已停止自动重试且不会误报出画；请先停止其它投屏或蓝牙连接后手动重试。")
        }
        return CWL("仪表拒绝导航启动（状态 {1}），已停止自动重试；若提示通道占用，请先停止其它投屏或蓝牙连接，再手动重试。",
            [String(status)])
    }
}

/// 小牛 FX Pro 2025 的“关键帧合并发送（实验）”策略与持久化。
/// 默认关闭时保持原行为：时间戳＋倒计数下拆分 SPS/PPS 配置帧并在会话内去重。
/// 开启后仅批量改变同一访问单元的组装：每个 IDR 合并 SPS/PPS+IDR、跳过拆分与去重；
/// 不改变编码器档位、分辨率、帧率、SPS 等级、GOP、心跳或其他车型行为。
enum NiuKeyframeSendPolicy {
    static let mergeDefaultsKey = "niuVideo.fxPro2025.mergeKeyframeParameterSets"

    struct Plan: Equatable, Sendable {
        let mergesParameterSets: Bool
        let separateParameterSets: Bool
        let deduplicateParameterSets: Bool
    }

    static func isSupported(model: NiuModelIdentity?) -> Bool {
        model == .fxPro2025
    }

    static func plan(model: NiuModelIdentity?, format: NiuFragmentFormat,
                     mergeEnabled: Bool, phoneHotspot: Bool = false, dashboardAP: Bool = false) -> Plan {
        if dashboardAP && format == .timestampCountdown {
            return Plan(mergesParameterSets: false, separateParameterSets: true, deduplicateParameterSets: false)
        }
        let fx = isSupported(model: model)
        let sharedDefault = (phoneHotspot || model == .nxPro2025 || fx) && format == .timestampCountdown
        let merge = fx && (phoneHotspot || mergeEnabled)
        let separate = sharedDefault && !merge
        let deduplicate = sharedDefault && !merge && !phoneHotspot
        return Plan(mergesParameterSets: merge,
                    separateParameterSets: separate,
                    deduplicateParameterSets: deduplicate)
    }

    static func loadMergeEnabled(model: NiuModelIdentity?,
                                 defaults: UserDefaults = .standard) -> Bool {
        guard isSupported(model: model) else { return false }
        return defaults.bool(forKey: mergeDefaultsKey)
    }

    static func saveMergeEnabled(_ enabled: Bool, model: NiuModelIdentity?,
                                 defaults: UserDefaults = .standard) {
        guard isSupported(model: model) else { return }
        defaults.set(enabled, forKey: mergeDefaultsKey)
    }

    static func reset(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: mergeDefaultsKey)
    }
}

/// 每条 TCP 连接/每次刷新独立跟踪 FX Pro 已发送的解码配置。
/// 仅在调用方锁内调用，保证清空与判断/记录是原子操作。
struct NiuSentConfigurationTracker: Equatable, Sendable {
    private var last: Data?

    mutating func reset() { last = nil }

    /// 返回 true 表示本帧可跳过相同配置；首次、变更或清空后返回 false 并记录。
    mutating func shouldSkip(_ configuration: Data) -> Bool {
        if last == configuration { return true }
        last = configuration
        return false
    }
}

/// Per-connection/user-session evidence for the NIU TCP output. TCP connect,
/// first frame write, valid response and screen confirmation stay separate;
/// screen confirmation is always unknown because the protocol gives no proof.
struct NiuOutputRuntimeStatus: Equatable, Sendable {
    let connectedAt: TimeInterval?
    let tcpConnected: Bool
    let firstFrameWritten: Bool
    let lastValidResponseAt: TimeInterval?
    let heartbeatSummary: String

    /// No instrument display acknowledgement exists; never report screen success.
    var displayConfirmed: Bool { false }

    var homeLinkStatus: String {
        guard tcpConnected else { return CWL("仪表未连接") }
        guard firstFrameWritten else { return CWL("仪表已连接，等待首帧") }
        return lastValidResponseAt == nil
            ? CWL("首帧已发送，仪表显示待确认")
            : CWL("首帧已发送，仪表有回包，显示待确认")
    }

    func lastValidResponseAge(at now: TimeInterval) -> TimeInterval? {
        guard let last = lastValidResponseAt else { return nil }
        return max(0, now - last)
    }

    func summary(at now: TimeInterval) -> String {
        var parts = [tcpConnected ? CWL("TCP 已连接") : CWL("TCP 未连接")]
        parts.append(firstFrameWritten ? CWL("首帧已成功写入") : CWL("首帧尚未写入"))
        if let age = lastValidResponseAge(at: now) {
            parts.append(CWL("最近有效回复 {1} 秒前", [String(format: "%.1f", age)]))
        } else {
            parts.append(CWL("尚未收到有效回复"))
        }
        parts.append(displayConfirmed ? CWL("屏幕已确认") : CWL("屏幕显示待实车确认（未知）"))
        if !heartbeatSummary.isEmpty { parts.append(heartbeatSummary) }
        return parts.joined(separator: " · ")
    }
}

/// 按车型与连接模式隔离的实测参数快照。只含发送参数，不含 IP/SSID/密码/设备标识。
struct NiuWifiSnapshot: Equatable, Sendable {
    var width: Int
    var height: Int
    var frameRate: Int
    var quality: Int
    var bitrateLimit: Int
    var sourceFrameRate: Int
    var fragmentedWrite: Bool
    var fragmentDelayMs: Int
    var autoRefresh: Int
    var refreshAfterMotion: Bool
    var keyframeInterval: Int
    var spsLevel: Int
    var format: Int
    var checksum: Int
    var strictStart: Bool
    var periodicHeartbeat: Bool
    var heartbeatInterval: Int
    var heartbeatTimeout: Int
    var responseLogging: Bool
    /// 旧快照缺少此字段时按关闭处理，不改变原有周期心跳/超时配置。
    var idleHeartbeatCompat: Bool = false
    /// P2P 兼容连接开关；旧快照缺失时不改写当前车型/连接方式的显式设置。
    var p2pCompatibility: Bool? = nil
}

struct NiuBleSnapshot: Equatable, Sendable {
    var fields: [String: Int]
    var adaptive: Bool
    var adaptiveTransfer: Bool
    var hdNavigation: Bool = true
    var autoReconnect: Bool
    var skipSame: Bool
    var stretchVideo: Bool = true
    var aspectEnabled: Bool = true
    var aspectX: Int = 100
    var aspectY: Int = 100
}

enum NiuSnapshotError: Error, Equatable, Sendable {
    case wrongKind, wrongModel, wrongMode, wrongDevice, unsupportedVersion, corruptData, outOfRange
}

/// 快照编解码：版本、车型、模式与字段边界任一不符即拒绝，不静默回退。
enum NiuSnapshotCodec {
    static let version = 1
    static let bleFieldRanges: [String: ClosedRange<Int>] = [
        "width": 64...1024, "height": 64...1024, "limit": 1024...9216,
        "first": 1...100, "next": 1...100, "interval": 0...60000,
        "payload": 64...501, "group": 1...30
    ]

    /// Opaque, deterministic scope for a measured snapshot key. The raw device
    /// binding digest is never written into the snapshot or the defaults key.
    static func deviceScopeHash(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in trimmed.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        let hex = String(hash, radix: 16, uppercase: false)
        return String(repeating: "0", count: max(0, 16 - hex.count)) + hex
    }

    static func wifiKey(model: String, mode: String, deviceScope: String? = nil) -> String {
        let base = "niu.measured.wifi.v1.\(model).\(mode)"
        guard let scope = deviceScopeHash(deviceScope) else { return base }
        return base + ".d." + scope
    }

    static func bleKey(model: String, deviceScope: String? = nil) -> String {
        let base = "niu.measured.ble.v1.\(model)"
        guard let scope = deviceScopeHash(deviceScope) else { return base }
        return base + ".d." + scope
    }

    static func encodeWifi(_ snapshot: NiuWifiSnapshot, model: String, mode: String,
                           deviceScope: String? = nil) -> Data? {
        guard validateWifi(snapshot) else { return nil }
        var payload: [String: Any] = [
            "v": version, "kind": "wifi", "model": model, "mode": mode,
            "width": snapshot.width, "height": snapshot.height,
            "frameRate": snapshot.frameRate, "quality": snapshot.quality,
            "bitrateLimit": snapshot.bitrateLimit, "sourceFrameRate": snapshot.sourceFrameRate,
            "fragmentedWrite": snapshot.fragmentedWrite, "fragmentDelayMs": snapshot.fragmentDelayMs,
            "autoRefresh": snapshot.autoRefresh, "refreshAfterMotion": snapshot.refreshAfterMotion,
            "keyframeInterval": snapshot.keyframeInterval, "spsLevel": snapshot.spsLevel,
            "format": snapshot.format, "checksum": snapshot.checksum,
            "strictStart": snapshot.strictStart, "periodicHeartbeat": snapshot.periodicHeartbeat,
            "heartbeatInterval": snapshot.heartbeatInterval, "heartbeatTimeout": snapshot.heartbeatTimeout,
            "responseLogging": snapshot.responseLogging,
            "idleHeartbeatCompat": snapshot.idleHeartbeatCompat
        ]
        if let p2pCompatibility = snapshot.p2pCompatibility {
            payload["p2pCompatibility"] = p2pCompatibility
        }
        if let scope = deviceScopeHash(deviceScope) { payload["deviceScope"] = scope }
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    static func decodeWifi(_ data: Data, model: String, mode: String,
                           deviceScope: String? = nil) throws -> NiuWifiSnapshot {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NiuSnapshotError.corruptData
        }
        guard int(object["v"]) == version else { throw NiuSnapshotError.unsupportedVersion }
        guard string(object["kind"]) == "wifi" else { throw NiuSnapshotError.wrongKind }
        guard string(object["model"]) == model else { throw NiuSnapshotError.wrongModel }
        guard string(object["mode"]) == mode else { throw NiuSnapshotError.wrongMode }
        let expectedScope = deviceScopeHash(deviceScope)
        let storedScope = string(object["deviceScope"]).flatMap { $0.isEmpty ? nil : $0 }
        guard expectedScope == storedScope else { throw NiuSnapshotError.wrongDevice }
        guard let width = int(object["width"]), let height = int(object["height"]),
              let frameRate = int(object["frameRate"]), let quality = int(object["quality"]),
              let bitrateLimit = int(object["bitrateLimit"]), let sourceFrameRate = int(object["sourceFrameRate"]),
              let fragmentedWrite = bool(object["fragmentedWrite"]), let fragmentDelayMs = int(object["fragmentDelayMs"]),
              let autoRefresh = int(object["autoRefresh"]), let refreshAfterMotion = bool(object["refreshAfterMotion"]),
              let keyframeInterval = int(object["keyframeInterval"]), let spsLevel = int(object["spsLevel"]),
              let format = int(object["format"]), let checksum = int(object["checksum"]),
              let strictStart = bool(object["strictStart"]), let periodicHeartbeat = bool(object["periodicHeartbeat"]),
              let heartbeatInterval = int(object["heartbeatInterval"]), let heartbeatTimeout = int(object["heartbeatTimeout"]),
              let responseLogging = bool(object["responseLogging"]) else {
            throw NiuSnapshotError.corruptData
        }
        let idleHeartbeatCompat: Bool
        if object["idleHeartbeatCompat"] == nil {
            idleHeartbeatCompat = false
        } else if let value = bool(object["idleHeartbeatCompat"]) {
            idleHeartbeatCompat = value
        } else {
            throw NiuSnapshotError.corruptData
        }
        let p2pCompatibility: Bool?
        if let value = object["p2pCompatibility"] {
            guard let parsed = bool(value) else { throw NiuSnapshotError.corruptData }
            p2pCompatibility = parsed
        } else {
            // 旧快照没有该字段：不覆盖当前车型/连接方式的显式选择。
            p2pCompatibility = nil
        }
        let snapshot = NiuWifiSnapshot(
            width: width, height: height, frameRate: frameRate, quality: quality,
            bitrateLimit: bitrateLimit, sourceFrameRate: sourceFrameRate,
            fragmentedWrite: fragmentedWrite, fragmentDelayMs: fragmentDelayMs,
            autoRefresh: autoRefresh, refreshAfterMotion: refreshAfterMotion,
            keyframeInterval: keyframeInterval, spsLevel: spsLevel,
            format: format, checksum: checksum,
            strictStart: strictStart, periodicHeartbeat: periodicHeartbeat,
            heartbeatInterval: heartbeatInterval, heartbeatTimeout: heartbeatTimeout,
            responseLogging: responseLogging, idleHeartbeatCompat: idleHeartbeatCompat,
            p2pCompatibility: p2pCompatibility)
        guard validateWifi(snapshot) else { throw NiuSnapshotError.outOfRange }
        return snapshot
    }

    static func encodeBle(_ snapshot: NiuBleSnapshot, model: String,
                          deviceScope: String? = nil) -> Data? {
        guard validateBle(snapshot) else { return nil }
        var payload: [String: Any] = [
            "v": version, "kind": "ble", "model": model,
            "fields": snapshot.fields,
            "adaptive": snapshot.adaptive, "adaptiveTransfer": snapshot.adaptiveTransfer, "hdNavigation": snapshot.hdNavigation,
            "autoReconnect": snapshot.autoReconnect, "skipSame": snapshot.skipSame,
            "stretchVideo": snapshot.stretchVideo,
            "aspectEnabled": snapshot.aspectEnabled, "aspectX": snapshot.aspectX, "aspectY": snapshot.aspectY
        ]
        if let scope = deviceScopeHash(deviceScope) { payload["deviceScope"] = scope }
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    static func decodeBle(_ data: Data, model: String,
                          deviceScope: String? = nil) throws -> NiuBleSnapshot {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NiuSnapshotError.corruptData
        }
        guard int(object["v"]) == version else { throw NiuSnapshotError.unsupportedVersion }
        guard string(object["kind"]) == "ble" else { throw NiuSnapshotError.wrongKind }
        guard string(object["model"]) == model else { throw NiuSnapshotError.wrongModel }
        let expectedScope = deviceScopeHash(deviceScope)
        let storedScope = string(object["deviceScope"]).flatMap { $0.isEmpty ? nil : $0 }
        guard expectedScope == storedScope else { throw NiuSnapshotError.wrongDevice }
        guard let rawFields = object["fields"] as? [String: Any],
              let adaptive = bool(object["adaptive"]),
              let adaptiveTransfer = bool(object["adaptiveTransfer"]),
              let hdNavigation = bool(object["hdNavigation"] ?? true),
              let autoReconnect = bool(object["autoReconnect"]),
              let stretchVideo = bool(object["stretchVideo"] ?? true),
              let aspectEnabled = bool(object["aspectEnabled"] ?? true),
              let aspectX = int(object["aspectX"] ?? 100),
              let aspectY = int(object["aspectY"] ?? 100),
              let skipSame = bool(object["skipSame"]) else {
            throw NiuSnapshotError.corruptData
        }
        var fields: [String: Int] = [:]
        for (key, value) in rawFields {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let n = int(value) else { throw NiuSnapshotError.corruptData }
            fields[key] = n
        }
        let snapshot = NiuBleSnapshot(fields: fields, adaptive: adaptive,
                                      adaptiveTransfer: adaptiveTransfer, hdNavigation: hdNavigation,
                                      autoReconnect: autoReconnect, skipSame: skipSame, stretchVideo: stretchVideo,
                                      aspectEnabled: aspectEnabled, aspectX: aspectX, aspectY: aspectY)
        guard validateBle(snapshot) else { throw NiuSnapshotError.outOfRange }
        return snapshot
    }

    static func validateWifi(_ s: NiuWifiSnapshot) -> Bool {
        guard NiuResolution.valid(width: s.width, height: s.height) else { return false }
        guard [0, 6, 10, 13, 15, 20, 30, 40, 50, 60].contains(s.frameRate),
              (0...4).contains(s.quality),
              (0...6).contains(s.bitrateLimit),
              [0, 30, 60].contains(s.sourceFrameRate),
              [0, 200, 300, 500, 750, 1000, 1500, 2000, 3000, 5000, 8000, 10000,
               15000, 20000, 30000, 60000, 120000, 300000].contains(s.autoRefresh),
              [1, 2, 3, 5].contains(s.keyframeInterval),
              [0, 22, 30, 31, 32, 40, 42].contains(s.spsLevel),
              (0...2).contains(s.format),
              (0...1).contains(s.checksum),
              [1, 2, 3, 5].contains(s.heartbeatInterval),
              [0, 10, 15, 30].contains(s.heartbeatTimeout),
              (0...1000).contains(s.fragmentDelayMs) else { return false }
        return true
    }

    static func validateBle(_ s: NiuBleSnapshot) -> Bool {
        guard (50...150).contains(s.aspectX), (50...150).contains(s.aspectY),
              Set(s.fields.keys) == Set(bleFieldRanges.keys) else { return false }
        for (key, value) in s.fields {
            guard let range = bleFieldRanges[key], range.contains(value) else { return false }
        }
        return true
    }

    static func saveWifi(_ data: Data, model: String, mode: String,
                         deviceScope: String? = nil, defaults: UserDefaults = .standard) {
        defaults.set(data, forKey: wifiKey(model: model, mode: mode, deviceScope: deviceScope))
    }

    static func loadWifi(model: String, mode: String,
                         deviceScope: String? = nil, defaults: UserDefaults = .standard) throws -> NiuWifiSnapshot {
        guard let data = defaults.data(forKey: wifiKey(model: model, mode: mode, deviceScope: deviceScope)) else {
            throw NiuSnapshotError.corruptData
        }
        return try decodeWifi(data, model: model, mode: mode, deviceScope: deviceScope)
    }

    static func clearWifi(model: String, mode: String,
                          deviceScope: String? = nil, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: wifiKey(model: model, mode: mode, deviceScope: deviceScope))
    }

    static func saveBle(_ data: Data, model: String,
                        deviceScope: String? = nil, defaults: UserDefaults = .standard) {
        defaults.set(data, forKey: bleKey(model: model, deviceScope: deviceScope))
    }

    static func loadBle(model: String,
                        deviceScope: String? = nil, defaults: UserDefaults = .standard) throws -> NiuBleSnapshot {
        guard let data = defaults.data(forKey: bleKey(model: model, deviceScope: deviceScope)) else {
            throw NiuSnapshotError.corruptData
        }
        return try decodeBle(data, model: model, deviceScope: deviceScope)
    }

    static func clearBle(model: String,
                         deviceScope: String? = nil, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: bleKey(model: model, deviceScope: deviceScope))
    }

    private static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded() == double,
              double >= Double(Int.min), double <= Double(Int.max) else { return nil }
        return number.intValue
    }

    private static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func string(_ value: Any?) -> String? { value as? String }
}

/// Pure black-screen retry guard for output START/首帧. A definitive START
/// refusal or a failure before the first frame is written must stop automatic
/// retries; a manual refresh still only ignores the close it caused itself.
enum NiuOutputRetryPolicy {
    static func shouldStop(active: Bool,
                           refreshing: Bool,
                           navigationRequested: Bool,
                           sentAnyFrame: Bool,
                           refused: Bool) -> Bool {
        guard active else { return false }
        if refused { return true }
        guard navigationRequested, !refreshing else { return false }
        return !sentAnyFrame
    }
}

/// Bounded first-picture wait before NIU starts TCP. Real-car CarPlay can deliver
/// its first valid IDR after 41s, so CarPlay gets a 60s total budget while the
/// existing independent-source loop stays active-bounded and uncapped.
enum NiuFirstPicturePolicy {
    static let carPlayTimeout: TimeInterval = 60
    static let carPlayTimeoutMessage = CWL("60 秒内未生成可独立解码的首帧，未启动仪表投屏，请检查画面来源并重新启动。")

    static func isWaiting(active: Bool, now: TimeInterval, startedAt: TimeInterval,
                          independentSource: Bool) -> Bool {
        guard active else { return false }
        if independentSource { return true }
        return now < startedAt + carPlayTimeout
    }

    static func isUsableFirstFrame(isKeyframe: Bool, containsIDR: Bool) -> Bool {
        isKeyframe && containsIDR
    }
}

/// 周期心跳与超时检测的纯状态；每个连接重置。时间由调用方注入。
struct NiuHeartbeatState: Equatable, Sendable {
    static let idleWriteInterval: TimeInterval = 3
    static let idleReadTimeout: TimeInterval = 10

    var isEnabled: Bool
    var interval: TimeInterval
    var timeout: TimeInterval
    var idleHeartbeatCompat: Bool
    /// 空闲写阈值与读保护阈值；默认保持旧值 3/10，NX 兼容启动可覆盖写阈值为 2 秒。
    var idleWriteThreshold: TimeInterval
    var idleReadThreshold: TimeInterval
    /// Phone-hotspot write-idle heartbeat keeps the user's configured read timeout.
    var idleReadUsesConfiguredTimeout: Bool

    private(set) var startedAt: TimeInterval?
    /// 只记录有效心跳或成功的 06/07 ACK（以及握手回显）；无效帧与自己写入绝不刷新。
    private(set) var lastValidResponseAt: TimeInterval?
    /// 仅当前连接的成功写入（视频/控制/心跳）更新时间；重连重置。
    private(set) var lastSuccessfulWriteAt: TimeInterval?
    private(set) var nextBeatAt: TimeInterval?

    init(isEnabled: Bool = false, interval: TimeInterval = 3, timeout: TimeInterval = 0,
         idleHeartbeatCompat: Bool = false,
         idleWriteInterval idleWriteIntervalOverride: TimeInterval? = nil,
         idleReadTimeout idleReadTimeoutOverride: TimeInterval? = nil,
         idleReadUsesConfiguredTimeout: Bool = false) {
        self.isEnabled = isEnabled
        self.interval = max(0, interval)
        self.timeout = max(0, timeout)
        self.idleHeartbeatCompat = idleHeartbeatCompat
        self.idleWriteThreshold = max(0, idleWriteIntervalOverride ?? Self.idleWriteInterval)
        self.idleReadThreshold = max(0, idleReadTimeoutOverride ?? Self.idleReadTimeout)
        self.idleReadUsesConfiguredTimeout = idleReadUsesConfiguredTimeout
    }

    mutating func restart(at now: TimeInterval) {
        startedAt = now
        lastValidResponseAt = nil
        lastSuccessfulWriteAt = now
        nextBeatAt = isEnabled && !idleHeartbeatCompat && interval > 0 ? now + interval : nil
    }

    mutating func recordValidResponse(at now: TimeInterval) {
        lastValidResponseAt = now
    }

    /// 当前连接成功写入后的回调；只推迟空闲兼容心跳，不刷新有效回应/读超时。
    mutating func recordSuccessfulWrite(at now: TimeInterval) {
        guard startedAt != nil else { return }
        lastSuccessfulWriteAt = now
    }

    /// 空闲兼容只有总开关 `isEnabled` 开启时才生效，避免周期与空闲策略并行。
    var usesIdleCompatibility: Bool { isEnabled && idleHeartbeatCompat }

    /// 到点后由调用方发送心跳并成功后调用 `recordSuccessfulWrite`。
    /// 周期模式保持原行为（调用即推进下一次）；空闲兼容仅在总开关开启且
    /// 严格超过 3 秒写空闲时返回 true，成功写入后才推迟下一次。
    mutating func takeBeatIfDue(at now: TimeInterval) -> Bool {
        guard isEnabled, let startedAt else { return false }
        if idleHeartbeatCompat {
            guard let lastWrite = lastSuccessfulWriteAt, now >= startedAt, now >= lastWrite else {
                return false
            }
            return now - lastWrite > idleWriteThreshold
        }
        guard interval > 0, let due = nextBeatAt, now >= due else { return false }
        nextBeatAt = now + interval
        return true
    }

    /// 超时从最近一次有效回包或连接建立时开始计。
    /// 仅总开关与空闲兼容同时开启时覆盖为严格超过 10 秒；否则保持原独立读超时。
    func isTimedOut(at now: TimeInterval) -> Bool {
        guard let startedAt else { return false }
        if usesIdleCompatibility && !idleReadUsesConfiguredTimeout {
            let base = lastValidResponseAt ?? startedAt
            guard now >= base else { return false }
            return now - base > idleReadThreshold
        }
        guard timeout > 0 else { return false }
        let base = lastValidResponseAt ?? startedAt
        return now - base >= timeout
    }

    /// 时间被回拨或尚未启动时不会误判超时。
    var hasStarted: Bool { startedAt != nil }
}

/// 一次正常启用的有界优雅停止。先进入 draining（保持唯一 reader 存活、等待旧帧写完，
/// 不接收确认、不发心跳），真正拿到写锁并准备写 05/08 时才 arm；只接受同代次且
/// 收到时间不早于 arm 时刻的严格 06/08 状态 0；等待期间每 4 秒补一次心跳。
struct NiuStopWaitState: Equatable, Sendable {
    enum Result: Equatable, Sendable {
        case pending
        case confirmed
        case refused(UInt8)
        case timedOut
        case disconnected
        case writeFailed
    }

    enum Phase: Equatable, Sendable {
        case draining
        case armed
    }

    static let waitTimeout: TimeInterval = 30
    static let pendingHeartbeatInterval: TimeInterval = 4
    static let successLinger: TimeInterval = 1.5

    let generation: Int
    private(set) var phase: Phase = .draining
    private(set) var armedAt: TimeInterval?
    private(set) var deadline: TimeInterval?
    private(set) var lastHeartbeatAt: TimeInterval?
    private(set) var result: Result = .pending
    private(set) var finishedAt: TimeInterval?

    init(generation: Int) {
        self.generation = generation
    }

    /// 仅手机热点、正常活动连接且该 socket 的 reader 仍存活时期望异步确认。
    static func shouldConfirmGracefully(linkMode: NiuWifiLinkMode,
                                        canSend: Bool,
                                        readerAlive: Bool) -> Bool {
        linkMode == .phoneHotspot && canSend && readerAlive
    }

    var isPending: Bool { result == .pending }
    var isDraining: Bool { result == .pending && phase == .draining }
    var isArmed: Bool { result == .pending && phase == .armed }
    var isConfirmed: Bool { result == .confirmed }

    /// 在拿到旧连接写锁后、真正写 05/08 之前调用；deadline 从实际准备发送时刻计算。
    @discardableResult
    mutating func arm(generation: Int, at now: TimeInterval) -> Bool {
        guard generation == self.generation, result == .pending, phase == .draining else {
            return false
        }
        phase = .armed
        armedAt = now
        deadline = now + Self.waitTimeout
        return true
    }

    /// 只让 arm 之后同代次的严格 06/08 结果改变状态；draining 期间或更早收到的
    /// 06/08、心跳、06/07、畸形帧和迟到回包都忽略。
    @discardableResult
    mutating func record(_ response: NiuResponseFrameKind, generation: Int,
                         at now: TimeInterval) -> Bool {
        guard generation == self.generation, result == .pending, phase == .armed,
              let armedAt, let deadline, now >= armedAt, now < deadline else { return false }
        switch response {
        case .stopAcknowledged:
            result = .confirmed
            finishedAt = now
            return true
        case .stopRefusal(let status):
            result = .refused(status)
            finishedAt = now
            return true
        default:
            return false
        }
    }

    mutating func evaluate(at now: TimeInterval) {
        guard result == .pending, phase == .armed, let deadline, now >= deadline else { return }
        result = .timedOut
        finishedAt = now
    }

    mutating func takeHeartbeatIfDue(at now: TimeInterval) -> Bool {
        guard result == .pending, phase == .armed, let armedAt, let deadline,
              now >= armedAt, now < deadline else { return false }
        let reference = lastHeartbeatAt ?? armedAt
        guard now - reference >= Self.pendingHeartbeatInterval else { return false }
        lastHeartbeatAt = now
        return true
    }

    mutating func noteDisconnect(generation: Int, at now: TimeInterval) {
        guard generation == self.generation, result == .pending else { return }
        result = .disconnected
        finishedAt = now
    }

    mutating func noteWriteFailed(generation: Int, at now: TimeInterval) {
        guard generation == self.generation, result == .pending else { return }
        result = .writeFailed
        finishedAt = now
    }

    func lingerRemaining(at now: TimeInterval) -> TimeInterval {
        guard result == .confirmed, let finishedAt else { return 0 }
        return max(0, finishedAt + Self.successLinger - now)
    }
}

/// 运行中连接的脱敏回包遥测：有效 06/07、有效 06/09 心跳与断开分开计数/记时，
/// 只输出固定类别与秒数，不包含地址、SSID、凭据或 payload。
enum NiuLiveResponseGap: Equatable, Sendable {
    case none
    case missingStartAcknowledgement
    case missingHeartbeat
    case bothMissing
}

enum NiuLiveResponseTelemetryEvent: Equatable, Sendable {
    case timeout(seconds: TimeInterval)
    case disconnected
    case readerFailure

    var label: String {
        switch self {
        case .timeout(let seconds):
            return CWL("超时 {1} 秒", [String(Int(seconds))])
        case .disconnected:
            return CWL("连接断开")
        case .readerFailure:
            return CWL("回包读取失败")
        }
    }
}

struct NiuLiveResponseTelemetry: Equatable, Sendable {
    private(set) var validStartAcknowledgements = 0
    private(set) var validHeartbeats = 0
    private(set) var invalidResponses = 0
    private(set) var lastStartAcknowledgementAt: TimeInterval?
    private(set) var lastHeartbeatAt: TimeInterval?
    private(set) var lastDisconnectAt: TimeInterval?
    private(set) var disconnected = false

    mutating func reset() { self = Self() }

    mutating func record(_ kind: NiuResponseFrameKind, at now: TimeInterval) {
        switch kind {
        case .startAcknowledged:
            validStartAcknowledgements += 1
            lastStartAcknowledgementAt = now
        case .heartbeat:
            validHeartbeats += 1
            lastHeartbeatAt = now
        case .malformedShape, .invalidChecksum:
            invalidResponses += 1
        default:
            break
        }
    }

    mutating func noteDisconnect(at now: TimeInterval) {
        disconnected = true
        lastDisconnectAt = now
    }

    var responseGap: NiuLiveResponseGap {
        switch (lastStartAcknowledgementAt == nil, lastHeartbeatAt == nil) {
        case (true, true): return .bothMissing
        case (true, false): return .missingStartAcknowledgement
        case (false, true): return .missingHeartbeat
        case (false, false): return .none
        }
    }

    func diagnostic(_ event: NiuLiveResponseTelemetryEvent, at now: TimeInterval) -> String {
        var parts = [CWL("小牛回包诊断：{1}", [event.label])]
        switch responseGap {
        case .bothMissing:
            parts.append(CWL("缺少有效 06/07 启动确认，也缺少有效 06/09 心跳"))
        case .missingStartAcknowledgement:
            parts.append(CWL("缺少有效 06/07 启动确认（已有有效 06/09 心跳）"))
        case .missingHeartbeat:
            parts.append(CWL("缺少有效 06/09 心跳（已有有效 06/07 启动确认）"))
        case .none:
            break
        }
        if let last = lastStartAcknowledgementAt {
            let age = Int(max(0, now - last))
            parts.append(CWL("有效 06/07 ×{1}（最近 {2} 秒前）",
                             [String(validStartAcknowledgements), String(age)]))
        } else {
            parts.append(CWL("有效 06/07 ×0"))
        }
        if let last = lastHeartbeatAt {
            let age = Int(max(0, now - last))
            parts.append(CWL("有效 06/09 心跳 ×{1}（最近 {2} 秒前）",
                             [String(validHeartbeats), String(age)]))
            if case .timeout(let seconds) = event, responseGap == .none,
               now - last >= seconds {
                parts.append(CWL("有效 06/09 心跳已 {1} 秒未更新", [String(age)]))
            }
        } else {
            parts.append(CWL("有效 06/09 心跳 ×0"))
        }
        if invalidResponses > 0 {
            parts.append(CWL("无效回包 ×{1}", [String(invalidResponses)]))
        }
        if disconnected {
            if let last = lastDisconnectAt {
                let age = Int(max(0, now - last))
                parts.append(CWL("连接已断开（{1} 秒前）", [String(age)]))
            } else {
                parts.append(CWL("连接已断开"))
            }
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 小牛 Wi-Fi 投屏连接方式

/// A route suggestion alone must never replace a manually selected instrument.
struct NiuProjectionRecommendation: Equatable {
    // Output switching retains both sets of settings. Only an explicit model choice changes this flag.
    static var selectedWiFiPreset: Bool {
        get { UserDefaults.standard.bool(forKey: "niu.explicitWiFiPreset") }
        set {
            UserDefaults.standard.set(newValue, forKey: "niu.explicitWiFiPreset")
            if newValue { NiuPresetStore.didSelectModel() }
        }
    }

    static func bluetoothImageWarning(_ flags: [String: Bool], wifiPreset: Bool) -> String? {
        if flags["wifi_navigation"] == true && flags["bluetooth_pic_navigation"] == false {
            return CWL("检测到您小牛账号关联选择的车型仪表仅兼容 Wi-Fi 导航，不兼容蓝牙图片导航，相关功能将停止运行。")
        }
        return wifiPreset ? CWL("您已经选择了 Wi-Fi 投屏机型配置，系统不兼容蓝牙投屏，相关功能将停止运行。") : nil
    }

    let title: String
    let guidance: String
    let preset: NiuPreset?
    var preferredMode: NiuWifiLinkMode? = nil

    var preview: String? {
        guard let preset, let model = preset.modelName, let size = preset.resolution else { return nil }
        let transport = preset.modelTransportDefaults
        let standard = preset.standardVideoDefaults
        guard let fps = transport?.frameRate ?? standard?.frameRate,
              let mbps = transport?.bitrateMbps ?? standard?.bitrateMbps else { return nil }
        return "\(model)\n\(size.title) · \(fps) FPS · \(mbps) Mbps"
    }

    static func suggest(label: String?, panel: String?, flags: [String: Bool]) -> Self {
        let direct = flags["p2p_navigation"] == true
        let wifi = flags["wifi_navigation"]
        let visibleProjectionFlags = ["cast_navigation", "wifi_navigation", "bluetooth_pic_navigation",
                                      "p2p_navigation", "sup_conf_network", "dashboard_ble"]
        if flags["bluetooth_navigation"] == true,
           !visibleProjectionFlags.contains(where: { flags[$0] == true }) {
            return Self(title: CWL("不支持"),
                        guidance: CWL("当前车辆仅支持蓝牙导航提示，不支持画面投屏。"),
                        preset: nil)
        }
        if direct && wifi == false {
            return Self(title: CWL("手动选择"), guidance: CWL("直连和 Wi-Fi 导航配置不一致，请核对实际仪表。"), preset: nil)
        }
        if wifi != true && !direct {
            if flags["bluetooth_pic_navigation"] == true {
                return Self(title: CWL("蓝牙图片投屏"),
                            guidance: CWL("建议先在蓝牙投屏页做静态图片测试，实车出图仍需验证。"), preset: nil)
            }
            let reason = flags["bluetooth_navigation"] == true
                ? CWL("蓝牙导航提示不能确认图片投屏能力，请核对实际仪表。")
                : CWL("缺少明确的投屏方式，请按实际仪表选择车型预设。")
            return Self(title: CWL("手动选择"), guidance: reason, preset: nil)
        }
        let matched = matchModel(label)
        let dashboard = matched == .u3All2026 || matched == .nxHyper2026 || matched == .niuOS800x480
        let title = CWL("仪表 Wi-Fi")
        guard let candidate = matched else {
            return Self(title: title, guidance: CWL("未匹配到车型，请保留或手动选择仪表预设。"), preset: nil)
        }
        guard wifi == true else {
            return Self(title: title, guidance: CWL("Wi-Fi 导航能力待确认，请手动选择预设。"), preset: nil)
        }
        if !dashboard, direct {
            return Self(title: direct ? title : CWL("手动选择"),
                        guidance: CWL("直连配置与车型预设不一致，请手动选择。"), preset: nil)
        }
        if let panel {
            let compatibilityPanel: Bool
            if candidate == .nxtMaster2025 || candidate == .fxtUltra2025 {
                compatibilityPanel = panel == "800×336"
            } else {
                compatibilityPanel = (candidate.modelIdentity?.usesPhoneHotspotCompatibility == true ||
                    candidate == .nxPro2025) &&
                    (panel == "800×480" || panel == "800×336")
            }
            if !compatibilityPanel, panel != candidate.resolution?.title {
                return Self(title: title, guidance: CWL("云端分辨率与预设不同，请按实际仪表手动选择。"), preset: nil)
            }
        }
        if dashboard {
            return Self(title: title, guidance: CWL("请先让手机加入对应车型的仪表热点。"),
                        preset: candidate, preferredMode: .instrumentWiFi)
        }
        if !direct, candidate.modelIdentity?.usesPhoneHotspotCompatibility == true {
            return Self(title: NiuDashboardAP.title,
                        guidance: CWL("选择本车蓝牙预设，在「兼容 Wi-Fi」绑定仪表网络，启动投屏时自动开启热点并连接。"),
                        preset: candidate, preferredMode: .instrumentWiFi)
        }
        if !direct, flags["sup_conf_network"] == true {
            return Self(title: title, guidance: CWL("请先在系统设置连接仪表 Wi-Fi。"),
                        preset: candidate, preferredMode: .instrumentWiFi)
        }
        let hint = direct ? CWL("iPhone 需在系统设置中手动加入仪表已开放的直连网络。") : CWL("请先让手机加入仪表热点。")
        return Self(title: title, guidance: hint, preset: candidate)
    }

    // Only the distinct model field in “nickname · model · SN …tail” identifies a preset.
    private static func matchModel(_ label: String?) -> NiuPreset? {
        guard let parts = label?.components(separatedBy: " · "),
              parts.count == 3, parts[2].hasPrefix("SN …") else { return nil }
        let sku = parts[1].uppercased()
            .replacingOccurrences(of: #"[\s_-]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "^小牛", with: "", options: .regularExpression)
        let models: [(String, NiuPreset)] = [
            ("NX(202[46]款?)?(HYPER|赛道版)(202[46]款?)?(?:5寸)?", .nxHyper2026),
            ("NX(2026款?风速PRO|风速PRO2026款?)", .niuOS800x480),
            ("FX(2025款?)?(顶配版|PRO)(2025款?)?", .fxPro2025),
            ("NX(2025款?PRO|PRO2025款?)", .nxPro2025),
            ("NXT(2024款?)?HYPER(2024款?)?", .nxtHyper260),
            ("NXT(2025款?)?(ULTRA|大师版?)(2025款?)?", .nxtMaster2025),
            ("FXT(2025款?)?ULTRA(2025款?)?", .fxtUltra2025),
            ("U3(2026款?)?PRO(2026款?)?", .u3All2026)
        ]
        return models.first { sku.range(of: "^\($0.0)(?![A-Z0-9])", options: .regularExpression) != nil }?.1
    }
}

/// 小牛 Wi-Fi 投屏的连接方式。顺序与设置页分段控件一致；第一项保持原有流程不变。
enum NiuWifiLinkMode: Int, CaseIterable, Sendable {
    case instrumentWiFi = 0
    case phoneHotspot = 1
    case joinedNetwork = 2
    // Raw value 3 remains readable only for migrating old backups.
    case wifiDirectP2P = 3

    static let allCases: [Self] = [.instrumentWiFi, .phoneHotspot]

    var currentMode: Self { self == .phoneHotspot ? .phoneHotspot : .instrumentWiFi }

    var title: String {
        switch self {
        case .instrumentWiFi: return CWL("仪表 Wi-Fi")
        case .phoneHotspot: return CWL("外部 Wi-Fi")
        case .joinedNetwork: return CWL("已配置网络")
        case .wifiDirectP2P: return CWL("Wi-Fi 直连（P2P）")
        }
    }

    /// 分段控件上的短标题。
    var shortTitle: String {
        switch self {
        case .instrumentWiFi: return CWL("仪表 Wi-Fi")
        case .phoneHotspot: return CWL("外部 Wi-Fi")
        case .joinedNetwork: return CWL("已配置网络")
        case .wifiDirectP2P: return CWL("直连 P2P")
        }
    }

    /// iOS 没有创建 Wi-Fi Direct/P2P 群组的公开 API；在系统设置手动加入仪表直连网络后可使用。
    var isSupportedOnIOS: Bool { true }

    /// 仪表 Wi-Fi 留空使用固定默认地址；P2P 在无手动/本次读取地址时使用固定 192.168.1.1，
    /// 其他模式必须填写仪表地址，绝不猜测。
    var requiresExplicitTarget: Bool { self != .instrumentWiFi }

    /// 允许使用的本机接口角色；蜂窝、VPN、回环永远不会被选中。
    var localLinkRole: NiuLocalLinkRole {
        switch self {
        case .instrumentWiFi, .joinedNetwork, .wifiDirectP2P: return .wifi
        case .phoneHotspot: return .tethering
        }
    }

    var guidance: String {
        switch self {
        case .instrumentWiFi:
            return CWL("请先在系统设置连接仪表 Wi-Fi。可扫码或手填保存预设，IP 留空时优先使用当前 Wi-Fi 网关，其次使用 192.168.1.1。")
        case .phoneHotspot:
            return CWL("请让 iPhone 和仪表连接同一个外部 Wi-Fi。手填仪表 IP 优先。")
        case .joinedNetwork:
            return CWL("已配置网络：先让手机和仪表加入同一 Wi-Fi；可在「车辆 Wi-Fi 配网」使用手机预设请求加入。")
        case .wifiDirectP2P:
            return CWL("Wi-Fi Direct（P2P）视频端口 11119；iOS 不创建 P2P 组。可手动加入仪表网络或编辑 SSID 预设；IP 手填优先，兼容连接留空优先当前 Wi-Fi 网关，无可用网关才用 192.168.1.1，并校验当前 Wi-Fi 的 IPv4 与子网。")
        }
    }
}

extension NiuPreset {
    var defaultLinkMode: NiuWifiLinkMode? {
        self == .nxtHyper260 ? .instrumentWiFi : NiuWifiLinkMode.modelSelectionDefault(for: modelIdentity)
    }
}

extension NiuWifiLinkMode {
    /// Mode applied when explicitly selecting a model preset; nil keeps the current choice.
    /// Dashboard models use the current Wi-Fi interface on iOS.
    /// The 2025 compatibility presets join the dashboard AP using the Wi-Fi interface.
    static func modelSelectionDefault(for model: NiuModelIdentity?) -> NiuWifiLinkMode? {
        if model == .nxPro2025 { return .instrumentWiFi }
        if model == .u3Pro2026 || model == .nxHyper2026 { return .instrumentWiFi }
        if model == .nxWindPro2026 { return .instrumentWiFi }
        return NiuPhoneHotspotCompatibility.defaultMode(for: model)
    }

    /// Model-aware guidance: phone hotspot compliance copy and P2P compatibility copy
    /// are only shown for the matching mode; all other modes keep their own guidance.
    func guidance(for model: NiuModelIdentity?, p2pCompatibility: Bool = false) -> String {
        if NiuPhoneHotspotCompatibility.applies(model: model, mode: self) {
            return NiuPhoneHotspotCompatibility.guidance
        }
        if self == .wifiDirectP2P, p2pCompatibility {
            return NiuP2PCompatibility.guidance
        }
        return guidance
    }
}

enum NiuPhonePollInterruption: Equatable, Sendable {
    case partialResponse, disconnectPending, invalidResponse, sessionChanged

    func mayWait(elapsed: TimeInterval) -> Bool {
        // One read timeout, without extending the overall provisioning deadline.
        (self == .partialResponse || self == .disconnectPending) && elapsed >= 0 && elapsed < 1.5
    }
}

/// Only controls the same-device CarPlay listener. The instrument keeps its own transport.
enum NiuCarPlayControlRoute: Equatable {
    case network
    case hotspotLoopback, hotspotBridge, hotspotConfigured
    case bluetoothNetwork, bluetoothLoopback, bluetoothRetry

    static let localAddress = "127.0.0.1"
    var loopback: Bool { self == .hotspotLoopback || self == .bluetoothLoopback || self == .bluetoothRetry }
    var usesDynamicPort: Bool { loopback || self == .hotspotBridge }
    var isBluetooth: Bool { self == .bluetoothNetwork || self == .bluetoothLoopback || self == .bluetoothRetry }
    func sendsWiFi(localBLE: Bool) -> Bool {
        !localBLE && (self == .network || self == .hotspotConfigured || self == .bluetoothNetwork)
    }
    var label: String {
        switch self {
        case .network: return CWL("网络地址")
        case .hotspotLoopback: return CWL("个人热点 · 本机回环")
        case .hotspotBridge: return CWL("个人热点 · 桥接地址")
        case .hotspotConfigured: return CWL("个人热点 · 桥接地址与热点配置")
        case .bluetoothNetwork: return CWL("蓝牙 · 本机网络地址")
        case .bluetoothLoopback: return CWL("蓝牙 · 本机回环")
        case .bluetoothRetry: return CWL("蓝牙 · 更换回环端口")
        }
    }
    // Keep the configured service port for network discovery only. The probe
    // passes the actual bound loopback port to iOS after the listener is ready.
    func requestedPort(_ configured: UInt16?) -> UInt16? { usesDynamicPort ? nil : configured }
    func canRetrySetup(attempt: Int, wasReady: Bool) -> Bool {
        usesDynamicPort && attempt == 1 && !wasReady
    }
    #if canImport(Network)
    // A scoped address (e.g. %lo0) may not compare equal to an unscoped host.
    static func loopbackPeer(_ host: NWEndpoint.Host) -> String? {
        switch host {
        case .ipv4(let ip):
            return ip.rawValue == Data([127, 0, 0, 1]) ? localAddress : nil
        case .ipv6(let ip):
            let bytes = ip.rawValue
            if bytes == Data(repeating: 0, count: 15) + Data([1]) { return "::1" }
            if bytes == Data(repeating: 0, count: 10) + Data([255, 255, 127, 0, 0, 1]) { return localAddress }
            return nil
        default: return nil
        }
    }
    func makeControlListener(port: UInt16?, bindAddress: String? = nil) throws -> NWListener {
        let parameters = NWParameters.tcp
        if let host = loopback ? Self.localAddress : bindAddress {
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host),
                port: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
            return try NWListener(using: parameters)
        }
        return try NWListener(using: parameters, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
    }
    #endif
    var retryDelays: [TimeInterval] {
        recovery == nil ? [3, 6, 9] : [3, 6]
    }
    var recovery: Self? {
        switch self {
        case .hotspotLoopback: return .hotspotBridge
        case .hotspotBridge: return .hotspotConfigured
        case .bluetoothNetwork: return .bluetoothLoopback
        // A newly available Wi-Fi/bridge IP is handled by watchStartupAddress.
        case .bluetoothLoopback: return .bluetoothRetry
        case .network, .hotspotConfigured, .bluetoothRetry: return nil
        }
    }
    // A failed listener can be skipped before its probe ever starts.
    func canResume(on next: Self) -> Bool {
        var candidate = recovery
        while let route = candidate {
            if route == next { return true }
            candidate = route.recovery
        }
        return false
    }
    func shouldRebind(after delay: TimeInterval, verified: Bool, video: Bool) -> Bool {
        recovery != nil && delay >= 6 && !verified && !video
    }
}

/// Shared phone-hotspot compatibility policy for all NIU phone-hotspot attempts,
/// including presets without a bound model identity (NXT Hyper / Ultra / U3).
/// It never promotes other modes, P2P, dashboard Wi-Fi or configured networks.
/// Fresh-selection defaults remain limited to NX Pro 2025 and FX Pro 2025.
enum NiuPhoneHotspotCompatibility {
    static let pollBudget: TimeInterval = 18
    static let pollInterval: TimeInterval = 1

    // Only a confirmed submission permits local discovery. A clean write without
    // an ACK can only wait for fresh evidence from the same authorized peer.
    static func followUpBudget(mode: NiuWifiLinkMode, decision: NiuNetworkReplyDecision,
                               startRequested: Bool, discoveryBudget: TimeInterval) -> TimeInterval {
        guard mode == .phoneHotspot, startRequested else { return 0 }
        switch decision {
        case .accepted: return discoveryBudget
        case .observing: return pollBudget
        default: return 0
        }
    }

    static let setupInstruction = CWL("停车后，让 iPhone 连接外部 Wi-Fi，例如另一部手机的热点或路由器。核对车辆后，填写该热点的名称和 WPA2 密码，让仪表加入同一网络。不要填写 NIU 仪表自身的热点。")
    static let pollNotice = CWL("热点资料只发送一次。前 18 秒每秒读取仪表状态。检测到个人热点后，若未收到确认，再只读核实最多 18 秒。收到确认后可同时在热点内查找仪表，最长 90 秒。")
    static let guidance = CWL("让 iPhone 连接另一部手机的热点或路由器。在「Wi-Fi 预设」核对该热点的名称和密码，启动投屏时自动为仪表配网。")

    /// Active phone-hotspot attempts for every NIU preset, even when the preset
    /// has no bound model identity. Other Wi-Fi modes and BLE images are untouched.
    static func applies(model: NiuModelIdentity?, mode: NiuWifiLinkMode) -> Bool {
        mode == .phoneHotspot
    }

    static func defaultMode(for model: NiuModelIdentity?) -> NiuWifiLinkMode? {
        model?.usesPhoneHotspotCompatibility == true ? .instrumentWiFi : nil
    }

    static func selectedMode(model: NiuModelIdentity?,
                             preferredMode: NiuWifiLinkMode? = nil) -> NiuWifiLinkMode? {
        preferredMode ?? defaultMode(for: model)
    }
}

/// Home Wi-Fi preset shortcut text. NIU output shows its true current mode and
/// scoped instrument auto-join detail, falling back to the selected editable
/// Wi-Fi preset name instead of the generic CarPlay saved SSID.
enum NiuHomeWiFiPresetSummary {
    static func selection(mode: NiuWifiLinkMode, scopedSSID: String?,
                          selectedPresetSSID: String? = nil) -> String {
        let ssid = scopedSSID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch mode {
        case .phoneHotspot:
            return ssid.isEmpty ? CWL("外部 Wi-Fi · 未设置") : ssid
        case .instrumentWiFi:
            if !ssid.isEmpty { return ssid }
            let preset = selectedPresetSSID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return preset.isEmpty ? CWL("仪表 Wi-Fi · 未选择") : CWL("仪表 Wi-Fi · ") + preset
        case .joinedNetwork:
            return ssid.isEmpty ? mode.title : ssid
        case .wifiDirectP2P:
            return ssid.isEmpty ? mode.title : ssid
        }
    }

    static func shortcut(selection: String, bluetoothCarPlay: Bool = false) -> String {
        (bluetoothCarPlay ? CWL("外部 Wi-Fi：") : CWL("Wi-Fi 预设：")) + selection + "  ›"
    }

    static func genericSelection(savedSSID: String?) -> String {
        if let savedSSID, !savedSSID.isEmpty { return savedSSID }
        return CWL("未选择")
    }
}

/// A binding only references a Wi-Fi preset. Secrets stay in the existing credential store.
enum NiuWiFiJoin {
    private static func key(_ mode: NiuWifiLinkMode) -> String { "niu.joinSSID.\(mode.rawValue)" }

    static func name(_ mode: NiuWifiLinkMode, defaults: UserDefaults = .standard) -> String? {
        guard mode != .phoneHotspot else { return nil }
        return defaults.string(forKey: key(mode))
    }

    // A manual selection without a bound vehicle is valid only for this local model.
    // Never add it to vehicle history or use it as a verified vehicle binding.
    static func localModel(for mode: NiuWifiLinkMode, defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: key(mode) + ".localModel")
    }

    static func bind(_ ssid: String?, to mode: NiuWifiLinkMode, localModel: String? = nil,
                     defaults: UserDefaults = .standard) {
        guard mode != .phoneHotspot else { return }
        if let ssid, (1...32).contains(ssid.utf8.count) {
            defaults.set(localModel, forKey: key(mode) + ".localModel")
            defaults.set(ssid, forKey: key(mode))
        } else {
            defaults.removeObject(forKey: key(mode) + ".localModel")
            defaults.removeObject(forKey: key(mode))
        }
    }

    static func forget(_ ssid: String, defaults: UserDefaults = .standard) {
        for mode in [NiuWifiLinkMode.instrumentWiFi, .joinedNetwork, .wifiDirectP2P] where name(mode, defaults: defaults) == ssid {
            bind(nil, to: mode, defaults: defaults)
        }
    }

    enum DashboardJoinAvailability: Equatable {
        case unbound
        case deleted
        case missingPassword(String)
        case ready(ssid: String)
    }

    /// Classify the bound dashboard preset without exposing its password or guessing one.
    static func dashboardJoinAvailability(ssid: String?, exists: Bool, isOpen: Bool, password: String?) -> DashboardJoinAvailability {
        guard let ssid, !ssid.isEmpty, ssid != NiuNetworkProfile.exampleSSID else { return .unbound }
        guard exists else { return .deleted }
        guard !isOpen, let password, (8...63).contains(password.utf8.count) else { return .missingPassword(ssid) }
        return .ready(ssid: ssid)
    }

    /// Auto join only after an explicit request-and-join choice, normal confirmation,
    /// fresh TCP readiness and unchanged live session/mode/preset binding/password.
    static func automaticJoinAllowed(
        requested: Bool,
        requestedSSID: String,
        currentBinding: String?,
        boundSSID: String?,
        presetExists: Bool,
        isOpen: Bool,
        passwordValid: Bool,
        requestConfirmed: Bool,
        tcpReady: Bool,
        live: Bool
    ) -> Bool {
        guard requested, requestConfirmed, tcpReady, live,
              !requestedSSID.isEmpty, requestedSSID != NiuNetworkProfile.exampleSSID,
              let currentBinding, let boundSSID,
              currentBinding.utf8.elementsEqual(requestedSSID.utf8),
              boundSSID.utf8.elementsEqual(requestedSSID.utf8),
              presetExists, !isOpen, passwordValid else { return false }
        return true
    }

    struct Confirmation {
        let ssid: String
        private var candidate: String?
        init(ssid: String) { self.ssid = ssid }

        mutating func observe(network: String?, local: String?) -> Bool {
            guard let network, network.utf8.elementsEqual(ssid.utf8),
                  let local, NiuIPv4.isValid(local) else {
                candidate = nil
                return false
            }
            defer { candidate = local }
            return candidate == local
        }
    }

    /// Scoped state of the stored auto-join binding for instrument/joined modes.
    enum AutoJoinSelectionState: Equatable, Sendable {
        case unbound
        case valid(String)
        case invalid(String)
        case unsupported
    }

    /// Classifies the stored per-mode binding against the current vehicle/model/mode
    /// history without mutating storage. Phone hotspot and P2P keep their own flow.
    static func autoJoinSelection(storedSSID: String?,
                                  scopedEntrySSIDs: [String],
                                  mode: NiuWifiLinkMode) -> AutoJoinSelectionState {
        guard mode == .instrumentWiFi || mode == .joinedNetwork else { return .unsupported }
        guard let stored = storedSSID, !stored.isEmpty else { return .unbound }
        return scopedEntrySSIDs.contains(stored) ? .valid(stored) : .invalid(stored)
    }
}

/// 纯文本 IPv4 检查；不解析 DNS、不联网，供设置校验和启动前检查共用。
enum NiuIPv4Issue: Equatable, Sendable {
    case empty
    case malformed
    case unspecified
    case loopback
    case linkLocal
    case broadcast
    case multicast

    var message: String {
        switch self {
        case .empty: return CWL("请填写 IPv4 地址。")
        case .malformed: return CWL("IPv4 格式无效，请按 192.168.1.1 的形式填写四段十进制数字。")
        case .unspecified: return CWL("0.x.x.x 不是可用地址，请填写仪表实际的 IPv4。")
        case .loopback: return CWL("本机回环地址不能作为仪表地址。")
        case .linkLocal: return CWL("169.254.x.x 是链路本地地址，请先让仪表拿到正常 IPv4。")
        case .broadcast: return CWL("广播地址不能作为仪表地址。")
        case .multicast: return CWL("多播地址不能作为仪表地址。")
        }
    }
}

enum NiuIPv4 {
    static func octets(_ text: String) -> [Int]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var result: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  part.allSatisfy({ $0.isNumber }),
                  !(part.count > 1 && part.first == "0"),
                  let value = Int(part), (0...255).contains(value) else { return nil }
            result.append(value)
        }
        return result
    }

    /// `allowEmpty` 只用于原有仪表 Wi-Fi 模式：留空优先使用当前 Wi-Fi 网关，其次 192.168.1.1。
    static func issue(_ text: String, allowEmpty: Bool) -> NiuIPv4Issue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return allowEmpty ? nil : .empty }
        guard let octets = octets(trimmed) else { return .malformed }
        if octets.allSatisfy({ $0 == 255 }) { return .broadcast }
        if octets[0] == 0 { return .unspecified }
        if octets[0] == 127 { return .loopback }
        if octets[0] == 169 && octets[1] == 254 { return .linkLocal }
        if octets[0] >= 224 { return .multicast }
        return nil
    }

    static func isValid(_ text: String, allowEmpty: Bool = false) -> Bool {
        issue(text, allowEmpty: allowEmpty) == nil
    }

    /// 按前缀长度比较两个 IPv4 是否同网段；默认 /24，用于 P2P/热点/已配置网络。
    static func sameSubnet(_ lhs: String, _ rhs: String, prefixLength: Int = 24) -> Bool {
        guard let left = octets(lhs), let right = octets(rhs),
              (8...30).contains(prefixLength) else { return false }
        let fullBytes = prefixLength / 8
        for index in 0..<fullBytes where left[index] != right[index] { return false }
        let remainder = prefixLength % 8
        if remainder > 0 {
            let mask = (0xFF << (8 - remainder)) & 0xFF
            if (left[fullBytes] & mask) != (right[fullBytes] & mask) { return false }
        }
        return true
    }
}

enum NiuLocalLinkRole: Equatable, Sendable {
    case wifi
    case tethering
    case cellular
    case vpn
    case loopback
    case other

    /// 只有 Wi-Fi 与系统暴露的热点接口可用；蜂窝、VPN、回环和 awdl 等一律排除。
    var isEligibleForProjection: Bool {
        self == .wifi || self == .tethering
    }
}

struct NiuLocalLinkCandidate: Equatable, Sendable {
    let interface: String
    let address: String
    /// Interface prefix length when known; /24 is the conservative default.
    let prefixLength: Int

    init(interface: String, address: String, prefixLength: Int = 24) {
        self.interface = interface
        self.address = address
        self.prefixLength = (8...30).contains(prefixLength) ? prefixLength : 24
    }
}

/// 仪表目标地址的统一解析：手动 > 本次读取 > P2P 固定回退。
/// P2P 的 192.168.1.1 只在没有手动或本次读取地址时使用，不写入存档；
/// 其他方式留空仍返回 nil，由调用方明确失败。
struct NiuResolvedLinkTarget: Equatable, Sendable {
    let value: String
    let usesP2PFallback: Bool
}

enum NiuLinkTargetResolver {
    static let p2pFallback = "192.168.1.1"

    static func resolve(mode: NiuWifiLinkMode,
                        manual: String,
                        transient: String?,
                        compatibleP2PPrimaryGateway: String? = nil,
                        dashboardGateway: String? = nil) -> NiuResolvedLinkTarget? {
        let manual = manual.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty { return NiuResolvedLinkTarget(value: manual, usesP2PFallback: false) }
        let transient = transient?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !transient.isEmpty { return NiuResolvedLinkTarget(value: transient, usesP2PFallback: false) }
        if mode == .instrumentWiFi,
           let gateway = dashboardGateway?.trimmingCharacters(in: .whitespacesAndNewlines),
           NiuIPv4.isValid(gateway) {
            return NiuResolvedLinkTarget(value: gateway, usesP2PFallback: false)
        }
        guard mode == .wifiDirectP2P else { return nil }
        if let gateway = compatibleP2PPrimaryGateway?.trimmingCharacters(in: .whitespacesAndNewlines),
           !gateway.isEmpty, NiuIPv4.isValid(gateway) {
            // P2P 兼容连接：手填优先；留空优先当前 Wi-Fi 网关，无可用网关才用 192.168.1.1。
            return NiuResolvedLinkTarget(value: gateway, usesP2PFallback: true)
        }
        return NiuResolvedLinkTarget(value: p2pFallback, usesP2PFallback: true)
    }
}

/// 本机地址选择结果；每种失败都带可执行的提示，绝不回退到其他连接方式。
enum NiuLocalAddressSelection: Equatable, Sendable {
    case selected(NiuLocalLinkCandidate)
    case missingTarget(NiuWifiLinkMode)
    case invalidTarget(NiuWifiLinkMode, NiuIPv4Issue)
    case missingLocalAddress(NiuWifiLinkMode)
    case subnetMismatch(NiuWifiLinkMode, target: String, local: [String])
    case unsupported(NiuWifiLinkMode)

    var address: String? {
        if case .selected(let candidate) = self { return candidate.address }
        return nil
    }

    var message: String {
        switch self {
        case .selected(let candidate):
            return CWL("已选择本机地址 {1}（{2}）。", [candidate.address, candidate.interface])
        case .missingTarget(let mode):
            return CWL("{1}：尚未填写仪表 IPv4。请先在设置中填写该网络中仪表的地址，不会猜测设备。", [mode.title])
        case .invalidTarget(let mode, let issue):
            return CWL("{1}：{2}", [mode.title, issue.message])
        case .missingLocalAddress(let mode):
            switch mode {
            case .phoneHotspot:
                return CWL("请让 iPhone 和仪表连接同一个外部 Wi-Fi，再重试。")
            case .instrumentWiFi:
                return CWL("仪表 Wi-Fi：未获得 Wi-Fi 的 IPv4。请先加入仪表热点或同一局域网。")
            case .joinedNetwork:
                return CWL("已配置网络：未获得已加入网络的 IPv4。请先加入该网络。")
            case .wifiDirectP2P:
                return CWL("Wi-Fi 直连（P2P）：未获得可用的本机 IPv4。iOS 不能创建 Wi-Fi Direct，请先在系统设置连接仪表的直连网络后重试。")
            }
        case .subnetMismatch(let mode, let target, let local):
            let localText = local.isEmpty ? CWL("无") : local.joined(separator: "、")
            switch mode {
            case .phoneHotspot:
                return CWL("仪表 {2} 与 iPhone（{3}）不在同一网段。请确认两者使用同一个热点，并检查热点是否允许设备互访。",
                           [mode.title, target, localText])
            case .joinedNetwork:
                return CWL("已配置网络：仪表 {2} 与本机已加入网络（{3}）不在同一网段。请确认 iPhone 已加入该网络，或改用手机热点。",
                           [mode.title, target, localText])
            case .instrumentWiFi, .wifiDirectP2P:
                return CWL("{1}：仪表 {2} 与本机地址（{3}）不在同一网段。iOS 不能创建 Wi-Fi Direct/P2P，请先连接该直连网络，或改用手机热点/已配置网络。",
                           [mode.title, target, localText])
            }
        case .unsupported(let mode):
            return CWL("{1}：iOS 不提供创建 Wi-Fi Direct/P2P 的公开 API，也不会模拟该能力。", [mode.title])
        }
    }
}

/// 纯策略：按接口角色和目标地址挑本机 IPv4。真实接口枚举在 ReceiverConfiguration 中。
enum NiuLocalLinkPolicy {
    static func role(forInterface name: String) -> NiuLocalLinkRole {
        let lower = name.lowercased()
        if lower == "lo0" { return .loopback }
        if lower.hasPrefix("bridge") { return .tethering }
        if lower.hasPrefix("pdp_ip") { return .cellular }
        if lower.hasPrefix("utun") || lower.hasPrefix("ipsec") || lower.hasPrefix("tun")
            || lower.hasPrefix("tap") || lower.hasPrefix("ppp") { return .vpn }
        if lower == "en0" || lower.hasPrefix("en") { return .wifi }
        return .other
    }

    static func isUsable(_ candidate: NiuLocalLinkCandidate) -> Bool {
        role(forInterface: candidate.interface).isEligibleForProjection
            && NiuIPv4.isValid(candidate.address)
    }

    /// en0 优先，其余按接口名稳定排序；不会返回蜂窝/VPN/回环地址。
    static func eligibleCandidates(_ candidates: [NiuLocalLinkCandidate]) -> [NiuLocalLinkCandidate] {
        candidates.filter(isUsable).sorted { lhs, rhs in
            let left = lhs.interface.lowercased(), right = rhs.interface.lowercased()
            if left == right { return lhs.address < rhs.address }
            if left == "en0" { return true }
            if right == "en0" { return false }
            return left < right
        }
    }

    /// 当前 Wi-Fi 的本机 IPv4：优先 en0，其次任意 Wi-Fi 角色接口（iOS 26 上可能是 en2 等）。
    static func preferredWiFiAddress(_ candidates: [NiuLocalLinkCandidate]) -> String? {
        eligibleCandidates(candidates).first { role(forInterface: $0.interface) == .wifi }?.address
    }

    /// Prefer iPhone tethering. With no bridge, any Wi-Fi (`en*`) interface may reach a
    /// known instrument on a shared private hotspot. Never pick cellular, VPN or other adapters.
    static func routes(_ candidates: [NiuLocalLinkCandidate], for mode: NiuWifiLinkMode) -> [NiuLocalLinkCandidate] {
        let all = eligibleCandidates(candidates)
        let primary = all.filter { role(forInterface: $0.interface) == mode.localLinkRole }
        guard mode == .phoneHotspot, primary.isEmpty else { return primary }
        return all.filter { candidate in
            guard role(forInterface: candidate.interface) == .wifi,
                  let ip = NiuIPv4.octets(candidate.address) else { return false }
            return ip[0] == 10 || (ip[0] == 172 && (16...31).contains(ip[1])) ||
                (ip[0] == 192 && ip[1] == 168)
        }
    }

    static func select(_ candidates: [NiuLocalLinkCandidate],
                       for mode: NiuWifiLinkMode,
                       target: String) -> NiuLocalAddressSelection {
        let eligible = routes(candidates, for: mode)
        let resolved = NiuLinkTargetResolver.resolve(mode: mode, manual: target, transient: nil)
        let trimmedTarget = resolved?.value ?? ""
        let targetIsEmpty = trimmedTarget.isEmpty
        func matches(_ candidate: NiuLocalLinkCandidate) -> Bool {
            NiuIPv4.sameSubnet(candidate.address, trimmedTarget,
                               prefixLength: candidate.prefixLength)
        }
        switch mode {
        case .instrumentWiFi:
            // 留空保持旧的网关回退，地址仍必须是 Wi-Fi 接口。
            if targetIsEmpty {
                return eligible.first.map { .selected($0) } ?? .missingLocalAddress(mode)
            }
            guard NiuIPv4.isValid(trimmedTarget) else {
                return .invalidTarget(mode, NiuIPv4.issue(trimmedTarget, allowEmpty: false) ?? .malformed)
            }
            return eligible.first.map { .selected($0) } ?? .missingLocalAddress(mode)
        case .phoneHotspot, .joinedNetwork:
            if targetIsEmpty { return .missingTarget(mode) }
            guard NiuIPv4.isValid(trimmedTarget) else {
                return .invalidTarget(mode, NiuIPv4.issue(trimmedTarget, allowEmpty: false) ?? .malformed)
            }
            guard !eligible.isEmpty else { return .missingLocalAddress(mode) }
            if mode == .phoneHotspot, let first = eligible.first,
               role(forInterface: first.interface) == .wifi {
                guard let peer = NiuDiscoveredDashboard.link(for: trimmedTarget, mode: mode, candidates: candidates) else {
                    return .subnetMismatch(mode, target: trimmedTarget, local: eligible.map(\.address))
                }
                return .selected(peer)
            }
            if let matched = eligible.first(where: matches) { return .selected(matched) }
            return .subnetMismatch(mode, target: trimmedTarget,
                                   local: eligible.map(\.address))
        case .wifiDirectP2P:
            // 留空时按 192.168.1.1 匹配本机已加入的直连网络，仍需同网段。
            guard !targetIsEmpty else { return .missingTarget(mode) }
            guard NiuIPv4.isValid(trimmedTarget) else {
                return .invalidTarget(mode, NiuIPv4.issue(trimmedTarget, allowEmpty: false) ?? .malformed)
            }
            guard !eligible.isEmpty else { return .unsupported(mode) }
            if let match = eligible.first(where: matches) {
                return .selected(match)
            }
            return .subnetMismatch(mode, target: trimmedTarget,
                                   local: eligible.map(\.address))
        }
    }
}

/// Privacy-preserving labels for local CarPlay address diagnostics.
enum NiuLocalAddressDiagnostic {
    static func maskedIPv4(_ address: String) -> String {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else {
            if address.contains(":") { return "IPv6" }
            return address.isEmpty ? "-" : "?"
        }
        return "\(parts[0]).\(parts[1]).\(parts[2]).x"
    }
}

enum NiuDiscoveredDashboard {
    static func agrees(_ ip: String?, services: Set<String>) -> Bool {
        guard let ip else { return false }
        return services.count == 1 && services.contains(ip)
    }

    static func link(for ip: String, mode: NiuWifiLinkMode, candidates: [NiuLocalLinkCandidate]) -> NiuLocalLinkCandidate? {
        guard mode == .phoneHotspot || mode == .joinedNetwork, NiuIPv4.isValid(ip),
              let octets = NiuIPv4.octets(ip), !candidates.contains(where: { $0.address == ip }) else { return nil }
        let matches = NiuLocalLinkPolicy.routes(candidates, for: mode).filter {
            NiuIPv4.sameSubnet($0.address, ip, prefixLength: $0.prefixLength)
        }
        guard matches.count == 1, let match = matches.first else { return nil }
        let hostMask = (1 << (32 - match.prefixLength)) - 1
        let host = octets.reduce(0) { ($0 << 8) | $1 } & hostMask
        return host == 0 || host == hostMask ? nil : match
    }
}

/// Pure startup preflight: which saved mode can use which local interface now.
/// It reuses the same policy as the running output so startup cannot wait on en0
/// while a tethering interface is the only eligible one.
enum NiuLinkPreflight {
    struct Result: Equatable, Sendable {
        let mode: NiuWifiLinkMode
        let selection: NiuLocalAddressSelection

        var usesPersonalHotspot: Bool {
            guard mode == .phoneHotspot, case .selected(let link) = selection else { return false }
            return NiuLocalLinkPolicy.role(forInterface: link.interface) == .tethering
        }
        var address: String? { selection.address }
        var isReady: Bool { address != nil }
        var problem: String? { address == nil ? selection.message : nil }
    }

    static func evaluate(mode: NiuWifiLinkMode,
                         target: String,
                         candidates: [NiuLocalLinkCandidate]) -> Result {
        Result(mode: mode,
               selection: NiuLocalLinkPolicy.select(candidates, for: mode, target: target))
    }
}

/// Authoritative Bluetooth presence supplied only when a live controller/session
/// actually knows the current state; `nil` means no authoritative status is available.
enum NiuBluetoothConnectionPresence: Equatable, Sendable {
    case disconnected
    case connectedUnauthorized
    case authorized
}

enum NiuHotspotVehicleReadiness: Equatable, Sendable {
    case unknown
    case missingAddressOrPairing
    case networkFailed
    case tcpNotReady
}

enum NiuHotspotStartupProblem: Equatable, Sendable {
    case bluetoothDisconnected
    case bluetoothAuthorizationUnavailable
    case missingAuthorizedBluetooth
    case missingVehicleAddressOrPairing
    case vehicleNetworkFailed
    case tcpNotReady
    case noHotspotNetwork

    var message: String {
        switch self {
        case .bluetoothDisconnected:
            return CWL("未连接仪表蓝牙，请先打开「小牛蓝牙连接」连接仪表并完成授权，再启动外部 Wi-Fi 投屏。")
        case .bluetoothAuthorizationUnavailable:
            return CWL("已连接仪表蓝牙，但授权不可用；请在「小牛蓝牙连接」重新完成授权后再试。")
        case .missingAuthorizedBluetooth:
            return CWL("未检测到已授权的仪表蓝牙连接。外部 Wi-Fi 配网需要蓝牙 v21，请打开「小牛蓝牙连接」连接并授权仪表。")
        case .missingVehicleAddressOrPairing:
            return CWL("仪表蓝牙已授权，但尚未取得车辆仪表 IP 或配网信息。请在「Wi-Fi 预设」核对外部 Wi-Fi 后重新启动投屏。")
        case .vehicleNetworkFailed:
            return CWL("车辆加入外部 Wi-Fi 失败。请确认所用热点已开启，并核对「Wi-Fi 预设」中的热点名称和密码。")
        case .tcpNotReady:
            return CWL("车辆已加入外部 Wi-Fi，但仪表 TCP 11119 尚未就绪；请稍候重试或检查仪表投屏服务。")
        case .noHotspotNetwork:
            return CWL("请让 iPhone 和仪表连接同一个外部 Wi-Fi，再重试。")
        }
    }
}

/// Pure phone-hotspot startup diagnosis. A manual IP or fresh vehicle-reported
/// address with a matching local hotspot route always wins and never triggers a
/// missing-Bluetooth diagnosis. Otherwise hotspot availability is checked first,
/// then authoritative Bluetooth/vehicle readiness, without guessing a disabled radio.
enum NiuPhoneHotspotStartupDiagnosis {
    static func diagnose(hasTarget: Bool,
                         hasMatchingHotspotInterface: Bool,
                         bluetooth: NiuBluetoothConnectionPresence?,
                         vehicle: NiuHotspotVehicleReadiness) -> NiuHotspotStartupProblem? {
        if hasTarget && hasMatchingHotspotInterface { return nil }
        guard hasMatchingHotspotInterface else { return .noHotspotNetwork }
        switch bluetooth {
        case .some(.disconnected):
            return .bluetoothDisconnected
        case .some(.connectedUnauthorized):
            return .bluetoothAuthorizationUnavailable
        case .some(.authorized):
            switch vehicle {
            case .networkFailed: return .vehicleNetworkFailed
            case .tcpNotReady: return .tcpNotReady
            case .missingAddressOrPairing, .unknown: return .missingVehicleAddressOrPairing
            }
        case .none:
            switch vehicle {
            case .networkFailed: return .vehicleNetworkFailed
            case .tcpNotReady: return .tcpNotReady
            case .unknown, .missingAddressOrPairing: return .missingAuthorizedBluetooth
            }
        }
    }
}

/// An explicit AP preparation option. Once the iPhone has
/// joined the dashboard, video and local CarPlay use ordinary dashboard Wi-Fi.
enum NiuDashboardAP {
    // A profile can rule out a capability, but cannot guarantee a successful API call.
    struct Profile: Sendable {
        let join: Bool
        let info: Bool

        init(flags: [String: Any]) {
            join = flags["com.apple.developer.networking.HotspotConfiguration"] as? Bool == true
            info = flags["com.apple.developer.networking.wifi-info"] as? Bool == true
        }
    }

    struct StartupReplies: Sendable {
        private(set) var frames = 0
        private(set) var invalid = 0
        private(set) var bytes = 0
        private var samples = [String]()
        private var partialBytes = 0

        mutating func recordPartial(_ count: Int) {
            guard count > 0 else { return }
            invalid += 1
            partialBytes += count
        }

        mutating func record(_ frame: Data, category: NiuResponseLogCategory) {
            frames += 1
            bytes += frame.count
            switch category {
            case .lengthMismatch, .checksumMismatch, .sequenceMismatch, .ignored: invalid += 1
            default: break
            }
            guard samples.count < 5 else { return }
            let type = frame.count >= 6 ? String(format: "%02X/%02X", frame[frame.startIndex + 4], frame[frame.startIndex + 5]) : CWL("短帧")
            samples.append("\(type) \(frame.count)B")
        }

        var summary: String {
            CWL("完整回包 {1} · {2}B · 残帧 {3}B · 无效或忽略 {4}", [String(describing: (frames)), String(describing: (bytes)), String(describing: (partialBytes)), String(describing: (invalid))]) +
                (samples.isEmpty ? "" : " · " + samples.joined(separator: ", "))
        }
    }

    static let joinAttempts = 3
    // A service-ready BLE reply does not mean the video socket accepted START.
    struct StartFailures {
        private var misses = 0
        private var escalated = false
        mutating func shouldRejoin(ackTimeout: Bool, sentVideo: Bool) -> Bool {
            if sentVideo { self = Self() }
            misses = ackTimeout ? misses + 1 : 0
            guard misses == 2, !escalated else { return false }
            escalated = true
            return true
        }
    }

    // Track incoming CarPlay data, not encoded output (which may repeat a still).
    struct SourceWatch {
        enum Action: Equatable { case wait, probe, restart }
        var video: TimeInterval?
        var feedback: TimeInterval?
        private var suspect: TimeInterval?
        private var lastRestart: TimeInterval?
        private var attempts = 0

        mutating func sample(at now: TimeInterval, event: Bool) -> Action {
            guard let video, attempts < 2 else { return .wait }
            if let lastRestart, now - lastRestart < 30 { return .wait }
            let videoSilent = now - video >= 6
            let controlSilent = feedback.map { now - $0 >= 6 } ?? false
            // Require two independent symptoms. A static screen with live control is normal.
            guard (!event && (controlSilent || videoSilent)) || (controlSilent && videoSilent) else {
                suspect = nil
                return .wait
            }
            guard let first = suspect, now - first <= 5 else {
                suspect = now
                return .probe
            }
            guard now - first >= 1.5 else { return .wait }
            suspect = nil
            attempts += 1
            lastRestart = now
            self.video = nil
            feedback = nil
            return .restart
        }
    }

    // Fork v17: 开热点复查 8 次（上游 4 次实车等不到热点拉起就放弃），
    // 复查耗尽仍 wait/stop/open 时由 Receiver 重新请求开启热点，不直接失败。
    static let restartChecks = 8
    // Before the first video stream exists, a single 408 response can be transient
    // while the iPhone is preparing the session. Track only the current verified
    // control/media attempt, with injected monotonic time, and bound local endpoint
    // rebuilds per startup. A successful reply clears the 408 streak; fresh video
    // stream setup disarms this pre-video policy.
    struct PreVideoRecovery: Equatable, Sendable {
        enum Reason: Equatable, Sendable {
            case consecutiveTimeouts
            case noResponse
        }

        struct Recovery: Equatable, Sendable {
            let reason: Reason
            let stalled: TimeInterval
            let silent: TimeInterval
            let consecutiveTimeouts: Int
            let attempt: Int
        }

        static let minimumStallForTimeouts: TimeInterval = 10
        static let minimumSilenceWithoutResponse: TimeInterval = 15
        static let requiredConsecutiveTimeouts = 2
        static let maximumRebuilds = 2

        private(set) var armed = false
        private(set) var startedAt: TimeInterval?
        private(set) var lastProgressAt: TimeInterval?
        private(set) var lastResponseAt: TimeInterval?
        private(set) var consecutiveTimeouts = 0
        private(set) var rebuilds = 0

        var isArmed: Bool { armed }
        var isExhausted: Bool { rebuilds >= Self.maximumRebuilds }

        mutating func reset() {
            self = Self()
        }

        /// Start or reset one control/media attempt without clearing the startup rebuild cap.
        /// Also used to re-arm pre-video monitoring after a deliberate post-video local rebuild.
        mutating func beginAttempt(at now: TimeInterval) {
            armed = true
            startedAt = now
            lastProgressAt = now
            lastResponseAt = now
            consecutiveTimeouts = 0
        }

        /// Stop pre-video recovery once a video stream starts or the media is torn down.
        mutating func disarm() {
            armed = false
            consecutiveTimeouts = 0
        }

        mutating func recordResponse(status: Int, at now: TimeInterval) {
            guard armed, let startedAt, now >= startedAt else { return }
            if let lastResponseAt, now < lastResponseAt { return }
            lastResponseAt = now
            if status == 408 {
                consecutiveTimeouts += 1
                return
            }
            consecutiveTimeouts = 0
            if (200..<300).contains(status) { lastProgressAt = now }
        }

        func stalled(at now: TimeInterval) -> TimeInterval {
            guard let lastProgressAt else { return 0 }
            return max(0, now - lastProgressAt)
        }

        /// Pure threshold check. Does not consume an attempt until the caller confirms
        /// that the local rebuild actually starts.
        func pendingRecovery(at now: TimeInterval) -> Recovery? {
            guard armed, rebuilds < Self.maximumRebuilds, let startedAt, now >= startedAt else {
                return nil
            }
            let stalled = stalled(at: now)
            let silent = now - (lastResponseAt ?? startedAt)
            let reason: Reason
            if stalled >= Self.minimumStallForTimeouts,
               consecutiveTimeouts >= Self.requiredConsecutiveTimeouts {
                reason = .consecutiveTimeouts
            } else if silent >= Self.minimumSilenceWithoutResponse {
                reason = .noResponse
            } else {
                return nil
            }
            return Recovery(reason: reason, stalled: stalled, silent: silent,
                            consecutiveTimeouts: consecutiveTimeouts, attempt: rebuilds + 1)
        }

        /// Commit one rebuild after it actually started, resetting timing and error state
        /// for the next attempt. The rebuild cap still bounds retries for this startup.
        @discardableResult
        mutating func noteRebuildExecuted(at now: TimeInterval) -> Int {
            rebuilds = min(Self.maximumRebuilds, rebuilds + 1)
            armed = true
            startedAt = now
            lastProgressAt = now
            lastResponseAt = now
            consecutiveTimeouts = 0
            return rebuilds
        }
    }

    static let restartInterval: TimeInterval = 1
    // STOP settling + eight 1.5 s reads + seven delays + one 5 s open request, with scheduling margin.
    static let restartTimeout: TimeInterval = 28

    enum JoinAction { case cancel, verify, manual }
    static func joinAction(hotspotError: Int?) -> JoinAction {
        // NEHotspotConfigurationError raw values, after validating the error domain.
        switch hotspotError {
        case 7: return .cancel                 // userDenied
        case 9, 13: return .verify             // pending, alreadyAssociated
        default: return .manual               // includes internal (8), never apply again
        }
    }

    // Entry to the existing BLE, stable IPv4 and subnet checks. Never infer a
    // dashboard from an unrelated Wi-Fi route that predates the join request.
    struct JoinRecheck {
        let initialLocal: String?
        private(set) var confirmed = false
        private var sawDisconnect = false

        init(initialLocal: String?) { self.initialLocal = initialLocal }

        mutating func observe(local: String?, tapped: Bool) {
            if tapped { confirmed = true }
            if local == nil { sawDisconnect = true }
        }

        func canVerifyHiddenSSID(local: String) -> Bool {
            confirmed || sawDisconnect || local != initialLocal
        }
    }

    // A manual check is valid only for this BLE status revision and Wi-Fi route.
    // Do not turn a missing SSID into a verified network name.
    struct ManualRoute: Equatable, Sendable {
        let local: String
        let server: String
        let revision: UInt64

        static func verified(firstLocal: String?, secondLocal: String?, server: String?,
                             revision: UInt64, previousRevision: UInt64, ready: Bool,
                             candidates: [NiuLocalLinkCandidate]) -> ManualRoute? {
            guard ready, revision != previousRevision, let server, let local = firstLocal,
                  secondLocal == local, NiuDashboardAP.link(server, candidates: candidates)?.address == local
            else { return nil }
            return Self(local: local, server: server, revision: revision)
        }
    }

    enum JoinEvidence {
        case observed(String)
        case manual(ManualRoute)
    }

    // Only a known dashboard endpoint is eligible. Do not enable discovery on this mode.
    static func link(_ server: String, candidates: [NiuLocalLinkCandidate]) -> NiuLocalLinkCandidate? {
        guard NiuIPv4.isValid(server), let ip = NiuIPv4.octets(server),
              !candidates.contains(where: { $0.address == server }) else { return nil }
        let matches = NiuLocalLinkPolicy.routes(candidates, for: .instrumentWiFi).filter {
            NiuIPv4.sameSubnet($0.address, server, prefixLength: $0.prefixLength)
        }
        guard matches.count == 1, let route = matches.first else { return nil }
        let mask = (1 << (32 - route.prefixLength)) - 1
        let host = ip.reduce(0) { ($0 << 8) | $1 } & mask
        return host == 0 || host == mask ? nil : route
    }

    enum RestartAction: Equatable { case open, wait, resume, stop, blocked }
    static func restartAction(status: UInt8?, ready: Bool, server: String?) -> RestartAction {
        switch status {
        case 0: return .open
        case 1: return .wait
        case 2:
            guard ready, let server, NiuIPv4.isValid(server) else { return .stop }
            return .resume
        default: return .stop
        }
    }

    // One output outage, including any TCP reconnects before the next IDR.
    // A missed BLE notification, a changed SSID or a single zero must never
    // be interpreted as an instruction to switch the dashboard into AP mode.
    struct Recovery {
        enum Step: Equatable { case poll, reopen, ready, unavailable, coldStart }
        private var closedSamples = 0
        private var unknownReads = 0
        private(set) var didReopen = false
        // Called only while the original vehicle, grant and session are still live.
        // An unreadable status resets the closed streak, but does not end the first poll.
        mutating func restartStep(_ action: RestartAction, hasServer: Bool, check: Int,
                                  userStart: Bool = false) -> Step {
            guard action != .blocked else { return .unavailable }
            // Only a fresh foreground launch can fall back. Runtime recovery uses observe directly.
            if userStart && action == .stop && !hasServer && check == unknownReads + 1 {
                unknownReads += 1
                if unknownReads == NiuDashboardAP.restartChecks && !didReopen {
                    didReopen = true
                    return .coldStart
                }
            }
            let step = observe(action, hasServer: hasServer)
            if step == .reopen || step == .ready { return step }
            return check < NiuDashboardAP.restartChecks ? .poll : .unavailable
        }

        mutating func observe(_ action: RestartAction, hasServer: Bool) -> Step {
            if action == .open && !hasServer && !didReopen {
                closedSamples += 1
                if closedSamples >= 2 {
                    didReopen = true
                    return .reopen
                }
            } else {
                closedSamples = 0
            }
            switch action {
            case .resume: return hasServer ? .ready : .unavailable
            case .wait, .open: return .poll
            case .stop, .blocked: return .unavailable
            }
        }
    }

    enum StartPlan: Equatable {
        case connected
        case openAndJoin(String)
        case openOnly
    }

    static func startPlan(boundSSID: String?, currentSSID: String?, localReady: Bool,
                          availability: NiuWiFiJoin.DashboardJoinAvailability, recheck: Bool = false) -> StartPlan {
        guard let boundSSID, !boundSSID.isEmpty, boundSSID != NiuNetworkProfile.exampleSSID else {
            return .openOnly
        }
        if !recheck, localReady, currentSSID?.utf8.elementsEqual(boundSSID.utf8) == true {
            return .connected
        }
        guard case .ready(let name) = availability, name.utf8.elementsEqual(boundSSID.utf8) else {
            return .openOnly
        }
        return .openAndJoin(name)
    }

    private static func selectionKey(_ defaults: UserDefaults) -> String {
        let model = NiuModelStore.load(defaults: defaults)
        // Keep the existing NX Pro preference without enabling it for other presets.
        let scope = model == .nxPro2025 ? "nxPro2025" : (model?.rawValue ?? "unassigned")
        return "niuVideo.link.\(scope).bluetoothAP"
    }

    static func setSelected(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: selectionKey(defaults))
    }

    static var title: String { CWL("兼容 Wi-Fi") }

    static func selected(defaults: UserDefaults = .standard) -> Bool {
        // v16: NX Pro 2025 只走兼容 Wi-Fi。普通仪表 Wi-Fi（countdown）实车
        // 关键帧 93–119KB、仪表零确认/会话被关且重试刷屏，禁止误入该路径。
        if NiuModelStore.load(defaults: defaults) == .nxPro2025 {
            return NiuWifiLinkSettings.load(defaults: defaults).mode == .instrumentWiFi
        }
        return defaults.bool(forKey: selectionKey(defaults)) &&
            NiuWifiLinkSettings.load(defaults: defaults).mode == .instrumentWiFi
    }

    // In the official NX Pro response byte 2 contains the field size (0x28).
    // Limit normalization to the observed AP record, never external WLAN data.
    static func status(_ data: Data) -> Data? {
        var bytes = Array(data)
        guard bytes.count == 40, bytes.starts(with: [0x4e, 0x57, 0x28, 1]),
              bytes[8] == 2, bytes[9] <= 2, bytes.dropFirst(10).allSatisfy({ $0 == 0 }) else { return nil }
        if bytes[4...7].allSatisfy({ $0 == 0 }) {
            guard bytes[9] != 2 else { return nil }
            return Data([0x4e, 0x57, 0, 2, bytes[9]] + [UInt8](repeating: 0, count: 35))
        }
        bytes[2] = 0
        let result = Data(bytes)
        guard case .success(let snapshot) = NiuProjectionStatusDecoder.decodePartial(result),
              snapshot.serverIPv4 != nil else { return nil }
        return result
    }
}

/// 保存的连接方式与每种方式各自的目标 IPv4。
///
/// 原有「仪表 Wi-Fi」沿用已有键 `niuAddress`，切换其他方式不会写入该键，
/// 因此升级后已保存的仪表地址不会被覆盖。
struct NiuWifiLinkSettings: Equatable, Sendable {
    static let modeKey = "niuVideo.link.mode"
    /// 原有键；只能由「仪表 Wi-Fi」方式写入。
    static let dashboardTargetKey = "niuAddress"
    static let networkValidationDisabledKey = "niuVideo.link.validationDisabled"
    static let localAddressOverrideKey = "niuVideo.link.localAddress"
    static let defaultDashboardTarget = "192.168.1.1"

    static func targetKey(for mode: NiuWifiLinkMode) -> String {
        switch mode {
        case .instrumentWiFi: return dashboardTargetKey
        case .phoneHotspot: return "niuVideo.link.phoneHotspot.target"
        case .joinedNetwork: return "niuVideo.link.joinedNetwork.target"
        case .wifiDirectP2P: return "niuVideo.link.p2p.target"
        }
    }

    private(set) var mode: NiuWifiLinkMode
    private var targets: [NiuWifiLinkMode: String]
    /// 测试开关：默认关闭，开启后跳过本机 IPv4 / 路由校验（仍保留 IPv4 格式校验）。
    var networkValidationDisabled: Bool = false
    /// 关闭网络校验时使用的本机 IPv4；留空表示仍自动读取。
    var localAddressOverride: String = ""

    /// 仅当开关打开且手填了合法 IPv4 时才覆盖本机地址。
    var manualLocalAddress: String? {
        guard networkValidationDisabled else { return nil }
        let trimmed = localAddressOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        return NiuIPv4.isValid(trimmed) ? trimmed : nil
    }

    init(mode: NiuWifiLinkMode = .instrumentWiFi,
         targets: [NiuWifiLinkMode: String] = [:]) {
        self.mode = mode.currentMode
        self.targets = targets
    }

    func target(for mode: NiuWifiLinkMode) -> String {
        if let stored = targets[mode] { return stored }
        return mode == .instrumentWiFi ? Self.defaultDashboardTarget : ""
    }

    mutating func setTarget(_ target: String, for mode: NiuWifiLinkMode) {
        targets[mode] = target.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func select(mode: NiuWifiLinkMode) {
        self.mode = mode.currentMode
    }

    static func load(defaults: UserDefaults = .standard) -> NiuWifiLinkSettings {
        let raw = (defaults.object(forKey: modeKey) as? NSNumber)?.intValue
        let saved = raw.flatMap(NiuWifiLinkMode.init(rawValue:)) ?? .instrumentWiFi
        let mode = saved.currentMode
        if saved != mode {
            // Preserve manual dashboard settings. Do not copy a group owner IP or
            // unscoped SSID into a different vehicle's dashboard binding.
            if saved == .wifiDirectP2P {
                defaults.set(true, forKey: NiuModelStore.legacyDirectSelectionKey)
            }
            defaults.set(mode.rawValue, forKey: modeKey)
            defaults.removeObject(forKey: NiuModelStore.autoP2PKey)
            defaults.removeObject(forKey: NiuModelStore.previousLinkModeKey)
        }
        var settings = NiuWifiLinkSettings(mode: mode)
        for linkMode in NiuWifiLinkMode.allCases {
            if let stored = defaults.string(forKey: targetKey(for: linkMode)) {
                settings.setTarget(stored, for: linkMode)
            }
        }
        if let stored = defaults.object(forKey: Self.networkValidationDisabledKey) as? NSNumber {
            settings.networkValidationDisabled = stored.boolValue
        }
        settings.localAddressOverride = defaults.string(forKey: Self.localAddressOverrideKey) ?? ""
        return settings
    }

    func saveMode(defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: Self.modeKey)
    }

    /// 只写该方式自己的键；跨方式切换时不会互相覆盖。
    func saveTarget(for mode: NiuWifiLinkMode, defaults: UserDefaults = .standard) {
        defaults.set(target(for: mode), forKey: Self.targetKey(for: mode))
    }

    func saveNetworkValidation(defaults: UserDefaults = .standard) {
        defaults.set(networkValidationDisabled, forKey: Self.networkValidationDisabledKey)
        defaults.set(localAddressOverride, forKey: Self.localAddressOverrideKey)
    }

    func save(defaults: UserDefaults = .standard) {
        saveMode(defaults: defaults)
        saveTarget(for: mode, defaults: defaults)
        saveNetworkValidation(defaults: defaults)
    }

    /// 手动地址 > 本次读取地址 > 仪表 Wi-Fi 当前网关 > P2P 回退；兼容 P2P 的留空回退优先当前 Wi-Fi 网关，
    /// 无可用网关才用 192.168.1.1；其他方式留空返回 nil。
    func resolution(for mode: NiuWifiLinkMode,
                    transient: String? = nil,
                    compatibleP2PPrimaryGateway: String? = nil,
                    dashboardGateway: String? = nil) -> NiuResolvedLinkTarget? {
        NiuLinkTargetResolver.resolve(mode: mode, manual: target(for: mode), transient: transient,
                                      compatibleP2PPrimaryGateway: compatibleP2PPrimaryGateway,
                                      dashboardGateway: dashboardGateway)
    }

    func validation(for mode: NiuWifiLinkMode,
                    transient: String? = nil,
                    compatibleP2PPrimaryGateway: String? = nil,
                    dashboardGateway: String? = nil) -> NiuWifiTargetValidation {
        guard let resolved = resolution(for: mode, transient: transient,
                                        compatibleP2PPrimaryGateway: compatibleP2PPrimaryGateway,
                                        dashboardGateway: dashboardGateway) else {
            return mode.requiresExplicitTarget ? .missing : .optionalAndEmpty
        }
        if let issue = NiuIPv4.issue(resolved.value, allowEmpty: false) {
            return .invalid(issue)
        }
        return .valid(resolved.value)
    }

    /// 仪表 Wi-Fi 留空时优先使用当前 Wi-Fi 网关，无可用网关才用固定默认值。
    func resolvedTarget(for mode: NiuWifiLinkMode, gateway: String?) -> String? {
        switch validation(for: mode, dashboardGateway: gateway) {
        case .valid(let value): return value
        case .optionalAndEmpty: return mode == .instrumentWiFi ? Self.defaultDashboardTarget : gateway
        case .missing, .invalid: return nil
        }
    }
}

enum NiuWifiTargetValidation: Equatable, Sendable {
    case valid(String)
    /// 原有仪表 Wi-Fi 模式允许留空，使用默认仪表地址。
    case optionalAndEmpty
    case missing
    case invalid(NiuIPv4Issue)

    var isUsable: Bool {
        switch self {
        case .valid, .optionalAndEmpty: return true
        case .missing, .invalid: return false
        }
    }

    var message: String? {
        switch self {
        case .valid, .optionalAndEmpty: return nil
        case .missing:
            return CWL("尚未填写该连接方式下的仪表 IPv4；不会猜测设备或回退到其他方式。")
        case .invalid(let issue):
            return issue.message
        }
    }
}

/// Local Wi-Fi history for one vehicle/model/mode. Only the network name,
/// open-network flag, confirmation flag and a timestamp are stored; passwords
/// stay exclusively in `WiFiCredentials` (Keychain or process memory).
struct NiuWLANHistoryEntry: Codable, Equatable, Sendable {
    let ssid: String
    let isOpen: Bool
    let confirmedSuccess: Bool
    let updatedAt: TimeInterval
}

enum NiuWLANFallback: Equatable, Sendable {
    case restored(String)
    case manualRetry
}

enum NiuDashboardHotspotMatch: Equatable, Sendable {
    case none
    case unique(String)
    case multiple([String])
}

enum NiuWLANHistory {
    static let maxEntries = 10
    private static let storageKey = "niu.wlan.history.v1"
    private struct Payload: Codable {
        var scopes: [String: [NiuWLANHistoryEntry]] = [:]
    }

    private static func scopeHash(_ value: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: max(0, 16 - hex.count)) + hex
    }

    /// Hashed bound-vehicle/model/mode scope. Only a reliable bound-peer digest
    /// is accepted; a display label or same-name vehicle never forms a scope.
    static func scope(boundPeerDigest: String, model: String, mode: NiuWifiLinkMode) -> String? {
        let digest = boundPeerDigest.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !digest.isEmpty, !model.isEmpty else { return nil }
        return scopeHash("v1\u{1F}\(digest)\u{1F}\(model)\u{1F}\(mode.rawValue)")
    }

    /// Only an explicitly saved local preset for an instrument/configured WLAN
    /// mode may enter local history; temporary credentials are excluded.
    static func canRecordSaved(mode: NiuWifiLinkMode, boundPeerDigest: String?,
                               ssid: String?, presetExists: Bool, isTemporary: Bool) -> Bool {
        guard mode == .instrumentWiFi || mode == .joinedNetwork,
              let digest = boundPeerDigest, !digest.isEmpty,
              let ssid, !ssid.isEmpty, presetExists, !isTemporary else { return false }
        return true
    }

    /// Confirmed success needs the saved bound preset actually in use on the
    /// current joined Wi-Fi; observe/reuse replies or old bindings never suffice.
    static func canRecordSuccess(mode: NiuWifiLinkMode, boundPeerDigest: String?,
                                 ssid: String?, presetExists: Bool, isTemporary: Bool,
                                 boundSSID: String?, scopedHistoryContains: Bool,
                                 currentNetworkSSID: String?) -> Bool {
        guard canRecordSaved(mode: mode, boundPeerDigest: boundPeerDigest, ssid: ssid,
                             presetExists: presetExists, isTemporary: isTemporary),
              let ssid, let boundSSID, boundSSID.utf8.elementsEqual(ssid.utf8),
              scopedHistoryContains,
              let current = currentNetworkSSID,
              current.utf8.elementsEqual(ssid.utf8) else { return false }
        return true
    }

    /// Async confirmation callbacks may finish after the bound vehicle/model/
    /// mode scope or the saved preset's open/security flag changed. Only the
    /// exact original scope and original open state may be marked confirmed.
    static func canCommitConfirmedSuccess(scopeNow: String?, expectedScope: String,
                                          presetNowIsOpen: Bool?, expectedIsOpen: Bool) -> Bool {
        guard let scopeNow, let presetNowIsOpen,
              !expectedScope.isEmpty else { return false }
        return scopeNow == expectedScope && presetNowIsOpen == expectedIsOpen
    }

    static func entries(scope: String, defaults: UserDefaults = .standard) -> [NiuWLANHistoryEntry] {
        guard let data = defaults.data(forKey: storageKey),
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              let values = payload.scopes[scope] else { return [] }
        return Array(values.prefix(maxEntries))
    }

    private static func write(_ values: [NiuWLANHistoryEntry], scope: String,
                              defaults: UserDefaults = .standard) {
        var payload = Payload()
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(Payload.self, from: data) {
            payload = decoded
        }
        if values.isEmpty {
            payload.scopes.removeValue(forKey: scope)
        } else {
            payload.scopes[scope] = Array(values.prefix(maxEntries))
        }
        if let data = try? JSONEncoder().encode(payload) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private static func record(ssid: String, isOpen: Bool, confirmed: Bool, scope: String,
                               at now: TimeInterval, defaults: UserDefaults) {
        guard !ssid.isEmpty, (1...32).contains(ssid.utf8.count) else { return }
        let previous = entries(scope: scope, defaults: defaults)
        let priorConfirmed = previous.first { $0.ssid == ssid }?.confirmedSuccess ?? false
        var values = previous.filter { $0.ssid != ssid }
        values.insert(NiuWLANHistoryEntry(ssid: ssid, isOpen: isOpen,
                                          confirmedSuccess: confirmed || priorConfirmed,
                                          updatedAt: now), at: 0)
        write(values, scope: scope, defaults: defaults)
    }

    /// User explicitly saved/bound this network; it is not yet a confirmed success.
    static func recordSaved(ssid: String, isOpen: Bool, scope: String,
                            at now: TimeInterval = Date().timeIntervalSince1970,
                            defaults: UserDefaults = .standard) {
        record(ssid: ssid, isOpen: isOpen, confirmed: false, scope: scope, at: now, defaults: defaults)
    }

    /// Only call after verified vehicle/network readiness, never for a mere
    /// request acceptance or an unvalidated address.
    static func recordConfirmedSuccess(ssid: String, isOpen: Bool, scope: String,
                                       at now: TimeInterval = Date().timeIntervalSince1970,
                                       defaults: UserDefaults = .standard) {
        record(ssid: ssid, isOpen: isOpen, confirmed: true, scope: scope, at: now, defaults: defaults)
    }

    static func remove(ssid: String, scope: String, defaults: UserDefaults = .standard) {
        let values = entries(scope: scope, defaults: defaults).filter { $0.ssid != ssid }
        write(values, scope: scope, defaults: defaults)
    }

    static func clear(scope: String, defaults: UserDefaults = .standard) {
        write([], scope: scope, defaults: defaults)
    }

    /// Changing or resaving a preset invalidates its previous confirmed marker.
    static func invalidateConfirmed(ssid: String, defaults: UserDefaults = .standard) {
        guard let data = defaults.data(forKey: storageKey),
              var payload = try? JSONDecoder().decode(Payload.self, from: data) else { return }
        var changed = false
        for scope in Array(payload.scopes.keys) {
            guard var values = payload.scopes[scope] else { continue }
            var scopeChanged = false
            for index in values.indices where values[index].ssid == ssid && values[index].confirmedSuccess {
                let old = values[index]
                values[index] = NiuWLANHistoryEntry(ssid: old.ssid, isOpen: old.isOpen,
                                                    confirmedSuccess: false, updatedAt: old.updatedAt)
                scopeChanged = true
            }
            if scopeChanged {
                payload.scopes[scope] = values
                changed = true
            }
        }
        guard changed, let encoded = try? JSONEncoder().encode(payload) else { return }
        defaults.set(encoded, forKey: storageKey)
    }

    static func rename(_ old: String, to new: String, isOpen: Bool, defaults: UserDefaults = .standard) {
        guard old != new, let data = defaults.data(forKey: storageKey),
              var payload = try? JSONDecoder().decode(Payload.self, from: data) else { return }
        for scope in Array(payload.scopes.keys) {
            guard let entries = payload.scopes[scope], entries.contains(where: { $0.ssid == old }) else { continue }
            payload.scopes[scope] = entries.filter { $0.ssid != new }.map { entry in
                entry.ssid == old ? NiuWLANHistoryEntry(ssid: new, isOpen: isOpen,
                    confirmedSuccess: false, updatedAt: entry.updatedAt) : entry
            }
        }
        if let encoded = try? JSONEncoder().encode(payload) { defaults.set(encoded, forKey: storageKey) }
    }

    /// Remove a deleted local preset from every vehicle/model/mode history bucket.
    static func forget(ssid: String, defaults: UserDefaults = .standard) {
        guard let data = defaults.data(forKey: storageKey),
              var payload = try? JSONDecoder().decode(Payload.self, from: data) else { return }
        var changed = false
        for scope in Array(payload.scopes.keys) {
            guard let values = payload.scopes[scope] else { continue }
            let filtered = values.filter { $0.ssid != ssid }
            if filtered.count != values.count {
                changed = true
                if filtered.isEmpty { payload.scopes.removeValue(forKey: scope) }
                else { payload.scopes[scope] = filtered }
            }
        }
        guard changed, let encoded = try? JSONEncoder().encode(payload) else { return }
        defaults.set(encoded, forKey: storageKey)
    }

    /// Failure fallback only restores an existing valid local choice different
    /// from the failed one; otherwise it asks for a manual retry. It never sends
    /// credentials or changes the vehicle session by itself.
    static func fallback(entries: [NiuWLANHistoryEntry], failedSSID: String?,
                         isUsable: (NiuWLANHistoryEntry) -> Bool) -> NiuWLANFallback {
        if let candidate = entries.first(where: { $0.ssid != failedSSID && isUsable($0) }) {
            return .restored(candidate.ssid)
        }
        return .manualRetry
    }

    /// Dashboard hotspot candidates are scoped by vehicle/model/mode first. A
    /// single encrypted local preset may be offered; multiple candidates need an
    /// explicit choice, and no candidate requires selection/scan/manual input.
    static func matchDashboardHotspot(entries: [NiuWLANHistoryEntry],
                                      encryptedPresetSSIDs: [String]) -> NiuDashboardHotspotMatch {
        let available = Set(encryptedPresetSSIDs)
        let candidates = Array(Set(entries.filter { !$0.isOpen && available.contains($0.ssid) }.map(\.ssid))).sorted()
        switch candidates.count {
        case 0: return .none
        case 1: return .unique(candidates[0])
        default: return .multiple(candidates)
        }
    }
}

// MARK: - 车辆上报的 Wi-Fi 投屏状态（只读）

/// Decoded `db_wifi_projection_info` status. The provider decodes the fields;
/// this type only carries them and never parses GATT bytes.
enum NiuHotspotState: String, Equatable, Sendable {
    case unknown
    case disconnected
    case connecting
    case failed
    case connected

    /// 0 disconnected, 1 connecting, 2 failed, 3 connected; anything else unknown.
    static func decode(_ rawStatus: Int) -> NiuHotspotState {
        switch rawStatus {
        case 0: return .disconnected
        case 1: return .connecting
        case 2: return .failed
        case 3: return .connected
        default: return .unknown
        }
    }

    var title: String {
        switch self {
        case .unknown: return CWL("未知")
        case .disconnected: return CWL("未连接")
        case .connecting: return CWL("连接中")
        case .failed: return CWL("失败")
        case .connected: return CWL("已连接")
        }
    }
}

struct NiuWiFiProjectionInfo: Equatable, Sendable {
    let serverIPv4: String?
    let hotspotState: NiuHotspotState
    let tcpReady: Bool

    let phoneTCPCandidate: Bool

    init(serverIPv4: String?, hotspotState: NiuHotspotState, tcpReady: Bool, phoneTCPCandidate: Bool = false) {
        self.phoneTCPCandidate = phoneTCPCandidate
        self.serverIPv4 = serverIPv4
        self.hotspotState = hotspotState
        self.tcpReady = tcpReady
    }
}

/// Explicitly injected, already-authorized read-only projection status source.
protocol NiuWiFiProjectionInfoSource: AnyObject {
    var projectionConnectionGeneration: UInt32 { get }
    var projectionInfoReady: Bool { get }
    /// Latest decoded `db_wifi_projection_info`; nil when the vehicle has not reported one.
    func currentWiFiProjectionInfo() -> NiuWiFiProjectionInfo?
}

/// Separate from the read-only status capability. Only the authorized owner
/// of the current projection source can opt into transmitting credentials.
struct NiuNetworkProfile: CustomStringConvertible, CustomDebugStringConvertible {
    static let exampleSSID = "NIU Link+ XXXXXX"

    static func newSSID(mode: NiuWifiLinkMode?, initial: String? = nil) -> String {
        if let initial, !initial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return initial }
        return mode == .instrumentWiFi ? exampleSSID : ""
    }

    let ssid: String
    let password: String
    var description: String { "<Wi-Fi>" }
    var debugDescription: String { description }
    var valid: Bool {
        ssid != Self.exampleSSID && (1...32).contains(ssid.utf8.count) &&
        !ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !ssid.utf8.contains(0) &&
        (8...63).contains(password.utf8.count) && password.utf8.allSatisfy { (32...126).contains($0) }
    }
}

struct NiuPhoneHotspotProfile: Equatable, Sendable, CustomStringConvertible {
    let name: String
    let password: String

    init(name: String, password: String) {
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.password = password
    }

    var valid: Bool {
        !name.isEmpty && name != NiuNetworkProfile.exampleSSID &&
            (1...32).contains(name.utf8.count) && !name.utf8.contains(0) &&
            (8...63).contains(password.utf8.count) &&
            password.utf8.allSatisfy { (32...126).contains($0) }
    }

    var networkProfile: NiuNetworkProfile {
        NiuNetworkProfile(ssid: name, password: password)
    }

    func matches(_ other: NiuNetworkProfile) -> Bool {
        name == other.ssid && password == other.password
    }

    var description: String { CWL("<手机热点>") }
}

enum NiuNetworkRequest {
    case prepareDashboard
    case joinPhoneHotspot(NiuNetworkProfile)
    case joinConfiguredNetwork(NiuNetworkProfile)
}

/// Dashboard AP pre-read decision. Only explicit idle (TCP=0, hotspot=0) may
/// submit a prepare write. Existing services or joining states return a
/// read-only reply that is acknowledged for polling but never accepted as an
/// "open hotspot" request or approved for automatic switch/start.
enum NiuDashboardPrepareDecision: Equatable, Sendable {
    case submit
    case observe
    case reuse
    case reject

    static func decide(_ preflight: NiuProjectionStatusDecoder.HotspotPreflight)
        -> NiuDashboardPrepareDecision {
        switch preflight {
        case .submit: return .submit
        case .observe: return .observe
        case .reuse: return .reuse
        case .reject: return .reject
        }
    }
}

/// External (phone hotspot / configured network) submission pre-read. Only a
/// complete, strict connected+TCP snapshot may reuse an existing configuration;
/// AP-only TCP=2 evidence without the full hotspot/address snapshot stays
/// read-only observation and never gains auto-start approval.
enum NiuExternalNetworkPreflightDecision: Equatable, Sendable {
    case submit
    case observe
    case reuse
    case reject

    static func decide(_ preflight: NiuProjectionStatusDecoder.HotspotPreflight,
                       strictReportsReady: Bool) -> NiuExternalNetworkPreflightDecision {
        switch preflight {
        case .submit: return .submit
        case .observe: return .observe
        case .reuse: return strictReportsReady ? .reuse : .observe
        case .reject: return .reject
        }
    }
}

enum NiuNetworkReply {
    case dashboardReady(NiuNetworkProfile)
    case dashboardRequested
    // Explicit restart of a bound AP. The initial read must include its server,
    // and the caller must still poll again before joining or starting video.
    case dashboardResumed
    case observing, reusing
    case channelOccupied
    case bluetoothOccupied
    case statusCode(Int)
    case abnormal(Int)
    case accepted
    case rejected
}

/// Poll only the route chosen by the connected adapter. A cloud flag alone
/// cannot select the route. The deadline never restarts on a phase change.
enum NiuNetworkBusyKind: Equatable, Sendable {
    case wifiChannel
    case bluetooth
    case vehicle
}

/// Pure classification of protocol 20/21 network replies. Only an explicit
/// acceptance or an already-online reuse may lead to an automatic start after
/// provisioning; unknown status codes only trigger status polling.
enum NiuNetworkReplyDecision: Equatable, Sendable {
    case accepted
    case reuse
    case observing
    case unknownStatus(Int)
    case busy(NiuNetworkBusyKind)
    case rejected
    case abnormal(Int)
    case incompatible

    var acknowledgesRequest: Bool {
        switch self {
        case .accepted, .reuse, .observing, .unknownStatus(_): return true
        case .busy(_), .rejected, .abnormal(_), .incompatible: return false
        }
    }

    var mayAutoStartAfterReady: Bool {
        self == .accepted || self == .reuse
    }
}

extension NiuNetworkReply {
    func decision(for mode: NiuWifiLinkMode) -> NiuNetworkReplyDecision {
        switch (mode, self) {
        case (.instrumentWiFi, .dashboardReady(let profile)):
            return profile.valid ? .accepted : .incompatible
        case (.instrumentWiFi, .dashboardRequested),
             (.phoneHotspot, .accepted), (.joinedNetwork, .accepted):
            return .accepted
        case (.instrumentWiFi, .dashboardResumed), (.phoneHotspot, .reusing), (.joinedNetwork, .reusing):
            return .reuse
        case (.phoneHotspot, .observing), (.joinedNetwork, .observing),
             // Dashboard pre-read: existing service / joining only enters
             // read-only polling. It is acknowledged but never approved as an
             // accepted request, an automatic network switch or an auto start.
             (.instrumentWiFi, .observing), (.instrumentWiFi, .reusing):
            return .observing
        case (_, .statusCode(let code)):
            return .unknownStatus(code)
        case (_, .channelOccupied):
            return .busy(.wifiChannel)
        case (_, .bluetoothOccupied):
            return .busy(.bluetooth)
        case (_, .rejected):
            return .rejected
        case (_, .abnormal(let code)):
            return .abnormal(code)
        default:
            return .incompatible
        }
    }
}

/// Evidence required before a clean-write `.observing` phone-hotspot reply may
/// approve one automatic start. It is separate from `mayAutoStartAfterReady`:
/// ordinary observing, unknown status, errors, busy and stale data never pass.
struct NiuPhoneHotspotEarlyStartEvidence: Equatable, Sendable {
    let userConfirmed: Bool
    let activePhoneHotspotCompatibilityRequest: Bool
    let freshFullyParsedVehicleState: Bool
    let sameAuthenticatedVehicleAndSession: Bool
    let eligibleMatchingHotspotSubnet: Bool
    let validTarget: Bool
    let tcpReady: Bool
    var canProbePhoneTCP = false
}

enum NiuPhoneHotspotEarlyStartPolicy {
    static func permits(_ evidence: NiuPhoneHotspotEarlyStartEvidence) -> Bool {
        evidence.userConfirmed &&
            evidence.activePhoneHotspotCompatibilityRequest &&
            evidence.freshFullyParsedVehicleState &&
            evidence.sameAuthenticatedVehicleAndSession &&
            evidence.eligibleMatchingHotspotSubnet &&
            evidence.validTarget &&
            (evidence.tcpReady || evidence.canProbePhoneTCP)
    }

    /// Builds evidence only from a complete, parsed phone-hotspot state and an
    /// eligible tethering route. Missing/partial/foreign state stays false.
    static func evidence(userConfirmed: Bool,
                         mode: NiuWifiLinkMode,
                         activeCompatibilityRequest: Bool,
                         freshFullyParsedVehicleState: Bool,
                         sameAuthenticatedVehicleAndSession: Bool,
                         info: NiuWiFiProjectionInfo?,
                         candidates: [NiuLocalLinkCandidate]) -> NiuPhoneHotspotEarlyStartEvidence {
        let target = info?.serverIPv4?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let validTarget = info != nil && NiuIPv4.isValid(target)
        let tcpReady = info?.hotspotState == .connected && info?.tcpReady == true
        let matchingSubnet = validTarget &&
            NiuDiscoveredDashboard.link(for: target, mode: .phoneHotspot, candidates: candidates) != nil
        return NiuPhoneHotspotEarlyStartEvidence(
            userConfirmed: userConfirmed,
            activePhoneHotspotCompatibilityRequest: mode == .phoneHotspot && activeCompatibilityRequest,
            freshFullyParsedVehicleState: freshFullyParsedVehicleState,
            sameAuthenticatedVehicleAndSession: sameAuthenticatedVehicleAndSession,
            eligibleMatchingHotspotSubnet: matchingSubnet,
            validTarget: validTarget,
            tcpReady: tcpReady,
            canProbePhoneTCP: info?.phoneTCPCandidate == true && info?.hotspotState != .failed)
    }
}

/// Pure token-guarded bounded recovery for a phone-hotspot compatibility poll
/// interrupted by a BLE drop. It permits only same-device reconnect attempts
/// (800 ms delay, at most 4 attempts), never retries credentials and stops on
/// cancellation or authorization rejection. Callers still re-subscribe,
/// re-authorize, verify identity and resume read-only polling after a grant.
struct NiuPhoneHotspotRecovery: Equatable, Sendable {
    static let retryDelay: TimeInterval = 0.8
    static let maxAttempts = 4
    static let attemptTimeout: TimeInterval = 8

    enum Phase: Equatable, Sendable {
        case idle
        case armed
        case waiting
        case connecting
        case waitingAuthorization
        case resumed
        case exhausted
        case cancelled
    }

    private(set) var phase: Phase = .idle
    private(set) var currentToken: UInt64 = 0
    private(set) var attemptCount: Int = 0
    private(set) var boundIdentity: String?
    private(set) var lastFailure: String?
    private(set) var deadline: TimeInterval?
    private var nextAttemptAt: TimeInterval = 0

    var isRecovering: Bool {
        phase == .waiting || phase == .connecting || phase == .waitingAuthorization
    }

    func isCurrent(_ token: UInt64) -> Bool {
        token != 0 && token == currentToken
    }

    @discardableResult
    mutating func arm(identity: String, deadline: TimeInterval? = nil) -> Bool {
        let clean = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            cancel(reason: nil)
            return false
        }
        self.deadline = deadline
        currentToken &+= 1
        boundIdentity = clean
        attemptCount = 0
        lastFailure = nil
        nextAttemptAt = 0
        phase = .armed
        return true
    }

    /// A resumed transaction may drop again: keep the original attempt count
    /// and deadline instead of granting a fresh retry budget.
    @discardableResult
    mutating func beginAfterDisconnect(at now: TimeInterval, allowed: Bool) -> Bool {
        guard allowed, boundIdentity != nil, phase == .armed || phase == .resumed else { return false }
        if let deadline, now >= deadline { return false }
        guard attemptCount < Self.maxAttempts else {
            currentToken &+= 1
            phase = .exhausted
            return false
        }
        currentToken &+= 1
        lastFailure = nil
        nextAttemptAt = now + Self.retryDelay
        phase = .waiting
        return true
    }

    func delayRemaining(at now: TimeInterval) -> TimeInterval {
        guard phase == .waiting else { return -1 }
        let next = deadline.map { min(nextAttemptAt, $0) } ?? nextAttemptAt
        return max(0, next - now)
    }

    mutating func nextAttempt(at now: TimeInterval) -> (token: UInt64, attempt: Int, identity: String)? {
        guard phase == .waiting, now >= nextAttemptAt else { return nil }
        if let deadline, now >= deadline {
            currentToken &+= 1
            phase = .exhausted
            return nil
        }
        guard attemptCount < Self.maxAttempts, let identity = boundIdentity else {
            currentToken &+= 1
            phase = .exhausted
            return nil
        }
        currentToken &+= 1
        attemptCount += 1
        phase = .connecting
        return (currentToken, attemptCount, identity)
    }

    @discardableResult
    mutating func connected(token: UInt64) -> Bool {
        guard token == currentToken, phase == .connecting else { return false }
        phase = .waitingAuthorization
        return true
    }

    @discardableResult
    mutating func authorized(token: UInt64) -> Bool {
        guard token == currentToken, phase == .waitingAuthorization else { return false }
        lastFailure = nil
        phase = .resumed
        return true
    }

    /// Connection/notification failures are retryable while attempts remain.
    @discardableResult
    mutating func failAttempt(token: UInt64, at now: TimeInterval, reason: String? = nil) -> Bool {
        guard token == currentToken,
              phase == .connecting || phase == .waitingAuthorization else { return false }
        lastFailure = reason
        currentToken &+= 1
        guard attemptCount < Self.maxAttempts else {
            phase = .exhausted
            return false
        }
        let next = now + Self.retryDelay
        if let deadline, next >= deadline {
            phase = .exhausted
            return false
        }
        nextAttemptAt = next
        phase = .waiting
        return true
    }

    /// Explicit authorization rejection is terminal for this recovery window.
    mutating func rejectAuthorization(token: UInt64, reason: String? = nil) {
        guard token == currentToken,
              phase == .connecting || phase == .waitingAuthorization else { return }
        lastFailure = reason
        currentToken &+= 1
        phase = .cancelled
    }

    mutating func cancel(reason: String? = nil) {
        currentToken &+= 1
        boundIdentity = nil
        attemptCount = 0
        lastFailure = reason
        deadline = nil
        nextAttemptAt = 0
        phase = .cancelled
    }
}

/// Only verified BLE abnormal replies use this legacy hex mapping. Ordinary
/// business status codes (statusCode) never map here even when numerically equal.
enum NiuBleAbnormalReply {
    static func hint(for code: Int) -> String? {
        switch code {
        case 0x04: return CWL("蓝牙业务超时")
        case 0x08: return CWL("蓝牙帧结构异常")
        case 0x10: return CWL("蓝牙无数据")
        case 0x20: return CWL("蓝牙指令未定义")
        default: return nil
        }
    }

    static func description(for code: Int) -> String {
        let raw = String(format: "0x%02X", code)
        if let hint = hint(for: code) {
            return CWL("异常状态码 {1}（{2}，{3}）", [String(code), raw, hint])
        }
        return CWL("异常状态码 {1}（{2}）", [String(code), raw])
    }
}

enum NiuNetworkWaitRoute {
    case hotspot, tcp, phoneHotspotCompatibility
    var budget: TimeInterval {
        switch self {
        case .tcp: return 30
        case .hotspot: return 20
        case .phoneHotspotCompatibility: return NiuPhoneHotspotCompatibility.pollBudget
        }
    }
    func delay(first: Bool) -> TimeInterval {
        switch self {
        case .tcp: return first ? 2 : 0.5
        case .hotspot: return 1
        case .phoneHotspotCompatibility: return NiuPhoneHotspotCompatibility.pollInterval
        }
    }
}

extension NiuAuthorizedNetworkSetup {
    var networkWaitRoute: NiuNetworkWaitRoute { .hotspot }
}

protocol NiuAuthorizedNetworkSetup: AnyObject {
    var networkWaitRoute: NiuNetworkWaitRoute { get }
    /// A non-secret, recognizable name for the connected vehicle.
    var setupVehicleName: String { get }
    /// Advance only after publishing a fresh response from this setup transaction.
    var networkStatusRevision: UInt64 { get }
    func supportsSetup(_ mode: NiuWifiLinkMode) -> Bool
    /// Must recheck the authorized generation and navigation slot at submission.
    /// Complete on the main queue only after the matching vehicle reply.
    func submitNetwork(_ request: NiuNetworkRequest, generation: UInt32,
                       completion: @escaping (NiuNetworkReply) -> Void)
    /// Request fresh hotspot/TCP events through the same projection source.
    func refreshNetworkStatus(generation: UInt32)
}

final class NiuNetworkSetupAttempt {
    let mode: NiuWifiLinkMode
    private(set) var generation: UInt32
    private(set) var submitted = false
    private(set) var acknowledged = false
    /// Only explicit acceptance/reuse approves an automatic start; observing and
    /// unknown status codes merely acknowledge the reply for read-only polling.
    private(set) var startApproved = false
    private(set) var startClaimed = false
    private(set) var earlyPhoneHotspotObservingApproved = false
    private(set) var replyDecision: NiuNetworkReplyDecision?
    private var completed = false
    init(mode: NiuWifiLinkMode, generation: UInt32) {
        self.mode = mode
        self.generation = generation
    }

    func request(_ profile: NiuNetworkProfile?, active: UInt32) -> NiuNetworkRequest? {
        guard !submitted, generation > 0, generation == active else { return nil }
        let request: NiuNetworkRequest
        switch mode {
        case .instrumentWiFi:
            guard profile == nil else { return nil }
            request = .prepareDashboard
        case .phoneHotspot, .joinedNetwork:
            guard let profile, profile.valid else { return nil }
            request = mode == .phoneHotspot ? .joinPhoneHotspot(profile) : .joinConfiguredNetwork(profile)
        case .wifiDirectP2P: return nil
        }
        submitted = true
        return request
    }

    func accept(_ reply: NiuNetworkReply, active: UInt32) -> Bool {
        guard submitted, !completed, generation == active else { return false }
        completed = true
        let decision = reply.decision(for: mode)
        guard decision.acknowledgesRequest else { return false }
        acknowledged = true
        replyDecision = decision
        startApproved = decision.mayAutoStartAfterReady
        return true
    }

    /// Early `.observing` approval is additional and explicit: it never changes
    /// mayAutoStartAfterReady and requires every strict compatibility evidence bit.
    @discardableResult
    func authorizePhoneHotspotObservingStart(_ evidence: NiuPhoneHotspotEarlyStartEvidence) -> Bool {
        guard mode == .phoneHotspot, submitted, acknowledged, !startClaimed,
              replyDecision == .observing,
              NiuPhoneHotspotEarlyStartPolicy.permits(evidence) else { return false }
        earlyPhoneHotspotObservingApproved = true
        return true
    }

    /// Rebind the same-device setup attempt after a verified reconnect. Stale
    /// generation callbacks cannot accept or start against the new generation.
    @discardableResult
    func rebindSameDevice(to newGeneration: UInt32, activeGeneration: UInt32) -> Bool {
        guard mode == .phoneHotspot, submitted, acknowledged, !startClaimed,
              replyDecision == .accepted || replyDecision == .observing,
              generation > 0, newGeneration > 0,
              activeGeneration == generation, newGeneration != generation else { return false }
        generation = newGeneration
        return true
    }

    /// One-shot launch claim; only an explicitly approved reply qualifies and
    /// duplicate callbacks or delayed completions cannot start twice.
    func claimStart() -> Bool {
        guard acknowledged, startApproved || earlyPhoneHotspotObservingApproved,
              !startClaimed else { return false }
        startClaimed = true
        return true
    }
}

/// User-visible guidance for the provisioning flow. Every state is distinct so
/// the UI never substitutes "无法下发" for missing login, preset, Bluetooth,
/// authorization, busy or waiting-for-network conditions.
enum NiuProvisioningHelpState: Equatable, Sendable {
    case notSignedIn
    case noBluetoothSelected
    case bluetoothUnavailable
    case connecting
    case enablingNotifications
    case authorizing
    case unsupportedVehicle
    case busy
    case waitingForNetwork
    case failed(String)
    case ready
    case cancelled
    case timedOut

    var message: String {
        switch self {
        case .notSignedIn:
            return CWL("尚未登录小牛账户或未选择车辆。请先打开「设置 › 小牛账号」选择车辆，再返回配网；不会连接蓝牙或发送密码。")
        case .noBluetoothSelected:
            return CWL("尚未在「蓝牙预设」中明确选择车辆蓝牙。请先保存并选择自己的仪表，只会在你确认后连接所选设备；不会连接附近其他设备。")
        case .bluetoothUnavailable:
            return CWL("蓝牙权限未授权、蓝牙未开启或不可用。请在系统设置中允许蓝牙并打开蓝牙后重试；当前未发送配网信息。")
        case .connecting:
            return CWL("正在查找并连接已选择的蓝牙仪表…仅连接所选设备。")
        case .enablingNotifications:
            return CWL("已连接所选仪表，正在匹配小牛服务并开启通知…")
        case .authorizing:
            return CWL("服务与通知已就绪，正在向所选车辆请求授权…")
        case .unsupportedVehicle:
            return CWL("当前车辆或车型不支持此配网方式、服务不匹配或会话已变化。未发送密码；请核对车型与蓝牙预设，或改用「查找仪表 IP」。")
        case .busy:
            return CWL("车辆导航、投屏或已有连接正忙，未发送配网信息，也不会覆盖现有连接。请先结束其他投屏或导航后手动重试。")
        case .waitingForNetwork:
            return CWL("车辆已接受请求，正在等待仪表入网、TCP 就绪、新地址与本机路由校验…不会自动重发。")
        case .failed(let message):
            return message
        case .ready:
            return CWL("所选车辆已授权，正在继续本次配网…")
        case .cancelled:
            return CWL("已取消本次配网与自动连接，未发送密码，也不会自动重试。")
        case .timedOut:
            return CWL("等待蓝牙连接或车辆授权超时，已停止本次配网，未发送密码，也不会自动重试。")
        }
    }

    var isActive: Bool {
        switch self {
        case .connecting, .enablingNotifications, .authorizing, .ready, .waitingForNetwork:
            return true
        case .notSignedIn, .noBluetoothSelected, .bluetoothUnavailable,
             .unsupportedVehicle, .busy, .failed, .cancelled, .timedOut:
            return false
        }
    }

    var isTerminalFailure: Bool {
        switch self {
        case .notSignedIn, .noBluetoothSelected, .bluetoothUnavailable,
             .unsupportedVehicle, .busy, .failed, .cancelled, .timedOut:
            return true
        case .connecting, .enablingNotifications, .authorizing, .ready, .waitingForNetwork:
            return false
        }
    }
}

/// In-memory provisioning form values. Used only for the current UI; never
/// written to defaults, logs, diagnostics or `description`.
struct NiuProvisioningDraft: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let mode: NiuWifiLinkMode
    var ssid: String
    var password: String
    var prefilledFromSavedPreset: Bool

    var description: String { "<Wi-Fi-draft>" }
    var debugDescription: String { description }

    /// Automatic prefill only uses a preset explicitly bound to this mode.
    /// Local presets are filled only through a separate explicit user action,
    /// so an unrelated saved Wi-Fi password never appears in another form.
    static func prefill(mode: NiuWifiLinkMode,
                        boundSSID: String?,
                        boundPassword: String?) -> NiuProvisioningDraft {
        guard mode == .phoneHotspot || mode == .joinedNetwork else {
            return NiuProvisioningDraft(mode: mode, ssid: "", password: "",
                                        prefilledFromSavedPreset: false)
        }
        if let boundSSID, !boundSSID.isEmpty {
            return NiuProvisioningDraft(mode: mode, ssid: boundSSID,
                                        password: boundPassword ?? "",
                                        prefilledFromSavedPreset: true)
        }
        return NiuProvisioningDraft(mode: mode, ssid: "", password: "",
                                    prefilledFromSavedPreset: false)
    }
}

/// Current-account vehicle identity used only for local preset matching and
/// honest capability labels. `boundPeerDigest` is non-nil only after an existing
/// authorization bound the Keychain record to that exact peer UUID digest.
struct NiuPresetVehicleIdentity: Equatable, Sendable {
    let label: String
    let bleName: String?
    let flags: [String: Bool]
    let boundPeerDigest: String?
    let protocolVersion: Int
}

struct NiuPresetSummary: Equatable, Sendable {
    let name: String
    let digest: String
}

enum NiuPresetMatchKind: Equatable, Sendable {
    case currentVehicleBound
    case sameNameUnverified
    case saved

    var label: String {
        switch self {
        case .currentVehicleBound: return CWL("当前车辆")
        case .sameNameUnverified: return CWL("同名待验证")
        case .saved: return CWL("已保存")
        }
    }
}

enum NiuPresetTargetSource: Equatable, Sendable {
    case explicitSelection
    case boundCurrentVehicle
}

enum NiuPresetTargetResolution: Equatable, Sendable {
    case target(name: String, digest: String, source: NiuPresetTargetSource, matchedCurrentVehicle: Bool)
    case conflict(selectedName: String, selectedDigest: String, currentVehicleName: String, boundDigest: String)
    case noSelection
}

/// Exact-digest-only matching. Names, RSSI, tail digits or a `permits(nil)`
/// credential never identify the current vehicle; a full bleName match is only
/// an explicitly unverified same-name hint.
enum NiuPresetTargetPolicy {
    /// True when the current vehicle is exactly bound to another peer digest.
    /// This is only a UI warning/negative gate; it never switches vehicle.
    static func isBoundConflict(digest: String, vehicle: NiuPresetVehicleIdentity?) -> Bool {
        guard let bound = vehicle?.boundPeerDigest?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bound.isEmpty else { return false }
        return bound != digest
    }

    static func match(presetName: String,
                      digest: String,
                      vehicle: NiuPresetVehicleIdentity?) -> NiuPresetMatchKind {
        guard let vehicle else { return .saved }
        if let bound = vehicle.boundPeerDigest, !bound.isEmpty, bound == digest {
            return .currentVehicleBound
        }
        if let bleName = vehicle.bleName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bleName.isEmpty,
           bleName.lowercased() == presetName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            return .sameNameUnverified
        }
        return .saved
    }

    static func resolve(selected: NiuPresetSummary?,
                        saved: [NiuPresetSummary],
                        vehicle: NiuPresetVehicleIdentity?) -> NiuPresetTargetResolution {
        let bound = vehicle?.boundPeerDigest.flatMap { $0.isEmpty ? nil : $0 }
        if let selected, let bound, bound != selected.digest {
            return .conflict(selectedName: selected.name,
                             selectedDigest: selected.digest,
                             currentVehicleName: vehicle?.label ?? "",
                             boundDigest: bound)
        }
        if let selected {
            return .target(name: selected.name, digest: selected.digest,
                           source: .explicitSelection,
                           matchedCurrentVehicle: bound == selected.digest)
        }
        if let bound, let vehicle {
            let savedName = saved.first { $0.digest == bound }?.name
            return .target(name: savedName ?? vehicle.label, digest: bound,
                           source: .boundCurrentVehicle, matchedCurrentVehicle: true)
        }
        return .noSelection
    }

    static func sortedSaved(_ saved: [NiuPresetSummary], vehicle: NiuPresetVehicleIdentity?) -> [NiuPresetSummary] {
        let current = saved.filter {
            match(presetName: $0.name, digest: $0.digest, vehicle: vehicle) == .currentVehicleBound
        }
        let rest = saved.filter {
            match(presetName: $0.name, digest: $0.digest, vehicle: vehicle) != .currentVehicleBound
        }
        return current + rest
    }
}

/// Display-only scan grouping and naming hints. Names and RSSI never identify
/// the current vehicle, bind credentials or start automatic connections.
enum NiuBLEDiscoveryPolicy {
    static func isNIULinkName(_ name: String?) -> Bool {
        guard let name else { return false }
        let normalized = name.lowercased().filter {
            !$0.isWhitespace && $0 != "-" && $0 != "_"
        }
        guard normalized.hasPrefix("niulink") else { return false }
        let suffix = normalized.dropFirst("niulink".count)
        return suffix.isEmpty || suffix.hasPrefix("+") || suffix.first?.isNumber == true
    }

    static func preferredName(peripheralName: String?, advertisedName: String?,
                              learnedName: String?, preferNIULink: Bool) -> String? {
        let names = [peripheralName, advertisedName, learnedName].compactMap {
            $0?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        if preferNIULink, let link = names.first(where: { isNIULinkName($0) }) { return link }
        return names.first
    }

    static func sectionRank(isPriority: Bool, isNIULink: Bool) -> Int {
        if isPriority { return 0 }
        return isNIULink ? 1 : 2
    }

    static func evictionVictimIndex(candidateNames: [String?],
                                    incomingProtected: Bool,
                                    incomingIsNIULink: Bool) -> Int? {
        guard incomingProtected || incomingIsNIULink else { return nil }
        if let ordinary = candidateNames.lastIndex(where: { !isNIULinkName($0) }) {
            return ordinary
        }
        return incomingProtected ? candidateNames.lastIndex(where: { isNIULinkName($0) }) : nil
    }
}

/// Declared vehicle capabilities stay separate from verified session capability.
enum NiuProvisioningCapabilityPolicy {
    static func protocolMatches(mode: NiuWifiLinkMode, model: NiuModelIdentity?,
                                session: Int, credential: Int) -> Bool {
        guard [20, 21].contains(session) else { return false }
        if mode == .instrumentWiFi && NiuDashboardAP.selected() {
            // Peer identity and any v20/v21 credential transition are independently
            // verified by the same v21 GATT authorization flow before submission.
            return session == 21 && (credential == 21 || credential == 20)
        }
        if mode == .phoneHotspot {
            return session == 21 && (credential == 21 ||
                (credential == 20 && NiuPhoneHotspotCompatibility.applies(model: model, mode: mode)))
        }
        return session == credential
    }

    /// `verifiedFXProTicket` is true only for a verified ticket already matched
    /// against the active account credential on an authorized v21 NIU
    /// phone-hotspot session (including presets without a bound model identity).
    /// It permits the known fixed TLV mode-1 manual hotspot branch when
    /// `wifi_navigation` and/or `sup_conf_network` are missing, never guessing
    /// either flag. Explicit `wifi_navigation=false` still blocks.
    static func modeSupported(mode: NiuWifiLinkMode,
                              flags: [String: Bool],
                              sessionProtocolVersion: Int,
                              credentialProtocolVersion: Int,
                              verifiedFXProTicket: Bool = false,
                              model: NiuModelIdentity? = nil) -> Bool {
        failureReason(mode: mode, flags: flags,
                      sessionProtocolVersion: sessionProtocolVersion,
                      credentialProtocolVersion: credentialProtocolVersion,
                      verifiedFXProTicket: verifiedFXProTicket,
                      model: model) == nil
    }

    static func failureReason(mode: NiuWifiLinkMode,
                              flags: [String: Bool],
                              sessionProtocolVersion: Int,
                              credentialProtocolVersion: Int,
                              verifiedFXProTicket: Bool = false,
                              model: NiuModelIdentity? = nil) -> NiuProvisioningBlockReason? {
        guard protocolMatches(mode: mode, model: model, session: sessionProtocolVersion,
                              credential: credentialProtocolVersion) else {
            return .protocolMismatch
        }
        let configured = flags["sup_conf_network"]
        switch mode {
        case .wifiDirectP2P:
            return .capabilityUnknown
        case .phoneHotspot:
            let wifi = flags["wifi_navigation"]
            guard wifi != false else { return .capabilityFlagMissing }
            if wifi == true, configured != nil { return nil }
            // A verified ticket on the authorized v21 phone hotspot session
            // may use the known fixed mode-1 manual branch for any NIU preset
            // with missing wifi_navigation and/or sup_conf_network. Only explicit
            // wifi_navigation=false blocks; explicit sup_conf_network=false stays
            // on the manual route above. Callers snapshot model/preset identity.
            return verifiedFXProTicket ? nil : .capabilityFlagMissing
        case .joinedNetwork:
            guard flags["wifi_navigation"] == true else { return .capabilityFlagMissing }
            return configured == true ? nil : .capabilityFlagMissing
        case .instrumentWiFi:
            guard flags["wifi_navigation"] == true else { return .capabilityFlagMissing }
            return configured != nil ? nil : .capabilityFlagMissing
        }
    }

    static func display(flags: [String: Bool],
                        mode: NiuWifiLinkMode? = nil,
                        verifiedAuthorized: Bool,
                        sameDeviceBound: Bool,
                        modeSupported: Bool = false) -> NiuProvisioningDisplay {
        let dashboard: String
        switch flags["dashboard_ble"] {
        case .some(true): dashboard = CWL("仪表蓝牙：车辆声明支持")
        case .some(false): dashboard = CWL("仪表蓝牙：车辆未声明")
        default: dashboard = CWL("仪表蓝牙：未知")
        }
        let configured: String
        switch flags["sup_conf_network"] {
        case .some(true): configured = CWL("已配置网络参考")
        case .some(false): configured = CWL("已配置网络未声明")
        default: configured = CWL("已配置网络未知")
        }
        let provisioning = verifiedAuthorized && sameDeviceBound && mode != nil && modeSupported
            ? CWL("支持配网") : CWL("配网待验证")
        return NiuProvisioningDisplay(dashboardBluetooth: dashboard,
                                      provisioning: provisioning,
                                      configuredNetwork: configured)
    }
}

struct NiuProvisioningDisplay: Equatable, Sendable {
    let dashboardBluetooth: String
    let provisioning: String
    let configuredNetwork: String

    var tags: String {
        [dashboardBluetooth, provisioning, configuredNetwork].joined(separator: " · ")
    }
}

/// Current-device capability diagnosis. Account declarations, verified live
/// session facts and unknown values stay separate; a session fact is only shown
/// as verified when the authorized session is bound to the currently connected
/// device digest. Other candidate rows never receive this session's facts.
struct NiuCurrentDeviceCapabilityDiagnostic: Equatable, Sendable {
    let authorization: String
    let protocolVersion: String
    let provisioning: String
    let image: String

    var tags: String {
        [authorization, protocolVersion, provisioning, image].joined(separator: " · ")
    }
}

enum NiuCurrentDeviceCapabilityPolicy {
    static func diagnose(flags: [String: Bool],
                         credentialProtocolVersion: Int?,
                         hasCredential: Bool,
                         mode: NiuWifiLinkMode?,
                         sessionProtocolVersion: Int?,
                         sessionAuthorized: Bool,
                         sessionBoundToSameDevice: Bool,
                         sessionProvidesBluetoothNavigation: Bool?,
                         projectionSessionActive: Bool,
                         imageChannelReady: Bool?,
                         verifiedFXProTicket: Bool = false,
                         model: NiuModelIdentity? = nil) -> NiuCurrentDeviceCapabilityDiagnostic {
        let verified = sessionAuthorized && sessionBoundToSameDevice
        let authorization: String
        if verified {
            authorization = CWL("授权：会话已验证")
        } else if sessionAuthorized {
            authorization = CWL("授权：当前设备未验证")
        } else if hasCredential {
            authorization = CWL("授权：账户已选车辆，会话未验证")
        } else {
            authorization = CWL("授权：未知")
        }

        let protocolVersion: String
        if verified, let session = sessionProtocolVersion, session > 0 {
            if let credential = credentialProtocolVersion, credential > 0, credential != session {
                protocolVersion = CWL("协议：会话 v{1}（与账户声明 v{2} 不一致）", [String(describing: (session)), String(describing: (credential))])
            } else {
                protocolVersion = CWL("协议：会话已验证 v{1}", [String(describing: (session))])
            }
        } else if let credential = credentialProtocolVersion, credential > 0 {
            protocolVersion = CWL("协议：账户声明 v{1}（会话未验证）", [String(describing: (credential))])
        } else {
            protocolVersion = CWL("协议：未知")
        }

        let provisioning: String
        let declaredProvisioning = flags["wifi_navigation"] != nil || flags["sup_conf_network"] != nil
            || flags["dashboard_ble"] != nil
        if verified, let mode {
            if !projectionSessionActive {
                provisioning = declaredProvisioning
                    ? CWL("配网：账户声明（待会话验证）")
                    : CWL("配网：未知")
            } else {
                let supported = mode != .wifiDirectP2P &&
                    NiuProvisioningCapabilityPolicy.modeSupported(
                        mode: mode, flags: flags,
                        sessionProtocolVersion: sessionProtocolVersion ?? 0,
                        credentialProtocolVersion: credentialProtocolVersion ?? 0,
                        verifiedFXProTicket: verifiedFXProTicket,
                        model: model)
                provisioning = supported
                    ? CWL("配网：会话已验证支持此方式")
                    : CWL("配网：会话验证不支持此方式")
            }
        } else if declaredProvisioning {
            provisioning = CWL("配网：账户声明（待会话验证）")
        } else {
            provisioning = CWL("配网：未知")
        }

        let image: String
        if verified {
            if let provides = sessionProvidesBluetoothNavigation {
                if !provides {
                    image = CWL("蓝牙图片：会话未声明此能力")
                } else if imageChannelReady == true {
                    image = CWL("蓝牙图片：会话已验证通道就绪")
                } else {
                    image = CWL("蓝牙图片：会话已声明，通道未就绪")
                }
            } else {
                image = CWL("蓝牙图片：未知（会话未报告）")
            }
        } else {
            switch flags["bluetooth_pic_navigation"] {
            case .some(true): image = CWL("蓝牙图片：账户声明支持（待会话验证）")
            case .some(false): image = CWL("蓝牙图片：账户未声明（待会话验证）")
            default: image = CWL("蓝牙图片：未知")
            }
        }

        return NiuCurrentDeviceCapabilityDiagnostic(
            authorization: authorization,
            protocolVersion: protocolVersion,
            provisioning: provisioning,
            image: image)
    }
}

/// Redacted phased Wi-Fi setup diagnostics. Only fixed Chinese stage labels,
/// fixed status text and elapsed milliseconds are recorded; no SSID, password,
/// IP address, device identifier, raw packet or account string enters a line.
/// A stale async callback can only update a recorder carrying the same token.
enum NiuWiFiSetupDiagnosticStage: String, CaseIterable, Equatable, Sendable {
    case bluetoothPreparation
    case authorization
    case configurationSubmission
    case configurationReuse
    case networkJoin
    case address
    case tcp
    case firstFrame

    var title: String {
        switch self {
        case .bluetoothPreparation: return CWL("蓝牙准备")
        case .authorization: return CWL("授权")
        case .configurationSubmission: return CWL("配置提交")
        case .configurationReuse: return CWL("配置复用")
        case .networkJoin: return CWL("入网")
        case .address: return CWL("IP")
        case .tcp: return CWL("TCP")
        case .firstFrame: return CWL("首帧")
        }
    }
}

enum NiuWiFiSetupDiagnosticStatus: Equatable, Sendable {
    case inProgress
    case confirmed
    case pending(String)
    case failed(String)
    case cancelled(String)

    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }

    var isCancelled: Bool {
        if case .cancelled = self { return true }
        return false
    }

    var label: String {
        switch self {
        case .inProgress: return CWL("进行中")
        case .confirmed: return CWL("完成")
        case .pending(let detail): return CWL("待确认") + (detail.isEmpty ? "" : "（\(detail)）")
        case .failed(let detail): return CWL("失败") + (detail.isEmpty ? "" : "（\(detail)）")
        case .cancelled(let detail): return CWL("取消") + (detail.isEmpty ? "" : "（\(detail)）")
        }
    }
}

struct NiuWiFiSetupDiagnosticEntry: Equatable, Sendable {
    let stage: NiuWiFiSetupDiagnosticStage
    var startedAt: TimeInterval
    var endedAt: TimeInterval?
    var status: NiuWiFiSetupDiagnosticStatus
}

struct NiuWiFiSetupDiagnostic: Equatable, Sendable {
    let token: UUID
    let mode: NiuWifiLinkMode
    let startedAt: TimeInterval
    private(set) var entries: [NiuWiFiSetupDiagnosticEntry] = []
    private(set) var endedAt: TimeInterval?
    private(set) var failureStage: NiuWiFiSetupDiagnosticStage?
    private(set) var wasCancelled = false

    init(mode: NiuWifiLinkMode, startedAt: TimeInterval, token: UUID = UUID()) {
        self.token = token
        self.mode = mode
        self.startedAt = startedAt
    }

    var isFinished: Bool { endedAt != nil }

    private func indexOf(_ stage: NiuWiFiSetupDiagnosticStage) -> Int? {
        entries.firstIndex { $0.stage == stage }
    }

    mutating func awaitingLocalAddress(at now: TimeInterval) {
        guard !entries.contains(where: { $0.stage == .networkJoin && $0.status == .confirmed }) else { return }
        pending(.networkJoin, detail: CWL("等待本机地址"), at: now)
    }

    /// Records only stages that actually occurred. Re-beginning a completed stage
    /// replaces its old timing instead of silently merging sessions.
    mutating func begin(_ stage: NiuWiFiSetupDiagnosticStage, at now: TimeInterval) {
        guard !isFinished else { return }
        if let index = indexOf(stage) {
            if entries[index].endedAt == nil { return }
            entries.remove(at: index)
        }
        entries.append(NiuWiFiSetupDiagnosticEntry(stage: stage,
                                                   startedAt: now,
                                                   endedAt: nil,
                                                   status: .inProgress))
    }

    /// Stage does not apply to this flow and is omitted from the summary.
    mutating func skip(_ stage: NiuWiFiSetupDiagnosticStage) {
        guard !isFinished, let index = indexOf(stage) else { return }
        entries.remove(at: index)
    }

    mutating func pending(_ stage: NiuWiFiSetupDiagnosticStage,
                          detail: String = "",
                          at now: TimeInterval) {
        guard !isFinished else { return }
        if let index = indexOf(stage) {
            entries[index].status = .pending(detail)
            entries[index].endedAt = nil
        } else {
            entries.append(NiuWiFiSetupDiagnosticEntry(stage: stage,
                                                       startedAt: now,
                                                       endedAt: nil,
                                                       status: .pending(detail)))
        }
    }

    mutating func complete(_ stage: NiuWiFiSetupDiagnosticStage, at now: TimeInterval) {
        guard !isFinished else { return }
        if let index = indexOf(stage) {
            guard entries[index].status != .confirmed else { return }
            entries[index].status = .confirmed
            entries[index].endedAt = now
        } else {
            entries.append(NiuWiFiSetupDiagnosticEntry(stage: stage,
                                                       startedAt: now,
                                                       endedAt: now,
                                                       status: .confirmed))
        }
    }

    mutating func fail(_ stage: NiuWiFiSetupDiagnosticStage,
                       detail: String,
                       at now: TimeInterval) {
        guard !isFinished else { return }
        if let index = indexOf(stage) {
            entries[index].status = .failed(detail)
            entries[index].endedAt = now
        } else {
            entries.append(NiuWiFiSetupDiagnosticEntry(stage: stage,
                                                       startedAt: now,
                                                       endedAt: now,
                                                       status: .failed(detail)))
        }
        failureStage = stage
        endedAt = now
    }

    /// Cancellation marks the currently open stage (or the requested stage) and
    /// freezes the report so later callbacks cannot extend it.
    mutating func cancel(at now: TimeInterval,
                         stage: NiuWiFiSetupDiagnosticStage? = nil,
                         detail: String = CWL("已取消")) {
        guard !isFinished else { return }
        let target = stage ?? entries.last(where: { $0.endedAt == nil })?.stage
        if let target {
            if let index = indexOf(target) {
                entries[index].status = .cancelled(detail)
                entries[index].endedAt = now
            } else {
                entries.append(NiuWiFiSetupDiagnosticEntry(stage: target,
                                                           startedAt: now,
                                                           endedAt: now,
                                                           status: .cancelled(detail)))
            }
            failureStage = target
        }
        wasCancelled = true
        endedAt = now
    }

    /// First JPEG/frame was written to the transport; the vehicle display still
    /// requires real-device confirmation, so this is never reported as success.
    mutating func noteFirstFrameWritten(at now: TimeInterval,
                                        detail: String = CWL("手机已写入首帧，实车画面待确认")) {
        guard !isFinished else { return }
        noteFirstFrameWrittenWithoutFinish(at: now, detail: detail)
        endedAt = now
    }

    private mutating func noteFirstFrameWrittenWithoutFinish(at now: TimeInterval,
                                                             detail: String) {
        if let index = indexOf(.firstFrame) {
            entries[index].status = .pending(detail)
            entries[index].endedAt = now
        } else {
            entries.append(NiuWiFiSetupDiagnosticEntry(stage: .firstFrame,
                                                       startedAt: now,
                                                       endedAt: now,
                                                       status: .pending(detail)))
        }
    }

    /// Single redacted one-line report suitable for the existing diagnostic log
    /// export. Stages that were never touched are skipped.
    func summary(at now: TimeInterval) -> String {
        let end = endedAt ?? now
        let total = max(0, Int(((end - startedAt) * 1000).rounded()))
        let parts: [String] = entries.map { entry in
            let elapsed = max(0, Int((((entry.endedAt ?? now) - entry.startedAt) * 1000).rounded()))
            switch entry.status {
            case .confirmed:
                return CWL("{1} 完成 {2}ms", [String(describing: (entry.stage.title)), String(describing: (elapsed))])
            case .inProgress:
                return CWL("{1} 进行中 {2}ms", [String(describing: (entry.stage.title)), String(describing: (elapsed))])
            case .pending(let detail):
                return CWL("{1} 待确认", [String(describing: (entry.stage.title))]) + (detail.isEmpty ? "" : "（\(detail)）") + " \(elapsed)ms"
            case .failed(let detail):
                return CWL("{1} 失败", [String(describing: (entry.stage.title))]) + (detail.isEmpty ? "" : "（\(detail)）") + " \(elapsed)ms"
            case .cancelled(let detail):
                return CWL("{1} 取消", [String(describing: (entry.stage.title))]) + (detail.isEmpty ? "" : "（\(detail)）") + " \(elapsed)ms"
            }
        }
        var line = CWL("Wi-Fi诊断（{1}）· 总耗时 {2}ms", [String(describing: (mode.title)), String(describing: (total))])
        if !parts.isEmpty { line += " · " + parts.joined(separator: " → ") }
        if wasCancelled {
            line += CWL(" · 已取消")
        }
        if let failureStage {
            line += " · " + (wasCancelled ? CWL("取消位置：") : CWL("失败位置：")) + failureStage.title
        } else if entries.contains(where: { $0.stage == .firstFrame }) {
            line += CWL(" · 实车画面待确认")
        } else if endedAt == nil {
            line += CWL(" · 进行中")
        }
        return line
    }
}

enum NiuProvisioningSendBlock: Equatable, Sendable {
    case cancelled
    case notConfirmed
    case busy
    case sessionChanged
    case accountChanged
    case presetConflict
    case deviceUnverified
    case authorizationLost
    case capabilityUnsupported

    var message: String {
        switch self {
        case .cancelled:
            return CWL("本次配网已取消，未发送密码，也不会自动重试。")
        case .notConfirmed:
            return CWL("尚未收到明确的确认操作，未发送配网信息。请重新核对车辆、蓝牙预设和网络后确认。")
        case .busy:
            return CWL("车辆导航、投屏或已有连接正忙或界面已离开，未发送配网信息。")
        case .sessionChanged:
            return CWL("车辆授权会话或连接代次已变化，未发送配网信息。请重新连接并授权后再确认。")
        case .accountChanged:
            return CWL("小牛账户车辆或当前车辆凭据已变化，未发送配网信息。请重新选择当前车辆。")
        case .presetConflict:
            return CWL("已选蓝牙预设与当前车辆精确绑定的设备不一致，未发送配网信息。请先在蓝牙预设中切换到当前车辆。")
        case .deviceUnverified:
            return CWL("当前蓝牙设备尚未通过当前车辆凭据的精确绑定验证，未发送配网信息。请重新完成车辆授权。")
        case .authorizationLost:
            return CWL("当前车辆授权已失效或凭据与设备不匹配，未发送配网信息。请重新授权后手动重试。")
        case .capabilityUnsupported:
            return CWL("当前车辆未声明此配网方式或协议能力不匹配，未发送配网信息。可改用「查找已联网仪表 IP」。")
        }
    }
}

/// Fixed, redacted reasons shown on the real provisioning page and written to
/// the local diagnostic log. Each blocked state stays distinguishable instead
/// of collapsing to one generic failure.
enum NiuProvisioningBlockReason: String, Equatable, Sendable {
    case notConnected
    case notificationsNotReady
    case notAuthorized
    case vehicleMismatch
    case capabilityUnknown
    case serviceDiscoveryFailed
    case serviceRoleUnavailable
    case ticketVerificationFailed
    case protocolMismatch
    case capabilityFlagMissing
    case projectionStatusUnavailable
    case navigationBusy
    case observing
    case reused
    case failed
    case timedOut
    case invalidAddress
    case subnetMismatch
    case sessionChanged
    case cancelled

    var logLabel: String {
        switch self {
        case .notConnected: return "NotConnected"
        case .notificationsNotReady: return "NotificationsNotReady"
        case .notAuthorized: return "NotAuthorized"
        case .vehicleMismatch: return "VehicleMismatch"
        case .capabilityUnknown: return "CapabilityUnknown"
        case .serviceDiscoveryFailed: return "ServiceDiscoveryFailed"
        case .serviceRoleUnavailable: return "ServiceRoleUnavailable"
        case .ticketVerificationFailed: return "TicketVerificationFailed"
        case .protocolMismatch: return "ProtocolMismatch"
        case .capabilityFlagMissing: return "CapabilityFlagMissing"
        case .projectionStatusUnavailable: return "ProjectionStatusUnavailable"
        case .navigationBusy: return "NavigationBusy"
        case .observing: return "Observing"
        case .reused: return "Reused"
        case .failed: return "Failed"
        case .timedOut: return "TimedOut"
        case .invalidAddress: return "InvalidAddress"
        case .subnetMismatch: return "SubnetMismatch"
        case .sessionChanged: return "SessionChanged"
        case .cancelled: return "Cancelled"
        }
    }

    var title: String {
        switch self {
        case .notConnected: return CWL("蓝牙未连接")
        case .notificationsNotReady: return CWL("通知未开启")
        case .notAuthorized: return CWL("授权未完成")
        case .vehicleMismatch: return CWL("车辆或蓝牙预设不匹配")
        case .capabilityUnknown: return CWL("车辆配网能力未知")
        case .serviceDiscoveryFailed: return CWL("服务发现失败或超时")
        case .serviceRoleUnavailable: return CWL("服务或特征角色不可用")
        case .ticketVerificationFailed: return CWL("设备票据校验未通过")
        case .protocolMismatch: return CWL("协议版本不匹配")
        case .capabilityFlagMissing: return CWL("车辆能力标记缺失或不支持")
        case .projectionStatusUnavailable: return CWL("投屏状态来源不可用")
        case .navigationBusy: return CWL("导航或投屏占用")
        case .observing: return CWL("仅只读核实（未重复请求）")
        case .reused: return CWL("车辆已有连接（已复用）")
        case .failed: return CWL("车辆拒绝或失败")
        case .timedOut: return CWL("等待超时")
        case .invalidAddress: return CWL("仪表 IP 无效")
        case .subnetMismatch: return CWL("仪表与本机网段不匹配")
        case .sessionChanged: return CWL("会话已变化")
        case .cancelled: return CWL("已取消")
        }
    }

    var message: String {
        switch self {
        case .notConnected:
            return CWL("蓝牙仪表尚未连接，未提交配网。请保持所选仪表连接后重试。")
        case .notificationsNotReady:
            return CWL("蓝牙通知尚未开启或未保持，未提交配网。请在授权会话建立后重试。")
        case .notAuthorized:
            return CWL("车辆授权未完成或已失效，未提交配网。请重新授权后手动重试。")
        case .vehicleMismatch:
            return CWL("当前车辆、蓝牙预设或设备精确绑定不一致，未提交配网。请先核对并选择当前车辆的蓝牙预设。")
        case .capabilityUnknown:
            return CWL("车辆未明确声明该配网场景所需能力（为未知），未提交配网。请先确认车型能力，或改用本机查找仪表 IP/手动入口。")
        case .serviceDiscoveryFailed:
            return CWL("发现仪表 GATT 服务或全部特征失败/超时，未继续授权或提交配网。请重新连接所选仪表后重试。")
        case .serviceRoleUnavailable:
            return CWL("未在所有 GATT 服务中找到唯一且属性满足要求的 NIU 通知/TX 特征角色，未继续授权或提交配网。请重新连接仪表后重试。")
        case .ticketVerificationFailed:
            return CWL("仪表设备票据为空、格式无效、读取失败/超时，或与当前账户车辆凭据不一致，未继续授权或提交配网。请重新连接后重试。")
        case .protocolMismatch:
            return CWL("车辆会话协议与账户车辆凭据协议不一致或不受支持，未继续授权或提交配网。请核对车型、蓝牙预设与车辆凭据。")
        case .capabilityFlagMissing:
            return CWL("车辆未明确声明所需配网能力标记（wifi_navigation/sup_conf_network），未提交配网。请核对车型声明或改用本机查找仪表 IP。")
        case .projectionStatusUnavailable:
            return CWL("车辆授权成功但会话未提供可用的 Wi-Fi 投屏状态来源，未提交配网。请重新授权或改用其他投屏方式。")
        case .navigationBusy:
            return CWL("车辆导航、投屏或其他连接正忙，未提交配网。请先结束占用后手动重试。")
        case .observing:
            return CWL("车辆正在入网或已有 Wi-Fi 服务；未重复请求，仅继续只读核实状态。")
        case .reused:
            return CWL("仪表报告已有连接，已复用现有配置；等待新的 TCP 和地址校验，不会重复发送密码。")
        case .failed:
            return CWL("车辆拒绝本次配网或返回失败状态，未自动重发。请检查网络资料和车辆状态后手动重试。")
        case .timedOut:
            return CWL("等待配网、入网或 TCP 状态超时，未确认成功，未自动重发。请检查仪表与网络后手动重试。")
        case .invalidAddress:
            return CWL("仪表上报的 IPv4 无效，未使用该地址，也不会显示为成功。请手动填写或重新读取。")
        case .subnetMismatch:
            return CWL("仪表 IP 与本机对应网络不在同一网段或路由不匹配，未使用该地址。请确认手机已连接到正确网络。")
        case .sessionChanged:
            return CWL("车辆会话、连接方式或界面已变化，本次配网和旧地址已失效，未自动重发。请重新开始。")
        case .cancelled:
            return CWL("已取消本次配网等待，未发送或重发密码。")
        }
    }

    var isTerminalFailure: Bool {
        switch self {
        case .observing, .reused: return false
        default: return true
        }
    }

    static func from(reply: NiuNetworkReply, mode: NiuWifiLinkMode) -> NiuProvisioningBlockReason? {
        switch reply.decision(for: mode) {
        case .accepted: return nil
        case .observing: return .observing
        case .reuse: return .reused
        case .busy(.vehicle): return .navigationBusy
        case .busy(.wifiChannel), .busy(.bluetooth): return .failed
        case .rejected, .abnormal(_), .incompatible, .unknownStatus(_): return .failed
        }
    }

    static func from(rejection: NiuWiFiProjectionRejection) -> NiuProvisioningBlockReason {
        switch rejection {
        case .noProvider, .providerNotReady: return .notConnected
        case .staleGeneration: return .sessionChanged
        case .modeNotSupported: return .capabilityUnknown
        case .notConnected: return .notConnected
        case .tcpNotReady: return .failed
        case .missingAddress, .invalidAddress, .selfAddress: return .invalidAddress
        case .foreignSubnet: return .subnetMismatch
        }
    }
}

/// Snapshot captured only after the user explicitly confirms one provisioning
/// request. It is checked again immediately before any password frame is written.
struct NiuProvisioningDispatchSnapshot: Equatable, Sendable {
    let mode: NiuWifiLinkMode
    let accountVehicle: String
    let targetName: String
    let targetDigest: String
    let targetIsAutomatic: Bool
    let sessionGeneration: UInt32
    let userConfirmed: Bool
}

struct NiuProvisioningDispatchContext: Equatable, Sendable {
    let mode: NiuWifiLinkMode
    let expectedAccountVehicle: String
    let currentAccountVehicle: String
    let expectedTargetDigest: String
    let currentSelectedPresetDigest: String?
    let boundPeerDigest: String?
    let connectedPeerDigest: String?
    let authorizedSessionReady: Bool
    let credentialMatchesCurrentDevice: Bool
    let setupVehicleName: String
    let setupSupportsMode: Bool
    let flags: [String: Bool]
    let sessionProtocolVersion: Int
    let credentialProtocolVersion: Int
    let sessionGeneration: UInt32
    let expectedGeneration: UInt32
    let cancelled: Bool
    let userConfirmed: Bool
    let busy: Bool
    let navigationIdle: Bool
    var verifiedFXProTicket: Bool = false
    var model: NiuModelIdentity? = nil
}

enum NiuProvisioningDispatchPolicy {
    static func apply(_ snapshot: NiuProvisioningDispatchSnapshot,
                      context: NiuProvisioningDispatchContext) -> NiuProvisioningSendBlock? {
        if context.cancelled { return .cancelled }
        guard snapshot.userConfirmed, context.userConfirmed else { return .notConfirmed }
        if context.busy || !context.navigationIdle { return .busy }
        guard snapshot.sessionGeneration > 0,
              context.expectedGeneration == snapshot.sessionGeneration,
              context.sessionGeneration == snapshot.sessionGeneration else { return .sessionChanged }
        guard context.mode == snapshot.mode else { return .capabilityUnsupported }
        let account = snapshot.accountVehicle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty,
              context.expectedAccountVehicle == account,
              context.currentAccountVehicle == account,
              context.setupVehicleName == account else { return .accountChanged }
        guard !snapshot.targetDigest.isEmpty, !context.expectedTargetDigest.isEmpty else {
            return .deviceUnverified
        }
        guard context.expectedTargetDigest == snapshot.targetDigest else { return .presetConflict }
        if let selected = context.currentSelectedPresetDigest, selected != snapshot.targetDigest {
            return .presetConflict
        }
        if !snapshot.targetIsAutomatic && context.currentSelectedPresetDigest != snapshot.targetDigest {
            return .presetConflict
        }
        guard let bound = context.boundPeerDigest, !bound.isEmpty,
              bound == snapshot.targetDigest,
              context.connectedPeerDigest == snapshot.targetDigest else { return .deviceUnverified }
        guard context.authorizedSessionReady, context.credentialMatchesCurrentDevice else {
            return .authorizationLost
        }
        guard context.setupSupportsMode,
              NiuProvisioningCapabilityPolicy.modeSupported(
                mode: snapshot.mode,
                flags: context.flags,
                sessionProtocolVersion: context.sessionProtocolVersion,
                credentialProtocolVersion: context.credentialProtocolVersion,
                verifiedFXProTicket: context.verifiedFXProTicket,
                model: context.model) else {
            return .capabilityUnsupported
        }
        return nil
    }
}

enum NiuProvisioningAssistAction: Equatable, Sendable {
    case useExistingAuthorization
    case connectSelectedDevice(peerDigest: String, presetName: String)
    case stop(NiuProvisioningHelpState)
}

/// Pure gate for one explicit "confirm send / start this provisioning" request.
/// It captures identity snapshots before any Bluetooth work; only the explicitly
/// selected preset may connect, and authorization callbacks are accepted once
/// while account, vehicle, mode, preset and generation snapshots still match.
final class NiuProvisioningAssistGate {
    let id = UUID()
    let mode: NiuWifiLinkMode
    let vehicleTitle: String
    let importedVehicleID: String?
    let accountVehicle: String
    let presetDigest: String
    let presetName: String
    let wifiBinding: String?
    let boundPeerDigest: String?
    let targetIsAutomatic: Bool
    private(set) var state: NiuProvisioningHelpState = .connecting
    /// Redacted structured reason for the current stop/failure, used by logs.
    private(set) var blockReason: NiuProvisioningBlockReason?
    private(set) var connectedPeerDigest: String?
    private(set) var continuationConsumed = false
    private var cancelled = false
    private var expired = false
    private var submissionArmed = false

    init(mode: NiuWifiLinkMode, vehicleTitle: String, importedVehicleID: String?,
         accountVehicle: String, presetDigest: String, presetName: String,
         wifiBinding: String?, boundPeerDigest: String? = nil,
         targetIsAutomatic: Bool = false) {
        self.mode = mode
        self.vehicleTitle = vehicleTitle
        self.importedVehicleID = importedVehicleID
        self.accountVehicle = accountVehicle
        self.presetDigest = presetDigest
        self.presetName = presetName
        self.wifiBinding = wifiBinding
        self.boundPeerDigest = boundPeerDigest
        self.targetIsAutomatic = targetIsAutomatic
    }

    private func selectionAllowed(_ selectedPresetDigest: String?) -> Bool {
        if selectedPresetDigest == presetDigest { return true }
        guard selectedPresetDigest == nil else { return false }
        // Only an explicit one-time automatic target whose non-empty exact
        // Keychain binding matches this preset may omit the saved selection.
        guard targetIsAutomatic,
              let bound = boundPeerDigest, !bound.isEmpty,
              bound == presetDigest, !presetDigest.isEmpty else { return false }
        return true
    }

    var isActive: Bool { !cancelled && !expired && state.isActive }
    /// The bounded connection/authorization timeout applies only before the
    /// vehicle is authorized. Once continuation is armed, existing provisioning
    /// timeouts and keep-alive own the session.
    var isAwaitingConnection: Bool {
        !cancelled && !expired &&
            (state == .connecting || state == .enablingNotifications || state == .authorizing)
    }
    var canSubmit: Bool {
        submissionArmed && !cancelled && !expired &&
            (state == .ready || state == .waitingForNetwork)
    }

    func start(hasExistingAuthorizedSession: Bool,
               busy: Bool,
               hasExistingConnection: Bool = false,
               selectedPresetDigest: String? = nil) -> NiuProvisioningAssistAction {
        guard mode != .wifiDirectP2P else {
            blockReason = .capabilityUnknown
            state = .failed(CWL("直连模式不向车辆发送密码，请先连接仪表开放的兼容网络。"))
            return .stop(state)
        }
        if busy || hasExistingConnection {
            blockReason = .navigationBusy
            state = .busy
            return .stop(state)
        }
        guard !accountVehicle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            blockReason = .notAuthorized
            state = .notSignedIn
            return .stop(state)
        }
        if let bound = boundPeerDigest, !bound.isEmpty, bound != presetDigest {
            blockReason = .vehicleMismatch
            state = .failed(CWL("当前车辆已精确绑定其他蓝牙预设，与本次目标不一致，未连接或发送密码。请先在蓝牙预设中切换到当前车辆。"))
            return .stop(state)
        }
        if hasExistingAuthorizedSession {
            guard !presetDigest.isEmpty, !presetName.isEmpty,
                  selectionAllowed(selectedPresetDigest) else {
                blockReason = .vehicleMismatch
                state = .noBluetoothSelected
                return .stop(state)
            }
            guard let bound = boundPeerDigest, !bound.isEmpty, bound == presetDigest else {
                blockReason = .notAuthorized
                state = .failed(CWL("当前已授权会话尚未通过当前车辆凭据精确绑定到所选设备，未复用会话或发送密码。请重新选择当前车辆蓝牙预设。"))
                return .stop(state)
            }
            state = .ready
            return .useExistingAuthorization
        }
        guard !presetDigest.isEmpty, !presetName.isEmpty,
              selectionAllowed(selectedPresetDigest) else {
            blockReason = .vehicleMismatch
            state = .noBluetoothSelected
            return .stop(state)
        }
        state = .connecting
        return .connectSelectedDevice(peerDigest: presetDigest, presetName: presetName)
    }

    func environmentMatches(mode currentMode: NiuWifiLinkMode,
                            accountVehicle currentAccount: String,
                            selectedPresetDigest: String?,
                            vehicleTitle currentVehicleTitle: String,
                            importedVehicleID currentImportedID: String?,
                            wifiBinding currentBinding: String?,
                            boundPeerDigest currentBoundPeerDigest: String? = nil) -> Bool {
        guard !cancelled, !expired, state.isActive else { return false }
        if let currentBound = currentBoundPeerDigest, !currentBound.isEmpty,
           currentBound != presetDigest { return false }
        return currentMode == mode &&
            currentAccount == accountVehicle &&
            selectionAllowed(selectedPresetDigest) &&
            currentVehicleTitle == vehicleTitle &&
            currentImportedID == importedVehicleID &&
            currentBinding == wifiBinding
    }

    private func identityMatches(credentialLabel: String,
                                 selectedPresetDigest: String?,
                                 accountVehicle currentAccount: String,
                                 environmentCurrent: Bool) -> Bool {
        environmentCurrent && connectedPeerDigest == presetDigest &&
            selectionAllowed(selectedPresetDigest) &&
            currentAccount == accountVehicle &&
            credentialLabel == accountVehicle
    }

    func bluetoothUnavailable() -> NiuProvisioningHelpState? {
        guard isActive else { return nil }
        blockReason = .notConnected
        state = .bluetoothUnavailable
        submissionArmed = false
        return state
    }

    func targetDiscovered(peerDigest: String, selectedPresetDigest: String?) -> Bool {
        guard isActive, state == .connecting, peerDigest == presetDigest,
              selectionAllowed(selectedPresetDigest) else { return false }
        if let bound = boundPeerDigest, !bound.isEmpty, bound != presetDigest { return false }
        return true
    }

    func connected(peerDigest: String, credentialLabel: String,
                   selectedPresetDigest: String?, environmentCurrent: Bool) -> Bool {
        guard isActive, state == .connecting, peerDigest == presetDigest,
              !credentialLabel.isEmpty, credentialLabel == accountVehicle,
              selectionAllowed(selectedPresetDigest), environmentCurrent else {
            if isActive {
                blockReason = .vehicleMismatch
                state = .failed(CWL("选中的蓝牙设备、账户车辆或配网模式已变化，未继续连接或发送密码。"))
            }
            return false
        }
        connectedPeerDigest = peerDigest
        return true
    }

    func serviceMatched(_ matched: Bool) -> Bool {
        guard isActive, state == .connecting || state == .enablingNotifications else { return false }
        guard matched else {
            blockReason = .capabilityUnknown
            state = .unsupportedVehicle
            submissionArmed = false
            return false
        }
        state = .enablingNotifications
        return true
    }

    func notificationsEnabled(credentialLabel: String,
                              selectedPresetDigest: String?,
                              accountVehicle currentAccount: String,
                              environmentCurrent: Bool,
                              currentBoundPeerDigest: String? = nil) -> Bool {
        guard isActive, state == .enablingNotifications else { return false }
        if let currentBound = currentBoundPeerDigest, !currentBound.isEmpty,
           currentBound != presetDigest {
            blockReason = .vehicleMismatch
            state = .failed(CWL("当前设备与本机车辆凭据的精确绑定不一致，未开始授权或发送密码。"))
            return false
        }
        guard identityMatches(credentialLabel: credentialLabel,
                              selectedPresetDigest: selectedPresetDigest,
                              accountVehicle: currentAccount,
                              environmentCurrent: environmentCurrent) else {
            blockReason = .vehicleMismatch
            state = .failed(CWL("连接后的账户、车辆或蓝牙预设核对失败，未开始授权或发送密码。"))
            return false
        }
        state = .authorizing
        return true
    }

    func authorizationSucceeded(credentialLabel: String,
                                selectedPresetDigest: String?,
                                accountVehicle currentAccount: String,
                                environmentCurrent: Bool,
                                currentBoundPeerDigest: String? = nil,
                                requireVerifiedBinding: Bool = false,
                                capabilitySupported: Bool = true,
                                capabilityFailureReason: NiuProvisioningBlockReason = .capabilityUnknown) -> Bool {
        guard isActive, state == .authorizing else { return false }
        guard identityMatches(credentialLabel: credentialLabel,
                              selectedPresetDigest: selectedPresetDigest,
                              accountVehicle: currentAccount,
                              environmentCurrent: environmentCurrent) else {
            blockReason = .vehicleMismatch
            state = .failed(CWL("授权后的账户、车辆或蓝牙预设核对失败，未发送密码。"))
            return false
        }
        if requireVerifiedBinding {
            guard let bound = currentBoundPeerDigest, !bound.isEmpty, bound == presetDigest else {
                blockReason = .notAuthorized
                state = .failed(CWL("授权后仍未确认当前设备与本机车辆凭据的精确绑定，未发送密码。请重新授权后手动重试。"))
                return false
            }
        } else if let bound = currentBoundPeerDigest, !bound.isEmpty, bound != presetDigest {
            blockReason = .vehicleMismatch
            state = .failed(CWL("授权设备与本机车辆凭据的精确绑定不一致，未发送密码。"))
            return false
        }
        guard capabilitySupported else {
            blockReason = capabilityFailureReason
            state = .unsupportedVehicle
            submissionArmed = false
            return false
        }
        submissionArmed = true
        state = .ready
        return true
    }

    /// One-shot continuation after automatic authorization. Duplicate or late
    /// callbacks cannot submit the profile again.
    func consumeContinuation(environmentCurrent: Bool) -> Bool {
        guard canSubmit, !continuationConsumed, environmentCurrent else { return false }
        continuationConsumed = true
        return true
    }

    enum PageReturn { case wait, proceed, cancel }

    /// UIKit can update the navigation stack before attaching the destination view.
    /// Only the page may be awaited, never a replacement authorization or session.
    func pageReturn(sessionCurrent: Bool, pageVisible: Bool, remainingChecks: Int) -> PageReturn {
        guard continuationConsumed, canSubmit, state == .ready, sessionCurrent else { return .cancel }
        if pageVisible { return .proceed }
        return remainingChecks > 0 ? .wait : .cancel
    }

    func markWaitingForNetwork() {
        guard isActive, state == .ready else { return }
        state = .waitingForNetwork
    }

    /// Re-enters the existing connection/service/notification/authorization
    /// gate for a bounded same-device recovery while provisioning is waiting on
    /// the network. It never re-arms submission or consumes the continuation; a
    /// second credential frame still cannot be submitted.
    func beginSameDeviceRecovery() -> Bool {
        guard isActive, submissionArmed,
              state == .waitingForNetwork || state == .connecting ||
                state == .enablingNotifications || state == .authorizing else { return false }
        state = .connecting
        return true
    }

    func completeSameDeviceRecovery() -> Bool {
        guard isActive, submissionArmed, state == .authorizing else { return false }
        state = .waitingForNetwork
        return true
    }

    func markBusy() {
        guard isActive else { return }
        blockReason = .navigationBusy
        state = .busy
        submissionArmed = false
    }

    func fail(_ message: String, reason: NiuProvisioningBlockReason? = nil) {
        guard isActive else { return }
        blockReason = reason ?? .failed
        state = .failed(message)
        submissionArmed = false
    }

    func cancel() {
        guard !cancelled, !expired, state.isActive else { return }
        cancelled = true
        submissionArmed = false
        blockReason = .cancelled
        state = .cancelled
    }

    func expire() {
        guard isAwaitingConnection else { return }
        expired = true
        submissionArmed = false
        blockReason = .timedOut
        state = .timedOut
    }
}

enum NiuProvisioningStartBlock: Equatable, Error, Sendable {
    case inactiveUI
    case wrongMode
    case sessionChanged
    case notAccepted
    case unknownStatus
    case busy
    case rejected
    case abnormal
    case cancelled
    case timeout
    case waitingNetwork
    case waitingTCP
    case missingAddress
    case invalidAddress
    case routeMismatch
    case stalePreset
    case notJoined
    case notReady
    case alreadyStarted

    var message: String {
        switch self {
        case .inactiveUI:
            return CWL("应用不在前台或已离开配网界面，未自动启动投屏。请返回后手动启动。")
        case .wrongMode:
            return CWL("当前连接方式已变化，未自动启动投屏。")
        case .sessionChanged:
            return CWL("车辆会话或授权代次已变化，未自动启动投屏。请重新连接并授权后再试。")
        case .notAccepted:
            return CWL("车辆未明确接受本次配网请求，未自动启动投屏。")
        case .unknownStatus:
            return CWL("仪表返回未知状态，仅复查网络状态，不会自动转为成功或启动投屏。")
        case .busy:
            return CWL("车辆通道忙碌，未自动启动投屏。请结束其他投屏或稍后手动重试。")
        case .rejected:
            return CWL("车辆拒绝本次配网请求，未自动启动投屏。请核对网络名称、密码和车辆状态后手动重试。")
        case .abnormal:
            return CWL("仪表返回异常状态，未自动启动投屏。未自动重发，请检查车辆或稍后手动重试。")
        case .cancelled:
            return CWL("已取消本次配网等待，未自动启动投屏。")
        case .timeout:
            return CWL("等待配网或 TCP、地址、路由超时，未自动启动投屏。请检查网络后手动重试。")
        case .waitingNetwork:
            return CWL("仪表尚未成功加入网络，未自动启动投屏。")
        case .waitingTCP:
            return CWL("新 TCP 状态尚未确认就绪，未自动启动投屏。")
        case .missingAddress:
            return CWL("尚未读到本次仪表 IP 地址，未自动启动投屏。")
        case .invalidAddress:
            return CWL("本次读到的仪表地址无效，未自动启动投屏。")
        case .routeMismatch:
            return CWL("仪表 IP 与本机对应网络不在同一网段或路由不匹配，未自动启动投屏。请核对手机连接的网络。")
        case .stalePreset:
            return CWL("绑定的 Wi-Fi 预设已变更，未自动启动投屏。请重新选择预设后手动启动。")
        case .notJoined:
            return CWL("系统尚未确认加入绑定的仪表热点预设，未自动启动投屏。")
        case .notReady:
            return CWL("配网后的新网络状态或 TCP 服务尚未就绪，未自动启动投屏。")
        case .alreadyStarted:
            return CWL("本次配网已经启动过一次投屏，未重复启动。")
        }
    }
}

enum NiuProvisioningStartResult: Equatable, Sendable {
    case success(String)
    case failure(NiuProvisioningStartBlock)

    var address: String? {
        if case .success(let address) = self { return address }
        return nil
    }
}

/// Final gate for one-shot "start after provisioning". It consumes a classified
/// reply, fresh readiness, mode/preset/session and local route, and returns the
/// exact fresh dashboard address to use for this start only.
enum NiuProvisioningStartGate {
    static func nonDashboardTarget(mode: NiuWifiLinkMode,
                                   decision: NiuNetworkReplyDecision,
                                   providerReady: Bool,
                                   generation: UInt32,
                                   expectedGeneration: UInt32,
                                   info: NiuWiFiProjectionInfo?,
                                   candidates: [NiuLocalLinkCandidate],
                                   active: Bool,
                                   sessionMatches: Bool,
                                   earlyPhoneHotspotObserving: NiuPhoneHotspotEarlyStartEvidence? = nil) -> NiuProvisioningStartResult {
        guard active else { return .failure(.inactiveUI) }
        guard mode == .phoneHotspot || mode == .joinedNetwork else { return .failure(.wrongMode) }
        guard sessionMatches, providerReady, expectedGeneration > 0,
              generation == expectedGeneration else { return .failure(.sessionChanged) }
        let hasEarlyApproval = mode == .phoneHotspot && decision == .observing &&
            earlyPhoneHotspotObserving.map(NiuPhoneHotspotEarlyStartPolicy.permits) == true
        guard decision.mayAutoStartAfterReady || hasEarlyApproval else {
            switch decision {
            case .unknownStatus(_): return .failure(.unknownStatus)
            case .busy(_): return .failure(.busy)
            case .rejected: return .failure(.rejected)
            case .abnormal(_): return .failure(.abnormal)
            case .accepted, .reuse: break
            default: return .failure(.waitingNetwork)
            }
            return .failure(.notAccepted)
        }
        let eligible = NiuLocalLinkPolicy.routes(candidates, for: mode)
        switch NiuWiFiProjectionGate.validate(info: info,
                                             providerReady: providerReady,
                                             generation: generation,
                                             expectedGeneration: expectedGeneration,
                                             mode: mode,
                                             localAddresses: eligible.map(\.address)) {
        case .rejected(let rejection):
            switch rejection {
            case .notConnected: return .failure(.waitingNetwork)
            case .tcpNotReady: return .failure(.waitingTCP)
            case .missingAddress: return .failure(.missingAddress)
            case .invalidAddress, .selfAddress: return .failure(.invalidAddress)
            case .foreignSubnet: return .failure(.routeMismatch)
            case .staleGeneration: return .failure(.sessionChanged)
            case .noProvider, .providerNotReady: return .failure(.notReady)
            case .modeNotSupported: return .failure(.wrongMode)
            }
        case .usable(let server):
            let selection = NiuLocalLinkPolicy.select(eligible, for: mode, target: server)
            guard case .selected(let local) = selection,
                  NiuIPv4.sameSubnet(local.address, server, prefixLength: local.prefixLength) else {
                return .failure(.routeMismatch)
            }
            return .success(server)
        }
    }

    static func dashboardTarget(decision: NiuNetworkReplyDecision,
                                freshTCP: Bool,
                                providerReady: Bool,
                                generation: UInt32,
                                expectedGeneration: UInt32,
                                serverIPv4: String?,
                                candidates: [NiuLocalLinkCandidate],
                                joinedSSID: String?,
                                boundSSID: String?,
                                confirmedLocal: String?,
                                active: Bool,
                                sessionMatches: Bool,
                                manualRoute: NiuDashboardAP.ManualRoute? = nil,
                                currentRevision: UInt64? = nil) -> NiuProvisioningStartResult {
        guard active else { return .failure(.inactiveUI) }
        guard sessionMatches, providerReady, expectedGeneration > 0,
              generation == expectedGeneration else { return .failure(.sessionChanged) }
        guard let bound = boundSSID, !bound.isEmpty else { return .failure(.stalePreset) }
        guard decision.mayAutoStartAfterReady else {
            switch decision {
            case .unknownStatus(_): return .failure(.unknownStatus)
            case .busy(_): return .failure(.busy)
            case .rejected: return .failure(.rejected)
            case .abnormal(_): return .failure(.abnormal)
            default: return .failure(.notAccepted)
            }
        }
        if let joined = joinedSSID {
            guard !joined.isEmpty else { return .failure(.notJoined) }
            guard joined.utf8.elementsEqual(bound.utf8) else { return .failure(.stalePreset) }
        } else {
            guard let manualRoute else { return .failure(.notJoined) }
            guard manualRoute.revision == currentRevision, manualRoute.server == serverIPv4,
                  manualRoute.local == confirmedLocal,
                  NiuDashboardAP.link(manualRoute.server, candidates: candidates)?.address == manualRoute.local
            else { return .failure(.routeMismatch) }
        }
        guard freshTCP else { return .failure(.waitingTCP) }
        guard let raw = serverIPv4?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .failure(.missingAddress)
        }
        if NiuIPv4.issue(raw, allowEmpty: false) != nil { return .failure(.invalidAddress) }
        let eligible = NiuLocalLinkPolicy.eligibleCandidates(candidates).filter {
            NiuLocalLinkPolicy.role(forInterface: $0.interface) == .wifi
        }
        guard !eligible.map(\.address).contains(raw) else { return .failure(.invalidAddress) }
        let selection = NiuLocalLinkPolicy.select(eligible, for: .instrumentWiFi, target: raw)
        guard case .selected(let local) = selection,
              NiuLocalLinkPolicy.role(forInterface: local.interface) == .wifi,
              NiuIPv4.sameSubnet(local.address, raw, prefixLength: local.prefixLength) else {
            return .failure(.routeMismatch)
        }
        guard let confirmedLocal, confirmedLocal == local.address else { return .failure(.routeMismatch) }
        return .success(raw)
    }
}

enum NiuWiFiProjectionRejection: Equatable, Sendable {
    case noProvider
    case providerNotReady
    case staleGeneration
    case modeNotSupported(NiuWifiLinkMode)
    case notConnected(NiuHotspotState)
    case tcpNotReady
    case missingAddress
    case invalidAddress(NiuIPv4Issue)
    case selfAddress
    case foreignSubnet(local: [String], target: String)

    var message: String {
        switch self {
        case .noProvider:
            return CWL("未接入已授权车辆适配器，无法读取仪表地址；请手动填写仪表 IPv4。")
        case .providerNotReady:
            return CWL("已授权适配器未就绪，无法读取仪表地址；请手动填写。")
        case .staleGeneration:
            return CWL("车辆会话已变化，已丢弃本次读到的地址；请重试或手动填写。")
        case .modeNotSupported(let mode):
            return CWL("{1} 不使用车辆读取的 hotspot 地址；请手动填写。", [mode.title])
        case .notConnected(let state):
            return CWL("车辆热点状态为「{1}」，未确认已连接；不会使用该地址。", [state.title])
        case .tcpNotReady:
            return CWL("车辆报告 TCP 未就绪；不会使用该地址。")
        case .missingAddress:
            return CWL("车辆没有上报 TCP 服务器 IPv4；请手动填写。")
        case .invalidAddress(let issue):
            return issue.message
        case .selfAddress:
            return CWL("车辆上报的地址与本机地址相同，已拒绝。")
        case .foreignSubnet(let local, let target):
            let text = local.isEmpty ? CWL("无") : local.joined(separator: "、")
            return CWL("车辆地址 {1} 与本机（{2}）不在同一网段，已拒绝。", [target, text])
        }
    }
}

enum NiuWiFiProjectionApplyResult: Equatable, Sendable {
    case usable(server: String)
    case rejected(NiuWiFiProjectionRejection)

    var server: String? {
        if case .usable(let server) = self { return server }
        return nil
    }
}

enum NiuWiFiProjectionGate {
    /// Pure validation of a vehicle-reported address. Requires a ready provider,
    /// the same active generation, a supported non-dashboard mode, a confirmed
    /// connected hotspot with ready TCP, a valid non-self address and a local
    /// interface in the same /24.
    static func validate(info: NiuWiFiProjectionInfo?,
                                providerReady: Bool,
                                generation: UInt32,
                                expectedGeneration: UInt32,
                                mode: NiuWifiLinkMode,
                                localAddresses: [String]) -> NiuWiFiProjectionApplyResult {
        switch mode {
        case .phoneHotspot, .joinedNetwork:
            break
        case .instrumentWiFi, .wifiDirectP2P:
            return .rejected(.modeNotSupported(mode))
        }
        guard providerReady else { return .rejected(.providerNotReady) }
        guard generation == expectedGeneration else { return .rejected(.staleGeneration) }
        guard let info else { return .rejected(.missingAddress) }
        let canProbe = mode == .phoneHotspot && info.phoneTCPCandidate && info.hotspotState != .failed
        guard info.hotspotState == .connected || canProbe else {
            return .rejected(.notConnected(info.hotspotState))
        }
        guard info.tcpReady || canProbe else { return .rejected(.tcpNotReady) }
        guard let raw = info.serverIPv4?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return .rejected(.missingAddress)
        }
        if let issue = NiuIPv4.issue(raw, allowEmpty: false) {
            return .rejected(.invalidAddress(issue))
        }
        if localAddresses.contains(raw) { return .rejected(.selfAddress) }
        let eligible = localAddresses.filter { NiuIPv4.isValid($0) }
        guard !eligible.isEmpty else {
            return .rejected(.foreignSubnet(local: localAddresses, target: raw))
        }
        guard eligible.contains(where: { NiuIPv4.sameSubnet($0, raw) }) else {
            return .rejected(.foreignSubnet(local: eligible, target: raw))
        }
        return .usable(server: raw)
    }
}

/// Process-wide, explicitly populated in-process registry for the authorized
/// vehicle adapter. It has no default implementation and grants no authorization.
final class NiuAuthorizedVehicleAdapterRegistry {
    static let shared = NiuAuthorizedVehicleAdapterRegistry()
    weak var projectionInfoSource: NiuWiFiProjectionInfoSource?
    /// Strongly retained coordinator installed by an opt-in integration.
    var installedProjectionCoordinator: NiuProjectionSessionCoordinator?

    private init() {}
}

// MARK: - Projection status field (read-only)

enum NiuProjectionStatusDecodeError: Error, Equatable, CustomStringConvertible {
    case invalidLength(Int)
    case invalidPrefix
    case malformedTagSequence
    case duplicateTag(Int)
    case unknownTag(Int)
    case missingRequiredField
    case nonzeroPadding
    case invalidAddress

    var description: String {
        switch self {
        case .invalidLength(let count): return CWL("投影状态字段长度 {1} 无效（应为 40）", [String(describing: (count))])
        case .invalidPrefix: return CWL("投影状态字段前缀不是 NW")
        case .malformedTagSequence: return CWL("投影状态字段标签长度越界")
        case .duplicateTag(let tag): return CWL("投影状态字段重复标签 {1}", [String(describing: (tag))])
        case .unknownTag(let tag): return CWL("投影状态字段未知标签 {1}", [String(describing: (tag))])
        case .missingRequiredField: return CWL("投影状态字段缺少地址、TCP 或热点状态")
        case .nonzeroPadding: return CWL("投影状态字段填充区非零")
        case .invalidAddress: return CWL("投影状态字段地址无效")
        }
    }
}

struct NiuPartialProjectionStatus: Equatable, Sendable {
    let serverIPv4: String?
    let tcpStatusRaw: UInt8?
    let hotspotState: NiuHotspotState?
    let ignoredFieldCount: Int

    /// Dashboard AP readiness only requires a structurally valid TCP=2 field.
    /// IP and hotspot fields belong to the external-WLAN path and may be absent;
    /// an explicit hotspot failure or unknown hotspot value still rejects readiness.
    var reportsAPTCPReady: Bool {
        guard tcpStatusRaw == 2 else { return false }
        guard let hotspotState else { return true }
        switch hotspotState {
        case .disconnected, .connecting, .connected: return true
        case .failed, .unknown: return false
        }
    }
}

struct NiuProjectionStatusSnapshot: Equatable, Sendable {
    let serverIPv4: String
    let tcpStatusRaw: UInt8?
    // The network status is permission to try TCP, never proof of an open socket.
    var reportsTCPReady: Bool { hotspotState == .connected && tcpStatusRaw == 2 }
    let hotspotState: NiuHotspotState
    let ignoredFieldCount: Int
}

/// Decodes only the already-authorized 40-byte projection status field:
/// "NW" + one reserved byte, then unordered (tag, fixed-length value) pairs from
/// byte 3, with zero padding at the end. TCP readiness is not guessed here; the
/// event source interprets that byte through its own callback.
enum NiuProjectionStatusDecoder {
    static let fieldLength = 40

    // nil is unrelated traffic. A malformed status value must invalidate any previous hint.
    static func field(from input: Data) -> Data? {
        if input.starts(with: [0x4e, 0x57]) { return input }
        guard (1...4096).contains(input.count),
              let raw = String(data: input, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return nil }
        let value: String
        if raw.hasPrefix("{") {
            guard let envelope = try? JSONSerialization.jsonObject(with: input) as? [String: Any],
                  let field = envelope["db_wifi_projection_info"] else { return nil }
            if let fields = field as? [String: Any] { return namedStatus(fields) }
            guard let hex = field as? String else { return Data() }
            value = hex
        } else {
            guard raw.prefix(4).lowercased() == "4e57" else { return nil }
            value = raw
        }
        let bytes = Array(value.utf8)
        guard bytes.count == fieldLength * 2 else { return Data() }
        var result = Data()
        for i in stride(from: 0, to: bytes.count, by: 2) {
            let pair = bytes[i..<(i + 2)]
            guard pair.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                  let byte = UInt8(String(decoding: pair, as: UTF8.self), radix: 16) else { return Data() }
            result.append(byte)
        }
        return result
    }

    // Normalize one SDK event only. Missing fields must never reuse a previous IP.
    private static func namedStatus(_ fields: [String: Any]) -> Data {
        var bytes: [UInt8] = [0x4e, 0x57, 0]
        let names = ["tcpServreIP", "tcpServerIP"].filter { fields[$0] != nil }
        guard names.count <= 1 else { return Data() }
        if let name = names.first {
            guard let text = fields[name] as? String, let octets = NiuIPv4.octets(text),
                  octets.map(String.init).joined(separator: ".") == text else { return Data() }
            bytes.append(1)
            bytes.append(contentsOf: octets.map { UInt8($0) })
        }
        for (name, tag) in [("tcpServerStatus", UInt8(2)), ("hotspotConnectionStatus", UInt8(3))] {
            guard let value = fields[name] else { continue }
            guard let number = value as? NSNumber, String(cString: number.objCType) != "c",
                  let raw = UInt8(number.stringValue) else { return Data() }
            bytes.append(contentsOf: [tag, raw])
        }
        guard bytes.count > 3 else { return Data() }
        return Data(bytes + Array(repeating: 0, count: fieldLength - bytes.count))
    }

    static func decode(_ data: Data) -> Result<NiuProjectionStatusSnapshot, NiuProjectionStatusDecodeError> {
        decode(data, onProgress: { _ in })
    }

    /// Progress is emitted only after the entire field has passed structural
    /// checks. Preflight never supplies an address from a partial report.
    enum HotspotPreflight: Equatable { case submit, observe, reuse, reject }

    /// Decide only after the complete field structure, tags, padding and any
    /// present address have been validated. Never rely on decode callbacks that
    /// may fire before required fields/address validation.
    static func preflight(_ data: Data) -> HotspotPreflight {
        let parsed: ParsedStatus
        switch parse(data) {
        case .failure:
            return .reject
        case .success(let value):
            parsed = value
        }
        let hotspot = parsed.hotspotStatus.map { NiuHotspotState.decode(Int($0)) }
        let tcp = parsed.tcpStatus
        if let hotspot, hotspot == .unknown { return .reject }
        if hotspot == .failed { return .reject }
        if let tcp, tcp > 2 { return .reject }
        let explicitIdle = tcp == 0 && hotspot == .disconnected
        if let address = parsed.address {
            let text = address.map(String.init).joined(separator: ".")
            // Android alignment: 0.0.0.0 is accepted only as the unassigned-IP
            // sentinel for explicit idle. It is never a reusable address.
            if address == [0, 0, 0, 0] {
                return explicitIdle ? .submit : .reject
            }
            guard NiuIPv4.isValid(text) else { return .reject }
        }
        // Explicit idle requires both status fields present and exactly TCP=0,
        // hotspot=0. A missing address field is legal and does not guess a gateway.
        if explicitIdle { return .submit }
        // Existing TCP=2 (including AP-only partial fields) without hotspot
        // failure only indicates an existing service worth read-only checking.
        // It never authorizes a write, auto network switch or auto start.
        if tcp == 2 { return .reuse }
        if hotspot == .connecting || hotspot == .connected {
            return .observe
        }
        if tcp == 1 { return .observe }
        return .reject
    }

    private struct ParsedStatus {
        let address: [UInt8]?
        let tcpStatus: UInt8?
        let hotspotStatus: UInt8?
        let ignoredFieldCount: Int
    }

    private static func parse(_ data: Data, phonePoll: Bool = false) -> Result<ParsedStatus, NiuProjectionStatusDecodeError> {
        let bytes = [UInt8](data)
        guard bytes.count == fieldLength else { return .failure(.invalidLength(bytes.count)) }
        guard bytes[0] == 0x4E, bytes[1] == 0x57, phonePoll || bytes[2] == 0 else { return .failure(.invalidPrefix) }

        var index = 3
        var address: [UInt8]?
        var tcpStatus: UInt8?
        var hotspotStatus: UInt8?
        var seen = Set<Int>()
        var ignoredFieldCount = 0

        while index < fieldLength {
            let tag = Int(bytes[index])
            // An authorized phone poll can use the known prefix before a vendor extension.
            if phonePoll, address != nil, valueLength(forTag: tag) == nil { break }
            if tag == 0 {
                guard bytes[index..<fieldLength].allSatisfy({ $0 == 0 }) else {
                    return .failure(.nonzeroPadding)
                }
                break
            }
            guard let length = valueLength(forTag: tag) else {
                return .failure(.unknownTag(tag))
            }
            guard !seen.contains(tag) else { return .failure(.duplicateTag(tag)) }
            guard index + 1 + length <= fieldLength else {
                return .failure(.malformedTagSequence)
            }
            seen.insert(tag)
            let start = index + 1
            switch tag {
            case 1:
                address = Array(bytes[start..<(start + length)])
            case 2:
                tcpStatus = bytes[start]
            case 3:
                hotspotStatus = bytes[start]
            default:
                ignoredFieldCount += 1
            }
            index = start + length
        }
        return .success(ParsedStatus(address: address, tcpStatus: tcpStatus,
                                     hotspotStatus: hotspotStatus,
                                     ignoredFieldCount: ignoredFieldCount))
    }

    /// Structurally validated partial status for the dashboard AP path. It is
    /// published only after the full field structure passes: length, prefix,
    /// tags, no duplicates, zero padding and a valid address when present.
    static func decodePartial(_ data: Data) -> Result<NiuPartialProjectionStatus, NiuProjectionStatusDecodeError> {
        switch parse(data) {
        case .failure(let error):
            return .failure(error)
        case .success(let parsed):
            let server: String?
            if let address = parsed.address {
                let text = address.map(String.init).joined(separator: ".")
                guard NiuIPv4.isValid(text) else { return .failure(.invalidAddress) }
                server = text
            } else {
                server = nil
            }
            return .success(NiuPartialProjectionStatus(
                serverIPv4: server,
                tcpStatusRaw: parsed.tcpStatus,
                hotspotState: parsed.hotspotStatus.map { NiuHotspotState.decode(Int($0)) },
                ignoredFieldCount: parsed.ignoredFieldCount))
        }
    }

    static func decode(_ data: Data, onIdle: () -> Void = {}, onJoining: () -> Void = {},
                       onTCPStatus: (UInt8) -> Void = { _ in },
                       allowMissingPhoneTCP: Bool = false,
                       onProgress: (NiuHotspotState) -> Void)
        -> Result<NiuProjectionStatusSnapshot, NiuProjectionStatusDecodeError> {
        let parsed: ParsedStatus
        switch parse(data, phonePoll: allowMissingPhoneTCP) {
        case .failure(let error):
            return .failure(error)
        case .success(let value):
            parsed = value
        }
        if let tcpStatus = parsed.tcpStatus { onTCPStatus(tcpStatus) }
        // Hotspot status 2 is an explicit failure, never idle; a missing status
        // field is incomplete and never counts as explicit idle either.
        if parsed.tcpStatus == 0 && parsed.hotspotStatus == 0 { onIdle() }
        if (parsed.hotspotStatus == 1 || parsed.hotspotStatus == 3), (parsed.tcpStatus ?? 0) <= 2 { onJoining() }
        if let hotspotStatus = parsed.hotspotStatus { onProgress(.decode(Int(hotspotStatus))) }
        guard let address = parsed.address,
              (allowMissingPhoneTCP && parsed.hotspotStatus != 2) || (parsed.hotspotStatus != nil && parsed.tcpStatus != nil) else {
            return .failure(.missingRequiredField)
        }
        let server = address.map(String.init).joined(separator: ".")
        guard NiuIPv4.isValid(server) else { return .failure(.invalidAddress) }
        return .success(NiuProjectionStatusSnapshot(serverIPv4: server,
                                                   tcpStatusRaw: parsed.tcpStatus,
                                                hotspotState: parsed.hotspotStatus.map { NiuHotspotState.decode(Int($0)) } ?? .unknown,
                                                   ignoredFieldCount: parsed.ignoredFieldCount))
    }

    private static func valueLength(forTag tag: Int) -> Int? {
        switch tag {
        case 1: return 4
        case 2, 3, 4, 5, 6: return 1
        default: return nil
        }
    }
}

/// Already-authorized, in-process upstream event source. There is no default
/// implementation: without an explicit injection the coordinator stays
/// unavailable and never claims a vehicle session.
protocol NiuProjectionEventSource: AnyObject {
    /// Positive for one live authorized session.
    var projectionSessionGeneration: UInt32 { get }
    var projectionSessionIsActive: Bool { get }
    /// Explicit navigation-slot availability from the authorized reply.
    func isNavigationIdle() -> Bool
    /// Provider-owned interpretation of the raw TCP status byte.
    func isTcpReady(rawStatus: UInt8) -> Bool
    /// Subscribe or unsubscribe; the provider delivers only its own authorized field.
    func setProjectionStatusHandler(_ handler: ((Data) -> Void)?)
}

/// Typed, authorized SDK calls only. The owner checks the generation and navigation
/// slot at the write and delivers matching vehicle replies on the main queue.
protocol NiuDashboardHotspotBusiness: AnyObject {
    var dashboardReadBlocked: Bool { get }
    func beginDashboardStatusCheck(generation: UInt32) -> Bool
    func prepareDashboard(generation: UInt32, completion: @escaping (NiuNetworkReply) -> Void)
}

protocol NiuHotspotBusiness: AnyObject {
    var generation: UInt32 { get }
    var vehicleName: String { get }
    var supportsVehicleNetwork: Bool? { get }
    var supportsPhoneHotspotCompatibility: Bool { get }
    /// Verified read-only mass-production ticket matched against the current
    /// account credential for this exact FX Pro 2025 phone-hotspot session.
    var verifiedFXProTicket: Bool { get }
    var authorized: Bool { get }
    var navigationIdle: Bool { get }
    func startHotConfig(_ profile: NiuNetworkProfile, type: Int, generation: UInt32,
                        completion: @escaping (NiuNetworkReply) -> Void)
    func startPhoneHotspotCompatibility(_ profile: NiuNetworkProfile, generation: UInt32,
                                        completion: @escaping (NiuNetworkReply) -> Void)
    func startVehicleNetwork(_ profile: NiuNetworkProfile, generation: UInt32,
                             completion: @escaping (NiuNetworkReply) -> Void)
    func readHotspotStatus(generation: UInt32, completion: @escaping (Data?) -> Void)
    func readTCPStatus(type: Int, generation: UInt32, completion: @escaping (Data?) -> Void)
    func readPhoneHotspotCompatibilityStatus(generation: UInt32, completion: @escaping (Data?) -> Void)
    /// NX direct read-only preflight: forwards validated query business result
    /// (wifiOccupied / bluetoothOccupied / abnormalCode) without changing normal
    /// provisioning queries that only accept a 40-byte status field.
    func readDirectPreflightStatus(generation: UInt32,
                                   completion: @escaping (NiuBLEDirectQueryObservation) -> Void)
}

extension NiuHotspotBusiness {
    var supportsPhoneHotspotCompatibility: Bool { false }
    var verifiedFXProTicket: Bool { false }
    func readDirectPreflightStatus(generation: UInt32,
                                   completion: @escaping (NiuBLEDirectQueryObservation) -> Void) {
        readTCPStatus(type: 1, generation: generation) { data in
            if let data, data.count == NiuProjectionStatusDecoder.fieldLength {
                completion(.status(data))
            } else if data != nil {
                completion(.invalid)
            } else {
                completion(.noData)
            }
        }
    }
    func startPhoneHotspotCompatibility(_ profile: NiuNetworkProfile, generation: UInt32,
                                        completion: @escaping (NiuNetworkReply) -> Void) {
        startHotConfig(profile, type: 1, generation: generation, completion: completion)
    }
    func readPhoneHotspotCompatibilityStatus(generation: UInt32, completion: @escaping (Data?) -> Void) {
        readTCPStatus(type: 1, generation: generation, completion: completion)
    }
}

/// Opaque, read-only binding for the live BLE vehicle/session/source used by
/// NX direct preflight. It contains no peer name, digest, address or credential.
struct NiuDirectStartupBLEBinding: Equatable, Sendable {
    let sessionEpoch: UUID
    let sourceGeneration: UInt32
    let sourceActivation: UInt64

    init(sessionEpoch: UUID, sourceGeneration: UInt32, sourceActivation: UInt64 = 0) {
        self.sessionEpoch = sessionEpoch
        self.sourceGeneration = sourceGeneration
        self.sourceActivation = sourceActivation
    }
}

/// Pure cancellation/generation guard for NX direct startup's BLE preflight.
/// It never starts anything by itself; stale tokens, changed model/mode/source/
/// binding, duplicate starts and post-cancel callbacks are rejected.
struct NiuDirectStartupPreflightContext: Equatable, Sendable {
    let model: NiuModelIdentity?
    let linkMode: NiuWifiLinkMode
    let projectionSource: String
    let binding: NiuDirectStartupBLEBinding?

    init(model: NiuModelIdentity?, linkMode: NiuWifiLinkMode,
         projectionSource: String = "", binding: NiuDirectStartupBLEBinding? = nil) {
        self.model = model
        self.linkMode = linkMode
        self.projectionSource = projectionSource
        self.binding = binding
    }
}

struct NiuDirectStartupPreflightState: Equatable, Sendable {
    private(set) var token: UUID?
    private var context: NiuDirectStartupPreflightContext?

    var isInFlight: Bool { token != nil }

    mutating func begin(_ current: NiuDirectStartupPreflightContext) -> UUID? {
        guard token == nil, current.binding != nil else { return nil }
        let next = UUID()
        token = next
        context = current
        return next
    }

    mutating func complete(token: UUID, current: NiuDirectStartupPreflightContext) -> Bool {
        guard self.token == token, context == current else { return false }
        self.token = nil
        self.context = nil
        return true
    }

    mutating func cancel() {
        token = nil
        context = nil
    }
}

/// Watchdog fallback: only the same still-valid opaque BLE binding/model/mode
/// may degrade to unverified and allow the manually joined network; any change
/// or uncertainty aborts this startup instead of bypassing the guard.
enum NiuDirectStartupPreflightTimeoutPolicy {
    static func result(expected: NiuDirectStartupPreflightContext,
                       current: NiuDirectStartupPreflightContext) -> NiuBLEDirectPreflightResult {
        guard expected.binding != nil, expected == current else {
            return .cancelled(CWL("车辆蓝牙会话、代次、投屏来源、车型或连接方式已变化，预检超时前已取消；请重新点击启动。"))
        }
        return .unverified(CWL("仪表蓝牙只读核验超时，占用未核验；同一有效上下文下继续使用手动已连接的直连网络。"))
    }
}

/// Separate read-only result channel for NX direct preflight. Only a validated
/// NiuHotspot20 query business result may mark occupied/refused; invalid frames,
/// missing replies, transitioning networks or unknown TCP states stay unverified.
enum NiuBLEDirectQueryObservation: Equatable, Sendable {
    case status(Data)
    case noData
    case invalid
    case wifiOccupied
    case bluetoothOccupied
    case abnormalCode(Int)
}

/// NX 直连启动前的 BLE 只读占用/服务核验结果。只消费已授权会话的只读查询，
/// 不发送密码、不调用可能切换 AP/其它网络的 prepareDashboard 写指令。
enum NiuBLEDirectPreflightResult: Equatable, Sendable {
    case ready(String)
    case idle(String)
    case unverified(String)
    case occupied(String)
    case refused(String)
    /// Session/vehicle/generation changed or host cancelled while probing:
    /// abort this startup instead of continuing with a stale callback.
    case cancelled(String)

    /// 只有明确占用或明确拒绝阻止手动已连接网络启动；无蓝牙/无回执仅提示未核验。
    var blocksStartup: Bool {
        switch self {
        case .occupied, .refused: return true
        case .ready, .idle, .unverified, .cancelled: return false
        }
    }

    var allowsStartup: Bool {
        switch self {
        case .ready, .idle, .unverified: return true
        case .occupied, .refused, .cancelled: return false
        }
    }

    var message: String {
        switch self {
        case .ready(let message), .idle(let message), .unverified(let message),
             .occupied(let message), .refused(let message), .cancelled(let message):
            return message
        }
    }
}

enum NiuBLEDirectOccupancyClassifier {
    /// Classifies one validated read-only BLE observation for P2P direct start.
    /// BLE 09 (wifiOccupied) / 06 (bluetoothOccupied) / abnormalCode are explicit
    /// vehicle replies, distinct from TCP 05/09 heartbeat/handshake traffic and
    /// from ordinary connecting/TCP-not-ready/unknown status fields.
    static func classify(navigationIdle: Bool,
                         observation: NiuBLEDirectQueryObservation) -> NiuBLEDirectPreflightResult {
        guard navigationIdle else {
            return .occupied(CWL("仪表导航或投屏通道正忙（BLE 状态），已阻止启动；请先结束其它投屏或导航后手动重试。"))
        }
        switch observation {
        case .wifiOccupied:
            return .occupied(CWL("仪表蓝牙回报 BLE 09 通道占用/明确拒绝（不是 TCP 05/09 心跳），已阻止启动；请先停止其它投屏或蓝牙连接后手动重试。"))
        case .bluetoothOccupied:
            return .occupied(CWL("仪表蓝牙回报 BLE 06 蓝牙通道占用/明确拒绝，已阻止启动；请先停止其它蓝牙连接或投屏后手动重试。"))
        case .abnormalCode(let code):
            return .refused(CWL("仪表蓝牙回报异常状态码 {1}（{2}），已阻止启动；请先检查仪表后手动重试。",
                                [String(code), NiuBleAbnormalReply.description(for: code)]))
        case .noData:
            return .unverified(CWL("已授权蓝牙未返回只读网络状态，占用未核验；保留手动已连接的直连网络可用。"))
        case .invalid:
            return .unverified(CWL("已授权蓝牙回包无效或不完整，不作明确占用/拒绝；占用未核验，保留手动已连接的直连网络可用。"))
        case .status(let data):
            guard data.count == NiuProjectionStatusDecoder.fieldLength else {
                return .unverified(CWL("已授权蓝牙返回状态帧不完整（{1} 字节），占用未核验；保留手动已连接的直连网络可用。",
                                       [String(data.count)]))
            }
            switch NiuProjectionStatusDecoder.decodePartial(data) {
            case .failure:
                return .unverified(CWL("已授权蓝牙返回状态字段格式不符，占用未核验；保留手动已连接的直连网络可用。"))
            case .success(let partial):
                // Historical hotspot failure, connecting/join transitions, TCP=1
                // and unknown TCP values are not explicit occupancy/refusal.
                if partial.hotspotState == .failed {
                    return .unverified(CWL("BLE 只读状态：历史热点失败不当作明确拒绝，占用未核验；继续使用手动已连接网络。"))
                }
                if partial.hotspotState == .connecting {
                    return .unverified(CWL("BLE 只读状态：仪表网络正在连接，暂未就绪；占用未核验，继续使用手动已连接网络。"))
                }
                if partial.tcpStatusRaw == 2,
                   partial.hotspotState == .connected || partial.hotspotState == nil {
                    return .ready(CWL("BLE 只读状态：仪表 TCP 11119 服务就绪，继续 NX 直连启动（未发送密码或切换 AP 指令）。"))
                }
                if partial.tcpStatusRaw == 0, partial.hotspotState == .disconnected {
                    return .idle(CWL("BLE 只读状态：仪表网络空闲且通道未占用，继续 NX 直连启动（不发送切换 AP 指令或密码）。"))
                }
                return .unverified(CWL("BLE 只读状态：网络连接中、TCP 暂未就绪或状态未知，占用未核验；继续使用手动已连接网络。"))
            }
        }
    }
}

/// Manual Wi-Fi repair options: a valid saved network for the current vehicle
/// and mode may be reconnected through the system; no credentials are modified.
enum NiuWiFiRepairReconnect {
    static func validSavedSSID(mode: NiuWifiLinkMode,
                               selection: NiuWiFiJoin.AutoJoinSelectionState,
                               presetExists: Bool,
                               isOpen: Bool,
                               passwordValid: Bool) -> String? {
        guard mode == .instrumentWiFi || mode == .joinedNetwork,
              case .valid(let ssid) = selection,
              !ssid.isEmpty, ssid != NiuNetworkProfile.exampleSSID,
              presetExists, isOpen || passwordValid else { return nil }
        return ssid
    }
}

/// Manual guidance is available independently of the authenticated restart action.
enum NiuDashboardWiFiRepair {
    static let title = CWL("修复仪表 Wi-Fi")
    static let entryDetail = CWL("停车后手动重连或通过蓝牙重启仪表（实验）")

    static func blockReason(running: Bool, waitingForNetwork: Bool,
                            independentCasting: Bool) -> String? {
        if running { return CWL("投屏运行中不可操作，请先停止投屏。") }
        if waitingForNetwork { return CWL("正在连接或等待网络，请先停止当前连接再修复。") }
        if independentCasting { return CWL("独立投屏运行中不可操作，请先停止投屏；仅本地预览时可用。") }
        return nil
    }

    static func firstConfirmationMessage(mode: NiuWifiLinkMode) -> String {
        CWL("仅限安全停车且已停止投屏（当前：{1}）。可手动重连，或连接蓝牙核对车辆后单独确认重启。不会清除密码或预设。",
            [mode.title])
    }

    static let finalConfirmationMessage = CWL("重启会暂时中断仪表显示，尚未实车验证。请确认车辆已安全停稳、没有升级任务。只发送一次，不会自动重启或重试，不能保证恢复 Wi-Fi。")

    static func steps(mode: NiuWifiLinkMode) -> [String] {
        var list = [
            CWL("1. 停车并停止投屏。查看选项不会自动重启仪表。"),
            CWL("2. 官方小牛 App 的投屏导航失败弹窗可能提供“修复车辆 WiFi”，也可按提示重新连接仪表网络。"),
            CWL("3. 在系统设置确认已加入仪表网络（{1}），再回本应用手动启动投屏。", [mode.title])
        ]
        if mode == .instrumentWiFi || mode == .joinedNetwork {
            list.append(CWL("4. 有已保存的有效网络时可点“系统重连已保存网络”；否则打开 Wi-Fi 预设核对或重新检查本机地址。"))
        } else {
            list.append(CWL("4. 可打开 Wi-Fi 预设核对网络或重新检查本机地址；该模式不会自动切换网络。"))
        }
        return list
    }
}

final class NiuHotspotAdapter: NiuProjectionEventSource, NiuAuthorizedNetworkSetup {
    /// Extended acknowledgement budget for NIU phone-hotspot compatibility
    /// initialization + single credential write, shared with Receiver.
    static let fxPhoneHotspotCompatibilityAcknowledgementTimeout: TimeInterval = 10
    let link: NiuHotspotBusiness
    let projectionSessionGeneration: UInt32
    let setupVehicleName: String
    private let network: Bool?
    private var handler: ((Data) -> Void)?
    private var activeRequest: UUID?
    private var expiresAt: TimeInterval = 0
    /// Wait route bound to the actual submission branch chosen for this setup
    /// attempt. A dashboard AP submission must keep polling the TCP status even
    /// when the vehicle also declares vehicle-network support.
    private enum SubmittedBranch { case dashboard, phoneHotspotConfig, phoneHotspotCompatibility, vehicleNetwork }
    private var submittedBranch: SubmittedBranch?
    var allowMissingPhoneTCP = false
    var isPhoneHotspotCompatibilityAttempt: Bool { submittedBranch == .phoneHotspotCompatibility }
    var phoneStatusReadPending: Bool {
        isPhoneHotspotCompatibilityAttempt && activeRequest != nil && ProcessInfo.processInfo.systemUptime < expiresAt
    }
    private func reserve(timeout: TimeInterval) -> UUID? {
        let now = ProcessInfo.processInfo.systemUptime
        guard activeRequest == nil || now >= expiresAt else { return nil }
        let token = UUID()
        activeRequest = token
        expiresAt = now + timeout
        return token
    }
    private func finish(_ token: UUID) -> Bool {
        guard activeRequest == token else { return false }
        activeRequest = nil
        return ProcessInfo.processInfo.systemUptime < expiresAt
    }
    private(set) var networkStatusRevision: UInt64 = 0

    init(_ link: NiuHotspotBusiness) {
        self.link = link
        projectionSessionGeneration = link.generation
        setupVehicleName = link.vehicleName
        network = link.supportsVehicleNetwork
    }

    var projectionSessionIsActive: Bool {
        // Missing sup_conf_network stays bounded to an explicitly verified
        // compatibility ticket on an eligible NIU phone-hotspot attempt; never
        // a guessed flag. Explicit values still require exact equality with the
        // session's captured capability.
        let vehicleNetworkBound = network == link.supportsVehicleNetwork &&
            (network != nil || (link.verifiedFXProTicket && link.supportsPhoneHotspotCompatibility))
        return link.authorized && projectionSessionGeneration > 0 && link.generation == projectionSessionGeneration &&
            !setupVehicleName.isEmpty && setupVehicleName == link.vehicleName &&
            vehicleNetworkBound
    }

    /// Before any submission, fall back to the capability's read route. Once a
    /// request has been submitted, keep the route tied to that request's path so
    /// a dashboard AP poll can never switch to the phone-hotspot query.
    var networkWaitRoute: NiuNetworkWaitRoute {
        switch submittedBranch {
        case .some(.vehicleNetwork): return .hotspot
        case .some(.phoneHotspotCompatibility): return .phoneHotspotCompatibility
        case .some(.phoneHotspotConfig), .some(.dashboard): return .tcp
        case .none: return network == true ? .hotspot : .tcp
        }
    }
    func isNavigationIdle() -> Bool { link.navigationIdle }
    func isTcpReady(rawStatus: UInt8) -> Bool { rawStatus == 2 }
    func setProjectionStatusHandler(_ handler: ((Data) -> Void)?) {
        activeRequest = nil
        allowMissingPhoneTCP = false
        submittedBranch = nil
        dashboardTCPReady = false
        dashboardServerIPv4 = nil
        dashboardHotspotState = .unknown
        self.handler = handler
    }

    func supportsSetup(_ mode: NiuWifiLinkMode) -> Bool {
        // Unknown `sup_conf_network` stays protected: phone hotspot is allowed
        // when the vehicle explicitly declares either false or true, or for the
        // known fixed mode-1 compatibility branch on a verified ticket matched
        // to the current account credential (never guessed).
        let fxVerifiedFallback = network == nil && link.verifiedFXProTicket &&
            link.supportsPhoneHotspotCompatibility
        return projectionSessionIsActive && link.navigationIdle &&
            ((mode == .phoneHotspot && (network != nil || fxVerifiedFallback)) ||
             (mode == .joinedNetwork && network == true) ||
             (mode == .instrumentWiFi && network != nil && link is NiuDashboardHotspotBusiness))
    }

    func submitNetwork(_ request: NiuNetworkRequest, generation: UInt32,
                       completion: @escaping (NiuNetworkReply) -> Void) {
        let mode: NiuWifiLinkMode
        let profile: NiuNetworkProfile
        switch request {
        case .joinPhoneHotspot(let ap): mode = .phoneHotspot; profile = ap
        case .joinConfiguredNetwork(let ap): mode = .joinedNetwork; profile = ap
        case .prepareDashboard:
            guard let ap = link as? NiuDashboardHotspotBusiness,
                  generation == projectionSessionGeneration, supportsSetup(.instrumentWiFi),
                  handler != nil, let token = reserve(timeout: 5) else { completion(.rejected); return }
            submittedBranch = .dashboard
            ap.prepareDashboard(generation: generation) { [weak self] result in
                guard let self, self.finish(token) else { return }
                completion(self.supportsSetup(.instrumentWiFi) ? result : .rejected)
            }
            return
        }
        let phoneCompatibility = mode == .phoneHotspot && link.supportsPhoneHotspotCompatibility
        let reservationTimeout: TimeInterval = phoneCompatibility
            ? Self.fxPhoneHotspotCompatibilityAcknowledgementTimeout : 5
        guard profile.valid, generation == projectionSessionGeneration, supportsSetup(mode),
              handler != nil, let token = reserve(timeout: reservationTimeout) else { completion(.rejected); return }
        let reply: (NiuNetworkReply) -> Void = { [weak self] result in
            guard let self, self.finish(token) else { return }
            completion(self.supportsSetup(mode) ? result : .rejected)
        }
        if mode == .phoneHotspot, link.supportsPhoneHotspotCompatibility {
            // Selected at request time and scoped to this attempt. Phone
            // hotspot compatibility uses the fixed 5A A5 frame/query route for
            // every NIU preset even when vehicle-network capability is true.
            submittedBranch = .phoneHotspotCompatibility
            link.startPhoneHotspotCompatibility(profile, generation: generation) { [weak self] result in
                guard let self, self.finish(token) else { return }
                switch result {
                case .observing:
                    // Only the bounded read-only verification path (successful
                    // write, no ACK/error/malformed/partial, session valid) uses
                    // observing; it is never auto-approved as accepted.
                    completion(self.supportsSetup(mode) ? .observing : .rejected)
                case .reusing:
                    completion(.rejected)
                default:
                    completion(self.supportsSetup(mode) ? result : .rejected)
                }
            }
        } else if network == true {
            submittedBranch = .vehicleNetwork
            link.startVehicleNetwork(profile, generation: generation, completion: reply)
        } else {
            submittedBranch = .phoneHotspotConfig
            // The SDK interface accepts protocol type 1 only; business scene
            // and protocol fields stay separate in NiuHotspot20.configure.
            link.startHotConfig(profile, type: 1, generation: generation, completion: reply)
        }
    }

    /// After a verified same-device reconnect, bind the fresh adapter to the
    /// read-only compatibility query route without sending any credential frame.
    @discardableResult
    func resumeRecoveredPhoneHotspotPolling(generation: UInt32) -> Bool {
        guard generation > 0, generation == projectionSessionGeneration,
              projectionSessionIsActive, link.authorized, link.navigationIdle,
              link.supportsPhoneHotspotCompatibility,
              NiuPhoneHotspotCompatibility.applies(model: NiuModelStore.load(), mode: .phoneHotspot)
        else { return false }
        activeRequest = nil
        submittedBranch = .phoneHotspotCompatibility
        dashboardTCPReady = false
        dashboardServerIPv4 = nil
        dashboardHotspotState = .unknown
        return true
    }

    func refreshNetworkStatus(generation: UInt32) {
        refreshNetworkStatus(generation: generation) { _ in }
    }

    func readDashboardForRestart(generation: UInt32,
                                 completion: @escaping (NiuDashboardAP.RestartAction) -> Void) {
        guard generation == projectionSessionGeneration, supportsSetup(.instrumentWiFi),
              handler != nil, let ap = link as? NiuDashboardHotspotBusiness,
              ap.beginDashboardStatusCheck(generation: generation) else { completion(.blocked); return }
        submittedBranch = .dashboard
        let previous = networkStatusRevision
        refreshNetworkStatus(generation: generation) { [weak self] fresh in
            guard !ap.dashboardReadBlocked else { completion(.blocked); return }
            guard let self, fresh, previous != self.networkStatusRevision,
                  self.supportsSetup(.instrumentWiFi) else { completion(.stop); return }
            completion(NiuDashboardAP.restartAction(status: self.dashboardTCPState,
                                                   ready: self.dashboardTCPReady,
                                                   server: self.dashboardServerIPv4))
        }
    }

    private var dashboardTCPState: UInt8?
    var dashboardServiceClosed: Bool {
        submittedBranch == .dashboard && dashboardTCPState == 0 && dashboardServerIPv4 == nil
    }
    private(set) var dashboardTCPReady = false
    private(set) var dashboardServerIPv4: String?
    private(set) var dashboardHotspotState: NiuHotspotState = .unknown
    var isNavigationBusy: Bool { !link.navigationIdle }

    func refreshNetworkStatus(generation: UInt32, completion: @escaping (Bool) -> Void) {
        guard generation == projectionSessionGeneration, projectionSessionIsActive,
              link.navigationIdle, handler != nil, let token = reserve(timeout: 1.5) else {
            // An invalidated request must not leave an old address/readiness usable.
            dashboardTCPReady = false
            dashboardServerIPv4 = nil
            dashboardHotspotState = .unknown
            completion(false); return
        }
        dashboardTCPReady = false
        dashboardServerIPv4 = nil
        dashboardHotspotState = .unknown
        dashboardTCPState = nil
        let reply: (Data?) -> Void = { [weak self] data in
            guard let self else { completion(false); return }
            let tokenIsCurrent = self.finish(token)
            guard tokenIsCurrent, self.projectionSessionIsActive, let data else {
                if tokenIsCurrent {
                    self.dashboardTCPReady = false
                    self.dashboardServerIPv4 = nil
                    self.dashboardHotspotState = .unknown
                }
                completion(false); return
            }
            let decoded = NiuProjectionStatusDecoder.decodePartial(data)
            switch decoded {
            case .success(let partial):
                self.dashboardHotspotState = partial.hotspotState ?? .unknown
                self.dashboardServerIPv4 = partial.serverIPv4
                if self.submittedBranch == .dashboard {
                    // Dashboard AP readiness is independent from vehicle external
                    // WLAN provisioning: a structurally valid TCP=2 field is
                    // enough without IP/hotspot success unless hotspot failed.
                    self.dashboardTCPState = partial.tcpStatusRaw
                    self.dashboardTCPReady = partial.reportsAPTCPReady
                } else {
                    // Phone hotspot / joined network still require the complete
                    // hotspot + TCP + valid address snapshot.
                    self.dashboardTCPReady = partial.serverIPv4 != nil &&
                        partial.tcpStatusRaw == 2 &&
                        partial.hotspotState == .connected
                }
            case .failure:
                // Malformed fields invalidate any previous address/readiness.
                self.dashboardHotspotState = .unknown
                self.dashboardTCPReady = false
                self.dashboardServerIPv4 = nil
            }
            self.handler?(data)
            self.networkStatusRevision &+= 1
            completion(true)
        }
        switch networkWaitRoute {
        case .hotspot: link.readHotspotStatus(generation: generation, completion: reply)
        case .tcp: link.readTCPStatus(type: 1, generation: generation, completion: reply)
        case .phoneHotspotCompatibility:
            link.readPhoneHotspotCompatibilityStatus(generation: generation, completion: reply)
        }
    }

    /// Read-only P2P direct preflight. Uses the same verified status query path
    /// (no AP switch, no credentials/password, no fabricated command) and shares
    /// `activeRequest` with status polling so two reads never write concurrently.
    func probeDirectStartupOccupancy(generation: UInt32,
                                     completion: @escaping (NiuBLEDirectPreflightResult) -> Void) {
        guard generation > 0, generation == projectionSessionGeneration,
              projectionSessionIsActive, link.authorized else {
            completion(.cancelled(CWL("仪表蓝牙会话或车辆代次已变化，本次预检未继续；请重新点击启动。")))
            return
        }
        guard link.navigationIdle else {
            completion(.occupied(CWL("仪表导航或投屏通道正忙（BLE 状态），已阻止启动；请先结束其它投屏或导航后手动重试。")))
            return
        }
        guard let token = reserve(timeout: 2.0) else {
            completion(.cancelled(CWL("已有蓝牙只读状态查询进行中，本次未并发写入也未启动；请稍后重试。")))
            return
        }
        link.readDirectPreflightStatus(generation: generation) { [weak self] observation in
            guard let self else {
                completion(.cancelled(CWL("蓝牙状态来源已释放，本次预检已中止；请重新启动。")))
                return
            }
            let tokenIsCurrent = self.finish(token)
            guard tokenIsCurrent, self.projectionSessionIsActive, self.link.authorized else {
                completion(.cancelled(CWL("仪表蓝牙只读状态在预检期间失效（车辆、会话或连接变化），本次未启动；请重新启动。")))
                return
            }
            completion(NiuBLEDirectOccupancyClassifier.classify(
                navigationIdle: self.link.navigationIdle,
                observation: observation))
        }
    }
}

/// Compact read-only coordinator for one injected projection provider. It binds
/// provider identity plus a positive generation, rejects stale callbacks, maps the
/// verified field through the existing target validation and exposes an explicit
/// state. It never sends, pairs, authenticates or reads raw Bluetooth traffic.
final class NiuProjectionSessionCoordinator: NiuWiFiProjectionInfoSource {
    enum State: Equatable, Sendable {
        case missingProvider
        case busy
        case waitingForNetwork
        case networkFailed
        case waitingForTCP
        case usable(server: String)
        case disconnected

        var title: String {
            switch self {
            case .missingProvider: return CWL("未接入已授权投影来源")
            case .busy: return CWL("车辆导航忙，暂不可用")
            case .waitingForNetwork: return CWL("等待车辆热点")
            case .networkFailed: return CWL("仪表入网失败，请检查热点名称与密码。")
            case .waitingForTCP: return CWL("热点已连接，等待 TCP 就绪")
            case .usable(let server): return CWL("可用：{1}", [String(describing: (server))])
            case .disconnected: return CWL("会话已断开")
            }
        }
    }

    private(set) var state: State = .missingProvider
    private(set) var lastDecodeError: NiuProjectionStatusDecodeError?
    private(set) var generation: UInt32 = 0

    private weak var provider: NiuProjectionEventSource?
    private var providerIdentity: ObjectIdentifier?
    private var activationToken: UInt64 = 0
    private var mode: NiuWifiLinkMode = .phoneHotspot
    private var localAddresses: [String] = []
    private var snapshot: NiuProjectionStatusSnapshot?
    private(set) var phoneStatusSummary: String?

    var projectionConnectionGeneration: UInt32 {
        refreshLiveness()
        return isLiveProvider ? generation : 0
    }

    /// Stable opaque lifecycle token for the currently bound projection source.
    var projectionActivationToken: UInt64 {
        refreshLiveness()
        return isLiveProvider ? activationToken : 0
    }

    var projectionInfoReady: Bool {
        refreshLiveness()
        guard isLiveProvider, snapshot != nil else { return false }
        if case .usable = state { return true }
        return false
    }

    func currentWiFiProjectionInfo() -> NiuWiFiProjectionInfo? {
        refreshLiveness()
        guard isLiveProvider, let snapshot, case .usable(let server) = state,
              let provider else { return nil }
        return projectionInfo(snapshot, server: server, provider: provider)
    }

    func activate(provider: NiuProjectionEventSource,
                  mode: NiuWifiLinkMode,
                  localAddresses: [String]) {
        deactivate()
        self.mode = mode
        self.localAddresses = localAddresses
        guard provider.projectionSessionGeneration > 0,
              provider.projectionSessionIsActive else {
            state = .disconnected
            return
        }
        self.provider = provider
        self.providerIdentity = ObjectIdentifier(provider as AnyObject)
        self.generation = provider.projectionSessionGeneration
        activationToken &+= 1
        let token = activationToken
        // Waiting state is set before subscribing so an immediate update from the
        // provider cannot be overwritten by the initial state.
        state = .waitingForNetwork
        provider.setProjectionStatusHandler { [weak self] data in
            self?.receive(data, token: token)
        }
    }

    func deactivate() {
        activationToken &+= 1
        provider?.setProjectionStatusHandler(nil)
        provider = nil
        providerIdentity = nil
        generation = 0
        snapshot = nil
        lastDecodeError = nil
        state = .missingProvider
    }

    var networkSetup: NiuAuthorizedNetworkSetup? {
        guard isLiveProvider else { return nil }
        return provider as? NiuAuthorizedNetworkSetup
    }

    func invalidateNetworkSnapshot() {
        snapshot = nil
        state = .waitingForNetwork
    }

    /// Re-evaluate the cached field after a mode or local-network change.
    func updateContext(mode: NiuWifiLinkMode, localAddresses: [String]) {
        self.mode = mode
        self.localAddresses = localAddresses
        refreshLiveness()
        guard let provider = self.provider, isLiveProvider, let snapshot else { return }
        evaluate(snapshot, provider: provider)
    }

    func receive(_ data: Data, token: UInt64) {
        guard token == activationToken else { return }
        guard let provider, let identity = providerIdentity,
              ObjectIdentifier(provider as AnyObject) == identity,
              provider.projectionSessionIsActive,
              generation > 0, provider.projectionSessionGeneration == generation else {
            markDisconnected()
            return
        }
        guard provider.isNavigationIdle() else {
            snapshot = nil
            state = .busy
            return
        }
        var progress: NiuHotspotState = .unknown
        let field = NiuProjectionStatusDecoder.field(from: data) ?? data
        let adapter = provider as? NiuHotspotAdapter
        let allowProbe = mode == .phoneHotspot && adapter?.isPhoneHotspotCompatibilityAttempt == true &&
            adapter?.allowMissingPhoneTCP == true
        var tcp: UInt8?
        let result = NiuProjectionStatusDecoder.decode(field, onTCPStatus: { tcp = $0 },
            allowMissingPhoneTCP: allowProbe, onProgress: { progress = $0 })
        if mode == .phoneHotspot {
            let ip: String
            switch result {
            case .success: ip = CWL("已返回")
            case .failure: ip = CWL("无可用地址")
            }
            phoneStatusSummary = CWL("热点={1}，TCP={2}，IPv4={3}", [String(describing: (progress.rawValue)), String(describing: (tcp.map { String($0) } ?? CWL("未上报"))), String(describing: (ip))])
        }
        switch result {
        case .success(let decoded):
            lastDecodeError = nil
            snapshot = decoded
            evaluate(decoded, provider: provider)
        case .failure(let error):
            lastDecodeError = error
            snapshot = nil
            switch progress {
            case .failed: state = .networkFailed
            case .connected: state = .waitingForTCP
            default: state = .waitingForNetwork
            }
        }
    }

    private var isLiveProvider: Bool {
        guard let provider, let identity = providerIdentity,
              ObjectIdentifier(provider as AnyObject) == identity,
              provider.projectionSessionIsActive,
              generation > 0, provider.projectionSessionGeneration == generation,
              provider.isNavigationIdle() else { return false }
        return true
    }

    /// Read-time verification: an inactive session or a busy navigation slot
    /// must drop the previous usable address even without another event.
    private func refreshLiveness() {
        guard let provider else { return }
        if !isLiveProvider {
            if provider.projectionSessionIsActive,
               provider.projectionSessionGeneration == generation,
               !provider.isNavigationIdle() {
                snapshot = nil
                state = .busy
            } else {
                markDisconnected()
            }
        }
    }

    /// Opt-in production registration into the existing authorized projection
    /// source API. The caller must own the already-authorized provider; this
    /// installs no default provider and grants no authorization by itself.
    @discardableResult
    static func install(provider: NiuProjectionEventSource,
                        mode: NiuWifiLinkMode,
                        localAddresses: [String]) -> NiuProjectionSessionCoordinator {
        let coordinator = NiuProjectionSessionCoordinator()
        coordinator.activate(provider: provider, mode: mode, localAddresses: localAddresses)
        let registry = NiuAuthorizedVehicleAdapterRegistry.shared
        registry.installedProjectionCoordinator?.deactivate()
        registry.installedProjectionCoordinator = coordinator
        registry.projectionInfoSource = coordinator
        return coordinator
    }

    func uninstall() {
        let registry = NiuAuthorizedVehicleAdapterRegistry.shared
        if registry.installedProjectionCoordinator === self {
            registry.installedProjectionCoordinator = nil
        }
        if registry.projectionInfoSource === self {
            registry.projectionInfoSource = nil
        }
        deactivate()
    }

    private func projectionInfo(_ snapshot: NiuProjectionStatusSnapshot, server: String,
                                provider: NiuProjectionEventSource) -> NiuWiFiProjectionInfo {
        let ready = snapshot.hotspotState == .connected &&
            (snapshot.tcpStatusRaw.map { provider.isTcpReady(rawStatus: $0) } ?? false)
        let adapter = provider as? NiuHotspotAdapter
        let probe = !ready && mode == .phoneHotspot && snapshot.hotspotState != .failed &&
            adapter?.isPhoneHotspotCompatibilityAttempt == true && adapter?.allowMissingPhoneTCP == true
        return NiuWiFiProjectionInfo(serverIPv4: server, hotspotState: snapshot.hotspotState,
                                     tcpReady: ready, phoneTCPCandidate: probe)
    }

    private func evaluate(_ snapshot: NiuProjectionStatusSnapshot,
                          provider: NiuProjectionEventSource) {
        if snapshot.hotspotState == .failed {
            self.snapshot = nil
            state = .networkFailed
            return
        }
        let info = projectionInfo(snapshot, server: snapshot.serverIPv4, provider: provider)
        switch NiuWiFiProjectionGate.validate(info: info,
                                             providerReady: true,
                                             generation: generation,
                                             expectedGeneration: generation,
                                             mode: mode,
                                             localAddresses: localAddresses) {
        case .usable(let server):
            state = .usable(server: server)
        case .rejected(let rejection):
            switch rejection {
            case .tcpNotReady:
                state = .waitingForTCP
            case .staleGeneration:
                markDisconnected()
            default:
                state = .waitingForNetwork
            }
        }
    }

    private func markDisconnected() {
        snapshot = nil
        state = .disconnected
    }
}

enum NiuPresetStore {
    static let key = "niuVideo.preset"
    private static let pendingKey = "niuVideo.needsFirstModel"
    static func beginFirstSelection(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: pendingKey)
    }
    static func needsFirstSelection(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: pendingKey)
    }
    static func didSelectModel(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: pendingKey)
    }
    /// 旧版 `legacy.nx` 原始值；只用于迁移识别，不再作为可选模式。
    static let legacyValue = "legacy.nx"
    /// 旧版 2025 实验档原始值；只用于迁移为自定义 800×480 + 时间戳格式。
    static let timestampExperimentalValue = "experimental.nx2025pro5"

    struct LoadResult: Equatable, Sendable {
        let preset: NiuPreset
        let migratedFromLegacyNX: Bool
        let migratedFromTimestampExperimental: Bool
    }

    /// 旧模式迁移为自定义：保留已存尺寸、帧率、码率，其余初始值由调用方补。
    static func loadResult(defaults: UserDefaults = .standard, resolution: NiuResolution) -> LoadResult {
        if let raw = defaults.string(forKey: key) {
            if raw == legacyValue {
                defaults.set(NiuPreset.custom.rawValue, forKey: key)
                return LoadResult(preset: .custom, migratedFromLegacyNX: true,
                                  migratedFromTimestampExperimental: false)
            }
            if raw == timestampExperimentalValue {
                defaults.set(NiuPreset.custom.rawValue, forKey: key)
                return LoadResult(preset: .custom, migratedFromLegacyNX: false,
                                  migratedFromTimestampExperimental: true)
            }
            if let preset = NiuPreset(rawValue: raw) {
                // A saved explicit model identity always wins over a generic
                // size-only preset that may have been written by an older selection.
                // Keep the saved size untouched; the model loader restores its resolution.
                if let model = NiuModelStore.load(defaults: defaults), preset != model.preset {
                    let resolved = model.preset
                    defaults.set(resolved.rawValue, forKey: key)
                    return LoadResult(preset: resolved, migratedFromLegacyNX: false,
                                      migratedFromTimestampExperimental: false)
                }
                return LoadResult(preset: preset, migratedFromLegacyNX: false,
                                  migratedFromTimestampExperimental: false)
            }
        }
        // 无模式键：早期 800×480 / 720×432 / 640×384 视为旧 NX 存档，其余按自定义迁移。
        let migrated = resolution.isLegacyNXPreset
        defaults.set(NiuPreset.custom.rawValue, forKey: key)
        return LoadResult(preset: .custom, migratedFromLegacyNX: migrated,
                          migratedFromTimestampExperimental: false)
    }

    static func load(defaults: UserDefaults = .standard, resolution: NiuResolution) -> NiuPreset {
        loadResult(defaults: defaults, resolution: resolution).preset
    }

    static func save(_ preset: NiuPreset, defaults: UserDefaults = .standard) {
        defaults.set(preset.rawValue, forKey: key)
    }
}

/// 与分辨率分开保存的车型身份。800×480 既是官方尺寸，也可能是 NX 风速 Pro 车型；
/// 只有显式选择车型时才写入这个键，单纯改尺寸不会激活车型特性。
enum NiuModelIdentity: String, CaseIterable, Equatable, Sendable {
    case nxWindPro2026 = "nx.wind-pro-2026.5"

    case nxHyper2026 = "nx.hyper-2026.5"

    case nxPro2025 = "nx.pro-2025.5"

    case fxPro2025 = "fx.pro-2025"

    case nxtMaster2025 = "nxt.master-2025.5"
    case fxtUltra2025 = "fxt.ultra-2025.5"

    case u3Pro2026 = "u3.pro-2026.4.3"

    /// Bluetooth preset UI only. Never override credentials or GATT service discovery.
    func dashboardBLEPreference(observed: Int?) -> Int? {
        switch self {
        case .nxPro2025, .fxPro2025, .nxtMaster2025:
            if let observed, [20, 21].contains(observed) { return observed }
            return 21
        default:
            return nil
        }
    }

    var preset: NiuPreset {
        switch self {
        case .nxWindPro2026: return .niuOS800x480
        case .nxHyper2026: return .nxHyper2026
        case .nxPro2025: return .nxPro2025
        case .fxPro2025: return .fxPro2025
        case .nxtMaster2025: return .nxtMaster2025
        case .fxtUltra2025: return .fxtUltra2025
        case .u3Pro2026: return .u3All2026
        }
    }
    var displayName: String { preset.modelName ?? preset.title }

    /// 该车型保留原有直连 P2P 策略（仅 NX 风速 Pro 2026）；P2P 兼容关闭时沿用。
    var requiresDirectP2P: Bool { self == .nxWindPro2026 }

    /// 选择 P2P 时支持默认兼容连接的车型：NX 风速 Pro 2026、NX Hyper。
    var supportsP2PCompatibility: Bool {
        NiuP2PCompatibility.supportedModels.contains(self)
    }

    /// 视频参数与连接方式分开，U3 Pro 走仪表热点也保留相同的画面默认值。
    var usesCompatibilityVideoDefaults: Bool {
        self == .nxWindPro2026 || self == .nxHyper2026 || self == .u3Pro2026
    }

    /// 车型默认发送参数；旧 NX Pro / FX Pro 与 NXT Ultra 保持各自原设置。
    var modelTransportDefaults: NiuModelTransportDefaults? {
        switch self {
        case .nxWindPro2026:
            return NiuPreset.legacyTransportDefaults
        case .nxHyper2026, .u3Pro2026:
            return NiuPreset.compatibilityModelTransportDefaults
        case .nxPro2025, .fxPro2025:
            return NiuPreset.shared2025ModelTransportDefaults
        case .nxtMaster2025, .fxtUltra2025:
            return NiuPreset.nxtUltraTrialTransportDefaults
        }
    }

    /// These four former phone-hotspot presets now use dashboard AP compatibility as their
    /// default and recommendation. Active phone-hotspot attempts for every NIU preset (including
    /// presets without a bound model identity) use `NiuPhoneHotspotCompatibility.applies`.
    var usesPhoneHotspotCompatibility: Bool {
        // v15: NX Pro 2025 回到上游已验证的兼容 Wi-Fi 默认（与 FX/NXT/FXT 2025 相同）。
        self == .nxPro2025 || self == .fxPro2025 || self == .nxtMaster2025 || self == .fxtUltra2025
    }
}

/// iOS Wi-Fi Direct（P2P）兼容连接策略。与 Android P2P 无关；iOS 不创建 P2P 组。
/// 两款 NX 车型默认启用；其它车型和旧存档默认关闭，由用户显式切换并按车型持久化。
enum NiuP2PCompatibility {
    static let supportedModels: [NiuModelIdentity] = [.nxWindPro2026, .nxHyper2026]
    static let effectiveFormat: NiuFragmentFormat = .countdown
    static let effectiveChecksum: NiuFragmentChecksum = .zero
    static let handshakeDelay: TimeInterval = 0.35
    static let guidance = CWL("P2P 兼容连接：iOS 不创建 P2P 组。可手动加入仪表热点，或编辑 SSID 绑定独立预设；不强制密码或蓝牙，不读取系统密码。仪表 IP 手填优先，留空优先当前 Wi-Fi 网关，无可用网关才用 192.168.1.1；校验当前 Wi-Fi 的 IPv4 与子网，TCP 11119。")

    /// P2P 分组的兼容链可用于任意小牛车型（其它车型默认关闭，需显式开启）。
    static func applies(model: NiuModelIdentity?, linkMode: NiuWifiLinkMode) -> Bool {
        linkMode == .wifiDirectP2P
    }

    /// 新选/重选这两款 NX 预设时默认开启；旧存档在缺少显式键时仍保持旧 P2P 行为。
    static func defaultEnabled(model: NiuModelIdentity?, preset: NiuPreset) -> Bool {
        if let model { return model.supportsP2PCompatibility }
        return preset == .nxHyper2026
    }
}

/// P2P 兼容开关按车型（无车型身份时按预设）独立持久化。
/// 旧存档缺键时默认关闭；显式点选这两款 NX 预设时写入显式默认，之后尊重用户切换。
enum NiuP2PCompatibilityStore {
    static let keyPrefix = "niuVideo.p2pCompatibility."

    static func scopeKey(model: NiuModelIdentity?, preset: NiuPreset) -> String {
        model?.rawValue ?? "preset.\(preset.rawValue)"
    }

    static func key(model: NiuModelIdentity?, preset: NiuPreset) -> String {
        keyPrefix + scopeKey(model: model, preset: preset)
    }

    static func hasStoredValue(model: NiuModelIdentity?, preset: NiuPreset,
                               defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key(model: model, preset: preset)) != nil
    }

    static func load(model: NiuModelIdentity?, preset: NiuPreset,
                     defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: key(model: model, preset: preset)) != nil else {
            // 缺失键保持旧 P2P：旧存档与未显式选择新预设的车型不自动切换兼容链。
            return false
        }
        return defaults.bool(forKey: key(model: model, preset: preset))
    }

    static func save(_ enabled: Bool, model: NiuModelIdentity?, preset: NiuPreset,
                     defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: key(model: model, preset: preset))
    }

    static func hasAnyStoredValue(defaults: UserDefaults = .standard) -> Bool {
        defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix(keyPrefix) }
    }
}

/// 按车型保存的高级投屏选项。静止刷新、编码策略和主动延迟适用于所有小牛 Wi-Fi 模式。
enum NiuStaticRefreshInterval: Int, CaseIterable, Sendable {
    case off = 0
    case seconds5 = 5
    case seconds8 = 8
    case seconds10 = 10
    case seconds15 = 15
    case seconds20 = 20
    case seconds25 = 25
    case seconds30 = 30

    var seconds: TimeInterval? { self == .off ? nil : TimeInterval(rawValue) }
    var title: String { self == .off ? CWL("关闭（默认）") : CWL("{1} 秒", [String(describing: (rawValue))]) }
}

enum NiuStaticRefreshEffect: Int, CaseIterable, Sendable {
    case breathe = 0
    case water = 1
    case dim = 2
    case black = 3

    var title: String {
        switch self {
        case .breathe: return CWL("呼吸光影")
        case .water: return CWL("水波光影")
        case .dim: return CWL("暗场")
        case .black: return CWL("黑场")
        }
    }

    /// 暗场/黑场只发单帧，随后及时发送正常画面恢复关键帧，避免卡在暗屏。
    var isTransientDark: Bool { self == .dim || self == .black }
}

/// 1.5.44 编码策略：按分辨率和实际帧率匹配 SPS level 2.2/3.0；
/// 动效期间使用 60 秒长 GOP 抑制大 IDR，恢复运动时立即请求关键帧。
enum NiuEncodingStrategyPolicy {
    static let longAnimationGOPSeconds: Int = 60
    static let level22MaximumMacroblocksPerSecond = 40_500

    static func levelIDC(width: Int, height: Int, frameRate: Int) -> UInt8 {
        let macroblocks = ((max(1, width) + 15) / 16) * ((max(1, height) + 15) / 16)
        let maxFPS22 = level22MaximumMacroblocksPerSecond / max(1, macroblocks)
        return max(1, frameRate) <= maxFPS22 ? 22 : 30
    }

    static func level(width: Int, height: Int, frameRate: Int) -> NiuSPSLevel {
        levelIDC(width: width, height: height, frameRate: frameRate) == 22 ? .level22 : .level30
    }
}

/// 小范围动画可触发拖动结束刷新，但只有大范围运动才中断静止动效。
struct NiuMotionSample {
    let changedRatio: Double
    var needsSettledRefresh: Bool { changedRatio > 0.08 }
    var resetsStillTimer: Bool { changedRatio > 0.18 }
}

struct NiuLargeFrameWarning {
    private var lastWarning = -Double.infinity

    mutating func shouldLog(bytes: Int, at now: TimeInterval) -> Bool {
        guard bytes > 32 * 1024, now - lastWarning >= 10 else { return false }
        lastWarning = now
        return true
    }
}

/// 静止动态刷新状态机（计时全部由调用方注入单调秒，不读系统时间）。
enum NiuStaticRefreshAction: Equatable, Sendable {
    case none
    case effect
    case restore
}

/// 静止动效与周期刷新的冲突策略（纯规则，供发送循环和回归测试共用）：
/// 只要配置了静止动效（含等待静止期间）或主动延迟开启，就不做周期软刷新；
/// 主动延迟同时暂停静止动效；手动刷新、断连/切换清理仍由调用方原有路径处理。
enum NiuStaticRefreshPolicy {
    static func suppressesPeriodicSoftRefresh(staticEnabled: Bool,
                                             interval: NiuStaticRefreshInterval) -> Bool {
        staticEnabled && interval != .off
    }

    static func allowsPeriodicSoftRefresh(staticEnabled: Bool,
                                          interval: NiuStaticRefreshInterval,
                                          activeDelayEnabled: Bool,
                                          due: Bool) -> Bool {
        guard due, !activeDelayEnabled else { return false }
        return !suppressesPeriodicSoftRefresh(staticEnabled: staticEnabled, interval: interval)
    }

    static func pausesStaticEffects(activeDelayEnabled: Bool, paused: Bool) -> Bool {
        activeDelayEnabled || paused
    }
}

/// 静止动效的时间相位：呼吸/水波按 10 Hz 连续刷新，亮度 5 秒周期 ±3%，
/// 水波/白圈按 8 秒环形轨迹，白圈半径短边 0.55、透明度 0.06→0，暗场遮罩 0.12。
enum NiuStaticAnimationTiming {
    static let refreshHz: Double = 10
    static let brightnessPeriod: Double = 5
    static let brightnessAmplitude: Double = 0.03
    static let orbitPeriod: Double = 8
    static let glowMaximumAlpha: Double = 0.06
    static let glowRadiusFactor: Double = 0.55
    static let dimOverlayAlpha: Double = 0.12

    static func phaseIndex(at now: TimeInterval) -> Int {
        Int((max(0, now) * refreshHz).rounded(.down))
    }

    static func phaseTime(at now: TimeInterval) -> Double {
        Double(phaseIndex(at: now)) / refreshHz
    }

    static func brightnessScale(at phaseTime: Double) -> Double {
        1 + brightnessAmplitude * sin(phaseTime * 2 * Double.pi / brightnessPeriod)
    }

    /// 8 秒一圈的圆形轨迹单位向量；调用方按画面宽高的固定比例取偏移。
    static func orbitVector(at phaseTime: Double) -> (x: Double, y: Double) {
        let angle = phaseTime.truncatingRemainder(dividingBy: orbitPeriod)
            / orbitPeriod * 2 * Double.pi
        return (cos(angle), sin(angle))
    }
}

struct NiuStaticRefreshState: Equatable, Sendable {
    private(set) var stillSince: TimeInterval? = nil
    private(set) var lastEffectAt: TimeInterval = -.infinity
    private(set) var restoreScheduled = false
    private(set) var active = false
    private(set) var lastAnimationPhase: Int? = nil

    mutating func reset() {
        stillSince = nil
        lastEffectAt = -.infinity
        restoreScheduled = false
        active = false
        lastAnimationPhase = nil
    }

    /// 记录是否出现大范围变化；若此时正处于动效或等待恢复状态，返回 true，
    /// 调用方必须立刻恢复原图并强制关键帧，同时可向源请求关键帧。
    mutating func notePicture(changed: Bool, at now: TimeInterval) -> Bool {
        if changed {
            let wasActive = active || restoreScheduled || lastAnimationPhase != nil
            stillSince = now
            restoreScheduled = false
            active = false
            lastAnimationPhase = nil
            return wasActive
        }
        if stillSince == nil { stillSince = now }
        return false
    }

    /// 静止刷新间隔到期返回 `.effect`：呼吸/水波每个 10 Hz 相位返回一次，不重复绘制同一相位；
    /// 暗场/黑场只返回一次 `.effect`，随后返回 `.restore` 恢复原图。
    /// 主动延迟开启时 `paused` 为 true，暂停新动效与自动刷新；恢复帧不被暂停截断。
    mutating func nextAction(interval: NiuStaticRefreshInterval,
                             transient: Bool,
                             paused: Bool,
                             at now: TimeInterval) -> NiuStaticRefreshAction {
        guard interval != .off else {
            if !active && !restoreScheduled { stillSince = nil }
            lastAnimationPhase = nil
            return .none
        }
        // 暗场/黑场恢复不因主动延迟暂停，避免停在暗屏。
        if restoreScheduled {
            restoreScheduled = false
            active = false
            lastAnimationPhase = nil
            return .restore
        }
        if paused {
            active = false
            lastAnimationPhase = nil
            return .none
        }
        guard let seconds = interval.seconds, let since = stillSince,
              now - since >= seconds else {
            active = false
            lastAnimationPhase = nil
            return .none
        }
        if transient {
            guard now - lastEffectAt >= seconds else { return .none }
            lastEffectAt = now
            active = true
            restoreScheduled = true
            lastAnimationPhase = nil
            return .effect
        }
        active = true
        let phase = NiuStaticAnimationTiming.phaseIndex(at: now)
        guard lastAnimationPhase != phase else { return .none }
        lastAnimationPhase = phase
        lastEffectAt = now
        return .effect
    }

    mutating func effectFailed() {
        active = false
        restoreScheduled = false
        lastAnimationPhase = nil
    }
}

/// 主动延迟队列的纯状态：严格保序、有界；队列满时返回 false 由发送循环等待，
/// 不丢压缩帧、不打断参考帧链。元素离开队列后由调用方负责清空。
struct NiuActiveDelayQueue<Element> {
    struct Entry {
        let dueAt: TimeInterval
        let element: Element
        let bytes: Int
    }

    let maximumFrames: Int
    private(set) var entries: [Entry] = []

    init(maximumFrames: Int) {
        self.maximumFrames = max(2, maximumFrames)
    }

    /// 2 秒超时余量内可缓冲的最大帧数上界；至少 2 帧，最多 180 帧。
    static func capacity(frameRate: Int, maximumDelay: TimeInterval = 2.0) -> Int {
        let boundedFPS = max(1, min(60, frameRate))
        return max(2, min(180, Int(ceil(maximumDelay * Double(boundedFPS))) + 2))
    }

    var isEmpty: Bool { entries.isEmpty }
    var isFull: Bool { entries.count >= maximumFrames }
    var nextDueAt: TimeInterval? { entries.first?.dueAt }
    var bufferedBytes: Int { entries.reduce(0) { $0 + $1.bytes } }

    mutating func enqueue(_ element: Element, bytes: Int, now: TimeInterval,
                          delay: TimeInterval) -> Bool {
        guard entries.count < maximumFrames else { return false }
        entries.append(Entry(dueAt: now + max(0, delay), element: element, bytes: max(0, bytes)))
        return true
    }

    /// 严格按 FIFO 取已到期队首；后续帧即使已到期也不能越过队首。
    mutating func dequeueReady(at now: TimeInterval) -> Element? {
        guard let first = entries.first, first.dueAt <= now else { return nil }
        entries.removeFirst()
        return first.element
    }

    mutating func clear() {
        entries.removeAll(keepingCapacity: false)
    }
}

/// Wi-Fi 预设页底部的全局“自动匹配当前 Wi-Fi”开关与纯匹配/状态规则。
/// 独立于车型和连接方式；只更新全局预设选择与显示，不连接网络、
/// 不创建网络、不改连接方式，也不改写任何按车/按方式绑定或系统密码。
enum NiuGlobalWiFiAutoMatch {
    static let defaultsKey = "wifi.autoMatchCurrentWiFi"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultsKey)
    }

    static func keepsManualSelection(_ manual: String?, selected: String?) -> Bool {
        guard let manual, !manual.isEmpty, let selected else { return false }
        return manual.utf8.elementsEqual(selected.utf8)
    }

    /// 当前真实 SSID 与应用内已有预设精确同名（逐字节，区分大小写）才返回匹配。
    static func matchedPresetSSID(currentSSID: String?, presetSSIDs: [String]) -> String? {
        guard let current = currentSSID, !current.isEmpty else { return nil }
        return presetSSIDs.first { $0.utf8.elementsEqual(current.utf8) }
    }

    static func canAutoSelect(enabled: Bool, canDetectWiFiName: Bool,
                              authorized: Bool, fullAccuracy: Bool,
                              running: Bool, waitingForNetwork: Bool,
                              fetchingNetwork: Bool, editing: Bool) -> Bool {
        enabled && canDetectWiFiName && authorized && fullAccuracy &&
            !running && !waitingForNetwork && !fetchingNetwork && !editing
    }
}

/// 后台定位保活仅由全局设置控制。
/// 全车型默认开启，显式关闭优先。仅会话运行且已授权“始终”时启动。
enum NiuGlobalBackgroundLocationPolicy {
    static let defaultsKey = "backgroundLocationKeepAlive"
    static let permissionPromptKey = "backgroundLocationKeepAlive.alwaysRequested.v2"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultsKey)
    }

    static func shouldKeepAlive(globalEnabled: Bool,
                                running: Bool, hasAlwaysAuthorization: Bool) -> Bool {
        running && hasAlwaysAuthorization && globalEnabled
    }
}

/// 跨端共享的小牛自定义投屏配置（严格固定 JSON 根字段与类型）。
/// 只包含画面/协议参数；不包含 SSID、密码、IP、蓝牙/账户/车辆凭据、定位或全局选项。
struct NiuCustomPresetFile: Codable, Equatable, Sendable {
    var format: String
    var version: Int
    var name: String
    var model: String
    var mode: String
    var width: Int
    var height: Int
    var fps: Int
    var sourceFps: Int
    var quality: Int
    var mbps: Int
    var gop: Int
    var fragmented: Bool
    var fragmentDelayMs: Int
    var autoRefreshMs: Int
    var afterMotion: Bool
    var sps: Int
    var packet: Int
    var crc16: Bool
    var strict: Bool
    var heartbeat: Bool
    var heartbeatInterval: Int
    var heartbeatTimeout: Int
    var idleHeartbeat: Bool
    var mergeKeyframe: Bool
    var compatibility: Bool
    var adaptive: Bool
    var watchdog: Bool
    var staticSeconds: Int
    var style: String
    var glow: Bool
    var encoding: Bool
    var delayEnabled: Bool
    var delayTenths: Int
}

/// 本机自定义配置记录：共享白名单字段 + 仅本机保存的安全参数（底层内置预设原值、
/// 画面比例补偿、回包日志和 NX 直连启动策略）；不包含任何凭据/网络/私有权限。
struct NiuCustomPresetRecord: Codable, Equatable, Sendable {
    var id: String
    var payload: NiuCustomPresetFile
    var basePresetRaw: String
    var aspectEnabled: Bool
    var aspectHorizontalPercent: Int
    var aspectVerticalPercent: Int
    var responseLogging: Bool
    var nxDirectStartupPolicyRaw: String
    var dashboardInterop: NiuDashboardInterop? = nil
    var frameOptions: NiuFrameOptions? = nil
    // Local only. Legacy and imported profiles leave the model's existing setting intact.
    var dashboardAP: Bool? = nil

    var name: String {
        get { payload.name }
        set { payload.name = newValue }
    }
}

enum NiuCustomPresetFileError: Error, Equatable, Sendable {
    case tooLarge
    case invalidJSON
    case invalidRoot
    case missingOrUnknownField
    case unsupportedFormat
    case unsupportedVersion
    case invalidName
    case invalidValue(String)

    var message: String {
        switch self {
        case .tooLarge: return CWL("配置文件超过 64 KiB 上限。")
        case .invalidJSON: return CWL("文件不是有效的 JSON 配置。")
        case .invalidRoot: return CWL("配置根对象格式无效。")
        case .missingOrUnknownField: return CWL("配置缺少必需字段或包含未知字段。")
        case .unsupportedFormat: return CWL("配置 format 标识不是小牛投屏预设。")
        case .unsupportedVersion: return CWL("配置版本不受支持。")
        case .invalidName: return CWL("配置名称需为 1–64 个字符，不能包含控制字符。")
        case .invalidValue(let field): return CWL("配置字段无效：") + field
        }
    }
}

enum NiuCustomPresetFileCodec {
    static let formatName = "carwithin.niu.preset"
    static let version = 1
    static let maximumBytes = 64 * 1024
    static let requiredKeys: Set<String> = [
        "format", "version", "name", "model", "mode", "width", "height", "fps",
        "sourceFps", "quality", "mbps", "gop", "fragmented", "fragmentDelayMs",
        "autoRefreshMs", "afterMotion", "sps", "packet", "crc16", "strict",
        "heartbeat", "heartbeatInterval", "heartbeatTimeout", "idleHeartbeat",
        "mergeKeyframe", "compatibility", "adaptive", "watchdog", "staticSeconds",
        "style", "glow", "encoding", "delayEnabled", "delayTenths"
    ]
    static let allowedModels: Set<String> = [
        "nxtHyper", "nxWindPro2026", "nxHyper", "nxPro2025", "fxPro2025",
        "nxtUltra", "fxtUltra", "u3Pro", "generic"
    ]
    static let allowedModes: Set<String> = ["instrument", "p2p", "hotspot", "joined"]
    static let allowedStyles: Set<String> = ["breathe", "water", "dim", "black"]
    static let allowedFPS: Set<Int> = [0, 6, 10, 13, 15, 20, 30, 40, 50, 60]
    static let allowedSourceFPS: Set<Int> = [0, 30, 60]
    static let allowedGOP: Set<Int> = [1, 2, 3, 5]
    static let allowedAutoRefreshMs: Set<Int> = [
        0, 200, 300, 500, 750, 1_000, 1_500, 2_000, 3_000, 5_000, 8_000,
        10_000, 15_000, 20_000, 30_000, 60_000, 120_000, 300_000
    ]
    static let allowedSPS: Set<Int> = [0, 22, 30, 31, 32, 40, 42]
    static let allowedHeartbeatInterval: Set<Int> = [1, 2, 3, 5]
    static let allowedHeartbeatTimeout: Set<Int> = [0, 10, 15, 30]
    static let allowedStaticSeconds: Set<Int> = [0, 5, 8, 10, 15, 20, 25, 30]

    static let fragmentDelays = [0, 1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30, 40, 50, 75, 100]

    static func validName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.utf16.count <= 64 &&
            !trimmed.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    static func validationError(_ file: NiuCustomPresetFile) -> NiuCustomPresetFileError? {
        guard file.format == formatName else { return .unsupportedFormat }
        guard file.version == version else { return .unsupportedVersion }
        guard validName(file.name) else { return .invalidName }
        guard allowedModels.contains(file.model) else { return .invalidValue("model") }
        guard allowedModes.contains(file.mode) else { return .invalidValue("mode") }
        guard NiuResolution.valid(width: file.width, height: file.height) else { return .invalidValue("width/height") }
        guard allowedFPS.contains(file.fps) else { return .invalidValue("fps") }
        guard allowedSourceFPS.contains(file.sourceFps) else { return .invalidValue("sourceFps") }
        guard (0...4).contains(file.quality) else { return .invalidValue("quality") }
        guard (0...6).contains(file.mbps) else { return .invalidValue("mbps") }
        guard allowedGOP.contains(file.gop) else { return .invalidValue("gop") }
        guard fragmentDelays.contains(file.fragmentDelayMs) else { return .invalidValue("fragmentDelayMs") }
        guard allowedAutoRefreshMs.contains(file.autoRefreshMs) else { return .invalidValue("autoRefreshMs") }
        guard allowedSPS.contains(file.sps) else { return .invalidValue("sps") }
        guard (0...2).contains(file.packet) else { return .invalidValue("packet") }
        guard allowedHeartbeatInterval.contains(file.heartbeatInterval) else { return .invalidValue("heartbeatInterval") }
        guard allowedHeartbeatTimeout.contains(file.heartbeatTimeout) else { return .invalidValue("heartbeatTimeout") }
        guard allowedStaticSeconds.contains(file.staticSeconds) else { return .invalidValue("staticSeconds") }
        guard allowedStyles.contains(file.style) else { return .invalidValue("style") }
        guard (1...20).contains(file.delayTenths) else { return .invalidValue("delayTenths") }
        return nil
    }

    static func isValid(_ file: NiuCustomPresetFile) -> Bool {
        validationError(file) == nil
    }

    static func encode(_ file: NiuCustomPresetFile) throws -> Data {
        if let error = validationError(file) { throw error }
        let parts: [String] = [
            "\"format\":\(quoted(file.format))",
            "\"version\":\(file.version)",
            "\"name\":\(quoted(file.name))",
            "\"model\":\(quoted(file.model))",
            "\"mode\":\(quoted(file.mode))",
            "\"width\":\(file.width)",
            "\"height\":\(file.height)",
            "\"fps\":\(file.fps)",
            "\"sourceFps\":\(file.sourceFps)",
            "\"quality\":\(file.quality)",
            "\"mbps\":\(file.mbps)",
            "\"gop\":\(file.gop)",
            "\"fragmented\":\(file.fragmented)",
            "\"fragmentDelayMs\":\(file.fragmentDelayMs)",
            "\"autoRefreshMs\":\(file.autoRefreshMs)",
            "\"afterMotion\":\(file.afterMotion)",
            "\"sps\":\(file.sps)",
            "\"packet\":\(file.packet)",
            "\"crc16\":\(file.crc16)",
            "\"strict\":\(file.strict)",
            "\"heartbeat\":\(file.heartbeat)",
            "\"heartbeatInterval\":\(file.heartbeatInterval)",
            "\"heartbeatTimeout\":\(file.heartbeatTimeout)",
            "\"idleHeartbeat\":\(file.idleHeartbeat)",
            "\"mergeKeyframe\":\(file.mergeKeyframe)",
            "\"compatibility\":\(file.compatibility)",
            "\"adaptive\":\(file.adaptive)",
            "\"watchdog\":\(file.watchdog)",
            "\"staticSeconds\":\(file.staticSeconds)",
            "\"style\":\(quoted(file.style))",
            "\"glow\":\(file.glow)",
            "\"encoding\":\(file.encoding)",
            "\"delayEnabled\":\(file.delayEnabled)",
            "\"delayTenths\":\(file.delayTenths)"
        ]
        return Data(("{" + parts.joined(separator: ",") + "}").utf8)
    }

    static func decode(_ data: Data) throws -> NiuCustomPresetFile {
        guard data.count <= maximumBytes else { throw NiuCustomPresetFileError.tooLarge }
        let raw: Any
        do { raw = try JSONSerialization.jsonObject(with: data, options: []) }
        catch { throw NiuCustomPresetFileError.invalidJSON }
        guard let object = raw as? [String: Any] else { throw NiuCustomPresetFileError.invalidRoot }
        guard Set(object.keys) == requiredKeys else { throw NiuCustomPresetFileError.missingOrUnknownField }
        guard let format = object["format"] as? String else { throw NiuCustomPresetFileError.invalidValue("format") }
        guard format == formatName else { throw NiuCustomPresetFileError.unsupportedFormat }
        guard let versionValue = int(object["version"]) else { throw NiuCustomPresetFileError.invalidValue("version") }
        guard versionValue == version else { throw NiuCustomPresetFileError.unsupportedVersion }
        guard let rawName = object["name"] as? String else { throw NiuCustomPresetFileError.invalidValue("name") }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw NiuCustomPresetFileError.invalidName }
        guard let model = object["model"] as? String else { throw NiuCustomPresetFileError.invalidValue("model") }
        guard let mode = object["mode"] as? String else { throw NiuCustomPresetFileError.invalidValue("mode") }
        guard let width = int(object["width"]) else { throw NiuCustomPresetFileError.invalidValue("width") }
        guard let height = int(object["height"]) else { throw NiuCustomPresetFileError.invalidValue("height") }
        guard let fps = int(object["fps"]) else { throw NiuCustomPresetFileError.invalidValue("fps") }
        guard let sourceFps = int(object["sourceFps"]) else { throw NiuCustomPresetFileError.invalidValue("sourceFps") }
        guard let quality = int(object["quality"]) else { throw NiuCustomPresetFileError.invalidValue("quality") }
        guard let mbps = int(object["mbps"]) else { throw NiuCustomPresetFileError.invalidValue("mbps") }
        guard let gop = int(object["gop"]) else { throw NiuCustomPresetFileError.invalidValue("gop") }
        guard let fragmented = bool(object["fragmented"]) else { throw NiuCustomPresetFileError.invalidValue("fragmented") }
        guard let fragmentDelayMs = int(object["fragmentDelayMs"]) else { throw NiuCustomPresetFileError.invalidValue("fragmentDelayMs") }
        guard let autoRefreshMs = int(object["autoRefreshMs"]) else { throw NiuCustomPresetFileError.invalidValue("autoRefreshMs") }
        guard let afterMotion = bool(object["afterMotion"]) else { throw NiuCustomPresetFileError.invalidValue("afterMotion") }
        guard let sps = int(object["sps"]) else { throw NiuCustomPresetFileError.invalidValue("sps") }
        guard let packet = int(object["packet"]) else { throw NiuCustomPresetFileError.invalidValue("packet") }
        guard let crc16 = bool(object["crc16"]) else { throw NiuCustomPresetFileError.invalidValue("crc16") }
        guard let strict = bool(object["strict"]) else { throw NiuCustomPresetFileError.invalidValue("strict") }
        guard let heartbeat = bool(object["heartbeat"]) else { throw NiuCustomPresetFileError.invalidValue("heartbeat") }
        guard let heartbeatInterval = int(object["heartbeatInterval"]) else { throw NiuCustomPresetFileError.invalidValue("heartbeatInterval") }
        guard let heartbeatTimeout = int(object["heartbeatTimeout"]) else { throw NiuCustomPresetFileError.invalidValue("heartbeatTimeout") }
        guard let idleHeartbeat = bool(object["idleHeartbeat"]) else { throw NiuCustomPresetFileError.invalidValue("idleHeartbeat") }
        guard let mergeKeyframe = bool(object["mergeKeyframe"]) else { throw NiuCustomPresetFileError.invalidValue("mergeKeyframe") }
        guard let compatibility = bool(object["compatibility"]) else { throw NiuCustomPresetFileError.invalidValue("compatibility") }
        guard let adaptive = bool(object["adaptive"]) else { throw NiuCustomPresetFileError.invalidValue("adaptive") }
        guard let watchdog = bool(object["watchdog"]) else { throw NiuCustomPresetFileError.invalidValue("watchdog") }
        guard let staticSeconds = int(object["staticSeconds"]) else { throw NiuCustomPresetFileError.invalidValue("staticSeconds") }
        guard let style = object["style"] as? String else { throw NiuCustomPresetFileError.invalidValue("style") }
        guard let glow = bool(object["glow"]) else { throw NiuCustomPresetFileError.invalidValue("glow") }
        guard let encoding = bool(object["encoding"]) else { throw NiuCustomPresetFileError.invalidValue("encoding") }
        guard let delayEnabled = bool(object["delayEnabled"]) else { throw NiuCustomPresetFileError.invalidValue("delayEnabled") }
        guard let delayTenths = int(object["delayTenths"]) else { throw NiuCustomPresetFileError.invalidValue("delayTenths") }
        let file = NiuCustomPresetFile(
            format: format, version: versionValue, name: name, model: model, mode: mode,
            width: width, height: height, fps: fps, sourceFps: sourceFps, quality: quality,
            mbps: mbps, gop: gop, fragmented: fragmented, fragmentDelayMs: fragmentDelayMs,
            autoRefreshMs: autoRefreshMs, afterMotion: afterMotion, sps: sps, packet: packet,
            crc16: crc16, strict: strict, heartbeat: heartbeat,
            heartbeatInterval: heartbeatInterval, heartbeatTimeout: heartbeatTimeout,
            idleHeartbeat: idleHeartbeat, mergeKeyframe: mergeKeyframe,
            compatibility: compatibility, adaptive: adaptive, watchdog: watchdog,
            staticSeconds: staticSeconds, style: style, glow: glow, encoding: encoding,
            delayEnabled: delayEnabled, delayTenths: delayTenths)
        if let error = validationError(file) { throw error }
        return file
    }

    private static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)) else { return nil }
        return Int(number.stringValue)
    }

    private static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// 与跨端样例一致的最小 JSON 字符串转义，保留非 ASCII 可读字符。
    private static func quoted(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: result += "\\\""
            case 0x5C: result += "\\\\"
            case 0x08: result += "\\b"
            case 0x0C: result += "\\f"
            case 0x0A: result += "\\n"
            case 0x0D: result += "\\r"
            case 0x09: result += "\\t"
            case 0x00...0x1F:
                let hex = String(scalar.value, radix: 16, uppercase: false)
                result += "\\u" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        result += "\""
        return result
    }
}

/// 本机自定义配置持久化：多条独立 UUID 记录与当前选中 ID 分开保存；损坏/非法记录安全忽略。
enum NiuCustomPresetStore {
    static let listKey = "niuVideo.customPresets.v1"
    static let selectedKey = "niuVideo.selectedCustomPresetID"

    static func load(defaults: UserDefaults = .standard) -> [NiuCustomPresetRecord] {
        guard let data = defaults.data(forKey: listKey),
              let decoded = try? JSONDecoder().decode([NiuCustomPresetRecord].self, from: data) else { return [] }
        return decoded.filter { record in
            UUID(uuidString: record.id) != nil &&
                NiuCustomPresetFileCodec.isValid(record.payload) &&
                (50...150).contains(record.aspectHorizontalPercent) &&
                (50...150).contains(record.aspectVerticalPercent) &&
                NiuNXDirectStartupPolicy(rawValue: record.nxDirectStartupPolicyRaw) != nil &&
                (record.basePresetRaw.isEmpty || NiuPreset(rawValue: record.basePresetRaw) != nil)
        }
    }

    static func save(_ records: [NiuCustomPresetRecord], defaults: UserDefaults = .standard) {
        if records.isEmpty {
            defaults.removeObject(forKey: listKey)
        } else if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: listKey)
        }
    }

    static func selectedID(defaults: UserDefaults = .standard) -> String? {
        guard let id = defaults.string(forKey: selectedKey), UUID(uuidString: id) != nil else { return nil }
        return id
    }

    static func setSelectedID(_ id: String?, defaults: UserDefaults = .standard) {
        if let id, UUID(uuidString: id) != nil {
            defaults.set(id, forKey: selectedKey)
        } else {
            defaults.removeObject(forKey: selectedKey)
        }
    }

    static func record(id: String, defaults: UserDefaults = .standard) -> NiuCustomPresetRecord? {
        load(defaults: defaults).first { $0.id == id }
    }

    static func activeRecord(defaults: UserDefaults = .standard) -> NiuCustomPresetRecord? {
        guard let id = selectedID(defaults: defaults) else { return nil }
        return record(id: id, defaults: defaults)
    }

    static func upsert(_ record: NiuCustomPresetRecord, defaults: UserDefaults = .standard) {
        var values = load(defaults: defaults)
        if let index = values.firstIndex(where: { $0.id == record.id }) {
            values[index] = record
        } else {
            values.append(record)
        }
        save(values, defaults: defaults)
    }

    static func remove(id: String, defaults: UserDefaults = .standard) {
        var values = load(defaults: defaults)
        values.removeAll { $0.id == id }
        save(values, defaults: defaults)
        if selectedID(defaults: defaults) == id {
            setSelectedID(nil, defaults: defaults)
        }
    }

    /// 空白返回 nil；重复名称按 “名称 2 / 名称 3 ...” 去重，不区分大小写。
    static func uniqueName(baseName: String, existingNames: [String]) -> String? {
        let base = baseName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NiuCustomPresetFileCodec.validName(base) else { return nil }
        let used = Set(existingNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        if !used.contains(base.lowercased()) { return base }
        var index = 2
        while true {
            let suffix = " \(index)"
            var stem = base
            while stem.utf16.count + suffix.utf16.count > 64 { stem.removeLast() }
            let candidate = stem.trimmingCharacters(in: .whitespacesAndNewlines) + suffix
            if !used.contains(candidate.lowercased()) { return candidate }
            index += 1
        }
    }
}

/// 跨端固定字符串与本地枚举之间的显式映射；不使用平台枚举序号代替约定。
enum NiuCustomPresetModelMapping {
    static func modelIdentity(for key: String) -> NiuModelIdentity? {
        switch key {
        case "nxWindPro2026": return .nxWindPro2026
        case "nxHyper": return .nxHyper2026
        case "nxtUltra": return .nxtMaster2025
        case "fxtUltra": return .fxtUltra2025
        case "nxPro2025": return .nxPro2025
        case "fxPro2025": return .fxPro2025
        case "u3Pro": return .u3Pro2026
        default: return nil
        }
    }

    static func modelKey(for model: NiuModelIdentity?, preset: NiuPreset) -> String {
        if let model {
            switch model {
            case .nxWindPro2026: return "nxWindPro2026"
            case .nxHyper2026: return "nxHyper"
            case .nxtMaster2025: return "nxtUltra"
            case .fxtUltra2025: return "fxtUltra"
            case .nxPro2025: return "nxPro2025"
            case .fxPro2025: return "fxPro2025"
            case .u3Pro2026: return "u3Pro"
            }
        }
        switch preset {
        case .nxtHyper260, .nxtHyper336: return "nxtHyper"
        case .nxtMaster2025: return "nxtUltra"
        case .fxtUltra2025: return "fxtUltra"
        case .nxPro2025: return "nxPro2025"
        case .fxPro2025: return "fxPro2025"
        case .nxHyper2026: return "nxHyper"
        case .u3All2026: return "u3Pro"
        default: return "generic"
        }
    }

    static func preset(for modelKey: String, width: Int, height: Int,
                       basePresetRaw: String? = nil) -> NiuPreset {
        if let model = modelIdentity(for: modelKey) {
            if let raw = basePresetRaw, let preset = NiuPreset(rawValue: raw),
               preset == model.preset || preset.modelIdentity == nil { return preset }
            return model.preset
        }
        switch modelKey {
        case "nxtHyper":
            if let raw = basePresetRaw, let preset = NiuPreset(rawValue: raw),
               preset == .nxtHyper260 || preset == .nxtHyper336 { return preset }
            return width == 800 && height == 336 ? .nxtHyper336 : .nxtHyper260
        case "nxtUltra":
            return .nxtMaster2025
        case "fxtUltra":
            return .fxtUltra2025
        default:
            if let raw = basePresetRaw, let preset = NiuPreset(rawValue: raw),
               preset.modelIdentity == nil { return preset }
            return .custom
        }
    }

    static func modeKey(for mode: NiuWifiLinkMode) -> String {
        switch mode {
        case .instrumentWiFi: return "instrument"
        case .phoneHotspot: return "hotspot"
        case .joinedNetwork: return "joined"
        case .wifiDirectP2P: return "p2p"
        }
    }

    static func mode(for key: String) -> NiuWifiLinkMode {
        switch key {
        case "p2p": return .instrumentWiFi
        case "hotspot": return .phoneHotspot
        case "joined": return .instrumentWiFi
        default: return .instrumentWiFi
        }
    }

    static func styleKey(for effect: NiuStaticRefreshEffect) -> String {
        switch effect {
        case .breathe: return "breathe"
        case .water: return "water"
        case .dim: return "dim"
        case .black: return "black"
        }
    }

    static func effect(for styleKey: String) -> NiuStaticRefreshEffect {
        switch styleKey {
        case "water": return .water
        case "dim": return .dim
        case "black": return .black
        default: return .breathe
        }
    }

    static func displayName(for modelKey: String) -> String {
        if let model = modelIdentity(for: modelKey) { return model.displayName }
        switch modelKey {
        case "nxtHyper": return NiuPreset.nxtHyper260.modelName ?? CWL("NXT Hyper")
        case "nxtUltra": return NiuPreset.nxtMaster2025.modelName ?? CWL("NXT Ultra")
        case "fxtUltra": return NiuPreset.fxtUltra2025.modelName ?? CWL("FXT Ultra")
        default: return CWL("通用/自定义")
        }
    }
}

/// “使用当前 Wi-Fi / 自动使用当前 Wi-Fi”的纯匹配规则：只匹配已保存且属于
/// 当前车型的本车记录的网络，不读取系统密码，不触碰手机热点或普通仪表绑定。
enum NiuCurrentWiFiMatcher {
    static func matchedPresetSSID(currentSSID: String?,
                                  storedPresetSSIDs: [String],
                                  vehicleKnownSSIDs: Set<String>,
                                  boundSSID: String?) -> String? {
        guard let current = currentSSID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !current.isEmpty else { return nil }
        if let bound = boundSSID, bound.utf8.elementsEqual(current.utf8) { return nil }
        guard storedPresetSSIDs.contains(where: { $0.utf8.elementsEqual(current.utf8) }),
              vehicleKnownSSIDs.contains(where: { $0.utf8.elementsEqual(current.utf8) }) else { return nil }
        return current
    }
}

/// 主动延迟合法范围：0.1~2.0 秒，步进 0.1，默认 0.5 秒（5 个 0.1 秒）。
enum NiuActiveDelayPolicy {
    static let minimumTenths = 1
    static let maximumTenths = 20
    static let defaultTenths = 5

    static func clampedTenths(_ value: Int) -> Int {
        min(maximumTenths, max(minimumTenths, value))
    }

    static func seconds(tenths: Int) -> TimeInterval {
        Double(clampedTenths(tenths)) / 10
    }

    static func title(tenths: Int) -> String {
        String(format: CWL("%.1f 秒"), seconds(tenths: tenths))
    }
}

struct NiuLatencyOptions: Codable, Equatable, Sendable {
    var enabled = true
    var trigger = 64
    var target = 48
    var retries = 1
    var adaptive = true
    var coalesce = true
    var latest = true
    var keepAlive = true
}

struct NiuFrameOptions: Codable, Equatable, Sendable {
    static let triggers = [32, 48, 60, 64, 80, 96, 128, 160, 192, 256]
    static let targets = [24, 32, 40, 48, 60, 64, 80, 96, 128, 160, 192, 256]
    static let sizes = [10, 15, 20, 25, 30, 40, 50, 60, 70]
    static let speeds = [40, 60, 80, 100, 140, 180, 240, 320]
    var enabled = true
    var trigger = 128
    var target = 60
    var retries = 2
    var sticker = false
    var size = 30
    var speed = 80
    // Optional so existing model settings and .cwprofile snapshots still decode.
    var compatible: NiuLatencyOptions?

    var latency: NiuLatencyOptions {
        if var saved = compatible {
            if !Self.triggers.contains(saved.trigger) { saved.trigger = 64 }
            saved.target = min(saved.trigger, Self.targets.contains(saved.target) ? saved.target : 48)
            if !(1...2).contains(saved.retries) { saved.retries = 1 }
            return saved
        }
        if trigger == 128 && target == 60 && retries == 2 {
            return NiuLatencyOptions(enabled: enabled)
        }
        return NiuLatencyOptions(enabled: enabled, trigger: trigger, target: target, retries: retries)
    }

    func resolved(forDashboardAP ap: Bool) -> Self {
        var result = bounded
        if ap {
            let values = result.latency
            result.enabled = values.enabled
            result.trigger = values.trigger
            result.target = values.target
            result.retries = values.retries
        }
        return result
    }

    mutating func editProtection(forDashboardAP ap: Bool, change: (inout Self) -> Void) {
        var result = resolved(forDashboardAP: ap)
        change(&result)
        result = result.bounded
        if ap {
            var values = latency
            values.enabled = result.enabled
            values.trigger = result.trigger
            values.target = result.target
            values.retries = result.retries
            compatible = values
        } else {
            // Freeze the old per-model fallback before changing ordinary Wi-Fi.
            result.compatible = latency
            self = result
        }
    }

    var bounded: Self {
        var value = self
        if !Self.triggers.contains(trigger) { value.trigger = 128 }
        value.target = min(value.trigger, Self.targets.contains(target) ? target : 60)
        if !(1...2).contains(retries) { value.retries = 2 }
        if !Self.sizes.contains(size) { value.size = 30 }
        if !Self.speeds.contains(speed) { value.speed = 80 }
        return value
    }
}

struct NiuAdvancedProjectionSettings: Equatable, Sendable {
    var frames = NiuFrameOptions()
    /// P2P 兼容会话已接通的既有能力各留独立开关，默认仍为开启。
    var adaptiveFragmentPacing = true
    var linkWatchdogReconnect = true
    var staticRefreshInterval: NiuStaticRefreshInterval = .off
    var staticRefreshEffect: NiuStaticRefreshEffect = .breathe
    var showBreathingRing = false
    var efficientVideo = true
    var encodingStrategy1_5_44 = false
    var activeDelayEnabled = false
    var activeDelayTenths = NiuActiveDelayPolicy.defaultTenths
    var backgroundLocationKeepAlive = false
    var autoUseCurrentWiFi = false

    var activeDelaySeconds: TimeInterval {
        NiuActiveDelayPolicy.seconds(tenths: activeDelayTenths)
    }
}

/// 高级选项按车型（无车型身份时按预设）独立持久化；缺键保留各默认值。
enum NiuAdvancedProjectionStore {
    static let keyPrefix = "niuVideo.advanced."
    private static let adaptivePacingSuffix = "adaptiveFragmentPacing"
    private static let watchdogSuffix = "linkWatchdogReconnect"
    private static let staticIntervalSuffix = "staticRefreshInterval"
    private static let staticEffectSuffix = "staticRefreshEffect"
    private static let ringSuffix = "showBreathingRing"
    private static let efficientVideoSuffix = "efficientVideo"
    private static let encodingStrategySuffix = "encodingStrategy1_5_44"
    private static let delayEnabledSuffix = "activeDelayEnabled"
    private static let delayTenthsSuffix = "activeDelayTenths"
    private static let locationKeepAliveSuffix = "backgroundLocationKeepAlive"
    private static let autoUseCurrentWiFiSuffix = "autoUseCurrentWiFi"

    static func scopeKey(model: NiuModelIdentity?, preset: NiuPreset) -> String {
        model?.rawValue ?? "preset.\(preset.rawValue)"
    }

    static func key(model: NiuModelIdentity?, preset: NiuPreset, suffix: String) -> String {
        keyPrefix + scopeKey(model: model, preset: preset) + "." + suffix
    }

    static func hasAnyStoredValue(defaults: UserDefaults = .standard) -> Bool {
        defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix(keyPrefix) }
    }

    static func load(model: NiuModelIdentity?, preset: NiuPreset,
                     defaults: UserDefaults = .standard) -> NiuAdvancedProjectionSettings {
        var settings = NiuAdvancedProjectionSettings()
        func bool(_ suffix: String) -> Bool? {
            let storageKey = key(model: model, preset: preset, suffix: suffix)
            guard defaults.object(forKey: storageKey) != nil else { return nil }
            return defaults.bool(forKey: storageKey)
        }
        if let value = bool(adaptivePacingSuffix) { settings.adaptiveFragmentPacing = value }
        if let value = bool(watchdogSuffix) { settings.linkWatchdogReconnect = value }
        if let raw = defaults.object(forKey: key(model: model, preset: preset, suffix: staticIntervalSuffix)) as? Int,
           let value = NiuStaticRefreshInterval(rawValue: raw) {
            settings.staticRefreshInterval = value
        }
        if let raw = defaults.object(forKey: key(model: model, preset: preset, suffix: staticEffectSuffix)) as? Int,
           let value = NiuStaticRefreshEffect(rawValue: raw) {
            settings.staticRefreshEffect = value
        }
        if let data = defaults.data(forKey: key(model: model, preset: preset, suffix: "frames")),
           let frames = try? JSONDecoder().decode(NiuFrameOptions.self, from: data) {
            settings.frames = frames.bounded
        }
        if let value = bool(ringSuffix) { settings.showBreathingRing = value }
        settings.efficientVideo = bool(efficientVideoSuffix) ?? true
        if let value = bool(encodingStrategySuffix) { settings.encodingStrategy1_5_44 = value }
        if let value = bool(delayEnabledSuffix) { settings.activeDelayEnabled = value }
        if let raw = defaults.object(forKey: key(model: model, preset: preset, suffix: delayTenthsSuffix)) as? Int {
            settings.activeDelayTenths = NiuActiveDelayPolicy.clampedTenths(raw)
        }
        if let value = bool(locationKeepAliveSuffix) { settings.backgroundLocationKeepAlive = value }
        if let value = bool(autoUseCurrentWiFiSuffix) { settings.autoUseCurrentWiFi = value }
        return settings
    }

    static func save(_ settings: NiuAdvancedProjectionSettings, model: NiuModelIdentity?, preset: NiuPreset,
                     defaults: UserDefaults = .standard) {
        func storageKey(_ suffix: String) -> String { key(model: model, preset: preset, suffix: suffix) }
        defaults.set(settings.adaptiveFragmentPacing, forKey: storageKey(adaptivePacingSuffix))
        defaults.set(settings.linkWatchdogReconnect, forKey: storageKey(watchdogSuffix))
        defaults.set(settings.staticRefreshInterval.rawValue, forKey: storageKey(staticIntervalSuffix))
        defaults.set(settings.staticRefreshEffect.rawValue, forKey: storageKey(staticEffectSuffix))
        defaults.set(try? JSONEncoder().encode(settings.frames), forKey: storageKey("frames"))
        defaults.set(settings.showBreathingRing, forKey: storageKey(ringSuffix))
        defaults.set(settings.efficientVideo, forKey: storageKey(efficientVideoSuffix))
        defaults.set(settings.encodingStrategy1_5_44, forKey: storageKey(encodingStrategySuffix))
        defaults.set(settings.activeDelayEnabled, forKey: storageKey(delayEnabledSuffix))
        defaults.set(NiuActiveDelayPolicy.clampedTenths(settings.activeDelayTenths), forKey: storageKey(delayTenthsSuffix))
        defaults.set(settings.backgroundLocationKeepAlive, forKey: storageKey(locationKeepAliveSuffix))
        defaults.set(settings.autoUseCurrentWiFi, forKey: storageKey(autoUseCurrentWiFiSuffix))
    }
}

/// 兼容模式自适应逐片间隔：按整帧体积分档，用户设置的 ms 为下限。
/// <8 / <16 / <24 / <32 / 其他 KiB → 0.5 / 1 / 2 / 4 / 6 ms（用户间隔更大时取用户值）。
enum NiuCompatibilityFragmentPacing {
    static let thresholdsKiB: [Double] = [8, 16, 24, 32]
    static let adaptiveMilliseconds: [Double] = [0.5, 1, 2, 4, 6]

    static func milliseconds(frameBytes: Int, userDelayMilliseconds: Int) -> Double {
        let kib = Double(max(0, frameBytes)) / 1024.0
        let adaptive = adaptiveMilliseconds[thresholdsKiB.firstIndex(where: { kib < $0 }) ?? (adaptiveMilliseconds.count - 1)]
        return max(Double(max(0, userDelayMilliseconds)), adaptive)
    }

    static func seconds(frameBytes: Int, userDelayMilliseconds: Int) -> TimeInterval {
        milliseconds(frameBytes: frameBytes, userDelayMilliseconds: userDelayMilliseconds) / 1000
    }
}

/// 兼容模式链路看门狗（纯状态，时间由调用方注入）。每次连接/首帧成功时复位，
/// 仅对当前会话、非拒绝状态生效；明确拒绝、停止、等待首帧和换会话不会误触发。
struct NiuCompatibilityWatchdog: Equatable, Sendable {
    enum Trigger: Equatable, Sendable {
        case noResponse
        case sourceWriteStall
        case outputBacklog(bytes: Int)
    }

    static let noResponseTimeout: TimeInterval = 20
    static let recentSourceWindow: TimeInterval = 2
    static let sourceWriteStallTimeout: TimeInterval = 4
    static let backlogThresholdBytes = 96 * 1024
    static let backlogDuration: TimeInterval = 3

    private(set) var armed = false
    private(set) var lastResponseAt: TimeInterval?
    private(set) var lastSourceAt: TimeInterval?
    private(set) var lastSuccessfulWriteAt: TimeInterval?
    private(set) var backlogSince: TimeInterval?
    private var lastBacklogBytes: Int?

    mutating func reset() {
        armed = false
        lastResponseAt = nil
        lastSourceAt = nil
        lastSuccessfulWriteAt = nil
        clearBacklog()
    }

    /// 首帧成功写入后开始计时；等待首帧期间不武装，避免误判。
    mutating func arm(at now: TimeInterval) {
        armed = true
        lastResponseAt = now
        lastSourceAt = now
        lastSuccessfulWriteAt = now
        clearBacklog()
    }

    mutating func sourceArrived(at now: TimeInterval) {
        guard armed else { return }
        lastSourceAt = now
    }

    mutating func responseReceived(at now: TimeInterval) {
        guard armed else { return }
        lastResponseAt = now
    }

    mutating func successfulVideoWrite(at now: TimeInterval) {
        guard armed else { return }
        lastSuccessfulWriteAt = now
        // 新视频帧持续写完时，队列里可能始终有下一帧，不能据此判断链路中断。
        clearBacklog()
    }

    mutating func clearBacklog() {
        backlogSince = nil
        lastBacklogBytes = nil
    }

    mutating func evaluate(at now: TimeInterval, sessionCurrent: Bool, refused: Bool,
                           pendingOutputBytes: Int?,
                           timeoutAllowance: TimeInterval = 0,
                           checkResponseIdle: Bool = true) -> Trigger? {
        guard armed else { return nil }
        guard sessionCurrent, !refused else {
            clearBacklog()
            return nil
        }
        let allowance = max(0, timeoutAllowance)
        if checkResponseIdle, let last = lastResponseAt, now >= last,
           now - last >= Self.noResponseTimeout + allowance {
            return .noResponse
        }
        if let source = lastSourceAt, let write = lastSuccessfulWriteAt,
           now >= source, now >= write,
           now - source <= Self.recentSourceWindow + allowance,
           now - write > Self.sourceWriteStallTimeout + allowance {
            return .sourceWriteStall
        }
        if let pending = pendingOutputBytes {
            if pending > Self.backlogThresholdBytes {
                // 即使仍高于阈值，队列正在排空也代表发送有进展。
                if let since = backlogSince, let previous = lastBacklogBytes,
                   now >= since, pending >= previous {
                    if now - since > Self.backlogDuration + allowance {
                        return .outputBacklog(bytes: pending)
                    }
                } else {
                    backlogSince = now
                }
                lastBacklogBytes = pending
            } else {
                clearBacklog()
            }
        }
        return nil
    }
}

enum NiuModelStore {
    static let key = "niuVideo.model"
    /// 旧存档迁移只执行一次。新用户先选 800×480 尺寸、再手动选 P2P 时不能被误判为 NX 车型。
    static let migrationKey = "niuVideo.model.migration.1"
    /// 车型自动切到 P2P 时记录的恢复信息；用户手动改过连接方式后立即清除。
    static let autoP2PKey = "niuVideo.link.nxAutoP2P"
    static let legacyDirectSelectionKey = "niuVideo.link.migratedFromDirect"
    static let previousLinkModeKey = "niuVideo.link.nxPreviousMode"

    static func load(defaults: UserDefaults = .standard) -> NiuModelIdentity? {
        guard let raw = defaults.string(forKey: key) else { return nil }
        return NiuModelIdentity(rawValue: raw)
    }

    static func save(_ model: NiuModelIdentity?, defaults: UserDefaults = .standard) {
        if let model {
            defaults.set(model.rawValue, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    static func markMigrationComplete(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: migrationKey) else { return }
        defaults.set(true, forKey: migrationKey)
    }

    /// 旧存档只显式选过 800×480 且保存为 P2P，没有车型身份时按 NX 迁移一次。
    /// 旧 U3 / 新 NX Hyper 按保存的预设键识别，不改动已保存分辨率或其它参数。
    static func resolve(defaults: UserDefaults = .standard,
                        preset: NiuPreset,
                        linkMode: NiuWifiLinkMode) -> NiuModelIdentity? {
        defer { defaults.removeObject(forKey: legacyDirectSelectionKey) }
        if let stored = load(defaults: defaults) {
            markMigrationComplete(defaults: defaults)
            return stored
        }
        if preset == .u3All2026 {
            save(.u3Pro2026, defaults: defaults)
            markMigrationComplete(defaults: defaults)
            return .u3Pro2026
        }
        if preset == .nxHyper2026 {
            save(.nxHyper2026, defaults: defaults)
            markMigrationComplete(defaults: defaults)
            return .nxHyper2026
        }
        if preset == .nxtMaster2025 || preset == .fxtUltra2025 {
            save(preset.modelIdentity, defaults: defaults)
            markMigrationComplete(defaults: defaults)
            return preset.modelIdentity
        }
        guard !defaults.bool(forKey: migrationKey) else { return nil }
        // 首次运行新版本时只判断一次；之后再选尺寸/P2P 都按用户的新选择处理。
        markMigrationComplete(defaults: defaults)
        guard preset == .niuOS800x480,
              linkMode == .wifiDirectP2P || defaults.bool(forKey: legacyDirectSelectionKey) else { return nil }
        save(.nxWindPro2026, defaults: defaults)
        return .nxWindPro2026
    }
}

/// 小牛 Wi-Fi 画面比例补偿的按车型隔离存档。旧存档缺少新增字段时：
/// 只有 NXT Hyper 800×260（`.nxtHyper260`）默认开启 125% / 100%，
/// 其他车型、尺寸和旧 `.nxtHyper336` 默认关闭 100% / 100%。
enum NiuAspectCompensationStore {
    static let keyPrefix = "niuVideo.aspectCompensation."
    private static let enabledSuffix = "enabled"
    private static let horizontalSuffix = "horizontal"
    private static let verticalSuffix = "vertical"

    static func scopeKey(preset: NiuPreset, model: NiuModelIdentity? = nil) -> String {
        model?.rawValue ?? preset.rawValue
    }

    private static func prefix(preset: NiuPreset, model: NiuModelIdentity?) -> String {
        keyPrefix + scopeKey(preset: preset, model: model) + "."
    }

    static func enabledKey(preset: NiuPreset, model: NiuModelIdentity? = nil) -> String {
        prefix(preset: preset, model: model) + enabledSuffix
    }

    static func horizontalKey(preset: NiuPreset, model: NiuModelIdentity? = nil) -> String {
        prefix(preset: preset, model: model) + horizontalSuffix
    }

    static func verticalKey(preset: NiuPreset, model: NiuModelIdentity? = nil) -> String {
        prefix(preset: preset, model: model) + verticalSuffix
    }

    static func defaultCompensation(preset: NiuPreset, resolution: NiuResolution) -> NiuAspectCompensation {
        preset == .nxtHyper260 && resolution == .w260 ? .nxtHyperDefault : .disabled
    }

    static func hasAnyStoredValue(defaults: UserDefaults = .standard) -> Bool {
        defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix(keyPrefix) }
    }

    static func load(preset: NiuPreset, model: NiuModelIdentity? = nil,
                     resolution: NiuResolution, defaults: UserDefaults = .standard) -> NiuAspectCompensation {
        var value = defaultCompensation(preset: preset, resolution: resolution)
        // U3 Pro 新增独立车型身份后，旧存档只在预设作用域保存过比例补偿；读取旧键，
        // 保存时写入新车型作用域，避免丢老设置或跨车型污染。
        var scopedModel = model
        if model == .u3Pro2026,
           defaults.object(forKey: enabledKey(preset: preset, model: model)) == nil,
           defaults.object(forKey: enabledKey(preset: preset, model: nil)) != nil {
            scopedModel = nil
        }
        let enabled = enabledKey(preset: preset, model: scopedModel)
        let horizontal = horizontalKey(preset: preset, model: scopedModel)
        let vertical = verticalKey(preset: preset, model: scopedModel)
        if defaults.object(forKey: enabled) != nil {
            value.isEnabled = defaults.bool(forKey: enabled)
        }
        if defaults.object(forKey: horizontal) != nil {
            value.horizontalPercent = defaults.integer(forKey: horizontal)
        }
        if defaults.object(forKey: vertical) != nil {
            value.verticalPercent = defaults.integer(forKey: vertical)
        }
        return value
    }

    static func save(_ compensation: NiuAspectCompensation, preset: NiuPreset,
                     model: NiuModelIdentity? = nil, resolution: NiuResolution,
                     defaults: UserDefaults = .standard) {
        let normalized = NiuAspectCompensation(isEnabled: compensation.isEnabled,
                                               horizontalPercent: compensation.horizontalPercent,
                                               verticalPercent: compensation.verticalPercent)
        defaults.set(normalized.isEnabled, forKey: enabledKey(preset: preset, model: model))
        defaults.set(normalized.horizontalPercent, forKey: horizontalKey(preset: preset, model: model))
        defaults.set(normalized.verticalPercent, forKey: verticalKey(preset: preset, model: model))
    }
}

/// 小牛 Wi-Fi CarPlay 源画布倍率的本机偏好，按车型（无车型身份时回落到预设）与
/// 发送分辨率隔离。不写入自定义配置结构；缺失或非法值读取为自动。
enum NiuSourceCanvasScaleStore {
    static let keyPrefix = "niuVideo.sourceCanvasScale."

    static func scopeKey(preset: NiuPreset, model: NiuModelIdentity? = nil) -> String {
        model?.rawValue ?? preset.rawValue
    }

    static func key(preset: NiuPreset, model: NiuModelIdentity? = nil,
                    resolution: NiuResolution) -> String {
        keyPrefix + scopeKey(preset: preset, model: model) + ".\(resolution.width)x\(resolution.height)"
    }

    static func load(preset: NiuPreset, model: NiuModelIdentity? = nil,
                     resolution: NiuResolution, defaults: UserDefaults = .standard) -> NiuSourceCanvasScale {
        guard let raw = defaults.object(forKey: key(preset: preset, model: model, resolution: resolution)) as? Int,
              let scale = NiuSourceCanvasScale(rawValue: raw) else { return .automatic }
        return scale
    }

    static func save(_ scale: NiuSourceCanvasScale, preset: NiuPreset, model: NiuModelIdentity? = nil,
                     resolution: NiuResolution, defaults: UserDefaults = .standard) {
        defaults.set(scale.rawValue, forKey: key(preset: preset, model: model, resolution: resolution))
    }
}

extension NiuPreset {
    /// 只有显式车型选择才带身份；纯尺寸档和自定义尺寸返回 nil。
    var modelIdentity: NiuModelIdentity? {
        if self == .nxPro2025 { return .nxPro2025 }
        if self == .fxPro2025 { return .fxPro2025 }
        if self == .nxtMaster2025 { return .nxtMaster2025 }
        if self == .fxtUltra2025 { return .fxtUltra2025 }
        if self == .nxHyper2026 { return .nxHyper2026 }
        if self == .u3All2026 { return .u3Pro2026 }
        return self == .niuOS800x480 ? .nxWindPro2026 : nil
    }
}

#if canImport(UIKit)
import UIKit

/// Pixel margin with a value label and a stepper, sized for a settings row accessory.
final class MarginStepper: UIControl {
    private let stepper = UIStepper()
    private let label = UILabel()

    var value: Int {
        get { Int(stepper.value) }
        set { stepper.value = Double(newValue); label.text = "\(Int(stepper.value)) px" }
    }

    init(maximum: Int, step: Int = 8) {
        super.init(frame: .zero)
        stepper.minimumValue = 0
        stepper.maximumValue = Double(max(0, maximum))
        stepper.stepValue = Double(step)
        stepper.autorepeat = true
        label.font = .monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular)
        label.textColor = .secondaryLabel
        label.textAlignment = .right
        let stack = UIStackView(arrangedSubviews: [label, stepper])
        stack.spacing = 10
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            label.widthAnchor.constraint(equalToConstant: 72),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        stepper.addAction(UIAction { [unowned self] _ in
            label.text = "\(value) px"
            sendActions(for: .valueChanged)
        }, for: .valueChanged)
        value = 0
        // As a table accessory view the frame is not managed by Auto Layout.
        frame.size = systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isEnabled: Bool { didSet { stepper.isEnabled = isEnabled } }
}

/// Output frame (black) with the CarPlay area (green), drawn to scale.
final class ViewAreaPreview: UIView {
    private var frameSize = (width: 16, height: 9)
    private var area = DisplayViewArea.Rect(x: 0, y: 0, width: 16, height: 9)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isAccessibilityElement = true
        heightAnchor.constraint(equalToConstant: 150).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(width: Int, height: Int, area: DisplayViewArea.Rect) {
        frameSize = (max(1, width), max(1, height))
        self.area = area
        accessibilityLabel = CWL("CarPlay 区域 {1}×{2}，输出画面 {3}×{4}",
                                 [String(area.width), String(area.height), String(width), String(height)])
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        let bounds = self.bounds.insetBy(dx: 16, dy: 10)
        let scale = min(bounds.width / CGFloat(frameSize.width), bounds.height / CGFloat(frameSize.height))
        let outer = CGRect(x: bounds.midX - CGFloat(frameSize.width) * scale / 2,
                           y: bounds.midY - CGFloat(frameSize.height) * scale / 2,
                           width: CGFloat(frameSize.width) * scale, height: CGFloat(frameSize.height) * scale)
        UIColor.black.setFill()
        UIBezierPath(roundedRect: outer, cornerRadius: 4).fill()
        let inner = CGRect(x: outer.minX + CGFloat(area.x) * scale, y: outer.minY + CGFloat(area.y) * scale,
                           width: CGFloat(area.width) * scale, height: CGFloat(area.height) * scale)
        UIColor.systemGreen.withAlphaComponent(0.35).setFill()
        let path = UIBezierPath(rect: inner)
        path.fill()
        UIColor.systemGreen.setStroke()
        path.lineWidth = 1.5
        path.stroke()
        UIColor.separator.setStroke()
        let border = UIBezierPath(roundedRect: outer, cornerRadius: 4)
        border.lineWidth = 1
        border.stroke()
    }
}
#endif

// MARK: - NIU auto stop on vehicle disconnect

enum NiuAutoStopSettings {
    static let preferenceKey = "niu.autoStopOnDisconnect"
    static let grace: TimeInterval = 3
}

enum NiuAutoStopLink: Hashable {
    case wifi
    case ble
}

/// Pure debounced auto-stop policy for one NIU projection session. Only links that belong
/// to the selected vehicle/session and are actually connected when projection is armed
/// become required; a never-connected auxiliary BLE link is never awaited.
struct NiuAutoStopPolicy {
    let grace: TimeInterval
    private(set) var session: String?
    private(set) var armed = false
    private(set) var deadline: TimeInterval?
    private var firedSession: String?

    init(grace: TimeInterval = NiuAutoStopSettings.grace) {
        self.grace = grace
    }

    var needsSampling: Bool { armed && deadline != nil }

    mutating func reset() {
        session = nil
        armed = false
        deadline = nil
        firedSession = nil
    }

    mutating func disarm() {
        armed = false
        deadline = nil
    }

    /// Returns true when the grace deadline has been reached. The caller must recheck
    /// the live session/setting and call confirmAndFire before running the stop flow.
    mutating func update(enabled: Bool, session: String?, primary: NiuAutoStopLink?,
                         sessionActive: Bool, primaryConnected: Bool,
                         connected: Set<NiuAutoStopLink>, now: TimeInterval) -> Bool {
        guard enabled, let session, let primary, sessionActive else {
            disarm()
            self.session = nil
            firedSession = nil
            return false
        }
        if session != self.session {
            disarm()
            self.session = session
            firedSession = nil
        }
        if firedSession == session { return false }
        let relevant: Set<NiuAutoStopLink> = primary == .wifi ? [.wifi, .ble] : [.ble]
        let live = !connected.intersection(relevant).isEmpty
        if !armed {
            guard primaryConnected else {
                deadline = nil
                return false
            }
            armed = true
            deadline = nil
            return false
        }
        if live {
            deadline = nil
            return false
        }
        let due = deadline ?? (now + grace)
        deadline = due
        return now >= due
    }

    mutating func confirmAndFire(currentSession: String?, currentEnabled: Bool) -> Bool {
        guard armed, currentEnabled, let currentSession, currentSession == session else { return false }
        guard deadline != nil, firedSession != currentSession else { return false }
        firedSession = currentSession
        disarm()
        return true
    }
}
