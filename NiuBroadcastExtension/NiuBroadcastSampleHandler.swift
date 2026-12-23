import CoreImage
import CoreVideo
import Foundation
import ImageIO
import ReplayKit
import UniformTypeIdentifiers
import VideoToolbox

/// 系统 ReplayKit 上传扩展：只接收视频帧（不使用麦克风/音频），不访问网络服务。
/// - 每帧降采样后经本机 127.0.0.1 回环 + AES-GCM 认证加密会话送达 App；
/// - 若用户在独立投屏里配置了小牛 Wi-Fi，则扩展自己编码并通过现有 NIU TCP 协议发送，
///   从而在用户切换到其他 App、主 App 被挂起时仍保持 Wi-Fi 投屏；
/// - 停止/暂停/系统错误时关闭回环监听并清理共享端口，不把画面写到磁盘。
final class NiuBroadcastSampleHandler: RPBroadcastSampleHandler {
    private let stateLock = NSLock()
    private let processingQueue = DispatchQueue(label: "CarWithin.niu.broadcast.processing", qos: .userInitiated)
    private let watchdogQueue = DispatchQueue(label: "CarWithin.niu.broadcast.watchdog", qos: .utility)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var defaults: UserDefaults?
    private var secret = Data()
    private var sessionID = UUID()
    private var server: NiuScreenLoopbackServer?
    private var sender: NiuBroadcastWifiSender?
    private var watchdog: DispatchSourceTimer?
    private var lastSampleAt: TimeInterval = 0
    private var lastAcceptedAt: TimeInterval = 0
    private var lastSequence: UInt32 = 0
    private var frameCount = 0
    private var lastStatusMessage = ""
    private var paused = false
    private var processingInFlight = false
    private var framesSinceStart = 0
    private var didReportNoFrame = false
    private var terminated = false
    private var wifiProblem: String?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        guard let shared = NiuBroadcastSharedStore.sharedDefaults() else {
            finishWithMessage(NiuCL("无法访问 App Group 共享容器，请检查主 App 与直播扩展的 App Groups 签名授权。"))
            return
        }
        guard let current = NiuBroadcastSharedStore.currentSession(defaults: shared) else {
            finishWithMessage(NiuCL("没有已初始化的屏幕直播会话，请先在 CarWithin 中点击开始独立投屏。"))
            return
        }
        defaults = shared
        secret = current.secret
        sessionID = current.session
        stateLock.lock()
        terminated = false
        wifiProblem = nil
        stateLock.unlock()
        let loopback = NiuScreenLoopbackServer(secret: current.secret, sessionID: current.session)
        do {
            let port = try loopback.start()
            NiuBroadcastSharedStore.save(port: port, defaults: shared)
            server = loopback
        } catch {
            finishWithMessage(NiuCL("无法建立本机回环通道：{1}", [String(describing: (error.localizedDescription))]))
            return
        }
        if let configuration = NiuBroadcastSharedStore.loadConfiguration(defaults: shared),
           configuration.targetAddress.count > 0 {
            let wifi = NiuBroadcastWifiSender(configuration: configuration, sessionID: current.session)
            sender = wifi
            wifi.onStatus = { [weak self] state, message in
                guard let self else { return }
                self.stateLock.lock()
                self.wifiProblem = state == "error" ? message : nil
                self.stateLock.unlock()
                self.publishStatus(state: state, message: message)
            }
            wifi.start()
        }
        lastSampleAt = ProcessInfo.processInfo.systemUptime
        lastAcceptedAt = lastSampleAt
        publishStatus(state: "waiting", message: NiuCL("屏幕直播已开始，等待系统画面帧（仅视频，不采集麦克风）。"))
        startWatchdog()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        let now = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        lastSampleAt = now
        let isPaused = paused
        let inFlight = processingInFlight
        let tooSoon = now - lastAcceptedAt < (1.0 / 12.0)
        if !isPaused && !inFlight && !tooSoon {
            processingInFlight = true
            lastAcceptedAt = now
        } else {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        processingQueue.async { [weak self] in
            defer {
                self?.stateLock.lock()
                self?.processingInFlight = false
                self?.stateLock.unlock()
            }
            guard let self else { return }
            self.processVideo(sampleBuffer)
        }
    }

    // processingQueue only. Rotate first, then select the source before either encoder.
    private var detector = NiuScreenPlayerDetector()
    private var videoChoice = NiuScreenVideoChoice()
    private var lastSourceSize = CGSize.zero
    private var lastOrientation: Int32 = 0
    private var nextSample: TimeInterval = 0
    private var detectedBox: CGRect?

