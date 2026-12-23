import Foundation
import CryptoKit

/// Backgrounding is not a disconnect request. Only an existing, authorized
/// continuous projection can keep sending images, never a diagnostic test.
enum NiuBluetoothBackgroundAction: Equatable {
    case cancelPending, keepConnection, continueProjection

    static func resolve(connected: Bool, pendingSetup: Bool, authorized: Bool,
                        continuousProjection: Bool) -> Self {
        guard connected, !pendingSetup else { return .cancelPending }
        return authorized && continuousProjection ? .continueProjection : .keepConnection
    }
}

enum NiuBluetoothProtocolVersion: Int, CaseIterable, Sendable {
    case auto = 0
    case v10 = 10
    case v20 = 20
    case v21 = 21

    var title: String {
        switch self {
        case .auto: return CWL("自动")
        case .v10: return "10"
        case .v20: return "20"
        case .v21: return "21"
        }
    }
}

enum NiuBluetoothSettingsField: String, CaseIterable, Sendable {
    case scanDuration
    case connectTimeout
    case discoveryTimeout
    case maximumDevices
    case jpegWidth
    case jpegHeight
    case firstQuality
    case subsequentQuality
    case minimumImageLength
    case slowRefresh
    case fastRefresh
    case busyTimeout
    case protocolVersion
    case mtu
    case payloadLimit
    case ackGroupSize

    static var numericFields: [NiuBluetoothSettingsField] { allCases.filter { $0 != .protocolVersion } }

    var title: String {
        switch self {
        case .scanDuration: return CWL("扫描时长")
        case .connectTimeout: return CWL("连接超时")
        case .discoveryTimeout: return CWL("服务发现超时")
        case .maximumDevices: return CWL("最多显示设备")
        case .jpegWidth: return CWL("预览宽度")
        case .jpegHeight: return CWL("预览高度")
        case .firstQuality: return CWL("首帧 JPEG 质量")
        case .subsequentQuality: return CWL("后续 JPEG 质量")
        case .minimumImageLength: return CWL("最小图片长度")
        case .slowRefresh: return CWL("慢速刷新间隔（<30 km/h）")
        case .fastRefresh: return CWL("快速刷新间隔（≥30 km/h）")
        case .busyTimeout: return CWL("忙时超时")
        case .protocolVersion: return CWL("协议版本")
        case .mtu: return "MTU"
        case .payloadLimit: return CWL("分片有效载荷上限")
        case .ackGroupSize: return CWL("每组确认片数")
        }
    }

    var unit: String {
        switch self {
        case .scanDuration, .connectTimeout, .discoveryTimeout: return CWL("秒")
        case .maximumDevices: return CWL("个")
        case .jpegWidth, .jpegHeight: return CWL("像素")
        case .firstQuality, .subsequentQuality: return "%"
        case .minimumImageLength, .mtu, .payloadLimit: return CWL("字节")
        case .slowRefresh, .fastRefresh, .busyTimeout: return "ms"
        case .ackGroupSize: return CWL("片")
        case .protocolVersion: return ""
        }
    }

    var range: ClosedRange<Int>? {
        switch self {
        case .scanDuration, .connectTimeout, .discoveryTimeout: return 3...60
        case .maximumDevices: return 5...100
        case .jpegWidth, .jpegHeight: return 64...1024
        case .firstQuality, .subsequentQuality: return 1...100
        case .minimumImageLength: return 0...65535
        case .slowRefresh, .fastRefresh, .busyTimeout: return 100...60000
        case .mtu: return 23...517
        case .payloadLimit: return 1...506
        case .ackGroupSize: return 1...255
        case .protocolVersion: return nil
        }
    }

    var rangeText: String {
        switch self {
        case .scanDuration, .connectTimeout, .discoveryTimeout: return CWL("3–60 秒")
        case .maximumDevices: return CWL("5–100 个")
        case .jpegWidth, .jpegHeight: return CWL("64–1024 像素")
        case .firstQuality, .subsequentQuality: return "1–100%"
        case .minimumImageLength: return CWL("0–65535 字节")
        case .slowRefresh, .fastRefresh, .busyTimeout: return "100–60000 ms"
        case .mtu: return CWL("23–517 字节")
        case .payloadLimit: return CWL("0（自动）或 1–506 字节")
        case .ackGroupSize: return CWL("1–255 片")
        case .protocolVersion: return CWL("自动 / 10 / 20 / 21")
        }
    }

    func isValid(_ value: Int) -> Bool {
        if self == .payloadLimit {
            return value == 0 || (range?.contains(value) ?? false)
        }
        return range?.contains(value) ?? true
    }

    var invalidMessage: String {
        CWL("{1}需为 {2}。", [String(describing: (title)), String(describing: (rangeText))])
    }
}

enum NiuLocalCapability: String, CaseIterable, Sendable {
    case unknown
    case wifi
    case bleImage
    case bleDirection

    var title: String {
        switch self {
        case .unknown: return CWL("未确认")
        case .wifi: return CWL("Wi-Fi 投屏")
        case .bleImage: return CWL("蓝牙图片")
        case .bleDirection: return CWL("蓝牙方向")
        }
    }

    var guidance: String {
        switch self {
        case .unknown:
            return CWL("本地能力未确认；只看 GATT，不推断投屏方式。")
        case .wifi:
            return CWL("本地建议：优先用 Wi-Fi 投屏；蓝牙仅用于发现/连接。")
        case .bleImage:
            return CWL("本地建议：准备导航图片传输；需已授权的本地适配器，未接入车辆授权。")
        case .bleDirection:
            return CWL("本地建议：准备导航方向语义传输；需已授权的本地适配器，未接入车辆授权。")
        }
    }
}

/// Pure property snapshot so role tests do not need CoreBluetooth.
struct NiuBLECharacteristicProperties: OptionSet, Sendable {
    let rawValue: UInt

    static let read = NiuBLECharacteristicProperties(rawValue: 1 << 0)
    static let write = NiuBLECharacteristicProperties(rawValue: 1 << 1)
    static let writeWithoutResponse = NiuBLECharacteristicProperties(rawValue: 1 << 2)
    static let notify = NiuBLECharacteristicProperties(rawValue: 1 << 3)
    static let indicate = NiuBLECharacteristicProperties(rawValue: 1 << 4)
}

struct NiuBLECharacteristicDescriptor: Equatable, Sendable {
    let uuid: String
    let properties: NiuBLECharacteristicProperties
}

