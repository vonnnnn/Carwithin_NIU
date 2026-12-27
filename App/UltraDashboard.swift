import Foundation
import UIKit
import CoreImage

extension UltraView {
    var title: String {
        switch self {
        case .main: return CWL("主屏")
        case .cluster: return CWL("仪表屏")
        case .pair: return CWL("双屏组合")
        }
    }
    var symbol: String {
        switch self {
        case .main: return "rectangle"
        case .cluster: return "speedometer"
        case .pair: return "rectangle.split.1x2"
        }
    }
}

enum UltraPreferences {
    static let viewKey = "ultraPresentation"
    static let layoutKey = "ultraLayout"
    static let paletteKey = "ultraPalette"
    private static let key = "ultraTheme.v1"

    static func load() -> UltraTheme? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? PropertyListDecoder().decode(UltraTheme.self, from: data)
    }

    static func store(_ theme: UltraTheme?) throws {
        let defaults = UserDefaults.standard
        if let theme { defaults.set(try PropertyListEncoder().encode(theme), forKey: key) }
        else { defaults.removeObject(forKey: key) }
        defaults.removeObject(forKey: layoutKey)
        defaults.removeObject(forKey: paletteKey)
    }

    static func selection(_ theme: UltraTheme?, dark: Bool) -> UltraSelection? {
        guard let layouts = theme?.layouts,
              let layout = layouts.first(where: { $0.id == UserDefaults.standard.string(forKey: layoutKey) }) ?? layouts.first,
              let palette = layout.palettes.first(where: { $0.id == UserDefaults.standard.string(forKey: paletteKey) }) ?? layout.palettes.first
        else { return nil }
        return UltraSelection(layout: layout, palette: palette, dark: dark)
    }
}

/// Shared by the probe, media session and outputs of one local projection.
final class UltraDashboard: @unchecked Sendable {
    private let lock = NSLock()
    let theme: UltraTheme?
    let attempt: UltraAttempt
    @MainActor var onStartupStall: (() -> Void)?
    private let speed = NiuMapSpeed()
    private var available = false
    private var sample = UltraReadings()
    private var updated: TimeInterval = 0
    private var choice: UltraSelection?
    private var synced = false
    private var requested = UltraView(rawValue: UserDefaults.standard.string(forKey: UltraPreferences.viewKey) ?? "") ?? .cluster
    private var latest: CVPixelBuffer?
    var frame: CVPixelBuffer? { lock.withLock { latest } }
    var view: UltraView { lock.withLock { requested } }
    func select(_ view: UltraView) { lock.withLock { requested = view } }
    func publish(_ image: CVPixelBuffer?) { lock.withLock { latest = image } }
    @MainActor private var timer: Timer?

    init(theme: UltraTheme?, dark: Bool, attempt: UltraAttempt) {
        self.attempt = attempt
        self.theme = theme
        choice = UltraPreferences.selection(theme, dark: dark)
    }

    func setAvailable(_ value: Bool) { lock.withLock { available = value } }
    var negotiated: UltraTheme? { lock.withLock { available ? theme : nil } }
    var selection: UltraSelection? { lock.withLock { available ? choice : nil } }

    func sync(_ selection: UltraSelection?, ready: Bool) {
        lock.withLock {
            if let selection { choice = selection }
            synced = ready
        }
    }

    var readings: UltraReadings {
        lock.withLock { ProcessInfo.processInfo.systemUptime - updated < 2 ? sample : UltraReadings() }
    }