    private func selectedSource(_ source: CIImage, orientation: Int32) -> CIImage {
        let size = source.extent.size
        let now = ProcessInfo.processInfo.systemUptime
        let rotated = size != lastSourceSize || orientation != lastOrientation
        if rotated || now >= nextSample {
            let choice = NiuScreenVideoChoice.load(defaults)
            if rotated || choice != videoChoice {
                detector = NiuScreenPlayerDetector()
                detectedBox = nil
                lastSourceSize = size
                lastOrientation = orientation
                videoChoice = choice
            }
            nextSample = now + 0.35
            if choice.mode == .smart && size.height > size.width {
                let rows = min(72, Int(size.height * 64 / size.width))
                let scale = 64 / size.width
                let thumb = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let bounds = CGRect(x: thumb.extent.minX, y: thumb.extent.maxY - CGFloat(rows),
                                    width: 64, height: CGFloat(rows))
                var gray = [UInt8](repeating: 0, count: rows * 64)
                if let cg = ciContext.createCGImage(thumb, from: bounds) {
                    gray.withUnsafeMutableBytes { buffer in
                        guard let ctx = CGContext(data: buffer.baseAddress, width: 64, height: rows,
                            bitsPerComponent: 8, bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
                        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 64, height: rows))
                    }
                }
                let fraction = size.width / (64 * size.height)
                detectedBox = detector.sample(gray.map { Int($0) }, rows: rows).map { band in
                    CGRect(x: 0, y: CGFloat(band.lowerBound) * fraction,
                           width: 1, height: CGFloat(band.count) * fraction)
                }
            }
        }
        let box = videoChoice.crop(in: source.extent, detected: detectedBox)
        return source.cropped(to: box).transformed(by: CGAffineTransform(translationX: -box.minX, y: -box.minY))
    }

    private func processVideo(_ sampleBuffer: CMSampleBuffer) {
        guard sessionIsCurrent() else {
            DispatchQueue.main.async { [weak self] in
                self?.terminateOnce(NiuCL("直播会话已被新的独立投屏会话替换或主 App 已停止，屏幕直播已结束。"))
            }
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            markNoFrame(NiuCL("系统未提供画面（无像素缓冲），可能被系统遮挡或隐私过滤。"))
            return
        }
        let sourceWidth = CVPixelBufferGetWidth(pixelBuffer)
        let sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard sourceWidth > 0, sourceHeight > 0 else {
            markNoFrame(NiuCL("系统提供了空画面（0×0），可能被系统隐私遮挡。"))
            return
        }
        let configuration = defaults.flatMap { NiuBroadcastSharedStore.loadConfiguration(defaults: $0) }
        var source = CIImage(cvPixelBuffer: pixelBuffer)
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[AnyHashable: Any]]
        let raw = (CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString,
                                   attachmentModeOut: nil) as? NSNumber)
            ?? (attachments?.first?[RPVideoSampleOrientationKey] as? NSNumber)
        let orientation = raw?.int32Value ?? 1
        if (2...8).contains(orientation) { source = source.oriented(forExifOrientation: orientation) }
        source = selectedSource(source, orientation: orientation)
        // 输出尺寸：优先与仪表编码目标一致；否则按直播回环 480 宽等比。
        let outputWidth: Int
        let outputHeight: Int
        if let configuration, configuration.width > 0, configuration.height > 0 {
            outputWidth = configuration.width
            outputHeight = configuration.height
        } else {
            let targetWidth = 480.0
            let aspect = Double(source.extent.height / max(1, source.extent.width))
            outputWidth = Int(targetWidth)
            outputHeight = min(1280, max(64, Int((targetWidth * aspect).rounded())))
        }

        guard let output = makeOutputBuffer(from: source, width: outputWidth, height: outputHeight) else {
            markNoFrame(NiuCL("无法把屏幕帧降采样到仪表尺寸（内存不足）。"))
            return
        }
        // 本机回环：压缩 JPEG（有界体积），供主 App 读取并喂给仪表/蓝牙路径。
        // Crop only the Wi-Fi preview JPEG. The sender below retains its full fitted pixel buffer.
        let outputSize = CGSize(width: outputWidth, height: outputHeight)
        let previewRect = configuration == nil ? CGRect(origin: .zero, size: outputSize)
            : NiuPreviewGeometry.screenContent(source: source.extent.size, output: outputSize)
        if let cgImage = ciContext.createCGImage(CIImage(cvPixelBuffer: output), from: previewRect) {
            let jpegData = NSMutableData()
            if let destination = CGImageDestinationCreateWithData(jpegData as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) {
                let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.52]
                CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
                if CGImageDestinationFinalize(destination), jpegData.length > 0, jpegData.length <= NiuScreenIPC.maximumPayloadBytes {
                    stateLock.lock()
                    lastSequence &+= 1
                    let sequence = lastSequence
                    stateLock.unlock()
                    server?.update(jpegData: jpegData as Data, width: cgImage.width, height: cgImage.height,
                                   timestampMilliseconds: UInt64(Date().timeIntervalSince1970 * 1000))
                }
            }
        }
        // 扩展自有 Wi-Fi 发送：维持应用切到后台后的仪表输出，不依赖主 App 存活。
        if let sender, !isPausedNow {
            sender.enqueue(output)
        }
        stateLock.lock()
        frameCount += 1
        framesSinceStart += 1
        didReportNoFrame = false
        stateLock.unlock()
        if frameCount == 1 || frameCount % 60 == 0 {
            stateLock.lock()
            let problem = wifiProblem
            stateLock.unlock()
            if let problem, !problem.isEmpty {
                publishStatus(state: "error", message: problem)
            } else {
                publishStatus(state: "live", message: NiuCL("正在直播本机屏幕（仅视频）· 已处理 {1} 帧", [String(describing: (frameCount))]))
            }
        }
    }

    private var isPausedNow: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return paused
    }

    private func makeOutputBuffer(from source: CIImage, width: Int, height: Int) -> CVPixelBuffer? {
        guard width > 0, height > 0 else { return nil }
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        let extent = source.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = min(CGFloat(width) / extent.width, CGFloat(height) / extent.height)
        let scaledWidth = extent.width * scale
        let scaledHeight = extent.height * scale
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: (CGFloat(width) - scaledWidth) / 2,
                                               y: (CGFloat(height) - scaledHeight) / 2))
        let background = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        let composed = scaled.composited(over: background).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        ciContext.render(composed, to: buffer, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                         colorSpace: CGColorSpaceCreateDeviceRGB())
        return buffer
    }

    private func markNoFrame(_ message: String) {
        server?.clearFrame()
        stateLock.lock()
        let shouldReport = !didReportNoFrame
        if shouldReport { didReportNoFrame = true }
        stateLock.unlock()
        if shouldReport { publishStatus(state: "error", message: message) }
    }

    override func broadcastPaused() {
        stateLock.lock()
        paused = true
        stateLock.unlock()
        server?.clearFrame()
        sender?.pause()
        publishStatus(state: "paused", message: NiuCL("系统屏幕直播已暂停；暂停期间不发送旧画面。"))
    }

    override func broadcastResumed() {
        stateLock.lock()
        paused = false
        lastSampleAt = ProcessInfo.processInfo.systemUptime
        stateLock.unlock()
        sender?.resume()
        publishStatus(state: "waiting", message: NiuCL("系统屏幕直播已恢复，等待新的屏幕帧。"))
    }

    override func broadcastFinished() {
        let wasConfigured = server != nil || sender != nil
        stopResources()
        if wasConfigured {
            publishStatus(state: "stopped", message: NiuCL("系统屏幕直播已结束。"))
        }
    }

    private func finishWithMessage(_ message: String) {
        terminateOnce(message)
    }

    private func sessionIsCurrent() -> Bool {
        guard let defaults else { return false }
        guard let current = NiuBroadcastSharedStore.currentSession(defaults: defaults),
              current.session == sessionID else { return false }
        return !NiuBroadcastSharedStore.isStopRequested(sessionID: sessionID, defaults: defaults)
    }

    private func terminateOnce(_ message: String) {
        stateLock.lock()
        if terminated { stateLock.unlock(); return }
        terminated = true
        stateLock.unlock()
        stopResources()
        publishStatus(state: "stopped", message: message)
        let error = NSError(domain: "CarWithin.NiuBroadcast", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: message])
        finishBroadcastWithError(error)
    }

    private func stopResources() {
        watchdog?.cancel(); watchdog = nil
        server?.stop(); server = nil
        sender?.stop(); sender = nil
        stateLock.lock()
        paused = false
        processingInFlight = false
        stateLock.unlock()
        if let defaults {
            if let current = NiuBroadcastSharedStore.currentSession(defaults: defaults), current.session == sessionID {
                defaults.removeObject(forKey: NiuBroadcastSharedStore.portKey)
            }
        }
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 1, repeating: .seconds(1), leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.stateLock.lock()
            let paused = self.paused
            let silence = now - self.lastSampleAt
            self.stateLock.unlock()
            if !self.sessionIsCurrent() {
                self.terminateOnce(NiuCL("主 App 已停止独立投屏，或该直播会话已被新会话替换，系统屏幕直播已结束。"))
                return
            }
            guard !paused else { return }
            self.sender?.tick()
            if silence > 5 {
                self.server?.clearFrame()
                self.publishStatus(state: "error",
                                   message: NiuCL("超过 5 秒未收到系统屏幕帧：主机可能被挂起、直播被遮挡或画面已停止更新；已暂停发送旧帧。"))
            }
        }
        timer.resume()
        watchdog = timer
    }

    private func publishStatus(state: String, message: String) {
        guard let defaults else { return }
        // 已被新会话替换的旧扩展不得覆盖新会话的状态。
        if let current = NiuBroadcastSharedStore.currentSession(defaults: defaults), current.session != sessionID {
            return
        }
        stateLock.lock()
        let changed = message != lastStatusMessage
        if changed { lastStatusMessage = message }
        let count = frameCount
        stateLock.unlock()
        guard changed || state == "live" else { return }
        NiuBroadcastSharedStore.save(status: NiuBroadcastStatus(state: state, message: message,
                                                               updatedAt: Date().timeIntervalSince1970, frames: count),
                                     defaults: defaults)
    }

    // MARK: - 扩展自有 Wi-Fi 发送（核心协议发送在 NiuBroadcastWifiSender）
}

