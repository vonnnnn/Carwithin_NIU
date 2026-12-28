import CoreFoundation
import CoreGraphics
import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct NiuSourceSmoke {
    static func main() throws {
        var starts = NiuPhoneHotspotStartSequence(firstStartAt: 10)
        expect(!starts.takeSecondStart(at: 10.40), "热点第二次启动不能提前")
        expect(starts.takeSecondStart(at: 10.42) && !starts.takeSecondStart(at: 10.9), "热点只补发一次")
        expect(!starts.allowsVideo(at: 12), "未确认时不能发送首帧")
        starts.confirm(at: 12)
        expect(!starts.allowsVideo(at: 13.23) && starts.allowsVideo(at: 13.25), "最后确认后等待解码器")
        var early = NiuPhoneHotspotStartSequence(firstStartAt: 20)
        early.confirm(at: 20.02)
        expect(early.takeSecondStart(at: 20.42) && early.allowsVideo(at: 21.67), "仅一次确认也能启动")
        early.confirm(at: 20.50)
        expect(!early.allowsVideo(at: 21.67) && early.allowsVideo(at: 21.75), "第二次确认更新首帧时间")
        let shortConfig = Data(repeating: 1, count: 22)
        expect(NiuPhoneHotspotStartSequence.parameterPacket(shortConfig) == shortConfig + Data(count: 8), "补齐 30 字节")
        let longConfig = Data(repeating: 1, count: 36)
        expect(NiuPhoneHotspotStartSequence.parameterPacket(longConfig) == longConfig, "保留完整参数集")
        let group = "group.example.niu", resigned = "group.example.niu.NEWTEAM"
        expect(NiuIndependentSettings.groupCandidates(declared: group, appID: "example.niu",
            alternatives: [resigned, "invalid"], appGroups: [group, resigned],
            extensionGroups: [resigned]) == [resigned], "重签后只使用双方共有的组")
        expect(NiuIndependentSettings.groupCandidates(declared: group, appID: "example.niu",
            alternatives: [], appGroups: [group], extensionGroups: [resigned]).isEmpty, "不同组不能共享")
        expect(NiuIndependentSettings.groupCandidates(declared: group, appID: "example.niu",
            alternatives: [], appGroups: [group + ".projection"], extensionGroups: [group + ".projection"]).isEmpty,
            "不借用小组件的组")
        var player = NiuScreenPlayerDetector()
        let testFrame: [Int] = (0..<(64 * 72)).map { (4..<40).contains($0 / 64) ? 70 + ($0 % 12) * 8 : 220 }
        expect(player.sample(testFrame, rows: 72) == nil, "单帧不裁剪")
        expect(player.sample(testFrame, rows: 72) == (4..<40), "稳定播放器边界")
        for _ in 0..<3 { _ = player.sample([], rows: 0) }
        expect(player.sample(testFrame, rows: 72) == nil, "失去边界后恢复原始画面")
        let tall = CGRect(x: 0, y: 0, width: 640, height: 1280)
        let manual = NiuScreenVideoChoice(mode: .manual, box: CGRect(x: 0, y: 0.125, width: 1, height: 0.25))
        expect(manual.crop(in: tall, detected: nil) == CGRect(x: 0, y: 800, width: 640, height: 320),
               "手动选区转换到 Core Image 的左下坐标")
        let horizontal = CGRect(x: 0, y: 0, width: 1280, height: 640)
        expect(manual.crop(in: horizontal, detected: nil) == horizontal, "横屏不沿用竖屏裁剪")
        expect(NiuScreenVideoChoice().crop(in: tall, detected: manual.box) == tall, "默认完整画面")
        expect(NiuPhoneHotspotPeers.addresses(local: "172.20.10.1", prefix: 28) ==
               (2...14).map { "172.20.10.\($0)" }, "exclude hotspot, network and broadcast")
        expect(NiuPhoneHotspotPeers.addresses(local: "203.0.113.1", prefix: 24).isEmpty, "private hotspot only")
        expect(NiuPhoneHotspotPeers.addresses(local: "10.0.0.1", prefix: 16).count == 253, "bound discovery")
        precondition(NiuPhoneHotspotTcpWait.budget == 90 && NiuPhoneHotspotTcpWait.connectTimeout(remaining: 90) == 1.5)
        precondition((0...4).map { NiuPhoneHotspotTcpWait.gap(afterFailure: $0) } == [2, 2, 2, 5, 5])
        precondition(NiuPhoneHotspotTcpWait.connectTimeout(remaining: 0.25) == 0.25)
        precondition(NiuPhoneHotspotTcpWait.connectTimeout(remaining: 12, attempt: 4) == 4)
        precondition(NiuPhoneHotspotTcpWait.connectTimeout(remaining: 0.5, attempt: 7) == 0.5)
        precondition((1...9).filter { NiuPhoneHotspotTcpWait.shouldRecheckAddress(failures: $0, remaining: 10) } == [2, 5, 8])
        precondition(!NiuPhoneHotspotTcpWait.shouldRecheckAddress(failures: 5, remaining: 2))
        expect(NiuPhoneHotspotTcpWait.searchUntil(now: 10, deadline: 90) == 13 &&
               NiuPhoneHotspotTcpWait.searchUntil(now: 88, deadline: 90) == 88.5,
               "候选搜索留出原地址重试时间")
        let primary = "172.20.10.3", other = "172.20.10.4"
        expect(NiuPhoneHotspotTcpWait.retryTarget(primary: primary, current: primary, alternate: nil) == primary &&
               NiuPhoneHotspotTcpWait.retryTarget(primary: primary, current: primary, alternate: other) == other &&
               NiuPhoneHotspotTcpWait.retryTarget(primary: primary, current: other, alternate: nil) == primary,
               "候选失败后重新尝试原地址")
        expect(NiuAmapNightPalette.rgb(249, 247, 242) == 0x172332 &&
               NiuAmapNightPalette.rgb(255, 255, 255) == 0x97A3B2 &&
               NiuAmapNightPalette.rgb(140, 140, 140) == 0xCFDBEA &&
               NiuAmapNightPalette.rgb(255, 207, 128) == 0xA3855F &&
               NiuRouteLineStyle(night: true, viewportWidth: 640).mainCore == "#54D694" &&
               NiuRouteLineStyle(night: true, viewportWidth: 640).core == "#A9CEFF" &&
               NiuRouteLineStyle(night: false, viewportWidth: 640).mainCore == "#86D780" &&
               NiuAmapNightPalette.rgb(0, 0, 0) == 0xD7E3F2 &&
               NiuAmapNightPalette.rgb(161, 202, 248) == 0x103B59 &&
               NiuAmapNightPalette.rgb(178, 215, 160) == 0x163C3B,
               "高德夜间反色保留道路、水域和绿地层次")
        let streetRamp = (242...255).map { (NiuAmapNightPalette.rgb($0, $0, $0) >> 8) & 255 }
        expect(zip(streetRamp, streetRamp.dropFirst()).allSatisfy { pair in
            (1...10).contains(pair.1 - pair.0)
        }, "高德夜间道路边缘应保留连续的灰阶过渡")
        for night in [true, false] {
            let land: UInt8 = night ? 35 : 242
            let road: UInt8 = night ? 163 : 255
            var pixels = [UInt8](repeating: land, count: 5 * 24)
            for y in 0..<5 {
                for x in 0..<(y < 2 ? 2 : 3) {
                    let offset = y * 24 + x * 4
                    for channel in 0..<3 { pixels[offset + channel] = road }
                }
            }
            pixels.withUnsafeMutableBufferPointer {
                NiuAmapRoadEdges.smooth($0, width: 5, height: 5, rowBytes: 24, night: night)
            }
            let corner = 2 * 24 + 2 * 4
            expect(pixels[corner] > land && pixels[corner] < road &&
                   pixels[corner - 24] > land && pixels[corner - 24] < road &&
                   pixels[corner + 24] == road && pixels[corner + 3] == land && pixels[47] == land,
                   "高德底图只平滑阶梯转折，保留直线、填充字节和行尾")
        }
        var linkFeedback = NiuWriteFeedback(maxFps: 60, maxRate: 6_000_000)
        precondition(!linkFeedback.record(ms: 700, now: 0))
        precondition(!linkFeedback.record(ms: 5, now: 0.1))
        precondition(!linkFeedback.record(ms: 65, now: 0.2))
        precondition(linkFeedback.record(ms: 70, now: 0.3))
        precondition(linkFeedback.fps == 45 && linkFeedback.rate == 4_500_000)
        precondition(!linkFeedback.record(ms: 100, now: 0.4))
        precondition(!linkFeedback.record(ms: 100, now: 0.5))
        precondition(!linkFeedback.record(ms: 3, now: 1))
        precondition(!linkFeedback.record(ms: 3, now: 4.99))
        precondition(linkFeedback.record(ms: 3, now: 5))
        precondition(linkFeedback.fps == 60 && linkFeedback.rate == 6_000_000)
        var scene = NiuSceneBudget()
        for tick in 0...35 {
            scene.sample(ratio: tick == 15 ? 0.03 : 0, at: Double(tick) / 10,
                         width: 800, height: 480, fps: 60)
            if tick == 14 { precondition(scene.rateLimit == .max) }
            if tick == 15 { precondition(scene.frameLimit == 30 && scene.rateLimit == 2_995_200) }
        }
        precondition(scene.frameLimit == 12 && scene.rateLimit == 1_198_080)
        scene.sample(ratio: 0.09, at: 3.51, width: 800, height: 480, fps: 60)
        precondition(scene.rateLimit == .max && scene.frameLimit == .max)
        let limited = NiuPeakController(cap: 6_000_000, trigger: 64, target: 48, retries: 1)
        limited.setCeiling(4_500_000)
        limited.restore(at: 1, apply: { _ in true }, log: { _ in })
        precondition(limited.rate == 4_500_000)
        precondition(limited.setSceneLimit(3_000_000, apply: { $0 == 3_000_000 }))
        precondition(limited.rate == 3_000_000)
        precondition(limited.setSceneLimit(.max, apply: { $0 == 4_500_000 }))
        precondition(!limited.setSceneLimit(1_000_000, apply: { _ in false }))
        precondition(limited.rate == 4_500_000 && limited.cap == 4_500_000)
        let peakTest = NiuPeakController(cap: 1_000_000, trigger: 128, target: 60, retries: 2)
        var peakAttempts = 0
        let peakThreshold = peakTest.protect(128 * 1024, at: 0, bytes: { $0 }, log: { _ in }) { _ in
            peakAttempts += 1
            return 0
        }
        precondition(peakThreshold == 128 * 1024 && peakAttempts == 0)
        let compressed = peakTest.protect(160 * 1024, at: 1, bytes: { $0 }, log: { _ in }) { _ in
            peakAttempts += 1
            return 59 * 1024
        }
        precondition(compressed == 59 * 1024 && peakAttempts == 1 && peakTest.rate == 200_000)
        peakTest.restore(at: 6.99, apply: { _ in true }, log: { _ in })
        precondition(peakTest.rate == 200_000)
        peakTest.restore(at: 7, apply: { _ in true }, log: { _ in })
        precondition(peakTest.rate == 600_000)
        peakTest.restore(at: 8, apply: { _ in true }, log: { _ in })
        precondition(peakTest.rate == 600_000)
        for tick in [9.0, 11.0, 13.0] { peakTest.restore(at: tick, apply: { _ in true }, log: { _ in }) }
        precondition(peakTest.rate == 1_000_000)
        var hotspot = NiuPhoneHotspotAdaptivePolicy(enabled: true, userFps: 60, userBitrate: 6_000_000)
        precondition(hotspot.targetFps == 15 && hotspot.bitrate == 1_000_000)
        for tick in 0...12 { hotspot.recordWrite(writeMillis: 5, pendingBytes: 32768, now: Double(tick) / 2) }
        precondition(hotspot.targetFps == 5)
        for tick in 13...120 { hotspot.recordWrite(writeMillis: 5, pendingBytes: 0, now: Double(tick) / 2) }
        precondition(hotspot.targetFps == 15 && hotspot.effectiveFps(base: 3) == 3)

    // 1. 来源选择：默认 CarPlay，可持久化切换。
    let defaults = UserDefaults(suiteName: "NiuSourceSmoke-\(UUID().uuidString)")!
    expect(NiuIndependentSettings.sourceMode(defaults: defaults) == .carPlay, "默认来源必须保持 CarPlay")
    expect(NiuProjectionSourceMode.allCases == [.carPlay, .liveMap, .rideDashboard],
           "来源顺序应为 CarPlay、独立地图、骑行仪表")
    expect(NiuProjectionSourceMode.liveMap.rawValue == "liveMap" &&
           NiuProjectionSourceMode.rideDashboard.rawValue == "rideDashboard", "来源 rawValue 必须保持不变")
    defaults.set("phoneScreen", forKey: NiuIndependentSettings.sourceModeKey)
    expect(NiuIndependentSettings.sourceMode(defaults: defaults) == .carPlay, "旧版整屏来源应回到 CarPlay")
    expect(NiuProjectionSourceMode.carPlay.shortTitle == "CarPlay" &&
           NiuProjectionSourceMode.liveMap.shortTitle == "地图" &&
           NiuProjectionSourceMode.rideDashboard.shortTitle == "仪表", "其他来源短标签保持不变")
    expect(NiuProjectionSourceMode.liveMap.startButtonTitle == "启动地图" &&
           NiuProjectionSourceMode.rideDashboard.startButtonTitle == "启动仪表" &&
           NiuProjectionSourceMode.carPlay.startButtonTitle == "启动本机 CarPlay",
           "启动按钮标题必须跟随当前来源")
    for mode in NiuProjectionSourceMode.allCases {
        NiuIndependentSettings.setSourceMode(mode, defaults: defaults)
        expect(NiuIndependentSettings.sourceMode(defaults: defaults) == mode, "来源选择应持久化 \(mode.rawValue)")
        expect(mode.isIndependent == (mode != .carPlay), "CarPlay 是唯一非独立来源")
    }

    let launchDefaults = UserDefaults(suiteName: "NiuColdStartSmoke." + UUID().uuidString)!
    var disabled = NiuColdStart()
    expect(disabled.consume(niuOutput: true, localMode: true, ready: true, defaults: launchDefaults) == nil,
           "冷启动默认关闭")
    launchDefaults.set(true, forKey: NiuColdStart.preferenceKey)
    expect(disabled.consume(niuOutput: true, localMode: true, ready: true, defaults: launchDefaults) == nil,
           "本次启动中打开开关不会补启动")
    for mode in NiuProjectionSourceMode.allCases {
        NiuIndependentSettings.setSourceMode(mode, defaults: launchDefaults)
        var launch = NiuColdStart()
        expect(launch.consume(niuOutput: true, localMode: true, ready: true, defaults: launchDefaults) == mode,
               "冷启动应恢复 \(mode.rawValue)")
        expect(launch.consume(niuOutput: true, localMode: true, ready: true, defaults: launchDefaults) == nil,
               "返回前台不能重复启动")
        var cancelled = NiuColdStart()
        cancelled.cancel()
        expect(cancelled.consume(niuOutput: true, localMode: true, ready: true, defaults: launchDefaults) == nil,
               "手动操作优先")
        for (niu, local, ready) in [(false, true, true), (true, false, true), (true, true, false)] {
            var skipped = NiuColdStart()
            expect(skipped.consume(niuOutput: niu, localMode: local, ready: ready, defaults: launchDefaults) == nil &&
                   skipped.consume(niuOutput: true, localMode: true, ready: true, defaults: launchDefaults) == nil,
                   "条件不满足时不启动也不补启动")
        }
    }

    // 2. 骑行统计：真实 GPS 速度、距离、精度过滤、信号丢失。
    let tracker = NiuRideTracker()
    tracker.start(at: 1_000)
    var snap = tracker.snapshot(at: 1_000)
    expect(!snap.hasFix && !snap.signalLost && snap.displaySpeed == "--", "初始无定位不能显示虚假速度")
    let bad = NiuLocationFix(latitude: 31.0, longitude: 121.0, timestamp: 1_001, speedMetersPerSecond: 8, horizontalAccuracy: 150)
    _ = tracker.update(bad)
    expect(!tracker.snapshot(at: 1_001).hasFix, "精度超限样本必须忽略")
    let first = NiuLocationFix(latitude: 31.0, longitude: 121.0, timestamp: 1_002, speedMetersPerSecond: 10, horizontalAccuracy: 5)
    snap = tracker.update(first)
    expect(snap.hasFix && abs((snap.speedKmh ?? -1) - 36) < 0.01, "速度应来自真实 GPS 样本")
    expect(snap.distanceMeters == 0, "首个有效的点不应产生距离")
    let second = NiuLocationFix(latitude: 31.001, longitude: 121.0, timestamp: 1_012, speedMetersPerSecond: nil, horizontalAccuracy: 5)
    snap = tracker.update(second)
    expect(snap.distanceMeters > 100 && snap.distanceMeters < 120, "两点距离应约 111 米")
    expect((snap.speedKmh ?? 0) > 39.9 && (snap.speedKmh ?? 0) < 40.2, "无速度字段时用真实位移/时间推导约 40 km/h")
    let stale = tracker.update(NiuLocationFix(latitude: 31.005, longitude: 121.0, timestamp: 1_011, speedMetersPerSecond: 20, horizontalAccuracy: 5))
    expect(stale.distanceMeters == snap.distanceMeters, "乱序旧样本不得改变距离")
    let ageSnapshot = tracker.snapshot(at: 1_016)
    expect(ageSnapshot.speedKmh == nil && !ageSnapshot.signalLost, "超过 3 秒速度过期显示 --，未到 8 秒不算丢失")
    let lost = tracker.snapshot(at: 1_021)
    expect(lost.signalLost && lost.speedKmh == nil && lost.accuracyMeters == nil, "超过 8 秒应明确信号丢失")
    expect(lost.displayElapsed == "00:21" && lost.displayDistanceKm == "0.11", "时长/里程格式正确")
    tracker.reset()
    expect(tracker.snapshot(at: 1_030).elapsed == 0, "reset 清空状态")

    // 3. 地图范围：包含终点，宽高比匹配。
    let region = NiuMapBounds.fitted(points: [NiuGeoPoint(latitude: 31.0, longitude: 121.0),
                                              NiuGeoPoint(latitude: 31.02, longitude: 121.04)],
                                     aspectRatio: 2.0, padding: 1.2)!
    expect(region.latitudeDelta > 0.02 && region.longitudeDelta > 0.04, "范围必须覆盖全部点")
    let lonScale = cos(region.center.latitude * .pi / 180)
    expect(abs((region.longitudeDelta * lonScale) / region.latitudeDelta - 2.0) < 0.02, "范围宽高比应匹配目标")
    expect(NiuMapBounds.fitted(points: [], aspectRatio: 1) == nil, "无真实坐标不生成区域")

    // 3b. 宽屏（800×260）路线范围：同时覆盖起点/终点/折点，宽高比匹配目标。
    let routeSamples = [
        NiuGeoPoint(latitude: 39.90, longitude: 116.30),
        NiuGeoPoint(latitude: 39.93, longitude: 116.42),
        NiuGeoPoint(latitude: 39.88, longitude: 116.48)
    ]
    let wideRouteAspect = 800.0 / 260.0
    let wideRouteRegion = NiuMapBounds.fitted(points: routeSamples, aspectRatio: wideRouteAspect)!
    let routeMinLat = routeSamples.map(\.latitude).min()!
    let routeMaxLat = routeSamples.map(\.latitude).max()!
    let routeMinLon = routeSamples.map(\.longitude).min()!
    let routeMaxLon = routeSamples.map(\.longitude).max()!
    expect(wideRouteRegion.center.latitude - wideRouteRegion.latitudeDelta / 2 <= routeMinLat &&
           wideRouteRegion.center.latitude + wideRouteRegion.latitudeDelta / 2 >= routeMaxLat &&
           wideRouteRegion.center.longitude - wideRouteRegion.longitudeDelta / 2 <= routeMinLon &&
           wideRouteRegion.center.longitude + wideRouteRegion.longitudeDelta / 2 >= routeMaxLon,
           "800×260 路线范围必须同时覆盖起点、终点与折点")
    let wideRouteLonScale = max(0.2, cos(wideRouteRegion.center.latitude * .pi / 180))
    expect(abs((wideRouteRegion.longitudeDelta * wideRouteLonScale) / wideRouteRegion.latitudeDelta - wideRouteAspect) < 0.02,
           "800×260 路线范围宽高比应匹配目标")

    expect(NiuMapLocationPolicy.usable(age: 60, accuracy: 10, cached: true) &&
           !NiuMapLocationPolicy.usable(age: 60, accuracy: 10, cached: false) &&
           !NiuMapLocationPolicy.usable(age: 86401, accuracy: 10, cached: true) &&
           !NiuMapLocationPolicy.usable(age: 0, accuracy: 80, cached: false),
           "recent historical position is display-only and inaccurate points are rejected")
    expect(!NiuMapLocationPolicy.plausibleMovement(distance: 900, elapsed: 1, accuracy: 8, previousAccuracy: 8) &&
           NiuMapLocationPolicy.plausibleMovement(distance: 15, elapsed: 1, accuracy: 8, previousAccuracy: 8),
           "reject sudden GPS jumps while accepting ordinary movement")

    // 3c. 地图刷新决策：静止超过 8 秒但已授权时，显式刷新仍立即请求快照并按退避重试；普通跟随不伪造实时。
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput()) == .requestSnapshot,
           "GPS 过期但显式刷新待处理且已授权时应请求完整地图")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(backoffReady: false)) == .waitForBackoff,
           "过期显式刷新应遵守现有退避")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(explicitRefreshPending: false)) == .idle,
           "过期且无显式刷新时不应重复绘制普通地图")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(locationAuthorized: false)) == .idle,
           "定位权限被拒绝后不得继续请求地图")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(snapshotInFlight: true)) == .idle,
           "已有快照在途时不得并发请求")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(hasReusableSnapshot: true)) == .requestSnapshot,
           "显式刷新不得复用失效缓存冒充新路线")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(
        hasFix: true, signalLost: false, explicitRefreshPending: false,
        hasReusableSnapshot: true, throttleReady: false)) == .reuseCachedSnapshot,
        "新鲜定位且缓存有效时应复用快照，不重复请求")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(
        hasFix: true, signalLost: false, explicitRefreshPending: false,
        hasReusableSnapshot: false, throttleReady: false)) == .idle,
        "普通跟随节流未到不请求地图")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(
        hasFix: true, signalLost: false, explicitRefreshPending: false,
        hasReusableSnapshot: false, throttleReady: true)) == .requestSnapshot,
        "新鲜定位且节流就绪可请求地图")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(hasAcceptedLocation: false)) == .idle,
           "没有上次有效定位时不得请求地图")

    // 3d. 导航几何：东/北航向、0/360 环绕抖动、前方偏移、真实路线投影与下一动作。
    let origin = NiuGeoPoint(latitude: 0, longitude: 0)
    let eastBearing = NiuNavigationGeometry.bearingDegrees(
        from: origin, to: NiuGeoPoint(latitude: 0, longitude: 0.001))!
    expect(abs(eastBearing - 90) < 1, "向东航向应约为 90°")
    let northBearing = NiuNavigationGeometry.bearingDegrees(
        from: origin, to: NiuGeoPoint(latitude: 0.001, longitude: 0))!
    expect(northBearing < 1 || northBearing > 359, "向北航向应约为 0°/360°")
    expect(NiuNavigationGeometry.normalizedHeading(-1) == 359, "负航向应归一化到 0..<360")
    expect(NiuNavigationGeometry.resolvedHeading(previous: 359, candidate: 1) == 359,
           "0/360 附近小抖动不应翻转朝向")
    expect(abs(NiuNavigationGeometry.resolvedHeading(previous: 350, candidate: 10) - 10) < 0.0001,
           "跨 0/360 的真实转向应正确解析")
    let aheadNorth = NiuNavigationGeometry.offsetCoordinate(
        from: NiuGeoPoint(latitude: 31, longitude: 121), headingDegrees: 0, distanceMeters: 55)
    expect(aheadNorth.latitude > 31 && abs(aheadNorth.longitude - 121) < 1e-9,
           "朝北前方偏移应增加纬度且保持经度")
    let aheadEast = NiuNavigationGeometry.offsetCoordinate(
        from: NiuGeoPoint(latitude: 31, longitude: 121), headingDegrees: 90, distanceMeters: 55)
    expect(aheadEast.longitude > 121 && abs(aheadEast.latitude - 31) < 1e-9,
           "朝东前方偏移应增加经度且保持纬度")

    let navPoints = [
        NiuGeoPoint(latitude: 31.0, longitude: 121.0),
        NiuGeoPoint(latitude: 31.0, longitude: 121.002),
        NiuGeoPoint(latitude: 31.0, longitude: 121.004),
        NiuGeoPoint(latitude: 31.0, longitude: 121.006)
    ]
    do {
        let raw = "沿栗庙路向西北骑行426米左转"
        let riding = NiuRouteGeometry(points: navPoints, steps: [
            NiuRouteStepInput(distanceMeters: 426, instruction: raw),
            NiuRouteStepInput(distanceMeters: 100, instruction: "骑行100米后右转")
        ], expectedTravelTime: 600)!
        let turn = riding.upcomingManeuver(traveledMeters: 358.3)!
        expect(riding.steps.first?.instruction == raw && turn.instruction == "左转" &&
               turn.distanceText == "68 米" && turn.guidanceText == "沿栗庙路向西北骑行，68 米后左转",
               "高德路段末尾转弯按实时沿线距离提示，保留原始步骤")
        let spoken = NiuVoiceGuidancePolicy.decision(maneuver: turn, distanceToDestinationMeters: 210,
                                                      isStale: false, isOffRoute: false)
        expect(spoken?.text == "前方68米，左转", "语音与导航卡片距离一致")
        expect(riding.upcomingManeuver(traveledMeters: 398)?.guidanceText == "沿栗庙路向西北骑行，28 米后左转" &&
               riding.upcomingManeuver(traveledMeters: 427)?.guidanceText == "99 米后右转" &&
               riding.upcomingManeuver(traveledMeters: 530) == nil, "经过路口后切到后续转向")
        expect(NiuStepCue("骑行 1.2 公里后，左转进入G318国道").text == "左转进入G318国道" &&
               NiuStepCue("右转进入500米大道").text == "右转进入500米大道", "保留道路编号和路名")
    }
    let navSteps = [
        NiuRouteStepInput(distanceMeters: 300, instruction: "沿主路向东直行"),
        NiuRouteStepInput(distanceMeters: 100, instruction: "左转进入台山溪西路"),
        NiuRouteStepInput(distanceMeters: 100, instruction: "   "),
        NiuRouteStepInput(distanceMeters: 100, instruction: "右转进入终点道路")
    ]
    let navRoute = NiuRouteGeometry(points: navPoints, steps: navSteps, expectedTravelTime: 600)!
    let navStart = navRoute.progress(at: navPoints[0])!
    expect(!navStart.isDegenerate && navStart.traveledMeters < 1, "路线起点行进距离应接近 0")
    expect(abs(navStart.totalMeters - 572) < 10, "路线总长应来自真实折线几何")
    expect(abs((navStart.segmentBearingDegrees ?? -1) - 90) < 1, "路线最近非零线段前向航向应约为东向 90°")
    let firstManeuver = navRoute.upcomingManeuver(traveledMeters: navStart.traveledMeters)!
    expect(firstManeuver.instruction == "左转进入台山溪西路", "下一动作应来自累计 step 起点")
    expect(abs(firstManeuver.distanceMeters - 300) < 1, "到下一动作距离应按累计 step 起点计算")
    expect(firstManeuver.direction == .left, "左转指令应识别为左转")
    let remaining = navRoute.remainingPolyline(at: NiuGeoPoint(latitude: 31, longitude: 121.003), maxDistance: 50)
    expect(remaining.count == 3 && abs(remaining[0].longitude - 121.003) < 0.00001, "隐藏已走过的路线")
    expect(navRoute.remainingPolyline(at: navPoints[3], maxDistance: 50).count == 1, "终点不留轨迹")
    expect(navRoute.remainingPolyline(at: NiuGeoPoint(latitude: 32, longitude: 121.003), maxDistance: 50) == navPoints,
           "偏航时保留完整路线")
    let navMid = navRoute.progress(at: navPoints[2])!
    expect(navMid.traveledMeters > navStart.traveledMeters && navMid.fraction > 0.5 && navMid.fraction < 0.8,
           "中段投影应推进沿路线进度")
    let advancedManeuver = navRoute.upcomingManeuver(traveledMeters: navMid.traveledMeters)!
    expect(advancedManeuver.instruction == "右转进入终点道路" && advancedManeuver.direction == .right,
           "已通过和空指令步骤应跳过并推进到下一步")
    expect(navRoute.upcomingManeuver(traveledMeters: navRoute.totalMeters + 1) == nil,
           "走完全程后不应再有转向步骤")
    expect(NiuNavigationGeometry.direction(for: "沿路骑行") == .unknown,
           "无法判断方向的指令不应臆造左右转")
    let degenerateRoute = NiuRouteGeometry(points: [NiuGeoPoint(latitude: 31, longitude: 121)],
                                           steps: [], expectedTravelTime: 60)!
    let degenerateProgress = degenerateRoute.progress(at: NiuGeoPoint(latitude: 31, longitude: 121))!
    expect(degenerateProgress.isDegenerate && degenerateProgress.totalMeters == 0 &&
           degenerateProgress.fraction == 0 && degenerateProgress.segmentBearingDegrees == nil,
           "单点退化路线不得除零或虚构方向")
    expect(degenerateRoute.upcomingManeuver(traveledMeters: 0) == nil,
           "无步骤路线应回退到到达目的地")

    // 3e. HUD 布局：800×260 精确尺寸；345×255 紧凑适配不越界/不重叠。
    let wideHUD = NiuNavigationHUDLayout.make(in: CGSize(width: 800, height: 260))
    expect(wideHUD.speedBadgeRect == CGRect(x: 12, y: 12, width: 58, height: 58),
           "宽屏速度圆牌逻辑尺寸应为 58×58 @ (12,12)")
    expect(wideHUD.navigationCardRect == CGRect(x: 80, y: 12, width: 198, height: 58),
           "宽屏导航卡片逻辑尺寸应为 198×58 且与圆牌垂直居中")
    let compactHUD = NiuNavigationHUDLayout.make(in: CGSize(width: 345, height: 255))
    expect(compactHUD.speedBadgeRect.height == compactHUD.navigationCardRect.height &&
           compactHUD.speedBadgeRect.minX == 10 &&
           compactHUD.speedBadgeRect.maxX < compactHUD.navigationCardRect.minX,
           "345 宽布局圆牌与卡片间距为 8")
    expect(compactHUD.navigationCardRect.maxX <= 345 - compactHUD.inset &&
           compactHUD.navigationCardRect.maxY <= 255,
           "345 宽布局卡片不得越界")
    expect(compactHUD.progressTrackTopY > compactHUD.speedBadgeRect.maxY &&
           compactHUD.progressTrackBottomY < 255 - compactHUD.inset,
           "进度轨道应在圆牌下方且离开底部署名区")
    expect(compactHUD.navigationCardRect.height == 48 && wideHUD.navigationCardRect.height == 58,
           "345×255 紧凑导航卡片高 48，宽屏逻辑高度 58")
    for height in [400, 480] {
        let frame = CGSize(width: 800, height: height - 32)
        let factor = NiuNavigationHUDLayout.renderScale(for: frame)
        let logical = CGSize(width: frame.width / factor, height: frame.height / factor)
        let hud = NiuNavigationHUDLayout.make(in: logical)
        let edge = hud.navigationCardRect.maxX
        let right = hud.weatherFrame(in: logical, measuredWidth: 128, occupiedUntil: edge)
        let down = hud.weatherFrame(in: logical, measuredWidth: 128, occupiedUntil: edge, vertical: 96 / factor)
        expect(abs((down.minY - right.minY) * factor - 96) < 0.01, "天气按实际输出像素下移")
        let shifted = hud.weatherFrame(in: logical, measuredWidth: 128, occupiedUntil: edge, leftShift: 144 / factor)
        expect(abs((right.minX - shifted.minX) * factor - 144) < 0.01, "天气按实际输出像素左移")
        let limit = hud.weatherFrame(in: logical, measuredWidth: 150, occupiedUntil: edge, leftShift: 240)
        expect(limit.minX > edge, "大幅左移时天气不能遮住转向")
    }
    for (w, h) in [(240,240), (345,255), (480,192), (480,272), (800,260), (800,336),
                   (800,480), (1024,600), (1280,520), (1920,240)] {
        let output = CGSize(width: CGFloat(w), height: CGFloat(h))
        let scale = NiuNavigationHUDLayout.renderScale(for: output)
        let size = CGSize(width: output.width / scale, height: output.height / scale)
        let hud = NiuNavigationHUDLayout.make(in: size)
        let hidden = NiuNavigationHUDLayout.make(in: size, showSpeed: false)
        expect(hidden.navigationCardRect.origin == hud.speedBadgeRect.origin &&
               hidden.navigationCardRect.size == hud.navigationCardRect.size &&
               hidden.progressTrackX == hud.progressTrackX,
               "隐藏速度后转向卡左移至速度圆左上角，保持卡片大小和进度条位置")
        for width in [CGFloat(115), 155, 232] {
            let weather = hud.weatherFrame(in: size, measuredWidth: width,
                                           occupiedUntil: hud.navigationCardRect.maxX)
            let eta = hud.arrivalFrame(in: size, measuredWidth: 210, weather: weather)
            let bounds = CGRect(origin: .zero, size: size)
            expect(bounds.contains(weather) && bounds.contains(eta) && !weather.intersects(eta),
                   "天气和到达时间应完整显示且互不遮挡")
            expect(!weather.intersects(hud.navigationCardRect) && !weather.intersects(hud.speedBadgeRect),
                   "天气不得遮挡转向或速度")
            if weather.minX == hud.inset {
                expect(hud.trackEnd(above: weather) < weather.minY && weather.maxX < size.width / 2 &&
                       eta.minX > size.width / 2 && weather.maxY == eta.maxY,
                       "底部两栏为进度条和定位箭头留出空间")
            }
            if w == 345 { expect(weather.minX == hud.inset, "345 宽天气应在左下角") }
            if w >= 480 && width == 115 {
                expect(weather.minY == hud.navigationCardRect.minY, "空间足够时天气应与转向同排")
            }
        }
    }
    let fullHDHUD = NiuNavigationHUDLayout.make(in: CGSize(width: 1280, height: 520))
    expect(fullHDHUD.navigationCardRect.height == 58 && fullHDHUD.navigationCardRect.maxX <= 1280 - fullHDHUD.inset,
           "1280×520 导航卡片逻辑高度 58 且不越界")

    // 3e-1. Apple 导航跟随：快照超时/回退策略与本地 WGS84 示意投影（无 GCJ/高德服务）。
    expect(NiuAppleMapPolicy.reuseDistanceMeters(following: true) == 1.5 &&
           NiuAppleMapPolicy.reuseDistanceMeters(following: false) == 8.0,
           "Apple 跟随复用距离应缩到 1.5m，全览保持 8m")
    expect(!NiuAppleMapPolicy.isSnapshotStalled(startedAt: 100, now: 101.5) &&
           NiuAppleMapPolicy.isSnapshotStalled(startedAt: 100, now: 102.1) &&
           !NiuAppleMapPolicy.isSnapshotStalled(startedAt: nil, now: 102.1),
           "Apple 快照仅在有起点且超过超时阈值时判定停滞")
    expect(!NiuAppleMapPolicy.isSnapshotCompletionStale(startedAt: 100, now: 101, requestToLatestDistanceMeters: 10) &&
           NiuAppleMapPolicy.isSnapshotCompletionStale(startedAt: 100, now: 102.1, requestToLatestDistanceMeters: 5) &&
           NiuAppleMapPolicy.isSnapshotCompletionStale(startedAt: 100, now: 101, requestToLatestDistanceMeters: 40),
           "Apple 快照完成时超时或偏移过远应丢弃，避免旧回调覆盖远偏移骑行者")
    expect(NiuAppleMapPolicy.foregroundFollowingInitialTimeout >= 8 &&
           NiuAppleMapPolicy.foregroundFollowingInitialTimeout <= 10 &&
           NiuAppleMapPolicy.followingSnapshotTimeout(hasDisplayedBasemap: false) == 10 &&
           NiuAppleMapPolicy.followingSnapshotTimeout(hasDisplayedBasemap: true) == 6,
           "前台导航首次快照超时应放宽到 8-10 秒，已有底图刷新保持较短有界超时")
    expect(!NiuAppleMapPolicy.isSnapshotStalled(startedAt: 100, now: 108.5, timeout: 10) &&
           NiuAppleMapPolicy.isSnapshotStalled(startedAt: 100, now: 110.1, timeout: 10) &&
           NiuAppleMapPolicy.isSnapshotStalled(startedAt: 100, now: 106.1, timeout: 6) &&
           !NiuAppleMapPolicy.isSnapshotStalled(startedAt: 100, now: 150, timeout: .nan),
           "导航快照超时判定应遵守各自阈值并拒绝非法超时参数")
    expect(!NiuAppleMapPolicy.isSnapshotCompletionStale(startedAt: 100, now: 108,
                                                       requestToLatestDistanceMeters: 10, timeout: 10) &&
           NiuAppleMapPolicy.isSnapshotCompletionStale(startedAt: 100, now: 110.1,
                                                       requestToLatestDistanceMeters: 10, timeout: 10) &&
           NiuAppleMapPolicy.isSnapshotCompletionStale(startedAt: 100, now: 106.1,
                                                       requestToLatestDistanceMeters: 10, timeout: 6),
           "导航快照完成时的超时判定必须与请求使用的放宽超时一致")

    // 3e-2. 过期 GPS 重试与最近成功 Apple 原始快照缓存的边界。
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(
        hasFix: true, signalLost: true, explicitRefreshPending: false,
        allowsStaleLocationRetry: true, throttleReady: true)) == .requestSnapshot,
        "已有授权与最后可信位置但 GPS 暂失时，应在节流就绪后有限重试底图")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(
        hasFix: true, signalLost: true, explicitRefreshPending: false,
        allowsStaleLocationRetry: true, throttleReady: true, backoffReady: false)) == .waitForBackoff,
        "过期 GPS 的底图重试仍应遵守退避")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(
        hasFix: true, signalLost: true, explicitRefreshPending: false,
        allowsStaleLocationRetry: true, throttleReady: false)) == .idle,
        "过期 GPS 的底图重试仍应遵守节流，不制造请求风暴")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(
        hasFix: true, signalLost: true, explicitRefreshPending: false,
        allowsStaleLocationRetry: true, hasReusableSnapshot: true, throttleReady: false)) == .reuseCachedSnapshot,
        "过期 GPS 且缓存可复用时复用画面而不重复请求")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(
        hasFix: true, signalLost: true, locationAuthorized: false, explicitRefreshPending: false,
        allowsStaleLocationRetry: true, throttleReady: true)) == .idle,
        "权限未授权时即使 GPS 过期也不得重试底图")
    expect(NiuMapRefreshPolicy.decide(mapRefreshInput(
        hasFix: true, signalLost: true, explicitRefreshPending: false,
        allowsStaleLocationRetry: true, snapshotInFlight: true, throttleReady: true)) == .idle,
        "在途快照期间不得并发重试")

    let recentSnapshotCache = NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: true,
        ageSeconds: 30, distanceMeters: 20)
    expect(NiuAppleSnapshotCachePolicy.canReuse(recentSnapshotCache),
           "同路线/样式/尺寸且近期、近距离、授权前台时可复用原始 Apple 快照")
    expect(NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: true,
        ageSeconds: NiuAppleSnapshotCachePolicy.maximumAgeSeconds,
        distanceMeters: NiuAppleSnapshotCachePolicy.maximumReuseDistanceMeters)),
        "缓存时间与距离边界值应允许复用")
    expect(!NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: false, locationAuthorized: true, isForeground: true,
        ageSeconds: 30, distanceMeters: 20)),
        "换路线/主题/尺寸/提供者后缓存失效，不得错误绑定其他底图")
    expect(!NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: false, isForeground: true,
        ageSeconds: 30, distanceMeters: 20)),
        "定位权限撤销后缓存失效")
    expect(!NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: false,
        ageSeconds: 30, distanceMeters: 20)),
        "后台不允许继续复用 Apple 快照")
    expect(!NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: true,
        ageSeconds: NiuAppleSnapshotCachePolicy.maximumAgeSeconds + 0.1,
        distanceMeters: 20)) &&
           !NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: true,
        ageSeconds: NiuAppleSnapshotCachePolicy.maximumAgeSeconds + 0.1,
        distanceMeters: 20)),
        "缓存超时后必须失效并恢复示意/重试")
    expect(!NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: true,
        ageSeconds: -1, distanceMeters: 20)) &&
           !NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: true,
        ageSeconds: .nan, distanceMeters: 20)) &&
           !NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: true,
        ageSeconds: 30, distanceMeters: -1)) &&
           !NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: true,
        ageSeconds: 30, distanceMeters: .nan)) &&
           !NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: true,
        ageSeconds: 30, distanceMeters: NiuAppleSnapshotCachePolicy.maximumReuseDistanceMeters + 0.1)),
        "过旧、负值、非法或漂移过远的缓存必须失效")
    let backgroundReusableCache = NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: false,
        allowsBackgroundReuse: true, ageSeconds: 30, distanceMeters: 20)
    expect(NiuAppleSnapshotCachePolicy.canReuse(backgroundReusableCache),
           "开启有限复用的后台允许复用已授权且未过期的同配置底图")
    expect(!NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: false, isForeground: false,
        allowsBackgroundReuse: true, ageSeconds: 30, distanceMeters: 20)) &&
           !NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: false, locationAuthorized: true, isForeground: false,
        allowsBackgroundReuse: true, ageSeconds: 30, distanceMeters: 20)) &&
           !NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: false,
        allowsBackgroundReuse: true,
        ageSeconds: NiuAppleSnapshotCachePolicy.maximumAgeSeconds + 0.1, distanceMeters: 20)) &&
           !NiuAppleSnapshotCachePolicy.canReuse(NiuAppleSnapshotCacheInput(
        configMatches: true, locationAuthorized: true, isForeground: false,
        allowsBackgroundReuse: true, ageSeconds: 30,
        distanceMeters: NiuAppleSnapshotCachePolicy.maximumReuseDistanceMeters + 0.1)),
           "后台复用同样受授权、配置、180 秒与 150 米硬上限约束")
    let geometryOutput = CGSize(width: 345, height: 255)
    let geometryAnchorRaw = NiuAmapStaticMapProjection.followingAnchor(width: 345, height: 255)
    let geometryAnchor = CGPoint(x: CGFloat(geometryAnchorRaw.x), y: CGFloat(geometryAnchorRaw.y))
    let expandedSize = CGSize(
        width: (geometryOutput.width * NiuAppleSnapshotGeometry.followingOverscan).rounded(),
        height: (geometryOutput.height * NiuAppleSnapshotGeometry.followingOverscan).rounded())
    let centeredRider = CGPoint(x: expandedSize.width / 2, y: expandedSize.height / 2)
    guard let centeredCrop = NiuAppleSnapshotGeometry.cropOrigin(
        rider: centeredRider, imageSize: expandedSize, outputSize: geometryOutput, anchor: geometryAnchor),
          let centeredMargin = NiuAppleSnapshotGeometry.coverageMargin(
        rider: centeredRider, imageSize: expandedSize, outputSize: geometryOutput, anchor: geometryAnchor)
    else {
        expect(false, "扩大快照应可裁剪到跟随视口并具备四边余量")
        return
    }
    expect(abs(centeredRider.x + centeredCrop.x - geometryAnchor.x) < 0.001 &&
           abs(centeredRider.y + centeredCrop.y - geometryAnchor.y) < 0.001,
           "底图、路线和车标共用裁切偏移后骑行者应落在跟随锚点")
    let bleRiderPoint = CGPoint(x: 276, y: 204)
    let bleImageSize = CGSize(width: 552, height: 408)
    expect(NiuAmapStaticMapProjection.bleSnapshotOrigin(
        rider: bleRiderPoint, image: bleImageSize, output: geometryOutput) ==
           NiuAppleSnapshotGeometry.cropOrigin(
        rider: bleRiderPoint, imageSize: bleImageSize, outputSize: geometryOutput, anchor: geometryAnchor),
        "统一裁切偏移应兼容仪表定位点与普通跟随模式")
    expect(centeredMargin > NiuAppleSnapshotGeometry.prefetchMarginPixels(outputSize: geometryOutput),
           "新快照余量应高于预取阈值，避免刚到达就重复请求")
    for step in 0..<8 {
        let radians = Double(step) * .pi / 4
        let movedRider = CGPoint(x: centeredRider.x + CGFloat(cos(radians)) * 24,
                                 y: centeredRider.y + CGFloat(sin(radians)) * 24)
        guard let movedOrigin = NiuAppleSnapshotGeometry.cropOrigin(
            rider: movedRider, imageSize: expandedSize, outputSize: geometryOutput, anchor: geometryAnchor)
        else {
            expect(false, "安全覆盖范围内八方向移动应可重绘")
            return
        }
        expect(abs(movedRider.x + movedOrigin.x - geometryAnchor.x) < 0.001 &&
               abs(movedRider.y + movedOrigin.y - geometryAnchor.y) < 0.001,
               "八方向移动重绘仍保持同一裁切映射")
    }
    expect(NiuAppleSnapshotGeometry.cropOrigin(
        rider: CGPoint(x: centeredRider.x, y: centeredRider.y - 100),
        imageSize: expandedSize, outputSize: geometryOutput, anchor: geometryAnchor) == nil,
        "超出扩大快照边缘时不得错误裁切")
    expect(NiuAppleSnapshotGeometry.needsPrefetch(cacheReusable: false, coverageMarginPixels: 80,
                                                  outputSize: geometryOutput) &&
           !NiuAppleSnapshotGeometry.needsPrefetch(cacheReusable: true, coverageMarginPixels: 80,
                                                   outputSize: geometryOutput) &&
           NiuAppleSnapshotGeometry.needsPrefetch(
               cacheReusable: true,
               coverageMarginPixels: NiuAppleSnapshotGeometry.prefetchMarginPixels(outputSize: geometryOutput) - 0.1,
               outputSize: geometryOutput) &&
           NiuAppleSnapshotGeometry.needsPrefetch(cacheReusable: true, coverageMarginPixels: nil,
                                                  outputSize: geometryOutput),
           "缓存安全覆盖内只重绘，接近边缘才预取，无效覆盖必须请求")
    expect(NiuAppleSnapshotPrefetchPolicy.refreshAgeSeconds == 165 &&
           NiuAppleSnapshotPrefetchPolicy.refreshDistanceMeters == 120,
           "Apple 预取应留出 15 秒与 30 米硬上限余量")
    let ampleSnapshotMargin = NiuAppleSnapshotGeometry.prefetchMarginPixels(outputSize: geometryOutput) + 20
    expect(!NiuAppleSnapshotPrefetchPolicy.needsPrefetch(
        cacheReusable: true, coverageMarginPixels: ampleSnapshotMargin, outputSize: geometryOutput,
        ageSeconds: 164.9, distanceMeters: 119.9) &&
           NiuAppleSnapshotPrefetchPolicy.needsPrefetch(
        cacheReusable: true, coverageMarginPixels: ampleSnapshotMargin, outputSize: geometryOutput,
        ageSeconds: 165, distanceMeters: 20) &&
           NiuAppleSnapshotPrefetchPolicy.needsPrefetch(
        cacheReusable: true, coverageMarginPixels: ampleSnapshotMargin, outputSize: geometryOutput,
        ageSeconds: 30, distanceMeters: 120) &&
           NiuAppleSnapshotPrefetchPolicy.needsPrefetch(
        cacheReusable: false, coverageMarginPixels: ampleSnapshotMargin, outputSize: geometryOutput,
        ageSeconds: 30, distanceMeters: 20),
           "接近 180 秒/150 米上限前应提前按原节流预取，仍可裁剪时不直接回退示意")
    expect(NiuAppleMapPolicy.nextBackoff(current: 0) == 2 &&
           NiuAppleMapPolicy.nextBackoff(current: 2) == 4 &&
           NiuAppleMapPolicy.nextBackoff(current: 8) == 15 &&
           NiuAppleMapPolicy.nextBackoff(current: 15) == 15,
           "Apple 快照失败/超时退避应递增并有上限")
    expect(NiuAppleFollowingFallbackPolicy.decide(appleFollowingInput(isBackgrounded: true, hasDisplayedBasemap: true))
           == .basemap, "后台可沿用仍覆盖当前位置的已渲染底图")
    expect(NiuAppleFollowingFallbackPolicy.decide(appleFollowingInput(isBackgrounded: true))
           == .schematic(.background), "后台无可复用画面时保留路线示意")
    expect(NiuAppleFollowingFallbackPolicy.decide(appleFollowingInput(
        hasDisplayedBasemap: true, foregroundFreshSnapshotPending: true))
           == .basemap, "回到前台等待新快照期间保留仍有效的底图")
    expect(NiuAppleFollowingFallbackPolicy.decide(appleFollowingInput(hasDisplayedBasemap: true)) == .basemap,
           "前台可用 Apple 底图时应继续显示真实底图")
    expect(NiuAppleFollowingFallbackPolicy.decide(appleFollowingInput(snapshotInFlight: true))
           == .schematic(.waitingForSnapshot), "前台等待首个/新 Apple 快照时显示实时路线示意")
    expect(NiuAppleFollowingFallbackPolicy.decide(appleFollowingInput(isApplicationActive: false))
           == .schematic(.waitingForSnapshot), "前台未激活时继续实时路线示意且不启动快照")
    expect(NiuAppleFollowingFallbackPolicy.decide(appleFollowingInput(snapshotBackoffPending: true))
           == .schematic(.snapshotUnavailable), "Apple 快照退避期间显示不可用路线示意")
    expect(NiuAppleFollowingFallbackPolicy.decide(appleFollowingInput(isFollowing: false)) == .idle &&
           NiuAppleFollowingFallbackPolicy.decide(appleFollowingInput(hasRoute: false)) == .idle &&
           NiuAppleFollowingFallbackPolicy.decide(appleFollowingInput(hasLocation: false)) == .idle,
           "非跟随/无路线/无真实定位不生成 Apple 副作用示意")
    let schematicRider = NiuGeoPoint(latitude: 31.0, longitude: 121.0)
    let schematicAnchor = NiuAmapStaticMapProjection.followingAnchor(width: 345, height: 255)
    let riderScreen = NiuAppleRouteSchematic.screenPoint(for: schematicRider, rider: schematicRider,
                                                          headingDegrees: 90, width: 345, height: 255)
    expect(abs(riderScreen.x - schematicAnchor.x) < 0.001 &&
           abs(riderScreen.y - schematicAnchor.y) < 0.001,
           "Apple 路线示意中骑行者应位于跟随锚点")
    let schematicNorthPoint = NiuGeoPoint(
        latitude: schematicRider.latitude + 100 / NiuNavigationGeometry.metersPerDegreeLatitude,
        longitude: schematicRider.longitude)
    let northOffset = NiuAppleRouteSchematic.localOffsetMeters(from: schematicRider, to: schematicNorthPoint)
    let schematicPxPerMeter = 255 / NiuAppleMapPolicy.schematicVisibleMeters
    let schematicNorthScreen = NiuAppleRouteSchematic.screenPoint(for: schematicNorthPoint, rider: schematicRider,
                                                                   headingDegrees: 0, width: 345, height: 255)
    expect(abs(northOffset.x) < 0.001 && abs(northOffset.y + 100) < 0.5 &&
           abs(schematicNorthScreen.x - schematicAnchor.x) < 0.001 &&
           abs(schematicNorthScreen.y - (schematicAnchor.y - 100 * schematicPxPerMeter)) < 0.001,
           "Apple 路线示意按真北局部米坐标朝向 0° 应朝屏幕上方且不做 GCJ 偏移")
    let schematicEastPoint = NiuGeoPoint(
        latitude: schematicRider.latitude,
        longitude: schematicRider.longitude + 100 /
            (NiuNavigationGeometry.metersPerDegreeLatitude * cos(schematicRider.latitude * .pi / 180)))
    let schematicEastScreen = NiuAppleRouteSchematic.screenPoint(for: schematicEastPoint, rider: schematicRider,
                                                                  headingDegrees: 90, width: 345, height: 255)
    expect(abs(schematicEastScreen.x - schematicAnchor.x) < 0.001 &&
           abs(schematicEastScreen.y - (schematicAnchor.y - 100 * schematicPxPerMeter)) < 0.001,
           "Apple 路线示意朝向 90° 时正东应映射到屏幕上方")

    smokeAppleRouteCoordinatePolicy()

    // 3f. 方向解析：目的地措辞优先，道路名中 left/right 不误判，直行/直走可见。
    expect(NiuNavigationGeometry.direction(for: "Your destination is on your left") == .destination,
           "目的地在左侧应视为到达提示而非左转")
    expect(NiuNavigationGeometry.direction(for: "目的地在左侧") == .destination, "中文目的地在左侧不应误判为左转")
    expect(NiuNavigationGeometry.direction(for: "Turn left onto Destination Drive") == .left,
           "道路名中的 Destination 不应误判为到达")
    expect(NiuNavigationGeometry.direction(for: "沿 Left Road 直行") == .straight, "道路名中的 left 不应误判为左转")
    expect(NiuNavigationGeometry.direction(for: "Turn right onto Left Fork Road") == .right,
           "右转进入含 Left 的路名仍应识别为右转")
    expect(NiuNavigationGeometry.direction(for: "直走进入公园路") == .straight, "直走应显示直行指引")
    expect(NiuNavigationGeometry.direction(for: "靠左进入辅路") == .slightLeft &&
           NiuNavigationGeometry.direction(for: "右前方转弯") == .slightRight &&
           NiuNavigationGeometry.direction(for: "向左后方行驶") == .leftBack &&
           NiuNavigationGeometry.direction(for: "右后方转弯") == .rightBack &&
           NiuNavigationGeometry.direction(for: "右转掉头") == .rightUTurn &&
           NiuNavigationGeometry.direction(for: "进入环岛") == .roundaboutEntry &&
           NiuNavigationGeometry.direction(for: "环岛左转") == .roundaboutLeft &&
           NiuNavigationGeometry.direction(for: "进入隧道") == .tunnel,
           "本地 HUD 方向指引覆盖前后左右、右转掉头、环岛和隧道等语义")
    expect(firstManeuver.stepIndex == 1 && abs(firstManeuver.startDistanceMeters - 300) < 0.001,
           "下一动作应携带真实 step 索引与起点距离")

    // 3g. 最近目的地：本机保存、坐标去重、同名不同点保留、上限 10、删除与清空。
    let recentsDefaults = UserDefaults(suiteName: "NiuRecentsSmoke-\(UUID().uuidString)")!
    for index in 0..<12 {
        let item = NiuRecentDestination(name: "地点\(index)", area: "区域\(index)",
                                        latitude: 31.0 + Double(index) * 0.01, longitude: 121.0)
        NiuRecentDestinationsStore.record(item, defaults: recentsDefaults)
    }
    var savedRecents = NiuRecentDestinationsStore.load(defaults: recentsDefaults)
    expect(savedRecents.count == NiuRecentDestinationsStore.maximumCount, "最近目的地最多保存 10 条")
    expect(savedRecents.first?.name == "地点11", "新记录应排在最前")
    let duplicateNear = NiuRecentDestination(name: "地点11-近邻", area: nil, latitude: 31.0 + 11 * 0.01 + 0.00004, longitude: 121.0)
    savedRecents = NiuRecentDestinationsStore.record(duplicateNear, defaults: recentsDefaults)
    expect(savedRecents.count == 10 && savedRecents.first?.name == "地点11-近邻", "约 10 米内同坐标应去重并置顶")
    expect(savedRecents.first?.area == "区域11", "同坐标重记缺少区域时应保留已有区域")
    let sameNameElsewhere = NiuRecentDestination(name: "地点11-近邻", area: nil, latitude: 30.0, longitude: 120.0)
    savedRecents = NiuRecentDestinationsStore.record(sameNameElsewhere, defaults: recentsDefaults)
    expect(savedRecents.count == 10 &&
           savedRecents.filter { $0.name == "地点11-近邻" }.count == 2,
           "同名不同坐标应保留为不同最近目的地")
    let removedRecent = savedRecents[0]
    savedRecents = NiuRecentDestinationsStore.remove(removedRecent, defaults: recentsDefaults)
    expect(savedRecents.count == 9 && !savedRecents.contains { $0.id == removedRecent.id }, "删除应按记录移除")
    _ = NiuRecentDestinationsStore.clear(defaults: recentsDefaults)
    expect(NiuRecentDestinationsStore.load(defaults: recentsDefaults).isEmpty, "清空应移除本机最近目的地")

    // 3h. 语音播报策略：200m/40m 阶段、到达 <15m、字符串 key 去重、过期/偏航静默。
    let leftManeuver = NiuUpcomingManeuver(instruction: "左转进入台山溪西路", distanceMeters: 150, direction: .left,
                                           stepIndex: 1, startDistanceMeters: 300)
    let farVoice = NiuVoiceGuidancePolicy.decision(maneuver: leftManeuver, distanceToDestinationMeters: 500,
                                                   isStale: false, isOffRoute: false)
    expect(farVoice?.stage == .far && farVoice?.languageCode == "zh-CN" &&
           farVoice?.text.contains("150") == true && farVoice?.token == "1|3000|0",
           "200 米接近阶段应播报真实距离与中文指令")
    let nearManeuver = NiuUpcomingManeuver(instruction: "左转进入台山溪西路", distanceMeters: 30, direction: .left,
                                           stepIndex: 1, startDistanceMeters: 300)
    let nearVoice = NiuVoiceGuidancePolicy.decision(maneuver: nearManeuver, distanceToDestinationMeters: 500,
                                                    isStale: false, isOffRoute: false)
    expect(nearVoice?.stage == .near && nearVoice?.token == "1|3000|1", "40 米阶段 key 应区分阶段避免重复")
    expect(NiuVoiceGuidancePolicy.decision(maneuver: leftManeuver, distanceToDestinationMeters: 500,
                                           isStale: true, isOffRoute: false) == nil,
           "定位过期时不得播报")
    expect(NiuVoiceGuidancePolicy.decision(maneuver: leftManeuver, distanceToDestinationMeters: 500,
                                           isStale: false, isOffRoute: true) == nil,
           "偏航时不得播报")
    let arrivalVoice = NiuVoiceGuidancePolicy.decision(maneuver: leftManeuver, distanceToDestinationMeters: 10,
                                                       isStale: false, isOffRoute: false)
    expect(arrivalVoice?.stage == .arrival && arrivalVoice?.token == "arrival", "距真实终点 15 米内应仅到达播报一次")
    expect(NiuVoiceGuidancePolicy.decision(maneuver: nil, distanceToDestinationMeters: 100,
                                           isStale: false, isOffRoute: false) == nil,
           "无下一步且未到终点时不播报")
    let farManeuver = NiuUpcomingManeuver(instruction: "Left turn", distanceMeters: 250, direction: .left,
                                          stepIndex: 0, startDistanceMeters: 0)
    expect(NiuVoiceGuidancePolicy.decision(maneuver: farManeuver, distanceToDestinationMeters: 500,
                                           isStale: false, isOffRoute: false) == nil,
           "超过 200 米不应提前播报")
    let englishManeuver = NiuUpcomingManeuver(instruction: "Turn left", distanceMeters: 100, direction: .left,
                                              stepIndex: 0, startDistanceMeters: 0)
    let englishVoice = NiuVoiceGuidancePolicy.decision(maneuver: englishManeuver, distanceToDestinationMeters: 400,
                                                       isStale: false, isOffRoute: false)
    expect(englishVoice?.languageCode == "en-US" && englishVoice?.text.contains("100") == true,
           "英文指令应使用英文语音与真实距离")
    expect(NiuNavigationGeometry.direction(for: "直行") == .straight && NiuNavigationGeometry.direction(for: "continue straight") == .straight,
           "直行/continue straight 应显示直行指引")

    // 3i. 高德坐标/URL/解析：GCJ02 往返、URL 参数、备选路线、摩托限行与缺失时长。
    let wgsBeijing = NiuGeoPoint(latitude: 39.908, longitude: 116.397)
    let gcjBeijing = NiuAmapCoordinate.wgs84ToGcj02(wgsBeijing)
    expect(abs(gcjBeijing.latitude - wgsBeijing.latitude) > 0.0005 &&
           abs(gcjBeijing.longitude - wgsBeijing.longitude) > 0.0005, "中国境内 WGS84→GCJ02 应产生偏移")
    let roundTripBeijing = NiuAmapCoordinate.gcj02ToWgs84(gcjBeijing)
    expect(abs(roundTripBeijing.latitude - wgsBeijing.latitude) < 0.0002 &&
           abs(roundTripBeijing.longitude - wgsBeijing.longitude) < 0.0002, "GCJ02→WGS84 往返误差应足够小")
    let outsideChina = NiuGeoPoint(latitude: 48.8566, longitude: 2.3522)
    expect(NiuAmapCoordinate.wgs84ToGcj02(outsideChina) == outsideChina, "境外坐标不应应用 GCJ02 偏移")

    let poiURL = NiuAmapWeb.poiSearchURL(keywords: "天安门", key: " test-key ")!
    let poiComponents = URLComponents(url: poiURL, resolvingAgainstBaseURL: false)!
    let poiQuery = Dictionary(uniqueKeysWithValues: (poiComponents.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    expect(poiURL.scheme == "https" && poiURL.host == "restapi.amap.com" && poiURL.path == "/v3/place/text",
           "高德地点搜索应使用 HTTPS restapi.amap.com/v3/place/text")
    expect(poiQuery["key"] == "test-key" && poiQuery["keywords"] == "天安门" &&
           poiQuery["offset"] == "10" && poiQuery["extensions"] == "base", "高德地点搜索参数应完整且去除 Key 空白")
    expect(NiuAmapWeb.poiSearchURL(keywords: "  ", key: "k") == nil &&
           NiuAmapWeb.poiSearchURL(keywords: "x", key: "  ") == nil, "空关键词或空 Key 不得构造 URL")

    let searchOrigin = NiuGeoPoint(latitude: 39.908, longitude: 116.397)
    let searchDestination = NiuGeoPoint(latitude: 39.918, longitude: 116.407)
    let bicycleURL = NiuAmapWeb.directionURL(mode: .bicycle, key: "k", originWgs84: searchOrigin,
                                             destinationWgs84: searchDestination)!
    let bicycleComponents = URLComponents(url: bicycleURL, resolvingAgainstBaseURL: false)!
    let bicycleQuery = Dictionary(uniqueKeysWithValues: (bicycleComponents.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    expect(bicycleURL.path == "/v5/direction/bicycling" && bicycleQuery["strategy"] == "0" &&
           bicycleQuery["alternative_route"] == "3" && bicycleQuery["show_fields"] == "polyline,cost,navi",
           "自行车路线 URL 应包含 strategy=0、alternative_route=3 与 polyline,cost,navi")
    expect(bicycleQuery["origin"] == NiuAmapWeb.formattingGcj02(searchOrigin) &&
           bicycleQuery["destination"] == NiuAmapWeb.formattingGcj02(searchDestination),
           "高德路线起终点应按 GCJ02 经纬度发送")
    let electroURL = NiuAmapWeb.directionURL(mode: .electrobike, key: "k", originWgs84: searchOrigin,
                                             destinationWgs84: searchDestination)!
    let electroQuery = Dictionary(uniqueKeysWithValues: (URLComponents(url: electroURL, resolvingAgainstBaseURL: false)!.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    expect(electroURL.path == "/v5/direction/electrobike" && electroQuery["alternative_route"] == "3" &&
           electroQuery["strategy"] == nil, "电动自行车路线 URL 应使用 alternative_route=3")
    let motorURL = NiuAmapWeb.directionURL(mode: .motor, key: "k", originWgs84: searchOrigin,
                                           destinationWgs84: searchDestination)!
    for mode in NiuAmapVehicleMode.allCases {
        for consent in [true, false] {
            let request = NiuAmapWeb.directionURL(mode: mode, key: "k", originWgs84: searchOrigin,
                destinationWgs84: searchDestination, plate: " 测A12345 ", plateConsent: consent)!
            let items = URLComponents(url: request, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let plate = items.first { $0.name == "plate" }?.value
            expect(plate == (mode == .motor && consent ? "测A12345" : nil), "仅获单独授权的摩托车算路可发号牌")
        }
    }
    expect(NiuAmapWeb.motorPlate(" ", mode: .motor, consent: true) == nil, "空号牌不得发送")
    let motorQuery = Dictionary(uniqueKeysWithValues: (URLComponents(url: motorURL, resolvingAgainstBaseURL: false)!.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    expect(motorURL.path == "/v5/direction/motor" && motorQuery["alternative_route"] == "1" &&
           motorQuery["plate"] == nil, "摩托车路线 URL 应使用 alternative_route=1 且不发送号牌")

    var amapRouteLimiter = NiuAmapRouteRateLimiter()
    expect(amapRouteLimiter.delayBeforeStart(now: 10) == 0, "首条高德路线请求无需等待")
    expect(abs(amapRouteLimiter.delayBeforeStart(now: 10.2) - 0.95) < 0.0001,
           "相邻高德路线请求至少间隔 1.15 秒")
    expect(abs(amapRouteLimiter.delayBeforeStart(now: 10.4) - 1.90) < 0.0001,
           "连续排队的高德路线请求应按槽位依次等待")
    amapRouteLimiter.deferNextStart(until: 15)
    expect(abs(amapRouteLimiter.delayBeforeStart(now: 13) - 2.0) < 0.0001,
           "QPS 退避后下一次高德路线请求必须等待到退避时间")
    let qpsRejected = Data("""
    {"status":"0","info":"CUQPS_HAS_EXCEEDED_THE_LIMIT","infocode":"10004"}
    """.utf8)
    let dailyRejected = Data("""
    {"status":"0","info":"DAILY_QUERY_OVER_LIMIT","infocode":"10003"}
    """.utf8)
    expect(NiuAmapWeb.isQpsRateLimitResponse(qpsRejected), "高德 QPS 超限响应应识别为可退避重试")
    expect(!NiuAmapWeb.isQpsRateLimitResponse(dailyRejected), "高德每日配额耗尽不得自动重试")
    expect(!NiuAmapWeb.isQpsRateLimitResponse(Data("{\"status\":\"1\",\"route\":{}}".utf8)),
           "成功响应不得误判为 QPS 限流")

    let poiJSON = """
    {"status":"1","pois":[{"name":"天安门","address":"东城区","location":"116.397000,39.908000"}]}
    """
    let parsedPois = try NiuAmapWeb.parsePois(data: Data(poiJSON.utf8))
    let duplicateNames = """
    {"status":"1","pois":[{"name":"中心","cityname":"甲市","adname":"北区","address":"一街","location":"116.3,39.9"},
    {"name":"中心","cityname":"甲市","adname":"南区","address":[],"location":"116.4,39.8"}]}
    """
    let choices = try NiuAmapWeb.parsePois(data: Data(duplicateNames.utf8))
    expect(choices.count == 2 && choices[0].area == "甲市 北区 一街" && choices[1].area == "甲市 南区" &&
           choices[0].coordinate != choices[1].coordinate, "同名地点应按区县和坐标保留供选择")

    expect(parsedPois.count == 1 && parsedPois[0].name == "天安门" && parsedPois[0].area == "东城区" &&
           abs(parsedPois[0].coordinate.latitude - 39.908) < 0.01, "高德 POI 解析应保留名称/区域并转回 WGS84")
    do {
        _ = try NiuAmapWeb.parsePois(data: Data("{\"status\":\"0\"}".utf8))
        expect(false, "高德错误状态必须拒绝")
    } catch {}
    let routeJSON = """
    {"status":"1","route":{"paths":[
      {"cost":{"duration":"600"},"steps":[
        {"instruction":"沿长安街向东骑行","road":"长安街","polyline":"116.390000,39.908000;116.400000,39.908000"},
        {"instruction":"左转进入台山溪西路","road":"台山溪西路","polyline":"116.400000,39.908000;116.400000,39.918000"}
      ]},
      {"cost":{"duration":"720"},"steps":[
        {"instruction":"直行绕过公园","polyline":"116.390000,39.908000;116.410000,39.908000;116.410000,39.918000"}
      ]},
      {"steps":[{"instruction":"无时长路线","polyline":"116.390000,39.908000;116.405000,39.918000"}]}
    ]}}
    """
    let amapRoutes = try NiuAmapWeb.parseRoutes(data: Data(routeJSON.utf8), mode: .electrobike)
    expect(amapRoutes.count == 3, "应解析所有有效高德备选路径")
    expect(amapRoutes[0].provider == .amap && amapRoutes[0].name == "长安街" &&
           amapRoutes[0].durationSeconds == 600 && amapRoutes[1].durationSeconds == 720,
           "高德路线顺序、道路名与 duration 应保留")
    expect(amapRoutes[2].durationSeconds == nil, "缺少 cost.duration 时不得编造时长")
    expect(amapRoutes[0].geometry.points.count >= 3 && amapRoutes[0].geometry.steps.count == 2,
           "高德路线几何与步骤应有效解析")
    expect(amapRoutes[0].geometry.upcomingManeuver(traveledMeters: 0)?.instruction == "左转进入台山溪西路",
           "高德步骤起点距离应与几何行进距离对齐")
    let distinctRoutes = NiuRouteOption.distinct([amapRoutes[1], amapRoutes[0], amapRoutes[1]])
    expect(distinctRoutes.map(\.durationSeconds) == [720, 600], "备选路线去重应保留原 provider 顺序")
    expect(NiuRouteOptionSelection.selected(in: distinctRoutes, index: 1)?.durationSeconds == 600 &&
           NiuRouteOptionSelection.selected(in: distinctRoutes, index: 9) == nil, "路线选择应按索引返回对应路线")
    expect(NiuRouteOptionSelection.normalizedIndex(-2, count: 2) == 0 &&
           NiuRouteOptionSelection.normalizedIndex(9, count: 2) == 1 &&
           NiuRouteOptionSelection.normalizedIndex(3, count: 0) == 0, "路线选择索引应安全钳制")
    let motorJSON = """
    {"status":"1","route":{"paths":[
      {"restriction":"1","cost":{"duration":"300"},"steps":[{"instruction":"受限","polyline":"116.390000,39.908000;116.400000,39.908000"}]},
      {"restriction":"0","cost":{"duration":"400"},"steps":[{"instruction":"合法摩托路线","polyline":"116.390000,39.908000;116.405000,39.908000"}]}
    ]}}
    """
    let motorRoutes = try NiuAmapWeb.parseRoutes(data: Data(motorJSON.utf8), mode: .motor)
    let withPlate = try NiuAmapWeb.parseRoutes(data: Data(motorJSON.utf8), mode: .motor, plateSubmitted: true)
    expect(withPlate.first?.notes?.contains("已提交号牌") == true, "使用号牌后应正确提示且不显示号牌内容")
    expect(motorRoutes.count == 1 && motorRoutes[0].geometry.steps.first?.instruction == "合法摩托路线" &&
           motorRoutes[0].notes?.contains("未提交号牌") == true, "摩托车应跳过 restriction=1 并提示未提交号牌")
    let allRestrictedJSON = """
    {"status":"1","route":{"paths":[
      {"restriction":"1","steps":[{"instruction":"受限","polyline":"116.390000,39.908000;116.400000,39.908000"}]}
    ]}}
    """
    do {
        _ = try NiuAmapWeb.parseRoutes(data: Data(allRestrictedJSON.utf8), mode: .motor)
        expect(false, "全部摩托车路线受限时必须报错")
    } catch let error as NiuAmapWebError {
        expect(error == .restrictedRoute, "全部受限应报告 restrictedRoute")
    }
    let unknownRestrictionJSON = """
    {"status":"1","route":{"paths":[
      {"cost":{"duration":"120"},"steps":[{"instruction":"未知限行路线","polyline":"116.390000,39.908000;116.400000,39.908000"}]}
    ]}}
    """
    let unknownMotor = try NiuAmapWeb.parseRoutes(data: Data(unknownRestrictionJSON.utf8), mode: .motor)
    expect(unknownMotor.count == 1 && unknownMotor[0].notes?.contains("限行信息未知") == true &&
           unknownMotor[0].durationSeconds == 120, "未知限行应保留并警告，同时保留可用时长")

    // 3i-1b. ETA 估算、距离/均速、AMap 时长回退与展示策略。
    expect(NiuRouteEtaEstimator.estimatedDurationSeconds(distanceMeters: 10_000, speedKmh: 25) == 1440,
           "10 km at 25 km/h must be 1440s")
    expect(Int((NiuRouteEtaEstimator.estimatedDurationSeconds(distanceMeters: 22_400, speedKmh: 25)! / 60).rounded()) == 54 &&
           Int((NiuRouteEtaEstimator.estimatedDurationSeconds(distanceMeters: 22_900, speedKmh: 25)! / 60).rounded()) == 55,
           "22.4 km ≈ 54 min and 22.9 km ≈ 55 min at 25 km/h")
    var etaEstimator = NiuRouteEtaEstimator()
    expect(etaEstimator.effectiveSpeedKmh == 25 && !etaEstimator.hasLiveEstimate,
           "pre-ride fallback must be 25 km/h")
    func feedEta(_ estimator: inout NiuRouteEtaEstimator, start: TimeInterval, count: Int,
                 speedMps: Double, startLatitude: Double) -> Double {
        var latitude = startLatitude
        for index in 0...count {
            estimator.record(latitude: latitude, longitude: 121,
                             timestamp: start + Double(index),
                             speedMetersPerSecond: speedMps, horizontalAccuracy: 5)
            if index < count { latitude += speedMps / 111_194.9266 }
        }
        return latitude
    }
    let afterMoving = feedEta(&etaEstimator, start: 100, count: 11, speedMps: 20 / 3.6, startLatitude: 31)
    expect(etaEstimator.hasLiveEstimate && abs((etaEstimator.averageSpeedKmh ?? 0) - 20) < 0.2,
           "moving average should adapt to real ~20 km/h")
    let fiveKmEta = etaEstimator.estimatedDurationSeconds(distanceMeters: 5_000) ?? -1
    expect(abs(fiveKmEta - 900) < 10, "5 km at actual ~20 km/h ≈ 900s")
    // Stop time is excluded from moving average.
    for offset in 1...5 {
        etaEstimator.record(latitude: afterMoving, longitude: 121, timestamp: 111 + Double(offset),
                            speedMetersPerSecond: 0, horizontalAccuracy: 5)
    }
    expect(abs((etaEstimator.averageSpeedKmh ?? 0) - 20) < 0.2, "stopped time must not lower average")
    // Invalid/noisy/gap/duplicate/out-of-order samples never produce fake movement.
    var noisyEta = NiuRouteEtaEstimator()
    noisyEta.record(latitude: .nan, longitude: 121, timestamp: 1, speedMetersPerSecond: 5, horizontalAccuracy: 5)
    noisyEta.record(latitude: 31, longitude: 121, timestamp: .nan, speedMetersPerSecond: 5, horizontalAccuracy: 5)
    noisyEta.record(latitude: 31, longitude: 121, timestamp: 2, speedMetersPerSecond: .infinity, horizontalAccuracy: 5)
    noisyEta.record(latitude: 31, longitude: 121, timestamp: 3, speedMetersPerSecond: 5, horizontalAccuracy: 120)
    noisyEta.record(latitude: 31, longitude: 121, timestamp: 4, speedMetersPerSecond: 0.2, horizontalAccuracy: 5)
    noisyEta.record(latitude: 31, longitude: 121, timestamp: 4, speedMetersPerSecond: 0.2, horizontalAccuracy: 5)
    noisyEta.record(latitude: 31, longitude: 121, timestamp: 20, speedMetersPerSecond: 20 / 3.6, horizontalAccuracy: 5)
    noisyEta.record(latitude: 31 + 0.00001, longitude: 121, timestamp: 21, speedMetersPerSecond: 20 / 3.6, horizontalAccuracy: 5)
    expect(!noisyEta.hasLiveEstimate && noisyEta.effectiveSpeedKmh == 25,
           "invalid/noisy/short samples keep 25 fallback")
    var gapEta = NiuRouteEtaEstimator()
    gapEta.record(latitude: 31, longitude: 121, timestamp: 1, speedMetersPerSecond: 20 / 3.6, horizontalAccuracy: 5)
    gapEta.record(latitude: 31.01, longitude: 121, timestamp: 20, speedMetersPerSecond: 20 / 3.6, horizontalAccuracy: 5)
    expect(!gapEta.hasLiveEstimate, "GPS gap > 8s must be ignored")
    etaEstimator.reset()
    expect(etaEstimator.effectiveSpeedKmh == 25 && !etaEstimator.hasLiveEstimate,
           "reset restores pre-ride fallback")

    let etaGeometry = NiuRouteGeometry(points: [NiuGeoPoint(latitude: 31, longitude: 121),
                                                NiuGeoPoint(latitude: 31.2, longitude: 121)],
                                       steps: [], expectedTravelTime: 600)!
    let amapValidOption = NiuRouteOption(geometry: etaGeometry, name: nil, durationSeconds: 600,
                                         notes: nil, provider: .amap)
    let amapMissingOption = NiuRouteOption(geometry: etaGeometry, name: nil, durationSeconds: nil,
                                           notes: nil, provider: .amap)
    let appleOption = NiuRouteOption(geometry: etaGeometry, name: nil, durationSeconds: 100,
                                     notes: nil, provider: .apple)
    expect(!NiuRouteEtaPresentation.usesDistanceEstimate(amapValidOption) &&
           NiuRouteEtaPresentation.optionDurationSeconds(amapValidOption, speedKmh: 25) == 600,
           "valid AMap provider duration stays unchanged")
    expect(NiuRouteEtaPresentation.usesDistanceEstimate(amapMissingOption) &&
           abs((NiuRouteEtaPresentation.optionDurationSeconds(amapMissingOption, speedKmh: 25) ?? -1) -
               etaGeometry.totalMeters * 3.6 / 25) < 0.01,
           "missing AMap duration uses the same 25 km/h distance estimate")
    expect(NiuRouteEtaPresentation.usesDistanceEstimate(appleOption) &&
           abs((NiuRouteEtaPresentation.optionDurationSeconds(appleOption, speedKmh: 25) ?? -1) -
               etaGeometry.totalMeters * 3.6 / 25) < 0.01,
           "Apple route cards use distance estimate not provider duration")
    let amapRemaining = NiuRouteEtaPresentation.remainingDurationSeconds(
        option: amapValidOption, geometry: etaGeometry, remainingMeters: etaGeometry.totalMeters / 2,
        speedKmh: 25) ?? -1
    expect(abs(amapRemaining - 300) < 0.1, "valid AMap remaining duration scales by remaining fraction")
    let appleRemaining = NiuRouteEtaPresentation.remainingDurationSeconds(
        option: appleOption, geometry: etaGeometry, remainingMeters: etaGeometry.totalMeters / 2,
        speedKmh: 25) ?? -1
    expect(abs(appleRemaining - etaGeometry.totalMeters / 2 * 3.6 / 25) < 0.01,
           "Apple remaining ETA uses remaining distance directly")

    // Fixed navigation ETA anchor: countdown across GPS gaps, fixed arrival clock, clamp at zero.
    let etaStart = 1_700_000_000.0
    let plannedAnchor = NiuRouteEtaPresentation.plannedNavigationAnchor(
        option: amapValidOption, geometry: etaGeometry, now: etaStart)!
    expect(abs(plannedAnchor.deadlineEpochSeconds - (etaStart + 600)) < 0.01 &&
           abs(plannedAnchor.remainingMeters - etaGeometry.totalMeters) < 0.01 &&
           !plannedAnchor.estimated,
           "planned navigation anchor uses full planned duration and distance")
    let progressedAnchor = NiuRouteEtaPresentation.navigationAnchor(
        option: amapValidOption, geometry: etaGeometry,
        remainingMeters: etaGeometry.totalMeters / 2, speedKmh: 25, now: etaStart)!
    expect(abs(progressedAnchor.deadlineEpochSeconds - (etaStart + 300)) < 0.01 &&
           abs(progressedAnchor.remainingMeters - etaGeometry.totalMeters / 2) < 0.01,
           "accepted on-route progress derives deadline from remaining fraction")
    var utcCalendar = Calendar(identifier: .gregorian)
    utcCalendar.timeZone = TimeZone(identifier: "UTC")!
    let atStart = NiuRouteEtaPresentation.display(anchor: progressedAnchor, now: etaStart, calendar: utcCalendar)
    let afterGap = NiuRouteEtaPresentation.display(anchor: progressedAnchor, now: etaStart + 130,
                                                   calendar: utcCalendar)
    expect(atStart.minutes == 5 && afterGap.minutes == 3 &&
           atStart.arrival == afterGap.arrival &&
           abs(afterGap.remainingMeters - progressedAnchor.remainingMeters) < 0.01,
           "ETA counts down during GPS gaps with fixed arrival clock and retained distance")
    let expired = NiuRouteEtaPresentation.display(anchor: progressedAnchor, now: etaStart + 900,
                                                  calendar: utcCalendar)
    expect(expired.minutes == 0 && expired.arrival == atStart.arrival && expired.km == afterGap.km,
           "expired ETA clamps minutes at zero without changing arrival clock or fake movement")
    expect(NiuRouteEtaPresentation.plannedNavigationAnchor(option: nil, geometry: etaGeometry,
                                                           now: etaStart) == nil,
           "missing route option never invents a planned ETA anchor")

    // Navigation progress anchor: display-only fraction stays continuous across automatic reroutes.
    var navProgress = NiuNavigationProgressState()
    expect(abs(navProgress.accept(rawFraction: 0.4, onRoute: true) - 0.4) < 0.000001,
           "initial route progress starts at 40%")
    navProgress.installAutoReplanAnchor(replacementStartFraction: 0.0)
    expect(abs(navProgress.displayedFraction(rawFraction: 0.0, onRoute: true) - 0.4) < 0.000001,
           "successful reroute pins displayed progress at 40%")
    expect(abs(navProgress.accept(rawFraction: 0.5, onRoute: true) - 0.7) < 0.000001,
           "halfway along the first replacement leg maps to 70%")
    navProgress.installAutoReplanAnchor(replacementStartFraction: 0.0)
    expect(abs(navProgress.displayedFraction(rawFraction: 0.0, onRoute: true) - 0.7) < 0.000001,
           "second automatic reroute keeps 70%")
    expect(abs(navProgress.accept(rawFraction: 0.5, onRoute: true) - 0.85) < 0.000001,
           "halfway along the second replacement leg maps to 85%")
    expect(abs(navProgress.accept(rawFraction: 1.0, onRoute: true) - 1.0) < 0.000001,
           "replacement route arrival reaches 100%")

    var offsetProgress = NiuNavigationProgressState()
    _ = offsetProgress.accept(rawFraction: 0.4, onRoute: true)
    offsetProgress.installAutoReplanAnchor(replacementStartFraction: 0.1)
    expect(abs(offsetProgress.displayedFraction(rawFraction: 0.1, onRoute: true) - 0.4) < 0.000001,
           "already advanced replacement start does not jump")
    expect(abs(offsetProgress.accept(rawFraction: 0.55, onRoute: true) - 0.7) < 0.000001,
           "normalized remaining span maps halfway to 70%")
    expect(abs(offsetProgress.displayedFraction(rawFraction: 0.55, onRoute: true) - 0.7) < 0.000001 &&
           abs(offsetProgress.displayedFraction(rawFraction: 0.55, onRoute: true) - 0.7) < 0.000001,
           "repeated renders do not accumulate progress")

    var retainedProgress = NiuNavigationProgressState()
    _ = retainedProgress.accept(rawFraction: 0.4, onRoute: true)
    retainedProgress.installAutoReplanAnchor(replacementStartFraction: 0.0)
    _ = retainedProgress.accept(rawFraction: 0.5, onRoute: true)
    expect(abs(retainedProgress.accept(rawFraction: 0.35, onRoute: true) - 0.7) < 0.000001,
           "GPS noise regression keeps last displayed progress")
    expect(abs(retainedProgress.accept(rawFraction: nil, onRoute: true) - 0.7) < 0.000001 &&
           abs(retainedProgress.accept(rawFraction: .nan, onRoute: true) - 0.7) < 0.000001 &&
           abs(retainedProgress.accept(rawFraction: .infinity, onRoute: true) - 0.7) < 0.000001 &&
           abs(retainedProgress.accept(rawFraction: 0.9, onRoute: false) - 0.7) < 0.000001,
           "missing invalid off-route samples preserve displayed progress")

    retainedProgress.reset()
    expect(retainedProgress.anchor == nil &&
           abs(retainedProgress.accept(rawFraction: 0.2, onRoute: true) - 0.2) < 0.000001,
           "reset clears anchor for a new navigation")
    let clampedProgress = retainedProgress.installAutoReplanAnchor(
        previousDisplayedFraction: .nan, replacementStartFraction: .infinity)
    expect(abs(clampedProgress - 0.2) < 0.000001 &&
           abs((retainedProgress.anchor?.baseFraction ?? -1) - 0.2) < 0.000001 &&
           abs((retainedProgress.anchor?.startFraction ?? -1) - 0.0) < 0.000001,
           "invalid replacement anchor data clamps safely")
    var highProgress = NiuNavigationProgressState()
    var lowProgress = NiuNavigationProgressState()
    expect(abs(highProgress.accept(rawFraction: 5, onRoute: true) - 1.0) < 0.000001 &&
           abs(lowProgress.accept(rawFraction: -2, onRoute: true) - 0.0) < 0.000001,
           "finite fractions clamp to 0...1")
    let badProgress = NiuNavigationProgressState(
        anchor: NiuNavigationProgressAnchor(baseFraction: .nan, startFraction: .infinity),
        lastDisplayedFraction: .nan)
    expect(abs(badProgress.displayedFraction(rawFraction: 0.5, onRoute: true) - 0.5) < 0.000001,
           "invalid anchor falls back to safe finite mapping")

    let rawDurationJSON = """
    {"status":"1","route":{"paths":[
      {"cost":{"duration":"bad"},"duration":321,"steps":[{"instruction":"raw fallback","polyline":"116.390000,39.908000;116.400000,39.908000"}]},
      {"duration":"450","steps":[{"instruction":"string raw","polyline":"116.390000,39.908000;116.405000,39.908000"}]},
      {"cost":{"duration":-5},"duration":999999999,"steps":[{"instruction":"invalid","polyline":"116.390000,39.908000;116.410000,39.908000"}]}
    ]}}
    """
    let rawDurationRoutes = try NiuAmapWeb.parseRoutes(data: Data(rawDurationJSON.utf8), mode: .electrobike)
    expect(rawDurationRoutes.count == 3 && rawDurationRoutes[0].durationSeconds == 321 &&
           rawDurationRoutes[1].durationSeconds == 450 && rawDurationRoutes[2].durationSeconds == nil,
           "AMap raw path.duration fallback accepts valid positive finite values and keeps invalid nil")

    // 3i-1c. Open-Meteo weather consent stays independent of AMap and old AMap weather keys.
    expect(!NiuOpenMeteoWeatherPolicy.requestAllowed(weatherEnabled: false, hasFix: true, locationAuthorized: true),
           "Open-Meteo weather request is rejected while its switch is off")
    expect(NiuOpenMeteoWeatherPolicy.requestAllowed(weatherEnabled: true, hasFix: true, locationAuthorized: true) &&
           !NiuOpenMeteoWeatherPolicy.requestAllowed(weatherEnabled: true, hasFix: false, locationAuthorized: true) &&
           !NiuOpenMeteoWeatherPolicy.requestAllowed(weatherEnabled: true, hasFix: true, locationAuthorized: false),
           "Open-Meteo weather requires its own consent, fix and location permission")
    expect(NiuAmapConsentPolicy.amapRouteAllowed(provider: .amap, amapConsent: true, hasKey: true) &&
           !NiuAmapConsentPolicy.amapRouteAllowed(provider: .apple, amapConsent: true, hasKey: true) &&
           !NiuAmapConsentPolicy.amapRouteAllowed(provider: .amap, amapConsent: false, hasKey: true),
           "AMap routing consent stays scoped to AMap routes")
    let consentSuite = "NiuAmapPrompt-\(UUID().uuidString)"
    let consentDefaults = UserDefaults(suiteName: consentSuite)!
    defer { consentDefaults.removePersistentDomain(forName: consentSuite) }
    expect(NiuRouteProviderSettings.shouldPromptForAmap(mode: .liveMap, defaults: consentDefaults) &&
           !NiuRouteProviderSettings.shouldPromptForAmap(mode: .rideDashboard, defaults: consentDefaults) &&
           !NiuRouteProviderSettings.amapConsent(defaults: consentDefaults), "first map entry asks without opting in")
    NiuRouteProviderSettings.markAmapPromptHandled(defaults: consentDefaults)
    expect(!NiuRouteProviderSettings.shouldPromptForAmap(mode: .liveMap, defaults: consentDefaults) &&
           !NiuRouteProviderSettings.amapConsent(defaults: consentDefaults), "decline persists without granting")
    consentDefaults.removePersistentDomain(forName: consentSuite)
    NiuRouteProviderSettings.setAmapConsent(true, defaults: consentDefaults)
    expect(!NiuRouteProviderSettings.shouldPromptForAmap(mode: .liveMap, defaults: consentDefaults),
           "existing consent skips the prompt")
    let openMeteoDefaults = UserDefaults(suiteName: "NiuOpenMeteoConsent-\(UUID().uuidString)")!
    expect(NiuRouteProviderSettings.mapWeatherEnabled(defaults: openMeteoDefaults) &&
           NiuDashWeatherSettings.isEnabled(defaults: openMeteoDefaults),
           "Open-Meteo map/dashboard switches default on independently")
    NiuRouteProviderSettings.setMapWeatherEnabled(false, defaults: openMeteoDefaults)
    expect(!NiuRouteProviderSettings.mapWeatherEnabled(defaults: openMeteoDefaults) &&
           NiuDashWeatherSettings.isEnabled(defaults: openMeteoDefaults),
           "explicit map off sticks while dashboard keeps default on")
    openMeteoDefaults.set(true, forKey: "niu.map.appleWeather.v1")
    openMeteoDefaults.set(true, forKey: "niu.dash.weather.v1")
    expect(!NiuRouteProviderSettings.mapWeatherEnabled(defaults: openMeteoDefaults) &&
           NiuDashWeatherSettings.isEnabled(defaults: openMeteoDefaults),
           "previous AMap weather consent keys are never repurposed")
    NiuRouteProviderSettings.setMapWeatherEnabled(true, defaults: openMeteoDefaults)
    expect(NiuRouteProviderSettings.mapWeatherEnabled(defaults: openMeteoDefaults) &&
           NiuDashWeatherSettings.isEnabled(defaults: openMeteoDefaults),
           "map Open-Meteo switch persists independently")
    NiuDashWeatherSettings.setEnabled(false, defaults: openMeteoDefaults)
    expect(NiuRouteProviderSettings.mapWeatherEnabled(defaults: openMeteoDefaults) &&
           !NiuDashWeatherSettings.isEnabled(defaults: openMeteoDefaults),
           "explicit dashboard off sticks while map stays on")
    NiuRouteProviderSettings.setMapWeatherEnabled(false, defaults: openMeteoDefaults)
    expect(!NiuRouteProviderSettings.mapWeatherEnabled(defaults: openMeteoDefaults) &&
           !NiuDashWeatherSettings.isEnabled(defaults: openMeteoDefaults),
           "map weather switch can be turned off independently")
    expect(NiuPreviewPolicy.allowsBackgroundKeepAlive(casting: true, mode: .liveMap, settingOn: true) &&
           !NiuPreviewPolicy.allowsBackgroundKeepAlive(casting: false, mode: .liveMap, settingOn: true) &&
           !NiuPreviewPolicy.allowsBackgroundKeepAlive(casting: true, mode: .liveMap, settingOn: false) &&
           !NiuPreviewPolicy.allowsBackgroundKeepAlive(casting: true, mode: .carPlay, settingOn: true),
           "background keep alive only when actually casting map/dashboard and setting on")
    for destination in [NiuMapDestination.bluetoothPreview, .bluetoothOutput, .standard] {
        expect(destination.hidesNavigationCards(useNiuPrompts: true) == (destination != .standard),
               "Bluetooth preview and output suppress turn and ETA cards together")
        expect(!destination.hidesNavigationCards(useNiuPrompts: false),
               "turn and ETA cards return when NIU prompts are disabled")
    }
    expect(NiuPreviewPolicy.supportsLocalPreview(.liveMap) && NiuPreviewPolicy.supportsLocalPreview(.rideDashboard) &&
           !NiuPreviewPolicy.supportsLocalPreview(.carPlay),
           "only map/dashboard have local preview")
    expect(NiuPreviewPolicy.allowsBackgroundLocation(requested: true, running: true, mode: .liveMap,
                                                      authorized: true, backgroundModeDeclared: true) &&
           !NiuPreviewPolicy.allowsBackgroundLocation(requested: true, running: true, mode: .liveMap,
                                                       authorized: false, backgroundModeDeclared: true) &&
           !NiuPreviewPolicy.allowsBackgroundLocation(requested: true, running: true, mode: .liveMap,
                                                       authorized: true, backgroundModeDeclared: false) &&
           !NiuPreviewPolicy.allowsBackgroundLocation(requested: true, running: true, mode: .carPlay,
                                                       authorized: true, backgroundModeDeclared: true) &&
           !NiuPreviewPolicy.allowsBackgroundLocation(requested: false, running: true, mode: .rideDashboard,
                                                       authorized: true, backgroundModeDeclared: true),
           "background location only for enabled authorized map/dashboard cast with plist mode")

    // 3i-2. Open-Meteo 独立天气 URL/解析（不依赖高德逆地理或 Key）。
    let openMeteoURL = NiuOpenMeteoWeather.url(latitude: 39.90874, longitude: 116.39751)!
    expect(openMeteoURL.absoluteString ==
           "https://api.open-meteo.com/v1/forecast?latitude=39.9087&longitude=116.3975&current=temperature_2m,weather_code&daily=temperature_2m_max,temperature_2m_min&timezone=auto&forecast_days=1",
           "Open-Meteo 天气 URL 必须使用 HTTPS、4 位 POSIX 坐标与指定参数")
    let negativeOpenMeteoURL = NiuOpenMeteoWeather.url(latitude: -12.34567, longitude: 98.76544)!
    expect(negativeOpenMeteoURL.absoluteString.contains("latitude=-12.3457") &&
           negativeOpenMeteoURL.absoluteString.contains("longitude=98.7654") &&
           !negativeOpenMeteoURL.absoluteString.contains("key="),
           "Open-Meteo URL 使用 POSIX 负坐标且不需要 AMap Key")
    expect(NiuOpenMeteoWeather.url(latitude: 91, longitude: 0) == nil &&
           NiuOpenMeteoWeather.url(latitude: 0, longitude: 181) == nil &&
           NiuOpenMeteoWeather.url(latitude: .nan, longitude: 0) == nil,
           "非法坐标不得请求 Open-Meteo")
    let openMeteoJSON = """
    {"current":{"temperature_2m":23.6,"weather_code":2},
     "daily":{"temperature_2m_max":[28.4],"temperature_2m_min":[18.2]}}
    """
    let parsedOpenMeteo = try NiuOpenMeteoWeather.parse(data: Data(openMeteoJSON.utf8))
    expect(parsedOpenMeteo.temperatureC == 24 && parsedOpenMeteo.weatherCode == 2 &&
           parsedOpenMeteo.condition == "多云" && parsedOpenMeteo.dayMaxC == 28 &&
           parsedOpenMeteo.dayMinC == 18 &&
           parsedOpenMeteo.display.temperature == "24" && parsedOpenMeteo.display.condition == "多云",
           "Open-Meteo 解析温度、WMO 中文天气与每日最高/最低")
    let wmoTable: [Int: String] = [
        0: "晴", 1: "大部晴", 2: "多云", 3: "阴", 45: "雾", 48: "雾",
        51: "毛毛雨", 53: "毛毛雨", 55: "毛毛雨", 56: "毛毛雨", 57: "毛毛雨",
        61: "小雨", 80: "小雨", 63: "中雨", 81: "中雨", 65: "大雨", 82: "大雨",
        66: "冻雨", 67: "冻雨", 71: "小雪", 85: "小雪", 73: "中雪",
        75: "大雪", 86: "大雪", 77: "雪粒", 95: "雷暴", 96: "雷暴冰雹",
        99: "雷暴冰雹", -1: "未知", 999: "未知"
    ]
    for (code, phrase) in wmoTable {
        expect(NiuOpenMeteoWeather.phrase(for: code) == phrase, "WMO 天气码 \(code) 映射错误")
    }
    do {
        _ = try NiuOpenMeteoWeather.parse(data: Data("{\"current\":{\"weather_code\":1}}".utf8))
        expect(false, "Open-Meteo 缺少气温必须失败")
    } catch let error as NiuOpenMeteoWeatherError {
        expect(error == .missingTemperature && error.message.contains("气温"), "缺少气温错误应说明原因")
    } catch {
        expect(false, "缺少气温应抛出明确错误")
    }
    do {
        _ = try NiuOpenMeteoWeather.parse(data: Data("not json".utf8))
        expect(false, "Open-Meteo 非 JSON 必须失败")
    } catch {}
    let parsedUnknownCode = try NiuOpenMeteoWeather.parse(data: Data("{\"current\":{\"temperature_2m\":\"12.4\"}}".utf8))
    expect(parsedUnknownCode.temperatureC == 12 && parsedUnknownCode.condition == "未知" &&
           parsedUnknownCode.dayMaxC == nil, "缺省天气码应为未知且不虚构每日温度")
    do {
        _ = try NiuOpenMeteoWeather.parse(data: Data("{\"current\":{\"temperature_2m\":1e300}}".utf8))
        expect(false, "超界温度必须拒绝而不是溢出崩溃")
    } catch let error as NiuOpenMeteoWeatherError {
        expect(error == .invalidResponse, "超界温度应返回格式无效")
    } catch {
        expect(false, "超界温度应抛出格式错误")
    }
    let hugeCode = try NiuOpenMeteoWeather.parse(data: Data("{\"current\":{\"temperature_2m\":20,\"weather_code\":1e300}}".utf8))
    expect(hugeCode.condition == "未知" && hugeCode.weatherCode == -1, "超界天气码应降级为未知")
    let hugeDaily = try NiuOpenMeteoWeather.parse(data: Data("""
    {"current":{"temperature_2m":20,"weather_code":0},
     "daily":{"temperature_2m_max":[1e300],"temperature_2m_min":[-1e300]}}
    """.utf8))
    expect(hugeDaily.dayMaxC == nil && hugeDaily.dayMinC == nil && hugeDaily.condition == "晴",
           "超界每日温度不得溢出且不影响当前天气")

    // 3i-3. 高德静态底图 URL、Web Mercator 投影与跟随旋转投影。
    let gcjCenter = NiuGeoPoint(latitude: 39.908, longitude: 116.397)
    let staticMapURL = NiuAmapWeb.staticMapURL(centerGcj02: gcjCenter, zoom: 16,
                                                width: 800, height: 260, key: " test-key ")!
    let staticComponents = URLComponents(url: staticMapURL, resolvingAgainstBaseURL: false)!
    let staticQuery = Dictionary(uniqueKeysWithValues: (staticComponents.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    expect(staticMapURL.scheme == "https" && staticMapURL.host == "restapi.amap.com" &&
           staticMapURL.path == "/v3/staticmap", "高德静态底图应使用 HTTPS restapi.amap.com/v3/staticmap")
    expect(staticQuery["location"] == "116.397000,39.908000" && staticQuery["zoom"] == "16" &&
           staticQuery["size"] == "800*260" && staticQuery["scale"] == "2" && staticQuery["key"] == "test-key",
           "静态底图参数应含六位小数 GCJ 中心、zoom、size、scale 与 key")
    expect(NiuAmapWeb.staticMapURL(centerGcj02: gcjCenter, zoom: 17, width: 800, height: 260, key: "k")?.query?.contains("scale=1") == true &&
           NiuAmapWeb.staticMapURL(centerGcj02: gcjCenter, zoom: 16, width: 800, height: 260, key: "k", highDensity: false)?.query?.contains("scale=1") == true,
           "最高缩放级别与高清失败回退应使用普通图")
    expect(staticQuery["traffic"] == nil && staticQuery["markers"] == nil,
           "静态底图不得请求路况或标记参数")
    expect(NiuAmapWeb.staticMapURL(centerGcj02: gcjCenter, zoom: 0, width: 800, height: 260, key: "k") == nil &&
           NiuAmapWeb.staticMapURL(centerGcj02: gcjCenter, zoom: 18, width: 800, height: 260, key: "k") == nil &&
           NiuAmapWeb.staticMapURL(centerGcj02: gcjCenter, zoom: 16, width: 0, height: 260, key: "k") == nil &&
           NiuAmapWeb.staticMapURL(centerGcj02: gcjCenter, zoom: 16, width: 1025, height: 260, key: "k") == nil &&
           NiuAmapWeb.staticMapURL(centerGcj02: gcjCenter, zoom: 16, width: 800, height: 260, key: " ") == nil,
           "静态底图应拒绝 zoom/size/空 Key 等非法参数")

    let worldOrigin = NiuAmapStaticMapProjection.worldPoint(forGcj02: NiuGeoPoint(latitude: 0, longitude: 0), zoom: 1)!
    expect(abs(worldOrigin.x - 256) < 0.0001 && abs(worldOrigin.y - 256) < 0.0001,
           "Web Mercator zoom1 时 (0,0) 应位于世界像素中心 (256,256)")
    let worldZ16 = NiuAmapStaticMapProjection.worldPoint(forWGS84: searchOrigin, zoom: 16)!
    let worldZ17 = NiuAmapStaticMapProjection.worldPoint(forWGS84: searchOrigin, zoom: 17)!
    expect(abs(worldZ17.x - worldZ16.x * 2) < 0.001 && abs(worldZ17.y - worldZ16.y * 2) < 0.001,
           "zoom+1 时世界像素坐标应翻倍")
    let gcjDirect = NiuAmapStaticMapProjection.worldPoint(forGcj02: searchOrigin, zoom: 17)!
    expect(abs(worldZ17.x - gcjDirect.x) > 0.1 || abs(worldZ17.y - gcjDirect.y) > 0.1,
           "WGS84 投影前必须转换为 GCJ02")
    let clampedNorth = NiuAmapStaticMapProjection.worldPoint(forGcj02: NiuGeoPoint(latitude: 90, longitude: 0), zoom: 1)!
    expect(clampedNorth.y >= 0 && clampedNorth.y < 0.01, "高纬投影应钳制到 Web Mercator 有效范围")

    let fitPoints = [NiuGeoPoint(latitude: 31.0, longitude: 121.0),
                     NiuGeoPoint(latitude: 31.02, longitude: 121.04)]
    let viewport = NiuAmapStaticMapProjection.fittedViewport(pointsWGS84: fitPoints, width: 800, height: 260, padding: 24)!
    expect((1...17).contains(viewport.zoom), "总览适配 zoom 应在 1..17")
    for point in fitPoints {
        let mapped = viewport.screenPoint(forWGS84: point)!
        expect(mapped.x >= 24 - 0.5 && mapped.x <= 800 - 24 + 0.5 &&
               mapped.y >= 24 - 0.5 && mapped.y <= 260 - 24 + 0.5,
               "总览适配应把全部坐标放入带 padding 的实际请求尺寸")
    }
    let viewportCenterWorld = NiuAmapStaticMapProjection.worldPoint(forGcj02: viewport.centerGcj02, zoom: viewport.zoom)!
    expect(abs((viewportCenterWorld.x - viewport.originWorldX) - 400) < 0.01 &&
           abs((viewportCenterWorld.y - viewport.originWorldY) - 130) < 0.01,
           "总览中心应位于请求图像正中")
    expect(NiuAmapStaticMapProjection.fittedViewport(pointsWGS84: [], width: 800, height: 260) == nil,
           "无坐标不得生成静态底图范围")

    expect(NiuAmapStaticMapProjection.followingZoom(latitude: 60, targetHeightPixels: 260, speedKmh: 0) == 16 &&
           (1...17).contains(NiuAmapStaticMapProjection.followingZoom(latitude: 31, targetHeightPixels: 255, speedKmh: 25)),
           "跟随即时 zoom 应按纬度/可见高度选择并保持在有效范围")
    let anchor = NiuAmapStaticMapProjection.followingAnchor(width: 345, height: 255)
    expect(abs(anchor.x - 172.5) < 0.001 && abs(anchor.y - 255 * 0.68) < 0.001,
           "跟随时骑行者应位于 (0.5w, 0.68h)")
    let riderWorld = NiuMapProjectedPoint(x: 1000, y: 2000)
    let affineNorth = NiuAmapStaticMapProjection.followingAffine(riderWorld: riderWorld, headingDegrees: 0, anchor: anchor)
    let northWorld = NiuMapProjectedPoint(x: 1000, y: 1950)
    let northScreen = affineNorth.apply(northWorld)
    expect(abs(northScreen.x - anchor.x) < 0.001 && abs(northScreen.y - (anchor.y - 50)) < 0.001,
           "heading=0 时正北应映射到屏幕上方向")
    let eastWorld = NiuMapProjectedPoint(x: 1050, y: 2000)
    let eastScreen = affineNorth.apply(eastWorld)
    expect(abs(eastScreen.x - (anchor.x + 50)) < 0.001 && abs(eastScreen.y - anchor.y) < 0.001,
           "heading=0 时正东应映射到屏幕右侧")
    let affineEast = NiuAmapStaticMapProjection.followingAffine(riderWorld: riderWorld, headingDegrees: 90, anchor: anchor)
    let forwardEast = affineEast.apply(eastWorld)
    expect(abs(forwardEast.x - anchor.x) < 0.001 && abs(forwardEast.y - (anchor.y - 50)) < 0.001,
           "heading=90 时前进方向应朝屏幕上方")
    let inverseNorth = NiuAmapStaticMapProjection.followingWorldPoint(forScreen: northScreen, riderWorld: riderWorld,
                                                                      headingDegrees: 0, anchor: anchor)
    expect(abs(inverseNorth.x - northWorld.x) < 0.001 && abs(inverseNorth.y - northWorld.y) < 0.001,
           "屏幕到世界坐标反投影应可逆")
    let coverRiderWorld = NiuAmapStaticMapProjection.worldPoint(forWGS84: searchOrigin, zoom: 17)!
    expect(NiuAmapStaticMapProjection.followingBasemapCovers(
        riderWGS84: searchOrigin, headingDegrees: 45, targetWidth: 800, targetHeight: 260,
        basemapZoom: 17, basemapOriginX: coverRiderWorld.x - 512, basemapOriginY: coverRiderWorld.y - 512,
        basemapWidth: 1024, basemapHeight: 1024, margin: 8), "1024 方形底图应覆盖旋转后的目标区域")
    expect(!NiuAmapStaticMapProjection.followingBasemapCovers(
        riderWGS84: searchOrigin, headingDegrees: 0, targetWidth: 800, targetHeight: 260,
        basemapZoom: 17, basemapOriginX: coverRiderWorld.x + 1000, basemapOriginY: coverRiderWorld.y - 512,
        basemapWidth: 1024, basemapHeight: 1024, margin: 8), "接近底图边缘时必须判定需要重取")

    // 3i-4. 输出尺寸大于 1024 的总览等比缩放请求，以及 1024×600 跟随缩放后旋转覆盖。
    let wideRequest = NiuAmapStaticMapProjection.requestDimensions(outputWidth: 1920, outputHeight: 1080)!
    expect(wideRequest.width == 1024 && wideRequest.height == 576 &&
           abs(wideRequest.scaleX - 1.875) < 0.0001 && abs(wideRequest.scaleY - 1.875) < 0.0001,
           "1920×1080 总览请求应等比缩到 1024×576 并以同一倍率放大绘制")
    let normalRequest = NiuAmapStaticMapProjection.requestDimensions(outputWidth: 800, outputHeight: 260)!
    expect(normalRequest.width == 800 && normalRequest.height == 260 &&
           normalRequest.scaleX == 1 && normalRequest.scaleY == 1,
           "800×260 总览请求保持原尺寸与单位倍率")
    let followScale = NiuAmapStaticMapProjection.followingPixelsPerWorldPixel(
        latitude: searchOrigin.latitude, zoom: 17, targetWidth: 1024, targetHeight: 600, speedKmh: 0)
    expect(followScale > 1 &&
           followScale >= hypot(0.5 * 1024, 0.68 * 600) / 410 - 0.0001,
           "跟随缩放应至少满足 1024×600 旋转后的覆盖下界")
    expect(!NiuAmapStaticMapProjection.followingBasemapCovers(
        riderWGS84: searchOrigin, headingDegrees: 45, targetWidth: 1024, targetHeight: 600,
        basemapZoom: 17, basemapOriginX: coverRiderWorld.x - 512, basemapOriginY: coverRiderWorld.y - 512,
        basemapWidth: 1024, basemapHeight: 1024, scale: 1, margin: 2),
        "单位倍率无法覆盖 1024×600 旋转目标")
    expect(NiuAmapStaticMapProjection.followingBasemapCovers(
        riderWGS84: searchOrigin, headingDegrees: 45, targetWidth: 1024, targetHeight: 600,
        basemapZoom: 17, basemapOriginX: coverRiderWorld.x - 512, basemapOriginY: coverRiderWorld.y - 512,
        basemapWidth: 1024, basemapHeight: 1024, scale: followScale, margin: 2),
        "缩放投影后 1024×600 旋转目标应被底图覆盖")
    expect(NiuAmapStaticMapProjection.followingBasemapCovers(
        riderWGS84: searchOrigin, headingDegrees: 45, targetWidth: 1024, targetHeight: 600,
        basemapZoom: 17, basemapOriginX: coverRiderWorld.x - 512, basemapOriginY: coverRiderWorld.y - 512,
        basemapWidth: 1024, basemapHeight: 1024, scale: followScale, margin: 55),
        "1024×600 缩放投影应留出预取边缘余量")
    let scaledAffine = NiuAmapStaticMapProjection.followingAffine(riderWorld: riderWorld, headingDegrees: 0,
                                                                  anchor: anchor, scale: 2)
    let scaledEast = scaledAffine.apply(eastWorld)
    expect(abs(scaledEast.x - (anchor.x + 100)) < 0.001 && abs(scaledEast.y - anchor.y) < 0.001,
           "显式倍率应同时作用于投影与图像")
    let scaledInverse = NiuAmapStaticMapProjection.followingWorldPoint(forScreen: scaledEast, riderWorld: riderWorld,
                                                                       headingDegrees: 0, anchor: anchor, scale: 2)
    expect(abs(scaledInverse.x - eastWorld.x) < 0.001 && abs(scaledInverse.y - eastWorld.y) < 0.001,
           "缩放投影反算应保持可逆")

    // 3i-5. 高德静态底图真实视口边距、局部连续显示与动态预取阈值。
    let followMetrics = NiuAmapStaticMapProjection.followingBasemapMetrics(
        riderWGS84: searchOrigin, headingDegrees: 45, targetWidth: 1024, targetHeight: 600,
        basemapZoom: 17, basemapOriginX: coverRiderWorld.x - 512, basemapOriginY: coverRiderWorld.y - 512,
        basemapWidth: 1024, basemapHeight: 1024, scale: followScale)!
    expect(followMetrics.minimumCornerMarginPixels > 0 &&
           followMetrics.riderMarginPixels > followMetrics.minimumCornerMarginPixels,
           "旋转四角最小边距应基于真实静态图视口且车标余量更大")
    expect(NiuAmapStaticMapProjection.followingBasemapCovers(
        riderWGS84: searchOrigin, headingDegrees: 45, targetWidth: 1024, targetHeight: 600,
        basemapZoom: 17, basemapOriginX: coverRiderWorld.x - 512, basemapOriginY: coverRiderWorld.y - 512,
        basemapWidth: 1024, basemapHeight: 1024, scale: followScale,
        margin: followMetrics.minimumCornerMarginPixels - 0.5) &&
           !NiuAmapStaticMapProjection.followingBasemapCovers(
        riderWGS84: searchOrigin, headingDegrees: 45, targetWidth: 1024, targetHeight: 600,
        basemapZoom: 17, basemapOriginX: coverRiderWorld.x - 512, basemapOriginY: coverRiderWorld.y - 512,
        basemapWidth: 1024, basemapHeight: 1024, scale: followScale,
        margin: followMetrics.minimumCornerMarginPixels + 0.5),
           "最小角边距应与覆盖判定边界一致")
    let partialMetrics = NiuAmapStaticMapProjection.followingBasemapMetrics(
        riderWGS84: searchOrigin, headingDegrees: 0, targetWidth: 1024, targetHeight: 600,
        basemapZoom: 17, basemapOriginX: coverRiderWorld.x - 512 + 400,
        basemapOriginY: coverRiderWorld.y - 512,
        basemapWidth: 1024, basemapHeight: 1024, scale: followScale)!
    expect(partialMetrics.minimumCornerMarginPixels < 0 && partialMetrics.riderMarginPixels > 0,
           "平移后的旧底图应全视口出界但车标安全可见")
    expect(!NiuAmapBasemapContinuityPolicy.fullyCovers(partialMetrics) &&
           NiuAmapBasemapContinuityPolicy.canRender(
               partialMetrics, preloadEnabled: true, targetWidth: 1024, targetHeight: 600) &&
           NiuAmapBasemapContinuityPolicy.usesPartial(
               partialMetrics, preloadEnabled: true, targetWidth: 1024, targetHeight: 600) &&
           !NiuAmapBasemapContinuityPolicy.canRender(
               partialMetrics, preloadEnabled: false, targetWidth: 1024, targetHeight: 600),
           "车标仍安全可见时仅在开启缓存预加载后继续局部显示底图，关闭恢复原判定")
    let riderLostMetrics = NiuAmapStaticMapProjection.followingBasemapMetrics(
        riderWGS84: searchOrigin, headingDegrees: 0, targetWidth: 1024, targetHeight: 600,
        basemapZoom: 17, basemapOriginX: coverRiderWorld.x + 100,
        basemapOriginY: coverRiderWorld.y - 512,
        basemapWidth: 1024, basemapHeight: 1024, scale: followScale)!
    expect(riderLostMetrics.riderMarginPixels < 0 &&
           !NiuAmapBasemapContinuityPolicy.canRender(
               riderLostMetrics, preloadEnabled: true, targetWidth: 1024, targetHeight: 600),
           "超出车标安全区域时必须回退到路线与定位信息而非错位贴图")
    let lowSpeedMargin = NiuAmapBasemapPrefetchPolicy.requiredMarginPixels(
        speedKmh: 0, latitude: searchOrigin.latitude, zoom: 17, scale: followScale,
        targetWidth: 1024, targetHeight: 600)
    let highSpeedMargin = NiuAmapBasemapPrefetchPolicy.requiredMarginPixels(
        speedKmh: 60, latitude: searchOrigin.latitude, zoom: 17, scale: followScale,
        targetWidth: 1024, targetHeight: 600)
    let prefetchCap = hypot(0.5 * 1024, 0.68 * 600) * 0.18
    expect(abs(lowSpeedMargin - NiuAmapBasemapPrefetchPolicy.baseMarginPixels) < 0.001 &&
           highSpeedMargin > lowSpeedMargin && highSpeedMargin <= prefetchCap + 0.001,
           "预取边距应按速度动态提前并受无请求风暴上限约束")
    expect(!NiuAmapBasemapPrefetchPolicy.needsPrefetch(
        metrics: followMetrics, preloadEnabled: true, speedKmh: 60,
        latitude: searchOrigin.latitude, zoom: 17, scale: followScale,
        targetWidth: 1024, targetHeight: 600),
           "新静态底图的真实余量应高于高速预取阈值，避免节流周期内重复请求")
    let nearEdgeMetrics = NiuAmapBasemapViewportMetrics(
        minimumCornerMarginPixels: highSpeedMargin - 0.1, riderMarginPixels: 200)
    expect(NiuAmapBasemapPrefetchPolicy.needsPrefetch(
        metrics: nearEdgeMetrics, preloadEnabled: true, speedKmh: 60,
        latitude: searchOrigin.latitude, zoom: 17, scale: followScale,
        targetWidth: 1024, targetHeight: 600) &&
           !NiuAmapBasemapPrefetchPolicy.needsPrefetch(
        metrics: nearEdgeMetrics, preloadEnabled: false, speedKmh: 60,
        latitude: searchOrigin.latitude, zoom: 17, scale: followScale,
        targetWidth: 1024, targetHeight: 600) &&
           NiuAmapBasemapPrefetchPolicy.needsPrefetch(
        metrics: partialMetrics, preloadEnabled: false, speedKmh: 0,
        latitude: searchOrigin.latitude, zoom: 17, scale: followScale,
        targetWidth: 1024, targetHeight: 600),
           "接近真实边缘时才按速度预取，关闭开关仅在底图不可用时普通刷新")

    // 3j. 偏航自动重算策略：连续 5 秒、精度≤25m、在途单飞、30 秒冷却、失败保留冷却、重置条件。
    var replanState = NiuOffRouteReplanState()
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 100, fix: 99.5, distance: 60), state: &replanState),
           "首次偏航不得立即触发重算")
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 102, fix: 101.5, distance: 70), state: &replanState),
           "连续偏航不足 5 秒不得触发")
    expect(NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 105, fix: 104.5, distance: 70), state: &replanState),
           "连续偏航满 5 秒且精度合格应触发起重算")
    expect(replanState.inFlight && abs(replanState.cooldownUntil - 135) < 0.001, "触发后应单飞并记录 30 秒冷却")
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 106, fix: 105.5, distance: 70), state: &replanState),
           "重算在途不得并发请求")
    NiuOffRouteReplanPolicy.finishRequest(success: false, state: &replanState)
    expect(!replanState.inFlight && replanState.cooldownUntil >= 135, "重算失败应结束在途并保留原冷却")
    var cooldownSamples: [(Double, Double)] = [(110, 109.5), (118, 117.5), (126, 125.5), (134, 133.5)]
    for (now, fix) in cooldownSamples {
        expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: now, fix: fix, distance: 70), state: &replanState),
               "30 秒冷却内不得再次重算")
    }
    expect(NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 135, fix: 134.5, distance: 70), state: &replanState),
           "冷却结束且持续偏航后允许再次重算")
    NiuOffRouteReplanPolicy.finishRequest(success: false, state: &replanState)

    var resetState = NiuOffRouteReplanState()
    _ = NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 100, fix: 99.5, distance: 60), state: &resetState)
    expect(resetState.outsideSince != nil, "偏航样本应开始计时")
    _ = NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 102, fix: 101.5, distance: 40), state: &resetState)
    expect(resetState.outsideSince == nil, "回到阈值内应重置连续偏航计时")
    _ = NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 103, fix: 102.5, distance: 80), state: &resetState)
    _ = NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 104, fix: 103.5, accuracy: 30, distance: 80), state: &resetState)
    expect(resetState.outsideSince == nil, "精度超过 25m 应重置")
    _ = NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 105, fix: 99, distance: 80), state: &resetState)
    expect(resetState.outsideSince == nil, "过旧定位样本应重置")
    _ = NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 106, fix: 105.5, distance: 80), state: &resetState)
    _ = NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 120, fix: 119.5, distance: 80), state: &resetState)
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 122, fix: 121.5, distance: 80), state: &resetState) &&
           resetState.outsideSince == 120, "长时间无新样本应重置连续偏航计时")
    var offState = NiuOffRouteReplanState()
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 200, fix: 199.5, distance: 500, threshold: 0), state: &offState) &&
           offState.outsideSince == nil, "关闭自动重算时不得触发")
    var staleState = NiuOffRouteReplanState()
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 200, fix: 199.5, distance: 500, stale: true), state: &staleState) &&
           staleState.outsideSince == nil, "定位过期时不得触发重算")

    // 3j-2. 新增 15m 挡位：顺序、解析、持久化、15m 精度门槛与 30/50m 旧门槛兼容。
    expect(NiuOffRouteReplanThreshold.allCases == [.off, .meters15, .meters30, .meters50, .meters100],
           "偏航重算挡位应按关闭、15m、30m、50m、100m 排列")
    expect(NiuOffRouteReplanThreshold.meters15.distanceMeters == 15 &&
           NiuOffRouteReplanThreshold.meters30.distanceMeters == 30 &&
           NiuOffRouteReplanThreshold.meters50.distanceMeters == 50 &&
           NiuOffRouteReplanThreshold.meters100.distanceMeters == 100 &&
           NiuOffRouteReplanThreshold.off.distanceMeters == nil,
           "偏航重算距离映射应包含 15m")
    let replanDefaults = UserDefaults(suiteName: "NiuReplanSmoke-\(UUID().uuidString)")!
    expect(NiuOffRouteReplanThreshold.load(defaults: replanDefaults) == .meters50,
           "缺少偏航重算偏好时应默认 50m")
    replanDefaults.set("30", forKey: NiuOffRouteReplanThreshold.key)
    expect(NiuOffRouteReplanThreshold.load(defaults: replanDefaults) == .meters30,
           "旧 30m 偏好应继续可读")
    replanDefaults.set("bogus", forKey: NiuOffRouteReplanThreshold.key)
    expect(NiuOffRouteReplanThreshold.load(defaults: replanDefaults) == .meters50,
           "未知偏航重算偏好应回退 50m")
    NiuOffRouteReplanThreshold.save(.meters15, defaults: replanDefaults)
    expect(NiuOffRouteReplanThreshold.load(defaults: replanDefaults) == .meters15,
           "15m 偏航重算偏好应可持久化")
    var tightState = NiuOffRouteReplanState()
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 100, fix: 99.5, accuracy: 10, distance: 16, threshold: 15), state: &tightState),
           "15m 挡位首次偏航不得立即触发")
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 102, fix: 101.5, accuracy: 10, distance: 16, threshold: 15), state: &tightState),
           "15m 挡位连续偏航不足 5 秒不得触发")
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 103, fix: 102.5, accuracy: 20, distance: 16, threshold: 15), state: &tightState) &&
           tightState.outsideSince == nil,
           "15m 挡位定位精度超过 15m 应重置连续计时")
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 104, fix: 103.5, accuracy: 15, distance: 16, threshold: 15), state: &tightState),
           "15m 挡位重新开始连续计时")
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 108, fix: 107.5, accuracy: 15, distance: 16, threshold: 15), state: &tightState),
           "15m 挡位连续偏航 4 秒不得触发")
    expect(NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 109, fix: 108.5, accuracy: 15, distance: 16, threshold: 15), state: &tightState),
           "15m 挡位连续 5 秒且精度 15m 内应触发")
    expect(tightState.inFlight && abs(tightState.cooldownUntil - 139) < 0.001,
           "15m 挡位保持 30 秒冷却")
    NiuOffRouteReplanPolicy.finishRequest(success: false, state: &tightState)
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 120, fix: 119.5, accuracy: 10, distance: 16, threshold: 15), state: &tightState),
           "15m 挡位冷却内不得再次触发")
    var withinState = NiuOffRouteReplanState()
    _ = NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 100, fix: 99.5, accuracy: 5, distance: 14, threshold: 15), state: &withinState)
    expect(!NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 106, fix: 105.5, accuracy: 5, distance: 14, threshold: 15), state: &withinState) &&
           withinState.outsideSince == nil,
           "15m 挡位距离未超过 15m 不得触发")
    var mediumState = NiuOffRouteReplanState()
    _ = NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 200, fix: 199.5, accuracy: 25, distance: 31, threshold: 30), state: &mediumState)
    _ = NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 204, fix: 203.5, accuracy: 25, distance: 31, threshold: 30), state: &mediumState)
    expect(NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 205, fix: 204.5, accuracy: 25, distance: 31, threshold: 30), state: &mediumState),
           "30m 挡位保持精度 25m 门槛并可触发")
    NiuOffRouteReplanPolicy.finishRequest(success: false, state: &mediumState)
    var mediumPoorState = NiuOffRouteReplanState()
    _ = NiuOffRouteReplanPolicy.evaluate(offRouteInput(now: 300, fix: 299.5, accuracy: 26, distance: 31, threshold: 30), state: &mediumPoorState)
    expect(mediumPoorState.outsideSince == nil,
           "30m 挡位精度超过 25m 应重置")

    // 4. 帧 IPC：AES-GCM 密文、随机 nonce、错误密钥/篡改/会话拒绝。
    let secret = Data((0..<32).map { UInt8($0) })
    let wrongSecret = Data((0..<32).map { UInt8(255 - $0) })
    let session = UUID()
    let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])
    let header = NiuScreenFrameHeader(sessionID: session, sequence: 7, timestampMilliseconds: 123_456,
                                      width: 345, height: 255)
    let packet1 = try NiuScreenIPC.encode(jpegData: jpeg, header: header, secret: secret)
    let packet2 = try NiuScreenIPC.encode(jpegData: jpeg, header: header, secret: secret)
    expect(packet1 != packet2, "每次封装必须使用随机 nonce")
    let raw = [UInt8](packet1)
    let jpegBytes = [UInt8](jpeg)
    expect(!(raw.windowsContains(jpegBytes)), "线上包不得包含明文 JPEG 字节")
    let decoded = try NiuScreenIPC.decode(packet1, secret: secret, expectedSession: session)
    expect(decoded.header.sequence == 7 && decoded.header.width == 345 && decoded.jpegData == jpeg, "密文可正确解封")
    do {
        _ = try NiuScreenIPC.decode(packet1, secret: wrongSecret, expectedSession: session)
        expect(false, "错误密钥必须拒绝")
    } catch {}
    var tampered = raw
    tampered[tampered.count - 5] ^= 0x01
    do {
        _ = try NiuScreenIPC.decode(Data(tampered), secret: secret, expectedSession: session)
        expect(false, "篡改密文必须拒绝")
    } catch {}
    do {
        _ = try NiuScreenIPC.decode(packet1, secret: secret, expectedSession: UUID())
        expect(false, "错误会话必须拒绝")
    } catch let error as NiuScreenIPCError {
        expect(error == .sessionMismatch, "错误会话应报告 sessionMismatch")
    } catch {
        expect(false, "错误会话应报告 NiuScreenIPCError")
    }

    // 5. 真实回环服务端/客户端（仅 127.0.0.1，随机端口，认证会话）。
    let server = NiuScreenLoopbackServer(secret: secret, sessionID: session)
    let port = try server.start()
    expect(port > 0, "回环服务应分配端口")
    server.update(jpegData: jpeg, width: 345, height: 255, timestampMilliseconds: 123_456)
    let client = NiuScreenLoopbackClient(secret: secret, sessionID: session)
    let fetched = client.fetch(port: port, timeoutMilliseconds: 600)
    expect(fetched?.jpegData == jpeg, "回环客户端应收到可解封的帧")
    let wrongClient = NiuScreenLoopbackClient(secret: wrongSecret, sessionID: session)
    expect(wrongClient.fetch(port: port, timeoutMilliseconds: 300) == nil, "错误密钥不能读取回环画面")
    server.clearFrame()
    expect(client.fetch(port: port, timeoutMilliseconds: 300) == nil, "无新帧时不发送旧画面")
    server.stop()
    expect(client.fetch(port: port, timeoutMilliseconds: 200) == nil, "停止后端口不再提供画面")

    // 6. 共享配置模型（不触碰磁盘位置/画面）。
    let storeDefaults = UserDefaults(suiteName: "NiuSourceSmokeStore-\(UUID().uuidString)")!
    let config = NiuBroadcastWifiConfiguration(targetAddress: "192.168.1.1", localAddress: "172.20.10.2",
                                               linkModeRaw: 1, width: 800, height: 260, bitrate: 2_000_000,
                                               frameRate: 12, useTimestampCountdown: true, strictStart: true,
                                               fragmentDelayMilliseconds: 1)
    NiuBroadcastSharedStore.save(configuration: config, defaults: storeDefaults)
    expect(NiuBroadcastSharedStore.loadConfiguration(defaults: storeDefaults) == config, "共享配置往返")
    var dashboardConfig = config
    dashboardConfig.linkModeRaw = 0
    dashboardConfig.useChecksum = true
    dashboardConfig.heartbeatIntervalSeconds = 2
    dashboardConfig.heartbeatEnabled = true
    dashboardConfig.responseLogging = true
    expect(dashboardConfig.heartbeatDue(phone: false, elapsedSinceWrite: 0, elapsedSinceBeat: 2), "仪表周期心跳")
    dashboardConfig.idleHeartbeat = true
    expect(!dashboardConfig.heartbeatDue(phone: false, elapsedSinceWrite: 0, elapsedSinceBeat: 5), "持续写入时无需空闲心跳")
    expect(dashboardConfig.heartbeatDue(phone: false, elapsedSinceWrite: 4, elapsedSinceBeat: 5), "仪表空闲心跳")
    NiuBroadcastSharedStore.save(configuration: dashboardConfig, defaults: storeDefaults)
    expect(NiuBroadcastSharedStore.loadConfiguration(defaults: storeDefaults) == dashboardConfig, "仪表互通共享配置往返")
    NiuBroadcastSharedStore.save(port: 45678, defaults: storeDefaults)
    expect(NiuBroadcastSharedStore.loadPort(defaults: storeDefaults) == 45678, "端口往返")
    let rawSession = "11111111-2222-3333-4444-555555555555"
    storeDefaults.set(rawSession, forKey: NiuBroadcastSharedStore.sessionKey)
    NiuBroadcastSharedStore.requestStop(defaults: storeDefaults)
    expect(NiuBroadcastSharedStore.loadPort(defaults: storeDefaults) == nil, "显式停止撤销端口")
    expect(NiuBroadcastSharedStore.loadConfiguration(defaults: storeDefaults) == nil, "显式停止撤销配置")
    expect(NiuBroadcastSharedStore.isStopRequested(sessionID: UUID(uuidString: rawSession)!, defaults: storeDefaults),
           "显式停止向扩展发送会话停止标记")

    // 7. 预览比例：按实际画面尺寸计算高度，拒绝无效尺寸。
    let previewBounds = CGRect(x: 0, y: 0, width: 400, height: 220)
    let unitCrop = CGRect(x: 0, y: 40.0 / 480.0, width: 1, height: 440.0 / 480.0)
    let expandedFrame = NiuPreviewGeometry.sourceFrame(in: previewBounds, unitCrop: unitCrop)
    expect(abs(expandedFrame.minY + 20) < 0.001 && abs(expandedFrame.height - 240) < 0.001,
           "CarPlay 预览隐藏顶部留白并保留原始触控坐标")
    expect(NiuPreviewGeometry.sourceFrame(in: previewBounds, unitCrop: nil) == previewBounds,
           "全屏和无边距预览保持原有坐标")
    let panel = CGSize(width: 800, height: 480)
    expect(NiuPreviewGeometry.screenContent(source: CGSize(width: 1080, height: 2400), output: panel)
           == CGRect(x: 292, y: 0, width: 216, height: 480), "竖屏预览去除左右填充")
    expect(NiuPreviewGeometry.screenContent(source: CGSize(width: 2400, height: 1080), output: panel)
           == CGRect(x: 0, y: 60, width: 800, height: 360), "横屏预览去除上下填充")
    let wide = NiuPreviewGeometry.aspectRatio(width: 800, height: 260)!
    expect(abs(wide - 800.0 / 260.0) < 0.0001, "800×260 宽高比正确")
    expect(abs(NiuPreviewGeometry.height(forWidth: 400, aspectRatio: wide)! - 130) < 0.01,
           "400pt 宽下 800×260 预览高度应为 130pt")
    let ble = NiuPreviewGeometry.aspectRatio(width: 345, height: 255)!
    expect(abs(NiuPreviewGeometry.height(forWidth: 400, aspectRatio: ble)! - 400.0 * 255.0 / 345.0) < 0.01,
           "400pt 宽下 345×255 预览按实际比例缩放")
    let standard = NiuPreviewGeometry.aspectRatio(width: 1920, height: 1080)!
    expect(abs(NiuPreviewGeometry.height(forWidth: 400, aspectRatio: standard)! - 225) < 0.01,
           "16:9 预览宽度 400pt 时高度为 225pt")
    expect(NiuPreviewGeometry.aspectRatio(width: 0, height: 260) == nil, "零宽度无效")
    expect(NiuPreviewGeometry.aspectRatio(width: 800, height: -1) == nil, "负高度无效")
    expect(NiuPreviewGeometry.aspectRatio(width: .nan, height: 260) == nil, "NaN 无效")
    expect(NiuPreviewGeometry.aspectRatio(for: .zero) == nil, "零尺寸无效")
    expect(NiuPreviewGeometry.height(forWidth: 400, aspectRatio: 0) == nil, "零比例无效")
    expect(NiuPreviewGeometry.height(forWidth: .infinity, aspectRatio: wide) == nil, "无限宽度无效")

    // 8. 骑行仪表：逻辑画布补偿、断点布局、模式/场景解析、数据格式化与天气门槛。
    let logicalHyper = NiuDashGeometry.logicalSize(outputWidth: 800, outputHeight: 260,
                                                   compensationEnabled: true, horizontalPercent: 125, verticalPercent: 100)
    expect(logicalHyper.width == 640 && logicalHyper.height == 260, "NXT Hyper 800×260 补偿 125% 后逻辑画布为 640×260")
    let logicalRaw = NiuDashGeometry.logicalSize(outputWidth: 800, outputHeight: 260,
                                                 compensationEnabled: false, horizontalPercent: 125, verticalPercent: 100)
    expect(logicalRaw.width == 800 && logicalRaw.height == 260, "补偿关闭时保持固定输出尺寸")
    let logicalEqual = NiuDashGeometry.logicalSize(outputWidth: 800, outputHeight: 260,
                                                   compensationEnabled: true, horizontalPercent: 110, verticalPercent: 110)
    expect(logicalEqual.width == 800 && logicalEqual.height == 260, "两轴相等时不改变逻辑尺寸")
    let logicalSwapped = NiuDashGeometry.logicalSize(outputWidth: 800, outputHeight: 336,
                                                     compensationEnabled: true, horizontalPercent: 100, verticalPercent: 125)
    expect(logicalSwapped.width == 1000 && logicalSwapped.height == 336, "垂直 125% 时逻辑宽度放大为 1000×336")
    let logicalInvalid = NiuDashGeometry.logicalSize(outputWidth: 0, outputHeight: 260,
                                                     compensationEnabled: true, horizontalPercent: 125, verticalPercent: 100)
    expect(logicalInvalid.width == 0, "无效输出宽度不生成补偿尺寸")

    let layoutWide = NiuDashLayout.make(width: 640, height: 260)
    expect(layoutWide?.mode == .wide && layoutWide?.virtualWidth == 640 && layoutWide?.virtualHeight == 260 &&
           layoutWide?.scale == 1, "640×260 使用宽屏三栏虚拟坐标")
    let layoutWideScaled = NiuDashLayout.make(width: 480, height: 192)
    expect(layoutWideScaled?.mode == .wide && abs((layoutWideScaled?.scale ?? 0) - 192.0 / 260.0) < 0.0001 &&
           abs((layoutWideScaled?.virtualWidth ?? 0) - 650) < 0.01, "480×192 宽屏按 H=260 虚拟高度缩放")
    let layoutBLE = NiuDashLayout.make(width: 345, height: 255)
    expect(layoutBLE?.mode == .small && layoutBLE?.virtualWidth == 345 && abs((layoutBLE?.virtualHeight ?? 0) - 255) < 0.01,
           "345×255 蓝牙使用小屏双栏布局")
    let layoutSquare = NiuDashLayout.make(width: 360, height: 360)
    expect(layoutSquare?.mode == .square && layoutSquare?.virtualWidth == 345 && abs((layoutSquare?.virtualHeight ?? 0) - 345) < 0.01,
           "360×360 使用方屏分层布局")
    let layoutBoundary = NiuDashLayout.make(width: 300, height: 200)
    expect(layoutBoundary?.mode == .standard, "1.5 宽高比使用标准分区布局")
    expect(NiuDashLayout.make(width: 0, height: 260) == nil && NiuDashLayout.make(width: 260, height: 0) == nil,
           "无效尺寸不生成布局")

    expect(NiuDashAppearance.isNight(mode: 0, systemDark: true) && !NiuDashAppearance.isNight(mode: 0, systemDark: false),
           "自动模式跟随系统深浅色")
    expect(!NiuDashAppearance.isNight(mode: 1, systemDark: true) && NiuDashAppearance.isNight(mode: 2, systemDark: false),
           "日间/夜间模式忽略系统外观")
    expect(NiuDashAppearance.cloudSource(nil) && NiuDashAppearance.cloudSource(true) &&
           !NiuDashAppearance.cloudSource(false), "电量及续航默认云端，保留本地选择")
    // Fork: scene 3 是玛奇玛，本地照片顺延 4...6。
    expect(Array(NiuDashAppearance.customScenes) == [4, 5, 6] &&
           NiuDashAppearance.availableScene(2, hasPhoto: { _ in false }) == 2 &&
           NiuDashAppearance.availableScene(3, hasPhoto: { _ in false }) == 3,
           "自定义背景限三张，内置背景（含玛奇玛）不依赖图片")
    for slot in NiuDashAppearance.customScenes {
        expect(NiuDashAppearance.availableScene(slot, hasPhoto: { $0 == slot }) == slot &&
               NiuDashAppearance.availableScene(slot, hasPhoto: { $0 != slot }) == 0 &&
               NiuDashAppearance.palette(night: true, scene: slot) == NiuDashAppearance.palette(night: true, scene: 0),
               "自定义背景保留独立槽位，缺失时回退雪山")
    }
    expect(NiuDashAppearance.clampedScene(-2) == 0 && NiuDashAppearance.clampedScene(9) == 3 &&
           NiuDashAppearance.clampedScene(2) == 2 && NiuDashAppearance.clampedScene(3) == 3 &&
           NiuDashAppearance.palette(night: true, scene: 3) != NiuDashAppearance.palette(night: true, scene: 0) &&
           NiuDashAppearance.palette(night: true, scene: 2)[0] == "#000000" &&
           NiuDashAppearance.palette(night: false, scene: 2)[0] == "#000000", "场景钳制且纯黑保持黑色背景")

    let fixSnapshot = NiuRideSnapshot(speedKmh: 42.4, elapsed: 1578, distanceMeters: 12800, accuracyMeters: 5,
                                      hasFix: true, signalLost: false, lastFixAge: 0.5)
    expect(NiuDashFormatting.speedText(fixSnapshot) == "42", "新鲜定位速度四舍五入显示")
    expect(NiuDashFormatting.gaugeProgress(fixSnapshot) != nil &&
           abs((NiuDashFormatting.gaugeProgress(fixSnapshot) ?? 0) - 42.4 / 120.0) < 0.0001, "速度表进度按 0–120 km/h 映射")
    let staleSnapshot = NiuRideSnapshot(speedKmh: nil, elapsed: 10, distanceMeters: 50, accuracyMeters: nil,
                                        hasFix: true, signalLost: false, lastFixAge: 4)
    expect(NiuDashFormatting.speedText(staleSnapshot) == "0" && NiuDashFormatting.gaugeProgress(staleSnapshot) == nil,
           "速度过期显示 0 且无表针")
    let freshFiveSnapshot = NiuRideSnapshot(speedKmh: 30, elapsed: 10, distanceMeters: 50, accuracyMeters: 5,
                                            hasFix: true, signalLost: false, lastFixAge: 5)
    expect(NiuDashFormatting.hasValidFix(freshFiveSnapshot) && NiuDashFormatting.speedText(freshFiveSnapshot) == "30" &&
           NiuDashFormatting.gaugeProgress(freshFiveSnapshot) != nil, "定位恰好 5 秒仍视为新鲜（箭头有效、速度保留）")
    let staleFiveSnapshot = NiuRideSnapshot(speedKmh: 30, elapsed: 10, distanceMeters: 50, accuracyMeters: 5,
                                            hasFix: true, signalLost: false, lastFixAge: 5.1)
    expect(!NiuDashFormatting.hasValidFix(staleFiveSnapshot) && NiuDashFormatting.speedText(staleFiveSnapshot) == "0" &&
           NiuDashFormatting.gaugeProgress(staleFiveSnapshot) == nil, "定位超过 5 秒过期（箭头变暗、速度显示 0、无表针）")
    let lostSnapshot = NiuRideSnapshot(speedKmh: 12, elapsed: 10, distanceMeters: 50, accuracyMeters: nil,
                                       hasFix: true, signalLost: true, lastFixAge: 9)
    expect(NiuDashFormatting.speedText(lostSnapshot) == "0" && !NiuDashFormatting.hasValidFix(lostSnapshot),
           "信号丢失时速度显示 0")
    let zeroSnapshot = NiuRideSnapshot(speedKmh: 0, elapsed: 0, distanceMeters: 0, accuracyMeters: 3,
                                       hasFix: true, signalLost: false, lastFixAge: 0)
    expect(NiuDashFormatting.speedText(zeroSnapshot) == "0" && NiuDashFormatting.gaugeProgress(zeroSnapshot) == 0,
           "真实零速保留为 0")
    expect(NiuDashFormatting.tripKm(12800) == "12.8" && NiuDashFormatting.elapsed(1578) == "00:26:18" &&
           NiuDashFormatting.elapsed(-5) == "00:00:00", "本次里程与骑行用时格式正确")
    expect(NiuDashFormatting.decimal(0, digits: 1) == "0.0" && NiuDashFormatting.decimal(nil, digits: 1) == "—" &&
           NiuDashFormatting.decimal(-3.24, digits: 1) == "-3.2" && NiuDashFormatting.deltaMV(0) == "0" &&
           NiuDashFormatting.deltaMV(12) == "12" && NiuDashFormatting.deltaMV(0.3) == "0.3" &&
           NiuDashFormatting.deltaMV(.nan) == "—", "指标数值保留真实零、负值、缺失与单位精度")
    expect(NiuDashFormatting.chargingSegments(82) == 16 && NiuDashFormatting.chargingSegments(100) == 20 &&
           NiuDashFormatting.chargingSegments(0) == 0 && NiuDashFormatting.chargingSegments(nil) == nil &&
           NiuDashFormatting.chargingSegments(3) == 1, "电量格数按 5% 分段且缺失为空")
    expect(NiuDashFormatting.temperatureText("24") == "24°C" && NiuDashFormatting.temperatureText("24℃") == "24℃" &&
           NiuDashFormatting.temperatureText("  ") == nil && NiuDashFormatting.temperatureText(nil) == nil,
           "天气温度格式与空值")
    expect(NiuDashFormatting.metricLabels[4] == "内阻差" &&
           NiuDashFormatting.projectedMetricLabels[4] == "电阻差" &&
           NiuDashFormatting.metricLabels.filter { $0 != "内阻差" } ==
           NiuDashFormatting.projectedMetricLabels.filter { $0 != "电阻差" },
           "控制项保留内阻差，投屏读数使用电阻差，其余标签一致")

    // Open-Meteo weather fix selection, refresh policy, failure backoff and settings.
    let weatherNow: TimeInterval = 10_000_000
    let freshGPS = NiuWeatherFix(latitude: 39.9, longitude: 116.4,
                                 timestamp: weatherNow - 5 * 60, source: .gps)
    let freshNetwork = NiuWeatherFix(latitude: 39.91, longitude: 116.41,
                                     timestamp: weatherNow - 60, source: .network)
    expect(NiuOpenMeteoWeather.chooseFix(gps: freshGPS, network: freshNetwork, now: weatherNow) == freshGPS,
           "10 分钟内的 GPS 定位优先于网络定位")
    expect(NiuOpenMeteoWeather.chooseFix(gps: nil, network: nil, now: weatherNow) == nil,
           "无定位不得请求天气")
    let staleGPS = NiuWeatherFix(latitude: 39.9, longitude: 116.4,
                                 timestamp: weatherNow - 10 * 60 - 1, source: .gps)
    expect(NiuOpenMeteoWeather.chooseFix(gps: staleGPS, network: freshNetwork, now: weatherNow) == freshNetwork,
           "GPS 超过 10 分钟后使用 30 分钟内的网络定位")
    let staleNetwork = NiuWeatherFix(latitude: 39.91, longitude: 116.41,
                                     timestamp: weatherNow - 30 * 60 - 1, source: .network)
    expect(NiuOpenMeteoWeather.chooseFix(gps: staleGPS, network: staleNetwork, now: weatherNow) == staleGPS,
           "均超过新鲜窗口但仍在 6 小时内时使用最近的定位")
    let oldGPS = NiuWeatherFix(latitude: 39.9, longitude: 116.4,
                               timestamp: weatherNow - 3 * 60 * 60, source: .gps)
    let oldNetwork = NiuWeatherFix(latitude: 39.91, longitude: 116.41,
                                   timestamp: weatherNow - 2 * 60 * 60, source: .network)
    expect(NiuOpenMeteoWeather.chooseFix(gps: oldGPS, network: oldNetwork, now: weatherNow) == oldNetwork,
           "6 小时内最近定位可供天气使用")
    let ancientGPS = NiuWeatherFix(latitude: 39.9, longitude: 116.4,
                                   timestamp: weatherNow - 6 * 60 * 60 - 1, source: .gps)
    expect(NiuOpenMeteoWeather.chooseFix(gps: ancientGPS, network: nil, now: weatherNow) == nil,
           "超过 6 小时的定位不得用于天气")
    expect(NiuOpenMeteoWeather.chooseFix(gps: NiuWeatherFix(latitude: 39.9, longitude: 116.4,
                                                            timestamp: weatherNow + 1, source: .gps),
                                         network: nil, now: weatherNow) == nil,
           "未来时间戳不算新鲜定位")

    expect(NiuOpenMeteoWeather.shouldRefresh(haveReport: false, fetchedAt: 0,
                                             fetchedLatitude: 0, fetchedLongitude: 0,
                                             fix: freshGPS, now: weatherNow),
           "无天气报告时应请求")
    expect(!NiuOpenMeteoWeather.shouldRefresh(haveReport: true, fetchedAt: weatherNow - 20 * 60 + 1,
                                              fetchedLatitude: 39.9, fetchedLongitude: 116.4,
                                              fix: freshGPS, now: weatherNow),
           "20 分钟内且未移动 3 km 不重复刷新")
    expect(NiuOpenMeteoWeather.shouldRefresh(haveReport: true, fetchedAt: weatherNow - 20 * 60,
                                             fetchedLatitude: 39.9, fetchedLongitude: 116.4,
                                             fix: freshGPS, now: weatherNow),
           "20 分钟后刷新天气")
    let movedGPS = NiuWeatherFix(latitude: 39.93, longitude: 116.4, timestamp: weatherNow, source: .gps)
    expect(NiuOpenMeteoWeather.shouldRefresh(haveReport: true, fetchedAt: weatherNow - 1,
                                             fetchedLatitude: 39.9, fetchedLongitude: 116.4,
                                             fix: movedGPS, now: weatherNow),
           "移动 3 km 后刷新天气")
    let nearbyGPS = NiuWeatherFix(latitude: 39.91, longitude: 116.4, timestamp: weatherNow, source: .gps)
    expect(!NiuOpenMeteoWeather.shouldRefresh(haveReport: true, fetchedAt: weatherNow - 1,
                                              fetchedLatitude: 39.9, fetchedLongitude: 116.4,
                                              fix: nearbyGPS, now: weatherNow),
           "移动不足 3 km 不刷新天气")
    expect(NiuOpenMeteoWeather.failureBackoff(consecutiveFailures: 0) == 0 &&
           NiuOpenMeteoWeather.failureBackoff(consecutiveFailures: 1) == 60 &&
           NiuOpenMeteoWeather.failureBackoff(consecutiveFailures: 2) == 120 &&
           NiuOpenMeteoWeather.failureBackoff(consecutiveFailures: 3) == 240 &&
           NiuOpenMeteoWeather.failureBackoff(consecutiveFailures: 20) == 15 * 60,
           "天气失败退避应递增并有上限")

    // Dashboard cloud source effective mask: cloud SOC uses bits 3 only while stored mask persists.
    expect(NiuDashSourceMask.effective(storedMask: 0, cloudSoc: true) == 3 &&
           NiuDashSourceMask.effective(storedMask: 13, cloudSoc: true) == 3 &&
           NiuDashSourceMask.effective(storedMask: 13, cloudSoc: false) == 13 &&
           NiuDashSourceMask.effective(storedMask: 0, cloudSoc: false) == 0 &&
           NiuDashSourceMask.effective(storedMask: 999, cloudSoc: false) == 63,
           "云端电量仅开放 SOC 与续航位，原 BMS 位保留")
    expect(NiuDashSourceMask.cloudRequested(storedMask: 0, cloudSoc: true, cloudRange: false) &&
           NiuDashSourceMask.cloudRequested(storedMask: 0, cloudSoc: true, cloudRange: true) &&
           NiuDashSourceMask.cloudRequested(storedMask: 2, cloudSoc: false, cloudRange: true) &&
           !NiuDashSourceMask.cloudRequested(storedMask: 0, cloudSoc: false, cloudRange: true) &&
           !NiuDashSourceMask.cloudRequested(storedMask: 63, cloudSoc: false, cloudRange: false),
           "云端刷新在 BMS 总开关关闭时仍可触发，续航单独选云端保留本地位")
    smokeWheelDashboardChecks()
    smokeDashPhotoOverlayChecks()

    // Independent map display mode: auto/day/night, invalid fallback, separate persisted setting.
    let mapModeDefaults = UserDefaults(suiteName: "NiuMapModeSmoke-\(UUID().uuidString)")!
    expect(NiuMapAppearanceSettings.mode(defaults: mapModeDefaults) == .auto, "地图显示模式默认自动")
    expect(NiuMapAppearanceMode.allCases.map(\.title) == ["自动", "日间", "夜间"],
           "地图显示模式标签为自动、日间、夜间")
    expect(NiuMapAppearanceMode.stored(nil) == .auto && NiuMapAppearanceMode.stored("") == .auto &&
           NiuMapAppearanceMode.stored("invalid") == .auto &&
           NiuMapAppearanceMode.stored(" DAY ") == .day &&
           NiuMapAppearanceMode.stored("night") == .night,
           "地图显示模式非法或异常存储值应回落到自动")
    expect(!NiuMapAppearanceMode.auto.isNight(systemDark: false) &&
           NiuMapAppearanceMode.auto.isNight(systemDark: true) &&
           !NiuMapAppearanceMode.day.isNight(systemDark: true) &&
           NiuMapAppearanceMode.night.isNight(systemDark: false),
           "自动跟随系统，日间/夜间固定忽略系统外观")
    mapModeDefaults.set("bogus", forKey: NiuMapAppearanceSettings.key)
    expect(NiuMapAppearanceSettings.mode(defaults: mapModeDefaults) == .auto,
           "持久化非法值应安全回落自动")
    NiuMapAppearanceSettings.setMode(.night, defaults: mapModeDefaults)
    expect(NiuMapAppearanceSettings.mode(defaults: mapModeDefaults) == .night,
           "地图夜间模式应跨启动持久化")
    NiuMapAppearanceSettings.setMode(.day, defaults: mapModeDefaults)
    expect(NiuMapAppearanceSettings.mode(defaults: mapModeDefaults) == .day &&
           mapModeDefaults.string(forKey: NiuMapAppearanceSettings.key) == "day",
           "地图日间模式应持久化且与仪表外观键分开")
    expect(NiuDashWeatherSettings.isEnabled(defaults: mapModeDefaults),
           "地图显示模式不得改写仪表天气开关（默认开启）")

    // Independent basemap cache/preload setting: default on, explicit false persists, separate key.
    let basemapCacheDefaults = UserDefaults(suiteName: "NiuBasemapCacheSmoke-\(UUID().uuidString)")!
    expect(NiuMapBasemapCacheSettings.isEnabled(defaults: basemapCacheDefaults),
           "底图缓存与预加载默认开启")
    expect(NiuMapBasemapCacheSettings.key != NiuRouteProviderSettings.openMeteoWeatherKey &&
           NiuMapBasemapCacheSettings.key != NiuMapAppearanceSettings.key,
           "底图缓存与预加载设置键应与天气和显示模式隔离")
    NiuMapBasemapCacheSettings.setEnabled(false, defaults: basemapCacheDefaults)
    expect(!NiuMapBasemapCacheSettings.isEnabled(defaults: basemapCacheDefaults) &&
           basemapCacheDefaults.object(forKey: NiuMapBasemapCacheSettings.key) as? Bool == false,
           "底图缓存与预加载关闭后可持久化")
    NiuMapBasemapCacheSettings.setEnabled(true, defaults: basemapCacheDefaults)
    expect(NiuMapBasemapCacheSettings.isEnabled(defaults: basemapCacheDefaults),
           "底图缓存与预加载可重新开启")
    basemapCacheDefaults.set("corrupt", forKey: NiuMapBasemapCacheSettings.key)
    expect(NiuMapBasemapCacheSettings.isEnabled(defaults: basemapCacheDefaults),
           "损坏的持久化值应安全回落默认开启")

    // 3e-4. Legacy OSM basemap switch retained for preference migration; WGS84 XYZ tiles, viewport limits and backoff.
    let osmDefaults = UserDefaults(suiteName: "NiuOSMBasemapSmoke-\(UUID().uuidString)")!
    expect(NiuMapOSMBasemapSettings.isEnabled(defaults: osmDefaults),
           "旧 OpenStreetMap 街道底图开关默认开启，供迁移读取")
    expect(NiuMapOSMBasemapSettings.key != NiuMapBasemapCacheSettings.key &&
           NiuMapOSMBasemapSettings.key != NiuMapAppearanceSettings.key &&
           NiuMapOSMBasemapSettings.key != NiuRouteProviderSettings.providerKey &&
           NiuMapOSMBasemapSettings.key != NiuRouteProviderSettings.openMeteoWeatherKey,
           "OpenStreetMap 设置键应与其他地图设置隔离")
    NiuMapOSMBasemapSettings.setEnabled(false, defaults: osmDefaults)
    expect(!NiuMapOSMBasemapSettings.isEnabled(defaults: osmDefaults) &&
           osmDefaults.object(forKey: NiuMapOSMBasemapSettings.key) as? Bool == false,
           "OpenStreetMap 街道底图关闭后应持久化")
    NiuMapOSMBasemapSettings.setEnabled(true, defaults: osmDefaults)
    expect(NiuMapOSMBasemapSettings.isEnabled(defaults: osmDefaults),
           "OpenStreetMap 街道底图可重新开启")
    osmDefaults.set("corrupt", forKey: NiuMapOSMBasemapSettings.key)
    expect(NiuMapOSMBasemapSettings.isEnabled(defaults: osmDefaults),
           "损坏的旧 OpenStreetMap 开关值应安全回落默认开启，供迁移读取")
    expect(NiuOSMTilePolicy.attribution == "© OpenStreetMap contributors" &&
           NiuOSMTilePolicy.copyrightURLString == "https://www.openstreetmap.org/copyright",
           "OpenStreetMap 署名与版权入口必须固定为官方文本和 URL")
    expect(NiuOSMTilePolicy.userAgent(version: "1.2.3") ==
           "CarWithin/1.2.3 (+https://github.com/LuoJuly/Carwithin_NIU)" &&
           NiuOSMTilePolicy.userAgent(version: "  ") ==
           "CarWithin/1.0 (+https://github.com/LuoJuly/Carwithin_NIU)",
           "OpenStreetMap 请求必须使用可识别的 CarWithin User-Agent")
    expect(NiuOSMTilePolicy.maximumConcurrentRequests == 2 &&
           NiuOSMTilePolicy.minimumRequestIntervalSeconds >= 0.2 &&
           NiuOSMTilePolicy.maximumTilesPerViewport <= 25 &&
           NiuOSMTilePolicy.maximumDecodedTiles <= 64,
           "OpenStreetMap 需限制并发、速率、单视野瓦片数和内存解码缓存")
    let shanghai = NiuGeoPoint(latitude: 31.2304, longitude: 121.4737)
    let osmShanghai = NiuOSMProjection.worldPoint(forWGS84: shanghai, zoom: 17)!
    expect(abs(osmShanghai.x - 28099385.46232889) < 0.001 &&
           abs(osmShanghai.y - 13710465.895892583) < 0.001,
           "OSM 必须按纯 WGS84 WebMercator 计算已知上海坐标")
    expect(NiuOSMProjection.tileCoordinate(forWGS84: shanghai, zoom: 17) ==
           NiuOSMTileCoordinate(z: 17, x: 109763, y: 53556),
           "已知上海坐标应落入正确 XYZ 瓦片")
    let gcjShanghai = NiuAmapStaticMapProjection.worldPoint(forWGS84: shanghai, zoom: 17)!
    expect(abs(gcjShanghai.x - osmShanghai.x) > 1 || abs(gcjShanghai.y - osmShanghai.y) > 1,
           "OSM 底图不得套用高德 GCJ-02 偏移")
    let london = NiuGeoPoint(latitude: 51.5074, longitude: -0.1278)
    let osmlondon = NiuOSMProjection.worldPoint(forWGS84: london, zoom: 12)!
    expect(abs(osmlondon.x - 523915.75552) < 0.001 &&
           abs(osmlondon.y - 348678.28240219445) < 0.001,
           "OSM 伦敦坐标应符合 WebMercator 已知数值")
    let londonBack = NiuOSMProjection.coordinate(forWorld: osmlondon, zoom: 12)!
    expect(abs(londonBack.latitude - london.latitude) < 1e-8 &&
           abs(londonBack.longitude - london.longitude) < 1e-8,
           "OSM WebMercator 反算应回到原 WGS84 坐标")
    expect(abs(NiuOSMProjection.normalizedLongitude(190) - (-170)) < 1e-9 &&
           abs(NiuOSMProjection.normalizedLongitude(-190) - 170) < 1e-9 &&
           NiuOSMProjection.normalizedLongitude(180) == -180 &&
           NiuOSMProjection.normalizedLongitude(-180) == -180,
           "经度归一化应支持跨日期变更线环绕")
    let osmEquator = NiuOSMProjection.worldPoint(forWGS84: NiuGeoPoint(latitude: 0, longitude: 0), zoom: 0)!
    expect(abs(osmEquator.x - 128) < 1e-9 && abs(osmEquator.y - 128) < 1e-9,
           "zoom 0 赤道/本初子午线应位于世界中心")
    let osmNorthPole = NiuOSMProjection.worldPoint(forWGS84: NiuGeoPoint(latitude: 90, longitude: 0), zoom: 0)!
    let osmSouthPole = NiuOSMProjection.worldPoint(forWGS84: NiuGeoPoint(latitude: -90, longitude: 0), zoom: 0)!
    expect(abs(osmNorthPole.y - 0) < 0.01 && abs(osmSouthPole.y - 256) < 0.01,
           "OSM 纬度应钳制在 WebMercator 南北边界")
    expect(NiuOSMProjection.tileCoordinate(forWGS84: NiuGeoPoint(latitude: 90, longitude: 180), zoom: 2) ==
           NiuOSMTileCoordinate(z: 2, x: 0, y: 0) &&
           NiuOSMProjection.tileCoordinate(forWGS84: NiuGeoPoint(latitude: -90, longitude: -180), zoom: 2) ==
           NiuOSMTileCoordinate(z: 2, x: 0, y: 3) &&
           NiuOSMProjection.tileCoordinate(forWGS84: NiuGeoPoint(latitude: 10, longitude: 179.9), zoom: 2)?.x == 3 &&
           NiuOSMProjection.tileCoordinate(forWGS84: NiuGeoPoint(latitude: 10, longitude: -179.9), zoom: 2)?.x == 0,
           "OSM 瓦片编号应处理极点钳制与经度环绕")
    let ofmTemplate = "https://tiles.openfreemap.org/planet/20260101_001001_pt/{z}/{x}/{y}.pbf"
    let ofmTile = NiuOSMTileCoordinate(z: 17, x: 109763, y: 53556)
    let ofmTileURL = NiuOpenFreeMap.tileURL(template: ofmTemplate, tile: ofmTile)
    expect(ofmTileURL?.absoluteString ==
           "https://tiles.openfreemap.org/planet/20260101_001001_pt/14/13720/6694.pbf" &&
           NiuOpenFreeMap.tileURL(template: ofmTemplate,
                                  tile: NiuOSMTileCoordinate(z: 12, x: 3400, y: 1666))?.absoluteString ==
           "https://tiles.openfreemap.org/planet/20260101_001001_pt/12/3400/1666.pbf" &&
           NiuOpenFreeMap.tileURL(template: ofmTemplate, tile: NiuOSMTileCoordinate(z: 20, x: 0, y: 0)) == nil &&
           NiuOpenFreeMap.tileURL(template: ofmTemplate, tile: NiuOSMTileCoordinate(z: 2, x: 4, y: 0)) == nil &&
           NiuOpenFreeMap.tileURL(template: ofmTemplate, tile: NiuOSMTileCoordinate(z: 2, x: 0, y: -1)) == nil,
           "OpenFreeMap 只接受 TileJSON 模板，14 级以上请求 z14 父瓦片并拒绝越界编号")
    let osmFollow = NiuOSMViewportPlanner.following(
        location: shanghai, headingDegrees: 0, speedKmh: 20,
        targetWidth: 345, targetHeight: 255, zoomStep: 0)!
    let followAnchor = NiuAmapStaticMapProjection.followingAnchor(width: 345, height: 255)
    let followCurrent = osmFollow.screenPoint(forWGS84: shanghai)!
    expect(osmFollow.following && osmFollow.zoom == 17 && !osmFollow.tiles.isEmpty &&
           abs(followCurrent.x - followAnchor.x) < 1e-6 &&
           abs(followCurrent.y - followAnchor.y) < 1e-6,
           "OSM 跟随视口应将当前定位精确放到跟随锚点")
    let eastPoint = NiuGeoPoint(latitude: shanghai.latitude, longitude: shanghai.longitude + 0.001)
    let northPoint = NiuGeoPoint(latitude: shanghai.latitude + 0.001, longitude: shanghai.longitude)
    let osmEastScreen = osmFollow.screenPoint(forWGS84: eastPoint)!
    let osmNorthScreen = osmFollow.screenPoint(forWGS84: northPoint)!
    expect(osmEastScreen.x > followAnchor.x + 10 && abs(osmEastScreen.y - followAnchor.y) < 0.01 &&
           osmNorthScreen.y < followAnchor.y - 10 && abs(osmNorthScreen.x - followAnchor.x) < 0.01,
           "OSM 朝北跟随时正东在右、正北在上")
    let osmFollowEast = NiuOSMViewportPlanner.following(
        location: shanghai, headingDegrees: 90, speedKmh: 20,
        targetWidth: 345, targetHeight: 255, zoomStep: 0)!
    let eastScreenRotated = osmFollowEast.screenPoint(forWGS84: eastPoint)!
    let northScreenRotated = osmFollowEast.screenPoint(forWGS84: northPoint)!
    expect(abs(eastScreenRotated.x - followAnchor.x) < 0.05 &&
           eastScreenRotated.y < followAnchor.y - 10 &&
           northScreenRotated.x < followAnchor.x - 10 &&
           abs(northScreenRotated.y - followAnchor.y) < 0.05,
           "OSM 跟随旋转 90° 时正东朝屏幕上、正北朝左")
    let osmRotated45 = NiuOSMViewportPlanner.following(
        location: shanghai, headingDegrees: 45, speedKmh: 20,
        targetWidth: 345, targetHeight: 255, zoomStep: 0)!
    expect(!osmRotated45.tiles.isEmpty &&
           osmRotated45.tiles.count <= NiuOSMTilePolicy.maximumTilesPerViewport &&
           Set(osmRotated45.tiles).count == osmRotated45.tiles.count,
           "OSM 旋转视口只保留可见瓦片且不超过数量上限")
    let osmFollowZoomIn = NiuOSMViewportPlanner.following(
        location: shanghai, headingDegrees: 0, speedKmh: 20,
        targetWidth: 345, targetHeight: 255, zoomStep: 2)!
    let osmFollowZoomOut = NiuOSMViewportPlanner.following(
        location: shanghai, headingDegrees: 0, speedKmh: 20,
        targetWidth: 345, targetHeight: 255, zoomStep: -2)!
    let eastZoomIn = osmFollowZoomIn.screenPoint(forWGS84: eastPoint)!
    let eastZoomOut = osmFollowZoomOut.screenPoint(forWGS84: eastPoint)!
    let baseEastDelta = osmEastScreen.x - followAnchor.x
    let zoomInEastDelta = eastZoomIn.x - followAnchor.x
    let zoomOutEastDelta = eastZoomOut.x - followAnchor.x
    expect(osmFollowZoomIn.zoom == 19 && osmFollowZoomOut.zoom == 15 &&
           zoomInEastDelta > baseEastDelta * 3.5 && zoomInEastDelta < baseEastDelta * 4.5 &&
           zoomOutEastDelta > baseEastDelta / 4.5 && zoomOutEastDelta < baseEastDelta / 3.5,
           "OSM 跟随缩放应支持放大/缩小并保持同一变换")
    let routeStart = NiuGeoPoint(latitude: 31.2304, longitude: 121.4737)
    let routeEnd = NiuGeoPoint(latitude: 31.2404, longitude: 121.4837)
    let osmOverview = NiuOSMViewportPlanner.overview(
        pointsWGS84: [routeStart, routeEnd], targetWidth: 345, targetHeight: 255,
        zoomStep: 0, padding: 24)!
    expect(!osmOverview.following && !osmOverview.tiles.isEmpty &&
           Set(osmOverview.tiles).count == osmOverview.tiles.count &&
           osmOverview.tiles.count <= NiuOSMTilePolicy.maximumTilesPerViewport,
           "OSM 路线总览应包含当前点、终点及备选路线所需可见瓦片")
    let startScreen = osmOverview.screenPoint(forWGS84: routeStart)!
    let endScreen = osmOverview.screenPoint(forWGS84: routeEnd)!
    expect(startScreen.x >= 20 && startScreen.x <= 325 &&
           startScreen.y >= 20 && startScreen.y <= 235 &&
           endScreen.x >= 20 && endScreen.x <= 325 &&
           endScreen.y >= 20 && endScreen.y <= 235,
           "OSM 总览视口应把起终点放入安全边距内")
    let singlePointOverview = NiuOSMViewportPlanner.overview(
        pointsWGS84: [shanghai], targetWidth: 345, targetHeight: 255,
        zoomStep: 0, padding: 24)!
    let singleScreen = singlePointOverview.screenPoint(forWGS84: shanghai)!
    expect(abs(singleScreen.x - 172.5) < 1e-6 && abs(singleScreen.y - 127.5) < 1e-6,
           "OSM 无路线总览应以当前位置为中心")
    let osmOverviewZoomIn = NiuOSMViewportPlanner.overview(
        pointsWGS84: [routeStart, routeEnd], targetWidth: 345, targetHeight: 255,
        zoomStep: 2, padding: 24)!
    let osmOverviewZoomOut = NiuOSMViewportPlanner.overview(
        pointsWGS84: [routeStart, routeEnd], targetWidth: 345, targetHeight: 255,
        zoomStep: -2, padding: 24)!
    let baseEndDistance = hypot(endScreen.x - 172.5, endScreen.y - 127.5)
    let zoomInEnd = osmOverviewZoomIn.screenPoint(forWGS84: routeEnd)!
    let zoomOutEnd = osmOverviewZoomOut.screenPoint(forWGS84: routeEnd)!
    let zoomInDistance = hypot(zoomInEnd.x - 172.5, zoomInEnd.y - 127.5)
    let zoomOutDistance = hypot(zoomOutEnd.x - 172.5, zoomOutEnd.y - 127.5)
    expect(osmOverviewZoomIn.zoom == osmOverview.zoom + 2 &&
           osmOverviewZoomOut.zoom == osmOverview.zoom - 2 &&
           zoomInDistance > baseEndDistance * 3.5 && zoomInDistance < baseEndDistance * 4.5 &&
           zoomOutDistance > baseEndDistance / 4.5 && zoomOutDistance < baseEndDistance / 3.5,
           "OSM 总览缩放应按 2 的幂改变视野并保持路线与瓦片同变换")
    let dateline = NiuOSMViewportPlanner.overview(
        pointsWGS84: [NiuGeoPoint(latitude: 10, longitude: 179.9),
                      NiuGeoPoint(latitude: 10, longitude: -179.9)],
        targetWidth: 345, targetHeight: 255, zoomStep: 0, padding: 24)!
    let datelineCount = 1 << dateline.zoom
    expect(dateline.zoom >= 10 &&
           dateline.tiles.contains(where: { $0.x == 0 }) &&
           dateline.tiles.contains(where: { $0.x == datelineCount - 1 }),
           "OSM 跨日期变更线总览应解开经度并同时使用两侧环绕瓦片")
    let northFollow = NiuOSMViewportPlanner.following(
        location: NiuGeoPoint(latitude: 85.0, longitude: 0), headingDegrees: 45,
        speedKmh: 30, targetWidth: 512, targetHeight: 384, zoomStep: 0)!
    let southFollow = NiuOSMViewportPlanner.following(
        location: NiuGeoPoint(latitude: -85.0, longitude: 0), headingDegrees: 45,
        speedKmh: 30, targetWidth: 512, targetHeight: 384, zoomStep: 0)!
    expect(!northFollow.tiles.isEmpty && !southFollow.tiles.isEmpty &&
           (northFollow.tiles + southFollow.tiles).allSatisfy {
               let count = 1 << $0.z
               return $0.y >= 0 && $0.y < count && $0.x >= 0 && $0.x < count
           },
           "OSM 高纬度视口裁掉越界行但仍保持合法瓦片范围")
    let osmBounded = NiuOSMViewportPlanner.overview(
        pointsWGS84: [NiuGeoPoint(latitude: 31.2, longitude: 121.4),
                      NiuGeoPoint(latitude: 31.3, longitude: 121.5)],
        targetWidth: 4000, targetHeight: 4000, zoomStep: 0, padding: 24)!
    expect(!osmBounded.tiles.isEmpty &&
           osmBounded.placements.count <= NiuOSMTilePolicy.maximumTilesPerViewport &&
           osmBounded.tiles.count <= NiuOSMTilePolicy.maximumTilesPerViewport &&
           Set(osmBounded.tiles).count == osmBounded.tiles.count,
           "OSM 大视野必须限制单次取用的可见瓦片数量且不重复")
    expect(NiuOSMRequestPolicy.canStart(inFlight: 0, now: 10, nextRequestAt: 10, blockedUntil: 10) &&
           !NiuOSMRequestPolicy.canStart(inFlight: 2, now: 10, nextRequestAt: 10, blockedUntil: 10) &&
           !NiuOSMRequestPolicy.canStart(inFlight: 0, now: 9.9, nextRequestAt: 10, blockedUntil: 10) &&
           !NiuOSMRequestPolicy.canStart(inFlight: 0, now: 10, nextRequestAt: 10, blockedUntil: 10.1) &&
           !NiuOSMRequestPolicy.canStart(inFlight: 0, now: .nan, nextRequestAt: 10, blockedUntil: 10),
           "OSM 请求闸门应限制并发、最小间隔与退避窗口")
    expect(NiuOSMRequestPolicy.nextBackoff(current: 0) == 2 &&
           NiuOSMRequestPolicy.nextBackoff(current: 2) == 4 &&
           NiuOSMRequestPolicy.nextBackoff(current: 200) == 300 &&
           NiuOSMRequestPolicy.nextBackoff(current: 0, statusCode: 429) == 30 &&
           NiuOSMRequestPolicy.nextBackoff(current: 30, statusCode: 429) == 60 &&
           NiuOSMRequestPolicy.nextBackoff(current: 0, statusCode: 403) == 60 &&
           NiuOSMRequestPolicy.nextBackoff(current: 60, statusCode: 403) == 120,
           "OSM 超时/429/403 退避应递增、分级并有上限")
    expect(NiuOSMRequestPolicy.retryAfterDelay(header: "120", now: 100) == 120 &&
           NiuOSMRequestPolicy.retryAfterDelay(header: "0", now: 100) == 0 &&
           NiuOSMRequestPolicy.retryAfterDelay(header: "99999", now: 100) == 3600 &&
           NiuOSMRequestPolicy.retryAfterDelay(header: "invalid", now: 100) == nil &&
           NiuOSMRequestPolicy.retryAfterDelay(
               header: "Wed, 21 Oct 2015 07:28:00 GMT", now: 1445412390).map {
               abs($0 - 90) < 0.01
           } == true,
           "OSM 应遵守 Retry-After 秒数或 HTTP 日期并限制异常长值")
    expect(NiuOSMBasemapStatePolicy.phase(active: false, displayedTiles: 0, plannedTiles: 9,
                                         inFlight: 2, blocked: false, hasFailed: false) == .inactive &&
           NiuOSMBasemapStatePolicy.phase(active: true, displayedTiles: 0, plannedTiles: 9,
                                         inFlight: 2, blocked: false, hasFailed: false) == .loading &&
           NiuOSMBasemapStatePolicy.phase(active: true, displayedTiles: 0, plannedTiles: 9,
                                         inFlight: 0, blocked: true, hasFailed: true) == .unavailable &&
           NiuOSMBasemapStatePolicy.phase(active: true, displayedTiles: 4, plannedTiles: 9,
                                         inFlight: 0, blocked: false, hasFailed: false) == .partial &&
           NiuOSMBasemapStatePolicy.phase(active: true, displayedTiles: 9, plannedTiles: 9,
                                         inFlight: 0, blocked: false, hasFailed: false) == .ready,
           "OSM 状态应正确区分未启用、加载中、部分可用、就绪与不可用")

    // 3e-6. OpenFreeMap vector basemap: preference migration, TileJSON template, parent tile reuse,
    // bounded MVT decoding/CPU rendering and route warning policy.
    expect(NiuStreetBasemap.allCases == [.openFreeMap, .amap],
           "底图选项仅保留 OpenFreeMap 与高德地图")
    expect(NiuRouteProvider.apple.detail.contains("OpenFreeMap") &&
           NiuRouteProvider.apple.detail.contains("高德地图") &&
           NiuRouteProvider.apple.detail.contains("底图独立于路线") &&
           !NiuRouteProvider.apple.detail.contains("与 Apple 地图之间") &&
           NiuRouteProvider.amap.detail.contains("搜索与路线") &&
           !NiuRouteProvider.amap.detail.contains("静态底图"),
           "路线服务说明应反映 OpenFreeMap / 高德二选一底图，Apple 仅保留路线服务")
    let ofmStreetDefaults = UserDefaults(suiteName: "NiuStreetBasemapSmoke-\(UUID().uuidString)")!
    expect(NiuStreetBasemapSettings.load(for: .apple, defaults: ofmStreetDefaults) == .openFreeMap,
           "Apple 地图路线默认选择 OpenFreeMap")
    expect(NiuStreetBasemapSettings.load(for: .amap, defaults: ofmStreetDefaults) == .amap,
           "高德地图路线默认选择高德底图")
    NiuRouteProviderSettings.setProvider(.amap, defaults: ofmStreetDefaults)
    expect(NiuStreetBasemapSettings.load(for: .apple, defaults: ofmStreetDefaults) == .openFreeMap &&
           NiuStreetBasemapSettings.load(for: .amap, defaults: ofmStreetDefaults) == .amap,
           "底图偏好按路线服务分别读取，不读取旧路线服务设置代替")
    ofmStreetDefaults.set(false, forKey: NiuMapOSMBasemapSettings.key)
    expect(NiuStreetBasemapSettings.load(for: .apple, defaults: ofmStreetDefaults) == .openFreeMap,
           "旧 OSM 明确关闭时也迁移为 OpenFreeMap 底图，不回落到 Apple")
    ofmStreetDefaults.set(true, forKey: NiuMapOSMBasemapSettings.key)
    expect(NiuStreetBasemapSettings.load(for: .apple, defaults: ofmStreetDefaults) == .openFreeMap,
           "旧 OSM 开启时迁移为 OpenFreeMap 底图")
    NiuStreetBasemapSettings.save(.amap, for: .apple, defaults: ofmStreetDefaults)
    ofmStreetDefaults.set(false, forKey: NiuMapOSMBasemapSettings.key)
    expect(NiuStreetBasemapSettings.load(for: .apple, defaults: ofmStreetDefaults) == .amap &&
           ofmStreetDefaults.string(forKey: NiuStreetBasemapSettings.storageKey(for: .apple)) == "amap" &&
           NiuStreetBasemapSettings.load(for: .amap, defaults: ofmStreetDefaults) == .amap,
           "Apple 地图路线单独保存高德底图，不影响高德路线默认值")
    NiuStreetBasemapSettings.save(.openFreeMap, for: .amap, defaults: ofmStreetDefaults)
    expect(NiuStreetBasemapSettings.load(for: .apple, defaults: ofmStreetDefaults) == .amap &&
           NiuStreetBasemapSettings.load(for: .amap, defaults: ofmStreetDefaults) == .openFreeMap &&
           ofmStreetDefaults.string(forKey: NiuStreetBasemapSettings.storageKey(for: .amap)) == "openFreeMap",
           "高德地图路线单独保存 OpenFreeMap，不影响 Apple 路线")
    ofmStreetDefaults.set("apple", forKey: NiuStreetBasemapSettings.storageKey(for: .apple))
    ofmStreetDefaults.set("apple", forKey: NiuStreetBasemapSettings.storageKey(for: .amap))
    expect(NiuStreetBasemapSettings.load(for: .apple, defaults: ofmStreetDefaults) == .openFreeMap &&
           NiuStreetBasemapSettings.load(for: .amap, defaults: ofmStreetDefaults) == .amap &&
           NiuStreetBasemap(rawValue: "apple") == nil,
           "已持久化的 Apple 底图按路线服务分别回落默认值且不再可选")
    ofmStreetDefaults.set("corrupt", forKey: NiuStreetBasemapSettings.storageKey(for: .apple))
    ofmStreetDefaults.set("corrupt", forKey: NiuStreetBasemapSettings.storageKey(for: .amap))
    expect(NiuStreetBasemapSettings.load(for: .apple, defaults: ofmStreetDefaults) == .openFreeMap &&
           NiuStreetBasemapSettings.load(for: .amap, defaults: ofmStreetDefaults) == .amap,
           "损坏的底图偏好按路线服务分别回落默认值")
    expect(NiuStreetBasemapSettings.key != NiuStreetBasemapSettings.amapKey &&
           NiuStreetBasemapSettings.key != NiuMapOSMBasemapSettings.key &&
           NiuStreetBasemapSettings.amapKey != NiuRouteProviderSettings.providerKey &&
           NiuStreetBasemapSettings.amapKey != NiuMapBasemapCacheSettings.key &&
           NiuStreetBasemapSettings.amapKey != NiuMapAppearanceSettings.key,
           "两条路线的底图偏好使用独立设置键")
    NiuStreetBasemapSettings.save(.openFreeMap, for: .apple, defaults: ofmStreetDefaults)
    NiuStreetBasemapSettings.save(.amap, for: .amap, defaults: ofmStreetDefaults)
    expect(NiuStreetBasemapSettings.load(for: .apple, defaults: ofmStreetDefaults) == .openFreeMap &&
           NiuStreetBasemapSettings.load(for: .amap, defaults: ofmStreetDefaults) == .amap &&
           ofmStreetDefaults.string(forKey: NiuStreetBasemapSettings.storageKey(for: .apple)) == "openFreeMap" &&
           ofmStreetDefaults.string(forKey: NiuStreetBasemapSettings.storageKey(for: .amap)) == "amap",
           "两条路线的底图偏好分别持久化")
    expect(NiuOpenFreeMap.catalogURL.absoluteString == "https://tiles.openfreemap.org/planet",
           "TileJSON 目录固定为 OpenFreeMap /planet")

    let ofmTileJSON = Data(#"{"tilejson":"3.0.0","tiles":["https://tiles.openfreemap.org/planet/20260101_001001_pt/{z}/{x}/{y}.pbf"]}"#.utf8)
    expect(NiuOpenFreeMap.template(from: ofmTileJSON) == ofmTemplate,
           "TileJSON 应解析 tiles 数组中的模板")
    expect(NiuOpenFreeMap.template(from: Data(#"{"tiles":["https://tiles.openfreemap.org/planet/2030-01-02_v2/{z}/{x}/{y}.pbf"]}"#.utf8)) ==
           "https://tiles.openfreemap.org/planet/2030-01-02_v2/{z}/{x}/{y}.pbf",
           "OpenFreeMap 模板不得写死日期目录")
    let ofmInvalidTemplates = [
        "http://tiles.openfreemap.org/planet/20260101/{z}/{x}/{y}.pbf",
        "https://evil.example/planet/20260101/{z}/{x}/{y}.pbf",
        "https://tiles.openfreemap.org/planet/{z}/{x}/{y}.pbf",
        "https://tiles.openfreemap.org/planet/../{z}/{x}/{y}.pbf",
        "https://tiles.openfreemap.org/planet/20260101/extra/{z}/{x}/{y}.pbf",
        "https://tiles.openfreemap.org/planet/20260101/{z}/{x}/{y}.png",
        "https://tiles.openfreemap.org/planet/20260101/{z}/{x}/{y}.pbf?key=1",
        "https://tiles.openfreemap.org/planet/20260101/{z}/{x}/{y}.pbf#frag",
        "https://tiles.openfreemap.org:443/planet/20260101/{z}/{x}/{y}.pbf",
        "https://user@tiles.openfreemap.org/planet/20260101/{z}/{x}/{y}.pbf",
        "https://tiles.openfreemap.org/planet/20260101/%7Bz%7D/%7Bx%7D/%7By%7D.pbf",
        "https://tiles.openfreemap.org/planet//{z}/{x}/{y}.pbf",
        "https://tiles.openfreemap.org/planet/20260101/{y}/{x}/{z}.pbf"
    ]
    for invalidTemplate in ofmInvalidTemplates {
        expect(NiuOpenFreeMap.template(from: Data("{\"tiles\":[\"\(invalidTemplate)\"]}".utf8)) == nil &&
               NiuOpenFreeMap.tileURL(template: invalidTemplate, tile: ofmTile) == nil,
               "非法 OpenFreeMap 模板必须拒绝：\(invalidTemplate)")
    }
    expect(NiuOpenFreeMap.template(from: Data("{".utf8)) == nil &&
           NiuOpenFreeMap.template(from: Data(#"{"tiles":[]}"#.utf8)) == nil &&
           NiuOpenFreeMap.template(from: Data(
               #"{"tiles":["https://tiles.openfreemap.org/planet/20260101/{z}/{x}/{y}.pbf","https://tiles.openfreemap.org/planet/20260102/{z}/{x}/{y}.pbf"]}"#.utf8)) ==
               "https://tiles.openfreemap.org/planet/20260101/{z}/{x}/{y}.pbf",
           "TileJSON 解析应拒绝畸形 JSON 并取第一个合法模板")

    let ofmZ14Tile = NiuOSMTileCoordinate(z: 14, x: 13720, y: 6694)
    let ofmZ15TopLeft = NiuOSMTileCoordinate(z: 15, x: ofmZ14Tile.x * 2, y: ofmZ14Tile.y * 2)
    let ofmZ15BottomRight = NiuOSMTileCoordinate(z: 15, x: ofmZ14Tile.x * 2 + 1, y: ofmZ14Tile.y * 2 + 1)
    let ofmZ17TopLeft = NiuOSMTileCoordinate(z: 17, x: ofmZ14Tile.x * 8, y: ofmZ14Tile.y * 8)
    let ofmZ17Inner = NiuOSMTileCoordinate(z: 17, x: ofmZ14Tile.x * 8 + 1, y: ofmZ14Tile.y * 8 + 1)
    let ofmZ17BottomRight = NiuOSMTileCoordinate(z: 17, x: ofmZ14Tile.x * 8 + 7, y: ofmZ14Tile.y * 8 + 7)
    expect(NiuOpenFreeMap.sourceTile(for: NiuOSMTileCoordinate(z: 10, x: 511, y: 340)) ==
           NiuOSMTileCoordinate(z: 10, x: 511, y: 340) &&
           NiuOpenFreeMap.sourceTile(for: ofmZ14Tile) == ofmZ14Tile &&
           NiuOpenFreeMap.sourceTile(for: ofmTile) == ofmZ14Tile &&
           NiuOpenFreeMap.sourceTile(for: ofmZ15TopLeft) == ofmZ14Tile &&
           NiuOpenFreeMap.sourceTile(for: ofmZ17TopLeft) == ofmZ14Tile &&
           NiuOpenFreeMap.sourceTile(for: ofmZ17BottomRight) == ofmZ14Tile &&
           NiuOpenFreeMap.sourceTile(for: NiuOSMTileCoordinate(z: 19, x: 524287, y: 524287)) ==
           NiuOSMTileCoordinate(z: 14, x: 16383, y: 16383),
           "OpenFreeMap z14 以上统一回落到包含它的父瓦片用于去重")
    expect(NiuOpenFreeMap.tileURL(template: ofmTemplate, tile: ofmZ17BottomRight)?.absoluteString ==
           "https://tiles.openfreemap.org/planet/20260101_001001_pt/14/13720/6694.pbf" &&
           NiuOpenFreeMap.tileURL(template: ofmTemplate, tile: ofmZ14Tile)?.absoluteString ==
           "https://tiles.openfreemap.org/planet/20260101_001001_pt/14/13720/6694.pbf",
           "OpenFreeMap 请求 URL 应按父瓦片编号替换模板")

    // 3e-6b. OpenFreeMap 导航前方 2 公里预取规划与可见优先/开关/结束门控。
    let ofmNorth80 = 80.0
    let ofmParentRow = 1839
    let ofmStartPoint = NiuGeoPoint(latitude: ofmNorth80, longitude: 0)
    let ofmEastEndPoint = NiuGeoPoint(latitude: ofmNorth80, longitude: 0.2)
    let ofmSparseEast = NiuRouteGeometry(points: [ofmStartPoint, ofmEastEndPoint],
                                         steps: [], expectedTravelTime: 0)!
    let ofmZeroProgress = smokePrefetchProgress(ofmSparseEast, traveledMeters: 0)
    let ofmEastTiles = NiuOSMPrefetchPlanner.tiles(
        geometry: ofmSparseEast, progress: ofmZeroProgress, viewZoom: 14)
    expect(ofmEastTiles == (8192...8196).map { NiuOSMTileCoordinate(z: 14, x: $0, y: ofmParentRow) },
           "稀疏直线前方 2 公里应按距离插值得到有序父瓦片并在 2 公里处截断")
    expect(NiuOSMPrefetchPlanner.sourceZoom(for: 17) == 14 &&
           NiuOSMPrefetchPlanner.sourceZoom(for: 12) == 12 &&
           NiuOSMPrefetchPlanner.sourceZoom(for: -1) == 0 &&
           NiuOSMPrefetchPlanner.maximumSourceTiles == NiuOSMTilePolicy.maximumCachedParentTiles &&
           NiuOSMPrefetchPlanner.tiles(geometry: ofmSparseEast, progress: ofmZeroProgress,
                                       viewZoom: 17) == ofmEastTiles,
           "前方预取统一使用 min(视野缩放,14) 父瓦片并限制计划数量")
    let ofmMidProgress = smokePrefetchProgress(ofmSparseEast, traveledMeters: 1000)
    let ofmMidTiles = NiuOSMPrefetchPlanner.tiles(
        geometry: ofmSparseEast, progress: ofmMidProgress, viewZoom: 16)
    expect(ofmMidTiles == (8194...8199).map { NiuOSMTileCoordinate(z: 14, x: $0, y: ofmParentRow) } &&
           !ofmMidTiles.contains(ofmEastTiles[0]),
           "预取应从投影进度 traveledMeters 起算并跳过已走过的父瓦片")
    expect(NiuOSMPrefetchPlanner.tiles(
        geometry: ofmSparseEast, progress: ofmZeroProgress, viewZoom: 14, maximumTiles: 2) ==
           Array(ofmEastTiles.prefix(2)),
           "预取计划受上限约束且保持最近优先顺序")
    expect(NiuOSMPrefetchPlanner.tiles(
        geometry: ofmSparseEast,
        progress: smokePrefetchProgress(ofmSparseEast, traveledMeters: ofmSparseEast.totalMeters),
        viewZoom: 14).isEmpty &&
           NiuOSMPrefetchPlanner.tiles(geometry: ofmSparseEast, progress: nil, viewZoom: 14).isEmpty &&
           NiuOSMPrefetchPlanner.tiles(
            geometry: ofmSparseEast,
            progress: smokePrefetchProgress(ofmSparseEast, traveledMeters: 0, isDegenerate: true),
            viewZoom: 14).isEmpty,
           "终点、缺失或退化路线进度不得产生前方预取")

    let ofmSparseTurn = NiuRouteGeometry(
        points: [NiuGeoPoint(latitude: ofmNorth80, longitude: 0),
                 NiuGeoPoint(latitude: ofmNorth80, longitude: 0.06),
                 NiuGeoPoint(latitude: ofmNorth80 + 0.01, longitude: 0.06)],
        steps: [], expectedTravelTime: 0)!
    let ofmTurnTiles = NiuOSMPrefetchPlanner.tiles(
        geometry: ofmSparseTurn,
        progress: smokePrefetchProgress(ofmSparseTurn, traveledMeters: 0),
        viewZoom: 14)
    expect(ofmTurnTiles == [
        NiuOSMTileCoordinate(z: 14, x: 8192, y: ofmParentRow),
        NiuOSMTileCoordinate(z: 14, x: 8193, y: ofmParentRow),
        NiuOSMTileCoordinate(z: 14, x: 8194, y: ofmParentRow),
        NiuOSMTileCoordinate(z: 14, x: 8194, y: 1838),
        NiuOSMTileCoordinate(z: 14, x: 8194, y: 1837)
    ], "稀疏路段转折应在顶点继续采样并保留转向后的新父瓦片顺序")

    let ofmDedupRoute = NiuRouteGeometry(
        points: [NiuGeoPoint(latitude: ofmNorth80, longitude: 0),
                 NiuGeoPoint(latitude: ofmNorth80, longitude: 0),
                 NiuGeoPoint(latitude: ofmNorth80, longitude: 0.03),
                 NiuGeoPoint(latitude: ofmNorth80, longitude: 0.03),
                 NiuGeoPoint(latitude: ofmNorth80, longitude: 0)],
        steps: [], expectedTravelTime: 0)!
    let ofmDedupTiles = NiuOSMPrefetchPlanner.tiles(
        geometry: ofmDedupRoute,
        progress: smokePrefetchProgress(ofmDedupRoute, traveledMeters: 0),
        viewZoom: 17)
    expect(ofmDedupTiles == [
        NiuOSMTileCoordinate(z: 14, x: 8192, y: ofmParentRow),
        NiuOSMTileCoordinate(z: 14, x: 8193, y: ofmParentRow)
    ] && Set(ofmDedupTiles).count == ofmDedupTiles.count,
           "重复点与折返重复经过同一父瓦片时只保留首次出现且不重复")

    let ofmEastToWest = NiuRouteGeometry(
        points: [ofmStartPoint, NiuGeoPoint(latitude: ofmNorth80, longitude: -0.2)],
        steps: [], expectedTravelTime: 0)!
    let ofmReplannedTiles = NiuOSMPrefetchPlanner.tiles(
        geometry: ofmEastToWest,
        progress: smokePrefetchProgress(ofmEastToWest, traveledMeters: 0),
        viewZoom: 14)
    expect(ofmReplannedTiles == [
        NiuOSMTileCoordinate(z: 14, x: 8192, y: ofmParentRow),
        NiuOSMTileCoordinate(z: 14, x: 8191, y: ofmParentRow),
        NiuOSMTileCoordinate(z: 14, x: 8190, y: ofmParentRow),
        NiuOSMTileCoordinate(z: 14, x: 8189, y: ofmParentRow),
        NiuOSMTileCoordinate(z: 14, x: 8188, y: ofmParentRow),
        NiuOSMTileCoordinate(z: 14, x: 8187, y: ofmParentRow)
    ] && ofmReplannedTiles != ofmEastTiles &&
           !ofmReplannedTiles.contains(NiuOSMTileCoordinate(z: 14, x: 8194, y: ofmParentRow)),
           "重算/替换路线后应按新几何重建前方父瓦片且不复用旧路线前瞻")

    let ofmAntimeridian = NiuRouteGeometry(
        points: [NiuGeoPoint(latitude: ofmNorth80, longitude: 179.99),
                 NiuGeoPoint(latitude: ofmNorth80, longitude: -179.99)],
        steps: [], expectedTravelTime: 0)!
    let ofmAntimeridianTiles = NiuOSMPrefetchPlanner.tiles(
        geometry: ofmAntimeridian,
        progress: smokePrefetchProgress(ofmAntimeridian, traveledMeters: 0),
        viewZoom: 14)
    expect(ofmAntimeridianTiles == [
        NiuOSMTileCoordinate(z: 14, x: 16383, y: ofmParentRow),
        NiuOSMTileCoordinate(z: 14, x: 0, y: ofmParentRow)
    ], "跨日期变更线应按最短经度插值并同时覆盖两侧边缘父瓦片")

    expect(NiuOSMPrefetchPlanner.isEligible(
        openFreeMapSelected: true, preloadEnabled: true, running: true, previewSuspended: false,
        mode: .liveMap, navigationFollowing: true, hasSelectedRoute: true,
        locationAuthorized: true, locationValid: true),
        "真实导航且选中 OpenFreeMap 并开启开关时才允许前方预取")
    for disabled in [
        NiuOSMPrefetchPlanner.isEligible(
            openFreeMapSelected: false, preloadEnabled: true, running: true, previewSuspended: false,
            mode: .liveMap, navigationFollowing: true, hasSelectedRoute: true,
            locationAuthorized: true, locationValid: true),
        NiuOSMPrefetchPlanner.isEligible(
            openFreeMapSelected: true, preloadEnabled: false, running: true, previewSuspended: false,
            mode: .liveMap, navigationFollowing: true, hasSelectedRoute: true,
            locationAuthorized: true, locationValid: true),
        NiuOSMPrefetchPlanner.isEligible(
            openFreeMapSelected: true, preloadEnabled: true, running: true, previewSuspended: false,
            mode: .rideDashboard, navigationFollowing: true, hasSelectedRoute: true,
            locationAuthorized: true, locationValid: true),
        NiuOSMPrefetchPlanner.isEligible(
            openFreeMapSelected: true, preloadEnabled: true, running: true, previewSuspended: true,
            mode: .liveMap, navigationFollowing: true, hasSelectedRoute: true,
            locationAuthorized: true, locationValid: true),
        NiuOSMPrefetchPlanner.isEligible(
            openFreeMapSelected: true, preloadEnabled: true, running: true, previewSuspended: false,
            mode: .liveMap, navigationFollowing: false, hasSelectedRoute: true,
            locationAuthorized: true, locationValid: true),
        NiuOSMPrefetchPlanner.isEligible(
            openFreeMapSelected: true, preloadEnabled: true, running: true, previewSuspended: false,
            mode: .liveMap, navigationFollowing: true, hasSelectedRoute: false,
            locationAuthorized: true, locationValid: true),
        NiuOSMPrefetchPlanner.isEligible(
            openFreeMapSelected: true, preloadEnabled: true, running: true, previewSuspended: false,
            mode: .liveMap, navigationFollowing: true, hasSelectedRoute: true,
            locationAuthorized: true, locationValid: false)
    ] {
        expect(!disabled, "关闭开关、预览/对齐、其他模式、定位无效或非活动导航不得预取")
    }
    let ofmPriorityA = NiuOSMTileCoordinate(z: 14, x: 100, y: 100)
    let ofmPriorityB = NiuOSMTileCoordinate(z: 14, x: 101, y: 100)
    expect(!NiuOSMPrefetchPlanner.canWarmVisibleFirst(
        plannedVisibleTiles: [ofmPriorityA, ofmPriorityB], decodedVisibleTiles: [ofmPriorityA],
        visibleInFlight: 0, prefetchInFlight: false, now: 10,
        nextRequestAt: 0, blockedUntil: 0, prefetchBlockedUntil: 0),
        "可见瓦片未全部就绪时不得预取")
    expect(!NiuOSMPrefetchPlanner.canWarmVisibleFirst(
        plannedVisibleTiles: [ofmPriorityA, ofmPriorityB], decodedVisibleTiles: [ofmPriorityA, ofmPriorityB],
        visibleInFlight: 1, prefetchInFlight: false, now: 10,
        nextRequestAt: 0, blockedUntil: 0, prefetchBlockedUntil: 0) &&
           !NiuOSMPrefetchPlanner.canWarmVisibleFirst(
            plannedVisibleTiles: [ofmPriorityA, ofmPriorityB],
            decodedVisibleTiles: [ofmPriorityA, ofmPriorityB],
            visibleInFlight: 0, prefetchInFlight: true, now: 10,
            nextRequestAt: 0, blockedUntil: 0, prefetchBlockedUntil: 0),
           "可见请求在途或已有预取在途时不再发起预取")
    expect(!NiuOSMPrefetchPlanner.canWarmVisibleFirst(
        plannedVisibleTiles: [ofmPriorityA], decodedVisibleTiles: [ofmPriorityA],
        visibleInFlight: 0, prefetchInFlight: false, now: 9,
        nextRequestAt: 10, blockedUntil: 0, prefetchBlockedUntil: 0) &&
           !NiuOSMPrefetchPlanner.canWarmVisibleFirst(
            plannedVisibleTiles: [ofmPriorityA], decodedVisibleTiles: [ofmPriorityA],
            visibleInFlight: 0, prefetchInFlight: false, now: 10,
            nextRequestAt: 0, blockedUntil: 11, prefetchBlockedUntil: 0) &&
           !NiuOSMPrefetchPlanner.canWarmVisibleFirst(
            plannedVisibleTiles: [ofmPriorityA], decodedVisibleTiles: [ofmPriorityA],
            visibleInFlight: 0, prefetchInFlight: false, now: 10,
            nextRequestAt: 0, blockedUntil: 0, prefetchBlockedUntil: 11),
           "预取遵守最小请求间隔、主机退避与预取冷却")
    expect(NiuOSMPrefetchPlanner.canWarmVisibleFirst(
        plannedVisibleTiles: [ofmPriorityA, ofmPriorityB],
        decodedVisibleTiles: [ofmPriorityA, ofmPriorityB],
        visibleInFlight: 0, prefetchInFlight: false, now: 10,
        nextRequestAt: 10, blockedUntil: 10, prefetchBlockedUntil: 10),
        "可见需求已满足、无在途且节流就绪时才允许单个预取")
    expect(NiuOSMPrefetchPlanner.nextMissingSourceTile(
        in: [ofmPriorityA, ofmPriorityB], isCachedOrDecoded: { $0 == ofmPriorityA },
        isPending: { _ in false }, retryAt: { _ in nil }, now: 10) == ofmPriorityB &&
           NiuOSMPrefetchPlanner.nextMissingSourceTile(
            in: [ofmPriorityA, ofmPriorityB], isCachedOrDecoded: { _ in false },
            isPending: { $0 == ofmPriorityA }, retryAt: { _ in nil }, now: 10) == ofmPriorityB &&
           NiuOSMPrefetchPlanner.nextMissingSourceTile(
            in: [ofmPriorityA, ofmPriorityB], isCachedOrDecoded: { _ in false },
            isPending: { _ in false }, retryAt: { $0 == ofmPriorityA ? 20 : nil }, now: 10) == ofmPriorityB &&
           NiuOSMPrefetchPlanner.nextMissingSourceTile(
            in: [ofmPriorityA], isCachedOrDecoded: { _ in false },
            isPending: { _ in false }, retryAt: { _ in 20 }, now: 19) == nil &&
           NiuOSMPrefetchPlanner.nextMissingSourceTile(
            in: [ofmPriorityA], isCachedOrDecoded: { _ in false },
            isPending: { _ in false }, retryAt: { _ in 20 }, now: 20) == ofmPriorityA &&
           NiuOSMPrefetchPlanner.nextMissingSourceTile(
            in: [ofmPriorityA], isCachedOrDecoded: { _ in false },
            isPending: { _ in false }, retryAt: { _ in Double.infinity }, now: 100) == nil,
           "预取选择首个未缓存/未在途且不在失败冷却中的父瓦片，无法保留时永久跳过该次预取以避免循环")

    let ofmSynthetic = NiuOpenFreeMap.render(smokeOFMSyntheticTile(), tile: ofmZ14Tile)
    expect(ofmSynthetic != nil, "合法合成 MVT 应渲染成功")
    if let image = ofmSynthetic {
        expect(image.width == 256 && image.height == 256, "OpenFreeMap 渲染输出固定 256×256")
        let waterPixel = smokeOFMPixel(image, x: 20, y: 20)
        let landPixel = smokeOFMPixel(image, x: 20, y: 236)
        let parkPixel = smokeOFMPixel(image, x: 236, y: 30)
        let buildingPixel = smokeOFMPixel(image, x: 112, y: 180)
        let roadPixel = smokeOFMPixel(image, x: 64, y: 128)
        expect(smokeOFMMatches(waterPixel, red: 169, green: 212, blue: 239),
               "OpenFreeMap 水体填充应为 #A9D4EF，实际 RGB \(smokeOFMDescribe(waterPixel))")
        expect(smokeOFMMatches(landPixel, red: 243, green: 240, blue: 234),
               "OpenFreeMap 陆地底色应为 #F3F0EA，实际 RGB \(smokeOFMDescribe(landPixel))")
        expect(smokeOFMMatches(parkPixel, red: 205, green: 233, blue: 193),
               "OpenFreeMap 绿地填充应为 #CDE9C1，实际 RGB \(smokeOFMDescribe(parkPixel))")
        expect(smokeOFMMatches(buildingPixel, red: 226, green: 218, blue: 208),
               "OpenFreeMap 建筑填充应为 #E2DAD0，实际 RGB \(smokeOFMDescribe(buildingPixel))")
        expect(smokeOFMMatches(roadPixel, red: 250, green: 217, blue: 140),
               "OpenFreeMap 主干道核心应为 #FAD98C，实际 RGB \(smokeOFMDescribe(roadPixel))")
        var sampledColors = Set<Int>()
        for y in stride(from: 4, to: 256, by: 8) {
            for x in stride(from: 4, to: 256, by: 8) {
                let pixel = smokeOFMPixel(image, x: x, y: y)
                sampledColors.insert((pixel.r << 16) | (pixel.g << 8) | pixel.b)
            }
        }
        expect(sampledColors.count >= 5, "OpenFreeMap 矢量渲染不能退化为纯色占位图")
    }

    let ofmCropData = smokeOFMCropTile()
    let ofmParentImage = NiuOpenFreeMap.render(ofmCropData, tile: ofmZ14Tile)
    expect(ofmParentImage != nil, "z14 父瓦片合成 MVT 应渲染成功")
    if let image = ofmParentImage {
        let parentWaterPixel = smokeOFMPixel(image, x: 40, y: 40)
        let parentLandPixel = smokeOFMPixel(image, x: 220, y: 220)
        expect(smokeOFMMatches(parentWaterPixel, red: 169, green: 212, blue: 239),
               "z14 父瓦片左上应为水体 #A9D4EF，实际 RGB \(smokeOFMDescribe(parentWaterPixel))")
        expect(smokeOFMMatches(parentLandPixel, red: 243, green: 240, blue: 234),
               "z14 父瓦片右下应为陆地 #F3F0EA，实际 RGB \(smokeOFMDescribe(parentLandPixel))")
    }
    if let childWater = NiuOpenFreeMap.render(ofmCropData, tile: ofmZ15TopLeft),
       let childLand = NiuOpenFreeMap.render(ofmCropData, tile: ofmZ15BottomRight),
       let zoomedWater = NiuOpenFreeMap.render(ofmCropData, tile: ofmZ17Inner),
       let zoomedLand = NiuOpenFreeMap.render(ofmCropData, tile: ofmZ17BottomRight) {
        let childWaterA = smokeOFMPixel(childWater, x: 40, y: 40)
        let childWaterB = smokeOFMPixel(childWater, x: 220, y: 220)
        let childLandA = smokeOFMPixel(childLand, x: 40, y: 40)
        let childLandB = smokeOFMPixel(childLand, x: 220, y: 220)
        expect(smokeOFMMatches(childWaterA, red: 169, green: 212, blue: 239) &&
               smokeOFMMatches(childWaterB, red: 169, green: 212, blue: 239),
               "z15 左上子瓦片应全为水体 #A9D4EF，实际 RGB \(smokeOFMDescribe(childWaterA)) / \(smokeOFMDescribe(childWaterB))")
        expect(smokeOFMMatches(childLandA, red: 243, green: 240, blue: 234) &&
               smokeOFMMatches(childLandB, red: 243, green: 240, blue: 234),
               "z15 右下子瓦片应全为陆地 #F3F0EA，实际 RGB \(smokeOFMDescribe(childLandA)) / \(smokeOFMDescribe(childLandB))")
        let zoomedWaterA = smokeOFMPixel(zoomedWater, x: 40, y: 40)
        let zoomedWaterB = smokeOFMPixel(zoomedWater, x: 220, y: 220)
        let zoomedLandA = smokeOFMPixel(zoomedLand, x: 40, y: 40)
        let zoomedLandB = smokeOFMPixel(zoomedLand, x: 220, y: 220)
        expect(smokeOFMMatches(zoomedWaterA, red: 169, green: 212, blue: 239) &&
               smokeOFMMatches(zoomedWaterB, red: 169, green: 212, blue: 239),
               "z17 水体子瓦片应保持坐标比例与裁剪，实际 RGB \(smokeOFMDescribe(zoomedWaterA)) / \(smokeOFMDescribe(zoomedWaterB))")
        expect(smokeOFMMatches(zoomedLandA, red: 243, green: 240, blue: 234) &&
               smokeOFMMatches(zoomedLandB, red: 243, green: 240, blue: 234),
               "z17 陆子瓦片应保持坐标比例与裁剪，实际 RGB \(smokeOFMDescribe(zoomedLandA)) / \(smokeOFMDescribe(zoomedLandB))")
    } else {
        expect(false, "z14 以上子瓦片必须由父瓦片 PBF 成功渲染")
    }

    var ofmTruncatedLength = Data([0x1A])
    ofmTruncatedLength.append(smokeOFMVarint(0xFFFF_FFFF))
    let ofmUnknownLayerTile = smokeOFMTile([
        smokeOFMLayer(SmokeOFMLayerSpec(
            name: "not_a_map_layer", extent: 4096, keys: [], values: [],
            features: [smokeOFMFeature(type: 1, tags: [], geometry: [9, 0, 0])]))
    ])
    let ofmEmptyKnownLayerTile = smokeOFMTile([
        smokeOFMLayer(SmokeOFMLayerSpec(name: "water", extent: 4096, keys: [], values: [], features: []))
    ])
    var ofmBadGeometry = SmokeOFMGeometry()
    ofmBadGeometry.moveTo([(0, 0)])
    ofmBadGeometry.values.append(UInt32(2) | (UInt32(100_000) << 3))
    let ofmBadGeometryTile = smokeOFMTile([
        smokeOFMLayer(SmokeOFMLayerSpec(
            name: "transportation", extent: 4096, keys: [], values: [],
            features: [smokeOFMFeature(type: 2, tags: [], geometry: ofmBadGeometry.values)]))
    ])
    expect(NiuOpenFreeMap.render(Data(), tile: ofmZ14Tile) == nil &&
           NiuOpenFreeMap.render(Data([0x00]), tile: ofmZ14Tile) == nil &&
           NiuOpenFreeMap.render(Data([0x1A, 0x80, 0x80]), tile: ofmZ14Tile) == nil &&
           NiuOpenFreeMap.render(ofmTruncatedLength, tile: ofmZ14Tile) == nil &&
           NiuOpenFreeMap.render(ofmUnknownLayerTile, tile: ofmZ14Tile) == nil &&
           NiuOpenFreeMap.render(ofmEmptyKnownLayerTile, tile: ofmZ14Tile) == nil &&
           NiuOpenFreeMap.render(ofmBadGeometryTile, tile: ofmZ14Tile) == nil &&
           NiuOpenFreeMap.render(smokeOFMSyntheticTile(), tile: NiuOSMTileCoordinate(z: 20, x: 0, y: 0)) == nil &&
           NiuOpenFreeMap.render(smokeOFMSyntheticTile(), tile: NiuOSMTileCoordinate(z: 2, x: 4, y: 0)) == nil,
           "畸形、截断、无可用图层 PBF 和越界瓦片必须安全返回 nil")

    let ofmFarProgress = NiuRouteProgress(traveledMeters: 10, totalMeters: 100, remainingMeters: 90,
                                          fraction: 0.1, distanceFromRouteMeters: 35,
                                          segmentBearingDegrees: 0, isDegenerate: false)
    let ofmEdgeProgress = NiuRouteProgress(traveledMeters: 10, totalMeters: 100, remainingMeters: 90,
                                           fraction: 0.1, distanceFromRouteMeters: 20,
                                           segmentBearingDegrees: 0, isDegenerate: false)
    let ofmDegenerateProgress = NiuRouteProgress(traveledMeters: 0, totalMeters: 0, remainingMeters: 0,
                                                 fraction: 0, distanceFromRouteMeters: 35,
                                                 segmentBearingDegrees: nil, isDegenerate: true)
    expect(NiuRouteWarningPolicy.isOffRoute(following: true, progress: ofmFarProgress, threshold: 20) &&
           !NiuRouteWarningPolicy.isOffRoute(following: false, progress: ofmFarProgress, threshold: 20) &&
           !NiuRouteWarningPolicy.isOffRoute(following: true, progress: ofmEdgeProgress, threshold: 20) &&
           !NiuRouteWarningPolicy.isOffRoute(following: true, progress: ofmDegenerateProgress, threshold: 20),
           "偏航提示仅在导航跟随、非退化路线且距离超过阈值时触发")

    for width in [480.0, 568.0, 800.0, 1024.0] {
        let route = NiuRouteLineStyle(night: false, viewportWidth: width)
        expect(route.mainOuterWidth > route.outerWidth && route.mainWidth > route.width && route.width >= 2.5 &&
               route.outerWidth - route.width >= 2, "备用路线保留描边且比主线细")
    }
    let dayBox = NiuMapInfoBoxColors.palette(night: false)
    let nightBox = NiuMapInfoBoxColors.palette(night: true)
    expect(dayBox.background == "#FFFFFF" && dayBox.text == "#091321" &&
           nightBox.background == dayBox.text && nightBox.text == dayBox.background &&
           nightBox.accent != dayBox.accent && nightBox.warning != dayBox.warning, "信息框应按地图昼夜模式切换配色")
    // Independent map info-box transparency: default 34% transparent (alpha 0.66), clamp, persist.
    let infoBoxDefaults = UserDefaults(suiteName: "NiuMapInfoBoxSmoke-\(UUID().uuidString)")!
    expect(NiuMapInfoBoxSettings.useBLEWhiteDot(defaults: infoBoxDefaults), "蓝牙导航默认使用仪表白点")
    NiuMapInfoBoxSettings.setUseBLEWhiteDot(false, defaults: infoBoxDefaults)
    expect(!NiuMapInfoBoxSettings.useBLEWhiteDot(defaults: infoBoxDefaults), "记住蓝牙车辆箭头设置")
    expect(NiuInstrumentTurnCode.forInstruction("靠左进入辅路") == NiuInstrumentTurnCode.slightLeft &&
           NiuInstrumentTurnCode.forInstruction("右前方转弯") == NiuInstrumentTurnCode.slightRight &&
           NiuInstrumentTurnCode.forInstruction("进入环岛，从第2出口驶出") == NiuInstrumentTurnCode.exitRoundabout &&
           NiuInstrumentTurnCode.forInstruction("环岛左转") == NiuInstrumentTurnCode.roundaboutLeft &&
           NiuInstrumentTurnCode.forInstruction("右转掉头") == NiuInstrumentTurnCode.rightUTurn &&
           NiuInstrumentTurnCode.forInstruction("Turn left onto Main Street") == NiuInstrumentTurnCode.left &&
           NiuInstrumentTurnCode.forInstruction("Keep left") == NiuInstrumentTurnCode.slightLeft &&
           NiuInstrumentTurnCode.forInstruction("沿长安街向东骑行") == nil,
           "完整转向语义映射支持左右前后、环岛、掉头与到达等官方转向码")
    expect(NiuInstrumentTurnCode.supportedCodes.contains(4) &&
           NiuInstrumentTurnCode.supportedCodes.contains(20) &&
           NiuInstrumentTurnCode.supportedCodes.contains(30) &&
           !NiuInstrumentTurnCode.supportedCodes.contains(9) &&
           !NiuInstrumentTurnCode.supportedCodes.contains(18),
           "官方转向码集合包含全部可用值且排除保留码")
    expect(NiuMapInfoBoxSettings.useBLENiuNavigationPrompt(defaults: infoBoxDefaults),
           "蓝牙地图默认使用小牛导航提示")
    NiuMapInfoBoxSettings.setUseBLENiuNavigationPrompt(false, defaults: infoBoxDefaults)
    expect(!NiuMapInfoBoxSettings.useBLENiuNavigationPrompt(defaults: infoBoxDefaults),
           "记住小牛导航提示开关")
    for rider in [CGPoint(x: 276, y: 204), CGPoint(x: 290, y: 188)] {
        let origin = NiuAmapStaticMapProjection.bleSnapshotOrigin(
            rider: rider, image: CGSize(width: 552, height: 408), output: CGSize(width: 345, height: 255))
        expect(origin.map { abs($0.x + rider.x - 172.5) < 0.001 &&
                            abs($0.y + rider.y - 173.4) < 0.001 } == true,
               "新快照与复用快照都应将车辆对齐到蓝牙仪表白点")
    }
    expect(NiuAmapStaticMapProjection.bleSnapshotOrigin(
        rider: .zero, image: CGSize(width: 552, height: 408), output: CGSize(width: 345, height: 255)) == nil,
        "蓝牙白点对齐不能使用裁切后有空白的快照")
    expect(NiuMapInfoBoxSettings.showSpeed(defaults: infoBoxDefaults), "地图默认显示速度")
    NiuMapInfoBoxSettings.setShowSpeed(false, defaults: infoBoxDefaults)
    expect(!NiuMapInfoBoxSettings.showSpeed(defaults: infoBoxDefaults), "地图记住隐藏速度设置")
    expect(NiuMapInfoBoxSettings.transparencyPercent(defaults: infoBoxDefaults) == 34,
           "信息框透明度默认 34%（底色 alpha 0.66）")
    expect(abs(NiuMapInfoBoxSettings.backgroundAlpha(forTransparencyPercent: 34) - 0.66) < 0.000001,
           "34% 透明应换算为底色不透明度 0.66")
    expect(abs(NiuMapInfoBoxSettings.backgroundAlpha(forTransparencyPercent: 0) - 1.0) < 0.000001 &&
           abs(NiuMapInfoBoxSettings.backgroundAlpha(forTransparencyPercent: 100)) < 0.000001,
           "0% 透明为完全不透明，100% 透明为完全透明")
    expect(abs(NiuMapInfoBoxSettings.backgroundAlpha(forTransparencyPercent: -20) - 1.0) < 0.000001 &&
           abs(NiuMapInfoBoxSettings.backgroundAlpha(forTransparencyPercent: 140)) < 0.000001 &&
           NiuMapInfoBoxSettings.normalizedTransparencyPercent(-1) == 0 &&
           NiuMapInfoBoxSettings.normalizedTransparencyPercent(101) == 100,
           "透明度换算必须对越界值安全钳制到 0...100")
    expect(NiuMapInfoBoxSettings.normalizedTransparencyPercent(.nan) == 34 &&
           NiuMapInfoBoxSettings.normalizedTransparencyPercent(.infinity) == 34,
           "非法透明度值应回落默认 34%")
    NiuMapInfoBoxSettings.setTransparencyPercent(52.5, defaults: infoBoxDefaults)
    expect(NiuMapInfoBoxSettings.transparencyPercent(defaults: infoBoxDefaults) == 52.5 &&
           abs(NiuMapInfoBoxSettings.backgroundAlpha(
               forTransparencyPercent: NiuMapInfoBoxSettings.transparencyPercent(defaults: infoBoxDefaults)) - 0.475) < 0.000001,
           "信息框透明度应本地持久化并正确参与换算")
    NiuMapInfoBoxSettings.setTransparencyPercent(250, defaults: infoBoxDefaults)
    expect(infoBoxDefaults.double(forKey: NiuMapInfoBoxSettings.key) == 100 &&
           NiuMapInfoBoxSettings.transparencyPercent(defaults: infoBoxDefaults) == 100,
           "设置越界高值应钳制为 100 并持久化")
    NiuMapInfoBoxSettings.setTransparencyPercent(-15, defaults: infoBoxDefaults)
    expect(infoBoxDefaults.double(forKey: NiuMapInfoBoxSettings.key) == 0 &&
           NiuMapInfoBoxSettings.transparencyPercent(defaults: infoBoxDefaults) == 0,
           "设置越界低值应钳制为 0 并持久化")
    infoBoxDefaults.set("corrupt", forKey: NiuMapInfoBoxSettings.key)
    expect(NiuMapInfoBoxSettings.transparencyPercent(defaults: infoBoxDefaults) == 34,
           "损坏的持久化透明度应安全回落默认 34%")
    expect(mapModeDefaults.double(forKey: NiuMapInfoBoxSettings.key) == 0,
           "信息框透明度不得写入或污染地图显示模式等其他设置")

    let dashWeatherDefaults = UserDefaults(suiteName: "NiuDashWeatherSmoke-\(UUID().uuidString)")!
    expect(NiuDashWeatherSettings.isEnabled(defaults: dashWeatherDefaults), "仪表天气开关默认开启")
    NiuDashWeatherSettings.setEnabled(false, defaults: dashWeatherDefaults)
    dashWeatherDefaults.set(true, forKey: "niu.dash.weather.v1")
    expect(!NiuDashWeatherSettings.isEnabled(defaults: dashWeatherDefaults),
           "旧高德仪表天气同意不迁移为 Open-Meteo 同意，显式关闭保持关闭")
    NiuDashWeatherSettings.setEnabled(true, defaults: dashWeatherDefaults)
    expect(NiuDashWeatherSettings.isEnabled(defaults: dashWeatherDefaults), "仪表天气开关持久化")
    NiuDashWeatherSettings.setEnabled(false, defaults: dashWeatherDefaults)
    expect(!NiuDashWeatherSettings.isEnabled(defaults: dashWeatherDefaults), "仪表天气开关可关闭")

        print("NiuSourceSmoke passed: source order, ride stats, map bounds/refresh policy, Apple route coordinate policy, OpenStreetMap projection/viewport/backoff policy, OpenFreeMap MVT/template/parent tile/route-lookahead prefetch/off-route policy, navigation geometry, recents, voice policy, AMap URL/parser/staticmap projection, Open-Meteo weather policy/parser, map appearance, cloud effective mask, replan policy, AES-GCM IPC, loopback, shared store, preview geometry and dashboard logic")
    }
}

private func smokeWheelDashboardChecks() {
    let suite = "NiuWheelDashboardSmoke-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let initial = NiuDashWheelPreferences.load(defaults: defaults)
    expect(!initial.pressure && !initial.temperature, "胎压胎温默认关闭")
    NiuDashWheelPreferences.save(pressure: true, temperature: false, defaults: defaults)
    let pressureOnly = NiuDashWheelPreferences.load(defaults: defaults)
    expect(pressureOnly.pressure && !pressureOnly.temperature, "胎压可独立持久化")
    NiuDashWheelPreferences.save(pressure: false, temperature: true, defaults: defaults)
    let temperatureOnly = NiuDashWheelPreferences.load(defaults: defaults)
    expect(!temperatureOnly.pressure && temperatureOnly.temperature, "胎温可独立持久化")
    NiuDashWheelPreferences.save(pressure: true, temperature: true, defaults: defaults)
    let both = NiuDashWheelPreferences.load(defaults: defaults)
    expect(both.pressure && both.temperature, "胎压胎温可同时持久化")

    expect(NiuDashFormatting.pressureBar(2.24) == "2.2" &&
           NiuDashFormatting.pressureBar(nil) == "—" &&
           NiuDashFormatting.wheelTemperatureC(15.2) == "15" &&
           NiuDashFormatting.wheelTemperatureC(0) == "0" &&
           NiuDashFormatting.wheelTemperatureC(-5.4) == "-5" &&
           NiuDashFormatting.wheelTemperatureC(.nan) == "—", "胎压一位小数、胎温整数及占位符")

    expect(!NiuDashSourceMask.wheelRequested(wheelPressure: false, wheelTemperature: false) &&
           NiuDashSourceMask.wheelRequested(wheelPressure: true, wheelTemperature: false) &&
           NiuDashSourceMask.wheelRequested(wheelPressure: false, wheelTemperature: true) &&
           NiuDashSourceMask.cloudRequested(storedMask: 0, cloudSoc: false, cloudRange: false) == false,
           "胎压胎温独立门控且不改变云端电量续航门控")

    let sizes: [(Int, Int)] = [(800, 260), (800, 336), (480, 192), (480, 272), (300, 200),
                               (320, 240), (360, 360), (1024, 600)]
    for (width, height) in sizes {
        guard let layout = NiuDashLayout.make(width: width, height: height) else {
            expect(false, "有效尺寸应生成布局")
            continue
        }
        let compact = layout.isWide && (height < 220 || layout.virtualWidth < 715)
        expect(NiuDashWheelStripLayout.make(layout: layout, pressure: false, temperature: false,
                                            compact: compact) == nil, "关闭时无胎压胎温条带")
        for (pressure, temperature) in [(true, false), (false, true), (true, true)] {
            guard let strip = NiuDashWheelStripLayout.make(layout: layout, pressure: pressure,
                                                            temperature: temperature, compact: compact) else {
                expect(false, "开启时应有胎压胎温布局")
                continue
            }
            expect(strip.rect.minX >= 0 && strip.rect.maxX <= layout.virtualWidth &&
                   strip.rect.minY >= 0 && strip.rect.maxY <= layout.virtualHeight &&
                   strip.pressureVisible == pressure && strip.temperatureVisible == temperature,
                   "胎压胎温条带在虚拟画布内且开关独立")
        }
    }
    guard let squareBoundary = NiuDashLayout.make(width: 345, height: 288),
          let smallBoundary = NiuDashLayout.make(width: 345, height: 231),
          let standardBoundary = NiuDashLayout.make(width: 630, height: 420) else {
        expect(false, "边界尺寸应生成布局")
        return
    }
    let squareStrip = NiuDashWheelStripLayout.make(layout: squareBoundary, pressure: true,
                                                    temperature: true, compact: false)
    expect(squareStrip?.rect.maxY == 288 - 5, "方屏 345×288 条带贴底且不越界")
    let smallStrip = NiuDashWheelStripLayout.make(layout: smallBoundary, pressure: true,
                                                   temperature: true, compact: false)
    expect(smallBoundary.mode == .small && smallStrip?.rect.maxY == 231 - 4,
           "小屏 345×231 条带贴底且不越界")
    let standardStrip = NiuDashWheelStripLayout.make(layout: standardBoundary, pressure: true,
                                                      temperature: true, compact: false)
    expect(standardStrip?.footerInset == 42 && standardStrip?.rowShift == 42,
           "标准屏 630..945 为底部条带预留下边界")

    let squareBandTop: CGFloat = 288 - 87 - 18 - 36
    let squareSideY = squareBandTop - 17
    let plateLimit = squareBandTop - 4
    let arcLimit = squareSideY - 15
    let squareRadius = max(34, min(116, min((plateLimit - 34) / 1.579, (arcLimit - 34) / 1.246)))
    let squareCY = max(34 + squareRadius,
                       min(164, min(plateLimit - 0.579 * squareRadius, arcLimit - 0.246 * squareRadius)))
    expect(squareCY - squareRadius >= 34 - 0.01 && squareCY + 0.579 * squareRadius <= plateLimit + 0.01 &&
           squareCY + 0.246 * squareRadius <= arcLimit + 0.01 && squareRadius >= 45,
           "方屏短高度时速度表与侧栏/仪表带分离")
    let smallShift = max(30, 278 - 230)
    expect(205 - smallShift <= 230 - 30 - 39 - 4, "小屏短高度时 BMS 数值不低于底部条带")
}

private func smokeDashPhotoOverlayChecks() {
    expect(NiuDashPhotoOverlay.defaultPercent == 20 &&
           NiuDashPhotoOverlay.minimumPercent == 0 &&
           NiuDashPhotoOverlay.maximumPercent == 100, "自定义背景整图遮罩默认 20% 且范围 0–100%")
    expect(NiuDashPhotoOverlay.clamped(-10) == 0 && NiuDashPhotoOverlay.clamped(0) == 0 &&
           NiuDashPhotoOverlay.clamped(100) == 100 && NiuDashPhotoOverlay.clamped(150) == 100,
           "整图遮罩越界值应钳制到 0–100")
    expect(NiuDashPhotoOverlay.percent(day: 0, night: 100, isNight: false) == 0 &&
           NiuDashPhotoOverlay.percent(day: 0, night: 100, isNight: true) == 100,
           "日间与夜间分别读取各自整图遮罩")
    expect(NiuDashPhotoOverlay.percent(day: -5, night: 155, isNight: false) == 0 &&
           NiuDashPhotoOverlay.percent(day: -5, night: 155, isNight: true) == 100,
           "读取整图遮罩同样钳制越界值")
    expect(NiuDashPhotoOverlay.alphaByte(for: 0) == 0 && NiuDashPhotoOverlay.alphaByte(for: 20) == 51 &&
           NiuDashPhotoOverlay.alphaByte(for: 30) == 77 && NiuDashPhotoOverlay.alphaByte(for: 100) == 255 &&
           NiuDashPhotoOverlay.alphaByte(for: 200) == 255,
           "整图遮罩透明度按 percent*255/100 四舍五入")
    expect(abs(NiuDashPhotoOverlay.alpha(for: 20) - CGFloat(51) / 255) < 0.000001,
           "整图遮罩 iOS 透明度使用 native CGFloat")
    for (mode, systemDark, expectedNight) in [(0, false, false), (0, true, true), (1, true, false), (2, false, true)] {
        let night = NiuDashAppearance.isNight(mode: mode, systemDark: systemDark)
        expect(night == expectedNight &&
               NiuDashPhotoOverlay.percent(day: 35, night: 65, isNight: night) == (expectedNight ? 65 : 35),
               "自动/日间/夜间模式整图遮罩与生效日夜对齐")
    }

    let suite = "NiuDashOverlaySmoke-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let fresh = NiuDashPhotoOverlayPreferences.load(defaults: defaults)
    expect(fresh.day == 20 && fresh.night == 20, "新安装整图遮罩日间/夜间默认均为 20%")
    // Previous installs keep their existing keys; missing overlay keys still start at 20%.
    let otherModeKey = "niu.dash.mode.v1"
    let otherSceneKey = "niu.dash.scene.v1"
    defaults.set(2, forKey: otherModeKey)
    defaults.set(1, forKey: otherSceneKey)
    let migrated = NiuDashPhotoOverlayPreferences.load(defaults: defaults)
    expect(migrated.day == 20 && migrated.night == 20 &&
           defaults.integer(forKey: otherModeKey) == 2 &&
           defaults.integer(forKey: otherSceneKey) == 1,
           "旧版本升级后保留其他设置且整图遮罩默认 20%")
    NiuDashPhotoOverlayPreferences.save(day: 0, night: 77, defaults: defaults)
    let explicitZero = NiuDashPhotoOverlayPreferences.load(defaults: defaults)
    expect(explicitZero.day == 0 && explicitZero.night == 77 &&
           defaults.integer(forKey: otherModeKey) == 2 &&
           defaults.integer(forKey: otherSceneKey) == 1,
           "整图遮罩显式 0/77 可持久化且不影响其他设置")
    NiuDashPhotoOverlayPreferences.save(day: 55, night: 77, defaults: defaults)
    let dayChanged = NiuDashPhotoOverlayPreferences.load(defaults: defaults)
    expect(dayChanged.day == 55 && dayChanged.night == 77, "保存日间整图遮罩不改变夜间值")
    NiuDashPhotoOverlayPreferences.save(day: 55, night: 100, defaults: defaults)
    let nightChanged = NiuDashPhotoOverlayPreferences.load(defaults: defaults)
    expect(nightChanged.day == 55 && nightChanged.night == 100, "保存夜间整图遮罩不改变日间值且保留上限 100")
    defaults.set(150, forKey: NiuDashPhotoOverlayPreferences.dayKey)
    defaults.set(-20, forKey: NiuDashPhotoOverlayPreferences.nightKey)
    let clampedLoad = NiuDashPhotoOverlayPreferences.load(defaults: defaults)
    expect(clampedLoad.day == 100 && clampedLoad.night == 0, "持久化越界整图遮罩读取时钳制到 0–100")
    NiuDashPhotoOverlayPreferences.save(day: 250, night: -5, defaults: defaults)
    expect(defaults.integer(forKey: NiuDashPhotoOverlayPreferences.dayKey) == 100 &&
           defaults.integer(forKey: NiuDashPhotoOverlayPreferences.nightKey) == 0,
           "持久化越界整图遮罩写入时同样钳制到 0–100")
}

private func smokeAppleRouteCoordinatePolicy() {
    let gps = NiuGeoPoint(latitude: 39.908, longitude: 116.397)
    let destination = NiuGeoPoint(latitude: 39.918, longitude: 116.407)
    let rawStart = NiuAmapCoordinate.wgs84ToGcj02(gps)
    let rawEnd = NiuAmapCoordinate.wgs84ToGcj02(destination)
    let fix = NiuAppleRouteCoordinateFix(latitude: gps.latitude, longitude: gps.longitude,
                                          fixTimestamp: 100, requestTimestamp: 104,
                                          horizontalAccuracy: 8)
    let shiftedRoute = [
        rawStart,
        NiuAmapCoordinate.wgs84ToGcj02(NiuGeoPoint(latitude: 39.913, longitude: 116.402)),
        rawEnd
    ]
    let shiftedAlternative = [
        NiuAmapCoordinate.wgs84ToGcj02(NiuGeoPoint(latitude: gps.latitude + 0.0001,
                                                   longitude: gps.longitude - 0.0001)),
        rawEnd
    ]
    let shifted = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [shiftedRoute, shiftedAlternative], requestFix: fix)
    expect(shifted.decision == .convertGcj02ToWgs84 && shifted.routes.count == 2 &&
           NiuNavigationGeometry.distanceMeters(from: gps, to: shifted.routes[0][0]) <= 45 &&
           NiuNavigationGeometry.distanceMeters(from: destination, to: shifted.routes[0].last!) < 5 &&
           NiuNavigationGeometry.distanceMeters(from: gps, to: shifted.routes[1][0]) <= 45 &&
           shifted.usableRouteIndices == [0, 1] && shifted.unsafeRouteIndices.isEmpty,
           "Apple 偏移路线及全部备选应统一反算为 WGS84 并归一化终点")
    expect(shifted.diagnosticText.contains("decision=corrected") &&
           shifted.diagnosticText.contains("accuracyM=8.0") &&
           !shifted.diagnosticText.contains("39.9") &&
           !shifted.diagnosticText.contains("116.4"),
           "Apple 路线坐标诊断应仅包含技术字段、取整距离与决定，不含坐标")
    let secondPass = NiuAppleRouteCoordinatePolicy.evaluate(routes: shifted.routes, requestFix: fix)
    expect(secondPass.decision == .preserveRaw && secondPass.routes == shifted.routes &&
           secondPass.usableRouteIndices == [0, 1] && secondPass.unsafeRouteIndices.isEmpty,
           "已归一化的 Apple 路线不得二次反算")

    let startPointOnlyRoute = [rawStart, gps]
    let startPointOnly = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [startPointOnlyRoute], requestFix: fix)
    expect(startPointOnly.decision == .convertGcj02ToWgs84,
           "Apple 坐标判定应比较路线起点而不是后续最近点")

    let rawRoute = [gps, NiuGeoPoint(latitude: 39.913, longitude: 116.402), destination]
    let unshifted = NiuAppleRouteCoordinatePolicy.evaluate(routes: [rawRoute], requestFix: fix)
    expect(unshifted.decision == .preserveRaw && unshifted.routes == [rawRoute] &&
           unshifted.usableRouteIndices == [0] && unshifted.unsafeRouteIndices.isEmpty,
           "未偏移 Apple 路线应原样保留")

    let staleFix = NiuAppleRouteCoordinateFix(latitude: gps.latitude, longitude: gps.longitude,
                                               fixTimestamp: 100, requestTimestamp: 108.1,
                                               horizontalAccuracy: 8)
    let stale = NiuAppleRouteCoordinatePolicy.evaluate(routes: [shiftedRoute], requestFix: staleFix)
    expect(stale.decision == .preserveRaw && stale.routes == [shiftedRoute] &&
           stale.usableRouteIndices.isEmpty && stale.unsafeRouteIndices == [0],
           "请求时定位超过 8 秒应保留原始 Apple 路线且排除疑似偏移路线")
    for accuracy in [66.0, -1.0, Double.nan, Double.infinity] {
        let poorFix = NiuAppleRouteCoordinateFix(latitude: gps.latitude, longitude: gps.longitude,
                                                  fixTimestamp: 100, requestTimestamp: 104,
                                                  horizontalAccuracy: accuracy)
        let poor = NiuAppleRouteCoordinatePolicy.evaluate(routes: [shiftedRoute], requestFix: poorFix)
        expect(poor.decision == .preserveRaw && poor.routes == [shiftedRoute] &&
               poor.usableRouteIndices.isEmpty && poor.unsafeRouteIndices == [0],
               "定位精度超出 0...65m 应保留原始 Apple 路线且排除疑似偏移路线")
    }
    for accuracy in [30.0, 60.0] {
        let fallbackFix = NiuAppleRouteCoordinateFix(latitude: gps.latitude, longitude: gps.longitude,
                                                      fixTimestamp: 100, requestTimestamp: 104,
                                                      horizontalAccuracy: accuracy)
        let fallback = NiuAppleRouteCoordinatePolicy.evaluate(routes: [shiftedRoute], requestFix: fallbackFix)
        expect(fallback.decision == .convertGcj02ToWgs84 &&
               fallback.usedFallbackEvidence &&
               fallback.routes.count == 1 &&
               NiuNavigationGeometry.distanceMeters(from: gps, to: fallback.routes[0][0]) <= 45,
               "精度 25...65m 且强改进的大陆偏移路线应走回退归一化")
    }
    let weakFallbackStart = NiuNavigationGeometry.offsetCoordinate(
        from: gps, headingDegrees: 0, distanceMeters: 260)
    let weakFallbackRaw = NiuAmapCoordinate.wgs84ToGcj02(weakFallbackStart)
    let fallbackFix = NiuAppleRouteCoordinateFix(latitude: gps.latitude, longitude: gps.longitude,
                                                  fixTimestamp: 100, requestTimestamp: 104,
                                                  horizontalAccuracy: 40)
    let weakFallback = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [[weakFallbackRaw, rawEnd]], requestFix: fallbackFix)
    expect(weakFallback.decision == .preserveRaw &&
           weakFallback.routes == [[weakFallbackRaw, rawEnd]] &&
           weakFallback.usableRouteIndices.isEmpty && weakFallback.unsafeRouteIndices == [0],
           "回退路径要求强改进，模糊偏移应保留原始路线并排除导航")
    for badFix in [
        NiuAppleRouteCoordinateFix(latitude: .nan, longitude: gps.longitude,
                                   fixTimestamp: 100, requestTimestamp: 104, horizontalAccuracy: 8),
        NiuAppleRouteCoordinateFix(latitude: gps.latitude, longitude: gps.longitude,
                                   fixTimestamp: 100, requestTimestamp: 96, horizontalAccuracy: 8),
        NiuAppleRouteCoordinateFix(latitude: gps.latitude, longitude: gps.longitude,
                                   fixTimestamp: .nan, requestTimestamp: 104, horizontalAccuracy: 8)
    ] {
        let invalid = NiuAppleRouteCoordinatePolicy.evaluate(routes: [shiftedRoute], requestFix: badFix)
        expect(invalid.decision == .preserveRaw && invalid.routes == [shiftedRoute] &&
               invalid.usableRouteIndices.isEmpty && invalid.unsafeRouteIndices == [0],
               "无效或未来定位时间应保留原始 Apple 路线且不崩溃")
    }

    let paris = NiuGeoPoint(latitude: 48.8566, longitude: 2.3522)
    let parisFix = NiuAppleRouteCoordinateFix(latitude: paris.latitude, longitude: paris.longitude,
                                               fixTimestamp: 100, requestTimestamp: 104,
                                               horizontalAccuracy: 8)
    let outsideRoute = [paris, NiuGeoPoint(latitude: 48.857, longitude: 2.353)]
    let outside = NiuAppleRouteCoordinatePolicy.evaluate(routes: [outsideRoute], requestFix: parisFix)
    expect(outside.decision == .preserveRaw && outside.routes == [outsideRoute] &&
           outside.usableRouteIndices == [0] && outside.unsafeRouteIndices.isEmpty,
           "中国大陆以外 Apple 路线不得反算且保持可用")
    let staleOutside = NiuAppleRouteCoordinatePolicy.evaluate(routes: [outsideRoute], requestFix: staleFix)
    expect(staleOutside.decision == .preserveRaw && staleOutside.usableRouteIndices == [0] &&
           staleOutside.unsafeRouteIndices.isEmpty,
           "定位过期时境外路线不疑似偏移，应保持可用")
    let tooCloseStart = NiuNavigationGeometry.offsetCoordinate(from: gps, headingDegrees: 0,
                                                               distanceMeters: 80)
    let tooClose = NiuAppleRouteCoordinatePolicy.evaluate(routes: [[tooCloseStart, rawEnd]], requestFix: fix)
    expect(tooClose.decision == .preserveRaw && tooClose.usableRouteIndices == [0] &&
           tooClose.unsafeRouteIndices.isEmpty,
           "原始起点距定位不足 120m 时应保留原始 Apple 路线")
    let correctedTooFarStart = NiuAmapCoordinate.wgs84ToGcj02(
        NiuNavigationGeometry.offsetCoordinate(from: gps, headingDegrees: 0, distanceMeters: 50))
    let correctedTooFar = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [[correctedTooFarStart, rawEnd]], requestFix: fix)
    expect(correctedTooFar.decision == .preserveRaw &&
           correctedTooFar.usableRouteIndices.isEmpty && correctedTooFar.unsafeRouteIndices == [0],
           "反算后起点仍超过 45m 且改善明显时应保留原始坐标并排除导航")

    let contraryAlternative = [gps, destination]
    let mixed = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [shiftedRoute, contraryAlternative], requestFix: fix)
    expect(mixed.decision == .convertGcj02ToWgs84 &&
           mixed.routes.count == 2 &&
           NiuNavigationGeometry.distanceMeters(from: gps, to: mixed.routes[0][0]) <= 45 &&
           mixed.routes[1] == contraryAlternative &&
           mixed.normalizedRouteIndices == [0] &&
           mixed.wgs84RouteIndices == [0, 1] &&
           mixed.usableRouteIndices == [0, 1] && mixed.unsafeRouteIndices.isEmpty,
           "冲突备选不得阻止主路线归一化，且已对齐备选保留原始坐标")
    let mixedSecondPass = NiuAppleRouteCoordinatePolicy.evaluate(routes: mixed.routes, requestFix: fix)
    expect(mixedSecondPass.decision == .preserveRaw && mixedSecondPass.routes == mixed.routes &&
           mixedSecondPass.usableRouteIndices == [0, 1] && mixedSecondPass.unsafeRouteIndices.isEmpty,
           "混合归一化结果再次评估不得二次偏移")

    let invalidAlternative = [NiuGeoPoint(latitude: .nan, longitude: 116.397)]
    let mixedInvalid = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [shiftedRoute, invalidAlternative], requestFix: fix)
    expect(mixedInvalid.decision == .convertGcj02ToWgs84 &&
           mixedInvalid.routes[0] == shifted.routes[0] &&
           mixedInvalid.routes[1] == invalidAlternative &&
           mixedInvalid.normalizedRouteIndices == [0] &&
           mixedInvalid.usableRouteIndices == [0] && mixedInvalid.unsafeRouteIndices == [1],
           "无效备选应原样保留且不阻止主路线归一化")
    let invalidPrimary = [NiuGeoPoint(latitude: .nan, longitude: 116.397)]
    let validAlternativeWithInvalidPrimary = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [invalidPrimary, shiftedRoute], requestFix: fix)
    expect(validAlternativeWithInvalidPrimary.decision == .convertGcj02ToWgs84 &&
           validAlternativeWithInvalidPrimary.routes[0] == invalidPrimary &&
           NiuNavigationGeometry.distanceMeters(from: gps, to: validAlternativeWithInvalidPrimary.routes[1][0]) <= 45 &&
           validAlternativeWithInvalidPrimary.usableRouteIndices == [1] &&
           validAlternativeWithInvalidPrimary.unsafeRouteIndices == [0],
           "主路线起点无效时仍应保留并归一化有效备选")
    let unsafePrimaryWithValidAlternative = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [[correctedTooFarStart, rawEnd], shiftedRoute], requestFix: fix)
    expect(unsafePrimaryWithValidAlternative.decision == .convertGcj02ToWgs84 &&
           unsafePrimaryWithValidAlternative.usableRouteIndices == [1] &&
           unsafePrimaryWithValidAlternative.unsafeRouteIndices == [0],
           "不可靠主路线不得阻止使用已证明可用的备选路线")
    let staleWithOverseasAlternative = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [shiftedRoute, outsideRoute], requestFix: staleFix)
    expect(staleWithOverseasAlternative.decision == .preserveRaw &&
           staleWithOverseasAlternative.usableRouteIndices == [1] &&
           staleWithOverseasAlternative.unsafeRouteIndices == [0],
           "定位过期时保留境外可用备选并排除大陆疑似偏移路线")

    let staleResponseFix = NiuAppleRouteCoordinateFix(
        latitude: gps.latitude, longitude: gps.longitude,
        fixTimestamp: 118, requestTimestamp: 120, horizontalAccuracy: 8)
    let staleWithResponse = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [shiftedRoute], requestFix: staleFix, responseFix: staleResponseFix)
    expect(staleWithResponse.decision == .convertGcj02ToWgs84 &&
           staleWithResponse.usedResponseFix &&
           NiuNavigationGeometry.distanceMeters(from: gps, to: staleWithResponse.routes[0][0]) <= 45,
           "请求定位过期时应使用响应时的新鲜可靠定位归一化")
    let invalidWithResponse = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [shiftedRoute],
        requestFix: NiuAppleRouteCoordinateFix(latitude: .nan, longitude: gps.longitude,
                                               fixTimestamp: 100, requestTimestamp: 104, horizontalAccuracy: 8),
        responseFix: staleResponseFix)
    expect(invalidWithResponse.decision == .convertGcj02ToWgs84 &&
           invalidWithResponse.usedResponseFix,
           "无效请求定位时可用响应时新鲜定位归一化")
    let moderatelyPoorWithResponse = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [shiftedRoute],
        requestFix: NiuAppleRouteCoordinateFix(latitude: gps.latitude, longitude: gps.longitude,
                                               fixTimestamp: 100, requestTimestamp: 104, horizontalAccuracy: 40),
        responseFix: staleResponseFix)
    expect(moderatelyPoorWithResponse.decision == .convertGcj02ToWgs84 &&
           moderatelyPoorWithResponse.usedResponseFix &&
           !moderatelyPoorWithResponse.usedFallbackEvidence,
           "较粗请求定位遇到更准确的响应定位时应改用响应定位")
    let staleResponse = NiuAppleRouteCoordinateFix(
        latitude: gps.latitude, longitude: gps.longitude,
        fixTimestamp: 100, requestTimestamp: 120, horizontalAccuracy: 8)
    let bothStale = NiuAppleRouteCoordinatePolicy.evaluate(
        routes: [shiftedRoute], requestFix: staleFix, responseFix: staleResponse)
    expect(bothStale.decision == .preserveRaw && bothStale.routes == [shiftedRoute] &&
           bothStale.usableRouteIndices.isEmpty && bothStale.unsafeRouteIndices == [0],
           "请求与响应定位均过期时不得猜测偏移且不得导航疑似偏移路线")

    let rawDestination = rawEnd
    let destinationProof = NiuAppleDestinationCoordinatePolicy.evaluate(
        rawDestination: rawDestination,
        rawRouteEndpoint: rawEnd,
        normalizedRouteEndpoint: destination,
        routeWasNormalized: true)
    expect(destinationProof.decision == .converted &&
           destinationProof.appleNative == rawDestination &&
           destinationProof.canonicalWGS84 != nil &&
           NiuNavigationGeometry.distanceMeters(from: destination, to: destinationProof.canonicalWGS84!) < 5,
           "Apple 端点证明 GCJ-02 偏移时目的地应规范为 WGS84 并保留 Apple 原生坐标")
    let alreadyWGS = NiuAppleDestinationCoordinatePolicy.evaluate(
        rawDestination: destination,
        rawRouteEndpoint: rawEnd,
        normalizedRouteEndpoint: destination,
        routeWasNormalized: true)
    expect(alreadyWGS.decision == .alreadyWGS84 &&
           alreadyWGS.canonicalWGS84 == destination,
           "已是 WGS84 的 Apple 目的地不得再次偏移")
    let unrelatedEnd = NiuNavigationGeometry.offsetCoordinate(from: destination, headingDegrees: 0, distanceMeters: 400)
    let unrelatedDestination = NiuAppleDestinationCoordinatePolicy.evaluate(
        rawDestination: NiuNavigationGeometry.offsetCoordinate(from: destination, headingDegrees: 0, distanceMeters: 700),
        rawRouteEndpoint: unrelatedEnd,
        normalizedRouteEndpoint: NiuNavigationGeometry.offsetCoordinate(from: destination, headingDegrees: 0, distanceMeters: 300),
        routeWasNormalized: true)
    expect(unrelatedDestination.decision == .ambiguous &&
           unrelatedDestination.canonicalWGS84 == nil,
           "与端点无关的目的地不得被覆盖为路线吸附终点")
    let unprovenDestination = NiuAppleDestinationCoordinatePolicy.evaluate(
        rawDestination: rawDestination,
        rawRouteEndpoint: rawEnd,
        normalizedRouteEndpoint: destination,
        routeWasNormalized: false)
    expect(unprovenDestination.decision == .noProof && unprovenDestination.canonicalWGS84 == nil,
           "未证明偏移的路线不得改写目的地")
    let alignedDestination = NiuAppleDestinationCoordinatePolicy.evaluateAligned(
        rawDestination: destination, alignedRouteEndpoint: destination)
    expect(alignedDestination.decision == .alreadyWGS84 &&
           alignedDestination.canonicalWGS84 == destination &&
           alignedDestination.appleNative == nil,
           "已证明对齐的 Apple 路线附近目的地应按 WGS84 保留且不做 GCJ 转换")
    let farAlignedDestination = NiuAppleDestinationCoordinatePolicy.evaluateAligned(
        rawDestination: NiuNavigationGeometry.offsetCoordinate(from: destination, headingDegrees: 0, distanceMeters: 400),
        alignedRouteEndpoint: destination)
    expect(farAlignedDestination.decision == .ambiguous &&
           farAlignedDestination.canonicalWGS84 == nil,
           "远离已对齐端点的模糊目的地不得自动标为 WGS84")
    let missingAlignedEndpoint = NiuAppleDestinationCoordinatePolicy.evaluateAligned(
        rawDestination: destination, alignedRouteEndpoint: nil)
    expect(missingAlignedEndpoint.decision == .noProof &&
           missingAlignedEndpoint.canonicalWGS84 == nil,
           "无保留对齐端点时不得猜测目的地坐标")

    let legacyRecent = NiuRecentDestination(name: "旧地点", area: nil, latitude: gps.latitude, longitude: gps.longitude)
    expect(NiuRecentDestinationCoordinates.canonicalWGS84(for: legacyRecent) == nil &&
           NiuRecentDestinationCoordinates.appleRequestCoordinate(for: legacyRecent) == gps,
           "旧最近目的地应保持原坐标且不盲目转换")
    let amapRecent = NiuRecentDestination(name: "高德地点", area: nil, latitude: gps.latitude, longitude: gps.longitude,
                                          isCanonicalWGS84: true)
    expect(NiuRecentDestinationCoordinates.canonicalWGS84(for: amapRecent) == gps &&
           NiuRecentDestinationCoordinates.appleRequestCoordinate(for: amapRecent) == gps,
           "高德最近目的地不得盲目转回 GCJ-02")
    let appleShiftedRecent = NiuRecentDestination(name: "Apple 偏移地点", area: nil,
                                                  latitude: gps.latitude, longitude: gps.longitude,
                                                  isCanonicalWGS84: true,
                                                  appleNativeLatitude: rawStart.latitude,
                                                  appleNativeLongitude: rawStart.longitude,
                                                  isAppleShifted: true)
    expect(NiuRecentDestinationCoordinates.canonicalWGS84(for: appleShiftedRecent) == gps &&
           NiuRecentDestinationCoordinates.appleRequestCoordinate(for: appleShiftedRecent) == rawStart,
           "已证明偏移的 Apple 最近目的地应保留规范 WGS84 并复用原生 GCJ-02")
    let markerOnlyRecent = NiuRecentDestination(name: "仅标记地点", area: nil,
                                                latitude: gps.latitude, longitude: gps.longitude,
                                                isCanonicalWGS84: true, isAppleShifted: true)
    let restored = NiuRecentDestinationCoordinates.appleRequestCoordinate(for: markerOnlyRecent)
    expect(NiuNavigationGeometry.distanceMeters(from: rawStart, to: restored) < 1,
           "仅带 Apple 偏移标记的最近目的地可在 Apple 请求时恢复 GCJ-02")
    let legacyRecentData = Data("""
    [{"name":"旧记录","latitude":39.908,"longitude":116.397}]
    """.utf8)
    let decodedLegacy = try? JSONDecoder().decode([NiuRecentDestination].self, from: legacyRecentData)
    expect(decodedLegacy?.count == 1 && decodedLegacy?.first?.isCanonicalWGS84 == nil &&
           decodedLegacy?.first?.appleNativeLatitude == nil &&
           decodedLegacy?.first?.isAppleShifted == nil,
           "旧最近目的地历史 JSON 应兼容解码且不自动转换")
    let recentRoundTrip = try? JSONEncoder().encode([appleShiftedRecent])
    let decodedRoundTrip = recentRoundTrip.flatMap { try? JSONDecoder().decode([NiuRecentDestination].self, from: $0) }
    expect(decodedRoundTrip?.first == appleShiftedRecent,
           "规范 WGS84 与 Apple 原生坐标应可持久化往返")

    let inconsistentNative = NiuRecentDestination(
        name: "坏配对", area: nil, latitude: gps.latitude, longitude: gps.longitude,
        isCanonicalWGS84: true,
        appleNativeLatitude: rawStart.latitude + 0.05, appleNativeLongitude: rawStart.longitude,
        isAppleShifted: true)
    expect(inconsistentNative.appleNativeCoordinate == nil,
           "与规范坐标不一致的 Apple 原生坐标对不得使用")
    let halfNativePair = NiuRecentDestination(
        name: "半配对", area: nil, latitude: gps.latitude, longitude: gps.longitude,
        isCanonicalWGS84: true, appleNativeLatitude: rawStart.latitude, appleNativeLongitude: nil,
        isAppleShifted: true)
    let halfRestored = NiuRecentDestinationCoordinates.appleRequestCoordinate(for: halfNativePair)
    expect(halfNativePair.appleNativeCoordinate == nil &&
           NiuNavigationGeometry.distanceMeters(from: rawStart, to: halfRestored) < 1,
           "缺失一半原生坐标时应回退到已证明偏移的 GCJ-02 恢复")
    let unverifiedRecent = NiuRecentDestination(
        name: "未验证", area: nil, latitude: rawStart.latitude, longitude: rawStart.longitude,
        isCanonicalWGS84: false)
    expect(NiuRecentDestinationCoordinates.amapWGS84Coordinate(for: unverifiedRecent) == nil,
           "未验证的新 Apple 最近目的地不得作为高德 WGS84 使用")
    expect(NiuRecentDestinationCoordinates.amapWGS84Coordinate(for: legacyRecent) == gps &&
           NiuRecentDestinationCoordinates.amapWGS84Coordinate(for: amapRecent) == gps,
           "旧历史和高德记录保持原有 WGS84 行为")

    let historyDefaults = UserDefaults(suiteName: "NiuRecentHistorySmoke-\(UUID().uuidString)")!
    let legacyNative = NiuRecentDestination(name: "咖啡店", area: "旧区域",
                                            latitude: rawStart.latitude, longitude: rawStart.longitude)
    _ = NiuRecentDestinationsStore.record(legacyNative, defaults: historyDefaults)
    let unrelatedCanonicalNeighbor = NiuRecentDestination(
        name: "咖啡店", area: "邻点", latitude: gps.latitude + 0.02, longitude: gps.longitude,
        isCanonicalWGS84: true)
    _ = NiuRecentDestinationsStore.record(unrelatedCanonicalNeighbor, defaults: historyDefaults)
    let provenRecent = NiuRecentDestination(
        name: "咖啡店", area: nil, latitude: gps.latitude, longitude: gps.longitude,
        isCanonicalWGS84: true, appleNativeLatitude: rawStart.latitude,
        appleNativeLongitude: rawStart.longitude, isAppleShifted: true)
    var history = NiuRecentDestinationsStore.record(provenRecent, defaults: historyDefaults)
    expect(history.count == 2 &&
           history.first?.isCanonicalWGS84 == true &&
           history.first?.appleNativeCoordinate == rawStart &&
           history.first?.area == "旧区域" &&
           history.contains { $0.id == unrelatedCanonicalNeighbor.id } &&
           history.filter { $0.name == "咖啡店" }.count == 2,
           "证明偏移后应合并同名旧原生记录且不删除无关规范邻点")
    let amapRepeat = NiuRecentDestination(name: "咖啡店", area: "新区域",
                                          latitude: gps.latitude, longitude: gps.longitude,
                                          isCanonicalWGS84: true)
    history = NiuRecentDestinationsStore.record(amapRepeat, defaults: historyDefaults)
    expect(history.count == 2 &&
           history.first?.isCanonicalWGS84 == true &&
           history.first?.isAppleShifted == true &&
           history.first?.appleNativeCoordinate == rawStart &&
           history.first?.area == "新区域",
           "同规范坐标经高德重记应保留 Apple 原生元数据")
    let repeatRoundTrip = try? JSONEncoder().encode(history)
    let decodedHistory = repeatRoundTrip.flatMap { try? JSONDecoder().decode([NiuRecentDestination].self, from: $0) }
    expect(decodedHistory == history,
           "重复保存后的规范坐标与 Apple 原生元数据应稳定往返")

    let rerouteDefaults = UserDefaults(suiteName: "NiuRecentRerouteSmoke-\(UUID().uuidString)")!
    let ambiguousNew = NiuRecentDestination(name: "公园", area: "东门",
                                            latitude: rawStart.latitude, longitude: rawStart.longitude,
                                            isCanonicalWGS84: false)
    _ = NiuRecentDestinationsStore.record(ambiguousNew, defaults: rerouteDefaults)
    let provenPark = NiuRecentDestination(
        name: "公园", area: nil, latitude: gps.latitude, longitude: gps.longitude,
        isCanonicalWGS84: true, appleNativeLatitude: rawStart.latitude,
        appleNativeLongitude: rawStart.longitude, isAppleShifted: true)
    var rerouteHistory = NiuRecentDestinationsStore.updateExisting(provenPark, defaults: rerouteDefaults)
    expect(rerouteHistory.count == 1 &&
           rerouteHistory.first?.isCanonicalWGS84 == true &&
           rerouteHistory.first?.appleNativeCoordinate == rawStart &&
           rerouteHistory.first?.area == "东门",
           "偏航首次证明坐标应原地更新已有最近目的地")
    _ = NiuRecentDestinationsStore.clear(defaults: rerouteDefaults)
    rerouteHistory = NiuRecentDestinationsStore.updateExisting(provenPark, defaults: rerouteDefaults)
    expect(rerouteHistory.isEmpty,
           "已删除的最近目的地不得因偏航证明而重新出现")

    let legacyAmapDefaults = UserDefaults(suiteName: "NiuRecentLegacyAmapSmoke-\(UUID().uuidString)")!
    let legacyAmap = NiuRecentDestination(name: "旧高德复用", area: nil,
                                          latitude: gps.latitude, longitude: gps.longitude)
    _ = NiuRecentDestinationsStore.record(legacyAmap, defaults: legacyAmapDefaults)
    let legacyLoaded = NiuRecentDestinationsStore.load(defaults: legacyAmapDefaults).first!
    expect(legacyLoaded.isCanonicalWGS84 == nil &&
           NiuRecentDestinationCoordinates.amapWGS84Coordinate(for: legacyLoaded) == gps,
           "旧历史首次经高德使用应保持可用")
    let legacyAfterAmap = NiuRecentDestination(
        name: legacyLoaded.name, area: legacyLoaded.area,
        latitude: legacyLoaded.latitude, longitude: legacyLoaded.longitude,
        isCanonicalWGS84: legacyLoaded.isCanonicalWGS84,
        appleNativeLatitude: legacyLoaded.appleNativeLatitude,
        appleNativeLongitude: legacyLoaded.appleNativeLongitude,
        isAppleShifted: legacyLoaded.isAppleShifted)
    let legacyAfterSave = NiuRecentDestinationsStore.record(legacyAfterAmap, defaults: legacyAmapDefaults)
    expect(legacyAfterSave.count == 1 &&
           legacyAfterSave.first?.isCanonicalWGS84 == nil &&
           NiuRecentDestinationCoordinates.amapWGS84Coordinate(for: legacyAfterSave.first!) == gps,
           "旧历史经高德复用重记后仍保持未标记且不会阻塞下次高德规划")
    let alignedRecent = NiuRecentDestination(name: "已对齐地点", area: nil,
                                             latitude: destination.latitude, longitude: destination.longitude,
                                             isCanonicalWGS84: true)
    expect(NiuRecentDestinationCoordinates.amapWGS84Coordinate(for: alignedRecent) == destination &&
           NiuRecentDestinationCoordinates.canonicalWGS84(for: alignedRecent) == destination,
           "已证明对齐的 Apple 最近目的地可跨高德复用规范 WGS84")

    let emptyTracks = NiuAppleRouteCoordinatePolicy.evaluate(routes: [], requestFix: fix)
    expect(emptyTracks.decision == .preserveRaw && emptyTracks.routes.isEmpty &&
           emptyTracks.usableRouteIndices.isEmpty && emptyTracks.unsafeRouteIndices.isEmpty,
           "无 Apple 路线点时应安全保留空结果")
    let invalidTracks = [
        [NiuGeoPoint](),
        [NiuGeoPoint(latitude: .nan, longitude: 116.397)],
        [NiuGeoPoint(latitude: 91, longitude: 116.397)]
    ]
    for tracks in invalidTracks {
        let invalid = NiuAppleRouteCoordinatePolicy.evaluate(routes: [tracks], requestFix: fix)
        expect(invalid.decision == .preserveRaw &&
               invalid.reason == .invalidStart &&
               invalid.routeCount == 1 &&
               invalid.routes.count == 1 &&
               invalid.routes.first?.count == tracks.count &&
               invalid.usableRouteIndices.isEmpty &&
               invalid.unsafeRouteIndices == [0],
               "无效或空 Apple 路线点不得崩溃或触发反算")
    }
}

