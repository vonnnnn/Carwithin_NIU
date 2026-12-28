import XCTest
@testable import TDSCarKitCore

final class AccessoryMessagesTests: XCTestCase {
    func testWirelessSessionFieldsPreserveSSID() throws {
        let wifi = try AccessoryMessages.WiFi(ssid: "Test Network", password: "test-passphrase", channel: 44)
        let message = try AccessoryMessages.startSession(address: "10.0.2.126", port: 7000, deviceID: "02:03:04:05:06:07", wifi: wifi)
        let decoded = try IAP2Message.parse(message.encoded())
        let wireless = try IAP2Parameter.parse(XCTUnwrap(decoded.parameters.first { $0.id == 1 }).value)
        XCTAssertEqual(wireless, [
            .init(id: 0, value: Data("Test Network\0".utf8)),
            .init(id: 1, value: Data("test-passphrase\0".utf8)),
            .init(id: 2, value: Data([44])),
            .init(id: 3, value: Data("10.0.2.126\0".utf8)),
            .init(id: 4, value: Data([2]))])
    }
    func testOpenNetworkAndInvalidCredentials() throws {
        let message = try AccessoryMessages.startSession(address: "10.0.2.126", port: 7000, deviceID: "02:03:04:05:06:07",
            wifi: .init(ssid: "Open", password: ""))
        let wireless = try IAP2Parameter.parse(XCTUnwrap(message.parameters.first { $0.id == 1 }).value)
        XCTAssertEqual(wireless.first { $0.id == 4 }?.value, Data([0]))
        XCTAssertThrowsError(try AccessoryMessages.WiFi(ssid: "", password: ""))
        XCTAssertThrowsError(try AccessoryMessages.WiFi(ssid: "Test", password: "short"))
        XCTAssertThrowsError(try AccessoryMessages.WiFi(ssid: String(repeating: "é", count: 17), password: ""))
        XCTAssertThrowsError(try AccessoryMessages.WiFi(ssid: "Test\0bad", password: ""))
        XCTAssertThrowsError(try AccessoryMessages.WiFi(ssid: "Test", password: "", channel: 0))
    }
    func testSessionPortUsesUInt32EncodingAndNestedAddress() throws {
        let message = try AccessoryMessages.startSession(address: "127.0.0.1", port: 51962, deviceID: "02:03:04:05:06:07")
        let decoded = try IAP2Message.parse(message.encoded())
        XCTAssertEqual(decoded.id, 0x4301)
        let port = try XCTUnwrap(decoded.parameters.first { $0.id == 2 })
        XCTAssertEqual(port.value, Data([0, 0, 0xca, 0xfa]))
        let group = try XCTUnwrap(decoded.parameters.first { $0.id == 0 })
        let address = try IAP2Parameter.parse(group.value)
        XCTAssertEqual(address, [.init(id: 0, value: Data("127.0.0.1\0".utf8))])
        XCTAssertNil(decoded.parameters.first { $0.id == 1 }, "Local mode must not supply invented Wi-Fi credentials")
        XCTAssertEqual(decoded.parameters.first { $0.id == 4 }?.value, Data([0]))
    }
    func testSessionBindsReceiverPublicKeyToIPv6Attempt() throws {
        let message = try AccessoryMessages.startSession(address: "fe80::1", port: 51962,
            deviceID: "02:03:04:05:06:07", airPlayPublicKey: Data(repeating: 0x0a, count: 32))
        let address = try IAP2Parameter.parse(XCTUnwrap(message.parameters.first { $0.id == 0 }).value)
        XCTAssertEqual(address.first?.value, Data("fe80::1\0".utf8))
        XCTAssertEqual(message.parameters.first { $0.id == 4 }?.value, Data((String(repeating: "0a", count: 32) + "\0").utf8))
        XCTAssertThrowsError(try AccessoryMessages.startSession(address: "::1", port: 51962,
            deviceID: "02:03:04:05:06:07", airPlayPublicKey: Data(count: 31)))
    }
    func testCarPlayModeDefaultsAndPersistence() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(CarPlayConnectionMode.load(defaults), .standard)
        defaults.set("turn", forKey: CarPlayClusterMode.preference)
        CarPlayConnectionMode.ultra.save(defaults)
        XCTAssertEqual(CarPlayConnectionMode.load(defaults), .ultra)
        CarPlayConnectionMode.standard.save(defaults)
        XCTAssertEqual(CarPlayConnectionMode.load(defaults), .standard)
        XCTAssertEqual(CarPlayClusterMode.load(defaults), .turn)
    }

    func testUltraOnlyAddsWirelessFlagAndCanSwitchBack() throws {
        let id = "02:03:04:05:06:07"
        // Legacy component bytes, independent of the new packet builder.
        let legacy = Data([0, 6, 0, 0, 0, 3, 0, 16, 0, 1]) + Data("WiFiCarPlay\0".utf8)
            + Data([0, 4, 0, 2, 0, 4, 0, 4])
        for guidance in [false, true] {
            let baseline = try AccessoryMessages.identification(name: "Test", deviceID: id, routeGuidance: guidance)
            let ultra = try AccessoryMessages.identification(name: "Test", deviceID: id,
                                                             routeGuidance: guidance, requestUltra: true)
            let normal = try AccessoryMessages.identification(name: "Test", deviceID: id,
                                                              routeGuidance: guidance, requestUltra: false)
            XCTAssertEqual(try normal.encoded(), try baseline.encoded())
            XCTAssertEqual(normal.parameters.first { $0.id == 24 }?.value, legacy)
            XCTAssertEqual(ultra.parameters.first { $0.id == 24 }?.value, legacy + Data([0, 4, 0, 5]))
            XCTAssertEqual(normal.parameters.filter { $0.id != 24 }, ultra.parameters.filter { $0.id != 24 })
            XCTAssertEqual(try IAP2Message.parse(ultra.encoded()), ultra)
        }
    }

    func testUltraThemeAvailabilityIsOptional() throws {
        func reply(_ flag: UInt8) throws -> IAP2Message {
            let body = try IAP2Parameter(id: 0, value: Data([flag])).encoded()
            return IAP2Message(id: 0x4300, parameters: [.init(id: 2, value: body)])
        }
        let allowed = AccessoryMessages.themeStatus(try reply(1))
        let denied = AccessoryMessages.themeStatus(try reply(0))
        let omitted = AccessoryMessages.themeStatus(.init(id: 0x4300))
        let invalid = AccessoryMessages.themeStatus(try reply(2))
        XCTAssertEqual(allowed, .available)
        XCTAssertEqual(denied, .unavailable)
        XCTAssertEqual(omitted, .omitted)
        XCTAssertEqual(invalid, .invalid)
        XCTAssertEqual(AccessoryMessages.themeStatus(.init(id: 0x4300, parameters: [.init(id: 2, value: Data([0]))])), .invalid)
        let duplicate = try reply(1).parameters + reply(0).parameters
        XCTAssertEqual(AccessoryMessages.themeStatus(.init(id: 0x4300, parameters: duplicate)), .invalid)
        for attempt in [UltraAttempt.managed, .local] {
            XCTAssertEqual(allowed.allowsTheme(for: attempt), attempt != .local)
            XCTAssertFalse(omitted.allowsTheme(for: attempt))
            XCTAssertFalse(denied.allowsTheme(for: attempt))
            XCTAssertFalse(invalid.allowsTheme(for: attempt))
        }
    }

    func testIdentificationTransportIDsAndBluetoothAddress() throws {
        let message = try AccessoryMessages.identification(name: "Test", deviceID: "02:03:04:05:06:07")
        for (groupID, transportID) in [(UInt16(16), UInt8(1)), (17, 2), (24, 3)] {
            let group = try XCTUnwrap(message.parameters.first { $0.id == groupID })
            let values = try IAP2Parameter.parse(group.value)
            XCTAssertEqual(values.first { $0.id == 0 }?.value, Data([0, transportID]))
            if groupID == 17 { XCTAssertEqual(values.first { $0.id == 3 }?.value, Data([2, 3, 4, 5, 6, 7])) }
        }
        XCTAssertThrowsError(try AccessoryMessages.identification(name: "Test", deviceID: "bad"))
    }
}
