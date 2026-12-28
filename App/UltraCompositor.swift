import Foundation
import CoreImage
import CoreMedia
import CoreVideo

/// Two independent prediction chains feed a bounded, latest-frame compositor.
/// Only the browser needs Annex B. Separate mode reuses the decoded main frame for the phone.
final class UltraCompositor: @unchecked Sendable {
    private let main = ClusterBluetoothDecoder()
    private let instruments = ClusterBluetoothDecoder()
    var instrumentDecodedAt: TimeInterval? { instruments.ultraDecodedAt }
    func rebuildInstrumentOnKey() { instruments.requestUltraRebuild() }
    private let worker = DispatchQueue(label: "CarWithin.ultra.render", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    // Keep background output independent of foreground GPU availability.
    private lazy var softwareContext = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
    private var softwareRendering = false
    private let cluster: CarPlayClusterSession
    private let dashboard: UltraDashboard
    let browser: Bool
    private var timer: DispatchSourceTimer?
    private var encoder: H264Encoder?
    private var encoderEpoch = 0
    private var separateOutput = false
    private var lastKey = -Double.infinity
    private var lastOutput = -Double.infinity
    private var lastPhoneOutput = -Double.infinity
    private var previousPhone: CVPixelBuffer?
    private var previousMain: CVPixelBuffer?
    private var previousCluster: CVPixelBuffer?
    private var previousView: UltraView?
    private var previousCard: UInt64?
    private var previousTrack: UltraTrack?
    private var musicCard = UltraMusicCard()
    private var previousDrawing: UltraDashboard.Drawing?
    private var overlay: CIImage?
    private var scene: ManagedInstrumentScene?
    private var previousScene: CIImage?
    private var previousSource: UltraOverlaySource?
    private var recovery = UltraManagedFallback()
    private var recovering = false
    var onSceneStatus: ((String) -> Void)?
    var onCenterFrame: ((Double?, UltraCenterSample?) -> Void)? {
        didSet {
            main.centerPicture = { [weak self] buffer, seconds in
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let measure = self.probeLock.withLock { () -> Bool in
                    guard now - self.lastProbe >= 0.6 else { return false }
                    self.lastProbe = now
                    return true
                }
                self.onCenterFrame?(seconds, measure ? Self.sample(buffer) : nil)
            }
        }
    }
    private let probeLock = NSLock()
    private var lastProbe = -Double.infinity

    // Sparse luma statistics before compositing. Never copy or log pixels.
    private static func sample(_ buffer: CVPixelBuffer, region: CGRect? = nil) -> UltraCenterSample? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let pitch = CVPixelBufferGetBytesPerRow(buffer)
        var sample = UltraCenterSample()
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        let box = full.intersection(region ?? full)
        guard !box.isEmpty else { return nil }
        let dx = max(1, Int(box.width) / 48), dy = max(1, Int(box.height) / 18)
        for y in stride(from: Int(box.minY) + dy / 2, to: Int(box.maxY), by: dy) {
            let row = base.advanced(by: y * pitch)
            for x in stride(from: Int(box.minX) + dx / 2, to: Int(box.maxX), by: dx) {
                let p = row.advanced(by: x * 4)
                let weighted = 29 * Int(p[0]) + 150 * Int(p[1]) + 77 * Int(p[2])
                sample.add(weighted >> 8)
            }
        }
        return sample
    }
    private var nextMapProbe: TimeInterval = 0
    private var lastMapReport: String?

    // Sample pre-composition video 111 only. Never replace map pixels or request
    // another stream based on brightness. Flat video is not proof of a missing map.
    private func inspectMap(_ panel: CVPixelBuffer?, layout: UltraLayout, now: TimeInterval) {
        guard now >= nextMapProbe else { return }
        nextMapProbe = now + 2
        let zone = layout.mapRect
        let size = "\(Int(zone.minX)),\(Int(zone.minY)) \(Int(zone.width))×\(Int(zone.height))"
        var source = "—", luminance = "—", condition = "no-frame"
        if let panel {
            let w = CVPixelBufferGetWidth(panel), h = CVPixelBufferGetHeight(panel)
            source = "\(w)×\(h)"
            let region: CGRect? = w == 1920 && h == 720 ? zone : nil
            if let probe = Self.sample(panel, region: region) {
                luminance = "\(probe.minimum)…\(probe.maximum)"
                condition = probe.blank ? "flat" : "varied"
            } else {
                condition = "unmeasured"
            }
        }
        let key = [layout.name, size, source, condition].joined(separator: "/")
        guard lastMapReport != key else { return }
        lastMapReport = key
        onSceneStatus?(CWL("Ultra 111 地图采样，布局 {1}，窗口 {2}，视频 {3}，亮度 {4}，状态 {5}。",
                           [layout.name, size, source, luminance, condition]))
    }