struct NiuBLECharacteristicRoles: Equatable, Sendable {
    let notifyUUID: String
    let transmitUUID: String
    let transmitSupportsWrite: Bool
    let transmitSupportsWriteWithoutResponse: Bool

    /// A resolved receive role always requires the exact notify characteristic.
    var isSubscribable: Bool { true }
    var isTransmitAvailable: Bool { transmitSupportsWrite || transmitSupportsWriteWithoutResponse }
    /// The internal navigation transport only performs acknowledged writes.
    var isAcknowledgedWriteAvailable: Bool { transmitSupportsWrite }
}

enum NiuBLECharacteristicWriteMode: Equatable, Sendable {
    case withResponse
    case withoutResponse
}

/// Pure write-mode selection. Acknowledged writes are always preferred; the
/// unacknowledged fallback is allowed only for the eligible phone-hotspot
/// compatibility selected TX role. Other callers fail closed without `.write`.
enum NiuBLECharacteristicWriteModeSelector {
    static func select(supportsWrite: Bool,
                       supportsWriteWithoutResponse: Bool,
                       allowsWithoutResponseFallback: Bool) -> NiuBLECharacteristicWriteMode? {
        if supportsWrite { return .withResponse }
        if allowsWithoutResponseFallback && supportsWriteWithoutResponse { return .withoutResponse }
        return nil
    }
}

enum NiuBLECharacteristicRoleFailure: Equatable, Sendable {
    case serviceMissing
    case ambiguousService(Int)
    case missingNotify
    case ambiguousNotify(Int)
    case notifyPropertyMissing
    case missingTransmit
    case ambiguousTransmit(Int)
    case transmitPropertyMissing

    var guidance: String {
        switch self {
        case .serviceMissing:
            return CWL("未识别到精确的小牛 GATT 服务。")
        case .ambiguousService(let count):
            return CWL("发现 {1} 个同 UUID 的小牛服务，无法确定唯一服务。", [String(describing: (count))])
        case .missingNotify:
            return CWL("缺少通知特征（8ec94e31…）。")
        case .ambiguousNotify(let count):
            return CWL("通知特征重复（{1} 个），无法确定唯一特征。", [String(describing: (count))])
        case .notifyPropertyMissing:
            return CWL("通知特征存在，但没有 notify 属性。")
        case .missingTransmit:
            return CWL("缺少 TX 特征（8ec94e32…）。")
        case .ambiguousTransmit(let count):
            return CWL("TX 特征重复（{1} 个），无法确定唯一特征。", [String(describing: (count))])
        case .transmitPropertyMissing:
            return CWL("TX 特征存在，但没有可写属性。")
        }
    }
}

enum NiuBLECharacteristicRoleResolution: Equatable, Sendable {
    case notChecked
    case unavailable(NiuBLECharacteristicRoleFailure)
    case resolved(NiuBLECharacteristicRoles)

    var roles: NiuBLECharacteristicRoles? {
        if case .resolved(let roles) = self { return roles }
        return nil
    }
}

/// Resolves only the two exact NIU roles. It ignores unrelated characteristics,
/// requires one unique exact service, one unique exact notify UUID with notify,
/// and one unique exact TX UUID with write and/or write-without-response.
enum NiuBLECharacteristicRoleResolver {
    static func resolve(match: NiuBluetoothServiceMatch?,
                        exactServiceCount: Int,
                        characteristics: [NiuBLECharacteristicDescriptor]) -> NiuBLECharacteristicRoleResolution {
        guard let match else { return .unavailable(.serviceMissing) }
        guard exactServiceCount > 0 else { return .unavailable(.serviceMissing) }
        guard exactServiceCount == 1 else {
            return .unavailable(.ambiguousService(exactServiceCount))
        }
        guard match.characteristicUUIDs.count == 2 else {
            return .unavailable(.missingNotify)
        }
        let notifyUUID = match.characteristicUUIDs[0].lowercased()
        let transmitUUID = match.characteristicUUIDs[1].lowercased()
        let normalized = characteristics.map {
            NiuBLECharacteristicDescriptor(uuid: $0.uuid.lowercased(), properties: $0.properties)
        }

        let notifyMatches = normalized.filter { $0.uuid == notifyUUID }
        guard !notifyMatches.isEmpty else { return .unavailable(.missingNotify) }
        guard notifyMatches.count == 1 else {
            return .unavailable(.ambiguousNotify(notifyMatches.count))
        }
        guard notifyMatches[0].properties.contains(.notify) else {
            return .unavailable(.notifyPropertyMissing)
        }

        let transmitMatches = normalized.filter { $0.uuid == transmitUUID }
        guard !transmitMatches.isEmpty else { return .unavailable(.missingTransmit) }
        guard transmitMatches.count == 1 else {
            return .unavailable(.ambiguousTransmit(transmitMatches.count))
        }
        let transmit = transmitMatches[0]
        guard transmit.properties.contains(.write) || transmit.properties.contains(.writeWithoutResponse) else {
            return .unavailable(.transmitPropertyMissing)
        }

        return .resolved(NiuBLECharacteristicRoles(
            notifyUUID: notifyUUID,
            transmitUUID: transmitUUID,
            transmitSupportsWrite: transmit.properties.contains(.write),
            transmitSupportsWriteWithoutResponse: transmit.properties.contains(.writeWithoutResponse)
        ))
    }
}

/// One already-discovered characteristic and the service that exposed it.
/// Used only by the scoped FX Pro 2025 phone-hotspot all-service resolver so
/// notify, TX and the read-only ticket characteristic may live on different services.
struct NiuFXProCharacteristicDescriptor: Equatable, Sendable {
    let serviceUUID: String
    let uuid: String
    let properties: NiuBLECharacteristicProperties

    init(serviceUUID: String, uuid: String, properties: NiuBLECharacteristicProperties) {
        self.serviceUUID = serviceUUID.lowercased()
        self.uuid = uuid.lowercased()
        self.properties = properties
    }
}

enum NiuFXProDiscoveryFailure: Error, Equatable, Sendable {
    case credentialUnavailable
    case credentialProtocolUnsupported
    case missingNotify
    case ambiguousNotify(Int)
    case notifyPropertyMissing
    case missingTransmit
    case ambiguousTransmit(Int)
    case transmitPropertyMissing
    case protocolMismatch(otherProtocolVersion: Int)
    case ticketAmbiguous(Int)
    case ticketReadUnsupported