// MARK: - 轻量 H.264 编码器（仅扩展目标使用，避免依赖主 App UI/解码会话）

private final class BroadcastEncoderCallbackBox {
    var handler: ((Result<(Data, Bool), Error>) -> Void)?
    var mergeKeyframeParameterSets = false
}

private func broadcastNextStartCode(in bytes: [UInt8], from offset: Int) -> (start: Int, length: Int)? {
    guard offset >= 0 else { return nil }
    var index = offset
    while index + 2 < bytes.count {
        if bytes[index] == 0, bytes[index + 1] == 0 {
            if bytes[index + 2] == 1 { return (index, 3) }
            if index + 3 < bytes.count, bytes[index + 2] == 0, bytes[index + 3] == 1 {
                return (index, 4)
            }
        }
        index += 1
    }
    return nil
}

private func broadcastAnnexBContainsNAL(type: UInt8, in data: Data) -> Bool {
    let bytes = [UInt8](data)
    guard let first = broadcastNextStartCode(in: bytes, from: 0) else { return false }
    var position = first.start
    while let unit = broadcastNextStartCode(in: bytes, from: position) {
        let start = unit.start + unit.length
        guard start < bytes.count else { return false }
        if bytes[start] & 0x1f == type { return true }
        position = start
    }
    return false
}

/// Rebuild a complete keyframe with
/// exactly one SPS followed by exactly one PPS, then the original non-parameter
/// NAL units (SEI/IDR) in order. Parameter sets already present win; format
/// parameter sets fill missing SPS/PPS.
private func broadcastKeyframeParts(_ annexB: Data,
                                           formatSPS: Data?,
                                           formatPPS: Data?) -> (parameters: Data, picture: Data)? {
    let bytes = [UInt8](annexB)
    guard let first = broadcastNextStartCode(in: bytes, from: 0) else { return nil }
    var position = first.start
    var existingSPS: Data?
    var existingPPS: Data?
    var rest = Data()
    while let unit = broadcastNextStartCode(in: bytes, from: position) {
        let start = unit.start + unit.length
        guard start < bytes.count else { break }
        let next = broadcastNextStartCode(in: bytes, from: start)?.start ?? bytes.count
        guard next > start else { break }
        let type = bytes[start] & 0x1f
        var normalized = Data([0, 0, 0, 1])
        normalized.append(contentsOf: bytes[start..<next])
        switch type {
        case 7:
            if existingSPS == nil { existingSPS = normalized }
        case 8:
            if existingPPS == nil { existingPPS = normalized }
        default:
            rest.append(normalized)
        }
        position = next
    }
    guard let sps = existingSPS ?? formatSPS,
          let pps = existingPPS ?? formatPPS,
          broadcastAnnexBContainsNAL(type: 5, in: rest) else { return nil }
    return (sps + pps, rest)
}

private let broadcastCompressionCallback: VTCompressionOutputCallback = { reference, _, status, infoFlags, sampleBuffer in
    guard let reference else { return }
    let box = Unmanaged<BroadcastEncoderCallbackBox>.fromOpaque(reference).takeUnretainedValue()
    let handler = box.handler
    box.handler = nil
    guard status == noErr else {
        handler?(.failure(NSError(domain: "NiuBroadcastEncoder", code: Int(status),
                                  userInfo: [NSLocalizedDescriptionKey: NiuCL("VideoToolbox 编码失败 {1}", [String(describing: (status))])])))
        return
    }
    if infoFlags.contains(.frameDropped) || sampleBuffer == nil {
        handler?(.failure(NSError(domain: "NiuBroadcastEncoder", code: -1,
                                  userInfo: [NSLocalizedDescriptionKey: NiuCL("VideoToolbox 丢帧")])))
        return
    }
    guard let sampleBuffer, CMSampleBufferDataIsReady(sampleBuffer),
          let block = CMSampleBufferGetDataBuffer(sampleBuffer) else {
        handler?(.failure(NSError(domain: "NiuBroadcastEncoder", code: -2,
                                  userInfo: [NSLocalizedDescriptionKey: NiuCL("编码输出为空")])))
        return
    }
    var isKeyframe = true
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
       let first = attachments.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
        isKeyframe = !notSync
    }
    let length = CMBlockBufferGetDataLength(block)
    var avcc = Data(count: length)
    let copyStatus = avcc.withUnsafeMutableBytes { raw -> OSStatus in
        guard let base = raw.baseAddress else { return -1 }
        return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
    }
    guard copyStatus == kCMBlockBufferNoErr else {
        handler?(.failure(NSError(domain: "NiuBroadcastEncoder", code: Int(copyStatus),
                                  userInfo: [NSLocalizedDescriptionKey: NiuCL("读取编码数据失败")])))
        return
    }
    var annexB = Data()
    var offset = 0
    while offset + 4 <= avcc.count {
        let nalLength = Int(avcc[offset]) << 24 | Int(avcc[offset + 1]) << 16 |
            Int(avcc[offset + 2]) << 8 | Int(avcc[offset + 3])
        offset += 4
        guard nalLength > 0, offset + nalLength <= avcc.count else { break }
        annexB.append(contentsOf: [0, 0, 0, 1])
        annexB.append(avcc[offset..<(offset + nalLength)])
        offset += nalLength
    }
    if isKeyframe, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
        if box.mergeKeyframeParameterSets {
            var formatSPS: Data?
            var formatPPS: Data?
            for index in 0..<2 {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                var total = 0
                var headerLength: Int32 = 0
                let parameterStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: &total,
                    nalUnitHeaderLengthOut: &headerLength
                )
                guard parameterStatus == noErr, let pointer, size > 0 else { continue }
                let type = pointer.pointee & 0x1f
                var unit = Data([0, 0, 0, 1])
                unit.append(pointer, count: size)
                if type == 7, formatSPS == nil {
                    formatSPS = unit
                } else if type == 8, formatPPS == nil {
                    formatPPS = unit
                }
            }
            guard let normalized = broadcastKeyframeParts(annexB,
                                                                 formatSPS: formatSPS,
                                                                 formatPPS: formatPPS) else {
                handler?(.failure(NSError(domain: "NiuBroadcastEncoder", code: -4,
                                          userInfo: [NSLocalizedDescriptionKey: NiuCL("H.264 关键帧缺少 SPS/PPS/IDR")])))
                return
            }
            annexB = normalized.parameters + normalized.picture
        } else {
            // Default/non-FX keeps the original screen-sharing behavior unchanged.
            var sets = Data()
            var count = 0
            for index in 0..<2 {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                var total = 0
                var headerLength: Int32 = 0
                let parameterStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: &total,
                    nalUnitHeaderLengthOut: &headerLength
                )
                if parameterStatus == noErr, let pointer, size > 0 {
                    sets.append(contentsOf: [0, 0, 0, 1])
                    sets.append(pointer, count: size)
                    count += 1
                }
            }
            if count == 2 { annexB = sets + annexB }
        }
    }
    guard !annexB.isEmpty else {
        handler?(.failure(NSError(domain: "NiuBroadcastEncoder", code: -3,
                                  userInfo: [NSLocalizedDescriptionKey: NiuCL("无 H.264 输出")])))
        return
    }
    handler?(.success((annexB, isKeyframe)))
}

