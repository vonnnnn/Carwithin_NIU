import Foundation
import Darwin

/// Numeric endpoints only. Link-local media is restricted to the same scoped
/// address as the local control listener. Legacy IPv4 keeps its wildcard bind.
struct MediaSocketAddress {
    private var storage = sockaddr_storage()
    var family: Int32 { Int32(storage.ss_family) }

    init(_ host: String, port: UInt16 = 0) throws {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let result else {
            throw POSIXError(.EINVAL)
        }
        defer { freeaddrinfo(result) }
        guard let address = result.pointee.ai_addr, Int(result.pointee.ai_addrlen) <= MemoryLayout<sockaddr_storage>.size,
              result.pointee.ai_family == AF_INET || result.pointee.ai_family == AF_INET6 else {
            throw POSIXError(.EAFNOSUPPORT)
        }
        memcpy(&storage, address, Int(result.pointee.ai_addrlen))
        if family == AF_INET6 {
            let ip = Self.v6(storage)
            guard host == "::1" || (host.hasPrefix("fe80:") && ip.sin6_scope_id != 0) else {
                throw POSIXError(.EINVAL)
            }
        }
    }

    private static func v6(_ value: sockaddr_storage) -> sockaddr_in6 {
        withUnsafePointer(to: value) { $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee } }
    }
    private static func v4(_ value: sockaddr_storage) -> sockaddr_in {
        withUnsafePointer(to: value) { $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee } }
    }

    func matches(_ peer: sockaddr_storage, checkPort: Bool = false) -> Bool {
        guard peer.ss_family == storage.ss_family else { return false }
        if family == AF_INET {
            let a = Self.v4(storage), b = Self.v4(peer)
            return a.sin_addr.s_addr == b.sin_addr.s_addr && (!checkPort || a.sin_port == b.sin_port)
        }
        var a = Self.v6(storage), b = Self.v6(peer)
        return a.sin6_scope_id == b.sin6_scope_id && (!checkPort || a.sin6_port == b.sin6_port)
            && memcmp(&a.sin6_addr, &b.sin6_addr, MemoryLayout<in6_addr>.size) == 0
    }

    func withAddress<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        withUnsafePointer(to: storage) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(storage.ss_len)) }
        }
    }

    func openSocket(_ type: Int32, exact: Bool = false) throws -> (Int32, UInt16) {
        let fd = socket(family, type, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var local = self
        if family == AF_INET {
            withUnsafeMutablePointer(to: &local.storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_port = 0
                    if !exact && $0.pointee.sin_addr.s_addr != UInt32(INADDR_LOOPBACK).bigEndian {
                        $0.pointee.sin_addr.s_addr = 0
                    }
                }
            }
        } else {
            withUnsafeMutablePointer(to: &local.storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_port = 0 }
            }
        }
        guard local.withAddress({ Darwin.bind(fd, $0, $1) }) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        var actual = sockaddr_storage(), size = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        guard named == 0 else { Darwin.close(fd); throw POSIXError(.EIO) }
        let port = family == AF_INET ? Self.v4(actual).sin_port : Self.v6(actual).sin6_port
        return (fd, UInt16(bigEndian: port))
    }

    func localProbe() throws -> (socket: FileHandle, port: UInt16) {
        let (fd, port) = try openSocket(SOCK_STREAM, exact: true)
        guard withAddress({ Darwin.connect(fd, $0, $1) }) == 0 || errno == EINPROGRESS else {
            let code = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), port)
    }
}

/// Queue-confined socket helpers. Ports are bound synchronously before SETUP replies.
final class MediaTCPListener {
    let port: UInt16
    private var source: DispatchSourceRead?
    var onConnection: ((MediaTCPConnection) -> Void)?
    init(queue: DispatchQueue, peerAddress: String) throws {
        let allowed = try MediaSocketAddress(peerAddress)
        let (fd, localPort) = try allowed.openSocket(SOCK_STREAM)
        guard listen(fd, 2) == 0 else { close(fd); throw POSIXError(.EIO) }
        port = localPort
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        self.source = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var remote = sockaddr_storage(); var count = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let client = withUnsafeMutablePointer(to: &remote) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &count) } }
            guard client >= 0 else { return }
            guard allowed.matches(remote), let callback = self.onConnection else { close(client); return }
            callback(MediaTCPConnection(fd: client, queue: queue))
        }
        source.setCancelHandler { close(fd) }; source.resume()
    }
    func stop() { source?.cancel(); source = nil; onConnection = nil }
    deinit { stop() }
}

