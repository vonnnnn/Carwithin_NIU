import Foundation
import UIKit
import CoreImage
import AVFoundation
import CoreLocation

extension UltraView {
    var title: String {
        switch self {
        case .main: return CWL("主屏")
        case .cluster: return CWL("仪表屏")
        case .pair: return CWL("双屏组合")
        case .separate: return CWL("手机主屏 · 车端仪表")
        }
    }
    var symbol: String {
        switch self {
        case .main: return "rectangle"
        case .cluster: return "speedometer"
        case .pair: return "rectangle.split.1x2"
        case .separate: return "iphone.and.arrow.forward"
        }
    }
}

enum UltraPreferences {
    static var attempt: UltraAttempt { UltraAttempt.load() }
    static let layoutKey = "ultraLayout"
    static let paletteKey = "ultraPalette"
    private static let key = "ultraTheme.v1"

    static func load() -> UltraTheme? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? PropertyListDecoder().decode(UltraTheme.self, from: data)
    }

    static func store(_ theme: UltraTheme?) throws {
        let defaults = UserDefaults.standard
        let previous = load()?.archiveID
        let data = try theme.map { try PropertyListEncoder().encode($0) }
        // Layout UUIDs may recur across regional packages. Scope each choice
        // to its digest and preserve the active choice on same-ZIP reimport.
        if previous != theme?.archiveID || theme == nil {
            for setting in [layoutKey, paletteKey] {
                if let previous {
                    defaults.set(defaults.string(forKey: setting), forKey: setting + "." + previous)
                }
                let restored = (theme?.archiveID).flatMap { defaults.string(forKey: setting + "." + $0) }
                defaults.set(restored, forKey: setting)
            }
        }
        defaults.set(data, forKey: key)
    }

    static func remove(_ id: String?) throws {
        try UltraTheme.removeArchive(id)
        if load()?.archiveID == id { try store(nil) }
        if let id {
            for setting in [layoutKey, paletteKey] {
                UserDefaults.standard.removeObject(forKey: setting + "." + id)
            }
        }
    }

    static func selection(_ theme: UltraTheme?, dark: Bool) -> UltraSelection? {
        guard let layouts = theme?.layouts,
              let layout = layouts.first(where: { $0.id == UserDefaults.standard.string(forKey: layoutKey) }) ?? layouts.first,
              let palette = layout.palettes.first(where: { $0.id == UserDefaults.standard.string(forKey: paletteKey) }) ?? layout.palettes.first
        else { return nil }
        return UltraSelection(layout: layout, palette: palette, dark: dark)
    }
}

/// Separate from NIU's foreground-only map cadence and the low-accuracy
/// keep-alive manager. Created, driven and stopped on the main run loop.
@MainActor private final class UltraSpeedSource: NSObject, @preconcurrency CLLocationManagerDelegate {
    private var manager: CLLocationManager?
    private var sample = UltraSpeedSample()
    private var updating = false
    private var lastError: Int?
    private var lastState = ""
    private var lastReport = -Double.infinity
    private var report: ((String) -> Void)?

    func start(report: ((String) -> Void)?) {
        guard manager == nil else { return }
        self.report = report
        let location = CLLocationManager()
        manager = location
        location.desiredAccuracy = kCLLocationAccuracyBest
        location.distanceFilter = kCLDistanceFilterNone
        location.activityType = .otherNavigation
        location.pausesLocationUpdatesAutomatically = false
        location.delegate = self
        let center = NotificationCenter.default
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.didEnterBackgroundNotification] {
            center.addObserver(self, selector: #selector(applicationChanged(_:)), name: name, object: nil)
        }
        syncPolicy()
    }

    @objc private func applicationChanged(_ notification: Notification) {
        syncPolicy()
    }