private final class BroadcastH264Encoder {
    private var session: VTCompressionSession?
    private let box = BroadcastEncoderCallbackBox()
    private let fps: Int

    init(width: Int, height: Int, fps: Int, bitrate: Int, keyframeIntervalSeconds: Int,
         mergeKeyframeParameterSets: Bool = false) throws {
        self.fps = max(1, min(30, fps))
        box.mergeKeyframeParameterSets = mergeKeyframeParameterSets
        var created: VTCompressionSession?
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, compressedDataAllocator: nil,
            outputCallback: broadcastCompressionCallback,
            refcon: Unmanaged.passUnretained(box).toOpaque(), compressionSessionOut: &created
        )
        guard status == noErr, let created else {
            throw NSError(domain: "NiuBroadcastEncoder", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: NiuCL("无法创建 VideoToolbox 编码会话 {1}", [String(describing: (status))])])
        }
        session = created
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: max(200_000, bitrate)))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: max(1, keyframeIntervalSeconds * self.fps)))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                             value: NSNumber(value: max(1, keyframeIntervalSeconds)))
        VTCompressionSessionPrepareToEncodeFrames(created)
    }

    deinit {
        if let session {
            VTCompressionSessionInvalidate(session)
        }
    }

    func updateRate(_ rate: Int) -> Bool {
        guard let session else { return false }
        return VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                                    value: NSNumber(value: rate)) == noErr
    }

    func encode(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime, forceKeyframe: Bool) -> (Data, Bool)? {
        guard let session else { return nil }
        var output: Result<(Data, Bool), Error>?
        box.handler = { output = $0 }
        let properties: [CFString: Any] = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] : [:]
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: presentationTime,
            duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
            frameProperties: properties as CFDictionary, sourceFrameRefcon: nil, infoFlagsOut: nil
        )
        guard status == noErr else { return nil }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard case .success(let value)? = output else { return nil }
        return value
    }
}

// MARK: - NIU TCP 协议（扩展自有 Wi-Fi 发送；复用现有端口 11119 与标准帧格式）

private enum NiuBroadcastWire {
    static let port: UInt16 = 11119
    static let handshake = Data([0x5a, 0xa5, 0x00, 0x0a, 0x05, 0x09, 0x00, 0x00, 0x00, 0x00, 0x01, 0x1c, 0xd3, 0x96])
    static let start = Data([0x5a, 0xa5, 0x00, 0x06, 0x05, 0x07, 0x00, 0x34, 0x68, 0x96])
    static let end = Data([0x5a, 0xa5, 0x00, 0x06, 0x05, 0x08, 0x00, 0x60, 0xb2, 0x96])
    static let fragmentSize = 4096

    /// 与 App/NiuOutput 相同的小牛分片格式：0 标准倒计数，1 时间戳＋字节偏移，2 时间戳＋倒计数。
    static func packets(for accessUnit: Data, timestampSeconds: UInt64, timestampMilliseconds: UInt64,
                        format: Int, useChecksum: Bool) -> [Data] {
        guard !accessUnit.isEmpty, accessUnit.count <= 0xFF_FFFF else { return [] }
        let count = (accessUnit.count + fragmentSize - 1) / fragmentSize
        var result: [Data] = []
        result.reserveCapacity(count)
        let base = accessUnit.startIndex
        for index in 0..<count {
            let startIndex = base + index * fragmentSize
            let endIndex = min(startIndex + fragmentSize, accessUnit.endIndex)
            let chunkLength = endIndex - startIndex
            var packet = Data()
            packet.append(contentsOf: [0x5a, 0xa5])
            switch format {
            case 1:
                // 时间戳＋字节偏移：5A A5 | u16(16+chunk) | 03 05 | u32BE(ms) | 4C | u32BE(full) | u32BE(offset) | chunk | 96
                let wireLength = 16 + chunkLength
                appendUInt16(wireLength, to: &packet)
                packet.append(contentsOf: [0x03, 0x05])
                appendUInt32(UInt32(truncatingIfNeeded: timestampMilliseconds), to: &packet)
                packet.append(0x4c)
                appendUInt32(UInt32(accessUnit.count), to: &packet)
                appendUInt32(UInt32(index * fragmentSize), to: &packet)
                packet.append(accessUnit[startIndex..<endIndex])
                packet.append(0x96)
            case 2:
                // 时间戳＋倒计数：u8(分片号 % 255) + u32BE(Unix 秒) + u32BE(全帧) + u16BE(剩余分片) + chunk + CRC16 + 96
                let wireLength = 16 + chunkLength
                appendUInt16(wireLength, to: &packet)
                packet.append(contentsOf: [0x03, 0x05])
                packet.append(UInt8(index % 255))
                appendUInt32(UInt32(truncatingIfNeeded: timestampSeconds), to: &packet)
                appendUInt32(UInt32(accessUnit.count), to: &packet)
                appendUInt16(count - 1 - index, to: &packet)
                packet.append(accessUnit[startIndex..<endIndex])
                appendUInt16(Int(crc16(packet)), to: &packet)
                packet.append(0x96)
            default:
                // 标准倒计数：u24BE(整帧长度) + u16BE(倒计数) + chunk + CRC16/0000 + 96
                let wireLength = 13 + chunkLength + 3
                appendUInt16(wireLength, to: &packet)
                packet.append(contentsOf: [0x03, 0x05])
                packet.append(contentsOf: [0, 0, 0, 0, 0, 0])
                appendUInt24(accessUnit.count, to: &packet)
                appendUInt16(count - 1 - index, to: &packet)
                packet.append(accessUnit[startIndex..<endIndex])
                appendUInt16(useChecksum ? Int(crc16(packet)) : 0, to: &packet)
                packet.append(0x96)
            }
            result.append(packet)
        }
        return result
    }

    private static func appendUInt16(_ value: Int, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    private static func appendUInt24(_ value: Int, to data: inout Data) {
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    static func crc16(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xE32A : crc >> 1
            }
        }
        return crc
    }
}

private final class NiuBroadcastWifiSender {
    private let configuration: NiuBroadcastWifiConfiguration
    private let sessionID: UUID
    private let queue = DispatchQueue(label: "CarWithin.niu.broadcast.wifi", qos: .userInitiated)
    private let gateLock = NSLock()
    private var encoder: BroadcastH264Encoder?
    private var peak: NiuPeakController?
    private var descriptor: Int32 = -1
    private var readDescriptor: Int32 = -1
    private var readerGeneration = 0
    private var running = false
    private var paused = false
    private var pendingPixelBuffer: CVPixelBuffer?
    private var drainScheduled = false
    private var nextConnectAt: TimeInterval = 0
    private var connectAttempts = 0
    private var frameIndex: Int64 = 0
    private var lastLargeFrameWarning = -Double.infinity
    private var waitingForStartAck = false
    private var phonePeers = NiuPhoneHotspotPeers()
    private var phoneTarget: String?