private func mapRefreshInput(
    hasAcceptedLocation: Bool = true,
    hasFix: Bool = true,
    signalLost: Bool = true,
    locationAuthorized: Bool = true,
    explicitRefreshPending: Bool = true,
    allowsStaleLocationRetry: Bool = false,
    snapshotInFlight: Bool = false,
    hasReusableSnapshot: Bool = false,
    throttleReady: Bool = false,
    backoffReady: Bool = true
) -> NiuMapRefreshInput {
    NiuMapRefreshInput(
        hasAcceptedLocation: hasAcceptedLocation,
        hasFix: hasFix,
        signalLost: signalLost,
        locationAuthorized: locationAuthorized,
        explicitRefreshPending: explicitRefreshPending,
        allowsStaleLocationRetry: allowsStaleLocationRetry,
        snapshotInFlight: snapshotInFlight,
        hasReusableSnapshot: hasReusableSnapshot,
        throttleReady: throttleReady,
        backoffReady: backoffReady
    )
}

private func smokePrefetchProgress(_ geometry: NiuRouteGeometry, traveledMeters: Double,
                                   isDegenerate: Bool = false) -> NiuRouteProgress {
    let total = max(0, geometry.totalMeters)
    let traveled = min(max(0, traveledMeters), total)
    let fraction = total > 0 ? traveled / total : 0
    return NiuRouteProgress(traveledMeters: traveled, totalMeters: total,
                            remainingMeters: max(0, total - traveled), fraction: fraction,
                            distanceFromRouteMeters: 0, segmentBearingDegrees: 0,
                            isDegenerate: isDegenerate)
}

