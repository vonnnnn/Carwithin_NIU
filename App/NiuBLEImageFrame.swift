import Foundation

/// Self-contained localization for this reference module, also compiled standalone
/// by the smoke check without the app's Localization.swift.
private let niuFrameLocalizationBundle: Bundle = {
    let own = Bundle.main
    if own.bundleURL.pathExtension == "appex" {
        let parentURL = own.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        if let app = Bundle(url: parentURL) { return app }
    }
    return own
}()

func NiuFrameCL(_ key: String) -> String {
    niuFrameLocalizationBundle.localizedString(forKey: key, value: key, table: nil)
}

/// File-level checksum algorithm for the complete JPEG byte sequence. This is
/// deliberately separate from the per-frame additive checksum: a frame checksum
/// protects one wire frame, a file checksum protects the assembled image and is
/// carried in the transfer-start metadata.
internal enum NiuBLEFileChecksumAlgorithm: Equatable {
    case sum16
    case crc16Modbus
    case reflectedCRC32
}

/// The three file checksum values for one byte sequence, used only for local
/// offline diagnostics. Listing them never selects one and never grants a live
/// transfer capability.
internal struct NiuBLEFileChecksumValues: Equatable {
    internal let sum16: UInt32
    internal let crc16Modbus: UInt32
    internal let reflectedCRC32: UInt32
}

/// Explicit version-table capability supplied by an authorized navigation
/// module. V3 and V4 are two independent booleans; an unknown value stays nil
/// and callers must block instead of guessing.
public struct NiuBLEFileChecksumPolicy: Equatable {
    public let versionTableV3: Bool
    public let versionTableV4: Bool

    public init?(versionTableV3: Bool?, versionTableV4: Bool?) {
        guard let versionTableV3, let versionTableV4 else { return nil }
        self.versionTableV3 = versionTableV3
        self.versionTableV4 = versionTableV4
    }

    public init(versionTableV3: Bool, versionTableV4: Bool) {
        self.versionTableV3 = versionTableV3
        self.versionTableV4 = versionTableV4
    }

    /// Authorized transfer target implied by the V3 version table only.
    public var target: Int { versionTableV3 ? 0x12 : 0x25 }

    /// V4 selects the reflected CRC32; otherwise V3 selects sum16 and the
    /// default is CRC16/MODBUS.
    internal var algorithm: NiuBLEFileChecksumAlgorithm {
        if versionTableV4 { return .reflectedCRC32 }
        return versionTableV3 ? .sum16 : .crc16Modbus
    }

    /// Value for the complete file. v2.1 reports 32 bits; legacy v10/v20 keep
    /// only the low 16 bits. nil for an unsupported protocol version.
    internal func value(for data: Data, protocolVersion: Int) -> UInt32? {
        guard protocolVersion == 10 || protocolVersion == 20 || protocolVersion == 21 else {
            return nil
        }
        let raw: UInt32
        switch algorithm {
        case .sum16:
            raw = NiuBLEFileChecksum.sum16(data)
        case .crc16Modbus:
            raw = NiuBLEFileChecksum.crc16Modbus(data)
        case .reflectedCRC32:
            raw = NiuBLEFileChecksum.reflectedCRC32(data)
        }
        return protocolVersion >= 21 ? raw : raw & 0xFFFF
    }

    internal static func diagnostics(_ data: Data) -> NiuBLEFileChecksumValues {
        NiuBLEFileChecksumValues(sum16: NiuBLEFileChecksum.sum16(data),
                                 crc16Modbus: NiuBLEFileChecksum.crc16Modbus(data),
                                 reflectedCRC32: NiuBLEFileChecksum.reflectedCRC32(data))
    }
}

/// Pure file checksum primitives. CRC32 uses the reflected polynomial
/// 0xEDB88320 with initial value 0 and no final XOR; CRC16/MODBUS starts at
/// 0xFFFF with the reflected polynomial 0xA001.
internal enum NiuBLEFileChecksum {
    internal static let crc32Polynomial: UInt32 = 0xEDB8_8320
    internal static let crc16ModbusPolynomial: UInt32 = 0xA001

    internal static func sum16(_ data: Data) -> UInt32 {
        var total: UInt32 = 0
        for byte in data {
            total = (total + UInt32(byte)) & 0xFFFF
        }
        return total
    }

