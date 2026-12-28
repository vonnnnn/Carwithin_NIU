import Foundation

enum CarPlayConnectionMode: String {
    case standard, ultra

    private static let preference = "carPlayConnectionMode"

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        guard let value = defaults.string(forKey: preference) else { return .standard }
        return Self(rawValue: value) ?? .standard
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.preference)
    }
}

/// iAP2 accessory identification and wireless session request fields.
public enum AccessoryMessages {
    public struct WiFi {
        public let ssid: String
        public let password: String
        public let channel: UInt8
        public init(ssid: String, password: String, channel: UInt8 = 36) throws {
            guard (1...32).contains(ssid.utf8.count), !ssid.contains("\0"),
                  password.isEmpty || ((8...63).contains(password.utf8.count) && !password.contains("\0")),
                  (1...196).contains(channel) else {
                throw ProtocolError.malformed("Wi-Fi name, password or channel")
            }
            self.ssid = ssid; self.password = password; self.channel = channel
        }
    }
    private static func string(_ id: UInt16, _ value: String) -> IAP2Parameter {
        IAP2Parameter(id: id, value: Data(value.utf8) + Data([0]))
    }
    private static func group(_ id: UInt16, _ values: [IAP2Parameter]) throws -> IAP2Parameter {
        IAP2Parameter(id: id, value: try values.reduce(into: Data()) { $0.append(try $1.encoded()) })
    }
    private static func routeField(_ id: UInt16, _ value: UInt8) -> IAP2Parameter {
        IAP2Parameter(id: id, value: Data([0, value]))
    }

    static func startNowPlaying(artwork: Bool) throws -> IAP2Message {
        func request(_ groupID: UInt16, _ ids: [UInt16]) throws -> IAP2Parameter {
            try group(groupID, ids.map { IAP2Parameter(id: $0, value: Data()) })
        }
        let item: [UInt16] = [0, 1, 4, 6, 12] + (artwork ? [26] : [])
        return try IAP2Message(id: 0x5000, parameters: [request(0, item), request(1, [0, 1, 7])])
    }

    static func startRouteGuidance() -> IAP2Message {
        IAP2Message(id: 0x5200, parameters: [routeField(0, 42),
            IAP2Parameter(id: 1, value: Data()), IAP2Parameter(id: 2, value: Data())])
    }

    // CarPlayAvailability may omit the optional group. A reply is a capability
    // signal, not proof that iOS showed a prompt or loaded a dashboard theme.
    enum ThemeStatus: String {
        case available, unavailable, omitted, invalid

        func allowsTheme(for attempt: UltraAttempt) -> Bool {
            self == .available && attempt == .managed
        }
    }

    static func themeStatus(_ message: IAP2Message) -> ThemeStatus {
        guard message.id == 0x4300 else { return .invalid }
        let groups = message.parameters.filter { $0.id == 2 }
        guard let group = groups.first else { return .omitted }
        guard groups.count == 1, let fields = try? IAP2Parameter.parse(group.value) else { return .invalid }
        let flags = fields.filter { $0.id == 0 }
        guard let value = flags.first?.value else { return .omitted }
        guard flags.count == 1, value.count == 1, let flag = value.first, flag <= 1 else { return .invalid }
        return flag == 1 ? .available : .unavailable
    }

    public static func identification(name: String, deviceID: String, routeGuidance: Bool = false,
                                      requestUltra: Bool = false, nowPlaying: Bool = false) throws -> IAP2Message {
        let mac = deviceID.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard mac.count == 6 else { throw ProtocolError.malformed("accessory device ID") }
        var sent = routeGuidance ? Data([0x43, 1, 0x52, 0, 0x52, 3]) : Data([0x43, 1])
        var received = routeGuidance ? Data([0x43, 0, 0x52, 1, 0x52, 2]) : Data([0x43, 0])
        if requestUltra && nowPlaying {
            sent.append(contentsOf: [0x50, 0, 0x50, 2])
            received.append(contentsOf: [0x50, 1])
        }
        var fields = [string(0, name), string(1, "CP-Receiver-1"), string(2, "OEM"), string(3, "SN000001"),
            string(4, "1.0.0"), string(5, "1.0.0"),
            IAP2Parameter(id: 6, value: sent),
            IAP2Parameter(id: 7, value: received),
            IAP2Parameter(id: 8, value: Data([0])), IAP2Parameter(id: 9, value: Data([0, 0])),
            string(12, "en"), string(13, "en")]
        fields.append(try group(16, [IAP2Parameter(id: 0, value: Data([0, 1])), string(1, "USBHost"),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 3, value: Data([1])), IAP2Parameter(id: 4, value: Data())]))
        fields.append(try group(17, [IAP2Parameter(id: 0, value: Data([0, 2])), string(1, "Bluetooth"),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 3, value: Data(mac))]))
        var wireless = [IAP2Parameter(id: 0, value: Data([0, 3])), string(1, "WiFiCarPlay"),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 4, value: Data())]
        // WirelessCarPlayTransport 24/5 is presence-only (linux-headunit
        // src/iap2_identity.cpp, xcertplay Iap2IdentificationClient).
        // The managed profile uses the presence flag and StartSession group 7.
        if requestUltra { wireless.append(IAP2Parameter(id: 5, value: Data())) }
        fields.append(try group(24, wireless))
        if routeGuidance {
            fields.append(try group(30, [routeField(0, 42), string(1, "RouteGuidance"),
                routeField(2, 64), routeField(4, 64), routeField(6, 8)]))
        }
        return IAP2Message(id: 0x1d01, parameters: fields)
    }
    public static func startSession(address: String, port: UInt16, deviceID: String, wifi: WiFi? = nil,
                                    airPlayPublicKey: Data? = nil,
                                    theme: (id: String, version: UInt32, sdk: String)? = nil) throws -> IAP2Message {
        if let key = airPlayPublicKey, key.count != 32 {
            throw ProtocolError.malformed("AirPlay public key length")
        }
        let publicKey = airPlayPublicKey?.map { String(format: "%02x", $0) }.joined() ?? ""
        // sendCarPlayStartSessionManual calls appendU32TLV for parameter 2.
        let portBytes = Data([0, 0, UInt8(truncatingIfNeeded: port >> 8), UInt8(truncatingIfNeeded: port)])
        var fields = [IAP2Parameter]()
        // A themed wireless session describes a single transport. Preserve the
        // historical ordinary CarPlay request including its nested address.
        if theme == nil || wifi == nil { fields.append(try group(0, [string(0, address)])) }
        if let wifi {
            // Wireless group with single-byte channel and security fields.
            fields.append(try group(1, [string(0, wifi.ssid), string(1, wifi.password),
                IAP2Parameter(id: 2, value: Data([wifi.channel])), string(3, address),
                IAP2Parameter(id: 4, value: Data([wifi.password.isEmpty ? 0 : 2]))]))
        }
        fields += [IAP2Parameter(id: 2, value: portBytes), string(3, deviceID), string(4, publicKey), string(5, "509.11")]
        if let theme {
            let version = withUnsafeBytes(of: theme.version.bigEndian) { Data($0) }
            fields.append(string(6, theme.sdk))
            fields.append(try group(7, [string(0, theme.id), IAP2Parameter(id: 1, value: version)]))
        }
        return IAP2Message(id: 0x4301, parameters: fields)
    }
}