private func appleFollowingInput(
    isFollowing: Bool = true,
    hasRoute: Bool = true,
    hasLocation: Bool = true,
    isBackgrounded: Bool = false,
    isApplicationActive: Bool = true,
    hasDisplayedBasemap: Bool = false,
    foregroundFreshSnapshotPending: Bool = false,
    snapshotInFlight: Bool = false,
    snapshotBackoffPending: Bool = false
) -> NiuAppleFollowingFallbackInput {
    NiuAppleFollowingFallbackInput(
        isFollowing: isFollowing,
        hasRoute: hasRoute,
        hasLocation: hasLocation,
        isBackgrounded: isBackgrounded,
        isApplicationActive: isApplicationActive,
        hasDisplayedBasemap: hasDisplayedBasemap,
        foregroundFreshSnapshotPending: foregroundFreshSnapshotPending,
        snapshotInFlight: snapshotInFlight,
        snapshotBackoffPending: snapshotBackoffPending
    )
}

private func offRouteInput(
    now: TimeInterval,
    fix: TimeInterval,
    accuracy: Double = 8,
    distance: Double,
    threshold: Double = 50,
    following: Bool = true,
    stale: Bool = false
) -> NiuOffRouteReplanInput {
    NiuOffRouteReplanInput(now: now, fixTimestamp: fix, horizontalAccuracy: accuracy,
                           distanceFromRouteMeters: distance, thresholdMeters: threshold,
                           isFollowing: following, isStale: stale)
}