    internal static func crc16Modbus(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1
                    ? (crc >> 1) ^ crc16ModbusPolynomial
                    : crc >> 1
            }
        }
        return crc & 0xFFFF
    }

    internal static func reflectedCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1
                    ? (crc >> 1) ^ crc32Polynomial
                    : crc >> 1
            }
        }
        return crc
    }
}

/// Pure NIU navigation-JPEG protocol framing for protocol versions 10, 20 and 21.
///
/// This file is deliberately transport-neutral. It only builds image-transfer
/// command envelopes and decodes the matching replies. It never opens a radio,
/// authenticates, derives keys or sends vehicle control. Callers must supply an
/// authorized one-byte target id and a file checksum whose V3/V4 version-table
/// capability was explicitly provided by the authorized module.
///
/// Versions 10 and 20 use the legacy JPEG data-chunk frame and its reply. Their
/// start/info control blocks are session-protected, so `start` and `info` return nil
/// for those versions and callers must use `legacyStart`, `legacyInfo`, and
/// `legacyControlReply` with their own authorized session block provider.
internal enum NiuBLEImageFrame {
    /// Decoded reply. The 14-byte field of a normal chunk acknowledgement is kept
    /// opaque; missing-index interpretation belongs to the existing caller logic.
    internal enum Reply: Equatable {
        case accepted
        case chunk(index: Int, field: Data)
        case retransmit(index: Int)
    }

    internal static let maximumFrameBytes = 512
    internal static let maximumIndex = 65_534
    /// The dashboard accepts at most 30 chunks per confirmation group. Larger
    /// images must split into several groups; the limit comes from the vendor
    /// protocol reference and is not yet exercised by a live capture.
    internal static let maximumChunksPerGroup = 30

    private static let requestCommand: UInt8 = 0x0D
    private static let replyCommand: UInt8 = 0x8D
    private static let tailByte: UInt8 = 0x96
    /// Control frames use `01 0D 00` on the current dashboards. Callers may pass
    /// a different 3-byte header instead of relying on this default.
    internal static let legacyControlHeader: [UInt8] = [0x01, 0x0D, 0x00]

    // MARK: - Encoders

    internal static func start(version: Int,
                               target: Int,
                               chunkCount: Int,
                               fileChecksum: UInt32) -> Data? {
        guard version == 21,
              let count = UInt16(exactly: chunkCount), count > 0,
              let targetByte = UInt8(exactly: target) else { return nil }
        var body = Data(capacity: 8)
        body.append(0x01)
        body.append(0x01)
        appendUInt16(count, to: &body)
        appendUInt32(fileChecksum, to: &body)
        return envelope(target: targetByte, subtype: 0x01, body: body)
    }

    internal static func info(version: Int,
                              target: Int,
                              width: Int,
                              height: Int,
                              jpegLength: Int) -> Data? {
        guard version == 21,
              let width16 = UInt16(exactly: width), width16 > 0,
              let height16 = UInt16(exactly: height), height16 > 0,
              let length32 = UInt32(exactly: jpegLength), length32 > 0,
              let targetByte = UInt8(exactly: target) else { return nil }
        var body = Data(capacity: 14)
        body.append(0x01)
        body.append(0x01)
        appendUInt16(width16, to: &body)
        appendUInt16(height16, to: &body)
        appendUInt32(length32, to: &body)
        appendUInt16(1, to: &body)
        appendUInt16(0, to: &body)
        return envelope(target: targetByte, subtype: 0x02, body: body)
    }

    /// Legacy versions 10/20 start control block. The 16-byte navigation payload must be
    /// protected by the caller's authorized session block provider; this codec never
    /// supplies a passthrough or production crypto.
    ///
    /// The trailing 8 bytes are reserved. `md5Low32` is written into bytes 8..11 when
    /// the caller has a file checksum; the current NXT captures carry zeros there.
    internal static func legacyStart(version: Int,
                                     target: Int,
                                     chunkCount: Int,
                                     checksum: UInt16,
                                     md5Low32: UInt32 = 0,
                                     controlHeader: [UInt8] = NiuBLEImageFrame.legacyControlHeader,
                                     protect: (Data) throws -> Data?) -> Data? {
        guard version == 10 || version == 20,
              let targetByte = UInt8(exactly: target),
              let count = UInt16(exactly: chunkCount), count > 0 else { return nil }
        var payload = Data(capacity: 16)
        payload.append(targetByte)
        payload.append(0x01)
        payload.append(0x01)
        payload.append(0x01)
        appendUInt16(count, to: &payload)
        appendUInt16(checksum, to: &payload)
        appendUInt32(md5Low32, to: &payload)
        payload.append(contentsOf: [0, 0, 0, 0])
        return protectedLegacyFrame(payload: payload,
                                    header: controlHeader,
                                    protect: protect)
    }

