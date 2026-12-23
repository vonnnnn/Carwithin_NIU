import CoreGraphics
import Foundation

/// Shared card content and scale for the phone and instrument video.
public struct ANTBMSCardConfiguration: Equatable, Sendable {
    public enum Field: String, CaseIterable, Sendable {
        case charge, voltage, temperature, current, power, cellDelta, capacitySummary, capacity, remaining

        public var title: String {
            switch self {
            case .charge: CWL("电量")
            case .voltage: CWL("总压")
            case .temperature: CWL("最高温度")
            case .current: CWL("电流")
            case .power: CWL("功率")
            case .cellDelta: CWL("单体压差")
            case .capacitySummary: CWL("剩余 / 总容量")
            case .capacity: CWL("总容量")
            case .remaining: CWL("剩余容量")
            }
        }

        public func text(_ reading: ANTBMSReading) -> String {
            if self == .capacity || self == .remaining {
                guard reading.available.contains(rawValue) else { return "--Ah" }
                return String(format: "%.2fAh", self == .capacity ? reading.capacityAh : reading.remainingAh)
            }
            if [.charge, .voltage, .current, .power].contains(self), !reading.available.contains(rawValue) {
                return self == .charge ? "--%" : self == .voltage ? "--V" : self == .current ? "--A" : "--W"
            }
            switch self {
            case .charge: return "\(reading.stateOfCharge)%"
            case .voltage: return String(format: "%.2fV", reading.voltage)
            case .temperature: return reading.maximumTemperature.map { String(format: "%.0f°C", $0) } ?? "--°C"
            case .current: return String(format: "%+.1fA", reading.current)
            case .power: return "\(reading.power)W"
            case .capacity, .remaining: return "--Ah" // Handled above with explicit availability.
            case .cellDelta: return CWL("压差 ") + (reading.cellDelta.map { String(format: "%.0fmV", $0 * 1000) } ?? "--mV")
            case .capacitySummary:
                // ANT BMS already parses capacityAh (total) and remainingAh
                // (current) from the protocol. Show remaining/total in the
                // compact form requested for the dashboard card.
                // ANT 协议已解析总容量 capacityAh 与当前容量 remainingAh；
                // 按小程序样式显示「当前/总容量」，例如 116.79/210.0A。
                guard reading.available.contains("capacity"),
                      reading.available.contains("remaining") else { return "--/--Ah" }
                return String(format: "%.2f/%.1fAh", reading.remainingAh, reading.capacityAh)
            }
        }
    }

    public enum Size: Int, CaseIterable, Sendable {
        case small, medium, large
        public var title: String { [CWL("小"), CWL("中"), CWL("大")][rawValue] }
        /// Both compositors use this fraction of their video width.
        public var widthFraction: Double { [0.36, 0.46, 0.58][rawValue] }
    }

    /// Keep the two original right-side values so existing preferences migrate.
    public enum Position: Int, CaseIterable, Sendable {
        case topRight, bottomRight, topLeft, bottomLeft
        public var title: String { [CWL("右上角"), CWL("右下角"), CWL("左上角"), CWL("左下角")][rawValue] }
        public var isAtTop: Bool { self == .topRight || self == .topLeft }
        public var isAtRight: Bool { self == .topRight || self == .bottomRight }
    }

    public enum Background: Int, CaseIterable, Sendable {
        case light, standard, opaque
        public var title: String { [CWL("轻透"), CWL("标准"), CWL("不透明")][rawValue] }
        public var opacity: Double { [0.45, 0.86, 1][rawValue] }
    }