    private func retryPhoneTarget(deadline: TimeInterval, retryAt: TimeInterval) {
        let primary = configuration.targetAddress
        let next = phonePeers.retry(local: configuration.localAddress, history: configuration.phoneStartup?.history,
                                    primary: primary, current: phoneTarget ?? primary,
                                    deadline: deadline, retryAt: retryAt, active: { self.runningNow })
        guard runningNow else { return }
        phoneTarget = next
        nextConnectAt = next == primary ? retryAt : 0
    }
    private var startAcknowledged = false
    private var startRefused: UInt8?
    private var ackStartedAt: TimeInterval = 0
    private var phoneStart: NiuPhoneHotspotStartSequence?
    private var lastReplyAt: TimeInterval = 0
    private var lastWriteAt: TimeInterval = 0
    private var lastValidReplyAt: TimeInterval = 0
    private var lastHeartbeatAt: TimeInterval = 0
    private var lastReplyLogAt: TimeInterval = 0
    private var lastEncodedAt: TimeInterval = -Double.infinity
    private var phoneConnectDeadline: TimeInterval?
    private var phoneConnectFailedAttempts = 0
    private var phoneConnectAttempt = 0
    private var terminalFailure = false
    private var adaptivePolicy: NiuPhoneHotspotAdaptivePolicy?
    private var doubleStart: Bool {
        phoneHotspotRuntime || (configuration.linkModeRaw == 0 && configuration.dashboardAP == true)
    }

    private var phoneHotspotRuntime: Bool {
        // linkModeRaw == 1 is the phone-hotspot case; keep extension free of App-only types.
        configuration.phoneHotspotRuntime == true || configuration.linkModeRaw == 1
    }
    var onStatus: ((String, String) -> Void)?

    init(configuration: NiuBroadcastWifiConfiguration, sessionID: UUID) {
        self.configuration = configuration
        self.sessionID = sessionID
        if let deadline = configuration.phoneStartup?.discoveryDeadline {
            phoneConnectDeadline = deadline
            phonePeers.attempts = 4
        }
    }

    private var runningNow: Bool {
        gateLock.lock()
        defer { gateLock.unlock() }
        return running
    }