    func syncPolicy() {
        guard let manager else { return }
        let always = manager.authorizationStatus == .authorizedAlways
        let background = NiuGlobalBackgroundLocationPolicy.shouldKeepAlive(
            globalEnabled: NiuGlobalBackgroundLocationPolicy.isEnabled(),
            running: true, hasAlwaysAuthorization: always)
        let permitted = UltraSpeedSample.mayUpdate(
            foreground: UIApplication.shared.applicationState != .background,
            authorized: always || manager.authorizationStatus == .authorizedWhenInUse,
            backgroundAllowed: background)
        if manager.allowsBackgroundLocationUpdates != background {
            manager.allowsBackgroundLocationUpdates = background
        }
        if permitted != updating {
            updating = permitted
            if permitted {
                manager.startUpdatingLocation()
            } else {
                manager.stopUpdatingLocation()
                sample = UltraSpeedSample()
            }
        }
        diagnose()
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager?.allowsBackgroundLocationUpdates = false
        manager = nil
        sample = UltraSpeedSample()
        updating = false
        lastError = nil
        lastState = ""
        report = nil
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager === self.manager { syncPolicy() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === self.manager, updating else { return }
        let now = Date().timeIntervalSince1970
        lastError = nil
        for fix in locations where fix.horizontalAccuracy >= 0 && fix.speedAccuracy >= 0 {
            sample.accept(metersPerSecond: fix.speed, timestamp: fix.timestamp.timeIntervalSince1970, now: now)
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard manager === self.manager, updating else { return }
        lastError = (error as NSError).code
        syncPolicy()
    }

    func current() -> Int? {
        guard manager != nil else { return nil }
        diagnose()
        return sample.value(at: Date().timeIntervalSince1970)
    }

    private func diagnose() {
        guard let manager else { return }
        let now = Date().timeIntervalSince1970
        let uptime = ProcessInfo.processInfo.systemUptime
        let state = [UIApplication.shared.applicationState == .background ? "background" : "foreground",
                     String(manager.authorizationStatus.rawValue),
                     manager.allowsBackgroundLocationUpdates ? "1" : "0",
                     updating ? "1" : "0", sample.value(at: now) == nil ? "0" : "1",
                     lastError.map { String($0) } ?? "—"]
        let key = state.joined(separator: "/")
        guard key != lastState || uptime - lastReport >= 60 else { return }
        lastState = key
        lastReport = uptime
        let age = sample.timestamp.map { String(format: "%.1f", max(0, now - $0)) } ?? "—"
        report?(CWL("Ultra 车速 GPS，状态 {1}，授权码 {2}，后台许可 {3}，采集中 {4}，有效 {5}，错误码 {6}，样本年龄 {7} 秒，累计有效样本 {8}。",
                    state + [age, String(sample.accepted)]))
    }

    // Ultra may reuse a current foreground fix only when weather is enabled.
    var weatherFix: NiuWeatherFix? {
        guard let manager, UIApplication.shared.applicationState == .active,
              manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorizedWhenInUse,
              let fix = manager.location, fix.horizontalAccuracy >= 0,
              (0...60).contains(-fix.timestamp.timeIntervalSinceNow),
              CLLocationCoordinate2DIsValid(fix.coordinate) else { return nil }
        return NiuWeatherFix(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude,
                             timestamp: fix.timestamp.timeIntervalSince1970)
    }
}

/// Shared by the probe, media session and outputs of one local projection.
final class UltraDashboard: @unchecked Sendable {
    private let lock = NSLock()
    let theme: UltraTheme?
    let attempt: UltraAttempt
    let mainBar = UltraMainBar.load()
    let speedScale = UltraSpeedScale.load()
    let consoleDark: Bool
    @MainActor var onStartupStall: (() -> Void)?
    @MainActor var onDiagnostic: ((String) -> Void)?
    @MainActor private var lastPressureStatus: String?
    @MainActor private lazy var speed = UltraSpeedSource()
    @MainActor func updateSpeedPolicy() { speed.syncPolicy() }
    private var inactive = false
    var useSoftwareRendering: Bool { lock.withLock { inactive } }
    @MainActor func setInactive(_ value: Bool) { lock.withLock { inactive = value } }
    private var available = false
    private var sample = UltraReadings()
    private var displayOptions = UltraDisplayOptions.load()
    @MainActor private lazy var weather = UltraWeather()
    private var updated: TimeInterval = 0
    private var choice: UltraSelection?
    private var synced = false
    private var requested = UltraView.load()
    private var latest: CVPixelBuffer?
    var frame: CVPixelBuffer? { lock.withLock { latest } }
    var view: UltraView { lock.withLock { requested } }
    func select(_ view: UltraView) {
        lock.withLock {
            if requested != view { latest = nil }
            requested = view
        }
    }
    // A queued mirror frame must not repopulate the BLE cache after switching outputs.
    func publish(_ image: CVPixelBuffer, view: UltraView) -> Bool {
        lock.withLock {
            guard (requested == .separate) == (view == .separate) else { return false }
            latest = image
            return true
        }
    }
    func clearFrame() { lock.withLock { latest = nil } }
    @MainActor private var timer: Timer?

    init(theme: UltraTheme?, dark: Bool, attempt: UltraAttempt) {
        self.attempt = attempt
        self.theme = theme
        consoleDark = dark
        let forceDark = attempt == .managed && theme?.requiresDarkCluster == true
        choice = UltraPreferences.selection(theme, dark: forceDark || dark)
    }

    func setAvailable(_ value: Bool) {
        lock.withLock {
            available = value
        }
    }
    var localMapSize: CGSize? {
        lock.withLock { attempt == .local ? choice?.layout.localMapSize : nil }
    }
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
        setInactive(UIApplication.shared.applicationState != .active)
        speed.start(report: onDiagnostic)
        refresh()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            Task { @MainActor in
                guard self.timer != nil else { return }
                self.refresh()
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @MainActor func stop() {
        timer?.invalidate()
        timer = nil
        speed.stop()
        weather.stop()
        lastPressureStatus = nil
        lock.withLock { updated = 0; sample = UltraReadings(); synced = false; latest = nil }
    }

    @MainActor private func refresh() {
        var settings = NiuDashOptions.load()
        let options = UltraDisplayOptions.load()
        let layout = lock.withLock { choice?.layout }
        let hasCenter = layout?.rightInstrument != nil
        let hasOutside = hasCenter || layout?.name == "MapsMedia"
        settings.wheelPressure = options.bottomPressure || (hasCenter && options.center == .pressure)
        settings.wheelTemperature = hasOutside
        let values = NiuDashData.ultraSnapshot(settings)
        let kmh = speed.current()
        let useWeather = layout?.weatherSlot != nil || (hasOutside && (options.ambient == .weather ||
            (values.frontTemperatureC == nil && values.ultraPreviousFrontC == nil)))
        let enabled = useWeather && NiuDashWeatherSettings.isEnabled()
        let weatherReport = weather.read(enabled ? speed.weatherFix : nil, enabled: enabled)
        let snapshot = UltraReadings(kmh: kmh, charge: values.socIsLastKnown ? nil : values.soc,
            range: values.rangeKm,
            front: values.frontWheelHistorical ? nil : values.frontPressureBar,
            rear: values.backWheelHistorical ? nil : values.backPressureBar,
            previousFront: values.frontWheelHistorical ? values.frontPressureBar : nil,
            previousRear: values.backWheelHistorical ? values.backPressureBar : nil,
            powerWatts: values.ultraPowerWatts,
            frontC: values.frontTemperatureC, rearC: values.backTemperatureC,
            batteryC: values.ultraBatteryC, mosC: values.ultraMosC, weatherC: weatherReport.map { Double($0.temperatureC) },
            weatherCode: weatherReport?.weatherCode,
            previousFrontC: values.ultraPreviousFrontC, previousRearC: values.ultraPreviousRearC)
        lock.withLock {
            updated = ProcessInfo.processInfo.systemUptime
            sample = snapshot
            displayOptions = options
        }
        let reason: String
        if !settings.wheelPressure {
            reason = CWL("Ultra 胎压开关已关闭，可在「CarPlay 模式」开启。")
        } else {
            func status(_ value: Double?, _ historical: Bool) -> String {
                if historical { return CWL("历史读数") }
                return value == nil ? CWL("无数据") : CWL("实时")
            }
            let note = snapshot.front == nil || snapshot.rear == nil ? values.wheelNote : ""
            reason = CWL("Ultra 胎压，前轮 {1}，后轮 {2}。{3}", [
                status(snapshot.front, values.frontWheelHistorical),
                status(snapshot.rear, values.backWheelHistorical), note
            ])
        }
        var report = reason
        if hasOutside {
            func freshness(_ live: Double?, _ previous: Double?) -> String {
                if live != nil { return CWL("实时") }
                return previous == nil ? CWL("无数据") : CWL("历史读数")
            }
            let source: String
            switch options.temperature {
            case .rear: source = CWL("后轮胎温")
            case .battery: source = CWL("电池最高温度")
            case .mos: source = CWL("BMS 控制器温度")
            }
            let input = hasCenter ? source : "—"
            let available = hasCenter && snapshot.temperature(options.temperature) != nil
            report += " " + CWL("Ultra 胎温，前轮 {1}，后轮 {2}，温度条来源 {3}，可用 {4}。", [
                freshness(snapshot.frontC, snapshot.previousFrontC),
                freshness(snapshot.rearC, snapshot.previousRearC), input, available ? "1" : "0"
            ])
        }
        if report != lastPressureStatus {
            lastPressureStatus = report
            onDiagnostic?(report)
        }
    }

    struct Drawing: Equatable {
        let selection: UltraSelection
        let values: UltraReadings
        let options: UltraDisplayOptions
        let speedScale: UltraSpeedScale

        var rightGauge: UltraRightInstrument? {
            guard selection.layout.rightInstrument != nil || selection.layout.name == "MapsMedia" else { return nil }
            return UltraRightInstrument(values, dual: selection.layout.name == "Cobranded", options: options)
        }
    }

    func drawing(for selection: UltraSelection) -> Drawing {
        lock.withLock {
            let values = ProcessInfo.processInfo.systemUptime - updated < 2 ? sample : UltraReadings()
            return Drawing(selection: selection, values: values, options: displayOptions, speedScale: speedScale)
        }
    }

    var drawing: Drawing? {
        guard let active = lock.withLock({ attempt == .local || (available && synced) ? choice : nil }) else { return nil }
        return drawing(for: active)
    }

    // Only the receiver's rendering is modified. No synthetic engine speed
    // or battery/power values are sent to the phone or written into the ZIP.
    static func drawInstruments(_ drawing: Drawing, in ctx: CGContext, native: Bool) {
        let values = drawing.values
        let layout = drawing.selection.layout
        let box = layout.rightInstrument
        guard native || box != nil else { return }
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }
        ctx.saveGState()
        defer { ctx.restoreGState() }

        if let box {
            if !native { drawFallbackTrack(drawing, in: box, context: ctx) }
            drawFactoryValue(drawing, in: box, context: ctx, native: native)
        }
        drawWeather(drawing, in: ctx, native: native)
        let rows = values.displayRows
        if !native, let range = values.range {
            let left = layout.dial(left: true)
            label("\(range) km", at: CGPoint(x: left.midX, y: left.maxY - 54),
                  size: 36, color: drawing.selection.dark ? .white : .black, limit: 216)
        }
        let inCenter = box != nil && drawing.rightGauge?.center(drawing.options.center) == .pressure
        guard drawing.options.bottomPressure, !inCenter else { return }
        var fields: [String] = []
        if rows[2] != "—" { fields.append(CWL("前轮") + " " + rows[2]) }
        if rows[3] != "—" { fields.append(CWL("后轮") + " " + rows[3]) }
        guard !fields.isEmpty else { return }
        let text = fields.joined(separator: "    ") as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 42, weight: .semibold),
            .foregroundColor: UIColor.white
        ]
        let size = text.size(withAttributes: attrs)
        UIColor(white: 0.08, alpha: 0.88).setFill()
        UIBezierPath(roundedRect: CGRect(x: 930 - size.width / 2, y: 638, width: size.width + 60, height: 74),
                     cornerRadius: 37).fill()
        text.draw(at: CGPoint(x: 960 - size.width / 2, y: 675 - size.height / 2), withAttributes: attrs)
    }

