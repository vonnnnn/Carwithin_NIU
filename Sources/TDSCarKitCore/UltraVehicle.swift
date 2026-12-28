import Foundation

/// Session-only speed, with no coordinates or history. Reject a late or invalid
/// fix without erasing a newer usable speed, but never extend that speed's TTL.
struct UltraSpeedSample {
    private(set) var timestamp: TimeInterval?
    private var speed = 0
    private(set) var accepted = 0

    static func mayUpdate(foreground: Bool, authorized: Bool, backgroundAllowed: Bool) -> Bool {
        authorized && (foreground || backgroundAllowed)
    }

    mutating func accept(metersPerSecond: Double, timestamp: TimeInterval, now: TimeInterval) {
        let kmh = metersPerSecond * 3.6
        guard kmh.isFinite, (0...300).contains(kmh), (0...5).contains(now - timestamp),
              timestamp > (self.timestamp ?? -.infinity) else { return }
        self.timestamp = timestamp
        speed = Int(kmh.rounded())
        accepted += 1
    }

    func value(at now: TimeInterval) -> Int? {
        guard let timestamp, (0...5).contains(now - timestamp) else { return nil }
        return speed
    }
}

/// Captured once per projection so the phone and the local scene agree.
/// The display range is independent of the measured speed's valid range.
enum UltraSpeedScale: Int, CaseIterable, Sendable {
    case original = 300, slow = 40, city = 60, urban = 80, road = 100, highway = 120

    static let preference = "ultraSpeedScale"
    static func load(_ defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.integer(forKey: preference)) ?? .original
    }

    var mph: Int { Int((Double(rawValue) / 1.609344).rounded()) }
    func fraction(_ kmh: Int?) -> Double? {
        guard let kmh, (0...300).contains(kmh) else { return nil }
        return min(1, Double(kmh) / Double(rawValue))
    }
}

enum UltraCenterReading: String, CaseIterable, Sendable {
    case battery, power, pressure
    static let preference = "ultraRightDial"
}

struct UltraDisplayOptions: Equatable, Sendable {
    enum Track: String, Sendable { case battery, power }
    enum Temperature: String, Sendable { case rear, battery, mos }
    enum Ambient: String, Sendable { case front, weather }
    enum Limit: Int, CaseIterable, Sendable { case low = 1200, medium = 2000, high = 3000 }
    var center: UltraCenterReading = .battery
    var track: Track = .battery
    var limit: Limit = .medium
    var temperature: Temperature = .rear
    var ambient: Ambient = .front
    var bottomPressure = true

    static let trackKey = "ultra.track"
    static let limitKey = "ultra.powerLimit"
    static let temperatureKey = "ultra.temperature"
    static let ambientKey = "ultra.ambient"
    static let bottomKey = "ultra.bottomPressure"
    static func load(_ d: UserDefaults = .standard) -> Self {
        Self(center: UltraCenterReading(rawValue: d.string(forKey: UltraCenterReading.preference) ?? "") ?? .battery,
             track: Track(rawValue: d.string(forKey: trackKey) ?? "") ?? .battery,
             limit: Limit(rawValue: d.integer(forKey: limitKey)) ?? .medium,
             temperature: Temperature(rawValue: d.string(forKey: temperatureKey) ?? "") ?? .rear,
             ambient: Ambient(rawValue: d.string(forKey: ambientKey) ?? "") ?? .front,
             bottomPressure: d.object(forKey: bottomKey) as? Bool ?? true)
    }
}

struct UltraRightInstrument: Equatable, Sendable {
    let battery: Int?
    let powerKW: Double?
    let dual: Bool
    let pressureAvailable: Bool
    let options: UltraDisplayOptions

    init(_ values: UltraReadings, dual: Bool, options: UltraDisplayOptions = .init()) {
        battery = values.charge.flatMap { (0...100).contains($0) ? $0 : nil }
        powerKW = values.powerWatts.flatMap { $0.isFinite ? $0 / 1000 : nil }
        self.dual = dual
        self.options = options
        pressureAvailable = values.hasPressure
    }

    var powerScale: Bool { dual || options.track == .power }
    var maximum: Double { powerScale ? Double(options.limit.rawValue) / 1000 : 100 }
    private var powerFraction: Double? { powerKW.map { min(1, abs($0) / maximum) } }
    var trackFraction: Double? {
        if !dual && powerScale { return powerFraction }
        return battery.map { Double($0) / 100 }
    }
    var bandFraction: Double? { dual ? powerFraction : nil }
    func center(_ preferred: UltraCenterReading) -> UltraCenterReading {
        if preferred == .pressure && pressureAvailable { return .pressure }
        if preferred == .power && powerKW != nil { return .power }
        if battery != nil { return .battery }
        if powerKW != nil { return .power }
        return pressureAvailable ? .pressure : .battery
    }
}

