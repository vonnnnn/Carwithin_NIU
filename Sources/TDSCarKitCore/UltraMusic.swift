import Foundation

enum UltraCenterContent: String, Sendable {
    case map, music, automatic
    static let preference = "ultraCenterContent"

    static func load() -> Self {
        UserDefaults.standard.string(forKey: preference).flatMap(Self.init(rawValue:)) ?? .map
    }
}

/// Button geometry is shared by the bitmap renderer and touch routing.
/// The presented card extent uses Core Image coordinates on the 1920×720 cluster.
struct UltraMusicPanel: Equatable, Sendable {
    enum Button: Int, CaseIterable, Sendable {
        case previous, playPause, next

        func bounds(height: CGFloat) -> CGRect {
            CGRect(x: 30 + CGFloat(rawValue) * 180, y: height - 144, width: 180, height: 136)
        }
    }

    let extent: CGRect

    func button(x: Double, y: Double, view: UltraView, browser: Bool) -> Button? {
        guard view == .cluster || view == .pair, extent.width > 0, extent.height > 0,
              (0...1).contains(x), (0...1).contains(y) else { return nil }
        // In a stacked browser stream the instruments occupy the middle half
        // of the upper row. The compact non-browser stream has no side bars.
        let u = view == .pair && browser ? (x - 0.25) * 2 : x
        let v = view == .pair ? y * 2 : y
        guard (0...1).contains(u), (0..<1).contains(v) else { return nil }
        let scale = 600 / extent.width
        let point = CGPoint(x: (CGFloat(u) * 1920 - extent.minX) * scale,
                            y: (CGFloat(v) * 720 - (720 - extent.maxY)) * scale)
        return Button.allCases.first { $0.bounds(height: extent.height * scale).contains(point) }
    }
}

/// Each input snapshot contains all fingers still down from one source.
/// Fire once on contact and capture that gesture until all fingers lift.
struct UltraMusicTouches {
    private var active = Set<String>()
    private var captured = Set<String>()

    mutating func update(source: String, count: Int, hit: UltraMusicPanel.Button?) -> (consume: Bool, press: UltraMusicPanel.Button?) {
        guard count > 0 else {
            active.remove(source)
            return (captured.remove(source) != nil, nil)
        }
        if active.insert(source).inserted, count == 1, let hit {
            captured.insert(source)
            return (true, hit)
        }
        return (captured.contains(source), nil)
    }
}

/// The phone sends independent item and playback deltas. Commit them together
/// so a malformed optional field cannot mix two tracks or interrupt CarPlay.
struct UltraTrack: Equatable, Sendable {
    private(set) var id: Data?
    private(set) var title = ""
    private(set) var artist = ""
    private(set) var album = ""
    private(set) var player = ""
    private(set) var duration: Int?
    private(set) var position: Int?
    private(set) var status: UInt8?
    private(set) var artworkID: UInt8?
    fileprivate(set) var artwork: Data?

    func visible(in mode: UltraCenterContent, navigating: Bool) -> Bool {
        guard !title.isEmpty, status != 0 else { return false }
        switch mode {
        case .map: return false
        case .music: return true
        case .automatic: return !navigating && (status == 1 || status == 3 || status == 4)
        }
    }

    mutating func receive(_ message: IAP2Message) -> Bool {
        guard message.id == 0x5001, message.parameters.count <= 16 else { return false }
        var fields = [UInt16: [UInt16: Data]]()
        for group in message.parameters where group.id <= 1 {
            guard fields[group.id] == nil, group.value.count <= 8192,
                  let values = try? IAP2Parameter.parse(group.value), values.count <= 32 else { return false }
            var nested = [UInt16: Data]()
            for value in values {
                guard nested.updateValue(value.value, forKey: value.id) == nil else { return false }
            }
            fields[group.id] = nested
        }
        let item = fields[0] ?? [:], playback = fields[1] ?? [:]
        guard !item.isEmpty || !playback.isEmpty else { return false }
        for (field, width) in [(item[0], 8), (item[4], 4), (item[26], 1), (playback[0], 1), (playback[1], 4)] {
            if let field, field.count != width { return false }
        }
        func text(_ data: Data) throws -> String {
            let bytes = data.last == 0 ? data.dropLast() : data
            guard bytes.count <= 2048, !bytes.contains(0), let value = String(data: bytes, encoding: .utf8)
                else { throw ProtocolError.malformed("NowPlaying text") }
            return value.components(separatedBy: .controlCharacters).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var next = self
        do {
            let name = try item[1].map(text)
            if (item[0] != nil && id != nil && item[0] != id) || (name != nil && !title.isEmpty && name != title) {
                next = UltraTrack()
                next.status = status
                next.player = player
            }
            next.id = item[0] ?? next.id
            next.title = name ?? next.title
            if let value = item[4] { next.duration = value.reduce(0) { ($0 << 8) | Int($1) } }
            if let value = item[6] { next.album = try text(value) }
            if let value = item[12] { next.artist = try text(value) }
            if let transfer = item[26]?.first, next.artworkID != transfer {
                next.artworkID = transfer
                next.artwork = nil
            }
            if let value = playback[0]?.first {
                guard value <= 4 else { return false }
                next.status = value
            }
            if let value = playback[1] { next.position = value.reduce(0) { ($0 << 8) | Int($1) } }
            if let value = playback[7] { next.player = try text(value) }
        } catch { return false }
        self = next
        return true
    }
}

/// Only the current track can own an in-flight cover, never more than 1 MiB.
struct UltraMusic {
    private(set) var track = UltraTrack()
    private var pending: Data?

    mutating func update(_ message: IAP2Message) {
        let previous = track
        guard track.receive(message) else { return }
        if previous.id != track.id || previous.title != track.title || previous.artworkID != track.artworkID {
            pending = nil
        }
    }

    mutating func transfer(_ packet: Data) -> Data? {
        guard packet.count >= 2, let id = packet.first, id == track.artworkID else { return nil }
        let action = packet[packet.startIndex + 1]
        let chunk = packet.dropFirst(2)
        switch action {
        case 4 where chunk.isEmpty:
            pending = Data()
            return Data([id, 1])
        case 0x80, 0xc0: pending = Data()
        case 0, 0x40: break
        default: pending = nil; return nil
        }
        guard let count = pending?.count, chunk.count <= 1_048_576 - count else {
            pending = nil
            return nil
        }
        pending?.append(chunk)
        guard action & 0x40 != 0, let bytes = pending else { return nil }
        pending = nil
        guard bytes.starts(with: [0xff, 0xd8, 0xff]) || bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
            else { return nil }
        track.artwork = bytes
        return Data([id, 5])
    }
}