    private var force = true
    private var failed = false
    // Set once before start. Output callbacks run off the media queue.
    var onPhoneFrame: ((CVPixelBuffer) -> Void)?
    var onFrame: ((CVPixelBuffer, UltraView, Bool, UltraMusicPanel?) -> Void)?
    var onPacket: ((Data) -> Void)?
    var onFailure: (() -> Void)?
    var requestKey: ((Bool) -> Void)?

    init(cluster: CarPlayClusterSession, dashboard: UltraDashboard, browser: Bool) {
        self.cluster = cluster
        self.dashboard = dashboard
        self.browser = browser
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: worker)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(3))
        timer.setEventHandler { [weak self] in autoreleasepool { self?.render() } }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        worker.async { [self] in
            resetEncoder()
            previousPhone = nil
            previousMain = nil
            previousCluster = nil
            previousTrack = nil
            musicCard = UltraMusicCard()
            overlay = nil
            scene = nil
            previousScene = nil
        }
    }

    func refresh() { worker.async { [weak self] in self?.force = true } }

    func setDiagnostics(_ log: @escaping (Int, String) -> Void) {
        main.diagnostic = { log(110, $0) }
        instruments.diagnostic = { log(111, $0) }
    }

    func receive(_ data: Data, codec: VideoCodec, map: Bool, key: Bool, senderTime: Int64?) {
        let decoder = map ? instruments : main
        decoder.append(data, keyframe: key, ultraCodec: codec, senderTime: senderTime) { [weak self] in self?.requestKey?(map) }
    }

    func end(map: Bool) {
        (map ? instruments : main).reset()
        refresh()
    }

    private func fit(_ image: CIImage, in box: CGRect) -> CIImage {
        let scale = min(box.width / image.extent.width, box.height / image.extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return scaled.transformed(by: CGAffineTransform(translationX: box.midX - scaled.extent.midX,
                                                        y: box.midY - scaled.extent.midY))
    }

    private func render() {
        let center = main.frame, panel = instruments.frame
        let requested = dashboard.view
        let inactive = dashboard.useSoftwareRendering
        if softwareRendering != inactive {
            softwareRendering = inactive
            force = true
            onSceneStatus?(inactive ? CWL("Ultra 已切换后台软件合成。") : CWL("Ultra 已恢复前台合成。"))
        }
        if separateOutput != (requested == .separate) {
            separateOutput = requested == .separate
            if browser { resetEncoder() }
            force = true
        }
        let now = ProcessInfo.processInfo.systemUptime
        // The phone is independent of instrument readiness and refresh rate.
        // A main-only update must not trigger another encode of a static dial.
        if requested == .separate {
            if let center, previousPhone !== center || now - lastPhoneOutput >= 1 {
                onPhoneFrame?(center)
                previousPhone = center
                lastPhoneOutput = now
            }
        } else {
            previousPhone = nil
        }
        var drawing = requested == .main ? nil : dashboard.drawing
        let candidate = requested != .main && dashboard.attempt == .managed ? dashboard.selection : nil
        if let candidate { inspectMap(panel, layout: candidate.layout, now: now) }
        let fallback = recovery.active(at: now, eligible: candidate != nil, synchronized: drawing != nil,
                                       main: center != nil, cluster: panel != nil)
        if fallback != recovering {
            recovering = fallback
            if fallback, let candidate {
                onSceneStatus?(CWL("DPManaged 本机接管仪表，布局 {1}，同步 {2}，视频 111 {3}。继续等待手机。",
                                   [candidate.layout.name, drawing == nil ? "0" : "1", panel == nil ? "0" : "1"]))
            } else if drawing != nil && panel != nil && candidate != nil {
                onSceneStatus?(CWL("DPManaged 仪表同步和视频已就绪，结束本机接管。"))
            }
        }
        if fallback, drawing == nil, let candidate {
            drawing = dashboard.drawing(for: candidate)
        }
        // Warm the scene in parallel with the phone handshake. Keep live video
        // visible, but do not publish the warmup as a synchronized instrument.
        var native: CIImage?
        var failedScene = false
        if let candidate, let theme = dashboard.theme {
            if scene == nil { scene = ManagedInstrumentScene(theme: theme) }
            let input = drawing ?? dashboard.drawing(for: candidate)
            if let result = scene?.latest(input, now: now, log: onSceneStatus) {
                native = result.frame
                failedScene = result.failed
            }
        } else if scene != nil {
            scene = nil
        }
        let source = UltraOverlaySource.resolve(managed: dashboard.attempt == .managed,
                                                frame: native != nil, failed: failedScene)
        let local = dashboard.attempt == .local && drawing != nil
        let hasPanel = panel != nil || (fallback && source != .waiting)
        guard let view = dashboard.attempt.resolvedView(requested, main: center != nil, cluster: hasPanel,
                                                        hasLayout: drawing != nil) else { return }
        let clusterVideo = panel ?? (local && view != .separate ? center : nil)
        let track = view == .main || drawing == nil ? nil : cluster.currentTrack()
        let card = view == .main || track != nil ? nil : cluster.layer()
        let changed = previousView != view || drawing != previousDrawing ||
                      previousScene !== native || previousSource != source
        guard force || changed || track != previousTrack || previousCard != card?.revision ||
              ((view == .main || view == .pair) && previousMain !== center) || (view != .main && previousCluster !== clusterVideo) ||
              now - lastOutput >= 1 else { return }

        let compact = view == .pair && !browser
        let width = compact ? 1280 : 1920, height = compact ? 960 : 720
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let pairWidth: CGFloat = browser ? 960 : 1280
        let lower = CGRect(x: bounds.midX - pairWidth / 2, y: 0, width: pairWidth, height: bounds.height / 2)
        let full = CGRect(x: 0, y: 0, width: 1920, height: 720)
        var canvas = CIImage(color: .black).cropped(to: bounds)
        if view == .main || view == .pair, let center {
            let box = view == .pair ? lower : bounds
            canvas = fit(CIImage(cvPixelBuffer: center), in: box).composited(over: canvas)
        }
        if changed {
            switch source {
            case .factory: overlay = drawing == nil ? nil : native
            case .local: overlay = drawing.flatMap { dashboard.render($0) }
            case .waiting: overlay = nil
            }
            previousSource = source
            previousScene = native
        }
        var musicPanel: UltraMusicPanel?
        if view != .main, clusterVideo != nil || fallback || local {
            var map = clusterVideo.map { CIImage(cvPixelBuffer: $0) } ?? CIImage(color: .black).cropped(to: full)
            if local, panel != nil, let drawing {
                let crop = drawing.selection.layout.localMapCrop(map.extent, mode: cluster.mode)
                if crop != map.extent { map = map.cropped(to: crop) }
            }
            var video = full
            if let drawing {
                let zone = drawing.selection.layout.mapRect
                video = CGRect(x: zone.minX, y: 720 - zone.maxY, width: zone.width, height: zone.height)
            }
            // Full-size phone layers already have the map positioned by uiSync.
            // A zone-sized layer instead needs placement in the package's coordinates.
            let target = !local && map.extent.size == full.size ? full : video
            var picture = fit(map, in: target).composited(over: CIImage(color: .black)).cropped(to: full)
            if let overlay { picture = overlay.composited(over: picture) }
            if let music = musicCard.image(for: track, in: video) {
                musicPanel = UltraMusicPanel(extent: music.extent)
                picture = music.composited(over: picture)
            } else if let card {
                picture = card.composite(over: picture, in: video)
            }
            let box = view == .pair ? lower.offsetBy(dx: 0, dy: lower.height) : bounds
            canvas = fit(picture, in: box).composited(over: canvas)
        }

        var result: CVPixelBuffer?
        let options: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
                                        kCVPixelBufferMetalCompatibilityKey: true]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  options as CFDictionary, &result) == kCVReturnSuccess, let result else {
            reportFailure()
            return
        }
        let renderer = softwareRendering ? softwareContext : context
        renderer.render(canvas.cropped(to: bounds), to: result)
        guard dashboard.view == requested else { force = true; return }
        onFrame?(result, view, drawing != nil && overlay != nil, musicPanel)
        if browser {
            let key = force || view != previousView || now - lastKey >= 1
            encode(result, width: width, height: height, key: key, now: now)
        }
        previousView = view
        previousTrack = track
        previousCard = card?.revision
        previousDrawing = drawing
        previousMain = center
        previousCluster = clusterVideo
        lastOutput = now
        force = false
    }

    private func resetEncoder() {
        encoderEpoch &+= 1
        encoder?.invalidate()
        encoder = nil
        lastKey = -.infinity
    }

    private func reportFailure() {
        if !failed { failed = true; onFailure?() }
    }

    private func encode(_ image: CVPixelBuffer, width: Int, height: Int, key: Bool, now: Double) {
        do {
            if encoder == nil {
                let epoch = encoderEpoch
                encoder = try H264Encoder(width: width, height: height, fps: 30, bitrate: 8_000_000,
                                          keyframeInterval: 30) { [weak self] result in
                    self?.worker.async { [weak self] in
                        guard let self, self.encoderEpoch == epoch,
                              (self.dashboard.view == .separate) == self.separateOutput else { return }
                        switch result {
                        case .success(let frame):
                            self.failed = false
                            self.onPacket?(frame.data)
                        case .failure(let error):
                            if case H264EncoderError.frameDropped = error {
                                self.force = true
                            } else {
                                self.resetEncoder()
                                self.reportFailure()
                            }
                        }
                    }
                }
            }
            try encoder?.encode(image, presentationTime: CMTime(seconds: now, preferredTimescale: 90000),
                                forceKeyframe: key)
            if key { lastKey = now }
        } catch {
            resetEncoder()
            reportFailure()
        }
    }
}


