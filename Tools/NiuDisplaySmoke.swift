import Foundation
#if canImport(Network)
import Network
#endif

/// Pure settings checks for NIU Wi-Fi sizing, saved display margins, preset video defaults,
/// fragment formats, the auto-refresh millisecond-to-second schedule, dynamic (10–60 FPS)
/// pacing and automatic CarPlay source-frame-rate resolution.
///
/// macOS run command (no app target, no third-party dependencies):
///   swiftc -parse-as-library -swift-version 5 Sources/TDSCarKitCore/Localization.swift \
///     App/DisplayViewArea.swift Tools/NiuDisplaySmoke.swift -o "$RUNNER_TEMP/niu-display-smoke"
///   "$RUNNER_TEMP/niu-display-smoke"
@main
struct NiuDisplaySmoke {
    static func carPlayRouteRecovery() {
        precondition(NiuCarPlayControlRoute.network.requestedPort(7000) == 7000)
        precondition(!NiuCarPlayControlRoute.network.canRetrySetup(attempt: 1, wasReady: false))
        for route in [NiuCarPlayControlRoute.hotspotLoopback, .hotspotBridge,
                      .bluetoothLoopback, .bluetoothRetry] {
            precondition(route.requestedPort(7000) == nil)
            precondition(route.canRetrySetup(attempt: 1, wasReady: false))
            precondition(!route.canRetrySetup(attempt: 2, wasReady: false))
            precondition(!route.canRetrySetup(attempt: 1, wasReady: true))
            #if canImport(Network)
            checkLoopbackListener(route)
            #endif
        }
        let paths: [[NiuCarPlayControlRoute]] = [
            [.hotspotLoopback, .hotspotBridge, .hotspotConfigured],
            [.bluetoothNetwork, .bluetoothLoopback, .bluetoothRetry],
            [.network]
        ]
        for path in paths {
            for (index, route) in path.enumerated() {
                let next = path.dropFirst(index + 1).first
                precondition(route.recovery == next)
                precondition(route.retryDelays == (next == nil ? [3, 6, 9] : [3, 6]))
                precondition(!route.shouldRebind(after: 3, verified: false, video: false))
                precondition(!route.shouldRebind(after: 6, verified: true, video: false))
                precondition(!route.shouldRebind(after: 6, verified: false, video: true))
                precondition(route.shouldRebind(after: 6, verified: false, video: false) == (next != nil))
                for other in paths.flatMap({ $0 }) {
                    precondition(route.canResume(on: other) == path.dropFirst(index + 1).contains(other))
                }
                let configured = route == .network || route == .hotspotConfigured || route == .bluetoothNetwork
                precondition(route.sendsWiFi(localBLE: false) == configured)
                precondition(!route.sendsWiFi(localBLE: true))
                precondition((route.requestedPort(7000) == 7000) == configured)
                precondition(route.loopback == (!configured && route != .hotspotBridge))
            }
        }
        #if canImport(Network)
        for ip in ["127.0.0.1", "::1", "::ffff:127.0.0.1"] {
            precondition(NiuCarPlayControlRoute.loopbackPeer(NWEndpoint.Host(ip)) != nil)
        }
        for ip in ["172.20.10.3", "127.0.0.2", "::ffff:172.20.10.3"] {
            precondition(NiuCarPlayControlRoute.loopbackPeer(NWEndpoint.Host(ip)) == nil)
        }
        #endif
    }
    #if canImport(Network)
    private static func checkLoopbackListener(_ route: NiuCarPlayControlRoute) {
        // Start with the production service port and connect to the actual bound port.
        let queue = DispatchQueue(label: "CarWithin.test.localControl")
        let ready = DispatchSemaphore(value: 0)
        let accepted = DispatchSemaphore(value: 0)
        let target = "127.0.0.1"
        let listener = try! route.makeControlListener(port: route.requestedPort(7000), bindAddress: target)
        listener.newConnectionHandler = { peer in
            defer { peer.cancel() }
            if case .hostPort(let host, _) = peer.endpoint,
               NiuCarPlayControlRoute.loopbackPeer(host) != nil { accepted.signal() }
        }
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.start(queue: queue)
        defer { listener.cancel() }
        precondition(ready.wait(timeout: .now() + 5) == .success)
        guard let port = listener.port, port.rawValue != 0 else { preconditionFailure("no loopback port") }
        let client = NWConnection(host: NWEndpoint.Host(target), port: port, using: .tcp)
        client.start(queue: queue)
        defer { client.cancel() }
        precondition(accepted.wait(timeout: .now() + 5) == .success)
    }
    #endif

    static func preVideoRecoveryPolicy() {
        typealias Policy = NiuDashboardAP.PreVideoRecovery
        func waits(_ policy: Policy, at now: TimeInterval) -> Bool {
            policy.pendingRecovery(at: now) == nil
        }
        func commit(_ policy: inout Policy, at now: TimeInterval) -> Policy.Recovery? {
            guard let recovery = policy.pendingRecovery(at: now) else { return nil }
            let attempt = policy.noteRebuildExecuted(at: now)
            precondition(attempt == recovery.attempt)
            return recovery
        }
        precondition(Policy.minimumStallForTimeouts == 10)
        precondition(Policy.minimumSilenceWithoutResponse == 15)
        precondition(Policy.requiredConsecutiveTimeouts == 2)
        precondition(Policy.maximumRebuilds == 2)

        // Persistent 408s restart only at >=10 s stalled and two consecutive timeouts.
        do {
            var policy = Policy()
            precondition(waits(policy, at: 100))
            policy.beginAttempt(at: 0)
            precondition(waits(policy, at: 5))
            policy.recordResponse(status: 408, at: 5)
            precondition(policy.consecutiveTimeouts == 1)
            policy.recordResponse(status: 408, at: 9)
            precondition(waits(policy, at: 9.9))
            guard let recovery = commit(&policy, at: 10) else {
                preconditionFailure("persistent 408 should recover at the 10 s threshold")
            }
            precondition(recovery.reason == .consecutiveTimeouts)
            precondition(recovery.consecutiveTimeouts == 2)
            precondition(abs(recovery.stalled - 10) < 0.001)
            precondition(recovery.attempt == 1)
            precondition(policy.rebuilds == 1 && policy.isArmed)
            precondition(policy.consecutiveTimeouts == 0)
        }

        // One early 408 is harmless; a late success clears the streak and restarts the stall clock.
        do {
            var policy = Policy()
            policy.beginAttempt(at: 0)
            policy.recordResponse(status: 408, at: 5)
            precondition(waits(policy, at: 10))
            precondition(waits(policy, at: 14.9))
            let streakBeforeSuccess = policy.consecutiveTimeouts
            policy.recordResponse(status: 200, at: 15)
            precondition(streakBeforeSuccess == 1 && policy.consecutiveTimeouts == 0)
            precondition(policy.stalled(at: 15) == 0)
            precondition(waits(policy, at: 29.9))
            guard let recovery = commit(&policy, at: 30) else {
                preconditionFailure("silence after the late success should recover")
            }
            precondition(recovery.reason == .noResponse)
            precondition(recovery.consecutiveTimeouts == 0)
            precondition(abs(recovery.stalled - 15) < 0.001)
            precondition(recovery.attempt == 1)
        }

        // A single 408 cannot trigger on timeout count; only 15 s with no further response can.
        do {
            var policy = Policy()
            policy.beginAttempt(at: 0)
            policy.recordResponse(status: 408, at: 5)
            precondition(waits(policy, at: 19.9))
            guard let recovery = commit(&policy, at: 20) else {
                preconditionFailure("15 s without responses should recover")
            }
            precondition(recovery.reason == .noResponse)
            precondition(recovery.consecutiveTimeouts == 1)
            precondition(recovery.attempt == 1)
        }

        // Early command suppression may produce no 408 at all; 15 s of silence still recovers.
        do {
            var policy = Policy()
            policy.beginAttempt(at: 100)
            precondition(waits(policy, at: 114.9))
            guard let recovery = commit(&policy, at: 115) else {
                preconditionFailure("silent pre-video startup should recover at 15 s")
            }
            precondition(recovery.reason == .noResponse)
            precondition(recovery.consecutiveTimeouts == 0)
            precondition(abs(recovery.stalled - 15) < 0.001)
            precondition(recovery.attempt == 1)
        }

        // Checking a pending recovery does not consume an attempt until a rebuild executes.
        do {
            var policy = Policy()
            policy.beginAttempt(at: 0)
            policy.recordResponse(status: 408, at: 5)
            policy.recordResponse(status: 408, at: 8)
            guard let pending = policy.pendingRecovery(at: 10) else {
                preconditionFailure("pending recovery expected")
            }
            precondition(pending.attempt == 1 && policy.rebuilds == 0)
            precondition(policy.pendingRecovery(at: 10)?.attempt == 1)
            policy.recordResponse(status: 200, at: 10.1)
            precondition(policy.pendingRecovery(at: 10.2) == nil && policy.rebuilds == 0)
            policy.disarm()
            precondition(policy.pendingRecovery(at: 100) == nil && policy.rebuilds == 0)
        }

        // Each attempt resets its counters, keeps the startup cap, and stops after two rebuilds.
        do {
            var policy = Policy()
            policy.beginAttempt(at: 0)
            policy.recordResponse(status: 408, at: 5)
            policy.recordResponse(status: 408, at: 8)
            guard let first = commit(&policy, at: 10) else {
                preconditionFailure("first rebuild expected")
            }
            precondition(first.attempt == 1 && policy.rebuilds == 1)

            policy.beginAttempt(at: 11)
            precondition(policy.rebuilds == 1 && policy.consecutiveTimeouts == 0)
            precondition(policy.stalled(at: 11) == 0)
            policy.recordResponse(status: 408, at: 16)
            precondition(waits(policy, at: 20))
            policy.recordResponse(status: 408, at: 21)
            guard let second = commit(&policy, at: 21) else {
                preconditionFailure("second rebuild expected")
            }
            precondition(second.attempt == 2 && policy.rebuilds == 2 && policy.isExhausted)

            // A re-created control that never connects can still consume the second attempt via silence.
            policy.beginAttempt(at: 22)
            precondition(policy.rebuilds == 2 && policy.isExhausted)
            policy.recordResponse(status: 408, at: 40)
            policy.recordResponse(status: 408, at: 41)
            precondition(waits(policy, at: 100))
            precondition(waits(policy, at: 200))
            precondition(policy.rebuilds == 2)
        }

        // Silence after a rebuild when no new control connects reaches the second attempt, then stops.
        do {
            var policy = Policy()
            policy.beginAttempt(at: 0)
            guard commit(&policy, at: 15) != nil else {
                preconditionFailure("first silence rebuild expected")
            }
            guard let recovery = commit(&policy, at: 30) else {
                preconditionFailure("second silence rebuild expected")
            }
            precondition(recovery.attempt == 2 && recovery.reason == .noResponse)
            precondition(waits(policy, at: 120))
            precondition(policy.rebuilds == 2)
        }

        // Video stream setup / first video disarms recovery before a scheduled restart.
        do {
            var policy = Policy()
            policy.beginAttempt(at: 0)
            policy.recordResponse(status: 408, at: 5)
            policy.recordResponse(status: 408, at: 8)
            policy.disarm()
            precondition(waits(policy, at: 10))
            precondition(policy.rebuilds == 0)
            policy.recordResponse(status: 200, at: 11)
            precondition(waits(policy, at: 40))
            precondition(policy.rebuilds == 0)
            policy.beginAttempt(at: 41)
            precondition(!policy.isExhausted)
            policy.reset()
            precondition(policy.rebuilds == 0 && !policy.isArmed)
        }

        // Actual post-video local rebuild re-arms pre-video monitoring with a fresh attempt time;
        // a fresh control that never starts streams is still recovered up to the startup cap.
        do {
            var policy = Policy()
            policy.beginAttempt(at: 0)
            policy.disarm() // video arrived and worked
            precondition(waits(policy, at: 100))
            policy.beginAttempt(at: 57) // deliberate post-video local rebuild
            precondition(policy.rebuilds == 0)
            precondition(waits(policy, at: 71.9))
            guard let recovery = policy.pendingRecovery(at: 72) else {
                preconditionFailure("post-video rebuild should re-arm pre-video silence recovery")
            }
            precondition(recovery.reason == .noResponse && recovery.attempt == 1)
            precondition(abs(recovery.stalled - 15) < 0.001)

            // Fresh control verifies later; attempt timing resets while the startup cap persists.
            let firstAttempt = policy.noteRebuildExecuted(at: 72)
            precondition(firstAttempt == 1 && policy.rebuilds == 1)
            policy.beginAttempt(at: 73)
            precondition(policy.rebuilds == 1)
            policy.recordResponse(status: 408, at: 78)
            policy.recordResponse(status: 408, at: 81)
            precondition(waits(policy, at: 82))
            guard let second = policy.pendingRecovery(at: 83) else {
                preconditionFailure("fresh control with repeated 408 should reach the second rebuild")
            }
            precondition(second.reason == .consecutiveTimeouts && second.attempt == 2)
            _ = policy.noteRebuildExecuted(at: 83)
            policy.beginAttempt(at: 84)
            precondition(policy.isExhausted && waits(policy, at: 200))
        }

        // A pre-video rebuild performed before video arrived still counts against the startup cap
        // after a later post-video rebuild re-arms monitoring.
        do {
            var policy = Policy()
            policy.beginAttempt(at: 0)
            guard commit(&policy, at: 15) != nil else {
                preconditionFailure("initial pre-video rebuild expected")
            }
            policy.beginAttempt(at: 16)
            policy.disarm() // video eventually worked
            policy.beginAttempt(at: 57) // post-video local rebuild re-arm
            policy.recordResponse(status: 408, at: 62)
            policy.recordResponse(status: 408, at: 65)
            precondition(waits(policy, at: 66.9))
            guard let recovery = policy.pendingRecovery(at: 67) else {
                preconditionFailure("second pre-video rebuild should remain available")
            }
            precondition(recovery.attempt == 2 && recovery.reason == .consecutiveTimeouts)
            _ = commit(&policy, at: 67)
            policy.beginAttempt(at: 68)
            precondition(policy.rebuilds == 2 && waits(policy, at: 300))
        }
    }

    static func dashboardAPCompatibility() {
        do {
            var failures = NiuDashboardAP.StartFailures()
            precondition(!failures.shouldRejoin(ackTimeout: false, sentVideo: true))
            precondition(!failures.shouldRejoin(ackTimeout: true, sentVideo: false))
            precondition(!failures.shouldRejoin(ackTimeout: false, sentVideo: false))
            precondition(!failures.shouldRejoin(ackTimeout: true, sentVideo: false))
            precondition(failures.shouldRejoin(ackTimeout: true, sentVideo: false))
            precondition(!failures.shouldRejoin(ackTimeout: true, sentVideo: false))
            precondition(!failures.shouldRejoin(ackTimeout: false, sentVideo: true))
            precondition(!failures.shouldRejoin(ackTimeout: true, sentVideo: false))
            precondition(failures.shouldRejoin(ackTimeout: true, sentVideo: false))
        }
        do {
            var watch = NiuDashboardAP.SourceWatch()
            precondition(watch.sample(at: 1, event: false) == .wait)
            watch.video = 1
            watch.feedback = 20
            precondition(watch.sample(at: 21, event: true) == .wait) // static picture
            precondition(watch.sample(at: 26, event: false) == .probe)
            watch.feedback = 27
            watch.video = 27
            precondition(watch.sample(at: 28, event: true) == .wait)
            precondition(watch.sample(at: 34, event: false) == .probe)
            precondition(watch.sample(at: 36, event: false) == .restart)
            precondition(watch.sample(at: 38, event: false) == .wait)
            watch.video = 39
            watch.feedback = 40
            precondition(watch.sample(at: 50, event: false) == .wait) // cooldown
            precondition(watch.sample(at: 70, event: true) == .probe)
            precondition(watch.sample(at: 80, event: true) == .probe) // stale check
            precondition(watch.sample(at: 82, event: true) == .restart)
            watch.video = 83
            precondition(watch.sample(at: 120, event: false) == .wait)
        }
        let suite = "CarWithin.test.dashboardAP." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        NiuModelStore.save(.nxPro2025, defaults: defaults)
        // Only a matching, usable Wi-Fi connection may skip Bluetooth setup.
        do {
            let ready = NiuWiFiJoin.DashboardJoinAvailability.ready(ssid: "dash")
            precondition(NiuDashboardAP.startPlan(boundSSID: "dash", currentSSID: "dash", localReady: true, availability: ready) == .connected)
            precondition(NiuDashboardAP.startPlan(boundSSID: "dash", currentSSID: "dash",
                localReady: true, availability: ready, recheck: true) == .openAndJoin("dash"))
            precondition(NiuDashboardAP.restartAction(status: 0, ready: false, server: nil) == .open)
            precondition(NiuDashboardAP.restartAction(status: 1, ready: false, server: nil) == .wait)
            precondition(NiuDashboardAP.restartAction(status: 2, ready: true, server: "192.168.1.1") == .resume)
            precondition(NiuDashboardAP.restartAction(status: 2, ready: true, server: nil) == .stop)
            precondition(NiuDashboardAP.restartAction(status: 2, ready: false, server: "192.168.1.1") == .stop)
            precondition(NiuDashboardAP.restartAction(status: nil, ready: false, server: nil) == .stop)
            precondition(NiuNetworkReply.dashboardResumed.decision(for: .instrumentWiFi) == .reuse)
            precondition(NiuNetworkReply.dashboardResumed.decision(for: .phoneHotspot) == .incompatible)
            precondition(NiuDashboardAP.startPlan(boundSSID: "dash", currentSSID: "dash", localReady: false, availability: ready) == .openAndJoin("dash"))
            precondition(NiuDashboardAP.startPlan(boundSSID: "dash", currentSSID: "other", localReady: true, availability: ready) == .openAndJoin("dash"))
            precondition(NiuDashboardAP.startPlan(boundSSID: nil, currentSSID: "other", localReady: true, availability: .unbound) == .openOnly)
            precondition(NiuDashboardAP.startPlan(boundSSID: "dash", currentSSID: nil, localReady: true, availability: .missingPassword("dash")) == .openOnly)
            precondition(NiuDashboardAP.startPlan(boundSSID: "other", currentSSID: nil, localReady: false, availability: ready) == .openOnly)
        }
        // v16: NX Pro 2025 forces compatible Wi-Fi on instrument Wi-Fi.
        precondition(NiuDashboardAP.selected(defaults: defaults))
        defaults.set(true, forKey: "niuVideo.link.nxPro2025.bluetoothAP")
        precondition(NiuDashboardAP.selected(defaults: defaults))
        defaults.set(NiuWifiLinkMode.phoneHotspot.rawValue, forKey: NiuWifiLinkSettings.modeKey)
        precondition(!NiuDashboardAP.selected(defaults: defaults))
        defaults.set(NiuWifiLinkMode.instrumentWiFi.rawValue, forKey: NiuWifiLinkSettings.modeKey)
        for model in NiuModelIdentity.allCases where model != .nxPro2025 {
            NiuModelStore.save(model, defaults: defaults)
            precondition(!NiuDashboardAP.selected(defaults: defaults))
            NiuDashboardAP.setSelected(true, defaults: defaults)
            precondition(NiuDashboardAP.selected(defaults: defaults))
            defaults.set(NiuWifiLinkMode.phoneHotspot.rawValue, forKey: NiuWifiLinkSettings.modeKey)
            precondition(!NiuDashboardAP.selected(defaults: defaults))
            // iOS migrates the retired P2P mode to dashboard Wi-Fi. Keep the model's AP preference.
            defaults.removeObject(forKey: NiuModelStore.legacyDirectSelectionKey)
            defaults.set(NiuWifiLinkMode.wifiDirectP2P.rawValue, forKey: NiuWifiLinkSettings.modeKey)
            precondition(NiuWifiLinkSettings.load(defaults: defaults).mode == .instrumentWiFi)
            precondition(defaults.bool(forKey: NiuModelStore.legacyDirectSelectionKey))
            precondition(NiuDashboardAP.selected(defaults: defaults))
            NiuDashboardAP.setSelected(false, defaults: defaults)
            precondition(!NiuDashboardAP.selected(defaults: defaults))
        }
        NiuModelStore.save(.nxPro2025, defaults: defaults)
        precondition(NiuDashboardAP.selected(defaults: defaults))

        do {
            typealias Step = NiuDashboardAP.Recovery.Step
            func steps(_ replies: [(NiuDashboardAP.RestartAction, Bool)]) -> [Step] {
                var policy = NiuDashboardAP.Recovery()
                return replies.enumerated().map { index, sample in
                    policy.restartStep(sample.0, hasServer: sample.1, check: index + 1)
                }
            }
            // Fork v17: 复查 8 次才耗尽（上游 4 次）。
            precondition(NiuDashboardAP.restartChecks == 8)
            precondition(steps(Array(repeating: (.stop, false), count: 8))
                         == [.poll, .poll, .poll, .poll, .poll, .poll, .poll, .unavailable])
            precondition(steps([(.open, false), (.open, true), (.stop, false), (.open, false),
                                (.stop, false), (.open, true), (.stop, false), (.open, false)])
                         == [.poll, .poll, .poll, .poll, .poll, .poll, .poll, .unavailable])
            precondition(steps([(.stop, false), (.open, false), (.wait, false), (.resume, true)])
                         == [.poll, .poll, .poll, .ready])
            precondition(steps([(.open, false), (.stop, false), (.open, false), (.open, false)])
                         == [.poll, .poll, .poll, .reopen])
            var launch = NiuDashboardAP.Recovery()
            for i in 1...7 {
                precondition(launch.restartStep(.stop, hasServer: false, check: i, userStart: true) == .poll)
            }
            precondition(launch.restartStep(.stop, hasServer: false, check: 8, userStart: true) == .coldStart)
            precondition(launch.restartStep(.stop, hasServer: false, check: 8, userStart: true) == .unavailable)
            let mixed: [(NiuDashboardAP.RestartAction, Bool)] = [(.open, false), (.wait, false), (.stop, true)]
            for (sample, address) in mixed {
                var policy = NiuDashboardAP.Recovery()
                for i in 1...8 {
                    let step = policy.restartStep(i == 2 ? sample : .stop, hasServer: i == 2 && address,
                                                  check: i, userStart: true)
                    precondition(step == (i == 8 ? .unavailable : .poll))
                }
            }
            var refused = NiuDashboardAP.Recovery()
            precondition(refused.restartStep(.blocked, hasServer: false, check: 1, userStart: true) == .unavailable)
            precondition(refused.restartStep(.stop, hasServer: false, check: 8, userStart: true) == .unavailable)
        }
        var recovery = NiuDashboardAP.Recovery()
        precondition(recovery.observe(.open, hasServer: false) == .poll)
        precondition(recovery.observe(.stop, hasServer: false) == .unavailable)
        precondition(recovery.observe(.open, hasServer: false) == .poll)
        precondition(recovery.observe(.open, hasServer: true) == .poll)
        precondition(recovery.observe(.open, hasServer: false) == .poll)
        precondition(recovery.observe(.wait, hasServer: false) == .poll)
        precondition(recovery.observe(.open, hasServer: false) == .poll)
        precondition(recovery.observe(.open, hasServer: false) == .reopen)
        precondition(recovery.observe(.open, hasServer: false) == .poll)
        precondition(recovery.observe(.open, hasServer: false) == .poll)
        precondition(recovery.observe(.resume, hasServer: false) == .unavailable)
        precondition(recovery.observe(.resume, hasServer: true) == .ready)
        let transport = NiuTransportSettings()
        precondition(!transport.adapted(for: .instrumentWiFi, model: .nxPro2025).periodicHeartbeat)
        precondition(!transport.adapted(for: .instrumentWiFi, model: .nxPro2025).strictStart)
        for model in NiuModelIdentity.allCases {
            let ap = transport.adapted(for: .instrumentWiFi, model: model, dashboardAP: true)
            precondition(ap.strictStart && ap.periodicHeartbeat && !ap.idleHeartbeatCompat && ap.heartbeatInterval == .second3)
            var heartbeat = NiuHeartbeatState(isEnabled: ap.periodicHeartbeat, interval: ap.heartbeatInterval.seconds,
                                              idleHeartbeatCompat: ap.idleHeartbeatCompat)
            heartbeat.restart(at: 0)
            for tick in 1...360 {
                let now = Double(tick) / 60
                heartbeat.recordSuccessfulWrite(at: now)
                precondition(heartbeat.takeBeatIfDue(at: now) == (tick % 180 == 0))
            }
            heartbeat.restart(at: 7)
            precondition(!heartbeat.takeBeatIfDue(at: 9) && heartbeat.takeBeatIfDue(at: 10))
            let plan = NiuKeyframeSendPolicy.plan(model: model, format: .timestampCountdown,
                                                  mergeEnabled: true, dashboardAP: true)
            precondition(plan.separateParameterSets && !plan.mergesParameterSets && !plan.deduplicateParameterSets)
        }
        let padding = Data(count: 30)
        let waiting = Data([0x4e,0x57,40,1,0,0,0,0,2,0]) + padding
        let ready = Data([0x4e,0x57,40,1,192,168,1,1,2,2]) + padding
        guard let pending = NiuDashboardAP.status(waiting), let live = NiuDashboardAP.status(ready),
              case .success(let first) = NiuProjectionStatusDecoder.decodePartial(pending),
              case .success(let last) = NiuProjectionStatusDecoder.decodePartial(live) else {
            preconditionFailure("NX Pro AP status")
        }
        precondition(!first.reportsAPTCPReady && first.serverIPv4 == nil)
        precondition(last.reportsAPTCPReady && last.serverIPv4 == "192.168.1.1")
        precondition(NiuDashboardAP.status(ready.dropLast()) == nil)
        var bad = waiting
        bad[9] = 2
        precondition(NiuDashboardAP.status(bad) == nil)
        bad = ready
        bad[39] = 1
        precondition(NiuDashboardAP.status(bad) == nil)
    }

    static func dashboardManualJoin() {
        do {
            let address = "192.168.1.3"
            var late = NiuDashboardAP.JoinRecheck(initialLocal: nil)
            late.observe(local: nil, tapped: false)
            late.observe(local: address, tapped: false)
            precondition(late.canVerifyHiddenSSID(local: address))
            var existing = NiuDashboardAP.JoinRecheck(initialLocal: address)
            existing.observe(local: address, tapped: false)
            precondition(!existing.canVerifyHiddenSSID(local: address))
            precondition(existing.canVerifyHiddenSSID(local: "192.168.1.4"))
            var manual = existing
            manual.observe(local: address, tapped: true)
            manual.observe(local: address, tapped: false)
            precondition(manual.canVerifyHiddenSSID(local: address))
            existing.observe(local: nil, tapped: false)
            existing.observe(local: address, tapped: false)
            precondition(existing.canVerifyHiddenSSID(local: address))
        }
        let joinFlag = "com.apple.developer.networking.HotspotConfiguration"
        let infoFlag = "com.apple.developer.networking.wifi-info"
        for join in [false, true] {
            for info in [false, true] {
                let profile = NiuDashboardAP.Profile(flags: [joinFlag: join, infoFlag: info])
                precondition(profile.join == join && profile.info == info)
            }
        }
        let missing = NiuDashboardAP.Profile(flags: [:])
        precondition(!missing.join && !missing.info)
        var replies = NiuDashboardAP.StartupReplies()
        replies.recordPartial(3)
        let sample = Data([0x5a, 0xa5, 0, 7, 6, 7, 3, 0, 0, 0, 0x96])
        for _ in 0..<8 {
            replies.record(sample, category: .sequenceMismatch(type: 6, subtype: 7))
        }
        precondition(replies.frames == 8 && replies.invalid == 9 && replies.bytes == 88)
        precondition(replies.summary.components(separatedBy: "06/07 11B").count == 6)
        precondition(replies.summary.contains("残帧 3B"))

        precondition(NiuDashboardAP.joinAction(hotspotError: 7) == .cancel)
        precondition(NiuDashboardAP.joinAction(hotspotError: 8) == .manual)
        precondition(NiuDashboardAP.joinAction(hotspotError: nil) == .manual)
        precondition(NiuDashboardAP.joinAction(hotspotError: 9) == .verify)
        precondition(NiuDashboardAP.joinAction(hotspotError: 13) == .verify)

        let local = "192.168.1.12", server = "192.168.1.1"
        let wifi = NiuLocalLinkCandidate(interface: "en0", address: local)
        let cellular = NiuLocalLinkCandidate(interface: "pdp_ip0", address: local)
        precondition(NiuDashboardAP.link(server, candidates: [wifi]) == wifi)
        precondition(NiuDashboardAP.link(server, candidates: [cellular]) == nil)
        precondition(NiuDashboardAP.link(server, candidates: [wifi, wifi]) == nil)
        for ip in [local, "192.168.1.0", "192.168.1.255", "192.168.2.1", "169.254.0.1"] {
            precondition(NiuDashboardAP.link(ip, candidates: [wifi]) == nil)
        }
        func proof(_ address: String?, _ second: String?, _ previous: UInt64, _ ready: Bool) -> NiuDashboardAP.ManualRoute? {
            NiuDashboardAP.ManualRoute.verified(firstLocal: local, secondLocal: second, server: address,
                revision: 42, previousRevision: previous, ready: ready, candidates: [wifi])
        }
        precondition(proof(nil, local, 41, true) == nil)
        precondition(proof(server, "192.168.1.42", 41, true) == nil)
        precondition(proof(server, local, 42, true) == nil)
        precondition(proof(server, local, 41, false) == nil)
        let route = proof(server, local, 41, true)
        func gate(_ name: String?, _ manual: NiuDashboardAP.ManualRoute?, _ revision: UInt64,
                  _ address: String, _ active: Bool = true) -> NiuProvisioningStartResult {
            NiuProvisioningStartGate.dashboardTarget(decision: .accepted, freshTCP: true,
                providerReady: true, generation: 5, expectedGeneration: 5, serverIPv4: address,
                candidates: [wifi], joinedSSID: name, boundSSID: "dash", confirmedLocal: local,
                active: active, sessionMatches: true, manualRoute: manual, currentRevision: revision)
        }
        precondition(gate("dash", nil, 42, server) == .success(server))
        precondition(gate(nil, nil, 42, server) == .failure(.notJoined))
        precondition(gate(nil, route, 42, server) == .success(server))
        precondition(gate("other", route, 42, server) == .failure(.stalePreset))
        precondition(gate(nil, route, 43, server) == .failure(.routeMismatch))
        precondition(gate(nil, route, 42, "192.168.1.2") == .failure(.routeMismatch))
        precondition(gate(nil, route, 42, server, false) == .failure(.inactiveUI))
    }

    static func blePresetMetadata() {
        let suite = "CarWithin.test.blePresetMetadata." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            preconditionFailure("无法创建蓝牙预设测试 UserDefaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = String(repeating: "a", count: 64)
        let second = String(repeating: "b", count: 64)
        let third = String(repeating: "c", count: 64)
        let unknownProtocol = NiuBLEPresetMetadata.protocolLabel(nil)

        precondition(NiuBLEPresetMetadata.note(for: first, defaults: defaults) == nil)
        precondition(NiuBLEPresetMetadata.setNote("  备用仪表  ", for: first, defaults: defaults))
        precondition(NiuBLEPresetMetadata.note(for: first, defaults: defaults) == "备用仪表")
        precondition(NiuBLEPresetMetadata.note(for: second, defaults: defaults) == nil)
        precondition(NiuBLEPresetMetadata.setNote(String(repeating: "备", count: 80),
                                                 for: first, defaults: defaults))
        precondition(NiuBLEPresetMetadata.note(for: first, defaults: defaults)?.count ==
                     NiuBLEPresetMetadata.maximumNoteLength)
        precondition(NiuBLEPresetMetadata.setNote("   ", for: first, defaults: defaults))
        precondition(NiuBLEPresetMetadata.note(for: first, defaults: defaults) == nil)
        precondition(NiuBLEPresetMetadata.setNote("备用仪表", for: first, defaults: defaults))

        precondition(NiuBLEPresetMetadata.recordGattProtocol(20, for: first, defaults: defaults))
        precondition(NiuBLEPresetMetadata.lastProtocol(for: first, defaults: defaults) == 20)
        precondition(NiuBLEPresetMetadata.recordGattProtocol(21, for: first, defaults: defaults))
        precondition(NiuBLEPresetMetadata.lastProtocol(for: first, defaults: defaults) == 21)
        precondition(!NiuBLEPresetMetadata.recordGattProtocol(99, for: first, defaults: defaults))
        precondition(!NiuBLEPresetMetadata.recordGattProtocol(nil, for: first, defaults: defaults))
        precondition(NiuBLEPresetMetadata.lastProtocol(for: first, defaults: defaults) == 21)
        precondition(NiuBLEPresetMetadata.lastProtocol(for: second, defaults: defaults) == nil)

        precondition(NiuBLEPresetMetadata.recordGattProtocol(21, for: second, defaults: defaults))
        precondition(NiuBLEPresetMetadata.setNote("二号备注", for: second, defaults: defaults))
        precondition(NiuBLEPresetMetadata.associatedModel(for: first, defaults: defaults) == nil)
        precondition(NiuBLEPresetMetadata.setAssociatedModel("wind", for: first, defaults: defaults))
        precondition(NiuBLEPresetMetadata.setAssociatedModel("nltCiti2025", for: second, defaults: defaults))
        precondition(NiuBLEPresetMetadata.setAssociatedModel("wind", for: third, defaults: defaults))
        precondition(NiuBLEPresetMetadata.associatedModel(for: first, defaults: defaults) == "wind")
        precondition(!NiuBLEPresetMetadata.setAssociatedModel("not-a-model", for: first, defaults: defaults))
        precondition(NiuBLEPresetMetadata.associatedModel(for: first, defaults: defaults) == "wind")
        precondition(NiuBLEPresetMetadata.associatedModel(for: second, defaults: defaults) == "nltCiti2025")

        for raw in ["play", "nltCiti2025", "nstSport2025", "wind", "fxWind", "fsCiti2026"] {
            precondition(NiuBLEPresetMetadata.referenceProtocol(forModelRawValue: raw) == .v20)
        }
        for raw in ["mtSport2026", "nxt2Citi2026", "nxt2Sport2026", "nxMarathon2026", "nstCiti2026", "nlCiti2025"] {
            precondition(NiuBLEPresetMetadata.referenceProtocol(forModelRawValue: raw) == .v21)
        }
        for raw in ["fxtSport", "nxtSport"] {
            precondition(NiuBLEPresetMetadata.referenceProtocol(forModelRawValue: raw) == .uncertain)
        }
        precondition(NiuBLEPresetMetadata.referenceProtocol(forModelRawValue: "unknown") == nil)

        // Real GATT protocol wins over an associated model's reference protocol.
        precondition(NiuBLEPresetMetadata.displayProtocolLabel(for: first, defaults: defaults) ==
                     NiuBLEPresetMetadata.protocolLabel(21))
        precondition(NiuBLEPresetMetadata.displayProtocolLabel(for: second, defaults: defaults) ==
                     NiuBLEPresetMetadata.protocolLabel(21))
        // No real GATT: show the associated model's reference and mark it unidentified.
        precondition(NiuBLEPresetMetadata.displayProtocolLabel(for: third, defaults: defaults) ==
                     NiuBLEPresetProtocolReference.v20.label + " · " + CWL("待识别"))
        precondition(NiuBLEPresetMetadata.displayProtocolLabel(for: String(repeating: "d", count: 64),
                                                               defaults: defaults) == unknownProtocol)
        precondition(NiuBLEPresetMetadata.modelProtocolLabel(forModelRawValue: "wind",
                                                             selectedDigest: first,
                                                             defaults: defaults) ==
                     NiuBLEPresetMetadata.protocolLabel(21))
        precondition(NiuBLEPresetMetadata.modelProtocolLabel(forModelRawValue: "mtSport2026",
                                                             selectedDigest: first,
                                                             defaults: defaults) ==
                     NiuBLEPresetProtocolReference.v21.label)
        precondition(NiuBLEPresetMetadata.modelProtocolLabel(forModelRawValue: "wind",
                                                             selectedDigest: third,
                                                             defaults: defaults) ==
                     NiuBLEPresetProtocolReference.v20.label)
        precondition(NiuBLEPresetMetadata.modelProtocolLabel(forModelRawValue: "fxtSport",
                                                             selectedDigest: nil,
                                                             defaults: defaults) ==
                     NiuBLEPresetProtocolReference.uncertain.label)
        precondition(NiuBLEPresetMetadata.modelProtocolLabel(forModelRawValue: "unknown",
                                                             selectedDigest: nil,
                                                             defaults: defaults) ==
                     NiuBLEPresetProtocolReference.uncertain.label)

        NiuBLEPresetMetadata.clear(for: first, defaults: defaults)
        precondition(NiuBLEPresetMetadata.note(for: first, defaults: defaults) == nil)
        precondition(NiuBLEPresetMetadata.lastProtocol(for: first, defaults: defaults) == nil)
        precondition(NiuBLEPresetMetadata.associatedModel(for: first, defaults: defaults) == nil)
        precondition(NiuBLEPresetMetadata.note(for: second, defaults: defaults) == "二号备注")
        precondition(NiuBLEPresetMetadata.lastProtocol(for: second, defaults: defaults) == 21)
        precondition(NiuBLEPresetMetadata.associatedModel(for: second, defaults: defaults) == "nltCiti2025")
        precondition(NiuBLEPresetMetadata.associatedModel(for: third, defaults: defaults) == "wind")

        precondition(NiuBLEPresetMetadata.protocolLabel(20).contains("20"))
        precondition(NiuBLEPresetMetadata.protocolLabel(21).contains("21"))
        precondition(!unknownProtocol.isEmpty && !unknownProtocol.contains("20"))
        precondition(NiuBLEPresetMetadata.protocolLabel(99) == unknownProtocol)

        NiuBLEPresetMetadata.clear(for: second, defaults: defaults)
        NiuBLEPresetMetadata.clear(for: third, defaults: defaults)
        precondition(defaults.object(forKey: NiuBLEPresetMetadata.notesKey) == nil)
        precondition(defaults.object(forKey: NiuBLEPresetMetadata.lastGattProtocolKey) == nil)
        precondition(defaults.object(forKey: NiuBLEPresetMetadata.photoModelsKey) == nil)
    }

    static func main() {
        dashboardManualJoin()
        preVideoRecoveryPolicy()
        dashboardAPCompatibility()
        blePresetMetadata()
        let speeds: [Double?] = [nil, .nan, -1, 0, 1, 10, 10.1, 20, 20.1, 25, 25.1, 30, 31]
        precondition(speeds.map { NiuMapCadence.milliseconds(speedKmh: $0) } ==
                     [500, 500, 500, 500, 170, 170, 200, 200, 250, 250, 320, 320, 500])
        precondition((0...5).map { NiuMapCadence.retryDelay(attempt: $0) } == [0.5, 1, 2, 4, 8, 8])
        let suite = "CarWithin.NiuDisplaySmoke"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("无法创建测试 UserDefaults") }
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        precondition(!NiuPresetStore.needsFirstSelection(defaults: defaults))
        NiuPresetStore.beginFirstSelection(defaults: defaults)
        precondition(NiuPresetStore.needsFirstSelection(defaults: defaults))
        NiuPresetStore.didSelectModel(defaults: defaults)
        precondition(!NiuPresetStore.needsFirstSelection(defaults: defaults))
        projectionRecommendations()
        resolutionPersistence(defaults)
        validationBounds()
        encoderProfileBounds()
        sourceCanvas()
        presets(defaults)
        presetDefaults()
        independentSettings(defaults)
        niuAutoStopPolicy()
        transportSettings(defaults)
        modelPresets(defaults)
        bluetoothServiceIdentification()
        bluetoothCharacteristicRoles()
        fxProDiscoveryTicketAndCapability()
        navigationBindingValidator()
        bluetoothSettings()
        niuWifiLinkSettings()
        let hotspot = NiuLocalLinkCandidate(interface: "bridge100", address: "192.168.5.1", prefixLength: 28)
        let wifi = NiuLocalLinkCandidate(interface: "en0", address: "10.0.0.2")
        let links = [hotspot, wifi]
        precondition(NiuDiscoveredDashboard.agrees("192.168.5.2", services: ["192.168.5.2"]))
        precondition(!NiuDiscoveredDashboard.agrees(nil, services: ["192.168.5.2"]))
        precondition(!NiuDiscoveredDashboard.agrees("192.168.5.2", services: []))
        precondition(!NiuDiscoveredDashboard.agrees("192.168.5.2", services: ["192.168.5.3"]))
        precondition(!NiuDiscoveredDashboard.agrees("192.168.5.2", services: ["192.168.5.2", "192.168.5.3"]))
        precondition(NiuDiscoveredDashboard.link(for: "192.168.5.2", mode: .phoneHotspot, candidates: links) == hotspot)
        precondition(NiuDiscoveredDashboard.link(for: "10.0.0.3", mode: .joinedNetwork, candidates: links) == wifi)
        for host in ["192.168.5.0", "192.168.5.1", "192.168.5.15", "192.168.5.17", "10.0.0.3", "224.0.0.1"] {
            precondition(NiuDiscoveredDashboard.link(for: host, mode: .phoneHotspot, candidates: links) == nil)
        }
        precondition(NiuDiscoveredDashboard.link(for: "192.168.5.2", mode: .phoneHotspot, candidates: links + [hotspot]) == nil)
        precondition(NiuDiscoveredDashboard.link(for: "10.0.0.3", mode: .instrumentWiFi, candidates: links) == nil)
        precondition(NiuDiscoveredDashboard.link(for: "10.0.0.3", mode: .wifiDirectP2P, candidates: links) == nil)
        wifiProjectionGate()
        projectionSessionCoordinator()
        provisioningStartGate()
        carPlayRouteRecovery()
        phoneHotspotEarlyStartAndRecovery()
        provisioningAssist()
        wifiRoutingHistoryAndReasons()
        doubleBluetoothProvisioning()
        niuCapabilityAndSetupDiagnostics()
        outputRetryPolicy()
        firstPicturePolicy()
        hotspotStartupDiagnosis()
        localDashboardProfile()
        spsEditing()
        fxProKeyframeMergePolicy(defaults)
        autoRefreshSchedule()
        autoFrameRateSchedule()
        sourceFrameRateResolver()
        packetVectors()
        timestampCountdownVectors()
        responseDecoding()
        acknowledgementGate()
        heartbeatState()
        responseLogClassification()
        gracefulStopAndTelemetry()
        compatibilityPolicies()
        advancedProjectionOptions()
        customPresetFilesAndStore()
        niuFactoryPresetDefaults()
        bleDirectOccupancy()
        dashboardWiFiRepair()
        margins(defaults)
        aspectCompensation(defaults)
        sourceCanvasScale(defaults)
        print("NIU display smoke passed: standard presets/migrations, 800×260 iOS preset + 1280×520 compensated / 1600×520 disabled canvas, 60/6 defaults, independent keyframe/format/checksum/SPS settings, third timestamp＋countdown format (default on missing/invalid key), encoder High 3.0/3.1 budgets, P2P 192.168.1.1 fallback + subnet checks, NX model identity migration, 4 model presets (trial sizes), transport persistence, strict ACK/refusal/timeout/cancel state incl. late ACK rejection, heartbeat schedule/timeout, response decoder incl. echo liveness and 14-byte heartbeat shape, NIU BLE service mapping, notify/TX roles, navigation binding, 16 BLE settings/local dashboard, auto-refresh seconds, dynamic frame-rate pacing (10–60: idle/change/burst/decay/source cap), automatic source-frame-rate resolution, all three wire formats, margins, aspect compensation and manual CarPlay source canvas scaling")
    }

    /// Old versions wrote only `niuVideo.width`; the three old widths must survive, anything else falls back.
    private static func projectionRecommendations() {
        let wifi = ["wifi_navigation": true, "p2p_navigation": false]
        let warning = NiuProjectionRecommendation.bluetoothImageWarning
        precondition(warning(wifi, false) == nil)
        precondition(warning(["wifi_navigation": true, "bluetooth_pic_navigation": true], false) == nil)
        precondition(warning([:], true) != nil)
        let wifiOnly = ["wifi_navigation": true, "bluetooth_pic_navigation": false, "bluetooth_navigation": true]
        precondition(warning(wifiOnly, false) != nil && warning(wifiOnly, true) == warning(wifiOnly, false))
        precondition(warning(wifiOnly, false) != warning([:], true))
        let direct = ["wifi_navigation": true, "p2p_navigation": true]
        func suggest(_ model: String, _ panel: String?, _ flags: [String: Bool]) -> NiuProjectionRecommendation {
            .suggest(label: "测试车 · \(model) · SN …TEST", panel: panel, flags: flags)
        }
        let nx = suggest("NX 2026 风速Pro 冰川白", "800×480", direct)
        precondition(nx.preset == .niuOS800x480 && nx.preview?.contains("60 FPS · 6 Mbps") == true)
        precondition(nx.preferredMode == .instrumentWiFi)
        precondition(nx == suggest("NX 风速 Pro 2026", "800×480", direct))
        let wind = suggest("NX 风速 幻影紫", "480×272", [
            "wifi_navigation": false, "p2p_navigation": false, "bluetooth_pic_navigation": true,
            "bluetooth_navigation": true, "sup_conf_network": false
        ])
        precondition(wind.title == CWL("蓝牙图片投屏") && wind.preset == nil && wind.preview == nil)
        let modified = suggest("U MAX 动力版", nil, wifi)
        precondition(modified.title == CWL("仪表 Wi-Fi") && modified.preset == nil)
        precondition(NiuProjectionRecommendation.suggest(label: "NX Pro 2025 · U MAX · SN …TEST", panel: "800×480", flags: wifi).preset == nil)
        let nxWindWiFi = suggest("NX 风速 Pro 2026", "800×480", wifi)
        precondition(nxWindWiFi.preset == .niuOS800x480 && nxWindWiFi.preferredMode == .instrumentWiFi)
        precondition(suggest("NX 2026 风速Pro", "800×336", direct).preset == nil)
        let nxHyper = suggest("NX Hyper", nil, wifi)
        precondition(nxHyper.preset == .nxHyper2026 && nxHyper.preferredMode == .instrumentWiFi &&
                     nxHyper.title == CWL("仪表 Wi-Fi"))
        precondition(suggest("NX 赛道版", "800×480", wifi).preset == .nxHyper2026)
        precondition(suggest("NX 赛道版 2026", nil, direct).preset == .nxHyper2026)
        precondition(suggest("NX Hyper 5", nil, wifi).preset == nil)
        precondition(suggest("小牛 NX Hyper 2024 5 寸", "800×480", wifi).preset == .nxHyper2026)
        precondition(suggest("NXT Hyper", nil, wifi).preset == .nxtHyper260,
                     "NXT Hyper must never be recognized as NX Hyper")
        precondition(suggest("NX Pro 2025", "800×480", wifi).preset == .nxPro2025,
                     "NX Pro 2025 must never be recognized as NX Hyper")
        precondition(suggest("NX Pro 2025", "800×480", wifi).preferredMode == .instrumentWiFi)
        precondition(suggest("NX Pro 2025", "800×480", wifi).preview?.contains("800×336 · 60 FPS · 6 Mbps") == true)
        var shared = wifi
        shared["sup_conf_network"] = true
        precondition(suggest("NX Pro 2025", "800×480", shared).preferredMode == .instrumentWiFi)
        precondition(suggest("NX Pro 2025", "800×336", shared).preset == .nxPro2025)
        precondition(suggest("NX Pro 2025", "800×336", shared).preferredMode == .instrumentWiFi)
        precondition(suggest("NX Pro 2025", "800×480", wifi).preferredMode == .instrumentWiFi)
        precondition(suggest("NX Pro 2025", "800×336", wifi).preset == .nxPro2025)
        precondition(suggest("NX Pro 2025", "800×260", wifi).preset == nil)
        let fx = suggest("FX Pro 2025", "800×336", wifi)
        precondition(fx.preset == .fxPro2025 && fx.preferredMode == .instrumentWiFi &&
                     fx.preview?.contains("800×336 · 60 FPS · 6 Mbps") == true)
        precondition(suggest("FX Pro 2025", "800×480", shared).preferredMode == .instrumentWiFi)
        precondition(suggest("NXT Ultra", "800×480", wifi).preset == nil,
                     "other model dimension mismatch checks stay strict")
        let hintOnlyFlags = ["bluetooth_navigation": true]
        let hintOnly = suggest("U MAX", nil, hintOnlyFlags)
        precondition(hintOnly.title == CWL("不支持") &&
                     hintOnly.guidance == CWL("当前车辆仅支持蓝牙导航提示，不支持画面投屏。") &&
                     hintOnly.preset == nil && hintOnly.preferredMode == nil && hintOnly.preview == nil)
        var hintFalse = hintOnlyFlags
        hintFalse["wifi_navigation"] = false
        hintFalse["bluetooth_pic_navigation"] = false
        hintFalse["can_bus"] = true
        precondition(suggest("U MAX", nil, hintFalse).title == CWL("不支持"),
                     "false/missing/hidden flags still count as sole hint")
        precondition(suggest("U MAX", nil, [:]).title != CWL("不支持"), "no flags unchanged")
        precondition(suggest("U MAX", nil, ["bluetooth_navigation": false, "can_bus": true]).title != CWL("不支持"))
        for visibleFlag in ["cast_navigation", "wifi_navigation", "bluetooth_pic_navigation",
                            "p2p_navigation", "sup_conf_network", "dashboard_ble"] {
            var flags = hintOnlyFlags
            flags[visibleFlag] = true
            precondition(suggest("U MAX", nil, flags).title != CWL("不支持"),
                         "\(visibleFlag) support must prevent sole-hint unsupported result")
        }
        let uMaxBoth = suggest("U MAX", nil, ["wifi_navigation": true, "bluetooth_navigation": true])
        precondition(uMaxBoth.title == CWL("仪表 Wi-Fi") && uMaxBoth.preset == nil &&
                     uMaxBoth.preferredMode == nil, "U MAX with Wi-Fi + hints stays 仪表 Wi-Fi")
        let compatBoth = suggest("FX Pro 2025", "800×336",
                                 ["wifi_navigation": true, "bluetooth_navigation": true])
        precondition(compatBoth.preset == .fxPro2025 && compatBoth.preferredMode == .instrumentWiFi)
        let directBoth = suggest("NX 2026 风速Pro", "800×480",
                                 ["wifi_navigation": true, "p2p_navigation": true, "bluetooth_navigation": true])
        precondition(directBoth.preset == .niuOS800x480 && directBoth.title == CWL("仪表 Wi-Fi") &&
                     directBoth.preferredMode == .instrumentWiFi,
                     "NX 风速 Pro uses dashboard Wi-Fi")
        precondition(suggest("NXT Hyper", nil, shared).preferredMode == .instrumentWiFi,
                     "Legacy LAN recommendations use dashboard Wi-Fi")
        precondition(NiuPhoneHotspotCompatibility.applies(model: .nxPro2025, mode: .phoneHotspot))
        precondition(NiuPhoneHotspotCompatibility.applies(model: .fxPro2025, mode: .phoneHotspot))
        precondition(NiuPhoneHotspotCompatibility.applies(model: .nxWindPro2026, mode: .phoneHotspot))
        precondition(NiuPhoneHotspotCompatibility.applies(model: nil, mode: .phoneHotspot),
                     "active phone attempts for presets without model identity must work")
        precondition(!NiuPhoneHotspotCompatibility.applies(model: .nxPro2025, mode: .instrumentWiFi))
        precondition(!NiuPhoneHotspotCompatibility.applies(model: .fxPro2025, mode: .joinedNetwork))
        precondition(!NiuPhoneHotspotCompatibility.applies(model: .nxWindPro2026, mode: .wifiDirectP2P))
        func phoneFollowUp(_ decision: NiuNetworkReplyDecision, mode: NiuWifiLinkMode = .phoneHotspot,
                           start: Bool = true) -> TimeInterval {
            NiuPhoneHotspotCompatibility.followUpBudget(mode: mode, decision: decision,
                                                        startRequested: start, discoveryBudget: 90)
        }
        precondition(phoneFollowUp(.accepted) == 90 && phoneFollowUp(.observing) == 18)
        precondition(phoneFollowUp(.observing, start: false) == 0 && phoneFollowUp(.accepted, start: false) == 0)
        precondition(phoneFollowUp(.accepted, mode: .instrumentWiFi) == 0)
        precondition(phoneFollowUp(.observing, mode: .joinedNetwork) == 0)
        precondition(phoneFollowUp(.busy(.vehicle)) == 0 && phoneFollowUp(.unknownStatus(7)) == 0)
        precondition(phoneFollowUp(.rejected) == 0 && phoneFollowUp(.abnormal(2)) == 0)
        precondition(NiuPhonePollInterruption.partialResponse.mayWait(elapsed: 0.25))
        precondition(NiuPhonePollInterruption.disconnectPending.mayWait(elapsed: 1.25))
        precondition(!NiuPhonePollInterruption.partialResponse.mayWait(elapsed: 1.5))
        precondition(!NiuPhonePollInterruption.invalidResponse.mayWait(elapsed: 0))
        precondition(!NiuPhonePollInterruption.sessionChanged.mayWait(elapsed: 0))
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: .nxtMaster2025) == .instrumentWiFi)
        // v15: NX Pro 走上游已验证兼容 Wi-Fi 默认。
        precondition(NiuPhoneHotspotCompatibility.defaultMode(for: .nxPro2025) == .instrumentWiFi)
        precondition(NiuPhoneHotspotCompatibility.defaultMode(for: .fxPro2025) == .instrumentWiFi)
        precondition(NiuPhoneHotspotCompatibility.defaultMode(for: .nxWindPro2026) == nil)
        precondition(NiuPhoneHotspotCompatibility.selectedMode(model: .nxPro2025) == .instrumentWiFi)
        precondition(NiuPhoneHotspotCompatibility.selectedMode(model: .fxPro2025) == .instrumentWiFi)
        precondition(NiuPhoneHotspotCompatibility.selectedMode(model: .nxPro2025,
                                                               preferredMode: .joinedNetwork) == .joinedNetwork)
        precondition(NiuPhoneHotspotCompatibility.selectedMode(model: .fxPro2025,
                                                               preferredMode: .instrumentWiFi) == .instrumentWiFi)
        precondition(NiuPhoneHotspotCompatibility.selectedMode(model: .nxWindPro2026) == nil)
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: .nxPro2025) == .instrumentWiFi)
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: .fxPro2025) == .instrumentWiFi)
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: .nxWindPro2026) == .instrumentWiFi)
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: .nxHyper2026) == .instrumentWiFi)
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: .u3Pro2026) == .instrumentWiFi)
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: nil) == nil)
        for model in [NiuModelIdentity.nxWindPro2026, .nxHyper2026, .u3Pro2026] {
            let guidance = NiuWifiLinkMode.wifiDirectP2P.guidance(for: model, p2pCompatibility: true)
            precondition(guidance.contains("网关") && guidance.contains("不强制密码") &&
                         guidance.contains("蓝牙") && guidance.contains("192.168.1.1") &&
                         guidance.contains("TCP 11119"),
                         "\(model) P2P compatibility guidance must state gateway-first IP and no forced password/BLE")
            precondition(NiuWifiLinkMode.wifiDirectP2P.guidance(for: model, p2pCompatibility: false) ==
                         NiuWifiLinkMode.wifiDirectP2P.guidance)
            precondition(NiuWifiLinkMode.instrumentWiFi.guidance(for: model) ==
                         NiuWifiLinkMode.instrumentWiFi.guidance,
                         "legacy instrument Wi-Fi guidance must stay restored")
        }
        precondition(NiuPhoneHotspotCompatibility.setupInstruction.contains("外部 Wi-Fi") &&
                     NiuPhoneHotspotCompatibility.setupInstruction.contains("不要") &&
                     NiuPhoneHotspotCompatibility.setupInstruction.contains("NIU") &&
                     NiuPhoneHotspotCompatibility.pollNotice.contains("18 秒"))
        precondition(NiuWifiLinkMode.phoneHotspot.guidance(for: .nxPro2025) == NiuPhoneHotspotCompatibility.guidance)
        precondition(NiuWifiLinkMode.phoneHotspot.guidance(for: .fxPro2025) == NiuPhoneHotspotCompatibility.guidance)
        precondition(NiuWifiLinkMode.phoneHotspot.guidance(for: .nxWindPro2026) == NiuPhoneHotspotCompatibility.guidance)
        precondition(NiuWifiLinkMode.phoneHotspot.guidance(for: nil) == NiuPhoneHotspotCompatibility.guidance)
        precondition(NiuWifiLinkMode.instrumentWiFi.guidance(for: .fxPro2025) == NiuWifiLinkMode.instrumentWiFi.guidance)
        precondition(NiuWifiLinkMode.joinedNetwork.guidance(for: nil) == NiuWifiLinkMode.joinedNetwork.guidance)
        precondition(suggest("FX 顶配版 活力橙", "800×480", wifi).preset == .fxPro2025)
        precondition(suggest("FX Pro 2025", "800×480", wifi).preset == .fxPro2025)
        precondition(suggest("FX Pro 2025", "800×480", wifi).preferredMode == .instrumentWiFi)
        precondition(suggest("FX Pro 2025", "800×480", shared).preferredMode == .instrumentWiFi)
        precondition(suggest("FX Pro 2026", "800×480", wifi).preset == nil)
        precondition(suggest("FX 顶配版", "800×336", wifi).preset == .fxPro2025)
        precondition(suggest("FX 顶配版", "800×480", direct).preset == nil)
        precondition(suggest("NXT Hyper", nil, wifi).preset == .nxtHyper260)
        precondition(suggest("NXT Hyper 2027", nil, wifi).preset == nil)
        precondition(suggest("NXT 2025 大师版", "800×336", wifi).preset == .nxtMaster2025)
        for name in ["FXT Ultra 2025", "小牛 FXT 2025款 Ultra", "FXT-Ultra"] {
            let result = suggest(name, "800×336", wifi)
            precondition(result.preset == .fxtUltra2025 && result.preferredMode == .instrumentWiFi)
        }
        precondition(suggest("FXT Ultra 2025", "800×480", wifi).preset == nil)
        precondition(suggest("FXT Ultra 2026", "800×336", wifi).preset == nil)
        let ultra = suggest("NXT Ultra", "800×336", wifi)
        precondition(ultra.preset == .nxtMaster2025 && ultra.preferredMode == .instrumentWiFi &&
                     ultra.preview?.contains("800×336 · 60 FPS · 6 Mbps") == true)
        let u3 = suggest("U3 Pro 2026", "480×192", wifi)
        precondition(u3.preset == .u3All2026 && u3.preferredMode == .instrumentWiFi &&
                     u3.title == CWL("仪表 Wi-Fi") &&
                     u3.preview?.contains("480×192 · 60 FPS · 6 Mbps") == true)
        precondition(suggest("U3 Pro 2026", "600×320", wifi).preset == nil)
        for flags in [direct, shared] {
            let advice = suggest("U3 Pro 2026", "480×192", flags)
            precondition(advice.preset == .u3All2026 && advice.preferredMode == .instrumentWiFi)
            precondition(advice.title == CWL("仪表 Wi-Fi"))
        }
        precondition(suggest("NX Pro", "800×480", wifi).preset == nil)
        precondition(suggest("NXT Hyper", nil, [:]).preset == nil)
        precondition(suggest("U MAX", nil, ["bluetooth_navigation": true]).title == CWL("不支持"))
        precondition(suggest("U MAX", nil, ["bluetooth_pic_navigation": true]).title == CWL("蓝牙图片投屏"))
    }

    private static func resolutionPersistence(_ defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        defaults.set(800, forKey: "niuVideo.width")
        precondition(NiuResolution.load(defaults: defaults) == .w800)
        defaults.removeObject(forKey: "niuVideo.height")
        defaults.set(720, forKey: "niuVideo.width")
        precondition(NiuResolution.load(defaults: defaults) == .w720)
        defaults.set(640, forKey: "niuVideo.width")
        precondition(NiuResolution.load(defaults: defaults) == .w640)
        for malformed in [1234, 801, 100, 0, 5000] {
            defaults.set(malformed, forKey: "niuVideo.width")
            defaults.removeObject(forKey: "niuVideo.height")
            precondition(NiuResolution.load(defaults: defaults) == .w800, "legacy width \(malformed) must fall back")
        }

        let custom = NiuResolution(width: 1024, height: 600)
        custom.save(defaults: defaults)
        precondition(NiuResolution.load(defaults: defaults) == custom)
        NiuResolution.w480.save(defaults: defaults)
        precondition(NiuResolution.load(defaults: defaults) == .w480)
        NiuResolution.w192.save(defaults: defaults)
        precondition(NiuResolution.load(defaults: defaults) == .w192, "480×192 must persist")
        precondition(NiuPreset.u3All2026.resolution == .w192)
        NiuResolution.w336.save(defaults: defaults)
        precondition(NiuResolution.load(defaults: defaults) == .w336, "800×336 must persist")
        NiuResolution.w260.save(defaults: defaults)
        precondition(NiuResolution.load(defaults: defaults) == .w260, "800×260 must persist")

        // Height without a width is malformed and must not resurrect a half-written selection.
        defaults.removeObject(forKey: "niuVideo.width")
        defaults.set(600, forKey: "niuVideo.height")
        precondition(NiuResolution.load(defaults: defaults) == .w800)

        // A valid width plus an invalid stored height also falls back.
        defaults.set(1024, forKey: "niuVideo.width")
        defaults.set(601, forKey: "niuVideo.height")
        precondition(NiuResolution.load(defaults: defaults) == .w800)
        defaults.set(3000, forKey: "niuVideo.width")
        defaults.set(2000, forKey: "niuVideo.height")
        precondition(NiuResolution.load(defaults: defaults) == .w800)
        defaults.set(240, forKey: "niuVideo.width")
        defaults.set(724, forKey: "niuVideo.height")
        precondition(NiuResolution.load(defaults: defaults) == NiuResolution(width: 240, height: 724))
        // Wide and tall custom sizes must both survive a reload.
        let wide = NiuResolution(width: 724, height: 240)
        wide.save(defaults: defaults)
        precondition(NiuResolution.load(defaults: defaults) == wide)
    }

    private static func validationBounds() {
        for (width, height) in [(240, 240), (240, 720), (640, 1920), (1920, 1080), (800, 260), (800, 480), (800, 336), (1024, 600), (480, 272), (480, 192), (568, 320), (360, 360), (320, 240)] {
            precondition(NiuResolution.valid(width: width, height: height), "\(width)×\(height) should be valid")
            precondition(NiuResolution.validationMessage(width: width, height: height) == nil)
        }
        let invalid = [
            (238, 240), (240, 238), (1922, 240), (240, 1922), (800, 481), (801, 480),
            (240, 721), (721, 240), (1920, 1082), (1082, 1920), (2000, 1000),
            (480, 190), (482, 192), (478, 192), (240, 0), (0, 240), (-240, 240), (240, -240)
        ]
        for (width, height) in invalid {
            precondition(!NiuResolution.valid(width: width, height: height), "\(width)×\(height) should be rejected")
            precondition(NiuResolution.validationMessage(width: width, height: height) != nil)
        }
        // Wide and tall dashboards are allowed; pixel, even-size and area bounds still apply.
        precondition(NiuResolution.valid(width: 240, height: 720))
        precondition(NiuResolution.valid(width: 240, height: 722))
        precondition(NiuResolution.valid(width: 722, height: 240))
        precondition(NiuResolution.valid(width: 1920, height: 240))
        precondition(NiuResolution.valid(width: 240, height: 1920))
        // Area boundary: 1920×1080 passes, one more row does not.
        precondition(NiuResolution.valid(width: 1920, height: 1080))
        precondition(!NiuResolution.valid(width: 1920, height: 1082))
    }

    private static func encoderProfileBounds() {
        // 800×480：27 FPS 正好用满 3.0 的每秒预算，28/30/60 FPS 进入 3.1。
        precondition(NiuEncoderProfilePolicy.choice(width: 800, height: 480, frameRate: 27) == .high30)
        precondition(NiuEncoderProfilePolicy.choice(width: 800, height: 480, frameRate: 28) == .high31)
        precondition(NiuEncoderProfilePolicy.choice(width: 800, height: 480, frameRate: 30) == .high31)
        precondition(NiuEncoderProfilePolicy.choice(width: 800, height: 480, frameRate: 60) == .high31)
        precondition(NiuEncoderProfilePolicy.choice(width: 800, height: 336, frameRate: 30) == .high30)
        precondition(NiuEncoderProfilePolicy.choice(width: 480, height: 192, frameRate: 60) == .high30)
        precondition(NiuEncoderProfilePolicy.choice(width: 1024, height: 600, frameRate: 30) == .high31)
        // 1280×720 正好是 3.1 的每帧和每秒上限；再多 1 fps 或超过 3600 MB/帧就回落 AutoLevel。
        precondition(NiuEncoderProfilePolicy.choice(width: 1280, height: 720, frameRate: 30) == .high31)
        precondition(NiuEncoderProfilePolicy.choice(width: 1280, height: 720, frameRate: 31) == .automatic)
        precondition(NiuEncoderProfilePolicy.choice(width: 1024, height: 600, frameRate: 45) == .automatic)
        precondition(NiuEncoderProfilePolicy.choice(width: 1920, height: 1080, frameRate: 30) == .automatic)
        precondition(NiuEncoderProfilePolicy.choice(width: 0, height: 480, frameRate: 30) == .automatic)
        precondition(NiuEncoderProfilePolicy.choice(width: 800, height: 480, frameRate: 0) == .automatic)
    }

    private static func sourceCanvas() {
        for resolution in [NiuResolution.w336, .w800, .w720, .w640, .w1024] {
            let canvas = resolution.sourceCanvas
            precondition(canvas.width == resolution.width && canvas.height == resolution.height, "\(resolution.title) needs no upscale")
        }
        let scaled: [(NiuResolution, Int, Int)] = [
            (.w260, 1600, 520),
            (.w192, 960, 384),
            (.w480, 960, 544),
            (.w360, 360, 360),
            (.w320, 640, 480),
            (NiuResolution(width: 240, height: 240), 480, 480)
        ]
        for (resolution, width, height) in scaled {
            let canvas = resolution.sourceCanvas
            precondition(canvas.width == width && canvas.height == height, "\(resolution.title) source must be \(width)×\(height)")
            precondition(canvas.width >= DisplayViewArea.minimumSide)
            precondition(canvas.height >= DisplayViewArea.minimumSide)
            precondition(canvas.width % 2 == 0 && canvas.height % 2 == 0)
        }
        precondition(NiuResolution(width: 0, height: 0).sourceCanvas == (0, 0))
    }

    /// Fixture times are in milliseconds; feed converts them to TimeInterval seconds before update.
    private static func niuAutoStopPolicy() {
        let wifi: Set<NiuAutoStopLink> = [.wifi]
        let ble: Set<NiuAutoStopLink> = [.ble]
        let both: Set<NiuAutoStopLink> = [.wifi, .ble]
        let none: Set<NiuAutoStopLink> = []
        func feed(_ p: inout NiuAutoStopPolicy, now: TimeInterval, enabled: Bool = true,
                  session: String? = "s1", primary: NiuAutoStopLink? = .wifi,
                  active: Bool = true, primaryConnected: Bool = true,
                  connected: Set<NiuAutoStopLink>? = nil) -> Bool {
            p.update(enabled: enabled, session: session, primary: primary, sessionActive: active,
                     primaryConnected: primaryConnected, connected: connected ?? wifi, now: now / 1000.0)
        }

        // Off is inert even after long complete loss.
        var p = NiuAutoStopPolicy(grace: 3)
        precondition(!feed(&p, now: 0, enabled: false, primaryConnected: true))
        precondition(!feed(&p, now: 10_000, enabled: false, primaryConnected: false, connected: none))

        // No established primary link never arms.
        p = NiuAutoStopPolicy(grace: 3)
        precondition(!feed(&p, now: 0, primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 10_000, primaryConnected: false, connected: none))

        // Wi-Fi only does not wait for a never-connected auxiliary BLE.
        p = NiuAutoStopPolicy(grace: 3)
        precondition(!feed(&p, now: 0))
        precondition(!feed(&p, now: 1_000, primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 3_999, primaryConnected: false, connected: none))
        precondition(feed(&p, now: 4_000, primaryConnected: false, connected: none))
        precondition(p.confirmAndFire(currentSession: "s1", currentEnabled: true))
        precondition(!p.confirmAndFire(currentSession: "s1", currentEnabled: true))

        // BLE-only ignores Wi-Fi and requires BLE loss.
        p = NiuAutoStopPolicy(grace: 3)
        precondition(!feed(&p, now: 0, primary: .ble, primaryConnected: true, connected: ble))
        precondition(!feed(&p, now: 1_000, primary: .ble, primaryConnected: true, connected: both))
        precondition(!feed(&p, now: 3_000, primary: .ble, primaryConnected: false, connected: wifi))
        precondition(!feed(&p, now: 5_999, primary: .ble, primaryConnected: false, connected: wifi))
        precondition(feed(&p, now: 6_000, primary: .ble, primaryConnected: false, connected: wifi))

        // Dual links wait for both, Wi-Fi first then BLE.
        p = NiuAutoStopPolicy(grace: 3)
        precondition(!feed(&p, now: 0, connected: both))
        precondition(!feed(&p, now: 500, primaryConnected: false, connected: ble))
        precondition(!feed(&p, now: 5_000, primaryConnected: false, connected: ble))
        precondition(!feed(&p, now: 5_000, primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 7_999, primaryConnected: false, connected: none))
        precondition(feed(&p, now: 8_000, primaryConnected: false, connected: none))

        // Dual links wait for both, BLE first then Wi-Fi.
        p = NiuAutoStopPolicy(grace: 3)
        precondition(!feed(&p, now: 0, connected: both))
        precondition(!feed(&p, now: 500, primaryConnected: true, connected: wifi))
        precondition(!feed(&p, now: 5_000, primaryConnected: true, connected: wifi))
        precondition(!feed(&p, now: 5_000, primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 7_999, primaryConnected: false, connected: none))
        precondition(feed(&p, now: 8_000, primaryConnected: false, connected: none))

        // Late auxiliary BLE join becomes required.
        p = NiuAutoStopPolicy(grace: 3)
        precondition(!feed(&p, now: 0, connected: wifi))
        precondition(!feed(&p, now: 1_000, connected: both))
        precondition(!feed(&p, now: 2_000, primaryConnected: false, connected: ble))
        precondition(!feed(&p, now: 4_000, primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 6_999, primaryConnected: false, connected: none))
        precondition(feed(&p, now: 7_000, primaryConnected: false, connected: none))

        // Reconnect within grace cancels pending work; next loss gets a fresh grace.
        p = NiuAutoStopPolicy(grace: 3)
        precondition(!feed(&p, now: 0, connected: both))
        precondition(!feed(&p, now: 1_000, primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 3_000, primaryConnected: true, connected: wifi))
        precondition(!feed(&p, now: 3_500, primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 6_499, primaryConnected: false, connected: none))
        precondition(feed(&p, now: 6_500, primaryConnected: false, connected: none))

        // Session change cancels the stale timer and requires a new established primary.
        p = NiuAutoStopPolicy(grace: 3)
        precondition(!feed(&p, now: 0, session: "old"))
        precondition(!feed(&p, now: 1_000, session: "old", primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 4_000, session: "new", primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 10_000, session: "new", primaryConnected: false, connected: none))

        // Stale confirmations from another session or disabled setting are rejected.
        p = NiuAutoStopPolicy(grace: 3)
        precondition(!feed(&p, now: 0, session: "s1"))
        precondition(!feed(&p, now: 1_000, session: "s1", primaryConnected: false, connected: none))
        precondition(feed(&p, now: 4_000, session: "s1", primaryConnected: false, connected: none))
        precondition(!p.confirmAndFire(currentSession: "s2", currentEnabled: true))
        precondition(!p.confirmAndFire(currentSession: "s1", currentEnabled: false))
        precondition(p.confirmAndFire(currentSession: "s1", currentEnabled: true))

        // Disabling cancels pending work; re-enabling while disconnected never fires stale work.
        p = NiuAutoStopPolicy(grace: 3)
        precondition(!feed(&p, now: 0))
        precondition(!feed(&p, now: 1_000, primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 2_000, enabled: false, primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 3_000, primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 10_000, primaryConnected: false, connected: none))

        // Other-output session change cannot consume or confirm the NIU session.
        p = NiuAutoStopPolicy(grace: 3)
        precondition(!feed(&p, now: 0, session: "niu-output"))
        precondition(!feed(&p, now: 500, session: "niu-output", primaryConnected: false, connected: none))
        precondition(!feed(&p, now: 4_000, session: "other-output", connected: wifi))
        precondition(!p.confirmAndFire(currentSession: "niu-output", currentEnabled: true))
        precondition(!feed(&p, now: 10_000, session: "other-output", primaryConnected: false, connected: none))
    }

    /// Four standard presets must stay in the documented order, map to their sending size,
    /// keep a 960×384 CarPlay source for 480×192, and persist the selected mode.
    private static func presets(_ defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        precondition(NiuPreset.androidCases == [.nxtHyper336, .niuOS800x480, .niuOS480x192, .niuOS1024x600])
        precondition(NiuResolution.androidPresets == NiuPreset.androidCases.compactMap(\.resolution))
        precondition(NiuPreset.standardSizeRows == [.nxtHyper260] + NiuPreset.androidCases)
        precondition(NiuPreset.standardSizeRow(for: .w260) == .nxtHyper260)
        precondition(NiuPreset.standardSizeRow(for: NiuResolution(width: 640, height: 260)) == nil)
        for size in NiuPreset.standardSizeRows {
            precondition(NiuPreset.standardSizeRow(for: size.resolution!) == size)
            precondition(!size.detail.contains("实车") && !size.detail.contains("验证"))
        }
        let expected: [(NiuPreset, NiuResolution, Int, Int)] = [
            (.nxtHyper336, .w336, 800, 336),
            (.niuOS800x480, .w800, 800, 480),
            (.niuOS480x192, .w192, 960, 384),
            (.niuOS1024x600, .w1024, 1024, 600)
        ]
        for (preset, resolution, width, height) in expected {
            precondition(preset.isAndroidOfficial)
            precondition(preset.resolution == resolution, "\(preset) resolution mismatch")
            let canvas = resolution.sourceCanvas
            precondition(canvas.width == width && canvas.height == height, "\(preset) source canvas must be \(width)×\(height)")
            NiuPresetStore.save(preset, defaults: defaults)
            precondition(NiuPresetStore.load(defaults: defaults, resolution: .w800) == preset,
                         "\(preset) must survive reload")
            precondition(NiuPresetStore.load(defaults: defaults, resolution: .w192) == preset,
                         "\(preset) must not depend on the stored size after reload")
        }
        precondition(NiuPreset.custom.resolution == nil)
        precondition(NiuPreset.custom.viewAreaVariant(resolution: .w800) == Optional("800x480"))

        // 小牛 iOS 车型预设：800×260 是全新安装默认值但不是 Android 官方尺寸；
        // 800×336 仍保留为旧备选，已保存的尺寸/预设不能被新默认值覆盖。
        precondition(NiuPreset.niuModelCases.count == 8)
        precondition(!NiuPreset.nxtHyper260.isAndroidOfficial)
        precondition(NiuPreset.nxtHyper260.resolution == .w260)
        precondition(NiuPreset.nxtHyper260.rawValue == "ios.800x260")
        let niuCanvas = NiuResolution.w260.sourceCanvas
        precondition(niuCanvas == (1600, 520), "800×260 must use a 1600×520 CarPlay canvas")
        NiuPresetStore.save(.nxtHyper260, defaults: defaults)
        precondition(NiuPresetStore.load(defaults: defaults, resolution: .w336) == .nxtHyper260,
                     "iOS NXT Hyper preset must survive reload")
        precondition(defaults.string(forKey: NiuPresetStore.key) == NiuPreset.nxtHyper260.rawValue)
        NiuResolution.w336.save(defaults: defaults)
        NiuPresetStore.save(.nxtHyper336, defaults: defaults)
        precondition(NiuResolution.load(defaults: defaults) == .w336,
                     "existing 800×336 preference must survive")
        precondition(NiuPresetStore.load(defaults: defaults, resolution: .w336) == .nxtHyper336,
                     "existing 800×336 preset must survive")

        // Old 2025 experiment key migrates to custom 800×480 with timestamp format.
        defaults.set(NiuPresetStore.timestampExperimentalValue, forKey: NiuPresetStore.key)
        let experimental = NiuPresetStore.loadResult(defaults: defaults, resolution: .w800)
        precondition(experimental.preset == .custom && experimental.migratedFromTimestampExperimental)
        precondition(!experimental.migratedFromLegacyNX)
        precondition(defaults.string(forKey: NiuPresetStore.key) == NiuPreset.custom.rawValue)

        // Old `legacy.nx` and old sizeless mode keys migrate to custom without changing the size.
        defaults.set(NiuPresetStore.legacyValue, forKey: NiuPresetStore.key)
        let legacyValue = NiuPresetStore.loadResult(defaults: defaults, resolution: .w800)
        precondition(legacyValue.preset == .custom && legacyValue.migratedFromLegacyNX)
        precondition(!legacyValue.migratedFromTimestampExperimental)
        precondition(defaults.string(forKey: NiuPresetStore.key) == NiuPreset.custom.rawValue)

        // Old installs without a mode key: 800×480/720×432/640×384 were NX; other sizes were custom.
        defaults.removeObject(forKey: NiuPresetStore.key)
        let inferredLegacy = NiuPresetStore.loadResult(defaults: defaults, resolution: .w800)
        precondition(inferredLegacy.preset == .custom && inferredLegacy.migratedFromLegacyNX)
        defaults.removeObject(forKey: NiuPresetStore.key)
        let inferredOther = NiuPresetStore.loadResult(defaults: defaults, resolution: .w1024)
        precondition(inferredOther.preset == .custom && !inferredOther.migratedFromLegacyNX)
        defaults.removeObject(forKey: NiuPresetStore.key)
        precondition(NiuPresetStore.load(defaults: defaults, resolution: .w720) == .custom)
    }

    /// Fresh installs and explicit taps on the four Android sizes plus the iOS NXT Hyper preset
    /// apply 60 FPS / fixed 6 Mbps. Custom sizes keep the saved choices.
    private static func presetDefaults() {
        precondition(NiuPreset.androidCases.count == 4)
        for preset in NiuPreset.androidCases + [.nxtHyper260, .nxHyper2026] {
            precondition(preset.standardVideoDefaults == NiuPresetVideoDefaults(frameRate: 60, bitrateMbps: 6),
                         "\(preset) must default to 60 FPS / 6 Mbps")
        }
        for size in NiuPreset.standardSizeRows {
            precondition(NiuPreset.fxPro2025.videoDefaults(selecting: size) == NiuPresetVideoDefaults(frameRate: 60, bitrateMbps: 6))
            precondition(NiuPreset.nxPro2025.videoDefaults(selecting: size) == nil,
                         "NX Pro size row tap keeps fork 30 FPS / 2 Mbps defaults")
        }
        precondition(NiuPreset.nxPro2025.videoDefaults(selecting: .custom) == nil)
        precondition(NiuPreset.fxPro2025.videoDefaults(selecting: .fxPro2025) == nil)
        precondition(NiuPreset.fxPro2025.videoDefaults(selecting: .custom) == nil)
        precondition(NiuPreset.nxPro2025.videoDefaults(selecting: .nxPro2025) == nil)
        precondition(NiuPreset.custom.standardVideoDefaults == nil)
        precondition(NiuPreset.u3All2026.standardVideoDefaults == nil)
        precondition(NiuPreset.nxPro2025.standardVideoDefaults == nil &&
                     NiuPreset.fxPro2025.standardVideoDefaults == nil)
    }

    /// Keyframe, fragment format, checksum and SPS declaration are independent settings with defaults.
    private static func independentSettings(_ defaults: UserDefaults) {
        precondition(NiuKeyframeInterval.allCases.map(\.rawValue) == [1, 2, 3, 5])
        precondition(NiuKeyframeInterval.second1.rawValue == 1, "all presets default to a 1 s keyframe")
        precondition(NiuKeyframeInterval.second2.rawValue == 2)
        precondition(NiuKeyframeInterval.second3.rawValue == 3)
        precondition(NiuKeyframeInterval.second5.rawValue == 5)
        precondition(NiuFragmentFormat.allCases.map(\.rawValue) == [0, 1, 2])
        precondition(NiuFragmentFormat.countdown.rawValue == 0, "countdown raw value stays stable")
        precondition(NiuFragmentFormat.timestampOffset.rawValue == 1)
        precondition(NiuFragmentFormat.timestampCountdown.rawValue == 2)
        precondition(NiuFragmentFormat.countdown != .timestampOffset)
        precondition(NiuFragmentFormat.countdown.supportsChecksumOption)
        precondition(!NiuFragmentFormat.timestampOffset.supportsChecksumOption)
        precondition(!NiuFragmentFormat.timestampCountdown.supportsChecksumOption)
        precondition(NiuFragmentFormat.timestampCountdown.usesFixedChecksum)
        precondition(NiuFragmentFormat.countdown.checksumSummary(.crc16) == NiuFragmentChecksum.crc16.title)
        precondition(NiuFragmentFormat.timestampOffset.checksumSummary(.crc16) == CWL("不适用"))
        precondition(NiuFragmentFormat.timestampCountdown.checksumSummary(.zero) == CWL("CRC16（固定）"))
        // 新安装/缺失键默认时间戳＋倒计数；非法值回到默认，显式保存的倒计数保持不变。
        defaults.removeObject(forKey: NiuFragmentFormatStore.key)
        precondition(NiuFragmentFormatStore.load(defaults: defaults) == .timestampCountdown)
        defaults.set(99, forKey: NiuFragmentFormatStore.key)
        precondition(NiuFragmentFormatStore.load(defaults: defaults) == .timestampCountdown)
        NiuFragmentFormatStore.save(.countdown, defaults: defaults)
        precondition(NiuFragmentFormatStore.load(defaults: defaults) == .countdown)
        NiuFragmentFormatStore.save(.timestampOffset, defaults: defaults)
        precondition(NiuFragmentFormatStore.load(defaults: defaults) == .timestampOffset)
        NiuFragmentFormatStore.save(.timestampCountdown, defaults: defaults)
        precondition(NiuFragmentFormatStore.load(defaults: defaults) == .timestampCountdown)
        precondition(NiuFragmentChecksum.allCases.map(\.rawValue) == [1, 0])
        precondition(NiuFragmentChecksum.crc16.rawValue == 1, "CRC16 is the default checksum")
        precondition(NiuSPSLevel.allCases.map(\.rawValue) == [0, 22, 30, 31, 32, 40, 42])
        precondition(NiuSPSLevel.auto.levelIDC == nil)
        precondition(NiuSPSLevel.level22.levelIDC == 22)
        precondition(NiuSPSLevel.level31.levelIDC == 31)
        precondition(NiuSPSLevel.level42.levelIDC == 42)
        // Legacy NX migration variants: ≤27 FPS declared 2.2, faster declared 3.0.
        precondition(NiuSPSLevel.legacyInitialLevel(width: 800, height: 480, frameRate: 20) == .level22)
        precondition(NiuSPSLevel.legacyInitialLevel(width: 800, height: 480, frameRate: 60) == .level30)
        precondition(NiuSPSLevel.legacyInitialLevel(width: 640, height: 384, frameRate: 30) == .level22)
        precondition(NiuSPSLevel.legacyInitialLevel(width: 0, height: 0, frameRate: 60) == .auto)
    }

    /// 车型列表顺序和 iOS 连接方式。
    private static func modelPresets(_ defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        precondition(NiuPreset.niuModelCases == [.nxtHyper260, .nxHyper2026, .niuOS800x480, .u3All2026,
                                                  .nxPro2025, .fxPro2025, .nxtMaster2025, .fxtUltra2025])
        precondition(NiuPreset.niuModelCases.prefix(4).allSatisfy { $0.defaultLinkMode == .instrumentWiFi })
        precondition(NiuPreset.niuModelCases.suffix(4).allSatisfy { $0.defaultLinkMode == .instrumentWiFi })
        let fx = NiuPreset.fxPro2025
        precondition(fx.modelIdentity == .fxPro2025 && NiuModelIdentity.fxPro2025.preset == fx)
        precondition(fx.modelTransportDefaults?.periodicHeartbeat == false &&
                     fx.modelTransportDefaults?.heartbeatIntervalSeconds == 3 &&
                     fx.modelTransportDefaults?.heartbeatTimeoutSeconds == 15)
        precondition(fx.resolution == .w336 && fx.modelTransportDefaults?.frameRate == 60 &&
                     fx.modelTransportDefaults?.bitrateMbps == 6)
        precondition(fx.modelTransportDefaults?.sourceFrameRate == 60 &&
                     fx.modelTransportDefaults?.responseLogging == false)
        precondition(NiuPreset.androidCases.count == 4, "official sizes must stay four and separate")
        let nx25 = NiuPreset.nxPro2025
        precondition(nx25.resolution == .w336 && !nx25.isAndroidOfficial)
        precondition(nx25.modelIdentity == .nxPro2025 && NiuModelIdentity.nxPro2025.preset == nx25)
        precondition(!NiuModelIdentity.nxPro2025.requiresDirectP2P && nx25.standardVideoDefaults == nil)
        precondition(NiuModelIdentity.nxPro2025.usesPhoneHotspotCompatibility)
        for dashboard in [NiuModelIdentity.nxPro2025, .fxPro2025, .nxtMaster2025] {
            precondition(dashboard.dashboardBLEPreference(observed: nil) == 21)
            precondition(dashboard.dashboardBLEPreference(observed: 20) == 20)
            precondition(dashboard.dashboardBLEPreference(observed: 21) == 21)
        }
        precondition(NiuModelIdentity.fxtUltra2025.dashboardBLEPreference(observed: nil) == nil)
        precondition(NiuModelIdentity.nxHyper2026.dashboardBLEPreference(observed: nil) == nil)
        precondition(NiuModelIdentity.fxPro2025.usesPhoneHotspotCompatibility)
        precondition(!NiuModelIdentity.nxWindPro2026.usesPhoneHotspotCompatibility,
                     "v15 NX Pro uses upstream verified compatibility Wi-Fi like FX Pro")
        precondition(nx25.title.contains("800×336") && nx25.detail.contains("60 FPS") &&
                     nx25.detail.contains("6 Mbps") && nx25.detail.contains("兼容 Wi-Fi"))
        precondition(nx25.modelTransportDefaults == NiuPreset.shared2025ModelTransportDefaults)
        precondition(nx25.modelTransportDefaults == fx.modelTransportDefaults)
        precondition(nx25.modelTransportDefaults == NiuModelTransportDefaults(
            frameRate: 60, sourceFrameRate: 60, bitrateMbps: 6, keyframeIntervalSeconds: 1,
            format: .timestampCountdown, strictStart: true, periodicHeartbeat: false,
            heartbeatIntervalSeconds: 3, heartbeatTimeoutSeconds: 15, responseLogging: false))
        precondition(fx.modelTransportDefaults == NiuPreset.shared2025ModelTransportDefaults)
        precondition(NiuPreset.shared2025ModelTransportDefaults.frameRate == 60 &&
                     NiuPreset.shared2025ModelTransportDefaults.sourceFrameRate == 60 &&
                     NiuPreset.shared2025ModelTransportDefaults.bitrateMbps == 6)
        let nxWind = NiuPreset.niuOS800x480
        precondition(nxWind.modelIdentity == .nxWindPro2026 && NiuModelIdentity.nxWindPro2026.preset == nxWind)
        precondition(NiuModelIdentity.nxWindPro2026.supportsP2PCompatibility)
        precondition(NiuModelIdentity.nxWindPro2026.requiresDirectP2P,
                     "legacy NX direct P2P strategy and BLE preflight stay available when manually selected")
        precondition(nxWind.modelTransportDefaults == nil)
        precondition(NiuModelIdentity.nxWindPro2026.modelTransportDefaults?.keyframeIntervalSeconds == 1)
        precondition(NiuPreset.nxtHyper260.defaultLinkMode == .instrumentWiFi)
        precondition(NiuPreset.nxHyper2026.defaultLinkMode == .instrumentWiFi)
        precondition(nxWind.standardVideoDefaults == NiuPresetVideoDefaults(frameRate: 60, bitrateMbps: 6))
        let nxHyper = NiuPreset.nxHyper2026
        precondition(nxHyper.modelName == CWL("小牛 NX Hyper 2024 5 寸"))
        precondition(nxHyper.resolution == .w800 && !nxHyper.isAndroidOfficial && !nxHyper.isExperimentalModel)
        precondition(nxHyper.modelIdentity == .nxHyper2026 && NiuModelIdentity.nxHyper2026.preset == nxHyper)
        precondition(!NiuModelIdentity.nxHyper2026.requiresDirectP2P &&
                     NiuModelIdentity.nxHyper2026.supportsP2PCompatibility)
        precondition(nxHyper.modelTransportDefaults == NiuModelIdentity.nxHyper2026.modelTransportDefaults)
        precondition(nxHyper.standardVideoDefaults == NiuPresetVideoDefaults(frameRate: 60, bitrateMbps: 6))
        precondition(nxHyper.detail.contains("60 FPS") && nxHyper.detail.contains("6 Mbps") &&
                     nxHyper.detail.contains("未实车验证"))
        precondition(NiuPreset.isNxtHyperScope(model: nil, preset: .nxtHyper260) &&
                     NiuPreset.isNxtHyperScope(model: nil, preset: .nxtHyper336),
                     "NXT Hyper scope requires absent model identity and either NXT Hyper preset")
        precondition(!NiuPreset.isNxtHyperScope(model: .nxPro2025, preset: nx25) &&
                     !NiuPreset.isNxtHyperScope(model: .nxPro2025, preset: .nxtHyper336),
                     "NX Pro must never enter auxiliary NXT Hyper pairing")
        precondition(!NiuPreset.isNxtHyperScope(model: .nxHyper2026, preset: .nxtHyper260) &&
                     !NiuPreset.isNxtHyperScope(model: nil, preset: .nxHyper2026) &&
                     !NiuPreset.isNxtHyperScope(model: nil, preset: .custom) &&
                     !NiuPreset.isNxtHyperScope(model: .nxHyper2026, preset: .nxHyper2026),
                     "NXT Hyper scope stays distinct from NX Hyper and other layouts")
        precondition(!NiuPreset.nxtMaster2025.isAndroidOfficial)
        precondition(!NiuPreset.u3All2026.isAndroidOfficial)
        precondition(NiuPreset.nxtMaster2025.resolution == .w336)
        precondition(NiuPreset.u3All2026.resolution == .w192)
        precondition(NiuModelIdentity.u3Pro2026.preset == .u3All2026 &&
                     NiuPreset.u3All2026.modelIdentity == .u3Pro2026)
        precondition(NiuPreset.nxtMaster2025.modelName == CWL("小牛 NXT Ultra 2025 5 寸"))
        precondition(NiuPreset.u3All2026.modelName == CWL("小牛 U3 Pro 2026 4.3 寸"))
        precondition(NiuPreset.nxtMaster2025.viewAreaVariant(resolution: .w336) == "800x336")
        precondition(NiuPreset.u3All2026.viewAreaVariant(resolution: .w192) == "480x192")
        precondition(NiuPreset.nxtMaster2025.detail.contains("建议") &&
                     NiuPreset.nxtMaster2025.detail.contains("60 FPS") &&
                     NiuPreset.nxtMaster2025.detail.contains("6 Mbps"))
        precondition(NiuPreset.u3All2026.detail.contains("未实车验证") &&
                     NiuPreset.u3All2026.detail.contains("60 FPS") &&
                     NiuPreset.u3All2026.detail.contains("6 Mbps"))

        // NXT Ultra and FXT Ultra share 800×336 / source 60 / strict / heartbeat shape but sends 60 FPS / 6 Mbps.
        let ultraExpected = NiuModelTransportDefaults(frameRate: 60, sourceFrameRate: 60, bitrateMbps: 6,
                                                      keyframeIntervalSeconds: 1, format: .timestampCountdown,
                                                      strictStart: true, periodicHeartbeat: false,
                                                      heartbeatIntervalSeconds: 3, heartbeatTimeoutSeconds: 10,
                                                      responseLogging: false)
        precondition(NiuPreset.nxtMaster2025.modelTransportDefaults == ultraExpected)
        let fxt = NiuPreset.fxtUltra2025
        precondition(fxt.resolution == .w336 && fxt.modelTransportDefaults == ultraExpected)
        precondition(fxt.modelIdentity == .fxtUltra2025 && fxt.modelIdentity?.preset == fxt)
        precondition(fxt.modelIdentity?.modelTransportDefaults == ultraExpected)
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: .fxtUltra2025) == .instrumentWiFi)
        precondition(NiuCustomPresetModelMapping.modelIdentity(for: "fxtUltra") == .fxtUltra2025)
        precondition(NiuCustomPresetModelMapping.modelKey(for: nil, preset: fxt) == "fxtUltra")
        precondition(NiuPreset.nxtMaster2025.isExperimentalModel &&
                     NiuPreset.nxtMaster2025.standardVideoDefaults == nil)
        precondition(!NiuModelIdentity.nxPro2025.supportsP2PCompatibility &&
                     !NiuModelIdentity.fxPro2025.supportsP2PCompatibility)

        // U3 Pro 480×192 adopts the 1.5.44 non-resolution defaults and compatibility identity.
        let u3Expected = NiuModelTransportDefaults(frameRate: 60, sourceFrameRate: 60, bitrateMbps: 6,
                                                   keyframeIntervalSeconds: 2, format: .countdown,
                                                   strictStart: false, periodicHeartbeat: false,
                                                   heartbeatIntervalSeconds: 3, heartbeatTimeoutSeconds: 0,
                                                   responseLogging: false)
        precondition(NiuPreset.u3All2026.isExperimentalModel)
        precondition(NiuPreset.u3All2026.modelTransportDefaults == u3Expected)
        precondition(NiuModelIdentity.u3Pro2026.modelTransportDefaults == u3Expected)
        precondition(!NiuModelIdentity.u3Pro2026.supportsP2PCompatibility)
        precondition(NiuModelIdentity.u3Pro2026.usesCompatibilityVideoDefaults)
        precondition(!NiuP2PCompatibility.defaultEnabled(model: .u3Pro2026, preset: .u3All2026))
        precondition(!NiuP2PCompatibility.defaultEnabled(model: nil, preset: .u3All2026))
        precondition(NiuPreset.u3All2026.standardVideoDefaults == nil)
        precondition(NiuPreset.niuOS800x480.modelTransportDefaults == nil)
        for preset in [NiuPreset.nxtHyper260, .nxtHyper336, .niuOS480x192,
                       .niuOS1024x600, .custom] {
            precondition(!preset.isExperimentalModel)
            precondition(preset.modelTransportDefaults == nil)
        }
        let legacy = NiuPreset.legacyTransportDefaults
        precondition(!legacy.strictStart)
        precondition(!legacy.periodicHeartbeat)
        precondition(legacy.heartbeatIntervalSeconds == 3)
        precondition(legacy.heartbeatTimeoutSeconds == 0)
        precondition(!legacy.responseLogging)
        precondition(legacy.format == .countdown)
        precondition(legacy.frameRate == 60 && legacy.bitrateMbps == 6)

        // New presets use stable raw values and survive a reload like the existing models.
        for preset in [NiuPreset.nxtMaster2025, .fxtUltra2025, .u3All2026, .nxHyper2026] {
            NiuPresetStore.save(preset, defaults: defaults)
            precondition(NiuPresetStore.load(defaults: defaults, resolution: .w800) == preset,
                         "\(preset) must survive reload")
        }
        precondition(defaults.string(forKey: NiuPresetStore.key) == NiuPreset.nxHyper2026.rawValue)

        // Old U3 saves keep their stored 480×192 resolution and resolve the new model identity
        // without being misread as a generic 480×192 preset or another car.
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        NiuPresetStore.save(.u3All2026, defaults: defaults)
        defaults.set(480, forKey: "niuVideo.width")
        defaults.set(192, forKey: "niuVideo.height")
        precondition(NiuModelStore.resolve(defaults: defaults, preset: .u3All2026,
                                           linkMode: .instrumentWiFi) == .u3Pro2026)
        precondition(NiuModelStore.load(defaults: defaults) == .u3Pro2026)
        precondition(NiuPresetStore.load(defaults: defaults, resolution: .w192) == .u3All2026)
        precondition(NiuResolution.load(defaults: defaults) == .w192,
                     "old U3 480×192 must stay intact after identity resolution")
        // A later custom U3 size keeps the U3 preset/model rather than becoming another model.
        NiuPresetStore.save(.u3All2026, defaults: defaults)
        NiuResolution(width: 640, height: 360).save(defaults: defaults)
        let customU3Load = NiuPresetStore.loadResult(defaults: defaults, resolution: NiuResolution(width: 640, height: 360))
        precondition(customU3Load.preset == .u3All2026 && !customU3Load.migratedFromLegacyNX)
        precondition(NiuModelStore.load(defaults: defaults) == .u3Pro2026)
        precondition(NiuResolution.load(defaults: defaults) == NiuResolution(width: 640, height: 360))
        // An older saved custom size must still round-trip after removing the shortcut.
        let legacyU3Size = NiuResolution(width: 568, height: 320)
        NiuPresetStore.save(.u3All2026, defaults: defaults)
        legacyU3Size.save(defaults: defaults)
        let wideU3Load = NiuPresetStore.loadResult(defaults: defaults, resolution: legacyU3Size)
        precondition(wideU3Load.preset == .u3All2026 && !wideU3Load.migratedFromLegacyNX)
        precondition(NiuModelStore.load(defaults: defaults) == .u3Pro2026)
        precondition(NiuResolution.load(defaults: defaults) == legacyU3Size)

        // Saved explicit NX Pro / FX Pro identities win over stale generic 800×336 or
        // NXT Ultra presets, while the stored previous/custom size is untouched.
        let staleIdentities: [(NiuModelIdentity, NiuPreset)] = [
            (.nxPro2025, .nxtHyper336),
            (.fxPro2025, .nxtHyper336),
            (.nxPro2025, .nxtMaster2025),
            (.fxPro2025, .nxtMaster2025)
        ]
        for (model, stale) in staleIdentities {
            defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
            NiuModelStore.save(model, defaults: defaults)
            NiuPresetStore.save(stale, defaults: defaults)
            NiuResolution.w480.save(defaults: defaults)
            precondition(NiuPresetStore.load(defaults: defaults, resolution: .w480) == model.preset,
                         "\(stale) must not steal \(model) identity")
            precondition(NiuPresetStore.load(defaults: defaults, resolution: .w480) == model.preset)
            precondition(defaults.string(forKey: NiuPresetStore.key) == model.preset.rawValue)
            precondition(NiuResolution.load(defaults: defaults) == .w480,
                         "normalizing preset must not overwrite saved size")
        }
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
    }

    /// Five independent transport switches persist separately; old installs default to off.
    private static func transportSettings(_ defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        let base = NiuTransportSettings.load(defaults: defaults)
        precondition(base == NiuTransportSettings())
        precondition(!base.strictStart && !base.periodicHeartbeat)
        precondition(base.heartbeatInterval == .second3, "saved interval defaults to 3 s")
        precondition(base.heartbeatTimeout == .off)
        precondition(!base.responseLogging)
        precondition(!base.idleHeartbeatCompat, "idle compatibility heartbeat defaults off")
        precondition(base.nxDirectStartupPolicy == .compatible,
                     "NX direct startup policy defaults to compatible for new and old saves")
        precondition(base.idleHeartbeatWriteInterval == 3)
        precondition(NiuNXDirectStartupPolicy.allCases == [.compatible, .strict])
        precondition(NiuNXDirectStartupPolicy.compatible.rawValue == "compatible" &&
                     NiuNXDirectStartupPolicy.strict.rawValue == "strict")
        precondition(NiuHeartbeatInterval.allCases.map(\.rawValue) == [1, 2, 3, 5])
        precondition(NiuHeartbeatTimeout.allCases.map(\.rawValue) == [0, 10, 15, 30])

        var customized = base
        customized.strictStart = true
        customized.periodicHeartbeat = true
        customized.heartbeatInterval = .second5
        customized.heartbeatTimeout = .second30
        customized.responseLogging = true
        customized.idleHeartbeatCompat = true
        customized.nxDirectStartupPolicy = .strict
        customized.dashboard = NiuDashboardInterop(strictStart: true, heartbeatInterval: .second5, crc16: true)
        customized.save(defaults: defaults)
        precondition(NiuTransportSettings.load(defaults: defaults) == customized,
                     "all transport settings must round-trip")
        for key in NiuTransportSettings.keys {
            precondition(defaults.object(forKey: key) != nil, "\(key) must be saved")
        }
        // Invalid raw enum values fall back to safe defaults, booleans stay independent.
        defaults.set(99, forKey: NiuTransportSettings.heartbeatIntervalKey)
        defaults.set(7, forKey: NiuTransportSettings.heartbeatTimeoutKey)
        defaults.set("bad-policy", forKey: NiuTransportSettings.nxDirectStartupPolicyKey)
        let restored = NiuTransportSettings.load(defaults: defaults)
        precondition(restored.heartbeatInterval == .second3)
        precondition(restored.heartbeatTimeout == .off)
        precondition(restored.strictStart && restored.periodicHeartbeat && restored.responseLogging)
        precondition(restored.idleHeartbeatCompat)
        precondition(restored.nxDirectStartupPolicy == .compatible,
                     "invalid saved startup policy falls back to compatible")
        // Turning one switch off must not affect the others.
        var partly = customized
        partly.periodicHeartbeat = false
        partly.idleHeartbeatCompat = false
        partly.save(defaults: defaults)
        let reloaded = NiuTransportSettings.load(defaults: defaults)
        precondition(!reloaded.periodicHeartbeat && !reloaded.idleHeartbeatCompat)
        precondition(reloaded.strictStart && reloaded.responseLogging &&
                     reloaded.heartbeatInterval == .second5 && reloaded.heartbeatTimeout == .second30)
        // NX Pro legacy archive (strict on / heartbeat off / response log off)
        // migrates once to the current preset defaults.
        var legacyNXPro = NiuTransportSettings()
        legacyNXPro.strictStart = true
        legacyNXPro.idleHeartbeatCompat = true
        legacyNXPro.applyNXProDefaults()
        precondition(legacyNXPro.strictStart && !legacyNXPro.periodicHeartbeat &&
                     legacyNXPro.heartbeatInterval == .second3 &&
                     legacyNXPro.heartbeatTimeout == .second15 &&
                     legacyNXPro.responseLogging && !legacyNXPro.idleHeartbeatCompat,
                     "NX Pro v15 upstream defaults: strict on, heartbeat off, response log on")
        precondition(NiuTransportSettings.nxProV11MigrationKey == "niuVideo.nxProDefaults.v11",
                     "NX Pro v11 migration key (auto-refresh off, single variable)")
        // v12: dashboard 旧存档（心跳/回包关 + compatibility 开）必须被
        // applyNXProDefaults 一并强制，仪表 Wi-Fi adapted() 会话值才为开。
        var legacyDashboard = NiuTransportSettings()
        legacyDashboard.dashboard.compatibility = true
        legacyDashboard.applyNXProDefaults()
        let dashboardSession = legacyDashboard.adapted(for: .instrumentWiFi, model: .nxPro2025)
        precondition(!dashboardSession.periodicHeartbeat &&
                     dashboardSession.heartbeatInterval == .second3 &&
                     dashboardSession.responseLogging && dashboardSession.strictStart,
                     "NX Pro v15: dashboard strict on / heartbeat off forced for instrument Wi-Fi")
        precondition(legacyDashboard.dashboard.crc16,
                     "NX Pro v13: dashboard CRC16 forced on (0000 legacy checksum may drop video fragments)")
        precondition(NiuTransportSettings.nxProV13MigrationKey == "niuVideo.nxProDefaults.v13",
                     "NX Pro v13 migration key (dashboard CRC16)")
        precondition(NiuTransportSettings.nxProV15MigrationKey == "niuVideo.nxProDefaults.v15upstream",
                     "NX Pro v15 migration key (upstream verified set)")
        precondition(NiuTransportSettings.nxProV16MigrationKey == "niuVideo.nxProDefaults.v16stable",
                     "NX Pro v16 migration key (stable lower load)")
        precondition(NiuTransportSettings.nxProV12MigrationKey == "niuVideo.nxProDefaults.v12",
                     "NX Pro v12 migration key (dashboard heartbeat/response log)")
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
    }

    /// Third wire format: timestamp seconds + countdown, 4096-byte chunks, CRC16 always,
    /// chunk index cycling at 255 and a 2 MiB access-unit ceiling.
    private static func timestampCountdownVectors() {
        let accessUnit = hexBytes("0000000165")
        let packet = NiuPacketBuilder.timestampCountdownPackets(for: accessUnit,
                                                               timestampSeconds: 0x1234_5678)[0]
        precondition(uint16(packet, at: 2) == 21, "length field = chunk + 16")
        precondition(packet.count == 4 + 21)
        precondition(packet[0] == 0x5a && packet[1] == 0xa5)
        precondition(packet[4] == 0x03 && packet[5] == 0x05)
        precondition(packet[6] == 0, "first chunk index is zero based")
        precondition(uint32(packet, at: 7) == 0x1234_5678, "32-bit Unix seconds")
        precondition(uint32(packet, at: 11) == 5, "full access unit length")
        precondition(uint16(packet, at: 15) == 0, "last chunk has zero remaining")
        precondition(packet[17] == 0x00 && packet[21] == 0x65, "chunk payload follows the header")
        precondition(packet.last == 0x96)
        precondition(hasValidCRC(packet), "CRC16 must cover every preceding byte")

        var slicedBase = Data([0xee]); slicedBase.append(contentsOf: accessUnit)
        precondition(NiuPacketBuilder.timestampCountdownPackets(for: slicedBase[1...],
                                                                timestampSeconds: 0x1234_5678)[0] == packet,
                     "builder must honor a non-zero startIndex")
        precondition(NiuPacketBuilder.timestampCountdownPackets(for: accessUnit,
                                                                timestampSeconds: 0x1_0000_0001)[0]
                        .elementsEqual(NiuPacketBuilder.timestampCountdownPackets(
                            for: accessUnit, timestampSeconds: 1)[0]),
                     "timestamp must truncate to low 32 bits")

        let multi = NiuPacketBuilder.timestampCountdownPackets(for: Data(repeating: 0x5a, count: 4097),
                                                               timestampSeconds: 0x0102_0304)
        precondition(multi.count == 2)
        precondition(uint16(multi[0], at: 2) == 4112)
        precondition(uint16(multi[1], at: 2) == 17)
        precondition(uint32(multi[0], at: 7) == 0x0102_0304)
        precondition(uint32(multi[1], at: 7) == 0x0102_0304,
                     "all chunks of one access unit share the same timestamp")
        precondition(uint32(multi[0], at: 11) == 4097 && uint32(multi[1], at: 11) == 4097)
        precondition(multi[0][6] == 0 && multi[1][6] == 1, "chunk index increments")
        precondition(uint16(multi[0], at: 15) == 1 && uint16(multi[1], at: 15) == 0)
        precondition(multi[0][17] == 0x5a && multi[1][17] == 0x5a)
        precondition(multi[1].count == 4 + 17)
        precondition(multi.allSatisfy(hasValidCRC))
        precondition(multi.allSatisfy { $0.last == 0x96 })

        // 256 chunks: the index wraps at 255 while remaining counts down to zero.
        let wrapped = NiuPacketBuilder.timestampCountdownPackets(
            for: Data(repeating: 0x11, count: NiuPacketBuilder.maximumFragment * 255 + 1),
            timestampSeconds: 0)
        precondition(wrapped.count == 256)
        precondition(wrapped[254][6] == 254)
        precondition(wrapped[255][6] == 0, "chunk index must wrap modulo 255")
        precondition(uint16(wrapped[255], at: 15) == 0)

        // 2 MiB ceiling applies only to the new format.
        let maximum = NiuPacketBuilder.timestampCountdownPackets(
            for: Data(repeating: 0x22, count: NiuPacketBuilder.maximumAccessUnit), timestampSeconds: 0)
        precondition(maximum.count == 512)
        precondition(NiuPacketBuilder.timestampCountdownPackets(
            for: Data(repeating: 0x22, count: NiuPacketBuilder.maximumAccessUnit + 1),
            timestampSeconds: 0).isEmpty)
        precondition(NiuPacketBuilder.timestampCountdownPackets(for: Data(), timestampSeconds: 0).isEmpty)
    }

    /// Response decoder: exact ACK shape, refusal, CRC rejection, narrow 06/09 heartbeat
    /// exception, 05/09 handshake echo and unknown/malformed frames.
    private static func responseDecoding() {
        let ack = responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [0])
        precondition(NiuResponseFrameDecoder.decode(ack) == .startAcknowledged)
        precondition(NiuResponseFrameDecoder.decode(ack).isLiveResponse)
        let short = responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [])
        precondition(NiuResponseFrameDecoder.decode(short) == .malformedShape)
        precondition(NiuResponseFrameDecoder.decode(short, phoneHotspot: true) == .startAcknowledged)
        let sequenced = responseFrame(type: 6, subtype: 7, sequence: 1, payload: [0])
        precondition(NiuResponseFrameDecoder.decode(sequenced, phoneHotspot: true) == .startAcknowledged)
        precondition(NiuResponseFrameDecoder.decode(sequenced) != .startAcknowledged)
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [3]), phoneHotspot: true) == .refusal(status: 3))
        precondition(NiuKeyframeSendPolicy.plan(model: .fxPro2025, format: .timestampCountdown,
                                               mergeEnabled: false, phoneHotspot: true).mergesParameterSets)
        let statusFrame = responseFrame(type: 6, subtype: 9, sequence: 3, payload: [1])
        precondition(NiuResponseFrameDecoder.decode(statusFrame, phoneHotspot: true) == .heartbeat)
        precondition(!NiuResponseFrameDecoder.decode(statusFrame).isHeartbeat)
        let metadata = NiuResponseFrameDecoder.metadata(ack)
        precondition(metadata?.type == 0x06 && metadata?.subtype == 0x07)
        precondition(metadata?.sequence == 0 && metadata?.payloadLength == 1)
        precondition(metadata?.totalLength == 11 && metadata?.checksumValid == true)
        precondition(metadata?.status == 0)
        precondition(metadata?.summary.contains("CRC") == true)
        precondition(metadata?.summary.contains("状态 0") == true)

        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [3])) == .refusal(status: 3))
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [0, 0])) == .malformedShape,
            "ACK payload must be exactly one status byte")
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x07, sequence: 1, payload: [0])) == .ignored(type: 0x06, subtype: 0x07),
            "only sequence 0 may acknowledge the start")
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [0], checksumOverride: 0))
            == .invalidChecksum(type: 0x06, subtype: 0x07),
            "invalid CRC must never be accepted")

        // 14-byte vendor heartbeat: checksum may echo the request, still recognized as heartbeat.
        let vendorHeartbeat = responseFrame(type: 0x06, subtype: 0x09, sequence: 0,
                                            payload: [0, 0, 0, 0], checksumOverride: 0x1234)
        precondition(vendorHeartbeat.count == NiuResponseFrameDecoder.vendorHeartbeatTotalLength)
        precondition(NiuResponseFrameDecoder.decode(vendorHeartbeat) == .heartbeat)
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x09, sequence: 0, payload: [0, 0, 0, 0])) == .heartbeat)
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x09, sequence: 1,
                          payload: [0, 0, 0, 0])) == .ignored(type: 0x06, subtype: 0x09),
            "a valid-CRC 06/09 with the wrong sequence is not a heartbeat")
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x09, sequence: 0,
                          payload: [0, 0, 0, 0, 0])) == .ignored(type: 0x06, subtype: 0x09),
            "a valid-CRC 06/09 with the wrong total length is not a heartbeat")
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x09, sequence: 1,
                          payload: [0, 0, 0, 0], checksumOverride: 0)) == .invalidChecksum(type: 0x06, subtype: 0x09),
            "the heartbeat checksum exception is limited to sequence 0")
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x09, sequence: 0,
                          payload: [0, 0, 0, 0, 0], checksumOverride: 0)) == .invalidChecksum(type: 0x06, subtype: 0x09),
            "the checksum exception is limited to the 14-byte total length")

        let echo = responseFrame(type: 0x05, subtype: 0x09, sequence: 0, payload: [0x00, 0x00, 0x00, 0x01])
        precondition(NiuResponseFrameDecoder.decode(echo) == .handshakeEcho)
        precondition(NiuResponseFrameDecoder.decode(echo).isLiveResponse,
                     "a valid 05/09 echo proves liveness but is never a start ACK")
        precondition(!NiuResponseFrameDecoder.decode(echo).isStartAcknowledged)
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x05, subtype: 0x09, sequence: 0, payload: [0x00, 0x00, 0x00, 0x02]))
            == .ignored(type: 0x05, subtype: 0x09))

        let stopAck = responseFrame(type: 0x06, subtype: 0x08, sequence: 0, payload: [0])
        precondition(NiuResponseFrameDecoder.decode(stopAck) == .stopAcknowledged)
        precondition(NiuResponseFrameDecoder.decode(stopAck).isStopAcknowledged)
        precondition(!NiuResponseFrameDecoder.decode(stopAck).isStartAcknowledged)
        precondition(!NiuResponseFrameDecoder.decode(stopAck).isLiveResponse,
                     "a stop ACK must not be used as a live heartbeat")
        precondition(NiuResponseFrameDecoder.metadata(stopAck)?.status == 0)
        precondition(NiuResponseFrameDecoder.metadata(stopAck)?.type == 0x06 &&
                     NiuResponseFrameDecoder.metadata(stopAck)?.subtype == 0x08)
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x08, sequence: 0, payload: [1]))
            == .stopRefusal(status: 1))
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x08, sequence: 0, payload: [0, 0]))
            == .malformedShape, "stop ACK payload must be exactly one status byte")
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x08, sequence: 1, payload: [0]))
            == .ignored(type: 0x06, subtype: 0x08), "only sequence 0 may acknowledge stop")
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x08, sequence: 0, payload: [0], checksumOverride: 0))
            == .invalidChecksum(type: 0x06, subtype: 0x08), "invalid CRC must never confirm stop")
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x08, sequence: 0, payload: [0], tail: 0x00))
            == .malformedShape)
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x08, sequence: 0, payload: [0], lengthAdjust: 1))
            == .malformedShape)
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x09, sequence: 0, payload: [0, 0, 0, 0]))
            == .heartbeat)
        precondition(NiuResponseFrameDecoder.decode(stopAck) != .heartbeat)
        precondition(NiuResponseFrameDecoder.decode(ack) != .stopAcknowledged)
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [0], tail: 0x00))
            == .malformedShape)
        precondition(NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [0], lengthAdjust: 1))
            == .malformedShape)
        precondition(NiuResponseFrameDecoder.decode(Data([0x5a])) == .malformedShape)
        precondition(NiuResponseFrameDecoder.decode(Data()) == .malformedShape)
        precondition(NiuResponseFrameDecoder.metadata(Data()) == nil)
    }

    /// Strict start gate: 10 s monotonic deadline, refusal, invalid frames ignored, cancel.
    private static func acknowledgementGate() {
        var disabled = NiuStartAcknowledgementGate()
        disabled.begin(at: 0, enabled: false)
        precondition(disabled.outcome(at: 0) == .inactive)
        precondition(disabled.allowsVideo(at: 0), "legacy handshake must send immediately")
        disabled.record(.invalidChecksum(type: 6, subtype: 7), at: 1)
        precondition(disabled.allowsVideo(at: 1))
        disabled.record(.refusal(status: 2), at: 2)
        precondition(disabled.outcome(at: 2) == .refused(2) && !disabled.allowsVideo(at: 2))
        disabled.begin(at: 10, enabled: false)
        disabled.record(.startAcknowledged, at: 11)
        disabled.record(.refusal(status: 2), at: 12)
        precondition(disabled.allowsVideo(at: 12))
        disabled.begin(at: 20, enabled: false)
        disabled.record(.refusal(status: 2), at: 31)
        precondition(disabled.allowsVideo(at: 31))

        var gate = NiuStartAcknowledgementGate()
        gate.begin(at: 100, enabled: true)
        precondition(gate.outcome(at: 100) == .waiting)
        precondition(gate.outcome(at: 109.999) == .waiting)
        precondition(!gate.allowsVideo(at: 109.999))
        precondition(gate.outcome(at: 110) == .timedOut)
        precondition(!gate.allowsVideo(at: 110))
        for ignored in [NiuResponseFrameKind.malformedShape,
                        .invalidChecksum(type: 0x06, subtype: 0x07),
                        .ignored(type: 0x06, subtype: 0x07),
                        .heartbeat, .handshakeEcho] {
            gate.record(ignored, at: 101)
        }
        precondition(gate.outcome(at: 101) == .waiting,
                     "only a valid 06/07 status 0 may accept; echo/heartbeat never ACKs")
        gate.record(.startAcknowledged, at: 110)
        precondition(gate.outcome(at: 110) == .timedOut, "an ACK received at the deadline is too late")

        // A response just before the 10 s boundary is still accepted.
        var boundary = NiuStartAcknowledgementGate()
        boundary.begin(at: 0, enabled: true)
        boundary.record(.startAcknowledged, at: 9.999)
        precondition(boundary.outcome(at: 9.999) == .acknowledged)
        var late = NiuStartAcknowledgementGate()
        late.begin(at: 0, enabled: true)
        late.record(.startAcknowledged, at: 10)
        precondition(late.outcome(at: 10) == .timedOut, "pending only before 10 s")
        var beforeBegin = NiuStartAcknowledgementGate()
        beforeBegin.record(.startAcknowledged, at: 0)
        precondition(beforeBegin.outcome(at: 0) == .inactive)

        gate.begin(at: 200, enabled: true)
        gate.record(.refusal(status: 2), at: 200.1)
        precondition(gate.outcome(at: 200.1) == .refused(2))
        precondition(!gate.allowsVideo(at: 200.1))
        gate.record(.startAcknowledged, at: 200.2)
        precondition(gate.outcome(at: 200.2) == .refused(2), "a refusal must stay refused")

        gate.begin(at: 300, enabled: true)
        gate.record(.startAcknowledged, at: 300.1)
        precondition(gate.outcome(at: 309.9) == .acknowledged)
        precondition(gate.allowsVideo(at: 309.9))
        gate.record(.refusal(status: 5), at: 300.2)
        precondition(gate.outcome(at: 300.2) == .acknowledged, "a late refusal cannot undo an ACK")
        gate.record(.refusal(status: 5), at: 300.3, honorRepeatRefusal: true)
        gate.record(.startAcknowledged, at: 300.4, honorRepeatRefusal: true)
        precondition(gate.outcome(at: 300.4) == .refused(5))

        // A vendor heartbeat 06/09 may precede the strict start ACK on TCP; it
        // proves liveness only and must not reset/complete the start gate.
        let heartbeatBeforeAck = NiuResponseFrameDecoder.decode(
            responseFrame(type: 0x06, subtype: 0x09, sequence: 0,
                          payload: [0, 0, 0, 0], checksumOverride: 0x1234))
        precondition(heartbeatBeforeAck == .heartbeat && heartbeatBeforeAck.isLiveResponse &&
                     !heartbeatBeforeAck.isStartAcknowledged)
        let ackWire = Data([0x5a, 0xa5, 0x00, 0x07, 0x06, 0x07, 0x00, 0x00, 0x0b, 0xf5, 0x96])
        precondition(NiuResponseFrameDecoder.decode(ackWire) == .startAcknowledged)
        var heartbeatFirst = NiuStartAcknowledgementGate()
        heartbeatFirst.begin(at: 0, enabled: true)
        heartbeatFirst.record(heartbeatBeforeAck, at: 1)
        precondition(heartbeatFirst.outcome(at: 1) == .waiting && !heartbeatFirst.allowsVideo(at: 1))
        heartbeatFirst.record(NiuResponseFrameDecoder.decode(ackWire), at: 2)
        precondition(heartbeatFirst.outcome(at: 2) == .acknowledged &&
                     heartbeatFirst.allowsVideo(at: 2),
                     "strict start must still pass on the valid 06/07 ACK after 06/09 heartbeat")

        gate.cancel()
        precondition(gate.outcome(at: 301) == .cancelled, "cancel must win immediately")
        precondition(!gate.allowsVideo(at: 301))
        gate.record(.startAcknowledged, at: 301)
        precondition(gate.outcome(at: 301) == .cancelled, "late responses after cancel are ignored")

        // NX compatibility start sends first frame without waiting for 06/07,
        // but an explicit valid refusal (BLE/TCP refusal) must stop even when late.
        var compatible = NiuStartAcknowledgementGate()
        compatible.begin(at: 0, enabled: false)
        precondition(compatible.outcome(at: 0) == .inactive && compatible.allowsVideo(at: 0),
                     "compatibility mode must release first frame without waiting for 06/07")
        compatible.record(.refusal(status: 9), at: 30, deadline: .infinity)
        precondition(compatible.outcome(at: 30) == .refused(9) &&
                     !compatible.allowsVideo(at: 30),
                     "explicit refusal still blocks compatibility mode even after its startup window")

        precondition(NiuResponseFrameDecoder.acknowledgementDeadline == 10)
    }

    /// Periodic heartbeat schedule, timeout from the last valid response, reset per connection.
    private static func heartbeatState() {
        var heartbeat = NiuHeartbeatState(isEnabled: true, interval: 3, timeout: 10)
        heartbeat.restart(at: 100)
        precondition(!heartbeat.takeBeatIfDue(at: 102.999))
        precondition(heartbeat.takeBeatIfDue(at: 103))
        precondition(!heartbeat.takeBeatIfDue(at: 103.5))
        precondition(heartbeat.takeBeatIfDue(at: 106))
        precondition(!heartbeat.isTimedOut(at: 109.999), "timeout counts from connection start")
        precondition(heartbeat.isTimedOut(at: 110), "timeout must fire even without any frames")
        heartbeat.recordValidResponse(at: 115)
        precondition(!heartbeat.isTimedOut(at: 124.999))
        precondition(heartbeat.isTimedOut(at: 125))

        // A new connection resets both the beat phase and the last valid response.
        heartbeat.restart(at: 200)
        precondition(!heartbeat.isTimedOut(at: 209))
        precondition(heartbeat.isTimedOut(at: 210))
        precondition(heartbeat.takeBeatIfDue(at: 203))

        // Timeout disabled never disconnects, even when idle for a long time.
        var noTimeout = NiuHeartbeatState(isEnabled: false, interval: 3, timeout: 0)
        noTimeout.restart(at: 0)
        precondition(!noTimeout.isTimedOut(at: 1_000_000))
        precondition(!noTimeout.takeBeatIfDue(at: 100), "disabled beats are never due")

        // Timeout can be enabled independently from beats.
        var timeoutOnly = NiuHeartbeatState(isEnabled: false, interval: 3, timeout: 10)
        timeoutOnly.restart(at: 0)
        precondition(!timeoutOnly.takeBeatIfDue(at: 50))
        precondition(timeoutOnly.isTimedOut(at: 10))

        for (interval, due) in [(1, 1.0), (2, 2.0), (3, 3.0), (5, 5.0)] as [(TimeInterval, TimeInterval)] {
            var state = NiuHeartbeatState(isEnabled: true, interval: interval, timeout: 0)
            state.restart(at: 0)
            precondition(!state.takeBeatIfDue(at: due - 0.001))
            precondition(state.takeBeatIfDue(at: due), "\(Int(interval)) s heartbeat must be due")
        }

        // Compatibility idle policy requires the periodic heartbeat master switch:
        // strict write idle >3s beat, strict read idle >10s timeout, no override when master off.
        precondition(!NiuTransportSettings().idleHeartbeatCompat)
        precondition(!NiuHeartbeatState().idleHeartbeatCompat)
        var masterOff = NiuHeartbeatState(isEnabled: false, interval: 3, timeout: 15,
                                          idleHeartbeatCompat: true)
        masterOff.restart(at: 100)
        precondition(!masterOff.takeBeatIfDue(at: 1_000_000), "master off must not send heartbeats")
        precondition(!masterOff.isTimedOut(at: 114.999), "master off keeps original 15s timeout")
        precondition(masterOff.isTimedOut(at: 115), "master off does not override original timeout")
        var masterOffNoTimeout = NiuHeartbeatState(isEnabled: false, interval: 3, timeout: 0,
                                                   idleHeartbeatCompat: true)
        masterOffNoTimeout.restart(at: 100)
        precondition(!masterOffNoTimeout.isTimedOut(at: 1_000_000),
                     "master off with timeout off must not adopt 10s override")
        var idle = NiuHeartbeatState(isEnabled: true, interval: 5, timeout: 30,
                                     idleHeartbeatCompat: true)
        idle.restart(at: 100)
        precondition(!idle.takeBeatIfDue(at: 103), "strict >3s: exactly 3s is not due")
        precondition(idle.takeBeatIfDue(at: 103.001), "write idle beyond 3s sends a beat")
        precondition(idle.takeBeatIfDue(at: 103.5),
                     "without a successful write the beat stays due")
        idle.recordSuccessfulWrite(at: 103.2)
        precondition(!idle.takeBeatIfDue(at: 106.2), "strict >3s after successful write")
        precondition(idle.takeBeatIfDue(at: 106.201))
        idle.recordSuccessfulWrite(at: 106.2)
        precondition(!idle.takeBeatIfDue(at: 109.2))
        precondition(idle.takeBeatIfDue(at: 109.201))
        // Invalid frames do not count as valid responses; writes do not refresh read timeout.
        precondition(!NiuResponseFrameKind.malformedShape.isLiveResponse)
        precondition(!NiuResponseFrameKind.invalidChecksum(type: 0x06, subtype: 0x07).isLiveResponse)
        precondition(!NiuResponseFrameKind.ignored(type: 0x06, subtype: 0x09).isLiveResponse)
        precondition(!NiuResponseFrameKind.refusal(status: 3).isLiveResponse)
        precondition(NiuResponseFrameKind.startAcknowledged.isLiveResponse)
        precondition(NiuResponseFrameKind.heartbeat.isLiveResponse)
        precondition(NiuResponseFrameKind.handshakeEcho.isLiveResponse)
        precondition(!idle.isTimedOut(at: 110), "strict >10s: exactly 10s is not timed out")
        precondition(idle.isTimedOut(at: 110.001), "idle read timeout beyond 10s")
        idle.recordSuccessfulWrite(at: 115)
        precondition(idle.isTimedOut(at: 115.001), "own writes must not refresh read timeout")
        idle.recordValidResponse(at: 115)
        precondition(!idle.isTimedOut(at: 125), "valid response refreshes strict 10s timeout")
        precondition(idle.isTimedOut(at: 125.001))
        idle.restart(at: 200)
        precondition(!idle.isTimedOut(at: 210))
        precondition(idle.isTimedOut(at: 210.001))
        precondition(!idle.takeBeatIfDue(at: 203))
        precondition(idle.takeBeatIfDue(at: 203.001), "reconnect resets write idle timer")
        precondition(NiuLinkTargetResolver.resolve(mode: .wifiDirectP2P, manual: "",
                                                    transient: nil,
                                                    compatibleP2PPrimaryGateway: "192.168.43.1")?.value ==
                     "192.168.43.1",
                     "compatible P2P blank IP prefers the current Wi-Fi gateway")
        precondition(NiuLinkTargetResolver.resolve(mode: .wifiDirectP2P, manual: "192.168.1.9",
                                                    transient: nil,
                                                    compatibleP2PPrimaryGateway: "192.168.43.1")?.value ==
                     "192.168.1.9",
                     "manual IP always wins over gateway/fallback")
        precondition(NiuLinkTargetResolver.resolve(mode: .wifiDirectP2P, manual: "",
                                                    transient: nil,
                                                    compatibleP2PPrimaryGateway: "not-ip")?.value == "192.168.1.1",
                     "unusable gateway falls back to 192.168.1.1")
        precondition(NiuLinkTargetResolver.resolve(mode: .wifiDirectP2P, manual: "",
                                                    transient: "192.168.50.2",
                                                    compatibleP2PPrimaryGateway: "192.168.43.1")?.value ==
                     "192.168.50.2",
                     "fresh transient address wins over gateway")
        var p2pGatewayLink = NiuWifiLinkSettings(mode: .wifiDirectP2P, targets: [.wifiDirectP2P: ""])
        precondition(p2pGatewayLink.resolution(for: .wifiDirectP2P,
                                               compatibleP2PPrimaryGateway: "192.168.43.1")?.value == "192.168.43.1")
        precondition(p2pGatewayLink.validation(for: .wifiDirectP2P,
                                               compatibleP2PPrimaryGateway: "192.168.43.1") == .valid("192.168.43.1"))
        precondition(p2pGatewayLink.resolution(for: .wifiDirectP2P,
                                               compatibleP2PPrimaryGateway: nil)?.value == "192.168.1.1")

        // Master on + compatibility off preserves original periodic schedule/timeout.
        var periodic = NiuHeartbeatState(isEnabled: true, interval: 5, timeout: 30,
                                         idleHeartbeatCompat: false)
        periodic.restart(at: 100)
        precondition(!periodic.takeBeatIfDue(at: 103), "no idle beats when compat off")
        precondition(periodic.takeBeatIfDue(at: 105))
        precondition(!periodic.takeBeatIfDue(at: 106))
        periodic.recordSuccessfulWrite(at: 108)
        precondition(!periodic.isTimedOut(at: 129.999))
        precondition(periodic.isTimedOut(at: 130))
        // Original timeout-off config stays off when compatibility is disabled.
        var legacyOff = NiuHeartbeatState(isEnabled: false, interval: 5, timeout: 0,
                                          idleHeartbeatCompat: false)
        legacyOff.restart(at: 0)
        precondition(!legacyOff.isTimedOut(at: 1_000_000))
        precondition(!legacyOff.takeBeatIfDue(at: 3))
        // All P2P modes send periodic heartbeats independently of successful video writes.
        var directBeat = NiuHeartbeatState(isEnabled: true, interval: 2, timeout: 30)
        precondition(!directBeat.takeBeatIfDue(at: 99))
        directBeat.restart(at: 100)
        directBeat.recordSuccessfulWrite(at: 101.99)
        precondition(!directBeat.takeBeatIfDue(at: 101.99))
        precondition(directBeat.takeBeatIfDue(at: 102))
        precondition(!directBeat.takeBeatIfDue(at: 102.1))
        precondition(directBeat.takeBeatIfDue(at: 104))
        directBeat.recordSuccessfulWrite(at: 129.9)
        precondition(!directBeat.isTimedOut(at: 129.9))
        precondition(directBeat.isTimedOut(at: 130))
        directBeat.recordValidResponse(at: 131)
        precondition(!directBeat.isTimedOut(at: 160.99))
        precondition(directBeat.isTimedOut(at: 161))
        // Normal idle compatibility keeps the original 3 s threshold.
        var normalIdle = NiuHeartbeatState(isEnabled: true, interval: 3, timeout: 10,
                                           idleHeartbeatCompat: true)
        normalIdle.restart(at: 0)
        precondition(!normalIdle.takeBeatIfDue(at: 3))
        precondition(normalIdle.takeBeatIfDue(at: 3.001))
        // NX direct P2P session override is policy-driven; strict keeps the old forced path.
        // NX 风速 Pro 2026 is the direct-required model; NX Pro 2025 is not.
        var direct = NiuTransportSettings()
        direct.strictStart = false
        direct.periodicHeartbeat = true
        direct.heartbeatInterval = .second5
        direct.heartbeatTimeout = .second30
        direct.responseLogging = true
        direct.idleHeartbeatCompat = true
        for policy in [NiuNXDirectStartupPolicy.compatible, .strict] {
            direct.nxDirectStartupPolicy = policy
            let original = direct
            let models: [NiuModelIdentity?] = NiuModelIdentity.allCases.map { Optional($0) } + [nil]
            for model in models {
                for compatibility in [false, true] {
                    let adapted = direct.adapted(for: .wifiDirectP2P, model: model,
                                                 p2pCompatibility: compatibility)
                    let expectedStrict = !compatibility && model?.requiresDirectP2P == true && policy == .strict
                    precondition(adapted.strictStart == expectedStrict)
                    precondition(adapted.periodicHeartbeat && !adapted.idleHeartbeatCompat)
                    precondition(adapted.heartbeatInterval == .second2 && adapted.heartbeatTimeout == .second30)
                    precondition(adapted.responseLogging && adapted.nxDirectStartupPolicy == policy)
                    precondition(direct == original)
                }
                    let dashboard = direct.adapted(for: .instrumentWiFi, model: model, p2pCompatibility: true)
                    precondition(!dashboard.strictStart && !dashboard.periodicHeartbeat && dashboard.heartbeatTimeout == .off)
            }
        }
    }

    /// Redacted response log classification + rate-limited aggregation.
    private static func responseLogClassification() {
        let ack = responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [0])
        let ackKind = NiuResponseFrameDecoder.decode(ack)
        precondition(NiuResponseFrameLogClassifier.classify(ackKind, frame: ack) == .validConfirmation)
        let refusalFrame = responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [3])
        let refusalKind = NiuResponseFrameDecoder.decode(refusalFrame)
        precondition(NiuResponseFrameLogClassifier.classify(refusalKind, frame: refusalFrame) ==
                     .explicitRefusal(status: 3))
        let occupiedFrame = responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [9])
        let occupiedKind = NiuResponseFrameDecoder.decode(occupiedFrame)
        let occupiedCategory = NiuResponseFrameLogClassifier.classify(occupiedKind, frame: occupiedFrame)
        precondition(occupiedCategory == .explicitRefusal(status: 9))
        precondition(occupiedCategory.label.contains("BLE") == false &&
                     occupiedCategory.label.contains("05/09"),
                     "TCP refusal status 9 must stay distinct from BLE 09/05-09 semantics")
        let heartbeat = responseFrame(type: 0x06, subtype: 0x09, sequence: 0,
                                      payload: [0, 0, 0, 0], checksumOverride: 0x1234)
        precondition(NiuResponseFrameLogClassifier.classify(NiuResponseFrameDecoder.decode(heartbeat),
                                                           frame: heartbeat) == .heartbeatOnly)
        let wrongSequence = responseFrame(type: 0x06, subtype: 0x07, sequence: 1, payload: [0])
        precondition(NiuResponseFrameLogClassifier.classify(NiuResponseFrameDecoder.decode(wrongSequence),
                                                           frame: wrongSequence) ==
                     .sequenceMismatch(type: 0x06, subtype: 0x07))
        let badChecksum = responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [0],
                                        checksumOverride: 0)
        precondition(NiuResponseFrameLogClassifier.classify(NiuResponseFrameDecoder.decode(badChecksum),
                                                           frame: badChecksum) ==
                     .checksumMismatch(type: 0x06, subtype: 0x07))
        let malformed = responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [0], tail: 0x00)
        precondition(NiuResponseFrameLogClassifier.classify(NiuResponseFrameDecoder.decode(malformed),
                                                           frame: malformed) == .lengthMismatch)
        precondition(NiuResponseFrameFrameLogClassifierCheck())
        precondition(NiuResponseFrameLogClassifier.classifyReadFailure(bytesReceived: 0) == .noData)
        precondition(NiuResponseFrameLogClassifier.classifyReadFailure(bytesReceived: 2) ==
                     .incompleteFrame(receivedBytes: 2))

        var onlyHeartbeat = NiuResponseLogTracker()
        precondition(onlyHeartbeat.record(.heartbeatOnly, at: 100) == nil)
        precondition(onlyHeartbeat.record(.heartbeatOnly, at: 101) == nil)
        precondition(onlyHeartbeat.hasOnlyHeartbeat)
        let summary = onlyHeartbeat.record(.heartbeatOnly, at: 105)
        precondition(summary?.contains("每 5 秒汇总") == true &&
                     summary?.contains("仅心跳 06/09") == true,
                     "repeated heartbeat-only replies must be aggregated, not spammed per packet")
        precondition(onlyHeartbeat.flush(at: 106) == nil, "no duplicate summary without new replies")
        var significant = NiuResponseLogTracker()
        let firstRefusal = significant.record(.explicitRefusal(status: 9), detail: "回包 06/07 seq 0", at: 200)
        precondition(firstRefusal?.contains("明确拒绝/占用") == true)
        precondition(significant.record(.explicitRefusal(status: 9), at: 201) == nil)
        var firstAck = NiuResponseLogTracker()
        precondition(firstAck.record(.validConfirmation, at: 10)?.contains("有效确认") == true)
        var emptyTracker = NiuResponseLogTracker()
        precondition(emptyTracker.summary(at: 0) == NiuResponseLogCategory.noData.label)
        precondition(emptyTracker.flush(at: 1)?.contains("无数据") == true)
        var invalidTracker = NiuResponseLogTracker()
        _ = invalidTracker.record(.incompleteFrame(receivedBytes: 3), at: 50)
        precondition(invalidTracker.summary(at: 51).contains("帧不完整"))
        precondition(!invalidTracker.summary(at: 51).contains("SSID") &&
                     !invalidTracker.summary(at: 51).contains("password"))
    }

    private static func NiuResponseFrameFrameLogClassifierCheck() -> Bool {
        let frame = responseFrame(type: 0x06, subtype: 0x08, sequence: 0, payload: [1])
        return NiuResponseFrameLogClassifier.classify(NiuResponseFrameDecoder.decode(frame), frame: frame) ==
            .stopRefusal(status: 1)
    }

    /// Bounded graceful stop policy, strict 06/08 response policy, hotspot strict start
    /// and redacted live-response telemetry (separate 06/07, 06/09 and disconnect).
    private static func gracefulStopAndTelemetry() {
        // Hotspot sessions always require strict 06/07 before video; other modes keep settings.
        var source = NiuTransportSettings()
        source.strictStart = false
        source.periodicHeartbeat = true
        source.heartbeatInterval = .second5
        source.heartbeatTimeout = .second30
        source.responseLogging = true
        source.idleHeartbeatCompat = true
        let hotspotModels: [NiuModelIdentity?] = [nil, .nxPro2025, .fxPro2025, .nxWindPro2026]
        for model in hotspotModels {
            let adapted = source.adapted(for: .phoneHotspot, model: model)
            precondition(adapted.strictStart, "phone hotspot must always require 06/07")
            precondition(adapted.periodicHeartbeat && adapted.heartbeatInterval == .second5 &&
                         adapted.heartbeatTimeout == .second30 &&
                         adapted.responseLogging && adapted.idleHeartbeatCompat,
                         "phone hotspot strict start must not mutate user heartbeat/timeout/log settings")
        }
        precondition(!source.strictStart, "session adaptation must not rewrite saved strictStart")
        var strictFX = source
        strictFX.strictStart = true
        for model in NiuModelIdentity.allCases {
            let dashboard = strictFX.adapted(for: .instrumentWiFi, model: model, fxDashboardStrict: true)
            precondition(!dashboard.strictStart && !dashboard.periodicHeartbeat &&
                         !dashboard.idleHeartbeatCompat && dashboard.heartbeatTimeout == .off)
            precondition(!dashboard.responseLogging)
            var edited = source
            edited.dashboard = NiuDashboardInterop(strictStart: true, periodicHeartbeat: true,
                heartbeatInterval: .second5, heartbeatTimeout: .second15,
                idleHeartbeatCompat: true, responseLogging: true)
            let active = edited.adapted(for: .instrumentWiFi, model: model)
            precondition(active.strictStart && active.periodicHeartbeat && active.idleHeartbeatCompat)
            precondition(active.responseLogging && active.heartbeatInterval == .second5 && active.heartbeatTimeout == .second15)
            precondition(edited.adapted(for: .phoneHotspot, model: model).periodicHeartbeat == source.periodicHeartbeat)
        }
        precondition(source.adapted(for: .joinedNetwork, model: .fxPro2025) == source)
        precondition(source.adapted(for: .wifiDirectP2P, model: .nxPro2025).heartbeatInterval == .second2)
        for model in [NiuModelIdentity.nxWindPro2026, .nxHyper2026, .u3Pro2026] {
            let adapted = source.adapted(for: .wifiDirectP2P, model: model,
                                         p2pCompatibility: true)
            precondition(!adapted.strictStart && adapted.periodicHeartbeat &&
                         !adapted.idleHeartbeatCompat,
                         "\(model) P2P compatibility preserves periodic heartbeat and skips strict start")
            precondition(adapted.heartbeatInterval == .second2 &&
                         adapted.heartbeatTimeout == .second30 &&
                         adapted.responseLogging,
                         "P2P uses 2/30 and preserves response logging")
            precondition(adapted.idleHeartbeatWriteInterval == 3,
                         "P2P compatibility mode must not retain legacy NX 2 s override")
        }

        // Mode gate: only live phone-hotspot connections expect async STOP confirmation.
        precondition(NiuStopWaitState.shouldConfirmGracefully(
            linkMode: .phoneHotspot, canSend: true, readerAlive: true))
        precondition(!NiuStopWaitState.shouldConfirmGracefully(
            linkMode: .phoneHotspot, canSend: false, readerAlive: true))
        precondition(!NiuStopWaitState.shouldConfirmGracefully(
            linkMode: .phoneHotspot, canSend: true, readerAlive: false))
        for mode in [NiuWifiLinkMode.instrumentWiFi, .joinedNetwork, .wifiDirectP2P] {
            precondition(!NiuStopWaitState.shouldConfirmGracefully(
                linkMode: mode, canSend: true, readerAlive: true))
        }

        // Stop wait state: draining keeps reader alive but accepts no ACK and sends no beat;
        // arming happens only when 05/08 is about to be sent, then heartbeat every 4s and strict 06/08 only.
        let stopAck = responseFrame(type: 0x06, subtype: 0x08, sequence: 0, payload: [0])
        let stopAckKind = NiuResponseFrameDecoder.decode(stopAck)
        var wait = NiuStopWaitState(generation: 7)
        precondition(wait.isPending && wait.isDraining && !wait.isArmed &&
                     wait.armedAt == nil && wait.deadline == nil)
        precondition(!wait.takeHeartbeatIfDue(at: 1_000), "no heartbeat before STOP is armed")
        precondition(!wait.record(stopAckKind, generation: 7, at: 100),
                     "pre-arm 06/08 must never confirm stop")
        precondition(wait.isPending && wait.isDraining)
        precondition(!wait.arm(generation: 8, at: 100), "stale generation cannot arm stop")
        precondition(wait.arm(generation: 7, at: 100))
        precondition(wait.isArmed && wait.armedAt == 100 && wait.deadline == 130)
        precondition(!wait.arm(generation: 7, at: 101) && wait.deadline == 130,
                     "duplicate arm must not reset the stop deadline")
        precondition(!wait.record(stopAckKind, generation: 7, at: 99.999),
                     "responses received before arm time are ignored")
        precondition(!wait.takeHeartbeatIfDue(at: 103.999))
        precondition(wait.takeHeartbeatIfDue(at: 104), "pending stop sends heartbeat every 4s")
        precondition(!wait.takeHeartbeatIfDue(at: 104.1))
        let heartbeat = responseFrame(type: 0x06, subtype: 0x09, sequence: 0,
                                      payload: [0, 0, 0, 0], checksumOverride: 0x1234)
        let malformed = responseFrame(type: 0x06, subtype: 0x08, sequence: 0, payload: [0, 0])
        let badCRC = responseFrame(type: 0x06, subtype: 0x08, sequence: 0, payload: [0],
                                   checksumOverride: 0)
        let wrongSequence = responseFrame(type: 0x06, subtype: 0x08, sequence: 1, payload: [0])
        let startAck = responseFrame(type: 0x06, subtype: 0x07, sequence: 0, payload: [0])
        for response in [NiuResponseFrameDecoder.decode(heartbeat),
                         NiuResponseFrameDecoder.decode(malformed),
                         NiuResponseFrameDecoder.decode(badCRC),
                         NiuResponseFrameDecoder.decode(wrongSequence),
                         NiuResponseFrameDecoder.decode(startAck)] {
            precondition(!wait.record(response, generation: 7, at: 104.5))
            precondition(wait.isPending, "heartbeat/malformed/stale frames never confirm stop")
        }
        precondition(NiuResponseFrameLogClassifier.classify(stopAckKind, frame: stopAck) == .stopConfirmed)
        precondition(NiuResponseFrameLogClassifier.classify(
            NiuResponseFrameDecoder.decode(wrongSequence), frame: wrongSequence) ==
            .sequenceMismatch(type: 0x06, subtype: 0x08))
        precondition(!wait.record(stopAckKind, generation: 8, at: 104.6),
                     "stale generation stop ACK must not affect the new session")
        precondition(wait.isPending)
        precondition(wait.record(stopAckKind, generation: 7, at: 104.7))
        precondition(wait.result == .confirmed && wait.isConfirmed && !wait.isPending)
        precondition(abs(wait.lingerRemaining(at: 104.8) - 1.4) < 0.0001)
        precondition(wait.lingerRemaining(at: 106.2) == 0)
        precondition(!wait.record(stopAckKind, generation: 7, at: 104.8))

        var refusedWait = NiuStopWaitState(generation: 9)
        let stopRefusal = responseFrame(type: 0x06, subtype: 0x08, sequence: 0, payload: [2])
        precondition(refusedWait.arm(generation: 9, at: 0))
        precondition(refusedWait.record(NiuResponseFrameDecoder.decode(stopRefusal),
                                        generation: 9, at: 1))
        precondition(refusedWait.result == .refused(2) && !refusedWait.isConfirmed)

        var timedOut = NiuStopWaitState(generation: 10)
        precondition(timedOut.arm(generation: 10, at: 200))
        precondition(timedOut.takeHeartbeatIfDue(at: 208))
        timedOut.evaluate(at: 229.999)
        precondition(timedOut.isPending)
        precondition(!timedOut.takeHeartbeatIfDue(at: 230), "no pending heartbeat at deadline")
        timedOut.evaluate(at: 230)
        precondition(timedOut.result == .timedOut)
        precondition(!timedOut.record(stopAckKind, generation: 10, at: 230),
                     "late stop ACK must not confirm")

        var disconnected = NiuStopWaitState(generation: 11)
        disconnected.noteDisconnect(generation: 12, at: 301)
        precondition(disconnected.isPending, "stale disconnect must not end current stop wait")
        disconnected.noteDisconnect(generation: 11, at: 301)
        precondition(disconnected.result == .disconnected)
        precondition(!disconnected.arm(generation: 11, at: 302),
                     "disconnect before STOP write must prevent arming")
        precondition(!disconnected.record(stopAckKind, generation: 11, at: 303))
        var writeFailed = NiuStopWaitState(generation: 13)
        precondition(writeFailed.arm(generation: 13, at: 400))
        writeFailed.noteWriteFailed(generation: 13, at: 404)
        precondition(writeFailed.result == .writeFailed)

        // Live telemetry tracks valid 06/07 and 06/09 separately plus disconnect.
        var telemetry = NiuLiveResponseTelemetry()
        telemetry.record(NiuResponseFrameDecoder.decode(heartbeat), at: 10)
        precondition(telemetry.validHeartbeats == 1 && telemetry.validStartAcknowledgements == 0)
        precondition(telemetry.responseGap == .missingStartAcknowledgement)
        precondition(telemetry.diagnostic(.timeout(seconds: 10), at: 20).contains("缺少有效 06/07"))
        var beatsAndAck = NiuLiveResponseTelemetry()
        beatsAndAck.record(NiuResponseFrameDecoder.decode(startAck), at: 5)
        precondition(beatsAndAck.validStartAcknowledgements == 1 &&
                     beatsAndAck.validHeartbeats == 0 &&
                     beatsAndAck.responseGap == .missingHeartbeat)
        let missingBeat = beatsAndAck.diagnostic(.timeout(seconds: 10), at: 15)
        precondition(missingBeat.contains("缺少有效 06/09"))
        beatsAndAck.record(NiuResponseFrameDecoder.decode(heartbeat), at: 12)
        beatsAndAck.record(NiuResponseFrameDecoder.decode(malformed), at: 13)
        beatsAndAck.record(NiuResponseFrameDecoder.decode(badCRC), at: 14)
        precondition(beatsAndAck.validStartAcknowledgements == 1 &&
                     beatsAndAck.validHeartbeats == 1 &&
                     beatsAndAck.invalidResponses == 2 &&
                     beatsAndAck.responseGap == .none,
                     "malformed frames never count as valid 06/07 or 06/09")
        let staleBeat = beatsAndAck.diagnostic(.timeout(seconds: 10), at: 30)
        precondition(staleBeat.contains("06/09 心跳已") && staleBeat.contains("未更新"),
                     "timeout after both responses must identify stale 06/09 beats")
        beatsAndAck.noteDisconnect(at: 16)
        let disconnectedLine = beatsAndAck.diagnostic(.disconnected, at: 17)
        precondition(disconnectedLine.contains("连接断开") && disconnectedLine.contains("连接已断开") &&
                     disconnectedLine.contains("有效 06/09") &&
                     !disconnectedLine.contains("192.168") && !disconnectedLine.contains("SSID"))
        var emptyTelemetry = NiuLiveResponseTelemetry()
        precondition(emptyTelemetry.responseGap == .bothMissing)
        precondition(emptyTelemetry.diagnostic(.readerFailure, at: 1).contains("缺少有效 06/07"))
        beatsAndAck.reset()
        precondition(beatsAndAck == NiuLiveResponseTelemetry())
    }

    /// P2P 兼容连接纯逻辑：适用车型/模式、默认开关、有效分片格式、自适应间隔、
    /// 链路看门狗边界与会话复位。
    private static func compatibilityPolicies() {
        precondition(NiuP2PCompatibility.supportedModels ==
                     [.nxWindPro2026, .nxHyper2026])
        for model in NiuP2PCompatibility.supportedModels {
            precondition(model.supportsP2PCompatibility)
            precondition(NiuP2PCompatibility.defaultEnabled(model: model, preset: model.preset))
            precondition(NiuP2PCompatibility.applies(model: model, linkMode: .wifiDirectP2P))
            for mode in [NiuWifiLinkMode.instrumentWiFi, .phoneHotspot, .joinedNetwork] {
                precondition(!NiuP2PCompatibility.applies(model: model, linkMode: mode),
                             "\(model) P2P compatibility only applies to Wi-Fi Direct P2P, not \(mode)")
            }
        }
        for model in [NiuModelIdentity?.none, .nxPro2025, .fxPro2025] {
            precondition(NiuP2PCompatibility.applies(model: model, linkMode: .wifiDirectP2P),
                         "other NIU models may opt in to P2P compatibility")
            precondition(!NiuP2PCompatibility.applies(model: model, linkMode: .instrumentWiFi))
            precondition(!NiuP2PCompatibility.defaultEnabled(model: model, preset: .nxPro2025),
                         "other models and old saves default to the legacy P2P behavior")
        }
        precondition(!NiuP2PCompatibility.defaultEnabled(model: nil, preset: .niuOS800x480),
                     "legacy/plain 800×480 preset without a compatible model stays legacy by default")
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: .nxWindPro2026) == .instrumentWiFi)
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: .nxHyper2026) == .instrumentWiFi)
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: .u3Pro2026) == .instrumentWiFi)
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: .nxPro2025) == .instrumentWiFi)
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: .fxPro2025) == .instrumentWiFi)
        precondition(NiuWifiLinkMode.modelSelectionDefault(for: nil) == nil)
        precondition(NiuP2PCompatibility.effectiveFormat == .countdown)
        precondition(NiuP2PCompatibility.effectiveChecksum == .zero)
        precondition(NiuP2PCompatibility.handshakeDelay == 0.35)

        // Compatibility wire vector: 03 05 + six zero bytes + u24BE full length +
        // u16BE countdown + data + 00 00 96, 4096-byte fragments.
        let accessUnit = hexBytes("0000000165")
        let compatPackets = NiuPacketBuilder.standardPackets(
            for: accessUnit,
            checksum: NiuP2PCompatibility.effectiveChecksum == .crc16)
        precondition(compatPackets.count == 1)
        precondition(compatPackets[0] == hexBytes("5aa50015030500000000000000000500000000000165000096"),
                     "compatibility packet must be standard countdown with 00 00 checksum")
        let largeUnit = Data(repeating: 0x5a, count: 4097)
        let chunks = NiuPacketBuilder.standardPackets(for: largeUnit, checksum: false)
        precondition(chunks.count == 2)
        precondition(uint16(chunks[0], at: 2) == 4112 && uint16(chunks[1], at: 2) == 17)
        precondition(uint16(chunks[0], at: 15) == 1 && uint16(chunks[1], at: 15) == 0)
        precondition(chunks.allSatisfy { $0[4] == 0x03 && $0[5] == 0x05 && $0.last == 0x96 })
        precondition(chunks.allSatisfy {
            $0[$0.count - 3] == 0 && $0[$0.count - 2] == 0
        })

        // Adaptive fragment pacing: whole frame KiB buckets with user delay as lower bound.
        let pacing: [(Int, Double)] = [
            (0, 0.5), (8 * 1024 - 1, 0.5),
            (8 * 1024, 1), (16 * 1024 - 1, 1),
            (16 * 1024, 2), (24 * 1024 - 1, 2),
            (24 * 1024, 4), (32 * 1024 - 1, 4),
            (32 * 1024, 6), (200 * 1024, 6)
        ]
        for (bytes, expected) in pacing {
            precondition(abs(NiuCompatibilityFragmentPacing.milliseconds(frameBytes: bytes,
                                                                         userDelayMilliseconds: 0) - expected) < 0.0001,
                         "fragment pacing \(bytes) bytes mismatch")
        }
        precondition(NiuCompatibilityFragmentPacing.milliseconds(frameBytes: 1024,
                                                                 userDelayMilliseconds: 10) == 10)
        precondition(NiuCompatibilityFragmentPacing.milliseconds(frameBytes: 40 * 1024,
                                                                 userDelayMilliseconds: 1) == 6)
        precondition(NiuCompatibilityFragmentPacing.milliseconds(frameBytes: 20 * 1024,
                                                                 userDelayMilliseconds: 1) == 2)
        precondition(abs(NiuCompatibilityFragmentPacing.seconds(frameBytes: 20 * 1024,
                                                                userDelayMilliseconds: 1) - 0.002) < 0.000001)

        // Watchdog is inert until armed after the first successful frame and always resets per session.
        var watchdog = NiuCompatibilityWatchdog()
        precondition(watchdog.evaluate(at: 1_000, sessionCurrent: true, refused: false,
                                       pendingOutputBytes: 1024 * 1024) == nil,
                     "watchdog must not fire while waiting for the first frame")
        watchdog.arm(at: 100)
        precondition(watchdog.armed && watchdog.lastResponseAt == 100 &&
                     watchdog.lastSuccessfulWriteAt == 100 && watchdog.lastSourceAt == 100)
        precondition(watchdog.evaluate(at: 104, sessionCurrent: true, refused: false,
                                       pendingOutputBytes: nil) == nil,
                     "old initial source timestamp must not be treated as a fresh source")
        watchdog.sourceArrived(at: 103)
        precondition(watchdog.evaluate(at: 104, sessionCurrent: true, refused: false,
                                       pendingOutputBytes: nil) == nil,
                     "exactly 4 s without a successful write is not over threshold")
        precondition(watchdog.evaluate(at: 104.001, sessionCurrent: true, refused: false,
                                       pendingOutputBytes: nil) == .sourceWriteStall,
                     "fresh source within 2 s with >4 s no successful write triggers")
        watchdog.arm(at: 200)
        precondition(watchdog.evaluate(at: 219.999, sessionCurrent: true, refused: false,
                                       pendingOutputBytes: nil) == nil)
        precondition(watchdog.evaluate(at: 220.001, sessionCurrent: true, refused: false,
                                       pendingOutputBytes: nil, checkResponseIdle: false) == nil,
                     "P2P uses the 30 s heartbeat deadline instead of the 20 s watchdog")
        precondition(watchdog.evaluate(at: 220.001, sessionCurrent: true, refused: false,
                                       pendingOutputBytes: nil) == .noResponse,
                     "no dashboard reply for 20 s triggers reconnect")
        watchdog.arm(at: 300)
        precondition(watchdog.evaluate(at: 310, sessionCurrent: false, refused: false,
                                       pendingOutputBytes: 1024 * 1024) == nil)
        precondition(watchdog.evaluate(at: 311, sessionCurrent: true, refused: true,
                                       pendingOutputBytes: 1024 * 1024) == nil,
                     "explicit refusal suppresses watchdog triggers")
        watchdog.reset()
        precondition(!watchdog.armed && watchdog.evaluate(at: 1_000, sessionCurrent: true,
                                                          refused: false, pendingOutputBytes: 1024 * 1024) == nil)

        // Backlog >96 KiB continuously >3 s; dropping below threshold resets accumulation.
        watchdog.arm(at: 300)
        var updated = NiuCompatibilityWatchdog()
        updated.arm(at: 300)
        precondition(updated.evaluate(at: 301, sessionCurrent: true, refused: false,
                                      pendingOutputBytes: 96 * 1024) == nil,
                     "exactly 96 KiB is not over threshold")
        precondition(updated.evaluate(at: 302, sessionCurrent: true, refused: false,
                                      pendingOutputBytes: 96 * 1024 + 1) == nil)
        precondition(updated.backlogSince == 302)
        precondition(updated.evaluate(at: 305, sessionCurrent: true, refused: false,
                                      pendingOutputBytes: 96 * 1024 + 1) == nil,
                     "exactly 3 s backlog does not trigger")
        precondition(updated.evaluate(at: 305.001, sessionCurrent: true, refused: false,
                                      pendingOutputBytes: 96 * 1024 + 1) == .outputBacklog(bytes: 96 * 1024 + 1))
        // CarPlay can keep a large queue while video is still progressing.
        updated.arm(at: 320)
        for index in 1...25 {
            let now = 320 + Double(index) / 5
            updated.successfulVideoWrite(at: now)
            precondition(updated.evaluate(at: now, sessionCurrent: true, refused: false,
                                          pendingOutputBytes: 126 * 1024) == nil)
        }
        precondition(updated.evaluate(at: 327, sessionCurrent: true, refused: false,
                                      pendingOutputBytes: 110 * 1024) == nil)
        precondition(updated.evaluate(at: 329, sessionCurrent: true, refused: false,
                                      pendingOutputBytes: 110 * 1024) == nil, "draining resets the timer")
        precondition(updated.evaluate(at: 330.01, sessionCurrent: true, refused: false,
                                      pendingOutputBytes: 110 * 1024) == .outputBacklog(bytes: 110 * 1024))
        updated.arm(at: 400)
        _ = updated.evaluate(at: 401, sessionCurrent: true, refused: false, pendingOutputBytes: 96 * 1024 + 1)
        _ = updated.evaluate(at: 402, sessionCurrent: true, refused: false, pendingOutputBytes: 1024)
        precondition(updated.backlogSince == nil, "dropping below threshold clears backlog timer")
        precondition(updated.evaluate(at: 403, sessionCurrent: false, refused: false,
                                      pendingOutputBytes: 96 * 1024 + 1) == nil)
        watchdog.reset()
    }

    /// 1.5.44 高级投屏选项纯逻辑：默认值、按车型隔离持久化、延迟范围/有界保序队列、
    /// 静止动效状态机、编码策略与当前 Wi-Fi 匹配、看门狗超时余量。
    private static func advancedProjectionOptions() {
        let suite = "CarWithin.NiuAdvancedProjectionSmoke"
        guard let defaults = UserDefaults(suiteName: suite) else {
            preconditionFailure("advanced defaults")
        }
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let defaultsExpected = NiuAdvancedProjectionSettings()
        precondition(defaultsExpected.adaptiveFragmentPacing)
        precondition(defaultsExpected.linkWatchdogReconnect)
        precondition(defaultsExpected.staticRefreshInterval == .off)
        precondition(defaultsExpected.staticRefreshEffect == .breathe)
        precondition(!defaultsExpected.showBreathingRing)
        precondition(!defaultsExpected.encodingStrategy1_5_44)
        precondition(!defaultsExpected.activeDelayEnabled)
        precondition(defaultsExpected.activeDelayTenths == 5)
        precondition(abs(defaultsExpected.activeDelaySeconds - 0.5) < 0.0001)
        precondition(!defaultsExpected.backgroundLocationKeepAlive)
        precondition(!defaultsExpected.autoUseCurrentWiFi)
        precondition(NiuStaticRefreshInterval.allCases.map(\.rawValue) == [0, 5, 8, 10, 15, 20, 25, 30])
        precondition(NiuStaticRefreshEffect.allCases.map(\.rawValue) == [0, 1, 2, 3])
        precondition(NiuStaticRefreshEffect.dim.isTransientDark && NiuStaticRefreshEffect.black.isTransientDark)
        precondition(!NiuStaticRefreshEffect.breathe.isTransientDark && !NiuStaticRefreshEffect.water.isTransientDark)

        let wind = NiuModelIdentity.nxWindPro2026
        let windPreset = NiuPreset.niuOS800x480
        precondition(NiuAdvancedProjectionStore.load(model: wind, preset: windPreset, defaults: defaults) == defaultsExpected)
        precondition(defaultsExpected.efficientVideo)
        var custom = NiuAdvancedProjectionSettings()
        custom.efficientVideo = false
        custom.adaptiveFragmentPacing = false
        custom.linkWatchdogReconnect = false
        precondition(defaultsExpected.frames.enabled && defaultsExpected.frames.trigger == 128 &&
                     defaultsExpected.frames.target == 60 && !defaultsExpected.frames.sticker)
        var compatibleFrames = NiuFrameOptions()
        precondition(NiuFrameOptions.triggers.contains(64) && NiuFrameOptions.targets.contains(64))
        let compatibleDefaults = compatibleFrames.resolved(forDashboardAP: true)
        precondition(compatibleDefaults.trigger == 64 && compatibleDefaults.target == 48 &&
                     compatibleDefaults.retries == 1 && compatibleDefaults.enabled)
        let tuning = compatibleFrames.latency
        precondition(tuning.keepAlive && tuning.adaptive && tuning.latest && tuning.coalesce)
        compatibleFrames.editProtection(forDashboardAP: true) { $0.target = 64 }
        compatibleFrames.compatible?.keepAlive = false
        precondition(compatibleFrames.resolved(forDashboardAP: false).trigger == 128)
        precondition(compatibleFrames.resolved(forDashboardAP: true).target == 64)
        custom.frames = compatibleFrames
        NiuAdvancedProjectionStore.save(custom, model: wind, preset: windPreset, defaults: defaults)
        precondition(NiuAdvancedProjectionStore.load(model: wind, preset: windPreset, defaults: defaults) == custom)
        custom.frames = NiuFrameOptions(enabled: false, trigger: 48, target: 96, retries: 1,
                                        sticker: true, size: 40, speed: 100).bounded
        precondition(custom.frames.target == 48)
        custom.staticRefreshInterval = .seconds15
        custom.staticRefreshEffect = .water
        custom.showBreathingRing = true
        custom.encodingStrategy1_5_44 = true
        custom.activeDelayEnabled = true
        custom.activeDelayTenths = 12
        custom.backgroundLocationKeepAlive = true
        custom.autoUseCurrentWiFi = true
        NiuAdvancedProjectionStore.save(custom, model: wind, preset: windPreset, defaults: defaults)
        precondition(NiuAdvancedProjectionStore.load(model: wind, preset: windPreset, defaults: defaults) == custom)
        // 按车型隔离：另一车型不会继承 NX 风速 Pro 的选项。
        precondition(NiuAdvancedProjectionStore.load(model: .u3Pro2026, preset: .u3All2026,
                                                      defaults: defaults) == defaultsExpected)
        // 非法值回退默认，延迟 0.1–2.0 夹紧。
        defaults.set(99, forKey: NiuAdvancedProjectionStore.key(model: wind, preset: windPreset, suffix: "staticRefreshInterval"))
        defaults.set(-5, forKey: NiuAdvancedProjectionStore.key(model: wind, preset: windPreset, suffix: "activeDelayTenths"))
        let repaired = NiuAdvancedProjectionStore.load(model: wind, preset: windPreset, defaults: defaults)
        precondition(repaired.staticRefreshInterval == .off)
        precondition(repaired.activeDelayTenths == 1)
        defaults.set(999, forKey: NiuAdvancedProjectionStore.key(model: wind, preset: windPreset, suffix: "activeDelayTenths"))
        precondition(NiuAdvancedProjectionStore.load(model: wind, preset: windPreset, defaults: defaults).activeDelayTenths == 20)
        precondition(NiuActiveDelayPolicy.seconds(tenths: 0) == 0.1)
        precondition(NiuActiveDelayPolicy.seconds(tenths: 20) == 2.0)
        precondition(NiuActiveDelayPolicy.seconds(tenths: 99) == 2.0)

        // P2P 兼容开关按车型作用域独立，缺键默认旧方式。
        precondition(!NiuP2PCompatibilityStore.load(model: wind, preset: windPreset, defaults: defaults))
        precondition(!NiuP2PCompatibilityStore.hasStoredValue(model: wind, preset: windPreset, defaults: defaults))
        NiuP2PCompatibilityStore.save(true, model: wind, preset: windPreset, defaults: defaults)
        precondition(NiuP2PCompatibilityStore.load(model: wind, preset: windPreset, defaults: defaults))
        precondition(!NiuP2PCompatibilityStore.load(model: .u3Pro2026, preset: .u3All2026, defaults: defaults))
        precondition(NiuP2PCompatibilityStore.load(model: wind, preset: windPreset, defaults: defaults))
        NiuP2PCompatibilityStore.save(false, model: wind, preset: windPreset, defaults: defaults)
        precondition(!NiuP2PCompatibilityStore.load(model: wind, preset: windPreset, defaults: defaults))

        // 1.5.44 编码策略：按分辨率宏块数与帧率匹配 2.2/3.0；长 GOP 60 秒。
        precondition(NiuEncodingStrategyPolicy.longAnimationGOPSeconds == 60)
        precondition(NiuEncodingStrategyPolicy.levelIDC(width: 480, height: 192, frameRate: 60) == 22)
        precondition(NiuEncodingStrategyPolicy.levelIDC(width: 640, height: 384, frameRate: 30) == 22)
        precondition(NiuEncodingStrategyPolicy.levelIDC(width: 800, height: 480, frameRate: 60) == 30)
        precondition(NiuEncodingStrategyPolicy.levelIDC(width: 800, height: 336, frameRate: 60) == 30)
        precondition(NiuEncodingStrategyPolicy.level(width: 480, height: 192, frameRate: 60) == .level22)
        precondition(NiuEncodingStrategyPolicy.level(width: 800, height: 480, frameRate: 60) == .level30)

        // 静止动效状态机：关闭无动作；真实静止到期才出帧；呼吸/水波按 10 Hz 相位连续刷新；
        // 同一相位不重复绘制；运动立即退出；暗/黑单帧后恢复。
        precondition(NiuStaticAnimationTiming.refreshHz == 10)
        precondition(NiuStaticAnimationTiming.brightnessPeriod == 5)
        precondition(abs(NiuStaticAnimationTiming.brightnessAmplitude - 0.03) < 1e-12)
        precondition(NiuStaticAnimationTiming.orbitPeriod == 8)
        precondition(abs(NiuStaticAnimationTiming.glowMaximumAlpha - 0.06) < 1e-12)
        precondition(abs(NiuStaticAnimationTiming.glowRadiusFactor - 0.55) < 1e-12)
        precondition(abs(NiuStaticAnimationTiming.dimOverlayAlpha - 0.12) < 1e-12)
        precondition(NiuStaticAnimationTiming.phaseIndex(at: 0) == 0)
        precondition(NiuStaticAnimationTiming.phaseIndex(at: 0.099) == 0)
        precondition(NiuStaticAnimationTiming.phaseIndex(at: 0.1) == 1)
        precondition(NiuStaticAnimationTiming.phaseIndex(at: 4.99) == 49)
        precondition(abs(NiuStaticAnimationTiming.phaseTime(at: 5.27) - 5.2) < 1e-9)
        precondition(abs(NiuStaticAnimationTiming.brightnessScale(at: 0) - 1.0) < 1e-9)
        precondition(abs(NiuStaticAnimationTiming.brightnessScale(at: 1.25) - 1.03) < 1e-9)
        precondition(abs(NiuStaticAnimationTiming.brightnessScale(at: 3.75) - 0.97) < 1e-9)
        precondition(abs(NiuStaticAnimationTiming.brightnessScale(at: 5) - 1.0) < 1e-9)
        let orbit0 = NiuStaticAnimationTiming.orbitVector(at: 0)
        let orbit2 = NiuStaticAnimationTiming.orbitVector(at: 2)
        let orbit4 = NiuStaticAnimationTiming.orbitVector(at: 4)
        precondition(abs(orbit0.x - 1) < 1e-9 && abs(orbit0.y) < 1e-9)
        precondition(abs(orbit2.x) < 1e-9 && abs(orbit2.y - 1) < 1e-9)
        precondition(abs(orbit4.x + 1) < 1e-9 && abs(orbit4.y) < 1e-9)

        // 3 秒周期软刷新不能重置 15 秒静止检测；开启静止动效（含等待期间）时周期刷新被抑制。
        precondition(NiuStaticRefreshPolicy.suppressesPeriodicSoftRefresh(staticEnabled: true,
                                                                            interval: .seconds15))
        precondition(!NiuStaticRefreshPolicy.suppressesPeriodicSoftRefresh(staticEnabled: true,
                                                                             interval: .off))
        precondition(!NiuStaticRefreshPolicy.suppressesPeriodicSoftRefresh(staticEnabled: false,
                                                                             interval: .seconds15))
        precondition(NiuStaticRefreshPolicy.allowsPeriodicSoftRefresh(
            staticEnabled: true, interval: .seconds15, activeDelayEnabled: false, due: true) == false)
        precondition(NiuStaticRefreshPolicy.allowsPeriodicSoftRefresh(
            staticEnabled: false, interval: .seconds15, activeDelayEnabled: false, due: true) == true)
        precondition(NiuStaticRefreshPolicy.allowsPeriodicSoftRefresh(
            staticEnabled: false, interval: .off, activeDelayEnabled: true, due: true) == false)
        precondition(NiuStaticRefreshPolicy.pausesStaticEffects(activeDelayEnabled: true, paused: false))
        for count in [96, 97, 216, 217] {
            let sample = NiuMotionSample(changedRatio: Double(count) / 1200)
            precondition(sample.needsSettledRefresh == (count > 96))
            precondition(sample.resetsStillTimer == (count > 216))
        }
        var warning = NiuLargeFrameWarning()
        precondition(!warning.shouldLog(bytes: 32768, at: 0))
        precondition(warning.shouldLog(bytes: 32769, at: 0))
        precondition(!warning.shouldLog(bytes: 32769, at: 9.99))
        precondition(warning.shouldLog(bytes: 32769, at: 10))
        var conflictState = NiuStaticRefreshState()
        _ = conflictState.notePicture(changed: false, at: 0)
        for tick in stride(from: 3.0, through: 12.0, by: 3.0) {
            let localUpdate = NiuMotionSample(changedRatio: 0.18)
            precondition(localUpdate.needsSettledRefresh)
            _ = conflictState.notePicture(changed: localUpdate.resetsStillTimer, at: tick)
            precondition(conflictState.nextAction(interval: .seconds15, transient: false,
                                                   paused: false, at: tick) == .none,
                         "3 s soft refresh ticks must not trigger or reset the 15 s still timer")
            precondition(conflictState.stillSince == 0)
        }
        precondition(conflictState.nextAction(interval: .seconds15, transient: false,
                                              paused: false, at: 15.0) == .effect)
        precondition(conflictState.nextAction(interval: .seconds15, transient: false,
                                              paused: false, at: 15.05) == .none,
                     "same 10 Hz phase is not redrawn")
        precondition(conflictState.nextAction(interval: .seconds15, transient: false,
                                              paused: false, at: 15.1) == .effect)
        // 连续多个 10 Hz 相位都返回 effect，且在 60 FPS 上限下可达到 10 Hz。
        var phases: [Int] = []
        for step in 2...12 {
            let now = 15.0 + Double(step) / 10
            if conflictState.nextAction(interval: .seconds15, transient: false,
                                        paused: false, at: now) == .effect {
                phases.append(NiuStaticAnimationTiming.phaseIndex(at: now))
            }
        }
        precondition(phases == Array(152...162))
        precondition(conflictState.active)

        var staticState = NiuStaticRefreshState()
        _ = staticState.notePicture(changed: false, at: 0)
        precondition(staticState.nextAction(interval: .off, transient: false, paused: false, at: 999) == .none)
        staticState.reset()
        _ = staticState.notePicture(changed: false, at: 0)
        precondition(staticState.nextAction(interval: .seconds5, transient: false, paused: false, at: 4.99) == .none)
        precondition(staticState.nextAction(interval: .seconds5, transient: false, paused: true, at: 5) == .none)
        precondition(staticState.nextAction(interval: .seconds5, transient: false, paused: false, at: 5) == .effect)
        precondition(staticState.active)
        precondition(staticState.nextAction(interval: .seconds5, transient: false, paused: false, at: 6) == .effect,
                     "breathing/water refreshes continuously every 10 Hz phase")
        precondition(staticState.nextAction(interval: .seconds5, transient: false, paused: false, at: 6) == .none,
                     "the same phase is not drawn twice")
        let exited = staticState.notePicture(changed: true, at: 7)
        precondition(exited && !staticState.active && staticState.stillSince == 7)
        _ = staticState.notePicture(changed: false, at: 8)
        precondition(staticState.nextAction(interval: .seconds5, transient: true, paused: true, at: 13) == .none)
        precondition(staticState.nextAction(interval: .seconds5, transient: true, paused: false, at: 13) == .effect)
        precondition(staticState.restoreScheduled)
        // 恢复帧不被主动延迟暂停，避免停在暗屏/黑屏。
        precondition(staticState.nextAction(interval: .seconds5, transient: true, paused: true, at: 13.1) == .restore)
        precondition(!staticState.restoreScheduled && !staticState.active)
        // 暗场/黑场恢复后需等待下一间隔，不会每帧重复触发，也不会绘制光圈（由发送层仅对呼吸/水波启用）。
        precondition(staticState.nextAction(interval: .seconds5, transient: true, paused: false, at: 13.2) == .none)
        staticState.effectFailed()
        precondition(!staticState.active && !staticState.restoreScheduled)
        // 运动后重新静止达到 15 秒，重新进入动效并立即恢复关键帧（notePicture 返回曾处于动效）。
        var motionState = NiuStaticRefreshState()
        _ = motionState.notePicture(changed: false, at: 0)
        precondition(motionState.nextAction(interval: .seconds15, transient: false,
                                            paused: false, at: 15) == .effect)
        let recovered = motionState.notePicture(changed: true, at: 15.2)
        precondition(recovered && !motionState.active && motionState.stillSince == 15.2)
        _ = motionState.notePicture(changed: false, at: 16)
        precondition(motionState.nextAction(interval: .seconds15, transient: false,
                                            paused: false, at: 30.1) == .none)
        precondition(motionState.nextAction(interval: .seconds15, transient: false,
                                            paused: false, at: 30.3) == .effect)

        // 主动延迟队列：有界、FIFO、严格到期取队首、清空。
        var queue = NiuActiveDelayQueue<Int>(maximumFrames: 2)
        precondition(NiuActiveDelayQueue<Int>.capacity(frameRate: 60) == 122)
        precondition(NiuActiveDelayQueue<Int>.capacity(frameRate: 0) == 4)
        precondition(queue.isEmpty && !queue.isFull)
        precondition(queue.enqueue(1, bytes: 10, now: 100, delay: 0.5))
        precondition(queue.enqueue(2, bytes: 20, now: 101, delay: 0.5))
        precondition(queue.isFull && !queue.enqueue(3, bytes: 30, now: 102, delay: 0.5))
        precondition(queue.bufferedBytes == 30)
        precondition(queue.nextDueAt == 100.5)
        precondition(queue.dequeueReady(at: 100.49) == nil)
        precondition(queue.dequeueReady(at: 100.5) == 1)
        // 后帧即使已到期也不能越过未到期队首；严格 FIFO 保序。
        precondition(queue.dequeueReady(at: 101.49) == nil)
        precondition(queue.enqueue(3, bytes: 30, now: 101.6, delay: 0.5))
        precondition(queue.dequeueReady(at: 101.5) == 2)
        precondition(queue.dequeueReady(at: 102.1) == 3)
        precondition(queue.isEmpty)
        var ordered = NiuActiveDelayQueue<Int>(maximumFrames: 2)
        precondition(ordered.enqueue(1, bytes: 1, now: 102, delay: 0.5)) // due 102.5
        precondition(ordered.enqueue(2, bytes: 1, now: 100, delay: 0.5)) // due 100.5
        precondition(ordered.dequeueReady(at: 103) == 1,
                     "later head blocks an earlier-due follower until FIFO order allows")
        precondition(ordered.dequeueReady(at: 103) == 2)
        _ = queue.enqueue(9, bytes: 1, now: 1, delay: 1)
        queue.clear()
        precondition(queue.isEmpty)

        // 全局“自动匹配当前 Wi-Fi”：默认关、持久化独立、精确同名匹配、无权限/运行/编辑等保留原选择。
        let globalSuite = "CarWithin.NiuGlobalOptionsSmoke"
        if let globalDefaults = UserDefaults(suiteName: globalSuite) {
            globalDefaults.removePersistentDomain(forName: globalSuite)
            defer { globalDefaults.removePersistentDomain(forName: globalSuite) }
            precondition(!NiuGlobalWiFiAutoMatch.isEnabled(defaults: globalDefaults))
            precondition(!NiuGlobalWiFiAutoMatch.defaultsKey.isEmpty)
            NiuGlobalWiFiAutoMatch.setEnabled(true, defaults: globalDefaults)
            precondition(NiuGlobalWiFiAutoMatch.isEnabled(defaults: globalDefaults))
            NiuGlobalWiFiAutoMatch.setEnabled(false, defaults: globalDefaults)
            precondition(!NiuGlobalWiFiAutoMatch.isEnabled(defaults: globalDefaults))
            precondition(NiuGlobalWiFiAutoMatch.keepsManualSelection("B", selected: "B"))
            precondition(!NiuGlobalWiFiAutoMatch.keepsManualSelection("B", selected: nil))
            precondition(!NiuGlobalWiFiAutoMatch.keepsManualSelection(nil, selected: "B"))
            precondition(!NiuGlobalWiFiAutoMatch.keepsManualSelection("B", selected: "A"))
            // 精确匹配（区分大小写/空白，不模糊或按前缀）。
            precondition(NiuGlobalWiFiAutoMatch.matchedPresetSSID(
                currentSSID: "Lab", presetSSIDs: ["Other", "Lab"]) == "Lab")
            precondition(NiuGlobalWiFiAutoMatch.matchedPresetSSID(
                currentSSID: "lab", presetSSIDs: ["Lab"]) == nil)
            precondition(NiuGlobalWiFiAutoMatch.matchedPresetSSID(
                currentSSID: "Lab ", presetSSIDs: ["Lab"]) == nil)
            precondition(NiuGlobalWiFiAutoMatch.matchedPresetSSID(
                currentSSID: "Lab", presetSSIDs: ["Lab 5G"]) == nil)
            precondition(NiuGlobalWiFiAutoMatch.matchedPresetSSID(
                currentSSID: "", presetSSIDs: ["Lab"]) == nil)
            precondition(NiuGlobalWiFiAutoMatch.matchedPresetSSID(
                currentSSID: nil, presetSSIDs: ["Lab"]) == nil)
            precondition(NiuGlobalWiFiAutoMatch.matchedPresetSSID(
                currentSSID: "仪表 Wi-Fi", presetSSIDs: ["仪表 Wi-Fi"]) == "仪表 Wi-Fi")
            // 状态守卫：关闭/无权限/运行/等待入网/读取中/编辑中都不得改选择。
            precondition(NiuGlobalWiFiAutoMatch.canAutoSelect(
                enabled: true, canDetectWiFiName: true, authorized: true, fullAccuracy: true,
                running: false, waitingForNetwork: false, fetchingNetwork: false, editing: false))
            for blocked in [
                NiuGlobalWiFiAutoMatch.canAutoSelect(enabled: false, canDetectWiFiName: true,
                    authorized: true, fullAccuracy: true, running: false, waitingForNetwork: false,
                    fetchingNetwork: false, editing: false),
                NiuGlobalWiFiAutoMatch.canAutoSelect(enabled: true, canDetectWiFiName: false,
                    authorized: true, fullAccuracy: true, running: false, waitingForNetwork: false,
                    fetchingNetwork: false, editing: false),
                NiuGlobalWiFiAutoMatch.canAutoSelect(enabled: true, canDetectWiFiName: true,
                    authorized: false, fullAccuracy: true, running: false, waitingForNetwork: false,
                    fetchingNetwork: false, editing: false),
                NiuGlobalWiFiAutoMatch.canAutoSelect(enabled: true, canDetectWiFiName: true,
                    authorized: true, fullAccuracy: false, running: false, waitingForNetwork: false,
                    fetchingNetwork: false, editing: false),
                NiuGlobalWiFiAutoMatch.canAutoSelect(enabled: true, canDetectWiFiName: true,
                    authorized: true, fullAccuracy: true, running: true, waitingForNetwork: false,
                    fetchingNetwork: false, editing: false),
                NiuGlobalWiFiAutoMatch.canAutoSelect(enabled: true, canDetectWiFiName: true,
                    authorized: true, fullAccuracy: true, running: false, waitingForNetwork: true,
                    fetchingNetwork: false, editing: false),
                NiuGlobalWiFiAutoMatch.canAutoSelect(enabled: true, canDetectWiFiName: true,
                    authorized: true, fullAccuracy: true, running: false, waitingForNetwork: false,
                    fetchingNetwork: true, editing: false),
                NiuGlobalWiFiAutoMatch.canAutoSelect(enabled: true, canDetectWiFiName: true,
                    authorized: true, fullAccuracy: true, running: false, waitingForNetwork: false,
                    fetchingNetwork: false, editing: true)
            ] {
                precondition(!blocked)
            }
            // 全局“后台定位保活”：默认开、持久化独立、仅运行且始终授权时启动。
            precondition(NiuGlobalBackgroundLocationPolicy.isEnabled(defaults: globalDefaults))
            NiuGlobalBackgroundLocationPolicy.setEnabled(true, defaults: globalDefaults)
            precondition(NiuGlobalBackgroundLocationPolicy.isEnabled(defaults: globalDefaults))
            NiuGlobalBackgroundLocationPolicy.setEnabled(false, defaults: globalDefaults)
            precondition(!NiuGlobalBackgroundLocationPolicy.isEnabled(defaults: globalDefaults))
            precondition(!NiuGlobalBackgroundLocationPolicy.shouldKeepAlive(
                globalEnabled: false, running: true, hasAlwaysAuthorization: true))
            precondition(NiuGlobalBackgroundLocationPolicy.shouldKeepAlive(
                globalEnabled: true, running: true, hasAlwaysAuthorization: true))
            precondition(!NiuGlobalBackgroundLocationPolicy.shouldKeepAlive(
                globalEnabled: true, running: false, hasAlwaysAuthorization: true))
            precondition(!NiuGlobalBackgroundLocationPolicy.shouldKeepAlive(
                globalEnabled: true, running: true, hasAlwaysAuthorization: false))
        } else {
            preconditionFailure("global option defaults")
        }

        // 自动使用当前 Wi-Fi：只匹配已存且属于本车记录且当前同名的预设，已绑定不重复改。
        precondition(NiuCurrentWiFiMatcher.matchedPresetSSID(
            currentSSID: "Lab", storedPresetSSIDs: ["Lab", "Other"],
            vehicleKnownSSIDs: ["Lab"], boundSSID: nil) == "Lab")
        precondition(NiuCurrentWiFiMatcher.matchedPresetSSID(
            currentSSID: "Lab", storedPresetSSIDs: ["Other"],
            vehicleKnownSSIDs: ["Lab"], boundSSID: nil) == nil)
        precondition(NiuCurrentWiFiMatcher.matchedPresetSSID(
            currentSSID: "Foreign", storedPresetSSIDs: ["Foreign"],
            vehicleKnownSSIDs: ["Lab"], boundSSID: nil) == nil)
        precondition(NiuCurrentWiFiMatcher.matchedPresetSSID(
            currentSSID: "Lab", storedPresetSSIDs: ["Lab"],
            vehicleKnownSSIDs: ["Lab"], boundSSID: "Lab") == nil)
        precondition(NiuCurrentWiFiMatcher.matchedPresetSSID(
            currentSSID: nil, storedPresetSSIDs: ["Lab"],
            vehicleKnownSSIDs: ["Lab"], boundSSID: nil) == nil)

        // 主动延迟启用时，看门狗超时增加延迟余量，避免误重连。
        var allowanceWatchdog = NiuCompatibilityWatchdog()
        allowanceWatchdog.arm(at: 0)
        precondition(allowanceWatchdog.evaluate(at: 20.5, sessionCurrent: true, refused: false,
                                                pendingOutputBytes: nil, timeoutAllowance: 0.6) == nil)
        precondition(allowanceWatchdog.evaluate(at: 20.61, sessionCurrent: true, refused: false,
                                                pendingOutputBytes: nil, timeoutAllowance: 0.6) == .noResponse)
    }

    private static func niuFactoryPresetDefaults() {
        for preset in NiuPreset.niuModelCases {
            let factory = NiuWiFiFactoryPreset.make(for: preset)
            precondition(factory != nil, "every built-in Wi-Fi model has factory defaults")
        }
        let hyper = NiuWiFiFactoryPreset.make(for: .nxtHyper260)!
        precondition(hyper.model == nil && hyper.linkMode == .instrumentWiFi &&
                     !hyper.dashboardAP && hyper.resolution == .w260 &&
                     hyper.frameRate == 60 && hyper.sourceFrameRate == 60 &&
                     hyper.bitrateMbps == 6 && hyper.quality == 4 &&
                     hyper.keyframeIntervalSeconds == 1 && hyper.format == .countdown &&
                     hyper.checksum == .crc16 && hyper.aspectCompensation == .nxtHyperDefault,
                     "NXT Hyper factory preset")
        let nxPro2025 = NiuWiFiFactoryPreset.make(for: .nxPro2025)!
        precondition(nxPro2025.model == .nxPro2025 &&
                     nxPro2025.linkMode == .instrumentWiFi && nxPro2025.dashboardAP &&
                     nxPro2025.resolution == .w336 && nxPro2025.frameRate == 60 &&
                     nxPro2025.sourceFrameRate == 60 && nxPro2025.bitrateMbps == 6 &&
                     nxPro2025.keyframeIntervalSeconds == 1 &&
                     nxPro2025.format == .timestampCountdown &&
                     nxPro2025.strictStart && !nxPro2025.periodicHeartbeat &&
                     nxPro2025.heartbeatIntervalSeconds == 3 &&
                     nxPro2025.heartbeatTimeoutSeconds == 15 &&
                     nxPro2025.aspectCompensation == .disabled,
                     "NX Pro 2025 factory preset uses compatible Wi-Fi defaults")
        let nxHyper = NiuWiFiFactoryPreset.make(for: .nxHyper2026)!
        precondition(nxHyper.model == .nxHyper2026 && nxHyper.linkMode == .instrumentWiFi &&
                     !nxHyper.dashboardAP && nxHyper.resolution == .w800 &&
                     nxHyper.keyframeIntervalSeconds == 2 &&
                     nxHyper.format == .countdown && nxHyper.checksum == .crc16 &&
                     !nxHyper.strictStart && nxHyper.heartbeatTimeoutSeconds == 0,
                     "NX Hyper factory preset uses dashboard Wi-Fi defaults")
        let windPro = NiuWiFiFactoryPreset.make(for: .niuOS800x480)!
        precondition(windPro.model == .nxWindPro2026 && windPro.linkMode == .instrumentWiFi &&
                     !windPro.dashboardAP && windPro.resolution == .w800 &&
                     windPro.keyframeIntervalSeconds == 1 && windPro.format == .countdown &&
                     windPro.checksum == .crc16,
                     "NX Wind Pro 2026 factory preset")
        let u3 = NiuWiFiFactoryPreset.make(for: .u3All2026)!
        precondition(u3.model == .u3Pro2026 && u3.linkMode == .instrumentWiFi &&
                     !u3.dashboardAP && u3.resolution == .w192 &&
                     u3.keyframeIntervalSeconds == 2,
                     "U3 Pro 2026 factory preset")
        let ultra = NiuWiFiFactoryPreset.make(for: .nxtMaster2025)!
        precondition(ultra.model == .nxtMaster2025 && ultra.linkMode == .instrumentWiFi &&
                     ultra.dashboardAP && ultra.resolution == .w336 &&
                     ultra.format == .timestampCountdown && ultra.strictStart &&
                     ultra.heartbeatTimeoutSeconds == 10,
                     "NXT Ultra factory preset")
        precondition(NiuWiFiFactoryPreset.make(for: .custom) == nil,
                     "custom size is not a built-in factory source")
    }

    private static func customPresetFilesAndStore() {
        let sample = #"{"format":"carwithin.niu.preset","version":1,"name":"城市通勤","model":"nxWindPro2026","mode":"p2p","width":800,"height":480,"fps":60,"sourceFps":60,"quality":4,"mbps":6,"gop":2,"fragmented":true,"fragmentDelayMs":1,"autoRefreshMs":3000,"afterMotion":true,"sps":0,"packet":0,"crc16":false,"strict":false,"heartbeat":false,"heartbeatInterval":3,"heartbeatTimeout":0,"idleHeartbeat":false,"mergeKeyframe":false,"compatibility":true,"adaptive":true,"watchdog":true,"staticSeconds":15,"style":"breathe","glow":false,"encoding":false,"delayEnabled":false,"delayTenths":5}"#
        let expected = NiuCustomPresetFile(
            format: "carwithin.niu.preset", version: 1, name: "城市通勤",
            model: "nxWindPro2026", mode: "p2p", width: 800, height: 480,
            fps: 60, sourceFps: 60, quality: 4, mbps: 6, gop: 2,
            fragmented: true, fragmentDelayMs: 1, autoRefreshMs: 3000, afterMotion: true,
            sps: 0, packet: 0, crc16: false, strict: false, heartbeat: false,
            heartbeatInterval: 3, heartbeatTimeout: 0, idleHeartbeat: false,
            mergeKeyframe: false, compatibility: true, adaptive: true, watchdog: true,
            staticSeconds: 15, style: "breathe", glow: false, encoding: false,
            delayEnabled: false, delayTenths: 5)
        guard let sampleData = sample.data(using: .utf8),
              let decoded = try? NiuCustomPresetFileCodec.decode(sampleData) else {
            preconditionFailure("fixed cross-platform custom preset sample must decode")
        }
        precondition(decoded == expected)
        guard let encoded = try? NiuCustomPresetFileCodec.encode(decoded) else {
            preconditionFailure("custom preset sample must encode")
        }
        precondition(String(data: encoded, encoding: .utf8) == sample,
                     "fixed sample must round-trip with the exact cross-platform fields")
        if let object = try? JSONSerialization.jsonObject(with: sampleData) as? [String: Any] {
            precondition(Set(object.keys) == NiuCustomPresetFileCodec.requiredKeys)
            precondition(object["name"] as? String == "城市通勤")
            precondition((object["glow"] as? Bool) == false)
            precondition((object["compatibility"] as? Bool) == true)
            precondition((object["width"] as? Int) == 800)
        } else { preconditionFailure("sample must be a JSON object") }
        let encodedText = String(decoding: encoded, as: UTF8.self)
        for forbidden in ["ssid", "password", "ip", "bluetooth", "vin", "token", "location", "keychain"] {
            precondition(!encodedText.lowercased().contains("\"\(forbidden)"))
        }

        // Strict type/range/enum/unknown-field/version validation for untrusted import data.
        func rejects(_ data: Data) {
            precondition((try? NiuCustomPresetFileCodec.decode(data)) == nil, "invalid custom preset must be rejected")
        }
        func mutated(_ change: (inout [String: Any]) -> Void) {
            guard var object = try? JSONSerialization.jsonObject(with: sampleData) as? [String: Any] else {
                preconditionFailure("sample object")
            }
            change(&object)
            guard let data = try? JSONSerialization.data(withJSONObject: object) else {
                preconditionFailure("mutated sample")
            }
            rejects(data)
        }
        rejects(Data(repeating: 0x20, count: NiuCustomPresetFileCodec.maximumBytes + 1))
        rejects(Data("not json".utf8))
        rejects(Data("[]".utf8))
        rejects(Data("\"wrapped\"".utf8))
        mutated { $0["format"] = "other" }
        mutated { $0["version"] = 2 }
        mutated { $0["version"] = "1" }
        mutated { $0["name"] = "   " }
        mutated { $0["name"] = 123 }
        mutated { $0["model"] = "unknown" }
        mutated { $0["mode"] = "wifi" }
        mutated { $0["style"] = "glow" }
        mutated { $0["width"] = 801 }
        mutated { $0["height"] = 190 }
        mutated { $0["fps"] = 7 }
        mutated { $0["sourceFps"] = 15 }
        mutated { $0["quality"] = 5 }
        mutated { $0["mbps"] = 7 }
        mutated { $0["gop"] = 4 }
        mutated { $0["fragmented"] = 1 }
        mutated { $0["afterMotion"] = 0 }
        mutated { $0["glow"] = 0 }
        mutated { $0["compatibility"] = "true" }
        mutated { $0["fragmentDelayMs"] = -1 }
        mutated { $0["fragmentDelayMs"] = 1001 }
        mutated { $0["fragmentDelayMs"] = 99 }
        mutated { $0["name"] = String(repeating: "a", count: 65) }
        mutated { $0["width"] = 4_294_968_096 }
        mutated { $0["autoRefreshMs"] = 123 }
        mutated { $0["sps"] = 99 }
        mutated { $0["packet"] = 3 }
        mutated { $0["heartbeatInterval"] = 4 }
        mutated { $0["heartbeatTimeout"] = 5 }
        mutated { $0["staticSeconds"] = 7 }
        mutated { $0["delayTenths"] = 0 }
        mutated { $0["delayTenths"] = 21 }
        mutated { $0["extra"] = "field" }
        mutated { $0.removeValue(forKey: "delayTenths") }
        mutated { $0["width"] = "800" }

        // Fixed string mappings and local-only safe fields.
        precondition(NiuCustomPresetModelMapping.modelIdentity(for: "nxtHyper") == nil)
        precondition(NiuCustomPresetModelMapping.modelIdentity(for: "nxWindPro2026") == .nxWindPro2026)
        precondition(NiuCustomPresetModelMapping.modelIdentity(for: "nxHyper") == .nxHyper2026)
        precondition(NiuCustomPresetModelMapping.modelIdentity(for: "nxPro2025") == .nxPro2025)
        precondition(NiuCustomPresetModelMapping.modelIdentity(for: "fxPro2025") == .fxPro2025)
        precondition(NiuCustomPresetModelMapping.modelIdentity(for: "nxtUltra") == .nxtMaster2025)
        precondition(NiuCustomPresetModelMapping.modelIdentity(for: "u3Pro") == .u3Pro2026)
        precondition(NiuCustomPresetModelMapping.modelIdentity(for: "generic") == nil)
        precondition(NiuCustomPresetModelMapping.modelKey(for: .u3Pro2026, preset: .u3All2026) == "u3Pro")
        precondition(NiuCustomPresetModelMapping.modelKey(for: nil, preset: .nxtHyper260) == "nxtHyper")
        precondition(NiuCustomPresetModelMapping.modelKey(for: nil, preset: .nxtMaster2025) == "nxtUltra")
        precondition(NiuCustomPresetModelMapping.modelKey(for: nil, preset: .custom) == "generic")
        precondition(NiuCustomPresetModelMapping.preset(for: "nxWindPro2026", width: 800, height: 480) == .niuOS800x480)
        precondition(NiuCustomPresetModelMapping.preset(for: "u3Pro", width: 568, height: 320) == .u3All2026)
        precondition(NiuCustomPresetModelMapping.preset(for: "nxtHyper", width: 800, height: 336) == .nxtHyper336)
        precondition(NiuCustomPresetModelMapping.preset(for: "generic", width: 568, height: 320) == .custom)
        precondition(NiuCustomPresetModelMapping.preset(for: "generic", width: 568, height: 320,
                                                        basePresetRaw: NiuPreset.niuOS480x192.rawValue) == .niuOS480x192)
        for mode in NiuWifiLinkMode.allCases {
            precondition(NiuCustomPresetModelMapping.mode(for: NiuCustomPresetModelMapping.modeKey(for: mode)) == mode)
        }
        precondition(NiuCustomPresetModelMapping.modeKey(for: .instrumentWiFi) == "instrument")
        precondition(NiuCustomPresetModelMapping.modeKey(for: .wifiDirectP2P) == "p2p")
        precondition(NiuCustomPresetModelMapping.modeKey(for: .phoneHotspot) == "hotspot")
        precondition(NiuCustomPresetModelMapping.modeKey(for: .joinedNetwork) == "joined")
        for effect in NiuStaticRefreshEffect.allCases {
            precondition(NiuCustomPresetModelMapping.effect(for: NiuCustomPresetModelMapping.styleKey(for: effect)) == effect)
        }
        precondition(NiuCustomPresetModelMapping.styleKey(for: .breathe) == "breathe")
        precondition(NiuCustomPresetModelMapping.styleKey(for: .water) == "water")
        precondition(NiuCustomPresetModelMapping.styleKey(for: .dim) == "dim")
        precondition(NiuCustomPresetModelMapping.styleKey(for: .black) == "black")

        // Local store: multiple UUID records, selected marker, update, remove, corrupt data safe.
        let storeSuite = "CarWithin.NiuCustomPresetStoreSmoke"
        guard let storeDefaults = UserDefaults(suiteName: storeSuite) else {
            preconditionFailure("custom preset store defaults")
        }
        storeDefaults.removePersistentDomain(forName: storeSuite)
        defer { storeDefaults.removePersistentDomain(forName: storeSuite) }
        precondition(NiuCustomPresetStore.load(defaults: storeDefaults).isEmpty)
        precondition(NiuCustomPresetStore.selectedID(defaults: storeDefaults) == nil)
        precondition(NiuCustomPresetStore.activeRecord(defaults: storeDefaults) == nil)
        precondition(NiuCustomPresetStore.uniqueName(baseName: "  ", existingNames: []) == nil)
        precondition(NiuCustomPresetStore.uniqueName(baseName: "城市通勤", existingNames: []) == "城市通勤")
        precondition(NiuCustomPresetStore.uniqueName(baseName: "城市通勤",
                                                      existingNames: ["城市通勤"]) == "城市通勤 2")
        precondition(NiuCustomPresetStore.uniqueName(baseName: "城市通勤",
                                                      existingNames: ["城市通勤", "城市通勤 2"]) == "城市通勤 3")
        let id1 = UUID().uuidString
        let id2 = UUID().uuidString
        let record1 = NiuCustomPresetRecord(
            id: id1, payload: decoded, basePresetRaw: NiuPreset.niuOS800x480.rawValue,
            aspectEnabled: true, aspectHorizontalPercent: 125, aspectVerticalPercent: 100,
            responseLogging: true, nxDirectStartupPolicyRaw: NiuNXDirectStartupPolicy.compatible.rawValue)
        var payload2 = decoded
        payload2.name = "通勤二"
        payload2.width = 568
        payload2.height = 320
        payload2.mode = "instrument"
        payload2.gop = 5
        let record2 = NiuCustomPresetRecord(
            id: id2, payload: payload2, basePresetRaw: NiuPreset.u3All2026.rawValue,
            aspectEnabled: false, aspectHorizontalPercent: 100, aspectVerticalPercent: 100,
            responseLogging: false, nxDirectStartupPolicyRaw: NiuNXDirectStartupPolicy.strict.rawValue)
        precondition(record2.dashboardAP == nil)
        var compatible = record2
        compatible.dashboardAP = true
        NiuCustomPresetStore.upsert(compatible, defaults: storeDefaults)
        precondition(NiuCustomPresetStore.record(id: id2, defaults: storeDefaults)?.dashboardAP == true)
        precondition(compatible.payload == record2.payload)
        NiuCustomPresetStore.remove(id: id2, defaults: storeDefaults)
        NiuCustomPresetStore.upsert(record1, defaults: storeDefaults)
        NiuCustomPresetStore.setSelectedID(id1, defaults: storeDefaults)
        precondition(NiuCustomPresetStore.load(defaults: storeDefaults) == [record1])
        precondition(NiuCustomPresetStore.activeRecord(defaults: storeDefaults) == record1)
        NiuCustomPresetStore.upsert(record2, defaults: storeDefaults)
        precondition(NiuCustomPresetStore.load(defaults: storeDefaults) == [record1, record2])
        precondition(NiuCustomPresetStore.record(id: id2, defaults: storeDefaults) == record2)
        var updated1 = record1
        updated1.payload.gop = 5
        updated1.payload.name = "城市通勤 2"
        NiuCustomPresetStore.upsert(updated1, defaults: storeDefaults)
        let reloaded = NiuCustomPresetStore.load(defaults: storeDefaults)
        precondition(reloaded.count == 2 && reloaded.first == updated1 && reloaded.last == record2)
        precondition(NiuCustomPresetStore.activeRecord(defaults: storeDefaults) == updated1)
        NiuCustomPresetStore.remove(id: id1, defaults: storeDefaults)
        precondition(NiuCustomPresetStore.selectedID(defaults: storeDefaults) == nil)
        precondition(NiuCustomPresetStore.activeRecord(defaults: storeDefaults) == nil)
        precondition(NiuCustomPresetStore.load(defaults: storeDefaults) == [record2])
        NiuCustomPresetStore.remove(id: id2, defaults: storeDefaults)
        precondition(NiuCustomPresetStore.load(defaults: storeDefaults).isEmpty)
        storeDefaults.set(Data("broken".utf8), forKey: NiuCustomPresetStore.listKey)
        precondition(NiuCustomPresetStore.load(defaults: storeDefaults).isEmpty)
        storeDefaults.set("not-a-uuid", forKey: NiuCustomPresetStore.selectedKey)
        precondition(NiuCustomPresetStore.selectedID(defaults: storeDefaults) == nil)
        storeDefaults.removePersistentDomain(forName: storeSuite)
    }

    private static func bleDirectOccupancy() {
        func ready(_ result: NiuBLEDirectPreflightResult) -> Bool {
            if case .ready = result { return true }
            return false
        }
        func idle(_ result: NiuBLEDirectPreflightResult) -> Bool {
            if case .idle = result { return true }
            return false
        }
        func unverified(_ result: NiuBLEDirectPreflightResult) -> Bool {
            if case .unverified = result { return true }
            return false
        }
        func occupied(_ result: NiuBLEDirectPreflightResult) -> Bool {
            if case .occupied = result { return true }
            return false
        }
        func refused(_ result: NiuBLEDirectPreflightResult) -> Bool {
            if case .refused = result { return true }
            return false
        }
        func cancelled(_ result: NiuBLEDirectPreflightResult) -> Bool {
            if case .cancelled = result { return true }
            return false
        }
        let readyField = projectionStatusField(address: [192, 168, 1, 50], tcp: 2, hotspot: 3)
        let idleField = projectionStatusField(address: [192, 168, 1, 50], tcp: 0, hotspot: 0)
        let failedField = projectionStatusField(address: [192, 168, 1, 50], tcp: 2, hotspot: 2)
        let joiningField = projectionStatusField(address: [192, 168, 1, 50], tcp: 1, hotspot: 3)
        let abnormalField = projectionStatusField(address: [192, 168, 1, 50], tcp: 3, hotspot: 3)
        let partialConnected = projectionStatusField(address: nil, tcp: 0, hotspot: 3)

        let readyResult = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: true, observation: .status(readyField))
        precondition(ready(readyResult) && !readyResult.blocksStartup && readyResult.allowsStartup)
        let idleResult = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: true, observation: .status(idleField))
        precondition(idle(idleResult) && !idleResult.blocksStartup && idleResult.allowsStartup)
        let busyNav = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: false, observation: .status(readyField))
        precondition(occupied(busyNav) && busyNav.blocksStartup && !busyNav.allowsStartup)
        let ble09 = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: true, observation: .wifiOccupied)
        precondition(occupied(ble09) && ble09.blocksStartup && !ble09.allowsStartup &&
                     ble09.message.contains("BLE 09") && ble09.message.contains("TCP 05/09"),
                     "BLE 09 must be a validated query result, not TCP 05/09 heartbeat")
        let ble06 = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: true, observation: .bluetoothOccupied)
        precondition(occupied(ble06) && ble06.blocksStartup &&
                     ble06.message.contains("BLE 06"),
                     "BLE 06 status must block as explicit bluetooth occupancy")
        let abnormal = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: true, observation: .abnormalCode(9))
        precondition(refused(abnormal) && abnormal.blocksStartup && !abnormal.allowsStartup)
        let cancelledResult = NiuBLEDirectPreflightResult.cancelled("cancelled")
        precondition(!cancelledResult.blocksStartup && !cancelledResult.allowsStartup,
                     "cancelled/stale preflight must abort without claiming occupancy/refusal")
        // Transitional/unknown status fields, historical hotspot failure, invalid
        // frames and missing replies are never explicit occupancy/refusal.
        let failed = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: true, observation: .status(failedField))
        precondition(unverified(failed) && !failed.blocksStartup && failed.allowsStartup)
        let joining = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: true, observation: .status(joiningField))
        precondition(unverified(joining) && !joining.blocksStartup && joining.allowsStartup)
        let unknownTCP = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: true, observation: .status(abnormalField))
        precondition(unverified(unknownTCP) && !unknownTCP.blocksStartup && unknownTCP.allowsStartup)
        let noData = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: true, observation: .noData)
        precondition(unverified(noData) && !noData.blocksStartup && noData.allowsStartup)
        let invalid = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: true, observation: .invalid)
        precondition(unverified(invalid) && !invalid.blocksStartup && invalid.allowsStartup)
        let incomplete = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: true, observation: .status(Data([1, 2])))
        precondition(unverified(incomplete) && !incomplete.blocksStartup && incomplete.allowsStartup)
        let partial = NiuBLEDirectOccupancyClassifier.classify(
            navigationIdle: true, observation: .status(partialConnected))
        precondition(unverified(partial) && !partial.blocksStartup && partial.allowsStartup)

        // Adapter uses only the NX read-only query channel; no dashboard prepare
        // write / credentials are issued, and concurrent probes do not write twice.
        let fake = FakeHotspotBusiness(network: false, status: readyField)
        let adapter = NiuHotspotAdapter(fake)
        adapter.setProjectionStatusHandler { _ in }
        var adapterResult: NiuBLEDirectPreflightResult?
        adapter.probeDirectStartupOccupancy(generation: 7) { adapterResult = $0 }
        precondition(adapterResult.map(ready) == true && fake.events == ["tcp1"],
                     "P2P probe must only use the verified read-only status query")
        fake.navigationIdle = false
        adapterResult = nil
        adapter.probeDirectStartupOccupancy(generation: 7) { adapterResult = $0 }
        precondition(adapterResult.map(occupied) == true && fake.events == ["tcp1"],
                     "busy navigation slot blocks without issuing a read/write")
        fake.navigationIdle = true
        adapterResult = nil
        adapter.probeDirectStartupOccupancy(generation: 8) { adapterResult = $0 }
        precondition(adapterResult.map(cancelled) == true && fake.events == ["tcp1"],
                     "stale generation aborts instead of continuing startup")
        fake.deferReads = true
        adapterResult = nil
        adapter.probeDirectStartupOccupancy(generation: 7) { adapterResult = $0 }
        precondition(adapterResult == nil && fake.events == ["tcp1", "tcp1"])
        var secondResult: NiuBLEDirectPreflightResult?
        adapter.probeDirectStartupOccupancy(generation: 7) { secondResult = $0 }
        precondition(secondResult.map(cancelled) == true && fake.events == ["tcp1", "tcp1"],
                     "concurrent probe must not issue another write or continue")
        fake.pendingDirectCompletion?(.status(readyField))
        precondition(adapterResult.map(ready) == true)
        fake.deferReads = false
        fake.directObservation = .wifiOccupied
        adapterResult = nil
        adapter.probeDirectStartupOccupancy(generation: 7) { adapterResult = $0 }
        precondition(adapterResult.map(occupied) == true &&
                     adapterResult?.message.contains("BLE 09") == true)
        fake.directObservation = .bluetoothOccupied
        adapterResult = nil
        adapter.probeDirectStartupOccupancy(generation: 7) { adapterResult = $0 }
        precondition(adapterResult.map(occupied) == true &&
                     adapterResult?.message.contains("BLE 06") == true)
        fake.directObservation = .abnormalCode(6)
        adapterResult = nil
        adapter.probeDirectStartupOccupancy(generation: 7) { adapterResult = $0 }
        precondition(adapterResult.map(refused) == true && adapterResult?.blocksStartup == true)
        fake.directObservation = .invalid
        adapterResult = nil
        adapter.probeDirectStartupOccupancy(generation: 7) { adapterResult = $0 }
        precondition(adapterResult.map(unverified) == true && adapterResult?.allowsStartup == true)
        // A session/generation change while the read is in flight aborts instead of continuing.
        fake.directObservation = nil
        fake.deferReads = true
        adapterResult = nil
        adapter.probeDirectStartupOccupancy(generation: 7) { adapterResult = $0 }
        fake.generation = 8
        fake.pendingDirectCompletion?(.status(readyField))
        precondition(adapterResult.map(cancelled) == true && adapterResult?.allowsStartup == false)

        // Host preflight cancellation / changed model, source or BLE binding rejects late callbacks.
        let epochA = UUID()
        let bindingA = NiuDirectStartupBLEBinding(sessionEpoch: epochA,
                                                  sourceGeneration: 7, sourceActivation: 1)
        let bindingOtherVehicle = NiuDirectStartupBLEBinding(sessionEpoch: UUID(),
                                                             sourceGeneration: 7, sourceActivation: 1)
        let bindingOtherSource = NiuDirectStartupBLEBinding(sessionEpoch: epochA,
                                                            sourceGeneration: 7, sourceActivation: 2)
        let directContext = NiuDirectStartupPreflightContext(
            model: .nxWindPro2026, linkMode: .wifiDirectP2P,
            projectionSource: "carPlay", binding: bindingA)
        let otherModelContext = NiuDirectStartupPreflightContext(
            model: .nxPro2025, linkMode: .wifiDirectP2P,
            projectionSource: "carPlay", binding: bindingA)
        let otherModeContext = NiuDirectStartupPreflightContext(
            model: .nxWindPro2026, linkMode: .instrumentWiFi,
            projectionSource: "carPlay", binding: bindingA)
        let otherVehicleContext = NiuDirectStartupPreflightContext(
            model: .nxWindPro2026, linkMode: .wifiDirectP2P,
            projectionSource: "carPlay", binding: bindingOtherVehicle)
        let otherSourceContext = NiuDirectStartupPreflightContext(
            model: .nxWindPro2026, linkMode: .wifiDirectP2P,
            projectionSource: "carPlay", binding: bindingOtherSource)
        let otherProjectionContext = NiuDirectStartupPreflightContext(
            model: .nxWindPro2026, linkMode: .wifiDirectP2P,
            projectionSource: "liveMap", binding: bindingA)
        let noBindingContext = NiuDirectStartupPreflightContext(
            model: .nxWindPro2026, linkMode: .wifiDirectP2P,
            projectionSource: "carPlay", binding: nil)
        var preflight = NiuDirectStartupPreflightState()
        precondition(preflight.begin(noBindingContext) == nil,
                     "preflight cannot start without verified BLE binding")
        let firstToken = preflight.begin(directContext)!
        precondition(preflight.isInFlight && preflight.begin(directContext) == nil,
                     "duplicate startup preflight must not start a second probe")
        precondition(!preflight.complete(token: UUID(), current: directContext))
        precondition(!preflight.complete(token: firstToken, current: otherModelContext))
        precondition(!preflight.complete(token: firstToken, current: otherModeContext))
        precondition(!preflight.complete(token: firstToken, current: otherVehicleContext))
        precondition(!preflight.complete(token: firstToken, current: otherSourceContext))
        precondition(!preflight.complete(token: firstToken, current: otherProjectionContext))
        precondition(!preflight.complete(token: firstToken, current: noBindingContext))
        precondition(preflight.isInFlight, "cross-model/mode/vehicle/source callback must not clear in-flight probe")
        preflight.cancel()
        precondition(!preflight.isInFlight &&
                     !preflight.complete(token: firstToken, current: directContext),
                     "cancelled probe must never resume startup")
        let secondToken = preflight.begin(directContext)!
        precondition(secondToken != firstToken && preflight.complete(token: secondToken, current: directContext))
        precondition(!preflight.isInFlight)

        // Watchdog fallback: same valid binding may degrade to unverified; any change cancels.
        let sameTimeout = NiuDirectStartupPreflightTimeoutPolicy.result(
            expected: directContext, current: directContext)
        precondition(unverified(sameTimeout) && sameTimeout.allowsStartup,
                     "same valid context may time out to unverified and keep manual network usable")
        for changed in [otherModelContext, otherModeContext, otherVehicleContext,
                        otherSourceContext, otherProjectionContext, noBindingContext] {
            let changedTimeout = NiuDirectStartupPreflightTimeoutPolicy.result(
                expected: directContext, current: changed)
            precondition(cancelled(changedTimeout) && !changedTimeout.allowsStartup &&
                         !changedTimeout.blocksStartup,
                         "changed or uncertain context must abort watchdog instead of allowing startup")
        }
    }

    private static func dashboardWiFiRepair() {
        precondition(NiuDashboardWiFiRepair.blockReason(running: false, waitingForNetwork: false,
                                                        independentCasting: false) == nil)
        precondition(NiuDashboardWiFiRepair.blockReason(running: true, waitingForNetwork: false,
                                                        independentCasting: false) != nil)
        precondition(NiuDashboardWiFiRepair.blockReason(running: false, waitingForNetwork: true,
                                                        independentCasting: false) != nil)
        precondition(NiuDashboardWiFiRepair.blockReason(running: false, waitingForNetwork: false,
                                                        independentCasting: true) != nil)
        // Independent local preview (not casting) is allowed to use the repair entry.
        precondition(NiuDashboardWiFiRepair.blockReason(running: false, waitingForNetwork: false,
                                                        independentCasting: false) == nil)
        let first = NiuDashboardWiFiRepair.firstConfirmationMessage(mode: .wifiDirectP2P)
        precondition(first.contains("停车") && first.contains("停止投屏") &&
                     !first.contains("当前不适用"))
        precondition(NiuDashboardWiFiRepair.finalConfirmationMessage.contains("不会自动重启"))
        let directSteps = NiuDashboardWiFiRepair.steps(mode: .wifiDirectP2P).joined(separator: "\n")
        precondition(directSteps.contains("官方小牛 App") && directSteps.contains("修复车辆 WiFi") &&
                     directSteps.contains("重新连接") && directSteps.contains("Wi-Fi 预设") &&
                     directSteps.contains("重新检查本机地址") && directSteps.contains("停车") &&
                     directSteps.contains("不会自动重启"))
        let instrumentSteps = NiuDashboardWiFiRepair.steps(mode: .instrumentWiFi).joined(separator: "\n")
        precondition(instrumentSteps.contains("系统重连已保存网络"))
        precondition(NiuWiFiRepairReconnect.validSavedSSID(
            mode: .instrumentWiFi, selection: .valid("Home"), presetExists: true,
            isOpen: false, passwordValid: true) == "Home")
        precondition(NiuWiFiRepairReconnect.validSavedSSID(
            mode: .joinedNetwork, selection: .valid("Office"), presetExists: true,
            isOpen: true, passwordValid: false) == "Office")
        precondition(NiuWiFiRepairReconnect.validSavedSSID(
            mode: .joinedNetwork, selection: .invalid("Old"), presetExists: true,
            isOpen: true, passwordValid: true) == nil)
        precondition(NiuWiFiRepairReconnect.validSavedSSID(
            mode: .instrumentWiFi, selection: .valid("Home"), presetExists: false,
            isOpen: true, passwordValid: true) == nil)
        precondition(NiuWiFiRepairReconnect.validSavedSSID(
            mode: .instrumentWiFi, selection: .valid("Home"), presetExists: true,
            isOpen: false, passwordValid: false) == nil)
        precondition(NiuWiFiRepairReconnect.validSavedSSID(
            mode: .wifiDirectP2P, selection: .valid("Home"), presetExists: true,
            isOpen: true, passwordValid: true) == nil)
        precondition(NiuWiFiRepairReconnect.validSavedSSID(
            mode: .phoneHotspot, selection: .valid("Home"), presetExists: true,
            isOpen: true, passwordValid: true) == nil)
        precondition(NiuWiFiRepairReconnect.validSavedSSID(
            mode: .instrumentWiFi, selection: .valid(NiuNetworkProfile.exampleSSID), presetExists: true,
            isOpen: true, passwordValid: true) == nil)
    }

    private static func responseFrame(type: UInt8, subtype: UInt8, sequence: UInt8,
                                      payload: [UInt8], checksumOverride: UInt16? = nil,
                                      tail: UInt8 = 0x96, lengthAdjust: Int = 0) -> Data {
        let wireLength = payload.count + 6 + lengthAdjust
        var frame = Data([0x5a, 0xa5,
                          UInt8((wireLength >> 8) & 0xff), UInt8(wireLength & 0xff),
                          type, subtype, sequence])
        frame.append(contentsOf: payload)
        let checksum = checksumOverride ?? NiuPacketBuilder.crc16(frame)
        frame.append(contentsOf: [UInt8((checksum >> 8) & 0xff), UInt8(checksum & 0xff)])
        frame.append(tail)
        return frame
    }

    private static func hasValidCRC(_ packet: Data) -> Bool {
        uint16(packet, at: packet.count - 3) == NiuPacketBuilder.crc16(packet.prefix(packet.count - 3))
    }


    private static func bluetoothServiceIdentification() {
        let prefix = "8ec94e30-f315-4f60-9fb8-838830da"
        let service = prefix + "ea51"
        let diagnostic = NiuBluetoothServiceIdentifier.photoDiagnostic(service: service,
            characteristics: [("8ec94e31-f315-4f60-9fb8-838830daea51", 16), ("private-id", 2)])
        precondition(diagnostic?.contains("8EC94E31…EA51/0x10") == true)
        precondition(diagnostic?.contains("private-id") == false)
        precondition(NiuBluetoothServiceIdentifier.photoDiagnostic(service: "unknown", characteristics: nil) == nil)
        let v10 = NiuBluetoothServiceIdentifier.match(serviceUUIDs: ["\(prefix)ea50"])
        precondition(v10?.protocolVersion == 10)
        precondition(v10?.serviceUUID == "\(prefix)ea50")
        let expectedV10Characteristics: [String] = [
            "8ec94e31-f315-4f60-9fb8-838830daea50",
            "8ec94e32-f315-4f60-9fb8-838830daea50"
        ]
        precondition((v10?.characteristicUUIDs ?? []) == expectedV10Characteristics)
        precondition(NiuBluetoothServiceIdentifier.match(serviceUUIDs: ["\(prefix)ea51"])?.protocolVersion == 20)
        precondition(NiuBluetoothServiceIdentifier.match(serviceUUIDs: ["\(prefix)ea52"])?.protocolVersion == 21)
        let expectedV21Characteristics: [String] = [
            "8ec94e31-f315-4f60-9fb8-838830daea52",
            "8ec94e32-f315-4f60-9fb8-838830daea52"
        ]
        precondition((NiuBluetoothServiceIdentifier.match(serviceUUIDs: ["\(prefix)ea52"])?.characteristicUUIDs ?? [])
                     == expectedV21Characteristics)
        precondition(NiuBluetoothServiceIdentifier.match(serviceUUIDs: [
            "\(prefix)ea52", "\(prefix)ea51", "\(prefix)ea50"
        ])?.protocolVersion == 10, "service priority must be 10 → 20 → 21")
        precondition(NiuBluetoothServiceIdentifier.match(serviceUUIDs: ["\(prefix)EA50".uppercased()])?.protocolVersion == 10)
        precondition(NiuBluetoothServiceIdentifier.match(serviceUUIDs: ["00001812-0000-1000-8000-00805f9b34fb"]) == nil,
                     "HID alone must not identify NIU")
        precondition(NiuBluetoothServiceIdentifier.match(serviceUUIDs: ["\(prefix)ea53"]) == nil,
                     "wrong service suffix must not match")

        guard let match = v10 else { preconditionFailure("missing v10 match") }
        precondition(NiuBluetoothServiceIdentifier.pairStatus(for: match, characteristicUUIDs: nil) == .notChecked)
        precondition(NiuBluetoothServiceIdentifier.pairStatus(
            for: match, characteristicUUIDs: match.characteristicUUIDs
        ) == .complete)
        precondition(NiuBluetoothServiceIdentifier.pairStatus(
            for: match, characteristicUUIDs: match.characteristicUUIDs.map { $0.uppercased() }
        ) == .complete)
        precondition(NiuBluetoothServiceIdentifier.pairStatus(
            for: match, characteristicUUIDs: [match.characteristicUUIDs[0]]
        ) == .missing)
        precondition(NiuBluetoothServiceIdentifier.pairStatus(
            for: match, characteristicUUIDs: [
                match.characteristicUUIDs[0],
                "8ec94e32-f315-4f60-9fb8-838830daea51"
            ]
        ) == .missing, "wrong characteristic suffix must be missing")
    }

    /// Exact notify/TX role resolution: unique service and UUIDs, required properties,
    /// duplicate/unrelated rejection and separate no-response capability.
    private static func bluetoothCharacteristicRoles() {
        let prefix = "8ec94e30-f315-4f60-9fb8-838830da"
        let suffix = "ea52"
        guard let match = NiuBluetoothServiceIdentifier.match(serviceUUIDs: ["\(prefix)\(suffix)"]) else {
            preconditionFailure("role match")
        }
        let notifyUUID = match.characteristicUUIDs[0]
        let transmitUUID = match.characteristicUUIDs[1]
        let wrongNotifyUUID = "8ec94e31-f315-4f60-9fb8-838830daea51"
        let unrelatedUUID = "8ec94e33-f315-4f60-9fb8-838830da\(suffix)"

        func descriptor(_ uuid: String,
                        _ properties: NiuBLECharacteristicProperties) -> NiuBLECharacteristicDescriptor {
            NiuBLECharacteristicDescriptor(uuid: uuid, properties: properties)
        }

        let resolved = NiuBLECharacteristicRoleResolver.resolve(
            match: match,
            exactServiceCount: 1,
            characteristics: [
                descriptor(notifyUUID.uppercased(), .notify),
                descriptor(transmitUUID, .write.union(.writeWithoutResponse)),
                descriptor(unrelatedUUID, .notify)
            ]
        )
        precondition(resolved.roles?.notifyUUID == notifyUUID)
        precondition(resolved.roles?.transmitUUID == transmitUUID)
        precondition(resolved.roles?.isSubscribable == true)
        precondition(resolved.roles?.isAcknowledgedWriteAvailable == true)
        precondition(resolved.roles?.isTransmitAvailable == true)

        let withoutResponse = NiuBLECharacteristicRoleResolver.resolve(
            match: match,
            exactServiceCount: 1,
            characteristics: [
                descriptor(notifyUUID, .notify),
                descriptor(transmitUUID, .writeWithoutResponse)
            ]
        )
        precondition(withoutResponse.roles?.transmitSupportsWrite == false)
        precondition(withoutResponse.roles?.transmitSupportsWriteWithoutResponse == true)
        precondition(withoutResponse.roles?.isTransmitAvailable == true)
        precondition(withoutResponse.roles?.isAcknowledgedWriteAvailable == false)

        precondition(NiuBLECharacteristicRoleResolver.resolve(
            match: match, exactServiceCount: 1,
            characteristics: [descriptor(transmitUUID, .write)]
        ) == .unavailable(.missingNotify))
        precondition(NiuBLECharacteristicRoleResolver.resolve(
            match: match, exactServiceCount: 1,
            characteristics: [
                descriptor(notifyUUID, .notify),
                descriptor(notifyUUID, .notify),
                descriptor(transmitUUID, .write)
            ]
        ) == .unavailable(.ambiguousNotify(2)))
        precondition(NiuBLECharacteristicRoleResolver.resolve(
            match: match, exactServiceCount: 1,
            characteristics: [
                descriptor(notifyUUID, .read),
                descriptor(transmitUUID, .write)
            ]
        ) == .unavailable(.notifyPropertyMissing))
        precondition(NiuBLECharacteristicRoleResolver.resolve(
            match: match, exactServiceCount: 1,
            characteristics: [descriptor(notifyUUID, .notify)]
        ) == .unavailable(.missingTransmit))
        precondition(NiuBLECharacteristicRoleResolver.resolve(
            match: match, exactServiceCount: 1,
            characteristics: [
                descriptor(notifyUUID, .notify),
                descriptor(transmitUUID, .write),
                descriptor(transmitUUID, .write)
            ]
        ) == .unavailable(.ambiguousTransmit(2)))
        precondition(NiuBLECharacteristicRoleResolver.resolve(
            match: match, exactServiceCount: 1,
            characteristics: [
                descriptor(notifyUUID, .notify),
                descriptor(transmitUUID, .read)
            ]
        ) == .unavailable(.transmitPropertyMissing))
        precondition(NiuBLECharacteristicRoleResolver.resolve(
            match: match, exactServiceCount: 1,
            characteristics: [
                descriptor(wrongNotifyUUID, .notify),
                descriptor(transmitUUID, .write)
            ]
        ) == .unavailable(.missingNotify))
        precondition(NiuBLECharacteristicRoleResolver.resolve(
            match: match, exactServiceCount: 2,
            characteristics: [
                descriptor(notifyUUID, .notify),
                descriptor(transmitUUID, .write)
            ]
        ) == .unavailable(.ambiguousService(2)))
        precondition(NiuBLECharacteristicRoleResolver.resolve(
            match: match, exactServiceCount: 0,
            characteristics: []
        ) == .unavailable(.serviceMissing))
        precondition(NiuBLECharacteristicRoleResolver.resolve(
            match: nil, exactServiceCount: 1,
            characteristics: []
        ) == .unavailable(.serviceMissing))
    }

    /// Explicit provider binding: readiness, peer, live epoch, protocol and MTU
    /// must all match; a writable observed limit must exist.
    private static func navigationBindingValidator() {
        guard let peer = UUID(uuidString: "00000000-0000-0000-0000-000000000001"),
              let otherPeer = UUID(uuidString: "00000000-0000-0000-0000-000000000002") else {
            preconditionFailure("binding UUIDs")
        }

        func ready(providerPeer: UUID,
                   providerReady: Bool = true,
                   providerEpoch: Int = 3,
                   providerProtocolVersion: Int = 21,
                   providerMTU: Int = 100,
                   maximumWriteLength: Int = 1) -> Bool {
            NiuBLENavigationBindingValidator.isReady(
                providerReady: providerReady,
                providerPeer: providerPeer,
                providerEpoch: providerEpoch,
                providerProtocolVersion: providerProtocolVersion,
                providerMTU: providerMTU,
                expectedPeer: peer,
                expectedEpoch: 3,
                expectedProtocolVersion: 21,
                maximumWriteLength: maximumWriteLength
            )
        }

        precondition(ready(providerPeer: peer))
        precondition(!ready(providerPeer: peer, providerReady: false))
        precondition(!ready(providerPeer: otherPeer))
        precondition(!ready(providerPeer: peer, providerEpoch: 2))
        precondition(!ready(providerPeer: peer, providerProtocolVersion: 20))
        precondition(!ready(providerPeer: peer, providerProtocolVersion: 99))
        precondition(!ready(providerPeer: peer, providerMTU: 22))
        precondition(!ready(providerPeer: peer, providerMTU: 518))
        precondition(ready(providerPeer: peer, providerMTU: 23))
        precondition(ready(providerPeer: peer, providerMTU: 517))
        precondition(!ready(providerPeer: peer, maximumWriteLength: 0))
    }

    /// Persistent BLE settings: defaults, ranges, independent fields and preview estimates.
    private static func bluetoothSettings() {
        // A stable GATT link survives backgrounding even when video goes over Wi-Fi.
        typealias Action = NiuBluetoothBackgroundAction
        for authorized in [false, true] {
            for streaming in [false, true] {
                precondition(Action.resolve(connected: true, pendingSetup: false, authorized: authorized,
                                            continuousProjection: streaming) ==
                             (authorized && streaming ? .continueProjection : .keepConnection))
                precondition(Action.resolve(connected: true, pendingSetup: true, authorized: authorized,
                                            continuousProjection: streaming) == .cancelPending)
                precondition(Action.resolve(connected: false, pendingSetup: false, authorized: authorized,
                                            continuousProjection: streaming) == .cancelPending)
            }
        }
        let base = NiuBluetoothSettings()
        precondition(base.preferAccountSummaryOnScanSave, "account summary preference must default on")
        precondition(NiuBLERowSwipePolicy.shouldBegin(dx: 30, dy: 4, vx: 0, vy: 0),
                     "horizontal preset swipe should still begin")
        precondition(!NiuBLERowSwipePolicy.shouldBegin(dx: 30, dy: 60, vx: 300, vy: 600),
                     "vertical scroll with slight horizontal drift must not open swipe actions")
        precondition(!NiuBLERowSwipePolicy.shouldBegin(dx: 20, dy: 20, vx: 200, vy: 200),
                     "diagonal drag must not open swipe actions")
        precondition(NiuBLERowSwipePolicy.isVerticalDominant(dx: 10, dy: 30),
                     "vertical movement mid-gesture must cancel swipe opening")
        precondition(!NiuBLERowSwipePolicy.isVerticalDominant(dx: 30, dy: 10),
                     "horizontal movement must remain a swipe")
        precondition(NiuBluetoothPresetListPolicy.showsUnsavedBoundVehicle(
            boundDigest: "AA", savedDigests: []),
            "deleted saved preset leaves only the unsaved bound vehicle row outside Saved")
        precondition(!NiuBluetoothPresetListPolicy.showsUnsavedBoundVehicle(
            boundDigest: "AA", savedDigests: ["AA"]),
            "saved bound preset must not duplicate in the current-vehicle section")
        precondition(!NiuBluetoothPresetListPolicy.showsUnsavedBoundVehicle(
            boundDigest: nil, savedDigests: []))
        precondition(!NiuBluetoothPresetListPolicy.showsUnsavedBoundVehicle(
            boundDigest: "", savedDigests: []))
        precondition(NiuBLEPresetSaveNamePolicy.name(advertisedName: "NIU Link 041C",
                                                    accountVehicleLabel: "黑牛 · NX 顶配版 传奇黑 · SN …ZH3W",
                                                    preferAccountSummary: true,
                                                    isCurrentVehicleBound: true)
            == "黑牛 · NX 顶配版 传奇黑 · SN …ZH3W")
        precondition(NiuBLEPresetSaveNamePolicy.name(advertisedName: "NIU Link 041C",
                                                    accountVehicleLabel: "黑牛 · NX 顶配版 传奇黑 · SN …ZH3W",
                                                    preferAccountSummary: false,
                                                    isCurrentVehicleBound: true) == "NIU Link 041C")
        precondition(NiuBLEPresetSaveNamePolicy.name(advertisedName: "NIU Link 041C",
                                                    accountVehicleLabel: "黑牛 · NX 顶配版 传奇黑 · SN …ZH3W",
                                                    preferAccountSummary: true,
                                                    isCurrentVehicleBound: false) == "NIU Link 041C")
        precondition(base.scanDurationSeconds == 12)
        precondition(base.connectTimeoutSeconds == 12)
        precondition(base.discoveryTimeoutSeconds == 8)
        precondition(base.maximumDevices == 40)
        precondition(base.jpegWidth == 345)
        precondition(base.jpegHeight == 255)
        precondition(base.firstJPEGQuality == 50)
        precondition(base.subsequentJPEGQuality == 70)
        precondition(base.minimumImageLength == 2048)
        precondition(base.slowRefreshMilliseconds == 2000)
        precondition(base.fastRefreshMilliseconds == 3000)
        precondition(base.busyTimeoutMilliseconds == 4000)
        precondition(base.protocolVersion == .auto)
        precondition(base.mtu == 100)
        precondition(base.payloadLimit == 0)
        precondition(base.ackGroupSize == 30)
        precondition(base.validate().isValid)
        precondition(base.protocolMTUBudget(protocolVersion: 21) == 82)
        precondition(base.effectivePayloadLimit(detectedVersion: nil) == 82)
        precondition(base.resolvedProtocolVersion(detectedVersion: 20) == 20)
        precondition(base.protocolVersionDescription(detectedVersion: nil) == "自动（示例 21）")

        var manual = base
        manual.protocolVersion = .v10
        precondition(manual.resolvedProtocolVersion(detectedVersion: 21) == 10)
        precondition(manual.protocolVersionDescription(detectedVersion: 21) == "手动 10")

        var smallMTU = manual
        smallMTU.mtu = 23
        smallMTU.protocolVersion = .v21
        precondition(smallMTU.protocolMTUBudget(protocolVersion: 21) == 8)
        precondition(smallMTU.effectivePayloadLimit(detectedVersion: nil) == 8)
        smallMTU.payloadLimit = 100
        precondition(smallMTU.effectivePayloadLimit(detectedVersion: nil) == 8,
                     "manual payload must be capped by protocol/MTU budget")
        precondition(smallMTU.payloadLimit == 100, "manual payload must not be overwritten")
        manual.protocolVersion = .v21
        manual.mtu = 517
        manual.payloadLimit = 506
        precondition(manual.protocolMTUBudget(protocolVersion: 21) == 494)
        precondition(manual.effectivePayloadLimit(detectedVersion: nil) == 494)
        manual.payloadLimit = 20
        precondition(manual.effectivePayloadLimit(detectedVersion: nil) == 20)

        let estimate = base.previewEstimate(byteCount: 30 * 82, detectedVersion: nil)
        precondition(estimate.chunkCount == 30 && estimate.ackGroupCount == 1)
        precondition(base.previewEstimate(byteCount: 30 * 82 + 1, detectedVersion: nil).ackGroupCount == 2)
        precondition(base.previewEstimate(byteCount: 61 * 82, detectedVersion: nil).ackGroupCount == 3)
        precondition(estimate.metadataByteCount == 12)
        precondition(estimate.slowRefreshMilliseconds == 2000)
        precondition(estimate.fastRefreshMilliseconds == 3000)
        precondition(estimate.busyTimeoutMilliseconds == 4000)
        precondition(base.previewEstimate(byteCount: 2047, detectedVersion: nil).isSkipped)
        precondition(!base.previewEstimate(byteCount: 2048, detectedVersion: nil).isSkipped)

        // Every numeric field is independent.
        for field in NiuBluetoothSettings.numericFields {
            var changed = base
            let newValue = field == .payloadLimit ? 100 : (field.range?.lowerBound ?? 0)
            changed.setValue(newValue, for: field)
            precondition(changed.value(for: field) == newValue)
            for other in NiuBluetoothSettings.numericFields where other != field {
                precondition(changed.value(for: other) == base.value(for: other))
            }
        }
        var protocolChanged = base
        protocolChanged.protocolVersion = .v20
        for field in NiuBluetoothSettings.numericFields {
            precondition(protocolChanged.value(for: field) == base.value(for: field))
        }

        var invalid = base
        invalid.scanDurationSeconds = 2
        invalid.jpegWidth = 63
        invalid.firstJPEGQuality = 0
        invalid.mtu = 22
        invalid.payloadLimit = 507
        invalid.ackGroupSize = 0
        let validation = invalid.validate()
        precondition(!validation.isValid)
        precondition(validation.error(for: .scanDuration) != nil)
        precondition(validation.error(for: .jpegWidth) != nil)
        precondition(validation.error(for: .payloadLimit) != nil)
        precondition(validation.error(for: .ackGroupSize) != nil)

        var customized = base
        customized.scanDurationSeconds = 30
        customized.connectTimeoutSeconds = 20
        customized.discoveryTimeoutSeconds = 15
        customized.maximumDevices = 80
        customized.jpegWidth = 640
        customized.jpegHeight = 480
        customized.firstJPEGQuality = 40
        customized.subsequentJPEGQuality = 85
        customized.minimumImageLength = 4096
        customized.slowRefreshMilliseconds = 1500
        customized.fastRefreshMilliseconds = 2500
        customized.busyTimeoutMilliseconds = 5000
        customized.protocolVersion = .v20
        customized.mtu = 185
        customized.payloadLimit = 150
        customized.ackGroupSize = 21
        customized.preferAccountSummaryOnScanSave = false
        let suite = "CarWithin.NiuBluetoothSettingsSmoke"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("settings defaults") }
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        customized.save(defaults: defaults)
        precondition(NiuBluetoothSettings.load(defaults: defaults) == customized)
        NiuBluetoothSettings.setPreferAccountSummaryOnScanSave(false, defaults: defaults)
        let helperRestored = NiuBluetoothSettings.load(defaults: defaults)
        precondition(!helperRestored.preferAccountSummaryOnScanSave)
        precondition(helperRestored.scanDurationSeconds == 30 && helperRestored.jpegWidth == 640,
                     "toggling account summary preference must keep other saved values")
        NiuBluetoothSettings.setPreferAccountSummaryOnScanSave(true, defaults: defaults)
        precondition(NiuBluetoothSettings.load(defaults: defaults).preferAccountSummaryOnScanSave)
        defaults.set("bad", forKey: NiuBluetoothSettings.key(for: .scanDuration))
        defaults.set(1000, forKey: NiuBluetoothSettings.key(for: .connectTimeout))
        defaults.set(507, forKey: NiuBluetoothSettings.key(for: .payloadLimit))
        defaults.set(999, forKey: NiuBluetoothSettings.key(for: .protocolVersion))
        let restored = NiuBluetoothSettings.load(defaults: defaults)
        precondition(restored.scanDurationSeconds == 12)
        precondition(restored.connectTimeoutSeconds == 12)
        precondition(restored.payloadLimit == 0)
        precondition(restored.protocolVersion == .auto)
    }

    /// Decoded `db_wifi_projection_info` gate: ready generation, connected
    /// hotspot, ready TCP, valid non-self address and a matching local subnet.
    private static func wifiProjectionGate() {
        let locals = ["192.168.1.20"]
        let ready = NiuWiFiProjectionInfo(serverIPv4: "192.168.1.50",
                                          hotspotState: .connected,
                                          tcpReady: true)
        precondition(NiuWiFiProjectionGate.validate(info: ready,
                                                    providerReady: true,
                                                    generation: 7,
                                                    expectedGeneration: 7,
                                                    mode: .phoneHotspot,
                                                    localAddresses: locals)
                        == .usable(server: "192.168.1.50"))
        precondition(NiuWiFiProjectionGate.validate(info: ready,
                                                    providerReady: true,
                                                    generation: 8,
                                                    expectedGeneration: 7,
                                                    mode: .phoneHotspot,
                                                    localAddresses: locals)
                        == .rejected(.staleGeneration),
                       "stale vehicle session must be rejected")
        precondition(NiuWiFiProjectionGate.validate(info: NiuWiFiProjectionInfo(serverIPv4: "192.168.1.20",
                                                                                hotspotState: .connected,
                                                                                tcpReady: true),
                                                    providerReady: true,
                                                    generation: 7,
                                                    expectedGeneration: 7,
                                                    mode: .phoneHotspot,
                                                    localAddresses: locals)
                        == .rejected(.selfAddress))
        precondition(NiuWiFiProjectionGate.validate(info: NiuWiFiProjectionInfo(serverIPv4: "0.0.0.0",
                                                                                hotspotState: .connected,
                                                                                tcpReady: true),
                                                    providerReady: true,
                                                    generation: 7,
                                                    expectedGeneration: 7,
                                                    mode: .joinedNetwork,
                                                    localAddresses: locals)
                        == .rejected(.invalidAddress(.unspecified)))
        precondition(NiuWiFiProjectionGate.validate(info: NiuWiFiProjectionInfo(serverIPv4: "10.9.9.9",
                                                                                hotspotState: .connected,
                                                                                tcpReady: true),
                                                    providerReady: true,
                                                    generation: 7,
                                                    expectedGeneration: 7,
                                                    mode: .phoneHotspot,
                                                    localAddresses: locals)
                        == .rejected(.foreignSubnet(local: ["192.168.1.20"], target: "10.9.9.9")))
        precondition(NiuWiFiProjectionGate.validate(info: NiuWiFiProjectionInfo(serverIPv4: "192.168.1.50",
                                                                                hotspotState: .connecting,
                                                                                tcpReady: true),
                                                    providerReady: true,
                                                    generation: 7,
                                                    expectedGeneration: 7,
                                                    mode: .phoneHotspot,
                                                    localAddresses: locals)
                        == .rejected(.notConnected(.connecting)),
                       "a connecting hotspot is not confirmed ready")
        precondition(NiuWiFiProjectionGate.validate(info: ready,
                                                    providerReady: true,
                                                    generation: 7,
                                                    expectedGeneration: 7,
                                                    mode: .instrumentWiFi,
                                                    localAddresses: locals)
                        == .rejected(.modeNotSupported(.instrumentWiFi)))
        precondition(NiuWiFiProjectionGate.validate(info: ready,
                                                    providerReady: false,
                                                    generation: 7,
                                                    expectedGeneration: 7,
                                                    mode: .phoneHotspot,
                                                    localAddresses: locals)
                        == .rejected(.providerNotReady))
        precondition(NiuWiFiProjectionGate.validate(info: nil,
                                                    providerReady: true,
                                                    generation: 7,
                                                    expectedGeneration: 7,
                                                    mode: .phoneHotspot,
                                                    localAddresses: locals)
                        == .rejected(.missingAddress))
    }

    /// Projection status field decoding, hotspot mapping and the read-only
    /// coordinator state machine with a local fake provider only.
    private static func projectionSessionCoordinator() {
        precondition(NiuHotspotState.decode(0) == .disconnected)
        precondition(NiuHotspotState.decode(1) == .connecting)
        func preflight(_ tags: [UInt8]) -> NiuProjectionStatusDecoder.HotspotPreflight {
            NiuProjectionStatusDecoder.preflight(Data([78,87,0] + tags + [UInt8](repeating: 0, count: 37 - tags.count)))
        }
        precondition(preflight([2,0,3,0]) == .submit)
        precondition(preflight([3,1]) == .observe)
        precondition(preflight([2,1,3,3]) == .observe)
        // Existing TCP=2 service is read-only reuse, not a new hotspot submission.
        precondition(preflight([2,2,3,3]) == .reuse)
        precondition(preflight([1,10,1,1,7,2,2,3,3]) == .reuse)
        precondition(preflight([3,3,0,1]) == .reject)
        precondition(preflight([2,9,3,3]) == .reject)
        precondition(preflight([2,0,3,0,3,1]) == .reject)

        // AP pre-read: explicit idle (TCP=0, hotspot=0) may submit even without IP;
        // failed hotspot 2, malformed addresses, missing/unknown/conflicting states
        // must never be treated as idle or as an accepted hotspot request.
        let idleNoIP = projectionStatusField(address: nil, tcp: 0, hotspot: 0)
        precondition(NiuProjectionStatusDecoder.preflight(idleNoIP) == .submit)
        // Android alignment: 0.0.0.0 is an unassigned-IP sentinel only for
        // explicit idle (TCP=0, hotspot=0), never a reusable address.
        precondition(NiuProjectionStatusDecoder.preflight(
            projectionStatusField(address: [0, 0, 0, 0], tcp: 0, hotspot: 0)) == .submit)
        precondition(NiuProjectionStatusDecoder.preflight(
            projectionStatusField(address: [0, 0, 0, 0], tcp: 2, hotspot: 0)) == .reject,
            "0.0.0.0 sentinel must never authorize TCP reuse")
        precondition(NiuProjectionStatusDecoder.preflight(
            projectionStatusField(address: [0, 0, 0, 0], tcp: 0, hotspot: 3)) == .reject)
        precondition(NiuProjectionStatusDecoder.preflight(
            projectionStatusField(address: nil, tcp: 0, hotspot: 2)) == .reject,
            "hotspot failure must never look like explicit idle")
        precondition(NiuProjectionStatusDecoder.preflight(
            projectionStatusField(address: [192, 168, 1, 50], tcp: 2, hotspot: 2)) == .reject,
            "failed hotspot rejects AP TCP=2 reuse")
        precondition(NiuProjectionStatusDecoder.preflight(
            projectionStatusField(address: nil, tcp: 2, hotspot: 0)) == .reuse,
            "AP TCP=2 without IP is only read-only service evidence")
        precondition(NiuProjectionStatusDecoder.preflight(
            projectionStatusField(address: nil, tcp: 2, hotspot: 3)) == .reuse)
        let tcpOnlyPartial = Data([78, 87, 0, 2, 2]) + Data(repeating: 0, count: 35)
        precondition(NiuProjectionStatusDecoder.preflight(tcpOnlyPartial) == .reuse)
        precondition(NiuProjectionStatusDecoder.preflight(
            projectionStatusField(address: [192, 168, 1, 50], tcp: 2, hotspot: 9)) == .reject,
            "unknown hotspot value is not reusable")
        let rejectedAddresses: [[UInt8]] = [[127, 0, 0, 1], [224, 0, 0, 1], [169, 254, 1, 1], [255, 255, 255, 255]]
        for rejectedAddress in rejectedAddresses {
            precondition(NiuProjectionStatusDecoder.preflight(
                projectionStatusField(address: rejectedAddress, tcp: 0, hotspot: 0)) == .reject,
                "loopback/multicast/link-local/broadcast addresses stay rejected")
        }
        guard case .failure(.invalidAddress) = NiuProjectionStatusDecoder.decodePartial(
            projectionStatusField(address: [0, 0, 0, 0], tcp: 0, hotspot: 0)) else {
            preconditionFailure("0.0.0.0 sentinel must never decode as a reusable address")
        }
        let missingHotspot = Data([78, 87, 0, 2, 0]) + Data(repeating: 0, count: 35)
        let missingTCP = Data([78, 87, 0, 3, 0]) + Data(repeating: 0, count: 35)
        precondition(NiuProjectionStatusDecoder.preflight(missingHotspot) == .reject)
        precondition(NiuProjectionStatusDecoder.preflight(missingTCP) == .reject)
        var paddingIdle = idleNoIP
        paddingIdle[39] = 1
        precondition(NiuProjectionStatusDecoder.preflight(paddingIdle) == .reject,
                     "preflight must finish full structural validation before deciding")
        precondition(NiuProjectionStatusDecoder.preflight(
            projectionStatusField(address: nil, tcp: 0, hotspot: 0, duplicateTCP: true)) == .reject)
        let extendedPhoneField = Data([UInt8](arrayLiteral: 78, 87, 1, 1, 10, 0, 0, 2, 7, 1) + [UInt8](repeating: 0, count: 30))
        precondition(NiuProjectionStatusDecoder.preflight(extendedPhoneField) == .reject)
        let phoneCandidate = try? NiuProjectionStatusDecoder.decode(
            extendedPhoneField, allowMissingPhoneTCP: true, onProgress: { _ in }).get()
        precondition(phoneCandidate?.serverIPv4 == "10.0.0.2" && phoneCandidate?.tcpStatusRaw == nil)
        var idleCallbacks = 0
        _ = NiuProjectionStatusDecoder.decode(
            projectionStatusField(address: nil, tcp: 0, hotspot: 2),
            onIdle: { idleCallbacks += 1 }, onProgress: { _ in })
        precondition(idleCallbacks == 0, "hotspot=2 is failure, not idle")
        _ = NiuProjectionStatusDecoder.decode(idleNoIP,
                                              onIdle: { idleCallbacks += 1 },
                                              onProgress: { _ in })
        precondition(idleCallbacks == 1)

        // Dashboard prepare decision: only explicit idle submits; observing/reusing
        // are read-only, acknowledged for polling, never auto-approved or auto-started.
        precondition(NiuDashboardPrepareDecision.decide(.submit) == .submit)
        precondition(NiuDashboardPrepareDecision.decide(.observe) == .observe)
        precondition(NiuDashboardPrepareDecision.decide(.reuse) == .reuse)
        precondition(NiuDashboardPrepareDecision.decide(.reject) == .reject)
        for reply in [NiuNetworkReply.observing, .reusing] {
            precondition(reply.decision(for: .instrumentWiFi) == .observing)
            precondition(!reply.decision(for: .instrumentWiFi).mayAutoStartAfterReady)
            precondition(NiuProvisioningBlockReason.from(reply: reply, mode: .instrumentWiFi) == .some(.observing))
            let apAttempt = NiuNetworkSetupAttempt(mode: .instrumentWiFi, generation: 20)
            precondition(apAttempt.request(nil, active: 20) != nil)
            precondition(apAttempt.accept(reply, active: 20))
            precondition(apAttempt.acknowledged && !apAttempt.startApproved)
            precondition(!apAttempt.claimStart())
            precondition(!apAttempt.accept(.dashboardRequested, active: 20))
        }
        precondition(NiuNetworkReply.dashboardRequested.decision(for: .instrumentWiFi) == .accepted)
        precondition(NiuNetworkReply.dashboardRequested.decision(for: .instrumentWiFi).mayAutoStartAfterReady)

        // External submit keeps the old strict reuse condition: only a complete
        // connected snapshot with valid IP + TCP=2 may reply reusing/auto-start.
        precondition(NiuExternalNetworkPreflightDecision.decide(.submit, strictReportsReady: false) == .submit)
        precondition(NiuExternalNetworkPreflightDecision.decide(.observe, strictReportsReady: false) == .observe)
        precondition(NiuExternalNetworkPreflightDecision.decide(.reject, strictReportsReady: false) == .reject)
        precondition(NiuExternalNetworkPreflightDecision.decide(.reuse, strictReportsReady: true) == .reuse)
        precondition(NiuExternalNetworkPreflightDecision.decide(.reuse, strictReportsReady: false) == .observe,
                     "partial TCP=2 without full snapshot only observes/writes nothing")
        let externalAPReadyNoIP = projectionStatusField(address: nil, tcp: 2, hotspot: 3)
        precondition(NiuProjectionStatusDecoder.preflight(externalAPReadyNoIP) == .reuse)
        precondition(NiuExternalNetworkPreflightDecision.decide(
            NiuProjectionStatusDecoder.preflight(externalAPReadyNoIP),
            strictReportsReady: false) == .observe,
            "external TCP=2 without IP must stay observe-only and never auto-start")
        precondition(!NiuNetworkReply.observing.decision(for: .joinedNetwork).mayAutoStartAfterReady)
        precondition(!NiuNetworkReply.observing.decision(for: .phoneHotspot).mayAutoStartAfterReady)
        precondition(NiuHotspotState.decode(2) == .failed)
        precondition(NiuHotspotState.decode(3) == .connected)
        precondition(NiuHotspotState.decode(4) == .unknown)
        precondition(NiuHotspotState.decode(255) == .unknown)

        // Unordered tags: hotspot first, then address, TCP and one ignored value.
        let valid = projectionStatusField(address: [192, 168, 1, 50],
                                          tcp: 9,
                                          hotspot: 3,
                                          ignored: [4])
        var idleCount = 0
        var disconnected = Data([78,87,0,2,0,3,0]) + Data(repeating: 0, count: 33)
        _ = NiuProjectionStatusDecoder.decode(disconnected, onIdle: { idleCount += 1 }, onProgress: { _ in })
        disconnected[7] = 3
        _ = NiuProjectionStatusDecoder.decode(disconnected, onIdle: { idleCount += 1 }, onProgress: { _ in })
        precondition(idleCount == 1, "idle preflight without IP requires TCP=0 and hotspot=0")
        guard case .success(let snapshot) = NiuProjectionStatusDecoder.decode(valid) else {
            preconditionFailure("valid projection status must decode")
        }
        precondition(snapshot.serverIPv4 == "192.168.1.50")
        precondition(snapshot.tcpStatusRaw == 9 && !snapshot.reportsTCPReady)
        var connectedWithoutTCP = Data([78, 87, 0, 1, 10, 0, 0, 5, 3, 3])
        connectedWithoutTCP.append(Data(repeating: 0, count: 30))
        precondition(NiuProjectionStatusDecoder.decode(connectedWithoutTCP) == .failure(.missingRequiredField))
        let candidate = try! NiuProjectionStatusDecoder.decode(connectedWithoutTCP, allowMissingPhoneTCP: true,
                                                               onProgress: { _ in }).get()
        precondition(candidate.tcpStatusRaw == nil && !candidate.reportsTCPReady)
        let addressOnly = Data(connectedWithoutTCP.prefix(8)) + Data(repeating: 0, count: 32)
        let probeOnly = try! NiuProjectionStatusDecoder.decode(addressOnly, allowMissingPhoneTCP: true,
                                                               onProgress: { _ in }).get()
        precondition(probeOnly.serverIPv4 == "10.0.0.5" && probeOnly.hotspotState == .unknown)
        precondition(!probeOnly.reportsTCPReady)
        precondition(NiuProjectionStatusDecoder.decode(addressOnly) == .failure(.missingRequiredField))
        for value: UInt8 in [0, 1, 2, 3, 9, 255] {
            for network: UInt8 in [0, 1, 2, 3, 255] {
                let probe = projectionStatusField(address: [10, 1, 2, 3], tcp: value, hotspot: network, ignored: [])
                let decoded = try! NiuProjectionStatusDecoder.decode(probe).get()
                precondition(decoded.reportsTCPReady == (value == 2 && network == 3))
            }
        }
        let fieldHex = valid.map { String(format: "%02x", $0) }.joined()
        let envelope = try! JSONSerialization.data(withJSONObject: ["db_wifi_projection_info": fieldHex])
        precondition(NiuProjectionStatusDecoder.field(from: envelope) == valid)
        precondition(NiuProjectionStatusDecoder.field(from: Data(fieldHex.utf8)) == valid)
        precondition(NiuProjectionStatusDecoder.field(from: Data("{}".utf8)) == nil)
        precondition(NiuProjectionStatusDecoder.field(from: Data("4e57".utf8)) == Data())
        precondition(snapshot.hotspotState == .connected)
        precondition(snapshot.ignoredFieldCount == 1)

        let unordered = projectionStatusField(address: [10, 0, 0, 5],
                                              tcp: 1,
                                              hotspot: 3,
                                              ignored: [5, 6],
                                              order: [3, 6, 1, 4, 2, 5])
        precondition((try? NiuProjectionStatusDecoder.decode(unordered).get())?.serverIPv4 == "10.0.0.5",
                     "tag order must not matter")

        let duplicate = projectionStatusField(address: [192, 168, 1, 50],
                                              tcp: 9,
                                              hotspot: 3,
                                              duplicateTCP: true)
        precondition(NiuProjectionStatusDecoder.decode(duplicate)
                        == .failure(.duplicateTag(2)))

        let unknownTag = projectionStatusField(address: [192, 168, 1, 50],
                                               tcp: 9,
                                               hotspot: 3,
                                               extraTag: 7)
        precondition(NiuProjectionStatusDecoder.decode(unknownTag)
                        == .failure(.unknownTag(7)))

        var nonzeroPadding = valid
        nonzeroPadding[39] = 1
        precondition(NiuProjectionStatusDecoder.decode(nonzeroPadding)
                        == .failure(.nonzeroPadding))

        let missingAddress = projectionStatusField(address: nil, tcp: 9, hotspot: 3)
        precondition(NiuProjectionStatusDecoder.decode(missingAddress)
                        == .failure(.missingRequiredField))

        var shortField = valid
        shortField.removeLast()
        precondition(NiuProjectionStatusDecoder.decode(shortField)
                        == .failure(.invalidLength(39)))

        var badPrefix = valid
        badPrefix[0] = 0x00
        precondition(NiuProjectionStatusDecoder.decode(badPrefix)
                        == .failure(.invalidPrefix))

        let zeroAddress = projectionStatusField(address: [0, 0, 0, 0], tcp: 9, hotspot: 3)
        precondition(NiuProjectionStatusDecoder.decode(zeroAddress)
                        == .failure(.invalidAddress))

        let coordinator = NiuProjectionSessionCoordinator()
        precondition(coordinator.state == .missingProvider)
        precondition(!coordinator.projectionInfoReady)
        precondition(coordinator.currentWiFiProjectionInfo() == nil)
        let infoSource: NiuWiFiProjectionInfoSource = coordinator
        precondition(infoSource.projectionConnectionGeneration == 0)

        let inactive = FakeProjectionSource(generation: 0, active: false)
        coordinator.activate(provider: inactive, mode: .phoneHotspot,
                             localAddresses: ["192.168.1.20"])
        precondition(coordinator.state == .disconnected,
                     "a zero generation is never a session")

        let source = FakeProjectionSource(generation: 7)
        coordinator.activate(provider: source, mode: .phoneHotspot,
                             localAddresses: ["192.168.1.20"])
        precondition(coordinator.state == .waitingForNetwork)
        precondition(coordinator.projectionConnectionGeneration == 7)
        precondition(NiuNetworkWaitRoute.hotspot.budget == 20)
        precondition(NiuNetworkWaitRoute.hotspot.delay(first: true) == 1)
        precondition(NiuNetworkWaitRoute.tcp.budget == 30)
        precondition(NiuNetworkWaitRoute.tcp.delay(first: true) == 2)
        precondition(NiuNetworkWaitRoute.tcp.delay(first: false) == 0.5)
        precondition(NiuNetworkWaitRoute.phoneHotspotCompatibility.budget == 18)
        precondition(NiuNetworkWaitRoute.phoneHotspotCompatibility.delay(first: true) == 1)
        precondition(NiuNetworkWaitRoute.phoneHotspotCompatibility.delay(first: false) == 1)
        let named = Data(#"{"db_wifi_projection_info":{"tcpServreIP":"192.168.1.50","tcpServerStatus":2,"hotspotConnectionStatus":3}}"#.utf8)
        source.emit(named)
        precondition(coordinator.state == .usable(server: "192.168.1.50"))
        source.emit(Data(#"{"db_wifi_projection_info":{"tcpServerStatus":2,"hotspotConnectionStatus":3}}"#.utf8))
        precondition(coordinator.state == .waitingForTCP && coordinator.currentWiFiProjectionInfo() == nil)
        source.emit(Data(#"{"db_wifi_projection_info":{"tcpServreIP":"192.168.1.50","tcpServerIP":"192.168.1.51","tcpServerStatus":2,"hotspotConnectionStatus":3}}"#.utf8))
        precondition(!coordinator.projectionInfoReady)
        for network in [false, true] {
            let link = FakeHotspotBusiness(network: network, status: named)
            let adapter = NiuHotspotAdapter(link)
            let session = NiuProjectionSessionCoordinator()
            session.activate(provider: adapter, mode: .phoneHotspot, localAddresses: ["192.168.1.20"])
            precondition(adapter.supportsSetup(.joinedNetwork) == network)
            let request = NiuNetworkRequest.joinPhoneHotspot(NiuNetworkProfile(ssid: "lab", password: "test-only"))
            var accepted = false
            adapter.submitNetwork(request, generation: 7) { if case .accepted = $0 { accepted = true } }
            precondition(accepted && !session.projectionInfoReady)
            adapter.refreshNetworkStatus(generation: 7)
            precondition(session.projectionInfoReady && adapter.networkStatusRevision == 1)
            precondition(link.events == (network ? ["vehicle", "hotspot"] : ["phone1", "tcp1"]))
            link.generation = 8
            adapter.refreshNetworkStatus(generation: 7)
            precondition(link.events.count == 2 && !session.projectionInfoReady)
        }
        do {
            // FX Pro 2025 phone-hotspot compatibility: selected at
            // request time, fixed compatibility route for both capability
            // values, stale generation rejected, manual/legacy modes untouched.
            let profile = NiuNetworkProfile(ssid: "lab", password: "test-only")
            let compatStatus = projectionStatusField(address: [192, 168, 5, 50], tcp: 2, hotspot: 3)
            for network in [false, true] {
                let link = FakeHotspotBusiness(network: network, status: compatStatus, compatibility: true)
                let adapter = NiuHotspotAdapter(link)
                let session = NiuProjectionSessionCoordinator()
                session.activate(provider: adapter, mode: .phoneHotspot,
                                 localAddresses: ["192.168.5.1"])
                precondition(adapter.supportsSetup(.phoneHotspot))
                var accepted = false
                adapter.submitNetwork(.joinPhoneHotspot(profile), generation: 7) { reply in
                    if case .accepted = reply { accepted = true }
                }
                precondition(accepted && adapter.isPhoneHotspotCompatibilityAttempt)
                precondition(adapter.networkWaitRoute == .phoneHotspotCompatibility)
                precondition(adapter.networkWaitRoute.budget == 18 &&
                             adapter.networkWaitRoute.delay(first: true) == 1 &&
                             adapter.networkWaitRoute.delay(first: false) == 1)
                // Selection is locked to this attempt at request time.
                link.supportsPhoneHotspotCompatibility = false
                adapter.refreshNetworkStatus(generation: 7)
                precondition(link.events == ["compat", "compatRead"])
                precondition(adapter.dashboardTCPReady && adapter.dashboardServerIPv4 == "192.168.5.50")
                precondition(session.projectionInfoReady)
                let revisions = adapter.networkStatusRevision
                adapter.refreshNetworkStatus(generation: 8)
                precondition(link.events == ["compat", "compatRead"] &&
                             adapter.networkStatusRevision == revisions &&
                             !adapter.dashboardTCPReady && adapter.dashboardServerIPv4 == nil)
                adapter.setProjectionStatusHandler(nil)
                precondition(!adapter.isPhoneHotspotCompatibilityAttempt)
            }
            // Missing/invalid/negative/occupied states and foreign routes never look ready.
            for badStatus in [
                projectionStatusField(address: [192, 168, 5, 50], tcp: 2, hotspot: 2),
                projectionStatusField(address: [192, 168, 5, 50], tcp: 2, hotspot: 4),
                projectionStatusField(address: [192, 168, 5, 50], tcp: 9, hotspot: 3),
                projectionStatusField(address: [0, 0, 0, 0], tcp: 2, hotspot: 3),
                projectionStatusField(address: [10, 0, 0, 5], tcp: 2, hotspot: 3),
            ] {
                let link = FakeHotspotBusiness(network: false, status: badStatus, compatibility: true)
                let adapter = NiuHotspotAdapter(link)
                let session = NiuProjectionSessionCoordinator()
                session.activate(provider: adapter, mode: .phoneHotspot,
                                 localAddresses: ["192.168.5.1"])
                adapter.submitNetwork(.joinPhoneHotspot(profile), generation: 7) { _ in }
                adapter.refreshNetworkStatus(generation: 7)
                precondition(!session.projectionInfoReady)
                if badStatus[3] == 1 && badStatus[4] == 10 {
                    precondition(adapter.dashboardTCPReady) // adapter-level, gate rejects route
                } else {
                    precondition(!adapter.dashboardTCPReady)
                }
            }
            // Setup write timeout without 0x93 may enter read-only observing
            // only when explicitly reported as observing; never as accepted,
            // and reusing stays rejected for this compatibility branch.
            do {
                let link = FakeHotspotBusiness(network: false, status: compatStatus, compatibility: true)
                link.compatibilityReply = .reusing
                let adapter = NiuHotspotAdapter(link)
                let session = NiuProjectionSessionCoordinator()
                session.activate(provider: adapter, mode: .phoneHotspot,
                                 localAddresses: ["192.168.5.1"])
                var rejected = false
                adapter.submitNetwork(.joinPhoneHotspot(profile), generation: 7) { result in
                    if case .rejected = result { rejected = true }
                }
                precondition(rejected && link.events == ["compat"])
            }
            do {
                let link = FakeHotspotBusiness(network: false, status: compatStatus, compatibility: true)
                link.compatibilityReply = .observing
                let adapter = NiuHotspotAdapter(link)
                let session = NiuProjectionSessionCoordinator()
                session.activate(provider: adapter, mode: .phoneHotspot,
                                 localAddresses: ["192.168.5.1"])
                var observed = false
                var accepted = false
                adapter.submitNetwork(.joinPhoneHotspot(profile), generation: 7) { result in
                    if case .observing = result { observed = true }
                    if case .accepted = result { accepted = true }
                }
                precondition(observed && !accepted && link.events == ["compat"],
                             "observing may only enter read-only verification")
            }
            // Late callbacks after generation change/detach are ignored.
            let staleLink = FakeHotspotBusiness(network: false, status: compatStatus, compatibility: true)
            staleLink.deferReads = true
            let staleAdapter = NiuHotspotAdapter(staleLink)
            let staleSession = NiuProjectionSessionCoordinator()
            staleSession.activate(provider: staleAdapter, mode: .phoneHotspot,
                                  localAddresses: ["192.168.5.1"])
            staleAdapter.submitNetwork(.joinPhoneHotspot(profile), generation: 7) { _ in }
            staleAdapter.refreshNetworkStatus(generation: 7)
            precondition(staleLink.events == ["compat", "compatRead"])
            let staleRevision = staleAdapter.networkStatusRevision
            staleLink.generation = 8
            staleLink.pendingReadCompletion?(compatStatus)
            precondition(staleAdapter.networkStatusRevision == staleRevision &&
                         !staleAdapter.dashboardTCPReady && !staleSession.projectionInfoReady)
            // Dashboard Wi-Fi and configured-network branches stay legacy even
            // when the model supports compatibility.
            // The dashboard reports only the IP and TCP fields after AP normalization.
            let apStatus = projectionStatusField(address: [192, 168, 1, 50], tcp: 2, hotspot: 0, order: [1, 2])
            let dashboardCompat = FakeHotspotBusiness(network: true, status: apStatus, compatibility: true)
            let dashboardCompatAdapter = NiuHotspotAdapter(dashboardCompat)
            let dashboardCompatSession = NiuProjectionSessionCoordinator()
            dashboardCompatSession.activate(provider: dashboardCompatAdapter, mode: .instrumentWiFi,
                                            localAddresses: ["192.168.1.20"])
            var restartAction: NiuDashboardAP.RestartAction?
            dashboardCompatAdapter.readDashboardForRestart(generation: 7) { restartAction = $0 }
            precondition(restartAction == .resume && dashboardCompat.events.last == "tcp1")
            dashboardCompatAdapter.readDashboardForRestart(generation: 8) { restartAction = $0 }
            precondition(restartAction == .blocked)
            dashboardCompat.status = nil
            restartAction = nil
            dashboardCompatAdapter.readDashboardForRestart(generation: 7) { restartAction = $0 }
            precondition(restartAction == .stop && !dashboardCompatAdapter.dashboardTCPReady)
            dashboardCompat.dashboardReadBlocked = true
            dashboardCompatAdapter.readDashboardForRestart(generation: 7) { restartAction = $0 }
            precondition(restartAction == .blocked)
            dashboardCompat.dashboardReadBlocked = false
            dashboardCompat.status = apStatus
            let dashboardCompatAttempt = NiuNetworkSetupAttempt(mode: .instrumentWiFi, generation: 7)
            guard let dashboardCompatRequest = dashboardCompatAttempt.request(nil, active: 7) else {
                preconditionFailure("dashboard compatibility request")
            }
            dashboardCompatAdapter.submitNetwork(dashboardCompatRequest, generation: 7) { _ in }
            precondition(dashboardCompatAdapter.networkWaitRoute == .tcp)
            let joinedCompat = FakeHotspotBusiness(network: true, status: named, compatibility: true)
            let joinedCompatAdapter = NiuHotspotAdapter(joinedCompat)
            let joinedCompatSession = NiuProjectionSessionCoordinator()
            joinedCompatSession.activate(provider: joinedCompatAdapter, mode: .joinedNetwork,
                                         localAddresses: ["192.168.1.20"])
            joinedCompatAdapter.submitNetwork(.joinConfiguredNetwork(profile), generation: 7) { _ in }
            precondition(joinedCompatAdapter.networkWaitRoute == .hotspot &&
                         !joinedCompatAdapter.isPhoneHotspotCompatibilityAttempt)
        }
        do {
            let link = FakeHotspotBusiness(network: false, status: projectionStatusField(address: nil, tcp: 2, hotspot: 0))
            let adapter = NiuHotspotAdapter(link)
            let session = NiuProjectionSessionCoordinator()
            session.activate(provider: adapter, mode: .phoneHotspot, localAddresses: ["192.168.1.20"])
            let request = NiuNetworkSetupAttempt(mode: .instrumentWiFi, generation: 7)
            guard let command = request.request(nil, active: 7) else { preconditionFailure("AP request") }
            adapter.submitNetwork(command, generation: 7) { reply in
                precondition(request.accept(reply, active: 7))
            }
            precondition(request.acknowledged && !adapter.dashboardTCPReady)
            adapter.refreshNetworkStatus(generation: 7)
            precondition(adapter.dashboardTCPReady && !session.projectionInfoReady)
            precondition(link.events == ["dashboard", "tcp1"])
        }
        source.emit(projectionStatusField(address: nil, tcp: 2, hotspot: 3))
        precondition(coordinator.state == .waitingForTCP && !coordinator.projectionInfoReady)
        source.emit(projectionStatusField(address: nil, tcp: 2, hotspot: 2))
        precondition(coordinator.state == .networkFailed && coordinator.currentWiFiProjectionInfo() == nil)
        var badProgress = projectionStatusField(address: nil, tcp: 2, hotspot: 2)
        badProgress[39] = 1
        source.emit(badProgress)
        precondition(coordinator.state == .waitingForNetwork && coordinator.lastDecodeError == .nonzeroPadding)
        source.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 2, hotspot: 2))
        precondition(coordinator.state == .networkFailed && !coordinator.projectionInfoReady)

        source.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 1))
        precondition(coordinator.state == .waitingForNetwork, "connecting hotspot is not usable")

        source.tcpReady = false
        source.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .waitingForTCP)
        precondition(!coordinator.projectionInfoReady)

        source.tcpReady = true
        source.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .usable(server: "192.168.1.50"))
        precondition(coordinator.projectionInfoReady)
        precondition(coordinator.currentWiFiProjectionInfo()?.serverIPv4 == "192.168.1.50")

        source.navigationIdle = false
        source.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .busy)
        precondition(!coordinator.projectionInfoReady)
        precondition(coordinator.currentWiFiProjectionInfo() == nil)

        source.navigationIdle = true
        source.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .usable(server: "192.168.1.50"))

        source.projectionSessionGeneration = 8
        source.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .disconnected)
        precondition(coordinator.currentWiFiProjectionInfo() == nil,
                     "a stale callback must drop the address")

        let replacement = FakeProjectionSource(generation: 9)
        coordinator.activate(provider: replacement, mode: .phoneHotspot,
                             localAddresses: ["192.168.1.20"])
        precondition(coordinator.projectionConnectionGeneration == 9)
        precondition(source.statusHandler == nil, "replacement unsubscribes the old provider")
        source.navigationIdle = true
        source.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .waitingForNetwork,
                     "an old provider callback is ignored after replacement")

        replacement.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .usable(server: "192.168.1.50"))

        replacement.projectionSessionIsActive = false
        replacement.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .disconnected)
        precondition(coordinator.currentWiFiProjectionInfo() == nil)

        let subnetFake = FakeProjectionSource(generation: 12)
        coordinator.activate(provider: subnetFake, mode: .phoneHotspot,
                             localAddresses: ["10.1.2.3"])
        subnetFake.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .waitingForNetwork,
                     "foreign subnet must not become usable")

        let selfFake = FakeProjectionSource(generation: 14)
        coordinator.activate(provider: selfFake, mode: .phoneHotspot,
                             localAddresses: ["192.168.1.50"])
        selfFake.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .waitingForNetwork,
                     "the local address must not become the vehicle target")

        let modeFake = FakeProjectionSource(generation: 16)
        coordinator.activate(provider: modeFake, mode: .instrumentWiFi,
                             localAddresses: ["192.168.1.20"])
        modeFake.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .waitingForNetwork,
                     "only hotspot/joined modes can use a projection address")

        // Only iPhone tethering needs local loopback. A shared external hotspot
        // uses its Wi-Fi address even when the user selected phone hotspot.
        let bridgeOnly = [NiuLocalLinkCandidate(interface: "bridge100",
                                                address: "172.20.10.1",
                                                prefixLength: 28)]
        precondition(NiuLinkPreflight.evaluate(mode: .phoneHotspot,
                                               target: "172.20.10.5",
                                               candidates: bridgeOnly).address == "172.20.10.1",
                     "bridge100 alone must pass hotspot preflight")
        let en0Only = [NiuLocalLinkCandidate(interface: "en0", address: "192.168.1.20")]
        // iOS 26 phones may expose Wi-Fi as en2 instead of en0.
        let en2Only = [NiuLocalLinkCandidate(interface: "en2", address: "192.168.1.20")]
        precondition(NiuLocalLinkPolicy.role(forInterface: "en2") == .wifi)
        precondition(NiuLocalAddressDiagnostic.maskedIPv4("192.168.43.27") == "192.168.43.x")
        precondition(NiuLocalAddressDiagnostic.maskedIPv4("10.0.2.126") == "10.0.2.x")
        precondition(NiuLocalAddressDiagnostic.maskedIPv4("fe80::1") == "IPv6")
        precondition(NiuLocalAddressDiagnostic.maskedIPv4("bad") == "?")
        precondition(NiuLocalAddressDiagnostic.maskedIPv4("") == "-")
        precondition(NiuLinkPreflight.evaluate(mode: .phoneHotspot, target: "192.168.1.50",
                                               candidates: en2Only).address == "192.168.1.20",
                     "en2 must route a shared external hotspot")
        precondition(NiuLinkPreflight.evaluate(mode: .instrumentWiFi, target: "",
                                               candidates: en2Only).address == "192.168.1.20",
                     "en2 must be usable as the dashboard Wi-Fi interface")
        precondition(NiuLocalLinkPolicy.preferredWiFiAddress([
            NiuLocalLinkCandidate(interface: "pdp_ip0", address: "10.1.2.3"),
            NiuLocalLinkCandidate(interface: "en2", address: "192.168.1.20"),
        ]) == "192.168.1.20", "cellular must never win over an en2 Wi-Fi address")
        precondition(NiuLocalLinkPolicy.preferredWiFiAddress([
            NiuLocalLinkCandidate(interface: "en2", address: "192.168.1.20"),
            NiuLocalLinkCandidate(interface: "en0", address: "192.168.1.21"),
        ]) == "192.168.1.21", "en0 must stay preferred when present")
        precondition(NiuLocalLinkPolicy.preferredWiFiAddress([
            NiuLocalLinkCandidate(interface: "pdp_ip0", address: "10.1.2.3"),
        ]) == nil)
        precondition(NiuLocalLinkPolicy.routes([NiuLocalLinkCandidate(interface: "en2", address: "8.8.8.8")],
                                               for: .phoneHotspot).isEmpty)
        let bothInterfaces = bridgeOnly + en0Only
        precondition(NiuLinkPreflight.evaluate(mode: .phoneHotspot, target: "172.20.10.5",
                                               candidates: bothInterfaces).usesPersonalHotspot)
        precondition(!NiuLinkPreflight.evaluate(mode: .phoneHotspot, target: "192.168.1.50",
                                                candidates: en0Only).usesPersonalHotspot)
        precondition(!NiuLinkPreflight.evaluate(mode: .phoneHotspot, target: "172.20.10.5",
                                                candidates: en0Only).usesPersonalHotspot)
        precondition(!NiuLinkPreflight.evaluate(mode: .instrumentWiFi, target: "192.168.1.1",
                                                candidates: en0Only).usesPersonalHotspot)
        precondition(NiuLinkPreflight.evaluate(mode: .phoneHotspot, target: "192.168.1.50",
                                               candidates: en0Only).address == "192.168.1.20")
        for target in ["192.168.1.20", "192.168.1.255", "192.168.2.3"] {
            precondition(NiuLinkPreflight.evaluate(mode: .phoneHotspot, target: target,
                                                   candidates: en0Only).address == nil)
        }
        precondition(NiuLocalLinkPolicy.routes([NiuLocalLinkCandidate(interface: "en0", address: "8.8.8.8")],
                                              for: .phoneHotspot).isEmpty)
        precondition(NiuLinkPreflight.evaluate(mode: .phoneHotspot,
                                               target: "172.20.10.5",
                                               candidates: bothInterfaces).address == "172.20.10.1",
                     "hotspot preflight must choose bridge100 over en0")
        precondition(NiuLinkPreflight.evaluate(mode: .phoneHotspot,
                                               target: "172.20.10.5",
                                               candidates: en0Only).address == nil,
                     "en0 must not route a foreign hotspot address")
        precondition(NiuLinkPreflight.evaluate(mode: .phoneHotspot,
                                               target: "172.20.10.5",
                                               candidates: en0Only).problem != nil)
        let wideInterface = [NiuLocalLinkCandidate(interface: "en0",
                                                   address: "192.168.2.10",
                                                   prefixLength: 23)]
        precondition(NiuLinkPreflight.evaluate(mode: .joinedNetwork,
                                               target: "192.168.3.20",
                                               candidates: wideInterface).address == "192.168.2.10",
                     "a /23 interface must match its whole prefix")
        precondition(NiuLinkPreflight.evaluate(mode: .joinedNetwork,
                                               target: "192.168.4.20",
                                               candidates: wideInterface).address == nil,
                     "a /23 interface must reject a foreign target")
        precondition(NiuLinkPreflight.evaluate(mode: .instrumentWiFi,
                                               target: "",
                                               candidates: bothInterfaces).address == "192.168.1.20",
                     "legacy dashboard preflight still prefers en0")
        precondition(NiuLinkPreflight.evaluate(mode: .wifiDirectP2P,
                                               target: "10.0.0.5",
                                               candidates: bothInterfaces).address == nil,
                     "P2P preflight requires the target interface network")
        let cellularOnly = [NiuLocalLinkCandidate(interface: "pdp_ip0", address: "10.1.2.3")]
        precondition(NiuLinkPreflight.evaluate(mode: .joinedNetwork,
                                               target: "10.1.2.4",
                                               candidates: cellularOnly).address == nil,
                     "cellular must never pass preflight")

        // Read-time liveness and activation binding.
        let liveSource = FakeProjectionSource(generation: 30)
        coordinator.activate(provider: liveSource, mode: .phoneHotspot,
                             localAddresses: ["192.168.1.20"])
        liveSource.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .usable(server: "192.168.1.50"))
        liveSource.navigationIdle = false
        precondition(!coordinator.projectionInfoReady,
                     "busy navigation at read time must drop readiness")
        precondition(coordinator.state == .busy)
        precondition(coordinator.currentWiFiProjectionInfo() == nil)
        liveSource.navigationIdle = true
        liveSource.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .usable(server: "192.168.1.50"))
        liveSource.projectionSessionIsActive = false
        precondition(!coordinator.projectionInfoReady,
                     "an inactive provider at read time must drop readiness")
        precondition(coordinator.state == .disconnected)
        precondition(coordinator.currentWiFiProjectionInfo() == nil)
        precondition(coordinator.projectionConnectionGeneration == 0)

        let eager = FakeProjectionSource(generation: 40)
        eager.emitOnSubscribe = projectionStatusField(address: [192, 168, 1, 50],
                                                      tcp: 9,
                                                      hotspot: 3)
        coordinator.activate(provider: eager, mode: .phoneHotspot,
                             localAddresses: ["192.168.1.20"])
        precondition(coordinator.state == .usable(server: "192.168.1.50"),
                     "an immediate provider update must not be overwritten by waiting")

        let tokenSource = FakeProjectionSource(generation: 41)
        coordinator.activate(provider: tokenSource, mode: .phoneHotspot,
                             localAddresses: ["192.168.1.20"])
        let oldHandler = tokenSource.statusHandler
        precondition(oldHandler != nil)
        coordinator.activate(provider: tokenSource, mode: .phoneHotspot,
                             localAddresses: ["192.168.1.20"])
        oldHandler?(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .waitingForNetwork,
                     "a delayed callback from a prior activation must be rejected")
        tokenSource.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(coordinator.state == .usable(server: "192.168.1.50"))

        // Opt-in registration keeps a strong reference and uninstall is explicit.
        let installedSource = FakeProjectionSource(generation: 20)
        let installed = NiuProjectionSessionCoordinator.install(provider: installedSource,
                                                                mode: .phoneHotspot,
                                                                localAddresses: ["192.168.1.20"])
        precondition(NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource === installed)
        precondition(NiuAuthorizedVehicleAdapterRegistry.shared.installedProjectionCoordinator === installed)
        let profile = NiuNetworkProfile(ssid: "test", password: "test-only")
        precondition(!String(reflecting: profile).contains(profile.password))
        precondition(!NiuNetworkProfile(ssid: String(repeating: "车", count: 11), password: "test-only").valid)
        precondition(!NiuNetworkProfile(ssid: "ap", password: "short").valid)
        precondition(NiuNetworkProfile.newSSID(mode: .instrumentWiFi) == "NIU Link+ XXXXXX")
        precondition(NiuNetworkProfile.newSSID(mode: .instrumentWiFi, initial: "NIU Link+ AB1234") == "NIU Link+ AB1234")
        precondition(NiuNetworkProfile.newSSID(mode: .phoneHotspot).isEmpty)
        precondition(NiuNetworkProfile.newSSID(mode: nil).isEmpty)
        precondition(!NiuNetworkProfile(ssid: NiuNetworkProfile.exampleSSID, password: "test-only").valid)
        precondition(NiuNetworkProfile(ssid: "NIU Link+ 123ABC", password: "test-only").valid)
        for reply in [NiuNetworkReply.observing, .reusing] {
            for mode in [NiuWifiLinkMode.phoneHotspot, .joinedNetwork] {
                let attempt = NiuNetworkSetupAttempt(mode: mode, generation: 20)
                precondition(attempt.request(profile, active: 20) != nil)
                precondition(!attempt.accept(reply, active: 21))
                precondition(attempt.accept(reply, active: 20))
                precondition(!attempt.accept(reply, active: 20))
            }
        }
        for mode in NiuWifiLinkMode.allCases {
            let attempt = NiuNetworkSetupAttempt(mode: mode, generation: 20)
            precondition(!attempt.accept(.accepted, active: 20))
            precondition(attempt.request(profile, active: 21) == nil)
            switch mode {
            case .instrumentWiFi:
                precondition(attempt.request(profile, active: 20) == nil)
                precondition(attempt.request(nil, active: 20) != nil)
                precondition(attempt.accept(.dashboardReady(profile), active: 20))
            case .phoneHotspot, .joinedNetwork:
                precondition(attempt.request(nil, active: 20) == nil)
                let request = attempt.request(profile, active: 20)
                switch (mode, request) {
                case (.phoneHotspot, .some(.joinPhoneHotspot)), (.joinedNetwork, .some(.joinConfiguredNetwork)): break
                default: preconditionFailure("wrong network request")
                }
                precondition(attempt.request(profile, active: 20) == nil)
                precondition(!attempt.accept(.accepted, active: 21))
                precondition(attempt.accept(.accepted, active: 20))
                precondition(!attempt.accept(.accepted, active: 20))
            case .wifiDirectP2P:
                precondition(attempt.request(profile, active: 20) == nil)
            }
        }
        let refused = NiuNetworkSetupAttempt(mode: .phoneHotspot, generation: 20)
        precondition(refused.request(profile, active: 20) != nil)
        precondition(!refused.accept(.rejected, active: 20))
        precondition(!refused.accept(.accepted, active: 20))
        precondition(installed.networkSetup == nil)
        installedSource.emit(projectionStatusField(address: [192, 168, 1, 50], tcp: 9, hotspot: 3))
        precondition(installed.projectionInfoReady)
        installed.invalidateNetworkSnapshot()
        precondition(!installed.projectionInfoReady)
        installed.uninstall()
        precondition(NiuAuthorizedVehicleAdapterRegistry.shared.projectionInfoSource == nil)
        precondition(NiuAuthorizedVehicleAdapterRegistry.shared.installedProjectionCoordinator == nil)
    }

    /// Provisioning reply classification, one-shot start gate, local interface
    /// filtering, BLE abnormal-vs-business status mapping and output retry guard.
    private static func provisioningStartGate() {
        let profile = NiuNetworkProfile(ssid: "lab", password: "test-only")
        // Verified abnormal frames keep 06/09 occupied split; ordinary business
        // status codes never map to the legacy BLE abnormal hints.
        precondition(NiuBleAbnormalReply.hint(for: 0x04) == CWL("蓝牙业务超时"))
        precondition(NiuBleAbnormalReply.hint(for: 0x08) == CWL("蓝牙帧结构异常"))
        precondition(NiuBleAbnormalReply.hint(for: 0x10) == CWL("蓝牙无数据"))
        precondition(NiuBleAbnormalReply.hint(for: 0x20) == CWL("蓝牙指令未定义"))
        precondition(NiuBleAbnormalReply.hint(for: 0x06) == nil)
        precondition(NiuBleAbnormalReply.description(for: 0x04).contains("4"))
        precondition(NiuBleAbnormalReply.description(for: 0x04).contains("0x04"))
        precondition(NiuBleAbnormalReply.description(for: 0x63).contains("99"))
        precondition(NiuNetworkReply.abnormal(0x04).decision(for: .joinedNetwork) == .abnormal(4))
        precondition(NiuNetworkReply.statusCode(4).decision(for: .joinedNetwork) == .unknownStatus(4))
        precondition(NiuNetworkReply.statusCode(0).decision(for: .joinedNetwork) == .unknownStatus(0))
        precondition(NiuNetworkReply.channelOccupied.decision(for: .joinedNetwork) == .busy(.wifiChannel))
        precondition(NiuNetworkReply.bluetoothOccupied.decision(for: .joinedNetwork) == .busy(.bluetooth))
        precondition(NiuNetworkReply.dashboardReady(profile).decision(for: .instrumentWiFi) == .accepted)
        precondition(NiuNetworkReply.dashboardReady(NiuNetworkProfile(ssid: "ap", password: "short"))
                        .decision(for: .instrumentWiFi) == .incompatible)
        precondition(NiuNetworkReply.accepted.decision(for: .instrumentWiFi) == .incompatible)
        precondition(NiuNetworkReply.reusing.decision(for: .joinedNetwork) == .reuse)
        precondition(NiuNetworkReply.observing.decision(for: .phoneHotspot) == .observing)
        precondition(NiuNetworkReply.abnormal(4).decision(for: .joinedNetwork).mayAutoStartAfterReady == false)
        precondition(NiuNetworkReply.statusCode(0).decision(for: .joinedNetwork).mayAutoStartAfterReady == false)
        precondition(NiuNetworkReply.dashboardRequested.decision(for: .instrumentWiFi).mayAutoStartAfterReady)
        precondition(NiuNetworkReply.reusing.decision(for: .joinedNetwork).mayAutoStartAfterReady)

        // Reply acceptance and duplicate-callback/start protection.
        let attempt = NiuNetworkSetupAttempt(mode: .joinedNetwork, generation: 20)
        precondition(attempt.request(profile, active: 20) != nil)
        precondition(!attempt.claimStart())
        precondition(attempt.accept(.reusing, active: 20))
        precondition(!attempt.accept(.accepted, active: 20))
        precondition(attempt.claimStart())
        precondition(!attempt.claimStart())
        // Unknown status and observing acknowledge the reply for polling but never
        // approve a start; a duplicate callback cannot upgrade the permission.
        for reply in [NiuNetworkReply.statusCode(4), .observing] {
            for mode in [NiuWifiLinkMode.joinedNetwork, .phoneHotspot] {
                let observed = NiuNetworkSetupAttempt(mode: mode, generation: 20)
                precondition(observed.request(profile, active: 20) != nil)
                precondition(observed.accept(reply, active: 20), "reply must be acknowledged for read-only polling")
                precondition(observed.acknowledged)
                precondition(!observed.startApproved)
                precondition(!observed.claimStart(), "\(reply) must never approve an automatic start")
                precondition(!observed.accept(.accepted, active: 20), "duplicate callback cannot upgrade permission")
                precondition(!observed.accept(.reusing, active: 20))
                precondition(!observed.startApproved)
                precondition(!observed.claimStart())
            }
        }
        for reply in [NiuNetworkReply.abnormal(4), .rejected, .channelOccupied, .bluetoothOccupied] {
            let rejected = NiuNetworkSetupAttempt(mode: .joinedNetwork, generation: 20)
            precondition(rejected.request(profile, active: 20) != nil)
            precondition(!rejected.accept(reply, active: 20))
            precondition(!rejected.acknowledged)
            precondition(!rejected.startApproved)
            precondition(!rejected.claimStart())
            precondition(!rejected.accept(.accepted, active: 20))
            precondition(!rejected.claimStart())
        }
        let stale = NiuNetworkSetupAttempt(mode: .phoneHotspot, generation: 20)
        precondition(stale.request(profile, active: 20) != nil)
        precondition(!stale.accept(.accepted, active: 21))
        precondition(!stale.claimStart())

        let bridge = NiuLocalLinkCandidate(interface: "bridge100", address: "172.20.10.1", prefixLength: 28)
        let wifi = NiuLocalLinkCandidate(interface: "en0", address: "192.168.1.20")
        let cellular = NiuLocalLinkCandidate(interface: "pdp_ip0", address: "10.1.2.3")
        let ready = NiuWiFiProjectionInfo(serverIPv4: "172.20.10.5", hotspotState: .connected, tcpReady: true)
        let accepted = NiuNetworkReplyDecision.accepted
        let reuse = NiuNetworkReplyDecision.reuse
        let candidates = [bridge, wifi, cellular]

        // Interface-role filtering: phoneHotspot uses only tethering, joinedNetwork only Wi-Fi;
        // cellular is never eligible. Wrong route/subnet and stale presets are rejected.
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .phoneHotspot, decision: accepted, providerReady: true,
            generation: 7, expectedGeneration: 7, info: ready,
            candidates: candidates, active: true, sessionMatches: true) == .success("172.20.10.5"))
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .joinedNetwork, decision: accepted, providerReady: true,
            generation: 7, expectedGeneration: 7, info: ready,
            candidates: candidates, active: true, sessionMatches: true) == .failure(.routeMismatch))
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .phoneHotspot, decision: accepted, providerReady: true,
            generation: 7, expectedGeneration: 7, info: ready,
            candidates: [wifi, cellular], active: true, sessionMatches: true) == .failure(.routeMismatch),
            "en0 must not route a foreign hotspot address")
        let joinedInfo = NiuWiFiProjectionInfo(serverIPv4: "192.168.1.50", hotspotState: .connected, tcpReady: true)
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .phoneHotspot, decision: accepted, providerReady: true,
            generation: 7, expectedGeneration: 7, info: joinedInfo,
            candidates: [wifi, cellular], active: true, sessionMatches: true) == .success("192.168.1.50"))
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .joinedNetwork, decision: reuse, providerReady: true,
            generation: 7, expectedGeneration: 7, info: joinedInfo,
            candidates: candidates, active: true, sessionMatches: true) == .success("192.168.1.50"))
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .joinedNetwork, decision: accepted, providerReady: true,
            generation: 7, expectedGeneration: 7,
            info: NiuWiFiProjectionInfo(serverIPv4: "10.9.9.9", hotspotState: .connected, tcpReady: true),
            candidates: candidates, active: true, sessionMatches: true) == .failure(.routeMismatch))
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .joinedNetwork, decision: accepted, providerReady: true,
            generation: 7, expectedGeneration: 7,
            info: NiuWiFiProjectionInfo(serverIPv4: "192.168.1.50", hotspotState: .connected, tcpReady: false),
            candidates: candidates, active: true, sessionMatches: true) == .failure(.waitingTCP))
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .joinedNetwork, decision: accepted, providerReady: true,
            generation: 7, expectedGeneration: 7, info: joinedInfo,
            candidates: candidates, active: false, sessionMatches: true) == .failure(.inactiveUI))
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .joinedNetwork, decision: accepted, providerReady: true,
            generation: 8, expectedGeneration: 7, info: joinedInfo,
            candidates: candidates, active: true, sessionMatches: true) == .failure(.sessionChanged))
        for reply in [NiuNetworkReplyDecision.unknownStatus(4), .observing, .busy(.wifiChannel),
                      .rejected, .abnormal(4), .incompatible] {
            precondition(NiuProvisioningStartGate.nonDashboardTarget(
                mode: .joinedNetwork, decision: reply, providerReady: true,
                generation: 7, expectedGeneration: 7, info: joinedInfo,
                candidates: candidates, active: true, sessionMatches: true) != .success("192.168.1.50"),
                "non-explicit or unknown replies must never auto-start: \(reply)")
        }
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .phoneHotspot, decision: accepted, providerReady: true,
            generation: 7, expectedGeneration: 7, info: ready,
            candidates: candidates, active: true, sessionMatches: false) == .failure(.sessionChanged))

        // Instrument hotspot: fresh TCP + bound/joined preset + fresh address + route.
        let wifiCandidates = [wifi, cellular]
        precondition(NiuProvisioningStartGate.dashboardTarget(
            decision: accepted, freshTCP: true, providerReady: true,
            generation: 7, expectedGeneration: 7, serverIPv4: "192.168.1.50",
            candidates: wifiCandidates, joinedSSID: "NIU Link+ 123ABC",
            boundSSID: "NIU Link+ 123ABC", confirmedLocal: "192.168.1.20",
            active: true, sessionMatches: true) == .success("192.168.1.50"))
        precondition(NiuProvisioningStartGate.dashboardTarget(
            decision: accepted, freshTCP: false, providerReady: true,
            generation: 7, expectedGeneration: 7, serverIPv4: "192.168.1.50",
            candidates: wifiCandidates, joinedSSID: "NIU Link+ 123ABC",
            boundSSID: "NIU Link+ 123ABC", confirmedLocal: "192.168.1.20",
            active: true, sessionMatches: true) == .failure(.waitingTCP))
        precondition(NiuProvisioningStartGate.dashboardTarget(
            decision: accepted, freshTCP: true, providerReady: true,
            generation: 7, expectedGeneration: 7, serverIPv4: "192.168.1.50",
            candidates: wifiCandidates, joinedSSID: "NIU Link+ OTHER",
            boundSSID: "NIU Link+ 123ABC", confirmedLocal: "192.168.1.20",
            active: true, sessionMatches: true) == .failure(.stalePreset))
        precondition(NiuProvisioningStartGate.dashboardTarget(
            decision: accepted, freshTCP: true, providerReady: true,
            generation: 7, expectedGeneration: 7, serverIPv4: "10.9.9.9",
            candidates: wifiCandidates, joinedSSID: "NIU Link+ 123ABC",
            boundSSID: "NIU Link+ 123ABC", confirmedLocal: "192.168.1.20",
            active: true, sessionMatches: true) == .failure(.routeMismatch))
        precondition(NiuProvisioningStartGate.dashboardTarget(
            decision: accepted, freshTCP: true, providerReady: true,
            generation: 7, expectedGeneration: 7, serverIPv4: nil,
            candidates: wifiCandidates, joinedSSID: "NIU Link+ 123ABC",
            boundSSID: "NIU Link+ 123ABC", confirmedLocal: "192.168.1.20",
            active: true, sessionMatches: true) == .failure(.missingAddress))
        precondition(NiuProvisioningStartGate.dashboardTarget(
            decision: NiuNetworkReply.statusCode(4).decision(for: .instrumentWiFi), freshTCP: true,
            providerReady: true, generation: 7, expectedGeneration: 7, serverIPv4: "192.168.1.50",
            candidates: wifiCandidates, joinedSSID: "NIU Link+ 123ABC",
            boundSSID: "NIU Link+ 123ABC", confirmedLocal: "192.168.1.20",
            active: true, sessionMatches: true) == .failure(.unknownStatus))
        precondition(NiuProvisioningStartGate.dashboardTarget(
            decision: accepted, freshTCP: true, providerReady: true,
            generation: 7, expectedGeneration: 7, serverIPv4: "192.168.1.50",
            candidates: [bridge], joinedSSID: "NIU Link+ 123ABC",
            boundSSID: "NIU Link+ 123ABC", confirmedLocal: nil,
            active: true, sessionMatches: true) == .failure(.routeMismatch))
        precondition(NiuProvisioningStartGate.dashboardTarget(
            decision: accepted, freshTCP: true, providerReady: true,
            generation: 7, expectedGeneration: 7, serverIPv4: "192.168.1.50",
            candidates: wifiCandidates, joinedSSID: "NIU Link+ 123ABC",
            boundSSID: "NIU Link+ 123ABC", confirmedLocal: nil,
            active: true, sessionMatches: true) == .failure(.routeMismatch),
            "system join confirmation of a local IPv4 is required")
    }

    /// Early `.observing` auto-start requires every strict evidence bit, stays
    /// scoped to phone-hotspot compatibility, and never changes the global
    /// `mayAutoStartAfterReady` rule. Also covers same-device recovery bounds.
    private static func phoneHotspotEarlyStartAndRecovery() {
        let profile = NiuNetworkProfile(ssid: "lab", password: "test-only")
        let bridge = NiuLocalLinkCandidate(interface: "bridge100", address: "172.20.10.1", prefixLength: 28)
        let wifi = NiuLocalLinkCandidate(interface: "en0", address: "192.168.1.20")
        let readyInfo = NiuWiFiProjectionInfo(serverIPv4: "172.20.10.5",
                                              hotspotState: .connected, tcpReady: true)
        let goodEvidence = NiuPhoneHotspotEarlyStartEvidence(
            userConfirmed: true, activePhoneHotspotCompatibilityRequest: true,
            freshFullyParsedVehicleState: true, sameAuthenticatedVehicleAndSession: true,
            eligibleMatchingHotspotSubnet: true, validTarget: true, tcpReady: true)
        precondition(NiuPhoneHotspotEarlyStartPolicy.permits(goodEvidence))
        for evidence in [
            NiuPhoneHotspotEarlyStartEvidence(userConfirmed: false,
                activePhoneHotspotCompatibilityRequest: true, freshFullyParsedVehicleState: true,
                sameAuthenticatedVehicleAndSession: true, eligibleMatchingHotspotSubnet: true,
                validTarget: true, tcpReady: true),
            NiuPhoneHotspotEarlyStartEvidence(userConfirmed: true,
                activePhoneHotspotCompatibilityRequest: false, freshFullyParsedVehicleState: true,
                sameAuthenticatedVehicleAndSession: true, eligibleMatchingHotspotSubnet: true,
                validTarget: true, tcpReady: true),
            NiuPhoneHotspotEarlyStartEvidence(userConfirmed: true,
                activePhoneHotspotCompatibilityRequest: true, freshFullyParsedVehicleState: false,
                sameAuthenticatedVehicleAndSession: true, eligibleMatchingHotspotSubnet: true,
                validTarget: true, tcpReady: true),
            NiuPhoneHotspotEarlyStartEvidence(userConfirmed: true,
                activePhoneHotspotCompatibilityRequest: true, freshFullyParsedVehicleState: true,
                sameAuthenticatedVehicleAndSession: false, eligibleMatchingHotspotSubnet: true,
                validTarget: true, tcpReady: true),
            NiuPhoneHotspotEarlyStartEvidence(userConfirmed: true,
                activePhoneHotspotCompatibilityRequest: true, freshFullyParsedVehicleState: true,
                sameAuthenticatedVehicleAndSession: true, eligibleMatchingHotspotSubnet: false,
                validTarget: true, tcpReady: true),
            NiuPhoneHotspotEarlyStartEvidence(userConfirmed: true,
                activePhoneHotspotCompatibilityRequest: true, freshFullyParsedVehicleState: true,
                sameAuthenticatedVehicleAndSession: true, eligibleMatchingHotspotSubnet: true,
                validTarget: false, tcpReady: true),
            NiuPhoneHotspotEarlyStartEvidence(userConfirmed: true,
                activePhoneHotspotCompatibilityRequest: true, freshFullyParsedVehicleState: true,
                sameAuthenticatedVehicleAndSession: true, eligibleMatchingHotspotSubnet: true,
                validTarget: true, tcpReady: false)
        ] {
            precondition(!NiuPhoneHotspotEarlyStartPolicy.permits(evidence))
        }
        let builtGood = NiuPhoneHotspotEarlyStartPolicy.evidence(
            userConfirmed: true, mode: .phoneHotspot, activeCompatibilityRequest: true,
            freshFullyParsedVehicleState: true, sameAuthenticatedVehicleAndSession: true,
            info: readyInfo, candidates: [bridge, wifi])
        precondition(NiuPhoneHotspotEarlyStartPolicy.permits(builtGood))
        for bad in [
            NiuPhoneHotspotEarlyStartPolicy.evidence(
                userConfirmed: true, mode: .phoneHotspot, activeCompatibilityRequest: false,
                freshFullyParsedVehicleState: true, sameAuthenticatedVehicleAndSession: true,
                info: readyInfo, candidates: [bridge, wifi]),
            NiuPhoneHotspotEarlyStartPolicy.evidence(
                userConfirmed: true, mode: .phoneHotspot, activeCompatibilityRequest: true,
                freshFullyParsedVehicleState: false, sameAuthenticatedVehicleAndSession: true,
                info: readyInfo, candidates: [bridge, wifi]),
            NiuPhoneHotspotEarlyStartPolicy.evidence(
                userConfirmed: true, mode: .phoneHotspot, activeCompatibilityRequest: true,
                freshFullyParsedVehicleState: true, sameAuthenticatedVehicleAndSession: true,
                info: NiuWiFiProjectionInfo(serverIPv4: "172.20.10.5",
                                            hotspotState: .connected, tcpReady: false),
                candidates: [bridge, wifi]),
            NiuPhoneHotspotEarlyStartPolicy.evidence(
                userConfirmed: true, mode: .phoneHotspot, activeCompatibilityRequest: true,
                freshFullyParsedVehicleState: true, sameAuthenticatedVehicleAndSession: true,
                info: readyInfo, candidates: [wifi]),
            NiuPhoneHotspotEarlyStartPolicy.evidence(
                userConfirmed: true, mode: .joinedNetwork, activeCompatibilityRequest: true,
                freshFullyParsedVehicleState: true, sameAuthenticatedVehicleAndSession: true,
                info: readyInfo, candidates: [bridge, wifi]),
            NiuPhoneHotspotEarlyStartPolicy.evidence(
                userConfirmed: true, mode: .phoneHotspot, activeCompatibilityRequest: true,
                freshFullyParsedVehicleState: true, sameAuthenticatedVehicleAndSession: true,
                info: nil, candidates: [bridge, wifi])
        ] {
            precondition(!NiuPhoneHotspotEarlyStartPolicy.permits(bad))
        }

        // Global decision stays unchanged; only an explicit early approval on a
        // phone compatibility attempt may claim one start.
        precondition(!NiuNetworkReply.observing.decision(for: .phoneHotspot).mayAutoStartAfterReady)
        let ordinary = NiuNetworkSetupAttempt(mode: .phoneHotspot, generation: 7)
        precondition(ordinary.request(profile, active: 7) != nil)
        precondition(ordinary.accept(.observing, active: 7))
        precondition(!ordinary.claimStart(),
                     "ordinary observing stays read-only without explicit strict evidence")
        for reply in [NiuNetworkReply.statusCode(4), .accepted, .reusing] {
            let attempt = NiuNetworkSetupAttempt(mode: .phoneHotspot, generation: 7)
            precondition(attempt.request(profile, active: 7) != nil)
            precondition(attempt.accept(reply, active: 7))
            precondition(!attempt.authorizePhoneHotspotObservingStart(goodEvidence),
                         "only observing uses the additional early-start path")
        }
        let joinedAttempt = NiuNetworkSetupAttempt(mode: .joinedNetwork, generation: 7)
        precondition(joinedAttempt.request(profile, active: 7) != nil)
        precondition(joinedAttempt.accept(.observing, active: 7))
        precondition(!joinedAttempt.authorizePhoneHotspotObservingStart(goodEvidence))
        precondition(!joinedAttempt.claimStart())
        let early = NiuNetworkSetupAttempt(mode: .phoneHotspot, generation: 7)
        precondition(early.request(profile, active: 7) != nil)
        precondition(early.accept(.observing, active: 7))
        precondition(early.authorizePhoneHotspotObservingStart(goodEvidence))
        precondition(early.claimStart())
        precondition(!early.claimStart(), "early start is still one-shot")
        let earlyStale = NiuNetworkSetupAttempt(mode: .phoneHotspot, generation: 7)
        precondition(earlyStale.request(profile, active: 7) != nil)
        precondition(earlyStale.accept(.observing, active: 7))
        precondition(!earlyStale.authorizePhoneHotspotObservingStart(
            NiuPhoneHotspotEarlyStartEvidence(userConfirmed: true,
                activePhoneHotspotCompatibilityRequest: true, freshFullyParsedVehicleState: true,
                sameAuthenticatedVehicleAndSession: true, eligibleMatchingHotspotSubnet: false,
                validTarget: true, tcpReady: true)))
        precondition(!earlyStale.claimStart())

        // Start gate validates actual info/candidates/routes even with evidence.
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .phoneHotspot, decision: .observing, providerReady: true,
            generation: 7, expectedGeneration: 7, info: readyInfo,
            candidates: [bridge, wifi], active: true, sessionMatches: true) == .failure(.waitingNetwork))
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .phoneHotspot, decision: .observing, providerReady: true,
            generation: 7, expectedGeneration: 7, info: readyInfo,
            candidates: [bridge, wifi], active: true, sessionMatches: true,
            earlyPhoneHotspotObserving: goodEvidence) == .success("172.20.10.5"))
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .phoneHotspot, decision: .observing, providerReady: true,
            generation: 7, expectedGeneration: 7, info: readyInfo,
            candidates: [wifi], active: true, sessionMatches: true,
            earlyPhoneHotspotObserving: goodEvidence) == .failure(.routeMismatch))
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .phoneHotspot, decision: .observing, providerReady: true,
            generation: 7, expectedGeneration: 7,
            info: NiuWiFiProjectionInfo(serverIPv4: "172.20.10.5",
                                        hotspotState: .connected, tcpReady: false),
            candidates: [bridge, wifi], active: true, sessionMatches: true,
            earlyPhoneHotspotObserving: goodEvidence) == .failure(.waitingTCP))
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .phoneHotspot, decision: .observing, providerReady: true,
            generation: 8, expectedGeneration: 7, info: readyInfo,
            candidates: [bridge, wifi], active: true, sessionMatches: true,
            earlyPhoneHotspotObserving: goodEvidence) == .failure(.sessionChanged))
        precondition(NiuProvisioningStartGate.nonDashboardTarget(
            mode: .joinedNetwork, decision: .observing, providerReady: true,
            generation: 7, expectedGeneration: 7, info: readyInfo,
            candidates: [bridge, wifi], active: true, sessionMatches: true,
            earlyPhoneHotspotObserving: goodEvidence) != .success("172.20.10.5"))
        for reply in [NiuNetworkReplyDecision.unknownStatus(4), .busy(.wifiChannel),
                      .rejected, .abnormal(4), .incompatible] {
            precondition(NiuProvisioningStartGate.nonDashboardTarget(
                mode: .phoneHotspot, decision: reply, providerReady: true,
                generation: 7, expectedGeneration: 7, info: readyInfo,
                candidates: [bridge, wifi], active: true, sessionMatches: true,
                earlyPhoneHotspotObserving: goodEvidence) != .success("172.20.10.5"))
        }

        // Same-device generation rebind after recovery: only acknowledged
        // phone/observing+accepted attempts, and old generation callbacks fail.
        let rebind = NiuNetworkSetupAttempt(mode: .phoneHotspot, generation: 7)
        precondition(rebind.request(profile, active: 7) != nil)
        precondition(rebind.accept(.observing, active: 7))
        precondition(!rebind.rebindSameDevice(to: 8, activeGeneration: 8))
        precondition(!rebind.rebindSameDevice(to: 7, activeGeneration: 7))
        precondition(rebind.rebindSameDevice(to: 8, activeGeneration: 7))
        precondition(rebind.generation == 8)
        precondition(!rebind.accept(.accepted, active: 8))
        precondition(!rebind.rebindSameDevice(to: 9, activeGeneration: 7))
        precondition(rebind.authorizePhoneHotspotObservingStart(goodEvidence))
        precondition(rebind.claimStart())
        precondition(!rebind.rebindSameDevice(to: 9, activeGeneration: 8))
        let joinedRebind = NiuNetworkSetupAttempt(mode: .joinedNetwork, generation: 7)
        precondition(joinedRebind.request(profile, active: 7) != nil)
        precondition(joinedRebind.accept(.accepted, active: 7))
        precondition(!joinedRebind.rebindSameDevice(to: 8, activeGeneration: 7))

        // Gate recovery reuses service/notification/authorization checks while
        // staying in the already-submitted waiting attempt (no new submission).
        let recoveryDigest = String(repeating: "a", count: 64)
        let recoveryGate = NiuProvisioningAssistGate(
            mode: .phoneHotspot, vehicleTitle: "model-A", importedVehicleID: nil,
            accountVehicle: "车A", presetDigest: recoveryDigest,
            presetName: "NIU Link+ SAME", wifiBinding: nil)
        precondition(recoveryGate.start(hasExistingAuthorizedSession: false, busy: false,
                                        selectedPresetDigest: recoveryDigest)
            == .connectSelectedDevice(peerDigest: recoveryDigest, presetName: "NIU Link+ SAME"))
        precondition(recoveryGate.connected(peerDigest: recoveryDigest, credentialLabel: "车A",
                                            selectedPresetDigest: recoveryDigest,
                                            environmentCurrent: true))
        precondition(recoveryGate.serviceMatched(true))
        precondition(recoveryGate.notificationsEnabled(credentialLabel: "车A",
                                                       selectedPresetDigest: recoveryDigest,
                                                       accountVehicle: "车A",
                                                       environmentCurrent: true))
        precondition(recoveryGate.authorizationSucceeded(
            credentialLabel: "车A", selectedPresetDigest: recoveryDigest,
            accountVehicle: "车A", environmentCurrent: true))
        recoveryGate.markWaitingForNetwork()
        precondition(recoveryGate.state == .waitingForNetwork && recoveryGate.canSubmit)
        precondition(recoveryGate.beginSameDeviceRecovery())
        precondition(recoveryGate.state == .connecting)
        precondition(recoveryGate.connected(peerDigest: recoveryDigest, credentialLabel: "车A",
                                            selectedPresetDigest: recoveryDigest,
                                            environmentCurrent: true),
                     "recovery .connecting must pass gate.connected before service/notifications/auth")
        precondition(!recoveryGate.completeSameDeviceRecovery())
        precondition(recoveryGate.serviceMatched(true))
        precondition(recoveryGate.notificationsEnabled(credentialLabel: "车A",
                                                       selectedPresetDigest: recoveryDigest,
                                                       accountVehicle: "车A",
                                                       environmentCurrent: true))
        precondition(recoveryGate.completeSameDeviceRecovery())
        precondition(recoveryGate.state == .waitingForNetwork && recoveryGate.canSubmit)
        recoveryGate.cancel()
        precondition(!recoveryGate.beginSameDeviceRecovery())

        // Bounded recovery state: 800 ms delay, exactly 4 attempts, stop on
        // rejection/cancel and stale tokens cannot resume.
        precondition(NiuPhoneHotspotRecovery.retryDelay == 0.8)
        precondition(NiuPhoneHotspotRecovery.maxAttempts == 4)
        precondition(NiuPhoneHotspotRecovery.attemptTimeout > 0)
        var recovery = NiuPhoneHotspotRecovery()
        precondition(!recovery.arm(identity: "   "))
        precondition(recovery.phase == .cancelled)
        precondition(recovery.arm(identity: "same-device"))
        precondition(!recovery.beginAfterDisconnect(at: 10, allowed: false))
        precondition(recovery.beginAfterDisconnect(at: 10, allowed: true))
        precondition(recovery.isRecovering && recovery.phase == .waiting)
        precondition(abs(recovery.delayRemaining(at: 10) - 0.8) < 0.0001)
        precondition(recovery.nextAttempt(at: 10.79) == nil)
        guard let first = recovery.nextAttempt(at: 10.8) else {
            preconditionFailure("first bounded recovery attempt must start at 800ms")
        }
        precondition(first.attempt == 1 && recovery.phase == .connecting)
        precondition(!recovery.failAttempt(token: first.token + 1, at: 10.9))
        precondition(recovery.connected(token: first.token))
        precondition(recovery.phase == .waitingAuthorization)
        precondition(recovery.failAttempt(token: first.token, at: 10.9))
        precondition(recovery.phase == .waiting)
        precondition(abs(recovery.delayRemaining(at: 10.9) - 0.8) < 0.0001)
        var attemptTime = 10.9 + NiuPhoneHotspotRecovery.retryDelay
        for attemptNumber in 2...3 {
            precondition(recovery.nextAttempt(at: attemptTime - 0.001) == nil)
            guard let next = recovery.nextAttempt(at: attemptTime) else {
                preconditionFailure("bounded attempt \(attemptNumber) must be available")
            }
            precondition(next.attempt == attemptNumber)
            precondition(recovery.connected(token: next.token))
            let failedAt = attemptTime + 0.1
            precondition(recovery.failAttempt(token: next.token, at: failedAt),
                         "attempt \(attemptNumber) schedules next")
            attemptTime = failedAt + NiuPhoneHotspotRecovery.retryDelay
        }
        precondition(recovery.nextAttempt(at: attemptTime - 0.001) == nil)
        guard let fourth = recovery.nextAttempt(at: attemptTime) else {
            preconditionFailure("fourth bounded attempt must be available")
        }
        precondition(fourth.attempt == 4)
        precondition(recovery.connected(token: fourth.token))
        precondition(!recovery.failAttempt(token: fourth.token, at: attemptTime + 0.1),
                     "fourth failure exhausts without a fifth attempt")
        precondition(recovery.phase == .exhausted && !recovery.isRecovering)
        precondition(recovery.nextAttempt(at: attemptTime + 100) == nil)

        var rejected = NiuPhoneHotspotRecovery()
        precondition(rejected.arm(identity: "same-device"))
        precondition(rejected.beginAfterDisconnect(at: 20, allowed: true))
        guard let rejectedAttempt = rejected.nextAttempt(at: 20.8) else {
            preconditionFailure("rejected recovery attempt")
        }
        precondition(rejected.connected(token: rejectedAttempt.token))
        rejected.rejectAuthorization(token: rejectedAttempt.token, reason: "denied")
        precondition(rejected.phase == .cancelled && !rejected.isRecovering)
        precondition(!rejected.failAttempt(token: rejectedAttempt.token, at: 21))
        precondition(!rejected.authorized(token: rejectedAttempt.token))
        precondition(rejected.nextAttempt(at: 100) == nil)

        var cancelled = NiuPhoneHotspotRecovery()
        precondition(cancelled.arm(identity: "same-device"))
        precondition(cancelled.beginAfterDisconnect(at: 30, allowed: true))
        guard let cancelledAttempt = cancelled.nextAttempt(at: 30.8) else {
            preconditionFailure("cancel recovery attempt")
        }
        cancelled.cancel(reason: "user")
        precondition(cancelled.phase == .cancelled && !cancelled.isRecovering)
        precondition(!cancelled.connected(token: cancelledAttempt.token))
        precondition(!cancelled.authorized(token: cancelledAttempt.token))

        // A second drop in the same resumed transaction keeps the used attempt
        // count and the original deadline instead of restarting the budget.
        var repeated = NiuPhoneHotspotRecovery()
        precondition(repeated.arm(identity: "same-device", deadline: 20))
        precondition(repeated.beginAfterDisconnect(at: 10, allowed: true))
        guard let repeatedFirst = repeated.nextAttempt(at: 10.8) else {
            preconditionFailure("first repeated-drop attempt")
        }
        precondition(repeated.connected(token: repeatedFirst.token))
        precondition(repeated.authorized(token: repeatedFirst.token))
        precondition(repeated.attemptCount == 1 && repeated.phase == .resumed)
        precondition(repeated.beginAfterDisconnect(at: 11.5, allowed: true))
        precondition(repeated.attemptCount == 1, "repeated drop must not reset attempt count")
        guard let repeatedSecond = repeated.nextAttempt(at: 12.3) else {
            preconditionFailure("second repeated-drop attempt")
        }
        precondition(repeatedSecond.attempt == 2)

        var finiteBudget = NiuPhoneHotspotRecovery()
        precondition(finiteBudget.arm(identity: "same-device", deadline: 12))
        precondition(!finiteBudget.beginAfterDisconnect(at: 12, allowed: true),
                     "expired transaction must not start recovery")
        precondition(finiteBudget.beginAfterDisconnect(at: 10, allowed: true))
        guard let finiteFirst = finiteBudget.nextAttempt(at: 10.8) else {
            preconditionFailure("finite-budget first attempt")
        }
        precondition(finiteBudget.failAttempt(token: finiteFirst.token, at: 10.9))
        precondition(finiteBudget.nextAttempt(
            at: 10.9 + NiuPhoneHotspotRecovery.retryDelay - 0.001) == nil)
        guard let finiteSecond = finiteBudget.nextAttempt(
            at: 10.9 + NiuPhoneHotspotRecovery.retryDelay) else {
            preconditionFailure("finite-budget second attempt")
        }
        precondition(!finiteBudget.failAttempt(token: finiteSecond.token, at: 11.8),
                     "retry beyond original deadline must not be scheduled")
        precondition(finiteBudget.phase == .exhausted)
        precondition(finiteBudget.nextAttempt(at: 12.6) == nil)
    }

    /// No-session prefill plus explicit selected-device connection, notification,
    /// authorization and one-shot continuation guards (cancel/change/timeout/duplicates).
    private static func provisioningAssist() {
        let dashboardDraft = NiuProvisioningDraft.prefill(
            mode: .instrumentWiFi, boundSSID: "NIU Link+ AP", boundPassword: "test-only")
        precondition(dashboardDraft.ssid.isEmpty && dashboardDraft.password.isEmpty)
        precondition(!dashboardDraft.prefilledFromSavedPreset)
        let joinedDraft = NiuProvisioningDraft.prefill(
            mode: .joinedNetwork, boundSSID: "home", boundPassword: "bound-only")
        precondition(joinedDraft.ssid == "home" && joinedDraft.password == "bound-only")
        precondition(joinedDraft.prefilledFromSavedPreset)
        precondition(!String(describing: joinedDraft).contains("bound-only"))
        let hotspotDraft = NiuProvisioningDraft.prefill(
            mode: .phoneHotspot, boundSSID: nil, boundPassword: nil)
        precondition(hotspotDraft.ssid.isEmpty && hotspotDraft.password.isEmpty,
                     "phone hotspot must not auto-fill an unrelated saved Wi-Fi password")
        precondition(!hotspotDraft.prefilledFromSavedPreset)
        let unboundJoinedDraft = NiuProvisioningDraft.prefill(
            mode: .joinedNetwork, boundSSID: nil, boundPassword: nil)
        precondition(unboundJoinedDraft.ssid.isEmpty && unboundJoinedDraft.password.isEmpty,
                     "unbound mode must wait for explicit local preset fill")

        let messages: [NiuProvisioningHelpState] = [
            .notSignedIn, .noBluetoothSelected, .bluetoothUnavailable, .connecting,
            .enablingNotifications, .authorizing, .unsupportedVehicle, .busy,
            .waitingForNetwork, .failed("test failure"), .ready, .cancelled, .timedOut
        ]
        precondition(Set(messages.map(\.message)).count == messages.count,
                     "each provisioning help state must be distinguishable")
        precondition(!NiuProvisioningHelpState.notSignedIn.isActive)
        precondition(NiuProvisioningHelpState.connecting.isActive)
        precondition(NiuProvisioningHelpState.timedOut.isTerminalFailure)

        func makeGate(account: String = "vehicle-A", digest: String = "digest-1") -> NiuProvisioningAssistGate {
            NiuProvisioningAssistGate(
                mode: .phoneHotspot, vehicleTitle: "model-A", importedVehicleID: nil,
                accountVehicle: account, presetDigest: digest, presetName: "NIU Link+ TEST",
                wifiBinding: nil)
        }

        let busy = makeGate()
        precondition(busy.start(hasExistingAuthorizedSession: false, busy: true) == .stop(.busy))
        precondition(!busy.canSubmit)
        let unsigned = makeGate(account: "   ")
        precondition(unsigned.start(hasExistingAuthorizedSession: false, busy: false) == .stop(.notSignedIn))
        let noPreset = makeGate(digest: "")
        precondition(noPreset.start(hasExistingAuthorizedSession: false, busy: false) == .stop(.noBluetoothSelected))
        let noPresetName = NiuProvisioningAssistGate(
            mode: .joinedNetwork, vehicleTitle: "model-A", importedVehicleID: nil,
            accountVehicle: "vehicle-A", presetDigest: "digest-1", presetName: "", wifiBinding: nil)
        precondition(noPresetName.start(hasExistingAuthorizedSession: false, busy: false) == .stop(.noBluetoothSelected))
        let changedPreset = makeGate()
        precondition(changedPreset.start(hasExistingAuthorizedSession: false, busy: false,
                                         selectedPresetDigest: "digest-2") == .stop(.noBluetoothSelected))
        let existing = NiuProvisioningAssistGate(
            mode: .phoneHotspot, vehicleTitle: "model-A", importedVehicleID: nil,
            accountVehicle: "vehicle-A", presetDigest: "digest-1", presetName: "NIU Link+ TEST",
            wifiBinding: nil, boundPeerDigest: "digest-1")
        precondition(existing.start(hasExistingAuthorizedSession: true, busy: false,
                                    selectedPresetDigest: "digest-1") == .useExistingAuthorization)
        let busyAfterAuth = makeGate()
        precondition(busyAfterAuth.start(hasExistingAuthorizedSession: false, busy: false,
                                         hasExistingConnection: true) == .stop(.busy))

        let gate = makeGate()
        precondition(gate.start(hasExistingAuthorizedSession: false, busy: false,
                                selectedPresetDigest: "digest-1") ==
                     .connectSelectedDevice(peerDigest: "digest-1", presetName: "NIU Link+ TEST"))
        precondition(!gate.targetDiscovered(peerDigest: "digest-other", selectedPresetDigest: "digest-1"),
                     "only the selected preset may connect")
        precondition(gate.targetDiscovered(peerDigest: "digest-1", selectedPresetDigest: "digest-1"))
        precondition(!gate.connected(peerDigest: "digest-other", credentialLabel: "vehicle-A",
                                     selectedPresetDigest: "digest-1", environmentCurrent: true))
        precondition(gate.state.isTerminalFailure, "wrong peer must stop before notifications/auth")
        precondition(!gate.notificationsEnabled(credentialLabel: "vehicle-A",
                                                selectedPresetDigest: "digest-1",
                                                accountVehicle: "vehicle-A",
                                                environmentCurrent: true))

        let wrongAccount = makeGate()
        precondition(wrongAccount.start(hasExistingAuthorizedSession: false, busy: false,
                                        selectedPresetDigest: "digest-1") ==
                     .connectSelectedDevice(peerDigest: "digest-1", presetName: "NIU Link+ TEST"))
        precondition(!wrongAccount.connected(peerDigest: "digest-1", credentialLabel: "vehicle-B",
                                             selectedPresetDigest: "digest-1", environmentCurrent: true),
                     "credential mismatch must be caught right after connecting")
        precondition(wrongAccount.state.isTerminalFailure)

        let happy = makeGate()
        _ = happy.start(hasExistingAuthorizedSession: false, busy: false,
                        selectedPresetDigest: "digest-1")
        precondition(happy.connected(peerDigest: "digest-1", credentialLabel: "vehicle-A",
                                     selectedPresetDigest: "digest-1", environmentCurrent: true))
        precondition(happy.serviceMatched(true))
        precondition(happy.state == .enablingNotifications)
        precondition(!happy.notificationsEnabled(credentialLabel: "vehicle-A",
                                                 selectedPresetDigest: "digest-2",
                                                 accountVehicle: "vehicle-A",
                                                 environmentCurrent: true),
                     "preset change before authorization must stop the flow")
        precondition(happy.state.isTerminalFailure)

        let mismatch = makeGate()
        _ = mismatch.start(hasExistingAuthorizedSession: false, busy: false,
                           selectedPresetDigest: "digest-1")
        precondition(mismatch.connected(peerDigest: "digest-1", credentialLabel: "vehicle-A",
                                        selectedPresetDigest: "digest-1", environmentCurrent: true))
        precondition(!mismatch.serviceMatched(false))
        precondition(mismatch.state == .unsupportedVehicle)

        let auth = makeGate()
        _ = auth.start(hasExistingAuthorizedSession: false, busy: false,
                       selectedPresetDigest: "digest-1")
        precondition(auth.connected(peerDigest: "digest-1", credentialLabel: "vehicle-A",
                                    selectedPresetDigest: "digest-1", environmentCurrent: true))
        precondition(auth.serviceMatched(true))
        precondition(!auth.notificationsEnabled(credentialLabel: "vehicle-A",
                                                selectedPresetDigest: "digest-1",
                                                accountVehicle: "vehicle-A",
                                                environmentCurrent: false),
                     "mode/vehicle/UI change must stop before authorization")
        precondition(auth.state.isTerminalFailure)

        let notify = makeGate()
        _ = notify.start(hasExistingAuthorizedSession: false, busy: false,
                         selectedPresetDigest: "digest-1")
        precondition(notify.isAwaitingConnection)
        precondition(notify.connected(peerDigest: "digest-1", credentialLabel: "vehicle-A",
                                      selectedPresetDigest: "digest-1", environmentCurrent: true))
        precondition(notify.isAwaitingConnection)
        precondition(notify.serviceMatched(true))
        precondition(notify.state == .enablingNotifications && notify.isAwaitingConnection)
        precondition(notify.notificationsEnabled(credentialLabel: "vehicle-A",
                                                 selectedPresetDigest: "digest-1",
                                                 accountVehicle: "vehicle-A",
                                                 environmentCurrent: true))
        precondition(notify.state == .authorizing && notify.isAwaitingConnection)
        precondition(!notify.authorizationSucceeded(credentialLabel: "vehicle-A",
                                                    selectedPresetDigest: "digest-2",
                                                    accountVehicle: "vehicle-A",
                                                    environmentCurrent: true),
                     "late authorization callback after preset change is rejected")
        precondition(!notify.canSubmit && !notify.consumeContinuation(environmentCurrent: true))

        let ready = makeGate()
        _ = ready.start(hasExistingAuthorizedSession: false, busy: false,
                        selectedPresetDigest: "digest-1")
        precondition(ready.connected(peerDigest: "digest-1", credentialLabel: "vehicle-A",
                                     selectedPresetDigest: "digest-1", environmentCurrent: true))
        precondition(ready.serviceMatched(true))
        precondition(ready.notificationsEnabled(credentialLabel: "vehicle-A",
                                                selectedPresetDigest: "digest-1",
                                                accountVehicle: "vehicle-A",
                                                environmentCurrent: true))
        precondition(ready.authorizationSucceeded(credentialLabel: "vehicle-A",
                                                  selectedPresetDigest: "digest-1",
                                                  accountVehicle: "vehicle-A",
                                                  environmentCurrent: true))
        precondition(ready.state == .ready && ready.canSubmit)
        precondition(!ready.isAwaitingConnection,
                     "authorization success must stop the connect/notification/auth timeout window")
        ready.expire()
        precondition(ready.state == .ready && ready.canSubmit,
                     "late connection timeout must not cut an authorized session")
        precondition(ready.pageReturn(sessionCurrent: true, pageVisible: true, remainingChecks: 30) == .cancel)
        precondition(ready.consumeContinuation(environmentCurrent: true),
                     "first authorization continuation proceeds")
        precondition(ready.pageReturn(sessionCurrent: true, pageVisible: false, remainingChecks: 30) == .wait)
        precondition(ready.pageReturn(sessionCurrent: true, pageVisible: false, remainingChecks: 0) == .cancel)
        precondition(ready.pageReturn(sessionCurrent: false, pageVisible: true, remainingChecks: 29) == .cancel)
        precondition(ready.pageReturn(sessionCurrent: true, pageVisible: true, remainingChecks: 29) == .proceed)
        precondition(!ready.consumeContinuation(environmentCurrent: true),
                     "duplicate authorization callback cannot submit again")
        ready.markWaitingForNetwork()
        precondition(ready.pageReturn(sessionCurrent: true, pageVisible: true, remainingChecks: 28) == .cancel)
        precondition(ready.state == .waitingForNetwork && ready.canSubmit,
                     "progress to waiting-for-network keeps the already-authorized path alive")
        precondition(!ready.isAwaitingConnection && ready.isActive)
        ready.expire()
        precondition(ready.state == .waitingForNetwork && ready.canSubmit,
                     "waiting-for-network relies on existing provisioning timeouts, not auth timeout")
        precondition(!ready.authorizationSucceeded(credentialLabel: "vehicle-A",
                                                   selectedPresetDigest: "digest-1",
                                                   accountVehicle: "vehicle-A",
                                                   environmentCurrent: true),
                     "duplicate authorization callback cannot re-arm submission")
        precondition(ready.state == .waitingForNetwork && ready.canSubmit,
                     "a duplicate late callback must not invalidate the already authorized submission")
        precondition(!ready.environmentMatches(mode: .phoneHotspot, accountVehicle: "vehicle-B",
                                               selectedPresetDigest: "digest-1", vehicleTitle: "model-A",
                                               importedVehicleID: nil, wifiBinding: nil),
                     "account/vehicle change after authorization blocks continuation")

        let cancelled = makeGate()
        _ = cancelled.start(hasExistingAuthorizedSession: false, busy: false,
                            selectedPresetDigest: "digest-1")
        precondition(cancelled.connected(peerDigest: "digest-1", credentialLabel: "vehicle-A",
                                         selectedPresetDigest: "digest-1", environmentCurrent: true))
        cancelled.cancel()
        precondition(cancelled.state == .cancelled && !cancelled.isActive && !cancelled.canSubmit)
        precondition(!cancelled.serviceMatched(true))
        precondition(!cancelled.notificationsEnabled(credentialLabel: "vehicle-A",
                                                     selectedPresetDigest: "digest-1",
                                                     accountVehicle: "vehicle-A",
                                                     environmentCurrent: true))
        precondition(!cancelled.authorizationSucceeded(credentialLabel: "vehicle-A",
                                                       selectedPresetDigest: "digest-1",
                                                       accountVehicle: "vehicle-A",
                                                       environmentCurrent: true))
        precondition(!cancelled.consumeContinuation(environmentCurrent: true))

        let expired = makeGate()
        _ = expired.start(hasExistingAuthorizedSession: false, busy: false,
                          selectedPresetDigest: "digest-1")
        expired.expire()
        precondition(expired.state == .timedOut && !expired.isActive && !expired.canSubmit)
        precondition(!expired.targetDiscovered(peerDigest: "digest-1", selectedPresetDigest: "digest-1"))
        precondition(!expired.consumeContinuation(environmentCurrent: true))
        do {
            let late = makeGate()
            _ = late.start(hasExistingAuthorizedSession: false, busy: false,
                           selectedPresetDigest: "digest-1")
            precondition(late.connected(peerDigest: "digest-1", credentialLabel: "vehicle-A",
                                        selectedPresetDigest: "digest-1", environmentCurrent: true))
            precondition(late.serviceMatched(true))
            precondition(late.notificationsEnabled(credentialLabel: "vehicle-A",
                                                   selectedPresetDigest: "digest-1",
                                                   accountVehicle: "vehicle-A",
                                                   environmentCurrent: true))
            precondition(late.authorizationSucceeded(credentialLabel: "vehicle-A",
                                                     selectedPresetDigest: "digest-1",
                                                     accountVehicle: "vehicle-A",
                                                     environmentCurrent: true))
            late.expire()
            precondition(late.state == .ready && late.canSubmit,
                         "late timeout after authorization must not expire the gate")
            precondition(late.consumeContinuation(environmentCurrent: true))
        }

        // A new provisioning request after a completed authorization gets a fresh gate.
        let next = makeGate()
        precondition(next.start(hasExistingAuthorizedSession: false, busy: false,
                                selectedPresetDigest: "digest-1") ==
                     .connectSelectedDevice(peerDigest: "digest-1", presetName: "NIU Link+ TEST"),
                     "a completed authorization must not block a later provisioning request")

        let env = makeGate()
        _ = env.start(hasExistingAuthorizedSession: false, busy: false,
                      selectedPresetDigest: "digest-1")
        precondition(env.environmentMatches(mode: .phoneHotspot, accountVehicle: "vehicle-A",
                                            selectedPresetDigest: "digest-1", vehicleTitle: "model-A",
                                            importedVehicleID: nil, wifiBinding: nil))
        precondition(!env.environmentMatches(mode: .joinedNetwork, accountVehicle: "vehicle-A",
                                             selectedPresetDigest: "digest-1", vehicleTitle: "model-A",
                                             importedVehicleID: nil, wifiBinding: nil))
        precondition(!env.environmentMatches(mode: .phoneHotspot, accountVehicle: "vehicle-B",
                                             selectedPresetDigest: "digest-1", vehicleTitle: "model-A",
                                             importedVehicleID: nil, wifiBinding: nil))
        precondition(!env.environmentMatches(mode: .phoneHotspot, accountVehicle: "vehicle-A",
                                             selectedPresetDigest: "digest-2", vehicleTitle: "model-A",
                                             importedVehicleID: nil, wifiBinding: nil))
        precondition(!env.environmentMatches(mode: .phoneHotspot, accountVehicle: "vehicle-A",
                                             selectedPresetDigest: "digest-1", vehicleTitle: "model-B",
                                             importedVehicleID: nil, wifiBinding: nil))
        precondition(!env.environmentMatches(mode: .phoneHotspot, accountVehicle: "vehicle-A",
                                             selectedPresetDigest: "digest-1", vehicleTitle: "model-A",
                                             importedVehicleID: "preset-other", wifiBinding: nil))
        precondition(!env.environmentMatches(mode: .phoneHotspot, accountVehicle: "vehicle-A",
                                             selectedPresetDigest: "digest-1", vehicleTitle: "model-A",
                                             importedVehicleID: nil, wifiBinding: "other"))
        let unavailable = makeGate()
        _ = unavailable.start(hasExistingAuthorizedSession: false, busy: false,
                              selectedPresetDigest: "digest-1")
        precondition(unavailable.bluetoothUnavailable() == .bluetoothUnavailable)
        precondition(unavailable.state.isTerminalFailure)
        precondition(!unavailable.connected(peerDigest: "digest-1", credentialLabel: "vehicle-A",
                                            selectedPresetDigest: "digest-1", environmentCurrent: true))
    }

    /// Dual-device exact binding, honest labels and pre-send provisioning guards.
    private static func doubleBluetoothProvisioning() {
        let digestA = String(repeating: "a", count: 64)
        let digestB = String(repeating: "b", count: 64)
        let declaredManual = ["dashboard_ble": true, "wifi_navigation": true, "sup_conf_network": false]
        let declaredConfigured = ["dashboard_ble": true, "wifi_navigation": true, "sup_conf_network": true]
        let vehicleA = NiuPresetVehicleIdentity(label: "车A", bleName: "NIU Link+ SAME",
                                                 flags: declaredManual, boundPeerDigest: digestA,
                                                 protocolVersion: 20)
        let vehicleUnbound = NiuPresetVehicleIdentity(label: "车A", bleName: "NIU Link+ SAME",
                                                       flags: declaredManual, boundPeerDigest: nil,
                                                       protocolVersion: 20)
        let vehicleLegacy = NiuPresetVehicleIdentity(label: "旧车", bleName: "NIU Link+ SAME",
                                                      flags: [:], boundPeerDigest: nil,
                                                      protocolVersion: 20)

        // Two different devices with the same advertised name and tail: only the
        // exact Keychain-bound UUID digest is the current vehicle.
        precondition(NiuPresetTargetPolicy.match(presetName: "NIU Link+ SAME", digest: digestA,
                                                  vehicle: vehicleA) == .currentVehicleBound)
        precondition(NiuPresetTargetPolicy.match(presetName: "NIU Link+ SAME", digest: digestB,
                                                  vehicle: vehicleA) == .sameNameUnverified)
        // Display-only NIU Link scan hints: normalization, late names, order and eviction.
        precondition(NiuBLEDiscoveryPolicy.isNIULinkName("NIU Link+ SAME"))
        precondition(NiuBLEDiscoveryPolicy.isNIULinkName(" niu-link_9913 "))
        precondition(NiuBLEDiscoveryPolicy.isNIULinkName("NIU Link 9913"))
        precondition(NiuBLEDiscoveryPolicy.isNIULinkName("NIU Link"))
        precondition(!NiuBLEDiscoveryPolicy.isNIULinkName("NIU Linker"))
        precondition(!NiuBLEDiscoveryPolicy.isNIULinkName(nil))
        precondition(NiuBLEDiscoveryPolicy.preferredName(
            peripheralName: "BLE Device", advertisedName: "NIU Link 9913",
            learnedName: "未命名设备", preferNIULink: true) == "NIU Link 9913")
        precondition(NiuBLEDiscoveryPolicy.preferredName(
            peripheralName: "BLE Device", advertisedName: nil,
            learnedName: "NIU Link 9913", preferNIULink: true) == "NIU Link 9913")
        precondition(NiuBLEDiscoveryPolicy.preferredName(
            peripheralName: "BLE Device", advertisedName: "NIU Link 9913",
            learnedName: nil, preferNIULink: false) == "BLE Device")
        precondition(NiuBLEDiscoveryPolicy.sectionRank(isPriority: true, isNIULink: true) == 0)
        precondition(NiuBLEDiscoveryPolicy.sectionRank(isPriority: false, isNIULink: true) == 1)
        precondition(NiuBLEDiscoveryPolicy.sectionRank(isPriority: false, isNIULink: false) == 2)
        precondition(NiuBLEDiscoveryPolicy.evictionVictimIndex(
            candidateNames: ["NIU Link 1", "Other", "Other 2"],
            incomingProtected: false, incomingIsNIULink: true) == 2)
        precondition(NiuBLEDiscoveryPolicy.evictionVictimIndex(
            candidateNames: ["Other", "Other 2", "NIU Link 1"],
            incomingProtected: false, incomingIsNIULink: false) == nil)
        precondition(NiuBLEDiscoveryPolicy.evictionVictimIndex(
            candidateNames: ["NIU Link 1"], incomingProtected: false,
            incomingIsNIULink: false) == nil)
        precondition(NiuBLEDiscoveryPolicy.evictionVictimIndex(
            candidateNames: ["NIU Link 1", "NIU Link 2"],
            incomingProtected: false, incomingIsNIULink: true) == nil)
        precondition(NiuBLEDiscoveryPolicy.evictionVictimIndex(
            candidateNames: ["NIU Link 1", "Other"], incomingProtected: true,
            incomingIsNIULink: false) == 1)
        precondition(NiuBLEDiscoveryPolicy.evictionVictimIndex(
            candidateNames: ["NIU Link 1", "NIU Link 2"],
            incomingProtected: true, incomingIsNIULink: false) == 1)
        precondition(NiuBLEDiscoveryPolicy.evictionVictimIndex(
            candidateNames: [], incomingProtected: true,
            incomingIsNIULink: false) == nil)
        precondition(NiuPresetTargetPolicy.isBoundConflict(digest: digestB, vehicle: vehicleA))
        precondition(!NiuPresetTargetPolicy.isBoundConflict(digest: digestA, vehicle: vehicleA))
        precondition(!NiuPresetTargetPolicy.isBoundConflict(digest: digestB, vehicle: vehicleUnbound))
        precondition(!NiuPresetTargetPolicy.isBoundConflict(digest: digestB, vehicle: vehicleLegacy))
        let tailConflict = NiuPresetVehicleIdentity(label: "车A", bleName: "NIU Link+ 111ABC",
                                                     flags: declaredManual, boundPeerDigest: nil,
                                                     protocolVersion: 20)
        precondition(NiuPresetTargetPolicy.match(presetName: "NIU Link+ 222ABC", digest: digestB,
                                                  vehicle: tailConflict) == .saved)
        let saved = [NiuPresetSummary(name: "NIU Link+ SAME", digest: digestB),
                     NiuPresetSummary(name: "NIU Link+ SAME", digest: digestA)]
        let sorted = NiuPresetTargetPolicy.sortedSaved(saved, vehicle: vehicleA)
        precondition(sorted.first?.digest == digestA && sorted.last?.digest == digestB)
        precondition(NiuPresetTargetPolicy.resolve(selected: nil, saved: saved, vehicle: vehicleA) ==
            .target(name: "NIU Link+ SAME", digest: digestA,
                    source: .boundCurrentVehicle, matchedCurrentVehicle: true))
        precondition(NiuPresetTargetPolicy.resolve(
            selected: NiuPresetSummary(name: "另一台", digest: digestB), saved: saved, vehicle: vehicleA) ==
            .conflict(selectedName: "另一台", selectedDigest: digestB,
                      currentVehicleName: "车A", boundDigest: digestA))
        precondition(NiuPresetTargetPolicy.resolve(
            selected: NiuPresetSummary(name: "NIU Link+ SAME", digest: digestA), saved: saved, vehicle: vehicleA) ==
            .target(name: "NIU Link+ SAME", digest: digestA,
                    source: .explicitSelection, matchedCurrentVehicle: true))
        let unsavedAuto = NiuPresetTargetPolicy.resolve(
            selected: nil, saved: [NiuPresetSummary(name: "其他", digest: digestB)], vehicle: vehicleA)
        precondition(unsavedAuto == .target(name: "车A", digest: digestA,
                                            source: .boundCurrentVehicle, matchedCurrentVehicle: true))
        // Unbound `permits(nil)` style credentials never auto-locate by name.
        precondition(NiuPresetTargetPolicy.resolve(selected: nil, saved: saved, vehicle: vehicleUnbound) == .noSelection)
        precondition(NiuPresetTargetPolicy.match(presetName: "NIU Link+ SAME", digest: digestB,
                                                  vehicle: vehicleUnbound) == .sameNameUnverified)
        precondition(NiuPresetTargetPolicy.resolve(
            selected: NiuPresetSummary(name: "NIU Link+ SAME", digest: digestB), saved: saved, vehicle: vehicleUnbound) ==
            .target(name: "NIU Link+ SAME", digest: digestB,
                    source: .explicitSelection, matchedCurrentVehicle: false))
        precondition(NiuPresetTargetPolicy.resolve(selected: nil, saved: saved, vehicle: vehicleLegacy) == .noSelection)

        // Labels keep vehicle declaration, configured-network reference and verified session separate.
        let pendingDisplay = NiuProvisioningCapabilityPolicy.display(
            flags: declaredManual, verifiedAuthorized: false, sameDeviceBound: false)
        precondition(pendingDisplay.dashboardBluetooth == CWL("仪表蓝牙：车辆声明支持"))
        precondition(pendingDisplay.provisioning == CWL("配网待验证"))
        precondition(pendingDisplay.configuredNetwork == CWL("已配置网络未声明"))
        let legacyDisplay = NiuProvisioningCapabilityPolicy.display(
            flags: [:], verifiedAuthorized: false, sameDeviceBound: false)
        precondition(legacyDisplay.dashboardBluetooth == CWL("仪表蓝牙：未知"))
        precondition(legacyDisplay.configuredNetwork == CWL("已配置网络未知"))
        precondition(NiuProvisioningCapabilityPolicy.display(flags: ["dashboard_ble": false],
                                                             verifiedAuthorized: false, sameDeviceBound: false)
                        .dashboardBluetooth == CWL("仪表蓝牙：车辆未声明"))
        let supportedDisplay = NiuProvisioningCapabilityPolicy.display(
            flags: declaredConfigured, mode: .phoneHotspot,
            verifiedAuthorized: true, sameDeviceBound: true, modeSupported: true)
        precondition(supportedDisplay.provisioning == CWL("支持配网"))
        precondition(supportedDisplay.configuredNetwork == CWL("已配置网络参考"))
        precondition(NiuProvisioningCapabilityPolicy.display(
            flags: declaredConfigured, mode: .phoneHotspot,
            verifiedAuthorized: false, sameDeviceBound: true, modeSupported: true).provisioning == CWL("配网待验证"))
        precondition(NiuProvisioningCapabilityPolicy.display(
            flags: declaredConfigured, mode: .phoneHotspot,
            verifiedAuthorized: true, sameDeviceBound: false, modeSupported: true).provisioning == CWL("配网待验证"))
        precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .phoneHotspot, flags: declaredManual, sessionProtocolVersion: 20, credentialProtocolVersion: 20))
        precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .joinedNetwork, flags: declaredManual, sessionProtocolVersion: 20, credentialProtocolVersion: 20))
        precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .phoneHotspot, flags: ["wifi_navigation": true],
            sessionProtocolVersion: 21, credentialProtocolVersion: 21),
            "unknown sup_conf_network stays pending, not false")
        var wifiWithoutPhotos = declaredConfigured
        wifiWithoutPhotos["bluetooth_pic_navigation"] = false
        precondition(NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .phoneHotspot, flags: wifiWithoutPhotos, sessionProtocolVersion: 21, credentialProtocolVersion: 21))
        precondition(NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .instrumentWiFi, flags: wifiWithoutPhotos, sessionProtocolVersion: 20, credentialProtocolVersion: 20))
        precondition(NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .phoneHotspot, flags: declaredConfigured, sessionProtocolVersion: 21, credentialProtocolVersion: 21))
        precondition(NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .instrumentWiFi, flags: declaredConfigured, sessionProtocolVersion: 20, credentialProtocolVersion: 20))
        precondition(NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .phoneHotspot, flags: declaredManual, sessionProtocolVersion: 21, credentialProtocolVersion: 20))
        precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .wifiDirectP2P, flags: declaredConfigured, sessionProtocolVersion: 20, credentialProtocolVersion: 20))

        let snapshot = NiuProvisioningDispatchSnapshot(
            mode: .phoneHotspot, accountVehicle: "车A", targetName: "NIU Link+ SAME",
            targetDigest: digestA, targetIsAutomatic: false, sessionGeneration: 7, userConfirmed: true)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext()) == nil)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot,
                                                         context: dispatchContext(mode: .joinedNetwork)) == .capabilityUnsupported)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot,
                                                         context: dispatchContext(targetDigest: digestB)) == .presetConflict)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(bound: nil)) == .deviceUnverified)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(connected: digestB)) == .deviceUnverified)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(bound: digestB, connected: digestB)) == .deviceUnverified)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(selected: digestB)) == .presetConflict)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(selected: nil)) == .presetConflict)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(account: "车B")) == .accountChanged)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(expectedAccount: "车B")) == .accountChanged)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(setupName: "车B")) == .accountChanged)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(authorized: false)) == .authorizationLost)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(credential: false)) == .authorizationLost)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(sessionGeneration: 8)) == .sessionChanged)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(expectedGeneration: 8)) == .sessionChanged)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(cancelled: true)) == .cancelled)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(confirmed: false)) == .notConfirmed)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(busy: true)) == .busy)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(idle: false)) == .busy)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(supportsMode: false)) == .capabilityUnsupported)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(flags: ["wifi_navigation": true])) == .capabilityUnsupported)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(sessionProtocol: 21, credentialProtocol: 20)) == nil)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot,
            context: dispatchContext(sessionProtocol: 20, credentialProtocol: 20)) == .capabilityUnsupported)
        precondition(NiuProvisioningDispatchPolicy.apply(snapshot, context: dispatchContext(flags: declaredConfigured)) == nil)

        let automaticSnapshot = NiuProvisioningDispatchSnapshot(
            mode: .phoneHotspot, accountVehicle: "车A", targetName: "NIU Link+ SAME",
            targetDigest: digestA, targetIsAutomatic: true, sessionGeneration: 7, userConfirmed: true)
        precondition(NiuProvisioningDispatchPolicy.apply(automaticSnapshot, context: dispatchContext(selected: nil)) == nil)
        precondition(NiuProvisioningDispatchPolicy.apply(automaticSnapshot, context: dispatchContext(selected: digestB)) == .presetConflict)

        let reuse = makeTestGate()
        precondition(reuse.start(hasExistingAuthorizedSession: true, busy: false,
                                 selectedPresetDigest: digestA) == .useExistingAuthorization)
        let reuseUnbound = makeTestGate(bound: nil)
        precondition(reuseUnbound.start(hasExistingAuthorizedSession: true, busy: false,
                                        selectedPresetDigest: digestA) != .useExistingAuthorization)
        precondition(reuseUnbound.state.isTerminalFailure)
        let reuseOtherBound = makeTestGate(bound: digestB)
        precondition(reuseOtherBound.start(hasExistingAuthorizedSession: true, busy: false,
                                           selectedPresetDigest: digestA) != .useExistingAuthorization)
        let autoGate = makeTestGate(automatic: true)
        precondition(autoGate.start(hasExistingAuthorizedSession: false, busy: false,
                                    selectedPresetDigest: nil) ==
            .connectSelectedDevice(peerDigest: digestA, presetName: "NIU Link+ SAME"))
        precondition(autoGate.targetDiscovered(peerDigest: digestA, selectedPresetDigest: nil))
        precondition(!autoGate.targetDiscovered(peerDigest: digestB, selectedPresetDigest: nil))
        precondition(autoGate.connected(peerDigest: digestA, credentialLabel: "车A",
                                        selectedPresetDigest: nil, environmentCurrent: true))
        let autoConflict = makeTestGate(automatic: true)
        precondition(autoConflict.start(hasExistingAuthorizedSession: false, busy: false,
                                        selectedPresetDigest: digestB) == .stop(.noBluetoothSelected))
        let autoUnbound = makeTestGate(bound: nil, automatic: true)
        precondition(autoUnbound.start(hasExistingAuthorizedSession: false, busy: false,
                                       selectedPresetDigest: nil) == .stop(.noBluetoothSelected),
                     "automatic flag alone without exact Keychain binding must not connect")
        let selectionCleared = makeTestGate(automatic: false)
        precondition(selectionCleared.start(hasExistingAuthorizedSession: false, busy: false,
                                            selectedPresetDigest: nil) == .stop(.noBluetoothSelected),
                     "clearing an explicit selection must block even when a binding exists")
        let explicitUnbound = makeTestGate(digest: digestB, bound: nil)
        precondition(explicitUnbound.start(hasExistingAuthorizedSession: false, busy: false,
                                           selectedPresetDigest: digestB) ==
            .connectSelectedDevice(peerDigest: digestB, presetName: "NIU Link+ SAME"))
        precondition(explicitUnbound.connected(peerDigest: digestB, credentialLabel: "车A",
                                               selectedPresetDigest: digestB, environmentCurrent: true))
        precondition(explicitUnbound.serviceMatched(true))
        precondition(explicitUnbound.notificationsEnabled(credentialLabel: "车A",
                                                          selectedPresetDigest: digestB,
                                                          accountVehicle: "车A",
                                                          environmentCurrent: true,
                                                          currentBoundPeerDigest: nil))
        precondition(!explicitUnbound.authorizationSucceeded(credentialLabel: "车A",
                                                             selectedPresetDigest: digestB,
                                                             accountVehicle: "车A",
                                                             environmentCurrent: true,
                                                             currentBoundPeerDigest: nil,
                                                             requireVerifiedBinding: true))
        precondition(explicitUnbound.state.isTerminalFailure)
        let firstAuth = makeTestGate(digest: digestB, bound: nil)
        precondition(firstAuth.start(hasExistingAuthorizedSession: false, busy: false,
                                     selectedPresetDigest: digestB) ==
            .connectSelectedDevice(peerDigest: digestB, presetName: "NIU Link+ SAME"))
        precondition(firstAuth.connected(peerDigest: digestB, credentialLabel: "车A",
                                         selectedPresetDigest: digestB, environmentCurrent: true))
        precondition(firstAuth.serviceMatched(true))
        precondition(firstAuth.notificationsEnabled(credentialLabel: "车A",
                                                    selectedPresetDigest: digestB,
                                                    accountVehicle: "车A",
                                                    environmentCurrent: true,
                                                    currentBoundPeerDigest: nil))
        precondition(firstAuth.authorizationSucceeded(credentialLabel: "车A",
                                                     selectedPresetDigest: digestB,
                                                     accountVehicle: "车A",
                                                     environmentCurrent: true,
                                                     currentBoundPeerDigest: digestB,
                                                     requireVerifiedBinding: true))
        precondition(firstAuth.canSubmit && firstAuth.consumeContinuation(environmentCurrent: true))
        let autoAuth = makeTestGate(automatic: true)
        precondition(autoAuth.start(hasExistingAuthorizedSession: false, busy: false,
                                    selectedPresetDigest: nil) ==
            .connectSelectedDevice(peerDigest: digestA, presetName: "NIU Link+ SAME"))
        precondition(autoAuth.connected(peerDigest: digestA, credentialLabel: "车A",
                                        selectedPresetDigest: nil, environmentCurrent: true))
        precondition(autoAuth.serviceMatched(true))
        precondition(!autoAuth.notificationsEnabled(credentialLabel: "车A",
                                                    selectedPresetDigest: nil,
                                                    accountVehicle: "车A",
                                                    environmentCurrent: true,
                                                    currentBoundPeerDigest: digestB))
        precondition(autoAuth.state.isTerminalFailure)
        let unsupported = makeTestGate(automatic: true)
        _ = unsupported.start(hasExistingAuthorizedSession: false, busy: false, selectedPresetDigest: nil)
        precondition(unsupported.connected(peerDigest: digestA, credentialLabel: "车A",
                                           selectedPresetDigest: nil, environmentCurrent: true))
        precondition(unsupported.serviceMatched(true))
        precondition(unsupported.notificationsEnabled(credentialLabel: "车A",
                                                      selectedPresetDigest: nil,
                                                      accountVehicle: "车A",
                                                      environmentCurrent: true,
                                                      currentBoundPeerDigest: digestA))
        precondition(!unsupported.authorizationSucceeded(credentialLabel: "车A",
                                                         selectedPresetDigest: nil,
                                                         accountVehicle: "车A",
                                                         environmentCurrent: true,
                                                         currentBoundPeerDigest: digestA,
                                                         requireVerifiedBinding: true,
                                                         capabilitySupported: false))
        precondition(unsupported.state == .unsupportedVehicle)
        let readyAuto = makeTestGate(automatic: true)
        _ = readyAuto.start(hasExistingAuthorizedSession: false, busy: false, selectedPresetDigest: nil)
        precondition(readyAuto.connected(peerDigest: digestA, credentialLabel: "车A",
                                         selectedPresetDigest: nil, environmentCurrent: true))
        precondition(readyAuto.serviceMatched(true))
        precondition(readyAuto.notificationsEnabled(credentialLabel: "车A",
                                                    selectedPresetDigest: nil,
                                                    accountVehicle: "车A",
                                                    environmentCurrent: true,
                                                    currentBoundPeerDigest: digestA))
        precondition(readyAuto.authorizationSucceeded(credentialLabel: "车A",
                                                      selectedPresetDigest: nil,
                                                      accountVehicle: "车A",
                                                      environmentCurrent: true,
                                                      currentBoundPeerDigest: digestA,
                                                      requireVerifiedBinding: true))
        precondition(readyAuto.canSubmit && readyAuto.consumeContinuation(environmentCurrent: true))
        let envGate = makeTestGate(automatic: true)
        _ = envGate.start(hasExistingAuthorizedSession: false, busy: false, selectedPresetDigest: nil)
        precondition(envGate.environmentMatches(mode: .phoneHotspot, accountVehicle: "车A",
                                                selectedPresetDigest: nil, vehicleTitle: "model-A",
                                                importedVehicleID: nil, wifiBinding: nil,
                                                boundPeerDigest: digestA))
        precondition(!envGate.environmentMatches(mode: .phoneHotspot, accountVehicle: "车A",
                                                 selectedPresetDigest: digestB, vehicleTitle: "model-A",
                                                 importedVehicleID: nil, wifiBinding: nil,
                                                 boundPeerDigest: digestA))
        precondition(!envGate.environmentMatches(mode: .phoneHotspot, accountVehicle: "车A",
                                                 selectedPresetDigest: nil, vehicleTitle: "model-A",
                                                 importedVehicleID: nil, wifiBinding: nil,
                                                 boundPeerDigest: digestB))
    }

    private static func dispatchContext(
        mode: NiuWifiLinkMode = .phoneHotspot,
        targetDigest: String = String(repeating: "a", count: 64),
        selected: String? = String(repeating: "a", count: 64),
        bound: String? = String(repeating: "a", count: 64),
        connected: String? = String(repeating: "a", count: 64),
        authorized: Bool = true, credential: Bool = true, setupName: String = "车A",
        supportsMode: Bool = true,
        flags: [String: Bool] = ["dashboard_ble": true, "wifi_navigation": true, "sup_conf_network": false],
        sessionProtocol: Int = 21, credentialProtocol: Int = 21,
        sessionGeneration: UInt32 = 7, expectedGeneration: UInt32 = 7,
        cancelled: Bool = false, confirmed: Bool = true, busy: Bool = false,
        idle: Bool = true, account: String = "车A",
        expectedAccount: String = "车A",
        verifiedFXProTicket: Bool = false,
        model: NiuModelIdentity? = nil) -> NiuProvisioningDispatchContext {
        NiuProvisioningDispatchContext(
            mode: mode, expectedAccountVehicle: expectedAccount,
            currentAccountVehicle: account,
            expectedTargetDigest: targetDigest,
            currentSelectedPresetDigest: selected,
            boundPeerDigest: bound, connectedPeerDigest: connected,
            authorizedSessionReady: authorized, credentialMatchesCurrentDevice: credential,
            setupVehicleName: setupName, setupSupportsMode: supportsMode, flags: flags,
            sessionProtocolVersion: sessionProtocol,
            credentialProtocolVersion: credentialProtocol,
            sessionGeneration: sessionGeneration, expectedGeneration: expectedGeneration,
            cancelled: cancelled, userConfirmed: confirmed, busy: busy, navigationIdle: idle,
            verifiedFXProTicket: verifiedFXProTicket, model: model)
    }

    private static func makeTestGate(
        digest: String = String(repeating: "a", count: 64),
        bound: String? = String(repeating: "a", count: 64),
        automatic: Bool = false) -> NiuProvisioningAssistGate {
        NiuProvisioningAssistGate(
            mode: .phoneHotspot, vehicleTitle: "model-A", importedVehicleID: nil,
            accountVehicle: "车A", presetDigest: digest, presetName: "NIU Link+ SAME",
            wifiBinding: nil, boundPeerDigest: bound, targetIsAutomatic: automatic)
    }

    /// Submission-bound wait routes, failure/TCP distinction, partial/stale
    /// status handling, local WLAN history and redacted block reasons.
    private static func wifiRoutingHistoryAndReasons() {
        let profile = NiuNetworkProfile(ssid: "lab", password: "test-only")
        guard let scopeA = NiuWLANHistory.scope(boundPeerDigest: "digest-vehicle-A", model: "model-X", mode: .joinedNetwork),
              let scopeB = NiuWLANHistory.scope(boundPeerDigest: "digest-vehicle-B", model: "model-X", mode: .joinedNetwork),
              let scopeModel = NiuWLANHistory.scope(boundPeerDigest: "digest-vehicle-A", model: "model-Y", mode: .joinedNetwork),
              let scopeMode = NiuWLANHistory.scope(boundPeerDigest: "digest-vehicle-A", model: "model-X", mode: .instrumentWiFi) else {
            preconditionFailure("valid vehicle/model/mode scopes must exist")
        }
        precondition(NiuWLANHistory.scope(boundPeerDigest: "  ", model: "model-X", mode: .joinedNetwork) == nil)
        precondition(NiuWLANHistory.scope(boundPeerDigest: "digest-vehicle-A", model: "", mode: .joinedNetwork) == nil)
        precondition(scopeA != scopeB && scopeA != scopeModel && scopeA != scopeMode)
        precondition(!scopeA.contains("digest-vehicle-A") && !scopeA.contains("model-X"),
                     "stored scope key must not contain the plaintext identity/model")

        // Unknown vehicle-network capability stays protected.
        let unknownStatus = projectionStatusField(address: [192, 168, 1, 50], tcp: 2, hotspot: 3)
        let unknownLink = FakeHotspotBusiness(network: nil, status: unknownStatus)
        let unknownAdapter = NiuHotspotAdapter(unknownLink)
        let unknownSession = NiuProjectionSessionCoordinator()
        unknownSession.activate(provider: unknownAdapter, mode: .phoneHotspot,
                                localAddresses: ["192.168.1.20"])
        precondition(!unknownAdapter.supportsSetup(.phoneHotspot))
        precondition(!unknownAdapter.supportsSetup(.joinedNetwork))
        var unknownRejected = false
        unknownAdapter.submitNetwork(.joinPhoneHotspot(profile), generation: 7) { reply in
            if case .rejected = reply { unknownRejected = true }
        }
        precondition(unknownRejected && unknownLink.events.isEmpty)

        // Dashboard AP provisioning binds the wait route to the submitted
        // dashboard branch: polling must stay on TCP even when vehicle network
        // capability is true, and must never query the phone-hotspot path.
        let dashboardStatus = projectionStatusField(address: [192, 168, 1, 50], tcp: 2, hotspot: 3)
        let dashboardLink = FakeHotspotBusiness(network: true, status: dashboardStatus)
        let dashboardAdapter = NiuHotspotAdapter(dashboardLink)
        let dashboardSession = NiuProjectionSessionCoordinator()
        dashboardSession.activate(provider: dashboardAdapter, mode: .instrumentWiFi,
                                  localAddresses: ["192.168.1.20"])
        let dashboardAttempt = NiuNetworkSetupAttempt(mode: .instrumentWiFi, generation: 7)
        guard let dashboardRequest = dashboardAttempt.request(nil, active: 7) else {
            preconditionFailure("dashboard request")
        }
        dashboardAdapter.submitNetwork(dashboardRequest, generation: 7) { reply in
            precondition(dashboardAttempt.accept(reply, active: 7))
        }
        precondition(dashboardAttempt.acknowledged)
        precondition(dashboardAdapter.networkWaitRoute == .tcp)
        dashboardAdapter.refreshNetworkStatus(generation: 7)
        precondition(dashboardLink.events == ["dashboard", "tcp1"],
                     "dashboard AP polling must use the TCP route, not hotspot")
        precondition(dashboardAdapter.dashboardTCPReady)
        precondition(dashboardAdapter.dashboardServerIPv4 == "192.168.1.50")

        // Hotspot status 2 (failed) must not become TCP-ready merely because
        // the TCP byte also carries 2.
        let failedStatus = projectionStatusField(address: [192, 168, 1, 10], tcp: 2, hotspot: 2)
        let failedLink = FakeHotspotBusiness(network: false, status: failedStatus)
        let failedAdapter = NiuHotspotAdapter(failedLink)
        let failedSession = NiuProjectionSessionCoordinator()
        failedSession.activate(provider: failedAdapter, mode: .phoneHotspot,
                               localAddresses: ["192.168.1.20"])
        failedAdapter.refreshNetworkStatus(generation: 7)
        precondition(failedLink.events == ["tcp1"])
        precondition(failedAdapter.dashboardHotspotState == .failed)
        precondition(!failedAdapter.dashboardTCPReady)
        precondition(failedSession.state == .networkFailed && !failedSession.projectionInfoReady)

        // Partial status: hotspot-only waits for TCP; TCP-only waits for network.
        let partialSource = FakeProjectionSource(generation: 50)
        let partialCoordinator = NiuProjectionSessionCoordinator()
        partialCoordinator.activate(provider: partialSource, mode: .phoneHotspot,
                                    localAddresses: ["192.168.1.20"])
        partialSource.emit(projectionStatusField(address: nil, tcp: 2, hotspot: 0))
        precondition(!partialCoordinator.projectionInfoReady,
                     "phone hotspot/joined paths still require a complete address snapshot")
        partialSource.emit(Data(#"{"db_wifi_projection_info":{"hotspotConnectionStatus":3}}"#.utf8))
        precondition(partialCoordinator.state == .waitingForTCP && !partialCoordinator.projectionInfoReady)
        partialSource.emit(Data(#"{"db_wifi_projection_info":{"tcpServerStatus":2}}"#.utf8))
        precondition(partialCoordinator.state == .waitingForNetwork && !partialCoordinator.projectionInfoReady)
        partialSource.emit(Data(#"{"db_wifi_projection_info":{"tcpServreIP":"192.168.1.50","tcpServerStatus":2,"hotspotConnectionStatus":3}}"#.utf8))
        precondition(partialCoordinator.projectionInfoReady)
        partialSource.projectionSessionGeneration = 51
        precondition(partialCoordinator.projectionConnectionGeneration == 0)
        precondition(!partialCoordinator.projectionInfoReady)
        precondition(partialCoordinator.currentWiFiProjectionInfo() == nil)

        // A failed/empty refresh clears the adapter's previous ready address.
        let staleLink = FakeHotspotBusiness(network: false, status: dashboardStatus)
        let staleAdapter = NiuHotspotAdapter(staleLink)
        let staleSession = NiuProjectionSessionCoordinator()
        staleSession.activate(provider: staleAdapter, mode: .phoneHotspot,
                              localAddresses: ["192.168.1.20"])
        staleAdapter.refreshNetworkStatus(generation: 7)
        precondition(staleAdapter.dashboardTCPReady && staleAdapter.dashboardServerIPv4 != nil)
        staleLink.status = nil
        var staleFresh = true
        staleAdapter.refreshNetworkStatus(generation: 7) { staleFresh = $0 }
        precondition(!staleFresh)
        precondition(!staleAdapter.dashboardTCPReady && staleAdapter.dashboardServerIPv4 == nil)
        precondition(staleAdapter.dashboardHotspotState == .unknown)
        let staleEvents = staleLink.events.count
        staleLink.generation = 8
        staleAdapter.refreshNetworkStatus(generation: 7)
        precondition(staleLink.events.count == staleEvents)

        // Redacted block reasons stay distinct and classify observe/reuse/failure.
        precondition(NiuProvisioningBlockReason.from(reply: .observing, mode: .phoneHotspot) == .some(.observing))
        precondition(NiuProvisioningBlockReason.from(reply: .reusing, mode: .phoneHotspot) == .some(.reused))
        precondition(NiuProvisioningBlockReason.from(reply: .statusCode(1), mode: .phoneHotspot) == .some(.failed))
        precondition(NiuProvisioningBlockReason.from(reply: .channelOccupied, mode: .joinedNetwork) == .some(.failed))
        precondition(NiuProvisioningBlockReason.from(reply: .accepted, mode: .phoneHotspot) == nil)
        precondition(NiuProvisioningBlockReason.from(reply: .dashboardRequested, mode: .instrumentWiFi) == nil)
        precondition(NiuProvisioningBlockReason.from(rejection: .foreignSubnet(local: ["192.168.1.2"],
                                                                              target: "10.0.0.3")) == .subnetMismatch)
        precondition(NiuProvisioningBlockReason.from(rejection: .selfAddress) == .invalidAddress)
        precondition(NiuProvisioningBlockReason.from(rejection: .notConnected(.connecting)) == .notConnected)
        precondition(NiuProvisioningBlockReason.from(rejection: .modeNotSupported(.joinedNetwork)) == .capabilityUnknown)
        precondition(!NiuProvisioningBlockReason.observing.isTerminalFailure)
        precondition(!NiuProvisioningBlockReason.reused.isTerminalFailure)
        precondition(NiuProvisioningBlockReason.timedOut.isTerminalFailure)
        let reasons: [NiuProvisioningBlockReason] = [
            .notConnected, .notificationsNotReady, .notAuthorized, .vehicleMismatch,
            .capabilityUnknown, .navigationBusy, .observing, .reused, .failed, .timedOut,
            .invalidAddress, .subnetMismatch, .sessionChanged, .cancelled
        ]
        precondition(Set(reasons.map(\.title)).count == reasons.count)
        precondition(Set(reasons.map(\.message)).count == reasons.count)
        precondition(Set(reasons.map(\.logLabel)).count == reasons.count)

        // Structured gate block reasons stay available on real failures.
        let busyGate = NiuProvisioningAssistGate(
            mode: .phoneHotspot, vehicleTitle: "model", importedVehicleID: nil,
            accountVehicle: "vehicle", presetDigest: "digest", presetName: "preset",
            wifiBinding: nil)
        _ = busyGate.start(hasExistingAuthorizedSession: false, busy: true)
        precondition(busyGate.blockReason == .navigationBusy)
        let expireGate = NiuProvisioningAssistGate(
            mode: .phoneHotspot, vehicleTitle: "model", importedVehicleID: nil,
            accountVehicle: "vehicle", presetDigest: "digest", presetName: "preset",
            wifiBinding: nil)
        _ = expireGate.start(hasExistingAuthorizedSession: false, busy: false,
                             selectedPresetDigest: "digest")
        expireGate.expire()
        precondition(expireGate.blockReason == .timedOut && expireGate.state == .timedOut)
        let cancelGate = NiuProvisioningAssistGate(
            mode: .joinedNetwork, vehicleTitle: "model", importedVehicleID: nil,
            accountVehicle: "vehicle", presetDigest: "digest", presetName: "preset",
            wifiBinding: nil)
        _ = cancelGate.start(hasExistingAuthorizedSession: false, busy: false,
                             selectedPresetDigest: "digest")
        cancelGate.cancel()
        precondition(cancelGate.blockReason == .cancelled && cancelGate.state == .cancelled)
        let capabilityGate = NiuProvisioningAssistGate(
            mode: .phoneHotspot, vehicleTitle: "model", importedVehicleID: nil,
            accountVehicle: "vehicle", presetDigest: "digest", presetName: "preset",
            wifiBinding: nil)
        _ = capabilityGate.start(hasExistingAuthorizedSession: false, busy: false,
                                 selectedPresetDigest: "digest")
        precondition(capabilityGate.targetDiscovered(peerDigest: "digest",
                                                     selectedPresetDigest: "digest"))
        precondition(capabilityGate.connected(peerDigest: "digest", credentialLabel: "vehicle",
                                              selectedPresetDigest: "digest",
                                              environmentCurrent: true))
        precondition(capabilityGate.serviceMatched(true))
        precondition(capabilityGate.notificationsEnabled(credentialLabel: "vehicle",
                                                         selectedPresetDigest: "digest",
                                                         accountVehicle: "vehicle",
                                                         environmentCurrent: true,
                                                         currentBoundPeerDigest: "digest"))
        precondition(!capabilityGate.authorizationSucceeded(
            credentialLabel: "vehicle", selectedPresetDigest: "digest",
            accountVehicle: "vehicle", environmentCurrent: true,
            currentBoundPeerDigest: "digest", requireVerifiedBinding: true,
            capabilitySupported: false))
        precondition(capabilityGate.blockReason == .capabilityUnknown)

        // Local history entry policy: only an explicitly saved bound preset in
        // use on the current network may be marked confirmed.
        precondition(NiuWLANHistory.canRecordSaved(mode: .joinedNetwork, boundPeerDigest: "digest-A",
                                                   ssid: "Home", presetExists: true, isTemporary: false))
        precondition(!NiuWLANHistory.canRecordSaved(mode: .joinedNetwork, boundPeerDigest: nil,
                                                    ssid: "Home", presetExists: true, isTemporary: false))
        precondition(!NiuWLANHistory.canRecordSaved(mode: .phoneHotspot, boundPeerDigest: "digest-A",
                                                    ssid: "Home", presetExists: true, isTemporary: false))
        precondition(!NiuWLANHistory.canRecordSaved(mode: .instrumentWiFi, boundPeerDigest: "digest-A",
                                                    ssid: "Manual", presetExists: false, isTemporary: false))
        precondition(!NiuWLANHistory.canRecordSaved(mode: .instrumentWiFi, boundPeerDigest: "digest-A",
                                                    ssid: "Temporary", presetExists: true, isTemporary: true))
        precondition(NiuWLANHistory.canRecordSuccess(mode: .joinedNetwork, boundPeerDigest: "digest-A",
                                                     ssid: "Home", presetExists: true, isTemporary: false,
                                                     boundSSID: "Home", scopedHistoryContains: true,
                                                     currentNetworkSSID: "Home"))
        precondition(!NiuWLANHistory.canRecordSuccess(mode: .phoneHotspot, boundPeerDigest: "digest-A",
                                                      ssid: "Home", presetExists: true, isTemporary: false,
                                                      boundSSID: "Home", scopedHistoryContains: true,
                                                      currentNetworkSSID: "Home"))
        precondition(!NiuWLANHistory.canRecordSuccess(mode: .joinedNetwork, boundPeerDigest: "digest-A",
                                                      ssid: "Home", presetExists: true, isTemporary: false,
                                                      boundSSID: "Other", scopedHistoryContains: true,
                                                      currentNetworkSSID: "Home"))
        precondition(!NiuWLANHistory.canRecordSuccess(mode: .joinedNetwork, boundPeerDigest: "digest-A",
                                                      ssid: "Home", presetExists: true, isTemporary: false,
                                                      boundSSID: "Home", scopedHistoryContains: false,
                                                      currentNetworkSSID: "Home"))
        precondition(!NiuWLANHistory.canRecordSuccess(mode: .joinedNetwork, boundPeerDigest: "digest-A",
                                                      ssid: "Home", presetExists: true, isTemporary: false,
                                                      boundSSID: "Home", scopedHistoryContains: true,
                                                      currentNetworkSSID: "Wrong"))
        precondition(!NiuWLANHistory.canRecordSuccess(mode: .joinedNetwork, boundPeerDigest: "digest-A",
                                                      ssid: "Temporary", presetExists: true, isTemporary: true,
                                                      boundSSID: "Temporary", scopedHistoryContains: true,
                                                      currentNetworkSSID: "Temporary"))
        precondition(!NiuWLANHistory.canRecordSuccess(mode: .joinedNetwork, boundPeerDigest: "digest-A",
                                                      ssid: "Typed", presetExists: false, isTemporary: false,
                                                      boundSSID: "Typed", scopedHistoryContains: false,
                                                      currentNetworkSSID: "Typed"))
        // Async confirmation callbacks must match the original vehicle/model/mode
        // scope and the original preset open state; a stale A-vehicle callback
        // can never mark the same-named B-vehicle preset successful.
        precondition(NiuWLANHistory.canCommitConfirmedSuccess(
            scopeNow: "scope-A", expectedScope: "scope-A",
            presetNowIsOpen: false, expectedIsOpen: false))
        precondition(!NiuWLANHistory.canCommitConfirmedSuccess(
            scopeNow: "scope-B", expectedScope: "scope-A",
            presetNowIsOpen: false, expectedIsOpen: false),
            "stale callback from another vehicle/model scope must be rejected")
        precondition(!NiuWLANHistory.canCommitConfirmedSuccess(
            scopeNow: "scope-A", expectedScope: "scope-A",
            presetNowIsOpen: true, expectedIsOpen: false),
            "preset open state change during await must be rejected")
        precondition(!NiuWLANHistory.canCommitConfirmedSuccess(
            scopeNow: nil, expectedScope: "scope-A",
            presetNowIsOpen: false, expectedIsOpen: false))
        precondition(!NiuWLANHistory.canCommitConfirmedSuccess(
            scopeNow: "scope-A", expectedScope: "scope-A",
            presetNowIsOpen: nil, expectedIsOpen: false))
        precondition(!NiuWLANHistory.canCommitConfirmedSuccess(
            scopeNow: "scope-A", expectedScope: "",
            presetNowIsOpen: false, expectedIsOpen: false))

        // AP partial status: TCP=2 is sufficient when structure is valid and
        // hotspot is not explicitly failed; missing IP stays nil.
        let apNoIPStatus = projectionStatusField(address: nil, tcp: 2, hotspot: 0)
        guard case .success(let apNoIP) = NiuProjectionStatusDecoder.decodePartial(apNoIPStatus) else {
            preconditionFailure("AP no-IP partial status must decode structurally")
        }
        precondition(apNoIP.serverIPv4 == nil && apNoIP.tcpStatusRaw == 2 &&
                     apNoIP.hotspotState == .disconnected && apNoIP.reportsAPTCPReady)
        if case .success = NiuProjectionStatusDecoder.decode(apNoIPStatus) {
            preconditionFailure("strict snapshot must still require IP/hotspot/TCP")
        }
        let apTCPOnly = Data([78, 87, 0, 2, 2]) + Data(repeating: 0, count: 35)
        guard case .success(let tcpOnly) = NiuProjectionStatusDecoder.decodePartial(apTCPOnly) else {
            preconditionFailure("TCP-only partial field must decode")
        }
        precondition(tcpOnly.serverIPv4 == nil && tcpOnly.hotspotState == nil &&
                     tcpOnly.tcpStatusRaw == 2 && tcpOnly.reportsAPTCPReady)
        let apFailedStatus = projectionStatusField(address: nil, tcp: 2, hotspot: 2)
        guard case .success(let failedPartial) = NiuProjectionStatusDecoder.decodePartial(apFailedStatus) else {
            preconditionFailure("failed partial field must still parse structurally")
        }
        precondition(failedPartial.hotspotState == .failed && !failedPartial.reportsAPTCPReady)
        var badPartial = apNoIPStatus
        badPartial[39] = 1
        precondition(NiuProjectionStatusDecoder.decodePartial(badPartial) == .failure(.nonzeroPadding))
        let badPartialAddress = projectionStatusField(address: [0, 0, 0, 0], tcp: 2, hotspot: 0)
        precondition(NiuProjectionStatusDecoder.decodePartial(badPartialAddress) == .failure(.invalidAddress))
        let dupPartial = projectionStatusField(address: nil, tcp: 2, hotspot: 0, duplicateTCP: true)
        precondition(NiuProjectionStatusDecoder.decodePartial(dupPartial) == .failure(.duplicateTag(2)))
        let badLengthPartial = Data([78, 87, 0, 2, 2])
        precondition(NiuProjectionStatusDecoder.decodePartial(badLengthPartial) == .failure(.invalidLength(5)))

        // Dashboard AP adapter accepts TCP=2 without IP, rejects failed hotspot
        // and malformed/stale fields, and never marks phone/joined ready.
        let apLink = FakeHotspotBusiness(network: false, status: apNoIPStatus)
        let apAdapter = NiuHotspotAdapter(apLink)
        let apSession = NiuProjectionSessionCoordinator()
        apSession.activate(provider: apAdapter, mode: .phoneHotspot, localAddresses: ["192.168.1.20"])
        let apAttempt = NiuNetworkSetupAttempt(mode: .instrumentWiFi, generation: 7)
        guard let apRequest = apAttempt.request(nil, active: 7) else { preconditionFailure("AP request") }
        apAdapter.submitNetwork(apRequest, generation: 7) { reply in
            precondition(apAttempt.accept(reply, active: 7))
        }
        precondition(apAttempt.acknowledged)
        apAdapter.refreshNetworkStatus(generation: 7)
        precondition(apLink.events == ["dashboard", "tcp1"])
        precondition(apAdapter.dashboardTCPReady && apAdapter.dashboardServerIPv4 == nil)
        precondition(!apSession.projectionInfoReady,
                     "AP partial status must not become a configured-network address")

        let apUnknownPartial = projectionStatusField(address: nil, tcp: 2, hotspot: 9)
        guard case .success(let unknownPartial) = NiuProjectionStatusDecoder.decodePartial(apUnknownPartial) else {
            preconditionFailure("unknown hotspot partial still parses structurally")
        }
        precondition(unknownPartial.hotspotState == .unknown && !unknownPartial.reportsAPTCPReady)

        let apFailLink = FakeHotspotBusiness(network: false, status: apFailedStatus)
        let apFailAdapter = NiuHotspotAdapter(apFailLink)
        let apFailSession = NiuProjectionSessionCoordinator()
        apFailSession.activate(provider: apFailAdapter, mode: .phoneHotspot,
                               localAddresses: ["192.168.1.20"])
        let apFailAttempt = NiuNetworkSetupAttempt(mode: .instrumentWiFi, generation: 7)
        guard let apFailRequest = apFailAttempt.request(nil, active: 7) else { preconditionFailure("AP fail request") }
        apFailAdapter.submitNetwork(apFailRequest, generation: 7) { reply in
            precondition(apFailAttempt.accept(reply, active: 7))
        }
        apFailAdapter.refreshNetworkStatus(generation: 7)
        precondition(!apFailAdapter.dashboardTCPReady && apFailAdapter.dashboardHotspotState == .failed)
        precondition(apFailSession.state == .networkFailed && !apFailSession.projectionInfoReady)

        apLink.status = badPartial
        var badFresh = true
        apAdapter.refreshNetworkStatus(generation: 7) { badFresh = $0 }
        precondition(badFresh && !apAdapter.dashboardTCPReady && apAdapter.dashboardServerIPv4 == nil)
        apLink.status = apNoIPStatus
        apAdapter.refreshNetworkStatus(generation: 7)
        precondition(apAdapter.dashboardTCPReady)
        let staleEventCount = apLink.events.count
        apLink.generation = 8
        apAdapter.refreshNetworkStatus(generation: 7)
        precondition(!apAdapter.dashboardTCPReady && apAdapter.dashboardServerIPv4 == nil &&
                     apLink.events.count == staleEventCount)

        // Dashboard pre-read observing/reusing reply stays acknowledged read-only:
        // adapter polls the TCP route, never approves auto start and never marks a
        // configured-network address usable from AP TCP=2 alone.
        do {
            let link = FakeHotspotBusiness(network: true,
                                           status: projectionStatusField(address: nil, tcp: 2, hotspot: 0))
            link.dashboardReply = .reusing
            let adapter = NiuHotspotAdapter(link)
            let session = NiuProjectionSessionCoordinator()
            session.activate(provider: adapter, mode: .instrumentWiFi,
                             localAddresses: ["192.168.1.20"])
            let readOnlyAttempt = NiuNetworkSetupAttempt(mode: .instrumentWiFi, generation: 7)
            guard let command = readOnlyAttempt.request(nil, active: 7) else {
                preconditionFailure("AP read-only request")
            }
            adapter.submitNetwork(command, generation: 7) { reply in
                guard case .reusing = reply else {
                    preconditionFailure("expected read-only reusing reply")
                }
                precondition(readOnlyAttempt.accept(reply, active: 7))
            }
            precondition(readOnlyAttempt.acknowledged && !readOnlyAttempt.startApproved)
            precondition(!readOnlyAttempt.claimStart())
            precondition(adapter.networkWaitRoute == .tcp)
            adapter.refreshNetworkStatus(generation: 7)
            precondition(adapter.dashboardTCPReady)
            precondition(link.events == ["dashboard", "tcp1"])
            precondition(!session.projectionInfoReady,
                         "AP TCP=2 alone must not become a configured-network start target")
        }

        // Counterexample: TCP-only AP status with no IP must not synthesize a
        // generic .1 gateway target; missing target waits or asks for manual input.
        precondition(apAdapter.dashboardServerIPv4 == nil && !apSession.projectionInfoReady)
        precondition(NiuProvisioningStartGate.dashboardTarget(
            decision: .accepted, freshTCP: true, providerReady: true,
            generation: 7, expectedGeneration: 7, serverIPv4: nil,
            candidates: [NiuLocalLinkCandidate(interface: "en0", address: "192.168.1.23")],
            joinedSSID: "NIU Link+ TEST", boundSSID: "NIU Link+ TEST",
            confirmedLocal: "192.168.1.23", active: true, sessionMatches: true)
            == .failure(.missingAddress),
            "missing address must not be guessed from local IP")
        precondition(NiuProvisioningStartGate.dashboardTarget(
            decision: .accepted, freshTCP: true, providerReady: true,
            generation: 7, expectedGeneration: 7, serverIPv4: "10.0.0.1",
            candidates: [NiuLocalLinkCandidate(interface: "en0", address: "192.168.1.23")],
            joinedSSID: "NIU Link+ TEST", boundSSID: "NIU Link+ TEST",
            confirmedLocal: "192.168.1.23", active: true, sessionMatches: true)
            == .failure(.routeMismatch))

        // Per-vehicle/model/mode history: dedupe, confirmed-vs-saved, cap 10,
        // fallback and dashboard candidate selection.
        let suite = "CarWithin.NiuWLANHistorySmoke"
        guard let historyDefaults = UserDefaults(suiteName: suite) else {
            preconditionFailure("history defaults")
        }
        historyDefaults.removePersistentDomain(forName: suite)
        defer { historyDefaults.removePersistentDomain(forName: suite) }
        NiuWLANHistory.recordSaved(ssid: "Home", isOpen: false, scope: scopeA, at: 1,
                                   defaults: historyDefaults)
        var entries = NiuWLANHistory.entries(scope: scopeA, defaults: historyDefaults)
        precondition(entries.count == 1 && entries[0].ssid == "Home" && !entries[0].confirmedSuccess)
        NiuWLANHistory.recordSaved(ssid: "Home", isOpen: false, scope: scopeA, at: 2,
                                   defaults: historyDefaults)
        entries = NiuWLANHistory.entries(scope: scopeA, defaults: historyDefaults)
        precondition(entries.count == 1 && !entries[0].confirmedSuccess)
        NiuWLANHistory.recordConfirmedSuccess(ssid: "Home", isOpen: false, scope: scopeA, at: 3,
                                              defaults: historyDefaults)
        entries = NiuWLANHistory.entries(scope: scopeA, defaults: historyDefaults)
        precondition(entries.count == 1 && entries[0].confirmedSuccess && entries[0].updatedAt == 3)
        NiuWLANHistory.recordSaved(ssid: "Home", isOpen: false, scope: scopeA, at: 4,
                                   defaults: historyDefaults)
        entries = NiuWLANHistory.entries(scope: scopeA, defaults: historyDefaults)
        precondition(entries.count == 1 && entries[0].confirmedSuccess,
                     "re-saving must not downgrade a confirmed success")
        for index in 0..<12 {
            NiuWLANHistory.recordConfirmedSuccess(ssid: "Net\(index)", isOpen: false, scope: scopeA,
                                                  at: Double(10 + index), defaults: historyDefaults)
        }
        entries = NiuWLANHistory.entries(scope: scopeA, defaults: historyDefaults)
        precondition(entries.count == NiuWLANHistory.maxEntries)
        precondition(entries.first?.ssid == "Net11" && entries.last?.ssid == "Net2")
        precondition(NiuWLANHistory.entries(scope: scopeB, defaults: historyDefaults).isEmpty)
        precondition(NiuWLANHistory.entries(scope: scopeModel, defaults: historyDefaults).isEmpty)
        precondition(NiuWLANHistory.entries(scope: scopeMode, defaults: historyDefaults).isEmpty)
        let storedText = historyDefaults.data(forKey: "niu.wlan.history.v1")
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        precondition(!storedText.contains("digest-vehicle-A") && !storedText.contains("model-X"))
        precondition(!storedText.lowercased().contains("password"))

        let fallbackEntries = [
            NiuWLANHistoryEntry(ssid: "Failed", isOpen: false, confirmedSuccess: false, updatedAt: 3),
            NiuWLANHistoryEntry(ssid: "Previous", isOpen: false, confirmedSuccess: true, updatedAt: 2)
        ]
        precondition(NiuWLANHistory.fallback(entries: fallbackEntries, failedSSID: "Failed") { _ in true }
                        == .restored("Previous"))
        precondition(NiuWLANHistory.fallback(entries: fallbackEntries, failedSSID: "Failed") { _ in false }
                        == .manualRetry)
        precondition(NiuWLANHistory.fallback(entries: fallbackEntries, failedSSID: "Other",
                                             isUsable: { $0.ssid == "Previous" })
                        == .restored("Previous"))

        let dashboardEntries = [
            NiuWLANHistoryEntry(ssid: "NIU Link+ A", isOpen: false, confirmedSuccess: false, updatedAt: 1),
            NiuWLANHistoryEntry(ssid: "NIU Link+ B", isOpen: false, confirmedSuccess: true, updatedAt: 2),
            NiuWLANHistoryEntry(ssid: "OpenAP", isOpen: true, confirmedSuccess: true, updatedAt: 3)
        ]
        precondition(NiuWLANHistory.matchDashboardHotspot(entries: [], encryptedPresetSSIDs: ["NIU Link+ A"])
                        == .none)
        precondition(NiuWLANHistory.matchDashboardHotspot(entries: dashboardEntries,
                                                          encryptedPresetSSIDs: ["NIU Link+ A"])
                        == .unique("NIU Link+ A"))
        precondition(NiuWLANHistory.matchDashboardHotspot(entries: dashboardEntries,
                                                          encryptedPresetSSIDs: ["NIU Link+ A", "NIU Link+ B"])
                        == .multiple(["NIU Link+ A", "NIU Link+ B"]))
        precondition(NiuWLANHistory.matchDashboardHotspot(entries: dashboardEntries,
                                                          encryptedPresetSSIDs: ["OpenAP"]) == .none)

        NiuWLANHistory.forget(ssid: "Net11", defaults: historyDefaults)
        let afterForget = NiuWLANHistory.entries(scope: scopeA, defaults: historyDefaults)
        precondition(afterForget.count == NiuWLANHistory.maxEntries - 1)
        precondition(!afterForget.contains { $0.ssid == "Net11" })

        NiuWLANHistory.recordConfirmedSuccess(ssid: "Keep", isOpen: false, scope: scopeA, at: 99,
                                              defaults: historyDefaults)
        precondition(NiuWLANHistory.entries(scope: scopeA, defaults: historyDefaults)
                        .first { $0.ssid == "Keep" }?.confirmedSuccess == true)
        NiuWLANHistory.invalidateConfirmed(ssid: "Keep", defaults: historyDefaults)
        precondition(NiuWLANHistory.entries(scope: scopeA, defaults: historyDefaults)
                        .first { $0.ssid == "Keep" }?.confirmedSuccess == false,
                     "preset change must invalidate confirmed success")
        NiuWLANHistory.recordConfirmedSuccess(ssid: "Keep", isOpen: false, scope: scopeA, at: 100,
                                              defaults: historyDefaults)
        NiuWLANHistory.rename("Keep", to: "Renamed", isOpen: true, defaults: historyDefaults)
        let renamedEntries = NiuWLANHistory.entries(scope: scopeA, defaults: historyDefaults)
        precondition(!renamedEntries.contains { $0.ssid == "Keep" })
        precondition(renamedEntries.contains { $0.ssid == "Renamed" && $0.isOpen && !$0.confirmedSuccess })
        NiuWLANHistory.clear(scope: scopeA, defaults: historyDefaults)
        precondition(NiuWLANHistory.entries(scope: scopeA, defaults: historyDefaults).isEmpty)
        precondition(NiuWLANHistory.entries(scope: scopeB, defaults: historyDefaults).isEmpty)
    }

    private static func outputRetryPolicy() {
        // START refusal stops retries even during a manual refresh; a failure before
        // the first frame stops automatic retries; a drop after frames is retried.
        precondition(NiuOutputRetryPolicy.shouldStop(active: true, refreshing: false,
                                                     navigationRequested: true, sentAnyFrame: false, refused: false))
        precondition(NiuOutputRetryPolicy.shouldStop(active: true, refreshing: true,
                                                     navigationRequested: true, sentAnyFrame: false, refused: true))
        precondition(!NiuOutputRetryPolicy.shouldStop(active: true, refreshing: false,
                                                      navigationRequested: true, sentAnyFrame: true, refused: false))
        precondition(!NiuOutputRetryPolicy.shouldStop(active: true, refreshing: true,
                                                      navigationRequested: true, sentAnyFrame: false, refused: false))
        precondition(!NiuOutputRetryPolicy.shouldStop(active: false, refreshing: false,
                                                      navigationRequested: true, sentAnyFrame: false, refused: false))
        precondition(!NiuOutputRetryPolicy.shouldStop(active: true, refreshing: false,
                                                      navigationRequested: false, sentAnyFrame: false, refused: false))
    }

    private static func firstPicturePolicy() {
        precondition(NiuFirstPicturePolicy.carPlayTimeout == 60)
        let start: TimeInterval = 1_000
        // Real-car CarPlay first IDR arrived after ~41.2s; the bounded CarPlay
        // wait must still accept it and stop only at the 60s limit.
        precondition(NiuFirstPicturePolicy.isWaiting(active: true, now: start + 41.195,
                                                     startedAt: start, independentSource: false))
        precondition(NiuFirstPicturePolicy.isWaiting(active: true, now: start + 59.999,
                                                     startedAt: start, independentSource: false))
        precondition(!NiuFirstPicturePolicy.isWaiting(active: true, now: start + 60,
                                                      startedAt: start, independentSource: false))
        precondition(!NiuFirstPicturePolicy.isWaiting(active: true, now: start + 60.1,
                                                      startedAt: start, independentSource: false))
        // Cancellation stops immediately for either source.
        precondition(!NiuFirstPicturePolicy.isWaiting(active: false, now: start + 41,
                                                      startedAt: start, independentSource: false))
        precondition(!NiuFirstPicturePolicy.isWaiting(active: false, now: start,
                                                      startedAt: start, independentSource: true))
        // Independent-source behavior stays active-bounded without the CarPlay timeout.
        precondition(NiuFirstPicturePolicy.isWaiting(active: true, now: start + 600,
                                                     startedAt: start, independentSource: true))
        precondition(NiuFirstPicturePolicy.isUsableFirstFrame(isKeyframe: true, containsIDR: true))
        precondition(!NiuFirstPicturePolicy.isUsableFirstFrame(isKeyframe: false, containsIDR: true))
        precondition(!NiuFirstPicturePolicy.isUsableFirstFrame(isKeyframe: true, containsIDR: false))
        precondition(!NiuFirstPicturePolicy.isUsableFirstFrame(isKeyframe: false, containsIDR: false))
        precondition(NiuFirstPicturePolicy.carPlayTimeoutMessage.contains("60 秒"))
    }

    private static func hotspotStartupDiagnosis() {
        // Manual or fresh vehicle target with a valid local route works without BLE.
        precondition(NiuPhoneHotspotStartupDiagnosis.diagnose(
            hasTarget: true, hasMatchingHotspotInterface: true,
            bluetooth: .disconnected, vehicle: .unknown) == nil)
        precondition(NiuPhoneHotspotStartupDiagnosis.diagnose(
            hasTarget: true, hasMatchingHotspotInterface: true,
            bluetooth: nil, vehicle: .networkFailed) == nil)
        // Missing local hotspot route is reported as hotspot network, not missing BLE.
        precondition(NiuPhoneHotspotStartupDiagnosis.diagnose(
            hasTarget: true, hasMatchingHotspotInterface: false,
            bluetooth: .disconnected, vehicle: .unknown) == .noHotspotNetwork)
        precondition(NiuPhoneHotspotStartupDiagnosis.diagnose(
            hasTarget: false, hasMatchingHotspotInterface: false,
            bluetooth: nil, vehicle: .unknown) == .noHotspotNetwork)
        // Actionable Bluetooth/authorization/vehicle distinctions.
        precondition(NiuPhoneHotspotStartupDiagnosis.diagnose(
            hasTarget: false, hasMatchingHotspotInterface: true,
            bluetooth: .disconnected, vehicle: .unknown) == .bluetoothDisconnected)
        precondition(NiuPhoneHotspotStartupDiagnosis.diagnose(
            hasTarget: false, hasMatchingHotspotInterface: true,
            bluetooth: .connectedUnauthorized, vehicle: .unknown) == .bluetoothAuthorizationUnavailable)
        precondition(NiuPhoneHotspotStartupDiagnosis.diagnose(
            hasTarget: false, hasMatchingHotspotInterface: true,
            bluetooth: nil, vehicle: .unknown) == .missingAuthorizedBluetooth)
        precondition(NiuPhoneHotspotStartupDiagnosis.diagnose(
            hasTarget: false, hasMatchingHotspotInterface: true,
            bluetooth: .authorized, vehicle: .missingAddressOrPairing) == .missingVehicleAddressOrPairing)
        precondition(NiuPhoneHotspotStartupDiagnosis.diagnose(
            hasTarget: false, hasMatchingHotspotInterface: true,
            bluetooth: .authorized, vehicle: .networkFailed) == .vehicleNetworkFailed)
        precondition(NiuPhoneHotspotStartupDiagnosis.diagnose(
            hasTarget: false, hasMatchingHotspotInterface: true,
            bluetooth: .authorized, vehicle: .tcpNotReady) == .tcpNotReady)
        precondition(NiuPhoneHotspotStartupDiagnosis.diagnose(
            hasTarget: false, hasMatchingHotspotInterface: true,
            bluetooth: nil, vehicle: .tcpNotReady) == .tcpNotReady)
        let problems: [NiuHotspotStartupProblem] = [
            .bluetoothDisconnected,
            .bluetoothAuthorizationUnavailable,
            .missingAuthorizedBluetooth,
            .missingVehicleAddressOrPairing,
            .vehicleNetworkFailed,
            .tcpNotReady,
            .noHotspotNetwork
        ]
        let messages = problems.map(\.message)
        precondition(messages[0].contains("未连接仪表蓝牙") && messages[0].contains("小牛蓝牙连接"))
        precondition(messages[1].contains("已连接仪表蓝牙") && messages[1].contains("授权不可用"))
        precondition(messages[2].contains("未检测到已授权的仪表蓝牙连接"))
        precondition(messages[3].contains("车辆仪表 IP") && messages[3].contains("Wi-Fi 预设"))
        precondition(messages[4].contains("车辆加入外部 Wi-Fi 失败"))
        precondition(messages[5].contains("TCP 11119"))
        precondition(messages[6].contains("外部 Wi-Fi") && messages[6].contains("iPhone 和仪表"))
        precondition(messages.allSatisfy { !$0.contains("test-only") })

        // Home shortcut text uses actual SSID/name with no mode prefix and never "CarPlay".
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .phoneHotspot, scopedSSID: "MyPhone")
                     == "MyPhone")
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .phoneHotspot, scopedSSID: nil)
                     == "外部 Wi-Fi · 未设置")
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .phoneHotspot, scopedSSID: "  ")
                     == "外部 Wi-Fi · 未设置")
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .instrumentWiFi, scopedSSID: "NIU Link+ 123456")
                     == "NIU Link+ 123456")
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .instrumentWiFi, scopedSSID: "NIU Link+ 123456",
                                                        selectedPresetSSID: "HomeAP")
                     == "NIU Link+ 123456")
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .instrumentWiFi, scopedSSID: nil)
                     == CWL("仪表 Wi-Fi · 未选择"))
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .instrumentWiFi, scopedSSID: "  ")
                     == CWL("仪表 Wi-Fi · 未选择"))
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .instrumentWiFi, scopedSSID: nil,
                                                        selectedPresetSSID: "HomeAP")
                     == CWL("仪表 Wi-Fi · ") + "HomeAP")
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .instrumentWiFi, scopedSSID: "  ",
                                                        selectedPresetSSID: "  HomeAP  ")
                     == CWL("仪表 Wi-Fi · ") + "HomeAP")
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .instrumentWiFi, scopedSSID: nil,
                                                        selectedPresetSSID: "  ")
                     == CWL("仪表 Wi-Fi · 未选择"))
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .phoneHotspot, scopedSSID: nil,
                                                        selectedPresetSSID: "HomeAP")
                     == "外部 Wi-Fi · 未设置")
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .joinedNetwork, scopedSSID: "",
                                                        selectedPresetSSID: "HomeAP")
                     == NiuWifiLinkMode.joinedNetwork.title)
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .wifiDirectP2P, scopedSSID: "",
                                                        selectedPresetSSID: "HomeAP")
                     == NiuWifiLinkMode.wifiDirectP2P.title)
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .joinedNetwork, scopedSSID: "HomeAP")
                     == "HomeAP")
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .joinedNetwork, scopedSSID: "")
                     == NiuWifiLinkMode.joinedNetwork.title)
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .wifiDirectP2P, scopedSSID: "NIU Link+ 1")
                     == "NIU Link+ 1")
        precondition(NiuHomeWiFiPresetSummary.selection(mode: .wifiDirectP2P, scopedSSID: "")
                     == NiuWifiLinkMode.wifiDirectP2P.title)
        let shortcut = NiuHomeWiFiPresetSummary.shortcut(
            selection: NiuHomeWiFiPresetSummary.selection(mode: .phoneHotspot, scopedSSID: "MyPhone"))
        precondition(shortcut == "Wi-Fi 预设：MyPhone  ›")
        precondition(!shortcut.contains("CarPlay"))
        precondition(NiuDashboardAP.title == "兼容 Wi-Fi")
        precondition(NiuWifiLinkMode.phoneHotspot.title == "外部 Wi-Fi")
        precondition(NiuWifiLinkMode.phoneHotspot.shortTitle == "外部 Wi-Fi")
        precondition(NiuHomeWiFiPresetSummary.shortcut(selection: "HomeAP", bluetoothCarPlay: true) == "外部 Wi-Fi：HomeAP  ›")
        precondition(NiuHomeWiFiPresetSummary.genericSelection(savedSSID: "HomeAP") == "HomeAP")
        precondition(NiuHomeWiFiPresetSummary.genericSelection(savedSSID: nil) == CWL("未选择"))
        let phoneProfile = NiuPhoneHotspotProfile(name: " MyPhone ", password: "12345678")
        precondition(phoneProfile.name == "MyPhone" && phoneProfile.valid)
        precondition(!NiuPhoneHotspotProfile(name: "MyPhone", password: "").valid)
        precondition(!NiuPhoneHotspotProfile(name: "MyPhone", password: "short").valid)
        precondition(!NiuPhoneHotspotProfile(name: NiuNetworkProfile.exampleSSID, password: "12345678").valid)
        precondition(!NiuPhoneHotspotProfile(name: "   ", password: "12345678").valid)
    }

    private final class FakeHotspotBusiness: NiuHotspotBusiness, NiuDashboardHotspotBusiness {
        var dashboardReadBlocked = false
        var dashboardReply: NiuNetworkReply = .dashboardRequested
        func beginDashboardStatusCheck(generation: UInt32) -> Bool {
            self.generation == generation && authorized && navigationIdle
        }
        func prepareDashboard(generation: UInt32, completion: @escaping (NiuNetworkReply) -> Void) {
            events.append("dashboard")
            completion(dashboardReply)
        }
        var generation: UInt32 = 7
        let vehicleName = "fixture"
        let supportsVehicleNetwork: Bool?
        let verifiedFXProTicket: Bool
        var supportsPhoneHotspotCompatibility: Bool
        var compatibilityReply: NiuNetworkReply = .accepted
        let authorized = true
        var navigationIdle = true
        var events: [String] = []
        var status: Data?
        var deferReads = false
        var pendingReadCompletion: ((Data?) -> Void)?
        var directObservation: NiuBLEDirectQueryObservation?
        var pendingDirectCompletion: ((NiuBLEDirectQueryObservation) -> Void)?
        init(network: Bool?, status: Data?, compatibility: Bool = false,
             verifiedFXProTicket: Bool = false) {
            self.supportsVehicleNetwork = network
            self.status = status
            self.supportsPhoneHotspotCompatibility = compatibility
            self.verifiedFXProTicket = verifiedFXProTicket
        }
        func startHotConfig(_ profile: NiuNetworkProfile, type: Int, generation: UInt32,
                            completion: @escaping (NiuNetworkReply) -> Void) {
            events.append("phone\(type)")
            completion(.accepted)
        }
        func startPhoneHotspotCompatibility(_ profile: NiuNetworkProfile, generation: UInt32,
                                            completion: @escaping (NiuNetworkReply) -> Void) {
            events.append("compat")
            completion(compatibilityReply)
        }
        func startVehicleNetwork(_ profile: NiuNetworkProfile, generation: UInt32,
                                 completion: @escaping (NiuNetworkReply) -> Void) {
            events.append("vehicle")
            completion(.accepted)
        }
        func readHotspotStatus(generation: UInt32, completion: @escaping (Data?) -> Void) {
            events.append("hotspot")
            if deferReads { pendingReadCompletion = completion } else { completion(status) }
        }
        func readTCPStatus(type: Int, generation: UInt32, completion: @escaping (Data?) -> Void) {
            events.append("tcp\(type)")
            if deferReads { pendingReadCompletion = completion } else { completion(status) }
        }
        func readPhoneHotspotCompatibilityStatus(generation: UInt32,
                                                 completion: @escaping (Data?) -> Void) {
            events.append("compatRead")
            if deferReads { pendingReadCompletion = completion } else { completion(status) }
        }
        func readDirectPreflightStatus(generation: UInt32,
                                       completion: @escaping (NiuBLEDirectQueryObservation) -> Void) {
            events.append("tcp1")
            if deferReads {
                pendingDirectCompletion = completion
                return
            }
            if let directObservation {
                completion(directObservation)
                return
            }
            if let status {
                completion(status.count == NiuProjectionStatusDecoder.fieldLength ? .status(status) : .invalid)
            } else {
                completion(.noData)
            }
        }
    }

    private final class FakeProjectionSource: NiuProjectionEventSource {
        var projectionSessionGeneration: UInt32
        var projectionSessionIsActive: Bool
        var navigationIdle = true
        var tcpReady = true
        var emitOnSubscribe: Data?
        private(set) var statusHandler: ((Data) -> Void)?

        init(generation: UInt32, active: Bool = true) {
            projectionSessionGeneration = generation
            projectionSessionIsActive = active
        }

        func isNavigationIdle() -> Bool { navigationIdle }
        func isTcpReady(rawStatus: UInt8) -> Bool { tcpReady }

        func setProjectionStatusHandler(_ handler: ((Data) -> Void)?) {
            statusHandler = handler
            if let emitOnSubscribe, let handler {
                handler(emitOnSubscribe)
            }
        }

        func emit(_ data: Data) {
            statusHandler?(data)
        }
    }

    /// Builds the 40-byte status field with zero padding.
    private static func projectionStatusField(address: [UInt8]?,
                                              tcp: UInt8,
                                              hotspot: UInt8,
                                              ignored: Set<UInt8> = [],
                                              order: [UInt8] = [1, 2, 3],
                                              duplicateTCP: Bool = false,
                                              extraTag: UInt8? = nil) -> Data {
        var data = Data([0x4E, 0x57, 0x00])
        var emitted = Set<UInt8>()
        func append(_ tag: UInt8) {
            guard emitted.insert(tag).inserted else { return }
            switch tag {
            case 1:
                if let address {
                    data.append(tag)
                    data.append(contentsOf: address)
                }
            case 2:
                data.append(contentsOf: [tag, tcp])
                if duplicateTCP { data.append(contentsOf: [tag, tcp]) }
            case 3:
                data.append(contentsOf: [tag, hotspot])
            default:
                data.append(contentsOf: [tag, 0])
            }
        }
        for tag in order { append(tag) }
        for tag in ignored.sorted() { append(tag) }
        if let extraTag { data.append(contentsOf: [extraTag, 0]) }
        if data.count < NiuProjectionStatusDecoder.fieldLength {
            data.append(contentsOf: [UInt8](repeating: 0,
                                            count: NiuProjectionStatusDecoder.fieldLength - data.count))
        } else if data.count > NiuProjectionStatusDecoder.fieldLength {
            data = Data(data.prefix(NiuProjectionStatusDecoder.fieldLength))
        }
        return data
    }


    /// Wi-Fi link modes: legacy default/key preserved, per-mode targets, validation,
    /// local-interface policy (never cellular/VPN/loopback) and P2P limits.
    private static func niuWifiLinkSettings() {
        let suite = "CarWithin.NiuWifiLinkSmoke"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("link defaults") }
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        NiuWiFiJoin.bind("test-ap", to: .instrumentWiFi, localModel: "test-model", defaults: defaults)
        precondition(NiuWiFiJoin.localModel(for: .instrumentWiFi, defaults: defaults) == "test-model")
        NiuWiFiJoin.bind("test-lan", to: .joinedNetwork, defaults: defaults)
        NiuWiFiJoin.bind("test-ap", to: .phoneHotspot, defaults: defaults)
        precondition(NiuWiFiJoin.name(.phoneHotspot, defaults: defaults) == nil)
        precondition(NiuWiFiJoin.name(.wifiDirectP2P, defaults: defaults) == nil)
        let externalWiFiHint = NiuWifiLinkMode.phoneHotspot.guidance
        precondition(externalWiFiHint.contains("iPhone 和仪表") && externalWiFiHint.contains("同一个外部 Wi-Fi"),
                     "iPhone and dashboard must join the same external Wi-Fi")
        precondition(externalWiFiHint.contains("手填仪表 IP 优先"),
                     "external Wi-Fi must explain the manual dashboard IP override")
        precondition(NiuWifiLinkMode.instrumentWiFi.guidance.contains("扫码"),
                     "instrument Wi-Fi hint must mention first-time scan or manual setup")
        precondition(NiuWifiLinkMode.joinedNetwork.guidance.contains("手机预设"),
                     "joined-network hint must distinguish local phone presets from vehicle state")
        NiuWiFiJoin.forget("test-ap", defaults: defaults)
        precondition(NiuWiFiJoin.localModel(for: .instrumentWiFi, defaults: defaults) == nil)
        precondition(NiuWiFiJoin.name(.instrumentWiFi, defaults: defaults) == nil)
        precondition(NiuWiFiJoin.name(.joinedNetwork, defaults: defaults) == "test-lan")
        NiuWiFiJoin.forget("test-lan", defaults: defaults)

        // Scoped auto-join classification: stale bindings are reported as invalid
        // instead of silently becoming "only current network"; phone hotspot and
        // P2P stay outside the instrument/joined auto-join scope.
        for mode in [NiuWifiLinkMode.instrumentWiFi, .joinedNetwork] {
            precondition(NiuWiFiJoin.autoJoinSelection(storedSSID: nil, scopedEntrySSIDs: [],
                                                       mode: mode) == .unbound)
            precondition(NiuWiFiJoin.autoJoinSelection(storedSSID: "", scopedEntrySSIDs: ["Lan"],
                                                       mode: mode) == .unbound)
            precondition(NiuWiFiJoin.autoJoinSelection(storedSSID: "Lan", scopedEntrySSIDs: ["Other", "Lan"],
                                                       mode: mode) == .valid("Lan"))
            precondition(NiuWiFiJoin.autoJoinSelection(storedSSID: "Foreign", scopedEntrySSIDs: ["Other"],
                                                       mode: mode) == .invalid("Foreign"))
            precondition(NiuWiFiJoin.autoJoinSelection(storedSSID: "Foreign", scopedEntrySSIDs: [],
                                                       mode: mode) == .invalid("Foreign"))
        }
        precondition(NiuWiFiJoin.autoJoinSelection(storedSSID: "Foreign", scopedEntrySSIDs: ["Foreign"],
                                                   mode: .phoneHotspot) == .unsupported)
        precondition(NiuWiFiJoin.autoJoinSelection(storedSSID: "Foreign", scopedEntrySSIDs: ["Foreign"],
                                                   mode: .wifiDirectP2P) == .unsupported)
        var confirmation = NiuWiFiJoin.Confirmation(ssid: "test-ap")
        precondition(!confirmation.observe(network: "test-ap", local: "192.168.1.2"))
        precondition(!confirmation.observe(network: "other", local: "192.168.1.2"))
        precondition(!confirmation.observe(network: "test-ap", local: "192.168.1.2"))
        precondition(!confirmation.observe(network: "test-ap", local: "192.168.1.3"))
        precondition(confirmation.observe(network: "test-ap", local: "192.168.1.3"))
        var invalid = NiuWiFiJoin.Confirmation(ssid: "test-ap")
        for bad in ["127.0.0.1", "169.254.1.1", "0.0.0.0", "224.0.0.1", "255.255.255.255", "not-ip", ""] {
            precondition(!invalid.observe(network: "test-ap", local: bad), "reject unusable local IPv4")
        }
        precondition(!invalid.observe(network: "test-ap", local: "192.168.1.2"))
        precondition(invalid.observe(network: "test-ap", local: "192.168.1.2"))
        let bound = "NIU Link+ 123456"
        precondition(NiuWiFiJoin.dashboardJoinAvailability(ssid: nil, exists: false, isOpen: false, password: nil) == .unbound)
        precondition(NiuWiFiJoin.dashboardJoinAvailability(ssid: NiuNetworkProfile.exampleSSID, exists: false,
                                                           isOpen: false, password: nil) == .unbound)
        precondition(NiuWiFiJoin.dashboardJoinAvailability(ssid: bound, exists: false, isOpen: false, password: nil) == .deleted)
        precondition(NiuWiFiJoin.dashboardJoinAvailability(ssid: bound, exists: true, isOpen: true,
                                                           password: "test-only") == .missingPassword(bound))
        precondition(NiuWiFiJoin.dashboardJoinAvailability(ssid: bound, exists: true, isOpen: false,
                                                           password: nil) == .missingPassword(bound))
        precondition(NiuWiFiJoin.dashboardJoinAvailability(ssid: bound, exists: true, isOpen: false,
                                                           password: "test-only") == .ready(ssid: bound))
        func autoAllowed(requested: Bool = true, current: String? = bound, boundSSID: String? = bound,
                         exists: Bool = true, isOpen: Bool = false, passwordValid: Bool = true,
                         confirmed: Bool = true, tcpReady: Bool = true, live: Bool = true) -> Bool {
            NiuWiFiJoin.automaticJoinAllowed(requested: requested, requestedSSID: bound,
                currentBinding: current, boundSSID: boundSSID, presetExists: exists, isOpen: isOpen,
                passwordValid: passwordValid, requestConfirmed: confirmed, tcpReady: tcpReady, live: live)
        }
        precondition(autoAllowed())
        precondition(!autoAllowed(requested: false))
        precondition(!autoAllowed(current: "other"))
        precondition(!autoAllowed(boundSSID: "other"))
        precondition(!autoAllowed(exists: false))
        precondition(!autoAllowed(isOpen: true))
        precondition(!autoAllowed(passwordValid: false))
        precondition(!autoAllowed(confirmed: false))
        precondition(!autoAllowed(tcpReady: false))
        precondition(!autoAllowed(live: false))
        let defaultLink = NiuWifiLinkSettings.load(defaults: defaults)
        precondition(defaultLink.mode == .instrumentWiFi, "default mode must stay instrument Wi-Fi")
        precondition(defaultLink.target(for: .instrumentWiFi) == "192.168.1.1")
        precondition(defaultLink.validation(for: .instrumentWiFi) == .valid("192.168.1.1"))
        precondition(defaultLink.validation(for: .phoneHotspot) == .missing)

        defaults.set("192.168.1.77", forKey: NiuWifiLinkSettings.dashboardTargetKey)
        var link = NiuWifiLinkSettings.load(defaults: defaults)
        precondition(link.target(for: .instrumentWiFi) == "192.168.1.77")

        link.setTarget("172.20.10.2", for: .phoneHotspot)
        link.select(mode: .phoneHotspot)
        link.saveMode(defaults: defaults)
        link.saveTarget(for: .phoneHotspot, defaults: defaults)
        // Switching mode must not rewrite the dashboard key.
        precondition(defaults.string(forKey: NiuWifiLinkSettings.dashboardTargetKey) == "192.168.1.77")
        link = NiuWifiLinkSettings.load(defaults: defaults)
        precondition(link.mode == .phoneHotspot)
        precondition(link.target(for: .phoneHotspot) == "172.20.10.2")
        precondition(link.target(for: .instrumentWiFi) == "192.168.1.77")

        link.setTarget("10.0.0.5", for: .joinedNetwork)
        link.saveTarget(for: .joinedNetwork, defaults: defaults)
        link.setTarget("10.0.0.6", for: .wifiDirectP2P)
        link.saveTarget(for: .wifiDirectP2P, defaults: defaults)
        link = NiuWifiLinkSettings.load(defaults: defaults)
        precondition(link.target(for: .instrumentWiFi) == "192.168.1.77", "dashboard target untouched")
        precondition(NiuWifiLinkMode.allCases == [.instrumentWiFi, .phoneHotspot])
        for legacy in [NiuWifiLinkMode.joinedNetwork, .wifiDirectP2P] {
            // Each legacy upgrade starts from a different installation, independent
            // of the fresh-install and manual resolution cases below.
            let legacySuite = suite + ".legacy." + String(legacy.rawValue)
            guard let old = UserDefaults(suiteName: legacySuite) else { preconditionFailure("legacy defaults") }
            old.removePersistentDomain(forName: legacySuite)
            defer { old.removePersistentDomain(forName: legacySuite) }
            old.set(legacy.rawValue, forKey: NiuWifiLinkSettings.modeKey)
            for route in [NiuWifiLinkMode.instrumentWiFi, .phoneHotspot, legacy] {
                link.saveTarget(for: route, defaults: old)
            }
            let migrated = NiuWifiLinkSettings.load(defaults: old)
            precondition(migrated.mode == .instrumentWiFi)
            precondition(migrated.target(for: .instrumentWiFi) == "192.168.1.77")
            precondition(migrated.target(for: .phoneHotspot) == "172.20.10.2")
            precondition(old.integer(forKey: NiuWifiLinkSettings.modeKey) == 0)
            let resolvedModel = NiuModelStore.resolve(defaults: old, preset: .niuOS800x480, linkMode: migrated.mode)
            precondition(resolvedModel == (legacy == .wifiDirectP2P ? NiuModelIdentity.nxWindPro2026 : nil))
            precondition(old.object(forKey: NiuModelStore.legacyDirectSelectionKey) == nil)
            precondition(NiuModelStore.resolve(defaults: old, preset: .niuOS800x480, linkMode: migrated.mode) == resolvedModel)
            precondition(NiuCustomPresetModelMapping.mode(for: NiuCustomPresetModelMapping.modeKey(for: legacy)) == .instrumentWiFi)
        }

        precondition(NiuIPv4.isValid("192.168.1.1"))
        precondition(!NiuIPv4.isValid("192.168.1"))
        precondition(!NiuIPv4.isValid("999.1.1.1"))
        precondition(!NiuIPv4.isValid("0.0.0.0"))
        precondition(!NiuIPv4.isValid("127.0.0.1"))
        precondition(!NiuIPv4.isValid("169.254.1.1"))
        precondition(!NiuIPv4.isValid("255.255.255.255"))
        precondition(!NiuIPv4.isValid("224.0.0.1"))
        precondition(!NiuIPv4.isValid("010.0.0.1"))
        precondition(NiuIPv4.isValid("", allowEmpty: true))
        precondition(!NiuIPv4.isValid(""))
        precondition(NiuIPv4.sameSubnet("192.168.1.20", "192.168.1.50"))
        precondition(!NiuIPv4.sameSubnet("192.168.2.20", "192.168.1.50"))
        precondition(NiuIPv4.sameSubnet("10.0.0.20", "10.0.0.50", prefixLength: 16))
        precondition(!NiuIPv4.sameSubnet("10.1.0.20", "10.0.0.50", prefixLength: 16))
        precondition(!NiuIPv4.sameSubnet("bad", "192.168.1.50"))

        var validation = NiuWifiLinkSettings()
        validation.setTarget("300", for: .phoneHotspot)
        precondition(validation.validation(for: .phoneHotspot) == .invalid(.malformed))
        validation.setTarget("172.20.10.2", for: .phoneHotspot)
        precondition(validation.validation(for: .phoneHotspot) == .valid("172.20.10.2"))
        precondition(validation.resolvedTarget(for: .phoneHotspot, gateway: "192.168.1.1") == "172.20.10.2")
        let blankDashboard = NiuWifiLinkSettings(targets: [.instrumentWiFi: ""])
        precondition(blankDashboard.resolvedTarget(for: .instrumentWiFi, gateway: "192.168.43.1") == "192.168.43.1")
        precondition(blankDashboard.resolvedTarget(for: .instrumentWiFi, gateway: nil) == "192.168.1.1")

        let candidates = [
            NiuLocalLinkCandidate(interface: "en0", address: "192.168.1.20"),
            NiuLocalLinkCandidate(interface: "pdp_ip0", address: "10.1.2.3"),
            NiuLocalLinkCandidate(interface: "utun3", address: "10.8.0.2"),
            NiuLocalLinkCandidate(interface: "bridge100", address: "172.20.10.1")
        ]
        precondition(NiuLocalLinkPolicy.role(forInterface: "en0") == .wifi)
        precondition(NiuLocalLinkPolicy.role(forInterface: "bridge100") == .tethering)
        precondition(NiuLocalLinkPolicy.role(forInterface: "pdp_ip0") == .cellular)
        precondition(NiuLocalLinkPolicy.role(forInterface: "utun3") == .vpn)
        precondition(NiuLocalLinkPolicy.role(forInterface: "lo0") == .loopback)
        precondition(NiuLocalLinkPolicy.select(candidates, for: .instrumentWiFi, target: "")
                        == .selected(NiuLocalLinkCandidate(interface: "en0", address: "192.168.1.20")))
        precondition(NiuLocalLinkPolicy.select(candidates, for: .phoneHotspot, target: "172.20.10.2")
                        == .selected(NiuLocalLinkCandidate(interface: "bridge100", address: "172.20.10.1")))
        precondition(NiuLocalLinkPolicy.select(candidates, for: .phoneHotspot, target: "")
                        == .missingTarget(.phoneHotspot))
        precondition(NiuLocalLinkPolicy.select(candidates, for: .joinedNetwork, target: "192.168.1.50")
                        == .selected(NiuLocalLinkCandidate(interface: "en0", address: "192.168.1.20")))
        precondition(NiuLocalLinkPolicy.select(candidates, for: .wifiDirectP2P, target: "192.168.1.50")
                        == .selected(NiuLocalLinkCandidate(interface: "en0", address: "192.168.1.20")))
        precondition(NiuLocalLinkPolicy.select(candidates, for: .phoneHotspot, target: "10.5.5.5")
                        == .subnetMismatch(.phoneHotspot, target: "10.5.5.5",
                                           local: ["172.20.10.1"]),
                       "hotspot target must match the tethering interface network")
        let wideCandidates = [NiuLocalLinkCandidate(interface: "en0",
                                                     address: "10.1.2.3",
                                                     prefixLength: 16)]
        precondition(NiuLocalLinkPolicy.select(wideCandidates, for: .joinedNetwork, target: "10.1.9.9")
                        == .selected(NiuLocalLinkCandidate(interface: "en0",
                                                           address: "10.1.2.3",
                                                           prefixLength: 16)),
                       "joined network matches with the interface prefix length")
        if case .subnetMismatch(let mode, let target, let local) =
            NiuLocalLinkPolicy.select(candidates, for: .wifiDirectP2P, target: "10.9.9.9") {
            precondition(mode == .wifiDirectP2P && target == "10.9.9.9" && local == ["192.168.1.20"])
        } else {
            preconditionFailure("P2P must reject a foreign subnet")
        }
        // P2P 留空地址时使用 192.168.1.1，并继续做同网段检查。
        precondition(NiuLocalLinkPolicy.select(candidates, for: .wifiDirectP2P, target: "")
                        == .selected(NiuLocalLinkCandidate(interface: "en0", address: "192.168.1.20")),
                     "blank P2P target must fall back to 192.168.1.1 and match en0")
        let foreignWiFi = [NiuLocalLinkCandidate(interface: "en0", address: "10.0.0.20")]
        precondition(NiuLocalLinkPolicy.select(foreignWiFi, for: .wifiDirectP2P, target: "")
                        == .subnetMismatch(.wifiDirectP2P, target: "192.168.1.1",
                                           local: ["10.0.0.20"]),
                     "blank P2P fallback must still require the same subnet")

        // 目标地址解析优先级：手动 > 本次读取 > P2P 固定回退。
        precondition(NiuLinkTargetResolver.resolve(mode: .wifiDirectP2P, manual: "", transient: nil)
                        == NiuResolvedLinkTarget(value: "192.168.1.1", usesP2PFallback: true))
        precondition(NiuLinkTargetResolver.resolve(mode: .wifiDirectP2P, manual: "  192.168.1.9 ",
                                                   transient: "192.168.1.8")
                        == NiuResolvedLinkTarget(value: "192.168.1.9", usesP2PFallback: false),
                     "manual target wins over the transient/fallback")
        precondition(NiuLinkTargetResolver.resolve(mode: .joinedNetwork, manual: " ",
                                                   transient: "192.168.1.8")
                        == NiuResolvedLinkTarget(value: "192.168.1.8", usesP2PFallback: false))
        precondition(NiuLinkTargetResolver.resolve(mode: .joinedNetwork, manual: "", transient: nil) == nil)
        precondition(NiuLinkTargetResolver.resolve(mode: .instrumentWiFi, manual: "", transient: nil) == nil)
        precondition(NiuLinkTargetResolver.resolve(mode: .instrumentWiFi, manual: "", transient: nil,
                                                   dashboardGateway: "192.168.43.1")
                        == NiuResolvedLinkTarget(value: "192.168.43.1", usesP2PFallback: false))
        precondition(NiuLinkTargetResolver.resolve(mode: .instrumentWiFi, manual: "192.168.1.9", transient: nil,
                                                   dashboardGateway: "192.168.43.1")?.value == "192.168.1.9")
        precondition(NiuLinkTargetResolver.resolve(mode: .instrumentWiFi, manual: "", transient: "192.168.1.8",
                                                   dashboardGateway: "192.168.43.1")?.value == "192.168.1.8")

        var p2pValidation = NiuWifiLinkSettings()
        precondition(p2pValidation.validation(for: .wifiDirectP2P) == .valid("192.168.1.1"))
        precondition(p2pValidation.validation(for: .wifiDirectP2P, transient: "192.168.1.30")
                        == .valid("192.168.1.30"))
        p2pValidation.setTarget("  ", for: .wifiDirectP2P)
        precondition(p2pValidation.validation(for: .wifiDirectP2P) == .valid("192.168.1.1"))
        precondition(p2pValidation.resolvedTarget(for: .wifiDirectP2P, gateway: "192.168.0.1") == "192.168.1.1")
        var linkResolution = NiuWifiLinkSettings()
        linkResolution.setTarget("192.168.1.40", for: .wifiDirectP2P)
        precondition(linkResolution.resolution(for: .wifiDirectP2P, transient: "192.168.1.30")?.value
                        == "192.168.1.40")
        linkResolution.setTarget("", for: .wifiDirectP2P)
        precondition(linkResolution.resolution(for: .wifiDirectP2P, transient: "192.168.1.30")?.value
                        == "192.168.1.30")
        precondition(linkResolution.resolution(for: .wifiDirectP2P)?.value == "192.168.1.1")

        // 车型身份与 800×480 尺寸分开：只有显式选择 + P2P 的旧存档才迁移为 NX。
        precondition(NiuPreset.niuOS800x480.modelIdentity == .nxWindPro2026)
        precondition(NiuPreset.custom.modelIdentity == nil)
        precondition(NiuModelIdentity.nxWindPro2026.requiresDirectP2P)
        // 旧存档只迁移一次；新用户先改 800×480 尺寸、再手动选 P2P 不会被误判为 NX。
        defaults.removeObject(forKey: NiuModelStore.key)
        defaults.removeObject(forKey: NiuModelStore.migrationKey)
        precondition(NiuModelStore.resolve(defaults: defaults, preset: .niuOS800x480,
                                           linkMode: .instrumentWiFi) == nil)
        precondition(defaults.bool(forKey: NiuModelStore.migrationKey))
        precondition(NiuModelStore.resolve(defaults: defaults, preset: .niuOS800x480,
                                           linkMode: .wifiDirectP2P) == nil,
                     "a resolution-only choice followed by manual P2P must not become NX")
        precondition(NiuModelStore.load(defaults: defaults) == nil)
        defaults.removeObject(forKey: NiuModelStore.key)
        defaults.removeObject(forKey: NiuModelStore.migrationKey)
        precondition(NiuModelStore.resolve(defaults: defaults, preset: .niuOS800x480,
                                           linkMode: .wifiDirectP2P) == .nxWindPro2026)
        precondition(defaults.string(forKey: NiuModelStore.key) == NiuModelIdentity.nxWindPro2026.rawValue)
        precondition(NiuModelStore.load(defaults: defaults) == .nxWindPro2026)
        defaults.removeObject(forKey: NiuModelStore.key)
        precondition(NiuModelStore.resolve(defaults: defaults, preset: .niuOS800x480,
                                           linkMode: .instrumentWiFi) == nil)
        precondition(defaults.object(forKey: NiuModelStore.key) == nil)
        precondition(NiuModelStore.resolve(defaults: defaults, preset: .custom,
                                           linkMode: .wifiDirectP2P) == nil)
        NiuModelStore.save(.nxWindPro2026, defaults: defaults)
        NiuResolution.w480.save(defaults: defaults)
        NiuPresetStore.save(.custom, defaults: defaults)
        precondition(NiuModelStore.load(defaults: defaults) == .nxWindPro2026,
                     "custom resolution must not clear the model identity")

        precondition(NiuLocalLinkPolicy.select([NiuLocalLinkCandidate(interface: "pdp_ip0", address: "10.1.2.3")],
                                               for: .joinedNetwork, target: "10.1.2.4")
                        == .missingLocalAddress(.joinedNetwork),
                       "cellular must never be selected")
    }

    /// One local dashboard: hashed exact identity, persistence, replace/forget and version fallback.
    private static func localDashboardProfile() {
        let suite = "CarWithin.NiuLocalDashboardSmoke"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("local dashboard defaults") }
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        guard let first = NiuLocalDashboardProfile.make(identifier: "device-A",
                                                        protocolVersion: 20,
                                                        capability: .wifi) else {
            preconditionFailure("profile A")
        }
        precondition(first.matches(identifier: "DEVICE-a"), "identifier match must be case-insensitive")
        precondition(!first.matches(identifier: "device-B"), "different device must not match")
        precondition(first.deviceHash.count == 64)
        precondition(!first.deviceHash.contains("device"))
        precondition(!first.maskedDigest.contains("device"))
        precondition(first.maskedDigest.hasSuffix("…"))
        precondition(first.canEditCapability(connectedDeviceHash: nil))
        precondition(first.canEditCapability(connectedDeviceHash: first.deviceHash))
        precondition(!first.canEditCapability(connectedDeviceHash: NiuLocalDashboardProfile.hashIdentifier("device-B")),
                     "another connected device must disable capability editing")

        first.save(defaults: defaults)
        precondition(NiuLocalDashboardProfile.load(defaults: defaults) == first)
        var recapped = first
        recapped.capability = .bleImage
        recapped.save(defaults: defaults)
        precondition(NiuLocalDashboardProfile.load(defaults: defaults)?.capability == .bleImage)

        guard let second = NiuLocalDashboardProfile.make(identifier: "device-B",
                                                         protocolVersion: 21,
                                                         capability: .bleDirection) else {
            preconditionFailure("profile B")
        }
        second.save(defaults: defaults)
        precondition(NiuLocalDashboardProfile.load(defaults: defaults) == second,
                     "explicit replacement must persist")
        precondition(!second.matches(identifier: "device-A"))

        defaults.set("bad", forKey: NiuLocalDashboardProfile.hashKey)
        defaults.set(20, forKey: NiuLocalDashboardProfile.protocolKey)
        defaults.set(NiuLocalCapability.wifi.rawValue, forKey: NiuLocalDashboardProfile.capabilityKey)
        precondition(NiuLocalDashboardProfile.load(defaults: defaults) == nil,
                     "malformed record must fall back to nil")
        precondition(defaults.object(forKey: NiuLocalDashboardProfile.hashKey) == nil,
                     "malformed record must be cleared")
        defaults.set(first.deviceHash, forKey: NiuLocalDashboardProfile.hashKey)
        defaults.set(99, forKey: NiuLocalDashboardProfile.protocolKey)
        defaults.set(NiuLocalCapability.wifi.rawValue, forKey: NiuLocalDashboardProfile.capabilityKey)
        precondition(NiuLocalDashboardProfile.load(defaults: defaults) == nil,
                     "invalid protocol must fall back to nil")

        second.save(defaults: defaults)
        NiuLocalDashboardProfile.clear(defaults: defaults)
        precondition(NiuLocalDashboardProfile.load(defaults: defaults) == nil,
                     "forget clears profile and capability")

        let defaultSettings = NiuBluetoothSettings()
        let live = defaultSettings.resolveProtocolVersion(detectedVersion: 21,
                                                          connectedDeviceHash: first.deviceHash,
                                                          localProfile: second)
        precondition(live.version == 21 && live.source == .live, "live detection wins")
        let cached = defaultSettings.resolveProtocolVersion(detectedVersion: nil,
                                                            connectedDeviceHash: nil,
                                                            localProfile: first)
        precondition(cached.version == 20 && cached.source == .localProfile)
        precondition(cached.label.contains("本地档案"))
        let sameDevice = defaultSettings.resolveProtocolVersion(detectedVersion: nil,
                                                                connectedDeviceHash: first.deviceHash,
                                                                localProfile: first)
        precondition(sameDevice.version == 21 && sameDevice.source == .example,
                     "connected device without live result must not use cached version")
        let eligible = defaultSettings.resolveProtocolVersion(detectedVersion: nil,
                                                              eligibleLocalProfile: first)
        precondition(eligible.version == 20 && eligible.source == .localProfile,
                     "settings editor uses eligible offline profile")
        let cachedEstimate = defaultSettings.previewEstimate(byteCount: 12345,
                                                             protocolVersion: cached.version)
        precondition(cachedEstimate.payloadBudget == 89,
                     "offline v20 MTU 100 uses payload 89, not 82")
        let unrelated = defaultSettings.resolveProtocolVersion(detectedVersion: nil,
                                                               connectedDeviceHash: second.deviceHash,
                                                               localProfile: first)
        precondition(unrelated.version == 21 && unrelated.source == .example,
                     "cached version must not leak to another connected device")
        var manual = defaultSettings
        manual.protocolVersion = .v10
        let manualResult = manual.resolveProtocolVersion(detectedVersion: 21,
                                                         connectedDeviceHash: nil,
                                                         localProfile: first)
        precondition(manualResult.version == 10 && manualResult.source == .manual)
    }

    /// Manual SPS declaration changes only level_idc; auto and already-matching levels return the input.
    private static func spsEditing() {
        let config = hexBytes("000000016764001e0000016801")
        let picture = hexBytes("00000106020000000165030000016504")
        let split = NiuSPSLevelEditor.prepare(config + picture, level: 31, separateParameterSets: true)
        precondition(split == [hexBytes("000000016764001f0000016801"), picture])
        precondition(NiuSPSLevelEditor.prepare(picture, level: 31, separateParameterSets: true) == [picture])
        precondition(NiuSPSLevelEditor.prepare(config + picture, level: nil, separateParameterSets: false) == [config + picture])
        let packets = split.flatMap { NiuPacketBuilder.timestampCountdownPackets(for: $0, timestampSeconds: 42) }
        precondition(packets.count == 2 && packets.allSatisfy { $0[6] == 0 && $0[15] == 0 && $0[16] == 0 })
        let accessUnit = hexBytes("000000016764002a0000000165aabb")
        precondition(NiuSPSLevelEditor.patchingLevel(accessUnit, level: 31)
                     == hexBytes("000000016764001f0000000165aabb"),
                     "SPS level_idc must be the only edited byte")
        precondition(NiuSPSLevelEditor.patchingLevel(accessUnit, level: nil) == accessUnit,
                     "auto must keep the original SPS")
        precondition(NiuSPSLevelEditor.patchingLevel(accessUnit, level: 42) == accessUnit,
                     "matching level must keep the original access unit")
        precondition(NiuSPSLevelEditor.patchingLevel(hexBytes("0000016742001f00000165aa"), level: 30)
                     == hexBytes("0000016742001e00000165aa"),
                     "3-byte start codes must be preserved while patching level_idc")
        precondition(NiuSPSLevelEditor.patchingLevel(hexBytes("000000016764002a0000000165aabb00ff"), level: 31)
                     == hexBytes("000000016764001f0000000165aabb00ff"),
                     "trailing data must be preserved byte-for-byte")
        let idrOnly = hexBytes("00000001658888")
        precondition(NiuSPSLevelEditor.patchingLevel(idrOnly, level: 31) == idrOnly,
                     "non-SPS access units must stay unchanged")
    }

    /// FX Pro 2025 experimental merged keyframes: default off preserves split +
    /// session dedupe; on merges SPS/PPS+IDR, skips split/dedupe, never changes
    /// other models, encoder/profile settings or protocol defaults.
    private static func fxProKeyframeMergePolicy(_ defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        let fx = NiuModelIdentity.fxPro2025
        let nx = NiuModelIdentity.nxPro2025
        let off = NiuKeyframeSendPolicy.plan(model: fx, format: .timestampCountdown, mergeEnabled: false)
        precondition(off == NiuKeyframeSendPolicy.Plan(mergesParameterSets: false,
                                                       separateParameterSets: true,
                                                       deduplicateParameterSets: true))
        let on = NiuKeyframeSendPolicy.plan(model: fx, format: .timestampCountdown, mergeEnabled: true)
        precondition(on == NiuKeyframeSendPolicy.Plan(mergesParameterSets: true,
                                                      separateParameterSets: false,
                                                      deduplicateParameterSets: false))
        let onCountdown = NiuKeyframeSendPolicy.plan(model: fx, format: .countdown, mergeEnabled: true)
        precondition(onCountdown == NiuKeyframeSendPolicy.Plan(mergesParameterSets: true,
                                                               separateParameterSets: false,
                                                               deduplicateParameterSets: false))
        let offCountdown = NiuKeyframeSendPolicy.plan(model: fx, format: .countdown, mergeEnabled: false)
        precondition(offCountdown == NiuKeyframeSendPolicy.Plan(mergesParameterSets: false,
                                                                separateParameterSets: false,
                                                                deduplicateParameterSets: false))
        let nxPlan = NiuKeyframeSendPolicy.plan(model: nx, format: .timestampCountdown, mergeEnabled: true)
        precondition(nxPlan == NiuKeyframeSendPolicy.Plan(mergesParameterSets: false,
                                                          separateParameterSets: true,
                                                          deduplicateParameterSets: true),
                     "NX shares default split+dedupe but ignores the FX-only merge option")
        let nxCountdownPlan = NiuKeyframeSendPolicy.plan(model: nx, format: .countdown, mergeEnabled: false)
        precondition(nxCountdownPlan == NiuKeyframeSendPolicy.Plan(mergesParameterSets: false,
                                                                   separateParameterSets: false,
                                                                   deduplicateParameterSets: false))
        let otherPlan = NiuKeyframeSendPolicy.plan(model: nil, format: .timestampCountdown, mergeEnabled: true)
        precondition(otherPlan == NiuKeyframeSendPolicy.Plan(mergesParameterSets: false,
                                                             separateParameterSets: false,
                                                             deduplicateParameterSets: false))

        precondition(!NiuKeyframeSendPolicy.isSupported(model: nil))
        precondition(!NiuKeyframeSendPolicy.isSupported(model: nx))
        precondition(NiuKeyframeSendPolicy.isSupported(model: fx))
        precondition(!NiuKeyframeSendPolicy.loadMergeEnabled(model: fx, defaults: defaults),
                     "default must be off")
        NiuKeyframeSendPolicy.saveMergeEnabled(true, model: fx, defaults: defaults)
        precondition(NiuKeyframeSendPolicy.loadMergeEnabled(model: fx, defaults: defaults),
                     "FX Pro merge option must persist")
        precondition(!NiuKeyframeSendPolicy.loadMergeEnabled(model: nx, defaults: defaults),
                     "other models must load off even if FX key exists")
        precondition(!NiuKeyframeSendPolicy.loadMergeEnabled(model: nil, defaults: defaults))
        NiuKeyframeSendPolicy.saveMergeEnabled(false, model: nx, defaults: defaults)
        precondition(NiuKeyframeSendPolicy.loadMergeEnabled(model: fx, defaults: defaults),
                     "saving another model must not alter FX preference")
        NiuKeyframeSendPolicy.saveMergeEnabled(true, model: nil, defaults: defaults)
        precondition(NiuKeyframeSendPolicy.loadMergeEnabled(model: fx, defaults: defaults))
        NiuKeyframeSendPolicy.reset(defaults: defaults)
        precondition(!NiuKeyframeSendPolicy.loadMergeEnabled(model: fx, defaults: defaults),
                     "restoring defaults turns merge off")
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")

        // Merged access unit keeps SPS/PPS+IDR together, patches SPS level without
        // splitting or duplicating parameter sets, and is idempotent.
        let config = hexBytes("000000016764001e0000016801")
        let picture = hexBytes("0000010602000000016503000000016504")
        let combined = NiuSPSLevelEditor.prepare(config + picture, level: 31,
                                                  separateParameterSets: false)
        let expected = hexBytes("000000016764001f0000016801") + picture
        precondition(combined == [expected], "merged IDR must stay one patched access unit")
        precondition(NiuSPSLevelEditor.prepare(combined[0], level: 31,
                                               separateParameterSets: false) == combined,
                     "merged access unit must not duplicate SPS/PPS")
        let split = NiuSPSLevelEditor.prepare(config + picture, level: 31,
                                              separateParameterSets: true)
        precondition(split == [hexBytes("000000016764001f0000016801"), picture],
                     "default split behavior remains unchanged")
        precondition(NiuSPSLevelEditor.prepare(config + picture, level: nil,
                                               separateParameterSets: true) == [config, picture])
    }

    /// `NiuAutoRefresh` stores milliseconds while the pump compares systemUptime seconds.
    private static func autoRefreshSchedule() {
        precondition(!NiuAutoRefreshSchedule.isDue(rawMilliseconds: 3000, elapsed: 2.999),
                     "3 s refresh must not fire just before 3 s")
        precondition(NiuAutoRefreshSchedule.isDue(rawMilliseconds: 3000, elapsed: 3),
                     "3 s refresh must fire at 3 s")
        precondition(!NiuAutoRefreshSchedule.isDue(rawMilliseconds: 200, elapsed: 0.199),
                     "200 ms refresh must not fire at 199 ms")
        precondition(NiuAutoRefreshSchedule.isDue(rawMilliseconds: 200, elapsed: 0.2),
                     "200 ms refresh must fire at 200 ms")
        precondition(NiuAutoRefreshSchedule.isDue(rawMilliseconds: 200, elapsed: 5))
        precondition(!NiuAutoRefreshSchedule.isDue(rawMilliseconds: 0, elapsed: 3600),
                     "disabled refresh must never fire")
    }

    /// Dynamic pacing: 10 idle, 30 on a recent change, 60 only after repeat changes, then
    /// decay 60 → 30 → 10. All inputs are deterministic monotonic times; no timers.
    private static func autoFrameRateSchedule() {
        var schedule = NiuAutoFrameRateSchedule()
        precondition(NiuAutoFrameRateSchedule.idleFPS == 10)
        precondition(schedule.target(at: 0) == 10, "a fresh schedule idles at 10 FPS")
        precondition(schedule.record(changed: false, at: 0.1) == 10,
                     "unchanged frames must not raise the target")

        // A single changed frame after idle reacts at 30 FPS and must not rise while quiet.
        precondition(schedule.record(changed: true, at: 1) == 30)
        precondition(schedule.target(at: 1.52) == 30, "isolated change at +0.52 s must not rise")
        precondition(schedule.record(changed: false, at: 1.55) == 30,
                     "unchanged samples must not promote a lone change")
        precondition(schedule.target(at: 1.59) == 30)
        precondition(schedule.target(at: 1.62) == 10, "quiet decays to idle")

        // Repeated changes within a short gap reach 60, then decay to 30 and finally 10.
        var burst = NiuAutoFrameRateSchedule()
        precondition(burst.record(changed: true, at: 10) == 30)
        precondition(burst.record(changed: true, at: 10.05) == 30)
        precondition(burst.record(changed: true, at: 10.10) == 30)
        precondition(burst.record(changed: true, at: 10.15) == 60, "repeat changes reach 60")
        precondition(burst.target(at: 10.34) == 60, "high target holds briefly")
        precondition(burst.target(at: 10.36) == 30, "first decay step is 30")
        precondition(burst.target(at: 10.74) == 30)
        precondition(burst.target(at: 10.76) == 10, "second decay step is idle")

        // Intermittent changes with a gap longer than 0.12 s stay at 30.
        var intermittent = NiuAutoFrameRateSchedule()
        for at in [20.0, 20.2, 20.4, 20.6] {
            precondition(intermittent.record(changed: true, at: at) == 30,
                         "intermittent changes must stay at 30 FPS")
        }

        // Source cap: never above min(60, source), never 0 or negative.
        precondition(NiuAutoFrameRateSchedule.capped(60, sourceFrameRate: 60) == 60)
        precondition(NiuAutoFrameRateSchedule.capped(60, sourceFrameRate: 30) == 30,
                     "30 FPS source caps the 60 FPS target")
        precondition(NiuAutoFrameRateSchedule.capped(60, sourceFrameRate: 120) == 60)
        precondition(NiuAutoFrameRateSchedule.capped(30, sourceFrameRate: 30) == 30)
        precondition(NiuAutoFrameRateSchedule.capped(10, sourceFrameRate: 60) == 10)
        precondition(NiuAutoFrameRateSchedule.capped(60, sourceFrameRate: 0) == 1)
        precondition(NiuAutoFrameRateSchedule.capped(60, sourceFrameRate: -30) == 1)
        precondition(NiuAutoFrameRateSchedule.capped(0, sourceFrameRate: 60) == 1)
        for at in [0.0, 0.01, 0.29, 0.6, 10, 3600] {
            precondition(schedule.target(at: at) > 0, "target must always be positive")
        }
    }

    /// Automatic source selection: fixed output ≤30 requests 30, 40/50/60 or dynamic requests
    /// 60; manual 30/60 wins and unknown stored values resolve like automatic, never 0.
    private static func sourceFrameRateResolver() {
        for output in [10, 13, 15, 20, 30] {
            precondition(NiuSourceFrameRateResolver.resolvedSourceFPS(sourceRaw: 0, outputRaw: output) == 30,
                         "output \(output) must request a 30 FPS source")
        }
        for output in [0, 40, 50, 60] {
            precondition(NiuSourceFrameRateResolver.resolvedSourceFPS(sourceRaw: 0, outputRaw: output) == 60,
                         "output \(output) must request a 60 FPS source")
        }
        precondition(NiuSourceFrameRateResolver.resolvedSourceFPS(sourceRaw: 30, outputRaw: 60) == 30,
                     "manual 30 FPS must win")
        precondition(NiuSourceFrameRateResolver.resolvedSourceFPS(sourceRaw: 60, outputRaw: 10) == 60,
                     "manual 60 FPS must win")
        precondition(NiuSourceFrameRateResolver.resolvedSourceFPS(sourceRaw: 45, outputRaw: 15) == 30,
                     "unknown stored source resolves like automatic")
        precondition(NiuSourceFrameRateResolver.resolvedSourceFPS(sourceRaw: 45, outputRaw: 60) == 60)
        for source in [0, 30, 45, 60] {
            for output in [0, 10, 13, 15, 20, 30, 40, 50, 60] {
                precondition(NiuSourceFrameRateResolver.resolvedSourceFPS(sourceRaw: source,
                                                                          outputRaw: output) > 0,
                             "resolved source must always be positive")
            }
        }
    }

    private static func packetVectors() {
        let accessUnit = hexBytes("0000000165")
        let standard = NiuPacketBuilder.standardPackets(for: accessUnit, checksum: true)
        precondition(standard.count == 1)
        precondition(standard[0] == hexBytes("5aa50015030500000000000000000500000000000165c65196"),
                     "standard CRC packet vector mismatch")
        precondition(uint16(standard[0], at: 2) == 21)
        precondition(standard[0].count == 4 + 21)

        let zeroChecksum = NiuPacketBuilder.standardPackets(for: accessUnit, checksum: false)
        precondition(zeroChecksum[0] == hexBytes("5aa50015030500000000000000000500000000000165000096"),
                     "00 00 trailer must stay 00 00 96")

        var slicedBase = Data([0xee])
        slicedBase.append(contentsOf: accessUnit)
        let sliced = slicedBase[1...]
        precondition(NiuPacketBuilder.standardPackets(for: sliced, checksum: true)[0] == standard[0],
                     "packet builder must honor a non-zero startIndex")

        for (hex, expected) in [("5aa50006050700", UInt16(0x3468)),
                                ("5aa50006050800", UInt16(0x60b2)),
                                ("5aa5000a05090000000001", UInt16(0x1cd3)),
                                ("5aa50015030500000000000000000500000000000165", UInt16(0xc651))] {
            precondition(NiuPacketBuilder.crc16(hexBytes(hex)) == expected, "CRC vector \(hex) mismatch")
        }

        let standard4096 = NiuPacketBuilder.standardPackets(for: Data(repeating: 0x5a, count: 4096), checksum: false)
        precondition(standard4096.count == 1)
        precondition(uint16(standard4096[0], at: 2) == 4112)
        precondition(standard4096[0].count == 4 + 4112)

        let standard4097 = NiuPacketBuilder.standardPackets(for: Data(repeating: 0x5a, count: 4097), checksum: false)
        precondition(standard4097.count == 2)
        precondition(uint16(standard4097[0], at: 2) == 4112)
        precondition(uint16(standard4097[1], at: 2) == 17)
        precondition(standard4097.allSatisfy { $0.count == 4 + Int(uint16($0, at: 2)) })

        let nx = NiuPacketBuilder.timestampOffsetPackets(for: accessUnit, timestampMilliseconds: 0x1234_5678)
        precondition(nx.count == 1)
        precondition(nx[0] == hexBytes("5aa500150305123456784c0000000500000000000000016596"),
                     "timestamp＋offset packet vector mismatch")
        precondition(uint16(nx[0], at: 2) == 21)
        precondition(nx[0].count == 4 + 21)

        let truncated = NiuPacketBuilder.timestampOffsetPackets(for: accessUnit, timestampMilliseconds: 0x1_0000_0001)
        precondition(uint32(truncated[0], at: 6) == 1, "timestamp must truncate to low 32 bits")

        let nx4096 = NiuPacketBuilder.timestampOffsetPackets(for: Data(repeating: 0x5a, count: 4096),
                                                    timestampMilliseconds: 0x1_0000_0001)
        precondition(nx4096.count == 1)
        precondition(uint32(nx4096[0], at: 6) == 1)
        precondition(uint16(nx4096[0], at: 2) == 4112)
        precondition(nx4096[0].count == 4 + 4112)

        let nx4097 = NiuPacketBuilder.timestampOffsetPackets(for: Data(repeating: 0x5a, count: 4097),
                                                    timestampMilliseconds: 0x1_2345_6789)
        precondition(nx4097.count == 2)
        precondition(uint32(nx4097[0], at: 6) == 0x2345_6789)
        precondition(uint32(nx4097[0], at: 11) == 4097)
        precondition(uint32(nx4097[1], at: 6) == 0x2345_6789)
        precondition(uint32(nx4097[1], at: 11) == 4097)
        precondition(uint32(nx4097[0], at: 15) == 0)
        precondition(uint32(nx4097[1], at: 15) == 4096)
        precondition(uint16(nx4097[0], at: 2) == 4112)
        precondition(uint16(nx4097[1], at: 2) == 17)
        precondition(nx4097.allSatisfy { $0.count == 4 + Int(uint16($0, at: 2)) })
        precondition(nx4097[1][19] == 0x5a && nx4097[1].last == 0x96)
    }

    private static func uint16(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) << 8 | UInt16(data[base + 1])
    }

    private static func uint32(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base]) << 24 | UInt32(data[base + 1]) << 16
            | UInt32(data[base + 2]) << 8 | UInt32(data[base + 3])
    }

    private static func hexBytes(_ text: String) -> Data {
        var result = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let end = text.index(index, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex
            guard let byte = UInt8(text[index..<end], radix: 16) else {
                preconditionFailure("invalid hex \(text)")
            }
            result.append(byte)
            index = end
        }
        return result
    }

    private static func aspectCompensation(_ defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        let otherCases: [(NiuPreset, NiuResolution)] = [
            (.nxtHyper336, .w336), (.niuOS800x480, .w800), (.niuOS480x192, .w192),
            (.niuOS1024x600, .w1024), (.nxPro2025, .w336), (.fxPro2025, .w336),
            (.nxtMaster2025, .w336), (.fxtUltra2025, .w336), (.u3All2026, .w192), (.custom, .w260)
        ]

        // Defaults and boundaries: only NXT Hyper 800×260 defaults to on 125% / 100%.
        precondition(NiuAspectCompensation.disabled == NiuAspectCompensation(isEnabled: false, horizontalPercent: 100, verticalPercent: 100))
        precondition(NiuAspectCompensation.nxtHyperDefault == NiuAspectCompensation(isEnabled: true, horizontalPercent: 125, verticalPercent: 100))
        precondition(!NiuAspectCompensation.disabled.isEffective)
        precondition(NiuAspectCompensation.nxtHyperDefault.isEffective)
        precondition(!NiuAspectCompensation(isEnabled: true, horizontalPercent: 100, verticalPercent: 100).isEffective)
        precondition(!NiuAspectCompensation(isEnabled: true, horizontalPercent: 125, verticalPercent: 125).isEffective,
                     "equal axes must keep the normal rendering path")
        precondition(NiuAspectCompensation.percentages == Array(stride(from: 50, through: 150, by: 5)))
        precondition(NiuAspectCompensation.percentages.first == 50 && NiuAspectCompensation.percentages.last == 150)
        var clamped = NiuAspectCompensation(isEnabled: true, horizontalPercent: 10, verticalPercent: 999)
        precondition(clamped.horizontalPercent == 50 && clamped.verticalPercent == 150)
        clamped.horizontalPercent = 49
        clamped.verticalPercent = 151
        precondition(clamped.horizontalPercent == 50 && clamped.verticalPercent == 150)
        clamped.horizontalPercent = 150
        clamped.verticalPercent = 50
        precondition(clamped.horizontalPercent == 150 && clamped.verticalPercent == 50)

        precondition(NiuAspectCompensationStore.defaultCompensation(preset: .nxtHyper260, resolution: .w260) == .nxtHyperDefault)
        precondition(NiuAspectCompensationStore.defaultCompensation(preset: .nxtHyper260, resolution: .w336) == .disabled)
        precondition(NiuAspectCompensationStore.defaultCompensation(preset: .nxtHyper336, resolution: .w336) == .disabled)
        for (preset, resolution) in otherCases {
            precondition(NiuAspectCompensationStore.defaultCompensation(preset: preset, resolution: resolution) == .disabled,
                         "\(preset) must default to disabled 100/100")
        }
        precondition(NiuAspectCompensationStore.load(preset: .nxtHyper260, resolution: .w260, defaults: defaults) == .nxtHyperDefault)
        for (preset, resolution) in otherCases {
            precondition(NiuAspectCompensationStore.load(preset: preset, model: preset.modelIdentity,
                                                          resolution: resolution, defaults: defaults) == .disabled,
                         "\(preset) must load disabled 100/100 without saved keys")
        }

        // Legacy saved options missing new fields: Hyper default on, others off.
        defaults.set(NiuPreset.nxtHyper260.rawValue, forKey: NiuPresetStore.key)
        defaults.set(800, forKey: "niuVideo.width")
        defaults.set(260, forKey: "niuVideo.height")
        defaults.set(60, forKey: "niuVideo.frameRate")
        precondition(NiuAspectCompensationStore.load(preset: .nxtHyper260, resolution: .w260, defaults: defaults) == .nxtHyperDefault)
        defaults.set(NiuPreset.nxtHyper336.rawValue, forKey: NiuPresetStore.key)
        precondition(NiuAspectCompensationStore.load(preset: .nxtHyper336, resolution: .w336, defaults: defaults) == .disabled)
        defaults.set(NiuPreset.custom.rawValue, forKey: NiuPresetStore.key)
        precondition(NiuAspectCompensationStore.load(preset: .custom, resolution: .w260, defaults: defaults) == .disabled)

        // Manual off and edits persist, including partial/out-of-range legacy values.
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        let hyperEdited = NiuAspectCompensation(isEnabled: true, horizontalPercent: 130, verticalPercent: 90)
        NiuAspectCompensationStore.save(hyperEdited, preset: .nxtHyper260, model: nil, resolution: .w260, defaults: defaults)
        precondition(NiuAspectCompensationStore.load(preset: .nxtHyper260, resolution: .w260, defaults: defaults) == hyperEdited)
        let fxEdited = NiuAspectCompensation(isEnabled: true, horizontalPercent: 150, verticalPercent: 50)
        NiuAspectCompensationStore.save(fxEdited, preset: .fxPro2025, model: .fxPro2025, resolution: .w800, defaults: defaults)
        precondition(NiuAspectCompensationStore.load(preset: .fxPro2025, model: .fxPro2025,
                                                      resolution: .w800, defaults: defaults) == fxEdited)
        precondition(NiuAspectCompensationStore.load(preset: .nxtHyper260, resolution: .w260, defaults: defaults) == hyperEdited,
                     "editing FX Pro must not leak into Hyper")
        let hyperOff = NiuAspectCompensation(isEnabled: false, horizontalPercent: 130, verticalPercent: 90)
        NiuAspectCompensationStore.save(hyperOff, preset: .nxtHyper260, model: nil, resolution: .w260, defaults: defaults)
        precondition(NiuAspectCompensationStore.load(preset: .nxtHyper260, resolution: .w260, defaults: defaults) == hyperOff)
        precondition(NiuAspectCompensationStore.load(preset: .fxPro2025, model: .fxPro2025,
                                                      resolution: .w800, defaults: defaults) == fxEdited,
                     "manual off on Hyper must not reset FX Pro")
        for (preset, resolution) in otherCases where preset != .fxPro2025 {
            precondition(NiuAspectCompensationStore.load(preset: preset, model: preset.modelIdentity,
                                                          resolution: resolution, defaults: defaults) == .disabled,
                         "\(preset) must stay at its own default")
        }
        let presetScoped = NiuAspectCompensation(isEnabled: true, horizontalPercent: 110, verticalPercent: 90)
        NiuAspectCompensationStore.save(presetScoped, preset: .niuOS800x480, model: nil, resolution: .w800, defaults: defaults)
        precondition(NiuAspectCompensationStore.load(preset: .niuOS800x480, model: nil,
                                                      resolution: .w800, defaults: defaults) == presetScoped)
        precondition(NiuAspectCompensationStore.load(preset: .niuOS800x480, model: .nxWindPro2026,
                                                      resolution: .w800, defaults: defaults) == .disabled,
                     "explicit model scope must not inherit preset-only preferences")

        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        let enabledKey = NiuAspectCompensationStore.enabledKey(preset: .nxtHyper260)
        let horizontalKey = NiuAspectCompensationStore.horizontalKey(preset: .nxtHyper260)
        let verticalKey = NiuAspectCompensationStore.verticalKey(preset: .nxtHyper260)
        defaults.set(false, forKey: enabledKey)
        let partialOff = NiuAspectCompensationStore.load(preset: .nxtHyper260, resolution: .w260, defaults: defaults)
        precondition(!partialOff.isEnabled && partialOff.horizontalPercent == 125 && partialOff.verticalPercent == 100)
        defaults.removeObject(forKey: enabledKey)
        defaults.set(135, forKey: horizontalKey)
        defaults.set(95, forKey: verticalKey)
        let partialValues = NiuAspectCompensationStore.load(preset: .nxtHyper260, resolution: .w260, defaults: defaults)
        precondition(partialValues.isEnabled && partialValues.horizontalPercent == 135 && partialValues.verticalPercent == 95)
        defaults.set(1, forKey: horizontalKey)
        defaults.set(999, forKey: verticalKey)
        let clampedStored = NiuAspectCompensationStore.load(preset: .nxtHyper260, resolution: .w260, defaults: defaults)
        precondition(clampedStored.horizontalPercent == 50 && clampedStored.verticalPercent == 150)
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")

        // Geometry: Hyper default requests 1280×520 -> 800×260; disabled stays 1600×520.
        let defaultGeometry = NiuAspectGeometry(resolution: .w260, compensation: .nxtHyperDefault)
        precondition(defaultGeometry.usesCompensation)
        precondition(defaultGeometry.layoutSize == NiuAspectGeometry.Size(width: 640, height: 260))
        precondition(defaultGeometry.sourceSize == NiuAspectGeometry.Size(width: 1280, height: 520))
        let defaultRect = defaultGeometry.renderRect(actualWidth: 1280, actualHeight: 520)
        precondition(abs(defaultRect.x) < 0.0001 && abs(defaultRect.y) < 0.0001)
        precondition(abs(defaultRect.width - 800) < 0.0001 && abs(defaultRect.height - 260) < 0.0001)
        precondition(abs(defaultRect.scaleX - 0.625) < 0.0001 && abs(defaultRect.scaleY - 0.5) < 0.0001)
        precondition(abs(defaultRect.scaleX / defaultRect.scaleY - 1.25) < 0.0001)
        precondition(!defaultGeometry.canReuseSource(actualWidth: 800, actualHeight: 260))
        let mapRect = defaultGeometry.renderRect(actualWidth: defaultGeometry.layoutSize.width,
                                                 actualHeight: defaultGeometry.layoutSize.height)
        precondition(mapRect.width == defaultRect.width && mapRect.height == defaultRect.height &&
                     mapRect.x == defaultRect.x && mapRect.y == defaultRect.y,
                     "logical map canvas must fill the same display area as CarPlay")

        let windGeometry = NiuAspectGeometry(resolution: .w800, compensation: .disabled)
        for margin in [0, 32, 40] {
            let fit = windGeometry.renderRect(actualWidth: 800, actualHeight: 480 - margin,
                                               area: DisplayViewArea(top: margin))
            precondition(fit.x == 0 && fit.y == 0 && fit.width == 800 && fit.height == Double(480 - margin))
        }
        let insetFit = windGeometry.renderRect(actualWidth: 758, actualHeight: 428,
                                               area: DisplayViewArea(left: 18, right: 24, top: 40, bottom: 12))
        precondition(insetFit.x == 18 && insetFit.y == 12 && insetFit.width == 758 && insetFit.height == 428)
        let disabledGeometry = NiuAspectGeometry(resolution: .w260, compensation: .disabled)
        precondition(!disabledGeometry.usesCompensation)
        precondition(disabledGeometry.sourceSize == NiuAspectGeometry.Size(width: 1600, height: 520))
        let disabledRect = disabledGeometry.renderRect(actualWidth: 1600, actualHeight: 520)
        precondition(abs(disabledRect.x) < 0.0001 && abs(disabledRect.y) < 0.0001)
        precondition(abs(disabledRect.width - 800) < 0.0001 && abs(disabledRect.height - 260) < 0.0001)
        precondition(abs(disabledRect.scaleX - 0.5) < 0.0001 && abs(disabledRect.scaleY - 0.5) < 0.0001)
        precondition(disabledGeometry.canReuseSource(actualWidth: 800, actualHeight: 260))

        let equalGeometry = NiuAspectGeometry(resolution: .w260, compensation: NiuAspectCompensation(isEnabled: true, horizontalPercent: 125, verticalPercent: 125))
        precondition(!equalGeometry.usesCompensation)
        precondition(equalGeometry.sourceSize == disabledGeometry.sourceSize)
        precondition(equalGeometry.renderRect(actualWidth: 1600, actualHeight: 520) == disabledRect)
        precondition(equalGeometry.canReuseSource(actualWidth: 800, actualHeight: 260))
        precondition(equalGeometry.sourceHint == disabledGeometry.sourceHint)
        let equalHundred = NiuAspectGeometry(resolution: .w260, compensation: NiuAspectCompensation(isEnabled: true, horizontalPercent: 100, verticalPercent: 100))
        precondition(!equalHundred.usesCompensation && equalHundred.sourceSize == disabledGeometry.sourceSize)
        precondition(equalHundred.renderRect(actualWidth: 1600, actualHeight: 520) == disabledRect)

        // Other models keep their original source canvas and disabled defaults.
        for (preset, resolution) in otherCases {
            let canvas = resolution.sourceCanvas
            let geometry = NiuAspectGeometry(resolution: resolution,
                                              compensation: NiuAspectCompensationStore.defaultCompensation(preset: preset, resolution: resolution))
            precondition(geometry.sourceSize == NiuAspectGeometry.Size(width: canvas.width, height: canvas.height),
                         "\(preset) source canvas must remain unchanged")
            precondition(!geometry.usesCompensation)
        }

        // 50% / 150% boundaries remain even, bounded, at least 320 on standard presets, and fit without crop.
        let extremes: [(Int, Int)] = [(50, 150), (150, 50)]
        let standardResolutions: [NiuResolution] = [.w260, .w336, .w192, .w800, .w1024, .w360, .w320, .w480]
        for (horizontal, vertical) in extremes {
            let compensation = NiuAspectCompensation(isEnabled: true, horizontalPercent: horizontal, verticalPercent: vertical)
            for resolution in standardResolutions {
                let geometry = NiuAspectGeometry(resolution: resolution, compensation: compensation)
                let source = geometry.sourceSize
                precondition(source.width % 2 == 0 && source.height % 2 == 0)
                precondition(source.width >= 320 && source.height >= 320,
                             "\(resolution.title) \(horizontal)/\(vertical) source must keep min 320, got \(source.width)×\(source.height)")
                precondition(source.width <= NiuAspectGeometry.maximumSourceSide && source.height <= NiuAspectGeometry.maximumSourceSide)
                precondition(source.width * source.height <= NiuAspectGeometry.maximumSourceArea)
                let rect = geometry.renderRect(actualWidth: source.width, actualHeight: source.height)
                precondition(rect.x >= -0.01 && rect.y >= -0.01)
                precondition(rect.width <= Double(resolution.width) + 0.01 && rect.height <= Double(resolution.height) + 0.01)
                precondition(abs(rect.x + rect.width / 2 - Double(resolution.width) / 2) < 0.01)
                precondition(abs(rect.y + rect.height / 2 - Double(resolution.height) / 2) < 0.01)
                let expectedRatio = Double(horizontal) / Double(vertical)
                precondition(abs(rect.scaleX / rect.scaleY - expectedRatio) < 0.001,
                             "\(resolution.title) relative scale must be X:Y")
            }
        }
        let ultraWide = NiuResolution(width: 1920, height: 240)
        let boundedGeometry = NiuAspectGeometry(resolution: ultraWide, compensation: NiuAspectCompensation(isEnabled: true, horizontalPercent: 50, verticalPercent: 150))
        let boundedSource = boundedGeometry.sourceSize
        precondition(boundedSource.width % 2 == 0 && boundedSource.height % 2 == 0)
        precondition(boundedSource.width <= NiuAspectGeometry.maximumSourceSide && boundedSource.height <= NiuAspectGeometry.maximumSourceSide)
        precondition(boundedSource.width * boundedSource.height <= NiuAspectGeometry.maximumSourceArea,
                     "extreme compensation must stay bounded")
        precondition(boundedSource.width >= 320 && boundedSource.height >= 320,
                     "1920×240 at 50%/150% must clamp short side to min 320")

        // Actual source differs or equals output: general centered FIT with X:Y, no fast-path bypass or crop.
        let fallbackRect = defaultGeometry.renderRect(actualWidth: 1600, actualHeight: 520)
        precondition(fallbackRect.x >= 0 && fallbackRect.y >= 0)
        precondition(fallbackRect.width <= 800.001 && fallbackRect.height <= 260.001)
        precondition(abs(fallbackRect.scaleX / fallbackRect.scaleY - 1.25) < 0.001)
        precondition(abs(fallbackRect.x + fallbackRect.width / 2 - 400) < 0.01)
        precondition(abs(fallbackRect.y + fallbackRect.height / 2 - 130) < 0.01)
        let equalActualRect = defaultGeometry.renderRect(actualWidth: 800, actualHeight: 260)
        precondition(abs(equalActualRect.scaleX - 1.0) < 0.0001 && abs(equalActualRect.scaleY - 0.8) < 0.0001)
        precondition(equalActualRect.width <= 800.001 && equalActualRect.height <= 260.001)
        precondition(!defaultGeometry.canReuseSource(actualWidth: 800, actualHeight: 260),
                     "equal dimensions must not bypass active compensation")

        // Display summary/log hint agree with geometry; margins still work on compensated source dimensions.
        precondition(defaultGeometry.sourceHint.contains("1280×520"))
        precondition(defaultGeometry.sourceHint.contains("125%") && defaultGeometry.sourceHint.contains("100%"))
        precondition(defaultGeometry.effectiveSummary.contains("125%") && defaultGeometry.effectiveSummary.contains("800×260"))
        precondition(disabledGeometry.sourceHint == " · 源 1600×520")
        precondition(disabledGeometry.effectiveSummary.contains("关"))
        precondition(equalGeometry.sourceHint == disabledGeometry.sourceHint)
        // U3 Pro identity added later: old preset-scoped aspect preference is read without migration loss.
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        let oldU3Compensation = NiuAspectCompensation(isEnabled: true, horizontalPercent: 120, verticalPercent: 90)
        NiuAspectCompensationStore.save(oldU3Compensation, preset: .u3All2026, model: nil,
                                        resolution: .w192, defaults: defaults)
        precondition(NiuAspectCompensationStore.load(preset: .u3All2026, model: .u3Pro2026,
                                                      resolution: .w192, defaults: defaults) == oldU3Compensation)
        NiuAspectCompensationStore.save(.disabled, preset: .u3All2026, model: .u3Pro2026,
                                        resolution: .w192, defaults: defaults)
        precondition(NiuAspectCompensationStore.load(preset: .u3All2026, model: .u3Pro2026,
                                                      resolution: .w192, defaults: defaults) == .disabled,
                     "new U3 model-scoped preferences win over legacy preset scope")
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        DisplayViewArea(top: 8, bottom: 4).save(output: 63, instrument: "800x260", defaults: defaults)
        let area = DisplayViewArea.load(output: 63, instrument: "800x260", defaults: defaults)
            .rect(width: defaultGeometry.sourceWidth, height: defaultGeometry.sourceHeight)
        precondition(area == DisplayViewArea.Rect(x: 0, y: 8, width: 1280, height: 508))
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
    }

    /// Manual CarPlay source canvas scale: auto remains byte-identical, ratios stay even and
    /// bounded, and local preferences stay isolated per model/preset and resolution.
    private static func sourceCanvasScale(_ defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        precondition(NiuSourceCanvasScale.allCases == [.automatic, .x125, .x150, .x200])
        precondition(NiuSourceCanvasScale.automatic.rawValue == 0 && NiuSourceCanvasScale.x125.rawValue == 125 &&
                     NiuSourceCanvasScale.x150.rawValue == 150 && NiuSourceCanvasScale.x200.rawValue == 200)
        precondition(NiuSourceCanvasScale(rawValue: 999) == nil)
        precondition(NiuSourceCanvasScale.automatic.factor == nil && NiuSourceCanvasScale.x125.factor == 1.25 &&
                     NiuSourceCanvasScale.x150.factor == 1.5 && NiuSourceCanvasScale.x200.factor == 2)

        // 800×336 without compensation: auto stays 800×336; manual options only enlarge source pixels.
        let scaleGeometryCases: [(NiuSourceCanvasScale, Int, Int)] = [
            (.automatic, 800, 336), (.x125, 1000, 420), (.x150, 1200, 504), (.x200, 1600, 672)
        ]
        for (scale, width, height) in scaleGeometryCases {
            let geometry = NiuAspectGeometry(resolution: .w336, compensation: .disabled, sourceCanvasScale: scale)
            precondition(geometry.outputWidth == 800 && geometry.outputHeight == 336)
            precondition(geometry.sourceWidth == width && geometry.sourceHeight == height,
                         "800×336 \(scale) must be \(width)×\(height)")
            precondition(!geometry.usesCompensation)
            precondition(geometry.layoutSize == NiuAspectGeometry.Size(width: 800, height: 336))
            let rect = geometry.renderRect(actualWidth: geometry.sourceWidth, actualHeight: geometry.sourceHeight)
            precondition(abs(rect.x) < 0.0001 && abs(rect.y) < 0.0001)
            precondition(abs(rect.width - 800) < 0.0001 && abs(rect.height - 336) < 0.0001)
        }

        // Auto paths (default, small canvas, compensation) stay intact.
        let autoDefault = NiuAspectGeometry(resolution: .w260, compensation: .nxtHyperDefault)
        let explicitAuto = NiuAspectGeometry(resolution: .w260, compensation: .nxtHyperDefault, sourceCanvasScale: .automatic)
        precondition(autoDefault == explicitAuto)
        precondition(explicitAuto.sourceSize == NiuAspectGeometry.Size(width: 1280, height: 520))
        let smallCanvas = NiuAspectGeometry(resolution: .w192, compensation: .disabled)
        precondition(smallCanvas.sourceSize == NiuAspectGeometry.Size(width: 960, height: 384))
        let smallScaled = NiuAspectGeometry(resolution: .w192, compensation: .disabled, sourceCanvasScale: .x150)
        precondition(smallScaled.sourceSize == NiuAspectGeometry.Size(width: 1440, height: 576))
        let compensatedScaled = NiuAspectGeometry(resolution: .w260, compensation: .nxtHyperDefault,
                                                  sourceCanvasScale: .x125)
        precondition(compensatedScaled.usesCompensation &&
                     compensatedScaled.sourceSize == NiuAspectGeometry.Size(width: 1600, height: 650))
        let compensatedFit = NiuAspectGeometry(resolution: .w260, compensation: .nxtHyperDefault,
                                               sourceCanvasScale: .x150)
        precondition(compensatedFit.sourceSize == NiuAspectGeometry.Size(width: 1920, height: 780))
        precondition(compensatedFit.renderRect(actualWidth: 1920, actualHeight: 780).width <= 800.001)

        // Maximum side/area clamp stays even and proportional, and never shrinks the automatic canvas.
        let standardResolutions: [NiuResolution] = [.w260, .w336, .w192, .w800, .w1024, .w360, .w320, .w480]
        let compensations: [NiuAspectCompensation] = [
            .disabled,
            .nxtHyperDefault,
            NiuAspectCompensation(isEnabled: true, horizontalPercent: 50, verticalPercent: 150),
            NiuAspectCompensation(isEnabled: true, horizontalPercent: 150, verticalPercent: 50)
        ]
        for resolution in standardResolutions {
            for compensation in compensations {
                let automatic = NiuAspectGeometry(resolution: resolution, compensation: compensation)
                for scale in NiuSourceCanvasScale.allCases {
                    let geometry = NiuAspectGeometry(resolution: resolution, compensation: compensation,
                                                     sourceCanvasScale: scale)
                    let source = geometry.sourceSize
                    precondition(source.width % 2 == 0 && source.height % 2 == 0)
                    precondition(source.width >= automatic.sourceWidth && source.height >= automatic.sourceHeight)
                    precondition(source.width <= NiuAspectGeometry.maximumSourceSide &&
                                 source.height <= NiuAspectGeometry.maximumSourceSide)
                    precondition(source.width * source.height <= NiuAspectGeometry.maximumSourceArea)
                    precondition(geometry.outputWidth == resolution.width && geometry.outputHeight == resolution.height)
                }
            }
        }
        let clampedScaled = NiuAspectGeometry(resolution: .w260, compensation: .nxtHyperDefault,
                                              sourceCanvasScale: .x200)
        let clampedSource = clampedScaled.sourceSize
        let automaticClamped = NiuAspectGeometry(resolution: .w260, compensation: .nxtHyperDefault).sourceSize
        precondition(clampedSource.width > automaticClamped.width && clampedSource.height > automaticClamped.height)
        precondition(clampedSource.width % 2 == 0 && clampedSource.height % 2 == 0)
        precondition(clampedSource.width <= NiuAspectGeometry.maximumSourceSide &&
                     clampedSource.height <= NiuAspectGeometry.maximumSourceSide &&
                     clampedSource.width * clampedSource.height <= NiuAspectGeometry.maximumSourceArea)
        precondition(abs(Double(clampedSource.width) / Double(clampedSource.height)
                         - Double(automaticClamped.width) / Double(automaticClamped.height)) < 0.02)
        let wideScaled = NiuAspectGeometry(
            resolution: NiuResolution(width: 1920, height: 240),
            compensation: NiuAspectCompensation(isEnabled: true, horizontalPercent: 50, verticalPercent: 150),
            sourceCanvasScale: .x200)
        let wideSource = wideScaled.sourceSize
        precondition(wideSource.width % 2 == 0 && wideSource.height % 2 == 0)
        precondition(wideSource.width <= NiuAspectGeometry.maximumSourceSide &&
                     wideSource.height <= NiuAspectGeometry.maximumSourceSide &&
                     wideSource.width * wideSource.height <= NiuAspectGeometry.maximumSourceArea)
        precondition(wideSource.width >= 320 && wideSource.height >= 320)

        // Persistence: missing/invalid values are automatic; scopes are isolated by model/preset and resolution.
        precondition(NiuSourceCanvasScaleStore.load(preset: .nxtHyper260, resolution: .w336, defaults: defaults) == .automatic)
        NiuSourceCanvasScaleStore.save(.x150, preset: .nxtHyper260, resolution: .w336, defaults: defaults)
        precondition(NiuSourceCanvasScaleStore.load(preset: .nxtHyper260, resolution: .w336, defaults: defaults) == .x150)
        precondition(NiuSourceCanvasScaleStore.load(preset: .nxtHyper260, resolution: .w260, defaults: defaults) == .automatic,
                     "different resolution must stay isolated")
        precondition(NiuSourceCanvasScaleStore.load(preset: .fxPro2025, model: .fxPro2025,
                                                     resolution: .w336, defaults: defaults) == .automatic,
                     "different model must stay isolated")
        NiuSourceCanvasScaleStore.save(.x200, preset: .fxPro2025, model: .fxPro2025,
                                       resolution: .w336, defaults: defaults)
        precondition(NiuSourceCanvasScaleStore.load(preset: .fxPro2025, model: .fxPro2025,
                                                     resolution: .w336, defaults: defaults) == .x200)
        precondition(NiuSourceCanvasScaleStore.load(preset: .fxPro2025, model: .fxPro2025,
                                                     resolution: .w800, defaults: defaults) == .automatic,
                     "model scope resolution must stay isolated")
        precondition(NiuSourceCanvasScaleStore.load(preset: .nxtHyper260, resolution: .w336, defaults: defaults) == .x150,
                     "editing another model must not leak")
        precondition(NiuSourceCanvasScaleStore.load(preset: .fxPro2025, resolution: .w336, defaults: defaults) == .automatic,
                     "preset fallback must not inherit explicit model scope")
        NiuSourceCanvasScaleStore.save(.x125, preset: .niuOS800x480, resolution: .w800, defaults: defaults)
        precondition(NiuSourceCanvasScaleStore.load(preset: .niuOS800x480, resolution: .w800, defaults: defaults) == .x125)
        precondition(NiuSourceCanvasScaleStore.load(preset: .niuOS800x480, model: .nxWindPro2026,
                                                     resolution: .w800, defaults: defaults) == .automatic,
                     "explicit model scope must not inherit preset-only scale")
        let key = NiuSourceCanvasScaleStore.key(preset: .nxtHyper260, resolution: .w336)
        defaults.set(999, forKey: key)
        precondition(NiuSourceCanvasScaleStore.load(preset: .nxtHyper260, resolution: .w336, defaults: defaults) == .automatic)
        defaults.set("1.25x", forKey: key)
        precondition(NiuSourceCanvasScaleStore.load(preset: .nxtHyper260, resolution: .w336, defaults: defaults) == .automatic)
        defaults.removeObject(forKey: key)
        precondition(NiuSourceCanvasScaleStore.load(preset: .nxtHyper260, resolution: .w336, defaults: defaults) == .automatic)
        NiuSourceCanvasScaleStore.save(.x200, preset: .nxtHyper260, resolution: .w336, defaults: defaults)
        precondition(NiuSourceCanvasScaleStore.load(preset: .nxtHyper260, resolution: .w336, defaults: defaults) == .x200)
        NiuSourceCanvasScaleStore.save(.automatic, preset: .nxtHyper260, resolution: .w336, defaults: defaults)
        precondition(NiuSourceCanvasScaleStore.load(preset: .nxtHyper260, resolution: .w336, defaults: defaults) == .automatic,
                     "clearing scale must return to automatic")
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
    }

    private static func margins(_ defaults: UserDefaults) {
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        // Standard presets default to full screen and never inherit the legacy 48 px top margin.
        for instrument in ["800x336", "800x480", "480x192", "1024x600", "720x432", "640x384"] {
            precondition(DisplayViewArea.load(output: 63, instrument: instrument, defaults: defaults) == .full,
                         "\(instrument) must default to full screen")
        }
        // NIU no longer has an output-wide margin; remaining nil-instrument loads are full.
        precondition(DisplayViewArea.load(output: 63, defaults: defaults) == .full)

        // Legacy NX migration copies the old output-wide margins (or the old 48 px default) to the size key.
        defaults.set([0, 0, 48, 0], forKey: "carPlayViewArea.63")
        DisplayViewArea.migrateLegacyNIUMargins(to: .w800, defaults: defaults)
        precondition(DisplayViewArea.load(output: 63, instrument: "800x480", defaults: defaults) == DisplayViewArea(top: 48))
        DisplayViewArea(top: 10).save(output: 63, instrument: "800x480", defaults: defaults)
        DisplayViewArea.migrateLegacyNIUMargins(to: .w800, defaults: defaults)
        precondition(DisplayViewArea.load(output: 63, instrument: "800x480", defaults: defaults) == DisplayViewArea(top: 10),
                     "an existing size-specific margin must win over migration")
        defaults.removeObject(forKey: "carPlayViewArea.63")
        defaults.removeObject(forKey: "carPlayViewArea.63.720x432")
        DisplayViewArea.migrateLegacyNIUMargins(to: .w720, defaults: defaults)
        precondition(DisplayViewArea.load(output: 63, instrument: "720x432", defaults: defaults) == DisplayViewArea(top: 48),
                     "missing old margins must migrate the former 48 px default")

        // Old timestamp-format experimental margins migrate to the 800×480 size key; existing size wins.
        defaults.set([0, 0, 20, 0], forKey: "carPlayViewArea.63.experimental.nx2025.800x480")
        defaults.removeObject(forKey: "carPlayViewArea.63.800x480")
        DisplayViewArea.migrateTimestampExperimentalMargins(to: .w800, defaults: defaults)
        precondition(DisplayViewArea.load(output: 63, instrument: "800x480", defaults: defaults) == DisplayViewArea(top: 20))
        DisplayViewArea(top: 12).save(output: 63, instrument: "800x480", defaults: defaults)
        DisplayViewArea.migrateTimestampExperimentalMargins(to: .w800, defaults: defaults)
        precondition(DisplayViewArea.load(output: 63, instrument: "800x480", defaults: defaults) == DisplayViewArea(top: 12),
                     "an existing 800×480 margin must win over experimental migration")

        // NIU sizes are stored separately and default to full screen.
        let instrument = "480x272"
        precondition(DisplayViewArea.load(output: 63, instrument: instrument, defaults: defaults) == .full)
        DisplayViewArea(top: 8, bottom: 4).save(output: 63, instrument: instrument, defaults: defaults)
        precondition(DisplayViewArea.load(output: 63, instrument: instrument, defaults: defaults) == DisplayViewArea(top: 8, bottom: 4))

        // Restoring the size-specific area to full removes its key and reloads as full.
        DisplayViewArea.full.save(output: 63, instrument: instrument, defaults: defaults)
        precondition(DisplayViewArea.load(output: 63, instrument: instrument, defaults: defaults) == .full)

        // Unrelated outputs keep their own defaults and none gains NIU's top margin.
        precondition(DisplayViewArea.load(output: 46, defaults: defaults) == DisplayViewArea(bottom: 30))
        precondition(DisplayViewArea.load(output: 46, instrument: "x", defaults: defaults) == DisplayViewArea(bottom: 30))
        precondition(DisplayViewArea.load(output: 1, defaults: defaults) == .full)

        // Upstream 800NK Advanced default and per-instrument override stay intact.
        precondition(DisplayViewArea.load(output: 67, defaults: defaults) == DisplayViewArea(top: 22))
        DisplayViewArea(top: 30).save(output: 67, instrument: "nwt150", defaults: defaults)
        precondition(DisplayViewArea.load(output: 67, instrument: "nwt150", defaults: defaults) == DisplayViewArea(top: 30))
        precondition(DisplayViewArea.load(output: 67, defaults: defaults) == DisplayViewArea(top: 22))

        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        precondition(DisplayViewArea.loadNIU(model: .nxPro2025, resolution: .w336, defaults: defaults)
            .rect(width: 800, height: 336) == DisplayViewArea.Rect(x: 0, y: 0, width: 800, height: 320))
        precondition(DisplayViewArea.loadNIU(model: .fxPro2025, resolution: .w336, defaults: defaults) == .full)
        DisplayViewArea.saveNIU(.full, model: .nxPro2025, resolution: .w336, defaults: defaults)
        precondition(DisplayViewArea.loadNIU(model: .nxPro2025, resolution: .w336, defaults: defaults) == .full)

        // NX Wind Pro uses 32 px and NX Hyper 48 px, subject to the original 320 minimum.
        // U3 Pro (480×192 source 960×384) defaults to full screen; keys stay model-scoped.
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")
        precondition(DisplayViewArea.loadNIU(model: .nxWindPro2026, resolution: .w800, defaults: defaults) ==
                     DisplayViewArea(top: 32))
        precondition(DisplayViewArea.niuDefaultArea(model: .nxWindPro2026).rect(width: 800, height: 480) ==
                     DisplayViewArea.Rect(x: 0, y: 32, width: 800, height: 448))
        precondition(DisplayViewArea.loadNIU(model: .nxHyper2026, resolution: .w800, defaults: defaults) ==
                     DisplayViewArea(top: 48))
        precondition(DisplayViewArea.loadNIU(model: .u3Pro2026, resolution: .w192, defaults: defaults) == .full)
        precondition(DisplayViewArea.loadNIU(model: nil, resolution: .w192, defaults: defaults) == .full)
        precondition(DisplayViewArea(top: 48).rect(width: 800, height: 480) ==
                     DisplayViewArea.Rect(x: 0, y: 48, width: 800, height: 432))
        precondition(DisplayViewArea(top: 48).rect(width: 960, height: 384) ==
                     DisplayViewArea.Rect(x: 0, y: 48, width: 960, height: 336),
                     "source 960×384 can fit the top margin while keeping at least 320 px")
        precondition(DisplayViewArea(top: 48).rect(width: 480, height: 192) ==
                     DisplayViewArea.Rect(x: 0, y: 0, width: 480, height: 192),
                     "below 320 px the original rect rule keeps the whole frame")
        precondition(DisplayViewArea.full.rect(width: 960, height: 384) ==
                     DisplayViewArea.Rect(x: 0, y: 0, width: 960, height: 384),
                     "U3 default full screen must not deduct 48 px from the upscaled source")

        // Existing same-model margins are respected; another NX model must not inherit them.
        defaults.set([0, 0, 12, 0], forKey: "carPlayViewArea.63.800x480")
        precondition(DisplayViewArea.loadNIU(model: .nxWindPro2026, resolution: .w800, defaults: defaults) ==
                     DisplayViewArea(top: 12), "legacy NX Wind Pro margin must be preserved")
        precondition(DisplayViewArea.loadNIU(model: .nxHyper2026, resolution: .w800, defaults: defaults) ==
                     DisplayViewArea(top: 48), "NX Hyper must not inherit NX Wind Pro margins")
        DisplayViewArea.saveNIU(DisplayViewArea(top: 20), model: .nxWindPro2026, resolution: .w800, defaults: defaults)
        precondition(DisplayViewArea.loadNIU(model: .nxWindPro2026, resolution: .w800, defaults: defaults) ==
                     DisplayViewArea(top: 20))
        precondition(DisplayViewArea.loadNIU(model: .nxHyper2026, resolution: .w800, defaults: defaults) ==
                     DisplayViewArea(top: 48))
        DisplayViewArea.saveNIU(.full, model: .nxHyper2026, resolution: .w800, defaults: defaults)
        precondition(DisplayViewArea.loadNIU(model: .nxHyper2026, resolution: .w800, defaults: defaults) == .full,
                     "explicit full screen must persist against the top-bar default")
        defaults.set([0, 0, 6, 0], forKey: "carPlayViewArea.63.480x192")
        precondition(DisplayViewArea.loadNIU(model: .u3Pro2026, resolution: .w192, defaults: defaults) ==
                     DisplayViewArea(top: 6), "existing U3 480×192 margin must be preserved")
        precondition(DisplayViewArea.loadNIU(model: .nxWindPro2026, resolution: .w800, defaults: defaults) ==
                     DisplayViewArea(top: 20), "U3 legacy 480×192 margin must not leak to NX")
        DisplayViewArea.saveNIU(.full, model: .u3Pro2026, resolution: .w192, defaults: defaults)
        precondition(DisplayViewArea.loadNIU(model: .u3Pro2026, resolution: .w192, defaults: defaults) == .full)
        defaults.removePersistentDomain(forName: "CarWithin.NiuDisplaySmoke")

        // Refusal/occupancy messaging must ask to stop other projections; it is not inferred from silence.
        precondition(NiuDashboardRefusal.message(status: 3).contains("占用"))
        precondition(NiuDashboardRefusal.message(status: 3).contains("停止其它投屏"))
        precondition(NiuDashboardRefusal.message(status: 3).contains("若提示通道占用"))
        precondition(!NiuDashboardRefusal.message(status: 9).contains("通道可能被占用"))

        // FX Pro configuration dedupe: resend on new TCP connection/refresh, dedupe again after.
        var configTracker = NiuSentConfigurationTracker()
        let configA = Data([0, 0, 0, 1, 0x67, 1])
        let configB = Data([0, 0, 0, 1, 0x67, 2])
        precondition(!configTracker.shouldSkip(configA))
        precondition(configTracker.shouldSkip(configA))
        precondition(!configTracker.shouldSkip(configB))
        configTracker.reset()
        precondition(!configTracker.shouldSkip(configB))
        precondition(configTracker.shouldSkip(configB))

        // Runtime evidence separates TCP, first frame, valid response and unknown screen confirmation.
        let runtime = NiuOutputRuntimeStatus(connectedAt: 10, tcpConnected: true, firstFrameWritten: true,
                                             lastValidResponseAt: 14,
                                             heartbeatSummary: "心跳：空闲兼容（写空闲>3s / 读空闲>10s）")
        precondition(!runtime.displayConfirmed)
        precondition(runtime.homeLinkStatus.contains("首帧已发送") && runtime.homeLinkStatus.contains("待确认"))
        precondition(runtime.lastValidResponseAge(at: 16) == 2)
        let runtimeSummary = runtime.summary(at: 16)
        precondition(runtimeSummary.contains("TCP") && runtimeSummary.contains("首帧") &&
                     runtimeSummary.contains("2.0") && runtimeSummary.contains("未知") &&
                     runtimeSummary.contains("空闲兼容"))
        let noResponse = NiuOutputRuntimeStatus(connectedAt: 10, tcpConnected: true, firstFrameWritten: false,
                                               lastValidResponseAt: nil,
                                               heartbeatSummary: "心跳：总开关关闭（不发心跳）")
        precondition(noResponse.lastValidResponseAge(at: 20) == nil)
        precondition(noResponse.summary(at: 20).contains("尚未收到有效回复"))
        precondition(!noResponse.displayConfirmed && !noResponse.summary(at: 20).contains("屏幕已确认"))
        precondition(noResponse.homeLinkStatus.contains("等待首帧"))

        // Measured Wi-Fi snapshot: isolated by model + link mode, rejects corrupt/version/bounds.
        let wifi = NiuWifiSnapshot(width: 800, height: 260, frameRate: 15, quality: 2, bitrateLimit: 1,
                                   sourceFrameRate: 30, fragmentedWrite: true, fragmentDelayMs: 2,
                                   autoRefresh: 3000, refreshAfterMotion: true, keyframeInterval: 1,
                                   spsLevel: 31, format: 2, checksum: 1, strictStart: true,
                                   periodicHeartbeat: false, heartbeatInterval: 3, heartbeatTimeout: 15,
                                   responseLogging: true, idleHeartbeatCompat: true)
        guard let wifiData = NiuSnapshotCodec.encodeWifi(wifi, model: "fx.pro-2025", mode: "3") else {
            preconditionFailure("valid wifi snapshot must encode")
        }
        precondition((try? NiuSnapshotCodec.decodeWifi(wifiData, model: "fx.pro-2025", mode: "3")) == wifi)
        precondition((try? NiuSnapshotCodec.decodeWifi(wifiData, model: "nx.pro-2025.5", mode: "3")) == nil)
        precondition((try? NiuSnapshotCodec.decodeWifi(wifiData, model: "fx.pro-2025", mode: "2")) == nil)
        precondition((try? NiuSnapshotCodec.decodeWifi(Data("not-json".utf8), model: "fx.pro-2025", mode: "3")) == nil)
        if var object = try? JSONSerialization.jsonObject(with: wifiData) as? [String: Any] {
            object["v"] = 99
            let wrongVersion = try? JSONSerialization.data(withJSONObject: object)
            precondition((try? NiuSnapshotCodec.decodeWifi(wrongVersion ?? Data(), model: "fx.pro-2025", mode: "3")) == nil)
            object["v"] = 1
            object["width"] = 9999
            let badWidth = try? JSONSerialization.data(withJSONObject: object)
            precondition((try? NiuSnapshotCodec.decodeWifi(badWidth ?? Data(), model: "fx.pro-2025", mode: "3")) == nil)
            object["width"] = 800
            object["idleHeartbeatCompat"] = "bad"
            let badCompat = try? JSONSerialization.data(withJSONObject: object)
            precondition((try? NiuSnapshotCodec.decodeWifi(badCompat ?? Data(), model: "fx.pro-2025", mode: "3")) == nil)
            object.removeValue(forKey: "idleHeartbeatCompat")
            let oldSnapshotData = try? JSONSerialization.data(withJSONObject: object)
            var legacyExpected = wifi
            legacyExpected.idleHeartbeatCompat = false
            precondition((try? NiuSnapshotCodec.decodeWifi(oldSnapshotData ?? Data(),
                                                          model: "fx.pro-2025", mode: "3")) == legacyExpected,
                         "old snapshots without idleHeartbeatCompat decode as off")
            object["idleHeartbeatCompat"] = wifi.idleHeartbeatCompat
            object["p2pCompatibility"] = "bad"
            let badCompatMode = try? JSONSerialization.data(withJSONObject: object)
            precondition((try? NiuSnapshotCodec.decodeWifi(badCompatMode ?? Data(),
                                                           model: "fx.pro-2025", mode: "3")) == nil)
            object.removeValue(forKey: "p2pCompatibility")
            let oldCompatSnapshot = try? JSONSerialization.data(withJSONObject: object)
            var compatExpected = wifi
            compatExpected.p2pCompatibility = nil
            precondition((try? NiuSnapshotCodec.decodeWifi(oldCompatSnapshot ?? Data(),
                                                          model: "fx.pro-2025", mode: "3")) == compatExpected,
                         "old snapshots without p2pCompatibility do not override the current scope")
            object["p2pCompatibility"] = true
            let explicitCompatSnapshot = try? JSONSerialization.data(withJSONObject: object)
            compatExpected.p2pCompatibility = true
            precondition((try? NiuSnapshotCodec.decodeWifi(explicitCompatSnapshot ?? Data(),
                                                          model: "fx.pro-2025", mode: "3")) == compatExpected)
        } else { preconditionFailure("snapshot must be JSON object") }
        // U3 Pro 480×192 compatibility snapshot preserves the new field and model/mode scope.
        let u3Snap = NiuWifiSnapshot(width: 480, height: 192, frameRate: 60, quality: 4, bitrateLimit: 6,
                                     sourceFrameRate: 60, fragmentedWrite: true, fragmentDelayMs: 1,
                                     autoRefresh: 3000, refreshAfterMotion: true, keyframeInterval: 2,
                                     spsLevel: 0, format: 0, checksum: 0, strictStart: false,
                                     periodicHeartbeat: false, heartbeatInterval: 3, heartbeatTimeout: 0,
                                     responseLogging: false, idleHeartbeatCompat: false,
                                     p2pCompatibility: true)
        guard let u3Data = NiuSnapshotCodec.encodeWifi(u3Snap, model: "u3.pro-2026.4.3", mode: "0") else {
            preconditionFailure("U3 compatibility snapshot must encode")
        }
        precondition((try? NiuSnapshotCodec.decodeWifi(u3Data, model: "u3.pro-2026.4.3", mode: "0")) == u3Snap)
        precondition((try? NiuSnapshotCodec.decodeWifi(u3Data, model: "nx.pro-2025.5", mode: "0")) == nil)
        precondition((try? NiuSnapshotCodec.decodeWifi(u3Data, model: "u3.pro-2026.4.3", mode: "1")) == nil)
        // 关键帧 1/2/3/5 秒贯通快照编解码；非法值拒绝；U3 Pro 568×320 仍保留车型身份快照范围。
        for keyframe in [1, 2, 3, 5] {
            var snap = u3Snap
            snap.keyframeInterval = keyframe
            guard let data = NiuSnapshotCodec.encodeWifi(snap, model: "u3.pro-2026.4.3", mode: "0") else {
                preconditionFailure("keyframe \(keyframe) snapshot must encode")
            }
            precondition((try? NiuSnapshotCodec.decodeWifi(data, model: "u3.pro-2026.4.3", mode: "0")) == snap)
        }
        var badKeyframeSnap = u3Snap
        badKeyframeSnap.keyframeInterval = 4
        precondition(NiuSnapshotCodec.encodeWifi(badKeyframeSnap, model: "u3.pro-2026.4.3", mode: "0") == nil)
        var u3WideSnap = u3Snap
        u3WideSnap.width = 568
        u3WideSnap.height = 320
        guard let u3WideData = NiuSnapshotCodec.encodeWifi(u3WideSnap, model: "u3.pro-2026.4.3", mode: "0") else {
            preconditionFailure("U3 Pro 568×320 snapshot must encode")
        }
        precondition((try? NiuSnapshotCodec.decodeWifi(u3WideData, model: "u3.pro-2026.4.3", mode: "0")) == u3WideSnap)
        precondition((try? NiuSnapshotCodec.decodeWifi(u3WideData, model: "nx.pro-2025.5", mode: "0")) == nil)
        NiuSnapshotCodec.saveWifi(wifiData, model: "fx.pro-2025", mode: "3", defaults: defaults)
        precondition((try? NiuSnapshotCodec.loadWifi(model: "fx.pro-2025", mode: "3", defaults: defaults)) == wifi)
        precondition((try? NiuSnapshotCodec.loadWifi(model: "nx.pro-2025.5", mode: "3", defaults: defaults)) == nil)
        NiuSnapshotCodec.clearWifi(model: "fx.pro-2025", mode: "3", defaults: defaults)
        // Device scope: same model/mode but another device must never see or
        // decode the snapshot; legacy unscoped decoding still works when no
        // device scope is requested.
        precondition(NiuSnapshotCodec.deviceScopeHash(nil) == nil &&
                     NiuSnapshotCodec.deviceScopeHash("  ") == nil)
        let wifiScopeA = NiuSnapshotCodec.deviceScopeHash("device-A")!
        let wifiScopeB = NiuSnapshotCodec.deviceScopeHash("device-B")!
        precondition(wifiScopeA != wifiScopeB &&
                     NiuSnapshotCodec.wifiKey(model: "fx.pro-2025", mode: "3", deviceScope: "device-A") !=
                     NiuSnapshotCodec.wifiKey(model: "fx.pro-2025", mode: "3", deviceScope: "device-B"))
        guard let scopedWifiData = NiuSnapshotCodec.encodeWifi(wifi, model: "fx.pro-2025", mode: "3",
                                                               deviceScope: "device-A") else {
            preconditionFailure("device-scoped wifi snapshot must encode")
        }
        precondition((try? NiuSnapshotCodec.decodeWifi(scopedWifiData, model: "fx.pro-2025", mode: "3",
                                                       deviceScope: "device-A")) == wifi)
        precondition((try? NiuSnapshotCodec.decodeWifi(scopedWifiData, model: "fx.pro-2025", mode: "3",
                                                       deviceScope: "device-B")) == nil)
        precondition((try? NiuSnapshotCodec.decodeWifi(scopedWifiData, model: "fx.pro-2025", mode: "3")) == nil,
                     "a device-scoped blob must not decode without device identity")
        if var object = try? JSONSerialization.jsonObject(with: scopedWifiData) as? [String: Any] {
            precondition((object["deviceScope"] as? String) == wifiScopeA,
                         "raw device identity must not appear in snapshot payload")
            object.removeValue(forKey: "deviceScope")
            let legacy = try? JSONSerialization.data(withJSONObject: object)
            precondition((try? NiuSnapshotCodec.decodeWifi(legacy ?? Data(), model: "fx.pro-2025",
                                                           mode: "3", deviceScope: "device-A")) == nil,
                         "old unscoped snapshot cannot cross into a device-scoped restore")
        } else { preconditionFailure("scoped wifi snapshot must be JSON object") }
        NiuSnapshotCodec.saveWifi(scopedWifiData, model: "fx.pro-2025", mode: "3",
                                  deviceScope: "device-A", defaults: defaults)
        precondition((try? NiuSnapshotCodec.loadWifi(model: "fx.pro-2025", mode: "3",
                                                     deviceScope: "device-A", defaults: defaults)) == wifi)
        precondition((try? NiuSnapshotCodec.loadWifi(model: "fx.pro-2025", mode: "3",
                                                     deviceScope: "device-B", defaults: defaults)) == nil)
        precondition((try? NiuSnapshotCodec.loadWifi(model: "fx.pro-2025", mode: "3",
                                                     defaults: defaults)) == nil)
        NiuSnapshotCodec.clearWifi(model: "fx.pro-2025", mode: "3", deviceScope: "device-B", defaults: defaults)
        precondition((try? NiuSnapshotCodec.loadWifi(model: "fx.pro-2025", mode: "3",
                                                     deviceScope: "device-A", defaults: defaults)) == wifi)
        NiuSnapshotCodec.clearWifi(model: "fx.pro-2025", mode: "3", deviceScope: "device-A", defaults: defaults)
        precondition((try? NiuSnapshotCodec.loadWifi(model: "fx.pro-2025", mode: "3",
                                                     deviceScope: "device-A", defaults: defaults)) == nil)
        NiuSnapshotCodec.clearWifi(model: "fx.pro-2025", mode: "3", defaults: defaults)
        precondition((try? NiuSnapshotCodec.loadWifi(model: "fx.pro-2025", mode: "3", defaults: defaults)) == nil)

        // Measured BLE snapshot: per model, rejects invalid fields and cross-model decode.
        let ble = NiuBleSnapshot(fields: ["width": 345, "height": 255, "limit": 9216, "first": 40,
                                          "next": 30, "interval": 300, "payload": 501, "group": 30],
                                 adaptive: true, adaptiveTransfer: true, hdNavigation: false, autoReconnect: false, skipSame: true, stretchVideo: false, aspectX: 105, aspectY: 95)
        guard let bleData = NiuSnapshotCodec.encodeBle(ble, model: "wind") else {
            preconditionFailure("valid ble snapshot must encode")
        }
        precondition((try? NiuSnapshotCodec.decodeBle(bleData, model: "wind")) == ble)
        if var legacy = try? JSONSerialization.jsonObject(with: bleData) as? [String: Any] {
            legacy.removeValue(forKey: "hdNavigation")
            legacy.removeValue(forKey: "stretchVideo")
            for key in ["aspectEnabled", "aspectX", "aspectY"] { legacy.removeValue(forKey: key) }
            let oldData = try! JSONSerialization.data(withJSONObject: legacy)
            let previous = try? NiuSnapshotCodec.decodeBle(oldData, model: "wind")
            precondition(previous?.hdNavigation == true)
            precondition(previous?.stretchVideo == true && previous?.aspectEnabled == true)
            precondition(previous?.aspectX == 100 && previous?.aspectY == 100)
        }
        precondition((try? NiuSnapshotCodec.decodeBle(bleData, model: "play")) == nil)
        let badBle = NiuBleSnapshot(fields: ["width": 1], adaptive: false, adaptiveTransfer: false,
                                    autoReconnect: false, skipSame: false)
        precondition(NiuSnapshotCodec.encodeBle(badBle, model: "wind") == nil)
        // A snapshot missing one valid field must be rejected (no partial restore).
        if var object = try? JSONSerialization.jsonObject(with: bleData) as? [String: Any],
           var fields = object["fields"] as? [String: Any] {
            _ = fields.removeValue(forKey: "group")
            object["fields"] = fields
            let partial = try? JSONSerialization.data(withJSONObject: object)
            precondition((try? NiuSnapshotCodec.decodeBle(partial ?? Data(), model: "wind")) == nil,
                         "BLE snapshot with a missing valid field must be rejected")
        } else { preconditionFailure("ble snapshot must be JSON object") }
        NiuSnapshotCodec.saveBle(bleData, model: "wind", defaults: defaults)
        precondition((try? NiuSnapshotCodec.loadBle(model: "wind", defaults: defaults)) == ble)
        guard let scopedBleData = NiuSnapshotCodec.encodeBle(ble, model: "wind", deviceScope: "device-A") else {
            preconditionFailure("device-scoped BLE snapshot must encode")
        }
        precondition((try? NiuSnapshotCodec.decodeBle(scopedBleData, model: "wind",
                                                       deviceScope: "device-A")) == ble)
        precondition((try? NiuSnapshotCodec.decodeBle(scopedBleData, model: "wind",
                                                       deviceScope: "device-B")) == nil)
        precondition((try? NiuSnapshotCodec.decodeBle(scopedBleData, model: "play",
                                                       deviceScope: "device-A")) == nil)
        precondition((try? NiuSnapshotCodec.decodeBle(scopedBleData, model: "wind")) == nil,
                     "a device-scoped BLE blob must not decode without device identity")
        NiuSnapshotCodec.saveBle(scopedBleData, model: "wind", deviceScope: "device-A", defaults: defaults)
        precondition((try? NiuSnapshotCodec.loadBle(model: "wind", deviceScope: "device-A",
                                                    defaults: defaults)) == ble)
        precondition((try? NiuSnapshotCodec.loadBle(model: "wind", deviceScope: "device-B",
                                                    defaults: defaults)) == nil)
        NiuSnapshotCodec.clearBle(model: "wind", deviceScope: "device-B", defaults: defaults)
        precondition((try? NiuSnapshotCodec.loadBle(model: "wind", deviceScope: "device-A",
                                                    defaults: defaults)) == ble)
        NiuSnapshotCodec.clearBle(model: "wind", deviceScope: "device-A", defaults: defaults)
        precondition((try? NiuSnapshotCodec.loadBle(model: "wind", deviceScope: "device-A",
                                                    defaults: defaults)) == nil)
        NiuSnapshotCodec.clearBle(model: "wind", defaults: defaults)
        precondition((try? NiuSnapshotCodec.loadBle(model: "wind", defaults: defaults)) == nil)
    }

    /// Current-device evidence labels and redacted session-scoped Wi-Fi diagnostics.
    private static func niuCapabilityAndSetupDiagnostics() {
        let declared = ["dashboard_ble": true, "wifi_navigation": true,
                        "sup_conf_network": true, "bluetooth_pic_navigation": true]
        let accountOnly = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: declared, credentialProtocolVersion: 20, hasCredential: true,
            mode: .instrumentWiFi, sessionProtocolVersion: 21, sessionAuthorized: false,
            sessionBoundToSameDevice: false, sessionProvidesBluetoothNavigation: true,
            projectionSessionActive: false, imageChannelReady: true)
        precondition(accountOnly.authorization == CWL("授权：账户已选车辆，会话未验证"))
        precondition(accountOnly.protocolVersion == CWL("协议：账户声明 v20（会话未验证）"))
        precondition(accountOnly.provisioning == CWL("配网：账户声明（待会话验证）"))
        precondition(accountOnly.image == CWL("蓝牙图片：账户声明支持（待会话验证）"))

        // An authorized session that belongs to another candidate never leaks its
        // verified protocol, provisioning or image capability onto this row.
        let otherCandidate = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: declared, credentialProtocolVersion: 20, hasCredential: true,
            mode: .instrumentWiFi, sessionProtocolVersion: 21, sessionAuthorized: true,
            sessionBoundToSameDevice: false, sessionProvidesBluetoothNavigation: true,
            projectionSessionActive: false, imageChannelReady: true)
        precondition(otherCandidate.authorization == CWL("授权：当前设备未验证"))
        precondition(otherCandidate.protocolVersion == CWL("协议：账户声明 v20（会话未验证）"))
        precondition(otherCandidate.image == CWL("蓝牙图片：账户声明支持（待会话验证）"))
        precondition(!otherCandidate.tags.contains("会话已验证"))

        let verified = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: declared, credentialProtocolVersion: 21, hasCredential: true,
            mode: .phoneHotspot, sessionProtocolVersion: 21, sessionAuthorized: true,
            sessionBoundToSameDevice: true, sessionProvidesBluetoothNavigation: true,
            projectionSessionActive: true, imageChannelReady: true)
        precondition(verified.authorization == CWL("授权：会话已验证"))
        precondition(verified.protocolVersion == CWL("协议：会话已验证 v21"))
        precondition(verified.provisioning == CWL("配网：会话已验证支持此方式"))
        precondition(verified.image == CWL("蓝牙图片：会话已验证通道就绪"))

        // Hotspot projection status alone is required for verified provisioning;
        // without the live hotspot session only the account declaration is shown.
        let noHotspot = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: declared, credentialProtocolVersion: 21, hasCredential: true,
            mode: .phoneHotspot, sessionProtocolVersion: 21, sessionAuthorized: true,
            sessionBoundToSameDevice: true, sessionProvidesBluetoothNavigation: true,
            projectionSessionActive: false, imageChannelReady: true)
        precondition(noHotspot.authorization == CWL("授权：会话已验证"))
        precondition(noHotspot.provisioning == CWL("配网：账户声明（待会话验证）"))
        precondition(noHotspot.image == CWL("蓝牙图片：会话已验证通道就绪"))

        // Missing selected mode must not erase already verified authorization,
        // protocol or image facts.
        let noMode = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: declared, credentialProtocolVersion: 21, hasCredential: true,
            mode: nil, sessionProtocolVersion: 21, sessionAuthorized: true,
            sessionBoundToSameDevice: true, sessionProvidesBluetoothNavigation: true,
            projectionSessionActive: true, imageChannelReady: true)
        precondition(noMode.authorization == CWL("授权：会话已验证"))
        precondition(noMode.protocolVersion == CWL("协议：会话已验证 v21"))
        precondition(noMode.provisioning == CWL("配网：账户声明（待会话验证）"))
        precondition(noMode.image == CWL("蓝牙图片：会话已验证通道就绪"))

        let mismatch = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: declared, credentialProtocolVersion: 20, hasCredential: true,
            mode: .phoneHotspot, sessionProtocolVersion: 21, sessionAuthorized: true,
            sessionBoundToSameDevice: true, sessionProvidesBluetoothNavigation: true,
            projectionSessionActive: true, imageChannelReady: false)
        precondition(mismatch.protocolVersion.contains("不一致"))
        // 已授权且绑定同一车辆时，手机热点允许账户 v20 使用会话 v21，仍显示版本差异。
        precondition(mismatch.provisioning == CWL("配网：会话已验证支持此方式"))
        precondition(mismatch.image == CWL("蓝牙图片：会话已声明，通道未就绪"))
        let reverseMismatch = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: declared, credentialProtocolVersion: 21, hasCredential: true,
            mode: .phoneHotspot, sessionProtocolVersion: 20, sessionAuthorized: true,
            sessionBoundToSameDevice: true, sessionProvidesBluetoothNavigation: true,
            projectionSessionActive: true, imageChannelReady: false)
        precondition(reverseMismatch.provisioning == CWL("配网：会话验证不支持此方式"))

        let noImage = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: declared, credentialProtocolVersion: 20, hasCredential: true,
            mode: .phoneHotspot, sessionProtocolVersion: 20, sessionAuthorized: true,
            sessionBoundToSameDevice: true, sessionProvidesBluetoothNavigation: false,
            projectionSessionActive: true, imageChannelReady: false)
        precondition(noImage.image == CWL("蓝牙图片：会话未声明此能力"))
        // Verified phone-hotspot evidence permits missing flags for every NIU
        // preset (including presets without a bound model identity) only on the
        // current bound verified session and 20/21 protocol.
        let allTicketModels: [NiuModelIdentity?] = [.fxPro2025, .nxPro2025, .nxWindPro2026,
            .nxHyper2026, .nxtMaster2025, .fxtUltra2025, .u3Pro2026, nil]
        for model in allTicketModels {
            let missingFlags = NiuCurrentDeviceCapabilityPolicy.diagnose(
                flags: [:], credentialProtocolVersion: 21, hasCredential: true,
                mode: .phoneHotspot, sessionProtocolVersion: 21, sessionAuthorized: true,
                sessionBoundToSameDevice: true, sessionProvidesBluetoothNavigation: true,
                projectionSessionActive: true, imageChannelReady: true,
                verifiedFXProTicket: true, model: model)
            precondition(missingFlags.provisioning == CWL("配网：会话已验证支持此方式"))
        }
        let fxNoTicket = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: [:], credentialProtocolVersion: 21, hasCredential: true,
            mode: .phoneHotspot, sessionProtocolVersion: 21, sessionAuthorized: true,
            sessionBoundToSameDevice: true, sessionProvidesBluetoothNavigation: true,
            projectionSessionActive: true, imageChannelReady: true,
            verifiedFXProTicket: false, model: .fxPro2025)
        precondition(fxNoTicket.provisioning == CWL("配网：会话验证不支持此方式"))
        let nonFXMissingFlags = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: [:], credentialProtocolVersion: 21, hasCredential: true,
            mode: .phoneHotspot, sessionProtocolVersion: 21, sessionAuthorized: true,
            sessionBoundToSameDevice: true, sessionProvidesBluetoothNavigation: true,
            projectionSessionActive: true, imageChannelReady: true,
            verifiedFXProTicket: true, model: .nxPro2025)
        precondition(nonFXMissingFlags.provisioning == CWL("配网：会话已验证支持此方式"))
        let fxExplicitWifiFalse = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: ["wifi_navigation": false], credentialProtocolVersion: 21, hasCredential: true,
            mode: .phoneHotspot, sessionProtocolVersion: 21, sessionAuthorized: true,
            sessionBoundToSameDevice: true, sessionProvidesBluetoothNavigation: true,
            projectionSessionActive: true, imageChannelReady: true,
            verifiedFXProTicket: true, model: .fxPro2025)
        precondition(fxExplicitWifiFalse.provisioning == CWL("配网：会话验证不支持此方式"))
        let fxUnboundSession = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: [:], credentialProtocolVersion: 21, hasCredential: true,
            mode: .phoneHotspot, sessionProtocolVersion: 21, sessionAuthorized: true,
            sessionBoundToSameDevice: false, sessionProvidesBluetoothNavigation: true,
            projectionSessionActive: true, imageChannelReady: true,
            verifiedFXProTicket: true, model: .fxPro2025)
        precondition(fxUnboundSession.provisioning == CWL("配网：未知"))
        precondition(!fxUnboundSession.tags.contains("会话已验证支持此方式"))
        let manualSupConfFalse = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: ["wifi_navigation": true, "sup_conf_network": false],
            credentialProtocolVersion: 20, hasCredential: true,
            mode: .phoneHotspot, sessionProtocolVersion: 21, sessionAuthorized: true,
            sessionBoundToSameDevice: true, sessionProvidesBluetoothNavigation: true,
            projectionSessionActive: true, imageChannelReady: true)
        precondition(manualSupConfFalse.provisioning == CWL("配网：会话已验证支持此方式"))
        let unknown = NiuCurrentDeviceCapabilityPolicy.diagnose(
            flags: [:], credentialProtocolVersion: nil, hasCredential: false,
            mode: nil, sessionProtocolVersion: nil, sessionAuthorized: false,
            sessionBoundToSameDevice: false, sessionProvidesBluetoothNavigation: nil,
            projectionSessionActive: false, imageChannelReady: nil)
        precondition(unknown.authorization == CWL("授权：未知"))
        precondition(unknown.protocolVersion == CWL("协议：未知"))
        precondition(unknown.provisioning == CWL("配网：未知"))
        precondition(unknown.image == CWL("蓝牙图片：未知"))

        var setup = NiuWiFiSetupDiagnostic(mode: .phoneHotspot, startedAt: 1.0)
        setup.begin(.bluetoothPreparation, at: 1.1)
        setup.complete(.bluetoothPreparation, at: 1.2)
        setup.begin(.authorization, at: 1.2)
        setup.complete(.authorization, at: 1.3)
        setup.begin(.configurationSubmission, at: 1.3)
        setup.complete(.configurationSubmission, at: 1.4)
        setup.begin(.networkJoin, at: 1.4)
        setup.complete(.networkJoin, at: 1.5)
        setup.begin(.address, at: 1.5)
        setup.complete(.address, at: 1.6)
        setup.begin(.tcp, at: 1.6)
        setup.complete(.tcp, at: 1.7)
        setup.begin(.firstFrame, at: 1.7)
        setup.noteFirstFrameWritten(at: 1.9)
        let line = setup.summary(at: 2.0)
        precondition(line.contains("Wi-Fi诊断（外部 Wi-Fi）"))
        precondition(line.contains("蓝牙准备 完成 100ms"))
        precondition(line.contains("授权 完成 100ms"))
        precondition(line.contains("配置提交 完成 100ms"))
        precondition(line.contains("TCP 完成 100ms"))
        precondition(line.contains("首帧 待确认（手机已写入首帧，实车画面待确认） 200ms"))
        precondition(line.contains("总耗时 900ms"))
        precondition(line.contains("实车画面待确认"))
        precondition(!line.contains("失败位置"))

        var skipped = NiuWiFiSetupDiagnostic(mode: .joinedNetwork, startedAt: 10)
        skipped.skip(.bluetoothPreparation)
        skipped.skip(.authorization)
        skipped.skip(.configurationSubmission)
        skipped.begin(.configurationReuse, at: 10.1)
        skipped.complete(.configurationReuse, at: 10.3)
        skipped.begin(.networkJoin, at: 10.3)
        skipped.complete(.networkJoin, at: 10.5)
        let reused = skipped.summary(at: 11)
        precondition(!reused.contains("蓝牙准备") && !reused.contains("配置提交"))
        precondition(reused.contains("配置复用 完成 200ms"))
        precondition(reused.contains("入网 完成 200ms"))

        var dashboardJoin = NiuWiFiSetupDiagnostic(mode: .instrumentWiFi, startedAt: 15)
        dashboardJoin.awaitingLocalAddress(at: 15.1)
        precondition(dashboardJoin.summary(at: 15.2).contains("等待本机地址"))
        dashboardJoin.complete(.networkJoin, at: 15.5)
        dashboardJoin.complete(.address, at: 15.5)
        dashboardJoin.pending(.firstFrame, detail: "等待启动投屏", at: 15.5)
        let verifiedDashboardJoin = dashboardJoin
        dashboardJoin.awaitingLocalAddress(at: 15.6)
        precondition(dashboardJoin == verifiedDashboardJoin, "CarPlay continuation must not reopen a completed join")

        var failed = NiuWiFiSetupDiagnostic(mode: .instrumentWiFi, startedAt: 20)
        failed.begin(.authorization, at: 20.1)
        failed.fail(.authorization, detail: "回执未确认", at: 20.3)
        let failedLine = failed.summary(at: 21)
        precondition(failedLine.contains("失败位置：授权"))
        precondition(failedLine.contains("授权 失败（回执未确认） 200ms"))
        failed.complete(.tcp, at: 22)
        precondition(failed.summary(at: 23) == failedLine,
                     "finished diagnostic ignores later stale callbacks")

        var cancelled = NiuWiFiSetupDiagnostic(mode: .joinedNetwork, startedAt: 30)
        cancelled.begin(.networkJoin, at: 30.1)
        cancelled.cancel(at: 30.4, stage: .networkJoin, detail: "会话变化")
        let cancelledLine = cancelled.summary(at: 31)
        precondition(cancelledLine.contains("已取消"))
        precondition(cancelledLine.contains("取消位置：入网"))
        precondition(cancelledLine.contains("入网 取消（会话变化） 300ms"))
        cancelled.complete(.tcp, at: 32)
        precondition(cancelled.summary(at: 33) == cancelledLine)

        var first = NiuWiFiSetupDiagnostic(mode: .phoneHotspot, startedAt: 40)
        first.begin(.bluetoothPreparation, at: 40.1)
        first.fail(.bluetoothPreparation, detail: "蓝牙准备未完成", at: 40.2)
        var second = NiuWiFiSetupDiagnostic(mode: .phoneHotspot, startedAt: 41)
        second.begin(.networkJoin, at: 41.1)
        precondition(first.token != second.token && !second.isFinished)
        precondition(!second.summary(at: 42).contains("蓝牙准备"),
                     "a new diagnostic session never inherits the old session stages")
    }

    private static func fxProDiscoveryTicketAndCapability() {
        func descriptor(_ service: String, _ uuid: String,
                        _ properties: NiuBLECharacteristicProperties) -> NiuFXProCharacteristicDescriptor {
            NiuFXProCharacteristicDescriptor(serviceUUID: service, uuid: uuid, properties: properties)
        }
        let notify20 = NiuFXProAllServiceResolver.notifyUUID(for: 20)!
        let transmit20 = NiuFXProAllServiceResolver.transmitUUID(for: 20)!
        let notify21 = NiuFXProAllServiceResolver.notifyUUID(for: 21)!
        let transmit21 = NiuFXProAllServiceResolver.transmitUUID(for: 21)!
        let ticketUUID = NiuFXProAllServiceResolver.ticketUUID
        let notifyProps = NiuBLECharacteristicProperties.notify
        let indicateProps = NiuBLECharacteristicProperties.indicate
        let txProps = NiuBLECharacteristicProperties.write
        let readProps = NiuBLECharacteristicProperties.read
        let wwProps = NiuBLECharacteristicProperties.writeWithoutResponse
        let bothWrite = txProps.union(wwProps)
        let unrelatedNotify = "8ec94e31-f315-4f60-9fb8-838830daea50"

        func discoveryFailure(_ result: Result<NiuFXProAllServiceResolution, NiuFXProDiscoveryFailure>)
            -> NiuFXProDiscoveryFailure? {
            if case .failure(let failure) = result { return failure }
            return nil
        }

        // FX Pro log regression: v20 account metadata, v21 GATT, one readable ticket.
        let proV21Pair = [descriptor("pro", notify21, notifyProps), descriptor("pro", transmit21, txProps)]
        let ticketedPro = proV21Pair + [descriptor("pro", ticketUUID, readProps)]
        func proDiscovery(_ entries: [NiuFXProCharacteristicDescriptor], allow: Bool = true)
            -> Result<NiuFXProAllServiceResolution, NiuFXProDiscoveryFailure> {
            NiuFXProAllServiceResolver.resolve(characteristics: entries, credentialProtocolVersion: 20,
                                               allowHotspotV21: allow)
        }
        guard case .success(let upgraded) = proDiscovery(ticketedPro) else {
            preconditionFailure("ticketed Pro must reach the ticket verification step")
        }
        precondition(upgraded.protocolVersion == 21 && upgraded.roles.notifyUUID == notify21)
        precondition(discoveryFailure(proDiscovery(ticketedPro, allow: false)) == .protocolMismatch(otherProtocolVersion: 21))
        for entries in [proV21Pair, ticketedPro + [descriptor("pro", notify20, notifyProps)],
                        proV21Pair + [descriptor("pro", transmit20, txProps)]] {
            guard case .success(let match) = proDiscovery(entries) else {
                preconditionFailure("complete v21 pair should use normal vehicle authorization")
            }
            precondition(match.protocolVersion == 21)
        }
        let summary = NiuFXProAllServiceResolver.diagnostic(proV21Pair, credential: 20)
        precondition(summary.contains("v21 通知 1/1 写入 1/1") && summary.contains("票据 0/0"))
        precondition(!summary.contains(notify21))
        precondition(discoveryFailure(proDiscovery(ticketedPro + [descriptor("extra", notify21, notifyProps)])) == .ambiguousNotify(2))
        precondition(discoveryFailure(proDiscovery([descriptor("pro", notify21, notifyProps)])) == .missingTransmit)
        precondition(discoveryFailure(proDiscovery([descriptor("pro", notify21, readProps),
                                                     descriptor("pro", transmit21, txProps)])) == .notifyPropertyMissing)
        precondition(discoveryFailure(proDiscovery(proV21Pair + [descriptor("pro", ticketUUID, txProps)])) == .ticketReadUnsupported)
        guard case .success(let preferredHotspotV21) = proDiscovery(ticketedPro + [
            descriptor("pro", notify20, notifyProps), descriptor("pro", transmit20, txProps)
        ]) else { preconditionFailure("phone hotspot requires v21") }
        precondition(preferredHotspotV21.protocolVersion == 21)
        precondition(discoveryFailure(proDiscovery([
            descriptor("pro", notify20, notifyProps), descriptor("pro", transmit20, txProps)
        ])) == .protocolMismatch(otherProtocolVersion: 20))

        // Alternate/separate services, with unrelated services first, still resolve.
        let alternate = NiuFXProAllServiceResolver.resolve(characteristics: [
            descriptor("svc-unrelated", unrelatedNotify, notifyProps),
            descriptor("svc-other", "00001812-0000-1000-8000-00805f9b34fb", readProps),
            descriptor("svc-notify", notify20.uppercased(), notifyProps),
            descriptor("svc-tx", transmit20, bothWrite),
            descriptor("svc-ticket", ticketUUID.uppercased(), readProps)
        ], credentialProtocolVersion: 20)
        guard case .success(let alternateResolved) = alternate else {
            preconditionFailure("alternate service discovery must resolve")
        }
        precondition(alternateResolved.protocolVersion == 20)
        precondition(alternateResolved.roles.notifyUUID == notify20)
        precondition(alternateResolved.roles.transmitUUID == transmit20)
        precondition(alternateResolved.roles.isSubscribable)
        precondition(alternateResolved.roles.isAcknowledgedWriteAvailable)
        precondition(alternateResolved.roles.transmitSupportsWrite)
        precondition(alternateResolved.roles.transmitSupportsWriteWithoutResponse)
        precondition(alternateResolved.notifyServiceUUID == "svc-notify")
        precondition(alternateResolved.transmitServiceUUID == "svc-tx")
        precondition(alternateResolved.ticket == .present(serviceUUID: "svc-ticket"))

        // Pure write-mode selection: acknowledged first, without-response only
        // for the scoped FX fallback, and fail-closed for all other contexts.
        precondition(NiuBLECharacteristicWriteModeSelector.select(
            supportsWrite: true, supportsWriteWithoutResponse: false,
            allowsWithoutResponseFallback: true) == .withResponse)
        precondition(NiuBLECharacteristicWriteModeSelector.select(
            supportsWrite: true, supportsWriteWithoutResponse: true,
            allowsWithoutResponseFallback: true) == .withResponse)
        precondition(NiuBLECharacteristicWriteModeSelector.select(
            supportsWrite: false, supportsWriteWithoutResponse: true,
            allowsWithoutResponseFallback: true) == .withoutResponse)
        precondition(NiuBLECharacteristicWriteModeSelector.select(
            supportsWrite: false, supportsWriteWithoutResponse: false,
            allowsWithoutResponseFallback: true) == nil)
        precondition(NiuBLECharacteristicWriteModeSelector.select(
            supportsWrite: true, supportsWriteWithoutResponse: false,
            allowsWithoutResponseFallback: false) == .withResponse)
        precondition(NiuBLECharacteristicWriteModeSelector.select(
            supportsWrite: true, supportsWriteWithoutResponse: true,
            allowsWithoutResponseFallback: false) == .withResponse)
        precondition(NiuBLECharacteristicWriteModeSelector.select(
            supportsWrite: false, supportsWriteWithoutResponse: true,
            allowsWithoutResponseFallback: false) == nil)
        precondition(NiuBLECharacteristicWriteModeSelector.select(
            supportsWrite: false, supportsWriteWithoutResponse: false,
            allowsWithoutResponseFallback: false) == nil)

        // Prefer the coherent pair matching the credential protocol even when
        // a different-protocol pair appears first in discovery order.
        let preferred = NiuFXProAllServiceResolver.resolve(characteristics: [
            descriptor("svc-old-notify", notify20, notifyProps),
            descriptor("svc-old-tx", transmit20, txProps),
            descriptor("svc-new-notify", notify21, notifyProps),
            descriptor("svc-new-tx", transmit21, txProps)
        ], credentialProtocolVersion: 21)
        guard case .success(let preferredResolved) = preferred else {
            preconditionFailure("credential protocol pair must be preferred")
        }
        precondition(preferredResolved.protocolVersion == 21)
        precondition(preferredResolved.roles.notifyUUID == notify21)
        precondition(preferredResolved.roles.transmitUUID == transmit21)
        precondition(preferredResolved.roles.transmitSupportsWrite)
        precondition(!preferredResolved.roles.transmitSupportsWriteWithoutResponse)
        precondition(preferredResolved.ticket == .absent)

        let indicateResolved = NiuFXProAllServiceResolver.resolve(characteristics: [
            descriptor("svc-notify", notify21, indicateProps),
            descriptor("svc-tx", transmit21, txProps)
        ], credentialProtocolVersion: 21)
        guard case .success(let indicatePair) = indicateResolved else {
            preconditionFailure("indicate-only notify role must resolve")
        }
        precondition(indicatePair.roles.notifyUUID == notify21)
        precondition(indicatePair.roles.transmitUUID == transmit21)
        precondition(indicatePair.roles.isAcknowledgedWriteAvailable)

        let only20 = [
            descriptor("svc-notify", notify20, notifyProps),
            descriptor("svc-tx", transmit20, txProps)
        ]
        precondition(discoveryFailure(NiuFXProAllServiceResolver.resolve(
            characteristics: only20, credentialProtocolVersion: 21))
            == .protocolMismatch(otherProtocolVersion: 20))
        let only20WithoutResponse = [
            descriptor("svc-notify", notify20, notifyProps),
            descriptor("svc-tx", transmit20, wwProps)
        ]
        precondition(discoveryFailure(NiuFXProAllServiceResolver.resolve(
            characteristics: only20WithoutResponse, credentialProtocolVersion: 21))
            == .protocolMismatch(otherProtocolVersion: 20))
        precondition(discoveryFailure(NiuFXProAllServiceResolver.resolve(
            characteristics: [descriptor("svc", notify21, notifyProps)],
            credentialProtocolVersion: 21)) == .missingTransmit)
        precondition(discoveryFailure(NiuFXProAllServiceResolver.resolve(
            characteristics: [descriptor("svc", transmit21, txProps)],
            credentialProtocolVersion: 21)) == .missingNotify)
        precondition(discoveryFailure(NiuFXProAllServiceResolver.resolve(
            characteristics: [
                descriptor("svc-a", notify21, notifyProps),
                descriptor("svc-b", notify21, notifyProps),
                descriptor("svc-tx", transmit21, txProps)
            ], credentialProtocolVersion: 21)) == .ambiguousNotify(2))
        precondition(discoveryFailure(NiuFXProAllServiceResolver.resolve(
            characteristics: [
                descriptor("svc", notify21, notifyProps),
                descriptor("svc-a", transmit21, txProps),
                descriptor("svc-b", transmit21, txProps)
            ], credentialProtocolVersion: 21)) == .ambiguousTransmit(2))
        precondition(discoveryFailure(NiuFXProAllServiceResolver.resolve(
            characteristics: [
                descriptor("svc", notify21, readProps),
                descriptor("svc-tx", transmit21, txProps)
            ], credentialProtocolVersion: 21)) == .notifyPropertyMissing)
        precondition(discoveryFailure(NiuFXProAllServiceResolver.resolve(
            characteristics: [
                descriptor("svc", notify21, notifyProps),
                descriptor("svc-tx", transmit21, readProps)
            ], credentialProtocolVersion: 21)) == .transmitPropertyMissing)
        let withoutOnly = NiuFXProAllServiceResolver.resolve(
            characteristics: [
                descriptor("svc", notify21, notifyProps),
                descriptor("svc-tx", transmit21, wwProps)
            ], credentialProtocolVersion: 21)
        guard case .success(let withoutOnlyResolved) = withoutOnly else {
            preconditionFailure("FX resolver must allow write-without-response-only TX")
        }
        precondition(withoutOnlyResolved.roles.transmitSupportsWrite == false)
        precondition(withoutOnlyResolved.roles.transmitSupportsWriteWithoutResponse)
        precondition(!withoutOnlyResolved.roles.isAcknowledgedWriteAvailable)
        precondition(NiuBLECharacteristicWriteModeSelector.select(
            supportsWrite: withoutOnlyResolved.roles.transmitSupportsWrite,
            supportsWriteWithoutResponse: withoutOnlyResolved.roles.transmitSupportsWriteWithoutResponse,
            allowsWithoutResponseFallback: true) == .withoutResponse)
        precondition(discoveryFailure(NiuFXProAllServiceResolver.resolve(
            characteristics: [
                descriptor("svc", notify21, notifyProps),
                descriptor("svc-tx", transmit21, txProps),
                descriptor("svc-ticket", ticketUUID, notifyProps)
            ], credentialProtocolVersion: 21)) == .ticketReadUnsupported)
        precondition(discoveryFailure(NiuFXProAllServiceResolver.resolve(
            characteristics: [
                descriptor("svc", notify21, notifyProps),
                descriptor("svc-tx", transmit21, txProps),
                descriptor("svc-ticket-a", ticketUUID, readProps),
                descriptor("svc-ticket-b", ticketUUID, readProps)
            ], credentialProtocolVersion: 21)) == .ticketAmbiguous(2))
        precondition(discoveryFailure(NiuFXProAllServiceResolver.resolve(
            characteristics: [
                descriptor("svc", notify21, notifyProps),
                descriptor("svc-tx", transmit21, txProps)
            ], credentialProtocolVersion: 10)) == .credentialProtocolUnsupported)

        // Ticket parsing/verification: APK ASCII format requires only `did`
        // (12 hex); key=value pairs are optional, including empty values and
        // trailing `&`. Field-name/hex case variants and field order are safe.
        let activeMac = "a0:b1:c2:d3:e4:f5"
        precondition(NiuFXProTicketParser.verify(
            Data("did=a0b1c2d3e4f5".utf8),
            activeAccountCredentialMac: activeMac)
            == .verified(normalizedDID: "a0b1c2d3e4f5", versionPresent: false))
        precondition(NiuFXProTicketParser.verify(
            Data("DID=A0B1C2D3E4F5&SVER=1.2.3".utf8),
            activeAccountCredentialMac: activeMac)
            == .verified(normalizedDID: "a0b1c2d3e4f5", versionPresent: true))
        precondition(NiuFXProTicketParser.verify(
            Data("did=a0b1c2d3e4f5&key=opaque\r\n".utf8),
            activeAccountCredentialMac: "A0-B1-C2-D3-E4-F5")
            == .verified(normalizedDID: "a0b1c2d3e4f5", versionPresent: false))
        precondition(NiuFXProTicketParser.verify(
            Data("did=a0b1c2d3e4f5&key=&extra=ok&sver=&".utf8),
            activeAccountCredentialMac: activeMac)
            == .verified(normalizedDID: "a0b1c2d3e4f5", versionPresent: false))
        precondition(NiuFXProTicketParser.verify(
            Data("&did= a0b1c2d3e4f5&".utf8), activeAccountCredentialMac: activeMac)
            == .invalid(.invalidDID))
        precondition(NiuFXProTicketParser.verify(
            Data(), activeAccountCredentialMac: activeMac) == .invalid(.empty))
        precondition(NiuFXProTicketParser.verify(
            Data(String(repeating: "a", count: 257).utf8),
            activeAccountCredentialMac: activeMac) == .invalid(.tooLong))
        precondition(NiuFXProTicketParser.verify(
            Data([0x6b, 0x65, 0x79, 0x3d, 0x80]), activeAccountCredentialMac: activeMac)
            == .invalid(.nonASCII))
        precondition(NiuFXProTicketParser.verify(
            Data("key=opaque&did".utf8), activeAccountCredentialMac: activeMac)
            == .invalid(.malformed))
        precondition(NiuFXProTicketParser.verify(
            Data("key=opaque".utf8), activeAccountCredentialMac: activeMac)
            == .invalid(.missingDID))
        precondition(NiuFXProTicketParser.verify(
            Data("did=a0b1c2d3e4f5&did=a0b1c2d3e4f5".utf8),
            activeAccountCredentialMac: activeMac) == .invalid(.duplicateDID))
        precondition(NiuFXProTicketParser.verify(
            Data("key=opaque&did=a0b1c2d3e4f".utf8), activeAccountCredentialMac: activeMac)
            == .invalid(.invalidDID))
        precondition(NiuFXProTicketParser.verify(
            Data("key=opaque&did=zzzzzzzzzzzz".utf8), activeAccountCredentialMac: activeMac)
            == .invalid(.invalidDID))
        precondition(NiuFXProTicketParser.verify(
            Data("did=a0b1c2d3e4f5&did=112233445566".utf8),
            activeAccountCredentialMac: activeMac) == .invalid(.duplicateDID))
        precondition(NiuFXProTicketParser.verify(
            Data("key=opaque&did=112233445566".utf8),
            activeAccountCredentialMac: activeMac) == .invalid(.deviceMismatch))
        precondition(NiuFXProTicketParser.verify(
            Data("did=a0b1c2d3e4f5".utf8),
            activeAccountCredentialMac: nil) == .invalid(.credentialUnavailable))
        precondition(NiuFXProTicketParser.verify(
            Data("did=a0b1c2d3e4f5".utf8),
            activeAccountCredentialMac: "not-a-mac") == .invalid(.credentialUnavailable))
        precondition(NiuFXProTicketFailure.deviceMismatch.logLabel == "TicketDIDMismatch")
        precondition(!NiuFXProTicketFailure.deviceMismatch.guidance.contains("a0b1c2d3e4f5"))
        precondition(NiuFXProTicketFailure.missingTicket.logLabel == "TicketMissing")
        precondition(!NiuFXProTicketFailure.missingTicket.guidance.contains("a0b1c2d3e4f5"))

        // Stale/duplicate ticket callbacks and timeouts are contained by token,
        // connection epoch, notification epoch, gate and environment current.
        var tracker = NiuFXProTicketReadTracker()
        let gateID = UUID()
        let context = NiuFXProTicketReadContext(connectionEpoch: 1,
                                                notificationEpoch: 1,
                                                gateID: gateID)
        let token = tracker.begin(hasTicket: true, context: context)
        precondition(token != nil && tracker.phase == .awaitingRead)
        precondition(tracker.begin(hasTicket: true, context: context) == nil,
                     "duplicate ticket read must be rejected")
        precondition(!tracker.complete(token: token! + 99, context: context,
                                       environmentCurrent: true,
                                       verdict: .verified(normalizedDID: "a0b1c2d3e4f5",
                                                          versionPresent: true)))
        precondition(!tracker.complete(token: token!, context: context,
                                       environmentCurrent: false,
                                       verdict: .verified(normalizedDID: "a0b1c2d3e4f5",
                                                          versionPresent: true)))
        let changedNotification = NiuFXProTicketReadContext(connectionEpoch: 1,
                                                            notificationEpoch: 2,
                                                            gateID: gateID)
        precondition(!tracker.complete(token: token!, context: changedNotification,
                                       environmentCurrent: true,
                                       verdict: .verified(normalizedDID: "a0b1c2d3e4f5",
                                                          versionPresent: true)))
        precondition(tracker.phase == .awaitingRead)
        precondition(tracker.complete(token: token!, context: context,
                                      environmentCurrent: true,
                                      verdict: .verified(normalizedDID: "a0b1c2d3e4f5",
                                                         versionPresent: true)))
        precondition(tracker.phase == .verified(versionPresent: true))
        precondition(tracker.verifiedCredentialDID == "a0b1c2d3e4f5")
        precondition(!tracker.complete(token: token!, context: context,
                                       environmentCurrent: true,
                                       verdict: .invalid(.deviceMismatch)),
                     "duplicate/late completion after verified is ignored")
        precondition(!tracker.timeOut(token: token!, context: context,
                                      environmentCurrent: true))
        tracker.reset()
        precondition(tracker.phase == .idle && tracker.verifiedCredentialDID == nil)
        let nextToken = tracker.begin(hasTicket: true, context: context)
        precondition(nextToken != nil && nextToken != token)
        precondition(!tracker.complete(token: token!, context: context,
                                       environmentCurrent: true,
                                       verdict: .verified(normalizedDID: "a0b1c2d3e4f5",
                                                          versionPresent: true)),
                     "old token cannot complete a new ticket read")
        precondition(tracker.timeOut(token: nextToken!, context: context,
                                     environmentCurrent: true))
        precondition(tracker.phase == .blocked(.timedOut))
        tracker.reset()
        precondition(tracker.begin(hasTicket: false, context: context) != nil)
        precondition(tracker.phase == .legacyNoTicket)
        precondition(tracker.begin(hasTicket: false, context: context) == nil)

        // Capability isolation: verified ticket + authorized 20/21 phone
        // hotspot permits missing wifi_navigation and/or missing sup_conf_network
        // (fixed manual branch) for every NIU preset, while explicit false and
        // other modes stay blocked.
        let missingNetworkFlag = ["wifi_navigation": true]
        let missingWifiTrueNetwork = ["sup_conf_network": true]
        let missingWifiFalseNetwork = ["sup_conf_network": false]
        let missingBothFlags: [String: Bool] = [:]
        let explicitFalse = ["wifi_navigation": true, "sup_conf_network": false]
        let explicitTrue = ["wifi_navigation": true, "sup_conf_network": true]
        let explicitWifiFalse = ["wifi_navigation": false]
        let explicitWifiFalseWithNetwork = ["wifi_navigation": false, "sup_conf_network": true]
        let fx = NiuModelIdentity.fxPro2025
        let allTicketModels: [NiuModelIdentity?] = [.fxPro2025, .nxPro2025, .nxWindPro2026, nil]
        for version in [20, 21] {
            for flags in [missingNetworkFlag, missingWifiTrueNetwork,
                          missingWifiFalseNetwork, missingBothFlags] {
                for model in allTicketModels {
                    precondition(NiuProvisioningCapabilityPolicy.modeSupported(
                        mode: .phoneHotspot, flags: flags,
                        sessionProtocolVersion: 21, credentialProtocolVersion: version,
                        verifiedFXProTicket: true, model: model))
                    precondition(NiuProvisioningCapabilityPolicy.failureReason(
                        mode: .phoneHotspot, flags: flags,
                        sessionProtocolVersion: 21, credentialProtocolVersion: version,
                        verifiedFXProTicket: true, model: model) == nil)
                }
            }
        }
        for flags in [missingNetworkFlag, missingWifiTrueNetwork,
                      missingWifiFalseNetwork, missingBothFlags] {
            let noTicketModels: [NiuModelIdentity?] = [.fxPro2025, .nxPro2025, nil]
            for model in noTicketModels {
                precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
                    mode: .phoneHotspot, flags: flags,
                    sessionProtocolVersion: 21, credentialProtocolVersion: 20,
                    verifiedFXProTicket: false, model: model))
                precondition(NiuProvisioningCapabilityPolicy.failureReason(
                    mode: .phoneHotspot, flags: flags,
                    sessionProtocolVersion: 21, credentialProtocolVersion: 20,
                    verifiedFXProTicket: false, model: model) == .capabilityFlagMissing)
            }
        }
        for flags in [explicitWifiFalse, explicitWifiFalseWithNetwork] {
            precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
                mode: .phoneHotspot, flags: flags,
                sessionProtocolVersion: 21, credentialProtocolVersion: 20,
                verifiedFXProTicket: true, model: fx),
                "explicit wifi_navigation=false stays blocked")
            precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
                mode: .phoneHotspot, flags: flags,
                sessionProtocolVersion: 21, credentialProtocolVersion: 21,
                verifiedFXProTicket: true, model: fx))
        }
        precondition(NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .phoneHotspot, flags: explicitFalse,
            sessionProtocolVersion: 21, credentialProtocolVersion: 20,
            verifiedFXProTicket: false, model: fx),
            "explicit sup_conf_network=false stays allowed")
        precondition(NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .phoneHotspot, flags: explicitTrue,
            sessionProtocolVersion: 21, credentialProtocolVersion: 20,
            verifiedFXProTicket: false, model: nil))
        for flags in [missingNetworkFlag, missingWifiTrueNetwork,
                      missingWifiFalseNetwork, missingBothFlags] {
            precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
                mode: .joinedNetwork, flags: flags,
                sessionProtocolVersion: 20, credentialProtocolVersion: 20,
                verifiedFXProTicket: true, model: fx),
                "verified ticket must not broaden joined-network mode")
            precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
                mode: .instrumentWiFi, flags: flags,
                sessionProtocolVersion: 20, credentialProtocolVersion: 20,
                verifiedFXProTicket: true, model: fx))
        }
        precondition(NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .joinedNetwork, flags: explicitTrue,
            sessionProtocolVersion: 20, credentialProtocolVersion: 20,
            verifiedFXProTicket: false, model: nil))
        precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .joinedNetwork, flags: explicitFalse,
            sessionProtocolVersion: 20, credentialProtocolVersion: 20,
            verifiedFXProTicket: true, model: fx))
        precondition(NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .instrumentWiFi, flags: explicitFalse,
            sessionProtocolVersion: 20, credentialProtocolVersion: 20,
            verifiedFXProTicket: false, model: nil))
        precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .wifiDirectP2P, flags: explicitTrue,
            sessionProtocolVersion: 20, credentialProtocolVersion: 20,
            verifiedFXProTicket: true, model: fx))
        for model in allTicketModels {
            precondition(NiuProvisioningCapabilityPolicy.modeSupported(
                mode: .phoneHotspot, flags: missingNetworkFlag,
                sessionProtocolVersion: 21, credentialProtocolVersion: 20,
                verifiedFXProTicket: true, model: model))
            precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
                mode: .phoneHotspot, flags: explicitWifiFalseWithNetwork,
                sessionProtocolVersion: 21, credentialProtocolVersion: 20,
                verifiedFXProTicket: true, model: model))
            precondition(NiuProvisioningCapabilityPolicy.protocolMatches(
                mode: .phoneHotspot, model: model, session: 21, credential: 20))
            precondition(!NiuProvisioningCapabilityPolicy.protocolMatches(
                mode: .phoneHotspot, model: model, session: 20, credential: 20))
            precondition(!NiuProvisioningCapabilityPolicy.protocolMatches(
                mode: .phoneHotspot, model: model, session: 20, credential: 21))
            for mode in NiuWifiLinkMode.allCases where mode != .phoneHotspot {
                precondition(!NiuProvisioningCapabilityPolicy.protocolMatches(
                    mode: mode, model: model, session: 21, credential: 20))
            }
        }
        precondition(!NiuProvisioningCapabilityPolicy.modeSupported(
            mode: .phoneHotspot, flags: missingNetworkFlag,
            sessionProtocolVersion: 10, credentialProtocolVersion: 10,
            verifiedFXProTicket: true, model: fx))

        let digest = String(repeating: "a", count: 64)
        let snapshot = NiuProvisioningDispatchSnapshot(
            mode: .phoneHotspot, accountVehicle: "车A", targetName: "NIU Link+ SAME",
            targetDigest: digest, targetIsAutomatic: false, sessionGeneration: 7,
            userConfirmed: true)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: missingNetworkFlag,
                                     verifiedFXProTicket: true,
                                     model: .fxPro2025)) == nil)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: missingBothFlags,
                                     verifiedFXProTicket: true,
                                     model: .fxPro2025)) == nil)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: missingWifiTrueNetwork,
                                     verifiedFXProTicket: true,
                                     model: .fxPro2025)) == nil)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: missingBothFlags,
                                     verifiedFXProTicket: false,
                                     model: .fxPro2025)) == .capabilityUnsupported)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: missingBothFlags,
                                     verifiedFXProTicket: true,
                                     model: .nxPro2025)) == nil)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: missingBothFlags,
                                     verifiedFXProTicket: true,
                                     model: nil)) == nil)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: missingNetworkFlag,
                                     verifiedFXProTicket: true,
                                     model: .nxWindPro2026)) == nil)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: explicitWifiFalse,
                                     verifiedFXProTicket: true,
                                     model: .fxPro2025)) == .capabilityUnsupported)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: missingNetworkFlag,
                                     verifiedFXProTicket: false,
                                     model: .fxPro2025)) == .capabilityUnsupported)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: missingNetworkFlag,
                                     verifiedFXProTicket: true,
                                     model: .nxPro2025)) == nil)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: explicitFalse,
                                     verifiedFXProTicket: false,
                                     model: nil)) == nil)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: missingNetworkFlag,
                                     sessionProtocol: 21, credentialProtocol: 20,
                                     verifiedFXProTicket: true,
                                     model: .fxPro2025)) == nil)
        precondition(NiuProvisioningDispatchPolicy.apply(
            snapshot,
            context: dispatchContext(flags: explicitFalse,
                                     sessionProtocol: 21, credentialProtocol: 20,
                                     verifiedFXProTicket: false,
                                     model: .fxPro2025)) == nil)

        let reasonedGate = NiuProvisioningAssistGate(
            mode: .phoneHotspot, vehicleTitle: "model-A", importedVehicleID: nil,
            accountVehicle: "车A", presetDigest: digest, presetName: "NIU Link+ SAME",
            wifiBinding: nil)
        precondition(reasonedGate.start(hasExistingAuthorizedSession: false, busy: false,
                                        selectedPresetDigest: digest)
            == .connectSelectedDevice(peerDigest: digest, presetName: "NIU Link+ SAME"))
        precondition(reasonedGate.connected(peerDigest: digest, credentialLabel: "车A",
                                            selectedPresetDigest: digest, environmentCurrent: true))
        precondition(reasonedGate.serviceMatched(true))
        precondition(reasonedGate.notificationsEnabled(credentialLabel: "车A",
                                                       selectedPresetDigest: digest,
                                                       accountVehicle: "车A",
                                                       environmentCurrent: true))
        precondition(!reasonedGate.authorizationSucceeded(
            credentialLabel: "车A", selectedPresetDigest: digest, accountVehicle: "车A",
            environmentCurrent: true, capabilitySupported: false,
            capabilityFailureReason: .capabilityFlagMissing))
        precondition(reasonedGate.blockReason == .capabilityFlagMissing &&
                     reasonedGate.state == .unsupportedVehicle)

        // Adapter/hotspot fallback stays scoped to verified compatibility only.
        let profile = NiuNetworkProfile(ssid: "lab", password: "test-only")
        let compatStatus = projectionStatusField(address: [192, 168, 5, 50], tcp: 2, hotspot: 3)
        let noTicketLink = FakeHotspotBusiness(network: nil, status: compatStatus, compatibility: true)
        let noTicketAdapter = NiuHotspotAdapter(noTicketLink)
        let noTicketSession = NiuProjectionSessionCoordinator()
        noTicketSession.activate(provider: noTicketAdapter, mode: .phoneHotspot,
                                 localAddresses: ["192.168.5.1"])
        precondition(!noTicketAdapter.supportsSetup(.phoneHotspot))
        precondition(!noTicketAdapter.supportsSetup(.joinedNetwork))
        var noTicketRejected = false
        noTicketAdapter.submitNetwork(.joinPhoneHotspot(profile), generation: 7) { reply in
            if case .rejected = reply { noTicketRejected = true }
        }
        precondition(noTicketRejected && noTicketLink.events.isEmpty)

        let verifiedLink = FakeHotspotBusiness(network: nil, status: compatStatus,
                                               compatibility: true, verifiedFXProTicket: true)
        let verifiedAdapter = NiuHotspotAdapter(verifiedLink)
        let verifiedSession = NiuProjectionSessionCoordinator()
        verifiedSession.activate(provider: verifiedAdapter, mode: .phoneHotspot,
                                 localAddresses: ["192.168.5.1"])
        precondition(verifiedAdapter.supportsSetup(.phoneHotspot))
        precondition(!verifiedAdapter.supportsSetup(.joinedNetwork),
                     "verified ticket fallback must not open joined network")
        precondition(!verifiedAdapter.supportsSetup(.instrumentWiFi),
                     "verified ticket fallback must not open instrument Wi-Fi")
        precondition(NiuHotspotAdapter.fxPhoneHotspotCompatibilityAcknowledgementTimeout == 10)
        let adapterWithExplicitNetwork = NiuHotspotAdapter(
            FakeHotspotBusiness(network: false, status: compatStatus, compatibility: true))
        let explicitSession = NiuProjectionSessionCoordinator()
        explicitSession.activate(provider: adapterWithExplicitNetwork, mode: .phoneHotspot,
                                 localAddresses: ["192.168.5.1"])
        precondition(adapterWithExplicitNetwork.supportsSetup(.instrumentWiFi))
        var verifiedAccepted = false
        verifiedAdapter.submitNetwork(.joinPhoneHotspot(profile), generation: 7) { reply in
            if case .accepted = reply { verifiedAccepted = true }
        }
        precondition(verifiedAccepted && verifiedLink.events == ["compat"],
                     "verified FX fallback submits through the fixed compatibility branch")
        precondition(verifiedAdapter.networkWaitRoute == .phoneHotspotCompatibility)

        let falseNetworkLink = FakeHotspotBusiness(network: false, status: compatStatus,
                                                   compatibility: true, verifiedFXProTicket: false)
        let falseNetworkAdapter = NiuHotspotAdapter(falseNetworkLink)
        let falseNetworkSession = NiuProjectionSessionCoordinator()
        falseNetworkSession.activate(provider: falseNetworkAdapter, mode: .phoneHotspot,
                                     localAddresses: ["192.168.5.1"])
        precondition(falseNetworkAdapter.supportsSetup(.phoneHotspot),
                     "explicit false remains allowed without a ticket")
        var falseAccepted = false
        falseNetworkAdapter.submitNetwork(.joinPhoneHotspot(profile), generation: 7) { reply in
            if case .accepted = reply { falseAccepted = true }
        }
        precondition(falseAccepted && falseNetworkLink.events == ["compat"])
        precondition(verifiedAdapter.resumeRecoveredPhoneHotspotPolling(generation: 7),
                     "recovered same-device adapter may rebind read-only compatibility polling")
        precondition(!verifiedAdapter.resumeRecoveredPhoneHotspotPolling(generation: 8))
        precondition(falseNetworkAdapter.resumeRecoveredPhoneHotspotPolling(generation: 7),
                     "explicit-false phone attempts also resume read-only compatibility polling")

        let newReasons: [NiuProvisioningBlockReason] = [
            .serviceDiscoveryFailed, .serviceRoleUnavailable, .ticketVerificationFailed,
            .protocolMismatch, .capabilityFlagMissing, .projectionStatusUnavailable
        ]
        precondition(Set(newReasons.map(\.logLabel)).count == newReasons.count)
        precondition(Set(newReasons.map(\.title)).count == newReasons.count)
        precondition(Set(newReasons.map(\.message)).count == newReasons.count)
        precondition(NiuProvisioningBlockReason.ticketVerificationFailed.isTerminalFailure)
    }
}