struct UltraReadings: Equatable, Sendable {
    var kmh: Int?
    var charge: Int?
    var range: Int?
    var front: Double?
    var rear: Double?

    // Keep historical readings out of the live values sent to the phone.
    // The cloud parser has already applied the vehicle and age checks.
    var previousFront: Double?
    var previousRear: Double?
    // Display only. Positive is discharge and negative is charging.
    var powerWatts: Double?
    var frontC: Double?
    var rearC: Double?
    var batteryC: Double?
    var mosC: Double?
    var weatherC: Double?
    var weatherCode: Int?

    func weatherSymbol(night: Bool) -> String? {
        guard let weatherCode else { return nil }
        switch weatherCode {
        case 0, 1: return night ? "moon.stars.fill" : "sun.max.fill"
        case 2: return night ? "cloud.moon.fill" : "cloud.sun.fill"
        case 3: return "cloud.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51, 53, 55, 56, 57: return "cloud.drizzle.fill"
        case 61, 63, 80, 81: return "cloud.rain.fill"
        case 65, 82: return "cloud.heavyrain.fill"
        case 66, 67: return "cloud.sleet.fill"
        case 71, 73, 75, 77, 85, 86: return "cloud.snow.fill"
        case 95, 96, 99: return "cloud.bolt.rain.fill"
        default: return nil
        }
    }
    var previousFrontC: Double?
    var previousRearC: Double?

    var hasPressure: Bool {
        [front, rear, previousFront, previousRear].contains { pressure($0) != nil }
    }
    func temperature(_ source: UltraDisplayOptions.Temperature) -> Double? {
        switch source {
        case .rear: return rearC ?? previousRearC
        case .battery: return batteryC
        case .mos: return mosC
        }
    }
    func outside(_ source: UltraDisplayOptions.Ambient) -> Double? {
        let tire = frontC ?? previousFrontC
        return source == .front ? tire ?? weatherC : weatherC ?? tire
    }

    private func pressure(_ bar: Double?) -> String? {
        guard let bar, bar.isFinite, (0...10).contains(bar) else { return nil }
        return String(format: "%.2f bar", bar)
    }

    var rows: [String] {
        return [charge.map { "\($0)%" } ?? "—", range.map { "\($0) km" } ?? "—",
                pressure(front) ?? "—", pressure(rear) ?? "—"]
    }

    var displayRows: [String] {
        var result = rows
        if front == nil, let value = pressure(previousFront) { result[2] = value }
        if rear == nil, let value = pressure(previousRear) { result[3] = value }
        return result
    }
}

/// One read-only plugin per verified receiver. The two wheels are informational
/// rows, never the front-left / front-right sensors of a four-wheel vehicle.
final class UltraVehicle {
    typealias Fields = [String: Any]
    private var values = [Int: AnyHashable]()
    private var subscriptions = Set<Int>()
    private var accessories = [Fields]()
    private let live = [3842, 3843, 1304, 1312, 1320, 1328]

