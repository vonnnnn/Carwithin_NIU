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
        let limited = NiuPeakController(cap: 6_000_000, trigger: 64, target: 48, retries: 1)
        limited.setCeiling(4_500_000)
        limited.restore(at: 1, apply: { _ in true }, log: { _ in })
        precondition(limited.rate == 4_500_000)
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

    // 3f. 方向解析：目的地措辞优先，道路名中 left/right 不误判，直行/直走可见。
    expect(NiuNavigationGeometry.direction(for: "Your destination is on your left") == .destination,
           "目的地在左侧应视为到达提示而非左转")
    expect(NiuNavigationGeometry.direction(for: "目的地在左侧") == .destination, "中文目的地在左侧不应误判为左转")
    expect(NiuNavigationGeometry.direction(for: "沿 Left Road 直行") == .straight, "道路名中的 left 不应误判为左转")
    expect(NiuNavigationGeometry.direction(for: "Turn right onto Left Fork Road") == .right,
           "右转进入含 Left 的路名仍应识别为右转")
    expect(NiuNavigationGeometry.direction(for: "直走进入公园路") == .straight, "直走应显示直行指引")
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
    expect(NiuDashFormatting.speedText(staleSnapshot) == "—" && NiuDashFormatting.gaugeProgress(staleSnapshot) == nil,
           "速度过期显示破折号且无表针")
    let freshFiveSnapshot = NiuRideSnapshot(speedKmh: 30, elapsed: 10, distanceMeters: 50, accuracyMeters: 5,
                                            hasFix: true, signalLost: false, lastFixAge: 5)
    expect(NiuDashFormatting.hasValidFix(freshFiveSnapshot) && NiuDashFormatting.speedText(freshFiveSnapshot) == "30" &&
           NiuDashFormatting.gaugeProgress(freshFiveSnapshot) != nil, "定位恰好 5 秒仍视为新鲜（箭头有效、速度保留）")
    let staleFiveSnapshot = NiuRideSnapshot(speedKmh: 30, elapsed: 10, distanceMeters: 50, accuracyMeters: 5,
                                            hasFix: true, signalLost: false, lastFixAge: 5.1)
    expect(!NiuDashFormatting.hasValidFix(staleFiveSnapshot) && NiuDashFormatting.speedText(staleFiveSnapshot) == "—" &&
           NiuDashFormatting.gaugeProgress(staleFiveSnapshot) == nil, "定位超过 5 秒过期（箭头变暗、速度缺失、无表针）")
    let lostSnapshot = NiuRideSnapshot(speedKmh: 12, elapsed: 10, distanceMeters: 50, accuracyMeters: nil,
                                       hasFix: true, signalLost: true, lastFixAge: 9)
    expect(NiuDashFormatting.speedText(lostSnapshot) == "—" && !NiuDashFormatting.hasValidFix(lostSnapshot),
           "信号丢失不显示速度")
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

        print("NiuSourceSmoke passed: source order, ride stats, map bounds/refresh policy, navigation geometry, recents, voice policy, AMap URL/parser/staticmap projection, Open-Meteo weather policy/parser, map appearance, cloud effective mask, replan policy, AES-GCM IPC, loopback, shared store, preview geometry and dashboard logic")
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