    var logLabel: String {
        switch self {
        case .credentialUnavailable: return "FXDiscoveryCredentialUnavailable"
        case .credentialProtocolUnsupported: return "FXDiscoveryCredentialProtocolUnsupported"
        case .missingNotify: return "FXDiscoveryNotifyMissing"
        case .ambiguousNotify: return "FXDiscoveryNotifyAmbiguous"
        case .notifyPropertyMissing: return "FXDiscoveryNotifyPropertyMissing"
        case .missingTransmit: return "FXDiscoveryTransmitMissing"
        case .ambiguousTransmit: return "FXDiscoveryTransmitAmbiguous"
        case .transmitPropertyMissing: return "FXDiscoveryTransmitPropertyMissing"
        case .protocolMismatch: return "FXDiscoveryProtocolMismatch"
        case .ticketAmbiguous: return "FXDiscoveryTicketAmbiguous"
        case .ticketReadUnsupported: return "FXDiscoveryTicketUnreadable"
        }
    }

    var guidance: String {
        switch self {
        case .credentialUnavailable:
            return CWL("当前车辆凭据不可用，无法确定协议或校验票据。")
        case .credentialProtocolUnsupported:
            return CWL("当前账户车辆凭据协议不是 20/21，未启用 FX 票据流程。")
        case .missingNotify:
            return CWL("所有 GATT 服务中均未找到匹配协议的 NIU 通知特征。")
        case .ambiguousNotify(let count):
            return CWL("所有 GATT 服务中发现 {1} 个同 UUID 通知特征，无法安全确定唯一角色。", [String(describing: (count))])
        case .notifyPropertyMissing:
            return CWL("匹配的通知特征缺少通知属性。")
        case .missingTransmit:
            return CWL("所有 GATT 服务中均未找到匹配协议的 NIU TX 特征。")
        case .ambiguousTransmit(let count):
            return CWL("所有 GATT 服务中发现 {1} 个同 UUID TX 特征，无法安全确定唯一角色。", [String(describing: (count))])
        case .transmitPropertyMissing:
            return CWL("匹配的 TX 特征缺少写入属性。")
        case .protocolMismatch(let other):
            return CWL("发现协议 v{1} 的通知/TX 配对，但与当前凭据协议不一致。", [String(describing: (other))])
        case .ticketAmbiguous(let count):
            return CWL("发现 {1} 个设备票据特征，无法安全确定唯一票据来源。", [String(describing: (count))])
        case .ticketReadUnsupported:
            return CWL("发现设备票据特征但缺少读取属性，无法在授权前读取票据。")
        }
    }
}

enum NiuFXProTicketCharacteristic: Equatable, Sendable {
    case absent
    case present(serviceUUID: String)
}

struct NiuFXProAllServiceResolution: Equatable, Sendable {
    let protocolVersion: Int
    let roles: NiuBLECharacteristicRoles
    let notifyServiceUUID: String
    let transmitServiceUUID: String
    let ticket: NiuFXProTicketCharacteristic
}

/// Select transport roles only. Present tickets are still verified before authorization.
enum NiuFXProAllServiceResolver {
    static let ticketUUID = "7ee484ea-fbc4-11ed-be56-0242ac120002"
    static let supportedProtocolVersions = [20, 21]

    static func notifyUUID(for protocolVersion: Int) -> String? {
        switch protocolVersion {
        case 20: return "8ec94e31-f315-4f60-9fb8-838830daea51"
        case 21: return "8ec94e31-f315-4f60-9fb8-838830daea52"
        default: return nil
        }
    }

    static func transmitUUID(for protocolVersion: Int) -> String? {
        switch protocolVersion {
        case 20: return "8ec94e32-f315-4f60-9fb8-838830daea51"
        case 21: return "8ec94e32-f315-4f60-9fb8-838830daea52"
        default: return nil
        }
    }

    static func diagnostic(_ entries: [NiuFXProCharacteristicDescriptor], credential: Int) -> String {
        // Only counts, never identifiers or ticket data.
        func counts(_ uuid: String?, usable: (NiuFXProCharacteristicDescriptor) -> Bool) -> String {
            let matches = entries.filter { $0.uuid == uuid }
            return "\(matches.filter(usable).count)/\(matches.count)"
        }
        let roles = supportedProtocolVersions.map { version in
            let rx = counts(notifyUUID(for: version)) { $0.properties.contains(.notify) || $0.properties.contains(.indicate) }
            let tx = counts(transmitUUID(for: version)) { $0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse) }
            return CWL("v{1} 通知 {2} 写入 {3}", [String(describing: (version)), String(describing: (rx)), String(describing: (tx))])
        }
        let ticket = counts(ticketUUID) { $0.properties.contains(.read) }
        return CWL("GATT 凭据 v{1}（可用/总数）· ", [String(describing: (credential))]) + roles.joined(separator: " · ") + CWL(" · 票据 {1}", [String(describing: (ticket))])
    }

    static func resolve(characteristics: [NiuFXProCharacteristicDescriptor],
                        credentialProtocolVersion: Int,
                        allowHotspotV21: Bool = false) -> Result<NiuFXProAllServiceResolution, NiuFXProDiscoveryFailure> {
        // Only provisioning over the phone hotspot requires v21. Preserve the account record.
        if allowHotspotV21 && credentialProtocolVersion == 20 {
            return resolve(characteristics: characteristics, credentialProtocolVersion: 21)
        }
        guard supportedProtocolVersions.contains(credentialProtocolVersion),
              let expectedNotify = notifyUUID(for: credentialProtocolVersion),
              let expectedTransmit = transmitUUID(for: credentialProtocolVersion) else {
            return .failure(.credentialProtocolUnsupported)
        }
        let normalized = characteristics.map {
            NiuFXProCharacteristicDescriptor(serviceUUID: $0.serviceUUID, uuid: $0.uuid,
                                             properties: $0.properties)
        }
        let tickets = normalized.filter { $0.uuid == ticketUUID }
        guard tickets.count <= 1 else { return .failure(.ticketAmbiguous(tickets.count)) }
        let ticket: NiuFXProTicketCharacteristic
        if let ticketCharacteristic = tickets.first {
            guard ticketCharacteristic.properties.contains(.read) else {
                return .failure(.ticketReadUnsupported)
            }
            ticket = .present(serviceUUID: ticketCharacteristic.serviceUUID)
        } else {
            ticket = .absent
        }

        let notifyMatches = normalized.filter { $0.uuid == expectedNotify }
        let transmitMatches = normalized.filter { $0.uuid == expectedTransmit }
        guard notifyMatches.count <= 1 else { return .failure(.ambiguousNotify(notifyMatches.count)) }
        guard transmitMatches.count <= 1 else { return .failure(.ambiguousTransmit(transmitMatches.count)) }

        func hasCoherentOtherPair(_ version: Int) -> Bool {
            guard version != credentialProtocolVersion,
                  let otherNotify = notifyUUID(for: version),
                  let otherTransmit = transmitUUID(for: version) else { return false }
            let notify = normalized.filter { $0.uuid == otherNotify }
            let transmit = normalized.filter { $0.uuid == otherTransmit }
            guard notify.count == 1, transmit.count == 1 else { return false }
            let notifyCapable = notify[0].properties.contains(.notify)
                || notify[0].properties.contains(.indicate)
            let transmitWritable = transmit[0].properties.contains(.write)
                || transmit[0].properties.contains(.writeWithoutResponse)
            return notifyCapable && transmitWritable
        }
        let otherProtocol = supportedProtocolVersions.first { $0 != credentialProtocolVersion }
        if notifyMatches.isEmpty || transmitMatches.isEmpty {
            if let otherProtocol, hasCoherentOtherPair(otherProtocol) {
                return .failure(.protocolMismatch(otherProtocolVersion: otherProtocol))
            }
            return .failure(notifyMatches.isEmpty ? .missingNotify : .missingTransmit)
        }
        guard notifyMatches[0].properties.contains(.notify)
                || notifyMatches[0].properties.contains(.indicate) else {
            return .failure(.notifyPropertyMissing)
        }
        let transmit = transmitMatches[0]
        guard transmit.properties.contains(.write) || transmit.properties.contains(.writeWithoutResponse) else {
            return .failure(.transmitPropertyMissing)
        }
        return .success(NiuFXProAllServiceResolution(
            protocolVersion: credentialProtocolVersion,
            roles: NiuBLECharacteristicRoles(
                notifyUUID: expectedNotify,
                transmitUUID: expectedTransmit,
                transmitSupportsWrite: transmit.properties.contains(.write),
                transmitSupportsWriteWithoutResponse: transmit.properties.contains(.writeWithoutResponse)),
            notifyServiceUUID: notifyMatches[0].serviceUUID,
            transmitServiceUUID: transmit.serviceUUID,
            ticket: ticket))
    }
}