private extension Array where Element == UInt8 {
    func windowsContains(_ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, count >= needle.count else { return false }
        for index in 0...(count - needle.count) {
            if Array(self[index..<(index + needle.count)]) == needle { return true }
        }
        return false
    }
}

private struct SmokeOFMRGB {
    let r: Int
    let g: Int
    let b: Int
}

private func smokeOFMPixel(_ image: CGImage, x: Int, y: Int) -> SmokeOFMRGB {
    guard x >= 0, y >= 0, x < image.width, y < image.height,
          image.bitsPerPixel == 32,
          let provider = image.dataProvider,
          let data = provider.data,
          let bytes = CFDataGetBytePtr(data) else { return SmokeOFMRGB(r: -1, g: -1, b: -1) }
    let offset = y * image.bytesPerRow + x * 4
    return SmokeOFMRGB(r: Int(bytes[offset]), g: Int(bytes[offset + 1]), b: Int(bytes[offset + 2]))
}

private func smokeOFMDescribe(_ pixel: SmokeOFMRGB) -> String {
    "R=\(pixel.r) G=\(pixel.g) B=\(pixel.b)"
}

private func smokeOFMMatches(_ pixel: SmokeOFMRGB, red: Int, green: Int, blue: Int,
                             tolerance: Int = 2) -> Bool {
    abs(pixel.r - red) <= tolerance &&
        abs(pixel.g - green) <= tolerance &&
        abs(pixel.b - blue) <= tolerance
}