/// Only the DPManaged cluster owns a scene. At most one render is
/// outstanding. A late result can never be shown for a different layout.
private final class ManagedInstrumentScene: @unchecked Sendable {
    private let queue = DispatchQueue(label: "CarWithin.ultra.scene", qos: .userInitiated)
    private let lock = NSLock()
    private let theme: UltraTheme
    private var pending = false
    private var latestChoice: UltraSelection?
    private var image: CIImage?
    private var failed = false
    private var lastRequest = -Double.infinity

    // Confined to queue.
    private var current: UltraSelection?
    private var vm: UltraScene?
    private var began = 0.0
    private var published = false
    private var lastDrawing: UltraDashboard.Drawing?
    private var reportedInputs: [String]?
    private var lastReport = -Double.infinity
    private var refreshUntil = 0.0
    private var lastDraw = 0.0
    private var emptySince: Double?

    init(theme: UltraTheme) { self.theme = theme }

    func latest(_ drawing: UltraDashboard.Drawing, now: Double,
                log: ((String) -> Void)?) -> (frame: CIImage?, failed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let same = latestChoice == drawing.selection
        let cached = (frame: same ? image : nil, failed: same && failed)
        guard !pending, !same || (!failed && now - lastRequest >= 0.075) else { return cached }
        pending = true
        lastRequest = now
        queue.async { [weak self] in
            guard let self else { return }
            autoreleasepool { self.update(drawing, log: log) }
        }
        return cached
    }