/// Pure readiness gate for an explicitly injected navigation provider. It never
/// grants authorization; it only rejects stale, mismatched or unready values.
enum NiuBLENavigationBindingValidator {
    static func isReady(providerReady: Bool,
                        providerPeer: UUID,
                        providerEpoch: Int,
                        providerProtocolVersion: Int,
                        providerMTU: Int,
                        expectedPeer: UUID,
                        expectedEpoch: Int,
                        expectedProtocolVersion: Int,
                        maximumWriteLength: Int) -> Bool {
        guard providerReady,
              providerPeer == expectedPeer,
              providerEpoch == expectedEpoch,
              providerProtocolVersion == expectedProtocolVersion,
              NiuBluetoothSettings.validProtocolVersions.contains(providerProtocolVersion),
              (23...517).contains(providerMTU),
              maximumWriteLength > 0 else {
            return false
        }
        return true
    }
}

/// One remembered GATT dashboard. Only an opaque SHA-256 device hash, inferred
/// protocol and a user-chosen local capability are stored; never authorization.
struct NiuLocalDashboardProfile: Equatable, Sendable {
    static let hashKey = "niuBluetooth.localDashboard.hash"
    static let protocolKey = "niuBluetooth.localDashboard.protocolVersion"
    static let capabilityKey = "niuBluetooth.localDashboard.capability"

    let deviceHash: String
    let protocolVersion: Int
    var capability: NiuLocalCapability

    init?(deviceHash: String, protocolVersion: Int, capability: NiuLocalCapability) {
        guard Self.isValidHash(deviceHash),
              NiuBluetoothSettings.validProtocolVersions.contains(protocolVersion) else { return nil }
        self.deviceHash = deviceHash
        self.protocolVersion = protocolVersion
        self.capability = capability
    }

    static func make(identifier: String, protocolVersion: Int, capability: NiuLocalCapability) -> NiuLocalDashboardProfile? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return NiuLocalDashboardProfile(deviceHash: hashIdentifier(trimmed),
                                        protocolVersion: protocolVersion,
                                        capability: capability)
    }

    static func hashIdentifier(_ identifier: String) -> String {
        let normalized = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data("carkit.niu.local-dashboard.v1:\(normalized)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func isValidHash(_ hash: String) -> Bool {
        guard hash.count == 64 else { return false }
        let allowed = CharacterSet(charactersIn: "0123456789abcdef")
        return hash.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    func matches(identifier: String) -> Bool {
        deviceHash == Self.hashIdentifier(identifier)
    }

    func canEditCapability(connectedDeviceHash: String?) -> Bool {
        connectedDeviceHash == nil || connectedDeviceHash == deviceHash
    }

    var maskedDigest: String {
        String(deviceHash.prefix(12)) + "…"
    }

    static func load(defaults: UserDefaults = .standard) -> NiuLocalDashboardProfile? {
        guard let hash = defaults.string(forKey: hashKey),
              let number = defaults.object(forKey: protocolKey) as? NSNumber,
              let rawCapability = defaults.string(forKey: capabilityKey),
              let capability = NiuLocalCapability(rawValue: rawCapability),
              let profile = NiuLocalDashboardProfile(deviceHash: hash,
                                                     protocolVersion: number.intValue,
                                                     capability: capability) else {
            clear(defaults: defaults)
            return nil
        }
        return profile
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(deviceHash, forKey: Self.hashKey)
        defaults.set(protocolVersion, forKey: Self.protocolKey)
        defaults.set(capability.rawValue, forKey: Self.capabilityKey)
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: hashKey)
        defaults.removeObject(forKey: protocolKey)
        defaults.removeObject(forKey: capabilityKey)
    }
}

enum NiuProtocolVersionSource: String, Equatable, Sendable {
    case manual
    case live
    case localProfile
    case example
}

struct NiuProtocolVersionResolution: Equatable, Sendable {
    let version: Int
    let source: NiuProtocolVersionSource
    let label: String
}

extension NiuBluetoothSettings {
    /// Manual wins, then the current live result, then a saved profile only when
    /// strictly offline (no connected/connecting device), then example 21.
    func resolveProtocolVersion(detectedVersion: Int?,
                                connectedDeviceHash: String?,
                                localProfile: NiuLocalDashboardProfile?) -> NiuProtocolVersionResolution {
        resolveProtocolVersion(detectedVersion: detectedVersion,
                               eligibleLocalProfile: connectedDeviceHash == nil ? localProfile : nil)
    }

