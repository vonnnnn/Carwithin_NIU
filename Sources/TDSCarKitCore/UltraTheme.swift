import Foundation
import CoreGraphics
import Compression
import CryptoKit

import UltraLuau

/// Source-only interpreter for fixed, digest-verified CarDDP data modules.
/// Run on the import worker. Persist values and images, never VM state or code.
final class UltraModule {
    private let handle: OpaquePointer
    init?(_ source: Data) {
        guard let vm = source.withUnsafeBytes({ bytes in
            cw_theme_load(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }) else { return nil }
        handle = vm
    }
    deinit { cw_theme_close(handle) }

    func text(_ path: String) -> String? {
        guard let result = cw_theme_text(handle, path) else { return nil }
        return String(validatingUTF8: result)
    }

    func number(_ path: String) -> Double? {
        var value = 0.0
        guard cw_theme_number(handle, path, &value) == 1, value.isFinite else { return nil }
        return value
    }

    func frame(_ path: String) -> CGRect? {
        guard let x = number(path + "/#1/#1"), let y = number(path + "/#1/#2"),
              let width = number(path + "/#2/#1"), let height = number(path + "/#2/#2"),
              x >= 0, y >= 0, width > 0, height > 0, x + width <= 4096, y + height <= 4096 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

/// Pinned CarDDP archives only. No archive paths are extracted to disk.
struct UltraTheme: Codable, Sendable {
    let identifier: String
    let version: UInt32
    let minimumSDKVersion: String
    let cluster: String
    let center: String
    let layouts: [UltraLayout]
    let ring: Data
    struct Digits: Codable, Sendable {
        let atlas: Data
        let boxes: [String: CGRect]
        let advances: [String: Double]
    }
    var digits: Digits? = nil
    var modules: Int? = nil
    // Older imports have only the static layout, colors and glyphs.
    var archiveID: String? = nil
    var console: UltraConsoleProfile? = nil
    var clusterDarkRequired: Bool? = nil
    var requiresDarkCluster: Bool {
        // Older verified imports omit this flag. All five pinned clusters require it.
        clusterDarkRequired ?? (archiveID.map { Self.allowed.contains($0) } ?? false)
    }

    var consoleProfile: UltraConsoleProfile? {
        if let console { return console }
        // Pre-migration imports store the verified archive digest but no
        // center metadata. All five pinned packages share this exact profile.
        guard center == "Center_Display", let archiveID, Self.allowed.contains(archiveID) else { return nil }
        return .init(id: "9E19BC4E-5251-5821-A0BA-26479A79F722", name: "Wallpaper",
                     palette: "blue", palettes: ["blue"], requiresDark: false)
    }

    private static func archiveURL(_ id: String) throws -> URL {
        guard allowed.contains(id) else { throw ImportError.unsupported }
        let fm = FileManager.default
        var dir = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                             appropriateFor: nil, create: true).appendingPathComponent("UltraScenes", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        return dir.appendingPathComponent(id + ".zip")
    }

    static func removeArchive(_ id: String?) throws {
        guard let id else { return }
        let url = try archiveURL(id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    func openScene(_ choice: UltraSelection, speedScale: UltraSpeedScale = .original) throws -> UltraScene {
        guard let archiveID, let layout = layouts.first(where: { $0.id == choice.layout.id }),
              layout.palettes.contains(where: { $0.id == choice.palette.id }) else { throw ImportError.unsupported }
        let url = try Self.archiveURL(archiveID)
        let length = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (1...60_000_000).contains(length) else { throw ImportError.tooLarge }
        let data = try Data(contentsOf: url)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == archiveID
        else { throw ImportError.unsupported }
        let inner = try ThemeZip(data: data).member("AssetData/CarPlayAccessory.assets.zip")
        let scene = try UltraScene()
        try ThemeZip(data: inner).visit { name, bytes in
            try scene.add(name, bytes)
        }
        try scene.start(display: cluster, selection: choice, speedScale: speedScale)
        return scene
    }

    struct Asset: Identifiable, Sendable {
        let identifier: String
        let version: UInt32
        let bytes: Int
        let sha256: String
        let url: URL
        var id: String { sha256 }

        // A size match is only a hint for the picker. Recheck the pinned digest
        // and metadata before every activation, including offline switches.
        var isSaved: Bool {
            guard let file = try? UltraTheme.archiveURL(id),
                  let info = try? file.resourceValues(forKeys: [.fileSizeKey]) else { return false }
            return info.fileSize == bytes
        }

        func download() async throws -> UltraTheme {
            try Task.checkCancellation()
            if isSaved {
                let file = try UltraTheme.archiveURL(id)
                do { return try UltraTheme.read(file, expected: self) }
                catch let error as ImportError where error == .unsupported || error == .notArchive {
                    // Replace damaged data only after the new copy passes validation.
                }
            }
            try Task.checkCancellation()
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 45
            configuration.timeoutIntervalForResource = 600
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            let (file, response) = try await session.download(for: request, delegate: AssetTransfer(limit: bytes))
            defer { try? FileManager.default.removeItem(at: file) }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url == url else { throw URLError(.badServerResponse) }
            guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == bytes
            else { throw ImportError.unsupported }
            return try UltraTheme.read(file, expected: self)
        }
    }

    private final class AssetTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let limit: Int
        init(limit: Int) { self.limit = limit }
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            if totalBytesWritten > Int64(limit) { downloadTask.cancel() }
        }
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {}
    }

    // Apple MobileAsset CarDDPAssets. Only explicitly selected, pinned ZIPs
    // are downloaded. No device identity, account or vehicle data is sent.
    static let assets = [
        Asset(identifier: "44C9FA31EC", version: 985, bytes: 50870863,
              sha256: "3b3e9bd67245c48a05f280adbd70851e9ef5ef5bfdb78c7e3b15e3df0cffe78f",
              url: URL(string: "https://updates.cdn-apple.com/MobileAssets2026/mobileassets/142-80075/E2CE6966-E7DD-4A7F-BCF8-6E79A0F7C961/com_apple_MobileAsset_CarDDPAssets/f4fc62e99c26e2f6d77fcb95d5020a369d863bcb.zip")!),
        Asset(identifier: "44C9FA31EC", version: 986, bytes: 55326685,
              sha256: "88c71460b95efae30076f7df10a1d822c0c9afd18a2ce565d2906e2b7b460168",
              url: URL(string: "https://updates.cdn-apple.com/MobileAssets2026/mobileassets/142-80075/E2CE6966-E7DD-4A7F-BCF8-6E79A0F7C961/com_apple_MobileAsset_CarDDPAssets/815205c945181c7a51af2b60126561bdf0ce8b7b.zip")!),
        Asset(identifier: "44C9FA31EC-Single", version: 547, bytes: 46351909,
              sha256: "04818644c0c36a0d38d995f7d1a6d75ed979ce06f6dddd27ebe48c4b3f59ba76",
              url: URL(string: "https://updates.cdn-apple.com/MobileAssets2026/mobileassets/142-80075/E2CE6966-E7DD-4A7F-BCF8-6E79A0F7C961/com_apple_MobileAsset_CarDDPAssets/5326cd56baa97a5c01bddd3c478988985f33cf3a.zip")!),
        Asset(identifier: "44C9FA31ECCN", version: 985, bytes: 50870841,
              sha256: "1a8cde71883f0f0ec16d9acbff970597d286d698d6cb6dddd90329efb62891ad",
              url: URL(string: "https://updates.cdn-apple.com/MobileAssets2026/mobileassets/142-80075/E2CE6966-E7DD-4A7F-BCF8-6E79A0F7C961/com_apple_MobileAsset_CarDDPAssets/9c21446508c54a40d0ad79ee843ee132cd3c07a8.zip")!),
        Asset(identifier: "44C9FA31ECCN-Single", version: 547, bytes: 46348453,
              sha256: "a2f48ecc5281c264b0a5557e78d485f417cb82cbceccf4fb9da0a1026328fa15",
              url: URL(string: "https://updates.cdn-apple.com/MobileAssets2026/mobileassets/142-80075/E2CE6966-E7DD-4A7F-BCF8-6E79A0F7C961/com_apple_MobileAsset_CarDDPAssets/6a85ea2ec4ea353c8cd5d61ed319283e503789fa.zip")!)
    ]
    private static let allowed = Set(assets.map(\.sha256))

    private struct Package: Decodable {
        struct Display: Decodable {
            struct Layout: Decodable {
                struct Zone: Decodable {
                    struct Component: Decodable { let id, name: String }
                    let id: String
                    let components: [Component]
                    let frame: [[Double]]
                }
                let id, displayName, layoutStyleID: String
                let layoutType: String?
                let zones: [Zone]
            }
            let id, type: String
            let layouts: [Layout]?
            let requiresDarkAppearance: Bool?
        }
        let identifier, minimumSDKVersion: String
        let version: UInt32
        let displays: [Display]
    }

    enum ImportError: Error, Equatable {
        case unreadable, notArchive, tooLarge, unsupported, malformed
    }

    // File providers can supply short reads. Bound the entire stream, then
    // verify the exact original bytes before exposing anything to the parser.
    static func read(_ url: URL, expected: Asset? = nil) throws -> UltraTheme {
        guard url.isFileURL else { throw ImportError.unreadable }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let limit = 60_000_000
        var data = Data()
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            while let chunk = try file.read(upToCount: min(1_048_576, limit + 1 - data.count)),
                  !chunk.isEmpty {
                guard chunk.count <= limit - data.count else { throw ImportError.tooLarge }
                data.append(chunk)
                if data.count >= 4 && !data.starts(with: [0x50, 0x4b, 3, 4]) { throw ImportError.notArchive }
            }
        } catch let error as ImportError { throw error }
        catch { throw ImportError.unreadable }
        guard data.count >= 4 else { throw ImportError.notArchive }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard allowed.contains(hash), expected == nil || expected?.sha256 == hash else { throw ImportError.unsupported }
        do {
            var theme = try parseVerified(data)
            if let expected {
                guard theme.identifier == expected.identifier, theme.version == expected.version
                else { throw ImportError.unsupported }
                try Task.checkCancellation()
            }
            let destination = try archiveURL(hash)
            if url.standardizedFileURL != destination.standardizedFileURL {
                try data.write(to: destination, options: .atomic)
            }
            theme.archiveID = hash
            return theme
        }
        catch let error as ImportError { throw error }
        catch is CancellationError { throw CancellationError() }
        catch { throw ImportError.malformed }
    }

    private static func parseVerified(_ data: Data) throws -> UltraTheme {
        let zip = ThemeZip(data: data)
        let folder = "AssetData/CarPlayPhone.assets/"
        let pkg = try JSONDecoder().decode(Package.self, from: zip.member(folder + "package.json"))
        guard let cluster = pkg.displays.first(where: { $0.type == "cluster" }),
              let center = pkg.displays.first(where: { $0.type == "centerConsole" }),
              let theme = try JSONSerialization.jsonObject(with: zip.member(folder + "theme.json")) as? [String: Any],
              let palettes = theme["palettes"] as? [String: [String: Any]],
              let styles = theme["layoutStyles"] as? [String: [String: Any]],
              let defaults = theme["defaultPaletteIDs"] as? [String: String]
        else { throw ProtocolError.malformed("CarDDP displays") }
        let inner = try ThemeZip(data: zip.member("AssetData/CarPlayAccessory.assets.zip"))
        let font = "r/Cluster_Display/Fonts/Stable-SoftNumeric-Medium-200/"
        func module(_ path: String) -> UltraModule? {
            guard let source = try? inner.member(path) else { return nil }
            return UltraModule(source)
        }
        let script = module("r/ThemeData.lua")
        let package = module("r/PackageData.lua")
        let typography = module(font + "LayoutData.lua")
        let index = package?.text("displays/#1/id") == cluster.id ? 1 : 2
        let layouts = (cluster.layouts ?? []).enumerated().compactMap { offset, item -> UltraLayout? in
            let base = "displays/#" + String(index) + "/layouts/#" + String(offset + 1)
            let matches = package?.text(base + "/id") == item.id
            guard let style = styles[item.layoutStyleID] else { return nil }
            let colors = style.keys.sorted().compactMap { id -> UltraLayout.Palette? in
                guard let palette = palettes[id] else { return nil }
                let accent = palette["accentColor"] as? [String: String]
                let root = "palettes/" + id + "/"
                var fills = [String: String]()
                for key in ["radial.platter", "radial.largeText", "radial.primaryActive", "modular.largeText", "mapsMedia.primaryActive"] {
                    for mode in ["lightMode", "darkMode"] {
                        let path = root + "colors/" + key + "/dynamic/value/" + mode + "/stops/0.0"
                        fills[key + "." + mode] = script?.text(path)
                    }
                }
                // Keep the factory's constant colors as well as appearance
                // variants for a right dial drawn without a running scene.
                for key in ["radial.primaryRedlineTicks", "radial.secondaryRedlineTicks",
                            "partner.cobranded.innerRingActive", "partner.cobranded.decorativeRing"] {
                    fills[key] = script?.text(root + "colors/" + key + "/single/value/stops/0.0")
                }
                return .init(id: id, light: script?.text(root + "accentColor/lightMode") ?? accent?["lightMode"] ?? "#009b88ff",
                             dark: script?.text(root + "accentColor/darkMode") ?? accent?["darkMode"] ?? "#54eedaff",
                             fills: fills.isEmpty ? nil : fills)
            }
            guard let first = colors.first(where: { $0.id == defaults[item.layoutStyleID] }) ?? colors.first else { return nil }
            var active = [String: String]()
            var zones = [String: CGRect]()
            for (i, zone) in item.zones.enumerated() {
                let options = zone.components.filter { !$0.name.contains("ADAS") }
                if let component = options.first(where: { $0.name == "DCA_Map" }) ?? options.first {
                    // Only the phone's navigation surface participates in uiSync.
                    // Keep every local instrument frame for rendering.
                    if component.name == "DCA_Map" { active[zone.id] = component.id }
                    let root = base + "/zones/#" + String(i + 1)
                    var frame = UltraLayout.zone(zone.frame)
                    if matches, package?.text(root + "/id") == zone.id,
                       let box = package?.frame(root + "/frame"), box.maxX <= 1920, box.maxY <= 720 { frame = box }
                    zones[component.name] = frame
                }
            }
            return UltraLayout(id: item.id, name: item.displayName, active: active,
                               palettes: [first] + colors.filter { $0.id != first.id }, zones: zones)
        }
        guard !layouts.isEmpty else { throw ProtocolError.malformed("CarDDP layouts") }
        var digits: Digits?
        if let typography, let atlas = try? inner.member(font + "Stable-SoftNumeric-Medium-200.png") {
            var boxes = [String: CGRect](), advances = [String: Double]()
            for digit in 0...9 {
                let key = String(digit), root = "characters/" + String(digit)
                guard let box = typography.frame(root + "/textureBoundingBox"),
                      let advance = typography.number(root + "/advance/#1"), (1...300).contains(advance) else { continue }
                boxes[key] = box
                advances[key] = advance
            }
            if boxes.count == 10 { digits = Digits(atlas: atlas, boxes: boxes, advances: advances) }
        }
        var console: UltraConsoleProfile?
        if let item = center.layouts?.first(where: { $0.layoutType == "primary" }),
           let palette = defaults[item.layoutStyleID], let choices = styles[item.layoutStyleID],
           choices[palette] != nil {
            console = .init(id: item.id, name: item.displayName, palette: palette,
                            palettes: choices.keys.sorted(), requiresDark: center.requiresDarkAppearance == true)
        }
        let count = [package, script, typography].compactMap { $0 }.count
        let ring = try inner.member("r/Cluster_Display/Images/decorative_speedometer.png")
        return UltraTheme(identifier: pkg.identifier, version: pkg.version, minimumSDKVersion: pkg.minimumSDKVersion,
                          cluster: cluster.id, center: center.id, layouts: layouts, ring: ring, digits: digits, modules: count, console: console,
                          clusterDarkRequired: cluster.requiresDarkAppearance)
    }
}

/// Read a single named entry using the central directory (including archives
/// with data descriptors). Only called after checking the full archive digest.
private struct ThemeZip {
    let data: Data
    func member(_ path: String) throws -> Data {
        var result: Data?
        try visit(path: path) { _, bytes in result = bytes }
        guard let result else { throw ProtocolError.malformed("CarDDP member") }
        return result
    }

    // Walk once for the full scene, never extract paths to the filesystem.
    func visit(path: String? = nil, _ body: (String, Data) throws -> Void) throws {
        let invalid = ProtocolError.malformed("CarDDP ZIP")
        func int(_ offset: Int, _ count: Int = 4) throws -> Int {
            guard offset >= 0, offset + count <= data.count else { throw invalid }
            return data[offset..<offset+count].reversed().reduce(0) { ($0 << 8) | Int($1) }
        }
        guard let end = data.range(of: Data([80, 75, 5, 6]), options: .backwards)?.lowerBound else { throw invalid }
        var record = try int(end + 16)
        let entries = try int(end + 10, 2)
        for _ in 0..<entries {
            guard try int(record) == 0x02014b50 else { throw invalid }
            let name = record + 46, last = try name + int(record+28, 2)
            guard last <= data.count else { throw invalid }
            let key = String(decoding: data[name..<last], as: UTF8.self)
            if path.map({ $0 == key }) ?? (key.hasSuffix(".lua") || key.hasSuffix(".png")) {
                let local = try int(record+42), size = try int(record+24), compressed = try int(record+20)
                let offset = try local + 30 + int(local+26, 2) + int(local+28, 2)
                guard try int(local) == 0x04034b50, offset + compressed <= data.count,
                      (1...48_000_000).contains(size), compressed > 0 else { throw invalid }
                let method = try int(record+10, 2)
                if method == 0 && compressed == size {
                    try body(key, Data(data[offset..<offset+size]))
                } else {
                    guard method == 8 else { throw invalid }
                    var output = Data(count: size)
                    let written = output.withUnsafeMutableBytes { dest in
                        data.withUnsafeBytes { source in
                            compression_decode_buffer(dest.bindMemory(to: UInt8.self).baseAddress!, size,
                                source.bindMemory(to: UInt8.self).baseAddress! + offset, compressed, nil, COMPRESSION_ZLIB)
                        }
                    }
                    guard written == size else { throw invalid }
                    try body(key, output)
                }
                if path != nil { return }
            }
            record = try last + int(record+30, 2) + int(record+32, 2)
        }
    }
}

/// Single-owner VM. Runtime failures never propagate onto the projection queue.
final class UltraScene {
    private let vm: OpaquePointer
    enum Failure: Error { case resources, startup, tick, paint }
    init() throws {
        guard let ptr = cw_scene_create() else { throw Failure.resources }
        vm = ptr
    }
    deinit { cw_scene_free(vm) }

    func add(_ path: String, _ data: Data) throws {
        let ok = data.withUnsafeBytes { bytes in
            cw_scene_add(vm, path, bytes.bindMemory(to: UInt8.self).baseAddress, data.count)
        }
        guard ok == 1 else { throw Failure.resources }
    }
    func start(display: String, selection: UltraSelection, speedScale: UltraSpeedScale = .original) throws {
        guard cw_scene_start_scaled(vm, display, selection.layout.id.uppercased(), selection.palette.id,
                                  selection.dark ? 1 : 0, Int32(speedScale.rawValue), Int32(speedScale.mph)) == 1
        else { throw Failure.startup }
    }
    func tick(_ time: Double, _ values: UltraReadings, dial: UltraRightInstrument? = nil,
              options: UltraDisplayOptions = .init()) throws -> Int {
        let n = cw_scene_tick_instruments(vm, time, Double(values.kmh ?? -1), Double(values.charge ?? -1),
                                   dial?.maximum ?? 0, dial?.trackFraction ?? 0, dial?.bandFraction ?? -1,
                                   Double(values.range ?? -1), values.temperature(options.temperature) ?? -273.15,
                                   values.outside(options.ambient) ?? -273.15)
        guard n >= 0 else { throw Failure.tick }
        return Int(n)
    }
    func draw(in context: CGContext) throws {
        guard cw_scene_draw(vm, Unmanaged.passUnretained(context).toOpaque()) > 0 else { throw Failure.paint }
    }
}