private enum SmokeOFMValue {
    case string(String)
    case int(Int64)
}

private func smokeOFMVarint(_ value: UInt64) -> Data {
    var value = value
    var data = Data()
    while true {
        var byte = UInt8(value & 0x7F)
        value >>= 7
        if value != 0 { byte |= 0x80 }
        data.append(byte)
        if value == 0 { break }
    }
    return data
}

private func smokeOFMKey(_ field: Int, _ wire: Int) -> Data {
    smokeOFMVarint(UInt64((field << 3) | wire))
}

private func smokeOFMBytes(_ field: Int, _ bytes: Data) -> Data {
    var data = smokeOFMKey(field, 2)
    data.append(smokeOFMVarint(UInt64(bytes.count)))
    data.append(bytes)
    return data
}

private func smokeOFMString(_ field: Int, _ value: String) -> Data {
    smokeOFMBytes(field, Data(value.utf8))
}

private func smokeOFMVarintField(_ field: Int, _ value: UInt64) -> Data {
    var data = smokeOFMKey(field, 0)
    data.append(smokeOFMVarint(value))
    return data
}

private func smokeOFMPacked(_ field: Int, _ values: [UInt32]) -> Data {
    var packed = Data()
    for value in values {
        packed.append(smokeOFMVarint(UInt64(value)))
    }
    return smokeOFMBytes(field, packed)
}

