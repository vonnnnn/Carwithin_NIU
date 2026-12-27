import Foundation
import CoreImage
import CoreMedia
import CoreVideo

/// Two independent prediction chains feed a bounded, latest-frame compositor.
/// Only the browser needs Annex B. Other sinks consume the same uncompressed frame.
final class UltraCompositor: @unchecked Sendable {
    private let main = ClusterBluetoothDecoder()
    private let instruments = ClusterBluetoothDecoder()
    private let worker = DispatchQueue(label: "CarWithin.ultra.render", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let cluster: CarPlayClusterSession
    private let dashboard: UltraDashboard
    let browser: Bool
    private var timer: DispatchSourceTimer?
    private var encoder: H264Encoder?
    private var encoderEpoch = 0
    private var lastKey = -Double.infinity
    private var lastOutput = -Double.infinity
    private var previousMain: CVPixelBuffer?
    private var previousCluster: CVPixelBuffer?
    private var previousView: UltraView?
    private var previousCard: UInt64?
    private var previousDrawing: UltraDashboard.Drawing?
    private var overlay: CIImage?
    private var force = true
    private var failed = false
    // Set once before start. Output callbacks run off the media queue.
    var onFrame: ((CVPixelBuffer, UltraView, Bool) -> Void)?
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
            previousMain = nil
            previousCluster = nil
            overlay = nil
        }
    }

    func refresh() { worker.async { [weak self] in self?.force = true } }

    func setDiagnostics(_ log: @escaping (Int, String) -> Void) {
        main.diagnostic = { log(110, $0) }
        instruments.diagnostic = { log(111, $0) }
    }

    func receive(_ data: Data, codec: VideoCodec, map: Bool, key: Bool) {
        let decoder = map ? instruments : main
        decoder.append(data, keyframe: key, ultraCodec: codec) { [weak self] in self?.requestKey?(map) }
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
        guard let view = dashboard.view.resolved(main: center != nil, cluster: panel != nil) else { return }
        let drawing = view == .main ? nil : dashboard.drawing
        let card = view == .main ? nil : cluster.layer()
        let now = ProcessInfo.processInfo.systemUptime
        let changed = previousView != view || drawing != previousDrawing
        guard force || changed || previousCard != card?.revision ||
              (view != .cluster && previousMain !== center) || (view != .main && previousCluster !== panel) ||
              now - lastOutput >= 1 else { return }

        let compact = view == .pair && !browser
        let width = compact ? 1280 : 1920, height = compact ? 960 : 720
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let pairWidth: CGFloat = browser ? 960 : 1280
        let lower = CGRect(x: bounds.midX - pairWidth / 2, y: 0, width: pairWidth, height: bounds.height / 2)
        let full = CGRect(x: 0, y: 0, width: 1920, height: 720)
        var canvas = CIImage(color: .black).cropped(to: bounds)
        if view != .cluster, let center {
            let box = view == .pair ? lower : bounds
            canvas = fit(CIImage(cvPixelBuffer: center), in: box).composited(over: canvas)
        }
        if drawing != previousDrawing { overlay = drawing.flatMap { dashboard.render($0) } }
        if view != .main, let panel {
            let map = CIImage(cvPixelBuffer: panel)
            var video = full
            if let drawing {
                let zone = drawing.selection.layout.mapRect
                video = CGRect(x: zone.minX, y: 720 - zone.maxY, width: zone.width, height: zone.height)
            }
            // Full-size phone layers already have the map positioned by uiSync.
            // A zone-sized layer instead needs placement in the package's coordinates.
            let target = map.extent.size == full.size ? full : video
            var picture = fit(map, in: target).composited(over: CIImage(color: .black)).cropped(to: full)
            if let overlay { picture = overlay.composited(over: picture) }
            if let card { picture = card.composite(over: picture, in: video) }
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
        context.render(canvas.cropped(to: bounds), to: result)
        onFrame?(result, view, drawing != nil && overlay != nil)
        if browser {
            let key = force || view != previousView || now - lastKey >= 1
            encode(result, width: width, height: height, key: key, now: now)
        }
        previousView = view
        previousCard = card?.revision
        previousDrawing = drawing
        previousMain = center
        previousCluster = panel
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
                        guard let self, self.encoderEpoch == epoch else { return }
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