    /// Legacy versions 10/20 navigation-info control block. The 16-byte payload must be
    /// protected by the caller's authorized session block provider.
    internal static func legacyInfo(version: Int,
                                    target: Int,
                                    width: Int,
                                    height: Int,
                                    jpegLength: Int,
                                    controlHeader: [UInt8] = NiuBLEImageFrame.legacyControlHeader,
                                    protect: (Data) throws -> Data?) -> Data? {
        guard version == 10 || version == 20,
              let targetByte = UInt8(exactly: target),
              let width16 = UInt16(exactly: width), width16 > 0,
              let height16 = UInt16(exactly: height), height16 > 0,
              let length32 = UInt32(exactly: jpegLength), length32 > 0 else { return nil }
        var payload = Data(capacity: 16)
        payload.append(targetByte)
        payload.append(0x02)
        payload.append(0x01)
        payload.append(0x01)
        appendUInt16(width16, to: &payload)
        appendUInt16(height16, to: &payload)
        appendUInt32(length32, to: &payload)
        payload.append(0x00)
        payload.append(0x01)
        payload.append(0x00)
        payload.append(0x00)
        return protectedLegacyFrame(payload: payload,
                                    header: controlHeader,
                                    protect: protect)
    }

    /// Decodes a legacy 10/20 control reply. The 16-byte protected area is handed only to
    /// the caller's authorized session unprotect provider, then the decoded target and
    /// expected child (01 start or 02 info) are verified.
    internal static func legacyControlReply(version: Int,
                                            target: Int,
                                            expectedChild: Int,
                                            frame: Data,
                                            unprotect: (Data) throws -> Data?) -> Reply? {
        legacyControlBody(version: version, target: target, expectedChild: expectedChild, frame: frame,
                          command: 0x8D, unprotect: unprotect) == nil ? nil : .accepted
    }

    static func legacyControlBody(version: Int, target: Int, expectedChild: Int, frame: Data,
                                  command: UInt8, unprotect: (Data) throws -> Data?) -> Data? {
        guard version == 10 || version == 20,
              let targetByte = UInt8(exactly: target),
              let child = UInt8(exactly: expectedChild),
              child == 0x01 || child == 0x02 else { return nil }
        let bytes = [UInt8](frame)
        guard bytes.count == 20,
              bytes[0] == 0x01,
              (command == 0x8D || command == 0xCD), bytes[1] == command,
              bytes[2] == 0x00,
              checksum(bytes, count: 19) == bytes[19] else { return nil }
        guard let decoded = try? unprotect(Data(bytes[3..<19])),
              decoded.count == 16 else { return nil }
        let decodedBytes = [UInt8](decoded)
        guard decodedBytes[0] == targetByte,
              decodedBytes[1] == child else { return nil }
        return decoded
    }

    internal static func chunk(version: Int,
                               target: Int,
                               index: Int,
                               retransmit: Bool,
                               payload: Data) -> Data? {
        guard version == 21 || version == 10 || version == 20,
              index >= 0, index <= maximumIndex,
              let index32 = UInt32(exactly: index),
              let targetByte = UInt8(exactly: target),
              !payload.isEmpty,
              let size = UInt16(exactly: payload.count) else { return nil }
        let bytes = [UInt8](payload)
        if version == 21 {
            guard 15 + bytes.count <= maximumFrameBytes else { return nil }
            var body = Data(capacity: 6 + bytes.count)
            appendUInt32(index32, to: &body)
            appendUInt16(size, to: &body)
            body.append(contentsOf: bytes)
            return envelope(target: targetByte,
                            subtype: retransmit ? 0x04 : 0x03,
                            body: body)
        }
        guard 8 + bytes.count <= maximumFrameBytes else { return nil }
        var frame = Data(capacity: 8 + bytes.count)
        frame.append(retransmit ? 0x05 : 0x04)
        appendUInt32(index32, to: &frame)
        appendUInt16(size, to: &frame)
        frame.append(contentsOf: bytes)
        frame.append(checksum([UInt8](frame), count: frame.count))
        return frame
    }

    // MARK: - Reply decoder