    func resolveProtocolVersion(detectedVersion: Int?,
                                eligibleLocalProfile: NiuLocalDashboardProfile?) -> NiuProtocolVersionResolution {
        switch protocolVersion {
        case .v10:
            return NiuProtocolVersionResolution(version: 10, source: .manual, label: CWL("手动 10"))
        case .v20:
            return NiuProtocolVersionResolution(version: 20, source: .manual, label: CWL("手动 20"))
        case .v21:
            return NiuProtocolVersionResolution(version: 21, source: .manual, label: CWL("手动 21"))
        case .auto:
            if let detectedVersion, Self.validProtocolVersions.contains(detectedVersion) {
                return NiuProtocolVersionResolution(version: detectedVersion, source: .live,
                                                    label: CWL("自动（按检测 {1}）", [String(describing: (detectedVersion))]))
            }
            if let eligibleLocalProfile {
                return NiuProtocolVersionResolution(version: eligibleLocalProfile.protocolVersion,
                                                    source: .localProfile,
                                                    label: CWL("自动（本地档案 {1}）", [String(describing: (eligibleLocalProfile.protocolVersion))]))
            }
            return NiuProtocolVersionResolution(version: 21, source: .example, label: CWL("自动（示例 21）"))
        }
    }
}

struct NiuBluetoothSettingsValidation: Equatable, Sendable {
    let errors: [NiuBluetoothSettingsField: String]

    var isValid: Bool { errors.isEmpty }

    func error(for field: NiuBluetoothSettingsField) -> String? { errors[field] }
}

struct NiuBluetoothPreviewEstimate: Equatable, Sendable {
    let width: Int
    let height: Int
    let byteCount: Int
    let metadataByteCount: Int
    let payloadBudget: Int
    let chunkCount: Int
    let ackGroupCount: Int
    let isSkipped: Bool
    let slowRefreshMilliseconds: Int
    let fastRefreshMilliseconds: Int
    let busyTimeoutMilliseconds: Int
}

/// Persistent, independent BLE connection, JPEG preview and transport estimates.
struct NiuBluetoothSettings: Equatable, Sendable {
    static let metadataByteCount = 12
    static let validProtocolVersions = [10, 20, 21]
    static var numericFields: [NiuBluetoothSettingsField] { NiuBluetoothSettingsField.numericFields }

    var scanDurationSeconds = 12
    var connectTimeoutSeconds = 12
    var discoveryTimeoutSeconds = 8
    var maximumDevices = 40

    var jpegWidth = 345
    var jpegHeight = 255
    var firstJPEGQuality = 50
    var subsequentJPEGQuality = 70
    var minimumImageLength = 2048
    var slowRefreshMilliseconds = 2000
    var fastRefreshMilliseconds = 3000
    var busyTimeoutMilliseconds = 4000

    var protocolVersion: NiuBluetoothProtocolVersion = .auto
    var mtu = 100
    var payloadLimit = 0
    var ackGroupSize = 30

    static func key(for field: NiuBluetoothSettingsField) -> String {
        "niuBluetooth.settings.\(field.rawValue)"
    }

    func value(for field: NiuBluetoothSettingsField) -> Int {
        switch field {
        case .scanDuration: return scanDurationSeconds
        case .connectTimeout: return connectTimeoutSeconds
        case .discoveryTimeout: return discoveryTimeoutSeconds
        case .maximumDevices: return maximumDevices
        case .jpegWidth: return jpegWidth
        case .jpegHeight: return jpegHeight
        case .firstQuality: return firstJPEGQuality
        case .subsequentQuality: return subsequentJPEGQuality
        case .minimumImageLength: return minimumImageLength
        case .slowRefresh: return slowRefreshMilliseconds
        case .fastRefresh: return fastRefreshMilliseconds
        case .busyTimeout: return busyTimeoutMilliseconds
        case .protocolVersion: return protocolVersion.rawValue
        case .mtu: return mtu
        case .payloadLimit: return payloadLimit
        case .ackGroupSize: return ackGroupSize
        }
    }

    mutating func setValue(_ value: Int, for field: NiuBluetoothSettingsField) {
        switch field {
        case .scanDuration: scanDurationSeconds = value
        case .connectTimeout: connectTimeoutSeconds = value
        case .discoveryTimeout: discoveryTimeoutSeconds = value
        case .maximumDevices: maximumDevices = value
        case .jpegWidth: jpegWidth = value
        case .jpegHeight: jpegHeight = value
        case .firstQuality: firstJPEGQuality = value
        case .subsequentQuality: subsequentJPEGQuality = value
        case .minimumImageLength: minimumImageLength = value
        case .slowRefresh: slowRefreshMilliseconds = value
        case .fastRefresh: fastRefreshMilliseconds = value
        case .busyTimeout: busyTimeoutMilliseconds = value
        case .protocolVersion: protocolVersion = NiuBluetoothProtocolVersion(rawValue: value) ?? .auto
        case .mtu: mtu = value
        case .payloadLimit: payloadLimit = value
        case .ackGroupSize: ackGroupSize = value
        }
    }

    func validate() -> NiuBluetoothSettingsValidation {
        var errors: [NiuBluetoothSettingsField: String] = [:]
        for field in Self.numericFields where !field.isValid(value(for: field)) {
            errors[field] = field.invalidMessage
        }
        return NiuBluetoothSettingsValidation(errors: errors)
    }

    static func load(defaults: UserDefaults = .standard) -> NiuBluetoothSettings {
        var settings = NiuBluetoothSettings()
        for field in numericFields {
            guard let number = defaults.object(forKey: key(for: field)) as? NSNumber else { continue }
            let value = number.intValue
            if field.isValid(value) {
                settings.setValue(value, for: field)
            }
        }
        if let number = defaults.object(forKey: key(for: .protocolVersion)) as? NSNumber,
           let version = NiuBluetoothProtocolVersion(rawValue: number.intValue) {
            settings.protocolVersion = version
        }
        return settings
    }

    func save(defaults: UserDefaults = .standard) {
        for field in Self.numericFields {
            defaults.set(value(for: field), forKey: Self.key(for: field))
        }
        defaults.set(protocolVersion.rawValue, forKey: Self.key(for: .protocolVersion))
    }

    func resolvedProtocolVersion(detectedVersion: Int?) -> Int {
        switch protocolVersion {
        case .auto:
            if let detectedVersion, Self.validProtocolVersions.contains(detectedVersion) {
                return detectedVersion
            }
            return 21
        case .v10: return 10
        case .v20: return 20
        case .v21: return 21
        }
    }

