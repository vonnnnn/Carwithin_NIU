import Foundation
import CoreFoundation
import Dispatch
import CryptoKit
import CommonCrypto
import Security

#if canImport(UIKit)
import UIKit
import NavigationJPEG
#endif

/// Self-contained localization for this reference module, which is also compiled
/// standalone by the smoke check without the app's Localization.swift.
private let niuBLELocalizationBundle: Bundle = {
    let own = Bundle.main
    if own.bundleURL.pathExtension == "appex" {
        let parentURL = own.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        if let app = Bundle(url: parentURL) { return app }
    }
    return own
}()

private let niuBLEArgumentPattern = try! NSRegularExpression(pattern: #"\{([0-9]+)\}"#)

func NiuBLECL(_ key: String, _ arguments: [String] = []) -> String {
    let format = niuBLELocalizationBundle.localizedString(forKey: key, value: key, table: nil)
    guard !arguments.isEmpty else { return format }
    var result = format
    for match in niuBLEArgumentPattern.matches(in: format, range: NSRange(format.startIndex..., in: format)).reversed() {
        guard let range = Range(match.range(at: 1), in: format),
              let index = Int(format[range]), arguments.indices.contains(index - 1),
              let whole = Range(match.range, in: result) else { continue }
        result.replaceSubrange(whole, with: arguments[index - 1])
    }
    return result
}

/// Armed only on a fresh vehicle grant. A manual stop, a competing transfer or
/// a connection change consumes the grant even if the first frame is still pending.
struct NiuBLEPhotoAutoStart {
    private(set) var pendingEpoch: Int?

    mutating func arm(epoch: Int, projection: Bool, busy: Bool) {
        pendingEpoch = projection && !busy ? epoch : nil
    }

    mutating func cancel() { pendingEpoch = nil }

    mutating func claim(epoch: Int, authorized: Bool, busy: Bool, ready: Bool) -> Bool {
        guard pendingEpoch == epoch, authorized, !busy else {
            cancel()
            return false
        }
        guard ready else { return false }
        cancel()
        return true
    }
}

// NIU BLE navigation image preparation and transfer reference module.
//
// This file is transport-neutral on purpose. It does not open radios, discover
// peripherals, create GATT clients, or assume a wire command layout. Callers
// must explicitly supply an already-authorized transport (or a local simulated
// peer) that reports its own session, MTU, protocol version and connection
// state. No code here pretends to be connected.
//
// Only the navigation-image file-info/metadata bytes, the zero-indexed JPEG
// chunk payloads, and the verified INNER ACK data-field codec are asserted by
// the local reference vectors. The other enum cases are semantic messages for a future
// authorized transport; they are not invented wire commands.

public enum NiuBLEProjectionError: Error, Equatable, CustomStringConvertible, Sendable {
    case notConnected
    case disconnected
    case busy
    case invalidConfiguration
    case invalidMetadata
    case invalidTransport
    case fileTooSmall(Int)
    case fileTooLarge(Int)
    case tooManyChunks(Int)
    case acknowledgementTimeout(attempts: Int)
    case sessionMismatch(expected: UInt32, received: UInt32)
    case staleAcknowledgement(expected: UInt16, received: UInt16)
    case unexpectedAcknowledgement(expected: UInt16, received: UInt16)
    case invalidMissingIndices
    case transportFailure
    case nonMonotonicTime
    case invalidTime
    case sessionNotBound
    case pacingWait(remaining: TimeInterval)

    public var description: String {
        switch self {
        case .notConnected: return "transport is not connected"
        case .disconnected: return "transport disconnected during transfer"
        case .busy: return "another file transfer is active"
        case .invalidConfiguration: return "invalid sender configuration"
        case .invalidMetadata: return "invalid image metadata"
        case .invalidTransport: return "transport MTU/version leaves no payload budget"
        case .fileTooSmall(let bytes): return "file is too small (\(bytes) bytes)"
        case .fileTooLarge(let bytes): return "file is too large (\(bytes) bytes)"
        case .tooManyChunks(let count): return "chunk count \(count) exceeds UInt16"
        case .acknowledgementTimeout(let attempts): return "acknowledgement timeout after \(attempts) attempts"
        case .sessionMismatch(let expected, let received): return "stale session \(received), expected \(expected)"
        case .staleAcknowledgement(let expected, let received): return "stale ack \(received), expected \(expected)"
        case .unexpectedAcknowledgement(let expected, let received): return "unexpected ack \(received), expected \(expected)"
        case .invalidMissingIndices: return "invalid selective missing-index list"
        case .transportFailure: return "transport send failed"
        case .nonMonotonicTime: return "monotonic clock moved backwards"
        case .invalidTime: return "time must be finite"
        case .sessionNotBound: return "no file session is bound"
        case .pacingWait(let remaining): return "pacing wait \(remaining)s before next file"
        }
    }
}

public struct NiuBLEProjectionMetadata: Equatable {
    public static let encodedLength = 12

    public let width: UInt16
    public let height: UInt16
    public let byteLength: UInt32

    public init(width: UInt16, height: UInt16, byteLength: UInt32) throws {
        guard width > 0, height > 0 else {
            throw NiuBLEProjectionError.invalidMetadata
        }
        self.width = width
        self.height = height
        self.byteLength = byteLength
    }

    // Big-endian width, height, length, 1, 0, 0.
    public var encoded: Data {
        var data = Data(capacity: NiuBLEProjectionMetadata.encodedLength)
        data.appendBigEndian(width)
        data.appendBigEndian(height)
        data.appendBigEndian(byteLength)
        data.appendBigEndian(UInt16(1))
        data.append(UInt8(0))
        data.append(UInt8(0))
        return data
    }
}

/// Canonical navigation file info: one type byte 0x01 followed by the unchanged
/// 12-byte big-endian metadata. This is only a local description; it is not a
/// GATT frame and does not imply an authorized vehicle session.
public struct NiuBLEProjectionFileInfo: Equatable {
    public static let kind: UInt8 = 0x01
    public static let encodedLength = 1 + NiuBLEProjectionMetadata.encodedLength

    public let metadata: NiuBLEProjectionMetadata

    public init(metadata: NiuBLEProjectionMetadata) {
        self.metadata = metadata
    }

    public init(width: UInt16, height: UInt16, byteLength: UInt32) throws {
        self.metadata = try NiuBLEProjectionMetadata(width: width,
                                                     height: height,
                                                     byteLength: byteLength)
    }

    /// Strict decoder for the local 13-byte form. Rejects wrong kind, wrong
    /// length, zero dimensions and non-canonical metadata flags.
    public init?(encoded: Data) {
        let bytes = Data(encoded)
        guard bytes.count == NiuBLEProjectionFileInfo.encodedLength,
              bytes[0] == NiuBLEProjectionFileInfo.kind else { return nil }
        let width = bytes.readBigEndianUInt16(at: 1)
        let height = bytes.readBigEndianUInt16(at: 3)
        let byteLength = bytes.readBigEndianUInt32(at: 5)
        let flag = bytes.readBigEndianUInt16(at: 9)
        guard width > 0, height > 0, flag == 1, bytes[11] == 0, bytes[12] == 0,
              let metadata = try? NiuBLEProjectionMetadata(width: width,
                                                           height: height,
                                                           byteLength: byteLength) else {
            return nil
        }
        self.metadata = metadata
    }

    public var encoded: Data {
        var data = Data(capacity: NiuBLEProjectionFileInfo.encodedLength)
        data.append(NiuBLEProjectionFileInfo.kind)
        data.append(metadata.encoded)
        return data
    }
}

/// Status byte of the verified INNER ACK data field, never a raw GATT frame.
public enum NiuBLEProjectionInnerAckStatus: UInt8, Equatable, Sendable {
    case success = 0x00
    case missing = 0x01
    case checksum = 0x02
    case unstable = 0x03
    case wrongSequence = 0x04
}

public struct NiuBLEProjectionInnerAck: Equatable, Sendable {
    /// Normal group portion: status + count + six big-endian UInt16 slots.
    public static let groupLength = 14
    /// Echoed UInt32 index at the front of the verified INNER ACK data field.
    public static let echoedIndexLength = 4
    public static let encodedLength = echoedIndexLength + groupLength
    public static let maximumMissingCount = 6

    public let echoedIndex: UInt32
    public let status: NiuBLEProjectionInnerAckStatus
    public let missingIndices: [UInt16]

    public init(echoedIndex: UInt32,
                status: NiuBLEProjectionInnerAckStatus,
                missingIndices: [UInt16] = []) {
        self.echoedIndex = echoedIndex
        self.status = status
        self.missingIndices = missingIndices
    }

    /// Bridges a decoded, verified ACK to the existing semantic sender input.
    /// Raw notifications must be decoded first; they are never semantic ACKs by
    /// themselves.
    public func semanticAcknowledgement(sessionToken: UInt32,
                                        confirmedThroughIndex: UInt16) -> NiuBLEProjectionAcknowledgement {
        NiuBLEProjectionAcknowledgement(sessionToken: sessionToken,
                                        confirmedThroughIndex: confirmedThroughIndex,
                                        missingIndices: missingIndices)
    }
}

public enum NiuBLEProjectionInnerAckError: Error, Equatable, CustomStringConvertible {
    case invalidLength(Int)
    case staleEchoedIndex(expected: UInt32, received: UInt32)
    case invalidMissingCount(Int)
    case duplicateMissingIndex(UInt16)
    case missingIndexOutOfWindow(UInt16)
    case checksumFailure
    case unstable
    case wrongSequence
    case unknownStatus(UInt8)

    public var description: String {
        switch self {
        case .invalidLength(let count): return "INNER ACK length \(count) is invalid"
        case .staleEchoedIndex(let expected, let received):
            return "INNER ACK echoed index \(received), expected \(expected)"
        case .invalidMissingCount(let count): return "INNER ACK missing count \(count) is invalid"
        case .duplicateMissingIndex(let index): return "INNER ACK duplicate missing index \(index)"
        case .missingIndexOutOfWindow(let index): return "INNER ACK missing index \(index) is outside the group"
        case .checksumFailure: return "INNER ACK reports a checksum failure"
        case .unstable: return "INNER ACK reports an unstable link"
        case .wrongSequence: return "INNER ACK reports a wrong sequence"
        case .unknownStatus(let status): return "INNER ACK status \(status) is unknown"
        }
    }
}

/// Decodes only the verified INNER ACK data field. It deliberately has no raw
/// GATT parser: callers must strip and validate their own outer framing first.
public enum NiuBLEProjectionInnerAckCodec {
    public static func encode(echoedIndex: UInt32,
                              status: NiuBLEProjectionInnerAckStatus,
                              missingIndices: [UInt16] = []) throws -> Data {
        let bytes: Data
        switch status {
        case .success:
            guard missingIndices.isEmpty else {
                throw NiuBLEProjectionInnerAckError.invalidMissingCount(missingIndices.count)
            }
            bytes = encodeGroup(status: status, missingIndices: [])
        case .missing:
            guard (1...NiuBLEProjectionInnerAck.maximumMissingCount).contains(missingIndices.count) else {
                throw NiuBLEProjectionInnerAckError.invalidMissingCount(missingIndices.count)
            }
            guard Set(missingIndices).count == missingIndices.count else {
                throw NiuBLEProjectionInnerAckError.duplicateMissingIndex(
                    missingIndices.first { index in
                        missingIndices.filter { $0 == index }.count > 1
                    } ?? 0
                )
            }
            bytes = encodeGroup(status: status, missingIndices: missingIndices)
        case .checksum:
            throw NiuBLEProjectionInnerAckError.checksumFailure
        case .unstable:
            throw NiuBLEProjectionInnerAckError.unstable
        case .wrongSequence:
            throw NiuBLEProjectionInnerAckError.wrongSequence
        }
        var data = Data(capacity: NiuBLEProjectionInnerAck.encodedLength)
        data.appendBigEndian(echoedIndex)
        data.append(bytes)
        return data
    }

    /// Decode a 14-byte normal group when the caller has already validated the
    /// echoed UInt32 index separately.
    public static func decodeGroup(_ data: Data,
                                   group: ClosedRange<UInt16>) throws -> (status: NiuBLEProjectionInnerAckStatus,
                                                                          missingIndices: [UInt16]) {
        let bytes = Data(data)
        guard bytes.count == NiuBLEProjectionInnerAck.groupLength else {
            throw NiuBLEProjectionInnerAckError.invalidLength(bytes.count)
        }
        let rawStatus = bytes[0]
        let count = Int(bytes[1])
        guard let status = NiuBLEProjectionInnerAckStatus(rawValue: rawStatus) else {
            throw NiuBLEProjectionInnerAckError.unknownStatus(rawStatus)
        }
        switch status {
        case .success:
            guard count == 0 else {
                throw NiuBLEProjectionInnerAckError.invalidMissingCount(count)
            }
            return (.success, [])
        case .missing:
            guard (1...NiuBLEProjectionInnerAck.maximumMissingCount).contains(count) else {
                throw NiuBLEProjectionInnerAckError.invalidMissingCount(count)
            }
            var missing: [UInt16] = []
            var seen = Set<UInt16>()
            for slot in 0..<count {
                let index = bytes.readBigEndianUInt16(at: 2 + slot * 2)
                guard group.contains(index) else {
                    throw NiuBLEProjectionInnerAckError.missingIndexOutOfWindow(index)
                }
                guard seen.insert(index).inserted else {
                    throw NiuBLEProjectionInnerAckError.duplicateMissingIndex(index)
                }
                missing.append(index)
            }
            return (.missing, missing)
        case .checksum:
            throw NiuBLEProjectionInnerAckError.checksumFailure
        case .unstable:
            throw NiuBLEProjectionInnerAckError.unstable
        case .wrongSequence:
            throw NiuBLEProjectionInnerAckError.wrongSequence
        }
    }

    /// Decode the complete verified INNER ACK data field: echoed UInt32 index +
    /// 14-byte normal group. The expected index must be supplied by the caller
    /// from its own in-flight request; it is never guessed here.
    public static func decode(_ data: Data,
                              expectedEchoedIndex: UInt32,
                              group: ClosedRange<UInt16>) throws -> NiuBLEProjectionInnerAck {
        let bytes = Data(data)
        guard bytes.count == NiuBLEProjectionInnerAck.encodedLength else {
            throw NiuBLEProjectionInnerAckError.invalidLength(bytes.count)
        }
        let echoedIndex = bytes.readBigEndianUInt32(at: 0)
        guard echoedIndex == expectedEchoedIndex else {
            throw NiuBLEProjectionInnerAckError.staleEchoedIndex(expected: expectedEchoedIndex,
                                                                  received: echoedIndex)
        }
        let groupBytes = bytes.subdata(in: NiuBLEProjectionInnerAck.echoedIndexLength
                                       ..< NiuBLEProjectionInnerAck.encodedLength)
        let decoded = try decodeGroup(groupBytes, group: group)
        return NiuBLEProjectionInnerAck(echoedIndex: echoedIndex,
                                        status: decoded.status,
                                        missingIndices: decoded.missingIndices)
    }

    private static func encodeGroup(status: NiuBLEProjectionInnerAckStatus,
                                    missingIndices: [UInt16]) -> Data {
        var bytes = Data(capacity: NiuBLEProjectionInnerAck.groupLength)
        bytes.append(status.rawValue)
        bytes.append(UInt8(missingIndices.count))
        for slot in 0..<NiuBLEProjectionInnerAck.maximumMissingCount {
            let index = slot < missingIndices.count ? missingIndices[slot] : 0
            bytes.appendBigEndian(index)
        }
        return bytes
    }
}

public enum NiuBLEProjectionChecksum: Equatable {
    // Type 1: sum of bytes modulo 65536.
    case sum16
    // CRC16/MODBUS: reflected 0xA001, initial 0xFFFF, no final XOR. The wire
    // type byte is not asserted by this app, so `type` reports 0 for it.
    case crc16Modbus
    // Type 2: reflected CRC32, init 0, xorout 0, caller-negotiated polynomial.
    // There is deliberately no default polynomial; do not guess it.
    case reflectedCRC32(polynomial: UInt32)

    /// Explicit NIU V4 reflected CRC32. The polynomial is stated by the
    /// authorized version-table capability, never inferred from the vehicle.
    public static let niuV4ReflectedCRC32 = NiuBLEProjectionChecksum.reflectedCRC32(
        polynomial: NiuBLEFileChecksum.crc32Polynomial
    )

    public var type: UInt8 {
        switch self {
        case .sum16: return 1
        case .crc16Modbus: return 0
        case .reflectedCRC32: return 2
        }
    }

    public func value(for data: Data) -> UInt32 {
        switch self {
        case .sum16:
            return NiuBLEFileChecksum.sum16(data)
        case .crc16Modbus:
            return NiuBLEFileChecksum.crc16Modbus(data)
        case .reflectedCRC32(let polynomial):
            var crc: UInt32 = 0
            for byte in data {
                crc ^= UInt32(byte)
                for _ in 0..<8 {
                    if (crc & 1) == 1 {
                        crc = (crc >> 1) ^ polynomial
                    } else {
                        crc >>= 1
                    }
                }
            }
            return crc
        }
    }
}

extension NiuBLEFileChecksumPolicy {
    /// Exact algorithm selected by the explicitly supplied V3/V4 booleans.
    var projectionChecksum: NiuBLEProjectionChecksum {
        switch algorithm {
        case .sum16: return .sum16
        case .crc16Modbus: return .crc16Modbus
        case .reflectedCRC32: return .niuV4ReflectedCRC32
        }
    }

    /// File-checksum value for the complete JPEG at the bound protocol version.
    func projectionValue(for data: Data, protocolVersion: Int) -> UInt32? {
        value(for: data, protocolVersion: protocolVersion)
    }
}


public enum NiuBLEProjectionFraming {
    /// Legacy v10/v20 JPEG data is capped at 501 bytes regardless of a larger
    /// negotiated ATT MTU. A 512 or 517 ATT MTU therefore still sends 501-byte
    /// payloads instead of oversized legacy frames.
    public static let legacyJPEGPayloadCap = 501

    /// Official Android framing path: ATT MTUs above 23 are capped at 512
    /// before legacy v10/v20 subtract 11 bytes and v2.1 subtracts 18 bytes.
    /// The full-load payload ceilings are 501 and 494 bytes respectively.
    public static func payloadBudget(mtu: Int, protocolVersion: Int) -> Int {
        guard mtu > 0, protocolVersion > 0 else { return 0 }
        let attMTU = mtu > 23 ? min(mtu, 512) : mtu
        if protocolVersion >= 21 {
            // v2.1 keeps its existing framing and notification deduction, with
            // the real-device-observed conservative 494-byte payload ceiling.
            let notificationOverhead = attMTU > 23 ? 3 : 0
            let budget = max(0, attMTU - 15 - notificationOverhead)
            return min(budget, NiuAdaptiveNavigationImageProfile.v21MaximumPayload)
        }
        // Legacy v10/v20 always reserves the three ATT bytes at MTU 23, but
        // above that the framing overhead totals 11 (8-byte header + 3).
        let budget = attMTU > 23 ? max(0, attMTU - 11) : max(0, attMTU - 8 - 3)
        return min(budget, legacyJPEGPayloadCap)
    }

    public static func chunkCount(byteLength: Int, payloadBudget: Int) -> Int {
        guard byteLength > 0, payloadBudget > 0 else { return 0 }
        return (byteLength - 1) / payloadBudget + 1
    }
}

public enum NiuBLEProjectionPacing {
    // 2 s below 30 km/h, 3 s at or above 30 km/h, safe 3 s fallback.
    public static func interval(speedKmh: Double?) -> TimeInterval {
        guard let speedKmh = speedKmh, speedKmh.isFinite else { return 3 }
        return speedKmh >= 30 ? 3 : 2
    }
}

public struct NiuBLEProjectionTransferDescriptor: Equatable {
    public let metadata: NiuBLEProjectionMetadata
    public let chunkCount: UInt16
    public let payloadBudget: Int
    public let checksumType: UInt8
    public let checksumValue: UInt32
    /// Authorized V3-derived target (0x12/0x25) when the caller supplied an
    /// explicit version-table policy; nil keeps the pre-existing target path.
    public let checksumTarget: Int?

    public init(metadata: NiuBLEProjectionMetadata,
                chunkCount: UInt16,
                payloadBudget: Int,
                checksumType: UInt8,
                checksumValue: UInt32,
                checksumTarget: Int? = nil) {
        self.metadata = metadata
        self.chunkCount = chunkCount
        self.payloadBudget = payloadBudget
        self.checksumType = checksumType
        self.checksumValue = checksumValue
        self.checksumTarget = checksumTarget
    }

    /// Canonical local 13-byte navigation file info for this descriptor.
    public var fileInfo: NiuBLEProjectionFileInfo {
        NiuBLEProjectionFileInfo(metadata: metadata)
    }
}

public enum NiuBLEProjectionMessage: Equatable {
    case transferStart(NiuBLEProjectionTransferDescriptor)
    case metadata(NiuBLEProjectionMetadata)
    case dataChunk(index: UInt16, payload: Data)
    case confirmRequest(throughIndex: UInt16)
}

public struct NiuBLEProjectionAcknowledgement: Equatable {
    public let sessionToken: UInt32
    public let confirmedThroughIndex: UInt16
    /// Semantic selective-retransmit hint; never a wire command. Empty means all
    /// chunks through `confirmedThroughIndex` were received.
    public let missingIndices: [UInt16]

    public init(sessionToken: UInt32, confirmedThroughIndex: UInt16, missingIndices: [UInt16] = []) {
        self.sessionToken = sessionToken
        self.confirmedThroughIndex = confirmedThroughIndex
        self.missingIndices = missingIndices
    }
}

/// Distinct, typed legacy command-05 retransmit confirmation. It is never
/// interchangeable with a normal 20-byte command-04 group acknowledgement.
public struct NiuBLEProjectionChunkAcknowledgement: Equatable, Sendable {
    public let sessionToken: UInt32
    public let index: UInt16

    public init(sessionToken: UInt32, index: UInt16) {
        self.sessionToken = sessionToken
        self.index = index
    }
}

// An explicitly supplied, already-authorized transport. Implementations are
// responsible for the actual radio/wire behavior and for reporting truthful
// connection and session state. The sender captures sessionToken at begin()
// and requires it to stay unchanged for that file; a token change fails the
// active transfer closed. Offline adapters must therefore use a token that is
// unique per file (or an equivalent local per-file binding), and rotate it
// before the next begin().
public protocol NiuBLEProjectionTransport: AnyObject {
    var sessionToken: UInt32 { get }
    var isConnected: Bool { get }
    var mtu: Int { get }
    var protocolVersion: Int { get }
    func send(_ message: NiuBLEProjectionMessage) throws
}

/// Optional small UI boundary. A real System Connected or matched GATT service is
/// never business-ready; only an explicitly supplied authorized session maps to
/// `.ready`. The local loopback never uses this to imply authorization.
public enum NiuBLEControllerPhase: Equatable, Sendable {
    case idle
    case connecting
    case systemConnected
    case serviceDetected
    case disconnected
    case error
}

public enum NiuBLEControllerState: Equatable, Sendable {
    case idle
    case connecting
    case systemConnected
    case serviceDetectedWaitingForAuthorizedSession
    case ready
    case disconnected
    case error

    public var title: String {
        switch self {
        case .idle: return NiuBLECL("空闲")
        case .connecting: return NiuBLECL("正在连接")
        case .systemConnected: return NiuBLECL("系统已连接")
        case .serviceDetectedWaitingForAuthorizedSession: return NiuBLECL("服务已发现，等待已授权车辆会话")
        case .ready: return NiuBLECL("已授权会话就绪")
        case .disconnected: return NiuBLECL("已断开")
        case .error: return NiuBLECL("连接错误")
        }
    }
}

public enum NiuBLEControllerStateMapping {
    public static func state(for phase: NiuBLEControllerPhase,
                             authorizedSessionReady: Bool) -> NiuBLEControllerState {
        switch phase {
        case .idle: return .idle
        case .connecting: return .connecting
        case .systemConnected: return .systemConnected
        case .serviceDetected:
            return authorizedSessionReady ? .ready : .serviceDetectedWaitingForAuthorizedSession
        case .disconnected: return .disconnected
        case .error: return .error
        }
    }
}

/// An explicitly supplied ready session, if a future authorized adapter exists.
/// Identity is stable for one connection; readiness can drop to false on
/// timeout, disconnect or cancellation, which fails the sender closed.
/// Replies are delivered separately to `NiuBLEProjectionSender.receive`.
public protocol NiuBLEProjectionAuthorizedSession: AnyObject {
    var connectionGeneration: UInt32 { get }
    var isReady: Bool { get }
    var mtu: Int { get }
    var protocolVersion: Int { get }
    func send(_ message: NiuBLEProjectionMessage) throws
}

public final class NiuBLEProjectionAuthorizedSessionTransport: NiuBLEProjectionTransport {
    private let session: NiuBLEProjectionAuthorizedSession

    public init(session: NiuBLEProjectionAuthorizedSession) {
        self.session = session
    }

    public var sessionToken: UInt32 { session.connectionGeneration }
    public var isConnected: Bool { session.isReady }
    public var mtu: Int { session.mtu }
    public var protocolVersion: Int { session.protocolVersion }

    public func send(_ message: NiuBLEProjectionMessage) throws {
        try session.send(message)
    }
}

/// How one encoded navigation frame is handed to the radio. Control frames and
/// the final data chunk use acknowledged writes; legacy JPEG interior chunks may
/// use unacknowledged writes when the peer and characteristic support them.
enum NiuBLEProjectionWriteMode: Equatable {
    case acknowledged
    case unacknowledged
}

/// An explicitly injected, already-authorized navigation-only channel. There is
/// no default provider, no generic byte-send API, and no packet builder here.
/// Implementations must own real device/connection identity and a verified
/// navigation-only encoder.
protocol NiuBLEProjectionNavigationChannel: AnyObject {
    var connectionGeneration: UInt32 { get }
    var isReady: Bool { get }
    var protocolVersion: Int { get }
    /// Negotiated ATT MTU supplied by the authorized adapter; never inferred
    /// from the observed write limit.
    var mtu: Int { get }
    /// `maximumWriteValueLength(for: .withResponse)` observed at bind time.
    var maximumWriteLength: Int { get }
    /// Whether `.withoutResponse` writes are supported for this characteristic.
    var supportsWriteWithoutResponse: Bool { get }
    /// `maximumWriteValueLength(for: .withoutResponse)`; zero disables mixed writes.
    var maximumWriteLengthWithoutResponse: Int { get }
    /// Encode one semantic navigation message with the injected authorized codec.
    func encodeNavigationFrame(_ message: NiuBLEProjectionMessage) throws -> Data
    /// Start exactly one acknowledged characteristic write. The completion must
    /// be called exactly once, from any queue.
    func writeNavigationFrame(_ frame: Data, completion: @escaping (Result<Void, Error>) -> Void)
    /// Start exactly one write in the requested mode. Conformers that only
    /// implement the acknowledged overload inherit a safe fallback below.
    func writeNavigationFrame(_ frame: Data,
                              mode: NiuBLEProjectionWriteMode,
                              completion: @escaping (Result<Void, Error>) -> Void)
    /// Best-effort cancellation of a queued or stalled write after failure.
    func cancelPendingNavigationWrite()
    /// Optional control-stage gate owned by the authorized navigation provider.
    /// No default gate: providers without controls keep the existing behavior.
    var navigationControlGate: NiuBLEProjectionNavigationControlGate? { get }
}

extension NiuBLEProjectionNavigationChannel {
    var navigationControlGate: NiuBLEProjectionNavigationControlGate? { nil }
    /// Mixed legacy writes are opt-in and require the characteristic to advertise
    /// `.writeWithoutResponse`. A channel that does not override this keeps the
    /// fully acknowledged path.
    var supportsWriteWithoutResponse: Bool { false }
    /// `maximumWriteValueLength(for: .withoutResponse)`; zero disables mixed writes.
    var maximumWriteLengthWithoutResponse: Int { 0 }
    /// Default keeps older channels on the acknowledged path.
    func writeNavigationFrame(_ frame: Data,
                              mode: NiuBLEProjectionWriteMode,
                              completion: @escaping (Result<Void, Error>) -> Void) {
        writeNavigationFrame(frame, completion: completion)
    }
    /// Best-effort cancellation of a queued or stalled write after the caller
    /// already failed closed. Default channels have no persistent pending state.
    func cancelPendingNavigationWrite() {}
}

/// Optional, opt-in encoder for legacy v10/v20 command-05 retransmit chunks.
/// A channel opts in only when it can validate the normal legacy chunk output
/// and produce a real command-05 frame for exactly one requested missing chunk.
/// There is deliberately no fallback to the normal command-04 encoder.
protocol NiuBLEProjectionSelectiveRetransmitChannel: AnyObject {
    var supportsSelectiveRetransmit: Bool { get }
    func encodeSelectiveRetransmitChunk(index: UInt16, payload: Data) throws -> Data
}

enum NiuBLEProjectionNavigationTransportError: Error, Equatable, CustomStringConvertible {
    case staleConnection
    case notReady
    case invalidFrame
    case writeLimitExceeded(limit: Int)
    case queueFull
    case timedOut
    case writeFailed
    case closed

    var description: String {
        switch self {
        case .staleConnection: return "navigation connection generation changed"
        case .notReady: return "authorized navigation channel is not ready"
        case .invalidFrame: return "authorized encoder produced an empty frame"
        case .writeLimitExceeded(let limit): return "frame exceeds observed write limit \(limit)"
        case .queueFull: return "navigation write queue is full"
        case .timedOut: return "navigation write timed out"
        case .writeFailed: return "navigation write failed"
        case .closed: return "navigation transport is closed"
        }
    }
}

/// Optional transport capability exposing the observed with-response GATT
/// write capacity. It is used only to clamp the task-MTU budget further down;
/// a missing or zero value keeps the existing transport-derived budget.
protocol NiuBLEProjectionWriteCapacitySource: AnyObject {
    var observedMaximumWriteLength: Int { get }
}

/// Optional transport capability used by the sender to learn when the group tail
/// frame has actually completed on the radio. A transport that does not support
/// this keeps the legacy "timeout starts at enqueue" behavior.
protocol NiuBLEProjectionWriteReportingTransport: AnyObject {
    func addWriteCompletionObserver(_ observer: AnyObject,
                                    handler: @escaping (NiuBLEProjectionMessage, TimeInterval) -> Void)
    func removeWriteCompletionObserver(_ observer: AnyObject)
}

/// Optional group-aware legacy transport. The sender marks every group tail as
/// an acknowledged data chunk, so no synthetic `.confirmRequest` frame is sent on
/// the mixed v10/v20 wire. Retransmissions are always acknowledged. The callback
/// fires once, when the acknowledged tail write completes; a transport that does
/// not conform keeps the semantic-confirm behavior.
protocol NiuBLEProjectionGroupTailTransport: AnyObject {
    /// True only when this transport is a legacy v10/v20 transport that writes
    /// acknowledged group tails instead of a separate confirm frame.
    var usesAcknowledgedGroupTails: Bool { get }
    /// Observed with-response write capacity; frames carry 8 protocol bytes.
    var observedMaximumWriteLength: Int { get }
    /// True only while the acknowledged tail for this exact group is the write
    /// currently handed to the channel (not merely queued behind other frames).
    func isAcknowledgedTailInFlight(expectedIndex: UInt16) -> Bool
    /// Submits one data chunk. `tailCompletion` fires once when the acknowledged
    /// group tail write completes, on the same serial queue that called this
    /// method; the sender must not be mutated from any other queue.
    func sendDataChunk(_ message: NiuBLEProjectionMessage,
                       isGroupEnd: Bool,
                       retransmit: Bool,
                       tailCompletion: ((TimeInterval) -> Void)?) throws
}

/// Optional, opt-in selective retransmit path for legacy v10/v20 mixed JPEG
/// transfers. It sends exactly one acknowledged command-05 chunk and reports
/// only its link-write completion; the separate business reply is delivered to
/// the sender through the typed chunk acknowledgement path.
protocol NiuBLEProjectionSelectiveRetransmitTransport: AnyObject {
    var supportsSelectiveRetransmit: Bool { get }
    func sendSelectiveRetransmit(index: UInt16,
                                 payload: Data,
                                 writeCompletion: @escaping (Result<TimeInterval, Error>) -> Void) throws
}

/// Small internal transport for a future authorized navigation-only adapter.
/// It serializes writes, binds to the live connection generation, checks the
/// observed write limit, fails closed on timeout or disconnect, and only
/// forwards ephemeral notifications for the active generation. Legacy v10/v20
/// JPEG interior chunks use unacknowledged writes when the channel supports
/// them; control frames, the final chunk and retransmissions stay acknowledged.
/// It is never constructed by the app UI and has no default channel or encoder.
final class NiuBLEProjectionNavigationTransport: NiuBLEProjectionTransport,
                                                 NiuBLEProjectionWriteReportingTransport,
                                                 NiuBLEProjectionGroupTailTransport,
                                                 NiuBLEProjectionSelectiveRetransmitTransport,
                                                 NiuBLEProjectionWriteCapacitySource {
    enum State: Equatable {
        case idle
        case writing
        case failed(NiuBLEProjectionNavigationTransportError)
        case closed
    }

    private struct PendingFrame {
        let message: NiuBLEProjectionMessage
        let frame: Data
        let mode: NiuBLEProjectionWriteMode
        let tailCompletion: ((TimeInterval) -> Void)?
        let retransmitCompletion: ((Result<TimeInterval, Error>) -> Void)?
        let compatibilityCompletion: ((Result<Void, Error>) -> Void)?
        let bypassControlGate: Bool

        init(message: NiuBLEProjectionMessage,
             frame: Data,
             mode: NiuBLEProjectionWriteMode,
             tailCompletion: ((TimeInterval) -> Void)?,
             retransmitCompletion: ((Result<TimeInterval, Error>) -> Void)?,
             compatibilityCompletion: ((Result<Void, Error>) -> Void)? = nil,
             bypassControlGate: Bool = false) {
            self.message = message
            self.frame = frame
            self.mode = mode
            self.tailCompletion = tailCompletion
            self.retransmitCompletion = retransmitCompletion
            self.compatibilityCompletion = compatibilityCompletion
            self.bypassControlGate = bypassControlGate
        }
    }

    private let channel: NiuBLEProjectionNavigationChannel
    private let controlGate: NiuBLEProjectionNavigationControlGate?
    private let boundGeneration: UInt32
    private let boundMaximumWriteLength: Int
    private let boundMaximumWriteLengthWithoutResponse: Int
    private let timeout: TimeInterval
    private let maximumQueuedFrames: Int
    private let clock: () -> TimeInterval
    private let lock = NSLock()
    private let timeoutQueue = DispatchQueue(label: "carkit.niu.navigation.timeout")
    private var pendingFrames: [PendingFrame] = []
    // A gated navigation photo owns one deadline, including both control replies.
    // Per-write timeouts remain independent and never extend this window.
    private var photo: (id: UUID, deadline: TimeInterval, extended: Bool)?
    private struct SlowPhotoPacing {
        let startedAt: TimeInterval
        var lastChunkStartedAt: TimeInterval? = nil
        var startedChunk = false
    }
    private var slowPhotoPacing: SlowPhotoPacing?
    private var cancelSlowPacingWake: (() -> Void)?
    private var slowPacingWakeToken: UInt64 = 0
    private let slowPacingScheduler: (TimeInterval, @escaping () -> Void) -> (() -> Void)
    /// Extended v21 reply deadline after the acknowledged tail write completes.
    fileprivate var v21PhotoReplyWindow: TimeInterval = NiuBLEProjectionSender.v21ReplyWindow

    fileprivate func reservePhoto() throws -> UUID? {
        guard let controlGate else { return nil }
        if let provider = controlGate as? NiuBLEAuthorizedNavigationModuleProvider, !provider.preparePhoto() {
            throw NiuBLEProjectionError.busy
        }
        lock.lock()
        defer { lock.unlock() }
        guard photo == nil, isHealthyLocked(), !writeInFlight, pendingFrames.isEmpty else {
            throw NiuBLEProjectionError.busy
        }
        let id = UUID()
        photo = (id, clock() + 4, false)
        schedulePhotoTimeout(id, after: 4, extended: false)
        return id
    }

    private func schedulePhotoTimeout(_ id: UUID, after delay: TimeInterval, extended: Bool) {
        timeoutQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.closePhoto(id, success: false, timeoutPhase: extended)
        }
    }

    fileprivate func closePhoto(_ id: UUID, success: Bool, timeoutPhase: Bool? = nil) {
        lock.lock()
        guard photo?.id == id, timeoutPhase == nil || photo?.extended == timeoutPhase else {
            lock.unlock()
            return
        }
        slowPhotoPacing = nil
        cancelSlowPacingWakeLocked()
        if success { photo = nil } else { failLocked(timeoutPhase != nil ? .timedOut : .closed) }
        lock.unlock()
        if !success { cancelPendingChannelWrite() }
    }

    fileprivate func beginSlowV21Photo(at now: TimeInterval) {
        lock.lock()
        cancelSlowPacingWakeLocked()
        slowPhotoPacing = protocolVersion == 21 ? SlowPhotoPacing(startedAt: now) : nil
        lock.unlock()
    }

    private func cancelSlowPacingWakeLocked() {
        slowPacingWakeToken &+= 1
        let cancel = cancelSlowPacingWake
        cancelSlowPacingWake = nil
        cancel?()
    }

    private var photoExpiredLocked: Bool {
        guard let photo else { return false }
        return clock() >= photo.deadline
    }
    private var writeInFlight = false
    private var writeToken: UInt64 = 0
    private var inFlightMessage: NiuBLEProjectionMessage?
    private var inFlightTailCompletion: ((TimeInterval) -> Void)?
    private var inFlightRetransmitCompletion: ((Result<TimeInterval, Error>) -> Void)?
    private var inFlightCompatibilityCompletion: ((Result<Void, Error>) -> Void)?
    private var inFlightCompatibilityFrame = false
    private var currentState: State = .idle
    private var notificationObserver: ((Data) -> Void)?
    private var writeObservers: [ObjectIdentifier: (NiuBLEProjectionMessage, TimeInterval) -> Void] = [:]
    private var expectedChunkCount = 0
    private var sentChunkIndices: Set<UInt16> = []
    private var reportedFragmentationMode = false

    init(channel: NiuBLEProjectionNavigationChannel,
         timeout: TimeInterval = 5,
         maximumQueuedFrames: Int = 256,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         slowPacingScheduler: @escaping (TimeInterval, @escaping () -> Void) -> (() -> Void) = { delay, action in
             let item = DispatchWorkItem(block: action)
             DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: item)
             return { item.cancel() }
         }) {
        precondition(timeout > 0 && timeout.isFinite)
        precondition(maximumQueuedFrames > 0)
        self.channel = channel
        self.boundGeneration = channel.connectionGeneration
        self.boundMaximumWriteLength = channel.maximumWriteLength
        self.boundMaximumWriteLengthWithoutResponse = channel.maximumWriteLengthWithoutResponse
        self.timeout = timeout
        self.maximumQueuedFrames = maximumQueuedFrames
        self.clock = now
        self.slowPacingScheduler = slowPacingScheduler
        self.controlGate = channel.navigationControlGate
        self.controlGate?.setNavigationControlGateChangeHandler { [weak self] in
            self?.navigationControlGateChanged()
        }
    }

    var sessionToken: UInt32 { boundGeneration }
    fileprivate func reportPhotoReply(_ message: String) {
        (controlGate as? NiuBLEAuthorizedNavigationModuleProvider)?.onPhotoEvent?("蓝牙图片 · " + message)
    }
    var mtu: Int { channel.mtu }
    var protocolVersion: Int { channel.protocolVersion }
    var observedMaximumWriteLength: Int { boundMaximumWriteLength }
    /// True for both legacy and v2.1: the group tail is always an acknowledged
    /// data chunk, never a synthetic confirm frame. Legacy interior chunks may
    /// still use unacknowledged writes; v2.1 keeps every chunk acknowledged and
    /// never uses the legacy mixed-write format.
    var usesAcknowledgedGroupTails: Bool { protocolVersion < 21 || controlGate != nil }
    var supportsSelectiveRetransmit: Bool {
        guard protocolVersion == 10 || protocolVersion == 20 ||
              (protocolVersion == 21 && controlGate is NiuBLEAuthorizedNavigationModuleProvider),
              let selectiveChannel = channel as? NiuBLEProjectionSelectiveRetransmitChannel else {
            return false
        }
        return selectiveChannel.supportsSelectiveRetransmit
    }

    func isAcknowledgedTailInFlight(expectedIndex: UInt16) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard writeInFlight, inFlightTailCompletion != nil,
              let message = inFlightMessage,
              case .dataChunk(let index, _) = message else { return false }
        return index == expectedIndex
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isHealthyLocked()
    }

    var compatibilityProvider: NiuBLEAuthorizedNavigationModuleProvider? {
        controlGate as? NiuBLEAuthorizedNavigationModuleProvider
    }

    /// Sends one already-encoded frame from the explicit Play-only compatibility
    /// strategy. It bypasses the normal control handshake gate, prefers an
    /// unacknowledged write when the channel supports it and fits, and reports
    /// only link-write completion (never a fabricated business ACK).
    func sendCompatibilityFrame(_ frame: Data,
                                completion: @escaping (Result<Void, Error>) -> Void) throws {
        guard !frame.isEmpty, frame.count <= NiuBLEImageFrame.maximumFrameBytes else {
            throw NiuBLEProjectionNavigationTransportError.invalidFrame
        }
        lock.lock()
        switch currentState {
        case .closed:
            lock.unlock()
            throw NiuBLEProjectionNavigationTransportError.closed
        case .failed(let error):
            lock.unlock()
            throw error
        case .idle, .writing:
            break
        }
        guard channel.isReady, channel.connectionGeneration == boundGeneration else {
            let error = NiuBLEProjectionNavigationTransportError.staleConnection
            failLocked(error)
            lock.unlock()
            cancelPendingChannelWrite()
            throw error
        }
        var mode = NiuBLEProjectionWriteMode.acknowledged
        if channel.supportsWriteWithoutResponse {
            let unacknowledgedLimit = min(boundMaximumWriteLengthWithoutResponse,
                                          channel.maximumWriteLengthWithoutResponse)
            if unacknowledgedLimit > 0, frame.count <= unacknowledgedLimit {
                mode = .unacknowledged
            }
        }
        let writeLimit = writeLimitLocked(for: mode)
        guard writeLimit > 0, frame.count <= writeLimit else {
            let error = NiuBLEProjectionNavigationTransportError.writeLimitExceeded(
                limit: max(0, writeLimit)
            )
            failLocked(error)
            lock.unlock()
            cancelPendingChannelWrite()
            throw error
        }
        guard pendingFrames.count < maximumQueuedFrames else {
            let error = NiuBLEProjectionNavigationTransportError.queueFull
            failLocked(error)
            lock.unlock()
            cancelPendingChannelWrite()
            throw error
        }
        pendingFrames.append(PendingFrame(
            message: .dataChunk(index: 0, payload: Data()),
            frame: frame,
            mode: mode,
            tailCompletion: nil,
            retransmitCompletion: nil,
            compatibilityCompletion: completion,
            bypassControlGate: true
        ))
        let startWrite = !writeInFlight
        lock.unlock()
        if startWrite { startNextWrite() }
    }

    /// Drops queued/in-flight compatibility work on stop without implying success.
    /// An in-flight compatibility frame is cancelled on the bound channel and its
    /// token is retired so a late completion can never write or extend another job.
    func cancelCompatibilityFrames() {
        var completions: [(Result<Void, Error>) -> Void] = []
        var shouldCancelChannel = false
        lock.lock()
        for pending in pendingFrames {
            if let completion = pending.compatibilityCompletion { completions.append(completion) }
        }
        pendingFrames.removeAll { $0.bypassControlGate }
        if let completion = inFlightCompatibilityCompletion {
            completions.append(completion)
            inFlightCompatibilityCompletion = nil
        }
        if inFlightCompatibilityFrame {
            inFlightCompatibilityFrame = false
            inFlightMessage = nil
            inFlightTailCompletion = nil
            inFlightRetransmitCompletion = nil
            writeInFlight = false
            writeToken &+= 1
            if currentState == .writing { currentState = .idle }
            shouldCancelChannel = true
        }
        lock.unlock()
        if shouldCancelChannel { cancelPendingChannelWrite() }
        for completion in completions {
            completion(.failure(NiuBLEProjectionNavigationTransportError.closed))
        }
    }

    var state: State {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    var pendingWriteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingFrames.count
    }

    func setNotificationObserver(_ observer: ((Data) -> Void)?) {
        lock.lock()
        notificationObserver = observer
        lock.unlock()
    }

    func addWriteCompletionObserver(_ observer: AnyObject,
                                    handler: @escaping (NiuBLEProjectionMessage, TimeInterval) -> Void) {
        lock.lock()
        writeObservers[ObjectIdentifier(observer)] = handler
        lock.unlock()
    }

    func removeWriteCompletionObserver(_ observer: AnyObject) {
        lock.lock()
        writeObservers.removeValue(forKey: ObjectIdentifier(observer))
        lock.unlock()
    }

    func send(_ message: NiuBLEProjectionMessage) throws {
        let frame = try channel.encodeNavigationFrame(message)
        guard !frame.isEmpty else {
            throw NiuBLEProjectionNavigationTransportError.invalidFrame
        }

        var startWrite = false
        lock.lock()
        switch currentState {
        case .closed:
            lock.unlock()
            throw NiuBLEProjectionNavigationTransportError.closed
        case .failed(let error):
            lock.unlock()
            throw error
        case .idle, .writing:
            break
        }
        guard channel.isReady, channel.connectionGeneration == boundGeneration else {
            let error = NiuBLEProjectionNavigationTransportError.staleConnection
            failLocked(error)
            lock.unlock()
            cancelPendingChannelWrite()
            throw error
        }
        let mode = writeModeLocked(for: message, frameCount: frame.count)
        let writeLimit = writeLimitLocked(for: mode)
        guard writeLimit > 0, frame.count <= writeLimit else {
            let error = NiuBLEProjectionNavigationTransportError.writeLimitExceeded(
                limit: max(0, writeLimit)
            )
            failLocked(error)
            lock.unlock()
            cancelPendingChannelWrite()
            throw error
        }
        guard pendingFrames.count < maximumQueuedFrames else {
            let error = NiuBLEProjectionNavigationTransportError.queueFull
            failLocked(error)
            lock.unlock()
            cancelPendingChannelWrite()
            throw error
        }
        pendingFrames.append(PendingFrame(message: message, frame: frame, mode: mode,
                                          tailCompletion: nil,
                                          retransmitCompletion: nil))
        startWrite = !writeInFlight
        lock.unlock()

        if startWrite {
            startNextWrite()
        }
    }

    /// Group-aware legacy chunk submission from the sender. The sender owns the
    /// group boundary and retransmit intent, so every group tail and every
    /// retransmission is acknowledged; only ordinary interior chunks may skip the
    /// response. No separate confirm frame is encoded here.
    func sendDataChunk(_ message: NiuBLEProjectionMessage,
                       isGroupEnd: Bool,
                       retransmit: Bool,
                       tailCompletion: ((TimeInterval) -> Void)?) throws {
        guard case .dataChunk = message else {
            throw NiuBLEProjectionNavigationTransportError.invalidFrame
        }
        let frame = try channel.encodeNavigationFrame(message)
        guard !frame.isEmpty else {
            throw NiuBLEProjectionNavigationTransportError.invalidFrame
        }

        var startWrite = false
        lock.lock()
        switch currentState {
        case .closed:
            lock.unlock()
            throw NiuBLEProjectionNavigationTransportError.closed
        case .failed(let error):
            lock.unlock()
            throw error
        case .idle, .writing:
            break
        }
        guard channel.isReady, channel.connectionGeneration == boundGeneration else {
            let error = NiuBLEProjectionNavigationTransportError.staleConnection
            failLocked(error)
            lock.unlock()
            cancelPendingChannelWrite()
            throw error
        }
        let mode: NiuBLEProjectionWriteMode
        if isGroupEnd || retransmit || protocolVersion > 21
            || !channel.supportsWriteWithoutResponse {
            mode = .acknowledged
        } else {
            let limit = min(boundMaximumWriteLengthWithoutResponse,
                            channel.maximumWriteLengthWithoutResponse)
            mode = (limit > 0 && frame.count <= limit) ? .unacknowledged : .acknowledged
        }
        var fragmentationMessage: String?
        if protocolVersion == 21, !reportedFragmentationMode, !isGroupEnd, !retransmit {
            reportedFragmentationMode = true
            if mode == .unacknowledged {
                fragmentationMessage = NiuBLECL("协议 21 分片模式 · 组内普通片无响应优先，开始/图片信息/组尾/补发保持有响应")
            } else {
                let reason: String
                if !channel.supportsWriteWithoutResponse {
                    reason = NiuBLECL("TX 特征不支持无响应写入")
                } else if boundMaximumWriteLengthWithoutResponse <= 0 || channel.maximumWriteLengthWithoutResponse <= 0 {
                    reason = NiuBLECL("无响应写入上限不可用")
                } else {
                    reason = NiuBLECL("无响应帧长超过上限")
                }
                fragmentationMessage = NiuBLECL("协议 21 分片回退 · 组内普通片改用有响应（") + reason + "）"
            }
        }
        let writeLimit = writeLimitLocked(for: mode)
        guard writeLimit > 0, frame.count <= writeLimit else {
            let error = NiuBLEProjectionNavigationTransportError.writeLimitExceeded(
                limit: max(0, writeLimit)
            )
            failLocked(error)
            lock.unlock()
            cancelPendingChannelWrite()
            throw error
        }
        guard pendingFrames.count < maximumQueuedFrames else {
            let error = NiuBLEProjectionNavigationTransportError.queueFull
            failLocked(error)
            lock.unlock()
            cancelPendingChannelWrite()
            throw error
        }
        pendingFrames.append(PendingFrame(message: message,
                                          frame: frame,
                                          mode: mode,
                                          tailCompletion: isGroupEnd ? tailCompletion : nil,
                                          retransmitCompletion: nil))
        startWrite = !writeInFlight
        lock.unlock()
        if let fragmentationMessage {
            reportPhotoReply(fragmentationMessage)
        }

        if startWrite {
            startNextWrite()
        }
    }

    /// Legacy mixed selective retransmit: encode and send exactly one original
    /// chunk as acknowledged command 05. The frame is validated here before it
    /// can enter the write queue, so a channel that returns command 04 or a
    /// malformed legacy frame fails closed without writing anything.
    func sendSelectiveRetransmit(index: UInt16,
                                 payload: Data,
                                 writeCompletion: @escaping (Result<TimeInterval, Error>) -> Void) throws {
        guard protocolVersion == 10 || protocolVersion == 20 ||
              (protocolVersion == 21 && controlGate is NiuBLEAuthorizedNavigationModuleProvider),
              !payload.isEmpty,
              let selectiveChannel = channel as? NiuBLEProjectionSelectiveRetransmitChannel,
              selectiveChannel.supportsSelectiveRetransmit else {
            throw NiuBLEProjectionNavigationTransportError.invalidFrame
        }
        let frame: Data
        do {
            frame = try selectiveChannel.encodeSelectiveRetransmitChunk(index: index,
                                                                        payload: payload)
        } catch {
            lock.lock()
            failLocked(.invalidFrame)
            lock.unlock()
            throw NiuBLEProjectionNavigationTransportError.invalidFrame
        }
        let validFrame: Bool
        if protocolVersion == 21, let source = controlGate as? NiuBLEAuthorizedNavigationTargetSource {
            validFrame = NiuBLEImageFrame.chunk(version: 21, target: source.navigationTargetID,
                                                index: Int(index), retransmit: true, payload: payload) == frame
        } else {
            validFrame = isValidLegacyRetransmitFrame(frame, index: index, payload: payload)
        }
        guard validFrame else {
            lock.lock()
            failLocked(.invalidFrame)
            lock.unlock()
            throw NiuBLEProjectionNavigationTransportError.invalidFrame
        }

        var startWrite = false
        lock.lock()
        switch currentState {
        case .closed:
            lock.unlock()
            throw NiuBLEProjectionNavigationTransportError.closed
        case .failed(let error):
            lock.unlock()
            throw error
        case .idle, .writing:
            break
        }
        guard channel.isReady, channel.connectionGeneration == boundGeneration else {
            let error = NiuBLEProjectionNavigationTransportError.staleConnection
            failLocked(error)
            lock.unlock()
            cancelPendingChannelWrite()
            throw error
        }
        let mode = NiuBLEProjectionWriteMode.acknowledged
        let writeLimit = writeLimitLocked(for: mode)
        guard writeLimit > 0, frame.count <= writeLimit else {
            let error = NiuBLEProjectionNavigationTransportError.writeLimitExceeded(
                limit: max(0, writeLimit)
            )
            failLocked(error)
            lock.unlock()
            cancelPendingChannelWrite()
            throw error
        }
        guard pendingFrames.count < maximumQueuedFrames else {
            let error = NiuBLEProjectionNavigationTransportError.queueFull
            failLocked(error)
            lock.unlock()
            cancelPendingChannelWrite()
            throw error
        }
        pendingFrames.append(PendingFrame(
            message: .dataChunk(index: index, payload: payload),
            frame: frame,
            mode: mode,
            tailCompletion: nil,
            retransmitCompletion: writeCompletion
        ))
        startWrite = !writeInFlight
        lock.unlock()

        if startWrite {
            startNextWrite()
        }
    }

    private func isValidLegacyRetransmitFrame(_ frame: Data,
                                              index: UInt16,
                                              payload: Data) -> Bool {
        let bytes = [UInt8](frame)
        guard bytes.count == payload.count + 8,
              bytes[0] == 0x05 else { return false }
        let echoed = (Int(bytes[1]) << 24)
            | (Int(bytes[2]) << 16)
            | (Int(bytes[3]) << 8)
            | Int(bytes[4])
        guard echoed == Int(index) else { return false }
        let size = (Int(bytes[5]) << 8) | Int(bytes[6])
        guard size == payload.count,
              Data(bytes[7..<(7 + payload.count)]) == payload else { return false }
        var sum = 0
        for position in 0..<(bytes.count - 1) {
            sum = (sum + Int(bytes[position])) & 0xFF
        }
        return bytes[bytes.count - 1] == UInt8(sum)
    }

    /// Only a notification carrying the bound, live generation reaches the
    /// observer. The payload is not parsed or promoted to a semantic ACK here.
    func deliverNotification(_ data: Data, generation: UInt32) {
        lock.lock()
        guard generation == boundGeneration,
              isHealthyLocked(),
              let observer = notificationObserver else {
            lock.unlock()
            return
        }
        lock.unlock()
        observer(data)
    }

    func invalidate() {
        lock.lock()
        photo = nil
        slowPhotoPacing = nil
        cancelSlowPacingWakeLocked()
        currentState = .closed
        writeInFlight = false
        writeToken &+= 1
        let pendingCompatibility = pendingFrames.compactMap { $0.compatibilityCompletion }
        let inFlightCompatibility = inFlightCompatibilityCompletion
        pendingFrames.removeAll()
        inFlightMessage = nil
        inFlightTailCompletion = nil
        inFlightRetransmitCompletion = nil
        inFlightCompatibilityCompletion = nil
        inFlightCompatibilityFrame = false
        notificationObserver = nil
        writeObservers.removeAll()
        lock.unlock()
        cancelPendingChannelWrite()
        for completion in pendingCompatibility {
            completion(.failure(NiuBLEProjectionNavigationTransportError.closed))
        }
        inFlightCompatibility?(.failure(NiuBLEProjectionNavigationTransportError.closed))
    }

    /// Explicit stop/cancel while the connection may remain valid: drop all
    /// queued and in-flight writes, invalidate their completion tokens and
    /// release the photo reservation so stale callbacks cannot write or extend
    /// a later transfer. The transport itself stays reusable after a completed
    /// control handshake; an ambiguous partial control exchange fails closed
    /// through the existing verified module cleanup instead.
    func cancelActivePhoto() {
        lock.lock()
        let hadWork = photo != nil || writeInFlight || !pendingFrames.isEmpty
        let pendingCompatibility = pendingFrames.compactMap { $0.compatibilityCompletion }
        let inFlightCompatibility = inFlightCompatibilityCompletion
        photo = nil
        slowPhotoPacing = nil
        cancelSlowPacingWakeLocked()
        pendingFrames.removeAll()
        writeInFlight = false
        writeToken &+= 1
        inFlightMessage = nil
        inFlightTailCompletion = nil
        inFlightRetransmitCompletion = nil
        inFlightCompatibilityCompletion = nil
        inFlightCompatibilityFrame = false
        if case .writing = currentState { currentState = .idle }
        lock.unlock()
        if hadWork { cancelPendingChannelWrite() }
        for completion in pendingCompatibility {
            completion(.failure(NiuBLEProjectionNavigationTransportError.closed))
        }
        inFlightCompatibility?(.failure(NiuBLEProjectionNavigationTransportError.closed))
        (controlGate as? NiuBLEAuthorizedNavigationModuleProvider)?.cancelActivePhotoControl()
    }

    /// Control frames always request a response. Legacy JPEG interior chunks are
    /// unacknowledged only when the channel advertises support, the frame fits the
    /// observed without-response limit, it is not the final chunk, and it is not a
    /// retransmission. Everything else stays conservatively acknowledged.
    private func writeModeLocked(for message: NiuBLEProjectionMessage,
                                 frameCount: Int) -> NiuBLEProjectionWriteMode {
        switch message {
        case .transferStart(let descriptor):
            expectedChunkCount = Int(descriptor.chunkCount)
            sentChunkIndices.removeAll()
            return .acknowledged
        case .metadata, .confirmRequest:
            return .acknowledged
        case .dataChunk(let index, _):
            let isFinalChunk = expectedChunkCount > 0 && Int(index) == expectedChunkCount - 1
            let isRetransmission = sentChunkIndices.contains(index)
            sentChunkIndices.insert(index)
            guard protocolVersion <= 21,
                  !isFinalChunk,
                  !isRetransmission,
                  channel.supportsWriteWithoutResponse else {
                return .acknowledged
            }
            let limit = min(boundMaximumWriteLengthWithoutResponse,
                            channel.maximumWriteLengthWithoutResponse)
            guard limit > 0, frameCount <= limit else { return .acknowledged }
            return .unacknowledged
        }
    }

    private func writeLimitLocked(for mode: NiuBLEProjectionWriteMode) -> Int {
        switch mode {
        case .acknowledged:
            return min(boundMaximumWriteLength, channel.maximumWriteLength)
        case .unacknowledged:
            return min(boundMaximumWriteLengthWithoutResponse,
                       channel.maximumWriteLengthWithoutResponse)
        }
    }

    private func isHealthyLocked() -> Bool {
        switch currentState {
        case .closed, .failed:
            return false
        case .idle, .writing:
            return !photoExpiredLocked && channel.isReady && channel.connectionGeneration == boundGeneration
        }
    }

    private func failLocked(_ error: NiuBLEProjectionNavigationTransportError) {
        if error == .timedOut, photo != nil,
           let provider = controlGate as? NiuBLEAuthorizedNavigationModuleProvider,
           let report = provider.onPhotoEvent {
            let stage: String
            switch provider.controlState {
            case .awaitingStart: stage = NiuBLECL("开始传输")
            case .awaitingInfo: stage = NiuBLECL("图片信息")
            case .ready: stage = NiuBLECL("图片分片或补发")
            default: stage = NiuBLECL("图片准备")
            }
            let reason = writeInFlight ? NiuBLECL("等待系统写入完成") : NiuBLECL("未收到下一步业务确认")
            timeoutQueue.async { report(stage + " · " + reason + NiuBLECL("，图片任务超时，请重新连接并授权")) }
        }
        photo = nil
        slowPhotoPacing = nil
        cancelSlowPacingWakeLocked()
        currentState = .failed(error)
        writeInFlight = false
        inFlightMessage = nil
        inFlightTailCompletion = nil
        inFlightRetransmitCompletion = nil
        pendingFrames.removeAll()
        inFlightCompatibilityFrame = false
    }

    private func cancelPendingChannelWrite() {
        channel.cancelPendingNavigationWrite()
    }

    /// A control reply may unblock queued metadata/data, or invalidate the gate.
    /// A stale late callback after invalidation cannot revive the transport.
    private func navigationControlGateChanged() {
        var shouldCancel = false
        lock.lock()
        if let controlGate, controlGate.isNavigationControlGateInvalidated {
            switch currentState {
            case .idle, .writing:
                failLocked(.staleConnection)
                shouldCancel = true
            case .failed, .closed:
                break
            }
            lock.unlock()
            if shouldCancel {
                cancelPendingChannelWrite()
            }
            return
        }
        let canStart = !writeInFlight
        lock.unlock()
        if canStart {
            startNextWrite()
        }
    }

    private func startNextWrite() {
        var pending: PendingFrame?
        var token: UInt64 = 0
        lock.lock()
        guard !writeInFlight, !pendingFrames.isEmpty else {
            lock.unlock()
            return
        }
        switch currentState {
        case .closed, .failed:
            lock.unlock()
            return
        case .idle, .writing:
            break
        }
        if photoExpiredLocked {
            failLocked(.timedOut)
            lock.unlock()
            cancelPendingChannelWrite()
            return
        }
        if let controlGate {
            if controlGate.isNavigationControlGateInvalidated {
                failLocked(.staleConnection)
                lock.unlock()
                cancelPendingChannelWrite()
                return
            }
            if !pendingFrames[0].bypassControlGate,
               !controlGate.allowsNavigationMessage(pendingFrames[0].message) {
                lock.unlock()
                return
            }
        }
        guard channel.isReady, channel.connectionGeneration == boundGeneration else {
            failLocked(.staleConnection)
            lock.unlock()
            cancelPendingChannelWrite()
            return
        }
        let next = pendingFrames[0]
        let writeLimit = writeLimitLocked(for: next.mode)
        guard writeLimit > 0, next.frame.count <= writeLimit else {
            failLocked(.writeLimitExceeded(limit: max(0, writeLimit)))
            lock.unlock()
            cancelPendingChannelWrite()
            return
        }
        let writeNow = clock()
        if let delay = slowPacingDelayLocked(for: next, now: writeNow), delay > 0 {
            if cancelSlowPacingWake != nil {
                lock.unlock()
                return
            }
            slowPacingWakeToken &+= 1
            let wakeToken = slowPacingWakeToken
            let oldCancel = cancelSlowPacingWake
            cancelSlowPacingWake = nil
            lock.unlock()
            oldCancel?()
            let cancel = slowPacingScheduler(delay) { [weak self] in
                self?.slowPacingWakeFired(token: wakeToken)
            }
            lock.lock()
            guard slowPacingWakeToken == wakeToken, slowPhotoPacing != nil,
                  isHealthyLocked(), !writeInFlight else {
                lock.unlock()
                cancel()
                return
            }
            cancelSlowPacingWake = cancel
            lock.unlock()
            return
        }
        if slowPhotoPacing != nil, !next.bypassControlGate, case .dataChunk = next.message {
            slowPhotoPacing?.startedChunk = true
            slowPhotoPacing?.lastChunkStartedAt = writeNow
        }
        pending = pendingFrames.removeFirst()
        writeInFlight = true
        writeToken &+= 1
        token = writeToken
        inFlightMessage = pending?.message
        inFlightTailCompletion = pending?.tailCompletion
        inFlightRetransmitCompletion = pending?.retransmitCompletion
        inFlightCompatibilityCompletion = pending?.compatibilityCompletion
        inFlightCompatibilityFrame = pending?.bypassControlGate ?? false
        currentState = .writing
        lock.unlock()

        guard let pending else { return }
        timeoutQueue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.timedOut(token: token)
        }
        if !pending.bypassControlGate {
            controlGate?.navigationWriteStarting(pending.message)
        }
        channel.writeNavigationFrame(pending.frame, mode: pending.mode) { [weak self] result in
            self?.complete(token: token, result: result)
        }
    }

    private func slowPacingDelayLocked(for pending: PendingFrame, now: TimeInterval) -> TimeInterval? {
        guard let pacing = slowPhotoPacing, !pending.bypassControlGate else { return nil }
        switch pending.message {
        case .metadata:
            return NiuBLEV21SlowSchedule.remaining(NiuBLEV21SlowSchedule.infoOffset,
                                                    startedAt: pacing.startedAt, now: now)
        case .dataChunk:
            if pacing.startedChunk, let last = pacing.lastChunkStartedAt {
                return NiuBLEV21SlowSchedule.remaining(NiuBLEV21SlowSchedule.chunkSpacing,
                                                        startedAt: last, now: now)
            }
            return NiuBLEV21SlowSchedule.remaining(NiuBLEV21SlowSchedule.firstChunkOffset,
                                                    startedAt: pacing.startedAt, now: now)
        default:
            return nil
        }
    }

    private func slowPacingWakeFired(token: UInt64) {
        lock.lock()
        guard slowPacingWakeToken == token, slowPhotoPacing != nil,
              isHealthyLocked(), !writeInFlight else {
            lock.unlock()
            return
        }
        cancelSlowPacingWake = nil
        lock.unlock()
        startNextWrite()
    }

    private func complete(token: UInt64, result: Result<Void, Error>) {
        var continueWriting = false
        var completed: (message: NiuBLEProjectionMessage, at: TimeInterval)?
        var compatibilityCompleted: ((Result<Void, Error>) -> Void)?
        var compatibilityResult: Result<Void, Error> = .success(())
        var observers: [(NiuBLEProjectionMessage, TimeInterval) -> Void] = []
        var tailCompletion: ((TimeInterval) -> Void)?
        var retransmitCompletion: ((Result<TimeInterval, Error>) -> Void)?
        var retransmitResult: Result<TimeInterval, Error>?
        lock.lock()
        guard writeInFlight, writeToken == token else {
            lock.unlock()
            return
        }
        if photoExpiredLocked {
            failLocked(.timedOut)
            lock.unlock()
            cancelPendingChannelWrite()
            return
        }
        writeInFlight = false
        switch result {
        case .success:
            currentState = .idle
            continueWriting = !pendingFrames.isEmpty
            let completedAt = clock()
            if let message = inFlightMessage {
                completed = (message, completedAt)
                observers = Array(writeObservers.values)
            }
            tailCompletion = inFlightTailCompletion
            // Preserve the 4s control/write deadline. Only a successful v21 tail
            // earns extra time, once per image, measured from the original start.
            if tailCompletion != nil, protocolVersion == 21, let current = photo, !current.extended {
                let end = current.deadline + v21PhotoReplyWindow
                photo = (current.id, end, true)
                schedulePhotoTimeout(current.id, after: max(0, end - completedAt), extended: true)
            }
            if let callback = inFlightRetransmitCompletion {
                retransmitCompletion = callback
                retransmitResult = .success(completedAt)
            }
            compatibilityCompleted = inFlightCompatibilityCompletion
            compatibilityResult = .success(())
            inFlightMessage = nil
            inFlightTailCompletion = nil
            inFlightRetransmitCompletion = nil
            inFlightCompatibilityCompletion = nil
            inFlightCompatibilityFrame = false
        case .failure:
            if let callback = inFlightRetransmitCompletion {
                retransmitCompletion = callback
                retransmitResult = .failure(NiuBLEProjectionNavigationTransportError.writeFailed)
            }
            compatibilityCompleted = inFlightCompatibilityCompletion
            compatibilityResult = .failure(NiuBLEProjectionNavigationTransportError.writeFailed)
            inFlightCompatibilityCompletion = nil
            inFlightCompatibilityFrame = false
            failLocked(.writeFailed)
        }
        lock.unlock()
        if let completed = completed {
            for observer in observers {
                observer(completed.message, completed.at)
            }
            tailCompletion?(completed.at)
        }
        if let retransmitCompletion, let retransmitResult {
            retransmitCompletion(retransmitResult)
        }
        if let compatibilityCompleted {
            compatibilityCompleted(compatibilityResult)
        }
        if continueWriting {
            startNextWrite()
        }
    }

    private func timedOut(token: UInt64) {
        var retransmitCompletion: ((Result<TimeInterval, Error>) -> Void)?
        var compatibilityCompletion: ((Result<Void, Error>) -> Void)?
        lock.lock()
        guard writeInFlight, writeToken == token else {
            lock.unlock()
            return
        }
        retransmitCompletion = inFlightRetransmitCompletion
        compatibilityCompletion = inFlightCompatibilityCompletion
        inFlightCompatibilityCompletion = nil
        failLocked(.timedOut)
        lock.unlock()
        cancelPendingChannelWrite()
        retransmitCompletion?(.failure(NiuBLEProjectionNavigationTransportError.timedOut))
        compatibilityCompletion?(.failure(NiuBLEProjectionNavigationTransportError.timedOut))
    }
}

extension NiuBLEProjectionNavigationTransport: NiuBLEProjectionControlStageSource, NiuBLENavigationTaskLimits {
    var usesWindChannel: Bool {
        (controlGate as? NiuBLEAuthorizedNavigationModuleProvider)?.usesWindChannel == true
    }

    var navigationTaskMTU: Int? {
        (controlGate as? NiuBLENavigationTaskLimits)?.navigationTaskMTU
    }

    /// Forwards only the injected module's real control stage, if the gate
    /// exposes one. A channel without a stage reports idle.
    var controlStage: NiuBLEProjectionControlStage {
        (controlGate as? NiuBLEProjectionControlStageSource)?.controlStage ?? .idle
    }
}

public struct NiuBLEProjectionConfiguration {
    public var minimumFileBytes: Int
    public var maximumFileBytes: Int
    public var chunkGroupSize: Int
    public var maxRetriesPerGroup: Int
    public var acknowledgementTimeout: TimeInterval
    public var checksum: NiuBLEProjectionChecksum
    /// Optional local semantic cap; nil preserves the transport-derived budget.
    public var maxPayloadBudget: Int?
    /// Exact payload budget already computed from the authorized task MTU
    /// (for example by `NiuAdaptiveNavigationImageProfile.usableBytes`). When set it
    /// replaces the legacy framing deduction instead of being capped by it, so
    /// the same overhead is never subtracted twice.
    public var explicitPayloadBudget: Int?
    /// Authorized V3-derived target carried into the transfer descriptor. nil
    /// means no version-table capability was supplied for this transfer.
    public var checksumTarget: Int?
    /// True only when an explicit per-device profile controls the business
    /// receipt timeout; makes v21 honor the editable timeout without changing
    /// the legacy default 3-second reply floor for other callers.
    var usesExactAcknowledgementTimeout = false

    public init(minimumFileBytes: Int = 2048,
                maximumFileBytes: Int = 256 * 1024,
                chunkGroupSize: Int = 30,
                maxRetriesPerGroup: Int = 3,
                acknowledgementTimeout: TimeInterval = 5,
                checksum: NiuBLEProjectionChecksum = .sum16,
                maxPayloadBudget: Int? = nil,
                explicitPayloadBudget: Int? = nil,
                checksumTarget: Int? = nil) {
        self.minimumFileBytes = minimumFileBytes
        self.maximumFileBytes = maximumFileBytes
        self.chunkGroupSize = chunkGroupSize
        self.maxRetriesPerGroup = maxRetriesPerGroup
        self.acknowledgementTimeout = acknowledgementTimeout
        self.checksum = checksum
        self.maxPayloadBudget = maxPayloadBudget
        self.explicitPayloadBudget = explicitPayloadBudget
        self.checksumTarget = checksumTarget
    }
}

public enum NiuBLEProjectionSenderState: Equatable {
    case idle
    case awaitingAcknowledgement(expectedIndex: UInt16, attempt: Int)
    case completed
    case failed(NiuBLEProjectionError)
}

public final class NiuBLEProjectionSender {
    fileprivate static let v21ReplyWindow: TimeInterval = 3
    private var v21Photo: Bool { transport.protocolVersion == 21 && groupTailTransport != nil }
    private var usesExactAcknowledgementTimeout: Bool
    private var replyWindow: TimeInterval {
        if v21Photo {
            return usesExactAcknowledgementTimeout
                ? configuration.acknowledgementTimeout
                : max(Self.v21ReplyWindow, configuration.acknowledgementTimeout)
        }
        return configuration.acknowledgementTimeout
    }

    // A delayed tick must not let an expired reply confirm this image. Never
    // replay a whole v21 group on silence: the next ACK has no attempt ID.
    private func checkV21Reply(_ index: UInt16, since: TimeInterval, now: TimeInterval,
                               retry: Bool, attempt: Int) throws {
        guard v21Photo else { return }
        let elapsed = now - since
        let stage = retry ? "补发" : "组尾"
        if elapsed >= replyWindow {
            let error = NiuBLEProjectionError.acknowledgementTimeout(attempts: attempt + 1)
            fail(error)
            throw error
        }
        if elapsed >= 1 {
            (transport as? NiuBLEProjectionNavigationTransport)?.reportPhotoReply(
                "协议 21 · \(stage) \(index) 延迟回执到达 · 等待 \(Int(elapsed * 1000)) ms")
        }
    }

    public let configuration: NiuBLEProjectionConfiguration
    public private(set) var state: NiuBLEProjectionSenderState = .idle
    public private(set) var jpegQuality: Double = 0.50
    public private(set) var confirmedThroughIndex: UInt16?
    public private(set) var lastTransferDescriptor: NiuBLEProjectionTransferDescriptor?
    /// True only between an accepted 04 missing-index ACK and completion of
    /// its command-05 selective retransmit sequence.
    public var isSelectiveRetryActive: Bool { selectiveRetry != nil }
    /// Chunk currently awaiting its own command-05 business confirmation.
    public var awaitingSelectiveRetryIndex: UInt16? { selectiveRetry?.awaitingIndex }

    private struct SelectiveRetryState {
        let groupEnd: UInt16
        let attempt: Int
        let indices: [UInt16]
        var nextPosition: Int
        var awaitingIndex: UInt16
        var writeCompleted: Bool
        var writeOutstanding: Bool
        var sentAt: TimeInterval
        var submittedAt: TimeInterval
        var bufferedAcknowledgement: NiuBLEProjectionChunkAcknowledgement?
        var token: UInt64
    }

    private let transport: NiuBLEProjectionTransport
    private let reportsWriteCompletion: Bool
    private let groupTailTransport: NiuBLEProjectionGroupTailTransport?
    private let selectiveRetransmitTransport: NiuBLEProjectionSelectiveRetransmitTransport?
    private var boundSessionToken: UInt32?
    private var photoID: UUID?
    fileprivate var v21SlowPacing = false
    private var startWriteCompleted = false
    private var metadataWriteCompleted = false
    private var groupTailWriteCompleted = false
    private var retransmitObserved = false

    var receiptTimeoutEvidence: NiuBLEReceiptTimeoutEvidence {
        var timedOut = false
        if case .failed(.acknowledgementTimeout) = state {
            timedOut = true
        }
        return NiuBLEReceiptTimeoutEvidence(timedOut: timedOut,
                                             startWriteCompleted: startWriteCompleted,
                                             infoWriteCompleted: metadataWriteCompleted,
                                             tailWriteCompleted: groupTailWriteCompleted,
                                             retransmitObserved: retransmitObserved)
    }

    private func endPhoto(success: Bool) {
        guard let id = photoID else { return }
        photoID = nil
        (transport as? NiuBLEProjectionNavigationTransport)?.closePhoto(id, success: success)
    }
    private var fileData = Data()
    private var payloadBudget = 0
    private var chunkCount = 0
    private var groupStart = 0
    private var expectedIndex: UInt16 = 0
    private var groupSentAt: TimeInterval = 0
    private var groupSubmittedAt: TimeInterval = 0
    private var groupToken: UInt64 = 0
    private var selectiveRetryToken: UInt64 = 0
    private var selectiveRetry: SelectiveRetryState?
    private var tailWriteCompleted = true
    private var bufferedAcknowledgement: NiuBLEProjectionAcknowledgement?
    private var lastCompletedAt: TimeInterval?
    private var lastNow: TimeInterval?

    public init(transport: NiuBLEProjectionTransport,
                configuration: NiuBLEProjectionConfiguration = NiuBLEProjectionConfiguration()) throws {
        guard configuration.minimumFileBytes >= 0,
              configuration.maximumFileBytes >= configuration.minimumFileBytes,
              configuration.chunkGroupSize > 0,
              configuration.chunkGroupSize <= Int(UInt16.max),
              configuration.maxRetriesPerGroup >= 0,
              configuration.acknowledgementTimeout > 0,
              configuration.acknowledgementTimeout.isFinite,
              (configuration.maxPayloadBudget ?? 1) > 0,
              (configuration.explicitPayloadBudget ?? 1) > 0 else {
            throw NiuBLEProjectionError.invalidConfiguration
        }
        self.transport = transport
        self.configuration = configuration
        self.usesExactAcknowledgementTimeout = configuration.usesExactAcknowledgementTimeout
        self.reportsWriteCompletion = transport is NiuBLEProjectionWriteReportingTransport
        if let navigationTransport = transport as? NiuBLEProjectionNavigationTransport {
            navigationTransport.v21PhotoReplyWindow = configuration.usesExactAcknowledgementTimeout
                ? configuration.acknowledgementTimeout
                : Self.v21ReplyWindow
        }
        if let groupAware = transport as? NiuBLEProjectionGroupTailTransport,
           groupAware.usesAcknowledgedGroupTails {
            self.groupTailTransport = groupAware
            if let selective = transport as? NiuBLEProjectionSelectiveRetransmitTransport,
               selective.supportsSelectiveRetransmit {
                self.selectiveRetransmitTransport = selective
            } else {
                self.selectiveRetransmitTransport = nil
            }
        } else {
            self.groupTailTransport = nil
            self.selectiveRetransmitTransport = nil
        }
        if let reporting = transport as? NiuBLEProjectionWriteReportingTransport {
            reporting.addWriteCompletionObserver(self) { [weak self] message, at in
                self?.handleWriteCompletion(message, at: at)
            }
        }
    }

    deinit {
        endPhoto(success: false)
        if let reporting = transport as? NiuBLEProjectionWriteReportingTransport {
            reporting.removeWriteCompletionObserver(self)
        }
    }

    public var isActive: Bool {
        if case .awaitingAcknowledgement = state { return true }
        return false
    }

    public func begin(fileData: Data,
                      width: UInt16,
                      height: UInt16,
                      speedKmh: Double?,
                      now: TimeInterval) throws {
        if isActive {
            throw NiuBLEProjectionError.busy
        }
        guard transport.isConnected else {
            throw NiuBLEProjectionError.notConnected
        }
        guard NiuAdaptiveNavigationImageProfile.supportedProtocolVersions.contains(transport.protocolVersion) else {
            throw NiuBLEProjectionError.invalidTransport
        }

        // Validate the caller's length before copying, then normalize slices to
        // a zero-based Data so every chunk range starts at index 0 regardless
        // of the caller's original startIndex.
        let inputByteCount = fileData.count
        guard inputByteCount > 0,
              inputByteCount >= configuration.minimumFileBytes else {
            throw NiuBLEProjectionError.fileTooSmall(inputByteCount)
        }
        guard inputByteCount <= configuration.maximumFileBytes else {
            throw NiuBLEProjectionError.fileTooLarge(inputByteCount)
        }
        guard inputByteCount <= Int(UInt32.max) else {
            throw NiuBLEProjectionError.fileTooLarge(inputByteCount)
        }
        let normalizedData = Data(fileData)
        let byteCount = normalizedData.count

        let metadata = try NiuBLEProjectionMetadata(width: width,
                                                    height: height,
                                                    byteLength: UInt32(byteCount))
        // Android ATT MTU framing source and iOS task-MTU source stay separate:
        // task budgets use -16/-20 in NiuAdaptiveNavigationImageProfile, while
        // this physical framing cap uses ATT cap 512 with -11 (legacy) / -18 (v2.1).
        let framingBudget = NiuBLEProjectionFraming.payloadBudget(mtu: transport.mtu,
                                                                  protocolVersion: transport.protocolVersion)
        let budget: Int
        if let explicit = configuration.explicitPayloadBudget {
            // The caller already subtracted the task-MTU overhead once. Never
            // subtract it again here, but still obey the physical ATT framing cap.
            guard explicit > 0, framingBudget > 0 else { throw NiuBLEProjectionError.invalidTransport }
            budget = min(explicit, framingBudget)
        } else {
            guard framingBudget > 0 else { throw NiuBLEProjectionError.invalidTransport }
            budget = configuration.maxPayloadBudget.map { min($0, framingBudget) } ?? framingBudget
        }
        var effectiveBudget = budget
        // The observed GATT with-response limit is a physical ceiling that is
        // independent of the task MTU: never build a frame larger than one write.
        if let capacity = transport as? NiuBLEProjectionWriteCapacitySource {
            let observed = capacity.observedMaximumWriteLength
            guard observed >= 0 else { throw NiuBLEProjectionError.invalidTransport }
            if observed > 0 {
                let frameOverhead = transport.protocolVersion >= 21 ? 15 : 8
                effectiveBudget = min(effectiveBudget, max(0, observed - frameOverhead))
            }
        }
        if let groupTailTransport {
            // The real mixed transport clamps to the observed with-response
            // capacity minus the protocol's own framing overhead.
            let frameOverhead = transport.protocolVersion >= 21 ? 15 : 8
            let observed = groupTailTransport.observedMaximumWriteLength
            if observed > frameOverhead {
                effectiveBudget = min(effectiveBudget, observed - frameOverhead)
            }
        }
        if transport.protocolVersion == 21 {
            effectiveBudget = min(effectiveBudget, NiuAdaptiveNavigationImageProfile.v21MaximumPayload)
        }
        guard effectiveBudget > 0 else {
            throw NiuBLEProjectionError.invalidTransport
        }
        let count = NiuBLEProjectionFraming.chunkCount(byteLength: byteCount,
                                                       payloadBudget: effectiveBudget)
        guard count > 0, count <= Int(UInt16.max) else {
            throw NiuBLEProjectionError.tooManyChunks(count)
        }

        try record(now: now)
        if let lastCompletedAt = lastCompletedAt {
            let interval = NiuBLEProjectionPacing.interval(speedKmh: speedKmh)
            let elapsed = now - lastCompletedAt
            if elapsed < interval {
                throw NiuBLEProjectionError.pacingWait(remaining: interval - elapsed)
            }
        }

        let checksum = configuration.checksum
        let descriptor = NiuBLEProjectionTransferDescriptor(
            metadata: metadata,
            chunkCount: UInt16(count),
            payloadBudget: effectiveBudget,
            checksumType: checksum.type,
            checksumValue: checksum.value(for: normalizedData),
            checksumTarget: configuration.checksumTarget
        )

        photoID = try (transport as? NiuBLEProjectionNavigationTransport)?.reservePhoto()
        if v21SlowPacing {
            (transport as? NiuBLEProjectionNavigationTransport)?.beginSlowV21Photo(at: now)
        }
        self.boundSessionToken = transport.sessionToken
        self.fileData = normalizedData
        self.payloadBudget = effectiveBudget
        self.chunkCount = count
        self.groupStart = 0
        self.expectedIndex = 0
        self.confirmedThroughIndex = nil
        self.selectiveRetry = nil
        self.selectiveRetryToken = 0
        self.lastTransferDescriptor = descriptor
        self.startWriteCompleted = false
        self.metadataWriteCompleted = false
        self.groupTailWriteCompleted = false
        self.retransmitObserved = false

        try emit(.transferStart(descriptor))
        try emit(.metadata(metadata))
        let firstEnd = min(configuration.chunkGroupSize, count) - 1
        try sendGroup(start: 0,
                      expectedIndex: UInt16(firstEnd),
                      attempt: 0,
                      now: now)
    }

    @discardableResult
    public func tick(now: TimeInterval) -> NiuBLEProjectionSenderState {
        guard isActive else { return state }
        if let error = currentSessionError() {
            fail(error)
            return state
        }
        do {
            try record(now: now)
        } catch {
            return state
        }
        guard case .awaitingAcknowledgement(let expected, let currentAttempt) = state else {
            return state
        }
        if let retry = selectiveRetry {
            let windowStart = retry.writeCompleted ? retry.sentAt : retry.submittedAt
            if now - windowStart >= (retry.writeCompleted ? replyWindow : configuration.acknowledgementTimeout) {
                fail(.acknowledgementTimeout(attempts: retry.attempt + 1))
            }
            return state
        }
        // The acknowledgement window opens only after the group tail write has
        // completed on the radio. Missing tail completion is bounded by the same
        // acknowledgement timeout instead of waiting forever.
        if !tailWriteCompleted, reportsWriteCompletion || groupTailTransport != nil {
            if now - groupSubmittedAt >= configuration.acknowledgementTimeout {
                fail(.acknowledgementTimeout(attempts: currentAttempt + 1))
            }
            return state
        }
        guard now - groupSentAt >= replyWindow else {
            return state
        }
        guard !v21Photo, currentAttempt < configuration.maxRetriesPerGroup else {
            fail(.acknowledgementTimeout(attempts: currentAttempt + 1))
            return state
        }
        do {
            retransmitObserved = true
            try sendGroup(start: groupStart,
                          expectedIndex: expected,
                          attempt: currentAttempt + 1,
                          now: now)
        } catch {
            // emit() already marked the state failed.
        }
        return state
    }

    public func receive(_ acknowledgement: NiuBLEProjectionAcknowledgement,
                        now: TimeInterval) throws {
        guard isActive else {
            // A duplicate/late 04 reply after completion must not turn a
            // completed transfer into a failed one. Other inactive states
            // still reject without mutating an existing terminal failure.
            if state == .completed { return }
            let error = NiuBLEProjectionError.unexpectedAcknowledgement(
                expected: expectedIndex,
                received: acknowledgement.confirmedThroughIndex
            )
            if case .failed = state { throw error }
            fail(error)
            throw error
        }
        if let error = currentSessionError() {
            fail(error)
            throw error
        }
        guard let boundSessionToken = boundSessionToken else {
            let error = NiuBLEProjectionError.sessionNotBound
            fail(error)
            throw error
        }
        guard case .awaitingAcknowledgement(let expected, let currentAttempt) = state else {
            let error = NiuBLEProjectionError.unexpectedAcknowledgement(
                expected: expectedIndex,
                received: acknowledgement.confirmedThroughIndex
            )
            fail(error)
            throw error
        }
        guard acknowledgement.sessionToken == boundSessionToken else {
            let error = NiuBLEProjectionError.sessionMismatch(
                expected: boundSessionToken,
                received: acknowledgement.sessionToken
            )
            fail(error)
            throw error
        }
        // During selective 05 retries the original 04 group ACK was already
        // consumed. Any duplicated/late/wrong 04 reply is ignored so it can
        // neither advance the group nor trigger another retransmit pass.
        if selectiveRetry != nil {
            return
        }
        guard acknowledgement.confirmedThroughIndex == expected else {
            let error: NiuBLEProjectionError
            if acknowledgement.confirmedThroughIndex < expected {
                error = .staleAcknowledgement(expected: expected,
                                              received: acknowledgement.confirmedThroughIndex)
            } else {
                error = .unexpectedAcknowledgement(expected: expected,
                                                   received: acknowledgement.confirmedThroughIndex)
            }
            fail(error)
            throw error
        }

        // Mixed legacy: an ACK that arrives while the group tail is still merely
        // queued behind metadata/interior writes is too early and is discarded
        // before it can touch the sender clock or the buffered slot.
        if let groupTailTransport, !tailWriteCompleted,
           !groupTailTransport.isAcknowledgedTailInFlight(expectedIndex: expected) {
            return
        }

        // Only a current, in-order ACK may advance the monotonic clock.
        try record(now: now)

        // Mixed legacy: a valid ACK that arrives while the acknowledged group
        // tail is in flight but not yet completed is buffered, never applied early.
        if groupTailTransport != nil, !tailWriteCompleted {
            if bufferedAcknowledgement == nil {
                bufferedAcknowledgement = acknowledgement
            }
            return
        }
        try checkV21Reply(expected, since: groupSentAt, now: now, retry: false, attempt: currentAttempt)
        try applyAcknowledgement(acknowledgement, now: now)
    }

    /// Receives the distinct typed command-05 confirmation for the one currently
    /// outstanding selective retransmit chunk. Only a live, session-bound
    /// acknowledgement for the in-flight index can advance; an early confirmation
    /// is buffered until the link write itself completes.
    public func receiveChunkAcknowledgement(_ acknowledgement: NiuBLEProjectionChunkAcknowledgement,
                                            now: TimeInterval) throws {
        guard isActive else { return }
        if let error = currentSessionError() {
            fail(error)
            throw error
        }
        guard let boundSessionToken = boundSessionToken else {
            let error = NiuBLEProjectionError.sessionNotBound
            fail(error)
            throw error
        }
        guard acknowledgement.sessionToken == boundSessionToken else {
            let error = NiuBLEProjectionError.sessionMismatch(
                expected: boundSessionToken,
                received: acknowledgement.sessionToken
            )
            fail(error)
            throw error
        }
        guard var retry = selectiveRetry else { return }
        guard acknowledgement.index == retry.awaitingIndex,
              retry.writeOutstanding || retry.writeCompleted else { return }
        try record(now: now)
        if !retry.writeCompleted {
            if retry.bufferedAcknowledgement == nil {
                retry.bufferedAcknowledgement = acknowledgement
                selectiveRetry = retry
            }
            return
        }
        try checkV21Reply(acknowledgement.index, since: retry.sentAt, now: now,
                          retry: true, attempt: retry.attempt)
        let token = retry.token
        retry.bufferedAcknowledgement = nil
        selectiveRetry = retry
        try advanceSelectiveRetry(token: token,
                                  confirmedIndex: acknowledgement.index,
                                  at: now)
    }

    private func applyAcknowledgement(_ acknowledgement: NiuBLEProjectionAcknowledgement,
                                      now: TimeInterval) throws {
        guard case .awaitingAcknowledgement(let expected, let currentAttempt) = state else {
            let error = NiuBLEProjectionError.unexpectedAcknowledgement(
                expected: expectedIndex,
                received: acknowledgement.confirmedThroughIndex
            )
            fail(error)
            throw error
        }
        if !acknowledgement.missingIndices.isEmpty {
            retransmitObserved = true
            let missing = acknowledgement.missingIndices
            let unique = Set(missing)
            let lower = groupStart
            let upper = Int(expected)
            guard missing.count <= 6,
                  unique.count == missing.count,
                  missing.allSatisfy({ Int($0) >= lower && Int($0) <= upper }) else {
                let error = NiuBLEProjectionError.invalidMissingIndices
                fail(error)
                throw error
            }
            guard currentAttempt < configuration.maxRetriesPerGroup else {
                let error = NiuBLEProjectionError.acknowledgementTimeout(attempts: currentAttempt + 1)
                fail(error)
                throw error
            }
            if selectiveRetransmitTransport != nil {
                try sendMissingChunksSelective(missing,
                                               expectedIndex: expected,
                                               attempt: currentAttempt + 1,
                                               now: now)
                return
            }
            try sendMissingChunks(missing.sorted(),
                                  expectedIndex: expected,
                                  attempt: currentAttempt + 1,
                                  now: now)
            return
        }

        confirmedThroughIndex = acknowledgement.confirmedThroughIndex
        if Int(acknowledgement.confirmedThroughIndex) >= chunkCount - 1 {
            complete(now: now)
            return
        }

        let nextStart = Int(acknowledgement.confirmedThroughIndex) + 1
        let nextEnd = min(nextStart + configuration.chunkGroupSize - 1, chunkCount - 1)
        try sendGroup(start: nextStart,
                      expectedIndex: UInt16(nextEnd),
                      attempt: 0,
                      now: now)
    }

    // A new sender session resets the quality ramp to 0.50.
    public func restart() {
        endPhoto(success: false)
        state = .idle
        jpegQuality = 0.50
        confirmedThroughIndex = nil
        lastTransferDescriptor = nil
        boundSessionToken = nil
        fileData = Data()
        payloadBudget = 0
        chunkCount = 0
        groupStart = 0
        expectedIndex = 0
        groupSentAt = 0
        groupSubmittedAt = 0
        groupToken = 0
        selectiveRetryToken = 0
        selectiveRetry = nil
        tailWriteCompleted = true
        bufferedAcknowledgement = nil
        lastCompletedAt = nil
        lastNow = nil
        startWriteCompleted = false
        metadataWriteCompleted = false
        groupTailWriteCompleted = false
        retransmitObserved = false
    }

    /// Cancel one in-flight photo without scheduling a next transfer. The
    /// session binding and pacing history are cleared, pending transport writes
    /// and stale completion callbacks are dropped, and the sender becomes idle.
    public func cancel() {
        guard isActive else { return }
        if let nav = transport as? NiuBLEProjectionNavigationTransport {
            nav.cancelActivePhoto()
            photoID = nil
        } else {
            endPhoto(success: false)
        }
        state = .idle
        boundSessionToken = nil
        fileData = Data()
        payloadBudget = 0
        chunkCount = 0
        groupStart = 0
        expectedIndex = 0
        groupSentAt = 0
        groupSubmittedAt = 0
        groupToken &+= 1
        selectiveRetryToken &+= 1
        selectiveRetry = nil
        tailWriteCompleted = true
        bufferedAcknowledgement = nil
        lastNow = nil
        startWriteCompleted = false
        metadataWriteCompleted = false
        groupTailWriteCompleted = false
        retransmitObserved = false
    }

    #if canImport(UIKit)
    // Renders and encodes with the current quality step. The caller still owns
    // the decision to hand the bytes to an authorized transport.
    public func prepareJPEG(from image: UIImage) -> Data? {
        return NiuBLEProjectionImageRenderer.renderJPEG(image, quality: jpegQuality)
    }
    #endif

    private func sendGroup(start: Int,
                           expectedIndex: UInt16,
                           attempt: Int,
                           now: TimeInterval) throws {
        if let error = currentSessionError() {
            fail(error)
            throw error
        }
        guard chunkCount > 0, start >= 0, start < chunkCount else {
            let error = NiuBLEProjectionError.invalidMetadata
            fail(error)
            throw error
        }
        let end = Int(expectedIndex)
        guard end >= start, end < chunkCount else {
            let error = NiuBLEProjectionError.invalidMetadata
            fail(error)
            throw error
        }
        if let groupTailTransport {
            // Mixed legacy: no synthetic confirm frame. The acknowledged group
            // tail data chunk is the wire-level group end.
            beginAwaiting(start: start,
                          expectedIndex: expectedIndex,
                          attempt: attempt,
                          now: now)
            let token = groupToken
            for index in start...end {
                try emitGroupChunk(index: index,
                                   isGroupEnd: index == end,
                                   retransmit: attempt > 0,
                                   token: token,
                                   transport: groupTailTransport)
            }
            return
        }
        for index in start...end {
            let lower = index * payloadBudget
            let upper = min(lower + payloadBudget, fileData.count)
            guard lower < upper else {
                let error = NiuBLEProjectionError.invalidMetadata
                fail(error)
                throw error
            }
            try emit(.dataChunk(index: UInt16(index),
                                payload: fileData.subdata(in: lower..<upper)))
        }

        // Enter the waiting state before emitting the confirm. A local peer may
        // deliver its ACK synchronously from inside send(), and that ACK must
        // be accepted without being overwritten when send() returns. The
        // enqueue time is only a fallback; a reporting transport updates the
        // window when the tail write actually completes.
        self.groupStart = start
        self.expectedIndex = expectedIndex
        self.groupSentAt = now
        self.groupSubmittedAt = now
        self.tailWriteCompleted = !reportsWriteCompletion
        self.bufferedAcknowledgement = nil
        self.state = .awaitingAcknowledgement(expectedIndex: expectedIndex,
                                              attempt: attempt)
        try emit(.confirmRequest(throughIndex: expectedIndex))
    }

    private func beginAwaiting(start: Int,
                               expectedIndex: UInt16,
                               attempt: Int,
                               now: TimeInterval) {
        groupStart = start
        self.expectedIndex = expectedIndex
        groupSentAt = now
        groupSubmittedAt = now
        groupToken &+= 1
        tailWriteCompleted = false
        bufferedAcknowledgement = nil
        state = .awaitingAcknowledgement(expectedIndex: expectedIndex, attempt: attempt)
    }

    private func emitGroupChunk(index: Int,
                                isGroupEnd: Bool,
                                retransmit: Bool,
                                token: UInt64,
                                transport: NiuBLEProjectionGroupTailTransport) throws {
        if let error = currentSessionError() {
            fail(error)
            throw error
        }
        let lower = index * payloadBudget
        let upper = min(lower + payloadBudget, fileData.count)
        guard lower < upper else {
            let error = NiuBLEProjectionError.invalidMetadata
            fail(error)
            throw error
        }
        let message = NiuBLEProjectionMessage.dataChunk(
            index: UInt16(index),
            payload: fileData.subdata(in: lower..<upper)
        )
        do {
            try transport.sendDataChunk(
                message,
                isGroupEnd: isGroupEnd,
                retransmit: retransmit,
                tailCompletion: isGroupEnd ? { [weak self] time in
                    self?.handleGroupTailCompletion(token: token, at: time)
                } : nil
            )
        } catch {
            let failure = NiuBLEProjectionError.transportFailure
            fail(failure)
            throw failure
        }
    }

    /// Legacy mixed selective retry: keep the original group tail index and send
    /// only the first requested missing chunk as command 05. Each later index is
    /// sent only after the previous write completed and its own 05 business reply
    /// was confirmed. No extra tail chunk and no final 04 are emitted.
    private func sendMissingChunksSelective(_ indices: [UInt16],
                                            expectedIndex: UInt16,
                                            attempt: Int,
                                            now: TimeInterval) throws {
        if let error = currentSessionError() {
            fail(error)
            throw error
        }
        guard selectiveRetransmitTransport != nil,
              let first = indices.first else {
            let error = NiuBLEProjectionError.invalidMissingIndices
            fail(error)
            throw error
        }
        for index in indices {
            let position = Int(index)
            guard position >= groupStart, position < chunkCount else {
                let error = NiuBLEProjectionError.invalidMissingIndices
                fail(error)
                throw error
            }
            let lower = position * payloadBudget
            let upper = min(lower + payloadBudget, fileData.count)
            guard lower < upper else {
                let error = NiuBLEProjectionError.invalidMetadata
                fail(error)
                throw error
            }
        }
        selectiveRetryToken &+= 1
        let token = selectiveRetryToken
        retransmitObserved = true
        selectiveRetry = SelectiveRetryState(
            groupEnd: expectedIndex,
            attempt: attempt,
            indices: indices,
            nextPosition: 0,
            awaitingIndex: first,
            writeCompleted: false,
            writeOutstanding: true,
            sentAt: now,
            submittedAt: now,
            bufferedAcknowledgement: nil,
            token: token
        )
        self.expectedIndex = expectedIndex
        groupSentAt = now
        groupSubmittedAt = now
        groupToken &+= 1
        tailWriteCompleted = true
        bufferedAcknowledgement = nil
        state = .awaitingAcknowledgement(expectedIndex: expectedIndex, attempt: attempt)
        try sendSelectiveRetryChunk(index: first, token: token)
    }

    private func sendSelectiveRetryChunk(index: UInt16, token: UInt64) throws {
        if let error = currentSessionError() {
            fail(error)
            throw error
        }
        guard let transport = selectiveRetransmitTransport,
              let retry = selectiveRetry,
              retry.token == token,
              retry.awaitingIndex == index else {
            let failure = NiuBLEProjectionError.transportFailure
            fail(failure)
            throw failure
        }
        let position = Int(index)
        guard position >= groupStart, position < chunkCount else {
            let error = NiuBLEProjectionError.invalidMissingIndices
            fail(error)
            throw error
        }
        let lower = position * payloadBudget
        let upper = min(lower + payloadBudget, fileData.count)
        guard lower < upper else {
            let error = NiuBLEProjectionError.invalidMetadata
            fail(error)
            throw error
        }
        let payload = fileData.subdata(in: lower..<upper)
        do {
            try transport.sendSelectiveRetransmit(index: index, payload: payload) { [weak self] result in
                self?.handleSelectiveWriteCompletion(token: token, index: index, result: result)
            }
        } catch {
            let failure = NiuBLEProjectionError.transportFailure
            fail(failure)
            throw failure
        }
    }

    private func handleSelectiveWriteCompletion(token: UInt64,
                                                index: UInt16,
                                                result: Result<TimeInterval, Error>) {
        guard var retry = selectiveRetry,
              retry.token == token,
              retry.awaitingIndex == index,
              retry.writeOutstanding else { return }
        switch result {
        case .failure:
            fail(.transportFailure)
            return
        case .success(let time):
            guard time.isFinite else {
                fail(.invalidTime)
                return
            }
            retry.writeOutstanding = false
            retry.writeCompleted = true
            if time > retry.sentAt {
                retry.sentAt = time
            }
            let buffered = retry.bufferedAcknowledgement
            retry.bufferedAcknowledgement = nil
            selectiveRetry = retry
            guard let buffered else { return }
            guard let bound = boundSessionToken, buffered.sessionToken == bound else {
                if let bound = boundSessionToken {
                    fail(.sessionMismatch(expected: bound, received: buffered.sessionToken))
                }
                return
            }
            guard buffered.index == index else { return }
            let applyNow = max(lastNow ?? time, time)
            do {
                try advanceSelectiveRetry(token: token,
                                          confirmedIndex: index,
                                          at: applyNow)
            } catch {
                // advanceSelectiveRetry already fails closed.
            }
        }
    }

    private func advanceSelectiveRetry(token: UInt64,
                                       confirmedIndex: UInt16,
                                       at now: TimeInterval) throws {
        guard var retry = selectiveRetry,
              retry.token == token,
              retry.awaitingIndex == confirmedIndex,
              retry.writeCompleted else { return }
        if let error = currentSessionError() {
            fail(error)
            throw error
        }
        let nextPosition = retry.nextPosition + 1
        if nextPosition < retry.indices.count {
            selectiveRetryToken &+= 1
            let nextToken = selectiveRetryToken
            let nextIndex = retry.indices[nextPosition]
            retry.nextPosition = nextPosition
            retry.awaitingIndex = nextIndex
            retry.writeCompleted = false
            retry.writeOutstanding = true
            retry.sentAt = now
            retry.submittedAt = now
            retry.bufferedAcknowledgement = nil
            retry.token = nextToken
            selectiveRetry = retry
            state = .awaitingAcknowledgement(expectedIndex: retry.groupEnd,
                                             attempt: retry.attempt)
            try sendSelectiveRetryChunk(index: nextIndex, token: nextToken)
            return
        }
        let groupEnd = retry.groupEnd
        selectiveRetry = nil
        confirmedThroughIndex = groupEnd
        if Int(groupEnd) >= chunkCount - 1 {
            complete(now: now)
            return
        }
        let nextStart = Int(groupEnd) + 1
        let nextEnd = min(nextStart + configuration.chunkGroupSize - 1, chunkCount - 1)
        try sendGroup(start: nextStart,
                      expectedIndex: UInt16(nextEnd),
                      attempt: 0,
                      now: now)
    }

    private func sendMissingChunks(_ indices: [UInt16],
                                   expectedIndex: UInt16,
                                   attempt: Int,
                                   now: TimeInterval) throws {
        if let error = currentSessionError() {
            fail(error)
            throw error
        }
        retransmitObserved = true
        let groupAware = groupTailTransport != nil && !indices.isEmpty
        if groupAware {
            beginAwaiting(start: groupStart,
                          expectedIndex: expectedIndex,
                          attempt: attempt,
                          now: now)
        }
        let token = groupToken
        for (offset, index) in indices.enumerated() {
            let position = Int(index)
            guard position >= groupStart, position < chunkCount else {
                let error = NiuBLEProjectionError.invalidMissingIndices
                fail(error)
                throw error
            }
            let lower = position * payloadBudget
            let upper = min(lower + payloadBudget, fileData.count)
            guard lower < upper else {
                let error = NiuBLEProjectionError.invalidMetadata
                fail(error)
                throw error
            }
            if let groupTailTransport, groupAware {
                try emitGroupChunk(index: position,
                                   isGroupEnd: offset == indices.count - 1,
                                   retransmit: true,
                                   token: token,
                                   transport: groupTailTransport)
            } else {
                try emit(.dataChunk(index: index, payload: fileData.subdata(in: lower..<upper)))
            }
        }
        if groupAware {
            return
        }
        self.groupSentAt = now
        self.groupSubmittedAt = now
        self.expectedIndex = expectedIndex
        self.tailWriteCompleted = !reportsWriteCompletion
        self.bufferedAcknowledgement = nil
        self.state = .awaitingAcknowledgement(expectedIndex: expectedIndex, attempt: attempt)
        try emit(.confirmRequest(throughIndex: expectedIndex))
    }

    private func currentSessionError() -> NiuBLEProjectionError? {
        guard transport.isConnected else { return .disconnected }
        guard let boundSessionToken = boundSessionToken else { return .sessionNotBound }
        let current = transport.sessionToken
        guard current == boundSessionToken else {
            return .sessionMismatch(expected: boundSessionToken, received: current)
        }
        return nil
    }

    /// Called by a transport that reports actual write completion. Only the
    /// current group's tail confirm opens the acknowledgement window; data
    /// chunk completions are deliberately ignored and never treated as an ACK.
    private func handleWriteCompletion(_ message: NiuBLEProjectionMessage, at time: TimeInterval) {
        guard reportsWriteCompletion, time.isFinite, boundSessionToken != nil else { return }
        if currentSessionError() == nil {
            switch message {
            case .transferStart:
                startWriteCompleted = true
            case .metadata:
                metadataWriteCompleted = true
            case .dataChunk(let index, _):
                if case .awaitingAcknowledgement(let expected, _) = state, index == expected {
                    groupTailWriteCompleted = true
                }
            case .confirmRequest:
                break
            }
        }
        guard case .awaitingAcknowledgement(let expected, _) = state else { return }
        guard message == .confirmRequest(throughIndex: expected) else { return }
        tailWriteCompleted = true
        // Keep the enqueue fallback if a virtual clock reports an earlier time.
        if time > groupSentAt {
            groupSentAt = time
        }
    }

    /// The acknowledged legacy group tail actually completed on the radio. This
    /// is the only event that opens the mixed ACK window; a stale token from an
    /// older group is ignored and can never arm the current one.
    private func handleGroupTailCompletion(token: UInt64, at time: TimeInterval) {
        guard groupTailTransport != nil, token == groupToken, !tailWriteCompleted else { return }
        guard time.isFinite else { return }
        guard case .awaitingAcknowledgement(let expected, _) = state else { return }
        tailWriteCompleted = true
        groupTailWriteCompleted = true
        if time > groupSentAt {
            groupSentAt = time
        }
        guard let buffered = bufferedAcknowledgement else { return }
        bufferedAcknowledgement = nil
        guard let bound = boundSessionToken, buffered.sessionToken == bound else {
            if let bound = boundSessionToken {
                fail(.sessionMismatch(expected: bound, received: buffered.sessionToken))
            }
            return
        }
        guard buffered.confirmedThroughIndex == expected else {
            fail(.staleAcknowledgement(expected: expected,
                                       received: buffered.confirmedThroughIndex))
            return
        }
        let applyNow = max(lastNow ?? time, time)
        do {
            try applyAcknowledgement(buffered, now: applyNow)
        } catch {
            // applyAcknowledgement already fails closed.
        }
    }

    private func emit(_ message: NiuBLEProjectionMessage) throws {
        if let error = currentSessionError() {
            fail(error)
            throw error
        }
        do {
            try transport.send(message)
        } catch {
            let failure = NiuBLEProjectionError.transportFailure
            fail(failure)
            throw failure
        }
    }

    private func complete(now: TimeInterval) {
        endPhoto(success: true)
        state = .completed
        jpegQuality = 0.70
        lastCompletedAt = now
        boundSessionToken = nil
        fileData = Data()
        selectiveRetry = nil
        bufferedAcknowledgement = nil
    }

    private func fail(_ error: NiuBLEProjectionError) {
        if case .acknowledgementTimeout = error, v21Photo {
            let stage: String
            if let retry = selectiveRetry {
                stage = "补发 \(retry.awaitingIndex) " + (retry.writeCompleted ? "回执" : "写入")
            } else {
                stage = "组尾 \(expectedIndex) " + (tailWriteCompleted ? "回执" : "控制或写入")
            }
            (transport as? NiuBLEProjectionNavigationTransport)?.reportPhotoReply(
                "协议 21 · \(stage)超时，已停止本次传图")
        }
        endPhoto(success: false)
        state = .failed(error)
        boundSessionToken = nil
        fileData = Data()
        selectiveRetry = nil
        bufferedAcknowledgement = nil
    }

    private func record(now: TimeInterval) throws {
        guard now.isFinite else {
            let error = NiuBLEProjectionError.invalidTime
            fail(error)
            throw error
        }
        if let lastNow = lastNow, now < lastNow {
            let error = NiuBLEProjectionError.nonMonotonicTime
            fail(error)
            throw error
        }
        lastNow = now
    }
}

public struct NiuBLEProjectionLoopbackResult: Equatable {
    public let completed: Bool
    public let integrityVerified: Bool
    public let byteCount: Int
    public let chunkCount: Int
    public let ackGroupCount: Int
    public let retransmissionCount: Int
    public let simulatedDropIndex: UInt16?
    public let payloadBudget: Int
    public let error: NiuBLEProjectionError?
    public let fileInfoVerified: Bool
    public let decodedAcknowledgementCount: Int

    public init(completed: Bool,
                integrityVerified: Bool,
                byteCount: Int,
                chunkCount: Int,
                ackGroupCount: Int,
                retransmissionCount: Int,
                simulatedDropIndex: UInt16?,
                payloadBudget: Int,
                error: NiuBLEProjectionError?,
                fileInfoVerified: Bool = false,
                decodedAcknowledgementCount: Int = 0) {
        self.completed = completed
        self.integrityVerified = integrityVerified
        self.byteCount = byteCount
        self.chunkCount = chunkCount
        self.ackGroupCount = ackGroupCount
        self.retransmissionCount = retransmissionCount
        self.simulatedDropIndex = simulatedDropIndex
        self.payloadBudget = payloadBudget
        self.error = error
        self.fileInfoVerified = fileInfoVerified
        self.decodedAcknowledgementCount = decodedAcknowledgementCount
    }
}

/// Independent local receiver. It only consumes semantic messages from the
/// sender in memory and never touches a radio or vehicle.
final class NiuBLEProjectionLoopbackPeer: NiuBLEProjectionTransport {
    var sessionToken: UInt32
    var isConnected = true
    var mtu: Int
    var protocolVersion: Int

    private let expectedData: Data
    private let simulateDropAt: UInt16?
    private var descriptor: NiuBLEProjectionTransferDescriptor?
    private var metadata: NiuBLEProjectionMetadata?
    private var chunks: [UInt16: Data] = [:]
    private var seenIndices: Set<UInt16> = []
    private struct PendingAcknowledgement {
        let data: Data
        let throughIndex: UInt16
        let group: ClosedRange<UInt16>
    }

    private var confirmedThrough: Int?
    var dropSecondChunk = false
    private var dropped = Set<UInt16>()
    private var acknowledgementPackets: [PendingAcknowledgement] = []

    private(set) var ackGroupCount = 0
    private(set) var retransmissionCount = 0
    private(set) var simulatedDropIndex: UInt16?
    private(set) var protocolViolation: String?
    private(set) var navigationFileInfo: NiuBLEProjectionFileInfo?
    private(set) var fileInfoVerified = false
    private(set) var decodedAcknowledgementCount = 0

    init(sessionToken: UInt32 = 0x4E49_5501,
         mtu: Int,
         protocolVersion: Int,
         expectedData: Data,
         simulateDropAt: UInt16?) {
        self.sessionToken = sessionToken
        self.mtu = mtu
        self.protocolVersion = protocolVersion
        self.expectedData = expectedData
        self.simulateDropAt = simulateDropAt
    }

    /// The loopback stores encoded INNER ACK bytes, not pre-built semantic ACKs.
    /// Each pop decodes the verified data field before handing it to the sender.
    func popAcknowledgement() -> NiuBLEProjectionAcknowledgement? {
        guard !acknowledgementPackets.isEmpty else { return nil }
        let packet = acknowledgementPackets.removeFirst()
        do {
            let decoded = try NiuBLEProjectionInnerAckCodec.decode(
                packet.data,
                expectedEchoedIndex: UInt32(packet.throughIndex),
                group: packet.group
            )
            decodedAcknowledgementCount += 1
            return decoded.semanticAcknowledgement(
                sessionToken: sessionToken,
                confirmedThroughIndex: packet.throughIndex
            )
        } catch let error as NiuBLEProjectionInnerAckError {
            protocolViolation = "INNER ACK decode failed: \(error)"
            acknowledgementPackets.removeAll()
            return nil
        } catch {
            protocolViolation = "INNER ACK decode failed"
            acknowledgementPackets.removeAll()
            return nil
        }
    }

    var transferDescriptor: NiuBLEProjectionTransferDescriptor? { descriptor }

    func send(_ message: NiuBLEProjectionMessage) throws {
        switch message {
        case .transferStart(let value):
            descriptor = value
            metadata = value.metadata
            chunks.removeAll()
            seenIndices.removeAll()
            confirmedThrough = nil
            dropped.removeAll()
            acknowledgementPackets.removeAll()
            ackGroupCount = 0
            retransmissionCount = 0
            simulatedDropIndex = nil
            protocolViolation = nil
            decodedAcknowledgementCount = 0
            navigationFileInfo = NiuBLEProjectionFileInfo(encoded: value.fileInfo.encoded)
            fileInfoVerified = navigationFileInfo == value.fileInfo
            if !fileInfoVerified {
                protocolViolation = "canonical navigation file info did not round-trip"
            }
        case .metadata(let value):
            guard let descriptor else {
                protocolViolation = "metadata before transfer start"
                return
            }
            guard value == descriptor.metadata else {
                protocolViolation = "metadata does not match transfer start"
                return
            }
            guard NiuBLEProjectionFileInfo(metadata: value) == navigationFileInfo else {
                protocolViolation = "metadata does not match navigation file info"
                return
            }
            metadata = value
        case .dataChunk(let index, let payload):
            guard let descriptor, metadata != nil else {
                protocolViolation = "chunk before transfer metadata"
                return
            }
            guard Int(index) < Int(descriptor.chunkCount) else {
                protocolViolation = "chunk \(index) outside descriptor"
                return
            }
            guard !payload.isEmpty, payload.count <= descriptor.payloadBudget else {
                protocolViolation = "chunk \(index) has invalid length \(payload.count)"
                return
            }
            if seenIndices.contains(index) {
                retransmissionCount += 1
            } else {
                seenIndices.insert(index)
            }
            if (simulateDropAt == index || (dropSecondChunk && index == 1)),
               dropped.insert(index).inserted {
                if simulatedDropIndex == nil { simulatedDropIndex = index }
                return
            }
            chunks[index] = payload
        case .confirmRequest(let throughIndex):
            guard let descriptor, metadata != nil else {
                protocolViolation = "confirm before transfer start"
                return
            }
            let lastIndex = descriptor.chunkCount - 1
            guard throughIndex <= lastIndex else {
                protocolViolation = "confirm \(throughIndex) outside descriptor"
                return
            }
            let start = (confirmedThrough ?? -1) + 1
            guard Int(throughIndex) >= start else {
                protocolViolation = "stale confirm \(throughIndex)"
                return
            }
            var missing: [UInt16] = []
            for index in start...Int(throughIndex) where chunks[UInt16(index)] == nil {
                missing.append(UInt16(index))
            }
            guard missing.count <= 6 else {
                protocolViolation = "missing list exceeds 6"
                return
            }
            if missing.isEmpty {
                ackGroupCount += 1
                confirmedThrough = Int(throughIndex)
            }
            do {
                let packet = try NiuBLEProjectionInnerAckCodec.encode(
                    echoedIndex: UInt32(throughIndex),
                    status: missing.isEmpty ? .success : .missing,
                    missingIndices: missing
                )
                acknowledgementPackets.append(PendingAcknowledgement(
                    data: packet,
                    throughIndex: throughIndex,
                    group: UInt16(start)...throughIndex
                ))
            } catch {
                protocolViolation = "INNER ACK encode failed"
            }
        }
    }

    func reassembledMatchesExpected() -> Bool {
        guard let descriptor, let metadata,
              confirmedThrough == Int(descriptor.chunkCount) - 1,
              metadata.byteLength == UInt32(expectedData.count) else { return false }
        var output = Data()
        for index in 0..<Int(descriptor.chunkCount) {
            guard let chunk = chunks[UInt16(index)] else { return false }
            output.append(chunk)
        }
        return output == expectedData
    }
}

public enum NiuBLEProjectionLoopback {
    public static let maximumFileBytes = 2 * 1024 * 1024
    public static let maximumSteps = Int(UInt16.max) + 8

    public static func run(fileData: Data,
                           width: UInt16,
                           height: UInt16,
                           mtu: Int,
                           protocolVersion: Int,
                           minimumFileBytes: Int,
                           payloadLimit: Int?,
                           chunkGroupSize: Int,
                           busyTimeout: TimeInterval,
                           simulateDropAt: UInt16? = nil,
                           dropSecondChunk: Bool = false) -> NiuBLEProjectionLoopbackResult {
        let peer = NiuBLEProjectionLoopbackPeer(mtu: mtu,
                                                protocolVersion: protocolVersion,
                                                expectedData: fileData,
                                                simulateDropAt: simulateDropAt)
        peer.dropSecondChunk = dropSecondChunk
        let configuration = NiuBLEProjectionConfiguration(
            minimumFileBytes: minimumFileBytes,
            maximumFileBytes: maximumFileBytes,
            chunkGroupSize: chunkGroupSize,
            maxRetriesPerGroup: 3,
            acknowledgementTimeout: max(0.1, busyTimeout),
            maxPayloadBudget: payloadLimit.flatMap { $0 > 0 ? $0 : nil }
        )
        return execute(peer: peer,
                       configuration: configuration,
                       fileData: fileData,
                       width: width,
                       height: height,
                       busyTimeout: busyTimeout)
    }

    /// Offline loopback with the adaptive navigation profile: the same prepared JPEG,
    /// the same task-MTU-derived payload budget, 30-chunk groups plus the last
    /// partial group, and the existing ACK/missing-chunk handling.
    public static func run(profile: NiuAdaptiveNavigationImageProfile,
                           image: NiuBLEPreparedNavigationImage,
                           mtuSize: Int,
                           protocolVersion: Int,
                           simulateDropAt: UInt16? = nil) -> NiuBLEProjectionLoopbackResult {
        guard profile.isValid, image.isValid,
              let usable = profile.usableBytes(mtuSize: mtuSize, protocolVersion: protocolVersion),
              let width = UInt16(exactly: image.width),
              let height = UInt16(exactly: image.height) else {
            return NiuBLEProjectionLoopbackResult(
                completed: false, integrityVerified: false, byteCount: image.byteCount,
                chunkCount: 0, ackGroupCount: 0, retransmissionCount: 0,
                simulatedDropIndex: nil, payloadBudget: 0, error: .invalidTransport
            )
        }
        let peer = NiuBLEProjectionLoopbackPeer(mtu: mtuSize,
                                                protocolVersion: protocolVersion,
                                                expectedData: image.jpegData,
                                                simulateDropAt: simulateDropAt)
        let configuration = NiuBLEProjectionConfiguration(
            minimumFileBytes: 0,
            maximumFileBytes: max(maximumFileBytes, image.byteCount),
            chunkGroupSize: profile.chunkGroupSize,
            maxRetriesPerGroup: 3,
            acknowledgementTimeout: 5,
            maxPayloadBudget: nil,
            explicitPayloadBudget: usable
        )
        return execute(peer: peer,
                       configuration: configuration,
                       fileData: image.jpegData,
                       width: width,
                       height: height,
                       busyTimeout: 5)
    }

    private static func execute(peer: NiuBLEProjectionLoopbackPeer,
                                configuration: NiuBLEProjectionConfiguration,
                                fileData: Data,
                                width: UInt16,
                                height: UInt16,
                                busyTimeout: TimeInterval) -> NiuBLEProjectionLoopbackResult {
        var loopbackError: NiuBLEProjectionError?
        let sender: NiuBLEProjectionSender
        do {
            sender = try NiuBLEProjectionSender(transport: peer, configuration: configuration)
        } catch let known as NiuBLEProjectionError {
            return NiuBLEProjectionLoopbackResult(
                completed: false, integrityVerified: false, byteCount: fileData.count,
                chunkCount: 0, ackGroupCount: 0, retransmissionCount: 0,
                simulatedDropIndex: nil, payloadBudget: 0, error: known
            )
        } catch {
            return NiuBLEProjectionLoopbackResult(
                completed: false, integrityVerified: false, byteCount: fileData.count,
                chunkCount: 0, ackGroupCount: 0, retransmissionCount: 0,
                simulatedDropIndex: nil, payloadBudget: 0, error: .invalidConfiguration
            )
        }

        var now: TimeInterval = 0
        var steps = 0
        do {
            try sender.begin(fileData: fileData,
                             width: width,
                             height: height,
                             speedKmh: nil,
                             now: now)
            while sender.isActive, steps < maximumSteps {
                while sender.isActive {
                    guard steps < maximumSteps,
                          let ack = peer.popAcknowledgement() else { break }
                    do {
                        try sender.receive(ack, now: now)
                    } catch let known as NiuBLEProjectionError {
                        loopbackError = known
                        break
                    } catch {
                        loopbackError = .transportFailure
                        break
                    }
                    steps += 1
                }
                if sender.isActive {
                    now += max(0.1, busyTimeout)
                    _ = sender.tick(now: now)
                }
                steps += 1
            }
        } catch let known as NiuBLEProjectionError {
            loopbackError = known
        } catch {
            loopbackError = .transportFailure
        }

        if case .failed(let known) = sender.state {
            loopbackError = known
        }
        let integrity = peer.reassembledMatchesExpected()
        return NiuBLEProjectionLoopbackResult(
            completed: sender.state == .completed,
            integrityVerified: integrity,
            byteCount: fileData.count,
            chunkCount: Int(peer.transferDescriptor?.chunkCount ?? sender.lastTransferDescriptor?.chunkCount ?? 0),
            ackGroupCount: peer.ackGroupCount,
            retransmissionCount: peer.retransmissionCount,
            simulatedDropIndex: peer.simulatedDropIndex,
            payloadBudget: peer.transferDescriptor?.payloadBudget ?? 0,
            error: loopbackError,
            fileInfoVerified: peer.fileInfoVerified,
            decodedAcknowledgementCount: peer.decodedAcknowledgementCount
        )
    }
}

/// Saved adaptive navigation-image transfer profile.
///
/// The payload budget comes from the authorized session's negotiated task MTU,
/// not from `maximumWriteValueLength` and not from the legacy framing estimate:
/// v10/v20 subtract 16, v2.1 subtracts 20. The old notification deduction must
/// not be applied a second time, so a profile-built sender receives the exact
/// budget through `explicitPayloadBudget`.
public struct NiuAdaptiveNavigationImageProfile: Equatable, Sendable {
    public static let defaultWidth = 345
    public static let defaultHeight = 255
    /// First or one-shot image starts here; later images start at .60.
    public static let firstImageQuality = 0.40
    public static let subsequentImageQuality = 0.60
    /// Hard cap for one prepared navigation image.
    public static let maximumImageBytes = 9 * 1024
    public static let minimumImageQuality = 0.01
    public static let maximumQualityIterations = 10
    public static let defaultChunkGroupSize = NiuBLEImageFrame.maximumChunksPerGroup
    public static let defaultMaximumFileBytes = maximumImageBytes
    public static let supportedProtocolVersions = [10, 20, 21]
    /// Task-MTU overhead for the legacy v10/v20 JPEG chunk frame.
    public static let legacyOverhead = 16
    /// Task-MTU overhead for the v2.1 JPEG chunk envelope.
    public static let v21Overhead = 20
    /// Frame-size caps so a user limit can never build an oversized frame.
    /// Legacy JPEG data is capped at 501 bytes even on a 512/517 ATT MTU; the
    /// adaptive task budget keeps its existing more conservative deduction.
    /// v2.1 uses the conservative 494-byte payload observed compatible on 08;
    /// it still yields to the negotiated task MTU, observed GATT write length,
    /// framing overhead and the existing user payload limit.
    public static let legacyMaximumPayload = NiuBLEProjectionFraming.legacyJPEGPayloadCap
    public static let v21MaximumPayload = 494
    public static let minimumSide = 32
    public static let maximumSide = 1024

    public var width: Int
    public var height: Int
    public var centerCrop: Bool
    public var chunkGroupSize: Int
    public var maximumFileBytes: Int
    /// 0 keeps the task-MTU budget; a positive value caps it; negative is invalid.
    public var userPayloadLimit: Int

    public init(width: Int = NiuAdaptiveNavigationImageProfile.defaultWidth,
                height: Int = NiuAdaptiveNavigationImageProfile.defaultHeight,
                centerCrop: Bool = true,
                chunkGroupSize: Int = NiuAdaptiveNavigationImageProfile.defaultChunkGroupSize,
                maximumFileBytes: Int = NiuAdaptiveNavigationImageProfile.defaultMaximumFileBytes,
                userPayloadLimit: Int = 0) {
        self.width = width
        self.height = height
        self.centerCrop = centerCrop
        self.chunkGroupSize = chunkGroupSize
        self.maximumFileBytes = maximumFileBytes
        self.userPayloadLimit = userPayloadLimit
    }

    public var isValid: Bool {
        (Self.minimumSide...Self.maximumSide).contains(width)
            && (Self.minimumSide...Self.maximumSide).contains(height)
            && (1...Self.defaultChunkGroupSize).contains(chunkGroupSize)
            && maximumFileBytes > 0
            && maximumFileBytes <= Self.maximumImageBytes
            && userPayloadLimit >= 0
    }

    private static let widthKey = "niuAdaptiveNavigation.image.width"
    private static let heightKey = "niuAdaptiveNavigation.image.height"
    private static let centerCropKey = "niuAdaptiveNavigation.image.centerCrop"
    private static let groupSizeKey = "niuAdaptiveNavigation.image.groupSize"
    private static let maximumFileBytesKey = "niuAdaptiveNavigation.image.maximumFileBytes"
    private static let userPayloadLimitKey = "niuAdaptiveNavigation.image.userPayloadLimit"

    public static func load(defaults: UserDefaults = .standard) -> NiuAdaptiveNavigationImageProfile {
        var profile = NiuAdaptiveNavigationImageProfile()
        if let value = (defaults.object(forKey: widthKey) as? NSNumber)?.intValue { profile.width = value }
        if let value = (defaults.object(forKey: heightKey) as? NSNumber)?.intValue { profile.height = value }
        if defaults.object(forKey: centerCropKey) != nil {
            profile.centerCrop = defaults.bool(forKey: centerCropKey)
        }
        if let value = (defaults.object(forKey: groupSizeKey) as? NSNumber)?.intValue { profile.chunkGroupSize = value }
        if let value = (defaults.object(forKey: maximumFileBytesKey) as? NSNumber)?.intValue {
            profile.maximumFileBytes = value
        }
        if let value = (defaults.object(forKey: userPayloadLimitKey) as? NSNumber)?.intValue {
            profile.userPayloadLimit = max(0, value)
        }
        guard profile.isValid else {
            clear(defaults: defaults)
            return NiuAdaptiveNavigationImageProfile()
        }
        return profile
    }

    public func save(defaults: UserDefaults = .standard) {
        defaults.set(width, forKey: Self.widthKey)
        defaults.set(height, forKey: Self.heightKey)
        defaults.set(centerCrop, forKey: Self.centerCropKey)
        defaults.set(chunkGroupSize, forKey: Self.groupSizeKey)
        defaults.set(maximumFileBytes, forKey: Self.maximumFileBytesKey)
        defaults.set(userPayloadLimit, forKey: Self.userPayloadLimitKey)
    }

    public static func clear(defaults: UserDefaults = .standard) {
        for key in [widthKey, heightKey, centerCropKey, groupSizeKey,
                    maximumFileBytesKey, userPayloadLimitKey] {
            defaults.removeObject(forKey: key)
        }
    }

    /// Exact usable JPEG bytes per chunk. Returns nil for a nonpositive budget or
    /// an unsupported protocol, so callers fail closed instead of sending.
    /// `gattWriteLimit` is the observed with-response capacity; 0 means unknown,
    /// a negative value is invalid and rejected.
    public static func usableBytes(mtuSize: Int,
                                   protocolVersion: Int,
                                   userLimit: Int = 0,
                                   gattWriteLimit: Int = 0) -> Int? {
        guard mtuSize > 0, supportedProtocolVersions.contains(protocolVersion) else { return nil }
        guard gattWriteLimit >= 0 else { return nil }
        let overhead = protocolVersion >= 21 ? v21Overhead : legacyOverhead
        let frameOverhead = protocolVersion >= 21 ? 15 : 8
        let frameCap = protocolVersion >= 21 ? v21MaximumPayload : legacyMaximumPayload
        var budget = min(mtuSize - overhead, frameCap)
        if gattWriteLimit > 0 {
            budget = min(budget, gattWriteLimit - frameOverhead)
        }
        guard budget > 0 else { return nil }
        if userLimit < 0 { return nil }
        if userLimit > 0 { return min(userLimit, budget) }
        return budget
    }

    public func usableBytes(mtuSize: Int,
                            protocolVersion: Int,
                            gattWriteLimit: Int = 0) -> Int? {
        Self.usableBytes(mtuSize: mtuSize,
                         protocolVersion: protocolVersion,
                         userLimit: userPayloadLimit,
                         gattWriteLimit: gattWriteLimit)
    }

    public func chunkCount(byteLength: Int,
                           mtuSize: Int,
                           protocolVersion: Int,
                           gattWriteLimit: Int = 0) -> Int? {
        guard byteLength > 0,
              let budget = usableBytes(mtuSize: mtuSize,
                                       protocolVersion: protocolVersion,
                                       gattWriteLimit: gattWriteLimit) else {
            return nil
        }
        return NiuBLEProjectionFraming.chunkCount(byteLength: byteLength, payloadBudget: budget)
    }

    /// 30 chunks per group plus the final partial group.
    public func acknowledgementGroupCount(chunkCount: Int) -> Int {
        guard chunkCount > 0, chunkGroupSize > 0 else { return 0 }
        return (chunkCount + chunkGroupSize - 1) / chunkGroupSize
    }

    public func configuration(mtuSize: Int,
                              protocolVersion: Int,
                              acknowledgementTimeout: TimeInterval = 5,
                              fileChecksumPolicy: NiuBLEFileChecksumPolicy? = nil,
                              gattWriteLimit: Int = 0) throws -> NiuBLEProjectionConfiguration {
        guard isValid,
              let usable = usableBytes(mtuSize: mtuSize,
                                       protocolVersion: protocolVersion,
                                       gattWriteLimit: gattWriteLimit) else {
            throw NiuBLEProjectionError.invalidTransport
        }
        return configuration(usable: usable, acknowledgementTimeout: acknowledgementTimeout,
                             fileChecksumPolicy: fileChecksumPolicy)
    }

    fileprivate func configuration(usable: Int, acknowledgementTimeout: TimeInterval,
                                   fileChecksumPolicy: NiuBLEFileChecksumPolicy?) -> NiuBLEProjectionConfiguration {
        return NiuBLEProjectionConfiguration(
            minimumFileBytes: 0,
            maximumFileBytes: max(1, maximumFileBytes),
            chunkGroupSize: chunkGroupSize,
            maxRetriesPerGroup: 3,
            acknowledgementTimeout: max(0.2, acknowledgementTimeout),
            checksum: fileChecksumPolicy?.projectionChecksum ?? .sum16,
            maxPayloadBudget: nil,
            explicitPayloadBudget: usable,
            checksumTarget: fileChecksumPolicy?.target
        )
    }
}

/// Deterministic JPEG quality search for the adaptive navigation profile.
///
/// The encoder is injected so tests can verify the search without a device or
/// UIKit. The highest fitting quality is retained; at most `maximumIterations`
/// attempts are made, then one explicit minimum-quality fallback decides
/// between success and a typed failure. No oversized JPEG is returned.
public enum NiuAdaptiveJPEGEncodeResult: Equatable, Sendable {
    case encoded(Data, quality: Double, iterations: Int)
    case failed(iterations: Int, lastBytes: Int)
}

public enum NiuBLEJPEGFrame: Equatable, Sendable {
    case baseline
    case progressive
    case other(UInt8)

    public var label: String {
        switch self {
        case .baseline: return NiuBLECL("基线 SOF0")
        case .progressive: return NiuBLECL("渐进 SOF2")
        case .other(let marker):
            return NiuBLECL("其他帧 SOF{1}", [String(describing: (max(0, Int(marker) - 0xC0)))])
        }
    }
}

public enum NiuBLEJPEGSampling: Equatable, Sendable {
    case yuv420
    case yuv422
    case yuv444
    case other(lumaH: Int, lumaV: Int, chromaH: Int, chromaV: Int)

    public var label: String {
        switch self {
        case .yuv420: return "4:2:0"
        case .yuv422: return "4:2:2"
        case .yuv444: return "4:4:4"
        case .other(let lumaH, let lumaV, let chromaH, let chromaV):
            return NiuBLECL("其他采样 {1}×{2} / {3}×{4}", [String(describing: (lumaH)), String(describing: (lumaV)), String(describing: (chromaH)), String(describing: (chromaV))])
        }
    }
}

/// Header-only JPEG inspection for the actual final encoded bytes. It walks
/// length-prefixed segments, skips APP/EXIF contents and never decodes pixels.
public struct NiuBLEJPEGInspection: Equatable, Sendable {
    public let expectedWidth: Int
    public let expectedHeight: Int
    public let width: Int?
    public let height: Int?
    public let precision: Int?
    public let componentCount: Int?
    public let frame: NiuBLEJPEGFrame?
    public let sampling: NiuBLEJPEGSampling?
    public let samplingDetail: String?
    public let isHeaderValid: Bool
    public let isCompatible: Bool
    public let isAdvisoryOnly: Bool
    public let detail: String
    public let reason: String?
    public let warning: String?

    public var verdict: String {
        if !isHeaderValid { return NiuBLECL("格式无效，已阻止真实发送") }
        if !isCompatible { return NiuBLECL("格式不兼容，已阻止真实发送") }
        if isAdvisoryOnly { return NiuBLECL("格式可用（仅提示）") }
        return NiuBLECL("格式兼容")
    }
}

public enum NiuBLEJPEGInspector {
    private static let sofMarkers: Set<UInt8> = [
        0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7,
        0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF
    ]

    public static func inspect(_ data: Data,
                               expectedWidth: Int,
                               expectedHeight: Int) -> NiuBLEJPEGInspection {
        let bytes = [UInt8](data)
        func invalid(_ why: String) -> NiuBLEJPEGInspection {
            NiuBLEJPEGInspection(expectedWidth: expectedWidth,
                                 expectedHeight: expectedHeight,
                                 width: nil, height: nil, precision: nil,
                                 componentCount: nil, frame: nil,
                                 sampling: nil, samplingDetail: nil,
                                 isHeaderValid: false, isCompatible: false,
                                 isAdvisoryOnly: false,
                                 detail: NiuBLECL("无效：{1}", [String(describing: (why))]), reason: why,
                                 warning: nil)
        }
        guard bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xD8 else {
            return invalid(NiuBLECL("缺少 JPEG SOI 头"))
        }
        var offset = 2
        var frame: NiuBLEJPEGFrame?
        var precision: Int?
        var width: Int?
        var height: Int?
        var componentCount: Int?
        var sampling: NiuBLEJPEGSampling?
        var samplingDetail: String?
        var sofComponentIDs: [UInt8] = []
        var scanStart: Int?
        var reachedSOS = false

        func read16(_ index: Int) -> Int {
            (Int(bytes[index]) << 8) | Int(bytes[index + 1])
        }

        while offset < bytes.count {
            guard bytes[offset] == 0xFF else {
                return invalid(NiuBLECL("JPEG 标记损坏（偏移 {1}）", [String(describing: (offset))]))
            }
            while offset < bytes.count, bytes[offset] == 0xFF { offset += 1 }
            guard offset < bytes.count else { return invalid(NiuBLECL("JPEG 标记被截断")) }
            let marker = bytes[offset]
            offset += 1
            if marker == 0x00 { return invalid(NiuBLECL("JPEG 标记损坏（偏移 {1}）", [String(describing: (offset - 1))])) }
            if marker == 0xD8 { return invalid(NiuBLECL("重复的 SOI 标记")) }
            if marker == 0xD9 { return invalid(NiuBLECL("SOS 前出现 EOI，JPEG 不完整")) }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { continue }
            guard offset + 2 <= bytes.count else { return invalid(NiuBLECL("段长度被截断")) }
            let length = read16(offset)
            guard length >= 2 else { return invalid(NiuBLECL("段长度无效（{1}）", [String(describing: (length))])) }
            let payloadStart = offset + 2
            let segmentEnd = offset + length
            guard segmentEnd <= bytes.count else {
                return invalid(NiuBLECL("段越界或被截断（偏移 {1}）", [String(describing: (offset))]))
            }
            let payloadCount = length - 2

            if sofMarkers.contains(marker) {
                guard frame == nil else { return invalid(NiuBLECL("重复 SOF 段")) }
                guard payloadCount >= 6 else { return invalid(NiuBLECL("SOF 段长度不足")) }
                let p = Int(bytes[payloadStart])
                guard (2...16).contains(p) else { return invalid(NiuBLECL("非法样本精度 {1}", [String(describing: (p))])) }
                let h = read16(payloadStart + 1)
                let w = read16(payloadStart + 3)
                let n = Int(bytes[payloadStart + 5])
                guard n > 0 else { return invalid(NiuBLECL("SOF 分量数为 0")) }
                guard payloadCount == 6 + 3 * n else {
                    return invalid(NiuBLECL("SOF 段长度与分量数不符"))
                }
                guard w > 0, h > 0 else { return invalid(NiuBLECL("SOF 尺寸为 0")) }
                var components: [(h: Int, v: Int)] = []
                var componentIDs: [UInt8] = []
                components.reserveCapacity(min(n, 3))
                componentIDs.reserveCapacity(n)
                for index in 0..<n {
                    let base = payloadStart + 6 + index * 3
                    let id = bytes[base]
                    guard !componentIDs.contains(id) else {
                        return invalid(NiuBLECL("重复的 SOF 分量 ID {1}", [String(describing: (id))]))
                    }
                    componentIDs.append(id)
                    let pair = bytes[base + 1]
                    let ch = Int((pair >> 4) & 0x0F)
                    let cv = Int(pair & 0x0F)
                    guard (1...4).contains(ch), (1...4).contains(cv) else {
                        return invalid(NiuBLECL("非法采样因子 {1}×{2}", [String(describing: (ch)), String(describing: (cv))]))
                    }
                    if index < 3 { components.append((ch, cv)) }
                }
                sofComponentIDs = componentIDs
                switch marker {
                case 0xC0: frame = .baseline
                case 0xC2: frame = .progressive
                default: frame = .other(marker)
                }
                precision = p
                width = w
                height = h
                componentCount = n
                if n == 3 {
                    let luma = components[0]
                    let cb = components[1]
                    let cr = components[2]
                    samplingDetail = "Y \(luma.h)×\(luma.v) / Cb \(cb.h)×\(cb.v) / Cr \(cr.h)×\(cr.v)"
                    if luma.h == cb.h, luma.v == cb.v,
                       cb.h == cr.h, cb.v == cr.v {
                        sampling = .yuv444
                    } else if luma.h == 2, luma.v == 2,
                              cb.h == 1, cb.v == 1, cr.h == 1, cr.v == 1 {
                        sampling = .yuv420
                    } else if ((luma.h == 2 && luma.v == 1) || (luma.h == 1 && luma.v == 2)),
                              cb.h == 1, cb.v == 1, cr.h == 1, cr.v == 1 {
                        sampling = .yuv422
                    } else {
                        sampling = .other(lumaH: luma.h, lumaV: luma.v,
                                          chromaH: cb.h, chromaV: cb.v)
                    }
                } else {
                    samplingDetail = NiuBLECL("{1} 分量", [String(describing: (n))])
                }
            } else if marker == 0xDA {
                guard payloadCount >= 1 else { return invalid(NiuBLECL("SOS 段长度不足")) }
                let ns = Int(bytes[payloadStart])
                guard ns > 0 else { return invalid(NiuBLECL("SOS 分量数为 0")) }
                guard payloadCount == 4 + 2 * ns else {
                    return invalid(NiuBLECL("SOS 段长度与分量数不符"))
                }
                guard let currentFrame = frame else {
                    return invalid(NiuBLECL("SOS 出现在 SOF 之前"))
                }
                var selectors: [UInt8] = []
                selectors.reserveCapacity(ns)
                for index in 0..<ns {
                    let selector = bytes[payloadStart + 1 + index * 2]
                    guard sofComponentIDs.contains(selector) else {
                        return invalid(NiuBLECL("SOS 分量选择器 {1} 不在 SOF 中", [String(describing: (selector))]))
                    }
                    guard !selectors.contains(selector) else {
                        return invalid(NiuBLECL("重复的 SOS 分量选择器 {1}", [String(describing: (selector))]))
                    }
                    selectors.append(selector)
                }
                if currentFrame == .baseline, ns != sofComponentIDs.count {
                    return invalid(NiuBLECL("基线 SOF0 扫描分量数不完整（SOS {1} / SOF {2}）", [String(describing: (ns)), String(describing: (sofComponentIDs.count))]))
                }
                let fieldsStart = payloadStart + 1 + 2 * ns
                let ss = Int(bytes[fieldsStart])
                let se = Int(bytes[fieldsStart + 1])
                let ahAl = Int(bytes[fieldsStart + 2])
                if currentFrame == .baseline, ss != 0 || se != 63 || ahAl != 0 {
                    return invalid(NiuBLECL("基线 SOF0 扫描参数无效（需 Ss=0, Se=63, Ah/Al=0）"))
                }
                guard segmentEnd <= bytes.count - 2 else {
                    return invalid(NiuBLECL("SOS 段越界或缺少扫描数据"))
                }
                scanStart = segmentEnd
                reachedSOS = true
                break
            }
            offset = segmentEnd
        }
        guard reachedSOS else { return invalid(NiuBLECL("缺少 SOS 扫描段")) }
        guard let frame, let width, let height,
              let precision, let componentCount else {
            return invalid(NiuBLECL("缺少 SOF 帧头"))
        }
        guard bytes.count >= 2,
              bytes[bytes.count - 2] == 0xFF,
              bytes[bytes.count - 1] == 0xD9 else {
            return invalid(NiuBLECL("缺少 EOI 结尾（可能被截断）"))
        }
        if frame == .baseline {
            guard let scanStart else { return invalid(NiuBLECL("缺少扫描数据")) }
            guard scanStart < bytes.count - 2 else {
                return invalid(NiuBLECL("扫描数据为空或立即出现 EOI"))
            }
            var cursor = scanStart
            while cursor < bytes.count - 2 {
                if bytes[cursor] == 0xFF, bytes[cursor + 1] == 0xD9 {
                    return invalid(NiuBLECL("EOI 后存在多余数据"))
                }
                cursor += 1
            }
        }

        let isStandard = expectedWidth == NiuAdaptiveNavigationImageProfile.defaultWidth
            && expectedHeight == NiuAdaptiveNavigationImageProfile.defaultHeight
        let samplingLabel = sampling?.label ?? NiuBLECL("非 3 分量")
        let detail = NiuBLECL("{1} · {2} 位 · {3} 分量 · {4}（{5}）· 文件 {6}×{7} / 配置 {8}×{9}", [String(describing: (frame.label)), String(describing: (precision)), String(describing: (componentCount)), String(describing: (samplingLabel)), String(describing: (samplingDetail ?? NiuBLECL("无"))), String(describing: (width)), String(describing: (height)), String(describing: (expectedWidth)), String(describing: (expectedHeight))])
        var baseIssues: [String] = []
        if frame != .baseline {
            if frame == .progressive {
                baseIssues.append(NiuBLECL("渐进式 SOF2（需基线 SOF0）"))
            } else {
                baseIssues.append(NiuBLECL("{1}（需基线 SOF0）", [String(describing: (frame.label))]))
            }
        }
        if precision != 8 { baseIssues.append("\(precision) 位精度（需 8 位）") }
        if componentCount != 3 { baseIssues.append("\(componentCount) 分量（需 3 分量 YCbCr）") }
        let samplingIssue: String? = sampling != .yuv420
            ? NiuBLECL("{1} 采样（需 4:2:0，Y 2×2、Cb/Cr 1×1）", [String(describing: (samplingLabel))])
            : nil
        if width != expectedWidth || height != expectedHeight {
            let mismatch = NiuBLECL("尺寸不一致：文件 {1}×{2}，配置 {3}×{4}", [String(describing: (width)), String(describing: (height)), String(describing: (expectedWidth)), String(describing: (expectedHeight))])
            var allIssues = [mismatch]
            allIssues.append(contentsOf: baseIssues)
            if let samplingIssue { allIssues.append(samplingIssue) }
            let reason = allIssues.joined(separator: "；")
            return NiuBLEJPEGInspection(expectedWidth: expectedWidth,
                                        expectedHeight: expectedHeight,
                                        width: width, height: height,
                                        precision: precision,
                                        componentCount: componentCount,
                                        frame: frame, sampling: sampling,
                                        samplingDetail: samplingDetail,
                                        isHeaderValid: true, isCompatible: false,
                                        isAdvisoryOnly: false, detail: detail,
                                        reason: reason, warning: nil)
        }
        if !baseIssues.isEmpty || (isStandard && samplingIssue != nil) {
            var reasonIssues = baseIssues
            if let samplingIssue { reasonIssues.append(samplingIssue) }
            let reason = reasonIssues.joined(separator: "；")
            return NiuBLEJPEGInspection(expectedWidth: expectedWidth,
                                        expectedHeight: expectedHeight,
                                        width: width, height: height,
                                        precision: precision,
                                        componentCount: componentCount,
                                        frame: frame, sampling: sampling,
                                        samplingDetail: samplingDetail,
                                        isHeaderValid: true, isCompatible: false,
                                        isAdvisoryOnly: false, detail: detail,
                                        reason: reason, warning: nil)
        }
        if isStandard {
            return NiuBLEJPEGInspection(expectedWidth: expectedWidth,
                                        expectedHeight: expectedHeight,
                                        width: width, height: height,
                                        precision: precision,
                                        componentCount: componentCount,
                                        frame: frame, sampling: sampling,
                                        samplingDetail: samplingDetail,
                                        isHeaderValid: true, isCompatible: true,
                                        isAdvisoryOnly: false, detail: detail,
                                        reason: nil, warning: nil)
        }
        let warning = NiuBLECL("自定义尺寸（默认推荐 345×255）")
        return NiuBLEJPEGInspection(expectedWidth: expectedWidth,
                                    expectedHeight: expectedHeight,
                                    width: width, height: height,
                                    precision: precision,
                                    componentCount: componentCount,
                                    frame: frame, sampling: sampling,
                                    samplingDetail: samplingDetail,
                                    isHeaderValid: true, isCompatible: true,
                                    isAdvisoryOnly: true, detail: detail,
                                    reason: nil, warning: warning)
    }
}

public struct NiuBLEJPEGRetryOutcome: Equatable, Sendable {
    public let jpegData: Data
    public let quality: Double
    public let iterations: Int
    public let inspection: NiuBLEJPEGInspection
    public let retried: Bool
    public let retryQuality: Double?
    public let retryBytes: Int?
    public let retryInspection: NiuBLEJPEGInspection?
    public let adoptedRetry: Bool
    public let warning: String?
}

public enum NiuAdaptiveNavigationJPEG {
    public static func encode(maximumBytes: Int,
                              initialQuality: Double,
                              maximumIterations: Int = NiuAdaptiveNavigationImageProfile.maximumQualityIterations,
                              minimumQuality: Double = NiuAdaptiveNavigationImageProfile.minimumImageQuality,
                              encoder: (Double) -> Data?) -> NiuAdaptiveJPEGEncodeResult {
        guard maximumBytes > 0, maximumIterations > 0 else {
            return .failed(iterations: 0, lastBytes: 0)
        }
        let floor = min(max(minimumQuality, 0.01), 1)
        var high = min(max(initialQuality, floor), 1.0)
        var low = floor
        var best: (data: Data, quality: Double)?
        var lastBytes = 0
        var iterations = 0

        func attempt(_ quality: Double) -> Bool {
            iterations += 1
            guard let data = encoder(quality) else { return false }
            lastBytes = data.count
            guard data.count <= maximumBytes else { return false }
            if best == nil || quality > (best?.quality ?? 0) {
                best = (data, quality)
            }
            return true
        }

        // The initial quality is the preferred "highest" candidate.
        if !attempt(high) {
            while iterations < maximumIterations {
                let gap = high - low
                guard gap > 0.005 else { break }
                let mid = (low + high) / 2
                if attempt(mid) {
                    low = mid
                } else {
                    high = mid
                }
            }
        }

        if best == nil {
            // Explicit final fallback at the documented minimum quality.
            _ = attempt(floor)
        }

        if let best {
            return .encoded(best.data, quality: best.quality, iterations: iterations)
        }
        return .failed(iterations: iterations, lastBytes: lastBytes)
    }

    /// One bounded lower-quality retry: at most 80% of the current quality and
    /// strictly lower. Returns nil when no positive lower quality exists.
    public static func non420RetryQuality(current: Double) -> Double? {
        guard current.isFinite, current > 0 else { return nil }
        let lowered = min(current * 0.8, current - 0.001)
        guard lowered.isFinite, lowered > 0, lowered < current else { return nil }
        return lowered
    }

    /// For a valid standard 345×255 JPEG whose sampling is not 4:2:0, make one
    /// bounded retry with the same pixels. Only a retry whose final header is a
    /// confirmed matching baseline 8-bit 3-component 4:2:0 JPEG within budget is
    /// adopted; otherwise the original bytes and quality/size report are kept.
    public static func adoptNon420Retry(initialData: Data,
                                        initialQuality: Double,
                                        initialIterations: Int,
                                        expectedWidth: Int,
                                        expectedHeight: Int,
                                        maximumBytes: Int,
                                        encoder: (Double) -> Data?) -> NiuBLEJPEGRetryOutcome {
        func percent(_ value: Double) -> String {
            "\(Int((value * 100).rounded()))%"
        }
        let initialInspection = NiuBLEJPEGInspector.inspect(initialData,
                                                            expectedWidth: expectedWidth,
                                                            expectedHeight: expectedHeight)
        let isStandard = expectedWidth == NiuAdaptiveNavigationImageProfile.defaultWidth
            && expectedHeight == NiuAdaptiveNavigationImageProfile.defaultHeight
        let needsRetry = isStandard
            && initialInspection.isHeaderValid
            && initialInspection.width == expectedWidth
            && initialInspection.height == expectedHeight
            && initialInspection.sampling != .yuv420
        guard needsRetry else {
            return NiuBLEJPEGRetryOutcome(jpegData: initialData,
                                          quality: initialQuality,
                                          iterations: initialIterations,
                                          inspection: initialInspection,
                                          retried: false,
                                          retryQuality: nil,
                                          retryBytes: nil,
                                          retryInspection: nil,
                                          adoptedRetry: false,
                                          warning: nil)
        }
        let initialSampling = initialInspection.sampling?.label ?? NiuBLECL("非 4:2:0")
        guard let retryQuality = non420RetryQuality(current: initialQuality) else {
            let warning = NiuBLECL("当前质量无法继续降低重试，保留原文件。")
            return NiuBLEJPEGRetryOutcome(jpegData: initialData,
                                          quality: initialQuality,
                                          iterations: initialIterations,
                                          inspection: initialInspection,
                                          retried: false,
                                          retryQuality: nil,
                                          retryBytes: nil,
                                          retryInspection: nil,
                                          adoptedRetry: false,
                                          warning: warning)
        }
        guard let retryData = encoder(retryQuality) else {
            let warning = NiuBLECL("按 {1} 质量重试一次编码失败，保留原文件。", [String(describing: (percent(retryQuality)))])
            return NiuBLEJPEGRetryOutcome(jpegData: initialData,
                                          quality: initialQuality,
                                          iterations: initialIterations + 1,
                                          inspection: initialInspection,
                                          retried: true,
                                          retryQuality: retryQuality,
                                          retryBytes: nil,
                                          retryInspection: nil,
                                          adoptedRetry: false,
                                          warning: warning)
        }
        let retryInspection = NiuBLEJPEGInspector.inspect(retryData,
                                                          expectedWidth: expectedWidth,
                                                          expectedHeight: expectedHeight)
        let withinBudget = maximumBytes > 0
            && !retryData.isEmpty
            && retryData.count <= maximumBytes
        let confirmed = withinBudget
            && retryInspection.isHeaderValid
            && retryInspection.isCompatible
            && retryInspection.width == expectedWidth
            && retryInspection.height == expectedHeight
            && retryInspection.sampling == .yuv420
        if confirmed {
            let warning = NiuBLECL("已由 {1} 按 {2} 质量重试一次得到 4:2:0（原 {3}，{4} 字节）。", [String(describing: (initialSampling)), String(describing: (percent(retryQuality))), String(describing: (percent(initialQuality))), String(describing: (initialData.count))])
            return NiuBLEJPEGRetryOutcome(jpegData: retryData,
                                          quality: retryQuality,
                                          iterations: initialIterations + 1,
                                          inspection: retryInspection,
                                          retried: true,
                                          retryQuality: retryQuality,
                                          retryBytes: retryData.count,
                                          retryInspection: retryInspection,
                                          adoptedRetry: true,
                                          warning: warning)
        }
        let warning: String
        if !withinBudget {
            warning = NiuBLECL("按 {1} 质量重试一次超出字节上限（{2} 字节），已保留原文件。", [String(describing: (percent(retryQuality))), String(describing: (retryData.count))])
        } else {
            warning = NiuBLECL("按 {1} 质量重试一次仍未通过格式预检，已保留原文件。", [String(describing: (percent(retryQuality)))])
        }
        return NiuBLEJPEGRetryOutcome(jpegData: initialData,
                                      quality: initialQuality,
                                      iterations: initialIterations + 1,
                                      inspection: initialInspection,
                                      retried: true,
                                      retryQuality: retryQuality,
                                      retryBytes: retryData.count,
                                      retryInspection: retryInspection,
                                      adoptedRetry: false,
                                      warning: warning)
    }
}

/// Typed, already-decoded `db_app_cmd` values for the NIU magic wheel.
///
/// The authorized dashboard and image providers share rotation semantics.
public enum NiuWheelProtocol: String, Equatable, Sendable {
    case dashboardV21 = "DB_APP_CMD_V21"
    case dashboardCAN = "DB_APP_CMD_CAN"
    case nxtHyperV20Compatibility = "NXT_HYPER_V20_COMPAT"
    case dbPngV3 = "DB_PNG_V3"
    case dbPngV4 = "DB_PNG_V4"

    public var title: String { rawValue }

    /// Dashboard GATT field frames (ordinary U16 or CAN U16), independent of GATT v20/v21.
    public var isDashboardField: Bool {
        self == .dashboardV21 || self == .dashboardCAN
    }

    /// Session-scoped notifications that require the bound dashboard/auxiliary session.
    /// Compatibility frames are not ordinary/CAN fields but use the same current binding.
    public var usesDashboardSessionBinding: Bool {
        isDashboardField || self == .nxtHyperV20Compatibility
    }
}

public struct NiuWheelDecodedCommand: Equatable, Sendable {
    public let source: NiuWheelProtocol
    /// Semantically decoded `db_app_cmd`: 1 = zoom out (缩小), 2 = zoom in (放大).
    public let appCommand: Int

    public init(source: NiuWheelProtocol, appCommand: Int) {
        self.source = source
        self.appCommand = appCommand
    }
}

public enum NiuWheelRotation: Int, Equatable, Sendable {
    case zoomOut = 1
    case zoomIn = 2

    public var title: String {
        switch self {
        case .zoomOut: return NiuBLECL("缩小")
        case .zoomIn: return NiuBLECL("放大")
        }
    }
}

/// Neutral navigation direction; the app maps it to CarPlay knobPrevious/knobNext.
public enum NiuWheelDirection: Equatable, Sendable {
    case previous
    case next

    public var title: String {
        switch self {
        case .previous: return NiuBLECL("上一项")
        case .next: return NiuBLECL("下一项")
        }
    }
}

public enum NiuWheelDispatchSource: Equatable, Sendable {
    case vehicle
    /// Explicitly labelled manual control on this device; never a vehicle event.
    case localTest
}

public enum NiuWheelHandling: Equatable, Sendable {
    case disabled
    case noBusinessSession
    /// Press/hold and every other command value are ignored.
    case ignoredNonRotation
    case rotated(direction: NiuWheelDirection, source: NiuWheelDispatchSource)
}

public enum NiuWheelRotationOutput: Equatable, Sendable {
    case single(NiuWheelDirection)
    case double(NiuWheelDirection)
}

/// Distinguishes a deliberate two-step rotation in one direction from continuous
/// spinning, long pauses and mixed directions. Callers schedule `deadline` and
/// feed `tick(at:)` when it fires.
public struct NiuWheelDoubleRotationRecognizer: Equatable, Sendable {
    public static let stepWindow: TimeInterval = 0.45
    public static let confirmWindow: TimeInterval = 0.45
    public static let burstWindow: TimeInterval = 0.45

    private enum State: Equatable, Sendable {
        case idle
        case first(NiuWheelDirection, TimeInterval)
        case second(NiuWheelDirection, TimeInterval)
        case multi(NiuWheelDirection, TimeInterval)
    }
    private var state: State = .idle

    public init() {}
    public var deadline: TimeInterval? {
        switch state {
        case .first(_, let firstAt): return firstAt + Self.stepWindow
        case .second(_, let secondAt): return secondAt + Self.confirmWindow
        case .idle, .multi: return nil
        }
    }
    public mutating func reset() { state = .idle }

    public mutating func input(_ direction: NiuWheelDirection, at now: TimeInterval) -> [NiuWheelRotationOutput] {
        switch state {
        case .idle:
            state = .first(direction, now)
            return []
        case .first(let firstDirection, let firstAt):
            if direction == firstDirection, now >= firstAt, now - firstAt <= Self.stepWindow {
                state = .second(direction, now)
                return []
            }
            state = .first(direction, now)
            return [.single(firstDirection)]
        case .second(let secondDirection, let secondAt):
            if now >= secondAt, now - secondAt <= Self.confirmWindow {
                if direction == secondDirection {
                    // A third rotation in the same burst: never treat it as a double.
                    state = .multi(direction, now)
                    return [.single(secondDirection), .single(secondDirection)]
                }
                // Direction reversed before confirmation: flush two singles and start over.
                state = .first(direction, now)
                return [.single(secondDirection), .single(secondDirection)]
            }
            state = .idle
            var outputs: [NiuWheelRotationOutput] = [.double(secondDirection)]
            outputs.append(contentsOf: input(direction, at: now))
            return outputs
        case .multi(let lastDirection, let lastAt):
            if now >= lastAt, now - lastAt <= Self.burstWindow {
                state = .multi(direction, now)
                return [.single(direction)]
            }
            state = .first(direction, now)
            return []
        }
    }

    public mutating func tick(at now: TimeInterval) -> [NiuWheelRotationOutput] {
        switch state {
        case .first(let direction, let firstAt):
            guard now - firstAt >= Self.stepWindow else { return [] }
            state = .idle
            return [.single(direction)]
        case .second(let direction, let secondAt):
            guard now - secondAt >= Self.confirmWindow else { return [] }
            state = .idle
            return [.double(direction)]
        case .idle, .multi:
            return []
        }
    }
}

public struct NiuWheelSettings: Equatable, Sendable {
    /// NIU head-unit output menu id; the wheel switch is stored per output and
    /// shared with the existing handlebar key page.
    public static let niuOutputIdentifier = 63
    /// NIU Bluetooth image projection output menu id (HeadUnitOutput.niuBLE).
    public static let niuBLEOutputIdentifier = 203

    /// Keys used by the existing 车把按键 page for the same NIU output.
    public static func enabledKey(output: Int = niuOutputIdentifier) -> String {
        "handlebarBluetooth.\(output).wheel"
    }

    public static func invertKey(output: Int = niuOutputIdentifier) -> String {
        "handlebarBluetooth.\(output).wheelInvert"
    }

    public static func mapZoomKey(output: Int = niuOutputIdentifier) -> String {
        "handlebarBluetooth.\(output).wheelMapZoom"
    }

    /// Experimental NXT Hyper 2024 v20 compatibility; defaults on only for the NXT Hyper scope.
    public static func compatibilityKey(output: Int = niuOutputIdentifier) -> String {
        "handlebarBluetooth.\(output).nxtHyperCompatibility"
    }

    public var enabled: Bool
    public var invert: Bool
    public var mapZoomEnabled: Bool
    public var nxtHyperCompatibility: Bool

    public init(enabled: Bool = true, invert: Bool = false, mapZoomEnabled: Bool = true,
                nxtHyperCompatibility: Bool = false) {
        self.enabled = enabled
        self.invert = invert
        self.mapZoomEnabled = mapZoomEnabled
        self.nxtHyperCompatibility = nxtHyperCompatibility
    }

    public static func load(defaults: UserDefaults = .standard,
                            output: Int = niuOutputIdentifier,
                            nxtHyperCompatibilityDefault: Bool = false) -> NiuWheelSettings {
        var settings = NiuWheelSettings(
            nxtHyperCompatibility: output == niuOutputIdentifier && nxtHyperCompatibilityDefault)
        if defaults.object(forKey: enabledKey(output: output)) != nil {
            settings.enabled = defaults.bool(forKey: enabledKey(output: output))
        }
        if defaults.object(forKey: invertKey(output: output)) != nil {
            settings.invert = defaults.bool(forKey: invertKey(output: output))
        }
        if let zoom = defaults.object(forKey: mapZoomKey(output: output)) as? Bool {
            settings.mapZoomEnabled = zoom
        }
        if let compatibility = defaults.object(forKey: compatibilityKey(output: output)) as? Bool {
            settings.nxtHyperCompatibility = compatibility
        }
        return settings
    }

    public func save(defaults: UserDefaults = .standard,
                     output: Int = niuOutputIdentifier) {
        defaults.set(enabled, forKey: Self.enabledKey(output: output))
        defaults.set(invert, forKey: Self.invertKey(output: output))
        defaults.set(mapZoomEnabled, forKey: Self.mapZoomKey(output: output))
        defaults.set(nxtHyperCompatibility, forKey: Self.compatibilityKey(output: output))
    }

    public static func rotationTitle(clockwise: Bool, doubled: Bool = false) -> String {
        if doubled {
            return clockwise ? NiuBLECL("顺时针旋钮两次") : NiuBLECL("逆时针旋钮两次")
        }
        return clockwise ? NiuBLECL("顺时针旋钮") : NiuBLECL("逆时针旋钮")
    }
}

public enum NiuWheelDecoder {
    public static let zoomOutCommand = 1
    public static let zoomInCommand = 2

    /// One complete ATT notification (12 bytes, fits the minimum ATT MTU).
    /// Match the full field before consuming anything from a provisioning transaction.
    /// Official ordinary U16 field `10 00 7F` and CAN U16 field `05 00 38` are both
    /// recognized with the same 5A A5 frame/checksum rules; GATT v20/v21 is independent.
    static func dashboardNotification(_ value: Data) -> NiuWheelDecodedCommand? {
        let bytes = [UInt8](value)
        guard bytes.count == 12,
              bytes[0] == 0x5a, bytes[1] == 0xa5, bytes[2] == 0, bytes[3] == 8, bytes[4] == 2,
              bytes[11] == 0x96 else { return nil }
        let source: NiuWheelProtocol
        if Array(bytes[5...8]) == [0x43, 0x33, 0xb2, 0x33] {
            source = .dashboardV21 // 10 00 7F 00 (ordinary U16)
        } else if Array(bytes[5...8]) == [0x38, 0x33, 0x6b, 0x33] {
            source = .dashboardCAN // 05 00 38 00 (CAN U16)
        } else {
            return nil
        }
        let checksum = bytes[0..<10].reduce(UInt8(0), &+)
        guard bytes[10] == checksum else { return nil }
        let raw = Int(bytes[9] &- 0x33)
        guard NiuWheelRotation(rawValue: raw) != nil else { return nil }
        return NiuWheelDecodedCommand(source: source, appCommand: raw)
    }

    /// Rotation only: 1 shrinks, 2 enlarges; press/hold/anything else is ignored.
    public static func decode(_ command: NiuWheelDecodedCommand) -> NiuWheelRotation? {
        switch command.appCommand {
        case zoomOutCommand: return .zoomOut
        case zoomInCommand: return .zoomIn
        default: return nil
        }
    }

    /// Two exact full-frame NXT Hyper v20 compatibility notifications. They share
    /// a header with unrelated traffic, so every byte (including any checksum-like
    /// trailing byte) must match; prefix-only or modified frames never match.
    private static let nxtHyperClockwiseCompatibility = Data([
        0x01, 0x22, 0x00, 0x7C, 0xE7, 0xA9, 0x55, 0xAF, 0x0F, 0xBE,
        0x37, 0xB4, 0x0F, 0xA3, 0x40, 0x0D, 0x3C, 0x81, 0xB3, 0x5A,
    ])
    private static let nxtHyperCounterClockwiseCompatibility = Data([
        0x01, 0x22, 0x00, 0x50, 0xC2, 0x7C, 0x41, 0x27, 0xD3, 0xA8,
        0x39, 0xC0, 0xC2, 0x86, 0x10, 0x7D, 0x8E, 0x55, 0x37, 0x7C,
    ])

    /// Optional NXT Hyper v20 compatibility recognizer. Never a prefix or checksum
    /// parser, and never consumed unless the caller's opt-in scope and session gates pass.
    public static func nxtHyperCompatibilityNotification(_ value: Data) -> NiuWheelDecodedCommand? {
        guard value.count == 20 else { return nil }
        if value == nxtHyperClockwiseCompatibility {
            return NiuWheelDecodedCommand(source: .nxtHyperV20Compatibility,
                                          appCommand: zoomInCommand)
        }
        if value == nxtHyperCounterClockwiseCompatibility {
            return NiuWheelDecodedCommand(source: .nxtHyperV20Compatibility,
                                          appCommand: zoomOutCommand)
        }
        return nil
    }
}

/// Pure gate shared by call sites and smoke tests. Callers separately require the
/// active NXT Hyper preset/model and a bound authorized listening auxiliary session.
public enum NiuWheelCompatibilityGate {
    public static func allows(output: Int,
                              protocolVersion: Int?,
                              isWheelAuxiliaryConnection: Bool,
                              settings: NiuWheelSettings) -> Bool {
        output == NiuWheelSettings.niuOutputIdentifier &&
            protocolVersion == 20 &&
            isWheelAuxiliaryConnection &&
            settings.enabled &&
            settings.nxtHyperCompatibility
    }
}

/// Ephemeral capture of real Bluetooth notifications for the magic wheel. The UI
/// keeps only a bounded redacted preview, and explicit manual export includes the
/// complete session. Local test buttons never call this recorder.
public final class NiuWheelCaptureRecorder {
    public static let didChangeNotification = Notification.Name("CarWithin.NiuWheelCaptureDidChange")
    private struct SessionRecord {
        let line: String
        let payload: Data?
    }
    private static let hexTable: [String] = (0..<256).map { String(format: "%02X", $0) }

    public private(set) var isCapturing = false
    public private(set) var zoomInCount = 0
    public private(set) var zoomOutCount = 0
    public private(set) var unknownCount = 0
    public private(set) var entries: [String] = []
    private var sessionRecords: [SessionRecord] = []
    public private(set) var connected: Bool?
    private var connectionLabel: String?
    public private(set) var notificationState = NiuBLECL("未知")
    public private(set) var protocolVersion: Int?
    public private(set) var canBus: Bool?
    private var statusSourceId: ObjectIdentifier?
    public let capacity: Int
    private let clock: () -> Date
    private let formatter: DateFormatter

    public init(capacity: Int = 200, clock: @escaping () -> Date = { Date() }) {
        self.capacity = max(1, capacity)
        self.clock = clock
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        self.formatter = formatter
    }

    public var liveStatusText: String {
        let connection = connectionLabel ?? connected.map { $0 ? NiuBLECL("已连接") : NiuBLECL("未连接") } ?? NiuBLECL("未知")
        let protocolLabel = protocolVersion.map { "v\($0)" } ?? NiuBLECL("未知")
        let busLabel = canBus.map { $0 ? "CAN" : NiuBLECL("普通") } ?? NiuBLECL("未知")
        return NiuBLECL("{1} · 通知 {2} · GATT {3} · 总线 {4}", [String(describing: (connection)), String(describing: (notificationState)), String(describing: (protocolLabel)), String(describing: (busLabel))])
    }

    /// Updates live BLE/subscription metadata even while capture is stopped. A connected
    /// controller takes ownership; an unconnected second controller cannot clobber it.
    public func updateLiveStatus(connected: Bool?,
                                 notificationState: String,
                                 protocolVersion: Int?, canBus: Bool?,
                                 sourceId: ObjectIdentifier? = nil,
                                 connectionLabel: String? = nil) {
        if let sourceId {
            if let current = statusSourceId, current != sourceId, connected != true, self.connected == true { return }
            statusSourceId = sourceId
        }
        let previous = liveStatusText
        self.connected = connected
        self.connectionLabel = connectionLabel
        self.notificationState = notificationState
        self.protocolVersion = protocolVersion
        self.canBus = canBus
        let updated = liveStatusText
        guard updated != previous else { return }
        if isCapturing { append("\(formatter.string(from: clock())) 状态：\(updated)") }
        postChange()
    }

    public func start() {
        isCapturing = true
        zoomInCount = 0
        zoomOutCount = 0
        unknownCount = 0
        entries.removeAll()
        sessionRecords.removeAll()
        append("\(formatter.string(from: clock())) 开始抓取 · 当前状态：\(liveStatusText)")
        postChange()
    }

    public func stop() {
        guard isCapturing else { return }
        append("\(formatter.string(from: clock())) 停止抓取 · 当前状态：\(liveStatusText)")
        isCapturing = false
        postChange()
    }

    public func record(value: Data, protocolVersion: Int?, canBus: Bool?, notificationState: String,
                       compatibilityEligible: Bool = false) {
        guard isCapturing else { return }
        let timestamp = formatter.string(from: clock())
        if let protocolVersion { self.protocolVersion = protocolVersion }
        if let canBus { self.canBus = canBus }
        let protocolLabel = protocolVersion.map { "v\($0)" } ?? NiuBLECL("未知")
        let busLabel = canBus.map { $0 ? "CAN" : NiuBLECL("普通") } ?? NiuBLECL("未知")
        let command = NiuWheelDecoder.dashboardNotification(value) ??
            (compatibilityEligible ? NiuWheelDecoder.nxtHyperCompatibilityNotification(value) : nil)
        if let command,
           let rotation = NiuWheelDecoder.decode(command) {
            switch rotation {
            case .zoomIn: zoomInCount += 1
            case .zoomOut: zoomOutCount += 1
            }
            let field: String
            switch command.source {
            case .dashboardCAN: field = "CAN U16 05 00 38"
            case .nxtHyperV20Compatibility: field = NiuBLECL("NXT Hyper v20 兼容帧")
            default: field = NiuBLECL("普通 U16 10 00 7F")
            }
            append("\(timestamp) \(rotation.title) · 字段 \(field) · 值 \(command.appCommand) · 协议 GATT \(protocolLabel) · 总线 \(busLabel) · 通知 \(notificationState) · \(value.count) 字节", payload: value)
        } else {
            unknownCount += 1
            let bytes = [UInt8](value)
            let type = bytes.starts(with: [0x5a, 0xa5, 0, 8, 2])
                ? NiuBLECL("魔术轮候选帧（校验失败或未知值）") : NiuBLECL("未知通知")
            append("\(timestamp) 未知通知 · 类型 \(type) · 长度 \(value.count) 字节 · 协议 GATT \(protocolLabel) · 总线 \(busLabel) · 通知 \(notificationState)", payload: value)
        }
        postChange()
    }

    public func exportText() -> String {
        let snapshotCapturing = isCapturing
        let status = snapshotCapturing
            ? NiuBLECL("抓取中（截至点击导出的快照）")
            : NiuBLECL("已停止")
        var lines = [
            NiuBLECL("CarWithin 魔术轮抓取"),
            NiuBLECL("说明：仅在手动抓取期间记录真实蓝牙通知。本机测试按钮不计入。导出包含本次手动抓取的全部通知及完整原始字节（HEX），可能含敏感信息，请仅在私密环境查看和分享。"),
            NiuBLECL("状态：{1}", [String(describing: (status))]),
            NiuBLECL("连接状态：{1}", [String(describing: (liveStatusText))]),
            NiuBLECL("计数：放大 {1} · 缩小 {2} · 未知通知 {3}", [String(describing: (zoomInCount)), String(describing: (zoomOutCount)), String(describing: (unknownCount))]),
            NiuBLECL("条目（完整会话导出）："),
        ]
        var notificationCount = 0
        var totalBytes = 0
        if sessionRecords.isEmpty {
            lines.append(NiuBLECL("（暂无）"))
        } else {
            for record in sessionRecords {
                if let payload = record.payload {
                    notificationCount += 1
                    totalBytes += payload.count
                    lines.append(record.line + " · HEX: " + Self.hexText(payload))
                } else {
                    lines.append(record.line)
                }
            }
        }
        lines.append(NiuBLECL("EOF · 通知 {1} 条 · 原始字节 {2} 字节",
                              [String(notificationCount), String(totalBytes)]))
        return lines.joined(separator: "\n")
    }

    private static func hexText(_ data: Data) -> String {
        var result = ""
        result.reserveCapacity(max(0, data.count * 3 - 1))
        for (index, byte) in data.enumerated() {
            if index > 0 { result.append(" ") }
            result += hexTable[Int(byte)]
        }
        return result
    }

    private func append(_ line: String, payload: Data? = nil) {
        if entries.count >= capacity { entries.removeFirst() }
        entries.append(line)
        sessionRecords.append(SessionRecord(line: line, payload: payload.map { Data($0) }))
    }

    private func postChange() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }
}

/// Process-wide capture shared by manual BLE, diagnostics and Wi-Fi auxiliary sessions.
public enum NiuWheelCapture {
    public static let shared = NiuWheelCaptureRecorder()
}

public struct NiuWheelCounters: Equatable, Sendable {
    public var zoomInCommands = 0
    public var zoomOutCommands = 0
    public var ignoredCommands = 0
    public var rejectedWhileDisabled = 0
    public var rejectedWithoutSession = 0
    public var localTestDispatches = 0
    public var dispatchedDirections = 0

    public init() {}
}

/// Pure typed wheel router. It distinguishes "feature off", "no bound business
/// session" and "rotating"; it never fabricates presses and never writes GATT.
public final class NiuWheelRouter {
    public private(set) var settings: NiuWheelSettings
    public private(set) var isBusinessSessionBound = false
    public private(set) var counters = NiuWheelCounters()

    public init(settings: NiuWheelSettings = NiuWheelSettings()) {
        self.settings = settings
    }

    public func update(settings: NiuWheelSettings) {
        self.settings = settings
    }

    public func bindBusinessSession() {
        isBusinessSessionBound = true
    }

    public func unbindBusinessSession() {
        isBusinessSessionBound = false
    }

    public func handle(_ command: NiuWheelDecodedCommand) -> NiuWheelHandling {
        guard settings.enabled,
              (command.source != .nxtHyperV20Compatibility || settings.nxtHyperCompatibility) else {
            counters.rejectedWhileDisabled += 1
            return .disabled
        }
        guard let rotation = NiuWheelDecoder.decode(command) else {
            counters.ignoredCommands += 1
            return .ignoredNonRotation
        }
        guard isBusinessSessionBound else {
            counters.rejectedWithoutSession += 1
            return .noBusinessSession
        }
        switch rotation {
        case .zoomIn: counters.zoomInCommands += 1
        case .zoomOut: counters.zoomOutCommands += 1
        }
        counters.dispatchedDirections += 1
        return .rotated(direction: direction(for: rotation), source: .vehicle)
    }

    /// Manual local test: same direction mapping (including invert), but counted
    /// separately and never treated as a vehicle rotation.
    public func handleLocalTest(_ direction: NiuWheelDirection) -> NiuWheelHandling {
        counters.localTestDispatches += 1
        counters.dispatchedDirections += 1
        return .rotated(direction: settings.invert ? inverted(direction) : direction,
                        source: .localTest)
    }

    private func direction(for rotation: NiuWheelRotation) -> NiuWheelDirection {
        let base: NiuWheelDirection = rotation == .zoomIn ? .next : .previous
        return settings.invert ? inverted(base) : base
    }

    private func inverted(_ direction: NiuWheelDirection) -> NiuWheelDirection {
        direction == .next ? .previous : .next
    }
}

/// Pure policy shared by the live BLE notification decoder and the receiver
/// sink. A real rotation is dispatched only to the active owner/mode; stop,
/// background or a different owner immediately drops it.
public enum NiuBLEWheelSessionPolicy {
    public static func isNotificationBound(sourceIsDashboardField: Bool,
                                           dashboardSessionCurrent: Bool,
                                           navigationProviderLive: Bool,
                                           bluetoothImageSessionLive: Bool) -> Bool {
        if sourceIsDashboardField {
            return dashboardSessionCurrent || bluetoothImageSessionLive
        }
        return navigationProviderLive
    }

    public static func allowsDirectionDispatch(ownerMatches: Bool,
                                               running: Bool,
                                               waitingForNetwork: Bool,
                                               outputIsNIUOrBLE: Bool) -> Bool {
        ownerMatches && running && !waitingForNetwork && outputIsNIUOrBLE
    }
}

/// A JPEG prepared with the saved profile: bounded decode, center-crop fill and
/// adaptive quality. The bytes are exactly what the existing file sender transmits.
public struct NiuBLEPreparedNavigationImage: Equatable, Sendable {
    public let jpegData: Data
    public let width: Int
    public let height: Int
    /// Actual quality retained by the adaptive search (0 when caller-supplied).
    public let quality: Double
    public let searchIterations: Int
    /// Immutable inspection of the final encoded bytes against this image size.
    public let inspection: NiuBLEJPEGInspection
    /// Retry/advisory note from preparation; nil when no retry was needed.
    public let retryNote: String?

    public init(jpegData: Data,
                width: Int,
                height: Int,
                quality: Double = 0,
                searchIterations: Int = 0,
                retryNote: String? = nil) {
        self.jpegData = jpegData
        self.width = width
        self.height = height
        self.quality = quality
        self.searchIterations = searchIterations
        self.inspection = NiuBLEJPEGInspector.inspect(jpegData,
                                                      expectedWidth: width,
                                                      expectedHeight: height)
        self.retryNote = retryNote
    }

    public var byteCount: Int { jpegData.count }

    public var isValid: Bool {
        !jpegData.isEmpty
            && width >= NiuAdaptiveNavigationImageProfile.minimumSide
            && width <= NiuAdaptiveNavigationImageProfile.maximumSide
            && height >= NiuAdaptiveNavigationImageProfile.minimumSide
            && height <= NiuAdaptiveNavigationImageProfile.maximumSide
            && jpegData.first == 0xFF && jpegData.last == 0xD9
    }
}

public enum NiuBLEIntegrationReadiness: Equatable, Sendable {
    case ready(usableBytes: Int)
    case noAuthorizedSession
    case sessionNotReady
    case missingFileChecksumCapability
    case unsupportedProtocol(Int)
    case invalidWriteLimit(Int)
    case invalidBudget(mtu: Int, protocolVersion: Int)
    case invalidProfile

    public var usableBytes: Int? {
        if case .ready(let bytes) = self { return bytes }
        return nil
    }

    public var detail: String {
        switch self {
        case .ready(let bytes):
            return NiuBLECL("已授权通道就绪：每片有效载荷 {1} 字节（任务 MTU、GATT 写上限、帧上限与用户限制取最小）", [String(describing: (bytes))])
        case .noAuthorizedSession:
            return NiuBLECL("未接入已授权导航适配器：不会写入任何特征。")
        case .sessionNotReady:
            return NiuBLECL("已授权会话未就绪或已断开：停止发送。")
        case .missingFileChecksumCapability:
            return NiuBLECL("授权模块未提供 V3/V4 版本表能力：无法确定文件校验与目标，已阻止发送（不猜测）。")
        case .unsupportedProtocol(let version):
            return NiuBLECL("协议 {1} 不在自适应图片配置支持范围（10/20/21）。", [String(describing: (version))])
        case .invalidWriteLimit(let limit):
            return NiuBLECL("GATT 可写上限 {1} 非法，已拒绝发送。", [String(describing: (limit))])
        case .invalidBudget(let mtu, let version):
            return NiuBLECL("会话 MTU {1} 减去协议 {2} 开销后没有可用载荷，已拒绝发送。", [String(describing: (mtu)), String(describing: (version))])
        case .invalidProfile:
            return NiuBLECL("图片传输配置无效，已拒绝发送。")
        }
    }
}

public enum NiuBLEIntegrationError: Error, Equatable, CustomStringConvertible {
    case notReady(NiuBLEIntegrationReadiness)
    case busy
    case invalidImage
    case noActiveTransfer
    case rejectedAcknowledgement
    case projection(NiuBLEProjectionError)
    case compatibilityUnavailable(String)

    public var description: String {
        switch self {
        case .notReady(let readiness): return readiness.detail
        case .busy: return NiuBLECL("已有图片传输在进行")
        case .invalidImage: return NiuBLECL("准备好的导航图片无效")
        case .noActiveTransfer: return NiuBLECL("当前没有进行中的图片传输")
        case .rejectedAcknowledgement: return NiuBLECL("确认不属于当前会话或分组")
        case .projection(let error): return String(describing: error)
        case .compatibilityUnavailable(let reason): return reason
        }
    }
}

/// Structured reason a compatibility transfer failed. Only system-write
/// failures and explicit business rejections count as reliable transport
/// failures for the same-protocol automatic fallback; a completed transfer
/// without a business receipt is not a failure.
public enum NiuBLECompatibilityFailureKind: Equatable, Sendable {
    case systemWrite
    case explicitRejection
    case sessionEnded
    case frameOrProtocol
}

public struct NiuBLETransferResult: Equatable, Sendable {
    public let completed: Bool
    public let cancelled: Bool
    public let byteCount: Int
    public let chunkCount: Int
    public let payloadBudget: Int
    public let error: NiuBLEProjectionError?
    /// True only for the explicit NXT Play BLE20 compatibility scheduler.
    public let compatibility: Bool
    /// True only when a real matching business confirmation was accepted.
    public let businessConfirmed: Bool
    public let failureStage: String?
    public let compatibilityReason: String?
    public let compatibilityFailureKind: NiuBLECompatibilityFailureKind?

    public init(completed: Bool,
                cancelled: Bool = false,
                byteCount: Int,
                chunkCount: Int,
                payloadBudget: Int,
                error: NiuBLEProjectionError?,
                compatibility: Bool = false,
                businessConfirmed: Bool = false,
                failureStage: String? = nil,
                compatibilityReason: String? = nil,
                compatibilityFailureKind: NiuBLECompatibilityFailureKind? = nil) {
        self.completed = completed
        self.cancelled = cancelled
        self.byteCount = byteCount
        self.chunkCount = chunkCount
        self.payloadBudget = payloadBudget
        self.error = error
        self.compatibility = compatibility
        self.businessConfirmed = businessConfirmed
        self.failureStage = failureStage
        self.compatibilityReason = compatibilityReason
        self.compatibilityFailureKind = compatibilityFailureKind
    }
}

/// Visible stage of the authorized control handshake, sourced only from the
/// injected module. It is never inferred from a GATT write result.
public enum NiuBLEProjectionControlStage: Equatable, Sendable {
    case idle
    case awaitingStart
    case awaitingInfo
    case ready
    case invalidated

    public var label: String {
        switch self {
        case .idle: return NiuBLECL("控制空闲")
        case .awaitingStart: return NiuBLECL("等待传输开始确认")
        case .awaitingInfo: return NiuBLECL("等待图片信息确认")
        case .ready: return NiuBLECL("控制已确认，可发数据")
        case .invalidated: return NiuBLECL("控制已失效")
        }
    }
}

public enum NiuBLEProjectionTransferStage: String, Equatable, Sendable {
    case startQueued
    case startAccepted
    case infoAccepted
    case groupConfirmed
    case retransmitRequested
    case completed
    case failed
    case cancelled
    case staleReplyRejected
    case blocked
}

/// Bounded, non-sensitive stage record. It carries only counts, indices and
/// timings; a successful GATT write is never reported as an instrument display.
public struct NiuBLEProjectionTransferEvent: Equatable, Sendable {
    public let stage: NiuBLEProjectionTransferStage
    public let at: TimeInterval
    public let elapsed: TimeInterval
    public let byteCount: Int
    public let chunkCount: Int
    public let index: UInt16?
    public let missingCount: Int

    public init(stage: NiuBLEProjectionTransferStage,
                at: TimeInterval,
                elapsed: TimeInterval,
                byteCount: Int,
                chunkCount: Int,
                index: UInt16? = nil,
                missingCount: Int = 0) {
        self.stage = stage
        self.at = at
        self.elapsed = elapsed
        self.byteCount = byteCount
        self.chunkCount = chunkCount
        self.index = index
        self.missingCount = missingCount
    }
}

/// Counts actual requested retransmit chunks from the current transfer trace.
/// Missing chunks can arrive together in one group ACK, so summing missingCount is
/// required instead of counting retransmitRequested events or group confirmations.
public enum NiuBLEProjectionRetransmitCounter {
    public static func chunkCount(in trace: [NiuBLEProjectionTransferEvent]) -> Int {
        trace.reduce(0) { total, event in
            guard event.stage == .retransmitRequested else { return total }
            return total + max(0, event.missingCount)
        }
    }
}

/// Redacted per-stage diagnostics for one real image transfer. It reports only
/// stage names, elapsed milliseconds, chunk/group counts and retransmit counts.
public enum NiuBLEProjectionTransferDiagnostics {
    public static func summary(trace: [NiuBLEProjectionTransferEvent],
                               byteCount: Int = 0,
                               chunkCount: Int = 0) -> String {
        guard !trace.isEmpty else { return NiuBLECL("图片传输诊断：无阶段记录") }
        func ms(_ elapsed: TimeInterval) -> Int {
            max(0, Int((elapsed * 1000).rounded()))
        }
        var parts: [String] = []
        var confirmedGroups = 0
        var firstGroupMilliseconds: Int?
        var lastGroupMilliseconds: Int?
        var finalEvent: NiuBLEProjectionTransferEvent?
        for event in trace {
            switch event.stage {
            case .startQueued:
                parts.append("提交开始 \(ms(event.elapsed))ms")
            case .startAccepted:
                parts.append("开始确认 \(ms(event.elapsed))ms")
            case .infoAccepted:
                parts.append("图片信息确认 \(ms(event.elapsed))ms")
            case .groupConfirmed:
                confirmedGroups += 1
                if firstGroupMilliseconds == nil { firstGroupMilliseconds = ms(event.elapsed) }
                lastGroupMilliseconds = ms(event.elapsed)
            case .retransmitRequested:
                let index = event.index.map { String($0) } ?? "-"
                parts.append("重传请求 #\(index) 重发 \(event.missingCount) 片 @\(ms(event.elapsed))ms")
            case .completed:
                parts.append("全部确认 \(ms(event.elapsed))ms")
                finalEvent = event
            case .failed:
                parts.append("失败 @\(ms(event.elapsed))ms")
                finalEvent = event
            case .cancelled:
                parts.append("已取消 \(ms(event.elapsed))ms")
                finalEvent = event
            case .staleReplyRejected:
                let index = event.index.map { String($0) } ?? "-"
                parts.append("丢弃过期回执 #\(index) @\(ms(event.elapsed))ms")
            case .blocked:
                parts.append("已阻止 @\(ms(event.elapsed))ms")
                finalEvent = event
            }
        }
        if confirmedGroups > 0 {
            let first = firstGroupMilliseconds ?? 0
            let last = lastGroupMilliseconds ?? first
            parts.append("分片确认 \(confirmedGroups) 组（\(first)–\(last)ms）")
        }
        let retransmits = NiuBLEProjectionRetransmitCounter.chunkCount(in: trace)
        if retransmits > 0 {
            parts.append("重传共 \(retransmits) 片")
        }
        let bytes = max(byteCount, finalEvent?.byteCount ?? 0)
        let chunks = max(chunkCount, finalEvent?.chunkCount ?? 0)
        var line = NiuBLECL("图片传输诊断") + " · " + parts.joined(separator: " → ")
        if chunks > 0 || bytes > 0 {
            line += " · " + NiuBLECL("分片 {1} · 字节 {2}", [String(describing: (chunks)), String(describing: (bytes))])
        }
        if !trace.contains(where: { $0.stage == .completed }) {
            line += " · " + NiuBLECL("仪表画面未确认为已显示")
        }
        return line
    }
}

/// Narrowly typed in-process integration for an explicitly injected authorized
/// session. It owns the wheel router and one image transfer at a time, gates
/// readiness from the injected transport, and stops/cancels without touching a
/// radio itself. There is no default provider and no raw GATT write API.
public final class NiuBLEAuthorizedIntegration {
    public let wheelRouter: NiuWheelRouter

    private let transportProvider: () -> NiuBLEProjectionTransport?
    private let directionSink: (NiuWheelDirection) -> Void
    private var activeSender: NiuBLEProjectionSender?
    private var activeTransport: NiuBLEProjectionTransport?
    private var activeByteCount = 0
    private var begunAt: TimeInterval?
    private var compatibilitySession: NiuBLEPlayCompatSession?
    private var compatibilityTransportID: ObjectIdentifier?
    private var compatibilityProviderID: ObjectIdentifier?
    private var compatibilityPhotoRunning = false
    private var compatibilityModel: NiuPhotoModel?
    private var compatibilityTiming: NiuBLECompatibilityTiming?
    public private(set) var compatibilityTransferChunkCount = 0
    public private(set) var compatibilityTransferPayloadBudget = 0
    public private(set) var lastControlStage: NiuBLEProjectionControlStage = .idle
    /// Local route state source for real NIU navigation prompt fields (protocol 20/21).
    var navigationPromptProvider: (() -> NiuBLENavigationPrompt?)?
    private var navigationPromptWasActive = false
    private static let maximumTraceEvents = 256

    public private(set) var lastResult: NiuBLETransferResult?
    /// Optional live authorization/connection check supplied by the controller.
    /// When present, compatibility scheduling and overlay cleanup stop if it fails.
    var authorizationValidator: (() -> Bool)?
    /// Structured evidence from the most recent standard transfer. Nil until a
    /// standard sender settles; cleared at the start of each new transfer and
    /// for compatibility transfers/manual cancellation.
    private(set) var lastReceiptTimeoutEvidence: NiuBLEReceiptTimeoutEvidence?
    /// Bounded stage/confirmation/rejection history for the current transfer.
    public private(set) var trace: [NiuBLEProjectionTransferEvent] = []

    public init(wheelRouter: NiuWheelRouter = NiuWheelRouter(),
                transportProvider: @escaping () -> NiuBLEProjectionTransport? = { nil },
                directionSink: @escaping (NiuWheelDirection) -> Void = { _ in }) {
        self.wheelRouter = wheelRouter
        self.transportProvider = transportProvider
        self.directionSink = directionSink
    }

    public var isTransferActive: Bool {
        compatibilityPhotoRunning || (activeSender?.isActive ?? false)
    }

    public var isCompatibilityTransferActive: Bool { compatibilityPhotoRunning }
    public var isCompatibilityTimelineActive: Bool { compatibilitySession?.isTimelineActive ?? false }
    public var compatibilityStage: String { compatibilitySession?.currentStage ?? NiuBLECL("空闲") }

    public var activeSenderState: NiuBLEProjectionSenderState? { activeSender?.state }

    public func receiveCompatibilityNotification(_ data: Data) -> Bool {
        guard let session = compatibilitySession else { return false }
        let handled = session.receiveNotification(data)
        if !session.isTimelineActive && !session.hasActivePhoto && !compatibilityPhotoRunning {
            compatibilitySession = nil
            compatibilityTransportID = nil
            compatibilityProviderID = nil
            compatibilityModel = nil
            compatibilityTiming = nil
        }
        return handled
    }

    public func endCompatibilitySession() {
        endCompatibilitySession(reason: NiuBLECL("投屏会话结束"))
    }

    public func endCompatibilitySession(reason: String) {
        guard compatibilitySession != nil || compatibilityPhotoRunning else { return }
        compatibilitySession?.endTimeline(reason: reason)
        compatibilitySession = nil
        compatibilityTransportID = nil
        compatibilityProviderID = nil
        compatibilityModel = nil
        compatibilityTiming = nil
        compatibilityPhotoRunning = false
    }

    public func setBusinessSessionBound(_ bound: Bool) {
        if bound {
            wheelRouter.bindBusinessSession()
        } else {
            wheelRouter.unbindBusinessSession()
        }
    }

    @discardableResult
    public func handleDecodedWheelCommand(source: NiuWheelProtocol,
                                          appCommand: Int) -> NiuWheelHandling {
        deliver(wheelRouter.handle(NiuWheelDecodedCommand(source: source, appCommand: appCommand)))
    }

    @discardableResult
    public func handleLocalWheelTest(_ direction: NiuWheelDirection) -> NiuWheelHandling {
        deliver(wheelRouter.handleLocalTest(direction))
    }

    public static func readiness(profile: NiuAdaptiveNavigationImageProfile,
                                 transport: NiuBLEProjectionTransport?,
                                 fileChecksumPolicy: NiuBLEFileChecksumPolicy? = nil) -> NiuBLEIntegrationReadiness {
        guard let transport else { return .noAuthorizedSession }
        guard transport.isConnected else { return .sessionNotReady }
        guard fileChecksumPolicy != nil else { return .missingFileChecksumCapability }
        guard profile.isValid else { return .invalidProfile }
        guard NiuAdaptiveNavigationImageProfile.supportedProtocolVersions.contains(transport.protocolVersion) else {
            return .unsupportedProtocol(transport.protocolVersion)
        }
        let observed = (transport as? NiuBLEProjectionWriteCapacitySource)?.observedMaximumWriteLength ?? 0
        guard observed >= 0 else { return .invalidWriteLimit(observed) }
        if (transport as? NiuBLEProjectionNavigationTransport)?.usesWindChannel == true {
            let limit = NiuWindPhotoChannel.payloadLimit(mtu: transport.mtu, observed: observed,
                                                         userLimit: profile.userPayloadLimit,
                                                         protocolVersion: transport.protocolVersion)
            guard limit > 0 else { return .invalidBudget(mtu: transport.mtu, protocolVersion: transport.protocolVersion) }
            return .ready(usableBytes: limit)
        }
        guard let usable = profile.usableBytes(mtuSize: (transport as? NiuBLENavigationTaskLimits)?.navigationTaskMTU ?? transport.mtu,
                                               protocolVersion: transport.protocolVersion,
                                               gattWriteLimit: observed) else {
            return .invalidBudget(mtu: transport.mtu, protocolVersion: transport.protocolVersion)
        }
        return .ready(usableBytes: usable)
    }

    public func imageReadiness(_ profile: NiuAdaptiveNavigationImageProfile,
                               fileChecksumPolicy: NiuBLEFileChecksumPolicy? = nil) -> NiuBLEIntegrationReadiness {
        Self.readiness(profile: profile,
                       transport: transportProvider(),
                       fileChecksumPolicy: fileChecksumPolicy)
    }

    public func sendImage(_ image: NiuBLEPreparedNavigationImage,
                          profile: NiuAdaptiveNavigationImageProfile,
                          acknowledgementTimeout: TimeInterval = 5,
                          requireCompatibleHeader: Bool = false,
                          fileChecksumPolicy: NiuBLEFileChecksumPolicy? = nil,
                          now: TimeInterval) throws {
        try sendImage(image,
                      profile: profile,
                      acknowledgementTimeout: acknowledgementTimeout,
                      requireCompatibleHeader: requireCompatibleHeader,
                      fileChecksumPolicy: fileChecksumPolicy,
                      now: now,
                      photoModel: nil,
                      persistentCompatibilitySession: false,
                      compatibilityIntervalProvider: nil)
    }

    func sendImage(_ image: NiuBLEPreparedNavigationImage,
                   profile: NiuAdaptiveNavigationImageProfile,
                   acknowledgementTimeout: TimeInterval,
                   requireCompatibleHeader: Bool,
                   fileChecksumPolicy: NiuBLEFileChecksumPolicy?,
                   now: TimeInterval,
                   photoModel: NiuPhotoModel?,
                   persistentCompatibilitySession: Bool,
                   compatibilityIntervalProvider: ((Int) -> Int)?,
                   transportProfile: NiuBLETransportProfile? = nil,
                   transportStrategy: NiuBLETransportStrategy? = nil) throws {
        guard activeSender == nil, !compatibilityPhotoRunning else { throw NiuBLEIntegrationError.busy }
        trace.removeAll(keepingCapacity: true)
        lastReceiptTimeoutEvidence = nil
        begunAt = now
        lastControlStage = .idle
        let explicitStrategy: NiuBLETransportStrategy?
        if let transportStrategy {
            explicitStrategy = transportStrategy
        } else if transportProfile != nil {
            explicitStrategy = .standard
        } else {
            explicitStrategy = nil
        }
        guard image.isValid, image.width == profile.width, image.height == profile.height,
              image.byteCount <= profile.maximumFileBytes else {
            recordBlocked(at: now)
            throw NiuBLEIntegrationError.invalidImage
        }
        if requireCompatibleHeader, !image.inspection.isCompatible
            || image.inspection.width != profile.width || image.inspection.height != profile.height
            || !image.jpegData.suffix(2).elementsEqual([0xff, 0xd9]) {
            recordBlocked(at: now)
            throw NiuBLEIntegrationError.invalidImage
        }
        guard let transport = transportProvider() else {
            recordBlocked(at: now)
            throw NiuBLEIntegrationError.notReady(.noAuthorizedSession)
        }
        var effectiveProfileSettings = transportProfile
        if explicitStrategy == .compatible {
            if effectiveProfileSettings == nil,
               NiuBLETransportProfile.supportedProtocolVersions.contains(transport.protocolVersion) {
                effectiveProfileSettings = NiuBLETransportProfile(protocolVersion: transport.protocolVersion)
            }
            guard let settings = effectiveProfileSettings,
                  settings.protocolVersion == transport.protocolVersion,
                  settings.isValid else {
                recordBlocked(at: now)
                throw NiuBLEIntegrationError.compatibilityUnavailable(
                    NiuBLECL("兼容模式配置缺失或无效，未发送图片。"))
            }
        } else if let settings = effectiveProfileSettings,
                  settings.protocolVersion != transport.protocolVersion || !settings.isValid {
            recordBlocked(at: now)
            throw NiuBLEIntegrationError.compatibilityUnavailable(
                NiuBLECL("投屏配置与当前实连协议不匹配，未发送图片。"))
        }
        if explicitStrategy == .compatible,
           let settings = effectiveProfileSettings,
           image.byteCount > settings.compatibilityMaximumJPEGBytes {
            recordBlocked(at: now)
            throw NiuBLEIntegrationError.invalidImage
        }
        let readiness = Self.readiness(profile: profile,
                                       transport: transport,
                                       fileChecksumPolicy: fileChecksumPolicy)
        guard case .ready(let usable) = readiness else {
            recordBlocked(at: now)
            throw NiuBLEIntegrationError.notReady(readiness)
        }
        let legacyPlayCompatibility = explicitStrategy == nil
            && NiuBLEPlayCompatSchedule.supports(model: photoModel,
                                                 protocolVersion: transport.protocolVersion)
        let compatibilityRequested = explicitStrategy == .compatible || legacyPlayCompatibility
        if !compatibilityRequested, compatibilitySession != nil {
            endCompatibilitySession(reason: NiuBLECL("车型或协议切换"))
        }
        if compatibilityRequested {
            if try beginCompatibilityImageIfEligible(
                image: image,
                profile: profile,
                usable: usable,
                transport: transport,
                fileChecksumPolicy: fileChecksumPolicy,
                photoModel: photoModel,
                persistent: persistentCompatibilitySession,
                intervalProvider: compatibilityIntervalProvider,
                now: now,
                explicitStrategy: explicitStrategy,
                settingsProfile: effectiveProfileSettings
            ) {
                return
            }
        }
        var configuration = profile.configuration(usable: usable, acknowledgementTimeout: acknowledgementTimeout,
                                                  fileChecksumPolicy: fileChecksumPolicy)
        if transportProfile != nil {
            configuration.usesExactAcknowledgementTimeout = true
        }
        let sender: NiuBLEProjectionSender
        do {
            sender = try NiuBLEProjectionSender(transport: transport, configuration: configuration)
            sender.v21SlowPacing = NiuBLEV21SlowSchedule.supports(model: photoModel,
                                                                   protocolVersion: transport.protocolVersion)
            try sender.begin(fileData: image.jpegData,
                             width: UInt16(image.width),
                             height: UInt16(image.height),
                             speedKmh: nil,
                             now: now)
        } catch let error as NiuBLEProjectionError {
            recordBlocked(at: now)
            throw NiuBLEIntegrationError.projection(error)
        }
        activeSender = sender
        activeTransport = transport
        activeByteCount = image.byteCount
        lastResult = nil
        appendTrace(.startQueued, at: now)
        refreshControlStage(at: now)
    }

    /// Builds and submits one Play-only BLE20 compatibility photo. Returns false so
    /// all other models/protocols keep the existing sender path unchanged.
    private func beginCompatibilityImageIfEligible(
        image: NiuBLEPreparedNavigationImage,
        profile: NiuAdaptiveNavigationImageProfile,
        usable: Int,
        transport: NiuBLEProjectionTransport,
        fileChecksumPolicy: NiuBLEFileChecksumPolicy?,
        photoModel: NiuPhotoModel?,
        persistent: Bool,
        intervalProvider: ((Int) -> Int)?,
        now: TimeInterval,
        explicitStrategy: NiuBLETransportStrategy?,
        settingsProfile: NiuBLETransportProfile?
    ) throws -> Bool {
        let explicitCompatibility = explicitStrategy == .compatible
        let liveProtocol = transport.protocolVersion
        func unavailable(_ message: String) -> NiuBLEIntegrationError {
            recordBlocked(at: now)
            return NiuBLEIntegrationError.compatibilityUnavailable(message)
        }
        guard NiuBLETransportProfile.supportedProtocolVersions.contains(liveProtocol),
              let navTransport = transport as? NiuBLEProjectionNavigationTransport,
              let provider = navTransport.compatibilityProvider,
              provider.isReady,
              let policy = fileChecksumPolicy,
              policy.target == provider.navigationTargetID,
              let checksum = policy.value(for: image.jpegData, protocolVersion: liveProtocol),
              image.byteCount > 0 else {
            if explicitCompatibility {
                throw unavailable(NiuBLECL("兼容模式通道未就绪或缺少已授权校验信息，未发送图片。"))
            }
            return false
        }
        var timing: NiuBLECompatibilityTiming
        if let settingsProfile,
           settingsProfile.protocolVersion == liveProtocol,
           settingsProfile.isValid,
           let built = NiuBLECompatibilityTiming.make(profile: settingsProfile,
                                                       model: photoModel ?? .wind,
                                                       liveProtocolVersion: liveProtocol) {
            timing = built
            if explicitCompatibility,
               image.byteCount > settingsProfile.compatibilityMaximumJPEGBytes {
                throw unavailable(NiuBLECL("图片超过兼容模式 JPEG 上限，未发送。"))
            }
        } else if NiuBLEPlayCompatSchedule.supports(model: photoModel,
                                                    protocolVersion: liveProtocol) {
            timing = .play20
        } else if explicitCompatibility {
            throw unavailable(NiuBLECL("兼容模式配置缺失或与实连协议不匹配，未发送图片。"))
        } else {
            return false
        }
        let navigationPromptEnabled = NiuBLENavigationPromptSettings.isEnabled()
        if navigationPromptEnabled {
            timing = timing.withNavigationPromptScheduling()
        }
        let payloadCap = liveProtocol == 21
            ? NiuAdaptiveNavigationImageProfile.v21MaximumPayload
            : NiuBLEProjectionFraming.legacyJPEGPayloadCap
        let payloadBudget = min(usable, payloadCap)
        guard payloadBudget > 0 else {
            if explicitCompatibility {
                throw unavailable(NiuBLECL("当前 MTU 或写入上限不足以兼容发送，未发送图片。"))
            }
            return false
        }
        let chunkCount = NiuBLEProjectionFraming.chunkCount(byteLength: image.byteCount,
                                                            payloadBudget: payloadBudget)
        guard chunkCount > 0, chunkCount <= Int(UInt16.max) else {
            recordBlocked(at: now)
            throw NiuBLEIntegrationError.projection(.tooManyChunks(chunkCount))
        }
        let startFrame: Data
        let infoFrame: Data
        var chunkFrames: [Data] = []
        chunkFrames.reserveCapacity(chunkCount)
        do {
            if liveProtocol == 21 {
                guard let start = NiuBLEImageFrame.start(version: 21,
                                                         target: provider.navigationTargetID,
                                                         chunkCount: chunkCount,
                                                         fileChecksum: checksum),
                      let info = NiuBLEImageFrame.info(version: 21,
                                                       target: provider.navigationTargetID,
                                                       width: image.width,
                                                       height: image.height,
                                                       jpegLength: image.byteCount),
                      start.count <= NiuBLEImageFrame.maximumFrameBytes,
                      info.count <= NiuBLEImageFrame.maximumFrameBytes else {
                    recordBlocked(at: now)
                    throw NiuBLEIntegrationError.projection(.invalidMetadata)
                }
                startFrame = start
                infoFrame = info
            } else {
                guard let start = try provider.compatibilityStartFrame(chunkCount: chunkCount,
                                                                       checksumValue: checksum),
                      let info = try provider.compatibilityInfoFrame(width: image.width,
                                                                     height: image.height,
                                                                     byteLength: image.byteCount),
                      start.count == 20, info.count == 20 else {
                    recordBlocked(at: now)
                    throw NiuBLEIntegrationError.projection(.invalidMetadata)
                }
                startFrame = start
                infoFrame = info
            }
        } catch let error as NiuBLEProjectionError {
            recordBlocked(at: now)
            throw NiuBLEIntegrationError.projection(error)
        } catch {
            recordBlocked(at: now)
            throw NiuBLEIntegrationError.projection(.invalidMetadata)
        }
        let bytes = [UInt8](image.jpegData)
        for index in 0..<chunkCount {
            let lower = index * payloadBudget
            let upper = min(lower + payloadBudget, bytes.count)
            guard lower < upper else {
                recordBlocked(at: now)
                throw NiuBLEIntegrationError.projection(.invalidMetadata)
            }
            let payload = Data(bytes[lower..<upper])
            let frame: Data?
            if liveProtocol == 21 {
                frame = NiuBLEImageFrame.chunk(version: 21,
                                               target: provider.navigationTargetID,
                                               index: index,
                                               retransmit: false,
                                               payload: payload)
            } else {
                frame = provider.compatibilityChunkFrame(index: index, payload: payload)
            }
            guard let frame,
                  frame.count <= NiuBLEImageFrame.maximumFrameBytes,
                  liveProtocol == 21 ? frame.first == 0x5A : frame.first == 0x04 else {
                recordBlocked(at: now)
                throw NiuBLEIntegrationError.projection(.invalidMetadata)
            }
            chunkFrames.append(frame)
        }
        let fallbackMinimum = NiuPhotoField.interval.read(for: photoModel ?? .play)
        let userInterval = intervalProvider?(chunkCount)
            ?? NiuPhotoField.delayMilliseconds(chunks: chunkCount,
                                               minimum: fallbackMinimum,
                                               adaptive: false)
        let transportID = ObjectIdentifier(navTransport)
        let providerID = ObjectIdentifier(provider)
        let session: NiuBLEPlayCompatSession
        if let existing = compatibilitySession,
           existing.isTimelineActive,
           compatibilityTransportID == transportID,
           compatibilityProviderID == providerID,
           compatibilityTiming == timing {
            session = existing
        } else {
            compatibilitySession?.endTimeline(reason: NiuBLECL("兼容会话替换"))
            let codec = NiuBLEPlayCompatCodec(
                isReady: { [weak provider, weak navTransport, weak self] in
                    guard let provider, let navTransport else { return false }
                    if let validate = self?.authorizationValidator, !validate() { return false }
                    return provider.isReady && navTransport.isConnected &&
                        navTransport.protocolVersion == liveProtocol
                },
                protectedFrame: { [weak provider] header, plaintext in
                    guard let provider else { return nil }
                    return try provider.compatibilityProtectedFrame(header: header,
                                                                    plaintext: plaintext)
                },
                startFrame: { [weak provider] chunks, checksumValue in
                    guard let provider else { return nil }
                    return try provider.compatibilityStartFrame(chunkCount: chunks,
                                                                checksumValue: checksumValue)
                },
                infoFrame: { [weak provider] width, height, length in
                    guard let provider else { return nil }
                    return try provider.compatibilityInfoFrame(width: width,
                                                               height: height,
                                                               byteLength: length)
                },
                chunkFrame: { [weak provider] index, payload in
                    provider?.compatibilityChunkFrame(index: index, payload: payload)
                },
                rejectionReason: { [weak provider] data in
                    provider?.compatibilityRejectionReason(data)
                },
                chunkAcknowledgement: { [weak provider] data, groupSize, chunks in
                    provider?.compatibilityChunkAcknowledgement(data,
                                                               groupSize: groupSize,
                                                               chunkCount: chunks)
                },
                overlayAllowed: { [weak provider, weak self] in
                    guard let provider, provider.isReady else { return false }
                    if let validate = self?.authorizationValidator, !validate() { return false }
                    if timing.overlayRequiresConfirmedV21Entry {
                        return provider.isV21PhotoNavigationEntryConfirmed
                    }
                    return true
                }
            )
            let created = NiuBLEPlayCompatSession(
                codec: codec,
                sendFrame: { [weak navTransport] frame, completion in
                    guard let navTransport else {
                        completion(.failure(NiuBLEProjectionNavigationTransportError.closed))
                        return
                    }
                    do {
                        try navTransport.sendCompatibilityFrame(frame, completion: completion)
                    } catch {
                        completion(.failure(error))
                    }
                },
                cancelWrites: { [weak navTransport] in
                    navTransport?.cancelCompatibilityFrames()
                },
                writeTimeout: max(0.2, TimeInterval(timing.writeTimeoutMilliseconds) / 1000)
            )
            compatibilitySession = created
            compatibilityTransportID = transportID
            compatibilityProviderID = providerID
            compatibilityTiming = timing
            session = created
        }
        let overlayProvider: ((Int, Int) -> [Data]?)?
        if navigationPromptEnabled {
            overlayProvider = { [weak self, weak provider, weak navTransport] hour, minute in
                guard let self, let provider, provider.isReady,
                      let navTransport, navTransport.isConnected else { return nil }
                if let prompt = self.navigationPromptProvider?() {
                    self.navigationPromptWasActive = true
                    if liveProtocol == 21 {
                        return NiuBLENavigationPromptCodec.frames21(prompt, mtu: navTransport.mtu)
                    }
                    return try? NiuBLENavigationPromptCodec.frames20(prompt) { header, block in
                        try provider.compatibilityProtectedFrame(header: header, plaintext: block)
                    }
                }
                if self.navigationPromptWasActive {
                    self.navigationPromptWasActive = false
                    return try? NiuBLENavigationPromptCodec.cleanupFrames(
                        protocolVersion: liveProtocol, hour: hour, minute: minute
                    ) { header, block in
                        try provider.compatibilityProtectedFrame(header: header, plaintext: block)
                    }
                }
                return nil
            }
        } else if liveProtocol == 21 && timing.overlayCleanupEnabled {
            overlayProvider = { hour, minute in NiuBLECompatOverlay21.frames(hour: hour, minute: minute) }
        } else {
            overlayProvider = nil
        }
        let plan = NiuBLEPlayCompatPlan(
            byteCount: image.byteCount,
            chunkCount: chunkCount,
            payloadBudget: payloadBudget,
            ackGroupSize: profile.chunkGroupSize,
            startFrame: startFrame,
            infoFrame: infoFrame,
            chunkFrames: chunkFrames,
            userIntervalMilliseconds: userInterval,
            persistent: persistent,
            timing: timing,
            overlayFramesProvider: overlayProvider
        )
        compatibilityModel = photoModel
        compatibilityPhotoRunning = true
        compatibilityTransferChunkCount = chunkCount
        compatibilityTransferPayloadBudget = payloadBudget
        activeTransport = transport
        activeByteCount = image.byteCount
        lastResult = nil
        appendTrace(.startQueued, at: now)
        do {
            try session.submit(plan: plan) { [weak self] outcome in
                self?.finishCompatibilityPhoto(outcome)
            }
        } catch let error as NiuBLEProjectionError {
            compatibilityPhotoRunning = false
            recordBlocked(at: now)
            if compatibilitySession === session { compatibilitySession = nil }
            compatibilityTransportID = nil
            compatibilityProviderID = nil
            compatibilityModel = nil
            compatibilityTiming = nil
            throw NiuBLEIntegrationError.projection(error)
        } catch {
            compatibilityPhotoRunning = false
            recordBlocked(at: now)
            if compatibilitySession === session { compatibilitySession = nil }
            compatibilityTransportID = nil
            compatibilityProviderID = nil
            compatibilityModel = nil
            compatibilityTiming = nil
            throw NiuBLEIntegrationError.projection(.invalidMetadata)
        }
        return true
    }

    private func finishCompatibilityPhoto(_ outcome: NiuBLEPlayCompatOutcome) {
        compatibilityPhotoRunning = false
        lastReceiptTimeoutEvidence = nil
        let now = ProcessInfo.processInfo.systemUptime
        let error: NiuBLEProjectionError?
        if outcome.completed || outcome.cancelled {
            error = nil
        } else if outcome.reason?.contains("超时") == true ||
                    outcome.reason?.localizedCaseInsensitiveContains("timeout") == true ||
                    outcome.reason?.localizedCaseInsensitiveContains("timed out") == true {
            error = .acknowledgementTimeout(attempts: 1)
        } else {
            error = .transportFailure
        }
        lastResult = NiuBLETransferResult(
            completed: outcome.completed,
            cancelled: outcome.cancelled,
            byteCount: outcome.byteCount,
            chunkCount: outcome.chunkCount,
            payloadBudget: outcome.payloadBudget,
            error: error,
            compatibility: true,
            businessConfirmed: outcome.businessConfirmed,
            failureStage: outcome.stage,
            compatibilityReason: outcome.reason,
            compatibilityFailureKind: outcome.failureKind
        )
        if outcome.completed {
            appendTrace(.completed, at: now)
        } else if outcome.cancelled {
            appendTrace(.cancelled, at: now)
        } else {
            appendTrace(.failed, at: now)
        }
        if compatibilitySession?.isTimelineActive != true {
            compatibilitySession = nil
            compatibilityTransportID = nil
            compatibilityProviderID = nil
            compatibilityModel = nil
            compatibilityTiming = nil
        }
        begunAt = nil
    }

    public func receive(_ acknowledgement: NiuBLEProjectionAcknowledgement,
                        now: TimeInterval) throws {
        guard let sender = activeSender, let transport = activeTransport else {
            throw NiuBLEIntegrationError.noActiveTransfer
        }
        guard NiuBLEProjectionAckGate.accepts(
            acknowledgement,
            sessionToken: transport.sessionToken,
            chunkCount: sender.lastTransferDescriptor?.chunkCount ?? 0
        ) else {
            appendTrace(.staleReplyRejected, at: now, index: acknowledgement.confirmedThroughIndex)
            throw NiuBLEIntegrationError.rejectedAcknowledgement
        }
        // A v21 reply may be well-formed but belong to an earlier group.
        // Drop it before the sender clock or the confirmation trace advances.
        if transport.protocolVersion == 21,
           case .awaitingAcknowledgement(let expected, _) = sender.state,
           acknowledgement.confirmedThroughIndex != expected || sender.isSelectiveRetryActive {
            appendTrace(.staleReplyRejected, at: now, index: acknowledgement.confirmedThroughIndex)
            throw NiuBLEIntegrationError.rejectedAcknowledgement
        }
        let selectiveRetryWasActive = sender.isSelectiveRetryActive
        do {
            try sender.receive(acknowledgement, now: now)
        } catch let error as NiuBLEProjectionError {
            finishIfDone(sender, at: now, error: error)
            throw NiuBLEIntegrationError.projection(error)
        }
        // While a selective 05 retry is active, duplicate/late 04 group ACKs
        // are ignored by the sender and must not inflate the transfer trace.
        guard !selectiveRetryWasActive else { return }
        if !acknowledgement.missingIndices.isEmpty {
            appendTrace(.retransmitRequested,
                        at: now,
                        index: acknowledgement.confirmedThroughIndex,
                        missingCount: acknowledgement.missingIndices.count)
        } else {
            appendTrace(.groupConfirmed,
                        at: now,
                        index: acknowledgement.confirmedThroughIndex)
        }
        refreshControlStage(at: now)
        finishIfDone(sender, at: now, error: nil)
    }

    public func receiveChunkAcknowledgement(_ acknowledgement: NiuBLEProjectionChunkAcknowledgement,
                                            now: TimeInterval) throws {
        guard let sender = activeSender, let transport = activeTransport else {
            throw NiuBLEIntegrationError.noActiveTransfer
        }
        guard NiuBLEProjectionAckGate.accepts(
            acknowledgement,
            sessionToken: transport.sessionToken,
            chunkCount: sender.lastTransferDescriptor?.chunkCount ?? 0
        ) else {
            appendTrace(.staleReplyRejected, at: now, index: acknowledgement.index)
            throw NiuBLEIntegrationError.rejectedAcknowledgement
        }
        // Only the currently outstanding command-05 chunk may advance. A
        // late/duplicate chunk reply is ignored without adding trace noise.
        guard let outstandingIndex = sender.awaitingSelectiveRetryIndex,
              outstandingIndex == acknowledgement.index else { return }
        do {
            try sender.receiveChunkAcknowledgement(acknowledgement, now: now)
        } catch let error as NiuBLEProjectionError {
            finishIfDone(sender, at: now, error: error)
            throw NiuBLEIntegrationError.projection(error)
        }
        // An early business reply is buffered until its link write completes;
        // record the confirmation only once the sender actually advances.
        if sender.isActive, sender.awaitingSelectiveRetryIndex == outstandingIndex {
            return
        }
        appendTrace(.groupConfirmed, at: now, index: acknowledgement.index)
        finishIfDone(sender, at: now, error: nil)
    }

    public func tick(now: TimeInterval) -> NiuBLEProjectionSenderState? {
        if compatibilityPhotoRunning {
            compatibilitySession?.pump()
            return nil
        }
        guard let sender = activeSender else { return nil }
        refreshControlStage(at: now)
        let before: (expected: UInt16, attempt: Int)?
        if case .awaitingAcknowledgement(let expected, let attempt) = sender.state {
            before = (expected, attempt)
        } else {
            before = nil
        }
        let state = sender.tick(now: now)
        // A timeout may resend the whole current group. Count those resent
        // chunks as retransmits too, not only selective missing-index replies.
        if let before,
           case .awaitingAcknowledgement(let expected, let attempt) = state,
           expected == before.expected, attempt > before.attempt {
            let groupStart = sender.confirmedThroughIndex.map { Int($0) + 1 } ?? 0
            let resent = max(0, Int(expected) - groupStart + 1) * (attempt - before.attempt)
            if resent > 0 {
                appendTrace(.retransmitRequested, at: now,
                            index: expected, missingCount: resent)
            }
        }
        finishIfDone(sender, at: now, error: nil)
        return state
    }

    public func stop() {
        lastReceiptTimeoutEvidence = nil
        if compatibilitySession != nil || compatibilityPhotoRunning {
            compatibilitySession?.stop(reason: NiuBLECL("已取消"))
            compatibilitySession = nil
            compatibilityTransportID = nil
            compatibilityProviderID = nil
            compatibilityModel = nil
            compatibilityTiming = nil
            compatibilityPhotoRunning = false
            if activeSender == nil { return }
        }
        guard let sender = activeSender else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let descriptor = sender.lastTransferDescriptor
        appendTrace(.cancelled, at: now)
        lastResult = NiuBLETransferResult(completed: false,
                                          cancelled: true,
                                          byteCount: activeByteCount,
                                          chunkCount: Int(descriptor?.chunkCount ?? 0),
                                          payloadBudget: descriptor?.payloadBudget ?? 0,
                                          error: nil)
        sender.cancel()
        clearActiveTransfer()
    }

    /// Records actual control confirmation stages as soon as a notification is
    /// observed, so timing diagnostics come from the reply arrival, not from a
    /// later UI poll. Only stages supplied by the injected gate are recorded.
    public func recordControlStage(at now: TimeInterval) {
        guard activeSender != nil else { return }
        refreshControlStage(at: now)
    }

    private func deliver(_ handling: NiuWheelHandling) -> NiuWheelHandling {
        if case .rotated(let direction, _) = handling {
            directionSink(direction)
        }
        return handling
    }

    private func finishIfDone(_ sender: NiuBLEProjectionSender,
                              at now: TimeInterval,
                              error: NiuBLEProjectionError?) {
        guard sender === activeSender, !sender.isActive else { return }
        let knownError: NiuBLEProjectionError?
        if let error {
            knownError = error
        } else if case .failed(let failure) = sender.state {
            knownError = failure
        } else if sender.state == .completed {
            knownError = nil
        } else {
            knownError = .disconnected
        }
        lastReceiptTimeoutEvidence = sender.receiptTimeoutEvidence
        appendTrace(knownError == nil ? .completed : .failed, at: now)
        lastResult = NiuBLETransferResult(
            completed: knownError == nil,
            byteCount: activeByteCount,
            chunkCount: Int(sender.lastTransferDescriptor?.chunkCount ?? 0),
            payloadBudget: sender.lastTransferDescriptor?.payloadBudget ?? 0,
            error: knownError
        )
        clearActiveTransfer()
    }

    private func clearActiveTransfer() {
        activeSender = nil
        activeTransport = nil
        activeByteCount = 0
        begunAt = nil
    }

    private func recordBlocked(at now: TimeInterval) {
        appendTrace(.blocked, at: now)
    }

    /// Records the two authorized control confirmations as they actually occur.
    /// The stage comes from the injected module gate, never from a successful
    /// GATT write or from the handshake result.
    private func refreshControlStage(at now: TimeInterval) {
        guard let source = activeTransport as? NiuBLEProjectionControlStageSource else { return }
        let stage = source.controlStage
        guard stage != lastControlStage else { return }
        lastControlStage = stage
        switch stage {
        case .awaitingInfo:
            appendTrace(.startAccepted, at: now)
        case .ready:
            appendTrace(.infoAccepted, at: now)
        case .idle, .awaitingStart, .invalidated:
            break
        }
    }

    private func appendTrace(_ stage: NiuBLEProjectionTransferStage,
                             at now: TimeInterval,
                             index: UInt16? = nil,
                             missingCount: Int = 0) {
        let start = begunAt ?? now
        let descriptor = activeSender?.lastTransferDescriptor
        let event = NiuBLEProjectionTransferEvent(
            stage: stage,
            at: now,
            elapsed: max(0, now - start),
            byteCount: activeByteCount > 0 ? activeByteCount : Int(descriptor?.metadata.byteLength ?? 0),
            chunkCount: Int(descriptor?.chunkCount ?? 0),
            index: index,
            missingCount: missingCount
        )
        trace.append(event)
        if trace.count > Self.maximumTraceEvents {
            trace.removeFirst(trace.count - Self.maximumTraceEvents)
        }
    }
}

/// NIU navigation field families. Values are semantic fields only; no raw
/// command or packet is built here.
public enum NiuNavigationFamily: String, CaseIterable, Equatable, Sendable {
    case dbPngV3 = "DB_PNG_V3"
    case dbKPngV3 = "DB_K_PNG_V3"
    case ecuPngV4 = "ECU_PNG_V4"

    public var title: String { rawValue }

    public var fieldPrefix: String {
        switch self {
        case .dbPngV3: return "db_navigation_"
        case .dbKPngV3: return "db_k_navigation_"
        case .ecuPngV4: return "ecu_db_navigation_"
        }
    }

    /// K keeps the V3 rate/name keys; V4 keeps the unprefixed name.
    public var rateField: String {
        self == .ecuPngV4 ? "ecu_db_navigation_rate" : "db_navigation_rate"
    }

    public var nameField: String { "db_navigation_name" }

    public var turnField: String { fieldPrefix + "text_turn_information" }
    public var distanceField: String { fieldPrefix + "distance" }
    public var remainingField: String { fieldPrefix + "remain_mileage" }
    public var etaField: String { fieldPrefix + "remain_min" }
}

public enum NiuNavigationCapability: String, CaseIterable, Equatable, Sendable {
    /// Two fields: turn code + step remaining metres.
    case compact
    /// Six fields: compact plus progress, remain mileage, ETA and next road.
    case full

    public var title: String {
        switch self {
        case .compact: return NiuBLECL("精简转向")
        case .full: return NiuBLECL("完整转向")
        }
    }
}

public struct NiuNavigationStep: Equatable, Sendable {
    /// 1 straight, 2 left, 3 right.
    public let maneuverCode: Int
    public let remainingMetres: Int
    public let tripProgressPercent: Int
    public let remainingDecametres: Int
    public let etaHour: Int
    public let etaMinute: Int
    public let nextRoad: String

    public init(maneuverCode: Int,
                remainingMetres: Int,
                tripProgressPercent: Int = 0,
                remainingDecametres: Int = 0,
                etaHour: Int = 0,
                etaMinute: Int = 0,
                nextRoad: String = "") {
        self.maneuverCode = maneuverCode
        self.remainingMetres = remainingMetres
        self.tripProgressPercent = tripProgressPercent
        self.remainingDecametres = remainingDecametres
        self.etaHour = etaHour
        self.etaMinute = etaMinute
        self.nextRoad = nextRoad
    }

    /// `hour << 8 | minute`.
    public var packedETA: Int { (etaHour << 8) | etaMinute }
}

public enum NiuNavigationAssemblyError: Error, Equatable, CustomStringConvertible {
    case invalidManeuver(Int)
    case invalidDistance(Int)
    case invalidProgress(Int)
    case invalidRemaining(Int)
    case invalidETA(hour: Int, minute: Int)
    case invalidUTF8Bytes(Int)

    public var description: String {
        switch self {
        case .invalidManeuver(let code):
            return NiuBLECL("转向码 {1} 无效（1 直行 / 2 左转 / 3 右转）。", [String(describing: (code))])
        case .invalidDistance(let metres):
            return NiuBLECL("剩余米数 {1} 超出 0–99999。", [String(describing: (metres))])
        case .invalidProgress(let percent):
            return NiuBLECL("行程进度 {1} 超出 0–100。", [String(describing: (percent))])
        case .invalidRemaining(let decametres):
            return NiuBLECL("剩余距离 {1} 十米超出 0–999999。", [String(describing: (decametres))])
        case .invalidETA(let hour, let minute):
            return NiuBLECL("ETA {1}:{2} 无效（小时 0–23，分钟 0–59）。", [String(describing: (hour)), String(describing: (minute))])
        case .invalidUTF8Bytes(let bytes):
            return NiuBLECL("下一道路名 {1} 字节，超过上限 32 字节。", [String(describing: (bytes))])
        }
    }
}

public struct NiuNavigationAssembly: Equatable, Sendable {
    public let family: NiuNavigationFamily
    public let capability: NiuNavigationCapability
    public let fields: [String: String]
    public let roadWasTruncated: Bool

    /// Human-readable local preview; never raw vehicle bytes.
    public var summary: String {
        let maneuver: String
        switch fields[family.turnField] {
        case "1": maneuver = NiuBLECL("直行")
        case "2": maneuver = NiuBLECL("左转")
        case "3": maneuver = NiuBLECL("右转")
        default: maneuver = NiuBLECL("未知")
        }
        var text = NiuBLECL("{1} · {2} · 剩余 {3} 米", [String(describing: (capability.title)), String(describing: (maneuver)), String(describing: (fields[family.distanceField] ?? "—"))])
        if capability == .full {
            text += NiuBLECL(" · 进度 {1}% · 全程剩余 {2} 十米 · ETA {3} · {4}", [String(describing: (fields[family.rateField] ?? "0")), String(describing: (fields[family.remainingField] ?? "0")), String(describing: (Self.etaText(fields[family.etaField] ?? "0"))), String(describing: (fields[family.nameField] ?? ""))])
            if roadWasTruncated { text += NiuBLECL("（道路名已按 32 字节截断）") }
        }
        return text
    }

    private static func etaText(_ packed: String) -> String {
        guard let value = Int(packed) else { return packed }
        return String(format: "%02d:%02d", (value >> 8) & 0xFF, value & 0xFF)
    }
}

public enum NiuNavigationAssembler {
    public static let maximumRoadBytes = 32
    /// Complete official naviType set (keep in sync with NiuInstrumentTurnCode.supportedCodes).
    public static let supportedManeuverCodes: Set<Int> = [
        0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 11, 12, 13, 14, 15, 16, 17,
        19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 99
    ]

    /// Validates the semantic fields and builds the family's field dictionary.
    /// `compact` sends only turn + distance; `full` sends all six fields.
    public static func assemble(step: NiuNavigationStep,
                                family: NiuNavigationFamily,
                                capability: NiuNavigationCapability) throws -> NiuNavigationAssembly {
        guard supportedManeuverCodes.contains(step.maneuverCode) else {
            throw NiuNavigationAssemblyError.invalidManeuver(step.maneuverCode)
        }
        guard (0...99_999).contains(step.remainingMetres) else {
            throw NiuNavigationAssemblyError.invalidDistance(step.remainingMetres)
        }
        guard (0...100).contains(step.tripProgressPercent) else {
            throw NiuNavigationAssemblyError.invalidProgress(step.tripProgressPercent)
        }
        guard (0...999_999).contains(step.remainingDecametres) else {
            throw NiuNavigationAssemblyError.invalidRemaining(step.remainingDecametres)
        }
        guard (0...23).contains(step.etaHour), (0...59).contains(step.etaMinute) else {
            throw NiuNavigationAssemblyError.invalidETA(hour: step.etaHour, minute: step.etaMinute)
        }
        let road = truncatedRoad(step.nextRoad)
        var fields: [String: String] = [
            family.turnField: String(step.maneuverCode),
            family.distanceField: String(step.remainingMetres)
        ]
        if capability == .full {
            fields[family.rateField] = String(step.tripProgressPercent)
            fields[family.remainingField] = String(step.remainingDecametres)
            fields[family.etaField] = String(step.packedETA)
            fields[family.nameField] = road
        }
        return NiuNavigationAssembly(family: family,
                                     capability: capability,
                                     fields: fields,
                                     roadWasTruncated: road.utf8.count != step.nextRoad.utf8.count)
    }

    /// Cuts on Character boundaries so a multi-byte code point is never split.
    public static func truncatedRoad(_ text: String) -> String {
        guard text.utf8.count > maximumRoadBytes else { return text }
        var result = ""
        for character in text {
            let candidate = result + String(character)
            if candidate.utf8.count > maximumRoadBytes { break }
            result = candidate
        }
        return result
    }
}

public enum NiuBLEVideoFit: Equatable, Sendable {
    case stretch, blurEdges
    case compensated(horizontal: Int, vertical: Int)
}

#if canImport(UIKit)
public enum NiuBLEProjectionImageRenderer {
    public static let canvasWidth = 345
    public static let canvasHeight = 255

    // Aspect-fit the image onto a 345x255 black matte with renderer scale 1.
    // UIImage.size is already orientation-adjusted; UIImage.draw applies the
    // source orientation exactly once.
    public static func render(_ image: UIImage) -> UIImage? {
        render(image, width: canvasWidth, height: canvasHeight)
    }

    /// Imported images keep the matte. CarPlay requests the dashboard aspect first.
    public static func render(_ image: UIImage, width: Int, height: Int, videoFit: NiuBLEVideoFit? = nil) -> UIImage? {
        let target = CGSize(width: width, height: height)
        let size = image.size
        guard width > 0, height > 0, size.width > 0, size.height > 0 else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { context in
            context.cgContext.setFillColor(UIColor.black.cgColor)
            context.cgContext.fill(CGRect(origin: .zero, size: target))

            var adjusted = size
            if case let .compensated(horizontal, vertical)? = videoFit, horizontal != vertical {
                adjusted.width *= CGFloat(min(150, max(50, horizontal))) / 100
                adjusted.height *= CGFloat(min(150, max(50, vertical))) / 100
            }
            if let videoFit, adjusted.width * target.height != adjusted.height * target.width {
                let bounds = CGRect(origin: .zero, size: target)
                switch videoFit {
                case .stretch:
                    image.draw(in: bounds)
                    return
                case .blurEdges, .compensated:
                    // Only the backdrop is reduced to a soft wash of colour. The foreground
                    // uses the same aspect-fit geometry as an ordinary imported photo.
                    let tiny = CGSize(width: 8, height: 8)
                    let backdrop = UIGraphicsImageRenderer(size: tiny, format: format).image { ctx in
                        ctx.cgContext.interpolationQuality = .high
                        image.draw(in: CGRect(origin: .zero, size: tiny))
                    }
                    context.cgContext.interpolationQuality = .high
                    backdrop.draw(in: bounds)
                }
            }
            let scale = min(target.width / adjusted.width, target.height / adjusted.height)
            let drawSize = CGSize(width: adjusted.width * scale, height: adjusted.height * scale)
            let rect = CGRect(x: (target.width - drawSize.width) / 2,
                              y: (target.height - drawSize.height) / 2,
                              width: drawSize.width,
                              height: drawSize.height)
            image.draw(in: rect)
        }
    }

    public static func renderJPEG(_ image: UIImage, quality: Double) -> Data? {
        guard let rendered = render(image) else { return nil }
        return jpegData(from: rendered, quality: quality)
    }

    /// Center-crop to fill the profile canvas: scale by the larger ratio so the
    /// whole canvas is covered, cropped equally on both overflowing sides.
    public static func renderCenterCropped(_ image: UIImage, width: Int, height: Int) -> UIImage? {
        guard width > 0, height > 0 else { return nil }
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let target = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { context in
            context.cgContext.setFillColor(UIColor.black.cgColor)
            context.cgContext.fill(CGRect(origin: .zero, size: target))
            let scale = max(target.width / size.width, target.height / size.height)
            let drawSize = CGSize(width: size.width * scale, height: size.height * scale)
            let rect = CGRect(x: (target.width - drawSize.width) / 2,
                              y: (target.height - drawSize.height) / 2,
                              width: drawSize.width,
                              height: drawSize.height)
            image.draw(in: rect)
        }
    }

    public static func jpegData(from image: UIImage, quality: Double) -> Data? {
        let clamped = min(max(quality, 0), 1)
        return image.jpegData(compressionQuality: CGFloat(clamped))
    }
}

public enum NiuBLEImagePreparationError: Error, Equatable, CustomStringConvertible {
    case unreadableSource
    case decodeFailed
    case invalidProfile
    case encodeFailed
    case tooLarge(Int)

    public var description: String {
        switch self {
        case .unreadableSource: return NiuBLECL("无法读取所选图片")
        case .decodeFailed: return NiuBLECL("无法解码所选图片")
        case .invalidProfile: return NiuBLECL("图片传输配置无效")
        case .encodeFailed: return NiuBLECL("无法生成 JPEG")
        case .tooLarge(let bytes): return NiuBLECL("JPEG {1} 字节超过 9216 字节上限；即使最低质量仍过大，请换一张更简单的图片。", [String(describing: (bytes))])
        }
    }
}

/// Bounded decode + center-crop + JPEG for the saved adaptive navigation profile.
/// It only reads image bytes the user picked and never touches a session.
public enum NiuAdaptiveNavigationImagePreparer {
    /// Downsample bound before rendering; keeps memory predictable for photos.
    public static let maximumDecodedPixelSize = 1024

    // Use the same fitted pixels as the system path. No map or video transformations here.
    private static func prepareHD(_ rendered: UIImage, profile: NiuAdaptiveNavigationImageProfile,
                                  initialQuality: Double, previous: Int?,
                                  adaptiveFrame: Bool) -> NiuBLEPreparedNavigationImage? {
        let w = profile.width, h = profile.height, limit = profile.maximumFileBytes
        guard let source = rendered.cgImage, source.width == w, source.height == h,
              initialQuality.isFinite, (1...9216).contains(limit),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                     bytesPerRow: w * 4, space: space,
                                     bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                         CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = bitmap.data else { return nil }
        bitmap.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
        let start = Int((min(1, max(0.01, initialQuality)) * 100).rounded())
        let ceiling = adaptiveFrame ? start : min(100, start + 20)
        var output = Data(count: limit)
        var quality: Int32 = 0, attempts: Int32 = 0
        let count = withExtendedLifetime(bitmap) {
            output.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Int32 in
                cw_navigation_jpeg(pixels.assumingMemoryBound(to: UInt8.self), Int32(w), Int32(h),
                                   Int32(w * 4), Int32(clamping: previous ?? start), Int32(ceiling),
                                   bytes.bindMemory(to: UInt8.self).baseAddress, Int32(limit),
                                   &quality, &attempts)
            }
        }
        guard count > 0, Int(count) <= limit else { return nil }
        output.count = Int(count)
        let image = NiuBLEPreparedNavigationImage(jpegData: output, width: w, height: h,
            quality: Double(quality) / 100, searchIterations: Int(attempts))
        let header = image.inspection
        guard image.isValid, header.isCompatible, header.frame == .baseline,
              header.precision == 8, header.sampling == .yuv420 else { return nil }
        return image
    }

    public static func prepare(data: Data,
                               profile: NiuAdaptiveNavigationImageProfile,
                               initialQuality: Double = NiuAdaptiveNavigationImageProfile.firstImageQuality) throws -> NiuBLEPreparedNavigationImage {
        guard profile.isValid else { throw NiuBLEImagePreparationError.invalidProfile }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw NiuBLEImagePreparationError.unreadableSource
        }
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumDecodedPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary) else {
            throw NiuBLEImagePreparationError.decodeFailed
        }
        return try prepare(image: UIImage(cgImage: thumbnail),
                           profile: profile,
                           initialQuality: initialQuality)
    }

    public static func prepare(image: UIImage,
                               profile: NiuAdaptiveNavigationImageProfile,
                               initialQuality: Double = NiuAdaptiveNavigationImageProfile.firstImageQuality,
                               videoFit: NiuBLEVideoFit? = nil,
                               hdNavigation: Bool? = nil,
                               previousHdQuality: Int? = nil,
                               adaptiveFrame: Bool = false) throws -> NiuBLEPreparedNavigationImage {
        guard profile.isValid else { throw NiuBLEImagePreparationError.invalidProfile }
        let rendered: UIImage?
        if profile.centerCrop && videoFit == nil {
            rendered = NiuBLEProjectionImageRenderer.renderCenterCropped(image,
                                                                         width: profile.width,
                                                                         height: profile.height)
        } else {
            rendered = NiuBLEProjectionImageRenderer.render(image,
                                                           width: profile.width,
                                                           height: profile.height,
                                                           videoFit: videoFit)
        }
        guard let rendered else {
            throw NiuBLEImagePreparationError.decodeFailed
        }
        if hdNavigation ?? NiuPhotoField.hdNavigation,
           let hd = prepareHD(rendered, profile: profile, initialQuality: initialQuality,
                              previous: previousHdQuality, adaptiveFrame: adaptiveFrame) {
            return hd
        }
        let result = NiuAdaptiveNavigationJPEG.encode(
            maximumBytes: profile.maximumFileBytes,
            initialQuality: initialQuality,
            encoder: { quality in
                NiuBLEProjectionImageRenderer.jpegData(from: rendered, quality: quality)
            }
        )
        switch result {
        case .encoded(let jpeg, let quality, let iterations):
            let retry = NiuAdaptiveNavigationJPEG.adoptNon420Retry(
                initialData: jpeg,
                initialQuality: quality,
                initialIterations: iterations,
                expectedWidth: profile.width,
                expectedHeight: profile.height,
                maximumBytes: profile.maximumFileBytes,
                encoder: { retryQuality in
                    NiuBLEProjectionImageRenderer.jpegData(from: rendered, quality: retryQuality)
                })
            return NiuBLEPreparedNavigationImage(jpegData: retry.jpegData,
                                                 width: profile.width,
                                                 height: profile.height,
                                                 quality: retry.quality,
                                                 searchIterations: retry.iterations,
                                                 retryNote: retry.warning)
        case .failed(_, let lastBytes):
            throw NiuBLEImagePreparationError.tooLarge(lastBytes)
        }
    }
}
#endif

/// Pre-filter for provider-decoded ACKs. Only an ACK bound to the exact live
/// session token and a non-empty, in-range group may be handed to the sender.
public enum NiuBLEProjectionAckGate {
    public static func accepts(_ acknowledgement: NiuBLEProjectionAcknowledgement,
                               sessionToken: UInt32,
                               chunkCount: UInt16) -> Bool {
        guard chunkCount > 0,
              acknowledgement.sessionToken == sessionToken,
              acknowledgement.confirmedThroughIndex < chunkCount,
              acknowledgement.missingIndices.count <= NiuBLEProjectionInnerAck.maximumMissingCount,
              Set(acknowledgement.missingIndices).count == acknowledgement.missingIndices.count else {
            return false
        }
        return true
    }

    public static func accepts(_ acknowledgement: NiuBLEProjectionChunkAcknowledgement,
                               sessionToken: UInt32,
                               chunkCount: UInt16) -> Bool {
        guard chunkCount > 0,
              acknowledgement.sessionToken == sessionToken,
              acknowledgement.index < chunkCount else {
            return false
        }
        return true
    }
}

// MARK: - Vehicle authorization lifecycle (offline-first, semantic only)
//
// This lifecycle never opens a radio, builds a packet, handles a credential or
// runs an authentication algorithm. A live result requires an explicitly
// injected adapter that reports itself live and either already bound to the
// current connection generation or explicitly ready to authenticate for that
// exact generation. The bundled simulator is offline only and produces a
// distinct success type, so a simulated result cannot be mistaken for live
// access.

public enum NiuVehicleAuthorizationOrigin: String, Equatable, Sendable {
    case offlineSimulation
    case liveAuthorizedAdapter
}

public enum NiuVehicleAuthorizationLogState: Int, Equatable, Sendable {
    case idle = 0
    case started = 1
    case requesting = 2
    case waitingToRetry = 3
    case completed = 4
    case denied = 5
    case exhausted = 6
    case cancelled = 7
    case disconnected = 8
    case unavailable = 9
}

public enum NiuVehicleAuthorizationLogReason: Int, Equatable, Sendable {
    case started = 1
    case requestDispatched = 2
    case responseAccepted = 3
    case responseDenied = 4
    case responseTransient = 5
    case retryScheduled = 6
    case attemptTimedOut = 7
    case attemptsExhausted = 8
    case disconnected = 9
    case reconnected = 10
    case cancelled = 11
    case staleResponse = 12
    case duplicateResponse = 13
    case providerUnavailable = 14
    case savedCredentialUnavailable = 15
    case credentialMismatch = 16
    case peerMismatch = 17
    case bindingSaveFailed = 18
}

/// Fixed, safe causes for a local post-authorization failure. These never
/// carry credentials, peer identifiers or OS errors.
public enum NiuVehicleAuthorizationLocalFailure: Int, Equatable, Sendable {
    case savedCredentialUnavailable = 1
    case credentialMismatch = 2
    case peerMismatch = 3
    case bindingSaveFailed = 4

    public var logReason: NiuVehicleAuthorizationLogReason {
        switch self {
        case .savedCredentialUnavailable: return .savedCredentialUnavailable
        case .credentialMismatch: return .credentialMismatch
        case .peerMismatch: return .peerMismatch
        case .bindingSaveFailed: return .bindingSaveFailed
        }
    }
}

public struct NiuVehicleAuthorizationIdentity: Hashable, Sendable {
    public let runID: UInt64
    public let attempt: Int
    public let connectionGeneration: UInt64

    public init(runID: UInt64, attempt: Int, connectionGeneration: UInt64) {
        self.runID = runID
        self.attempt = attempt
        self.connectionGeneration = connectionGeneration
    }
}

public struct NiuVehicleAuthorizationRequest: Equatable, Sendable {
    public let identity: NiuVehicleAuthorizationIdentity
    public let origin: NiuVehicleAuthorizationOrigin

    public init(identity: NiuVehicleAuthorizationIdentity,
                origin: NiuVehicleAuthorizationOrigin) {
        self.identity = identity
        self.origin = origin
    }
}

public enum NiuVehicleAuthorizationReply: Equatable, Sendable {
    case granted
    case denied
    case deniedLocally(NiuVehicleAuthorizationLocalFailure)
    case transientFailure
}

public struct NiuVehicleAuthorizationResponse: Equatable, Sendable {
    public let identity: NiuVehicleAuthorizationIdentity
    public let reply: NiuVehicleAuthorizationReply

    public init(identity: NiuVehicleAuthorizationIdentity,
                reply: NiuVehicleAuthorizationReply) {
        self.identity = identity
        self.reply = reply
    }
}

/// Semantic provider boundary. It carries no payload, credential or error text.
/// A live implementation must report itself live and bound to the exact current
/// connection generation; the engine still validates every reply identity.
/// Replies must be delivered through the responder passed to `beginAuthorization`.
public protocol NiuVehicleAuthorizationProvider: AnyObject {
    var isLiveAuthorizedAdapter: Bool { get }
    var authorizedConnectionGeneration: UInt64? { get }
    /// Narrow opt-in for a live adapter that is not authorized yet but can start
    /// its real handshake for exactly this connection generation. This is not a
    /// grant: the engine still requires a granted reply, and the host rechecks
    /// `authorizedConnectionGeneration` before publishing anything. The default
    /// is nil, so every other provider keeps the existing "must already be
    /// authorized" requirement.
    var readyToAuthenticateGeneration: UInt64? { get }

    func beginAuthorization(_ request: NiuVehicleAuthorizationRequest,
                            respond: @escaping (NiuVehicleAuthorizationResponse) -> Void)
    func cancelAuthorization(_ identity: NiuVehicleAuthorizationIdentity)
}

public extension NiuVehicleAuthorizationProvider {
    var readyToAuthenticateGeneration: UInt64? { nil }
}

public struct NiuVehicleAuthorizationPolicy: Equatable, Sendable {
    public let maximumAttempts: Int
    public let responseTimeout: TimeInterval
    public let initialBackoff: TimeInterval
    public let maximumBackoff: TimeInterval

    public init(maximumAttempts: Int = 3,
                responseTimeout: TimeInterval = 5,
                initialBackoff: TimeInterval = 1,
                maximumBackoff: TimeInterval = 4) {
        self.maximumAttempts = min(max(1, maximumAttempts), 3)
        self.responseTimeout = responseTimeout.isFinite ? max(0.001, responseTimeout) : 5
        let start = initialBackoff.isFinite ? max(0, initialBackoff) : 1
        self.initialBackoff = start
        self.maximumBackoff = maximumBackoff.isFinite ? max(start, maximumBackoff) : 4
    }

    public static let standard = NiuVehicleAuthorizationPolicy()
}

public struct NiuVehicleAuthorizationTraceEvent: Equatable, Sendable {
    public let sequence: Int
    public let virtualTime: TimeInterval
    public let attempt: Int
    public let state: NiuVehicleAuthorizationLogState
    public let reason: NiuVehicleAuthorizationLogReason
    public let offline: Bool

    public init(sequence: Int,
                virtualTime: TimeInterval,
                attempt: Int,
                state: NiuVehicleAuthorizationLogState,
                reason: NiuVehicleAuthorizationLogReason,
                offline: Bool) {
        self.sequence = sequence
        self.virtualTime = virtualTime
        self.attempt = attempt
        self.state = state
        self.reason = reason
        self.offline = offline
    }
}

/// Offline success and adapter acceptance are separate cases on purpose. Only
/// the latter describes a provider that claimed to be a live authorized
/// adapter, and neither calls an existing vehicle integration.
public enum NiuVehicleAuthorizationOutcome: Equatable, Sendable {
    case offlineSimulationSucceeded(attempts: Int)
    case liveAdapterAccepted(attempts: Int)

    public var attempts: Int {
        switch self {
        case .offlineSimulationSucceeded(let attempts): return attempts
        case .liveAdapterAccepted(let attempts): return attempts
        }
    }

    public var isOffline: Bool {
        if case .offlineSimulationSucceeded = self { return true }
        return false
    }
}

public enum NiuVehicleAuthorizationPhase: Equatable, Sendable {
    case idle
    case unavailable
    case requesting(attempt: Int)
    case waitingToRetry(nextAttempt: Int)
    case denied(attempt: Int)
    case exhausted(attempts: Int)
    case cancelled
    case disconnected
    case completed(NiuVehicleAuthorizationOutcome)
}

/// Pure Foundation lifecycle state machine. There are no timers or queues:
/// callers drive time through `tick(now:)`, so tests and the simulator use
/// bounded virtual time and no background work survives cancellation/disconnect.
/// Callers and provider callbacks must stay on one serial queue; the app uses
/// the main queue. The `now` arguments and the injected time source must share
/// one monotonic time domain.
public final class NiuVehicleAuthorizationEngine {
    public enum Mode: Equatable, Sendable {
        case offlineSimulation
        case liveAuthorizedAdapter
    }

    private struct PendingAttempt {
        let identity: NiuVehicleAuthorizationIdentity
        let deadline: TimeInterval
    }

    public let mode: Mode
    public let policy: NiuVehicleAuthorizationPolicy

    public private(set) var phase: NiuVehicleAuthorizationPhase = .idle
    public private(set) var outcome: NiuVehicleAuthorizationOutcome?
    public private(set) var attemptCount = 0
    public private(set) var currentGeneration: UInt64?
    public private(set) var trace: [NiuVehicleAuthorizationTraceEvent] = []

    private let provider: NiuVehicleAuthorizationProvider?
    /// Must use the same monotonic time domain as the `now` passed to the public
    /// methods. It lets provider callbacks observe the current time even when no
    /// tick has run yet.
    private let timeSource: () -> TimeInterval
    private let traceCapacity = 64
    private var currentTime: TimeInterval = 0
    private var nextRunID: UInt64 = 1
    private var activeRunID: UInt64?
    private var pending: PendingAttempt?
    private var retryDeadline: TimeInterval?
    private var wantsFlow = false
    private var awaitingReconnect = false
    private var resolvedIdentities: [NiuVehicleAuthorizationIdentity] = []
    private var expiredIdentities: [NiuVehicleAuthorizationIdentity] = []
    private var nextTraceSequence = 1

    public init(mode: Mode,
                provider: NiuVehicleAuthorizationProvider? = nil,
                policy: NiuVehicleAuthorizationPolicy = .standard,
                timeSource: @escaping () -> TimeInterval = {
                    ProcessInfo.processInfo.systemUptime
                }) {
        self.mode = mode
        self.provider = provider
        self.policy = policy
        self.timeSource = timeSource
    }

    public var isOffline: Bool { mode == .offlineSimulation }

    public var isActive: Bool {
        if case .requesting = phase { return true }
        if case .waitingToRetry = phase { return true }
        return false
    }

    /// Starts a fresh run bound to `generation`. Returns false when an attempt
    /// flow is already active or no matching live adapter is available.
    @discardableResult
    public func begin(generation: UInt64, now: TimeInterval) -> Bool {
        advanceTime(now)
        guard !isActive else { return false }
        if let currentGeneration, generation < currentGeneration {
            return false
        }
        currentGeneration = generation
        awaitingReconnect = false
        wantsFlow = true
        outcome = nil
        guard providerAvailable(for: generation) else {
            phase = .unavailable
            wantsFlow = false
            record(state: .unavailable, reason: .providerUnavailable, attempt: 0)
            return false
        }
        startFreshRun(generation: generation)
        return true
    }

    /// Only the responder created for a specific submitted attempt can reach
    /// this method. The claimed response identity is checked, but acceptance is
    /// bound to `expectedIdentity` captured by that responder.
    private func handleProviderResponse(_ response: NiuVehicleAuthorizationResponse,
                                        expectedIdentity: NiuVehicleAuthorizationIdentity) {
        let receivedAt = monotonicNow()
        guard let pending,
              case .requesting = phase,
              pending.identity == expectedIdentity,
              response.identity == expectedIdentity else {
            recordRejected(expectedIdentity)
            return
        }
        if receivedAt >= pending.deadline {
            expireTimedOutAttempt(pending)
            record(state: currentLogState, reason: .staleResponse, attempt: expectedIdentity.attempt)
            return
        }
        guard let currentGeneration,
              expectedIdentity.connectionGeneration == currentGeneration,
              providerAvailable(for: currentGeneration) else {
            self.pending = nil
            rememberExpired(expectedIdentity)
            wantsFlow = false
            activeRunID = nil
            outcome = nil
            phase = .unavailable
            record(state: .unavailable, reason: .providerUnavailable, attempt: expectedIdentity.attempt)
            provider?.cancelAuthorization(expectedIdentity)
            return
        }
        self.pending = nil
        handleResolvedResponse(response.reply, identity: expectedIdentity)
    }

    private func recordRejected(_ identity: NiuVehicleAuthorizationIdentity) {
        let duplicate = !expiredIdentities.contains(identity)
            && resolvedIdentities.contains(identity)
        record(state: currentLogState,
               reason: duplicate ? .duplicateResponse : .staleResponse,
               attempt: identity.attempt)
    }

    /// Drives timeouts and retries. Time only moves forward.
    public func tick(now: TimeInterval) {
        advanceTime(now)
        switch phase {
        case .requesting:
            guard let pending, currentTime >= pending.deadline else { return }
            expireTimedOutAttempt(pending)
        case .waitingToRetry:
            guard let retryDeadline, currentTime >= retryDeadline else { return }
            self.retryDeadline = nil
            guard let generation = currentGeneration, providerAvailable(for: generation) else {
                phase = .unavailable
                wantsFlow = false
                activeRunID = nil
                record(state: .unavailable, reason: .providerUnavailable, attempt: attemptCount)
                return
            }
            dispatchAttempt(generation: generation)
        default:
            return
        }
    }

    /// Invalidates pending work and any prior result. An active flow is kept so
    /// a later reconnect with a fresh generation can start a fresh request.
    public func disconnect(now: TimeInterval) {
        advanceTime(now)
        let pending = self.pending
        self.pending = nil
        if let pending {
            rememberExpired(pending.identity)
        }
        retryDeadline = nil
        activeRunID = nil
        outcome = nil
        awaitingReconnect = true
        phase = .disconnected
        record(state: .disconnected, reason: .disconnected, attempt: attemptCount)
        if let pending {
            provider?.cancelAuthorization(pending.identity)
        }
    }

    /// Accepts only a newer generation and only after an explicit disconnect.
    /// A still-wanted flow starts over with a fresh run identity; stale replies
    /// from the previous generation are ignored.
    @discardableResult
    public func reconnect(generation: UInt64, now: TimeInterval) -> Bool {
        advanceTime(now)
        guard awaitingReconnect else { return false }
        if let currentGeneration, generation <= currentGeneration {
            return false
        }
        awaitingReconnect = false
        currentGeneration = generation
        outcome = nil
        let pending = self.pending
        self.pending = nil
        if let pending {
            rememberExpired(pending.identity)
        }
        retryDeadline = nil
        record(state: .started, reason: .reconnected, attempt: 0)
        if let pending {
            provider?.cancelAuthorization(pending.identity)
        }
        if wantsFlow, providerAvailable(for: generation) {
            startFreshRun(generation: generation)
            return true
        }
        if wantsFlow {
            phase = .unavailable
            wantsFlow = false
            record(state: .unavailable, reason: .providerUnavailable, attempt: attemptCount)
        } else {
            phase = .idle
        }
        return true
    }

    public func cancel(now: TimeInterval) {
        advanceTime(now)
        let pending = self.pending
        self.pending = nil
        if let pending {
            rememberExpired(pending.identity)
        }
        retryDeadline = nil
        wantsFlow = false
        activeRunID = nil
        outcome = nil
        awaitingReconnect = false
        phase = .cancelled
        record(state: .cancelled, reason: .cancelled, attempt: attemptCount)
        if let pending {
            provider?.cancelAuthorization(pending.identity)
        }
    }

    private func providerAvailable(for generation: UInt64) -> Bool {
        guard let provider else { return false }
        switch mode {
        case .offlineSimulation:
            // The offline engine must never submit to an adapter that claims to
            // be live, even if a caller accidentally injects one.
            return !provider.isLiveAuthorizedAdapter
        case .liveAuthorizedAdapter:
            guard provider.isLiveAuthorizedAdapter else { return false }
            let authorized = provider.authorizedConnectionGeneration
            if authorized == generation { return true }
            // Explicitly opted-in first handshake for this exact generation. A
            // provider already authorized for another generation is never
            // downgraded to a readiness-only flow.
            return authorized == nil
                && provider.readyToAuthenticateGeneration == generation
        }
    }

    private func startFreshRun(generation: UInt64) {
        let runID = nextRunID
        nextRunID &+= 1
        activeRunID = runID
        attemptCount = 0
        retryDeadline = nil
        phase = .idle
        record(state: .started, reason: .started, attempt: 0)
        dispatchAttempt(generation: generation)
    }

    private func dispatchAttempt(generation: UInt64) {
        guard let provider, let runID = activeRunID, wantsFlow else {
            phase = .unavailable
            wantsFlow = false
            record(state: .unavailable, reason: .providerUnavailable, attempt: attemptCount)
            return
        }
        attemptCount += 1
        let identity = NiuVehicleAuthorizationIdentity(runID: runID,
                                                       attempt: attemptCount,
                                                       connectionGeneration: generation)
        pending = PendingAttempt(identity: identity,
                                 deadline: currentTime + policy.responseTimeout)
        retryDeadline = nil
        phase = .requesting(attempt: attemptCount)
        record(state: .requesting, reason: .requestDispatched, attempt: attemptCount)
        let request = NiuVehicleAuthorizationRequest(identity: identity,
                                                      origin: mode == .offlineSimulation
                                                          ? .offlineSimulation
                                                          : .liveAuthorizedAdapter)
        provider.beginAuthorization(request) { [weak self] response in
            guard let self else { return }
            self.handleProviderResponse(response, expectedIdentity: identity)
        }
    }

    private func handleResolvedResponse(_ reply: NiuVehicleAuthorizationReply,
                                        identity: NiuVehicleAuthorizationIdentity) {
        rememberResolved(identity)
        switch reply {
        case .granted:
            let result: NiuVehicleAuthorizationOutcome = mode == .offlineSimulation
                ? .offlineSimulationSucceeded(attempts: identity.attempt)
                : .liveAdapterAccepted(attempts: identity.attempt)
            outcome = result
            wantsFlow = false
            activeRunID = nil
            phase = .completed(result)
            record(state: .completed, reason: .responseAccepted, attempt: identity.attempt)
        case .denied:
            finishDenied(identity, reason: .responseDenied)
        case .deniedLocally(let failure):
            finishDenied(identity, reason: failure.logReason)
        case .transientFailure:
            record(state: .requesting, reason: .responseTransient, attempt: identity.attempt)
            scheduleRetryOrExhaust(after: identity.attempt)
        }
    }

    private func finishDenied(_ identity: NiuVehicleAuthorizationIdentity,
                              reason: NiuVehicleAuthorizationLogReason) {
        wantsFlow = false
        activeRunID = nil
        phase = .denied(attempt: identity.attempt)
        record(state: .denied, reason: reason, attempt: identity.attempt)
    }

    private func scheduleRetryOrExhaust(after attempt: Int) {
        guard attempt < policy.maximumAttempts else {
            retryDeadline = nil
            wantsFlow = false
            activeRunID = nil
            phase = .exhausted(attempts: attempt)
            record(state: .exhausted, reason: .attemptsExhausted, attempt: attempt)
            return
        }
        var delay = policy.initialBackoff
        for _ in 0..<max(0, attempt - 1) {
            delay = min(policy.maximumBackoff, delay * 2)
        }
        retryDeadline = currentTime + min(policy.maximumBackoff, delay)
        phase = .waitingToRetry(nextAttempt: attempt + 1)
        record(state: .waitingToRetry, reason: .retryScheduled, attempt: attempt + 1)
    }

    private func expireTimedOutAttempt(_ pending: PendingAttempt) {
        self.pending = nil
        rememberExpired(pending.identity)
        record(state: .requesting, reason: .attemptTimedOut, attempt: pending.identity.attempt)
        provider?.cancelAuthorization(pending.identity)
        scheduleRetryOrExhaust(after: pending.identity.attempt)
    }

    private var currentLogState: NiuVehicleAuthorizationLogState {
        switch phase {
        case .idle: return .idle
        case .unavailable: return .unavailable
        case .requesting: return .requesting
        case .waitingToRetry: return .waitingToRetry
        case .denied: return .denied
        case .exhausted: return .exhausted
        case .cancelled: return .cancelled
        case .disconnected: return .disconnected
        case .completed: return .completed
        }
    }

    private func advanceTime(_ now: TimeInterval) {
        guard now.isFinite else { return }
        currentTime = max(currentTime, now)
    }

    private func monotonicNow() -> TimeInterval {
        let value = timeSource()
        guard value.isFinite else { return currentTime }
        currentTime = max(currentTime, value)
        return currentTime
    }

    private func rememberResolved(_ identity: NiuVehicleAuthorizationIdentity) {
        guard !resolvedIdentities.contains(identity) else { return }
        resolvedIdentities.append(identity)
        if resolvedIdentities.count > 32 {
            resolvedIdentities.removeFirst()
        }
    }

    private func rememberExpired(_ identity: NiuVehicleAuthorizationIdentity) {
        guard !expiredIdentities.contains(identity) else { return }
        expiredIdentities.append(identity)
        if expiredIdentities.count > 32 {
            expiredIdentities.removeFirst()
        }
    }

    private func record(state: NiuVehicleAuthorizationLogState,
                        reason: NiuVehicleAuthorizationLogReason,
                        attempt: Int) {
        if trace.count >= traceCapacity {
            trace.removeFirst()
        }
        trace.append(NiuVehicleAuthorizationTraceEvent(sequence: nextTraceSequence,
                                                       virtualTime: currentTime,
                                                       attempt: max(0, attempt),
                                                       state: state,
                                                       reason: reason,
                                                       offline: mode == .offlineSimulation))
        nextTraceSequence += 1
    }
}

public enum NiuVehicleAuthorizationSimulationScenario: Int, CaseIterable, Equatable, Sendable {
    case success = 0
    case rejection = 1
    case transientThenSuccess = 2
    case repeatedTimeout = 3
    case disconnectThenStaleReply = 4

    public var title: String {
        switch self {
        case .success: return NiuBLECL("模拟成功（仅离线）")
        case .rejection: return NiuBLECL("车辆拒绝（终止）")
        case .transientThenSuccess: return NiuBLECL("暂时失败后重试成功")
        case .repeatedTimeout: return NiuBLECL("连续超时直至用尽")
        case .disconnectThenStaleReply: return NiuBLECL("断开/重连后丢弃过期回复")
        }
    }
}

public struct NiuVehicleAuthorizationSimulationResult: Equatable, Sendable {
    public let scenario: NiuVehicleAuthorizationSimulationScenario
    public let phase: NiuVehicleAuthorizationPhase
    public let outcome: NiuVehicleAuthorizationOutcome?
    public let attempts: Int
    public let trace: [NiuVehicleAuthorizationTraceEvent]
    public let ignoredResponseCount: Int

    public var succeededOffline: Bool {
        outcome?.isOffline == true
    }
}

/// Deterministic, instantaneous playback over the same engine used by a future
/// live adapter. It never touches a radio or an existing integration.
public enum NiuVehicleAuthorizationSimulation {
    public static func run(_ scenario: NiuVehicleAuthorizationSimulationScenario,
                           policy: NiuVehicleAuthorizationPolicy = .standard)
        -> NiuVehicleAuthorizationSimulationResult {
        let provider = NiuVehicleAuthorizationSimulationProvider()
        var now: TimeInterval = 0
        let engine = NiuVehicleAuthorizationEngine(mode: .offlineSimulation,
                                                   provider: provider,
                                                   policy: policy,
                                                   timeSource: { now })
        engine.begin(generation: 1, now: now)

        switch scenario {
        case .success:
            if let request = provider.lastRequest {
                provider.respond(to: request.identity, reply: .granted)
            }
        case .rejection:
            if let request = provider.lastRequest {
                provider.respond(to: request.identity, reply: .denied)
            }
        case .transientThenSuccess:
            if let request = provider.lastRequest {
                provider.respond(to: request.identity, reply: .transientFailure)
            }
            now += policy.initialBackoff
            engine.tick(now: now)
            if let request = provider.lastRequest {
                provider.respond(to: request.identity, reply: .granted)
            }
        case .repeatedTimeout:
            var guardCount = 0
            while guardCount < policy.maximumAttempts * 3 {
                switch engine.phase {
                case .requesting:
                    now += policy.responseTimeout
                    engine.tick(now: now)
                case .waitingToRetry(let nextAttempt):
                    var delay = policy.initialBackoff
                    for _ in 1..<max(1, nextAttempt - 1) {
                        delay = min(policy.maximumBackoff, delay * 2)
                    }
                    now += min(policy.maximumBackoff, delay)
                    engine.tick(now: now)
                default:
                    guardCount = policy.maximumAttempts * 3
                }
                guardCount += 1
            }
        case .disconnectThenStaleReply:
            guard let first = provider.lastRequest else { break }
            now = 1
            engine.disconnect(now: now)
            now = 2
            engine.reconnect(generation: 2, now: now)
            guard let second = provider.lastRequest,
                  second.identity != first.identity else { break }
            provider.respond(to: first.identity, reply: .granted)
            provider.respond(to: second.identity, reply: .granted)
        }

        let ignored = engine.trace.filter {
            $0.reason == .staleResponse || $0.reason == .duplicateResponse
        }.count
        return NiuVehicleAuthorizationSimulationResult(scenario: scenario,
                                                       phase: engine.phase,
                                                       outcome: engine.outcome,
                                                       attempts: engine.attemptCount,
                                                       trace: engine.trace,
                                                       ignoredResponseCount: ignored)
    }
}

/// Offline-only scripted responder for `NiuVehicleAuthorizationSimulation`. It
/// is not a live adapter and is never injected into a live engine.
private final class NiuVehicleAuthorizationSimulationProvider: NiuVehicleAuthorizationProvider {
    var isLiveAuthorizedAdapter: Bool { false }
    var authorizedConnectionGeneration: UInt64? { nil }

    private var responders: [NiuVehicleAuthorizationIdentity:
                                (NiuVehicleAuthorizationResponse) -> Void] = [:]
    private(set) var lastRequest: NiuVehicleAuthorizationRequest?

    func beginAuthorization(_ request: NiuVehicleAuthorizationRequest,
                            respond: @escaping (NiuVehicleAuthorizationResponse) -> Void) {
        lastRequest = request
        responders[request.identity] = respond
    }

    /// Retains old responders so the disconnect scenario can deliberately
    /// deliver a stale reply and prove that the engine discards it.
    func cancelAuthorization(_ identity: NiuVehicleAuthorizationIdentity) {}

    func respond(to identity: NiuVehicleAuthorizationIdentity,
                 reply: NiuVehicleAuthorizationReply) {
        responders[identity]?(NiuVehicleAuthorizationResponse(identity: identity, reply: reply))
    }
}

// MARK: - Live vehicle adapter host integration (typed, opt-in)
//
// A host installs a factory explicitly. The NIU app ships a trusted Kqi adapter
// that can start the real handshake before it is authorized; other hosts and
// tests may install their own. With no factory the controller reports
// `sdkMissing` and stops. The factory receives the exact live connection
// context and must return a session bound to that peer, generation and matched
// protocol version. The controller reuses `NiuVehicleAuthorizationEngine` in
// live mode, rechecks the binding, active factory, readiness and generation on
// every callback and tick, and publishes a capability only after a live grant
// that independently established authorization. Nothing here reads a
// credential, builds a packet or installs offline data into an app registry.

/// One live BLE connection as seen by the host: peer, host generation and the
/// matched NIU protocol version. All three must still agree when a result is
/// published; a mismatch invalidates the session instead of reconnecting.
public struct NiuLiveVehicleConnectionContext: Equatable, Sendable {
    public let peerIdentifier: UUID
    public let connectionGeneration: UInt64
    public let protocolVersion: Int

    public init(peerIdentifier: UUID,
                connectionGeneration: UInt64,
                protocolVersion: Int) {
        self.peerIdentifier = peerIdentifier
        self.connectionGeneration = connectionGeneration
        self.protocolVersion = protocolVersion
    }
}

/// Optional capabilities a live adapter session may expose. A Wi-Fi-only
/// session is valid: it can serve the projection routes without offering any
/// BLE navigation object.
public struct NiuLiveAdapterCapabilitySet: OptionSet, Equatable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// Read-only vehicle-reported Wi-Fi projection status (hotspot / joined).
    public static let projectionStatus = NiuLiveAdapterCapabilitySet(rawValue: 1 << 0)
    /// Authorized BLE navigation images and semantic fields.
    public static let bluetoothNavigation = NiuLiveAdapterCapabilitySet(rawValue: 1 << 1)
    public static let all: NiuLiveAdapterCapabilitySet = [.projectionStatus, .bluetoothNavigation]

    public var title: String {
        var parts: [String] = []
        if contains(.projectionStatus) { parts.append(NiuBLECL("Wi-Fi 投影状态")) }
        if contains(.bluetoothNavigation) { parts.append(NiuBLECL("蓝牙导航图片/字段")) }
        return parts.isEmpty ? NiuBLECL("无") : parts.joined(separator: NiuBLECL("、"))
    }
}

/// One explicitly injected authorized session. The host layer owns the typed
/// objects; this boundary only states what the adapter can provide.
public protocol NiuLiveVehicleAdapterSession: AnyObject {
    var authorizationProvider: NiuVehicleAuthorizationProvider { get }
    var capabilities: NiuLiveAdapterCapabilitySet { get }
    /// The exact connection this session is bound to. It must equal the context
    /// the factory received; a mismatch is refused before any request is sent.
    var boundContext: NiuLiveVehicleConnectionContext { get }
    /// Already-authorized read-only projection source. Required when
    /// `capabilities` contains `.projectionStatus`.
    var projectionStatusSource: AnyObject? { get }
    /// Already-authorized BLE navigation object. Required when `capabilities`
    /// contains `.bluetoothNavigation`.
    var bluetoothNavigationSource: AnyObject? { get }
}

/// One post-authorization capability contribution. Sources are existing typed
/// objects owned by the session; the host binds them only when the capability
/// and its object are both present.
public struct NiuLiveVehicleAuthorizedCapabilities {
    public let capabilities: NiuLiveAdapterCapabilitySet
    public let projectionStatusSource: AnyObject?
    public let bluetoothNavigationSource: AnyObject?

    public init(capabilities: NiuLiveAdapterCapabilitySet,
                projectionStatusSource: AnyObject? = nil,
                bluetoothNavigationSource: AnyObject? = nil) {
        self.capabilities = capabilities
        self.projectionStatusSource = projectionStatusSource
        self.bluetoothNavigationSource = bluetoothNavigationSource
    }
}

/// Narrowly scoped, optional post-authorization hook for sessions whose
/// navigation or projection objects only exist after the handshake (Kqi is one).
/// It is called at most once per accepted grant, on the controller's serial
/// queue, and only while the context, provider identity and authorized
/// generation still match. A capability without its matching object is dropped;
/// this hook never creates a transport, reads a credential or invents data.
public protocol NiuLiveVehicleAdapterAuthorizedCapabilities: AnyObject {
    func authorizedCapabilities() -> NiuLiveVehicleAuthorizedCapabilities?
}

/// Optional session-owned cleanup. Called at most once when the controller ends,
/// replaces or disposes a bound session. Implementations must stop their own
/// work and must not start a new authorization.
public protocol NiuLiveVehicleAdapterSessionCleanup: AnyObject {
    func endLiveSession()
}

/// Trusted in-process factory. This module provides no default; trusted host
/// code installs one explicitly.
public protocol NiuLiveVehicleAdapterFactory: AnyObject {
    /// Returns a session bound to exactly this context, or nil when the adapter
    /// cannot serve the current peer, generation or protocol version.
    func makeLiveSession(for context: NiuLiveVehicleConnectionContext)
        -> NiuLiveVehicleAdapterSession?
}

/// Host-side prerequisites for a user-triggered start. A live request is never
/// sent for a system connection alone.
public enum NiuLiveVehicleStartGate: Equatable, Sendable {
    case ready
    case notConnected
    case notificationsInactive
    case notMatched

    public var guidance: String {
        switch self {
        case .ready:
            return NiuBLECL("已连接、已精确匹配小牛服务且通知已开启。")
        case .notConnected:
            return NiuBLECL("未连接设备：不会请求车辆 SDK 适配器。")
        case .notificationsInactive:
            return NiuBLECL("通知未开启或正在切换：不会请求车辆 SDK 适配器。")
        case .notMatched:
            return NiuBLECL("未精确匹配小牛服务与配套特征：不会请求车辆 SDK 适配器。")
        }
    }
}

public enum NiuLiveVehicleStartRejection: Equatable, Sendable {
    case disposed
    case busy
    case gate(NiuLiveVehicleStartGate)
    case noFactory
    case unsupportedContext
    case factoryDeclined
    case providerMismatch
    case capabilityIncomplete

    public var message: String {
        switch self {
        case .disposed:
            return NiuBLECL("页面已释放，未开始车辆授权会话。")
        case .busy:
            return NiuBLECL("已有进行中或已授权的车辆会话；请先停止。")
        case .gate(let gate):
            return gate.guidance
        case .noFactory:
            return NiuBLECL("未安装车辆 SDK 适配器：无法进行真实授权，也没有离线或手动回退。")
        case .unsupportedContext:
            return NiuBLECL("当前连接代次或协议版本不受支持：不会请求车辆 SDK 适配器，也不会沿用旧结果。")
        case .factoryDeclined:
            return NiuBLECL("已安装的 SDK 适配器拒绝当前连接（未保存车辆凭证，或设备、代次、协议不匹配），未获得授权。")
        case .providerMismatch:
            return NiuBLECL("SDK 适配器不是实时适配器，既未绑定当前连接代次，也未声明可对该代次开始认证；结果已作废。")
        case .capabilityIncomplete:
            return NiuBLECL("SDK 适配器声明的能力缺少对应对象；为保证真实可用性，本次授权未开始。")
        }
    }
}

/// Distinct live phases. `sdkMissing`, `denied`, `expired` and `disconnected`
/// are deliberately separate so the UI never conflates a missing SDK with a
/// vehicle denial or a lost session.
public enum NiuLiveVehicleSessionState: Equatable, Sendable {
    case idle
    case sdkMissing
    case notReady
    case unavailable
    case requesting(attempt: Int)
    case waitingToRetry(nextAttempt: Int)
    case authorized(attempts: Int, capabilities: NiuLiveAdapterCapabilitySet)
    case denied(attempt: Int)
    case exhausted(attempts: Int)
    case cancelled
    case expired
    case disconnected

    public var isPending: Bool {
        switch self {
        case .requesting, .waitingToRetry: return true
        default: return false
        }
    }

    public var isAuthorized: Bool {
        if case .authorized = self { return true }
        return false
    }

    public var isActive: Bool { isPending || isAuthorized }
}

/// Route classification shared by the live UI and the offline route check.
public enum NiuLiveRouteSession: Equatable, Sendable {
    case idle
    case pending
    case authorized(capabilities: NiuLiveAdapterCapabilitySet)
    case unavailable
    case denied
    case ended
    case offlineSimulation

    /// Production mapping from the live controller state.
    public static func live(_ state: NiuLiveVehicleSessionState) -> NiuLiveRouteSession {
        switch state {
        case .idle: return .idle
        case .sdkMissing, .notReady, .unavailable: return .unavailable
        case .requesting, .waitingToRetry: return .pending
        case .authorized(_, let capabilities): return .authorized(capabilities: capabilities)
        case .denied, .exhausted: return .denied
        case .cancelled, .expired, .disconnected: return .ended
        }
    }
}

public enum NiuLiveRoutePlatform: String, CaseIterable, Equatable, Sendable {
    /// iOS has no public Wi-Fi Direct/P2P group API; only a manual network works.
    case appleMobile
    /// Android can use its existing system Wi-Fi Direct route. It is never
    /// inferred from vehicle authorization.
    case android

    public var title: String {
        switch self {
        case .appleMobile: return "iOS"
        case .android: return "Android"
        }
    }
}

public enum NiuLiveRouteKind: Int, CaseIterable, Equatable, Sendable {
    case phoneHotspot = 0
    case joinedNetwork = 1
    case wifiDirect = 2
    case bleImage = 3

    public var title: String {
        switch self {
        case .phoneHotspot: return NiuBLECL("手机热点")
        case .joinedNetwork: return NiuBLECL("已配置网络")
        case .wifiDirect: return NiuBLECL("Wi-Fi 直连")
        case .bleImage: return NiuBLECL("蓝牙图片")
        }
    }

    /// Required adapter capability. Wi-Fi Direct is a manual/system route and is
    /// never derived from vehicle authorization, so it has no capability.
    public var requiredCapability: NiuLiveAdapterCapabilitySet? {
        switch self {
        case .phoneHotspot, .joinedNetwork: return .projectionStatus
        case .wifiDirect: return nil
        case .bleImage: return .bluetoothNavigation
        }
    }
}

public enum NiuLiveRouteOutcome: Equatable, Sendable {
    /// Authorized and capability present. A Wi-Fi address still has to pass the
    /// existing `NiuWiFiProjectionGate` read-time validation.
    case authorized
    case awaitingAuthorization
    case missingCapability
    case denied
    case ended
    /// iOS: only an already-joined manual network, never automatic pairing.
    case manualNetworkOnly
    /// Android: the existing system route, independent of vehicle authorization.
    case systemRoute
    /// Offline simulation can never drive a real route.
    case offlinePreviewOnly

    public var title: String {
        switch self {
        case .authorized: return NiuBLECL("已授权可尝试（地址仍需校验）")
        case .awaitingAuthorization: return NiuBLECL("等待已授权会话")
        case .missingCapability: return NiuBLECL("适配器未提供该能力")
        case .denied: return NiuBLECL("车辆已拒绝")
        case .ended: return NiuBLECL("会话已结束或不可用")
        case .manualNetworkOnly: return NiuBLECL("仅手动已加入网络（不使用 P2P/自动配对）")
        case .systemRoute: return NiuBLECL("系统 Wi-Fi Direct 路由（与授权无关）")
        case .offlinePreviewOnly: return NiuBLECL("离线模拟：不驱动真实路由")
        }
    }
}

public struct NiuLiveRouteStatus: Equatable, Sendable {
    public let route: NiuLiveRouteKind
    public let outcome: NiuLiveRouteOutcome

    public init(route: NiuLiveRouteKind, outcome: NiuLiveRouteOutcome) {
        self.route = route
        self.outcome = outcome
    }

    public var summary: String { "\(route.title)：\(outcome.title)" }
}

/// Pure routing used by both the live section and the offline check. It never
/// mutates a registry and never treats authorization as pairing.
public enum NiuLiveRoutePlanner {
    public static let routes = NiuLiveRouteKind.allCases

    public static func plan(session: NiuLiveRouteSession,
                            platform: NiuLiveRoutePlatform = .appleMobile)
        -> [NiuLiveRouteStatus] {
        routes.map { route in
            NiuLiveRouteStatus(route: route,
                               outcome: outcome(for: route, session: session, platform: platform))
        }
    }

    private static func outcome(for route: NiuLiveRouteKind,
                                session: NiuLiveRouteSession,
                                platform: NiuLiveRoutePlatform) -> NiuLiveRouteOutcome {
        if route == .wifiDirect {
            return platform == .android ? .systemRoute : .manualNetworkOnly
        }
        switch session {
        case .offlineSimulation:
            return .offlinePreviewOnly
        case .idle, .pending:
            return .awaitingAuthorization
        case .denied:
            return .denied
        case .unavailable, .ended:
            return .ended
        case .authorized(let capabilities):
            guard let needed = route.requiredCapability else { return .ended }
            return capabilities.contains(needed) ? .authorized : .missingCapability
        }
    }
}

/// Host controller for one live authorized session. Callers must stay on one
/// serial queue (the app uses the main queue); provider replies are hopped to
/// the main queue before they reach the engine. Time is driven by `tick(now:)`
/// so no background work survives cancellation, disconnect or disposal.
public final class NiuLiveVehicleSessionController {
    public private(set) var state: NiuLiveVehicleSessionState = .idle
    public private(set) var context: NiuLiveVehicleConnectionContext?
    /// Published only after a verified grant. No capability is inferred from a
    /// pending handshake, readiness or a simulator result.
    public private(set) var capabilities: NiuLiveAdapterCapabilitySet = []
    /// Sources actually bound at the accepted grant. They are the session's own
    /// objects, optionally contributed by the post-authorization hook; nothing
    /// is created or attached here.
    public private(set) var projectionStatusSource: AnyObject?
    public private(set) var bluetoothNavigationSource: AnyObject?
    public private(set) var session: NiuLiveVehicleAdapterSession?
    public private(set) var trace: [NiuVehicleAuthorizationTraceEvent] = []
    public private(set) var lastRejection: NiuLiveVehicleStartRejection?

    /// Installed by trusted code only. Changing it never interrupts an active
    /// session; the new factory applies to the next start.
    public var factory: NiuLiveVehicleAdapterFactory?

    /// Rechecks the host binding (still connected, same peer, same generation,
    /// notifications active). Called before publishing a grant and on each tick.
    public var connectionValidator: (() -> Bool)?

    private let policy: NiuVehicleAuthorizationPolicy
    private let timeSource: () -> TimeInterval
    private var engine: NiuVehicleAuthorizationEngine?
    private var boundProviderIdentity: ObjectIdentifier?
    private var boundFactoryIdentity: ObjectIdentifier?
    private var tornDownSessionIdentities: Set<ObjectIdentifier> = []
    private var disposed = false

    public init(factory: NiuLiveVehicleAdapterFactory? = nil,
                policy: NiuVehicleAuthorizationPolicy = .standard,
                timeSource: @escaping () -> TimeInterval = {
                    ProcessInfo.processInfo.systemUptime
                }) {
        self.factory = factory
        self.policy = policy
        self.timeSource = timeSource
    }

    /// Replacing or uninstalling the factory stops any active/authorized session
    /// so an old binding can never survive. The new factory applies to the next
    /// start.
    public func updateFactory(_ factory: NiuLiveVehicleAdapterFactory?) {
        guard !disposed else { return }
        if state.isActive { cancel() }
        self.factory = factory
        if state == .sdkMissing || state == .idle || state == .cancelled {
            state = factory == nil ? .sdkMissing : .idle
        }
    }

    /// Read-time liveness for hosts that must not wait for the next tick: the
    /// exact context, session binding, provider identity and provider liveness
    /// must still hold. This never mutates the session.
    public var isCurrent: Bool {
        guard state.isAuthorized else { return false }
        return validateBinding()
    }

    /// User-triggered start. Returns nil only when a live request was dispatched.
    @discardableResult
    public func start(context: NiuLiveVehicleConnectionContext,
                      gate: NiuLiveVehicleStartGate) -> NiuLiveVehicleStartRejection? {
        lastRejection = nil
        if disposed { return reject(.disposed) }
        if state.isActive { return reject(.busy) }
        guard gate == .ready else {
            state = .notReady
            return reject(.gate(gate))
        }
        guard let factory else {
            state = .sdkMissing
            return reject(.noFactory)
        }
        guard context.connectionGeneration > 0,
              NiuAdaptiveNavigationImageProfile.supportedProtocolVersions
                .contains(context.protocolVersion) else {
            invalidate()
            state = .unavailable
            return reject(.unsupportedContext)
        }
        guard let session = factory.makeLiveSession(for: context) else {
            invalidate()
            state = .unavailable
            return reject(.factoryDeclined)
        }
        let provider = session.authorizationProvider
        let generation = context.connectionGeneration
        let authorizedGeneration = provider.authorizedConnectionGeneration
        let alreadyAuthorized = authorizedGeneration == generation
        // A live adapter may start its first real handshake only when it opts in
        // for this exact generation and is not already bound to another one.
        // Existing providers that report no readiness keep the original "must
        // already be authorized" requirement.
        let readyToAuthenticate = authorizedGeneration == nil
            && provider.readyToAuthenticateGeneration == generation
        guard session.boundContext == context,
              provider.isLiveAuthorizedAdapter,
              alreadyAuthorized || readyToAuthenticate else {
            discardSession(session)
            invalidate()
            state = .unavailable
            return reject(.providerMismatch)
        }
        let declared = session.capabilities
        guard (!declared.contains(.projectionStatus) || session.projectionStatusSource != nil),
              (!declared.contains(.bluetoothNavigation) || session.bluetoothNavigationSource != nil) else {
            discardSession(session)
            invalidate()
            state = .unavailable
            return reject(.capabilityIncomplete)
        }

        self.context = context
        self.session = session
        self.capabilities = []
        self.projectionStatusSource = nil
        self.bluetoothNavigationSource = nil
        self.trace = []
        self.boundProviderIdentity = ObjectIdentifier(provider as AnyObject)
        self.boundFactoryIdentity = ObjectIdentifier(factory as AnyObject)
        let bridge = NiuLiveAuthorizationProviderBridge(inner: provider,
                                                        onResolved: { [weak self] in
            self?.syncFromEngine()
        })
        let engine = NiuVehicleAuthorizationEngine(mode: .liveAuthorizedAdapter,
                                                   provider: bridge,
                                                   policy: policy,
                                                   timeSource: timeSource)
        self.engine = engine
        let now = timeSource()
        guard engine.begin(generation: context.connectionGeneration, now: now) else {
            invalidate()
            state = .unavailable
            return reject(.factoryDeclined)
        }
        syncFromEngine()
        return nil
    }

    /// Drives deadlines, retries and revocation checks. Safe to call at any time.
    public func tick(now: TimeInterval) {
        guard !disposed else { return }
        guard factoryIsCurrent else {
            if state.isActive {
                engine?.cancel(now: now)
                end(.unavailable)
            }
            return
        }
        guard let engine else { return }
        if state.isAuthorized {
            // Revocation check only: a granted session that loses the host
            // binding or provider liveness expires instead of staying usable.
            if !validateBinding() { end(.expired) }
            return
        }
        guard connectionValidator?() != false else {
            loseConnection(at: now)
            return
        }
        engine.tick(now: now)
        syncFromEngine()
    }

    /// Ends an active or authorized session. Idempotent.
    public func cancel() {
        guard !disposed else { return }
        guard state.isActive else { return }
        engine?.cancel(now: timeSource())
        syncFromEngine()
        if state.isActive { end(.cancelled) }
    }

    /// Notification loss, BLE disconnect, peer change or service invalidation.
    /// Terminal non-authorized phases are preserved; stale results are dropped.
    public func connectionLost() {
        guard !disposed else { return }
        guard state.isActive else { return }
        engine?.disconnect(now: timeSource())
        syncFromEngine()
        if state.isActive { end(.disconnected) }
    }

    /// Releases the engine and every capability reference exactly once.
    public func dispose() {
        guard !disposed else { return }
        disposed = true
        engine?.cancel(now: timeSource())
        trace = engine?.trace ?? trace
        engine = nil
        teardownSession()
        capabilities = []
        projectionStatusSource = nil
        bluetoothNavigationSource = nil
        context = nil
        boundProviderIdentity = nil
        boundFactoryIdentity = nil
        if state.isActive { state = .cancelled }
    }

    // MARK: Private

    private func reject(_ rejection: NiuLiveVehicleStartRejection)
        -> NiuLiveVehicleStartRejection {
        lastRejection = rejection
        return rejection
    }

    private func loseConnection(at now: TimeInterval) {
        guard let engine else { return }
        engine.disconnect(now: now)
        syncFromEngine()
        if state.isActive { end(.disconnected) }
    }

    private func syncFromEngine() {
        guard !disposed, let engine else { return }
        trace = engine.trace
        switch engine.phase {
        case .idle:
            if session == nil { state = .idle }
        case .unavailable:
            end(.unavailable)
        case .requesting(let attempt):
            state = .requesting(attempt: attempt)
        case .waitingToRetry(let nextAttempt):
            state = .waitingToRetry(nextAttempt: nextAttempt)
        case .denied(let attempt):
            end(.denied(attempt: attempt))
        case .exhausted(let attempts):
            end(.exhausted(attempts: attempts))
        case .cancelled:
            end(.cancelled)
        case .disconnected:
            end(.disconnected)
        case .completed(let outcome):
            switch outcome {
            case .offlineSimulationSucceeded:
                // Impossible in live mode; fail closed rather than publish it.
                end(.expired)
            case .liveAdapterAccepted(let attempts):
                // A provider may answer synchronously during dispatch, so a
                // second sync of the same completed phase must not re-resolve or
                // re-bind anything.
                guard !state.isAuthorized else { return }
                // A granted reply is not enough: full authorization, the active
                // factory, the live context and the provider identity must all
                // still hold before anything is published.
                guard let context, let session,
                      validateBinding(),
                      providerAuthorizationEstablished(for: context, session: session) else {
                    end(.expired)
                    return
                }
                let resolved = resolveAuthorizedCapabilities()
                capabilities = resolved.capabilities
                projectionStatusSource = resolved.projection
                bluetoothNavigationSource = resolved.navigation
                state = .authorized(attempts: attempts, capabilities: resolved.capabilities)
            }
        }
    }

    /// The installed factory must still be the one that produced this session.
    /// Replacing or uninstalling it invalidates the binding even if a caller
    /// bypassed `updateFactory`.
    private var factoryIsCurrent: Bool {
        guard let factory, let boundFactoryIdentity else { return false }
        return ObjectIdentifier(factory as AnyObject) == boundFactoryIdentity
    }

    /// Peer/generation/protocol, stable provider identity, active factory and
    /// host binding. A nil validator (tests only) still requires a live provider
    /// that established authorization for the exact generation.
    private func validateBinding() -> Bool {
        guard !disposed, let context, let session,
              context.connectionGeneration > 0,
              NiuAdaptiveNavigationImageProfile.supportedProtocolVersions
                .contains(context.protocolVersion),
              session.boundContext == context,
              factoryIsCurrent else { return false }
        if let connectionValidator, !connectionValidator() { return false }
        return providerAuthorizationEstablished(for: context, session: session)
    }

    /// Independent authorization check: the same session provider instance must
    /// still be live and must have established authorization for exactly this
    /// connection generation. `readyToAuthenticateGeneration` deliberately does
    /// not satisfy it.
    private func providerAuthorizationEstablished(
        for context: NiuLiveVehicleConnectionContext,
        session: NiuLiveVehicleAdapterSession
    ) -> Bool {
        guard let boundProviderIdentity else { return false }
        let provider = session.authorizationProvider
        return ObjectIdentifier(provider as AnyObject) == boundProviderIdentity
            && provider.isLiveAuthorizedAdapter
            && provider.authorizedConnectionGeneration == context.connectionGeneration
    }

    /// Re-reads the authorized session (never a pre-handshake snapshot) and asks
    /// an opted-in session for objects that only exist after the handshake. A
    /// capability without its source is dropped instead of being fabricated.
    private func resolveAuthorizedCapabilities()
        -> (capabilities: NiuLiveAdapterCapabilitySet,
            projection: AnyObject?,
            navigation: AnyObject?) {
        guard let session, context != nil else { return ([], nil, nil) }
        var resolved = session.capabilities
        var projection = session.projectionStatusSource
        var navigation = session.bluetoothNavigationSource
        if let hook = session as? NiuLiveVehicleAdapterAuthorizedCapabilities,
           let contribution = hook.authorizedCapabilities() {
            resolved.formUnion(contribution.capabilities)
            if let source = contribution.projectionStatusSource { projection = source }
            if let source = contribution.bluetoothNavigationSource { navigation = source }
        }
        if !resolved.contains(.projectionStatus) { projection = nil }
        if projection == nil { resolved.remove(.projectionStatus) }
        if !resolved.contains(.bluetoothNavigation) { navigation = nil }
        if navigation == nil { resolved.remove(.bluetoothNavigation) }
        return (resolved, projection, navigation)
    }

    private func end(_ newState: NiuLiveVehicleSessionState) {
        state = newState
        engine = nil
        teardownSession()
        capabilities = []
        projectionStatusSource = nil
        bluetoothNavigationSource = nil
        context = nil
        boundProviderIdentity = nil
        boundFactoryIdentity = nil
    }

    private func invalidate() {
        engine = nil
        teardownSession()
        capabilities = []
        projectionStatusSource = nil
        bluetoothNavigationSource = nil
        context = nil
        boundProviderIdentity = nil
        boundFactoryIdentity = nil
    }

    /// Calls the optional session cleanup at most once per session object.
    private func teardownSession() {
        guard let session else { return }
        self.session = nil
        discardSession(session)
    }

    /// Identity-based guard so a rejected or ended session is never cleaned up
    /// twice, even if a factory reuses the same object.
    private func discardSession(_ session: NiuLiveVehicleAdapterSession) {
        let identity = ObjectIdentifier(session as AnyObject)
        guard !tornDownSessionIdentities.contains(identity) else { return }
        if tornDownSessionIdentities.count >= 16,
           let oldest = tornDownSessionIdentities.first {
            tornDownSessionIdentities.remove(oldest)
        }
        tornDownSessionIdentities.insert(identity)
        (session as? NiuLiveVehicleAdapterSessionCleanup)?.endLiveSession()
    }
}

// MARK: - Authorized navigation provider and legacy control-module handoff
//
// Trusted host injection point for the optional SDK module factory lives on
// NiuBluetoothViewController (`kqiNavigationControlModuleFactory`). There is no
// default module and no default navigation provider. The built-in Kqi factory
// offers the exact post-grant connection context only after a verified grant;
// without a bound module the session stays authorization-only.

/// Explicitly injected, already-authorized navigation provider. There is no
/// default implementation in this app; it must describe the live peer/epoch and
/// encode only semantic navigation messages.
protocol NiuBLEAuthorizedNavigationProvider: AnyObject {
    var isReady: Bool { get }
    var peerUUID: UUID { get }
    var connectionEpoch: Int { get }
    var protocolVersion: Int { get }
    var mtu: Int { get }
    func encodeNavigationMessage(_ message: NiuBLEProjectionMessage) throws -> Data
    func receiveNavigationNotification(_ data: Data)
}

/// Optional, opt-in provider capability. Only a provider that explicitly checks
/// its own framing may turn a verified RX data field into a semantic ACK; this
/// app never parses arbitrary notifications itself, and a provider without this
/// capability never produces a business ACK.
protocol NiuBLEAuthorizedNavigationAckSource: AnyObject {
    func parseNavigationAcknowledgement(_ data: Data,
                                        sessionToken: UInt32) -> NiuBLEProjectionAcknowledgement?
}

/// Optional, opt-in legacy v10/v20 selective-retransmit capability. A provider
/// opts in only when it can verify a 20-byte command-05 acknowledgement with the
/// matching echo and all 14 trailing bytes zero. This is distinct from the
/// normal command-04 group acknowledgement and never falls back to it.
protocol NiuBLEAuthorizedNavigationRetransmitAckSource: AnyObject {
    func parseNavigationRetransmitAcknowledgement(
        _ data: Data,
        sessionToken: UInt32
    ) -> NiuBLEProjectionChunkAcknowledgement?
}

/// Optional, opt-in navigation-field capability. The provider owns the family,
/// the compact/full capability and the only authorized field encoder. The app
/// supplies validated semantic fields and never builds raw commands.
protocol NiuBLEAuthorizedNavigationFieldSource: AnyObject {
    var navigationFamily: NiuNavigationFamily { get }
    var navigationCapability: NiuNavigationCapability { get }
    func submitNavigationFields(_ fields: [String: String]) throws
}

/// Optional target-id source for providers whose channel validates legacy 05
/// framing. The target is always the module's authorized value, never guessed.
protocol NiuBLEAuthorizedNavigationTargetSource: AnyObject {
    var navigationTargetID: Int { get }
}

/// Explicit opt-in for v2.1 authorized navigation control. A module returns
/// true only when it really provides v2.1 start/info replies matching the
/// existing plain v2.1 envelope. Without this capability v2.1 stays blocked and
/// the legacy protected-control format is never reused.
protocol NiuBLENavigationTaskLimits: AnyObject {
    var navigationTaskMTU: Int? { get }
}

protocol NiuBLEAuthorizedNavigationV21Module: AnyObject {
    var supportsV21NavigationControl: Bool { get }
}

/// Explicit V3/V4 version-table capability from the authorized module. Both
/// booleans must be real; nil means unknown and blocks the image transfer.
protocol NiuBLEAuthorizedNavigationChecksumSource: AnyObject {
    var fileChecksumPolicy: NiuBLEFileChecksumPolicy? { get }
}

/// Optional trusted typed SDK navigation control module for one exact live
/// connection. It owns the authorized target id, the live binding facts
/// (including the real negotiated MTU), and the protected legacy v10/v20
/// transferStart/metadata payload codec. It never exposes raw writes or grants
/// authorization. There is deliberately no default implementation.
enum NiuPhotoPreparation { case unknown, required, pending, ready, failed }

/// One callback target per authenticated status read, never shared with writes or file ACKs.
final class NiuBaudProbe {
    private let lock = NSLock()
    private let generation: UInt64
    private var result: Bool?
    init(_ generation: UInt64) { self.generation = generation }
    var enabled: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
    func complete(connection: UInt64, flags: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        guard generation > 0, connection == generation, result == nil else { return }
        result = (flags & (1 << 30)) != 0
    }
}

final class NiuPhotoStartup {
    private var initial: NiuBaudProbe?
    private var verification: NiuBaudProbe?
    private var verifyAt: TimeInterval?
    private var baudRequested = false
    private var verified = false
    private var stopped = false
    private var verificationReads = 0
    private var verificationRetries = 0
    private(set) var baudNote = NiuBLECL("蓝牙速率未验证，当前适配器没有报告速率状态")
    private let clock: () -> TimeInterval

    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    func cancelBaud() {
        if !verified && (initial != nil || baudRequested) { stopped = true }
        initial = nil
        verification = nil
    }

    private func verifyBaud(_ module: NiuBLEAuthorizedNavigationModule, request: Bool) -> String? {
        if stopped { return NiuBLECL("速率验证已中止，请重新连接") }
        if verified { return nil }
        if !baudRequested {
            if initial == nil && request {
                let probe = NiuBaudProbe(module.connectionGeneration)
                initial = probe
                guard module.readBaudStatus(probe) else {
                    stopped = true
                    return NiuBLECL("无法读取蓝牙速率状态，未请求切换")
                }
            }
            guard let enabled = initial?.enabled else { return pending(NiuBLECL("等待蓝牙速率状态")) }
            if enabled {
                verified = true
                baudNote = NiuBLECL("蓝牙速率状态已开启，无需切换")
                return nil
            }
            guard request else { return pending(NiuBLECL("等待蓝牙速率同步")) }
            guard module.hidBacklink != true, module.baudPreparation == .required else {
                stopped = true
                initial = nil
                return NiuBLECL("速率同步条件已变化，请重新连接")
            }
            baudRequested = true
            module.requestBaudSync()
            return pending(NiuBLECL("等待蓝牙速率切换回执"))
        }

        guard module.baudReplyTimedOut || module.baudPreparation == .ready else {
            return pending(NiuBLECL("等待蓝牙速率切换回执"))
        }
        let now = clock()
        if verifyAt == nil { verifyAt = now + (module.baudReplyTimedOut ? 1.2 : 2.0) }
        guard let verifyAt, now >= verifyAt else { return pending(NiuBLECL("等待回读蓝牙速率状态")) }
        if verification == nil {
            guard request else { return pending(NiuBLECL("等待回读蓝牙速率状态")) }
            let probe = NiuBaudProbe(module.connectionGeneration)
            verification = probe
            verificationReads += 1
            guard module.readBaudStatus(probe) else {
                stopped = true
                verification = nil
                return NiuBLECL("蓝牙速率回读未启动，请重新连接")
            }
        }
        guard let switched = verification?.enabled else { return pending(NiuBLECL("等待仪表确认蓝牙速率状态")) }
        if switched {
            verified = true
            baudNote = NiuBLECL("蓝牙速率切换已由仪表状态回读确认")
            return nil
        }
        let failureEvidence = module.baudReplyTimedOut || module.baudPreparation == .failed
        // Only an explicit timeout/failure plus a fresh "still off" readback is evidence
        // that the original rate is usable. Re-read at most once; never resend the switch.
        if failureEvidence && verificationRetries < 1 && module.synchronizingBaudRate != true {
            verificationRetries += 1
            verification = nil
            self.verifyAt = now + 0.3
            return pending(NiuBLECL("等待复核蓝牙原速状态"))
        }
        if failureEvidence && verificationReads >= 2 {
            verified = true
            baudNote = NiuBLECL("蓝牙速率切换未生效，已按回读回退原速")
            return nil
        }
        stopped = true
        verification = nil
        return NiuBLECL("回读未确认蓝牙速率切换，请重新连接")
    }

    private var navigationRequested = false
    private var baudExpected = false
    private var navigationExpected = false
    private(set) var waiting = false

    private func pending(_ reason: String) -> String {
        waiting = true
        return reason
    }

    func blocked(_ module: NiuBLEAuthorizedNavigationModule, request: Bool) -> String? {
        waiting = false
        guard module.isReady else { return NiuBLECL("车辆会话不可用") }
        if stopped { return NiuBLECL("速率验证已中止，请重新连接") }
        if module.synchronizingBaudRate == true { return pending(NiuBLECL("蓝牙速率同步中")) }
        if module.hidBacklink == true && initial == nil {
            baudNote = NiuBLECL("HID 回连，无需请求速率切换")
        } else {
            let state = module.baudPreparation
            if state == .required || state == .pending { baudExpected = true }
            if state == .unknown && baudExpected { return NiuBLECL("蓝牙速率确认丢失，请重新连接") }
            if state == .failed && !(baudRequested && module.baudReplyTimedOut) {
                return NiuBLECL("蓝牙速率同步失败，请重新连接")
            }
            if initial != nil || state == .required {
                if let reason = verifyBaud(module, request: request) { return reason }
            } else if state == .pending {
                return pending(NiuBLECL("等待蓝牙速率同步"))
            } else if state == .ready {
                baudNote = NiuBLECL("适配器报告速率就绪，未验证切换")
            }
        }
        guard module.isReady else { return NiuBLECL("车辆会话不可用") }
        if module.synchronizingBaudRate == true { return pending(NiuBLECL("蓝牙速率同步中")) }
        if module.navigationPreparation == .required || module.navigationPreparation == .pending { navigationExpected = true }
        if module.navigationPreparation == .required && request && !navigationRequested {
            navigationRequested = true
            module.requestNavigationStart()
        }
        guard module.isReady else { return NiuBLECL("车辆会话不可用") }
        if module.synchronizingBaudRate == true { return pending(NiuBLECL("蓝牙速率同步中")) }
        switch module.navigationPreparation {
        case .required, .pending: return pending(NiuBLECL("等待仪表确认导航启动"))
        case .unknown where navigationExpected: return NiuBLECL("导航启动确认丢失，请重新连接")
        case .failed: return NiuBLECL("仪表导航启动失败，请重新连接")
        default: return nil
        }
    }

    static func activity(_ data: Data) -> String? {
        guard data.count == 20 else { return nil }
        let bytes = [UInt8](data)
        guard bytes[0] == 1, bytes[2] == 0, bytes.prefix(19).reduce(UInt8(0), &+) == bytes[19] else { return nil }
        switch bytes[1] {
        case 0xA1, 0x81: return NiuBLECL("导航通道 · 收到读取响应")
        case 0xA2, 0x82: return NiuBLECL("导航通道 · 收到写入响应")
        default: return nil
        }
    }
}

extension NiuBLEAuthorizedNavigationModule {
    var hidBacklink: Bool? { nil }
    var baudPreparation: NiuPhotoPreparation { .unknown }
    var navigationPreparation: NiuPhotoPreparation { .unknown }
    func readBaudStatus(_ probe: NiuBaudProbe) -> Bool { false }
    var baudReplyTimedOut: Bool { false }
    func requestBaudSync() {}
    func requestNavigationStart() {}
    func controlStatus(child: Int, decoded: Data) -> Int? { nil }
    var synchronizingBaudRate: Bool? { nil }
}

protocol NiuBLEAuthorizedNavigationModule: AnyObject {
    var hidBacklink: Bool? { get }
    var baudPreparation: NiuPhotoPreparation { get }
    var navigationPreparation: NiuPhotoPreparation { get }
    func readBaudStatus(_ probe: NiuBaudProbe) -> Bool
    var baudReplyTimedOut: Bool { get }
    func requestBaudSync()
    func requestNavigationStart()
    func controlStatus(child: Int, decoded: Data) -> Int?
    /// Only an explicit pending switch blocks a new photo. A missing signal
    /// never substitutes for authorization or for either control confirmation.
    var synchronizingBaudRate: Bool? { get }
    var peerUUID: UUID { get }
    var connectionGeneration: UInt64 { get }
    var protocolVersion: Int { get }
    var mtu: Int { get }
    var isReady: Bool { get }
    /// Authorized one-byte legacy navigation target id (0...255).
    var targetID: Int { get }
    /// Protect exactly one 16-byte legacy control payload with the module's
    /// authorized session block. Returning nil or throwing fails closed.
    func protectNavigationControlPayload(_ payload: Data) throws -> Data?
    /// Unprotect exactly one 16-byte legacy control reply block. Returning nil
    /// or throwing fails closed.
    func unprotectNavigationControlReplyPayload(_ protected: Data) throws -> Data?
}

/// Optional cleanup hook called exactly once when a bound module is invalidated,
/// replaced, rejected for a wrong context, or the authorized session ends.
protocol NiuBLEAuthorizedNavigationModuleCleanup: AnyObject {
    func endAuthorizedNavigationModule()
}

enum NiuBLEAuthorizedNavigationModuleError: Error, Equatable, CustomStringConvertible {
    case bindingInvalid
    case invalidState
    case invalidFrame
    case invalidMessage

    var description: String {
        switch self {
        case .bindingInvalid: return "authorized navigation module binding is not live"
        case .invalidState: return "authorized navigation control sequence is invalid"
        case .invalidFrame: return "authorized navigation frame is invalid"
        case .invalidMessage: return "semantic message is not supported by the legacy image adapter"
        }
    }
}

/// Control-stage gate consulted by the existing navigation transport before a
/// wire write starts. Encoded data stays queued until the module confirms start
/// and info; there is no bypass and no default gate.
protocol NiuBLEProjectionNavigationControlGate: AnyObject {
    var isNavigationControlGateInvalidated: Bool { get }
    func allowsNavigationMessage(_ message: NiuBLEProjectionMessage) -> Bool
    func navigationWriteStarting(_ message: NiuBLEProjectionMessage)
    func setNavigationControlGateChangeHandler(_ handler: (() -> Void)?)
}

/// Read-only control stage for local diagnostics. It reports only what the
/// injected module has actually confirmed.
protocol NiuBLEProjectionControlStageSource: AnyObject {
    var controlStage: NiuBLEProjectionControlStage { get }
}

/// Concrete legacy v10/v20 wrapper around one ready authorized module. It owns
/// the protected control framing/sequencing via existing helpers, reuses
/// NiuBLEImageFrame legacy chunk encoding, parses strict legacy 04 and 05
/// replies separately, and never writes image data before start+info confirm.
final class NiuBLEAuthorizedNavigationModuleProvider:
    NiuBLEAuthorizedNavigationProvider,
    NiuBLEAuthorizedNavigationAckSource,
    NiuBLEAuthorizedNavigationRetransmitAckSource,
    NiuBLEAuthorizedNavigationTargetSource,
    NiuBLEAuthorizedNavigationChecksumSource,
    NiuBLEProjectionNavigationControlGate,
    NiuBLEProjectionControlStageSource, NiuBLENavigationTaskLimits {

    let navigationTaskMTU: Int?
    private let boundPolicy: NiuBLEFileChecksumPolicy?
    private let boundTarget: Int
    private let boundMTU: Int

    enum ControlState: Equatable {
        case idle
        case awaitingStart
        case awaitingInfo
        case ready
        case invalidated
    }

    private let context: NiuLiveVehicleConnectionContext
    private let module: NiuBLEAuthorizedNavigationModule
    var usesWindChannel: Bool { module is NiuWindPhotoChannel }
    private(set) var controlState: ControlState = .idle
    // Encoding queues both controls. A reply belongs only to a dispatched control.
    private var dispatchedControl: ControlState?
    func navigationWriteStarting(_ message: NiuBLEProjectionMessage) {
        guard isReady else { return }
        switch (controlState, message) {
        case (.awaitingStart, .transferStart), (.awaitingInfo, .metadata):
            dispatchedControl = controlState
        default: break
        }
    }
    private var activeDescriptor: NiuBLEProjectionTransferDescriptor?
    private var invalidated = false
    private var moduleCleanedUp = false
    private var gateChangeHandler: (() -> Void)?

    init(context: NiuLiveVehicleConnectionContext,
         module: NiuBLEAuthorizedNavigationModule) {
        self.context = context
        self.module = module
        self.navigationTaskMTU = (module as? NiuBLENavigationTaskLimits)?.navigationTaskMTU
        self.boundPolicy = (module as? NiuBLEAuthorizedNavigationChecksumSource)?.fileChecksumPolicy
        self.boundTarget = module.targetID
        self.boundMTU = module.mtu
        guard Self.bindingMatches(context: context, module: module) else {
            invalidated = true
            controlState = .invalidated
            cleanupModuleIfNeeded()
            return
        }
        (module as? NiuWindPhotoChannel)?.onV21Event = { [weak self] text in
            self?.onPhotoEvent?(text)
        }
    }

    var isBound: Bool {
        !invalidated && controlState != .invalidated
            && boundMTU == module.mtu && boundTarget == module.targetID
            && navigationTaskMTU == (module as? NiuBLENavigationTaskLimits)?.navigationTaskMTU
            && boundPolicy == (module as? NiuBLEAuthorizedNavigationChecksumSource)?.fileChecksumPolicy
            && Self.bindingMatches(context: context, module: module)
    }

    var isReady: Bool { isBound }
    private let startup = NiuPhotoStartup()
    private var lastBaudNote: String?
    private var v21PreparationPending = false
    var onPhotoEvent: ((String) -> Void)?
    var isPreparingPhoto: Bool { (startup.waiting || v21PreparationPending) && isBound }
    var photoNavigationHint: String? { (module as? NiuWindPhotoChannel)?.photoNavigationHint }
    var isV21PhotoNavigationEntryConfirmed: Bool {
        (module as? NiuWindPhotoChannel)?.isV21PhotoNavigationEntryConfirmed == true
    }

    func bindPhotoPreparation(_ write: @escaping (Data, @escaping (Bool) -> Void) -> Void) {
        (module as? NiuWindPhotoChannel)?.writePreparation = write
    }

    func bindPhotoPreparationCancellation(_ cancel: (() -> Void)?) {
        (module as? NiuWindPhotoChannel)?.cancelPreparationWrite = cancel
    }

    func setV21NavigationAutoEnabled(_ enabled: Bool) {
        (module as? NiuWindPhotoChannel)?.setV21AutoNavigationEnabled(enabled)
        if !enabled { v21PreparationPending = false }
    }

    func cancelPhotoPreparation() {
        startup.cancelBaud()
        let wind = module as? NiuWindPhotoChannel
        wind?.cancelV21PreparationIfPending()
        wind?.stopPreparation()
        v21PreparationPending = false
    }

    /// Called only after the controller verified the live grant and ownership. It
    /// delegates the one-shot protocol 2.1 stop field write to the bound module.
    func requestPhotoNavigationExit() {
        guard isBound else { return }
        guard let wind = module as? NiuWindPhotoChannel,
              wind.canBus != nil,
              wind.isV21PhotoNavigationEntryConfirmed else { return }
        wind.requestPhotoNavigationExitIfNeeded()
    }

    /// Normal stop of the active navigation image. A completed control handshake
    /// returns to idle so the next photo can perform both confirmations again.
    /// A handshake still in flight is ambiguous (an old reply cannot be told
    /// apart from a new one without a wire token), so it takes the existing
    /// verified module cleanup path instead of guessing or replaying.
    func cancelActivePhotoControl() {
        guard isBound else { return }
        let ambiguous = controlState == .awaitingStart || controlState == .awaitingInfo
        dispatchedControl = nil
        activeDescriptor = nil
        if ambiguous {
            invalidate()
            return
        }
        if controlState == .ready || controlState == .idle {
            controlState = .idle
        }
        gateChangeHandler?()
    }

    func pollPhotoPreparation() -> String? {
        guard isBound else { return NiuBLECL("车辆授权会话已变化") }
        let wind = module as? NiuWindPhotoChannel
        if module.protocolVersion == 21, let wind, wind.v21AutoNavigationEnabled {
            switch wind.advanceV21Preparation() {
            case .pending(let message):
                v21PreparationPending = true
                return message
            case .failed(let message):
                v21PreparationPending = false
                return message
            case .ready:
                v21PreparationPending = false
                let reason = startup.blocked(module, request: true)
                guard isBound else { return NiuBLECL("车辆授权会话已变化") }
                if reason == nil && lastBaudNote != startup.baudNote {
                    lastBaudNote = startup.baudNote
                    onPhotoEvent?(startup.baudNote)
                }
                return reason
            }
        }
        v21PreparationPending = false
        wind?.advancePreparation()
        let reason = startup.blocked(module, request: true)
        guard isBound else { return NiuBLECL("车辆授权会话已变化") }
        if reason == nil && lastBaudNote != startup.baudNote {
            lastBaudNote = startup.baudNote
            onPhotoEvent?(startup.baudNote)
        }
        return wind?.preparationMessage ?? reason
    }

    func preparePhoto() -> Bool {
        guard isBound else { return false }
        if module.protocolVersion == 21,
           let wind = module as? NiuWindPhotoChannel,
           wind.v21AutoNavigationEnabled {
            switch wind.advanceV21Preparation() {
            case .ready:
                v21PreparationPending = false
                return isBound
            case .pending(let message):
                v21PreparationPending = true
                onPhotoEvent?(message)
                return false
            case .failed(let message):
                v21PreparationPending = false
                onPhotoEvent?(message)
                return false
            }
        }
        v21PreparationPending = false
        if let reason = startup.blocked(module, request: true) {
            onPhotoEvent?(reason)
            return false
        }
        return isBound
    }
    var peerUUID: UUID { module.peerUUID }
    var connectionEpoch: Int { Int(truncatingIfNeeded: module.connectionGeneration) }
    var protocolVersion: Int { module.protocolVersion }
    var mtu: Int { module.mtu }
    var navigationTargetID: Int { module.targetID }

    /// True only for a module that explicitly opts in to v2.1 navigation
    /// control and is bound at v2.1.
    private var isV21Control: Bool {
        module.protocolVersion == 21
            && (module as? NiuBLEAuthorizedNavigationV21Module)?.supportsV21NavigationControl == true
    }

    var controlStage: NiuBLEProjectionControlStage {
        guard isReady else { return .invalidated }
        switch controlState {
        case .idle: return .idle
        case .awaitingStart: return .awaitingStart
        case .awaitingInfo: return .awaitingInfo
        case .ready: return .ready
        case .invalidated: return .invalidated
        }
    }

    /// V3/V4 booleans supplied by the exact bound module; nil (unknown) blocks
    /// the authorized image path instead of guessing a checksum or target.
    var fileChecksumPolicy: NiuBLEFileChecksumPolicy? {
        guard isReady else { return nil }
        return (module as? NiuBLEAuthorizedNavigationChecksumSource)?.fileChecksumPolicy
    }

    var isNavigationControlGateInvalidated: Bool {
        !isBound
    }

    func setNavigationControlGateChangeHandler(_ handler: (() -> Void)?) {
        gateChangeHandler = handler
    }

    func allowsNavigationMessage(_ message: NiuBLEProjectionMessage) -> Bool {
        guard isReady else { return false }
        switch message {
        case .transferStart:
            return controlState == .idle || controlState == .awaitingStart
        case .metadata:
            return controlState == .awaitingInfo
        case .dataChunk, .confirmRequest:
            return controlState == .ready
        }
    }

    func encodeNavigationMessage(_ message: NiuBLEProjectionMessage) throws -> Data {
        guard isReady, startup.blocked(module, request: false) == nil else {
            invalidate()
            throw NiuBLEAuthorizedNavigationModuleError.bindingInvalid
        }
        switch message {
        case .transferStart(let descriptor):
            guard controlState == .idle || controlState == .ready else {
                throw NiuBLEAuthorizedNavigationModuleError.invalidState
            }
            if let expectedTarget = descriptor.checksumTarget,
               expectedTarget != module.targetID {
                throw NiuBLEAuthorizedNavigationModuleError.invalidFrame
            }
            let frame: Data?
            if module.protocolVersion == 21 {
                guard isV21Control else {
                    throw NiuBLEAuthorizedNavigationModuleError.bindingInvalid
                }
                frame = NiuBLEImageFrame.start(version: 21,
                                               target: module.targetID,
                                               chunkCount: Int(descriptor.chunkCount),
                                               fileChecksum: descriptor.checksumValue)
            } else {
                guard let checksum = legacyChecksum(for: descriptor),
                      let legacyFrame = NiuBLEImageFrame.legacyStart(
                          version: module.protocolVersion,
                          target: module.targetID,
                          chunkCount: Int(descriptor.chunkCount),
                          checksum: checksum,
                          protect: { [module = self.module] payload in
                              try module.protectNavigationControlPayload(payload)
                          }) else {
                    throw NiuBLEAuthorizedNavigationModuleError.invalidFrame
                }
                frame = legacyFrame
            }
            guard let frame else {
                throw NiuBLEAuthorizedNavigationModuleError.invalidFrame
            }
            activeDescriptor = descriptor
            dispatchedControl = nil
            controlState = .awaitingStart
            return frame

        case .metadata(let metadata):
            guard let descriptor = activeDescriptor,
                  metadata == descriptor.metadata,
                  controlState == .awaitingStart || controlState == .awaitingInfo else {
                throw NiuBLEAuthorizedNavigationModuleError.invalidState
            }
            let frame: Data?
            if module.protocolVersion == 21 {
                guard isV21Control else {
                    throw NiuBLEAuthorizedNavigationModuleError.bindingInvalid
                }
                frame = NiuBLEImageFrame.info(version: 21,
                                              target: module.targetID,
                                              width: Int(metadata.width),
                                              height: Int(metadata.height),
                                              jpegLength: Int(metadata.byteLength))
            } else {
                frame = NiuBLEImageFrame.legacyInfo(
                    version: module.protocolVersion,
                    target: module.targetID,
                    width: Int(metadata.width),
                    height: Int(metadata.height),
                    jpegLength: Int(metadata.byteLength),
                    protect: { [module = self.module] payload in
                        try module.protectNavigationControlPayload(payload)
                    })
            }
            guard let frame else {
                throw NiuBLEAuthorizedNavigationModuleError.invalidFrame
            }
            return frame

        case .dataChunk(let index, let payload):
            guard let descriptor = activeDescriptor,
                  controlState == .awaitingStart
                    || controlState == .awaitingInfo
                    || controlState == .ready,
                  Int(index) < Int(descriptor.chunkCount),
                  !payload.isEmpty,
                  payload.count <= descriptor.payloadBudget,
                  let frame = NiuBLEImageFrame.chunk(
                      version: module.protocolVersion,
                      target: module.targetID,
                      index: Int(index),
                      retransmit: false,
                      payload: payload) else {
                throw NiuBLEAuthorizedNavigationModuleError.invalidFrame
            }
            return frame

        case .confirmRequest:
            throw NiuBLEAuthorizedNavigationModuleError.invalidMessage
        }
    }

    /// Legacy v10/v20 start carries a 16-bit file checksum. A descriptor from an
    /// explicit V3/V4 policy is already reduced to 16 bits by the policy; any
    /// other configuration must fit exactly instead of being silently cut.
    private func legacyChecksum(for descriptor: NiuBLEProjectionTransferDescriptor) -> UInt16? {
        if descriptor.checksumTarget != nil {
            return UInt16(truncatingIfNeeded: descriptor.checksumValue)
        }
        return UInt16(exactly: descriptor.checksumValue)
    }

    func receiveNavigationNotification(_ data: Data) {
        guard isReady else { return }
        if let failure = standardProtocolFailureReason(data) {
            onPhotoEvent?("蓝牙图片 · 明确拒绝/异常回执 · " + failure)
            invalidate()
            return
        }
        if let wind = module as? NiuWindPhotoChannel {
            if module.protocolVersion == 21, wind.v21AutoNavigationEnabled,
               wind.receiveV21NavigationReply(data) {
                return
            }
            if wind.receivePreparation(data) {
                onPhotoEvent?(wind.preparationMessage ?? NiuBLECL("图片导航准备回执匹配"))
                return
            }
        }
        if module.protocolVersion != 21, let activity = NiuPhotoStartup.activity(data) {
            onPhotoEvent?(activity)
            return
        }
        guard dispatchedControl == controlState else { return }
        if module.protocolVersion == 21 {
            switch controlState {
            case .awaitingStart:
                handleV21ControlReply(data, expectedSubtype: 0x01)
            case .awaitingInfo:
                handleV21ControlReply(data, expectedSubtype: 0x02)
            case .idle, .ready, .invalidated:
                return
            }
            return
        }
        switch controlState {
        case .awaitingStart:
            handleLegacyControlReply(data, expectedChild: 0x01)
        case .awaitingInfo:
            handleLegacyControlReply(data, expectedChild: 0x02)
        case .idle, .ready, .invalidated:
            return
        }
    }

    func parseNavigationAcknowledgement(_ data: Data,
                                        sessionToken: UInt32) -> NiuBLEProjectionAcknowledgement? {
        guard isReady,
              controlState == .ready,
              UInt32(truncatingIfNeeded: context.connectionGeneration) == sessionToken else {
            return nil
        }
        if module.protocolVersion == 21 {
            let bytes = [UInt8](data)
            guard bytes.count == 27, bytes[6] == 0x03 else { return nil }
            let echoed = Self.bigEndianUInt32(bytes, offset: 7)
            guard let index = UInt16(exactly: echoed),
                  case .chunk(let decodedIndex, let field) = NiuBLEImageFrame.reply(
                      version: 21,
                      target: module.targetID,
                      frame: data,
                      expectedSubtype: 0x03,
                      expectedIndex: Int(index)),
                  decodedIndex == Int(index),
                  let group = try? NiuBLEProjectionInnerAckCodec.decodeGroup(field,
                                                                             group: 0...index) else {
                return nil
            }
            return NiuBLEProjectionInnerAck(echoedIndex: echoed,
                                             status: group.status,
                                             missingIndices: group.missingIndices)
                .semanticAcknowledgement(sessionToken: sessionToken,
                                         confirmedThroughIndex: index)
        }
        let bytes = [UInt8](data)
        guard bytes.count == 20, bytes[0] == 0x04 else { return nil }
        let echoed = Self.bigEndianUInt32(bytes, offset: 1)
        guard let index = UInt16(exactly: echoed) else { return nil }
        guard case .chunk(let decodedIndex, _) = NiuBLEImageFrame.reply(
            version: module.protocolVersion,
            target: module.targetID,
            frame: data,
            expectedSubtype: 0x04,
            expectedIndex: Int(index)),
            decodedIndex == Int(index) else {
            return nil
        }
        let inner = Data(bytes[1..<19])
        guard let decoded = try? NiuBLEProjectionInnerAckCodec.decode(
            inner,
            expectedEchoedIndex: UInt32(index),
            group: 0...index) else {
            return nil
        }
        return decoded.semanticAcknowledgement(sessionToken: sessionToken,
                                               confirmedThroughIndex: index)
    }

    func parseNavigationRetransmitAcknowledgement(
        _ data: Data,
        sessionToken: UInt32
    ) -> NiuBLEProjectionChunkAcknowledgement? {
        guard isReady,
              controlState == .ready,
              UInt32(truncatingIfNeeded: context.connectionGeneration) == sessionToken else {
            return nil
        }
        let bytes = [UInt8](data)
        if module.protocolVersion == 21 {
            guard bytes.count == 14, bytes[6] == 0x04 else { return nil }
            let echoed = Self.bigEndianUInt32(bytes, offset: 7)
            guard let index = UInt16(exactly: echoed),
                  case .retransmit(let decodedIndex) = NiuBLEImageFrame.reply(
                      version: 21,
                      target: module.targetID,
                      frame: data,
                      expectedSubtype: 0x04,
                      expectedIndex: Int(index)),
                  decodedIndex == Int(index) else {
                return nil
            }
            return NiuBLEProjectionChunkAcknowledgement(sessionToken: sessionToken,
                                                        index: index)
        }
        guard bytes.count == 20, bytes[0] == 0x05 else { return nil }
        let echoed = Self.bigEndianUInt32(bytes, offset: 1)
        guard let index = UInt16(exactly: echoed) else { return nil }
        guard case .retransmit(let decodedIndex) = NiuBLEImageFrame.reply(
            version: module.protocolVersion,
            target: module.targetID,
            frame: data,
            expectedSubtype: 0x05,
            expectedIndex: Int(index)),
            decodedIndex == Int(index) else {
            return nil
        }
        return NiuBLEProjectionChunkAcknowledgement(sessionToken: sessionToken,
                                                    index: index)
    }

    /// Idempotent invalidation: stop accepting notifications/ACKs, close the
    /// gate, and call the optional module cleanup exactly once.
    func invalidate() {
        guard !invalidated else { return }
        invalidated = true
        dispatchedControl = nil
        controlState = .invalidated
        activeDescriptor = nil
        cleanupModuleIfNeeded()
        let handler = gateChangeHandler
        gateChangeHandler = nil
        handler?()
    }

    /// Strict v2.1 control reply: only a plain reply for this target with the
    /// exact expected subtype may advance. A stale data reply (subtype 03/04)
    /// is ignored; a malformed control reply fails closed.
    private func handleV21ControlReply(_ data: Data, expectedSubtype: Int) {
        if let error = NiuBLEImageFrame.controlFailure21(data, target: module.targetID, child: expectedSubtype) {
            onPhotoEvent?(error)
            invalidate()
            return
        }
        let bytes = [UInt8](data)
        guard bytes.count >= 7,
              bytes[0] == 0x5A,
              bytes[1] == 0xA5,
              bytes[4] == 0x8D,
              bytes[5] == UInt8(truncatingIfNeeded: module.targetID) else {
            return
        }
        guard bytes[6] == UInt8(truncatingIfNeeded: expectedSubtype) else { return }
        guard bytes.count == 9 || (bytes.count == 10 && bytes[7] == 0) else {
            invalidate()
            return
        }
        guard NiuBLEImageFrame.reply(version: 21,
                                     target: module.targetID,
                                     frame: data,
                                     expectedSubtype: expectedSubtype,
                                     expectedIndex: nil) == .accepted else {
            invalidate()
            return
        }
        onPhotoEvent?((expectedSubtype == 1 ? NiuBLECL("开始传输") : NiuBLECL("图片信息")) + NiuBLECL(" · v21 业务确认成功"))
        switch expectedSubtype {
        case 0x01:
            controlState = .awaitingInfo
        case 0x02:
            controlState = .ready
        default:
            invalidate()
            return
        }
        gateChangeHandler?()
    }

    private func handleLegacyControlReply(_ data: Data, expectedChild: Int) {
        let bytes = [UInt8](data)
        guard bytes.count >= 2, bytes[0] == 0x01, bytes[1] == 0x8D || bytes[1] == 0xCD else { return }
        let stage = expectedChild == 1 ? NiuBLECL("开始传输") : NiuBLECL("图片信息")
        guard let decoded = NiuBLEImageFrame.legacyControlBody(
            version: module.protocolVersion, target: module.targetID, expectedChild: expectedChild,
            frame: data, command: bytes[1], unprotect: { [module = self.module] protected in
                try module.unprotectNavigationControlReplyPayload(protected)
            }) else {
            if bytes[1] == 0xCD { return }
            onPhotoEvent?(stage + NiuBLECL(" · 回执校验失败"))
            invalidate()
            return
        }
        let status = bytes[1] == 0x8D ? module.controlStatus(child: expectedChild, decoded: decoded) : nil
        guard bytes[1] == 0x8D, status == nil || status == 0 else {
            let detail = status.map { NiuBLECL("（状态 ") + String($0) + "）" } ?? NiuBLECL("（CD 回执）")
            onPhotoEvent?(stage + NiuBLECL(" · 仪表返回异常") + detail)
            invalidate()
            return
        }
        onPhotoEvent?(stage + (status == nil ? NiuBLECL(" · 回执匹配，状态码未知") : NiuBLECL(" · 业务确认成功")))
        switch expectedChild {
        case 0x01:
            controlState = .awaitingInfo
        case 0x02:
            controlState = .ready
        default:
            invalidate()
            return
        }
        gateChangeHandler?()
    }

    private func cleanupModuleIfNeeded() {
        guard !moduleCleanedUp else { return }
        moduleCleanedUp = true
        (module as? NiuBLEAuthorizedNavigationModuleCleanup)?.endAuthorizedNavigationModule()
    }

    /// Builds one Play-only BLE20 compatibility frame through the same authorized
    /// session protection and additive frame checksum used by legacy controls.
    func compatibilityProtectedFrame(header: [UInt8], plaintext: Data) throws -> Data? {
        guard isReady, module.protocolVersion == 20 else { return nil }
        return try NiuBLEPlayCompatSchedule.protectedFrame(header: header, plaintext: plaintext) { block in
            try module.protectNavigationControlPayload(block)
        }
    }

    func compatibilityStartFrame(chunkCount: Int, checksumValue: UInt32) throws -> Data? {
        guard isReady, module.protocolVersion == 20,
              let checksum = UInt16(exactly: checksumValue & 0xFFFF) else { return nil }
        return NiuBLEImageFrame.legacyStart(version: 20,
                                            target: module.targetID,
                                            chunkCount: chunkCount,
                                            checksum: checksum) { block in
            try module.protectNavigationControlPayload(block)
        }
    }

    func compatibilityInfoFrame(width: Int, height: Int, byteLength: Int) throws -> Data? {
        guard isReady, module.protocolVersion == 20 else { return nil }
        return NiuBLEImageFrame.legacyInfo(version: 20,
                                           target: module.targetID,
                                           width: width,
                                           height: height,
                                           jpegLength: byteLength) { block in
            try module.protectNavigationControlPayload(block)
        }
    }

    func compatibilityChunkFrame(index: Int, payload: Data) -> Data? {
        guard isReady, module.protocolVersion == 20 else { return nil }
        return NiuBLEImageFrame.chunk(version: 20,
                                      target: module.targetID,
                                      index: index,
                                      retransmit: false,
                                      payload: payload)
    }

    /// Strict rejection/malformed guard for standard navigation notifications.
    /// Valid ACKs (success or incomplete business hints) return nil so normal
    /// parsing can advance the sender. A malformed reply addressed to this
    /// module invalidates the provider instead of letting it turn into a timeout.
    private func standardProtocolFailureReason(_ data: Data) -> String? {
        if let rejection = compatibilityRejectionReason(data) { return rejection }
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return nil }
        if module.protocolVersion == 21 {
            guard bytes.count >= 2, bytes[0] == 0x5A, bytes[1] == 0xA5 else { return nil }
            guard bytes.count >= 5, bytes[4] == 0x8D || bytes[4] == 0xCD else { return nil }
            let targetByte = UInt8(truncatingIfNeeded: module.targetID)
            guard bytes.count >= 7 else { return NiuBLECL("协议 21 · 仪表回执长度无效") }
            let subtype = Int(bytes[6])
            guard (1...4).contains(subtype) else { return nil }
            if bytes[5] != targetByte {
                return NiuBLECL("协议 21 · 仪表回执目标不匹配")
            }
            if subtype == 1 || subtype == 2 {
                if NiuBLEImageFrame.reply(version: 21,
                                          target: module.targetID,
                                          frame: data,
                                          expectedSubtype: subtype,
                                          expectedIndex: nil) == .accepted {
                    return nil
                }
                return NiuBLECL("协议 21 · 仪表控制回执格式错误")
            }
            if subtype == 3 {
                guard bytes.count >= 11 else { return NiuBLECL("协议 21 · 分片回执长度错误") }
                let echoed = Self.bigEndianUInt32(bytes, offset: 7)
                guard let index = UInt16(exactly: echoed),
                      case .chunk(let decodedIndex, let field) = NiuBLEImageFrame.reply(
                          version: 21,
                          target: module.targetID,
                          frame: data,
                          expectedSubtype: 0x03,
                          expectedIndex: Int(index)),
                      decodedIndex == Int(index) else {
                    return NiuBLECL("协议 21 · 分片回执格式错误")
                }
                do {
                    let group = try NiuBLEProjectionInnerAckCodec.decodeGroup(field, group: 0...index)
                    switch group.status {
                    case .success, .missing:
                        return nil
                    default:
                        return NiuBLECL("协议 21 · 仪表业务错误状态 {1}",
                                        [String(describing: (group.status.rawValue))])
                    }
                } catch let error as NiuBLEProjectionInnerAckError {
                    return NiuBLECL("协议 21 · 业务回执校验失败（") + error.description + NiuBLECL("）")
                } catch {
                    return NiuBLECL("协议 21 · 业务回执格式错误")
                }
            }
            guard bytes.count >= 11 else { return NiuBLECL("协议 21 · 补发回执长度错误") }
            let echoed = Self.bigEndianUInt32(bytes, offset: 7)
            guard let index = UInt16(exactly: echoed),
                  case .retransmit(let decodedIndex) = NiuBLEImageFrame.reply(
                      version: 21,
                      target: module.targetID,
                      frame: data,
                      expectedSubtype: 0x04,
                      expectedIndex: Int(index)),
                  decodedIndex == Int(index) else {
                return NiuBLECL("协议 21 · 补发回执格式错误")
            }
            return nil
        }
        guard module.protocolVersion == 10 || module.protocolVersion == 20 else { return nil }
        let command = bytes[0]
        guard command == 0x04 || command == 0x05 else { return nil }
        guard bytes.count == 20 else {
            return NiuBLECL("协议 {1} · 分片回执长度错误", [String(describing: (module.protocolVersion))])
        }
        guard NiuBLEPlayCompatSchedule.checksum(bytes, count: 19) == bytes[19] else {
            return NiuBLECL("协议 {1} · 分片回执校验失败", [String(describing: (module.protocolVersion))])
        }
        let echoed = (UInt32(bytes[1]) << 24) | (UInt32(bytes[2]) << 16) |
            (UInt32(bytes[3]) << 8) | UInt32(bytes[4])
        guard let index = UInt16(exactly: echoed) else {
            return NiuBLECL("协议 {1} · 分片回执索引无效", [String(describing: (module.protocolVersion))])
        }
        if command == 0x05 {
            guard case .retransmit(let decodedIndex) = NiuBLEImageFrame.reply(
                version: module.protocolVersion,
                target: module.targetID,
                frame: data,
                expectedSubtype: 0x05,
                expectedIndex: Int(index)),
                decodedIndex == Int(index) else {
                return NiuBLECL("协议 {1} · 补发回执格式错误", [String(describing: (module.protocolVersion))])
            }
            return nil
        }
        guard case .chunk(let decodedIndex, let field) = NiuBLEImageFrame.reply(
            version: module.protocolVersion,
            target: module.targetID,
            frame: data,
            expectedSubtype: 0x04,
            expectedIndex: Int(index)),
            decodedIndex == Int(index) else {
            return NiuBLECL("协议 {1} · 分片回执格式错误", [String(describing: (module.protocolVersion))])
        }
        do {
            let acknowledged = try NiuBLEProjectionInnerAckCodec.decode(
                Data(bytes[1..<19]),
                expectedEchoedIndex: echoed,
                group: 0...index
            )
            switch acknowledged.status {
            case .success, .missing:
                return nil
            default:
                return NiuBLECL("协议 {1} · 仪表业务错误状态 {2}",
                                [String(describing: (module.protocolVersion)),
                                 String(describing: (acknowledged.status.rawValue))])
            }
        } catch let error as NiuBLEProjectionInnerAckError {
            return NiuBLECL("协议 {1} · 业务回执校验失败（{2}）",
                            [String(describing: (module.protocolVersion)), error.description])
        } catch {
            return NiuBLECL("协议 {1} · 业务回执格式错误", [String(describing: (module.protocolVersion))])
        }
    }

    /// Recognizes only explicit refusal frames from the current authorized module.
    /// Missing ACKs and unrelated notifications are ignored.
    func compatibilityRejectionReason(_ data: Data) -> String? {
        guard isReady else { return nil }
        if module.protocolVersion == 21 {
            let bytes = [UInt8](data)
            if (bytes.count == 9 || bytes.count == 10), bytes[4] == 0xCD || bytes[4] == 0x8D {
                for child in 1...2 {
                    if let failure = NiuBLEImageFrame.controlFailure21(data,
                                                                        target: module.targetID,
                                                                        child: child) {
                        return failure
                    }
                }
            }
            if (bytes.count == 13 || bytes.count == 14),
               bytes[4] == 0xCD || (bytes.count == 14 && bytes[4] == 0x8D),
               let indexValue = UInt16(exactly: Self.bigEndianUInt32(bytes, offset: 7)),
               let failure = NiuBLEImageFrame.chunkFailure21(
                   target: module.targetID,
                   frame: data,
                   expectedSubtype: Int(bytes[6]),
                   expectedIndex: Int(indexValue)) {
                return failure
            }
            return nil
        }
        let bytes = [UInt8](data)
        guard bytes.count == 20, bytes[0] == 1, bytes[2] == 0,
              NiuBLEPlayCompatSchedule.checksum(bytes, count: 19) == bytes[19] else {
            return nil
        }
        let command = bytes[1]
        if command == 0xC1 || command == 0xE1 || command == 0xC2 || command == 0xE2 {
            return NiuBLECL("初始化 · 仪表明确拒绝或异常（0x") + String(format: "%02X", Int(command)) + "）"
        }
        guard command == 0xCD || command == 0x8D else { return nil }
        for child in 1...2 {
            let frame = Data(bytes)
            guard let body = NiuBLEImageFrame.legacyControlBody(
                version: module.protocolVersion,
                target: module.targetID,
                expectedChild: child,
                frame: frame,
                command: command,
                unprotect: { try module.unprotectNavigationControlReplyPayload($0) }
            ) else { continue }
            let stage = child == 1 ? NiuBLECL("开始传输") : NiuBLECL("图片信息")
            if command == 0xCD { return stage + NiuBLECL(" · 仪表异常回执 CD") }
            if let status = module.controlStatus(child: child, decoded: body), status != 0 {
                return stage + NiuBLECL(" · 仪表返回异常（状态 {1}）", [String(describing: (status))])
            }
            return nil
        }
        return nil
    }

    /// Returns a typed chunk ACK only for an outer-checksummed legacy command-04
    /// frame matching the active window. Only `.confirmed` (status success) may
    /// confirm; `.missing` is incomplete and explicit errors are reported as rejected.
    func compatibilityChunkAcknowledgement(_ data: Data,
                                             groupSize: Int,
                                             chunkCount: Int) -> NiuBLEPlayCompatChunkAck? {
        guard isReady, groupSize > 0, chunkCount > 0 else { return nil }
        let bytes = [UInt8](data)
        if module.protocolVersion == 21 {
            guard bytes.count == 27, bytes[6] == 0x03 else { return nil }
            let echoed = (UInt32(bytes[7]) << 24) | (UInt32(bytes[8]) << 16) |
                (UInt32(bytes[9]) << 8) | UInt32(bytes[10])
            guard echoed < UInt32(chunkCount) else { return nil }
            guard let index = UInt16(exactly: echoed),
                  case .chunk(let decodedIndex, let field) = NiuBLEImageFrame.reply(
                      version: 21,
                      target: module.targetID,
                      frame: data,
                      expectedSubtype: 0x03,
                      expectedIndex: Int(index)),
                  decodedIndex == Int(index) else { return nil }
            let groupStart = Int(echoed) / groupSize * groupSize
            do {
                let acknowledged = try NiuBLEProjectionInnerAckCodec.decodeGroup(
                    field,
                    group: UInt16(groupStart)...index
                )
                switch acknowledged.status {
                case .success:
                    return .confirmed(through: Int(echoed))
                case .missing:
                    return .missing(through: Int(echoed))
                default:
                    return .rejected(through: Int(echoed),
                                     reason: NiuBLECL("仪表返回显式业务错误状态 {1}",
                                                      [String(describing: (acknowledged.status.rawValue))]))
                }
            } catch let error as NiuBLEProjectionInnerAckError {
                switch error {
                case .checksumFailure, .unstable, .wrongSequence:
                    return .rejected(through: Int(echoed), reason: error.description)
                default:
                    return nil
                }
            } catch {
                return nil
            }
        }
        guard bytes.count == 20, bytes[0] == 0x04,
              NiuBLEPlayCompatSchedule.checksum(bytes, count: 19) == bytes[19] else { return nil }
        let echoed = (UInt32(bytes[1]) << 24) | (UInt32(bytes[2]) << 16) |
            (UInt32(bytes[3]) << 8) | UInt32(bytes[4])
        guard echoed < UInt32(chunkCount) else { return nil }
        let groupStart = Int(echoed) / groupSize * groupSize
        do {
            let acknowledged = try NiuBLEProjectionInnerAckCodec.decode(
                Data(bytes[1..<19]),
                expectedEchoedIndex: echoed,
                group: UInt16(groupStart)...UInt16(echoed)
            )
            switch acknowledged.status {
            case .success:
                return .confirmed(through: Int(echoed))
            case .missing:
                return .missing(through: Int(echoed))
            default:
                return .rejected(through: Int(echoed),
                                 reason: NiuBLECL("仪表返回显式业务错误状态 {1}", [String(describing: (acknowledged.status.rawValue))]))
            }
        } catch let error as NiuBLEProjectionInnerAckError {
            switch error {
            case .checksumFailure, .unstable, .wrongSequence:
                return .rejected(through: Int(echoed), reason: error.description)
            default:
                return nil
            }
        } catch {
            return nil
        }
    }

    private static func bindingMatches(context: NiuLiveVehicleConnectionContext,
                                       module: NiuBLEAuthorizedNavigationModule) -> Bool {
        let supportedVersion = context.protocolVersion == 10
            || context.protocolVersion == 20
            || context.protocolVersion == 21
        guard module.isReady,
              context.connectionGeneration > 0,
              supportedVersion,
              module.peerUUID == context.peerIdentifier,
              module.connectionGeneration == context.connectionGeneration,
              module.protocolVersion == context.protocolVersion,
              (23...517).contains(module.mtu),
              (0...255).contains(module.targetID) else {
            return false
        }
        if let task = (module as? NiuBLENavigationTaskLimits)?.navigationTaskMTU,
           !(23...517).contains(task) { return false }
        if let policy = (module as? NiuBLEAuthorizedNavigationChecksumSource)?.fileChecksumPolicy,
           policy.target != module.targetID { return false }
        if module.protocolVersion == 21 {
            // v2.1 needs an explicit navigation-control capability; the legacy
            // protected-control format never substitutes for it.
            guard (module as? NiuBLEAuthorizedNavigationV21Module)?
                .supportsV21NavigationControl == true else {
                return false
            }
        }
        return true
    }

    private static func bigEndianUInt32(_ bytes: [UInt8], offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }
}

/// Small testable post-grant binding for the built-in Kqi authorized capability
/// resolver. An independently supplied resolver or foreign provider remains
/// authoritative; otherwise only the exact validated context is offered to the
/// optional module factory. Stale contexts/providers are invalidated exactly once.
final class NiuBLEAuthorizedNavigationHandoff {
    typealias Resolver = (NiuLiveVehicleConnectionContext) -> NiuLiveVehicleAuthorizedCapabilities?
    typealias ModuleFactory = (NiuLiveVehicleConnectionContext) -> NiuBLEAuthorizedNavigationModule?

    private(set) var provider: NiuBLEAuthorizedNavigationModuleProvider?
    private(set) var boundContext: NiuLiveVehicleConnectionContext?
    private var invalidationToken: UInt64 = 0

    func resolve(context: NiuLiveVehicleConnectionContext,
                 independentlySuppliedResolver: Resolver? = nil,
                 moduleFactory: ModuleFactory? = nil,
                 hostBindingIsCurrent: () -> Bool = { true },
                 hasForeignNavigationProvider: () -> Bool = { false })
        -> NiuLiveVehicleAuthorizedCapabilities? {
        if let independentlySuppliedResolver {
            invalidate()
            return independentlySuppliedResolver(context)
        }
        if let provider, boundContext == context, provider.isBound {
            return NiuLiveVehicleAuthorizedCapabilities(
                capabilities: .bluetoothNavigation,
                bluetoothNavigationSource: provider)
        }
        invalidate()
        let token = invalidationToken
        guard hostBindingIsCurrent(),
              !hasForeignNavigationProvider(),
              context.connectionGeneration > 0,
              context.protocolVersion == 10
                || context.protocolVersion == 20
                || context.protocolVersion == 21,
              let moduleFactory else {
            return nil
        }
        guard let module = moduleFactory(context) else { return nil }
        guard token == invalidationToken,
              hostBindingIsCurrent(),
              !hasForeignNavigationProvider() else {
            (module as? NiuBLEAuthorizedNavigationModuleCleanup)?
                .endAuthorizedNavigationModule()
            return nil
        }
        let candidate = NiuBLEAuthorizedNavigationModuleProvider(context: context,
                                                                module: module)
        guard candidate.isBound else {
            candidate.invalidate()
            return nil
        }
        provider = candidate
        boundContext = context
        return NiuLiveVehicleAuthorizedCapabilities(
            capabilities: .bluetoothNavigation,
            bluetoothNavigationSource: candidate)
    }

    /// Idempotent: clears the bound provider and invalidates the module once.
    func invalidate() {
        invalidationToken &+= 1
        let previous = provider
        provider = nil
        boundContext = nil
        previous?.invalidate()
    }
}

/// Forwards one adapter provider while hopping any off-main reply onto the main
/// queue and re-syncing the controller afterwards. The engine still validates
/// the reply identity, deadline and generation.
private final class NiuLiveAuthorizationProviderBridge: NiuVehicleAuthorizationProvider {
    private let inner: NiuVehicleAuthorizationProvider
    private let onResolved: () -> Void

    init(inner: NiuVehicleAuthorizationProvider,
         onResolved: @escaping () -> Void) {
        self.inner = inner
        self.onResolved = onResolved
    }

    var isLiveAuthorizedAdapter: Bool { inner.isLiveAuthorizedAdapter }
    var authorizedConnectionGeneration: UInt64? { inner.authorizedConnectionGeneration }
    /// Must be forwarded explicitly: the engine only sees this bridge, and the
    /// protocol-extension default would otherwise hide concrete readiness.
    var readyToAuthenticateGeneration: UInt64? { inner.readyToAuthenticateGeneration }

    func beginAuthorization(_ request: NiuVehicleAuthorizationRequest,
                            respond: @escaping (NiuVehicleAuthorizationResponse) -> Void) {
        inner.beginAuthorization(request) { [weak self] response in
            let deliver = {
                respond(response)
                self?.onResolved()
            }
            if Thread.isMainThread {
                deliver()
            } else {
                DispatchQueue.main.async(execute: deliver)
            }
        }
    }

    func cancelAuthorization(_ identity: NiuVehicleAuthorizationIdentity) {
        inner.cancelAuthorization(identity)
    }
}

/// Pure timing policy for the NIU two-step BLE authorization handshake.
/// Protocol 20 waits for a confirmed subscription before the first frame and
/// briefly spaces the two handshake writes. The same monotonic clock domain
/// must feed every timestamp.
public enum NiuKqiAuthTiming {
    public static let subscriptionToFirstFrame: TimeInterval = 0.125
    public static let validReplyToSecondFrame: TimeInterval = 0.010

    public static func requiresPacing(measuredProtocolVersion: Int?,
                                      accountProtocolVersion: Int) -> Bool {
        if let measured = measuredProtocolVersion, [10, 20, 21].contains(measured) {
            return measured == 20
        }
        return accountProtocolVersion == 20
    }

    public static func remainingFirstFrameDelay(
        now: TimeInterval,
        notificationListeningAt: TimeInterval?
    ) -> TimeInterval {
        guard let start = notificationListeningAt, now.isFinite, start.isFinite else {
            return subscriptionToFirstFrame
        }
        let elapsed = max(0, now - start)
        return max(0, subscriptionToFirstFrame - elapsed)
    }

    public static func remainingSecondFrameDelay(
        now: TimeInterval,
        validReplyAt: TimeInterval?
    ) -> TimeInterval {
        guard let reply = validReplyAt, now.isFinite, reply.isFinite else { return 0 }
        let elapsed = max(0, now - reply)
        return max(0, validReplyToSecondFrame - elapsed)
    }
}

public enum NiuKqiAuthLogPhase: String, Equatable, Sendable {
    case preparing
    case firstFrame
    case reply
    case secondFrame
    case finished
}

public enum NiuKqiAuthLogReplyKind: String, Equatable, Sendable {
    case b4 = "B4"
    case v94 = "94"
    case d4 = "D4"
    case f4 = "F4"
    case other = "OTHER"

    /// Whitelisted reply classification. No payload bytes are retained.
    public static func classify(_ data: Data) -> NiuKqiAuthLogReplyKind {
        let bytes = [UInt8](data.prefix(2))
        guard bytes.count == 2, bytes[0] == 0x01 else { return .other }
        switch bytes[1] {
        case 0xb4: return .b4
        case 0x94: return .v94
        case 0xd4: return .d4
        case 0xf4: return .f4
        default: return .other
        }
    }
}

/// No names, identifiers or credential material in exported pairing events.
public enum NiuWheelPairingEvent: Equatable, Sendable {
    case bound, previousPair, needsConfirmation, confirmed, skipped, conflict, changed
    case saved, saveFailed, rejected

    func localizedText() -> String {
        switch self {
        case .bound: return NiuBLECL("魔术轮匹配 · 当前车辆已绑定此仪表")
        case .previousPair: return NiuBLECL("魔术轮匹配 · 与历史绑定一致，仍需车辆认证")
        case .needsConfirmation: return NiuBLECL("魔术轮匹配 · 无已验证绑定，等待确认车辆与蓝牙预设")
        case .confirmed: return NiuBLECL("魔术轮匹配 · 已确认本次尝试，等待车辆认证")
        case .skipped: return NiuBLECL("魔术轮匹配 · 已跳过本次辅助连接")
        case .conflict: return NiuBLECL("魔术轮匹配 · 车辆与仪表绑定冲突，请核对账号车辆和蓝牙预设")
        case .changed: return NiuBLECL("魔术轮匹配 · 车辆凭据、预设或连接已变化，已取消认证")
        case .saved: return NiuBLECL("魔术轮匹配 · 车辆认证通过，已绑定此仪表")
        case .saveFailed: return NiuBLECL("魔术轮匹配 · 车辆认证通过，但未能保存绑定")
        case .rejected: return NiuBLECL("魔术轮匹配 · 仪表拒绝认证，未更改绑定")
        }
    }
}

public enum NiuKqiAuthLogBinding: String, Equatable, Sendable {
    case matched
    case mismatched
    case unbound
    case unknown
}

public enum NiuKqiAuthLogVersionState: String, Equatable, Sendable {
    case matched
    case mismatched
    case unknown
}

public enum NiuKqiAuthLogOutcome: String, Equatable, Sendable {
    case authorized
    case rejected
    case abnormal
    case timeout
    case disconnected
    case localFailure
}

/// Controlled, exportable handshake diagnostic. It has no payload, key,
/// identifier or free-text error field, so callers cannot leak raw data.
public struct NiuKqiAuthDiagnostic: Equatable, Sendable {
    public let phase: NiuKqiAuthLogPhase
    public let accountProtocolVersion: Int
    public let measuredProtocolVersion: Int?
    public let authProtocolVersion: Int
    public let binding: NiuKqiAuthLogBinding
    public let subscriptionToFirstFrameMilliseconds: Int?
    public let writeToReplyMilliseconds: Int?
    public let replyToSecondFrameMilliseconds: Int?
    public let replyKind: NiuKqiAuthLogReplyKind?
    public let outcome: NiuKqiAuthLogOutcome?

    public init(phase: NiuKqiAuthLogPhase,
                accountProtocolVersion: Int,
                measuredProtocolVersion: Int?,
                authProtocolVersion: Int,
                binding: NiuKqiAuthLogBinding,
                subscriptionToFirstFrameMilliseconds: Int? = nil,
                writeToReplyMilliseconds: Int? = nil,
                replyToSecondFrameMilliseconds: Int? = nil,
                replyKind: NiuKqiAuthLogReplyKind? = nil,
                outcome: NiuKqiAuthLogOutcome? = nil) {
        self.phase = phase
        self.accountProtocolVersion = accountProtocolVersion
        self.measuredProtocolVersion = measuredProtocolVersion
        self.authProtocolVersion = authProtocolVersion
        self.binding = binding
        self.subscriptionToFirstFrameMilliseconds = subscriptionToFirstFrameMilliseconds
        self.writeToReplyMilliseconds = writeToReplyMilliseconds
        self.replyToSecondFrameMilliseconds = replyToSecondFrameMilliseconds
        self.replyKind = replyKind
        self.outcome = outcome
    }

    public var versionState: NiuKqiAuthLogVersionState {
        guard let measured = measuredProtocolVersion else { return .unknown }
        return accountProtocolVersion == authProtocolVersion && measured == authProtocolVersion
            ? .matched : .mismatched
    }

    public func localizedText() -> String {
        let phaseText: String
        switch phase {
        case .preparing: phaseText = NiuBLECL("准备")
        case .firstFrame: phaseText = NiuBLECL("首帧")
        case .reply: phaseText = NiuBLECL("有效回复")
        case .secondFrame: phaseText = NiuBLECL("次帧")
        case .finished: phaseText = NiuBLECL("结束")
        }
        let measuredText = measuredProtocolVersion.map { "v\($0)" } ?? NiuBLECL("未知")
        let versionText: String
        switch versionState {
        case .matched: versionText = NiuBLECL("匹配")
        case .mismatched: versionText = NiuBLECL("不一致")
        case .unknown: versionText = NiuBLECL("未知")
        }
        let bindingText: String
        switch binding {
        case .matched: bindingText = NiuBLECL("匹配")
        case .mismatched: bindingText = NiuBLECL("不一致")
        case .unbound: bindingText = NiuBLECL("未绑定")
        case .unknown: bindingText = NiuBLECL("未知")
        }
        let replyText: String
        if let replyKind {
            switch replyKind {
            case .b4: replyText = "B4"
            case .v94: replyText = "94"
            case .d4: replyText = "D4"
            case .f4: replyText = "F4"
            case .other: replyText = NiuBLECL("其他")
            }
        } else {
            replyText = "—"
        }
        let outcomeText: String
        if let outcome {
            switch outcome {
            case .authorized: outcomeText = NiuBLECL("成功")
            case .rejected: outcomeText = NiuBLECL("明确拒绝")
            case .abnormal: outcomeText = NiuBLECL("异常")
            case .timeout: outcomeText = NiuBLECL("超时")
            case .disconnected: outcomeText = NiuBLECL("断连")
            case .localFailure: outcomeText = NiuBLECL("本地失败")
            }
        } else {
            outcomeText = "—"
        }
        func milliseconds(_ value: Int?) -> String {
            guard let value else { return "—" }
            return String(max(0, value))
        }
        return NiuBLECL("车辆认证诊断 · 阶段 {1} · 账号版 {2} · 仪表实测 {3} · 实际认证 {4} · 版本{5} · 车辆/蓝牙{6} · 订阅→首帧 {7}ms · 发送→回复 {8}ms · 回复→次帧 {9}ms · 回复类型 {10} · 结果 {11}", [
            phaseText,
            "v\(accountProtocolVersion)",
            measuredText,
            "v\(authProtocolVersion)",
            versionText,
            bindingText,
            milliseconds(subscriptionToFirstFrameMilliseconds),
            milliseconds(writeToReplyMilliseconds),
            milliseconds(replyToSecondFrameMilliseconds),
            replyText,
            outcomeText
        ])
    }
}

/// Bounded, in-memory BLE diagnostic log.
///
/// It stores only controlled event codes with numeric metadata and timestamps.
/// There is deliberately no free-text API, so raw bytes, identifiers, names,
/// credentials, user data and device error strings cannot be recorded. RX
/// notifications are aggregated and throttled; totals stay exact.
public struct NiuBLEDiagnosticLog {
    public enum TestKind: Int, Equatable {
        case notificationConfiguration = 1
        case sampleWrite = 2
        case navigationCompact = 3
        case navigationFull = 4
        case navigationImage = 5
    }

    public enum TestState: Int, Equatable {
        case started = 1
        case succeeded = 2
        case failed = 3
        case cancelled = 4
        case unavailable = 5
    }

    public enum Event: Equatable {
        case connected(serviceCount: Int)
        case serviceMatched(protocolVersion: Int,
                            notifyRole: Bool,
                            transmitRole: Bool,
                            acknowledgedWrite: Bool)
        case limits(withResponse: Int, withoutResponse: Int)
        case disconnected(code: Int)
        case notificationRequest(enable: Bool)
        case notificationConfirmed(enable: Bool, elapsedMilliseconds: Int)
        case notificationFailed(enable: Bool, elapsedMilliseconds: Int, errorCode: Int)
        case notificationTimedOut(enable: Bool, elapsedMilliseconds: Int)
        case notifications(count: Int, bytes: Int)
        case transmitStart(bytes: Int)
        case transmitComplete(bytes: Int, elapsedMilliseconds: Int)
        case transmitFailure(bytes: Int, errorCode: Int)
        case acknowledgement(group: Int, missing: Int)
        case test(kind: TestKind, state: TestState, packets: Int, bytes: Int)
        case vehicleAuthorization(offline: Bool,
                                  state: NiuVehicleAuthorizationLogState,
                                  attempt: Int,
                                  reason: NiuVehicleAuthorizationLogReason)
        case photoStage(String)
        case kqiAuthorization(NiuKqiAuthDiagnostic)
        case wheelPairing(NiuWheelPairingEvent)
        case navigationStream(NiuNavigationStreamLog)
        /// Frame-level diagnostic. Hex is truncated by the caller and never
        /// contains credentials, device names or addresses.
        case frame(direction: FrameDirection, bytes: Int, hex: String)
    }

    public enum FrameDirection: String, Equatable {
        case tx
        case rx
    }

    public struct Entry: Equatable {
        public let sequence: Int
        public let timestamp: Date
        public let event: Event

        public init(sequence: Int, timestamp: Date, event: Event) {
            self.sequence = sequence
            self.timestamp = timestamp
            self.event = event
        }
    }

    public let capacity: Int
    public let notificationAggregationInterval: TimeInterval

    public private(set) var entries: [Entry] = []
    public private(set) var droppedCount = 0
    public private(set) var startedAt: Date?
    public private(set) var rxPackets = 0
    public private(set) var rxBytes = 0
    public private(set) var txWrites = 0
    public private(set) var txBytes = 0
    public private(set) var txFailures = 0
    public private(set) var acknowledgedGroups = 0

    private var nextSequence = 1
    private var lastNotificationFlush: Date?
    private var pendingNotificationCount = 0
    private var pendingNotificationBytes = 0
    private var pendingNotificationStartedAt: Date?

    public init(capacity: Int = 256, notificationAggregationInterval: TimeInterval = 1) {
        self.capacity = max(1, capacity)
        let interval = notificationAggregationInterval.isFinite ? notificationAggregationInterval : 1
        self.notificationAggregationInterval = max(0, interval)
    }

    public var entryCount: Int { entries.count }

    public func elapsed(at date: Date) -> TimeInterval {
        guard let startedAt else { return 0 }
        return max(0, date.timeIntervalSince(startedAt))
    }

    public func recentEntries(limit: Int) -> ArraySlice<Entry> {
        guard limit > 0 else { return entries.suffix(0) }
        return entries.suffix(limit)
    }

    public mutating func record(_ event: Event, at date: Date) {
        if startedAt == nil {
            startedAt = date
        }
        switch event {
        case .notifications(let count, let bytes):
            rxPackets += max(0, count)
            rxBytes += max(0, bytes)
            pendingNotificationCount += max(0, count)
            pendingNotificationBytes += max(0, bytes)
            if pendingNotificationStartedAt == nil {
                pendingNotificationStartedAt = date
            }
            if let last = lastNotificationFlush,
               date.timeIntervalSince(last) < notificationAggregationInterval {
                return
            }
            flushPendingNotification(at: date)
        case .transmitStart(let bytes):
            flushPendingNotification(at: date)
            txWrites += 1
            txBytes += max(0, bytes)
            append(event, at: date)
        case .transmitFailure:
            flushPendingNotification(at: date)
            txFailures += 1
            append(event, at: date)
        case .acknowledgement:
            flushPendingNotification(at: date)
            acknowledgedGroups += 1
            append(event, at: date)
        default:
            flushPendingNotification(at: date)
            append(event, at: date)
        }
    }

    public mutating func flush(at date: Date) {
        flushPendingNotification(at: date)
    }

    public mutating func clear(at date: Date? = nil) {
        entries.removeAll()
        droppedCount = 0
        startedAt = date
        rxPackets = 0
        rxBytes = 0
        txWrites = 0
        txBytes = 0
        txFailures = 0
        acknowledgedGroups = 0
        nextSequence = 1
        lastNotificationFlush = nil
        pendingNotificationCount = 0
        pendingNotificationBytes = 0
        pendingNotificationStartedAt = nil
    }

    /// Emits a pending RX aggregate with its original timestamp, so a later
    /// non-notification event never appears before an earlier RX burst.
    private mutating func flushPendingNotification(at date: Date) {
        guard pendingNotificationCount > 0 || pendingNotificationBytes > 0 else { return }
        let timestamp = pendingNotificationStartedAt ?? date
        pendingNotificationStartedAt = nil
        lastNotificationFlush = date
        let aggregated = Event.notifications(count: pendingNotificationCount,
                                             bytes: pendingNotificationBytes)
        pendingNotificationCount = 0
        pendingNotificationBytes = 0
        append(aggregated, at: timestamp)
    }

    private mutating func append(_ event: Event, at date: Date) {
        if entries.count >= capacity {
            entries.removeFirst()
            droppedCount += 1
        }
        entries.append(Entry(sequence: nextSequence, timestamp: date, event: event))
        nextSequence += 1
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value))
    }

    mutating func appendBigEndian(_ value: UInt32) {
        append(UInt8(truncatingIfNeeded: value >> 24))
        append(UInt8(truncatingIfNeeded: value >> 16))
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value))
    }

    /// These readers require a zero-based normalized Data instance.
    func readBigEndianUInt16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
    }

    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        UInt32(self[offset]) << 24
            | UInt32(self[offset + 1]) << 16
            | UInt32(self[offset + 2]) << 8
            | UInt32(self[offset + 3])
    }
}

// MARK: - Continuous navigation image stream (Foundation only)
//
// Transport-free state for the repeated local image test. An independently
// authorized provider may later inject capability and rate-sync evidence, but
// nothing here writes a radio. A local loopback success is never vehicle ACK.

public enum NiuNavigationImageSource: String, CaseIterable, Equatable, Sendable {
    case sample
    case currentProjection

    public var title: String {
        switch self {
        case .sample: return NiuBLECL("动态样图")
        case .currentProjection: return NiuBLECL("当前投屏画面")
        }
    }
}

public enum NiuNavigationFrameCadence: Int, CaseIterable, Equatable, Sendable {
    case one = 1
    case two = 2
    case five = 5

    public var interval: TimeInterval { 1 / Double(rawValue) }
    public var title: String { "\(rawValue) FPS" }
}

public enum NiuNavigationAuthorizationState: Equatable, Sendable {
    case noSession
    case staleGeneration(current: Int, expected: Int)
    case unsupported
    case navigationUnavailable
    case busy
    case disconnected
    case transportNotReady
    case rateNotReady
    case ready(generation: Int)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var detail: String {
        switch self {
        case .noSession:
            return NiuBLECL("未接入已授权适配器：真实通道不可用，连续图片只能在本地回环中验证。")
        case .staleGeneration(let current, let expected):
            return NiuBLECL("连接代已变更（适配器 {1}，当前 {2}）：旧证据作废，需要重新同步。", [String(describing: (current)), String(describing: (expected))])
        case .unsupported:
            return NiuBLECL("当前会话未提供导航图片能力，或能力未知。")
        case .navigationUnavailable:
            return NiuBLECL("当前会话导航不可用。")
        case .busy:
            return NiuBLECL("导航通道忙，请稍后重试。")
        case .disconnected:
            return NiuBLECL("蓝牙已断开。")
        case .transportNotReady:
            return NiuBLECL("传输通道尚未就绪。")
        case .rateNotReady:
            return NiuBLECL("速率同步尚未确认。")
        case .ready:
            return NiuBLECL("已授权且速率同步完成。")
        }
    }
}

/// Typed evidence that only a separately authorized provider may produce.
/// `navigationSupported == nil` means unknown and is never treated as ready.
public struct NiuNavigationAuthorizationEvidence: Equatable, Sendable {
    public var generation: Int
    public var hasSession: Bool
    public var connected: Bool
    public var navigationSupported: Bool?
    public var navigationAvailable: Bool
    public var busy: Bool
    public var transportReady: Bool
    public var rateReady: Bool

    public init(generation: Int,
                hasSession: Bool = true,
                connected: Bool = true,
                navigationSupported: Bool? = nil,
                navigationAvailable: Bool = true,
                busy: Bool = false,
                transportReady: Bool = true,
                rateReady: Bool = false) {
        self.generation = generation
        self.hasSession = hasSession
        self.connected = connected
        self.navigationSupported = navigationSupported
        self.navigationAvailable = navigationAvailable
        self.busy = busy
        self.transportReady = transportReady
        self.rateReady = rateReady
    }

    public func state(expectedGeneration: Int) -> NiuNavigationAuthorizationState {
        guard hasSession else { return .noSession }
        guard generation == expectedGeneration else {
            return .staleGeneration(current: generation, expected: expectedGeneration)
        }
        guard connected else { return .disconnected }
        guard navigationSupported == true else { return .unsupported }
        guard navigationAvailable else { return .navigationUnavailable }
        guard !busy else { return .busy }
        guard transportReady else { return .transportNotReady }
        guard rateReady else { return .rateNotReady }
        return .ready(generation: generation)
    }
}

public enum NiuNavigationSyncFailure: Int, Equatable, Sendable {
    case denied = 1
    case busy = 2
    case unsupported = 3
    case timeout = 4
    case disconnected = 5
    case revoked = 6
    case generationChanged = 7
    case transportLost = 8
    case capabilityLost = 9
    case cancelled = 10

    public var detail: String {
        switch self {
        case .denied: return NiuBLECL("已授权适配器拒绝了速率同步。")
        case .busy: return NiuBLECL("已授权适配器忙。")
        case .unsupported: return NiuBLECL("已授权适配器不支持速率同步。")
        case .timeout: return NiuBLECL("速率同步超时（5 秒）。")
        case .disconnected: return NiuBLECL("速率同步期间连接断开。")
        case .revoked: return NiuBLECL("授权已撤销或会话已失效。")
        case .generationChanged: return NiuBLECL("连接代已变更，旧同步结果作废。")
        case .transportLost: return NiuBLECL("传输通道已失去就绪状态。")
        case .capabilityLost: return NiuBLECL("导航能力或可用性已失效。")
        case .cancelled: return NiuBLECL("本地页面已离开，速率同步已取消。")
        }
    }
}

public enum NiuNavigationSyncPhase: Equatable, Sendable {
    case idle
    case unavailable(NiuNavigationAuthorizationState)
    case pending(generation: Int, attempt: Int, elapsedMilliseconds: Int)
    case confirmed(generation: Int, attempt: Int, elapsedMilliseconds: Int)
    case failed(generation: Int?, attempt: Int, reason: NiuNavigationSyncFailure)

    public var isPending: Bool {
        if case .pending = self { return true }
        return false
    }

    public var isConfirmed: Bool {
        if case .confirmed = self { return true }
        return false
    }
}

public enum NiuNavigationSyncReply: Equatable, Sendable {
    case confirmed
    case failed(NiuNavigationSyncFailure)
}

/// Small semantic coordinator for rate sync. It accepts only typed replies with
/// the current generation and current attempt, so stale or duplicate replies are
/// rejected even after a user-requested retry. Five-second timeout is checked
/// against caller-supplied monotonic time; no timer or sleep lives here.
public final class NiuNavigationSyncCoordinator {
    public static let timeoutInterval: TimeInterval = 5

    public private(set) var phase: NiuNavigationSyncPhase = .idle
    public private(set) var evidence: NiuNavigationAuthorizationEvidence?
    public private(set) var expectedGeneration = 0

    private var attempts = 0
    private var pendingStartedAt: TimeInterval?

    public init() {}

    @discardableResult
    public func update(evidence: NiuNavigationAuthorizationEvidence?,
                       expectedGeneration: Int) -> NiuNavigationSyncPhase {
        let previous = self.evidence
        let previousGeneration = self.expectedGeneration
        self.evidence = evidence
        self.expectedGeneration = expectedGeneration
        if phase.isPending || phase.isConfirmed {
            if evidence == nil || evidence?.hasSession == false {
                invalidate(.revoked)
            } else if previousGeneration != expectedGeneration
                        || previous?.generation != evidence?.generation {
                invalidate(.generationChanged)
            } else if evidence?.connected == false {
                invalidate(.disconnected)
            } else if evidence?.navigationSupported != true
                        || evidence?.navigationAvailable == false
                        || evidence?.busy == true {
                invalidate(.capabilityLost)
            } else if evidence?.transportReady == false {
                invalidate(.transportLost)
            }
        }
        return phase
    }

    @discardableResult
    public func start(now: TimeInterval) -> NiuNavigationSyncPhase {
        if phase.isPending || phase.isConfirmed { return phase }
        guard let evidence else {
            phase = .unavailable(.noSession)
            return phase
        }
        let state = evidence.state(expectedGeneration: expectedGeneration)
        switch state {
        case .rateNotReady:
            break
        case .ready:
            phase = .confirmed(generation: evidence.generation,
                               attempt: attempts,
                               elapsedMilliseconds: 0)
            return phase
        default:
            phase = .unavailable(state)
            return phase
        }
        attempts += 1
        pendingStartedAt = now
        phase = .pending(generation: evidence.generation, attempt: attempts, elapsedMilliseconds: 0)
        return phase
    }

    @discardableResult
    public func retry(now: TimeInterval) -> NiuNavigationSyncPhase {
        guard case .failed = phase else { return phase }
        phase = .idle
        return start(now: now)
    }

    @discardableResult
    public func expireIfNeeded(now: TimeInterval) -> Bool {
        guard case .pending(let generation, let attempt, _) = phase,
              let startedAt = pendingStartedAt else { return false }
        let elapsed = max(0, now - startedAt)
        if elapsed >= Self.timeoutInterval {
            pendingStartedAt = nil
            phase = .failed(generation: generation, attempt: attempt, reason: .timeout)
            return true
        }
        phase = .pending(generation: generation,
                         attempt: attempt,
                         elapsedMilliseconds: Int((elapsed * 1000).rounded()))
        return false
    }

    /// Returns true only when the reply is a valid answer to the current attempt.
    @discardableResult
    public func receive(_ reply: NiuNavigationSyncReply,
                        attempt: Int,
                        generation: Int,
                        now: TimeInterval) -> Bool {
        _ = expireIfNeeded(now: now)
        guard case .pending(let expectedGeneration, let currentAttempt, let elapsedMilliseconds) = phase,
              attempt == currentAttempt,
              generation == expectedGeneration,
              evidence?.generation == generation,
              evidence?.hasSession == true,
              evidence?.connected == true else { return false }
        pendingStartedAt = nil
        switch reply {
        case .confirmed:
            phase = .confirmed(generation: generation,
                               attempt: attempt,
                               elapsedMilliseconds: elapsedMilliseconds)
        case .failed(let reason):
            phase = .failed(generation: generation, attempt: attempt, reason: reason)
        }
        return true
    }

    public func invalidate(_ reason: NiuNavigationSyncFailure) {
        switch phase {
        case .pending(let generation, let attempt, _),
             .confirmed(let generation, let attempt, _):
            pendingStartedAt = nil
            phase = .failed(generation: generation, attempt: attempt, reason: reason)
        default:
            break
        }
    }

    public func detach() {
        evidence = nil
        pendingStartedAt = nil
        phase = .idle
    }
}

/// Fresh live snapshot supplied by the parent. `expectedGeneration` is the
/// current connection generation; `evidence` is nil when no live adapter exists.
public struct NiuNavigationCapabilitySnapshot: Equatable, Sendable {
    public let evidence: NiuNavigationAuthorizationEvidence?
    public let expectedGeneration: Int

    public init(evidence: NiuNavigationAuthorizationEvidence?, expectedGeneration: Int) {
        self.evidence = evidence
        self.expectedGeneration = expectedGeneration
    }
}

public struct NiuNavigationRateSyncReply: Equatable, Sendable {
    public let attempt: Int
    public let generation: Int
    public let outcome: NiuNavigationSyncReply

    public init(attempt: Int, generation: Int, outcome: NiuNavigationSyncReply) {
        self.attempt = attempt
        self.generation = generation
        self.outcome = outcome
    }
}

/// Optional capability+rate-sync interface implemented only by a separately
/// authorized navigation provider. It carries semantic evidence and typed
/// replies; it must never expose raw writes or grant readiness by itself.
public protocol NiuNavigationAuthorizedCapabilitySyncAdapter: AnyObject {
    var navigationCapabilityEvidence: NiuNavigationAuthorizationEvidence? { get }
    func requestNavigationRateSync(attempt: Int,
                                   generation: Int,
                                   completion: @escaping (NiuNavigationRateSyncReply) -> Void)
}

public enum NiuNavigationLocalScenario: Int, CaseIterable, Equatable, Sendable {
    case success
    case timeout

    public var title: String {
        switch self {
        case .success: return NiuBLECL("成功")
        case .timeout: return NiuBLECL("超时")
        }
    }
}

public enum NiuNavigationLocalSyncPhase: Equatable, Sendable {
    case idle
    case running(scenario: NiuNavigationLocalScenario, elapsedMilliseconds: Int)
    case succeeded(elapsedMilliseconds: Int)
    case timedOut(elapsedMilliseconds: Int)
}

/// Local-only rate-sync rehearsal. It uses real monotonic elapsed time and never
/// produces commands or live evidence.
public struct NiuNavigationLocalSyncSimulation {
    public static let successInterval: TimeInterval = 0.5
    public static let timeoutInterval: TimeInterval = 5

    public private(set) var phase: NiuNavigationLocalSyncPhase = .idle
    private var startedAt: TimeInterval?

    public init() {}

    @discardableResult
    public mutating func start(_ scenario: NiuNavigationLocalScenario,
                               now: TimeInterval) -> NiuNavigationLocalSyncPhase {
        startedAt = now
        phase = .running(scenario: scenario, elapsedMilliseconds: 0)
        return phase
    }

    @discardableResult
    public mutating func tick(now: TimeInterval) -> NiuNavigationLocalSyncPhase {
        guard case .running(let scenario, _) = phase, let startedAt else { return phase }
        let elapsed = max(0, now - startedAt)
        let limit = scenario == .success ? Self.successInterval : Self.timeoutInterval
        let milliseconds = Int((elapsed * 1000).rounded())
        if elapsed >= limit {
            self.startedAt = nil
            phase = scenario == .success
                ? .succeeded(elapsedMilliseconds: milliseconds)
                : .timedOut(elapsedMilliseconds: milliseconds)
        } else {
            phase = .running(scenario: scenario, elapsedMilliseconds: milliseconds)
        }
        return phase
    }

    public mutating func reset() {
        startedAt = nil
        phase = .idle
    }
}

public struct NiuNavigationStreamMetrics: Equatable, Sendable {
    public private(set) var capturedFrames = 0
    public private(set) var acceptedFrames = 0
    public private(set) var failedFrames = 0
    public private(set) var droppedFrames = 0
    public private(set) var completedFrames = 0
    public private(set) var successfulFrames = 0
    public private(set) var latencyTotalMilliseconds = 0.0
    public private(set) var startedAt: TimeInterval?
    public private(set) var endedAt: TimeInterval?

    public init() {}

    public mutating func begin(at now: TimeInterval) {
        self = NiuNavigationStreamMetrics()
        startedAt = now
    }

    public mutating func end(at now: TimeInterval) {
        guard let startedAt else { return }
        endedAt = max(startedAt, now)
    }

    public mutating func recordCaptured() { capturedFrames += 1 }
    public mutating func recordAccepted() { acceptedFrames += 1 }
    public mutating func recordDropped() { droppedFrames += 1 }

    public mutating func recordCompleted(success: Bool, latencyMilliseconds: Double) {
        completedFrames += 1
        if success { successfulFrames += 1 } else { failedFrames += 1 }
        latencyTotalMilliseconds += max(0, latencyMilliseconds)
    }

    public mutating func reset() { self = NiuNavigationStreamMetrics() }

    public func elapsed(at now: TimeInterval) -> TimeInterval {
        guard let startedAt else { return 0 }
        return max(0, (endedAt ?? now) - startedAt)
    }

    /// Successful share of completed transfers, not of captured frames.
    public var successPercent: Double? {
        guard completedFrames > 0 else { return nil }
        return Double(successfulFrames) / Double(completedFrames) * 100
    }

    public var meanLatencyMilliseconds: Double? {
        guard completedFrames > 0 else { return nil }
        return latencyTotalMilliseconds / Double(completedFrames)
    }

    public func successfulFPS(at now: TimeInterval) -> Double? {
        let elapsed = elapsed(at: now)
        guard elapsed > 0, successfulFrames > 0 else { return nil }
        return Double(successfulFrames) / elapsed
    }
}

public struct NiuNavigationFrame: Equatable, Sendable {
    public let id: Int
    public let generation: Int
    public let cadence: NiuNavigationFrameCadence

    public init(id: Int, generation: Int, cadence: NiuNavigationFrameCadence) {
        self.id = id
        self.generation = generation
        self.cadence = cadence
    }
}

public enum NiuNavigationFrameRejection: Int, Equatable, Sendable {
    case notRunning = 1
    case staleGeneration = 2
}

/// Bounded latest-only stream engine: one frame in flight and at most one
/// pending frame. New frames replace the pending one and count as dropped.
/// Completions carry a generation and frame ID, so late work after stop or
/// restart is ignored. The typed return values are the submission/result hooks
/// an authorized provider can reuse later; only local loopback is wired now.
public final class NiuNavigationFrameStreamEngine {
    public enum Submission: Equatable {
        case started(NiuNavigationFrame)
        case queued(NiuNavigationFrame, replaced: NiuNavigationFrame?)
        case rejected(NiuNavigationFrame, reason: NiuNavigationFrameRejection)
    }

    public enum Completion: Equatable {
        case startNext(NiuNavigationFrame)
        case finished(NiuNavigationFrame)
        case ignored(NiuNavigationFrame)
    }

    public private(set) var isRunning = false
    public private(set) var generation = 0
    public private(set) var inFlight: NiuNavigationFrame?
    public private(set) var pending: NiuNavigationFrame?
    public private(set) var metrics = NiuNavigationStreamMetrics()

    private var captureTimes: [Int: TimeInterval] = [:]

    public init() {}

    @discardableResult
    public func start(now: TimeInterval) -> Int {
        generation += 1
        isRunning = true
        inFlight = nil
        pending = nil
        captureTimes.removeAll()
        metrics.begin(at: now)
        return generation
    }

    public func stop(now: TimeInterval) {
        guard isRunning else { return }
        if inFlight != nil { metrics.recordDropped() }
        if pending != nil { metrics.recordDropped() }
        isRunning = false
        inFlight = nil
        pending = nil
        captureTimes.removeAll()
        metrics.end(at: now)
    }

    public func resetMetrics() {
        guard !isRunning else { return }
        metrics.reset()
    }

    @discardableResult
    public func submit(_ frame: NiuNavigationFrame, now: TimeInterval) -> Submission {
        guard isRunning, frame.generation == generation else {
            return .rejected(frame, reason: isRunning ? .staleGeneration : .notRunning)
        }
        metrics.recordCaptured()
        captureTimes[frame.id] = now
        if inFlight == nil {
            inFlight = frame
            metrics.recordAccepted()
            return .started(frame)
        }
        let replaced = pending
        if let replaced {
            captureTimes.removeValue(forKey: replaced.id)
            metrics.recordDropped()
        }
        pending = frame
        return .queued(frame, replaced: replaced)
    }

    @discardableResult
    public func complete(_ frame: NiuNavigationFrame,
                         success: Bool,
                         now: TimeInterval) -> Completion {
        guard isRunning,
              frame.generation == generation,
              inFlight?.id == frame.id else {
            return .ignored(frame)
        }
        let capturedAt = captureTimes.removeValue(forKey: frame.id) ?? now
        let latency = max(0, (now - capturedAt) * 1000)
        metrics.recordCompleted(success: success, latencyMilliseconds: latency)
        inFlight = nil
        if let next = pending {
            pending = nil
            inFlight = next
            metrics.recordAccepted()
            return .startNext(next)
        }
        return .finished(frame)
    }
}

public enum NiuNavigationStreamLogPhase: Int, Equatable, Sendable {
    case started = 1
    case stopped = 2
    case failed = 3
    case timedOut = 4
    case syncConfirmed = 5
}

/// Sanitized low-frequency summary. It deliberately carries no bytes, frame
/// IDs, device data or free text.
public struct NiuNavigationStreamLog: Equatable, Sendable {
    public let local: Bool
    public let phase: NiuNavigationStreamLogPhase
    public let completedFrames: Int
    public let failureCode: Int

    public init(local: Bool,
                phase: NiuNavigationStreamLogPhase,
                completedFrames: Int = 0,
                failureCode: Int = 0) {
        self.local = local
        self.phase = phase
        self.completedFrames = completedFrames
        self.failureCode = failureCode
    }
}

// MARK: - NIU KQi / Link credential + BLE handshake
//
// Ported from the MIT-licensed `BaesTheorem/niu-kqi` project (`niu_proto.py`,
// `NIUHandshake.swift`). Pure data transformation: no I/O, no credential logging.

struct NiuKqiCredentials: Equatable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "<vehicle credential>" }
    var debugDescription: String { description }
    var validForStorage: Bool {
        normalizedMac.utf8.count == 12 && normalizedMac.allSatisfy { $0.isHexDigit && $0.isASCII } &&
        !blePassword.isEmpty && [10, 20, 21].contains(protocolVersion)
    }
    let bleMac: String
    let blePassword: String
    let bleAes: String?
    let bleSign: String?
    let bleName: String?
    let protocolVersion: Int
    var vehicleLabel: String? = nil
    var projectionFeatures: [String: Bool]? = nil
    var panelSize: String? = nil

    var normalizedMac: String {
        bleMac.replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }

    var maskedMac: String {
        let mac = normalizedMac
        guard mac.count >= 12 else { return "****" }
        return "**:**:**:**:" + mac.suffix(4).prefix(2) + ":" + mac.suffix(2)
    }
}

/// Same-vehicle credential refresh helpers. The identity check uses the full
/// normalized BLE MAC, never the masked display suffix.
enum NiuKqiCredentialUpdate {
    static func sameVehicle(_ existing: NiuKqiCredentials, _ refreshed: NiuKqiCredentials) -> Bool {
        guard existing.validForStorage, refreshed.validForStorage else { return false }
        return existing.normalizedMac == refreshed.normalizedMac
    }

    /// Keeps existing display/capability metadata when the cloud credential
    /// response is partial, while allowing refreshed metadata to override it.
    static func merged(existing: NiuKqiCredentials,
                       refreshed: NiuKqiCredentials) -> NiuKqiCredentials? {
        guard sameVehicle(existing, refreshed) else { return nil }
        let features: [String: Bool]?
        if let refreshedFeatures = refreshed.projectionFeatures, !refreshedFeatures.isEmpty {
            features = (existing.projectionFeatures ?? [:]).merging(refreshedFeatures) { _, new in new }
        } else {
            features = existing.projectionFeatures
        }
        let merged = NiuKqiCredentials(
            bleMac: refreshed.bleMac,
            blePassword: refreshed.blePassword,
            bleAes: refreshed.bleAes ?? existing.bleAes,
            bleSign: refreshed.bleSign ?? existing.bleSign,
            bleName: refreshed.bleName ?? existing.bleName,
            protocolVersion: refreshed.protocolVersion,
            vehicleLabel: refreshed.vehicleLabel ?? existing.vehicleLabel,
            projectionFeatures: features,
            panelSize: refreshed.panelSize ?? existing.panelSize
        )
        return merged.validForStorage ? merged : nil
    }
}

enum NiuHotspotResult: Equatable {
    case pending
    case success
    case statusCode(Int)
    case wifiOccupied
    case bluetoothOccupied
    case abnormalCode(Int)
    case rejected
}

/// Network setup. Both formats contain recoverable credentials. Never trace the payload.
final class NiuHotspot20 {
    private(set) var dashboardRestart = false

    /// A v21 database write. Never substitute the other table or send an AP setup.
    static func restartDashboard(canBus: Bool?) -> NiuHotspot20? {
        guard let canBus else { return nil }
        let field: [UInt8] = canBus ? [5, 0, 11, 0, 0, 0, 12] : [16, 0, 82, 0, 201]
        let op = NiuHotspot20(command: 2, payload: field)
        op.dashboardRestart = true
        return op
    }

    private(set) var channelOccupied = false
    private(set) var result: NiuHotspotResult = .pending
    private(set) var frame: Data
    private let key: String?
    let protocolVersion: Int
    let isQuery: Bool
    /// True only for the explicit FX Pro 2025 phone-hotspot
    /// compatibility flow. It uses the 5A A5 wire format even when the
    /// negotiated BLE session itself is still v20.
    let fxPhoneCompatibility: Bool
    private var received = Data()
    private var pending21 = Data()
    private var terminal = false

    private init(_ body: [UInt8], key: String?) {
        self.key = key
        self.protocolVersion = 20
        self.isQuery = key != nil
        self.fxPhoneCompatibility = false
        self.frame = Data(body + [body.reduce(UInt8(0), &+)])
    }

    private init(command: UInt8, payload: [UInt8], fxPhoneCompatibility: Bool = false) {
        key = nil
        protocolVersion = 21
        isQuery = command == 1
        self.fxPhoneCompatibility = fxPhoneCompatibility
        let length = payload.count + 3
        var bytes: [UInt8] = [0x5a, 0xa5, UInt8(length >> 8), UInt8(truncatingIfNeeded: length), command]
        bytes += payload.map { $0 &+ 0x33 }
        let checksum = bytes.reduce(UInt8(0), &+)
        frame = Data(bytes + [checksum, 0x96])
    }

    // Dashboard creates the network. The phone sends no SSID or password.
    static func prepareDashboard(protocolVersion: Int, protectedDataAvailable: Bool) -> NiuHotspot20? {
        let body: [UInt8] = [9, 0, 0, 1, 0, 12, 0, 0, 1, 0, 13, 0, 0, 1, protectedDataAvailable ? 0 : 1]
        return writeFrame(body, protocolVersion: protocolVersion)
    }

    static func configure(ssid: String, password: String, protocolVersion: Int = 20,
                          protectedDataAvailable: Bool? = nil, vehicleNetwork: Bool = false) -> NiuHotspot20? {
        guard (1...32).contains(ssid.utf8.count), !ssid.utf8.contains(0),
              (8...63).contains(password.utf8.count), password.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        func field(_ tag: UInt8, _ value: [UInt8]) -> [UInt8] {
            [tag, 0, 0, UInt8(value.count)] + value
        }
        var body = field(9, [vehicleNetwork ? 4 : 1])
        body += field(10, Array(ssid.utf8))
        body += field(11, Array(password.utf8))
        body += field(12, [0])
        if protocolVersion == 21 {
            guard let protectedDataAvailable else { return nil }
            body += field(13, [protectedDataAvailable ? 0 : 1])
        }
        return writeFrame(body, protocolVersion: protocolVersion)
    }

    /// FX Pro 2025 phone-hotspot compatibility setup. Always uses the
    /// v2.1 5A A5 0x13 frame, even when the authorized session stays on v20.
    /// TLV order is fixed: 9=1, 12=1, 10=SSID, 11=password; no tag 13.
    static func configureFXPhone(ssid: String, password: String) -> NiuHotspot20? {
        guard (1...32).contains(ssid.utf8.count), !ssid.utf8.contains(0),
              (8...63).contains(password.utf8.count),
              password.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        func field(_ tag: UInt8, _ value: [UInt8]) -> [UInt8] {
            [tag, 0, 0, UInt8(value.count)] + value
        }
        var body = field(9, [1])
        body += field(12, [1])
        body += field(10, Array(ssid.utf8))
        body += field(11, Array(password.utf8))
        return NiuHotspot20(command: 0x13, payload: body, fxPhoneCompatibility: true)
    }

    /// Fixed compatibility projection query (ordinary field, never CAN) in
    /// 5A A5 form: 5aa50006014333890596.
    static func queryFXPhone() -> NiuHotspot20 {
        NiuHotspot20(command: 1, payload: [0x10, 0, 0x56], fxPhoneCompatibility: true)
    }

    /// Read-only WiFi preparation queries sent before the single credential
    /// write. Lengths use the existing 5A A5 big-frame rule (payload + 3).
    static let fxPreparationSpacing: TimeInterval = 0.2
    static let fxStatusPollInterval: TimeInterval = 1
    static let fxStatusPollBudget: TimeInterval = 18

    static func fxPreparationFrames() -> [Data] {
        let frames: [(UInt8, String)] = [
            (2, "40004f6b1677c5"),
            (1, "44000541001d"),
            (1, "40004d40010941000810000010000610000710000c"),
            (1, "40004d40010941000810000010000610000710000c"),
        ]
        return frames.map { item in
            NiuHotspot20(command: item.0,
                         payload: NiuKqiCrypto.hexToBytes(item.1),
                         fxPhoneCompatibility: true).frame
        }
    }

    /// Fixed read-only status queries used only by the FX Pro 2025 setup
    /// preparation (alongside its separate timestamp sync). No
    /// caller-selectable command code is exposed.
    private enum FXStatusQuery {
        case hidCurrentStatus
        case multimediaStatus

        /// 0x00167224 embeds 0x7224, the working APK's fixed read-only
        /// multimedia query argument. It is never used for peer identity.
        var code: UInt32 {
            switch self {
            case .hidCurrentStatus: return 0x0000000F
            case .multimediaStatus: return 0x00167224
            }
        }
    }

    private static func fxStatusFrame(_ query: FXStatusQuery, sessionKey: String, now: Int) -> Data? {
        guard now >= 0, now <= Int(UInt32.max) - 60 else { return nil }
        let seconds = UInt32(now)
        let plain = [query.code, seconds, seconds + 60, query.code]
            .map { String(format: "%08x", $0) }
            .joined()
        guard let ciphertext = try? NiuKqiCrypto.aes(plain, key: sessionKey, decrypt: false) else {
            return nil
        }
        let body = "010500" + ciphertext
        return Data(NiuKqiCrypto.hexToBytes(body + NiuKqiCrypto.checksum(body)))
    }

    /// FX Pro 2025 preparation syncs the query timestamp and adds two
    /// encrypted read-only status queries around the other unchanged legacy
    /// queries. A single fresh timestamp is used for the whole setup; failure
    /// returns nil so no credential frame is sent.
    static func fxPro2025PreparationFrames(sessionKey: String, now: Int) -> [Data]? {
        guard now >= 0, now <= Int(UInt32.max) - 60 else { return nil }
        let keyFormatValid = (sessionKey.count == 16 &&
                              sessionKey.allSatisfy { $0.isASCII }) ||
            (sessionKey.count == 32 &&
             sessionKey.allSatisfy { $0.isASCII && $0.isHexDigit })
        guard keyFormatValid,
              (try? NiuKqiCrypto.keyData(sessionKey).count) == 16 else { return nil }
        let seconds = UInt32(now)
        let timestampPayload: [UInt8] = [
            0x40, 0, 0x4f,
            UInt8((seconds >> 24) & 0xff),
            UInt8((seconds >> 16) & 0xff),
            UInt8((seconds >> 8) & 0xff),
            UInt8(seconds & 0xff),
        ]
        let timestampFrame = NiuHotspot20(command: 2, payload: timestampPayload,
                                          fxPhoneCompatibility: true).frame
        guard let hid = fxStatusFrame(.hidCurrentStatus, sessionKey: sessionKey, now: now),
              let multimedia = fxStatusFrame(.multimediaStatus, sessionKey: sessionKey, now: now) else {
            return nil
        }
        let legacy = fxPreparationFrames()
        guard legacy.count == 4 else { return nil }
        return [hid, timestampFrame, multimedia, legacy[1], legacy[2], legacy[3]]
    }

    private static func writeFrame(_ body: [UInt8], protocolVersion: Int) -> NiuHotspot20? {
        if protocolVersion == 21 { return NiuHotspot20(command: 0x13, payload: body) }
        guard protocolVersion == 20 else { return nil }
        return NiuHotspot20([1, 0x33, 0, 0, 0, 0, UInt8(body.count)] + body, key: nil)
    }

    static func query(key: String, protocolVersion: Int = 20, canBus: Bool = false) throws -> NiuHotspot20 {
        if protocolVersion == 21 {
            return NiuHotspot20(command: 1, payload: canBus ? [5, 0, 0x2f] : [0x10, 0, 0x56])
        }
        guard protocolVersion == 20 else { throw NiuKqiError.message(NiuBLECL("不支持当前配网协议")) }
        let table = canBus ? "05002F" : "100056"
        let cipher = try NiuKqiCrypto.aes(table + String(repeating: "0", count: 32 - table.count),
                                          key: key, decrypt: false)
        return NiuHotspot20([1, 0x21, 0] + NiuKqiCrypto.hexToBytes(cipher), key: key)
    }

    func clearFrame() {
        guard !frame.isEmpty else { return }
        frame.resetBytes(in: frame.startIndex..<frame.endIndex)
    }

    var hasPartialResponse: Bool { !pending21.isEmpty || !received.isEmpty }

    private func reject21() -> Data? {
        pending21 = Data()
        terminal = true
        result = .rejected
        return Data()
    }

    private func reject20() -> Data? {
        result = .rejected
        return Data()
    }

    private func receive21(_ data: Data) -> Data? {
        let variableStatus = fxPhoneCompatibility && isQuery
        let maxBytes = variableStatus ? 132 : 47
        let expected: UInt8 = dashboardRestart ? 0x82 : (isQuery ? 0x81 : 0x93)
        if pending21.isEmpty {
            guard !data.isEmpty, data[data.startIndex] == 0x5a else { return nil }
            if data.count >= 2, data[data.startIndex + 1] != 0xa5 { return nil }
            if data.count >= 5 {
                let code = data[data.startIndex + 4]
                guard code == expected || code == (expected | 0x40) else { return nil }
            }
            if data.count > maxBytes { return reject21() }
            pending21.append(data)
        } else {
            guard !data.isEmpty else { return nil }
            if pending21.count + data.count > maxBytes { return reject21() }
            pending21.append(data)
        }
        let count = pending21.count
        let base = pending21.startIndex
        guard count < 1 || pending21[base] == 0x5a else { return reject21() }
        guard count < 2 || pending21[base + 1] == 0xa5 else { return reject21() }
        guard count < 3 || pending21[base + 2] == 0 else { return reject21() }
        if count >= 4 {
            let lengthByte = pending21[base + 3]
            guard lengthByte == 4 || (isQuery && lengthByte == 43) ||
                (variableStatus && (4...128).contains(lengthByte)) else { return reject21() }
        }
        guard count >= 5 else { return nil }
        let code = pending21[base + 4]
        guard code == expected || code == (expected | 0x40) else { return reject21() }
        let size = isQuery && code == expected
            ? (variableStatus ? Int(pending21[base + 3]) - 3 : 40) : 1
        let total = size + 7
        guard pending21[base + 3] == UInt8(size + 3) else { return reject21() }
        guard count <= total else { return reject21() }
        guard count == total else { return nil }
        let frame = pending21
        pending21 = Data()
        terminal = true
        guard frame.last == 0x96,
              frame[frame.startIndex + 2] == 0,
              frame[frame.startIndex + 3] == UInt8(size + 3),
              frame.dropLast(2).reduce(UInt8(0), &+) == frame[frame.endIndex - 2] else { return reject20() }
        let decoded = Data(frame.dropFirst(5).prefix(size).map { $0 &- 0x33 })
        let value = decoded.first ?? 0
        guard code == expected else {
            channelOccupied = !isQuery && value == 9
            switch value {
            case 9: result = .wifiOccupied
            case 6: result = .bluetoothOccupied
            default: result = .abnormalCode(Int(value))
            }
            return Data()
        }
        if !isQuery {
            if value == 0 {
                result = .success
                return Data([1])
            }
            result = .statusCode(Int(value))
            return Data()
        }
        if variableStatus {
            // Carry only the reported address. Never infer join state or TCP readiness.
            if let range = decoded.range(of: Data([0x4e, 0x57])),
               decoded.endIndex - range.lowerBound >= 40 {
                result = .success
                return Data(decoded[range.lowerBound...].prefix(40))
            }
            for bytes in [decoded, Data(frame.dropFirst(5).prefix(size))] {
                let text = String(decoding: bytes, as: UTF8.self)
                for part in text.split(whereSeparator: { !$0.isASCII || (!$0.isNumber && $0 != ".") }) {
                    let fields = part.split(separator: ".", omittingEmptySubsequences: false)
                    guard fields.count == 4, fields.allSatisfy({ (1...3).contains($0.count) }) else { continue }
                    let ip = fields.compactMap { UInt8($0) }
                    guard ip.count == 4 else { continue }
                    result = .success
                    return Data([0x4e, 0x57, 0, 1] + ip + [UInt8](repeating: 0, count: 32))
                }
            }
            result = .rejected
            return Data()
        }
        if decoded.starts(with: [0x4e, 0x57]) {
            result = .success
            return decoded
        }
        result = .rejected
        return Data()
    }

    /// nil for unrelated or incomplete notifications. Empty Data rejects this transaction.
    func receive(_ data: Data) -> Data? {
        if !terminal && protocolVersion == 21 { return receive21(data) }
        guard !terminal, data.count >= 2, data.first == 1 else { return nil }
        let code = data[data.startIndex + 1]
        let expected: [UInt8] = key == nil ? [0xb3, 0xf0] : [0xa1, 0x81, 0xe1, 0xc1]
        guard expected.contains(code) else { return nil }
        terminal = true
        guard (20...60).contains(data.count), data.count % 20 == 0 else { return reject20() }
        for i in stride(from: data.startIndex, to: data.endIndex, by: 20) {
            let part = Array(data[i..<(i+20)])
            guard part[0] == 1, NiuKqiCrypto.checksumOK(NiuKqiCrypto.bytesToHex(part)) else { return reject20() }
            guard let key else {
                guard data.count == 20, part[2] == 0 else { return reject20() }
                let value = part[3]
                if code == 0xb3 {
                    if value == 0 {
                        result = .success
                        return Data([1])
                    }
                    result = .statusCode(Int(value))
                    return Data()
                }
                channelOccupied = value == 9
                switch value {
                case 9: result = .wifiOccupied
                case 6: result = .bluetoothOccupied
                default: result = .abnormalCode(Int(value))
                }
                return Data()
            }
            let index = received.count / 16
            guard index < 3, part[1] == (index == 0 ? 0xa1 : 0x81), Int(part[2]) == 2 - index,
                  let plain = try? NiuKqiCrypto.aes(NiuKqiCrypto.bytesToHex(Array(part[3..<19])), key: key, decrypt: true)
            else { return reject20() }
            received.append(contentsOf: NiuKqiCrypto.hexToBytes(plain))
        }
        if received.count == 48 {
            let ok = received.starts(with: [0x4e, 0x57])
            result = ok ? .success : .rejected
            return ok ? Data(received.prefix(40)) : Data()
        }
        terminal = false
        return nil
    }
}

/// Pure v2 secondary challenge (01 25) response helper. The caller must supply
/// only the already-verified, currently bound session key; this code never
/// falls back to a BLE password or any default key and never logs frames.
struct NiuHotspotChallengeGate: Equatable, Sendable {
    static let maximumChallenges = 2
    private(set) var accepted: [Data] = []

    var isLimitReached: Bool { accepted.count >= Self.maximumChallenges }
    func isDuplicate(_ data: Data) -> Bool { accepted.contains(data) }
    mutating func reset() { accepted.removeAll() }
    mutating func record(_ data: Data) -> Bool {
        guard !isLimitReached, !isDuplicate(data) else { return false }
        accepted.append(data)
        return true
    }
}

/// Pure FX Pro 2025 phone-hotspot post-credential timing. The APK waits 200 ms
/// after the WiFi credential write before serving a queued 0125 challenge, then
/// keeps another 200 ms settling window (at least 400 ms after credentials)
/// before success can complete, even on an early ACK. Schedule generations make
/// stale or duplicate timer callbacks observable without touching BLE state.
struct NiuHotspotChallengeTiming: Equatable, Sendable {
    static let challengeDelay: TimeInterval = 0.2
    static let settleDelay: TimeInterval = 0.2
    static let totalDelay: TimeInterval = challengeDelay + settleDelay

    let credentialCompletedAt: TimeInterval
    private(set) var scheduleGeneration: UInt64 = 0

    init(credentialCompletedAt: TimeInterval) {
        self.credentialCompletedAt = credentialCompletedAt
    }

    var challengeDeadline: TimeInterval { credentialCompletedAt + Self.challengeDelay }
    var settleDeadline: TimeInterval { credentialCompletedAt + Self.totalDelay }

    func challengeDelayRemaining(at now: TimeInterval) -> TimeInterval {
        max(0, challengeDeadline - now)
    }

    func settleDelayRemaining(at now: TimeInterval) -> TimeInterval {
        max(0, settleDeadline - now)
    }

    func canReleaseChallenge(at now: TimeInterval) -> Bool {
        now >= challengeDeadline
    }

    func canFinishSuccess(at now: TimeInterval) -> Bool {
        now >= settleDeadline
    }

    mutating func nextScheduleGeneration() -> UInt64 {
        scheduleGeneration &+= 1
        return scheduleGeneration
    }

    mutating func invalidateSchedules() {
        scheduleGeneration &+= 1
    }

    func isCurrent(schedule generation: UInt64) -> Bool {
        scheduleGeneration == generation
    }
}

/// Late credential-setup responses observed after the confirmed setup write has
/// already entered read-only polling. Keeps partial 5A A5 fragments across
/// notifications/polls, ignores unrelated frames (including 01 25 challenges and
/// 40-byte poll status responses), and invalidates the observation on rejection,
/// busy, unknown status or malformed/partial setup traffic.
enum NiuHotspotSetupResponseInvalidation: Equatable, Sendable {
    case rejected
    case wifiOccupied
    case bluetoothOccupied
    case statusCode(Int)
    case abnormalCode(Int)
    case malformed
}

enum NiuHotspotSetupResponseEvent: Equatable, Sendable {
    case none
    case partial
    case acknowledged
    case invalidated(NiuHotspotSetupResponseInvalidation)
}

struct NiuHotspotSetupResponseTracker: Equatable, Sendable {
    private var pending = Data()
    private var completed = false
    private(set) var invalidation: NiuHotspotSetupResponseInvalidation?

    mutating func reset() {
        pending = Data()
        completed = false
        invalidation = nil
    }

    private mutating func fail(_ reason: NiuHotspotSetupResponseInvalidation)
        -> NiuHotspotSetupResponseEvent {
        pending = Data()
        completed = true
        invalidation = reason
        return .invalidated(reason)
    }

    mutating func consume(_ data: Data) -> NiuHotspotSetupResponseEvent {
        guard !completed else { return .none }
        guard !data.isEmpty else { return pending.isEmpty ? .none : .partial }
        if pending.isEmpty {
            guard let first = data.first, first == 0x5a else {
                // Unrelated notification (for example a 01 25 challenge).
                return .none
            }
            if data.count >= 2, data[data.startIndex + 1] != 0xa5 {
                return .none
            }
            if data.count > 47 { return fail(.malformed) }
        } else if pending.count + data.count > 47 {
            return fail(.malformed)
        }
        pending.append(data)
        let count = pending.count
        let base = pending.startIndex
        guard pending[base] == 0x5a else { return fail(.malformed) }
        if count >= 2, pending[base + 1] != 0xa5 { return fail(.malformed) }
        if count >= 3, pending[base + 2] != 0 { return fail(.malformed) }
        if count >= 4 {
            let length = pending[base + 3]
            guard length == 4 || length == 43 else { return fail(.malformed) }
        }
        if count >= 5 {
            let length = pending[base + 3]
            let code = pending[base + 4]
            if length == 43 {
                // A poll status response is unrelated to the late setup response
                // tracker; ignore it without poisoning either parser.
                if code == 0x81 || code == 0xc1 {
                    pending = Data()
                    return .none
                }
                if code == 0x93 || code == 0xd3 { return fail(.malformed) }
                pending = Data()
                return .none
            }
            if code == 0x81 || code == 0xc1 { return fail(.malformed) }
            guard code == 0x93 || code == 0xd3 else { return fail(.malformed) }
        }
        let total = 8
        if count > total { return fail(.malformed) }
        if count < total { return .partial }
        let frame = pending
        pending = Data()
        guard frame[frame.endIndex - 1] == 0x96 else { return fail(.malformed) }
        let checksum = frame.dropLast(2).reduce(UInt8(0), &+)
        guard frame[frame.endIndex - 2] == checksum else { return fail(.malformed) }
        let code = frame[frame.startIndex + 4]
        let value = frame[frame.startIndex + 5] &- 0x33
        switch code {
        case 0x93:
            if value == 0 {
                // Successful ACKs are not terminal: keep tracking so a later
                // 0xD3/0x93 rejection arriving after success is still caught.
                return .acknowledged
            }
            let reason = NiuHotspotSetupResponseInvalidation.statusCode(Int(value))
            invalidation = reason
            completed = true
            return .invalidated(reason)
        case 0xd3:
            let reason: NiuHotspotSetupResponseInvalidation
            switch value {
            case 9: reason = .wifiOccupied
            case 6: reason = .bluetoothOccupied
            default: reason = .abnormalCode(Int(value))
            }
            invalidation = reason
            completed = true
            return .invalidated(reason)
        default:
            return fail(.malformed)
        }
    }
}

/// Lossless bounded demultiplexer for notifications arriving during/after
/// phone-hotspot compatibility setup. It owns one byte accumulator across
/// notifications and poll reads so a fragmented 0x81 positive or 0xc1 negative
/// poll status frame is forwarded intact, 0x93/0xd3 late setup responses are
/// classified, and 01 25 challenges stay separate. Continuation bytes are
/// appended without looking at their first byte, so a status payload starting
/// with 0x5A is never mistaken for a new frame.
enum NiuHotspotObservationDemultiplexerEvent: Equatable, Sendable {
    case setup(Data)
    case status(Data)
    case projectionNotice
    case challenge(Data)
    case passthrough(Data)
    case malformed
}

struct NiuHotspotObservationDemultiplexer: Equatable, Sendable {
    private enum Kind: Equatable, Sendable {
        case fiveA
        case setup
        case status
        case notification
        case challenge
    }

    private var buffer = Data()
    private var kind: Kind?
    private var pendingLength: UInt8?
    private var expectedLength = 0

    mutating func reset() {
        buffer = Data()
        kind = nil
        pendingLength = nil
        expectedLength = 0
    }

    var isIdle: Bool { buffer.isEmpty }

    /// True while a partial 0x93/0xd3 setup response (or a 5A header not yet
    /// classified as a status response) is buffered. Callers must not allow
    /// auto start while this is true.
    var hasPendingSetupCandidate: Bool {
        guard !buffer.isEmpty else { return false }
        switch kind {
        case .some(.setup):
            return true
        case .some(.status), .some(.notification), .some(.challenge):
            return false
        case .some(.fiveA):
            let base = buffer.startIndex
            if buffer.count >= 4, buffer[base + 3] == 43 { return false }
            if buffer.count >= 5, buffer[base + 3] == 4, buffer[base + 4] == 0xc1 {
                return false
            }
            return true
        case .none:
            return false
        }
    }

    var hasPendingStatusFrame: Bool {
        !buffer.isEmpty && kind == .status
    }

    private mutating func resetBuffer() {
        buffer = Data()
        kind = nil
        pendingLength = nil
        expectedLength = 0
    }

    mutating func consume(_ data: Data) -> [NiuHotspotObservationDemultiplexerEvent] {
        guard !data.isEmpty else { return [] }
        var events: [NiuHotspotObservationDemultiplexerEvent] = []
        var passthrough = Data()
        func flushPassthrough() {
            guard !passthrough.isEmpty else { return }
            events.append(.passthrough(passthrough))
            passthrough = Data()
        }
        for byte in data {
            if buffer.isEmpty {
                flushPassthrough()
                if byte == 0x5a {
                    buffer.append(byte)
                    kind = .fiveA
                    pendingLength = nil
                    expectedLength = 0
                } else if byte == 0x01 {
                    buffer.append(byte)
                    kind = .challenge
                    pendingLength = nil
                    expectedLength = 0
                } else {
                    passthrough.append(byte)
                }
                continue
            }
            switch kind ?? .fiveA {
            case .challenge:
                buffer.append(byte)
                if buffer.count == 2 {
                    if buffer[buffer.startIndex + 1] != 0x25 {
                        events.append(.passthrough(buffer))
                        resetBuffer()
                    }
                } else if buffer.count == 20 {
                    events.append(.challenge(buffer))
                    resetBuffer()
                } else if buffer.count > 20 {
                    events.append(.malformed)
                    resetBuffer()
                }
            case .fiveA, .setup, .status, .notification:
                buffer.append(byte)
                let count = buffer.count
                let base = buffer.startIndex
                if count == 2 {
                    guard buffer[base + 1] == 0xa5 else {
                        events.append(.malformed)
                        resetBuffer()
                        continue
                    }
                } else if count == 3 {
                    guard buffer[base + 2] == 0 else {
                        events.append(.malformed)
                        resetBuffer()
                        continue
                    }
                } else if count == 4 {
                    let length = buffer[base + 3]
                    guard (4...128).contains(length) else {
                        events.append(.malformed)
                        resetBuffer()
                        continue
                    }
                    pendingLength = length
                } else if count == 5 {
                    let length = pendingLength ?? 0
                    let code = buffer[base + 4]
                    if code == 0x81 {
                        kind = .status
                        expectedLength = Int(length) + 4
                    } else if (code == 0x02 && length >= 6) || (code == 0x82 && length == 4) {
                        // NX Pro interleaves field notifications and unrelated write ACKs
                        // with polling. Neither can acknowledge setup or satisfy a read.
                        kind = .notification
                        expectedLength = Int(length) + 4
                    } else if length == 4, code == 0x93 || code == 0xd3 {
                        kind = .setup
                        expectedLength = 8
                    } else if length == 4, code == 0xc1 {
                        kind = .status
                        expectedLength = 8
                    } else {
                        events.append(.malformed)
                        resetBuffer()
                        continue
                    }
                }
                if expectedLength > 0, buffer.count == expectedLength {
                    let frame = buffer
                    let finishedKind = kind
                    resetBuffer()
                    switch finishedKind {
                    case .some(.setup):
                        events.append(.setup(frame))
                    case .some(.status):
                        events.append(.status(frame))
                    case .some(.notification):
                        guard frame.last == 0x96,
                              frame.dropLast(2).reduce(UInt8(0), &+) == frame[frame.endIndex - 2] else {
                            events.append(.malformed)
                            continue
                        }
                        // Encoded 10 00 56 (projection info). Only a separate poll
                        // may supply an address for the current authorized session.
                        if frame.dropFirst(4).starts(with: [0x02, 0x43, 0x33, 0x89]) {
                            events.append(.projectionNotice)
                        }
                    default:
                        events.append(.malformed)
                    }
                } else if expectedLength > 0, buffer.count > expectedLength {
                    events.append(.malformed)
                    resetBuffer()
                }
            }
        }
        flushPassthrough()
        return events
    }
}

enum NiuHotspotCredentialWriteObservationState: Equatable, Sendable {
    case pending
    case enqueuedWithoutResponse
    case confirmed
}

enum NiuHotspotNoAckSettleDecision: Equatable, Sendable {
    case wait
    case observing
    case invalid
}

/// Pure policy for the early read-only observation transition after a clean
/// credential write. Only a GATT-confirmed write may enter .observing after the
/// shared 400 ms settle window; an unacknowledged without-response enqueue is
/// never promoted as a confirmed write or as acceptance.
enum NiuHotspotCredentialSettlePolicy {
    static let noAckSettleDelay: TimeInterval = NiuHotspotChallengeTiming.totalDelay

    static func decision(now: TimeInterval,
                         credentialCompletedAt: TimeInterval,
                         writeState: NiuHotspotCredentialWriteObservationState,
                         replyAbsent: Bool,
                         malformed: Bool,
                         hasPartialResponse: Bool,
                         pendingChallengeCount: Int,
                         writeInFlight: Bool,
                         attemptValid: Bool) -> NiuHotspotNoAckSettleDecision {
        guard attemptValid else { return .invalid }
        guard replyAbsent, !malformed, !hasPartialResponse,
              pendingChallengeCount == 0, !writeInFlight else { return .wait }
        switch writeState {
        case .confirmed:
            return now >= credentialCompletedAt + noAckSettleDelay ? .observing : .wait
        case .enqueuedWithoutResponse, .pending:
            return .wait
        }
    }
}

enum NiuHotspotSecondaryChallenge {
    static let challengeCode: UInt8 = 0x25
    static let replyCode: UInt8 = 0xa5

    static func isCandidate(_ data: Data) -> Bool {
        data.count == 20 && data[data.startIndex] == 0x01 &&
            data[data.startIndex + 1] == challengeCode &&
            data[data.startIndex + 2] == 0x00
    }

    static func isValidChallenge(_ data: Data) -> Bool {
        guard isCandidate(data) else { return false }
        return NiuKqiCrypto.checksumOK(NiuKqiCrypto.bytesToHex([UInt8](data)))
    }

    static func reply(to data: Data, sessionKey: String?) -> Data? {
        guard let sessionKey, !sessionKey.isEmpty,
              (try? NiuKqiCrypto.keyData(sessionKey).count) == 16,
              isValidChallenge(data) else { return nil }
        let bytes = [UInt8](data)
        let cipherHex = NiuKqiCrypto.bytesToHex(Array(bytes[3..<19]))
        guard let plainHex = try? NiuKqiCrypto.aes(cipherHex, key: sessionKey, decrypt: true),
              plainHex.count == 32 else { return nil }
        let plain = NiuKqiCrypto.hexToBytes(plainHex)
        guard plain.count == 16 else { return nil }
        let echo = Array(plain.prefix(4)) + [UInt8](repeating: 0, count: 12)
        guard let sealedHex = try? NiuKqiCrypto.aes(NiuKqiCrypto.bytesToHex(echo),
                                                     key: sessionKey, decrypt: false),
              sealedHex.count == 32 else { return nil }
        let sealed = NiuKqiCrypto.hexToBytes(sealedHex)
        guard sealed.count == 16 else { return nil }
        var reply = Data([0x01, replyCode, 0x00])
        reply.append(contentsOf: sealed)
        reply.append(reply.reduce(UInt8(0), &+))
        return reply
    }
}

enum NiuKqiCrypto {
    private static let crcPoly: UInt16 = 0xA1E8

    static func checksum(_ hex: String) -> String {
        let sum = hexToBytes(hex).reduce(0) { ($0 + Int($1)) & 0xFF }
        return String(format: "%02x", sum)
    }

    static func checksumOK(_ frame: String) -> Bool {
        let bytes = hexToBytes(frame)
        guard let last = bytes.last, frame.count >= 2 else { return false }
        return last == UInt8(checksum(String(frame.dropLast(2))), radix: 16) ?? 255
    }

    static func crc16(_ hex: String) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in hexToBytes(hex) {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ crcPoly : crc >> 1
            }
        }
        return crc
    }

    static func crc16Hex(_ hex: String) -> String { String(format: "%04x", crc16(hex)) }

    static func keyData(_ key: String) throws -> Data {
        switch key.count {
        case 16: return Data(key.utf8)
        case 32: return Data(hexToBytes(key))
        default: throw NiuKqiError.message("AES key must be 16 chars or 32 hex chars")
        }
    }

    static func aes(_ hex: String, key: String, decrypt: Bool) throws -> String {
        let input = Data(hexToBytes(hex))
        guard input.count == 16 else { throw NiuKqiError.message("AES block must be 16 bytes") }
        let keyData = try keyData(key)
        var output = Data(count: 16)
        var moved = 0
        let status = output.withUnsafeMutableBytes { outBuf in
            input.withUnsafeBytes { inBuf in
                keyData.withUnsafeBytes { keyBuf in
                    CCCrypt(CCOperation(decrypt ? kCCDecrypt : kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode),
                            keyBuf.baseAddress, kCCKeySizeAES128, nil,
                            inBuf.baseAddress, input.count,
                            outBuf.baseAddress, 16, &moved)
                }
            }
        }
        guard status == kCCSuccess, moved == 16 else {
            throw NiuKqiError.message("AES operation failed")
        }
        return bytesToHex([UInt8](output))
    }

    static func md5Hex(_ hex: String) -> String {
        Insecure.MD5.hash(data: Data(hexToBytes(hex)))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func firstKey(password: String, mac: String?, now: Int, random: String) throws -> String {
        let shifted = UInt32(truncatingIfNeeded: now + 604_800)
        let bare = (mac ?? "").replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "").lowercased()
        let macPart = bare.count == 12 ? bare : "000000000000"
        let body = random + String(format: "%08x", shifted) + macPart
        return try aes(body + crc16Hex(body), key: password, decrypt: false)
    }

    static func hexToBytes(_ hex: String) -> [UInt8] {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        var out: [UInt8] = []
        out.reserveCapacity(clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            guard let next = clean.index(index, offsetBy: 2, limitedBy: clean.endIndex) else { break }
            if let value = UInt8(clean[index..<next], radix: 16) { out.append(value) }
            index = next
        }
        return out
    }

    static func bytesToHex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func asciiToHex(_ text: String) -> String { bytesToHex([UInt8](text.utf8)) }

    static func randomHex(_ count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return bytesToHex(bytes)
    }
}

enum NiuKqiError: Error, LocalizedError, Sendable {
    case message(String)
    case response(String, httpStatus: Int?, cloudStatus: Int?)
    case authRequired(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .response(let text, _, _): return text
        case .authRequired(let text): return text
        }
    }
}

enum NiuKqiHandshakeOutcome: Equatable {
    case send(String)
    case authorized(String)
    case rejected(Int, String)
    case protocolError(String)
}

final class NiuKqiHandshake {
    private let password: String
    private let mac: String?
    private let verifiedDID: String?
    private let protocolVersion: Int
    private let now: Int
    private let randomSource: (Int) -> String

    private var step = 0
    private var randomV1: String?
    private var randomV2: String?
    private var firstKey: String?
    private var pendingSessionKey: String?
    private var b4SessionKey: String?
    private var freshRandomV2: String?

    init(password: String,
         mac: String?,
         protocolVersion: Int,
         verifiedDID: String? = nil,
         now: Int = Int(Date().timeIntervalSince1970),
         randomSource: @escaping (Int) -> String = NiuKqiCrypto.randomHex) {
        self.password = password
        self.mac = mac
        self.verifiedDID = verifiedDID
        self.protocolVersion = protocolVersion
        self.now = now
        self.randomSource = randomSource
    }

    var isV2: Bool { protocolVersion >= 20 }

    func start() -> NiuKqiHandshakeOutcome {
        if verifiedDID != nil, ![20, 21].contains(protocolVersion) {
            invalidateScopedState()
            return .protocolError("invalid scoped authorization")
        }
        return isV2 ? startV2() : startV1()
    }

    func accept(_ frameHex: String) -> NiuKqiHandshakeOutcome {
        let frame = frameHex.lowercased().replacingOccurrences(of: " ", with: "")
        guard frame.count >= 8 else {
            if verifiedDID != nil { invalidateScopedState() }
            return .protocolError("reply too short")
        }
        let outcome = isV2 ? acceptV2(frame) : acceptV1(frame)
        if verifiedDID != nil {
            switch outcome {
            case .send:
                break
            case .authorized, .rejected, .protocolError:
                invalidateScopedState()
            }
        }
        return outcome
    }

    private func startV1() -> NiuKqiHandshakeOutcome {
        let rnd = randomSource(16)
        randomV1 = rnd
        step = 1
        guard let encrypted = try? NiuKqiCrypto.aes(rnd, key: password, decrypt: false) else {
            return .protocolError("AES failed")
        }
        let body = "012301" + encrypted
        return .send(body + NiuKqiCrypto.checksum(body))
    }

    private func acceptV1(_ frame: String) -> NiuKqiHandshakeOutcome {
        let header = String(frame.prefix(4))
        if header == "01c3" {
            return .rejected(step, "password rejected at step \(step)")
        }
        guard NiuKqiCrypto.checksumOK(frame) else {
            return .protocolError("bad checksum at step \(step)")
        }
        let payload = String(frame.dropFirst(6).dropLast(2))
        switch step {
        case 1:
            guard header == "01a3" else { return .protocolError("unexpected header \(header) at step 1") }
            guard let reply = try? NiuKqiCrypto.aes(payload, key: password, decrypt: true),
                  let rnd = randomV1 else { return .protocolError("missing random") }
            let digest = NiuKqiCrypto.md5Hex(rnd + reply + NiuKqiCrypto.asciiToHex(password))
            guard let encrypted = try? NiuKqiCrypto.aes(digest, key: password, decrypt: false) else {
                return .protocolError("AES failed")
            }
            step = 2
            let body = "010300" + encrypted
            return .send(body + NiuKqiCrypto.checksum(body))
        case 2:
            guard header == "0183" else { return .protocolError("unexpected header \(header) at step 2") }
            guard let plain = try? NiuKqiCrypto.aes(payload, key: password, decrypt: true) else {
                return .protocolError("AES failed")
            }
            guard plain.hasPrefix("00") else {
                return .rejected(2, "password verify failed (flag \(plain.prefix(2)))")
            }
            return .authorized(password)
        default:
            return .protocolError("unexpected step \(step)")
        }
    }

    private func startV2() -> NiuKqiHandshakeOutcome {
        pendingSessionKey = nil
        b4SessionKey = nil
        freshRandomV2 = nil
        step = 0
        let rnd = randomSource(4)
        let keyMac: String?
        if let verifiedDID {
            guard [20, 21].contains(protocolVersion),
                  !password.isEmpty,
                  let normalizedDID = normalizedVerifiedDID(verifiedDID),
                  isFourByteHex(rnd) else {
                invalidateScopedState()
                return .protocolError("invalid scoped authorization")
            }
            keyMac = normalizedDID
            randomV2 = rnd.lowercased()
        } else {
            keyMac = mac
            randomV2 = rnd
        }
        guard let key = try? NiuKqiCrypto.firstKey(password: password, mac: keyMac, now: now,
                                                   random: randomV2 ?? rnd) else {
            if verifiedDID != nil { invalidateScopedState() }
            return .protocolError("AES failed")
        }
        firstKey = key
        step = 1
        let body = "013401" + key
        return .send(body + NiuKqiCrypto.checksum(body))
    }

    private func acceptV2(_ frame: String) -> NiuKqiHandshakeOutcome {
        let negotiated = pendingSessionKey
        pendingSessionKey = nil
        let header = String(frame.prefix(4))
        if header == "01d4" || header == "01f4" {
            return .rejected(step, "first key rejected")
        }
        guard NiuKqiCrypto.checksumOK(frame) else {
            return .protocolError("bad checksum at step \(step)")
        }
        guard frame.count == 40, frame.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return .protocolError("invalid reply")
        }
        let payload = String(frame.dropFirst(6).dropLast(2))
        switch step {
        case 1:
            guard header == "01b4" else { return .protocolError("unexpected header \(header) at step 1") }
            guard let key = firstKey,
                  let reply = try? NiuKqiCrypto.aes(payload, key: key, decrypt: true),
                  let rnd = randomV2,
                  reply.count >= 16 else { return .protocolError("missing first key reply") }
            if verifiedDID != nil {
                guard reply.count == 32, isHex(reply),
                      reply.hasPrefix(rnd),
                      reply.contains(where: { $0 != "0" }) else {
                    return .protocolError("first key reply mismatch")
                }
                let fresh = randomSource(4).lowercased()
                guard isFourByteHex(fresh), fresh != rnd else {
                    return .protocolError("invalid fresh random")
                }
                let start = reply.index(reply.startIndex, offsetBy: 8)
                let end = reply.index(reply.startIndex, offsetBy: 16)
                let body = String(reply[start..<end]) + fresh + "000000000000"
                let sealed = body + NiuKqiCrypto.crc16Hex(body)
                guard let encrypted = try? NiuKqiCrypto.aes(sealed, key: reply, decrypt: false) else {
                    return .protocolError("AES failed")
                }
                step = 2
                b4SessionKey = reply
                freshRandomV2 = fresh
                let next = "011400" + encrypted
                return .send(next + NiuKqiCrypto.checksum(next))
            }
            step = 2
            let start = reply.index(reply.startIndex, offsetBy: 8)
            let end = reply.index(reply.startIndex, offsetBy: 16)
            let body = String(reply[start..<end]) + rnd + "000000000000"
            let sealed = body + NiuKqiCrypto.crc16Hex(body)
            guard let encrypted = try? NiuKqiCrypto.aes(sealed, key: reply, decrypt: false) else {
                return .protocolError("AES failed")
            }
            if protocolVersion == 20 {
                guard reply.contains(where: { $0 != "0" }) else { return .rejected(1, "invalid session") }
                pendingSessionKey = reply
            }
            let next = "011400" + encrypted
            return .send(next + NiuKqiCrypto.checksum(next))
        case 2:
            guard header == "0194" else { return .protocolError("unexpected header \(header) at step 2") }
            if verifiedDID != nil {
                guard let sessionKey = b4SessionKey,
                      let fresh = freshRandomV2,
                      let plain = try? NiuKqiCrypto.aes(payload, key: sessionKey, decrypt: true),
                      plain.count == 32, isHex(plain),
                      plain.hasPrefix(fresh) else {
                    return .protocolError("confirmation mismatch")
                }
                step = 0
                return .authorized(sessionKey)
            }
            // V20 confirms the same session used for the second request.
            step = 0
            if protocolVersion == 20 {
                guard let negotiated else { return .protocolError("missing negotiated session") }
                return .authorized(negotiated)
            }
            guard let sessionKey = try? NiuKqiCrypto.aes(payload, key: firstKey ?? password, decrypt: true) else {
                return .protocolError("AES failed")
            }
            return .authorized(sessionKey)
        default:
            return .protocolError("unexpected step \(step)")
        }
    }

    private func normalizedVerifiedDID(_ raw: String) -> String? {
        let normalized = raw.replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        guard normalized.utf8.count == 12, isHex(normalized) else { return nil }
        return normalized
    }

    private func isHex(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }
    }

    private func isFourByteHex(_ value: String) -> Bool {
        value.utf8.count == 8 && isHex(value.lowercased())
    }

    private func invalidateScopedState() {
        step = 0
        randomV2 = nil
        firstKey = nil
        pendingSessionKey = nil
        b4SessionKey = nil
        freshRandomV2 = nil
    }
}

final class NiuKqiAuthSession {
    private let handshake: NiuKqiHandshake
    private(set) var result: NiuKqiAuthResult?

    init(credentials: NiuKqiCredentials,
         verifiedDID: String? = nil,
         hotspotProtocol: Int? = nil,
         now: Int = Int(Date().timeIntervalSince1970),
         randomSource: @escaping (Int) -> String = NiuKqiCrypto.randomHex) {
        handshake = NiuKqiHandshake(password: credentials.blePassword,
                                    mac: credentials.bleMac,
                                    protocolVersion: credentials.protocolVersion == 20 &&
                                        hotspotProtocol == 21 ? 21 : credentials.protocolVersion,
                                    verifiedDID: verifiedDID,
                                    now: now,
                                    randomSource: randomSource)
    }

    var isFinished: Bool { result != nil }

    func start() -> NiuKqiAuthStep {
        map(handshake.start())
    }

    func accept(_ data: Data) -> NiuKqiAuthStep? {
        if isFinished { return nil }
        let hex = NiuKqiCrypto.bytesToHex([UInt8](data))
        guard isHandshakeReply(hex) else { return nil }
        return map(handshake.accept(hex))
    }

    func fail(_ reason: String) -> NiuKqiAuthStep {
        let failure = NiuKqiAuthResult.failed(reason)
        result = failure
        return .done(failure)
    }

    private func map(_ outcome: NiuKqiHandshakeOutcome) -> NiuKqiAuthStep {
        switch outcome {
        case .send(let frame):
            return .write(frame)
        case .authorized(let key):
            let done = NiuKqiAuthResult.authorized(key)
            result = done
            return .done(done)
        case .rejected(let step, let detail):
            let done = NiuKqiAuthResult.rejected(step, detail)
            result = done
            return .done(done)
        case .protocolError(let detail):
            let done = NiuKqiAuthResult.failed(detail)
            result = done
            return .done(done)
        }
    }

    private func isHandshakeReply(_ hex: String) -> Bool {
        guard hex.count == 38 || hex.count == 40 else { return false }
        return ["01a3", "01c3", "0183", "01b4", "01d4", "01f4", "0194"].contains(String(hex.prefix(4)))
    }
}

enum NiuKqiAuthStep {
    case write(String)
    case done(NiuKqiAuthResult)
}

enum NiuKqiAuthResult {
    case authorized(String)
    case rejected(Int, String)
    case failed(String)
}

enum NiuKqiRegion: Sendable, Equatable {
    case domestic
    case overseas

    var accountHost: String {
        switch self {
        case .domestic: return "https://account.niu.com/"
        case .overseas: return "https://account-fk.niu.com/"
        }
    }

    var apiHost: String {
        switch self {
        case .domestic: return "https://app-api.niu.com/"
        case .overseas: return "https://app-api-fk.niu.com/"
        }
    }
}

struct NiuKqiCloudSessionCredentials: Sendable {
    let token: String
    let refreshToken: String?
    let expiresAt: Date?
    let fallbackAccount: String?
    let fallbackPasswordHash: String?
}

final class NiuKqiCloudSessionState: @unchecked Sendable {
    private let lock = NSLock()
    private var tokenStorage: String
    private var refreshTokenStorage: String?
    private var expiresAtStorage: Date?
    private var fallbackAccountStorage: String?
    private var fallbackHashStorage: String?

    init(token: String, refreshToken: String?, expiresAt: Date?,
         fallbackAccount: String?, fallbackPasswordHash: String?) {
        tokenStorage = token
        refreshTokenStorage = refreshToken?.isEmpty == false ? refreshToken : nil
        expiresAtStorage = expiresAt
        fallbackAccountStorage = fallbackAccount
        fallbackHashStorage = fallbackPasswordHash
    }

    var token: String {
        lock.lock(); defer { lock.unlock() }
        return tokenStorage
    }

    var refreshToken: String? {
        lock.lock(); defer { lock.unlock() }
        return refreshTokenStorage
    }

    var expiresAt: Date? {
        lock.lock(); defer { lock.unlock() }
        return expiresAtStorage
    }

    var fallbackAccount: String? {
        lock.lock(); defer { lock.unlock() }
        return fallbackAccountStorage
    }

    var fallbackPasswordHash: String? {
        lock.lock(); defer { lock.unlock() }
        return fallbackHashStorage
    }

    func snapshot() -> NiuKqiCloudSessionCredentials {
        lock.lock(); defer { lock.unlock() }
        return NiuKqiCloudSessionCredentials(
            token: tokenStorage,
            refreshToken: refreshTokenStorage,
            expiresAt: expiresAtStorage,
            fallbackAccount: fallbackAccountStorage,
            fallbackPasswordHash: fallbackHashStorage
        )
    }

    func hasPasswordFallback() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !(fallbackAccountStorage ?? "").isEmpty && !(fallbackHashStorage ?? "").isEmpty
    }

    func hasRenewalMaterial() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !(refreshTokenStorage ?? "").isEmpty ||
            (!(fallbackAccountStorage ?? "").isEmpty && !(fallbackHashStorage ?? "").isEmpty)
    }

    func clearFallback() {
        lock.lock(); defer { lock.unlock() }
        fallbackAccountStorage = nil
        fallbackHashStorage = nil
    }

    func clearRenewalMaterial() {
        lock.lock(); defer { lock.unlock() }
        refreshTokenStorage = nil
        fallbackAccountStorage = nil
        fallbackHashStorage = nil
    }

    func applyRenewal(expectedToken: String, token: String, refreshToken: String?,
                      replaceRefreshToken: Bool, expiresAt: Date?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard tokenStorage == expectedToken, !token.isEmpty else { return false }
        tokenStorage = token
        if replaceRefreshToken {
            refreshTokenStorage = (refreshToken?.isEmpty == false) ? refreshToken : nil
        } else if let refreshToken, !refreshToken.isEmpty {
            refreshTokenStorage = refreshToken
        }
        expiresAtStorage = expiresAt
        return true
    }
}

struct NiuKqiCloudSession: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let region: NiuKqiRegion
    let appId: String
    let sessionID: UUID
    private let state: NiuKqiCloudSessionState

    var description: String { "<niu cloud session>" }
    var debugDescription: String { description }

    init(token: String, region: NiuKqiRegion, appId: String, expiresAt: Date? = nil,
         refreshToken: String? = nil, passwordFallbackAccount: String? = nil,
         passwordFallbackHash: String? = nil, sessionID: UUID = UUID()) {
        let fallback = Self.normalizedPasswordFallback(account: passwordFallbackAccount,
                                                       hash: passwordFallbackHash)
        self.region = region
        self.appId = appId
        self.sessionID = sessionID
        self.state = NiuKqiCloudSessionState(
            token: token,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            fallbackAccount: fallback.0,
            fallbackPasswordHash: fallback.1
        )
    }

    static func normalizedPasswordFallback(account: String?, hash: String?)
        -> (String?, String?) {
        let normalizedAccount = account?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedHash = hash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let validHash = normalizedHash.count == 32 &&
            normalizedHash.allSatisfy { $0.isHexDigit && $0.isASCII }
        guard !normalizedAccount.isEmpty, validHash else { return (nil, nil) }
        return (normalizedAccount, normalizedHash)
    }

    var token: String { state.token }
    var expiresAt: Date? { state.expiresAt }
    var refreshToken: String? { state.refreshToken }
    var passwordFallbackAccount: String? { state.fallbackAccount }
    var passwordFallbackHash: String? { state.fallbackPasswordHash }
    var hasPasswordFallback: Bool { state.hasPasswordFallback() }
    var hasRenewalMaterial: Bool { state.hasRenewalMaterial() }

    func isExpired(now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return now >= expiresAt
    }

    func isUsable(now: Date = Date()) -> Bool {
        !token.isEmpty && (!isExpired(now: now) || hasRenewalMaterial)
    }

    func withNewSessionID() -> NiuKqiCloudSession {
        NiuKqiCloudSession(
            token: token,
            region: region,
            appId: appId,
            expiresAt: expiresAt,
            refreshToken: refreshToken,
            passwordFallbackAccount: passwordFallbackAccount,
            passwordFallbackHash: passwordFallbackHash
        )
    }

    func credentials() -> NiuKqiCloudSessionCredentials { state.snapshot() }

    func clearPasswordFallback() { state.clearFallback() }
    func clearRenewalMaterial() { state.clearRenewalMaterial() }

    func applyRenewal(expectedToken: String, token: String, refreshToken: String?,
                      replaceRefreshToken: Bool, expiresAt: Date?) -> Bool {
        state.applyRenewal(expectedToken: expectedToken, token: token,
                           refreshToken: refreshToken, replaceRefreshToken: replaceRefreshToken,
                           expiresAt: expiresAt)
    }

    static func == (lhs: NiuKqiCloudSession, rhs: NiuKqiCloudSession) -> Bool {
        lhs.sessionID == rhs.sessionID
    }
}

struct NiuKqiCloudRequestSpec: Sendable {
    let method: String
    let url: String
    let token: String?
    let form: [String: String]?
    let keepEnvelope: Bool
    let timeout: TimeInterval
    let strictStatus: Bool

    func withToken(_ token: String) -> Self {
        NiuKqiCloudRequestSpec(method: method, url: url, token: token, form: form,
                               keepEnvelope: keepEnvelope, timeout: timeout,
                               strictStatus: strictStatus)
    }
}

struct NiuKqiCloudJSON: @unchecked Sendable {
    let value: [String: Any]
}

typealias NiuKqiCloudExecutor = @Sendable (NiuKqiCloudRequestSpec) async throws -> NiuKqiCloudJSON

enum NiuKqiCloudRenewOutcome: Sendable, Equatable {
    case renewed
    case transientFailure
    case manualLoginRequired
}

struct NiuKqiCloudAuthHooks: Sendable {
    let sessionDidRenew: @Sendable (NiuKqiCloudSession) -> Void
    let passwordRejected: @Sendable (NiuKqiCloudSession) -> Void
    let manualLoginRequired: @Sendable (NiuKqiCloudSession) -> Void

    static let production = NiuKqiCloudAuthHooks(
        sessionDidRenew: { session in
            NiuKqiCloudMemorySession.persistRefreshedSession(session)
        },
        passwordRejected: { session in
            session.clearRenewalMaterial()
            NiuKqiCloudMemorySession.rejectPassword(session)
        },
        manualLoginRequired: { session in
            session.clearRenewalMaterial()
            if NiuKqiCloudMemorySession.isActive(session: session) {
                NiuKqiCloudMemorySession.invalidate(session: session)
            }
        }
    )
}

actor NiuKqiCloudAuth {
    static let shared = NiuKqiCloudAuth()
    static let refreshLeeway: TimeInterval = 60

    private struct Flight {
        let id: UUID
        let task: Task<NiuKqiCloudRenewOutcome, Never>
    }

    private var flights: [UUID: Flight] = [:]

    static func needsProactiveRefresh(_ session: NiuKqiCloudSession, now: Date,
                                      leeway: TimeInterval) -> Bool {
        guard let expiresAt = session.expiresAt else { return false }
        return now.addingTimeInterval(leeway) >= expiresAt
    }

    func renew(session: NiuKqiCloudSession,
               failedToken: String?,
               transport: @escaping NiuKqiCloudExecutor,
               now: @escaping @Sendable () -> Date,
               leeway: TimeInterval,
               hooks: NiuKqiCloudAuthHooks) async -> NiuKqiCloudRenewOutcome {
        if let failedToken, session.token != failedToken { return .renewed }
        if failedToken == nil,
           !Self.needsProactiveRefresh(session, now: now(), leeway: leeway) {
            return .renewed
        }
        guard session.hasRenewalMaterial else {
            hooks.manualLoginRequired(session)
            return .manualLoginRequired
        }
        let snapshot = session.credentials()
        let flight: Flight
        if let existing = flights[session.sessionID] {
            flight = existing
        } else {
            let id = UUID()
            let task: Task<NiuKqiCloudRenewOutcome, Never> = Task { [transport, now, hooks] in
                await Self.performRenewal(session: session, snapshot: snapshot,
                                          transport: transport, now: now,
                                          hooks: hooks)
            }
            flight = Flight(id: id, task: task)
            flights[session.sessionID] = flight
        }
        return await finish(flight, session: session, failedToken: failedToken,
                            now: now, leeway: leeway)
    }

    private func finish(_ flight: Flight, session: NiuKqiCloudSession,
                        failedToken: String?, now: @escaping @Sendable () -> Date,
                        leeway: TimeInterval) async -> NiuKqiCloudRenewOutcome {
        let outcome = await flight.task.value
        if flights[session.sessionID]?.id == flight.id {
            flights.removeValue(forKey: session.sessionID)
        }
        if let failedToken, session.token != failedToken { return .renewed }
        if failedToken == nil,
           !Self.needsProactiveRefresh(session, now: now(), leeway: leeway) {
            return .renewed
        }
        return outcome
    }

    static func isAuthLoss(_ error: Error) -> Bool {
        guard let cloud = error as? NiuKqiError else { return false }
        switch cloud {
        case .response(_, let httpStatus, let cloudStatus):
            return httpStatus == 401 || cloudStatus == 1131
        default:
            return false
        }
    }

    private static func isPasswordRejected(_ error: Error) -> Bool {
        guard let cloud = error as? NiuKqiError else { return false }
        switch cloud {
        case .response(_, let httpStatus, let cloudStatus):
            return cloudStatus == 20014 || cloudStatus == 1131 || httpStatus == 401
        default:
            return false
        }
    }

    private static func oauthSpec(_ session: NiuKqiCloudSession,
                                  form: [String: String]) -> NiuKqiCloudRequestSpec {
        NiuKqiCloudRequestSpec(
            method: "POST",
            url: session.region.accountHost + "v3/api/oauth2/token",
            token: nil,
            form: form,
            keepEnvelope: false,
            timeout: 15,
            strictStatus: true
        )
    }

    private static func performRenewal(session: NiuKqiCloudSession,
                                       snapshot: NiuKqiCloudSessionCredentials,
                                       transport: @escaping NiuKqiCloudExecutor,
                                       now: @escaping @Sendable () -> Date,
                                       hooks: NiuKqiCloudAuthHooks) async -> NiuKqiCloudRenewOutcome {
        guard session.token == snapshot.token else {
            return session.token.isEmpty ? .transientFailure : .renewed
        }
        let refresh = snapshot.refreshToken ?? ""
        var refreshRejected = false
        if !refresh.isEmpty {
            do {
                let response = try await transport(oauthSpec(session, form: [
                    "grant_type": "refresh_token",
                    "scope": "base",
                    "refresh_token": refresh,
                    "app_id": session.appId,
                ]))
                guard let parsed = NiuKqiCloud.oauthToken(from: response.value,
                                                           previousRefreshToken: snapshot.refreshToken,
                                                           now: now()) else {
                    return .transientFailure
                }
                if !session.applyRenewal(expectedToken: snapshot.token, token: parsed.token,
                                         refreshToken: parsed.refreshToken,
                                         replaceRefreshToken: false,
                                         expiresAt: parsed.expiresAt) {
                    return session.token.isEmpty ? .transientFailure : .renewed
                }
                hooks.sessionDidRenew(session)
                return .renewed
            } catch {
                if isAuthLoss(error) { refreshRejected = true }
                else { return .transientFailure }
            }
        }
        let fallbackAccount = snapshot.fallbackAccount ?? ""
        let fallbackHash = snapshot.fallbackPasswordHash ?? ""
        if (refresh.isEmpty || refreshRejected),
           !fallbackAccount.isEmpty, !fallbackHash.isEmpty,
           session.hasPasswordFallback {
            do {
                let response = try await transport(oauthSpec(session, form: [
                    "grant_type": "password",
                    "account": fallbackAccount,
                    "password": fallbackHash,
                    "scope": "base",
                    "app_id": session.appId,
                ]))
                guard let parsed = NiuKqiCloud.oauthToken(from: response.value,
                                                           previousRefreshToken: nil,
                                                           now: now()) else {
                    return .transientFailure
                }
                if !session.applyRenewal(expectedToken: snapshot.token, token: parsed.token,
                                         refreshToken: parsed.refreshToken,
                                         replaceRefreshToken: true,
                                         expiresAt: parsed.expiresAt) {
                    return session.token.isEmpty ? .transientFailure : .renewed
                }
                hooks.sessionDidRenew(session)
                return .renewed
            } catch {
                if isPasswordRejected(error) {
                    guard session.token == snapshot.token else {
                        return session.token.isEmpty ? .transientFailure : .renewed
                    }
                    session.clearRenewalMaterial()
                    hooks.passwordRejected(session)
                    return .manualLoginRequired
                }
                return .transientFailure
            }
        }
        guard session.token == snapshot.token else {
            return session.token.isEmpty ? .transientFailure : .renewed
        }
        session.clearRenewalMaterial()
        hooks.manualLoginRequired(session)
        return .manualLoginRequired
    }
}

/// Three-state result for the selected NIU vehicle's latest power state.
enum NiuPowerState: Equatable, Sendable {
    case poweredOn
    case poweredOff
    case unknown
}

/// Verified cloud values from `v3/motor_data/battery_info`.
/// Each field is independently nullable; a successful envelope may provide only one.
struct NiuKqiCloudBatteryInfo: Equatable, Sendable {
    let socPercent: Double?
    let estimatedMileageKm: Double?

    init(socPercent: Double? = nil, estimatedMileageKm: Double? = nil) {
        self.socPercent = socPercent
        self.estimatedMileageKm = estimatedMileageKm
    }
}

/// One timestamped wheel metric from cloud wheel data.
struct NiuKqiCloudWheelReading: Equatable, Sendable {
    let value: Double
    let updatedAtMilliseconds: Int64
    let historicalAllowed: Bool
    let disconnected: Bool

    init(value: Double,
         updatedAtMilliseconds: Int64,
         historicalAllowed: Bool = false,
         disconnected: Bool = false) {
        self.value = value
        self.updatedAtMilliseconds = updatedAtMilliseconds
        self.historicalAllowed = historicalAllowed
        self.disconnected = disconnected
    }
}

/// Verified wheel values. Each front/back pressure/temperature field is independently nullable.
struct NiuKqiCloudWheelInfo: Equatable, Sendable {
    let frontPressureBar: NiuKqiCloudWheelReading?
    let backPressureBar: NiuKqiCloudWheelReading?
    let frontTemperatureC: NiuKqiCloudWheelReading?
    let backTemperatureC: NiuKqiCloudWheelReading?

    init(frontPressureBar: NiuKqiCloudWheelReading? = nil,
         backPressureBar: NiuKqiCloudWheelReading? = nil,
         frontTemperatureC: NiuKqiCloudWheelReading? = nil,
         backTemperatureC: NiuKqiCloudWheelReading? = nil) {
        self.frontPressureBar = frontPressureBar
        self.backPressureBar = backPressureBar
        self.frontTemperatureC = frontTemperatureC
        self.backTemperatureC = backTemperatureC
    }

    var isEmpty: Bool {
        frontPressureBar == nil && backPressureBar == nil &&
            frontTemperatureC == nil && backTemperatureC == nil
    }
}

struct NiuKqiCloudWheelDisplayState: Equatable, Sendable {
    let frontPressureBar: Double?
    let backPressureBar: Double?
    let frontTemperatureC: Double?
    let backTemperatureC: Double?
    let frontHistorical: Bool
    let backHistorical: Bool

    init(frontPressureBar: Double? = nil,
         backPressureBar: Double? = nil,
         frontTemperatureC: Double? = nil,
         backTemperatureC: Double? = nil,
         frontHistorical: Bool = false,
         backHistorical: Bool = false) {
        self.frontPressureBar = frontPressureBar
        self.backPressureBar = backPressureBar
        self.frontTemperatureC = frontTemperatureC
        self.backTemperatureC = backTemperatureC
        self.frontHistorical = frontHistorical
        self.backHistorical = backHistorical
    }
}

/// Login persistence is separate from the vehicle ticket. It never stores the password,
/// only an opt-in encrypted MD5 login digest used after a definitive token rejection.
enum NiuKqiCloudKeepLogin {
    private static let option = "niu.cloud.keepLogin.v1"
    private static let autoReloginOption = "niu.cloud.autoRelogin.v1"
    private static let service = "CarWithin.niu.cloud.session.v1"
    private static let cacheKey = "niu.cloud.session.slot.v1"
    private static let defaults = UserDefaults.standard
    struct StoredRecord: Codable {
        var token, appId, sn, mac: String
        var overseas: Bool
        var expiry: Date?
        var refreshToken: String?
        var fallbackAccount: String?
        var fallbackPasswordHash: String?
    }
    static func isEnabled() -> Bool { defaults.object(forKey: option) as? Bool ?? true }
    static func isAutoReloginEnabled() -> Bool {
        isEnabled() && defaults.bool(forKey: autoReloginOption)
    }
    static func disableAutoReloginPreferenceOnly() {
        defaults.set(false, forKey: autoReloginOption)
    }
    static func isMemoryOnly() -> Bool {
        isEnabled() && NiuKqiCloudMemorySession.current() != nil && defaults.string(forKey: cacheKey) == nil
    }
    static func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: option)
        if !enabled {
            defaults.set(false, forKey: autoReloginOption)
            NiuKqiCloudMemorySession.current()?.session.clearPasswordFallback()
            clear()
        } else if let memory = NiuKqiCloudMemorySession.current(), memory.isUsable(),
                let target = NiuKqiCredentialVault.shared.refreshTarget() {
            save(memory.session, sn: memory.sn, mac: target.normalizedMac)
        }
    }
    static func setAutoReloginEnabled(_ enabled: Bool) {
        guard enabled, isEnabled() else {
            defaults.set(false, forKey: autoReloginOption)
            if let memory = NiuKqiCloudMemorySession.current() {
                memory.session.clearPasswordFallback()
            }
            if isEnabled() {
                if let memory = NiuKqiCloudMemorySession.current(),
                   let target = NiuKqiCredentialVault.shared.refreshTarget() {
                    save(memory.session, sn: memory.sn, mac: target.normalizedMac)
                } else {
                    rewriteStoredWithoutFallback()
                }
            }
            return
        }
        defaults.set(true, forKey: autoReloginOption)
    }
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
    }
    static func clear() {
        defaults.removeObject(forKey: cacheKey)
        #if os(iOS)
        SecItemDelete(query as CFDictionary)
        #endif
    }
    static func save(_ session: NiuKqiCloudSession, sn: String, mac: String) {
        #if os(iOS)
        clear()
        guard isEnabled(), !sn.isEmpty, !session.token.isEmpty, session.isUsable() else { return }
        let allowFallback = isAutoReloginEnabled()
        let record = StoredRecord(
            token: session.token,
            appId: session.appId,
            sn: sn,
            mac: mac,
            overseas: session.region == .overseas,
            expiry: session.expiresAt,
            refreshToken: session.refreshToken,
            fallbackAccount: allowFallback ? session.passwordFallbackAccount : nil,
            fallbackPasswordHash: allowFallback ? session.passwordFallbackHash : nil
        )
        guard let data = try? JSONEncoder().encode(record) else { return }
        let slot = UUID().uuidString
        var item = query
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrAccount as String] = slot
        item[kSecValueData as String] = data
        if SecItemAdd(item as CFDictionary, nil) == errSecSuccess {
            defaults.set(slot, forKey: cacheKey)
        }
        #endif
    }
    static func decodeRecord(_ data: Data, mac: String, now: Date,
                             autoReloginEnabled: Bool)
        -> (session: NiuKqiCloudSession, sn: String)? {
        guard let record = try? JSONDecoder().decode(StoredRecord.self, from: data),
              !record.token.isEmpty, !record.sn.isEmpty,
              !record.appId.isEmpty, record.mac == mac else { return nil }
        let session = NiuKqiCloudSession(
            token: record.token,
            region: record.overseas ? .overseas : .domestic,
            appId: record.appId,
            expiresAt: record.expiry,
            refreshToken: record.refreshToken,
            passwordFallbackAccount: autoReloginEnabled ? record.fallbackAccount : nil,
            passwordFallbackHash: autoReloginEnabled ? record.fallbackPasswordHash : nil
        )
        guard !session.token.isEmpty,
              !session.isExpired(now: now) || session.hasRenewalMaterial else { return nil }
        return (session, record.sn)
    }
    static func restore(mac: String) {
        #if os(iOS)
        guard isEnabled() else {
            clear()
            return
        }
        guard let slot = defaults.string(forKey: cacheKey) else { return }
        var item = query
        item[kSecAttrAccount as String] = slot
        item[kSecReturnData as String] = true
        var raw: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &raw) == errSecSuccess else { return }
        guard let data = raw as? Data,
              let restored = decodeRecord(data, mac: mac, now: Date(),
                                          autoReloginEnabled: isAutoReloginEnabled()) else {
            clear()
            return
        }
        if !isAutoReloginEnabled() {
            rewriteStoredWithoutFallback()
        }
        NiuKqiCloudMemorySession.set(session: restored.session, sn: restored.sn, restoring: true)
        #endif
    }
    private static func rewriteStoredWithoutFallback() {
        #if os(iOS)
        guard isEnabled(), let slot = defaults.string(forKey: cacheKey) else { return }
        var item = query
        item[kSecAttrAccount as String] = slot
        item[kSecReturnData as String] = true
        var raw: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &raw) == errSecSuccess,
              let data = raw as? Data,
              var record = try? JSONDecoder().decode(StoredRecord.self, from: data),
              record.fallbackAccount != nil || record.fallbackPasswordHash != nil else { return }
        record.fallbackAccount = nil
        record.fallbackPasswordHash = nil
        guard let updated = try? JSONEncoder().encode(record) else { return }
        var updateQuery = query
        updateQuery[kSecAttrAccount as String] = slot
        let attributes: [String: Any] = [kSecValueData as String: updated]
        if SecItemUpdate(updateQuery as CFDictionary, attributes as CFDictionary) != errSecSuccess {
            clear()
        }
        #endif
    }
}

/// Process-memory only binding of a successful account/vehicle selection.
/// No token, credential or serial number is persisted or logged here.
struct NiuKqiCloudMemorySnapshot: Sendable {
    let session: NiuKqiCloudSession
    let sn: String
    let generation: UInt64

    func isUsable(now: Date = Date()) -> Bool {
        !sn.isEmpty && session.isUsable(now: now)
    }
}

enum NiuKqiCloudMemorySession {
    private static let lock = NSLock()
    private static let defaults = UserDefaults.standard
    // Single active cloud SOC slot: separate opaque SHA256 owner and validated percentage keys.
    private static let lastSOCValueKey = "niu.dash.cloud.lastSOC.value.v1"
    private static let lastSOCOwnerKey = "niu.dash.cloud.lastSOC.owner.v1"
    private static var snapshot: NiuKqiCloudMemorySnapshot?
    private static var generation: UInt64 = 0
    private static var savedCredentialIdentity: String?
    private static var savedCredentialIdentityLoaded = false
    private static var storedSOCLoaded = false
    private static var storedSOCIdentity: String?
    private static var storedSOCValue: Int?
    private static var activeSOCIdentity: String?
    private static var activeLastValidSOC: Int?

    static func set(session: NiuKqiCloudSession, sn: String, restoring: Bool = false,
                    newBinding: Bool = false) {
        let normalized = sn.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock(); defer { lock.unlock() }
        let previousSN = snapshot?.sn
        if !normalized.isEmpty {
            ensureSavedCredentialIdentityLoadedLocked()
        }
        generation &+= 1
        guard !normalized.isEmpty else {
            snapshot = nil
            NiuKqiCloudKeepLogin.clear()
            activeSOCIdentity = nil
            activeLastValidSOC = nil
            clearStoredSOCSlotLocked()
            return
        }
        let boundSession = newBinding ? session.withNewSessionID() : session
        snapshot = NiuKqiCloudMemorySnapshot(session: boundSession, sn: normalized,
                                             generation: generation)
        #if os(iOS)
        if !restoring, let target = NiuKqiCredentialVault.shared.refreshTarget() {
            NiuKqiCloudKeepLogin.save(boundSession, sn: normalized, mac: target.normalizedMac)
        }
        #endif
        if let previousSN, previousSN != normalized {
            // Vehicle changed: never carry the previous vehicle's historical charge.
            clearStoredSOCSlotLocked()
        } else {
            loadStoredSOCSlotLocked()
        }
        let identity = savedCredentialIdentity
        activeSOCIdentity = identity
        if let identity, storedSOCIdentity == identity, let value = storedSOCValue {
            activeLastValidSOC = value
        } else {
            activeLastValidSOC = nil
            if storedSOCIdentity != nil || storedSOCValue != nil ||
                defaults.object(forKey: lastSOCOwnerKey) != nil ||
                defaults.object(forKey: lastSOCValueKey) != nil {
                clearStoredSOCSlotLocked()
            }
        }
    }

    static func persistRefreshedSession(_ session: NiuKqiCloudSession) {
        lock.lock(); defer { lock.unlock() }
        guard let current = snapshot, current.session.sessionID == session.sessionID else { return }
        #if os(iOS)
        guard let target = NiuKqiCredentialVault.shared.refreshTarget() else { return }
        NiuKqiCloudKeepLogin.save(session, sn: current.sn, mac: target.normalizedMac)
        #endif
    }

    static func isActive(session: NiuKqiCloudSession) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return snapshot?.session.sessionID == session.sessionID
    }

    static func rejectPassword(_ session: NiuKqiCloudSession) {
        lock.lock(); defer { lock.unlock() }
        guard let current = snapshot, current.session.sessionID == session.sessionID else { return }
        NiuKqiCloudKeepLogin.disableAutoReloginPreferenceOnly()
        generation &+= 1
        snapshot = nil
        NiuKqiCloudKeepLogin.clear()
    }

    static func invalidate(session: NiuKqiCloudSession) {
        lock.lock(); defer { lock.unlock() }
        guard let current = snapshot, current.session.sessionID == session.sessionID else { return }
        generation &+= 1
        snapshot = nil
        NiuKqiCloudKeepLogin.clear()
    }

    static func clear() {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        snapshot = nil
        NiuKqiCloudKeepLogin.clear()
        activeSOCIdentity = nil
        activeLastValidSOC = nil
    }

    static func clear(savedCredentialIdentity identity: String?) {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        snapshot = nil
        NiuKqiCloudKeepLogin.clear()
        activeSOCIdentity = nil
        activeLastValidSOC = nil
        savedCredentialIdentity = identity
        savedCredentialIdentityLoaded = true
        guard let identity else {
            clearStoredSOCSlotLocked()
            return
        }
        loadStoredSOCSlotLocked()
        if storedSOCIdentity != identity || storedSOCValue == nil {
            clearStoredSOCSlotLocked()
        }
    }

    static func current() -> NiuKqiCloudMemorySnapshot? {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }

    static func currentGeneration() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    /// Clears only the matching generation so a late task cannot discard a
    /// newer login/vehicle selection.
    static func invalidate(ifGeneration expected: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard generation == expected else { return }
        generation &+= 1
        snapshot = nil
        NiuKqiCloudKeepLogin.clear()
    }

    @discardableResult
    static func recordValidSOC(_ value: Int, generation: UInt64) -> Bool {
        guard (0...100).contains(value) else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let snapshot, snapshot.generation == generation, self.generation == generation else {
            return false
        }
        activeLastValidSOC = value
        if let identity = activeSOCIdentity, identity.count == 64 {
            writeStoredSOCSlotLocked(value: value, identity: identity)
        }
        return true
    }

    static func lastValidSOC(for generation: UInt64) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard let snapshot, snapshot.generation == generation, self.generation == generation else {
            return nil
        }
        return activeLastValidSOC
    }

    static func savedVehicleLastValidSOC() -> Int? {
        lock.lock(); defer { lock.unlock() }
        ensureSavedCredentialIdentityLoadedLocked()
        guard snapshot == nil else { return nil }
        loadStoredSOCSlotLocked()
        guard let identity = savedCredentialIdentity,
              storedSOCIdentity == identity,
              let value = storedSOCValue,
              (0...100).contains(value) else { return nil }
        return value
    }

    private static func ensureSavedCredentialIdentityLoadedLocked() {
        guard !savedCredentialIdentityLoaded else { return }
        savedCredentialIdentity = NiuKqiCredentialVault.shared.savedCloudSOCIdentity()
        savedCredentialIdentityLoaded = true
    }

    private static func loadStoredSOCSlotLocked() {
        guard !storedSOCLoaded else { return }
        storedSOCLoaded = true
        guard let owner = defaults.string(forKey: lastSOCOwnerKey),
              owner.count == 64,
              owner.allSatisfy({ $0.isHexDigit && $0.isASCII }),
              let value = defaults.object(forKey: lastSOCValueKey) as? Int,
              (0...100).contains(value) else { return }
        storedSOCIdentity = owner
        storedSOCValue = value
    }

    private static func writeStoredSOCSlotLocked(value: Int, identity: String) {
        guard (0...100).contains(value), identity.count == 64 else { return }
        loadStoredSOCSlotLocked()
        if storedSOCIdentity != identity {
            // Drop any old percentage before changing owner so a partial write cannot pair them.
            defaults.removeObject(forKey: lastSOCValueKey)
            storedSOCValue = nil
            defaults.set(identity, forKey: lastSOCOwnerKey)
            storedSOCIdentity = identity
        }
        guard storedSOCValue != value else { return }
        storedSOCValue = value
        defaults.set(value, forKey: lastSOCValueKey)
    }

    private static func clearStoredSOCSlotLocked() {
        storedSOCLoaded = true
        storedSOCIdentity = nil
        storedSOCValue = nil
        defaults.removeObject(forKey: lastSOCOwnerKey)
        defaults.removeObject(forKey: lastSOCValueKey)
    }
}

/// One vehicle bound to the logged-in account.
struct NiuVehicleArt: Sendable, Equatable {
    var day: [URL] = []
    var night: [URL] = []

    static func parse(_ item: [String: Any]) -> Self {
        func link(_ key: String) -> URL? {
            guard let raw = (item[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  var parts = URLComponents(string: raw.hasPrefix("//") ? "https:" + raw : raw),
                  let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  parts.user == nil, parts.password == nil, parts.port == nil,
                  let host = parts.host?.lowercased(),
                  ["niu.com", "niucache.com", "niu.net"].contains(where: { host == $0 || host.hasSuffix("." + $0) })
            else { return nil }
            parts.scheme = "https"
            return parts.url
        }
        return Self(day: ["index_scooter_img", "list_scooter_img"].compactMap(link),
                    night: ["index_scooter_img_dark", "list_scooter_img_dark"].compactMap(link))
    }
}

struct NiuKqiBoundVehicle: Sendable, Equatable {
    let sn: String
    let name: String
    let model: String
    var art = NiuVehicleArt()

    var displayName: String {
        model.isEmpty || model == name ? name : "\(name) · \(model)"
    }
    var selectionLabel: String {
        let tail = sn.count > 4 ? String(sn.suffix(4)) : "****"
        return "\(displayName) · SN …\(tail)"
    }

    // Existing tickets store the same compact label used by the vehicle picker.
    static func savedSummary(_ label: String) -> String {
        guard let marker = label.range(of: " · SN …", options: .backwards) else { return label }
        let display = label[..<marker.lowerBound]
        let serial = "SN …\(label[marker.upperBound...])"
        guard let separator = display.range(of: " · ") else { return "\(display)\n\(serial)" }
        return "\(display[..<separator.lowerBound])\n\(display[separator.upperBound...]) · \(serial)"
    }

    static func switchable(_ vehicles: [Self], currentSN: String) -> [Self] {
        let list = unique(vehicles)
        guard list.count > 1, list.contains(where: { $0.sn == currentSN }) else { return [] }
        return list
    }

    static func unique(_ vehicles: [Self]) -> [Self] {
        var seen = Set<String>()
        return vehicles.filter { !$0.sn.isEmpty && seen.insert($0.sn).inserted }
    }
}

/// Read-only cloud calls needed to obtain the caller's own vehicle credentials.
/// The plaintext password is hashed with MD5 once and never stored.
enum NiuKqiCloud {
    private final class DirectRequest: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let appIds = ["niu_8xt1afu6", "niu_ktdrr960"]
    private static let userAgentPrefix =
        "manager/5.12.2 (ios; iPhone);lang=zh-CN;clientIdentifier="
    private static let userAgentSuffix = ";timezone=Asia/Shanghai"

    static func userAgent(forHost host: String?) -> String {
        let normalized = host?.lowercased()
        let client = (normalized == "account.niu.com" || normalized == "app-api.niu.com")
            ? "Domestic" : "Overseas"
        return userAgentPrefix + client + userAgentSuffix
    }

    static func userAgent(forURLString url: String) -> String {
        userAgent(forHost: URL(string: url)?.host)
    }

    static func passwordHash(_ password: String) -> String {
        Insecure.MD5.hash(data: Data(password.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func login(account: String,
                      password: String,
                      region: NiuKqiRegion,
                      appId: String? = nil,
                      passwordFallback: Bool = false) async throws -> NiuKqiCloudSession {
        guard !account.isEmpty, !password.isEmpty else {
            throw NiuKqiError.message(NiuBLECL("账号或密码为空"))
        }
        let hash = passwordHash(password)
        let fallbackAccount = passwordFallback
            ? account.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let fallbackHash = passwordFallback ? hash : nil
        var lastError: Error?
        for candidate in (appId.map { [$0] } ?? appIds) {
            do {
                let form = [
                    "account": account,
                    "password": hash,
                    "grant_type": "password",
                    "scope": "base",
                    "app_id": candidate,
                ]
                let data = try await request(
                    method: "POST",
                    url: region.accountHost + "v3/api/oauth2/token",
                    form: form,
                    strictStatus: true
                )
                if let session = parseLoginSession(data: data, region: region,
                                                   appId: candidate, now: Date(),
                                                   fallbackAccount: fallbackAccount,
                                                   fallbackPasswordHash: fallbackHash) {
                    return session
                }
                lastError = NiuKqiError.message(NiuBLECL("登录响应缺少 token"))
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NiuKqiError.message(NiuBLECL("登录失败"))
    }

    static func parseLoginSession(data: [String: Any], region: NiuKqiRegion,
                                  appId: String, now: Date,
                                  fallbackAccount: String? = nil,
                                  fallbackPasswordHash: String? = nil) -> NiuKqiCloudSession? {
        guard let parsed = oauthToken(from: data, previousRefreshToken: nil, now: now) else {
            return nil
        }
        return NiuKqiCloudSession(
            token: parsed.token,
            region: region,
            appId: appId,
            expiresAt: parsed.expiresAt,
            refreshToken: parsed.refreshToken,
            passwordFallbackAccount: fallbackAccount,
            passwordFallbackHash: fallbackPasswordHash
        )
    }

    static func oauthToken(from data: [String: Any], previousRefreshToken: String?,
                           now: Date) -> (token: String, refreshToken: String?, expiresAt: Date?)? {
        let info = data["token"] as? [String: Any] ?? data
        guard let token = info["access_token"] as? String, !token.isEmpty else { return nil }
        let returnedRefresh = [info["refresh_token"], info["refreshToken"],
                               data["refresh_token"]]
            .compactMap { $0 as? String }
            .first { !$0.isEmpty }
        let refresh = returnedRefresh ??
            previousRefreshToken.flatMap { $0.isEmpty ? nil : $0 }
        let expiresAt = tokenExpiry(from: info, now: now) ??
            tokenExpiry(from: data, now: now)
        return (token, refresh, expiresAt)
    }

    private static func tokenExpiry(from tokenInfo: [String: Any]?, now: Date) -> Date? {
        guard let tokenInfo else { return nil }
        for key in ["expires_in", "expiresIn", "expire_in"] {
            guard let raw = tokenInfo[key] else { continue }
            let seconds: Double?
            if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                seconds = number.doubleValue
            } else if let text = raw as? String {
                seconds = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                seconds = nil
            }
            guard let seconds, seconds.isFinite, seconds > 0 else { continue }
            return now.addingTimeInterval(min(seconds, 31_536_000))
        }
        return nil
    }

    static func isDefinitiveAuthFailure(_ error: Error) -> Bool {
        guard let cloud = error as? NiuKqiError else { return false }
        switch cloud {
        case .authRequired:
            return true
        case .response(_, let httpStatus, let cloudStatus):
            return httpStatus == 401 || cloudStatus == 1131
        case .message:
            return false
        }
    }

    static let projectionLabels = [
        ("cast_navigation", NiuBLECL("导航投屏")),
        ("wifi_navigation", NiuBLECL("Wi-Fi 导航")),
        ("bluetooth_pic_navigation", NiuBLECL("蓝牙图片导航")),
        ("bluetooth_navigation", NiuBLECL("蓝牙导航提示")),
        ("p2p_navigation", NiuBLECL("Wi-Fi 直连")),
        ("sup_conf_network", NiuBLECL("车辆网络配置")),
        ("dashboard_ble", NiuBLECL("仪表蓝牙"))
    ]

    static func projectionFeatures(_ data: [String: Any]) -> [String: Bool] {
        let types = ["16": "cast_navigation", "17": "wifi_navigation", "18": "bluetooth_pic_navigation",
                     "52": "sup_conf_network", "54": "p2p_navigation"]
        var flags = [String: Bool]()
        var conflicts = Set<String>()
        func ingest(_ row: [String: Any], id: String? = nil, namedOnly: String? = nil) {
            var names = Set<String>()
            let explicitName = firstString(in: row, keys: ["featureName", "feature_name"])
            if let namedOnly {
                guard explicitName == namedOnly else { return }
                names.insert(namedOnly)
            } else {
                if let key = explicitName,
                   projectionLabels.contains(where: { $0.0 == key }) { names.insert(key) }
                if let id, let key = types[id] { names.insert(key) }
                for field in ["featureType", "feature_type"] {
                    if let raw = row[field], let key = types[String(describing: raw)] { names.insert(key) }
                }
            }
            guard names.count == 1, let key = names.first else { conflicts.formUnion(names); return }
            guard let value = row["isSupport"] ?? row["is_support"] else { return }
            let supported: Bool
            switch String(describing: value).lowercased() {
            case "1", "true": supported = true
            case "0", "false": supported = false
            default: return
            }
            if let previous = flags.updateValue(supported, forKey: key), previous != supported {
                conflicts.insert(key)
            }
        }
        for case let row as [String: Any] in (data["features"] as? [Any] ?? []) { ingest(row) }
        if let dict = data["featureDic"] as? [String: Any] {
            for id in types.keys {
                if let row = dict[id] as? [String: Any] { ingest(row, id: id) }
            }
            // Only the explicitly named dashboard_ble marker is accepted from
            // unknown numeric ids; other unrelated featureDic rows stay untouched.
            for (rawID, rawRow) in dict where types[rawID] == nil {
                guard let row = rawRow as? [String: Any] else { continue }
                ingest(row, namedOnly: "dashboard_ble")
            }
        }
        for key in conflicts { flags.removeValue(forKey: key) }
        flags["can_bus"] = canBusType(data)
        return flags
    }

    private static func canBusType(_ data: [String: Any]) -> Bool? {
        guard let bus = data["bus_protocol_type"], let type = Int(String(describing: bus)),
              (0...2).contains(type) else { return nil }
        return type == 1
    }

    static func screenSize(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                .replacingOccurrences(of: "×", with: "x"),
              value.range(of: "^[1-9][0-9]{1,3}x[1-9][0-9]{1,3}$", options: .regularExpression) != nil else { return nil }
        return value.replacingOccurrences(of: "x", with: "×")
    }

    static func fetchFeatures(_ session: NiuKqiCloudSession, vehicle: NiuKqiBoundVehicle) async
        -> (flags: [String: Bool], panel: String?, art: NiuVehicleArt) {
        guard vehicle.sn.range(of: "^[a-zA-Z0-9_-]{4,64}$", options: .regularExpression) != nil,
              let data = try? await authenticatedGET(
                 session, url: session.region.apiHost + "v5/scooter/detail/" + encode(vehicle.sn),
                 timeout: 4.5) else { return ([:], nil, vehicle.art) }
        var art = NiuVehicleArt.parse(data)
        art.day = art.day + vehicle.art.day.filter { !art.day.contains($0) }
        art.night = art.night + vehicle.art.night.filter { !art.night.contains($0) }
        return (projectionFeatures(data), screenSize(firstString(in: data, keys: ["screen_resolution", "screenResolution"])), art)
    }

    // Public CDN only. Never forward an account token or follow a redirect.
    static func downloadArtwork(_ url: URL) async throws -> Data? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration, delegate: DirectRequest(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (file, response) = try await session.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= 6 * 1024 * 1024 else { return nil }
        return try Data(contentsOf: file)
    }

    static func fetchBySerial(_ session: NiuKqiCloudSession, sn: String) async throws -> NiuKqiCredentials {
        guard !sn.isEmpty else { throw NiuKqiError.message(NiuBLECL("车辆 SN 为空")) }
        let data = try await authenticatedGET(
            session,
            url: session.region.apiHost + "v5/ble/bleinfo?sn=" + encode(sn)
        )
        return try parse(data, fallbackMac: nil)
    }

    /// Read-only battery estimate/SOC for the currently selected bound vehicle.
    static func fetchBatteryInfo(_ session: NiuKqiCloudSession, sn: String) async throws -> NiuKqiCloudBatteryInfo {
        let normalized = sn.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.range(of: "^[a-zA-Z0-9_-]{4,64}$", options: .regularExpression) != nil else {
            throw NiuKqiError.message(NiuBLECL("车辆 SN 无效"))
        }
        let data = try await authenticatedGET(
            session,
            url: session.region.apiHost + "v3/motor_data/battery_info?sn=" + encode(normalized),
            keepEnvelope: true,
            timeout: 4.5,
            strictStatus: true
        )
        guard let info = parseBatteryInfo(response: data) else {
            throw NiuKqiError.message(NiuBLECL("云端电池数据无效"))
        }
        return info
    }

    static func parseBatteryInfo(response: [String: Any]) -> NiuKqiCloudBatteryInfo? {
        guard let status = cloudNumber(response["status"]), status == 0 else { return nil }
        guard let data = response["data"] as? [String: Any] else { return nil }
        var charges: [Double] = []
        if let batteries = data["batteries"] as? [String: Any] {
            for key in ["compartmentA", "compartmentB"] {
                guard let compartment = batteries[key] as? [String: Any],
                      cloudBool(compartment["isConnected"]) == true,
                      let charging = cloudNumber(compartment["batteryCharging"]),
                      charging.isFinite, charging >= 0, charging <= 100 else { continue }
                charges.append(charging)
            }
        }
        let soc = charges.min()
        let mileage: Double?
        if let rawMileage = cloudNumber(data["estimatedMileage"]),
           rawMileage.isFinite, rawMileage >= 0, rawMileage <= 9999 {
            mileage = rawMileage
        } else {
            mileage = nil
        }
        guard soc != nil || mileage != nil else { return nil }
        return NiuKqiCloudBatteryInfo(socPercent: soc, estimatedMileageKm: mileage)
    }

    /// Read-only power state for the currently logged-in account's selected vehicle.
    /// May restore saved keep-login into memory, but never signs in, picks another vehicle,
    /// displays UI, starts projection, or writes vehicle state.
    static func fetchCurrentPowerState() async -> NiuPowerState {
        guard let target = NiuKqiCredentialVault.shared.refreshTarget() else { return .unknown }
        if NiuKqiCloudMemorySession.current() == nil {
            NiuKqiCloudKeepLogin.restore(mac: target.normalizedMac)
        }
        guard let bound = NiuKqiCloudMemorySession.current(), bound.isUsable(),
              let verifiedTarget = NiuKqiCredentialVault.shared.refreshTarget(),
              verifiedTarget == target else { return .unknown }
        let state = await fetchPowerState(bound.session, sn: bound.sn)
        guard let current = NiuKqiCloudMemorySession.current(), current.isUsable(),
              current.generation == bound.generation,
              current.sn == bound.sn, current.session == bound.session,
              let latestTarget = NiuKqiCredentialVault.shared.refreshTarget(),
              latestTarget == verifiedTarget else { return .unknown }
        return state
    }

    /// Read-only latest power state for one bound vehicle using the existing account token.
    static let powerFreshnessMaximumAgeMilliseconds: Int64 = 60_000
    static let powerFreshnessFutureToleranceMilliseconds: Int64 = 5_000
    private static let minimumMillisecondTimestamp: Int64 = 100_000_000_000

    static func fetchPowerState(_ session: NiuKqiCloudSession, sn: String) async -> NiuPowerState {
        let normalized = sn.trimmingCharacters(in: .whitespacesAndNewlines)
        guard session.isUsable(),
              normalized.range(of: "^[a-zA-Z0-9_-]{4,64}$", options: .regularExpression) != nil else {
            return .unknown
        }
        do {
            let response = try await authenticatedGET(
                session,
                url: session.region.apiHost + "v5/scooter/motor_data/index_info?sn=" + encode(normalized),
                keepEnvelope: true,
                timeout: 4.5,
                strictStatus: true
            )
            return parsePowerState(response: response, sn: normalized,
                                   nowMilliseconds: currentMilliseconds())
        } catch {
            return .unknown
        }
    }

    /// Pure three-state parser for the already-received `index_info` envelope.
    static func parsePowerState(response: [String: Any], sn: String,
                                nowMilliseconds: Int64) -> NiuPowerState {
        guard !sn.isEmpty,
              let status = cloudNumber(response["status"]), status == 0,
              let data = response["data"] as? [String: Any] else { return .unknown }
        if let rawSN = data["sn"] {
            guard let value = rawSN as? String, value == sn else { return .unknown }
        }
        if let rawOnline = data["ss_online_sta"] {
            guard strictPowerBit(rawOnline) == 1 else { return .unknown }
        }
        guard let acc = strictPowerBit(data["isAccOn"]),
              let timestamp = strictMilliseconds(data["infoTimestamp"]),
              timestamp >= minimumMillisecondTimestamp else { return .unknown }
        let (age, overflow) = nowMilliseconds.subtractingReportingOverflow(timestamp)
        guard !overflow,
              age >= -powerFreshnessFutureToleranceMilliseconds,
              age <= powerFreshnessMaximumAgeMilliseconds else { return .unknown }
        return acc == 1 ? .poweredOn : .poweredOff
    }

    /// Read-only wheel pressure/temperature for the currently bound vehicle. Prefers the
    /// dedicated `v5/tire_gauge/realtime` endpoint and falls back to `index_info` for
    /// non-authorization failures or when the dedicated payload has no usable readings.
    /// Offline vehicles/sensors still use their last cloud reading up to the history limit.
    /// Never retries cancellation or identity mismatches, and never logs payloads.
    static let wheelFreshnessMaximumAgeMilliseconds: Int64 = powerFreshnessMaximumAgeMilliseconds
    /// Keep showing the last cloud wheel reading for up to 7 days (with its update age)
    /// even when the vehicle or wheel sensors are offline while parked.
    static let wheelHistoryMaximumAgeMilliseconds: Int64 = 7 * 24 * 60 * 60 * 1000
    static let wheelFreshnessFutureToleranceMilliseconds: Int64 = powerFreshnessFutureToleranceMilliseconds
    private static let minimumWheelMilliseconds: Int64 = 100_000_000_000

    enum WheelRealtimeOutcome {
        case usable(NiuKqiCloudWheelInfo)
        case identityMismatch
        case noSupportedReadings
        case unusable
    }

    static func wheelRealtimeURL(_ session: NiuKqiCloudSession, sn: String) -> String? {
        let normalized = sn.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.range(of: "^[a-zA-Z0-9_-]{4,64}$", options: .regularExpression) != nil,
              let base = URL(string: session.region.apiHost),
              base.scheme?.lowercased() == "https", base.host != nil,
              let target = URL(string: session.region.apiHost + "v5/tire_gauge/realtime?sn=" + encode(normalized)),
              target.scheme?.lowercased() == "https",
              target.host?.lowercased() == base.host?.lowercased(),
              target.port == nil || target.port == 443,
              target.user == nil, target.password == nil,
              target.path == "/v5/tire_gauge/realtime" else { return nil }
        return target.absoluteString
    }

    static func wheelIndexInfoURL(_ session: NiuKqiCloudSession, sn: String) -> String? {
        let normalized = sn.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.range(of: "^[a-zA-Z0-9_-]{4,64}$", options: .regularExpression) != nil,
              let base = URL(string: session.region.apiHost),
              base.scheme?.lowercased() == "https", base.host != nil,
              let target = URL(string: session.region.apiHost + "v5/scooter/motor_data/index_info?sn=" + encode(normalized)),
              target.scheme?.lowercased() == "https",
              target.host?.lowercased() == base.host?.lowercased(),
              target.port == nil || target.port == 443,
              target.user == nil, target.password == nil,
              target.path == "/v5/scooter/motor_data/index_info" else { return nil }
        return target.absoluteString
    }

    static func fetchWheelInfo(_ session: NiuKqiCloudSession, sn: String) async -> NiuKqiCloudWheelInfo? {
        let normalized = sn.trimmingCharacters(in: .whitespacesAndNewlines)
        guard session.isUsable(),
              normalized.range(of: "^[a-zA-Z0-9_-]{4,64}$", options: .regularExpression) != nil else {
            return nil
        }
        guard let realtimeURL = wheelRealtimeURL(session, sn: normalized) else { return nil }
        do {
            let response = try await authenticatedGET(
                session,
                url: realtimeURL,
                keepEnvelope: true,
                timeout: 4.5,
                strictStatus: true
            )
            switch wheelRealtimeOutcome(response: response, sn: normalized,
                                         nowMilliseconds: currentMilliseconds()) {
            case .usable(let info):
                return info
            case .identityMismatch:
                return nil
            case .unusable, .noSupportedReadings:
                break
            }
        } catch {
            if Task.isCancelled { return nil }
            guard shouldFallbackWheelRealtime(error) else { return nil }
        }
        if Task.isCancelled { return nil }
        guard let legacyURL = wheelIndexInfoURL(session, sn: normalized) else { return nil }
        do {
            let response = try await authenticatedGET(
                session,
                url: legacyURL,
                keepEnvelope: true,
                timeout: 4.5,
                strictStatus: true
            )
            return parseWheelInfo(response: response, sn: normalized,
                                  nowMilliseconds: currentMilliseconds())
        } catch {
            return nil
        }
    }

    static func wheelRealtimeFallbackAllowed(httpStatus: Int?, cloudStatus: Int?) -> Bool {
        // Authorization failures must not be retried against another endpoint; every
        // other failure can still try the legacy index_info route.
        if httpStatus == 401 || cloudStatus == 1131 { return false }
        return true
    }

    private static func shouldFallbackWheelRealtime(_ error: Error) -> Bool {
        guard let cloud = error as? NiuKqiError else { return true }
        switch cloud {
        case .message:
            return true
        case .authRequired:
            return false
        case .response(_, let httpStatus, let cloudStatus):
            return wheelRealtimeFallbackAllowed(httpStatus: httpStatus, cloudStatus: cloudStatus)
        }
    }

    /// Pure parser for dedicated `v5/tire_gauge/realtime` wheel fields. Zero temperature is valid.
    static func parseWheelRealtime(response: [String: Any], sn: String,
                                   nowMilliseconds: Int64) -> NiuKqiCloudWheelInfo? {
        guard case .usable(let info) = wheelRealtimeOutcome(
            response: response, sn: sn, nowMilliseconds: nowMilliseconds
        ) else { return nil }
        return info
    }

    static func wheelRealtimeOutcome(response: [String: Any], sn: String,
                                     nowMilliseconds: Int64) -> WheelRealtimeOutcome {
        guard !sn.isEmpty, nowMilliseconds > 0,
              let status = cloudNumber(response["status"]), status == 0 else { return .unusable }
        if let rawSN = response["sn"] {
            guard let value = rawSN as? String, value == sn else { return .identityMismatch }
        }
        guard let rawData = response["data"], !(rawData is NSNull) else { return .noSupportedReadings }
        guard let data = rawData as? [String: Any] else { return .unusable }
        if let rawSN = data["sn"] {
            guard let value = rawSN as? String, value == sn else { return .identityMismatch }
        }
        func side(_ key: String) -> (pressure: NiuKqiCloudWheelReading?,
                                     temperature: NiuKqiCloudWheelReading?,
                                     unpaired: Bool, invalid: Bool) {
            guard let wheel = data[key] as? [String: Any] else {
                return (nil, nil, false, false)
            }
            var disconnected = false
            if let rawStatus = wheel["status"] {
                guard let wheelStatus = rawStatus as? [String: Any] else {
                    return (nil, nil, false, true)
                }
                if let rawPaired = wheelStatus["paired"] {
                    guard let paired = cloudBool(rawPaired) else {
                        return (nil, nil, false, true)
                    }
                    guard paired else { return (nil, nil, true, false) }
                }
                if let rawConnected = wheelStatus["connected"] {
                    guard let connected = cloudBool(rawConnected) else {
                        return (nil, nil, false, true)
                    }
                    disconnected = !connected
                }
            }
            guard let timestamp = displayableWheelTimestamp(
                wheel["lastupdate"], nowMilliseconds: nowMilliseconds, allowHistory: true
            ) else { return (nil, nil, false, false) }
            func reading(_ field: String, pressure: Bool) -> NiuKqiCloudWheelReading? {
                guard let raw = wheel[field], let value = cloudNumber(raw), value.isFinite else { return nil }
                if pressure {
                    guard value > 0, value <= 20 else { return nil }
                } else {
                    guard value >= -100, value <= 200 else { return nil }
                }
                return NiuKqiCloudWheelReading(
                    value: value,
                    updatedAtMilliseconds: timestamp,
                    historicalAllowed: true,
                    disconnected: disconnected
                )
            }
            return (reading("pressure", pressure: true),
                    reading("temperature", pressure: false), false, false)
        }
        let front = side("front")
        let rear = side("rear")
        let info = NiuKqiCloudWheelInfo(
            frontPressureBar: front.pressure,
            backPressureBar: rear.pressure,
            frontTemperatureC: front.temperature,
            backTemperatureC: rear.temperature
        )
        if !info.isEmpty { return .usable(info) }
        if front.invalid || rear.invalid || (front.unpaired && rear.unpaired) {
            return .unusable
        }
        return .noSupportedReadings
    }

    /// Pure parser for legacy `index_info` wheel fields. A response with no fresh valid wheel
    /// metric fails. Pressure/temperature and front/back remain independent; zero temperature is valid.
    static func parseWheelInfo(response: [String: Any], sn: String,
                               nowMilliseconds: Int64) -> NiuKqiCloudWheelInfo? {
        guard !sn.isEmpty,
              let status = cloudNumber(response["status"]), status == 0,
              let data = response["data"] as? [String: Any] else { return nil }
        if let rawSN = data["sn"] {
            guard let value = rawSN as? String, value == sn else { return nil }
        }
        guard nowMilliseconds > 0 else { return nil }
        // The legacy response has no wheel timestamps; use the vehicle info timestamp only
        // when it is displayable, and keep the reading as historical so old values can show.
        let infoTimestamp = displayableWheelTimestamp(data["infoTimestamp"],
                                                      nowMilliseconds: nowMilliseconds,
                                                      allowHistory: true)
        let frontOwnTimestamp = displayableWheelTimestamp(data["front_wheel_update_timestamp"],
                                                          nowMilliseconds: nowMilliseconds,
                                                          allowHistory: true)
        let backOwnTimestamp = displayableWheelTimestamp(data["back_wheel_update_timestamp"],
                                                         nowMilliseconds: nowMilliseconds,
                                                         allowHistory: true)
        let frontTimestamp = frontOwnTimestamp ?? infoTimestamp
        let backTimestamp = backOwnTimestamp ?? infoTimestamp
        func reading(_ key: String, timestamp: Int64?, pressure: Bool,
                     usingInfoTimestamp: Bool) -> NiuKqiCloudWheelReading? {
            guard let timestamp, let raw = data[key], let value = cloudNumber(raw), value.isFinite else { return nil }
            if pressure {
                guard value > 0, value <= 20 else { return nil }
            } else {
                guard value >= -100, value <= 200 else { return nil }
            }
            return NiuKqiCloudWheelReading(value: value, updatedAtMilliseconds: timestamp,
                                          historicalAllowed: true, disconnected: usingInfoTimestamp)
        }
        let info = NiuKqiCloudWheelInfo(
            frontPressureBar: reading("front_wheel_pressure", timestamp: frontTimestamp, pressure: true,
                                      usingInfoTimestamp: frontOwnTimestamp == nil),
            backPressureBar: reading("back_wheel_pressure", timestamp: backTimestamp, pressure: true,
                                     usingInfoTimestamp: backOwnTimestamp == nil),
            frontTemperatureC: reading("front_wheel_temperature", timestamp: frontTimestamp, pressure: false,
                                       usingInfoTimestamp: frontOwnTimestamp == nil),
            backTemperatureC: reading("back_wheel_temperature", timestamp: backTimestamp, pressure: false,
                                      usingInfoTimestamp: backOwnTimestamp == nil)
        )
        return info.isEmpty ? nil : info
    }

    static func isDisplayableWheelTimestamp(_ timestamp: Int64, nowMilliseconds: Int64,
                                            allowHistory: Bool) -> Bool {
        guard timestamp >= minimumWheelMilliseconds, nowMilliseconds > 0 else { return false }
        let (age, overflow) = nowMilliseconds.subtractingReportingOverflow(timestamp)
        guard !overflow else { return false }
        guard age >= -wheelFreshnessFutureToleranceMilliseconds else { return false }
        let maximum = allowHistory ? wheelHistoryMaximumAgeMilliseconds : wheelFreshnessMaximumAgeMilliseconds
        return age <= maximum
    }

    static func isFreshWheelTimestamp(_ timestamp: Int64, nowMilliseconds: Int64) -> Bool {
        isDisplayableWheelTimestamp(timestamp, nowMilliseconds: nowMilliseconds, allowHistory: false)
    }

    static func isDisplayableWheelReading(_ reading: NiuKqiCloudWheelReading,
                                          nowMilliseconds: Int64) -> Bool {
        isDisplayableWheelTimestamp(reading.updatedAtMilliseconds, nowMilliseconds: nowMilliseconds,
                                    allowHistory: reading.historicalAllowed)
    }

    static func isFreshWheelReading(_ reading: NiuKqiCloudWheelReading,
                                    nowMilliseconds: Int64) -> Bool {
        guard isDisplayableWheelReading(reading, nowMilliseconds: nowMilliseconds),
              !reading.disconnected else { return false }
        let (age, overflow) = nowMilliseconds.subtractingReportingOverflow(reading.updatedAtMilliseconds)
        guard !overflow else { return false }
        return age <= wheelFreshnessMaximumAgeMilliseconds
    }

    static func isHistoricalWheelReading(_ reading: NiuKqiCloudWheelReading,
                                         nowMilliseconds: Int64) -> Bool {
        isDisplayableWheelReading(reading, nowMilliseconds: nowMilliseconds) &&
            !isFreshWheelReading(reading, nowMilliseconds: nowMilliseconds)
    }

    static func wheelReadingAgeMilliseconds(_ reading: NiuKqiCloudWheelReading,
                                             nowMilliseconds: Int64) -> Int64? {
        guard isDisplayableWheelReading(reading, nowMilliseconds: nowMilliseconds) else { return nil }
        let (age, overflow) = nowMilliseconds.subtractingReportingOverflow(reading.updatedAtMilliseconds)
        guard !overflow else { return nil }
        return max(0, age)
    }

    static func wheelDisplayState(_ info: NiuKqiCloudWheelInfo?,
                                  pressureRequested: Bool,
                                  temperatureRequested: Bool,
                                  nowMilliseconds: Int64) -> NiuKqiCloudWheelDisplayState {
        guard let info else { return NiuKqiCloudWheelDisplayState() }
        func shown(_ reading: NiuKqiCloudWheelReading?) -> NiuKqiCloudWheelReading? {
            guard let reading, isDisplayableWheelReading(reading, nowMilliseconds: nowMilliseconds) else { return nil }
            return reading
        }
        let frontPressure = pressureRequested ? shown(info.frontPressureBar) : nil
        let backPressure = pressureRequested ? shown(info.backPressureBar) : nil
        let frontTemperature = temperatureRequested ? shown(info.frontTemperatureC) : nil
        let backTemperature = temperatureRequested ? shown(info.backTemperatureC) : nil
        let frontReadings = [frontPressure, frontTemperature].compactMap { $0 }
        let backReadings = [backPressure, backTemperature].compactMap { $0 }
        let frontHistorical = frontReadings.contains {
            isHistoricalWheelReading($0, nowMilliseconds: nowMilliseconds)
        }
        let backHistorical = backReadings.contains {
            isHistoricalWheelReading($0, nowMilliseconds: nowMilliseconds)
        }
        return NiuKqiCloudWheelDisplayState(
            frontPressureBar: frontPressure?.value,
            backPressureBar: backPressure?.value,
            frontTemperatureC: frontTemperature?.value,
            backTemperatureC: backTemperature?.value,
            frontHistorical: frontHistorical,
            backHistorical: backHistorical
        )
    }

    private static func displayableWheelTimestamp(_ raw: Any?, nowMilliseconds: Int64,
                                                  allowHistory: Bool) -> Int64? {
        guard let timestamp = strictWheelTimestamp(raw),
              isDisplayableWheelTimestamp(timestamp, nowMilliseconds: nowMilliseconds,
                                          allowHistory: allowHistory) else { return nil }
        return timestamp
    }

    private static func strictWheelTimestamp(_ raw: Any?) -> Int64? {
        guard let raw else { return nil }
        let integer: Int64
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            guard strictIntegerType(number) else { return nil }
            integer = number.int64Value
        } else if let value = raw as? Int {
            integer = Int64(value)
        } else if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let bytes = Array(trimmed.utf8)
            guard !bytes.isEmpty, bytes.allSatisfy({ (48...57).contains($0) }),
                  let value = Int64(trimmed) else { return nil }
            integer = value
        } else {
            return nil
        }
        guard integer > 0 else { return nil }
        if integer >= minimumWheelMilliseconds { return integer }
        let (milliseconds, overflow) = integer.multipliedReportingOverflow(by: 1000)
        return overflow ? nil : milliseconds
    }

    static func currentMilliseconds(_ date: Date = Date()) -> Int64 {
        let value = (date.timeIntervalSince1970 * 1000).rounded(.down)
        guard value.isFinite, value >= Double(Int64.min), value <= Double(Int64.max) else { return 0 }
        return Int64(value)
    }

    private static func strictPowerBit(_ raw: Any?) -> Int? {
        guard let raw else { return nil }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            guard strictIntegerType(number) else { return nil }
            let value = number.int64Value
            return value == 0 || value == 1 ? Int(value) : nil
        }
        if let value = raw as? Int {
            return value == 0 || value == 1 ? value : nil
        }
        if let text = raw as? String {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines) {
            case "0": return 0
            case "1": return 1
            default: return nil
            }
        }
        return nil
    }

    private static func strictMilliseconds(_ raw: Any?) -> Int64? {
        guard let raw else { return nil }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            guard strictIntegerType(number) else { return nil }
            return number.int64Value
        }
        if let value = raw as? Int { return Int64(value) }
        if let text = raw as? String {
            let bytes = Array(text.utf8)
            guard bytes.count == 13, bytes.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int64(text)
        }
        return nil
    }

    private static func strictIntegerType(_ number: NSNumber) -> Bool {
        ["c", "i", "s", "l", "q", "C", "I", "S", "L", "Q"]
            .contains(String(cString: number.objCType))
    }

    private static func cloudNumber(_ raw: Any?) -> Double? {
        guard let raw else { return nil }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            let value = number.doubleValue
            return value.isFinite ? value : nil
        }
        if let value = raw as? Double { return value.isFinite ? value : nil }
        if let value = raw as? Int { return Double(value) }
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
            return value
        }
        return nil
    }

    private static func cloudBool(_ raw: Any?) -> Bool? {
        guard let raw else { return nil }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
            let value = number.doubleValue
            if value == 1 { return true }
            if value == 0 { return false }
            return nil
        }
        if let value = raw as? Bool { return value }
        if let text = raw as? String {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true": return true
            case "0", "false": return false
            default: return nil
            }
        }
        return nil
    }

    static func fetchByMac(_ session: NiuKqiCloudSession, mac: String) async throws -> NiuKqiCredentials {
        guard !mac.isEmpty else { throw NiuKqiError.message(NiuBLECL("车辆 MAC 为空")) }
        let data = try await authenticatedGET(
            session,
            url: session.region.apiHost + "v5/device/bluetooth_secret?mac=" + encode(mac)
        )
        return try parse(data, fallbackMac: mac)
    }

    /// Return all vehicles bound to the signed-in account.
    static func fetchBoundVehicles(_ session: NiuKqiCloudSession) async throws -> [NiuKqiBoundVehicle] {
        do {
            return try await readVehicleList(session)
        } catch let error as URLError where shouldRetryVehicleList(error) {
            // Retry just the read, in this login task. Cancellation stops the retry.
            try await Task.sleep(nanoseconds: 650_000_000)
            try Task.checkCancellation()
            return try await readVehicleList(session)
        }
    }

    static func shouldRetryVehicleList(_ error: URLError) -> Bool {
        [.timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed]
            .contains(error.code)
    }

    static func vehicleListFailureMessage(_ error: Error) -> String {
        if let network = error as? URLError {
            return network.code == .timedOut
                ? NiuBLECL("账户已登录，读取车辆列表超时。请检查网络后重试。")
                : NiuBLECL("账户已登录，无法连接小牛云。请检查手机能否上网。")
        }
        if let cloud = error as? NiuKqiError {
            switch cloud {
            case .authRequired(let message):
                return message
            case .message(NiuBLECL("车辆列表格式无效")), .message(NiuBLECL("车辆条目缺少 SN")):
                return NiuBLECL("账户已登录，车辆列表格式异常。请导出日志反馈。")
            default:
                break
            }
        }
        return NiuBLECL("账户已登录，但未能读取车辆列表。请在小牛 APP 中重新登录账号然后回到 Carwithin 重新登录账号尝试，或检查网络后重试。")
    }

    private static func readVehicleList(_ session: NiuKqiCloudSession) async throws -> [NiuKqiBoundVehicle] {
        let response = try await authenticatedGET(
            session,
            url: session.region.apiHost + "v5/scooter/list",
            keepEnvelope: true
        )
        return try parseBoundVehicles(response)
    }

    static func parseBoundVehicles(_ response: [String: Any]) throws -> [NiuKqiBoundVehicle] {
        guard let array = vehicleArray(in: response) else { throw NiuKqiError.message(NiuBLECL("车辆列表格式无效")) }
        let vehicles = try array.map { item -> NiuKqiBoundVehicle in
            guard let sn = firstString(in: item, keys: ["sn_id", "sn"]) else { throw NiuKqiError.message(NiuBLECL("车辆条目缺少 SN")) }
            let name = firstString(in: item, keys: ["scooter_name", "vehicleName", "nickName", "name", "vehicleNickName"]) ?? NiuBLECL("车辆")
            let model = firstString(in: item, keys: ["sku_name", "skuName", "model", "vehicleModel", "vehicleType", "seriesName", "product_type", "productType"]) ?? ""
            return NiuKqiBoundVehicle(sn: sn, name: name, model: model, art: NiuVehicleArt.parse(item))
        }
        return NiuKqiBoundVehicle.unique(vehicles)
    }

    private static func vehicleArray(in data: [String: Any]) -> [[String: Any]]? {
        for key in ["data", "items", "list", "vehicles", "scooters", "bindList"] {
            if let array = data[key] as? [[String: Any]] { return array }
            if let nested = data[key] as? [String: Any], let array = vehicleArray(in: nested) { return array }
        }
        return nil
    }

    private static func firstString(in item: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = (item[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func parse(_ data: [String: Any], fallbackMac: String?) throws -> NiuKqiCredentials {
        let mac = (data["bleMac"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackMac ?? ""
        let password = data["blePassword"] as? String ?? ""
        guard !mac.isEmpty else { throw NiuKqiError.message(NiuBLECL("车辆凭据缺少 BLE MAC")) }
        guard !password.isEmpty else { throw NiuKqiError.message(NiuBLECL("车辆凭据缺少 BLE 密码")) }
        let explicit = Int(String(describing: data["protocolVersion"] ?? "")) ?? 0
        let bus = Int(String(describing: data["bus_protocol_type"] ?? ""))
        let rawVersion = [10, 20, 21].contains(explicit) ? explicit : (bus ?? explicit)
        let version: Int
        switch rawVersion {
        case 10, 20, 21: version = rawVersion
        case 1: version = 10
        case 2: version = 20
        default: version = 20
        }
        return NiuKqiCredentials(
            bleMac: mac,
            blePassword: password,
            bleAes: (data["bleAes"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            bleSign: (data["bleSign"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            bleName: (data["bleName"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            protocolVersion: version,
            projectionFeatures: canBusType(data).map { ["can_bus": $0] }
        )
    }

    static let defaultExecutor: NiuKqiCloudExecutor = { spec in
        NiuKqiCloudJSON(value: try await NiuKqiCloud.execute(spec))
    }

    static func authenticatedGET(_ session: NiuKqiCloudSession,
                                 url: String,
                                 keepEnvelope: Bool = false,
                                 timeout: TimeInterval = 15,
                                 strictStatus: Bool = false,
                                 transport: @escaping NiuKqiCloudExecutor = NiuKqiCloud.defaultExecutor,
                                 now: @escaping @Sendable () -> Date = { Date() },
                                 leeway: TimeInterval = NiuKqiCloudAuth.refreshLeeway,
                                 hooks: NiuKqiCloudAuthHooks = .production) async throws -> [String: Any] {
        let base = NiuKqiCloudRequestSpec(
            method: "GET",
            url: url,
            token: nil,
            form: nil,
            keepEnvelope: keepEnvelope,
            timeout: timeout,
            strictStatus: strictStatus
        )
        let startedAt = now()
        var renewalAttempted = false
        var proactiveTransient = false
        if NiuKqiCloudAuth.needsProactiveRefresh(session, now: startedAt, leeway: leeway) {
            if session.hasRenewalMaterial {
                renewalAttempted = true
                let outcome = await NiuKqiCloudAuth.shared.renew(
                    session: session,
                    failedToken: nil,
                    transport: transport,
                    now: now,
                    leeway: leeway,
                    hooks: hooks
                )
                switch outcome {
                case .renewed:
                    break
                case .manualLoginRequired:
                    throw NiuKqiError.authRequired(NiuBLECL("小牛云登录已失效，请重新登录账号。"))
                case .transientFailure:
                    proactiveTransient = true
                    if session.isExpired(now: now()) {
                        throw NiuKqiError.message(NiuBLECL("暂时无法刷新小牛云登录，原凭据已保留。"))
                    }
                }
            } else if session.isExpired(now: now()) {
                hooks.manualLoginRequired(session)
                throw NiuKqiError.authRequired(NiuBLECL("小牛云登录已失效，请重新登录账号。"))
            }
        }
        let tokenUsed = session.token
        do {
            return try await transport(base.withToken(tokenUsed)).value
        } catch {
            if NiuKqiCloudAuth.isAuthLoss(error), !renewalAttempted,
               session.hasRenewalMaterial {
                let outcome = await NiuKqiCloudAuth.shared.renew(
                    session: session,
                    failedToken: tokenUsed,
                    transport: transport,
                    now: now,
                    leeway: leeway,
                    hooks: hooks
                )
                switch outcome {
                case .renewed:
                    do {
                        return try await transport(base.withToken(session.token)).value
                    } catch let retryError {
                        if NiuKqiCloudAuth.isAuthLoss(retryError) {
                            session.clearRenewalMaterial()
                            hooks.manualLoginRequired(session)
                            throw NiuKqiError.authRequired(NiuBLECL("小牛云登录已失效，请重新登录账号。"))
                        }
                        throw retryError
                    }
                case .transientFailure:
                    throw NiuKqiError.message(NiuBLECL("暂时无法刷新小牛云登录，原凭据已保留。"))
                case .manualLoginRequired:
                    throw NiuKqiError.authRequired(NiuBLECL("小牛云登录已失效，请重新登录账号。"))
                }
            }
            if NiuKqiCloudAuth.isAuthLoss(error) {
                if proactiveTransient {
                    throw NiuKqiError.message(NiuBLECL("暂时无法刷新小牛云登录，原凭据已保留。"))
                }
                if !renewalAttempted, !session.hasRenewalMaterial {
                    hooks.manualLoginRequired(session)
                    throw NiuKqiError.authRequired(NiuBLECL("小牛云登录已失效，请重新登录账号。"))
                }
                if renewalAttempted {
                    session.clearRenewalMaterial()
                    hooks.manualLoginRequired(session)
                    throw NiuKqiError.authRequired(NiuBLECL("小牛云登录已失效，请重新登录账号。"))
                }
            }
            throw error
        }
    }

    private static func request(method: String,
                                url: String,
                                token: String? = nil,
                                form: [String: String]? = nil,
                                keepEnvelope: Bool = false,
                                timeout: TimeInterval = 15,
                                strictStatus: Bool = false) async throws -> [String: Any] {
        try await execute(NiuKqiCloudRequestSpec(
            method: method,
            url: url,
            token: token,
            form: form,
            keepEnvelope: keepEnvelope,
            timeout: timeout,
            strictStatus: strictStatus
        ))
    }

    private static func execute(_ spec: NiuKqiCloudRequestSpec) async throws -> [String: Any] {
        guard let target = URL(string: spec.url), target.scheme?.lowercased() == "https",
              target.host != nil else {
            throw NiuKqiError.message(NiuBLECL("无效的云端地址"))
        }
        var request = URLRequest(url: target)
        request.httpMethod = spec.method
        request.timeoutInterval = spec.timeout
        request.setValue(Self.userAgent(forHost: target.host), forHTTPHeaderField: "User-Agent")
        request.setValue("1", forHTTPHeaderField: "X-No-Encrypt")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = spec.token { request.setValue(token, forHTTPHeaderField: "token") }
        if let form = spec.form {
            request.setValue("application/x-www-form-urlencoded; charset=UTF-8",
                             forHTTPHeaderField: "Content-Type")
            request.httpBody = form.map { encode($0.key) + "=" + encode($0.value) }
                .joined(separator: "&")
                .data(using: .utf8)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForResource = spec.timeout
        let session = URLSession(configuration: configuration, delegate: DirectRequest(),
                                 delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NiuKqiError.message(NiuBLECL("云端未返回 HTTP 响应"))
        }
        guard !(300...399).contains(http.statusCode) else {
            throw NiuKqiError.message(NiuBLECL("云端地址发生跳转，请检查区域或网络。"))
        }
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw NiuKqiError.response(
                NiuBLECL("服务器返回了非 JSON 内容（HTTP {1}）", [String(describing: (http.statusCode))]),
                httpStatus: http.statusCode, cloudStatus: nil
            )
        }
        let rawStatus = cloudNumber(json["status"])
        let cloudStatus = rawStatus.flatMap { Int(exactly: $0) }
        if spec.strictStatus {
            guard let status = rawStatus, status == 0 else {
                throw NiuKqiError.response(NiuBLECL("云端请求失败"),
                                           httpStatus: http.statusCode, cloudStatus: cloudStatus)
            }
        } else {
            let status = json["status"] as? Int ?? 0
            if status != 0 {
                throw NiuKqiError.response(NiuBLECL("云端请求失败"),
                                           httpStatus: http.statusCode, cloudStatus: cloudStatus)
            }
        }
        guard (200...299).contains(http.statusCode) else {
            throw NiuKqiError.response(NiuBLECL("云端请求失败"),
                                       httpStatus: http.statusCode, cloudStatus: cloudStatus)
        }
        if spec.keepEnvelope { return json }
        return json["data"] as? [String: Any] ?? [:]
    }

    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
    }
}

/// Pinned for a single NXT Hyper auxiliary scan. History is only a selection hint.
/// Neither a remembered pair nor user confirmation writes a Keychain binding.
struct NiuWheelPairingTarget: Equatable {
    let vehicle: String
    let preset: String

    init?(nxtHyper: Bool, accountVersion: Int, vehicle: String, preset: String) {
        guard nxtHyper, accountVersion == 20, !vehicle.isEmpty, !preset.isEmpty else { return nil }
        self.vehicle = vehicle
        self.preset = preset
    }

    func requiresCheck(measuredVersion: Int?) -> Bool { measuredVersion == 20 }

    func check(currentVehicle: String?, selected: String?, connected: String?,
               bound: String?, history: [String: String]) -> NiuWheelPairingEvent {
        guard currentVehicle == vehicle,
              selected == preset, connected == preset else { return .changed }
        if let bound { return bound == preset ? .bound : .conflict }
        if let previous = history[vehicle], previous != preset { return .conflict }
        if history.contains(where: { $0.key != vehicle && $0.value == preset }) { return .conflict }
        return history[vehicle] == preset ? .previousPair : .needsConfirmation
    }
}

struct NiuSavedVehicle: Codable, Equatable {
    let credential: NiuKqiCredentials
    let peer: UUID?
    func permits(_ id: UUID) -> Bool { peer == nil || peer == id }
}

/// Captures the saved vehicle identity and vault revision before an async refresh.
struct NiuKqiCredentialRefreshTarget: Equatable, Sendable {
    let normalizedMac: String
    let revision: UInt64
}

enum NiuKqiCredentialUpdateOutcome: Equatable, Sendable {
    case updated
    case missing
    case vehicleChanged
    case mismatchedVehicle
    case invalidCredential
    case writeFailed
}

enum NiuKqiCredentialBindOutcome: Equatable, Sendable {
    case bound
    case alreadyBound
    case failed(NiuVehicleAuthorizationLocalFailure)
}

/// Atomic read of the saved vehicle, Keychain status and in-memory vault revision.
struct NiuKqiCredentialSnapshot: Equatable {
    let vehicle: NiuSavedVehicle?
    let status: OSStatus
    let revision: UInt64
}

/// A single credential, isolated from account passwords, cloud tokens and session keys.
final class NiuKqiCredentialVault: @unchecked Sendable {
    static let shared = NiuKqiCredentialVault()
    private let lock = NSLock()
    private var revision: UInt64 = 0
    private let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "CarWithin") + ".niu.vehicle.v1",
        kSecAttrAccount as String: "active",
        kSecAttrSynchronizable as String: false
    ]
    private init() {}

    private func read() -> (NiuSavedVehicle?, OSStatus) {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var object: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &object)
        guard status == errSecSuccess else { return (nil, status) }
        guard let data = object as? Data,
              let saved = try? JSONDecoder().decode(NiuSavedVehicle.self, from: data),
              saved.credential.validForStorage else { return (nil, errSecDecode) }
        return (saved, status)
    }

    private func write(_ record: NiuSavedVehicle) -> Bool {
        guard record.credential.validForStorage, let data = try? JSONEncoder().encode(record) else { return false }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status != errSecItemNotFound { return status == errSecSuccess }
        return SecItemAdd(query.merging(attributes) { _, b in b } as CFDictionary, nil) == errSecSuccess
    }

    func store(_ value: NiuKqiCredentials, switchingFrom target: NiuKqiCredentialRefreshTarget? = nil) -> Bool {
        lock.lock()
        let previous = read().0
        if let target {
            guard revision == target.revision, previous?.credential.normalizedMac == target.normalizedMac,
                  value.normalizedMac != target.normalizedMac else {
                lock.unlock()
                return false
            }
        }
        let peer = previous?.credential.normalizedMac == value.normalizedMac ? previous?.peer : nil
        let saved = write(NiuSavedVehicle(credential: value, peer: peer))
        if saved { revision &+= 1 }
        let identity = saved ? Self.socIdentityDigest(for: value) : nil
        lock.unlock()
        if saved && target != nil {
            NiuKqiCloudKeepLogin.setAutoReloginEnabled(false)
        }
        if let identity {
            NiuKqiCloudMemorySession.clear(savedCredentialIdentity: identity)
        }
        return saved
    }

    func bind(_ id: UUID, matching value: NiuKqiCredentials) -> NiuKqiCredentialBindOutcome {
        lock.lock(); defer { lock.unlock() }
        guard let saved = read().0 else { return .failed(.savedCredentialUnavailable) }
        guard saved.credential == value else { return .failed(.credentialMismatch) }
        guard saved.permits(id) else { return .failed(.peerMismatch) }
        if saved.peer != nil { return .alreadyBound }
        let savedBinding = write(NiuSavedVehicle(credential: value, peer: id))
        if savedBinding { revision &+= 1 }
        return savedBinding ? .bound : .failed(.bindingSaveFailed)
    }

    /// Replaces only the currently saved vehicle, preserving its peer binding.
    /// Mismatched MACs, stale revisions and invalid/partial cloud data are denied
    /// before the existing keychain record is touched.
    func updateSameVehicle(_ refreshed: NiuKqiCredentials,
                           target: NiuKqiCredentialRefreshTarget, preserveLogin: Bool = false) -> NiuKqiCredentialUpdateOutcome {
        lock.lock()
        guard let previous = read().0 else {
            lock.unlock()
            return .missing
        }
        guard revision == target.revision,
              previous.credential.normalizedMac == target.normalizedMac else {
            lock.unlock()
            return .vehicleChanged
        }
        guard NiuKqiCredentialUpdate.sameVehicle(previous.credential, refreshed) else {
            lock.unlock()
            return .mismatchedVehicle
        }
        guard let merged = NiuKqiCredentialUpdate.merged(existing: previous.credential,
                                                         refreshed: refreshed),
              merged.validForStorage else {
            lock.unlock()
            return .invalidCredential
        }
        let saved = write(NiuSavedVehicle(credential: merged, peer: previous.peer))
        if saved { revision &+= 1 }
        lock.unlock()
        if saved && !preserveLogin { NiuKqiCloudMemorySession.clear() }
        return saved ? .updated : .writeFailed
    }

    func refreshTarget() -> NiuKqiCredentialRefreshTarget? {
        lock.lock(); defer { lock.unlock() }
        guard let saved = read().0, saved.credential.validForStorage else { return nil }
        return NiuKqiCredentialRefreshTarget(normalizedMac: saved.credential.normalizedMac,
                                             revision: revision)
    }

    func clear() -> Bool {
        lock.lock()
        let result = SecItemDelete(query as CFDictionary)
        let ok = result == errSecSuccess || result == errSecItemNotFound
        if ok { revision &+= 1 }
        lock.unlock()
        if ok {
            NiuKqiCloudKeepLogin.setAutoReloginEnabled(false)
            NiuKqiCloudMemorySession.clear(savedCredentialIdentity: nil)
        }
        return ok
    }

    // An unbound ticket may authorize a first connection but must never send a photo.
    // Use one keychain snapshot for both the device binding and the current feature flags.
    func boundPhotoVehicle() -> NiuSavedVehicle? {
        lock.lock(); defer { lock.unlock() }
        return read().0
    }

    /// Used only for the initial or revalidated full photo check, never per frame.
    func credentialSnapshot() -> NiuKqiCredentialSnapshot {
        lock.lock(); defer { lock.unlock() }
        let result = read()
        return NiuKqiCredentialSnapshot(vehicle: result.0, status: result.1, revision: revision)
    }

    /// In-memory revision only; performs no Keychain access.
    func validationRevision() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return revision
    }

    func current(for id: UUID) -> NiuKqiCredentials? {
        lock.lock(); defer { lock.unlock() }
        guard let saved = read().0, saved.permits(id) else { return nil }
        return saved.credential
    }

    func savedCloudSOCIdentity() -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let saved = read().0 else { return nil }
        return Self.socIdentityDigest(for: saved.credential)
    }

    private static func socIdentityDigest(for credentials: NiuKqiCredentials) -> String {
        let digest = SHA256.hash(data: Data("carkit.niu.dash.cloud-soc.v1:\(credentials.normalizedMac)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // Read the visible label and capabilities together, without exposing BLE secrets to the UI.
    struct ProjectionSummary: Equatable {
        let vehicleDigest: String
        let label: String
        let panel: String?
        let flags: [String: Bool]
        let bleName: String?
        let boundPeerDigest: String?
        let protocolVersion: Int
    }

    /// Same opaque digest used by `NiuLocalDashboardProfile.hashIdentifier`, kept
    /// local so this file stays independent of UI/settings helpers. Only a record
    /// actually bound to one peer yields a digest; an unbound `permits` wildcard
    /// never counts as a match.
    private func digest(for id: UUID) -> String {
        let normalized = id.uuidString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value = SHA256.hash(data: Data("carkit.niu.local-dashboard.v1:\(normalized)".utf8))
        return value.map { String(format: "%02x", $0) }.joined()
    }

    private func summary(for saved: NiuSavedVehicle) -> ProjectionSummary {
        let value = saved.credential
        return ProjectionSummary(vehicleDigest: Self.socIdentityDigest(for: value),
                                 label: value.vehicleLabel ?? value.bleName ?? value.maskedMac,
                                 panel: value.panelSize,
                                 flags: value.projectionFeatures ?? [:],
                                 bleName: value.bleName,
                                 boundPeerDigest: saved.peer.map { digest(for: $0) },
                                 protocolVersion: value.protocolVersion)
    }

    func projectionSummary() -> ProjectionSummary? {
        lock.lock(); defer { lock.unlock() }
        guard let saved = read().0 else { return nil }
        return summary(for: saved)
    }

    func boundPeerDigest() -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let saved = read().0, let peer = saved.peer else { return nil }
        return digest(for: peer)
    }

    func isExactBound(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return read().0?.peer == id
    }

    func selectedVehicle() -> String? { projectionSummary()?.label }

    func describe() -> String {
        lock.lock(); defer { lock.unlock() }
        let (record, status) = read()
        guard let credentials = record?.credential else {
            return status == errSecItemNotFound ? NiuBLECL("未载入车辆凭据") : NiuBLECL("无法读取钥匙串，请解锁或重新导入")
        }
        return NiuBLECL("已保存 {1} · {2} · 协议 {3}", [String(describing: (credentials.vehicleLabel ?? credentials.bleName ?? NiuBLECL("车辆"))), String(describing: (credentials.maskedMac)), String(describing: (credentials.protocolVersion))])
    }
}

// MARK: - NIU business instructions

enum NiuInstructionCategory: String, CaseIterable {
    case lease = "租赁"
    case v35s = "V35S"
    case v35lte = "V35LTE"
    case control = "中控"
    case hid = "HID"
    case multimedia = "多媒体"
    case ancs = "ANCS"
    case key = "钥匙"
}

/// NIU business instruction identifiers.
/// The wire payload (random, two timestamps, code) is not implemented here.
enum NiuInstruction: UInt32, CaseIterable {
    case leaseOn = 0x00000001
    case leaseOff = 0x00000002
    case leaseSeat = 0x00000003

    case v35sStart = 0x00000004
    case v35sOff = 0x00000005
    case v35sArm = 0x00000006
    case v35sDisarm = 0x00000007
    case v35sAlarm = 0x00000008
    case v35sFind = 0x00000009

    case v35lteUnlock = 0x0000000A
    case v35lteLock = 0x0000000B

    case powerToggle = 0x0000000C
    case remoteDoubleClick = 0x0000000D
    case hidPair = 0x0000000E
    case hidBindTrigger = 0x00000E01
    case hidStatus = 0x0000000F
    case hidUnbind = 0x00000010
    case hidBindResult = 0x00000011
    case hidMultiBindResult = 0x00000012
    case hidBindList = 0x00000017
    case hidCalibrationStart = 0x0000001C
    case hidCalibrationResult = 0x0000001D

    case multimediaPair = 0x00000013
    case multimediaBindResult = 0x00000014
    case multimediaUnbind = 0x00000015
    case multimediaStatus = 0x00000016
    case multimediaBindList = 0x00000018

    case ancsAppIDDownload = 0x0000001F
    case ancsAppIDList = 0x00000022

    case pairKey1 = 0x00000D01
    case pairKey2 = 0x00000D02

    var title: String {
        switch self {
        case .leaseOn: return NiuBLECL("租赁开机")
        case .leaseOff: return NiuBLECL("租赁关机")
        case .leaseSeat: return NiuBLECL("租赁开坐垫")
        case .v35sStart: return NiuBLECL("V35S 一键启动")
        case .v35sOff: return NiuBLECL("V35S 关机")
        case .v35sArm: return NiuBLECL("V35S 设防")
        case .v35sDisarm: return NiuBLECL("V35S 解除")
        case .v35sAlarm: return NiuBLECL("V35S 报警")
        case .v35sFind: return NiuBLECL("V35S 寻车")
        case .v35lteUnlock: return NiuBLECL("V35LTE 感应开锁")
        case .v35lteLock: return NiuBLECL("V35LTE 关锁")
        case .powerToggle: return NiuBLECL("开关电门、遥控器单击启动键")
        case .remoteDoubleClick: return NiuBLECL("遥控器双击")
        case .hidPair: return NiuBLECL("开启 HID 配对 / 遥控器长按 2S")
        case .hidBindTrigger: return NiuBLECL("触发 HID 绑定")
        case .hidStatus: return NiuBLECL("获取当前 HID 状态")
        case .hidUnbind: return NiuBLECL("取消 HID 绑定")
        case .hidBindResult: return NiuBLECL("HID 绑定结果通知")
        case .hidMultiBindResult: return NiuBLECL("多设备 HID 绑定结果通知")
        case .hidBindList: return NiuBLECL("查询所有 HID 绑定信息")
        case .hidCalibrationStart: return NiuBLECL("开始 HID 距离校准")
        case .hidCalibrationResult: return NiuBLECL("HID 距离校准结果查询")
        case .multimediaPair: return NiuBLECL("多媒体配对")
        case .multimediaBindResult: return NiuBLECL("多媒体绑定结果通知")
        case .multimediaUnbind: return NiuBLECL("取消指定设备多媒体绑定")
        case .multimediaStatus: return NiuBLECL("获取当前多媒体状态")
        case .multimediaBindList: return NiuBLECL("查询所有多媒体绑定信息")
        case .ancsAppIDDownload: return NiuBLECL("下发 ANCS AppID 列表（多帧）")
        case .ancsAppIDList: return NiuBLECL("获取 ANCS AppID 列表")
        case .pairKey1: return NiuBLECL("配对钥匙 1")
        case .pairKey2: return NiuBLECL("配对钥匙 2")
        }
    }

    var category: NiuInstructionCategory {
        switch self {
        case .leaseOn, .leaseOff, .leaseSeat: return .lease
        case .v35sStart, .v35sOff, .v35sArm, .v35sDisarm, .v35sAlarm, .v35sFind: return .v35s
        case .v35lteUnlock, .v35lteLock: return .v35lte
        case .powerToggle, .remoteDoubleClick: return .control
        case .hidPair, .hidBindTrigger, .hidStatus, .hidUnbind, .hidBindResult,
             .hidMultiBindResult, .hidBindList, .hidCalibrationStart, .hidCalibrationResult:
            return .hid
        case .multimediaPair, .multimediaBindResult, .multimediaUnbind,
             .multimediaStatus, .multimediaBindList:
            return .multimedia
        case .ancsAppIDDownload, .ancsAppIDList: return .ancs
        case .pairKey1, .pairKey2: return .key
        }
    }

    var hexID: String { String(format: "0x%08X", rawValue) }
}

// MARK: - dbcmd2 field codes

/// Application-layer field codes for `dbcmd2` reads/writes.
///
/// The same logical field uses different wire codes per BLE protocol version,
/// so callers must pass the negotiated version instead of hard-coding a
/// constant. V2 maps projectionInfo/dbCommand/appCommand to 0x56/0x52/0x7F;
/// V1 maps them to 0x2F/0x70/0x38.
enum NiuDbField: String, CaseIterable {
    case projectionInfo
    case dbCommand
    case appCommand

    var title: String {
        switch self {
        case .projectionInfo: return NiuBLECL("投屏信息")
        case .dbCommand: return NiuBLECL("仪表命令")
        case .appCommand: return NiuBLECL("车端 App 命令")
        }
    }

    /// Wire code for the negotiated protocol version.
    ///
    /// `protocolVersion >= 20` means V2/V21 and uses the V2 codes; V1 (`10`)
    /// and anything older use the V1 codes.
    func code(protocolVersion: Int) -> UInt32 {
        let isV2 = protocolVersion >= 20
        switch self {
        case .projectionInfo: return isV2 ? 0x56 : 0x2F
        case .dbCommand: return isV2 ? 0x52 : 0x70
        case .appCommand: return isV2 ? 0x7F : 0x38
        }
    }

    func describe(protocolVersion: Int) -> String {
        let table = protocolVersion >= 20 ? "V2" : "V1"
        return String(format: "%@ · %@ · 0x%02X", title, table,
                      code(protocolVersion: protocolVersion))
    }
}

// MARK: - Instruction request payload wire layout

/// Instruction request payload layout.
///
/// The 16-byte payload is four big-endian UInt32 values: random value, now,
/// now - 5s, and instruction id. Frame family is header(2) index(1) payload(16)
/// checksum(1).
struct NiuInstructionFrame: Equatable {
    /// Current dashboards use `01 22 00`; callers may pass another 3-byte header.
    static let defaultHeader: [UInt8] = [0x01, 0x22, 0x00]

    let id: UInt32
    let random: UInt32
    let nowSeconds: UInt32

    var payload: Data {
        var data = Data()
        Self.appendBE(&data, random)
        Self.appendBE(&data, nowSeconds)
        Self.appendBE(&data, nowSeconds >= 5 ? nowSeconds - 5 : 0)
        Self.appendBE(&data, id)
        return data
    }

    func encoded(header: [UInt8] = NiuInstructionFrame.defaultHeader) -> Data {
        var body = Data(header.count == 3 ? header : Self.defaultHeader)
        body.append(payload)
        var sum: UInt8 = 0
        for byte in body { sum = sum &+ byte }
        body.append(sum)
        return body
    }

    static func create(id: UInt32, now: UInt32 = UInt32(Date().timeIntervalSince1970)) -> NiuInstructionFrame {
        NiuInstructionFrame(id: id, random: UInt32.random(in: 0...UInt32.max), nowSeconds: now)
    }

    static func isAck(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return data[0] == 0x01 && (data[1] == 0xA2 || data[1] == 0x82)
    }

    static func isError(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return data[0] == 0x01 && (data[1] == 0xE2 || data[1] == 0xC2)
    }

    private static func appendBE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}

// MARK: - V2 communication frame (A5 5A)

/// V2 communication frame (`A5 5A` container).
///
/// Layout:
///
///     A5 5A | len (u16 LE) | command | 01 05 | payload | 96
///     len = payload.count + 3
///
/// `command` is the `dbcmd2` field code (`0x56` for projection info on V2).
/// The real payload is a 32-byte value derived from the authenticated
/// `hexKey`; until that derivation is implemented this type only encodes the
/// container, and callers must supply the payload explicitly.
struct NiuV2Frame {
    let command: UInt8
    let payload: Data

    func encoded() -> Data {
        var body = Data(capacity: payload.count + 8)
        body.append(0xA5)
        body.append(0x5A)
        let length = UInt16(payload.count + 3)
        body.append(UInt8(length & 0xFF))
        body.append(UInt8((length >> 8) & 0xFF))
        body.append(command)
        body.append(0x01)
        body.append(0x05)
        body.append(payload)
        body.append(0x96)
        return body
    }

    static func isAck(_ data: Data) -> Bool {
        data.count >= 5 && data[0] == 0xA5 && data[1] == 0x5A
    }
}

enum NiuInstructionResult: Equatable {
    case acknowledged
    case rejected
    case failed(String)
}

/// Local evidence is deliberately not an input to the authorization decision.
enum NiuPhotoCapability {
    static let unsupported = NiuBLECL("当前车辆明确不支持蓝牙图片导航，未开启图片通道。")
    static let changed = NiuBLECL("车辆授权失效或绑定已变化，未发送图片。")
    static let replaced = NiuBLECL("车辆票据已更换，请重新连接并授权。")
    static let protocolMismatch = NiuBLECL("车辆票据与仪表协议不匹配，未发送图片。")
    static let unconfirmed = NiuBLECL("车辆票据与仪表协议不同，蓝牙图片导航能力未知，未发送图片。")
    static let missingSessionKey = NiuBLECL("车辆票据为 v21、仪表为 v20，缺少可用的蓝牙会话密钥，未发送图片。")
    static let busy = NiuBLECL("蓝牙图片通道已占用，请等待上一张图片结束。")

    static func refusal(vehicle: NiuSavedVehicle?, authorized: NiuKqiCredentials,
                        binding: NiuLiveVehicleConnectionContext,
                        hasV20SessionKey: Bool = false) -> String? {
        guard let vehicle, vehicle.peer == binding.peerIdentifier,
              binding.connectionGeneration > 0, [10, 20, 21].contains(binding.protocolVersion),
              vehicle.credential.normalizedMac == authorized.normalizedMac else { return changed }
        let supported = vehicle.credential.projectionFeatures?["bluetooth_pic_navigation"]
        if supported == false { return unsupported }
        guard vehicle.credential == authorized else { return replaced }
        if authorized.protocolVersion == binding.protocolVersion { return nil }
        // Keep the original grant and ticket. Only the photo transport follows GATT.
        guard supported == true else { return unconfirmed }
        if authorized.protocolVersion == 20, binding.protocolVersion == 21 { return nil }
        if authorized.protocolVersion == 21, binding.protocolVersion == 20 {
            return hasV20SessionKey ? nil : missingSessionKey
        }
        return protocolMismatch
    }

    static func diagnostic(ticket: NiuKqiCredentials, binding: NiuLiveVehicleConnectionContext,
                           refusal: String?) -> String {
        let support = ticket.projectionFeatures?["bluetooth_pic_navigation"].map { $0 ? "支持" : "不支持" } ?? "未知"
        let decision: String
        if let refusal {
            decision = refusal
        } else if ticket.protocolVersion == binding.protocolVersion {
            decision = "协议一致"
        } else {
            decision = ticket.protocolVersion == 21 && binding.protocolVersion == 20
                ? "按实连 v20 兼容传图"
                : "按实连 v21 兼容传图"
        }
        return "蓝牙图片 · 票据 v\(ticket.protocolVersion) · GATT v\(binding.protocolVersion) · 图片导航 \(support) · \(decision)"
    }

    static func receiptKey(vehicle: String, binding: NiuLiveVehicleConnectionContext) -> String {
        let value = "photo.v1|\(vehicle)|\(binding.peerIdentifier.uuidString)|\(binding.protocolVersion)"
        return "niu.photo.receipt." + SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func recent(_ timestamp: TimeInterval, now: TimeInterval) -> Bool {
        timestamp > 0 && timestamp <= now && now - timestamp < 30 * 86400
    }

    static func failure(_ error: NiuBLEProjectionError) -> String {
        switch error {
        case .busy: return busy
        case .acknowledgementTimeout: return NiuBLECL("仪表图片回执超时")
        case .sessionNotBound, .sessionMismatch: return changed
        case .notConnected, .disconnected: return NiuBLECL("蓝牙连接已断开")
        default: return error.description
        }
    }
}

/// Nonsecret, memory-only proof that an authorized continuous photo stream
/// already passed the full eligibility check for one exact connection context.
struct NiuPhotoLiveValidationStamp: Equatable, Sendable {
    let livePhotoID: UUID
    let peerIdentifier: UUID
    let connectionGeneration: UInt64
    let protocolVersion: Int
    let vaultRevision: UInt64
}

/// Reuses a successful full validation only for the same active continuous
/// stream while the vault revision is unchanged. Single-image sends, missing
/// or changed records, stopped streams and new grants still validate normally.
struct NiuPhotoLiveContinuityGate {
    private(set) var stamp: NiuPhotoLiveValidationStamp? = nil
    private var lastProtectedDataAvailable: Bool? = nil

    mutating func invalidate() { stamp = nil }

    /// Read-only proof check for version-mismatch guards on an active stream.
    mutating func hasReusableStamp(livePhotoID: UUID?,
                                   binding: NiuLiveVehicleConnectionContext,
                                   protectedDataAvailable: Bool,
                                   currentRevision: () -> UInt64) -> Bool {
        if lastProtectedDataAvailable == false, protectedDataAvailable { stamp = nil }
        lastProtectedDataAvailable = protectedDataAvailable
        guard let livePhotoID, let stamp else { return false }
        let revision = currentRevision()
        return stamp.livePhotoID == livePhotoID &&
            stamp.peerIdentifier == binding.peerIdentifier &&
            stamp.connectionGeneration == binding.connectionGeneration &&
            stamp.protocolVersion == binding.protocolVersion &&
            stamp.vaultRevision == revision
    }

    mutating func refusal(livePhotoID: UUID?,
                          singleFrame: Bool,
                          binding: NiuLiveVehicleConnectionContext,
                          protectedDataAvailable: Bool,
                          authorized: NiuKqiCredentials,
                          hasV20SessionKey: Bool,
                          currentRevision: () -> UInt64,
                          loadSnapshot: () -> NiuKqiCredentialSnapshot) -> String? {
        // Returning from locked/protected-data-unavailable always revalidates.
        if lastProtectedDataAvailable == false, protectedDataAvailable { stamp = nil }
        lastProtectedDataAvailable = protectedDataAvailable
        let continuous = !singleFrame && livePhotoID != nil
        let revision = currentRevision()
        if continuous, let livePhotoID, let stamp,
           stamp.livePhotoID == livePhotoID,
           stamp.peerIdentifier == binding.peerIdentifier,
           stamp.connectionGeneration == binding.connectionGeneration,
           stamp.protocolVersion == binding.protocolVersion,
           stamp.vaultRevision == revision {
            return nil
        }
        // No matching verified stamp: only readable credentials may grant.
        guard protectedDataAvailable else {
            stamp = nil
            return NiuPhotoCapability.changed
        }
        let snapshot = loadSnapshot()
        guard snapshot.status == errSecSuccess else {
            stamp = nil
            return NiuPhotoCapability.changed
        }
        let refusal = NiuPhotoCapability.refusal(vehicle: snapshot.vehicle,
                                                 authorized: authorized,
                                                 binding: binding,
                                                 hasV20SessionKey: hasV20SessionKey)
        guard refusal == nil else {
            stamp = nil
            return refusal
        }
        if continuous, let livePhotoID {
            stamp = NiuPhotoLiveValidationStamp(livePhotoID: livePhotoID,
                                                peerIdentifier: binding.peerIdentifier,
                                                connectionGeneration: binding.connectionGeneration,
                                                protocolVersion: binding.protocolVersion,
                                                vaultRevision: snapshot.revision)
        } else {
            stamp = nil
        }
        return nil
    }
}

/// Supported iOS BLE-controlled Wi-Fi routes that may reuse one in-memory
/// validated grant. Other routes keep the original per-check validation.
enum NiuHotspotGrantRoute: String, Equatable, Sendable {
    case compatibleWiFi
    case phoneHotspot
}

/// Nonsecret, memory-only proof for one exact hotspot adapter, provider
/// binding, selected route and vault revision. No key or credential is stored.
struct NiuHotspotGrantStamp: Equatable, Sendable {
    let adapterID: UUID
    let peerIdentifier: UUID
    let connectionGeneration: UInt64
    let protocolVersion: Int
    let route: NiuHotspotGrantRoute
    let vaultRevision: UInt64
}

/// Reuses a verified hotspot grant for repeated status checks on the same live
/// connection. `freshValidation` is reserved for sensitive setup and credential
/// writes and always requires an unlocked atomic read from the vault.
struct NiuHotspotGrantGate {
    private(set) var stamp: NiuHotspotGrantStamp? = nil
    private var lastProtectedDataAvailable: Bool? = nil

    mutating func invalidate() { stamp = nil }

    mutating func authorized(adapterID: UUID,
                             binding: NiuLiveVehicleConnectionContext,
                             route: NiuHotspotGrantRoute?,
                             protectedDataAvailable: Bool,
                             authorized: NiuKqiCredentials,
                             hasSessionKey: Bool,
                             authorizedGeneration: UInt64?,
                             freshValidation: Bool = false,
                             currentRevision: () -> UInt64,
                             loadSnapshot: () -> NiuKqiCredentialSnapshot) -> Bool {
        // Returning from locked/protected-data-unavailable always revalidates.
        if lastProtectedDataAvailable == false, protectedDataAvailable { stamp = nil }
        lastProtectedDataAvailable = protectedDataAvailable
        guard hasSessionKey,
              binding.connectionGeneration > 0,
              authorizedGeneration == binding.connectionGeneration,
              let route else {
            stamp = nil
            return false
        }
        let revision = currentRevision()
        if !freshValidation, let stamp,
           stamp.adapterID == adapterID,
           stamp.peerIdentifier == binding.peerIdentifier,
           stamp.connectionGeneration == binding.connectionGeneration,
           stamp.protocolVersion == binding.protocolVersion,
           stamp.route == route,
           stamp.vaultRevision == revision {
            return true
        }
        // No matching stamp or a sensitive fresh check: only readable state may grant.
        guard protectedDataAvailable else {
            stamp = nil
            return false
        }
        let snapshot = loadSnapshot()
        guard snapshot.status == errSecSuccess,
              let vehicle = snapshot.vehicle,
              vehicle.peer == binding.peerIdentifier,
              vehicle.credential == authorized else {
            stamp = nil
            return false
        }
        stamp = NiuHotspotGrantStamp(adapterID: adapterID,
                                     peerIdentifier: binding.peerIdentifier,
                                     connectionGeneration: binding.connectionGeneration,
                                     protocolVersion: binding.protocolVersion,
                                     route: route,
                                     vaultRevision: snapshot.revision)
        return true
    }
}

/// A photo channel exists only for the granted connection. No vehicle commands
/// are issued when the channel is attached.
final class NiuWindPhotoChannel: NiuBLEAuthorizedNavigationModule,
    NiuBLEAuthorizedNavigationModuleCleanup, NiuBLEAuthorizedNavigationChecksumSource,
    NiuBLEAuthorizedNavigationV21Module {
    let peerUUID: UUID
    let connectionGeneration: UInt64
    let protocolVersion: Int
    let mtu: Int
    let canBus: Bool?
    let fileChecksumPolicy: NiuBLEFileChecksumPolicy? =
        NiuBLEFileChecksumPolicy(versionTableV3: true, versionTableV4: false)
    var targetID: Int { fileChecksumPolicy!.target }
    private var key: String?
    private var active = true
    var isReady: Bool { active && (protocolVersion == 21 || key != nil) }
    /// v2.1 navigation control uses the plain frame codec and the strict two
    /// confirmations; the legacy AES session block is never reused for it.
    var supportsV21NavigationControl: Bool { protocolVersion == 21 }

    // This channel uses the negotiated ATT MTU directly, without SDK task overhead.
    static func payloadLimit(mtu: Int, observed: Int, userLimit: Int, protocolVersion: Int = 20) -> Int {
        guard (23...517).contains(mtu), observed >= 0, userLimit >= 0,
              [10, 20, 21].contains(protocolVersion) else { return 0 }
        let budget = NiuBLEProjectionFraming.payloadBudget(mtu: mtu, protocolVersion: protocolVersion)
        let overhead = protocolVersion >= 21 ? 15 : 8
        let observedBudget = observed > 0 ? max(0, observed - overhead) : budget
        return min(budget, observedBudget, userLimit > 0 ? userLimit : budget)
    }

    static func isValidSessionKey(_ key: String?) -> Bool {
        guard let key else { return false }
        return (key.utf8.count == 16 || (key.count == 32 && key.allSatisfy { $0.isASCII && $0.isHexDigit }))
            && (try? NiuKqiCrypto.keyData(key).count) == 16
    }

    init?(context: NiuLiveVehicleConnectionContext, mtu: Int, key: String, canBus: Bool? = nil) {
        guard [10, 20, 21].contains(context.protocolVersion), context.connectionGeneration > 0,
              (23...517).contains(mtu) else { return nil }
        let storedKey: String?
        if context.protocolVersion == 21 {
            // v2.1 frames/ACKs are not encrypted with the v20 session block;
            // an empty or legacy key is deliberately ignored.
            storedKey = nil
        } else {
            guard Self.isValidSessionKey(key) else { return nil }
            storedKey = key
        }
        peerUUID = context.peerIdentifier
        connectionGeneration = context.connectionGeneration
        protocolVersion = context.protocolVersion
        self.mtu = mtu
        self.canBus = canBus
        self.key = storedKey
        if protocolVersion != 20 { navigationPreparation = .unknown }
    }

    private func transform(_ data: Data, decrypt: Bool) throws -> Data? {
        guard protocolVersion != 21, let key, data.count == 16 else { return nil }
        let result = try NiuKqiCrypto.aes(NiuKqiCrypto.bytesToHex(Array(data)), key: key, decrypt: decrypt)
        return Data(NiuKqiCrypto.hexToBytes(result))
    }
    func protectNavigationControlPayload(_ payload: Data) throws -> Data? {
        guard protocolVersion != 21 else { return nil }
        return try transform(payload, decrypt: false)
    }
    func unprotectNavigationControlReplyPayload(_ protected: Data) throws -> Data? {
        guard protocolVersion != 21 else { return nil }
        return try transform(protected, decrypt: true)
    }
    // The initial write and status read are scoped to one authorized V20 connection.
    private enum Preparation: UInt8 {
        case enter = 0x22, status = 0x21
        var label: String { self == .enter ? NiuBLECL("进入图片导航") : NiuBLECL("读取导航状态") }
    }
    var writePreparation: ((Data, @escaping (Bool) -> Void) -> Void)?
    private var pending: Preparation?
    private var written = false
    private var replied = false
    private(set) var navigationPreparation: NiuPhotoPreparation = .required
    private(set) var preparationMessage: String?

    // MARK: Protocol 2.1 optional navigation entry/exit lifecycle

    enum V21PreparationResult {
        case ready
        case pending(String)
        case failed(String)
    }

    private enum V21State {
        case idle, entering, entered, manual, failed, stopping, stopped
    }

    private(set) var v21AutoNavigationEnabled = false
    private var v21State: V21State = .idle
    private var v21EntrySubmitted = false
    private var v21EntryWritten = false
    private var v21EntryPendingReply: NiuBLEPhotoNavigationEntryReply?
    private var v21EntryDeadline: TimeInterval?
    private var v21EntryReader = NiuBLEPhotoNavigationReplyReader()
    private var v21ExitWritten = false
    private var v21ExitPendingReply: NiuBLEPhotoNavigationEntryReply?
    private var v21ExitDeadline: TimeInterval?
    private var v21ExitReader = NiuBLEPhotoNavigationReplyReader()
    private var v21ExitTimedOut = false
    private var v21Token: UInt64 = 0
    private var timedOutV21Entry = false
    private var lateV21EntryReplyLogged = false
    private var lateV21ExitReplyLogged = false
    private var v21FailureMessage: String?
    private(set) var photoNavigationHint: String?
    var onV21Event: ((String) -> Void)?
    var cancelPreparationWrite: (() -> Void)?
    /// Injectable clock for deterministic local smoke tests; production uses systemUptime.
    var v21Clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    var isV21PhotoNavigationEntryConfirmed: Bool {
        protocolVersion == 21 && v21AutoNavigationEnabled && v21State == .entered
    }

    func setV21AutoNavigationEnabled(_ enabled: Bool) {
        guard protocolVersion == 21 else {
            v21AutoNavigationEnabled = false
            return
        }
        guard v21AutoNavigationEnabled != enabled else { return }
        if !enabled {
            cancelV21PreparationIfPending()
            v21Token &+= 1
            v21State = .idle
            v21EntrySubmitted = false
            v21EntryWritten = false
            v21EntryPendingReply = nil
            v21EntryDeadline = nil
            v21EntryReader.reset()
            v21ExitWritten = false
            v21ExitPendingReply = nil
            v21ExitDeadline = nil
            v21ExitReader.reset()
            photoNavigationHint = nil
        }
        v21AutoNavigationEnabled = enabled
    }

    private func emitV21(_ message: String) {
        onV21Event?(message)
    }

    func advanceV21Preparation() -> V21PreparationResult {
        guard protocolVersion == 21, v21AutoNavigationEnabled, isReady else { return .ready }
        switch v21State {
        case .entering:
            if let deadline = v21EntryDeadline, v21Clock() >= deadline {
                v21State = .manual
                timedOutV21Entry = true
                lateV21EntryReplyLogged = false
                v21EntryPendingReply = nil
                photoNavigationHint = NiuBLECL("导航入场未收到仪表回执，已回退手动入场，请确认仪表已进入图片导航。")
                emitV21("导航入场 · 未收到仪表业务回执（\(Int(NiuBLEPhotoNavigationEntryFrame.entryReplyTimeout * 1000)) ms），已回退手动入场传图，不再重试")
                return .ready
            }
            return .pending(NiuBLECL("导航入场 · 等待仪表确认"))
        case .entered, .manual:
            return .ready
        case .failed:
            return .failed(v21FailureMessage ?? NiuBLECL("导航入场失败，请重新连接"))
        case .idle:
            return startV21Entry()
        case .stopped:
            v21State = .idle
            return startV21Entry()
        case .stopping:
            if v21ExitWritten, let deadline = v21ExitDeadline, v21Clock() >= deadline {
                expireV21ExitIfNeeded()
                if v21State == .stopped {
                    v21State = .idle
                    return startV21Entry()
                }
            }
            return .pending(NiuBLECL("导航退出 · 等待仪表确认"))
        }
    }

    private func startV21Entry() -> V21PreparationResult {
        guard let bus = canBus else {
            v21State = .manual
            photoNavigationHint = NiuBLEPhotoNavigationEntryFrame.unknownBusHint
            emitV21("导航入场 · " + NiuBLEPhotoNavigationEntryFrame.unknownBusHint)
            return .ready
        }
        guard let writePreparation else {
            v21State = .failed
            v21FailureMessage = NiuBLECL("导航入场写入不可用，请重新连接")
            return .failed(v21FailureMessage ?? NiuBLECL("导航入场写入不可用，请重新连接"))
        }
        v21Token &+= 1
        let token = v21Token
        v21State = .entering
        v21EntrySubmitted = true
        v21EntryWritten = false
        v21EntryPendingReply = nil
        v21EntryDeadline = nil
        v21EntryReader.reset()
        timedOutV21Entry = false
        lateV21EntryReplyLogged = false
        photoNavigationHint = nil
        emitV21("导航入场 · 总线 \(NiuBLEPhotoNavigationEntryFrame.busLabel(bus)) · 等待写入和仪表确认")
        let frame = NiuBLEPhotoNavigationEntryFrame.frame(canBus: bus, action: .start)
        writePreparation(frame) { [weak self] success in
            guard let self, self.v21Token == token, self.v21State == .entering, self.isReady else { return }
            if !success {
                self.v21EntryPendingReply = nil
                self.failV21Entry("导航入场 · 系统写入失败，请重新连接")
                return
            }
            self.v21EntryWritten = true
            self.v21EntryDeadline = self.v21Clock() + NiuBLEPhotoNavigationEntryFrame.entryReplyTimeout
            self.emitV21("导航入场 · 写入完成，等待仪表回执（限时 \(Int(NiuBLEPhotoNavigationEntryFrame.entryReplyTimeout * 1000)) ms）")
            if let pendingReply = self.v21EntryPendingReply {
                self.v21EntryPendingReply = nil
                self.applyV21EntryReply(pendingReply)
            }
        }
        return .pending(NiuBLECL("导航入场 · 等待写入和仪表确认"))
    }

    private func applyV21EntryReply(_ reply: NiuBLEPhotoNavigationEntryReply) {
        switch reply {
        case .accepted:
            v21State = .entered
            timedOutV21Entry = false
            lateV21EntryReplyLogged = false
            photoNavigationHint = nil
            emitV21("导航入场 · 仪表已确认（本会话首次传图前仅提交一次，总线 \(NiuBLEPhotoNavigationEntryFrame.busLabel(canBus == true))）")
        case .businessRejected(let status):
            failV21Entry(NiuBLEPhotoNavigationEntryFrame.rejectionMessage(.start, status: status))
        case .abnormal(let code):
            failV21Entry(NiuBLEPhotoNavigationEntryFrame.abnormalMessage(.start, code: code))
        case .malformed(let reason):
            failV21Entry(NiuBLEPhotoNavigationEntryFrame.malformedMessage(.start, reason: reason))
        default:
            failV21Entry(NiuBLEPhotoNavigationEntryFrame.malformedMessage(.start, reason: NiuBLECL("回执无效")))
        }
    }

    private func failV21Entry(_ message: String) {
        v21EntryPendingReply = nil
        v21State = .failed
        v21FailureMessage = message
        photoNavigationHint = nil
        emitV21(message)
    }

    /// Normal user exit. The caller verifies the grant and live ownership first; this
    /// submits at most one stop frame and never retries or writes after invalidation.
    func requestPhotoNavigationExitIfNeeded() {
        guard protocolVersion == 21, v21AutoNavigationEnabled, isReady, v21State == .entered,
              let bus = canBus, let writePreparation else { return }
        v21Token &+= 1
        let token = v21Token
        v21State = .stopping
        v21ExitWritten = false
        v21ExitPendingReply = nil
        v21ExitDeadline = nil
        v21ExitTimedOut = false
        lateV21ExitReplyLogged = false
        v21ExitReader.reset()
        emitV21("导航退出 · 总线 \(NiuBLEPhotoNavigationEntryFrame.busLabel(bus)) · 等待写入和仪表确认")
        let frame = NiuBLEPhotoNavigationEntryFrame.frame(canBus: bus, action: .stop)
        writePreparation(frame) { [weak self] success in
            guard let self, self.v21Token == token, self.v21State == .stopping, self.isReady else { return }
            if !success {
                self.v21ExitPendingReply = nil
                self.v21State = .stopped
                self.v21ExitWritten = false
                self.v21ExitDeadline = nil
                self.emitV21("导航退出 · 系统写入失败，未重试")
                return
            }
            self.v21ExitWritten = true
            self.v21ExitDeadline = self.v21Clock() + NiuBLEPhotoNavigationEntryFrame.exitReplyTimeout
            self.emitV21("导航退出 · 写入完成，等待仪表回执（限时 \(Int(NiuBLEPhotoNavigationEntryFrame.exitReplyTimeout * 1000)) ms）")
            if let pendingReply = self.v21ExitPendingReply {
                self.v21ExitPendingReply = nil
                self.applyV21ExitReply(pendingReply)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + NiuBLEPhotoNavigationEntryFrame.exitReplyTimeout) { [weak self] in
                    self?.expireV21ExitIfNeeded()
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.v21Token == token, self.v21State == .stopping,
                  !self.v21ExitWritten, self.isReady else { return }
            self.v21State = .stopped
            self.v21ExitPendingReply = nil
            self.v21ExitDeadline = nil
            self.v21ExitReader.reset()
            self.cancelPreparationWrite?()
            self.emitV21("导航退出 · 系统写入超时，已结束")
        }
    }

    func expireV21ExitIfNeeded() {
        guard protocolVersion == 21, v21State == .stopping, v21ExitWritten,
              let deadline = v21ExitDeadline, v21Clock() >= deadline else { return }
        v21State = .stopped
        v21ExitTimedOut = true
        v21ExitWritten = false
        v21ExitPendingReply = nil
        v21ExitDeadline = nil
        v21ExitReader.reset()
        emitV21("导航退出 · 未收到仪表回执（\(Int(NiuBLEPhotoNavigationEntryFrame.exitReplyTimeout * 1000)) ms，已结束）")
    }

    /// Cancels an unfinished entry preparation without sending an exit or retrying.
    /// If the entry frame may already be on the wire, remain in manual fallback.
    func cancelV21PreparationIfPending() {
        guard protocolVersion == 21, v21AutoNavigationEnabled else { return }
        switch v21State {
        case .entering:
            v21Token &+= 1
            if v21EntrySubmitted {
                v21State = .manual
                timedOutV21Entry = true
                lateV21EntryReplyLogged = false
                photoNavigationHint = NiuBLECL("导航入场已取消，请确认仪表已进入图片导航。")
                emitV21("导航入场 · 已取消，回退手动入场，不再重试")
            } else {
                v21State = .idle
            }
            cancelPreparationWrite?()
            v21EntrySubmitted = false
            v21EntryWritten = false
            v21EntryPendingReply = nil
            v21EntryDeadline = nil
            v21EntryReader.reset()
        case .stopping:
            v21Token &+= 1
            v21ExitPendingReply = nil
            if !v21ExitWritten {
                cancelPreparationWrite?()
                v21State = .stopped
                v21ExitDeadline = nil
                v21ExitReader.reset()
                emitV21("导航退出 · 已取消等待系统写入")
            }
        default:
            break
        }
    }

    /// Returns true only when this notification belonged to the current entry/exit
    /// exchange (including a discarded late reply). Other frames return false.
    func receiveV21NavigationReply(_ data: Data) -> Bool {
        guard protocolVersion == 21, v21AutoNavigationEnabled, isReady else { return false }
        switch v21State {
        case .entering:
            guard v21EntrySubmitted else { return false }
            if v21EntryWritten {
                guard let deadline = v21EntryDeadline, v21Clock() < deadline else { return false }
                let reply = v21EntryReader.accept(data)
                switch reply {
                case .needMore:
                    return true
                case .unrelated:
                    return false
                case .accepted, .businessRejected(_), .abnormal(_), .malformed(_):
                    applyV21EntryReply(reply)
                    return true
                }
            }
            guard v21EntryPendingReply == nil else { return false }
            let reply = v21EntryReader.accept(data)
            switch reply {
            case .needMore:
                return true
            case .unrelated:
                return false
            case .accepted, .businessRejected(_), .abnormal(_), .malformed(_):
                v21EntryPendingReply = reply
                return true
            }
        case .manual:
            guard timedOutV21Entry, !lateV21EntryReplyLogged else { return false }
            if isCompleteEntryReplyFrame(data) {
                lateV21EntryReplyLogged = true
                emitV21("导航入场 · 迟到回执已忽略（未认成功）")
                return true
            }
            return false
        case .stopping:
            if v21ExitWritten {
                if let deadline = v21ExitDeadline, v21Clock() >= deadline {
                    expireV21ExitIfNeeded()
                    if isCompleteEntryReplyFrame(data) {
                        lateV21ExitReplyLogged = true
                        emitV21("导航退出 · 迟到回执已忽略（未重试、未再发送）")
                    }
                    return true
                }
                let reply = v21ExitReader.accept(data)
                switch reply {
                case .needMore:
                    return true
                case .unrelated:
                    return false
                case .accepted, .businessRejected(_), .abnormal(_), .malformed(_):
                    applyV21ExitReply(reply)
                    return true
                }
            }
            guard v21ExitPendingReply == nil else { return false }
            let reply = v21ExitReader.accept(data)
            switch reply {
            case .needMore:
                return true
            case .unrelated:
                return false
            case .accepted, .businessRejected(_), .abnormal(_), .malformed(_):
                v21ExitPendingReply = reply
                return true
            }
        case .stopped:
            guard v21ExitTimedOut, !lateV21ExitReplyLogged else { return false }
            if isCompleteEntryReplyFrame(data) {
                lateV21ExitReplyLogged = true
                emitV21("导航退出 · 迟到回执已忽略（未重试、未再发送）")
                return true
            }
            return false
        case .entered, .idle, .failed:
            return false
        }
    }

    private func isCompleteEntryReplyFrame(_ data: Data) -> Bool {
        let parsed = NiuBLEPhotoNavigationReplyReader().accept(data)
        switch parsed {
        case .accepted, .businessRejected(_), .abnormal(_):
            return true
        default:
            return false
        }
    }

    private func applyV21ExitReply(_ reply: NiuBLEPhotoNavigationEntryReply) {
        switch reply {
        case .accepted:
            finishV21Exit("导航退出 · 仪表已确认")
        case .businessRejected(let status):
            finishV21Exit(NiuBLEPhotoNavigationEntryFrame.rejectionMessage(.stop, status: status))
        case .abnormal(let code):
            finishV21Exit(NiuBLEPhotoNavigationEntryFrame.abnormalMessage(.stop, code: code))
        case .malformed(let reason):
            finishV21Exit(NiuBLEPhotoNavigationEntryFrame.malformedMessage(.stop, reason: reason))
        default:
            finishV21Exit(NiuBLEPhotoNavigationEntryFrame.malformedMessage(.stop, reason: NiuBLECL("回执无效")))
        }
    }

    private func finishV21Exit(_ message: String) {
        v21State = .stopped
        v21ExitWritten = false
        v21ExitPendingReply = nil
        v21ExitDeadline = nil
        v21ExitReader.reset()
        emitV21(message)
    }

    func requestNavigationStart() {
        guard protocolVersion != 21, navigationPreparation == .required else { return }
        sendPreparation(.enter)
    }

    private func sendPreparation(_ stage: Preparation) {
        pending = stage
        written = false
        replied = false
        navigationPreparation = .pending
        preparationMessage = stage.label + NiuBLECL(" · 等待写入和仪表确认")
        var body = Data(repeating: 0, count: 16)
        body[0] = 0x44
        body[2] = stage == .enter ? 4 : 5
        if stage == .enter { body[6] = 12 }
        guard let writePreparation, let encrypted = try? transform(body, decrypt: false) else {
            stopPreparation()
            return
        }
        var frame = Data([1, stage.rawValue, 0])
        frame.append(encrypted)
        frame.append(frame.reduce(UInt8(0), &+))
        writePreparation(frame) { [weak self] success in
            guard let self, self.pending == stage, self.isReady else { return }
            if !success { self.stopPreparation(); return }
            self.written = true
            self.preparationMessage = stage.label + NiuBLECL(" · 等待仪表业务确认")
        }
    }

    func receivePreparation(_ data: Data) -> Bool {
        guard let stage = pending, !replied, isReady, data.count == 20 else { return false }
        let frame = [UInt8](data)
        guard frame[0] == 1, frame[2] == 0,
              frame.prefix(19).reduce(UInt8(0), &+) == frame[19] else { return false }
        switch frame[1] {
        case stage.rawValue + 0x60, stage.rawValue + 0x80:
            replied = true
            preparationMessage = stage.label + NiuBLECL(" · 业务回执匹配")
        case stage.rawValue + 0xA0, stage.rawValue + 0xC0:
            stopPreparation()
            preparationMessage = stage.label + NiuBLECL(" · 仪表拒绝本次请求，未发送图片")
        default: return false
        }
        return true
    }

    func advancePreparation() {
        guard let stage = pending, isReady, written, replied else { return }
        pending = nil
        if stage == .enter {
            sendPreparation(.status)
        } else {
            preparationMessage = nil
            navigationPreparation = .ready
        }
    }

    func stopPreparation() {
        guard let stage = pending else { return }
        pending = nil
        navigationPreparation = .failed
        preparationMessage = stage.label + NiuBLECL("失败，请重新连接并授权")
    }

    func endAuthorizedNavigationModule() {
        v21Token &+= 1
        if v21State == .entering || v21State == .stopping || v21State == .entered {
            v21State = .stopped
        }
        v21EntrySubmitted = false
        v21EntryWritten = false
        v21EntryPendingReply = nil
        v21EntryDeadline = nil
        v21ExitWritten = false
        v21ExitPendingReply = nil
        v21ExitDeadline = nil
        v21EntryReader.reset()
        v21ExitReader.reset()
        photoNavigationHint = nil
        stopPreparation()
        cancelPreparationWrite?()
        writePreparation = nil
        cancelPreparationWrite = nil
        onV21Event = nil
        active = false
        key = nil
    }
}

enum NiuPhotoModel: String, CaseIterable {
    case wind, fxWind, nxWindPlus, fxWindPlus, mtSport2026, nlCiti2025, nltCiti2025, nstSport2025, nstCiti2026, fsCiti2026, fxtSport, nxtSport, play, nxt2Citi2026, nxt2Sport2026, nxMarathon2026
    // Matches the README vehicle table. Transfer policy is independent of this badge.
    var needsVerification: Bool {
        switch self {
        case .wind, .mtSport2026, .nltCiti2025, .nstSport2025, .fxtSport, .play: return false
        default: return true
        }
    }
    var isExplicitlyUnverified: Bool { needsVerification }
    var showsVerificationBadge: Bool { needsVerification }
    var verificationBadgeLabel: String? { needsVerification ? NiuBLECL("未验证") : nil }
    static var current: Self {
        get { Self(rawValue: UserDefaults.standard.string(forKey: "niu.photo.model") ?? "") ?? .wind }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "niu.photo.model") }
    }
    var title: String {
        switch self {
        case .wind: return NiuBLECL("小牛 NX 风速 2026 4.3 寸")
        case .fxWind: return NiuBLECL("小牛 FX 风速 2026 4.3 寸")
        case .nxWindPlus: return NiuBLECL("小牛 NX 风速 Plus 2026 4.3 寸")
        case .fxWindPlus: return NiuBLECL("小牛 FX 风速 Plus 2026 4.3 寸")
        case .play: return NiuBLECL("小牛 NXT Play 2024 5 寸")
        case .mtSport2026: return NiuBLECL("小牛 MT Sport 2026 4.3 寸")
        case .nlCiti2025: return NiuBLECL("小牛 NL Citi 2025 4.3 寸")
        case .nltCiti2025: return NiuBLECL("小牛 NLT Citi 2025 4.3 寸")
        case .nstSport2025: return NiuBLECL("小牛 NST Sport 2025 4.3 寸")
        case .nstCiti2026: return NiuBLECL("小牛 NST Citi 2026 4.3 寸")
        case .fsCiti2026: return NiuBLECL("小牛 FS Citi 2026 4.3 寸")
        case .fxtSport: return NiuBLECL("小牛 FXT Sport 2025 5 寸")
        case .nxtSport: return NiuBLECL("小牛 NXT Sport 2025 5 寸")
        case .nxt2Citi2026: return NiuBLECL("小牛 NXT2 Citi 2026 5 寸")
        case .nxt2Sport2026: return NiuBLECL("小牛 NXT2 Sport 2026 5 寸")
        case .nxMarathon2026: return NiuBLECL("小牛 NX 马拉松 2026 5 寸")
        }
    }
    var repeatsByDefault: Bool { self != .wind && self != .fxWind && self != .fsCiti2026 }
    func initial(_ field: NiuPhotoField) -> Int {
        if self == .nstSport2025 { return NiuPhotoModel.nltCiti2025.initial(field) }
        if self == .fsCiti2026 { return NiuPhotoModel.wind.initial(field) }
        if self == .nlCiti2025 || self == .nltCiti2025 || self == .nstCiti2026 { return NiuPhotoModel.mtSport2026.initial(field) }
        if self == .nxt2Citi2026 || self == .nxt2Sport2026 || self == .nxMarathon2026 {
            switch field {
            case .first: return 50
            case .next: return 70
            case .interval: return 300
            case .payload: return 494
            default: return field.spec.initial
            }
        }
        switch (self, field) {
        case (.play, .limit), (.nxWindPlus, .limit), (.fxWindPlus, .limit): return 3500
        case (.play, .first), (.nxWindPlus, .first), (.fxWindPlus, .first),
             (.mtSport2026, .first), (.fxtSport, .first), (.nxtSport, .first): return 50
        case (.mtSport2026, .next): return 70
        default: return field.spec.initial
        }
    }
}

enum NiuPhotoField: String, CaseIterable {
    case width, height, limit, first, next, interval, payload, group
    var spec: (title: String, unit: String, range: ClosedRange<Int>, initial: Int, icon: String) {
        switch self {
        case .width: return (NiuBLECL("图片宽度"), "px", 64...1024, 345, "arrow.left.and.right")
        case .height: return (NiuBLECL("图片高度"), "px", 64...1024, 255, "arrow.up.and.down")
        case .limit: return (NiuBLECL("图片大小上限"), NiuBLECL("字节"), 1024...9216, 9216, "photo")
        case .first: return (NiuBLECL("首图 JPEG 质量"), "%", 1...100, 40, "slider.horizontal.3")
        case .next: return (NiuBLECL("后续 JPEG 质量"), "%", 1...100, 30, "slider.horizontal.3")
        case .interval: return (NiuBLECL("最短发送间隔"), "ms", 0...60000, 300, "timer")
        case .payload: return (NiuBLECL("分片载荷上限"), NiuBLECL("字节"), 64...501, 501, "square.stack")
        case .group: return (NiuBLECL("每组确认片数"), NiuBLECL("片"), 1...30, 30, "checkmark.shield")
        }
    }

    static let sizePresets = [4096, 6144, 9216]
    static func sizeLabel(_ bytes: Int) -> String {
        let kib = bytes % 1024 == 0 ? String(bytes / 1024) : String(format: "%.2f", Double(bytes) / 1024)
        return NiuBLECL("{1} KiB · {2} 字节", [String(describing: (kib)), String(describing: (bytes))])
    }

    static var prefix: String { "niu.photo." + NiuPhotoModel.current.rawValue + "." }
    var key: String { Self.prefix + rawValue }
    static var adaptive: Bool {
        get { (UserDefaults.standard.object(forKey: prefix + "adaptive") as? Bool) ?? false }
        set { UserDefaults.standard.set(newValue, forKey: prefix + "adaptive") }
    }
    static var stretchVideo: Bool {
        get { (UserDefaults.standard.object(forKey: prefix + "stretchVideo") as? Bool) ?? true }
        set { UserDefaults.standard.set(newValue, forKey: prefix + "stretchVideo") }
    }
    static var aspectEnabled: Bool {
        get { UserDefaults.standard.object(forKey: prefix + "aspectEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: prefix + "aspectEnabled") }
    }
    static func aspectPercent(horizontal: Bool) -> Int {
        let key = prefix + (horizontal ? "aspectX" : "aspectY")
        return min(150, max(50, UserDefaults.standard.object(forKey: key) as? Int ?? 100))
    }
    static var videoFit: NiuBLEVideoFit {
        if aspectEnabled {
            return .compensated(horizontal: aspectPercent(horizontal: true), vertical: aspectPercent(horizontal: false))
        }
        return stretchVideo ? .stretch : .blurEdges
    }
    static var hdNavigation: Bool {
        get { (UserDefaults.standard.object(forKey: prefix + "hdNavigation") as? Bool) ?? true }
        set { UserDefaults.standard.set(newValue, forKey: prefix + "hdNavigation") }
    }

    static var adaptiveTransfer: Bool {
        get { (UserDefaults.standard.object(forKey: prefix + "adaptiveTransfer") as? Bool) ?? false }
        set { UserDefaults.standard.set(newValue, forKey: prefix + "adaptiveTransfer") }
    }
    static var autoReconnect: Bool {
        get { (UserDefaults.standard.object(forKey: prefix + "autoReconnect") as? Bool) ?? false }
        set { UserDefaults.standard.set(newValue, forKey: prefix + "autoReconnect") }
    }
    static func delayMilliseconds(chunks: Int, minimum: Int, adaptive: Bool) -> Int {
        let extra = adaptive ? (chunks > 8 ? 200 : (chunks > 6 ? 100 : 0)) : 0
        return minimum + extra
    }
    static func delay(chunks: Int, minimum: Int, adaptive: Bool) -> TimeInterval {
        TimeInterval(delayMilliseconds(chunks: chunks, minimum: minimum, adaptive: adaptive)) / 1000
    }
    func read(_ defaults: UserDefaults = .standard) -> Int {
        read(for: NiuPhotoModel.current, defaults: defaults)
    }
    func read(for model: NiuPhotoModel, defaults: UserDefaults = .standard) -> Int {
        let storedKey = "niu.photo." + model.rawValue + "." + rawValue
        if let n = defaults.object(forKey: storedKey) as? Int, spec.range.contains(n) { return n }
        if self == .interval && model == .wind && defaults.integer(forKey: "niu.photo.pace") == 1 { return 300 }
        return model.initial(self)
    }
    static var skipSame: Bool {
        get { !((UserDefaults.standard.object(forKey: prefix + "repeat") as? Bool) ?? NiuPhotoModel.current.repeatsByDefault) }
        set { UserDefaults.standard.set(!newValue, forKey: prefix + "repeat") }
    }
    static func reset(_ defaults: UserDefaults = .standard) {
        for field in allCases { defaults.removeObject(forKey: field.key) }
        if NiuPhotoModel.current == .wind { defaults.removeObject(forKey: "niu.photo.pace") }
        defaults.removeObject(forKey: prefix + "adaptive")
        defaults.removeObject(forKey: prefix + "hdNavigation")
        defaults.removeObject(forKey: prefix + "adaptiveTransfer")
        defaults.removeObject(forKey: prefix + "stretchVideo")
        for key in ["aspectEnabled", "aspectX", "aspectY"] { defaults.removeObject(forKey: prefix + key) }
        defaults.removeObject(forKey: prefix + "autoReconnect")
        defaults.removeObject(forKey: prefix + "repeat")
    }
    static func profile(_ defaults: UserDefaults = .standard) -> NiuAdaptiveNavigationImageProfile {
        .init(width: width.read(defaults), height: height.read(defaults), chunkGroupSize: group.read(defaults),
              maximumFileBytes: limit.read(defaults), userPayloadLimit: payload.read(defaults))
    }
}

/// Pure CarPlay source-canvas sizing for the BLE photo profile; JPEG targets stay unchanged.
enum NiuPhotoCanvas {
    static let maximumLongSide = 960
    static let maximumShortSide = 544
    static let minimumSide = 320
    static let alignment = 8

    static func sourceSize(for model: NiuPhotoModel,
                           defaults: UserDefaults = .standard) -> (width: Int, height: Int) {
        sourceSize(width: NiuPhotoField.width.read(for: model, defaults: defaults),
                   height: NiuPhotoField.height.read(for: model, defaults: defaults))
    }

    static func sourceSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let w = max(1, width)
        let h = max(1, height)
        let divisor = greatestCommonDivisor(w, h)
        let reducedWidth = w / divisor
        let reducedHeight = h / divisor
        let longRatio = max(reducedWidth, reducedHeight)
        let shortRatio = min(reducedWidth, reducedHeight)
        let scaleLimit = min(Self.maximumLongSide / longRatio, Self.maximumShortSide / shortRatio)
        let exactScale = (scaleLimit / Self.alignment) * Self.alignment
        if exactScale > 0 {
            let exactWidth = reducedWidth * exactScale
            let exactHeight = reducedHeight * exactScale
            if min(exactWidth, exactHeight) >= Self.minimumSide,
               max(exactWidth, exactHeight) <= Self.maximumLongSide,
               min(exactWidth, exactHeight) <= Self.maximumShortSide {
                return (width: exactWidth, height: exactHeight)
            }
        }
        let widthIsLong = w >= h
        let widthCap = widthIsLong ? Self.maximumLongSide : Self.maximumShortSide
        let heightCap = widthIsLong ? Self.maximumShortSide : Self.maximumLongSide
        let scale = min(Double(widthCap) / Double(w), Double(heightCap) / Double(h))
        let step = Self.alignment
        func aligned(_ value: Double, cap: Int) -> Int {
            let rounded = Int((value / Double(step)).rounded()) * step
            return min(cap, max(Self.minimumSide, rounded))
        }
        return (width: aligned(Double(w) * scale, cap: widthCap),
                height: aligned(Double(h) * scale, cap: heightCap))
    }

    private static func greatestCommonDivisor(_ first: Int, _ second: Int) -> Int {
        var a = abs(first)
        var b = abs(second)
        while b != 0 {
            let remainder = a % b
            a = b
            b = remainder
        }
        return max(1, a)
    }
}

/// Pure bounded adaptation for continuous BLE photo projection. Confirmation latency
/// and retransmit feedback may lower the next subsequent frame quality and add interval
/// backoff; consecutive healthy frames recover both. User quality is always the ceiling,
/// forced/first frames use the configured quality and base interval, and quality/backoff
/// are clamped so repeated stress never accumulates without bound.
struct NiuBLEAdaptiveTransfer: Equatable, Sendable {
    private(set) var upperQuality: Int
    private(set) var quality: Int
    private(set) var backoffMilliseconds: Int
    private(set) var healthyStreak: Int
    private(set) var upperBytes: Int
    private(set) var targetBytes: Int

    private let highLatencyMilliseconds: Int
    private let healthyLatencyMilliseconds: Int
    private let recoverFrames: Int
    private let degradeStep: Int
    private let recoverStep: Int
    private let backoffCap: Int
    private let initialBackoff: Int
    private let backoffRecoverStep: Int
    private let minimumBytes: Int
    private let byteDegradeStep: Int
    private let byteRecoverStep: Int
    private let throughputBudgetMilliseconds: Int

    init(upperQuality: Int = 100,
         latencyHighMilliseconds: Int = 900,
         latencyHealthyMilliseconds: Int = 500,
         healthyFramesToRecover: Int = 3,
         qualityDegradeStep: Int = 8,
         qualityRecoverStep: Int = 4,
         initialBackoffMilliseconds: Int = 100,
         maxBackoffMilliseconds: Int = 1500,
         backoffRecoverStepMilliseconds: Int = 100,
         upperBytes: Int = 9216,
         minimumBytes: Int = 1024,
         byteDegradeStep: Int = 1024,
         byteRecoverStep: Int = 512,
         throughputBudgetMilliseconds: Int = 800) {
        let upper = min(100, max(1, upperQuality))
        self.upperQuality = upper
        self.quality = upper
        self.backoffMilliseconds = 0
        self.healthyStreak = 0
        let high = max(0, latencyHighMilliseconds)
        self.highLatencyMilliseconds = high
        self.healthyLatencyMilliseconds = min(max(0, latencyHealthyMilliseconds), high)
        self.recoverFrames = max(1, healthyFramesToRecover)
        self.degradeStep = max(1, qualityDegradeStep)
        self.recoverStep = max(0, qualityRecoverStep)
        let cap = max(0, maxBackoffMilliseconds)
        self.backoffCap = cap
        self.initialBackoff = min(max(0, initialBackoffMilliseconds), cap)
        self.backoffRecoverStep = max(0, backoffRecoverStepMilliseconds)
        let minBytes = min(9216, max(1, minimumBytes))
        let maxBytes = min(9216, max(minBytes, upperBytes))
        self.minimumBytes = minBytes
        self.upperBytes = maxBytes
        self.targetBytes = maxBytes
        self.byteDegradeStep = max(1, byteDegradeStep)
        self.byteRecoverStep = max(0, byteRecoverStep)
        self.throughputBudgetMilliseconds = max(1, throughputBudgetMilliseconds)
    }

    mutating func updateUpperQuality(_ value: Int) {
        upperQuality = min(100, max(1, value))
        quality = min(max(1, quality), upperQuality)
    }

    mutating func updateUpperBytes(_ value: Int) {
        upperBytes = min(9216, max(minimumBytes, value))
        targetBytes = min(max(minimumBytes, targetBytes), upperBytes)
    }

    mutating func reset(upperQuality value: Int) {
        reset(upperQuality: value, upperBytes: upperBytes)
    }

    mutating func reset(upperQuality value: Int, upperBytes valueBytes: Int) {
        upperQuality = min(100, max(1, value))
        quality = upperQuality
        upperBytes = min(9216, max(minimumBytes, valueBytes))
        targetBytes = upperBytes
        backoffMilliseconds = 0
        healthyStreak = 0
    }

    func qualityForNextFrame(forceFull: Bool = false) -> Int {
        forceFull ? upperQuality : min(max(1, quality), upperQuality)
    }

    func byteTargetForNextFrame(forceFull: Bool = false) -> Int {
        forceFull ? upperBytes : min(max(minimumBytes, targetBytes), upperBytes)
    }

    /// Restores the user's untouched per-image limit after a too-low dynamic target stalls encoding.
    @discardableResult
    mutating func fallbackToUpperBytes() -> Bool {
        let changed = targetBytes < upperBytes
        targetBytes = upperBytes
        healthyStreak = 0
        return changed
    }

    @discardableResult
    mutating func record(durationMilliseconds: Int, retransmits: Int, bytes: Int = 0) -> Bool {
        let duration = max(0, durationMilliseconds)
        let retry = max(0, retransmits)
        let actualBytes = max(0, bytes)
        let stressed = retry > 0 || duration >= highLatencyMilliseconds
        let healthy = retry == 0 && duration <= healthyLatencyMilliseconds
        if stressed {
            quality = max(1, quality - degradeStep)
            if backoffMilliseconds <= 0 {
                backoffMilliseconds = initialBackoff
            } else if backoffMilliseconds >= backoffCap {
                backoffMilliseconds = backoffCap
            } else {
                backoffMilliseconds = min(backoffCap, backoffMilliseconds * 2)
            }
            let basis = actualBytes > 0 ? min(targetBytes, actualBytes) : targetBytes
            let slowTarget = min(upperBytes, max(minimumBytes, basis - byteDegradeStep))
            let throughputTarget: Int
            if actualBytes > 0, duration > 0 {
                let budget = actualBytes * throughputBudgetMilliseconds / duration
                throughputTarget = min(upperBytes, max(minimumBytes, budget))
            } else {
                throughputTarget = slowTarget
            }
            targetBytes = min(slowTarget, throughputTarget)
            healthyStreak = 0
        } else if healthy {
            healthyStreak += 1
            if healthyStreak >= recoverFrames {
                quality = min(upperQuality, quality + recoverStep)
                backoffMilliseconds = max(0, backoffMilliseconds - backoffRecoverStep)
                targetBytes = min(upperBytes, targetBytes + byteRecoverStep)
            }
        } else {
            healthyStreak = 0
        }
        return stressed
    }

    func intervalMilliseconds(baseMilliseconds: Int, forceFull: Bool = false) -> Int {
        max(0, baseMilliseconds) + (forceFull ? 0 : backoffMilliseconds)
    }

    func remainingDelayMilliseconds(baseMilliseconds: Int,
                                    elapsedMilliseconds: Int,
                                    forceFull: Bool = false) -> Int {
        max(0, intervalMilliseconds(baseMilliseconds: baseMilliseconds, forceFull: forceFull)
            - max(0, elapsedMilliseconds))
    }
}

struct NiuBLETransferStatsSnapshot: Equatable, Sendable {
    let confirmedFrames: Int
    let fps: Double
    let confirmMilliseconds: Double
    let effectiveKiBPerSecond: Double
    let retransmitPercent: Double
    let targetBytes: Int
}

/// Bounded sliding window over real completion receipts. A fixed wall-clock span keeps
/// idle gaps in the denominator so stale peaks decay and become waiting when inactive.
struct NiuBLETransferStats: Equatable, Sendable {
    private struct Sample: Equatable, Sendable {
        let atMilliseconds: Int
        let bytes: Int
        let durationMilliseconds: Int
        let retransmits: Int
        let chunks: Int
        let targetBytes: Int
    }

    private let windowMilliseconds: Int
    private let capacity: Int
    private var samples: [Sample] = []

    init(windowMilliseconds: Int = 3000, capacity: Int = 32) {
        self.windowMilliseconds = max(1, windowMilliseconds)
        self.capacity = max(1, capacity)
    }

    mutating func record(completedAtMilliseconds: Int,
                         bytes: Int,
                         durationMilliseconds: Int,
                         retransmits: Int,
                         chunks: Int,
                         targetBytes: Int) {
        samples.append(Sample(atMilliseconds: completedAtMilliseconds,
                              bytes: max(0, bytes),
                              durationMilliseconds: max(0, durationMilliseconds),
                              retransmits: max(0, retransmits),
                              chunks: max(0, chunks),
                              targetBytes: max(0, targetBytes)))
        if samples.count > capacity {
            samples.removeFirst(samples.count - capacity)
        }
        prune(nowMilliseconds: completedAtMilliseconds)
    }

    func snapshot(nowMilliseconds: Int) -> NiuBLETransferStatsSnapshot? {
        let active = samples.filter {
            $0.atMilliseconds <= nowMilliseconds
                && nowMilliseconds - $0.atMilliseconds <= windowMilliseconds
        }
        guard !active.isEmpty else { return nil }
        let totalBytes = active.reduce(0) { $0 + $1.bytes }
        let totalDuration = active.reduce(0) { $0 + $1.durationMilliseconds }
        let totalRetransmits = active.reduce(0) { $0 + $1.retransmits }
        let totalChunks = active.reduce(0) { $0 + $1.chunks }
        let sentUnits = totalChunks + totalRetransmits
        let seconds = Double(windowMilliseconds) / 1000
        return NiuBLETransferStatsSnapshot(
            confirmedFrames: active.count,
            fps: Double(active.count) / seconds,
            confirmMilliseconds: Double(totalDuration) / Double(active.count),
            effectiveKiBPerSecond: Double(totalBytes) / 1024 / seconds,
            retransmitPercent: sentUnits > 0 ? Double(totalRetransmits) * 100 / Double(sentUnits) : 0,
            targetBytes: active.last?.targetBytes ?? 0)
    }

    mutating func reset() {
        samples.removeAll()
    }

    private mutating func prune(nowMilliseconds: Int) {
        while let first = samples.first,
              first.atMilliseconds > nowMilliseconds
                || nowMilliseconds - first.atMilliseconds > windowMilliseconds {
            samples.removeFirst()
        }
    }
}

enum NiuBLEAutoReconnectPhase: Equatable, Sendable {
    case idle
    case ready
    case waiting
    case connecting
    case waitingAuthorization
    case resumed
    case exhausted
    case cancelled
    case manualRetry
}

struct NiuBLEAutoReconnectAttempt: Equatable, Sendable {
    let token: UInt64
    let attempt: Int
    let identity: String
}

/// Pure token-guarded reconnect state machine mirrored with Android. Authorization is
/// never implied; callers still run the existing GATT, notification and vehicle
/// authorization flow and only resume after a fresh authorized image session exists.
struct NiuBLEAutoReconnect: Equatable, Sendable {
    let maxAttempts: Int
    let backoffMilliseconds: [Int]

    private(set) var phase: NiuBLEAutoReconnectPhase = .idle
    private(set) var currentToken: UInt64 = 0
    private(set) var attemptCount: Int = 0
    private(set) var identity: String?
    private(set) var lastFailure: String?
    private var nextAttemptAtMilliseconds: Int = 0

    init(maxAttempts: Int = 3, backoffMilliseconds: [Int] = [500, 1500, 3000]) {
        self.maxAttempts = max(1, maxAttempts)
        if backoffMilliseconds.isEmpty || backoffMilliseconds.contains(where: { $0 < 0 }) {
            self.backoffMilliseconds = [500, 1500, 3000]
        } else {
            self.backoffMilliseconds = backoffMilliseconds
        }
    }

    var isRecovering: Bool {
        phase == .waiting || phase == .connecting || phase == .waitingAuthorization
    }

    func isCurrent(_ token: UInt64) -> Bool {
        token != 0 && token == currentToken
    }

    @discardableResult
    mutating func arm(identity newIdentity: String) -> Bool {
        let clean = newIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            cancel(reason: nil)
            return false
        }
        currentToken += 1
        identity = clean
        attemptCount = 0
        lastFailure = nil
        nextAttemptAtMilliseconds = 0
        phase = .ready
        return true
    }

    mutating func onUnexpectedDisconnect(enabled: Bool, nowMilliseconds: Int) -> Bool {
        guard enabled, identity != nil, phase == .ready || phase == .resumed else { return false }
        currentToken += 1
        attemptCount = 0
        lastFailure = nil
        nextAttemptAtMilliseconds = nowMilliseconds + backoffMilliseconds[0]
        phase = .waiting
        return true
    }

    func waitingRemainingMilliseconds(nowMilliseconds: Int) -> Int {
        guard phase == .waiting else { return -1 }
        return max(0, nextAttemptAtMilliseconds - nowMilliseconds)
    }

    mutating func nextAttempt(nowMilliseconds: Int) -> NiuBLEAutoReconnectAttempt? {
        guard phase == .waiting, nowMilliseconds >= nextAttemptAtMilliseconds else { return nil }
        guard attemptCount < maxAttempts else {
            currentToken += 1
            phase = .exhausted
            return nil
        }
        guard let identity else { return nil }
        currentToken += 1
        attemptCount += 1
        phase = .connecting
        return NiuBLEAutoReconnectAttempt(token: currentToken,
                                          attempt: attemptCount,
                                          identity: identity)
    }

    mutating func onConnected(token: UInt64) -> Bool {
        guard token == currentToken, phase == .connecting else { return false }
        phase = .waitingAuthorization
        return true
    }

    mutating func onAuthorizationAvailable(token: UInt64) -> Bool {
        guard token == currentToken, phase == .waitingAuthorization else { return false }
        phase = .resumed
        return true
    }

    @discardableResult
    mutating func onAttemptFailed(token: UInt64,
                                  nowMilliseconds: Int,
                                  reason: String? = nil) -> Bool {
        guard token == currentToken,
              phase == .connecting || phase == .waitingAuthorization else { return false }
        lastFailure = reason
        currentToken += 1
        guard attemptCount < maxAttempts else {
            phase = .exhausted
            return false
        }
        let index = min(attemptCount, backoffMilliseconds.count - 1)
        nextAttemptAtMilliseconds = nowMilliseconds + backoffMilliseconds[index]
        phase = .waiting
        return true
    }

    @discardableResult
    mutating func rejectAuthorization(token: UInt64, reason: String? = nil) -> Bool {
        guard token == currentToken,
              phase == .connecting || phase == .waitingAuthorization else { return false }
        lastFailure = reason
        currentToken += 1
        phase = .manualRetry
        return true
    }

    mutating func cancel(reason: String? = nil) {
        currentToken += 1
        identity = nil
        attemptCount = 0
        lastFailure = reason
        nextAttemptAtMilliseconds = 0
        phase = .cancelled
    }
}

// MARK: - NXT2 Citi/Sport 2026 GATT21 slow photo pacing

/// Pure constants and session gate for the selected NXT2 Citi/Sport 2026 models
/// only when the live GATT is v21. Other models and protocols keep existing timing.
enum NiuBLEV21SlowSchedule {
    static let infoOffset: TimeInterval = 0.160
    static let firstChunkOffset: TimeInterval = 0.260
    static let chunkSpacing: TimeInterval = 0.018
    static let firstImageDelay: TimeInterval = 1.0

    static func supports(model: NiuPhotoModel?, protocolVersion: Int) -> Bool {
        guard let model else { return false }
        return (model == .nxt2Citi2026 || model == .nxt2Sport2026 || model == .nxMarathon2026) && protocolVersion == 21
    }

    static func remaining(_ offset: TimeInterval, startedAt: TimeInterval, now: TimeInterval) -> TimeInterval {
        max(0, startedAt + offset - now)
    }
}

struct NiuBLEV21SlowPhotoSession {
    private(set) var startedAt: TimeInterval? = nil
    private(set) var initialDelayPending = false

    init() {}

    mutating func begin(at now: TimeInterval) {
        startedAt = now
        initialDelayPending = true
    }

    mutating func reset() {
        startedAt = nil
        initialDelayPending = false
    }

    func initialDelayRemaining(at now: TimeInterval) -> TimeInterval {
        guard initialDelayPending, let startedAt else { return 0 }
        return NiuBLEV21SlowSchedule.remaining(NiuBLEV21SlowSchedule.firstImageDelay,
                                               startedAt: startedAt, now: now)
    }

    mutating func consumeInitialDelayIfDue(at now: TimeInterval) -> Bool {
        guard initialDelayPending, initialDelayRemaining(at: now) <= 0 else { return false }
        initialDelayPending = false
        return true
    }
}

// MARK: - NXT Play BLE20 compatibility scheduling

/// Pure schedule/frame builder for the explicitly selected NXT Play 2024 BLE20
/// Bluetooth-image compatibility path. It never opens a radio or derives keys;
/// every protected frame still goes through the bound module's session block and
/// additive frame checksum.
enum NiuBLEPlayCompatSchedule {
    static let protocolVersion = 20
    static let firstImageDelayMilliseconds = 1_300
    static let infoOffsetMilliseconds = 150
    static let firstChunkOffsetMilliseconds = 240
    static let chunkSpacingMilliseconds = 16
    static let overlayFirstMilliseconds = 900
    static let overlayIntervalMilliseconds = 5_000
    static let backlogThreshold = 8
    static let backlogExtraMilliseconds = 250

    struct FrameSpec {
        let header: [UInt8]
        let plaintext: Data
        let label: String
    }

    static func supports(model: NiuPhotoModel?, protocolVersion: Int) -> Bool {
        guard let model else { return false }
        return model == .play && protocolVersion == Self.protocolVersion
    }

    static func targetStartIntervalMilliseconds(chunks: Int) -> Int {
        if chunks <= 6 { return 450 }
        if chunks <= 8 { return 550 }
        return 650
    }

    static func startIntervalMilliseconds(chunks: Int,
                                          userIntervalMilliseconds: Int,
                                          backlog: Int = 0) -> Int {
        let base = max(max(0, userIntervalMilliseconds), targetStartIntervalMilliseconds(chunks: chunks))
        return base + (backlog > backlogThreshold ? backlogExtraMilliseconds : 0)
    }

    static func bigEndian32(_ value: UInt32) -> Data {
        Data([
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ])
    }

    static func checksum(_ bytes: [UInt8], count: Int) -> UInt8 {
        var sum: UInt8 = 0
        for index in 0..<min(count, bytes.count) {
            sum = sum &+ bytes[index]
        }
        return sum
    }

    private static func hex(_ value: String) -> [UInt8] {
        NiuKqiCrypto.hexToBytes(value)
    }

    private static func plain(_ parts: [[UInt8]]) -> Data {
        var out = Data(repeating: 0, count: 16)
        var offset = 0
        for part in parts where offset < out.count {
            let take = min(part.count, out.count - offset)
            out.replaceSubrange(offset..<(offset + take), with: part.prefix(take))
            offset += take
        }
        return out
    }

    private static func plainHex(_ parts: [String]) -> Data {
        plain(parts.map(hex))
    }

    static func protectedFrame(header: [UInt8],
                               plaintext: Data,
                               protect: (Data) throws -> Data?) throws -> Data? {
        guard header.count == 3, plaintext.count == 16 else { return nil }
        guard let protected = try protect(Data(plaintext)), protected.count == 16 else { return nil }
        var bytes = header
        bytes.append(contentsOf: [UInt8](protected))
        bytes.append(checksum(bytes, count: 19))
        return Data(bytes)
    }

    static func initializationSpecs(nowUnix: UInt32) -> [(offsetMilliseconds: Int, spec: FrameSpec)]? {
        guard nowUnix <= UInt32.max - 60 else { return nil }
        let now = bigEndian32(nowUnix)
        let later = bigEndian32(nowUnix + 60)
        let repeat664 = plainHex(["40004d40010941000810000010000610"])
        let repeat711 = plainHex(["000710000c"] + [String(repeating: "00", count: 11)])
        let repeat825 = plainHex(["440005"] + [String(repeating: "00", count: 13)])
        func spec(_ header: String, _ plaintext: Data, _ label: String) -> FrameSpec {
            FrameSpec(header: hex(header), plaintext: plaintext, label: label)
        }
        return [
            (offsetMilliseconds: 337, spec: spec("012200", plainHex(["4400040000000c"] + [String(repeating: "00", count: 9)]), NiuBLECL("进入图片导航"))),
            (offsetMilliseconds: 394, spec: FrameSpec(header: hex("010500"),
                            plaintext: plain([hex("0000000f"), Array(now), Array(later), hex("0000000f")]),
                            label: NiuBLECL("状态查询"))),
            (offsetMilliseconds: 459, spec: FrameSpec(header: hex("012200"),
                            plaintext: plain([hex("40004f"), Array(now), [UInt8](repeating: 0, count: 9)]),
                            label: NiuBLECL("时间戳同步"))),
            (offsetMilliseconds: 509, spec: spec("012100", plainHex(["44000541001d"] + [String(repeating: "00", count: 10)]), NiuBLECL("导航状态读取"))),
            (offsetMilliseconds: 664, spec: spec("012101", repeat664, NiuBLECL("导航初始化 1"))),
            (offsetMilliseconds: 711, spec: spec("010100", repeat711, NiuBLECL("导航初始化 2"))),
            (offsetMilliseconds: 825, spec: spec("012100", repeat825, NiuBLECL("导航初始化 3"))),
            (offsetMilliseconds: 962, spec: spec("012101", repeat664, NiuBLECL("导航初始化 4"))),
            (offsetMilliseconds: 1039, spec: spec("010100", repeat711, NiuBLECL("导航初始化 5"))),
            (offsetMilliseconds: 1210, spec: spec("012100", repeat825, NiuBLECL("导航初始化 6")))
        ]
    }

    static let overlayHeaders: [[UInt8]] = [
        NiuKqiCrypto.hexToBytes("012203"),
        NiuKqiCrypto.hexToBytes("010202"),
        NiuKqiCrypto.hexToBytes("010201"),
        NiuKqiCrypto.hexToBytes("010200")
    ]

    static func overlayPlaintext(hour: Int, minute: Int) -> Data? {
        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 64)
        var offset = 0
        func put(_ value: String) {
            let part = hex(value)
            guard offset + part.count <= bytes.count else { return }
            for byte in part {
                bytes[offset] = byte
                offset += 1
            }
        }
        put("1000260001")
        put("1000290000")
        put("10002500")
        put("1000270000")
        put("100028")
        guard offset + 2 <= bytes.count else { return nil }
        bytes[offset] = UInt8(hour); offset += 1
        bytes[offset] = UInt8(minute); offset += 1
        put("10002a")
        return Data(bytes)
    }

    static func overlaySpecs(hour: Int, minute: Int) -> [FrameSpec]? {
        guard let payload = overlayPlaintext(hour: hour, minute: minute) else { return nil }
        let bytes = [UInt8](payload)
        return (0..<4).map { index in
            FrameSpec(header: overlayHeaders[index],
                      plaintext: Data(bytes[(index * 16)..<(index * 16 + 16)]),
                      label: NiuBLECL("导航覆盖层清理 {1}/4", [String(describing: (index + 1))]))
        }
    }
}

enum NiuBLENavigationPromptSettings {
    static let enabledKey = "niu.map.ble.useNiuNavigationPrompt"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }
}

struct NiuBLENavigationPrompt: Equatable, Sendable {
    let turnCode: Int
    let distanceMeters: Int
    let progressPercent: Int
    let remainDecametres: Int
    let etaHour: Int
    let etaMinute: Int
    let roadName: String
}

/// Real NIU navigation prompt fields for Bluetooth image projection (protocol 20/21).
/// All framing still goes through the authorized module protect / channel write path.
enum NiuBLENavigationPromptCodec {
    static let intervalSeconds: TimeInterval = 1.0

    static func truncatedRoad(_ text: String, maxBytes: Int) -> String {
        let limit = max(0, min(32, maxBytes))
        guard text.utf8.count > limit else { return text }
        var result = ""
        for character in text {
            let candidate = result + String(character)
            if candidate.utf8.count > limit { break }
            result = candidate
        }
        return result
    }

    static func roadBytesForMTU(_ mtu: Int) -> Int {
        max(0, min(32, mtu - 3 - 10))
    }

    static func payload20(_ prompt: NiuBLENavigationPrompt, maxRoadBytes: Int = 32) -> Data {
        var bytes = [UInt8](repeating: 0, count: 64)
        var offset = 0
        func put(_ values: [UInt8]) {
            for value in values where offset < bytes.count {
                bytes[offset] = value
                offset += 1
            }
        }
        func putU16(_ code: UInt8, _ value: Int) {
            let clamped = UInt16(clamping: value)
            put([0x10, 0x00, code, UInt8((clamped >> 8) & 0xFF), UInt8(clamped & 0xFF)])
        }
        putU16(0x26, prompt.turnCode)
        putU16(0x29, prompt.distanceMeters)
        put([0x10, 0x00, 0x25, UInt8(clamping: prompt.progressPercent)])
        putU16(0x27, prompt.remainDecametres)
        put([0x10, 0x00, 0x28, UInt8(clamping: prompt.etaHour), UInt8(clamping: prompt.etaMinute)])
        put([0x10, 0x00, 0x2A])
        let road = Array(truncatedRoad(prompt.roadName, maxBytes: maxRoadBytes).utf8)
        put(road)
        return Data(bytes)
    }

    static func fields21(_ prompt: NiuBLENavigationPrompt, maxRoadBytes: Int = 32) -> [Data] {
        func be16(_ value: Int) -> [UInt8] {
            let clamped = UInt16(clamping: value)
            return [UInt8((clamped >> 8) & 0xFF), UInt8(clamped & 0xFF)]
        }
        let road = Array(truncatedRoad(prompt.roadName, maxBytes: maxRoadBytes).utf8)
        return [
            Data(NiuKqiCrypto.hexToBytes("100026") + be16(prompt.turnCode)),
            Data(NiuKqiCrypto.hexToBytes("100029") + be16(prompt.distanceMeters)),
            Data(NiuKqiCrypto.hexToBytes("100025") + [UInt8(clamping: prompt.progressPercent)]),
            Data(NiuKqiCrypto.hexToBytes("100027") + be16(prompt.remainDecametres)),
            Data(NiuKqiCrypto.hexToBytes("100028") + [UInt8(clamping: prompt.etaHour),
                                                      UInt8(clamping: prompt.etaMinute)]),
            Data(NiuKqiCrypto.hexToBytes("10002A") + road),
        ]
    }

    static func frames21(_ prompt: NiuBLENavigationPrompt, mtu: Int) -> [Data] {
        let fields = fields21(prompt, maxRoadBytes: roadBytesForMTU(mtu))
        return fields.map { field in
            NiuBLEPhotoNavigationEntryFrame.bigFrame(command: 0x02, payload: Array(field))
        }
    }

    static func frames20(_ prompt: NiuBLENavigationPrompt,
                         protect: ([UInt8], Data) throws -> Data?) throws -> [Data]? {
        let payload = payload20(prompt)
        let bytes = [UInt8](payload)
        var frames: [Data] = []
        for index in 0..<4 {
            let header = NiuBLEPlayCompatSchedule.overlayHeaders[index]
            let start = index * 16
            let plaintext = Data(bytes[start..<(start + 16)])
            // The authorized provider already wraps each block with its header
            // and checksum. A second wrapping pass would reject the 20-byte frame.
            guard let frame = try protect(header, plaintext), frame.count == 20,
                  frame.starts(with: header) else { return nil }
            frames.append(frame)
        }
        return frames
    }

    static func cleanupFrames(protocolVersion: Int,
                              hour: Int,
                              minute: Int,
                              protect: ([UInt8], Data) throws -> Data?) throws -> [Data]? {
        if protocolVersion == 21 {
            return NiuBLECompatOverlay21.frames(hour: hour, minute: minute)
        }
        guard protocolVersion == 20,
              let specs = NiuBLEPlayCompatSchedule.overlaySpecs(hour: hour, minute: minute) else {
            return nil
        }
        var frames: [Data] = []
        for spec in specs {
            guard let frame = try protect(spec.header, spec.plaintext), frame.count == 20,
                  frame.starts(with: spec.header) else { return nil }
            frames.append(frame)
        }
        return frames
    }
}

enum NiuBLEPlayCompatChunkAck {
    case confirmed(through: Int)
    case missing(through: Int)
    case rejected(through: Int, reason: String)
}

struct NiuBLEPlayCompatCodec {
    let isReady: () -> Bool
    let protectedFrame: ([UInt8], Data) throws -> Data?
    let startFrame: (Int, UInt32) throws -> Data?
    let infoFrame: (Int, Int, Int) throws -> Data?
    let chunkFrame: (Int, Data) -> Data?
    let rejectionReason: (Data) -> String?
    let chunkAcknowledgement: (Data, Int, Int) -> NiuBLEPlayCompatChunkAck?
    var overlayAllowed: () -> Bool = { true }
}

struct NiuBLEPlayCompatPlan {
    let byteCount: Int
    let chunkCount: Int
    let payloadBudget: Int
    let ackGroupSize: Int
    let startFrame: Data
    let infoFrame: Data
    let chunkFrames: [Data]
    let userIntervalMilliseconds: Int
    let persistent: Bool
    let timing: NiuBLECompatibilityTiming
    let overlayFramesProvider: ((Int, Int) -> [Data]?)?

    init(byteCount: Int,
         chunkCount: Int,
         payloadBudget: Int,
         ackGroupSize: Int,
         startFrame: Data,
         infoFrame: Data,
         chunkFrames: [Data],
         userIntervalMilliseconds: Int,
         persistent: Bool,
         timing: NiuBLECompatibilityTiming = .play20,
         overlayFramesProvider: ((Int, Int) -> [Data]?)? = nil) {
        self.byteCount = byteCount
        self.chunkCount = chunkCount
        self.payloadBudget = payloadBudget
        self.ackGroupSize = ackGroupSize
        self.startFrame = startFrame
        self.infoFrame = infoFrame
        self.chunkFrames = chunkFrames
        self.userIntervalMilliseconds = userIntervalMilliseconds
        self.persistent = persistent
        self.timing = timing
        self.overlayFramesProvider = overlayFramesProvider
    }
}

struct NiuBLEPlayCompatOutcome {
    let completed: Bool
    let cancelled: Bool
    let byteCount: Int
    let chunkCount: Int
    let payloadBudget: Int
    let businessConfirmed: Bool
    let ackGroups: Int
    let writtenChunks: Int
    let stage: String?
    let reason: String?
    let failureKind: NiuBLECompatibilityFailureKind?
}

/// Main-confined, ordered session strategy for the explicit NXT Play 2024 BLE20
/// compatibility path. It schedules init/overlay/photo batches as whole units,
/// prefers unacknowledged transport writes via the injected sender, tolerates
/// missing business ACKs, fails closed on an explicit rejection or link failure,
/// and clears every timer/pending frame on stop, disconnect or model switch.
final class NiuBLEPlayCompatSession {
    typealias Scheduler = (TimeInterval, @escaping () -> Void) -> (() -> Void)

    private struct PhotoJob {
        let plan: NiuBLEPlayCompatPlan
        let submittedAt: TimeInterval
        let completion: (NiuBLEPlayCompatOutcome) -> Void
    }

    private struct OverlayBatch {
        let dueAt: TimeInterval
        let specs: [NiuBLEPlayCompatSchedule.FrameSpec]
        let prebuiltFrames: [Data]?
    }

    private enum FlightKind: Equatable {
        case initFrame
        case overlayFrame
        case photoStart
        case photoInfo
        case photoChunk
    }

    private struct Flight {
        let token: Int
        let kind: FlightKind
        let stage: String
        let initIndex: Int
        let chunkIndex: Int
        let startedAt: TimeInterval
    }

    private let codec: NiuBLEPlayCompatCodec
    private let sendFrame: (Data, @escaping (Result<Void, Error>) -> Void) -> Void
    private let cancelWrites: () -> Void
    private let clock: () -> TimeInterval
    private let unixNow: () -> UInt32
    private let localHourMinute: () -> (Int, Int)
    private let schedule: Scheduler
    private let writeTimeout: TimeInterval
    private let log: (String) -> Void

    private var startedAt: TimeInterval = 0
    private var timelineActive = false
    private var failed = false
    private var timelineTiming = NiuBLECompatibilityTiming.play20
    private var overlayFramesProvider: ((Int, Int) -> [Data]?)?
    private var initSpecs: [(offsetMilliseconds: Int, spec: NiuBLEPlayCompatSchedule.FrameSpec)] = []
    private var nextInitIndex = 0
    private var nextOverlayAt: TimeInterval = -1
    private var overlayQueue: [OverlayBatch] = []
    private var overlayActive: OverlayBatch?
    private var overlayFrameIndex = 0

    private var job: PhotoJob?
    private var photoStartedAt: TimeInterval?
    private var photoNextIndex = 0
    private var lastChunkCompletionAt: TimeInterval?
    private var lastPhotoStartedAt: TimeInterval?
    private var lastPhotoChunkCount = 0
    private var lastPhotoUserIntervalMilliseconds = 0
    private var writtenChunks = 0
    private var ackGroups = 0
    private var lastConfirmedThrough = -1

    private var inFlight: Flight?
    private var nextFlightToken = 0
    private var timerGeneration = 0
    private var timerCancel: (() -> Void)?
    private var pumping = false
    private var needsPump = false

    init(codec: NiuBLEPlayCompatCodec,
         sendFrame: @escaping (Data, @escaping (Result<Void, Error>) -> Void) -> Void,
         cancelWrites: @escaping () -> Void = {},
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         unixNow: @escaping () -> UInt32 = { UInt32(Date().timeIntervalSince1970) },
         localHourMinute: @escaping () -> (Int, Int) = {
             let calendar = Calendar.current
             let parts = calendar.dateComponents([.hour, .minute], from: Date())
             return (parts.hour ?? 0, parts.minute ?? 0)
         },
         schedule: @escaping Scheduler = { delay, action in
             let item = DispatchWorkItem(block: action)
             DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: item)
             return { item.cancel() }
         },
         writeTimeout: TimeInterval = 4,
         log: @escaping (String) -> Void = { _ in }) {
        self.codec = codec
        self.sendFrame = sendFrame
        self.cancelWrites = cancelWrites
        self.clock = clock
        self.unixNow = unixNow
        self.localHourMinute = localHourMinute
        self.schedule = schedule
        self.writeTimeout = max(0.1, writeTimeout)
        self.log = log
    }

    var isTimelineActive: Bool { timelineActive }
    var hasActivePhoto: Bool { job != nil }
    var currentStage: String {
        if let inFlight { return inFlight.stage }
        if job != nil {
            if photoStartedAt == nil { return NiuBLECL("兼容调度 · 等待初始化与首图时序") }
            return NiuBLECL("兼容调度 · 分片发送")
        }
        if timelineActive { return NiuBLECL("兼容调度 · 维护任务") }
        return NiuBLECL("空闲")
    }
    var hasPendingWork: Bool {
        timelineActive || job != nil || inFlight != nil || !overlayQueue.isEmpty ||
            overlayActive != nil || timerCancel != nil
    }
    var lastBusinessConfirmedThrough: Int { lastConfirmedThrough }
    var lastAckGroupCount: Int { ackGroups }

    func submit(plan: NiuBLEPlayCompatPlan,
                completion: @escaping (NiuBLEPlayCompatOutcome) -> Void) throws {
        guard job == nil else { throw NiuBLEProjectionError.busy }
        if let flight = inFlight, flight.kind != .overlayFrame {
            throw NiuBLEProjectionError.busy
        }
        guard codec.isReady() else { throw NiuBLEProjectionError.notConnected }
        guard plan.chunkCount > 0, plan.chunkFrames.count == plan.chunkCount,
              !plan.startFrame.isEmpty, !plan.infoFrame.isEmpty,
              plan.startFrame.count <= NiuBLEImageFrame.maximumFrameBytes,
              plan.infoFrame.count <= NiuBLEImageFrame.maximumFrameBytes else {
            throw NiuBLEProjectionError.invalidMetadata
        }
        if plan.timing.playInitialization {
            guard plan.startFrame.count == 20, plan.infoFrame.count == 20 else {
                throw NiuBLEProjectionError.invalidMetadata
            }
        }
        let now = clock()
        timelineTiming = plan.timing
        overlayFramesProvider = plan.overlayFramesProvider
        if !timelineActive {
            if plan.timing.playInitialization {
                guard let specs = NiuBLEPlayCompatSchedule.initializationSpecs(nowUnix: unixNow()) else {
                    throw NiuBLEProjectionError.invalidTime
                }
                initSpecs = specs
            } else {
                initSpecs = []
            }
            startedAt = now
            timelineActive = true
            failed = false
            nextInitIndex = 0
            nextOverlayAt = plan.timing.overlayCleanupEnabled
                ? now + TimeInterval(plan.timing.overlayFirstMilliseconds) / 1000
                : -1
            overlayQueue.removeAll()
            overlayActive = nil
            overlayFrameIndex = 0
            lastPhotoStartedAt = nil
            lastPhotoChunkCount = 0
            lastPhotoUserIntervalMilliseconds = 0
        }
        job = PhotoJob(plan: plan, submittedAt: now, completion: completion)
        photoStartedAt = nil
        photoNextIndex = 0
        lastChunkCompletionAt = nil
        writtenChunks = 0
        ackGroups = 0
        lastConfirmedThrough = -1
        scheduleWake()
        pump()
    }

    /// Main-confined timer/test pump. Production timers invoke this; deterministic
    /// tests can call it directly after advancing their injected clock.
    func pump() {
        if pumping {
            needsPump = true
            return
        }
        pumping = true
        repeat {
            needsPump = false
            pumpOnce()
        } while needsPump
        pumping = false
    }

    func receiveNotification(_ data: Data) -> Bool {
        guard timelineActive || job != nil else { return false }
        guard !failed else { return false }
        if let reason = codec.rejectionReason(data) {
            let stage = reason.components(separatedBy: " · ").first ?? NiuBLECL("兼容调度")
            fail(stage: stage, reason: reason, kind: .explicitRejection)
            return true
        }
        guard let job else { return false }
        guard let acknowledgement = codec.chunkAcknowledgement(
            data, job.plan.ackGroupSize, job.plan.chunkCount
        ) else { return false }
        func acceptedSource(_ through: Int) -> Bool {
            guard through >= 0, through < job.plan.chunkCount else { return false }
            let inFlightChunk: Int? = inFlight?.kind == .photoChunk ? inFlight?.chunkIndex : nil
            return writtenChunks > through || inFlightChunk == through
        }
        switch acknowledgement {
        case .confirmed(through: let through):
            guard acceptedSource(through) else { return false }
            if through > lastConfirmedThrough {
                lastConfirmedThrough = through
                ackGroups += 1
            }
            return true
        case .missing(through: let through):
            // Incomplete selective ACK must never count as full confirmation.
            return acceptedSource(through)
        case .rejected(through: let through, reason: let reason):
            guard acceptedSource(through) else { return false }
            fail(stage: NiuBLECL("业务回执"), reason: reason, kind: .explicitRejection)
            return true
        }
    }

    /// Explicit stop/cancel: completes an active photo as cancelled, clears all
    /// timers/queued batches and drops late write completions by clearing state.
    func stop(reason: String = NiuBLECL("已取消")) {
        let activeJob = job
        let hadWork = timelineActive || activeJob != nil || inFlight != nil ||
            overlayActive != nil || !overlayQueue.isEmpty || timerCancel != nil
        guard hadWork else { return }
        failed = false
        timelineActive = false
        job = nil
        inFlight = nil
        photoStartedAt = nil
        photoNextIndex = 0
        lastChunkCompletionAt = nil
        lastPhotoStartedAt = nil
        lastPhotoChunkCount = 0
        lastPhotoUserIntervalMilliseconds = 0
        overlayQueue.removeAll()
        overlayActive = nil
        overlayFrameIndex = 0
        overlayFramesProvider = nil
        initSpecs = []
        nextInitIndex = 0
        nextOverlayAt = -1
        cancelTimer()
        cancelWrites()
        if let activeJob {
            activeJob.completion(NiuBLEPlayCompatOutcome(
                completed: false,
                cancelled: true,
                byteCount: activeJob.plan.byteCount,
                chunkCount: activeJob.plan.chunkCount,
                payloadBudget: activeJob.plan.payloadBudget,
                businessConfirmed: false,
                ackGroups: ackGroups,
                writtenChunks: writtenChunks,
                stage: NiuBLECL("已取消"),
                reason: reason,
                failureKind: nil
            ))
        }
        resetPhotoAccounting()
    }

    /// Clears an idle persistent timeline when the projection page/session ends.
    func endTimeline(reason: String = NiuBLECL("投屏会话结束")) {
        if job != nil {
            stop(reason: reason)
            return
        }
        if timelineActive || inFlight != nil || overlayActive != nil || !overlayQueue.isEmpty {
            timelineActive = false
            inFlight = nil
            overlayQueue.removeAll()
            overlayActive = nil
            overlayFrameIndex = 0
            overlayFramesProvider = nil
            initSpecs = []
            nextInitIndex = 0
            nextOverlayAt = -1
            cancelTimer()
            cancelWrites()
        }
        lastPhotoStartedAt = nil
        lastPhotoChunkCount = 0
        lastPhotoUserIntervalMilliseconds = 0
        resetPhotoAccounting()
    }

    private func resetPhotoAccounting() {
        writtenChunks = 0
        ackGroups = 0
        lastConfirmedThrough = -1
    }

    private func cancelTimer() {
        timerGeneration &+= 1
        timerCancel?()
        timerCancel = nil
    }

    private func pumpOnce() {
        guard timelineActive, !failed else { return }
        guard codec.isReady() else {
            if job != nil {
                fail(stage: NiuBLECL("会话失效"),
                     reason: NiuBLECL("车辆授权会话或蓝牙连接已变化"),
                     kind: .sessionEnded)
            } else {
                endTimeline(reason: NiuBLECL("车辆授权会话或蓝牙连接已变化"))
            }
            return
        }
        let now = clock()
        prepareOverlays(now: now)
        if let flight = inFlight {
            if now >= flight.startedAt + writeTimeout {
                fail(stage: flight.stage,
                     reason: NiuBLECL("系统写入超时 · {1}", [String(describing: (flight.stage))]),
                     kind: .systemWrite)
            }
            return
        }
        if let activeJob = job, photoStartedAt != nil {
            dispatchPhotoNext(activeJob, now: now)
            return
        }
        let nextInitDue: TimeInterval? = nextInitIndex < initSpecs.count
            ? startedAt + TimeInterval(initSpecs[nextInitIndex].offsetMilliseconds) / 1000
            : nil
        let overlayHeadDue = overlayQueue.first?.dueAt
        if overlayActive == nil,
           !(timelineTiming.overlayOnlyWhenIdle && job != nil),
           let headDue = overlayHeadDue, headDue <= now,
           nextInitDue == nil || nextInitDue! > now || headDue <= nextInitDue! {
            overlayActive = overlayQueue.removeFirst()
            overlayFrameIndex = 0
        }
        if let active = overlayActive {
            dispatchOverlayNext(active, now: now)
            return
        }
        if let initDue = nextInitDue, now >= initDue {
            dispatchInitFrame(index: nextInitIndex, now: now)
            return
        }
        if let activeJob = job, photoStartedAt == nil, nextInitDue == nil {
            if let allowed = photoAllowedAt(activeJob), now >= allowed {
                dispatchPhotoStart(activeJob, now: now)
                return
            }
        }
        scheduleWake()
    }

    private func prepareOverlays(now: TimeInterval) {
        guard timelineActive, timelineTiming.overlayCleanupEnabled,
              nextOverlayAt >= 0, now >= nextOverlayAt else { return }
        if timelineTiming.overlayOnlyWhenIdle && job != nil { return }
        let due = nextOverlayAt
        let (hour, minute) = localHourMinute()
        let clampedHour = max(0, min(23, hour))
        let clampedMinute = max(0, min(59, minute))
        if timelineTiming.overlayRequiresConfirmedV21Entry && !codec.overlayAllowed() {
            log("兼容调度 · 导航覆盖层清理未写入 · 尚未确认进入图片导航")
        } else if let provider = overlayFramesProvider {
            if let frames = provider(clampedHour, clampedMinute), !frames.isEmpty {
                overlayQueue.append(OverlayBatch(dueAt: due, specs: [], prebuiltFrames: frames))
                log("兼容调度 · 导航覆盖层清理排队 · \(frames.count) 帧")
            }
        } else if let specs = NiuBLEPlayCompatSchedule.overlaySpecs(hour: clampedHour,
                                                                    minute: clampedMinute) {
            overlayQueue.append(OverlayBatch(dueAt: due, specs: specs, prebuiltFrames: nil))
            log("兼容调度 · 导航覆盖层清理排队 · \(specs.count) 帧")
        }
        repeat {
            nextOverlayAt += TimeInterval(timelineTiming.overlayIntervalMilliseconds) / 1000
        } while nextOverlayAt <= now
    }

    private func nextInitDue() -> TimeInterval? {
        guard nextInitIndex < initSpecs.count else { return nil }
        return startedAt + TimeInterval(initSpecs[nextInitIndex].offsetMilliseconds) / 1000
    }

    private func photoAllowedAt(_ activeJob: PhotoJob) -> TimeInterval? {
        guard timelineActive, startedAt >= 0, nextInitIndex >= initSpecs.count else { return nil }
        let timing = activeJob.plan.timing
        let first = max(activeJob.submittedAt,
                        startedAt + TimeInterval(timing.firstImageWaitMilliseconds) / 1000)
        guard let last = lastPhotoStartedAt else { return first }
        let previousChunks = max(1, lastPhotoChunkCount)
        let userInterval = max(lastPhotoUserIntervalMilliseconds,
                               activeJob.plan.userIntervalMilliseconds)
        let interval = timing.startIntervalMilliseconds(
            chunks: previousChunks,
            userIntervalMilliseconds: userInterval,
            backlog: 0
        )
        return max(activeJob.submittedAt, last + TimeInterval(interval) / 1000)
    }

    private func photoNextDue(_ activeJob: PhotoJob) -> TimeInterval? {
        guard let started = photoStartedAt else { return photoAllowedAt(activeJob) }
        let timing = activeJob.plan.timing
        switch photoNextIndex {
        case 0: return photoAllowedAt(activeJob)
        case 1: return started + TimeInterval(timing.infoOffsetMilliseconds) / 1000
        case 2: return started + TimeInterval(timing.firstChunkOffsetMilliseconds) / 1000
        default:
            guard let last = lastChunkCompletionAt else { return started }
            return last + TimeInterval(timing.chunkSpacingMilliseconds) / 1000
        }
    }

    private func scheduleWake() {
        cancelTimer()
        guard timelineActive, !failed else { return }
        let now = clock()
        var next = Double.infinity
        if let flight = inFlight {
            next = flight.startedAt + writeTimeout
        } else if let activeJob = job, photoStartedAt != nil {
            if let due = photoNextDue(activeJob) { next = min(next, due) }
        } else if overlayActive != nil || !overlayQueue.isEmpty {
            // Idle with queued/incomplete cleanup: wake immediately, but still
            // advance only through serial write callbacks (no busy polling).
            next = now
        } else {
            if nextOverlayAt >= 0,
               !(timelineTiming.overlayOnlyWhenIdle && job != nil) {
                next = min(next, nextOverlayAt)
            }
            if let due = nextInitDue() {
                next = min(next, due)
            }
            if let activeJob = job, let allowed = photoAllowedAt(activeJob) {
                next = min(next, allowed)
            }
        }
        guard next.isFinite else { return }
        let generation = timerGeneration
        let delay = max(0, next - now)
        timerCancel = schedule(delay) { [weak self] in
            guard let self, self.timelineActive, !self.failed,
                  self.timerGeneration == generation else { return }
            self.timerCancel = nil
            self.pump()
        }
    }

    private func startFlight(kind: FlightKind,
                             stage: String,
                             frame: Data,
                             initIndex: Int = -1,
                             chunkIndex: Int = -1,
                             now: TimeInterval) {
        nextFlightToken &+= 1
        let token = nextFlightToken
        inFlight = Flight(token: token, kind: kind, stage: stage,
                          initIndex: initIndex, chunkIndex: chunkIndex, startedAt: now)
        scheduleWake()
        sendFrame(frame) { [weak self] result in
            self?.handleWriteCompletion(token: token, result: result)
        }
    }

    private func dispatchInitFrame(index: Int, now: TimeInterval) {
        let spec = initSpecs[index].spec
        do {
            guard let frame = try codec.protectedFrame(spec.header, spec.plaintext) else {
                fail(stage: NiuBLECL("初始化"), reason: NiuBLECL("初始化帧保护失败 · {1}", [String(describing: (spec.label))]))
                return
            }
            startFlight(kind: .initFrame, stage: NiuBLECL("初始化 · {1}", [String(describing: (spec.label))]), frame: frame,
                        initIndex: index, now: now)
        } catch {
            fail(stage: NiuBLECL("初始化"), reason: NiuBLECL("初始化帧保护失败 · {1}", [String(describing: (spec.label))]))
        }
    }

    private func dispatchOverlayNext(_ active: OverlayBatch, now: TimeInterval) {
        let frameCount = active.prebuiltFrames?.count ?? active.specs.count
        guard overlayFrameIndex < frameCount else {
            overlayActive = nil
            overlayFrameIndex = 0
            needsPump = true
            return
        }
        guard codec.overlayAllowed() else {
            overlayActive = nil
            overlayFrameIndex = 0
            overlayQueue.removeAll()
            log("兼容调度 · 导航覆盖层清理已停止 · 未确认进入导航或授权已变化")
            return
        }
        if let prebuiltFrames = active.prebuiltFrames {
            let frame = prebuiltFrames[overlayFrameIndex]
            guard !frame.isEmpty, frame.count <= NiuBLEImageFrame.maximumFrameBytes else {
                fail(stage: NiuBLECL("覆盖层清理"), reason: NiuBLECL("导航覆盖层清理帧无效"))
                return
            }
            startFlight(kind: .overlayFrame, stage: NiuBLECL("导航覆盖层清理"),
                        frame: frame, now: now)
            return
        }
        let spec = active.specs[overlayFrameIndex]
        do {
            guard let frame = try codec.protectedFrame(spec.header, spec.plaintext) else {
                fail(stage: NiuBLECL("覆盖层清理"), reason: NiuBLECL("导航覆盖层清理保护失败"))
                return
            }
            startFlight(kind: .overlayFrame, stage: NiuBLECL("导航覆盖层清理"), frame: frame, now: now)
        } catch {
            fail(stage: NiuBLECL("覆盖层清理"), reason: NiuBLECL("导航覆盖层清理保护失败"))
        }
    }

    private func dispatchPhotoStart(_ activeJob: PhotoJob, now: TimeInterval) {
        photoStartedAt = now
        lastPhotoStartedAt = now
        photoNextIndex = 1
        startFlight(kind: .photoStart, stage: NiuBLECL("开始传输"), frame: activeJob.plan.startFrame, now: now)
    }

    private func dispatchPhotoNext(_ activeJob: PhotoJob, now: TimeInterval) {
        guard let due = photoNextDue(activeJob) else {
            scheduleWake()
            return
        }
        guard now >= due else {
            scheduleWake()
            return
        }
        if photoNextIndex == 1 {
            startFlight(kind: .photoInfo, stage: NiuBLECL("图片信息"), frame: activeJob.plan.infoFrame, now: now)
            return
        }
        let chunkIndex = photoNextIndex - 2
        guard chunkIndex >= 0, chunkIndex < activeJob.plan.chunkCount,
              chunkIndex < activeJob.plan.chunkFrames.count else {
            fail(stage: NiuBLECL("分片发送"), reason: NiuBLECL("分片帧缺失 · 索引 {1}", [String(describing: (chunkIndex))]))
            return
        }
        startFlight(kind: .photoChunk,
                    stage: NiuBLECL("分片 {1}/{2}", [String(describing: (chunkIndex + 1)), String(describing: (activeJob.plan.chunkCount))]),
                    frame: activeJob.plan.chunkFrames[chunkIndex],
                    chunkIndex: chunkIndex,
                    now: now)
    }

    private func handleWriteCompletion(token: Int, result: Result<Void, Error>) {
        guard let flight = inFlight, flight.token == token else { return }
        guard timelineActive, !failed else { return }
        inFlight = nil
        let now = clock()
        switch result {
        case .failure:
            fail(stage: flight.stage,
                 reason: NiuBLECL("系统写入失败 · {1}", [String(describing: (flight.stage))]),
                 kind: .systemWrite)
            return
        case .success:
            break
        }
        switch flight.kind {
        case .initFrame:
            nextInitIndex = flight.initIndex + 1
            log("兼容调度初始化 · \(flight.stage) · 系统写入完成")
        case .overlayFrame:
            overlayFrameIndex += 1
            if let active = overlayActive {
                let frameCount = active.prebuiltFrames?.count ?? active.specs.count
                if overlayFrameIndex >= frameCount {
                    overlayActive = nil
                    overlayFrameIndex = 0
                    log("兼容调度 · 导航覆盖层清理完成 · \(frameCount) 帧")
                }
            }
        case .photoStart:
            break
        case .photoInfo:
            photoNextIndex = 2
        case .photoChunk:
            writtenChunks += 1
            lastChunkCompletionAt = now
            photoNextIndex += 1
            if let activeJob = job, photoNextIndex >= activeJob.plan.chunkCount + 2 {
                completePhoto(activeJob, completed: true, cancelled: false, stage: nil, reason: nil)
                return
            }
        }
        needsPump = true
        scheduleWake()
        pump()
    }

    private func completePhoto(_ activeJob: PhotoJob,
                               completed: Bool,
                               cancelled: Bool,
                               stage: String?,
                               reason: String?) {
        let confirmed = completed && lastConfirmedThrough >= activeJob.plan.chunkCount - 1
        let outcome = NiuBLEPlayCompatOutcome(
            completed: completed,
            cancelled: cancelled,
            byteCount: activeJob.plan.byteCount,
            chunkCount: activeJob.plan.chunkCount,
            payloadBudget: activeJob.plan.payloadBudget,
            businessConfirmed: confirmed,
            ackGroups: ackGroups,
            writtenChunks: writtenChunks,
            stage: stage,
            reason: reason,
            failureKind: nil
        )
        let shouldKeepTimeline = completed && !cancelled && activeJob.plan.persistent
        let previousChunks = max(1, writtenChunks)
        job = nil
        inFlight = nil
        photoStartedAt = nil
        photoNextIndex = 0
        lastChunkCompletionAt = nil
        if !shouldKeepTimeline {
            timelineActive = false
            overlayQueue.removeAll()
            overlayActive = nil
            overlayFrameIndex = 0
            overlayFramesProvider = nil
            initSpecs = []
            nextInitIndex = 0
            nextOverlayAt = -1
            lastPhotoStartedAt = nil
            lastPhotoChunkCount = 0
            lastPhotoUserIntervalMilliseconds = 0
            cancelTimer()
        } else {
            lastPhotoChunkCount = previousChunks
            lastPhotoUserIntervalMilliseconds = activeJob.plan.userIntervalMilliseconds
            scheduleWake()
        }
        resetPhotoAccounting()
        activeJob.completion(outcome)
    }

    private func fail(stage: String, reason: String,
                      kind: NiuBLECompatibilityFailureKind = .frameOrProtocol) {
        guard timelineActive || job != nil || inFlight != nil else { return }
        failed = true
        timelineActive = false
        let activeJob = job
        job = nil
        inFlight = nil
        photoStartedAt = nil
        photoNextIndex = 0
        lastChunkCompletionAt = nil
        lastPhotoStartedAt = nil
        lastPhotoChunkCount = 0
        lastPhotoUserIntervalMilliseconds = 0
        overlayQueue.removeAll()
        overlayActive = nil
        overlayFrameIndex = 0
        overlayFramesProvider = nil
        initSpecs = []
        nextInitIndex = 0
        nextOverlayAt = -1
        cancelTimer()
        cancelWrites()
        log("兼容调度失败 · 阶段：\(stage) · 原因：\(reason) · 已写 \(writtenChunks) 片")
        if let activeJob {
            let outcome = NiuBLEPlayCompatOutcome(
                completed: false,
                cancelled: false,
                byteCount: activeJob.plan.byteCount,
                chunkCount: activeJob.plan.chunkCount,
                payloadBudget: activeJob.plan.payloadBudget,
                businessConfirmed: false,
                ackGroups: ackGroups,
                writtenChunks: writtenChunks,
                stage: stage,
                reason: reason,
                failureKind: kind
            )
            resetPhotoAccounting()
            activeJob.completion(outcome)
        } else {
            resetPhotoAccounting()
        }
    }
}

// MARK: - Per-device transport strategy, profiles and auto-switch policy

/// Strategy selected per associated-device digest, model and actual connected GATT
/// protocol (20/21). Protocol 10 and all other modes keep their existing path.
enum NiuBLETransportStrategy: String, CaseIterable, Codable, Equatable, Sendable {
    case automatic = "auto"
    case standard = "standard"
    case compatible = "compatible"

    var title: String {
        switch self {
        case .automatic: return NiuBLECL("自动")
        case .standard: return NiuBLECL("标准")
        case .compatible: return NiuBLECL("兼容")
        }
    }

    var explanation: String {
        switch self {
        case .automatic:
            return NiuBLECL("按车型默认策略优先：NXT Play 2024、NX/FX 风速 Plus 实连20默认兼容，其余标准；真实持续图片投屏失败时仅同版本自动切换一次。")
        case .standard:
            return NiuBLECL("严格确认、缺片补发，保持 MTU、限长与 21 组内无响应优先。")
        case .compatible:
            return NiuBLECL("按兼容时序写入，不等待业务回执继续传图；未确认会如实显示。")
        }
    }
}

enum NiuBLETransportProfileField: String, CaseIterable, Sendable {
    case protocolVersion
    case compatibilityMaximumJPEGBytes
    case compatibilityFirstImageWaitMilliseconds
    case compatibilityInfoOffsetMilliseconds
    case compatibilityFirstChunkOffsetMilliseconds
    case compatibilityChunkSpacingMilliseconds
    case compatibilityRefreshIntervalMilliseconds
    case businessReceiptTimeoutMilliseconds
    case staticFrameKeepAliveIntervalMilliseconds
    case overlayCleanupIntervalMilliseconds

    static var numericFields: [Self] {
        allCases.filter { $0 != .protocolVersion }
    }

    var title: String {
        switch self {
        case .protocolVersion: return NiuBLECL("实连协议")
        case .compatibilityMaximumJPEGBytes: return NiuBLECL("兼容 JPEG 上限")
        case .compatibilityFirstImageWaitMilliseconds: return NiuBLECL("首图等待")
        case .compatibilityInfoOffsetMilliseconds: return NiuBLECL("信息偏移")
        case .compatibilityFirstChunkOffsetMilliseconds: return NiuBLECL("首片偏移")
        case .compatibilityChunkSpacingMilliseconds: return NiuBLECL("片间隔")
        case .compatibilityRefreshIntervalMilliseconds: return NiuBLECL("刷新间隔")
        case .businessReceiptTimeoutMilliseconds: return NiuBLECL("业务回执超时")
        case .staticFrameKeepAliveIntervalMilliseconds: return NiuBLECL("静止画面保活间隔")
        case .overlayCleanupIntervalMilliseconds: return NiuBLECL("覆盖层清理周期")
        }
    }

    var unit: String {
        switch self {
        case .protocolVersion: return ""
        case .compatibilityMaximumJPEGBytes: return NiuBLECL("字节")
        default: return "ms"
        }
    }

    var range: ClosedRange<Int>? {
        switch self {
        case .protocolVersion: return nil
        case .compatibilityMaximumJPEGBytes: return 1024...9216
        case .compatibilityFirstImageWaitMilliseconds: return 0...10000
        case .compatibilityInfoOffsetMilliseconds: return 0...5000
        case .compatibilityFirstChunkOffsetMilliseconds: return 1...5000
        case .compatibilityChunkSpacingMilliseconds: return 1...1000
        case .compatibilityRefreshIntervalMilliseconds: return 100...60000
        case .businessReceiptTimeoutMilliseconds: return 200...10000
        case .staticFrameKeepAliveIntervalMilliseconds: return 500...60000
        case .overlayCleanupIntervalMilliseconds: return 1000...60000
        }
    }

    var rangeText: String {
        guard let range else { return NiuBLECL("20 或 21") }
        return "\(range.lowerBound)–\(range.upperBound) \(unit)"
    }

    func isValid(_ value: Int) -> Bool {
        range?.contains(value) ?? false
    }

    var invalidMessage: String {
        NiuBLECL("{1}需为 {2}。", [title, rangeText])
    }
}

struct NiuBLETransportProfileValidation: Equatable, Sendable {
    let errors: [NiuBLETransportProfileField: String]

    var isValid: Bool { errors.isEmpty }
    func error(for field: NiuBLETransportProfileField) -> String? { errors[field] }
}

/// Per (device digest, model, live protocol) configuration. None of these
/// values grant authorization or change the connected GATT protocol.
struct NiuBLETransportProfile: Codable, Equatable, Sendable {
    static let supportedProtocolVersions = [20, 21]
    static let jpegSizePresets = [3500, 4096, 6144, 9216]
    static let defaultCompatibilityJPEGBytes = 3500
    static let overlayFirstMilliseconds = 900
    static let maximumJPEGBytes = 9216
    static let minimumJPEGBytes = 1024

    let protocolVersion: Int
    var strategy: NiuBLETransportStrategy
    var rememberedStrategy: NiuBLETransportStrategy?
    var compatibilityConfirmedUsable: Bool
    var autoSwitchOnReceiptTimeout: Bool
    var v21AutoNavigationLifecycle: Bool
    var staticFrameKeepAliveEnabled: Bool
    var staticFrameKeepAliveIntervalMilliseconds: Int
    var overlayCleanupEnabled: Bool
    var overlayCleanupIntervalMilliseconds: Int
    var compatibilityMaximumJPEGBytes: Int
    var compatibilityFirstImageWaitMilliseconds: Int
    var compatibilityInfoOffsetMilliseconds: Int
    var compatibilityFirstChunkOffsetMilliseconds: Int
    var compatibilityChunkSpacingMilliseconds: Int
    var compatibilityRefreshIntervalMilliseconds: Int
    var businessReceiptTimeoutMilliseconds: Int

    init(protocolVersion: Int) {
        self.protocolVersion = protocolVersion
        self.strategy = .automatic
        self.rememberedStrategy = nil
        self.compatibilityConfirmedUsable = false
        self.autoSwitchOnReceiptTimeout = true
        self.v21AutoNavigationLifecycle = false
        self.staticFrameKeepAliveEnabled = false
        self.staticFrameKeepAliveIntervalMilliseconds = 2000
        self.overlayCleanupEnabled = false
        self.overlayCleanupIntervalMilliseconds = 5000
        self.compatibilityMaximumJPEGBytes = Self.defaultCompatibilityJPEGBytes
        self.businessReceiptTimeoutMilliseconds = 4000
        if protocolVersion == 21 {
            self.compatibilityFirstImageWaitMilliseconds = 1000
            self.compatibilityInfoOffsetMilliseconds = 160
            self.compatibilityFirstChunkOffsetMilliseconds = 260
            self.compatibilityChunkSpacingMilliseconds = 18
            self.compatibilityRefreshIntervalMilliseconds = 2000
        } else {
            self.compatibilityFirstImageWaitMilliseconds = 1300
            self.compatibilityInfoOffsetMilliseconds = 150
            self.compatibilityFirstChunkOffsetMilliseconds = 240
            self.compatibilityChunkSpacingMilliseconds = 16
            self.compatibilityRefreshIntervalMilliseconds = 450
        }
    }

    func value(for field: NiuBLETransportProfileField) -> Int {
        switch field {
        case .protocolVersion: return protocolVersion
        case .compatibilityMaximumJPEGBytes: return compatibilityMaximumJPEGBytes
        case .compatibilityFirstImageWaitMilliseconds: return compatibilityFirstImageWaitMilliseconds
        case .compatibilityInfoOffsetMilliseconds: return compatibilityInfoOffsetMilliseconds
        case .compatibilityFirstChunkOffsetMilliseconds: return compatibilityFirstChunkOffsetMilliseconds
        case .compatibilityChunkSpacingMilliseconds: return compatibilityChunkSpacingMilliseconds
        case .compatibilityRefreshIntervalMilliseconds: return compatibilityRefreshIntervalMilliseconds
        case .businessReceiptTimeoutMilliseconds: return businessReceiptTimeoutMilliseconds
        case .staticFrameKeepAliveIntervalMilliseconds: return staticFrameKeepAliveIntervalMilliseconds
        case .overlayCleanupIntervalMilliseconds: return overlayCleanupIntervalMilliseconds
        }
    }

    mutating func setValue(_ value: Int, for field: NiuBLETransportProfileField) {
        switch field {
        case .protocolVersion: break
        case .compatibilityMaximumJPEGBytes: compatibilityMaximumJPEGBytes = value
        case .compatibilityFirstImageWaitMilliseconds: compatibilityFirstImageWaitMilliseconds = value
        case .compatibilityInfoOffsetMilliseconds: compatibilityInfoOffsetMilliseconds = value
        case .compatibilityFirstChunkOffsetMilliseconds: compatibilityFirstChunkOffsetMilliseconds = value
        case .compatibilityChunkSpacingMilliseconds: compatibilityChunkSpacingMilliseconds = value
        case .compatibilityRefreshIntervalMilliseconds: compatibilityRefreshIntervalMilliseconds = value
        case .businessReceiptTimeoutMilliseconds: businessReceiptTimeoutMilliseconds = value
        case .staticFrameKeepAliveIntervalMilliseconds: staticFrameKeepAliveIntervalMilliseconds = value
        case .overlayCleanupIntervalMilliseconds: overlayCleanupIntervalMilliseconds = value
        }
    }

    func validate() -> NiuBLETransportProfileValidation {
        var errors: [NiuBLETransportProfileField: String] = [:]
        if !Self.supportedProtocolVersions.contains(protocolVersion) {
            errors[.protocolVersion] = NiuBLECL("实连协议仅支持 20 或 21。")
        }
        if let rememberedStrategy, rememberedStrategy == .automatic {
            errors[.protocolVersion] = NiuBLECL("记住策略只能为标准、兼容或清空。")
        }
        for field in NiuBLETransportProfileField.numericFields {
            if !(field.isValid(value(for: field))) {
                errors[field] = field.invalidMessage
            }
        }
        if compatibilityFirstChunkOffsetMilliseconds <= compatibilityInfoOffsetMilliseconds,
           errors[.compatibilityFirstChunkOffsetMilliseconds] == nil {
            errors[.compatibilityFirstChunkOffsetMilliseconds] =
                NiuBLECL("信息偏移必须早于首片偏移。")
        }
        return NiuBLETransportProfileValidation(errors: errors)
    }

    var isValid: Bool {
        validate().isValid && (rememberedStrategy.map { $0 != .automatic } ?? true)
    }

    /// Applies the compatibility-specific JPEG ceiling without touching the
    /// existing standard image profile values.
    func applying(to base: NiuAdaptiveNavigationImageProfile,
                         effectiveStrategy: NiuBLETransportStrategy) -> NiuAdaptiveNavigationImageProfile {
        guard effectiveStrategy == .compatible else { return base }
        var result = base
        let clamped = min(NiuBLETransportProfile.maximumJPEGBytes,
                          max(NiuBLETransportProfile.minimumJPEGBytes,
                              compatibilityMaximumJPEGBytes))
        result.maximumFileBytes = min(NiuAdaptiveNavigationImageProfile.maximumImageBytes, clamped)
        return result
    }
}

/// Local-only settings keyed by device digest + model + live GATT protocol.
struct NiuBLETransportProfileStore {
    static let storageKey = "niu.ble.transportProfiles.v1"
    static let modelStorageKey = "niu.ble.transportModelProfiles.v1"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func key(digest: String,
                           model: NiuPhotoModel,
                           protocolVersion: Int) -> String? {
        let cleaned = digest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 128,
              !cleaned.contains("|"),
              NiuBLETransportProfile.supportedProtocolVersions.contains(protocolVersion) else {
            return nil
        }
        return "v1|\(cleaned)|\(model.rawValue)|\(protocolVersion)"
    }

    static func modelKey(model: NiuPhotoModel,
                         protocolVersion: Int) -> String? {
        guard NiuBLETransportProfile.supportedProtocolVersions.contains(protocolVersion) else {
            return nil
        }
        return "m1|\(model.rawValue)|\(protocolVersion)"
    }

    private func loadAll() -> [String: NiuBLETransportProfile] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([String: NiuBLETransportProfile].self, from: data) else {
            return [:]
        }
        return decoded.filter { entry in
            let key = entry.key
            let profile = entry.value
            guard profile.isValid else { return false }
            let parts = key.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0] == "v1",
                  let version = Int(parts[3]) else { return false }
            return version == profile.protocolVersion
        }
    }

    private func writeAll(_ all: [String: NiuBLETransportProfile]) {
        if all.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
            return
        }
        guard let data = try? JSONEncoder().encode(all) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    func profile(for digest: String,
                        model: NiuPhotoModel,
                        protocolVersion: Int) -> NiuBLETransportProfile? {
        guard let key = Self.key(digest: digest, model: model, protocolVersion: protocolVersion) else {
            return nil
        }
        return loadAll()[key]
    }

    /// Model-level defaults shared by every device for one model and protocol.
    private func loadAllModels() -> [String: NiuBLETransportProfile] {
        guard let data = defaults.data(forKey: Self.modelStorageKey),
              let decoded = try? JSONDecoder().decode([String: NiuBLETransportProfile].self, from: data) else {
            return [:]
        }
        return decoded.filter { entry in
            let parts = entry.key.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "m1", let version = Int(parts[2]) else { return false }
            return version == entry.value.protocolVersion && entry.value.isValid
        }
    }

    func modelProfile(for model: NiuPhotoModel,
                      protocolVersion: Int) -> NiuBLETransportProfile? {
        guard let key = Self.modelKey(model: model, protocolVersion: protocolVersion) else { return nil }
        return loadAllModels()[key]
    }

    /// Device override wins; otherwise the model-level default applies.
    func effectiveProfile(for digest: String?,
                          model: NiuPhotoModel,
                          protocolVersion: Int) -> NiuBLETransportProfile? {
        if let digest, !digest.isEmpty,
           let device = profile(for: digest, model: model, protocolVersion: protocolVersion) {
            return device
        }
        return modelProfile(for: model, protocolVersion: protocolVersion)
    }

    @discardableResult
    func saveModel(_ profile: NiuBLETransportProfile,
                   for model: NiuPhotoModel,
                   protocolVersion: Int) -> Bool {
        guard profile.protocolVersion == protocolVersion, profile.isValid,
              let key = Self.modelKey(model: model, protocolVersion: protocolVersion) else {
            return false
        }
        var all = loadAllModels()
        all[key] = profile
        guard let data = try? JSONEncoder().encode(all) else { return false }
        defaults.set(data, forKey: Self.modelStorageKey)
        return true
    }

    func removeModel(for model: NiuPhotoModel, protocolVersion: Int) {
        guard let key = Self.modelKey(model: model, protocolVersion: protocolVersion) else { return }
        var all = loadAllModels()
        guard all.removeValue(forKey: key) != nil else { return }
        if all.isEmpty {
            defaults.removeObject(forKey: Self.modelStorageKey)
        } else if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: Self.modelStorageKey)
        }
    }

    @discardableResult
    func save(_ profile: NiuBLETransportProfile,
                     for digest: String,
                     model: NiuPhotoModel,
                     protocolVersion: Int) -> Bool {
        guard profile.protocolVersion == protocolVersion, profile.isValid,
              let key = Self.key(digest: digest, model: model, protocolVersion: protocolVersion) else {
            return false
        }
        var all = loadAll()
        all[key] = profile
        guard let data = try? JSONEncoder().encode(all) else { return false }
        defaults.set(data, forKey: Self.storageKey)
        return true
    }

    func remove(for digest: String,
                       model: NiuPhotoModel,
                       protocolVersion: Int) {
        guard let key = Self.key(digest: digest, model: model, protocolVersion: protocolVersion) else {
            return
        }
        var all = loadAll()
        guard all.removeValue(forKey: key) != nil else { return }
        writeAll(all)
    }

    func removeAll(for digest: String) {
        let cleaned = digest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 128, !cleaned.contains("|") else { return }
        var all = loadAll()
        let prefix = "v1|\(cleaned)|"
        let before = all.count
        all = all.filter { !$0.key.hasPrefix(prefix) }
        guard all.count != before else { return }
        writeAll(all)
    }
}

struct NiuBLETransportResolution: Equatable, Sendable {
    let requested: NiuBLETransportStrategy
    let effective: NiuBLETransportStrategy
    let reason: String
    let profile: NiuBLETransportProfile
    let usesSavedProfile: Bool
    let compatibilitySupported: Bool
}

extension NiuPhotoModel {
    /// Model-level BLE image protocol preference. It only supplies the default
    /// UI group and the unknown-protocol preview fallback; the negotiated wire
    /// protocol is always kept from the authorized GATT session.
    func defaultBLEProtocolVersion(observed: Int? = nil) -> Int {
        switch self {
        case .play, .nxWindPlus, .fxWindPlus, .nltCiti2025, .nstSport2025, .wind, .fxWind, .fsCiti2026:
            return 20
        case .mtSport2026, .nlCiti2025, .nstCiti2026, .nxt2Citi2026, .nxt2Sport2026, .nxMarathon2026:
            return 21
        case .fxtSport, .nxtSport:
            if let observed, [20, 21].contains(observed) { return observed }
            return 20
        }
    }
}

/// Dedicated Bluetooth-image custom vehicle preset. Kept separate from the
/// Wi-Fi NiuCustomPresetStore so editing BLE protocol/strategy never pollutes
/// Wi-Fi presets or changes the built-in model defaults. `protocolVersion` is a
/// preference/default only; the real GATT protocol stays detected on wire.
struct NiuBLECustomPreset: Codable, Equatable, Sendable {
    let baseModelRaw: String
    var protocolVersion: Int
    var strategy20: NiuBLETransportStrategy?
    var strategy21: NiuBLETransportStrategy?

    init?(baseModel: NiuPhotoModel, protocolVersion: Int,
          strategy20: NiuBLETransportStrategy? = nil,
          strategy21: NiuBLETransportStrategy? = nil) {
        guard [20, 21].contains(protocolVersion) else { return nil }
        self.baseModelRaw = baseModel.rawValue
        self.protocolVersion = protocolVersion
        self.strategy20 = strategy20
        self.strategy21 = strategy21
    }

    var baseModel: NiuPhotoModel? { NiuPhotoModel(rawValue: baseModelRaw) }
    var isValid: Bool { baseModel != nil && [20, 21].contains(protocolVersion) }
    var displayName: String {
        NiuBLECL("{1} 自定义", [baseModel?.title ?? baseModelRaw])
    }

    /// Factory custom source: the model's default Bluetooth generation with the
    /// automatic strategy for that version, so the model preference table stays active.
    static func factoryDefaults(for model: NiuPhotoModel) -> NiuBLECustomPreset? {
        let version = model.defaultBLEProtocolVersion()
        return NiuBLECustomPreset(
            baseModel: model,
            protocolVersion: version,
            strategy20: version == 20 ? .automatic : nil,
            strategy21: version == 21 ? .automatic : nil)
    }

    func strategy(for protocolVersion: Int) -> NiuBLETransportStrategy? {
        switch protocolVersion {
        case 20: return strategy20
        case 21: return strategy21
        default: return nil
        }
    }

    mutating func setStrategy(_ strategy: NiuBLETransportStrategy, for protocolVersion: Int) {
        switch protocolVersion {
        case 20: strategy20 = strategy
        case 21: strategy21 = strategy
        default: break
        }
    }
}

enum NiuBLECustomPresetStore {
    static let listKey = "niu.ble.customPresets.v1"
    static let selectedKey = "niu.ble.selectedCustomPreset.v1"

    static func load(defaults: UserDefaults = .standard) -> [NiuBLECustomPreset] {
        guard let data = defaults.data(forKey: listKey),
              let decoded = try? JSONDecoder().decode([NiuBLECustomPreset].self, from: data) else {
            return []
        }
        var byModel: [String: NiuBLECustomPreset] = [:]
        for record in decoded where record.isValid {
            byModel[record.baseModelRaw] = record
        }
        return NiuPhotoModel.allCases.compactMap { byModel[$0.rawValue] }
    }

    static func record(for model: NiuPhotoModel, defaults: UserDefaults = .standard) -> NiuBLECustomPreset? {
        load(defaults: defaults).first { $0.baseModelRaw == model.rawValue }
    }

    static func active(for model: NiuPhotoModel, defaults: UserDefaults = .standard) -> NiuBLECustomPreset? {
        guard defaults.string(forKey: selectedKey) == model.rawValue,
              let saved = record(for: model, defaults: defaults) else { return nil }
        return saved
    }

    static func selectCustom(for model: NiuPhotoModel, defaults: UserDefaults = .standard) {
        defaults.set(model.rawValue, forKey: selectedKey)
    }

    /// Selecting a built-in model restores the model defaults and clears only
    /// the active custom flag; any saved custom record stays reselectable.
    static func selectBuiltIn(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: selectedKey)
    }

    static func upsert(_ record: NiuBLECustomPreset, defaults: UserDefaults = .standard) {
        guard record.isValid else { return }
        var records = load(defaults: defaults).filter { $0.baseModelRaw != record.baseModelRaw }
        records.append(record)
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: listKey)
        }
    }

    /// Replaces the single custom record for a model with its factory defaults and selects it.
    /// Callers must confirm before invoking this when a record already exists.
    @discardableResult
    static func replaceWithFactoryDefaults(for model: NiuPhotoModel,
                                           defaults: UserDefaults = .standard) -> NiuBLECustomPreset? {
        guard let record = NiuBLECustomPreset.factoryDefaults(for: model) else { return nil }
        upsert(record, defaults: defaults)
        selectCustom(for: model, defaults: defaults)
        return record
    }

    static func remove(for model: NiuPhotoModel, defaults: UserDefaults = .standard) {
        let records = load(defaults: defaults).filter { $0.baseModelRaw != model.rawValue }
        if records.isEmpty {
            defaults.removeObject(forKey: listKey)
        } else if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: listKey)
        }
        if defaults.string(forKey: selectedKey) == model.rawValue {
            defaults.removeObject(forKey: selectedKey)
        }
    }

    /// A version edit on a built-in model creates/selects a custom preset based
    /// on that model; the same tap or an already-equivalent value is a no-op.
    @discardableResult
    static func selectProtocolVersion(_ version: Int, for model: NiuPhotoModel,
                                      defaultVersion: Int? = nil,
                                      defaults: UserDefaults = .standard) -> NiuBLECustomPreset? {
        guard [20, 21].contains(version) else { return nil }
        if let active = active(for: model, defaults: defaults) {
            guard active.protocolVersion != version else { return active }
            var updated = active
            updated.protocolVersion = version
            upsert(updated, defaults: defaults)
            return updated
        }
        let fallback = defaultVersion.flatMap { [20, 21].contains($0) ? $0 : nil }
            ?? model.defaultBLEProtocolVersion()
        guard fallback != version else { return nil }
        guard let record = NiuBLECustomPreset(baseModel: model, protocolVersion: version) else { return nil }
        upsert(record, defaults: defaults)
        selectCustom(for: model, defaults: defaults)
        return record
    }

    /// Confirmation for a real connected vehicle dashboard whose measured GATT
    /// protocol differs from the explicitly selected Bluetooth 20/21 version.
    @discardableResult
    static func adoptMeasuredProtocolVersion(_ version: Int, for model: NiuPhotoModel,
                                             defaults: UserDefaults = .standard) -> NiuBLECustomPreset? {
        guard [20, 21].contains(version) else { return nil }
        var record: NiuBLECustomPreset
        if let active = active(for: model, defaults: defaults) {
            record = active
            record.protocolVersion = version
        } else {
            guard let created = NiuBLECustomPreset(baseModel: model, protocolVersion: version) else {
                return nil
            }
            record = created
        }
        record.setStrategy(.automatic, for: version)
        upsert(record, defaults: defaults)
        selectCustom(for: model, defaults: defaults)
        return record
    }

    /// A strategy edit on a built-in model creates/selects a custom preset;
    /// selecting the already displayed strategy is a no-op and never creates a
    /// custom vehicle. While a custom is active, edits update the same record.
    @discardableResult
    static func selectStrategy(_ strategy: NiuBLETransportStrategy,
                               protocolVersion: Int,
                               for model: NiuPhotoModel,
                               currentStrategy: NiuBLETransportStrategy,
                               defaultVersion: Int? = nil,
                               defaults: UserDefaults = .standard) -> NiuBLECustomPreset? {
        guard [20, 21].contains(protocolVersion), currentStrategy != strategy else { return nil }
        if let active = active(for: model, defaults: defaults) {
            guard active.strategy(for: protocolVersion) != strategy else { return active }
            var updated = active
            updated.setStrategy(strategy, for: protocolVersion)
            upsert(updated, defaults: defaults)
            return updated
        }
        let fallback = defaultVersion.flatMap { [20, 21].contains($0) ? $0 : nil }
            ?? model.defaultBLEProtocolVersion()
        guard protocolVersion == fallback,
              var record = NiuBLECustomPreset(baseModel: model, protocolVersion: fallback) else { return nil }
        record.setStrategy(strategy, for: protocolVersion)
        upsert(record, defaults: defaults)
        selectCustom(for: model, defaults: defaults)
        return record
    }
}

/// One-tap setup: platform-neutral choices and safety gates kept pure so the
/// smoke target can verify vehicle/device/config matching without UI or radio.
enum NiuQuickSetupMode: String, Codable, Equatable, Sendable {
    case compatibleWiFi
    case instrumentWiFi
    case niuBLE

    /// Compatible Wi-Fi requests the Bluetooth-assisted dashboard AP;
    /// plain instrument Wi-Fi joins the dashboard hotspot directly.
    var dashboardAP: Bool { self == .compatibleWiFi }
}

/// Four user-visible clues. Manual selection is authoritative; capability
/// hints and model names never choose a mode on the user's behalf.
enum NiuQuickSetupClue: String, CaseIterable, Codable, Equatable, Sendable {
    case compatibleWiFi
    case phoneHotspot
    case instrumentWiFi
    case wifiDirect
    case bluetoothImage

    /// iOS has no Android phone-hotspot mode; that clue maps to compatible
    /// Wi-Fi only after explicit user confirmation in the UI. iOS also has no
    /// native P2P: Wi-Fi Direct maps to manual-join dashboard Wi-Fi only after
    /// explicit confirmation.
    var mode: NiuQuickSetupMode {
        switch self {
        case .compatibleWiFi, .phoneHotspot: return .compatibleWiFi
        case .instrumentWiFi, .wifiDirect: return .instrumentWiFi
        case .bluetoothImage: return .niuBLE
        }
    }

    var requiresCompatibleWiFiConfirmation: Bool { self == .phoneHotspot }
    var requiresManualDirectJoinConfirmation: Bool { self == .wifiDirect }
    var requiresIOSFallbackConfirmation: Bool {
        self == .phoneHotspot || self == .wifiDirect
    }
}

enum NiuQuickSetupIdentity {
    static func isSHA256(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        let allowed = CharacterSet(charactersIn: "0123456789abcdef")
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Only a hash of the saved dashboard digest is persisted; raw digests stay
    /// in the existing local preset store and are never copied into this link.
    static func deviceFingerprint(for digest: String) -> String? {
        let clean = digest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.utf16.count <= 512 else { return nil }
        let hash = SHA256.hash(data: Data("carkit.niu.quick-setup.device.v1:\(clean)".utf8))
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    /// Plain instrument Wi-Fi links to the bound dashboard network by hash;
    /// the raw SSID stays in the existing Wi-Fi preset/history store.
    static func wifiNetworkFingerprint(for ssid: String) -> String? {
        let clean = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.utf16.count <= 512 else { return nil }
        let hash = SHA256.hash(data: Data("carkit.niu.quick-setup.wifi.v1:\(clean)".utf8))
        return hash.map { String(format: "%02x", $0) }.joined()
    }
}

struct NiuQuickSetupAssociation: Codable, Equatable, Sendable {
    let vehicleFingerprint: String
    let modelRawValue: String
    let mode: NiuQuickSetupMode
    let wifiCustomPresetID: String?
    let bleBaseModelRaw: String?
    let bleProtocolVersion: Int?
    let deviceFingerprint: String?
    let wifiNetworkFingerprint: String?

    init?(vehicleFingerprint: String,
          model: NiuPhotoModel,
          mode: NiuQuickSetupMode,
          wifiCustomPresetID: String? = nil,
          bleBaseModelRaw: String? = nil,
          bleProtocolVersion: Int? = nil,
          deviceFingerprint: String? = nil,
          wifiNetworkFingerprint: String? = nil) {
        guard NiuQuickSetupIdentity.isSHA256(vehicleFingerprint) else { return nil }
        switch mode {
        case .compatibleWiFi:
            guard let id = wifiCustomPresetID, UUID(uuidString: id) != nil,
                  bleBaseModelRaw == nil, bleProtocolVersion == nil,
                  let deviceFingerprint, NiuQuickSetupIdentity.isSHA256(deviceFingerprint),
                  wifiNetworkFingerprint == nil else { return nil }
        case .instrumentWiFi:
            guard let id = wifiCustomPresetID, UUID(uuidString: id) != nil,
                  bleBaseModelRaw == nil, bleProtocolVersion == nil,
                  deviceFingerprint == nil,
                  let wifiNetworkFingerprint,
                  NiuQuickSetupIdentity.isSHA256(wifiNetworkFingerprint) else { return nil }
        case .niuBLE:
            guard let base = bleBaseModelRaw,
                  NiuPhotoModel(rawValue: base) != nil,
                  base == model.rawValue,
                  wifiCustomPresetID == nil, wifiNetworkFingerprint == nil,
                  let deviceFingerprint, NiuQuickSetupIdentity.isSHA256(deviceFingerprint),
                  let version = bleProtocolVersion,
                  [20, 21].contains(version) else { return nil }
        }
        self.vehicleFingerprint = vehicleFingerprint
        self.modelRawValue = model.rawValue
        self.mode = mode
        self.wifiCustomPresetID = wifiCustomPresetID
        self.bleBaseModelRaw = bleBaseModelRaw
        self.bleProtocolVersion = bleProtocolVersion
        self.deviceFingerprint = deviceFingerprint
        self.wifiNetworkFingerprint = wifiNetworkFingerprint
    }

    var isValid: Bool {
        guard NiuQuickSetupIdentity.isSHA256(vehicleFingerprint),
              NiuPhotoModel(rawValue: modelRawValue) != nil else { return false }
        switch mode {
        case .compatibleWiFi:
            guard let id = wifiCustomPresetID, UUID(uuidString: id) != nil,
                  bleBaseModelRaw == nil, bleProtocolVersion == nil,
                  let deviceFingerprint, NiuQuickSetupIdentity.isSHA256(deviceFingerprint),
                  wifiNetworkFingerprint == nil else { return false }
        case .instrumentWiFi:
            guard let id = wifiCustomPresetID, UUID(uuidString: id) != nil,
                  bleBaseModelRaw == nil, bleProtocolVersion == nil,
                  deviceFingerprint == nil,
                  let wifiNetworkFingerprint,
                  NiuQuickSetupIdentity.isSHA256(wifiNetworkFingerprint) else { return false }
        case .niuBLE:
            guard let base = bleBaseModelRaw,
                  NiuPhotoModel(rawValue: base) != nil,
                  base == modelRawValue,
                  wifiCustomPresetID == nil, wifiNetworkFingerprint == nil,
                  let deviceFingerprint, NiuQuickSetupIdentity.isSHA256(deviceFingerprint),
                  let version = bleProtocolVersion,
                  [20, 21].contains(version) else { return false }
        }
        return true
    }
}

enum NiuQuickSetupStore {
    static let listKey = "niu.quickSetup.associations.v1"

    static func load(defaults: UserDefaults = .standard) -> [NiuQuickSetupAssociation] {
        guard let data = defaults.data(forKey: listKey),
              let decoded = try? JSONDecoder().decode([NiuQuickSetupAssociation].self, from: data) else {
            return []
        }
        var byVehicle: [String: NiuQuickSetupAssociation] = [:]
        for item in decoded where item.isValid {
            byVehicle[item.vehicleFingerprint] = item
        }
        return byVehicle.values.sorted { $0.vehicleFingerprint < $1.vehicleFingerprint }
    }

    static func record(for vehicleFingerprint: String,
                       defaults: UserDefaults = .standard) -> NiuQuickSetupAssociation? {
        guard NiuQuickSetupIdentity.isSHA256(vehicleFingerprint) else { return nil }
        return load(defaults: defaults).first { $0.vehicleFingerprint == vehicleFingerprint }
    }

    @discardableResult
    static func upsert(_ association: NiuQuickSetupAssociation,
                       defaults: UserDefaults = .standard) -> Bool {
        guard association.isValid else { return false }
        var values = load(defaults: defaults)
        values.removeAll { $0.vehicleFingerprint == association.vehicleFingerprint }
        values.append(association)
        guard let data = try? JSONEncoder().encode(values) else { return false }
        defaults.set(data, forKey: listKey)
        return true
    }

    static func remove(vehicleFingerprint: String, defaults: UserDefaults = .standard) {
        guard NiuQuickSetupIdentity.isSHA256(vehicleFingerprint) else { return }
        let values = load(defaults: defaults).filter { $0.vehicleFingerprint != vehicleFingerprint }
        if values.isEmpty {
            defaults.removeObject(forKey: listKey)
        } else if let data = try? JSONEncoder().encode(values) {
            defaults.set(data, forKey: listKey)
        }
    }
}

/// A Bluetooth device matches the current vehicle only through an exact peer
/// binding. A shared photo model or a local association hint is not enough.
enum NiuQuickSetupDevicePolicy {
    static func isExactBinding(boundPeerDigest: String?, selectedDigest: String?) -> Bool {
        guard let bound = boundPeerDigest?.trimmingCharacters(in: .whitespacesAndNewlines),
              let selected = selectedDigest?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bound.isEmpty, !selected.isEmpty else { return false }
        return bound == selected
    }

    static func matchesVehicle(boundPeerDigest: String?, savedDigest: String) -> Bool {
        isExactBinding(boundPeerDigest: boundPeerDigest, selectedDigest: savedDigest)
    }

    /// BLE setup only uses the selected device's own last measured GATT 20/21,
    /// never the account credential protocol or the model's reference value.
    static func measuredProtocol(lastProtocol: Int?, matchesVehicle: Bool) -> Int? {
        guard matchesVehicle, let value = lastProtocol, [20, 21].contains(value) else { return nil }
        return value
    }
}

struct NiuQuickSetupReuseEvidence: Equatable, Sendable {
    let configurationValid: Bool
    let bindingMatchesVehicle: Bool
    let bleProtocolMatches: Bool
}

enum NiuQuickSetupReuseDecision: Equatable, Sendable {
    case none
    case reuse(NiuQuickSetupAssociation)
    case stale(NiuQuickSetupAssociation)
    case conflict
}

enum NiuQuickSetupReusePolicy {
    /// A BLE custom preset is reusable only when it explicitly stores the
    /// automatic strategy for the measured protocol; nil must not inherit a
    /// previously saved manual strategy.
    static func bleCustomPresetIsReusable(strategy: NiuBLETransportStrategy?,
                                          protocolVersion: Int,
                                          expectedVersion: Int) -> Bool {
        protocolVersion == expectedVersion && strategy == .automatic
    }

    /// Explicit confirmation is required when quick setup would replace an
    /// existing custom preset of another version or the explicitly selected
    /// single-version built-in model differs from the measured protocol.
    static func requiresExplicitReplacement(existingRecord: NiuBLECustomPreset?,
                                            selectedExplicitVersion: Int?,
                                            measuredVersion: Int) -> Bool {
        guard [20, 21].contains(measuredVersion) else { return false }
        if let existingRecord {
            return existingRecord.protocolVersion != measuredVersion
        }
        return selectedExplicitVersion.map { $0 != measuredVersion } ?? false
    }

    static func resolve(associations: [NiuQuickSetupAssociation],
                        vehicleFingerprint: String,
                        evidence: (NiuQuickSetupAssociation) -> NiuQuickSetupReuseEvidence) -> NiuQuickSetupReuseDecision {
        let matching = associations.filter { $0.vehicleFingerprint == vehicleFingerprint }
        guard !matching.isEmpty else { return .none }
        var distinct: [NiuQuickSetupAssociation] = []
        for item in matching where !distinct.contains(item) {
            distinct.append(item)
        }
        guard distinct.count == 1, let association = distinct.first else { return .conflict }
        let checked = evidence(association)
        var valid = association.isValid && checked.configurationValid && checked.bindingMatchesVehicle
        if association.mode == .niuBLE {
            valid = valid && checked.bleProtocolMatches
        }
        return valid ? .reuse(association) : .stale(association)
    }
}

enum NiuQuickSetupSaveBlocker: Equatable, Sendable {
    case busy
    case vehicleUnavailable
    case vehicleChanged
    case deviceMissing
    case deviceMismatch
    case protocolUnrecognized
    case wifiNetworkMissing
    case modeConfirmationRequired
}

struct NiuQuickSetupSaveContext: Equatable, Sendable {
    let editable: Bool
    let running: Bool
    let waitingForNetwork: Bool
    let independentCasting: Bool
    let expectedVehicleFingerprint: String
    let currentVehicleFingerprint: String?
    let devicePresent: Bool
    let deviceMatchesVehicle: Bool
    let wifiNetworkPresent: Bool
    let observedProtocol: Int?
    let mode: NiuQuickSetupMode
}

enum NiuQuickSetupSavePolicy {
    static func blocker(for context: NiuQuickSetupSaveContext) -> NiuQuickSetupSaveBlocker? {
        if context.running || context.waitingForNetwork || context.independentCasting || !context.editable {
            return .busy
        }
        guard let current = context.currentVehicleFingerprint,
              NiuQuickSetupIdentity.isSHA256(current),
              NiuQuickSetupIdentity.isSHA256(context.expectedVehicleFingerprint) else {
            return .vehicleUnavailable
        }
        guard current == context.expectedVehicleFingerprint else { return .vehicleChanged }
        switch context.mode {
        case .instrumentWiFi:
            guard context.wifiNetworkPresent else { return .wifiNetworkMissing }
        case .compatibleWiFi:
            guard context.devicePresent else { return .deviceMissing }
            guard context.deviceMatchesVehicle else { return .deviceMismatch }
        case .niuBLE:
            guard context.devicePresent else { return .deviceMissing }
            guard context.deviceMatchesVehicle else { return .deviceMismatch }
            guard let observed = context.observedProtocol, [20, 21].contains(observed) else {
                return .protocolUnrecognized
            }
        }
        return nil
    }
}

enum NiuQuickSetupRecommendationPolicy {
    /// Account `wifi_navigation=true` hides the Bluetooth-image option. Unknown or
    /// false keeps every clue available.
    static func allows(_ clue: NiuQuickSetupClue, accountWifiNavigation: Bool) -> Bool {
        !(accountWifiNavigation && clue == .bluetoothImage)
    }

    static func visibleClues(accountWifiNavigation: Bool) -> [NiuQuickSetupClue] {
        NiuQuickSetupClue.allCases.filter { allows($0, accountWifiNavigation: accountWifiNavigation) }
    }

    /// Recommendations are optional hints. Manual selection always wins; an
    /// ambiguous generic Wi-Fi capability never picks one of the Wi-Fi clues.
    /// A reliable match for this vehicle wins; otherwise an account that declares
    /// Wi-Fi navigation points at Dashboard Wi-Fi only as a hint. Bluetooth image
    /// is never recommended or retained when the account declares Wi-Fi navigation.
    static func recommend(localCapability: String?,
                          hasActiveBLEPreset: Bool,
                          hasActiveCompatibleWiFiPreset: Bool,
                          hasActiveInstrumentWiFiPreset: Bool,
                          accountWifiNavigation: Bool = false) -> NiuQuickSetupClue? {
        if accountWifiNavigation {
            let wifiCount = [hasActiveCompatibleWiFiPreset,
                             hasActiveInstrumentWiFiPreset].filter { $0 }.count
            guard wifiCount <= 1 else { return nil }
            if hasActiveCompatibleWiFiPreset { return .compatibleWiFi }
            if hasActiveInstrumentWiFiPreset { return .instrumentWiFi }
            return .instrumentWiFi
        }
        let activeCount = [hasActiveBLEPreset, hasActiveCompatibleWiFiPreset,
                           hasActiveInstrumentWiFiPreset].filter { $0 }.count
        guard activeCount <= 1 else { return nil }
        if hasActiveBLEPreset { return .bluetoothImage }
        if hasActiveCompatibleWiFiPreset { return .compatibleWiFi }
        if hasActiveInstrumentWiFiPreset { return .instrumentWiFi }
        switch localCapability {
        case "bleImage", "bleDirection": return .bluetoothImage
        default: return nil
        }
    }
}

enum NiuQuickSetupClueResolution: Equatable, Sendable {
    static func mode(for clue: NiuQuickSetupClue) -> NiuQuickSetupMode { clue.mode }

    /// iOS never silently turns the Android phone-hotspot clue into compatible
    /// Wi-Fi, nor the Wi-Fi Direct clue into manual-join dashboard Wi-Fi:
    /// confirmation is required, otherwise the user can go back.
    static func mode(for clue: NiuQuickSetupClue,
                     confirmedIOSFallback: Bool) -> NiuQuickSetupMode? {
        if clue.requiresIOSFallbackConfirmation {
            return confirmedIOSFallback ? clue.mode : nil
        }
        return clue.mode
    }
}

enum NiuBLETransportStrategyResolver {
    /// Built-in/models' automatic starting preference by model and live GATT
    /// version. Previously remembered values never change this priority.
    static func defaultAutomaticStrategy(model: NiuPhotoModel,
                                         liveProtocolVersion: Int) -> NiuBLETransportStrategy {
        if liveProtocolVersion == 20,
           model == .play || model == .nxWindPlus || model == .fxWindPlus {
            return .compatible
        }
        return .standard
    }

    static func resolve(profile savedProfile: NiuBLETransportProfile?,
                               model: NiuPhotoModel,
                               liveProtocolVersion: Int,
                               customStrategy: NiuBLETransportStrategy? = nil) -> NiuBLETransportResolution {
        let supported = NiuBLETransportProfile.supportedProtocolVersions.contains(liveProtocolVersion)
        let stored: NiuBLETransportProfile? = {
            guard supported, let savedProfile,
                  savedProfile.protocolVersion == liveProtocolVersion,
                  savedProfile.isValid else { return nil }
            return savedProfile
        }()
        let base = stored ?? NiuBLETransportProfile(protocolVersion: supported ? liveProtocolVersion : 20)
        guard supported else {
            return NiuBLETransportResolution(
                requested: .automatic,
                effective: .standard,
                reason: NiuBLECL("协议 {1} 不受投屏方式策略影响，沿用现有逻辑。",
                                 [String(describing: (liveProtocolVersion))]),
                profile: base,
                usesSavedProfile: false,
                compatibilitySupported: false)
        }
        let requested = customStrategy ?? stored?.strategy ?? .automatic
        var effectiveProfile = base
        effectiveProfile.strategy = requested
        let effective: NiuBLETransportStrategy
        let reason: String
        switch requested {
        case .standard:
            effective = .standard
            reason = NiuBLECL("手动选择标准。")
        case .compatible:
            effective = .compatible
            reason = NiuBLECL("手动选择兼容（试验）。")
        case .automatic:
            let preferred = defaultAutomaticStrategy(model: model, liveProtocolVersion: liveProtocolVersion)
            effective = preferred
            if preferred == .compatible {
                reason = model == .play
                    ? NiuBLECL("自动 · NXT Play 2024 实连20默认兼容。")
                    : NiuBLECL("自动 · \(model.title) 实连20默认兼容（08 参数）。")
            } else if liveProtocolVersion == 21,
                      (model == .nxt2Citi2026 || model == .nxt2Sport2026) {
                reason = NiuBLECL("自动 · NXT2 2026 实连21主线慢节奏 + 标准。")
            } else if liveProtocolVersion == 21, model == .nxMarathon2026 {
                reason = NiuBLECL("自动 · NX 马拉松 2026 实连21主线慢节奏 + 标准。")
            } else {
                reason = NiuBLECL("自动 · 标准。")
            }
        }
        return NiuBLETransportResolution(
            requested: requested,
            effective: effective,
            reason: reason,
            profile: effectiveProfile,
            usesSavedProfile: stored != nil,
            compatibilitySupported: true)
    }
}

/// Pure confirmation policy for selected Bluetooth 20/21 version vs. the live
/// measured GATT version of the currently connected vehicle dashboard.
struct NiuBLEVersionMismatch: Equatable {
    let model: NiuPhotoModel
    let selectedVersion: Int
    let measuredVersion: Int
    let isCustomPreset: Bool
}

enum NiuBLEVersionSwitchPolicy {
    static let promptTitle = NiuBLECL("仪表蓝牙版本不一致")
    static let rejectButtonTitle = NiuBLECL("保持当前选项")

    /// A built-in single-version model has an explicit version; the two
    /// dual-version Sport models follow the measurement and never prompt.
    /// An active custom preset explicitly stores its selected version.
    static func explicitlySelectedProtocolVersion(model: NiuPhotoModel,
                                                  custom: NiuBLECustomPreset?) -> Int? {
        if let custom {
            return [20, 21].contains(custom.protocolVersion) ? custom.protocolVersion : nil
        }
        switch model {
        case .fxtSport, .nxtSport:
            return nil
        default:
            let version = model.defaultBLEProtocolVersion()
            return [20, 21].contains(version) ? version : nil
        }
    }

    static func mismatch(model: NiuPhotoModel,
                         custom: NiuBLECustomPreset?,
                         measuredVersion: Int?,
                         isCurrentVehicleSession: Bool) -> NiuBLEVersionMismatch? {
        guard isCurrentVehicleSession,
              let measuredVersion,
              [20, 21].contains(measuredVersion),
              let selectedVersion = explicitlySelectedProtocolVersion(model: model, custom: custom),
              selectedVersion != measuredVersion else { return nil }
        return NiuBLEVersionMismatch(model: model,
                                     selectedVersion: selectedVersion,
                                     measuredVersion: measuredVersion,
                                     isCustomPreset: custom != nil)
    }

    static func targetTitle(measuredVersion: Int) -> String {
        NiuBLECL("蓝牙 {1} · 自动", [String(measuredVersion)])
    }

    static func confirmationMessage(selectedVersion: Int, measuredVersion: Int) -> String {
        NiuBLECL("当前所选版本为「蓝牙 {1}」，但本次连接的本车仪表实测为「蓝牙 {2}」。\n\n是否切换到「蓝牙 {3} · 自动」？确认后将保留原内置车型，按蓝牙自定义机制使用实测版本并将该版策略设为自动；选择「保持当前选项」将保留原配置并停止此次发送。",
                 [String(selectedVersion), String(measuredVersion), String(measuredVersion)])
    }

    static func confirmButtonTitle(measuredVersion: Int) -> String {
        NiuBLECL("切换到蓝牙 {1} · 自动", [String(measuredVersion)])
    }

    /// Revalidation after model selection: the same concrete model/custom
    /// selection and the same live measured GATT version must still be present.
    static func selectionStillMatches(expectedMismatch: NiuBLEVersionMismatch,
                                      expectedCustom: NiuBLECustomPreset?,
                                      currentModel: NiuPhotoModel,
                                      currentCustom: NiuBLECustomPreset?,
                                      currentMeasuredVersion: Int?) -> Bool {
        guard currentModel == expectedMismatch.model,
              currentCustom == expectedCustom,
              let currentMeasuredVersion,
              currentMeasuredVersion == expectedMismatch.measuredVersion else { return false }
        return mismatch(model: currentModel,
                        custom: currentCustom,
                        measuredVersion: currentMeasuredVersion,
                        isCurrentVehicleSession: true) == expectedMismatch
    }
}

/// Timing and framing choices derived from a saved profile for compatibility
/// mode. Play 20 keeps its verified initialization/overlay timeline; other 20
/// sessions reuse only the photo schedule and 21 uses authorized v21 frames.
struct NiuBLECompatibilityTiming: Equatable, Sendable {
    let playInitialization: Bool
    let firstImageWaitMilliseconds: Int
    let infoOffsetMilliseconds: Int
    let firstChunkOffsetMilliseconds: Int
    let chunkSpacingMilliseconds: Int
    let refreshIntervalMilliseconds: Int
    let chunkTargetInterval: Bool
    let overlayCleanupEnabled: Bool
    let overlayFirstMilliseconds: Int
    let overlayIntervalMilliseconds: Int
    let overlayRequiresConfirmedV21Entry: Bool
    let overlayOnlyWhenIdle: Bool
    let writeTimeoutMilliseconds: Int

    static let play20 = NiuBLECompatibilityTiming(
        playInitialization: true,
        firstImageWaitMilliseconds: NiuBLEPlayCompatSchedule.firstImageDelayMilliseconds,
        infoOffsetMilliseconds: NiuBLEPlayCompatSchedule.infoOffsetMilliseconds,
        firstChunkOffsetMilliseconds: NiuBLEPlayCompatSchedule.firstChunkOffsetMilliseconds,
        chunkSpacingMilliseconds: NiuBLEPlayCompatSchedule.chunkSpacingMilliseconds,
        refreshIntervalMilliseconds: 450,
        chunkTargetInterval: true,
        overlayCleanupEnabled: true,
        overlayFirstMilliseconds: NiuBLEPlayCompatSchedule.overlayFirstMilliseconds,
        overlayIntervalMilliseconds: NiuBLEPlayCompatSchedule.overlayIntervalMilliseconds,
        overlayRequiresConfirmedV21Entry: false,
        overlayOnlyWhenIdle: false,
        writeTimeoutMilliseconds: 4000)

    static func make(profile: NiuBLETransportProfile,
                            model: NiuPhotoModel,
                            liveProtocolVersion: Int) -> NiuBLECompatibilityTiming? {
        guard profile.protocolVersion == liveProtocolVersion,
              profile.isValid,
              NiuBLETransportProfile.supportedProtocolVersions.contains(liveProtocolVersion) else {
            return nil
        }
        let isPlay20 = model == .play && liveProtocolVersion == 20
        let is21 = liveProtocolVersion == 21
        return NiuBLECompatibilityTiming(
            playInitialization: isPlay20,
            firstImageWaitMilliseconds: profile.compatibilityFirstImageWaitMilliseconds,
            infoOffsetMilliseconds: profile.compatibilityInfoOffsetMilliseconds,
            firstChunkOffsetMilliseconds: profile.compatibilityFirstChunkOffsetMilliseconds,
            chunkSpacingMilliseconds: profile.compatibilityChunkSpacingMilliseconds,
            refreshIntervalMilliseconds: profile.compatibilityRefreshIntervalMilliseconds,
            chunkTargetInterval: liveProtocolVersion == 20,
            overlayCleanupEnabled: isPlay20 || (is21 && profile.overlayCleanupEnabled),
            overlayFirstMilliseconds: NiuBLETransportProfile.overlayFirstMilliseconds,
            overlayIntervalMilliseconds: isPlay20
                ? NiuBLEPlayCompatSchedule.overlayIntervalMilliseconds
                : profile.overlayCleanupIntervalMilliseconds,
            overlayRequiresConfirmedV21Entry: is21,
            overlayOnlyWhenIdle: is21,
            writeTimeoutMilliseconds: profile.businessReceiptTimeoutMilliseconds)
    }

    func withNavigationPromptScheduling() -> NiuBLECompatibilityTiming {
        NiuBLECompatibilityTiming(
            playInitialization: playInitialization,
            firstImageWaitMilliseconds: firstImageWaitMilliseconds,
            infoOffsetMilliseconds: infoOffsetMilliseconds,
            firstChunkOffsetMilliseconds: firstChunkOffsetMilliseconds,
            chunkSpacingMilliseconds: chunkSpacingMilliseconds,
            refreshIntervalMilliseconds: refreshIntervalMilliseconds,
            chunkTargetInterval: chunkTargetInterval,
            overlayCleanupEnabled: true,
            overlayFirstMilliseconds: NiuBLEPlayCompatSchedule.overlayFirstMilliseconds,
            overlayIntervalMilliseconds: 1_000,
            overlayRequiresConfirmedV21Entry: false,
            overlayOnlyWhenIdle: overlayOnlyWhenIdle,
            writeTimeoutMilliseconds: writeTimeoutMilliseconds)
    }

    func startIntervalMilliseconds(chunks: Int,
                                          userIntervalMilliseconds: Int,
                                          backlog: Int = 0) -> Int {
        let base: Int
        if chunkTargetInterval {
            let target = NiuBLEPlayCompatSchedule.targetStartIntervalMilliseconds(chunks: chunks)
            base = max(max(0, userIntervalMilliseconds), max(refreshIntervalMilliseconds, target))
        } else {
            base = max(max(0, userIntervalMilliseconds), max(0, refreshIntervalMilliseconds))
        }
        guard chunkTargetInterval,
              backlog > NiuBLEPlayCompatSchedule.backlogThreshold else { return base }
        return base + NiuBLEPlayCompatSchedule.backlogExtraMilliseconds
    }
}

/// Protocol 21 overlay cleanup reuses the verified Play cleanup block data but
/// sends it as four ordinary 0x02 navigation-field frames. It is only invoked
/// by an explicitly enabled compatibility session after confirmed navigation entry.
enum NiuBLECompatOverlay21 {
    static let command: UInt8 = 0x02
    static let frameCount = 4
    static let chunkLength = 16

    static func frames(hour: Int, minute: Int) -> [Data]? {
        guard let plaintext = NiuBLEPlayCompatSchedule.overlayPlaintext(hour: hour, minute: minute) else {
            return nil
        }
        let bytes = [UInt8](plaintext)
        guard bytes.count == frameCount * chunkLength else { return nil }
        return (0..<frameCount).map { index in
            let start = index * chunkLength
            let payload = Array(bytes[start..<(start + chunkLength)])
            return NiuBLEPhotoNavigationEntryFrame.bigFrame(command: command, payload: payload)
        }
    }
}

/// Structured evidence from one standard transfer used only by the automatic
/// switch policy. A system write completion is never a business confirmation.
struct NiuBLEReceiptTimeoutEvidence: Equatable, Sendable {
    let timedOut: Bool
    let startWriteCompleted: Bool
    let infoWriteCompleted: Bool
    let tailWriteCompleted: Bool
    let retransmitObserved: Bool

    init(timedOut: Bool,
         startWriteCompleted: Bool,
         infoWriteCompleted: Bool,
         tailWriteCompleted: Bool,
         retransmitObserved: Bool = false) {
        self.timedOut = timedOut
        self.startWriteCompleted = startWriteCompleted
        self.infoWriteCompleted = infoWriteCompleted
        self.tailWriteCompleted = tailWriteCompleted
        self.retransmitObserved = retransmitObserved
    }

    var isEligibleTimeout: Bool {
        timedOut && !retransmitObserved && startWriteCompleted && infoWriteCompleted && tailWriteCompleted
    }

    var receiptSummary: String {
        if !timedOut { return NiuBLECL("非回执超时") }
        if retransmitObserved { return NiuBLECL("已发生补发/重传") }
        if !startWriteCompleted { return NiuBLECL("开始写入未完成") }
        if !infoWriteCompleted { return NiuBLECL("图片信息写入未完成") }
        if !tailWriteCompleted { return NiuBLECL("组尾写入未完成") }
        return NiuBLECL("业务回执超时（开始/信息/组尾系统写入成功）")
    }
}

enum NiuBLEAutoSwitchDecision: Equatable, Sendable {
    case switchToCompatible(reason: String)
    case switchToStandard(reason: String)
    case keep(reason: String)

    var shouldSwitch: Bool {
        targetStrategy != nil
    }

    var targetStrategy: NiuBLETransportStrategy? {
        switch self {
        case .switchToCompatible: return .compatible
        case .switchToStandard: return .standard
        case .keep: return nil
        }
    }

    var message: String {
        switch self {
        case .switchToCompatible(let reason): return reason
        case .switchToStandard(let reason): return reason
        case .keep(let reason): return reason
        }
    }
}

enum NiuBLEAutoSwitchPolicy {
    static func decide(requestedStrategy: NiuBLETransportStrategy,
                              switchEnabled: Bool,
                              liveProtocolVersion: Int,
                              currentStrategy: NiuBLETransportStrategy,
                              continuousProjection: Bool,
                              singleImageTest: Bool,
                              authorizedAndConnected: Bool,
                              manualStop: Bool,
                              protocolAndDeviceUnchanged: Bool,
                              alreadySwitchedThisStart: Bool,
                              error: NiuBLEProjectionError?,
                              evidence: NiuBLEReceiptTimeoutEvidence?,
                              compatibleTransportFailure: Bool = false) -> NiuBLEAutoSwitchDecision {
        if singleImageTest {
            return .keep(reason: NiuBLECL("单张测试不会自动切换投屏方式。"))
        }
        if manualStop {
            return .keep(reason: NiuBLECL("已手动停止，不会自动切换。"))
        }
        if !continuousProjection {
            return .keep(reason: NiuBLECL("仅在连续投屏时可自动切换。"))
        }
        if requestedStrategy != .automatic {
            return .keep(reason: NiuBLECL("仅自动策略允许失败时同版本自动切换。"))
        }
        if !NiuBLETransportProfile.supportedProtocolVersions.contains(liveProtocolVersion) {
            return .keep(reason: NiuBLECL("实连协议不是 20/21，不受自动切换影响。"))
        }
        if !switchEnabled {
            return .keep(reason: NiuBLECL("未开启「自动失败同版本切换」。"))
        }
        if alreadySwitchedThisStart {
            return .keep(reason: NiuBLECL("本次启动已自动切换过一次。"))
        }
        if !protocolAndDeviceUnchanged {
            return .keep(reason: NiuBLECL("实连协议或设备已变化，禁止切换。"))
        }
        if !authorizedAndConnected {
            return .keep(reason: NiuBLECL("当前授权连接不可用，禁止切换。"))
        }
        switch currentStrategy {
        case .standard:
            guard let evidence else {
                return .keep(reason: NiuBLECL("缺少标准模式系统写入证据，禁止切换。"))
            }
            let isTimeout: Bool = {
                guard let error else { return false }
                if case .acknowledgementTimeout = error { return true }
                return false
            }()
            guard isTimeout, evidence.timedOut else {
                return .keep(reason: NiuBLECL("不是明确的图片业务回执超时，禁止切换。"))
            }
            if evidence.retransmitObserved {
                return .keep(reason: NiuBLECL("已发生补发或重传，禁止降级切换。"))
            }
            if !evidence.startWriteCompleted || !evidence.infoWriteCompleted || !evidence.tailWriteCompleted {
                return .keep(reason: NiuBLECL("开始、图片信息或组尾系统写入未全部成功，禁止切换。"))
            }
            return .switchToCompatible(reason: NiuBLECL("图片业务回执超时，开始/信息/组尾系统写入成功，同协议同代切换兼容。"))
        case .compatible:
            guard compatibleTransportFailure else {
                return .keep(reason: NiuBLECL("兼容模式没有可靠传输失败；未收到业务回执不算故障，不会自动切换。"))
            }
            guard let error else {
                return .keep(reason: NiuBLECL("缺少兼容模式可靠失败结果，禁止切换。"))
            }
            switch error {
            case .disconnected, .notConnected, .invalidTransport:
                return .keep(reason: NiuBLECL("链路、授权或协议已变化，禁止切换。"))
            default:
                break
            }
            return .switchToStandard(reason: NiuBLECL("兼容模式系统写入失败或明确被拒绝，同协议同代切换标准。"))
        case .automatic:
            return .keep(reason: NiuBLECL("未解析出可切换的当前策略。"))
        }
    }
}

/// Pure guard for the optional static-frame keepalive. Loss of an actual source
/// frame, authorization, connection or continuous mode always wins.
enum NiuBLEStaticKeepAlivePolicy {
    static func shouldRepeat(enabled: Bool,
                                    continuousProjection: Bool,
                                    singleImageTest: Bool,
                                    liveAuthorized: Bool,
                                    connectionReady: Bool,
                                    sourceFrameAvailable: Bool,
                                    hasRecentValidFrame: Bool,
                                    staticFrame: Bool,
                                    intervalElapsed: Bool) -> Bool {
        enabled && continuousProjection && !singleImageTest &&
            liveAuthorized && connectionReady && sourceFrameAvailable &&
            hasRecentValidFrame && staticFrame && intervalElapsed
    }
}

extension NiuPhotoField {
    static func modelPrefix(_ model: NiuPhotoModel) -> String {
        "niu.photo." + model.rawValue + "."
    }

    static func key(for model: NiuPhotoModel, field: NiuPhotoField) -> String {
        modelPrefix(model) + field.rawValue
    }

    static func readValue(for model: NiuPhotoModel, field: NiuPhotoField, defaults: UserDefaults = .standard) -> Int {
        field.read(for: model, defaults: defaults)
    }

    @discardableResult
    static func setValue(_ value: Int, for model: NiuPhotoModel, field: NiuPhotoField,
                         defaults: UserDefaults = .standard) -> Bool {
        guard field.spec.range.contains(value) else { return false }
        defaults.set(value, forKey: key(for: model, field: field))
        return true
    }

    static func modelBool(_ name: String, for model: NiuPhotoModel,
                          defaults: UserDefaults = .standard, initial: Bool = false) -> Bool {
        (defaults.object(forKey: modelPrefix(model) + name) as? Bool) ?? initial
    }

    static func setModelBool(_ name: String, value: Bool, for model: NiuPhotoModel,
                             defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: modelPrefix(model) + name)
    }

    static func modelAdaptive(for model: NiuPhotoModel, defaults: UserDefaults = .standard) -> Bool {
        modelBool("adaptive", for: model, defaults: defaults)
    }

    static func modelAdaptiveTransfer(for model: NiuPhotoModel, defaults: UserDefaults = .standard) -> Bool {
        modelBool("adaptiveTransfer", for: model, defaults: defaults)
    }

    static func modelAutoReconnect(for model: NiuPhotoModel, defaults: UserDefaults = .standard) -> Bool {
        modelBool("autoReconnect", for: model, defaults: defaults)
    }

    static func modelSkipSame(for model: NiuPhotoModel, defaults: UserDefaults = .standard) -> Bool {
        let repeatFlag = (defaults.object(forKey: modelPrefix(model) + "repeat") as? Bool) ?? model.repeatsByDefault
        return !repeatFlag
    }

    static func modelStretchVideo(for model: NiuPhotoModel, defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: modelPrefix(model) + "stretchVideo") as? Bool) ?? true
    }

    static func modelAspectEnabled(for model: NiuPhotoModel, defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: modelPrefix(model) + "aspectEnabled") as? Bool) ?? true
    }

    static func hasStoredOverrides(for model: NiuPhotoModel, defaults: UserDefaults = .standard) -> Bool {
        let prefix = modelPrefix(model)
        if allCases.contains(where: { defaults.object(forKey: prefix + $0.rawValue) != nil }) { return true }
        if model == .wind, defaults.object(forKey: "niu.photo.pace") != nil { return true }
        return ["adaptive", "adaptiveTransfer", "hdNavigation", "stretchVideo", "aspectEnabled", "aspectX",
                "aspectY", "autoReconnect", "repeat"].contains {
            defaults.object(forKey: prefix + $0) != nil
        }
    }

    static func reset(for model: NiuPhotoModel, defaults: UserDefaults = .standard) {
        let prefix = modelPrefix(model)
        for field in NiuPhotoField.allCases {
            defaults.removeObject(forKey: prefix + field.rawValue)
        }
        if model == .wind { defaults.removeObject(forKey: "niu.photo.pace") }
        for key in ["adaptive", "adaptiveTransfer", "hdNavigation", "stretchVideo", "aspectEnabled", "aspectX",
                    "aspectY", "autoReconnect", "repeat"] {
            defaults.removeObject(forKey: prefix + key)
        }
    }
}
