import Foundation
import CoreFoundation
import Dispatch
import CryptoKit
import CommonCrypto
import Security

#if canImport(UIKit)
import UIKit
#endif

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
        case .idle: return "空闲"
        case .connecting: return "正在连接"
        case .systemConnected: return "系统已连接"
        case .serviceDetectedWaitingForAuthorizedSession: return "服务已发现，等待已授权车辆会话"
        case .ready: return "已授权会话就绪"
        case .disconnected: return "已断开"
        case .error: return "连接错误"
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
    private var photo: (id: UUID, deadline: TimeInterval)?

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
        photo = (id, clock() + 4)
        timeoutQueue.asyncAfter(deadline: .now() + 4) { [weak self] in
            self?.closePhoto(id, success: false, timeout: true)
        }
        return id
    }

    fileprivate func closePhoto(_ id: UUID, success: Bool, timeout: Bool = false) {
        lock.lock()
        guard photo?.id == id else { lock.unlock(); return }
        if success { photo = nil } else { failLocked(timeout ? .timedOut : .closed) }
        lock.unlock()
        if !success { cancelPendingChannelWrite() }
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
    private var currentState: State = .idle
    private var notificationObserver: ((Data) -> Void)?
    private var writeObservers: [ObjectIdentifier: (NiuBLEProjectionMessage, TimeInterval) -> Void] = [:]
    private var expectedChunkCount = 0
    private var sentChunkIndices: Set<UInt16> = []

    init(channel: NiuBLEProjectionNavigationChannel,
         timeout: TimeInterval = 5,
         maximumQueuedFrames: Int = 256,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        precondition(timeout > 0 && timeout.isFinite)
        precondition(maximumQueuedFrames > 0)
        self.channel = channel
        self.boundGeneration = channel.connectionGeneration
        self.boundMaximumWriteLength = channel.maximumWriteLength
        self.boundMaximumWriteLengthWithoutResponse = channel.maximumWriteLengthWithoutResponse
        self.timeout = timeout
        self.maximumQueuedFrames = maximumQueuedFrames
        self.clock = now
        self.controlGate = channel.navigationControlGate
        self.controlGate?.setNavigationControlGateChangeHandler { [weak self] in
            self?.navigationControlGateChanged()
        }
    }

    var sessionToken: UInt32 { boundGeneration }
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
        if isGroupEnd || retransmit || protocolVersion >= 21
            || !channel.supportsWriteWithoutResponse {
            mode = .acknowledged
        } else {
            let limit = min(boundMaximumWriteLengthWithoutResponse,
                            channel.maximumWriteLengthWithoutResponse)
            mode = (limit > 0 && frame.count <= limit) ? .unacknowledged : .acknowledged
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
        currentState = .closed
        writeInFlight = false
        writeToken &+= 1
        pendingFrames.removeAll()
        inFlightMessage = nil
        inFlightTailCompletion = nil
        inFlightRetransmitCompletion = nil
        notificationObserver = nil
        writeObservers.removeAll()
        lock.unlock()
        cancelPendingChannelWrite()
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
        photo = nil
        pendingFrames.removeAll()
        writeInFlight = false
        writeToken &+= 1
        inFlightMessage = nil
        inFlightTailCompletion = nil
        inFlightRetransmitCompletion = nil
        if case .writing = currentState { currentState = .idle }
        lock.unlock()
        if hadWork { cancelPendingChannelWrite() }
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
            guard protocolVersion < 21,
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
            case .awaitingStart: stage = "开始传输"
            case .awaitingInfo: stage = "图片信息"
            case .ready: stage = "图片分片或补发"
            default: stage = "图片准备"
            }
            let reason = writeInFlight ? "等待系统写入完成" : "未收到下一步业务确认"
            timeoutQueue.async { report(stage + " · " + reason + "，图片任务超时，请重新连接并授权") }
        }
        photo = nil
        currentState = .failed(error)
        writeInFlight = false
        inFlightMessage = nil
        inFlightTailCompletion = nil
        inFlightRetransmitCompletion = nil
        pendingFrames.removeAll()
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
            if !controlGate.allowsNavigationMessage(pendingFrames[0].message) {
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
        pending = pendingFrames.removeFirst()
        writeInFlight = true
        writeToken &+= 1
        token = writeToken
        inFlightMessage = pending?.message
        inFlightTailCompletion = pending?.tailCompletion
        inFlightRetransmitCompletion = pending?.retransmitCompletion
        currentState = .writing
        lock.unlock()

        guard let pending else { return }
        timeoutQueue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.timedOut(token: token)
        }
        controlGate?.navigationWriteStarting(pending.message)
        channel.writeNavigationFrame(pending.frame, mode: pending.mode) { [weak self] result in
            self?.complete(token: token, result: result)
        }
    }

    private func complete(token: UInt64, result: Result<Void, Error>) {
        var continueWriting = false
        var completed: (message: NiuBLEProjectionMessage, at: TimeInterval)?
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
            if let callback = inFlightRetransmitCompletion {
                retransmitCompletion = callback
                retransmitResult = .success(completedAt)
            }
            inFlightMessage = nil
            inFlightTailCompletion = nil
            inFlightRetransmitCompletion = nil
        case .failure:
            if let callback = inFlightRetransmitCompletion {
                retransmitCompletion = callback
                retransmitResult = .failure(NiuBLEProjectionNavigationTransportError.writeFailed)
            }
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
        if continueWriting {
            startNextWrite()
        }
    }

    private func timedOut(token: UInt64) {
        var retransmitCompletion: ((Result<TimeInterval, Error>) -> Void)?
        lock.lock()
        guard writeInFlight, writeToken == token else {
            lock.unlock()
            return
        }
        retransmitCompletion = inFlightRetransmitCompletion
        failLocked(.timedOut)
        lock.unlock()
        cancelPendingChannelWrite()
        retransmitCompletion?(.failure(NiuBLEProjectionNavigationTransportError.timedOut))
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
        self.reportsWriteCompletion = transport is NiuBLEProjectionWriteReportingTransport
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
            if now - windowStart >= configuration.acknowledgementTimeout {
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
        guard now - groupSentAt >= configuration.acknowledgementTimeout else {
            return state
        }
        guard currentAttempt < configuration.maxRetriesPerGroup else {
            fail(.acknowledgementTimeout(attempts: currentAttempt + 1))
            return state
        }
        do {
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
        guard reportsWriteCompletion, time.isFinite else { return }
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
        case .baseline: return "基线 SOF0"
        case .progressive: return "渐进 SOF2"
        case .other(let marker):
            return "其他帧 SOF\(max(0, Int(marker) - 0xC0))"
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
            return "其他采样 \(lumaH)×\(lumaV) / \(chromaH)×\(chromaV)"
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
        if !isHeaderValid { return "格式无效，已阻止真实发送" }
        if !isCompatible { return "格式不兼容，已阻止真实发送" }
        if isAdvisoryOnly { return "格式可用（仅提示）" }
        return "格式兼容"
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
                                 detail: "无效：\(why)", reason: why,
                                 warning: nil)
        }
        guard bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xD8 else {
            return invalid("缺少 JPEG SOI 头")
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
                return invalid("JPEG 标记损坏（偏移 \(offset)）")
            }
            while offset < bytes.count, bytes[offset] == 0xFF { offset += 1 }
            guard offset < bytes.count else { return invalid("JPEG 标记被截断") }
            let marker = bytes[offset]
            offset += 1
            if marker == 0x00 { return invalid("JPEG 标记损坏（偏移 \(offset - 1)）") }
            if marker == 0xD8 { return invalid("重复的 SOI 标记") }
            if marker == 0xD9 { return invalid("SOS 前出现 EOI，JPEG 不完整") }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { continue }
            guard offset + 2 <= bytes.count else { return invalid("段长度被截断") }
            let length = read16(offset)
            guard length >= 2 else { return invalid("段长度无效（\(length)）") }
            let payloadStart = offset + 2
            let segmentEnd = offset + length
            guard segmentEnd <= bytes.count else {
                return invalid("段越界或被截断（偏移 \(offset)）")
            }
            let payloadCount = length - 2

            if sofMarkers.contains(marker) {
                guard frame == nil else { return invalid("重复 SOF 段") }
                guard payloadCount >= 6 else { return invalid("SOF 段长度不足") }
                let p = Int(bytes[payloadStart])
                guard (2...16).contains(p) else { return invalid("非法样本精度 \(p)") }
                let h = read16(payloadStart + 1)
                let w = read16(payloadStart + 3)
                let n = Int(bytes[payloadStart + 5])
                guard n > 0 else { return invalid("SOF 分量数为 0") }
                guard payloadCount == 6 + 3 * n else {
                    return invalid("SOF 段长度与分量数不符")
                }
                guard w > 0, h > 0 else { return invalid("SOF 尺寸为 0") }
                var components: [(h: Int, v: Int)] = []
                var componentIDs: [UInt8] = []
                components.reserveCapacity(min(n, 3))
                componentIDs.reserveCapacity(n)
                for index in 0..<n {
                    let base = payloadStart + 6 + index * 3
                    let id = bytes[base]
                    guard !componentIDs.contains(id) else {
                        return invalid("重复的 SOF 分量 ID \(id)")
                    }
                    componentIDs.append(id)
                    let pair = bytes[base + 1]
                    let ch = Int((pair >> 4) & 0x0F)
                    let cv = Int(pair & 0x0F)
                    guard (1...4).contains(ch), (1...4).contains(cv) else {
                        return invalid("非法采样因子 \(ch)×\(cv)")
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
                    samplingDetail = "\(n) 分量"
                }
            } else if marker == 0xDA {
                guard payloadCount >= 1 else { return invalid("SOS 段长度不足") }
                let ns = Int(bytes[payloadStart])
                guard ns > 0 else { return invalid("SOS 分量数为 0") }
                guard payloadCount == 4 + 2 * ns else {
                    return invalid("SOS 段长度与分量数不符")
                }
                guard let currentFrame = frame else {
                    return invalid("SOS 出现在 SOF 之前")
                }
                var selectors: [UInt8] = []
                selectors.reserveCapacity(ns)
                for index in 0..<ns {
                    let selector = bytes[payloadStart + 1 + index * 2]
                    guard sofComponentIDs.contains(selector) else {
                        return invalid("SOS 分量选择器 \(selector) 不在 SOF 中")
                    }
                    guard !selectors.contains(selector) else {
                        return invalid("重复的 SOS 分量选择器 \(selector)")
                    }
                    selectors.append(selector)
                }
                if currentFrame == .baseline, ns != sofComponentIDs.count {
                    return invalid("基线 SOF0 扫描分量数不完整（SOS \(ns) / SOF \(sofComponentIDs.count)）")
                }
                let fieldsStart = payloadStart + 1 + 2 * ns
                let ss = Int(bytes[fieldsStart])
                let se = Int(bytes[fieldsStart + 1])
                let ahAl = Int(bytes[fieldsStart + 2])
                if currentFrame == .baseline, ss != 0 || se != 63 || ahAl != 0 {
                    return invalid("基线 SOF0 扫描参数无效（需 Ss=0, Se=63, Ah/Al=0）")
                }
                guard segmentEnd <= bytes.count - 2 else {
                    return invalid("SOS 段越界或缺少扫描数据")
                }
                scanStart = segmentEnd
                reachedSOS = true
                break
            }
            offset = segmentEnd
        }
        guard reachedSOS else { return invalid("缺少 SOS 扫描段") }
        guard let frame, let width, let height,
              let precision, let componentCount else {
            return invalid("缺少 SOF 帧头")
        }
        guard bytes.count >= 2,
              bytes[bytes.count - 2] == 0xFF,
              bytes[bytes.count - 1] == 0xD9 else {
            return invalid("缺少 EOI 结尾（可能被截断）")
        }
        if frame == .baseline {
            guard let scanStart else { return invalid("缺少扫描数据") }
            guard scanStart < bytes.count - 2 else {
                return invalid("扫描数据为空或立即出现 EOI")
            }
            var cursor = scanStart
            while cursor < bytes.count - 2 {
                if bytes[cursor] == 0xFF, bytes[cursor + 1] == 0xD9 {
                    return invalid("EOI 后存在多余数据")
                }
                cursor += 1
            }
        }

        let isStandard = expectedWidth == NiuAdaptiveNavigationImageProfile.defaultWidth
            && expectedHeight == NiuAdaptiveNavigationImageProfile.defaultHeight
        let samplingLabel = sampling?.label ?? "非 3 分量"
        let detail = "\(frame.label) · \(precision) 位 · \(componentCount) 分量 · \(samplingLabel)（\(samplingDetail ?? "无")）· 文件 \(width)×\(height) / 配置 \(expectedWidth)×\(expectedHeight)"
        var baseIssues: [String] = []
        if frame != .baseline {
            if frame == .progressive {
                baseIssues.append("渐进式 SOF2（需基线 SOF0）")
            } else {
                baseIssues.append("\(frame.label)（需基线 SOF0）")
            }
        }
        if precision != 8 { baseIssues.append("\(precision) 位精度（需 8 位）") }
        if componentCount != 3 { baseIssues.append("\(componentCount) 分量（需 3 分量 YCbCr）") }
        let samplingIssue: String? = sampling != .yuv420
            ? "\(samplingLabel) 采样（需 4:2:0，Y 2×2、Cb/Cr 1×1）"
            : nil
        if width != expectedWidth || height != expectedHeight {
            let mismatch = "尺寸不一致：文件 \(width)×\(height)，配置 \(expectedWidth)×\(expectedHeight)"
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
        let warning = "自定义尺寸（默认推荐 345×255）"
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
        let initialSampling = initialInspection.sampling?.label ?? "非 4:2:0"
        guard let retryQuality = non420RetryQuality(current: initialQuality) else {
            let warning = "当前质量无法继续降低重试，保留原文件。"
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
            let warning = "按 \(percent(retryQuality)) 质量重试一次编码失败，保留原文件。"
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
            let warning = "已由 \(initialSampling) 按 \(percent(retryQuality)) 质量重试一次得到 4:2:0（原 \(percent(initialQuality))，\(initialData.count) 字节）。"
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
            warning = "按 \(percent(retryQuality)) 质量重试一次超出字节上限（\(retryData.count) 字节），已保留原文件。"
        } else {
            warning = "按 \(percent(retryQuality)) 质量重试一次仍未通过格式预检，已保留原文件。"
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
    case dbPngV3 = "DB_PNG_V3"
    case dbPngV4 = "DB_PNG_V4"

    public var title: String { rawValue }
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
        case .zoomOut: return "缩小"
        case .zoomIn: return "放大"
        }
    }
}