    func protocolVersionDescription(detectedVersion: Int?) -> String {
        switch protocolVersion {
        case .auto:
            if let detectedVersion, Self.validProtocolVersions.contains(detectedVersion) {
                return CWL("自动（按检测 {1}）", [String(describing: (detectedVersion))])
            }
            return CWL("自动（示例 21）")
        case .v10: return CWL("手动 10")
        case .v20: return CWL("手动 20")
        case .v21: return CWL("手动 21")
        }
    }

    func protocolMTUBudget(protocolVersion: Int) -> Int {
        guard mtu > 0, protocolVersion > 0 else { return 0 }
        if protocolVersion >= 21 {
            // v2.1 keeps the existing framing/notification deduction and the
            // real-device-compatible conservative 494-byte payload ceiling.
            let notificationOverhead = mtu > 23 ? 3 : 0
            let budget = max(0, mtu - 15 - notificationOverhead)
            return min(budget, 494)
        }
        // Legacy v10/v20: min(501, MTU - 11); the three ATT bytes always apply.
        return min(501, max(0, mtu - 8 - 3))
    }

    func effectivePayloadLimit(detectedVersion: Int?) -> Int {
        let budget = protocolMTUBudget(protocolVersion: resolvedProtocolVersion(detectedVersion: detectedVersion))
        guard payloadLimit > 0 else { return budget }
        return min(payloadLimit, budget)
    }

    func previewEstimate(byteCount: Int, detectedVersion: Int?) -> NiuBluetoothPreviewEstimate {
        previewEstimate(byteCount: byteCount,
                        protocolVersion: resolvedProtocolVersion(detectedVersion: detectedVersion))
    }

    func previewEstimate(byteCount: Int, protocolVersion: Int) -> NiuBluetoothPreviewEstimate {
        let budget = protocolMTUBudget(protocolVersion: protocolVersion)
        let payload = payloadLimit > 0 ? min(payloadLimit, budget) : budget
        let chunks = byteCount > 0 && payload > 0 ? (byteCount - 1) / payload + 1 : 0
        let ackGroups = chunks > 0 ? (chunks + ackGroupSize - 1) / ackGroupSize : 0
        return NiuBluetoothPreviewEstimate(
            width: jpegWidth,
            height: jpegHeight,
            byteCount: byteCount,
            metadataByteCount: Self.metadataByteCount,
            payloadBudget: payload,
            chunkCount: chunks,
            ackGroupCount: ackGroups,
            isSkipped: byteCount < minimumImageLength,
            slowRefreshMilliseconds: slowRefreshMilliseconds,
            fastRefreshMilliseconds: fastRefreshMilliseconds,
            busyTimeoutMilliseconds: busyTimeoutMilliseconds
        )
    }
}

enum NiuBLEPresetProtocolReference: Equatable {
    case v20
    case v21
    case uncertain

    var label: String {
        switch self {
        case .v20: return CWL("蓝牙 {1}", ["20"])
        case .v21: return CWL("蓝牙 {1}", ["21"])
        case .uncertain: return CWL("蓝牙 {1}", ["20/21"])
        }
    }
}

/// Local-only notes and last observed GATT protocol keyed by dashboard digest.
/// These values never participate in matching, authorization, or preset selection.
enum NiuBLEPresetMetadata {
    static let notesKey = "niu.ble.preset.notes.v1"
    static let lastGattProtocolKey = "niu.ble.preset.lastGattProtocols.v1"
    static let photoModelsKey = "niu.ble.preset.photoModels.v1"
    static let supportedPhotoModelRawValues = [
        "wind", "fxWind", "mtSport2026", "nltCiti2025", "fxtSport",
        "nxtSport", "play", "nxWindPlus", "fxWindPlus", "nxt2Citi2026", "nxt2Sport2026",
        "nxMarathon2026",
    ]
    static let maximumNoteLength = 60