    internal static func reply(version: Int,
                               target: Int,
                               frame: Data,
                               expectedSubtype: Int,
                               expectedIndex: Int?) -> Reply? {
        guard version == 21 || version == 10 || version == 20,
              let targetByte = UInt8(exactly: target) else { return nil }
        if version == 21 {
            return reply21(target: targetByte,
                           frame: frame,
                           expectedSubtype: expectedSubtype,
                           expectedIndex: expectedIndex)
        }
        return replyLegacy(frame: frame,
                           expectedSubtype: expectedSubtype,
                           expectedIndex: expectedIndex)
    }

    // MARK: - Private framing

    private static func protectedLegacyFrame(payload: Data,
                                             header: [UInt8],
                                             protect: (Data) throws -> Data?) -> Data? {
        guard payload.count == 16,
              header.count == 3,
              let protected = try? protect(payload),
              protected.count == 16 else { return nil }
        var frame = Data(capacity: 20)
        frame.append(contentsOf: header)
        frame.append(protected)
        frame.append(checksum([UInt8](frame), count: frame.count))
        return frame
    }

    private static func envelope(target: UInt8, subtype: UInt8, body: Data) -> Data? {
        let total = 9 + body.count
        guard total <= maximumFrameBytes else { return nil }
        var frame = Data(capacity: total)
        frame.append(0x5A)
        frame.append(0xA5)
        appendUInt16(UInt16(total - 4), to: &frame)
        frame.append(requestCommand)
        frame.append(target)
        frame.append(subtype)
        frame.append(body)
        frame.append(checksum([UInt8](frame), count: frame.count))
        frame.append(tailByte)
        return frame
    }

    // Only attribute an error to this transfer after the entire envelope matches.
    static func controlFailure21(_ data: Data, target: Int, child: Int) -> String? {
        let b = [UInt8](data)
        guard (1...2).contains(child), (9...10).contains(b.count),
              b[0] == 0x5A, b[1] == 0xA5, b[2] == 0, Int(b[3]) == b.count - 4,
              Int(b[5]) == target, Int(b[6]) == child, b.last == tailByte,
              checksum(b, count: b.count - 2) == b[b.count - 2] else { return nil }
        let stage = child == 1 ? NiuFrameCL("开始传输") : NiuFrameCL("图片信息")
        if b[4] == 0xCD {
            let detail = b.count == 10 ? String(format: " 0x%02X", Int(b[7])) : ""
            return stage + NiuFrameCL(" · 仪表异常回执 CD") + detail
        }
        guard b[4] == replyCommand, b.count == 10, b[7] != 0 else { return nil }
        return stage + NiuFrameCL(" · 仪表返回异常（状态 ") + String(b[7]) + NiuFrameCL("）")
    }

    /// Strict protocol 21 explicit chunk error reply: 13/14-byte envelope with echoed
    /// index, target, subtype, checksum and tail. Only a matching 0xCD abnormal reply or a
    /// matching 0x8D nonzero retransmit status is recognized; short/unmatched frames fail.
    internal static func chunkFailure21(target: Int,
                                        frame: Data,
                                        expectedSubtype: Int,
                                        expectedIndex: Int) -> String? {
        guard expectedSubtype == 0x03 || expectedSubtype == 0x04,
              (0...255).contains(target),
              (0...maximumIndex).contains(expectedIndex) else { return nil }
        let bytes = [UInt8](frame)
        guard bytes.count == 13 || bytes.count == 14,
              bytes[0] == 0x5A, bytes[1] == 0xA5,
              bytes[2] == 0, Int(bytes[3]) == bytes.count - 4,
              Int(bytes[5]) == target,
              Int(bytes[6]) == expectedSubtype,
              bigEndianUInt32(bytes, offset: 7) == expectedIndex,
              bytes[bytes.count - 1] == tailByte,
              checksum(bytes, count: bytes.count - 2) == bytes[bytes.count - 2] else {
            return nil
        }
        let command = bytes[4]
        let stage = expectedSubtype == 0x03 ? NiuFrameCL("组尾") : NiuFrameCL("补发")
        if command == 0xCD {
            let status = bytes.count == 14 ? Int(bytes[11]) : 0
            let detail = status == 0 ? "" : String(format: " 0x%02X", status)
            return stage + NiuFrameCL(" · 仪表异常回执 CD") + detail
        }
        if command == replyCommand, expectedSubtype == 0x04, bytes.count == 14 {
            let status = Int(bytes[11])
            if status != 0 {
                return stage + NiuFrameCL(" · 仪表返回异常（状态 ") + String(status) + NiuFrameCL("）")
            }
        }
        return nil
    }

