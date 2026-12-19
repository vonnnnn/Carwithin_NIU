import Foundation
import CoreFoundation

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
    private static let niuOutputID = 63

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

    init(resolution: NiuResolution, compensation: NiuAspectCompensation) {
        let width = max(0, resolution.width)
        let height = max(0, resolution.height)
        self.outputWidth = width
        self.outputHeight = height
        self.compensation = compensation
        guard width > 0, height > 0 else {
            self.layoutSize = Size(width: width, height: height)
            self.sourceSize = Size(width: width, height: height)
            return
        }
        guard compensation.isEffective else {
            self.layoutSize = Size(width: width, height: height)
            let canvas = resolution.sourceCanvas
            self.sourceSize = Size(width: canvas.width, height: canvas.height)
            return
        }
        let x = Double(compensation.horizontalPercent)
        let y = Double(compensation.verticalPercent)
        let baseWidth = Self.evenRounded(Double(width) * y / x)
        let baseHeight = Self.evenRounded(Double(height))
        self.layoutSize = Size(width: baseWidth, height: baseHeight)
        self.sourceSize = Self.boundedSourceSize(baseWidth: baseWidth, baseHeight: baseHeight)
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
    func renderRect(actualWidth: Int, actualHeight: Int) -> RenderRect {
        let outWidth = Double(outputWidth), outHeight = Double(outputHeight)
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
        return RenderRect(x: (outWidth - drawnWidth) / 2,
                          y: (outHeight - drawnHeight) / 2,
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
            ? "" : " · 源 \(sourceWidth)×\(sourceHeight)"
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
        var width = baseWidth * minimumScale
        var height = baseHeight * minimumScale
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
        width = max(minimumSide, width)
        height = max(minimumSide, height)
        return Size(width: width, height: height)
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
    case u3All2026 = "ios.u3-2026"
    case custom = "custom"

    static let androidCases: [NiuPreset] = [.nxtHyper336, .niuOS800x480, .niuOS480x192, .niuOS1024x600]
    /// 车型预设页直接列出的小牛车型；尺寸与四个 Android 官方尺寸分开保存。
    static let niuModelCases: [NiuPreset] = [.nxtHyper260, .niuOS800x480, .nxPro2025, .fxPro2025, .nxtMaster2025, .u3All2026]

    var isAndroidOfficial: Bool { Self.androidCases.contains(self) }

    /// 试配车型允许修改尺寸，共用严格启动确认，按车型决定是否发送心跳。
    var isExperimentalModel: Bool { self == .nxPro2025 || self == .fxPro2025 || self == .nxtMaster2025 || self == .u3All2026 }

    /// 车型预设页显示的机型名；纯尺寸档返回 nil。
    var modelName: String? {
        switch self {
        case .nxtHyper260, .nxtHyper336: return CWL("小牛 NXT Hyper 2024 5 寸")
        case .niuOS800x480: return CWL("小牛 NX 风速 Pro 2026 5 寸")
        case .fxPro2025: return CWL("小牛 FX Pro 2025 5 寸")
        case .nxPro2025: return CWL("小牛 NX Pro 2025 5 寸")
        case .nxtMaster2025: return CWL("小牛 NXT Ultra 2025 5 寸")
        case .u3All2026: return CWL("小牛 U3 Pro 2026 4.3 寸")
        default: return nil
        }
    }

    var resolution: NiuResolution? {
        switch self {
        case .nxtHyper260: return .w260
        case .nxtHyper336, .nxtMaster2025: return .w336
        case .niuOS800x480, .nxPro2025, .fxPro2025: return .w800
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
        case .fxPro2025: return CWL("800×480 · 小牛 FX Pro 2025 5 寸（试配）")
        case .nxPro2025: return CWL("800×480 · 小牛 NX Pro 2025 5 寸（试配）")
        case .nxtMaster2025: return CWL("800×336 · 小牛 NXT Ultra 2025 5 寸（试配）")
        case .u3All2026: return CWL("480×192 · 小牛 U3 Pro 2026 4.3 寸（试配）")
        case .custom: return CWL("自定义尺寸…")
        }
    }

    var detail: String {
        switch self {
        case .nxtHyper260: return CWL("小牛 iOS 默认尺寸 · 默认 60 FPS / 6 Mbps（已选动态时保留） · 800×260 已实车出图")
        case .nxtHyper336: return CWL("官方 Wi-Fi 默认尺寸 · 默认 60 FPS / 6 Mbps（已选动态时保留） · 未实车验证")
        case .niuOS800x480: return CWL("小牛 NX 风速 Pro 2026 5 寸 · 默认 60 FPS / 6 Mbps · 车型预设使用时间戳＋倒计数＋CRC16 · 未实车出图")
        case .niuOS480x192: return CWL("480×272 仪表的视频尺寸 · CarPlay 源 960×384 · 默认 60 FPS / 6 Mbps（已选动态时保留） · 未实车验证")
        case .niuOS1024x600: return CWL("大屏仪表 · 默认 60 FPS / 6 Mbps（已选动态时保留） · 未实车验证")
        case .fxPro2025: return CWL("手机热点 · 800×480 · 10 FPS / 源 30 / 1 Mbps · 独立发送 SPS/PPS · 未实车验证")
        case .nxPro2025: return CWL("仪表 Wi-Fi · 800×480 · 20 FPS / 源 30 / 2 Mbps · High 2.2 · 独立发送 SPS/PPS · 未实车验证")
        case .nxtMaster2025: return CWL("建议 800×336（可改） · U3 参考：15 FPS / 源 30 / 1 Mbps / 时间戳＋倒计数 / 严格启动 / 心跳 3 秒 / 超时 10 秒 · 未实车验证")
        case .u3All2026: return CWL("建议 480×192（可改） · 15 FPS / 源 30 / 1 Mbps / 时间戳＋倒计数 / 严格启动 / 心跳 3 秒 / 超时 10 秒 · 未实车验证")
        case .custom: return CWL("自定义尺寸；边距、关键帧、SPS 等级、分片格式和校验可单独调整")
        }
    }

    /// 按画面尺寸分别保存边距。
    func viewAreaVariant(resolution: NiuResolution) -> String? {
        "\(resolution.width)x\(resolution.height)"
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

    /// `nil` 表示尚未检查；两者都存在才算 complete。
    static func pairStatus(for match: NiuBluetoothServiceMatch,
                          characteristicUUIDs: [String]?) -> NiuBluetoothCharacteristicPairStatus {
        guard let characteristicUUIDs else { return .notChecked }
        let found = Set(characteristicUUIDs.map { $0.lowercased() })
        return match.characteristicUUIDs.allSatisfy { found.contains($0.lowercased()) } ? .complete : .missing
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
        case .nxtHyper260, .nxtHyper336, .niuOS800x480, .niuOS480x192, .niuOS1024x600:
            return NiuPresetVideoDefaults(frameRate: 60, bitrateMbps: 6)
        case .nxPro2025, .fxPro2025, .nxtMaster2025, .u3All2026, .custom:
            return nil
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
    /// NXT Ultra和 U3 按 U3 参考：15 FPS、源 30、固定 1 Mbps、1 秒 GOP、时间戳＋倒计数、
    /// 严格导航启动确认、心跳 3 秒、超时 10 秒、回包日志关闭。用户可逐项覆盖。
    var modelTransportDefaults: NiuModelTransportDefaults? {
        if self == .fxPro2025 {
            return NiuModelTransportDefaults(frameRate: 10, sourceFrameRate: 30, bitrateMbps: 1,
                                             keyframeIntervalSeconds: 1, format: .timestampCountdown,
                                             strictStart: true, periodicHeartbeat: true,
                                             heartbeatIntervalSeconds: 3, heartbeatTimeoutSeconds: 15,
                                             responseLogging: true)
        }
        if self == .nxPro2025 {
            return NiuModelTransportDefaults(frameRate: 20, sourceFrameRate: 30, bitrateMbps: 2,
                                             keyframeIntervalSeconds: 1, format: .timestampCountdown,
                                             strictStart: false, periodicHeartbeat: true,
                                             heartbeatIntervalSeconds: 3, heartbeatTimeoutSeconds: 0,
                                             responseLogging: true)
        }
        guard isExperimentalModel else { return nil }
        return NiuModelTransportDefaults(frameRate: 15, sourceFrameRate: 30, bitrateMbps: 1,
                                         keyframeIntervalSeconds: 1, format: .timestampCountdown,
                                         strictStart: true, periodicHeartbeat: true,
                                         heartbeatIntervalSeconds: 3, heartbeatTimeoutSeconds: 10,
                                         responseLogging: false)
    }

    /// 旧车型、官方尺寸和自定义尺寸的保守互通默认：保留旧握手，不启用心跳/超时/回包日志。
    /// 从试配车型切回时用它复位，避免旧仪表在严格模式下一直等不到 ACK。
    static let legacyTransportDefaults = NiuModelTransportDefaults(
        frameRate: 60, sourceFrameRate: 60, bitrateMbps: 6, keyframeIntervalSeconds: 1,
        format: .countdown, strictStart: false, periodicHeartbeat: false,
        heartbeatIntervalSeconds: 3, heartbeatTimeoutSeconds: 0, responseLogging: false)
}

/// 关键帧（IDR）与静止画面补帧间隔。所有预设默认 1 秒。
enum NiuKeyframeInterval: Int, CaseIterable, Sendable {
    case second1 = 1
    case second2 = 2

    var title: String {
        switch self {
        case .second1: return CWL("1 秒（默认）")
        case .second2: return CWL("2 秒（更省码率）")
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
enum NiuHeartbeatInterval: Int, CaseIterable, Sendable {
    case second1 = 1
    case second2 = 2
    case second3 = 3
    case second5 = 5

    var title: String {
        self == .second3 ? CWL("3 秒（默认）") : "\(rawValue) 秒"
    }
    var seconds: TimeInterval { TimeInterval(rawValue) }
}

/// 心跳超时检测；关闭时不做超时断开。10 秒是 2026 U3 试配默认。
enum NiuHeartbeatTimeout: Int, CaseIterable, Sendable {
    case off = 0
    case second10 = 10
    case second15 = 15
    case second30 = 30

    var title: String {
        self == .off ? CWL("关闭（默认）") : "\(rawValue) 秒"
    }
    var seconds: TimeInterval { TimeInterval(rawValue) }
}

/// 仪表互通的五个独立存档项。与分辨率、帧率、分片格式等互不影响；
/// 旧用户默认全部关闭（心跳间隔仍保存默认 3 秒）。
struct NiuTransportSettings: Equatable, Sendable {
    var strictStart = false
    var periodicHeartbeat = false
    var heartbeatInterval: NiuHeartbeatInterval = .second3
    var heartbeatTimeout: NiuHeartbeatTimeout = .off
    var responseLogging = false
    /// 独立兼容策略：默认关闭，不改变周期心跳/间隔/超时；开启后覆盖为写空闲 3 秒心跳 + 读空闲 10 秒有效回应超时。
    var idleHeartbeatCompat = false

    static let strictStartKey = "niuVideo.strictStart"
    static let periodicHeartbeatKey = "niuVideo.periodicHeartbeat"
    static let heartbeatIntervalKey = "niuVideo.heartbeatInterval"
    static let heartbeatTimeoutKey = "niuVideo.heartbeatTimeout"
    static let responseLoggingKey = "niuVideo.responseLogging"
    static let idleHeartbeatCompatKey = "niuVideo.idleHeartbeatCompat"
    static let keys = [strictStartKey, periodicHeartbeatKey, heartbeatIntervalKey,
                       heartbeatTimeoutKey, responseLoggingKey, idleHeartbeatCompatKey]
    /// NX Pro 旧存档一次性迁移标记；不属于互通开关本身，单独存档。
    static let nxProDefaultsMigrationKey = "niuVideo.nxProTransportDefaults.v5"
    /// v7: NX Pro 恢复时间戳＋倒计数（独立 SPS/PPS），countdown 标准格式实车黑屏。
    static let nxProFormatMigrationKey = "niuVideo.nxProFormatDefaults.v7"
    /// v8: 无条件一次性迁移到 NX Pro 预设 + SPS 2.2（v7 日志存档是 1280×520/60FPS，迁移未触发）。
    static let nxProV8MigrationKey = "niuVideo.nxProDefaults.v8"

    /// NX Pro 2025 预设互通默认：关严格启动确认、开 3 秒周期心跳、关超时、开回包日志。
    /// 旧版预设默认（严格开/心跳关/回包关）已存档的用户靠一次性迁移套用；
    /// 迁移后用户再手动改动不会被覆盖。
    mutating func applyNXProDefaults() {
        strictStart = false
        periodicHeartbeat = true
        heartbeatInterval = .second3
        heartbeatTimeout = .off
        responseLogging = true
        idleHeartbeatCompat = false
    }

    static func load(defaults: UserDefaults = .standard) -> NiuTransportSettings {
        var settings = NiuTransportSettings()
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
        return settings
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(strictStart, forKey: Self.strictStartKey)
        defaults.set(periodicHeartbeat, forKey: Self.periodicHeartbeatKey)
        defaults.set(heartbeatInterval.rawValue, forKey: Self.heartbeatIntervalKey)
        defaults.set(heartbeatTimeout.rawValue, forKey: Self.heartbeatTimeoutKey)
        defaults.set(responseLogging, forKey: Self.responseLoggingKey)
        defaults.set(idleHeartbeatCompat, forKey: Self.idleHeartbeatCompatKey)
    }

    /// 只有要求直连 P2P 的车型（如 NX 风速 Pro 2026）在直连会话中套用
    /// 严格启动并临时关闭主动心跳；普通车型的直连会话保持用户设置。
    static func usesNXDirectP2PProfile(for linkMode: NiuWifiLinkMode,
                                       model: NiuModelIdentity?) -> Bool {
        linkMode == .wifiDirectP2P && model?.requiresDirectP2P == true
    }

    /// 纯值适配：返回会话临时副本，不修改调用者保存的原始设置。
    func adapted(for linkMode: NiuWifiLinkMode,
                 model: NiuModelIdentity?) -> NiuTransportSettings {
        guard Self.usesNXDirectP2PProfile(for: linkMode, model: model) else { return self }
        var copy = self
        copy.strictStart = true
        copy.periodicHeartbeat = false
        copy.idleHeartbeatCompat = false
        return copy
    }
}

/// 仪表回包的纯解码结果。只描述帧本身；不读写 socket、不读系统时间。
enum NiuResponseFrameKind: Equatable, Sendable {
    /// 06 07、序号 0、有效 CRC、payload 恰好 1 字节且为 0：导航启动成功。
    case startAcknowledged
    /// 06 07、序号 0、payload 恰好 1 字节但状态非 0：仪表拒绝。
    case refusal(status: UInt8)
    /// 06 09 心跳；只接受总长 14 字节、序号 0 的简化回包（校验可能沿用请求值）。
    case heartbeat
    /// 05 09、序号 0、payload 00 00 00 01：仪表回显握手（只用于存活性，不是 ACK）。
    case handshakeEcho
    case ignored(type: UInt8, subtype: UInt8)
    case malformedShape
    case invalidChecksum(type: UInt8, subtype: UInt8)

    var isStartAcknowledged: Bool { self == .startAcknowledged }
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
        var parts = [String(format: "回包 %02X/%02X seq %02X", Int(type), Int(subtype), Int(sequence)),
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

    static func decode(_ frame: Data) -> NiuResponseFrameKind {
        let bytes = [UInt8](frame)
        guard bytes.count >= 10, bytes[0] == 0x5a, bytes[1] == 0xa5 else { return .malformedShape }
        let declared = Int(bytes[2]) << 8 | Int(bytes[3])
        guard declared == bytes.count - 4, declared >= 6 else { return .malformedShape }
        guard bytes[bytes.count - 1] == 0x96 else { return .malformedShape }
        let type = bytes[4], subtype = bytes[5], sequence = bytes[6]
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
        case (0x06, 0x07) where sequence == 0:
            guard payloadEnd - 7 == 1 else { return .malformedShape }
            let status = bytes[7]
            return status == 0 ? .startAcknowledged : .refusal(status: status)
        case (0x06, 0x09):
            // 14 字节、序号 0 的心跳已在上面处理；其他形状即使 CRC 有效也不算心跳。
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
        let status: UInt8? = bytes[4] == 0x06 && bytes[5] == 0x07 && bytes.count - 3 - 7 == 1 ? bytes[7] : nil
        return NiuResponseFrameMetadata(type: bytes[4], subtype: bytes[5], sequence: bytes[6],
                                        payloadLength: bytes.count - 3 - 7,
                                        totalLength: bytes.count,
                                        checksumValid: checksum == NiuPacketBuilder.crc16(frame.prefix(checksumOffset)),
                                        status: status)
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

    /// 只接受严格的 06/07 结果；必须在确认窗口内收到，且第一次成功/拒绝后不再改变。
    /// 其他回包、CRC 错误、迟到的 ACK 和未知负载都不改变状态。
    mutating func record(_ response: NiuResponseFrameKind, at now: TimeInterval) {
        guard !cancelled, !acknowledged, refusedStatus == nil else { return }
        guard let begunAt, now >= begunAt,
              now - begunAt < NiuResponseFrameDecoder.acknowledgementDeadline else { return }
        switch response {
        case .startAcknowledged: acknowledged = true
        case .refusal(let status): refusedStatus = status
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
        CWL("仪表拒绝导航启动（状态 {1}），已停止自动重试；若提示通道占用，请先停止其它投屏或蓝牙连接，再手动重试。",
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
                     mergeEnabled: Bool) -> Plan {
        let fx = isSupported(model: model)
        let merge = fx && mergeEnabled
        let separate = (model == .nxPro2025 || fx) && format == .timestampCountdown && !merge
        let deduplicate = fx && !mergeEnabled && format == .timestampCountdown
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

/// FX Pro 黑屏恢复的有界状态机：每次会话最多一次补关键帧（带 SPS/PPS）+ 一次深度重连。
/// 只由用户点击推进，不自动续传；停止/换车后随会话丢弃。
enum NiuBlackScreenRecoveryDecision: Equatable, Sendable {
    case softKeyframe
    case deepReconnect
    case rejected(String)
}

struct NiuBlackScreenRecoveryStatus: Equatable, Sendable {
    let available: Bool
    let message: String
    let lastFailure: String?
}

/// Per-connection/user-session evidence for the NIU TCP output. TCP connect,
/// first frame write, valid response and screen confirmation stay separate;
/// screen confirmation is always unknown because the protocol gives no proof.
struct NiuOutputRuntimeStatus: Equatable, Sendable {
    let connectedAt: TimeInterval?
    let tcpConnected: Bool
    let firstFrameWritten: Bool
    let lastValidResponseAt: TimeInterval?
    let recoveryAvailable: Bool
    let recoveryMessage: String
    let recoveryLastFailure: String?
    let heartbeatSummary: String

    /// No instrument display acknowledgement exists; never report screen success.
    var displayConfirmed: Bool { false }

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
        parts.append(recoveryMessage)
        if let failure = recoveryLastFailure, !failure.isEmpty {
            parts.append(CWL("上次恢复失败：{1}", [failure]))
        }
        return parts.joined(separator: " · ")
    }
}

struct NiuBlackScreenRecoveryState: Equatable, Sendable {
    private(set) var stage = 0
    private(set) var lastActionAt: TimeInterval?
    private(set) var lastFailure: String?
    static let minimumSpacing: TimeInterval = 2

    mutating func reset() {
        stage = 0
        lastActionAt = nil
        lastFailure = nil
    }

    mutating func noteFailure(_ message: String) {
        lastFailure = message
    }

    func status(at now: TimeInterval, running: Bool, isFXPro: Bool) -> NiuBlackScreenRecoveryStatus {
        guard isFXPro else {
            return NiuBlackScreenRecoveryStatus(available: false,
                message: CWL("黑屏恢复仅用于小牛 FX Pro 2025。"), lastFailure: lastFailure)
        }
        guard running else {
            return NiuBlackScreenRecoveryStatus(available: false,
                message: CWL("投屏未运行，无法执行黑屏恢复。"), lastFailure: lastFailure)
        }
        if let last = lastActionAt, now >= last, now - last < Self.minimumSpacing {
            let remaining = max(0, Self.minimumSpacing - (now - last))
            return NiuBlackScreenRecoveryStatus(available: false,
                message: CWL("恢复冷却中，约 {1} 秒后再试。", [String(format: "%.1f", remaining)]),
                lastFailure: lastFailure)
        }
        switch stage {
        case 0:
            return NiuBlackScreenRecoveryStatus(available: true,
                message: CWL("可用：先补关键帧带 SPS/PPS（不重连 TCP）"), lastFailure: lastFailure)
        case 1:
            return NiuBlackScreenRecoveryStatus(available: true,
                message: CWL("可用：再执行一次有界深度重连"), lastFailure: lastFailure)
        default:
            return NiuBlackScreenRecoveryStatus(available: false,
                message: CWL("本次会话已完成有界恢复；仍黑屏请停止投屏后重新开始。"), lastFailure: lastFailure)
        }
    }

    mutating func request(at now: TimeInterval, running: Bool, isFXPro: Bool) -> NiuBlackScreenRecoveryDecision {
        let current = status(at: now, running: running, isFXPro: isFXPro)
        guard current.available else {
            lastFailure = current.message
            return .rejected(current.message)
        }
        lastFailure = nil
        switch stage {
        case 0:
            stage = 1; lastActionAt = now
            return .softKeyframe
        case 1:
            stage = 2; lastActionAt = now
            return .deepReconnect
        default:
            let message = CWL("本次会话已完成有界恢复，仍黑屏请停止投屏后重新开始。")
            lastFailure = message
            return .rejected(message)
        }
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
}

struct NiuBleSnapshot: Equatable, Sendable {
    var fields: [String: Int]
    var adaptive: Bool
    var adaptiveTransfer: Bool
    var autoReconnect: Bool
    var skipSame: Bool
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
        let snapshot = NiuWifiSnapshot(
            width: width, height: height, frameRate: frameRate, quality: quality,
            bitrateLimit: bitrateLimit, sourceFrameRate: sourceFrameRate,
            fragmentedWrite: fragmentedWrite, fragmentDelayMs: fragmentDelayMs,
            autoRefresh: autoRefresh, refreshAfterMotion: refreshAfterMotion,
            keyframeInterval: keyframeInterval, spsLevel: spsLevel,
            format: format, checksum: checksum,
            strictStart: strictStart, periodicHeartbeat: periodicHeartbeat,
            heartbeatInterval: heartbeatInterval, heartbeatTimeout: heartbeatTimeout,
            responseLogging: responseLogging, idleHeartbeatCompat: idleHeartbeatCompat)
        guard validateWifi(snapshot) else { throw NiuSnapshotError.outOfRange }
        return snapshot
    }

    static func encodeBle(_ snapshot: NiuBleSnapshot, model: String,
                          deviceScope: String? = nil) -> Data? {
        guard validateBle(snapshot) else { return nil }
        var payload: [String: Any] = [
            "v": version, "kind": "ble", "model": model,
            "fields": snapshot.fields,
            "adaptive": snapshot.adaptive, "adaptiveTransfer": snapshot.adaptiveTransfer,
            "autoReconnect": snapshot.autoReconnect, "skipSame": snapshot.skipSame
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
              let autoReconnect = bool(object["autoReconnect"]),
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
                                      adaptiveTransfer: adaptiveTransfer,
                                      autoReconnect: autoReconnect, skipSame: skipSame)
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
              [1, 2].contains(s.keyframeInterval),
              [0, 22, 30, 31, 32, 40, 42].contains(s.spsLevel),
              (0...2).contains(s.format),
              (0...1).contains(s.checksum),
              [1, 2, 3, 5].contains(s.heartbeatInterval),
              [0, 10, 15, 30].contains(s.heartbeatTimeout),
              (0...1000).contains(s.fragmentDelayMs) else { return false }
        return true
    }

    static func validateBle(_ s: NiuBleSnapshot) -> Bool {
        guard Set(s.fields.keys) == Set(bleFieldRanges.keys) else { return false }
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

/// 周期心跳与超时检测的纯状态；每个连接重置。时间由调用方注入。
struct NiuHeartbeatState: Equatable, Sendable {
    static let idleWriteInterval: TimeInterval = 3
    static let idleReadTimeout: TimeInterval = 10

    var isEnabled: Bool
    var interval: TimeInterval
    var timeout: TimeInterval
    var idleHeartbeatCompat: Bool

    private(set) var startedAt: TimeInterval?
    /// 只记录有效心跳或成功的 06/07 ACK（以及握手回显）；无效帧与自己写入绝不刷新。
    private(set) var lastValidResponseAt: TimeInterval?
    /// 仅当前连接的成功写入（视频/控制/心跳）更新时间；重连重置。
    private(set) var lastSuccessfulWriteAt: TimeInterval?
    private(set) var nextBeatAt: TimeInterval?

    init(isEnabled: Bool = false, interval: TimeInterval = 3, timeout: TimeInterval = 0,
         idleHeartbeatCompat: Bool = false) {
        self.isEnabled = isEnabled
        self.interval = max(0, interval)
        self.timeout = max(0, timeout)
        self.idleHeartbeatCompat = idleHeartbeatCompat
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
            return now - lastWrite > Self.idleWriteInterval
        }
        guard interval > 0, let due = nextBeatAt, now >= due else { return false }
        nextBeatAt = now + interval
        return true
    }

    /// 超时从最近一次有效回包或连接建立时开始计。
    /// 仅总开关与空闲兼容同时开启时覆盖为严格超过 10 秒；否则保持原独立读超时。
    func isTimedOut(at now: TimeInterval) -> Bool {
        guard let startedAt else { return false }
        if usesIdleCompatibility {
            let base = lastValidResponseAt ?? startedAt
            guard now >= base else { return false }
            return now - base > Self.idleReadTimeout
        }
        guard timeout > 0 else { return false }
        let base = lastValidResponseAt ?? startedAt
        return now - base >= timeout
    }

    /// 时间被回拨或尚未启动时不会误判超时。
    var hasStarted: Bool { startedAt != nil }
}

// MARK: - 小牛 Wi-Fi 投屏连接方式

/// A route suggestion alone must never replace a manually selected instrument.
struct NiuProjectionRecommendation: Equatable {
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
        if direct && wifi == false {
            return Self(title: CWL("手动选择"), guidance: CWL("直连和 Wi-Fi 导航配置不一致，请核对实际仪表。"), preset: nil)
        }
        if wifi != true && !direct {
            if flags["bluetooth_pic_navigation"] == true {
                return Self(title: CWL("蓝牙图片投屏（实验）"),
                            guidance: CWL("建议先在蓝牙投屏页做静态图片测试，实车出图仍需验证。"), preset: nil)
            }
            let reason = flags["bluetooth_navigation"] == true
                ? CWL("蓝牙导航提示不能确认图片投屏能力，请核对实际仪表。")
                : CWL("缺少明确的投屏方式，请按实际仪表选择车型预设。")
            return Self(title: CWL("手动选择"), guidance: reason, preset: nil)
        }
        let title = direct ? CWL("Wi-Fi 直连（P2P）") : CWL("仪表 Wi-Fi")
        guard let candidate = matchModel(label) else {
            return Self(title: title, guidance: CWL("未匹配到车型，请保留或手动选择仪表预设。"), preset: nil)
        }
        guard wifi == true else {
            return Self(title: title, guidance: CWL("Wi-Fi 导航能力待确认，请手动选择预设。"), preset: nil)
        }
        guard (candidate.modelIdentity?.requiresDirectP2P == true) == direct else {
            return Self(title: direct ? title : CWL("手动选择"),
                        guidance: CWL("直连配置与车型预设不一致，请手动选择。"), preset: nil)
        }
        if let panel, panel != candidate.resolution?.title {
            return Self(title: title, guidance: CWL("云端分辨率与预设不同，请按实际仪表手动选择。"), preset: nil)
        }
        if !direct, flags["sup_conf_network"] == true {
            return Self(title: CWL("已配置网络"),
                        guidance: CWL("手机和仪表可共用 Wi-Fi。授权后可尝试车辆配网，已有连接可直接查找仪表 IP。"),
                        preset: candidate, preferredMode: .joinedNetwork)
        }
        if candidate == .fxPro2025 {
            return Self(title: CWL("手机热点（试配）"),
                        guidance: CWL("开启手机热点，授权后尝试车辆 Wi-Fi 配网。请勿同时启动两路投屏。"), preset: candidate)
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
            ("NX(2026款?风速PRO|风速PRO2026款?)", .niuOS800x480),
            ("FX(2025款?)?(顶配版|PRO)(2025款?)?", .fxPro2025),
            ("NX(2025款?PRO|PRO2025款?)", .nxPro2025),
            ("NXT(2024款?)?HYPER(2024款?)?", .nxtHyper260),
            ("NXT(2025款?)?(ULTRA|大师版?)(2025款?)?", .nxtMaster2025),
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
    case wifiDirectP2P = 3

    var title: String {
        switch self {
        case .instrumentWiFi: return CWL("仪表 Wi-Fi（原有）")
        case .phoneHotspot: return CWL("手机热点")
        case .joinedNetwork: return CWL("已配置网络")
        case .wifiDirectP2P: return CWL("Wi-Fi 直连（P2P）")
        }
    }

    /// 分段控件上的短标题。
    var shortTitle: String {
        switch self {
        case .instrumentWiFi: return CWL("仪表 Wi-Fi")
        case .phoneHotspot: return CWL("手机热点")
        case .joinedNetwork: return CWL("已配置网络")
        case .wifiDirectP2P: return CWL("直连 P2P")
        }
    }

    /// iOS 没有创建 Wi-Fi Direct/P2P 群组的公开 API；在系统设置手动加入仪表直连网络后可使用。
    var isSupportedOnIOS: Bool { true }

    /// 只有原有模式保留「留空使用网关」的旧回退；P2P 在无手动/本次读取地址时使用固定 192.168.1.1，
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
            return CWL("仪表 Wi-Fi 首次连接请扫码或手填热点预设。在「车辆 Wi-Fi 配网」确认后，App 会尝试连接已选蓝牙并授权，请求仪表开启热点。加入仪表 Wi-Fi 后，IP 留空时尝试当前网关。")
        case .phoneHotspot:
            return CWL("iOS 不能自动开启个人热点，请在系统设置中手动开启。可先在「车辆 Wi-Fi 配网」填写热点名称和密码。确认后，App 会尝试连接已选蓝牙并授权，向支持配网的空闲车辆发送资料。IP 留空时尝试读取车端地址或自动发现，手填优先。未检测到本机热点接口时会停止。")
        case .joinedNetwork:
            return CWL("手机先加入目标 Wi-Fi。在「车辆 Wi-Fi 配网」选择手机预设或手填。确认后，App 会尝试连接已选蓝牙并授权，让支持配网的空闲车辆加入网络。可查询车端当前状态，IP 留空时尝试读取车端地址或自动发现，手填优先。")
        case .wifiDirectP2P:
            return CWL("仪表是 Wi-Fi Direct（P2P）主设备，视频走 11119。iOS 不创建 P2P 群组。若仪表已开放兼容的 Wi-Fi 网络，可绑定预设请求加入，或在系统设置手动连接。仪表 IP 留空时默认使用 192.168.1.1。NX 风速 Pro 2026 直连时使用严格启动、时间戳＋倒计数和 CRC16。")
        }
    }
}

/// A binding only references a Wi-Fi preset. Secrets stay in the existing credential store.
enum NiuWiFiJoin {
    private static func key(_ mode: NiuWifiLinkMode) -> String { "niu.joinSSID.\(mode.rawValue)" }

    static func name(_ mode: NiuWifiLinkMode, defaults: UserDefaults = .standard) -> String? {
        guard mode != .phoneHotspot else { return nil }
        return defaults.string(forKey: key(mode))
    }

    static func bind(_ ssid: String?, to mode: NiuWifiLinkMode, defaults: UserDefaults = .standard) {
        guard mode != .phoneHotspot else { return }
        if let ssid, (1...32).contains(ssid.utf8.count) {
            defaults.set(ssid, forKey: key(mode))
        } else {
            defaults.removeObject(forKey: key(mode))
        }
    }

    static func forget(_ ssid: String, defaults: UserDefaults = .standard) {
        for mode in NiuWifiLinkMode.allCases where name(mode, defaults: defaults) == ssid {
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

    /// `allowEmpty` 只用于原有仪表 Wi-Fi 模式：留空表示沿用旧网关回退。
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
                        transient: String?) -> NiuResolvedLinkTarget? {
        let manual = manual.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty { return NiuResolvedLinkTarget(value: manual, usesP2PFallback: false) }
        let transient = transient?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !transient.isEmpty { return NiuResolvedLinkTarget(value: transient, usesP2PFallback: false) }
        guard mode == .wifiDirectP2P else { return nil }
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
                return CWL("手机热点：系统未暴露热点接口的 IPv4。请先在系统设置开启「个人热点」，让仪表加入该热点后再启动；不会改用仪表 Wi-Fi。")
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
                return CWL("手机热点：仪表 {2} 与本机热点地址（{3}）不在同一网段。请确认仪表已加入该热点，或改用已配置网络。",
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

    static func select(_ candidates: [NiuLocalLinkCandidate],
                       for mode: NiuWifiLinkMode,
                       target: String) -> NiuLocalAddressSelection {
        let all = eligibleCandidates(candidates)
        let eligible = all.filter { role(forInterface: $0.interface) == mode.localLinkRole }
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

enum NiuDiscoveredDashboard {
    static func agrees(_ ip: String?, services: Set<String>) -> Bool {
        guard let ip else { return false }
        return services.count == 1 && services.contains(ip)
    }

    static func link(for ip: String, mode: NiuWifiLinkMode, candidates: [NiuLocalLinkCandidate]) -> NiuLocalLinkCandidate? {
        guard mode == .phoneHotspot || mode == .joinedNetwork, NiuIPv4.isValid(ip),
              let octets = NiuIPv4.octets(ip), !candidates.contains(where: { $0.address == ip }) else { return nil }
        let matches = NiuLocalLinkPolicy.eligibleCandidates(candidates).filter {
            NiuLocalLinkPolicy.role(forInterface: $0.interface) == mode.localLinkRole &&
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

/// 保存的连接方式与每种方式各自的目标 IPv4。
///
/// 原有「仪表 Wi-Fi」沿用已有键 `niuAddress`，切换其他方式不会写入该键，
/// 因此升级后已保存的仪表地址不会被覆盖。
struct NiuWifiLinkSettings: Equatable, Sendable {
    static let modeKey = "niuVideo.link.mode"
    /// 原有键；只能由「仪表 Wi-Fi」方式写入。
    static let dashboardTargetKey = "niuAddress"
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

    init(mode: NiuWifiLinkMode = .instrumentWiFi,
         targets: [NiuWifiLinkMode: String] = [:]) {
        self.mode = mode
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
        self.mode = mode
    }

    static func load(defaults: UserDefaults = .standard) -> NiuWifiLinkSettings {
        let raw = (defaults.object(forKey: modeKey) as? NSNumber)?.intValue
        let mode = raw.flatMap(NiuWifiLinkMode.init(rawValue:)) ?? .instrumentWiFi
        var settings = NiuWifiLinkSettings(mode: mode)
        for linkMode in NiuWifiLinkMode.allCases {
            if let stored = defaults.string(forKey: targetKey(for: linkMode)) {
                settings.setTarget(stored, for: linkMode)
            }
        }
        return settings
    }

    func saveMode(defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: Self.modeKey)
    }

    /// 只写该方式自己的键；跨方式切换时不会互相覆盖。
    func saveTarget(for mode: NiuWifiLinkMode, defaults: UserDefaults = .standard) {
        defaults.set(target(for: mode), forKey: Self.targetKey(for: mode))
    }

    func save(defaults: UserDefaults = .standard) {
        saveMode(defaults: defaults)
        saveTarget(for: mode, defaults: defaults)
    }

    /// 手动地址 > 本次读取地址 > P2P 固定回退；其他方式留空返回 nil。
    func resolution(for mode: NiuWifiLinkMode,
                    transient: String? = nil) -> NiuResolvedLinkTarget? {
        NiuLinkTargetResolver.resolve(mode: mode, manual: target(for: mode), transient: transient)
    }

    func validation(for mode: NiuWifiLinkMode,
                    transient: String? = nil) -> NiuWifiTargetValidation {
        guard let resolved = resolution(for: mode, transient: transient) else {
            return mode.requiresExplicitTarget ? .missing : .optionalAndEmpty
        }
        if let issue = NiuIPv4.issue(resolved.value, allowEmpty: false) {
            return .invalid(issue)
        }
        return .valid(resolved.value)
    }

    /// 原有模式留空时回退调用方提供的网关；其他方式返回 nil，由调用方明确失败。
    func resolvedTarget(for mode: NiuWifiLinkMode, gateway: String?) -> String? {
        switch validation(for: mode) {
        case .valid(let value): return value
        case .optionalAndEmpty: return gateway
        case .missing, .invalid: return nil
        }
    }
}

enum NiuWifiTargetValidation: Equatable, Sendable {
    case valid(String)
    /// 原有仪表 Wi-Fi 模式允许留空，由旧逻辑尝试当前网关。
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

    init(serverIPv4: String?, hotspotState: NiuHotspotState, tcpReady: Bool) {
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
        case (.phoneHotspot, .reusing), (.joinedNetwork, .reusing):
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
    case hotspot, tcp
    var budget: TimeInterval { self == .tcp ? 15 : 20 }
    func delay(first: Bool) -> TimeInterval {
        self == .tcp ? (first ? 2 : 0.5) : 1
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
    let generation: UInt32
    private(set) var submitted = false
    private(set) var acknowledged = false
    /// Only explicit acceptance/reuse approves an automatic start; observing and
    /// unknown status codes merely acknowledge the reply for read-only polling.
    private(set) var startApproved = false
    private(set) var startClaimed = false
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
        startApproved = decision.mayAutoStartAfterReady
        return true
    }

    /// One-shot launch claim; only an explicitly approved reply qualifies and
    /// duplicate callbacks or delayed completions cannot start twice.
    func claimStart() -> Bool {
        guard acknowledged, startApproved, !startClaimed else { return false }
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
            return CWL("尚未登录小牛账户或未选择车辆。请先打开「设置 › 小牛账户登录」选择车辆，再返回配网；不会连接蓝牙或发送密码。")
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

/// Declared vehicle capabilities stay separate from verified session capability.
enum NiuProvisioningCapabilityPolicy {
    static func modeSupported(mode: NiuWifiLinkMode,
                              flags: [String: Bool],
                              sessionProtocolVersion: Int,
                              credentialProtocolVersion: Int) -> Bool {
        guard [20, 21].contains(sessionProtocolVersion),
              credentialProtocolVersion == sessionProtocolVersion else { return false }
        let configured = flags["sup_conf_network"]
        switch mode {
        case .wifiDirectP2P:
            return false
        case .phoneHotspot:
            // false still allows the manual phone-hotspot route; nil/unknown stays
            // unverified because it selects an unconfirmed protocol branch.
            return flags["wifi_navigation"] == true && configured != nil
        case .joinedNetwork:
            return flags["wifi_navigation"] == true && configured == true
        case .instrumentWiFi:
            return flags["wifi_navigation"] == true && configured != nil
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
                         imageChannelReady: Bool?) -> NiuCurrentDeviceCapabilityDiagnostic {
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
                protocolVersion = CWL("协议：会话 v\(session)（与账户声明 v\(credential) 不一致）")
            } else {
                protocolVersion = CWL("协议：会话已验证 v\(session)")
            }
        } else if let credential = credentialProtocolVersion, credential > 0 {
            protocolVersion = CWL("协议：账户声明 v\(credential)（会话未验证）")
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
                        credentialProtocolVersion: credentialProtocolVersion ?? 0)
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
                         detail: String = "已取消") {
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
                                        detail: String = "手机已写入首帧，实车画面待确认") {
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
                return "\(entry.stage.title) 完成 \(elapsed)ms"
            case .inProgress:
                return "\(entry.stage.title) 进行中 \(elapsed)ms"
            case .pending(let detail):
                return "\(entry.stage.title) 待确认" + (detail.isEmpty ? "" : "（\(detail)）") + " \(elapsed)ms"
            case .failed(let detail):
                return "\(entry.stage.title) 失败" + (detail.isEmpty ? "" : "（\(detail)）") + " \(elapsed)ms"
            case .cancelled(let detail):
                return "\(entry.stage.title) 取消" + (detail.isEmpty ? "" : "（\(detail)）") + " \(elapsed)ms"
            }
        }
        var line = CWL("Wi-Fi诊断（\(mode.title)）· 总耗时 \(total)ms")
        if !parts.isEmpty { line += " · " + parts.joined(separator: " → ") }
        if wasCancelled {
            line += " · 已取消"
        }
        if let failureStage {
            line += " · " + (wasCancelled ? CWL("取消位置：") : CWL("失败位置：")) + failureStage.title
        } else if entries.contains(where: { $0.stage == .firstFrame }) {
            line += " · 实车画面待确认"
        } else if endedAt == nil {
            line += " · 进行中"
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
                credentialProtocolVersion: context.credentialProtocolVersion) else {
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
                                capabilitySupported: Bool = true) -> Bool {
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
            blockReason = .capabilityUnknown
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

    func markWaitingForNetwork() {
        guard isActive, state == .ready else { return }
        state = .waitingForNetwork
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
                                   sessionMatches: Bool) -> NiuProvisioningStartResult {
        guard active else { return .failure(.inactiveUI) }
        guard mode == .phoneHotspot || mode == .joinedNetwork else { return .failure(.wrongMode) }
        guard sessionMatches, providerReady, expectedGeneration > 0,
              generation == expectedGeneration else { return .failure(.sessionChanged) }
        guard decision.mayAutoStartAfterReady else {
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
        let eligible = NiuLocalLinkPolicy.eligibleCandidates(candidates).filter {
            NiuLocalLinkPolicy.role(forInterface: $0.interface) == mode.localLinkRole
        }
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
                  NiuLocalLinkPolicy.role(forInterface: local.interface) == mode.localLinkRole,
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
                                sessionMatches: Bool) -> NiuProvisioningStartResult {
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
        guard let joined = joinedSSID, !joined.isEmpty else { return .failure(.notJoined) }
        guard joined.utf8.elementsEqual(bound.utf8) else { return .failure(.stalePreset) }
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
        guard info.hotspotState == .connected else {
            return .rejected(.notConnected(info.hotspotState))
        }
        guard info.tcpReady else { return .rejected(.tcpNotReady) }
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
        case .invalidLength(let count): return "投影状态字段长度 \(count) 无效（应为 40）"
        case .invalidPrefix: return "投影状态字段前缀不是 NW"
        case .malformedTagSequence: return "投影状态字段标签长度越界"
        case .duplicateTag(let tag): return "投影状态字段重复标签 \(tag)"
        case .unknownTag(let tag): return "投影状态字段未知标签 \(tag)"
        case .missingRequiredField: return "投影状态字段缺少地址、TCP 或热点状态"
        case .nonzeroPadding: return "投影状态字段填充区非零"
        case .invalidAddress: return "投影状态字段地址无效"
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
    let tcpStatusRaw: UInt8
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
    /// checks. An incomplete report can revoke an address, never supply one.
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

    private static func parse(_ data: Data) -> Result<ParsedStatus, NiuProjectionStatusDecodeError> {
        let bytes = [UInt8](data)
        guard bytes.count == fieldLength else { return .failure(.invalidLength(bytes.count)) }
        guard bytes[0] == 0x4E, bytes[1] == 0x57, bytes[2] == 0 else { return .failure(.invalidPrefix) }

        var index = 3
        var address: [UInt8]?
        var tcpStatus: UInt8?
        var hotspotStatus: UInt8?
        var seen = Set<Int>()
        var ignoredFieldCount = 0

        while index < fieldLength {
            let tag = Int(bytes[index])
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
                       onProgress: (NiuHotspotState) -> Void)
        -> Result<NiuProjectionStatusSnapshot, NiuProjectionStatusDecodeError> {
        let parsed: ParsedStatus
        switch parse(data) {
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
        guard let address = parsed.address, let tcpStatus = parsed.tcpStatus, let hotspotStatus = parsed.hotspotStatus else {
            return .failure(.missingRequiredField)
        }
        let server = address.map(String.init).joined(separator: ".")
        guard NiuIPv4.isValid(server) else { return .failure(.invalidAddress) }
        return .success(NiuProjectionStatusSnapshot(serverIPv4: server,
                                                   tcpStatusRaw: tcpStatus,
                                                   hotspotState: NiuHotspotState.decode(Int(hotspotStatus)),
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
    func prepareDashboard(generation: UInt32, completion: @escaping (NiuNetworkReply) -> Void)
}

protocol NiuHotspotBusiness: AnyObject {
    var generation: UInt32 { get }
    var vehicleName: String { get }
    var supportsVehicleNetwork: Bool? { get }
    var authorized: Bool { get }
    var navigationIdle: Bool { get }
    func startHotConfig(_ profile: NiuNetworkProfile, type: Int, generation: UInt32,
                        completion: @escaping (NiuNetworkReply) -> Void)
    func startVehicleNetwork(_ profile: NiuNetworkProfile, generation: UInt32,
                             completion: @escaping (NiuNetworkReply) -> Void)
    func readHotspotStatus(generation: UInt32, completion: @escaping (Data?) -> Void)
    func readTCPStatus(type: Int, generation: UInt32, completion: @escaping (Data?) -> Void)
}

final class NiuHotspotAdapter: NiuProjectionEventSource, NiuAuthorizedNetworkSetup {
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
    private enum SubmittedBranch { case dashboard, phoneHotspotConfig, vehicleNetwork }
    private var submittedBranch: SubmittedBranch?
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
        link.authorized && projectionSessionGeneration > 0 && link.generation == projectionSessionGeneration &&
            !setupVehicleName.isEmpty && setupVehicleName == link.vehicleName &&
            network != nil && network == link.supportsVehicleNetwork
    }

    /// Before any submission, fall back to the capability's read route. Once a
    /// request has been submitted, keep the route tied to that request's path so
    /// a dashboard AP poll can never switch to the phone-hotspot query.
    var networkWaitRoute: NiuNetworkWaitRoute {
        switch submittedBranch {
        case .some(.vehicleNetwork): return .hotspot
        case .some(.phoneHotspotConfig), .some(.dashboard): return .tcp
        case .none: return network == true ? .hotspot : .tcp
        }
    }
    func isNavigationIdle() -> Bool { link.navigationIdle }
    func isTcpReady(rawStatus: UInt8) -> Bool { rawStatus == 2 }
    func setProjectionStatusHandler(_ handler: ((Data) -> Void)?) {
        activeRequest = nil
        submittedBranch = nil
        dashboardTCPReady = false
        dashboardServerIPv4 = nil
        dashboardHotspotState = .unknown
        self.handler = handler
    }

    func supportsSetup(_ mode: NiuWifiLinkMode) -> Bool {
        // Unknown `sup_conf_network` stays protected: phone hotspot is allowed
        // when the vehicle explicitly declares either false or true, not nil.
        projectionSessionIsActive && link.navigationIdle &&
            ((mode == .phoneHotspot && network != nil) ||
             (mode == .joinedNetwork && network == true) ||
             (mode == .instrumentWiFi && link is NiuDashboardHotspotBusiness))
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
        guard profile.valid, generation == projectionSessionGeneration, supportsSetup(mode),
              handler != nil, let token = reserve(timeout: 5) else { completion(.rejected); return }
        let reply: (NiuNetworkReply) -> Void = { [weak self] result in
            guard let self, self.finish(token) else { return }
            completion(self.supportsSetup(mode) ? result : .rejected)
        }
        if network == true {
            submittedBranch = .vehicleNetwork
            link.startVehicleNetwork(profile, generation: generation, completion: reply)
        } else {
            submittedBranch = .phoneHotspotConfig
            // The SDK interface accepts protocol type 1 only; business scene
            // and protocol fields stay separate in NiuHotspot20.configure.
            link.startHotConfig(profile, type: 1, generation: generation, completion: reply)
        }
    }

    func refreshNetworkStatus(generation: UInt32) {
        refreshNetworkStatus(generation: generation) { _ in }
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
            case .missingProvider: return "未接入已授权投影来源"
            case .busy: return "车辆导航忙，暂不可用"
            case .waitingForNetwork: return "等待车辆热点"
            case .networkFailed: return "仪表入网失败，请检查热点名称与密码。"
            case .waitingForTCP: return "热点已连接，等待 TCP 就绪"
            case .usable(let server): return "可用：\(server)"
            case .disconnected: return "会话已断开"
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

    var projectionConnectionGeneration: UInt32 {
        refreshLiveness()
        return isLiveProvider ? generation : 0
    }

    var projectionInfoReady: Bool {
        refreshLiveness()
        guard isLiveProvider, snapshot != nil else { return false }
        if case .usable = state { return true }
        return false
    }

    func currentWiFiProjectionInfo() -> NiuWiFiProjectionInfo? {
        refreshLiveness()
        guard isLiveProvider, snapshot != nil,
              case .usable(let server) = state else { return nil }
        return NiuWiFiProjectionInfo(serverIPv4: server,
                                     hotspotState: .connected,
                                     tcpReady: true)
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
        switch NiuProjectionStatusDecoder.decode(field, onProgress: { progress = $0 }) {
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

    private func evaluate(_ snapshot: NiuProjectionStatusSnapshot,
                          provider: NiuProjectionEventSource) {
        if snapshot.hotspotState == .failed {
            self.snapshot = nil
            state = .networkFailed
            return
        }
        let info = NiuWiFiProjectionInfo(serverIPv4: snapshot.serverIPv4,
                                         hotspotState: snapshot.hotspotState,
                                         tcpReady: provider.isTcpReady(rawStatus: snapshot.tcpStatusRaw))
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
enum NiuModelIdentity: String, Equatable, Sendable {
    case nxWindPro2026 = "nx.wind-pro-2026.5"

    case nxPro2025 = "nx.pro-2025.5"

    case fxPro2025 = "fx.pro-2025"

    var preset: NiuPreset {
        switch self {
        case .nxWindPro2026: return .niuOS800x480
        case .nxPro2025: return .nxPro2025
        case .fxPro2025: return .fxPro2025
        }
    }
    var displayName: String { preset.modelName ?? preset.title }

    /// 该车型要求直连 P2P 会话：严格启动、时间戳＋倒计数＋CRC16、关闭主动心跳。
    var requiresDirectP2P: Bool { self == .nxWindPro2026 }
}

enum NiuModelStore {
    static let key = "niuVideo.model"
    /// 旧存档迁移只执行一次。新用户先选 800×480 尺寸、再手动选 P2P 时不能被误判为 NX 车型。
    static let migrationKey = "niuVideo.model.migration.1"
    /// 车型自动切到 P2P 时记录的恢复信息；用户手动改过连接方式后立即清除。
    static let autoP2PKey = "niuVideo.link.nxAutoP2P"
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
    static func resolve(defaults: UserDefaults = .standard,
                        preset: NiuPreset,
                        linkMode: NiuWifiLinkMode) -> NiuModelIdentity? {
        if let stored = load(defaults: defaults) {
            markMigrationComplete(defaults: defaults)
            return stored
        }
        guard !defaults.bool(forKey: migrationKey) else { return nil }
        // 首次运行新版本时只判断一次；之后再选尺寸/P2P 都按用户的新选择处理。
        markMigrationComplete(defaults: defaults)
        guard preset == .niuOS800x480, linkMode == .wifiDirectP2P else { return nil }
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
        let enabled = enabledKey(preset: preset, model: model)
        let horizontal = horizontalKey(preset: preset, model: model)
        let vertical = verticalKey(preset: preset, model: model)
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

extension NiuPreset {
    /// 只有显式车型选择才带身份；纯尺寸档和自定义尺寸返回 nil。
    var modelIdentity: NiuModelIdentity? {
        if self == .nxPro2025 { return .nxPro2025 }
        if self == .fxPro2025 { return .fxPro2025 }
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
