import Foundation
import CoreFoundation

/// Framing inside a verified CarPlay type-130 stream. Every lane has an
/// independent buffer. Never share the control channel's frame counters.
struct UltraFrames {
    /// Binary plists may expose an unsigned 64-bit stream ID as a signed
    /// NSNumber. Match the screen stream's unsigned decimal representation.
    static func streamID(_ value: Any?) -> UInt64? {
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) == CFNumberGetTypeID(), !CFNumberIsFloatType(number) else { return nil }
            return number.uint64Value
        }
        guard let text = value as? String else { return nil }
        if let number = UInt64(text), String(number) == text { return number }
        guard let signed = Int64(text), String(signed) == text else { return nil }
        return UInt64(bitPattern: signed)
    }

    private var buffer = Data()
    private static let limit = 4 * 1024 * 1024
    struct Frame {
        let message: Data
        let receipt: Data?
        let isCommunication: Bool
        let isUICommand: Bool
    }

    static func pack(_ body: Data, reply: Data? = nil, group: Data? = nil) -> Data {
        var size = UInt32(body.count + 32).bigEndian
        var result = withUnsafeBytes(of: &size) { Data($0) }
        result.append(contentsOf: (reply == nil ? "asyn" : "rply").utf8)
        result.append(group ?? Data(count: 8))
        result.append(reply == nil ? Data("cmnd".utf8) : Data(count: 4))
        result.append(reply ?? Data(count: 8))
        result.append(Data(count: 4))
        result.append(body)
        return result
    }

    mutating func receive(_ bytes: Data) throws -> [Frame] {
        guard buffer.count + bytes.count <= Self.limit + 65536 else { throw ProtocolError.limitExceeded("DataStream") }
        buffer.append(bytes)
        var frames = [Frame]()
        while buffer.count >= 32 {
            let length = buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard (32...Self.limit).contains(length) else { throw ProtocolError.malformed("DataStream length") }
            guard buffer.count >= length else { break }
            let start = buffer.startIndex
            let kind = String(decoding: buffer[start+4..<start+8], as: UTF8.self)
            defer { buffer.removeFirst(length) }
            if kind == "rply" { continue }
            guard kind == "asyn" || kind == "sync", frames.count < 512 else { throw ProtocolError.malformed("DataStream package") }
            let receipt = kind == "sync" ? Self.pack(Data(), reply: Data(buffer[start+20..<start+28]),
                                                      group: Data(buffer[start+8..<start+16])) : nil
            let comm = buffer[start+16..<start+20].elementsEqual("comm".utf8)
            // Both asynchronous and acknowledged comm messages can carry uiSync.
            let ui = comm && buffer[start+28..<start+32].allSatisfy { $0 == 0 }
            frames.append(Frame(message: Data(buffer[start+32..<start+length]), receipt: receipt,
                                isCommunication: comm, isUICommand: ui))
        }
        return frames
    }
}

/// Independent iAP2 framing for the optional, reliable AirPlay transport.
/// Keep the direct accessory session in charge of authentication and startup.
struct UltraIAPLink {
    private var parser = IAP2Parser()
    private var control: UInt8?
    private var pending = Data()
    private var lastSequence: UInt8?
    private let sequence: UInt8 = 0x10
    var linked: Bool { control != nil }

    func opening() throws -> Data {
        // Version 1 link, four outstanding, reliable transport (no retransmit
        // timers), one control session using control protocol version 2.
        let syn = IAP2Packet(control: 0x80, sequence: sequence, acknowledgement: 0, session: 0,
                             payload: Data([1, 4, 0xff, 0xff, 0, 0, 0, 0, 0, 0, 10, 0, 2]))
        return try IAP2Packet.presence + syn.encoded()
    }

    mutating func receive(_ data: Data) throws -> (replies: [Data], messages: [IAP2Message]) {
        var replies = [Data]()
        var messages = [IAP2Message]()
        guard data.count <= 131072 else { throw ProtocolError.limitExceeded("iAPChannel") }
        for event in try parser.append(data) {
            guard case .packet(let packet) = event else { continue }
            if packet.control & 0x20 != 0 { throw ProtocolError.malformed("iAPChannel reset") }
            if packet.control & 0x80 != 0 {
                let p = packet.payload
                guard p.count >= 13, p[0] == 1, (p.count - 10) % 3 == 0,
                      let index = stride(from: 10, to: p.count, by: 3).first(where: { p[$0 + 1] == 0 }),
                      p[index] != 0, replies.count < 8 else { throw ProtocolError.malformed("iAPChannel SYN") }
                control = p[index]
                try replies.append(IAP2Packet(control: 0x40, sequence: sequence,
                                              acknowledgement: packet.sequence, session: 0).encoded())
                continue
            }
            guard let control, packet.session == control, !packet.payload.isEmpty,
                  packet.sequence != lastSequence else { continue }
            lastSequence = packet.sequence
            pending.append(packet.payload)
            while pending.count >= 6 {
                let size = Int(pending[pending.startIndex + 2]) * 256 + Int(pending[pending.startIndex + 3])
                guard size >= 6, messages.count < 128 else { throw ProtocolError.malformed("iAPChannel message") }
                guard pending.count >= size else { break }
                messages.append(try IAP2Message.parse(Data(pending.prefix(size))))
                pending.removeFirst(size)
            }
        }
        return (replies, messages)
    }
}