    private static func reply21(target: UInt8,
                                frame: Data,
                                expectedSubtype: Int,
                                expectedIndex: Int?) -> Reply? {
        guard let subtype = UInt8(exactly: expectedSubtype),
              subtype >= 0x01, subtype <= 0x04 else { return nil }
        let wantsIndex = subtype == 0x03 || subtype == 0x04
        if wantsIndex {
            guard let expectedIndex = expectedIndex,
                  expectedIndex >= 0,
                  expectedIndex <= maximumIndex else { return nil }
        } else if expectedIndex != nil {
            return nil
        }

        let bytes = [UInt8](frame)
        guard bytes.count >= 9,
              bytes[0] == 0x5A,
              bytes[1] == 0xA5,
              bytes[4] == replyCommand,
              bytes[5] == target,
              bytes[6] == subtype,
              bytes[bytes.count - 1] == tailByte else { return nil }
        let declaredLength = (Int(bytes[2]) << 8) | Int(bytes[3])
        guard declaredLength == bytes.count - 4,
              checksum(bytes, count: bytes.count - 2) == bytes[bytes.count - 2] else {
            return nil
        }

        switch subtype {
        case 0x01, 0x02:
            guard bytes.count == 9 || (bytes.count == 10 && bytes[7] == 0) else { return nil }
            return .accepted
        case 0x03:
            guard bytes.count == 27,
                  let expectedIndex = expectedIndex else { return nil }
            let echoed = bigEndianUInt32(bytes, offset: 7)
            guard echoed == expectedIndex else { return nil }
            return .chunk(index: echoed, field: Data(bytes[11..<25]))
        case 0x04:
            guard bytes.count == 14,
                  let expectedIndex = expectedIndex else { return nil }
            let echoed = bigEndianUInt32(bytes, offset: 7)
            guard echoed == expectedIndex, bytes[11] == 0 else { return nil }
            return .retransmit(index: echoed)
        default:
            return nil
        }
    }

    private static func replyLegacy(frame: Data,
                                    expectedSubtype: Int,
                                    expectedIndex: Int?) -> Reply? {
        guard let subtype = UInt8(exactly: expectedSubtype),
              subtype == 0x04 || subtype == 0x05,
              let expectedIndex = expectedIndex,
              expectedIndex >= 0,
              expectedIndex <= maximumIndex else { return nil }
        let bytes = [UInt8](frame)
        guard bytes.count == 20,
              bytes[0] == subtype,
              checksum(bytes, count: 19) == bytes[19] else { return nil }
        let echoed = bigEndianUInt32(bytes, offset: 1)
        guard echoed == expectedIndex else { return nil }
        if subtype == 0x04 {
            return .chunk(index: echoed, field: Data(bytes[5..<19]))
        }
        // Legacy command-05 acknowledgement: all 14 bytes after the echoed
        // index must be zero (zero status/count/padding); any nonzero byte means
        // this is not a clean retransmit confirmation.
        guard bytes[5..<19].allSatisfy({ $0 == 0x00 }) else { return nil }
        return .retransmit(index: echoed)
    }

    private static func checksum(_ bytes: [UInt8], count: Int) -> UInt8 {
        var sum = 0
        if count > 0 {
            for index in 0..<count {
                sum = (sum + Int(bytes[index])) & 0xFF
            }
        }
        return UInt8(sum)
    }

    private static func bigEndianUInt32(_ bytes: [UInt8], offset: Int) -> Int {
        (Int(bytes[offset]) << 24)
            | (Int(bytes[offset + 1]) << 16)
            | (Int(bytes[offset + 2]) << 8)
            | Int(bytes[offset + 3])
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value >> 24))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }
}

internal enum NiuBLEPhotoNavigationEntryAction: Equatable {
    case start
    case stop

    var label: String {
        self == .start ? NiuFrameCL("导航入场") : NiuFrameCL("导航退出")
    }
}

internal enum NiuBLEPhotoNavigationEntryReply: Equatable {
    case needMore
    case unrelated
    case accepted
    case businessRejected(Int)
    case abnormal(Int)
    case malformed(String)
}

/// Protocol 2.1 generic 0x02 reversible field writes for the image-navigation
/// session lifecycle. Only the two explicit start fields (12) and two explicit
/// stop fields (14) are representable. The CAN stop field is never written with 12.
internal enum NiuBLEPhotoNavigationEntryFrame {
    static let command: UInt8 = 0x02
    static let entryReplyTimeout: TimeInterval = 1.5
    static let exitReplyTimeout: TimeInterval = 1.5
    static let unknownBusHint = NiuFrameCL("车辆总线信息未知，未自动进入图片导航；请确认仪表已手动进入图片导航。")