    public enum Mode: Int, CaseIterable, Sendable {
        case automatic, custom
        public var title: String { self == .automatic ? CWL("自动推荐") : CWL("自定义") }
    }
    public enum Style: Int, CaseIterable, Sendable {
        case classic, prominent, vertical, instrumentStrip
        public var title: String {
            switch self {
            case .classic: CWL("经典两行")
            case .prominent: CWL("大字卡片")
            case .vertical: CWL("竖版卡片")
            case .instrumentStrip: CWL("仪表简条")
            }
        }
    }
    public enum LossDisplay: Int, CaseIterable, Sendable {
        case compact, hidden, legacy
        public var title: String {
            switch self {
            case .compact: CWL("紧凑提示")
            case .hidden: CWL("隐藏卡片")
            case .legacy: CWL("连接状态")
            }
        }
    }
    public enum Scene: String, CaseIterable, Sendable {
        case riding, monitoring, charging
        public var title: String {
            switch self { case .riding: CWL("骑行简洁"); case .monitoring: CWL("电池监测"); case .charging: CWL("充电") }
        }
        public var fields: [Field] {
            switch self {
            case .riding: [.charge, .voltage, .power]
            case .monitoring: [.charge, .voltage, .temperature, .cellDelta]
            case .charging: [.charge, .current, .power, .temperature, .capacity, .remaining]
            }
        }
    }
    public struct Anchor: Equatable, Sendable {
        public let x: Double
        public let y: Double
        public init(x: Double, y: Double) {
            self.x = x.isFinite ? min(1, max(0, x)) : 0.5
            self.y = y.isFinite ? min(1, max(0, y)) : 0.5
        }
    }
    public var style: Style
    public var lossDisplay: LossDisplay
    public var customAnchor: Anchor?
    public var anchor: Anchor {
        customAnchor ?? Anchor(x: position.isAtRight ? 1 : 0, y: position.isAtTop ? 0 : 1)
    }
    /// Top-left coordinates shared by settings and video; position is a fraction of available travel.
    public func overlayFrame(in bounds: CGRect, imageSize: CGSize) -> CGRect {
        guard bounds.width > 0, bounds.height > 0, imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let margin = min(max(6, bounds.width * 0.007), min(bounds.width, bounds.height) / 4)
        // Fit below the fixed speed panel on landscape displays, including wide canvases.
        let targetWidth = style == .vertical
            ? min(bounds.width * [0.14, 0.17, 0.21][size.rawValue], bounds.height * 0.32)
            : bounds.width * CGFloat(size.widthFraction)
        let scale = min(targetWidth / imageSize.width,
                        (bounds.height - 2 * margin) / imageSize.height,
                        (bounds.width - 2 * margin) / imageSize.width)
        let width = imageSize.width * scale, height = imageSize.height * scale
        return CGRect(x: bounds.minX + margin + (bounds.width - 2 * margin - width) * CGFloat(anchor.x),
                      y: bounds.minY + margin + (bounds.height - 2 * margin - height) * CGFloat(anchor.y),
                      width: width, height: height)
    }
    public mutating func useNinebotCorner() {
        style = .vertical
        size = .medium
        snap(to: .bottomRight)
    }
    public mutating func snap(to position: Position) { self.position = position; customAnchor = nil }
    public mutating func apply(_ scene: Scene) {
        fields = scene.fields; mode = .custom; style = .prominent
    }
    public var mode: Mode
    public static let legacyFields: [Field] = [.charge, .voltage, .temperature, .current, .power, .cellDelta]
    public static let compactFields: [Field] = [.charge, .voltage, .cellDelta]
    public private(set) var fields: [Field]
    public var size: Size
    public var position: Position
    public var background: Background

    /// Missing/invalid saved preferences preserve the original six-field card.
    public init(savedFields: [String]? = nil, sizeRawValue: Int? = nil,
                positionRawValue: Int? = nil, backgroundRawValue: Int? = nil, modeRawValue: Int? = nil,
                styleRawValue: Int? = nil, lossDisplayRawValue: Int? = nil,
                anchorX: Double? = nil, anchorY: Double? = nil) {
        style = styleRawValue.flatMap(Style.init(rawValue:)) ?? .classic
        lossDisplay = lossDisplayRawValue.flatMap(LossDisplay.init(rawValue:)) ?? .legacy
        if let anchorX, let anchorY, anchorX.isFinite, anchorY.isFinite {
            customAnchor = Anchor(x: anchorX, y: anchorY)
        } else { customAnchor = nil }
        mode = modeRawValue.flatMap(Mode.init(rawValue:)) ?? .custom
        var seen = Set<Field>()
        let normalized = (savedFields?.compactMap(Field.init(rawValue:)) ?? Self.legacyFields)
            .filter { seen.insert($0).inserted }
        fields = normalized.isEmpty ? Self.legacyFields : normalized
        size = sizeRawValue.flatMap(Size.init(rawValue:)) ?? .medium
        position = positionRawValue.flatMap(Position.init(rawValue:)) ?? .topRight
        background = backgroundRawValue.flatMap(Background.init(rawValue:)) ?? .standard
    }