private func smokeOFMValueMessage(_ value: SmokeOFMValue) -> Data {
    switch value {
    case .string(let text):
        return smokeOFMString(1, text)
    case .int(let number):
        if number >= 0 { return smokeOFMVarintField(5, UInt64(number)) }
        return smokeOFMVarintField(4, UInt64(bitPattern: number))
    }
}

private func smokeOFMZigzag(_ value: Int32) -> UInt32 {
    let wide = Int64(value)
    return UInt32(truncatingIfNeeded: (wide << 1) ^ (wide >> 63))
}

private struct SmokeOFMGeometry {
    var values: [UInt32] = []
    var cursorX: Int32 = 0
    var cursorY: Int32 = 0

    mutating func moveTo(_ points: [(Int32, Int32)]) {
        guard !points.isEmpty else { return }
        values.append(UInt32(1) | (UInt32(points.count) << 3))
        appendDeltas(points)
    }

    mutating func lineTo(_ points: [(Int32, Int32)]) {
        guard !points.isEmpty else { return }
        values.append(UInt32(2) | (UInt32(points.count) << 3))
        appendDeltas(points)
    }

    mutating func closePath() {
        values.append(UInt32(7) | (UInt32(1) << 3))
    }

    private mutating func appendDeltas(_ points: [(Int32, Int32)]) {
        for point in points {
            let dx = point.0 &- cursorX
            let dy = point.1 &- cursorY
            values.append(smokeOFMZigzag(dx))
            values.append(smokeOFMZigzag(dy))
            cursorX = point.0
            cursorY = point.1
        }
    }
}