    private static func drawWeather(_ drawing: Drawing, in ctx: CGContext, native: Bool) {
        let layout = drawing.selection.layout
        guard let slot = layout.weatherSlot else { return }
        let gear = layout.name == "MapsMedia" || layout.name == "Modular"
        if native && gear { ctx.clear(slot.insetBy(dx: -1, dy: 0)) }
        let night = drawing.selection.dark || layout.name == "Cobranded"
        guard let name = drawing.values.weatherSymbol(night: drawing.selection.dark),
              let icon = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 58, weight: .medium))
        else { return }
        let bounds = gear ? CGRect(x: slot.midX - 32, y: slot.midY - 32, width: 64, height: 64) : slot
        let ink = niuDashColor(NiuMapInfoBoxColors.palette(night: night).text)
        icon.withTintColor(ink, renderingMode: .alwaysOriginal)
            .draw(in: AVMakeRect(aspectRatio: icon.size, insideRect: bounds))
    }

    private static func label(_ string: String, at point: CGPoint, size: CGFloat,
                              color: UIColor, limit: CGFloat, weight: UIFont.Weight = .semibold) {
        let text = string as NSString
        let font = UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        var bounds = text.size(withAttributes: attrs)
        if bounds.width > limit {
            attrs[.font] = font.withSize(floor(size * limit / bounds.width))
            bounds = text.size(withAttributes: attrs)
        }
        text.draw(at: CGPoint(x: point.x - bounds.width / 2, y: point.y - bounds.height / 2),
                  withAttributes: attrs)
    }

    // Stay within the original center readout. The modular bar crosses
    // the panel at y=325, so its readout belongs above the track.
    private static func drawFactoryValue(_ drawing: Drawing, in box: CGRect, context ctx: CGContext, native: Bool) {
        guard let gauge = drawing.rightGauge else { return }
        let reading = gauge.center(drawing.options.center)
        let power = reading == .power
        let name = drawing.selection.layout.name
        let modular = name == "Modular"
        // These two layouts print the unit in an outer decoration. The
        // renderer clips the RPM lettering while retaining the rest of it.
        if name == "Cobranded" || name == "DigiBandTicks" {
            let theta = CGFloat.pi * (name == "Cobranded" ? 0.81 : 0.19)
            ctx.saveGState()
            ctx.translateBy(x: box.midX + cos(theta) * 290, y: box.midY + sin(theta) * 290)
            ctx.rotate(by: theta - .pi / 2)
            label(gauge.powerScale ? "kW" : "%", at: .zero, size: 20, color: .white, limit: 60)
            ctx.restoreGState()
        }
        let center = CGPoint(x: modular ? box.maxX - 130 : box.midX, y: modular ? box.minY + 257 : box.midY)
        // Keep the original gray window, icons and artwork. Only fallback
        // rendering needs a backing plate of its own.
        if !native {
            UIColor(white: 0.23, alpha: 1).setFill()
            UIBezierPath(roundedRect: CGRect(x: center.x - 101, y: center.y - 50,
                                            width: 202, height: 100), cornerRadius: 18).fill()
        }
        let classicWindow = native && name == "Cobranded"
        let ink: UIColor = classicWindow ? .black : .white
        if reading == .pressure {
            let rows = drawing.values.displayRows
            for i in 0...1 {
                let prefix = i == 0 ? CWL("前轮") : CWL("后轮")
                label(prefix + " " + rows[i + 2],
                      at: CGPoint(x: center.x, y: center.y + (i == 0 ? -21 : 21)),
                      size: 31, color: ink, limit: 184, weight: classicWindow ? .bold : .semibold)
            }
            return
        }
        let text: String
        if power, let kw = gauge.powerKW {
            text = String(format: "%.2f kW", kw)
        } else {
            text = gauge.battery.map { "\($0)%" } ?? "—"
        }
        label(text, at: center, size: power ? 46 : 63, color: ink, limit: 182,
              weight: classicWindow ? .bold : .semibold)
    }

    private static func drawFallbackTrack(_ drawing: Drawing, in box: CGRect, context ctx: CGContext) {
        guard let gauge = drawing.rightGauge else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: box)
        let choice = drawing.selection
        let name = choice.layout.name
        let classic = name == "Cobranded"
        let palette = choice.palette
        let colors = palette.fills
        let mode = choice.dark ? ".darkMode" : ".lightMode"
        // Older caches predate the single-color fields. These defaults are
        // from the five classic packages and never override a chosen palette.
        let accent = paint(choice.dark ? palette.dark : palette.light) ?? .systemTeal
        let active = classic ? paint(colors?["partner.cobranded.innerRingActive"]) ?? UIColor(red: 29/255, green: 197/255, blue: 167/255, alpha: 1) : accent
        let ink = classic ? paint(colors?["radial.primaryRedlineTicks"]) ?? UIColor(red: 248/255, green: 29/255, blue: 29/255, alpha: 1)
                          : paint(colors?["radial.largeText" + mode]) ?? (choice.dark ? .white : .black)
        let fill = classic ? UIColor(red: 11/255, green: 27/255, blue: 23/255, alpha: 1)
                           : paint(colors?["radial.platter" + mode]) ?? (choice.dark ? .black : .white)
        let progress = CGFloat(gauge.trackFraction ?? 0)
        let modular = name == "Modular"
        fill.setFill()
        let plate = UIBezierPath(roundedRect: box, cornerRadius: modular ? 64 : 300)
        plate.fill()
        if classic {
            (paint(colors?["partner.cobranded.decorativeRing"]) ?? UIColor(white: 0.45, alpha: 1)).setStroke()
            plate.lineWidth = 5
            plate.stroke()
        }
        let start = CGFloat.pi * 0.75, sweep = CGFloat.pi * 1.5
        func track(_ t: CGFloat, _ color: UIColor) {
            let path = UIBezierPath()
            if modular {
                path.move(to: CGPoint(x: box.minX + 43, y: box.minY + 325))
                path.addLine(to: CGPoint(x: box.minX + 43 + t * 514, y: box.minY + 325))
            } else {
                path.addArc(withCenter: CGPoint(x: box.midX, y: box.midY), radius: classic ? 157 : 275,
                            startAngle: start, endAngle: start + sweep * t, clockwise: true)
            }
            path.lineWidth = classic ? 6 : 22
            color.setStroke()
            path.stroke()
        }
        if classic, let fraction = gauge.bandFraction, fraction > 0 {
            let progress = CGFloat(fraction)
            // Approximate the theme's conical highlight only in local fallback.
            let count = max(1, Int(ceil(progress * 180)))
            let step = sweep * progress / CGFloat(count)
            let peak = 0.2 + 0.8 * min(1, progress * 2)
            ctx.saveGState()
            ctx.setShouldAntialias(false)
            for index in 0..<count {
                let angle = start + CGFloat(index) * step
                let t = (CGFloat(index) + 0.5) / CGFloat(count)
                let alpha = peak * (0.25 + 0.75 * progress * t) / (0.25 + 0.75 * progress)
                let path = UIBezierPath(arcCenter: CGPoint(x: box.midX, y: box.midY), radius: 227,
                                        startAngle: angle, endAngle: angle + step, clockwise: true)
                UIColor(white: 1, alpha: alpha).setStroke()
                path.lineWidth = 110
                path.stroke()
            }
            ctx.restoreGState()
        }
        track(1, active.withAlphaComponent(0.22))
        if progress > 0 { track(progress, active) }
        guard classic || name == "DigiBandTicks" else { return }
        for i in 0...80 {
            let angle = start + sweep * CGFloat(i) / 80
            func point(_ radius: CGFloat) -> CGPoint {
                CGPoint(x: box.midX + cos(angle) * radius, y: box.midY + sin(angle) * radius)
            }
            let major = i % 10 == 0
            let tick = UIBezierPath()
            tick.move(to: point(274))
            tick.addLine(to: point(major ? 256 : 265))
            tick.lineWidth = major ? 4 : 3
            let minor = paint(colors?["radial.secondaryRedlineTicks"]) ?? ink.withAlphaComponent(0.65)
            (major ? ink : minor).setStroke()
            tick.stroke()
            guard major else { continue }
            let v = gauge.maximum * Double(i) / 80
            guard i % 20 == 0, abs(v * 10 - (v * 10).rounded()) < 0.001 else { continue }
            label(String(format: v == v.rounded() ? "%.0f" : "%.1f", v),
                  at: point(221), size: 32, color: ink, limit: 86)
        }
    }

    private static func paint(_ string: String?) -> UIColor? {
        guard let string, string.count == 9, string.first == "#",
              let rgba = UInt32(string.dropFirst(), radix: 16) else { return nil }
        return UIColor(red: CGFloat(rgba >> 24) / 255, green: CGFloat(rgba >> 16 & 255) / 255,
                       blue: CGFloat(rgba >> 8 & 255) / 255, alpha: CGFloat(rgba & 255) / 255)
    }

    // For the local fallback only. The managed scene draws its own ticks.
    private static func drawSpeedScale(_ drawing: Drawing, panel: CGRect, band: Bool,
                                       color: UIColor, ink: UIColor) {
        let maximum = drawing.speedScale.rawValue
        let start = CGFloat.pi * 0.74, sweep = CGFloat.pi * 1.52
        let radius = min(panel.width, panel.height) / 2 - 18
        func point(_ t: CGFloat, inset: CGFloat = 0) -> CGPoint {
            if band {
                return CGPoint(x: panel.minX + 52 + (panel.width - 104) * t, y: panel.minY + 36 + inset)
            }
            let angle = start + sweep * t
            return CGPoint(x: panel.midX + cos(angle) * (radius - inset),
                           y: panel.midY + sin(angle) * (radius - inset))
        }
        func track(_ t: CGFloat, _ tint: UIColor) {
            let path = UIBezierPath()
            path.lineWidth = 14
            path.lineCapStyle = .round
            if band {
                path.move(to: point(0))
                path.addLine(to: point(t))
            } else {
                path.addArc(withCenter: CGPoint(x: panel.midX, y: panel.midY), radius: radius,
                            startAngle: start, endAngle: start + sweep * t, clockwise: true)
            }
            tint.setStroke()
            path.stroke()
        }
        track(1, ink.withAlphaComponent(0.2))
        if let value = drawing.speedScale.fraction(drawing.values.kmh), value > 0 {
            track(CGFloat(value), color)
        }
        for speed in stride(from: 0, through: maximum, by: 10) {
            let t = CGFloat(speed) / CGFloat(maximum)
            let major = speed == 0 || speed == maximum / 2 || speed == maximum
            let tick = UIBezierPath()
            tick.move(to: point(t, inset: 14))
            tick.addLine(to: point(t, inset: major ? 37 : 26))
            tick.lineWidth = major ? 5 : 3
            ink.setStroke()
            tick.stroke()
            if major {
                label(String(speed), at: point(t, inset: 62), size: 34, color: ink, limit: 90)
            }
        }
    }

    private static func drawSpeed(_ text: String, at point: CGPoint, ink: UIColor, theme: UltraTheme?) -> Bool {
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
    func render(_ drawing: Drawing) -> CIImage? { Self.render(drawing, theme: theme) }

    static func render(_ drawing: Drawing, theme: UltraTheme?) -> CIImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let selected = drawing.selection
        let layout = selected.layout
        let accent = selected.dark ? selected.palette.dark : selected.palette.light
        func fill(_ name: String) -> UIColor? {
            paint(selected.palette.fills?[name + (selected.dark ? ".darkMode" : ".lightMode")])
        }
        let color = (layout.name == "MapsMedia" ? fill("mapsMedia.primaryActive") : nil) ?? paint(accent) ?? .systemTeal
        let ink = fill(layout.name == "Modular" ? "modular.largeText" : "radial.largeText") ?? (selected.dark ? .white : .black)
        let backdrop = fill("radial.platter")?.withAlphaComponent(0.94) ?? UIColor(white: selected.dark ? 0.055 : 0.96, alpha: 0.94)
        let ring = theme.flatMap { UIImage(data: $0.ring) }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1920, height: 720), format: format)
        let image = renderer.image { rendererContext in
            func text(_ value: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, maxWidth: CGFloat = 580) {
                label(value, at: CGPoint(x: x, y: y), size: size, color: ink, limit: maxWidth)
            }
            let maps = layout.name == "MapsMedia"
            let band = layout.name.contains("Band") || layout.name == "Modular"
            let left = layout.dial(left: true), right = layout.dial(left: false)
            let speed = drawing.values.kmh.map { String($0) } ?? "—"
            let rows = drawing.values.displayRows
            let battery = drawing.values.charge.map { level in
                "battery." + String(((min(100, max(0, level)) + 12) / 25) * 25)
            } ?? "bolt"
            let icons = [battery, "road.lanes", "arrow.up.circle", "arrow.down.circle"]
            let radius: CGFloat = band ? 64 : 300
            let customRight = layout.rightInstrument != nil
            for panel in (customRight ? [left] : [left, right]) {
                let box = maps ? CGRect(x: panel.minX, y: panel.maxY - 180, width: panel.width, height: 180) : panel
                backdrop.setFill()
                UIBezierPath(roundedRect: box, cornerRadius: maps ? 52 : radius).fill()
                guard !maps else { continue }
                if panel == left, drawing.speedScale != .original {
                    drawSpeedScale(drawing, panel: panel, band: band, color: color, ink: ink)
                    continue
                }
                color.setStroke()
                let path = UIBezierPath()
                path.lineWidth = 12
                path.lineCapStyle = .round
                if band {
                    let y = panel.minY + 42
                    path.move(to: CGPoint(x: panel.minX + 52, y: y))
                    path.addLine(to: CGPoint(x: panel.maxX - 52, y: y))
                    if layout.name.hasSuffix("BandTicks") {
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
                if !drawSpeed(speed, at: center, ink: ink, theme: theme) { text(speed, center.x, center.y, 205) }
                text("km/h", left.midX, left.midY + 142, 57)
            }
            if customRight {
                drawInstruments(drawing, in: rendererContext.cgContext, native: false)
                return
            }
            if maps { drawWeather(drawing, in: rendererContext.cgContext, native: false) }
            for i in rows.indices where i < 2 || drawing.options.bottomPressure {
                let x = maps ? right.minX + 128 + CGFloat(i % 2) * 230 : right.midX - 178
                let y = maps ? right.maxY - 130 + CGFloat(i / 2) * 80 : right.midY - 148 + CGFloat(i) * 100
                let side: CGFloat = maps ? 42 : 58
                // Keep the same column center for both cards and dials. Wide
                // battery symbols need extra horizontal space, never a stretch.
                let slot = CGRect(x: x - side * 0.2, y: y - side / 2, width: side * 1.4, height: side)
                let config = UIImage.SymbolConfiguration(pointSize: side, weight: .medium)
                if let symbol = UIImage(systemName: icons[i], withConfiguration: config) {
                    let rect = AVMakeRect(aspectRatio: symbol.size, insideRect: slot)
                    symbol.withTintColor(color, renderingMode: .alwaysOriginal).draw(in: rect)
                }
                text(rows[i], x + (maps ? 136 : 225), y, maps ? 35 : 56,
                     maxWidth: maps ? 164 : 300)
            }
        }
        return image.cgImage.map { CIImage(cgImage: $0) }
    }
}