    /// Resolve a temporary render layout without changing the saved custom fields.
    public func resolving(recommendedFields: [Field]) -> Self {
        guard mode == .automatic, !recommendedFields.isEmpty else { return self }
        var result = self
        result.fields = recommendedFields
        return result
    }

    /// Keep at least one metric visible, preserving the user's preferred order.
    @discardableResult
    public mutating func set(_ field: Field, visible: Bool) -> Bool {
        if !visible, fields == [field] { return false }
        mode = .custom
        if visible {
            if !fields.contains(field) { fields.append(field) }
        } else { fields.removeAll { $0 == field } }
        return true
    }

    public mutating func move(_ field: Field, to destination: Int) {
        guard let index = fields.firstIndex(of: field), fields.indices.contains(destination) else { return }
        mode = .custom
        fields.remove(at: index)
        fields.insert(field, at: destination)
    }

    public static let instrumentStripFieldLimit = 3

    public struct StripLayout: Equatable, Sendable {
        public let text: String
        public let fontSize: CGFloat
        public let itemCount: Int
    }

    public func instrumentStripTokens(for reading: ANTBMSReading) -> [String] {
        Array(fields.prefix(Self.instrumentStripFieldLimit)).map { $0.text(reading) }
    }

    public func instrumentStripText(for reading: ANTBMSReading, tokens: [String]) -> String {
        let metrics = tokens.joined(separator: "  ")
        if !reading.hasAlarm { return metrics }
        return metrics.isEmpty ? CWL("告警") : metrics + CWL(" · 告警")
    }

    /// Fit at most three fields on one line, shrinking the font and then
    /// dropping trailing fields only when the available width cannot fit them.
    public func instrumentStripLayout(for reading: ANTBMSReading, availableWidth: CGFloat,
                                      fontSize: CGFloat = 36, minimumFontSize: CGFloat = 22,
                                      measure: (String, CGFloat) -> CGFloat) -> StripLayout {
        let width = availableWidth.isFinite ? max(1, availableWidth) : 1
        let base = fontSize.isFinite ? max(1, fontSize) : 36
        let minimum = minimumFontSize.isFinite ? min(base, max(1, minimumFontSize)) : min(base, 22)
        let selected = instrumentStripTokens(for: reading)
        let tokens = selected.isEmpty ? [""] : selected
        for count in stride(from: tokens.count, through: 1, by: -1) {
            let text = instrumentStripText(for: reading, tokens: Array(tokens.prefix(count)))
            let baseWidth = measure(text, base)
            if !baseWidth.isFinite || baseWidth <= width {
                return StripLayout(text: text, fontSize: base, itemCount: count)
            }
            let minimumWidth = measure(text, minimum)
            if !minimumWidth.isFinite || minimumWidth <= width {
                let fitted = max(minimum, min(base, base * width / baseWidth))
                return StripLayout(text: text, fontSize: fitted, itemCount: count)
            }
            if count == 1 {
                let fitted = max(1, min(base, base * width / baseWidth))
                return StripLayout(text: text, fontSize: fitted, itemCount: 1)
            }
        }
        let fallback = instrumentStripText(for: reading, tokens: Array(tokens.prefix(1)))
        return StripLayout(text: fallback, fontSize: 1, itemCount: 1)
    }

    public func lines(for reading: ANTBMSReading) -> [String] {
        switch style {
        case .instrumentStrip:
            return [instrumentStripText(for: reading, tokens: instrumentStripTokens(for: reading))]
        case .classic, .prominent, .vertical:
            let tokens = fields.map { $0.text(reading) }
            let split = tokens.count <= 3 ? tokens.count : (tokens.count + 1) / 2
            var lines = [reading.family.shortName + "  " + tokens.prefix(split).joined(separator: "  ")]
            if reading.hasAlarm { lines[0] += CWL(" · 告警") }
            if split < tokens.count { lines.append(tokens.dropFirst(split).joined(separator: "  ")) }
            return lines
        }
    }
}
