import XCTest
import CoreGraphics
@testable import TDSCarKitCore

final class UltraTests: XCTestCase {
    typealias Fields = [String: Any]

    func testUltraMediaSubscriptionAndArtworkNegotiation() throws {
        let address = "00:11:22:33:44:55"
        let basic = try AccessoryMessages.identification(name: "test", deviceID: address)
        XCTAssertEqual(basic, try AccessoryMessages.identification(name: "test", deviceID: address, nowPlaying: true))
        let ultra = try AccessoryMessages.identification(name: "test", deviceID: address, requestUltra: true, nowPlaying: true)
        XCTAssertEqual(ultra.parameters.first { $0.id == 6 }?.value, Data([0x43, 1, 0x50, 0, 0x50, 2]))
        for artwork in [false, true] {
            let request = try AccessoryMessages.startNowPlaying(artwork: artwork)
            XCTAssertEqual(request.id, 0x5000)
            XCTAssertEqual(try IAP2Parameter.parse(request.parameters[0].value).contains { $0.id == 26 }, artwork)
        }
    }

    func testMusicButtonsFollowRenderedCluster() {
        let panel = UltraMusicPanel(extent: CGRect(x: 660, y: 120, width: 600, height: 480))
        for (index, button) in UltraMusicPanel.Button.allCases.enumerated() {
            let x = Double(780 + index * 180) / 1920
            let y = 524.0 / 720
            XCTAssertEqual(panel.button(x: x, y: y, view: .cluster, browser: false), button)
            XCTAssertEqual(panel.button(x: x / 2 + 0.25, y: y / 2, view: .pair, browser: true), button)
            XCTAssertEqual(panel.button(x: x, y: y / 2, view: .pair, browser: false), button)
            XCTAssertNil(panel.button(x: x, y: y, view: .pair, browser: false))
            XCTAssertNil(panel.button(x: x, y: y, view: .main, browser: false))
        }
        let single = UltraMusicPanel(extent: CGRect(x: 1290, y: 90, width: 600, height: 600))
        let center = 1590.0 / 1920
        let y = 554.0 / 720
        XCTAssertEqual(single.button(x: center, y: y, view: UltraView.separate.touchTarget(local: false), browser: true), .playPause)
        XCTAssertNil(single.button(x: center, y: y, view: UltraView.separate.touchTarget(local: true), browser: true))
        XCTAssertNil(single.button(x: 0.82, y: y / 2, view: .pair, browser: true))
        XCTAssertNil(single.button(x: center, y: 0.2, view: .cluster, browser: false))
        // MapsMedia fits a 600×480 card in 600×462, leaving the lower strip free.
        let maps = UltraMusicPanel(extent: CGRect(x: 671.25, y: 234, width: 577.5, height: 462))
        XCTAssertEqual(maps.button(x: 0.5, y: 0.57, view: .cluster, browser: true), .playPause)
        XCTAssertNil(maps.button(x: 0.5, y: 0.8, view: .cluster, browser: true))
    }

    func testMusicTouchIsCapturedOnlyAtInitialContact() {
        var touches = UltraMusicTouches()
        XCTAssertEqual(touches.update(source: "local", count: 1, hit: .next).press, .next)
        XCTAssertNil(touches.update(source: "local", count: 1, hit: .next).press)
        XCTAssertTrue(touches.update(source: "local", count: 1, hit: nil).consume)
        XCTAssertFalse(touches.update(source: "remote", count: 1, hit: nil).consume)
        XCTAssertNil(touches.update(source: "remote", count: 1, hit: .previous).press)
        XCTAssertTrue(touches.update(source: "local", count: 0, hit: nil).consume)
        XCTAssertFalse(touches.update(source: "remote", count: 0, hit: nil).consume)
        XCTAssertNil(touches.update(source: "remote", count: 2, hit: .previous).press)
        XCTAssertEqual(touches.update(source: "local", count: 1, hit: .playPause).press, .playPause)
    }

    func testFactoryWeatherPositions() throws {
        for name in ["Cobranded", "DigiRing", "DigiBandTicks", "DigiBand", "Modular", "MapsMedia"] {
            let layout = UltraLayout(id: "1", name: name, active: [:], palettes: [])
            let slot = try XCTUnwrap(layout.weatherSlot)
            let panel = layout.dial(left: false)
            XCTAssertTrue(panel.contains(slot))
            if name == "Modular" || name == "MapsMedia" {
                XCTAssertEqual(slot.midX, panel.minX + 68)
                XCTAssertLessThan(slot.maxX, panel.minX + 150)
            } else {
                XCTAssertEqual(slot.midX, panel.midX)
                XCTAssertGreaterThan(slot.minY, panel.midY + 50)
                XCTAssertLessThan(slot.maxY, panel.midY + 140)
            }
        }
        for name in ["SingleDigiBand", "SingleDigiRing", "SingleDigiBandTicks", "unknown"] {
            XCTAssertNil(UltraLayout(id: "1", name: name, active: [:], palettes: []).weatherSlot)
        }
    }

    func testAutomaticMusicAndNavigationPriority() throws {
        func field(_ id: UInt16, _ bytes: [UInt8]) throws -> Data {
            try IAP2Parameter(id: id, value: Data(bytes)).encoded()
        }
        var media = UltraMusic()
        let item = try field(1, [65, 0]) + field(26, [7]) + field(12, [67])
        let playing = try field(0, [1]) + field(1, [0, 0, 3, 232])
        media.update(IAP2Message(id: 0x5001, parameters: [
            IAP2Parameter(id: 1, value: playing), IAP2Parameter(id: 0, value: item)]))
        XCTAssertEqual(media.track.position, 1000)
        XCTAssertEqual(media.track.artist, "C")
        XCTAssertFalse(media.track.visible(in: .map, navigating: false))
        XCTAssertTrue(media.track.visible(in: .automatic, navigating: false))
        var route = ClusterRoute()
        route.receive(IAP2Message(id: 0x5201, parameters: [IAP2Parameter(id: 1, value: Data([1]))]), now: 1)
        XCTAssertFalse(media.track.visible(in: .automatic, navigating: route.isNavigating))
        XCTAssertTrue(media.track.visible(in: .music, navigating: route.isNavigating))
        route.receive(IAP2Message(id: 0x5201, parameters: [IAP2Parameter(id: 1, value: Data([2]))]), now: 2)
        XCTAssertTrue(media.track.visible(in: .automatic, navigating: route.isNavigating))
        XCTAssertNil(media.transfer(Data([8, 4])))
        XCTAssertEqual(media.transfer(Data([7, 4])), Data([7, 1]))
        XCTAssertNil(media.transfer(Data([7, 0x80, 0xff, 0xd8])))
        XCTAssertEqual(media.transfer(Data([7, 0x40, 0xff])), Data([7, 5]))
        XCTAssertNotNil(media.track.artwork)
        let old = media.track
        media.update(IAP2Message(id: 0x5001, parameters: [IAP2Parameter(id: 0, value: try field(4, [1]))]))
        XCTAssertEqual(media.track, old)
        media.update(IAP2Message(id: 0x5001, parameters: [IAP2Parameter(id: 0, value: try field(1, [66]))]))
        XCTAssertEqual(media.track.title, "B")
        XCTAssertEqual(media.track.artist, "")
        XCTAssertNil(media.track.artwork)
        XCTAssertNil(media.track.position)
        XCTAssertNil(media.transfer(Data([7, 0xc0, 0xff, 0xd8, 0xff])))
        media.update(IAP2Message(id: 0x5001, parameters: [IAP2Parameter(id: 1, value: try field(0, [2]))]))
        XCTAssertFalse(media.track.visible(in: .automatic, navigating: false))
        XCTAssertTrue(media.track.visible(in: .music, navigating: false))
    }