final class MediaTCPConnection {
    enum End { case eof, rejectedInput, ioError(Int32) }
    private let io: DispatchIO
    private let queue: DispatchQueue
    private var pending = 0
    private var stopped = false
    var onBytes: ((Data) throws -> Void)?
    var onClose: ((End) -> Void)?
    var reportsTerminalState = false
    init(fd: Int32, queue: DispatchQueue) {
        self.queue = queue
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // Touch and HID reports are tiny; Nagle would hold them back behind unacknowledged data.
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        io = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in close(fd) }
        io.setLimit(lowWater: 1); io.setLimit(highWater: 65536)
    }
    func start() {
        io.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, data, error in
            guard let self, !self.stopped else { return }
            do { if let data, !data.isEmpty { try self.onBytes?(Data(data)) } }
            catch { self.finish(.rejectedInput); return }
            if error != 0 { self.finish(.ioError(error)) }
            else if done { self.finish(.eof) }
        }
    }
    func send(_ data: Data) throws {
        guard !stopped, pending + data.count <= 256 * 1024 else { throw ProtocolError.limitExceeded(CWL("事件输出队列")) }
        pending += data.count
        let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
        io.write(offset: 0, data: bytes, queue: queue) { [weak self] done, _, error in
            guard let self, !self.reportsTerminalState || !self.stopped else { return }
            if done { self.pending -= data.count }
            if error != 0 { self.finish(.ioError(error)) }
        }
    }
    private func finish(_ reason: End) {
        guard !reportsTerminalState || !stopped else { return }
        let notify = onClose
        stop()
        notify?(reason)
    }
    func stop() { guard !stopped else { return }; stopped = true; io.close(flags: .stop); onBytes = nil; if reportsTerminalState { onClose = nil } }
    deinit { stop() }
}

final class MediaTiming {
    let port: UInt16
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var pending: Data?
    private var offset: Double = 0
    private let origin: Double
    private var mapped = false
    var onClockMapped: (() -> Void)?
    private let monotonic = ProcessInfo.processInfo.systemUptime
    private func now() -> Double { origin + ProcessInfo.processInfo.systemUptime - monotonic + offset }
    func timestamp() -> UInt64 { Self.encode(now()).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } }
    private static func encode(_ time: Double) -> Data {
        let seconds = UInt64(time.rounded(.down)), fraction = UInt64((time - time.rounded(.down)) * 4_294_967_296)
        let value = (seconds << 32) | fraction
        return Data(stride(from: 56, through: 0, by: -8).map { UInt8(truncatingIfNeeded: value >> $0) })
    }
    private static func decode(_ bytes: Data) -> Double {
        let value = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Double(value >> 32) + Double(value & 0xffffffff) / 4_294_967_296
    }
    init(queue: DispatchQueue, peerAddress: String, peerPort: UInt16, useUptimeClock: Bool = false) throws {
        // iOS 16 local sessions only. See JohnWick2011/CarWithin-ios16fix, 38045e32.
        origin = 2_208_988_800 + (useUptimeClock ? monotonic : Date().timeIntervalSince1970)
        let remote = try MediaSocketAddress(peerAddress, port: peerPort)
        let (fd, localPort) = try remote.openSocket(SOCK_DGRAM)
        port = localPort
        let send: (Data) -> Void = { data in
            data.withUnsafeBytes { bytes in
                _ = remote.withAddress { sendto(fd, bytes.baseAddress, bytes.count, 0, $0, $1) }
            }
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue); self.source = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var bytes = [UInt8](repeating: 0, count: 2048), peer = sockaddr_storage(); var count = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let length = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &bytes, bytes.count, 0, $0, &count) } }
            guard length == 32, remote.matches(peer, checkPort: true) else { return }
            let message = Data(bytes.prefix(length))
            if bytes[1] == 210 {
                var response = Data([0x80, 211, 0, 7]) + Data(count: 4)
                response += message.suffix(8); response += Self.encode(self.now()); response += Self.encode(self.now()); send(response)
            } else if bytes[1] == 211, let pending = self.pending, message.subdata(in: 8..<16) == pending {
                let t1 = Self.decode(pending), t2 = Self.decode(message.subdata(in: 16..<24)), t3 = Self.decode(message.suffix(8)), t4 = self.now()
                let rtt = (t4 - t1) - (t3 - t2)
                self.pending = nil
                guard rtt >= 0, rtt < 1 else { return }
                let delta = ((t2 - t1) + (t3 - t4)) / 2
                guard !useUptimeClock || !self.mapped || abs(delta) <= 5 else { return }
                self.offset += delta
                if !self.mapped {
                    self.mapped = true
                    self.onClockMapped?()
                }
            }
        }
        source.setCancelHandler { close(fd) }; source.resume()
        if peerPort != 0 {
            let timer = DispatchSource.makeTimerSource(queue: queue); self.timer = timer
            timer.schedule(deadline: .now(), repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let stamp = Self.encode(self.now()); self.pending = stamp
                send(Data([0x80, 210, 0, 7]) + Data(count: 20) + stamp)
            }
            timer.resume()
        }
    }
    func stop() { timer?.cancel(); timer = nil; source?.cancel(); source = nil }
    deinit { stop() }
}