    init(labels: [String], sample: UltraReadings, speedScale: UltraSpeedScale = .original) {
        values = readings(sample)
        func field(_ id: Int, _ type: Int, _ format: Int, _ fixed: AnyHashable? = nil, max: Int = 100) -> Fields {
            if let fixed { values[id] = fixed }
            var item: Fields = ["iid": id, "type": type, "format": format, "priority": 1,
                                "mutable": fixed == nil, "writable": false, "oemWritable": true]
            item["initialValue"] = values[id]?.base
            if format == 10 { item["maximumLength"] = 65535 }
            if format == 1 || format == 3 {
                item["minimumValue"] = 0
                item["maximumValue"] = max
                item["stepValue"] = 1
            }
            return item
        }
        func service(_ id: Int, _ type: Int, _ fields: [Fields]) -> Fields {
            ["iid": id, "type": type, "characteristics": fields]
        }
        let speed = service(3841, 0x1A000009, [
            field(3842, 0x30000046, 3, max: 300), field(3843, 0x30000047, 3, max: 186),
            field(3844, 0x30000048, 3, speedScale.rawValue, max: 300),
            field(3845, 0x30000049, 3, speedScale.mph, max: 186),
            field(3846, 0x46000002, 0, false)])
        var rows = [service(1297, 0x16000020, [
            field(1298, 0x30000019, 10, "CarWithin"), field(1299, 0x30000003, 1, 0),
            field(1300, 0x36000004, 10, "CarWithin")])]
        let symbols = ["battery.75", "road.lanes", "gauge", "gauge"]
        for (i, label) in labels.prefix(4).enumerated() {
            let id = 1301 + 8 * i
            rows.append(service(id, 0x16000015, [
                field(id+1, 0x30000019, 10, "CW\(i)"), field(id+2, 0x30000001, 10, label),
                field(id+3, 0x30000017, 10), field(id+4, 0x36000006, 1, 0),
                field(id+5, 0x3000005E, 10, symbols[i]), field(id+6, 0x30000003, 1, i),
                field(id+7, 0x36000028, 10, "CarWithin")]))
        }
        accessories = [["iid": 3840, "type": 0x09000001, "version": "1.0", "services": [speed]],
                       ["iid": 1280, "type": 0x05000001, "version": "1.0", "services": rows]]
    }

    var info: Fields {
        let config: Fields = ["name": "Communication Plug-in", "pluginID": 0, "accessories": accessories]
        return ["protocolVersion": "1.0", "pluginCount": 1, "pluginMapping": ["Communication Plug-in": 0], "pluginConfigs": [config]]
    }

    private func readings(_ sample: UltraReadings) -> [Int: AnyHashable] {
        var dict = [Int: AnyHashable]()
        if let speed = sample.kmh, (0...300).contains(speed) {
            dict[3842] = speed
            dict[3843] = Int((Double(speed) / 1.609344).rounded())
        }
        for (index, row) in sample.rows.enumerated() { dict[1304 + index * 8] = row }
        return dict
    }

    private func envelope(_ inner: Fields) throws -> Data {
        try UltraPack.encode(["pluginID": 0, "pluginData": try UltraPack.encode(inner)] as Fields)
    }

    func resetSubscriptions() { subscriptions.removeAll() }

    func receive(_ data: Data) throws -> Data? {
        let outer = try UltraPack.decode(data)
        guard outer["pluginID"] as? Int == 0, let payload = outer["pluginData"] as? Data else { return nil }
        let request = try UltraPack.decode(payload)
        guard let command = request["command"] as? String else { return nil }
        var reply = Fields()
        reply["transactionID"] = request["transactionID"]
        var errors = [Int: Int]()
        switch command {
        case "configRequest":
            reply["values"] = ["accessories": accessories]
            if request["transactionID"] == nil {
                reply["command"] = "configNotify"
                return try envelope(reply)
            }
        case "readRequest", "registerRequest", "unregisterRequest":
            let ids: [Int]
            if command != "readRequest", request["values"] as? String == "*" {
                ids = command == "registerRequest" ? Set(values.keys).union(live).sorted() : subscriptions.sorted()
            } else if let requested = request["values"] as? [Int], requested.count <= 512 {
                ids = requested
            } else { return nil }
            if command == "unregisterRequest" {
                subscriptions.subtract(ids)
                break
            }
            var result = [Int: Any]()
            for id in ids {
                if command == "registerRequest", live.contains(id) { subscriptions.insert(id) }
                if let value = values[id] { result[id] = value.base } else { errors[id] = -6727 }
            }
            reply["values"] = result
        case "writeRequest", "controlRequest":
            guard let fields = request["values"] as? UltraPack.Map else { return nil }
            for key in fields.keys {
                if let id = key.base as? Int { errors[id] = command == "controlRequest" ? -6735 : -6727 }
            }
        default: return nil
        }
        reply["command"] = String(command.dropLast(7)) + "Response"
        if !errors.isEmpty { reply["errors"] = errors }
        return try envelope(reply)
    }

    func update(_ sample: UltraReadings) throws -> Data? {
        let next = readings(sample)
        var changed = [Int: Any](), missing = [Int: Int]()
        for id in live where values[id] != next[id] {
            values[id] = next[id]
            guard subscriptions.contains(id) else { continue }
            if let value = next[id] { changed[id] = value.base } else { missing[id] = -6727 }
        }
        guard !changed.isEmpty || !missing.isEmpty else { return nil }
        var event: Fields = ["command": "updateNotify", "values": changed]
        if !missing.isEmpty { event["errors"] = missing }
        return try envelope(event)
    }
}