/// Neutral navigation direction; the app maps it to CarPlay knobPrevious/knobNext.
public enum NiuWheelDirection: Equatable, Sendable {
    case previous
    case next

    public var title: String {
        switch self {
        case .previous: return "上一项"
        case .next: return "下一项"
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

public struct NiuWheelSettings: Equatable, Sendable {
    /// NIU head-unit output menu id; the wheel switch is stored per output and
    /// shared with the existing handlebar key page.
    public static let niuOutputIdentifier = 63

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

    public var enabled: Bool
    public var invert: Bool
    public var mapZoomEnabled: Bool

    public init(enabled: Bool = true, invert: Bool = false, mapZoomEnabled: Bool = true) {
        self.enabled = enabled
        self.invert = invert
        self.mapZoomEnabled = mapZoomEnabled
    }

    public static func load(defaults: UserDefaults = .standard,
                            output: Int = niuOutputIdentifier) -> NiuWheelSettings {
        var settings = NiuWheelSettings()
        if defaults.object(forKey: enabledKey(output: output)) != nil {
            settings.enabled = defaults.bool(forKey: enabledKey(output: output))
        }
        if defaults.object(forKey: invertKey(output: output)) != nil {
            settings.invert = defaults.bool(forKey: invertKey(output: output))
        }
        if let zoom = defaults.object(forKey: mapZoomKey(output: output)) as? Bool {
            settings.mapZoomEnabled = zoom
        }
        return settings
    }

    public func save(defaults: UserDefaults = .standard,
                     output: Int = niuOutputIdentifier) {
        defaults.set(enabled, forKey: Self.enabledKey(output: output))
        defaults.set(invert, forKey: Self.invertKey(output: output))
        defaults.set(mapZoomEnabled, forKey: Self.mapZoomKey(output: output))
    }

    public static func rotationTitle(clockwise: Bool) -> String {
        clockwise ? "顺时针旋钮" : "逆时针旋钮"
    }
}

/// Ignore duplicate media callbacks for the same HID gesture.
struct NiuWheelMediaGate {
    private var last: TimeInterval?

    mutating func accept(_ timestamp: TimeInterval) -> Bool {
        guard timestamp.isFinite else { return false }
        if let last, timestamp - last < 0.25 { return false }
        last = timestamp
        return true
    }
}

public enum NiuWheelDecoder {
    public static let zoomOutCommand = 1
    public static let zoomInCommand = 2

    /// One complete ATT notification (12 bytes, fits the minimum ATT MTU).
    /// Match the full field before consuming anything from a provisioning transaction.
    static func dashboardNotification(_ value: Data) -> NiuWheelDecodedCommand? {
        guard value.count == 12,
              value.starts(with: [0x5a, 0xa5, 0, 8, 2, 0x43, 0x33, 0xb2, 0x33]),
              value.last == 0x96 else { return nil }
        let start = value.startIndex
        guard value.dropLast(2).reduce(UInt8(0), &+) == value[start + 10] else { return nil }
        let raw = Int(value[start + 9] &- 0x33)
        guard NiuWheelRotation(rawValue: raw) != nil else { return nil }
        return NiuWheelDecodedCommand(source: .dashboardV21, appCommand: raw)
    }

    /// Rotation only: 1 shrinks, 2 enlarges; press/hold/anything else is ignored.
    public static func decode(_ command: NiuWheelDecodedCommand) -> NiuWheelRotation? {
        switch command.appCommand {
        case zoomOutCommand: return .zoomOut
        case zoomInCommand: return .zoomIn
        default: return nil
        }
    }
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
        guard settings.enabled else {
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
            return "已授权通道就绪：每片有效载荷 \(bytes) 字节（任务 MTU、GATT 写上限、帧上限与用户限制取最小）"
        case .noAuthorizedSession:
            return "未接入已授权导航适配器：不会写入任何特征。"
        case .sessionNotReady:
            return "已授权会话未就绪或已断开：停止发送。"
        case .missingFileChecksumCapability:
            return "授权模块未提供 V3/V4 版本表能力：无法确定文件校验与目标，已阻止发送（不猜测）。"
        case .unsupportedProtocol(let version):
            return "协议 \(version) 不在自适应图片配置支持范围（10/20/21）。"
        case .invalidWriteLimit(let limit):
            return "GATT 可写上限 \(limit) 非法，已拒绝发送。"
        case .invalidBudget(let mtu, let version):
            return "会话 MTU \(mtu) 减去协议 \(version) 开销后没有可用载荷，已拒绝发送。"
        case .invalidProfile:
            return "图片传输配置无效，已拒绝发送。"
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

    public var description: String {
        switch self {
        case .notReady(let readiness): return readiness.detail
        case .busy: return "已有图片传输在进行"
        case .invalidImage: return "准备好的导航图片无效"
        case .noActiveTransfer: return "当前没有进行中的图片传输"
        case .rejectedAcknowledgement: return "确认不属于当前会话或分组"
        case .projection(let error): return String(describing: error)
        }
    }
}

public struct NiuBLETransferResult: Equatable, Sendable {
    public let completed: Bool
    public let cancelled: Bool
    public let byteCount: Int
    public let chunkCount: Int
    public let payloadBudget: Int
    public let error: NiuBLEProjectionError?

    public init(completed: Bool,
                cancelled: Bool = false,
                byteCount: Int,
                chunkCount: Int,
                payloadBudget: Int,
                error: NiuBLEProjectionError?) {
        self.completed = completed
        self.cancelled = cancelled
        self.byteCount = byteCount
        self.chunkCount = chunkCount
        self.payloadBudget = payloadBudget
        self.error = error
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
        case .idle: return "控制空闲"
        case .awaitingStart: return "等待传输开始确认"
        case .awaitingInfo: return "等待图片信息确认"
        case .ready: return "控制已确认，可发数据"
        case .invalidated: return "控制已失效"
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
        guard !trace.isEmpty else { return "图片传输诊断：无阶段记录" }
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
        var line = "图片传输诊断" + " · " + parts.joined(separator: " → ")
        if chunks > 0 || bytes > 0 {
            line += " · " + "分片 \(chunks) · 字节 \(bytes)"
        }
        if !trace.contains(where: { $0.stage == .completed }) {
            line += " · " + "仪表画面未确认为已显示"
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
    public private(set) var lastControlStage: NiuBLEProjectionControlStage = .idle
    private static let maximumTraceEvents = 256

    public private(set) var lastResult: NiuBLETransferResult?
    /// Bounded stage/confirmation/rejection history for the current transfer.
    public private(set) var trace: [NiuBLEProjectionTransferEvent] = []

    public init(wheelRouter: NiuWheelRouter = NiuWheelRouter(),
                transportProvider: @escaping () -> NiuBLEProjectionTransport? = { nil },
                directionSink: @escaping (NiuWheelDirection) -> Void = { _ in }) {
        self.wheelRouter = wheelRouter
        self.transportProvider = transportProvider
        self.directionSink = directionSink
    }

    public var isTransferActive: Bool { activeSender?.isActive ?? false }

    public var activeSenderState: NiuBLEProjectionSenderState? { activeSender?.state }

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
        guard activeSender == nil else { throw NiuBLEIntegrationError.busy }
        trace.removeAll(keepingCapacity: true)
        begunAt = now
        lastControlStage = .idle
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
        let readiness = Self.readiness(profile: profile,
                                       transport: transport,
                                       fileChecksumPolicy: fileChecksumPolicy)
        guard case .ready(let usable) = readiness else {
            recordBlocked(at: now)
            throw NiuBLEIntegrationError.notReady(readiness)
        }
        let configuration = profile.configuration(usable: usable, acknowledgementTimeout: acknowledgementTimeout,
                                                  fileChecksumPolicy: fileChecksumPolicy)
        let sender: NiuBLEProjectionSender
        do {
            sender = try NiuBLEProjectionSender(transport: transport, configuration: configuration)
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
        case .compact: return "精简转向"
        case .full: return "完整转向"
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
            return "转向码 \(code) 无效（1 直行 / 2 左转 / 3 右转）。"
        case .invalidDistance(let metres):
            return "剩余米数 \(metres) 超出 0–99999。"
        case .invalidProgress(let percent):
            return "行程进度 \(percent) 超出 0–100。"
        case .invalidRemaining(let decametres):
            return "剩余距离 \(decametres) 十米超出 0–999999。"
        case .invalidETA(let hour, let minute):
            return "ETA \(hour):\(minute) 无效（小时 0–23，分钟 0–59）。"
        case .invalidUTF8Bytes(let bytes):
            return "下一道路名 \(bytes) 字节，超过上限 32 字节。"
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
        case "1": maneuver = "直行"
        case "2": maneuver = "左转"
        case "3": maneuver = "右转"
        default: maneuver = "未知"
        }
        var text = "\(capability.title) · \(maneuver) · 剩余 \(fields[family.distanceField] ?? "—") 米"
        if capability == .full {
            text += " · 进度 \(fields[family.rateField] ?? "0")% · 全程剩余 \(fields[family.remainingField] ?? "0") 十米 · ETA \(Self.etaText(fields[family.etaField] ?? "0")) · \(fields[family.nameField] ?? "")"
            if roadWasTruncated { text += "（道路名已按 32 字节截断）" }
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

    /// Validates the semantic fields and builds the family's field dictionary.
    /// `compact` sends only turn + distance; `full` sends all six fields.
    public static func assemble(step: NiuNavigationStep,
                                family: NiuNavigationFamily,
                                capability: NiuNavigationCapability) throws -> NiuNavigationAssembly {
        guard (1...3).contains(step.maneuverCode) else {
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
        case .unreadableSource: return "无法读取所选图片"
        case .decodeFailed: return "无法解码所选图片"
        case .invalidProfile: return "图片传输配置无效"
        case .encodeFailed: return "无法生成 JPEG"
        case .tooLarge(let bytes): return "JPEG \(bytes) 字节超过 9216 字节上限；即使最低质量仍过大，请换一张更简单的图片。"
        }
    }
}

/// Bounded decode + center-crop + JPEG for the saved adaptive navigation profile.
/// It only reads image bytes the user picked and never touches a session.
public enum NiuAdaptiveNavigationImagePreparer {
    /// Downsample bound before rendering; keeps memory predictable for photos.
    public static let maximumDecodedPixelSize = 1024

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
                               videoFit: NiuBLEVideoFit? = nil) throws -> NiuBLEPreparedNavigationImage {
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
            wantsFlow = false
            activeRunID = nil
            phase = .denied(attempt: identity.attempt)
            record(state: .denied, reason: .responseDenied, attempt: identity.attempt)
        case .transientFailure:
            record(state: .requesting, reason: .responseTransient, attempt: identity.attempt)
            scheduleRetryOrExhaust(after: identity.attempt)
        }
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
        case .success: return "模拟成功（仅离线）"
        case .rejection: return "车辆拒绝（终止）"
        case .transientThenSuccess: return "暂时失败后重试成功"
        case .repeatedTimeout: return "连续超时直至用尽"
        case .disconnectThenStaleReply: return "断开/重连后丢弃过期回复"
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
        if contains(.projectionStatus) { parts.append("Wi-Fi 投影状态") }
        if contains(.bluetoothNavigation) { parts.append("蓝牙导航图片/字段") }
        return parts.isEmpty ? "无" : parts.joined(separator: "、")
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
            return "已连接、已精确匹配小牛服务且通知已开启。"
        case .notConnected:
            return "未连接设备：不会请求车辆 SDK 适配器。"
        case .notificationsInactive:
            return "通知未开启或正在切换：不会请求车辆 SDK 适配器。"
        case .notMatched:
            return "未精确匹配小牛服务与配套特征：不会请求车辆 SDK 适配器。"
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
            return "页面已释放，未开始车辆授权会话。"
        case .busy:
            return "已有进行中或已授权的车辆会话；请先停止。"
        case .gate(let gate):
            return gate.guidance
        case .noFactory:
            return "未安装车辆 SDK 适配器：无法进行真实授权，也没有离线或手动回退。"
        case .unsupportedContext:
            return "当前连接代次或协议版本不受支持：不会请求车辆 SDK 适配器，也不会沿用旧结果。"
        case .factoryDeclined:
            return "已安装的 SDK 适配器拒绝当前连接（未保存车辆凭证，或设备、代次、协议不匹配），未获得授权。"
        case .providerMismatch:
            return "SDK 适配器不是实时适配器，既未绑定当前连接代次，也未声明可对该代次开始认证；结果已作废。"
        case .capabilityIncomplete:
            return "SDK 适配器声明的能力缺少对应对象；为保证真实可用性，本次授权未开始。"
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
        case .phoneHotspot: return "手机热点"
        case .joinedNetwork: return "已配置网络"
        case .wifiDirect: return "Wi-Fi 直连"
        case .bleImage: return "蓝牙图片"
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
        case .authorized: return "已授权可尝试（地址仍需校验）"
        case .awaitingAuthorization: return "等待已授权会话"
        case .missingCapability: return "适配器未提供该能力"
        case .denied: return "车辆已拒绝"
        case .ended: return "会话已结束或不可用"
        case .manualNetworkOnly: return "仅手动已加入网络（不使用 P2P/自动配对）"
        case .systemRoute: return "系统 Wi-Fi Direct 路由（与授权无关）"
        case .offlinePreviewOnly: return "离线模拟：不驱动真实路由"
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
    private(set) var baudNote = "蓝牙速率未验证，当前适配器没有报告速率状态"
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
        if stopped { return "速率验证已中止，请重新连接" }
        if verified { return nil }
        if !baudRequested {
            if initial == nil && request {
                let probe = NiuBaudProbe(module.connectionGeneration)
                initial = probe
                guard module.readBaudStatus(probe) else {
                    stopped = true
                    return "无法读取蓝牙速率状态，未请求切换"
                }
            }
            guard let enabled = initial?.enabled else { return pending("等待蓝牙速率状态") }
            if enabled {
                verified = true
                baudNote = "蓝牙速率状态已开启，无需切换"
                return nil
            }
            guard request else { return pending("等待蓝牙速率同步") }
            guard module.hidBacklink != true, module.baudPreparation == .required else {
                stopped = true
                initial = nil
                return "速率同步条件已变化，请重新连接"
            }
            baudRequested = true
            module.requestBaudSync()
            return pending("等待蓝牙速率切换回执")
        }

        guard module.baudReplyTimedOut || module.baudPreparation == .ready else {
            return pending("等待蓝牙速率切换回执")
        }
        let now = clock()
        if verifyAt == nil { verifyAt = now + (module.baudReplyTimedOut ? 1.2 : 2.0) }
        guard let verifyAt, now >= verifyAt else { return pending("等待回读蓝牙速率状态") }
        if verification == nil {
            guard request else { return pending("等待回读蓝牙速率状态") }
            let probe = NiuBaudProbe(module.connectionGeneration)
            verification = probe
            verificationReads += 1
            guard module.readBaudStatus(probe) else {
                stopped = true
                verification = nil
                return "蓝牙速率回读未启动，请重新连接"
            }
        }
        guard let switched = verification?.enabled else { return pending("等待仪表确认蓝牙速率状态") }
        if switched {
            verified = true
            baudNote = "蓝牙速率切换已由仪表状态回读确认"
            return nil
        }
        let failureEvidence = module.baudReplyTimedOut || module.baudPreparation == .failed
        // Only an explicit timeout/failure plus a fresh "still off" readback is evidence
        // that the original rate is usable. Re-read at most once; never resend the switch.
        if failureEvidence && verificationRetries < 1 && module.synchronizingBaudRate != true {
            verificationRetries += 1
            verification = nil
            self.verifyAt = now + 0.3
            return pending("等待复核蓝牙原速状态")
        }
        if failureEvidence && verificationReads >= 2 {
            verified = true
            baudNote = "蓝牙速率切换未生效，已按回读回退原速"
            return nil
        }
        stopped = true
        verification = nil
        return "回读未确认蓝牙速率切换，请重新连接"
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
        guard module.isReady else { return "车辆会话不可用" }
        if stopped { return "速率验证已中止，请重新连接" }
        if module.synchronizingBaudRate == true { return pending("蓝牙速率同步中") }
        if module.hidBacklink == true && initial == nil {
            baudNote = "HID 回连，无需请求速率切换"
        } else {
            let state = module.baudPreparation
            if state == .required || state == .pending { baudExpected = true }
            if state == .unknown && baudExpected { return "蓝牙速率确认丢失，请重新连接" }
            if state == .failed && !(baudRequested && module.baudReplyTimedOut) {
                return "蓝牙速率同步失败，请重新连接"
            }
            if initial != nil || state == .required {
                if let reason = verifyBaud(module, request: request) { return reason }
            } else if state == .pending {
                return pending("等待蓝牙速率同步")
            } else if state == .ready {
                baudNote = "适配器报告速率就绪，未验证切换"
            }
        }
        guard module.isReady else { return "车辆会话不可用" }
        if module.synchronizingBaudRate == true { return pending("蓝牙速率同步中") }
        if module.navigationPreparation == .required || module.navigationPreparation == .pending { navigationExpected = true }
        if module.navigationPreparation == .required && request && !navigationRequested {
            navigationRequested = true
            module.requestNavigationStart()
        }
        guard module.isReady else { return "车辆会话不可用" }
        if module.synchronizingBaudRate == true { return pending("蓝牙速率同步中") }
        switch module.navigationPreparation {
        case .required, .pending: return pending("等待仪表确认导航启动")
        case .unknown where navigationExpected: return "导航启动确认丢失，请重新连接"
        case .failed: return "仪表导航启动失败，请重新连接"
        default: return nil
        }
    }

    static func activity(_ data: Data) -> String? {
        guard data.count == 20 else { return nil }
        let bytes = [UInt8](data)
        guard bytes[0] == 1, bytes[2] == 0, bytes.prefix(19).reduce(UInt8(0), &+) == bytes[19] else { return nil }
        switch bytes[1] {
        case 0xA1, 0x81: return "导航通道 · 收到读取响应"
        case 0xA2, 0x82: return "导航通道 · 收到写入响应"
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
    var onPhotoEvent: ((String) -> Void)?
    var isPreparingPhoto: Bool { startup.waiting && isBound }

    func bindPhotoPreparation(_ write: @escaping (Data, @escaping (Bool) -> Void) -> Void) {
        (module as? NiuWindPhotoChannel)?.writePreparation = write
    }

    func cancelPhotoPreparation() {
        startup.cancelBaud()
        (module as? NiuWindPhotoChannel)?.stopPreparation()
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
        guard isBound else { return "车辆授权会话已变化" }
        let wind = module as? NiuWindPhotoChannel
        wind?.advancePreparation()
        let reason = startup.blocked(module, request: true)
        guard isBound else { return "车辆授权会话已变化" }
        if reason == nil && lastBaudNote != startup.baudNote {
            lastBaudNote = startup.baudNote
            onPhotoEvent?(startup.baudNote)
        }
        return wind?.preparationMessage ?? reason
    }

    func preparePhoto() -> Bool {
        guard isBound else { return false }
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
        if let wind = module as? NiuWindPhotoChannel, wind.receivePreparation(data) {
            onPhotoEvent?(wind.preparationMessage ?? "图片导航准备回执匹配")
            return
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
        onPhotoEvent?((expectedSubtype == 1 ? "开始传输" : "图片信息") + " · v21 业务确认成功")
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
        let stage = expectedChild == 1 ? "开始传输" : "图片信息"
        guard let decoded = NiuBLEImageFrame.legacyControlBody(
            version: module.protocolVersion, target: module.targetID, expectedChild: expectedChild,
            frame: data, command: bytes[1], unprotect: { [module = self.module] protected in
                try module.unprotectNavigationControlReplyPayload(protected)
            }) else {
            if bytes[1] == 0xCD { return }
            onPhotoEvent?(stage + " · 回执校验失败")
            invalidate()
            return
        }
        let status = bytes[1] == 0x8D ? module.controlStatus(child: expectedChild, decoded: decoded) : nil
        guard bytes[1] == 0x8D, status == nil || status == 0 else {
            let detail = status.map { "（状态 " + String($0) + "）" } ?? "（CD 回执）"
            onPhotoEvent?(stage + " · 仪表返回异常" + detail)
            invalidate()
            return
        }
        onPhotoEvent?(stage + (status == nil ? " · 回执匹配，状态码未知" : " · 业务确认成功"))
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
        case .sample: return "动态样图"
        case .currentProjection: return "当前投屏画面"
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
            return "未接入已授权适配器：真实通道不可用，连续图片只能在本地回环中验证。"
        case .staleGeneration(let current, let expected):
            return "连接代已变更（适配器 \(current)，当前 \(expected)）：旧证据作废，需要重新同步。"
        case .unsupported:
            return "当前会话未提供导航图片能力，或能力未知。"
        case .navigationUnavailable:
            return "当前会话导航不可用。"
        case .busy:
            return "导航通道忙，请稍后重试。"
        case .disconnected:
            return "蓝牙已断开。"
        case .transportNotReady:
            return "传输通道尚未就绪。"
        case .rateNotReady:
            return "速率同步尚未确认。"
        case .ready:
            return "已授权且速率同步完成。"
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
        case .denied: return "已授权适配器拒绝了速率同步。"
        case .busy: return "已授权适配器忙。"
        case .unsupported: return "已授权适配器不支持速率同步。"
        case .timeout: return "速率同步超时（5 秒）。"
        case .disconnected: return "速率同步期间连接断开。"
        case .revoked: return "授权已撤销或会话已失效。"
        case .generationChanged: return "连接代已变更，旧同步结果作废。"
        case .transportLost: return "传输通道已失去就绪状态。"
        case .capabilityLost: return "导航能力或可用性已失效。"
        case .cancelled: return "本地页面已离开，速率同步已取消。"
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
        case .success: return "成功"
        case .timeout: return "超时"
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
        guard protocolVersion == 20 else { throw NiuKqiError.message("不支持当前配网协议") }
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

enum NiuKqiError: Error, LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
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

enum NiuKqiRegion: Sendable {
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

struct NiuKqiCloudSession: Sendable {
    let token: String
    let region: NiuKqiRegion
    let appId: String
    let expiresAt: Date?

    init(token: String, region: NiuKqiRegion, appId: String, expiresAt: Date? = nil) {
        self.token = token
        self.region = region
        self.appId = appId
        self.expiresAt = expiresAt
    }

    func isExpired(now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return now >= expiresAt
    }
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

/// Login persistence is separate from the vehicle ticket and never contains a password.
enum NiuKqiCloudKeepLogin {
    private static let option = "niu.cloud.keepLogin.v1"
    private static let service = "CarWithin.niu.cloud.session.v1"
    private static let cacheKey = "niu.cloud.session.slot.v1"
    private static let defaults = UserDefaults.standard
    private struct Record: Codable {
        let token, appId, sn, mac: String
        let overseas: Bool
        let expiry: Date
    }
    static func isEnabled() -> Bool { defaults.object(forKey: option) as? Bool ?? true }
    static func isMemoryOnly() -> Bool {
        isEnabled() && NiuKqiCloudMemorySession.current() != nil && defaults.string(forKey: cacheKey) == nil
    }
    static func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: option)
        if !enabled { clear() }
        else if let memory = NiuKqiCloudMemorySession.current(), memory.isUsable(),
                let target = NiuKqiCredentialVault.shared.refreshTarget() {
            save(memory.session, sn: memory.sn, mac: target.normalizedMac)
        }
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
        guard isEnabled(), !sn.isEmpty, !session.token.isEmpty, !session.isExpired() else { return }
        let expiry = session.expiresAt ?? Date().addingTimeInterval(86400)
        let record = Record(token: session.token, appId: session.appId, sn: sn, mac: mac,
                            overseas: session.region == .overseas, expiry: expiry)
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
    static func restore(mac: String) {
        #if os(iOS)
        guard isEnabled(), let slot = defaults.string(forKey: cacheKey) else { return }
        var item = query
        item[kSecAttrAccount as String] = slot
        item[kSecReturnData as String] = true
        var raw: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &raw) == errSecSuccess else { return }
        guard let data = raw as? Data, let record = try? JSONDecoder().decode(Record.self, from: data),
              !record.token.isEmpty, record.expiry > Date(), record.mac == mac, !record.sn.isEmpty else {
            clear()
            return
        }
        let session = NiuKqiCloudSession(token: record.token, region: record.overseas ? .overseas : .domestic,
                                         appId: record.appId, expiresAt: record.expiry)
        NiuKqiCloudMemorySession.set(session: session, sn: record.sn, restoring: true)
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
        !session.token.isEmpty && !sn.isEmpty && !session.isExpired(now: now)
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

    static func set(session: NiuKqiCloudSession, sn: String, restoring: Bool = false) {
        #if os(iOS)
        if !restoring, let target = NiuKqiCredentialVault.shared.refreshTarget() {
            NiuKqiCloudKeepLogin.save(session, sn: sn, mac: target.normalizedMac)
        }
        #endif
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
        snapshot = NiuKqiCloudMemorySnapshot(session: session, sn: normalized, generation: generation)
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
    private static let userAgent =
        "manager/5.12.2 (ios; iPhone);lang=zh-CN;clientIdentifier=Overseas;timezone=Asia/Shanghai"

    static func login(account: String,
                      password: String,
                      region: NiuKqiRegion,
                      appId: String? = nil) async throws -> NiuKqiCloudSession {
        guard !account.isEmpty, !password.isEmpty else {
            throw NiuKqiError.message("账号或密码为空")
        }
        let hash = Insecure.MD5.hash(data: Data(password.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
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
                    form: form
                )
                let tokenInfo = data["token"] as? [String: Any]
                let token = tokenInfo?["access_token"] as? String ?? ""
                if !token.isEmpty {
                    let expiresAt = tokenExpiry(from: tokenInfo, now: Date())
                    return NiuKqiCloudSession(token: token, region: region, appId: candidate,
                                              expiresAt: expiresAt)
                }
                lastError = NiuKqiError.message("登录响应缺少 token")
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NiuKqiError.message("登录失败")
    }

    private static func tokenExpiry(from tokenInfo: [String: Any]?, now: Date) -> Date? {
        guard let tokenInfo else { return nil }
        let raw = tokenInfo["expires_in"] ?? tokenInfo["expiresIn"] ?? tokenInfo["expire_in"]
        let seconds: Double?
        if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            seconds = number.doubleValue
        } else if let text = raw as? String {
            seconds = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            seconds = nil
        }
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        return now.addingTimeInterval(seconds)
    }

    static let projectionLabels = [
        ("cast_navigation", "导航投屏"),
        ("wifi_navigation", "Wi-Fi 导航"),
        ("bluetooth_pic_navigation", "蓝牙图片导航"),
        ("bluetooth_navigation", "蓝牙导航提示"),
        ("p2p_navigation", "Wi-Fi 直连"),
        ("sup_conf_network", "车辆网络配置"),
        ("dashboard_ble", "仪表蓝牙")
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
              let data = try? await request(method: "GET",
                 url: session.region.apiHost + "v5/scooter/detail/" + encode(vehicle.sn),
                 token: session.token, timeout: 4.5) else { return ([:], nil, vehicle.art) }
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
        guard !sn.isEmpty else { throw NiuKqiError.message("车辆 SN 为空") }
        let data = try await request(
            method: "GET",
            url: session.region.apiHost + "v5/ble/bleinfo?sn=" + encode(sn),
            token: session.token
        )
        return try parse(data, fallbackMac: nil)
    }

    /// Read-only battery estimate/SOC for the currently selected bound vehicle.
    static func fetchBatteryInfo(_ session: NiuKqiCloudSession, sn: String) async throws -> NiuKqiCloudBatteryInfo {
        let normalized = sn.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.range(of: "^[a-zA-Z0-9_-]{4,64}$", options: .regularExpression) != nil else {
            throw NiuKqiError.message("车辆 SN 无效")
        }
        let data = try await request(
            method: "GET",
            url: session.region.apiHost + "v3/motor_data/battery_info?sn=" + encode(normalized),
            token: session.token,
            keepEnvelope: true,
            timeout: 4.5,
            strictStatus: true
        )
        guard let info = parseBatteryInfo(response: data) else {
            throw NiuKqiError.message("云端电池数据无效")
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
        guard !mac.isEmpty else { throw NiuKqiError.message("车辆 MAC 为空") }
        let data = try await request(
            method: "GET",
            url: session.region.apiHost + "v5/device/bluetooth_secret?mac=" + encode(mac),
            token: session.token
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
                ? "账户已登录，读取车辆列表超时。请检查网络后重试。"
                : "账户已登录，无法连接小牛云。请检查手机能否上网。"
        }
        if let cloud = error as? NiuKqiError {
            switch cloud {
            case .message("车辆列表格式无效"), .message("车辆条目缺少 SN"):
                return "账户已登录，车辆列表格式异常。请导出日志反馈。"
            default:
                break
            }
        }
        return "账户已登录，但未能读取车辆列表。请在小牛 APP 中重新登录账号然后回到 Carwithin 重新登录账号尝试，或检查网络后重试。"
    }

    private static func readVehicleList(_ session: NiuKqiCloudSession) async throws -> [NiuKqiBoundVehicle] {
        let response = try await request(
            method: "GET",
            url: session.region.apiHost + "v5/scooter/list",
            token: session.token,
            keepEnvelope: true
        )
        return try parseBoundVehicles(response)
    }

    static func parseBoundVehicles(_ response: [String: Any]) throws -> [NiuKqiBoundVehicle] {
        guard let array = vehicleArray(in: response) else { throw NiuKqiError.message("车辆列表格式无效") }
        let vehicles = try array.map { item -> NiuKqiBoundVehicle in
            guard let sn = firstString(in: item, keys: ["sn_id", "sn"]) else { throw NiuKqiError.message("车辆条目缺少 SN") }
            let name = firstString(in: item, keys: ["scooter_name", "vehicleName", "nickName", "name", "vehicleNickName"]) ?? "车辆"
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
        guard !mac.isEmpty else { throw NiuKqiError.message("车辆凭据缺少 BLE MAC") }
        guard !password.isEmpty else { throw NiuKqiError.message("车辆凭据缺少 BLE 密码") }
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

    private static func request(method: String,
                                url: String,
                                token: String? = nil,
                                form: [String: String]? = nil,
                                keepEnvelope: Bool = false,
                                timeout: TimeInterval = 15,
                                strictStatus: Bool = false) async throws -> [String: Any] {
        guard let target = URL(string: url), target.scheme?.lowercased() == "https", target.host != nil else {
            throw NiuKqiError.message("无效的云端地址")
        }
        var request = URLRequest(url: target)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("1", forHTTPHeaderField: "X-No-Encrypt")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue(token, forHTTPHeaderField: "token") }
        if let form {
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
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration, delegate: DirectRequest(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NiuKqiError.message("云端未返回 HTTP 响应")
        }
        guard !(300...399).contains(http.statusCode) else {
            throw NiuKqiError.message("云端地址发生跳转，请检查区域或网络。")
        }
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw NiuKqiError.message("服务器返回了非 JSON 内容（HTTP \(http.statusCode)）")
        }
        if strictStatus {
            guard let status = cloudNumber(json["status"]), status == 0 else {
                let desc = json["desc"] as? String ?? "错误"
                throw NiuKqiError.message("小牛云返回 \(desc)")
            }
        } else {
            let status = json["status"] as? Int ?? 0
            if status != 0 {
                let desc = json["desc"] as? String ?? "错误"
                throw NiuKqiError.message("小牛云返回 \(desc)（status \(status)）")
            }
        }
        guard (200...299).contains(http.statusCode) else { throw NiuKqiError.message("云端请求失败") }
        if keepEnvelope { return json }
        return json["data"] as? [String: Any] ?? [:]
    }

    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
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
        if let identity {
            NiuKqiCloudMemorySession.clear(savedCredentialIdentity: identity)
        }
        return saved
    }

    func bind(_ id: UUID, matching value: NiuKqiCredentials) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let saved = read().0, saved.credential == value, saved.permits(id) else { return false }
        if saved.peer != nil { return true }
        let savedBinding = write(NiuSavedVehicle(credential: value, peer: id))
        if savedBinding { revision &+= 1 }
        return savedBinding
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
        if ok { NiuKqiCloudMemorySession.clear(savedCredentialIdentity: nil) }
        return ok
    }

    // An unbound ticket may authorize a first connection but must never send a photo.
    // Use one keychain snapshot for both the device binding and the current feature flags.
    func boundPhotoVehicle() -> NiuSavedVehicle? {
        lock.lock(); defer { lock.unlock() }
        return read().0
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
        return ProjectionSummary(label: value.vehicleLabel ?? value.bleName ?? value.maskedMac,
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
            return status == errSecItemNotFound ? "未载入车辆凭据" : "无法读取钥匙串，请解锁或重新导入"
        }
        return "已保存 \(credentials.vehicleLabel ?? credentials.bleName ?? "车辆") · \(credentials.maskedMac) · 协议 \(credentials.protocolVersion)"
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
        case .leaseOn: return "租赁开机"
        case .leaseOff: return "租赁关机"
        case .leaseSeat: return "租赁开坐垫"
        case .v35sStart: return "V35S 一键启动"
        case .v35sOff: return "V35S 关机"
        case .v35sArm: return "V35S 设防"
        case .v35sDisarm: return "V35S 解除"
        case .v35sAlarm: return "V35S 报警"
        case .v35sFind: return "V35S 寻车"
        case .v35lteUnlock: return "V35LTE 感应开锁"
        case .v35lteLock: return "V35LTE 关锁"
        case .powerToggle: return "开关电门、遥控器单击启动键"
        case .remoteDoubleClick: return "遥控器双击"
        case .hidPair: return "开启 HID 配对 / 遥控器长按 2S"
        case .hidBindTrigger: return "触发 HID 绑定"
        case .hidStatus: return "获取当前 HID 状态"
        case .hidUnbind: return "取消 HID 绑定"
        case .hidBindResult: return "HID 绑定结果通知"
        case .hidMultiBindResult: return "多设备 HID 绑定结果通知"
        case .hidBindList: return "查询所有 HID 绑定信息"
        case .hidCalibrationStart: return "开始 HID 距离校准"
        case .hidCalibrationResult: return "HID 距离校准结果查询"
        case .multimediaPair: return "多媒体配对"
        case .multimediaBindResult: return "多媒体绑定结果通知"
        case .multimediaUnbind: return "取消指定设备多媒体绑定"
        case .multimediaStatus: return "获取当前多媒体状态"
        case .multimediaBindList: return "查询所有多媒体绑定信息"
        case .ancsAppIDDownload: return "下发 ANCS AppID 列表（多帧）"
        case .ancsAppIDList: return "获取 ANCS AppID 列表"
        case .pairKey1: return "配对钥匙 1"
        case .pairKey2: return "配对钥匙 2"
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
        case .projectionInfo: return "投屏信息"
        case .dbCommand: return "仪表命令"
        case .appCommand: return "车端 App 命令"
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
    static let unsupported = "当前车辆明确不支持蓝牙图片导航，未开启图片通道。"
    static let changed = "车辆授权失效或绑定已变化，未发送图片。"
    static let busy = "蓝牙图片通道已占用，请等待上一张图片结束。"

    static func refusal(vehicle: NiuSavedVehicle?, authorized: NiuKqiCredentials,
                        binding: NiuLiveVehicleConnectionContext) -> String? {
        guard let vehicle, vehicle.peer == binding.peerIdentifier,
              binding.connectionGeneration > 0, [10, 20, 21].contains(binding.protocolVersion),
              vehicle.credential.normalizedMac == authorized.normalizedMac,
              vehicle.credential.protocolVersion == binding.protocolVersion else { return changed }
        if vehicle.credential.projectionFeatures?["bluetooth_pic_navigation"] == false { return unsupported }
        return vehicle.credential == authorized ? nil : changed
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
        case .acknowledgementTimeout: return "仪表图片回执超时"
        case .sessionNotBound, .sessionMismatch: return changed
        case .notConnected, .disconnected: return "蓝牙连接已断开"
        default: return error.description
        }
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

    init?(context: NiuLiveVehicleConnectionContext, mtu: Int, key: String) {
        guard [10, 20, 21].contains(context.protocolVersion), context.connectionGeneration > 0,
              (23...517).contains(mtu) else { return nil }
        let storedKey: String?
        if context.protocolVersion == 21 {
            // v2.1 frames/ACKs are not encrypted with the v20 session block;
            // an empty or legacy key is deliberately ignored.
            storedKey = nil
        } else {
            guard (key.utf8.count == 16 || (key.count == 32 && key.allSatisfy { $0.isASCII && $0.isHexDigit })),
                  (try? NiuKqiCrypto.keyData(key).count) == 16 else { return nil }
            storedKey = key
        }
        peerUUID = context.peerIdentifier
        connectionGeneration = context.connectionGeneration
        protocolVersion = context.protocolVersion
        self.mtu = mtu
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
        var label: String { self == .enter ? "进入图片导航" : "读取导航状态" }
    }
    var writePreparation: ((Data, @escaping (Bool) -> Void) -> Void)?
    private var pending: Preparation?
    private var written = false
    private var replied = false
    private(set) var navigationPreparation: NiuPhotoPreparation = .required
    private(set) var preparationMessage: String?

    func requestNavigationStart() {
        guard navigationPreparation == .required else { return }
        sendPreparation(.enter)
    }

    private func sendPreparation(_ stage: Preparation) {
        pending = stage
        written = false
        replied = false
        navigationPreparation = .pending
        preparationMessage = stage.label + " · 等待写入和仪表确认"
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
            self.preparationMessage = stage.label + " · 等待仪表业务确认"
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
            preparationMessage = stage.label + " · 业务回执匹配"
        case stage.rawValue + 0xA0, stage.rawValue + 0xC0:
            stopPreparation()
            preparationMessage = stage.label + " · 仪表拒绝本次请求，未发送图片"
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
        preparationMessage = stage.label + "失败，请重新连接并授权"
    }

    func endAuthorizedNavigationModule() {
        stopPreparation()
        writePreparation = nil
        active = false
        key = nil
    }
}

enum NiuPhotoModel: String, CaseIterable {
    case wind, fxWind, mtSport2026, fxtSport, nxtSport, play
    var needsVerification: Bool { self == .nxtSport || self == .play }
    static var current: Self {
        get { Self(rawValue: UserDefaults.standard.string(forKey: "niu.photo.model") ?? "") ?? .wind }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "niu.photo.model") }
    }
    var title: String {
        switch self {
        case .wind: return "小牛 NX 风速 2026 4.3 寸"
        case .fxWind: return "小牛 FX 风速 2026 4.3 寸"
        case .play: return "小牛 NXT Play 2024 5 寸"
        case .mtSport2026: return "小牛 MT Sport 2026 4.3 寸"
        case .fxtSport: return "小牛 FXT Sport 2025 5 寸"
        case .nxtSport: return "小牛 NXT Sport 2025 5 寸"
        }
    }
    var repeatsByDefault: Bool { self != .wind && self != .fxWind }
    func initial(_ field: NiuPhotoField) -> Int {
        switch (self, field) {
        case (.play, .limit): return 3500
        case (.play, .first), (.mtSport2026, .first), (.fxtSport, .first), (.nxtSport, .first): return 50
        case (.mtSport2026, .next): return 70
        default: return field.spec.initial
        }
    }
}

enum NiuPhotoField: String, CaseIterable {
    case width, height, limit, first, next, interval, payload, group
    var spec: (title: String, unit: String, range: ClosedRange<Int>, initial: Int, icon: String) {
        switch self {
        case .width: return ("图片宽度", "px", 64...1024, 345, "arrow.left.and.right")
        case .height: return ("图片高度", "px", 64...1024, 255, "arrow.up.and.down")
        case .limit: return ("图片大小上限", "字节", 1024...9216, 9216, "photo")
        case .first: return ("首图 JPEG 质量", "%", 1...100, 40, "slider.horizontal.3")
        case .next: return ("后续 JPEG 质量", "%", 1...100, 30, "slider.horizontal.3")
        case .interval: return ("最短发送间隔", "ms", 0...60000, 300, "timer")
        case .payload: return ("分片载荷上限", "字节", 64...501, 501, "square.stack")
        case .group: return ("每组确认片数", "片", 1...30, 30, "checkmark.shield")
        }
    }

    static let sizePresets = [4096, 6144, 9216]
    static func sizeLabel(_ bytes: Int) -> String {
        let kib = bytes % 1024 == 0 ? String(bytes / 1024) : String(format: "%.2f", Double(bytes) / 1024)
        return "\(kib) KiB · \(bytes) 字节"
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