    static func note(for digest: String, defaults: UserDefaults = .standard) -> String? {
        guard !digest.isEmpty,
              let notes = defaults.dictionary(forKey: notesKey) as? [String: String],
              let value = notes[digest]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    @discardableResult
    static func setNote(_ note: String?, for digest: String, defaults: UserDefaults = .standard) -> Bool {
        guard !digest.isEmpty else { return false }
        var notes = defaults.dictionary(forKey: notesKey) as? [String: String] ?? [:]
        let cleaned = String((note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(maximumNoteLength))
        if cleaned.isEmpty {
            notes.removeValue(forKey: digest)
        } else {
            notes[digest] = cleaned
        }
        if notes.isEmpty {
            defaults.removeObject(forKey: notesKey)
        } else {
            defaults.set(notes, forKey: notesKey)
        }
        return true
    }

    static func lastProtocol(for digest: String, defaults: UserDefaults = .standard) -> Int? {
        guard !digest.isEmpty,
              let values = defaults.dictionary(forKey: lastGattProtocolKey),
              let number = values[digest] as? NSNumber else { return nil }
        let version = number.intValue
        return NiuBluetoothSettings.validProtocolVersions.contains(version) ? version : nil
    }

    @discardableResult
    static func recordGattProtocol(_ version: Int?, for digest: String,
                                   defaults: UserDefaults = .standard) -> Bool {
        guard !digest.isEmpty, let version,
              NiuBluetoothSettings.validProtocolVersions.contains(version) else { return false }
        var values = defaults.dictionary(forKey: lastGattProtocolKey) ?? [:]
        if let existing = values[digest] as? NSNumber, existing.intValue == version { return true }
        values[digest] = NSNumber(value: version)
        defaults.set(values, forKey: lastGattProtocolKey)
        return true
    }

    static func associatedModel(for digest: String, defaults: UserDefaults = .standard) -> String? {
        guard !digest.isEmpty,
              let values = defaults.dictionary(forKey: photoModelsKey) as? [String: String],
              let rawValue = values[digest],
              supportedPhotoModelRawValues.contains(rawValue) else { return nil }
        return rawValue
    }

    @discardableResult
    static func setAssociatedModel(_ rawValue: String?, for digest: String,
                                   defaults: UserDefaults = .standard) -> Bool {
        guard !digest.isEmpty else { return false }
        var values = defaults.dictionary(forKey: photoModelsKey) as? [String: String] ?? [:]
        if let rawValue {
            guard supportedPhotoModelRawValues.contains(rawValue) else { return false }
            values[digest] = rawValue
        } else {
            values.removeValue(forKey: digest)
        }
        if values.isEmpty {
            defaults.removeObject(forKey: photoModelsKey)
        } else {
            defaults.set(values, forKey: photoModelsKey)
        }
        return true
    }

    /// UI-only reference hint; never consulted by authorization or sending.
    static func referenceProtocol(forModelRawValue rawValue: String) -> NiuBLEPresetProtocolReference? {
        switch rawValue {
        case "play", "nxWindPlus", "fxWindPlus", "nltCiti2025", "wind", "fxWind":
            return .v20
        case "mtSport2026", "nxt2Citi2026", "nxt2Sport2026", "nxMarathon2026":
            return .v21
        case "fxtSport", "nxtSport":
            return .uncertain
        default:
            return nil
        }
    }

    static func displayProtocolLabel(for digest: String, defaults: UserDefaults = .standard) -> String {
        if let version = lastProtocol(for: digest, defaults: defaults) {
            return protocolLabel(version)
        }
        guard let rawValue = associatedModel(for: digest, defaults: defaults),
              let reference = referenceProtocol(forModelRawValue: rawValue) else {
            return CWL("待识别")
        }
        return reference.label + " · " + CWL("待识别")
    }

    /// Prefer the selected associated device's real GATT protocol, then the model reference hint.
    static func modelProtocolLabel(forModelRawValue rawValue: String,
                                   selectedDigest: String?,
                                   defaults: UserDefaults = .standard) -> String {
        if let selectedDigest,
           associatedModel(for: selectedDigest, defaults: defaults) == rawValue,
           let actual = lastProtocol(for: selectedDigest, defaults: defaults) {
            return protocolLabel(actual)
        }
        return referenceProtocol(forModelRawValue: rawValue)?.label
            ?? NiuBLEPresetProtocolReference.uncertain.label
    }

    static func clear(for digest: String, defaults: UserDefaults = .standard) {
        guard !digest.isEmpty else { return }
        var notes = defaults.dictionary(forKey: notesKey) as? [String: String] ?? [:]
        notes.removeValue(forKey: digest)
        if notes.isEmpty {
            defaults.removeObject(forKey: notesKey)
        } else {
            defaults.set(notes, forKey: notesKey)
        }
        var values = defaults.dictionary(forKey: lastGattProtocolKey) ?? [:]
        values.removeValue(forKey: digest)
        if values.isEmpty {
            defaults.removeObject(forKey: lastGattProtocolKey)
        } else {
            defaults.set(values, forKey: lastGattProtocolKey)
        }
        var models = defaults.dictionary(forKey: photoModelsKey) as? [String: String] ?? [:]
        models.removeValue(forKey: digest)
        if models.isEmpty {
            defaults.removeObject(forKey: photoModelsKey)
        } else {
            defaults.set(models, forKey: photoModelsKey)
        }
    }

    static func protocolLabel(_ version: Int?) -> String {
        guard let version, NiuBluetoothSettings.validProtocolVersions.contains(version) else {
            return CWL("待识别")
        }
        return CWL("蓝牙 {1}", [String(version)])
    }
}

#if canImport(UIKit)
import UIKit

/// Scrollable editor for all independent BLE settings. Nothing is committed until Save.
final class NiuBluetoothSettingsViewController: UIViewController {
    private let detectedVersion: Int?
    private let eligibleLocalProfile: NiuLocalDashboardProfile?
    private let onSave: (NiuBluetoothSettings) -> Void
    private var draft: NiuBluetoothSettings
    private var textFields: [NiuBluetoothSettingsField: UITextField] = [:]
    private var errorLabels: [NiuBluetoothSettingsField: UILabel] = [:]
    private let protocolControl = UISegmentedControl(items: NiuBluetoothProtocolVersion.allCases.map { $0.title })
    private let effectiveLabel = UILabel()
    private let scrollView = UIScrollView()
    private let stack = UIStackView()

    init(settings: NiuBluetoothSettings = .load(),
         detectedVersion: Int? = nil,
         eligibleLocalProfile: NiuLocalDashboardProfile? = nil,
         onSave: @escaping (NiuBluetoothSettings) -> Void) {
        self.draft = settings
        self.detectedVersion = detectedVersion
        self.eligibleLocalProfile = eligibleLocalProfile
        self.onSave = onSave
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = CWL("蓝牙参数")
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: CWL("取消"), style: .plain, target: self, action: #selector(cancel))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: CWL("保存"), style: .done, target: self, action: #selector(save))
        buildLayout()
    }

    private func buildLayout() {
        scrollView.keyboardDismissMode = .interactive
        scrollView.alwaysBounceVertical = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -32)
        ])

        effectiveLabel.font = .preferredFont(forTextStyle: .footnote)
        effectiveLabel.textColor = .secondaryLabel
        effectiveLabel.numberOfLines = 0

        let connectionRows = [
            row(.scanDuration), row(.connectTimeout), row(.discoveryTimeout), row(.maximumDevices)
        ]
        let imageRows = [
            row(.jpegWidth), row(.jpegHeight), row(.firstQuality), row(.subsequentQuality),
            row(.minimumImageLength), row(.slowRefresh), row(.fastRefresh), row(.busyTimeout)
        ]
        let transportRows = [protocolRow(), row(.mtu), row(.payloadLimit), row(.ackGroupSize), effectiveLabel]

        stack.addArrangedSubview(section(
            title: CWL("连接控制"),
            footer: CWL("仅影响下次扫描/连接；打开本页不需要蓝牙权限。"),
            views: connectionRows
        ))
        stack.addArrangedSubview(section(
            title: CWL("蓝牙导航图片 · 仅离线预览"),
            footer: CWL("尺寸、质量和间隔只用于本地 JPEG 预览与估算，不读取 GPS 或速度，也不发送数据。"),
            views: imageRows
        ))
        stack.addArrangedSubview(section(
            title: CWL("传输估算"),
            footer: CWL("协议、MTU、载荷和确认片数只用于估算；手动覆盖不会改变实际无线电 MTU 或车辆协议版本。"),
            views: transportRows
        ))

        let restore = UIButton(type: .system)
        restore.setTitle(CWL("恢复默认（草稿）"), for: .normal)
        restore.setTitleColor(.systemBlue, for: .normal)
        restore.layer.borderColor = UIColor.systemBlue.cgColor
        restore.layer.borderWidth = 1
        restore.layer.cornerRadius = 8
        restore.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        restore.addAction(UIAction { [weak self] _ in self?.restoreDefaults() }, for: .touchUpInside)
        stack.addArrangedSubview(restore)

