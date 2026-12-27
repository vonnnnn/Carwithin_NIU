import XCTest
@testable import TDSCarKitCore

final class ClusterRouteTests: XCTestCase {
    func testPreferencesAndClusterURLs() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(CarPlayClusterMode.load(defaults), .main)
        XCTAssertNil(CarPlayClusterMode.main.url)
        defaults.set(true, forKey: "browserInstrumentMap")
        XCTAssertEqual(CarPlayClusterMode.load(defaults), .map)
        for mode in CarPlayClusterMode.allCases {
            defaults.set(mode.rawValue, forKey: CarPlayClusterMode.preference)
            XCTAssertEqual(CarPlayClusterMode.load(defaults), mode)
        }
        XCTAssertEqual(CarPlayClusterMode.map.url, "maps:/car/instrumentcluster/map")
        XCTAssertEqual(CarPlayClusterMode.custom.url, CarPlayClusterMode.map.url)
        XCTAssertEqual(CarPlayClusterMode.turn.url, "maps:/car/instrumentcluster/instructioncard")
        XCTAssertEqual(CarPlayClusterMode.combined.url, "maps:/car/instrumentcluster")
    }

    func testOptionalGuidanceComponent() throws {
        let id = "02:03:04:05:06:07"
        let original = try AccessoryMessages.identification(name: "Phone", deviceID: id)
        XCTAssertNil(original.parameters.first { $0.id == 30 })
        XCTAssertEqual(original.parameters.first { $0.id == 6 }?.value, Data([0x43, 1]))
        XCTAssertEqual(original.parameters.first { $0.id == 7 }?.value, Data([0x43, 0]))
        let enhanced = try AccessoryMessages.identification(name: "Phone", deviceID: id, routeGuidance: true)
        let fields = try IAP2Parameter.parse(XCTUnwrap(enhanced.parameters.first { $0.id == 30 }).value)
        let start = AccessoryMessages.startRouteGuidance()
        XCTAssertEqual(start.id, 0x5200)
        XCTAssertEqual(start.parameters.first, fields.first)
        XCTAssertEqual(start.parameters.first?.value, Data([0, 42]))
        XCTAssertEqual(try IAP2Message.parse(start.encoded()), start)
    }

    private func turn(_ index: UInt8) -> IAP2Message {
        IAP2Message(id: 0x5202, parameters: [
            .init(id: 1, value: Data([0, index])), .init(id: 3, value: Data([2])),
            .init(id: 4, value: Data("中山路\0".utf8))])
    }
    private let update = IAP2Message(id: 0x5201, parameters: [
        .init(id: 1, value: Data([1])), .init(id: 13, value: Data([0, 4, 0, 5])),
        .init(id: 10, value: Data([0, 0, 1, 44])), .init(id: 7, value: Data([0, 0, 4, 0])),
        .init(id: 6, value: Data([0, 0, 0, 0, 0, 0, 0, 90]))])

    func testManeuverAndRouteInEitherOrderAndExpiry() {
        for messages in [[turn(4), update], [update, turn(4)]] {
            var route = ClusterRoute()
            route.receive(messages[0], now: 5)
            XCTAssertNil(route.card(at: 5))
            route.receive(messages[1], now: 6)
            XCTAssertEqual(route.card(at: 7), ClusterRoute.Card(type: 2, road: "中山路",
                meters: 300, remainingMeters: 1024, remainingSeconds: 90))
            XCTAssertNil(route.card(at: 16))
            route.receive(.init(id: 0x5201, parameters: [.init(id: 1, value: Data([1]))]), now: 17)
            XCTAssertNil(route.card(at: 17))
        }
    }

    func testNoStaleDistanceOnTurnChangeAndClear() {
        var route = ClusterRoute()
        route.receive(update, now: 1)
        route.receive(turn(4), now: 2)
        route.receive(turn(5), now: 2)
        route.receive(.init(id: 0x5201, parameters: [.init(id: 13, value: Data([0, 5]))]), now: 3)
        XCTAssertNil(route.card(at: 3))
        route.receive(.init(id: 0x5201, parameters: [.init(id: 10, value: Data([1]))]), now: 4)
        XCTAssertNil(route.card(at: 4))
        route.receive(update, now: 5)
        XCTAssertNotNil(route.card(at: 5))
        route.receive(.init(id: 0x5201, parameters: [.init(id: 1, value: Data([0]))]), now: 6)
        XCTAssertNil(route.card(at: 6))
        route.receive(update, now: 7)
        XCTAssertNil(route.card(at: 7))
    }
}