private func smokeOFMFeature(type: UInt32, tags: [UInt32], geometry: [UInt32]) -> Data {
    var data = Data()
    if !tags.isEmpty { data.append(smokeOFMPacked(2, tags)) }
    data.append(smokeOFMVarintField(3, UInt64(type)))
    data.append(smokeOFMPacked(4, geometry))
    return data
}

private struct SmokeOFMLayerSpec {
    let name: String
    let extent: UInt32
    let keys: [String]
    let values: [SmokeOFMValue]
    let features: [Data]
    var unusualOrder: Bool = false
}

private func smokeOFMLayer(_ spec: SmokeOFMLayerSpec) -> Data {
    var data = Data()
    let nameField = smokeOFMString(1, spec.name)
    let extentField = smokeOFMVarintField(5, UInt64(spec.extent))
    let versionField = smokeOFMVarintField(15, 2)
    var featureFields: [Data] = []
    for feature in spec.features {
        featureFields.append(smokeOFMBytes(2, feature))
    }
    var valueFields: [Data] = []
    for value in spec.values {
        valueFields.append(smokeOFMBytes(4, smokeOFMValueMessage(value)))
    }
    var keyFields: [Data] = []
    for key in spec.keys {
        keyFields.append(smokeOFMString(3, key))
    }
    if spec.unusualOrder {
        for field in featureFields { data.append(field) }
        data.append(versionField)
        for field in valueFields { data.append(field) }
        for field in keyFields { data.append(field) }
        data.append(extentField)
        data.append(nameField)
    } else {
        data.append(versionField)
        data.append(nameField)
        for field in featureFields { data.append(field) }
        for field in keyFields { data.append(field) }
        for field in valueFields { data.append(field) }
        data.append(extentField)
    }
    return data
}