    private func update(_ drawing: UltraDashboard.Drawing, log: ((String) -> Void)?) {
        do {
            let result = try render(drawing, log: log)
            lock.withLock {
                if latestChoice != drawing.selection || result != nil { image = result }
                latestChoice = drawing.selection
                failed = false
                pending = false
            }
        } catch {
            vm = nil
            current = nil
            let reason = (error as? UltraScene.Failure).map { String(describing: $0) } ?? "archive"
            log?(CWL("DPManaged 自绘回退（{1}）。请检查原始 ZIP 和主题版本。", [reason]))
            lock.withLock {
                latestChoice = drawing.selection
                image = nil
                failed = true
                pending = false
            }
        }
    }

    fileprivate func render(_ drawing: UltraDashboard.Drawing, log: ((String) -> Void)?,
                            warmup: Bool = false) throws -> CIImage? {
        let selection = drawing.selection
        if current != selection {
            vm = nil
            vm = try theme.openScene(selection, speedScale: drawing.speedScale)
            current = selection
            published = false
            emptySince = nil
            began = ProcessInfo.processInfo.systemUptime
            refreshUntil = began + 3
        }
        guard let vm else { throw UltraScene.Failure.startup }
        let now = ProcessInfo.processInfo.systemUptime
        let layers = try vm.tick(now - began, drawing.values, dial: drawing.rightGauge, options: drawing.options)
        if warmup { return nil }
        // Startup initially produces only backing layers. Never replace a
        // usable dashboard with an empty or stalled animation.
        guard layers >= 8 else {
            if let emptySince, now - emptySince > 2 { throw UltraScene.Failure.paint }
            if emptySince == nil { emptySince = now }
            return nil
        }
        emptySince = nil
        if lastDrawing != drawing {
            lastDrawing = drawing
            refreshUntil = max(refreshUntil, now + 0.6)
        }
        if published && now > refreshUntil && now - lastDraw < 0.5 { return nil }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: nil, width: 1920, height: 720, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)
        else { throw UltraScene.Failure.paint }
        ctx.translateBy(x: 0, y: 720)
        ctx.scaleBy(x: 1, y: -1)
        try vm.draw(in: ctx)
        let window = selection.layout.mapRect
        // MapsMedia uses the entire video as a background under persistent gauges.
        if window.width < 1920 || window.height < 720 { ctx.clear(window) }
        // A nonempty layer tree can still be clipped down to a transparent
        // canvas. Check the BGRA alpha channel before replacing the fallback.
        ctx.flush()
        guard let pixels = ctx.data?.assumingMemoryBound(to: UInt8.self) else { throw UltraScene.Failure.paint }
        var coverage = 0
        for y in stride(from: 4, to: 720, by: 8) {
            let row = pixels.advanced(by: y * ctx.bytesPerRow)
            for x in stride(from: 4, to: 1920, by: 8) where row[x * 4 + 3] > 16 {
                coverage += 1
            }
            if coverage >= 32 { break }
        }
        guard coverage >= 32 else {
            if now - began < 2 { return nil }
            throw UltraScene.Failure.paint
        }
        UltraDashboard.drawInstruments(drawing, in: ctx, native: true)
        if let log, now - lastReport >= 3 {
            let v = drawing.values
            let flags = [v.kmh != nil, v.charge != nil, v.front != nil, v.rear != nil].map { $0 ? "1" : "0" }
            if flags != reportedInputs {
                reportedInputs = flags
                lastReport = now
                log(CWL("DPManaged 实时数据可用性，速度 {1}，电量映射油量 {2}，前轮胎压 {3}，后轮胎压 {4}。", flags))
            }
        }
        guard let cg = ctx.makeImage() else { throw UltraScene.Failure.paint }
        lastDraw = now
        if !published {
            log?(CWL("DPManaged 原厂 Luau 场景已出画，布局 {1}，配色 {2}，可见图层 {3}。",
                     [selection.layout.name, selection.palette.id, String(layers)]))
            published = true
        }
        return CIImage(cgImage: cg)
    }
}