    func start() {
        gateLock.lock()
        running = true
        gateLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            do {
                let adaptive = NiuPhoneHotspotAdaptivePolicy(
                    enabled: self.phoneHotspotRuntime && self.configuration.lowBitrateAdaptive == true,
                    userFps: max(1, min(20, self.configuration.frameRate)),
                    userBitrate: max(300_000, self.configuration.bitrate))
                self.adaptivePolicy = adaptive
                if self.configuration.frameGuardEnabled != false {
                    self.peak = NiuPeakController(cap: adaptive.bitrate,
                        trigger: self.configuration.frameTrigger ?? 128, target: self.configuration.frameTarget ?? 60,
                        retries: self.configuration.frameRetries ?? 2)
                }
                self.encoder = try BroadcastH264Encoder(
                    width: max(160, self.configuration.width), height: max(96, self.configuration.height),
                    fps: adaptive.enabled ? adaptive.maxFpsAllowed : max(1, min(20, self.configuration.frameRate)),
                    bitrate: adaptive.bitrate,
                    keyframeIntervalSeconds: 1,
                    mergeKeyframeParameterSets: self.configuration.mergeKeyframeParameterSets == true
                )
            } catch {
                self.onStatus?("error", NiuCL("扩展 Wi-Fi 编码器初始化失败：{1}", [String(describing: (error.localizedDescription))]))
            }
        }
    }

    /// 有界队列：最多保留一张最新待编码帧，网络慢或重连阻塞时丢弃中间帧而不是无限排队。
    func enqueue(_ pixelBuffer: CVPixelBuffer) {
        let shouldSchedule: Bool = gateLock.withLock {
            pendingPixelBuffer = pixelBuffer
            if drainScheduled || !running { return false }
            drainScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        queue.async { [weak self] in self?.drainPending() }
    }

    private func drainPending() {
        while true {
            let shouldContinue = runningNow
            let next: CVPixelBuffer? = gateLock.withLock {
                guard running, let buffer = pendingPixelBuffer else {
                    pendingPixelBuffer = nil
                    drainScheduled = false
                    return nil
                }
                pendingPixelBuffer = nil
                return buffer
            }
            guard shouldContinue, let next else { break }
            autoreleasepool {
                processFrame(next)
            }
        }
    }

    private func processFrame(_ pixelBuffer: CVPixelBuffer) {
        guard runningNow, !paused, let encoder else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard ensureConnection(now: now) else { return }
        if let refused = startRefused {
            if phoneHotspotRuntime || configuration.strictStart {
                terminalFailure = true
                onStatus?("error", NiuCL("启动确认失败：仪表拒绝导航启动（06/07 状态 {1}），已停止扩展 Wi-Fi 发送，未报告出画。", [String(describing: (refused))]))
                closeConnection(sendStop: false)
            }
            return
        }
        if doubleStart && phoneStart == nil { return } // pre-handshake
        if waitingForStartAck && !startAcknowledged {
            if now - ackStartedAt >= (doubleStart ? 5 : 10) || (phoneConnectDeadline.map { now >= $0 } ?? false) {
                if phoneHotspotRuntime, let deadline = phoneConnectDeadline, now + 2 < deadline {
                    closeConnection(sendStop: false)
                    if phonePeers.attempts >= 4 {
                        retryPhoneTarget(deadline: deadline, retryAt: now + 2)
                        return
                    }
                    nextConnectAt = now + 2
                    onStatus?("waiting", NiuCL("未收到启动确认，2 秒后重新连接仪表（{1}/4）", [String(describing: (phonePeers.attempts + 1))]))
                    return
                }
                if phoneHotspotRuntime || configuration.strictStart {
                    terminalFailure = true
                    onStatus?("error", NiuCL("启动确认失败：仪表未在 {1} 秒内确认导航启动（06/07），已停止扩展 Wi-Fi 发送，未报告出画。", [String(describing: (doubleStart ? 5 : 10))]))
                } else {
                    onStatus?("error", NiuCL("仪表未在 10 秒内确认导航启动，扩展 Wi-Fi 已停止本次连接。"))
                }
                closeConnection(sendStop: false)
            }
            return // 严格模式下未收到 06/07 成功确认前绝不发视频
        }
        if let phoneStart, !phoneStart.allowsVideo(at: now) { return }
        guard maintainConnection(at: now) else { return }
        let baseFps = Int64(max(1, min(20, configuration.frameRate)))
        let targetFps = Int64(adaptivePolicy?.enabled == true
            ? adaptivePolicy?.effectiveFps(base: Int(baseFps)) ?? Int(baseFps)
            : Int(baseFps))
        if adaptivePolicy?.enabled == true, now - lastEncodedAt < (1.0 / Double(max(1, targetFps))) - 0.002 {
            return // 编码之前限帧，避免丢已编码参考帧
        }
        let logPeak: (String) -> Void = { NSLog("%@", $0) }
        peak?.restore(at: now, apply: encoder.updateRate, log: logPeak)
        let time = CMTime(value: frameIndex, timescale: CMTimeScale(targetFps))
        guard let (initial, _) = encoder.encode(pixelBuffer, presentationTime: time,
            forceKeyframe: frameIndex % targetFps == 0) else { return }
        var annexB = initial
        if let peak {
            var lastGood = initial
            do {
                annexB = try peak.protect(initial, at: now, bytes: { $0.count }, log: logPeak) { rate in
                    let next = try BroadcastH264Encoder(width: max(160, configuration.width),
                        height: max(96, configuration.height),
                        fps: adaptivePolicy?.enabled == true ? (adaptivePolicy?.maxFpsAllowed ?? Int(baseFps)) : Int(baseFps),
                        bitrate: rate, keyframeIntervalSeconds: 1,
                        mergeKeyframeParameterSets: configuration.mergeKeyframeParameterSets == true)
                    guard let (data, key) = next.encode(pixelBuffer, presentationTime: time,
                                                      forceKeyframe: true), key else {
                        throw NSError(domain: "NiuBroadcastEncoder", code: -1)
                    }
                    self.encoder = next
                    lastGood = data
                    return data
                }
            } catch { annexB = lastGood }
        }
        lastEncodedAt = now
        frameIndex += 1
        let format = doubleStart ?
            (configuration.fragmentFormat ?? (configuration.useTimestampCountdown ? 2 : 0)) : 0
        let timestampMs = UInt64(Date().timeIntervalSince1970 * 1000)
        var units = [annexB]
        if doubleStart, format == 2, configuration.mergeKeyframeParameterSets != true,
           broadcastAnnexBContainsNAL(type: 5, in: annexB),
           let parts = broadcastKeyframeParts(annexB, formatSPS: nil, formatPPS: nil) {
            units = [NiuPhoneHotspotStartSequence.parameterPacket(parts.parameters), parts.picture]
            if frameIndex == 1 {
                NSLog("ReplayKit SPS/PPS 原始 %ld B，发送 %ld B", parts.parameters.count, units[0].count)
            }
        }
        let packets = units.flatMap {
            NiuBroadcastWire.packets(for: $0, timestampSeconds: timestampMs / 1000, timestampMilliseconds: timestampMs,
                                     format: format, useChecksum: configuration.useChecksum ?? phoneHotspotRuntime)
        }
        guard !packets.isEmpty else { return }
        do {
            let writeStarted = ProcessInfo.processInfo.systemUptime
            for packet in packets {
                try write(packet)
                if configuration.fragmentDelayMilliseconds > 0 {
                    Thread.sleep(forTimeInterval: Double(configuration.fragmentDelayMilliseconds) / 1000)
                }
            }
            let wroteAt = ProcessInfo.processInfo.systemUptime
            lastWriteAt = wroteAt
            // ReplayKit 在独立进程发送。告警只写系统日志，不修改直播连接状态。
            if annexB.count > 32 * 1024, wroteAt - lastLargeFrameWarning >= 10 {
                lastLargeFrameWarning = wroteAt
                NSLog("小牛 ReplayKit H.264 大帧：%ld 字节，超过 32 KiB，可能增加仪表缓冲压力", annexB.count)
            }
            if var policy = adaptivePolicy, policy.enabled {
                policy.recordWrite(writeMillis: max(0, wroteAt - writeStarted) * 1000,
                                   pendingBytes: 0, now: wroteAt)
                adaptivePolicy = policy
            }
            if frameIndex == 1 || frameIndex % 90 == 0 {
                let ackText = startAcknowledged ? NiuCL("仪表已确认导航启动") : NiuCL("兼容模式（未等待启动 ACK）")
                onStatus?("live", NiuCL("扩展 Wi-Fi 输出中 · {1}×{2} · {3} · 第 {4} 帧", [String(describing: (configuration.width)), String(describing: (configuration.height)), String(describing: (ackText)), String(describing: (frameIndex))]))
            }
        } catch {
            lastWriteAt = 0
            onStatus?("error", NiuCL("扩展 Wi-Fi 写入失败，将丢弃旧帧并在下一帧有限重连：{1}", [String(describing: (error.localizedDescription))]))
            closeConnection(sendStop: false)
        }
    }

    /// Periodic idle heartbeat/watchdog tick from the extension watchdog timer.
    func tick() {
        queue.async { [weak self] in
            guard let self, self.runningNow, !self.paused, !self.terminalFailure else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if self.descriptor < 0 {
                if self.phoneHotspotRuntime { _ = self.ensureConnection(now: now) }
                return
            }
            _ = self.maintainConnection(at: now)
        }
    }

    /// Called on the sender queue both between frames and while the screen is idle.
    private func maintainConnection(at now: TimeInterval) -> Bool {
        guard !waitingForStartAck else { return true }
        let idle = !phoneHotspotRuntime && configuration.heartbeatEnabled == true && configuration.idleHeartbeat == true
        let timeout = idle ? 10.0 : TimeInterval(configuration.heartbeatTimeoutSeconds ?? 0)
        let elapsed = now - lastValidReplyAt
        if timeout > 0, lastValidReplyAt > 0, (idle ? elapsed > timeout : elapsed >= timeout) {
            terminalFailure = true
            onStatus?("error", NiuCL("读端有效回包超时（{1} 秒），已停止扩展 Wi-Fi 发送。", [String(describing: (Int(timeout)))]))
            closeConnection(sendStop: false)
            return false
        }
        guard frameIndex > 0, configuration.heartbeatDue(phone: phoneHotspotRuntime,
            elapsedSinceWrite: now - lastWriteAt, elapsedSinceBeat: now - lastHeartbeatAt) else { return true }
        do {
            try write(NiuBroadcastWire.handshake)
            lastHeartbeatAt = now
            lastWriteAt = now
            return true
        } catch {
            terminalFailure = true
            onStatus?("error", NiuCL("扩展 Wi-Fi 心跳写入失败，已停止本次连接。"))
            closeConnection(sendStop: false)
            return false
        }
    }

    func pause() {
        queue.async { [weak self] in
            guard let self else { return }
            self.paused = true
            self.gateLock.withLock { self.pendingPixelBuffer = nil }
        }
    }

    func resume() {
        queue.async { [weak self] in self?.paused = false }
    }

    func stop() {
        gateLock.withLock {
            running = false
            pendingPixelBuffer = nil
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.closeConnection(sendStop: true)
            self.encoder = nil
            self.onStatus?("stopped", NiuCL("扩展 Wi-Fi 输出已停止。"))
        }
    }

    private func retryPhoneConnect(code: Int32) -> Bool {
        guard runningNow, let deadline = phoneConnectDeadline else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        let left = deadline - now
        if left <= 0 {
            terminalFailure = true
            onStatus?("error", NiuPhoneHotspotTcpWait.timeoutMessage)
            return false
        }
        let gap = min(NiuPhoneHotspotTcpWait.gap(afterFailure: phoneConnectFailedAttempts), left)
        phoneConnectFailedAttempts += 1
        nextConnectAt = now + gap
        let elapsed = NiuPhoneHotspotTcpWait.budget - left
        onStatus?("waiting", NiuPhoneHotspotTcpWait.status(attempt: phoneConnectAttempt, elapsed: elapsed,
                                                          remaining: left, retrying: true,
                                                          gap: gap, address: nil) + " · errno=\(code)")
        if phonePeers.attempts >= 4 {
            retryPhoneTarget(deadline: deadline, retryAt: nextConnectAt)
        }
        return false
    }

    private func failPhoneConnect(_ error: Error?) -> Bool {
        terminalFailure = true
        let wrapped = error ?? NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        onStatus?("error", NiuPhoneHotspotTcpWait.nonTransientMessage(wrapped))
        return false
    }

    private func ensureConnection(now: TimeInterval) -> Bool {
        if descriptor >= 0 { return true }
        if terminalFailure || !runningNow { return false }
        guard now >= nextConnectAt else { return false }
        let destination = phoneTarget ?? configuration.targetAddress
        let phone = phoneHotspotRuntime
        let remaining: TimeInterval
        let connectTimeoutSeconds: TimeInterval
        if phone {
            if phoneConnectDeadline == nil {
                phoneConnectDeadline = now + NiuPhoneHotspotTcpWait.budget
            }
            guard let deadline = phoneConnectDeadline else { return false }
            remaining = deadline - now
            if remaining <= 0 {
                terminalFailure = true
                onStatus?("error", NiuPhoneHotspotTcpWait.timeoutMessage)
                return false
            }
            phoneConnectAttempt += 1
            phonePeers.attempts += 1
            let elapsed = NiuPhoneHotspotTcpWait.budget - remaining
            onStatus?("waiting", NiuPhoneHotspotTcpWait.status(attempt: phoneConnectAttempt,
                                                              elapsed: elapsed, remaining: remaining,
                                                              retrying: false, gap: 0, address: nil))
            connectTimeoutSeconds = NiuPhoneHotspotTcpWait.connectTimeout(remaining: remaining, attempt: phoneConnectAttempt)
        } else {
            nextConnectAt = now + 2.0
            guard connectAttempts < 30 else {
                onStatus?("error", NiuCL("扩展 Wi-Fi 连续 30 次连接失败，已停止重试。"))
                return false
            }
            connectAttempts += 1
            remaining = 0
            connectTimeoutSeconds = 1.5
        }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            if phone { return failPhoneConnect(nil) }
            return false
        }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        if !configuration.localAddress.isEmpty {
            var local = sockaddr_in()
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            local.sin_family = sa_family_t(AF_INET)
            local.sin_port = 0
            if inet_pton(AF_INET, configuration.localAddress, &local.sin_addr) != 1 {
                Darwin.close(fd)
                if phone { return failPhoneConnect(nil) }
                onStatus?("error", NiuCL("扩展 Wi-Fi 本机地址无效 {1}", [String(describing: (configuration.localAddress))]))
                return false
            }
            let bindResult = withUnsafePointer(to: &local) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    Darwin.bind(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindResult != 0 {
                let code = errno
                Darwin.close(fd)
                if phone {
                    if NiuPhoneHotspotTcpWait.isTransientErrno(code) { return retryPhoneConnect(code: code) }
                    return failPhoneConnect(NSError(domain: NSPOSIXErrorDomain, code: Int(code)))
                }
                onStatus?("error", NiuCL("扩展 Wi-Fi 无法绑定本机地址 {1}；请保持该网络可用。", [String(describing: (configuration.localAddress))]))
                return false
            }
        }
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = NiuBroadcastWire.port.bigEndian
        guard inet_pton(AF_INET, destination, &remote.sin_addr) == 1 else {
            Darwin.close(fd)
            if phone { return failPhoneConnect(nil) }
            onStatus?("error", NiuCL("扩展 Wi-Fi 仪表地址无效：{1}", [String(describing: (destination))]))
            return false
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let connectResult = withUnsafePointer(to: &remote) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.connect(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectResult != 0 {
            if errno != EINPROGRESS {
                let code = errno
                Darwin.close(fd)
                if phone {
                    if NiuPhoneHotspotTcpWait.isTransientErrno(code) { return retryPhoneConnect(code: code) }
                    return failPhoneConnect(NSError(domain: NSPOSIXErrorDomain, code: Int(code)))
                }
                onStatus?("error", NiuCL("扩展 Wi-Fi 无法连接仪表 {1}:{2}", [String(describing: (destination)), String(describing: (NiuBroadcastWire.port))]))
                return false
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let timeoutMs = Int32(max(1, min(60_000, connectTimeoutSeconds * 1000)))
            let result = poll(&pfd, 1, timeoutMs)
            guard result > 0 else {
                let code = result == 0 ? ETIMEDOUT : errno
                Darwin.close(fd)
                if phone { return retryPhoneConnect(code: code) }
                onStatus?("error", NiuCL("扩展 Wi-Fi 连接仪表超时 {1}:{2}", [String(describing: (destination)), String(describing: (NiuBroadcastWire.port))]))
                return false
            }
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            if getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) != 0 { socketError = errno }
            if socketError != 0 {
                Darwin.close(fd)
                if phone {
                    if NiuPhoneHotspotTcpWait.isTransientErrno(socketError) { return retryPhoneConnect(code: socketError) }
                    return failPhoneConnect(NSError(domain: NSPOSIXErrorDomain, code: Int(socketError)))
                }
                onStatus?("error", NiuCL("扩展 Wi-Fi 连接仪表失败（errno {1}）", [String(describing: (socketError))]))
                return false
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        descriptor = fd
        startAcknowledged = false
        startRefused = nil
        waitingForStartAck = false
        ackStartedAt = 0
        frameIndex = 0 // 重连后首帧强制关键帧
        lastEncodedAt = -Double.infinity
        lastWriteAt = now
        lastValidReplyAt = ProcessInfo.processInfo.systemUptime
        lastHeartbeatAt = lastValidReplyAt
        phoneConnectFailedAttempts = 0
        phoneConnectAttempt = 0
        nextConnectAt = 0
        readerGeneration += 1
        let generation = readerGeneration
        let rx = dup(fd)
        if rx >= 0 {
            readDescriptor = rx
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.readReplies(fd: rx, generation: generation)
            }
        }
        do {
            if doubleStart {
                try write(NiuBroadcastWire.handshake)
                waitingForStartAck = true
                onStatus?("waiting", NiuCL("已连接 TCP 11119，正在握手并启动仪表…"))
                schedulePhoneStart(generation: generation, second: false)
            } else if configuration.strictStart {
                try write(NiuBroadcastWire.start)
                waitingForStartAck = true
                ackStartedAt = ProcessInfo.processInfo.systemUptime
                lastWriteAt = now
                connectAttempts = 0
                onStatus?("waiting", NiuCL("扩展 Wi-Fi 已连接 {1}:{2}，等待仪表确认导航启动…", [String(describing: (destination)), String(describing: (NiuBroadcastWire.port))]))
            } else {
                try write(NiuBroadcastWire.handshake)
                Thread.sleep(forTimeInterval: 0.35)
                guard runningNow else { closeConnection(sendStop: false); return false }
                try write(NiuBroadcastWire.start)
                lastWriteAt = ProcessInfo.processInfo.systemUptime
                waitingForStartAck = false
                connectAttempts = 0
                onStatus?("live", NiuCL("扩展 Wi-Fi 已连接 {1} → {2}:{3}，开始发送画面（兼容模式未等待启动 ACK）", [String(describing: (configuration.localAddress)), String(describing: (destination)), String(describing: (NiuBroadcastWire.port))]))
            }
            return true
        } catch {
            closeConnection(sendStop: false)
            onStatus?("error", NiuCL("扩展 Wi-Fi 启动写入失败：{1}", [String(describing: (error.localizedDescription))]))
            if phone { terminalFailure = true }
            return false
        }
    }

    /// Leave the serial queue free for replies and cancellation during both gaps.
    private func schedulePhoneStart(generation: Int, second: Bool) {
        let delay = second ? NiuPhoneHotspotStartSequence.repeatDelay : NiuPhoneHotspotStartSequence.handshakeDelay
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.runningNow, !self.terminalFailure, self.readerGeneration == generation,
                  self.descriptor >= 0, self.startRefused == nil else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if second, self.phoneStart?.takeSecondStart(at: now) != true { return }
            do {
                try self.write(NiuBroadcastWire.start)
                self.lastWriteAt = ProcessInfo.processInfo.systemUptime
                if !second {
                    self.ackStartedAt = self.lastWriteAt
                    self.phoneStart = NiuPhoneHotspotStartSequence(firstStartAt: self.lastWriteAt)
                    self.schedulePhoneStart(generation: generation, second: true)
                }
                NSLog("手机热点 ReplayKit 已发送 05/07（%d/2）", second ? 2 : 1)
            } catch {
                self.terminalFailure = true
                self.closeConnection(sendStop: false)
                self.onStatus?("error", NiuCL("扩展 Wi-Fi 启动写入失败：{1}", [String(describing: (error.localizedDescription))]))
            }
        }
    }

    private func write(_ data: Data) throws {
        guard descriptor >= 0 else {
            throw NSError(domain: "NiuBroadcastWifi", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: NiuCL("未连接")])
        }
        let sent = data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            var total = 0
            while total < data.count {
                let result = Darwin.send(descriptor, base.advanced(by: total), data.count - total, 0)
                if result <= 0 { return result }
                total += result
            }
            return total
        }
        guard sent == data.count else {
            throw NSError(domain: "NiuBroadcastWifi", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: NiuCL("TCP 写入不完整或连接已断开")])
        }
    }

    /// 持续解析仪表回包：严格模式仅 06/07 状态 0 才允许发送视频，并处理拒绝/断连/心跳。
    private func readReplies(fd: Int32, generation: Int) {
        var buffer = Data()
        while true {
            let alive: Bool = queue.sync { self.readerGeneration == generation && self.descriptor >= 0 }
            guard alive else { break }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let polled = poll(&pfd, 1, 200)
            if polled < 0 { break }
            if polled == 0 { continue }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let received = Darwin.recv(fd, &chunk, chunk.count, 0)
            if received <= 0 { break }
            buffer.append(contentsOf: chunk[0..<received])
            while buffer.count >= 4 {
                let bytes = [UInt8](buffer)
                guard bytes[0] == 0x5a, bytes[1] == 0xa5 else {
                    buffer.removeFirst()
                    continue
                }
                let declared = Int(bytes[2]) << 8 | Int(bytes[3])
                guard declared >= (self.phoneHotspotRuntime ? 5 : 6), declared <= 4096 else {
                    buffer.removeFirst()
                    continue
                }
                guard buffer.count >= 4 + declared else { break }
                let frame = Data(buffer.prefix(4 + declared))
                buffer.removeFirst(4 + declared)
                queue.async { [weak self] in
                    self?.handleReply(frame, generation: generation)
                }
            }
        }
        queue.async { [weak self] in
            guard let self, self.readerGeneration == generation, self.descriptor >= 0 else { return }
            if self.startRefused == nil {
                self.onStatus?("error", NiuCL("仪表连接已断开（未收到结束确认），等待下一帧重试。"))
            }
            self.closeConnection(sendStop: false)
        }
    }

    private func handleReply(_ frame: Data, generation: Int) {
        guard readerGeneration == generation else { return }
        let bytes = [UInt8](frame)
        guard bytes.count >= (phoneHotspotRuntime ? 9 : 10), bytes[0] == 0x5a, bytes[1] == 0xa5, bytes.last == 0x96 else { return }
        let declared = Int(bytes[2]) << 8 | Int(bytes[3])
        guard declared == bytes.count - 4 else { return }
        let checksumOffset = bytes.count - 3
        let checksum = UInt16(bytes[checksumOffset]) << 8 | UInt16(bytes[checksumOffset + 1])
        let crcValid = checksum == NiuBroadcastWire.crc16(frame.prefix(checksumOffset))
        let type = bytes[4], subtype = bytes[5], sequence: UInt8 = declared == 5 ? 0 : bytes[6]
        if declared == 5 && (type != 6 || (subtype != 7 && subtype != 9)) { return }
        let payloadEnd = bytes.count - 3
        let receivedAt = ProcessInfo.processInfo.systemUptime
        if configuration.responseLogging == true, receivedAt - lastReplyLogAt >= 1 {
            lastReplyLogAt = receivedAt
            NSLog("小牛 ReplayKit 回包 %02x/%02x 长度 %ld CRC %d", Int(type), Int(subtype), bytes.count, crcValid ? 1 : 0)
        }
        // 06/09 可在 06/07 之前先到；只刷新有效回包时间，绝不作为启动成功。
        if type == 0x06, subtype == 0x09, sequence == 0 || phoneHotspotRuntime {
            if (sequence == 0 && bytes.count == 14) || crcValid {
                let now = ProcessInfo.processInfo.systemUptime
                lastReplyAt = now
                lastValidReplyAt = now
            }
            return
        }
        guard crcValid else { return }
        if type == 0x06, subtype == 0x07, sequence == 0 || phoneHotspotRuntime,
           payloadEnd - 7 == 1 || (phoneHotspotRuntime && declared <= 6) {
            if doubleStart && (phoneStart == nil || startRefused != nil) { return }
            let status: UInt8 = declared <= 6 ? 0 : bytes[7]
            let now = ProcessInfo.processInfo.systemUptime
            if status == 0 {
                if doubleStart {
                    guard now < ackStartedAt + NiuPhoneHotspotStartSequence.ackTimeout else { return }
                    phoneStart?.confirm(at: now)
                }
                guard !startAcknowledged else { return }
                phoneConnectDeadline = nil
                phonePeers = NiuPhoneHotspotPeers()
                startAcknowledged = true
                startRefused = nil
                waitingForStartAck = false
                lastReplyAt = now
                lastValidReplyAt = now
                onStatus?("waiting", NiuCL("仪表已确认导航启动，正在准备首帧。"))
            } else {
                startRefused = status
                waitingForStartAck = false
                terminalFailure = true
                closeConnection(sendStop: false)
                onStatus?("error", NiuCL("启动确认失败：仪表拒绝导航启动（06/07 状态 {1}），未报告出画。", [String(describing: (status))]))
            }
        }
    }

    private func closeConnection(sendStop: Bool) {
        phoneStart = nil
        readerGeneration += 1
        let rx = readDescriptor
        readDescriptor = -1
        if rx >= 0 {
            Darwin.shutdown(rx, SHUT_RDWR)
            Darwin.close(rx)
        }
        guard descriptor >= 0 else { return }
        let fd = descriptor
        descriptor = -1
        frameIndex = 0 // 下次连接强制发送关键帧
        if sendStop {
            _ = NiuBroadcastWire.end.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.send(fd, base, NiuBroadcastWire.end.count, 0)
            }
        }
        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
        waitingForStartAck = false
        startAcknowledged = false
    }
}
