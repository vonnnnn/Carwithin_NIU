import Foundation

/// Normalized coordinates are relative to the composed picture, with the origin at the top left.
enum UltraView: String, CaseIterable, Sendable {
    case main, cluster, pair

    func resolved(main: Bool, cluster: Bool) -> Self? {
        guard main else { return cluster && self != .main ? .cluster : nil }
        return cluster ? self : .main
    }

    // Keep the browser's 1920 x 720 stream stable across live changes. A stacked
    // pair is 4:3, occupying the center half of that canvas.
    func mainX(_ x: Double, browserCanvas: Bool) -> Double? {
        guard (0...1).contains(x), self != .cluster else { return nil }
        guard self == .pair && browserCanvas else { return x }
        return (0.25...0.75).contains(x) ? (x - 0.25) * 2 : nil
    }

    func mainY(_ y: Double) -> Double? {
        guard (0...1).contains(y) else { return nil }
        switch self {
        case .main: return y
        case .cluster: return nil
        case .pair: return y >= 0.5 ? 2 * y - 1 : nil
        }
    }
}

/// Scoped to a single manual start. Never replace the saved CarPlay preference.
enum UltraAttempt: Sendable {
    case managed, plugin, standard

    var next: Self? {
        switch self {
        case .managed: return .plugin
        case .plugin: return .standard
        case .standard: return nil
        }
    }

    static func stalled(mapBytes: Int, emptyRecords: Int, mainStarted: Bool, uiRequested: Bool,
                        presented: Bool) -> Bool {
        // Only the observed idle 111 stream. Partial headers, configuration
        // payloads and any progress on 110 or uiSync must prevent a restart.
        emptyRecords >= 2 && mapBytes == emptyRecords * 128 && !mainStarted && !uiRequested && !presented
    }
}

/// Physical panel names belong to the installed theme. Video streams and HID
/// use stable receiver UUIDs even when a theme has the same display names.
enum UltraProfile {
    static func enabled(_ offer: [String], installed: Bool, canDecodeHEVC: Bool,
                        attempt: UltraAttempt = .managed) -> [String] {
        guard attempt != .standard else { return [] }
        var result = [String]()
        let native = installed && canDecodeHEVC && offer.contains("uiSync") && offer.contains("hevc")
        if native { result += ["uiSync", "hevc"] }
        if (native || !installed) && offer.contains("vehicleStateProtocol") { result.append("vehicleStateProtocol") }
        return result
    }

    static func modes(_ original: [String: Any], attempt: UltraAttempt) -> [String: Any] {
        switch attempt {
        case .managed:
            return ["resources": [[String: Int]](), "appStates": [[String: Int]]()]
        case .plugin:
            var result = original
            var owners = [["resourceID": 1, "permanentEntity": 2, "takeConstraint": 100, "borrowConstraint": 100]]
            if let resources = original["resources"] as? [[String: Any]],
               resources.contains(where: { $0["resourceID"] as? Int == 2 }) {
                owners.append(["resourceID": 2, "permanentEntity": 1])
            }
            result["initialPermanentEntity"] = owners
            return result
        case .standard: return original
        }
    }

    static func panels(_ displays: [[String: Any]], center: String, cluster: String,
                       attempt: UltraAttempt = .managed) -> [[String: Any]] {
        guard attempt != .standard else { return [] }
        guard !center.isEmpty, !cluster.isEmpty, center != cluster else { return [] }
        var result = [[String: Any]]()
        var ids = Set<UUID>()
        for type in [110, 111] {
            guard let display = displays.first(where: { $0["type"] as? Int == type }),
                  let id = display["uuid"] as? String, let uuid = UUID(uuidString: id),
                  ids.insert(uuid).inserted else { return [] }
            var panel = display.filter { ["widthPixels", "heightPixels", "widthPhysical", "heightPhysical"].contains($0.key) }
            panel["uid"] = type == 110 ? center : cluster
            var properties = attempt == .managed ? ["DPManaged"] : []
            if type == 111 {
                properties.append("showsInstruments")
                if attempt == .plugin {
                    let plugin: [String: Any] = ["uid": cluster, "videoStreams": [id]]
                    panel["displayPlugins"] = [plugin]
                }
            }
            panel["properties"] = properties
            let stream: [String: Any] = ["uuid": id, "originXPixels": 0, "originYPixels": 0, "zIndex": 0]
            panel["initialVideoStreams"] = [stream]
            result.append(panel)
        }
        return result
    }
}

struct UltraLayout: Codable, Equatable, Sendable {
    struct Palette: Codable, Equatable, Sendable {
        let id: String
        let light: String
        let dark: String
        var fills: [String: String]? = nil
    }
    let id: String
    let name: String
    let active: [String: String]
    let palettes: [Palette]
    // Optional for themes cached before zone geometry was retained.
    var zones: [String: CGRect]? = nil

