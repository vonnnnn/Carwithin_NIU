import Foundation
import CoreFoundation

/// Normalized coordinates are relative to the composed picture, with the origin at the top left.
enum UltraView: String, CaseIterable, Sendable {
    case main, cluster, pair, separate

    static let preference = "ultraPresentation"
    static func load(_ defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: preference) ?? "") ?? .cluster
    }

    func resolved(main: Bool, cluster: Bool) -> Self? {
        // Separate never routes the interactive phone screen to an external sink.
        if self == .separate { return cluster ? .separate : nil }
        guard main else { return cluster && self != .main ? .cluster : nil }
        return cluster ? self : .main
    }

    func touchTarget(local: Bool) -> Self {
        self == .separate ? (local ? .main : .cluster) : self
    }

    // Keep the browser's 1920 x 720 stream stable across live changes. A stacked
    // pair is 4:3, occupying the center half of that canvas.
    func mainX(_ x: Double, browserCanvas: Bool) -> Double? {
        guard (0...1).contains(x), self != .cluster, self != .separate else { return nil }
        guard self == .pair && browserCanvas else { return x }
        return (0.25...0.75).contains(x) ? (x - 0.25) * 2 : nil
    }

    func mainY(_ y: Double) -> Double? {
        guard (0...1).contains(y) else { return nil }
        switch self {
        case .main: return y
        case .cluster, .separate: return nil
        case .pair: return y >= 0.5 ? 2 * y - 1 : nil
        }
    }
}

/// Session preference for the main display only. The phone chooses the actual
/// dock location. The instrument stream always keeps its original contract.
enum UltraMainBar: String, Sendable {
    case factory, sidebar

    static let preference = "ultraMainBar"
    static func load(_ defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: preference) ?? "") ?? .factory
    }
}

/// Scoped to a single manual start. Never replace the saved CarPlay preference.
enum UltraAttempt: String, Sendable {
    case managed, local