/// A preview has a short-lived VM and synthetic readings. It never starts
/// location services, opens a projection, or sends a command to the phone.
actor UltraThemePreviewRenderer {
    static let shared = UltraThemePreviewRenderer()
    private let context = CIContext(options: [.cacheIntermediates: false])

    func snapshot(theme: UltraTheme, selection: UltraSelection, managed: Bool,
                  options: UltraDisplayOptions, speedScale: UltraSpeedScale) async -> (CGImage, Bool)? {
        guard !Task.isCancelled else { return nil }
        let values = UltraReadings(kmh: 42, charge: 86, range: 98, front: 2.3, rear: 2.4, powerWatts: 950,
                                    frontC: 24, rearC: 32, batteryC: 34, mosC: 38, weatherC: 17, weatherCode: 2)
        let drawing = UltraDashboard.Drawing(selection: selection, values: values, options: options, speedScale: speedScale)
        if managed && theme.archiveID != nil {
            let instrument = ManagedInstrumentScene(theme: theme)
            do {
                // Run the opening fade without rasterizing each intermediate frame.
                for step in 0..<36 {
                    if step > 0 { try await Task.sleep(nanoseconds: 33_000_000) }
                    try Task.checkCancellation()
                    if let frame = try instrument.render(drawing, log: nil, warmup: step < 21),
                       let image = frame.cgImage ?? context.createCGImage(frame, from: frame.extent) {
                        return (image, true)
                    }
                }
            } catch { /* Use the same fallback as the live compositor. */ }
        }
        guard !Task.isCancelled, let frame = UltraDashboard.render(drawing, theme: theme),
              let image = frame.cgImage ?? context.createCGImage(frame, from: frame.extent) else { return nil }
        return (image, false)
    }
}