/// Vehicle-state OPACK needs signed integers, integer dictionary keys and
/// scalar references. Keep the existing Bluetooth handoff codec unchanged.
enum UltraPack {
    typealias Map = [AnyHashable: Any]
    private static let invalid = ProtocolError.malformed("Ultra OPACK")

    static func encode(_ value: Any) throws -> Data {
        var data = Data()
        func little(_ n: UInt64, _ count: Int) {
            for i in 0..<count { data.append(UInt8(truncatingIfNeeded: n >> (8 * i))) }
        }
        func bytes(_ payload: Data, _ base: UInt8) {
            if payload.count <= 32 { data.append(base + UInt8(payload.count)) }
            else {
                let length = payload.count <= 255 ? 1 : (payload.count <= 65535 ? 2 : 4)
                data.append(base + 32 + UInt8(length))
                little(UInt64(payload.count), length)
            }
            data.append(payload)
        }
        func write(_ value: Any, _ depth: Int) throws {
            guard depth < 24, data.count < 1_048_576 else { throw invalid }
            switch value {
            case let id as UUID:
                data.append(5)
                withUnsafeBytes(of: id.uuid) { data.append(contentsOf: $0) }
            case let date as Date:
                data.append(6)
                little(date.timeIntervalSinceReferenceDate.bitPattern, 8)
            case let s as String: bytes(Data(s.utf8), 0x40)
            case let d as Data: bytes(d, 0x70)
            case let n as NSNumber:
                if CFGetTypeID(n) == CFBooleanGetTypeID() { data.append(n.boolValue ? 1 : 2); return }
                if ["f", "d"].contains(String(cString: n.objCType)) {
                    data.append(0x36); little(n.doubleValue.bitPattern, 8); return
                }
                let x = n.int64Value
                if (0...39).contains(x) { data.append(8 + UInt8(x)); return }
                let power = Int8(exactly: x) != nil ? 0 : (Int16(exactly: x) != nil ? 1 : (Int32(exactly: x) != nil ? 2 : 3))
                data.append(0x30 + UInt8(power))
                little(UInt64(bitPattern: x), 1 << power)
            case let a as [Any]:
                data.append(0xd0 + UInt8(min(a.count, 15)))
                for item in a { try write(item, depth + 1) }
                if a.count >= 15 { data.append(3) }
            case let map as Map:
                data.append(0xe0 + UInt8(min(map.count, 15)))
                for (key, item) in map {
                    try write(key.base, depth + 1)
                    try write(item, depth + 1)
                }
                if map.count >= 15 { data.append(3) }
            case is NSNull: data.append(4)
            default: throw invalid
            }
        }
        try write(value, 0)
        return data
    }

    static func decode(_ data: Data) throws -> Map {
        guard data.count <= 1_048_576 else { throw invalid }
        var cursor = data.startIndex, budget = 16_384
        var references: [Any] = []
        var referenceBudget = 2_097_152
        func take(_ n: Int) throws -> Data {
            guard n >= 0, n <= data.endIndex - cursor else { throw invalid }
            defer { cursor += n }
            return Data(data[cursor..<cursor+n])
        }
        func number(_ count: Int) throws -> UInt64 {
            try take(count).reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        func read(_ depth: Int) throws -> Any {
            guard cursor < data.endIndex, budget > 0, depth < 24 else { throw invalid }
            budget -= 1
            let tag = Int(data[cursor])
            cursor += 1
            let result: Any
            switch tag {
            case 1, 2: return tag == 1
            case 4: return NSNull()
            case 5:
                let bytes = try take(16)
                result = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
            case 6: result = Date(timeIntervalSinceReferenceDate: Double(bitPattern: try number(8)))
            case 8...47: return tag - 8
            case 0x30...0x33:
                let length = 1 << (tag - 0x30)
                let shift = 64 - length * 8
                let signed = Int64(bitPattern: try number(length) << shift) >> shift
                guard let integer = Int(exactly: signed) else { throw invalid }
                result = integer
            case 0x35: result = Float(bitPattern: UInt32(try number(4)))
            case 0x36: result = Double(bitPattern: try number(8))
            case 0x40...0x64, 0x70...0x94:
                let short = tag - (tag < 0x70 ? 0x40 : 0x70)
                let length = short <= 32 ? short : Int(try number(short - 32))
                let payload = try take(length)
                if tag < 0x70 {
                    guard length <= 4096, let text = String(data: payload, encoding: .utf8) else { throw invalid }
                    result = text
                } else { result = payload }
            case 0xa0...0xc4:
                let index = tag <= 0xc0 ? tag - 0xa0 : Int(try number(tag - 0xc0))
                guard references.indices.contains(index) else { throw invalid }
                let value = references[index]
                referenceBudget -= (value as? Data)?.count ?? (value as? String)?.utf8.count ?? 8
                guard referenceBudget >= 0 else { throw invalid }
                return value
            case 0xd0...0xef:
                var list: [Any] = [], map: Map = [:]
                let count = tag & 15
                var i = 0
                while count == 15 || i < count {
                    if count == 15, cursor < data.endIndex, data[cursor] == 3 { cursor += 1; break }
                    let item = try read(depth + 1)
                    if tag < 0xe0 { list.append(item) }
                    else {
                        guard item is Int || item is String, let key = item as? AnyHashable,
                              map[key] == nil else { throw invalid }
                        map[key] = try read(depth + 1)
                    }
                    i += 1
                }
                if tag < 0xe0 { return list }
                return map
            default: throw invalid
            }
            references.append(result)
            return result
        }
        guard let object = try read(0) as? Map, cursor == data.endIndex else { throw invalid }
        return object
    }
}