    static let preference = "ultraStartupProfile"

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        guard let raw = defaults.string(forKey: preference) else { return .managed }
        if let current = Self(rawValue: raw) { return current }
        // Normalize a retired choice before the settings picker reads it.
        defaults.set(Self.managed.rawValue, forKey: preference)
        return .managed
    }

    var next: Self? {
        switch self {
        case .managed: return .local
        case .local: return nil
        }
    }

    // Local composition can use a live main frame in the instrument map area
    // while the phone has no secondary video. Never report a synthetic first frame.
    func resolvedView(_ requested: UltraView, main: Bool, cluster: Bool, hasLayout: Bool) -> UltraView? {
        let localPanel = self == .local && hasLayout && main
        return requested.resolved(main: main, cluster: cluster || localPanel)
    }

    // 2 is the accessory. Return only its own permanent screen, never
    // borrowed UI, audio, or a resource already handed to the controller.
    static func releaseScreen(_ resource: [String: Any]) -> [String: Any]? {
        guard resource["resourceID"] as? Int == 1, resource["entity"] as? Int == 2,
              resource["permanentEntity"] as? Int == 2 else { return nil }
        return ["type": "changeModes", "params": ["resources": [["resourceID": 1, "transferType": 2]]]]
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
        guard attempt != .local else { return [] }
        var result = [String]()
        let native = installed && canDecodeHEVC && offer.contains("uiSync") && offer.contains("hevc")
        if native { result += ["uiSync", "hevc"] }
        if !installed && offer.contains("vehicleStateProtocol") {
            result.append("vehicleStateProtocol")
        }
        return result
    }

    static func streamID(isIAP: Bool, reserved: Bool, ordinal: Int) -> Int {
        isIAP ? 1 : ordinal + (reserved ? 1 : 0)
    }

    static func modes(_ original: [String: Any], attempt: UltraAttempt,
                      mainBar: UltraMainBar = .factory) -> [String: Any] {
        // A standard main screen needs the normal screen and audio resources.
        if mainBar == .sidebar { return original }
        switch attempt {
        case .managed:
            return ["resources": [[String: Int]](), "appStates": [[String: Int]]()]
        case .local: return original
        }
    }

    static func panels(_ displays: [[String: Any]], center: String, cluster: String,
                       attempt: UltraAttempt = .managed, mainBar: UltraMainBar = .factory) -> [[String: Any]] {
        guard attempt != .local else { return [] }
        guard !center.isEmpty, !cluster.isEmpty, center != cluster else { return [] }
        var result = [[String: Any]]()
        var ids = Set<UUID>()
        for type in [110, 111] {
            guard let display = displays.first(where: { $0["type"] as? Int == type }),
                  let id = display["uuid"] as? String, let uuid = UUID(uuidString: id),
                  ids.insert(uuid).inserted else { return [] }
            var panel = display.filter { ["widthPixels", "heightPixels", "widthPhysical", "heightPhysical"].contains($0.key) }
            panel["uid"] = type == 110 ? center : cluster
            let mainProperties: [String] = mainBar == .factory ? ["DPManaged"] : []
            panel["properties"] = type == 111 ? ["DPManaged", "showsInstruments"] : mainProperties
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

    // Imports saved before the remote/local split retained all component IDs.
    // The five verified packages share these nine DCA_Map zone IDs.
    private static let legacyMapZones: Set<String> = [
        "0B64D0E5-D130-5269-A668-DBF46FEBB017",
        "1839387C-CF95-5D87-B686-7E8501ECE674",
        "1C412727-9AB4-5CAF-BD97-A216D01A1E8D",
        "3CCC25DD-EC03-58C7-AAB2-2CFAA8FC2994",
        "9A37CE0F-197C-5087-8734-466801532847",
        "BC653D68-76F1-5FC2-B2D5-2F1B78E72C90",
        "D6E7BC4C-744C-5944-BA96-8F578A31ED6D",
        "DB170A70-866D-5F17-BAC4-3804C5DCB470",
        "F0786093-7DEF-5F93-A171-2839E58C7EB4"
    ]
    var remoteComponents: [String: String] {
        if active.count <= 1 { return active }
        return active.filter { Self.legacyMapZones.contains($0.key) }
    }

    var mapRect: CGRect {
        if let map = zones?["DCA_Map"] { return map }
        if name.hasPrefix("Single") { return CGRect(x: 1290, y: 30, width: 600, height: 600) }
        return name == "MapsMedia" ? CGRect(x: 0, y: 0, width: 1920, height: 720)
            : CGRect(x: 660, y: 120, width: 600, height: 480)
    }
    // Only the locally composed secondary stream can negotiate its own
    // aspect ratio. The main video and the final canvas stay 1920 × 720.
    var localMapSize: CGSize? {
        let zone = mapRect
        guard zone.width == 600 else { return nil }
        if zone.height == 480 { return CGSize(width: 800, height: 640) }
        if zone.height == 600 { return CGSize(width: 800, height: 800) }
        return nil
    }

    func localMapCrop(_ frame: CGRect, mode: CarPlayClusterMode) -> CGRect {
        // Some senders reuse the main canvas. Keep its entire height and
        // trim the sides only for a dedicated, map-only secondary feed.
        guard localMapSize != nil, mode == .map || mode == .custom, frame.height > 0 else { return frame }
        let width = frame.height * mapRect.width / mapRect.height
        guard width < frame.width else { return frame }
        return CGRect(x: frame.midX - width / 2, y: frame.minY, width: width, height: frame.height)
    }

    // Only replace the right instrument in the known two-dial layouts.
    // A Single layout uses that same space for navigation.
    var rightInstrument: CGRect? {
        guard ["Cobranded", "DigiRing", "DigiBand", "DigiBandTicks", "Modular"].contains(name) else { return nil }
        let box = dial(left: false)
        guard box.width >= 500, box.height >= 500, !box.intersects(mapRect) else { return nil }
        return box
    }

    // CarDDP panel-local coordinates shared by the five factory packages.
    // Use the drive-mode row on round dials so the center readout stays free.
    var weatherSlot: CGRect? {
        let right = dial(left: false)
        let slot: CGRect
        switch name {
        case "Cobranded", "DigiRing", "DigiBand", "DigiBandTicks":
            slot = CGRect(x: 205, y: name == "Cobranded" ? 372.5 : 380.5, width: 190, height: 43)
        case "Modular":
            slot = CGRect(x: 32, y: 221.1953125, width: 72, height: 72)
        case "MapsMedia":
            slot = CGRect(x: 32, y: 468, width: 72, height: 106)
        default: return nil
        }
        let frame = slot.offsetBy(dx: right.minX, dy: right.minY)
        guard right.contains(frame), name == "MapsMedia" || rightInstrument != nil else { return nil }
        return frame
    }

    func dial(left: Bool) -> CGRect {
        if name.hasPrefix("Single") {
            return CGRect(x: left ? 660 : 30, y: 30, width: 600, height: 600)
        }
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


struct UltraCenterSample {
    private(set) var minimum = 255
    private(set) var maximum = 0
    mutating func add(_ value: Int) {
        minimum = min(minimum, value)
        maximum = max(maximum, value)
    }
    var blank: Bool { maximum >= minimum && maximum - minimum <= 6 }
}

/// Only the primary center-console layout is a home screen. The other
/// declaration in these packages is a temporary settings/camera overlay.
struct UltraConsoleProfile: Codable, Equatable, Sendable {
    let id, name, palette: String
    let palettes: [String]
    let requiresDark: Bool
}

/// State for Center_Display only. A transport ACK does not confirm the layout.
/// The phone paints this screen into 110. Its metadata must never update 111.
struct UltraConsole {
    typealias Fields = [String: Any]
    struct Reply {
        let type: Int
        let fields: Fields
    }
    private struct Event {
        let type: Int
        let pts: Double?
        let palette: String?
        let mode: Int?
        let marker: Bool?
        let regions: Int?
    }
    let profile: UltraConsoleProfile
    private(set) var palette: String
    private var targetDark: Bool
    private var preference = 0
    private(set) var confirmed = false
    private(set) var transitioning = false
    private(set) var token: Int
    private(set) var ownsFocus = true
    private var marker = false
    private var pending = [Event]()
    private var lastPTS: Double?
    private var lastMetadataPTS: Double?
    private(set) var regions = 0
    private(set) var rejected = 0
    private(set) var requests = 0
    private var requested = false
    var dark: Bool { profile.requiresDark || preference == 2 || (preference == 0 && targetDark) }
    var status: String {
        "layout=\(profile.name)/\(palette) dark=\(dark ? 1 : 0) confirmed=\(confirmed ? 1 : 0) " +
        "focus=\(ownsFocus ? "local" : "phone") transition=\(transitioning ? 1 : 0) " +
        "regions=\(regions) queued=\(pending.count) requests=\(requests) rejected=\(rejected)"
    }

    init(profile: UltraConsoleProfile, dark: Bool) {
        self.profile = profile
        palette = profile.palette
        targetDark = dark
        token = Int.random(in: 1...10_000)
    }

    mutating func reset(dark: Bool) {
        let old = token
        self = Self(profile: profile, dark: dark)
        if old == token { token = old % 10_000 + 1 }
    }

    mutating func request(allow: Bool) -> [Reply] {
        requests += 1
        requested = true
        var replies = [Reply(type: 5, fields: [
            "layoutID": profile.id, "paletteID": palette, "appearanceMode": dark ? 1 : 0,
            "activeComponents": [String: String](), "fadeInNewLayout": true, "fadeOutOldLayout": true
        ])]
        if allow { replies.append(Reply(type: 17, fields: ["allow": true])) }
        return replies
    }

    mutating func giveFocus() -> [Reply] {
        guard ownsFocus else { return [] }
        ownsFocus = false
        return [Reply(type: 7, fields: ["tokenID": token])]
    }

    private mutating func reject() -> [Reply] {
        rejected += 1
        return []
    }

    // PropertyListSerialization bridges booleans and numbers through NSNumber.
    private func integer(_ item: Any?) -> Int? {
        guard let n = item as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: n.objCType)) else { return nil }
        return item as? Int
    }

    mutating func receive(_ type: Int, _ data: Fields) -> [Reply] {
        switch type {
        case 5:
            return request(allow: false)
        case 7, 8:
            guard integer(data["tokenID"]) == token else { return reject() }
            if type == 8 { return ownsFocus ? giveFocus() : reject() }
            guard !ownsFocus else { return reject() }
            ownsFocus = true
        case 16:
            guard data["layoutIdentifier"] as? String == profile.id,
                  let id = data["paletteIdentifier"] as? String, profile.palettes.contains(id)
            else { return reject() }
            palette = id
        case 18:
            guard let mode = integer(data["appearanceMode"]), (0...1).contains(mode) else { return reject() }
            targetDark = mode == 1
        case 19:
            guard let value = integer(data["preference"]), (0...2).contains(value) else { return reject() }
            preference = value
        case 1, 2, 3, 4, 6, 9:
            guard pending.count < 512 else { return reject() }
            let pts = (data["pts"] as? NSNumber)?.doubleValue
            if data["pts"] != nil {
                guard let pts, pts.isFinite, pts >= 0, pts < 9e12 else { return reject() }
            }
            let mode = integer(data["appearanceMode"])
            let color = data["paletteID"] as? String
            if type == 3 || type == 6 {
                guard data["layoutID"] as? String == profile.id else { return reject() }
                if data["paletteID"] != nil && !profile.palettes.contains(color ?? "") { return reject() }
                if data["appearanceMode"] != nil && !(0...1).contains(mode ?? -1) { return reject() }
                if type == 6 && !transitioning && !pending.contains(where: { $0.type == 3 }) {
                    guard requested, data["activeComponents"] != nil, color != nil, mode != nil
                    else { return reject() }
                }
            }
            // The verified Wallpaper layout has no remote component zones.
            for key in ["activeComponents", "targetComponents"] where data[key] != nil {
                guard (data[key] as? Fields)?.isEmpty == true else { return reject() }
            }
            let count = (data["regions"] as? Fields)?.count ?? (data["regions"] as? [Any])?.count
            if type == 2 {
                guard let pts, pts > 0, pts >= (lastMetadataPTS ?? 0), count != nil else { return reject() }
                lastMetadataPTS = pts
            }
            let flag = data["isTransitioning"] as? Bool
            if type == 9 {
                guard let value = data["isTransitioning"] as? NSNumber,
                      CFGetTypeID(value) == CFBooleanGetTypeID() else { return reject() }
                if flag == false { lastMetadataPTS = nil }
            }
            pending.append(Event(type: type, pts: pts, palette: color, mode: mode, marker: flag, regions: count))
            // Late messages can refer to the last picture of a static screen.
            if let lastPTS { frame(lastPTS) }
        default: break
        }
        return []
    }

    mutating func frame(_ seconds: Double?) {
        if let seconds {
            guard seconds.isFinite, seconds >= 0 else { return }
            lastPTS = seconds
        }
        while let next = pending.first {
            if let pts = next.pts {
                guard let seconds, pts < seconds + 1.0 / 30 else { break }
            }
            pending.removeFirst()
            if next.type == 9 { marker = next.marker == true; continue }
            guard marker || next.type == 6 else { rejected += 1; continue }
            if let count = next.regions { regions = count }
            if next.type == 3 || next.type == 6 {
                if next.type == 6 && !transitioning && !requested { rejected += 1; continue }
                if let color = next.palette { palette = color }
                if let mode = next.mode { targetDark = mode == 1 }
                transitioning = next.type == 3
                confirmed = next.type == 6
                if confirmed { requested = false }
            }
        }
    }
}

/// Measures new decoded instrument pictures, not repeats of the same local
/// composite. A single requested keyframe does not prove live motion resumed.
struct UltraInstrumentProgress {
    enum Action: Equatable {
        case none, resumed, request(rebuild: Bool)
    }
    private let opened: TimeInterval
    private var nextRequest: TimeInterval
    private var awaitingPicture = false
    private var lastChecked: TimeInterval?
    private var liveChecks = 0
    private(set) var attempts = 0

    init(now: TimeInterval) {
        opened = now
        nextRequest = now + 6
    }

    mutating func check(now: TimeInterval, received: TimeInterval?, decoded: TimeInterval?,
                        canRequest: Bool) -> Action {
        let latest = max(opened, decoded ?? opened)
        if let decoded, decoded >= opened, decoded > (lastChecked ?? -.infinity),
           now - decoded < 6 {
            lastChecked = decoded
            liveChecks += 1
            if liveChecks >= 2 {
                attempts = 0
                nextRequest = decoded + 6
            }
            if awaitingPicture {
                awaitingPicture = false
                return .resumed
            }
        } else { liveChecks = 0 }
        guard now - latest >= 6, now >= nextRequest, canRequest else { return .none }
        attempts += 1
        nextRequest = now + (attempts == 1 ? 10 : attempts == 2 ? 20 : 60)
        awaitingPicture = true
        liveChecks = 0
        // A static or silent upstream is not a decoder failure.
        let stalled = received.map { $0 > latest && now - $0 < 6 } ?? false
        return .request(rebuild: stalled && attempts >= 2)
    }
}

/// Loading the first scene frame and failing to render it are distinct.
/// A delayed transport handshake does not imply a failed theme renderer.
enum UltraOverlaySource: Equatable {
    case waiting, factory, local

    static func resolve(managed: Bool, frame: Bool, failed: Bool) -> Self {
        guard managed else { return .local }
        if frame { return .factory }
        return failed ? .local : .waiting
    }
}

struct UltraManagedFallback {
    private var waitingSince: TimeInterval?

    // Never advance protocol state here. This only authorizes local paint
    // while the independent display handshake continues in the background.
    mutating func active(at now: TimeInterval, eligible: Bool, synchronized: Bool,
                         main: Bool, cluster: Bool) -> Bool {
        guard eligible, main || cluster, !synchronized || !cluster else {
            waitingSince = nil
            return false
        }
        let start = waitingSince ?? now
        waitingSince = start
        return now - start >= 1.5
    }
}

/// Each physical display has a fresh state machine per UI connection.
struct UltraSync {
    private typealias Fields = [String: Any]
    private var session = 0, tx = 1, rx = 0
    private var phoneID: Any?
    private var waiting = false
    private let acceptPeerReset: Bool
    private let requiresDark: Bool
    private var peerAnswer: Data?
    private var pendingReset: Data?
    private(set) var mapConfirmed = false
    private(set) var mapRequestID = 0
    private var pendingMap: (sequence: Int, packet: Data)?
    private var mapRetried = false
    var awaitingPeerConfirmation: Bool { peerAnswer != nil }
    var pendingClusterHandshake: Data? {
        guard drivesCluster, waiting, !ready else { return nil }
        return peerAnswer ?? pendingReset
    }
    private(set) var ready = false
    private let layouts: [UltraLayout]
    private(set) var selected: UltraSelection
    private let automaticDark: Bool
    private let drivesCluster: Bool
    private(set) var console: UltraConsole?
    private(set) var lastConsoleCommand: Int?
    // Optional trace only. No peer identifiers or message bodies leave the parser.
    private(set) var clusterTrace: String?
    var sessionNumber: Int { session }

    init(console profile: UltraConsoleProfile, selection: UltraSelection) {
        self.init(layouts: [], selection: selection, drivesCluster: false)
        console = UltraConsole(profile: profile, dark: selection.dark)
    }

    private mutating func encode(_ replies: [UltraConsole.Reply], display: String) throws -> [Data] {
        var result = [Data]()
        for reply in replies {
            result.append(try packet(["displayUUID": display], 2, command: reply.type, content: reply.fields))
        }
        return result
    }

    mutating func consoleFrame(_ seconds: Double?) { console?.frame(seconds) }

    mutating func refreshConsole(display: String, layout: Bool) throws -> [Data] {
        guard ready, console != nil else { return [] }
        var replies = layout ? console?.request(allow: true) ?? [] : []
        replies += console?.giveFocus() ?? []
        return try encode(replies, display: display)
    }

    init(layouts: [UltraLayout], selection: UltraSelection, drivesCluster: Bool = true,
         acceptPeerReset: Bool = false, requiresDark: Bool = false) {
        self.requiresDark = requiresDark && drivesCluster
        self.acceptPeerReset = acceptPeerReset && drivesCluster
        self.drivesCluster = drivesCluster
        self.layouts = layouts
        selected = selection
        automaticDark = selection.dark
        if self.requiresDark { selected.dark = true }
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

    // Give a silent panel a fresh session at 1 s and 6 s. At 3 s replay the
    // pending packet so a slow response to the second attempt remains valid.
    mutating func bootstrapCluster(display: String, attempt: Int) throws -> Data? {
        guard drivesCluster, !ready, (1...4).contains(attempt) else { return nil }
        return try retryClusterReset(display: display, renew: attempt == 2 || attempt == 4)
    }

    // A retry after a short delay should not discard a late phone response.
    mutating func retryClusterReset(display: String, renew: Bool) throws -> Data {
        if let peerAnswer { return peerAnswer }
        if !renew, waiting, let pendingReset { return pendingReset }
        return try begin(display: display)
    }

    private mutating func mapRequest(_ panel: UltraPack.Map) throws -> Data {
        let layout: Fields = ["layoutID": selected.layout.id, "paletteID": selected.palette.id,
                              "activeComponents": selected.layout.remoteComponents,
                              "appearanceMode": selected.dark ? 1 : 0,
                              "fadeInNewLayout": true, "fadeOutOldLayout": true]
        let sequence = tx
        let request = try packet(panel, 2, command: 5, content: layout)
        pendingMap = (sequence, request)
        mapConfirmed = false
        mapRetried = false
        mapRequestID &+= 1
        return request
    }

    mutating func retryMapIfNeeded(_ requestID: Int) -> Data? {
        guard drivesCluster, ready, requestID == mapRequestID, !mapConfirmed,
              !mapRetried, let pendingMap else { return nil }
        mapRetried = true
        return pendingMap.packet
    }

    /// A channel brings up each display independently. Retries advance the
    /// session number so a delayed completion cannot acknowledge a new reset.
    mutating func begin(display: String) throws -> Data {
        let dark = automaticDark
        console?.reset(dark: dark)
        if let peerAnswer { return peerAnswer }
        session = session == Int.max ? 1 : session + 1
        tx = 1
        rx = 0
        waiting = true
        ready = false
        pendingMap = nil
        mapConfirmed = false
        let reset = try packet(["displayUUID": display], 0, version: 2)
        pendingReset = reset
        return reset
    }

    mutating func receive(_ message: Data) throws -> [Data] {
        try receive(panel: UltraPack.decode(message))
    }

    mutating func receive(panel envelope: UltraPack.Map) throws -> [Data] {
        lastConsoleCommand = nil
        clusterTrace = nil
        guard let display = envelope["displayUUID"] as? String, !display.isEmpty,
              let body = envelope["data"] as? Data else { return [] }
        let panel: UltraPack.Map = ["displayUUID": display]
        let header = try Self.plist(body)
        guard let type = header["type"] as? Int else { return [] }
        if drivesCluster && (type == 0 || type == 1 || !ready) {
            let ssn = header["ssn"] as? Int ?? -1
            let psn = header["psn"] as? Int ?? -1
            let version = header["version"] as? Int ?? 1
            clusterTrace = "type=\(type) ssn=\(ssn) expected=\(session) psn=\(psn) v=\(version)"
        }
        if acceptPeerReset, type == 0 || type == 1, (header["version"] as? Int ?? 1) >= 2,
           let known = phoneID as? NSObject, !known.isEqual(header["id"]) { return [] }
        if type == 0 {
            // Like xcertplay iAP2-rewrite, keep a peer-initiated exchange in
            // the peer's session. Retries must not invalidate a late completion.
            if acceptPeerReset, session > 0, let ssn = header["ssn"] as? Int, ssn > 0,
               let psn = header["psn"] as? Int, psn > 0, psn < Int.max {
                if session == ssn, rx == psn, let peerAnswer { return [peerAnswer] }
                if session != ssn { tx = 1 }
                pendingMap = nil
                mapConfirmed = false
                pendingReset = nil
                session = ssn
                rx = psn
                ready = false
                waiting = true
                phoneID = header["id"] ?? phoneID
                let version = min(2, max(1, header["version"] as? Int ?? 1))
                let answer = try packet(panel, 1, version: version)
                peerAnswer = answer
                return [answer]
            }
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
            if !drivesCluster {
                let ack = try packet(panel, 1, version: version)
                let initial = console?.request(allow: true) ?? []
                return try [ack] + encode(initial, display: display)
            }
            pendingReset = nil
            let confirmation = peerAnswer == nil ? [try packet(panel, 1, version: version)] : []
            peerAnswer = nil
            let request = try mapRequest(panel)
            let allow = try packet(panel, 2, command: 17, content: ["allow": true])
            let focus = try packet(panel, 2, command: 7, content: ["tokenID": 4711])
            return confirmation + [request, allow, focus]
        }
        guard ready, type == 2 || type == 3 else { return [] }
        guard sequence > 0, sequence < Int.max else { return [] }
        if sequence > rx && sequence - rx > 1 { return [try begin(display: display)] }
        if let pendingMap, let asn = header["asn"] as? Int,
           asn >= pendingMap.sequence, asn < tx {
            self.pendingMap = nil
        }
        let duplicate = sequence <= rx
        rx = max(rx, sequence)
        guard type == 2 else { return [] }
        var replies = [Data]()
        if header["noAck"] as? Bool != true { replies.append(try packet(panel, 3)) }
        guard !duplicate, let bytes = header["data"] as? Data else { return replies }
        if !drivesCluster {
            // An unsupported console command cannot tear down the cluster lane.
            guard console != nil, let command = try? Self.plist(bytes), let code = command["type"] as? Int
            else { return replies }
            lastConsoleCommand = code
            let response = console?.receive(code, command["data"] as? Fields ?? [:]) ?? []
            return try replies + encode(response, display: display)
        }
        let command = try Self.plist(bytes)
        let values = command["data"] as? Fields ?? [:]
        if let code = command["type"] as? Int, [3, 5, 6, 16, 19].contains(code) || values["activeComponents"] != nil || values["targetComponents"] != nil {
            let components = (values["activeComponents"] ?? values["targetComponents"]) as? Fields
            let layoutID = (values["layoutID"] ?? values["layoutIdentifier"]) as? String
            let choice = layouts.first { $0.id == (layoutID ?? selected.layout.id) }
            let matches = components?.filter { key, item in
                guard let id = item as? String else { return false }
                return choice?.remoteComponents[key] == id
            }.count ?? 0
            if (code == 3 || code == 6), choice != nil {
                pendingMap = nil
                mapConfirmed = code == 6 && matches > 0
            }
            clusterTrace = "cmd=\(code) layout=\(choice?.name ?? "?") components=\(components?.count ?? -1) matches=\(matches) mapConfirmed=\(mapConfirmed)"
        }
        switch command["type"] as? Int {
        case 5:
            replies.append(try mapRequest(panel))
        case 3, 6, 16:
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
                selected.dark = requiresDark || (mode == 0 ? automaticDark : mode == 2)
            }
        case 8: replies.append(try packet(panel, 2, command: 7, content: ["tokenID": 4711]))
        default: break
        }
        return replies
    }
}
