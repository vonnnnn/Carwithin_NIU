import Foundation

enum CarPlayClusterMode: String, CaseIterable, Sendable {
    case main, map, turn, combined, custom

    static let preference = "carPlayClusterMode"
    static func load(_ defaults: UserDefaults = .standard) -> Self {
        if let raw = defaults.string(forKey: preference), let mode = Self(rawValue: raw) { return mode }
        return defaults.bool(forKey: "browserInstrumentMap") ? .map : .main
    }

    var url: String? {
        switch self {
        case .main: return nil
        case .map, .custom: return "maps:/car/instrumentcluster/map"
        case .turn: return "maps:/car/instrumentcluster/instructioncard"
        case .combined: return "maps:/car/instrumentcluster"
        }
    }
}

/// Route and maneuver messages are independent deltas. Never pair a new turn
/// with the previous turn's distance, even if the two messages arrive out of order.
struct ClusterRoute {
    struct Card: Equatable, Sendable {
        let type: UInt8
        let road: String
        let meters: Int
        let remainingMeters: Int?
        let remainingSeconds: Int?
        var arrival: Int?
        var leftHandTraffic = false
    }
    private struct Maneuver {
        let index: Int
        let leftHandTraffic: Bool
        let type: UInt8
        let road: String
    }
    private(set) var isNavigating = false
    private var turns: [Maneuver] = []
    private var active: Int?
    private var distance: Int?
    private var remainingMeters: Int?
    private var remainingSeconds: Int?
    private var arrival: Int?
    private var currentRoad = ""
    private var updated = -Double.infinity

    mutating func receive(_ message: IAP2Message, now: TimeInterval) {
        func field(_ id: UInt16) -> Data? { message.parameters.first { $0.id == id }?.value }
        func number(_ id: UInt16, bytes: Int) -> Int? {
            guard let data = field(id), data.count >= bytes else { return nil }
            return Int(exactly: data.prefix(bytes).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
        }
        func road(_ id: UInt16) -> String {
            guard let data = field(id) else { return "" }
            return String(decoding: data.prefix(256).prefix { $0 != 0 }, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        switch message.id {
        case 0x5202:
            guard let index = number(1, bytes: 2), let type = field(3)?.first else { return }
            turns.removeAll { $0.index == index }
            if turns.count >= 8, let oldest = turns.firstIndex(where: { $0.index != active }) {
                turns.remove(at: oldest)
            }
            turns.append(Maneuver(index: index, leftHandTraffic: field(8)?.first == 1, type: type, road: road(4)))
        case 0x5201:
            if let state = field(1)?.first, state == 0 || state == 2 {
                self = Self()
                return
            }
            if field(1)?.first == 1 || number(10, bytes: 4) != nil || number(13, bytes: 2) != nil {
                isNavigating = true
            }
            if now - updated >= 10 { distance = nil }
            if field(13) != nil {
                let next = number(13, bytes: 2)
                if active != next { distance = nil }
                active = next
            }
            if field(3) != nil { currentRoad = road(3) }
            if field(5) != nil { arrival = number(5, bytes: 8).flatMap { (1...4_102_444_800).contains($0) ? $0 : nil } }
            if field(6) != nil { remainingSeconds = number(6, bytes: 8).flatMap { $0 < 604800 ? $0 : nil } }
            if field(7) != nil { remainingMeters = number(7, bytes: 4).flatMap { $0 < 100_000_000 ? $0 : nil } }
            if field(10) != nil { distance = number(10, bytes: 4).flatMap { $0 < 100_000_000 ? $0 : nil } }
            if field(1) != nil || field(10) != nil || field(13) != nil { updated = now }
        default: break
        }
    }

    func card(at now: TimeInterval) -> Card? {
        guard now - updated < 10, let active, let distance,
              let turn = turns.first(where: { $0.index == active }) else { return nil }
        return Card(type: turn.type, road: turn.road.isEmpty ? currentRoad : turn.road, meters: distance,
                    remainingMeters: remainingMeters, remainingSeconds: remainingSeconds,
                    arrival: arrival, leftHandTraffic: turn.leftHandTraffic)
    }
}
