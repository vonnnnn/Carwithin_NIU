import XCTest
@testable import TDSCarKitCore

final class UltraTests: XCTestCase {
    typealias Fields = [String: Any]

    func testThemeImportRejectsWrongFileAndRepackedArchive() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertThrowsError(try UltraTheme.read(file)) {
            XCTAssertEqual($0 as? UltraTheme.ImportError, .unreadable)
        }
        try Data("not a CarDDP ZIP".utf8).write(to: file)
        XCTAssertThrowsError(try UltraTheme.read(file)) {
            XCTAssertEqual($0 as? UltraTheme.ImportError, .notArchive)
        }
        var untrusted = Data([0x50, 0x4b, 3, 4])
        untrusted.append(Data(count: 1_048_576))
        try untrusted.write(to: file)
        XCTAssertThrowsError(try UltraTheme.read(file)) {
            XCTAssertEqual($0 as? UltraTheme.ImportError, .unsupported)
        }
    }

    func testThemeHandshakeAndFallback() throws {
        let id = "02:03:04:05:06:07"
        let normal = try AccessoryMessages.identification(name: "Test", deviceID: id, themeID: "example")
        let legacy = try AccessoryMessages.identification(name: "Test", deviceID: id)
        XCTAssertEqual(try normal.encoded(), try legacy.encoded())
        let ultra = try AccessoryMessages.identification(name: "Test", deviceID: id, requestUltra: true, themeID: "example")
        let transport = try XCTUnwrap(ultra.parameters.first { $0.id == 24 })
        let fields = try IAP2Parameter.parse(transport.value)
        XCTAssertEqual(fields.last?.id, 5)
        XCTAssertEqual(fields.last?.value, Data())
        XCTAssertFalse(fields.contains { $0.id == 6 })
        let start = try AccessoryMessages.startSession(address: "::1", port: 7000, deviceID: id, theme: ("example", 985, "19.0"))
        let asset = try XCTUnwrap(start.parameters.first { $0.id == 7 })
        XCTAssertEqual(try IAP2Parameter.parse(asset.value).last?.value, Data([0, 0, 3, 217]))
        let fallback = try AccessoryMessages.startSession(address: "::1", port: 7000, deviceID: id)
        XCTAssertFalse(fallback.parameters.contains { $0.id >= 6 })
    }

    func testFragmentedAndCoalescedData() throws {
        var frames = UltraFrames()
        var sync = UltraFrames.pack(Data([1, 2]))
        sync.replaceSubrange(4..<8, with: "sync".utf8)
        sync[12] = 42
        sync[27] = 99
        XCTAssertTrue(try frames.receive(sync.prefix(19)).isEmpty)
        let packets = try frames.receive(Data(sync.dropFirst(19)) + UltraFrames.pack(Data([3])))
        XCTAssertEqual(packets.map(\.message), [Data([1, 2]), Data([3])])
        let reply = try XCTUnwrap(packets.first?.receipt)
        XCTAssertEqual(reply[12], 42)
        XCTAssertEqual(reply[27], 99)
        XCTAssertTrue(try frames.receive(reply).isEmpty)
        XCTAssertThrowsError(try frames.receive(Data(count: 32)))
    }

    func testStreamNumberNormalization() {
        XCTAssertEqual(UltraFrames.streamID(NSNumber(value: Int64(-1))), UInt64.max)
        XCTAssertEqual(UltraFrames.streamID(String(UInt64.max)), UltraFrames.streamID("-1"))
        XCTAssertEqual(UltraFrames.streamID(NSNumber(value: 123)), 123)
        XCTAssertNil(UltraFrames.streamID(true))
        XCTAssertNil(UltraFrames.streamID(1.5))
        XCTAssertNil(UltraFrames.streamID("01"))
    }

    func testNumericKeysReferencesAndBounds() throws {
        let dict = try UltraPack.decode(Data([0xe2, 0x41, 0x61, 0x31, 0x00, 0x0f, 0x41, 0x62, 0xa1]))
        XCTAssertEqual(dict["a"] as? Int, 3840)
        XCTAssertEqual(dict["b"] as? Int, 3840)
        let id = UUID()
        XCTAssertEqual(try UltraPack.decode(UltraPack.encode(["id": id]))["id"] as? UUID, id)
        let values = [3842: -6727, 3843: 186, 64000: 500]
        XCTAssertEqual(try UltraPack.decode(UltraPack.encode(values)) as? [Int: Int], values)
        XCTAssertThrowsError(try UltraPack.decode(Data([0xe1, 0x08, 0xa0])))
        XCTAssertThrowsError(try UltraPack.decode(Data([0xef, 0x08, 0x08])))
        XCTAssertThrowsError(try UltraPack.decode(Data([0xe0, 0])))
    }

    func testReadSubscribeExpireAndRejectControl() throws {
        let sample = UltraReadings(kmh: 50, charge: 63, front: 2.4)
        let vehicle = UltraVehicle(labels: ["SOC", "km", "F", "R"], sample: sample)
        XCTAssertTrue(PropertyListSerialization.propertyList(vehicle.info, isValidFor: .binary))
        func inner(_ packet: Data) throws -> UltraPack.Map {
            try UltraPack.decode(XCTUnwrap(UltraPack.decode(packet)["pluginData"] as? Data))
        }
        func ask(_ cmd: String, _ values: Any) throws -> UltraPack.Map {
            let payload = try UltraPack.encode(["command": cmd, "transactionID": 17, "values": values] as Fields)
            let message = try UltraPack.encode(["pluginID": 0, "pluginData": payload] as Fields)
            return try inner(XCTUnwrap(vehicle.receive(message)))
        }
        XCTAssertEqual(try ask("configRequest", [Int]())["command"] as? String, "configResponse")
        let config = try UltraPack.encode(["command": "configRequest"] as Fields)
        let request = try UltraPack.encode(["pluginID": 0, "pluginData": config] as Fields)
        let pushed = try inner(XCTUnwrap(vehicle.receive(request)))
        XCTAssertEqual(pushed["command"] as? String, "configNotify")
        XCTAssertNil(pushed["transactionID"])
        let subscribed = try ask("registerRequest", [3842, 3843, 1304, 9999])
        XCTAssertEqual(subscribed["transactionID"] as? Int, 17)
        let values = try XCTUnwrap(subscribed["values"] as? UltraPack.Map)
        XCTAssertEqual(values[3843] as? Int, 31)
        XCTAssertEqual(values[1304] as? String, "63%")
        XCTAssertEqual((subscribed["errors"] as? [Int: Int])?[9999], -6727)
        XCTAssertEqual((try ask("writeRequest", [3842: 11])["errors"] as? [Int: Int])?[3842], -6727)
        XCTAssertEqual((try ask("controlRequest", [1: 11])["errors"] as? [Int: Int])?[1], -6735)
        XCTAssertNil(try vehicle.update(sample))
        let expired = try inner(XCTUnwrap(vehicle.update(UltraReadings())))
        XCTAssertEqual((expired["errors"] as? [Int: Int])?[3842], -6727)
        XCTAssertEqual(expired["command"] as? String, "updateNotify")
        XCTAssertNil(try vehicle.update(UltraReadings()))
        XCTAssertEqual(try ask("unregisterRequest", "*")["command"] as? String, "unregisterResponse")
        XCTAssertNil(try vehicle.update(sample))
        let all = try ask("registerRequest", "*")
        XCTAssertEqual((all["values"] as? UltraPack.Map)?[3842] as? Int, 50)
        _ = try ask("unregisterRequest", [3842])
        let change = try inner(XCTUnwrap(vehicle.update(UltraReadings(kmh: 60))))
        XCTAssertNil((change["values"] as? UltraPack.Map)?[3842])
        vehicle.resetSubscriptions()
        XCTAssertNil(try vehicle.update(sample))
    }

    func testPinnedModuleInterpreterAndSandbox() throws {
        let source = Data(#"local v: number = 40; return {name="DigiRing", rect={{v+2,3},{600,480}}}"#.utf8)
        let vm = try XCTUnwrap(UltraModule(source))
        XCTAssertEqual(vm.text("name"), "DigiRing")
        XCTAssertEqual(vm.frame("rect"), CGRect(x: 42, y: 3, width: 600, height: 480))
        XCTAssertNil(vm.number("rect/#1/#9"))
        XCTAssertNil(UltraModule(Data("return require('anything')".utf8)))
        XCTAssertNil(UltraModule(Data("return os.time()".utf8)))
        XCTAssertNil(UltraModule(Data("return false".utf8)))
        XCTAssertNil(UltraModule(Data([0, 1, 2, 3])))
    }

    func testUltraDisplayAndFeatureContract() throws {
        let offer = ["hevc", "uiSync", "vehicleStateProtocol"]
        XCTAssertEqual(UltraProfile.enabled(offer, installed: true, canDecodeHEVC: true),
                       ["uiSync", "hevc", "vehicleStateProtocol"])
        XCTAssertTrue(UltraProfile.enabled(["uiSync"], installed: true, canDecodeHEVC: true).isEmpty)
        XCTAssertTrue(UltraProfile.enabled(offer, installed: true, canDecodeHEVC: false).isEmpty)
        XCTAssertEqual(UltraProfile.enabled(offer, installed: false, canDecodeHEVC: true), ["vehicleStateProtocol"])
        let a = UUID().uuidString, b = UUID().uuidString
        let streams: [Fields] = [["type": 110, "uuid": a], ["type": 111, "uuid": b]]
        let panels = UltraProfile.panels(streams, center: "Center_Display", cluster: "Cluster_Display")
        XCTAssertEqual(panels.compactMap { $0["uid"] as? String }, ["Center_Display", "Cluster_Display"])
        XCTAssertEqual(panels.compactMap { ($0["initialVideoStreams"] as? [Fields])?.first?["uuid"] as? String }, [a, b])
        XCTAssertEqual(panels.compactMap { $0["properties"] as? [String] },
                       [["DPManaged"], ["DPManaged", "showsInstruments"]])
        XCTAssertTrue(UltraProfile.panels([streams[0]], center: "center", cluster: "cluster").isEmpty)
    }

    func testUltraProfilesKeepPanelContractsSeparate() throws {
        let main = UUID().uuidString, alt = UUID().uuidString
        let streams: [Fields] = [["type": 110, "uuid": main], ["type": 111, "uuid": alt]]
        let panels = UltraProfile.panels(streams, center: "C", cluster: "D", attempt: .plugin)
        XCTAssertEqual(panels.compactMap { $0["properties"] as? [String] }, [[], ["showsInstruments"]])
        XCTAssertNil(panels.first?["displayPlugins"])
        let plugin = try XCTUnwrap((panels.last?["displayPlugins"] as? [Fields])?.first)
        XCTAssertEqual(plugin["uid"] as? String, "D")
        XCTAssertEqual(plugin["videoStreams"] as? [String], [alt])
        let base: Fields = ["resources": [["resourceID": 1]], "appStates": [["appStateID": 1]]]
        let managed = UltraProfile.modes(base, attempt: .managed)
        XCTAssertEqual((managed["resources"] as? [Fields])?.count, 0)
        let alternate = UltraProfile.modes(base, attempt: .plugin)
        XCTAssertEqual((alternate["initialPermanentEntity"] as? [Fields])?.count, 1)
        XCTAssertNil(UltraProfile.modes(base, attempt: .standard)["initialPermanentEntity"])
        XCTAssertTrue(PropertyListSerialization.propertyList(alternate, isValidFor: .binary))
    }

    func testUltraIdleRecoveryIsBoundedAndRequiresOnlyEmptyRecords() {
        XCTAssertEqual(UltraAttempt.managed.next, .plugin)
        XCTAssertEqual(UltraAttempt.plugin.next, .standard)
        XCTAssertNil(UltraAttempt.standard.next)
        func idle(_ bytes: Int, main: Bool = false, ui: Bool = false, visible: Bool = false) -> Bool {
            UltraAttempt.stalled(mapBytes: bytes, emptyRecords: 7, mainStarted: main, uiRequested: ui, presented: visible)
        }
        XCTAssertTrue(idle(896))
        XCTAssertFalse(idle(897))
        XCTAssertFalse(idle(896, main: true))
        XCTAssertFalse(idle(896, ui: true))
        XCTAssertFalse(idle(896, visible: true))
    }

    func testActiveUiSyncResetAndLateReplies() throws {
        let color = UltraLayout.Palette(id: "green", light: "", dark: "")
        let layout = UltraLayout(id: "ring", name: "DigiRing", active: [:], palettes: [color])
        let choice = UltraSelection(layout: layout, palette: color, dark: false)
        var a = UltraSync(layouts: [], selection: choice, drivesCluster: false)
        var b = UltraSync(layouts: [layout], selection: choice)
        let request = try UltraPack.decode(a.begin(display: "Center_Display"))
        XCTAssertEqual(request["displayUUID"] as? String, "Center_Display")
        _ = try b.begin(display: "Cluster_Display")
        _ = try b.begin(display: "Cluster_Display")
        func message(_ display: String, _ sn: Int, kind: Int = 1, psn: Int = 1) throws -> UltraPack.Map {
            let head = ["type": kind, "ssn": sn, "psn": psn, "asn": 1, "version": 2]
            let body = try PropertyListSerialization.data(fromPropertyList: head, format: .binary, options: 0)
            return ["displayUUID": display, "data": body]
        }
        XCTAssertTrue(try b.receive(panel: message("Cluster_Display", 1)).isEmpty)
        XCTAssertEqual(try a.receive(panel: message("Center_Display", 1)).count, 1)
        XCTAssertTrue(a.ready)
        XCTAssertFalse(b.ready)
        XCTAssertEqual(try b.receive(panel: message("Cluster_Display", 2)).count, 4)
        XCTAssertTrue(b.ready)
        XCTAssertEqual(try b.receive(panel: message("Cluster_Display", 2, kind: 2, psn: 5)).count, 1)
        XCTAssertFalse(b.ready)
        var transport = UltraFrames()
        var frame = UltraFrames.pack(Data([1]))
        XCTAssertFalse(try XCTUnwrap(transport.receive(frame).first).isUICommand)
        frame.replaceSubrange(16..<20, with: "comm".utf8)
        XCTAssertTrue(try XCTUnwrap(transport.receive(frame).first).isUICommand)
        frame[31] = 1
        XCTAssertFalse(try XCTUnwrap(transport.receive(frame).first).isUICommand)
    }

    func testProjectionFallbackAndTouchRouting() {
        for mode in UltraView.allCases {
            XCTAssertNil(mode.resolved(main: false, cluster: false))
            XCTAssertEqual(mode.resolved(main: true, cluster: false), .main)
            XCTAssertEqual(mode.resolved(main: true, cluster: true), mode)
        }
        XCTAssertEqual(UltraView.pair.resolved(main: false, cluster: true), .cluster)
        XCTAssertNil(UltraView.main.resolved(main: false, cluster: true))
        XCTAssertEqual(UltraView.cluster.resolved(main: false, cluster: true), .cluster)
        XCTAssertNil(UltraView.cluster.mainY(0.9))
        XCTAssertNil(UltraView.pair.mainX(0.1, browserCanvas: true))
        XCTAssertNil(UltraView.pair.mainX(0.9, browserCanvas: true))
        XCTAssertEqual(UltraView.pair.mainX(0.25, browserCanvas: true), 0)
        XCTAssertEqual(UltraView.pair.mainX(0.75, browserCanvas: true), 1)
        XCTAssertEqual(UltraView.pair.mainX(0.1, browserCanvas: false), 0.1)
        XCTAssertNil(UltraView.pair.mainY(0.49))
        XCTAssertEqual(UltraView.pair.mainY(0.5), 0)
        XCTAssertEqual(UltraView.pair.mainY(0.75), 0.5)
        XCTAssertEqual(UltraView.pair.mainY(1), 1)
        XCTAssertEqual(UltraView.main.mainY(0.7), 0.7)
    }

    func testCarDDPZonesAndCachedLayout() throws {
        let old = Data(#"{"name":"DigiRing","id":"1","active":{},"palettes":[]}"#.utf8)
        var layout = try JSONDecoder().decode(UltraLayout.self, from: old)
        XCTAssertEqual(layout.mapRect, CGRect(x: 660, y: 120, width: 600, height: 480))
        XCTAssertEqual(layout.dial(left: true).width, 600)
        XCTAssertNil(UltraLayout.zone([[1, 2], [1920, 721]]))
        XCTAssertNil(UltraLayout.zone([[0], [1, 2]]))
        let frame = try XCTUnwrap(UltraLayout.zone([[0, 0], [1920, 720]]))
        layout.zones = ["DCA_Map": frame]
        let data = try PropertyListEncoder().encode(layout)
        XCTAssertEqual(try PropertyListDecoder().decode(UltraLayout.self, from: data).mapRect, frame)
    }

    func testUiSyncSessionAndPhoneChoice() throws {
        let palette = UltraLayout.Palette(id: "green", light: "", dark: "")
        let second = UltraLayout.Palette(id: "blue", light: "", dark: "")
        let layout = UltraLayout(id: "test", name: "test", active: ["zone": "map"], palettes: [palette, second])
        var sync = UltraSync(layouts: [layout], selection: .init(layout: layout, palette: palette, dark: false))
        func plist(_ fields: Fields) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        }
        func packet(_ fields: Fields) throws -> Data {
            try UltraPack.encode(["displayUUID": "Cluster_Display", "data": try plist(fields)] as Fields)
        }
        var console = UltraSync(layouts: [], selection: sync.selected, drivesCluster: false)
        _ = try console.receive(packet(["type": 0, "id": 7]))
        XCTAssertEqual(try console.receive(packet(["type": 1, "ssn": 1, "version": 2])).count, 1)
        XCTAssertFalse(sync.ready)
        let reset = try sync.receive(packet(["type": 0, "id": 12]))
        XCTAssertEqual(reset.count, 1)
        XCTAssertTrue(try sync.receive(packet(["type": 1, "ssn": 3])).isEmpty)
        let replies = try sync.receive(packet(["type": 1, "ssn": 1, "psn": 1, "version": 2]))
        XCTAssertEqual(replies.count, 4)
        XCTAssertTrue(sync.ready)
        let appearance = try plist(["type": 19, "data": ["preference": 2]])
        XCTAssertEqual(try sync.receive(packet(["type": 2, "ssn": 1, "psn": 2, "data": appearance])).count, 1)
        XCTAssertTrue(sync.selected.dark)
        let color = try plist(["type": 16, "data": ["paletteID": "blue"]])
        _ = try sync.receive(packet(["type": 2, "ssn": 1, "psn": 3, "data": color]))
        XCTAssertEqual(sync.selected.palette.id, "blue")
        _ = try sync.receive(packet(["type": 0]))
        XCTAssertFalse(sync.ready)
    }
}
