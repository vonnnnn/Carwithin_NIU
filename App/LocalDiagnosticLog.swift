import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Darwin)
import Darwin
#endif

/// Device identification included in standard and full diagnostic log exports.
enum DiagnosticDeviceInfo {
    static var lines: [String] {
        #if canImport(UIKit)
        var system = utsname()
        _ = uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        let identifier = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine
        let device = UIDevice.current
        let model = device.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelText: String
        if !identifier.isEmpty, !model.isEmpty, identifier != model {
            modelText = "\(identifier)（\(model)）"
        } else if !identifier.isEmpty {
            modelText = identifier
        } else {
            modelText = model.isEmpty ? "未知" : model
        }
        let systemName = device.systemName.isEmpty ? "iOS" : device.systemName
        let systemVersion = device.systemVersion.isEmpty ? "未知" : device.systemVersion
        return [
            CWL("设备型号：{1}", [modelText]),
            CWL("系统：{1}", [systemName]),
            CWL("系统版本：{1}", [systemVersion])
        ]
        #else
        return [
            CWL("设备型号：{1}", ["未知"]),
            CWL("系统：{1}", ["未知"]),
            CWL("系统版本：{1}", ["未知"])
        ]
        #endif
    }

    static var header: String { lines.joined(separator: "\n") }
}

/// Bounded in-memory raw Bluetooth/network trace for the explicit full-log export.
/// Entries are converted to HEX only on export; sensitive payloads are intentionally not redacted.
final class RawPacketTrace: @unchecked Sendable {
    static let shared = RawPacketTrace()

    private struct Entry {
        let date: Date
        let transport: String
        let tx: Bool
        let data: Data
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var retainedBytes = 0
    private var dropped = 0
    private let maxBytes = 4 * 1024 * 1024
    private let maxEntries = 32_768

    func recordBLE(tx: Bool, data: Data) {
        record(transport: "蓝牙", tx: tx, data: data)
    }

    func recordNetwork(tx: Bool, data: Data) {
        record(transport: "网络", tx: tx, data: data)
    }

    private func record(transport: String, tx: Bool, data: Data) {
        guard !data.isEmpty else { return }
        let copy = Data(data)
        lock.lock()
        entries.append(Entry(date: Date(), transport: transport, tx: tx, data: copy))
        retainedBytes += copy.count
        while entries.count > maxEntries || retainedBytes > maxBytes {
            let removed = entries.removeFirst()
            retainedBytes -= removed.data.count
            dropped += 1
        }
        lock.unlock()
    }

    func clear() {
        lock.lock()
        entries.removeAll(keepingCapacity: false)
        retainedBytes = 0
        dropped = 0
        lock.unlock()
    }

    func export(now: Date = Date()) -> String {
        lock.lock()
        let snapshot = entries
        let droppedCount = dropped
        lock.unlock()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let nowFormatter = DateFormatter()
        nowFormatter.locale = Locale(identifier: "en_US_POSIX")
        nowFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let digits = Array("0123456789ABCDEF")
        var out = "===== 完整蓝牙与网络收发日志 =====\n"
        out += DiagnosticDeviceInfo.lines.joined(separator: "\n") + "\n"
        out += "导出时间：\(nowFormatter.string(from: now))\n"
        out += "说明：按记录顺序保存原始收发字节（HEX）。最多保留最近 \(maxBytes / 1024 / 1024) MB 或 \(maxEntries) 条，超出后丢弃最早记录；本次丢弃 \(droppedCount) 条。\n"
        out += "注意：原始收发数据可能包含账号、密码、令牌、热点名称、设备地址等敏感信息，请仅在私密环境查看和分享。\n"
        guard !snapshot.isEmpty else { return out + "（暂无蓝牙或网络收发记录）\n" }
        out += "----\n"
        out.reserveCapacity(out.utf8.count + snapshot.reduce(0) { $0 + $1.data.count * 3 + 48 })
        for entry in snapshot {
            out += formatter.string(from: entry.date)
            out += "  \(entry.transport) \(entry.tx ? "TX" : "RX")  \(entry.data.count)B  "
            for (index, byte) in entry.data.enumerated() {
                if index > 0 { out.append(" ") }
                out.append(digits[Int(byte >> 4)])
                out.append(digits[Int(byte & 0x0F)])
            }
            out.append("\n")
        }
        return out
    }
}

/// App-wide diagnostic log store backed by `Documents/Diagnostics`.
/// Keeps a short rolling log and retains more history in Debug Mode. Excluded from backups.
enum LocalDiagnosticLog {
    private static let store = DiagnosticLogStore(
        directory: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Diagnostics", isDirectory: true),
        keepsBasicLog: true
    )

    static var isDebugModeEnabled: Bool {
        get { store.isDebugModeEnabled }
        set { store.isDebugModeEnabled = newValue }
    }

    static func append(_ line: String, completion: (() -> Void)? = nil) {
        store.append(line, completion: completion)
    }

    static func storageSummary() -> DiagnosticLogStore.StorageSummary {
        store.storageSummary()
    }

    static func listFiles() -> [DiagnosticLogStore.LogFile] {
        store.listFiles()
    }

    static func readPreview(of fileURL: URL, completion: @escaping (DiagnosticLogStore.ContentPreview?) -> Void) {
        store.readPreview(of: fileURL, completion: completion)
    }

    @MainActor static func export(_ completion: @escaping (URL?) -> Void) {
        store.exportForSharing(
            bluetoothLog: NiuBluetoothViewController.sessionLogForExport(),
            header: DiagnosticDeviceInfo.header,
            completion: completion
        )
    }

    @MainActor static func exportFull(_ completion: @escaping (URL?) -> Void) {
        store.exportForSharing(
            bluetoothLog: NiuBluetoothViewController.sessionLogForExport(),
            fullPacketLog: RawPacketTrace.shared.export(),
            fullDiagnostics: true,
            header: DiagnosticDeviceInfo.header,
            completion: completion
        )
    }

    static func exportTransientLines(_ lines: [String], completion: @escaping (URL?) -> Void) {
        store.exportTransientLines(lines, header: DiagnosticDeviceInfo.header, completion: completion)
    }

    static func exportFullTransientLines(_ lines: [String], completion: @escaping (URL?) -> Void) {
        store.exportTransientLines(lines, fullPacketLog: RawPacketTrace.shared.export(),
                                   fullDiagnostics: true,
                                   header: DiagnosticDeviceInfo.header,
                                   completion: completion)
    }

    @MainActor static func clear(_ completion: (() -> Void)? = nil) {
        NiuBluetoothViewController.clearSessionLog()
        RawPacketTrace.shared.clear()
        store.clear(completion: completion)
    }
}