    func testIsolatedClusterSceneDrawsAndRejectsInvalidResources() throws {
        let scene = try UltraScene()
        let source = Data("""
        local layer = CP.DPLayer.create()
        layer.frame = CP.DPRect(0, 0, 10, 10)
        layer.backgroundColor = CP.DPColor(1, 0, 0, 1)
        CP.setRootLayer("Cluster_Display", layer)
        assert(io == nil and os == nil)
        assert(CP.getVehicleData({2})[2] == CP.INVALIDVALUE)
        local limits = CP.getVehicleData({4, 5})
        assert(limits[4] == 80 and limits[5] == 50)
        assert(next(CP.setVehicleData({[2] = 42})) == nil)
        local task = CP.DPLuaTask.create()
        task:run(function()
            for _, expected in ipairs({CP.INVALIDVALUE, 0, 85, CP.INVALIDVALUE}) do
                coroutine.yield()
                local values = CP.getVehicleData({2, 8, 22})
                assert(values[8] == expected and values[22] == expected)
                local dial = CP.getVehicleData({18, 21})
                if expected == 85 then
                    assert(values[2] == 42 and dial[18] == 6800 and dial[21] == CP.INVALIDVALUE)
                    local t = CP.getVehicleData({26, 28, 29, 30, 31, 37})
                    assert(t[26] == 98 and t[28] == 151 and t[29] == false)
                    assert(t[30] == 1082 and t[31] == 32 and t[37] == 0)
                else
                    assert(dial[18] == CP.INVALIDVALUE and dial[21] == CP.INVALIDVALUE)
                end
            end
        end)
        """.utf8)
        XCTAssertThrowsError(try scene.add("../main.lua", source))
        XCTAssertThrowsError(try scene.add("main.luac", source))
        try scene.add("main.lua", source)
        let color = UltraLayout.Palette(id: "custom", light: "", dark: "")
        let layout = UltraLayout(id: "6C45CC47-EC01-527A-B40D-1316AA9C936F", name: "test", active: [:], palettes: [color])
        let choice = UltraSelection(layout: layout, palette: color, dark: true)
        try scene.start(display: "Cluster_Display", selection: choice, speedScale: .urban)
        XCTAssertEqual(try scene.tick(0, UltraReadings()), 1)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 10, height: 10, bitsPerComponent: 8,
                                          bytesPerRow: 40, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        try scene.draw(in: ctx)
        let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: bytes, count: 4)), [255, 0, 0, 255])
        XCTAssertEqual(try scene.tick(0.1, UltraReadings(charge: 0)), 1)
        XCTAssertEqual(try scene.tick(0.2, UltraReadings(kmh: 42, charge: 85, range: 98, frontC: 0, rearC: 32),
                                     dial: UltraRightInstrument(.init(charge: 85, powerWatts: 3250), dual: true)), 1)
        XCTAssertEqual(try scene.tick(0.3, UltraReadings()), 1)
        XCTAssertThrowsError(try scene.tick(-1, UltraReadings()))
        XCTAssertThrowsError(try scene.draw(in: ctx))

        let bad = try UltraScene()
        try bad.add("main.lua", Data("require('../escape')".utf8))
        XCTAssertThrowsError(try bad.start(display: "Cluster_Display", selection: choice))
    }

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
        let normal = try AccessoryMessages.identification(name: "Test", deviceID: id, requestUltra: false)
        let legacy = try AccessoryMessages.identification(name: "Test", deviceID: id)
        XCTAssertEqual(try normal.encoded(), try legacy.encoded())
        let ultra = try AccessoryMessages.identification(name: "Test", deviceID: id, requestUltra: true)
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

    func testThemedWirelessStartupChoosesOneTransport() throws {
        let wifi = try AccessoryMessages.WiFi(ssid: "test", password: "", channel: 1)
        let key = Data(repeating: 42, count: 32)
        let id = "02:03:04:05:06:07"
        let wireless = try AccessoryMessages.startSession(address: "10.0.0.1", port: 7000, deviceID: id,
            wifi: wifi, airPlayPublicKey: key, theme: ("example", 985, "19.0"))
        XCTAssertEqual(wireless.parameters.map(\.id), [1, 2, 3, 4, 5, 6, 7])
        XCTAssertEqual(wireless.parameters.first { $0.id == 4 }?.value, Data((String(repeating: "2a", count: 32) + "\0").utf8))
        let ordinary = try AccessoryMessages.startSession(address: "10.0.0.1", port: 7000, deviceID: id, wifi: wifi)
        XCTAssertEqual(ordinary.parameters.map(\.id), [0, 1, 2, 3, 4, 5])
    }

    func testUltraOnlyReleasesPermanentAccessoryScreen() throws {
        let request = try XCTUnwrap(UltraAttempt.releaseScreen(["resourceID": 1, "entity": 2, "permanentEntity": 2]))
        XCTAssertEqual(request["type"] as? String, "changeModes")
        let params = try XCTUnwrap(request["params"] as? Fields)
        XCTAssertEqual(params["resources"] as? [[String: Int]], [["resourceID": 1, "transferType": 2]])
        for (id, owner, permanent) in [(2, 2, 2), (1, 1, 1), (1, 2, 1), (1, 1, 2)] {
            XCTAssertNil(UltraAttempt.releaseScreen(["resourceID": id, "entity": owner, "permanentEntity": permanent]))
        }
        XCTAssertNil(UltraAttempt.releaseScreen([:]))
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

    func testSpeedScaleKeepsLiveSpeedIndependentOfDialRange() throws {
        XCTAssertEqual(UltraSpeedScale.allCases.map { $0.rawValue }, [300, 40, 60, 80, 100, 120])
        XCTAssertEqual(UltraSpeedScale.allCases.map { $0.mph }, [186, 25, 37, 50, 62, 75])
        XCTAssertNil(UltraSpeedScale.city.fraction(nil))
        XCTAssertEqual(UltraSpeedScale.city.fraction(30), 0.5)
        XCTAssertEqual(UltraSpeedScale.city.fraction(85), 1)
        for scale in UltraSpeedScale.allCases {
            let sample = UltraReadings(kmh: 85)
            let vehicle = UltraVehicle(labels: [], sample: sample, speedScale: scale)
            let plugins = try XCTUnwrap(vehicle.info["pluginConfigs"] as? [Fields])
            let accessories = try XCTUnwrap(plugins.first?["accessories"] as? [Fields])
            let services = try XCTUnwrap(accessories.first?["services"] as? [Fields])
            let fields = try XCTUnwrap(services.first?["characteristics"] as? [Fields])
            func initial(_ id: Int) -> Int? {
                fields.first { $0["iid"] as? Int == id }?["initialValue"] as? Int
            }
            XCTAssertEqual(initial(3842), 85)
            XCTAssertEqual(initial(3844), scale.rawValue)
            XCTAssertEqual(initial(3845), scale.mph)
        }
    }

    func testRightDialAvailabilityRespectsNavigation() throws {
        let dual = ["Cobranded", "DigiRing", "DigiBand", "DigiBandTicks", "Modular"]
        let other = ["SingleDigiRing", "SingleDigiBand", "SingleDigiBandTicks", "MapsMedia"]
        for name in dual + other {
            var layout = UltraLayout(id: name, name: name, active: [:], palettes: [])
            if dual.contains(name) {
                let rect = try XCTUnwrap(layout.rightInstrument)
                XCTAssertFalse(rect.intersects(layout.mapRect))
                layout.zones = ["DCA_Map": rect]
                XCTAssertNil(layout.rightInstrument)
            } else {
                XCTAssertNil(layout.rightInstrument)
            }
        }
    }

    func testUltraReadoutFallbackAndTemperatureSources() {
        var sample = UltraReadings(front: 2.1, previousRear: 2.5, frontC: 0, rearC: 31,
                                   batteryC: 36, mosC: 42, weatherC: 17)
        XCTAssertEqual(sample.outside(.front), 0)
        XCTAssertEqual(sample.outside(.weather), 17)
        XCTAssertEqual(sample.temperature(.rear), 31)
        XCTAssertEqual(sample.temperature(.battery), 36)
        XCTAssertEqual(sample.temperature(.mos), 42)
        sample.frontC = nil
        XCTAssertEqual(sample.outside(.front), 17)
        XCTAssertEqual(UltraRightInstrument(sample, dual: false).center(.power), .pressure)
        sample.charge = 90
        sample.powerWatts = -600
        for scale in UltraDisplayOptions.Limit.allCases {
            let gauge = UltraRightInstrument(sample, dual: false, options: .init(track: .power, limit: scale))
            XCTAssertEqual(gauge.center(.pressure), .pressure)
            XCTAssertEqual(gauge.trackFraction ?? -1, 600 / Double(scale.rawValue), accuracy: 0.0001)
            XCTAssertEqual(gauge.powerKW, -0.6)
        }
        sample.front = nil
        sample.previousRear = nil
        XCTAssertEqual(UltraRightInstrument(sample, dual: false).center(.pressure), .battery)
    }

    func testRightTracksStayIndependentOfTextAndEachOther() {
        let both = UltraRightInstrument(.init(charge: 86, powerWatts: 3250), dual: true)
        XCTAssertEqual(both.trackFraction, 0.86)
        XCTAssertEqual(both.bandFraction, 1)
        XCTAssertEqual(both.maximum, 2)
        XCTAssertEqual(both.center(.power), .power)
        XCTAssertEqual(both.center(.battery), .battery)
        let battery = UltraRightInstrument(.init(charge: 86), dual: true)
        XCTAssertEqual(battery.trackFraction, 0.86)
        XCTAssertNil(battery.bandFraction)
        XCTAssertEqual(battery.center(.power), .battery)
        XCTAssertEqual(battery.maximum, 2)
        let power = UltraRightInstrument(.init(powerWatts: -1250), dual: true)
        XCTAssertEqual(power.powerKW, -1.25)
        XCTAssertEqual(power.bandFraction, 0.625)
        XCTAssertNil(power.trackFraction)
        XCTAssertEqual(power.center(.battery), .power)
        let invalid = UltraRightInstrument(.init(charge: 101, powerWatts: .nan), dual: true)
        XCTAssertNil(invalid.trackFraction)
        XCTAssertNil(invalid.bandFraction)
        let zero = UltraRightInstrument(.init(charge: 0, powerWatts: 0), dual: true)
        XCTAssertEqual(zero.bandFraction, 0)
        XCTAssertEqual(zero.trackFraction, 0)
        let single = UltraRightInstrument(.init(charge: 90, powerWatts: 3250), dual: false)
        XCTAssertNil(single.bandFraction)
        XCTAssertEqual(single.trackFraction, 0.9)
        XCTAssertEqual(single.maximum, 100)
    }

    func testHistoricalTemperaturesStayLocalAndRespectSourceSelection() {
        var sample = UltraReadings(weatherC: 10, previousFrontC: 8, previousRearC: 0)
        XCTAssertEqual(sample.temperature(.rear), 0)
        XCTAssertNil(sample.temperature(.battery))
        XCTAssertNil(sample.temperature(.mos))
        XCTAssertEqual(sample.outside(.front), 8)
        XCTAssertEqual(sample.outside(.weather), 10)
        sample.rearC = 12
        sample.frontC = 7
        XCTAssertEqual(sample.temperature(.rear), 12)
        XCTAssertEqual(sample.outside(.front), 7)
    }

    func testPreviousPressureIsDisplayOnlyAndIndependentPerWheel() {
        var sample = UltraReadings(previousFront: 2.25, previousRear: 2.5)
        XCTAssertEqual(Array(sample.displayRows.suffix(2)), ["2.25 bar", "2.50 bar"])
        XCTAssertEqual(Array(sample.rows.suffix(2)), ["—", "—"])
        sample.front = 2.35
        XCTAssertEqual(Array(sample.displayRows.suffix(2)), ["2.35 bar", "2.50 bar"])
        XCTAssertEqual(Array(sample.rows.suffix(2)), ["2.35 bar", "—"])
        sample.rear = 2.6
        XCTAssertEqual(sample.displayRows, sample.rows)
        let invalid = UltraReadings(previousFront: .nan, previousRear: -1)
        XCTAssertEqual(invalid.displayRows, UltraReadings().rows)
    }

    func testReadSubscribeExpireAndRejectControl() throws {
        let sample = UltraReadings(kmh: 50, charge: 63, front: 2.4, previousRear: 2.6)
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
        let subscribed = try ask("registerRequest", [3842, 3843, 1304, 1320, 1328, 9999])
        XCTAssertEqual(subscribed["transactionID"] as? Int, 17)
        let values = try XCTUnwrap(subscribed["values"] as? UltraPack.Map)
        XCTAssertEqual(values[3843] as? Int, 31)
        XCTAssertEqual(values[1304] as? String, "63%")
        XCTAssertEqual(values[1320] as? String, "2.40 bar")
        XCTAssertEqual(values[1328] as? String, "—")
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

    func testRetiredStartupSelectionMigratesWithoutChangingLocalPreference() throws {
        let suite = "UltraTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(UltraAttempt.load(defaults), .managed)
        defaults.set("plugin", forKey: UltraAttempt.preference)
        XCTAssertEqual(UltraAttempt.load(defaults), .managed)
        XCTAssertEqual(defaults.string(forKey: UltraAttempt.preference), "managed")
        defaults.set("local", forKey: UltraAttempt.preference)
        XCTAssertEqual(UltraAttempt.load(defaults), .local)
        XCTAssertEqual(defaults.string(forKey: UltraAttempt.preference), "local")
    }

    func testManagedNegotiationAndIndependentLanes() {
        let offer = ["hevc", "iAPChannel", "uiSync", "vehicleStateProtocol"]
        XCTAssertEqual(UltraProfile.enabled(offer, installed: true, canDecodeHEVC: true), ["uiSync", "hevc"])
        XCTAssertEqual(UltraProfile.enabled(offer, installed: false, canDecodeHEVC: true), ["vehicleStateProtocol"])
        XCTAssertTrue(UltraProfile.enabled(["iAPChannel", "vehicleStateProtocol"], installed: true,
                                           canDecodeHEVC: true).isEmpty)
        XCTAssertTrue(UltraProfile.enabled(offer, installed: true, canDecodeHEVC: true, attempt: .local).isEmpty)
        for index in 1...4 {
            let ids = (1...4).map { UltraProfile.streamID(isIAP: $0 == index, reserved: true, ordinal: $0) }
            XCTAssertEqual(Set(ids).count, 4)
            XCTAssertEqual(ids[index - 1], 1)
        }
        XCTAssertEqual(UltraProfile.streamID(isIAP: false, reserved: false, ordinal: 1), 1)
    }

    func testIAPLinkOverCommunicationFrames() throws {
        var link = UltraIAPLink()
        let handshake = try link.opening()
        var stream = UltraFrames()
        var packet = UltraFrames.pack(handshake)
        packet.replaceSubrange(16..<20, with: "comm".utf8)
        XCTAssertTrue(try stream.receive(packet.prefix(8)).isEmpty)
        let frame = try XCTUnwrap(stream.receive(packet.dropFirst(8)).first)
        XCTAssertTrue(frame.isCommunication)
        XCTAssertTrue(try link.receive(frame.message.prefix(7)).replies.isEmpty)
        XCTAssertEqual(try link.receive(frame.message.dropFirst(7)).replies.count, 1)
        XCTAssertTrue(link.linked)
        let update = IAP2Message(id: 0x5201)
        let bytes = try update.encoded()
        let first = try IAP2Packet(control: 0x40, sequence: 3, acknowledgement: 0, session: 10,
                                   payload: bytes.prefix(4)).encoded()
        let last = try IAP2Packet(control: 0x40, sequence: 4, acknowledgement: 0, session: 10,
                                  payload: bytes.dropFirst(4)).encoded()
        XCTAssertTrue(try link.receive(first).messages.isEmpty)
        XCTAssertEqual(try link.receive(first + last).messages, [update])
        XCTAssertThrowsError(try link.receive(Data([0, 0])))
    }

    func testUltraWeatherSlotUsesConditionsNotTireTemperature() {
        var values = UltraReadings(frontC: 6, weatherC: 18)
        XCTAssertNil(values.weatherSymbol(night: false))
        values.weatherCode = 0
        XCTAssertEqual(values.weatherSymbol(night: false), "sun.max.fill")
        XCTAssertEqual(values.weatherSymbol(night: true), "moon.stars.fill")
        values.weatherCode = 61
        XCTAssertEqual(values.weatherSymbol(night: true), "cloud.rain.fill")
        XCTAssertEqual(values.outside(.front), 6)
        values.weatherCode = -1
        XCTAssertNil(values.weatherSymbol(night: false))
    }

    func testUltraSpeedRequiresPermissionAndForegroundOrBackgroundOptIn() {
        for foreground in [false, true] {
            for allow in [false, true] {
                XCTAssertFalse(UltraSpeedSample.mayUpdate(foreground: foreground, authorized: false,
                                                          backgroundAllowed: allow))
                XCTAssertEqual(UltraSpeedSample.mayUpdate(foreground: foreground, authorized: true,
                                                          backgroundAllowed: allow), foreground || allow)
            }
        }
    }

    func testUltraSpeedInvalidAndOldSamplesDoNotFreezeOrReplaceAFreshSpeed() {
        var sample = UltraSpeedSample()
        XCTAssertNil(sample.value(at: 90))
        sample.accept(metersPerSecond: 10, timestamp: 100, now: 101)
        for invalid in [-1, Double.nan, Double.infinity, 100] {
            sample.accept(metersPerSecond: invalid, timestamp: 101, now: 101)
        }
        sample.accept(metersPerSecond: 5, timestamp: 99, now: 101)
        sample.accept(metersPerSecond: 7, timestamp: 110, now: 101)
        XCTAssertEqual(sample.value(at: 105), 36)
        XCTAssertNil(sample.value(at: 105.1))
        sample.accept(metersPerSecond: 0, timestamp: 106, now: 106)
        XCTAssertEqual(sample.value(at: 106), 0)
        sample.accept(metersPerSecond: 11.6, timestamp: 107, now: 107)
        XCTAssertEqual(sample.value(at: 107), 42)
        XCTAssertEqual(sample.accepted, 3)
    }

    func testUltraInstrumentSilenceBacksOffAndRecoversAfterThreeAttempts() {
        var progress = UltraInstrumentProgress(now: 0)
        XCTAssertEqual(progress.check(now: 5, received: nil, decoded: nil, canRequest: true), .none)
        XCTAssertEqual(progress.check(now: 6, received: nil, decoded: nil, canRequest: false), .none)
        XCTAssertEqual(progress.attempts, 0)
        for t in [6.0, 16, 36, 96] {
            XCTAssertEqual(progress.check(now: t, received: nil, decoded: nil, canRequest: true),
                           .request(rebuild: false))
            XCTAssertEqual(progress.check(now: t + 2, received: nil, decoded: nil, canRequest: true), .none)
        }
        XCTAssertEqual(progress.check(now: 100, received: 99, decoded: 99, canRequest: true), .resumed)
        XCTAssertEqual(progress.check(now: 102, received: 101, decoded: 101, canRequest: true), .none)
        XCTAssertEqual(progress.attempts, 0)
        XCTAssertEqual(progress.check(now: 108, received: 101, decoded: 101, canRequest: true),
                       .request(rebuild: false))
    }

    func testUltraInstrumentStalledDecoderAndStaticMapAreDistinct() {
        var progress = UltraInstrumentProgress(now: 0)
        XCTAssertEqual(progress.check(now: 8, received: 7, decoded: 1, canRequest: true),
                       .request(rebuild: false))
        XCTAssertEqual(progress.check(now: 18, received: 17, decoded: 1, canRequest: true),
                       .request(rebuild: true))
        XCTAssertEqual(progress.check(now: 20, received: 19, decoded: 19, canRequest: true), .resumed)
        XCTAssertEqual(progress.check(now: 26, received: 19, decoded: 19, canRequest: true), .none)
        XCTAssertEqual(progress.check(now: 38, received: 19, decoded: 19, canRequest: true),
                       .request(rebuild: false))
    }

    func testUltraDisplayAndFeatureContract() throws {
        let offer = ["hevc", "uiSync", "vehicleStateProtocol"]
        XCTAssertEqual(UltraProfile.enabled(offer, installed: true, canDecodeHEVC: true), ["uiSync", "hevc"])
        XCTAssertTrue(UltraProfile.enabled(offer, installed: true, canDecodeHEVC: true, attempt: .local).isEmpty)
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
        let panels = UltraProfile.panels(streams, center: "C", cluster: "D", attempt: .managed)
        XCTAssertEqual(panels.count, 2)
        for panel in panels {
            XCTAssertEqual(Set(panel.keys), Set(["uid", "properties", "initialVideoStreams"]))
        }
        XCTAssertTrue(UltraProfile.panels(streams, center: "C", cluster: "D", attempt: .local).isEmpty)
        let base: Fields = ["resources": [["resourceID": 1]], "appStates": [["appStateID": 1]]]
        let managed = UltraProfile.modes(base, attempt: .managed)
        XCTAssertEqual((managed["resources"] as? [Fields])?.count, 0)
        XCTAssertNil(managed["initialPermanentEntity"])
        let local = UltraProfile.modes(base, attempt: .local)
        XCTAssertEqual(local["resources"] as? [[String: Int]], [["resourceID": 1]])
        XCTAssertNil(local["initialPermanentEntity"])
        XCTAssertTrue(PropertyListSerialization.propertyList(managed, isValidFor: .binary))
    }

    func testUltraMainBarOnlyChangesTheMainDisplayContract() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(UltraMainBar.load(defaults), .factory)
        defaults.set("unknown", forKey: UltraMainBar.preference)
        XCTAssertEqual(UltraMainBar.load(defaults), .factory)
        defaults.set(UltraView.separate.rawValue, forKey: UltraView.preference)
        defaults.set(UltraMainBar.sidebar.rawValue, forKey: UltraMainBar.preference)
        XCTAssertEqual(UltraMainBar.load(defaults), .sidebar)
        XCTAssertEqual(UltraView.load(defaults), .separate)
        let streams: [Fields] = [110, 111].map {
            ["type": $0, "uuid": UUID().uuidString, "widthPixels": 1920, "heightPixels": 720]
        }
        let original = UltraProfile.panels(streams, center: "C", cluster: "D")
        let side = UltraProfile.panels(streams, center: "C", cluster: "D", mainBar: .sidebar)
        XCTAssertEqual(side.count, 2)
        XCTAssertEqual(side.first?["properties"] as? [String], [])
        XCTAssertEqual(original.first?["properties"] as? [String], ["DPManaged"])
        var expected = original
        guard expected.count == 2 else { return XCTFail("Missing factory panel") }
        expected[0]["properties"] = [String]()
        XCTAssertEqual(side as NSArray, expected as NSArray)
        XCTAssertTrue(PropertyListSerialization.propertyList(side, isValidFor: .binary))
        let modes: Fields = ["resources": [["resourceID": 1], ["resourceID": 2]],
                             "appStates": [["appStateID": 1]]]
        let standard = UltraProfile.modes(modes, attempt: .managed, mainBar: .sidebar)
        XCTAssertEqual(standard as NSDictionary, modes as NSDictionary)
        XCTAssertTrue(UltraProfile.panels(streams, center: "C", cluster: "D",
                                          attempt: .local, mainBar: .sidebar).isEmpty)
    }

    func testUltraScreenDoesNotChangeSecondaryNavigation() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(UltraView.load(defaults), .cluster)
        defaults.set(CarPlayClusterMode.combined.rawValue, forKey: CarPlayClusterMode.preference)
        for view in UltraView.allCases {
            defaults.set(view.rawValue, forKey: UltraView.preference)
            XCTAssertEqual(UltraView.load(defaults), view)
            XCTAssertEqual(CarPlayClusterMode.load(defaults), .combined)
        }
    }

    func testManagedWarmupNeverFlashesLocalInstruments() {
        XCTAssertEqual(UltraOverlaySource.resolve(managed: true, frame: false, failed: false), .waiting)
        XCTAssertEqual(UltraOverlaySource.resolve(managed: true, frame: true, failed: false), .factory)
        XCTAssertEqual(UltraOverlaySource.resolve(managed: true, frame: false, failed: true), .local)
        XCTAssertEqual(UltraOverlaySource.resolve(managed: false, frame: false, failed: false), .local)
    }

    func testUltraIdleRecoveryIsBoundedAndRequiresOnlyEmptyRecords() {
        XCTAssertEqual(UltraAttempt.managed.next, .local)
        XCTAssertNil(UltraAttempt.local.next)
        func idle(_ bytes: Int, main: Bool = false, ui: Bool = false, visible: Bool = false) -> Bool {
            UltraAttempt.stalled(mapBytes: bytes, emptyRecords: 7, mainStarted: main, uiRequested: ui, presented: visible)
        }
        XCTAssertTrue(idle(896))
        XCTAssertFalse(idle(897))
        XCTAssertFalse(idle(896, main: true))
        XCTAssertFalse(idle(896, ui: true))
        XCTAssertFalse(idle(896, visible: true))
    }

    func testLocalClusterNeedsLiveVideoAndNeverClaimsNativeSync() {
        for view in UltraView.allCases {
            XCTAssertNil(UltraAttempt.local.resolvedView(view, main: false, cluster: false, hasLayout: true))
            XCTAssertEqual(UltraAttempt.local.resolvedView(view, main: true, cluster: false, hasLayout: true), view)
            let fallback: UltraView? = view == .separate ? nil : .main
            XCTAssertEqual(UltraAttempt.local.resolvedView(view, main: true, cluster: false, hasLayout: false), fallback)
            XCTAssertEqual(UltraAttempt.managed.resolvedView(view, main: true, cluster: false, hasLayout: true), fallback)
        }
        XCTAssertEqual(UltraAttempt.local.resolvedView(.pair, main: false, cluster: true, hasLayout: true), .cluster)
        XCTAssertTrue(UltraProfile.panels([], center: "A", cluster: "B", attempt: .local).isEmpty)
    }

    private var consoleProfile: UltraConsoleProfile {
        .init(id: "primary", name: "Wallpaper", palette: "blue", palettes: ["blue", "green"], requiresDark: false)
    }

    func testManagedCenterRequestsItsOwnLayoutAndConfirmsAtVideoPTS() throws {
        let color = UltraLayout.Palette(id: "custom", light: "", dark: "")
        let cluster = UltraLayout(id: "ring", name: "Cobranded", active: ["zone": "map"], palettes: [color])
        let choice = UltraSelection(layout: cluster, palette: color, dark: false)
        var center = UltraSync(console: consoleProfile, selection: choice)
        let display = "Center_Display"
        func plist(_ fields: Fields) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        }
        func unpack(_ value: Any?) throws -> Fields {
            let bytes = try XCTUnwrap(value as? Data)
            return try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? Fields)
        }
        func command(_ frame: Data) throws -> Fields {
            let packet = try UltraPack.decode(frame)
            XCTAssertEqual(packet["displayUUID"] as? String, display)
            let body = try unpack(packet["data"])
            return try unpack(body["data"])
        }
        _ = try center.begin(display: display)
        let ack = try plist(["type": 1, "ssn": 1, "psn": 1, "version": 2])
        let replies = try center.receive(panel: ["displayUUID": display, "data": ack])
        XCTAssertEqual(replies.count, 3)
        guard replies.count == 3 else { return }
        let request = try command(replies[1])
        XCTAssertEqual(request["type"] as? Int, 5)
        var fields = try XCTUnwrap(request["data"] as? Fields)
        XCTAssertEqual(fields["layoutID"] as? String, "primary")
        XCTAssertEqual(fields["paletteID"] as? String, "blue")
        XCTAssertEqual((fields["activeComponents"] as? Fields)?.count, 0)
        let allow = try command(replies[2])
        XCTAssertEqual(allow["type"] as? Int, 17)
        XCTAssertEqual((allow["data"] as? Fields)?["allow"] as? Bool, true)
        XCTAssertEqual(center.console?.confirmed, false)
        XCTAssertTrue(try center.receive(panel: ["displayUUID": display, "data": ack]).isEmpty)

        fields["pts"] = 8.5
        let completion = try plist(["type": 6, "data": fields])
        let payload = try plist(["type": 2, "ssn": 1, "psn": 2, "data": completion])
        XCTAssertEqual(try center.receive(panel: ["displayUUID": display, "data": payload]).count, 1)
        center.consoleFrame(8.3)
        XCTAssertEqual(center.console?.confirmed, false)
        center.consoleFrame(8.48)
        XCTAssertEqual(center.console?.confirmed, true)
        XCTAssertEqual(center.selected, choice)
        let focus = try center.refreshConsole(display: display, layout: false)
        let transfer = try command(XCTUnwrap(focus.first))
        XCTAssertEqual(transfer["type"] as? Int, 7)
        let token = try XCTUnwrap(center.console?.token)
        XCTAssertEqual((transfer["data"] as? Fields)?["tokenID"] as? Int, token)
        XCTAssertTrue(try center.refreshConsole(display: display, layout: false).isEmpty)
        _ = try center.begin(display: display)
        XCTAssertEqual(center.console?.confirmed, false)
        XCTAssertNotEqual(center.console?.token, token)
        XCTAssertFalse(center.ready)
    }

    func testConsoleRejectsStaleFocusAndOrdersTransitions() {
        var console = UltraConsole(profile: consoleProfile, dark: false)
        let token = console.token
        XCTAssertTrue(console.receive(8, ["tokenID": token + 1]).isEmpty)
        XCTAssertTrue(console.ownsFocus)
        XCTAssertEqual(console.receive(8, ["tokenID": token]).first?.type, 7)
        XCTAssertFalse(console.ownsFocus)
        _ = console.receive(7, ["tokenID": token])
        XCTAssertTrue(console.ownsFocus)
        _ = console.receive(9, ["isTransitioning": true])
        _ = console.receive(3, ["layoutID": "primary", "paletteID": "green"])
        _ = console.receive(2, ["pts": 10.0, "regions": ["home"]])
        _ = console.receive(2, ["pts": 9.0, "regions": ["bad"]])
        _ = console.receive(6, ["layoutID": "ring"])
        _ = console.receive(6, ["layoutID": "primary", "pts": 10.1])
        console.frame(9.8)
        XCTAssertTrue(console.transitioning)
        XCTAssertEqual(console.regions, 0)
        console.frame(10)
        XCTAssertEqual(console.regions, 1)
        XCTAssertFalse(console.confirmed)
        console.frame(10.1)
        XCTAssertTrue(console.confirmed)
        XCTAssertEqual(console.rejected, 3)
        XCTAssertEqual(console.palette, "green")
        _ = console.receive(19, ["preference": 2])
        XCTAssertTrue(console.dark)
        _ = console.receive(19, ["preference": 0])
        XCTAssertFalse(console.dark)
    }

    func testPinnedDownloadsAndOlderCenterCache() throws {
        XCTAssertEqual(Set(UltraTheme.assets.map(\.sha256)).count, 5)
        for asset in UltraTheme.assets {
            XCTAssertEqual(asset.url.host, "updates.cdn-apple.com")
            XCTAssertEqual(asset.url.scheme, "https")
            XCTAssertEqual(asset.sha256.count, 64)
            XCTAssertTrue((1...60_000_000).contains(asset.bytes))
            var old = UltraTheme(identifier: asset.identifier, version: asset.version,
                                 minimumSDKVersion: "19.0", cluster: "Cluster_Display",
                                 center: "Center_Display", layouts: [], ring: Data())
            XCTAssertNil(old.consoleProfile)
            old.archiveID = asset.sha256
            XCTAssertTrue(old.requiresDarkCluster)
            XCTAssertEqual(old.consoleProfile?.requiresDark, false)
            XCTAssertEqual(old.consoleProfile?.name, "Wallpaper")
            XCTAssertEqual(old.consoleProfile?.palette, "blue")
        }
        var sample = UltraCenterSample()
        XCTAssertFalse(sample.blank)
        sample.add(255)
        sample.add(252)
        XCTAssertTrue(sample.blank)
        sample.add(70)
        XCTAssertFalse(sample.blank)
    }

    func testActiveUiSyncResetAndLateReplies() throws {
        let color = UltraLayout.Palette(id: "green", light: "", dark: "")
        let layout = UltraLayout(id: "ring", name: "DigiRing", active: [:], palettes: [color])
        let choice = UltraSelection(layout: layout, palette: color, dark: false)
        var a = UltraSync(layouts: [], selection: choice, drivesCluster: false)
        var b = UltraSync(layouts: [layout], selection: choice)
        let request = try UltraPack.decode(a.begin(display: "Center_Display"))
        XCTAssertEqual(request["displayUUID"] as? String, "Center_Display")
        XCTAssertNil(try a.bootstrapCluster(display: "Center_Display", attempt: 1))
        let first = try XCTUnwrap(b.bootstrapCluster(display: "Cluster_Display", attempt: 1))
        let second = try XCTUnwrap(b.bootstrapCluster(display: "Cluster_Display", attempt: 2))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try b.bootstrapCluster(display: "Cluster_Display", attempt: 3), second)
        XCTAssertEqual(b.sessionNumber, 2)
        XCTAssertNil(try b.bootstrapCluster(display: "Cluster_Display", attempt: 5))
        XCTAssertEqual(b.pendingClusterHandshake, second)
        XCTAssertNil(a.pendingClusterHandshake)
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
        XCTAssertNil(try b.bootstrapCluster(display: "Cluster_Display", attempt: 4))
        XCTAssertNil(b.pendingClusterHandshake)
        XCTAssertEqual(try b.receive(panel: message("Cluster_Display", 2, kind: 2, psn: 5)).count, 1)
        XCTAssertFalse(b.ready)
        var transport = UltraFrames()
        var frame = UltraFrames.pack(Data([1]))
        XCTAssertFalse(try XCTUnwrap(transport.receive(frame).first).isUICommand)
        frame.replaceSubrange(16..<20, with: "comm".utf8)
        XCTAssertTrue(try XCTUnwrap(transport.receive(frame).first).isUICommand)
        frame.replaceSubrange(4..<8, with: "sync".utf8)
        let acknowledged = try XCTUnwrap(transport.receive(frame).first)
        XCTAssertTrue(acknowledged.isUICommand)
        XCTAssertNotNil(acknowledged.receipt)
        frame[31] = 1
        XCTAssertFalse(try XCTUnwrap(transport.receive(frame).first).isUICommand)
    }

    func testManagedPeerResetPreservesSessionAndRetries() throws {
        let palette = UltraLayout.Palette(id: "blue", light: "", dark: "")
        let layout = UltraLayout(id: "ring", name: "SingleDigiRing", active: [:], palettes: [palette],
                                 zones: ["DCA_Map": CGRect(x: 1290, y: 30, width: 600, height: 600)])
        XCTAssertFalse(layout.mapRect.intersects(layout.dial(left: false)))
        XCTAssertEqual(layout.dial(left: true).midX, 960)
        let choice = UltraSelection(layout: layout, palette: palette, dark: false)
        let display = "Cluster_Display"
        func message(_ kind: Int, _ session: Int, _ sequence: Int) throws -> UltraPack.Map {
            let head = ["type": kind, "ssn": session, "psn": sequence, "version": 2]
            let data = try PropertyListSerialization.data(fromPropertyList: head, format: .binary, options: 0)
            return ["displayUUID": display, "data": data]
        }
        for session in [1, 9] {
            var sync = UltraSync(layouts: [layout], selection: choice, acceptPeerReset: true)
            _ = try sync.begin(display: display)
            let reset = try message(0, session, 4)
            let answer = try XCTUnwrap(sync.receive(panel: reset).first)
            XCTAssertTrue(sync.clusterTrace?.contains("type=0") == true)
            let body = try XCTUnwrap(UltraPack.decode(answer)["data"] as? Data)
            let header = try XCTUnwrap(PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Int])
            XCTAssertEqual(header["ssn"], session)
            XCTAssertEqual(header["asn"], 4)
            XCTAssertEqual(header["psn"], session == 1 ? 2 : 1)
            XCTAssertEqual(header["type"], 1)
            XCTAssertEqual(try sync.receive(panel: reset), [answer])
            XCTAssertEqual(try sync.begin(display: display), answer)
            XCTAssertEqual(try sync.bootstrapCluster(display: display, attempt: 2), answer)
            XCTAssertEqual(try sync.bootstrapCluster(display: display, attempt: 4), answer)
            XCTAssertEqual(sync.pendingClusterHandshake, answer)
            XCTAssertTrue(try sync.receive(panel: message(1, 3, 5)).isEmpty)
            XCTAssertFalse(sync.ready)
            XCTAssertEqual(try sync.receive(panel: message(1, session, 5)).count, 3)
            XCTAssertTrue(sync.ready)
            XCTAssertFalse(sync.awaitingPeerConfirmation)
        }
    }

    func testLocalMapFillsInsetWithoutStretchingCards() {
        let wide = CGRect(x: 0, y: 0, width: 1920, height: 720)
        let ring = UltraLayout(id: "a", name: "DigiRing", active: [:], palettes: [])
        let single = UltraLayout(id: "b", name: "SingleDigiRing", active: [:], palettes: [])
        let maps = UltraLayout(id: "c", name: "MapsMedia", active: [:], palettes: [])
        XCTAssertEqual(ring.localMapSize, CGSize(width: 800, height: 640))
        XCTAssertEqual(single.localMapSize, CGSize(width: 800, height: 800))
        XCTAssertNil(maps.localMapSize)
        XCTAssertEqual(ring.localMapCrop(wide, mode: .map), CGRect(x: 510, y: 0, width: 900, height: 720))
        XCTAssertEqual(single.localMapCrop(wide, mode: .custom), CGRect(x: 600, y: 0, width: 720, height: 720))
        XCTAssertEqual(maps.localMapCrop(wide, mode: .map), wide)
        XCTAssertEqual(ring.localMapCrop(wide, mode: .combined), wide)
        XCTAssertEqual(ring.localMapCrop(wide, mode: .turn), wide)
        XCTAssertEqual(ring.localMapCrop(ring.mapRect, mode: .map), ring.mapRect)
    }

    func testManagedFallbackWaitsForVideoAndYieldsToSync() {
        var state = UltraManagedFallback()
        func active(_ t: Double, _ eligible: Bool, _ ready: Bool, _ main: Bool, _ cluster: Bool) -> Bool {
            state.active(at: t, eligible: eligible, synchronized: ready, main: main, cluster: cluster)
        }
        XCTAssertFalse(active(0, true, false, false, false))
        XCTAssertFalse(active(2, true, false, true, true))
        XCTAssertFalse(active(3, true, false, true, true))
        XCTAssertTrue(active(3.5, true, false, true, true))
        XCTAssertFalse(active(4, true, true, true, true))
        XCTAssertFalse(active(5, true, true, true, false))
        XCTAssertTrue(active(7, true, true, true, false))
        XCTAssertFalse(active(8, false, false, true, true))
        XCTAssertFalse(active(9, true, false, false, true))
        XCTAssertTrue(active(11, true, false, false, true))
        XCTAssertFalse(active(12, true, false, false, false))
    }

    func testSeparateKeepsPhoneInteractiveWithoutMirroringToCluster() {
        let mode = UltraView.separate
        XCTAssertNil(mode.resolved(main: true, cluster: false))
        XCTAssertEqual(mode.resolved(main: false, cluster: true), .separate)
        XCTAssertEqual(mode.resolved(main: true, cluster: true), .separate)
        let phone = mode.touchTarget(local: true)
        XCTAssertEqual(phone.mainX(0.1, browserCanvas: true), 0.1)
        XCTAssertEqual(phone.mainY(0.2), 0.2)
        let vehicle = mode.touchTarget(local: false)
        XCTAssertNil(vehicle.mainX(0.5, browserCanvas: false))
        XCTAssertNil(vehicle.mainY(0.8))
        XCTAssertEqual(UltraView.pair.touchTarget(local: true), .pair)
    }

    func testProjectionFallbackAndTouchRouting() {
        for mode in UltraView.allCases {
            XCTAssertNil(mode.resolved(main: false, cluster: false))
            XCTAssertEqual(mode.resolved(main: true, cluster: false), mode == .separate ? nil : .main)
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

    func testClusterRequestsOnlyRemoteMapAndRetriesUntilAcknowledged() throws {
        let zone = "D6E7BC4C-744C-5944-BA96-8F578A31ED6D"
        let palette = UltraLayout.Palette(id: "custom", light: "", dark: "")
        let legacy = UltraLayout(id: "demo", name: "Cobranded",
                                 active: [zone: "map", "local": "speed"], palettes: [palette])
        XCTAssertEqual(legacy.remoteComponents, [zone: "map"])
        let display = "Cluster_Display"
        var sync = UltraSync(layouts: [legacy], selection: .init(layout: legacy, palette: palette, dark: false),
                             acceptPeerReset: true, requiresDark: true)
        func message(_ fields: Fields) throws -> UltraPack.Map {
            let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
            return ["displayUUID": display, "data": data]
        }
        func parse(_ data: Data?) throws -> Fields {
            let bytes = try XCTUnwrap(data)
            return try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? Fields)
        }
        let reset = try sync.begin(display: display)
        XCTAssertEqual(try sync.retryClusterReset(display: display, renew: false), reset)
        let start = try sync.receive(panel: message(["type": 1, "ssn": 1, "psn": 1, "version": 2]))
        XCTAssertEqual(start.count, 4)
        let head = try parse(UltraPack.decode(start[1])["data"] as? Data)
        let request = try parse(head["data"] as? Data)
        XCTAssertEqual(request["type"] as? Int, 5)
        let layout = try XCTUnwrap(request["data"] as? Fields)
        XCTAssertEqual(layout["activeComponents"] as? [String:String], [zone:"map"])
        XCTAssertEqual(layout["appearanceMode"] as? Int, 1)
        let token = sync.mapRequestID
        XCTAssertEqual(sync.retryMapIfNeeded(token), start[1])
        XCTAssertNil(sync.retryMapIfNeeded(token))
        let complete = try PropertyListSerialization.data(fromPropertyList: ["type": 6, "data": layout] as Fields,
                                                          format: .binary, options: 0)
        _ = try sync.receive(panel: message(["type": 2, "psn": 2, "ssn": 1, "data": complete]))
        XCTAssertTrue(sync.mapConfirmed)
        _ = try sync.begin(display: display)
        XCTAssertFalse(sync.mapConfirmed)
        XCTAssertNil(sync.retryMapIfNeeded(token))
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