private func smokeOFMTile(_ layers: [Data]) -> Data {
    var data = Data()
    for layer in layers {
        data.append(smokeOFMBytes(3, layer))
    }
    return data
}

private func smokeOFMPolygon(_ points: [(Int32, Int32)]) -> [UInt32] {
    guard let first = points.first else { return [] }
    var geometry = SmokeOFMGeometry()
    geometry.moveTo([first])
    if points.count > 1 { geometry.lineTo(Array(points.dropFirst())) }
    geometry.closePath()
    return geometry.values
}

private func smokeOFMLine(_ points: [(Int32, Int32)]) -> [UInt32] {
    guard let first = points.first else { return [] }
    var geometry = SmokeOFMGeometry()
    geometry.moveTo([first])
    if points.count > 1 { geometry.lineTo(Array(points.dropFirst())) }
    return geometry.values
}

private func smokeOFMPoint(_ point: (Int32, Int32)) -> [UInt32] {
    var geometry = SmokeOFMGeometry()
    geometry.moveTo([point])
    return geometry.values
}

private func smokeOFMSyntheticTile() -> Data {
    let waterLayer = smokeOFMLayer(SmokeOFMLayerSpec(
        name: "water", extent: 4096, keys: [], values: [],
        features: [smokeOFMFeature(type: 3, tags: [],
                                   geometry: smokeOFMPolygon([(0, 0), (1800, 0), (1800, 1600), (0, 1600)]))],
        unusualOrder: true))
    let parkLayer = smokeOFMLayer(SmokeOFMLayerSpec(
        name: "park", extent: 4096, keys: ["class"], values: [.string("park")],
        features: [smokeOFMFeature(type: 3, tags: [0, 0],
                                   geometry: smokeOFMPolygon([(2300, 200), (3900, 200), (3900, 1800), (2300, 1800)]))],
        unusualOrder: true))
    let buildingLayer = smokeOFMLayer(SmokeOFMLayerSpec(
        name: "building", extent: 4096, keys: ["class"], values: [.string("yes")],
        features: [smokeOFMFeature(type: 3, tags: [0, 0],
                                   geometry: smokeOFMPolygon([(1500, 2400), (2500, 2400), (2500, 3300), (1500, 3300)]))],
        unusualOrder: true))
    let roadKeys = ["class", "brunnel", "name:zh", "name", "bridge"]
    let roadValues: [SmokeOFMValue] = [
        .string("primary"), .string("minor"), .string("path"), .string("secondary"),
        .string("bridge"), .string("主路"), .string("Main Road"), .string("滨江步道"),
        .string("江城路"), .string("测试桥"), .string("Test Bridge"), .string("yes")
    ]
    let transportationLayer = smokeOFMLayer(SmokeOFMLayerSpec(
        name: "transportation", extent: 4096, keys: roadKeys, values: roadValues,
        features: [
            smokeOFMFeature(type: 2, tags: [0, 0, 2, 5, 3, 6],
                            geometry: smokeOFMLine([(0, 2048), (4096, 2048)])),
            smokeOFMFeature(type: 2, tags: [0, 1, 2, 8],
                            geometry: smokeOFMLine([(2048, 0), (2048, 4096)])),
            smokeOFMFeature(type: 2, tags: [0, 2, 2, 7],
                            geometry: smokeOFMLine([(1200, 3600), (3800, 3600)])),
            smokeOFMFeature(type: 2, tags: [0, 3, 1, 4, 2, 9, 3, 10],
                            geometry: smokeOFMLine([(500, 600), (3500, 3300)]))
        ],
        unusualOrder: true))
    let nameLayer = smokeOFMLayer(SmokeOFMLayerSpec(
        name: "transportation_name", extent: 4096, keys: ["class", "name", "name:zh"],
        values: [.string("primary"), .string("Main Road"), .string("主路")],
        features: [smokeOFMFeature(type: 2, tags: [0, 0, 1, 1, 2, 2],
                                   geometry: smokeOFMLine([(0, 2048), (4096, 2048)]))]))
    let placeLayer = smokeOFMLayer(SmokeOFMLayerSpec(
        name: "place", extent: 4096, keys: ["name", "name:zh", "class"],
        values: [.string("People Square"), .string("人民广场"), .string("suburb")],
        features: [smokeOFMFeature(type: 1, tags: [0, 0, 1, 1, 2, 2],
                                   geometry: smokeOFMPoint((2900, 1000)))]))
    return smokeOFMTile([transportationLayer, placeLayer, waterLayer, buildingLayer, nameLayer, parkLayer])
}

private func smokeOFMCropTile() -> Data {
    let waterLayer = smokeOFMLayer(SmokeOFMLayerSpec(
        name: "water", extent: 4096, keys: [], values: [],
        features: [smokeOFMFeature(type: 3, tags: [],
                                   geometry: smokeOFMPolygon([(0, 0), (2048, 0), (2048, 2048), (0, 2048)]))],
        unusualOrder: true))
    return smokeOFMTile([waterLayer])
}

// v29 build trigger: merge upstream 589df2c

// NX Pro v30 build trigger
// retry