    static func zone(_ frame: [[Double]]) -> CGRect? {
        guard frame.count == 2, frame[0].count == 2, frame[1].count == 2 else { return nil }
        let x = frame[0][0], y = frame[0][1], w = frame[1][0], h = frame[1][1]
        guard x >= 0, y >= 0, w > 0, h > 0, x + w <= 1920, y + h <= 720 else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    var mapRect: CGRect {
        zones?["DCA_Map"] ?? (name == "MapsMedia" ? CGRect(x: 0, y: 0, width: 1920, height: 720)
            : CGRect(x: 660, y: 120, width: 600, height: 480))
    }
    func dial(left: Bool) -> CGRect {
        if let frame = zones?[left ? "Speedometer" : "Tachometer"] ?? zones?[left ? "Left" : "Right"] {
            return frame
        }
        let height = name == "Modular" ? 554 : name == "MapsMedia" ? 574 : 600
        return CGRect(x: left ? 30 : 1290, y: height == 600 ? 30 : 46, width: 600, height: height)
    }
}

struct UltraSelection: Equatable, Sendable {
    var layout: UltraLayout
    var palette: UltraLayout.Palette
    var dark: Bool
}

/// A fresh state machine is required for each UI synchronization connection.
struct UltraSync {
    private typealias Fields = [String: Any]
    private var session = 0, tx = 1, rx = 0
    private var phoneID: Any?
    private var waiting = false
    private(set) var ready = false
    private let layouts: [UltraLayout]
    private(set) var selected: UltraSelection
    private let automaticDark: Bool
    private let drivesCluster: Bool

    init(layouts: [UltraLayout], selection: UltraSelection, drivesCluster: Bool = true) {
        self.drivesCluster = drivesCluster
        self.layouts = layouts
        selected = selection
        automaticDark = selection.dark
    }

    private static func plist(_ data: Data) throws -> Fields {
        guard data.count < 131072, data.starts(with: "bplist00".utf8),
              let fields = try PropertyListSerialization.propertyList(from: data, format: nil) as? Fields
        else { throw ProtocolError.malformed("UI sync plist") }
        return fields
    }

    private mutating func packet(_ panel: UltraPack.Map, _ kind: Int, version: Int? = nil,
                                 command: Int? = nil, content: Fields = [:]) throws -> Data {
        var frame = panel
        var header: Fields = ["type": kind, "ssn": session, "psn": tx, "asn": rx]
        tx += 1
        if let version {
            header["version"] = version
            if version == 2 { header["id"] = phoneID }
        }
        if let command {
            let payload: Fields = ["type": command, "data": content]
            header["data"] = try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
        }
        frame["data"] = try PropertyListSerialization.data(fromPropertyList: header, format: .binary, options: 0)
        return try UltraPack.encode(frame)
    }

    /// A channel brings up each display independently. Retries advance the
    /// session number so a delayed completion cannot acknowledge a new reset.
    mutating func begin(display: String) throws -> Data {
        session += 1
        tx = 1
        rx = 0
        waiting = true
        ready = false
        return try packet(["displayUUID": display], 0, version: 2)
    }

    mutating func receive(_ message: Data) throws -> [Data] {
        try receive(panel: UltraPack.decode(message))
    }

    mutating func receive(panel envelope: UltraPack.Map) throws -> [Data] {
        guard let display = envelope["displayUUID"] as? String, !display.isEmpty,
              let body = envelope["data"] as? Data else { return [] }
        let panel: UltraPack.Map = ["displayUUID": display]
        let header = try Self.plist(body)
        guard let type = header["type"] as? Int else { return [] }
        if type == 0 {
            if waiting { return [] }
            phoneID = header["id"]
            return [try begin(display: display)]
        }
        guard header["ssn"] as? Int == session, session > 0 else { return [] }
        let sequence = header["psn"] as? Int ?? 0
        if type == 1 && waiting {
            guard sequence >= 0, sequence < Int.max else { return [] }
            ready = true
            waiting = false
            rx = sequence
            let version = min(2, max(1, header["version"] as? Int ?? 1))
            phoneID = header["id"] ?? phoneID
            if !drivesCluster { return [try packet(panel, 1, version: version)] }
            let layout: Fields = ["layoutID": selected.layout.id, "paletteID": selected.palette.id,
                                  "activeComponents": selected.layout.active, "appearanceMode": selected.dark ? 1 : 0,
                                  "fadeInNewLayout": true, "fadeOutOldLayout": true]
            return try [packet(panel, 1, version: version), packet(panel, 2, command: 17, content: ["allow": true]),
                        packet(panel, 2, command: 5, content: layout), packet(panel, 2, command: 7, content: ["tokenID": 4711])]
        }
        guard ready, type == 2 || type == 3 else { return [] }
        guard sequence > 0, sequence < Int.max else { return [] }
        if sequence > rx && sequence - rx > 1 { return [try begin(display: display)] }
        let duplicate = sequence <= rx
        rx = max(rx, sequence)
        guard type == 2 else { return [] }
        var replies = [Data]()
        if header["noAck"] as? Bool != true { replies.append(try packet(panel, 3)) }
        guard drivesCluster, !duplicate, let bytes = header["data"] as? Data else { return replies }
        let command = try Self.plist(bytes)
        let values = command["data"] as? Fields ?? [:]
        switch command["type"] as? Int {
        case 3, 16:
            let id = (values["layoutID"] ?? values["layoutIdentifier"]) as? String
            let palette = (values["paletteID"] ?? values["paletteIdentifier"]) as? String
            if id != nil || palette != nil,
               let layout = layouts.first(where: { $0.id == (id ?? selected.layout.id) }),
               let color = layout.palettes.first(where: { $0.id == (palette ?? selected.palette.id) }) ?? layout.palettes.first {
                selected.layout = layout
                selected.palette = color
            }
        case 19:
            if let mode = values["preference"] as? Int, (0...2).contains(mode) {
                selected.dark = mode == 0 ? automaticDark : mode == 2
            }
        case 8: replies.append(try packet(panel, 2, command: 7, content: ["tokenID": 4711]))
        default: break
        }
        return replies
    }
}