        protocolControl.selectedSegmentIndex = NiuBluetoothProtocolVersion.allCases.firstIndex(of: draft.protocolVersion) ?? 0
        protocolControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let all = NiuBluetoothProtocolVersion.allCases
            let index = max(0, min(self.protocolControl.selectedSegmentIndex, all.count - 1))
            self.draft.protocolVersion = all[index]
            self.updateEffectiveLabel()
        }, for: .valueChanged)
        updateEffectiveLabel()
    }

    private func section(title: String, footer: String, views: [UIView]) -> UIStackView {
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.numberOfLines = 0
        let footerLabel = UILabel()
        footerLabel.text = footer
        footerLabel.font = .preferredFont(forTextStyle: .caption1)
        footerLabel.textColor = .secondaryLabel
        footerLabel.numberOfLines = 0
        let body = UIStackView(arrangedSubviews: views)
        body.axis = .vertical
        body.spacing = 10
        let result = UIStackView(arrangedSubviews: [titleLabel, body, footerLabel])
        result.axis = .vertical
        result.spacing = 8
        return result
    }

    private func toolbar() -> UIToolbar {
        let bar = UIToolbar()
        bar.sizeToFit()
        bar.items = [
            UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
            UIBarButtonItem(title: CWL("完成"), style: .done, target: self, action: #selector(endEditing))
        ]
        return bar
    }

    private func row(_ field: NiuBluetoothSettingsField) -> UIStackView {
        let title = UILabel()
        title.text = field.title
        title.font = .preferredFont(forTextStyle: .subheadline)
        title.numberOfLines = 0

        let input = UITextField()
        input.text = String(draft.value(for: field))
        input.keyboardType = .numberPad
        input.textAlignment = .right
        input.borderStyle = .roundedRect
        input.inputAccessoryView = toolbar()
        input.accessibilityLabel = field.title
        input.widthAnchor.constraint(equalToConstant: 92).isActive = true
        input.addAction(UIAction { [weak self] _ in
            self?.resetHint(field)
            self?.updateEffectiveLabel()
        }, for: .editingChanged)

        let unit = UILabel()
        unit.text = field.unit
        unit.font = .preferredFont(forTextStyle: .footnote)
        unit.textColor = .secondaryLabel
        unit.setContentHuggingPriority(.required, for: .horizontal)

        let top = UIStackView(arrangedSubviews: [title, input, unit])
        top.axis = .horizontal
        top.spacing = 8
        top.alignment = .center

        let error = UILabel()
        error.font = .preferredFont(forTextStyle: .caption1)
        error.textColor = .secondaryLabel
        error.numberOfLines = 0
        error.text = field.rangeText

        let row = UIStackView(arrangedSubviews: [top, error])
        row.axis = .vertical
        row.spacing = 4
        textFields[field] = input
        errorLabels[field] = error
        return row
    }

    private func protocolRow() -> UIStackView {
        let title = UILabel()
        title.text = NiuBluetoothSettingsField.protocolVersion.title
        title.font = .preferredFont(forTextStyle: .subheadline)
        let row = UIStackView(arrangedSubviews: [title, protocolControl])
        row.axis = .vertical
        row.spacing = 6
        return row
    }

    @objc private func endEditing() {
        view.endEditing(true)
    }

    @objc private func cancel() {
        close()
    }

    @objc private func save() {
        view.endEditing(true)
        var candidate = draft
        var errors: [NiuBluetoothSettingsField: String] = [:]
        for field in NiuBluetoothSettings.numericFields {
            let text = textFields[field]?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let value = Int(text), field.isValid(value) else {
                errors[field] = field.invalidMessage
                continue
            }
            candidate.setValue(value, for: field)
        }
        let validation = candidate.validate()
        for (field, message) in validation.errors where errors[field] == nil {
            errors[field] = message
        }
        guard errors.isEmpty else {
            show(errors)
            return
        }
        candidate.save()
        onSave(candidate)
        close()
    }

    private func restoreDefaults() {
        draft = NiuBluetoothSettings()
        protocolControl.selectedSegmentIndex = 0
        for field in NiuBluetoothSettings.numericFields {
            textFields[field]?.text = String(draft.value(for: field))
            resetHint(field)
        }
        updateEffectiveLabel()
    }

    private func resetHint(_ field: NiuBluetoothSettingsField) {
        guard let label = errorLabels[field] else { return }
        label.text = field.rangeText
        label.textColor = .secondaryLabel
        label.isHidden = false
    }

    private func show(_ errors: [NiuBluetoothSettingsField: String]) {
        for field in NiuBluetoothSettings.numericFields {
            let label = errorLabels[field]
            if let message = errors[field] {
                label?.text = message
                label?.textColor = .systemRed
                label?.isHidden = false
            } else {
                resetHint(field)
            }
        }
        if let first = NiuBluetoothSettings.numericFields.first(where: { errors[$0] != nil }) {
            textFields[first]?.becomeFirstResponder()
        }
    }

    private func parsedDraft() -> NiuBluetoothSettings? {
        var candidate = draft
        for field in NiuBluetoothSettings.numericFields {
            guard let text = textFields[field]?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let value = Int(text), field.isValid(value) else { return nil }
            candidate.setValue(value, for: field)
        }
        return candidate
    }

    private func updateEffectiveLabel() {
        guard let candidate = parsedDraft() else {
            effectiveLabel.text = CWL("修正输入后显示有效协议、MTU 和载荷估算。")
            return
        }
        let resolution = candidate.resolveProtocolVersion(detectedVersion: detectedVersion,
                                                          eligibleLocalProfile: eligibleLocalProfile)
        let version = resolution.version
        let budget = candidate.protocolMTUBudget(protocolVersion: version)
        let payload = candidate.payloadLimit > 0
            ? min(candidate.payloadLimit, budget)
            : budget
        let manual = candidate.payloadLimit > 0 ? CWL("，手动上限 {1}", [String(describing: (candidate.payloadLimit))]) : CWL("（自动）")
        effectiveLabel.text = CWL("{1} · MTU {2} · 有效载荷 {3} 字节{4} · 协议预算 {5} 字节", [String(describing: (resolution.label)), String(describing: (candidate.mtu)), String(describing: (payload)), String(describing: (manual)), String(describing: (budget))])
    }

    private func close() {
        if let navigationController, navigationController.viewControllers.first === self {
            dismiss(animated: true)
        } else {
            navigationController?.popViewController(animated: true)
        }
    }
}
#endif