    static func busLabel(_ canBus: Bool) -> String { canBus ? "CAN" : NiuFrameCL("普通") }

    static func field(canBus: Bool, action: NiuBLEPhotoNavigationEntryAction) -> [UInt8] {
        switch action {
        case .start:
            return canBus
                ? [0x01, 0x00, 0x83, 0x00, 0x00, 0x00, 0x0C]
                : [0x44, 0x00, 0x04, 0x00, 0x00, 0x00, 0x0C]
        case .stop:
            return canBus
                ? [0x05, 0x00, 0x0B, 0x00, 0x00, 0x00, 0x0E]
                : [0x10, 0x00, 0x52, 0x00, 0x0E]
        }
    }

    static func frame(canBus: Bool, action: NiuBLEPhotoNavigationEntryAction) -> Data {
        bigFrame(command: command, payload: field(canBus: canBus, action: action))
    }

    static func bigFrame(command: UInt8, payload: [UInt8]) -> Data {
        let length = payload.count + 3
        var bytes: [UInt8] = [
            0x5A, 0xA5,
            UInt8((length >> 8) & 0xFF),
            UInt8(length & 0xFF),
            command,
        ]
        bytes += payload.map { $0 &+ 0x33 }
        var sum: UInt8 = 0
        for byte in bytes { sum = sum &+ byte }
        bytes.append(sum)
        bytes.append(0x96)
        return Data(bytes)
    }

    static func rejectionMessage(_ action: NiuBLEPhotoNavigationEntryAction, status: Int) -> String {
        action.label + NiuFrameCL(" · 仪表返回异常（状态 ") + String(status) + NiuFrameCL("）")
    }

    static func abnormalMessage(_ action: NiuBLEPhotoNavigationEntryAction, code: Int) -> String {
        action.label + NiuFrameCL(" · 仪表异常回执 0xC2（代码 ") + String(code) + NiuFrameCL("）")
    }

    static func malformedMessage(_ action: NiuBLEPhotoNavigationEntryAction, reason: String) -> String {
        action.label + NiuFrameCL(" · 回执校验失败（") + reason + NiuFrameCL("）")
    }
}

/// Accumulates one short 5A A5 reply that may be split across notifications.
/// Unrelated protocol frames are discarded and never promote a confirmation.
internal final class NiuBLEPhotoNavigationReplyReader {
    private var pending: [UInt8] = []
    private static let maxReplyBytes = 8

    func reset() { pending.removeAll(keepingCapacity: true) }

    func accept(_ data: Data) -> NiuBLEPhotoNavigationEntryReply {
        if data.isEmpty { return .needMore }
        let bytes = [UInt8](data)
        var buffer: [UInt8]
        if pending.isEmpty {
            guard bytes[0] == 0x5A else { return .unrelated }
            guard bytes.count <= Self.maxReplyBytes else { return .unrelated }
            buffer = bytes
        } else {
            guard pending.count + bytes.count <= Self.maxReplyBytes else {
                pending.removeAll()
                return .unrelated
            }
            pending += bytes
            buffer = pending
        }
        pending.removeAll(keepingCapacity: true)
        guard buffer[0] == 0x5A else { return .unrelated }
        if buffer.count >= 2, buffer[1] != 0xA5 { return .unrelated }
        if buffer.count >= 3, buffer[2] != 0 { return .unrelated }
        if buffer.count < 5 {
            pending = buffer
            return .needMore
        }
        let code = buffer[4]
        guard code == 0x82 || code == 0xC2 else { return .unrelated }
        guard buffer[3] == 4 else { return .malformed(NiuFrameCL("长度无效")) }
        if buffer.count < Self.maxReplyBytes {
            pending = buffer
            return .needMore
        }
        guard buffer[7] == 0x96 else { return .malformed(NiuFrameCL("尾字节无效")) }
        var sum: UInt8 = 0
        for index in 0..<(Self.maxReplyBytes - 2) { sum = sum &+ buffer[index] }
        guard sum == buffer[Self.maxReplyBytes - 2] else { return .malformed(NiuFrameCL("校验和无效")) }
        let value = Int(buffer[5] &- 0x33)
        if code == 0x82 {
            return value == 0 ? .accepted : .businessRejected(value)
        }
        return .abnormal(value)
    }
}