    @MainActor func start() {
        guard timer == nil else { return }
        speed.start()
        refresh()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            Task { @MainActor in self.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @MainActor func stop() {
        timer?.invalidate()
        timer = nil
        speed.stop()
        lock.withLock { updated = 0; sample = UltraReadings(); synced = false; latest = nil }
    }

    @MainActor private func refresh() {
        let values = NiuDashData.ultraSnapshot()
        let kmh = speed.kmh.flatMap { $0.isFinite && (0...300).contains($0) ? Int($0.rounded()) : nil }
        let snapshot = UltraReadings(kmh: kmh, charge: values.socIsLastKnown ? nil : values.soc,
            range: values.socIsLastKnown ? nil : values.rangeKm,
            front: values.frontWheelHistorical ? nil : values.frontPressureBar,
            rear: values.backWheelHistorical ? nil : values.backPressureBar)
        lock.withLock { updated = ProcessInfo.processInfo.systemUptime; sample = snapshot }
    }

    struct Drawing: Equatable {
        let selection: UltraSelection
        let values: UltraReadings
    }

    var drawing: Drawing? {
        guard let active = lock.withLock({ available && synced ? choice : nil }) else { return nil }
        return Drawing(selection: active, values: readings)
    }

    private func drawSpeed(_ text: String, at point: CGPoint, ink: UIColor) -> Bool {
        guard let font = theme?.digits, let atlas = UIImage(data: font.atlas)?.cgImage else { return false }
        var pieces: [(UIImage, CGFloat)] = []
        var width: CGFloat = 0
        for character in text {
            let key = String(character)
            guard let rect = font.boxes[key], let advance = font.advances[key],
                  let glyph = atlas.cropping(to: rect) else { return false }
            pieces.append((UIImage(cgImage: glyph).withTintColor(ink, renderingMode: .alwaysOriginal), CGFloat(advance)))
            width += CGFloat(advance)
        }
        var x = point.x - width / 2
        for (glyph, advance) in pieces {
            glyph.draw(at: CGPoint(x: x + (advance - glyph.size.width) / 2, y: point.y - glyph.size.height / 2))
            x += advance
        }
        return !pieces.isEmpty
    }

    /// Draw static accessory regions in CarDDP's 1920 x 720 upper-left coordinate system.
    /// Import-time Luau data feeds the overlay. The phone supplies navigation video.
    func render(_ drawing: Drawing) -> CIImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let selected = drawing.selection
        let layout = selected.layout
        let accent = selected.dark ? selected.palette.dark : selected.palette.light
        func paint(_ string: String?) -> UIColor? {
            guard let string, string.count == 9, string.first == "#",
                  let rgba = UInt32(string.dropFirst(), radix: 16) else { return nil }
            return UIColor(red: CGFloat(rgba >> 24) / 255, green: CGFloat(rgba >> 16 & 255) / 255,
                           blue: CGFloat(rgba >> 8 & 255) / 255, alpha: CGFloat(rgba & 255) / 255)
        }
        func fill(_ name: String) -> UIColor? {
            paint(selected.palette.fills?[name + (selected.dark ? ".darkMode" : ".lightMode")])
        }
        let color = (layout.name == "MapsMedia" ? fill("mapsMedia.primaryActive") : nil) ?? paint(accent) ?? .systemTeal
        let ink = fill(layout.name == "Modular" ? "modular.largeText" : "radial.largeText") ?? (selected.dark ? .white : .black)
        let backdrop = fill("radial.platter")?.withAlphaComponent(0.94) ?? UIColor(white: selected.dark ? 0.055 : 0.96, alpha: 0.94)
        let ring = theme.flatMap { UIImage(data: $0.ring) }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1920, height: 720), format: format)
        let image = renderer.image { _ in
            func text(_ value: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat) {
                let font = UIFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
                let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
                let bounds = (value as NSString).size(withAttributes: attributes)
                (value as NSString).draw(at: CGPoint(x: x - bounds.width / 2, y: y - bounds.height / 2),
                                         withAttributes: attributes)
            }
            let maps = layout.name == "MapsMedia"
            let band = layout.name.contains("Band") || layout.name == "Modular"
            let left = layout.dial(left: true), right = layout.dial(left: false)
            let speed = drawing.values.kmh.map { String($0) } ?? "—"
            let rows = drawing.values.rows
            let icons = ["battery.75", "road.lanes", "arrow.up.circle", "arrow.down.circle"]
            let radius: CGFloat = band ? 64 : 300
            for panel in [left, right] {
                let box = maps ? CGRect(x: panel.minX, y: panel.maxY - 180, width: panel.width, height: 180) : panel
                backdrop.setFill()
                UIBezierPath(roundedRect: box, cornerRadius: maps ? 52 : radius).fill()
                guard !maps else { continue }
                color.setStroke()
                let path = UIBezierPath()
                path.lineWidth = 12
                path.lineCapStyle = .round
                if band {
                    let y = panel.minY + 42
                    path.move(to: CGPoint(x: panel.minX + 52, y: y))
                    path.addLine(to: CGPoint(x: panel.maxX - 52, y: y))
                    if layout.name == "DigiBandTicks" {
                        for index in 0...20 {
                            let x = panel.minX + 60 + CGFloat(index) * 24
                            path.move(to: CGPoint(x: x, y: y))
                            path.addLine(to: CGPoint(x: x, y: y + (index % 5 == 0 ? 35 : 12)))
                        }
                    }
                } else {
                    ring?.draw(in: panel)
                    path.addArc(withCenter: CGPoint(x: panel.midX, y: panel.midY), radius: panel.width / 2 - 14,
                                startAngle: .pi * 0.74, endAngle: .pi * 2.26, clockwise: true)
                }
                path.stroke()
            }
            if maps {
                text(speed + " km/h", left.midX, left.maxY - 90, 86)
            } else {
                let center = CGPoint(x: left.midX, y: left.midY - 20)
                if !drawSpeed(speed, at: center, ink: ink) { text(speed, center.x, center.y, 205) }
                text("km/h", left.midX, left.midY + 142, 57)
            }
            for i in rows.indices {
                let x = maps ? right.minX + 20 + CGFloat(i % 2) * 290 : right.midX - 178
                let y = maps ? right.maxY - 130 + CGFloat(i / 2) * 80 : right.midY - 148 + CGFloat(i) * 100
                let side: CGFloat = maps ? 42 : 58
                UIImage(systemName: icons[i])?.withTintColor(color, renderingMode: .alwaysOriginal)
                    .draw(in: CGRect(x: x, y: y - side / 2, width: side, height: side))
                text(rows[i], x + (maps ? 157 : 225), y, maps ? 38 : 56)
            }
        }
        return image.cgImage.map { CIImage(cgImage: $0) }
    }
}
